import Foundation

// Codable payloads exchanged over XPC as JSON `Data` (docs/design/05-daemon.md).

public struct DaemonInfo: Codable, Sendable, Hashable {
    public var version: String
    public var bundlePath: String
    /// CDHash of the running daemon executable (`CodeSignature.uniqueIdentifier`); nil for
    /// unsigned builds. Optional so that an older daemon still decodes.
    public var buildID: String?
    public var singBoxVersion: String
    public var openVPNVersion: String
    /// Optional so that an older daemon still decodes.
    public var xrayVersion: String?

    public init(
        version: String, bundlePath: String, buildID: String? = nil, singBoxVersion: String,
        openVPNVersion: String, xrayVersion: String? = nil
    ) {
        self.version = version
        self.bundlePath = bundlePath
        self.buildID = buildID
        self.singBoxVersion = singBoxVersion
        self.openVPNVersion = openVPNVersion
        self.xrayVersion = xrayVersion
    }
}

public enum EngineState: Codable, Sendable, Hashable {
    case stopped
    case starting
    case running(since: Date)
    case failed(reason: String)

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

/// State of one OpenVPN tunnel, owned by the daemon.
public enum TunnelState: Codable, Sendable, Hashable {
    case disabled
    case connecting(attempt: Int)
    case connected(since: Date, ip: String?, interface: String)
    case reconnecting(attempt: Int, nextIn: TimeInterval, reason: String?)
    case failed(reason: String, permanent: Bool)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

/// The daemon's hold on the system resolver (F12, docs/design/05-daemon.md, "System
/// resolver override").
public enum ResolverOverrideState: Codable, Sendable, Hashable {
    case off
    /// The primary service's DNS points at the TUN.
    case active(service: String)
    /// Written, but a manual entry in System Settings takes precedence.
    case shadowed(manual: [String])
    case failed(reason: String)
}

public struct RuntimeStatus: Codable, Sendable, Hashable {
    public var engine: EngineState
    /// By tunnel id (OpenVPN tunnels only).
    public var tunnels: [String: TunnelState]
    /// `RuntimePlan.planHash` of the last applied plan.
    public var planHash: String?
    /// Last `dhcp-option DNS` values pushed by each OpenVPN server, by tunnel id.
    public var otpChallenges: [String: String]?
    public var discoveredDNS: [String: [String]]
    /// F12: whether the system resolver currently points at the TUN.
    public var resolverOverride: ResolverOverrideState
    /// F17: tunnel / group ids whose local proxy port another program holds; the engine
    /// runs without those inbounds (docs/design/05-daemon.md, "Local proxy ports").
    public var proxyPortInUse: [String]

    public init(
        engine: EngineState = .stopped,
        tunnels: [String: TunnelState] = [:],
        planHash: String? = nil,
        discoveredDNS: [String: [String]] = [:],
        resolverOverride: ResolverOverrideState = .off,
        proxyPortInUse: [String] = []
    ) {
        self.engine = engine
        self.tunnels = tunnels
        self.planHash = planHash
        self.discoveredDNS = discoveredDNS
        self.resolverOverride = resolverOverride
        self.proxyPortInUse = proxyPortInUse
    }

    private enum CodingKeys: String, CodingKey {
        case otpChallenges, engine, tunnels, planHash, discoveredDNS, resolverOverride,
            proxyPortInUse
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        engine = try c.decode(EngineState.self, forKey: .engine)
        tunnels = try c.decode([String: TunnelState].self, forKey: .tunnels)
        planHash = try c.decodeIfPresent(String.self, forKey: .planHash)
        otpChallenges = try c.decodeIfPresent([String: String].self, forKey: .otpChallenges)
        discoveredDNS =
            try c.decodeIfPresent([String: [String]].self, forKey: .discoveredDNS) ?? [:]
        resolverOverride =
            try c.decodeIfPresent(ResolverOverrideState.self, forKey: .resolverOverride) ?? .off
        proxyPortInUse = try c.decodeIfPresent([String].self, forKey: .proxyPortInUse) ?? []
    }

    public static let stopped = RuntimeStatus()
}

public struct LogLine: Codable, Sendable, Hashable {
    public var ts: Date
    /// `daemon`, `sing-box`, `openvpn:<tunnel id>`, `xray:<tunnel id>`.
    public var source: String
    public var level: LogLevel
    public var message: String

