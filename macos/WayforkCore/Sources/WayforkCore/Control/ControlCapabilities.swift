import Foundation

public struct ControlEmptyPayload: Codable, Sendable, Hashable {
    public init() {}
}

public struct ControlEnvelope<Payload: Codable & Sendable>: Codable, Sendable {
    public var schemaVersion: Int
    public var ok: Bool
    public var code: String
    public var payload: Payload

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, ok, code
    }

    public init(
        schemaVersion: Int = ControlCatalog.currentSchemaVersion,
        ok: Bool = true,
        code: String = "OK",
        payload: Payload
    ) {
        self.schemaVersion = schemaVersion
        self.ok = ok
        self.code = code
        self.payload = payload
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        ok = try container.decode(Bool.self, forKey: .ok)
        code = try container.decode(String.self, forKey: .code)
        payload = try Payload(from: decoder)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(ok, forKey: .ok)
        try container.encode(code, forKey: .code)
        try payload.encode(to: encoder)
    }
}

public struct ControlErrorEnvelope: Codable, Sendable, Hashable {
    public var schemaVersion: Int
    public var ok: Bool
    public var code: String
    public var message: String
    public var detail: String?
    public var recovery: String?
    public var writesPerformed: Bool?

    public init(
        schemaVersion: Int = ControlCatalog.currentSchemaVersion,
        ok: Bool = false,
        code: String,
        message: String,
        detail: String? = nil,
        recovery: String? = nil,
        writesPerformed: Bool? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.ok = ok
        self.code = code
        self.message = message
        self.detail = detail
        self.recovery = recovery
        self.writesPerformed = writesPerformed
    }
}

public struct ControlUnavailableOperation: Codable, Sendable, Hashable {
    public var op: String
    public var reason: String
    public var detail: String

    public init(op: String, reason: String, detail: String) {
        self.op = op
        self.reason = reason
        self.detail = detail
    }
}

public struct ControlCapabilitiesReply: Codable, Sendable, Hashable {
    public var schemaVersion: Int
    public var ok: Bool
    public var code: String
    public var cliVersion: String?
    public var cliPath: String?
    public var appVersion: String
    public var appBundlePath: String
    public var helperVersion: String?
    public var helperState: String
    public var protocolVersion: Int
    public var appProtocolVersion: Int?
    public var requiredProtocolVersion: Int?
    public var catalogVersion: String
    public var platform: String
    public var staleCliWarning: String?
    public var supportedOps: [String]
    public var unavailableOps: [ControlUnavailableOperation]
    public var supportedWriteFeatures: [String]

    public init(
        schemaVersion: Int,
        ok: Bool,
        code: String,
        cliVersion: String?,
        cliPath: String?,
        appVersion: String,
        appBundlePath: String,
        helperVersion: String?,
        helperState: String,
        protocolVersion: Int,
        appProtocolVersion: Int? = nil,
        requiredProtocolVersion: Int? = nil,
        catalogVersion: String,
        platform: String,
        staleCliWarning: String?,
        supportedOps: [String],
        unavailableOps: [ControlUnavailableOperation],
        supportedWriteFeatures: [String]
    ) {
        self.schemaVersion = schemaVersion
        self.ok = ok
        self.code = code
        self.cliVersion = cliVersion
        self.cliPath = cliPath
        self.appVersion = appVersion
        self.appBundlePath = appBundlePath
        self.helperVersion = helperVersion
        self.helperState = helperState
        self.protocolVersion = protocolVersion
        self.appProtocolVersion = appProtocolVersion
        self.requiredProtocolVersion = requiredProtocolVersion
        self.catalogVersion = catalogVersion
        self.platform = platform
        self.staleCliWarning = staleCliWarning
        self.supportedOps = supportedOps
        self.unavailableOps = unavailableOps
        self.supportedWriteFeatures = supportedWriteFeatures
    }

    public func supports(operation method: String) -> Bool {
        supportedOps.contains(method)
    }

    public var hasHelperMismatch: Bool {
        guard let helperVersion, !helperVersion.isEmpty else { return false }
        return helperVersion != appVersion
    }

    public var bundledCLIPath: String {
        appBundlePath + "/Contents/Resources/bin/wayforkctl"
    }
}

