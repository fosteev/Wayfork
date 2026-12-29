package service

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"wayfork/service/internal/core"
)

// LatencyProber measures every connected tunnel through sing-box's Clash API delay endpoint
// once per probe interval (F14, docs/design/05-daemon.md, "Tunnel latency") and, after
// every round, steers each managed group selector — *first live* or *fastest* (F16, D6, D7).
// The results ride in the traffic snapshot; the sampler starts and pauses the prober.
type LatencyProber struct {
	hub              *Hub
	clock            Clock
	client           *http.Client
	onDemandClient   *http.Client
	onDemandInFlight atomic.Bool

	mu             sync.Mutex
	tracker        *core.LatencyTracker
	tunnels        func() []string
	groups         func() map[string]core.ManagedGroup
	probeURL       string
	activeEndpoint *core.ClashAPIEndpoint
	cancel         context.CancelFunc
	generation     int
}

// NewLatencyProber makes an idle prober.
func NewLatencyProber(hub *Hub, clock Clock) *LatencyProber {
	if clock == nil {
		clock = SystemClock
	}
	return &LatencyProber{
		hub: hub, clock: clock,
		// sing-box enforces the probe timeout itself; the request budget is a little wider.
		client:         clashHTTPClient(time.Duration(core.ProbeTimeoutSeconds+2) * time.Second),
		onDemandClient: clashHTTPClient(time.Duration(core.OnDemandProbeTimeoutSeconds+2) * time.Second),
		tracker:        core.NewLatencyTracker(),
		tunnels:        func() []string { return nil },
		groups:         func() map[string]core.ManagedGroup { return nil },
	}
}

// SetTunnelSource sets who to probe: routed by the plan, connected when OpenVPN.
func (p *LatencyProber) SetTunnelSource(source func() []string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.tunnels = source
}

// SetGroupSource sets the managed groups (selector outbounds) with their policies and members.
func (p *LatencyProber) SetGroupSource(source func() map[string]core.ManagedGroup) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.groups = source
}

// SetProbeURL updates the custom probe URL ("" = default Cloudflare primary + Google fallback).
// When the normalized value changes, sticky fallback states and failure streaks reset; if the
// prober is currently running, rounds restart immediately with onlyMissing=false.
func (p *LatencyProber) SetProbeURL(rawURL string) {
	normalized := normalizeProbeURL(rawURL)
	p.mu.Lock()
	if normalized == p.probeURL {
		p.mu.Unlock()
		return
	}
	p.probeURL = normalized
	p.tracker.ResetFallbackAndStreaks()
	var (
		restart    bool
		endpoint   core.ClashAPIEndpoint
		ctx        context.Context
		generation int
	)
	if p.activeEndpoint != nil {
		restart = true
		if p.cancel != nil {
			p.cancel()
		}
		p.generation++
		generation = p.generation
		endpoint = *p.activeEndpoint
		ctx, p.cancel = context.WithCancel(context.Background())
	}
	p.mu.Unlock()
	if restart {
		go p.rounds(ctx, endpoint, generation, false)
	}
}

func normalizeProbeURL(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	if normalized, err := core.ValidateProbeURL(trimmed); err == nil {
		return normalized
	}
	return trimmed
}

// Start (re)starts the rounds: histories survive restarts, tunnels without a sample yet
// are probed right away, and periodic rounds follow on the regular interval.
func (p *LatencyProber) Start(endpoint core.ClashAPIEndpoint) {
	p.Pause()
	p.mu.Lock()
	ep := endpoint
	p.activeEndpoint = &ep
	p.generation++
	generation := p.generation
	ctx, cancel := context.WithCancel(context.Background())
	p.cancel = cancel
	p.mu.Unlock()
	go p.rounds(ctx, endpoint, generation, true)
}

// Pause stops the rounds; histories survive restarts and clear on Reset.
func (p *LatencyProber) Pause() {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.cancel != nil {
		p.cancel()
		p.cancel = nil
	}
	p.activeEndpoint = nil
}

// Reset stops and forgets everything.
func (p *LatencyProber) Reset() {
	p.Pause()
	p.mu.Lock()
	defer p.mu.Unlock()
	p.tracker.Clear()
}

// Current returns the latest samples for the snapshot.
func (p *LatencyProber) Current() map[string]core.LatencySample {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.tracker.Samples()
}

// Retry lets the next round decide afresh for one tunnel.
func (p *LatencyProber) Retry(tunnel string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.tracker.ResetStreak(tunnel)
}

