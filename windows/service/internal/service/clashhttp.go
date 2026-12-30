package service

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"sync"
	"time"

	"wayfork/service/internal/core"
)

// clashHTTPClient talks to sing-box's Clash API on loopback only — never through a proxy.
func clashHTTPClient(timeout time.Duration) *http.Client {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.Proxy = nil
	transport.MaxConnsPerHost = 1
	return &http.Client{Transport: transport, Timeout: timeout}
}

func clashRequest(ctx context.Context, client *http.Client, method, url string, endpoint core.ClashAPIEndpoint) ([]byte, error) {
	request, err := http.NewRequestWithContext(ctx, method, url, nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("Authorization", "Bearer "+endpoint.Secret)
	response, err := client.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	body, err := io.ReadAll(io.LimitReader(response.Body, 32<<20))
	if err != nil {
		return nil, err
	}
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		return nil, fmt.Errorf("http %d", response.StatusCode)
	}
	return body, nil
}

// ConnectionCloser closes connections through sing-box's Clash API after a rule-set
// rewrite (docs/design/05-daemon.md, "Connection cut on rule change").
type ConnectionCloser struct {
	client *http.Client
}

// NewConnectionCloser makes a closer with a 2 s request timeout.
func NewConnectionCloser() *ConnectionCloser {
	return &ConnectionCloser{client: clashHTTPClient(2 * time.Second)}
}

// Close closes the connections `change` covers — every connection when the change is
// unknown (nil) — and returns how many there were.
func (c *ConnectionCloser) Close(ctx context.Context, endpoint core.ClashAPIEndpoint, change *core.RuleSetSelectors) (int, error) {
	body, err := clashRequest(ctx, c.client, http.MethodGet, endpoint.ConnectionsURL(), endpoint)
	if err != nil {
		return 0, err
	}
	decoded, err := core.DecodeClashConnections(body)
	if err != nil {
		return 0, err
	}
	if change == nil {
		if _, err := clashRequest(ctx, c.client, http.MethodDelete, endpoint.ConnectionsURL(), endpoint); err != nil {
			return 0, err
		}
		return len(decoded.Connections), nil
	}
	closed := 0
	for _, connection := range decoded.Connections {
		if !change.Matches(connection.Host, connection.DestinationIP, connection.ProcessPath) {
			continue
		}
		if _, err := clashRequest(ctx, c.client, http.MethodDelete, endpoint.ConnectionsURL()+"/"+connection.ID, endpoint); err != nil {
			return closed, err
		}
		closed++
	}
	return closed, nil
}

const (
	samplerInterval       = time.Second
	samplerRequestTimeout = 900 * time.Millisecond
)

// TrafficSampler polls the Clash API once a second while sing-box runs and pushes
// per-exit aggregates to the subscribed clients (docs/design/05-daemon.md, "Traffic
// sampling"). Totals survive sing-box restarts (Pause + Start) and go back to zero on
// Reset (Turn Off).
type TrafficSampler struct {
	hub    *Hub
	clock  Clock
	client *http.Client

	mu          sync.Mutex
	accumulator *core.TrafficAccumulator
	prober      *LatencyProber
	// Domains that took the default route (F15); cleared with the connection map.
	recent      *core.RecentHosts
	defaultExit core.TrafficExit
	// Groups the plan routes (F16); each is asked once a second which member it uses.
	routedGroups []string
	// F18: Normal reads /logs in memory. Everything already has matches on stdout.
	blocked          core.BlockCounter
	blockLogLevel    core.LogLevel
	blockStreamReady bool
	// Connections that could not be established (F19), from the same relay.
	failed     *core.FailedConnections
	cancel     context.CancelFunc
	generation int
	failing    bool
	// Tunnels warned about one-way UDP flows; cleared when their count returns to zero,
	// so each streak logs once (H3).
	oneWayWarned map[string]bool
	// The last decoded `/connections` sample and when it was taken, for
	// `wayforkctl connections` (#2). Cleared on Pause/Reset like everything else the
	// per-connection map depends on.
	lastConnections []core.ClashConnection
	lastSampledAt   time.Time
}

// NewTrafficSampler makes an idle sampler.
func NewTrafficSampler(hub *Hub, clock Clock) *TrafficSampler {
	if clock == nil {
		clock = SystemClock
	}
	return &TrafficSampler{
		hub: hub, clock: clock, client: clashHTTPClient(samplerRequestTimeout),
		accumulator: core.NewTrafficAccumulator(), oneWayWarned: map[string]bool{},
		prober: NewLatencyProber(hub, clock), recent: core.NewRecentHosts(),
		failed: core.NewFailedConnections(),
	}
}

