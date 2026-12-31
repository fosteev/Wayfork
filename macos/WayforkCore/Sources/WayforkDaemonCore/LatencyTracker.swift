import Foundation
import WayforkCore

/// Probe endpoint in default mode (D6, docs/design/05-daemon.md, "Tunnel latency").
public enum ProbeEndpoint: Sendable, Equatable {
    case primary
    case fallback

    public var url: String {
        switch self {
        case .primary: LatencyProbe.url
        case .fallback: LatencyProbe.fallbackURL
        }
    }
}

/// Per-tunnel sticky fallback state machine for default-mode latency probes (D6).
/// Pure state with injectable `Date` so every transition is deterministically unit-tested.
public struct ProbeFallbackTracker: Sendable, Equatable {
    public enum Transition: Sendable, Equatable {
        /// Primary failed and fallback answered; sticky window started.
        case switchedToFallback(tunnel: String)
        /// Primary answered while sticky was active (or just expired); sticky cleared.
        case returnedToPrimary(tunnel: String)
    }

    public private(set) var preferFallbackUntil: [String: Date] = [:]
    public private(set) var lastEndpoint: [String: ProbeEndpoint] = [:]

    public init() {}

    /// URLs to try in order for `tunnel` at `now`.
    /// Custom mode (`customURL != nil`) tries only `[customURL]` with no fallback.
    public func attemptOrder(
        for tunnel: String, customURL: String? = nil, at now: Date
    ) -> [String] {
        if let customURL { return [customURL] }
        return endpointOrder(for: tunnel, at: now).map(\.url)
    }

    /// Endpoints to try in order for `tunnel` in default mode at `now`.
    public func endpointOrder(for tunnel: String, at now: Date) -> [ProbeEndpoint] {
        if let until = preferFallbackUntil[tunnel], until > now {
            return [.fallback, .primary]
        }
        return [.primary, .fallback]
    }

    /// Records a default-mode probe outcome; returns a one-time transition for `info` logging.
    @discardableResult
    public mutating func record(
        tunnel: String,
        succeededWith endpoint: ProbeEndpoint?,
        primaryFailed: Bool,
        at now: Date
    ) -> Transition? {
        guard let endpoint else {
            lastEndpoint.removeValue(forKey: tunnel)
            preferFallbackUntil.removeValue(forKey: tunnel)
            return nil
        }
        lastEndpoint[tunnel] = endpoint
        let hadSticky = preferFallbackUntil[tunnel] != nil
        switch endpoint {
        case .primary:
            preferFallbackUntil.removeValue(forKey: tunnel)
            return hadSticky ? .returnedToPrimary(tunnel: tunnel) : nil
        case .fallback:
            if primaryFailed {
                let wasSticky = (preferFallbackUntil[tunnel] ?? .distantPast) > now
                preferFallbackUntil[tunnel] = now.addingTimeInterval(
                    LatencyProbe.fallbackStickyInterval)
                return wasSticky ? nil : .switchedToFallback(tunnel: tunnel)
            }
            return nil
        }
    }

    public mutating func reset(tunnel: String) {
        preferFallbackUntil.removeValue(forKey: tunnel)
        lastEndpoint.removeValue(forKey: tunnel)
    }

    public mutating func retain(tunnels: Set<String>) {
        preferFallbackUntil = preferFallbackUntil.filter { tunnels.contains($0.key) }
        lastEndpoint = lastEndpoint.filter { tunnels.contains($0.key) }
    }

    public mutating func clear() {
        preferFallbackUntil = [:]
        lastEndpoint = [:]
    }
}

/// Per-tunnel probe history behind the daemon's `LatencyProber` (docs/design/05-daemon.md,
/// "Tunnel latency"): pure bookkeeping, so the rounds themselves stay a thin loop.
public struct LatencyTracker: Sendable, Equatable {
    public enum Transition: Sendable, Equatable {
        case becameUnreachable(tunnel: String, failures: Int)
        case recovered(tunnel: String, milliseconds: Int)
    }

    public private(set) var samples: [String: LatencySample] = [:]
    public private(set) var fallback = ProbeFallbackTracker()

    public init() {}

    /// Records one probe; returns the state change it caused, if any.
    @discardableResult
    public mutating func record(
        tunnel: String, milliseconds: Int?, at now: Date
    ) -> Transition? {
        var sample = samples[tunnel] ?? LatencySample()
        let wasUnreachable = sample.unreachable
        sample.history.append(milliseconds)
        if sample.history.count > LatencyProbe.historyLength {
            sample.history.removeFirst(sample.history.count - LatencyProbe.historyLength)
        }
        sample.milliseconds = milliseconds
        if let milliseconds {
            sample.failedInARow = 0
            sample.lastSuccess = now
        } else {
            sample.failedInARow += 1
        }
        sample.unreachable = sample.failedInARow >= LatencyProbe.failureThreshold
        samples[tunnel] = sample
        if sample.unreachable, !wasUnreachable {
            return .becameUnreachable(tunnel: tunnel, failures: sample.failedInARow)
        }
        if wasUnreachable, let milliseconds {
            return .recovered(tunnel: tunnel, milliseconds: milliseconds)
        }
        return nil
    }

    /// Records a default-mode fallback outcome alongside sample history.
    @discardableResult
    public mutating func recordFallback(
        tunnel: String,
        succeededWith endpoint: ProbeEndpoint?,
        primaryFailed: Bool,
        at now: Date
    ) -> ProbeFallbackTracker.Transition? {
        fallback.record(
            tunnel: tunnel, succeededWith: endpoint, primaryFailed: primaryFailed, at: now)
    }

    /// Retry / reconnect from the card: the streak and sticky fallback start over.
    public mutating func resetStreak(tunnel: String) {
        fallback.reset(tunnel: tunnel)
        guard var sample = samples[tunnel] else { return }
        sample.failedInARow = 0
        sample.unreachable = false
        samples[tunnel] = sample
    }

    /// Drops tunnels that left the plan.
    public mutating func retain(tunnels: Set<String>) {
        samples = samples.filter { tunnels.contains($0.key) }
        fallback.retain(tunnels: tunnels)
    }

    /// Turn Off or `probeURL` change: histories and sticky fallback start over.
    public mutating func clear() {
        samples = [:]
        fallback.clear()
    }
}

/// Periodic checks only. Explicit host tests are independent of these preferences.
public struct TunnelChecks: Sendable, Equatable {
    private let globalURL: String?
    private let overrides: [String: TunnelProbe]

    public init(globalURL: String? = nil, overrides: [String: TunnelProbe] = [:]) {
        self.globalURL = globalURL
        self.overrides = overrides
    }

    public func policy(for id: String) -> TunnelProbe? {
        overrides[id] ?? globalURL.map(TunnelProbe.custom)
    }

    public func targets(_ candidates: [String]) -> [String] {
        candidates.filter { policy(for: $0) != .disabled }
    }

    public func url(for id: String) -> String? {
        guard case .custom(let url) = policy(for: id) else { return nil }
        return url
    }
}
