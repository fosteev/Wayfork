import 'package:wayfork/core/model/rule.dart';
import 'package:wayfork/core/model/store.dart';
import 'package:wayfork/core/rules/rule_pattern.dart';
import 'package:wayfork/core/rules/rule_validator.dart';
import 'package:wayfork/core/support/ipv4_prefix.dart';

enum RuleTraceQueryKind { domain, ip }

/// Outcome of tracing a concrete domain or IPv4/CIDR against a [Store]'s active
/// rules. Evaluation uses [RuleValidator.resolvedRules] so precedence matches
/// sing-box exactly.
final class RuleTraceResult {
  const RuleTraceResult({
    required this.query,
    required this.kind,
    required this.winner,
    required this.laterMatches,
    required this.target,
    required this.hasRelevantAppRules,
    required this.hasTransportNarrowing,
  });

  /// Normalized hostname or canonical IPv4 address / CIDR.
  final String query;
  final RuleTraceQueryKind kind;

  /// First matching active rule in runtime order; null when falling through to
  /// Everything else.
  final ResolvedRule? winner;

  /// Later matching active rules in runtime order (shadowed for this query, or
  /// reached by the other transport when [winner] is narrowed to TCP or UDP).
  final List<ResolvedRule> laterMatches;

  /// Effective exit: [winner]'s target or the resolved Everything else exit.
  final RuleTarget target;

  /// True when an active app rule precedes the first broad match (or fallback),
  /// so connections from that app may route differently from this static trace.
  final bool hasRelevantAppRules;

  /// True when the winning rule is narrowed to TCP or UDP, so the other
  /// transport continues to later rules or Everything else.
  final bool hasTransportNarrowing;

  bool get isFallback => winner == null;
}

abstract final class RuleTrace {
  /// Evaluates [rawQuery] if it looks like a concrete domain (with at least one
  /// dot) or an IPv4 address / CIDR; returns null for plain search terms or
  /// wildcard patterns.
  static RuleTraceResult? evaluate(
    String rawQuery,
    Store store, {
    Set<String>? routedExitIDs,
  }) {
    final trimmed = rawQuery.trim();
    if (trimmed.isEmpty) return null;

    final RuleTraceQueryKind kind;
    final String normalizedQuery;
    final IPv4Prefix? queryPrefix;
    final parsedPrefix = RulePattern.ipPrefix(fromInput: trimmed);
    if (parsedPrefix != null) {
      kind = RuleTraceQueryKind.ip;
      normalizedQuery = parsedPrefix.canonical;
      queryPrefix = parsedPrefix;
    } else {
      try {
        final host = RulePattern.normalize(trimmed, match: RuleMatch.exact);
        if (!host.contains('.')) return null;
        kind = RuleTraceQueryKind.domain;
        normalizedQuery = host;
        queryPrefix = null;
      } on RulePatternException {
        return null;
      }
    }

    final resolved = RuleValidator.resolvedRules(
      store,
      routedExitIDs: routedExitIDs,
    );
    final candidates = RuleValidator.resolvedCandidates(
      store,
      routedExitIDs: routedExitIDs,
    );

    bool matches(ResolvedRule row) {
      switch (kind) {
        case RuleTraceQueryKind.domain:
          return RulePattern.matches(
            host: normalizedQuery,
            pattern: row.rule.pattern,
            match: row.rule.match,
          );
        case RuleTraceQueryKind.ip:
          final prefix = queryPrefix;
          if (!row.rule.isIP || prefix == null) return false;
          final rulePrefix = IPv4Prefix.parse(row.rule.pattern);
          if (rulePrefix == null) return false;
          return rulePrefix
              .subtractingAll(RulePattern.reservedRanges)
              .any((allowed) => allowed.contains(prefix));
      }
    }

    ResolvedRule? winner;
    for (final row in resolved) {
      if (matches(row)) {
        winner = row;
        break;
      }
    }

    final laterMatches = <ResolvedRule>[];
    if (winner != null) {
      final seenLater = <String>{winner.rule.id};
      var foundWinner = false;
      for (final row in candidates) {
        if (row.rule.id == winner.rule.id) {
          foundWinner = true;
          continue;
        }
        if (!foundWinner || !matches(row)) continue;
        if (seenLater.add(row.rule.id)) {
          laterMatches.add(row);
        }
      }
    }

    final firstBroadIndex = resolved.indexWhere(
      (row) => matches(row) && row.rule.network == null,
    );
    final appScanPrefix = firstBroadIndex < 0
        ? resolved
        : resolved.sublist(0, firstBroadIndex);
    final hasRelevantAppRules = appScanPrefix.any((row) => row.rule.isApp);
    final hasTransportNarrowing = winner?.rule.network != null;

    final RuleTarget target;
    if (winner != null) {
      target = winner.target;
    } else {
      final available = routedExitIDs ?? RuleValidator.availableExitIDs(store);
      final id = store.defaultTunnelID;
      if (id != null && available.contains(id)) {
        target = store.tunnel(id) != null
            ? RuleTargetTunnel(id)
            : RuleTargetGroup(id);
      } else {
        target = const RuleTargetDirect();
      }
    }

    return RuleTraceResult(
      query: normalizedQuery,
      kind: kind,
      winner: winner,
      laterMatches: List.unmodifiable(laterMatches),
      target: target,
      hasRelevantAppRules: hasRelevantAppRules,
      hasTransportNarrowing: hasTransportNarrowing,
    );
  }
}
