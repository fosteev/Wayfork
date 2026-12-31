import Foundation
import WayforkCore
import WayforkDaemonCore

/// Measures every connected tunnel through sing-box's Clash API delay endpoint once per
/// `LatencyProbe.interval` (docs/design/05-daemon.md, "Tunnel latency"). The results ride
/// in the traffic snapshot; `TrafficSampler` starts and pauses the prober with itself.
actor LatencyProber {
    /// Ids of the tunnels worth probing right now: routed by the plan, and for OpenVPN
    /// tunnels in the `connected` state. Set by the supervisor, which knows both.
    typealias TunnelSource = @Sendable () async -> [String]

    /// One routed group supplied to the prober for *first live* or *fastest* selection (F16).
    struct ManagedGroup: Sendable, Equatable {
        var policy: GroupPolicy
        var members: [String]
    }

    /// All routed groups by id with their effective policy and members in group order (F16).
    typealias GroupSource = @Sendable () async -> [String: ManagedGroup]

    private enum Failure: Error {
        case httpStatus(Int)
        case notHTTP
    }

    private struct ProbeOutcome {
        var milliseconds: Int?
        var endpoint: ProbeEndpoint?
        var primaryFailed: Bool
    }

    private let hub: ClientHub
    private let session: URLSession
    private let onDemandSession: URLSession
    private var tracker = LatencyTracker()
    private var tunnels: TunnelSource = { [] }
    private var groups: GroupSource = { [:] }
    private var activeEndpoint: ClashAPIEndpoint?
    /// Normalized custom HTTPS probe URL; nil means default Cloudflare primary + Google fallback.
    private var checks = TunnelChecks()
    private var round: Task<Void, Never>?
    private var generation = 0
    private var onDemandInFlight = false

    init(hub: ClientHub) {
        self.hub = hub
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]  // loopback only, never via a proxy
        // sing-box enforces the probe timeout itself; the request budget is a little wider.
        configuration.timeoutIntervalForRequest = LatencyProbe.timeout + 2
        configuration.timeoutIntervalForResource = LatencyProbe.timeout + 2
        configuration.httpMaximumConnectionsPerHost = 1
        session = URLSession(configuration: configuration)

        let onDemandConfig = URLSessionConfiguration.ephemeral
        onDemandConfig.connectionProxyDictionary = [:]
        onDemandConfig.timeoutIntervalForRequest = LatencyProbe.onDemandTimeout + 2
        onDemandConfig.timeoutIntervalForResource = LatencyProbe.onDemandTimeout + 2
        onDemandConfig.httpMaximumConnectionsPerHost = 1
        onDemandSession = URLSession(configuration: onDemandConfig)
    }

    func setTunnelSource(_ source: @escaping TunnelSource) {
        tunnels = source
    }

    func setGroupSource(_ source: @escaping GroupSource) {
        groups = source
    }

    /// Updates the custom probe URL live (D5/D6). If the normalized value changed, resets
    /// sticky fallback states and failure streaks (along with old-endpoint histories) and
    /// immediately starts a fresh round when already running.
    func setProbeURL(_ url: String?, overrides: [String: TunnelProbe]) {
        let normalized: String?
        if let url, case .success(let valid) = ProbeURLValidation.validate(url) {
            normalized = valid
        } else {
            normalized = nil
        }
        let next = TunnelChecks(globalURL: normalized, overrides: overrides)
        guard next != checks else { return }
        tracker.retain(
            tunnels: Set(
                tracker.samples.keys.filter { checks.policy(for: $0) == next.policy(for: $0) }))
        checks = next
        if let endpoint = activeEndpoint {
            start(endpoint, onlyMissing: true)
        }
    }

    /// sing-box is up on `endpoint`: keep existing histories across restarts, probe only
    /// tunnels without a sample yet right away, then continue on the regular interval.
    func start(_ endpoint: ClashAPIEndpoint, onlyMissing: Bool = true) {
        pause()
        activeEndpoint = endpoint
        generation += 1
        let generation = generation
        round = Task { [weak self] in
            guard let self else { return }
            await self.probeRound(endpoint, generation: generation, onlyMissing: onlyMissing)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(LatencyProbe.interval))
                guard !Task.isCancelled else { return }
                await self.probeRound(endpoint, generation: generation)
            }
        }
    }

    /// sing-box went down: stop probing; histories survive restarts and clear on `reset`.
    func pause() {
        round?.cancel()
        round = nil
        activeEndpoint = nil
    }

    /// Turn Off: stop and forget everything.
    func reset() {
        pause()
        tracker.clear()
    }

    /// Latest samples, copied into every traffic snapshot.
    func current() -> [String: LatencySample] {
        tracker.samples
    }

    /// Retry / reconnect from the card: the next round decides afresh.
    func retry(tunnel: String) {
        tracker.resetStreak(tunnel: tunnel)
    }

    /// One on-demand HTTPS delay probe through `validated.exitTag` (F14 / L2). Rate-limited
    /// to one in flight; logs only at `debug` and never includes the host name.
    func probeHost(_ validated: ValidatedProbe, at endpoint: ClashAPIEndpoint) async -> ProbeResult
    {
        guard !onDemandInFlight else {
            return .failure(.busy, message: "another probe is already in flight")
        }
        onDemandInFlight = true
        defer { onDemandInFlight = false }

        let url = endpoint.delayURL(
            outboundTag: validated.exitTag,
            probeURL: validated.probeURL,
            timeout: LatencyProbe.onDemandTimeout
        )
        var request = URLRequest(url: url)
        request.setValue("Bearer \(endpoint.secret)", forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await onDemandSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                hub.post(.debug, "probe: on-demand via \(validated.exitTag) failed (not http)")
                return .failure(.failed, message: "not an http response")
            }
            guard http.statusCode == 200 else {
                let (kind, detail) = ProbeValidation.classifyFailure(
                    statusCode: http.statusCode, body: data)
                hub.post(
                    .debug,
                    "probe: on-demand via \(validated.exitTag) \(kind.rawValue) (http \(http.statusCode))"
                )
                return .failure(kind, message: detail)
            }
            let milliseconds = try ClashDelay.decode(data)
            let activeMember: String?
            if validated.isGroup {
                activeMember = await currentMember(
                    of: validated.exitTag, at: endpoint, using: onDemandSession
                )
                .flatMap(Tunnel.tunnelID(fromOutboundTag:))
            } else {
                activeMember = nil
            }
            hub.post(.debug, "probe: on-demand via \(validated.exitTag) ok (\(milliseconds) ms)")
            return .success(milliseconds: milliseconds, activeMember: activeMember)
        } catch {
            let timedOut = (error as? URLError)?.code == .timedOut
            let (kind, detail) = ProbeValidation.classifyFailure(
                statusCode: nil, body: nil, timedOut: timedOut, fallbackMessage: describe(error))
            hub.post(.debug, "probe: on-demand via \(validated.exitTag) \(kind.rawValue)")
            return .failure(kind, message: detail)
        }
    }

    private func probeRound(
        _ endpoint: ClashAPIEndpoint, generation: Int, onlyMissing: Bool = false
    ) async {
        let candidates = await tunnels()
        guard generation == self.generation, round != nil else { return }
        let ids = checks.targets(candidates)
        tracker.retain(tunnels: Set(ids))
        let targets = onlyMissing ? ids.filter { tracker.samples[$0] == nil } : ids
        var roundLatencies: [String: Int] = [:]
        for id in targets {
            guard generation == self.generation, round != nil else { return }
            let customURL = checks.url(for: id)
            let outcome = await probe(
                tunnel: id, customURL: customURL, at: endpoint, generation: generation)
            guard generation == self.generation, round != nil else { return }
            let now = Date()
            if customURL == nil {
                switch tracker.recordFallback(
                    tunnel: id,
                    succeededWith: outcome.endpoint,
                    primaryFailed: outcome.primaryFailed,
                    at: now)
                {
                case .switchedToFallback(let tunnel):
                    hub.post(.info, "probe: t-\(tunnel) primary failed, using fallback")
                case .returnedToPrimary(let tunnel):
                    hub.post(.info, "probe: t-\(tunnel) primary reachable again")
                case nil:
                    break
                }
            }
            if let milliseconds = outcome.milliseconds {
                roundLatencies[id] = milliseconds
            }
            switch tracker.record(tunnel: id, milliseconds: outcome.milliseconds, at: now) {
            case .becameUnreachable(let tunnel, let failures):
                hub.post(.warning, "probe: t-\(tunnel) unreachable after \(failures) failures")
            case .recovered(let tunnel, let milliseconds):
                hub.post(.info, "probe: t-\(tunnel) reachable again (\(milliseconds) ms)")
            case nil:
                break
            }
        }
        // For members skipped in an `onlyMissing` startup round, reuse their latest sample.
        if onlyMissing {
            let targetSet = Set(targets)
            for id in ids where !targetSet.contains(id) {
                if let ms = tracker.samples[id]?.milliseconds {
                    roundLatencies[id] = ms
                }
            }
        }
        await selectGroups(
            endpoint, roundLatencies: roundLatencies, generation: generation)
    }

    /// After a round, points every routed group at its wanted member (*first live* or
    /// *fastest* with mixed-endpoint alignment and 50 ms hysteresis) — only when sing-box's
    /// `now` differs (docs/design/05-daemon.md, "Group selection").
    private func selectGroups(
        _ endpoint: ClashAPIEndpoint,
        roundLatencies: [String: Int],
        generation: Int
    ) async {
        let groups = await groups()
        var alignedFallbackCache: [String: Int?] = [:]
        for (id, group) in groups.sorted(by: { $0.key < $1.key }) {
            guard generation == self.generation, round != nil else { return }
            let tag = TunnelGroup.outboundTagPrefix + id
            let wantedID: String
            let currentTag: String
            switch group.policy {
            case .firstLive:
                guard
                    let selected = GroupSelection.wantedMember(
                        order: group.members, samples: tracker.samples)
                else { continue }
                let wantedTag = Tunnel.outboundTagPrefix + selected
                guard let now = await currentMember(of: tag, at: endpoint), now != wantedTag
                else { continue }
                wantedID = selected
                currentTag = now
            case .fastest:
                var groupLatencies: [String: Int] = [:]
                for member in group.members {
                    if let ms = roundLatencies[member] {
                        groupLatencies[member] = ms
                    }
                }
                guard !groupLatencies.isEmpty else { continue }
                // Never align custom checks against a public fallback. With dissimilar
                // targets, GroupSelection uses reachability instead of comparing timings.
                let urls = Set(groupLatencies.keys.map { checks.url(for: $0) })
                var sameEndpoint = urls.count == 1
                if sameEndpoint && urls.contains(nil) {
                    let endpoints = tracker.fallback.lastEndpoint
                    sameEndpoint = groupLatencies.keys.allSatisfy { endpoints[$0] != nil }
                    if sameEndpoint,
                        groupLatencies.keys.contains(where: { endpoints[$0] == .fallback })
                    {
                        for member in group.members {
                            guard groupLatencies[member] != nil, endpoints[member] == .primary
                            else { continue }
                            let fallbackMs: Int?
                            if let cached = alignedFallbackCache[member] {
                                fallbackMs = cached
                            } else {
                                guard generation == self.generation, round != nil else { return }
                                let measured = await probeOnce(
                                    tunnel: member,
                                    url: ProbeEndpoint.fallback.url,
                                    at: endpoint,
                                    context: " alignment fallback")
                                guard generation == self.generation, round != nil else { return }
                                alignedFallbackCache[member] = measured
                                fallbackMs = measured
                            }
                            guard let fallbackMs else {
                                sameEndpoint = false
                                break
                            }
                            groupLatencies[member] = fallbackMs
                        }
                    }
                }
                guard let now = await currentMember(of: tag, at: endpoint) else { continue }
                guard generation == self.generation, round != nil else { return }
                let currentID = Tunnel.tunnelID(fromOutboundTag: now)
                guard
                    let selected = GroupSelection.wantedFastestMember(
                        order: group.members,
                        latencies: groupLatencies,
                        current: currentID,
                        sameEndpoint: sameEndpoint,
                        tolerance: LatencyProbe.fastestTolerance)
                else { continue }
                let wantedTag = Tunnel.outboundTagPrefix + selected
                guard now != wantedTag else { continue }
                wantedID = selected
                currentTag = now
            }
            guard generation == self.generation, round != nil else { return }
            let wantedTag = Tunnel.outboundTagPrefix + wantedID
            var request = URLRequest(url: endpoint.proxyURL(outboundTag: tag))
            request.httpMethod = "PUT"
            request.setValue("Bearer \(endpoint.secret)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = ClashProxy.selectBody(memberTag: wantedTag)
            do {
                let (_, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw Failure.notHTTP }
                guard (200..<300).contains(http.statusCode) else {
                    throw Failure.httpStatus(http.statusCode)
                }
                hub.post(.info, "group: \(tag) now via \(wantedTag) (was \(currentTag))")
            } catch {
                hub.post(
                    .warning,
                    "group: \(tag) could not switch to \(wantedTag) (\(describe(error)))")
            }
        }
    }

    /// `now` of a group outbound; nil when the Clash API did not answer.
    private func currentMember(
        of tag: String, at endpoint: ClashAPIEndpoint, using client: URLSession? = nil
    ) async -> String? {
        var request = URLRequest(url: endpoint.proxyURL(outboundTag: tag))
        request.setValue("Bearer \(endpoint.secret)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await (client ?? session).data(for: request)
            guard let http = response as? HTTPURLResponse else { throw Failure.notHTTP }
            guard http.statusCode == 200 else { throw Failure.httpStatus(http.statusCode) }
            return try ClashProxy.decode(data).now
        } catch {
            hub.post(.debug, "group: \(tag) state unavailable (\(describe(error)))")
            return nil
        }
    }

    /// Probes one tunnel through `customURL` (no fallback) or the default sticky fallback
    /// order (`[primary, fallback]` or `[fallback, primary]`).
    private func probe(
        tunnel id: String, customURL: String?, at endpoint: ClashAPIEndpoint, generation: Int
    ) async -> ProbeOutcome {
        if let customURL {
            let ms = await probeOnce(tunnel: id, url: customURL, at: endpoint)
            return ProbeOutcome(milliseconds: ms, endpoint: nil, primaryFailed: false)
        }
        let order = tracker.fallback.endpointOrder(for: id, at: Date())
        var primaryFailed = false
        for candidate in order {
            guard generation == self.generation, round != nil else {
                return ProbeOutcome(milliseconds: nil, endpoint: nil, primaryFailed: false)
            }
            if let ms = await probeOnce(tunnel: id, url: candidate.url, at: endpoint) {
                return ProbeOutcome(
                    milliseconds: ms, endpoint: candidate, primaryFailed: primaryFailed)
            }
            if candidate == .primary {
                primaryFailed = true
            }
        }
        return ProbeOutcome(milliseconds: nil, endpoint: nil, primaryFailed: primaryFailed)
    }

    /// One request through the tunnel to `probeURL`; nil when sing-box reports a failure or
    /// a timeout. Does not mutate `tracker`.
    private func probeOnce(
        tunnel id: String,
        url probeURL: String,
        at endpoint: ClashAPIEndpoint,
        context: String = ""
    ) async -> Int? {
        let url = endpoint.delayURL(
            outboundTag: Tunnel.outboundTagPrefix + id, probeURL: probeURL,
            timeout: LatencyProbe.timeout)
        var request = URLRequest(url: url)
        request.setValue("Bearer \(endpoint.secret)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw Failure.notHTTP }
            guard http.statusCode == 200 else { throw Failure.httpStatus(http.statusCode) }
            return try ClashDelay.decode(data)
        } catch {
            hub.post(.debug, "probe: t-\(id)\(context) failed (\(describe(error)))")
            return nil
        }
    }

    private func describe(_ error: any Error) -> String {
        switch error {
        case Failure.httpStatus(let code): "http \(code)"
        case Failure.notHTTP: "not an http response"
        case let urlError as URLError: "\(urlError.code.rawValue) \(urlError.localizedDescription)"
        case is DecodingError: "undecodable response"
        default: "\(error)"
        }
    }
}
