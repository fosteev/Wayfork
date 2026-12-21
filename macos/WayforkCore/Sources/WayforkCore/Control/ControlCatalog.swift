import Foundation

/// Machine-readable F25 operation catalog (docs/design/09-wayforkctl.md § 1).
/// Embedded directly in `WayforkCore` so `wayforkctl` stays a single standalone binary;
/// tests verify canonical equality with `fixtures/wayforkctl/catalog.json`.
public struct ControlCatalog: Codable, Sendable, Hashable {
    public static let currentSchemaVersion = 1
    public static let currentCatalogVersion = "2026.12.20-f25"

    public static let shared: ControlCatalog = {
        do {
            return try JSONDecoder().decode(ControlCatalog.self, from: ControlCatalogJSON.data)
        } catch {
            fatalError("Invalid embedded ControlCatalogJSON: \(error)")
        }
    }()

    public var schemaVersion: Int
    public var catalogVersion: String
    public var operations: [ControlOperationSpec]

    public init(
        schemaVersion: Int = ControlCatalog.currentSchemaVersion,
        catalogVersion: String = ControlCatalog.currentCatalogVersion,
        operations: [ControlOperationSpec]
    ) {
        self.schemaVersion = schemaVersion
        self.catalogVersion = catalogVersion
        self.operations = operations
    }

    /// Finds an operation by ID (`FC-022`), method (`tunnels.enable`), legacy method
    /// (`rules.list`), command path (`tunnels enable`), or inventory ID (`FC-027`).
    public func operation(matching query: String) -> ControlOperationSpec? {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        if let exactID = operations.first(where: { $0.id.lowercased() == normalized }) {
            return exactID
        }
        if let exactMethod = operations.first(where: { $0.method.lowercased() == normalized }) {
            return exactMethod
        }
        if let exactLegacy = operations.first(where: {
            $0.legacyMethod?.lowercased() == normalized
        }) {
            return exactLegacy
        }
        let tokens = normalized.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if let exactCLI = operations.first(where: { op in
            op.cli.command.map { $0.lowercased() } == tokens
                || (op.cli.legacyCommands ?? []).contains(where: { cmd in
                    cmd.map { $0.lowercased() } == tokens
                })
        }) {
            return exactCLI
        }
        return operations.first { op in
            op.inventoryIds.contains { $0.lowercased() == normalized }
        }
    }

    public func operation(forCommandTokens tokens: [String]) -> (
        operation: ControlOperationSpec, matchedCount: Int, isLegacy: Bool
    )? {
        let lowered = tokens.map { $0.lowercased() }
        var best: (operation: ControlOperationSpec, matchedCount: Int, isLegacy: Bool)?
        for op in operations {
            let cmd = op.cli.command.map { $0.lowercased() }
            if !cmd.isEmpty, lowered.count >= cmd.count, Array(lowered.prefix(cmd.count)) == cmd {
                if best == nil || cmd.count > best!.matchedCount {
                    best = (op, cmd.count, false)
                }
            }
            for legacy in op.cli.legacyCommands ?? [] {
                let leg = legacy.map { $0.lowercased() }
                if !leg.isEmpty, lowered.count >= leg.count,
                    Array(lowered.prefix(leg.count)) == leg
                {
                    if best == nil || leg.count > best!.matchedCount {
                        best = (op, leg.count, true)
                    }
                }
            }
        }
        return best
    }

    public func compactIndex(
        cliVersion: String,
        cliPath: String,
        platform: String = "macos"
    ) -> ControlHelpIndexReply {
        ControlHelpIndexReply(
            schemaVersion: schemaVersion,
            ok: true,
            code: "OK",
            catalogVersion: catalogVersion,
            cliVersion: cliVersion,
            cliPath: cliPath,
            platform: platform,
            operations: operations.map { op in
                ControlCompactOperationSummary(
                    id: op.id,
                    inventoryIds: op.inventoryIds,
                    family: op.family,
                    method: op.method,
                    legacyMethod: op.legacyMethod,
                    cli: op.cli,
                    risk: op.risk,
                    platforms: op.platforms,
                    summary: op.summary
                )
            }
        )
    }

    public func operationHelp(
        _ operation: ControlOperationSpec,
        cliVersion: String,
        cliPath: String,
        platform: String = "macos"
    ) -> ControlHelpOperationReply {
        ControlHelpOperationReply(
            schemaVersion: schemaVersion,
            ok: true,
            code: "OK",
            catalogVersion: catalogVersion,
            cliVersion: cliVersion,
            cliPath: cliPath,
            platform: platform,
            operation: operation
        )
    }

