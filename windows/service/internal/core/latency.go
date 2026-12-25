package core

import (
	"encoding/json"
	"fmt"
	"net/url"
	"strconv"
	"time"
)

// ManagedGroup describes a routed group managed by LatencyProber (D7, F16).
type ManagedGroup struct {
	// "fastest" or "firstLive".
	Policy  string
	Members []string
}

// ProbeEndpoint identifies a default-mode probe endpoint (D6).
type ProbeEndpoint string

const (
	// ProbeEndpointPrimary is the primary Cloudflare probe endpoint.
	ProbeEndpointPrimary ProbeEndpoint = "primary"
	// ProbeEndpointFallback is the fallback Google probe endpoint.
	ProbeEndpointFallback ProbeEndpoint = "fallback"
)

// URL returns the endpoint's HTTPS probe URL.
func (e ProbeEndpoint) URL() string {
	if e == ProbeEndpointFallback {
		return ProbeFallbackURL
	}
	return ProbeURL
}

// FallbackTransition is a one-time default-mode fallback transition for info logging (D6).
type FallbackTransition int

const (
	// FallbackTransitionNone reports no state transition.
	FallbackTransitionNone FallbackTransition = iota
	// FallbackSwitchedToFallback reports primary failed and fallback answered; sticky window started.
	FallbackSwitchedToFallback
	// FallbackReturnedToPrimary reports primary answered while sticky was active (or just expired).
	FallbackReturnedToPrimary
)

// ProbeFallbackTracker holds per-tunnel sticky fallback state for default-mode probes (D6).
// Pure state with injectable time.Time so every transition is deterministically unit-tested.
type ProbeFallbackTracker struct {
	preferFallbackUntil map[string]time.Time
	lastEndpoint        map[string]ProbeEndpoint
}

// NewProbeFallbackTracker returns an empty fallback tracker.
func NewProbeFallbackTracker() *ProbeFallbackTracker {
	return &ProbeFallbackTracker{
		preferFallbackUntil: map[string]time.Time{},
		lastEndpoint:        map[string]ProbeEndpoint{},
	}
}

// AttemptOrder returns the URLs to try in order for tunnel at now.
// Custom mode (customURL != "") tries only [customURL] with no fallback.
func (f *ProbeFallbackTracker) AttemptOrder(tunnel, customURL string, now time.Time) []string {
	if customURL != "" {
		return []string{customURL}
	}
	order := f.EndpointOrder(tunnel, now)
	return []string{order[0].URL(), order[1].URL()}
}

// EndpointOrder returns default-mode endpoints to try in order for tunnel at now.
func (f *ProbeFallbackTracker) EndpointOrder(tunnel string, now time.Time) [2]ProbeEndpoint {
	if until, ok := f.preferFallbackUntil[tunnel]; ok && until.After(now) {
		return [2]ProbeEndpoint{ProbeEndpointFallback, ProbeEndpointPrimary}
	}
	return [2]ProbeEndpoint{ProbeEndpointPrimary, ProbeEndpointFallback}
}

// LastEndpoint returns the endpoint that succeeded on tunnel's latest default-mode probe.
func (f *ProbeFallbackTracker) LastEndpoint(tunnel string) (ProbeEndpoint, bool) {
	ep, ok := f.lastEndpoint[tunnel]
	return ep, ok
}

// Record updates sticky fallback state from one default-mode probe outcome.
// Pass succeededWith == "" when both endpoints failed.
func (f *ProbeFallbackTracker) Record(tunnel string, succeededWith ProbeEndpoint, primaryFailed bool, now time.Time) FallbackTransition {
	if succeededWith == "" {
		delete(f.lastEndpoint, tunnel)
		delete(f.preferFallbackUntil, tunnel)
		return FallbackTransitionNone
	}
	f.lastEndpoint[tunnel] = succeededWith
	until, hadSticky := f.preferFallbackUntil[tunnel]
	switch succeededWith {
	case ProbeEndpointPrimary:
		delete(f.preferFallbackUntil, tunnel)
		if hadSticky {
			return FallbackReturnedToPrimary
		}
		return FallbackTransitionNone
	case ProbeEndpointFallback:
		if primaryFailed {
			wasSticky := hadSticky && until.After(now)
			f.preferFallbackUntil[tunnel] = now.Add(time.Duration(ProbeFallbackStickySeconds) * time.Second)
			if !wasSticky {
				return FallbackSwitchedToFallback
			}
		}
		return FallbackTransitionNone
	default:
		return FallbackTransitionNone
	}
}

