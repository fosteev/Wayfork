# Privileged daemon

Technical side of F3 (helper installation, start/stop, reconnect) and the transport for
F4/F5 (status and logs). The daemon is a small Swift executable: XPC listener, a
`Supervisor` actor, process/route helpers. No UI, no Keychain, no networking of its own.

Everything that needs no privileges lives in the `WayforkDaemonCore` library (second
target of the `WayforkCore` package, unit-tested without root): `ManagedProcess`
(`posix_spawn` + pipes + exit source), `UnixSocketLineClient`, `RotatingLogFile`,
`AtomicFile`, the management-protocol parser and `OpenVPNSessionReducer` (the whole
tunnel state machine as a pure reducer: events in, `TunnelState` + effects out) with its
smaller twin `XraySessionReducer`,
`ReconcilePlanner`, `PlanValidator`, `BackoffPolicy`/`CrashCounter`, `RouteCommand`,
argv builders. `macos/Daemon/` only wires those to XPC, `Security` and the filesystem.

## Registration (SMAppService)

`Wayfork.app/Contents/Library/LaunchDaemons/com.wayfork.daemon.plist`:

```xml
<dict>
  <key>Label</key>                      <string>com.wayfork.daemon</string>
  <key>BundleProgram</key>              <string>Contents/MacOS/WayforkDaemon</string>
  <key>MachServices</key>               <dict><key>com.wayfork.daemon.xpc</key><true/></dict>
  <key>AssociatedBundleIdentifiers</key><array><string>com.wayfork.app</string></array>
  <key>RunAtLoad</key>                  <false/>
  <key>KeepAlive</key>                  <false/>
  <key>ProcessType</key>                <string>Interactive</string>
</dict>
```

- `SMAppService.daemon(plistName: "com.wayfork.daemon.plist")`. `register()` on first
  Turn On; status polling handles `.requiresApproval` (see UX). launchd starts the daemon
  on the first XPC connection.
- Requires the app to be signed with a real Team ID (Apple Development or Developer ID).
  Ad-hoc builds cannot use `SMAppService`; `scripts/dev-sign.sh` signs debug builds with the
  developer's certificate.
- App update: handshake compares `version`, `bundlePath` and `buildID` (the CDHash of the
  daemon executable — a rebuild of the same version is a different daemon, and launchd keeps
  the old process alive otherwise, and the daemon hashes its executable once at startup —
  hashing on request reports the *replaced* file and hides a stale process); mismatch →
  `unregister()` then `register()`. Seen
  2026-08-25: approval survives the re-registration, no second Login Items prompt.

## XPC interface

Payloads are `Codable` structs encoded as `Data` (JSON); the `@objc` protocols stay
minimal and stable.

```swift
@objc protocol WayforkDaemonXPC {
    func getInfo(_ reply: @escaping (Data) -> Void)                 // DaemonInfo
    func apply(_ plan: Data, _ reply: @escaping (Data) -> Void)     // RuntimePlan → ApplyResult
    func stop(_ reply: @escaping (Data) -> Void)                    // → ApplyResult
    func reconnect(tunnelID: String, _ reply: @escaping (Data) -> Void)
    func getStatus(_ reply: @escaping (Data) -> Void)               // RuntimeStatus
    func subscribe(_ reply: @escaping (Data) -> Void)               // registers the client's exported object for pushes
    func collectDiagnostics(_ reply: @escaping (Data) -> Void)      // DaemonDiagnostics (daemon log tails, run/ listing, routes)
    func probe(_ request: Data, _ reply: @escaping (Data) -> Void)   // ProbeRequest(host, exitTag) → ProbeResult(ms | error) (F14, on demand)
}

@objc protocol WayforkClientXPC {          // exported by the app on its connection
    func statusChanged(_ status: Data)     // RuntimeStatus, on every change (coalesced 100 ms)
    func logLines(_ batch: Data)           // [LogLine], every 250 ms or 200 lines
    func trafficChanged(_ snapshot: Data)  // TrafficSnapshot, once a second while sing-box runs (F9)
}
```

```swift
struct DaemonInfo: Codable { var version: String; var bundlePath: String; var singBoxVersion: String; var openVPNVersion: String; var xrayVersion: String? }
struct ApplyResult: Codable { var ok: Bool; var error: DaemonError? }
struct RuntimeStatus: Codable {
    var engine: EngineState            // stopped | starting | running(since) | failed(reason)
    var tunnels: [String: TunnelState] // by tunnel id (OpenVPN and XHTTP; native kinds have none)
    var planHash: String?              // hash of the last applied plan
    var proxyPortInUse: [String] = []  // F17: tunnel / group ids whose local proxy port could not be bound
}
struct LogLine: Codable { var ts: Date; var source: String; var level: LogLevel; var message: String }
struct TrafficSnapshot: Codable {
    var sampledAt: Date
    var interval: TimeInterval                 // seconds covered by the rates
    var tunnels: [String: TrafficCounters]     // by tunnel id (OpenVPN and VLESS alike)
    var direct: TrafficCounters
    var rules: [String: TrafficCounters]?     // by matched rule UUID; nil for older helpers
}
struct TrafficCounters: Codable {
    var downBytesPerSecond: Double; var upBytesPerSecond: Double
    var downTotal: UInt64; var upTotal: UInt64 // since Turn On
    var connections: Int                       // open at sample time
    var oneWayUDPFlows: Int = 0                // H3
}

// F14–F18 additions (2026-09-15), all optional on the wire so an older half decodes them as absent:
extension TrafficSnapshot {
    var latency: [String: LatencySample]       // by tunnel id, connected tunnels only (F14)
    var groups: [String: GroupState]           // by group id (F16)
    var recentHosts: [RecentHost]              // newest first, ≤ 200 (F15)
    var blockedToday: Int?                     // nil when not countable (F18)
}
struct LatencySample: Codable {
    var milliseconds: Int?                     // nil = the last probe failed
    var history: [Int?]                        // last 12 probes, oldest first (2 min at 10 s)
    var failedInARow: Int
    var unreachable: Bool                      // failedInARow ≥ 3
    var lastSuccess: Date?
}
struct GroupState: Codable { var activeMember: String? }   // tunnel id sing-box is using; nil = none usable
struct RecentHost: Codable {
    var host: String                           // sniffed / fake-ip domain, lowercased
    var processPath: String?                   // from find_process, when known
    var exit: String                           // "direct" or the tunnel id it went to (always the default route)
    var lastSeen: Date
}
```

