import Foundation

/// The app's control socket (docs/design/09-wayforkctl.md § Control socket): one
/// newline-terminated JSON request per connection, one reply.
public enum ControlPaths {
    public static let socketName = "control.sock"
    public static let pendingName = "control-pending.json"

    /// `~/Library/Application Support/Wayfork/control.sock`.
    public static func socket(in directory: URL = StoreRepository.defaultDirectory()) -> URL {
        directory.appendingPathComponent(socketName)
    }

    public static func pending(in directory: URL = StoreRepository.defaultDirectory()) -> URL {
        directory.appendingPathComponent(pendingName)
    }

    public static func effectiveStoreDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let custom = environment["WAYFORK_STORE_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return StoreRepository.defaultDirectory()
    }

    public static func effectiveLogDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let custom = environment["WAYFORK_LOG_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Wayfork", isDirectory: true)
    }

    /// Resolves the control socket for `wayforkctl`. When `WAYFORK_CONTROL_SOCKET` is set,
    /// always uses that path and never falls back to the default live socket.
    public static func effectiveSocket(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let custom = environment["WAYFORK_CONTROL_SOCKET"], !custom.isEmpty {
            return URL(fileURLWithPath: custom)
        }
        return socket(in: effectiveStoreDirectory(environment: environment))
    }
}

public enum ControlMethod: String, Codable, Sendable, CaseIterable {
    case capabilities
    case doctor
    case probe
    case status
    case failed
    case listsList = "lists.list"
    case listsSet = "lists.set"
    case rulesList = "rules.list"
    case rulesAdd = "rules.add"
    case rulesRemove = "rules.remove"
    case logLevelSet = "logLevel.set"
    case confirm
    case revert
    case reconnect
    case tunnelsEnable = "tunnels.enable"
    case tunnelsDisable = "tunnels.disable"
    case changesInspect = "changes.inspect"
}

public struct ControlParams: Codable, Sendable, Hashable {
    /// `rules.add`: the pattern as typed. `rules.remove`: a pattern or a rule id.
    public var pattern: String?
    /// `rules.add`, `rules.list`: a tunnel or group name or id, or `direct`.
    public var via: String?
    public var list: String?
    public var level: LogLevel?
    /// `reconnect`: a tunnel name or id.
    public var tunnel: String?
    /// Seconds; nil → `ControlDeadline.defaultSeconds`, 0 → commit immediately.
    public var confirmWithin: Int?
    public var dryRun: Bool?
    /// `rules.add` (F23): narrows an app or IP rule to one transport.
    public var network: RuleNetwork?
    public var cliVersion: String?
    public var cliPath: String?
    public var catalogVersion: String?
    public var limit: Int?
    public var cursor: String?
    public var ifState: String?
    public var wait: String?
    public var requestId: String?
    public var offline: Bool?
    public var target: String?
    public var process: String?
    public var afterChange: String?
    public var host: String?
    public var changeId: String?
    public var protocolVersion: Int?

    public init(
        pattern: String? = nil, via: String? = nil, level: LogLevel? = nil,
        tunnel: String? = nil, confirmWithin: Int? = nil, dryRun: Bool? = nil,
        network: RuleNetwork? = nil, list: String? = nil,
        cliVersion: String? = nil, cliPath: String? = nil, catalogVersion: String? = nil,
        limit: Int? = nil, cursor: String? = nil, ifState: String? = nil,
        wait: String? = nil, requestId: String? = nil, offline: Bool? = nil,
        target: String? = nil, process: String? = nil, afterChange: String? = nil,
        host: String? = nil, changeId: String? = nil, protocolVersion: Int? = nil
    ) {
        self.list = list
        self.network = network
        self.pattern = pattern
        self.via = via
        self.level = level
        self.tunnel = tunnel
        self.confirmWithin = confirmWithin
        self.dryRun = dryRun
        self.cliVersion = cliVersion
        self.cliPath = cliPath
        self.catalogVersion = catalogVersion
        self.limit = limit
        self.cursor = cursor
        self.ifState = ifState
        self.wait = wait
        self.requestId = requestId
        self.offline = offline
        self.target = target
        self.process = process
        self.afterChange = afterChange
        self.host = host
        self.changeId = changeId
        self.protocolVersion = protocolVersion
    }
}

public struct ControlRequest: Codable, Sendable, Hashable {
    public var id: Int
    public var method: ControlMethod
    public var params: ControlParams

    public init(id: Int = 1, method: ControlMethod, params: ControlParams = ControlParams()) {
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct ControlError: Error, Codable, Sendable, Hashable {
    public enum Code: String, Codable, Sendable {
        case badRequest, notFound, invalid, pendingChange, noPendingChange, `internal`
    }

    public var code: Code
    public var message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }
}

public enum ControlDeadline {
    public static let defaultSeconds = 60
    public static let range = 10...600

