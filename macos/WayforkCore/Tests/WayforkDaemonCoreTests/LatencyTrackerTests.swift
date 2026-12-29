import Foundation
import Testing
import WayforkCore

@testable import WayforkDaemonCore

@Test func latencyTrackerKeepsAWindowAndCountsFailures() {
    var tracker = LatencyTracker()
    let start = Date(timeIntervalSince1970: 1_000_000)
    for i in 0..<15 {
        let at = start.addingTimeInterval(Double(i) * LatencyProbe.interval)
        #expect(tracker.record(tunnel: "work", milliseconds: 50 + i, at: at) == nil)
    }
    let sample = tracker.samples["work"]!
    #expect(sample.history.count == LatencyProbe.historyLength)
    #expect(sample.history.first == 53)
    #expect(sample.milliseconds == 64)
    #expect(sample.failedInARow == 0)
    #expect(!sample.unreachable)
    #expect(sample.lastSuccess == start.addingTimeInterval(14 * LatencyProbe.interval))

    // Two failures are a blip; the third marks the tunnel unreachable, once.
    let later = start.addingTimeInterval(200)
    #expect(tracker.record(tunnel: "work", milliseconds: nil, at: later) == nil)
    #expect(tracker.record(tunnel: "work", milliseconds: nil, at: later) == nil)
    #expect(
        tracker.record(tunnel: "work", milliseconds: nil, at: later)
            == .becameUnreachable(tunnel: "work", failures: 3))
    #expect(tracker.record(tunnel: "work", milliseconds: nil, at: later) == nil)
    let down = tracker.samples["work"]!
    #expect(down.unreachable && down.failedInARow == 4 && down.milliseconds == nil)
    #expect(down.lastSuccess == sample.lastSuccess)
    #expect(down.history.suffix(4).allSatisfy { $0 == nil })

    // Recovery is reported once and clears the streak.
    #expect(
        tracker.record(tunnel: "work", milliseconds: 70, at: later)
            == .recovered(tunnel: "work", milliseconds: 70))
    #expect(tracker.record(tunnel: "work", milliseconds: 71, at: later) == nil)
    #expect(!tracker.samples["work"]!.unreachable)
}

@Test func latencyTrackerResetRetainAndClear() {
    var tracker = LatencyTracker()
    let now = Date()
    for _ in 0..<3 { tracker.record(tunnel: "lab", milliseconds: nil, at: now) }
    tracker.record(tunnel: "home", milliseconds: 180, at: now)
    #expect(tracker.samples["lab"]!.unreachable)
    tracker.resetStreak(tunnel: "lab")
    #expect(!tracker.samples["lab"]!.unreachable)
    #expect(tracker.samples["lab"]!.failedInARow == 0)
    #expect(tracker.samples["lab"]!.history.count == 3)  // the history stays
    tracker.retain(tunnels: ["home"])
    #expect(tracker.samples.keys.sorted() == ["home"])
    tracker.clear()
    #expect(tracker.samples.isEmpty)
}

@Test func clashDelayEndpointAndDecoding() throws {
    let endpoint = ClashAPIEndpoint(port: 9090, secret: "s")
    let url = endpoint.delayURL(
        outboundTag: "t-abc", probeURL: LatencyProbe.url, timeout: LatencyProbe.timeout)
    #expect(url.host == "127.0.0.1" && url.port == 9090 && url.path == "/proxies/t-abc/delay")
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
    #expect(query.first { $0.name == "url" }?.value == "https://cp.cloudflare.com/generate_204")
    #expect(query.first { $0.name == "timeout" }?.value == "5000")
    #expect(try ClashDelay.decode(Data(#"{"delay": 62}"#.utf8)) == 62)
    #expect(throws: (any Error).self) { try ClashDelay.decode(Data(#"{"message":"x"}"#.utf8)) }
}

// MARK: - F16

