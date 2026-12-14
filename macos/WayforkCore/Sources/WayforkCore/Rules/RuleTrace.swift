import Foundation

/// Outcome of tracing a concrete domain or IPv4/CIDR against a `Store`'s active rules.
/// Evaluation uses `RuleValidator.resolvedRules` so precedence matches sing-box exactly.
public struct RuleTraceResult: Sendable, Hashable {
    public enum QueryKind: Sendable, Hashable {
        case domain
        case ip
    }

    /// Normalized hostname or canonical IPv4 address / CIDR.
    public var query: String
    public var kind: QueryKind
    /// First matching active rule in runtime order; nil when falling through to Everything else.
    public var winner: ResolvedRule?
    /// Later matching active rules in runtime order (shadowed for this query, or reached by the
    /// other transport when `winner` is narrowed to TCP or UDP).
    public var laterMatches: [ResolvedRule]
    /// Effective exit: `winner?.target` or the resolved `Everything else` exit.
    public var target: RuleTarget
    /// True when an active app rule precedes the first broad match (or fallback), so connections
    /// from that app may route differently from this static host/IP trace.
    public var hasRelevantAppRules: Bool
    /// True when the winning rule is narrowed to TCP or UDP, so the other transport continues to
    /// later rules or Everything else.
    public var hasTransportNarrowing: Bool

    public var isFallback: Bool { winner == nil }

    public init(
        query: String,
        kind: QueryKind,
        winner: ResolvedRule?,
        laterMatches: [ResolvedRule],
        target: RuleTarget,
        hasRelevantAppRules: Bool,
        hasTransportNarrowing: Bool
    ) {
        self.query = query
        self.kind = kind
        self.winner = winner
        self.laterMatches = laterMatches
        self.target = target
        self.hasRelevantAppRules = hasRelevantAppRules
        self.hasTransportNarrowing = hasTransportNarrowing
    }
}

public enum RuleTrace {
    /// Evaluates `rawQuery` if it looks like a concrete domain (with at least one dot) or an
    /// IPv4 address / CIDR; returns nil for plain search terms or wildcard patterns.
    public static func evaluate(
        _ rawQuery: String,
        in store: Store,
        routedExitIDs: Set<UUID>? = nil
    ) -> RuleTraceResult? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let kind: RuleTraceResult.QueryKind
        let normalizedQuery: String
        let queryPrefix: IPv4Prefix?
        if let prefix = RulePattern.ipPrefix(fromInput: trimmed) {
            kind = .ip
            normalizedQuery = prefix.canonical
            queryPrefix = prefix
        } else if let host = try? RulePattern.normalize(trimmed, match: .exact), host.contains(".")
        {
            kind = .domain
            normalizedQuery = host
            queryPrefix = nil
        } else {
            return nil
        }

        let resolved = RuleValidator.resolvedRules(store, routedExitIDs: routedExitIDs)
        let candidates = RuleValidator.resolvedCandidates(store, routedExitIDs: routedExitIDs)

        func matches(_ row: ResolvedRule) -> Bool {
            switch kind {
            case .domain:
                return RulePattern.matches(
                    host: normalizedQuery, pattern: row.rule.pattern, match: row.rule.match)
            case .ip:
                guard row.rule.isIP, let queryPrefix,
                    let rulePrefix = IPv4Prefix(row.rule.pattern)
                else { return false }
                return rulePrefix.subtracting(all: RulePattern.reservedRanges).contains {
                    $0.contains(queryPrefix)
                }
            }
        }

        let winnerIndex = resolved.firstIndex(where: matches)
        let winner = winnerIndex.map { resolved[$0] }

        let laterMatches: [ResolvedRule]
        if let winner {
            var seenLater: Set<UUID> = [winner.rule.id]
            var foundWinner = false
            var later: [ResolvedRule] = []
            for row in candidates {
                if row.rule.id == winner.rule.id {
                    foundWinner = true
                    continue
                }
                guard foundWinner, matches(row), seenLater.insert(row.rule.id).inserted else {
                    continue
                }
                later.append(row)
            }
            laterMatches = later
        } else {
            laterMatches = []
        }

        // Any active app rule appearing before the first broad (non-transport-narrowed) match
        // can intercept connections from that app before host/IP routing decides.
        let firstBroadIndex = resolved.firstIndex { matches($0) && $0.rule.network == nil }
        let appScanPrefix = firstBroadIndex.map { resolved.prefix($0) } ?? resolved[...]
        let hasRelevantAppRules = appScanPrefix.contains { $0.rule.isApp }
        let hasTransportNarrowing = winner?.rule.network != nil

        let target: RuleTarget
        if let winner {
            target = winner.target
        } else {
            let available = routedExitIDs ?? RuleValidator.availableExitIDs(store)
            if let id = store.defaultTunnelID, available.contains(id) {
                target = store.tunnel(id: id) != nil ? .tunnel(id) : .group(id)
            } else {
                target = .direct
            }
        }

        return RuleTraceResult(
            query: normalizedQuery,
            kind: kind,
            winner: winner,
            laterMatches: laterMatches,
            target: target,
            hasRelevantAppRules: hasRelevantAppRules,
            hasTransportNarrowing: hasTransportNarrowing
        )
    }
}
