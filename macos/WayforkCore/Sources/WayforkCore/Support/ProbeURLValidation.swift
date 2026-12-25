import Darwin
import Foundation

/// Shared validation for `Settings.probeURL` / `RuntimePlan.probeURL` (D4):
/// used by both Settings UI and `PlanValidator`.
public enum ProbeURLValidation {
    public static let maxUTF8Bytes = 256

    public enum ValidationError: Error, Sendable, Equatable, CustomStringConvertible {
        case empty
        case tooLong
        case invalidCharacters
        case invalidScheme
        case containsFragment
        case containsUserinfo
        case missingHost
        case invalidHost
        case invalidPort
        case invalidURL

        public var description: String {
            switch self {
            case .empty: "Enter an HTTPS URL."
            case .tooLong: "Probe URL must be 256 bytes or fewer."
            case .invalidCharacters:
                "Probe URL must not contain whitespace or control characters."
            case .invalidScheme: "Probe URL must start with https://."
            case .containsFragment: "Probe URL must not contain a # fragment."
            case .containsUserinfo: "Probe URL must not contain a username or password."
            case .missingHost: "Probe URL must include a host."
            case .invalidHost: "Probe URL host is invalid."
            case .invalidPort: "Probe URL port must be between 1 and 65535."
            case .invalidURL: "Enter a valid HTTPS URL."
            }
        }
    }

    /// Validates `raw` and returns the normalized URL string (outer whitespace trimmed,
    /// scheme lowercased to `https://`, path and query case preserved).
    public static func validate(_ raw: String) -> Result<String, ValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard trimmed.utf8.count <= maxUTF8Bytes else { return .failure(.tooLong) }

        if trimmed.utf8.contains(where: { $0 <= 0x1F || $0 == 0x7F })
            || trimmed.contains(where: \.isWhitespace)
        {
            return .failure(.invalidCharacters)
        }
        if trimmed.contains("#") {
            return .failure(.containsFragment)
        }

        guard let schemeEnd = trimmed.range(of: "://") else {
            return .failure(.invalidScheme)
        }
        let scheme = trimmed[..<schemeEnd.lowerBound]
        guard scheme.lowercased() == "https" else {
            return .failure(.invalidScheme)
        }

        let afterScheme = trimmed[schemeEnd.upperBound...]
        let authorityEnd =
            afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" }) ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        let normalized = "https://" + afterScheme

        if authority.contains("@") {
            return .failure(.containsUserinfo)
        }
        if authority.contains("\\") {
            return .failure(.invalidHost)
        }
        guard !authority.isEmpty else {
            return .failure(.missingHost)
        }

        if authority.hasPrefix("[") {
            guard let closeBracket = authority.firstIndex(of: "]") else {
                return .failure(.invalidHost)
            }
            let ipv6Host = String(
                authority[authority.index(after: authority.startIndex)..<closeBracket])
            guard !ipv6Host.isEmpty, isValidIPv6(ipv6Host) else {
                return .failure(.invalidHost)
            }
            let tail = authority[authority.index(after: closeBracket)...]
            if !tail.isEmpty {
                guard tail.hasPrefix(":") else { return .failure(.invalidHost) }
                let portText = tail.dropFirst()
                guard isValidPort(portText) else { return .failure(.invalidPort) }
            }
        } else {
            if authority.contains("[") || authority.contains("]") {
                return .failure(.invalidHost)
            }
            if let colon = authority.firstIndex(of: ":") {
                let host = authority[..<colon]
                guard !host.isEmpty else { return .failure(.missingHost) }
                let portText = authority[authority.index(after: colon)...]
                guard !portText.contains(":") else { return .failure(.invalidHost) }
                guard isValidPort(portText) else { return .failure(.invalidPort) }
            }
        }

        guard let components = URLComponents(string: normalized),
            components.scheme == "https",
            let host = components.host, !host.isEmpty,
            components.user == nil,
            components.password == nil,
            components.fragment == nil
        else {
            return .failure(.invalidURL)
        }

        return .success(normalized)
    }

    private static func isValidPort(_ text: Substring) -> Bool {
        guard !text.isEmpty, text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
            let port = Int(text)
        else { return false }
        return (1...65535).contains(port)
    }

    private static func isValidIPv6(_ host: String) -> Bool {
        var addr = in6_addr()
        return host.withCString { inet_pton(AF_INET6, $0, &addr) == 1 }
    }
}
