import Foundation
import Testing

@testable import WayforkCore

@MainActor
final class MockControlRuntimeAdapter: ControlRuntimeAdapter {
    var store: Store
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
    var failPersist = false
    var applyOutcome: ControlApplyOutcome = .connected(planHash: "plan-next")
    var reconnectResult: Result<Void, ControlError> = .success(())
    var applyCallCount = 0
    var persistCallCount = 0
    var notifications: [(String, ControlRevertReason)] = []

    init(
        store: Store,
        status: RuntimeStatus? = RuntimeStatus(
            engine: .running(since: Date()), planHash: "plan-initial")
    ) {
        self.store = store
        self.status = status
    }

    @discardableResult
    func mutateStore(_ body: (inout Store) -> String?) -> String? {
        var copy = store
        if let skipped = body(&copy) { return skipped }
        store = copy
        return nil
    }

    func persistStore() async throws {
        persistCallCount += 1
        if failPersist { throw ControlError(.internal, "disk full") }
    }

    func applyAndAwait(
        expectedPlanHash: String?, tunnelID: UUID?, waitSeconds: Int
    ) async -> ControlApplyOutcome {
        applyCallCount += 1
        return applyOutcome
    }

    func reconnectTunnel(_ id: UUID) async -> Result<Void, ControlError> {
        reconnectResult
    }

    func areSecretsAccessible(for tunnelID: UUID) -> Bool {
        accessibleSecrets && !missingSecrets.contains(tunnelID)
    }

    func notifyRevert(description: String, reason: ControlRevertReason) {
        notifications.append((description, reason))
    }
}

@MainActor
@Suite("ControlEngineTests")
struct ControlEngineTests {
    private static let officeID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    private static let homeID = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    private static let listID = UUID(uuidString: "00000000-0000-4000-8000-000000000021")!

    private func makeFixtureStore(officeEnabled: Bool = false) -> Store {
        let office = Tunnel(
            id: Self.officeID, name: "Office", isEnabled: officeEnabled, slot: 1,
            kind: .openVPN(
                OpenVPNMeta(
                    remotes: [Remote(host: "vpn.example.net", port: 1194, proto: "udp")],
                    needsCredentials: false, needsKeyPassphrase: false, configHash: "h1")))
        let home = Tunnel(
            id: Self.homeID, name: "Home", isEnabled: true, slot: 2,
            kind: .vless(
                VLESSMeta(server: "vless.example.net", port: 443, security: .tls, transport: .tcp)))
        let rule = Rule(pattern: "jira.example.com", match: .exact, listID: Self.listID)
        let list = RuleList(
            id: Self.listID, name: "Work", target: .exit(.tunnel(Self.officeID)))
        return Store(tunnels: [office, home], rules: [rule], lists: [list])
    }

    @Test func storeEditSetTunnelEnabledPreservesGuiEdits() throws {
        var store = makeFixtureStore(officeEnabled: false)
        let edit = StoreEdit.setTunnelEnabled(id: Self.officeID, from: false, to: true)
        #expect(edit.apply(to: &store) == nil)
        #expect(store.tunnel(id: Self.officeID)?.isEnabled == true)
        store.tunnels[0].name = "Office Renamed"
        #expect(edit.inverse.apply(to: &store) == nil)
        #expect(store.tunnel(id: Self.officeID)?.isEnabled == false)
        #expect(store.tunnel(id: Self.officeID)?.name == "Office Renamed")
        // Second inverse fails when isEnabled no longer matches
        #expect(edit.inverse.apply(to: &store) == "tunnel enabled state was changed since")
    }

    @Test func guardedDeadlineAndLegacyJournalDecoding() throws {
        #expect(try ControlDeadline.guardedSeconds(nil) == 60)
        #expect(try ControlDeadline.guardedSeconds(10) == 10)
        #expect(throws: ControlError.self) { try ControlDeadline.guardedSeconds(0) }
        #expect(throws: ControlError.self) { try ControlDeadline.guardedSeconds(9) }
        #expect(throws: ControlError.self) { try ControlDeadline.guardedSeconds(601) }

        let legacyJSON = """
            {"edit":{"setLogLevel":{"from":"info","to":"debug"}},"description":"log level","deadline":"2026-12-20T10:00:00Z"}
            """
        let decoded = try JSONCoding.decoder.decode(
            PendingControlChange.self, from: Data(legacyJSON.utf8))
        #expect(decoded.changeId == nil)
        #expect(decoded.state == .applied)
    }

    @Test func enableDryRunPreconditionIdempotencyAndConfirmById() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "wf-ce-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = ControlJournal(url: dir.appendingPathComponent("control-pending.json"))
        let adapter = MockControlRuntimeAdapter(store: makeFixtureStore())
        let engine = ControlChangeEngine(adapter: adapter, journal: journal)

        // Dry run gives stateRef + impact with zero writes
        let preview = try await engine.tunnelsEnable(
            ControlParams(tunnel: "Office", dryRun: true))
        #expect(preview.ok)
        #expect(preview.code == "DRY_RUN_PREVIEW")
        #expect(preview.writesPerformed == false)
        #expect(preview.effects?.enabledRulesUsingExit == 1)
        #expect(adapter.store.tunnel(id: Self.officeID)?.isEnabled == false)
        let ref = try #require(preview.stateRef)

        // Stale stateRef rejected with zero writes
        let stale = try await engine.tunnelsEnable(
            ControlParams(tunnel: "Office", ifState: "sr_v1_wrong"))
        #expect(!stale.ok)
        #expect(stale.code == "STALE_STATE")
        #expect(stale.writesPerformed == false)
        #expect(adapter.applyCallCount == 0)

        // Enable with valid stateRef and requestId
        let res = try await engine.tunnelsEnable(
            ControlParams(tunnel: "Office", ifState: ref, wait: "20s", requestId: "req-1"))
        #expect(res.ok)
        #expect(res.code == "TUNNEL_CONNECTED")
        #expect(res.pending?.state == .connected)
        let chgId = try #require(res.pending?.changeId)
        #expect(chgId.hasPrefix("chg_v1_"))

        // Idempotent replay by requestId does not duplicate write
        let replay = try await engine.tunnelsEnable(
            ControlParams(tunnel: "Office", ifState: ref, requestId: "req-1"))
        #expect(replay.pending?.changeId == chgId)
        #expect(adapter.applyCallCount == 1)

        // Inspect by requestId
        let insp = engine.inspectChange(requestId: "req-1")
        #expect(insp.ok)
        #expect(insp.changeId == chgId)
        #expect(insp.state == .connected)

        // Bare confirm rejected for v2 (CHANGE_ID_REQUIRED) and v1 (pendingChange)
        let bareV2Data = try await engine.confirm(changeId: nil, protocolVersion: 2)
        let bareV2 = try JSONDecoder().decode(ControlGuardedChangeReply.self, from: bareV2Data)
        #expect(!bareV2.ok)
        #expect(bareV2.code == "CHANGE_ID_REQUIRED")
        await #expect(throws: ControlError.self) {
            _ = try await engine.confirm(changeId: nil, protocolVersion: 1)
        }

        // Confirm by ID clears journal
        let confData = try await engine.confirm(changeId: chgId, protocolVersion: 2)
        let conf = try JSONDecoder().decode(ControlGuardedChangeReply.self, from: confData)
        #expect(conf.ok)
        #expect(conf.code == "CHANGE_CONFIRMED")
        #expect(engine.pending == nil)
        #expect(journal.load() == .none)
    }
}
