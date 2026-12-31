import Foundation
import Testing

@testable import WayforkCore

private let bundlePath = "/Applications/Wayfork.app"
private let homeUUID = "00000000-0000-4000-8000-0000000000aa"
private let wireGuardPrivateKey = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="
private let wireGuardPublicKey = "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8="
private let shadowsocksID = UUID(uuidString: "00000000-0000-4000-8000-000000000011")!
private let trojanID = UUID(uuidString: "00000000-0000-4000-8000-000000000012")!
private let vmessID = UUID(uuidString: "00000000-0000-4000-8000-000000000013")!
private let vmessUUID = "00000000-0000-4000-8000-000000000014"

private func json(_ text: String) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
}

private func twoTunnelStore() -> Store {
    Fixtures.store(rules: [
        Rule(pattern: "example.com", tunnelID: Fixtures.workID),
        Rule(pattern: "api.other.com", match: .exact, tunnelID: Fixtures.workID),
        Rule(pattern: "*.cdn.example.com", match: .wildcard, tunnelID: Fixtures.homeID),
        Rule(pattern: "disabled.example", tunnelID: Fixtures.homeID, isEnabled: false),
    ])
}

private func input(
    _ store: Store, uuids: [UUID: String] = [Fixtures.homeID: homeUUID],
    wireGuardKeys: [UUID: WireGuardSecrets] = [:],
    passwords: [UUID: String] = [:], vmessUUIDs: [UUID: String] = [:],
    resolved: [String: [String]] = [:], systemDNS: [String] = [], network: [String] = [],
    blockList: Bool = false
) -> SingBoxConfigGenerator.Input {
    SingBoxConfigGenerator.Input(
        store: store, vlessUUIDs: uuids, wireGuardKeys: wireGuardKeys, passwords: passwords,
        vmessUUIDs: vmessUUIDs,
        openVPNBinaryPath: RuntimePlanBuilder.openVPNBinaryPath(bundlePath: bundlePath),
        resolvedServerAddresses: resolved, systemDNSServers: systemDNS,
        networkResolvers: network,
        blockListPath: blockList ? RuntimePlanBuilder.blockListPath(bundlePath: bundlePath) : nil)
}

// Historical F8/F10/F11/F16/F23 structural assertions use the frozen migration oracle.
// Current F24 output is covered by the golden/check tests and RuleListTests.
private func generate(
    _ store: Store, uuids: [UUID: String] = [Fixtures.homeID: homeUUID],
    wireGuardKeys: [UUID: WireGuardSecrets] = [:],
    passwords: [UUID: String] = [:], vmessUUIDs: [UUID: String] = [:],
    resolved: [String: [String]] = [:], systemDNS: [String] = [], network: [String] = []
) -> SingBoxConfigGenerator.Output {
    FrozenF23Generator.generate(
        input(
            store, uuids: uuids, wireGuardKeys: wireGuardKeys, passwords: passwords,
            vmessUUIDs: vmessUUIDs, resolved: resolved,
            systemDNS: systemDNS, network: network))
}

/// Everything the generator consumed for a golden variant, recorded as `input.json` next to
/// the outputs so the Windows client's Dart port replays the same case byte for byte.
/// `openVPNBinaryPath` is the macOS bundle path and appears verbatim in `sing-box.json`.
private struct GoldenInput: Codable {
    var store: Store
    var vlessUUIDs: [String: String]
    var wireGuardKeys: [String: WireGuardSecrets]?
    var passwords: [String: String]?
    var vmessUUIDs: [String: String]?
    var openVPNBinaryPath: String
    var resolvedServerAddresses: [String: [String]]
    var systemDNSServers: [String]
    var networkResolvers: [String]
    /// F18; absent in records written before it.
    var blockListPath: String?

    init(_ input: SingBoxConfigGenerator.Input) {
        store = input.store
        // configVariants numbers membership and rows before rendering: IDs are F24 inputs.
        vlessUUIDs = Dictionary(
            uniqueKeysWithValues: input.vlessUUIDs.map {
                ($0.key.uuidString.lowercased(), $0.value)
            })
        let keys = Dictionary(
            uniqueKeysWithValues: input.wireGuardKeys.map {
                ($0.key.uuidString.lowercased(), $0.value)
            })
        wireGuardKeys = keys.isEmpty ? nil : keys
        let passwords = Dictionary(
            uniqueKeysWithValues: input.passwords.map {
                ($0.key.uuidString.lowercased(), $0.value)
            })
        self.passwords = passwords.isEmpty ? nil : passwords
        let vmessUUIDs = Dictionary(
            uniqueKeysWithValues: input.vmessUUIDs.map {
                ($0.key.uuidString.lowercased(), $0.value)
            })
        self.vmessUUIDs = vmessUUIDs.isEmpty ? nil : vmessUUIDs
        openVPNBinaryPath = input.openVPNBinaryPath
        blockListPath = input.blockListPath
        resolvedServerAddresses = input.resolvedServerAddresses
        systemDNSServers = input.systemDNSServers
        networkResolvers = input.networkResolvers
    }

    func encoded() throws -> String {
        String(decoding: try JSONCoding.prettyEncoder.encode(self), as: UTF8.self) + "\n"
    }
}

private func wireGuardStore(host: String, isDefault: Bool = false) -> Store {
    var store = twoTunnelStore()
    store.tunnels[1].kind = .wireGuard(
        WireGuardMeta(
            addresses: ["10.9.0.2/32"],
            peers: [
                WireGuardPeer(
                    host: host, port: 51820, publicKey: wireGuardPublicKey,
                    allowedIPs: ["0.0.0.0/0"], keepalive: 25)
            ],
            mtu: 1420,
            discoveredDNS: ["10.9.0.1"]))
    if isDefault { store.defaultTunnelID = Fixtures.homeID }
    return store
}

private let wireGuardKeys = [
    Fixtures.homeID: WireGuardSecrets(privateKey: wireGuardPrivateKey)
]

private func proxyLinksStore() -> Store {
    var store = twoTunnelStore()
    store.tunnels += [
        Tunnel(
            id: shadowsocksID, name: "Shadowsocks", slot: 2,
            kind: .shadowsocks(
                ShadowsocksMeta(
                    server: "ss.example.net", port: 8388, method: "aes-256-gcm")),
            createdAt: Fixtures.date),
        Tunnel(
            id: trojanID, name: "Trojan", slot: 3,
            kind: .trojan(
                TrojanMeta(
                    server: "trojan.example.net", port: 443, security: .tls,
                    sni: "sni.example.net", fingerprint: "chrome", alpn: ["h2"],
                    transport: .ws(path: "/socket", host: "host.example.net"))),
            createdAt: Fixtures.date),
        Tunnel(
            id: vmessID, name: "VMess", slot: 4,
            kind: .vmess(
                VMessMeta(
                    server: "vmess.example.net", port: 443, security: "auto",
                    tlsSecurity: .tls, sni: "vmess.example.net",
                    transport: .grpc(serviceName: "wayfork"))),
            createdAt: Fixtures.date),
    ]
    store.rules += [
        Rule(pattern: "ss.example", tunnelID: shadowsocksID),
        Rule(pattern: "trojan.example", tunnelID: trojanID),
        Rule(pattern: "vmess.example", tunnelID: vmessID),
    ]
    return store
}

