# Rule testing — "Where does `<domain>` go?" (L2) & `doctor` (F25)

Status: L2 design (2026-08-25); **Probe** (2026-09-15, F14/M9) and F24 `RuleTrace`
reconciliation implemented; **F25 `doctor` extensions approved 2026-12-20** (F25 Features
approved 2026-12-18). Covers the first bullet of L2 in
[ROADMAP.md](../ROADMAP.md) and diagnostic evaluation for
[09-wayforkctl.md](09-wayforkctl.md). The GUI live connection view remains sketched under
"Out of scope".

## Goal

Answer, inside the app and without asking the daemon, *which exit takes this and why*:
the rule that wins, the rules that were considered and skipped, and the caveats that make
the real-world answer differ (browser DoH, connecting by IP instead of by name, a tunnel
that is down). The answer must be the one sing-box would give, so the resolver walks the
rules in exactly the order the generator emits them
([03-routing.md](03-routing.md), "Rule-set files", "Default tunnel and exceptions").

## Query

One free-text field. The text is classified like a rule pattern (`RulePattern.inferMatch`):

| Input | Facet | Notes |
|---|---|---|
| `example.com`, `https://a.example.com/x` | `host` | URL reduced to its host; lowercased, punycode, trailing dot stripped |
| `203.0.113.7` | `address` | IPv4 literal |
| `/Applications/Telegram.app`, `file://…` | `app` | bundle path, as in F10 rules |
| `example.com from /Applications/Telegram.app` | `host` + `app` | optional second facet, ` from ` separator |

```swift
public struct RouteQuery: Sendable, Hashable {
    public var host: String?        // normalized hostname
    public var address: IPv4Prefix? // /32
    public var app: String?         // bundle path
}
```

At least one facet is required. A query with `host` never carries `address`: a connection
opened by name gets a fake IP, so IP rules cannot see it — that is the single most useful
thing the tester explains, and the resolver models it by *skipping* IP rules for host
queries (with a trace line saying so) rather than by refusing the combination.

## Resolution

```swift
public enum RuleResolver {
    public static func resolve(
        _ query: RouteQuery, store: Store, missingSecrets: Set<UUID> = [],
        status: RuntimeStatus? = nil
    ) -> Resolution
}

public struct Resolution: Sendable, Hashable {
    public enum Exit: Hashable { case tunnel(UUID), direct, notRouted }
    public enum Reason: Hashable {
        case rule(UUID, group: RuleTarget)      // the winning rule and its group
        case builtInLocal                        // `.local`, `.lan`, `.internal`, `.home.arpa`, `localhost`
        case excludedFromTUN(IPv4Prefix)         // private / reserved range, never enters Wayfork
        case defaultTunnel(UUID)
        case unmatched                           // no rule, no default → direct
    }
    public struct Step: Hashable {               // one line of the trace, in evaluation order
        public var group: RuleTarget
        public var rule: UUID?
        public var outcome: Outcome              // matched, noMatch, skipped(RuleIssue), ipRuleIgnoredForHost, groupInactive(why)
    }
    public enum Caveat: Hashable {
        case dohBypass                           // host queries: a browser with its own DoH is seen by IP only
        case wouldMatchByAddress(UUID)           // host queries: an IP rule would catch this if a client connects by address
        case appSeenAsProxy                      // app queries
        case tunnelDown(UUID)                    // from `status`: the exit's tunnel is not connected → connection fails
        case defaultTunnelDown(UUID)             // from `status`: unmatched traffic is blocked right now
        case defaultTunnelIneffective(DefaultTunnelIssue)
    }
    public var exit: Exit
    public var reason: Reason
    public var trace: [Step]
    public var caveats: [Caveat]
}
```

