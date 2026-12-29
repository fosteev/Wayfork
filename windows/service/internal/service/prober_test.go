package service

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"wayfork/service/internal/core"
)

func TestLatencyProberPreservesHistoryAcrossRestart(t *testing.T) {
	var (
		mu       sync.Mutex
		probed   = map[string]int{}
		delays   = map[string]int{"t-a": 42, "t-b": 85, "t-c": 61}
		tunnels  = []string{"a", "b"}
		selected []string
	)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasPrefix(r.URL.Path, "/proxies/") && strings.HasSuffix(r.URL.Path, "/delay"):
			tag := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/proxies/"), "/delay")
			mu.Lock()
			probed[tag]++
			ms := delays[tag]
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			fmt.Fprintf(w, `{"delay":%d}`, ms)
		case r.Method == http.MethodGet && r.URL.Path == "/proxies/g-main":
			w.Header().Set("Content-Type", "application/json")
			fmt.Fprint(w, `{"type":"Selector","name":"g-main","now":"t-c","all":["t-c","t-a"]}`)
		case r.Method == http.MethodPut && r.URL.Path == "/proxies/g-main":
			mu.Lock()
			selected = append(selected, r.URL.Path)
			mu.Unlock()
			w.WriteHeader(http.StatusNoContent)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer server.Close()

	port := server.Listener.Addr().(*net.TCPAddr).Port
	endpoint := core.ClashAPIEndpoint{Port: uint16(port), Secret: "test"}

	prober := NewLatencyProber(NewHub("", SystemClock), SystemClock)
	defer prober.Reset()
	prober.SetTunnelSource(func() []string {
		mu.Lock()
		defer mu.Unlock()
		return append([]string(nil), tunnels...)
	})
	prober.SetGroupSource(func() map[string]core.ManagedGroup {
		return map[string]core.ManagedGroup{
			"main": {Policy: "firstLive", Members: []string{"a", "c"}},
		}
	})

	waitFor := func(cond func() bool) {
		t.Helper()
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			if cond() {
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatal("timed out waiting for prober")
	}

	// Fresh start probes both a and b.
	prober.Start(endpoint)
	waitFor(func() bool {
		samples := prober.Current()
		return samples["a"].Milliseconds != nil && samples["b"].Milliseconds != nil
	})

	// Restart with b disabled and c added: keep a untouched, drop b, probe only c,
	// and still re-apply first-live selector on the restarted engine.
	prober.Pause()
	mu.Lock()
	tunnels = []string{"a", "c"}
	selected = nil
	mu.Unlock()

	prober.Start(endpoint)
	waitFor(func() bool {
		samples := prober.Current()
		mu.Lock()
		selCount := len(selected)
		mu.Unlock()
		return samples["c"].Milliseconds != nil && selCount > 0
	})

	samples := prober.Current()
	if _, ok := samples["b"]; ok {
		t.Fatalf("disabled tunnel b should be pruned, got %+v", samples)
	}
	if samples["a"].Milliseconds == nil || *samples["a"].Milliseconds != 42 {
		t.Fatalf("expected tunnel a sample to survive restart, got %+v", samples["a"])
	}
	if samples["c"].Milliseconds == nil || *samples["c"].Milliseconds != 61 {
		t.Fatalf("expected newly enabled tunnel c to be probed, got %+v", samples["c"])
	}

	mu.Lock()
	probedA, probedC := probed["t-a"], probed["t-c"]
	mu.Unlock()
	if probedA != 1 {
		t.Fatalf("expected untouched tunnel a not to be re-probed on restart, got %d probes", probedA)
	}
	if probedC != 1 {
		t.Fatalf("expected new tunnel c to be probed once on restart, got %d probes", probedC)
	}

	// Turn Off (Reset) clears everything.
	prober.Reset()
	if len(prober.Current()) != 0 {
		t.Fatalf("expected Reset to clear all samples, got %+v", prober.Current())
	}
}

func TestLatencyProberOnDemandProbeHost(t *testing.T) {
	gate := make(chan struct{})
	started := make(chan struct{}, 1)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/proxies/g-grp/delay":
			if r.URL.Query().Get("url") != "https://example.com/" {
				http.Error(w, "bad url", http.StatusBadRequest)
				return
			}
			_, _ = w.Write([]byte(`{"delay":145}`))
		case "/proxies/g-grp":
			_, _ = w.Write([]byte(`{"now":"t-m1","all":["t-m1"]}`))
		case "/proxies/direct/delay":
			switch r.URL.Query().Get("url") {
			case "https://slow.example/":
				started <- struct{}{}
				<-gate
				_, _ = w.Write([]byte(`{"delay":88}`))
			case "https://timeout.example/":
				w.WriteHeader(http.StatusGatewayTimeout)
				_, _ = w.Write([]byte(`{"message":"context deadline exceeded"}`))
			default:
				w.WriteHeader(http.StatusServiceUnavailable)
				_, _ = w.Write([]byte(`{"message":"connection refused"}`))
			}
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	var port int
	_, _ = fmt.Sscanf(server.URL, "http://127.0.0.1:%d", &port)
	endpoint := core.ClashAPIEndpoint{Port: uint16(port), Secret: "sec"}
	hub := NewHub("", SystemClock)
	prober := NewLatencyProber(hub, SystemClock)

	// Group probe returns delay + activeMember.
	res := prober.ProbeHost(context.Background(), core.ValidatedProbe{Host: "example.com", ExitTag: "g-grp", IsGroup: true}, endpoint)
	if !res.OK || res.Milliseconds == nil || *res.Milliseconds != 145 || res.ActiveMember != "m1" {
		t.Fatalf("group probe = %+v", res)
	}

	// Timeout classification.
	res = prober.ProbeHost(context.Background(), core.ValidatedProbe{Host: "timeout.example", ExitTag: "direct"}, endpoint)
	if res.OK || res.Error != core.ProbeErrorTimeout {
		t.Fatalf("timeout probe = %+v", res)
	}

	// Failed classification with message.
	res = prober.ProbeHost(context.Background(), core.ValidatedProbe{Host: "refused.example", ExitTag: "direct"}, endpoint)
	if res.OK || res.Error != core.ProbeErrorFailed || res.Message != "connection refused" {
		t.Fatalf("refused probe = %+v", res)
	}

	// Rate-limit: second concurrent probe returns busy.
	done := make(chan core.ProbeResult, 1)
	go func() {
		done <- prober.ProbeHost(context.Background(), core.ValidatedProbe{Host: "slow.example", ExitTag: "direct"}, endpoint)
	}()
	<-started
	busy := prober.ProbeHost(context.Background(), core.ValidatedProbe{Host: "example.com", ExitTag: "direct"}, endpoint)
	close(gate)
	first := <-done
	if busy.OK || busy.Error != core.ProbeErrorBusy {
		t.Fatalf("concurrent probe should be busy, got %+v", busy)
	}
	if !first.OK || first.Milliseconds == nil || *first.Milliseconds != 88 {
		t.Fatalf("first probe = %+v", first)
	}
}

type fakeClock struct {
	mu  sync.Mutex
	now time.Time
}

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *fakeClock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now = c.now.Add(d)
}

