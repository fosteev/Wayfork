# Data model and storage

Covers F1 (tunnels), F2 (rules), F6 (settings), F7 (import/export) at the data level.

## Entities

```swift
struct Store: Codable {
    var schemaVersion = 1
    var tunnels: [Tunnel]
    var rules: [Rule]                 // ordered within a tunnel; see "Rule order" below
    var settings: Settings
    var defaultTunnelID: UUID?        // F8: "everything else" exit; nil → direct. May name a group (F16)
    var groups: [TunnelGroup] = []    // F16
}

struct Tunnel: Codable, Identifiable {
    var id: UUID
    var name: String                  // unique, 1…40 chars
    var isEnabled: Bool
    var slot: Int                     // 0…31, unique, stable; OpenVPN interface = utun(101 + slot)
    var kind: TunnelKind
    var createdAt: Date
    var localProxy: LocalProxy?       // F17; nil → off
}

struct TunnelGroup: Codable, Identifiable {   // F16
    var id: UUID                      // shares the UUID space with tunnels: a RuleTarget or defaultTunnelID names either
    var name: String                  // unique among tunnels and groups, 1…40 chars
    var isEnabled: Bool
    var members: [UUID]               // ordered, ≥ 2, tunnels only (never a group), no duplicates
    var policy: GroupPolicy
    var createdAt: Date
    var localProxy: LocalProxy?       // F17
}

enum GroupPolicy: String, Codable { case fastest, firstLive }

struct LocalProxy: Codable {          // F17
    var isEnabled: Bool
    var port: Int                     // 1024…65535, unique across tunnels and groups; chosen by the app from 1081 up
}

enum TunnelKind: Codable {            // encoded as a one-key object: {"vless": {…}}
    case openVPN(OpenVPNMeta)
    case vless(VLESSMeta)
    case wireGuard(WireGuardMeta)     // F13
    case shadowsocks(ShadowsocksMeta)
    case trojan(TrojanMeta)
    case vmess(VMessMeta)
}

struct OpenVPNMeta: Codable {         // config body itself is in Keychain
    var remotes: [Remote]             // for display: host, port, proto
    var needsCredentials: Bool        // config has `auth-user-pass`
    var needsKeyPassphrase: Bool      // inline key is encrypted
    var dns: TunnelDNS                // resolver used for this tunnel's domains
    var discoveredDNS: [String]       // last `dhcp-option DNS` pushed by the server
    var configHash: String            // SHA-256 of the sanitized body
}

enum TunnelDNS: Codable {
    case auto                         // discoveredDNS if known, else fallback 1.1.1.1 via the tunnel
    case custom([String])             // IPs
}

struct WireGuardMeta: Codable {       // private key and preshared key are in Keychain
    var addresses: [String]           // IPv4 prefixes from `Address`, bare IPs normalized to /32
    var peers: [WireGuardPeer]        // at least one; the first is the tunnel's "server"
    var mtu: Int?                     // from `MTU`; nil → sing-box default (1408)
    var dns: TunnelDNS                // same editor as OpenVPN
    var discoveredDNS: [String]       // the conf's `DNS =`, IPv4 only
}

struct WireGuardPeer: Codable {
    var host: String                  // `Endpoint` host: name or literal IP
    var port: Int
    var publicKey: String             // not a secret: it is the server's, and it is in every conf
    var hasPresharedKey: Bool         // the key itself is in Keychain
    var allowedIPs: [String]          // IPv4 prefixes; a value other than 0.0.0.0/0 raises a badge
    var keepalive: Int?
}

struct ShadowsocksMeta: Codable {     // password is in Keychain
    var server: String
    var port: Int
    var method: String                // AEAD or 2022-blake3-*; see 04-tunnels.md
}

struct TrojanMeta: Codable {          // password is in Keychain
    var server: String
    var port: Int
    var security: TLSSecurity         // tls | reality (never none)
    var sni: String?
    var fingerprint: String?
    var alpn: [String]
    var realityPublicKey: String?
    var realityShortID: String?
    var transport: ProxyTransport
    var allowInsecure: Bool
}

struct VMessMeta: Codable {           // uuid is in Keychain
    var server: String
    var port: Int
    var security: String              // VMess cipher: auto | none | zero | aes-128-gcm | chacha20-poly1305
    var tlsSecurity: TLSSecurity      // none | tls | reality
    var sni: String?
    var fingerprint: String?
    var alpn: [String]
    var realityPublicKey: String?
    var realityShortID: String?
    var transport: ProxyTransport
    var allowInsecure: Bool
}

struct VLESSMeta: Codable {           // UUID is in Keychain
    var server: String
    var port: Int
    var flow: String?                 // "xtls-rprx-vision" or nil
    var security: VLESSSecurity       // none | tls | reality
    var sni: String?
    var fingerprint: String?          // uTLS: chrome, firefox, safari, …
    var alpn: [String]
    var realityPublicKey: String?
    var realityShortID: String?
    var transport: VLESSTransport     // tcp | ws(path, host) | grpc(serviceName)
    var allowInsecure: Bool
}

struct Rule: Codable, Identifiable {
    var id: UUID
    var pattern: String               // normalized: lowercase, punycode, no trailing dot
    var match: RuleMatch              // suffix | exact | wildcard | app (F10) | ip (F11)
    var target: RuleTarget            // F8: .tunnel(id) | .direct (an exception)
    var isEnabled: Bool
    var note: String?
    var network: RuleNetwork?         // F23: tcp | udp; nil = both. Only app and ip rules
    var tunnelID: UUID? { target.tunnelID }
}

enum RuleTarget: Codable {
    case tunnel(UUID)
    case group(UUID)                  // F16
    case direct
}

struct Settings: Codable {
    var launchAtLogin = false
    var connectOnLaunch = false
    var autoReconnect = true
    var notifyOnTunnelFailure = true
    var directDNS: DirectDNS = .system   // resolver for non-matched traffic
    var overrideSystemDNS = true         // Wayfork is the system resolver while On (F12)
    var logLevel: LogLevel = .info
    var logRetentionDays = 7
    var blockList = BlockListSettings()  // F18
    var probeURL: String? = nil          // nil = default Cloudflare + Google fallback
}

struct BlockListSettings: Codable {   // F18
    var isEnabled = false
    var exceptions: [String] = []     // normalized hostnames, suffix semantics ("never block")
}

enum DirectDNS: Codable { case system; case custom([String]) }
```