    public func renderTextHelp(cliVersion: String) -> String {
        let count = operations.count
        let header = """
            Can't reach a host?   wayforkctl doctor HOST --json
            Check a specific app  wayforkctl doctor HOST --process PATH --network tcp --json
            List capabilities     wayforkctl help --json
            Inspect one operation wayforkctl help tunnels.enable --json

            doctor reads local state. Follow next only within the user's authorization.
            Verify the original request and your own connection before confirming any change.
            """
        let body = """

            Catalog: \(catalogVersion) (\(count) operations, CLI \(cliVersion))

            Inspection (safe; works offline for help, logs, and --offline reads):
              wayforkctl capabilities --json
              wayforkctl status [--json]
              wayforkctl failed [--json]
              wayforkctl rules [--via EXIT] [--offline] [--limit N] [--cursor C] [--json]
              wayforkctl lists [--offline] [--limit N] [--cursor C] [--json]
              wayforkctl logs [--source S]... [--level L] [--grep T]... [--since D] [--tail N] [--json] [--raw]

            Routing (needs running app; reverted unless confirmed):
              wayforkctl rules add <pattern> [--list LIST] [--via EXIT] [--network tcp|udp]
                    [--confirm-within S] [--dry-run] [--json]
              wayforkctl rules remove <pattern|id> [--confirm-within S] [--dry-run] [--json]
              wayforkctl lists set <list> --via <exit|default> [--confirm-within S] [--dry-run] [--json]
              Use `--` before positional names or patterns starting with `-`.

            Tunnel management & recovery:
              wayforkctl reconnect <tunnel> [--json]
              wayforkctl tunnels enable <id> --if-state <stateRef> [--dry-run] [--wait 20s] [--json]
              wayforkctl confirm [--json]
              wayforkctl revert [--json]
              wayforkctl log-level <error|warning|info|debug> [--confirm-within S] [--json]
              Check `wayforkctl capabilities --json` to see live support in the running app.

            Developer mode (offline):
              wayforkctl plan --bundle <Wayfork.app> ...

            For assistants:
              Never pass `--confirm-within 0` on F25 writes, never quit or restart Wayfork, and
              verify your own connectivity before calling `confirm`. Configured server addresses
              in logs/errors/status are redacted as `server-N` unless `--raw` on `logs`.

            Exit codes: 0 ok, 1 operational/capability refusal, 2 usage/validation error, 3 app not running.
            """
        return header + "\n" + body
    }

    public func renderOperationTextHelp(_ op: ControlOperationSpec) -> String {
        var lines: [String] = []
        lines.append("\(op.method) (\(op.id)) [\(op.family)] risk=\(op.risk)")
        lines.append("Summary: \(op.summary)")
        let cmd = (["wayforkctl"] + op.cli.command).joined(separator: " ")
        lines.append("Command: \(cmd)")
        if !op.cli.positionals.isEmpty {
            let pos = op.cli.positionals.map { p in
                p.required ? "<\(p.name):\(p.type)>" : "[\(p.name):\(p.type)]"
            }.joined(separator: " ")
            lines.append("Positionals: \(pos)")
        }
        if !op.cli.flags.isEmpty {
            lines.append("Flags: \(op.cli.flags.joined(separator: ", "))")
        }
        lines.append("Platforms: \(op.platforms.joined(separator: ", "))")
        lines.append(
            "Prerequisites: \(op.prerequisites.isEmpty ? "none" : op.prerequisites.joined(separator: ", "))"
        )
        if !op.constraints.isEmpty {
            lines.append("Constraints: \(op.constraints.joined(separator: " "))")
        }
        lines.append("Undo (\(op.undo.type)): \(op.undo.description)")
        if let first = op.examples.first {
            lines.append("Example: \(first.argv.joined(separator: " "))")
        }
        lines.append("Run `wayforkctl help \(op.method) --json` for the full schema.")
        return lines.joined(separator: "\n")
    }
}

public enum ControlJSONValue: Codable, Sendable, Hashable {
    case string(String)
    case int(Int)
    case bool(Bool)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int.self) {
            self = .int(int)
        } else {
            self = .string(try container.decode(String.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        }
    }
}

public struct ControlPositionalSpec: Codable, Sendable, Hashable {
    public var name: String
    public var type: String
    public var required: Bool
    public var variadic: Bool?

