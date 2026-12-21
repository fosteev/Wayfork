import Darwin
import Foundation
import Testing

@testable import WayforkCore

@Suite("AssistantContractTracker")
struct AssistantContractTrackerTests {
    static let officeID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    static let homeID = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    static let workListID = UUID(uuidString: "00000000-0000-4000-8000-000000000021")!
    static let directListID = UUID(uuidString: "00000000-0000-4000-8000-000000000022")!

    static func makeFixtureStore(officeEnabled: Bool = false) -> Store {
        let office = Tunnel(
            id: officeID, name: "Office", isEnabled: officeEnabled, slot: 1,
            kind: .openVPN(
                OpenVPNMeta(
                    remotes: [Remote(host: "vpn.example.net", port: 1194, proto: "udp")],
                    needsCredentials: false, needsKeyPassphrase: false, configHash: "h1")),
            createdAt: Fixtures.date)
        let home = Tunnel(
            id: homeID, name: "Home", isEnabled: true, slot: 2,
            kind: .vless(
                VLESSMeta(
                    server: "vless.example.net", port: 443, security: .tls, transport: .tcp)),
            createdAt: Fixtures.date)
        var rules: [Rule] = [
            Rule(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000101")!,
                pattern: "jira.example.com", match: .exact, listID: workListID)
        ]
        for idx in 2...11 {
            rules.append(
                Rule(
                    id: UUID(
                        uuidString: String(
                            format: "00000000-0000-4000-8000-0000000001%02d", idx))!,
                    pattern: "app\(idx).example.com", match: .suffix, listID: workListID))
        }
        rules.append(
            Rule(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000201")!,
                pattern: "unrelated.example.com", match: .exact, listID: directListID))
        let workList = RuleList(
            id: workListID, name: "Work", target: .exit(.tunnel(officeID)))
        let directList = RuleList(
            id: directListID, name: "Direct", target: .exit(.direct))
        return Store(tunnels: [office, home], rules: rules, lists: [workList, directList])
    }

    @Test func caseAFullTrackerTranscriptThroughBuiltCLI() async throws {
        let initialStore = Self.makeFixtureStore(officeEnabled: false)
        let harness = try await MainActor.run { try TrackerHarness(store: initialStore) }
        defer { harness.stop() }

        // 1. Read-only doctor identifies disabled Office and next command
        let doc1 = try await harness.runCLI([
            "doctor", "jira.example.com", "--network", "tcp", "--json",
        ])
        #expect(doc1.exitCode == 0)
        #expect(doc1.json?["code"] as? String == "TUNNEL_DISABLED")
        let sim = try #require(doc1.json?["simulation"] as? [String: Any])
        #expect(sim["enabledRulesUsingExit"] as? Int == 11)
        let next1 = try #require(doc1.json?["next"] as? [String: Any])
        #expect(next1["kind"] as? String == "command")
        let enableArgv = try #require(next1["argv"] as? [String])
        #expect(!FileManager.default.fileExists(atPath: harness.journalURL.path))

        // 2. Preview via --dry-run writes nothing
        let preview = try await harness.runCLI([
            "tunnels", "enable", Self.officeID.uuidString.lowercased(), "--dry-run", "--json",
        ])
        #expect(preview.exitCode == 0)
        #expect(preview.json?["code"] as? String == "DRY_RUN_PREVIEW")
        #expect(preview.json?["writesPerformed"] as? Bool == false)
        #expect(!FileManager.default.fileExists(atPath: harness.journalURL.path))

        // 3. Execute next.argv + --request-id -> TUNNEL_CONNECTED, 0600 journal created
        let en = try await harness.runCLI(
            Array(enableArgv.dropFirst()) + ["--request-id", "req_v1_0001"])
        #expect(en.exitCode == 0)
        #expect(en.json?["code"] as? String == "TUNNEL_CONNECTED")
        #expect(en.json?["targetVerified"] as? Bool == false)
        let pending = try #require(en.json?["pending"] as? [String: Any])
        let changeId = try #require(pending["changeId"] as? String)
        #expect(changeId.hasPrefix("chg_v1_"))
        var st = stat()
        #expect(stat(harness.journalURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        let next2 = try #require(en.json?["next"] as? [String: Any])
        #expect(next2["kind"] as? String == "retry_original")
        let thenArgv = try #require(next2["then"] as? [String])

        // 4. Simulate original safe read + fresh post-change observed flow after appliedAt
        let appliedAt = await MainActor.run { harness.engine.appliedAt(forChangeId: changeId) }
        #expect(appliedAt != nil)
        await MainActor.run {
            let planHash = harness.adapter.lastPlanHash
            harness.adapter.observationForRequest = { req in
                guard req.since != nil, req.expectedPlanHash == planHash else { return nil }
                return ConnectionObserveReply(
                    observed: ObservedFlow(
                        exitTag: "t-\(Self.officeID.uuidString.lowercased())",
                        tunnelId: Self.officeID.uuidString.lowercased(),
                        network: "tcp",
                        ageMs: 250,
                        planHash: planHash,
                        changeId: req.changeId
                    ))
            }
        }

        // 5. Run next.then (doctor --after-change) -> EXPECTED_ROUTE_OBSERVED + target_verified
        let doc2 = try await harness.runCLI(Array(thenArgv.dropFirst()))
        #expect(doc2.exitCode == 0)
        #expect(doc2.json?["code"] as? String == "EXPECTED_ROUTE_OBSERVED")
        let next3 = try #require(doc2.json?["next"] as? [String: Any])
        let confirmArgv = try #require(next3["argv"] as? [String])
        #expect(confirmArgv == ["wayforkctl", "confirm", changeId, "--json"])

        let insp = try await harness.runCLI(["changes", "inspect", changeId, "--json"])
        #expect(insp.exitCode == 0)
        #expect(insp.json?["state"] as? String == "target_verified")

        // 6. Separate CLI round trip confirms by ID; only Office.isEnabled changed
        let conf = try await harness.runCLI(Array(confirmArgv.dropFirst()))
        #expect(conf.exitCode == 0)
        #expect(conf.json?["code"] as? String == "CHANGE_CONFIRMED")
        #expect(!FileManager.default.fileExists(atPath: harness.journalURL.path))
        let persisted = try StoreCodec.decode(Data(contentsOf: harness.storeURL))
        var expected = initialStore
        expected.tunnels[0].isEnabled = true
        #expect(persisted == expected)
    }

