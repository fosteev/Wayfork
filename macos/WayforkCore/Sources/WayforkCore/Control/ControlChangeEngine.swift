import Foundation

@MainActor
public final class ControlChangeEngine {
    struct TrackedChange: Sendable {
        var changeId: String
        var requestId: String?
        var state: ControlChangeState
        var description: String
        var operation: String
        var resourceId: UUID?
        var createdAt: Date
        var appliedAt: Date?
        var recoveryError: String?
        var lastReply: ControlGuardedChangeReply?
        var targetQuery: DiagnosticQuery?
    }

    struct StateSnapshot: Sendable {
        var stateRef: String
        var query: DiagnosticQuery?
        var operation: String
        var tunnelID: UUID
        var intendedRuleID: UUID?
        var effects: ControlDoctorEffects
    }

    struct PendingBaseline: Sendable {
        var storeAtApply: Store
        var tunnelID: UUID?
    }

    public let adapter: any ControlRuntimeAdapter
    public let journal: ControlJournal

    public internal(set) var pending: PendingControlChange?
    public internal(set) var corruptJournalError: String?
    public internal(set) var recoveryFailedError: String?

    var needsRuntimeReconciliation = false
    var gate = ControlResolutionGate()
    var deadlineTask: Task<Void, Never>?
    var historyByChangeId: [String: TrackedChange] = [:]
    var historyOrder: [String] = []
    var changeIdByRequestId: [String: String] = [:]
    var issuedStateRefs: [String: StateSnapshot] = [:]
    var issuedStateRefOrder: [String] = []
    var activeBaseline: PendingBaseline?

    public init(adapter: any ControlRuntimeAdapter, journal: ControlJournal = ControlJournal()) {
        self.adapter = adapter
        self.journal = journal
    }

    deinit {
        deadlineTask?.cancel()
    }

    public func appliedAt(forChangeId changeId: String) -> Date? {
        if pending?.changeId == changeId { return pending?.appliedAt }
        return historyByChangeId[changeId]?.appliedAt
    }

    public func markTargetVerified(changeId: String) {
        if var active = pending, active.changeId == changeId,
            active.state == .connected || active.state == .applied
        {
            active.state = .targetVerified
            setActivePending(active, persistToJournal: true)
        }
        if var tracked = historyByChangeId[changeId],
            tracked.state == .connected || tracked.state == .applied
        {
            tracked.state = .targetVerified
            historyByChangeId[changeId] = tracked
        }
    }

    public func recordDoctorSnapshot(reply: ControlDoctorReply, query: DiagnosticQuery) {
        guard let sim = reply.simulation, let effects = reply.next?.effects else { return }
        storeSnapshot(
            StateSnapshot(
                stateRef: reply.stateRef,
                query: query,
                operation: "tunnels.enable",
                tunnelID: sim.enableTunnelId,
                intendedRuleID: reply.configured?.ruleId,
                effects: effects
            ))
    }

    public func writeGuardError() -> ControlGuardedChangeReply? {
        if let corrupt = corruptJournalError {
            return ControlGuardedChangeReply(
                ok: false,
                code: "JOURNAL_CORRUPT",
                state: .corruptJournal,
                writesPerformed: false,
                recoveryError: corrupt,
                message: corrupt,
                next: ControlActionHint(
                    kind: "user_action",
                    code: "RECOVER_CORRUPT_JOURNAL",
                    reason: corrupt,
                    resume: ["wayforkctl", "changes", "inspect", "--json"]
                )
            )
        }
        if let recovery = recoveryFailedError {
            return ControlGuardedChangeReply(
                ok: false,
                code: "RECOVERY_FAILED",
                changeId: pending?.changeId,
                state: .recoveryFailed,
                writesPerformed: false,
                recoveryError: recovery,
                message: recovery,
                next: ControlActionHint(
                    kind: "user_action",
                    code: "RECOVER_FAILED_CHANGE",
                    reason: recovery,
                    resume: ["wayforkctl", "changes", "inspect", "--json"]
                )
            )
        }
        return nil
    }

    public func beginLegacyPending(_ change: PendingControlChange) throws {
        if let blocked = writeGuardError() {
            throw ControlError(.pendingChange, blocked.message ?? blocked.code)
        }
        try journal.save(change)
        setActivePending(change, persistToJournal: false)
    }

    func storeSnapshot(_ snapshot: StateSnapshot) {
        issuedStateRefs[snapshot.stateRef] = snapshot
        issuedStateRefOrder.removeAll { $0 == snapshot.stateRef }
        issuedStateRefOrder.append(snapshot.stateRef)
        while issuedStateRefOrder.count > 64 {
            let evicted = issuedStateRefOrder.removeFirst()
            issuedStateRefs.removeValue(forKey: evicted)
        }
    }

    func recordHistory(_ entry: TrackedChange) {
        historyByChangeId[entry.changeId] = entry
        historyOrder.removeAll { $0 == entry.changeId }
        historyOrder.append(entry.changeId)
        if let req = entry.requestId { changeIdByRequestId[req] = entry.changeId }
        while historyOrder.count > 64 {
            let evicted = historyOrder.removeFirst()
            if let old = historyByChangeId.removeValue(forKey: evicted), let req = old.requestId,
                changeIdByRequestId[req] == evicted
            {
                changeIdByRequestId.removeValue(forKey: req)
            }
        }
    }

    func setActivePending(_ next: PendingControlChange?, persistToJournal: Bool) {
        pending = next
        deadlineTask?.cancel()
        deadlineTask = nil
        guard let next else {
            activeBaseline = nil
            return
        }
        if persistToJournal {
            try? journal.save(next)
        }
        if let changeId = next.changeId {
            var tracked =
                historyByChangeId[changeId]
                ?? TrackedChange(
                    changeId: changeId,
                    requestId: next.requestId,
                    state: next.state,
                    description: next.description,
                    operation: next.operation ?? "unknown",
                    resourceId: next.resourceId,
                    createdAt: next.createdAt,
                    appliedAt: next.appliedAt,
                    recoveryError: next.recoveryError
                )
            tracked.state = next.state
            tracked.appliedAt = next.appliedAt
            tracked.recoveryError = next.recoveryError
            recordHistory(tracked)
        }
        guard next.state != .recoveryFailed else { return }
        scheduleDeadlineTask(for: next)
    }

    func scheduleDeadlineTask(for target: PendingControlChange, retryDelay: TimeInterval = 0) {
        deadlineTask?.cancel()
        deadlineTask = Task { [weak self] in
            let delay = max(retryDelay, target.deadline.timeIntervalSinceNow)
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            }
            guard !Task.isCancelled else { return }
            while self?.gate.isBusy == true {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
            }
            guard let self, !Task.isCancelled, self.pending == target else { return }
            _ = await self.revertPending(reason: .deadline, reconcileRuntime: true)
        }
    }
}