    public init(name: String, type: String, required: Bool, variadic: Bool? = nil) {
        self.name = name
        self.type = type
        self.required = required
        self.variadic = variadic
    }
}

public struct ControlCLISpec: Codable, Sendable, Hashable {
    public var command: [String]
    public var legacyCommands: [[String]]?
    public var positionals: [ControlPositionalSpec]
    public var flags: [String]

    public init(
        command: [String],
        legacyCommands: [[String]]? = nil,
        positionals: [ControlPositionalSpec] = [],
        flags: [String] = []
    ) {
        self.command = command
        self.legacyCommands = legacyCommands
        self.positionals = positionals
        self.flags = flags
    }
}

public struct ControlArgumentSpec: Codable, Sendable, Hashable {
    public var name: String
    public var location: String
    public var type: String
    public var required: Bool
    public var requiredForWrite: Bool?
    public var repeatable: Bool?
    public var defaultValue: ControlJSONValue?
    public var min: Int?
    public var max: Int?
    public var maxDuration: String?
    public var allowedValues: [String]?
    public var note: String?

    private enum CodingKeys: String, CodingKey {
        case name
        case location = "in"
        case type
        case required
        case requiredForWrite
        case repeatable
        case defaultValue = "default"
        case min
        case max
        case maxDuration
        case allowedValues
        case note
    }

    public init(
        name: String,
        location: String,
        type: String,
        required: Bool,
        requiredForWrite: Bool? = nil,
        repeatable: Bool? = nil,
        defaultValue: ControlJSONValue? = nil,
        min: Int? = nil,
        max: Int? = nil,
        maxDuration: String? = nil,
        allowedValues: [String]? = nil,
        note: String? = nil
    ) {
        self.name = name
        self.location = location
        self.type = type
        self.required = required
        self.requiredForWrite = requiredForWrite
        self.repeatable = repeatable
        self.defaultValue = defaultValue
        self.min = min
        self.max = max
        self.maxDuration = maxDuration
        self.allowedValues = allowedValues
        self.note = note
    }
}

public struct ControlEffectsSpec: Codable, Sendable, Hashable {
    public var mutatesStore: Bool
    public var mayRestartEngine: Bool
    public var guardedRollback: Bool
    public var defaultRollbackSeconds: Int?

    public init(
        mutatesStore: Bool = false,
        mayRestartEngine: Bool = false,
        guardedRollback: Bool = false,
        defaultRollbackSeconds: Int? = nil
    ) {
        self.mutatesStore = mutatesStore
        self.mayRestartEngine = mayRestartEngine
        self.guardedRollback = guardedRollback
        self.defaultRollbackSeconds = defaultRollbackSeconds
    }
}

public struct ControlUndoSpec: Codable, Sendable, Hashable {
    public var type: String
    public var description: String
    public var command: [String]?

    public init(type: String, description: String, command: [String]? = nil) {
        self.type = type
        self.description = description
        self.command = command
    }
}

public struct ControlExampleSpec: Codable, Sendable, Hashable {
    public var description: String
    public var argv: [String]

    public init(description: String, argv: [String]) {
        self.description = description
        self.argv = argv
    }
}

public struct ControlOperationSpec: Codable, Sendable, Hashable {
    public var id: String
    public var inventoryIds: [String]
    public var method: String
    public var legacyMethod: String?
    public var family: String
    public var summary: String
    public var cli: ControlCLISpec
    public var arguments: [ControlArgumentSpec]
    public var constraints: [String]
    public var prerequisites: [String]
    public var capabilitiesRequired: [String]
    public var platforms: [String]
    public var risk: String
    public var effects: ControlEffectsSpec
    public var permissionScope: String
    public var resultCodes: [String]
    public var errorRecovery: [String: String]
    public var verification: [String]
    public var undo: ControlUndoSpec
    public var examples: [ControlExampleSpec]

