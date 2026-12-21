import Foundation
import Testing
import WayforkCore

@testable import WayforkDaemonCore

@Suite("ConnectionObservation")
struct ConnectionObservationTests {
    private let tunnelID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    private let secondTunnelID = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    private let groupID = UUID(uuidString: "00000000-0000-4000-8000-000000000011")!
    private let t0 = Date(timeIntervalSince1970: 1_797_846_120)  // 2026-12-20T09:42:00Z

    @Test func decodesStartTimestampAndGroupMemberChains() throws {
        let json = """
            {
              "connections": [
                {
                  "id": "c1",
                  "chains": ["g-00000000-0000-4000-8000-000000000011", "t-00000000-0000-4000-8000-000000000001"],
                  "upload": 120,
                  "download": 480,
                  "start": "2026-12-20T09:42:00.250Z",
                  "metadata": {
                    "network": "tcp",
                    "host": "jira.example.com",
                    "destinationIP": "203.0.113.10",
                    "processPath": "/Applications/Example.app/Contents/MacOS/Example"
                  }
                },
                {
                  "id": "c2",
                  "chains": ["direct"],
                  "upload": 10,
                  "download": 20,
                  "metadata": {
                    "network": "udp",
                    "host": "other.example.com"
                  }
                }
              ]
            }
            """
        let decoded = try ClashConnections.decode(Data(json.utf8))
        #expect(decoded.connections.count == 2)

        let first = decoded.connections[0]
        #expect(first.start != nil)
        #expect(first.groupID == groupID.uuidString.lowercased())
        #expect(first.tunnelID == tunnelID.uuidString.lowercased())
        #expect(first.memberTunnelID == tunnelID.uuidString.lowercased())
        #expect(first.exitTag == "g-\(groupID.uuidString.lowercased())")

        let second = decoded.connections[1]
        #expect(second.start == nil)
        #expect(second.groupID == nil)
        #expect(second.memberTunnelID == nil)
        #expect(second.exitTag == "direct")
    }