@Test func theDirectResolverNamesTheNetworkResolverInsteadOfAskingDHCP() throws {
    let explicit = try json(
        generate(twoTunnelStore(), network: ["192.168.31.1", "1.1.1.1"]).config)
    let servers = try #require((explicit["dns"] as? [String: Any])?["servers"] as? [[String: Any]])
    let direct = try #require(servers.first { $0["tag"] as? String == "dns-direct" })
    #expect(direct["type"] as? String == "udp")
    #expect(direct["server"] as? String == "192.168.31.1")
    // sing-box 1.13 refuses `detour: direct` on a DNS server ("empty direct outbound").
    #expect(direct["detour"] == nil)
    // Nothing known about the network: sing-box's own DHCP lookup, as before.
    let fallback = try json(generate(twoTunnelStore()).config)
    let servers2 = try #require((fallback["dns"] as? [String: Any])?["servers"] as? [[String: Any]])
    #expect(servers2.first { $0["tag"] as? String == "dns-direct" }?["type"] as? String == "local")
    // A custom resolver wins over the network's.
    var custom = twoTunnelStore()
    custom.settings.directDNS = .custom(servers: ["9.9.9.9"])
    let customConfig = try json(generate(custom, network: ["192.168.31.1"]).config)
    let servers3 = try #require(
        (customConfig["dns"] as? [String: Any])?["servers"] as? [[String: Any]])
    #expect(
        servers3.first { $0["tag"] as? String == "dns-direct" }?["server"] as? String == "9.9.9.9")
}

private func excludedRanges(_ output: SingBoxConfigGenerator.Output) throws -> [IPv4Prefix] {
    let config = try json(output.config)
    let inbound = try #require((config["inbounds"] as? [[String: Any]])?.first)
    return try #require(inbound["route_exclude_address"] as? [String]).compactMap { IPv4Prefix($0) }
}

@Test func systemResolversInsideTheLANEnterTheTUN() throws {
    let excluded = try excludedRanges(
        generate(
            twoTunnelStore(),
            systemDNS: ["192.168.31.1", "8.8.8.8", "fe80::1%en0", "192.168.31.1"]))
    let resolver = try #require(IPv4Prefix("192.168.31.1"))
    #expect(!excluded.contains { $0.contains(resolver) })
    for neighbour in ["192.168.31.0", "192.168.31.2", "192.168.30.1", "10.0.0.1", "172.16.0.1"] {
        let address = try #require(IPv4Prefix(neighbour))
        #expect(excluded.contains { $0.contains(address) }, "\(neighbour) must stay excluded")
    }
    // A public resolver already enters the TUN: nothing to carve.
    #expect(
        try excludedRanges(generate(twoTunnelStore(), systemDNS: ["8.8.8.8"]))
            == excludedRanges(generate(twoTunnelStore())))
}

@Test func systemResolversCannotUpgradeToEncryptedDNS() throws {
    let config = try json(
        generate(twoTunnelStore(), systemDNS: ["192.168.31.1", "8.8.8.8"]).config)
    let rules = try #require((config["route"] as? [String: Any])?["rules"] as? [[String: Any]])
    // Right after hijack-dns, before anything could send it elsewhere.
    #expect(rules[1]["action"] as? String == "hijack-dns")
    #expect(rules[2]["ip_cidr"] as? [String] == ["192.168.31.1/32", "8.8.8.8/32"])
    #expect(rules[2]["port"] as? [Int] == [443, 853])
    #expect(rules[2]["action"] as? String == "reject")
    #expect(rules[3]["process_path"] != nil)
    // Without system resolvers there is nothing to protect.
    let bare = try json(generate(twoTunnelStore()).config)
    let bareRules = try #require((bare["route"] as? [String: Any])?["rules"] as? [[String: Any]])
    #expect(!bareRules.contains { $0["port"] != nil })
}

@Test func generatedConfigFollowsRoutingDesign() throws {
    let output = generate(twoTunnelStore())
    let config = try json(output.config)
    let work = Fixtures.work
    let home = Fixtures.home

    let dns = try #require(config["dns"] as? [String: Any])
    let servers = try #require(dns["servers"] as? [[String: Any]])
    #expect(
        servers.map { $0["tag"] as? String } == ["dns-direct", "dns-\(work.outboundTag)", "fakeip"])
    #expect(servers[0]["type"] as? String == "local")
    #expect(servers[1]["server"] as? String == "10.8.0.1")
    #expect(servers[1]["detour"] as? String == work.outboundTag)
    let dnsRules = try #require(dns["rules"] as? [[String: Any]])
    #expect(dnsRules.count == 5)
    // F12: the daemon's probe name is answered by sing-box itself, uncached.
    #expect(dnsRules[0]["domain"] as? [String] == ["probe.wayfork.internal"])
    #expect(dnsRules[0]["action"] as? String == "predefined")
    #expect(dnsRules[0]["answer"] as? [String] == ["probe.wayfork.internal. 0 IN A 172.19.0.2"])
    // DDR discovery is refused so that mDNSResponder never upgrades past hijack-dns.
    #expect(dnsRules[1]["domain"] as? [String] == ["_dns.resolver.arpa"])
    #expect(dnsRules[1]["action"] as? String == "reject")
    #expect(dnsRules[2]["rule_set"] as? String == "rules-direct")
    #expect(dnsRules[2]["server"] as? String == "dns-direct")
    // OpenVPN servers by name resolve for real (never a fake IP).
    #expect(dnsRules[3]["domain"] as? [String] == ["vpn.example.org"])
    #expect(dnsRules[3]["server"] as? String == "dns-direct")
    #expect(dnsRules[4]["rule_set"] as? [String] == [work.ruleSetTag, home.ruleSetTag])
    #expect(dnsRules[4]["server"] as? String == "fakeip")
    #expect(dns["final"] as? String == "dns-direct")
    #expect(dns["strategy"] as? String == "ipv4_only")

    let inbounds = try #require(config["inbounds"] as? [[String: Any]])
    #expect(inbounds[0]["interface_name"] as? String == "utun100")
    #expect(inbounds[0]["auto_route"] as? Bool == true)

    let outbounds = try #require(config["outbounds"] as? [[String: Any]])
    #expect(
        outbounds.map { $0["tag"] as? String } == ["direct", work.outboundTag, home.outboundTag])
    #expect(outbounds[1]["bind_interface"] as? String == "utun101")
    #expect(
        (outbounds[1]["domain_resolver"] as? [String: Any])?["strategy"] as? String == "ipv4_only")
    #expect(outbounds[2]["type"] as? String == "vless")
    #expect(outbounds[2]["uuid"] as? String == homeUUID)
    #expect(outbounds[2]["flow"] as? String == "xtls-rprx-vision")
    let tls = try #require(outbounds[2]["tls"] as? [String: Any])
    #expect(tls["server_name"] as? String == "www.apple.com")
    #expect(
        (tls["reality"] as? [String: Any])?["public_key"] as? String
            == Fixtures.home.kind.vless?.realityPublicKey)
    #expect((tls["utls"] as? [String: Any])?["fingerprint"] as? String == "chrome")
    #expect(outbounds[2]["transport"] == nil)

    let route = try #require(config["route"] as? [String: Any])
    let rules = try #require(route["rules"] as? [[String: Any]])
    #expect(rules[0]["action"] as? String == "sniff")
    #expect(rules[1]["action"] as? String == "hijack-dns")
    #expect(
        rules[2]["process_path"] as? [String] == [
            "/Applications/Wayfork.app/Contents/Resources/bin/openvpn"
        ])
    // OpenVPN servers go direct even when the process match misses.
    #expect(rules[3]["domain"] as? [String] == ["vpn.example.org"])
    #expect(rules[3]["outbound"] as? String == "direct")
    #expect(rules[4]["rule_set"] as? [String] == ["rules-direct", "rules-direct-ip"])
    #expect(rules[4]["outbound"] as? String == "direct")
    #expect(rules[5]["rule_set"] as? [String] == [work.ruleSetTag, work.ipRuleSetTag])
    #expect(rules[6]["rule_set"] as? [String] == [home.ruleSetTag, home.ipRuleSetTag])
    #expect(rules[7]["ip_is_private"] as? Bool == true)
    #expect(route["final"] as? String == "direct")
    #expect(route["default_domain_resolver"] as? String == "dns-direct")
    let ruleSets = try #require(route["rule_set"] as? [[String: Any]])
    #expect(
        ruleSets.map { $0["path"] as? String } == [
            "rules-direct.json", "rules-direct-ip.json", work.ruleSetFileName,
            work.ipRuleSetFileName, home.ruleSetFileName, home.ipRuleSetFileName,
        ])
    #expect(output.defaultTunnel == nil)

    #expect(
        output.ruleSets.keys.sorted()
            == [
                "rules-direct.json", "rules-direct-ip.json", home.ruleSetFileName,
                home.ipRuleSetFileName, work.ruleSetFileName, work.ipRuleSetFileName,
            ].sorted())
    let direct = try json(output.ruleSets["rules-direct.json"]!)
    let directRule = try #require((direct["rules"] as? [[String: Any]])?.first)
    #expect(directRule["domain"] as? [String] == ["localhost"])
    #expect(
        directRule["domain_suffix"] as? [String] == [
            ".local", ".lan", ".internal", ".home.arpa", ".localhost",
        ])
    let workRules = try json(output.ruleSets[work.ruleSetFileName]!)
    let workRule = try #require((workRules["rules"] as? [[String: Any]])?.first)
    #expect(workRule["domain"] as? [String] == ["example.com", "api.other.com"])
    #expect(workRule["domain_suffix"] as? [String] == [".example.com"])
    let homeRules = try json(output.ruleSets[home.ruleSetFileName]!)
    let homeRule = try #require((homeRules["rules"] as? [[String: Any]])?.first)
    #expect(homeRule["domain_regex"] as? [String] == ["^.+\\.cdn\\.example\\.com$"])
    #expect(homeRule["domain"] == nil)
}

