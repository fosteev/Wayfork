import Darwin
import Foundation
import Testing

@testable import WayforkCore

struct TrackerCLIResult: @unchecked Sendable {
    var exitCode: Int32
    var stdout: String
    var stderr: String
    var json: [String: Any]?
}

@MainActor
final class TrackerTestAdapter: ControlRuntimeAdapter {
    var store: Store
    let storeURL: URL
    var missingSecrets: Set<UUID> = []
    var desiredOn: Bool = true
    var status: RuntimeStatus?
    var lastPlanHash: String? = "plan-initial"
    var lastSingBoxConfigHash: String? = "cfg-initial"
    var blockListAvailable: Bool = true
    var groupStates: [String: GroupState] = [:]
    var bundlePath: String = "/Applications/Wayfork.app"
    var persistenceDisabled: Bool = false

    var accessibleSecrets = true
    var modalPromptsShown = 0
    var applyCallCount = 0
    var applyOutcomeOverride: ControlApplyOutcome?
    var reconnectResult: Result<Void, ControlError> = .success(())
    var observationForRequest: (@Sendable (ConnectionObserveRequest) -> ConnectionObserveReply?)?
    var rpcLog: [ControlMethod] = []

    init(store: Store, storeURL: URL) {
        self.store = store
        self.storeURL = storeURL
        self.status = RuntimeStatus(engine: .running(since: Date()), planHash: "plan-initial")
        try? StoreCodec.encode(store).write(to: storeURL, options: [.atomic])
    }

    @discardableResult
    func mutateStore(_ body: (inout Store) -> String?) -> String? {
        var copy = store
        if let skipped = body(&copy) { return skipped }
        store = copy
        return nil
    }

    func persistStore() async throws {
        try StoreCodec.encode(store).write(to: storeURL, options: [.atomic])
    }

    func applyAndAwait(
        expectedPlanHash: String?, tunnelID: UUID?, waitSeconds: Int
    ) async -> ControlApplyOutcome {
        applyCallCount += 1
        if let override = applyOutcomeOverride {
            return override
        }
        let nextHash = "plan-applied-\(applyCallCount)"
        lastPlanHash = nextHash
        var tunnelsStatus = status?.tunnels ?? [:]
        if let tunnelID, let tunnel = store.tunnel(id: tunnelID), tunnel.kind.hasProcess {
            let key = tunnelID.uuidString.lowercased()
            tunnelsStatus[key] =
                tunnel.isEnabled
                ? .connected(since: Date(), ip: "10.8.0.2", interface: "utun101")
                : .disabled
        }
        status = RuntimeStatus(
            engine: .running(since: Date()), tunnels: tunnelsStatus, planHash: nextHash)
        return .connected(planHash: nextHash)
    }

    func reconnectTunnel(_ id: UUID) async -> Result<Void, ControlError> {
        reconnectResult
    }

    func areSecretsAccessible(for tunnelID: UUID) -> Bool {
        accessibleSecrets && !missingSecrets.contains(tunnelID)
    }

    func notifyRevert(description: String, reason: ControlRevertReason) {}
}

final class TrackerHarness: @unchecked Sendable {
    let dir: URL
    let storeURL: URL
    let journalURL: URL
    let socketPath: String
    let adapter: TrackerTestAdapter
    let engine: ControlChangeEngine
    private let server: ControlServer

    @MainActor
    init(store: Store) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "wf-tracker-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        storeURL = dir.appendingPathComponent(StoreRepository.fileName)
        journalURL = dir.appendingPathComponent(ControlPaths.pendingName)
        socketPath = "/tmp/wf-trk-\(UUID().uuidString.prefix(8)).sock"

