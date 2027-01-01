import Darwin
import Foundation
import WayforkCore
import WayforkDaemonCore

/// Ordered notifications from the engine and the sessions; the supervisor folds them
/// into `RuntimeStatus`.
enum SupervisorEvent: Sendable {
    case engine(EngineState)
    case tunnel(id: String, state: TunnelState)
    case otp(String, String?)
    case discoveredDNS(id: String, servers: [String])
    case resolverOverride(ResolverOverrideState)
}

/// Single owner of every child process. XPC handlers hop onto it; `apply`/`stop`/
/// `reconnect` run one at a time, status queries do not wait for them
/// (docs/design/05-daemon.md, "Supervisor"; docs/design/00-architecture.md, "Reconcile").
actor Supervisor {
    let env: DaemonEnvironment
    let hub: ClientHub
    private let engine: SingBoxEngine
    private let sampler: TrafficSampler
    private let prober: LatencyProber
    private let resolver: ResolverOverride
    private let events: AsyncStream<SupervisorEvent>
    private let eventSink: AsyncStream<SupervisorEvent>.Continuation
    private var sessions: [String: OpenVPNSession] = [:]
    /// XHTTP tunnels: one xray process each (docs/roadmap/xhttp-xray.md, D8).
    private var xraySessions: [String: XraySession] = [:]
    private var status = RuntimeStatus.stopped
    private var plan: RuntimePlan?
    private var eventPump: Task<Void, Never>?
    private var queue: Task<Void, Never>?
    private var applyGeneration = 0
    private var binaryVersions: (singBox: String, openVPN: String, xray: String)?
    /// CDHash of the executable this process was started from, taken once at startup: after
    /// the app bundle is replaced the file at `env.executablePath` is already the *new*
    /// daemon, and hashing it on request made a stale process look up to date.
    private let buildID: String?

    init(env: DaemonEnvironment, hub: ClientHub) {
        self.env = env
        self.hub = hub
        buildID = CodeSignature.uniqueIdentifier(ofExecutableAt: env.executablePath)
        (events, eventSink) = AsyncStream.makeStream(
            of: SupervisorEvent.self, bufferingPolicy: .unbounded)
        prober = LatencyProber(hub: hub)
        sampler = TrafficSampler(hub: hub, prober: prober)
        engine = SingBoxEngine(env: env, hub: hub, events: eventSink, sampler: sampler)
        resolver = ResolverOverride(env: env, hub: hub, events: eventSink)
    }

    // MARK: - Startup

    /// Kills leftovers from a previous daemon, wipes `run/`, removes stale routes.
    func bootstrap() async {
        startEventPump()
        await prober.setTunnelSource { [weak self] in await self?.probeTargets() ?? [] }
        await prober.setGroupSource { [weak self] in await self?.managedGroups() ?? [:] }
        await resolver.restoreLeftover()
        await killLeftovers()
        wipeRunDirectory()
        await removeStaleRoutes()
        status = .stopped
        await hub.setStatus(status)
        hub.post(.info, "daemon \(env.version) ready (bundle \(env.bundlePath))")
        if env.teamID == nil {
            hub.post(.error, "WayforkTeamID is not set: this build rejects every client")
        }
    }

    private func killLeftovers() async {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: env.runDirectory)) ?? []
        for name in names where RunLayout.isPIDFile(name) {
            guard let text = try? String(contentsOfFile: env.runPath(name), encoding: .utf8),
                let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1
            else { continue }
            var buffer = [CChar](repeating: 0, count: 4096)
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard length > 0 else { continue }
            let path = String(
                decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard path.hasPrefix(env.binDirectory + "/") else { continue }
            hub.post(.warning, "killing leftover \(name) pid \(pid) (\(path))")
            kill(pid, SIGTERM)
            for _ in 0..<30 where kill(pid, 0) == 0 {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if kill(pid, 0) == 0 {
                kill(pid, SIGKILL)
            }
        }
    }

    private func wipeRunDirectory() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: env.runDirectory)) ?? []
        for name in names where RunLayout.isTransient(name) {
            unlink(env.runPath(name))
        }
    }

    private func removeStaleRoutes() async {
        for unit in InterfaceName.openVPNUnits {
            let interface = "utun\(unit)"
            guard if_nametoindex(interface) != 0 else { continue }
            _ = await RouteHelper.deleteScopedDefault(interface: interface)
        }
    }

    private func startEventPump() {
        guard eventPump == nil else { return }
        let events = events
        eventPump = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                await self.handle(event)
            }
        }
    }

    private func handle(_ event: SupervisorEvent) async {
        switch event {
        case .engine(let state):
            status.engine = state
            await resolver.setEngineRunning(state.isRunning)
        case .tunnel(let id, let state):
            guard sessions[id] != nil || xraySessions[id] != nil else { return }
            status.tunnels[id] = state
        case .otp(let id, let token):
            guard sessions[id] != nil else { return }
            if status.otpChallenges == nil { status.otpChallenges = [:] }
            status.otpChallenges?[id] = token
        case .discoveredDNS(let id, let servers):
            guard sessions[id] != nil else { return }
            status.discoveredDNS[id] = servers
        case .resolverOverride(let state):
            status.resolverOverride = state
        }
        await hub.setStatus(status)
    }

    // MARK: - XPC entry points

    func info() async -> DaemonInfo {
        if binaryVersions == nil {
            binaryVersions = (
                await binaryVersion(env.singBoxPath, name: "sing-box", arguments: ["version"]),
                await binaryVersion(env.openVPNPath, name: "openvpn", arguments: ["--version"]),
                await binaryVersion(env.xrayPath, name: "xray", arguments: ["version"])
            )
        }
        return DaemonInfo(
            version: env.version, bundlePath: env.bundlePath,
            buildID: buildID,
            singBoxVersion: binaryVersions?.singBox ?? "",
            openVPNVersion: binaryVersions?.openVPN ?? "",
            xrayVersion: binaryVersions?.xray ?? "")
    }

    func currentStatus() -> RuntimeStatus {
        status
    }

    func apply(_ plan: RuntimePlan) async -> ApplyResult {
        do {
            try PlanValidator.validate(
                plan, blockListPath: RuntimePlanBuilder.blockListPath(bundlePath: env.bundlePath))
        } catch {
            return .failure(error)
        }
        applyGeneration += 1
        let generation = applyGeneration
        // A start that is still verifying must not hold this apply for its whole window.
        await engine.abortStartup()
        return await serialized {
            // A newer plan is already queued: latest wins, this one is a no-op.
            let latest = await self.applyGeneration
            guard generation == latest else { return .success }
            return await self.performApply(plan)
        }
    }

    func stop() async -> ApplyResult {
        applyGeneration += 1
        await engine.abortStartup()
        return await serialized {
            await self.performStop()
            return .success
        }
    }

    func submitOTP(_ id: String, _ token: String, _ code: String) async -> ApplyResult {
        guard let session = sessions[id], await session.answer(token, code) else {
            return .failure(.internalError(message: "OTP expired or invalid"))
        }
        return .success
    }
    func reconnect(tunnelID: String) async -> ApplyResult {
        await prober.retry(tunnel: tunnelID)
        return await serialized {
            if let session = await self.xraySessions[tunnelID] {
                await session.reconnect()
                return .success
            }
            guard let session = await self.sessions[tunnelID] else {
                // A proxy or WireGuard tunnel has no process: Retry only clears the probe streak.
                return await self.plan?.routedTunnelIDs.contains(tunnelID) == true
                    ? .success : .failure(.tunnelNotFound(id: tunnelID))
            }
            await session.reconnect()
            return .success
        }
    }

    /// On-demand HTTPS delay probe for a single host through `request.exitTag` (F14 / L2).
    func probe(_ request: ProbeRequest) async -> ProbeResult {
        guard let endpoint = await engine.activeEndpoint, let plan else {
            return .failure(.notRunning, message: "Wayfork is not running")
        }
        let connectedTunnels = Set(probeTargets())
        let routedGroups = Set(plan.singBox.groupOutbounds.keys)
        switch ProbeValidation.validate(
            request, routedTunnels: connectedTunnels, routedGroups: routedGroups
        ) {
        case .success(let validated):
            return await prober.probeHost(validated, at: endpoint)
        case .failure(.invalidExit):
            if let id = Tunnel.tunnelID(fromOutboundTag: request.exitTag),
                plan.routedTunnelIDs.contains(id)
            {
                return .failure(.invalidExit, message: "tunnel is not connected")
            }
            return .failure(.invalidExit, message: "exit is not active")
        case .failure(let error):
            return .failure(error)
        }
    }

    func observeConnections(_ request: ConnectionObserveRequest) async -> ConnectionObserveReply {
        guard status.engine.isRunning, await engine.activeEndpoint != nil else {
            return ConnectionObserveReply(observed: nil, ambiguous: false)
        }
        return await sampler.observeConnections(request)
    }

    /// Tunnels the prober measures: routed by the plan, and connected when OpenVPN (F14).
    /// XHTTP tunnels are probed whatever their xray state: the app shows their reachability
    /// only through the probe, so a crash-looping xray must turn into "Not reachable".
    private func probeTargets() -> [String] {
        guard let plan else { return [] }
        let openVPNIDs = Set(plan.openVPN.map(\.id))
        return plan.routedTunnelIDs.filter { id in
            guard openVPNIDs.contains(id) else { return true }
            if case .connected = status.tunnels[id] { return true }
            return false
        }
    }

    /// Routed groups of the plan with their effective policies and ordered members,
    /// for the prober's switch (F16).
    private func managedGroups() -> [String: LatencyProber.ManagedGroup] {
        guard let plan else { return [:] }
        let policies = plan.effectiveGroupPolicies
        var result: [String: LatencyProber.ManagedGroup] = [:]
        for (id, outbound) in plan.singBox.groupOutbounds {
            guard let policy = policies[id] else { continue }
            result[id] = LatencyProber.ManagedGroup(policy: policy, members: outbound.members)
        }
        return result
    }

    func diagnostics() async -> DaemonDiagnostics {
        var tails = await hub.tails(200)
        let daemonTail = tails.removeValue(forKey: "daemon") ?? []
        var listing: [String] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: env.runDirectory)) ?? []
        for name in names.sorted() {
            let attributes = try? FileManager.default.attributesOfItem(atPath: env.runPath(name))
            let size = (attributes?[.size] as? Int) ?? 0
            let mode = (attributes?[.posixPermissions] as? Int) ?? 0
            listing.append(String(format: "%@ %o %d", name, mode, size))
        }
        var routes = "$ route -n get default\n" + (await RouteHelper.defaultRouteDescription())
        routes += "\n\n$ route -n get -inet 1.1.1.1\n"
        routes += (await RouteHelper.routeDescription(forAddress: "1.1.1.1"))
        if let table = try? await CommandRunner.run("/usr/sbin/netstat", ["-rn", "-f", "inet"]) {
            routes +=
                "\n\n$ netstat -rn -f inet\n" + table.lines.prefix(200).joined(separator: "\n")
        }
        return DaemonDiagnostics(
            daemonLogTail: daemonTail, childLogTails: tails, runDirectoryListing: listing,
            routes: routes)
    }

    // MARK: - Reconcile

    private func performApply(_ plan: RuntimePlan) async -> ApplyResult {
        for (path, name) in [
            (env.singBoxPath, "sing-box"), (env.openVPNPath, "openvpn"), (env.xrayPath, "xray"),
        ] {
            do {
                try BinaryValidator.validate(path: path, name: name, teamID: env.teamID)
            } catch {
                hub.post(.error, "refusing to run untrusted binary \(path)")
                return .failure(error)
            }
        }
        let current = ReconcileState(
            singBoxRunning: await engine.isRunning,
            singBoxConfigHash: await engine.configHash,
            ruleSets: await engine.ruleSets,
            openVPN: await sessionKeys(),
            xray: xraySessions.mapValues(\.diffKey))
        let actions = ReconcilePlanner.plan(from: current, to: plan)
        hub.post(
            .info,
            "apply: sing-box \(actions.singBox), stop \(actions.stopOpenVPN.count + actions.stopXray.count), start \(actions.startOpenVPN.count + actions.startXray.count) tunnel(s)"
        )
        // F15: the recent-hosts list follows `route.final`, which a default-tunnel change
        // moves (the config restarts sing-box, so the list starts over anyway).
        await sampler.setDefaultExit(
            TrafficAccumulator.Exit(chains: [plan.singBox.routeFinal ?? "direct"]))
        await sampler.setRoutedGroups(plan.routedGroupIDs)

        await stopSessions(actions.stopOpenVPN)
        await stopXraySessions(actions.stopXray)
        await engine.deleteRuleSets(actions.staleRuleSets)

        var failure: DaemonError?
        do throws(DaemonError) {
            switch actions.singBox {
            case .none:
                break
            case .rewriteRuleSets(let files):
                try await engine.writeRuleSets(
                    plan.singBox.ruleSets.filter { files.contains($0.key) })
                hub.post(.info, "rule-sets updated in place (\(files.count) file(s))")
                await engine.cutConnections(
                    matching: RuleSetSelectors.change(
                        from: current.ruleSets, to: plan.singBox.ruleSets, files: files))
            case .start, .restart:
                try await engine.writeRuleSets(plan.singBox.ruleSets)
                try await engine.check(config: plan.singBox.config, hash: plan.singBox.configHash)
                if actions.singBox == .restart {
                    await engine.stop()
                }
                await sampler.setBlockCounting(plan.singBox.hasBlockList, level: plan.logLevel)
                // Publish the plan and probeURL before `engine.start()` so the prober's initial
                // round sees the new routed tunnels, groups, and probe endpoint immediately.
                self.plan = plan
                await prober.setProbeURL(plan.probeURL)
                status.proxyPortInUse = []
                do throws(DaemonError) {
                    try await engine.start()
                } catch {
                    // F17: a local proxy port another program holds — start once more
                    // without that inbound; the tunnel still routes its sites.
                    guard let stripped = await startWithoutTakenPort(plan, error: error) else {
                        throw error
                    }
                    status.proxyPortInUse = [stripped]
                }
            }
        } catch {
            failure = error
            hub.post(.error, "sing-box: \(error)")
        }
        await resolver.setDesired(plan.overrideSystemDNS)

        for runtime in plan.openVPN where actions.startOpenVPN.contains(runtime.id) {
            let session = OpenVPNSession(
                runtime: runtime, logLevel: plan.logLevel, autoReconnect: plan.autoReconnect,
                env: env, hub: hub, events: eventSink)
            sessions[runtime.id] = session
            status.tunnels[runtime.id] = .connecting(attempt: 1)
            do {
                try await session.start()
            } catch {
                status.tunnels[runtime.id] = .failed(reason: "ovpn.startFailed", permanent: true)
                hub.post(.error, "openvpn \(runtime.id): \(error)")
            }
        }
        for runtime in plan.xray where actions.startXray.contains(runtime.id) {
            let session = XraySession(
                runtime: runtime, autoReconnect: plan.autoReconnect, env: env, hub: hub,
                events: eventSink)
            xraySessions[runtime.id] = session
            status.tunnels[runtime.id] = .connecting(attempt: 1)
            do {
                try await session.start()
            } catch {
                status.tunnels[runtime.id] = .failed(
                    reason: XraySessionReducer.startFailedReason, permanent: true)
                hub.post(
                    .error, "xray \(runtime.id): \(error)",
                    source: XraySessionReducer.source(for: runtime.id))
            }
        }
        for session in sessions.values {
            await session.setAutoReconnect(plan.autoReconnect)
        }
        for session in xraySessions.values {
            await session.setAutoReconnect(plan.autoReconnect)
        }

        self.plan = plan
        // Live update when sing-box did not restart (idempotent if already set above).
        await prober.setProbeURL(plan.probeURL)
        status.planHash = plan.planHash
        await sampler.setPlan(planHash: plan.planHash, generation: applyGeneration)
        await hub.setStatus(status)
        if let failure {
            return .failure(failure)
        }
        return .success
    }

    /// When `error` is a start failure caused by a `proxy-*` inbound whose port is taken,
    /// installs the config without it and starts again (once). Returns the tunnel or group
    /// id that lost its port, nil when the failure was something else or the retry failed.
    private func startWithoutTakenPort(_ plan: RuntimePlan, error: DaemonError) async -> String? {
        guard case .startFailed(let tail) = error,
            let tag = tail.lazy.compactMap(SingBoxLog.inboundBindFailure).first,
            let inbound = plan.singBox.localProxyInbounds.first(where: { $0.tag == tag }),
            let exitID = inbound.exitID,
            let config = LocalProxyStripper.strip(inboundTag: tag, from: plan.singBox.config)
        else { return nil }
        hub.post(
            .warning,
            "local proxy port \(inbound.port) of \(inbound.outboundTag ?? tag) is taken by another program; starting without it"
        )
        do {
            // Installed under the plan's own hash: the next apply of the same plan must not
            // restart the engine only to hit the same port again.
            try await engine.check(config: config, hash: plan.singBox.configHash)
            try await engine.start()
            return exitID
        } catch {
            hub.post(.error, "sing-box: \(error)")
            return nil
        }
    }

    private func performStop() async {
        hub.post(.info, "stop requested")
        await engine.stop()
        await resolver.setDesired(false)
        await sampler.reset()
        await stopSessions(Array(sessions.keys))
        await stopXraySessions(Array(xraySessions.keys))
        wipeRunDirectory()
        plan = nil
        status = .stopped
        await sampler.setPlan(planHash: nil, generation: applyGeneration)
        await hub.setStatus(status)
        hub.post(.info, "stopped")
    }

    private func stopSessions(_ ids: [String]) async {
        let stopping = ids.compactMap { sessions.removeValue(forKey: $0) }
        for id in ids {
            status.tunnels[id] = nil
            status.discoveredDNS[id] = nil
            status.otpChallenges?[id] = nil
        }
        await withTaskGroup(of: Void.self) { group in
            for session in stopping {
                group.addTask { await session.stop() }
            }
        }
    }

    private func stopXraySessions(_ ids: [String]) async {
        let stopping = ids.compactMap { xraySessions.removeValue(forKey: $0) }
        for id in ids {
            status.tunnels[id] = nil
        }
        await withTaskGroup(of: Void.self) { group in
            for session in stopping {
                group.addTask { await session.stop() }
            }
        }
    }

    private func sessionKeys() async -> [String: String] {
        var keys: [String: String] = [:]
        for (id, session) in sessions {
            keys[id] = session.diffKey
        }
        return keys
    }

    /// Runs `body` after every previously enqueued operation has finished.
    private func serialized(_ body: @escaping @Sendable () async -> ApplyResult) async
        -> ApplyResult
    {
        let previous = queue
        let task = Task<ApplyResult, Never> {
            await previous?.value
            return await body()
        }
        queue = Task { _ = await task.value }
        return await task.value
    }

    private func binaryVersion(_ path: String, name: String, arguments: [String]) async -> String {
        do {
            try BinaryValidator.validate(path: path, name: name, teamID: env.teamID)
        } catch {
            return "untrusted"
        }
        guard let result = try? await CommandRunner.run(path, arguments, timeout: .seconds(5)),
            let first = result.lines.first
        else { return "unavailable" }
        // "sing-box version 1.13.19" / "Xray 26.10.29 (Xray, …)" / "OpenVPN 2.7.6 aarch64-apple-darwin […]"
        let words = first.split(separator: " ")
        return words.first { $0.first?.isNumber == true }.map(String.init) ?? first
    }
}
