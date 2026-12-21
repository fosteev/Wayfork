import Foundation
import WayforkCore

// F21 commands (docs/design/09-wayforkctl.md): `logs` reads the app's log files, the rest
// talk to the running app over its control socket.

let helpText = """
    usage: wayforkctl <command> [options]

    Read (safe):
      logs [--source S]… [--level L] [--grep T]… [--since D] [--tail N] [--json] [--raw]
            the app's log files, works with the app quit. S: app | daemon | sing-box |
            openvpn | openvpn:<id> | xray | xray:<id>; L: error | warning | info | debug
            (threshold);
            D: 90s | 15m | 2h | 1d | ISO-8601; N: default 100, 0 = all. Configured server
            addresses are replaced by server-N unless --raw (resolved server IPs are not).
      status                     tunnels, groups, rule count, last apply, pending change
      failed                     Can't reach rows and per-exit counters
      rules [--via EXIT]         ordered rules, list membership and pins
      lists [--json]             list bindings, flags, counts and priority

    Change (needs the app; reverted unless confirmed):
      lists set <list> --via EXIT|default [--confirm-within S] [--dry-run]
      rules add <pattern> [--list LIST] [--via EXIT] [--network tcp|udp]
            [--confirm-within S] [--dry-run]
            --list scopes updates; omitted --via inherits the list route and clears a pin.
            --list with --via pins this row. Without --list, --via is required and chooses
            the first explicitly bound list (or creates one), never a follow-default list.
            <pattern>: a domain, an IPv4 address or subnet, or an absolute path ending in
            .app (an app rule). --network narrows an app or IP rule to one transport;
            a domain pattern with --network is a usage error.
      rules remove <pattern|id> [--confirm-within S] [--dry-run]
      log-level <level> [--confirm-within S]
      confirm                    keep the pending change
      revert                     undo the pending change now
      reconnect <tunnel>         restart one tunnel (runtime only, nothing to confirm)

      EXIT / tunnel: a tunnel or group name (case-insensitive) or id, or `direct`.
      --confirm-within S: seconds until an unconfirmed change is undone; default 60,
      10–600, 0 = keep immediately. One pending change at a time.

    Developer mode:
      plan --bundle <Wayfork.app> …   build a daemon plan (docs/design/05-daemon.md)

    For assistants:
      Read with `logs` (narrow it: --source, --level warning, --grep <host>, --since 10m)
      and `failed` before changing anything. Change with the default --confirm-within,
      check that the fix works AND that you can still reach your own API, then run
      `wayforkctl confirm`; if the change cut you off it undoes itself. Never pass
      --confirm-within 0, never quit, restart or turn off Wayfork: your own traffic may go
      through it.

    Exit codes: 0 ok, 1 the app refused, 2 usage error, 3 Wayfork is not running.
    """

struct Usage: Error, CustomStringConvertible {
    var description: String
}

func fail(_ message: String, code: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data("wayforkctl: \(message)\n".utf8))
    exit(code)
}

/// `--name value`, repeated `--name value`, `--flag`, `--` end-of-options and positionals.
struct Arguments {
    var positionals: [String] = []
    private var values: [String: [String]] = [:]
    private var flags: Set<String> = []

    init(_ arguments: ArraySlice<String>, valued: Set<String>, flags known: Set<String>) throws {
        var iterator = arguments.makeIterator()
        var endOfOptions = false
        while let argument = iterator.next() {
            if !endOfOptions && argument == "--" {
                endOfOptions = true
                continue
            }
            if !endOfOptions && valued.contains(argument) {
                guard let value = iterator.next() else {
                    throw Usage(description: "\(argument) needs a value")
                }
                values[argument, default: []].append(value)
            } else if !endOfOptions && known.contains(argument) {
                flags.insert(argument)
            } else if !endOfOptions && argument.hasPrefix("-") {
                throw Usage(description: "unknown option \(argument)")
            } else {
                positionals.append(argument)
            }
        }
    }

    func value(_ name: String) -> String? { values[name]?.last }
    func all(_ name: String) -> [String] { values[name] ?? [] }
    func has(_ flag: String) -> Bool { flags.contains(flag) }

    func int(_ name: String) throws -> Int? {
        guard let text = value(name) else { return nil }
        guard let number = Int(text), number >= 0 else {
            throw Usage(description: "\(name) needs a non-negative number, got \(text)")
        }
        return number
    }
}