    /// Nil: commit immediately. Throws `badRequest` outside 0 and `range`.
    public static func seconds(_ requested: Int?) throws -> Int? {
        let seconds = requested ?? defaultSeconds
        if seconds == 0 { return nil }
        guard range.contains(seconds) else {
            throw ControlError(
                .badRequest,
                "confirmWithin must be 0 or \(range.lowerBound)–\(range.upperBound) seconds")
        }
        return seconds
    }

    /// Guarded F25 operations reject `0` and require `10...600` (default `60`).
    public static func guardedSeconds(_ requested: Int?) throws -> Int {
        let seconds = requested ?? defaultSeconds
        if seconds == 0 {
            throw ControlError(
                .badRequest, "--confirm-within 0 is not allowed on guarded operations")
        }
        guard range.contains(seconds) else {
            throw ControlError(
                .badRequest,
                "confirmWithin must be \(range.lowerBound)–\(range.upperBound) seconds")
        }
        return seconds
    }
}

/// Wire encoding. Results are any JSON value, produced by the handler; the CLI prints them
/// as they are, so it never needs their Swift types.
public enum ControlWire {
    public static let maxRequestBytes = 64 * 1024

    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    public static func encodeRequest(_ request: ControlRequest) throws -> Data {
        var data = try encoder().encode(request)
        data.append(0x0A)
        return data
    }

    public static func decodeRequest(_ data: Data) throws -> ControlRequest {
        do {
            return try JSONDecoder().decode(ControlRequest.self, from: data)
        } catch {
            throw ControlError(.badRequest, "malformed request: \(error)")
        }
    }

    /// `{"id":…,"result":…}` or `{"id":…,"error":{…}}`, newline-terminated.
    public static func encodeReply(id: Int, _ reply: Result<Data, ControlError>) -> Data {
        var data = Data("{\"id\":\(id),".utf8)
        switch reply {
        case .success(let result):
            data.append(Data("\"result\":".utf8))
            data.append(result)
        case .failure(let error):
            data.append(Data("\"error\":".utf8))
            data.append((try? encoder().encode(error)) ?? Data("{}".utf8))
        }
        data.append(Data("}\n".utf8))
        return data
    }

    /// The reply's result as a JSON value, or its error.
    public static func decodeReply(_ data: Data) throws -> Result<Any, ControlError> {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ControlError(.internal, "malformed reply")
        }
        if let error = object["error"] {
            let errorData = try JSONSerialization.data(withJSONObject: error)
            return .failure(try JSONDecoder().decode(ControlError.self, from: errorData))
        }
        return .success(object["result"] ?? NSNull())
    }

    public static func encodeResult<T: Encodable>(_ value: T) -> Result<Data, ControlError> {
        do {
            return .success(try encoder().encode(value))
        } catch {
            return .failure(ControlError(.internal, "cannot encode reply: \(error)"))
        }
    }
}

// MARK: - Shared reply payloads

/// A rule as `rules.list` and change replies show it.
public struct ControlRuleInfo: Codable, Sendable, Hashable {
    public var id: UUID
    public var pattern: String
    public var match: RuleMatch
    /// The exit's name, or `direct`.
    public var via: String
    public var listID: UUID?
    public var listName: String?
    public var listPriority: Int?
    public var rowPriority: Int?
    public var pinned: Bool?
    public var listEnabled: Bool?
    public var declaredTarget: RuleListTarget?
    public var listTarget: RuleListTarget?
    public var override: RuleListTarget?
    public var warning: String?
    public var enabled: Bool
    public var note: String?
    /// F23; omitted when the rule covers both transports.
    public var network: RuleNetwork?

    public init(_ rule: Rule, via: String, store: Store? = nil, warning: String? = nil) {
        listID = rule.listID
        pinned = rule.target != nil
        override = rule.target.map(RuleListTarget.exit)
        self.warning = warning
        if let store, let listID = rule.listID, let list = store.list(id: listID) {
            listName = list.name
            listPriority = store.lists.firstIndex { $0.id == listID }
            rowPriority = store.rules(in: listID).firstIndex { $0.id == rule.id }
            listEnabled = list.isEnabled
            listTarget = list.target
            declaredTarget = store.declaredTarget(for: rule)
        }
        network = rule.network
        id = rule.id
        pattern = rule.pattern
        match = rule.match
        self.via = via
        enabled = rule.isEnabled
        note = rule.note
    }
}

public enum ControlChangeState: String, Codable, Sendable, Hashable {
    case accepted
    case applied
    case connected
    case targetVerified = "target_verified"
    case confirmed
    case reverted
    case expired
    case recoveryFailed = "recovery_failed"
    case corruptJournal = "corrupt_journal"
}

