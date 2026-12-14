package core

import "time"

// TrafficExit is where a connection left: a tunnel (by id) or everything else.
type TrafficExit struct {
	// Tunnel id; "" means Direct.
	Tunnel string
}

// DirectExit is the exit of `direct`, `block`, DNS and chain-less connections.
var DirectExit = TrafficExit{}

// ExitForChains attributes a connection: a group tag wins over the member it dialled
// through (F16: the group card shows its own traffic), then the first tunnel outbound.
func ExitForChains(chains []string) TrafficExit {
	for _, tag := range chains {
		if id, ok := GroupIDFromOutboundTag(tag); ok {
			return TrafficExit{Tunnel: id}
		}
	}
	for _, tag := range chains {
		if id, ok := TunnelIDFromOutboundTag(tag); ok {
			return TrafficExit{Tunnel: id}
		}
	}
	return DirectExit
}

type trafficBytes struct {
	down, up uint64
}

func (b *trafficBytes) add(other trafficBytes) {
	b.down += other.down
	b.up += other.up
}

// OneWayUDPGrace is how long a UDP flow may keep sending without a single byte back
// before it counts as one-way (H3, docs/design/05-daemon.md "Traffic sampling").
const OneWayUDPGrace = 10 * time.Second

// IsOneWayUDP reports whether a connection is a one-way UDP flow: sent for
// OneWayUDPGrace with nothing back since firstSeenAt (H3). Shared by
// TrafficAccumulator.Ingest (aggregate oneWayUDPFlows) and ConnectionsSnapshot's per-
// connection `oneWay` flag (#2), so the two always agree for the same sample.
func IsOneWayUDP(connection ClashConnection, firstSeenAt, now time.Time) bool {
	return connection.Network == "udp" && connection.Upload > 0 && connection.Download == 0 &&
		now.Sub(firstSeenAt) >= OneWayUDPGrace
}

type trafficSeen struct {
	exit     TrafficExit
	download uint64
	upload   uint64
	// When this connection id was first sampled; the dead-UDP age runs from here (H3).
	firstSeenAt time.Time
}

// TrafficAccumulator turns the cumulative per-connection counters of consecutive
// `/connections` samples into per-exit rates and running totals (docs/design/05-daemon.md,
// "Traffic sampling").
//
// A connection seen in two consecutive samples contributes `now − previous`; one seen for
// the first time contributes its full count; one that disappeared contributes nothing (at
// most a second of a closing connection's bytes is lost). Totals accumulate until Reset;
// RestartConnections forgets the per-connection map for a sing-box restart but keeps the
// totals.
type TrafficAccumulator struct {
	totals        map[TrafficExit]trafficBytes
	ruleTotals    map[string]trafficBytes
	previous      map[string]trafficSeen
	lastSampledAt time.Time
	hasSample     bool
}

// NewTrafficAccumulator starts with nothing seen and zero totals.
func NewTrafficAccumulator() *TrafficAccumulator {
	return &TrafficAccumulator{
		totals:     map[TrafficExit]trafficBytes{},
		ruleTotals: map[string]trafficBytes{},
		previous:   map[string]trafficSeen{},
	}
}

// RestartConnections: sing-box (re)started at `at` — connection ids and counters start
// over, totals stay.
func (a *TrafficAccumulator) RestartConnections(at time.Time) {
	a.previous = map[string]trafficSeen{}
	a.lastSampledAt = at
	a.hasSample = true
}

// Reset: Turn Off — everything back to zero.
func (a *TrafficAccumulator) Reset() {
	a.totals = map[TrafficExit]trafficBytes{}
	a.ruleTotals = map[string]trafficBytes{}
	a.previous = map[string]trafficSeen{}
	a.lastSampledAt = time.Time{}
	a.hasSample = false
}