// Reset clears sticky fallback state for one tunnel.
func (f *ProbeFallbackTracker) Reset(tunnel string) {
	delete(f.preferFallbackUntil, tunnel)
	delete(f.lastEndpoint, tunnel)
}

// Retain drops tunnels not in the set.
func (f *ProbeFallbackTracker) Retain(tunnels map[string]bool) {
	for id := range f.preferFallbackUntil {
		if !tunnels[id] {
			delete(f.preferFallbackUntil, id)
		}
	}
	for id := range f.lastEndpoint {
		if !tunnels[id] {
			delete(f.lastEndpoint, id)
		}
	}
}

// Clear forgets all fallback state.
func (f *ProbeFallbackTracker) Clear() {
	f.preferFallbackUntil = map[string]time.Time{}
	f.lastEndpoint = map[string]ProbeEndpoint{}
}

// LatencyTracker is the per-tunnel probe history behind the service's prober (F14,
// docs/design/05-daemon.md, "Tunnel latency"): pure bookkeeping, so the rounds stay a
// thin loop.
type LatencyTracker struct {
	samples  map[string]LatencySample
	fallback *ProbeFallbackTracker
}

// LatencyTransition is a state change one probe caused.
type LatencyTransition struct {
	Tunnel string
	// BecameUnreachable when true; recovered otherwise.
	BecameUnreachable bool
	Failures          int
	Milliseconds      int
}

// NewLatencyTracker returns an empty tracker.
func NewLatencyTracker() *LatencyTracker {
	return &LatencyTracker{
		samples:  map[string]LatencySample{},
		fallback: NewProbeFallbackTracker(),
	}
}

// Record stores one probe (nil = failed) and reports the transition it caused, if any.
func (t *LatencyTracker) Record(tunnel string, milliseconds *int, now time.Time) *LatencyTransition {
	sample := t.samples[tunnel]
	wasUnreachable := sample.Unreachable
	sample.History = append(sample.History, milliseconds)
	if len(sample.History) > ProbeHistoryLength {
		sample.History = sample.History[len(sample.History)-ProbeHistoryLength:]
	}
	sample.Milliseconds = milliseconds
	if milliseconds != nil {
		sample.FailedInARow = 0
		stamp := NewTimestamp(now)
		sample.LastSuccess = &stamp
	} else {
		sample.FailedInARow++
	}
	sample.Unreachable = sample.FailedInARow >= ProbeFailureThreshold
	t.samples[tunnel] = sample
	if sample.Unreachable && !wasUnreachable {
		return &LatencyTransition{Tunnel: tunnel, BecameUnreachable: true, Failures: sample.FailedInARow}
	}
	if wasUnreachable && milliseconds != nil {
		return &LatencyTransition{Tunnel: tunnel, Milliseconds: *milliseconds}
	}
	return nil
}

// EndpointOrder returns default-mode endpoints to try in order for tunnel at now.
func (t *LatencyTracker) EndpointOrder(tunnel string, now time.Time) [2]ProbeEndpoint {
	return t.fallback.EndpointOrder(tunnel, now)
}

// LastEndpoint returns the endpoint that succeeded on tunnel's latest default-mode probe.
func (t *LatencyTracker) LastEndpoint(tunnel string) (ProbeEndpoint, bool) {
	return t.fallback.LastEndpoint(tunnel)
}

// RecordFallback records a default-mode fallback outcome alongside sample history.
func (t *LatencyTracker) RecordFallback(tunnel string, succeededWith ProbeEndpoint, primaryFailed bool, now time.Time) FallbackTransition {
	return t.fallback.Record(tunnel, succeededWith, primaryFailed, now)
}

// ResetStreak lets the next round decide afresh (Retry / reconnect from the card).
func (t *LatencyTracker) ResetStreak(tunnel string) {
	t.fallback.Reset(tunnel)
	sample, ok := t.samples[tunnel]
	if !ok {
		return
	}
	sample.FailedInARow = 0
	sample.Unreachable = false
	t.samples[tunnel] = sample
}