    public init(
        id: String,
        inventoryIds: [String]? = nil,
        method: String,
        legacyMethod: String? = nil,
        family: String,
        summary: String,
        cli: ControlCLISpec,
        arguments: [ControlArgumentSpec],
        constraints: [String] = [],
        prerequisites: [String] = [],
        capabilitiesRequired: [String] = [],
        platforms: [String] = ["macos", "windows"],
        risk: String,
        effects: ControlEffectsSpec = ControlEffectsSpec(),
        permissionScope: String,
        resultCodes: [String],
        errorRecovery: [String: String] = [:],
        verification: [String] = [],
        undo: ControlUndoSpec,
        examples: [ControlExampleSpec]
    ) {
        self.id = id
        self.inventoryIds = inventoryIds ?? [id]
        self.method = method
        self.legacyMethod = legacyMethod
        self.family = family
        self.summary = summary
        self.cli = cli
        self.arguments = arguments
        self.constraints = constraints
        self.prerequisites = prerequisites
        self.capabilitiesRequired = capabilitiesRequired
        self.platforms = platforms
        self.risk = risk
        self.effects = effects
        self.permissionScope = permissionScope
        self.resultCodes = resultCodes
        self.errorRecovery = errorRecovery
        self.verification = verification
        self.undo = undo
        self.examples = examples
    }
}

public struct ControlCompactOperationSummary: Codable, Sendable, Hashable {
    public var id: String
    public var inventoryIds: [String]
    public var family: String
    public var method: String
    public var legacyMethod: String?
    public var cli: ControlCLISpec
    public var risk: String
    public var platforms: [String]
    public var summary: String
}

public struct ControlHelpIndexReply: Codable, Sendable, Hashable {
    public var schemaVersion: Int
    public var ok: Bool
    public var code: String
    public var catalogVersion: String
    public var cliVersion: String
    public var cliPath: String
    public var platform: String
    public var operations: [ControlCompactOperationSummary]
}

public struct ControlHelpOperationReply: Codable, Sendable, Hashable {
    public var schemaVersion: Int
    public var ok: Bool
    public var code: String
    public var catalogVersion: String
    public var cliVersion: String
    public var cliPath: String
    public var platform: String
    public var operation: ControlOperationSpec
}

extension ControlCatalogJSON {
    public static var data: Data {
        Data(base64Encoded: base64, options: .ignoreUnknownCharacters)!
    }
}

public enum ControlArgvBuilder {
    /// Builds typed CLI arguments without shell interpolation, inserting `--` before any
    /// positional that starts with `-`.
    public static func build(
        operation: ControlOperationSpec,
        positionals: [String] = [],
        flags: [(String, String?)] = [],
        includeBinary: Bool = true
    ) -> [String] {
        var argv: [String] = includeBinary ? ["wayforkctl"] : []
        argv.append(contentsOf: operation.cli.command)
        for (name, value) in flags {
            argv.append(name)
            if let value { argv.append(value) }
        }
        if positionals.contains(where: { $0.hasPrefix("-") }) {
            argv.append("--")
        }
        argv.append(contentsOf: positionals)
        return argv
    }
}

public struct ControlValidationError: Error, Sendable, Hashable, CustomStringConvertible {
    public var code: String
    public var message: String
    public var description: String { message }

    public init(code: String = "BAD_REQUEST", _ message: String) {
        self.code = code
        self.message = message
    }
}

public struct ControlValidatedArguments: Sendable, Hashable {
    public var operation: ControlOperationSpec
    public var positionals: [String]
    public var flagValues: [String: [String]]
    public var boolFlags: Set<String>

    public func value(_ flag: String) -> String? { flagValues[flag]?.last }
    public func values(_ flag: String) -> [String] { flagValues[flag] ?? [] }
    public func has(_ flag: String) -> Bool { boolFlags.contains(flag) }
}

public enum ControlArgumentValidator {
    public static func validate(
        fullArgv argv: [String],
        catalog: ControlCatalog = .shared,
        requireWritePreconditions: Bool = false
    ) throws -> ControlValidatedArguments {
        let tokens = argv.first == "wayforkctl" ? Array(argv.dropFirst()) : argv
        guard let match = catalog.operation(forCommandTokens: tokens) else {
            throw ControlValidationError("unknown command")
        }
        return try validate(
            arguments: Array(tokens.dropFirst(match.matchedCount)),
            operation: match.operation,
            requireWritePreconditions: requireWritePreconditions
        )
    }

