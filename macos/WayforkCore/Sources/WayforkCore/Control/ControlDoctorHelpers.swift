import Foundation

extension ControlDoctor {
    static func appendRuntimeTunnelCaveats(
        target: RuleTarget,
        reason: String,
        store: Store,
        status: RuntimeStatus,
        into caveats: inout [String]
    ) {
        switch target {
        case .direct:
            break
        case .tunnel(let id):
            if store.tunnel(id: id)?.kind.isOpenVPN == true,
                status.tunnels[id.uuidString.lowercased()]?.isConnected != true
            {
                caveats.append("tunnel_down")
                if reason == "default_tunnel" { caveats.append("default_tunnel_down") }
            }
        case .group(let id):
            guard let group = store.group(id: id) else { break }
            let members = store.enabledMembers(of: group)
            let anyUp = members.contains { tunnel in
                if !tunnel.kind.isOpenVPN { return true }
                return status.tunnels[tunnel.id.uuidString.lowercased()]?.isConnected == true
            }
            if !anyUp {
                caveats.append("tunnel_down")
                if reason == "default_tunnel" { caveats.append("default_tunnel_down") }
            }
        }
    }

    static func buildEffective(
        trace: DiagnosticTraceResult,
        observed: ObservedFlow?,
        input: ControlDoctorInput
    ) -> ControlDoctorEffective {
        var tunnelId: UUID?
        var groupId: UUID?
        var memberTunnelId: UUID?
        switch trace.effectiveTarget {
        case .tunnel(let id):
            tunnelId = id
        case .group(let id):
            groupId = id
            let key = id.uuidString.lowercased()
            if let obsMember = observed?.memberTunnelId.flatMap(UUID.init(uuidString:)) {
                memberTunnelId = obsMember
            } else if let cached = input.groupStates[key]?.activeMember.flatMap(
                UUID.init(uuidString:))
            {
                memberTunnelId = cached
            }
        case .direct, nil:
            break
        }
        return ControlDoctorEffective(
            exit: trace.effectiveExit,
            tunnelId: tunnelId,
            groupId: groupId,
            memberTunnelId: memberTunnelId,
            reason: trace.effectiveReason
        )
    }

    static func resolveCode(
        input: ControlDoctorInput,
        trace: DiagnosticTraceResult,
        planSync: String,
        simulation: ControlDoctorSimulation?,
        observed: ObservedFlow?,
        observedAmbiguous: Bool?,
        effective: ControlDoctorEffective
    ) -> String {
        if !input.offline && !input.desiredOn { return "ROUTING_OFF" }
        if !input.offline && planSync == "stale" { return "PLAN_STALE" }
        if !input.offline && planSync == "unavailable" { return "PLAN_UNAVAILABLE" }
        if input.afterChange != nil {
            if let obs = observed {
                let matched: Bool
                if let tid = effective.tunnelId {
                    matched = obs.tunnelId == tid.uuidString.lowercased()
                } else if let gid = effective.groupId {
                    matched = obs.groupId == gid.uuidString.lowercased()
                } else {
                    matched = obs.exitTag == "direct"
                }
                return matched ? "EXPECTED_ROUTE_OBSERVED" : "ROUTE_MISMATCH"
            }
            return observedAmbiguous == true ? "OBSERVATION_AMBIGUOUS" : "ROUTE_UNVERIFIED"
        }
        if let skip = trace.configured?.skipReason {
            switch skip {
            case .tunnelDisabled:
                return trace.configured?.exitKind == "group" ? "GROUP_DISABLED" : "TUNNEL_DISABLED"
            case .groupNoRoutedMembers:
                return "GROUP_DISABLED"
            case .missingSecret:
                return "SECRET_MISSING"
            case .pausedList:
                return "PAUSED_LIST"
            case .disabledRule:
                return "DISABLED_RULE"
            case .tunnelMissing:
                return "TUNNEL_MISSING"
            case .duplicate, .shadowed, .ipRuleIgnoredForHost, .appRuleIgnoredWithoutProcess,
                .networkMismatch:
                break
            }
        }
        if trace.winner?.isDirectTier == true,
            trace.skipped.contains(where: {
                $0.skipReason == .tunnelDisabled || $0.skipReason == .groupNoRoutedMembers
                    || $0.skipReason == .missingSecret
            })
        {
            return "DIRECT_OVERRIDE"
        }
        if !trace.missingDiscriminators.isEmpty { return "MISSING_DISCRIMINATOR" }
        return "OK"
    }