@Test func generatorHonorsDNSSettingsAndSkipsUnusableTunnels() throws {
    var store = twoTunnelStore()
    store.settings.directDNS = .custom(servers: ["9.9.9.9", "1.1.1.1"])
    store.settings.logLevel = .debug
    if case .openVPN(var meta) = store.tunnels[0].kind {
        meta.dns = .custom(servers: ["10.1.1.1"])
        store.tunnels[0].kind = .openVPN(meta)
    }
    // Home has no UUID this time → left out entirely.
    let output = generate(store, uuids: [:])
    let config = try json(output.config)
    let dns = try #require(config["dns"] as? [String: Any])
    let servers = try #require(dns["servers"] as? [[String: Any]])
    #expect(servers[0]["type"] as? String == "udp")
    #expect(servers[0]["server"] as? String == "9.9.9.9")
    #expect(servers[0]["detour"] == nil)
    #expect(servers[1]["server"] as? String == "10.1.1.1")
    #expect((config["log"] as? [String: Any])?["level"] as? String == "debug")
    #expect(output.routedTunnels.map(\.id) == [Fixtures.workID])
    #expect(output.ruleSets.count == 4)

    // Nothing routed at all: only the Direct rule-sets remain, still a valid config.
    var empty = store
    empty.tunnels = []
    let bare = generate(empty, uuids: [:])
    let bareConfig = try json(bare.config)
    #expect(((bareConfig["dns"] as? [String: Any])?["rules"] as? [Any])?.count == 3)
    #expect(((bareConfig["route"] as? [String: Any])?["rule_set"] as? [Any])?.count == 2)
    #expect(bare.ruleSets.keys.sorted() == ["rules-direct-ip.json", "rules-direct.json"])
}

// MARK: - F8: default tunnel and exceptions

private func defaultTunnelStore(defaultID: UUID) -> Store {
    var store = twoTunnelStore()
    store.defaultTunnelID = defaultID
    store.rules.append(Rule(pattern: "bank.example.org", target: .direct))
    store.rules.append(Rule(pattern: "*.intranet.example", match: .wildcard, target: .direct))
    // An exception that shadows the Work rule for example.com: the exception wins.
    store.rules.append(Rule(pattern: "example.com", target: .direct))
    return store
}

@Test func openVPNDefaultTunnelRoutesEverythingElse() throws {
    let output = generate(defaultTunnelStore(defaultID: Fixtures.workID))
    let config = try json(output.config)
    let work = Fixtures.work
    #expect(output.defaultTunnel?.id == work.id)

    let route = try #require(config["route"] as? [String: Any])
    #expect(route["final"] as? String == work.outboundTag)
    let dns = try #require(config["dns"] as? [String: Any])
    #expect(dns["final"] as? String == "dns-\(work.outboundTag)")
    let dnsRules = try #require(dns["rules"] as? [[String: Any]])
    #expect(dnsRules.count == 6)
    #expect(dnsRules[5]["query_type"] as? [String] == ["A", "AAAA"])
    #expect(dnsRules[5]["server"] as? String == "fakeip")
    #expect(dnsRules[5]["rule_set"] == nil)
    // No extra resolver for an OpenVPN default: its udp server already exists.
    let servers = try #require(dns["servers"] as? [[String: Any]])
    #expect(
        servers.map { $0["tag"] as? String } == ["dns-direct", "dns-\(work.outboundTag)", "fakeip"])

    let direct = try json(output.ruleSets["rules-direct.json"]!)
    let directRule = try #require((direct["rules"] as? [[String: Any]])?.first)
    #expect(directRule["domain"] as? [String] == ["localhost", "bank.example.org", "example.com"])
    #expect(directRule["domain_regex"] as? [String] == ["^.+\\.intranet\\.example$"])
    // The shadowed Work rule is dropped from its rule-set.
    let workRules = try json(output.ruleSets[work.ruleSetFileName]!)
    let workRule = try #require((workRules["rules"] as? [[String: Any]])?.first)
    #expect(workRule["domain"] as? [String] == ["api.other.com"])
}

@Test func vlessDefaultTunnelGetsADoTResolver() throws {
    let output = generate(defaultTunnelStore(defaultID: Fixtures.homeID))
    let config = try json(output.config)
    let home = Fixtures.home
    let route = try #require(config["route"] as? [String: Any])
    #expect(route["final"] as? String == home.outboundTag)
    let dns = try #require(config["dns"] as? [String: Any])
    #expect(dns["final"] as? String == "dns-\(home.outboundTag)")
    let servers = try #require(dns["servers"] as? [[String: Any]])
    let dot = try #require(servers.first { $0["tag"] as? String == "dns-\(home.outboundTag)" })
    #expect(dot["type"] as? String == "tls")
    #expect(dot["server"] as? String == "1.1.1.1")
    #expect(dot["detour"] as? String == home.outboundTag)
}

@Test func unusableDefaultTunnelFallsBackToDirect() throws {
    // Disabled default → behaves as if none were set.
    var disabled = defaultTunnelStore(defaultID: Fixtures.workID)
    disabled.tunnels[0].isEnabled = false
    let output = generate(disabled)
    #expect(output.defaultTunnel == nil)
    let config = try json(output.config)
    #expect((config["route"] as? [String: Any])?["final"] as? String == "direct")
    #expect((config["dns"] as? [String: Any])?["final"] as? String == "dns-direct")
    #expect(((config["dns"] as? [String: Any])?["rules"] as? [Any])?.count == 4)

    // VLESS default without its UUID → left out of the config, so no default either.
    let noSecret = generate(defaultTunnelStore(defaultID: Fixtures.homeID), uuids: [:])
    #expect(noSecret.defaultTunnel == nil)
    #expect((try json(noSecret.config)["route"] as? [String: Any])?["final"] as? String == "direct")

    // Unknown id → no default.
    var unknown = twoTunnelStore()
    unknown.defaultTunnelID = UUID()
    #expect(generate(unknown).defaultTunnel == nil)

    // Exceptions without a default still land in rules-direct.json.
    var exceptionsOnly = twoTunnelStore()
    exceptionsOnly.rules.append(Rule(pattern: "bank.example.org", target: .direct))
    let direct = try json(generate(exceptionsOnly).ruleSets["rules-direct.json"]!)
    let directRule = try #require((direct["rules"] as? [[String: Any]])?.first)
    #expect(directRule["domain"] as? [String] == ["localhost", "bank.example.org"])
}

