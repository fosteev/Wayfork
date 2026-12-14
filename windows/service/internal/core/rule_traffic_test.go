package core

import (
	"strings"
	"testing"
	"time"
)

const (
	testRuleFirst  = "00000000-0000-4000-8000-000000000101"
	testRuleSecond = "00000000-0000-4000-8000-000000000102"
)

func ruleFlow(id, ruleID string, down, up uint64, exit, network string) ClashConnection {
	if exit == "" {
		exit = "t-" + clashTunnelA
	}
	if network == "" {
		network = "tcp"
	}
	matched := "final"
	if ruleID != "" {
		matched = "network=" + network + " rule_set=rules-r-" + strings.ToLower(ruleID) + " => route(" + exit + ")"
	}
	return ClashConnection{
		ID: id, Chains: []string{exit}, Upload: up, Download: down, Network: network, Rule: matched,
	}
}

func TestRuleTrafficDecodesSingBoxRouteDescription(t *testing.T) {
	payload := `{"connections":[{"id":"sample","chains":["direct"],"upload":73,"download":131235,"rule":"network=tcp rule_set=rules-r-00000000-0000-4000-8000-000000000101 => route(direct)","rulePayload":"","metadata":{"network":"tcp"}}]}`
	decoded, err := DecodeClashConnections([]byte(payload))
	if err != nil || len(decoded.Connections) != 1 {
		t.Fatalf("decode failed: %v, len=%d", err, len(decoded.Connections))
	}
	conn := decoded.Connections[0]
	if got, ok := conn.RuleID(); !ok || got != testRuleFirst {
		t.Errorf("RuleID = %q, %v; want %q", got, ok, testRuleFirst)
	}
	if conn.Download != 131235 {
		t.Errorf("Download = %d", conn.Download)
	}

	conn.Rule = "rule_set=rules-r-" + strings.ToUpper(testRuleSecond) + " => route(direct)"
	if got, ok := conn.RuleID(); !ok || got != testRuleSecond {
		t.Errorf("broad uppercase RuleID = %q, %v; want %q", got, ok, testRuleSecond)
	}
	conn.Rule = "network=udp rule_set=rules-r-" + testRuleFirst + " => route(direct)"
	if got, ok := conn.RuleID(); !ok || got != testRuleFirst {
		t.Errorf("udp RuleID = %q, %v; want %q", got, ok, testRuleFirst)
	}
}

func TestRuleTrafficRejectsLegacyOrAmbiguousRoutes(t *testing.T) {
	cases := []string{
		"",
		"final",
		"rule_set=rules-direct => route(direct)",
		"rule_set=rules-t-" + testRuleFirst + " => route(direct)",
		"rule_set=rules-r-not-a-uuid => route(direct)",
		"rule_set=[rules-r-" + testRuleFirst + " rules-r-" + testRuleSecond + "] => route(direct)",
		"rule_set=rules-r-" + testRuleFirst + "-suffix => route(direct)",
		"!(rule_set=rules-r-" + testRuleFirst + ") => route(direct)",
		"rule_set=rules-r-" + testRuleFirst + " => reject",
		"domain=rules-r-" + testRuleFirst + " => route(direct)",
	}
	for _, description := range cases {
		conn := ClashConnection{ID: "x", Chains: []string{"direct"}, Rule: description}
		if got, ok := conn.RuleID(); ok {
			t.Errorf("RuleID(%q) = %q, true; want false", description, got)
		}
	}
}

