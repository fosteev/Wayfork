import Foundation

extension ControlChangeEngine {
    public func recoverLeftoverOnLaunch(reconcileRuntime: Bool) async {
        switch journal.load() {
        case .none:
            return
        case .corrupt(let message):
            corruptJournalError = message
            setActivePending(nil, persistToJournal: false)
            adapter.logControl(.error, "control: \(message)")
        case .valid(let leftover):
            corruptJournalError = nil
            pending = leftover
            if leftover.state == .recoveryFailed {
                recoveryFailedError = leftover.recoveryError ?? "previous rollback failed"
            }
            _ = await revertPending(reason: .leftover, reconcileRuntime: reconcileRuntime)
        }
    }

    public func reconcilePendingRuntimeIfNeeded() async {
        if let active = pending, active.state == .recoveryFailed {
            _ = await revertPending(reason: .leftover, reconcileRuntime: true)
            return
        }
        guard needsRuntimeReconciliation else { return }
        guard adapter.desiredOn else {
            needsRuntimeReconciliation = false
            return
        }
        let outcome = await adapter.applyAndAwait(
            expectedPlanHash: nil, tunnelID: nil, waitSeconds: 15)
        switch outcome {
        case .connected, .off:
            needsRuntimeReconciliation = false
            recoveryFailedError = nil
        case .failed(let msg):
            recoveryFailedError = "runtime reconciliation failed: \(msg)"
            adapter.logControl(.error, "control: \(recoveryFailedError!)")
        case .pending(_, _, let reason):
            recoveryFailedError =
                "runtime reconciliation incomplete: \(reason ?? "plan did not sync")"
            adapter.logControl(.error, "control: \(recoveryFailedError!)")
        }
    }

    public func checkDeadlineIfOverdue(now: Date = Date()) async {
        guard let active = pending, active.state != .recoveryFailed else { return }
        if active.deadline <= now {
            _ = await revertPending(reason: .deadline, reconcileRuntime: true)
        } else {
            scheduleDeadlineTask(for: active)
        }
    }

    public func confirm(changeId: String?, protocolVersion: Int?) async throws -> Data {
        if let active = pending, active.changeId != nil {
            if changeId == nil {
                if (protocolVersion ?? 1) >= 2 {
                    return try encodeJSON(
                        ControlGuardedChangeReply(
                            ok: false, code: "CHANGE_ID_REQUIRED", changeId: active.changeId,
                            state: active.state, writesPerformed: false,
                            message:
                                "ID-bound change \(active.changeId!) is active; pass \(active.changeId!)"
                        ))
                }
                throw ControlError(
                    .pendingChange,
                    "ID-bound change active; run wayforkctl confirm \(active.changeId!)")
            }
            if changeId != active.changeId {
                return try encodeJSON(mismatchReply(for: changeId!))
            }
            return try await finalizeConfirm(active)
        }
        if let changeId {
            return try encodeJSON(mismatchReply(for: changeId))
        }
        guard let active = pending else {
            throw ControlError(.noPendingChange, "nothing to confirm")
        }
        guard gate.begin(.confirm, pending: active) else {
            throw ControlError(.pendingChange, "pending change is being resolved")
        }
        defer { gate.end(active) }
        try await adapter.persistStore()
        guard gate.owns(active, current: pending) else {
            throw ControlError(.pendingChange, "pending change changed during confirmation")
        }
        try journal.remove()
        setActivePending(nil, persistToJournal: false)
        adapter.logControl(.info, "control: confirmed \"\(active.description)\"")
        return try encodeJSON(ControlChangeReply(change: "confirmed: \(active.description)"))
    }

