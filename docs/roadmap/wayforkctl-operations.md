# wayforkctl operation inventory — F25

> Approved feature scope · 2026-12-18 · Design approved · 2026-12-20 · inspected at `bef099e`.
> Stage 1 of the [full-control roadmap](wayforkctl-full-control.md).
> Feature approval: **approved 2026-12-18**. Design approval: **approved 2026-12-20**. No implementation acceptance is claimed.
> Parents: [macOS F25 / M21](../ROADMAP.md#m21--full-control-through-wayforkctl-f25),
> [Windows F25 / WM23](../ROADMAP-windows.md#wm23--full-control-through-wayforkctl-f25).

This is an inventory of observable operations, not a wire specification. Proposed names
below are labels for the next design stage, not promises made by today's installed CLI.
Equivalent buttons, keyboard shortcuts, context menus and drag gestures share an operation.
Read-only inspection replaces opening a window where the task needs data rather than UI.
UI-only gestures and protected steps remain explicitly classified instead of disappearing
from coverage. Test IDs identify required future contract/parity cases, not tests run here.

## Evidence and notation

All paths are repository-relative. An alias plus a symbol in a matrix cell identifies the
actual UI and owner on each platform. A suffix such as `MR.rowMenuItems` is a symbol in
that file; model extension methods are on `AppModel`. Aliases avoid repeating long paths.

| Alias | Source |
|---|---|
| MP | [macOS popover, cards, Recent, quick add, list menus](../../macos/App/Views/Popover/PopoverView.swift) |
| MT | [macOS tunnel rows and editors](../../macos/App/Views/Settings/TunnelsSettingsView.swift) |
| MR | [macOS rule/list editor, context menus, bulk bar, trace and probe UI](../../macos/App/Views/Settings/RulesSettingsView.swift) |
| MG | [macOS group editors and new-group sheet](../../macos/App/Views/Settings/GroupSettingsViews.swift) |
| MS | [macOS General, backup/import/diagnostics sheets](../../macos/App/Views/Settings/GeneralSettingsView.swift) |
| MX | [macOS local proxy editor](../../macos/App/Views/Settings/LocalProxyRow.swift) |
| ML | [macOS link/subscription sheet](../../macos/App/Views/Settings/AddLinkSheet.swift) |
| MW | [macOS WireGuard sheet](../../macos/App/Views/Settings/AddWireGuardSheet.swift) |
| MLogs | [macOS Logs window](../../macos/App/Views/Logs/LogsWindowView.swift) |
| MFail | [macOS failed pane](../../macos/App/Views/Logs/FailedPaneView.swift) |
| MEx | [macOS exit counters](../../macos/App/Views/Logs/ExitsView.swift) |
| MGuide | [macOS welcome guide](../../macos/App/Views/Guide/GuideView.swift) |
| MCard | [macOS Getting started card](../../macos/App/Views/Popover/GettingStartedCardView.swift) |
| M0 | [macOS AppModel, lifecycle/settings/UI/apply](../../macos/App/Model/AppModel.swift) |
| M.T | [macOS tunnel owner](../../macos/App/Model/AppModel+Tunnels.swift) |
| M.R | [macOS rule/list owner](../../macos/App/Model/AppModel+Rules.swift) |
| M.G | [macOS group owner](../../macos/App/Model/AppModel+Groups.swift) |
| M.P | [macOS probe owner](../../macos/App/Model/AppModel+Probe.swift) |
| M.B | [macOS block-list owner](../../macos/App/Model/AppModel+BlockList.swift) |
| M.X | [macOS proxy owner](../../macos/App/Model/AppModel+LocalProxy.swift) |
| M.F | [macOS failed owner](../../macos/App/Model/AppModel+Failed.swift) |
| M.E | [macOS counters owner](../../macos/App/Model/AppModel+Exits.swift) |
| M.N | [macOS Recent owner](../../macos/App/Model/AppModel+Recent.swift) |
| M.I | [macOS backup owner](../../macos/App/Model/AppModel+ImportExport.swift) |
| M.H | [macOS guide state owner](../../macos/App/Model/AppModel+Guide.swift) |
| M.C | [macOS app control handlers](../../macos/App/Model/AppModel+Control.swift) |
| MHelp | [macOS current help and CLI parser](../../macos/WayforkCore/Sources/wayforkctl/Commands.swift) |
| WTray | [Windows tray menu and command dispatcher](../../windows/app/lib/app/services/tray_menu.dart) |
| WD | [Windows Dashboard](../../windows/app/lib/app/ui/pages/dashboard_page.dart) |
| WT | [Windows Tunnels page](../../windows/app/lib/app/ui/pages/tunnels_page.dart) |
| WDetail | [Windows tunnel editors and proxy row](../../windows/app/lib/app/ui/pages/tunnel_details.dart) |
| WR | [Windows Rules page, menus, bulk bar, trace/probes, Recent](../../windows/app/lib/app/ui/pages/rules_page.dart) |
| WG | [Windows group editors](../../windows/app/lib/app/ui/pages/group_details.dart) |
| WS | [Windows General page](../../windows/app/lib/app/ui/pages/general_page.dart) |
| WL | [Windows link/subscription dialog](../../windows/app/lib/app/ui/add_link_dialog.dart) |
| WW | [Windows WireGuard dialog](../../windows/app/lib/app/ui/add_wireguard_dialog.dart) |
| WBack | [Windows backup/import/diagnostics dialogs](../../windows/app/lib/app/ui/backup_dialogs.dart) |
| WLogs | [Windows Logs/failed/counters page](../../windows/app/lib/app/ui/pages/logs_page.dart) |
| W0 | [Windows AppModel, lifecycle/settings/apply](../../windows/app/lib/app/model/app_model.dart) |
| W.T | [Windows tunnel owner](../../windows/app/lib/app/model/app_model_tunnels.dart) |
| W.R | [Windows rule owner](../../windows/app/lib/app/model/app_model_rules.dart) |
| W.L | [Windows list owner and preferences](../../windows/app/lib/app/model/app_model_lists.dart) |
| W.G | [Windows group owner](../../windows/app/lib/app/model/app_model_groups.dart) |
| W.P | [Windows probe owner](../../windows/app/lib/app/model/app_model_probe.dart) |
| W.F | [Windows Recent/proxy/block/failed owner](../../windows/app/lib/app/model/app_model_features.dart) |
| W.E | [Windows counters owner](../../windows/app/lib/app/model/app_model_exits.dart) |
| W.I | [Windows backup owner](../../windows/app/lib/app/model/app_model_import_export.dart) |
| WHelp | [Windows current CLI usage/dispatcher](../../windows/service/cmd/wayforkctl/main.go) |
| WIPC | [Windows current service dispatcher](../../windows/service/internal/ipc/server.go) |
| W.S | [Windows service supervisor](../../windows/service/internal/service/supervisor.go) |

Additional owners are linked at first use. File selection and drops enter through
[macOS SettingsView](../../macos/App/Views/Settings/SettingsView.swift),
[Windows AppShell](../../windows/app/lib/app/ui/app_shell.dart) and
[Windows TunnelImporter](../../windows/app/lib/app/ui/tunnel_import.dart). They dispatch
to the same import owners as their explicit Add buttons. Alert actions enter `M0.perform`
or `W0.perform` / [AppActionHandler.handle](../../windows/app/lib/app/ui/app_actions.dart).
Quit enters the app shutdown path through [macOS AppDelegate](../../macos/App/AppDelegate.swift)
or [Windows TrayController](../../windows/app/lib/app/services/tray_controller.dart).

### Current CLI/control references

`C0` means neither CLI nor app control exposes the operation; GUI availability is given
separately in every row. `UI` means presentation/human action only, not a hidden missing
write API. A Windows service read is not a source-store read. Current references:

| Ref | macOS CLI → control | Windows CLI → service control |
|---|---|---|
| Help | `help` → local static `MHelp.helpText` | usage in `WHelp.usage`; no `help` command, unknown commands print usage and exit 2 |
| Status | `status` → `status`, `M.C.controlStatus` | `status` → `getStatus`; `info` → `getInfo` |
| Rules | `rules [--via EXIT]` → `rules.list` | C0 (service `explain` sees generated rules, not source rows) |
| Lists | `lists [--json]` → `lists.list` | C0 |
| Add | `rules add PATTERN [--list LIST] [--via EXIT] [--network tcp/udp]` → `rules.add` | C0 |
| Remove | `rules remove PATTERN/ID` → `rules.remove` | C0 |
| ListRoute | `lists set LIST --via EXIT/default` → `lists.set` | C0 |
| LogLevel | `log-level LEVEL` → `logLevel.set` | C0 |
| Pending | `confirm` / `revert` → `confirm` / `revert`; `status` includes pending | C0 |
| Retry | `reconnect TUNNEL` → `reconnect`, asynchronous `M0.reconnect` | `reconnect ID` → `reconnect`, `WIPC` → `Supervisor.Reconnect` |
| Failed | `failed` → `failed` (failed rows plus exit counters) | C0 (diagnostics contains traffic, no failed-pane query) |
| Logs | `logs` → local `runLogs` / `LogArchive`, no control method | `logs` / `diagnostics --tail N` → `collectDiagnostics` |
| Trace | C0 for app control | `explain --host H` or `--ip A` or `--process P`, optional `--network tcp/udp` → `explain` |
| Flows | C0 for app control | `connections [--process S] [--exit ID/direct/block] [--udp] [--one-way]` → `getConnections` |
| Watch | C0 | `watch` → `subscribe` (service status/log/traffic pushes) |
| Raw | `plan` builds a developer plan only | `plan` builds a file; `apply FILE` → `apply`; `stop` → `stop` |

Source of truth: `MHelp`, [ControlMethod](../../macos/WayforkCore/Sources/WayforkCore/Control/ControlProtocol.swift),
`M.C.handleControl`, `WHelp` and `WIPC`. No installed binary was called and no real store,
log or route was read. The CLI on PATH may be older than this checkout.

The macOS legacy journal covers `rules.add/remove`, `lists.set` and `logLevel.set`.
It does not cover tunnel edits, GUI edits or pure retry. Bare confirm/revert address a
single pending slot, without a change ID. Windows has no Flutter control server or source
mutation journal today. `Raw` service writes are privileged developer/operator surface,
not replacements for app-owned operations or suggested access repair. `probe` exists in
service IPC but is absent from both CLI help surfaces. These are gaps, not completed F25.

Both diagnostic exporters sanitize structured configuration but copy log tails as-is:
[macOS DiagnosticsExporter.build](../../macos/App/Services/DiagnosticsExporter.swift)
and [Windows DiagnosticsExporter.export](../../windows/app/lib/app/services/diagnostics_exporter.dart).
Address opt-in does not turn those raw log copies into redacted output. FC-091/094/118/119
must close or explicitly refuse that privacy gap before unattended export is advertised.

### Matrix conventions

- **Proposed**: `family.action ARGS` means CLI `wayforkctl family action ARGS` and app
  control method `family.action`. Single words keep that spelling. Exact syntax, result
  schema, negotiation and authorization binding await stage 2. Existing spellings remain
  compatible; a proposed alias never asserts that today's parser accepts it.
- **Availability**: `MW` = both GUIs have the operation; `M`/`W` = platform only; `new` =
  follows existing data/owners but is a new assistant capability. `+ Ref` identifies the
  current CLI/control subset above; otherwise `C0`. `UI` and `human` are deliberate
  handoffs. Windows app-owned entries all need stage 6 before common implementation.
- **Risk / prerequisite**: `R` local read; `N` explicit network probe/fetch; `S` source
  edit; `C` connectivity edit; `P` secret access/input; `D` destructive; `O` disruptive
  operator action; `U` presentation/session state; `H` protected human step. App-owned
  operations require the running same-user/session app; runtime effects additionally
  require a compatible helper/service and On state. Reads must report missing/stale data.
- Every proposed `S/C` operation uses existing validators and a preview. Connectivity
  edits require authorization for the exact impact, relevant state preconditions, one
  guarded pending change and the default 60 s recovery deadline. Verify the affected
  original safe read, expected fresh route evidence and a separate agent round trip
  before confirmation. This is a proposed requirement, not today's GUI behavior.
- **Undo**: `none` read only; `inverse` exact prior fields/IDs/order, conditional on no
  intervening edit; `session` restore presentation/session state if retained; `protected`
  stage old secrets privately or refuse before mutation; `backup` preview-bound restore
  of removed data, with private secret staging where needed; `limited` completed external
  effects/connection interruption cannot be undone. No generic promise of rollback for
  deleted logs, exported files, provider device registration or completed network requests.
- Verification cells are concrete planned observations on synthetic disposable stores.
  `applied` means matching runtime generation, not merely a changed preference. Cases
  A–H and the stage checks in the full-control roadmap remain the acceptance harness.

## Discovery, lifecycle and recovery

| Test ID | Operation / UI gestures | macOS UI → owner | Windows UI → owner | Current availability / CLI-control | Proposed CLI / control | Risk / prerequisites | Verify | Undo / recovery |
|---|---|---|---|---|---|---|---|---|
| FC-001 | Discover commands and component capabilities | No GUI equivalent; MHelp | No GUI equivalent; WHelp | new + Help; static text only | `help [OP]` with machine-readable catalog | R; local help offline, negotiation needs components | Catalog distinguishes CLI/app/helper and unsupported operations | none |
| FC-002 | Global/tunnel/group state, versions, rates, latency and apply outcome | MP/MT/MG/MS → M0.card, trafficCounters, latency, daemonInfo | WD/WT/WG/WS/WTray → W0.card, serviceInfo, traffic | MW + Status partial | `status` | R; disclose sample age and stored/applied difference | Per-ID desired/runtime state, counters, versions and pending agree | none |
| FC-003 | Turn routing On | MP.header, MGuide → M0.turnOn | WTray/WD → W0.turnOn | MW; C0 | `routing.on` | C/O; explicit global authorization, helper ready, saved secrets | Engine and intended exits ready; resolver state applied | inverse desired state; limited interrupted flows |
| FC-004 | Turn routing Off | MP.header → M0.turnOff | WTray/WD → W0.turnOff | MW; W Raw `stop` is service-only | `routing.off` | O; independent operator authorization; never suggested timeout repair | Engine stopped, DNS/routes restored, app agrees | limited; turning on cannot restore sessions |
| FC-005 | Quit | MP.footer → NSApp.terminate → M0.shutdown | WTray → TrayController.run/onQuit → W0.shutdown | MW; C0 | `app.quit` | O; explicit operator authorization, flush and pending policy | Store flushed, control endpoint gone, networking restored | limited; human relaunch, never implicit restart |
| FC-006 | Retry one enabled profile / Reconnect / card Retry | MP/MT → M0.reconnect, M.C.controlReconnect | WD/WDetail/WTray → W0.reconnect | MW + Retry; disabled flag unchanged | `tunnels.retry ID` (legacy reconnect retained) | C; On, enabled, compatible helper, retryable failure | Await result; OpenVPN/Xray restart vs native probe-streak reset reported | limited; no store inverse or recovery of broken flows |
| FC-007 | Reconnect All Tunnels tray action | No direct all action; M0.reconnect per ID | WTray → W0.reconnectAll | W; C0 batch | `tunnels.retry-many IDS` | C/O; explicit set/impact; Windows currently enabled OpenVPN only | Exact selected IDs retried, partial failures visible | limited; never infer enable or global engine restart |
| FC-008 | Helper/service health and mismatch inspection | MS.helperRow → M0.refreshHelperState | WS/WTray/service banner → W0.serviceIssue | MW + Status partial | `recovery.status` | R | Missing, consent-needed, version/path mismatch distinguishable | none |
| FC-009 | Install helper | MS.helperRow, MGuide → M0.installHelper / approveHelperForGuide | Installer only; no in-app install owner | M/human; C0 | `recovery.install-helper` | O/H; macOS registration through HelperInstaller.register | Registered vs approval-required distinct; no hidden modal wait | limited; registration is OS state |
| FC-010 | Reinstall helper | MS, failure action → M0.reinstallHelper | MSI repair; FC-012 | M/human; C0 | `recovery.reinstall-helper` | O/H; explicit operator authorization; never assistant auto-repair | HelperInstaller.reinstall version/path and reattach verified | limited; helper/network interruption disclosed |
| FC-011 | Approve background helper / open Login Items | MS/MGuide → HelperInstaller.openLoginItems, waitUntilEnabled | Not applicable; installer UAC instead | M human; C0 | `recovery.approval` → user action | H; human unlocks desktop, opens System Settings → General → Login Items & Extensions → Allow in the Background and allows Wayfork | Recheck actual SMAppService state after the human step; no automatic Turn On | Human may revoke; CLI never bypasses consent |
| FC-012 | Repair missing/mismatched Windows service | Not applicable; FC-009/010 | WS._repair, WTray/banner/alerts → AppActionHandler; openInstalledApps | W human; C0 | `recovery.repair` → user action | O/H; Settings → Apps → Installed apps → Wayfork → Modify → Repair; authorize installer/UAC | Service info/version and app handshake after repair | limited; no unattended MSI invocation |
| FC-013 | Explain route / search Where does this go | MR trace/search → RuleTrace.evaluate | WR trace/search → RuleTrace.evaluate | MW + Trace W applied-plan only | `doctor TARGET` | R; target/process/network discriminator, source vs confirmed plan | Winner and skipped intended exit, fallback, freshness; no target network call | none |
| FC-014 | Inspect live connections / one-way UDP | MP.OneWayUDPHint is an aggregate tooltip from M0.trafficCounters; no live-flow UI/control owner | WD warning is aggregate from W0.trafficCounters; no live-flow page. WHelp connections → WIPC getConnections → W.S.GetConnections | M aggregate only, live-flow control gap; W aggregate UI + Flows CLI/service | `connections` | R; runtime sample; process/destination privacy | Bounded filtered current flows; aggregate warning is not per-flow evidence, absence is unknown | none |
| FC-015 | Subscribe to status/log/traffic | GUI observes model streams | GUI observes model streams | MW observation + Watch W | `watch` | R; bounded/cancellable stream, redaction | Report sample/event age and disconnect; cancel closes stream | none |
| FC-016 | Select an application / Browse / running-app Refresh and background filter | MR.chooseApplication / NewRuleListSheet.chooseApps → NSOpenPanel | WR → PickApplicationDialog._load/_browse → RunningAppSource.list | MW UI, W running list only; C0 | `applications.list` W; app rule accepts explicit platform path | R/H; `.app` bundle M, `.exe` W; no elevated-process bypass | Refresh/filter selection gives same normalized rule path | none; cancel writes nothing |
| FC-017 | Reveal application or corrupt-store backup | MR.rowMenuItems, M0.bootstrap → NSWorkspace.activateFileViewerSelecting | WR + startup alert → AppActionRevealFile → revealInExplorer | MW UI; C0 | `ui.reveal PATH` or return path | U/H; explicit path reveal, no file content read by default | Correct existing path, no rule/store edit | none |
| FC-018 | Open/focus/close Settings, Logs, Connections, tunnel Fix/Show rules; tray left click | MP/MT/MG/MCard → M0.openSettings/openLogs | WTray/WD/sidebar → AppNavigator, WindowController.showAndFocus/hide | MW UI; C0 | `ui.window ACTION [VIEW/ID]` | U; interactive session; locked returns precise user action | Requested view/focus or explicit no-display result; close never means quit | session |
| FC-019 | Open Logs Folder | MS → NSWorkspace.open(LogCenter.directory) | WS → openFolderInExplorer | MW UI; C0 | `logs.location` / optional UI open | R/U; create/open folder only when requested | Correct platform location; no raw contents returned | none |
| FC-020 | Reset/recover unreadable store at startup | M0.bootstrap → StoreRepository.load and backup alert | W0.bootstrap → StoreStorage.load and reveal action | MW automatic recovery; C0 | `recovery.store` read/explicit recovery handoff | D/H; no generic factory-reset button; preserve quarantined backup, newer schema read-only | Report backup, schema, persistence-disabled state; synthetic recovery preserves evidence | backup; do not silently overwrite a newer store |

## Tunnel definitions, protected input and local proxies

| Test ID | Operation / UI gestures | macOS UI → owner | Windows UI → owner | Current availability / CLI-control | Proposed CLI / control | Risk / prerequisites | Verify | Undo / recovery |
|---|---|---|---|---|---|---|---|---|
| FC-021 | Inspect tunnel definition, errors, DNS source, secret presence | MT, MP Fix → M.T credentials/keyPassphrase, M0.discoveredDNS | WDetail → W.T credentials/keyPassphrase, W0.discoveredDNS | MW + Status partial (no definition inspection) | `tunnels.inspect ID` | R/P; public reply omits config, endpoint and credential values | Kind/options/secret availability match owner; no disclosure | none |
| FC-022 | Enable disabled profile | MT toggle/MP Enable → M.T.setEnabled | WT/WD Enable → W.T.setEnabled | MW; C0 | `tunnels.enable ID` | C; preview rules/default/groups/proxies affected, saved secrets accessible | Flag enabled, correct apply and fresh connected state; A flow | inverse enabled flag; preserve unrelated state |
| FC-023 | Disable profile | MT toggle → M.T.setEnabled | WT toggle → W.T.setEnabled | MW; C0 | `tunnels.disable ID` | C; show fallthrough/default/group impact | Disabled persisted/applied; no false reconnect success | inverse flag |
| FC-024 | Rename profile | MT name, MGuide.commitAddVPN → M.T.rename | WDetail name → W.T.rename | MW; C0 | `tunnels.rename ID NAME` | S; unique name, length validation | ID stable, display name updated, routing unchanged | inverse name |
| FC-025 | Import OpenVPN file (picker/drop/guide) | MT/SettingsView/MGuide → M.T.importOpenVPN, parseOpenVPN | WT/AppShell → TunnelImporter.importFile → W.T.addOpenVPN | MW; C0 (developer plan is not import) | `tunnels.import-openvpn` protected file/stdin | P/C; valid supported directives, readable referenced files, free slot | New ID/config privately stored, warnings, credentials-needed state, applied outcome | protected; remove created profile only if unchanged |
| FC-026 | Replace OpenVPN config | MT → M.T.replaceOpenVPNConfigFromPicker | WDetail → TunnelImporter.replaceConfig → W.T.replaceOpenVPNConfig | MW; C0 | `tunnels.replace-openvpn ID` protected input | P/C; existing OpenVPN ID, preview resolver/runtime change | Same ID, new private config, correct restart/error | protected old config/credentials; never plaintext journal |
| FC-027 | Locate missing referenced cert/key files | M.T.parseOpenVPN → Alerts + NSOpenPanel folder retry | TunnelImporter._parse → confirmFolder + chooseDirectory | MW human/file selection; C0 | Import prerequisite accepts authorized base directory | P/H; human selects readable private folder or supplies explicit path | Missing-file list resolves; unsupported config fails before write | none; cancel leaves no profile |
| FC-028 | Add WireGuard from file/paste | MW/SettingsView/MGuide → M.T.importWireGuard/addWireGuard | WW/WT/AppShell → W.T.addWireGuard | MW; C0 | `tunnels.import-wireguard` protected input | P/C; parser, free slot, AllowedIPs warning | Private keys stored, meta correct, narrow AllowedIPs disclosed | protected; remove unchanged new ID |
| FC-029 | Replace WireGuard config | MT → MW → M.T.replaceWireGuardConfig | WDetail → WW → W.T.replaceWireGuardConfig | MW; C0 | `tunnels.replace-wireguard ID` | P/C; valid same-kind replacement, preserve identity | New private material and effective endpoint/DNS applied | protected old keys/config |
| FC-030 | Add sharing link | ML/MGuide → M.T.addLink | WL/WT → W.T.addLink | MW; C0; XHTTP M only | `tunnels.import-link` protected input | P/C; VLESS/SS/Trojan/VMess parser, supported transport, free slot | Unsupported transport rejected before write; per-kind secret stored | protected; remove unchanged new ID |
| FC-031 | Replace sharing link | MT → ML → M.T.replaceLink | WDetail → WL → W.T.replaceLink | MW; C0; XHTTP W unsupported | `tunnels.replace-link ID` | P/C; existing kind must match; link never in argv/logs | Same ID, valid transport and private secret replacement | protected old link material |
| FC-032 | Fetch subscription / retry Fetch / preview checklist | ML.fetch → SubscriptionFetcher.fetch / Decoder | WL._fetch → fetchSubscription / SubscriptionDecoder | MW; C0 | `subscriptions.preview` protected URL input | N/P; explicit fetch; bearer URL, device registration and provider notices | Valid/skipped/notices distinct, stable candidate selection, no store write | limited; request/device count cannot be undone |
| FC-033 | Add checked subscription candidates | ML.commitSubscription → M.T.addLinks | WL._commitSubscription → WT → W.T.addLinks | MW; C0 | `subscriptions.import SELECTION` | P/C; preview selection, duplicates/free slots and partial-write recovery | Only selected candidates added; report exact successes/failures | protected per-created ID; retain prior store on failure |
| FC-034 | Cancel subscription fetch/checklist | ML Cancel/onDisappear → fetchTask.cancel | WL dispose/Cancel → fetch generation guard | MW UI; C0 | `subscriptions.cancel REQUEST` or cancel process | U/N; active preview | No late candidate commit; zero source edits | limited; already sent HTTP request remains |
| FC-035 | Resolve provider device limit/refusal | ML.deviceFailure message | WL._deviceFailure message | MW human; C0 | `subscriptions.recovery` → user action | H; remove device in provider bot/account, then explicit fetch retry | No notice offered as server; precise reason/resume | limited; no provider credentials or automatic device deletion |
| FC-036 | Set OpenVPN username/password | MT/MGuide → M.T.setCredentials | WDetail → W.T.setCredentials | MW; C0 | `tunnels.credentials-set ID` protected input | P/C/H; human enters known username/password in the running app's Tunnels → selected OpenVPN → Login fields and presses Return; protected-store recovery below if blocked | Read-only presence/save-error recheck first; connection retry remains a separate authorized operation. Interactive MFA is unsupported | protected old credential, restore on partial failure |
| FC-037 | Set private-key passphrase | MT → M.T.setKeyPassphrase | WDetail → W.T.setKeyPassphrase | MW; C0 | `tunnels.passphrase-set ID` protected input | P/C/H; human enters known passphrase in Tunnels → selected OpenVPN → Key passphrase and presses Return; recover store access below if blocked | Recheck secret availability/save result without exposing value; do not automatically retry tunnel | protected old value |
| FC-038 | Display/edit saved credentials in protected GUI fields | MT → M.T.credentials/keyPassphrase | WDetail → W.T.credentials/keyPassphrase | MW UI; C0 | `tunnels.credentials-status ID`; reveal only human protected UI | P/H; human unlocks original user session and, on macOS, login Keychain; inspect the running app's selected tunnel editor. Never submit blank fields merely because a read failed | Presence/accessibility and unreadable/missing distinct in proposed inspection; current getters can return nil/null for both. Recheck after human action, no automatic write | none; do not print secret to help/status |
| FC-039 | Copy unmasked sharing link | MT Copy → M.T.linkURI → NSPasteboard | WDetail Copy → W.T.linkURI → Clipboard | MW UI; C0 | `tunnels.export-link ID` to authorized private sink/user action | P/H; human unlocks protected storage, then explicitly chooses Copy in the selected link tunnel. If material is lost, obtain the original link from the provider and use Replace Link before a separate export request | Read-only secret-access recheck precedes explicitly authorized copy/export; destination only, no stdout/log/journal | limited; secret already exported cannot be recalled |
| FC-040 | Delete tunnel with cascades | MT → M.T.deleteTunnel, groupsLeftTooSmall, exitDeletionImpact | WDetail → W.T.deleteTunnelMessage/deleteTunnel | MW; C0 | `tunnels.delete ID` preview-bound | D/P/C; show removed bound/pinned rules, small groups, default and proxies | Exact deletion set; list shells/foreign pins preserved; private removal deferred | backup/protected; refuse if safe staging unavailable |
| FC-041 | Set per-tunnel DNS mode/resolvers | MT DNS editor → M.T.setDNS | WDetail.TunnelDnsEditor → W.T.setDNS | MW; C0 | `tunnels.dns-set ID MODE/RESOLVERS` | C; kind-specific system/from-tunnel/custom validation | Stored and generated DNS detour agree; resolver applied | inverse DNS |
| FC-042 | Enable/disable tunnel/group local proxy | MX in MT/MG → M.X.setLocalProxy | WDetail.LocalProxyRow/WG → W.F.setLocalProxy | MW; C0 | `proxies.set-enabled EXIT BOOL` | C; loopback only, allocate stable unused port | Applied inbound bound or port-in-use fallback explicitly failed | inverse proxy fields; limited open sessions |
| FC-043 | Edit proxy port | MX → M.X.setLocalProxyPort | WDetail.LocalProxyRow → W.F.setLocalProxyPort | MW; C0 | `proxies.set-port EXIT PORT` | C; valid unique port, OS bind can still fail | New port bound, old gone; no stored-only success | inverse port |
| FC-044 | Copy local proxy address | MX → NSPasteboard, LocalProxy.copyText | WDetail.LocalProxyRow → Clipboard | MW UI; C0 | `proxies.inspect EXIT` with copyable address | R/U; no credential material; distinguish enabled/bound | Same loopback address and effective availability | none |

## Groups, default route, lists and rules

| Test ID | Operation / UI gestures | macOS UI → owner | Windows UI → owner | Current availability / CLI-control | Proposed CLI / control | Risk / prerequisites | Verify | Undo / recovery |
|---|---|---|---|---|---|---|---|---|
| FC-045 | Inspect group/members/active member | MG/MP → M.G.groupMembers/activeMember/groupCard | WG/WD → W.G.groupMembers/groupCard | MW + Status partial | `groups.inspect ID` | R; disclose enabled/available vs active/probed state | Ordered members, policy and actual member agree | none |
| FC-046 | Create group / choose and order initial members | MG.NewGroupSheet → M.G.createGroup | WT/WG.showNewGroupDialog → WG._NewGroupDialog → W.G.createGroup | MW; C0 | `groups.create NAME MEMBERS POLICY` | C; unique name, ≥2 known tunnels, no nested groups | Exact ordered membership and generated outbound | inverse new unchanged group |
| FC-047 | Rename group | MG → M.G.rename(groupID:) | WG → W.G.renameGroup | MW; C0 | `groups.rename ID NAME` | S; shared name namespace | Same ID/members/policy, new name | inverse name |
| FC-048 | Enable group | MG/MP Enable → M.G.setEnabled | WG/WD Enable → W.G.setGroupEnabled | MW; C0 | `groups.enable ID` | C; member availability and rule/default impact | Flag/applied group and member-selection result distinct | inverse flag |
| FC-049 | Disable group | MG → M.G.setEnabled | WG → W.G.setGroupEnabled | MW; C0 | `groups.disable ID` | C; show fallthrough/default impact | Group inactive, member tunnels unchanged | inverse flag |
| FC-050 | Set fastest/first-live policy | MG → M.G.setPolicy | WG → W.G.setGroupPolicy | MW; C0 | `groups.policy-set ID POLICY` | C; valid policy, selection can change traffic | Policy persisted/applied, selected member reported | inverse policy |
| FC-051 | Add member | MG candidate menu → M.G.addMember | WG candidate menu → W.G.addMember | MW; C0 | `groups.members-add ID TUNNEL` | C; existing nonduplicate tunnel | Exactly one new ordered member | inverse membership |
| FC-052 | Remove member / Delete group instead at minimum | MG member context menu → M.G.removeMember/deleteGroup | WG member menu → W.G.canRemoveMember/removeMember/deleteGroup | MW; C0 | `groups.members-remove ID TUNNEL` | C/D; minimum-size cascade must be explicit, not silent | Member removed or separately approved group deletion; show rules/default impact | inverse or backup for explicit group deletion |
| FC-053 | Reorder members (drag/menu) | MG.memberRow → M.G.moveMember | WG → W.G.moveMember | MW; C0 | `groups.members-reorder ID ORDER` | C; stable member IDs, first-live priority | Exact order, unchanged membership and policy | inverse order |
| FC-054 | Delete group | MG Delete → M.G.deleteGroup/removeGroups | WG Delete → W.G.deleteGroupMessage/deleteGroup | MW; C0 | `groups.delete ID` preview-bound | D/C; removed rules/default/proxy impact; tunnels stay | Exact group cascade, surviving tunnel definitions intact | backup exact group/rules/default |
| FC-055 | Everything else/default exit including Direct | MT/MG default toggles, MR → M0.setDefaultTunnel | WDetail/WG/WR/widgets.rule_lists → W0.setDefaultTunnel | MW; C0 | `routing.default-set EXIT/direct` | C; tunnel/group availability, follow-default lists and DNS impact | Generated route/DNS final, fallback and fresh observed path agree | inverse default binding |
| FC-056 | Inspect lists and route/pause/inert/pin counts | MR/MP → M.C.controlLists, Store | WR/WD/WTray → W.L.menuLists, Store | MW + Lists M | `lists.inspect [ID]` | R; current binding vs resolved exit, source priority | IDs/order/flags/declared vs resolved route and warnings | none |
| FC-057 | Create list; typed rows/App picker; Recent New list | MR.NewRuleListSheet/MP → M.R.createRuleList | WR/rule_list_dialog → W.L.createRuleList | MW; C0 | `lists.create NAME TARGET [ROWS]` | C; unique 1–40 name, valid color/rows; one logical change | New list/row IDs, order, inheritance and one apply | inverse newly created unchanged list/rows |
| FC-058 | Rename list | MR list menu → M.R.editRuleList | WR list menu → W.L.editRuleList | MW; C0 | `lists.rename ID NAME` | S; unique name validation | Same ID/order/bindings | inverse name |
| FC-059 | Set/clear list color | MR.ListColorSwatchPopover → M.R.editRuleList; MR.ListColorChoices is the new-list draft | WR._showColorMenu → W.L.editRuleList | MW; C0 | `lists.color-set ID COLOR/automatic` | S; valid palette index | Only color changes | inverse color |
| FC-060 | Route list to tunnel/group/Direct/follow Everything else | MP/MR.ListExitPicker → M.R.changeListRoute | WTray/WD/WR → W.L.setListTarget | MW + ListRoute M | `lists.set ID --via EXIT/default` / `lists.set` | C; distinguish inherited rows and pinned overrides | Exact declared binding; inherited paths change, pins stable; DNS ordering | inverse binding; legacy pending M; GUI Undo separate |
| FC-061 | Resume/enable list (toggle/banner/context menu) | MR/MP → M.R.editRuleList | WR → W.L.editRuleList | MW; C0; W tray has route only | `lists.enable ID` | C; reactivated rows include pins | List active at same priority; row flags unchanged | inverse list flag |
| FC-062 | Pause list | MR/MP context menu → M.R.editRuleList | WR toggle/menu → W.L.editRuleList | MW; C0 | `lists.disable ID` | C; fallthrough including pinned rows | All rows skipped without individual row edits | inverse flag |
| FC-063 | Show/hide list in menu | MR menu → M.R.editRuleList | WR menu → W.L.editRuleList | MW; C0 | `lists.menu-set ID BOOL` | S; presentation preference, capped menu distinct from priority | Flag persisted; route/order unchanged | inverse flag |
| FC-064 | Move list priority up/down/drag | MR sidebar/list menu → M.R.reorderRuleList / M0.update | WR sidebar/menu → W.L.reorderRuleList | MW; C0 | `lists.reorder ID BEFORE/end` | C; Direct exception tier remains first | Ordered generated route and DNS outcomes, unchanged row membership | inverse exact order |
| FC-065 | Delete list and rows | MR → M.R.deleteRuleList | WR._deleteList → W.L.deleteRuleList | MW; C0 | `lists.delete ID` preview-bound | D/C; exact row deletion and changed fallback | List/rows removed, unrelated lists/pins unchanged | backup IDs/rows/order |
| FC-066 | Undo latest GUI list route (10 s) | MR.ListRouteUndoView/MP → M.R.undoListRoute | WTray/WD/WR widgets → W.L.undoListRoute | MW GUI; Pending is different | `lists.undo CHANGE` | C; only matching latest GUI route; stale state refusal | Newer GUI switch/edit wins; original binding restored only if valid | inverse; expose expired/unavailable rather than bare revert |
| FC-067 | Inspect source rules, search/filter, inactive/shadow warning | MR → RuleValidator / Store; M.C.controlRules | WR → RuleValidator / Store | MW + Rules M | `rules.inspect [FILTER]` | R; bounded source order, app-path existence, fake-IP translation | List membership/pin/match/network/flags/note and priority exact | none |
| FC-068 | Add/update site/IP/app rule; quick add; Add App | MR/MP/MGuide → M.R.addRule/quickAdd | WR/WD/WTray quick add → W.R.addRule/quickAdd | MW + Add M | `rules.add PATTERN --list ID [--via EXIT]` | C; normalization, explicit list, reserved-range/LAN warnings, app platform | Equal patterns in other lists untouched; inherited vs pinned effect explicit | inverse exact new/prior row; legacy implicit list handled |
| FC-069 | Edit rule pattern and match kind; Edit dialog/context menu | MR.rowMenuItems/update binding → M.R.updateRule | WR Edit dialog/trait menu → W.R.updateRule | MW; Add is only partial update, no ID edit | `rules.update ID PATTERN MATCH` | C; exact/suffix/wildcard/app/IP validators, fake-IP mapping | Same ID/list/pin/order; intended route changes only | inverse prior row |
| FC-070 | Set TCP/UDP/both on app/IP rule | MR.QuietNetworkMenu → M.R.setNetwork | WR Edit/trait menu → W.R.updateRule | MW + Add M partial | `rules.network-set ID NETWORK/both` | C; domain transport narrowing rejected | TCP/UDP route projections agree, duplicate checks scoped | inverse network |
| FC-071 | Enable/resume a rule | MR row/search checkbox → M.R.setRuleEnabled | WR row/search → W.R.setRuleEnabled | MW; C0 | `rules.enable ID` | C; paused list still gates row | Row flag true, list pause not silently cleared | inverse flag |
| FC-072 | Disable/pause a rule | MR → M.R.setRuleEnabled | WR → W.R.setRuleEnabled | MW; C0 | `rules.disable ID` | C; show next winning route | Row inactive, source position and pin retained | inverse flag |
| FC-073 | Add/edit/clear note | MR note popover → M.R.setRuleNote | WR._editNoteDialog → W.R.setRuleNote | MW; C0 | `rules.note-set ID NOTE` | S; note is untrusted display text | Note exact, no command evaluation or route edit | inverse note |
| FC-074 | Pin concrete exit for one rule | MR row/menu → M.R.pinRule | WR row/menu → W.L.pinRule | MW + Add M partial | `rules.pin ID EXIT` | C; concrete tunnel/group/Direct, list membership stays | Pin persists and overrides list route only for row | inverse pin |
| FC-075 | Use list route / clear pin | MR row/menu → M.R.pinRule(nil) | WR row/menu → W.L.pinRule(null) | MW + Add M scoped inheritance partial | `rules.unpin ID` | C; show inherited target and follow-default state | Override removed, current declared binding inherited | inverse prior pin |
| FC-076 | Move/reorder one or selected rules (drag/drop/context/bulk) | MR drag/menu/bulk → M.R.moveRules | WR drag/menu/bulk → W.L.moveRules | MW; C0 | `rules.move IDS LIST BEFORE/end` | C; one logical bulk request, stable source order, pins retained | Exact membership/order; duplicates/target state revalidated | inverse exact IDs/list/order, preserve newer edits |
| FC-077 | Delete one rule | MR row context → M0.update; M.R.removeRule available | WR row menu → W.R.removeRule | MW + Remove M | `rules.remove ID` | D/C; ID disambiguates duplicates | Only selected row removed; fallback projection matches preview | inverse row and neighbor position |
| FC-078 | Bulk enable selected rules | MR.bulkActionBar → M0.update | WR._BulkActionBar → W0.update | MW; C0 bulk | `rules.enable-many IDS` | C; explicit set, one apply/change | Selected flags true, list flags and others unchanged | inverse each old flag |
| FC-079 | Bulk pause selected rules | MR.bulkActionBar → M0.update | WR._BulkActionBar → W0.update | MW; C0 bulk | `rules.disable-many IDS` | C; preview all winning-route effects | Exact selected flags false; no partial silent success | inverse each old flag |
| FC-080 | Delete selection / Delete key / multi-row context delete | MR.onDeleteCommand/bulk/rowMenuItems → M0.update | WR bulk → W0.update; row menu deletes one | MW; C0 bulk | `rules.remove-many IDS` | D/C; exact set/affected lists, one logical transaction | Only declared IDs removed; IDs/order recoverable | backup/inverse exact rows; stale bulk refusal |

## Observations, logs and tests

| Test ID | Operation / UI gestures | macOS UI → owner | Windows UI → owner | Current availability / CLI-control | Proposed CLI / control | Risk / prerequisites | Verify | Undo / recovery |
|---|---|---|---|---|---|---|---|---|
| FC-081 | Inspect Recent / Show all | MP/MR Recent → M.N.recentHosts | WD/WR Recent → W.F.recentHosts | MW; C0 | `recent.list` | R; On, bounded session window | Same filtered uncovered/default-route hosts and process age | none |
| FC-082 | Route Recent host into chosen/new list | MP.RouteViaMenu/MR → M.R.quickAdd + M.N.hideRecent | WD/WR → W.F.routeRecent or W.R.quickAdd + hideRecent | MW + Add M partial | `recent.route HOST LIST` | C; preview registrable-domain heuristic and existing scoped update | Correct suffix/list inheritance; hide only on successful edit | inverse row plus session hidden state if retained |
| FC-083 | Hide Recent row | MP/MR → M.N.hideRecent | WD/WR → W.F.hideRecent | MW; C0 | `recent.hide HOST` | U; until next Turn On, no routing effect | Row hidden from UI only; samples/rules unchanged | session; no connectivity restart to unhide |
| FC-084 | Inspect Can't reach, reason, exit and time | MFail/MP Show/MEx → M.F.failedHosts | WLogs/WD line → W.F.failedHosts | MW + Failed M | `failed.list` | R; On; log-detail/sampling limits; not HTTP status | Domain vs ip:port, hidden rows, reason and age accurate | none |
| FC-085 | Route failed row via exit | MFail → M.F.routeFailed | WLogs → W.F.routeFailed | MW + Add M partial | `failed.route ROW EXIT` | C; routable name, explicit list/legacy exit selection, domain widening preview | Exact suffix rule + selected exit; hide only after success | inverse rule and session hidden state |
| FC-086 | Never block failed row | MFail → M.F.neverBlockFailed → M.B.addBlockException | WLogs → W.F.neverBlockFailed/addBlockException | MW; C0 | `failed.never-block ROW` | C; blocked-list reason, normalize trailing dot | Exception changes block result; hides only successful row | inverse exception plus session state |
| FC-087 | Dismiss one failed row | MFail/MEx → M.F.hideFailed | WLogs → W.F.hideFailed | MW; C0 | `failed.hide ROW` | U; session only, not network recovery | Row hidden; daemon counters/rules unchanged | session |
| FC-088 | Clear all displayed failed rows | MFail Clear → loop M.F.hideFailed | WLogs FailedPane Clear → loop W.F.hideFailed | MW; C0 | `failed.clear IDS` | U; bounded exact displayed set, not persisted-history erasure | All selected IDs hidden, no counter/log deletion | session |
| FC-089 | Inspect Connections by exit, expand host rows, choose time window | MLogs/MEx → M.E.exitRows/exitsTotals/failedHosts | WLogs.ExitsTable → W.E.exitRows/exitsTotals/failedHostsForExit | MW + Failed M partial; W Flows not same counters | `exits.stats WINDOW [EXIT]` | R; since-On vs last5min baseline, Problems lacks opened counts | Same totals/failure rate; missing count remains unknown | none |
| FC-090 | Reset Connections counters | MLogs Reset → M.E.resetExits | WLogs Reset → W.E.resetExits | MW; C0 | `exits.reset` | U; app display baseline only, not daemon reset | Baseline/time change, raw samples and traffic unchanged | session if old baseline retained; otherwise no reconstruction promise |
| FC-091 | Query/filter/search logs incl failed-row click and Show all lines | MLogs/MFail → local visible rows, LogCenter | WLogs → visible lines, LogCenter | MW + Logs (different sources/privacy) | `logs` bounded filters; optional app log query | R/P; M server-token redaction can fail; W has no server redaction | Correct source/threshold/time/search/limit and explicit redaction status | none; withhold sensitive lines if safe redaction unavailable |
| FC-092 | Follow/pause live logs and scroll behavior | MLogs.follow → ScrollViewReader | WLogs._follow → viewport/windowed lines | MW UI; W Watch partial | `logs.follow` or UI-only scroll mode | R/U; cancellable bounded stream | Follow updates without changing logs/settings; pausing stops display movement | session |
| FC-093 | Clear visible log ring | MLogs Clear → LogCenter.clear | WLogs Clear → LogCenter.clear | MW; C0 | `logs.clear-view` | U/D; in-memory ring only, not disk log deletion | Ring empty, log files remain and future lines arrive | limited; prior ring may be lost, no pruning implied |
| FC-094 | Copy visible log lines | MLogs.copyVisible → NSPasteboard | WLogs._copy → Clipboard | MW UI; Logs is partial read substitute | `logs.export FILTERS` to authorized sink | R/P; filters and redaction, clipboard is disclosure | Only selected filtered/redacted lines leave process | limited; copied data cannot be recalled |
| FC-095 | Copy exit counters | MLogs.copyExits → NSPasteboard | WLogs._copyExits → Clipboard | MW UI; C0 export | `exits.export WINDOW` | R/U; same baseline/window | Exported table equals displayed rows/totals | none |
| FC-096 | Test host / Probe / Retry (row, trace or IP warning) | MR buttons/context → M.P.runHostProbe → daemon probe | WR → W.P.runHostProbe → service probe | MW GUI; service IPC probe exists, CLI C0 | `probe HOST --via EXIT` | N; explicit request, On, available exit, no concurrent probe, block policy | Forced exit and elapsed/result clear; never claims actual original-flow route | limited; request cannot be undone |
| FC-097 | Test all enabled testable sites in list | MR Test all → M.P.runBatchProbe | WR Test all → W.P.runBatchProbe | MW; C0 | `probes.batch LIST` | N; explicit bounded set, pins honored, one active probe | Sequential progress/results; paused/app/non-testable rows excluded | limited; completed network requests remain |
| FC-098 | Stop batch test | MR Stop → M.P.stopBatchProbe | WR Stop → W.P.stopBatchProbe | MW; C0 | `probes.cancel REQUEST` | U/N; caller-owned active batch | No next probes scheduled; cancellation vs completed result distinguished | limited; in-flight helper request may finish |
| FC-099 | Dismiss test result | MR result × → M.P.clearProbe | WR result × → W.P.clearProbe | MW; C0 | `probes.clear RESULT` | U; presentation result only | Selected result removed, no routing mutation | session |

## Settings, blocking and backups

| Test ID | Operation / UI gestures | macOS UI → owner | Windows UI → owner | Current availability / CLI-control | Proposed CLI / control | Risk / prerequisites | Verify | Undo / recovery |
|---|---|---|---|---|---|---|---|---|
| FC-100 | Inspect preferences and effective OS state | MS → M0.settings + HelperInstaller state | WS → W0.settings + launch backend | MW + Status log level only | `settings.inspect` | R; desired/applied/OS state distinguished | Every setting and relevant denial/deferred effect visible | none |
| FC-101 | Launch at login | MS setting → M0.updateSettings → HelperInstaller.setLaunchAtLogin | WS → W0.updateSettings → RegistryLaunchAtLogin | MW; C0 | `settings.launch-at-login BOOL` | S/H; denied/disabled: human checks macOS Login Items & Extensions → Open at Login, or Windows Settings → Apps → Startup → Wayfork; managed/write denial requires device administrator | Read-only registration/effective-state recheck after human action; W backend currently sees HKCU Run only, not OS startup suppression. No logout/relaunch test automatically | inverse OS/preference if permitted |
| FC-102 | Connect on launch | MS → M0.updateSettings | WS → W0.updateSettings | MW; C0 | `settings.connect-on-launch BOOL` | S; future launch effect, no implicit app restart | Stored preference; deferred effect reported | inverse preference |
| FC-103 | Automatic reconnect | MS → M0.updateSettings | WS → W0.updateSettings | MW; C0 | `settings.auto-reconnect BOOL` | C; apply/recovery behavior impact | Stored/generated policy and next failure behavior in isolation | inverse policy |
| FC-104 | Tunnel-failure notifications | MS → M0.updateSettings | WS → W0.updateSettings | MW; C0 | `settings.notify-failure BOOL` | S/H; human allows Wayfork under macOS System Settings → Notifications or Windows Settings → System → Notifications; if managed, ask device administrator | Recheck preference and permission separately after human action; current notifiers do not expose effective permission, so delivery remains unknown rather than verified | inverse preference; OS permission changed only by human |
| FC-105 | System resolver override | MS → M0.updateSettings | WS → W0.updateSettings | MW; C0 | `settings.system-dns BOOL` | C; replaces user's resolver while On; platform mechanism differs | Helper resolverOverride active/failed; restore exact original on undo | inverse preference + resolver record; failed effect explicit |
| FC-106 | Direct DNS mode and custom addresses | MS dnsMode/commitDNS → M0.updateSettings | WS._setCustomDNS/_commitDNS → W0.updateSettings | MW; C0 | `settings.direct-dns MODE RESOLVERS` | C; valid IP list; system vs custom clear | Generated DNS and original target resolution meet intended state | inverse directDNS |
| FC-107 | Log detail | MS setting → M0.updateSettings; M.C.controlSetLogLevel | WS → W0.updateSettings | MW + LogLevel M | `log-level LEVEL` / `logLevel.set` retained | C/P; Problems disables some counters, debug exposes host names | Persisted/applied level; counting capability updated | inverse level; existing M legacy journal |
| FC-108 | Log retention days / stepper | MS.commitRetention → M0.updateSettings → logs.prune | WS NumberBox → W0.updateSettings → logs.prune | MW; C0 | `settings.log-retention DAYS` | D/S; 1–365, preview pruning separately, irreversible file deletion | Preference correct; deleted-file effects enumerated only after explicit commit | inverse preference only; pruned files unrecoverable |
| FC-109 | Inspect bundled block list, age/availability/count | MS.BlockingSection → M.B.blockList/blockListHint | WS._BlockingSection → W.F.blockList/blockListHint | MW; C0 | `blocking.status` | R; missing asset and log-detail count limitations | Version/count/age and disabled reason; no Update now handler invented | none |
| FC-110 | Toggle blocking | MS → M.B.setBlockList | WS → W.F.setBlockList | MW; C0 | `blocking.set-enabled BOOL` | C; bundled asset required | Generated block/NXDOMAIN behavior; original target verified | inverse flag |
| FC-111 | Add Never block exception | MS field → M.B.addBlockException | WS field → W.F.addBlockException | MW; C0 | `blocking.exceptions-add HOST` | C; domain normalization, duplicates | Exact exception ahead of block list, no unrelated Direct rule | inverse added exception |
| FC-112 | Remove Never block chip | MS chips → M.B.removeBlockException | WS chips → W.F.removeBlockException | MW; C0 | `blocking.exceptions-remove HOST` | C; host may become blocked | Only exact normalized entry gone; effective result checked | inverse exception/order |
| FC-113 | Export setup without secrets | MS.ExportSheet → M.I.exportStore(false) | WBack/WS → W.I.exportStoreTo | MW; C0 | `backup.export` to explicit file | P/file write; metadata still sensitive, not a diagnostic sanitizer | Compatible schema, no keys/passwords/UUID secrets; no implicit overwrite | limited; remove only known newly created output if authorized |
| FC-114 | Export setup with secrets checkbox | MS.ExportSheet → M.I.exportStore(true) | WBack/WS → W.I.exportStoreTo | MW; C0 | `backup.export-private` protected sink/user action | P/H; independent secret-export permission, private file | Exact requested content, restrictive access; no stdout/log/journal leaks | limited; exported secret cannot be recalled |
| FC-115 | Pick/import JSON and inspect preview | MS.ImportSheet → M.I.pickImportDocument, StoreImporter.preview | WBack/WS → W.I.readImport, StoreImporter.preview | MW; C0 | `backup.preview` protected input | R/P; valid export version, disclose skipped/foreign app rules/proxy conflicts | Merge/replace/cascade counts match; zero writes/secrets changes | none; cancel no effects |
| FC-116 | Merge imported setup | MS.ImportSheet Merge → M.I.performImport | WBack/WS Merge → W.I.performImport | MW; C0 | `backup.merge PREVIEW` | P/C; exact preview/state, stage old secrets, slot/name conflicts | Applied IDs/duplicates/settings/skipped rows match preview; partial failure explicit | protected/backup exact affected set |
| FC-117 | Replace all imported setup | MS.ImportSheet Replace confirmation → M.I.performImport | WBack/WS Replace confirmation → W.I.performImport | MW; C0 | `backup.replace PREVIEW` | D/P/C; exact destructive authorization, settings/login/orphan-secret impact | Full before/after matches preview; failed secret write preserves old recoverable state | protected/backup; defer orphan cleanup until safe commit |
| FC-118 | Export sanitized diagnostics | MS.DiagnosticsSheet / failure action → M0.exportDiagnostics → DiagnosticsExporter | WBack/WS / alert → DiagnosticsExporter.export | MW; C0; W diagnostics is service-only partial | `diagnostics.export` to explicit file | R/P/file write; include app/service, sanitized plan and bounded logs | Synthetic secrets absent from all zip members, errors and system info | limited; created file can be removed only if safe/authorized |
| FC-119 | Include server addresses in diagnostics | MS.DiagnosticsSheet checkbox → M0.exportDiagnostics(true) | WBack._DiagnosticsDialog checkbox → exporter includeServerAddresses | MW; C0 | `diagnostics.export-addresses` protected sink/user action | P; explicit address-disclosure permission; no keys included | Address opt-in exact, remaining secrets still stripped | limited; disclosure irreversible |

## Guide and presentation coverage

Windows has no guide view/state owner at this baseline. F22/WM20 is reserved work;
F25 must advertise these operations as unsupported on Windows until that owner exists.
This inventory does not approve implementing a Windows guide as incidental CLI work.

| Test ID | Operation / UI gestures | macOS UI → owner | Windows UI → owner | Current availability / CLI-control | Proposed CLI / control | Risk / prerequisites | Verify | Undo / recovery |
|---|---|---|---|---|---|---|---|---|
| FC-120 | Inspect welcome progress/card ticks/try-it result | MGuide/MCard → M.H.guideState; GuideTryItCheck | No owner | M; C0; W platform gap | `guide.status` | R; progress separate from current routing proof | Outcome/stoppedAt/card ticks honest, old sample not current verification | none |
| FC-121 | Open/resume/replay welcome guide | MP Continue/MS Show → M.H.openGuide/replayGuide | No owner | M UI; W gap | `guide.open [resume/replay]` | U/H; interactive display; locked user_action | Correct resumed step, existing setup intact | session close |
| FC-122 | Back/Next/rail/Continue anyway navigation | MGuide.advance/goBack → M.H.guideStepChanged | No owner | M UI; W gap | `guide.progress STEP` or UI-only navigation | U; step prerequisites; Continue anyway is not verified success | Correct current step; no synthetic connected/verified claim | session; site rollback separate FC-128 |
| FC-123 | Skip guide | MGuide → M.H.skipGuide | No owner | M; C0; W gap | `guide.skip` | S/U; persistent outcome | skipped stored; window closes, setup retained | inverse prior guide outcome |
| FC-124 | Finish / Done / Skip this test step | MGuide → M.H.finishGuide | No owner | M; C0; W gap | `guide.finish` | S/U; do not imply target success if test skipped | finished/cardActive stored; exact verification outcome retained | inverse guide fields |
| FC-125 | Finish setup later / close titlebar / Cmd-W | MGuide/GuideWindowController → M.H.recordGuideWindowClosed | No owner | M UI; W gap | `guide.close` | U/S; preserve stoppedAt without skip | Resume available; rules/tunnels unaffected | session reopen |
| FC-126 | Replay/reset Getting started tips | MS Show → M.H.replayGettingStartedCard | No owner | M; C0; W gap | `guide.card-reset` | S/U; clear ticks/dismissal only | Three tips reset; source setup untouched | inverse guide fields |
| FC-127 | Dismiss Getting started card × | MCard → M.H.dismissGuideCard | No owner | M; C0; W gap | `guide.card-dismiss` | S/U | Dismissal persists, no routing edits | inverse dismissal or explicit replay |
| FC-128 | Guide pick sites / except these / Back restores sites | MGuide.commitSites/undoSites → M.R.quickAdd, M0.setDefaultTunnel/update | No composite owner; rules/default operations exist | M GUI; C0; W guide gap | Compose `rules.add` + `routing.default-set` as previewed transaction | C; exact guide-created edits; never restore wholesale over later GUI changes | Only chosen sites/default change; Back preserves intervening user changes | inverse per-field/row; current GUI snapshot logic is not reusable safety proof |
| FC-129 | Open chosen site / verify try-it sample | MGuide.openSite → NSWorkspace.open; GuideTryItCheck | No guide; caller can perform original safe read | M UI/human; W guide gap | Return original-read instruction; explicit `probe` separate | N/H; default browser/auth stays with person/client, never replay a write | Fresh actual matching flow and original response, not forced probe | limited; external request cannot be undone |
| FC-130 | Search, clear search, select list/rows, multi-select, expand cards/exits, Show winner, picker choice, color draft | MR/MEx/MT/MG/MLogs local state; M.R.rememberRuleList | WR/WLogs/WT/WG local state; W.L.useList/expandList | MW UI; relevant data reads above | `ui.view` optional handoff; bounded inspect/trace filters substitute | U; no domain write until explicit commit | Selection/expansion/focus only; preferred-list state not routing priority | session; restore preference if retained |
| FC-131 | Cancel add/edit/import/export dialogs; cancel draft/note; dismiss alert/error | ML/MW/MS/MR/MG → dismiss/Alerts; no model write | WL/WW/WBack/WR/WG/AlertHost → Navigator.pop/W0.dismissAlert | MW UI; C0 | Cancel request/draft or human handoff | U/P; cancel private staging; subscription cancellation FC-034 | Zero source/secret/file writes before commit; alert close not operation success | none; dispose staging, retain prior state |
| FC-132 | Preview existing/proposed change | No general GUI preview; M.C.commit dryRun | Import/delete UI previews; no app endpoint | new + Add/Remove/ListRoute M dry-run subset | Per-operation preview / `--dry-run` | R/P; read-only validation, no pruning/fetch unless explicitly requested | Effects/IDs/requirements same as matching later apply; zero writes | none |
| FC-133 | Keep pending CLI change | No GUI button; M.C.controlConfirm | No owner | M + Pending; W gap | `confirm CHANGE` | C; ID/state/verification gate; legacy bare confirm only legacy slot | Exact change confirmed after target and agent round trip | limited; automatic recovery obligation ends |
| FC-134 | Revert pending CLI change / deadline recovery | No GUI button; M.C.controlRevert/revertControlChange/revertLeftoverControlChange | No journal owner | M + Pending; W gap | `revert CHANGE` | C; caller's exact change, durable private inverse | Persisted+runtime restored, newer GUI edits preserved; failure remains visible | inverse limited to own forward effect |
| FC-135 | Inspect change progress/lost reply/recovery | No GUI action; M.C.controlStatus pending | No source-change owner | new + Status M pending partial | `changes.inspect REQUEST/CHANGE` | R; IDs distinct, no accidental confirm/retry after lost reply | Accepted/applied/connected/verified/confirmed/recovered distinct | none |

### Human steps and read-only rechecks

These are handoffs for the already running app, not permission to start/restart it,
change accounts automatically, elevate, replace protected files or retry a connection.
Only return an executable resume command when the installed help advertises it. Today's
`wayforkctl status` can recheck runtime state; it cannot prove that a private value is
readable or that notification permission is granted. Proposed secret/OS inspection is a
gap until implemented. The current secret getters collapse read errors into nil/null;
an empty field therefore does not justify clearing or replacing a secret.

| Blocker | Concrete human action | Separate recheck; stop condition |
|---|---|---|
| macOS Keychain locked or access denied, FC-036–039 | Unlock the desktop. In Keychain Access unlock the login keychain; approve Wayfork's specific access request if one appears and the user recognizes it. Return to the selected tunnel in the running app. | Recheck access/presence without returning values. If access remains denied, keep the old material and report failure; no repeated prompts, unlock automation or reconnect. |
| Windows DPAPI unavailable, FC-036–039 | Unlock the original Windows user session that owns the saved data. DPAPI has no separate Wayfork unlock dialog. If that account cannot decrypt the material, obtain the known credentials/passphrase/original sharing link from the user or a trusted private backup. | Recheck decryption first. If still unreadable, stop; no blob deletion, account switching or ACL changes. Re-entry/replacement or backup restore is a separate explicitly authorized edit, not a read retry. |
| Missing OpenVPN credentials/passphrase | Human opens Tunnels, expands the named profile, enters Login username/password or Key passphrase and presses Return. For lost sharing-link material, use Replace Link with the original provider link. | Recheck save/access result, then runtime state read only. A connection retry/enable requires its own applicable operation and authorization. Never ask for plaintext in chat or shell arguments. |
| Interactive MFA, challenge-response or external authentication required | State that Wayfork has no implemented interactive MFA/challenge-response flow. Ask the profile/provider administrator for a supported authentication setup, or stop for an independently supported external client. | No Wayfork resume command is promised for MFA. Do not treat entering an OTP into the saved-password field as an implemented authentication workflow. |
| Launch at login denied/disabled, FC-101 | Human allows/adds Wayfork in macOS System Settings → General → Login Items & Extensions → Open at Login, or enables Wayfork in Windows Settings → Apps → Startup if listed. For a managed denial or refused registry write, ask the device administrator to permit the current-user startup registration. | Recheck registration and any available effective OS state. The Windows backend reads HKCU Run only; suppression can remain unknown. No automatic logout, relaunch, registry-permission workaround or elevation. |
| Notifications denied/unavailable, FC-104 | Human allows notifications for Wayfork in macOS System Settings → Notifications → Wayfork, or Windows Settings → System → Notifications → Wayfork, and checks the global notification switch. If Wayfork is absent or policy forbids it, report that condition to the device administrator. | Recheck exposed permission state separately from the app preference; current backends do not expose that state. Leave delivery unknown. A controlled delivery test needs its own authorized test environment; do not fail a real tunnel to test a toast. |

## Coverage decisions and dependencies

- **Popover and tray:** global switch FC-003/004; tunnel/group cards FC-002/006/021–024/
  045/048; Fix, Show, Settings, Logs, Connections, Manage lists, quick-add focus and tray
  left click FC-018; Quit FC-005; tray reconnect-all FC-007; list route/Undo/context pause
  FC-060–066; quick add FC-068; Recent FC-081–083; card controls FC-120–127.
- **Tunnel/group pages and dialogs:** all Add/file/drop/paste/replace/credential/copy/delete
  actions FC-021–054; default toggles FC-055; group member context/drag actions FC-051–053;
  Show rules/navigation FC-018; app/file/folder selection FC-016/027/130/131. Name, DNS,
  proxy-port, validation/focus and secure-field edits map to their commit operation,
  not an extra hidden generic store-write endpoint.
- **Rules/list pages:** creation/rename/color/route/visibility/priority/pause/deletion/Undo
  FC-056–066; row/context/trait menus and transport edits FC-067–077; selection and drag
  FC-076/078–080/130; Delete key FC-080; recent adds/new list FC-057/082; trace/search/
  Show winner FC-013/067/130; Reveal FC-017; Test/Retry/Test all/Stop/dismiss FC-096–099.
- **Logs and counters:** toolbar/filters/search/follow/copy/clear/reset/expand/time-window
  FC-084–095/130; failed-row click → log filter FC-091; Show all lines → clear filter,
  not a routing write; failed Route via/Never block/dismiss/clear FC-085–088.
- **General/backup:** every toggle/field FC-100–112; helper/service/About FC-002/008–012;
  logs folder FC-019; both export modes/import modes/diagnostic address opt-in
  FC-113–119; guide replay/card reset FC-121/126; all cancellation FC-131.
- **Guide:** welcome/rail/footer/skip/close/finish FC-120–125; helper approval FC-009/011;
  import/name/credentials FC-024–037; site chips/mode/commit/Back FC-128/130; global switch
  FC-003/004; browser-open and try-it FC-129. Getting-started Show me routes to quick add,
  Can't reach or Rules via FC-018; automatic ticks follow the underlying accepted gesture.
- **Not user actions today:** seed-directory import and automated schema migration,
  cleanup, crash backoff, secret-orphan pruning, network watching and probe scheduling
  are internal lifecycle paths. They matter to verification/recovery but are not new
  unrestricted maintenance commands. No factory reset, global restart, list refresh,
  LAN proxy sharing, new tunnel transport or Windows guide is silently added here.
- **Platform differences:** M supports XHTTP through Xray; W's transport parser/owner is
  not equivalent. App rules use `.app` bundles M and version-aware `.exe` paths W.
  M uses Keychain/SMAppService/Login Items; W uses DPAPI/HKCU Run and installer service/UAC.
  Failed/recent/counters are app views, not equivalent to W service live `connections`.
  Source-list CLI mutation exists M in source, not W; F24 acceptance remains pending.
- **Protected and operator steps:** helper consent FC-011, installer repair FC-012,
  provider account/device interaction FC-035, inaccessible secret stores FC-036–039,
  login/notification denial FC-101/104, and authenticated original read FC-129 must
  identify the human action separately from a later read-only recheck. Supply a resume
  command only if supported by installed discovery; unsupported interactive MFA is a
  stop, not a promised handoff protocol. Never wait on a hidden dialog while locked. Turn Off/Quit/helper
  reinstall/repair FC-004/005/010/012 are separately authorized operator work, never
  suggested as automatic repair for a hostname timeout.

Stage dependencies remain those of the full-control roadmap: 1 → feature approval → 2 →
design approval → 3; 4 → 5 is macOS diagnosis/guarded state; 6 follows 3 for Windows app
control; 7 joins 5 and 6; 8 → 9 → 10 → 11 → 12. In the matrix, the earliest owners are:
FC-001/002/132–135 (3/5/6/7), FC-013/014/096 (4/7), FC-022/023/006 (5/7),
FC-045–080 (8), FC-041–044/100–112 (9), FC-021/024–040/113–117 (10), and the remaining
diagnostics/lifecycle/guide coverage (11). Stage 12 proves locked-desktop and native
behavior. A later row never overrides an earlier safety dependency.

F25/M21/WM23 were unused in both parents at this baseline; M19 and WM20/WM21 are already
reserved, M20/WM22 belong to F24. Original F21/M17/WM19 history and owed live checks remain
unchanged. Features for F25 were explicitly approved by the maintainer on 2026-12-18 and Design
was explicitly approved on 2026-12-20, releasing stage 3 (Implementation).
