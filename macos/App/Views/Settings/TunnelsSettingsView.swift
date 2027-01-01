import AppKit
import SwiftUI
import WayforkCore

/// Settings › Tunnels: rows that expand in place (docs/design/02-ux.md, "Tunnels").
struct TunnelsSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var fortiSheet = false
    @State private var linkSheet: AddLinkSheet.Mode?
    @State private var wireGuardSheet: AddWireGuardSheet.Mode?
    @State private var newGroupSheet = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                PageTitle(text: "Tunnels")
                Spacer()
                Menu {
                    Button("Import OpenVPN Config…") {
                        Task { await model.importOpenVPNFromPicker() }
                    }
                    Button("Add WireGuard…") { wireGuardSheet = .add }
                    if #available(macOS 26.0, *),
                        let path = Bundle.main.path(
                            forResource: "openfortivpn", ofType: nil, inDirectory: "bin"),
                        FileManager.default.isExecutableFile(atPath: path)
                    {
                        Button("Fortinet SSL-VPN…") { fortiSheet = true }
                    }
                    Button("Add from link…") { linkSheet = .add }
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .fixedSize()
            }
            if model.store.tunnels.isEmpty {
                Text(
                    "No tunnels yet. Add an OpenVPN file (.ovpn), a WireGuard config or a link with + Add, or drop a file here."
                )
                .foregroundStyle(.secondary)
                .padding(.top, 8)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(model.store.tunnels.enumerated()), id: \.element.id) {
                            index, tunnel in
                            if index > 0 { Divider() }
                            TunnelRowView(tunnel: tunnel)
                            if model.expandedTunnelID == tunnel.id {
                                switch tunnel.kind {
                                case .openVPN:
                                    OpenVPNDetailView(tunnel: tunnel)
                                case .wireGuard:
                                    WireGuardDetailView(
                                        tunnel: tunnel,
                                        replace: { wireGuardSheet = .replace(tunnel.id) })
                                case .vless, .shadowsocks, .trojan, .vmess:
                                    ProxyLinkDetailView(
                                        tunnel: tunnel,
                                        replace: { linkSheet = .replace(tunnel.id) })
                                }
                            }
                        }
                        // F16: groups after the tunnels, *New group…* as the last row.
                        ForEach(model.store.groups) { group in
                            Divider()
                            GroupRowView(group: group)
                            if model.expandedTunnelID == group.id {
                                GroupDetailView(group: group)
                            }
                        }
                        Divider()
                        NewGroupRow(showsHint: model.store.groups.isEmpty) {
                            newGroupSheet = true
                        }
                    }
                    .background(GroupBackground())
                }
            }
        }
        .padding(20)
        .sheet(isPresented: $fortiSheet) { AddFortinetView() }
        .sheet(item: $linkSheet) { mode in
            AddLinkSheet(mode: mode)
        }
        .sheet(item: $wireGuardSheet) { mode in
            AddWireGuardSheet(mode: mode)
        }
        .sheet(isPresented: $newGroupSheet) {
            NewGroupSheet()
        }
    }
}

/// Header row of a tunnel: glyph, name, status summary, enabled toggle, chevron.
struct TunnelRowView: View {
    @Environment(AppModel.self) private var model
    let tunnel: Tunnel

    var body: some View {
        let summary = model.rowSummary(for: tunnel)
        let expanded = model.expandedTunnelID == tunnel.id
        HStack(spacing: 10) {
            StatusGlyphView(glyph: summary.glyph)
            Text(tunnel.name).fontWeight(.semibold).lineLimit(1)
                .frame(minWidth: 70, alignment: .leading)
            Text(summary.text)
                .font(.system(size: 12))
                .foregroundStyle(summary.isError ? Color.red : Color.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            // F14: the same number as the popover card, for connected tunnels only.
            let latency = model.latency(for: tunnel)
            if (model.globalState.isRunning
                && (summary.glyph == .up || summary.text.hasPrefix("Not reachable")))
                || (model.isEngineRestarting && latency != nil)
            {
                LatencyLabel(sample: latency)
                if let latency { SparklineView(sample: latency) }
            }
            Toggle(
                "Enabled",
                isOn: Binding(
                    get: { tunnel.isEnabled },
                    set: { model.setEnabled(tunnelID: tunnel.id, $0) })
            )
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(expanded ? 90 : 0))
        }
        .padding(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.15)) {
                model.expandedTunnelID = expanded ? nil : tunnel.id
            }
        }
    }

}