// Ingest folds one sample in and returns the snapshot to push.
func (a *TrafficAccumulator) Ingest(connections []ClashConnection, now time.Time) TrafficSnapshot {
	interval := 0.0
	if a.hasSample {
		interval = max(0, now.Sub(a.lastSampledAt).Seconds())
	}
	deltas := map[TrafficExit]trafficBytes{}
	open := map[TrafficExit]int{}
	oneWayUDP := map[TrafficExit]int{}
	ruleDeltas := map[string]trafficBytes{}
	ruleOpen := map[string]int{}
	current := make(map[string]trafficSeen, len(connections))
	for _, connection := range connections {
		exit := ExitForChains(connection.Chains)
		delta := trafficBytes{down: connection.Download, up: connection.Upload}
		firstSeenAt := now
		if seen, ok := a.previous[connection.ID]; ok && seen.exit == exit {
			// Counters only grow; a smaller value means the id was reused.
			if connection.Download >= seen.download && connection.Upload >= seen.upload {
				delta = trafficBytes{down: connection.Download - seen.download, up: connection.Upload - seen.upload}
				firstSeenAt = seen.firstSeenAt
			}
		}
		total := deltas[exit]
		total.add(delta)
		deltas[exit] = total
		open[exit]++
		if ruleID, ok := connection.RuleID(); ok {
			// A changed route must not charge the connection's old bytes to the new rule.
			// Counter rollback still means a new lifetime, as for exit totals.
			ruleDelta := trafficBytes{down: connection.Download, up: connection.Upload}
			if seen, ok := a.previous[connection.ID]; ok &&
				connection.Download >= seen.download && connection.Upload >= seen.upload {
				ruleDelta = trafficBytes{down: connection.Download - seen.download, up: connection.Upload - seen.upload}
			}
			rd := ruleDeltas[ruleID]
			rd.add(ruleDelta)
			ruleDeltas[ruleID] = rd
			rt := a.ruleTotals[ruleID]
			rt.add(ruleDelta)
			a.ruleTotals[ruleID] = rt
			ruleOpen[ruleID]++
		}
		if IsOneWayUDP(connection, firstSeenAt, now) {
			oneWayUDP[exit]++
		}
		current[connection.ID] = trafficSeen{
			exit: exit, download: connection.Download, upload: connection.Upload, firstSeenAt: firstSeenAt,
		}
	}
	for exit, delta := range deltas {
		total := a.totals[exit]
		total.add(delta)
		a.totals[exit] = total
	}
	a.previous = current
	a.lastSampledAt = now
	a.hasSample = true

	counters := func(exit TrafficExit) TrafficCounters {
		total := a.totals[exit]
		delta := deltas[exit]
		result := TrafficCounters{
			DownTotal: total.down, UpTotal: total.up, Connections: open[exit],
			OneWayUDPFlows: oneWayUDP[exit],
		}
		if interval > 0 {
			result.DownBytesPerSecond = float64(delta.down) / interval
			result.UpBytesPerSecond = float64(delta.up) / interval
		}
		return result
	}
	tunnels := map[string]TrafficCounters{}
	for exit := range a.totals {
		if exit.Tunnel != "" {
			tunnels[exit.Tunnel] = counters(exit)
		}
	}
	for exit := range open {
		if exit.Tunnel != "" {
			tunnels[exit.Tunnel] = counters(exit)
		}
	}
	rules := map[string]TrafficCounters{}
	for id, total := range a.ruleTotals {
		delta := ruleDeltas[id]
		entry := TrafficCounters{
			DownTotal: total.down, UpTotal: total.up, Connections: ruleOpen[id],
		}
		if interval > 0 {
			entry.DownBytesPerSecond = float64(delta.down) / interval
			entry.UpBytesPerSecond = float64(delta.up) / interval
		}
		rules[id] = entry
	}
	return TrafficSnapshot{
		SampledAt: NewTimestamp(now), Interval: interval, Tunnels: tunnels,
		Direct: counters(DirectExit), Rules: rules,
	}
}

// FirstSeenAtByID snapshots when each currently tracked connection id was first sampled,
// for ConnectionsSnapshot's per-connection `oneWay` flag (#2). Safe to call right after
// Ingest; a connection absent from the result was not in the last sample.
func (a *TrafficAccumulator) FirstSeenAtByID() map[string]time.Time {
	result := make(map[string]time.Time, len(a.previous))
	for id, seen := range a.previous {
		result[id] = seen.firstSeenAt
	}
	return result
}
