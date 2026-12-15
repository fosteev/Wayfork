import Foundation
import WayforkCore

/// A validated on-demand probe request ready to send to sing-box's Clash API
/// (docs/design/05-daemon.md, "Tunnel latency").
public struct ValidatedProbe: Sendable, Hashable {
    public var host: String
    public var exitTag: String
    public var isGroup: Bool

    public init(host: String, exitTag: String, isGroup: Bool) {
        self.host = host
        self.exitTag = exitTag
        self.isGroup = isGroup
    }

    /// The HTTPS URL sing-box probes through `exitTag`.
    public var probeURL: String { "https://\(host)/" }
}

/// Validates and classifies on-demand host probes in `WayforkDaemonCore` so every rule is
/// unit-tested without privileges or network access.
public enum ProbeValidation {
    /// Rejects non-hostnames (URLs, wildcards, IPs, paths, ports, whitespace) and unknown
    /// or inactive outbound tags.
    public static func validate(
        _ request: ProbeRequest,
        routedTunnels: Set<String>,
        routedGroups: Set<String>
    ) -> Result<ValidatedProbe, ProbeErrorKind> {
        guard let host = normalizedHost(request.host) else {
            return .failure(.invalidHost)
        }
        if request.exitTag == "direct" {
            return .success(ValidatedProbe(host: host, exitTag: "direct", isGroup: false))
        }
        if let tunnelID = Tunnel.tunnelID(fromOutboundTag: request.exitTag) {
            guard routedTunnels.contains(tunnelID) else { return .failure(.invalidExit) }
            return .success(
                ValidatedProbe(host: host, exitTag: request.exitTag, isGroup: false))
        }
        if let groupID = TunnelGroup.groupID(fromOutboundTag: request.exitTag) {
            guard routedGroups.contains(groupID) else { return .failure(.invalidExit) }
            return .success(
                ValidatedProbe(host: host, exitTag: request.exitTag, isGroup: true))
        }
        return .failure(.invalidExit)
    }

    /// Strict concrete hostname check: rejects schemes, slashes, ports, wildcards,
    /// whitespace, single-label names, and IP literals.
    public static func normalizedHost(_ raw: String) -> String? {
        guard !raw.isEmpty,
            raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.contains("://"),
            !raw.contains("/"),
            !raw.contains(":"),
            !raw.contains("*"),
            !raw.contains("?"),
            !raw.contains("#"),
            !raw.contains("@"),
            !raw.contains(where: \.isWhitespace)
        else { return nil }
        guard let normalized = try? RulePattern.normalize(raw, match: .exact),
            normalized.contains(".")
        else { return nil }
        return normalized
    }

    /// Extracts sing-box's JSON `{"message": "..."}` error text when present.
    public static func decodeErrorMessage(_ data: Data?) -> String? {
        guard let data, !data.isEmpty else { return nil }
        struct Body: Decodable { var message: String? }
        guard
            let text = try? JSONDecoder().decode(Body.self, from: data).message?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty
        else { return nil }
        return text
    }

    /// Maps an HTTP status or transport failure from `/proxies/<tag>/delay` into a
    /// `ProbeErrorKind` and short diagnostic message.
    public static func classifyFailure(
        statusCode: Int?,
        body: Data?,
        timedOut: Bool = false,
        fallbackMessage: String? = nil
    ) -> (ProbeErrorKind, String?) {
        let bodyMessage = decodeErrorMessage(body)
        let detail = bodyMessage ?? statusCode.map { "http \($0)" } ?? fallbackMessage
        if timedOut || statusCode == 504 {
            return (.timeout, detail)
        }
        if let lower = bodyMessage?.lowercased(),
            lower.contains("timeout") || lower.contains("deadline exceeded")
        {
            return (.timeout, detail)
        }
        return (.failed, detail)
    }
}