@Test func emptyRuleSetIsStillEmitted() throws {
    let store = Fixtures.store()
    let output = generate(store)
    let document = try json(output.ruleSets[Fixtures.work.ruleSetFileName]!)
    #expect(document["version"] as? Int == 3)
    #expect((document["rules"] as? [Any])?.isEmpty == true)
}

@Test func vlessOutboundVariants() {
    let ws = VLESSMeta(
        server: "s", port: 443, security: .tls, sni: "sni", alpn: ["h2", "http/1.1"],
        transport: .ws(path: "/x", host: "h"), allowInsecure: true)
    let out = SingBoxConfigGenerator.vlessOutbound(ws, tag: "t", uuid: "u")
    #expect((out["transport"] as? [String: Any])?["type"] as? String == "ws")
    #expect(
        ((out["transport"] as? [String: Any])?["headers"] as? [String: String]) == ["Host": "h"])
    #expect((out["tls"] as? [String: Any])?["alpn"] as? [String] == ["h2", "http/1.1"])
    #expect((out["tls"] as? [String: Any])?["insecure"] as? Bool == true)
    #expect((out["tls"] as? [String: Any])?["utls"] == nil)
    #expect(out["flow"] == nil)

    let plain = SingBoxConfigGenerator.vlessOutbound(
        VLESSMeta(server: "s", port: 80, security: .none, transport: .grpc(serviceName: "svc")),
        tag: "t", uuid: "u")
    #expect(plain["tls"] == nil)
    #expect((plain["transport"] as? [String: Any])?["service_name"] as? String == "svc")
}

@Test func wireGuardDomainResolverFollowsPeerAddressShape() throws {
    let literal = try json(
        generate(
            wireGuardStore(host: "203.0.113.7"), uuids: [:],
            wireGuardKeys: wireGuardKeys
        ).config)
    let literalEndpoint = try #require((literal["endpoints"] as? [[String: Any]])?.first)
    let ownResolver = try #require(literalEndpoint["domain_resolver"] as? [String: Any])
    #expect(ownResolver["server"] as? String == "dns-t-00000000-0000-4000-8000-000000000002")
    #expect(ownResolver["strategy"] as? String == "ipv4_only")

    var mixedStore = wireGuardStore(host: "wg.example.net")
    if case .wireGuard(var meta) = mixedStore.tunnels[1].kind {
        meta.peers.append(
            WireGuardPeer(
                host: "203.0.113.8", port: 51820, publicKey: wireGuardPublicKey,
                allowedIPs: ["10.1.0.0/16"]))
        mixedStore.tunnels[1].kind = .wireGuard(meta)
    }
    let unresolved = try json(
        generate(
            mixedStore, uuids: [:],
            wireGuardKeys: wireGuardKeys
        ).config)
    let unresolvedEndpoint = try #require((unresolved["endpoints"] as? [[String: Any]])?.first)
    #expect(unresolvedEndpoint["domain_resolver"] as? String == "dns-direct")

    let resolved = try json(
        generate(
            mixedStore, uuids: [:],
            wireGuardKeys: wireGuardKeys, resolved: ["wg.example.net": ["198.51.100.9"]]
        ).config)
    let resolvedEndpoint = try #require((resolved["endpoints"] as? [[String: Any]])?.first)
    #expect(resolvedEndpoint["domain_resolver"] is [String: Any])
    let peer = try #require((resolvedEndpoint["peers"] as? [[String: Any]])?.first)
    #expect(peer["address"] as? String == "198.51.100.9")
    let dnsRules = try #require((resolved["dns"] as? [String: Any])?["rules"] as? [[String: Any]])
    #expect(
        dnsRules.contains {
            $0["domain"] as? [String] == ["vpn.example.org", "wg.example.net"]
                && $0["server"] as? String == "dns-direct"
        })
}

@Test func wireGuardWithoutPrivateKeyIsDroppedFromTheConfig() throws {
    let output = generate(wireGuardStore(host: "203.0.113.7"), uuids: [:])
    let config = try json(output.config)
    #expect(config["endpoints"] == nil)
    #expect(output.routedTunnels.map(\.id) == [Fixtures.workID])
}

@Test func proxyKindsWithoutTheirSecretsAreDroppedFromTheConfig() {
    let output = generate(proxyLinksStore())
    #expect(output.routedTunnels.map(\.id) == [Fixtures.workID, Fixtures.homeID])
    #expect(!output.config.contains(shadowsocksID.uuidString.lowercased()))
    #expect(!output.config.contains(trojanID.uuidString.lowercased()))
    #expect(!output.config.contains(vmessID.uuidString.lowercased()))
}

@Test func defaultWireGuardUsesItsTunnelResolverAsDNSFinal() throws {
    let config = try json(
        generate(
            wireGuardStore(host: "wg.example.net", isDefault: true), uuids: [:],
            wireGuardKeys: wireGuardKeys
        ).config)
    let dns = try #require(config["dns"] as? [String: Any])
    let tag = "dns-t-00000000-0000-4000-8000-000000000002"
    #expect(dns["final"] as? String == tag)
    let servers = try #require(dns["servers"] as? [[String: Any]])
    let tunnelResolver = try #require(servers.first { $0["tag"] as? String == tag })
    #expect(tunnelResolver["type"] as? String == "udp")
    #expect(tunnelResolver["server"] as? String == "10.9.0.1")
}

@Test func wireGuardEndpointMapsOptionalPresharedKey() {
    let meta = WireGuardMeta(
        addresses: ["10.9.0.2/32"],
        peers: [
            WireGuardPeer(
                host: "203.0.113.7", port: 51820, publicKey: wireGuardPublicKey,
                hasPresharedKey: true, allowedIPs: ["0.0.0.0/0"])
        ])
    let endpoint = SingBoxConfigGenerator.wireGuardEndpoint(
        meta, tag: "t-example",
        secrets: WireGuardSecrets(privateKey: wireGuardPrivateKey, presharedKey: "preshared"))
    let peer = (endpoint["peers"] as? [[String: Any]])?.first
    #expect(peer?["pre_shared_key"] as? String == "preshared")
    #expect(endpoint["mtu"] == nil)
}

@Test func hostResolverLeavesWireGuardNamesToTheEngine() {
    var store = wireGuardStore(host: "WG.Example.NET")
    if case .wireGuard(var meta) = store.tunnels[1].kind {
        meta.peers.append(
            WireGuardPeer(
                host: "203.0.113.7", port: 51820, publicKey: wireGuardPublicKey,
                allowedIPs: ["10.0.0.0/8"]))
        meta.peers.append(
            WireGuardPeer(
                host: "vpn.example.org", port: 51820, publicKey: wireGuardPublicKey,
                allowedIPs: ["10.1.0.0/16"]))
        store.tunnels[1].kind = .wireGuard(meta)
    }
    #expect(HostResolver.openVPNHosts(in: store) == ["vpn.example.org"])
    #expect(HostResolver.serverHosts(in: store) == ["vpn.example.org"])
}