    static func computeStateRef(
        query: DiagnosticQuery,
        trace: DiagnosticTraceResult,
        simulation: ControlDoctorSimulation?,
        store: Store,
        missingSecrets: Set<UUID>
    ) -> String {
        let operation = simulation != nil ? "tunnels.enable" : "doctor"
        let resourceID =
            simulation?.enableTunnelId.uuidString.lowercased()
            ?? trace.effectiveTarget?.exitID?.uuidString.lowercased() ?? "direct"
        var lines: [String] = [
            "target=\(query.normalizedTarget)",
            "kind=\(query.kind.rawValue)",
            "process=\(query.process ?? "")",
            "network=\(query.network?.rawValue ?? "")",
            "op=\(operation)",
            "resource=\(resourceID)",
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

    static func resolveNext(
        code: String,
        input: ControlDoctorInput,
        trace: DiagnosticTraceResult,
        simulation: ControlDoctorSimulation?,
        stateRef: String
    ) -> ControlDoctorNext? {
        if code == "ROUTING_OFF" {
            return ControlDoctorNext(
                kind: "stop", code: "ROUTING_OFF", reason: "Wayfork routing is off.")
        }
        if code == "PLAN_STALE" {
            return ControlDoctorNext(
                kind: "wait", code: "PLAN_STALE",
                reason: "Runtime plan differs from configured store; wait for apply to sync.")
        }
        if code == "PLAN_UNAVAILABLE" {
            return ControlDoctorNext(
                kind: "stop", code: "PLAN_UNAVAILABLE",
                reason: "Wayfork helper status is unavailable while routing is on.")
        }
        if code == "EXPECTED_ROUTE_OBSERVED", let changeId = input.afterChange {
            if input.supportedOps.contains("changes.inspect") {
                return ControlDoctorNext(
                    kind: "command",
                    requires: "original_read_succeeded_and_agent_still_online",
                    argv: ["wayforkctl", "confirm", changeId, "--json"])
            }
            return ControlDoctorNext(
                kind: "stop", code: "OPERATION_UNAVAILABLE",
                reason: "Guarded confirm <changeId> is not yet supported by the running app.")
        }
        if let sim = simulation, sim.intendedRuleWins {
            if input.supportedOps.contains("tunnels.enable") {
                return ControlDoctorNext(
                    kind: "command",
                    requires: "permission_to_enable_configured_tunnel",
                    effects: ControlDoctorEffects(
                        enabledRulesUsingExit: sim.enabledRulesUsingExit,
                        defaultImpact: sim.defaultImpact,
                        groupImpact: sim.groupImpact,
                        engineMayRestart: sim.engineMayRestart,
                        rollbackSeconds: sim.rollbackSeconds),
                    argv: [
                        "wayforkctl", "tunnels", "enable",
                        sim.enableTunnelId.uuidString.lowercased(),
                        "--if-state", stateRef, "--wait", "20s", "--json",
                    ])
            }
            return ControlDoctorNext(
                kind: "stop", code: "OPERATION_UNAVAILABLE",
                reason: "tunnels.enable is not yet supported by the running app.")
        }
        if let blocker = simulation?.blockerCode {
            return ControlDoctorNext(
                kind: "stop", code: blocker,
                reason: "Enabling the disabled tunnel would not win because \(blocker) applies.")
        }
        if !trace.missingDiscriminators.isEmpty {
            return ControlDoctorNext(
                kind: "stop", code: "MISSING_DISCRIMINATOR",
                reason:
                    "Specify \(trace.missingDiscriminators.joined(separator: ", ")) to disambiguate."
            )
        }
        return nil
    }
}