Evaluation order — reconciled with F24
([03-routing.md#ordered-route-projection](03-routing.md#ordered-route-projection)) and the
emitted `route.rules`:

1. **Infra, reserved, and private exclusions**:
   - `sniff`, `hijack-dns`, local-proxy inbound overrides, DDR reject, and OpenVPN/Xray
     process and server protections precede user rules.
   - **Reserved addresses** (`address` facet): loopback, link-local, multicast, the TUN
     subnet and the fake-ip range → `notRouted`, reason `excludedFromTUN`. Same set that
     `RulePattern.normalize` rejects for IP rules.
   - **Private ranges** (`address` facet): `route_exclude_address` minus active tunnel IP
     rules carved out of it. An address still inside an exclusion never reaches sing-box →
     `direct`, reason `excludedFromTUN(prefix)`.
   - **Built-in local names** (`host` facet) → `direct`, `builtInLocal`.
2. **Explicitly Direct-bound active rows** (exception tier): active rows whose list target
   is `Direct` (unless overridden by a non-Direct pin) or whose own pin is `Direct`, ordered
   by user list index then row index. A tunnel pin inside a Direct list does **not** enter
   this tier; a paused list removes all its rows including Direct pins.
3. **Block list** (`block-ads.srs`, F18) with `neverBlock` exclusions.
4. **Remaining active rows in user list order then row order**: every remaining active
   tunnel, group, and follow-default row regardless of exit type or transport narrowing.
   `network` filters in-place at that row's position (no F23 global narrowed-first pass).
   A follow-default row stays in step 4 even when `defaultTunnelID` resolves to `Direct`;
   rows whose resolved exit is omitted from the routed-exit set (disabled, missing,
   missing secret, or group with no routed members) are inert and skipped so later active
   rows can match.
5. **Private IP fallback & default route (`route.final`)**: `ip_is_private → direct`, then
   `route.final` resolved from `defaultTunnelID` (`RuleValidator.defaultTunnelIssue` checks
   missing/disabled/missing-secret); otherwise `direct`, `unmatched`.

For **DNS projection** ([03-routing.md#dns-projection](03-routing.md#dns-projection)): only
domain rows (`exact`, `suffix`, `wildcard`) enter DNS rules. Explicit Direct domain rows go
to `dns-direct` before blocking; after blocking, remaining active domain rows go in the same
list/row order (`dns-direct` when resolved Direct; `query_type: [A, AAAA] → fakeip`
paired with `dns.final` for non-A/AAAA when resolved to a tunnel or group). App rules,
IP/CIDR rules, and `network` filters never enter DNS, so a system DNS query cannot guarantee
the same winner when app and domain rows overlap.

Matching reuses the production code paths: `RulePattern.matches(host:pattern:match:)` for
domains, `IPv4Prefix.contains` for IP rules, prefix comparison on the normalized bundle
path (`RulePattern.appPathRegex` semantics: the app path plus `/`) for app rules. Nothing
in the resolver duplicates pattern logic; if it did, the tester could lie.

Caveats are computed after the exit is known: `dohBypass` for every host query that ends
in a tunnel or an exception; `wouldMatchByAddress` when a host query is decided by a domain
rule (or unmatched) and some active IP rule is *plausibly* relevant — the resolver cannot
resolve names, so this fires only when the user also typed an address (`host` + `address`
is accepted for this purpose alone and evaluated as two separate queries whose exits
differ); `appSeenAsProxy` for app queries; `tunnelDown` / `defaultTunnelDown` when
`status` says the exit's OpenVPN tunnel is not connected.

## UX

Settings › Rules gets one line under the page title, above the groups:

```
Rules                                        [🔍 Search rules     ]
Where does [ example.com                          ] go?   [Test]
→ Work · rule example.com (Suffix) in Work · 1 caveat ▾
```

- The field accepts the same input as the rule editor; ⏎ or **Test** resolves. Invalid
  input shows the editor's error copy under the field (red outline, one line).
- Result line: exit in bold (`Work`, `Direct`, `Not routed`), then the reason:
  - `rule <pattern> (<Match>) in <group>` — clicking the pattern scrolls to the rule and
    flashes its row (the same highlight used when a tunnel card opens Settings).
  - `exception <pattern> (<Match>)` for the Direct group.
  - `built-in local name`, `private range — never enters Wayfork`, `reserved address`,
    `everything else → <tunnel> (default)`, `no rule matches — goes direct`.
- `N caveats ▾` opens a disclosure with one line per caveat:
  - "A browser with its own secure DNS (DoH) never asks Wayfork — it is seen by IP only."
  - "A client that connects by address instead of name would hit `10.8.0.0/24 → Office`."
  - "Only what the app sends itself: through a local proxy it is seen as the proxy."
  - "Work is not connected right now — this connection fails until it reconnects."
  - "Work (default) is down — unmatched traffic is blocked right now."
  - "The default tunnel is disabled / has no config — everything else goes direct."
- `Trace ▾` (second disclosure, collapsed by default): the `Step` list as a small
  monospaced table — `group · rule · outcome` — so a "why not Home?" question has an
  answer on screen.
- The popover stays as it is. Quick add already answers the narrow version of the question
  ("Update" instead of "Add" when the pattern exists); no new UI there.
- Prototype: add a board to `docs/design/prototype/variant-b.html` (Rules page with the
  tester line and both disclosures open) before implementation, per the usual gate.

## Probe (F14)

*Test* answers from the rules; **Probe** asks the running engine whether the exit *Test*
named actually delivers the host — one request, once, nothing in the background
([ROADMAP.md](../ROADMAP.md) § F14). The line reads `Where does [ host ] go?  [Test]
[~ Probe]` (board C5 of the variant C prototype); Probe is enabled only for a `host`
query while the global state is on, and it runs *Test* first if the field changed.

- The app calls the daemon's `probe(host:, exitTag:)` (05-daemon.md § Tunnel latency)
  with the tag of the resolved exit: `t-<id>`, `g-<id>` or `direct`. sing-box sends one
  `GET https://<host>/` through that outbound with a 10 s timeout and reports the delay.
  For a group the reply also names the member that carried it (the group's `now`).
- Before dialling, the app consults the block list (F18) the way the resolver does: a host
  the list covers and no exception frees is *Blocked* without any request.
- Results, as a chip under the result line, in the user's words:
  - `Reachable · 212 ms via Home` — via the tunnel, or `via Home (Streaming)` for a group.
  - `Blocked · on your ads & trackers list · Never block this site` — the link adds the
    exception and re-runs Test.
  - `Failed · Lab is not reachable right now · Retry Lab` — the exit's F14 state is
    *unreachable* (or the tunnel is not connected); nothing was sent.
  - `Failed · no answer from the site in 10 s — the tunnel itself is fine (62 ms)` — the
    request went out and timed out or was refused; the tunnel's own latency is quoted so
    the user knows which side to blame.
  - While running: spinner, `Probing <host> via <exit>… up to 10 s`; the buttons are
    disabled until it returns (the daemon allows one probe in flight).
- The host is sent exactly once and only when the user clicks; it is not logged by the
  app, and the daemon logs the call at `debug` without the host.
- **Implementation note (Split Workspace, macOS & Windows):** Live probing ships as a
  **Test** button on each testable site rule row (`exact`, `suffix`, and leading `*.`
  wildcard rules — the latter probes the apex domain), a **Test all** / **Stop** button in
  each rule list header that sequentially tests every enabled site in the list, and a
  **Test** button in the `Search & Route Trace` verdict card for concrete domain queries,
  calling `probe(ProbeRequest(host, exitTag))` on the daemon / Windows service. Results
  render inline (`Reachable · <ms> ms via <exit>`, or `Failed · <reason>` with Retry and
  dismiss). Client-side block-list pre-checking is omitted because `block-ads.srs` is
  evaluated inside sing-box only.
- Tests: `ProbeValidationTests` (`WayforkDaemonCoreTests`), `probe_test.go` /
  `prober_test.go` / `ipc_test.go` (Go service), and `rules_page_test.dart` (Windows UI).

## Tests

Pure logic, swift-testing in `WayforkCoreTests/RuleResolverTests.swift`:

- exception beats a tunnel rule for the same host; store order decides between tunnels;
  exact under a later tunnel loses to a suffix under an earlier one (and the trace shows the
  loser as `noMatch`, not `skipped`); a shadowed duplicate is `skipped(.shadowed)`;
- a disabled tunnel's group is `groupInactive`; a tunnel without its secret likewise;
- default tunnel set / disabled / missing secret → `defaultTunnel` vs `unmatched` +
  `defaultTunnelIneffective`;
- IP query inside `192.168.0.0/16` → `excludedFromTUN`; the same with a tunnel IP rule
  carving `192.168.50.0/24` → that tunnel; a Direct IP rule under a default tunnel;
- host query with an IP rule in an earlier group → the IP rule is `ipRuleIgnoredForHost`
  and the domain rule wins; app query vs a domain rule in an earlier group → the app rule
  wins only for hosts that no earlier domain rule covers (the resolver says so via the
  combined `host from app` query);
- built-in local names, URL and `file://` inputs, invalid input.

Cross-check against the generator: for every golden variant in
`Tests/WayforkCoreTests/Golden/`, a tiny interpreter of the emitted `route.rules` +
rule-set files resolves a fixed list of hosts / addresses / app paths and must agree with
`RuleResolver`. This is what keeps the tester honest when the generator changes.

## F25 `doctor` and CLI diagnostics

`wayforkctl doctor TARGET [--process PATH] [--network tcp|udp] [--after-change CHANGE_ID] [--offline] [--json]`
(inventory `FC-013`, [09-wayforkctl.md](09-wayforkctl.md)) extends static `RuleTrace` into a
bounded, read-only diagnostic pipeline executed by the running app (or offline against
`store.json` + local read-only state when `--offline` is requested and supported). By
default `doctor` performs **zero DNS lookups, HTTPS probes, or store writes**.

### 1. Query facets, missing discriminators, and skipped rules

- **Target classification:** accepts a normalized domain/URL host, IPv4/CIDR, or platform
  application path (`.app` on macOS, `.exe` on Windows).
- **Preceding app rules and transport narrowing:** mirrors `RuleTrace.hasRelevantAppRules`
  and `hasTransportNarrowing`. If an active app rule precedes the broad host/IP match and
  `--process` was omitted, `doctor` reports `code: "MISSING_DISCRIMINATOR"` (or attaches
  `missingDiscriminators: ["process"]`) without guessing. If the winning or skipped rule is
  narrowed to `tcp` or `udp` and `--network` was omitted, `doctor` evaluates both transports
  and flags `missingDiscriminators: ["network"]` whenever TCP and UDP diverge.
- **Ambiguous exit/list names:** duplicate display names are never guessed; `doctor`
  returns the matching candidate IDs (`id`, `name`, `kind`).
- **Configured vs effective trace:** the trace records both the winning active rule (including
  Direct-tier exceptions and `block-ads.srs` policy blocks) and every skipped matching row
  with an explicit skip reason:
  `pausedList`, `disabledRule`, `tunnelDisabled`, `tunnelMissing`, `missingSecret`,
  `groupNoRoutedMembers`, `duplicate`, `shadowed`, `ipRuleIgnoredForHost`,
  `appRuleIgnoredWithoutProcess`, or `networkMismatch`. Thus, when a rule points at a
  disabled tunnel `Office` and traffic falls through to `Direct` or a lower list, `doctor`
  reports both `configured` (intended rule and `tunnelId`) and `effective` (`Direct`,
  `reason: "configured_exit_skipped"`).

### 2. Source store vs generated runtime plan comparison

- Before trusting static rules as live routing, `doctor` compares the projection of the
  current `Store` (with current `missingSecrets`) against the helper/service's applied
  `RuntimeStatus.planHash` (generated through the same `RuntimePlan` builder):
  - If `desiredOn == false`, `doctor` reports `code: "ROUTING_OFF"` (no active engine).
  - If the helper/service is unavailable while `desiredOn == true`, `doctor` sets
    `runtimeVerified: false`, `planSync: "unavailable"`.
  - If `desiredOn == true` and the applied `planHash` differs from the expected plan hash,
    `doctor` surfaces `planSync: "stale"` (with `configuredPlanHash` vs `appliedPlanHash`) so
    a pending apply or failed reload is never misdiagnosed as a rule bug.
  - When `--offline` is used (app not running), `doctor` evaluates `store.json` read-only
    and sets `runtimeVerified: false`, `planSync: "offline"`.

### 3. Single-enable counterfactual simulation

When `doctor` finds that the intended matching rule was skipped solely because its configured
tunnel (or every member of its configured group) is disabled (`TUNNEL_DISABLED` /
`GROUP_DISABLED`), it runs a deterministic in-memory simulation without mutating `Store`:

1. Clone the in-memory `Store`, toggle `isEnabled = true` on **only** that candidate tunnel
   (or a single disabled group member — never enabling all disabled tunnels).
2. Re-run `RuleValidator.resolvedRules` and `RuleTrace.evaluate` with current `missingSecrets`.
3. Verify that the intended rule actually wins in the simulated projection (i.e., it is not
   blocked by a Direct override, block list, paused list, or an earlier rule).
4. Compute exact impact counts (`enabledRulesUsingExit`, `defaultImpact`, `groupImpact`,
   and whether `ReconcilePlanner` / `Supervisor` may restart sing-box: `engineMayRestart`).
5. **Only** if the intended rule wins and no higher-precedence blocker exists does `next`
   offer `tunnels.enable <tunnel-id> --if-state <stateRef> --wait 20s --json`. Otherwise
   `doctor` reports the true deciding rule/blocker (`DIRECT_OVERRIDE`, `PAUSED_LIST`,
   `POLICY_BLOCK`, `RULE_SHADOWED`, or `SECRET_MISSING`) with zero enable suggestion.

### 4. Short-lived filtered runtime observations vs forced probes

`doctor` and `connections` strictly separate three evidence classes:

| Evidence class | Source | What it proves | What it never proves |
|---|---|---|---|
| **1. Original safe read** | Caller's own client (e.g. browser, `curl`, API client) | Application reachability and HTTP status (200 vs 401/403 vs timeout) | Cannot distinguish which Wayfork exit carried it without flow evidence |
| **2. Sampled traffic (`observed`)** | Bounded, filtered Clash `/connections` sample (`connections` / `doctor --after-change`) | Which outbound (`tunnelId`, `network`, `ageMs`, `changeId`) sing-box actually selected for matching flows after the change | Absence of a sample (`observed: null`) means **unknown** (short flow closed between 1 s polls), not failure or bypass |
| **3. Forced probe (`probe`)** | On-demand `probe HOST --via EXIT` (`GET https://<host>/`, `FC-096`) | Whether sing-box can reach `HOST` right now over `EXIT` with an empty/generic HTTPS GET | **Never** proves the route of the original client's request, and **never** overrides HTTP 401/403 on an authenticated endpoint |

- **Bounded filtered observation (`observed`):** While routing is On, `doctor` queries the
  daemon/service's latest decoded `/connections` snapshot filtered strictly to flows matching
  the requested `target` (and optional `--process` / `--network`) whose flow `start` (or
  sample timestamp) is at or after the `--after-change <change-id>` applied timestamp and
  under the confirmed post-change runtime `planHash` / generation. Pre-change flows and
  ambiguous concurrent flows (e.g. multiple active outbounds for the same target without a
  distinguishing process/transport discriminator) are rejected rather than guessed. For a
  group exit, `observed` records both the group `exitId` and the resolved active member
  (`memberTunnelId`). Unrelated hosts and processes are never returned by `doctor`.
- **On-demand `probe` remains explicit:** `doctor` never executes `probe` implicitly.
- **HTTP 401/403 distinction:** A caller that receives HTTP 401 or 403 over an expected
  tunnel (`EXPECTED_ROUTE_OBSERVED`) faces `APPLICATION_AUTH_ERROR`, not a VPN transport
  failure; `next` stops or points to application credentials rather than tunnel repair.

```json
{
  "schemaVersion": 1,
  "ok": true,
  "code": "TUNNEL_DISABLED",
  "target": "jira.example.com",
  "query": {"host": "jira.example.com", "network": "tcp", "process": null},
  "configured": {
    "ruleId": "00000000-0000-4000-8000-000000000101",
    "listId": "00000000-0000-4000-8000-000000000021",
    "list": "Work",
    "ruleEnabled": true,
    "listEnabled": true,
    "exit": "Office",
    "tunnelId": "00000000-0000-4000-8000-000000000001",
    "tunnelEnabled": false,
    "skipReason": "tunnelDisabled"
  },
  "effective": {
    "exit": "Direct",
    "reason": "configured_exit_skipped"
  },
  "planSync": "in_sync",
  "simulation": {
    "enableTunnelId": "00000000-0000-4000-8000-000000000001",
    "intendedRuleWins": true,
    "enabledRulesUsingExit": 11,
    "engineMayRestart": true
  },
  "observed": null,
  "stateRef": "sr_v1_9a4f2c10",
  "next": {
    "kind": "command",
    "requires": "permission_to_enable_configured_tunnel",
    "effects": {
      "enabledRulesUsingExit": 11,
      "defaultImpact": false,
      "groupImpact": 0,
      "engineMayRestart": true,
      "rollbackSeconds": 60
    },
    "argv": [
      "wayforkctl",
      "tunnels",
      "enable",
      "00000000-0000-4000-8000-000000000001",
      "--if-state",
      "sr_v1_9a4f2c10",
      "--wait",
      "20s",
      "--json"
    ]
  }
}
```

## Out of scope

- **Live connection view** (second L2 bullet in the GUI): the daemon forwards aggregates for
  the popover/cards; adding a full GUI live-connections page remains a separate UI design.
  Under F25, `wayforkctl connections` (`FC-014`) and `wayforkctl doctor` (`FC-013`) expose
  bounded, explicitly filtered runtime flow samples through the same-user control channel
  ([09-wayforkctl.md](09-wayforkctl.md)).
- Resolving through the running engine ("ask sing-box"): static `RuleTrace` remains the
  route-explanation contract, supplemented in `doctor` by `planHash` checks and bounded
  post-change flow observations.
- IPv6 queries: with IPv6 support (Later).
