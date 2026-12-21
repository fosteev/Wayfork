import Foundation

extension ControlChangeEngine {
    public func tunnelsEnable(_ params: ControlParams) async throws -> ControlGuardedChangeReply {
        try await setTunnelEnabled(params, targetEnabled: true, operation: "tunnels.enable")
    }

    public func tunnelsDisable(_ params: ControlParams) async throws -> ControlGuardedChangeReply {
        try await setTunnelEnabled(params, targetEnabled: false, operation: "tunnels.disable")
    }

    private func setTunnelEnabled(
        _ params: ControlParams,
        targetEnabled: Bool,
        operation: String
    ) async throws -> ControlGuardedChangeReply {
        guard let ref = params.tunnel ?? params.target, !ref.isEmpty else {
            throw ControlError(.badRequest, "tunnel id or name is required")
        }
        let deadlineSeconds: Int
        if params.confirmWithin != nil || params.dryRun != true {
            deadlineSeconds = try ControlDeadline.guardedSeconds(params.confirmWithin)
        } else {
            deadlineSeconds = ControlDeadline.defaultSeconds
        }
        let waitSeconds = try ControlTunnelHelpers.parseWaitSeconds(
            params.wait, deadlineSeconds: deadlineSeconds)

        if let guardFailure = writeGuardError() {
            return guardFailure
        }
        guard !adapter.persistenceDisabled else {
            throw ControlError(.internal, "store persistence is disabled")
        }

        let tunnel: Tunnel
        switch ControlTunnelHelpers.resolveTunnel(ref, in: adapter.store) {
        case .found(let found): tunnel = found
        case .ambiguous(let matches):
            return ControlGuardedChangeReply(
                ok: false, code: "AMBIGUOUS_NAME", operation: operation,
                requestId: params.requestId, writesPerformed: false,
                candidates: matches.map(\.id),
                message: "multiple tunnels match \(ref); use a tunnel id")
        case .notFound:
            return ControlGuardedChangeReply(
                ok: false, code: "NOT_FOUND", operation: operation,
                requestId: params.requestId, writesPerformed: false,
                message: "no tunnel named \(ref)")
        }

        if let reqId = params.requestId, !reqId.isEmpty,
            let existing = try idempotentReplay(
                requestId: reqId, operation: operation, tunnelId: tunnel.id)
        {
            return existing
        }

        let freshStateRef = ControlTunnelHelpers.computeTunnelStateRef(
            tunnelID: tunnel.id, operation: operation,
            store: adapter.store, missingSecrets: adapter.missingSecrets)
        let effects = ControlTunnelHelpers.computeImpact(
            tunnelID: tunnel.id, targetEnabled: targetEnabled,
            store: adapter.store, missingSecrets: adapter.missingSecrets,
            blockListAvailable: adapter.blockListAvailable,
            bundlePath: adapter.bundlePath, rollbackSeconds: deadlineSeconds)

        if params.dryRun == true {
            storeSnapshot(
                StateSnapshot(
                    stateRef: freshStateRef, query: nil, operation: operation,
                    tunnelID: tunnel.id, intendedRuleID: nil, effects: effects))
            return ControlGuardedChangeReply(
                ok: true, code: "DRY_RUN_PREVIEW", operation: operation,
                dryRun: true, writesPerformed: false, tunnelId: tunnel.id,
                tunnelName: tunnel.name, stateRef: freshStateRef, effects: effects)
        }

        if let ifState = params.ifState,
            let stale = verifyStatePrecondition(
                ifState: ifState, operation: operation, tunnel: tunnel,
                freshStateRef: freshStateRef, currentEffects: effects)
        {
            return stale
        }

        if tunnel.isEnabled == targetEnabled {
            return ControlGuardedChangeReply(
                ok: true, code: "NO_CHANGE", operation: operation, requestId: params.requestId,
                writesPerformed: false, tunnelId: tunnel.id, tunnelName: tunnel.name,
                stateRef: freshStateRef,
                message: "\(tunnel.name) is already \(targetEnabled ? "enabled" : "disabled")")
        }

        if targetEnabled,
            adapter.missingSecrets.contains(tunnel.id)
                || !adapter.areSecretsAccessible(for: tunnel.id)
        {
            let tidString = tunnel.id.uuidString.lowercased()
            return ControlGuardedChangeReply(
                ok: false, code: "CREDENTIALS_UNAVAILABLE", operation: operation,
                requestId: params.requestId, writesPerformed: false,
                tunnelId: tunnel.id, tunnelName: tunnel.name,
                message: "Saved credentials for \(tunnel.name) are missing or unreadable.",
                next: ControlActionHint(
                    kind: "user_action", code: "UNLOCK_CREDENTIAL_STORE",
                    reason:
                        "Saved tunnel credentials are unreadable while the credential store is locked or missing.",
                    resume: ["wayforkctl", "tunnels", "credentials-status", tidString, "--json"]))
        }

        if let existing = pending {
            return ControlGuardedChangeReply(
                ok: false, code: "PENDING_CHANGE_EXISTS", operation: operation,
                requestId: params.requestId, changeId: existing.changeId, state: existing.state,
                writesPerformed: false, pending: ControlPendingInfo(existing),
                message: "\"\(existing.description)\" is waiting; confirm or revert it first")
        }

        return try await commitGuardedTunnelToggle(
            tunnel: tunnel, targetEnabled: targetEnabled, operation: operation,
            params: params, deadlineSeconds: deadlineSeconds, waitSeconds: waitSeconds)
    }

