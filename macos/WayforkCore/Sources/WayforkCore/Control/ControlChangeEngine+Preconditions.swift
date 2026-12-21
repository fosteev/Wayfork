import Foundation

extension ControlChangeEngine {
    func idempotentReplay(
        requestId: String,
        operation: String,
        tunnelId: UUID
    ) throws -> ControlGuardedChangeReply? {
        guard let changeId = changeIdByRequestId[requestId],
            let tracked = historyByChangeId[changeId]
        else {
            return nil
        }
        guard tracked.operation == operation && tracked.resourceId == tunnelId else {
            throw ControlError(
                .badRequest, "requestId \(requestId) was already used for another operation")
        }
        if let active = pending, active.changeId == changeId {
            var reply =
                tracked.lastReply
                ?? ControlGuardedChangeReply(
                    ok: true, code: "OK", operation: operation, requestId: requestId,
                    changeId: changeId, state: active.state, tunnelId: tunnelId)
            reply.state = active.state
            reply.pending = ControlPendingInfo(active)
            return reply
        }
        var reply =
            tracked.lastReply
            ?? ControlGuardedChangeReply(
                ok: true, code: "OK", operation: operation, requestId: requestId,
                changeId: changeId, state: tracked.state, tunnelId: tunnelId)
        reply.state = tracked.state
        reply.pending = nil
        return reply
    }

    func verifyStatePrecondition(
        ifState: String,
        operation: String,
        tunnel: Tunnel,
        freshStateRef: String,
        currentEffects: ControlDoctorEffects
    ) -> ControlGuardedChangeReply? {
        if let snapshot = issuedStateRefs[ifState] {
            guard snapshot.operation == operation, snapshot.tunnelID == tunnel.id else {
                return staleStateReply(
                    expected: ifState, current: freshStateRef, code: "STALE_STATE",
                    targetQuery: snapshot.query,
                    message: "stateRef does not match \(operation) on \(tunnel.name)")
            }
            if let query = snapshot.query {
                let reEvaluated = try? ControlDoctor.evaluate(
                    ControlDoctorInput(
                        target: query.normalizedTarget,
                        process: query.process,
                        network: query.network,
                        offline: true,
                        store: adapter.store,
                        missingSecrets: adapter.missingSecrets,
                        blockListAvailable: adapter.blockListAvailable,
                        bundlePath: adapter.bundlePath
                    ))
                let currentRef = reEvaluated?.stateRef ?? freshStateRef
                guard currentRef == ifState else {
                    let sameWinningRule =
                        reEvaluated?.configured?.ruleId == snapshot.intendedRuleID
                        && reEvaluated?.simulation?.intendedRuleWins == true
                    let impactChanged =
                        reEvaluated?.simulation.map {
                            $0.enabledRulesUsingExit != snapshot.effects.enabledRulesUsingExit
                                || $0.defaultImpact != snapshot.effects.defaultImpact
                                || $0.groupImpact != snapshot.effects.groupImpact
                                || $0.engineMayRestart != snapshot.effects.engineMayRestart
                        } ?? false
                    let code = (sameWinningRule && impactChanged) ? "IMPACT_CHANGED" : "STALE_STATE"
                    return staleStateReply(
                        expected: ifState, current: currentRef, code: code, targetQuery: query,
                        message: "store or routing state changed since stateRef was issued")
                }
                return nil
            }
            if freshStateRef != ifState {
                let impactChanged =
                    currentEffects.enabledRulesUsingExit != snapshot.effects.enabledRulesUsingExit
                    || currentEffects.defaultImpact != snapshot.effects.defaultImpact
                    || currentEffects.groupImpact != snapshot.effects.groupImpact
                    || currentEffects.engineMayRestart != snapshot.effects.engineMayRestart
                let code = impactChanged ? "IMPACT_CHANGED" : "STALE_STATE"
                return staleStateReply(
                    expected: ifState, current: freshStateRef, code: code, targetQuery: nil,
                    message: "store or impact changed since stateRef was issued")
            }
            return nil
        }

        if freshStateRef != ifState {
            return staleStateReply(
                expected: ifState, current: freshStateRef, code: "STALE_STATE", targetQuery: nil,
                message: "stateRef mismatch; refresh read/doctor before retrying")
        }
        return nil
    }

