import Foundation
import Testing

@testable import WayforkCore

@Suite("DoctorTests")
struct DoctorTests {
    private static let officeID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    private static let homeID = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    private static let workListID = UUID(uuidString: "00000000-0000-4000-8000-000000000021")!

    private static func makeOpenVPN(_ id: UUID, name: String, slot: Int, enabled: Bool) -> Tunnel {
        Tunnel(
            id: id,
            name: name,
            isEnabled: enabled,
            slot: slot,
            kind: .openVPN(
                OpenVPNMeta(
                    remotes: [Remote(host: "vpn.example.net", port: 1194, proto: "udp")],
                    needsCredentials: false,
                    needsKeyPassphrase: false,
                    configHash: "hash-\(slot)"
                ))
        )
    }

    private func caseAStore() -> (store: Store, jiraRuleID: UUID) {
        let office = Self.makeOpenVPN(Self.officeID, name: "Office", slot: 1, enabled: false)
        let jiraID = UUID(uuidString: "00000000-0000-4000-8000-000000000101")!
        var rules: [Rule] = [
            Rule(id: jiraID, pattern: "jira.example.com", match: .exact, listID: Self.workListID)
        ]
        for idx in 2...11 {
            rules.append(
                Rule(
                    id: UUID(
                        uuidString: String(format: "00000000-0000-4000-8000-0000000001%02d", idx))!,
                    pattern: "app\(idx).example.com",
                    match: .suffix,
                    listID: Self.workListID
                ))
        }
        let workList = RuleList(
            id: Self.workListID, name: "Work", target: .exit(.tunnel(Self.officeID)))
        let store = Store(tunnels: [office], rules: rules, lists: [workList])
        return (store, jiraID)
    }