func (c *fakeClock) After(d time.Duration) <-chan time.Time { return time.After(d) }

func TestLatencyProberFallbackStickyAndRecovery(t *testing.T) {
	var (
		mu          sync.Mutex
		requests    []string
		primaryFail = true
	)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		probeTarget := r.URL.Query().Get("url")
		mu.Lock()
		requests = append(requests, probeTarget)
		failPrimary := primaryFail
		mu.Unlock()
		if probeTarget == core.ProbeURL && failPrimary {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		_, _ = w.Write([]byte(`{"delay":75}`))
	}))
	defer server.Close()

	port := server.Listener.Addr().(*net.TCPAddr).Port
	endpoint := core.ClashAPIEndpoint{Port: uint16(port), Secret: "s"}
	clock := &fakeClock{now: time.Date(2026, 12, 25, 12, 0, 0, 0, time.UTC)}
	hub := NewHub(t.TempDir(), clock)
	defer hub.Close()
	prober := NewLatencyProber(hub, clock)
	defer prober.Reset()
	prober.SetTunnelSource(func() []string { return []string{"a"} })
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	prober.mu.Lock()
	prober.cancel = cancel
	prober.activeEndpoint = &endpoint
	prober.mu.Unlock()

	// Round 1: primary fails, fallback succeeds -> sticky started.
	prober.round(ctx, endpoint, 0, false)
	mu.Lock()
	r1 := append([]string(nil), requests...)
	requests = nil
	mu.Unlock()
	if len(r1) != 2 || r1[0] != core.ProbeURL || r1[1] != core.ProbeFallbackURL {
		t.Fatalf("round 1 requests = %v", r1)
	}

	// Round 2 (within 300s): sticky tries fallback first and stops on success.
	clock.Advance(30 * time.Second)
	prober.round(ctx, endpoint, 0, false)
	mu.Lock()
	r2 := append([]string(nil), requests...)
	requests = nil
	primaryFail = false
	mu.Unlock()
	if len(r2) != 1 || r2[0] != core.ProbeFallbackURL {
		t.Fatalf("round 2 sticky requests = %v", r2)
	}

	// Round 3 (after 300s expiry): tries primary first, succeeds -> recovery logged.
	clock.Advance(time.Duration(core.ProbeFallbackStickySeconds) * time.Second)
	prober.round(ctx, endpoint, 0, false)
	mu.Lock()
	r3 := append([]string(nil), requests...)
	mu.Unlock()
	if len(r3) != 1 || r3[0] != core.ProbeURL {
		t.Fatalf("round 3 recovery requests = %v", r3)
	}

	hub.Flush()
	logs := strings.Join(hub.Tails(50)[DaemonSource], "\n")
	if !strings.Contains(logs, "probe: t-a primary failed, using fallback") {
		t.Errorf("missing switchedToFallback log:\n%s", logs)
	}
	if !strings.Contains(logs, "probe: t-a primary reachable again") {
		t.Errorf("missing returnedToPrimary log:\n%s", logs)
	}
}

