import Darwin
import Foundation
import WayforkCore
import WayforkDaemonCore

/// One OpenVPN tunnel: the process, its management socket, restarts with backoff. All
/// decisions live in `OpenVPNSessionReducer`; this actor only performs the effects
/// (docs/design/04-tunnels.md, "Runtime (daemon)").
actor OpenVPNSession {
    static let stopTimeout: Duration = .seconds(5)

    let runtime: OpenVPNRuntime
    let diffKey: String
    private let logLevel: LogLevel
    private let env: DaemonEnvironment
    private let hub: ClientHub
    private let events: AsyncStream<SupervisorEvent>.Continuation
    private let inputs: AsyncStream<(Int, OpenVPNSessionReducer.Input)>
    private let feed: AsyncStream<(Int, OpenVPNSessionReducer.Input)>.Continuation

    private var reducer: OpenVPNSessionReducer
    private var backoff = BackoffPolicy()
    private var autoReconnect: Bool
    private var process: ManagedProcess?
    private var management: UnixSocketLineClient?
    private var generation = 0
    private var stopping = false
    private var restartTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    private var pump: Task<Void, Never>?
    /// Set by `reconnect()` while the old process is being torn down.
    private var manualRestart = false

    init(
        runtime: OpenVPNRuntime, logLevel: LogLevel, autoReconnect: Bool,
        env: DaemonEnvironment, hub: ClientHub, events: AsyncStream<SupervisorEvent>.Continuation
    ) {
        self.runtime = runtime
        self.logLevel = logLevel
        self.autoReconnect = autoReconnect
        self.env = env
        self.hub = hub
        self.events = events
        diffKey = OpenVPNArguments.diffKey(for: runtime, logLevel: logLevel)
        reducer = OpenVPNSessionReducer(context: .init(runtime))
        (inputs, feed) = AsyncStream.makeStream(
            of: (Int, OpenVPNSessionReducer.Input).self, bufferingPolicy: .unbounded)
    }

    var id: String { runtime.id }
    var state: TunnelState { fortiState ?? reducer.state }
    private var fortiState: TunnelState?
    private var helper: Process?
    private var writer: FileHandle?
    private var challenge: String?
    private var stage = "Check the gateway, port and TLS certificate."
    private func publish(_ value: TunnelState) {
        fortiState = value
        events.yield(.tunnel(id: id, state: value))
    }
    private func request(_ token: String?) {
        challenge = token
        events.yield(.otp(id, token))
    }
    func answer(_ token: String, _ code: String) -> Bool {
        guard challenge == token, let writer, !code.isEmpty, code.utf8.count <= 64,
            code.utf8.allSatisfy({ (48...57).contains($0) })
        else { return false }
        request(nil)
        do {
            try writer.write(contentsOf: Data((code + "\n").utf8))
            return true
        } catch { return false }
    }
    private func startForti(_ gateway: FortiGateway) throws(DaemonError) {
        let path = env.binDirectory + "/openfortivpn"
        try BinaryValidator.validate(path: path, name: "openfortivpn", teamID: env.teamID)
        guard #available(macOS 26.0, *), let login = runtime.credentials, gateway.accepts(login),
            helper == nil,
            FileManager.default.isExecutableFile(atPath: "/usr/sbin/pppd"),
            if_nametoindex(runtime.interface) == 0
        else {
            throw .internalError(
                message: "Fortinet needs macOS 26+, pppd, valid login and a free PPP unit")
        }
        let p = Process(), input = Pipe(), output = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments =
            ["--config=", "--ca-file=/etc/ssl/cert.pem"]
            + (gateway.realm.isEmpty ? [] : ["--realm=" + gateway.realm]) + [
                "\(gateway.host):\(gateway.port)"
            ]
        p.environment = [
            "PATH": "/usr/bin:/usr/sbin:/bin:/sbin",
            "WAYFORK_UNIT": String(runtime.interface.dropFirst(3)), "OPENSSL_CONF": "/dev/null",
            "SSL_CERT_DIR": "/var/empty", "SSL_CERT_FILE": "/etc/ssl/cert.pem",
        ]
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            try input.fileHandleForWriting.write(
                contentsOf: Data((login.username + "\n" + login.password + "\n").utf8))
        } catch {
            if p.isRunning { p.terminate() }
            throw .internalError(message: "Could not start Fortinet helper")
        }
        stopping = false
        generation += 1
        let ticket = generation
        helper = p
        writer = input.fileHandleForWriting
        stage = "Check the gateway, port and TLS certificate."
        publish(.connecting(attempt: 1))
        let reader = output.fileHandleForReading
        Task.detached { [weak self] in
            do {
                for try await line in reader.bytes.lines { await self?.receiveForti(line, ticket) }
            } catch {}
            await self?.receiveForti("EXIT", ticket)
        }
    }
    private func receiveForti(_ line: String, _ ticket: Int) {
        guard ticket == generation, !stopping, let p = helper else { return }
        switch line {
        case "WF_CERT_FAILED":
            stage = "macOS rejected the VPN certificate or hostname. Check the gateway with IT."
        case "WF_TLS": stage = "Check username, password, realm and OTP."
        case "WF_AUTH": stage = "Authenticated. Check PPP availability and VPN allocation."
        case "WF_OTP": request(UUID().uuidString)
        case "EXIT":
            if p.isRunning { p.terminate() }
            helper = nil
            writer = nil
            request(nil)
            publish(.failed(reason: "Fortinet disconnected. " + stage, permanent: true))
        default:
            let fields = line.split(separator: " ").map(String.init)
            guard fields.count == 5, fields[0] == "WF_UP", fields[1] == runtime.interface,
                if_nametoindex(runtime.interface) != 0
            else { return }
            stage = "Session ended. Reconnect for a new OTP."
            let dns = fields.suffix(2).filter { $0 != "0.0.0.0" && $0 != "255.255.255.255" }
            events.yield(.discoveredDNS(id: id, servers: Array(dns)))
            publish(.connected(since: Date(), ip: fields[2], interface: runtime.interface))
        }
    }
    private func stopForti() async {
        generation += 1
        request(nil)
        try? writer?.close()
        writer = nil
        guard let p = helper else { return }
        if p.isRunning { p.terminate() }
        for _ in 0..<50 where p.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        helper = nil
    }
    private var source: String { "openvpn:\(runtime.id)" }

    // MARK: - Lifecycle

    /// Writes the config and spawns the first attempt. Throws only for problems that no
    /// retry would fix (untrusted binary, unwritable run directory).
    func start() async throws(DaemonError) {
        if let gateway = runtime.fortinet {
            try startForti(gateway)
            return
        }
        try BinaryValidator.validate(path: env.openVPNPath, name: "openvpn", teamID: env.teamID)
        do {
            try AtomicFile.write(
                runtime.config, to: env.runPath(RunLayout.openVPNConfig(runtime.id)))
        } catch {
            throw .internalError(message: "cannot write OpenVPN config: \(error)")
        }
        stopping = false
        startPump()
        spawn(attempt: backoff.nextAttempt)
    }

    func stop() async {
        stopping = true
        if runtime.fortinet != nil {
            await stopForti()
            return
        }
        restartTask?.cancel()
        restartTask = nil
        connectTask?.cancel()
        connectTask = nil
        if let process {
            hub.post(.info, "stopping openvpn (pid \(process.pid))", source: source)
            try? management?.send(ManagementCommand.signalTerm)
            _ = await process.terminate(timeout: OpenVPNSession.stopTimeout)
        }
        feed.finish()
        await pump?.value
        pump = nil
        for name in [
            RunLayout.openVPNConfig(runtime.id), RunLayout.managementSocket(runtime.id),
            RunLayout.openVPNPID(runtime.id),
        ] {
            unlink(env.runPath(name))
        }
    }

    /// User-initiated: kill the current attempt, reset backoff, start again right away —
    /// also for permanently failed tunnels and with `autoReconnect` off.
    func reconnect() async {
        if let gateway = runtime.fortinet {
            await stopForti()
            do { try startForti(gateway) } catch {
                publish(.failed(reason: "Fortinet helper unavailable", permanent: true))
            }
            return
        }
        guard !stopping else { return }
        restartTask?.cancel()
        restartTask = nil
        backoff.reset()
        hub.post(.info, "reconnect requested", source: source)
        guard let process else {
            spawn(attempt: 1)
            return
        }
        // The exit lands in the pump after `terminate` returns; the pump respawns.
        manualRestart = true
        try? management?.send(ManagementCommand.signalTerm)
        _ = await process.terminate(timeout: OpenVPNSession.stopTimeout)
    }

    func setAutoReconnect(_ enabled: Bool) {
        autoReconnect = enabled
    }

    // MARK: - Process

    private func spawn(attempt: Int) {
        generation += 1
        let generation = generation
        let feed = feed
        let socketPath = env.runPath(RunLayout.managementSocket(runtime.id))
        unlink(socketPath)
        let spawned: ManagedProcess
        do {
            spawned = try ManagedProcess(
                spec: ProcessSpec(
                    executable: env.openVPNPath,
                    arguments: OpenVPNArguments.arguments(
                        for: runtime, runDirectory: env.runDirectory, logLevel: logLevel),
                    workingDirectory: env.runDirectory),
                handlers: ProcessEventHandlers(
                    onLine: { _, line in feed.yield((generation, .processLine(line))) },
                    onExit: { exit in feed.yield((generation, .processExited(exit))) }))
        } catch {
            hub.post(.error, "posix_spawn failed: \(error)", source: source)
            feed.yield((generation, .processExited(.exited(status: -1))))
            return
        }
        process = spawned
        try? AtomicFile.write("\(spawned.pid)\n", to: env.runPath(RunLayout.openVPNPID(runtime.id)))
        feed.yield((generation, .processStarted(attempt: attempt)))
        connectTask = Task { [weak self] in
            await self?.connectManagement(path: socketPath, generation: generation)
        }
    }

    private func connectManagement(path: String, generation: Int) async {
        let feed = feed
        let handlers = UnixSocketLineClientHandlers(
            onLine: { line in feed.yield((generation, .management(ManagementProtocol.parse(line))))
            },
            onClose: { _ in feed.yield((generation, .managementClosed)) })
        do {
            let client = try await UnixSocketLineClient.connect(path: path, handlers: handlers)
            guard generation == self.generation, process != nil else {
                client.close()
                return
            }
            management = client
            feed.yield((generation, .managementConnected))
        } catch {
            guard generation == self.generation, let process else { return }
            hub.post(.error, "management socket unavailable: \(error)", source: source)
            process.signal(SIGTERM)
        }
    }

    // MARK: - Reducer pump

    private func startPump() {
        guard pump == nil else { return }
        pump = Task { [weak self] in
            guard let self else { return }
            for await (generation, input) in inputs {
                await self.handle(input, generation: generation)
            }
        }
    }

    private func handle(_ input: OpenVPNSessionReducer.Input, generation: Int) async {
        guard generation == self.generation else { return }
        let before = reducer.state
        let effects = reducer.handle(input)
        for effect in effects {
            await perform(effect)
        }
        if reducer.state != before {
            events.yield(.tunnel(id: runtime.id, state: reducer.state))
        }
    }

    private func perform(_ effect: OpenVPNSessionReducer.Effect) async {
        switch effect {
        case .send(let command):
            do {
                try management?.send(command)
            } catch {
                hub.post(.warning, "management write failed: \(error)", source: source)
            }
        case .log(let level, let message):
            hub.post(level, message, source: source)
        case .addScopedRoute(let interface):
            if let error = await RouteHelper.addScopedDefault(interface: interface) {
                hub.post(.warning, "route add failed: \(error)", source: source)
            }
        case .deleteScopedRoute(let interface):
            if let error = await RouteHelper.deleteScopedDefault(interface: interface) {
                hub.post(.debug, "route delete: \(error)", source: source)
            }
        case .discoveredDNS(let servers):
            events.yield(.discoveredDNS(id: runtime.id, servers: servers))
        case .exited(let disposition):
            let uptime = process.map { Date().timeIntervalSince($0.startedAt) } ?? 0
            management?.close()
            management = nil
            process = nil
            unlink(env.runPath(RunLayout.openVPNPID(runtime.id)))
            guard !stopping else { return }
            if manualRestart {
                manualRestart = false
                spawn(attempt: 1)
                return
            }
            switch disposition {
            case .permanent:
                break
            case .transient:
                guard autoReconnect else {
                    _ = reducer.handle(.retriesDisabled)
                    return
                }
                let delay = backoff.nextDelay(afterUptime: .seconds(uptime))
                let attempt = backoff.nextAttempt
                let seconds = TimeInterval(delay.components.seconds)
                _ = reducer.handle(.restartScheduled(attempt: attempt, nextIn: seconds))
                restartTask = Task { [weak self] in
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled else { return }
                    await self?.respawnAfterBackoff(attempt: attempt)
                }
            }
        }
    }

    private func respawnAfterBackoff(attempt: Int) {
        guard !stopping, process == nil else { return }
        spawn(attempt: attempt)
    }
}