    @Test func caseAReadOnlyDisabledTunnelSimulationAndNextSuppression() throws {
        let (store, jiraID) = caseAStore()
        let beforeStore = store
        let status = RuntimeStatus(engine: .running(since: Date()), planHash: "plan-1")

        // When tunnels.enable is NOT supported, next suppresses the unsupported command.
        let suppressed = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: "jira.example.com",
                network: .tcp,
                store: store,
                desiredOn: true,
                configuredPlanHash: "plan-1",
                status: status,
                supportedOps: ["doctor", "probe"]
            ))
        #expect(store == beforeStore)
        #expect(suppressed.code == "TUNNEL_DISABLED")
        #expect(suppressed.planSync == "in_sync")
        #expect(suppressed.runtimeVerified)
        #expect(suppressed.configured?.ruleId == jiraID)
        #expect(suppressed.configured?.skipReason == .tunnelDisabled)
        #expect(suppressed.configured?.tunnelId == Self.officeID)
        #expect(suppressed.effective.exit == "Direct")
        #expect(suppressed.effective.reason == "configured_exit_skipped")
        #expect(suppressed.simulation?.enableTunnelId == Self.officeID)
        #expect(suppressed.simulation?.intendedRuleWins == true)
        #expect(suppressed.simulation?.enabledRulesUsingExit == 11)
        #expect(suppressed.simulation?.engineMayRestart == true)
        #expect(suppressed.simulation?.rollbackSeconds == 60)
        #expect(suppressed.stateRef.hasPrefix("sr_v1_"))
        #expect(suppressed.stateRef.count == "sr_v1_".count + 16)
        #expect(suppressed.next?.kind == "stop")
        #expect(suppressed.next?.code == "OPERATION_UNAVAILABLE")

        // When tunnels.enable IS supported, next emits the exact guarded command.
        let enabledReply = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: "jira.example.com",
                network: .tcp,
                store: store,
                desiredOn: true,
                configuredPlanHash: "plan-1",
                status: status,
                supportedOps: ["doctor", "tunnels.enable"]
            ))
        #expect(enabledReply.next?.kind == "command")
        #expect(
            enabledReply.next?.argv == [
                "wayforkctl", "tunnels", "enable", Self.officeID.uuidString.lowercased(),
                "--if-state", enabledReply.stateRef, "--wait", "20s", "--json",
            ])
        #expect(enabledReply.next?.effects?.enabledRulesUsingExit == 11)

        // Mutating a rule alters stateRef deterministically.
        var mutated = store
        mutated.rules[0].pattern = "other.example.com"
        let mutatedReply = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: "jira.example.com",
                network: .tcp,
                store: mutated,
                desiredOn: true,
                configuredPlanHash: "plan-1",
                status: status,
                supportedOps: ["doctor", "tunnels.enable"]
            ))
        #expect(mutatedReply.stateRef != enabledReply.stateRef)
    }

    @Test func caseBReadOnlyObservedRouteVsMissingAndAmbiguousSamples() throws {
        let office = Self.makeOpenVPN(Self.officeID, name: "Office", slot: 1, enabled: true)
        let rule = Rule(pattern: "jira.example.com", match: .exact, listID: Self.workListID)
        let workList = RuleList(
            id: Self.workListID, name: "Work", target: .exit(.tunnel(Self.officeID)))
        let store = Store(tunnels: [office], rules: [rule], lists: [workList])
        let status = RuntimeStatus(
            engine: .running(since: Date()),
            tunnels: [
                Self.officeID.uuidString.lowercased(): .connected(
                    since: Date(), ip: nil, interface: "utun101")
            ],
            planHash: "plan-2"
        )

        let matched = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: "jira.example.com",
                network: .tcp,
                afterChange: "chg_v1_0002",
                store: store,
                desiredOn: true,
                configuredPlanHash: "plan-2",
                status: status,
                supportedOps: ["doctor", "changes.inspect"],
                observation: ConnectionObserveReply(
                    observed: ObservedFlow(
                        exitTag: "t-\(Self.officeID.uuidString.lowercased())",
                        tunnelId: Self.officeID.uuidString.lowercased(),
                        network: "tcp",
                        ageMs: 410,
                        planHash: "plan-2",
                        changeId: "chg_v1_0002"
                    ))
            ))
        #expect(matched.code == "EXPECTED_ROUTE_OBSERVED")
        #expect(matched.observed?.tunnelId == Self.officeID.uuidString.lowercased())
        #expect(matched.observed?.changeId == "chg_v1_0002")
        #expect(matched.next?.kind == "command")
        #expect(matched.next?.argv == ["wayforkctl", "confirm", "chg_v1_0002", "--json"])

        let missingSample = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: "jira.example.com",
                network: .tcp,
                afterChange: "chg_v1_0002",
                store: store,
                desiredOn: true,
                configuredPlanHash: "plan-2",
                status: status,
                observation: ConnectionObserveReply(observed: nil, ambiguous: false)
            ))
        #expect(missingSample.code == "ROUTE_UNVERIFIED")
        #expect(missingSample.observed == nil)

        let ambiguous = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: "jira.example.com",
                afterChange: "chg_v1_0002",
                store: store,
                desiredOn: true,
                configuredPlanHash: "plan-2",
                status: status,
                observation: ConnectionObserveReply(observed: nil, ambiguous: true)
            ))
        #expect(ambiguous.code == "OBSERVATION_AMBIGUOUS")
        #expect(ambiguous.observed == nil)
        #expect(ambiguous.observedAmbiguous == true)
    }

    @Test func planSyncStatesAndOfflineMode() throws {
        let office = Self.makeOpenVPN(Self.officeID, name: "Office", slot: 1, enabled: true)
        let rule = Rule(pattern: "jira.example.com", match: .exact, listID: Self.workListID)
        let list = RuleList(
            id: Self.workListID, name: "Work", target: .exit(.tunnel(Self.officeID)))
        let store = Store(tunnels: [office], rules: [rule], lists: [list])

        let offReply = try ControlDoctor.evaluate(
            ControlDoctorInput(target: "jira.example.com", store: store, desiredOn: false))
        #expect(offReply.code == "ROUTING_OFF")
        #expect(offReply.planSync == "off")
        #expect(!offReply.runtimeVerified)

        let unavailableReply = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: "jira.example.com", store: store, desiredOn: true,
                configuredPlanHash: "expected", status: nil))
        #expect(unavailableReply.code == "PLAN_UNAVAILABLE")
        #expect(unavailableReply.planSync == "unavailable")
        #expect(!unavailableReply.runtimeVerified)

        let staleReply = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: "jira.example.com",
                store: store,
                desiredOn: true,
                configuredPlanHash: "expected-hash",
                status: RuntimeStatus(engine: .running(since: Date()), planHash: "old-hash"),
                observation: ConnectionObserveReply(
                    observed: ObservedFlow(
                        exitTag: "t-\(Self.officeID.uuidString.lowercased())",
                        tunnelId: Self.officeID.uuidString.lowercased(),
                        network: "tcp",
                        ageMs: 50,
                        planHash: "old-hash"
                    ))
            ))
        #expect(staleReply.code == "PLAN_STALE")
        #expect(staleReply.planSync == "stale")
        #expect(!staleReply.runtimeVerified)
        #expect(staleReply.configuredPlanHash == "expected-hash")
        #expect(staleReply.appliedPlanHash == "old-hash")
        #expect(staleReply.observed == nil)

        let offlineReply = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: "jira.example.com", offline: true, store: store))
        #expect(offlineReply.code == "OK")
        #expect(offlineReply.planSync == "offline")
        #expect(!offlineReply.runtimeVerified)
    }
}