`probeURL` is omitted from JSON when `nil` (same pattern as `blockList`, keeping existing
`store.json` files and fixtures byte-identical) and preserved by `ExportDocument`. When set,
outer whitespace is trimmed and the value must be an `https://` URL (scheme normalized
lowercase): 1…256 UTF-8 bytes, no whitespace or ASCII control characters, non-empty host
(domain, IPv4, or bracketed IPv6; private/LAN IPs allowed), optional port `1…65535`, no
userinfo (`user@`), and no `#fragment`; path and query are allowed.

VLESS tunnels have no DNS setting: sing-box hands the domain to the VLESS server, which
resolves it remotely. Only OpenVPN tunnels need a resolver reachable through the tunnel.

### Rule matching semantics

| `match`    | Pattern example      | Matches | Does not match |
|------------|----------------------|---------|----------------|
| `suffix`   | `example.com`        | `example.com`, `a.example.com`, `a.b.example.com` | `notexample.com` |
| `exact`    | `api.example.com`    | `api.example.com` | `v2.api.example.com` |
| `wildcard` | `*.cdn.example.com`  | `a.cdn.example.com`, `a.b.cdn.example.com` | `cdn.example.com` |
| `app`      | `/Applications/Telegram.app` | every process inside that bundle, any destination (F10) | other apps |

`*` stands for one or more characters including dots and must be the only special
character. `suffix` is the default; typing `*` switches the row to `wildcard`.

### Rule order

Rules are edited grouped by target. Effective order = the **Direct** group first
(exceptions always win), then tunnels in store order, and within a group the rules in list
order. A pattern that also appears in an earlier group is **shadowed** (never matches) and
flagged in the UI; the generator drops it. F23 adds one step: among tunnels and groups,
rules narrowed to one network come before the ones that cover both (see below).

### Default tunnel and exceptions (F8)

`Store.defaultTunnelID` names the tunnel that takes everything no rule matched; nil (the
default) keeps unmatched traffic direct. It must reference an existing tunnel; if that
tunnel is disabled or lacks its secret, the plan behaves as if no default were set and the
UI warns. Exceptions are ordinary rules with `target: .direct`; they are meaningful with a
default tunnel (carve-outs) and without one (override a broader tunnel rule). Duplicates
are rejected per group like everywhere else.

