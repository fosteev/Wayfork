import Foundation

extension ControlChangeEngine {
    public func inspectChange(
        changeId: String? = nil,
        requestId: String? = nil
    ) -> ControlChangeInspectReply {
        let resolvedChangeId: String?
        if let requestId, !requestId.isEmpty {
            if let mapped = changeIdByRequestId[requestId] {
                resolvedChangeId = mapped
            } else if pending?.requestId == requestId {
                resolvedChangeId = pending?.changeId
            } else {
                return ControlChangeInspectReply(
                    ok: false, code: "CHANGE_NOT_FOUND", requestId: requestId,
                    message: "no change recorded for requestId \(requestId)")
            }
        } else {
            resolvedChangeId = changeId
        }

        if let cid = resolvedChangeId, !cid.isEmpty {
            if let active = pending, active.changeId == cid {
                return inspectReply(for: active)
            }
            if let tracked = historyByChangeId[cid] {
                return ControlChangeInspectReply(
                    ok: true,
                    code: "OK",
                    requestId: tracked.requestId,
                    changeId: tracked.changeId,
                    state: tracked.state,
                    description: tracked.description,
                    operation: tracked.operation,
                    resourceId: tracked.resourceId,
                    secondsLeft: 0,
                    recoveryError: tracked.recoveryError,
                    undo: tracked.state == .confirmed || tracked.state == .reverted
                        || tracked.state == .expired
                        ? nil : ["wayforkctl", "revert", tracked.changeId, "--json"]
                )
            }
            return ControlChangeInspectReply(
                ok: false, code: "CHANGE_NOT_FOUND", requestId: requestId, changeId: cid,
                message: "no change recorded for \(cid)")
        }

        if let corrupt = corruptJournalError {
            return ControlChangeInspectReply(
                ok: true,
                code: "OK",
                state: .corruptJournal,
                recoveryError: corrupt,
                message: corrupt,
                next: ControlActionHint(
                    kind: "user_action",
                    code: "RECOVER_CORRUPT_JOURNAL",
                    reason: corrupt
                )
            )
        }
        if let active = pending {
            return inspectReply(for: active)
        }
        return ControlChangeInspectReply(
            ok: false, code: "NO_PENDING_CHANGE",
            message: "no active pending change")
    }

    private func inspectReply(for active: PendingControlChange) -> ControlChangeInspectReply {
        let info = ControlPendingInfo(active)
        let cid = active.changeId
        let tracked = cid.flatMap { historyByChangeId[$0] }
        let next: ControlActionHint?
        if active.state == .recoveryFailed {
            next = ControlActionHint(
                kind: "user_action",
                code: "RECOVER_FAILED_CHANGE",
                reason: active.recoveryError ?? recoveryFailedError ?? "rollback failed")
        } else if active.state == .connected, let cid {
            next = buildAfterChangeHint(changeId: cid, targetQuery: tracked?.targetQuery)
        } else if active.state == .targetVerified, let cid {
            next = ControlActionHint(
                kind: "command",
                requires: "original_read_succeeded_and_agent_still_online",
                argv: ["wayforkctl", "confirm", cid, "--json"])
        } else {
            next = nil
        }
        return ControlChangeInspectReply(
            ok: true,
            code: "OK",
            requestId: active.requestId,
            changeId: active.changeId,
            state: active.state,
            description: active.description,
            operation: active.operation,
            resourceId: active.resourceId,
            secondsLeft: info.secondsLeft,
            recoveryError: active.recoveryError ?? recoveryFailedError,
            next: next,
            undo: cid.map { ["wayforkctl", "revert", $0, "--json"] }
        )
    }

    public func retryTunnel(_ params: ControlParams) async throws -> ControlTunnelRetryReply {
        guard let ref = params.tunnel ?? params.target, !ref.isEmpty else {
            throw ControlError(.badRequest, "tunnel is required")
        }
        let tunnel: Tunnel
        switch ControlTunnelHelpers.resolveTunnel(ref, in: adapter.store) {
        case .found(let found): tunnel = found
        case .ambiguous(let matches):
            return ControlTunnelRetryReply(
                ok: false, code: "AMBIGUOUS_NAME",
                message: "multiple tunnels match \(ref); use a tunnel id",
                candidates: matches.map(\.id))
        case .notFound:
            if let uuid = UUID(uuidString: ref), adapter.store.group(id: uuid) != nil {
                return ControlTunnelRetryReply(
                    ok: false, code: "NOT_A_TUNNEL",
                    message: "\(ref) is a group, not a tunnel")
            }
            let lower = ref.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if adapter.store.groups.contains(where: { $0.name.lowercased() == lower }) {
                return ControlTunnelRetryReply(
                    ok: false, code: "NOT_A_TUNNEL",
                    message: "\(ref) is a group, not a tunnel")
            }
            return ControlTunnelRetryReply(
                ok: false, code: "NOT_FOUND", message: "no tunnel matching \(ref)")
        }

        let tidString = tunnel.id.uuidString.lowercased()
        guard tunnel.isEnabled else {
            return ControlTunnelRetryReply(
                ok: false,
                code: "TUNNEL_DISABLED",
                tunnelId: tunnel.id,
                tunnelName: tunnel.name,
                message: "tunnel is disabled; use tunnels.enable instead",
                next: ControlActionHint(
                    kind: "command",
                    requires: "permission_to_enable_configured_tunnel",
                    argv: ["wayforkctl", "tunnels", "enable", tidString, "--json"]
                )
            )
        }
        guard adapter.desiredOn else {
            return ControlTunnelRetryReply(
                ok: false,
                code: "ROUTING_OFF",
                tunnelId: tunnel.id,
                tunnelName: tunnel.name,
                message: "Wayfork is off",
                next: ControlActionHint(
                    kind: "stop", code: "ROUTING_OFF", reason: "Wayfork routing is off.")
            )
        }
        if adapter.missingSecrets.contains(tunnel.id)
            || !adapter.areSecretsAccessible(for: tunnel.id)
        {
            return ControlTunnelRetryReply(
                ok: false,
                code: "CREDENTIALS_UNAVAILABLE",
                tunnelId: tunnel.id,
                tunnelName: tunnel.name,
                message: "Saved credentials for \(tunnel.name) are missing or unreadable.",
                next: ControlActionHint(
                    kind: "user_action",
                    code: "UNLOCK_CREDENTIAL_STORE",
                    reason:
                        "Saved tunnel credentials are unreadable while the credential store is locked or missing.",
                    resume: ["wayforkctl", "tunnels", "credentials-status", tidString, "--json"]
                )
            )
        }

        let effect = tunnel.kind.hasProcess ? "process_restarted" : "probe_streak_reset"
        switch await adapter.reconnectTunnel(tunnel.id) {
        case .success:
            return ControlTunnelRetryReply(
                ok: true,
                code: "OK",
                tunnelId: tunnel.id,
                tunnelName: tunnel.name,
                effect: effect,
                change: "reconnect \(tunnel.name)"
            )
        case .failure(let err):
            return ControlTunnelRetryReply(
                ok: false,
                code: "RETRY_FAILED",
                tunnelId: tunnel.id,
                tunnelName: tunnel.name,
                effect: effect,
                change: "reconnect \(tunnel.name)",
                message: err.message
            )
        }
    }
}