    public init(ts: Date = Date(), source: String, level: LogLevel, message: String) {
        self.ts = ts
        self.source = source
        self.level = level
        self.message = message
    }
}

/// Errors the daemon reports back; codes follow the catalogue in docs/design/02-ux.md.
public enum DaemonError: Error, Codable, Sendable, Hashable {
    /// A bundled binary failed signature validation; nothing was started.
    case binaryUntrusted(path: String)
    /// The plan violated a limit (interface range, tunnel count, config size).
    case planInvalid(reason: String)
    /// `sing-box check` rejected the generated config (`singbox.configInvalid`).
    case configInvalid(output: String)
    /// sing-box exited early or crashed repeatedly (`singbox.startFailed`).
    case startFailed(logTail: [String])
    case tunnelNotFound(id: String)
    case notRunning
    case internalError(message: String)
}

public struct ApplyResult: Codable, Sendable, Hashable {
    public var ok: Bool
    public var error: DaemonError?

    public init(ok: Bool, error: DaemonError? = nil) {
        self.ok = ok
        self.error = error
    }

    public static let success = ApplyResult(ok: true)

    public static func failure(_ error: DaemonError) -> ApplyResult {
        ApplyResult(ok: false, error: error)
    }
}

/// Root-side material for "Export Diagnostics" (docs/design/06-logging.md).
public struct DaemonDiagnostics: Codable, Sendable, Hashable {
    public var daemonLogTail: [String]
    /// `sing-box`, `openvpn-<id>` → last lines of the raw log.
    public var childLogTails: [String: [String]]
    public var runDirectoryListing: [String]
    public var routes: String

    public init(
        daemonLogTail: [String],
        childLogTails: [String: [String]],
        runDirectoryListing: [String],
        routes: String
    ) {
        self.daemonLogTail = daemonLogTail
        self.childLogTails = childLogTails
        self.runDirectoryListing = runDirectoryListing
        self.routes = routes
    }
}

/// JSON codec used on both ends of the XPC connection.
public enum XPCCodec {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        try JSONCoding.compactEncoder.encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONCoding.decoder.decode(type, from: data)
    }
}

/// Traffic figures of one exit — a tunnel or Direct (F9). Rates cover
/// `TrafficSnapshot.interval`; totals run since Turn On.
public struct TrafficCounters: Codable, Sendable, Hashable {
    /// How long a UDP flow may keep sending without a single byte back before it counts as
    /// one-way (H3, docs/design/05-daemon.md "Traffic sampling").
    public static let oneWayUDPGrace: TimeInterval = 10

    public var downBytesPerSecond: Double
    public var upBytesPerSecond: Double
    public var downTotal: UInt64
    public var upTotal: UInt64
    /// Connections open at sample time.
    public var connections: Int
    /// UDP connections that sent but received nothing for `oneWayUDPGrace` — the signature
    /// of a tunnel server dropping UDP (H3). An aggregate count; no hosts or addresses.
    public var oneWayUDPFlows: Int

    public init(
        downBytesPerSecond: Double = 0, upBytesPerSecond: Double = 0, downTotal: UInt64 = 0,
        upTotal: UInt64 = 0, connections: Int = 0, oneWayUDPFlows: Int = 0
    ) {
        self.downBytesPerSecond = downBytesPerSecond
        self.upBytesPerSecond = upBytesPerSecond
        self.downTotal = downTotal
        self.upTotal = upTotal
        self.connections = connections
        self.oneWayUDPFlows = oneWayUDPFlows
    }

    private enum CodingKeys: String, CodingKey {
        case downBytesPerSecond, upBytesPerSecond, downTotal, upTotal, connections
        case oneWayUDPFlows
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        downBytesPerSecond = try c.decode(Double.self, forKey: .downBytesPerSecond)
        upBytesPerSecond = try c.decode(Double.self, forKey: .upBytesPerSecond)
        downTotal = try c.decode(UInt64.self, forKey: .downTotal)
        upTotal = try c.decode(UInt64.self, forKey: .upTotal)
        connections = try c.decode(Int.self, forKey: .connections)
        // Additive field: a payload from a build that predates it reads as zero.
        oneWayUDPFlows = try c.decodeIfPresent(Int.self, forKey: .oneWayUDPFlows) ?? 0
    }

    public static let zero = TrafficCounters()