/// Expanded OpenVPN tunnel: name, credentials, DNS, config, footer.
struct OpenVPNDetailView: View {
    @Environment(AppModel.self) private var model
    let tunnel: Tunnel

    @State private var name = ""
    @State private var nameError: String?
    @State private var username = ""
    @State private var password = ""
    @State private var passphrase = ""
    @State private var dnsMode = 0
    @State private var customDNS = ""
    @State private var dnsError: String?
    @FocusState private var focus: AppModel.TunnelField?

    private var meta: OpenVPNMeta {
        tunnel.kind.openVPN
            ?? OpenVPNMeta(
                remotes: [], needsCredentials: false, needsKeyPassphrase: false, configHash: "")
    }

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                label("Name")
                VStack(alignment: .leading, spacing: 2) {
                    TextField("Name", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                        .focused($focus, equals: .name)
                        .onSubmit(commitName)
                        .invalidOutline(nameError != nil)
                    if let nameError {
                        Text(nameError).font(.system(size: 11)).foregroundStyle(.red)
                    }
                }
            }
            if let token = model.status?.otpChallenges?[tunnel.id.uuidString.lowercased()],
                meta.fortinet != nil
            {
                GridRow {
                    label("One-time code")
                    FortiOTPView(id: tunnel.id, token: token).id(token)
                }
            }
            if meta.needsCredentials {
                GridRow {
                    label("Login")
                    HStack(spacing: 8) {
                        TextField("Username", text: $username)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 150)
                            .focused($focus, equals: .username)
                            .onSubmit(commitCredentials)
                        SecureField("Password", text: $password)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 150)
                            .focused($focus, equals: .password)
                            .onSubmit(commitCredentials)
                    }
                }
            }
            if meta.needsKeyPassphrase {
                GridRow {
                    label("Key passphrase")
                    SecureField("Passphrase", text: $passphrase)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                        .focused($focus, equals: .keyPassphrase)
                        .onSubmit(commitPassphrase)
                }
            }
            GridRow {
                label("DNS")
                TunnelDNSEditor(
                    automaticLabel: automaticLabel, mode: $dnsMode, customDNS: $customDNS,
                    error: $dnsError, focus: $focus, commit: commitDNS)
            }
            if let g = meta.fortinet {
                GridRow {
                    label("Gateway")
                    Text("\(g.host):\(g.port)/\(g.realm)").textSelection(.enabled)
                }
                GridRow {
                    label("Sign-in")
                    Text("Keep Tunnels open for the OTP prompt. Reconnect to retry.").font(.caption)
                }
            } else {
                GridRow {
                    label("File")
                    HStack(spacing: 8) {
                        Text(
                            "Imported \(tunnel.createdAt.formatted(date: .abbreviated, time: .omitted))"
                        )
                        .foregroundStyle(.secondary)
                        Button("Replace…") {
                            Task { await model.replaceOpenVPNConfigFromPicker(tunnelID: tunnel.id) }
                        }
                        .controlSize(.small)
                    }
                }
            }
            GridRow {
                label("Local proxy")
                LocalProxyRow(exitID: tunnel.id, exitName: tunnel.name)
            }
            GridRow {
                label("Everything else")
                DefaultTunnelToggle(tunnel: tunnel)
            }
            GridRow {
                Text("")
                HStack(spacing: 8) {
                    rulesLink
                    Spacer()
                    Button("Reconnect") { model.reconnect(tunnel.id) }
                        .controlSize(.small)
                        .disabled(!model.globalState.isRunning || !tunnel.isEnabled)
                    Button("Delete…") { model.deleteTunnel(tunnel.id) }
                        .controlSize(.small)
                        .foregroundStyle(.red)
                }
            }
        }
        .font(.system(size: 12))
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 12, trailing: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.025))
        .onAppear(perform: load)
        .onChange(of: model.pendingFocus, initial: true) { _, pending in
            guard let pending, model.expandedTunnelID == tunnel.id else { return }
            focus = pending == .config ? nil : pending
            model.pendingFocus = nil
        }
        .onChange(of: focus) { old, _ in
            switch old {
            case .name: commitName()
            case .username, .password: commitCredentials()
            case .keyPassphrase: commitPassphrase()
            case .config: commitDNS()
            default: break
            }
        }
        .onChange(of: dnsMode) { _, mode in
            if mode == 0 {
                dnsError = nil
                model.setDNS(tunnelID: tunnel.id, dns: .auto)
            } else {
                commitDNS()
            }
        }
    }

    private var rulesLink: some View {
        HStack(spacing: 6) {
            Text(StatusText.count(model.ruleCount(for: tunnel.id), "site"))
                .foregroundStyle(.secondary)
            Button("Show rules") { model.settingsSection = .rules }
                .buttonStyle(.link)
        }
    }

    private var automaticLabel: String {
        let discovered = model.discoveredDNS(for: tunnel)
        return discovered.isEmpty
            ? "From the tunnel" : "From the tunnel (\(discovered.joined(separator: ", ")))"
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(width: 100, alignment: .trailing)
            .gridColumnAlignment(.trailing)
    }

    private func load() {
        name = tunnel.name
        if let credentials = model.credentials(for: tunnel.id) {
            username = credentials.username
            password = credentials.password
        }
        passphrase = model.keyPassphrase(for: tunnel.id) ?? ""
        switch meta.dns {
        case .auto:
            dnsMode = 0
        case .custom(let servers):
            dnsMode = 1
            customDNS = servers.joined(separator: ", ")
        }
    }

    private func commitName() {
        guard name != tunnel.name else { return }
        nameError = model.rename(tunnelID: tunnel.id, to: name)
    }

    private func commitCredentials() {
        let stored = model.credentials(for: tunnel.id)
        guard stored?.username != username || stored?.password != password else { return }
        model.setCredentials(tunnelID: tunnel.id, username: username, password: password)
    }

    private func commitPassphrase() {
        guard (model.keyPassphrase(for: tunnel.id) ?? "") != passphrase else { return }
        model.setKeyPassphrase(tunnelID: tunnel.id, passphrase: passphrase)
    }

    private func commitDNS() {
        guard dnsMode == 1 else { return }
        let servers = customDNS.split(whereSeparator: { $0 == "," || $0 == " " })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !servers.isEmpty, servers.allSatisfy(isIPAddress) else {
            dnsError = servers.isEmpty ? "Enter at least one resolver address" : "Not an IP address"
            return
        }
        dnsError = nil
        if meta.dns != .custom(servers: servers) {
            model.setDNS(tunnelID: tunnel.id, dns: .custom(servers: servers))
        }
    }
}

