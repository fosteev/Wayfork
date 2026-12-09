import Foundation
import Testing

@testable import WayforkCore

/// `fixtures/links/subscription.json`: bodies every client decodes into the same links and
/// skipped lines, or refuses with the same error. Regenerate the recorded results with
/// `WAYFORK_UPDATE_GOLDEN=1 swift test` after an intentional change.
private struct SubscriptionFixtures: Codable {
    struct Link: Codable, Equatable {
        var line: Int
        var kind: String
        var name: String
        var server: String
        var port: Int
    }

    struct Skipped: Codable, Equatable {
        var line: Int
        var reason: String
    }

    struct Notice: Codable, Equatable {
        var line: Int
        var text: String
    }

    struct Expected: Codable, Equatable {
        var links: [Link]
        var skipped: [Skipped]
        var notices: [Notice]
    }

    struct RecordedError: Codable, Equatable {
        var `case`: String
        var message: String
    }

    struct Case: Codable {
        var name: String
        var body: String
        var expected: Expected?
        var error: RecordedError?
    }

    var cases: [Case]
}

@Test func subscriptionFixturesDecodeAsRecorded() throws {
    let update = ProcessInfo.processInfo.environment["WAYFORK_UPDATE_GOLDEN"] != nil
    let url = Fixtures.url("links/subscription.json")
    var fixtures = try JSONCoding.decoder.decode(
        SubscriptionFixtures.self, from: Data(contentsOf: url))
    for index in fixtures.cases.indices {
        let testCase = fixtures.cases[index]
        var expected: SubscriptionFixtures.Expected?
        var error: SubscriptionFixtures.RecordedError?
        do {
            let entries = try SubscriptionDecoder.decode(testCase.body)
            expected = SubscriptionFixtures.Expected(
                links: entries.compactMap { entry in
                    guard case .link(let link, let line, _) = entry else { return nil }
                    return SubscriptionFixtures.Link(
                        line: line, kind: kindName(link), name: link.name,
                        server: link.server, port: link.port)
                },
                skipped: entries.compactMap { entry in
                    guard case .skipped(let line, let reason) = entry else { return nil }
                    return SubscriptionFixtures.Skipped(line: line, reason: reason)
                },
                notices: entries.compactMap { entry in
                    guard case .notice(let line, let text) = entry else { return nil }
                    return SubscriptionFixtures.Notice(line: line, text: text)
                })
        } catch ProxyLinkError.invalid(let message) {
            error = SubscriptionFixtures.RecordedError(case: "invalid", message: message)
        } catch ProxyLinkError.unsupported(let message) {
            error = SubscriptionFixtures.RecordedError(case: "unsupported", message: message)
        }
        if update {
            fixtures.cases[index].expected = expected
            fixtures.cases[index].error = error
        } else {
            #expect(expected == testCase.expected, "\(testCase.name)")
            #expect(error == testCase.error, "\(testCase.name)")
            #expect(testCase.expected != nil || testCase.error != nil, "\(testCase.name)")
        }
    }
    if update {
        let data = try JSONCoding.prettyEncoder.encode(fixtures)
        try (String(decoding: data, as: UTF8.self) + "\n").write(
            to: url, atomically: true, encoding: .utf8)
    }
}

@Test func subscriptionEntriesKeepTheOriginalLine() throws {
    let uri = "trojan://fake-password@tls.example.net:443#DE"
    let entries = try SubscriptionDecoder.decode("  \(uri)  \n")
    #expect(entries.count == 1)
    guard case .link(.trojan(let result), let line, let recorded) = entries[0] else {
        Issue.record("expected a trojan link")
        return
    }
    #expect(line == 1)
    #expect(recorded == uri)
    #expect(result.name == "DE")
}

@Test func subscriptionURLDetection() {
    #expect(SubscriptionDecoder.isURL(" https://example.net/sub#Name "))
    #expect(SubscriptionDecoder.isURL("HTTP://example.net/sub"))
    #expect(!SubscriptionDecoder.isURL("vless://x@example.net:443"))
    #expect(!SubscriptionDecoder.isURL(""))
}

/// `fixtures/links/device-id.json`: the `x-hwid` every client derives from a machine ID and
/// a subscription host.
private struct DeviceIDFixtures: Codable {
    struct Case: Codable {
        var name: String
        var machineID: String
        var host: String
        var expected: String
    }

