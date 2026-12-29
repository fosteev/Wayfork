# Routing engine: sing-box configuration

Covers the technical side of F2 (rules), F3 (hot reload) and the DNS part of F6. The app
generates `sing-box.json` plus one rule-set file per tunnel from the store; the daemon
writes them to `run/` and runs `sing-box run -D <run> -c sing-box.json`.

## Principles

1. **Everything enters TUN.** sing-box's `auto_route` makes `utun100` the default route.
   Non-matched traffic exits through the `direct` outbound on the physical interface
   (`auto_detect_interface`), so latency cost for direct traffic is one userspace hop.
2. **Matched domains get fake IPs.** DNS queries for domains covered by a rule are answered
   from the fake-ip range, so sing-box knows the domain for every connection regardless of
   protocol (no reliance on SNI). Unmatched domains are resolved for real.
3. **Sniffing is the safety net.** TLS SNI / HTTP Host sniffing routes connections whose
   domain was resolved outside our DNS (browser DoH, cached answers, newly added rules).
4. **Per-tunnel resolvers for OpenVPN.** The `direct` outbound bound to `utun10N` resolves
   its domains via a DNS server detoured through that same tunnel: no DNS leak, and answers
   are geo-consistent with the exit.
5. **OpenVPN's own control traffic goes direct**, matched by process path, so it never
   loops through a tunnel.
6. **Exceptions come first, the default tunnel last** (F8). `rules-direct` (user
   exceptions + built-in local names) is the first route and DNS rule; `route.final` is
   the default tunnel's outbound when one is set, `direct` otherwise.

## Generated config

Two tunnels: `Work` (OpenVPN, slot 0 → `utun101`, pushed DNS `10.8.0.1`) and `Home` (VLESS,
REALITY, vision). Placeholders in angle brackets.

```json
{
  "log": { "level": "info", "timestamp": true },

  "dns": {
    "servers": [
      { "type": "udp", "tag": "dns-direct", "server": "<DHCP resolver>" },
      { "type": "udp",   "tag": "dns-t-<work>", "server": "10.8.0.1", "detour": "t-<work>" },
      { "type": "fakeip","tag": "fakeip", "inet4_range": "198.18.0.0/15" }
    ],
    "rules": [
      { "rule_set": ["rules-t-<work>", "rules-t-<home>"],
        "query_type": ["A", "AAAA"], "server": "fakeip" }
    ],
    "final": "dns-direct",
    "strategy": "ipv4_only",
    "reverse_mapping": true
  },

  "inbounds": [{
    "type": "tun", "tag": "tun-in",
    "interface_name": "utun100",
    "address": ["172.19.0.1/30"],
    "mtu": 1500,
    "auto_route": true,
    "strict_route": false,
    "route_exclude_address": [
      "10.0.0.0/8", "192.168.0.0/16", "100.64.0.0/10", "169.254.0.0/16", "224.0.0.0/4",
      "172.16.0.0/15", "172.18.0.0/16", "172.19.0.4/30", "…", "172.24.0.0/13"
    ],
    "stack": "system"
  }],

  "outbounds": [
    { "type": "direct", "tag": "direct" },
    { "type": "direct", "tag": "t-<work>",
      "bind_interface": "utun101",
      "domain_resolver": { "server": "dns-t-<work>", "strategy": "ipv4_only" } },
    { "type": "vless", "tag": "t-<home>",
      "server": "<host>", "server_port": 443, "uuid": "<uuid>", "flow": "xtls-rprx-vision",
      "tls": { "enabled": true, "server_name": "<sni>",
               "utls": { "enabled": true, "fingerprint": "chrome" },
               "reality": { "enabled": true, "public_key": "<pbk>", "short_id": "<sid>" } } }
  ],

  "route": {
    "rules": [
      { "action": "sniff" },
      { "protocol": "dns", "action": "hijack-dns" },
      { "process_path": ["<bundle>/Contents/Resources/bin/openvpn"], "outbound": "direct" },
      { "rule_set": "rules-t-<work>", "outbound": "t-<work>" },
      { "rule_set": "rules-t-<home>", "outbound": "t-<home>" },
      { "ip_is_private": true, "outbound": "direct" }
    ],
    "rule_set": [
      { "type": "local", "tag": "rules-t-<work>", "format": "source", "path": "rules-t-<work>.json" },
      { "type": "local", "tag": "rules-t-<home>", "format": "source", "path": "rules-t-<home>.json" }
    ],
    "final": "direct",
    "auto_detect_interface": true,
    "default_domain_resolver": "dns-direct",
    "find_process": true
  },

  "experimental": {
    "cache_file": { "enabled": true, "path": "cache.db", "store_fakeip": true }
  }
}
```

The daemon adds `experimental.clash_api` (loopback controller + per-start secret) to this
config before writing it — traffic rates for F9, see [05-daemon.md](05-daemon.md), "Traffic
sampling". The generator and the golden files do not contain it. Enabling the Clash API
turns on sing-box's per-connection byte counting; it has no effect on routing.

Notes on specific choices:

- The `process_path` rule for the bundled `openvpn` is followed by a rule that sends the
  OpenVPN servers' own addresses and names direct (`ip_cidr` for IPv4 `remote`s, `domain`
  for the rest, one rule for all routed OpenVPN tunnels), and their names get real answers
  from `dns-direct` instead of a fake IP. Added 2026-08-25 after the first e2e run: the
  process match missed the very first UDP flow after start, and the whole OpenVPN control
  channel then ran through the VLESS default tunnel (tunnel-in-tunnel). Emitted only when
  an OpenVPN tunnel is routed; goldens regenerated.
- The `domain` half of that rule never matches openvpn's own packets: sing-box learns a
  flow's domain only from sniffing, fake-ip or `dns.reverse_mapping`, and openvpn's resolver
  query goes to the LAN router past the TUN (2026-08-26: a hostname `remote` fell through to
  the VLESS default tunnel while a literal one worked). So the app resolves the hostname
  `remote`s itself before building the plan (`HostResolver`, `getaddrinfo`, off the main
  actor) and adds every A record to the `ip_cidr` half; the name stays for flows that do
  carry it. A host that fails to resolve is logged and matched by name only. New addresses
  change the plan hash, so a DNS change re-applies on the next apply.

- `route_exclude_address` keeps LAN, CGNAT, link-local and multicast out of TUN entirely,
  **except the TUN's own subnet** `172.19.0.0/30`: `172.16.0.0/12` is emitted as the 18
  prefixes that cover it minus that /30 (`IPv4Prefix.subtracting`). sing-tun subtracts the
  exclusions from the auto-route split ranges, and on Darwin a point-to-point utun only gets
  a host route for its own address, so an exclusion covering the TUN subnet leaves
  `172.19.0.2` — where the system stack's TCP redirect sends its replies — with no route
  into the TUN. Symptom (2026-08-25): sing-box logs the process lookup for every SYN but
  never an `inbound connection`; UDP (DNS, QUIC) works, every TCP connection hangs.
  The `ip_is_private` rule comes **after** the rule-set rules so that a rule-set match
  always wins over the private-range short-circuit to direct.
