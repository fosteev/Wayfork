import Foundation
import WayforkCore

/// Which member a group selector should point at (F16, docs/design/05-daemon.md,
/// "Group selection").
public enum GroupSelection {
    /// *First live*: the first member in the group's order whose latest probe passed.
    /// nil when no member's latest probe succeeded — the selector is then left alone.
    public static func wantedMember(order: [String], samples: [String: LatencySample])
        -> String?
    {
        order.first { samples[$0]?.milliseconds != nil }
    }

    /// *Fastest* (D7): the live member with the lowest latency (ties broken by `order`);
    /// keeps `current` when it is still in `order`, live, and within `tolerance` ms
    /// (inclusive) of the best. Without a common endpoint, use reachability alone.
    /// nil when no member has a latency.
    public static func wantedFastestMember(
        order: [String],
        latencies: [String: Int],
        current: String?,
        sameEndpoint: Bool = true,
        tolerance: Int = LatencyProbe.fastestTolerance
    ) -> String? {
        guard sameEndpoint else {
            if let current, latencies[current] != nil, order.contains(current) { return current }
            return order.first { latencies[$0] != nil }
        }
        var bestID: String?
        var bestMs = Int.max
        for id in order {
            guard let ms = latencies[id] else { continue }
            if bestID == nil || ms < bestMs {
                bestID = id
                bestMs = ms
            }
        }
        guard let best = bestID else { return nil }
        if let current, let currentMs = latencies[current], order.contains(current),
            currentMs - bestMs <= tolerance
        {
            return current
        }
        return best
    }
}