func TestRuleRatesSeparateRowsOnSameExitAndAttributeDirectPins(t *testing.T) {
	accumulator := NewTrafficAccumulator()
	accumulator.RestartConnections(t0)
	snapshot := accumulator.Ingest([]ClashConnection{
		ruleFlow("domain", testRuleFirst, 100, 20, "", "tcp"),
		ruleFlow("app", testRuleSecond, 600, 40, "", "tcp"),
		ruleFlow("udp", testRuleFirst, 50, 10, "", "udp"),
		ruleFlow("final", "", 9000, 0, "", "tcp"),
		ruleFlow("direct-pin", testRuleSecond, 200, 20, "direct", "tcp"),
	}, t0.Add(2*time.Second))

	a, okA := snapshot.CountersForRule(testRuleFirst)
	b, okB := snapshot.CountersForRule(testRuleSecond)
	if !okA || !okB {
		t.Fatalf("rules not supported: okA=%v okB=%v", okA, okB)
	}
	if a.DownBytesPerSecond != 75 || a.UpBytesPerSecond != 15 || a.Connections != 2 {
		t.Errorf("first rule = %+v", a)
	}
	if b.DownBytesPerSecond != 400 || b.UpBytesPerSecond != 30 || b.Connections != 2 {
		t.Errorf("second rule = %+v", b)
	}
	if snapshot.Direct.DownTotal != 200 || snapshot.CountersForTunnel(clashTunnelA).DownTotal != 9750 {
		t.Errorf("exit totals = direct %+v, tunnel %+v", snapshot.Direct, snapshot.CountersForTunnel(clashTunnelA))
	}
	if len(snapshot.Rules) != 2 {
		t.Errorf("len(Rules) = %d, want 2", len(snapshot.Rules))
	}
}

func TestRuleRatesUseDeltasAndDoNotReplayBytesWhenRouteChanges(t *testing.T) {
	accumulator := NewTrafficAccumulator()
	accumulator.RestartConnections(t0)
	accumulator.Ingest([]ClashConnection{ruleFlow("x", testRuleFirst, 1000, 200, "", "tcp")}, t0.Add(time.Second))
	next := accumulator.Ingest([]ClashConnection{ruleFlow("x", testRuleFirst, 1200, 240, "", "tcp")}, t0.Add(3*time.Second))
	a, _ := next.CountersForRule(testRuleFirst)
	if a.DownBytesPerSecond != 100 || a.DownTotal != 1200 {
		t.Errorf("next first rule = %+v", a)
	}
	moved := accumulator.Ingest([]ClashConnection{ruleFlow("x", testRuleSecond, 1250, 250, "direct", "tcp")}, t0.Add(4*time.Second))
	a2, _ := moved.CountersForRule(testRuleFirst)
	b2, _ := moved.CountersForRule(testRuleSecond)
	if !a2.IsIdle() || a2.Connections != 0 {
		t.Errorf("moved old rule = %+v", a2)
	}
	if b2.DownTotal != 50 || b2.UpTotal != 10 {
		t.Errorf("moved new rule = %+v", b2)
	}
}

func TestRuleRatesHandleRollbackDisappearRestartAndReset(t *testing.T) {
	accumulator := NewTrafficAccumulator()
	accumulator.RestartConnections(t0)
	accumulator.Ingest([]ClashConnection{ruleFlow("x", testRuleFirst, 100, 0, "", "tcp")}, t0.Add(time.Second))
	rolledBack := accumulator.Ingest([]ClashConnection{ruleFlow("x", testRuleFirst, 20, 0, "", "tcp")}, t0.Add(2*time.Second))
	r1, _ := rolledBack.CountersForRule(testRuleFirst)
	if r1.DownTotal != 120 || r1.DownBytesPerSecond != 20 {
		t.Errorf("rolled back = %+v", r1)
	}
	gone := accumulator.Ingest(nil, t0.Add(3*time.Second))
	r2, _ := gone.CountersForRule(testRuleFirst)
	if r2.Connections != 0 || !r2.IsIdle() || r2.DownTotal != 120 {
		t.Errorf("gone = %+v", r2)
	}
	accumulator.RestartConnections(t0.Add(4 * time.Second))
	restarted := accumulator.Ingest([]ClashConnection{ruleFlow("new", testRuleFirst, 30, 0, "", "tcp")}, t0.Add(5*time.Second))
	r3, _ := restarted.CountersForRule(testRuleFirst)
	if r3.DownTotal != 150 || r3.DownBytesPerSecond != 30 {
		t.Errorf("restarted = %+v", r3)
	}
	accumulator.Reset()
	reset := accumulator.Ingest(nil, t0.Add(6*time.Second))
	if reset.Rules == nil || len(reset.Rules) != 0 {
		t.Errorf("reset Rules = %#v, want empty non-nil map", reset.Rules)
	}
	if r4, ok := reset.CountersForRule(testRuleFirst); !ok || r4 != (TrafficCounters{}) {
		t.Errorf("reset counters = %+v, ok=%v", r4, ok)
	}
}