Semantics: `apply` validates the plan, runs `sing-box check` and — when sing-box has to
(re)start — waits for its startup verification (≤ ~25 s: two 12 s windows, see
[03-routing.md](03-routing.md), "Startup verification") before returning; OpenVPN
processes are only spawned, their progress arrives via `statusChanged`. `apply`, `stop` and
`reconnect` execute one at a time in call order; an `apply` that is still waiting when a
newer one arrives is skipped (latest wins) and answers `ok`. `stop` returns after every
child has exited or been killed. Status queries never wait for an operation in flight.

`TunnelState.failed(reason:)` and `EngineState.failed(reason:)` carry the codes from the
error catalogue in [02-ux.md](02-ux.md) (`ovpn.authFailed`, `ovpn.needsCredentials`,
`ovpn.keyPassphrase`, `ovpn.needsKeyPassphrase`, `ovpn.configError`,
`ovpn.unsupportedPrompt`, `ovpn.exited` (auto-reconnect off), `ovpn.startFailed`,
`singbox.startFailed`); details go to the log stream.

## Client verification

On `listener(_:shouldAcceptNewConnection:)`:

```swift
connection.setCodeSigningRequirement(
    "anchor apple generic and identifier \"com.wayfork.app\" and certificate leaf[subject.OU] = \"<TEAMID>\"")
```

The Team ID is baked in at build time from the signing identity: `macos/Daemon/Info.plist`
carries `WayforkTeamID = $(DEVELOPMENT_TEAM)`, which Xcode expands and embeds into the
daemon binary (`__TEXT,__info_plist` section, `CREATE_INFOPLIST_SECTION_IN_BINARY`).
`scripts/dev-sign.sh` derives `DEVELOPMENT_TEAM` from the chosen identity and verifies the
embedded value after the build. Ad-hoc builds (plain `xcodebuild`, CI) leave it empty, so
such a daemon rejects every client — by design, since `SMAppService` cannot register them
anyway. Connections failing the requirement are rejected before any method runs. Only one
client at a time is expected; a second connection replaces the subscriber.

## Supervisor

Single actor owning:

```swift
actor Supervisor {
    var plan: RuntimePlan?
    var singBox: ManagedProcess?
    var openVPN: [String: OpenVPNSession]      // ManagedProcess + management socket client
    var xraySessions: [String: XraySession]    // ManagedProcess per XHTTP tunnel, no management socket
    var status: RuntimeStatus
}
```

`ManagedProcess`: `posix_spawn` (with `POSIX_SPAWN_SETSIGMASK` cleared, file actions for
stdout/stderr pipes, cwd `run/`), pid file, `DispatchSource` for exit, line-buffered readers
feeding the log stream. Restart policy per process:

- Backoff 1, 2, 4, 8, 16, 32, 60 s; counter resets after 60 s of uptime.
- sing-box: 3 exits within 60 s → `engine = failed`, children keep running (tunnels stay up
  but nothing is routed through them), user is notified.
- openvpn: permanent failures (auth, key passphrase, config error) stop retries; anything
  else retries while `autoReconnect` is on. `reconnect(tunnelID:)` resets backoff and
  restarts immediately.

- xray (XHTTP tunnels): the same backoff, driven by `XraySession` and `XraySessionReducer`.
  A session is "connected" only once xray prints `core: Xray <version> started`; every exit
  is transient and retried while `autoReconnect` is on, and `reconnect(tunnelID:)` works
  as for openvpn. The config (`t-<id>.xray.json`, 0600, UUID inside) is written before the
  spawn and removed on stop; `t-<id>.xray.pid` is written after it. xray binds with
  `SO_REUSEPORT`, so a leftover from a crashed daemon would share its port silently — the
  startup cleanup below is what removes it. `ReconcilePlanner` diffs `plan.xray` by
  `configHash`, and `apply` stops changed or removed sessions before it starts new ones.
  Design: [04-tunnels.md](04-tunnels.md), "VLESS over XHTTP (Xray)".

Reconcile runs on the actor; per-process start/stop are `async` steps so a slow openvpn
shutdown never blocks status queries.

### Engine failure recovery (H2)

`engine = failed` is terminal for the daemon: it stops trying and waits for the next
`apply`. The app keeps `desiredOn` across daemon restarts, so this used to leave the Mac
routing everything direct behind an On-looking app — on Windows a day of it went unnoticed
(2026-09-01). The app therefore treats the *transition* into `failed` as an event, not a
state to render:

- the menu bar / tray icon goes to `error` and the summary reads "Routing engine failed —
  see Logs" (both already derived from `GlobalState.error`);
- one notification per failure streak, saying the app keeps trying. Retries of the same
  failure are silent — `failed → starting → failed` must not toast every few minutes;