// ProbeHost runs one on-demand HTTPS delay probe through validated.ExitTag (F14 / L2).
// Rate-limited to one in flight; logs only at debug and never includes the hostname.
func (p *LatencyProber) ProbeHost(ctx context.Context, validated core.ValidatedProbe, endpoint core.ClashAPIEndpoint) core.ProbeResult {
	if !p.onDemandInFlight.CompareAndSwap(false, true) {
		return core.ProbeFailure(core.ProbeErrorBusy, "another probe is already in flight")
	}
	defer p.onDemandInFlight.Store(false)

	delayURL := endpoint.DelayURL(validated.ExitTag, validated.ProbeURL(), time.Duration(core.OnDemandProbeTimeoutSeconds)*time.Second)
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, delayURL, nil)
	if err != nil {
		return core.ProbeFailure(core.ProbeErrorFailed, err.Error())
	}
	request.Header.Set("Authorization", "Bearer "+endpoint.Secret)
	response, err := p.onDemandClient.Do(request)
	if err != nil {
		timedOut := errors.Is(err, context.DeadlineExceeded)
		var netErr net.Error
		if errors.As(err, &netErr) && netErr.Timeout() {
			timedOut = true
		}
		kind, detail := core.ClassifyProbeFailure(0, nil, timedOut, err.Error())
		p.hub.Log(core.LogLevelDebug, fmt.Sprintf("probe: on-demand via %s %s", validated.ExitTag, kind))
		return core.ProbeFailure(kind, detail)
	}
	defer response.Body.Close()
	body, readErr := io.ReadAll(io.LimitReader(response.Body, 1<<20))
	if readErr != nil {
		p.hub.Log(core.LogLevelDebug, fmt.Sprintf("probe: on-demand via %s failed (read error)", validated.ExitTag))
		return core.ProbeFailure(core.ProbeErrorFailed, readErr.Error())
	}
	if response.StatusCode != http.StatusOK {
		kind, detail := core.ClassifyProbeFailure(response.StatusCode, body, false, "")
		p.hub.Log(core.LogLevelDebug, fmt.Sprintf("probe: on-demand via %s %s (http %d)", validated.ExitTag, kind, response.StatusCode))
		return core.ProbeFailure(kind, detail)
	}
	delay, err := core.DecodeClashDelay(body)
	if err != nil {
		p.hub.Log(core.LogLevelDebug, fmt.Sprintf("probe: on-demand via %s failed (undecodable)", validated.ExitTag))
		return core.ProbeFailure(core.ProbeErrorFailed, "undecodable response")
	}
	activeMember := ""
	if validated.IsGroup {
		if proxyBody, err := clashRequest(ctx, p.onDemandClient, http.MethodGet, endpoint.ProxyURL(validated.ExitTag), endpoint); err == nil {
			if proxy, err := core.DecodeClashProxy(proxyBody); err == nil {
				if id, ok := core.TunnelIDFromOutboundTag(proxy.Now); ok {
					activeMember = id
				}
			}
		}
	}
	p.hub.Log(core.LogLevelDebug, fmt.Sprintf("probe: on-demand via %s ok (%d ms)", validated.ExitTag, delay))
	return core.ProbeSuccess(delay, activeMember)
}

func (p *LatencyProber) rounds(ctx context.Context, endpoint core.ClashAPIEndpoint, generation int, firstOnlyMissing bool) {
	p.round(ctx, endpoint, generation, firstOnlyMissing)
	for {
		timer := time.NewTimer(time.Duration(core.ProbeIntervalSeconds) * time.Second)
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
		p.round(ctx, endpoint, generation, false)
	}
}

func (p *LatencyProber) alive(generation int) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return generation == p.generation && p.cancel != nil
}