@Test func wireGuardDDNSSeparatesPeerAndDestinationLookups() throws {
    let variant = try #require(configVariants().first { $0.0 == "wireguard-ddns" })
    let output = SingBoxConfigGenerator.generate(variant.1)
    let config = try json(output.config)
    let endpoint = try #require((config["endpoints"] as? [[String: Any]])?.first)
    let peers = try #require(endpoint["peers"] as? [[String: Any]])
    #expect(peers.compactMap { $0["address"] as? String } == ["wg.example.net"])
    let resolver = try #require(endpoint["domain_resolver"] as? [String: Any])
    #expect(resolver["server"] as? String == "dns-direct")
    #expect(resolver["disable_cache"] as? Bool == true)
    var changed = variant.1
    changed.resolvedServerAddresses = ["wg.example.net": ["203.0.113.8"]]
    #expect(SingBoxConfigGenerator.generate(changed).config == output.config)

    let tag = Fixtures.home.outboundTag
    let group = variant.1.store.groups[0].outboundTag
    let dns = try #require(config["dns"] as? [String: Any])
    let servers = try #require(dns["servers"] as? [[String: Any]])
    let rules = try #require((config["route"] as? [String: Any])?["rules"] as? [[String: Any]])
    for exit in [tag, group] {
        let server = try #require(servers.first { $0["tag"] as? String == "dns-\(exit)" })
        #expect(server["detour"] as? String == exit)
        let indices = rules.indices.filter { rules[$0]["outbound"] as? String == exit }
        #expect(indices.count >= 2)
        for index in indices {
            let resolve = rules[index - 1]
            #expect(resolve["action"] as? String == "resolve")
            #expect(resolve["server"] as? String == "dns-\(exit)")
            for key in ["inbound", "rule_set", "network"] {
                #expect(resolve[key] as? [String] == rules[index][key] as? [String])
            }
        }
    }
}

@Test func planBuilderSkipsTunnelsWithoutSecrets() throws {
    let store = twoTunnelStore()
    let secrets = PlanSecrets(
        vlessUUIDs: [:],
        openVPNConfigs: [Fixtures.workID: "client\nremote vpn.example.org 1194\n"],
        credentials: [Fixtures.workID: Credentials(username: "u", password: "p")])
    let result = RuntimePlanBuilder.build(store: store, secrets: secrets, bundlePath: bundlePath)
    #expect(result.warnings == [.missingSecret(tunnelID: Fixtures.homeID)])
    #expect(result.routedTunnels.map(\.id) == [Fixtures.workID])
    #expect(result.plan.openVPN.count == 1)
    #expect(result.plan.openVPN[0].interface == "utun101")
    #expect(result.plan.openVPN[0].id == Fixtures.workID.uuidString.lowercased())
    #expect(result.plan.openVPN[0].credentials?.username == "u")
    #expect(result.plan.singBox.ruleSets.count == 3)  // Built-in names + two Work row files
    #expect(result.plan.singBox.configHash == Hashing.sha256Hex(result.plan.singBox.config))

    // Same input → identical plan hash; a rule change → different plan, same config hash.
    let again = RuntimePlanBuilder.build(store: store, secrets: secrets, bundlePath: bundlePath)
    #expect(again.plan.planHash == result.plan.planHash)
    var changed = store
    changed.rules[0].pattern = "new.example"
    let next = RuntimePlanBuilder.build(store: changed, secrets: secrets, bundlePath: bundlePath)
    #expect(next.plan.planHash != result.plan.planHash)
    #expect(next.plan.singBox.configHash == result.plan.singBox.configHash)
}

/// Golden files under `fixtures/singbox/<variant>/`: `input.json` plus the generated
/// `sing-box.json` and rule-set files. Regenerate with `WAYFORK_UPDATE_GOLDEN=1 swift test`
/// after an intentional generator change and review the diff.
@Test func generatedConfigMatchesGoldenFiles() throws {
    let goldenRoot = Fixtures.url("singbox")
    let update = ProcessInfo.processInfo.environment["WAYFORK_UPDATE_GOLDEN"] != nil
    for (name, input) in configVariants() {
        let output = SingBoxConfigGenerator.generate(input)
        let dir = goldenRoot.appendingPathComponent(name)
        var files = output.ruleSets
        files["sing-box.json"] = output.config
        files["input.json"] = try GoldenInput(input).encoded()
        if update {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for file in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
                try FileManager.default.removeItem(at: dir.appendingPathComponent(file))
            }
            for (file, contents) in files {
                try contents.write(
                    to: dir.appendingPathComponent(file), atomically: true, encoding: .utf8)
            }
            continue
        }
        let expectedFiles = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(expectedFiles == files.keys.sorted(), "file list for \(name)")
        for (file, contents) in files {
            let expected = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            #expect(contents == expected, "\(name)/\(file) differs from golden")
        }
    }
}

