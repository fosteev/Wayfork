import Foundation

public enum ControlApplyOutcome: Sendable, Hashable {
    case off
    case pending(planHash: String?, tunnelState: String?, reason: String?)
    case connected(planHash: String?)
    case failed(message: String)
}

public enum ControlRevertReason: String, Sendable, Hashable {
    case requested
    case deadline
    case leftover
}

@MainActor
public protocol ControlRuntimeAdapter: AnyObject {
    var store: Store { get }
    var missingSecrets: Set<UUID> { get }
    var desiredOn: Bool { get }
    var status: RuntimeStatus? { get }
    var lastPlanHash: String? { get }
    var lastSingBoxConfigHash: String? { get }
    var blockListAvailable: Bool { get }
    var groupStates: [String: GroupState] { get }
    var bundlePath: String { get }
    var persistenceDisabled: Bool { get }

    @discardableResult
    func mutateStore(_ body: (inout Store) -> String?) -> String?
    func persistStore() async throws
    func applyAndAwait(
        expectedPlanHash: String?, tunnelID: UUID?, waitSeconds: Int
    ) async -> ControlApplyOutcome
    func reconnectTunnel(_ id: UUID) async -> Result<Void, ControlError>
    func areSecretsAccessible(for tunnelID: UUID) -> Bool
    func notifyRevert(description: String, reason: ControlRevertReason)
    func logControl(_ level: LogLevel, _ message: String)
}

extension ControlRuntimeAdapter {
    public func logControl(_ level: LogLevel, _ message: String) {}
}

public struct ControlActionHint: Codable, Sendable, Hashable {
    public var kind: String
    public var code: String?
    public var reason: String?
    public var requires: String?
    public var argv: [String]?
    public var then: [String]?
    public var resume: [String]?
    public var effects: ControlDoctorEffects?

    public init(
        kind: String,
        code: String? = nil,
        reason: String? = nil,
        requires: String? = nil,
        argv: [String]? = nil,
        then: [String]? = nil,
        resume: [String]? = nil,
        effects: ControlDoctorEffects? = nil
    ) {
        self.kind = kind
        self.code = code
        self.reason = reason
        self.requires = requires
        self.argv = argv
        self.then = then
        self.resume = resume
        self.effects = effects
    }
}

public struct ControlGuardedEffective: Codable, Sendable, Hashable {
    public var exit: String
    public var tunnelId: UUID?
    public var reason: String

    public init(exit: String, tunnelId: UUID? = nil, reason: String) {
        self.exit = exit
        self.tunnelId = tunnelId
        self.reason = reason
    }
}

public struct ControlGuardedChangeReply: Codable, Sendable, Hashable {
    public var schemaVersion: Int
    public var ok: Bool
    public var code: String
    public var operation: String?
    public var requestId: String?
    public var changeId: String?
    public var state: ControlChangeState?
    public var change: String?
    public var dryRun: Bool?
    public var writesPerformed: Bool?
    public var tunnelId: UUID?
    public var tunnelName: String?
    public var stateRef: String?
    public var expectedStateRef: String?
    public var currentStateRef: String?
    public var effective: ControlGuardedEffective?
    public var observed: ObservedFlow?
    public var targetVerified: Bool?
    public var applied: Bool?
    public var applyError: String?
    public var recoveryError: String?
    public var skipped: String?
    public var preservedNewerGuiEdits: Int?
    public var effects: ControlDoctorEffects?
    public var pending: ControlPendingInfo?
    public var candidates: [UUID]?
    public var message: String?
    public var next: ControlActionHint?
    public var undo: [String]?

    public init(
        schemaVersion: Int = ControlCatalog.currentSchemaVersion,
        ok: Bool,
        code: String,
        operation: String? = nil,
        requestId: String? = nil,
        changeId: String? = nil,
        state: ControlChangeState? = nil,
        change: String? = nil,
        dryRun: Bool? = nil,
        writesPerformed: Bool? = nil,
        tunnelId: UUID? = nil,
        tunnelName: String? = nil,
        stateRef: String? = nil,
        expectedStateRef: String? = nil,
        currentStateRef: String? = nil,
        effective: ControlGuardedEffective? = nil,
        observed: ObservedFlow? = nil,
        targetVerified: Bool? = nil,
        applied: Bool? = nil,
        applyError: String? = nil,
        recoveryError: String? = nil,
        skipped: String? = nil,
        preservedNewerGuiEdits: Int? = nil,
        effects: ControlDoctorEffects? = nil,
        pending: ControlPendingInfo? = nil,
        candidates: [UUID]? = nil,
        message: String? = nil,
        next: ControlActionHint? = nil,
        undo: [String]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.ok = ok
        self.code = code
        self.operation = operation
        self.requestId = requestId
        self.changeId = changeId
        self.state = state
        self.change = change
        self.dryRun = dryRun
        self.writesPerformed = writesPerformed
        self.tunnelId = tunnelId
        self.tunnelName = tunnelName
        self.stateRef = stateRef
        self.expectedStateRef = expectedStateRef
        self.currentStateRef = currentStateRef
        self.effective = effective
        self.observed = observed
        self.targetVerified = targetVerified
        self.applied = applied
        self.applyError = applyError
        self.recoveryError = recoveryError
        self.skipped = skipped
        self.preservedNewerGuiEdits = preservedNewerGuiEdits
        self.effects = effects
        self.pending = pending
        self.candidates = candidates
        self.message = message
        self.next = next
        self.undo = undo
    }
}