    /// Nothing moved during the sampled interval.
    public var isIdle: Bool { downBytesPerSecond == 0 && upBytesPerSecond == 0 }
}

/// One traffic sample, pushed by the daemon once a second while sing-box runs
/// (docs/design/05-daemon.md, "Traffic sampling").
public struct TrafficSnapshot: Codable, Sendable, Hashable {
    public var sampledAt: Date
    /// Seconds covered by the rates (time since the previous sample).
    public var interval: TimeInterval
    /// By tunnel id (OpenVPN and VLESS alike). A tunnel that carried nothing since Turn On
    /// is absent; `counters(forTunnel:)` reads that as zero.
    public var tunnels: [String: TrafficCounters]
    /// Everything that bypasses the tunnels.
    public var direct: TrafficCounters
    /// Rates by matched user rule UUID. Nil means an older daemon without this capability;
    /// an empty dictionary is a supported sample with no attributed traffic.
    public var rules: [String: TrafficCounters]?
    /// Latency probes by tunnel id (F14); only tunnels the prober has looked at. Absent in
    /// a payload from a build that predates it.
    public var latency: [String: LatencySample]
    /// Hosts that took the default route since sing-box started, newest first, at most
    /// `RecentHost.capacity` (F15; docs/design/05-daemon.md, "Recent hosts").
    public var recentHosts: [RecentHost]
    /// Which member each routed group is using, by group id (F16; docs/design/05-daemon.md,
    /// "Group selection"). Absent in a payload from a build that predates it.
    public var groups: [String: GroupState]
    /// Flows and lookups the block list rejected since local midnight (F18); nil while the
    /// list is off or sing-box's log level is above `info` (nothing to count then).
    public var blockedToday: Int?
    /// Connections that could not be established since Turn On, newest first, at most
    /// `FailedHost.capacity` (F19; docs/design/05-daemon.md, "Failed connections").
    public var failedHosts: [FailedHost]
    /// Per-exit connection counters since Turn On (F20; docs/design/05-daemon.md,
    /// "Counters by exit"), keyed by exit id (`direct`, a tunnel id, a group id). Absent in
    /// a payload from a build that predates it.
    public var exits: [String: ExitStats]

    public init(
        sampledAt: Date, interval: TimeInterval, tunnels: [String: TrafficCounters],
        direct: TrafficCounters, latency: [String: LatencySample] = [:],
        recentHosts: [RecentHost] = [], groups: [String: GroupState] = [:],
        blockedToday: Int? = nil, failedHosts: [FailedHost] = [],
        exits: [String: ExitStats] = [:], rules: [String: TrafficCounters]? = nil
    ) {
        self.sampledAt = sampledAt
        self.interval = interval
        self.tunnels = tunnels
        self.direct = direct
        self.rules = rules
        self.latency = latency
        self.recentHosts = recentHosts
        self.groups = groups
        self.blockedToday = blockedToday
        self.failedHosts = failedHosts
        self.exits = exits
    }

    private enum CodingKeys: String, CodingKey {
        case sampledAt, interval, tunnels, direct, latency, recentHosts, groups, blockedToday
        case failedHosts, exits, rules
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sampledAt = try c.decode(Date.self, forKey: .sampledAt)
        interval = try c.decode(TimeInterval.self, forKey: .interval)
        tunnels = try c.decode([String: TrafficCounters].self, forKey: .tunnels)
        direct = try c.decode(TrafficCounters.self, forKey: .direct)
        rules = try c.decodeIfPresent([String: TrafficCounters].self, forKey: .rules)
        latency = try c.decodeIfPresent([String: LatencySample].self, forKey: .latency) ?? [:]
        recentHosts = try c.decodeIfPresent([RecentHost].self, forKey: .recentHosts) ?? []
        groups = try c.decodeIfPresent([String: GroupState].self, forKey: .groups) ?? [:]
        blockedToday = try c.decodeIfPresent(Int.self, forKey: .blockedToday)
        failedHosts = try c.decodeIfPresent([FailedHost].self, forKey: .failedHosts) ?? []
        exits = try c.decodeIfPresent([String: ExitStats].self, forKey: .exits) ?? [:]
    }

    public func counters(forTunnel id: String) -> TrafficCounters {
        tunnels[id] ?? .zero
    }

    public func counters(forRule id: UUID) -> TrafficCounters? {
        guard let rules else { return nil }
        return rules[id.uuidString.lowercased()] ?? .zero
    }
}

/// What sing-box's `selector` for one group currently points at (F16).
public struct GroupState: Codable, Sendable, Hashable {
    /// Tunnel id of the member in use; nil when sing-box named no member (none usable, or
    /// the Clash API did not answer for the group).
    public var activeMember: String?

    public init(activeMember: String? = nil) {
        self.activeMember = activeMember
    }
}

/// What the daemon's prober knows about one tunnel (docs/design/05-daemon.md, "Tunnel
/// latency"): one HTTP request through the tunnel every `LatencyProbe.interval`.
public struct LatencySample: Codable, Sendable, Hashable {
    /// The last probe's round trip; nil when it failed.
    public var milliseconds: Int?
    /// The last `LatencyProbe.historyLength` probes, oldest first; nil entries failed.
    public var history: [Int?]
    public var failedInARow: Int
    /// `failedInARow >= LatencyProbe.failureThreshold`.
    public var unreachable: Bool
    public var lastSuccess: Date?

