import Foundation
import Testing

@testable import WayforkCore

@MainActor
@Suite("ControlEngineRecoveryTests")
struct ControlEngineRecoveryTests {
    private static let officeID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    private static let homeID = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    private static let listID = UUID(uuidString: "00000000-0000-4000-8000-000000000021")!

    private func makeStore(officeEnabled: Bool = false) -> Store {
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

    @Test func revertPreservesGuiEditsAndCorruptJournalBlocksWritesWithoutDeleting() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "wf-cer-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let journalURL = dir.appendingPathComponent("control-pending.json")
        let journal = ControlJournal(url: journalURL)
        let adapter = MockControlRuntimeAdapter(store: makeStore())
        let engine = ControlChangeEngine(adapter: adapter, journal: journal)

        let en = try await engine.tunnelsEnable(ControlParams(tunnel: "Office"))
        let chgId = try #require(en.pending?.changeId)
        adapter.store.tunnels[0].name = "Office GUI"
        let revData = try await engine.revert(changeId: chgId, protocolVersion: 2)
        let rev = try JSONDecoder().decode(ControlGuardedChangeReply.self, from: revData)
        #expect(rev.ok)
        #expect(rev.code == "CHANGE_REVERTED")
        #expect(rev.preservedNewerGuiEdits == 1)
        #expect(adapter.store.tunnel(id: Self.officeID)?.isEnabled == false)
        #expect(adapter.store.tunnel(id: Self.officeID)?.name == "Office GUI")

        // Corrupt journal stays intact and blocks all writes
        try Data("{corrupt-json".utf8).write(to: journalURL)
        let engine2 = ControlChangeEngine(adapter: adapter, journal: journal)
        await engine2.recoverLeftoverOnLaunch(reconcileRuntime: false)
        #expect(FileManager.default.fileExists(atPath: journalURL.path))
        #expect(engine2.corruptJournalError != nil)
        let blocked = try await engine2.tunnelsEnable(ControlParams(tunnel: "Office"))
        #expect(!blocked.ok)
        #expect(blocked.code == "JOURNAL_CORRUPT")
        #expect(blocked.writesPerformed == false)
        #expect(engine2.inspectChange().state == .corruptJournal)
    }

    @Test func journalWriteFailureAbortsAndSleepWakeOverdueReverts() async throws {
        let missingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wf-missing-\(UUID().uuidString.prefix(8))", isDirectory: true)
            .appendingPathComponent("control-pending.json")
        let adapter = MockControlRuntimeAdapter(store: makeStore())
        let failingEngine = ControlChangeEngine(
            adapter: adapter, journal: ControlJournal(url: missingDir))
        let failWrite = try await failingEngine.tunnelsEnable(ControlParams(tunnel: "Office"))
        #expect(!failWrite.ok)
        #expect(failWrite.code == "JOURNAL_WRITE_FAILED")
        #expect(adapter.store.tunnel(id: Self.officeID)?.isEnabled == false)
        #expect(adapter.persistCallCount == 0)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "wf-wake-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = ControlJournal(url: dir.appendingPathComponent("control-pending.json"))
        let engine = ControlChangeEngine(adapter: adapter, journal: journal)
        let en = try await engine.tunnelsEnable(ControlParams(tunnel: "Office", confirmWithin: 10))
        #expect(en.ok)
        let futureDeadline = try #require(engine.pending?.deadline).addingTimeInterval(20)
        await engine.checkDeadlineIfOverdue(now: futureDeadline)
        #expect(engine.pending == nil)
        #expect(adapter.store.tunnel(id: Self.officeID)?.isEnabled == false)
        #expect(adapter.notifications.count == 1)
    }

    @Test func recoveryFailedRetainsJournalUntilReconciledAndRetryEffects() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "wf-rec-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = ControlJournal(url: dir.appendingPathComponent("control-pending.json"))
        let adapter = MockControlRuntimeAdapter(store: makeStore())
        let engine = ControlChangeEngine(adapter: adapter, journal: journal)

        let en = try await engine.tunnelsEnable(ControlParams(tunnel: "Office"))
        let chgId = try #require(en.pending?.changeId)

        // Fail runtime apply during revert -> recovery_failed, journal retained
        adapter.applyOutcome = .failed(message: "helper busy")
        let revData = try await engine.revert(changeId: chgId, protocolVersion: 2)
        let rev = try JSONDecoder().decode(ControlGuardedChangeReply.self, from: revData)
        #expect(!rev.ok)
        #expect(rev.code == "RECOVERY_FAILED")
        #expect(engine.pending?.state == .recoveryFailed)
        if case .valid(let saved) = journal.load() {
            #expect(saved.state == .recoveryFailed)
        } else {
            Issue.record("expected retained recovery_failed journal")
        }

        // Reconcile when helper recovers
        adapter.applyOutcome = .connected(planHash: "plan-restored")
        await engine.reconcilePendingRuntimeIfNeeded()
        #expect(engine.pending == nil)
        #expect(engine.recoveryFailedError == nil)
        #expect(journal.load() == .none)

        // Locked credentials + retry effects
        adapter.accessibleSecrets = false
        let credErr = try await engine.tunnelsEnable(ControlParams(tunnel: "Office"))
        #expect(!credErr.ok)
        #expect(credErr.code == "CREDENTIALS_UNAVAILABLE")
        #expect(credErr.next?.kind == "user_action")

        adapter.accessibleSecrets = true
        let disabledRetry = try await engine.retryTunnel(ControlParams(tunnel: "Office"))
        #expect(disabledRetry.code == "TUNNEL_DISABLED")

        let nativeRetry = try await engine.retryTunnel(ControlParams(tunnel: "Home"))
        #expect(nativeRetry.ok)
        #expect(nativeRetry.effect == "probe_streak_reset")

        adapter.store.tunnels[0].isEnabled = true
        let ovpnRetry = try await engine.retryTunnel(ControlParams(tunnel: "Office"))
        #expect(ovpnRetry.ok)
        #expect(ovpnRetry.effect == "process_restarted")

        adapter.reconnectResult = .failure(ControlError(.internal, "openvpn crashed"))
        let failedRetry = try await engine.retryTunnel(ControlParams(tunnel: "Office"))
        #expect(!failedRetry.ok)
        #expect(failedRetry.code == "RETRY_FAILED")
    }
}