- an automatic re-apply on `RecoveryBackoff` (5, 15, 30, 60, 120, then 300 s for as long as
  it keeps failing) while `desiredOn` holds. The backoff resets when the engine reports
  `running`, and on every Turn On / Turn Off, so a user-triggered start is never delayed by
  the streak before it.

The `singbox.startFailed` alert stays a **user-action** response: an automatic retry that
fails again logs and re-arms the backoff instead of stacking modal alerts. `RecoveryBackoff`
is a pure type in the shared core (`WayforkCore`, `core/app/recovery_backoff.dart`) with
tests on both platforms; the wiring lives in `AppModel`.

### Binary validation

Before every spawn (and once more at the start of every `apply`, so an untrusted binary
fails the whole plan before anything is written): resolve `<bundle>` from the daemon's own
executable path (`…/Contents/MacOS/WayforkDaemon` → three levels up), then
`SecStaticCodeCreateWithPath` + `SecStaticCodeCheckValidity` against
`anchor apple generic and identifier "com.wayfork.bin.<name>" and certificate leaf[subject.OU] = "<TEAMID>"`
(same Team ID as the client requirement; the identifiers `com.wayfork.bin.sing-box` /
`com.wayfork.bin.openvpn` / `com.wayfork.bin.xray` are assigned by `scripts/embed-bins.sh` when the binaries are
copied into the bundle and signed). Failure → `DaemonError.binaryUntrusted`, nothing runs.

### Startup cleanup

1. Put the system resolver back if `run/dns-override.json` was left behind (daemon crash,
   `kill -9`; see "System resolver override").
2. Read `run/*.pid`; for each pid, compare `proc_pidpath` with our binaries; matching
   processes get SIGTERM → 3 s → SIGKILL.
3. Delete stale sockets, `t-*.ovpn`, `t-*.xray.json`, `sing-box.json`, `rules-*.json`. Keep `cache.db`.
4. Remove scoped default routes on `utun101…utun132` that still exist as interfaces
   (`route -n delete -inet default -ifscope utunN`, ignore errors).
5. `status = stopped`.

The daemon also handles `SIGTERM` (launchd unload, app update): it runs `stop` and exits,
so no child outlives it.

### Route helper

`/sbin/route` executed with an argv array (absolute path, no shell). Interface names are
validated against `^utun(1[0-9]{2})$` before use. Later can move to a `PF_ROUTE` socket to
drop the exec.

## Traffic sampling (F9)

### Per-rule rates (2026-11-08)

Settings > Rules reuses the same sample and polling cadence. F24 generates a distinct
`rules-r-<UUID>` rule-set for every user row. The pinned sing-box 1.13.19 exposes the
matched route in each connection's `rule` field, for example:
`network=tcp rule_set=rules-r-<UUID> => route(direct)`. This was verified with the bundled
binary using a loopback-only mixed inbound and streaming HTTP response; no TUN or running
Wayfork instance is needed. Upstream serialization is in
[TrackerMetadata.MarshalJSON](https://github.com/SagerNet/sing-box/blob/v1.13.19/experimental/clashapi/trafficontrol/tracker.go).

`ClashConnection.ruleID` accepts only the generated single-rule-set route shape (optionally
narrowed to TCP or UDP). Built-in, final, legacy grouped and unfamiliar route strings are
not assigned to a user rule. Do not infer identity from destination metadata or selected
exit: overlapping app/domain rules and multiple lists can share the same exit.

`TrafficAccumulator` aggregates the same connection byte deltas by rule UUID in its existing
pass. If a live connection changes its route, only the new interval's bytes count toward
the new rule. Counter rollback starts a new lifetime. Idle/closed rules retain totals and
have zero rates; engine restart retains totals; Turn Off clears them. The optional `rules`
dictionary crosses XPC without connection metadata. Older helpers omit it and the UI shows
dashes rather than fabricated zeroes. Existing three-second freshness handling also applies.

These are sampled payload rates, not billing totals: connections entirely between polls,
and bytes after the final observation before a connection closes, may be missed. Per-rule
counting adds one dictionary aggregation per attributed connection and no extra requests,
timers, packet inspection or rule matching. Per-exit counters keep their existing semantics.

### Shared sampler

Per-tunnel rates come from sing-box's Clash API (`with_clash_api` is in the pinned build),
which counts bytes per connection for every outbound — OpenVPN (`direct` bound to `utun10N`)
and VLESS alike. Interface counters would only cover OpenVPN, so one mechanism serves both.

- **Config**: the app's generated config stays as it is (goldens unchanged, `configHash`
  unaffected). Before `sing-box check` the daemon injects
  `experimental.clash_api = { "external_controller": "127.0.0.1:<port>", "secret": "<hex>" }`
  into the JSON it writes (`ClashAPIConfig` in `WayforkDaemonCore`): the port is a free
  loopback port probed by binding `127.0.0.1:0`, the secret 32 random bytes, both regenerated
  on every sing-box start and never leaving the daemon. If sing-box loses the bind race it
  fails to start and the normal `singbox.startFailed` path reports it; the next `apply`
  probes again.
- **Sampler**: a `TrafficSampler` task lives on the `Supervisor` while sing-box is running:
  every second `GET /connections` with `Authorization: Bearer <secret>` over `URLSession`
  (loopback only; no proxy), decode `{ connections: [{ id, chains, upload, download }] }`.
  `TrafficAccumulator` attributes a connection to the tunnel whose tag `t-<id>` appears in
  `chains`, everything else to `direct`, and turns per-connection cumulative counters into
  per-outbound deltas: connections seen in both samples contribute `now − previous`, new
  ones their full count, closed ones nothing (≤ 1 s of a closing connection's bytes is lost;
  acceptable for a rate display). Rates divide by the measured interval; totals accumulate
  since Turn On and survive sing-box restarts (the per-connection map is cleared, the totals
  are not), `stop` resets everything. Snapshots are pushed to subscribed clients through
  `trafficChanged`; nothing is stored.
