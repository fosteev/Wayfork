import Foundation

enum ControlDoctorSimulationRunner {
    static func simulateSingleEnable(
        trace: DiagnosticTraceResult,
        in store: Store,
        missingSecrets: Set<UUID>,
        blockListAvailable: Bool,
        bundlePath: String
    ) -> ControlDoctorSimulation? {
        // Check if an active Direct override or higher-precedence rule already beat a disabled tunnel rule
        if let candidate = findDisabledCandidateForSimulation(
            trace: trace, in: store, missingSecrets: missingSecrets)
        {
            return runSimulation(
                candidateTunnelID: candidate.tunnelID,
                intendedRuleID: candidate.ruleID,
                directOverride: candidate.directOverride,
                query: trace.query,
                in: store,
                missingSecrets: missingSecrets,
                blockListAvailable: blockListAvailable,
                bundlePath: bundlePath
            )
        }
        return nil
    }

    private struct Candidate {
        var ruleID: UUID
        var tunnelID: UUID
        var directOverride: Bool
    }

    private static func findDisabledCandidateForSimulation(
        trace: DiagnosticTraceResult,
        in store: Store,
        missingSecrets: Set<UUID>
    ) -> Candidate? {
        if let configured = trace.configured,
            configured.skipReason == .tunnelDisabled
                || configured.skipReason == .groupNoRoutedMembers
        {
            if let tid = candidateTunnelID(
                for: configured, in: store, missingSecrets: missingSecrets)
            {
                return Candidate(ruleID: configured.ruleId, tunnelID: tid, directOverride: false)
            }
        }
        // Also handle the case where a Direct override won in Tier 1 ahead of a disabled tunnel rule.
        if trace.winner?.isDirectTier == true,
            let laterDisabled = trace.skipped.first(where: {
                $0.skipReason == .tunnelDisabled || $0.skipReason == .groupNoRoutedMembers
            }),
            let tid = candidateTunnelID(
                for: laterDisabled, in: store, missingSecrets: missingSecrets)
        {
            return Candidate(ruleID: laterDisabled.ruleId, tunnelID: tid, directOverride: true)
        }
        return nil
    }

    private static func candidateTunnelID(
        for entry: DiagnosticRuleEntry,
        in store: Store,
        missingSecrets: Set<UUID>
    ) -> UUID? {
        if let tid = entry.tunnelId, let tunnel = store.tunnel(id: tid),
            !tunnel.isEnabled, !missingSecrets.contains(tid)
        {
            return tid
        }
        if let gid = entry.groupId, let group = store.group(id: gid), group.isEnabled {
            return group.members.first { memberID in
                guard let tunnel = store.tunnel(id: memberID) else { return false }
                return !tunnel.isEnabled && !missingSecrets.contains(memberID)
            }
        }
        return nil
    }

