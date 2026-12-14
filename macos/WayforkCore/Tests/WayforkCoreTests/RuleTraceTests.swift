import Foundation
import Testing
import WayforkCore

private func makeTunnel(_ name: String, slot: Int, enabled: Bool = true) -> Tunnel {
    Tunnel(
        name: name,
        isEnabled: enabled,
        slot: slot,
        kind: .openVPN(
            OpenVPNMeta(
                remotes: [Remote(host: "vpn.example.net", port: 1194, proto: "udp")],
                needsCredentials: false,
                needsKeyPassphrase: false,
                configHash: "hash"
            ))
    )
}

@Test func ruleTraceIgnoresPlainSearchTermsAndWildcards() {
    let store = Store.empty
    #expect(RuleTrace.evaluate("", in: store) == nil)
    #expect(RuleTrace.evaluate("openai", in: store) == nil)
    #expect(RuleTrace.evaluate("*.openai.com", in: store) == nil)
    #expect(RuleTrace.evaluate("not a host", in: store) == nil)
}

@Test func ruleTraceDirectListAndDirectPinWinOverEarlierTunnelLists() throws {
    let germany = makeTunnel("Germany", slot: 1)
    let work = makeTunnel("Work", slot: 2)
    let aiList = RuleList(name: "AI", target: .exit(.tunnel(germany.id)))
    let directList = RuleList(name: "Banks", target: .exit(.direct))
    let workList = RuleList(name: "Work", target: .exit(.tunnel(work.id)))

    let aiBank = Rule(pattern: "bank.example", match: .suffix, listID: aiList.id)
    let directBank = Rule(pattern: "bank.example", match: .suffix, listID: directList.id)
    let workApi = Rule(pattern: "api.example", match: .suffix, listID: workList.id)
    let pinnedDirectApi = Rule(
        pattern: "api.example", match: .suffix, target: .direct, listID: workList.id)

    let store = Store(
        tunnels: [germany, work],
        rules: [aiBank, workApi, pinnedDirectApi, directBank],
        lists: [aiList, workList, directList]
    )

    let bank = try #require(RuleTrace.evaluate("https://sub.bank.example/login", in: store))
    #expect(bank.query == "sub.bank.example")
    #expect(bank.kind == .domain)
    #expect(bank.winner?.rule.id == directBank.id)
    #expect(bank.winner?.listID == directList.id)
    #expect(bank.target == .direct)
    #expect(bank.laterMatches.map(\.rule.id) == [aiBank.id])

    let api = try #require(RuleTrace.evaluate("api.example", in: store))
    #expect(api.winner?.rule.id == pinnedDirectApi.id)
    #expect(api.target == .direct)
    #expect(api.laterMatches.map(\.rule.id) == [workApi.id])
}

@Test func ruleTraceRespectsListPriorityAndSkipsPausedListsAndRules() throws {
    let germany = makeTunnel("Germany", slot: 1)
    let finland = makeTunnel("Finland", slot: 2)
    let pausedList = RuleList(name: "Paused", target: .exit(.tunnel(germany.id)), isEnabled: false)
    let first = RuleList(name: "First", target: .exit(.tunnel(germany.id)))
    let second = RuleList(name: "Second", target: .exit(.tunnel(finland.id)))

    let pausedListRule = Rule(pattern: "claude.ai", match: .suffix, listID: pausedList.id)
    let disabledRule = Rule(
        pattern: "claude.ai", match: .suffix, listID: first.id, isEnabled: false)
    let activeSecond = Rule(pattern: "claude.ai", match: .suffix, listID: second.id)

    let store = Store(
        tunnels: [germany, finland],
        rules: [pausedListRule, disabledRule, activeSecond],
        defaultTunnelID: finland.id,
        lists: [pausedList, first, second]
    )

    let hit = try #require(RuleTrace.evaluate("claude.ai", in: store))
    #expect(hit.winner?.rule.id == activeSecond.id)
    #expect(hit.target == .tunnel(finland.id))
    #expect(hit.laterMatches.isEmpty)

    let fallback = try #require(RuleTrace.evaluate("unmatched.example", in: store))
    #expect(fallback.isFallback)
    #expect(fallback.winner == nil)
    #expect(fallback.target == .tunnel(finland.id))
}

@Test func ruleTraceHandlesIPv4CIDRAndTransportNarrowingAndAppCaveat() throws {
    let office = makeTunnel("Office", slot: 1)
    let finland = makeTunnel("Finland", slot: 2)
    let list = RuleList(name: "Corp", target: .exit(.tunnel(office.id)))

    let appRule = Rule(pattern: "/Applications/Terminal.app", match: .app, listID: list.id)
    let udpIP = Rule(
        pattern: "10.8.0.0/16", match: .ip, target: .direct, listID: list.id, network: .udp)
    let broadIP = Rule(pattern: "10.8.0.0/16", match: .ip, listID: list.id)

    let store = Store(
        tunnels: [office, finland],
        rules: [appRule, udpIP, broadIP],
        defaultTunnelID: finland.id,
        lists: [list]
    )

    let ipTrace = try #require(RuleTrace.evaluate("10.8.4.12", in: store))
    #expect(ipTrace.kind == .ip)
    #expect(ipTrace.query == "10.8.4.12")
    #expect(ipTrace.winner?.rule.id == udpIP.id)
    #expect(ipTrace.target == .direct)
    #expect(ipTrace.hasTransportNarrowing)
    #expect(ipTrace.hasRelevantAppRules)
    #expect(ipTrace.laterMatches.map(\.rule.id) == [broadIP.id])

    // Reserved range is not matched by IP rules even if a broad rule existed.
    let loopback = try #require(RuleTrace.evaluate("127.0.0.1", in: store))
    #expect(loopback.isFallback)
    #expect(loopback.hasRelevantAppRules)
    #expect(!loopback.hasTransportNarrowing)
}

@Test func ruleTraceFallbackUsesDirectWhenDefaultExitUnavailable() throws {
    let disabled = makeTunnel("Disabled", slot: 1, enabled: false)
    let store = Store(tunnels: [disabled], defaultTunnelID: disabled.id)
    let result = try #require(RuleTrace.evaluate("example.org", in: store))
    #expect(result.isFallback)
    #expect(result.target == .direct)
}