/// Expanded WireGuard tunnel: peer, addresses, DNS, MTU and config replacement.
struct WireGuardDetailView: View {
    @Environment(AppModel.self) private var model
    let tunnel: Tunnel
    let replace: () -> Void

    @State private var name = ""
    @State private var nameError: String?
    @State private var dnsMode = 0
    @State private var customDNS = ""
    @State private var dnsError: String?
    @FocusState private var focus: AppModel.TunnelField?

    private var meta: WireGuardMeta {
        tunnel.kind.wireGuard ?? WireGuardMeta(addresses: [], peers: [])
    }

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                label("Name")
                VStack(alignment: .leading, spacing: 2) {
                    TextField("Name", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                        .focused($focus, equals: .name)
                        .onSubmit(commitName)
                        .invalidOutline(nameError != nil)
                    if let nameError {
                        Text(nameError).font(.system(size: 11)).foregroundStyle(.red)
                    }
                }
            }
            if let peer = meta.peers.first {
                GridRow {
                    label("Peer")
                    Text("\(peer.host):\(peer.port) · \(peer.publicKey.prefix(8))…")
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            GridRow {
                label("Address")
                Text(meta.addresses.joined(separator: ", "))
            }
            GridRow {
                label("DNS")
                TunnelDNSEditor(
                    automaticLabel: automaticLabel, mode: $dnsMode, customDNS: $customDNS,
                    error: $dnsError, focus: $focus, commit: commitDNS)
            }
            if let mtu = meta.mtu {
                GridRow {
                    label("MTU")
                    Text(String(mtu))
                }
            }
            if let warning = allowedIPsWarning(meta) {
                GridRow {
                    Text("")
                    Text(warning)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            GridRow {
                label("File")
                Button("Replace…", action: replace).controlSize(.small)
            }
            GridRow {
                label("Local proxy")
                LocalProxyRow(exitID: tunnel.id, exitName: tunnel.name)
            }
            GridRow {
                label("Everything else")
                DefaultTunnelToggle(tunnel: tunnel)
            }
            GridRow {
                Text("")
                HStack(spacing: 8) {
                    Text(StatusText.count(model.ruleCount(for: tunnel.id), "site"))
                        .foregroundStyle(.secondary)
                    Button("Show rules") { model.settingsSection = .rules }.buttonStyle(.link)
                    Spacer()
                    Button("Delete…") { model.deleteTunnel(tunnel.id) }
                        .controlSize(.small)
                        .foregroundStyle(.red)
                }
            }
        }
        .font(.system(size: 12))
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 12, trailing: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.025))
        .onAppear(perform: load)
        .onChange(of: model.pendingFocus, initial: true) { _, pending in
            guard let pending, model.expandedTunnelID == tunnel.id else { return }
            if pending == .config { replace() } else { focus = pending }
            model.pendingFocus = nil
        }
        .onChange(of: focus) { old, _ in
            if old == .name { commitName() }
            if old == .config { commitDNS() }
        }
        .onChange(of: dnsMode) { _, mode in
            if mode == 0 {
                dnsError = nil
                model.setDNS(tunnelID: tunnel.id, dns: .auto)
            } else {
                commitDNS()
            }
        }
    }