    private func staleStateReply(
        expected: String,
        current: String,
        code: String,
        targetQuery: DiagnosticQuery?,
        message: String
    ) -> ControlGuardedChangeReply {
        var argv = ["wayforkctl", "doctor", targetQuery?.normalizedTarget ?? "TARGET"]
        if let net = targetQuery?.network {
            argv += ["--network", net.rawValue]
        }
        argv.append("--json")
        return ControlGuardedChangeReply(
            ok: false,
            code: code,
            writesPerformed: false,
            expectedStateRef: expected,
            currentStateRef: current,
            message: message,
            next: ControlActionHint(
                kind: "command",
                requires: "read_only_refresh",
                argv: argv
            )
        )
    }

    func finalizeToggleReply(
        record: inout PendingControlChange,
        tunnel: Tunnel,
        targetEnabled: Bool,
        operation: String,
        outcome: ControlApplyOutcome,
        targetQuery: DiagnosticQuery?
    ) -> ControlGuardedChangeReply {
        let changeId = record.changeId ?? ""
        let ok: Bool
        let code: String
        let applied: Bool
        let applyError: String?

        switch outcome {
        case .connected(let planHash):
            record.state = .connected
            record.expectedPlanHash = planHash
            ok = true
            code = targetEnabled ? "TUNNEL_CONNECTED" : "OK"
            applied = true
            applyError = nil
        case .off:
            record.state = .applied
            ok = true
            code = "APPLY_PENDING"
            applied = false
            applyError = "Wayfork is off; stored only"
        case .pending(let planHash, _, let reason):
            record.state = .applied
            record.expectedPlanHash = planHash
            ok = true
            code = "APPLY_PENDING"
            applied = false
            applyError = reason
        case .failed(let message):
            record.state = .applied
            ok = false
            code = "APPLY_FAILED"
            applied = false
            applyError = message
        }

        setActivePending(record, persistToJournal: true)
        let nextHint = buildAfterChangeHint(changeId: changeId, targetQuery: targetQuery)
        let reply = ControlGuardedChangeReply(
            ok: ok,
            code: code,
            operation: operation,
            requestId: record.requestId,
            changeId: changeId,
            state: record.state,
            change: record.description,
            writesPerformed: true,
            tunnelId: tunnel.id,
            tunnelName: tunnel.name,
            effective: ControlGuardedEffective(
                exit: targetEnabled ? tunnel.name : "Direct",
                tunnelId: targetEnabled ? tunnel.id : nil,
                reason: targetEnabled ? "tunnel_enabled" : "tunnel_disabled"),
            observed: nil,
            targetVerified: false,
            applied: applied,
            applyError: applyError,
            pending: ControlPendingInfo(record),
            next: nextHint,
            undo: ["wayforkctl", "revert", changeId, "--json"]
        )
        if var tracked = historyByChangeId[changeId] {
            tracked.state = record.state
            tracked.lastReply = reply
            tracked.targetQuery = targetQuery
            recordHistory(tracked)
        }
        return reply
    }

    func buildAfterChangeHint(changeId: String, targetQuery: DiagnosticQuery?) -> ControlActionHint
    {
        var thenArgv = ["wayforkctl", "doctor", targetQuery?.normalizedTarget ?? "TARGET"]
        if let proc = targetQuery?.process {
            thenArgv += ["--process", proc]
        }
        if let net = targetQuery?.network {
            thenArgv += ["--network", net.rawValue]
        }
        thenArgv += ["--after-change", changeId, "--json"]
        return ControlActionHint(kind: "retry_original", then: thenArgv)
    }
}
