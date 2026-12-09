import CryptoKit
import Foundation
import IOKit

/// The device ID a subscription fetch sends as `x-hwid` (docs/design/04-tunnels.md,
/// "Device ID and provider notices"). Derived on every fetch, never stored: the same
/// machine and provider host always give the same ID, two hosts give unrelated ones, and
/// the raw machine ID never leaves the computer.
public enum SubscriptionDeviceID {
    static let label = "wayfork-hwid-v1"
    static let length = 32

    public static func derive(machineID: String, host: String) -> String {
        var input = Data(label.utf8)
        input.append(0)
        input.append(
            contentsOf: machineID.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased().utf8)
        input.append(0)
        input.append(
            contentsOf: host.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased().utf8)
        let hex = SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(length))
    }
}

/// What the device headers say about this computer. `machineID` is nil when it cannot be
/// read; the fetch then goes out without `x-hwid`.
public struct DeviceFacts: Sendable, Equatable {
    public var machineID: String?
    public var os: String
    public var osVersion: String
    public var model: String?

    public init(machineID: String?, os: String, osVersion: String, model: String?) {
        self.machineID = machineID
        self.os = os
        self.osVersion = osVersion
        self.model = model
    }

    /// The Remnawave / Happ device header set for a fetch from `host`. Only `x-hwid` is
    /// required by the panels; the rest label the device in the provider's device list.
    public func headers(host: String) -> [String: String] {
        var result = ["x-device-os": os, "x-ver-os": osVersion]
        if let machineID, !machineID.isEmpty {
            result["x-hwid"] = SubscriptionDeviceID.derive(machineID: machineID, host: host)
        }
        if let model, !model.isEmpty { result["x-device-model"] = model }
        return result
    }

    /// This Mac: `IOPlatformUUID`, `hw.model` and the macOS version.
    public static func current() -> DeviceFacts {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var osVersion = "\(version.majorVersion).\(version.minorVersion)"
        if version.patchVersion > 0 { osVersion += ".\(version.patchVersion)" }
        return DeviceFacts(
            machineID: platformUUID(), os: "macOS", osVersion: osVersion, model: hardwareModel())
    }

    private static func platformUUID() -> String? {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let property = IORegistryEntryCreateCFProperty(
            service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)
        return property?.takeRetainedValue() as? String
    }

    private static func hardwareModel() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}

/// The panel's verdict on the device, from the `x-hwid-*` response headers.
public enum DeviceLimitStatus: Sendable, Equatable {
    case none
    /// `x-hwid-max-devices-reached: true`.
    case limitReached
    /// `x-hwid-not-supported: true`: the panel did not accept the device ID (or got none).
    case rejected

    /// Reads the status from response headers; names and values compare case-insensitively.
    public init(header: (String) -> String?) {
        func isTrue(_ name: String) -> Bool {
            header(name)?.trimmingCharacters(in: .whitespaces).lowercased() == "true"
        }
        if isTrue("x-hwid-max-devices-reached") {
            self = .limitReached
        } else if isTrue("x-hwid-not-supported") {
            self = .rejected
        } else {
            self = .none
        }
    }
}

/// A fetched subscription: the body for `SubscriptionDecoder` and the device verdict.
public struct SubscriptionResponse: Sendable, Equatable {
    public var body: String
    public var deviceLimit: DeviceLimitStatus
    /// Whether the request carried `x-hwid`; false only when the machine ID was unreadable.
    public var sentDeviceID: Bool

    public init(body: String, deviceLimit: DeviceLimitStatus, sentDeviceID: Bool) {
        self.body = body
        self.deviceLimit = deviceLimit
        self.sentDeviceID = sentDeviceID
    }
}