    public init(
        milliseconds: Int? = nil, history: [Int?] = [], failedInARow: Int = 0,
        unreachable: Bool = false, lastSuccess: Date? = nil
    ) {
        self.milliseconds = milliseconds
        self.history = history
        self.failedInARow = failedInARow
        self.unreachable = unreachable
        self.lastSuccess = lastSuccess
    }
}

/// Constants shared by the daemon's prober and the card (docs/design/03-routing.md,
/// "Tunnel latency probe").
public enum LatencyProbe {
    /// Primary probe URL: small, anycast, no cookies.
    public static let url = "https://cp.cloudflare.com/generate_204"
    /// Fallback probe URL used only when the primary probe fails in default mode.
    public static let fallbackURL = "https://www.gstatic.com/generate_204"
    /// How long a tunnel prefers the fallback endpoint first after the primary failed.
    public static let fallbackStickyInterval: TimeInterval = 300
    /// Hysteresis tolerance (ms) for *fastest* group selection.
    public static let fastestTolerance = 50
    public static let interval: TimeInterval = 10
    public static let timeout: TimeInterval = 5
    /// Timeout for an on-demand host probe from the Rules tester (docs/design/07-rule-testing.md).
    public static let onDemandTimeout: TimeInterval = 10
    /// 2 minutes at `interval`.
    public static let historyLength = 12
    /// Failures in a row that mark a tunnel *unreachable*.
    public static let failureThreshold = 3
}

/// Request for an on-demand probe through a specific sing-box outbound (F14 / L2).
public struct ProbeRequest: Codable, Sendable, Hashable {
    public var host: String
    public var exitTag: String

    public init(host: String, exitTag: String) {
        self.host = host
        self.exitTag = exitTag
    }
}

/// Failure categories returned by `ProbeResult`.
public enum ProbeErrorKind: String, Error, Codable, Sendable, Hashable {
    case invalidHost
    case invalidExit
    case notRunning
    case busy
    case timeout
    case failed
}

/// Reply from an on-demand host probe (`WayforkDaemonXPC.probe`).
public struct ProbeResult: Codable, Sendable, Hashable {
    public var ok: Bool
    /// Round-trip delay reported by sing-box when `ok` is true.
    public var milliseconds: Int?
    /// Active tunnel UUID when `exitTag` is a group (`g-<id>`) and sing-box reported `now`.
    public var activeMember: String?
    public var error: ProbeErrorKind?
    public var message: String?

    public init(
        ok: Bool,
        milliseconds: Int? = nil,
        activeMember: String? = nil,
        error: ProbeErrorKind? = nil,
        message: String? = nil
    ) {
        self.ok = ok
        self.milliseconds = milliseconds
        self.activeMember = activeMember
        self.error = error
        self.message = message
    }

    public static func success(milliseconds: Int, activeMember: String? = nil) -> ProbeResult {
        ProbeResult(ok: true, milliseconds: milliseconds, activeMember: activeMember)
    }

    public static func failure(_ error: ProbeErrorKind, message: String? = nil) -> ProbeResult {
        ProbeResult(ok: false, error: error, message: message)
    }
}

/// One domain that went the default way — direct, or through the default tunnel — with the
/// process that opened it (F15). Lives in memory on both sides, never on disk or in a log.
public struct RecentHost: Codable, Sendable, Hashable, Identifiable {
    /// The daemon keeps this many; the app shows a window of them.
    public static let capacity = 200

    /// Fake-ip or sniffed domain, lowercased.
    public var host: String
    /// Executable path from sing-box's `find_process`; nil when unknown.
    public var processPath: String?
    /// `"direct"` or the tunnel id the flow left through.
    public var exit: String
    public var lastSeen: Date

    public var id: String { host }

    public init(host: String, processPath: String? = nil, exit: String, lastSeen: Date) {
        self.host = host
        self.processPath = processPath
        self.exit = exit
        self.lastSeen = lastSeen
    }
}

/// Why a connection could not be established (F19), classified from sing-box's error
/// text by the daemon; the words are the app's (`FailedText`).
public enum FailureReason: Codable, Sendable, Hashable {
    /// `i/o timeout`.
    case noAnswer
    /// `connection refused`.
    case refused
    /// `connection reset by peer`.
    case reset
    /// The name did not resolve (`no such host`, NXDOMAIN, a failed lookup).
    case noSuchName
    /// The block list rejected the flow or answered the lookup (F18).
    case blocked
    /// `network is unreachable` / `no route to host` through a tunnel exit.
    case tunnelDown
    /// Anything else; the raw error text travels for the tooltip.
    case other(String)
}

/// One site + app that could not be reached, aggregated by the daemon (F19). Lives in
/// memory on both sides, never on disk.
public struct FailedHost: Codable, Sendable, Hashable, Identifiable {
    /// The daemon keeps this many rows; the oldest goes first.
    public static let capacity = 200

