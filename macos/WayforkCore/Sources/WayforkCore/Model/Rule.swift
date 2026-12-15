import Foundation

/// How a rule pattern is matched (docs/design/01-data-model.md): against a hostname for
/// the domain kinds, against the connecting process for `app`.
public enum RuleMatch: String, Codable, Sendable, CaseIterable {
    /// `example.com` covers `example.com` and every subdomain.
    case suffix
    /// `api.example.com` covers exactly that host.
    case exact
    /// `*.cdn.example.com`: `*` stands for one or more characters, dots included.
    case wildcard
    /// F10: the pattern is an absolute `.app` bundle path; every process inside the bundle
    /// (helpers included) matches, whatever it talks to.
    case app
    /// F11: the pattern is an IPv4 address or subnet (`10.8.0.0/24`); connections opened to
    /// an address in it match, names never do.
    case ip

    /// The kinds a typed pattern can take — what the match popup offers.
    public static let typedCases: [RuleMatch] = [.suffix, .exact, .wildcard, .ip]

    public var isApp: Bool { self == .app }
    public var isIP: Bool { self == .ip }
}

/// F23: the transport an app or IP rule is narrowed to. A rule without one covers both.
public enum RuleNetwork: String, Codable, Sendable, CaseIterable {
    case tcp
    case udp
}

/// Where a rule sends its traffic (F8): a tunnel, a group (F16), or `direct` for an
/// exception.
public enum RuleTarget: Sendable, Hashable {
    case tunnel(UUID)
    case group(UUID)
    case direct

    public var tunnelID: UUID? {
        if case .tunnel(let id) = self { return id }
        return nil
    }

    public var groupID: UUID? {
        if case .group(let id) = self { return id }
        return nil
    }

    /// The tunnel or group id; nil for Direct.
    public var exitID: UUID? {
        switch self {
        case .tunnel(let id), .group(let id): id
        case .direct: nil
        }
    }

    public var isDirect: Bool { self == .direct }

    /// sing-box outbound tag for this target (`"direct"`, `"t-<id>"`, or `"g-<id>"`).
    public var outboundTag: String {
        switch self {
        case .direct: "direct"
        case .tunnel(let id): Tunnel.outboundTagPrefix + id.uuidString.lowercased()
        case .group(let id): TunnelGroup.outboundTagPrefix + id.uuidString.lowercased()
        }
    }
}

