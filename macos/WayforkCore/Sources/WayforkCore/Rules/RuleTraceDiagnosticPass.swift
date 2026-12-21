import Foundation

extension RuleTrace {
    static func evaluatePass(
        _ query: DiagnosticQuery,
        in store: Store,
        missingSecrets: Set<UUID>,
        available: Set<UUID>,
        blockListAvailable: Bool,
        resolverShadowedOrFailed: Bool
    ) -> DiagnosticTraceResult {
        let builtInLocal =
            query.kind == .domain
            && (RuleSetGenerator.builtInDirectDomains.contains(query.normalizedTarget)
                || RuleSetGenerator.builtInDirectSuffixes.contains {
                    query.normalizedTarget.hasSuffix($0)
                })
        let reservedMatch =
            query.kind == .ip
            && query.ipPrefix.map { prefix in
                RulePattern.reservedRanges.contains { $0.contains(prefix) }
            } == true
        let activeResolved = RuleValidator.resolvedRules(store, routedExitIDs: available)
        let carved: [IPv4Prefix] = activeResolved.compactMap { row in
            guard case .tunnel = row.target, row.rule.isIP else { return nil }
            return IPv4Prefix(row.rule.pattern)
        }
        let excludedPrefixes = SingBoxConfigGenerator.routeExcludeAddresses(carving: carved)
            .compactMap(IPv4Prefix.init)
        let privateExcluded =
            query.kind == .ip && !reservedMatch
            && query.ipPrefix.map { prefix in
                excludedPrefixes.contains { $0.contains(prefix) }
            } == true
        let infraExcluded = builtInLocal || reservedMatch || privateExcluded

        var orderedRows: [DiagnosticOrderedRow] = []
        for list in store.lists {
            for rule in store.rules(in: list.id) {
                let binding = rule.target.map(RuleListTarget.exit) ?? list.target
                orderedRows.append(
                    DiagnosticOrderedRow(
                        list: list, rule: rule, binding: binding,
                        isDirectTier: binding == .exit(.direct)))
            }
        }
        let tiered = orderedRows.filter(\.isDirectTier) + orderedRows.filter { !$0.isDirectTier }

        var seenKeys: Set<String> = []
        var accepted: [(row: DiagnosticOrderedRow, target: RuleTarget)] = []
        var winner: DiagnosticRuleEntry?
        var configured: DiagnosticRuleEntry?
        var skipped: [DiagnosticRuleEntry] = []
        var hasActiveIPRules = false

        for row in tiered {
            let (target, baseSkip) = resolveRowTarget(
                row, in: store, missingSecrets: missingSecrets, available: available)
            var inactive = baseSkip
            if inactive == nil {
                let net = row.rule.network?.rawValue ?? "both"
                let key = "\(row.list.id)|\(row.rule.match.rawValue)|\(row.rule.pattern)|\(net)"
                if !seenKeys.insert(key).inserted {
                    inactive = .duplicate
                } else if accepted.contains(where: {
                    $0.row.rule.pattern == row.rule.pattern
                        && $0.row.rule.match == row.rule.match
                        && ($0.row.rule.network == nil || $0.row.rule.network == row.rule.network)
                }) {
                    inactive = .shadowed
                } else {
                    accepted.append((row, target))
                }
            }

            if row.rule.match == .ip && query.kind == .domain {
                if inactive == nil { hasActiveIPRules = true }
                skipped.append(
                    makeEntry(
                        row, target: target, in: store,
                        skipReason: inactive ?? .ipRuleIgnoredForHost))
                continue
            }
            if row.rule.match == .app && query.process == nil {
                skipped.append(
                    makeEntry(
                        row, target: target, in: store,
                        skipReason: inactive ?? .appRuleIgnoredWithoutProcess))
                continue
            }
            guard matchesTarget(row.rule, query: query) else { continue }

            if let qNet = query.network, let rNet = row.rule.network, rNet != qNet {
                skipped.append(
                    makeEntry(
                        row, target: target, in: store,
                        skipReason: inactive ?? .networkMismatch))
                continue
            }
            if let inactive {
                let entry = makeEntry(row, target: target, in: store, skipReason: inactive)
                skipped.append(entry)
                if configured == nil && winner == nil && !infraExcluded {
                    configured = entry
                }
                continue
            }
            if infraExcluded || winner != nil {
                skipped.append(
                    makeEntry(row, target: target, in: store, skipReason: .shadowed))
                continue
            }
            let entry = makeEntry(row, target: target, in: store, skipReason: nil)
            winner = entry
            if configured == nil { configured = entry }
        }

        let firstBroadIdx = accepted.firstIndex {
            matchesTarget($0.row.rule, query: query)
                && (query.network == nil
                    ? $0.row.rule.network == nil
                    : ($0.row.rule.network == nil || $0.row.rule.network == query.network))
        }
        let appScanPrefix = firstBroadIdx.map { accepted.prefix($0) } ?? accepted[...]
        let hasRelevantAppRules = appScanPrefix.contains { $0.row.rule.isApp }
        let hasTransportNarrowing = winner?.network != nil

        let (effTarget, effExit, effReason) = resolveEffective(
            builtInLocal: builtInLocal, reservedMatch: reservedMatch,
            privateExcluded: privateExcluded, winner: winner, configured: configured,
            in: store, available: available)

        let neverBlockExempted =
            query.kind == .domain
            && store.settings.blockList.exceptions.contains {
                query.normalizedTarget == $0 || query.normalizedTarget.hasSuffix("." + $0)
            }
        let blockedByDirectBeforeStep3 = builtInLocal || (winner?.isDirectTier == true)
        let policyUncertain =
            query.kind == .domain && store.settings.blockList.isEnabled && blockListAvailable
            && !blockedByDirectBeforeStep3 && !neverBlockExempted

        var caveats: [String] = []
        if query.kind == .domain && !builtInLocal
            && (winner != nil || effTarget != .direct)
        {
            caveats.append("doh_bypass")
        }
        if query.kind == .domain && hasRelevantAppRules { caveats.append("app_dns_overlap") }
        if query.kind == .domain && hasActiveIPRules { caveats.append("ip_dns_overlap") }
        if query.kind == .domain && hasTransportNarrowing {
            caveats.append("transport_dns_overlap")
        }
        if policyUncertain { caveats.append("block_list_policy_uncertain") }
        if query.kind == .domain && store.settings.blockList.isEnabled && !blockListAvailable {
            caveats.append("block_list_asset_missing")
        }
        if resolverShadowedOrFailed { caveats.append("resolver_override_shadowed") }
        if let issue = RuleValidator.defaultTunnelIssue(store, missingSecrets: missingSecrets),
            winner == nil && !infraExcluded
        {
            caveats.append("default_tunnel_\(issue)")
        }
        let dnsUncertain =
            query.kind == .domain
            && (hasRelevantAppRules || hasActiveIPRules || hasTransportNarrowing
                || resolverShadowedOrFailed || !store.settings.overrideSystemDNS)

        var missingDiscriminators: [String] = []
        if hasRelevantAppRules && query.process == nil {
            missingDiscriminators.append("process")
        }

        let ambiguous = collectAmbiguousNames(
            entries: [winner, configured].compactMap { $0 } + skipped, in: store)

        return DiagnosticTraceResult(
            query: query, winner: winner, configured: configured, skipped: skipped,
            effectiveTarget: effTarget, effectiveExit: effExit, effectiveReason: effReason,
            builtInLocal: builtInLocal, excludedFromTUN: reservedMatch || privateExcluded,
            isNotRouted: reservedMatch, hasRelevantAppRules: hasRelevantAppRules,
            hasActiveIPRules: hasActiveIPRules, hasTransportNarrowing: hasTransportNarrowing,
            policyUncertain: policyUncertain, neverBlockExempted: neverBlockExempted,
            dnsUncertain: dnsUncertain, caveats: caveats,
            missingDiscriminators: missingDiscriminators, ambiguousNames: ambiguous,
            tcpOutcome: nil, udpOutcome: nil)
    }
}