    public static func validate(
        arguments: [String],
        operation: ControlOperationSpec,
        requireWritePreconditions: Bool = false
    ) throws -> ControlValidatedArguments {
        let flagSpecs = Dictionary(
            uniqueKeysWithValues: operation.arguments.filter { $0.location == "flag" }.map {
                ($0.name, $0)
            })
        let knownFlags = Set(operation.cli.flags).union(flagSpecs.keys)
        var positionals: [String] = []
        var flagValues: [String: [String]] = [:]
        var boolFlags: Set<String> = []
        var endOfOptions = false
        var index = 0

        while index < arguments.count {
            let token = arguments[index]
            index += 1
            if !endOfOptions && token == "--" {
                endOfOptions = true
                continue
            }
            if !endOfOptions && token.hasPrefix("-") {
                let parts = token.split(
                    separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let flag = String(parts[0])
                guard knownFlags.contains(flag) else {
                    throw ControlValidationError("unknown option \(flag)")
                }
                let spec = flagSpecs[flag]
                if spec?.type == "bool" {
                    boolFlags.insert(flag)
                    continue
                }
                if spec?.repeatable != true && flagValues[flag] != nil {
                    throw ControlValidationError("\(flag) may only be given once")
                }
                let rawValue: String
                if parts.count == 2 {
                    rawValue = String(parts[1])
                } else {
                    guard index < arguments.count else {
                        throw ControlValidationError("\(flag) requires a value")
                    }
                    rawValue = arguments[index]
                    index += 1
                }
                try validateValue(rawValue, spec: spec, name: flag, operation: operation)
                flagValues[flag, default: []].append(rawValue)
            } else {
                positionals.append(token)
            }
        }

        try validateCountsAndRequirements(
            positionals: positionals,
            flagValues: flagValues,
            boolFlags: boolFlags,
            flagSpecs: flagSpecs,
            operation: operation,
            requireWritePreconditions: requireWritePreconditions
        )
        return ControlValidatedArguments(
            operation: operation,
            positionals: positionals,
            flagValues: flagValues,
            boolFlags: boolFlags
        )
    }

    private static func validateValue(
        _ raw: String,
        spec: ControlArgumentSpec?,
        name: String,
        operation: ControlOperationSpec
    ) throws {
        guard let spec else { return }
        if name == "--confirm-within" && operation.effects.guardedRollback && raw == "0" {
            throw ControlValidationError(
                "--confirm-within 0 is rejected on F25 guarded writes")
        }
        if let allowed = spec.allowedValues, !allowed.contains(raw) {
            throw ControlValidationError(
                "\(name) must be one of \(allowed.joined(separator: ", "))")
        }
        if spec.type == "int" {
            guard let parsed = Int(raw) else {
                throw ControlValidationError("\(name) must be an integer, got \(raw)")
            }
            if let min = spec.min, parsed < min {
                throw ControlValidationError("\(name) must be >= \(min)")
            }
            if let max = spec.max, parsed > max {
                throw ControlValidationError("\(name) must be <= \(max)")
            }
        }
        if spec.type == "duration", let maxDur = spec.maxDuration {
            guard let secs = parseDurationSeconds(raw), let maxSecs = parseDurationSeconds(maxDur),
                secs >= 0, secs <= maxSecs
            else {
                throw ControlValidationError("\(name) must be a duration <= \(maxDur)")
            }
        }
    }

    private static func validateCountsAndRequirements(
        positionals: [String],
        flagValues: [String: [String]],
        boolFlags: Set<String>,
        flagSpecs: [String: ControlArgumentSpec],
        operation: ControlOperationSpec,
        requireWritePreconditions: Bool
    ) throws {
        let posSpecs = operation.cli.positionals
        let requiredPosCount = posSpecs.filter(\.required).count
        guard positionals.count >= requiredPosCount else {
            let missing = posSpecs[positionals.count].name
            throw ControlValidationError("missing required argument <\(missing)>")
        }
        let allowsVariadic = posSpecs.last?.variadic == true
        if !allowsVariadic && positionals.count > posSpecs.count {
            throw ControlValidationError("unexpected argument \(positionals[posSpecs.count])")
        }
        let isDryRun = boolFlags.contains("--dry-run")
        for (name, spec) in flagSpecs {
            let present = flagValues[name] != nil || boolFlags.contains(name)
            if spec.required && !present {
                throw ControlValidationError("missing required flag \(name)")
            }
            if requireWritePreconditions && !isDryRun && spec.requiredForWrite == true && !present {
                throw ControlValidationError("missing required write precondition \(name)")
            }
        }
    }

    private static func parseDurationSeconds(_ text: String) -> Int? {
        if let s = Int(text) { return s }
        guard text.count >= 2, let value = Int(text.dropLast()) else { return nil }
        switch text.last {
        case "s": return value
        case "m": return value * 60
        case "h": return value * 3600
        default: return nil
        }
    }
}
