import Foundation

/// Why a matching or precedence-relevant rule was skipped during diagnostic evaluation.
public enum DiagnosticSkipReason: String, Codable, Sendable, Hashable {
    case pausedList
    case disabledRule
    case tunnelDisabled
    case tunnelMissing
    case missingSecret
    case groupNoRoutedMembers
    case duplicate
    case shadowed
    case ipRuleIgnoredForHost
    case appRuleIgnoredWithoutProcess
    case networkMismatch
}

/// Normalized query facets for `RuleTrace.diagnose` and `ControlDoctor`.
public struct DiagnosticQuery: Sendable, Hashable {
    public enum TargetKind: String, Codable, Sendable, Hashable {
        case domain
        case ip
        case app
    }

    public var rawTarget: String
    public var normalizedTarget: String
    public var kind: TargetKind
    public var ipPrefix: IPv4Prefix?
    public var process: String?
    public var network: RuleNetwork?

    public init(
        rawTarget: String,
        normalizedTarget: String,
        kind: TargetKind,
        ipPrefix: IPv4Prefix? = nil,
        process: String? = nil,
        network: RuleNetwork? = nil
    ) {
        self.rawTarget = rawTarget
        self.normalizedTarget = normalizedTarget
        self.kind = kind
        self.ipPrefix = ipPrefix
        self.process = process
        self.network = network
    }
}

/// A rule inspected during diagnostic trace (either winning or skipped).
public struct DiagnosticRuleEntry: Codable, Sendable, Hashable {
    public var ruleId: UUID
    public var listId: UUID
    public var list: String
    public var pattern: String
    public var match: RuleMatch
    public var network: RuleNetwork?
    public var ruleEnabled: Bool
    public var listEnabled: Bool
    public var isDirectTier: Bool
    public var exit: String
    public var exitKind: String
    public var tunnelId: UUID?
    public var groupId: UUID?
    public var tunnelEnabled: Bool?
    public var skipReason: DiagnosticSkipReason?
}

/// Matching candidates when a display name for an exit or list is duplicated in the store.
public struct DiagnosticAmbiguousName: Codable, Sendable, Hashable {
    public var id: UUID
    public var name: String
    public var kind: String
}

/// Per-transport outcome when `--network` is omitted and TCP vs UDP diverge.
public struct DiagnosticTransportOutcome: Codable, Sendable, Hashable {
    public var winnerRuleId: UUID?
    public var configuredRuleId: UUID?
    public var configuredSkipReason: DiagnosticSkipReason?
    public var exit: String
    public var reason: String
}

/// Full diagnostic trace produced by `RuleTrace.diagnose`.
public struct DiagnosticTraceResult: Sendable, Hashable {
    public var query: DiagnosticQuery
    public var winner: DiagnosticRuleEntry?
    public var configured: DiagnosticRuleEntry?
    public var skipped: [DiagnosticRuleEntry]
    public var effectiveTarget: RuleTarget?
    public var effectiveExit: String
    public var effectiveReason: String
    public var builtInLocal: Bool
    public var excludedFromTUN: Bool
    public var isNotRouted: Bool
    public var hasRelevantAppRules: Bool
    public var hasActiveIPRules: Bool
    public var hasTransportNarrowing: Bool
    public var policyUncertain: Bool
    public var neverBlockExempted: Bool
    public var dnsUncertain: Bool
    public var caveats: [String]
    public var missingDiscriminators: [String]
    public var ambiguousNames: [DiagnosticAmbiguousName]
    public var tcpOutcome: DiagnosticTransportOutcome?
    public var udpOutcome: DiagnosticTransportOutcome?
}