    var cases: [Case]
}

@Test func deviceIDFixturesDeriveAsRecorded() throws {
    let update = ProcessInfo.processInfo.environment["WAYFORK_UPDATE_GOLDEN"] != nil
    let url = Fixtures.url("links/device-id.json")
    var fixtures = try JSONCoding.decoder.decode(DeviceIDFixtures.self, from: Data(contentsOf: url))
    for index in fixtures.cases.indices {
        let testCase = fixtures.cases[index]
        let derived = SubscriptionDeviceID.derive(
            machineID: testCase.machineID, host: testCase.host)
        if update {
            fixtures.cases[index].expected = derived
        } else {
            #expect(derived == testCase.expected, "\(testCase.name)")
        }
    }
    if update {
        let data = try JSONCoding.prettyEncoder.encode(fixtures)
        try (String(decoding: data, as: UTF8.self) + "\n").write(
            to: url, atomically: true, encoding: .utf8)
    }
}

@Test func deviceIDIgnoresCaseAndWhitespaceButNotTheHost() {
    let plain = SubscriptionDeviceID.derive(machineID: "abc-1", host: "sub.example.net")
    #expect(plain.count == 32)
    #expect(plain.allSatisfy { $0.isHexDigit && !$0.isUppercase })
    #expect(SubscriptionDeviceID.derive(machineID: " ABC-1\n", host: "SUB.example.net") == plain)
    #expect(SubscriptionDeviceID.derive(machineID: "abc-1", host: "other.example.net") != plain)
}

@Test func deviceHeadersCarryTheDerivedIDAndSkipWhatIsUnknown() {
    let facts = DeviceFacts(
        machineID: "abc-1", os: "macOS", osVersion: "15.5", model: "Mac14,2")
    #expect(
        facts.headers(host: "sub.example.net") == [
            "x-hwid": SubscriptionDeviceID.derive(machineID: "abc-1", host: "sub.example.net"),
            "x-device-os": "macOS",
            "x-ver-os": "15.5",
            "x-device-model": "Mac14,2",
        ])
    let unknown = DeviceFacts(machineID: nil, os: "macOS", osVersion: "15.5", model: nil)
    #expect(
        unknown.headers(host: "sub.example.net") == ["x-device-os": "macOS", "x-ver-os": "15.5"])
}

@Test func currentDeviceFactsReadThisMac() {
    let facts = DeviceFacts.current()
    #expect(facts.os == "macOS")
    #expect(facts.machineID?.isEmpty == false)
    #expect(facts.model?.isEmpty == false)
    #expect(facts.osVersion.split(separator: ".").count >= 2)
}

@Test func deviceLimitStatusFromResponseHeaders() {
    func status(_ headers: [String: String]) -> DeviceLimitStatus {
        DeviceLimitStatus { name in headers.first { $0.key.lowercased() == name }?.value }
    }
    #expect(status([:]) == .none)
    #expect(status(["x-hwid-active": "true", "x-hwid-limit": "true"]) == .none)
    #expect(status(["x-hwid-not-supported": "TRUE"]) == .rejected)
    #expect(
        status(["X-HWID-Max-Devices-Reached": "true", "x-hwid-not-supported": "true"])
            == .limitReached)
    #expect(status(["x-hwid-not-supported": "false"]) == .none)
}

@Test func placeholderServersAreNotices() {
    for server in ["0.0.0.0", "127.0.0.1", "127.8.9.10", "::", "[::]", "::1", "[::1]"] {
        #expect(SubscriptionDecoder.isPlaceholder(server), "\(server)")
    }
    for server in [
        "1.1.1.1", "0.0.0.1", "128.0.0.1", "::2", "example.net", "0.0.0.0.example.net", "127.1",
    ] {
        #expect(!SubscriptionDecoder.isPlaceholder(server), "\(server)")
    }
}

@Test func subscriptionFetcherRefusesPlainHTTP() async {
    await #expect(throws: ProxyLinkError.unsupported("subscriptions must use https")) {
        try await SubscriptionFetcher.fetch(URL(string: "http://example.net/sub")!)
    }
}

private func kindName(_ link: ProxyLink) -> String {
    switch link {
    case .vless: "vless"
    case .shadowsocks: "shadowsocks"
    case .trojan: "trojan"
    case .vmess: "vmess"
    }
}
