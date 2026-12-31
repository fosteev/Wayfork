import Foundation

/// Desired runtime state, computed by the app and reconciled by the daemon
/// (docs/design/00-architecture.md, "Runtime plan").
public struct RuntimePlan: Codable, Sendable, Hashable {
    public static let currentVersion = 1
    /// Upper bounds enforced by the daemon before anything is written or spawned.
    public static let maxTunnels = Tunnel.maxSlots
    public static let maxConfigBytes = 1_048_576

    public var version: Int
    public var singBox: SingBoxPlan
    /// One entry per enabled OpenVPN tunnel. VLESS tunnels only exist inside the sing-box config.
    public var openVPN: [OpenVPNRuntime]
    /// One entry per enabled XHTTP VLESS tunnel (docs/design/04-tunnels.md, "VLESS over
    /// XHTTP"). Missing in plans from an older app: decodes as `[]`.
    public var xray: [XrayRuntime]
    /// `Settings.autoReconnect`: whether the daemon restarts an OpenVPN process after a
    /// transient failure. Not part of any hash; takes effect on the next failure.
    public var autoReconnect: Bool
    /// `Settings.logLevel`: sets `openvpn --verb`. Part of the OpenVPN diff key, so a change
    /// restarts every OpenVPN process (sing-box restarts anyway: `log.level` is in the config).
    public var logLevel: LogLevel
    /// Make Wayfork the system resolver while sing-box runs (F12, docs/design/05-daemon.md).
    public var overrideSystemDNS: Bool
    /// Optional custom HTTPS probe URL; nil uses Cloudflare primary + Google fallback.
    public var probeURL: String?
    public var probeOverrides: [String: TunnelProbe]
    /// Per-group policy keyed by lowercase group UUID; omitted when empty for backward compatibility.
    public var groupPolicies: [String: GroupPolicy]

    public init(
        version: Int = RuntimePlan.currentVersion,
        singBox: SingBoxPlan,
        openVPN: [OpenVPNRuntime],
        xray: [XrayRuntime] = [],
        autoReconnect: Bool = true,
        logLevel: LogLevel = .info,
        overrideSystemDNS: Bool = true,
        probeURL: String? = nil,
        probeOverrides: [String: TunnelProbe] = [:],
        groupPolicies: [String: GroupPolicy] = [:]
    ) {
        self.version = version
        self.singBox = singBox
        self.openVPN = openVPN
        self.xray = xray
        self.autoReconnect = autoReconnect
        self.logLevel = logLevel
        self.overrideSystemDNS = overrideSystemDNS
        self.probeURL = probeURL
        self.probeOverrides = probeOverrides
        self.groupPolicies = groupPolicies
    }

    private enum CodingKeys: String, CodingKey {
        case version, singBox, openVPN, xray, autoReconnect, logLevel, overrideSystemDNS
        case probeURL, probeOverrides, groupPolicies
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(singBox, forKey: .singBox)
        try c.encode(openVPN, forKey: .openVPN)
        try c.encode(xray, forKey: .xray)
        try c.encode(autoReconnect, forKey: .autoReconnect)
        try c.encode(logLevel, forKey: .logLevel)
        try c.encode(overrideSystemDNS, forKey: .overrideSystemDNS)
        if let probeURL, !probeURL.isEmpty {
            try c.encode(probeURL, forKey: .probeURL)
        }
        if !probeOverrides.isEmpty {
            try c.encode(probeOverrides, forKey: .probeOverrides)
        }
        if !groupPolicies.isEmpty {
            try c.encode(groupPolicies, forKey: .groupPolicies)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        singBox = try c.decode(SingBoxPlan.self, forKey: .singBox)
        openVPN = try c.decode([OpenVPNRuntime].self, forKey: .openVPN)
        xray = try c.decodeIfPresent([XrayRuntime].self, forKey: .xray) ?? []
        autoReconnect = try c.decodeIfPresent(Bool.self, forKey: .autoReconnect) ?? true
        logLevel = try c.decodeIfPresent(LogLevel.self, forKey: .logLevel) ?? .info
        overrideSystemDNS = try c.decodeIfPresent(Bool.self, forKey: .overrideSystemDNS) ?? true
        probeURL = try c.decodeIfPresent(String.self, forKey: .probeURL)
        probeOverrides =
            try c.decodeIfPresent([String: TunnelProbe].self, forKey: .probeOverrides) ?? [:]
        groupPolicies =
            try c.decodeIfPresent([String: GroupPolicy].self, forKey: .groupPolicies) ?? [:]
    }