func (p *LatencyProber) round(ctx context.Context, endpoint core.ClashAPIEndpoint, generation int, onlyMissing bool) {
	p.mu.Lock()
	ids := p.tunnels()
	customURL := p.probeURL
	retained := make(map[string]bool, len(ids))
	for _, id := range ids {
		retained[id] = true
	}
	p.tracker.Retain(retained)
	var targets []string
	if onlyMissing {
		samples := p.tracker.Samples()
		for _, id := range ids {
			if _, ok := samples[id]; !ok {
				targets = append(targets, id)
			}
		}
	} else {
		targets = ids
	}
	p.mu.Unlock()

	roundLatencies := make(map[string]int, len(targets))
	roundEndpoints := make(map[string]core.ProbeEndpoint, len(targets))
	for _, id := range targets {
		if !p.alive(generation) {
			return
		}
		now := p.clock.Now()
		var (
			milliseconds      *int
			succeededEndpoint core.ProbeEndpoint
			primaryFailed     bool
		)
		if customURL != "" {
			milliseconds = p.probeOnce(ctx, id, endpoint, customURL)
		} else {
			p.mu.Lock()
			order := p.tracker.EndpointOrder(id, now)
			p.mu.Unlock()
			milliseconds, succeededEndpoint, primaryFailed = p.probeWithFallback(ctx, id, endpoint, order)
		}
		if !p.alive(generation) {
			return
		}
		p.mu.Lock()
		if generation != p.generation || p.cancel == nil {
			p.mu.Unlock()
			return
		}
		transition := p.tracker.Record(id, milliseconds, now)
		fbTransition := core.FallbackTransitionNone
		if customURL == "" {
			fbTransition = p.tracker.RecordFallback(id, succeededEndpoint, primaryFailed, now)
		}
		p.mu.Unlock()
		if milliseconds != nil {
			roundLatencies[id] = *milliseconds
			if customURL == "" && succeededEndpoint != "" {
				roundEndpoints[id] = succeededEndpoint
			}
		}
		switch fbTransition {
		case core.FallbackSwitchedToFallback:
			p.hub.Log(core.LogLevelInfo, fmt.Sprintf("probe: t-%s primary failed, using fallback", id))
		case core.FallbackReturnedToPrimary:
			p.hub.Log(core.LogLevelInfo, fmt.Sprintf("probe: t-%s primary reachable again", id))
		}
		if transition == nil {
			continue
		}
		if transition.BecameUnreachable {
			p.hub.Log(core.LogLevelWarning, fmt.Sprintf("probe: t-%s unreachable after %d failures", id, transition.Failures))
		} else {
			p.hub.Log(core.LogLevelInfo, fmt.Sprintf("probe: t-%s reachable again (%d ms)", id, transition.Milliseconds))
		}
	}
	p.selectGroups(ctx, endpoint, generation, customURL, roundLatencies, roundEndpoints)
}

func (p *LatencyProber) probeWithFallback(ctx context.Context, id string, endpoint core.ClashAPIEndpoint, order [2]core.ProbeEndpoint) (*int, core.ProbeEndpoint, bool) {
	if ms := p.probeOnce(ctx, id, endpoint, order[0].URL()); ms != nil {
		return ms, order[0], false
	}
	primaryFailed := order[0] == core.ProbeEndpointPrimary
	if ms := p.probeOnce(ctx, id, endpoint, order[1].URL()); ms != nil {
		return ms, order[1], primaryFailed
	}
	return nil, "", primaryFailed
}

// probeOnce is one request through the tunnel to probeURL; nil when sing-box reports a failure or timeout.
func (p *LatencyProber) probeOnce(ctx context.Context, id string, endpoint core.ClashAPIEndpoint, probeURL string) *int {
	delayURL := endpoint.DelayURL(core.OutboundTag(id), probeURL, time.Duration(core.ProbeTimeoutSeconds)*time.Second)
	body, err := clashRequest(ctx, p.client, http.MethodGet, delayURL, endpoint)
	if err == nil {
		var delay int
		if delay, err = core.DecodeClashDelay(body); err == nil {
			return &delay
		}
	}
	p.hub.Log(core.LogLevelDebug, fmt.Sprintf("probe: t-%s failed (%s)", id, err.Error()))
	return nil
}