func TestLatencyProberCustomURLNoFallbackAndLiveRestart(t *testing.T) {
	const customURL = "https://custom.example/204"
	var (
		mu       sync.Mutex
		requests []string
		customOK bool
	)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		target := r.URL.Query().Get("url")
		mu.Lock()
		requests = append(requests, target)
		ok := customOK
		mu.Unlock()
		if target == customURL && !ok {
			w.WriteHeader(http.StatusBadGateway)
			return
		}
		_, _ = w.Write([]byte(`{"delay":33}`))
	}))
	defer server.Close()

	port := server.Listener.Addr().(*net.TCPAddr).Port
	endpoint := core.ClashAPIEndpoint{Port: uint16(port), Secret: "s"}
	hub := NewHub("", SystemClock)
	prober := NewLatencyProber(hub, SystemClock)
	defer prober.Reset()
	prober.SetTunnelSource(func() []string { return []string{"a"} })

	waitFor := func(cond func() bool) {
		t.Helper()
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			if cond() {
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatal("timed out waiting for prober")
	}

	// Start in default mode and confirm sample exists.
	prober.Start(endpoint)
	waitFor(func() bool { return prober.Current()["a"].Milliseconds != nil })

	// Set custom URL while running: resets streaks/sticky and re-probes immediately (onlyMissing=false)
	// with no fallback to Cloudflare or Google.
	mu.Lock()
	requests = nil
	mu.Unlock()
	prober.SetProbeURL("  HTTPS://custom.example/204  ")
	waitFor(func() bool {
		sample, ok := prober.Current()["a"]
		return ok && sample.Milliseconds == nil && sample.FailedInARow == 1
	})
	mu.Lock()
	gotReqs := append([]string(nil), requests...)
	requests = nil
	customOK = true
	mu.Unlock()
	for _, u := range gotReqs {
		if u != customURL {
			t.Fatalf("custom mode leaked fallback request to %q (all: %v)", u, gotReqs)
		}
	}
	if len(gotReqs) == 0 {
		t.Fatal("SetProbeURL did not trigger an immediate re-probe")
	}
}

