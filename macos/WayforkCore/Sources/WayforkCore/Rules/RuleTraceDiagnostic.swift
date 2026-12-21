import Foundation

extension RuleTrace {
    /// Parses `target` (domain/URL, IPv4/CIDR, or `.app` path) and optional `process`/`network`.
    public static func parseDiagnosticQuery(
        target rawTarget: String,
        process rawProcess: String? = nil,
        network: RuleNetwork? = nil
    ) -> DiagnosticQuery? {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let parsedProcess: String?
        if let rawProcess {
            guard let normalized = normalizeProcessInput(rawProcess) else { return nil }
            parsedProcess = normalized
        } else {
            parsedProcess = nil
        }

        if let prefix = RulePattern.ipPrefix(fromInput: trimmed) {
            return DiagnosticQuery(
                rawTarget: rawTarget,
                normalizedTarget: prefix.canonical,
                kind: .ip,
                ipPrefix: prefix,
                process: parsedProcess,
                network: network
            )
        }
        if trimmed.hasPrefix("/") || trimmed.lowercased().hasPrefix("file://") {
            guard let app = try? RulePattern.normalize(trimmed, match: .app) else { return nil }
            return DiagnosticQuery(
                rawTarget: rawTarget,
                normalizedTarget: app,
                kind: .app,
                ipPrefix: nil,
                process: parsedProcess ?? app,
                network: network
            )
        }
        guard let host = try? RulePattern.normalize(trimmed, match: .exact),
            host == "localhost" || host.contains(".")
        else { return nil }
        return DiagnosticQuery(
            rawTarget: rawTarget,
            normalizedTarget: host,
            kind: .domain,
            ipPrefix: nil,
            process: parsedProcess,
            network: network
        )
    }

    public static func diagnose(
        _ query: DiagnosticQuery,
        in store: Store,
        missingSecrets: Set<UUID> = [],
        routedExitIDs: Set<UUID>? = nil,
        blockListAvailable: Bool = true,
        resolverShadowedOrFailed: Bool = false
    ) -> DiagnosticTraceResult {
        let available =
            routedExitIDs ?? RuleValidator.availableExitIDs(store, missingSecrets: missingSecrets)
        let primary = evaluatePass(
            query,
            in: store,
            missingSecrets: missingSecrets,
            available: available,
            blockListAvailable: blockListAvailable,
            resolverShadowedOrFailed: resolverShadowedOrFailed
        )

        guard query.network == nil else { return primary }

        var tcpQuery = query
        tcpQuery.network = .tcp
        let tcpPass = evaluatePass(
            tcpQuery, in: store, missingSecrets: missingSecrets, available: available,
            blockListAvailable: blockListAvailable,
            resolverShadowedOrFailed: resolverShadowedOrFailed)

        var udpQuery = query
        udpQuery.network = .udp
        let udpPass = evaluatePass(
            udpQuery, in: store, missingSecrets: missingSecrets, available: available,
            blockListAvailable: blockListAvailable,
            resolverShadowedOrFailed: resolverShadowedOrFailed)

        let diverges =
            tcpPass.effectiveTarget != udpPass.effectiveTarget
            || tcpPass.effectiveExit != udpPass.effectiveExit
            || tcpPass.winner?.ruleId != udpPass.winner?.ruleId
            || tcpPass.configured?.ruleId != udpPass.configured?.ruleId

        guard diverges else { return primary }

        var updated = primary
        if !updated.missingDiscriminators.contains("network") {
            updated.missingDiscriminators.append("network")
        }
        updated.tcpOutcome = DiagnosticTransportOutcome(
            winnerRuleId: tcpPass.winner?.ruleId,
            configuredRuleId: tcpPass.configured?.ruleId,
            configuredSkipReason: tcpPass.configured?.skipReason,
            exit: tcpPass.effectiveExit,
            reason: tcpPass.effectiveReason
        )
        updated.udpOutcome = DiagnosticTransportOutcome(
            winnerRuleId: udpPass.winner?.ruleId,
            configuredRuleId: udpPass.configured?.ruleId,
            configuredSkipReason: udpPass.configured?.skipReason,
            exit: udpPass.effectiveExit,
            reason: udpPass.effectiveReason
        )
        return updated
    }

    private static func normalizeProcessInput(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.lowercased().hasPrefix("file://") {
            guard let url = URL(string: s), url.isFileURL else { return nil }
            s = url.path
        }
        while s.count > 1, s.hasSuffix("/") { s.removeLast() }
        guard s.hasPrefix("/"), !s.contains("/../"), !s.contains("/./") else { return nil }
        return s
    }
}
