import Foundation
import WayforkCore

struct CLIError: Error {
    var code: String
    var message: String
    var exitCode: Int32
    var detail: String?
    var recovery: String?
    var writesPerformed: Bool?

    init(
        code: String,
        message: String,
        exitCode: Int32 = 1,
        detail: String? = nil,
        recovery: String? = nil,
        writesPerformed: Bool? = nil
    ) {
        self.code = code
        self.message = message
        self.exitCode = exitCode
        self.detail = detail
        self.recovery = recovery
        self.writesPerformed = writesPerformed
    }
}

func currentCLIPath() -> String {
    if let override = ProcessInfo.processInfo.environment["WAYFORK_CLI_PATH"],
        !override.isEmpty
    {
        return override
    }
    return CommandLine.arguments.first ?? "wayforkctl"
}

func redactIfPossible(_ text: String) -> String {
    let storeURL = ControlPaths.effectiveStoreDirectory().appendingPathComponent(
        StoreRepository.fileName)
    guard let data = try? Data(contentsOf: storeURL),
        let store = try? StoreCodec.decode(data)
    else { return text }
    return LogRedactor(store: store).redact(text).0
}

func writeStdoutJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(value)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

func writeStdoutJSONObject(_ object: Any) throws {
    let data = try JSONSerialization.data(
        withJSONObject: object,
        options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

func emitErrorAndExit(_ error: CLIError, jsonMode: Bool) -> Never {
    let safeMessage = redactIfPossible(error.message)
    if jsonMode {
        let envelope = ControlErrorEnvelope(
            code: error.code,
            message: safeMessage,
            detail: error.detail.map(redactIfPossible),
            recovery: error.recovery,
            writesPerformed: error.writesPerformed
        )
        try? writeStdoutJSON(envelope)
    } else {
        FileHandle.standardError.write(Data("wayforkctl: \(safeMessage)\n".utf8))
    }
    exit(error.exitCode)
}

func runHelp(_ arguments: ArraySlice<String>) throws {
    let args = try Arguments(arguments, valued: [], flags: ["--json"])
    let catalog = ControlCatalog.shared
    if args.positionals.isEmpty {
        if args.has("--json") {
            let index = catalog.compactIndex(
                cliVersion: WayforkCore.version,
                cliPath: currentCLIPath(),
                platform: "macos"
            )
            try writeStdoutJSON(index)
        } else {
            let text = catalog.renderTextHelp(cliVersion: WayforkCore.version)
            FileHandle.standardOutput.write(Data((text + "\n").utf8))
        }
        return
    }
    let query = args.positionals.joined(separator: " ")
    guard let op = catalog.operation(matching: query) else {
        throw CLIError(
            code: "UNKNOWN_OPERATION",
            message: "unknown operation \(query)",
            exitCode: 2
        )
    }
    if args.has("--json") {
        let detail = catalog.operationHelp(
            op,
            cliVersion: WayforkCore.version,
            cliPath: currentCLIPath(),
            platform: "macos"
        )
        try writeStdoutJSON(detail)
    } else {
        let text = catalog.renderOperationTextHelp(op)
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }
}

func runCapabilities(_ arguments: ArraySlice<String>) throws {
    let args = try Arguments(arguments, valued: [], flags: ["--json"])
    guard args.positionals.isEmpty else {
        throw CLIError(
            code: "BAD_REQUEST",
            message: "capabilities takes no arguments",
            exitCode: 2
        )
    }
    let reply = try negotiateCapabilities(socketPath: ControlPaths.effectiveSocket().path)
    try writeStdoutJSON(reply)
}

func negotiateCapabilities(socketPath: String) throws -> ControlCapabilitiesReply {
    let request = ControlRequest(
        method: .capabilities,
        params: ControlParams(
            cliVersion: WayforkCore.version,
            cliPath: currentCLIPath(),
            catalogVersion: ControlCatalog.shared.catalogVersion
        )
    )
    let rawReply: Data
    do {
        rawReply = try ControlClient.send(request, path: socketPath)
    } catch ControlSocketError.notRunning {
        throw CLIError(
            code: "APP_NOT_RUNNING",
            message: ControlSocketError.notRunning.description,
            exitCode: 3,
            writesPerformed: false
        )
    }

    let decoded = try ControlWire.decodeReply(rawReply)
    switch decoded {
    case .success(let result):
        let data = try JSONSerialization.data(withJSONObject: result)
        return try JSONDecoder().decode(ControlCapabilitiesReply.self, from: data)
    case .failure(let error):
        guard error.code == .badRequest else {
            throw CLIError(
                code: error.code.rawValue.uppercased(),
                message: error.message,
                exitCode: 1,
                writesPerformed: false
            )
        }
        return try synthesizeLegacyCapabilities(socketPath: socketPath)
    }
}

private func synthesizeLegacyCapabilities(socketPath: String) throws -> ControlCapabilitiesReply {
    let listsSupported: Bool
    if let probe = try? ControlClient.send(ControlRequest(method: .listsList), path: socketPath),
        case .success = try? ControlWire.decodeReply(probe)
    {
        listsSupported = true
    } else {
        listsSupported = false
    }

    var supported: Set<String> = [
        "help", "logs", "status", "failed.list", "rules.inspect", "rules.add", "rules.remove",
        "log-level", "confirm", "revert", "tunnels.retry",
    ]
    if listsSupported {
        supported.insert("lists.inspect")
        supported.insert("lists.set")
    }

    let catalog = ControlCatalog.shared
    var supportedOps: [String] = []
    var unavailableOps: [ControlUnavailableOperation] = []
    for op in catalog.operations {
        if supported.contains(op.method) && op.platforms.contains("macos") {
            supportedOps.append(op.method)
        } else if !op.platforms.contains("macos") {
            unavailableOps.append(
                ControlUnavailableOperation(
                    op: op.method,
                    reason: "PLATFORM_UNSUPPORTED",
                    detail: "Supported only on \(op.platforms.joined(separator: ", "))."
                ))
        } else {
            unavailableOps.append(
                ControlUnavailableOperation(
                    op: op.method,
                    reason: "CAPABILITY_UNAVAILABLE",
                    detail: "Requires protocolVersion 2; running app supports protocolVersion 1."
                ))
        }
    }

    return ControlCapabilitiesReply(
        schemaVersion: catalog.schemaVersion,
        ok: true,
        code: "OK",
        cliVersion: WayforkCore.version,
        cliPath: currentCLIPath(),
        appVersion: "legacy-f21-f24",
        appBundlePath: "",
        helperVersion: nil,
        helperState: "unknown",
        protocolVersion: 1,
        appProtocolVersion: 1,
        requiredProtocolVersion: 2,
        catalogVersion: catalog.catalogVersion,
        platform: "macos",
        staleCliWarning: nil,
        supportedOps: supportedOps,
        unavailableOps: unavailableOps,
        supportedWriteFeatures: listsSupported ? ["lists"] : []
    )
}