@Test func clashProxyDecodingAndSelectBody() throws {
    let endpoint = ClashAPIEndpoint(port: 9090, secret: "s")
    #expect(endpoint.proxyURL(outboundTag: "g-abc").path == "/proxies/g-abc")
    let proxy = try ClashProxy.decode(
        Data(
            #"{"type":"Selector","name":"g-abc","now":"t-one","all":["t-one","t-two"],"history":[]}"#
                .utf8))
    #expect(proxy.now == "t-one" && proxy.all == ["t-one", "t-two"])
    let bare = try ClashProxy.decode(Data(#"{"type":"URLTest","name":"g-abc"}"#.utf8))
    #expect(bare.now == nil && bare.all.isEmpty)
    #expect(throws: (any Error).self) { try ClashProxy.decode(Data("[]".utf8)) }
    let body = try JSONSerialization.jsonObject(with: ClashProxy.selectBody(memberTag: "t-two"))
    #expect(body as? [String: String] == ["name": "t-two"])
}

@Test func firstLiveWantsTheFirstMemberWhoseProbePassed() {
    let samples: [String: LatencySample] = [
        "a": LatencySample(milliseconds: nil, failedInARow: 1),
        "b": LatencySample(milliseconds: 80),
        "c": LatencySample(milliseconds: 20),
    ]
    #expect(GroupSelection.wantedMember(order: ["a", "b", "c"], samples: samples) == "b")
    #expect(GroupSelection.wantedMember(order: ["c", "b"], samples: samples) == "c")
    // A member without a sample yet is not live; nothing passing leaves the selector alone.
    #expect(GroupSelection.wantedMember(order: ["a", "x"], samples: samples) == nil)
}

@Test func fastestGroupSelectionUsesLatencyOrderAndTolerance() {
    // Picks lowest latency.
    #expect(
        GroupSelection.wantedFastestMember(
            order: ["a", "b", "c"], latencies: ["a": 120, "b": 40, "c": 90], current: nil)
            == "b")
    // Ties broken by member order.
    #expect(
        GroupSelection.wantedFastestMember(
            order: ["a", "b", "c"], latencies: ["a": 50, "b": 50, "c": 80], current: nil)
            == "a")
    // Hysteresis keeps current at exact tolerance boundary (50 ms).
    #expect(
        GroupSelection.wantedFastestMember(
            order: ["a", "b"], latencies: ["a": 40, "b": 90], current: "b", tolerance: 50)
            == "b")
    // Switches when faster member beats current by more than tolerance.
    #expect(
        GroupSelection.wantedFastestMember(
            order: ["a", "b"], latencies: ["a": 39, "b": 90], current: "b", tolerance: 50)
            == "a")
    // Dead current or current removed from order switches immediately.
    #expect(
        GroupSelection.wantedFastestMember(
            order: ["a", "b"], latencies: ["a": 120], current: "b", tolerance: 50)
            == "a")
    #expect(
        GroupSelection.wantedFastestMember(
            order: ["a", "b"], latencies: ["a": 120, "gone": 100], current: "gone", tolerance: 50)
            == "a")
    // No live members leaves selector alone.
    #expect(
        GroupSelection.wantedFastestMember(
            order: ["a", "b"], latencies: [:], current: "a")
            == nil)
}

@Test func fastestKeepsLiveMemberOrFailsOverInOrderWithoutACommonEndpoint() {
    let ms = ["a": 20, "b": 120]
    // Either member can be current. The 100 ms difference spans two endpoints.
    for current in ["a", "b"] {
        #expect(
            GroupSelection.wantedFastestMember(
                order: ["a", "b"], latencies: ms, current: current, sameEndpoint: false)
                == current)
    }
    #expect(
        GroupSelection.wantedFastestMember(
            order: ["down", "b", "a"], latencies: ms, current: "down", sameEndpoint: false)
            == "b")
    #expect(
        GroupSelection.wantedFastestMember(
            order: ["down", "b"], latencies: ms, current: "a", sameEndpoint: false)
            == "b")
    #expect(
        GroupSelection.wantedFastestMember(
            order: ["a", "b"], latencies: [:], current: nil, sameEndpoint: false) == nil)
}