func configVariants() -> [(String, SingBoxConfigGenerator.Input)] {
    var variants: [(String, SingBoxConfigGenerator.Input)] = [
        ("two-tunnels", input(twoTunnelStore()))
    ]
    var custom = twoTunnelStore()
    custom.settings.directDNS = .custom(servers: ["9.9.9.9"])
    custom.settings.logLevel = .debug
    variants.append(("custom-dns", input(custom)))
    var none = twoTunnelStore()
    none.tunnels = []
    variants.append(("no-tunnels", input(none)))
    var ws = twoTunnelStore()
    ws.tunnels[1].kind = .vless(
        VLESSMeta(
            server: "s.example", port: 443, security: .tls, fingerprint: "safari", alpn: ["h2"],
            transport: .ws(path: "/x", host: "h.example")))
    variants.append(("vless-ws", input(ws)))
    variants.append(("default-openvpn", input(defaultTunnelStore(defaultID: Fixtures.workID))))
    variants.append(("default-vless", input(defaultTunnelStore(defaultID: Fixtures.homeID))))
    variants.append(
        (
            "wireguard",
            input(
                wireGuardStore(host: "203.0.113.7"), uuids: [:],
                wireGuardKeys: wireGuardKeys)
        ))
    variants.append(
        (
            "proxy-links",
            input(
                proxyLinksStore(),
                passwords: [
                    shadowsocksID: "fake-shadowsocks-password",
                    trojanID: "fake-trojan-password",
                ],
                vmessUUIDs: [vmessID: vmessUUID])
        ))
    variants.append(
        (
            "default-wireguard",
            input(
                wireGuardStore(host: "wg.example.net", isDefault: true), uuids: [:],
                wireGuardKeys: wireGuardKeys)
        ))
    var ddns = groupStore(policy: .firstLive)
    ddns.tunnels[1].kind = wireGuardStore(host: "wg.example.net").tunnels[1].kind
    ddns.tunnels[1].localProxy = LocalProxy(isEnabled: true, port: 1081)
    ddns.groups[0].localProxy = LocalProxy(isEnabled: true, port: 1082)
    variants.append(
        (
            "wireguard-ddns",
            input(
                ddns, uuids: [:], wireGuardKeys: wireGuardKeys,
                resolved: ["wg.example.net": ["198.51.100.9"]])
        ))
    var apps = twoTunnelStore()
    apps.rules.append(
        Rule(pattern: "/Applications/Telegram.app", match: .app, tunnelID: Fixtures.workID))
    apps.rules.append(
        Rule(pattern: "/Applications/Bank (Beta).app", match: .app, target: .direct))
    variants.append(("app-rules", input(apps)))
    var ips = twoTunnelStore()
    ips.rules += [
        Rule(pattern: "10.8.0.0/24", match: .ip, tunnelID: Fixtures.workID),
        Rule(pattern: "203.0.113.7", match: .ip, tunnelID: Fixtures.homeID),
        Rule(pattern: "192.168.50.0/24", match: .ip, target: .direct),
    ]
    variants.append(("ip-rules", input(ips)))
    // F23: Discord's calls (UDP) direct, the rest through Work; narrowed rules of Home
    // beat Work's rules for other patterns; the third Discord rule is shadowed by the
    // Direct UDP one and must not reach any file.
    var narrowed = twoTunnelStore()
    narrowed.rules += [
        Rule(pattern: "/Applications/Discord.app", match: .app, tunnelID: Fixtures.workID),
        Rule(
            pattern: "/Applications/Discord.app", match: .app, target: .direct,
            network: .udp),
        Rule(
            pattern: "/Applications/Discord.app", match: .app, tunnelID: Fixtures.homeID,
            network: .udp),
        Rule(
            pattern: "/Applications/Slack.app", match: .app, tunnelID: Fixtures.homeID,
            network: .tcp),
        Rule(
            pattern: "203.0.113.0/24", match: .ip, tunnelID: Fixtures.homeID, network: .tcp),
        Rule(pattern: "198.51.100.0/24", match: .ip, tunnelID: Fixtures.workID),
    ]
    variants.append(("network-rules", input(narrowed)))
    // A LAN resolver carved into the TUN plus a public one: DDR refusal on both.
    variants.append(
        ("system-dns", input(twoTunnelStore(), systemDNS: ["192.168.31.5", "8.8.8.8"])))
    // F16: a group of both tunnels with its own rules (urltest), the same as a first-live
    // selector, the group as the default exit (DoT through it), and a member left out.
    variants.append(("group-fastest", input(groupStore(policy: .fastest))))
    variants.append(("group-first-live", input(groupStore(policy: .firstLive))))
    var groupDefault = groupStore(policy: .fastest)
    groupDefault.defaultTunnelID = groupID
    variants.append(("group-default", input(groupDefault)))
    var oneMember = groupStore(policy: .fastest)
    oneMember.tunnels[1].isEnabled = false
    variants.append(("group-one-member", input(oneMember)))
    // F17: a port on a tunnel, on a group, and on a tunnel that is not the default (rules
    // present, to pin the inbound rule ahead of every rule-set); a port that is switched
    // off leaves no trace.
    var proxyTunnel = twoTunnelStore()
    proxyTunnel.tunnels[0].localProxy = LocalProxy(isEnabled: true, port: 1081)
    proxyTunnel.tunnels[1].localProxy = LocalProxy(isEnabled: false, port: 1082)
    variants.append(("proxy-tunnel", input(proxyTunnel)))
    var proxyGroup = groupStore(policy: .fastest)
    proxyGroup.groups[0].localProxy = LocalProxy(isEnabled: true, port: 1082)
    variants.append(("proxy-group", input(proxyGroup)))
    var proxyWithDefault = defaultTunnelStore(defaultID: Fixtures.homeID)
    proxyWithDefault.tunnels[0].localProxy = LocalProxy(isEnabled: true, port: 1081)
    variants.append(("proxy-with-default", input(proxyWithDefault)))
    // F18: the switch on with two exceptions and a default tunnel, and without exceptions;
    // the switch on in a build without the list emits nothing (checked separately).
    var blockList = defaultTunnelStore(defaultID: Fixtures.homeID)
    blockList.settings.blockList = BlockListSettings(
        isEnabled: true, exceptions: ["example.com", "cdn.example.net"])
    variants.append(("block-list", input(blockList, blockList: true)))
    var noExceptions = twoTunnelStore()
    noExceptions.settings.blockList = BlockListSettings(isEnabled: true)
    variants.append(("block-list-no-exceptions", input(noExceptions, blockList: true)))
    return variants.map { name, value in
        var value = value
        value.store = canonicalGoldenStore(value.store)
        return (name, value)
    } + orderedListVariants()
}

private let groupID = UUID(uuidString: "00000000-0000-4000-8000-0000000000a1")!

/// The two-tunnel store plus a group *Streaming* of Home then Work with two rules.
private func groupStore(policy: GroupPolicy) -> Store {
    var store = twoTunnelStore()
    store.groups = [
        TunnelGroup(
            id: groupID, name: "Streaming", members: [Fixtures.homeID, Fixtures.workID],
            policy: policy, createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    ]
    store.rules += [
        Rule(pattern: "video.example.com", target: .group(groupID)),
        Rule(pattern: "*.stream.example.net", match: .wildcard, target: .group(groupID)),
    ]
    return store
}

/// Runs `sing-box check` on the generated config when the fetched binary is available
/// (scripts/fetch-bins.sh); skipped otherwise.
@Test func singBoxAcceptsGeneratedConfigs() throws {
    let binary = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Resources/bin/sing-box")
    guard FileManager.default.isExecutableFile(atPath: binary.path) else {
        return
    }

    for (name, input) in configVariants() {
        let output = SingBoxConfigGenerator.generate(input)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "wayfork-singbox-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try installPlaceholderBlockList(in: output.config, dir: dir, binary: binary).write(
            to: dir.appendingPathComponent("sing-box.json"), atomically: true, encoding: .utf8)
        for (file, contents) in output.ruleSets {
            try contents.write(
                to: dir.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let process = Process()
        process.executableURL = binary
        process.arguments = ["check", "-D", dir.path, "-c", "sing-box.json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let log = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0, "sing-box check failed for \(name): \(log)")
    }
}

/// The goldens reference the bundled block list (F18) by its install path; `sing-box check`
/// opens local rule-sets, so a placeholder is compiled into `dir` and the path rewritten.
private func installPlaceholderBlockList(
    in config: String, dir: URL, binary: URL
) throws -> String {
    let installPath = RuntimePlanBuilder.blockListPath(bundlePath: "/Applications/Wayfork.app")
    guard config.contains(installPath) else { return config }
    let source = dir.appendingPathComponent("block-ads.source.json")
    try #"{"version":3,"rules":[{"domain_suffix":[".ads.example"]}]}"#.write(
        to: source, atomically: true, encoding: .utf8)
    let compiled = dir.appendingPathComponent("block-ads.srs")
    let process = Process()
    process.executableURL = binary
    process.arguments = ["rule-set", "compile", "--output", compiled.path, source.path]
    process.standardOutput = Pipe()
    process.standardError = Pipe()
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0, "sing-box rule-set compile failed")
    return config.replacingOccurrences(of: installPath, with: compiled.path)
}

/// `sing-box check` validates the schema only: a `final`, an `outbound` or a `detour`
/// naming a tag nobody defines passes it with exit 0 and kills the engine at start with
/// `FATAL … outbound not found` (checked against 1.13.19 on 2026-09-07,
/// docs/design/04-tunnels.md). With WireGuard the generator fills a second tag namespace
/// (`endpoints[]`), so the references are checked here instead of being trusted to `check`.
/// A lookup under a running Wayfork answers with fake IPs for names the current config
/// does not send to `dns-direct` yet; those must never reach the plan as server addresses
/// (they would be pinned as a WireGuard peer or as a direct-rule `ip_cidr`).
@Test func resolverDropsFakeIPAnswers() {
    #expect(FakeIPIndex.isFakeIP("198.18.12.229"))
    #expect(!FakeIPIndex.isFakeIP("203.0.113.7"))
    // `resolveIPv4(_:)` filters what the single-host lookup returns; the filter itself is
    // what this pins, since the lookup needs the network.
    let filtered = ["198.18.0.4", "203.0.113.7"].filter { !FakeIPIndex.isFakeIP($0) }
    #expect(filtered == ["203.0.113.7"])
}

@Test func everyReferencedTagIsDefined() throws {
    for (name, input) in configVariants() {
        let config = SingBoxConfigGenerator.generate(input).config
        let json =
            try JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any] ?? [:]
        let route = json["route"] as? [String: Any] ?? [:]
        let dns = json["dns"] as? [String: Any] ?? [:]
        let routeRules = route["rules"] as? [[String: Any]] ?? []

        var outboundTags = Set(
            (json["outbounds"] as? [[String: Any]] ?? []).compactMap { $0["tag"] as? String })
        outboundTags.formUnion(
            (json["endpoints"] as? [[String: Any]] ?? []).compactMap { $0["tag"] as? String })
        let dnsServerTags = Set(
            (dns["servers"] as? [[String: Any]] ?? []).compactMap { $0["tag"] as? String })
        let ruleSetTags = Set(
            (route["rule_set"] as? [[String: Any]] ?? []).compactMap { $0["tag"] as? String })

        var outboundRefs = routeRules.compactMap { $0["outbound"] as? String }
        outboundRefs += (dns["servers"] as? [[String: Any]] ?? []).compactMap {
            $0["detour"] as? String
        }
        if let final = route["final"] as? String { outboundRefs.append(final) }
        for tag in outboundRefs {
            #expect(outboundTags.contains(tag), "\(name): outbound tag \(tag) is not defined")
        }

        let dnsRules = dns["rules"] as? [[String: Any]] ?? []
        var dnsRefs = dnsRules.compactMap { $0["server"] as? String }
        dnsRefs += (json["endpoints"] as? [[String: Any]] ?? []).compactMap {
            ($0["domain_resolver"] as? [String: Any])?["server"] as? String
        }
        if let final = dns["final"] as? String { dnsRefs.append(final) }
        for tag in dnsRefs {
            #expect(dnsServerTags.contains(tag), "\(name): DNS server tag \(tag) is not defined")
        }

        for rule in routeRules + dnsRules {
            let refs =
                (rule["rule_set"] as? [String]) ?? (rule["rule_set"] as? String).map { [$0] } ?? []
            for tag in refs {
                #expect(ruleSetTags.contains(tag), "\(name): rule-set tag \(tag) is not defined")
            }
        }
    }
}

