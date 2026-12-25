import AppKit
import SwiftUI
import WayforkCore

/// Settings › General (docs/design/02-ux.md, "General").
struct GeneralSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var customDNS = ""
    @State private var dnsError: String?
    @State private var useCustomProbeURL = false
    @State private var customProbeURL = ""
    @State private var probeURLError: String?
    @FocusState private var probeURLFocused: Bool
    @State private var retentionDays = 7
    @State private var exportSheet = false
    @State private var diagnosticsSheet = false
    @State private var importDocument: ExportDocument?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PageTitle(text: "General").padding(.horizontal, 20).padding(.top, 20)
            Form {
                BlockingSection()
                Section("Startup") {
                    Toggle("Open Wayfork at login", isOn: setting(\.launchAtLogin))
                    Toggle("Turn on when it opens", isOn: setting(\.connectOnLaunch))
                }
                Section("Reliability") {
                    Toggle("Reconnect tunnels on their own", isOn: setting(\.autoReconnect))
                    Toggle(
                        "Notify me when a tunnel stops working",
                        isOn: setting(\.notifyOnTunnelFailure))
                    Picker("Tunnel check", selection: probeMode) {
                        Text("Default").tag(0)
                        Text("Custom").tag(1)
                    }
                    .pickerStyle(.radioGroup)
                    .horizontalRadioGroupLayout()
                    if !useCustomProbeURL {
                        Text("Cloudflare, with Google as fallback.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    if useCustomProbeURL {
                        LabeledContent("URL") {
                            VStack(alignment: .trailing, spacing: 2) {
                                TextField("https://example.com/generate_204", text: $customProbeURL)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 260)
                                    .focused($probeURLFocused)
                                    .onSubmit(commitProbeURL)
                                    .invalidOutline(probeURLError != nil)
                                if let probeURLError {
                                    Text(probeURLError).font(.system(size: 11))
                                        .foregroundStyle(.red)
                                }
                            }
                        }
                    }
                }
                Section("DNS") {
                    Toggle(
                        "Use Wayfork as the system resolver while On",
                        isOn: setting(\.overrideSystemDNS))
                    Picker("DNS for sites outside tunnels", selection: dnsMode) {
                        Text("Same as macOS").tag(0)
                        Text("Custom").tag(1)
                    }
                    .pickerStyle(.radioGroup)
                    .horizontalRadioGroupLayout()
                    Text("Sites that go through a tunnel always use that tunnel's DNS.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    if case .custom = model.settings.directDNS {
                        LabeledContent("Resolvers") {
                            VStack(alignment: .trailing, spacing: 2) {
                                TextField("1.1.1.1, 9.9.9.9", text: $customDNS)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 200)
                                    .onSubmit(commitDNS)
                                    .invalidOutline(dnsError != nil)
                                if let dnsError {
                                    Text(dnsError).font(.system(size: 11)).foregroundStyle(.red)
                                }
                            }
                        }
                    }
                }
                Section("Logs") {
                    Picker("Detail", selection: setting(\.logLevel)) {
                        ForEach(LogLevel.allCases, id: \.self) { level in
                            Text(StatusText.logDetailName(level)).tag(level)
                        }
                    }
                    .frame(maxWidth: 260)
                    if model.settings.logLevel == .debug {
                        Text("\"Everything\" may include the names of sites you open.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    LabeledContent("Keep logs for") {
                        HStack(spacing: 6) {
                            TextField("7", value: $retentionDays, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 50)
                                .onSubmit(commitRetention)
                            Stepper("days", value: $retentionDays, in: 1...365)
                                .onChange(of: retentionDays) { commitRetention() }
                            Button("Open Logs Folder") {
                                try? FileManager.default.createDirectory(
                                    at: LogCenter.directory, withIntermediateDirectories: true)
                                NSWorkspace.shared.open(LogCenter.directory)
                            }
                        }
                    }
                }
                Section("Guide") {
                    LabeledContent {
                        Button("Show") { model.replayGuide() }
                    } label: {
                        Text("Welcome guide")
                        Text(
                            "Walk through the setup again. Your tunnels and rules stay as they are."
                        )
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    LabeledContent {
                        Button("Show") { model.replayGettingStartedCard() }
                    } label: {
                        Text("Getting started card")
                        Text("Show the three tips in the menu bar again.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                Section("Helper & About") {
                    helperRow
                    LabeledContent {
                        HStack {
                            Button("Export Diagnostics…") { diagnosticsSheet = true }
                            // Export / Import of tunnels and rules (01-data-model.md, "Import / export").
                            Menu("Backup…") {
                                Button("Export…") { exportSheet = true }
                                Button("Import…") {
                                    Task { importDocument = await model.pickImportDocument() }
                                }
                            }
                            .fixedSize()
                        }
                    } label: {
                        Text("Wayfork \(model.appVersion)")
                        Text(binaryVersions).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
        }
        .onAppear {
            retentionDays = model.settings.logRetentionDays
            if case .custom(let servers) = model.settings.directDNS {
                customDNS = servers.joined(separator: ", ")
            }
            syncProbeURL(from: model.settings.probeURL)
            model.refreshHelperState()
        }
        .onChange(of: model.settings.probeURL) { _, newValue in
            syncProbeURL(from: newValue)
        }
        .onChange(of: probeURLFocused) { wasFocused, isFocused in
            if wasFocused && !isFocused && useCustomProbeURL {
                commitProbeURL()
            }
        }
        .sheet(isPresented: $exportSheet) { ExportSheet() }
        .sheet(isPresented: $diagnosticsSheet) { DiagnosticsSheet() }
        .sheet(item: $importDocument) { document in ImportSheet(document: document) }
    }

    private var helperRow: some View {
        LabeledContent {
            switch model.helperState {
            case .enabled:
                Button("Reinstall") { Task { await model.reinstallHelper() } }
            case .requiresApproval:
                Button("Open System Settings…") { HelperInstaller.openLoginItems() }
            case .notInstalled, .notFound:
                Button("Install Helper") { Task { await model.installHelper() } }
                    .buttonStyle(.borderedProminent)
            }
        } label: {
            HStack(spacing: 6) {
                StatusGlyphView(glyph: helperGlyph)
                Text(helperText)
                if model.daemonInfo != nil, model.helperState == .enabled {
                    Text("· up to date").foregroundStyle(.secondary)
                }
            }
        }
    }

    private var helperGlyph: StatusGlyph {
        switch model.helperState {
        case .enabled: .up
        case .requiresApproval: .transitioning
        case .notInstalled, .notFound: .failed
        }
    }

    private var helperText: String {
        switch model.helperState {
        case .enabled: "Helper installed"
        case .requiresApproval: "Needs approval in System Settings"
        case .notInstalled: "Helper not installed"
        case .notFound: "Helper not found — reinstall the app"
        }
    }

    private var binaryVersions: String {
        guard let info = model.daemonInfo else { return "helper not connected" }
        let singBox = info.singBoxVersion.isEmpty ? "sing-box ?" : "sing-box \(info.singBoxVersion)"
        let openVPN = info.openVPNVersion.isEmpty ? "OpenVPN ?" : "OpenVPN \(info.openVPNVersion)"
        let xray = (info.xrayVersion ?? "").isEmpty ? "Xray ?" : "Xray \(info.xrayVersion ?? "")"
        return "\(singBox) · \(openVPN) · \(xray)"
    }

    private var probeMode: Binding<Int> {
        Binding(
            get: { useCustomProbeURL ? 1 : 0 },
            set: { mode in
                if mode == 0 {
                    useCustomProbeURL = false
                    probeURLError = nil
                    if model.settings.probeURL != nil {
                        model.updateSettings { $0.probeURL = nil }
                    }
                } else {
                    useCustomProbeURL = true
                }
            })
    }

    private func syncProbeURL(from value: String?) {
        if let value {
            useCustomProbeURL = true
            customProbeURL = value
        } else {
            useCustomProbeURL = false
            customProbeURL = ""
        }
        probeURLError = nil
    }

    private func commitProbeURL() {
        switch ProbeURLValidation.validate(customProbeURL) {
        case .success(let normalized):
            customProbeURL = normalized
            probeURLError = nil
            if model.settings.probeURL != normalized {
                model.updateSettings { $0.probeURL = normalized }
            }
        case .failure(let error):
            probeURLError = error.description
        }
    }

    private var dnsMode: Binding<Int> {
        Binding(
            get: {
                if case .custom = model.settings.directDNS { return 1 }
                return 0
            },
            set: { mode in
                if mode == 0 {
                    dnsError = nil
                    model.updateSettings { $0.directDNS = .system }
                } else {
                    let servers = parseServers()
                    model.updateSettings { $0.directDNS = .custom(servers: servers) }
                }
            })
    }

    private func setting<T>(_ keyPath: WritableKeyPath<WayforkSettings, T>) -> Binding<T> {
        Binding(
            get: { model.settings[keyPath: keyPath] },
            set: { value in model.updateSettings { $0[keyPath: keyPath] = value } })
    }

    private func parseServers() -> [String] {
        customDNS.split(whereSeparator: { $0 == "," || $0 == " " })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func commitDNS() {
        let servers = parseServers()
        guard !servers.isEmpty, servers.allSatisfy(isIPAddress) else {
            dnsError = servers.isEmpty ? "Enter at least one resolver address" : "Not an IP address"
            return
        }
        dnsError = nil
        model.updateSettings { $0.directDNS = .custom(servers: servers) }
    }

    private func commitRetention() {
        let days = max(1, min(365, retentionDays))
        retentionDays = days
        guard days != model.settings.logRetentionDays else { return }
        model.updateSettings { $0.logRetentionDays = days }
    }
}

/// General › Blocking (F18): the switch with its one-line hint, and the *Never block* chips.
private struct BlockingSection: View {
    @Environment(AppModel.self) private var model
    @State private var newException = ""
    @State private var exceptionError: String?

    var body: some View {
        let info = model.blockList
        Section("Blocking") {
            Toggle(
                "Block ads and trackers",
                isOn: Binding(
                    get: { model.settings.blockList.isEnabled },
                    set: { model.setBlockList(enabled: $0) })
            )
            .disabled(!info.isAvailable)
            Text(model.blockListHint)
                .font(.system(size: 11))
                .foregroundStyle(info.isAvailable ? Color.secondary : Color.red)
                .help(info.name.map { "List: \($0)" } ?? "")
            LabeledContent("Never block") {
                VStack(alignment: .leading, spacing: 6) {
                    if !model.settings.blockList.exceptions.isEmpty {
                        FlowChips(
                            items: model.settings.blockList.exceptions,
                            remove: { model.removeBlockException($0) })
                    }
                    HStack(spacing: 6) {
                        TextField("Add a site…", text: $newException)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 200)
                            .onSubmit(addException)
                            .invalidOutline(exceptionError != nil)
                        Button("Add", action: addException)
                            .disabled(newException.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if let exceptionError {
                        Text(exceptionError).font(.system(size: 11)).foregroundStyle(.red)
                    }
                    Text(BlockListText.exceptionsHint)
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func addException() {
        if let message = model.addBlockException(newException) {
            exceptionError = message
        } else {
            exceptionError = nil
            newException = ""
        }
    }
}

/// Chips with an `×`, wrapping onto new lines.
private struct FlowChips: View {
    let items: [String]
    let remove: (String) -> Void

    var body: some View {
        // A lazy grid with adaptive columns is the cheap wrap; chips are short hostnames.
        LazyVGrid(
            columns: [
                GridItem(.adaptive(minimum: 120, maximum: 260), spacing: 6, alignment: .leading)
            ],
            alignment: .leading, spacing: 6
        ) {
            ForEach(items, id: \.self) { item in
                HStack(spacing: 4) {
                    Text(item).font(.system(size: 11, design: .monospaced)).lineLimit(1)
                    Button {
                        remove(item)
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Remove \(item)")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.secondary.opacity(0.14)))
            }
        }
        .frame(maxWidth: 420, alignment: .leading)
    }
}

private func isIPAddress(_ text: String) -> Bool {
    var v4 = in_addr()
    var v6 = in6_addr()
    return inet_pton(AF_INET, text, &v4) == 1 || inet_pton(AF_INET6, text, &v6) == 1
}

extension ExportDocument: @retroactive Identifiable {
    public var id: Date { exportedAt }
}

/// Export tunnels and rules (docs/design/01-data-model.md, "Import / export").
struct ExportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var includeSecrets = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Export tunnels and rules").fontWeight(.semibold)
            Text(
                "\(StatusText.count(model.store.tunnels.count, "tunnel")), \(StatusText.count(model.store.rules.count, "rule")) and settings go to wayfork-export.json."
            )
            .foregroundStyle(.secondary)
            Toggle("Include secrets (keys, passwords, UUIDs)", isOn: $includeSecrets)
            if includeSecrets {
                Text(
                    "The file will contain private keys and passwords in plain text. Keep it private."
                )
                .font(.system(size: 11)).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Export…") {
                    dismiss()
                    Task { await model.exportStore(includeSecrets: includeSecrets) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

/// Import summary with Replace all / Merge.
struct ImportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let document: ExportDocument

    var body: some View {
        let preview = StoreImporter.preview(document)
        VStack(alignment: .leading, spacing: 12) {
            Text("Import tunnels and rules").fontWeight(.semibold)
            Text(
                "\(StatusText.count(preview.tunnels, "tunnel")), \(StatusText.count(preview.rules, "rule")); secrets \(preview.includesSecrets ? "included for \(preview.tunnelsWithSecrets)" : "not included")."
            )
            .foregroundStyle(.secondary)
            if !preview.includesSecrets {
                Text(
                    "Imported OpenVPN tunnels need their config re-attached and VLESS tunnels their URL before they can run."
                )
                .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Text(
                "Merge adds new items and updates existing ones by id. Replace all discards the current tunnels, rules and settings."
            )
            .font(.system(size: 11)).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Replace all") {
                    dismiss()
                    if Alerts.confirm(
                        title: "Replace everything?",
                        message:
                            "Current tunnels, rules and settings will be replaced by the file's.",
                        destructive: "Replace")
                    {
                        model.performImport(document, mode: .replace)
                    }
                }
                Button("Merge") {
                    dismiss()
                    model.performImport(document, mode: .merge)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// Export Diagnostics options (docs/design/06-logging.md).
struct DiagnosticsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var includeServerAddresses = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Export Diagnostics").fontWeight(.semibold)
            Text(
                "A zip with logs, a sanitized configuration and system information for bug reports. Secrets are removed; server addresses are replaced by placeholders unless you include them."
            )
            .foregroundStyle(.secondary)
            Toggle("Include server addresses", isOn: $includeServerAddresses)
            Text("Log lines are copied as they are and may mention hostnames.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Export…") {
                    dismiss()
                    Task {
                        await model.exportDiagnostics(
                            includeServerAddresses: includeServerAddresses)
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
