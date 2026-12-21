import Foundation

public struct ControlDoctorQueryInfo: Codable, Sendable, Hashable {
    public var host: String?
    public var ip: String?
    public var app: String?
    public var network: String?
    public var process: String?
}

public struct ControlDoctorEffective: Codable, Sendable, Hashable {
    public var exit: String
    public var tunnelId: UUID?
    public var groupId: UUID?
    public var memberTunnelId: UUID?
    public var reason: String
}

public struct ControlDoctorSimulation: Codable, Sendable, Hashable {
    public var enableTunnelId: UUID
    public var intendedRuleWins: Bool
    public var enabledRulesUsingExit: Int
    public var defaultImpact: Bool
    public var groupImpact: Int
    public var engineMayRestart: Bool
    public var rollbackSeconds: Int
    public var blockerCode: String?
}

public struct ControlDoctorEffects: Codable, Sendable, Hashable {
    public var enabledRulesUsingExit: Int
    public var defaultImpact: Bool
    public var groupImpact: Int
    public var engineMayRestart: Bool
    public var rollbackSeconds: Int
}

public struct ControlDoctorNext: Codable, Sendable, Hashable {
    public var kind: String
    public var code: String?
    public var reason: String?
    public var requires: String?
    public var effects: ControlDoctorEffects?
    public var argv: [String]?
}

public struct ControlDoctorInput: Sendable {
    public var target: String
    public var process: String?
    public var network: RuleNetwork?
    public var afterChange: String?
    public var offline: Bool
    public var store: Store
    public var missingSecrets: Set<UUID>
    public var desiredOn: Bool
    public var configuredPlanHash: String?
    public var status: RuntimeStatus?
    public var blockListAvailable: Bool
    public var groupStates: [String: GroupState]
    public var supportedOps: Set<String>
    public var observation: ConnectionObserveReply?
    public var bundlePath: String

    public init(
        target: String,
        process: String? = nil,
        network: RuleNetwork? = nil,
        afterChange: String? = nil,
        offline: Bool = false,
        store: Store,
        missingSecrets: Set<UUID> = [],
        desiredOn: Bool = false,
        configuredPlanHash: String? = nil,
        status: RuntimeStatus? = nil,
        blockListAvailable: Bool = true,
        groupStates: [String: GroupState] = [:],
        supportedOps: Set<String> = [],
        observation: ConnectionObserveReply? = nil,
        bundlePath: String = "/Applications/Wayfork.app"
    ) {
        self.target = target
        self.process = process
        self.network = network
        self.afterChange = afterChange
        self.offline = offline
        self.store = store
        self.missingSecrets = missingSecrets
        self.desiredOn = desiredOn
        self.configuredPlanHash = configuredPlanHash
        self.status = status
        self.blockListAvailable = blockListAvailable
        self.groupStates = groupStates
        self.supportedOps = supportedOps
        self.observation = observation
        self.bundlePath = bundlePath
    }
}

public struct ControlDoctorReply: Codable, Sendable, Hashable {
    public var schemaVersion: Int
    public var ok: Bool
    public var code: String
    public var target: String
    public var query: ControlDoctorQueryInfo
    public var configured: DiagnosticRuleEntry?
    public var effective: ControlDoctorEffective
    public var skipped: [DiagnosticRuleEntry]
    public var planSync: String
    public var runtimeVerified: Bool
    public var configuredPlanHash: String?
    public var appliedPlanHash: String?
    public var simulation: ControlDoctorSimulation?
    public var observed: ObservedFlow?
    public var observedAmbiguous: Bool?
    public var stateRef: String
    public var missingDiscriminators: [String]
    public var ambiguousNames: [DiagnosticAmbiguousName]
    public var policyUncertain: Bool
    public var dnsUncertain: Bool
    public var caveats: [String]
    public var tcp: DiagnosticTransportOutcome?
    public var udp: DiagnosticTransportOutcome?
    public var next: ControlDoctorNext?
}