@Test func ipRulesCarveTheirRangesOutOfTheTunExclusions() throws {
    let store = Fixtures.store(rules: [
        Rule(pattern: "10.8.0.0/24", match: .ip, tunnelID: Fixtures.workID),
        Rule(pattern: "203.0.113.7", match: .ip, tunnelID: Fixtures.homeID),
        Rule(pattern: "192.168.50.0/24", match: .ip, target: .direct),
    ])
    let output = generate(store)
    let config = try json(output.config)
    let inbound = try #require((config["inbounds"] as? [[String: Any]])?.first)
    let excludes = try #require(inbound["route_exclude_address"] as? [String])
        .compactMap { IPv4Prefix($0) }
    let carved = IPv4Prefix("10.8.0.0/24")!
    #expect(!excludes.contains { $0.overlaps(carved) })
    // The rest of 10/8 stays out of the TUN; a Direct IP rule never carves.
    #expect(excludes.contains { $0.contains(IPv4Prefix("10.9.0.0/16")!) })
    #expect(excludes.contains { $0.contains(IPv4Prefix("192.168.50.0/24")!) })
    let route = try #require(config["route"] as? [String: Any])
    let rules = try #require(route["rules"] as? [[String: Any]])
    #expect(rules[4]["rule_set"] as? [String] == ["rules-direct", "rules-direct-ip"])
    #expect(
        rules[5]["rule_set"] as? [String] == [Fixtures.work.ruleSetTag, Fixtures.work.ipRuleSetTag])
    // DNS rules keep referencing the domain sets only.
    let dnsRules = try #require((config["dns"] as? [String: Any])?["rules"] as? [[String: Any]])
    #expect(
        dnsRules[4]["rule_set"] as? [String] == [
            Fixtures.work.ruleSetTag, Fixtures.home.ruleSetTag,
        ])
    #expect(
        output.ruleSets.keys.sorted()
            == [
                "rules-direct-ip.json", "rules-direct.json", Fixtures.work.ipRuleSetFileName,
                Fixtures.work.ruleSetFileName, Fixtures.home.ipRuleSetFileName,
                Fixtures.home.ruleSetFileName,
            ].sorted())
}

@Test func routeExcludeCarvesOutTheTunSubnet() throws {
    let tun = try #require(IPv4Prefix(SingBoxConfigGenerator.tunAddress))
    let excludes = SingBoxConfigGenerator.routeExcludeAddresses().map { IPv4Prefix($0)! }
    #expect(!excludes.contains { $0.contains(tun) })
    #expect(excludes.count == 5 + 18)
    for text in [
        "172.16.0.1/32", "172.18.255.255/32", "172.19.0.4/32", "172.19.1.0/32", "172.31.255.255/32",
    ] {
        let host = try #require(IPv4Prefix(text))
        #expect(excludes.contains { $0.contains(host) }, "\(text) must stay excluded")
    }
}

@Test func ipv4PrefixSubtraction() throws {
    let outer = try #require(IPv4Prefix("10.0.0.0/8"))
    let inner = try #require(IPv4Prefix("10.1.2.3/24"))
    let parts = outer.subtracting(inner)
    #expect(parts.count == 16)
    #expect(!parts.contains { $0.contains(inner) })
    #expect(parts.first?.description == "10.0.0.0/16")
    #expect(parts.last?.description == "10.128.0.0/9")
    #expect(outer.subtracting(outer).isEmpty)
    #expect(outer.subtracting(try #require(IPv4Prefix("11.0.0.0/8"))) == [outer])
    #expect(IPv4Prefix("300.0.0.0/8") == nil && IPv4Prefix("10.0.0.0/33") == nil)
}

@Test func openVPNServersAlwaysGoDirectByNameAndAddress() throws {
    var store = Fixtures.store()
    store.tunnels.append(
        Tunnel(
            name: "ByIP", slot: 3,
            kind: .openVPN(
                OpenVPNMeta(
                    remotes: [
                        Remote(host: "203.0.113.9", port: 1194, proto: "udp"),
                        Remote(host: "VPN.Example.ORG", port: 443, proto: "tcp"),
                    ],
                    needsCredentials: false, needsKeyPassphrase: false, dns: .auto,
                    discoveredDNS: [], configHash: "x"))))
    let output = generate(store)
    let config = try json(output.config)
    let route = try #require(config["route"] as? [String: Any])
    let rules = try #require(route["rules"] as? [[String: Any]])
    let processIndex = try #require(rules.firstIndex { $0["process_path"] != nil })
    let server = rules[processIndex + 1]
    #expect(server["outbound"] as? String == "direct")
    #expect(server["ip_cidr"] as? [String] == ["203.0.113.9/32"])
    #expect(server["domain"] as? [String] == ["vpn.example.org"])
    #expect(rules[processIndex + 2]["rule_set"] != nil)  // the Direct rule-sets follow
    let dns = try #require(config["dns"] as? [String: Any])
    let dnsRules = try #require(dns["rules"] as? [[String: Any]])
    #expect(dnsRules[3]["domain"] as? [String] == ["vpn.example.org"])
    #expect(dnsRules[3]["server"] as? String == "dns-direct")

    // Resolved addresses of the names join the literals (sorted, deduplicated, no garbage);
    // the name stays so that sniffed/fake-ip flows keep matching too. Unknown hosts and
    // literals in the map are ignored.
    let resolved = try json(
        generate(
            store,
            resolved: [
                "vpn.example.org": ["198.51.100.7", "198.51.100.2", "203.0.113.9", "bogus"],
                "203.0.113.9": ["1.2.3.4"], "other.example": ["5.6.7.8"],
            ]
        ).config)
    let resolvedRules = try #require(
        (resolved["route"] as? [String: Any])?["rules"] as? [[String: Any]])
    let resolvedServer = resolvedRules[processIndex + 1]
    #expect(
        resolvedServer["ip_cidr"] as? [String] == [
            "198.51.100.2/32", "198.51.100.7/32", "203.0.113.9/32",
        ])
    #expect(resolvedServer["domain"] as? [String] == ["vpn.example.org"])
    #expect(HostResolver.openVPNHosts(in: store) == ["vpn.example.org"])
    #expect(HostResolver.resolveIPv4("localhost") == ["127.0.0.1"])
    #expect(HostResolver.resolveIPv4(["nonexistent.invalid"]).isEmpty)

    // No OpenVPN tunnels → no server rule and no extra DNS rule.
    var vlessOnly = store
    vlessOnly.tunnels.removeAll { $0.kind.isOpenVPN }
    let plain = try json(generate(vlessOnly).config)
    let plainRules = try #require((plain["route"] as? [String: Any])?["rules"] as? [[String: Any]])
    #expect(!plainRules.contains { $0["ip_cidr"] != nil && $0["rule_set"] == nil })
    let plainDNS = try #require((plain["dns"] as? [String: Any])?["rules"] as? [[String: Any]])
    // (The DDR refusal is a domain rule too, but it names no server.)
    #expect(!plainDNS.contains { $0["domain"] != nil && $0["server"] != nil })
}