    /// Domain (sniffed or from the resolver) or `ip:port` when there was no name.
    public var host: String
    /// Executable path from sing-box's `find_process`; nil when unknown (log detail above
    /// `info`, or a lookup by the system resolver).
    public var processPath: String?
    /// `"direct"`, the tunnel or group id the flow left through, or `""` when the flow
    /// never reached an outbound (a blocked lookup).
    public var exit: String
    public var reason: FailureReason
    /// Tries since Turn On.
    public var count: Int
    public var lastSeen: Date

    /// Host + process, the row's identity in the pane.
    public var id: String { "\(host)|\(processPath ?? "")" }

    public init(
        host: String, processPath: String? = nil, exit: String, reason: FailureReason,
        count: Int = 1, lastSeen: Date
    ) {
        self.host = host
        self.processPath = processPath
        self.exit = exit
        self.reason = reason
        self.count = count
        self.lastSeen = lastSeen
    }
}

/// Connection counters for one exit since Turn On (F20), fed by the same lines
/// `FailedHost` reads. Lives in memory on both sides, never on disk.
public struct ExitStats: Codable, Sendable, Hashable {
    /// Connections opened through this exit; nil while no `match`/`using` line has been
    /// seen since the last `clear()` (log detail *Problems* — the *Via* column's own
    /// limit). 0 once a match line has been seen but this exit has carried nothing.
    public var opened: Int?
    /// Connections through this exit that could not be established.
    public var failed: Int
    /// Flows and lookups the block list rejected; only ever non-zero under the `direct`
    /// key (a blocked connection never reaches an outbound).
    public var blocked: Int
    public var lastFailure: FailureReason?
    public var lastFailedAt: Date?

    public init(
        opened: Int? = nil, failed: Int = 0, blocked: Int = 0, lastFailure: FailureReason? = nil,
        lastFailedAt: Date? = nil
    ) {
        self.opened = opened
        self.failed = failed
        self.blocked = blocked
        self.lastFailure = lastFailure
        self.lastFailedAt = lastFailedAt
    }
}

/// Request for narrowly filtered, short-lived connection observations (F25 `doctor`).
public struct ConnectionObserveRequest: Codable, Sendable, Hashable {
    public var target: String
    public var processPath: String?
    public var network: RuleNetwork?
    public var since: Date?
    public var expectedPlanHash: String?
    public var minGeneration: Int?
    public var changeId: String?

    public init(
        target: String,
        processPath: String? = nil,
        network: RuleNetwork? = nil,
        since: Date? = nil,
        expectedPlanHash: String? = nil,
        minGeneration: Int? = nil,
        changeId: String? = nil
    ) {
        self.target = target
        self.processPath = processPath
        self.network = network
        self.since = since
        self.expectedPlanHash = expectedPlanHash
        self.minGeneration = minGeneration
        self.changeId = changeId
    }
}

/// Single bounded, matched runtime flow observation (never an unfiltered connection dump).
public struct ObservedFlow: Codable, Sendable, Hashable {
    public var exitTag: String
    public var tunnelId: String?
    public var groupId: String?
    public var memberTunnelId: String?
    public var network: String
    public var ageMs: Int
    public var planHash: String?
    public var changeId: String?

    public init(
        exitTag: String,
        tunnelId: String? = nil,
        groupId: String? = nil,
        memberTunnelId: String? = nil,
        network: String,
        ageMs: Int,
        planHash: String? = nil,
        changeId: String? = nil
    ) {
        self.exitTag = exitTag
        self.tunnelId = tunnelId
        self.groupId = groupId
        self.memberTunnelId = memberTunnelId
        self.network = network
        self.ageMs = ageMs
        self.planHash = planHash
        self.changeId = changeId
    }
}

/// Reply from `WayforkDaemonXPC.observeConnections`.
public struct ConnectionObserveReply: Codable, Sendable, Hashable {
    public var observed: ObservedFlow?
    public var ambiguous: Bool

    public init(observed: ObservedFlow? = nil, ambiguous: Bool = false) {
        self.observed = observed
        self.ambiguous = ambiguous
    }
}