- The TUN is **IPv4-only** (no `inet6` address, no fake-ip `inet6_range`). An IPv6 address on
  the TUN makes `auto_route` install an IPv6 default route, and from that moment every
  application believes the host is dual-stack: anything that resolves AAAA records outside
  sing-box's DNS (browser DoH, other proxy clients, cached answers) dials literal IPv6
  destinations into the TUN, and on an IPv4-only network each of those ends in `direct`
  failing with "no route to host" (seen 2026-08-25 — a whole evening of "nothing works").
  Without a v6 address the host's IPv6 state is whatever the physical interface provides;
  on a dual-stack network IPv6 traffic bypasses Wayfork (see Later, native IPv6).
- `strict_route: false`: strict mode on macOS breaks some local services and is unnecessary
  since we route by domain, not by "block everything else".
- `stack: "system"` is the conservative choice; `gvisor`/`mixed` can be revisited for
  performance in Later.
- `strategy: ipv4_only` for OpenVPN outbounds: tunnels are IPv4-only in MVP. VLESS gets
  the raw domain and resolves server-side.
- `dns-direct` names the network's own resolver explicitly
  (`{"type":"udp","server":"<DHCP resolver>"}`, the first of
  `SystemDNS.Snapshot.networkServers` — `State:/Network/Service/<primary>/DNS`, which the
  F12 override in `Setup:` never touches); sing-box dials it from the physical interface,
  so there is no loop through the hijack rule and a LAN address is fine. Only when the
  network supplied none does it fall back to `type: local`. `local` was the default until
  2026-08-26: on macOS it asks DHCP for the servers itself and, when that times out (seen
  5 times in 41 starts), falls back to the *system* resolver — sing-box itself under the
  override — and every direct name (OpenVPN servers by name, Direct rules) hung.
  `settings.directDNS = .custom` replaces it with `{"type":"udp","server":"<ip>"}`
  (first is primary; sing-box has no fallback list, so only the first is used — the UI
  says so). Neither entry carries `detour: direct`: sing-box 1.13 refuses to start with it
  ("detour to an empty direct outbound makes no sense", found 2026-08-26 when the explicit
  `dns-direct` first shipped); the default dialer already binds to the physical interface
  via `auto_detect_interface`.
- `reverse_mapping: true` — **only when a default tunnel is set** (H4, 2026-09-01):
  sing-box remembers which name a *real* answer was for and attaches it to later flows to
  that IP. With a default tunnel the exceptions (`rules-direct`) get real IPs from
  `dns-direct`, so without the mapping a flow with nothing to sniff — SSH to a
  Direct-listed host — reaches the router as a bare IP, misses every domain rule and takes
  the default tunnel (2026-08-26: `git pull` from gitlab.sccloud.ru, which blocks the VLESS
  exit, was reset). IP rules (F11) still win when they come first in the rule order.
  Without a default tunnel `route.final` is `direct`, so that flow lands on `direct` with
  or without the mapping — the mapping then only relabels connections, and it lies:
  `final: dns-direct` hands every unmatched name to the ISP resolver, and a poisoned
  answer (blocked domains pointed at shared CDN ranges) attaches an unrelated domain to
  raw-IP flows in Traffic and in the logs (2026-09-01: Discord voice flows labelled with a
  blocked domain sent the dead-UDP investigation sideways). So the generator emits the key
  only for a default-tunnel config, where the fake-ip catch-all also shrinks the poisoning
  surface to the user's own exception domains and the OpenVPN server names — the residual
  risk (a poisoned answer for one of *those* steering an unrelated raw-IP flow to
  `direct`) is accepted and this note is its record. Known cost of the removal: with no
  default tunnel, the connection cut on a rule change (05-daemon.md) can no longer match a
  bare-IP flow by its resolved name — such a connection outlives the rule change until it
  closes on its own.
