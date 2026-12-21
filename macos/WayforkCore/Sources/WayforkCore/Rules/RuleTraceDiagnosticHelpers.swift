import Foundation

struct DiagnosticOrderedRow {
    var list: RuleList
    var rule: Rule
    var binding: RuleListTarget
    var isDirectTier: Bool
}

extension RuleTrace {
    static func resolveRowTarget(
        _ row: DiagnosticOrderedRow,
        in store: Store,
        missingSecrets: Set<UUID>,
        available: Set<UUID>
    ) -> (target: RuleTarget, skipReason: DiagnosticSkipReason?) {
        let resolved: RuleTarget
        switch row.binding {
        case .exit(let target):
            resolved = target
        case .everythingElse:
            if let id = store.defaultTunnelID, available.contains(id) {
                resolved = store.tunnel(id: id) != nil ? .tunnel(id) : .group(id)
            } else {
                resolved = .direct
            }
        }

        if !row.list.isEnabled { return (resolved, .pausedList) }
        if !row.rule.isEnabled { return (resolved, .disabledRule) }
        guard case .exit(let exitTarget) = row.binding, let exitID = exitTarget.exitID else {
            return (resolved, nil)
        }
        if let tunnel = store.tunnel(id: exitID) {
            if !tunnel.isEnabled { return (resolved, .tunnelDisabled) }
            if missingSecrets.contains(exitID) || !available.contains(exitID) {
                return (resolved, .missingSecret)
            }
            return (resolved, nil)
        }
        if let group = store.group(id: exitID) {
            if !group.isEnabled { return (resolved, .tunnelDisabled) }
            if !available.contains(exitID) { return (resolved, .groupNoRoutedMembers) }
            return (resolved, nil)
        }
        return (resolved, .tunnelMissing)
    }

    static func matchesTarget(_ rule: Rule, query: DiagnosticQuery) -> Bool {
        switch rule.match {
        case .exact, .suffix, .wildcard:
            guard query.kind == .domain else { return false }
            return RulePattern.matches(
                host: query.normalizedTarget, pattern: rule.pattern, match: rule.match)
        case .ip:
            guard query.kind == .ip, let qPrefix = query.ipPrefix,
                let rPrefix = IPv4Prefix(rule.pattern)
            else { return false }
            return rPrefix.subtracting(all: RulePattern.reservedRanges).contains {
                $0.contains(qPrefix)
            }
        case .app:
            guard let proc = query.process else { return false }
            return proc == rule.pattern || proc.hasPrefix(rule.pattern + "/")
        }
    }

    static func makeEntry(
        _ row: DiagnosticOrderedRow,
        target: RuleTarget,
        in store: Store,
        skipReason: DiagnosticSkipReason?
    ) -> DiagnosticRuleEntry {
        let exitName: String
        let exitKind: String
        var tunnelId: UUID?
        var groupId: UUID?
        var tunnelEnabled: Bool?
        switch target {
        case .direct:
            exitName = "Direct"
            exitKind = "direct"
        case .tunnel(let id):
            tunnelId = id
            if let t = store.tunnel(id: id) {
                exitName = t.name
                exitKind = "tunnel"
                tunnelEnabled = t.isEnabled
            } else {
                exitName = id.uuidString.lowercased()
                exitKind = "missing"
                tunnelEnabled = false
            }
        case .group(let id):
            groupId = id
            if let g = store.group(id: id) {
                exitName = g.name
                exitKind = "group"
                tunnelEnabled = g.isEnabled
            } else {
                exitName = id.uuidString.lowercased()
                exitKind = "missing"
                tunnelEnabled = false
            }
        }
        return DiagnosticRuleEntry(
            ruleId: row.rule.id,
            listId: row.list.id,
            list: row.list.name,
            pattern: row.rule.pattern,
            match: row.rule.match,
            network: row.rule.network,
            ruleEnabled: row.rule.isEnabled,
            listEnabled: row.list.isEnabled,
            isDirectTier: row.isDirectTier,
            exit: exitName,
            exitKind: exitKind,
            tunnelId: tunnelId,
            groupId: groupId,
            tunnelEnabled: tunnelEnabled,
            skipReason: skipReason
        )
    }

    static func resolveEffective(
        builtInLocal: Bool,
        reservedMatch: Bool,
        privateExcluded: Bool,
        winner: DiagnosticRuleEntry?,
        configured: DiagnosticRuleEntry?,
        in store: Store,
        available: Set<UUID>
    ) -> (target: RuleTarget?, exit: String, reason: String) {
        if builtInLocal { return (.direct, "Direct", "built_in_local") }
        if reservedMatch { return (nil, "Not routed", "excluded_from_tun") }
        if privateExcluded { return (.direct, "Direct", "excluded_from_tun") }
        if let winner {
            let target: RuleTarget
            if let tid = winner.tunnelId {
                target = .tunnel(tid)
            } else if let gid = winner.groupId {
                target = .group(gid)
            } else {
                target = .direct
            }
            let reason =
                (configured != nil && configured?.ruleId != winner.ruleId)
                ? "configured_exit_skipped" : "matched_rule"
            return (target, winner.exit, reason)
        }
        let hasSkippedConfigured = configured?.skipReason != nil
        if let id = store.defaultTunnelID, available.contains(id) {
            if let tunnel = store.tunnel(id: id) {
                return (
                    .tunnel(id), tunnel.name,
                    hasSkippedConfigured ? "configured_exit_skipped" : "default_tunnel"
                )
            }
            if let group = store.group(id: id) {
                return (
                    .group(id), group.name,
                    hasSkippedConfigured ? "configured_exit_skipped" : "default_tunnel"
                )
            }
        }
        return (.direct, "Direct", hasSkippedConfigured ? "configured_exit_skipped" : "unmatched")
    }

    static func collectAmbiguousNames(entries: [DiagnosticRuleEntry], in store: Store)
        -> [DiagnosticAmbiguousName]
    {
        var result: [DiagnosticAmbiguousName] = []
        var seen: Set<String> = []
        func append(_ item: DiagnosticAmbiguousName) {
            let key = "\(item.kind):\(item.id.uuidString.lowercased())"
            if seen.insert(key).inserted { result.append(item) }
        }
        for entry in entries {
            let listMatches = store.lists.filter {
                $0.name.caseInsensitiveCompare(entry.list) == .orderedSame
            }
            if listMatches.count > 1 {
                for l in listMatches {
                    append(DiagnosticAmbiguousName(id: l.id, name: l.name, kind: "list"))
                }
            }
            guard entry.exitKind != "direct" && entry.exitKind != "missing" else { continue }
            let tMatches = store.tunnels.filter {
                $0.name.caseInsensitiveCompare(entry.exit) == .orderedSame
            }
            let gMatches = store.groups.filter {
                $0.name.caseInsensitiveCompare(entry.exit) == .orderedSame
            }
            if tMatches.count + gMatches.count > 1 {
                for t in tMatches {
                    append(DiagnosticAmbiguousName(id: t.id, name: t.name, kind: "tunnel"))
                }
                for g in gMatches {
                    append(DiagnosticAmbiguousName(id: g.id, name: g.name, kind: "group"))
                }
            }
        }
        return result
    }
}