func TestLatencyProberFastestHysteresisAndMixedAlignment(t *testing.T) {
	var (
		mu             sync.Mutex
		current        = "t-a"
		puts           []string
		alignmentCalls int
		aPrimaryMs     = 20
		aFallbackMs    = 160
		bFallbackMs    = 80
		aPrimaryFail   = false
		aFallbackFail  = false
		bPrimaryFail   = true
	)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/delay"):
			tag := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/proxies/"), "/delay")
			target := r.URL.Query().Get("url")
			mu.Lock()
			defer mu.Unlock()
			if tag == "t-a" {
				if target == core.ProbeURL {
					if aPrimaryFail {
						w.WriteHeader(http.StatusServiceUnavailable)
						return
					}
					fmt.Fprintf(w, `{"delay":%d}`, aPrimaryMs)
					return
				}
				if target == core.ProbeFallbackURL {
					alignmentCalls++
					if aFallbackFail {
						w.WriteHeader(http.StatusServiceUnavailable)
						return
					}
					fmt.Fprintf(w, `{"delay":%d}`, aFallbackMs)
					return
				}
			}
			if tag == "t-b" {
				if target == core.ProbeURL && bPrimaryFail {
					w.WriteHeader(http.StatusServiceUnavailable)
					return
				}
				fmt.Fprintf(w, `{"delay":%d}`, bFallbackMs)
				return
			}
			w.WriteHeader(http.StatusNotFound)
		case r.Method == http.MethodGet && r.URL.Path == "/proxies/g-fast":
			mu.Lock()
			now := current
			mu.Unlock()
			fmt.Fprintf(w, `{"type":"Selector","name":"g-fast","now":"%s","all":["t-a","t-b"]}`, now)
		case r.Method == http.MethodPut && r.URL.Path == "/proxies/g-fast":
			var body struct {
				Name string `json:"name"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			mu.Lock()
			current = body.Name
			puts = append(puts, body.Name)
			mu.Unlock()
			w.WriteHeader(http.StatusNoContent)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer server.Close()

	port := server.Listener.Addr().(*net.TCPAddr).Port
	endpoint := core.ClashAPIEndpoint{Port: uint16(port), Secret: "s"}
	clock := &fakeClock{now: time.Date(2026, 12, 25, 12, 0, 0, 0, time.UTC)}
	prober := NewLatencyProber(NewHub("", clock), clock)
	defer prober.Reset()
	prober.SetTunnelSource(func() []string { return []string{"a", "b"} })
	prober.SetGroupSource(func() map[string]core.ManagedGroup {
		return map[string]core.ManagedGroup{
			"fast": {Policy: "fastest", Members: []string{"a", "b"}},
		}
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	prober.mu.Lock()
	prober.cancel = cancel
	prober.activeEndpoint = &endpoint
	prober.mu.Unlock()

	// Round 1 (mixed endpoints): a=20ms (primary), b=80ms (fallback). Alignment re-probes
	// a on fallback -> 160ms, so b wins (160 - 80 > 50). Tracker sample for a stays 20ms.
	prober.round(ctx, endpoint, 0, false)
	mu.Lock()
	gotPuts, gotAlign := append([]string(nil), puts...), alignmentCalls
	puts = nil
	mu.Unlock()
	if gotAlign != 1 {
		t.Fatalf("expected 1 alignment probe for t-a, got %d", gotAlign)
	}
	if len(gotPuts) != 1 || gotPuts[0] != "t-b" {
		t.Fatalf("expected switch to t-b after alignment, got %v", gotPuts)
	}
	if sampleA := prober.Current()["a"]; sampleA.Milliseconds == nil || *sampleA.Milliseconds != 20 || len(sampleA.History) != 1 {
		t.Fatalf("alignment probe mutated tracker for a: %+v", sampleA)
	}

	// Retry clears a's endpoint but keeps its 20 ms sample. A startup round
	// must not rank that sample against b's 80 ms fallback.
	prober.Retry("a")
	prober.round(ctx, endpoint, 0, true)
	mu.Lock()
	gotPuts = append([]string(nil), puts...)
	mu.Unlock()
	if len(gotPuts) != 0 {
		t.Fatalf("switched with an unknown probe endpoint: %v", gotPuts)
	}

	// Round 2 (both fallback, within tolerance): a=40ms, b=80ms (delta=40 <= 50) -> keep t-b.
	mu.Lock()
	aFallbackMs = 40
	aPrimaryFail = true
	mu.Unlock()
	clock.Advance(10 * time.Second)
	prober.round(ctx, endpoint, 0, false)
	mu.Lock()
	gotPuts = append([]string(nil), puts...)
	mu.Unlock()
	if len(gotPuts) != 0 {
		t.Fatalf("hysteresis should keep t-b within 50ms, got puts %v", gotPuts)
	}

	// Round 3 (beyond tolerance): a=20ms, b=80ms (delta=60 > 50) -> switch to t-a.
	mu.Lock()
	aFallbackMs = 20
	mu.Unlock()
	clock.Advance(10 * time.Second)
	prober.round(ctx, endpoint, 0, false)
	mu.Lock()
	gotPuts = append([]string(nil), puts...)
	mu.Unlock()
	if len(gotPuts) != 1 || gotPuts[0] != "t-a" {
		t.Fatalf("expected switch to t-a beyond 50ms, got %v", gotPuts)
	}

	// Only a reaches primary and only b reaches fallback. Neither latency can win.
	for _, tc := range []struct {
		current string
		a, b    int
		wantPut string
	}{
		{"t-b", 20, 120, ""},
		{"t-a", 120, 20, ""},
		{"t-gone", 120, 20, "t-a"}, // No live current: use group order.
	} {
		mu.Lock()
		current, puts, alignmentCalls = tc.current, nil, 0
		aPrimaryFail, aFallbackFail = false, true
		aPrimaryMs, bFallbackMs = tc.a, tc.b
		mu.Unlock()
		prober.Retry("a")
		clock.Advance(10 * time.Second)
		prober.round(ctx, endpoint, 0, false)
		mu.Lock()
		got, calls := strings.Join(puts, ","), alignmentCalls
		mu.Unlock()
		if calls != 1 || got != tc.wantPut {
			t.Errorf("current %s: alignment attempts = %d, PUT = %q, want 1 and %q", tc.current, calls, got, tc.wantPut)
		}
		if a := prober.Current()["a"]; a.Milliseconds == nil || *a.Milliseconds != tc.a || a.FailedInARow != 0 {
			t.Errorf("failed alignment affected reachability: %+v", a)
		}
	}
}