// Prober is the latency prober the sampler starts and pauses with itself (F14).
func (s *TrafficSampler) Prober() *LatencyProber { return s.prober }

// Connections returns the last decoded `/connections` sample as the wire snapshot
// (`wayforkctl connections`, #2), or an empty one when nothing has been sampled yet —
// sing-box not running, or no successful poll since Start.
func (s *TrafficSampler) Connections() core.ConnectionsSnapshot {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.lastSampledAt.IsZero() {
		return core.ConnectionsSnapshot{}
	}
	return core.BuildConnectionsSnapshot(s.lastConnections, s.accumulator.FirstSeenAtByID(), s.lastSampledAt)
}

// SetDefaultExit sets where a flow no rule matched leaves (`route.final`); per plan.
func (s *TrafficSampler) SetDefaultExit(exit core.TrafficExit) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.defaultExit = exit
}

// SetRoutedGroups sets the groups in the plan (`RuntimePlan.RoutedGroupIDs`); per plan.
func (s *TrafficSampler) SetRoutedGroups(ids []string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.routedGroups = ids
}

// SetBlockCounting selects one source for the next sing-box process (F18).
func (s *TrafficSampler) SetBlockCounting(enabled bool, level core.LogLevel) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.blockLogLevel = level
	if !enabled || (level != core.LogLevelInfo && level != core.LogLevelDebug) {
		s.blockLogLevel = ""
		s.blocked.Reset()
	}
}

// Observe feeds one sing-box log line to the block counter and the failed-connection join.
func (s *TrafficSampler) Observe(line string, level core.LogLevel) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.blockLogLevel == core.LogLevelDebug && core.IsBlockedLine(line) {
		s.blocked.Record(s.clock.Now())
	}
	message := core.SingBoxLogMessage(line)
	if core.IsInterestingLogLine(message) {
		s.failed.Ingest(message, level, s.clock.Now())
	}
}

// Start (re)starts polling `endpoint`; the per-connection map starts over.
func (s *TrafficSampler) Start(endpoint core.ClashAPIEndpoint) {
	s.Pause()
	s.mu.Lock()
	s.accumulator.RestartConnections(s.clock.Now())
	s.recent.Clear()
	s.generation++
	generation := s.generation
	ctx, cancel := context.WithCancel(context.Background())
	s.cancel = cancel
	streamBlocks := s.blockLogLevel == core.LogLevelInfo
	s.mu.Unlock()
	if streamBlocks {
		go s.watchBlocks(ctx, endpoint)
	}
	s.prober.Start(endpoint)
	go s.poll(ctx, endpoint, generation)
}

// Pause stops polling, keeps the totals.
func (s *TrafficSampler) Pause() {
	s.mu.Lock()
	if s.cancel != nil {
		s.cancel()
		s.cancel = nil
	}
	s.failing = false
	s.blockStreamReady = false
	s.oneWayWarned = map[string]bool{}
	s.lastConnections = nil
	s.lastSampledAt = time.Time{}
	s.mu.Unlock()
	s.prober.Pause()
}

// Reset stops and forgets everything.
func (s *TrafficSampler) Reset() {
	s.Pause()
	s.prober.Reset()
	s.mu.Lock()
	defer s.mu.Unlock()
	s.accumulator.Reset()
	s.recent.Clear()
	s.blockLogLevel = ""
	s.blocked.Reset()
	s.failed.Clear()
}

// sing-box 1.14 emits rule matches only at debug. Its authenticated loopback stream
// exposes them independently of console verbosity. Use a separate connection so the
// open response never stalls the single-connection /connections poller.
func (s *TrafficSampler) watchBlocks(ctx context.Context, endpoint core.ClashAPIEndpoint) {
	client := clashHTTPClient(0)
	defer client.CloseIdleConnections()
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://"+endpoint.ExternalController()+"/logs?level=debug", nil)
	if err != nil {
		return
	}
	req.Header.Set("Authorization", "Bearer "+endpoint.Secret)
	for ctx.Err() == nil {
		if resp, err := client.Do(req); err == nil {
			if resp.StatusCode == http.StatusOK {
				s.readBlocks(ctx, resp.Body)
			}
			resp.Body.Close()
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(samplerInterval):
		}
	}
}

