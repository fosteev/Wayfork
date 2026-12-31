import Foundation

/// Secrets needed to turn a `Store` into a `RuntimePlan`, keyed by tunnel id.
public struct PlanSecrets: Sendable, Equatable {
    public var vlessUUIDs: [UUID: String]
    public var wireGuardKeys: [UUID: WireGuardSecrets]
    public var passwords: [UUID: String]
    public var vmessUUIDs: [UUID: String]
    public var openVPNConfigs: [UUID: String]
    public var credentials: [UUID: Credentials]
    public var keyPassphrases: [UUID: String]

    public init(
        vlessUUIDs: [UUID: String] = [:],
        wireGuardKeys: [UUID: WireGuardSecrets] = [:],
        passwords: [UUID: String] = [:],
        vmessUUIDs: [UUID: String] = [:],
        openVPNConfigs: [UUID: String] = [:],
        credentials: [UUID: Credentials] = [:],
        keyPassphrases: [UUID: String] = [:]
    ) {
        self.vlessUUIDs = vlessUUIDs
        self.wireGuardKeys = wireGuardKeys
        self.passwords = passwords
        self.vmessUUIDs = vmessUUIDs
        self.openVPNConfigs = openVPNConfigs
        self.credentials = credentials
        self.keyPassphrases = keyPassphrases
    }

    /// Loads every secret the enabled tunnels of `store` need.
    public static func load(for store: Store, from secretStore: any SecretStore) throws
        -> PlanSecrets
    {
        var secrets = PlanSecrets()
        for tunnel in store.tunnels where tunnel.isEnabled {
            switch tunnel.kind {
            case .openVPN(let meta):
                if let body = try secretStore.read(.ovpn(tunnel.id)) {
                    secrets.openVPNConfigs[tunnel.id] = body
                }
                if meta.needsCredentials, let json = try secretStore.read(.credentials(tunnel.id)),
                    let credentials = try? JSONCoding.decoder.decode(
                        Credentials.self, from: Data(json.utf8))
                {
                    secrets.credentials[tunnel.id] = credentials
                }
                if meta.needsKeyPassphrase,
                    let passphrase = try secretStore.read(.keyPassphrase(tunnel.id))
                {
                    secrets.keyPassphrases[tunnel.id] = passphrase
                }
            case .vless:
                if let uuid = try secretStore.read(.uuid(tunnel.id)) {
                    secrets.vlessUUIDs[tunnel.id] = uuid
                }
            case .wireGuard:
                if let privateKey = try secretStore.read(.privateKey(tunnel.id)) {
                    secrets.wireGuardKeys[tunnel.id] = WireGuardSecrets(
                        privateKey: privateKey,
                        presharedKey: try secretStore.read(.presharedKey(tunnel.id)))
                }
            case .shadowsocks, .trojan:
                if let password = try secretStore.read(.password(tunnel.id)) {
                    secrets.passwords[tunnel.id] = password
                }
            case .vmess:
                if let uuid = try secretStore.read(.uuid(tunnel.id)) {
                    secrets.vmessUUIDs[tunnel.id] = uuid
                }
            }
        }
        return secrets
    }
}

/// Why an enabled tunnel was left out of the plan.
public enum PlanWarning: Sendable, Equatable, Hashable {
    /// The OpenVPN config body, VLESS UUID or WireGuard private key is missing from Keychain
    /// (e.g. imported without secrets). The UI flags the tunnel as needing its secret.
    case missingSecret(tunnelID: UUID)
}

public struct RuntimePlanBuildResult: Sendable, Equatable {
    public var plan: RuntimePlan
    public var warnings: [PlanWarning]
    /// Tunnels that are part of the plan, in store order.
    public var routedTunnels: [Tunnel]
}

/// Store + secrets → desired runtime state (docs/design/00-architecture.md, "Runtime plan").
public enum RuntimePlanBuilder {
    public static func openVPNBinaryPath(bundlePath: String) -> String {
        bundlePath + "/Contents/Resources/bin/openvpn"
    }

    public static func xrayBinaryPath(bundlePath: String) -> String {
        bundlePath + "/Contents/Resources/bin/xray"
    }

    /// The bundled block list (F18); the daemon derives the same path from its own bundle
    /// and accepts no other (trust rule 3).
    public static func blockListPath(bundlePath: String) -> String {
        bundlePath + "/Contents/Resources/rulesets/block-ads.srs"
    }

