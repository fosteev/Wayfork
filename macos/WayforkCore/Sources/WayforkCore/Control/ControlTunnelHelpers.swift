import Foundation

public struct ControlChangeInspectReply: Codable, Sendable, Hashable {
    public var schemaVersion: Int
    public var ok: Bool
    public var code: String
    public var requestId: String?
    public var changeId: String?
    public var state: ControlChangeState?
    public var description: String?
    public var operation: String?
    public var resourceId: UUID?
    public var secondsLeft: Int?
    public var recoveryError: String?
    public var message: String?
    public var next: ControlActionHint?
    public var undo: [String]?

    public init(
        schemaVersion: Int = ControlCatalog.currentSchemaVersion,
        ok: Bool,
        code: String,
        requestId: String? = nil,
        changeId: String? = nil,
        state: ControlChangeState? = nil,
        description: String? = nil,
        operation: String? = nil,
        resourceId: UUID? = nil,
        secondsLeft: Int? = nil,
        recoveryError: String? = nil,
        message: String? = nil,
        next: ControlActionHint? = nil,
        undo: [String]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.ok = ok
        self.code = code
        self.requestId = requestId
        self.changeId = changeId
        self.state = state
        self.description = description
        self.operation = operation
        self.resourceId = resourceId
        self.secondsLeft = secondsLeft
        self.recoveryError = recoveryError
        self.message = message
        self.next = next
        self.undo = undo
    }
}

public struct ControlTunnelRetryReply: Codable, Sendable, Hashable {
    public var schemaVersion: Int
    public var ok: Bool
    public var code: String
    public var operation: String
    public var tunnelId: UUID?
    public var tunnelName: String?
    public var effect: String?
    public var change: String?
    public var message: String?
    public var candidates: [UUID]?
    public var next: ControlActionHint?

    public init(
        schemaVersion: Int = ControlCatalog.currentSchemaVersion,
        ok: Bool,
        code: String,
        operation: String = "tunnels.retry",
        tunnelId: UUID? = nil,
        tunnelName: String? = nil,
        effect: String? = nil,
        change: String? = nil,
        message: String? = nil,
        candidates: [UUID]? = nil,
        next: ControlActionHint? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.ok = ok
        self.code = code
        self.operation = operation
        self.tunnelId = tunnelId
        self.tunnelName = tunnelName
        self.effect = effect
        self.change = change
        self.message = message
        self.candidates = candidates
        self.next = next
    }
}

enum ControlTunnelLookupResult: Sendable {
    case found(Tunnel)
    case ambiguous([Tunnel])
    case notFound
}