JSON stays schema 1: a tunnel rule keeps `"tunnelID": "<uuid>"`, a direct rule has
`"target": "direct"` and no `tunnelID`; a rule with neither (or an unknown `target`) is
invalid. `defaultTunnelID` is optional. In code `Rule.target: RuleTarget` is the stored
field and `tunnelID` a computed accessor; `Store.exceptions` / `rules(for: RuleTarget)`
address the groups, `Store.effectiveDefaultTunnel` applies the enabled check. Export files carry both fields the same way; on import a `defaultTunnelID`
pointing at a skipped tunnel is dropped with a warning, and on Merge the file's value
replaces the current one only when it is non-nil.

Validation: pattern is a hostname (labels of `[a-z0-9-]`, IDNA converted to punycode) with
`*` allowed only for wildcard; no scheme, path or port (the UI strips `https://…/` when
pasting a URL). Duplicates (same pattern + match under the same tunnel) are rejected; the
same pattern + match under a *different* tunnel is legal and simply shadowed when that
tunnel comes later (`RuleValidator`). A rule pointing at a
disabled or missing tunnel is shown greyed and does not match anything (traffic goes
direct; kill switch is L7).

### Application rules (F10)

`RuleMatch.app` marks a rule whose `pattern` is the absolute path of an application bundle
(`/Applications/Telegram.app`) instead of a hostname. It matches every process whose
executable lives inside the bundle — the main binary and all helpers
(`…/Contents/Frameworks/… Helper.app/…`), which is where most apps do their networking.

Normalization: trimmed, a `file://` URL turned into a path, trailing `/` removed, must be
absolute and end in `.app`; no lowercasing (paths are case-preserving), no punycode. The
bundle *path* is stored, not the bundle identifier: it is what sing-box matches, it needs
no lookup inside the daemon, and a moved app shows up in the UI as "not found" instead of
silently changing meaning. Existence is not checked in Core (tests, portability); the UI
shows a chip when the path does not exist, and the rule matches again once the app is back.

Ordering, duplicates and shadowing are the same as for domains: group order decides, an
identical `pattern` + `match` in one group is a duplicate, in a later group it is shadowed.
Domain and application rules of one group are peers — either one matches. When an app rule
and a domain rule of *different* groups disagree, the earlier group wins (tunnel order), as
for any two overlapping domain rules.

`store.json` becomes schema **2** with a no-op migration from 1: the data does not change,
but a build that does not know `"match": "app"` must refuse the file rather than fail on
the first app rule — `newerSchema` does exactly that. Export files carry app rules unchanged;
`ExportDocument.currentVersion` is bumped for the same reason.

### IP rules (F11)

`RuleMatch.ip` marks a rule whose `pattern` is an IPv4 address (`203.0.113.7`) or a subnet
in CIDR form (`10.8.0.0/24`). Normalization: trimmed, URL parts stripped as for domains
(`http://10.8.0.5:8080/x` → `10.8.0.5`), four decimal octets, optional `/1`…`/32`; host
bits are cleared (`10.8.0.5/24` → `10.8.0.0/24`) and `/32` is stored as the bare address.
Rejected: IPv6 (the TUN is IPv4-only until Later), `/0` (that is what the default tunnel is
for) and anything *inside* a reserved range — `0.0.0.0/8`, `127.0.0.0/8`, `169.254.0.0/16`,
`224.0.0.0/4`, `240.0.0.0/4`, the fake-IP range `198.18.0.0/15` and the TUN subnet
`172.19.0.0/30`. A wider pattern that merely overlaps a reserved range is accepted; the
generator carves the reserved part out. `RulePattern.inferMatch` returns `ip` when the
input parses as an address or CIDR, so the UI needs no separate entry point; `normalize`
with a domain match and IP-looking input fails with a dedicated reason so the UI can point
at the IP match. `IPv4Prefix` (already used by the generator) is the parsed form and moves
to `Support`.

