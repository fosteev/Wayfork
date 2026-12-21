import Foundation

extension ControlChangeEngine {
    struct RevertOutcome: Sendable {
        var applied: Bool
        var skipped: String?
        var recoveryError: String?
        var preservedGuiEdits: Int
    }

    @discardableResult
    public func revertPending(
        reason: ControlRevertReason,
        reconcileRuntime: Bool = true
    ) async -> String? {
        let outcome = await revertPendingWithDetails(
            reason: reason, reconcileRuntime: reconcileRuntime)
        return outcome.recoveryError ?? outcome.skipped
    }

    func revertPendingWithDetails(
        reason: ControlRevertReason,
        reconcileRuntime: Bool
    ) async -> RevertOutcome {
        guard let current = pending else {
            return RevertOutcome(
                applied: false, skipped: nil, recoveryError: nil, preservedGuiEdits: 0)
        }
        guard gate.begin(.revert, pending: current) else {
            return RevertOutcome(
                applied: false, skipped: nil,
                recoveryError: "pending change is being resolved",
                preservedGuiEdits: 0)
        }
        defer { gate.end(current) }

        let preservedGuiEdits = countPreservedGuiEdits(
            baseline: activeBaseline, currentStore: adapter.store)
        var working = current
        var skipped: String?
        if working.storeReverted != true {
            skipped = adapter.mutateStore { working.edit.inverse.apply(to: &$0) }
        }
        do {
            try await adapter.persistStore()
            working.storeReverted = true
        } catch {
            let errMsg = "store persistence failed: \(error.localizedDescription)"
            return failRecovery(working, message: errMsg, preservedGuiEdits: preservedGuiEdits)
        }

        var runtimeApplied = false
        if reconcileRuntime {
            if adapter.desiredOn {
                let applyOutcome = await adapter.applyAndAwait(
                    expectedPlanHash: nil, tunnelID: working.resourceId, waitSeconds: 15)
                switch applyOutcome {
                case .connected:
                    runtimeApplied = true
                case .off:
                    runtimeApplied = false
                case .failed(let msg):
                    return failRecovery(
                        working, message: "runtime rollback failed: \(msg)",
                        preservedGuiEdits: preservedGuiEdits)
                case .pending(_, _, let reasonMsg):
                    let detail = reasonMsg ?? "runtime did not converge after rollback"
                    return failRecovery(
                        working, message: "runtime rollback incomplete: \(detail)",
                        preservedGuiEdits: preservedGuiEdits)
                }
            }
        } else {
            needsRuntimeReconciliation = true
        }

        do {
            try journal.remove()
        } catch {
            return failRecovery(
                working,
                message: "cannot remove pending journal: \(error.localizedDescription)",
                preservedGuiEdits: preservedGuiEdits)
        }

        recoveryFailedError = nil
        setActivePending(nil, persistToJournal: false)
        let finalState: ControlChangeState = reason == .leftover ? .expired : .reverted
        if let cid = current.changeId, var tracked = historyByChangeId[cid] {
            tracked.state = finalState
            tracked.recoveryError = nil
            recordHistory(tracked)
        }

        let why =
            switch reason {
            case .requested: "revert requested"
            case .deadline: "not confirmed in time"
            case .leftover: "the app quit before it was confirmed"
            }
        adapter.logControl(
            .warning,
            "control: reverted \"\(current.description)\" (\(why))"
                + (skipped.map { "; skipped: \($0)" } ?? ""))
        if reason != .requested {
            adapter.notifyRevert(description: current.description, reason: reason)
        }
        return RevertOutcome(
            applied: runtimeApplied, skipped: skipped, recoveryError: nil,
            preservedGuiEdits: preservedGuiEdits)
    }

    private func failRecovery(
        _ record: PendingControlChange,
        message: String,
        preservedGuiEdits: Int
    ) -> RevertOutcome {
        var failed = record
        failed.state = .recoveryFailed
        failed.recoveryError = message
        recoveryFailedError = message
        setActivePending(failed, persistToJournal: true)
        adapter.logControl(.error, "control: recovery_failed: \(message); journal retained")
        return RevertOutcome(
            applied: false, skipped: nil, recoveryError: message,
            preservedGuiEdits: preservedGuiEdits)
    }

    private func countPreservedGuiEdits(
        baseline: PendingBaseline?,
        currentStore: Store
    ) -> Int {
        guard let baseline else { return 0 }
        var count = 0
        if let tid = baseline.tunnelID,
            var expectedTunnel = baseline.storeAtApply.tunnel(id: tid),
            let currentTunnel = currentStore.tunnel(id: tid)
        {
            expectedTunnel.isEnabled = currentTunnel.isEnabled
            if expectedTunnel != currentTunnel { count += 1 }
        }
        let otherBefore = baseline.storeAtApply.tunnels.filter { $0.id != baseline.tunnelID }
        let otherAfter = currentStore.tunnels.filter { $0.id != baseline.tunnelID }
        if otherBefore != otherAfter { count += 1 }
        if baseline.storeAtApply.rules != currentStore.rules { count += 1 }
        if baseline.storeAtApply.lists != currentStore.lists { count += 1 }
        if baseline.storeAtApply.groups != currentStore.groups { count += 1 }
        if baseline.storeAtApply.settings != currentStore.settings { count += 1 }
        if baseline.storeAtApply.defaultTunnelID != currentStore.defaultTunnelID { count += 1 }
        return count
    }

    func encodeJSON<T: Encodable>(_ value: T) throws -> Data {
        try ControlWire.encoder().encode(value)
    }
}