    public func revert(changeId: String?, protocolVersion: Int?) async throws -> Data {
        if let active = pending, active.changeId != nil {
            if changeId == nil {
                if (protocolVersion ?? 1) >= 2 {
                    return try encodeJSON(
                        ControlGuardedChangeReply(
                            ok: false, code: "CHANGE_ID_REQUIRED", changeId: active.changeId,
                            state: active.state, writesPerformed: false,
                            message:
                                "ID-bound change \(active.changeId!) is active; pass \(active.changeId!)"
                        ))
                }
                throw ControlError(
                    .pendingChange,
                    "ID-bound change active; run wayforkctl revert \(active.changeId!)")
            }
            if changeId != active.changeId {
                return try encodeJSON(mismatchReply(for: changeId!))
            }
            return try await executeGuardedRevert(active)
        }
        if let changeId {
            return try encodeJSON(mismatchReply(for: changeId))
        }
        guard let active = pending else {
            throw ControlError(.noPendingChange, "nothing to revert")
        }
        guard !gate.isBusy else {
            throw ControlError(.pendingChange, "pending change is being resolved")
        }
        let result = await revertPendingWithDetails(reason: .requested, reconcileRuntime: true)
        return try encodeJSON(
            ControlChangeReply(
                change: "reverted: \(active.description)",
                applied: result.recoveryError == nil && result.applied,
                applyError: result.recoveryError,
                skipped: result.skipped))
    }

    private func finalizeConfirm(_ active: PendingControlChange) async throws -> Data {
        guard gate.begin(.confirm, pending: active) else {
            return try encodeJSON(
                ControlGuardedChangeReply(
                    ok: false, code: "PENDING_CHANGE_EXISTS", changeId: active.changeId,
                    state: active.state, writesPerformed: false,
                    message: "pending change is currently being resolved"))
        }
        defer { gate.end(active) }
        try await adapter.persistStore()
        guard gate.owns(active, current: pending) else {
            return try encodeJSON(
                ControlGuardedChangeReply(
                    ok: false, code: "STALE_CHANGE", changeId: active.changeId,
                    writesPerformed: false, message: "pending change changed during confirmation"))
        }
        try journal.remove()
        setActivePending(nil, persistToJournal: false)
        if let cid = active.changeId, var tracked = historyByChangeId[cid] {
            tracked.state = .confirmed
            recordHistory(tracked)
        }
        adapter.logControl(.info, "control: confirmed \"\(active.description)\"")
        return try encodeJSON(
            ControlGuardedChangeReply(
                ok: true,
                code: "CHANGE_CONFIRMED",
                operation: "confirm",
                requestId: active.requestId,
                changeId: active.changeId,
                state: .confirmed,
                change: "confirmed: \(active.description)",
                tunnelId: active.resourceId
            ))
    }

    private func executeGuardedRevert(_ active: PendingControlChange) async throws -> Data {
        guard !gate.isBusy else {
            return try encodeJSON(
                ControlGuardedChangeReply(
                    ok: false, code: "PENDING_CHANGE_EXISTS", changeId: active.changeId,
                    state: active.state, writesPerformed: false,
                    message: "pending change is currently being resolved"))
        }
        let result = await revertPendingWithDetails(reason: .requested, reconcileRuntime: true)
        if let err = result.recoveryError {
            return try encodeJSON(
                ControlGuardedChangeReply(
                    ok: false,
                    code: "RECOVERY_FAILED",
                    operation: "revert",
                    requestId: active.requestId,
                    changeId: active.changeId,
                    state: .recoveryFailed,
                    change: "revert failed: \(active.description)",
                    applied: false,
                    recoveryError: err,
                    message: err
                ))
        }
        return try encodeJSON(
            ControlGuardedChangeReply(
                ok: true,
                code: "CHANGE_REVERTED",
                operation: "revert",
                requestId: active.requestId,
                changeId: active.changeId,
                state: .reverted,
                change: "reverted: \(active.description)",
                tunnelId: active.resourceId,
                applied: result.applied,
                skipped: result.skipped,
                preservedNewerGuiEdits: result.preservedGuiEdits
            ))
    }

    private func mismatchReply(for changeId: String) -> ControlGuardedChangeReply {
        if let tracked = historyByChangeId[changeId] {
            return ControlGuardedChangeReply(
                ok: false, code: "STALE_CHANGE", changeId: changeId, state: tracked.state,
                writesPerformed: false,
                message: "change \(changeId) is already \(tracked.state.rawValue)")
        }
        return ControlGuardedChangeReply(
            ok: false, code: "CHANGE_NOT_FOUND", changeId: changeId, writesPerformed: false,
            message: "no active pending change matching \(changeId)")
    }
}