// MARK: - logs

func runLogs(_ arguments: ArraySlice<String>) throws {
    let args = try Arguments(
        arguments, valued: ["--source", "--level", "--grep", "--since", "--tail"],
        flags: ["--json", "--raw"])
    guard args.positionals.isEmpty else {
        throw Usage(
            description: "logs takes no arguments: \(args.positionals.joined(separator: " "))")
    }
    var query = LogQuery(sources: args.all("--source"), grep: args.all("--grep"))
    if let level = args.value("--level") {
        guard let parsed = LogLevel(rawValue: level.lowercased()) else {
            throw Usage(description: "--level: error | warning | info | debug")
        }
        query.level = parsed
    }
    if let since = args.value("--since") {
        guard let date = LogQuery.parseSince(since) else {
            throw Usage(description: "--since: 90s | 15m | 2h | 1d | ISO-8601, got \(since)")
        }
        query.since = date
    }
    if let tail = try args.int("--tail") { query.tail = tail }

    let directory = ControlPaths.effectiveLogDirectory()
    var lines = query.run([
        LogArchive.lines(directory: directory, name: "runtime", query: query),
        LogArchive.lines(directory: directory, name: "wayfork", query: query),
    ])

    var redacted = 0
    if !args.has("--raw") {
        let storeURL = ControlPaths.effectiveStoreDirectory().appendingPathComponent(
            StoreRepository.fileName)
        if let data = try? Data(contentsOf: storeURL), let store = try? StoreCodec.decode(data) {
            let redactor = LogRedactor(store: store)
            for index in lines.indices {
                let (message, count) = redactor.redact(lines[index].message)
                lines[index].message = message
                redacted += count
            }
        } else {
            note("cannot read \(storeURL.path): server addresses are not redacted")
        }
    }

    if args.has("--json") {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for line in lines {
            let object: [String: String] = [
                "ts": formatter.string(from: line.ts), "source": line.source,
                "level": line.level.rawValue, "message": line.message,
            ]
            let data = try JSONSerialization.data(
                withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
            FileHandle.standardOutput.write(data + Data("\n".utf8))
        }
    } else {
        let text = lines.map(LogLineFormat.format).joined(separator: "\n")
        if !text.isEmpty { FileHandle.standardOutput.write(Data((text + "\n").utf8)) }
    }
    if lines.isEmpty { note("no matching lines in \(directory.path)") }
    if redacted > 0 { note("\(redacted) server address(es) redacted; --raw keeps them") }
}

private func note(_ message: String) {
    FileHandle.standardError.write(Data("# \(message)\n".utf8))
}

// MARK: - Control socket

func runControl(_ command: String, _ arguments: ArraySlice<String>) throws {
    let socketPath = ControlPaths.effectiveSocket().path
    var wrapEnvelope = false
    var pagination: PaginationOptions?
    var legacyListsJSON = false
    let request: ControlRequest

    switch command {
    case "doctor":
        let args = try Arguments(
            arguments,
            valued: ["--process", "--network", "--after-change"],
            flags: ["--offline", "--json"])
        guard args.positionals.count == 1 else {
            throw Usage(
                description:
                    "doctor TARGET [--process PATH] [--network tcp|udp] [--after-change CHANGE_ID] [--offline] [--json]"
            )
        }
        var network: RuleNetwork?
        if let rawNet = args.value("--network") {
            guard let parsed = RuleNetwork(rawValue: rawNet.lowercased()) else {
                throw Usage(description: "--network needs tcp or udp, got \(rawNet)")
            }
            network = parsed
        }
        let target = args.positionals[0]
        let process = args.value("--process")
        guard
            RuleTrace.parseDiagnosticQuery(
                target: target, process: process, network: network) != nil
        else {
            if let process, RuleTrace.parseDiagnosticQuery(target: target) != nil {
                throw Usage(description: "invalid --process path: \(process)")
            }
            throw Usage(description: "invalid target \(target) (expected host, IPv4/CIDR, or .app)")
        }
        if args.has("--offline") {
            guard args.value("--after-change") == nil else {
                throw Usage(description: "--after-change cannot be used with --offline")
            }
            try runOfflineDoctor(target: target, process: process, network: network)
            return
        }
        wrapEnvelope = true
        request = ControlRequest(
            method: .doctor,
            params: ControlParams(
                network: network,
                target: target,
                process: process,
                afterChange: args.value("--after-change")))
    case "probe":
        let args = try Arguments(arguments, valued: ["--via"], flags: ["--json"])
        guard args.positionals.count == 1, let via = args.value("--via"), !via.isEmpty else {
            throw Usage(description: "probe HOST --via EXIT [--json]")
        }
        let caps = try negotiateCapabilities(socketPath: socketPath)
        guard caps.supports(operation: "probe") else {
            throw CLIError(
                code: "CAPABILITY_UNAVAILABLE",
                message: "probe is not supported by the running app",
                exitCode: 1,
                recovery: "Run `wayforkctl capabilities --json` to inspect live support.",
                writesPerformed: false
            )
        }
        wrapEnvelope = true
        request = ControlRequest(
            method: .probe,
            params: ControlParams(via: via, host: args.positionals[0]))
    case "status":
        let args = try Arguments(arguments, valued: [], flags: ["--json"])
        guard args.positionals.isEmpty else {
            throw Usage(description: "status takes no arguments")
        }
        wrapEnvelope = args.has("--json")
        request = ControlRequest(method: .status)
    case "failed":
        let args = try Arguments(
            arguments, valued: ["--limit", "--cursor"], flags: ["--json"])
        guard args.positionals.isEmpty || args.positionals == ["list"] else {
            throw Usage(description: "failed [list]")
        }
        wrapEnvelope = args.has("--json") || args.positionals == ["list"]
        request = ControlRequest(method: .failed)
    case "confirm", "revert":
        let args = try Arguments(arguments, valued: [], flags: ["--json"])
        guard args.positionals.count <= 1 else {
            throw Usage(description: "\(command) [changeId]")
        }
        let isJSON = args.has("--json")
        if let changeId = args.positionals.first {
            let caps = try negotiateCapabilities(socketPath: socketPath)
            guard caps.protocolVersion >= 2,
                caps.supports(operation: command),
                caps.supports(operation: "changes.inspect"),
                caps.supportedWriteFeatures.contains("guarded_changes_v1")
            else {
                throw CLIError(
                    code: "CAPABILITY_UNAVAILABLE",
                    message: "\(command) \(changeId) requires F25 guarded changes support",
                    exitCode: 1,
                    recovery: "Use bare `wayforkctl \(command)` for legacy pending changes.",
                    writesPerformed: false
                )
            }
            wrapEnvelope = true
            request = ControlRequest(
                method: command == "confirm" ? .confirm : .revert,
                params: ControlParams(changeId: changeId, protocolVersion: 2))
        } else {
            wrapEnvelope = isJSON
            request = ControlRequest(
                method: command == "confirm" ? .confirm : .revert,
                params: ControlParams(protocolVersion: isJSON ? 2 : nil))
        }
    case "changes":
        wrapEnvelope = true
        request = try parseChangesInspectCommand(arguments: arguments, socketPath: socketPath)
    case "lists":
        let args = try Arguments(
            arguments,
            valued: [
                "--via", "--confirm-within", "--limit", "--cursor", "--if-state", "--wait",
                "--request-id",
            ],
            flags: ["--json", "--dry-run", "--offline"])
        let isInspect = args.positionals.first == "inspect" && args.positionals.count <= 2
        if args.positionals.isEmpty || isInspect {
            let paginated = args.value("--limit") != nil || args.value("--cursor") != nil
            if args.has("--offline") {
                try runOfflineLists(pagination: try PaginationOptions.parse(from: args))
                return
            }
            if paginated { pagination = try PaginationOptions.parse(from: args) }
            legacyListsJSON = args.has("--json") && !paginated && !isInspect
            wrapEnvelope = paginated || (isInspect && args.has("--json"))
            request = ControlRequest(method: .listsList)
        } else {
            guard args.positionals.count == 2, args.positionals[0] == "set",
                let via = args.value("--via")
            else {
                throw Usage(description: "lists set <list name or id> --via <exit|default>")
            }
            wrapEnvelope = args.has("--json")
            request = ControlRequest(
                method: .listsSet,
                params: ControlParams(
                    via: via, confirmWithin: try args.int("--confirm-within"),
                    dryRun: args.has("--dry-run"), list: args.positionals[1],
                    ifState: args.value("--if-state"), wait: args.value("--wait"),
                    requestId: args.value("--request-id")))
        }
    case "rules":
        let parsed = try parseRulesCommand(arguments)
        if let offline = parsed.offline {
            try runOfflineRules(via: offline.via, pagination: offline.pagination)
            return
        }
        request = parsed.request!
        pagination = parsed.pagination
        wrapEnvelope = parsed.wrapEnvelope
    case "log-level":
        let args = try Arguments(
            arguments,
            valued: ["--confirm-within", "--if-state", "--wait", "--request-id"],
            flags: ["--json", "--dry-run"])
        guard args.positionals.count == 1,
            let level = LogLevel(rawValue: args.positionals[0].lowercased())
        else { throw Usage(description: "log-level error | warning | info | debug") }
        wrapEnvelope = args.has("--json")
        request = ControlRequest(
            method: .logLevelSet,
            params: ControlParams(
                level: level, confirmWithin: try args.int("--confirm-within"),
                dryRun: args.has("--dry-run") ? true : nil,
                ifState: args.value("--if-state"), wait: args.value("--wait"),
                requestId: args.value("--request-id")))
    case "reconnect":
        let args = try Arguments(
            arguments, valued: ["--if-state", "--wait", "--request-id"],
            flags: ["--json", "--dry-run"])
        guard args.positionals.count == 1 else {
            throw Usage(description: "reconnect <tunnel name or id>")
        }
        wrapEnvelope = args.has("--json")
        request = ControlRequest(
            method: .reconnect,
            params: ControlParams(
                tunnel: args.positionals[0],
                dryRun: args.has("--dry-run") ? true : nil,
                ifState: args.value("--if-state"), wait: args.value("--wait"),
                requestId: args.value("--request-id")))
    case "tunnels" where arguments.first == "enable":
        wrapEnvelope = true
        request = try parseGuardedTunnelCommand(
            method: .tunnelsEnable, operationName: "tunnels.enable",
            arguments: arguments.dropFirst(), socketPath: socketPath)
    case "tunnels" where arguments.first == "disable":
        wrapEnvelope = true
        request = try parseGuardedTunnelCommand(
            method: .tunnelsDisable, operationName: "tunnels.disable",
            arguments: arguments.dropFirst(), socketPath: socketPath)
    case "tunnels" where arguments.first == "retry":
        let args = try Arguments(
            arguments.dropFirst(), valued: ["--if-state", "--wait", "--request-id"],
            flags: ["--json", "--dry-run"])
        guard args.positionals.count == 1 else {
            throw Usage(description: "tunnels retry <tunnel name or id>")
        }
        wrapEnvelope = true
        request = ControlRequest(
            method: .reconnect,
            params: ControlParams(
                tunnel: args.positionals[0],
                dryRun: args.has("--dry-run") ? true : nil,
                ifState: args.value("--if-state"), wait: args.value("--wait"),
                requestId: args.value("--request-id")))
    default:
        try runCatalogOperation(command: command, arguments: arguments, socketPath: socketPath)
        return
    }

    if isMutatingMethod(request.method) {
        try negotiateBeforeMutation(request: request, socketPath: socketPath)
    }

    let reply: Data
    do {
        let timeoutSeconds = clientTimeoutSeconds(for: request)
        reply = try ControlClient.send(request, path: socketPath, timeout: timeoutSeconds)
    } catch ControlSocketError.notRunning {
        throw CLIError(
            code: "APP_NOT_RUNNING",
            message: ControlSocketError.notRunning.description,
            exitCode: 3,
            writesPerformed: false
        )
    }

    switch try ControlWire.decodeReply(reply) {
    case .success(let result):
        if let pagination, let array = result as? [Any] {
            try paginateAndWrite(items: array, runtimeVerified: true, options: pagination)
        } else if wrapEnvelope && !legacyListsJSON, var dict = result as? [String: Any] {
            if dict["schemaVersion"] == nil {
                dict["schemaVersion"] = ControlCatalog.currentSchemaVersion
            }
            if dict["ok"] == nil { dict["ok"] = true }
            if dict["code"] == nil { dict["code"] = "OK" }
            try writeStdoutJSONObject(dict)
            if dict["ok"] as? Bool == false { exit(1) }
        } else if wrapEnvelope && !legacyListsJSON, let array = result as? [Any] {
            try paginateAndWrite(
                items: array, runtimeVerified: true,
                options: PaginationOptions(limit: 100, offset: 0))
        } else {
            try writeStdoutJSONObject(result)
            if let dict = result as? [String: Any], dict["ok"] as? Bool == false {
                exit(1)
            }
        }
        if request.method == .rulesAdd, let network = request.params.network,
            networkOfAddedRule(result) != network.rawValue
        {
            throw CLIError(
                code: "UNSUPPORTED_PARAMETER",
                message:
                    "the app ignored --network (it predates F23) and the rule covers TCP and UDP; "
                    + "run `wayforkctl revert` and update Wayfork",
                exitCode: 1
            )
        }
    case .failure(let error):
        if [.listsList, .listsSet, .doctor, .probe].contains(request.method),
            error.message.localizedCaseInsensitiveContains("malformed")
                || error.message.localizedCaseInsensitiveContains("unknown method")
        {
            throw CLIError(
                code: "CAPABILITY_UNAVAILABLE",
                message:
                    "this app does not support \(request.method.rawValue); update Wayfork (nothing changed)",
                exitCode: 1,
                writesPerformed: false
            )
        }
        throw CLIError(
            code: error.code.rawValue.uppercased(),
            message: "\(error.code.rawValue): \(error.message)",
            exitCode: 1,
            writesPerformed: false
        )
    }
}

/// `rule.network` of a `rules.add` reply, or nil when the reply has none.
private func networkOfAddedRule(_ result: Any) -> String? {
    guard let reply = result as? [String: Any], let rule = reply["rule"] as? [String: Any]
    else { return nil }
    return rule["network"] as? String
}

private struct ParsedRulesCommand {
    var offline: (via: String?, pagination: PaginationOptions)?
    var request: ControlRequest?
    var pagination: PaginationOptions?
    var wrapEnvelope: Bool
}

private func parseRulesCommand(_ arguments: ArraySlice<String>) throws -> ParsedRulesCommand {
    let args = try Arguments(
        arguments,
        valued: [
            "--via", "--list", "--confirm-within", "--network", "--limit", "--cursor",
            "--if-state", "--wait", "--request-id",
        ],
        flags: ["--dry-run", "--offline", "--json"])
    let confirmWithin = try args.int("--confirm-within")
    let dryRun = args.has("--dry-run") ? true : nil
    let ifState = args.value("--if-state")
    let wait = args.value("--wait")
    let requestId = args.value("--request-id")

    switch args.positionals.first {
    case nil, "inspect":
        guard args.positionals.count <= 2 else {
            throw Usage(description: "rules inspect [filter]")
        }
        guard args.value("--list") == nil else {
            throw Usage(description: "--list applies to rules add only")
        }
        let paginated = args.value("--limit") != nil || args.value("--cursor") != nil
        if args.has("--offline") {
            return ParsedRulesCommand(
                offline: (args.value("--via"), try PaginationOptions.parse(from: args)),
                wrapEnvelope: true)
        }
        let pageOpts = paginated ? try PaginationOptions.parse(from: args) : nil
        return ParsedRulesCommand(
            request: ControlRequest(
                method: .rulesList, params: ControlParams(via: args.value("--via"))),
            pagination: pageOpts,
            wrapEnvelope: args.has("--json") || paginated)
    case "add":
        guard args.positionals.count == 2, args.value("--via") != nil || args.value("--list") != nil
        else {
            throw Usage(
                description: "rules add <pattern> --list <list> [--via <exit>] [--network tcp|udp]")
        }
        var network: RuleNetwork?
        if let text = args.value("--network") {
            guard let parsed = RuleNetwork(rawValue: text.lowercased()) else {
                throw Usage(description: "--network needs tcp or udp, got \(text)")
            }
            let match = RulePattern.inferControlMatch(args.positionals[1])
            guard match == .app || match == .ip else {
                throw Usage(
                    description:
                        "--network applies to app and IP rules only; \(args.positionals[1]) is a domain pattern"
                )
            }
            network = parsed
        }
        return ParsedRulesCommand(
            request: ControlRequest(
                method: .rulesAdd,
                params: ControlParams(
                    pattern: args.positionals[1], via: args.value("--via"),
                    confirmWithin: confirmWithin, dryRun: dryRun, network: network,
                    list: args.value("--list"), ifState: ifState, wait: wait, requestId: requestId)),
            wrapEnvelope: args.has("--json"))
    case "remove":
        guard args.value("--list") == nil else {
            throw Usage(description: "--list applies to rules add only; remove by rule id")
        }
        guard args.positionals.count == 2 else {
            throw Usage(description: "rules remove <pattern|id>")
        }
        return ParsedRulesCommand(
            request: ControlRequest(
                method: .rulesRemove,
                params: ControlParams(
                    pattern: args.positionals[1], confirmWithin: confirmWithin, dryRun: dryRun,
                    ifState: ifState, wait: wait, requestId: requestId)),
            wrapEnvelope: args.has("--json"))
    case let other?:
        throw Usage(description: "rules: unknown subcommand \(other) (add | remove)")
    }
}

private func isMutatingMethod(_ method: ControlMethod) -> Bool {
    switch method {
    case .listsSet, .rulesAdd, .rulesRemove, .logLevelSet, .reconnect: true
    default: false
    }
}

private func negotiateBeforeMutation(request: ControlRequest, socketPath: String) throws {
    let caps = try negotiateCapabilities(socketPath: socketPath)
    let opMethod = ControlRegistry.catalogMethod(for: request.method)
    guard caps.supports(operation: opMethod) else {
        throw CLIError(
            code: "CAPABILITY_UNAVAILABLE",
            message: "\(opMethod) is not supported by the running app",
            exitCode: 1,
            writesPerformed: false
        )
    }
    if request.method == .rulesAdd && request.params.list != nil
        && !caps.supportedWriteFeatures.contains("lists")
    {
        throw CLIError(
            code: "UNSUPPORTED_PARAMETER",
            message:
                "this app does not support rule lists (--list); update Wayfork (nothing changed)",
            exitCode: 1,
            writesPerformed: false
        )
    }
    if request.method == .rulesAdd && request.params.network != nil
        && !caps.supportedWriteFeatures.contains("networkScope")
    {
        throw CLIError(
            code: "UNSUPPORTED_PARAMETER",
            message:
                "this app does not support --network scoping; update Wayfork (nothing changed)",
            exitCode: 1,
            writesPerformed: false
        )
    }
    if request.params.ifState != nil || request.params.wait != nil
        || request.params.requestId != nil
    {
        if caps.protocolVersion < 2 || !caps.supports(operation: "changes.inspect") {
            throw CLIError(
                code: "UNSUPPORTED_PARAMETER",
                message: "this app does not support F25 guarded write modifiers yet",
                exitCode: 1,
                writesPerformed: false
            )
        }
    }
    if request.method == .reconnect && caps.hasHelperMismatch {
        throw CLIError(
            code: "VERSION_MISMATCH",
            message:
                "helper version \(caps.helperVersion ?? "unknown") does not match app \(caps.appVersion)",
            exitCode: 1,
            recovery: "Reinstall the Wayfork helper before retrying connections.",
            writesPerformed: false
        )
    }
}

private func runCatalogOperation(
    command: String,
    arguments: ArraySlice<String>,
    socketPath: String
) throws {
    let fullArgv = [command] + Array(arguments)
    guard let match = ControlCatalog.shared.operation(forCommandTokens: fullArgv) else {
        throw Usage(description: "unknown command \(command); see wayforkctl help")
    }
    let validated = try ControlArgumentValidator.validate(
        arguments: Array(fullArgv.dropFirst(match.matchedCount)),
        operation: match.operation
    )
    let caps = try negotiateCapabilities(socketPath: socketPath)
    if caps.hasHelperMismatch && ["C", "D", "O"].contains(validated.operation.risk) {
        throw CLIError(
            code: "VERSION_MISMATCH",
            message:
                "helper version \(caps.helperVersion ?? "unknown") does not match app \(caps.appVersion)",
            exitCode: 1,
            recovery: "Reinstall the Wayfork helper before mutating connectivity.",
            writesPerformed: false
        )
    }
    guard caps.supports(operation: validated.operation.method) else {
        throw CLIError(
            code: "CAPABILITY_UNAVAILABLE",
            message: "\(validated.operation.method) is not supported by the running app",
            exitCode: 1,
            recovery: "Run `wayforkctl capabilities --json` to inspect live support.",
            writesPerformed: false
        )
    }
    throw CLIError(
        code: "NOT_IMPLEMENTED_YET",
        message: "\(validated.operation.method) is not implemented in this CLI build",
        exitCode: 1,
        writesPerformed: false
    )
}