    @Test func filtersByTargetProcessNetworkSinceAndPlanGeneration() {
        let tid = tunnelID.uuidString.lowercased()
        let gid = groupID.uuidString.lowercased()
        let matching = ClashConnection(
            id: "1",
            chains: ["g-\(gid)", "t-\(tid)"],
            upload: 100,
            download: 200,
            network: "tcp",
            host: "jira.example.com",
            destinationIP: "203.0.113.10",
            processPath: "/Applications/Browser.app/Contents/MacOS/Browser",
            start: t0.addingTimeInterval(2)
        )
        let preChange = ClashConnection(
            id: "2",
            chains: ["direct"],
            upload: 50,
            download: 50,
            network: "tcp",
            host: "jira.example.com",
            processPath: "/Applications/Browser.app/Contents/MacOS/Browser",
            start: t0.addingTimeInterval(-5)
        )
        let unrelated = ClashConnection(
            id: "3",
            chains: ["direct"],
            upload: 50,
            download: 50,
            network: "tcp",
            host: "secret.example.com",
            processPath: "/Applications/Other.app/Contents/MacOS/Other",
            start: t0.addingTimeInterval(3)
        )

        let snap = ConnectionObservationSnapshot(
            connections: [preChange, unrelated, matching],
            sampledAt: t0.addingTimeInterval(5),
            planHash: "plan-v2",
            generation: 4
        )

        let okReply = ConnectionObservationFilter.filter(
            snapshot: snap,
            request: ConnectionObserveRequest(
                target: "jira.example.com",
                processPath: "/Applications/Browser.app",
                network: .tcp,
                since: t0,
                expectedPlanHash: "plan-v2",
                minGeneration: 4,
                changeId: "chg_v1_0001"
            ),
            now: t0.addingTimeInterval(6)
        )
        #expect(!okReply.ambiguous)
        #expect(okReply.observed?.exitTag == "g-\(gid)")
        #expect(okReply.observed?.groupId == gid)
        #expect(okReply.observed?.memberTunnelId == tid)
        #expect(okReply.observed?.tunnelId == nil)
        #expect(okReply.observed?.network == "tcp")
        #expect(okReply.observed?.ageMs == 4000)
        #expect(okReply.observed?.planHash == "plan-v2")
        #expect(okReply.observed?.changeId == "chg_v1_0001")

        // Stale planHash rejected
        let stalePlan = ConnectionObservationFilter.filter(
            snapshot: snap,
            request: ConnectionObserveRequest(
                target: "jira.example.com",
                expectedPlanHash: "plan-v3"
            ),
            now: t0.addingTimeInterval(6)
        )
        #expect(stalePlan.observed == nil)
        #expect(!stalePlan.ambiguous)

        // Expired snapshot (>60 s) rejected
        let expired = ConnectionObservationFilter.filter(
            snapshot: snap,
            request: ConnectionObserveRequest(target: "jira.example.com"),
            now: t0.addingTimeInterval(70)
        )
        #expect(expired.observed == nil)

        // Pre-change only flow rejected when since excludes matching
        let onlyPreChange = ConnectionObservationSnapshot(
            connections: [preChange],
            sampledAt: t0.addingTimeInterval(5),
            planHash: "plan-v2",
            generation: 4
        )
        let preOnlyReply = ConnectionObservationFilter.filter(
            snapshot: onlyPreChange,
            request: ConnectionObserveRequest(target: "jira.example.com", since: t0),
            now: t0.addingTimeInterval(6)
        )
        #expect(preOnlyReply.observed == nil)

        // Prefix-boundary safety: Browser.app 2 must not match Browser.app
        let lookalike = ClashConnection(
            id: "4",
            chains: ["t-\(tid)"],
            upload: 1,
            download: 1,
            network: "tcp",
            host: "jira.example.com",
            processPath: "/Applications/Browser.app 2/Contents/MacOS/Browser",
            start: t0.addingTimeInterval(2)
        )
        let lookalikeSnap = ConnectionObservationSnapshot(
            connections: [lookalike],
            sampledAt: t0.addingTimeInterval(3),
            planHash: "plan-v2",
            generation: 4
        )
        let lookalikeReply = ConnectionObservationFilter.filter(
            snapshot: lookalikeSnap,
            request: ConnectionObserveRequest(
                target: "jira.example.com",
                processPath: "/Applications/Browser.app"
            ),
            now: t0.addingTimeInterval(4)
        )
        #expect(lookalikeReply.observed == nil)
    }

    @Test func rejectsAmbiguousConcurrentFlowsAcrossDifferentExits() {
        let tid1 = tunnelID.uuidString.lowercased()
        let tid2 = secondTunnelID.uuidString.lowercased()
        let flowA = ClashConnection(
            id: "a",
            chains: ["t-\(tid1)"],
            upload: 10,
            download: 10,
            network: "tcp",
            host: "jira.example.com",
            start: t0.addingTimeInterval(1)
        )
        let flowB = ClashConnection(
            id: "b",
            chains: ["t-\(tid2)"],
            upload: 10,
            download: 10,
            network: "udp",
            host: "jira.example.com",
            start: t0.addingTimeInterval(2)
        )
        let snap = ConnectionObservationSnapshot(
            connections: [flowA, flowB],
            sampledAt: t0.addingTimeInterval(3),
            planHash: "plan-v2",
            generation: 2
        )

        let ambiguous = ConnectionObservationFilter.filter(
            snapshot: snap,
            request: ConnectionObserveRequest(target: "jira.example.com"),
            now: t0.addingTimeInterval(4)
        )
        #expect(ambiguous.ambiguous)
        #expect(ambiguous.observed == nil)

        // Disambiguating by --network resolves deterministically
        let tcpOnly = ConnectionObservationFilter.filter(
            snapshot: snap,
            request: ConnectionObserveRequest(target: "jira.example.com", network: .tcp),
            now: t0.addingTimeInterval(4)
        )
        #expect(!tcpOnly.ambiguous)
        #expect(tcpOnly.observed?.tunnelId == tid1)
    }
}
