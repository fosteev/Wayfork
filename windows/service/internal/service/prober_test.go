package service

import (
	"context"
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
	prober.SetGroupSource(func() map[string][]string {
		return map[string][]string{"main": {"a", "c"}}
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
