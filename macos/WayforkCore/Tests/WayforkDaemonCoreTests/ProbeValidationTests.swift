import Foundation
import Testing
import WayforkCore

@testable import WayforkDaemonCore

@Test func probeValidationAcceptsValidHostsAndExits() {
    let tunnels: Set<String> = ["t1"]
    let groups: Set<String> = ["g1"]

    let direct = ProbeValidation.validate(
        ProbeRequest(host: "Example.COM", exitTag: "direct"),
        routedTunnels: tunnels,
        routedGroups: groups
    )
    #expect(
        direct == .success(ValidatedProbe(host: "example.com", exitTag: "direct", isGroup: false)))
    if case .success(let v) = direct {
        #expect(v.probeURL == "https://example.com/")
    }

    let tunnel = ProbeValidation.validate(
        ProbeRequest(host: "sub.example.com", exitTag: "t-t1"),
        routedTunnels: tunnels,
        routedGroups: groups
    )
    #expect(
        tunnel == .success(ValidatedProbe(host: "sub.example.com", exitTag: "t-t1", isGroup: false))
    )

    let group = ProbeValidation.validate(
        ProbeRequest(host: "example.com", exitTag: "g-g1"),
        routedTunnels: tunnels,
        routedGroups: groups
    )
    #expect(group == .success(ValidatedProbe(host: "example.com", exitTag: "g-g1", isGroup: true)))
}

@Test func probeValidationRejectsBadHostsAndUnknownExits() {
    let tunnels: Set<String> = ["t1"]
    let groups: Set<String> = ["g1"]

    for badHost in [
        "", " ", " example.com", "https://example.com", "example.com/path",
        "example.com:443", "*.example.com", "localhost", "1.1.1.1", "example.com?a=1",
    ] {
        let res = ProbeValidation.validate(
            ProbeRequest(host: badHost, exitTag: "direct"),
            routedTunnels: tunnels,
            routedGroups: groups
        )
        #expect(res == .failure(.invalidHost), "expected invalidHost for \(badHost)")
    }

    for badExit in ["", "t-missing", "g-missing", "block", "other", "t-", "g-"] {
        let res = ProbeValidation.validate(
            ProbeRequest(host: "example.com", exitTag: badExit),
            routedTunnels: tunnels,
            routedGroups: groups
        )
        #expect(res == .failure(.invalidExit), "expected invalidExit for \(badExit)")
    }
}

@Test func probeFailureClassification() {
    let timeoutHTTP = ProbeValidation.classifyFailure(statusCode: 504, body: nil)
    #expect(timeoutHTTP.0 == .timeout)

    let timeoutBody = ProbeValidation.classifyFailure(
        statusCode: 503,
        body: Data(#"{"message":"Get https://example.com/: context deadline exceeded"}"#.utf8)
    )
    #expect(timeoutBody.0 == .timeout)
    #expect(timeoutBody.1?.contains("deadline exceeded") == true)

    let refused = ProbeValidation.classifyFailure(
        statusCode: 503,
        body: Data(#"{"message":"connection refused"}"#.utf8)
    )
    #expect(refused.0 == .failed)
    #expect(refused.1 == "connection refused")

    let urlTimeout = ProbeValidation.classifyFailure(
        statusCode: nil, body: nil, timedOut: true, fallbackMessage: "timed out")
    #expect(urlTimeout.0 == .timeout)
}

@Test func ruleProbeHostExtractsTestableHostnames() {
    let exact = Rule(pattern: "api.example.com", match: .exact)
    let suffix = Rule(pattern: "example.com", match: .suffix)
    let leadingWildcard = Rule(pattern: "*.example.com", match: .wildcard)
    let midWildcard = Rule(pattern: "cdn-*.example.com", match: .wildcard)
    let doubleWildcard = Rule(pattern: "*.*.example.com", match: .wildcard)
    let singleLabel = Rule(pattern: "localhost", match: .exact)
    let ip = Rule(pattern: "10.0.0.0/24", match: .ip)
    let app = Rule(pattern: "/Applications/Safari.app", match: .app)

    #expect(exact.probeHost == "api.example.com")
    #expect(suffix.probeHost == "example.com")
    #expect(leadingWildcard.probeHost == "example.com")
    #expect(midWildcard.probeHost == nil)
    #expect(doubleWildcard.probeHost == nil)
    #expect(singleLabel.probeHost == nil)
    #expect(ip.probeHost == nil)
    #expect(app.probeHost == nil)
}

@Test func probeWireRoundTrip() throws {
    let req = ProbeRequest(host: "example.com", exitTag: "g-abc")
    let decodedReq = try XPCCodec.decode(ProbeRequest.self, from: try XPCCodec.encode(req))
    #expect(decodedReq == req)

    let ok = ProbeResult.success(milliseconds: 212, activeMember: "t1")
    let decodedOk = try XPCCodec.decode(ProbeResult.self, from: try XPCCodec.encode(ok))
    #expect(decodedOk == ok)

    let fail = ProbeResult.failure(.timeout, message: "deadline exceeded")
    let decodedFail = try XPCCodec.decode(ProbeResult.self, from: try XPCCodec.encode(fail))
    #expect(decodedFail == fail)
}
