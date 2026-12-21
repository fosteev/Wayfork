import Darwin
import Foundation
import Testing

@testable import WayforkCore

@Suite("AssistantContract")
struct AssistantContractTests {
    private struct CLIResult {
        var exitCode: Int32
        var stdout: String
        var stderr: String
        var json: [String: Any]?
    }

    private func wayforkctlURL() throws -> URL {
        let repoRoot = Fixtures.root.deletingLastPathComponent()
        let candidates = [
            repoRoot.appendingPathComponent("macos/WayforkCore/.build/debug/wayforkctl"),
            repoRoot.appendingPathComponent("macos/WayforkCore/.build/release/wayforkctl"),
        ]
        for url in candidates where FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        throw NSError(
            domain: "AssistantContractTests", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "wayforkctl binary not built"])
    }

    private func runCLI(
        _ args: [String],
        socketPath: String? = nil,
        env extraEnv: [String: String] = [:]
    ) throws -> CLIResult {
        let process = Process()
        process.executableURL = try wayforkctlURL()
        process.arguments = args

        var env = ProcessInfo.processInfo.environment
        env["WAYFORK_CONTROL_SOCKET"] =
            socketPath ?? "/tmp/wf-ac-none-\(UUID().uuidString.prefix(8)).sock"
        for (k, v) in extraEnv { env[k] = v }
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        let group = DispatchGroup()
        final class Box: @unchecked Sendable { var data = Data() }
        let outBox = Box()
        let errBox = Box()
        group.enter()
        DispatchQueue.global().async {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        process.waitUntilExit()
        group.wait()

        let outData = outBox.data
        let errData = errBox.data
        let stdout = String(decoding: outData, as: UTF8.self)
        let stderr = String(decoding: errData, as: UTF8.self)
        let parsed =
            (try? JSONSerialization.jsonObject(with: outData)) as? [String: Any]
        return CLIResult(
            exitCode: process.terminationStatus, stdout: stdout, stderr: stderr, json: parsed)
    }

    private func tempSocketPath() -> String {
        "/tmp/wf-ac-\(UUID().uuidString.prefix(8)).sock"
    }

    // MARK: 1. Catalog & Registry Parity

    @Test func catalogFixtureMatchesEmbeddedBytesAndCoversAllInventory() throws {
        let fixtureURL = Fixtures.url("wayforkctl/catalog.json")
        let fixtureData = try Data(contentsOf: fixtureURL)
        #expect(ControlCatalogJSON.data == fixtureData)

        let catalog = ControlCatalog.shared
        #expect(catalog.schemaVersion == 1)
        #expect(catalog.catalogVersion == "2026.12.20-f25")
        #expect(catalog.operations.count == 135)
        let expectedIDs = (1...135).map { String(format: "FC-%03d", $0) }
        #expect(catalog.operations.map(\.id) == expectedIDs)

        for op in catalog.operations {
            #expect(!op.examples.isEmpty)
            for ex in op.examples {
                let parsed = try ControlArgumentValidator.validate(
                    fullArgv: ex.argv, catalog: catalog)
                #expect(parsed.operation.id == op.id)
            }
        }

        let caps = ControlCapabilities.build(
            appVersion: "1.0.0-f25",
            appBundlePath: "/Applications/Wayfork.app",
            helperVersion: "1.0.0-f25",
            helperState: "enabled",
            registeredMethods: ControlRegistry.macosRegisteredMethods,
            catalog: catalog
        )
        for method in ControlRegistry.macosRegisteredMethods {
            let mapped = ControlRegistry.catalogMethod(for: method)
            #expect(caps.supports(operation: mapped))
            if method != .capabilities {
                #expect(ControlRegistry.catalogOperation(for: method, in: catalog) != nil)
            }
        }
    }

    // MARK: 2. Discovery (`help` forms via real binary)

    @Test func helpFormsWorkOfflineFromEmbeddedCatalog() throws {
        let text = try runCLI(["help"])
        #expect(text.exitCode == 0)
        #expect(text.stdout.hasPrefix("Can't reach a host?   wayforkctl doctor HOST --json"))
        #expect(text.stdout.contains("Inspect one operation wayforkctl help tunnels.enable --json"))
        #expect(text.stdout.contains("Inspection"))
        #expect(text.stdout.contains("Routing"))
        #expect(text.stdout.contains("Tunnel management"))

        let index = try runCLI(["help", "--json"])
        #expect(index.exitCode == 0)
        let indexReply = try JSONDecoder().decode(
            ControlHelpIndexReply.self, from: Data(index.stdout.utf8))
        #expect(indexReply.ok)
        #expect(indexReply.code == "OK")
        #expect(indexReply.operations.count == 135)

        let byMethod = try runCLI(["help", "tunnels.enable", "--json"])
        #expect(byMethod.exitCode == 0)
        let opReply = try JSONDecoder().decode(
            ControlHelpOperationReply.self, from: Data(byMethod.stdout.utf8))
        #expect(opReply.operation.id == "FC-022")
        #expect(opReply.operation.method == "tunnels.enable")

        let byID = try runCLI(["help", "FC-022", "--json"])
        #expect(byID.exitCode == 0)
        let byIDReply = try JSONDecoder().decode(
            ControlHelpOperationReply.self, from: Data(byID.stdout.utf8))
        #expect(byIDReply.operation.method == "tunnels.enable")

        let missing = try runCLI(["help", "nonexistent", "--json"])
        #expect(missing.exitCode == 2)
        let errEnv = try JSONDecoder().decode(
            ControlErrorEnvelope.self, from: Data(missing.stdout.utf8))
        #expect(!errEnv.ok)
        #expect(errEnv.code == "UNKNOWN_OPERATION")
    }

    // MARK: 3. Capabilities & Mixed Versions

    @Test func capabilitiesAndMixedVersionVectors() throws {
        let vectorsURL = Fixtures.url("wayforkctl/capabilities/mixed-versions.json")
        let vectorObject =
            try JSONSerialization.jsonObject(with: Data(contentsOf: vectorsURL)) as? [String: Any]
        #expect((vectorObject?["cases"] as? [Any])?.count == 6)

        // App not running -> exit 3 with APP_NOT_RUNNING on stdout
        let missing = try runCLI(["capabilities", "--json"])
        #expect(missing.exitCode == 3)
        let missingEnv = try JSONDecoder().decode(
            ControlErrorEnvelope.self, from: Data(missing.stdout.utf8))
        #expect(!missingEnv.ok)
        #expect(missingEnv.code == "APP_NOT_RUNNING")

        // New app + stale PATH CLI + helper version mismatch
        let sockNew = tempSocketPath()
        let serverNew = ControlServer(path: sockNew) { req in
            guard req.method == .capabilities else {
                return .failure(ControlError(.badRequest, "unexpected"))
            }
            let reply = ControlCapabilities.build(
                cliVersion: req.params.cliVersion,
                cliPath: req.params.cliPath,
                appVersion: "1.0.0-f25",
                appBundlePath: "/Applications/Wayfork.app",
                helperVersion: "0.12.0",
                helperState: "enabled"
            )
            return ControlWire.encodeResult(reply)
        }
        try serverNew.start()
        defer { serverNew.stop() }

        let capRes = try runCLI(
            ["capabilities", "--json"],
            socketPath: sockNew,
            env: ["WAYFORK_CLI_PATH": "/usr/local/bin/wayforkctl"]
        )
        #expect(capRes.exitCode == 0)
        let capReply = try JSONDecoder().decode(
            ControlCapabilitiesReply.self, from: Data(capRes.stdout.utf8))
        #expect(capReply.ok)
        #expect(capReply.protocolVersion == 2)
        #expect(capReply.hasHelperMismatch)
        #expect(capReply.staleCliWarning != nil)
        #expect(
            capReply.unavailableOps.contains {
                $0.op == "recovery.repair" && $0.reason == "PLATFORM_UNSUPPORTED"
            })

        // Old F21/F24 app (rejects capabilities) -> synthesized protocolVersion 1
        let sockOld = tempSocketPath()
        let serverOld = ControlServer(path: sockOld) { req in
            switch req.method {
            case .listsList:
                return ControlWire.encodeResult([String]())
            default:
                return .failure(ControlError(.badRequest, "unknown method"))
            }
        }
        try serverOld.start()
        defer { serverOld.stop() }

        let oldCapRes = try runCLI(["capabilities", "--json"], socketPath: sockOld)
        #expect(oldCapRes.exitCode == 0)
        let oldReply = try JSONDecoder().decode(
            ControlCapabilitiesReply.self, from: Data(oldCapRes.stdout.utf8))
        #expect(oldReply.protocolVersion == 1)
        #expect(oldReply.appProtocolVersion == 1)
        #expect(oldReply.requiredProtocolVersion == 2)
        #expect(oldReply.supports(operation: "lists.set"))
        #expect(!oldReply.supports(operation: "tunnels.enable"))
    }

    // MARK: 4. Pre-Write Negotiation & Zero Mutations

    @Test func preWriteNegotiationRefusesWithZeroMutations() throws {
        final class CallLog: @unchecked Sendable {
            private let lock = NSLock()
            var methods: [ControlMethod] = []
            func append(_ method: ControlMethod) {
                lock.lock()
                methods.append(method)
                lock.unlock()
            }
        }

        let log = CallLog()
        let sock = tempSocketPath()
        let server = ControlServer(path: sock) { req in
            log.append(req.method)
            if req.method == .capabilities {
                let stage3Methods = ControlRegistry.macosRegisteredMethods.subtracting([
                    .tunnelsEnable, .tunnelsDisable, .changesInspect,
                ])
                let reply = ControlCapabilities.build(
                    cliVersion: req.params.cliVersion,
                    cliPath: req.params.cliPath,
                    appVersion: WayforkCore.version,
                    appBundlePath: "/Applications/Wayfork.app",
                    helperVersion: WayforkCore.version,
                    helperState: "enabled",
                    registeredMethods: stage3Methods
                )
                return ControlWire.encodeResult(reply)
            }
            return .failure(ControlError(.badRequest, "should not be called"))
        }
        try server.start()
        defer { server.stop() }

        // F25 tunnels.enable against Stage 3 app -> CAPABILITY_UNAVAILABLE, 0 write RPCs
        let tEnable = try runCLI(
            [
                "tunnels", "enable", "00000000-0000-4000-8000-000000000001",
                "--if-state", "sr_v1_1", "--json",
            ],
            socketPath: sock
        )
        #expect(tEnable.exitCode == 1)
        let tEnv = try JSONDecoder().decode(
            ControlErrorEnvelope.self, from: Data(tEnable.stdout.utf8))
        #expect(tEnv.code == "CAPABILITY_UNAVAILABLE")
        #expect(tEnv.writesPerformed == false)
        #expect(log.methods == [.capabilities])

        // --confirm-within 0 on F25 guarded write -> exit 2 BAD_REQUEST, 0 RPCs at all
        let countBefore = log.methods.count
        let zeroConfirm = try runCLI(
            [
                "tunnels", "enable", "00000000-0000-4000-8000-000000000001",
                "--confirm-within", "0", "--json",
            ],
            socketPath: sock
        )
        #expect(zeroConfirm.exitCode == 2)
        let zEnv = try JSONDecoder().decode(
            ControlErrorEnvelope.self, from: Data(zeroConfirm.stdout.utf8))
        #expect(zEnv.code == "BAD_REQUEST")
        #expect(log.methods.count == countBefore)

        // Old F21 app (no lists, no networkScope) -> 0 rules.add RPCs
        let oldLog = CallLog()
        let oldSock = tempSocketPath()
        let oldServer = ControlServer(path: oldSock) { req in
            oldLog.append(req.method)
            return .failure(ControlError(.badRequest, "unknown method"))
        }
        try oldServer.start()
        defer { oldServer.stop() }

        let listAdd = try runCLI(
            ["rules", "add", "example.com", "--list", "Work", "--json"], socketPath: oldSock)
        #expect(listAdd.exitCode == 1)
        #expect(!oldLog.methods.contains(.rulesAdd))

        let netAdd = try runCLI(
            [
                "rules", "add", "/Applications/Example.app", "--via", "Work",
                "--network", "tcp", "--json",
            ],
            socketPath: oldSock
        )
        #expect(netAdd.exitCode == 1)
        #expect(!oldLog.methods.contains(.rulesAdd))
    }

    // MARK: 5. Malformed Requests & Socket Limits

    @Test func malformedRequestsAndSocketLimits() throws {
        let sock = tempSocketPath()
        let server = ControlServer(path: sock) { _ in ControlWire.encodeResult(["ok": true]) }
        try server.start()
        defer { server.stop() }

        let badFlag = try runCLI(["rules", "add", "example.com", "--bogus-flag", "--json"])
        #expect(badFlag.exitCode == 2)
        let badEnv = try JSONDecoder().decode(
            ControlErrorEnvelope.self, from: Data(badFlag.stdout.utf8))
        #expect(badEnv.code == "BAD_REQUEST")

        func sendRaw(_ payload: Data) -> Data {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            defer { close(fd) }
            var noSigPipe: Int32 = 1
            setsockopt(
                fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            _ = sock.withCString { cstr in
                withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
                    strncpy(ptr, cstr, 103)
                }
            }
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard rc == 0 else { return Data() }
            payload.withUnsafeBytes { buf in
                _ = Darwin.write(fd, buf.baseAddress, buf.count)
            }
            var out = Data()
            var tmp = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(fd, &tmp, tmp.count)
                if n <= 0 { break }
                out.append(contentsOf: tmp.prefix(n))
            }
            return out
        }

        let invalidReply = sendRaw(Data("{not-json\n".utf8))
        if case .failure(let err) = try ControlWire.decodeReply(invalidReply) {
            #expect(err.code == .badRequest)
        } else {
            Issue.record("expected badRequest for invalid JSON")
        }

        let unknownMethodReply = sendRaw(
            Data("{\"id\":1,\"method\":\"bogus.op\",\"params\":{}}\n".utf8))
        if case .failure(let err) = try ControlWire.decodeReply(unknownMethodReply) {
            #expect(err.code == .badRequest)
        } else {
            Issue.record("expected badRequest for unknown method")
        }

        let oversized =
            Data(repeating: 0x41, count: ControlWire.maxRequestBytes + 128) + Data("\n".utf8)
        let dropped = sendRaw(oversized)
        #expect(dropped.isEmpty)
    }

    // MARK: 6. Hostile / Option-Like Names & ControlArgvBuilder

    @Test func hostilePositionalsUseEndOfOptionsSeparator() throws {
        let addSpec = try #require(ControlCatalog.shared.operation(matching: "rules.add"))
        let hostile = "--via Direct; rm -rf /"
        let argv = ControlArgvBuilder.build(
            operation: addSpec,
            positionals: [hostile],
            flags: [("--via", "Work"), ("--json", nil)],
            includeBinary: false
        )
        #expect(argv == ["rules", "add", "--via", "Work", "--json", "--", hostile])

        final class Captured: @unchecked Sendable {
            var pattern: String?
            var via: String?
        }
        let captured = Captured()
        let sock = tempSocketPath()
        let server = ControlServer(path: sock) { req in
            if req.method == .capabilities {
                return ControlWire.encodeResult(
                    ControlCapabilities.build(
                        appVersion: WayforkCore.version,
                        appBundlePath: "/Applications/Wayfork.app",
                        helperVersion: WayforkCore.version,
                        helperState: "enabled"
                    ))
            }
            if req.method == .rulesAdd {
                captured.pattern = req.params.pattern
                captured.via = req.params.via
                return ControlWire.encodeResult(ControlChangeReply(change: "added", applied: false))
            }
            return .failure(ControlError(.badRequest, "unexpected"))
        }
        try server.start()
        defer { server.stop() }

        let res = try runCLI(argv, socketPath: sock)
        #expect(res.exitCode == 0)
        #expect(captured.pattern == hostile)
        #expect(captured.via == "Work")
    }

    // MARK: 7. Pagination & Redaction

    @Test func paginationAndLogErrorRedaction() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "wf-ac-store-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tunnelID = Fixtures.homeID
        let listID = UUID(uuidString: "00000000-0000-4000-8000-000000000003")!
        let rules = (1...12).map { idx in
            Rule(pattern: "host\(idx).example.com", listID: listID)
        }
        let store = Store(
            tunnels: [Fixtures.home],
            rules: rules,
            lists: [RuleList(id: listID, name: "Work", target: .exit(.tunnel(tunnelID)))]
        )
        try StoreCodec.encode(store).write(to: dir.appendingPathComponent(StoreRepository.fileName))

        let page1 = try runCLI(
            ["rules", "--offline", "--limit", "5", "--json"],
            env: ["WAYFORK_STORE_DIR": dir.path]
        )
        #expect(page1.exitCode == 0)
        #expect(page1.json?["runtimeVerified"] as? Bool == false)
        #expect(page1.json?["totalCount"] as? Int == 12)
        #expect(page1.json?["returnedCount"] as? Int == 5)
        #expect(page1.json?["hasMore"] as? Bool == true)
        let cursor = try #require(page1.json?["nextCursor"] as? String)

        let page2 = try runCLI(
            ["rules", "--offline", "--limit", "5", "--cursor", cursor, "--json"],
            env: ["WAYFORK_STORE_DIR": dir.path]
        )
        #expect(page2.exitCode == 0)
        #expect(page2.json?["returnedCount"] as? Int == 5)
        #expect(page2.json?["hasMore"] as? Bool == true)

        // 64 KiB cap enforcement on oversized page
        let bigRules = (1...160).map { idx in
            Rule(
                pattern: "big\(idx).example.com", listID: listID,
                note: String(repeating: "x", count: 400))
        }
        let bigStore = Store(
            tunnels: [Fixtures.home],
            rules: bigRules,
            lists: [RuleList(id: listID, name: "Work", target: .exit(.tunnel(tunnelID)))]
        )
        let bigDir = dir.appendingPathComponent("big", isDirectory: true)
        try FileManager.default.createDirectory(at: bigDir, withIntermediateDirectories: true)
        try StoreCodec.encode(bigStore).write(
            to: bigDir.appendingPathComponent(StoreRepository.fileName))
        let capped = try runCLI(
            ["rules", "--offline", "--limit", "160", "--json"],
            env: ["WAYFORK_STORE_DIR": bigDir.path]
        )
        #expect(capped.exitCode == 0)
        #expect(capped.json?["truncated"] as? Bool == true)
        #expect(capped.json?["hasMore"] as? Bool == true)
        #expect(capped.stdout.utf8.count <= ControlWire.maxRequestBytes + 1)

        let logDir = dir.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logLine = "2026-12-20T09:00:00.000Z app INFO connect home.example.net ok\n"
        try Data(logLine.utf8).write(to: logDir.appendingPathComponent("wayfork.log"))

        let logsOut = try runCLI(
            ["logs"],
            env: ["WAYFORK_STORE_DIR": dir.path, "WAYFORK_LOG_DIR": logDir.path]
        )
        #expect(logsOut.exitCode == 0)
        #expect(logsOut.stdout.contains("server-1"))
        #expect(!logsOut.stdout.contains("home.example.net"))

        // Error output redaction
        let sock = tempSocketPath()
        let server = ControlServer(path: sock) { req in
            if req.method == .capabilities {
                return ControlWire.encodeResult(
                    ControlCapabilities.build(
                        appVersion: WayforkCore.version,
                        appBundlePath: "/Applications/Wayfork.app",
                        helperVersion: WayforkCore.version,
                        helperState: "enabled"
                    ))
            }
            return .failure(ControlError(.internal, "failed reaching home.example.net"))
        }
        try server.start()
        defer { server.stop() }

        let errOut = try runCLI(
            ["status", "--json"],
            socketPath: sock,
            env: ["WAYFORK_STORE_DIR": dir.path]
        )
        #expect(errOut.exitCode == 1)
        #expect(errOut.stdout.contains("server-1"))
        #expect(!errOut.stdout.contains("home.example.net"))
    }

    // MARK: 8. Offline Reads & Legacy Compatibility

    @Test func offlineReadsAndLegacyShapesRemainCompatible() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "wf-ac-leg-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let listID = UUID(uuidString: "00000000-0000-4000-8000-000000000003")!
        let store = Store(
            rules: [Rule(pattern: "example.com", listID: listID)],
            lists: [RuleList(id: listID, name: "Direct", target: .exit(.direct))]
        )
        try StoreCodec.encode(store).write(to: dir.appendingPathComponent(StoreRepository.fileName))

        let listsOff = try runCLI(
            ["lists", "--offline", "--json"], env: ["WAYFORK_STORE_DIR": dir.path])
        #expect(listsOff.exitCode == 0)
        #expect(listsOff.json?["runtimeVerified"] as? Bool == false)
        #expect(listsOff.json?["totalCount"] as? Int == 1)

        let logDir = dir.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try Data("2026-12-20T09:00:00.000Z app INFO hello\n".utf8).write(
            to: logDir.appendingPathComponent("wayfork.log"))
        let logsNDJSON = try runCLI(
            ["logs", "--json", "--raw"],
            env: ["WAYFORK_STORE_DIR": dir.path, "WAYFORK_LOG_DIR": logDir.path]
        )
        #expect(logsNDJSON.exitCode == 0)
        let firstLine = try #require(logsNDJSON.stdout.split(separator: "\n").first)
        let lineObj = try JSONSerialization.jsonObject(with: Data(firstLine.utf8)) as? [String: Any]
        #expect(lineObj?["message"] as? String == "hello")

        let sock = tempSocketPath()
        let server = ControlServer(path: sock) { req in
            switch req.method {
            case .capabilities:
                return ControlWire.encodeResult(
                    ControlCapabilities.build(
                        appVersion: WayforkCore.version,
                        appBundlePath: "/Applications/Wayfork.app",
                        helperVersion: WayforkCore.version,
                        helperState: "enabled"
                    ))
            case .doctor:
                return ControlWire.encodeResult([
                    "schemaVersion": ControlJSONValue.int(1),
                    "ok": .bool(true),
                    "code": .string("OK"),
                    "target": .string(req.params.target ?? "example.com"),
                ])
            case .probe:
                return ControlWire.encodeResult([
                    "schemaVersion": ControlJSONValue.int(1),
                    "ok": .bool(true),
                    "code": .string("OK"),
                    "host": .string(req.params.host ?? "example.com"),
                    "forcedExit": .string("Office"),
                    "reachable": .bool(true),
                    "milliseconds": .int(42),
                    "evidenceKind": .string("forced_probe"),
                    "provesOriginalRoute": .bool(false),
                ])
            case .status:
                return ControlWire.encodeResult([
                    "on": ControlJSONValue.bool(true), "rules": ControlJSONValue.int(1),
                ])
            case .listsList:
                return ControlWire.encodeResult([
                    [
                        "name": ControlJSONValue.string("Direct"), "rows": ControlJSONValue.int(1),
                    ]
                ])
            case .rulesList:
                return ControlWire.encodeResult([["pattern": "example.com", "via": "direct"]])
            case .confirm:
                return ControlWire.encodeResult(
                    ControlChangeReply(change: "confirmed", applied: true))
            case .revert:
                return ControlWire.encodeResult(
                    ControlChangeReply(change: "reverted", applied: true))
            default:
                return .failure(ControlError(.badRequest, "unused"))
            }
        }
        try server.start()
        defer { server.stop() }

        let status = try runCLI(["status"], socketPath: sock)
        #expect(status.exitCode == 0)
        #expect(status.json?["on"] as? Bool == true)

        let lists = try runCLI(["lists", "--json"], socketPath: sock)
        #expect(lists.exitCode == 0)
        let listsArr = try JSONSerialization.jsonObject(with: Data(lists.stdout.utf8)) as? [Any]
        #expect(listsArr?.count == 1)

        let rules = try runCLI(["rules"], socketPath: sock)
        #expect(rules.exitCode == 0)
        let rulesArr = try JSONSerialization.jsonObject(with: Data(rules.stdout.utf8)) as? [Any]
        #expect(rulesArr?.count == 1)

        #expect(try runCLI(["confirm"], socketPath: sock).exitCode == 0)
        #expect(try runCLI(["revert"], socketPath: sock).exitCode == 0)
    }

    // MARK: 9. Advertised supportedOps Examples

    @Test func supportedOpsExamplesExecuteWithoutUsageErrors() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "wf-ac-sup-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let logDir = dir.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try Data("2026-12-20T09:00:00.000Z app INFO ready\n".utf8).write(
            to: logDir.appendingPathComponent("wayfork.log"))
        try StoreCodec.encode(Store(tunnels: [Fixtures.home])).write(
            to: dir.appendingPathComponent(StoreRepository.fileName))

        let sock = tempSocketPath()
        let server = ControlServer(path: sock) { req in
            switch req.method {
            case .capabilities:
                return ControlWire.encodeResult(
                    ControlCapabilities.build(
                        appVersion: WayforkCore.version,
                        appBundlePath: "/Applications/Wayfork.app",
                        helperVersion: WayforkCore.version,
                        helperState: "enabled"
                    ))
            case .doctor:
                return ControlWire.encodeResult([
                    "schemaVersion": ControlJSONValue.int(1),
                    "ok": .bool(true),
                    "code": .string("OK"),
                    "target": .string(req.params.target ?? "example.com"),
                ])
            case .probe:
                return ControlWire.encodeResult([
                    "schemaVersion": ControlJSONValue.int(1),
                    "ok": .bool(true),
                    "code": .string("OK"),
                    "host": .string(req.params.host ?? "example.com"),
                    "forcedExit": .string("Office"),
                    "reachable": .bool(true),
                    "milliseconds": .int(42),
                    "evidenceKind": .string("forced_probe"),
                    "provesOriginalRoute": .bool(false),
                ])
            case .status:
                return ControlWire.encodeResult(["on": true])
            case .failed:
                return ControlWire.encodeResult(["failed": [String]()])
            case .listsList:
                return ControlWire.encodeResult([["name": "Work"]])
            case .rulesList:
                return ControlWire.encodeResult([["pattern": "example.com"]])
            case .listsSet, .rulesAdd, .rulesRemove, .logLevelSet, .confirm, .revert, .reconnect,
                .tunnelsEnable, .tunnelsDisable, .changesInspect:
                return ControlWire.encodeResult(ControlChangeReply(change: "ok", applied: true))
            }
        }
        try server.start()
        defer { server.stop() }

        let caps = ControlCapabilities.build(
            appVersion: WayforkCore.version,
            appBundlePath: "/Applications/Wayfork.app",
            helperVersion: WayforkCore.version,
            helperState: "enabled"
        )
        let supported = Set(caps.supportedOps)
        for op in ControlCatalog.shared.operations where supported.contains(op.method) {
            for example in op.examples {
                let args = Array(example.argv.dropFirst())
                let res = try runCLI(
                    args,
                    socketPath: sock,
                    env: ["WAYFORK_STORE_DIR": dir.path, "WAYFORK_LOG_DIR": logDir.path]
                )
                #expect(res.exitCode != 2, "Usage failure on \(op.id): \(res.stdout) \(res.stderr)")
                #expect(
                    res.exitCode == 0,
                    "Unexpected failure on \(op.id): \(res.stdout) \(res.stderr)")
            }
        }
    }

    // MARK: 10. Stage 4 Doctor & Probe CLI Contract

    @Test func standaloneDoctorCausesZeroWritesZeroProbesAndPrintsExactEnvelope() throws {
        final class CallLog: @unchecked Sendable {
            private let lock = NSLock()
            var methods: [ControlMethod] = []
            func append(_ method: ControlMethod) {
                lock.lock()
                methods.append(method)
                lock.unlock()
            }
        }

        let officeID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let listID = UUID(uuidString: "00000000-0000-4000-8000-000000000021")!
        let office = Tunnel(
            id: officeID,
            name: "Office",
            isEnabled: false,
            slot: 1,
            kind: .openVPN(
                OpenVPNMeta(
                    remotes: [Remote(host: "vpn.example.net", port: 1194, proto: "udp")],
                    needsCredentials: false,
                    needsKeyPassphrase: false,
                    configHash: "h1"
                ))
        )
        let rule = Rule(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000101")!,
            pattern: "jira.example.com",
            match: .exact,
            listID: listID
        )
        let store = Store(
            tunnels: [office],
            rules: [rule],
            lists: [RuleList(id: listID, name: "Work", target: .exit(.tunnel(officeID)))]
        )
        let status = RuntimeStatus(engine: .running(since: Date()), planHash: "plan-a")

        let log = CallLog()
        let sock = tempSocketPath()
        let server = ControlServer(path: sock) { req in
            log.append(req.method)
            switch req.method {
            case .capabilities:
                return ControlWire.encodeResult(
                    ControlCapabilities.build(
                        appVersion: WayforkCore.version,
                        appBundlePath: "/Applications/Wayfork.app",
                        helperVersion: WayforkCore.version,
                        helperState: "enabled"
                    ))
            case .doctor:
                let caps = ControlCapabilities.build(
                    appVersion: WayforkCore.version,
                    appBundlePath: "/Applications/Wayfork.app",
                    helperVersion: WayforkCore.version,
                    helperState: "enabled"
                )
                let reply = try! ControlDoctor.evaluate(
                    ControlDoctorInput(
                        target: req.params.target ?? "",
                        process: req.params.process,
                        network: req.params.network,
                        afterChange: req.params.afterChange,
                        offline: false,
                        store: store,
                        desiredOn: true,
                        configuredPlanHash: "plan-a",
                        status: status,
                        supportedOps: Set(caps.supportedOps)
                    ))
                return ControlWire.encodeResult(reply)
            case .probe:
                return ControlWire.encodeResult([
                    "schemaVersion": ControlJSONValue.int(1),
                    "ok": .bool(true),
                    "code": .string("OK"),
                    "host": .string(req.params.host ?? ""),
                    "forcedExit": .string("Direct"),
                    "reachable": .bool(true),
                    "milliseconds": .int(31),
                    "evidenceKind": .string("forced_probe"),
                    "provesOriginalRoute": .bool(false),
                ])
            default:
                return .failure(ControlError(.badRequest, "unexpected call"))
            }
        }
        try server.start()
        defer { server.stop() }

        let docRes = try runCLI(
            ["doctor", "jira.example.com", "--network", "tcp", "--json"], socketPath: sock)
        #expect(docRes.exitCode == 0)
        #expect(docRes.json?["schemaVersion"] as? Int == 1)
        #expect(docRes.json?["ok"] as? Bool == true)
        #expect(docRes.json?["code"] as? String == "TUNNEL_DISABLED")
        #expect(docRes.json?["target"] as? String == "jira.example.com")
        #expect(docRes.json?["planSync"] as? String == "in_sync")
        let configured = try #require(docRes.json?["configured"] as? [String: Any])
        #expect(configured["skipReason"] as? String == "tunnelDisabled")
        let effective = try #require(docRes.json?["effective"] as? [String: Any])
        #expect(effective["exit"] as? String == "Direct")
        #expect(effective["reason"] as? String == "configured_exit_skipped")
        let sim = try #require(docRes.json?["simulation"] as? [String: Any])
        #expect(sim["intendedRuleWins"] as? Bool == true)
        #expect(sim["enabledRulesUsingExit"] as? Int == 1)
        let next = try #require(docRes.json?["next"] as? [String: Any])
        #expect(next["kind"] as? String == "command")
        let nextArgv = try #require(next["argv"] as? [String])
        #expect(
            nextArgv.prefix(4) == [
                "wayforkctl", "tunnels", "enable", officeID.uuidString.lowercased(),
            ])

        // Assert ZERO writes and ZERO probe RPCs during standalone doctor call.
        #expect(log.methods == [.doctor])

        // Explicit probe negotiates capabilities first and returns forced_probe envelope.
        let probeRes = try runCLI(
            ["probe", "jira.example.com", "--via", "direct", "--json"], socketPath: sock)
        #expect(probeRes.exitCode == 0)
        #expect(probeRes.json?["evidenceKind"] as? String == "forced_probe")
        #expect(probeRes.json?["provesOriginalRoute"] as? Bool == false)
        #expect(probeRes.json?["forcedExit"] as? String == "Direct")
        #expect(log.methods == [.doctor, .capabilities, .probe])

        // Offline doctor reads store.json with zero socket calls and planSync="offline".
        let offlineDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "wf-ac-doc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: offlineDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: offlineDir) }
        try StoreCodec.encode(store).write(
            to: offlineDir.appendingPathComponent(StoreRepository.fileName))
        let countBeforeOffline = log.methods.count
        let offlineRes = try runCLI(
            ["doctor", "jira.example.com", "--network", "tcp", "--offline", "--json"],
            socketPath: sock,
            env: ["WAYFORK_STORE_DIR": offlineDir.path]
        )
        #expect(offlineRes.exitCode == 0)
        #expect(offlineRes.json?["planSync"] as? String == "offline")
        #expect(offlineRes.json?["runtimeVerified"] as? Bool == false)
        #expect(offlineRes.json?["code"] as? String == "TUNNEL_DISABLED")
        #expect(log.methods.count == countBeforeOffline)
    }
}