- **Failures**: an HTTP or decode error logs one WARNING per failure streak (`traffic:
  clash api unreachable`) and the sampler keeps trying every second; no snapshot is sent, so
  the app shows `—` after its 3 s staleness cut-off. Sampling never affects `apply`, `stop`
  or status.
- **Privacy**: `/connections` lists destination hosts, so the secret is a trust boundary: it
  exists only in root-only `run/sing-box.json` (0600) and daemon memory, never in logs,
  diagnostics or XPC. The daemon forwards aggregates only — no hosts, no addresses.
- **Developer mode** prints one `traffic:` line per snapshot so the sampler can be verified
  without the app.
- Implementation notes (2026-08-25): the endpoint is generated per config *write*
  (`SingBoxEngine.check` → `ClashAPIEndpoint.generate` + `ClashAPIConfig.inject`, port probed
  by binding `127.0.0.1:0`), so a crash restart reuses the file on disk with its port and
  secret; an `apply` that restarts sing-box regenerates both. The injected file is
  re-serialized by `JSONSerialization` (sorted keys); the app's `configHash` stays that of
  the original text. `TrafficSampler` (daemon) polls with an ephemeral `URLSession`
  (`connectionProxyDictionary = [:]`, 0.9 s timeout) and drops a sample that completes after
  `pause`; `SingBoxEngine` starts it after startup verification and pauses it on stop/exit,
  `Supervisor.performStop` resets it. `TrafficAccumulator` (`WayforkDaemonCore`) attributes a
  connection by the first `t-<id>` tag in `chains` (`Tunnel.tunnelID(fromOutboundTag:)`);
  `dns-out`, `block` and chain-less entries count as Direct. A counter that shrank under a
  reused id, or an id that moved to another outbound, is treated as a new connection. The
  snapshot lists only tunnels seen since Turn On; the app reads a missing entry as zero.
- **Dead-UDP detector (H3, 2026-09-01)**: a UDP flow that keeps sending but has received
  nothing for ~10 s is the signature of server-side UDP filtering — the exact way broken
  voice/gaming looks (Discord "Connecting to RTC" through a VPS whose host firewall drops
  UDP to high ports). `TrafficAccumulator` remembers when it first saw each connection id
  (reset when the id is reused or moves to another outbound) and counts, per exit, the
  connections with `metadata.network == "udp"`, cumulative `upload > 0`, cumulative
  `download == 0` and an age of at least 10 s (`TrafficAccumulator.oneWayUDPGrace`; age
  runs from the first sample that saw the flow, so at most one sampling interval late —
  irrelevant against 10 s). The count rides in the snapshot as
  `TrafficCounters.oneWayUDPFlows`. **What crosses the trust boundary**: the per-tunnel
  *count* only — the aggregates-only rule above stands, no hosts and no addresses reach
  the client, so the Clash API stays the daemon's secret. The flows' addresses are already
  in sing-box's own log at `info`. The sampler logs one message (macOS WARNING, Windows DEBUG)
  per tunnel per streak (`traffic: N one-way udp flow(s) via t-<id> …`) when a tunnel's
  count leaves zero, cleared when it returns to zero — counts only, addresses stay with
  sing-box. The app shows the count as a warning hint on the tunnel card (02-ux.md) and
  writes a `## traffic` section (per-exit totals, open connections, one-way UDP counts)
  into the diagnostics `system.txt`. Extending `TrafficCounters` needs no protocol or
  handshake change: the field is additive, the macOS payload decodes it as optional-zero,
  the Windows one reads a missing key as zero, and version-mismatched halves are already
  torn down by the build check in the handshake.

## Tunnel latency (F14)

`LatencyProber`, a task next to `TrafficSampler` on the `Supervisor`, runs while sing-box
runs and the Clash API is up:

- Every 10 s, for every tunnel that is connected (OpenVPN: management state `CONNECTED`;
  proxy kinds and WireGuard: whenever the engine runs), one
  `GET /proxies/t-<id>/delay?url=<probe URL>&timeout=5000` in sequence, so N tunnels cost
  N small requests per round and never run in parallel with each other. sing-box performs
  the HTTP request through the outbound and answers `{"delay": ms}`; an HTTP error or a
  timeout is a failed probe. Shared constants: primary
  `https://cp.cloudflare.com/generate_204`, fallback
  `https://www.gstatic.com/generate_204`, fallback sticky TTL `300` s (5 min), fastest
  hysteresis tolerance `50` ms, interval `10` s, timeout `5` s, history length `12`,
  failure threshold `3` (03-routing.md § Tunnel latency probe).