    private var automaticLabel: String {
        let discovered = model.discoveredDNS(for: tunnel)
        return discovered.isEmpty
            ? "From the tunnel" : "From the tunnel (\(discovered.joined(separator: ", ")))"
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(width: 100, alignment: .trailing)
            .gridColumnAlignment(.trailing)
    }

    private func load() {
        name = tunnel.name
        switch meta.dns {
        case .auto:
            dnsMode = 0
        case .custom(let servers):
            dnsMode = 1
            customDNS = servers.joined(separator: ", ")
        }
    }

    private func commitName() {
        guard name != tunnel.name else { return }
        nameError = model.rename(tunnelID: tunnel.id, to: name)
    }

    private func commitDNS() {
        guard dnsMode == 1 else { return }
        let servers = customDNS.split(whereSeparator: { $0 == "," || $0 == " " })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !servers.isEmpty, servers.allSatisfy(isIPAddress) else {
            dnsError = servers.isEmpty ? "Enter at least one resolver address" : "Not an IP address"
            return
        }
        dnsError = nil
        if meta.dns != .custom(servers: servers) {
            model.setDNS(tunnelID: tunnel.id, dns: .custom(servers: servers))
        }
    }
}

private struct TunnelDNSEditor: View {
    let automaticLabel: String
    @Binding var mode: Int
    @Binding var customDNS: String
    @Binding var error: String?
    let focus: FocusState<AppModel.TunnelField?>.Binding
    let commit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 14) {
                Picker("DNS", selection: $mode) {
                    Text(automaticLabel).tag(0)
                    Text("Custom").tag(1)
                }
                .pickerStyle(.radioGroup)
                .horizontalRadioGroupLayout()
                .labelsHidden()
                TextField("10.8.0.1", text: $customDNS)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)
                    .disabled(mode != 1)
                    .focused(focus, equals: .config)
                    .onSubmit(commit)
                    .invalidOutline(error != nil)
            }
            if let error {
                Text(error).font(.system(size: 11)).foregroundStyle(.red)
            }
        }
    }
}

/// Expanded proxy-link tunnel: name, masked link, footer.
struct ProxyLinkDetailView: View {
    @Environment(AppModel.self) private var model
    let tunnel: Tunnel
    let replace: () -> Void

    @State private var name = ""
    @State private var nameError: String?
    @FocusState private var focus: AppModel.TunnelField?

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
            GridRow {
                label("Name")
                VStack(alignment: .leading, spacing: 2) {
                    TextField("Name", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                        .focused($focus, equals: .name)
                        .onSubmit(commitName)
                        .invalidOutline(nameError != nil)
                    if let nameError {
                        Text(nameError).font(.system(size: 11)).foregroundStyle(.red)
                    }
                }
            }
            GridRow {
                label("Link")
                HStack(spacing: 8) {
                    Text(model.maskedLinkURI(for: tunnel))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("Copy") {
                        if let uri = model.linkURI(for: tunnel) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(uri, forType: .string)
                        }
                    }
                    .controlSize(.small)
                    .disabled(model.missingSecrets.contains(tunnel.id))
                    Button("Replace Link…", action: replace).controlSize(.small)
                }
            }
            GridRow {
                label("Local proxy")
                LocalProxyRow(exitID: tunnel.id, exitName: tunnel.name)
            }
            GridRow {
                label("Everything else")
                DefaultTunnelToggle(tunnel: tunnel)
            }
            GridRow {
                Text("")
                HStack(spacing: 8) {
                    Text(StatusText.count(model.ruleCount(for: tunnel.id), "site"))
                        .foregroundStyle(.secondary)
                    Button("Show rules") { model.settingsSection = .rules }.buttonStyle(.link)
                    Spacer()
                    Button("Delete…") { model.deleteTunnel(tunnel.id) }
                        .controlSize(.small)
                        .foregroundStyle(.red)
                }
            }
        }
        .font(.system(size: 12))
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 12, trailing: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.025))
        .onAppear { name = tunnel.name }
        .onChange(of: model.pendingFocus, initial: true) { _, pending in
            guard let pending, model.expandedTunnelID == tunnel.id else { return }
            if pending == .url { replace() } else { focus = pending }
            model.pendingFocus = nil
        }
        .onChange(of: focus) { old, _ in
            if old == .name { commitName() }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(width: 100, alignment: .trailing)
            .gridColumnAlignment(.trailing)
    }

    private func commitName() {
        guard name != tunnel.name else { return }
        nameError = model.rename(tunnelID: tunnel.id, to: name)
    }
}

