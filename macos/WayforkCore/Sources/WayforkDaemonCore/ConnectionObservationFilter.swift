import Foundation
import WayforkCore

/// Bounded snapshot of Clash `/connections` paired with its sample time and plan generation.
public struct ConnectionObservationSnapshot: Sendable, Hashable {
    public var connections: [ClashConnection]
    public var sampledAt: Date
    public var planHash: String?
    public var generation: Int

    public init(
        connections: [ClashConnection],
        sampledAt: Date,
        planHash: String?,
        generation: Int
    ) {
        self.connections = connections
        self.sampledAt = sampledAt
        self.planHash = planHash
        self.generation = generation
    }
}

/// Strictly filters a short-lived `/connections` snapshot for `doctor` so unrelated hosts,
/// pre-change flows, stale plan generations, expired snapshots (>60 s), and ambiguous
/// multi-exit matches are never returned.
public enum ConnectionObservationFilter {
    public static let maxSampleAgeSeconds: TimeInterval = 60

    public static func filter(
        snapshot: ConnectionObservationSnapshot?,
        request: ConnectionObserveRequest,
        now: Date = Date()
    ) -> ConnectionObserveReply {
        guard let snapshot else {
            return ConnectionObserveReply(observed: nil, ambiguous: false)
        }
        guard now.timeIntervalSince(snapshot.sampledAt) <= maxSampleAgeSeconds else {
            return ConnectionObserveReply(observed: nil, ambiguous: false)
        }
        if let expectedPlanHash = request.expectedPlanHash, snapshot.planHash != expectedPlanHash {
            return ConnectionObserveReply(observed: nil, ambiguous: false)
        }
        if let minGeneration = request.minGeneration, snapshot.generation < minGeneration {
            return ConnectionObserveReply(observed: nil, ambiguous: false)
        }

        let targetPrefix = RulePattern.ipPrefix(fromInput: request.target)
        let normalizedTargetHost = normalizeHost(request.target)
        let normalizedProcess = request.processPath.map(normalizeProcessPath)

        let matched = snapshot.connections.filter { conn in
            guard matchesTarget(conn, ipPrefix: targetPrefix, host: normalizedTargetHost) else {
                return false
            }
            if let proc = normalizedProcess, !matchesProcess(conn.processPath, expected: proc) {
                return false
            }
            if let net = request.network, conn.network.lowercased() != net.rawValue {
                return false
            }
            if let since = request.since {
                let effectiveTime = conn.start ?? snapshot.sampledAt
                if effectiveTime < since { return false }
            }
            return true
        }

        guard !matched.isEmpty else {
            return ConnectionObserveReply(observed: nil, ambiguous: false)
        }

        let distinctExits = Set(matched.map { "\($0.exitTag)|\($0.memberTunnelID ?? "")" })
        if distinctExits.count > 1 {
            return ConnectionObserveReply(observed: nil, ambiguous: true)
        }

        let chosen = matched.max { lhs, rhs in
            (lhs.start ?? snapshot.sampledAt) < (rhs.start ?? snapshot.sampledAt)
        }!
        let flowTime = chosen.start ?? snapshot.sampledAt
        let ageMs = max(0, Int((now.timeIntervalSince(flowTime) * 1000).rounded()))
        let groupID = chosen.groupID
        let memberID = chosen.memberTunnelID
        let tunnelID = groupID == nil ? chosen.tunnelID : nil

        return ConnectionObserveReply(
            observed: ObservedFlow(
                exitTag: chosen.exitTag,
                tunnelId: tunnelID,
                groupId: groupID,
                memberTunnelId: memberID,
                network: chosen.network.lowercased(),
                ageMs: ageMs,
                planHash: snapshot.planHash,
                changeId: request.changeId
            ),
            ambiguous: false
        )
    }

    private static func normalizeHost(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while s.hasSuffix(".") { s.removeLast() }
        return s
    }

    private static func normalizeProcessPath(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.count > 1, s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private static func matchesTarget(
        _ conn: ClashConnection, ipPrefix: IPv4Prefix?, host: String
    ) -> Bool {
        if let ipPrefix {
            guard let dest = IPv4Prefix(conn.destinationIP) else { return false }
            return ipPrefix.contains(dest)
        }
        guard !host.isEmpty else { return false }
        return normalizeHost(conn.host) == host
    }

    private static func matchesProcess(_ actual: String, expected: String) -> Bool {
        guard !actual.isEmpty else { return false }
        let normalizedActual = normalizeProcessPath(actual)
        return normalizedActual == expected || normalizedActual.hasPrefix(expected + "/")
    }
}