- **Endpoint selection and sticky fallback**:
  - On macOS, resolve `plan.probeOverrides` by lowercase tunnel UUID first. An absent
    entry inherits `plan.probeURL`. Disabled tunnels produce no periodic samples and
    cannot win automatic selection. When fastest-group members have different custom
    URLs or mix custom and built-in checks, use reachability without extra alignment
    requests. Only built-in checks participate in fallback alignment.
  - In **custom mode** (effective HTTPS URL), attempt order is `[customURL]` only —
    no hidden fallback and no sticky state.
  - In **default mode** (no effective URL), each tunnel keeps `preferFallbackUntil:
    Date?`. If `preferFallbackUntil > now`, attempt order is `[.fallback, .primary]`,
    otherwise `[.primary, .fallback]`. The prober tries the first URL and, on failure,
    immediately tries the second in the same round.
  - If `.fallback` succeeds after `.primary` fails, `preferFallbackUntil` is set to
    `now + 300s` with a one-time `info` log (`probe: t-<id> primary failed, using
    fallback`).
  - If `.primary` succeeds while sticky was active or just expired, `preferFallbackUntil`
    is cleared with an `info` log (`probe: t-<id> primary reachable again`).
  - If both fail, a failure (`nil`) is recorded and `preferFallbackUntil` is cleared so
    recovery tries `.primary` first.
  - Sticky state is cleared on `Reset`, `Retain` drop, `ResetStreak` / `Retry`, and changes
    to the tunnel's effective check.
- **Live updates** reach the prober even when sing-box stays running. On macOS
  retain histories and failure streaks for unchanged checks and immediately sample
  missing targets. The `LatencySample` wire format is unchanged.
- Per tunnel the prober keeps the last 12 results, the current failure streak and the
  time of the last success. **Unreachable** = 3 failures in a row (30 s); it clears on the
  first success. The tunnel is not restarted and nothing is logged above `info` except one
  WARNING per streak (`probe: t-<id> unreachable after 3 failures`) and one INFO when it
  recovers.
- The results ride in the traffic snapshot (`latency`, once a second like the rates; the
  prober only updates its map, the sampler copies it), so the app has one subscription
  and one staleness rule. Reconnect / Retry from the card resets both the failure streak
  and the sticky fallback state so the tunnel is re-evaluated at once rather than after
  three more rounds.
- A round is skipped while an `apply` or `stop` is in flight. A sing-box restart keeps
  existing tunnel histories (dropping tunnels that left the plan), immediately probes only
  tunnels without a sample yet, re-applies group selectors, and resumes the regular
  interval; only Turn Off (`reset`) clears every history.
- **On-demand Probe** (07-rule-testing.md, implemented on macOS XPC and Windows named-pipe
  IPC): `probe(ProbeRequest(host, exitTag)) → ProbeResult` runs one
  `GET /proxies/<tag>/delay?url=https://<host>/&timeout=10000` on a dedicated loopback
  client (`onDemandTimeout = 10 s`), returning `milliseconds` (plus `activeMember` from
  `GET /proxies/g-<id>` for groups) or `ProbeErrorKind` (`invalidHost`, `invalidExit`,
  `notRunning`, `busy`, `timeout`, `failed`) in the reply, with nothing stored. The tag is
  the resolved exit (`t-<id>`, `g-<id>`, or `direct` — sing-box lists `direct` under
  `/proxies` too). The daemon refuses hosts that are not concrete hostnames, rejects
  inactive/unknown exit tags, rate-limits the call to one in flight, and logs only at
  `debug` without the host.
- **Privacy**: in default mode the probe contacts only Cloudflare (with Google as
  fallback when Cloudflare fails); when a custom probe URL is configured, only that URL
  is probed with no hidden fallback. The on-demand probe sends the host the user typed
  into the tester and nothing else.

## Recent hosts (F15)

The sampler already decodes `metadata.host`, `destinationIP`, `processPath` and `chains`
for the connection cut. `RecentHosts` (a ring keyed by host, in `WayforkDaemonCore`)
keeps, from every `/connections` sample, the connections that took the **default route**
— `chains` naming neither a `t-<id>` nor a `g-<id>` other than the default exit's, and no
`proxy-*` inbound — and whose host is a domain (fake-ip or sniffed; a bare IP is not
listed). A host already matched by a rule never takes the default route, so "not covered
by a rule" needs no separate check; local names and private ranges are excluded by the
same token (they are `rules-direct` matches). Per host the newest `lastSeen` and the last
`processPath` win; the ring holds 200 entries, oldest evicted; it is cleared on `stop` and
on a sing-box restart. The app filters "last 5 min" and the session's hidden hosts on its
side, so the daemon has no per-client state.

**Trust boundary change** ([00-architecture.md](00-architecture.md) § 7, amended
2026-09-15): the snapshot now carries destination *hosts* of default-route flows to the
app, with the process path. Both processes belong to the same user and the app already
holds every rule the user wrote; the list never touches disk, the log at `info`, or
diagnostics, and it exists only while the state is *on*. The Clash API secret and the
per-connection byte data still stay inside the daemon; what crosses is a bounded, current
list of names, not a connection view.

## Group selection (F16)