    /// `resolvedServerAddresses`: IPv4 addresses of OpenVPN and XHTTP server hosts from
    /// `HostResolver.resolveIPv4(HostResolver.serverHosts(in: store))`; empty when the
    /// caller could not resolve (the servers are then matched by name only).
    /// `systemDNSServers`: `SystemDNS.Snapshot.routable(override:)`, routed into the TUN by
    /// the generator. `networkResolvers`: `Snapshot.networkServers`, named as `dns-direct`.
    /// `blockListAvailable`: whether `blockListPath(bundlePath:)` exists in this build; with
    /// the switch on and no list the plan carries no block rules (`blocklist.missing`).
    public static func build(
        store: Store, secrets: PlanSecrets, bundlePath: String,
        resolvedServerAddresses: [String: [String]] = [:], systemDNSServers: [String] = [],
        networkResolvers: [String] = [], blockListAvailable: Bool = false
    ) -> RuntimePlanBuildResult {
        var warnings: [PlanWarning] = []
        var openVPN: [OpenVPNRuntime] = []
        var xray: [XrayRuntime] = []
        var effectiveStore = store

        // OpenVPN tunnels without a config body cannot run: treat them as disabled so the
        // sing-box config does not reference an interface that will never come up.
        for index in effectiveStore.tunnels.indices {
            let tunnel = effectiveStore.tunnels[index]
            guard tunnel.isEnabled else { continue }
            switch tunnel.kind {
            case .openVPN:
                guard let config = secrets.openVPNConfigs[tunnel.id],
                    let interface = tunnel.interfaceName
                else {
                    warnings.append(.missingSecret(tunnelID: tunnel.id))
                    effectiveStore.tunnels[index].isEnabled = false
                    continue
                }
                openVPN.append(
                    OpenVPNRuntime(
                        id: tunnel.id.uuidString.lowercased(),
                        interface: interface,
                        config: config,
                        credentials: secrets.credentials[tunnel.id],
                        keyPassphrase: secrets.keyPassphrases[tunnel.id]))
            case .vless(let meta):
                guard let uuid = secrets.vlessUUIDs[tunnel.id] else {
                    warnings.append(.missingSecret(tunnelID: tunnel.id))
                    effectiveStore.tunnels[index].isEnabled = false
                    continue
                }
                // XHTTP: sing-box dials a loopback SOCKS port; this process answers it.
                if let port = tunnel.xrayPort,
                    let config = XrayConfigGenerator.generate(meta: meta, uuid: uuid, port: port)
                {
                    xray.append(
                        XrayRuntime(
                            id: tunnel.id.uuidString.lowercased(), port: port, config: config))
                }
            case .wireGuard:
                if secrets.wireGuardKeys[tunnel.id] == nil {
                    warnings.append(.missingSecret(tunnelID: tunnel.id))
                    effectiveStore.tunnels[index].isEnabled = false
                }
            case .shadowsocks, .trojan:
                if secrets.passwords[tunnel.id] == nil {
                    warnings.append(.missingSecret(tunnelID: tunnel.id))
                    effectiveStore.tunnels[index].isEnabled = false
                }
            case .vmess:
                if secrets.vmessUUIDs[tunnel.id] == nil {
                    warnings.append(.missingSecret(tunnelID: tunnel.id))
                    effectiveStore.tunnels[index].isEnabled = false
                }
            }
        }

        let generated = SingBoxConfigGenerator.generate(
            SingBoxConfigGenerator.Input(
                store: effectiveStore,
                vlessUUIDs: secrets.vlessUUIDs,
                wireGuardKeys: secrets.wireGuardKeys,
                passwords: secrets.passwords,
                vmessUUIDs: secrets.vmessUUIDs,
                openVPNBinaryPath: openVPNBinaryPath(bundlePath: bundlePath),
                xrayBinaryPath: xrayBinaryPath(bundlePath: bundlePath),
                resolvedServerAddresses: resolvedServerAddresses,
                systemDNSServers: systemDNSServers,
                networkResolvers: networkResolvers,
                blockListPath: blockListAvailable ? blockListPath(bundlePath: bundlePath) : nil))
        let groupPolicies = Dictionary(
            uniqueKeysWithValues: generated.routedGroups.map {
                ($0.id.uuidString.lowercased(), $0.policy)
            })
        let plan = RuntimePlan(
            singBox: SingBoxPlan(config: generated.config, ruleSets: generated.ruleSets),
            openVPN: openVPN,
            xray: xray,
            autoReconnect: store.settings.autoReconnect,
            logLevel: store.settings.logLevel,
            overrideSystemDNS: store.settings.overrideSystemDNS,
            probeURL: store.settings.probeURL,
            probeOverrides: Dictionary(
                uniqueKeysWithValues: generated.routedTunnels.compactMap { tunnel in
                    tunnel.probeOverride.map { (tunnel.id.uuidString.lowercased(), $0) }
                }),
            groupPolicies: groupPolicies)
        return RuntimePlanBuildResult(
            plan: plan, warnings: warnings, routedTunnels: generated.routedTunnels)
    }
}