    /// Resolves each `g-<id>` policy from `groupPolicies`, falling back to
    /// `singBox.groupOutbounds[id]` (`urltest` → `.fastest`, `selector` → `.firstLive`)
    /// for older plans that predate `groupPolicies`.
    public var effectiveGroupPolicies: [String: GroupPolicy] {
        var result: [String: GroupPolicy] = [:]
        for (id, outbound) in singBox.groupOutbounds {
            result[id] =
                groupPolicies[id] ?? (outbound.policy == .urltest ? .fastest : .firstLive)
        }
        return result
    }

    /// Routed tunnel definitions, including endpoints and exits with zero user rules.
    public var routedTunnelIDs: [String] {
        routedIDs(prefix: "t-")
    }

    /// Routed group definitions, independent of rule-set file topology.
    public var routedGroupIDs: [String] {
        routedIDs(prefix: "g-")
    }

    private func routedIDs(prefix: String) -> [String] {
        guard
            let root = try? JSONSerialization.jsonObject(with: Data(singBox.config.utf8))
                as? [String: Any]
        else { return [] }
        let definitions =
            (root["outbounds"] as? [[String: Any]] ?? [])
            + (root["endpoints"] as? [[String: Any]] ?? [])
        return Set(
            definitions.compactMap { definition -> String? in
                guard let tag = definition["tag"] as? String, tag.hasPrefix(prefix) else {
                    return nil
                }
                let id = String(tag.dropFirst(prefix.count))
                guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id else {
                    return nil
                }
                return id
            }
        ).sorted()
    }

    /// Hash over everything the daemon acts on; reported back as `RuntimeStatus.planHash`.
    public var planHash: String {
        var parts = [singBox.configHash]
        parts.append(
            contentsOf: singBox.ruleSets.keys.sorted().map {
                "\($0)=\(Hashing.sha256Hex(singBox.ruleSets[$0] ?? ""))"
            })
        parts.append(contentsOf: openVPN.map { "\($0.id)=\($0.configHash)" })
        parts.append(contentsOf: xray.map { "xray-\($0.id)=\($0.configHash)" })
        parts.append("overrideSystemDNS=\(overrideSystemDNS)")
        if let probeURL, !probeURL.isEmpty {
            parts.append("probeURL=\(probeURL)")
        }
        for id in probeOverrides.keys.sorted() {
            switch probeOverrides[id] {
            case .custom(let url): parts.append("probe-\(id)=\(url)")
            case .disabled: parts.append("probe-\(id)=disabled")
            case nil: break
            }
        }
        if !groupPolicies.isEmpty {
            parts.append(
                contentsOf: groupPolicies.keys.sorted().map {
                    "groupPolicy-\($0)=\(groupPolicies[$0]!.rawValue)"
                })
        }
        return Hashing.sha256Hex(parts.joined(separator: "\n"))
    }
}

public struct SingBoxPlan: Codable, Sendable, Hashable {
    /// `sing-box.json` contents.
    public var config: String
    /// `rules-t-<id>.json` file name → contents.
    public var ruleSets: [String: String]
    /// Hash of `config` alone; rule-set changes do not affect it, so the daemon can tell a
    /// hot-reloadable change from one that needs a restart.
    public var configHash: String

    /// `route.final` of the config — `direct` or the default tunnel's `t-<id>` (F8) — which
    /// is where a flow no rule matched ends up (F15 lists exactly those). nil when the
    /// config is not the generator's shape.
    public var routeFinal: String? {
        guard
            let root = try? JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any],
            let route = root["route"] as? [String: Any]
        else { return nil }
        return route["final"] as? String
    }