    @Test func caseBAndCStalePreconditionIdempotentNoOpAndUnverifiedRoute() async throws {
        let initialStore = Self.makeFixtureStore(officeEnabled: false)
        let harness = try await MainActor.run { try TrackerHarness(store: initialStore) }
        defer { harness.stop() }

        let doc = try await harness.runCLI([
            "doctor", "jira.example.com", "--network", "tcp", "--json",
        ])
        let stateRef = try #require(doc.json?["stateRef"] as? String)

        // Mutate a rule after doctor -> STALE_STATE, 0 writes
        await MainActor.run {
            harness.adapter.store.rules[harness.adapter.store.rules.count - 1].pattern =
                "changed.example.com"
        }
        let stale = try await harness.runCLI([
            "tunnels", "enable", Self.officeID.uuidString.lowercased(),
            "--if-state", stateRef, "--json",
        ])
        #expect(stale.exitCode == 1)
        #expect(stale.json?["code"] as? String == "STALE_STATE")
        #expect(stale.json?["writesPerformed"] as? Bool == false)
        let isOff = await MainActor.run {
            harness.adapter.store.tunnel(id: Self.officeID)?.isEnabled == false
        }
        #expect(isOff)

        // Already-enabled tunnel -> NO_CHANGE, 0 pending slot
        let noop = try await harness.runCLI(["tunnels", "enable", "Home", "--json"])
        #expect(noop.exitCode == 0)
        #expect(noop.json?["code"] as? String == "NO_CHANGE")
        #expect(noop.json?["writesPerformed"] as? Bool == false)
        #expect(!FileManager.default.fileExists(atPath: harness.journalURL.path))

        // Missing observation sample stays ROUTE_UNVERIFIED; forced probe never proves original route
        let en = try await harness.runCLI(["tunnels", "enable", "Office", "--json"])
        let pending = try #require(en.json?["pending"] as? [String: Any])
        let chgId = try #require(pending["changeId"] as? String)
        let docUnverified = try await harness.runCLI([
            "doctor", "jira.example.com", "--network", "tcp", "--after-change", chgId, "--json",
        ])
        #expect(docUnverified.exitCode == 0)
        #expect(docUnverified.json?["code"] as? String == "ROUTE_UNVERIFIED")
        let probeRes = try await harness.runCLI([
            "probe", "jira.example.com", "--via", "Office", "--json",
        ])
        #expect(probeRes.exitCode == 0)
        #expect(probeRes.json?["evidenceKind"] as? String == "forced_probe")
        #expect(probeRes.json?["provesOriginalRoute"] as? Bool == false)
    }
}