- `hijack-dns` captures every plain-DNS packet that enters TUN. **While Wayfork is On the
  system resolver is Wayfork itself (F12):** the daemon points the primary network
  service's DNS at `172.19.0.2` — the neighbour of the TUN's own address inside its /30,
  never the TUN address itself, which mDNSResponder treats as loopback (docs/design/
  05-daemon.md, "System resolver override") — so mDNSResponder's queries enter the TUN and
  `hijack-dns` answers them with fake IPs; a `predefined` answer for
  `probe.wayfork.internal` lets the daemon prove the path before trusting it. Nothing
  else works reliably. A LAN-hosted resolver *can* be routed
  into the TUN by carving its /32 out of `route_exclude_address` (the same
  `IPv4Prefix.subtracting` trick as the TUN's own /30) — but not when it is the default
  gateway (`Router` of `Global/IPv4`, the usual home router): the kernel validates a
  gateway route's next hop against the route's own interface, a /32 for the gateway
  through `utun100` fails that check and every send through the default route returns
  `ENETUNREACH` (every sing-box dial "network is unreachable", OpenVPN stuck in `WAIT`,
  2026-08-26). And even a routable resolver can be upgraded by macOS to encrypted DNS
  (DDR, below) on a socket bound to the physical interface that never enters the TUN.
  Without a hijacked resolver every application connects by real IP and domain rules work
  through sniffing only (`dig @192.168.31.1` returned real addresses, `dig @8.8.8.8` fake
  IPs, 2026-08-26) — and never for a host whose public record is a private address (an
  office Jira), which never enters the TUN at all.
  The override replaces the manual entry too (a resolver typed into System Settings is
  saved and put back when Off), so while it is on the only effective resolver is
  `172.19.0.2` (`Snapshot.effectiveServers(override:)`) and there is nothing to carve. The
  carve-out and the gateway warning remain for the override-off setting, where the plain
  system resolvers are what mDNSResponder uses. The app watches `State:/Network/Global/DNS`,
  `Global/IPv4` and the services' `Setup:` DNS with `SCDynamicStore` and re-applies when
  the effective resolvers or the gateway change (a different list changes the config →
  sing-box restart); the daemon's own override is not a change. IPv6 resolvers are
  ignored: the TUN is IPv4-only.
  `dns-direct` does not loop through the override: it names the DHCP-supplied resolver
  explicitly (above) and its sockets are bound to the physical interface.
  **DDR is refused.** mDNSResponder asks the system resolver for `_dns.resolver.arpa`
  (RFC 9462) and, when the advertised DoH/DoT endpoint's certificate covers the resolver's
  address, moves every query to 443/853 — plain DNS no longer, so `hijack-dns` never sees
  it and every application connects by real IP again (found 2026-08-26 with 1.1.1.1 as the
  system resolver: the discovery query was hijacked, forwarded to the DoT `dns.final` —
  also Cloudflare — and answered for real; mDNSResponder went DoH3 over UDP 443 into the
  default tunnel). Two rules: the first DNS rule answers `_dns.resolver.arpa` with
  `reject`, and a route rule right after `hijack-dns` rejects TCP/UDP 443 and 853 to every
  routed system resolver (`ip_cidr` /32 list), which also breaks an upgrade mDNSResponder
  cached before Wayfork was turned on so that it falls back to port 53. sing-box's own DoT
  upstream is unaffected: outbound dials do not pass through route rules.
- `process_path` for openvpn: sing-box's `find_process` resolves the owning process of a
  new connection via `libproc`. If lookup fails the packet still goes `direct` by `final`,
  so the worst case is a tunnel domain rule matching the VPN server's hostname — the
  importer warns when a rule pattern covers a tunnel's own server host.
- `dns.strategy: ipv4_only`: every AAAA query that sing-box answers (hijacked system
  queries included) gets an empty NOERROR reply, so applications that use the system
  resolver only ever connect over IPv4 while Wayfork is on. Verified against sing-box
  1.13.19 with a hijacked TCP query. This alone was not enough (2026-08-25: Safari/Telegram
  retried over v4 after the RST, but each connection paid for the failed attempt, and
  DoH/other clients never fell back) — hence the IPv4-only TUN above. Native IPv6 for
  direct traffic on dual-stack networks is a Later item; it needs the v6 address and
  `inet6_range` back plus a way to tell whether the physical interface has IPv6.

## Default tunnel and exceptions (F8)

With `Store.defaultTunnelID` set to `Work` the config above changes as follows:

```json
"dns": {
  "servers": [ …, { "type": "tls", "tag": "dns-t-<home>", "server": "1.1.1.1", "detour": "t-<home>" } ],
  "rules": [
    { "domain": ["_dns.resolver.arpa"], "action": "reject" },
    { "rule_set": "rules-direct", "server": "dns-direct" },
    { "rule_set": ["rules-t-<work>", "rules-t-<home>"], "query_type": ["A", "AAAA"], "server": "fakeip" },
    { "query_type": ["A", "AAAA"], "server": "fakeip" }
  ],
  "final": "dns-t-<work>"
},
"route": {
  "rules": [
    { "action": "sniff" },
    { "protocol": "dns", "action": "hijack-dns" },
    { "ip_cidr": ["<system resolver>/32"], "port": [443, 853], "action": "reject" },
    { "process_path": ["<bundle>/Contents/Resources/bin/openvpn"], "outbound": "direct" },
    { "rule_set": "rules-direct", "outbound": "direct" },
    { "rule_set": "rules-t-<work>", "outbound": "t-<work>" },
    { "rule_set": "rules-t-<home>", "outbound": "t-<home>" },
    { "ip_is_private": true, "outbound": "direct" }
  ],
  "rule_set": [ { "type": "local", "tag": "rules-direct", "format": "source", "path": "rules-direct.json" }, … ],
  "final": "t-<work>"
}
```

- `rules-direct.json` is always emitted (possibly holding only the built-in entries) and
  the `rules-direct` route/DNS rules are always present, so adding or editing an exception
  is a rule-set rewrite (hot reload), not a restart. Built-in entries: `domain_suffix`
  `.local`, `.lan`, `.internal`, `.home.arpa`, `.localhost`, plus `localhost`.
- Every A/AAAA query that is not an exception gets a fake IP, so the default outbound dials
  by domain: VLESS resolves server-side, an OpenVPN default resolves through its own
  `domain_resolver` (pushed/custom DNS via the tunnel). Other query types (HTTPS, MX, …)
  go to `dns.final`, which is the default tunnel's resolver: `dns-t-<id>` for OpenVPN and
  WireGuard (the tunnel's own resolver over plain UDP through the tunnel); for a proxy
  default (VLESS, Shadowsocks, Trojan, VMess) a DoT server (`1.1.1.1:853`) detoured through
  that outbound. Without a default tunnel the DNS section is exactly the M3 one.
- `ip_is_private` stays after the rule-sets and still sends LAN IPs direct; LAN *names* are
  covered by the built-in exceptions (resolved by `dns-direct`, routed `direct`).
- Kill-switch by construction: if the default OpenVPN tunnel is down, `bind_interface`
  dials on `utun10N` fail and unmatched connections are refused instead of leaking direct;
  a VLESS default that is unreachable fails per connection the same way. The popover says
  so while the default tunnel is not connected.
- `rules-direct` also carries user exceptions when there is no default tunnel: then it only
  overrides broader tunnel rules; `route.final` stays `direct`.
- Implementation notes (2026-08-25): `rules-direct.json` is emitted even with no tunnels at
  all, so the daemon's `PlanValidator` accepts that one extra name next to
  `rules-t-<id>.json`. `dns.strategy: ipv4_only` applies to the catch-all fake-ip rule too,
  so a default tunnel only ever sees fake v4 addresses. A default tunnel that is disabled
  or lacks its secret is dropped by the generator (`route.final` = `direct`), matching the
  UI warning. Golden variants `default-openvpn` and `default-vless` pass `sing-box check`.

### DNS per tunnel kind (F13)

Which resolver a tunnel gets follows from *who resolves the destination name*, and there
are only two answers:

| Kinds | Who resolves | DNS entry | Why |
|-------|--------------|-----------|-----|
| OpenVPN, WireGuard | sing-box, locally, before the packet enters the tunnel | UDP through the selected tunnel. OpenVPN uses its outbound `domain_resolver`. WireGuard uses a `resolve` action for routed names. | IP tunnels carry packets and need a destination address |
| VLESS, Shadowsocks, Trojan, VMess | the proxy server, from the domain in the request | none per tunnel; a DoT `1.1.1.1:853` server detoured through the outbound only when the tunnel is the *default* one (it needs an answer for non-A/AAAA queries) | the outbound dials by name, so a local lookup would be a second, worse resolution |

So `TunnelDNS` (`.auto` / `.custom`, the per-tunnel DNS editor in Settings) is offered for
OpenVPN and WireGuard and hidden for the proxy kinds — for WireGuard `.auto` means the
conf's `DNS =` line, falling back to `1.1.1.1` through the tunnel, exactly as `.auto` means
the pushed `dhcp-option DNS` for OpenVPN.

WireGuard peer hostnames use an uncached IPv4 lookup via `dns-direct` at handshake time.
Destination lookups for explicit WireGuard routes use a separate `resolve` action with
the same matcher. See [WireGuard peer DNS](04-tunnels.md#the-peer-address-and-domain_resolver).
Since sing-box 1.14, DNS caches are separate per server by default.

## Rule-set files

One file per tunnel, `format: source`, regenerated whenever rules change:

```json
{
  "version": 3,
  "rules": [
    { "domain": ["example.com"], "domain_suffix": [".example.com"] },
    { "domain": ["api.other.com"] },
    { "domain_regex": ["^.+\\.cdn\\.example\\.com$"] }
  ]
}
```

Mapping from `RuleMatch`:

| `match`    | Emitted |
|------------|---------|
| `suffix`   | `domain: [p]` + `domain_suffix: [".p"]` (explicit, independent of sing-box's suffix semantics) |
| `exact`    | `domain: [p]` |
| `wildcard` | `domain_regex: ["^" + escape(p).replace("\\*", ".+") + "$"]` |
| `app`      | `process_path_regex: ["^" + escape(p) + "/"]` in a **separate** rule object (F10) |
| `ip`       | `ip_cidr: [p]` in the separate `rules-…-ip.json` file, referenced by route rules only (F11) |
| `app`/`ip` with `network` | the same items in `rules-…-tcp.json` / `rules-…-udp.json`, route rule with `network` (F23) |

Domain entries are grouped by kind into a single rule object per tunnel (sing-box ORs the
domain items of one rule).
Disabled rules and rules whose tunnel is disabled are omitted. A tunnel with zero active
rules still gets an (empty) rule-set file so the main config doesn't change.

Order between groups: `rules-direct` first, then one route rule per tunnel in store order,
and each rule-set keeps its group's rule order (F23 inserts the narrowed rules before the
tunnel rules, see below). Identical patterns under a later tunnel are shadowed
and dropped (the UI flags them). Overlaps between different patterns (`a.example.com` exact
under Home, `example.com` suffix under Work) resolve by tunnel order — Work wins if it
comes first. L2 "where does this domain go?" makes this inspectable.

### Application rules (F10)

An app rule becomes a second headless rule in the same rule-set file. It must not share an
object with the domain items: within one rule sing-box ANDs items of different kinds and
ORs only the rules of the set.

```json
{ "process_path_regex": ["^/Applications/Telegram\\.app/"] }
```

`^` + RE2-escaped bundle path + `/`: every executable inside the bundle, helpers included,
and not `Telegram.app 2`. `find_process` is already on for the openvpn rule, so the
lookup costs nothing extra. DNS rules that reference the same rule-set are unaffected: the
process behind a hijacked DNS query is `mDNSResponder`, which never matches a bundle, so an
app's DNS follows the domain rules and the fake-ip catch-all as before; the connection is
then matched by process and its fake-ip destination is resolved by the outbound exactly
like a domain-routed connection. An app exception in `rules-direct.json` works the same way
(`default_domain_resolver` resolves for `direct`). Process lookup can fail for very
short-lived processes; such a connection falls through to the domain rules and the default —
sing-box logs the failed lookup at debug level, nothing else changes.

### IP rules (F11)

IP rules live in their own rule-set files, `rules-t-<id>-ip.json` and `rules-direct-ip.json`:
one rule object holding every active range of the group, always with a prefix length.

```json
{ "version": 3, "rules": [ { "ip_cidr": ["10.8.0.0/24", "203.0.113.7/32"] } ] }
```

Why a second file rather than another headless rule in `rules-t-<id>.json`: the DNS rules
reference the domain rule-sets, and in a DNS rule sing-box treats `ip_cidr` items of a
rule-set as an address filter on the *answer* — the query is performed first and the rule
is skipped when the answer does not match. With fake-ip answers the tunnel DNS rule would
then never match and every domain rule would silently stop working. Route-only files leave
DNS exactly as it is. Each route rule references both sets —
`{ "rule_set": ["rules-t-<id>", "rules-t-<id>-ip"], "outbound": "t-<id>" }`; rule-sets of
one rule are ORed — and the `rules-direct` rule gets `rules-direct-ip` the same way. Both
files are always emitted (possibly with `"rules": []`), so a rule change is a rewrite, not a
restart; the daemon's `PlanValidator` / `RunLayout` accept the `-ip` names.

What matches: the connection's destination address — connections opened to an IP literal,
or to a name resolved outside sing-box (browser DoH, another client's cache). A connection
opened by name through the system resolver carries a fake IP and is decided by the domain
rules alone; an IP rule does not apply to it even when the real address is in the range.
Resolving every unmatched name before the IP rules (sing-box's `resolve` action) would cost
a direct lookup per connection and leak the names — not done. Because `sniff` runs first,
an IP-literal connection with a TLS SNI is also offered to the domain rules; whichever
group comes first wins, as always.

Private ranges: `route_exclude_address` keeps `10.0.0.0/8`, `172.16.0.0/12`,
`192.168.0.0/16` and `100.64.0.0/10` out of the TUN, so an IP rule inside them would never
be seen. The generator therefore subtracts the ranges of the **active tunnel IP rules** from
the exclusion list with `IPv4Prefix.subtracting` — the mechanism of the TUN /30 carve-out:
`10.8.0.0/24 → Office` turns `10.0.0.0/8` into the prefixes that cover it minus that /24,
the subnet enters the TUN, hits the rule-set and leaves through the tunnel's
`bind_interface` outbound. This is the OpenVPN office case, where `--route-nopull` dropped
the pushed route. Direct IP rules never carve (excluded is direct already); `ip_is_private`
still comes after the rule-sets, so a carved-in address that no rule claims (a Direct
exception inside a carved range) goes direct. Ranges that overlap a reserved range are
emitted minus the reserved part (`172.16.0.0/12 → X` never covers `172.19.0.0/30`,
`198.0.0.0/8` never covers the fake-IP range). A carved-in range that overlaps the Mac's own
LAN is legal but flagged by the UI: the interface's connected route and the TUN's split
routes then compete for those addresses, and LAN devices in the range may be unreachable
while Wayfork is on.

Changing the exclusion list changes `sing-box.json`, so adding, removing or toggling a
tunnel IP rule inside a private range restarts sing-box (< 1 s, the fake-ip cache
survives); every other IP-rule change is a hot reload.

Implementation notes (2026-08-25): `RuleSetGenerator.renderIP` and
`SingBoxConfigGenerator.routeExcludeAddresses(carving:)`; the carve uses
`IPv4Prefix.subtracting(all:)` with the TUN /30 and the active tunnel IP rules as holes, so
`10.8.0.0/24 → Work` turns `10.0.0.0/8` into 16 prefixes. Golden variant `ip-rules` passes
`sing-box check` on 1.13.19. A tunnel that is enabled but unusable (no secret) carves
nothing — its rules are not emitted either.

### Network-narrowed rules (F23)

An app or IP rule with `network` (`tcp` | `udp`, [01-data-model.md](01-data-model.md)) goes
into a third kind of file, one per exit **and** network, and only when that exit has such a
rule: `rules-t-<id>-tcp.json`, `rules-t-<id>-udp.json`, their `rules-g-<id>-…` twins and
`rules-direct-tcp.json` / `rules-direct-udp.json`. Content: the `process_path_regex` object
(F10) and the `ip_cidr` object (F11, with the same reserved-range subtraction) of that
exit's narrowed rules, each object only when non-empty —

```json
{ "version": 3, "rules": [ { "process_path_regex": ["^/Applications/Discord\\.app/"] } ] }
```

— and one route rule per file, with the network on the **route rule**, not inside the
rule-set:

```json
{ "rule_set": ["rules-direct-udp"], "network": ["udp"], "outbound": "direct" }
```

Route order (additions in bold): sniff → hijack-dns → proxy inbounds → DDR reject → openvpn
→ servers → `rules-direct` + `rules-direct-ip` → **`rules-direct-tcp`, `rules-direct-udp`**
→ block list → **narrowed tunnel files in store order, then narrowed group files (tcp
before udp per exit)** → tunnels → groups → private → final. Direct exceptions keep beating
everything (F8); among tunnels and groups a narrowed rule beats a both-networks rule for
the same app or range regardless of section order. Overlaps between *different* patterns
keep resolving by this order, as before.

Why separate files and a route-level `network`, rather than a `network` key inside the
existing rule-sets:
- **Order.** A headless `network` inside `rules-t-<id>.json` still fires at that tunnel's
  position, so `Discord, UDP → Home` would lose to `Discord → Work` whenever Work is listed
  first. Only a route rule placed earlier can win.
- **DNS.** The DNS rules reference the domain rule-sets. Narrowed files are route-only like
  the `-ip` ones and are never referenced there, so DNS is untouched. (App objects never
  match a DNS query anyway — the process is `mDNSResponder` / the service.)
- **Selectors.** The daemons' rule-set selector parsers (connection cut, Windows
  `explain`) reject unknown keys; the new files only hold `process_path_regex` and
  `ip_cidr`, which they already read. The network lives in the main config.
- **Goldens.** A store without narrowed rules produces byte-identical output: no new files,
  no new route rules.

Plan validation: the file name patterns accepted by `PlanValidator` / `RuntimePlan`
(Swift) and `validate.go` / `RuleSetID` / `planjson.go` (Go) gain `-tcp` and `-udp` next to
`-ip`; deriving the routed tunnel and group IDs strips them like `-ip`.

Carve-out: a narrowed tunnel IP rule inside the LAN ranges carves its range out of
`route_exclude_address` exactly like an unnarrowed one (F11) — otherwise the range never
enters the TUN and the rule can never fire. The other transport to that range then meets no
rule and leaves by `ip_is_private` → direct, as it would without Wayfork.

Reload: rule changes inside an existing file are a hot reload as before. Adding the first
or removing the last narrowed rule of an exit + network adds or removes a rule-set and a
route rule — `sing-box.json` changes → restart (< 1 s, fake-ip cache survives), the same
trade as a carved IP rule. Emitting all four files for every exit would avoid it at the
cost of changing every generated config and golden for a feature most stores never use.

What matches: the connection's transport. QUIC is UDP: `YouTube app, UDP only → Direct`
sends its QUIC direct and its TCP fallback wherever the app's other rule says. The
connections list (F20, Windows `connections`) already shows `tcp` / `udp` per flow.

## Tunnel groups (F16)

A group `Streaming` (id `<grp>`, members Home then Lab, policy *fastest*) adds one outbound
and is otherwise treated like a tunnel: its own rule-set file `rules-g-<grp>.json`, its own
route rule, the same fake-ip DNS rule, and — when it is the default exit — the same
`route.final` / `dns.final` shape.

```json
"outbounds": [ …,
  { "type": "selector", "tag": "g-<grp>",
    "outbounds": ["t-<home>", "t-<lab>"],
    "default": "t-<home>", "interrupt_exist_connections": false }
],
"route": {
  "rules": [ …, { "rule_set": "rules-g-<grp>", "outbound": "g-<grp>" }, … ],
  "rule_set": [ …, { "type": "local", "tag": "rules-g-<grp>", "format": "source", "path": "rules-g-<grp>.json" } ]
}
```

- **Fastest** is a `selector` steered by the daemon's prober
  ([05-daemon.md](05-daemon.md) § Group selection), not sing-box's `urltest` (which
  accepts only a single `url` and cannot fall back across probe endpoints). After every
  probe round the prober picks the live member with the lowest latency (ties broken by
  member order), only switching when another member is faster by more than 50 ms
  (hysteresis against flapping). In default mode, if live members succeeded on mixed
  endpoints (some primary, some fallback), primary-measured members are re-probed at most once
  against the fallback URL. If any live member lacks a comparable result, keep the
  current member if live, otherwise use the first live member in group order.
  `interrupt_exist_connections: false`: a connection stays on the member it started on;
  when that member dies the connection is dead anyway and the next one takes the new
  choice.
- **First live** uses the same `selector` shape (`"type": "selector", "outbounds": [...],
  "default": "<first member>", "interrupt_exist_connections": false`); the daemon points it
  at the first member whose F14 probe passes, re-evaluated after every probe round
  ([05-daemon.md](05-daemon.md) § Group selection). Decided 2026-09-15 against dropping the
  policy: a hysteresis threshold cannot express "prefer this one unless it is down" — a
  user who ordered a cheap tunnel before an expensive one wants the order, not the race.
- **Members** are emitted as today (`t-<id>` outbounds); a member that is disabled or
  lacks its secret is left out of `outbounds`. A group with no usable member is dropped
  with its rule-set and route rule, exactly like a disabled tunnel (its rules then fall to
  the default route); with one usable member the `selector` has one entry.
- **Order** in `route.rules`: tunnels first in store order, then groups in store order
  (matching the Rules page); the shadowing rule spans both.
- **DNS**: a member resolves as its kind does — an OpenVPN or WireGuard member through its
  own `domain_resolver`, a proxy member server-side — because `selector` hands the
  connection to the member with the domain intact (fake-ip + `reverse_mapping`).
  Nothing is emitted for the group itself. As the *default exit*, `dns.final` is a DoT
  server `{"type":"tls","tag":"dns-g-<grp>","server":"1.1.1.1","detour":"g-<grp>"}` —
  the group dials it through whichever member is active, which works for both member
  kinds (a `direct` member bound to its utun reaches `1.1.1.1:853` inside the tunnel).
- **Rates**: the Clash API lists `g-<grp>` and the member's `t-<id>` in a group
  connection's `chains`; the accumulator attributes such a connection to the *group*, so
  the group card shows its own traffic and a member card only the traffic its own rules
  sent (changed from the prototype caption, which said "the active member's" — the
  member's number would otherwise double-count).
- Golden variants: `group-fastest` (two members, rules under the group),
  `group-first-live`, `group-default` (the group as the default exit, DoT through it),
  `group-one-member` (one member skipped). All four emit `selector` and pass
  `sing-box check` (including with a `direct`-typed `bind_interface` member).
  The frozen F23 snapshot under `fixtures/legacy-f23/` intentionally retains historical
  `urltest` output for compatibility.

## Local proxy ports (F17)

A tunnel or group with `localProxy.isEnabled` gets one `mixed` inbound on loopback and one
route rule that sends everything from that inbound to the exit, placed **before** the
rule-sets so no domain rule, exception or the block list can redirect it:

```json
"inbounds": [ …,
  { "type": "mixed", "tag": "proxy-t-<work>", "listen": "127.0.0.1", "listen_port": 1081 },
  { "type": "mixed", "tag": "proxy-g-<grp>",  "listen": "127.0.0.1", "listen_port": 1082 }
],
"route": {
  "rules": [
    { "action": "sniff" },
    { "protocol": "dns", "action": "hijack-dns" },
    { "inbound": ["proxy-t-<work>"], "outbound": "t-<work>" },
    { "inbound": ["proxy-g-<grp>"],  "outbound": "g-<grp>" },
    …
  ]
}
```

- `mixed` speaks SOCKS5 and HTTP CONNECT on one port, no authentication (loopback only;
  LAN sharing is not in this cut — it would bind `0.0.0.0` behind the warning the feature
  text describes and is a separate approval).
- **DNS** (the F17 risk in next-features.md): a `socks5h://` or HTTP CONNECT client hands
  the *name* to the inbound, so the outbound dials by name — a proxy exit resolves
  server-side, OpenVPN through its `domain_resolver`, WireGuard via `resolve`, a group through
  the active member — nothing is looked up outside the tunnel. A `socks5://` (no `h`)
  client resolves the name itself first: that query goes to the system resolver, i.e. to
  Wayfork under F12, and matches no rule, so it is answered like every unmatched query
  (fake-ip with a default tunnel and dialled through it; `dns-direct` without one). The
  connection then arrives at the inbound as an IP or a fake IP and still leaves through
  the chosen exit. So the only leak is the *lookup* of a `socks5://` client on a setup
  without a default tunnel — the card's hint therefore shows `socks5h://`. Verified with
  the generator before M13 is final: the `mixed` inbound has no `domain_strategy` of its
  own (deprecated), so no local resolution is forced.
- The inbounds exist only while the engine runs; a flow into the port of a tunnel that is
  down fails like a routed flow does (kill-switch by construction, no fallback).
- Port collision at start (`bind: address already in use`) is reported by sing-box on
  stdout before the "started" line; the daemon maps it to `proxy.portInUse` for that
  tunnel, removes the inbound and its rule from the config it writes, and starts the rest
  — the tunnel still routes its sites, only the port is missing until the user changes it.
- Golden variants: `proxy-tunnel` (one OpenVPN tunnel with a port, the other tunnel's
  port switched off), `proxy-group`, `proxy-with-default` (a port on a tunnel that is not
  the default, rules present, to pin the rule order). All three pass `sing-box check` on
  1.13.19 (2026-09-15).

## Block list (F18)

`settings.blockList.isEnabled` adds one rule-set and two rules — a DNS rule that answers
`NXDOMAIN` for listed names and a route rule that rejects a connection whose sniffed name
is listed (a browser with its own DoH never asks Wayfork's resolver, so the DNS rule alone
would not catch it). Exceptions are folded into both as a logical `and … not`:

```json
"dns": {
  "rules": [
    { "domain": ["_dns.resolver.arpa"], "action": "reject" },
    { "rule_set": "rules-direct", "server": "dns-direct" },
    { "type": "logical", "mode": "and",
      "rules": [ { "rule_set": "block-ads" }, { "domain_suffix": [".example.com"], "domain": ["example.com"], "invert": true } ],
      "action": "predefined", "rcode": "NXDOMAIN" },
    …
  ]
},
"route": {
  "rules": [
    { "action": "sniff" },
    { "protocol": "dns", "action": "hijack-dns" },
    …,
    { "rule_set": "rules-direct", "outbound": "direct" },
    { "type": "logical", "mode": "and",
      "rules": [ { "rule_set": "block-ads" }, { "domain_suffix": [".example.com"], "domain": ["example.com"], "invert": true } ],
      "action": "reject" },
    …
  ],
  "rule_set": [ …, { "type": "local", "tag": "block-ads", "format": "binary", "path": "<bundle>/Contents/Resources/rulesets/block-ads.srs" } ]
}
```

- **Placement**: after `rules-direct` in both lists — an explicit exception the user wrote
  as a rule beats the list too, and local names are never blocked — and before every
  tunnel rule-set, so a listed name is blocked whichever tunnel a rule would send it to.
- **NXDOMAIN, not REFUSED**: `predefined` with `rcode: NXDOMAIN` (sing-box ≥ 1.11) makes
  the browser fail the lookup at once and cache the miss; `action: reject` on a DNS rule
  answers REFUSED, which some resolvers retry. The route `reject` (`method: default`)
  sends a TCP RST / ICMP unreachable, so a page's ad slot fails in milliseconds instead of
  hanging on a fake IP that goes nowhere.
- **The list** ships with the app: `scripts/fetch-blocklist.sh` downloads a pinned release
  of a domain list (URL + SHA-256 in `scripts/versions.env`, the same way binaries are
  pinned), converts it to sing-box source format (one `domain_suffix` per entry) and
  compiles it with `sing-box rule-set compile` into `Contents/Resources/rulesets/
  block-ads.srs`; the daemon references the file by the path derived from its own bundle,
  never a path from the client (trust rule 3). Source (decided 2026-09-15, lean option from
  next-features.md): the OISD *small* list — domain-only, permissively licensed, curated
  against breakage, ~40 k entries; the count and the source date land in the General hint
  from a `block-ads.json` sidecar written by the script. A daemon-side refresh job is
  **not** in this cut: sing-box's `remote` rule-set type would fetch and cache the list
  itself, but a failed download at first start blocks the engine, and a fetch job in the
  daemon is the same work L1 (rule sources) needs — it comes with L1, and the `Update
  now` link on board C6 waits for it.
- **Exceptions** (`Never block`) are validated as `suffix` patterns and emitted as
  `domain` + `domain_suffix` in the inverted half of both logical rules; an empty list
  emits plain `{ "rule_set": "block-ads", … }` rules.
- **Counting** (`Blocked N today`): rejected connections never reach the Clash API, so the
  daemon counts sing-box's own log lines (`=> reject` from the route rule, `=> predefined`
  from the DNS rule, both tagged `block-ads`), which sing-box prints at `info`. At a log
  level above `info` nothing is printed and the counter is unavailable (02-ux.md says so on
  the row). Rejected: forcing sing-box to `info` while the switch is on — the user chose
  the log level for a reason.
- Golden variants: `block-list` (switch on, two exceptions, a default tunnel),
  `block-list-no-exceptions`. Both pass `sing-box check` on 1.13.19 (verified 2026-09-15:
  `predefined` with `rcode` only and no `answer` is accepted; `sing-box check` does open
  local rule-sets, so the check tests compile a one-entry placeholder `.srs` and point
  the config at it). The list's format at the pinned commit is plain domains, one per
  line, emitted as `domain_suffix` entries (sing-box matches a suffix without a leading
  dot as the name itself and its subdomains). Licence note (2026-09-15): the OISD
  repository is GPL-3.0, not permissive as the decision note assumed; the list ships as a
  separate data file with its source, commit and licence link in `block-ads.json` —
  revisit if the licence turns out to matter for distribution.

## Tunnel latency probe (F14)

The number on every card is sing-box's own measurement of the tunnel, obtained through the
Clash API rather than by the daemon dialling anything itself: `GET
/proxies/t-<id>/delay?url=<probe>&timeout=5000` makes sing-box send one HTTP request to the
probe URL *through that outbound* and answer `{ "delay": <ms> }` or an error. One request
per connected tunnel every 10 s, sequentially, from the daemon's prober
([05-daemon.md](05-daemon.md) § Tunnel latency).

In **default mode** (`Settings.probeURL == nil`), the primary probe URL is
`https://cp.cloudflare.com/generate_204` and the automatic fallback is
`https://www.gstatic.com/generate_204` — tried only when the primary fails, with a 300 s
per-tunnel sticky TTL. In **custom mode** (`Settings.probeURL != nil`), the prober checks
only the configured HTTPS URL with no hidden fallback to Cloudflare or Google. Because the
probe URL is not embedded in `sing-box.json`, switching between default and custom updates
the prober live without restarting sing-box.

## Hot reload vs restart

| Change | Action |
|--------|--------|
| Rule added/edited/removed/reordered/toggled | rewrite `rules-*.json` → sing-box reloads local rule-sets on file change (verified on 1.13.19: ~350 ms after an atomic rename); the daemon then closes the connections the changed matchers cover ([05-daemon.md](05-daemon.md), "Connection cut on rule change") |
| Exception (Direct rule) added/edited/removed | rewrite `rules-direct.json` → same hot reload |
| IP rule (F11) | rewrite `rules-…-ip.json` → hot reload; a *tunnel* IP rule inside a private range also changes `route_exclude_address` → restart |
| Narrowed app/IP rule (F23) | rewrite `rules-…-tcp/udp.json` → hot reload; the first or last one of an exit + network adds/removes the file and its route rule → restart |
| Default tunnel set/cleared/changed | `route.final` / `dns.final` change → restart |
| Tunnel enabled/disabled, added, removed | outbounds change → `sing-box check` → restart sing-box (< 1 s) |
| Tunnel DNS changed, `discoveredDNS` updated | dns section changes → restart |
| `directDNS`, log level | restart |
| Effective resolvers or gateway changed (network switch, manual DNS edited) | `route_exclude_address` / reject rule change → restart; the daemon moves the override on its own |
| Tunnel credentials / OpenVPN config body | no sing-box change; openvpn process restarted |
| `probeURL` or group policy changed | no sing-box change; pushed live to the prober (`probeURL` change resets sticky state and failure streaks and kicks a fresh round) |
| Group created / deleted / members changed (F16) | outbounds change → restart |
| Rules under a group | rewrite `rules-g-<id>.json` → hot reload |
| Local proxy toggled or port changed (F17) | inbounds change → restart |
| Block list switch (F18) | rule-set reference and rules change → restart |
| Block list exceptions | the logical rules change → restart (they live in the main config, not in a rule-set file; a rule-set file for exceptions would make it a reload — take that route if the restart proves annoying) |

Existing fake-ip mappings survive restarts through `cache.db`. Newly added rules for domains
that clients already resolved to real IPs are still honored through sniffing (SNI/Host).
A rule-set reload does not touch established connections, though: a browser's keep-alive
HTTP/2 connection keeps its old outbound until it closes, which looked like "rules need an
app restart" (2026-08-26). Hence the connection cut after every rewrite.

## Startup verification

After `apply`, the daemon waits for sing-box to log its "started" line (or 3 s of survival)
and then verifies `utun100` exists (`if_nametoindex`) and that a public address leaves
through it (`route -n get -inet 1.1.1.1` → `interface: utun100`). `route -n get default`
is not used: `auto_route` with `route_exclude_address` installs split ranges, so the
unscoped default route still names the physical interface. The wait for the "started" line
stays: it keeps a TUN that a previous process has not finished tearing down from passing
the check for the new one.

The check itself is **not one shot** (H1, 2026-09-01): it repeats every 500 ms until it
passes or 12 s from the spawn have gone by. A fixed grace period plus a single check turns
a slow-but-healthy TUN bring-up into a failed start — which is what happened on Windows,
where the daemon killed a working sing-box and stayed down for a day. A window that runs
out is worth one more attempt: the process is killed and spawned again with the same
config, and only when the second window runs out does the engine end in
`failed("singbox.startFailed")`, with `apply` returning `singbox.startFailed` and the last
20 log lines attached. A process that exits during startup is treated the same way (one
retry). An operation waiting behind a start — a newer `apply`, a `stop` — aborts the wait
rather than queueing behind two windows, and the start returns quietly to let that
operation set the state.

`engine = failed` is where the daemon stops: recovery is the app's job (H2, see
[05-daemon.md](05-daemon.md), "Engine failure recovery").

## Rule lists (F24)

Future ordered-generation contract. This section supersedes per-exit grouping and F23
rank **only after F24 is implemented**. The shipped algorithms above remain the migration
reference. [Roadmap](../roadmap/rule-lists.md) G1 selects behavior preservation through
split migration lists (2026-11-07); root stage acceptance is still required.

### Ordered route projection

Resolve list inheritance and row overrides once against the plan input. Skip paused lists,
disabled rows and concrete exits omitted from the routed-exit set (disabled, missing,
missing secret, group with no routed members). A valid pin survives an unavailable parent
list target. Warning generation uses the same projection; a runtime-down outbound still
exists, remains selected and fails rather than leaking direct.

1. Existing `sniff`, `hijack-dns`, local-proxy inbound overrides, DDR reject, OpenVPN/xray
   process and server protections remain before user rows. Built-in local-name Direct
   rules also remain protected; the existing bootstrap rules retain platform differences.
2. Explicitly Direct-bound rows (list target Direct unless overridden, or pinned Direct)
   follow, ordered by user list index then row index. A pin to a tunnel in a Direct list
   does not enter this exception tier.
3. Existing block-list reject with its never-block exclusions.
4. Every remaining active row in user list order then row order, regardless of exit type
   or transport narrowing. First matching row wins. `network` filters at that row's
   position; no F23 global narrowed-first pass.
5. Existing `ip_is_private → direct`, then `route.final` resolved from `defaultTunnelID`.

A follow-default row is a real match in step 4, even when the resolved outbound is Direct.
It wins over a lower explicit list and stays behind blocking; changing Everything else
never elevates its priority. Pausing removes all its rows (including Direct pins), allowing
lower lists to match. Group selector choice/latency never changes row priority.

### DNS projection

DNS sees domain rows, not connecting-app or transport information. Preserve the resolver
probe answer, DDR rejection, built-in local names and direct bootstrap-host resolution.
Explicit Direct **domain** rows go to `dns-direct` before the block list. After blocking,
project remaining domain rows in the same list/row order:

- resolved Direct: `server: dns-direct` for all query types;
- resolved tunnel/group: `query_type: [A, AAAA] → fakeip`, followed by the same domain
  matcher to the existing `dns.final` for all other types, before later row matchers.

That second rule prevents a later follow-default/Direct row claiming a non-A/AAAA query
that the earlier row already owns. It preserves the existing non-A/AAAA resolver policy;
F24 adds no per-list resolver. Preserve the final default A/AAAA fake-IP catch-all when
there is a routed default exit, and the current final resolver otherwise, `ipv4_only`,
independent cache, reverse mapping and outbound-specific domain resolution. Ordered DNS
rules must choose a domain before resolving its answer; app/IP files and network filters
never enter DNS. In particular `ip_cidr` must not become a DNS answer filter. A system DNS
query cannot promise the same rule winner as the eventual application connection when
app and domain rows overlap; that is the existing process-attribution limitation.

### Files, plan consumers and reload

Emit `rules-r-<lowercase row UUID>.json` (tag without `.json`) for each active row. It
contains one headless matcher of the existing kind, with reserved-range subtraction for
IPs and existing Windows version-insensitive app matching. Each ordered route rule
references that row's tag plus its resolved outbound, with optional `network` on the
route rule. Domain-only files are eligible for DNS references. Keep `rules-direct.json`
for built-in local names only; do not union user rows by exit. Files are stable by row ID,
not list/exit name. A row with a fully subtracted IP range emits no active matcher.

The existing `RuleSetGenerator` and `SingBoxConfigGenerator` own rendering; `Store`/
`RuleValidator` own the resolved ordered projection. Do not add an independent UI route
sorter. List membership/order and target resolution must feed both route and DNS output.

Required companion changes in both platforms:

- `PlanValidator`/`RunLayout` and Go `validate.go`: allow exactly safe `rules-r-<UUID>.json`
  alongside legacy filenames, not arbitrary prefixes or paths. Keep size/path/trust checks.
- `RuntimePlan.routedTunnelIDs/routedGroupIDs` and Go `planjson.go`: derive routed exits
  from concrete `t-<UUID>`/`g-<UUID>` outbound/endpoint definitions, not row filenames.
  Empty-rule exits and groups still need probes and status; source lists stay out of Go.
  Legacy plans remain readable by upgraded helpers/services.
- Selector parsers keep the known headless domain/app/IP keys; no new inline logical
  expression language is needed. `explain` iterates ordered route references and honors
  their network; fake-IP/domain/raw-IP semantics remain as before.
- Reconcile/hash/layout tests cover added/removed row files, order/target changes, file
  rewrite and affected-connection cuts. A target/list/order change changes main config,
  so normal reconcile can restart sing-box. One list edit means one **apply**, not a
  guarantee of a file-only hot reload or zero connection disruption. Pattern edits in a
  stable row file can use existing hot reload; IP carve-outs can still change topology.

The plan JSON shape stays version 1; row filenames are a coordinated app/helper/service
capability change. Old helper/service validators reject a new plan explicitly; never
fall back to a legacy generator that changes precedence. Ship coordinated binaries and
surface the apply error rather than claiming the new plan was applied. The new helper
must accept old filenames so deployment ordering does not break old apps.

Private-range carve-outs preserve the shipped policy: active IP rows resolved to routed
concrete tunnels carve, including pins and follow-default; keep the TUN /30/fake-IP/resolver
protections. Pausing/changing a list recomputes this set; Direct rows never carve. The
current generator carves tunnel rows only, not group rows. Record that existing limitation
in compatibility tests; fixing group private-range routing is separate scope, not an
implicit F24 change. LAN warning behavior remains unchanged.

### Migration and verification

The old F23 generator orders Direct → block → narrowed exits → broad exits. Strict list
order cannot represent that with one list per exit in all stores. G1 selects split
narrowed/broad lists in that old priority order. Legacy duplicate rows move to
explicit paused Previously inactive lists, retaining source content and enabled flags;
they cannot silently become active under the new validator. This also covers disabled-first
duplicates. Shadowed rows stay in normal split buckets, where the same precedence
suppresses them after runtime availability filtering. `RuntimePlanBuilder` disables
missing-secret exits before invoking the old validator; keeping shadowed rows permits the
same fallback when the earlier exit lacks its secret. Root approved this stage-2 correction
on 2026-11-07 after inspecting the actual runtime owner. Users can enable/move archives later.
Freeze old generated output as the initial behavior reference with the same secrets and
runtime inputs; compatibility does not promise the old editor's future implicit reactivation
after user edits. Legacy non-Direct domain sets are a single A/AAAA fake-IP union; splitting
active domain rows preserves its membership. Their non-A/AAAA rules use the same legacy
`dns.final`, and migration creates no follow-default rows, so this projection preserves
legacy DNS server selection. Verify Direct/default/blocking/AAAA/TXT cases differentially.
Compare route and DNS outcomes, not config bytes or plan hashes. Separately require
stable new output and Swift/Dart byte parity, safe-plan validation, Go explain and pinned
sing-box syntax checks. Live routing/DNS acceptance remains the maintainer's stage 6.
