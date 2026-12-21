import Foundation
import WayforkCore

func parseGuardedTunnelCommand(
    method: ControlMethod,
    operationName: String,
    arguments: ArraySlice<String>,
    socketPath: String
) throws -> ControlRequest {
    guard let spec = ControlCatalog.shared.operation(matching: operationName) else {
        throw CLIError(
            code: "UNKNOWN_OPERATION",
            message: "missing catalog definition for \(operationName)",
            exitCode: 2
        )
    }
    let validated = try ControlArgumentValidator.validate(
        arguments: Array(arguments),
        operation: spec,
        requireWritePreconditions: false
    )
    let confirmWithin: Int?
    if let rawConfirm = validated.value("--confirm-within") {
        guard let parsed = Int(rawConfirm) else {
            throw Usage(description: "--confirm-within must be an integer, got \(rawConfirm)")
        }
        if parsed == 0 {
            throw ControlValidationError("--confirm-within 0 is rejected on F25 guarded writes")
        }
        confirmWithin = parsed
    } else {
        confirmWithin = nil
    }
    let dryRun = validated.has("--dry-run") ? true : nil
    let ifState = validated.value("--if-state")
    let wait = validated.value("--wait")
    let requestId = validated.value("--request-id")

    let caps = try negotiateCapabilities(socketPath: socketPath)
    guard caps.protocolVersion >= 2,
        caps.supports(operation: operationName),
        caps.supportedWriteFeatures.contains("guarded_changes_v1")
    else {
        throw CLIError(
            code: "CAPABILITY_UNAVAILABLE",
            message: "\(operationName) is not supported by the running app",
            exitCode: 1,
            recovery: "Run `wayforkctl capabilities --json` to inspect live support.",
            writesPerformed: false
        )
    }
    if dryRun != true && caps.hasHelperMismatch {
        throw CLIError(
            code: "VERSION_MISMATCH",
            message:
                "helper version \(caps.helperVersion ?? "unknown") does not match app \(caps.appVersion)",
            exitCode: 1,
            recovery: "Reinstall the Wayfork helper before mutating connectivity.",
            writesPerformed: false
        )
    }
    return ControlRequest(
        method: method,
        params: ControlParams(
            tunnel: validated.positionals[0],
            confirmWithin: confirmWithin,
            dryRun: dryRun,
            ifState: ifState,
            wait: wait,
            requestId: requestId
        )
    )
}

func parseChangesInspectCommand(
    arguments: ArraySlice<String>,
    socketPath: String
) throws -> ControlRequest {
    guard arguments.first == "inspect" else {
        throw Usage(description: "changes inspect [<changeId>] [--request-id <reqId>] [--json]")
    }
    guard let spec = ControlCatalog.shared.operation(matching: "changes.inspect") else {
        throw CLIError(
            code: "UNKNOWN_OPERATION",
            message: "missing catalog definition for changes.inspect",
            exitCode: 2
        )
    }
    let validated = try ControlArgumentValidator.validate(
        arguments: Array(arguments.dropFirst()),
        operation: spec,
        requireWritePreconditions: false
    )
    let caps = try negotiateCapabilities(socketPath: socketPath)
    guard caps.protocolVersion >= 2, caps.supports(operation: "changes.inspect") else {
        throw CLIError(
            code: "CAPABILITY_UNAVAILABLE",
            message: "changes.inspect is not supported by the running app",
            exitCode: 1,
            recovery: "Run `wayforkctl capabilities --json` to inspect live support.",
            writesPerformed: false
        )
    }
    return ControlRequest(
        method: .changesInspect,
        params: ControlParams(
            requestId: validated.value("--request-id"),
            changeId: validated.positionals.first
        )
    )
}

func clientTimeoutSeconds(for request: ControlRequest) -> Int {
    let defaultWait =
        (request.method == .tunnelsEnable || request.method == .tunnelsDisable) ? 20 : 0
    let waitSeconds = parseDurationSeconds(request.params.wait) ?? defaultWait
    return max(30, waitSeconds + 10)
}

private func parseDurationSeconds(_ raw: String?) -> Int? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if let s = Int(trimmed) { return s }
    guard trimmed.count >= 2, let value = Int(trimmed.dropLast()) else { return nil }
    switch trimmed.last {
    case "s": return value
    case "m": return value * 60
    case "h": return value * 3600
    default: return nil
    }
}