// selectGroups steers every managed group selector (*first live* or *fastest* with
// mixed-endpoint alignment and 50 ms hysteresis) only when sing-box's `now` differs (D7, F16).
func (p *LatencyProber) selectGroups(
	ctx context.Context,
	endpoint core.ClashAPIEndpoint,
	generation int,
	customURL string,
	roundLatencies map[string]int,
	roundEndpoints map[string]core.ProbeEndpoint,
) {
	p.mu.Lock()
	groups := p.groups()
	samples := p.tracker.Samples()
	lastEndpoints := make(map[string]core.ProbeEndpoint, len(samples))
	for id := range samples {
		if ep, ok := p.tracker.LastEndpoint(id); ok {
			lastEndpoints[id] = ep
		}
	}
	p.mu.Unlock()
	ids := make([]string, 0, len(groups))
	for id := range groups {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	alignedCache := map[string]*int{}
	for _, id := range ids {
		if !p.alive(generation) {
			return
		}
		group := groups[id]
		tag := core.GroupOutboundTag(id)
		switch group.Policy {
		case "fastest":
			liveLatencies := map[string]int{}
			liveEndpoints := map[string]core.ProbeEndpoint{}
			for _, member := range group.Members {
				if ms, ok := roundLatencies[member]; ok {
					liveLatencies[member] = ms
					if ep, ok := roundEndpoints[member]; ok {
						liveEndpoints[member] = ep
					}
				} else if sample, ok := samples[member]; ok && sample.Milliseconds != nil {
					liveLatencies[member] = *sample.Milliseconds
					if ep, ok := lastEndpoints[member]; ok {
						liveEndpoints[member] = ep
					}
				}
			}
			if len(liveLatencies) == 0 {
				continue
			}
			sameEndpoint := customURL != "" || len(liveEndpoints) == len(liveLatencies)
			if customURL == "" && sameEndpoint && hasMixedProbeEndpoints(liveEndpoints) {
				for _, member := range group.Members {
					if liveEndpoints[member] != core.ProbeEndpointPrimary {
						continue
					}
					if !p.alive(generation) {
						return
					}
					aligned, cached := alignedCache[member]
					if !cached {
						// Comparison-only probe: never mutates tracker history, streaks, or sticky state.
						aligned = p.probeOnce(ctx, member, endpoint, core.ProbeFallbackURL)
						alignedCache[member] = aligned
					}
					if aligned == nil {
						sameEndpoint = false
						break
					}
					liveLatencies[member] = *aligned
				}
			}
			body, err := clashRequest(ctx, p.client, http.MethodGet, endpoint.ProxyURL(tag), endpoint)
			if err != nil {
				p.hub.Log(core.LogLevelDebug, fmt.Sprintf("group: %s state unavailable (%s)", tag, err.Error()))
				continue
			}
			proxy, err := core.DecodeClashProxy(body)
			if err != nil {
				continue
			}
			currentMember, _ := core.TunnelIDFromOutboundTag(proxy.Now)
			var wanted string
			if sameEndpoint {
				wanted = core.WantedFastestMember(group.Members, liveLatencies, currentMember, core.FastestToleranceMs)
			} else if _, live := liveLatencies[currentMember]; !live {
				// No common endpoint: fail over by reachability alone.
				wanted = core.WantedFirstLiveMember(group.Members, samples)
			}
			if wanted == "" {
				continue
			}
			wantedTag := core.OutboundTag(wanted)
			if proxy.Now == wantedTag {
				continue
			}
			if err := p.put(ctx, endpoint, tag, wantedTag); err != nil {
				p.hub.Log(core.LogLevelWarning, fmt.Sprintf("group: %s could not switch to %s (%s)", tag, wantedTag, err.Error()))
				continue
			}
			p.hub.Log(core.LogLevelInfo, fmt.Sprintf("group: %s now via %s (was %s)", tag, wantedTag, proxy.Now))
		default:
			wanted := core.WantedFirstLiveMember(group.Members, samples)
			if wanted == "" {
				continue
			}
			wantedTag := core.OutboundTag(wanted)
			body, err := clashRequest(ctx, p.client, http.MethodGet, endpoint.ProxyURL(tag), endpoint)
			if err != nil {
				p.hub.Log(core.LogLevelDebug, fmt.Sprintf("group: %s state unavailable (%s)", tag, err.Error()))
				continue
			}
			proxy, err := core.DecodeClashProxy(body)
			if err != nil || proxy.Now == wantedTag {
				continue
			}
			if err := p.put(ctx, endpoint, tag, wantedTag); err != nil {
				p.hub.Log(core.LogLevelWarning, fmt.Sprintf("group: %s could not switch to %s (%s)", tag, wantedTag, err.Error()))
				continue
			}
			p.hub.Log(core.LogLevelInfo, fmt.Sprintf("group: %s now via %s (was %s)", tag, wantedTag, proxy.Now))
		}
	}
}

func hasMixedProbeEndpoints(endpoints map[string]core.ProbeEndpoint) bool {
	sawPrimary := false
	sawFallback := false
	for _, ep := range endpoints {
		switch ep {
		case core.ProbeEndpointPrimary:
			sawPrimary = true
		case core.ProbeEndpointFallback:
			sawFallback = true
		}
		if sawPrimary && sawFallback {
			return true
		}
	}
	return false
}

func (p *LatencyProber) put(ctx context.Context, endpoint core.ClashAPIEndpoint, tag, memberTag string) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodPut, endpoint.ProxyURL(tag), bytes.NewReader(core.ClashSelectBody(memberTag)))
	if err != nil {
		return err
	}
	request.Header.Set("Authorization", "Bearer "+endpoint.Secret)
	request.Header.Set("Content-Type", "application/json")
	response, err := p.client.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		return fmt.Errorf("http %d", response.StatusCode)
	}
	return nil
}