private func isIPAddress(_ text: String) -> Bool {
    var v4 = in_addr()
    var v6 = in6_addr()
    return inet_pton(AF_INET, text, &v4) == 1 || inet_pton(AF_INET6, text, &v6) == 1
}

/// "Sites without a rule go through this tunnel" (F8): only one tunnel can be the default;
/// turning it on here moves it from whichever tunnel had it.
private struct DefaultTunnelToggle: View {
    @Environment(AppModel.self) private var model
    let tunnel: Tunnel

    var body: some View {
        let hint = model.defaultTunnelHint(for: tunnel)
        VStack(alignment: .leading, spacing: 2) {
            Toggle(
                "Sites without a rule go through this tunnel",
                isOn: Binding(
                    get: { model.isDefaultTunnel(tunnel.id) },
                    set: { model.setDefaultTunnel($0 ? tunnel.id : nil) })
            )
            .toggleStyle(.checkbox)
            Text(hint.text)
                .font(.system(size: 11))
                .foregroundStyle(hint.isWarning ? Color.orange : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The same toggle for a group (F16): the default exit shares one UUID space.
struct DefaultExitToggle: View {
    @Environment(AppModel.self) private var model
    let id: UUID
    let name: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(
                "Sites without a rule go through this group",
                isOn: Binding(
                    get: { model.isDefaultTunnel(id) },
                    set: { model.setDefaultTunnel($0 ? id : nil) })
            )
            .toggleStyle(.checkbox)
            Text(
                model.isDefaultTunnel(id)
                    ? "Sites without a rule use \(name); add sites that must stay outside under \"Not via any tunnel\" in Rules. While no member is reachable, those sites are blocked."
                    : "Sites without a rule use this group instead of going direct."
            )
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct AddFortinetView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = "Fortinet"
    @State private var gateway = ""
    @State private var port = ""
    @State private var username = ""
    @State private var password = ""
    @State private var failed = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add Fortinet SSL-VPN").font(.title2)
            Text(
                "Requires macOS 26+ and PPP. Enter the full HTTPS gateway including the realm, if applicable."
            ).fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Name", text: $name)
                TextField("Gateway", text: $gateway, prompt: Text("https://vpn.example.org/realm"))
                TextField("Port", text: $port, prompt: Text("From URL or 443"))
                TextField("Username", text: $username)
                SecureField("Password", text: $password)
            }.textFieldStyle(.roundedBorder)
            Text(
                "Login saved in Keychain. Enter the one-time code when prompted after turning on the tunnel."
            ).font(.caption).fixedSize(horizontal: false, vertical: true)
            if failed {
                Text("Check the gateway, port, login, free tunnel slots and Keychain access.")
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    guard let g = FortiGateway(gateway, port: port),
                        model.addFortinet(
                            name.trimmingCharacters(in: .whitespacesAndNewlines), g,
                            Credentials(username: username, password: password))
                    else {
                        failed = true
                        return
                    }
                    password = ""
                    dismiss()
                }.disabled(
                    name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 48
                        || username.isEmpty || password.isEmpty
                ).keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 480)
    }
}
private struct FortiOTPView: View {
    @Environment(AppModel.self) private var model
    let id: UUID
    let token: String
    @State private var code = ""
    var body: some View {
        HStack {
            SecureField("OTP", text: $code).frame(width: 135).textFieldStyle(.roundedBorder)
                .onSubmit(send)
            Button("Submit", action: send).disabled(!valid)
            Text("Expires within 2 min").font(.caption)
        }
    }
    private var valid: Bool {
        !code.isEmpty && code.count <= 64 && code.utf8.allSatisfy { (48...57).contains($0) }
    }
    private func send() {
        guard valid else { return }
        model.submitOTP(id, token, code)
        code = ""
    }
}