- After every probe round, for every routed group sorted by `id` (policy resolved via
  `plan.effectiveGroupPolicies`, falling back to `singBox.groupOutbounds` where
  `urltest` → `fastest` and `selector` → `firstLive` for older plans):
  - **First live**: picks the first member (in the group's order) whose latest probe
    succeeded, regardless of whether primary or fallback answered.
  - **Fastest**: considers members with a successful latency in the current round (or
    latest sample for members skipped in an `onlyMissing` startup round). In default mode,
    if live members succeeded on **mixed** endpoints (some `.primary`, some `.fallback`),
    re-probe primary members against `.fallback` at most once per round, stopping at
    the first failure in the group. These extra probes preserve each member's
    `LatencyTracker` history and streak. Rank by latency only when all live members have
    a measurement from the same endpoint. If an alignment
    probe fails or a sample's endpoint is unknown, keep the current live member for this
    round. If it is unavailable, pick the first live member in group order. With comparable
    measurements, pick the lowest latency (ties broken by member order), keeping `current`
    if it is live and `latencies[current] - latencies[best] <= 50` ms.
  - Before choosing, the prober reads `now` from `GET /proxies/g-<id>`; it calls
    `PUT /proxies/g-<id>` with `{"name": "t-<wanted>"}` only when `wantedTag != current`,
    logging `group: g-<id> now via t-<wanted> (was <current>)`. With no member passing,
    the selector is left where it is — the connections fail and the card says so.
- For every group (both policies) the sampler reads `now` from `GET /proxies/g-<id>` once a
  second and forwards it as `GroupState.activeMember`; the app draws `✓ in use` and takes
  the group's latency from that member's sample.
- The accumulator attributes a connection whose `chains` contain `g-<id>` to the group,
  not to the member (03-routing.md § Tunnel groups). `FailedConnections` log parsing
  accepts both `outbound/selector[g-...]` and legacy `outbound/urltest[g-...]`.

## Local proxy ports (F17)

The daemon validates the plan's inbounds like everything else: `listen` must be
`127.0.0.1`, ports 1024…65535, unique, at most one per tunnel or group, tags of the form
`proxy-t-<id>` / `proxy-g-<id>`. A bind failure at start (sing-box exits before its
"started" line with `address already in use` naming the port) is mapped to
`proxy.portInUse` for that tunnel or group (`RuntimeStatus.proxyPortInUse: [String]`, a new
optional list of ids), the inbound
and its rule are stripped from the config and sing-box is started again — once; a second
failure is the ordinary `singbox.startFailed`.

## Block list (F18)

- The rule-set file is `Contents/Resources/rulesets/block-ads.srs` inside the bundle; the
  daemon derives the path from its own executable (trust rule 3) and refuses a plan that
  references any other path. A missing file → `blocklist.missing` in `ApplyResult`, the
  engine starts without the block rules.
- **Counter**. `BlockCounter` counts one flow per `block-ads` route rejection and one
  lookup per `block-ads` DNS `predefined(NXDOMAIN)` match. The total lives in memory,
  rolls over at local midnight and survives sing-box restarts. Turning off Wayfork,
  disabling the list or selecting *Problems* clears it.
- At *Normal*, `TrafficSampler` opens `GET /logs?level=debug` on a separate authenticated
  loopback connection to the same Clash controller. sing-box 1.14.9 sends debug events
  there even at console level `info`. The sampler discards each event after checking it.
  Only the count reaches the snapshot. No stream contents go to the log relay, failed
  hosts, diagnostics or disk. The subscription stops with sampling and retries after
  one second on disconnect. Events during a gap cannot be replayed.
- At *Everything*, the engine's existing log relay supplies the matches and the sampler
  skips the subscription. The snapshot omits `blockedToday` while waiting for the
  stream, at *Problems* and while the list is off.

## Failed connections (F19)

`FailedConnections` (`WayforkDaemonCore`) is fed every sing-box log line the engine relays
and keeps, per `(host, processPath)`, how many connections could not be established, why,
through which exit and when last. sing-box prints one connection's story under one id
(`[3921 5004ms]`, ANSI-coloured — `\e[38;5;147m3216874115\e[0m`; the relay is the one
place that strips the escapes, see 06-logging.md), so the tracker joins by id with a small
map (last 2 000 ids). This table is the shape sing-box 1.13.19 actually prints (the F19
live check of 2026-09-19, recorded in `fixtures/logs/sing-box-1.13.19.log`):

| Line (message after the level) | Kept |
|---|---|
| `[id …] inbound/tun[tun-in]: inbound connection to host:443` (`inbound packet connection to` for UDP) | host (a fake-ip here is replaced once the outbound line below is seen) |
| `[id …] router: found process path: /Applications/Game.app/…, user: name` | process (the `, user: …` suffix is cut) |
| `[id …] outbound/<type>[<tag>]: outbound connection to host:443` (`outbound packet connection to` for UDP) | exit (`t-`/`g-` tag or `direct`, from the tag) and host (replaces the fake-ip — sing-box resolves it back before dialling); the line repeats while sing-box dials, counted once |
| `[id …] connection: open connection to host:443 using outbound/<type>[<tag>]: dial tcp …: <error>` — an **info**-level line | the failure; host and exit come from this line itself, so it is recorded even when its prelude was not seen (log detail *Problems*) |
| `[id …] router: match[N] rule_set=block-ads => reject` / `dns: match[N] rule_set=block-ads => predefined(NXDOMAIN)` | Debug matches verified separately on 1.14.9. Only the F18 counter reads the private stream at *Normal*. |

There is no `router: match[N] rule => outbound` / `no match, using outbound` line and no
`sniffed protocol …, domain:` line at `info`; DNS lookups (`dns: exchanged A name. ttl IN A
ip` / `dns: cached A …`) carry their own ids and are never connections. A group's outbound
line naming the group itself vs. the member it picked is unverified (kept as the group's
own tag until a live log with a group is recorded).

Reason classes from the error text: `i/o timeout` → *no answer*; `connection refused` →
*refused*; `connection reset` → *reset*; `no such host` / `NXDOMAIN` / `lookup … failed`
→ *no such name*; `network is unreachable` / `no route to host` behind a tunnel outbound
→ *‹tunnel› is down*; anything else → *failed* with the raw text in the row's tooltip.
Rows ride in `TrafficSnapshot.failedHosts: [FailedHost]` (`host`, `processPath?`, `exit`,
`reason`, `count`, `lastSeen`; newest first, at most 200 — the oldest row is evicted),
optional on the wire like `recentHosts`. Kept across a sing-box restart, cleared on
`stop`. The app hides dismissed rows for the session and draws the popover line from the
rows of the last 5 minutes. Only `ERROR` lines and the `reject` match count: a connection
the app closed itself is not a failure, and an HTTP status is invisible inside TLS.

**Counters by exit (F20)**: `FailedConnections` also keeps, per exit, an **opened** and a
**failed** count next to the failure rows above. Opened increments once per connection id
at the first `outbound/<type>[<tag>]: outbound connection to …` dial line — the same line
the join already reads for the exit — repeats for the same id while sing-box dials do not
count again. Failed increments at the `connection: open connection to … using
outbound/<type>[<tag>]: …` line, attributed to the exit named on that same line (`direct`
for the `direct` outbound). `=> reject` / `=> predefined` on the block list increments a
separate **blocked** count and is excluded from opened, failed and any total. At log
detail *Problems* the outbound dial lines are absent, so `opened` stays `nil` on the wire
and only `failed` is meaningful — the same "needs log detail Normal" case as the *Via*
column. The counters ride in
`TrafficSnapshot.exits: [String: ExitStats]`, keyed by exit id (`direct`, a tunnel id, a
group id) — `ExitStats { opened: Int?, failed: Int, blocked: Int, lastFailure:
FailureReason?, lastFailedAt: Date? }`, optional on the wire like `failedHosts`; `blocked`
is only ever present under the `direct` key. Cleared by `FailedConnections.clear()` (Turn
Off), kept across a sing-box restart.

## Connection cut on rule change

sing-box reloads a rewritten rule-set within ~350 ms but leaves established connections on
the outbound they were matched to. A browser's keep-alive connection therefore ignores a
new rule until it happens to close (2026-08-26, "rules need an app restart"). After a
`rewriteRuleSets` the daemon closes the affected connections:

- `RuleSetSelectors` (`WayforkDaemonCore`) flattens a rule-set file in sing-box's source
  format into its matchers (`domain`, `domain_suffix`, `domain_regex`,
  `process_path_regex`, `ip_cidr`); the symmetric difference of the old and new file, over
  all rewritten files, is the *change*. A connection is affected when its Clash API
  `metadata.host` (fake-ip or sniffed domain) matches a changed domain matcher, its
  `processPath` a changed app matcher, or its `destinationIP` a changed CIDR. Matching is a
  deliberate superset of sing-box's (a rule moved between tunnels is both removed and added).
- 1 s after the rewrite (`SingBoxEngine.ruleSetReloadGrace`, so the reload has landed and
  reconnects hit the new rules) the engine fetches `GET /connections` and issues
  `DELETE /connections/<id>` for each affected one; if a file is not in the expected shape
  the change is unknown and `DELETE /connections` closes everything. One INFO line reports
  the count. Failures are logged and otherwise ignored — the rules are already in effect
  for new connections.
- `ClashConnection` now decodes `metadata.host` / `destinationIP` / `processPath` for this;
  they are used inside the daemon only and never forwarded (the privacy note under
  "Traffic sampling" stands).

## System resolver override (F12)

While sing-box is `running` the daemon makes Wayfork the system resolver
(docs/design/03-routing.md, "Notes on specific choices"). `ResolverOverride` (actor) writes
the primary service's **manual** DNS entry — `Setup:/Network/Service/<PrimaryService>/DNS`
in `preferences.plist`, the same thing `networksetup -setdnsservers` writes — through
`SCPreferences` (path `/NetworkServices/<id>/DNS`, commit + apply, root):

```
{ ServerAddresses: ["172.19.0.2"], SearchDomains: <manual ones> + <DHCP domain, e.g. lan> }
```

`<PrimaryService>` is `PrimaryService` of `State:/Network/Global/IPv4`. configd folds it
into `State:/Network/Global/DNS`, and mDNSResponder sends every query to `172.19.0.2`,
which is routed into the TUN like any other address of the carved-out /30, where
`hijack-dns` answers.

Two things that do **not** work, both found the hard way on 2026-08-26:

- *The TUN's own address* (`172.19.0.1`): mDNSResponder treats an address that belongs to
  a local interface as loopback and its queries never reach the TUN — only applications
  with built-in resolvers (Chromium, Electron) got answers while everything behind
  `getaddrinfo` (OpenVPN's `remote`, the app's `HostResolver`, curl) failed.
- *Writing `State:/Network/Service/<id>/DNS`* (the Tunnelblick way): IPMonitor publishes a
  resolver taken from `State:` with the service interface's `if_index` (`scutil --dns`:
  `if_index : 14 (en0)`), and mDNSResponder then sends every query out of that interface —
  to the LAN router, never into the TUN. A resolver taken from `Setup:` has no `if_index`
  and goes by the routing table. Verified side by side with `scutil` / `networksetup` and
  `dscacheutil -q host -a name probe.wayfork.internal`.