public enum ControlRegistry {
    public static let macosRegisteredMethods: Set<ControlMethod> = Set(ControlMethod.allCases)

    public static func catalogMethod(for method: ControlMethod) -> String {
        switch method {
        case .capabilities: "capabilities"
        case .doctor: "doctor"
        case .probe: "probe"
        case .status: "status"
        case .failed: "failed.list"
        case .listsList: "lists.inspect"
        case .listsSet: "lists.set"
        case .rulesList: "rules.inspect"
        case .rulesAdd: "rules.add"
        case .rulesRemove: "rules.remove"
        case .logLevelSet: "log-level"
        case .confirm: "confirm"
        case .revert: "revert"
        case .reconnect: "tunnels.retry"
        case .tunnelsEnable: "tunnels.enable"
        case .tunnelsDisable: "tunnels.disable"
        case .changesInspect: "changes.inspect"
        }
    }

    public static func catalogOperation(
        for method: ControlMethod,
        in catalog: ControlCatalog = .shared
    ) -> ControlOperationSpec? {
        catalog.operation(matching: catalogMethod(for: method))
    }
}

public enum ControlCapabilities {
    public static let currentProtocolVersion = 2
    public static let macosSupportedWriteFeatures = ["lists", "networkScope", "guarded_changes_v1"]
    private static let macosLocalCLIOps: Set<String> = ["help", "logs"]

    public static func build(
        cliVersion: String? = nil,
        cliPath: String? = nil,
        appVersion: String,
        appBundlePath: String,
        helperVersion: String?,
        helperState: String,
        registeredMethods: Set<ControlMethod> = ControlRegistry.macosRegisteredMethods,
        catalog: ControlCatalog = .shared,
        platform: String = "macos"
    ) -> ControlCapabilitiesReply {
        let registeredOpNames = Set(registeredMethods.map(ControlRegistry.catalogMethod(for:)))
        let enabledNames = registeredOpNames.union(platform == "macos" ? macosLocalCLIOps : [])

        var supportedOps: [String] = []
        var unavailableOps: [ControlUnavailableOperation] = []

        if registeredMethods.contains(.capabilities) {
            supportedOps.append("capabilities")
        }
        for op in catalog.operations {
            if enabledNames.contains(op.method) && op.platforms.contains(platform) {
                supportedOps.append(op.method)
            } else if !op.platforms.contains(platform) {
                unavailableOps.append(
                    ControlUnavailableOperation(
                        op: op.method,
                        reason: "PLATFORM_UNSUPPORTED",
                        detail: "Supported only on \(op.platforms.joined(separator: ", "))."
                    ))
            } else {
                unavailableOps.append(
                    ControlUnavailableOperation(
                        op: op.method,
                        reason: "NOT_IMPLEMENTED_YET",
                        detail: "Not yet registered by the running \(platform) app."
                    ))
            }
        }

        let bundled = appBundlePath + "/Contents/Resources/bin/wayforkctl"
        let staleCliWarning: String?
        if let cliVersion, !cliVersion.isEmpty, cliVersion != appVersion {
            staleCliWarning =
                "CLI version \(cliVersion) differs from running app version \(appVersion); prefer \(bundled)."
        } else if let cliPath, !cliPath.isEmpty, !appBundlePath.isEmpty,
            cliPath != bundled, !cliPath.contains("/.build/")
        {
            staleCliWarning =
                "Invoked CLI at \(cliPath) differs from bundled CLI; prefer \(bundled)."
        } else {
            staleCliWarning = nil
        }

        return ControlCapabilitiesReply(
            schemaVersion: catalog.schemaVersion,
            ok: true,
            code: "OK",
            cliVersion: cliVersion,
            cliPath: cliPath,
            appVersion: appVersion,
            appBundlePath: appBundlePath,
            helperVersion: helperVersion,
            helperState: helperState,
            protocolVersion: currentProtocolVersion,
            catalogVersion: catalog.catalogVersion,
            platform: platform,
            staleCliWarning: staleCliWarning,
            supportedOps: supportedOps,
            unavailableOps: unavailableOps,
            supportedWriteFeatures: macosSupportedWriteFeatures
        )
    }
}