@Test func probeFallbackTrackerFollowsStickyAndRecoveryRules() {
    var fallback = ProbeFallbackTracker()
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    // Custom mode never falls back or uses sticky state.
    #expect(
        fallback.attemptOrder(for: "t1", customURL: "https://custom.example/204", at: t0)
            == ["https://custom.example/204"])
    #expect(fallback.endpointOrder(for: "t1", at: t0) == [.primary, .fallback])

    // Primary succeeds: stays primary-first, records lastEndpoint, no transition.
    #expect(
        fallback.record(tunnel: "t1", succeededWith: .primary, primaryFailed: false, at: t0)
            == nil)
    #expect(fallback.lastEndpoint["t1"] == .primary)
    #expect(fallback.preferFallbackUntil["t1"] == nil)

    // Primary fails, fallback succeeds: sticky for 300s, one-time transition.
    let t1 = t0.addingTimeInterval(10)
    #expect(
        fallback.record(tunnel: "t1", succeededWith: .fallback, primaryFailed: true, at: t1)
            == .switchedToFallback(tunnel: "t1"))
    #expect(fallback.lastEndpoint["t1"] == .fallback)
    #expect(
        fallback.preferFallbackUntil["t1"]
            == t1.addingTimeInterval(LatencyProbe.fallbackStickyInterval))

    // While sticky is active, order flips to [fallback, primary]; fallback success does not
    // repeat transition or extend expiry.
    let t2 = t1.addingTimeInterval(100)
    #expect(fallback.endpointOrder(for: "t1", at: t2) == [.fallback, .primary])
    #expect(
        fallback.record(tunnel: "t1", succeededWith: .fallback, primaryFailed: false, at: t2)
            == nil)
    #expect(
        fallback.preferFallbackUntil["t1"]
            == t1.addingTimeInterval(LatencyProbe.fallbackStickyInterval))

    // Sticky expires at exact TTL boundary: order reverts to [primary, fallback].
    let expired = t1.addingTimeInterval(LatencyProbe.fallbackStickyInterval)
    #expect(fallback.endpointOrder(for: "t1", at: expired) == [.primary, .fallback])
    // Primary succeeds after expiry: clears sticky and reports return once.
    #expect(
        fallback.record(tunnel: "t1", succeededWith: .primary, primaryFailed: false, at: expired)
            == .returnedToPrimary(tunnel: "t1"))
    #expect(fallback.preferFallbackUntil["t1"] == nil)
    #expect(fallback.lastEndpoint["t1"] == .primary)
    #expect(
        fallback.record(tunnel: "t1", succeededWith: .primary, primaryFailed: false, at: expired)
            == nil)

    // Both fail clears sticky and lastEndpoint so recovery tries primary first.
    let t3 = expired.addingTimeInterval(10)
    #expect(
        fallback.record(tunnel: "t1", succeededWith: .fallback, primaryFailed: true, at: t3)
            == .switchedToFallback(tunnel: "t1"))
    #expect(
        fallback.record(
            tunnel: "t1", succeededWith: nil, primaryFailed: true, at: t3.addingTimeInterval(10))
            == nil)
    #expect(fallback.preferFallbackUntil["t1"] == nil)
    #expect(fallback.lastEndpoint["t1"] == nil)
    #expect(
        fallback.endpointOrder(for: "t1", at: t3.addingTimeInterval(20)) == [.primary, .fallback])

    // LatencyTracker resetStreak / retain / clear clear sticky fallback state too.
    var tracker = LatencyTracker()
    tracker.recordFallback(tunnel: "a", succeededWith: .fallback, primaryFailed: true, at: t0)
    tracker.recordFallback(tunnel: "b", succeededWith: .fallback, primaryFailed: true, at: t0)
    tracker.resetStreak(tunnel: "a")
    #expect(tracker.fallback.preferFallbackUntil["a"] == nil)
    #expect(tracker.fallback.lastEndpoint["a"] == nil)
    #expect(tracker.fallback.preferFallbackUntil["b"] != nil)
    tracker.retain(tunnels: ["c"])
    #expect(tracker.fallback.preferFallbackUntil.isEmpty)
    tracker.recordFallback(tunnel: "c", succeededWith: .fallback, primaryFailed: true, at: t0)
    tracker.clear()
    #expect(tracker.fallback.preferFallbackUntil.isEmpty)
    #expect(tracker.fallback.lastEndpoint.isEmpty)
}