enum ControlTunnelHelpers {
    static func resolveTunnel(_ raw: String, in store: Store) -> ControlTunnelLookupResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = UUID(uuidString: trimmed), let exact = store.tunnel(id: id) {
            return .found(exact)
        }
        let lowered = trimmed.lowercased()
        let matches = store.tunnels.filter { $0.name.lowercased() == lowered }
        if matches.count == 1 { return .found(matches[0]) }
        if matches.count > 1 { return .ambiguous(matches) }
        return .notFound
    }

    static func computeTunnelStateRef(
        tunnelID: UUID,
        operation: String,
        store: Store,
        missingSecrets: Set<UUID>
    ) -> String {
        var lines: [String] = [
            "op=\(operation)",
            "resource=\(tunnelID.uuidString.lowercased())",
            "default=\(store.defaultTunnelID?.uuidString.lowercased() ?? "")",
            "block=\(store.settings.blockList.isEnabled)|\(store.settings.blockList.exceptions.joined(separator: ","))",
        ]
        for tunnel in store.tunnels {
            let secretMissing = missingSecrets.contains(tunnel.id)
            lines.append(
                "t:\(tunnel.id.uuidString.lowercased()):\(tunnel.isEnabled):\(tunnel.slot):\(secretMissing)"
            )
        }
        for group in store.groups {
            let members = group.members.map { $0.uuidString.lowercased() }.joined(separator: ",")
            lines.append(
                "g:\(group.id.uuidString.lowercased()):\(group.isEnabled):\(group.policy.rawValue):\(members)"
            )
        }
        for list in store.lists {
            lines.append("l:\(list.id.uuidString.lowercased()):\(list.isEnabled):\(list.target)")
        }
        for rule in store.rules {
            let tid =
                rule.target?.exitID?.uuidString.lowercased()
                ?? (rule.target == .direct ? "direct" : "")
            lines.append(
                "r:\(rule.id.uuidString.lowercased()):\(rule.listID?.uuidString.lowercased() ?? ""):\(rule.match.rawValue):\(rule.pattern):\(tid):\(rule.isEnabled):\(rule.network?.rawValue ?? "")"
            )
        }
        let hex = Hashing.sha256Hex(lines.joined(separator: "\n"))
        return "sr_v1_\(hex.prefix(16))"
    }

    static func computeImpact(
        tunnelID: UUID,
        targetEnabled: Bool,
        store: Store,
        missingSecrets: Set<UUID>,
        blockListAvailable: Bool,
        bundlePath: String,
        rollbackSeconds: Int
    ) -> ControlDoctorEffects {
        let beforeAvailable = RuleValidator.availableExitIDs(store, missingSecrets: missingSecrets)
        var simStore = store
        if let idx = simStore.tunnels.firstIndex(where: { $0.id == tunnelID }) {
            simStore.tunnels[idx].isEnabled = targetEnabled
        }
        let afterAvailable = RuleValidator.availableExitIDs(
            simStore, missingSecrets: missingSecrets)
        let affectedGroupIDs = Set(
            simStore.groups.filter {
                $0.isEnabled && $0.members.contains(tunnelID)
            }.map(\.id))
        let evalStore = targetEnabled ? simStore : store
        let evalAvailable = targetEnabled ? afterAvailable : beforeAvailable
        let resolved = RuleValidator.resolvedRules(evalStore, routedExitIDs: evalAvailable)
        let enabledRulesUsingExit = resolved.filter { row in
            guard let exitID = row.target.exitID else { return false }
            return exitID == tunnelID || affectedGroupIDs.contains(exitID)
        }.count
        let defaultImpact: Bool = {
            guard let defaultID = store.defaultTunnelID else { return false }
            return beforeAvailable.contains(defaultID) != afterAvailable.contains(defaultID)
        }()
        let baseHash = ControlDoctorSimulationRunner.singBoxConfigHash(
            store: store, missingSecrets: missingSecrets,
            blockListAvailable: blockListAvailable, bundlePath: bundlePath)
        let simHash = ControlDoctorSimulationRunner.singBoxConfigHash(
            store: simStore, missingSecrets: missingSecrets,
            blockListAvailable: blockListAvailable, bundlePath: bundlePath)
        return ControlDoctorEffects(
            enabledRulesUsingExit: enabledRulesUsingExit,
            defaultImpact: defaultImpact,
            groupImpact: affectedGroupIDs.count,
            engineMayRestart: baseHash != simHash,
            rollbackSeconds: rollbackSeconds
        )
    }

    static func parseWaitSeconds(_ raw: String?, deadlineSeconds: Int) throws -> Int {
        let requested: Int
        if let raw {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let s = Int(trimmed) {
                requested = s
            } else if trimmed.count >= 2, let value = Int(trimmed.dropLast()) {
                switch trimmed.last {
                case "s": requested = value
                case "m": requested = value * 60
                case "h": requested = value * 3600
                default:
                    throw ControlError(.badRequest, "invalid --wait duration: \(raw)")
                }
            } else {
                throw ControlError(.badRequest, "invalid --wait duration: \(raw)")
            }
            guard requested >= 0 else {
                throw ControlError(.badRequest, "--wait must be non-negative")
            }
        } else {
            requested = 20
        }
        return max(0, min(requested, min(30, deadlineSeconds - 10)))
    }
}