Duplicates and shadowing: identical `pattern` + `match`, as for domains. Overlapping ranges
in different groups resolve by group order like overlapping domain patterns
(`10.0.0.0/8 → Office`, `10.1.2.0/24 → Direct`: Direct wins because its group comes first).
An IP rule matches connections opened to an address in its range and never a hostname
(`RulePattern.matches` is false for hosts), so it does not cover a site reached by name
whose address happens to fall into the range — see [03-routing.md](03-routing.md).

Validation issues: `coversTunnelServer` when a tunnel's server is an IP literal inside the
range; `coversLocalNetwork(interface:)` when the range overlaps one of the Mac's own IPv4
networks (passed in by the app from `getifaddrs`; Core stays free of network lookups).
Neither blocks the rule. `store.json` uses the same schema 2 as F10 (a build that does not
know `"match": "ip"` refuses the file); export files carry IP rules unchanged.

### Network-narrowed rules (F23)

`Rule.network: RuleNetwork?` (`tcp` | `udp`; absent = both, today's behaviour) narrows an
**app or IP rule** to one transport. The case it exists for (issue #3): a voice app whose
client must go through a tunnel while its calls — UDP to a media server picked per call —
only work direct. `Discord → Work` plus `Discord, UDP only → Direct` replaces an
ever-growing list of IP exceptions.

- **Only `app` and `ip`.** Domain rules (`suffix`, `exact`, `wildcard`) feed the DNS rules
  (fake-ip vs direct resolution, [03-routing.md](03-routing.md)), and a network-dependent
  answer to "how is this name resolved" has no good meaning. App and IP rules never take
  part in DNS decisions, so narrowing them is a pure route change. `Rule`'s initializer and
  decoder normalize: any other `match` gets `network = nil`, so a store edited by hand or a
  match changed in the UI never carries a stray value.
- **Order.** Exceptions (Direct) still come first, narrowed or not — "Not via any tunnel"
  beats every tunnel, as in F8. Then every narrowed tunnel/group rule, in the usual group
  order; then the rules that cover both networks. So a narrowed rule beats a both-networks
  rule for the same app or range whatever the section order: `Discord → Work` +
  `Discord, UDP → Home` sends UDP to Home even when Work is listed first.
- **Duplicates and shadowing.** The identity is `pattern` + `match` + `network`: the same app
  twice in one group with `tcp` and `udp` is two rules, not a duplicate. A rule is shadowed
  when an *earlier* rule in the effective order has the same `pattern` + `match` and covers
  its network (absent covers both; equal covers equal). The effective order is a rank —
  Direct both (0), Direct narrowed (1), tunnel/group narrowed (2), tunnel/group both (3) —
  then the section order. Consequences: `Discord → Direct` shadows `Discord, UDP → Work`;
  `Discord, UDP → Direct` shadows nothing under Work (TCP still goes there);
  `Discord, UDP → Work` next to `Discord → Work` is legal and not flagged — it changes
  nothing on its own, but dropping it could hand UDP to a narrowed rule of a later section.
- **Quick add** (popover, Recent, F15) creates and finds only domain rules and never
  touches a narrowed rule; `wayforkctl rules add … --network` finds an existing rule by
  `pattern` + `network`.

`store.json` becomes schema **3** with a no-op migration from 2, and
`ExportDocument.currentVersion` goes to 3: a build that predates F23 would ignore the field
and send both networks wherever the narrowed rule points — for the issue's pair, every
Discord connection direct. `newerSchema` / `newerVersion` refuse the file instead.

### Tunnel groups (F16)

A `TunnelGroup` is an ordered list of tunnels behind one name and one policy. Anything
that can name a tunnel — a rule's `target`, `Store.defaultTunnelID` — can name a group
instead; the two live in one UUID space, so `RuleTarget.tunnelID` stays the computed
accessor and `Store.exit(for: UUID) -> Exit?` (tunnel or group) resolves either.
Semantics:

- `members` holds tunnel ids only (a group inside a group is rejected by validation; the
  UI never offers one), at least two, in the order the user set. `firstLive` follows that
  order. `fastest` uses it to break ties and to fail over when latencies are incomparable.
- A member that is disabled, missing or without its secret is *skipped*: the group is
  generated from the usable members. With none usable the generator drops the group and
  its rules (they fall to the default route) and the UI marks it `No member reachable`
  — the same behaviour as a disabled tunnel. With exactly one usable member the group is
  still emitted (a `selector` of one), so the config shape does not change with liveness.
- Deleting a tunnel removes it from every group; a group left with fewer than two
  members is deleted with its rules after the same confirmation a tunnel gets
  (`Delete tunnel, the group Streaming it leaves too small, and their N rules?`).
- Rules under a group are one group in the Rules page, ordered after the tunnels in store
  order (groups come after tunnels, in their own store order); shadowing works across
  tunnel and group sections alike.
- A group has no DNS setting: each member resolves as its kind does (03-routing.md).

JSON, still schema 2 (additive, no bump — the F13 stance; `groups` is written only when
non-empty so pre-F16 stores and goldens stay byte-identical): `"groups": [{ "id", "name", "isEnabled", "members":
[…], "policy": "fastest" | "firstLive", "createdAt", "localProxy"? }]`; a rule targeting
a group carries `"groupID": "<uuid>"` and no `tunnelID`; `defaultTunnelID` may hold a
group id. A build that predates F16 fails to decode a store with `groupID` (unknown
`RuleTarget`) — the forward-only stance of F13 applies. Export files carry groups after
tunnels; on import a group whose members were skipped is skipped with a warning
(`group.invalid`), and a group name that collides is suffixed like a tunnel name.

### Local proxy (F17)

`localProxy` on a tunnel or group: `{ "isEnabled": true, "port": 1081 }`. The app picks
the port when the toggle is first turned on — the lowest free value from 1081 up, free
meaning unused by any other tunnel or group in the store (the daemon reports a port that
another program holds at start, `proxy.portInUse`, and the user picks another). The value
is kept when the toggle goes off, so turning it back on gives the same address. Validation:
1024…65535, unique across the store. Export carries the field; on import a port that
collides is dropped to nil with a warning (the address is machine-local anyway).

### Block list (F18)

`settings.blockList`: the switch and the exceptions. The list itself is not in the store —
it ships with the app (03-routing.md § Block list); `exceptions` are hostnames validated
like `suffix` rule patterns and applied with suffix semantics. Export carries both.

## Persistence

- `store.json` at `~/Library/Application Support/Wayfork/`. Pretty-printed JSON, written
  atomically (`Data.write(options: .atomic)`), debounced 300 ms after the last change.
- Loading: `schemaVersion` drives migrations (`Migration` list, applied in order). Unknown
  newer version → refuse to load, alert "store was written by a newer Wayfork". Corrupt
  file → renamed to `store.json.corrupt-<timestamp>`, start empty, alert.
- **Adding a tunnel kind is forward-only and does not bump `schemaVersion`** (F13 decision).
  `TunnelKind` throws on an unknown key, so a store holding a WireGuard tunnel does not load
  in a build that predates F13 — it reports a corrupt store, which is a lie, but the only
  way to reach that state is to downgrade the app. Solo project, both installers ship app
  and daemon together, and the alternative (a version bump plus a "written by a newer
  Wayfork" refusal) buys a better message for a case that should not happen. If it ever
  does bite, the fix is decoding an unknown kind into a disabled placeholder that round
  trips — an afternoon, still no schema version.
- `slot` is assigned at creation (lowest free); it never changes, so the interface name
  stays stable across reconnects and app restarts.
- **First-run guide progress (F22) is not in the store.** It lives in `UserDefaults`
  under `WayforkGuideState` as one JSON-encoded `GuideState` (WayforkCore, `App/`):
  `outcome` (`finished` | `skipped` | nil), `stoppedAt` (the step the window was closed
  on), `cardActive`, `cardDismissed`, `cardDone` (set of the three card items). Why not
  `store.json`: it is this Mac's UI progress, not configuration — it must not travel with
  an export, and it needs no schema migration. A missing or undecodable value reads as
  the empty state; the trigger also needs *no tunnels*, so a lost value never shows the
  guide to someone who has a setup.

## Keychain

All secrets are generic password items in the login keychain, service `com.wayfork`,
one item per secret so they can be rotated independently:

| Account                       | Value |
|-------------------------------|-------|
| `tunnel/<id>/ovpn`            | sanitized `.ovpn` body (contains inline key/certs) |
| `tunnel/<id>/credentials`     | JSON `{"username":…,"password":…}` |
| `tunnel/<id>/keyPassphrase`   | passphrase for an encrypted inline key |
| `tunnel/<id>/uuid`            | VLESS / VMess UUID |
| `tunnel/<id>/privateKey`      | WireGuard `PrivateKey` |
| `tunnel/<id>/presharedKey`    | WireGuard `PresharedKey` (only when the conf has one) |
| `tunnel/<id>/password`        | Shadowsocks / Trojan password |

One account per secret *kind*, not per tunnel kind: `uuid` is shared by VLESS and VMess and
`password` by Shadowsocks and Trojan, because a tunnel has exactly one kind and the account
already carries its id. `SecretKey.all(for:)` (used to delete a tunnel's items and to find
orphans) lists every account, so it stays kind-agnostic.

Default ACL (accessible to the signed app only). Deleting a tunnel deletes its items;
on launch, orphan items whose tunnel no longer exists are removed. The daemon never touches
the Keychain; the app reads secrets when building the `RuntimePlan`.

Export files may contain secrets only when the user explicitly asks (see below).

## Import / export (F7)

File: `wayfork-export.json`

```json
{
  "format": "wayfork-export",
  "version": 1,
  "exportedAt": "2026-08-25T12:00:00Z",
  "includesSecrets": false,
  "tunnels": [
    { "id": "…", "name": "Work", "isEnabled": true, "kind": { "openVPN": { … } },
      "secrets": { "ovpn": null, "credentials": null, "keyPassphrase": null } },
    { "id": "…", "name": "Home", "kind": { "vless": { … } }, "secrets": { "uuid": null } }
  ],
  "rules": [ … ],
  "settings": { … }
}
```

- Export sheet: checkbox "Include secrets (keys, passwords, UUIDs)" — off by default, with a
  warning when on. Without secrets, imported OpenVPN tunnels need their config re-attached
  and every other kind its key, password or UUID before it can be enabled; the UI flags
  them. The `secrets` object of an exported tunnel holds exactly the accounts its kind uses
  (`privateKey` + `presharedKey` for WireGuard, `password` for Shadowsocks and Trojan,
  `uuid` for VLESS and VMess), so the file shape follows the kind with no new rules.
- Import sheet shows a summary (N tunnels, M rules, secrets present or not) and two
  actions: **Replace all** or **Merge** (add new, update existing by `id`; rules referencing
  unknown tunnels are skipped with a warning). `settings` are imported only on Replace.
- `slot` values from the file are ignored; slots are re-assigned on import.
- `defaultTunnelID` and `target: "direct"` rules are exported and imported as described in
  "Default tunnel and exceptions".
- `examples/` ships `export.example.json`, `tunnel.example.ovpn` and `vless.example.txt`
  with placeholders only.

## Rule lists (F24)

Future schema/export **4** contract, prepared 2026-11-07; implementation is gated by
[rule-lists roadmap](../roadmap/rule-lists.md), including selected migration decision G1.
The earlier target-per-rule model describes the shipped schema ≤3.

```swift
struct RuleList: Codable, Identifiable {
    var id: UUID
    var name: String                 // trimmed, 1…40 chars, unique among lists ignoring case
    var color: Int?                  // palette index; absent = derived from name
    var target: RuleListTarget
    var isEnabled: Bool = true
    var showInMenu: Bool = true
}
enum RuleListTarget {
    case exit(RuleTarget)            // concrete tunnel, group or Direct
    case everythingElse             // resolve Store.defaultTunnelID at plan build
}
// Store gains lists: [RuleList], in user precedence order.
// Rule gains listID: UUID; target becomes RuleTarget? (nil = inherit).
// Rule.isPinned is computed as target != nil, not persisted separately.
```

Schema-4 list target uses the existing concrete target wire keys (`tunnelID`, `groupID`,
or `"target":"direct"`), or `"target":"everythingElse"`. Each list carries exactly one
such binding. A row carries `listID` and, only when pinned, the existing concrete target
keys. Absence means inheritance, not Direct; row `everythingElse` is invalid (unpin to
inherit the list instead). Preserve pattern/match/network/note/isEnabled wire names.
`lists` is always present in schema 4, even when empty. Reject conflicting binding keys.

Every row references one existing list, exactly once; row order is its order in
`Store.rules` filtered by `listID`. List order is solely `Store.lists`, independent of
exit order. Empty lists are valid. Unknown target IDs remain inert with warnings, never
silently rewritten. Duplicate list/row IDs, orphan memberships, invalid names/colors and
invalid overrides fail validation before persistence/import; keep the last good store.
All creation/edit/import/decode paths share membership validation. There is no inherited
exit cache to synchronize: the resolved ordered projection reads list plus override and
resolves the default once per plan input. Switching a list touches that list only.

Operations are atomic: create/rename/reorder/pause/set target, move row, pin/unpin,
delete list. A move appends to the destination unless an insertion position is specified;
explicit pins survive it. New lists insert first in user order. One operation causes one
store write and one apply. UI-only collapse/search/last-used/overflow-frequency preferences
are local preferences keyed by list ID, not portable routing fields.

Paused lists and disabled rows are absent from active matching, duplicate and shadow
checks; paused lists keep every row and override. Concrete unavailable exits follow the
existing inert-rule policy; runtime-down routed exits still fail closed. See
[03-routing.md](03-routing.md#rule-lists-f24) for exact exception/default/DNS precedence.

**Migration:** codecs reject newer schema/export versions before partially decoding.
Store 1→2→3 remains the existing chain; 3→4 is a pure transformation. G1 was resolved on
2026-11-07 under the maintainer's autopilot direction: preserve existing routing using
split migration lists. Before transforming, freeze the schema-3 duplicate/shadow analysis.
Move **all** rows with a duplicate issue into paused `<exit> — Previously inactive` lists, one
per original target, `showInMenu = false`, after the normal lists. Preserve their own
`isEnabled` flags, IDs and other content; no data is dropped. This also preserves the
legacy disabled-first duplicate suppression. Shadowed rows remain in normal split buckets:
the ordered validator suppresses them after unavailable exits are filtered. The runtime
builder disables missing-secret exits before legacy validation, so these rows must remain
available for fallback. This corrects the raw-generator-only stage-1 analysis (root-approved
2026-11-07). Users can explicitly activate or move archived duplicates later; show their
count and reason in the migration summary.

Other rows are inherited into legacy generator tiers: Direct, narrowed exits in existing
tunnel/group order, broad exits in that order, unknown exits in original first-occurrence
order. TCP precedes UDP inside narrowed buckets; preserve source order inside each
network and broad bucket. One Direct bucket is sufficient because every row targets Direct.
Emit only nonempty buckets; use `<exit> — TCP/UDP` and `<exit>` when both exist. Retain
independently disabled rows and unavailable targets without changing their state. No
migrated pins or follow-default bindings are created. Each list ID is its first source
row ID in a separate list identity namespace; disjoint buckets make IDs unique and the
migration deterministic across Swift/Dart and retries. Clear row target only after list
assignment, disambiguate colliding names in migration order. The full procedure and
concrete suppression witnesses live in G1.

Equivalence is checked against frozen old generated route/DNS behavior, including old
validation suppression and transport overlaps, for the same initial store/secrets/runtime
inputs. Archived rows stay paused after later edits until explicitly enabled/moved; F24
does not reproduce every future implicit activation behavior of the old editor. It is not
defined by identical config
bytes or plan hash. Keep the pre-upgrade file recoverable until migration/save succeeds;
an old binary refuses schema 4 instead of attempting a lossy downgrade. No downgrade
converter is included.

**Export/import:** export 4 carries lists, membership and overrides without materializing
inherited/default targets. Full replacement preserves list/row order and follow-default;
import versions 1–3 uses the same G1 migration after exit-ID remapping is known. Merge by
identity, never list name: identical ID/content reuses a list, conflicting IDs are remapped
with all references; append incoming lists in source order, disambiguate colliding names
with numeric suffixes. Equal normalized row content in the same imported list is
idempotent; an identical row ID/content is reused, a conflicting row ID is remapped.
Preview shows collisions and precedence impact; merging into an existing store is not a
promise of the source store's independent routing behavior. Keep existing settings/default
import controls; no single-list sharing feature in F24.

**Exit deletion:** retain current deletion semantics, not the abandoned draft's conversion
to Direct/paused. Remove rows whose explicit pin targets the deleted exit and inherited
rows of lists targeting it; preserve list shells with the missing ID, plus pinned rows to
other exits. A list's own missing target does not disable a valid pin. Cascade deleted
groups and default clearing as today. The existing destructive confirmation counts all
removed rows and names affected lists. Deleting a list removes its rows after confirmation.
