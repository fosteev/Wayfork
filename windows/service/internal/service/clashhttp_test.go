package service

import (
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"wayfork/service/internal/core"
)

func TestOneWayUDPIsDebugOnlyOncePerTunnelAndStreak(t *testing.T) {
	hub := NewHub(t.TempDir(), nil)
	defer hub.Close()
	var lines []core.LogLine
	hub.Mirror = func(line core.LogLine) { lines = append(lines, line) }
	s := NewTrafficSampler(hub, nil)
	for _, count := range []int{1, 2, 0, 1} {
		s.warnAboutOneWayUDP(core.TrafficSnapshot{Tunnels: map[string]core.TrafficCounters{
			"a": {OneWayUDPFlows: count}, "b": {OneWayUDPFlows: 1},
		}})
	}
	if len(lines) != 3 {
		t.Fatalf("want two streaks for a and one for b, got %+v", lines)
	}
	for _, line := range lines {
		if line.Level != core.LogLevelDebug || !strings.Contains(line.Message, "one-way udp") {
			t.Errorf("unexpected line sent to the Event Log mirror: %+v", line)
		}
	}
}

type blockSink struct {
	recordingSink
	samples chan core.TrafficSnapshot
}

func (s *blockSink) TrafficChanged(snapshot core.TrafficSnapshot) {
	select {
	case s.samples <- snapshot:
	default:
	}
}

func TestBlockCountingSources(t *testing.T) {
	var streams atomic.Int32
	disconnect := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer test" {
			t.Error("missing loopback credentials")
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		switch r.URL.RequestURI() {
		case "/connections":
			fmt.Fprintln(w, `{"connections":[]}`)
		case "/logs?level=debug":
			attempt := streams.Add(1)
			fmt.Fprintln(w, `{"type":"debug","payload":"[1 0ms] dns: exchange private.test. IN A"}`)
			fmt.Fprintln(w, `{"type":"debug","payload":"[1 0ms] dns: match[0] rule_set=block-ads =\u003e predefined(NXDOMAIN)"}`)
			fmt.Fprintln(w, `{"type":"debug","payload":"[2 0ms] router: match[1] rule_set=block-ads => reject"}`)
			w.(http.Flusher).Flush()
			if attempt == 1 {
				select {
				case <-disconnect:
				case <-r.Context().Done():
				}
				return
			}
			<-r.Context().Done()
		default:
			t.Errorf("unexpected request %s", r.URL)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer server.Close()
	endpoint := core.ClashAPIEndpoint{Port: uint16(server.Listener.Addr().(*net.TCPAddr).Port), Secret: "test"}
	hub := NewHub(t.TempDir(), nil)
	defer hub.Close()
	sink := &blockSink{samples: make(chan core.TrafficSnapshot, 4)}
	hub.Subscribe(sink)
	// Keep every sample on the same day even if this test runs at midnight.
	s := NewTrafficSampler(hub, &fakeClock{now: time.Date(2026, 12, 30, 12, 0, 0, 0, time.UTC)})
	defer s.Reset()
	expect := func(want int) {
		t.Helper()
		timeout := time.After(4 * time.Second)
		for {
			select {
			case snap := <-sink.samples:
				if len(snap.FailedHosts) != 0 {
					t.Fatal("the private stream must not populate failed hosts")
				}
				if snap.BlockedToday != nil && *snap.BlockedToday == want {
					return
				}
			case <-timeout:
				t.Fatalf("no sample with count %d (streams %d)", want, streams.Load())
			}
		}
	}
	const match = "[3 0ms] router: match[1] rule_set=block-ads => reject"
	s.SetBlockCounting(true, core.LogLevelInfo)
	s.Start(endpoint)
	s.Observe(match, core.LogLevelDebug) // Never double count the relay.
	expect(2)
	close(disconnect)
	expect(4) // Reconnected without losing the previous count.
	s.Pause()
	hub.Flush()
	if lines := sink.messages(); len(lines) != 0 {
		t.Fatalf("private stream leaked to the log relay: %v", lines)
	}
	s.SetBlockCounting(true, core.LogLevelDebug)
	s.Start(endpoint)
	s.Observe(match, core.LogLevelDebug)
	expect(5)
	s.Pause()
	for _, mode := range []struct {
		enabled bool
		level   core.LogLevel
	}{{true, core.LogLevelWarning}, {false, core.LogLevelInfo}} {
		s.SetBlockCounting(mode.enabled, mode.level)
		s.Start(endpoint)
		s.Observe(match, core.LogLevelDebug)
		select {
		case snap := <-sink.samples:
			if snap.BlockedToday != nil {
				t.Fatal("unavailable count reported as a number")
			}
		case <-time.After(3 * time.Second):
			t.Fatal("no sample")
		}
		s.Pause()
	}
	if streams.Load() != 2 {
		t.Fatalf("unexpected stream outside Normal: %d", streams.Load())
	}
}
