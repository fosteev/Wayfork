import Foundation
import Testing

@testable import WayforkCore

@Suite("DoctorPrecedenceTests")
struct DoctorPrecedenceTests {
    private static let officeID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    private static let homeID = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    private static let groupID = UUID(uuidString: "00000000-0000-4000-8000-000000000011")!
    private static let listA = UUID(uuidString: "00000000-0000-4000-8000-000000000021")!
    private static let listB = UUID(uuidString: "00000000-0000-4000-8000-000000000022")!
    private static let listC = UUID(uuidString: "00000000-0000-4000-8000-000000000023")!

    private static func makeTunnel(_ id: UUID, name: String, slot: Int, enabled: Bool) -> Tunnel {
        Tunnel(
            id: id,
            name: name,
            isEnabled: enabled,
            slot: slot,
            kind: .vless(
                VLESSMeta(
                    server: "vless.example.net",
                    port: 443,
                    security: .tls,
                    transport: .tcp
                ))
        )
    }

    @Test func caseCDirectOverridePausedListAndMissingSecret() throws {
        let office = Self.makeTunnel(Self.officeID, name: "Office", slot: 1, enabled: false)
        let home = Self.makeTunnel(Self.homeID, name: "Home", slot: 2, enabled: true)

        // Direct exception beats later disabled Office rule; simulation reports DIRECT_OVERRIDE.
        let workList = RuleList(id: Self.listA, name: "Work", target: .exit(.tunnel(Self.officeID)))
        let directList = RuleList(id: Self.listB, name: "Direct", target: .exit(.direct))
        let officeRule = Rule(pattern: "jira.example.com", match: .exact, listID: Self.listA)
        let directRule = Rule(pattern: "jira.example.com", match: .exact, listID: Self.listB)
        let store1 = Store(
            tunnels: [office, home],
            rules: [officeRule, directRule],
            lists: [workList, directList]
        )

        let overrideReply = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: "jira.example.com",
                offline: true,
                store: store1,
                supportedOps: ["doctor", "tunnels.enable"]
            ))
        #expect(overrideReply.code == "DIRECT_OVERRIDE")
        #expect(overrideReply.effective.exit == "Direct")
        #expect(overrideReply.effective.reason == "matched_rule")
        #expect(overrideReply.simulation?.intendedRuleWins == false)
        #expect(overrideReply.simulation?.blockerCode == "DIRECT_OVERRIDE")
        #expect(overrideReply.next?.kind == "stop")
        #expect(overrideReply.next?.code == "DIRECT_OVERRIDE")

        // Paused list removes even its Direct pin, letting Home match.
        let pausedDirectList = RuleList(
            id: Self.listA, name: "Paused", target: .exit(.tunnel(Self.homeID)), isEnabled: false)
        let pausedDirectPin = Rule(
            pattern: "jira.example.com", match: .exact, target: .direct, listID: Self.listA)
        let homeList = RuleList(
            id: Self.listB, name: "HomeList", target: .exit(.tunnel(Self.homeID)))
        let homeRule = Rule(pattern: "jira.example.com", match: .exact, listID: Self.listB)
        let store2 = Store(
            tunnels: [home],
            rules: [pausedDirectPin, homeRule],
            lists: [pausedDirectList, homeList]
        )
        let pausedReply = try ControlDoctor.evaluate(
            ControlDoctorInput(target: "jira.example.com", offline: true, store: store2))
        #expect(pausedReply.code == "PAUSED_LIST")
        #expect(pausedReply.configured?.skipReason == .pausedList)
        #expect(pausedReply.effective.exit == "Home")
        #expect(pausedReply.effective.reason == "configured_exit_skipped")

        // Missing secret on enabled tunnel.
        let store3 = Store(
            tunnels: [home],
            rules: [Rule(pattern: "jira.example.com", match: .exact, listID: Self.listB)],
            lists: [homeList]
        )
        let secretReply = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: "jira.example.com", offline: true, store: store3,
                missingSecrets: [Self.homeID]))
        #expect(secretReply.code == "SECRET_MISSING")
        #expect(secretReply.configured?.skipReason == .missingSecret)
        #expect(secretReply.effective.exit == "Direct")
    }

    @Test func caseCAppPrecedenceNetworkNarrowingAndBlockUncertainty() throws {
        let office = Self.makeTunnel(Self.officeID, name: "Office", slot: 1, enabled: true)
        let home = Self.makeTunnel(Self.homeID, name: "Home", slot: 2, enabled: true)
        let appList = RuleList(id: Self.listA, name: "Apps", target: .exit(.tunnel(Self.homeID)))
        let netList = RuleList(id: Self.listB, name: "Net", target: .exit(.tunnel(Self.officeID)))

        let appRule = Rule(pattern: "/Applications/Browser.app", match: .app, listID: Self.listA)
        let ipRule = Rule(pattern: "203.0.113.0/24", match: .ip, listID: Self.listB)
        let domainRule = Rule(pattern: "jira.example.com", match: .exact, listID: Self.listB)

        var store = Store(
            tunnels: [office, home],
            rules: [appRule, ipRule, domainRule],
            lists: [appList, netList]
        )
        store.settings.blockList = BlockListSettings(
            isEnabled: true, exceptions: ["exempt.example.com"])

        // Without --process: flags MISSING_DISCRIMINATOR + appRuleIgnoredWithoutProcess + ipRuleIgnoredForHost + policyUncertain.
        let missingProc = try ControlDoctor.evaluate(
            ControlDoctorInput(target: "jira.example.com", offline: true, store: store))
        #expect(missingProc.code == "MISSING_DISCRIMINATOR")
        #expect(missingProc.missingDiscriminators == ["process"])
        #expect(missingProc.dnsUncertain)
        #expect(missingProc.policyUncertain)
        #expect(missingProc.skipped.contains { $0.skipReason == .appRuleIgnoredWithoutProcess })
        #expect(missingProc.skipped.contains { $0.skipReason == .ipRuleIgnoredForHost })

        // With --process matching app bundle executable: app rule wins!
        let withProc = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: "jira.example.com",
                process: "/Applications/Browser.app/Contents/MacOS/Browser",
                offline: true,
                store: store
            ))
        #expect(withProc.code == "OK")
        #expect(withProc.effective.exit == "Home")
        #expect(withProc.missingDiscriminators.isEmpty)

        // Exempted neverBlock domain clears policyUncertain.
        let exemptReply = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: "sub.exempt.example.com",
                process: "/Applications/Other.app",
                offline: true,
                store: store
            ))
        #expect(!exemptReply.policyUncertain)

        // TCP vs UDP narrowing on IPv4 target.
        let udpDirect = Rule(
            pattern: "203.0.113.0/24", match: .ip, target: .direct, listID: Self.listB,
            network: .udp)
        let tcpUdpStore = Store(
            tunnels: [office],
            rules: [udpDirect, ipRule],
            lists: [netList]
        )
        let noNet = try ControlDoctor.evaluate(
            ControlDoctorInput(target: "203.0.113.10", offline: true, store: tcpUdpStore))
        #expect(noNet.code == "MISSING_DISCRIMINATOR")
        #expect(noNet.missingDiscriminators == ["network"])
        #expect(noNet.tcp?.exit == "Office")
        #expect(noNet.udp?.exit == "Direct")

        let tcpOnly = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: "203.0.113.10", network: .tcp, offline: true, store: tcpUdpStore))
        #expect(tcpOnly.code == "OK")
        #expect(tcpOnly.effective.exit == "Office")
        #expect(tcpOnly.skipped.contains { $0.skipReason == .networkMismatch })
    }

    @Test func caseCGroupsLocalReservedPrivateDuplicatesAndAmbiguousNames() throws {
        let office = Self.makeTunnel(Self.officeID, name: "Shared", slot: 1, enabled: false)
        let home = Self.makeTunnel(Self.homeID, name: "Shared", slot: 2, enabled: true)
        let group = TunnelGroup(
            id: Self.groupID, name: "CorpGroup", members: [Self.officeID], policy: .firstLive)
        let groupList = RuleList(
            id: Self.listA, name: "DupList", target: .exit(.group(Self.groupID)))
        let secondList = RuleList(
            id: Self.listB, name: "DupList", target: .exit(.tunnel(Self.homeID)))
        let thirdList = RuleList(
            id: Self.listC, name: "Follow", target: .everythingElse)

        let groupRule = Rule(pattern: "jira.example.com", match: .exact, listID: Self.listA)
        let dupRule1 = Rule(pattern: "dup.example.com", match: .exact, listID: Self.listB)
        let dupRule2 = Rule(pattern: "dup.example.com", match: .exact, listID: Self.listB)
        let disabledRule = Rule(
            pattern: "off.example.com", match: .exact, listID: Self.listB, isEnabled: false)
        let missingTunnelRule = Rule(
            pattern: "orphan.example.com", match: .exact,
            target: .tunnel(UUID(uuidString: "00000000-0000-4000-8000-000000000099")!),
            listID: Self.listB)
        let carveOutIP = Rule(pattern: "10.8.0.0/24", match: .ip, listID: Self.listB)
        let followRule = Rule(pattern: "follow.example.com", match: .exact, listID: Self.listC)

        let store = Store(
            tunnels: [office, home],
            rules: [
                groupRule, dupRule1, dupRule2, disabledRule, missingTunnelRule, carveOutIP,
                followRule,
            ],
            defaultTunnelID: Self.homeID,
            groups: [group],
            lists: [groupList, secondList, thirdList]
        )

        // Group with 0 routed members -> groupNoRoutedMembers + simulation enables member tunnel.
        let groupReply = try ControlDoctor.evaluate(
            ControlDoctorInput(target: "jira.example.com", offline: true, store: store))
        #expect(groupReply.code == "GROUP_DISABLED")
        #expect(groupReply.configured?.skipReason == .groupNoRoutedMembers)
        #expect(groupReply.simulation?.enableTunnelId == Self.officeID)
        #expect(groupReply.simulation?.intendedRuleWins == true)
        #expect(groupReply.ambiguousNames.contains { $0.kind == "list" && $0.name == "DupList" })

        // Active group member resolution via groupStates.
        var activeStore = store
        activeStore.tunnels[0].isEnabled = true
        let activeGroupReply = try ControlDoctor.evaluate(
            ControlDoctorInput(
                target: "jira.example.com",
                offline: true,
                store: activeStore,
                groupStates: [
                    Self.groupID.uuidString.lowercased(): GroupState(
                        activeMember: Self.officeID.uuidString.lowercased())
                ]
            ))
        #expect(activeGroupReply.effective.groupId == Self.groupID)
        #expect(activeGroupReply.effective.memberTunnelId == Self.officeID)

        // Built-in local, reserved, private vs carved-out IP, disabledRule, tunnelMissing, duplicate, follow-default.
        let localReply = try ControlDoctor.evaluate(
            ControlDoctorInput(target: "printer.local", offline: true, store: store))
        #expect(localReply.effective.exit == "Direct")
        #expect(localReply.effective.reason == "built_in_local")

        let reservedReply = try ControlDoctor.evaluate(
            ControlDoctorInput(target: "127.0.0.1", offline: true, store: store))
        #expect(reservedReply.effective.exit == "Not routed")
        #expect(reservedReply.effective.reason == "excluded_from_tun")

        let privateReply = try ControlDoctor.evaluate(
            ControlDoctorInput(target: "192.168.1.25", offline: true, store: store))
        #expect(privateReply.effective.exit == "Direct")
        #expect(privateReply.effective.reason == "excluded_from_tun")

        let carvedReply = try ControlDoctor.evaluate(
            ControlDoctorInput(target: "10.8.0.5", offline: true, store: store))
        #expect(carvedReply.effective.exit == "Shared")
        #expect(carvedReply.ambiguousNames.contains { $0.kind == "tunnel" && $0.name == "Shared" })

        let dupReply = try ControlDoctor.evaluate(
            ControlDoctorInput(target: "dup.example.com", offline: true, store: store))
        #expect(dupReply.skipped.contains { $0.skipReason == .duplicate })

        let disabledReply = try ControlDoctor.evaluate(
            ControlDoctorInput(target: "off.example.com", offline: true, store: store))
        #expect(disabledReply.configured?.skipReason == .disabledRule)

        let missingReply = try ControlDoctor.evaluate(
            ControlDoctorInput(target: "orphan.example.com", offline: true, store: store))
        #expect(missingReply.configured?.skipReason == .tunnelMissing)

        let followReply = try ControlDoctor.evaluate(
            ControlDoctorInput(target: "follow.example.com", offline: true, store: store))
        #expect(followReply.effective.exit == "Shared")
        #expect(followReply.effective.reason == "matched_rule")
    }
}
