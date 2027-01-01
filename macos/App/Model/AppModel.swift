import AppKit
import Foundation
import Observation
import WayforkCore

/// Single owner of the app state: store, runtime status, helper state and the derived global
/// state (docs/design/00-architecture.md, "Concurrency"; docs/design/02-ux.md).
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    enum SettingsSection: String, CaseIterable, Identifiable {
        case tunnels, rules, general
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
    }

    /// Field to focus when Settings › Tunnels opens on a tunnel (✎ from a failure).
    enum TunnelField: Hashable {
        case name, username, password, keyPassphrase, config, url
    }

    // MARK: - State

    private(set) var store: Store = .empty
    private(set) var status: RuntimeStatus?
    private(set) var transition: AppTransition?
    /// The user wants routing on; survives daemon restarts until the user turns it off.
    private(set) var desiredOn = false
    private(set) var helperState: HelperInstaller.State = .notInstalled
    /// Shown instead of the summary while waiting for the helper approval.
    private(set) var helperMessage: String?
    private(set) var daemonInfo: DaemonInfo?
    /// Latest traffic sample (F9); nil while off and when no sample arrived for
    /// `TrafficFormat.staleAfter` seconds, so the popover shows `—` instead of stale figures.
    private(set) var traffic: TrafficSnapshot?
    /// Last known per-tunnel latency (F14), preserved across brief sing-box restarts so
    /// toggling one tunnel does not blank or reset the other tunnels' latency.
    private(set) var cachedLatency: [String: LatencySample] = [:]
    /// Last known per-group active member (F16), updated only on change so views that read
    /// group state do not re-render on every 1 s traffic counter tick.
    private(set) var cachedGroupStates: [String: GroupState] = [:]
    /// Recent rows dismissed with × (F15); forgotten on Turn On.
    var hiddenRecentHosts: Set<String> = []
    /// Tunnels whose OpenVPN body / VLESS UUID is not in Keychain (imported without secrets).
    private(set) var missingSecrets: Set<UUID> = []
    private(set) var iconPulse = false
    /// Set when `store.json` was written by a newer version: never overwrite it.
    private(set) var persistenceDisabled = false
    /// F22: this Mac's first-run guide progress, loaded from `UserDefaults` at init. Mutated
    /// only from `AppModel+Guide.swift`.
    var guideState: GuideState
    /// F22: the step the guide window is currently showing, kept for `recordGuideWindowClosed()`.
    var guideCurrentStep: GuideStep = .welcome
    /// F22: owns the guide's `NSWindow` while it is open.
    var guideWindowController: GuideWindowController?

    // MARK: - Navigation

    var settingsSection: SettingsSection = .tunnels
    var expandedTunnelID: UUID?
    var pendingFocus: TunnelField?
    /// Source to preselect when the Logs window opens ("Show Log").
    var logsPreselectedSource: String?
    /// F19: a host the Logs window should filter to when it opens from the popover line.
    var logsPreselectedSearch: String?
    /// F20: the Logs window should open on the Connections view (footer item, card
    /// *Details*), consumed once like `logsPreselectedSearch`.
    var logsPreselectedConnections = false
    /// F19: rows of the Can't reach pane dismissed for the session (`FailedHost.id`).
    var hiddenFailedHosts: Set<String> = []
    /// Last tunnel used by quick add.
    var quickAddTarget: RuleTarget?
    var listRouteUndo: ListRouteUndo?
    var listUndoTask: Task<Void, Never>?
    var pendingListInput = ""
    /// F14 / L2: on-demand host probe state keyed by rule or trace key; never persisted.
    var activeProbeKey: String?
    var probeStates: [String: HostProbeState] = [:]
    var batchProbe: BatchProbeProgress?
    var batchProbeTask: Task<Void, Never>?
    /// Set by the scenes; `openWindow` is only reachable from views.
    var windowOpener: ((String) -> Void)?

    static let settingsWindowID = "settings"
    static let logsWindowID = "logs"

    // MARK: - Collaborators

    let logs = LogCenter()
    /// Which name got which fake IP, from sing-box's log (`FakeIP`, docs/design/02-ux.md).
    private(set) var fakeIPs = FakeIPIndex()
    let secrets: any SecretStore
    private let repository: StoreRepository
    let client = DaemonClient()
    private let helper = HelperInstaller()
    let guideStore = GuideStore()
    let notifier = Notifier()

    private var applyTask: Task<Void, Never>?
    /// H2: re-applies with backoff while the routing engine is down.
    private var recoveryTask: Task<Void, Never>?
    private var recovery = RecoveryBackoff()
    /// Set while an automatic re-apply runs: its failures are logged, not shown as alerts.
    private var autoRecovering = false
    private var startingTimeoutTask: Task<Void, Never>?
    private var pulseTask: Task<Void, Never>?
    private var pruneTask: Task<Void, Never>?
    private var trafficStaleTask: Task<Void, Never>?
    /// F20: cumulative `exits` samples of the last ~6 minutes, oldest first, for the
    /// Connections view's *Last 5 min*.
    var exitsRing: [(Date, [String: ExitStats])] = []
    /// F20: the counters at the last *Reset*; nil reads *Since Turn On* from zero.
    var exitsBaseline: [String: ExitStats]?
    /// F20: when `exitsBaseline` was taken.
    var exitsResetAt: Date?
    private(set) var lastPlan: RuntimePlan?
    private(set) var lastPlanStore: Store?
    /// F21: why the last apply did not go through; nil after a successful one.
    private(set) var lastApplyError: String?
    /// F21: the control socket (docs/design/09-wayforkctl.md); nil until bootstrap.
    var controlServer: ControlServer?
    /// F25: guarded change engine & journal (`control-pending.json`).
    @ObservationIgnored private(set) lazy var controlEngine = ControlChangeEngine(
        adapter: AppModelControlAdapter(self))
    @ObservationIgnored nonisolated(unsafe) private var wakeObserver: (any NSObjectProtocol)?
    private var bootstrapped = false
    /// Re-applies when the system resolvers or the default gateway change: the resolvers are
    /// routed into the TUN (docs/design/03-routing.md, "Notes on specific choices").
    private var dnsWatcher: SystemDNS.Watcher?
    private var appliedSystemDNS: SystemDNS.Snapshot?

    init(
        secrets: any SecretStore = KeychainSecretStore(),
        repository: StoreRepository = StoreRepository(
            directory: StoreRepository.defaultDirectory())
    ) {
        self.secrets = secrets
        self.repository = repository
        self.guideState = GuideStore().load()
        client.onStatus = { [weak self] status in self?.handleStatus(status) }
        client.onLogLines = { [weak self] lines in
            guard let self else { return }
            logs.receive(lines)
            for line in lines where line.source == "sing-box" {
                fakeIPs.ingest(line.message)
            }
        }
        for line in logs.lines where line.source == "sing-box" {
            fakeIPs.ingest(line.message)
        }
        client.onTraffic = { [weak self] snapshot in self?.handleTraffic(snapshot) }
        client.onInterruption = { [weak self] in self?.handleDaemonInterruption() }
        client.onInvalidation = { [weak self] in self?.handleDaemonInvalidation() }
        dnsWatcher = SystemDNS.Watcher(queue: .main) { [weak self] in
            MainActor.assumeIsolated { self?.systemDNSChanged() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.controlEngine.checkDeadlineIfOverdue()
            }
        }
    }

    deinit {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    // MARK: - Derived

    var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
            ?? WayforkCore.version
    }

    var bundlePath: String {
        Bundle.main.bundleURL.resolvingSymlinksInPath().path
    }

    /// CDHash of the daemon inside this bundle; the running daemon must report the same one.
    var daemonBuildID: String? {
        CodeSignature.uniqueIdentifier(ofExecutableAt: bundlePath + "/Contents/MacOS/WayforkDaemon")
    }

    private func matchesThisBuild(_ info: DaemonInfo) -> Bool {
        info.version == appVersion && info.bundlePath == bundlePath
            && info.buildID == daemonBuildID
    }

    var globalState: GlobalState {
        GlobalStateDerivation.derive(store: store, status: status, transition: transition)
    }

    var summary: String {
        helperMessage
            ?? StatusText.summary(
                state: globalState, store: store, status: status, missingSecrets: missingSecrets)
    }

    var menuBarIconName: String {
        switch globalState {
        case .off: "MenuBarOff"
        case .starting, .stopping: iconPulse ? "MenuBarOn" : "MenuBarOff"
        case .on: "MenuBarOn"
        case .degraded: "MenuBarDegraded"
        case .error: "MenuBarError"
        }
    }

    var settings: Settings { store.settings }

    var ruleIssues: [UUID: [RuleIssue]] {
        RuleValidator.validate(
            store, localNetworks: localNetworks,
            routedExitIDs: RuleValidator.availableExitIDs(store, missingSecrets: missingSecrets))
    }

    /// The Mac's own networks for the "covers your LAN" chip (F11), looked up at most every
    /// 10 s — `ruleIssues` is evaluated per row render.
    @ObservationIgnored private var localNetworksCache: (at: Date, networks: [LocalNetwork])?
    private var localNetworks: [LocalNetwork] {
        if let cache = localNetworksCache, Date().timeIntervalSince(cache.at) < 10 {
            return cache.networks
        }
        let networks = LocalNetwork.current()
        localNetworksCache = (Date(), networks)
        return networks
    }

    func tunnelState(_ id: UUID) -> TunnelState? {
        status?.tunnels[id.uuidString.lowercased()]
    }

    /// Traffic figures of a tunnel; nil when there is no fresh sample (shown as `—`).
    func trafficCounters(for tunnel: Tunnel) -> TrafficCounters? {
        traffic?.counters(forTunnel: tunnel.id.uuidString.lowercased())
    }

    var directTraffic: TrafficCounters? { traffic?.direct }

    /// True while sing-box is restarting under an active session (e.g. toggling a tunnel).
    var isEngineRestarting: Bool {
        guard desiredOn, transition != .stopping, let engine = status?.engine else { return false }
        switch engine {
        case .stopped, .starting: return true
        case .running, .failed: return false
        }
    }

    var latencySamples: [String: LatencySample] {
        cachedLatency
    }

    /// Latest probe of a tunnel (F14); nil before the first round or without a fresh sample.
    func latency(for tunnel: Tunnel) -> LatencySample? {
        guard desiredOn, tunnel.isEnabled else { return nil }
        if case .openVPN = tunnel.kind, tunnelState(tunnel.id)?.isConnected != true { return nil }
        return latencySamples[tunnel.id.uuidString.lowercased()]
    }

    func ruleCount(for tunnelID: UUID) -> Int {
        store.rules(for: tunnelID).count
    }

    func ruleCount(for target: RuleTarget) -> Int {
        store.rules(for: target).count
    }

    func card(for tunnel: Tunnel) -> TunnelPresentation {
        StatusText.card(
            tunnel: tunnel, state: tunnelState(tunnel.id), global: globalState,
            ruleCount: ruleCount(for: tunnel.id), missingSecret: missingSecrets.contains(tunnel.id),
            isDefault: effectiveDefaultTunnel?.id == tunnel.id, latency: latency(for: tunnel))
    }

    func rowSummary(for tunnel: Tunnel) -> (text: String, glyph: StatusGlyph, isError: Bool) {
        StatusText.rowSummary(
            tunnel: tunnel, state: tunnelState(tunnel.id), global: globalState,
            missingSecret: missingSecrets.contains(tunnel.id),
            isDefault: effectiveDefaultTunnel?.id == tunnel.id,
            ruleCount: ruleCount(for: tunnel.id),
            latency: latency(for: tunnel))
    }

    // MARK: - Default tunnel (F8)

    /// The tunnel actually taking "everything else": set, enabled and with its secret.
    var effectiveDefaultTunnel: Tunnel? {
        StatusText.effectiveDefaultTunnel(store, missingSecrets: missingSecrets)
    }

    var defaultTunnelIssue: DefaultTunnelIssue? {
        RuleValidator.defaultTunnelIssue(store, missingSecrets: missingSecrets)
    }

    func isDefaultTunnel(_ id: UUID) -> Bool {
        store.defaultTunnelID == id
    }

    /// Only one tunnel can be the default; nil clears it. A change restarts the routing
    /// engine (`route.final` changes), which the apply pipeline handles.
    func setDefaultTunnel(_ id: UUID?) {
        guard store.defaultTunnelID != id else { return }
        update { $0.defaultTunnelID = id }
        if let id {
            logs.app(.info, "default exit: \(store.exitName(id: id) ?? "?")")
        } else {
            logs.app(.info, "default tunnel cleared")
        }
    }

    /// Hint under the "Everything else" toggle (docs/design/02-ux.md, "Tunnels").
    func defaultTunnelHint(for tunnel: Tunnel) -> (text: String, isWarning: Bool) {
        guard isDefaultTunnel(tunnel.id) else {
            return ("Sites without a rule use this tunnel instead of going direct.", false)
        }
        switch defaultTunnelIssue {
        case .disabled:
            return ("Off — sites without a rule stay outside a tunnel.", true)
        case .missingSecret:
            let what = tunnel.kind.isOpenVPN ? "Config" : "UUID"
            return ("\(what) missing — sites without a rule stay outside a tunnel.", true)
        case .missing, .none:
            return (
                "Sites without a rule use this tunnel; add sites that must stay outside under \"Not via any tunnel\" in Rules. While it can't connect, those sites are blocked.",
                false
            )
        }
    }

    /// Discovered DNS for an OpenVPN or WireGuard tunnel (live status first).
    func discoveredDNS(for tunnel: Tunnel) -> [String] {
        if let live = status?.discoveredDNS[tunnel.id.uuidString.lowercased()], !live.isEmpty {
            return live
        }
        return tunnel.kind.openVPN?.discoveredDNS ?? tunnel.kind.wireGuard?.discoveredDNS ?? []
    }

    // MARK: - Bootstrap

    func bootstrap() async {
        guard !bootstrapped else { return }
        bootstrapped = true
        logs.app(.info, "Wayfork \(appVersion) starting")
        var canPruneOrphans = false
        do {
            let result = try await repository.load()
            store = result.store
            canPruneOrphans = result.corruptBackup == nil
            if let summary = result.migrationSummary {
                logs.app(.info, summary)
                Alerts.show(title: "Rules upgraded to lists", message: summary)
            }
            if let backup = result.corruptBackup {
                logs.app(.error, "store.json was unreadable; backup at \(backup.path)")
                if Alerts.show(
                    title: "Settings were reset",
                    message:
                        "Settings file was unreadable and has been reset. A backup is at \(backup.path).",
                    buttons: ["OK", "Reveal in Finder"]) == 1
                {
                    NSWorkspace.shared.activateFileViewerSelecting([backup])
                }
            }
        } catch StoreRepository.Error.newerSchema(let found, let supported) {
            persistenceDisabled = true
            logs.app(.error, "store.json schema \(found) is newer than supported \(supported)")
            Alerts.show(
                title: "Settings from a newer Wayfork",
                message:
                    "The settings file was written by a newer Wayfork (schema \(found); this version supports \(supported)). Wayfork will not modify it; update the app to use these settings.",
                style: .critical)
        } catch {
            logs.app(.error, "cannot load store: \(error)")
        }
        await controlEngine.recoverLeftoverOnLaunch(reconcileRuntime: false)
        startControlServer()
        if canPruneOrphans && !persistenceDisabled {
            try? secrets.removeOrphans(keeping: store)
        }
        seedFromDirectory()
        recomputeMissingSecrets()
        logs.minimumLevel = store.settings.logLevel
        logs.prune(retentionDays: store.settings.logRetentionDays)
        scheduleDailyPrune()
        syncLaunchAtLogin()
        refreshHelperState()
        if helperState == .enabled {
            await attachToRunningDaemon()
        }
        if store.settings.connectOnLaunch, !desiredOn {
            await turnOn()
        }
    }

    /// App (re)launch while the daemon may still be routing: reattach and mirror its state.
    private func attachToRunningDaemon() async {
        do {
            try await ensureConnected()
            if status?.engine.isRunning == true || status?.engine == .starting {
                desiredOn = true
                logs.app(.info, "reattached to a running helper")
                await controlEngine.reconcilePendingRuntimeIfNeeded()
            }
        } catch {
            logs.app(.warning, "helper not reachable at launch: \(error.localizedDescription)")
            client.disconnect()
        }
    }

    private func scheduleDailyPrune() {
        pruneTask?.cancel()
        pruneTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(24 * 60 * 60))
                guard let self, !Task.isCancelled else { return }
                logs.prune(retentionDays: store.settings.logRetentionDays)
            }
        }
    }

    // MARK: - On / off

    func toggle() {
        Task {
            if desiredOn { await turnOff() } else { await turnOn() }
        }
    }

    func turnOn() async {
        guard !desiredOn, transition == nil else { return }
        logs.app(.info, "Turn On requested")
        cancelRecovery()
        desiredOn = true
        hiddenRecentHosts = []
        hiddenFailedHosts = []
        resetExitsTracking()
        setTransition(.starting(since: Date()))
        do {
            try await ensureHelperApproved()
            try await ensureConnected()
            await applyNow()
            startStartingTimeout()
        } catch is CancellationError {
            desiredOn = false
            setTransition(nil)
        } catch {
            logs.app(.error, "Turn On failed: \(error.localizedDescription)")
            desiredOn = false
            setTransition(nil)
            reportHelperError(error)
        }
    }

    func turnOff() async {
        logs.app(.info, "Turn Off requested")
        desiredOn = false
        cancelRecovery()
        applyTask?.cancel()
        startingTimeoutTask?.cancel()
        helperMessage = nil
        setTransition(.stopping)
        if client.isConnected {
            do {
                let result = try await client.stop()
                if !result.ok, let error = result.error {
                    logs.app(.error, "stop failed: \(error)")
                }
                status = try await client.getStatus()
            } catch {
                logs.app(.error, "stop failed: \(error.localizedDescription)")
                status = nil
            }
        } else {
            status = nil
        }
        clearTraffic()
        setTransition(nil)
    }

    /// Quit: stop everything, flush the store.
    func shutdown() async {
        stopControlServer()
        if desiredOn || status?.engine.isRunning == true {
            await turnOff()
        }
        if !persistenceDisabled {
            try? await repository.flush()
        }
    }

    func submitOTP(_ id: UUID, _ token: String, _ code: String) {
        Task {
            guard let result = try? await client.submitOTP(id, token, code), result.ok else {
                Alerts.show(
                    title: "Cannot submit OTP",
                    message: "Check the code or reconnect to request another one.")
                return
            }
        }
    }
    func reconnect(_ tunnelID: UUID) {
        guard client.isConnected else { return }
        Task {
            let result = await reconnectAsync(tunnelID)
            if !result.ok, let error = result.error {
                logs.app(.warning, "reconnect: \(error)")
            }
        }
    }

    func reconnectAsync(_ tunnelID: UUID) async -> ApplyResult {
        guard client.isConnected else {
            return .failure(.notRunning)
        }
        logs.app(.info, "reconnect requested for \(store.tunnel(id: tunnelID)?.name ?? "?")")
        do {
            return try await client.reconnect(tunnelID: tunnelID)
        } catch {
            logs.app(.error, "reconnect failed: \(error.localizedDescription)")
            return .failure(.internalError(message: error.localizedDescription))
        }
    }

    private func setTransition(_ new: AppTransition?) {
        transition = new
        pulseTask?.cancel()
        pulseTask = nil
        iconPulse = false
        guard new != nil else { return }
        pulseTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(600))
                guard let self, !Task.isCancelled else { return }
                iconPulse.toggle()
            }
        }
    }

    private func startStartingTimeout() {
        startingTimeoutTask?.cancel()
        startingTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(GlobalStateDerivation.startingTimeout))
            guard let self, !Task.isCancelled else { return }
            if case .starting = transition {
                setTransition(nil)
            }
        }
    }

    // MARK: - Helper

    func refreshHelperState() {
        helperState = helper.state
    }

    /// Guide step 2: registers the daemon if needed, opens Login Items and waits — no
    /// alert (docs/design/02-ux.md, "First-run guide" step 2). `ensureHelperApproved` stays
    /// the Turn On path, alert included.
    func approveHelperForGuide() async -> Bool {
        refreshHelperState()
        if helperState == .enabled { return true }
        if helperState == .notInstalled || helperState == .notFound {
            try? helper.register()
            refreshHelperState()
        }
        guard helperState == .requiresApproval else { return helperState == .enabled }
        HelperInstaller.openLoginItems()
        helperMessage = "Waiting for approval in System Settings…"
        defer { helperMessage = nil }
        let approved = await helper.waitUntilEnabled()
        refreshHelperState()
        return approved
    }

    /// Registers the daemon if needed and waits for the one-time approval
    /// (docs/design/02-ux.md, "First run and helper approval").
    private func ensureHelperApproved() async throws {
        refreshHelperState()
        if helperState == .enabled { return }
        if helperState == .notInstalled || helperState == .notFound {
            try helper.register()
            refreshHelperState()
        }
        guard helperState != .enabled else { return }
        guard helperState == .requiresApproval else {
            throw AppError.helper("The helper could not be registered (\(helperState)).")
        }
        logs.app(.info, "helper requires approval in System Settings")
        let choice = Alerts.show(
            title: "Allow Wayfork to run in the background",
            message:
                "Wayfork needs a helper with system privileges to create the tunnel interface. Open System Settings → Login Items and enable Wayfork under \"Allow in the Background\". Wayfork continues automatically once it's enabled.",
            buttons: ["Open System Settings", "Cancel"], style: .informational)
        guard choice == 0 else { throw CancellationError() }
        HelperInstaller.openLoginItems()
        helperMessage = "Waiting for approval in System Settings…"
        defer { helperMessage = nil }
        let approved = await helper.waitUntilEnabled()
        refreshHelperState()
        guard approved, desiredOn else { throw CancellationError() }
        logs.app(.info, "helper approved")
    }

    /// Connects, checks version/bundle path, re-registers on mismatch, then attaches the
    /// status/log streams.
    private func ensureConnected() async throws {
        client.connect()
        var info = try await client.getInfo()
        if !matchesThisBuild(info) {
            logs.app(
                .info,
                "helper \(info.version) (\(info.buildID?.prefix(8) ?? "unsigned")) at \(info.bundlePath) does not match app \(appVersion) (\(daemonBuildID?.prefix(8) ?? "unsigned")) at \(bundlePath); reinstalling"
            )
            client.disconnect()
            try await helper.reinstall()
            refreshHelperState()
            if helperState != .enabled {
                try await ensureHelperApproved()
            }
            client.connect()
            info = try await client.getInfo()
            if !matchesThisBuild(info) {
                throw AppError.helper(
                    "The helper still reports version \(info.version) (\(info.buildID?.prefix(8) ?? "unsigned")) at \(info.bundlePath)."
                )
            }
        }
        daemonInfo = info
        logs.app(.info, "helper \(info.version) connected")
        status = try await client.getStatus()
        _ = try await client.subscribe()
    }

    func installHelper() async {
        do {
            try await ensureHelperApproved()
            try await ensureConnected()
        } catch is CancellationError {
        } catch {
            reportHelperError(error)
        }
        refreshHelperState()
    }

    func reinstallHelper() async {
        logs.app(.info, "reinstalling helper")
        let wasOn = desiredOn
        if wasOn { await turnOff() }
        client.disconnect()
        do {
            try await helper.reinstall()
        } catch {
            reportHelperError(error)
        }
        refreshHelperState()
        if wasOn { await turnOn() }
    }

    private func reportHelperError(_ error: any Error) {
        if let failure = error as? DaemonClient.Failure {
            let choice = Alerts.show(
                title: "Can't reach the Wayfork helper",
                message: failure.localizedDescription,
                buttons: ["OK", "Reinstall Helper"])
            if choice == 1 { Task { await reinstallHelper() } }
            return
        }
        Alerts.show(title: "Helper error", message: error.localizedDescription)
    }

    private func handleDaemonInterruption() {
        guard client.isConnected else { return }
        logs.app(.warning, "helper connection interrupted")
        daemonInfo = nil
        status = nil
        clearTraffic()
        guard desiredOn else { return }
        Task {
            do {
                try await ensureConnected()
                await applyNow()
            } catch {
                logs.app(.error, "reattach failed: \(error.localizedDescription)")
            }
        }
    }

    private func handleDaemonInvalidation() {
        logs.app(.warning, "helper connection lost")
        daemonInfo = nil
        status = nil
        clearTraffic()
        refreshHelperState()
        if desiredOn {
            desiredOn = false
            setTransition(nil)
            if helperState != .enabled {
                notify(
                    id: "helper", title: "Wayfork helper disabled",
                    body: "Routing stopped because the helper was disabled in System Settings.")
            }
        }
    }

    // MARK: - Status

    private func handleStatus(_ new: RuntimeStatus) {
        let old = status
        if let key = new.otpChallenges?.first(where: { status?.otpChallenges?[$0.key] != $0.value }
        )?.key {
            expandedTunnelID = UUID(uuidString: key)
            settingsSection = .tunnels
        }
        status = new
        syncDiscoveredDNS(new)
        if new.resolverOverride != old?.resolverOverride {
            logResolverOverride(new.resolverOverride, previous: old?.resolverOverride)
        }
        if !new.engine.isRunning {
            let keepLatency: Bool
            switch new.engine {
            case .stopped, .starting: keepLatency = desiredOn && transition != .stopping
            case .running, .failed: keepLatency = false
            }
            clearTraffic(keepLatency: keepLatency)
        }
        if case .starting = transition, globalState != .starting {
            startingTimeoutTask?.cancel()
            setTransition(nil)
        }
        if desiredOn, transition == nil, new.engine == .stopped, old?.engine != .stopped {
            // The daemon stopped on its own (restart after crash): reflect it.
            logs.app(.warning, "helper reports stopped")
        }
        for (id, state) in new.tunnels {
            guard case .failed(let reason, true) = state, old?.tunnels[id] != state else {
                continue
            }
            let name = UUID(uuidString: id).flatMap { store.tunnel(id: $0)?.name } ?? id
            logs.app(.error, "tunnel \(name) failed: \(reason)")
            notify(
                id: "tunnel-\(id)", title: "\(name) failed",
                body: StatusText.failureMessage(code: reason))
        }
        if new.engine.isRunning, old?.engine.isRunning != true {
            cancelRecovery()
        }
        if case .failed(let reason) = new.engine, old?.engine != new.engine {
            logs.app(.error, "routing engine failed: \(reason)")
            handleEngineFailure(reason)
        }
    }

    // MARK: - Engine failure recovery (H2)

    /// The engine is down for good as far as the daemon is concerned: say so once, then keep
    /// re-applying with backoff while the user wants routing on
    /// (docs/design/05-daemon.md, "Engine failure recovery").
    private func handleEngineFailure(_ reason: String) {
        let message = StatusText.failureMessage(code: reason)
        if !recovery.isRecovering {
            notify(
                id: "engine", title: "Routing engine failed",
                body: desiredOn ? "\(message) Wayfork keeps retrying." : message)
        }
        guard desiredOn, recoveryTask == nil else { return }
        scheduleRecovery()
    }

    private func scheduleRecovery() {
        let delay = recovery.nextDelay()
        logs.app(.info, "routing engine down; re-applying in \(delay)")
        recoveryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            recoveryTask = nil
            guard desiredOn, status?.engine.isRunning != true else { return }
            autoRecovering = true
            await applyNow()
            autoRecovering = false
            // The daemon pushes a new `failed` only when it got as far as starting
            // sing-box, so the next attempt is armed from here either way.
            if desiredOn, recoveryTask == nil, status?.engine.isRunning != true {
                scheduleRecovery()
            }
        }
    }

    /// Stops the retries and clears the streak: the engine is up, or the user took over.
    private func cancelRecovery() {
        recoveryTask?.cancel()
        recoveryTask = nil
        recovery.reset()
    }

    // MARK: - Traffic (F9)

    private func handleTraffic(_ snapshot: TrafficSnapshot) {
        guard desiredOn, status?.engine.isRunning == true else { return }
        traffic = snapshot
        if cachedLatency != snapshot.latency {
            cachedLatency = snapshot.latency
        }
        if cachedGroupStates != snapshot.groups {
            cachedGroupStates = snapshot.groups
        }
        recordExitsSample(snapshot)
        trafficStaleTask?.cancel()
        trafficStaleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(TrafficFormat.staleAfter))
            guard let self, !Task.isCancelled else { return }
            clearTraffic()
        }
    }

    private func clearTraffic(keepLatency: Bool = false) {
        trafficStaleTask?.cancel()
        trafficStaleTask = nil
        traffic = nil
        if !cachedGroupStates.isEmpty {
            cachedGroupStates = [:]
        }
        if !keepLatency {
            if !cachedLatency.isEmpty {
                cachedLatency = [:]
            }
            clearAllProbes()
        }
    }

    /// F12: the daemon's hold on the system resolver, as it changes.
    private func logResolverOverride(
        _ state: ResolverOverrideState, previous: ResolverOverrideState?
    ) {
        switch state {
        case .off:
            if let previous, previous != .off { logs.app(.info, "system resolver restored") }
        case .active(let service):
            logs.app(
                .info,
                "system resolver is Wayfork (\(SingBoxConfigGenerator.resolverAddress)) on service \(service)"
            )
        case .shadowed(let manual):
            logs.app(
                .warning,
                "manual DNS \(manual.joined(separator: ", ")) in System Settings › Network › DNS shadows Wayfork's resolver: clear it so that every app is routed by domain"
            )
        case .failed(let reason):
            logs.app(.warning, "system resolver override failed: \(reason)")
        }
    }

    private func syncDiscoveredDNS(_ status: RuntimeStatus) {
        for (key, servers) in status.discoveredDNS {
            guard let id = UUID(uuidString: key),
                let index = store.tunnels.firstIndex(where: { $0.id == id }),
                case .openVPN(var meta) = store.tunnels[index].kind, meta.discoveredDNS != servers
            else { continue }
            meta.discoveredDNS = servers
            logs.app(
                .info, "\(store.tunnels[index].name) pushed DNS \(servers.joined(separator: ", "))")
            update { $0.tunnels[index].kind = .openVPN(meta) }
        }
    }

    private func notify(id: String, title: String, body: String) {
        guard store.settings.notifyOnTunnelFailure else { return }
        notifier.post(id: id, title: title, body: body)
    }

    // MARK: - Store changes and apply

    /// Every store mutation goes through here: persist (debounced) and re-apply while on.
    func update(_ mutate: (inout Store) -> Void) {
        var changed = store
        mutate(&changed)
        guard changed != store else { return }
        do { try changed.validateMembership() } catch {
            logs.app(.error, "store edit rejected: \(error)")
            return
        }
        if let undo = listRouteUndo,
            changed.list(id: undo.listID)?.target != store.list(id: undo.listID)?.target
        {
            listUndoTask?.cancel()
            listRouteUndo = nil
        }
        let tunnelsChanged = changed.tunnels != store.tunnels
        store = changed
        if !persistenceDisabled {
            Task { await repository.save(changed) }
        }
        if tunnelsChanged { recomputeMissingSecrets() }
        logs.minimumLevel = changed.settings.logLevel
        secretsChanged()
    }

    func persistControlStore() async throws {
        guard !persistenceDisabled else {
            throw ControlError(.internal, "store persistence is disabled")
        }
        // A GUI edit may run while the repository actor writes. Persist its newer value
        // too, before deleting the journal; never replace the in-memory store after await.
        while true {
            let snapshot = store
            try await repository.write(snapshot)
            if snapshot == store { return }
        }
    }

    /// Call after Keychain writes too: they change the plan without touching the store.
    func secretsChanged() {
        guard desiredOn else { return }
        scheduleApply()
    }

    /// The TUN address while the daemon is asked to be the system resolver (F12).
    private var resolverOverrideAddress: String? {
        store.settings.overrideSystemDNS ? SingBoxConfigGenerator.resolverAddress : nil
    }

    private func systemDNSChanged() {
        guard desiredOn else { return }
        let snapshot = SystemDNS.snapshot()
        let override = resolverOverrideAddress
        // The daemon's own override flipping `Global/DNS` to the TUN address is not a change.
        if let applied = appliedSystemDNS,
            snapshot.effectiveServers(override: override)
                == applied.effectiveServers(override: override),
            snapshot.router == applied.router
        {
            return
        }
        logs.app(
            .info,
            "system DNS changed: \(snapshot.effectiveServers(override: override).joined(separator: ", ")) (gateway \(snapshot.router ?? "none"))"
        )
        scheduleApply()
    }

    private func scheduleApply() {
        applyTask?.cancel()
        applyTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.applyNow()
        }
    }

    /// F21: waits for the apply the last store change scheduled; nil when it went
    /// through, the reason otherwise.
    func settleApply() async -> String? {
        guard desiredOn else { return "Wayfork is off; stored only" }
        await applyTask?.value
        guard client.isConnected else { return "helper not connected" }
        return lastApplyError
    }

    func applyControlAndAwait(
        expectedPlanHash: String?, tunnelID: UUID?, waitSeconds: Int
    ) async -> ControlApplyOutcome {
        guard desiredOn else { return .off }
        guard client.isConnected else { return .failed(message: "helper not connected") }
        applyTask?.cancel()
        applyTask = nil
        await applyNow(interactive: false)
        if let error = lastApplyError {
            return .failed(message: error)
        }
        let targetHash = expectedPlanHash ?? lastPlan?.planHash
        let needsTunnelConnect =
            tunnelID.flatMap { store.tunnel(id: $0) }.map { $0.isEnabled && $0.kind.hasProcess }
            ?? false
        let deadline = Date().addingTimeInterval(TimeInterval(max(0, waitSeconds)))
        while true {
            if let fresh = try? await client.getStatus() {
                handleStatus(fresh)
            }
            if case .failed(let reason) = status?.engine {
                return .failed(message: "routing engine failed: \(reason)")
            }
            let planSynced =
                (targetHash == nil || status?.planHash == targetHash)
                && (status?.engine.isRunning == true)
            if planSynced {
                if !needsTunnelConnect {
                    return .connected(planHash: status?.planHash)
                }
                if let tid = tunnelID {
                    switch tunnelState(tid) {
                    case .connected:
                        return .connected(planHash: status?.planHash)
                    case .failed(let reason, true):
                        return .failed(message: "tunnel failed: \(reason)")
                    default:
                        break
                    }
                }
            }
            if Date() >= deadline {
                let tState = tunnelID.flatMap { tunnelState($0) }.map { "\($0)" }
                return .pending(
                    planHash: status?.planHash, tunnelState: tState,
                    reason: "timed out after \(waitSeconds)s waiting for runtime convergence")
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    func areSecretsAccessible(for tunnelID: UUID) -> Bool {
        guard let tunnel = store.tunnel(id: tunnelID), !missingSecrets.contains(tunnelID) else {
            return false
        }
        do {
            guard try secrets.read(SecretKey.required(for: tunnel)) != nil else { return false }
            if case .openVPN(let meta) = tunnel.kind {
                if meta.needsCredentials, try secrets.read(.credentials(tunnelID)) == nil {
                    return false
                }
                if meta.needsKeyPassphrase, try secrets.read(.keyPassphrase(tunnelID)) == nil {
                    return false
                }
            }
            if case .wireGuard = tunnel.kind {
                _ = try secrets.read(.presharedKey(tunnelID))
            }
            return true
        } catch {
            return false
        }
    }

    /// Store → plan → `apply` (docs/design/00-architecture.md, "Runtime plan").
    func applyNow(interactive: Bool = true) async {
        guard desiredOn, client.isConnected else { return }
        let planSecrets: PlanSecrets
        do {
            planSecrets = try PlanSecrets.load(for: store, from: secrets)
        } catch {
            lastApplyError = "cannot read secrets: \(error)"
            logs.app(.error, "cannot read secrets: \(error)")
            if interactive {
                Alerts.show(
                    title: "Keychain error", message: "Cannot read tunnel secrets: \(error)")
            }
            return
        }
        let hosts = HostResolver.serverHosts(in: store)
        let resolved = await Task.detached { HostResolver.resolveIPv4(hosts) }.value
        for host in hosts where resolved[host] == nil {
            logs.app(
                .warning,
                "cannot resolve \(host): its OpenVPN server is matched by name only, and a "
                    + "WireGuard peer left as a name resolves through dns-direct")
        }
        let systemDNS = SystemDNS.snapshot()
        let override = resolverOverrideAddress
        appliedSystemDNS = systemDNS
        for resolver in systemDNS.unroutable(override: override) {
            logs.app(
                .warning,
                "system resolver \(resolver) is the default gateway and cannot be routed into the TUN: its queries bypass hijack-dns, domain rules rely on sniffing"
            )
        }
        let result = RuntimePlanBuilder.build(
            store: store, secrets: planSecrets, bundlePath: bundlePath,
            resolvedServerAddresses: resolved,
            systemDNSServers: systemDNS.routable(override: override),
            networkResolvers: systemDNS.networkServers,
            blockListAvailable: blockList.isAvailable)
        for warning in result.warnings {
            if case .missingSecret(let id) = warning {
                logs.app(.warning, "\(store.tunnel(id: id)?.name ?? "?") skipped: secret missing")
            }
        }
        lastPlan = result.plan
        lastPlanStore = store
        let openVPN = result.plan.openVPN.count
        let native = result.routedTunnels.count - openVPN
        logs.app(
            .info,
            "apply: plan \(result.plan.planHash.prefix(8)) (\(openVPN) openvpn, \(native) native, \(StatusText.activeRuleCount(store)) rules; system dns \(systemDNS.effectiveServers(override: override).isEmpty ? "none" : systemDNS.effectiveServers(override: override).joined(separator: " ")), gateway \(systemDNS.router ?? "none"))"
        )
        do {
            let reply = try await client.apply(result.plan)
            lastApplyError = reply.ok ? nil : reply.error.map { "\($0)" } ?? "apply failed"
            if !reply.ok, let error = reply.error {
                handleApplyError(error, interactive: interactive)
            }
        } catch {
            lastApplyError = error.localizedDescription
            logs.app(.error, "apply failed: \(error.localizedDescription)")
            if interactive {
                reportHelperError(error)
            }
        }
    }

    private func handleApplyError(_ error: DaemonError, interactive: Bool = true) {
        logs.app(.error, "apply rejected: \(error)")
        guard interactive else { return }
        switch error {
        case .configInvalid(let output):
            let first = output.split(separator: "\n").first.map(String.init) ?? "unknown error"
            if Alerts.show(
                title: "Routing config rejected",
                message:
                    "Routing config rejected: \(first)\n\nThis should not happen with generated configs; please export diagnostics and report it.",
                buttons: ["OK", "Export Diagnostics…"]) == 1
            {
                Task { await exportDiagnostics(includeServerAddresses: false) }
            }
        case .startFailed:
            // An automatic retry (H2) reports through the icon, the log and the one
            // notification of the streak; only the user's own apply gets an alert.
            guard !autoRecovering else { break }
            if Alerts.show(
                title: "Routing engine failed to start",
                message: "Routing engine failed to start. Another VPN may be active.",
                buttons: ["OK", "Show Log"]) == 1
            {
                openLogs(source: "sing-box")
            }
        case .binaryUntrusted(let path):
            Alerts.show(
                title: "Bundled binary rejected",
                message: "The helper refused to run \(path): signature validation failed.",
                style: .critical)
        case .planInvalid(let reason):
            Alerts.show(title: "Plan rejected", message: reason)
        case .tunnelNotFound, .notRunning, .internalError:
            Alerts.show(title: "Helper error", message: "\(error)")
        }
    }

    // MARK: - Secrets bookkeeping

    func recomputeMissingSecrets() {
        var missing: Set<UUID> = []
        for tunnel in store.tunnels {
            let key = SecretKey.required(for: tunnel)
            if (try? secrets.read(key)) ?? nil == nil {
                missing.insert(tunnel.id)
            }
        }
        missingSecrets = missing
    }

    // MARK: - Settings

    func updateSettings(_ mutate: (inout Settings) -> Void) {
        let before = store.settings
        update { mutate(&$0.settings) }
        let after = store.settings
        if before.launchAtLogin != after.launchAtLogin {
            do {
                try HelperInstaller.setLaunchAtLogin(after.launchAtLogin)
            } catch {
                logs.app(.error, "launch at login: \(error.localizedDescription)")
                Alerts.show(title: "Launch at login", message: error.localizedDescription)
                update { $0.settings.launchAtLogin = HelperInstaller.launchAtLoginEnabled }
            }
        }
        if before.logRetentionDays != after.logRetentionDays {
            logs.prune(retentionDays: after.logRetentionDays)
        }
    }

    private func syncLaunchAtLogin() {
        let actual = HelperInstaller.launchAtLoginEnabled
        if store.settings.launchAtLogin != actual {
            update { $0.settings.launchAtLogin = actual }
        }
    }

    // MARK: - Windows

    func openSettings(section: SettingsSection, tunnel: UUID? = nil, focus: TunnelField? = nil) {
        settingsSection = section
        if let tunnel {
            expandedTunnelID = tunnel
            pendingFocus = focus
        }
        NSApp.activate(ignoringOtherApps: true)
        windowOpener?(AppModel.settingsWindowID)
    }

    func openLogs(source: String? = nil, search: String? = nil, connections: Bool = false) {
        logsPreselectedSource = source
        logsPreselectedSearch = search
        logsPreselectedConnections = connections
        NSApp.activate(ignoringOtherApps: true)
        windowOpener?(AppModel.logsWindowID)
    }

    /// Where the ✎ on a failed card leads.
    func perform(_ action: FailureAction, tunnel: Tunnel) {
        switch action {
        case .editCredentials: openSettings(section: .tunnels, tunnel: tunnel.id, focus: .username)
        case .editKeyPassphrase:
            openSettings(section: .tunnels, tunnel: tunnel.id, focus: .keyPassphrase)
        case .replaceConfig:
            openSettings(
                section: .tunnels, tunnel: tunnel.id, focus: tunnel.kind.isOpenVPN ? .config : .url)
        case .showLog: openLogs(source: tunnel.logSource)
        case .exportDiagnostics: Task { await exportDiagnostics(includeServerAddresses: false) }
        case .openSystemSettings: HelperInstaller.openLoginItems()
        case .reinstallHelper: Task { await reinstallHelper() }
        }
    }

    // MARK: - Diagnostics

    func exportDiagnostics(includeServerAddresses: Bool) async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = DiagnosticsExporter.suggestedFileName()
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard await panel.begin() == .OK, let url = panel.url else { return }
        var daemon: DaemonDiagnostics?
        if client.isConnected {
            daemon = try? await client.collectDiagnostics()
        }
        let input = DiagnosticsExporter.Input(
            store: store, plan: lastPlan ?? buildPlanForDiagnostics(), daemon: daemon,
            daemonInfo: daemonInfo, helperState: "\(helperState)", appVersion: appVersion,
            logDirectory: LogCenter.directory, includeServerAddresses: includeServerAddresses,
            traffic: traffic)
        do {
            try await DiagnosticsExporter.export(input, to: url)
            logs.app(.info, "diagnostics exported to \(url.path)")
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            logs.app(.error, "diagnostics export failed: \(error)")
            Alerts.show(title: "Export failed", message: error.localizedDescription)
        }
    }

    func buildPlanForDiagnostics() -> RuntimePlan? {
        guard let planSecrets = try? PlanSecrets.load(for: store, from: secrets) else { return nil }
        return RuntimePlanBuilder.build(
            store: store, secrets: planSecrets, bundlePath: bundlePath,
            blockListAvailable: blockList.isAvailable
        ).plan
    }
}

enum AppError: Error, LocalizedError {
    case helper(String)
    case importFailed(String)
    case limit(String)

    var errorDescription: String? {
        switch self {
        case .helper(let message), .importFailed(let message), .limit(let message): message
        }
    }
}

/// Modal alerts for flows that run outside any window (menu bar app).
@MainActor
enum Alerts {
    /// Returns the index of the pressed button.
    @discardableResult
    static func show(
        title: String, message: String, buttons: [String] = ["OK"],
        style: NSAlert.Style = .warning
    ) -> Int {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = style
        for button in buttons {
            alert.addButton(withTitle: button)
        }
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        return response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }

    static func confirm(title: String, message: String, destructive: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: destructive)
        alert.addButton(withTitle: "Cancel")
        if #available(macOS 11.0, *) {
            alert.buttons.first?.hasDestructiveAction = true
        }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}
