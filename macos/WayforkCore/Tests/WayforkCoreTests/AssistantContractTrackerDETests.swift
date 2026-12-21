import Foundation
import Testing

@testable import WayforkCore

@Suite("AssistantContractTrackerDE")
struct AssistantContractTrackerDETests {
    @Test func caseDLostReplyRevertGuiPreservationCorruptJournalAndCrashReconcile() async throws {
        let initial = AssistantContractTrackerTests.makeFixtureStore(officeEnabled: false)
        let harness = try await MainActor.run { try TrackerHarness(store: initial) }
        defer { harness.stop() }

        let en = try await harness.runCLI([
            "tunnels", "enable", "Office", "--request-id", "req_v1_0001", "--json",
        ])
        #expect(en.exitCode == 0)
        let chgId = try #require((en.json?["pending"] as? [String: Any])?["changeId"] as? String)

        // Lost reply recovery via changes inspect --request-id (no duplicate enable RPC)
        let countBefore = await MainActor.run { harness.adapter.applyCallCount }
        let insp = try await harness.runCLI([
            "changes", "inspect", "--request-id", "req_v1_0001", "--json",
        ])
        #expect(insp.exitCode == 0)
        #expect(insp.json?["changeId"] as? String == chgId)
        #expect(insp.json?["state"] as? String == "connected")
        #expect(await MainActor.run { harness.adapter.applyCallCount } == countBefore)

        // Bare confirm rejected for F25 v2 (--json -> CHANGE_ID_REQUIRED) and legacy v1 (pendingChange)
        let bareV2 = try await harness.runCLI(["confirm", "--json"])
        #expect(bareV2.exitCode == 1)
        #expect(bareV2.json?["code"] as? String == "CHANGE_ID_REQUIRED")

        let sockPath = harness.socketPath
        let legacyReply = try await withCheckedThrowingContinuation {
            (cont: CheckedContinuation<Data, any Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    cont.resume(
                        returning: try ControlClient.send(
                            ControlRequest(
                                method: .confirm, params: ControlParams(protocolVersion: 1)),
                            path: sockPath))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
        if case .failure(let err) = try ControlWire.decodeReply(legacyReply) {
            #expect(err.code == .pendingChange)
        } else {
            Issue.record("expected pendingChange error for v1 bare confirm")
        }

        // Concurrent GUI rename while pending -> revert restores isEnabled=false, keeps GUI name
        await MainActor.run {
            harness.adapter.store.tunnels[0].name = "Office GUI"
        }
        let rev = try await harness.runCLI(["revert", chgId, "--json"])
        #expect(rev.exitCode == 0)
        #expect(rev.json?["code"] as? String == "CHANGE_REVERTED")
        #expect((rev.json?["preservedNewerGuiEdits"] as? Int ?? 0) >= 1)
        let diskStore = try StoreCodec.decode(Data(contentsOf: harness.storeURL))
        #expect(diskStore.tunnel(id: AssistantContractTrackerTests.officeID)?.isEnabled == false)
        #expect(diskStore.tunnel(id: AssistantContractTrackerTests.officeID)?.name == "Office GUI")

        // Corrupt journal on disk blocks writes with JOURNAL_CORRUPT and keeps file intact
        let harnessCorrupt = try await MainActor.run { try TrackerHarness(store: initial) }
        defer { harnessCorrupt.stop() }
        try Data("{not-valid-json".utf8).write(to: harnessCorrupt.journalURL)
        await harnessCorrupt.engine.recoverLeftoverOnLaunch(reconcileRuntime: false)
        let blocked = try await harnessCorrupt.runCLI(["tunnels", "enable", "Office", "--json"])
        #expect(blocked.exitCode == 1)
        #expect(blocked.json?["code"] as? String == "JOURNAL_CORRUPT")
        #expect(blocked.json?["writesPerformed"] as? Bool == false)
        #expect(FileManager.default.fileExists(atPath: harnessCorrupt.journalURL.path))

        // Crash leftover at relaunch + still-running helper reconciles both store & runtime
        var dirtyStore = initial
        dirtyStore.tunnels[0].isEnabled = true
        let harnessLeftover = try await MainActor.run { try TrackerHarness(store: dirtyStore) }
        defer { harnessLeftover.stop() }
        let leftoverPending = PendingControlChange(
            edit: .setTunnelEnabled(
                id: AssistantContractTrackerTests.officeID, from: false, to: true),
            description: "enable tunnel Office",
            deadline: Date().addingTimeInterval(30),
            changeId: "chg_v1_crash",
            state: .connected,
            resourceId: AssistantContractTrackerTests.officeID,
            operation: "tunnels.enable"
        )
        try ControlJournal(url: harnessLeftover.journalURL).save(leftoverPending)
        await harnessLeftover.engine.recoverLeftoverOnLaunch(reconcileRuntime: false)
        let afterBoot = try StoreCodec.decode(Data(contentsOf: harnessLeftover.storeURL))
        #expect(afterBoot.tunnel(id: AssistantContractTrackerTests.officeID)?.isEnabled == false)
        await harnessLeftover.engine.reconcilePendingRuntimeIfNeeded()
        let reconciledApplies = await MainActor.run { harnessLeftover.adapter.applyCallCount }
        #expect(reconciledApplies == 1)
        #expect(!FileManager.default.fileExists(atPath: harnessLeftover.journalURL.path))
    }

    @Test func caseECredentialsLockedRetryVariantsAndWaitTimeout() async throws {
        let initial = AssistantContractTrackerTests.makeFixtureStore(officeEnabled: false)
        let harness = try await MainActor.run { try TrackerHarness(store: initial) }
        defer { harness.stop() }

        // Locked credentials -> CREDENTIALS_UNAVAILABLE, user_action, 0 writes, 0 modal prompts
        await MainActor.run { harness.adapter.accessibleSecrets = false }
        let locked = try await harness.runCLI(["tunnels", "enable", "Office", "--json"])
        #expect(locked.exitCode == 1)
        #expect(locked.json?["code"] as? String == "CREDENTIALS_UNAVAILABLE")
        #expect((locked.json?["next"] as? [String: Any])?["kind"] as? String == "user_action")
        #expect(await MainActor.run { harness.adapter.modalPromptsShown } == 0)
        #expect(await MainActor.run { harness.adapter.applyCallCount } == 0)

        // Retry on disabled tunnel -> TUNNEL_DISABLED
        await MainActor.run { harness.adapter.accessibleSecrets = true }
        let retryDisabled = try await harness.runCLI(["tunnels", "retry", "Office", "--json"])
        #expect(retryDisabled.exitCode == 1)
        #expect(retryDisabled.json?["code"] as? String == "TUNNEL_DISABLED")

        // Retry on enabled native VLESS -> probe_streak_reset
        let retryNative = try await harness.runCLI(["tunnels", "retry", "Home", "--json"])
        #expect(retryNative.exitCode == 0)
        #expect(retryNative.json?["effect"] as? String == "probe_streak_reset")

        // Enable with wait timeout -> APPLY_PENDING
        await MainActor.run {
            harness.adapter.applyOutcomeOverride = .pending(
                planHash: "plan-1", tunnelState: "connecting", reason: "timed out after 1s")
        }
        let pendingApply = try await harness.runCLI([
            "tunnels", "enable", "Office", "--wait", "1s", "--json",
        ])
        #expect(pendingApply.exitCode == 0)
        #expect(pendingApply.json?["code"] as? String == "APPLY_PENDING")
        let pendingInfo = try #require(pendingApply.json?["pending"] as? [String: Any])
        #expect(pendingInfo["state"] as? String == "applied")

        // Retry on enabled OpenVPN -> process_restarted; helper error -> RETRY_FAILED
        let retryOvpn = try await harness.runCLI(["tunnels", "retry", "Office", "--json"])
        #expect(retryOvpn.exitCode == 0)
        #expect(retryOvpn.json?["effect"] as? String == "process_restarted")

        await MainActor.run {
            harness.adapter.reconnectResult = .failure(ControlError(.internal, "helper refused"))
        }
        let retryFail = try await harness.runCLI(["tunnels", "retry", "Office", "--json"])
        #expect(retryFail.exitCode == 1)
        #expect(retryFail.json?["code"] as? String == "RETRY_FAILED")
    }
}