/// The change waiting for `confirm` (docs/design/09-wayforkctl.md § Dead-man confirm);
/// also the content of `control-pending.json`.
public struct PendingControlChange: Codable, Sendable, Hashable {
    public var edit: StoreEdit
    public var description: String
    public var deadline: Date
    public var changeId: String?
    public var requestId: String?
    public var state: ControlChangeState
    public var createdAt: Date
    public var appliedAt: Date?
    public var resourceId: UUID?
    public var operation: String?
    public var expectedPlanHash: String?
    public var recoveryError: String?
    public var storeReverted: Bool?

    private enum CodingKeys: String, CodingKey {
        case edit, description, deadline, changeId, requestId, state
        case createdAt, appliedAt, resourceId, operation, expectedPlanHash, recoveryError
        case storeReverted
    }

    public init(
        edit: StoreEdit,
        description: String,
        deadline: Date,
        changeId: String? = nil,
        requestId: String? = nil,
        state: ControlChangeState = .accepted,
        createdAt: Date = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)),
        appliedAt: Date? = nil,
        resourceId: UUID? = nil,
        operation: String? = nil,
        expectedPlanHash: String? = nil,
        recoveryError: String? = nil,
        storeReverted: Bool? = nil
    ) {
        self.edit = edit
        self.description = description
        self.deadline = deadline
        self.changeId = changeId
        self.requestId = requestId
        self.state = state
        self.createdAt = createdAt
        self.appliedAt = appliedAt
        self.resourceId = resourceId
        self.operation = operation
        self.expectedPlanHash = expectedPlanHash
        self.recoveryError = recoveryError
        self.storeReverted = storeReverted
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        edit = try c.decode(StoreEdit.self, forKey: .edit)
        description = try c.decode(String.self, forKey: .description)
        deadline = try c.decode(Date.self, forKey: .deadline)
        changeId = try c.decodeIfPresent(String.self, forKey: .changeId)
        requestId = try c.decodeIfPresent(String.self, forKey: .requestId)
        state = try c.decodeIfPresent(ControlChangeState.self, forKey: .state) ?? .applied
        createdAt =
            try c.decodeIfPresent(Date.self, forKey: .createdAt)
            ?? Date(timeIntervalSince1970: 0)
        appliedAt = try c.decodeIfPresent(Date.self, forKey: .appliedAt)
        resourceId = try c.decodeIfPresent(UUID.self, forKey: .resourceId)
        operation = try c.decodeIfPresent(String.self, forKey: .operation)
        expectedPlanHash = try c.decodeIfPresent(String.self, forKey: .expectedPlanHash)
        recoveryError = try c.decodeIfPresent(String.self, forKey: .recoveryError)
        storeReverted = try c.decodeIfPresent(Bool.self, forKey: .storeReverted)
    }
}

/// What `pending` looks like in replies.
public struct ControlPendingInfo: Codable, Sendable, Hashable {
    public var changeId: String?
    public var state: ControlChangeState?
    public var description: String
    public var deadline: Date
    public var secondsLeft: Int

    public init(_ pending: PendingControlChange, now: Date = Date()) {
        changeId = pending.changeId
        state = pending.state
        description = pending.description
        deadline = pending.deadline
        secondsLeft = max(0, Int(pending.deadline.timeIntervalSince(now).rounded(.up)))
    }
}

public struct ControlChangeReply: Codable, Sendable, Hashable {
    public var change: String
    public var dryRun: Bool
    public var rule: ControlRuleInfo?
    /// The apply the change triggered succeeded. False with Wayfork off, on a dry run, or
    /// when the apply failed (`applyError`).
    public var applied: Bool
    public var applyError: String?
    public var pending: ControlPendingInfo?
    /// Set on `revert` when (part of) the inverse was skipped.
    public var skipped: String?

    public init(
        change: String, dryRun: Bool = false, rule: ControlRuleInfo? = nil,
        applied: Bool = false, applyError: String? = nil, pending: ControlPendingInfo? = nil,
        skipped: String? = nil
    ) {
        self.change = change
        self.dryRun = dryRun
        self.rule = rule
        self.applied = applied
        self.applyError = applyError
        self.pending = pending
        self.skipped = skipped
    }
}

/// Serializes the async durable finalization of a pending change. GUI store edits remain
/// allowed, but confirm and timeout/revert cannot both own the same journal.
public struct ControlResolutionGate: Sendable {
    public enum Action: Sendable { case confirm, revert }
    private var owner: PendingControlChange?
    public private(set) var action: Action?
    public var isBusy: Bool { owner != nil }

    public init() {}

    public mutating func begin(_ action: Action, pending: PendingControlChange) -> Bool {
        guard owner == nil else { return false }
        owner = pending
        self.action = action
        return true
    }

    public func owns(_ pending: PendingControlChange, current: PendingControlChange?) -> Bool {
        owner == pending && current == pending
    }

    public mutating func end(_ pending: PendingControlChange) {
        guard owner == pending else { return }
        owner = nil
        action = nil
    }
}
