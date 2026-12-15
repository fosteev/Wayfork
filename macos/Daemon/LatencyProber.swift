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
    /// *First live* groups by id with their members in the group's order (F16): the
    /// `selector` outbounds of the current plan. Set by the supervisor.
    typealias GroupSource = @Sendable () async -> [String: [String]]

    private enum Failure: Error {
        case httpStatus(Int)
        case notHTTP
    }

    private let hub: ClientHub
    private let session: URLSession
    private let onDemandSession: URLSession
    private var tracker = LatencyTracker()
    private var tunnels: TunnelSource = { [] }
    private var groups: GroupSource = { [:] }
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

    /// sing-box is up on `endpoint`: keep existing histories across restarts, probe only
    /// tunnels without a sample yet right away, then continue on the regular interval.
    func start(_ endpoint: ClashAPIEndpoint) {
        pause()
        generation += 1
        let generation = generation
        round = Task { [weak self] in
            guard let self else { return }
            await self.probeRound(endpoint, generation: generation, onlyMissing: true)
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
        let ids = await tunnels()
        tracker.retain(tunnels: Set(ids))
        let targets = onlyMissing ? ids.filter { tracker.samples[$0] == nil } : ids
        for id in targets {
            guard generation == self.generation, round != nil else { return }
            let milliseconds = await probe(tunnel: id, at: endpoint)
            guard generation == self.generation, round != nil else { return }
            switch tracker.record(tunnel: id, milliseconds: milliseconds, at: Date()) {
            case .becameUnreachable(let tunnel, let failures):
                hub.post(.warning, "probe: t-\(tunnel) unreachable after \(failures) failures")
            case .recovered(let tunnel, let milliseconds):
                hub.post(.info, "probe: t-\(tunnel) reachable again (\(milliseconds) ms)")
            case nil:
                break
            }
        }
        await selectFirstLive(endpoint, generation: generation)
    }

    /// After a round, points every *first live* group at the first member whose latest
    /// probe passed — only when sing-box's `now` differs (docs/design/05-daemon.md, "Group
    /// selection"). No member passing: the selector is left where it is.
    private func selectFirstLive(_ endpoint: ClashAPIEndpoint, generation: Int) async {
        let groups = await groups()
        for (id, members) in groups.sorted(by: { $0.key < $1.key }) {
            guard generation == self.generation, round != nil else { return }
            guard let wanted = GroupSelection.wantedMember(order: members, samples: tracker.samples)
            else { continue }
            let tag = TunnelGroup.outboundTagPrefix + id
            let wantedTag = Tunnel.outboundTagPrefix + wanted
            guard let current = await currentMember(of: tag, at: endpoint), current != wantedTag
            else { continue }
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
                hub.post(.info, "group: \(tag) now via \(wantedTag) (was \(current))")
            } catch {
                hub.post(
                    .warning, "group: \(tag) could not switch to \(wantedTag) (\(describe(error)))")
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

    /// One request through the tunnel; nil when sing-box reports a failure or a timeout.
    private func probe(tunnel id: String, at endpoint: ClashAPIEndpoint) async -> Int? {
        let url = endpoint.delayURL(
            outboundTag: Tunnel.outboundTagPrefix + id, probeURL: LatencyProbe.url,
            timeout: LatencyProbe.timeout)
        var request = URLRequest(url: url)
        request.setValue("Bearer \(endpoint.secret)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw Failure.notHTTP }
            guard http.statusCode == 200 else { throw Failure.httpStatus(http.statusCode) }
            return try ClashDelay.decode(data)
        } catch {
            hub.post(.debug, "probe: t-\(id) failed (\(describe(error)))")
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
