import Foundation
import WayforkCore

// The control socket (F21, docs/design/09-wayforkctl.md): `wayforkctl` reads state and makes
// reversible rule changes through the same `update` path as the popover. A change waits
// for `confirm`; unconfirmed, it is undone at its deadline — also after a crash, via
// `control-pending.json`.

extension AppModel {
    // MARK: - Lifecycle

    func startControlServer() {
        // A fresh install has no store directory until the first save.
        try? FileManager.default.createDirectory(
            at: StoreRepository.defaultDirectory(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let path = ControlPaths.socket().path
        let server = ControlServer(path: path) { [weak self] request in
            guard let self else { return .failure(ControlError(.internal, "shutting down")) }
            return await self.handleControl(request)
        }
        do {
            try server.start()
            controlServer = server
        } catch {
            logs.app(.warning, "control socket unavailable: \(error)")
        }
    }

    func stopControlServer() {
        controlServer?.stop()
        controlServer = nil
    }

    // MARK: - Dispatch

    func handleControl(_ request: ControlRequest) async -> Result<Data, ControlError> {
        do {
            switch request.method {
            case .capabilities:
                return ControlWire.encodeResult(controlCapabilities(request.params))
            case .doctor: return try await controlDoctor(request.params)
            case .probe: return try await controlProbe(request.params)
            case .status: return ControlWire.encodeResult(controlStatus())
            case .failed: return ControlWire.encodeResult(controlFailed())
            case .listsList: return ControlWire.encodeResult(controlLists())
            case .listsSet: return try await controlSetList(request.params)
            case .rulesList:
                return ControlWire.encodeResult(try controlRules(via: request.params.via))
            case .rulesAdd: return try await controlAddRule(request.params)
            case .rulesRemove: return try await controlRemoveRule(request.params)
            case .logLevelSet: return try await controlSetLogLevel(request.params)
            case .confirm:
                return .success(
                    try await controlEngine.confirm(
                        changeId: request.params.changeId,
                        protocolVersion: request.params.protocolVersion))
            case .revert:
                return .success(
                    try await controlEngine.revert(
                        changeId: request.params.changeId,
                        protocolVersion: request.params.protocolVersion))
            case .reconnect:
                return ControlWire.encodeResult(
                    try await controlEngine.retryTunnel(request.params))
            case .tunnelsEnable:
                return ControlWire.encodeResult(
                    try await controlEngine.tunnelsEnable(request.params))
            case .tunnelsDisable:
                return ControlWire.encodeResult(
                    try await controlEngine.tunnelsDisable(request.params))
            case .changesInspect:
                return ControlWire.encodeResult(
                    controlEngine.inspectChange(
                        changeId: request.params.changeId,
                        requestId: request.params.requestId))
            }
        } catch let error as ControlError {
            return .failure(error)
        } catch {
            return .failure(ControlError(.internal, "\(error)"))
        }
    }

    // MARK: - Reads

    func controlCapabilities(_ params: ControlParams) -> ControlCapabilitiesReply {
        ControlCapabilities.build(
            cliVersion: params.cliVersion,
            cliPath: params.cliPath,
            appVersion: appVersion,
            appBundlePath: bundlePath,
            helperVersion: daemonInfo?.version,
            helperState: "\(helperState)",
            registeredMethods: Set(ControlMethod.allCases)
        )
    }

    struct ControlStatusReply: Encodable {
        struct TunnelRow: Encodable {
            var id: UUID
            var name: String
            var kind: String
            var enabled: Bool
            var state: String
        }

        struct GroupRow: Encodable {
            var id: UUID
            var name: String
            var members: [String]
            var using: String?
        }

        var on: Bool
        var engine: String
        var tunnels: [TunnelRow]
        var groups: [GroupRow]
        var rules: Int
        var logLevel: LogLevel
        var planHash: String?
        var lastApplyError: String?
        var pending: ControlPendingInfo?
    }

    func controlStatus() -> ControlStatusReply {
        ControlStatusReply(
            on: desiredOn,
            engine: Self.engineText(status?.engine),
            tunnels: store.tunnels.map { tunnel in
                .init(
                    id: tunnel.id, name: tunnel.name, kind: Self.kindText(tunnel.kind),
                    enabled: tunnel.isEnabled,
                    state: missingSecrets.contains(tunnel.id)
                        ? "secret missing" : Self.stateText(tunnelState(tunnel.id)))
            },
            groups: store.groups.map { group in
                .init(
                    id: group.id, name: group.name,
                    members: group.members.map { store.tunnel(id: $0)?.name ?? $0.uuidString },
                    using: activeMember(of: group)?.name)
            },
            rules: store.rules.count,
            logLevel: store.settings.logLevel,
            planHash: status?.planHash,
            lastApplyError: lastApplyError,
            pending: controlEngine.pending.map { ControlPendingInfo($0) })
    }

    struct ControlFailedReply: Encodable {
        struct Row: Encodable {
            var host: String
            var app: String?
            var tries: Int
            var why: String
            var via: String
            var lastSeen: Date
        }

        struct Exit: Encodable {
            var name: String
            var using: String?
            var connections: Int?
            var reached: Int?
            var failed: Int
            var lastFailure: String?
        }

        var since: Date?
        var failed: [Row]
        var exits: [Exit]
    }

    func controlFailed() -> ControlFailedReply {
        ControlFailedReply(
            since: failedSince,
            failed: failedHosts.map { row in
                .init(
                    host: row.host, app: row.processPath, tries: row.count,
                    why: failedReason(row), via: failedVia(row), lastSeen: row.lastSeen)
            },
            exits: exitRows(window: .sinceTurnOn).map { row in
                .init(
                    name: row.name, using: row.usingMember, connections: row.connections,
                    reached: row.reached, failed: row.failed, lastFailure: row.lastFailureText)
            })
    }

    struct ControlListInfo: Encodable {
        var id: UUID
        var name: String
        var target: RuleListTarget
        var via: String
        var enabled: Bool
        var showInMenu: Bool
        var rows: Int
        var priority: Int
        var warning: String?
    }

    func controlLists() -> [ControlListInfo] {
        store.lists.enumerated().map { index, list in
            ControlListInfo(
                id: list.id, name: list.name, target: list.target,
                via: controlExitName(store.resolvedTarget(list.target)), enabled: list.isEnabled,
                showInMenu: list.showInMenu, rows: store.rules(in: list.id).count, priority: index,
                warning: list.isEnabled
                    ? listExitWarning(store.resolvedTarget(list.target)) : "list paused")
        }
    }

    func controlRules(via: String?) throws -> [ControlRuleInfo] {
        let target = try via.map(resolveExit)
        // Keep paused and disabled rows visible, after the active exception tier.
        let ordered = store.lists.flatMap { store.rules(in: $0.id) }
        let exceptions = ordered.filter { rule in
            rule.listID.flatMap { store.list(id: $0)?.isEnabled } == true && rule.isEnabled
                && store.declaredTarget(for: rule) == .exit(.direct)
        }
        let exceptionIDs = Set(exceptions.map(\.id))
        return (exceptions + ordered.filter { !exceptionIDs.contains($0.id) })
            .filter { target == nil || store.target(for: $0) == target }
            .map { rule in
                let list = rule.listID.flatMap { store.list(id: $0) }
                let shadow = ruleIssues[rule.id]?.compactMap { issue -> String? in
                    guard case .shadowed(let id) = issue,
                        let winner = store.rules.first(where: { $0.id == id })
                    else { return nil }
                    let name = winner.listID.flatMap { store.list(id: $0)?.name } ?? "earlier list"
                    return "shadowed by \(name): \(winner.pattern)"
                }.first
                let warning =
                    list?.isEnabled == false
                    ? "list paused"
                    : (!rule.isEnabled
                        ? "row paused" : (listExitWarning(store.target(for: rule)) ?? shadow))
                return ControlRuleInfo(
                    rule, via: controlExitName(store.target(for: rule)), store: store,
                    warning: warning)
            }
    }

    private func controlSetList(_ params: ControlParams) async throws -> Result<Data, ControlError>
    {
        guard let text = params.list, let via = params.via else {
            throw ControlError(.badRequest, "list and via are required")
        }
        let list = try resolveList(text)
        let target: RuleListTarget =
            via.lowercased() == "default"
            ? .everythingElse : .exit(try resolveExit(via))
        guard list.target != target else {
            throw ControlError(.invalid, "list already uses this route")
        }
        return try await commit(
            .setListTarget(id: list.id, from: list.target, to: target),
            description: "route list \(list.name) via \(via)", rule: nil, params: params)
    }

    private func resolveList(_ text: String) throws -> RuleList {
        if let id = UUID(uuidString: text) {
            guard let list = store.list(id: id) else {
                throw ControlError(.notFound, "no list with id \(text)")
            }
            return list
        }
        let matches = store.lists.filter { $0.name.lowercased() == text.lowercased() }
        guard matches.count == 1 else {
            throw ControlError(
                matches.isEmpty ? .notFound : .invalid,
                "list \(text) is missing or ambiguous; use a list id")
        }
        return matches[0]
    }

    // MARK: - Changes

    private func controlAddRule(_ params: ControlParams) async throws -> Result<Data, ControlError>
    {
        guard var input = params.pattern, !input.isEmpty else {
            throw ControlError(.badRequest, "pattern is required")
        }
        guard params.via != nil || params.list != nil else {
            throw ControlError(.badRequest, "--list or --via is required")
        }
        let target = try params.via.map(resolveExit)
        var inferred: RuleMatch?
        if let message = translateFakeIP(&input, match: &inferred) {
            throw ControlError(.invalid, message)
        }
        // F23: an absolute `.app` path is an app rule here (never in the popover); a network
        // narrows app and IP rules only.
        let match = inferred ?? RulePattern.inferControlMatch(input)
        if params.network != nil, !(match == .app || match == .ip) {
            throw ControlError(
                .badRequest,
                "--network applies to app and IP rules only; \(input) is a domain pattern")
        }
        var candidate = store
        let listID: UUID
        if let text = params.list {
            listID = try resolveList(text).id
        } else {
            listID = candidate.ensureList(for: target!)
        }
        let createdList = store.list(id: listID) == nil ? candidate.list(id: listID) : nil
        switch QuickAdd.evaluate(
            input: input, listID: listID, store: candidate, network: params.network, match: match)
        {
        case .invalid(let message):
            throw ControlError(.invalid, message)
        case .add(var rule):
            rule.target = params.list == nil ? nil : target
            return try await commit(
                createdList.map { .batch([.insertList($0), .insertRule(rule, before: nil)]) }
                    ?? .insertRule(rule, before: nil),
                description:
                    "add \(rule.pattern)\(networkSuffix(rule.network)) → \(controlExitName(candidate.target(for: rule)))",
                rule: rule,
                params: params)
        case .update(var rule):
            rule.target = params.list == nil ? nil : target
            guard let current = store.rules.first(where: { $0.id == rule.id }) else {
                throw ControlError(.internal, "rule \(rule.pattern) vanished")
            }
            guard current != rule else {
                throw ControlError(
                    .invalid,
                    "\(rule.pattern) already goes via \(controlExitName(candidate.target(for: rule)))"
                )
            }
            return try await commit(
                .replaceRule(from: current, to: rule),
                description:
                    "route \(rule.pattern)\(networkSuffix(rule.network)) via \(controlExitName(candidate.target(for: rule))) (was \(controlExitName(store.target(for: current))))",
                rule: rule, params: params)
        }
    }

    private func controlRemoveRule(_ params: ControlParams) async throws -> Result<
        Data, ControlError
    > {
        guard let text = params.pattern, !text.isEmpty else {
            throw ControlError(.badRequest, "a pattern or a rule id is required")
        }
        let rule = try findRule(text)
        return try await commit(
            StoreEdit.removal(of: rule, in: store),
            description:
                "remove \(rule.pattern)\(networkSuffix(rule.network)) → \(controlExitName(store.target(for: rule)))",
            rule: rule,
            params: params)
    }

    private func controlSetLogLevel(_ params: ControlParams) async throws -> Result<
        Data, ControlError
    > {
        guard let level = params.level else { throw ControlError(.badRequest, "level is required") }
        let current = store.settings.logLevel
        guard current != level else {
            throw ControlError(.invalid, "log level is already \(level.rawValue)")
        }
        return try await commit(
            .setLogLevel(from: current, to: level),
            description: "log level \(current.rawValue) → \(level.rawValue)", rule: nil,
            params: params)
    }

    private func commit(
        _ edit: StoreEdit, description: String, rule: Rule?, params: ControlParams
    ) async throws -> Result<Data, ControlError> {
        guard !persistenceDisabled else {
            throw ControlError(.internal, "store persistence is disabled")
        }
        if let guardFailure = controlEngine.writeGuardError() {
            throw ControlError(.pendingChange, guardFailure.message ?? guardFailure.code)
        }
        var candidate = store
        if let skipped = edit.apply(to: &candidate) { throw ControlError(.invalid, skipped) }
        let info = rule.map {
            ControlRuleInfo($0, via: controlExitName(candidate.target(for: $0)), store: candidate)
        }
        if params.dryRun == true {
            return ControlWire.encodeResult(
                ControlChangeReply(change: description, dryRun: true, rule: info))
        }
        if let pending = controlEngine.pending {
            throw ControlError(
                .pendingChange,
                "\"\(pending.description)\" is waiting: run `wayforkctl confirm` or `wayforkctl revert` first"
            )
        }
        let seconds = try ControlDeadline.seconds(params.confirmWithin)
        if let seconds {
            let pending = PendingControlChange(
                edit: edit, description: description,
                deadline: Date().addingTimeInterval(TimeInterval(seconds)))
            do {
                try controlEngine.beginLegacyPending(pending)
            } catch {
                throw ControlError(.internal, "cannot persist rollback: \(error)")
            }
            logs.app(
                .info, "control: \(description) — undone in \(seconds) s unless confirmed")
        } else {
            logs.app(.info, "control: \(description)")
        }
        update { $0 = candidate }
        let applyError = await settleApply()
        return ControlWire.encodeResult(
            ControlChangeReply(
                change: description, rule: info, applied: applyError == nil,
                applyError: applyError,
                pending: controlEngine.pending.map { ControlPendingInfo($0) }))
    }

    private func controlDoctor(_ params: ControlParams) async throws -> Result<Data, ControlError> {
        guard let target = params.target, !target.isEmpty else {
            throw ControlError(.badRequest, "target is required")
        }
        guard
            let query = RuleTrace.parseDiagnosticQuery(
                target: target, process: params.process, network: params.network)
        else {
            if let proc = params.process, RuleTrace.parseDiagnosticQuery(target: target) != nil {
                throw ControlError(.badRequest, "invalid process path: \(proc)")
            }
            throw ControlError(.badRequest, "invalid target: \(target)")
        }

        let configuredPlanHash: String?
        if desiredOn {
            if let lastPlan, lastPlanStore == store {
                configuredPlanHash = lastPlan.planHash
            } else {
                configuredPlanHash = buildPlanForDiagnostics()?.planHash ?? "pending"
            }
        } else {
            configuredPlanHash = nil
        }

        var observation: ConnectionObserveReply?
        if desiredOn, status?.engine.isRunning == true, client.isConnected {
            let since = params.afterChange.flatMap { controlEngine.appliedAt(forChangeId: $0) }
            let obsRequest = ConnectionObserveRequest(
                target: query.normalizedTarget,
                processPath: query.process,
                network: query.network,
                since: since,
                expectedPlanHash: configuredPlanHash,
                changeId: params.afterChange
            )
            observation = try? await client.observeConnections(obsRequest)
        }

        let supportedOps = Set(controlCapabilities(ControlParams()).supportedOps)
        do {
            let reply = try ControlDoctor.evaluate(
                ControlDoctorInput(
                    target: target,
                    process: params.process,
                    network: params.network,
                    afterChange: params.afterChange,
                    offline: false,
                    store: store,
                    missingSecrets: missingSecrets,
                    desiredOn: desiredOn,
                    configuredPlanHash: configuredPlanHash,
                    status: status,
                    blockListAvailable: blockList.isAvailable,
                    groupStates: cachedGroupStates,
                    supportedOps: supportedOps,
                    observation: observation,
                    bundlePath: bundlePath
                ))
            controlEngine.recordDoctorSnapshot(reply: reply, query: query)
            if reply.code == "EXPECTED_ROUTE_OBSERVED", let afterChange = params.afterChange {
                controlEngine.markTargetVerified(changeId: afterChange)
            }
            return ControlWire.encodeResult(reply)
        } catch ControlDoctorError.invalidProcess(let proc) {
            throw ControlError(.badRequest, "invalid process path: \(proc)")
        } catch ControlDoctorError.invalidTarget(let bad) {
            throw ControlError(.badRequest, "invalid target: \(bad)")
        }
    }

    private struct ControlProbeReply: Encodable {
        var schemaVersion: Int
        var ok: Bool
        var code: String
        var host: String
        var forcedExit: String
        var exitTag: String
        var exitId: UUID?
        var memberTunnelId: UUID?
        var memberTunnelName: String?
        var reachable: Bool
        var milliseconds: Int?
        var error: String?
        var message: String?
        var blockListEnabled: Bool
        var neverBlockMatched: Bool
        var policyUncertain: Bool
        var caveat: String?
        var evidenceKind: String
        var provesOriginalRoute: Bool
    }

    private func controlProbe(_ params: ControlParams) async throws -> Result<Data, ControlError> {
        guard let rawHost = params.host, !rawHost.isEmpty else {
            throw ControlError(.badRequest, "host is required")
        }
        guard let via = params.via, !via.isEmpty else {
            throw ControlError(.badRequest, "via is required")
        }
        guard !rawHost.contains("://"), !rawHost.contains("/"), !rawHost.contains(":"),
            !rawHost.contains("*"), !rawHost.contains("?"), !rawHost.contains("#"),
            !rawHost.contains("@"), !rawHost.contains(where: \.isWhitespace),
            RulePattern.ipPrefix(fromInput: rawHost) == nil,
            let host = try? RulePattern.normalize(rawHost, match: .exact),
            host.contains(".")
        else {
            throw ControlError(.invalid, "host must be a concrete domain name")
        }
        let target = try resolveExit(via)
        guard desiredOn else { throw ControlError(.invalid, "Wayfork is off") }
        if let inactive = probeExitInactiveReason(for: target) {
            throw ControlError(.invalid, inactive)
        }
        guard !isProbing else {
            throw ControlError(.invalid, "another probe is already in flight")
        }

        let probeKey = "control:\(host)|\(target.outboundTag)"
        activeProbeKey = probeKey
        defer { if activeProbeKey == probeKey { activeProbeKey = nil } }

        let blockEnabled = store.settings.blockList.isEnabled && blockList.isAvailable
        let neverBlock = store.settings.blockList.exceptions.contains {
            host == $0 || host.hasSuffix("." + $0)
        }
        let policyUncertain = blockEnabled && !neverBlock
        let caveat =
            policyUncertain
            ? "Ads & trackers blocking is enabled and \(host) is not in Never block; sing-box evaluates block-ads.srs inside the engine."
            : nil

        let result = try await client.probe(ProbeRequest(host: host, exitTag: target.outboundTag))
        let memberId = result.activeMember.flatMap(UUID.init(uuidString:))
        let memberName = memberId.flatMap { store.tunnel(id: $0)?.name }
        let forcedExit = target.isDirect ? "Direct" : targetName(target)
        let code =
            result.ok ? "OK" : (result.error == .timeout ? "PROBE_TIMEOUT" : "PROBE_FAILED")
        return ControlWire.encodeResult(
            ControlProbeReply(
                schemaVersion: ControlCatalog.currentSchemaVersion,
                ok: result.ok,
                code: code,
                host: host,
                forcedExit: forcedExit,
                exitTag: target.outboundTag,
                exitId: target.exitID,
                memberTunnelId: memberId,
                memberTunnelName: memberName,
                reachable: result.ok,
                milliseconds: result.milliseconds,
                error: result.error?.rawValue,
                message: result.message,
                blockListEnabled: blockEnabled,
                neverBlockMatched: neverBlock,
                policyUncertain: policyUncertain,
                caveat: caveat,
                evidenceKind: "forced_probe",
                provesOriginalRoute: false
            ))
    }

    // MARK: - Helpers

    /// `direct`, a tunnel or group id, or a name (case-insensitive, tunnels first).
    func resolveExit(_ text: String) throws -> RuleTarget {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased() == "direct" { return .direct }
        if let id = UUID(uuidString: trimmed) {
            if store.tunnel(id: id) != nil { return .tunnel(id) }
            if store.group(id: id) != nil { return .group(id) }
        }
        let name = trimmed.lowercased()
        let tunnels = store.tunnels.filter { $0.name.lowercased() == name }
        let groups = store.groups.filter { $0.name.lowercased() == name }
        switch (tunnels.count, groups.count) {
        case (1, 0): return .tunnel(tunnels[0].id)
        case (0, 1): return .group(groups[0].id)
        case (0, 0):
            let names = store.tunnels.map(\.name) + store.groups.map(\.name)
            throw ControlError(
                .notFound,
                "no tunnel or group named \(trimmed); known: \(names.joined(separator: ", ")), direct"
            )
        default:
            throw ControlError(.invalid, "\(trimmed) names more than one exit; use its id")
        }
    }

    /// A rule by id, or by pattern as typed or normalized.
    private func findRule(_ text: String) throws -> Rule {
        if let id = UUID(uuidString: text), let rule = store.rules.first(where: { $0.id == id }) {
            return rule
        }
        var candidates = [text.lowercased()]
        if let normalized = try? RulePattern.normalize(text, match: RulePattern.inferMatch(text)) {
            candidates.append(normalized)
        }
        let matches = store.rules.filter { candidates.contains($0.pattern.lowercased()) }
        switch matches.count {
        case 1: return matches[0]
        case 0: throw ControlError(.notFound, "no rule for \(text)")
        default:
            throw ControlError(
                .invalid,
                "\(text) matches \(matches.count) rules; use an id: "
                    + matches.map(\.id.uuidString).joined(separator: ", "))
        }
    }

    private func networkSuffix(_ network: RuleNetwork?) -> String {
        network.map { " (\($0.rawValue.uppercased()) only)" } ?? ""
    }

    private func controlExitName(_ target: RuleTarget?) -> String {
        target?.exitID.flatMap { store.exitName(id: $0) } ?? "direct"
    }

    private static func engineText(_ engine: EngineState?) -> String {
        switch engine {
        case nil: "unknown"
        case .stopped: "stopped"
        case .starting: "starting"
        case .running: "running"
        case .failed(let reason): "failed: \(reason)"
        }
    }

    private static func stateText(_ state: TunnelState?) -> String {
        switch state {
        case nil: "unknown"
        case .disabled: "disabled"
        case .connecting(let attempt): "connecting (attempt \(attempt))"
        case .connected: "connected"
        case .reconnecting(let attempt, _, let reason):
            "reconnecting (attempt \(attempt))" + (reason.map { ": \($0)" } ?? "")
        case .failed(let reason, _): "failed: \(reason)"
        }
    }

    private static func kindText(_ kind: TunnelKind) -> String {
        switch kind {
        case .openVPN: "openvpn"
        case .vless: "vless"
        case .wireGuard: "wireguard"
        case .shadowsocks: "shadowsocks"
        case .trojan: "trojan"
        case .vmess: "vmess"
        }
    }
}

@MainActor
final class AppModelControlAdapter: ControlRuntimeAdapter {
    private unowned let model: AppModel

    init(_ model: AppModel) {
        self.model = model
    }

    var store: Store { model.store }
    var missingSecrets: Set<UUID> { model.missingSecrets }
    var desiredOn: Bool { model.desiredOn }
    var status: RuntimeStatus? { model.status }
    var lastPlanHash: String? { model.lastPlan?.planHash }
    var lastSingBoxConfigHash: String? { model.lastPlan?.singBox.configHash }
    var blockListAvailable: Bool { model.blockList.isAvailable }
    var groupStates: [String: GroupState] { model.cachedGroupStates }
    var bundlePath: String { model.bundlePath }
    var persistenceDisabled: Bool { model.persistenceDisabled }

    @discardableResult
    func mutateStore(_ body: (inout Store) -> String?) -> String? {
        var skipped: String?
        model.update { skipped = body(&$0) }
        return skipped
    }

    func persistStore() async throws {
        try await model.persistControlStore()
    }

    func applyAndAwait(
        expectedPlanHash: String?, tunnelID: UUID?, waitSeconds: Int
    ) async -> ControlApplyOutcome {
        await model.applyControlAndAwait(
            expectedPlanHash: expectedPlanHash, tunnelID: tunnelID, waitSeconds: waitSeconds)
    }

    func reconnectTunnel(_ id: UUID) async -> Result<Void, ControlError> {
        let result = await model.reconnectAsync(id)
        if result.ok { return .success(()) }
        let msg = result.error.map { "\($0)" } ?? "reconnect failed"
        return .failure(ControlError(.internal, msg))
    }

    func areSecretsAccessible(for tunnelID: UUID) -> Bool {
        model.areSecretsAccessible(for: tunnelID)
    }

    func notifyRevert(description: String, reason: ControlRevertReason) {
        model.notifier.post(
            id: "control-revert", title: "Wayfork undid a change",
            body: "\(description) was made from the command line and not confirmed.")
    }

    func logControl(_ level: LogLevel, _ message: String) {
        model.logs.app(level, message)
    }
}