        let ad = TrackerTestAdapter(store: store, storeURL: storeURL)
        let eng = ControlChangeEngine(adapter: ad, journal: ControlJournal(url: journalURL))
        self.adapter = ad
        self.engine = eng
        self.server = ControlServer(path: socketPath) { request in
            await MainActor.run {
                ad.rpcLog.append(request.method)
            }
            return await Self.dispatch(request, adapter: ad, engine: eng)
        }
        try server.start()
    }

    func stop() {
        server.stop()
        try? FileManager.default.removeItem(at: dir)
    }

    func runCLI(_ args: [String]) async throws -> TrackerCLIResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try self.runCLISync(args))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func runCLISync(_ args: [String]) throws -> TrackerCLIResult {
        let repoRoot = Fixtures.root.deletingLastPathComponent()
        let candidates = [
            repoRoot.appendingPathComponent("macos/WayforkCore/.build/debug/wayforkctl"),
            repoRoot.appendingPathComponent("macos/WayforkCore/.build/release/wayforkctl"),
        ]
        guard
            let exe = candidates.first(where: {
                FileManager.default.isExecutableFile(atPath: $0.path)
            })
        else {
            throw NSError(
                domain: "TrackerHarness", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "wayforkctl binary not built"])
        }
        let process = Process()
        process.executableURL = exe
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["WAYFORK_CONTROL_SOCKET"] = socketPath
        env["WAYFORK_STORE_DIR"] = dir.path
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let stdout = String(decoding: outData, as: UTF8.self)
        let stderr = String(decoding: errData, as: UTF8.self)
        let parsed = (try? JSONSerialization.jsonObject(with: outData)) as? [String: Any]
        return TrackerCLIResult(
            exitCode: process.terminationStatus, stdout: stdout, stderr: stderr, json: parsed)
    }

    @MainActor
    private static func dispatch(
        _ request: ControlRequest,
        adapter: TrackerTestAdapter,
        engine: ControlChangeEngine
    ) async -> Result<Data, ControlError> {
        do {
            switch request.method {
            case .capabilities:
                return ControlWire.encodeResult(
                    ControlCapabilities.build(
                        cliVersion: request.params.cliVersion,
                        cliPath: request.params.cliPath,
                        appVersion: WayforkCore.version,
                        appBundlePath: "/Applications/Wayfork.app",
                        helperVersion: WayforkCore.version,
                        helperState: "enabled"
                    ))
            case .doctor:
                return try handleDoctor(request.params, adapter: adapter, engine: engine)
            case .probe:
                return ControlWire.encodeResult([
                    "schemaVersion": ControlJSONValue.int(1),
                    "ok": .bool(true),
                    "code": .string("OK"),
                    "host": .string(request.params.host ?? ""),
                    "forcedExit": .string(request.params.via ?? "Office"),
                    "reachable": .bool(false),
                    "evidenceKind": .string("forced_probe"),
                    "provesOriginalRoute": .bool(false),
                ])
            case .tunnelsEnable:
                return ControlWire.encodeResult(try await engine.tunnelsEnable(request.params))
            case .tunnelsDisable:
                return ControlWire.encodeResult(try await engine.tunnelsDisable(request.params))
            case .changesInspect:
                return ControlWire.encodeResult(
                    engine.inspectChange(
                        changeId: request.params.changeId, requestId: request.params.requestId))
            case .confirm:
                return .success(
                    try await engine.confirm(
                        changeId: request.params.changeId,
                        protocolVersion: request.params.protocolVersion))
            case .revert:
                return .success(
                    try await engine.revert(
                        changeId: request.params.changeId,
                        protocolVersion: request.params.protocolVersion))
            case .reconnect:
                return ControlWire.encodeResult(try await engine.retryTunnel(request.params))
            default:
                return .failure(ControlError(.badRequest, "unsupported in tracker harness"))
            }
        } catch let error as ControlError {
            return .failure(error)
        } catch {
            return .failure(ControlError(.internal, "\(error)"))
        }
    }

    @MainActor
    private static func handleDoctor(
        _ params: ControlParams,
        adapter: TrackerTestAdapter,
        engine: ControlChangeEngine
    ) throws -> Result<Data, ControlError> {
        guard let target = params.target,
            let query = RuleTrace.parseDiagnosticQuery(
                target: target, process: params.process, network: params.network)
        else {
            throw ControlError(.badRequest, "invalid target")
        }
        let obsRequest = ConnectionObserveRequest(
            target: query.normalizedTarget,
            processPath: query.process,
            network: query.network,
            since: params.afterChange.flatMap { engine.appliedAt(forChangeId: $0) },
            expectedPlanHash: adapter.lastPlanHash,
            changeId: params.afterChange
        )
        let observation = adapter.observationForRequest?(obsRequest)
        let caps = ControlCapabilities.build(
            appVersion: WayforkCore.version,
            appBundlePath: "/Applications/Wayfork.app",
            helperVersion: WayforkCore.version,
            helperState: "enabled"
        )
        let reply = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: target,
                process: params.process,
                network: params.network,
                afterChange: params.afterChange,
                offline: false,
                store: adapter.store,
                missingSecrets: adapter.missingSecrets,
                desiredOn: adapter.desiredOn,
                configuredPlanHash: adapter.lastPlanHash,
                status: adapter.status,
                blockListAvailable: adapter.blockListAvailable,
                groupStates: adapter.groupStates,
                supportedOps: Set(caps.supportedOps),
                observation: observation,
                bundlePath: adapter.bundlePath
            ))
        engine.recordDoctorSnapshot(reply: reply, query: query)
        if reply.code == "EXPECTED_ROUTE_OBSERVED", let chg = params.afterChange {
            engine.markTargetVerified(changeId: chg)
        }
        return ControlWire.encodeResult(reply)
    }
}