// ResetFallbackAndStreaks clears all sticky fallback state and failure streaks while
// keeping existing sample histories (used when probeURL changes live).
func (t *LatencyTracker) ResetFallbackAndStreaks() {
	t.fallback.Clear()
	for id, sample := range t.samples {
		sample.FailedInARow = 0
		sample.Unreachable = false
		t.samples[id] = sample
	}
}

// Retain drops tunnels that left the plan.
func (t *LatencyTracker) Retain(tunnels map[string]bool) {
	for id := range t.samples {
		if !tunnels[id] {
			delete(t.samples, id)
		}
	}
	t.fallback.Retain(tunnels)
}

// Clear forgets every history and sticky fallback state (Turn Off).
func (t *LatencyTracker) Clear() {
	t.samples = map[string]LatencySample{}
	t.fallback.Clear()
}

// Samples returns a copy of the latest samples for the snapshot.
func (t *LatencyTracker) Samples() map[string]LatencySample {
	out := make(map[string]LatencySample, len(t.samples))
	for id, sample := range t.samples {
		out[id] = sample
	}
	return out
}

// DelayURL is `GET /proxies/<tag>/delay?url=…&timeout=<ms>`: sing-box sends one request to
// url through the outbound and answers `{"delay": <ms>}` (F14).
func (e ClashAPIEndpoint) DelayURL(outboundTag, probeURL string, timeout time.Duration) string {
	query := url.Values{}
	query.Set("url", probeURL)
	query.Set("timeout", strconv.Itoa(int(timeout.Milliseconds())))
	return "http://" + e.ExternalController() + "/proxies/" + url.PathEscape(outboundTag) + "/delay?" + query.Encode()
}

// ProxyURL is `GET /proxies/<tag>` (what a group points at) and `PUT /proxies/<tag>` (F16).
func (e ClashAPIEndpoint) ProxyURL(outboundTag string) string {
	return "http://" + e.ExternalController() + "/proxies/" + url.PathEscape(outboundTag)
}

// DecodeClashDelay reads `{"delay": 62}`; a non-200 answer means the probe failed.
func DecodeClashDelay(data []byte) (int, error) {
	var body struct {
		Delay *int `json:"delay"`
	}
	if err := json.Unmarshal(data, &body); err != nil || body.Delay == nil {
		return 0, fmt.Errorf("decoding /delay: no delay field")
	}
	return *body.Delay, nil
}

// ClashProxy is `GET /proxies/<tag>` for a selector / urltest outbound (F16).
type ClashProxy struct {
	// The member tag it currently points at; empty when none.
	Now string
	All []string
}

// DecodeClashProxy reads the `now` and `all` fields.
func DecodeClashProxy(data []byte) (ClashProxy, error) {
	var body struct {
		Now string   `json:"now"`
		All []string `json:"all"`
	}
	if err := json.Unmarshal(data, &body); err != nil {
		return ClashProxy{}, fmt.Errorf("decoding /proxies: %w", err)
	}
	return ClashProxy{Now: body.Now, All: nonNilSlice(body.All)}, nil
}

// ClashSelectBody is the body of the PUT that points a selector at memberTag.
func ClashSelectBody(memberTag string) []byte {
	data, _ := json.Marshal(map[string]string{"name": memberTag})
	return data
}

// WantedFirstLiveMember is the member a *first live* group should point at: the first in
// the group's order whose latest probe passed; "" when none did (leave the selector alone).
func WantedFirstLiveMember(order []string, samples map[string]LatencySample) string {
	for _, id := range order {
		if sample, ok := samples[id]; ok && sample.Milliseconds != nil {
			return id
		}
	}
	return ""
}

// WantedFastestMember is the member a *fastest* group should point at (D7): the live
// member with the lowest latency (ties broken by order); keeps current when it is in
// order, live, and within tolerance ms (inclusive) of the best. "" when no member has
// a latency.
func WantedFastestMember(order []string, latencies map[string]int, current string, tolerance int) string {
	bestID := ""
	bestMs := 0
	for _, id := range order {
		ms, ok := latencies[id]
		if !ok {
			continue
		}
		if bestID == "" || ms < bestMs {
			bestID = id
			bestMs = ms
		}
	}
	if bestID == "" {
		return ""
	}
	if current != "" {
		if currentMs, ok := latencies[current]; ok && currentMs-bestMs <= tolerance {
			for _, id := range order {
				if id == current {
					return current
				}
			}
		}
	}
	return bestID
}