    private static func runSimulation(
        candidateTunnelID: UUID,
        intendedRuleID: UUID,
        directOverride: Bool,
        query: DiagnosticQuery,
        in store: Store,
        missingSecrets: Set<UUID>,
        blockListAvailable: Bool,
        bundlePath: String
    ) -> ControlDoctorSimulation {
        let beforeAvailable = RuleValidator.availableExitIDs(store, missingSecrets: missingSecrets)
        var simStore = store
        if let idx = simStore.tunnels.firstIndex(where: { $0.id == candidateTunnelID }) {
            simStore.tunnels[idx].isEnabled = true
        }
        let simAvailable = RuleValidator.availableExitIDs(simStore, missingSecrets: missingSecrets)
        let simTrace = RuleTrace.diagnose(
            query,
            in: simStore,
            missingSecrets: missingSecrets,
            routedExitIDs: simAvailable,
            blockListAvailable: blockListAvailable
        )

        let intendedRuleWins =
            !directOverride && !simTrace.builtInLocal && !simTrace.excludedFromTUN
            && simTrace.winner?.ruleId == intendedRuleID

        let blockerCode: String?
        if intendedRuleWins {
            blockerCode = nil
        } else if directOverride || simTrace.winner?.isDirectTier == true {
            blockerCode = "DIRECT_OVERRIDE"
        } else if simTrace.winner != nil {
            blockerCode = "RULE_SHADOWED"
        } else if let skip = simTrace.configured?.skipReason {
            switch skip {
            case .pausedList: blockerCode = "PAUSED_LIST"
            case .missingSecret: blockerCode = "SECRET_MISSING"
            default: blockerCode = "RULE_SHADOWED"
            }
        } else {
            blockerCode = "RULE_SHADOWED"
        }

        let resolved = RuleValidator.resolvedRules(simStore, routedExitIDs: simAvailable)
        let affectedGroupIDs = Set(
            simStore.groups.filter {
                $0.isEnabled && $0.members.contains(candidateTunnelID)
            }.map(\.id))
        let enabledRulesUsingExit = resolved.filter { row in
            guard let exitID = row.target.exitID else { return false }
            return exitID == candidateTunnelID || affectedGroupIDs.contains(exitID)
        }.count

        let defaultImpact: Bool = {
            guard let defaultID = store.defaultTunnelID else { return false }
            return !beforeAvailable.contains(defaultID) && simAvailable.contains(defaultID)
        }()

        let baseHash = singBoxConfigHash(
            store: store, missingSecrets: missingSecrets,
            blockListAvailable: blockListAvailable, bundlePath: bundlePath)
        let simHash = singBoxConfigHash(
            store: simStore, missingSecrets: missingSecrets,
            blockListAvailable: blockListAvailable, bundlePath: bundlePath)

        return ControlDoctorSimulation(
            enableTunnelId: candidateTunnelID,
            intendedRuleWins: intendedRuleWins,
            enabledRulesUsingExit: enabledRulesUsingExit,
            defaultImpact: defaultImpact,
            groupImpact: affectedGroupIDs.count,
            engineMayRestart: baseHash != simHash,
            rollbackSeconds: ControlDeadline.defaultSeconds,
            blockerCode: blockerCode
        )
    }

    static func singBoxConfigHash(
        store: Store,
        missingSecrets: Set<UUID>,
        blockListAvailable: Bool,
        bundlePath: String
    ) -> String {
        var vlessUUIDs: [UUID: String] = [:]
        var wireGuardKeys: [UUID: WireGuardSecrets] = [:]
        var passwords: [UUID: String] = [:]
        var vmessUUIDs: [UUID: String] = [:]
        for tunnel in store.tunnels where tunnel.isEnabled && !missingSecrets.contains(tunnel.id) {
            switch tunnel.kind {
            case .openVPN: break
            case .vless: vlessUUIDs[tunnel.id] = "00000000-0000-4000-8000-000000000000"
            case .wireGuard: wireGuardKeys[tunnel.id] = WireGuardSecrets(privateKey: "sim-key")
            case .shadowsocks, .trojan: passwords[tunnel.id] = "sim-pass"
            case .vmess: vmessUUIDs[tunnel.id] = "00000000-0000-4000-8000-000000000000"
            }
        }
        let output = SingBoxConfigGenerator.generate(
            SingBoxConfigGenerator.Input(
                store: store,
                vlessUUIDs: vlessUUIDs,
                wireGuardKeys: wireGuardKeys,
                passwords: passwords,
                vmessUUIDs: vmessUUIDs,
                openVPNBinaryPath: RuntimePlanBuilder.openVPNBinaryPath(bundlePath: bundlePath),
                xrayBinaryPath: RuntimePlanBuilder.xrayBinaryPath(bundlePath: bundlePath),
                blockListPath: blockListAvailable
                    ? RuntimePlanBuilder.blockListPath(bundlePath: bundlePath) : nil
            ))
        return SingBoxPlan(config: output.config, ruleSets: output.ruleSets).configHash
    }
}
