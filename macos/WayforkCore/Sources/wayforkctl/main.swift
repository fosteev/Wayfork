import Foundation
import WayforkCore

// wayforkctl — the command line for scripts and coding assistants (F21, F24, F25,
// docs/design/09-wayforkctl.md) and the developer-mode plan builder. Run `wayforkctl help`.

let rawArguments = Array(CommandLine.arguments.dropFirst())
let hasJSONFlag = rawArguments.contains("--json")
guard let command = rawArguments.first else {
    let text = ControlCatalog.shared.renderTextHelp(cliVersion: WayforkCore.version)
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(2)
}

private let legacyCommands: Set<String> = [
    "status", "failed", "lists", "rules", "log-level", "confirm", "revert", "reconnect",
]
let isF25Command =
    command == "capabilities"
    || (command != "logs" && command != "plan" && command != "help" && command != "-h"
        && command != "--help" && !legacyCommands.contains(command))
let jsonErrorMode = command != "logs" && (hasJSONFlag || isF25Command)

do {
    switch command {
    case "help", "-h", "--help":
        try runHelp(rawArguments.dropFirst())
    case "capabilities":
        try runCapabilities(rawArguments.dropFirst())
    case "plan":
        let plan = try buildPlan(rawArguments.dropFirst())
        let data = try JSONCoding.prettyEncoder.encode(plan)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    case "logs":
        try runLogs(rawArguments.dropFirst())
    default:
        try runControl(command, rawArguments.dropFirst())
    }
} catch let cliError as CLIError {
    emitErrorAndExit(cliError, jsonMode: jsonErrorMode)
} catch let validation as ControlValidationError {
    emitErrorAndExit(
        CLIError(
            code: validation.code,
            message: validation.message,
            exitCode: 2,
            writesPerformed: false
        ),
        jsonMode: jsonErrorMode)
} catch let usage as Usage {
    emitErrorAndExit(
        CLIError(
            code: "BAD_REQUEST",
            message: usage.description,
            exitCode: 2,
            writesPerformed: false
        ),
        jsonMode: jsonErrorMode)
} catch {
    emitErrorAndExit(
        CLIError(code: "INTERNAL_ERROR", message: "\(error)", exitCode: 1),
        jsonMode: jsonErrorMode)
}