/// Legacy-style fixture builders append target-only rows. Reconstruct their schema-3 source,
/// then migrate once with stable row identities before rendering a schema-4 golden.
func canonicalGoldenStore(_ store: Store) -> Store {
    var source = store
    source.rules = store.rules.enumerated().map { index, value in
        var row = value
        row.target = store.target(for: row)
        row.listID = nil
        row.id = UUID(uuidString: String(format: "00000000-0000-4000-8000-0000000001%02x", index))!
        return row
    }
    source.lists = []
    return LegacyListMigration.migrate(source)
}

private func orderedListVariants() -> [(String, SingBoxConfigGenerator.Input)] {
    let firstID = UUID(uuidString: "00000000-0000-4000-8000-000000000201")!
    let secondID = UUID(uuidString: "00000000-0000-4000-8000-000000000202")!
    let thirdID = UUID(uuidString: "00000000-0000-4000-8000-000000000203")!
    let first = RuleList(id: firstID, name: "Work apps", target: .exit(.tunnel(Fixtures.workID)))
    let second = RuleList(id: secondID, name: "Home sites", target: .exit(.tunnel(Fixtures.homeID)))
    let third = RuleList(
        id: thirdID, name: "Work overrides", target: .exit(.tunnel(Fixtures.workID)))
    var store = Store(
        tunnels: [Fixtures.work, Fixtures.home],
        rules: [
            Rule(pattern: "/Applications/Chat.app", match: .app, listID: firstID),
            Rule(pattern: "example.com", listID: secondID),
            Rule(pattern: "bank.example.com", match: .exact, target: .direct, listID: secondID),
            Rule(pattern: "api.example.com", match: .exact, listID: thirdID),
            Rule(pattern: "203.0.113.0/24", match: .ip, listID: thirdID, network: .udp),
        ], lists: [first, second, third])
    for index in store.rules.indices {
        store.rules[index].id = UUID(
            uuidString: String(format: "00000000-0000-4000-8000-0000000001%02x", index))!
    }
    let ordered = input(store)
    store.lists[0].target = .everythingElse
    store.rules[0].pattern = "example.com"
    store.rules[0].match = .suffix
    store.lists[2].target = .exit(.direct)
    store.rules[3].target = .tunnel(Fixtures.workID)
    store.settings.blockList = .init(isEnabled: true, exceptions: ["bank.example.com"])
    let followDirect = input(store, blockList: true)
    store.defaultTunnelID = Fixtures.homeID
    return [
        ("f24-ordered-lists", ordered), ("f24-follow-direct", followDirect),
        ("f24-follow-tunnel", input(store, blockList: true)),
    ]
}

@Test func fastestGroupEmitsSelectorAndBuilderPopulatesPlanProbeFields() throws {
    let fastGroupID = UUID(uuidString: "00000000-0000-4000-8000-000000000051")!
    let liveGroupID = UUID(uuidString: "00000000-0000-4000-8000-000000000052")!
    let disabledGroupID = UUID(uuidString: "00000000-0000-4000-8000-000000000053")!
    var store = twoTunnelStore()
    store.groups = [
        TunnelGroup(
            id: fastGroupID, name: "Fast", members: [Fixtures.workID, Fixtures.homeID],
            policy: .fastest, createdAt: Fixtures.date),
        TunnelGroup(
            id: liveGroupID, name: "Live", members: [Fixtures.homeID, Fixtures.workID],
            policy: .firstLive, createdAt: Fixtures.date),
        TunnelGroup(
            id: disabledGroupID, name: "Off", isEnabled: false,
            members: [Fixtures.workID, Fixtures.homeID], policy: .fastest, createdAt: Fixtures.date),
    ]
    store.settings.probeURL = "https://probe.example/generate_204"
    let secrets = PlanSecrets(
        vlessUUIDs: [Fixtures.homeID: homeUUID],
        openVPNConfigs: [Fixtures.workID: "client\nremote vpn.example.org 1194\n"])
    let result = RuntimePlanBuilder.build(store: store, secrets: secrets, bundlePath: bundlePath)

    let config = try json(result.plan.singBox.config)
    let outbounds = try #require(config["outbounds"] as? [[String: Any]])
    let fast = try #require(
        outbounds.first { $0["tag"] as? String == "g-\(fastGroupID.uuidString.lowercased())" })
    #expect(fast["type"] as? String == "selector")
    #expect(fast["default"] as? String == Fixtures.work.outboundTag)
    #expect(fast["interrupt_exist_connections"] as? Bool == false)
    #expect(fast["url"] == nil)
    #expect(fast["interval"] == nil)

    #expect(result.plan.probeURL == "https://probe.example/generate_204")
    #expect(
        result.plan.groupPolicies == [
            fastGroupID.uuidString.lowercased(): .fastest,
            liveGroupID.uuidString.lowercased(): .firstLive,
        ])
    #expect(result.plan.effectiveGroupPolicies == result.plan.groupPolicies)
}

@Test func vlessWebSocketEarlyDataFromImportedLink() throws {
    let link =
        "vless://\(homeUUID)@server.example:443?security=tls&sni=s.example&type=ws&host=h.example&path=%2Fdemo%3Fed%3D2560"
    let imported = try VLESSURIParser.parse(link)
    let out = SingBoxConfigGenerator.vlessOutbound(imported.meta, tag: "t", uuid: imported.uuid)
    let ws = try #require(out["transport"] as? [String: Any])
    #expect(ws["path"] as? String == "/demo")
    #expect(ws["headers"] as? [String: String] == ["Host": "h.example"])
    #expect(ws["max_early_data"] as? Int == 2560)
    #expect(ws["early_data_header_name"] as? String == "Sec-WebSocket-Protocol")
    #expect(imported.meta.transport == .ws(path: "/demo?ed=2560", host: "h.example"))
}

@Test func vlessEarlyDataPreservesUnrelatedQueryBytes() throws {
    for path in [
        "/x?ed=", "/x?ed=0", "/x?ed=+4", "/x?ed=65536", "/x?ed=2&ed=4", "/x?seed=2560",
        "/x%3Fed%3D3", "/x?a=%2F&ed=123&b=+",
    ] {
        let meta = VLESSMeta(
            server: "s", port: 443, security: .tls, transport: .ws(path: path, host: nil))
        let out = SingBoxConfigGenerator.vlessOutbound(meta, tag: "t", uuid: homeUUID)
        let ws = try #require(out["transport"] as? [String: Any])
        if path.contains("ed=123&") {
            #expect(ws["path"] as? String == "/x?a=%2F&b=+")
            #expect(ws["max_early_data"] as? Int == 123)
        } else {
            #expect(ws["path"] as? String == path)
            #expect(ws["max_early_data"] == nil)
        }
    }
}