- **Record.** Before the first write the previous manual entry (or its absence) is saved
  to `run/dns-override.json` (`{service, original, originalRaw}`; the raw property list
  is what gets restored, so keys Wayfork does not model survive). Restore = write it back
  (an empty dictionary when there was none — what `networksetup … empty` leaves) and
  delete the record. `Setup:` is persistent, so a leftover override survives a reboot;
  the daemon restores it at bootstrap (launchd starts it at boot). If Wayfork is removed
  while On, System Settings keeps `172.19.0.2` — README says how to clear it.
- **Lifecycle.** Active iff the plan says so (`RuntimePlan.overrideSystemDNS`) *and* the
  engine is `running`; every other engine state (`starting` during a crash backoff,
  `failed`, `stopped`) restores at once, so there is no window with a resolver that leads
  nowhere. `stop` restores before `run/` is wiped (the record is not transient); SIGTERM
  goes through `stop`; bootstrap restores a leftover record before anything else.
- **Probe.** Right after an activation the actor resolves `probe.wayfork.internal`
  through `getaddrinfo` (→ mDNSResponder → the TUN); sing-box answers that name itself
  with a `predefined` DNS rule (`172.19.0.2`, TTL 0, so the answer is never cached and
  no upstream is involved). The lookup is repeated every 300 ms until it answers: right
  after the `Setup:` write mDNSResponder still asks the *old* resolver for a moment, and a
  LAN router returns NODATA for the name in milliseconds (a single lookup backed the
  override out on every activation, 2026-08-26). No answer within 5 s → the override is
  backed out, the status reads `failed("… got no answer through 172.19.0.2 …")`, and it
  stays off until sing-box restarts. A mistake in the resolver path costs five seconds,
  not the user's network. The lookups run on a dispatch thread, never on the cooperative
  pool (a blocked pool thread stalled the whole daemon for 30 s).
