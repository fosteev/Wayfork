# Changelog

All notable changes to Wayfork are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.15.2] — 2026-12-30

### Fixed

- **Blocked today (Windows and macOS)** ([#11](https://github.com/fosteev/Wayfork/issues/11)).
  The counter now includes blocked DNS lookups and connections at Normal log detail.
  The extra sing-box events stay in memory. A dash indicates an unavailable count.
- **Windows Event Log** ([#10](https://github.com/fosteev/Wayfork/issues/10)).
  One-way UDP flows now produce a debug message in Wayfork. The dashboard hint and
  diagnostic counts remain available.

## [0.15.1] — 2026-12-29

### Fixed

- **Fastest groups (macOS & Windows)** ([#8](https://github.com/fosteev/Wayfork/issues/8)).
  When tunnels cannot reach a common probe endpoint, Wayfork keeps the current tunnel
  if available and otherwise picks the first reachable member in group order.

## [0.15.0] — 2026-12-25

### Added

- **Custom HTTPS probe URL (macOS & Windows)** ([#8](https://github.com/fosteev/Wayfork/issues/8)).
  Configure an optional `https://` probe endpoint under Settings › General › Reliability
  (`Tunnel check`), applied live without restarting `sing-box` and with no hidden fallback
  to default providers. Extends `RuntimePlan` with backward-compatible optional `probeURL`
  and `groupPolicies` fields.

### Changed

- **Probe endpoint fallback and `Fastest` group steering (macOS & Windows)**
  ([#8](https://github.com/fosteev/Wayfork/issues/8)). Tunnel probes fall back from
  Cloudflare (`cp.cloudflare.com/generate_204`) to Google (`www.gstatic.com/generate_204`)
  with a 5-minute sticky TTL when the primary endpoint fails. `Fastest` groups now emit
  `selector` outbounds steered by the daemon/service with 50 ms hysteresis and
  mixed-endpoint alignment so members are compared on the same probe endpoint.

## [0.14.0] — 2026-12-21

### Added

- **macOS `wayforkctl`.** Discover commands and their requirements with `help --json`
  and `capabilities`. Use `doctor` to see why a destination took a particular route.
  Enable, disable or retry a tunnel from the CLI. Enable and disable support a dry run
  and automatic rollback. Inspect, confirm or revert a pending change by ID.

### Fixed

- **Windows tray menu** ([#9](https://github.com/fosteev/Wayfork/pull/9)). Latency
  updates no longer rebuild the menu in the background. Opening a changed menu
  releases the previous menu and all its submenus, preventing a desktop heap leak.

## [0.13.3] — 2026-12-15

### Fixed

- **WireGuard recovery on macOS and Windows** ([#5](https://github.com/fosteev/Wayfork/issues/5)).
  When a peer's public IP changes, Wayfork keeps its hostname and sing-box 1.14.9
  looks it up again on handshake retries. Other tunnels keep running. Use a hostname
  in the WireGuard `Endpoint` field to enable recovery.
- **Windows Rules layout.** At narrow window widths, `Test all` and the exit selector
  move below the list title so the controls stay visible.

## [0.13.2] — 2026-12-15

On-demand rule host probing on macOS and Windows, plus a searchable exit picker and
submenu stability fix in macOS Rules settings.

### Added

- **On-demand `Test` and `Test all` host probing (macOS & Windows).** Probe individual
  domain/IP rules, Route Trace results, or an entire rule list through its resolved exit
  directly from Settings › Rules, with live progress and a `Stop` action during batch runs.
- **Searchable exit picker in Settings › Rules (macOS).** Replaced native context-menu
  dropdowns in Settings › Rules (list header, `Everything else`, `Switch route…`, pinned
  rule chips, and New list sheet) with a searchable `.popover` picker supporting multi-token
  search (name, protocol, active group member), keyboard navigation (`↑`/`↓`/`Enter`/`Esc`),
  status glyphs, and live latency without closing on updates.

### Fixed

- **Open exit menus no longer collapse every second (macOS).** `AppModel` now caches
  latency and group states and only notifies observers on actual value changes instead of
  every 1-second traffic counter tick; native `Menu` exit lists (menu bar popover and rule
  row context menu) also drop the nested `N more…` submenu in favor of a flat scrollable
  list.

## [0.13.1] — 2026-12-14

Keep tunnel latency steady across sing-box restarts when toggling a tunnel on both macOS
and Windows.

### Fixed

- **Latency preserved across tunnel toggles (macOS & Windows).** Enabling or disabling one
  tunnel no longer clears latency history and sparklines or re-probes every other tunnel
  from scratch when sing-box restarts. Both the macOS daemon (`LatencyProber`) and Windows
  service now keep existing tunnel samples across restarts, drop disabled tunnels, probe
  only newly enabled tunnels immediately, and re-apply *first live* group selectors;
  histories still clear on Turn Off.
- **No blank latency flash during restart.** Both the macOS and Windows apps keep the last
  known latency figures visible on untouched tunnels while sing-box restarts, instead of
  flashing `—` until the next traffic snapshot arrives.

## [0.13.0] — 2026-12-14

Named rule lists (F24), redesigned Split Workspace Rules UI, Route Trace, and live
per-rule traffic on both macOS and Windows.

### Added

- **Named rule lists (F24).** Rules now live in user-owned purpose lists (such as AI
  Services, Work, or Banks) independent of exits. Switch a list's exit in one click from
  Settings, the macOS menu bar popover, or the Windows Dashboard/tray with a 10-second
  Undo bar; pin individual rules to keep their own exit across list switches; pause whole
  lists (skipping all rows including pins). Existing stores migrate automatically,
  preserving runtime precedence and placing previously inactive duplicates into visibly
  paused lists.
- **Split Workspace Rules UI (macOS & Windows).** Settings › Rules is now a two-pane
  workspace: a left rail with `Search or test site…`, `Direct first`, draggable numbered
  `Priority lists` (accepting dragged rule rows from the table), `Discovery › Recent
  sites`, and a pinned `Everything else` fallback footer; and a right detail pane with
  inline quick-add, bulk multi-select actions (`Move to list`, `Pause`, `Delete`),
  quiet inline match/protocol pickers, clickable pin chips, `Shadowed by <List> · Show →`
  jumps, and popover/dialog notes.
- **Route Trace.** Typing a domain or IPv4/CIDR into the Rules search bar evaluates it
  against the exact active sing-box rule order (`RuleTrace`) and shows which exit and
  list win, which later rules are shadowed, and caveats when active app or transport-narrowed
  rules could apply.
- **Per-rule traffic (macOS & Windows).** Both the macOS daemon and Windows Go service
  now attribute live per-connection rates and totals to the winning F24 rule UUID,
  displayed inline per row (`tabular-nums`, full breakdown in tooltips) and aggregated on
  each list in the rail without rebuilding inline editors on 1-second ticks.

### Changed

- **Store schema 4, export version 4.** Stores and exports written by 0.13.0 carry named
  rule lists; older builds refuse them cleanly instead of discarding list metadata.
- **Settings window sizing (macOS).** Default window size raised from `820 × 560` to
  `920 × 600` (minimum `840 × 520`), removing the rigid inner 800 pt lock on Rules.

### Fixed

- Preserve stored Keychain / DPAPI secrets when `store.json` fails to load, comes from a
  newer schema, or is reset to a backup, instead of pruning them as orphans on startup.

## [0.12.0] — 2026-12-09

Subscriptions from device-limited providers on both platforms. Checked live on macOS
against a Remnawave subscription; the Windows run is still owed.

### Added

- Subscriptions from providers that limit devices (Remnawave and similar panels, whose
  own apps are Happ and INCY) now fetch: the request carries the standard device headers
  (`x-hwid`, `x-device-os`, `x-ver-os`, `x-device-model`). The device ID is derived from
  the machine and the subscription host, so it is stable across reinstalls, different
  for every provider, and the raw machine ID never leaves the computer. Both platforms.
- Provider notices dressed up as servers (`0.0.0.0` or loopback "servers" named "device
  not supported", "expires …") are shown as the provider's message and are never offered
  as tunnels. A reached device limit or a refused device is a plain error in the sheet.

### Fixed

- macOS: the core version string said `0.1.0`, so subscription requests went out as
  `User-Agent: Wayfork/0.1.0`; it now follows the app version.

## [0.11.1] — 2026-11-16

Windows installer fixes for issue #6. Windows-only pre-release for installation
testing; macOS remains on 0.11.0.

### Fixed

- Preserve an equal or newer OpenVPN DCO driver already installed on the system.
  Accept `pnputil` exit 259 only when the driver store contains the required version
  or a newer one, instead of unconditionally rolling back installation.
- Bundle separate signed DCO packages for Windows 10 and Windows 11 and select the
  package matching the OS.
- Leave shared driver packages in place when another application's adapter still
  uses them during Wayfork uninstall.

## [0.11.0] — 2026-10-30

VLESS over XHTTP on macOS through a bundled Xray-core; the Windows build only carries the
version bump. Pre-release until the live check on an XHTTP server passes.

### Added

- macOS: `vless://…?type=xhttp` links import and route like any other tunnel. sing-box has
  no XHTTP transport, so each XHTTP tunnel runs its own bundled `xray` (Xray-core 26.10.29,
  about 64 MB as a universal binary) on a loopback SOCKS5 port, and sing-box reaches it
  through a `socks` outbound. The tunnel card shows the process state, *Show log* and the
  Logs window cover it, and `wayforkctl logs --source xray` reads its log. Windows is
  pending.

## [0.10.2] — 2026-10-29

A popover fix on macOS and licence texts in both packages; everything else as in 0.10.1.

### Fixed

- With many tunnels the macOS popover could grow past the screen and push its footer out
  of reach; the tunnel list height is now capped with room for the whole footer, and the
  list scrolls.

### Changed

- Wayfork is licensed under GPL-3.0-or-later. The macOS app and the Windows installer now
  ship `LICENSE`, `THIRD_PARTY_NOTICES.md` and the licence texts of the bundled
  components (sing-box, OpenVPN, OpenSSL, WireGuard and others).

## [0.10.1] — 2026-10-07

A fix for tunnels imported from WireGuard, Shadowsocks and Trojan configs (issue #4) on
both platforms; everything else as in 0.10.0.

### Fixed

- WireGuard, Shadowsocks and Trojan tunnels were shown as "Not ready · … missing" (and
  could not be switched on) although their secret was stored; the readiness check looked
  in the wrong Keychain/secret slot. Fixed on macOS and Windows (#4).

## [0.10.0] — 2026-10-03

TCP only / UDP only for app and IP rules (F23, issue #3) on both platforms, and the
first-run guide (F22) on macOS. A pre-release like 0.9.0: covered by the test suites; the
live checks (a Discord call with the rule pair below, the guide on a fresh macOS user) are
still owed.

### Added

- **TCP only / UDP only for app and IP rules (F23).** An app or address-range rule can be
  narrowed to one transport; site rules stay as they are. `Discord → Work` plus
  `Discord, UDP only → Not via any tunnel` sends the client through the tunnel and its
  calls direct, instead of one Direct IP exception per voice server. A narrowed rule beats
  a both-networks rule for the same app or range; *Not via any tunnel* still beats every
  tunnel. macOS: an inline *TCP + UDP / TCP only / UDP only* menu in app and IP rows.
  Windows: a *Network* field in the rule editor, which app rules can now open (*Edit*,
  double-click; the path stays read-only), and a chip in the row.
  `wayforkctl rules add … --network tcp|udp` (macOS; it also takes an `.app` path now) and
  `wayforkctl explain --network tcp|udp` (Windows).
- **First-run guide (F22, macOS).** A fresh install opens a small window that does the real
  setup — allow the helper, add a tunnel, pick the first sites, Turn On, open one of them —
  followed by a dismissible *Getting started* card in the popover. Replay from
  *Settings › General*.

### Changed

- **Store schema 3, export version 3.** Builds before 0.10.0 refuse a store or an export
  written by this one rather than silently routing a narrowed rule's traffic both ways.

### Fixed

- **Duplicate app rules after an update (Windows).** Two rules written for older builds of
  the same app that both followed it to the newest build are merged into one.
- **`wayforkctl rules add --network` against an older app** fails with a hint to
  `wayforkctl revert` instead of exiting 0 with a rule for both networks.

## [0.9.0] — 2026-09-25

`wayforkctl` for scripts and coding assistants (F21) and the Windows fixes from the Discord
voice session (issues #1, #2). A pre-release like 0.8.0: covered by the test suites only;
the live check of the macOS control socket and the Windows PC run are still owed.

### Added

- **`wayforkctl` for scripts and coding assistants (F21).** macOS: `logs` reads the app's
  log files with `--source/--level/--grep/--since/--tail/--json` filters and server
  addresses redacted, and works with the app quit. `status`, `failed` and `rules` read
  the running app. `rules add|remove` and `log-level` change it through its control
  socket (`~/Library/Application Support/Wayfork/control.sock`, owner only), and every
  change is undone unless `wayforkctl confirm` follows within `--confirm-within` seconds
  (default 60), also across an app crash. `reconnect` restarts one tunnel. Release
  builds ship the binary in `Contents/Resources/bin`. Windows: `wayforkctl logs` with the
  same filters.

- **`wayforkctl connections` and `explain` (Windows).** Read-only diagnostics on the
  service pipe: `connections` lists every connection sing-box's Clash API currently
  reports — exit, matched rule, upload/download, and a one-way-UDP flag per connection —
  with `--process`/`--exit`/`--udp`/`--one-way` filters; `explain --process <path> |
  --host <h> | --ip <a>` says which rule the applied plan would take, in route order.
  `diagnostics` gained `--tail N` to override its default 200-line log cap (capped at
  5000). Same pipe ACL as every other method; no secrets in the replies.

### Fixed

- **App rules survive an auto-update.** A rule pointed at a Squirrel or MSIX versioned
  install folder (`app-<ver>`, `WindowsApps\<Name>_<ver>_<arch>__<hash>`) stopped matching
  the moment the app updated into a new one (Discord, Slack, …). The rule now matches any
  version of that install, its stored path follows the newest build, and adding the newer
  `.exe` again is recognized as the same rule (Windows).

## [0.8.0] — 2026-09-19

*Connections by exit* on both platforms, and the *Can't reach* pane made to work on the
real sing-box log. A pre-release like 0.7.0: covered by the test suites and a replay of a
live log; the visual walks are still owed.

### Added

- **Connections by exit.** The Logs window (macOS) and the Logs page (Windows) get a
  second view, *Connections*: one row per exit — every tunnel, every group, *Not via any
  tunnel* and the block list — with how many connections went through it since Turn On,
  how many were reached, how many failed and the fail rate; click an exit to see the
  *Can't reach* rows behind it. *Since Turn On · Last 5 min*, *Reset*, *Copy*. Opened
  from the popover footer (⇧⌘L) or *Details* on a failing tunnel card; on Windows from the
  tray menu. Counts come from sing-box's own log lines, so they need log detail *Normal*;
  they are connections, not requests, and say nothing about what happened inside one.

### Fixed

- ***Can't reach* and *Connections* were empty**: the tracker did not read sing-box 1.13's
  log (coloured ids, no match line, info-level failures). Both platforms.
- **VLESS links with REALITY over gRPC import.** They were refused as unsupported since
  the first release although sing-box handles them; REALITY over WebSocket stays refused
  (no server offers it). Both platforms.
- **The popover no longer runs off the screen** with many tunnels: the tunnel and Recent
  lists scroll, the quick add and the footer stay in reach (macOS).

## [0.7.0] — 2026-09-16

The F14–F19 wave on both platforms: friendlier screens, latency on every card, a Recent
list, tunnel groups, local proxy ports, a block list and a *Can't reach* pane. A
pre-release: the code is complete and tested by its suites, the live checks are still
being done.

### Added

- **Latency on every card.** The daemon measures each connected tunnel through sing-box
  every 10 s; cards and rows show the number in a colour band with a 2-minute sparkline,
  and a tunnel that stops answering reads *Not reachable* with a Retry.
- **Recent.** The popover and the Rules page list the sites that went the default way in
  the last 5 minutes, with the app that opened them and a *Route via ▾* menu that turns a
  row into a rule in one click.
- **Tunnel groups.** Several tunnels behind one name: *Fastest* (sing-box's `urltest`
  with hysteresis) or *First live* (the top member that works; the daemon switches the
  selector after every probe round). Rules and the default exit can point at a group; the
  group card shows the member in use and why the others are skipped.
- **Local proxy port per tunnel or group.** A `127.0.0.1:‹port›` SOCKS5/HTTP address
  (from 1081 up) that sends any app through that exit without a rule — for curl, a browser
  profile, Telegram. Loopback only; a port another program holds is reported on the row
  and the engine starts without it.
- **Block ads and trackers.** General › Blocking: one switch backed by a bundled,
  pinned OISD *small* list (56 k domains, compiled into a sing-box rule-set at build
  time), listed names get NXDOMAIN from the resolver and a fast reject on the route,
  *Never block* exceptions, and a *Blocked N today* counter from sing-box's log.
- **Can't reach.** The Logs window lists the connections that could not be established —
  site, the app that opened it, how many tries, why (*no answer*, *refused*, *blocked by
  your list*, *‹tunnel› is down*, …), through which exit — and a click filters the log
  to that site; *Route via* and *Never block* fix the usual causes on the spot. The
  popover says `N sites can't be reached` while it happens.

### Changed

- Wording across the popover, Settings › Tunnels, Rules and General per the variant C
  friction audit: status words (*Connected*, *Can't connect*, *Not reachable*), `N sites`
  instead of `N rules`, match kinds in plain words, *Not via any tunnel* instead of
  *Direct · exceptions*, group headers on the Rules page that say what they mean.

## [0.6.0] — 2026-09-12

Subscription links: paste the URL a VPN service hands out instead of copying its servers
one by one.

### Added

- **Subscription URLs, on both platforms.** *+ Add › Add from link…* also takes an
  `https://` subscription link: *Fetch* loads it, decodes plain link lines or base64 of
  them, lists every server with a checkbox (servers already added start unchecked) and
  every line it could not use with the reason — an unsupported scheme or a bad link skips
  that line, not the import. One-shot by design: the URL is a bearer token for every
  server on it, so it is never stored, logged or refreshed. `http://` is refused.

## [0.5.0] — 2026-09-08

Four more tunnel kinds, all native to the bundled sing-box: nothing new runs, nothing new
is installed, and the same rules, default tunnel and traffic view apply to them.

### Added

- **Four more tunnel kinds, on both platforms.** Next to OpenVPN and VLESS, Wayfork now
  takes a WireGuard `.conf` (file, drag & drop, or pasted) and `ss://`, `trojan://` and
  `vmess://` links. They cost nothing at runtime: like VLESS, each is a few lines in the
  sing-box config — no extra process, no adapter, ready whenever routing is on. WireGuard
  runs inside sing-box's own userspace stack, so it needs no driver and leaves nothing
  behind.
- **One Add-from-link sheet.** *+ Add › Add from link…* recognises the scheme itself and
  previews what it parsed, so a pasted link no longer has to match a menu item; *+ Add ›
  Add WireGuard…* takes a file or pasted config with the same preview. Every link kind
  offers **Copy** with its secret masked in the UI and restored from the Keychain / DPAPI.
- **WireGuard resolvers.** A WireGuard tunnel gets the same per-tunnel DNS choice OpenVPN
  has: *Automatic* uses the `DNS =` line from the conf, and as the default tunnel it
  resolves everything through the tunnel instead of a public DoT server.

### Changed

- A config whose `AllowedIPs` covers less than everything is imported as written and
  flagged: traffic Wayfork sends into that tunnel outside the list is dropped by the peer.
- What sing-box would carry but misroute or silently weaken is still refused at import,
  with the reason named: pre-AEAD Shadowsocks ciphers, SIP003 `plugin=`, VMess `alterId`
  above 0 and non-V2RayN `vmess://` forms.

### Fixed

- Server hostnames are no longer resolved to Wayfork's own fake IPs while it is running —
  a lookup that went through the running tunnel could return an address that routes back
  into the TUN. Only WireGuard peers would have been misconfigured by it, but the fix is in
  the shared resolver.

## [0.4.0] — 2026-09-02

Hardening from a day of field debugging (Discord voice through a UDP-filtering VPS,
a poisoned ISP resolver, and a daemon that had died silently).

### Added

- **One-way UDP warning.** A tunnel whose UDP connections keep sending but have received
  nothing for 10 seconds gets an orange ⚠ next to its traffic rate — the signature of a
  VPN server dropping UDP, which is how broken voice chat and gaming look. The counts are
  also logged and included in Export Diagnostics, which now carries a traffic summary.

### Fixed

- **A slow TUN bring-up no longer kills a healthy start.** The startup check polls for up
  to 12 seconds and retries the start once, instead of a single check after 3 seconds
  that could declare a working sing-box failed. Turn Off during a failing start answers
  immediately.
- **A routing engine that cannot start is loud now.** The menu bar / tray icon shows the
  error state, one notification per failure streak says Wayfork keeps retrying, and the
  app re-applies on its own with growing backoff (5 s … 5 min) until the engine is back —
  previously the app looked On while everything routed direct.
- **Traffic labels no longer trust a poisoned resolver.** `reverse_mapping` is emitted
  only when a default tunnel needs it for routing, so a spoofed ISP answer for a blocked
  domain can no longer tag unrelated raw-IP connections with that domain.

## [0.3.0] — 2026-08-29

### Added

- **Windows: pick an application rule from what is running.** *Rules → + → Application…*
  now lists the running applications by their real names (Google Chrome, not `chrome`),
  with a search box, an optional view of background processes and *Browse…* for an app
  that is not started.

### Fixed

- The service client could throw "Future already completed" when a reconnect wait ended
  at the same moment as *Retry* or shutdown.

## [0.2.0] — 2026-08-28

### Added

- **Windows client** (preview): the same features on Windows 10/11, x64 and ARM64 — a
  Fluent UI app in the notification area over a LocalSystem service that owns sing-box,
  the OpenVPN processes, the adapters, the routes and the DNS override. Tunnels, rules
  (domain, application, IP), the default tunnel, traffic rates, logs, import/export and
  Export Diagnostics all work as they do on macOS; `wayfork-export.json` carries a
  configuration between the two, minus the application rules, which name a path per
  platform. Shipped as `Wayfork-<version>-<arch>.msi`, unsigned until the project has an
  Authenticode certificate.

### Known limitations

- The Windows packages carry no Authenticode signature, so SmartScreen warns on the
  installer and on the first run ("More info" → "Run anyway"); the bundled sing-box is
  unsigned upstream and is trusted by its install location instead.
- The macOS build in this release is still signed with an Apple Development certificate,
  with the same quarantine step as 0.1.0 (README, "Install"); every 0.1.0 limitation below
  still stands on both platforms.

## [0.1.0] — 2026-08-26

First release: per-domain split tunneling across several VPNs at once from the menu bar.

### Added

- **System resolver override**: while On, the Mac's DNS points at Wayfork's own resolver
  and is restored when Off (also after a crash), so every application that asks the
  system resolver is routed by domain — including hosts whose public record is a private
  address. A resolver entered by hand in System Settings is replaced and put back when
  Off; a setting turns the override off. Encrypted-DNS discovery (DDR) is refused and
  port 443/853 to the resolvers is rejected so that macOS cannot sidestep it.
- **Fake IPs in rules**: pasting a `198.18.x.x` address from the logs into a rule field
  turns it into the wildcard rule of the name it was issued to (`*.example.com`); a
  rule on the address itself could never match.
- **Tunnels**: OpenVPN profiles (`.ovpn` with inline certs and keys, username/password and
  key passphrase asked once and kept in the Keychain) and VLESS URIs (TCP, WebSocket, gRPC;
  TLS and REALITY). Rename, enable/disable, reconnect, replace the config.
- **Rules**: domain → tunnel with exact, suffix and wildcard patterns; first match wins;
  grouped by tunnel, reorder by drag, warnings for shadowed and duplicate rules.
- **Application rules**: an `.app` bundle → tunnel or Direct, covering every process inside
  the bundle.
- **IP rules**: an IPv4 address or subnet → tunnel or Direct; a tunnel rule inside a private
  range pulls that subnet into the tunnel (OpenVPN office networks); warning when a rule
  covers the Mac's own LAN.
- **Default tunnel** ("route everything else") and **exceptions** (rules that target Direct,
  highest priority); `.local`, `.lan`, `.internal`, `.home.arpa` always direct; unmatched
  traffic is blocked while the default tunnel is down.
- **Quick add** from the popover: domain or IP → tunnel or Direct, applied immediately.
- **Start / stop** with one switch; rule edits hot-reload, tunnel edits reconnect only that
  tunnel; the privileged helper is registered through `SMAppService` and approved once in
  System Settings — no password prompts.
- **Status**: menu bar icon (off / connecting / on / degraded / error), a card per enabled
  tunnel with its state and rule count, notifications on tunnel failure.
- **Traffic rates**: live download / upload per tunnel and for Direct in the popover, session
  totals and open connections on hover.
- **Logs**: app, sing-box and per-tunnel OpenVPN logs in one window, filter by source and
  level, log level and retention settings; **Export Diagnostics** zips logs and a sanitized
  config with secrets stripped.
- **Settings**: launch at login, connect on launch, auto-reconnect with backoff, resolver for
  direct traffic (system / custom), JSON export / import of tunnels and rules (secrets
  optional), reinstall helper.
- Bundled, pinned binaries: sing-box 1.13.19 and a static OpenVPN 2.7.6 (OpenSSL 3.5),
  universal (Apple silicon and Intel).

### Known limitations

- Not notarized: the download is signed with an Apple Development certificate, so
  Gatekeeper blocks it until `xattr -dr com.apple.quarantine /Applications/Wayfork.app`
  (README, "Install").
- IPv4 only while On: no IPv6 address on the TUN and no AAAA answers.
- Browsers using their own DNS-over-HTTPS bypass domain rules (they are seen by IP only).
- No kill switch: a matched domain whose tunnel is down fails to connect instead of leaking,
  but there is no global block.
- Application rules see only traffic that enters the TUN; an app behind a local proxy is
  matched as the proxy. IP rules are IPv4, destination-address only.
- No rule lists / subscriptions, no WireGuard, Shadowsocks or XHTTP transports yet.

[0.4.0]: https://github.com/fosteev/Wayfork/releases/tag/v0.4.0
[0.3.0]: https://github.com/fosteev/Wayfork/releases/tag/v0.3.0
[0.2.0]: https://github.com/fosteev/Wayfork/releases/tag/v0.2.0
[0.1.0]: https://github.com/fosteev/Wayfork/releases/tag/v0.1.0
