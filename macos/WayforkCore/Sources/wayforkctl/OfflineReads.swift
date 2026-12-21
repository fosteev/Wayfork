import Foundation
import WayforkCore

struct PaginationOptions {
    var limit: Int
    var offset: Int

    static func parse(from args: Arguments) throws -> PaginationOptions {
        let limit = try args.int("--limit") ?? 100
        guard (1...500).contains(limit) else {
            throw CLIError(
                code: "BAD_REQUEST",
                message: "--limit must be 1–500, got \(limit)",
                exitCode: 2
            )
        }
        let offset: Int
        if let cursor = args.value("--cursor") {
            guard let parsed = Int(cursor), parsed >= 0 else {
                throw CLIError(
                    code: "BAD_REQUEST",
                    message: "invalid --cursor \(cursor)",
                    exitCode: 2
                )
            }
            offset = parsed
        } else {
            offset = 0
        }
        return PaginationOptions(limit: limit, offset: offset)
    }
}

func paginateAndWrite(
    items: [Any],
    runtimeVerified: Bool,
    options: PaginationOptions
) throws {
    let totalCount = items.count
    let start = min(options.offset, totalCount)
    let end = min(start + options.limit, totalCount)
    var page = Array(items[start..<end])
    var truncated = false

    func buildEnvelope(_ slice: [Any], truncated: Bool) -> [String: Any] {
        let hasMore = start + slice.count < totalCount
        var envelope: [String: Any] = [
            "schemaVersion": ControlCatalog.currentSchemaVersion,
            "ok": true,
            "code": "OK",
            "runtimeVerified": runtimeVerified,
            "totalCount": totalCount,
            "returnedCount": slice.count,
            "truncated": truncated,
            "hasMore": hasMore,
            "items": slice,
        ]
        if hasMore {
            envelope["nextCursor"] = String(start + slice.count)
        }
        return envelope
    }

    var envelope = buildEnvelope(page, truncated: false)
    var data = try JSONSerialization.data(
        withJSONObject: envelope,
        options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    while data.count > ControlWire.maxRequestBytes && page.count > 1 {
        page.removeLast()
        truncated = true
        envelope = buildEnvelope(page, truncated: truncated)
        data = try JSONSerialization.data(
            withJSONObject: envelope,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

func loadOfflineStore() throws -> Store {
    let storeURL = ControlPaths.effectiveStoreDirectory().appendingPathComponent(
        StoreRepository.fileName)
    let data: Data
    do {
        data = try Data(contentsOf: storeURL)
    } catch {
        throw CLIError(
            code: "STORE_UNAVAILABLE",
            message: "cannot read store at \(storeURL.path): \(error.localizedDescription)",
            exitCode: 1
        )
    }
    do {
        return try StoreCodec.decode(data)
    } catch {
        throw CLIError(
            code: "STORE_CORRUPT",
            message: "cannot decode store at \(storeURL.path): \(error)",
            exitCode: 1
        )
    }
}

private func offlineExitName(_ target: RuleTarget?, in store: Store) -> String {
    guard let target else { return "direct" }
    switch target {
    case .direct: return "direct"
    case .tunnel(let id): return store.tunnel(id: id)?.name ?? id.uuidString
    case .group(let id): return store.group(id: id)?.name ?? id.uuidString
    }
}

private func resolveOfflineExit(_ raw: String, in store: Store) throws -> RuleTarget {
    if raw.caseInsensitiveCompare("direct") == .orderedSame { return .direct }
    if let uuid = UUID(uuidString: raw) {
        if store.tunnel(id: uuid) != nil { return .tunnel(uuid) }
        if store.group(id: uuid) != nil { return .group(uuid) }
    }
    if let tunnel = store.tunnels.first(where: {
        $0.name.caseInsensitiveCompare(raw) == .orderedSame
    }) {
        return .tunnel(tunnel.id)
    }
    if let group = store.groups.first(where: {
        $0.name.caseInsensitiveCompare(raw) == .orderedSame
    }) {
        return .group(group.id)
    }
    throw CLIError(code: "NOT_FOUND", message: "unknown exit \(raw)", exitCode: 1)
}

func runOfflineLists(pagination: PaginationOptions) throws {
    let store = try loadOfflineStore()
    let encoder = ControlWire.encoder()
    var rows: [Any] = []
    for (index, list) in store.lists.enumerated() {
        let targetJSON = try JSONSerialization.jsonObject(
            with: try encoder.encode(list.target), options: .fragmentsAllowed)
        let obj: [String: Any] = [
            "id": list.id.uuidString,
            "name": list.name,
            "target": targetJSON,
            "via": offlineExitName(store.resolvedTarget(list.target), in: store),
            "enabled": list.isEnabled,
            "showInMenu": list.showInMenu,
            "rows": store.rules(in: list.id).count,
            "priority": index,
        ]
        rows.append(obj)
    }
    try paginateAndWrite(items: rows, runtimeVerified: false, options: pagination)
}

func runOfflineRules(via: String?, pagination: PaginationOptions) throws {
    let store = try loadOfflineStore()
    let filterTarget = try via.map { try resolveOfflineExit($0, in: store) }
    let ordered = store.lists.flatMap { store.rules(in: $0.id) }
    let exceptions = ordered.filter { rule in
        rule.listID.flatMap { store.list(id: $0)?.isEnabled } == true && rule.isEnabled
            && store.declaredTarget(for: rule) == .exit(.direct)
    }
    let exceptionIDs = Set(exceptions.map(\.id))
    let sorted = exceptions + ordered.filter { !exceptionIDs.contains($0.id) }
    let filtered = sorted.filter { rule in
        guard let filterTarget else { return true }
        return store.target(for: rule) == filterTarget
    }
    let infos = filtered.map { rule in
        ControlRuleInfo(
            rule, via: offlineExitName(store.target(for: rule), in: store), store: store)
    }
    let data = try ControlWire.encoder().encode(infos)
    let jsonArray = (try JSONSerialization.jsonObject(with: data) as? [Any]) ?? []
    try paginateAndWrite(items: jsonArray, runtimeVerified: false, options: pagination)
}

func runOfflineDoctor(target: String, process: String?, network: RuleNetwork?) throws {
    let store = try loadOfflineStore()
    do {
        let reply = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: target,
                process: process,
                network: network,
                offline: true,
                store: store,
                supportedOps: []
            ))
        try writeStdoutJSON(reply)
    } catch ControlDoctorError.invalidProcess(let proc) {
        throw CLIError(
            code: "BAD_REQUEST", message: "invalid process path: \(proc)", exitCode: 2)
    } catch ControlDoctorError.invalidTarget(let bad) {
        throw CLIError(code: "BAD_REQUEST", message: "invalid target: \(bad)", exitCode: 2)
    }
}