    private func commitGuardedTunnelToggle(
        tunnel: Tunnel,
        targetEnabled: Bool,
        operation: String,
        params: ControlParams,
        deadlineSeconds: Int,
        waitSeconds: Int
    ) async throws -> ControlGuardedChangeReply {
        let changeId =
            "chg_v1_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))"
        let edit = StoreEdit.setTunnelEnabled(
            id: tunnel.id, from: tunnel.isEnabled, to: targetEnabled)
        let actionWord = targetEnabled ? "enable" : "disable"
        let desc = "\(actionWord) tunnel \(tunnel.name)"
        let now = Date()
        let nowRounded = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        let deadline = nowRounded.addingTimeInterval(TimeInterval(deadlineSeconds))
        var record = PendingControlChange(
            edit: edit, description: desc, deadline: deadline, changeId: changeId,
            requestId: params.requestId, state: .accepted, createdAt: nowRounded,
            appliedAt: nil, resourceId: tunnel.id, operation: operation)
        do {
            try journal.save(record)
        } catch {
            return ControlGuardedChangeReply(
                ok: false, code: "JOURNAL_WRITE_FAILED", operation: operation,
                requestId: params.requestId, writesPerformed: false,
                message: "cannot persist rollback journal: \(error.localizedDescription)")
        }

        let targetQuery = params.ifState.flatMap { issuedStateRefs[$0]?.query }
        activeBaseline = PendingBaseline(storeAtApply: adapter.store, tunnelID: tunnel.id)
        setActivePending(record, persistToJournal: false)

        if let skipped = adapter.mutateStore({ edit.apply(to: &$0) }) {
            try? journal.remove()
            setActivePending(nil, persistToJournal: false)
            throw ControlError(.invalid, skipped)
        }

        record.appliedAt = Date()
        record.state = .applied
        setActivePending(record, persistToJournal: true)
        do {
            try await adapter.persistStore()
        } catch {
            let errMsg = "cannot persist store: \(error.localizedDescription)"
            record.state = .recoveryFailed
            record.recoveryError = errMsg
            recoveryFailedError = errMsg
            setActivePending(record, persistToJournal: true)
            return ControlGuardedChangeReply(
                ok: false, code: "RECOVERY_FAILED", operation: operation,
                requestId: params.requestId, changeId: changeId, state: .recoveryFailed,
                writesPerformed: true, tunnelId: tunnel.id, tunnelName: tunnel.name,
                recoveryError: errMsg, message: errMsg)
        }

        let outcome = await adapter.applyAndAwait(
            expectedPlanHash: nil, tunnelID: tunnel.id, waitSeconds: waitSeconds)
        return finalizeToggleReply(
            record: &record, tunnel: tunnel, targetEnabled: targetEnabled,
            operation: operation, outcome: outcome, targetQuery: targetQuery)
    }
}