func (s *TrafficSampler) readBlocks(ctx context.Context, body io.Reader) {
	s.mu.Lock()
	if ctx.Err() != nil {
		s.mu.Unlock()
		return
	}
	s.blockStreamReady = true
	s.mu.Unlock()
	scanner := bufio.NewScanner(body)
	scanner.Buffer(nil, 1<<20)
	for scanner.Scan() {
		if !core.IsBlockedEvent(scanner.Bytes()) {
			continue
		}
		s.mu.Lock()
		if ctx.Err() == nil {
			s.blocked.Record(s.clock.Now())
		}
		s.mu.Unlock()
	}
	s.mu.Lock()
	if ctx.Err() == nil {
		s.blockStreamReady = false
	}
	s.mu.Unlock()
}

func (s *TrafficSampler) poll(ctx context.Context, endpoint core.ClashAPIEndpoint, generation int) {
	ticker := time.NewTicker(samplerInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
		s.sample(ctx, endpoint, generation)
	}
}

func (s *TrafficSampler) sample(ctx context.Context, endpoint core.ClashAPIEndpoint, generation int) {
	body, err := clashRequest(ctx, s.client, http.MethodGet, endpoint.ConnectionsURL(), endpoint)
	var decoded core.ClashConnections
	if err == nil {
		decoded, err = core.DecodeClashConnections(body)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	// Paused or restarted while the request was in flight: drop the sample.
	if generation != s.generation || s.cancel == nil {
		return
	}
	if err != nil {
		if !s.failing && !errors.Is(err, context.Canceled) {
			s.failing = true
			s.hub.Log(core.LogLevelWarning, "traffic: clash api unreachable ("+err.Error()+")")
		}
		return
	}
	now := s.clock.Now()
	snapshot := s.accumulator.Ingest(decoded.Connections, now)
	s.lastConnections = decoded.Connections
	s.lastSampledAt = now
	snapshot.Latency = s.prober.Current()
	s.recent.Ingest(decoded.Connections, s.defaultExit, now)
	snapshot.RecentHosts = s.recent.Snapshot()
	routedGroups := append([]string(nil), s.routedGroups...)
	if s.blockLogLevel == core.LogLevelDebug || s.blockStreamReady {
		blocked := s.blocked.Value(now)
		snapshot.BlockedToday = &blocked
	}
	snapshot.FailedHosts = s.failed.Snapshot()
	snapshot.Exits = s.failed.Exits()
	if s.failing {
		s.failing = false
		s.hub.Log(core.LogLevelInfo, "traffic: clash api reachable again")
	}
	s.warnAboutOneWayUDP(snapshot)
	s.mu.Unlock()
	// The group states are more requests: taken outside the lock like the sample itself.
	snapshot.Groups = s.groupStates(ctx, endpoint, routedGroups)
	s.mu.Lock()
	if generation != s.generation || s.cancel == nil {
		return
	}
	s.hub.PushTraffic(snapshot)
}

// groupStates asks `GET /proxies/g-<id>` for every routed group: the member sing-box is
// using right now (F16). A group that does not answer gets an entry without a member.
func (s *TrafficSampler) groupStates(ctx context.Context, endpoint core.ClashAPIEndpoint, ids []string) map[string]core.GroupState {
	states := make(map[string]core.GroupState, len(ids))
	for _, id := range ids {
		state := core.GroupState{}
		body, err := clashRequest(ctx, s.client, http.MethodGet, endpoint.ProxyURL(core.GroupOutboundTag(id)), endpoint)
		if err == nil {
			if proxy, err := core.DecodeClashProxy(body); err == nil {
				if member, ok := core.TunnelIDFromOutboundTag(proxy.Now); ok {
					state.ActiveMember = &member
				}
			}
		}
		states[id] = state
	}
	return states
}

// warnAboutOneWayUDP keeps one debug line per tunnel per streak in Wayfork.
// A missing reply alone does not warrant a Windows Event Log warning (H3, #10).
// Callers hold s.mu.
func (s *TrafficSampler) warnAboutOneWayUDP(snapshot core.TrafficSnapshot) {
	for id, counters := range snapshot.Tunnels {
		if counters.OneWayUDPFlows > 0 {
			if s.oneWayWarned[id] {
				continue
			}
			s.oneWayWarned[id] = true
			s.hub.Log(core.LogLevelDebug, fmt.Sprintf(
				"traffic: %d one-way udp flow(s) via t-%s — no reply for %d s+",
				counters.OneWayUDPFlows, id, int(core.OneWayUDPGrace/time.Second)))
		} else {
			delete(s.oneWayWarned, id)
		}
	}
}