/// `pattern → target`. Rules are ordered within their group; see `Store.effectiveRules`.
public struct Rule: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    /// Normalized by `RulePattern.normalize`: lowercase, punycode, no trailing dot for
    /// domains; an absolute bundle path for `app`; a canonical address / CIDR for `ip`.
    public var pattern: String
    public var match: RuleMatch {
        didSet { network = Rule.normalizedNetwork(network, for: match) }
    }
    public var listID: UUID?
    public var target: RuleTarget?
    public var isPinned: Bool { target != nil }
    public var isEnabled: Bool
    public var note: String?
    /// F23: narrows an app or IP rule to TCP or UDP; nil covers both. Always nil for the
    /// domain kinds, which feed DNS (docs/design/01-data-model.md).
    public var network: RuleNetwork? {
        didSet { network = Rule.normalizedNetwork(network, for: match) }
    }

    /// `network` as the model allows it: only app and IP rules keep one.
    public static func normalizedNetwork(_ network: RuleNetwork?, for match: RuleMatch)
        -> RuleNetwork?
    {
        match.isApp || match.isIP ? network : nil
    }

    /// The tunnel this rule routes to; nil for an exception or a group rule.
    public var tunnelID: UUID? { target?.tunnelID }
    /// The tunnel or group this rule routes to; nil for an exception.
    public var exitID: UUID? { target?.exitID }
    /// A Direct rule: carves the pattern out of the default tunnel or a broader rule.
    public var isException: Bool { target?.isDirect == true }
    /// An application rule (F10).
    public var isApp: Bool { match.isApp }
    /// An IP rule (F11).
    public var isIP: Bool { match.isIP }

    /// Concrete hostname suitable for an on-demand probe (F14), or nil for app, IP,
    /// single-label, or mid-pattern wildcard rules. Leading `*.` wildcards probe the
    /// apex domain so users can test rules like `*.example.com`.
    public var probeHost: String? {
        switch match {
        case .exact, .suffix:
            return pattern.contains(".") ? pattern : nil
        case .wildcard:
            guard pattern.hasPrefix("*.") else { return nil }
            let apex = String(pattern.dropFirst(2))
            return !apex.contains("*") && apex.contains(".") ? apex : nil
        case .app, .ip:
            return nil
        }
    }

    public init(
        id: UUID = UUID(),
        pattern: String,
        match: RuleMatch = .suffix,
        target: RuleTarget? = nil,
        listID: UUID? = nil,
        isEnabled: Bool = true,
        note: String? = nil,
        network: RuleNetwork? = nil
    ) {
        self.id = id
        self.pattern = pattern
        self.match = match
        self.target = target
        self.listID = listID
        self.isEnabled = isEnabled
        self.note = note
        self.network = Rule.normalizedNetwork(network, for: match)
    }

    public init(
        id: UUID = UUID(),
        pattern: String,
        match: RuleMatch = .suffix,
        tunnelID: UUID,
        isEnabled: Bool = true,
        note: String? = nil,
        network: RuleNetwork? = nil
    ) {
        self.init(
            id: id, pattern: pattern, match: match, target: .tunnel(tunnelID),
            isEnabled: isEnabled, note: note, network: network)
    }

    // MARK: - JSON (schema 1; `"match": "app"` needs schema 2, `network` schema 3; `groupID` is additive, F16)

    // A tunnel rule carries `tunnelID`, a group rule `groupID`; an exception carries
    // `"target": "direct"` and neither. A rule with none is invalid
    // (docs/design/01-data-model.md, F8 / F16).

    private enum CodingKeys: String, CodingKey {
        case id, listID, pattern, match, tunnelID, groupID, target, isEnabled, note, network
    }

    private static let directTargetName = "direct"

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        listID = try container.decodeIfPresent(UUID.self, forKey: .listID)
        pattern = try container.decode(String.self, forKey: .pattern)
        match = try container.decode(RuleMatch.self, forKey: .match)
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        note = try container.decodeIfPresent(String.self, forKey: .note)
        network = Rule.normalizedNetwork(
            try container.decodeIfPresent(RuleNetwork.self, forKey: .network), for: match)
        let bindings = [CodingKeys.target, .tunnelID, .groupID].filter { container.contains($0) }
        guard bindings.count <= 1 else { throw StoreCodec.Error.invalidDocument }
        if let key = bindings.first, try container.decodeNil(forKey: key) {
            throw StoreCodec.Error.invalidDocument
        }
        let targetName = try container.decodeIfPresent(String.self, forKey: .target)
        if let targetName {
            guard targetName == Rule.directTargetName else {
                throw DecodingError.dataCorruptedError(
                    forKey: .target, in: container,
                    debugDescription: "unknown rule target \"\(targetName)\"")
            }
            target = .direct
        } else if let tunnelID = try container.decodeIfPresent(UUID.self, forKey: .tunnelID) {
            target = .tunnel(tunnelID)
        } else if let groupID = try container.decodeIfPresent(UUID.self, forKey: .groupID) {
            target = .group(groupID)
        } else {
            guard listID != nil else {
                throw DecodingError.dataCorruptedError(
                    forKey: .listID, in: container,
                    debugDescription: "an inherited row needs listID")
            }
            target = nil
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(listID, forKey: .listID)
        try container.encode(pattern, forKey: .pattern)
        try container.encode(match, forKey: .match)
        switch target {
        case .tunnel(let tunnelID):
            try container.encode(tunnelID, forKey: .tunnelID)
        case .group(let groupID):
            try container.encode(groupID, forKey: .groupID)
        case .direct:
            try container.encode(Rule.directTargetName, forKey: .target)
        case nil: break
        }
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encodeIfPresent(note, forKey: .note)
        try container.encodeIfPresent(network, forKey: .network)
    }
}