    /// Paths of the `binary` local rule-sets the config references — the bundled block
    /// list (F18) and nothing else in the generator's shape.
    public var binaryRuleSetPaths: [String] {
        guard
            let root = try? JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any],
            let route = root["route"] as? [String: Any],
            let ruleSets = route["rule_set"] as? [[String: Any]]
        else { return [] }
        return ruleSets.compactMap { ruleSet in
            guard ruleSet["type"] as? String == "local", ruleSet["format"] as? String == "binary"
            else { return nil }
            return ruleSet["path"] as? String
        }
    }

    /// Whether the config carries the block list's rule-set (F18).
    public var hasBlockList: Bool { !binaryRuleSetPaths.isEmpty }

    /// The local proxy inbounds of the config (F17): tag, listen address and port of every
    /// `mixed` inbound, in config order. Empty when the config is not the generator's shape.
    public var localProxyInbounds: [LocalProxyInbound] {
        guard
            let root = try? JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any],
            let inbounds = root["inbounds"] as? [[String: Any]]
        else { return [] }
        return inbounds.compactMap { inbound in
            guard inbound["type"] as? String == "mixed", let tag = inbound["tag"] as? String
            else { return nil }
            return LocalProxyInbound(
                tag: tag, listen: inbound["listen"] as? String ?? "",
                port: inbound["listen_port"] as? Int ?? 0)
        }
    }

    /// The group outbounds of the config by group id (F16): the policy behind each
    /// (`selector` = *first live*, `urltest` = *fastest*) and the member tunnel ids in the
    /// group's order. Empty when the config is not the generator's shape.
    public var groupOutbounds: [String: GroupOutbound] {
        guard
            let root = try? JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any],
            let outbounds = root["outbounds"] as? [[String: Any]]
        else { return [:] }
        var result: [String: GroupOutbound] = [:]
        for outbound in outbounds {
            guard let tag = outbound["tag"] as? String,
                let id = TunnelGroup.groupID(fromOutboundTag: tag),
                let type = outbound["type"] as? String,
                let policy = GroupOutbound.Policy(rawValue: type)
            else { continue }
            let members = (outbound["outbounds"] as? [String] ?? [])
                .compactMap(Tunnel.tunnelID(fromOutboundTag:))
            result[id] = GroupOutbound(policy: policy, members: members)
        }
        return result
    }

    public init(config: String, ruleSets: [String: String]) {
        self.config = config
        self.ruleSets = ruleSets
        configHash = Hashing.sha256Hex(config)
    }
}

/// One `mixed` inbound as the daemon sees it in the config (F17).
public struct LocalProxyInbound: Sendable, Hashable {
    public var tag: String
    public var listen: String
    public var port: Int

    public init(tag: String, listen: String, port: Int) {
        self.tag = tag
        self.listen = listen
        self.port = port
    }

    /// `t-<id>` / `g-<id>` the inbound feeds, per its tag; nil for a foreign tag.
    public var outboundTag: String? { LocalProxy.outboundTag(fromInboundTag: tag) }

    /// The tunnel or group id behind the tag; nil for a foreign tag.
    public var exitID: String? {
        guard let outboundTag else { return nil }
        return Tunnel.tunnelID(fromOutboundTag: outboundTag)
            ?? TunnelGroup.groupID(fromOutboundTag: outboundTag)
    }
}

/// One group outbound as the daemon sees it in the config (F16).
public struct GroupOutbound: Sendable, Hashable {
    public enum Policy: String, Sendable {
        /// The daemon points the `selector` at the chosen member.
        case selector
        /// Legacy `urltest` outbound (older plans before daemon-driven *fastest*).
        case urltest
    }

    public var policy: Policy
    /// Member tunnel ids in the group's order (usable members only — the generator left
    /// the others out).
    public var members: [String]

    public init(policy: Policy, members: [String]) {
        self.policy = policy
        self.members = members
    }
}

public struct OpenVPNRuntime: Codable, Sendable, Hashable, Identifiable {
    /// Tunnel id (`Tunnel.id.uuidString.lowercased()`).
    public var id: String
    /// `utun101`…
    public var interface: String
    /// Sanitized `.ovpn` body with inline certs/keys.
    public var config: String
    public var credentials: Credentials?
    public var keyPassphrase: String?
    /// Hash of `config` + credentials + passphrase: any change restarts the process.
    public var configHash: String

    public init(
        id: String,
        interface: String,
        config: String,
        credentials: Credentials? = nil,
        keyPassphrase: String? = nil
    ) {
        self.id = id
        self.interface = interface
        self.config = config
        self.credentials = credentials
        self.keyPassphrase = keyPassphrase
        configHash = Hashing.sha256Hex(
            [
                config,
                credentials?.username ?? "",
                credentials?.password ?? "",
                keyPassphrase ?? "",
            ].joined(separator: "\u{0}"))
    }
}

/// One bundled `xray` process: the loopback SOCKS side of an XHTTP VLESS tunnel.
public struct XrayRuntime: Codable, Sendable, Hashable, Identifiable {
    /// Tunnel id (`Tunnel.id.uuidString.lowercased()`).
    public var id: String
    /// `127.0.0.1` port of the SOCKS inbound (`Tunnel.xrayPort`).
    public var port: Int
    /// The full xray JSON, UUID included; the daemon writes it to the run directory.
    public var config: String
    /// Hash of `config`: any change restarts the process.
    public var configHash: String

    public init(id: String, port: Int, config: String) {
        self.id = id
        self.port = port
        self.config = config
        configHash = Hashing.sha256Hex(config)
    }
}