- **Rewrites.** The actor watches `State:/Network/Global/DNS`, `Global/IPv4` and the
  services' `Setup:` DNS (`SystemDNS.Watcher`) and re-plans while active: a foreign
  value on the same service (the user edited DNS in System Settings) becomes the new
  original and is overridden again; a new primary service gets the old one restored and
  the override moved; no primary service (network down) restores and reports `failed`.
  The daemon's own write triggers a notification too — the planner finds everything
  consistent and does nothing.
- **Status.** `RuntimeStatus.resolverOverride`: `off`, `active(service)`,
  `failed(reason)` (`shadowed` remains in the enum but is no longer produced).

The decisions — `write` / `restore` / nothing, and the resulting state — are a pure
function in `WayforkDaemonCore` (`ResolverOverridePlanner.plan`) over a
`ResolverSnapshot` (primary service, its manual entry, the network's search domains) and
the saved record; unit-tested. The actor only performs the I/O.

## Developer mode (no app, no launchd)

`WayforkDaemon --dev-apply <plan.json>` runs the same `Supervisor` from a terminal as root:
bootstrap, apply the plan, re-apply whenever the file changes (poll 1 s), print status and
log pushes to stderr, `Ctrl-C` → `stop`. `wayforkctl plan` (executable target in the
`WayforkCore` package) builds such a plan from `.ovpn` files / `vless://` URIs and
`--rule pattern=tunnel` arguments. The plan file contains secrets: keep it root-only and
delete it afterwards. This is how M2 is verified before the app exists.

## Files written by the daemon

| File | Mode | Note |
|------|------|------|
| `run/sing-box.json` | 0600 | contains VLESS UUIDs and REALITY keys → root-only; written as `sing-box.json.check`, promoted by `rename` after `sing-box check` passes |
| `run/rules-t-<id>.json` | 0600 | rewritten in place via temp file + `rename` so sing-box's watcher sees one change |
| `run/rules-direct.json`, `run/rules-t-<id>-ip.json`, `run/rules-direct-ip.json` | 0600 | Direct exceptions (F8) and IP rule-sets (F11); same rewrite |
| `run/t-<id>.ovpn` | 0600 | contains private keys |
| `run/t-<id>.sock` | 0600 | management socket |
| `run/*.pid` | 0600 | |
| `run/cache.db` | 0600 | sing-box cache |
| `run/dns-override.json` | 0600 | the primary service's manual DNS entry before the override (F12); survives `stop`'s wipe until restored |
| `/Library/Logs/Wayfork/daemon.log` | 0600 | daemon's own log (also `os_log`, subsystem `com.wayfork.daemon`) |
| `/Library/Logs/Wayfork/<source>.log` | 0600 | raw child output (`sing-box.log`, `openvpn-<id>.log`, `xray-<id>.log`), 5 × 1 MB rotation, one `<ISO-8601> <LEVEL> <message>` per line |

Everything under `run/` except `cache.db` (and `dns-override.json`, which its own restore deletes) is deleted on `stop`.

## Logging plumbing

Child stdout/stderr → line reader → `LogLine` (source `sing-box` / `openvpn:<id>` / `xray:<id>`, level
parsed from the line: sing-box prefixes `INFO`/`WARN`/`ERROR`/`DEBUG`, openvpn management
`>LOG` flags `I`/`W`/`F`/`N`/`D`, xray `[Debug]`/`[Info]`/`[Warning]`/`[Error]` after a
timestamp, with unprefixed lines such as `Failed to start: …` or a Go panic read as errors) → ring buffer of the last 2 000 lines per source (for
reattach) → batched push to the subscribed client. Daemon's own events use source `daemon`.
openvpn prints every line on stdout *and* to management clients with `log on`; stdout is
forwarded only until the management socket is up (that is where `Options error` from a bad
config shows up — openvpn exits before the socket exists). `subscribe` replays the current
status and every ring buffer to the new client.

Redaction at the source: the management client never logs what it writes to the socket;
sing-box's `log.level` is capped at `info` in the generated config unless the user picks
`debug`, in which case the UI warns that debug logs may include hostnames.

### WireGuard delay checks on macOS

Clash delay dials its selected outbound without passing through route rules.
The daemon creates one authenticated, loopback-only SOCKS listener at engine startup
when WireGuard exits are present. Each exit has a distinct random password and
a check-only outbound. Requests re-enter the router with the original hostname,
resolve through that exit's DNS server and leave through the matching WireGuard
endpoint. Unmatched requests are rejected. This keeps peer bootstrap DNS separate
and preserves HTTPS hostname verification. Both scheduled and manual single-tunnel
checks use this path. Group checks and non-WireGuard targets retain their tags.
