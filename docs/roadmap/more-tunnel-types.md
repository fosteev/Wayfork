# F13 — More tunnel types

> Status: in progress · created 2026-09-07 · stages 1–5 done; **released as 0.5.0 on
> 2026-09-08** (macOS DMG + both MSIs + the bundle on the GitHub release, all three CI runs
> green) · the two live checks below are still owed and are the only thing between this and
> "done" for the four kinds; **stage 7 (subscriptions) approved 2026-09-12** and in
> progress; stage 8 stays optional; **stage 7b (device-limited subscriptions) approved
> 2026-12-09** and in progress

## Goal

A tunnel can be anything the pinned sing-box carries natively **and the maintainer can
stand up for a live check**: a WireGuard `.conf`, and `ss://`, `trojan://`, `vmess://`
links, imported the way `vless://` is today, on both platforms, with the secrets split off
to Keychain / DPAPI and the golden fixtures shared by the Swift, Dart and Go suites. XHTTP
through a bundled Xray-core is planned here but scoped as its own follow-up (stage 8).

## Context and constraints

- **Live servers** (settled in stage 1): the maintainer runs an Xray panel (3x-ui 2.8.11,
  Xray-core v26.2.6) that can serve `wireguard`, `shadowsocks`, `trojan`, `vmess` and
  `vless` inbounds. That is the scope fence — a kind nobody can test live does not ship.
  Shadowsocks methods the panel offers are exactly AEAD + 2022-blake3, so the "reject legacy
  ciphers" rule costs nothing in practice. Hysteria2 is not an Xray protocol and left the
  plan for want of a server.
- Two kinds exist: `openVPN` (own process, own utun / adapter, `direct` outbound with
  `bind_interface`) and `vless` (native outbound, no process). Everything in this plan is
  the **VLESS model**: no process, "ready whenever sing-box runs", secrets in
  `RuntimePlanBuilder.Secrets`, one outbound tag `t-<id>`. Design reference:
  [design/04-tunnels.md](../design/04-tunnels.md) § VLESS,
  [design/03-routing.md](../design/03-routing.md) (DoT detour when the default is a
  non-OpenVPN tunnel).
- The pinned sing-box is **1.13.19** on both platforms (`scripts/versions.env`). The
  bundled macOS binary reports tags `with_gvisor,with_quic,with_wireguard,with_utls,
  with_naive_outbound,with_tailscale,with_ocm` (checked 2026-09-07 on the installed app);
  the Windows arm64 zip reports the same family (08-windows.md § S0). So WireGuard
  (userspace stack via gVisor) and uTLS need no binary change; `with_quic` is what a later
  Hysteria2/TUIC would need, and it is already there.
- **WireGuard is an *endpoint*, not an outbound, in 1.13** (legacy `wireguard` outbound
  deprecated in 1.11; migration guide maps `local_address → address`, peer fields → `peers[]`).
  **Settled by the spike (2026-09-07, see stage 3):** an endpoint tag is a first-class
  outbound tag — accepted as `route.final`, as a route rule `outbound` and as a DNS server
  `detour`; a peer given by hostname needs no `domain_resolver` on the endpoint, it falls
  back to `route.default_domain_resolver`. WireGuard stays in this plan as a native endpoint.
- **`sing-box check` validates schema only** (spike by-product, 2026-09-07): a dangling
  `outbound` / `detour` tag passes `check` with exit 0 and only fails at `run` with
  `FATAL … outbound not found` / `outbound detour not found`. So the golden-fixture
  `sing-box check` in `TrafficTests` and the check in the daemon's apply path cannot catch
  a generator that emits a tag nobody defines — worth knowing now that the generator grows
  a second tag namespace (`endpoints[]`). Optional hardening in stage 3, not a blocker.
- Branch points per kind today (all must grow one case per new kind): `Tunnel.swift`
  (`TunnelKind`), `SecretStore.swift` (`SecretKey`), `RuntimePlanBuilder.swift`,
  `SingBoxConfigGenerator.swift`, `ImportExport.swift`, `StatusText.swift`,
  `AppModel+Tunnels.swift`, `AppModel+Seed.swift`, `TunnelsSettingsView.swift`,
  `wayforkctl/main.swift`; Dart twins under `core/model/tunnel.dart`, `core/secrets/`,
  `core/plan/runtime_plan_builder.dart`, `core/singbox/sing_box_config_generator.dart`,
  `app/model/app_model_tunnels.dart`, `app/ui/add_vless_dialog.dart`, `tunnels_page.dart`,
  `tunnel_details.dart`. The Go service does not branch on tunnel kinds (sing-box config is
  opaque to it) — *(verify)* `core/validate.go` has no outbound-type whitelist.
- Store schema: `TunnelKind` decoding throws on an unknown key, so a store written by a
  build with new kinds does not load in an older build. Decision: acceptable (solo project,
  forward-only), noted in 01-data-model.md; no schema version bump.
- Fixture inputs carry secrets as per-kind maps (`vlessUUIDs`). Decision: add parallel maps
  (`wireGuardKeys`, `passwords`…) rather than restructuring `input.json` — existing goldens
  stay valid byte for byte.
- Repo convention: milestone checkboxes live in [ROADMAP.md](../ROADMAP.md) (M8) and
  [ROADMAP-windows.md](../ROADMAP-windows.md) (WM9); fine-grained progress lives here.
  Phases are strict: feature text → design notes → code.

### Scope decisions *(approved 2026-09-07)*

| Kind | Input | Secret(s) | In this plan |
|------|-------|-----------|--------------|
| WireGuard | `.conf` file / pasted INI (`[Interface]`, `[Peer]`) | private key, preshared key | yes, first |
| Shadowsocks | `ss://` SIP002 (base64 userinfo, `plugin=`) | password | yes; AEAD + 2022 methods only, `plugin` → unsupported |
| Trojan | `trojan://pw@host:port?sni&fp&alpn&type&path&host&serviceName` | password | yes; shares the VLESS TLS/transport code |
| VMess | `vmess://` base64 JSON (V2RayN) | uuid | yes; `aid>0` → unsupported |
| Subscriptions (URL → list of links, plain or base64) | URL | — | stage 7, approved 2026-09-12 |
| Hysteria2 | `hysteria2://` / `hy2://` | password, obfs password | **no** — no live server (not an Xray protocol); parser + generator are an afternoon once one exists |
| TUIC, AnyTLS, SOCKS/HTTP upstream, NaiveProxy | links / fields | password | **no** — add on request, same recipe |
| XHTTP via Xray-core | `vless://…type=xhttp` | uuid | stage 8, separate approval |
| IKEv2 / L2TP / other per-process VPNs | — | — | **no** (own process + system NE; out of the architecture) |

## Stages

### 1. Feature entry and approval

Turn ROADMAP L3 into a feature with the table above and get it approved before any design
text.

- [x] Rewrite [ROADMAP.md](../ROADMAP.md) § L3 as **F13. More tunnel types** (scope table,
      the VLESS-model constraint, XHTTP kept as its own bullet) and add skeleton milestones
      M8 / WM9 pointing at this file; mirror F13 in ROADMAP-windows.md § Phase W1. Done
      2026-09-07: L3 left as a one-line pointer so L4–L7 keep their numbers, F13 sits after
      F12 with the scope table, M8 in Phase 3 and WM9 in Phase W3.
- [x] Maintainer confirms the kind list, the order and the exclusions. Answered 2026-09-07:
      **the list is whatever the Xray panel can serve, so that every kind can be tested**;
      the order is the implementer's call.
- [x] Maintainer answers: which of these does he have a real server for? A 3x-ui 2.8.11 /
      Xray-core v26.2.6 panel that creates `wireguard`, `shadowsocks`, `trojan`, `vmess`
      (and `vless`) inbounds — four of the five proposed kinds. Hysteria2 has no server and
      is dropped. Panel address and credentials stay out of the repo (CLAUDE.md § Secrets);
      the maintainer creates the test inbounds, or is asked before anything is created for him.

**Done when:** the maintainer says so, in as many words; this banner flips to "in progress".

### 2. Design notes

Record every mapping before code, one section per kind in 04-tunnels.md, so the Dart port
can be written from the doc alone.

- [x] 04-tunnels.md: retitled to "Tunnels"; a shape table up front, per-kind sections
      (grammar → meta → JSON → validation) for WireGuard, Shadowsocks, Trojan and VMess, a
      "Shared TLS and transport" section for the refactor, and a closing section recording
      what the pinned sing-box actually accepts. Two design answers that only came out of
      probing 1.13.19 directly:
      · **the endpoint's `domain_resolver` also resolves the peer's own hostname**, so it
        may be `dns-t-<id>` only when every peer is a literal IP — otherwise sing-box dies
        at start with `WireGuard is not ready yet`. The generator therefore prefers
        `Input.resolvedServerAddresses` (extended to WireGuard peers) and falls back to
        `"dns-direct"` with the hostname; peer hostnames also join the existing
        "server hosts → dns-direct" DNS rule so the app's own `getaddrinfo` sees a real
        address under the F12 override.
      · sing-box validates a WireGuard endpoint far less than assumed (no `address`, no
        peers, a peer without a port all "start"), so the parser is the gate.
- [x] 03-routing.md: new "DNS per tunnel kind (F13)" section — the split is not per kind
      but per *who resolves the destination name*: OpenVPN and WireGuard resolve locally and
      get `dns-t-<id>` plus a `domain_resolver`; the proxy kinds resolve server-side and get
      nothing per tunnel, only the DoT server when they are the default. The F8 bullet that
      said "for a VLESS default" now names all four proxy kinds.
- [x] 01-data-model.md: four new `TunnelKind` cases with their metas (`WireGuardMeta` +
      `WireGuardPeer`, `ShadowsocksMeta`, `TrojanMeta`, `VMessMeta`), three new Keychain
      accounts (`privateKey`, `presharedKey`, `password`; `uuid` reused for VMess — one
      account per secret *kind*, not per tunnel kind, so `SecretKey.all(for:)` stays
      kind-agnostic), the export-document note, and the forward-only decision with its
      escape hatch.
- [x] 02-ux.md: the **+ Add** menu (Import OpenVPN Config… / Add WireGuard… / Add from
      link…), the generalized link sheet with scheme detection and its Replace mode, the
      WireGuard sheet, a per-kind table of row summaries and expanded fields, the badges
      (`allowInsecure` extended to Trojan/VMess, the new `AllowedIPs` one), and three new
      error-catalogue codes (`import.link.invalid`, `import.link.unsupported`,
      `import.wireguard.invalid`).
- [x] 08-windows.md: "More tunnel types (WM9, F13)" — deltas only (the mappings live in
      04-tunnels.md): the Go service unchanged, wintun not involved, DPAPI key names, the
      Dart core files, the Flutter dialogs, `.conf` in the picker. The
      `core/validate.go` whitelist question stays marked *(verify)* — it is a five-minute
      check at the start of stage 5, not a design unknown.
- [x] fixtures/README.md rows for `links/<scheme>.json` and `wireguard/*.conf`, the three
      new `singbox/*` variants, the per-kind secret maps in `input.json`, and why the
      WireGuard / SS-2022 keys are real base64 rather than `<KEY>` placeholders.

**Done when:** the notes exist with no open *(verify)* marker except the endpoint one,
which stage 3 closes first. **Done 2026-09-07.** The endpoint marker is closed; what is
left open is deliberately elsewhere: `core/validate.go` *(verify)* in stage 5, and one
finding parked as *(open)* in 04-tunnels.md — 1.13.19 accepts REALITY over `ws`/`grpc`,
which the VLESS import has rejected since M1. Relaxing it is an F1 change with its own live
check, not something to slip in with F13.

### 3. Core, macOS: parsers, model, generator, fixtures

Pure WayforkCore work, protocol by protocol, each landing with its fixtures. Start with the
riskiest unknown.

- [x] Spike *(done 2026-09-07, pulled ahead of stage 2 — the WireGuard design sections
      depend on its answer)*: hand-wrote an `endpoints[]` WireGuard entry into a copy of the
      `default-vless` golden, referenced as `route.final`, as a rule `outbound` and as a DNS
      `detour`. **`sing-box check` turned out to prove nothing** — it accepts a `final` tag
      that no outbound defines (exit 0), so the spike was redone with `sing-box run` on a
      TUN-less config (one `mixed` inbound on loopback) plus two negative controls:
      · endpoint as `final`/`outbound`, peer by IP → started;
      · same with the peer given as a hostname and no `domain_resolver` on the endpoint →
        started, name resolved through `route.default_domain_resolver`;
      · bogus `route.final` → `FATAL start service: default outbound not found`;
      · bogus DNS `detour` → `FATAL start service: start dns/udp[…]: outbound detour not found`.
      Conclusion: **an endpoint tag is a first-class outbound tag**; WireGuard stays native.
      Recorded in 04-tunnels.md (stage 2).
- [x] Hardening, done first instead of last (2026-09-07): `everyReferencedTagIsDefined`
      in `SingBoxGeneratorTests` walks every golden variant and asserts that each
      `route.final` / rule `outbound` / DNS `detour` exists among `outbounds[]` +
      `endpoints[]`, each `dns.rules[].server` and `dns.final` among the DNS servers, and
      each `rule_set` reference among the declared rule-sets. It is what `sing-box check`
      cannot do, and it guards the WireGuard work that follows rather than arriving after
      it. Green on all ten existing variants.
- [x] Refactor (2026-09-07): `tlsBlock(...)` and `transportBlock(...)` extracted from
      `vlessOutbound`; `VLESSSecurity` → `TLSSecurity` and `VLESSTransport` →
      `ProxyTransport` (JSON-neutral: neither name appears in `store.json`, so no migration
      and no fixture churn — confirmed, goldens byte-identical before and after). Only two
      source files referenced the old names.
- [x] **WireGuard, whole kind (2026-09-07)** — model (`WireGuardMeta`, `WireGuardPeer`,
      `TunnelKind.wireGuard`), `SecretKey.privateKey` / `.presharedKey`,
      `WireGuardConfParser` (INI, comments, case-insensitive keys, IPv4-only filtering,
      bare address → `/32`), the `endpoints[]` builder with both `domain_resolver`
      branches, `resolver(for:)` shared with OpenVPN, `dns.final` for a WireGuard default,
      peer hostnames in the "→ dns-direct" DNS rule, `RuntimePlanBuilder` secrets,
      `HostResolver.serverHosts`, `ImportExport`, `StatusText`, `wayforkctl`. Fixtures:
      `fixtures/wireguard/` (4 accepted + 6 rejected) and the golden variants
      `singbox/wireguard` (peer by IP) and `singbox/default-wireguard` (peer by name, the
      `dns-direct` fallback). Delegated to codex, reviewed here; 133 tests green, existing
      goldens byte-identical.
      · Review fix: the parser accepted `AllowedIPs = 10.0.0.5` without a prefix, which
        sing-box refuses outright (`decode config`) — the import would have succeeded and
        the engine then failed to start. Normalized to `/32` like `Address`, covered in the
        `split` fixture.
      · Verification beyond the suite: both new goldens were run through `sing-box run`
        with the TUN inbound swapped for a loopback `mixed` one — both start, which is what
        `check` cannot tell you.
      · The plan's open question "confirm nothing else consumes `hosts`" is answered:
        WireGuard peers join only the DNS rule, never `serverRouteRule` — sing-box dials its
        peers through its own dialer, which never passes through route rules.
- [x] **Shadowsocks, Trojan and VMess (2026-09-07)** — delegated as one batch (they share
      the parser file and the golden), reviewed here. `ProxyLinkParser` dispatches on the
      scheme and keeps `vless://` with `VLESSURIParser`; `SecretKey.password` for SS and
      Trojan, the existing `.uuid` for VMess; three outbound builders on the shared
      `tlsBlock`/`transportBlock`; fixtures `fixtures/links/{ss,trojan,vmess}.json`
      (5 accepted + 4–5 rejected each) and the golden `singbox/proxy-links` with one tunnel
      of each kind. 144 tests green, existing goldens untouched, the app still builds.
      · Still owed by stage 4: link *builders* (`uri(meta:secret:name:)`) for the Copy
        button — the parsers only read. VLESS already has one to copy the shape from.
- [x] `wayforkctl plan --link <uri>` (any scheme; `--vless` kept as an alias) and
      `--wireguard <file>`, done here rather than delegated — it is the only way to exercise
      a kind end to end before the UI exists, and it is what surfaced the fake-IP bug below.

- [x] Review fix, found by running `wayforkctl` under the live Wayfork: `HostResolver`
      returned a **fake IP** for the WireGuard peer's hostname, and the generator pinned it
      as the peer address — a tunnel that dials the TUN in circles. Under the F12 override
      every lookup goes through Wayfork, which answers with a fake IP for any name the
      *currently applied* config does not route to `dns-direct`; on the first apply after a
      tunnel is added, that is the new peer itself. `resolveIPv4` now drops answers inside
      the fake-IP range, as the Dart twin has done since August — a cross-client divergence
      nobody had noticed because only WireGuard pins a resolved address into the config.
      Side effect: `openVPNServersAlwaysGoDirectByNameAndAddress`, documented since M7 as
      "fails falsely under a live Wayfork", passes now — the fake-IP answer was exactly what
      it was tripping over. The stale caveat is removed from dead-udp-suggestions.md.

**Done when:** `xcodebuild test -scheme WayforkCore-Package -destination 'platform=macOS'`
from `macos/WayforkCore` is green, goldens reviewed, `swift-format lint` clean.
**Done 2026-09-07:** 144 + 80 tests, no failures at all (see the fake-IP fix above); the
three new goldens were additionally started under a real `sing-box run` with the TUN
inbound swapped for a loopback inbound, which is the only way to prove the tag references
and the WireGuard peer resolution actually work.

### 4. App, macOS

- [x] `TunnelsSettingsView`: **Add** menu → Import OpenVPN Config…, Add WireGuard…, Add from
      link…; drop target accepts `.conf` next to `.ovpn`; seed importer takes `.conf` and
      every link scheme.
- [x] `AddLinkSheet` (renamed from `AddVLESSSheet`): scheme detection, per-kind parse
      errors, replace mode that refuses a link of another kind; `AddWireGuardSheet`: file
      picker or paste area, live preview, `AllowedIPs` warning.
- [x] `AppModel+Tunnels`: `addLink`/`replaceLink`, `addWireGuard`/`replaceWireGuardConfig`
      (which keeps the user's DNS choice across a config replace), `linkURI`/`maskedLinkURI`
      for every link kind, `setDNS` extended to WireGuard, `importWireGuard(from:)`.
      Core got the missing half: `ProxyLinkParser.uri(...)` builders for ss/trojan/vmess
      with a round-trip test over every accepted fixture.
- [x] Tunnel card: per-kind rows (link + Copy for the four link kinds; Peer / Address / DNS
      / MTU / Replace Config… for WireGuard), the `AllowedIPs` warning line.
- [x] Daemon: nothing needed, as expected — no process, no interface; the kinds never reach
      it. Confirmed by reading `Supervisor`/`RuntimePlan`: a plan with only native tunnels
      carries an empty `openVPN` list, which is already the VLESS case.
- [x] Review fixes: the replace-link guard compared the *badge text* of the two kinds, so a
      renamed label would have silently allowed a Trojan link to overwrite a VMess tunnel —
      now a structural case match; the `AllowedIPs` warning was yellow where the rest of the
      app uses orange.

**Done when:** the app builds (`xcodebuild -project macos/Wayfork.xcodeproj -scheme
Wayfork -configuration Debug -derivedDataPath build/DerivedData build`), `swift-format
lint --recursive` clean, a dev-apply plan with one tunnel of each kind passes
`sing-box check`. Build only — the live Wayfork is installed by the maintainer.
**Done 2026-09-07:** build succeeded, lint clean, 145 + 80 tests green; the plan check was
done through `wayforkctl plan --wireguard … --link …`, whose config both `sing-box check`
and a real `sing-box run` accept. What no build can cover — that the sheets look right and
that a real server answers — is the maintainer's stage-6 check.

### 5. Windows mirror

Same shape in Dart, replaying the shared fixtures; the Go service is untouched unless the
verify in Context fails.

- [x] `core/model/tunnel.dart`: kinds + metas, JSON one-key envelope identical to Swift;
      `VLESSSecurity`/`VLESSTransport*` renamed to `TlsSecurity`/`ProxyTransport*` across
      lib and test (codex had left compatibility typedefs behind — removed, one name per
      type, as on the Swift side).
- [x] `core/wireguard/` INI parser and `core/links/` link parser, with tests replaying
      `fixtures/wireguard/*` and `fixtures/links/*.json` — every accepted fixture parses to
      the byte-identical result and every rejected one throws the recorded message.
- [x] `core/secrets`: `privateKey` / `presharedKey` / `password` (the accounts test now
      asserts it lists *every* `SecretKind`, since that list drives the orphan sweep);
      `runtime_plan_builder.dart` secret maps; `sing_box_config_generator.dart` builders and
      the `endpoints[]` array — **the golden replay matches all thirteen variants byte for
      byte**, which is the real proof the two clients agree; `export_document.dart`;
      `status_text.dart` and `import_export.dart` extended for the new kinds.
- [x] Flutter: **Add** flyout with *Add WireGuard…* and *Add from link…*;
      `add_vless_dialog.dart` → `add_link_dialog.dart` with scheme detection and a per-kind
      preview; new `add_wireguard_dialog.dart` (picker or paste, live preview, the
      `AllowedIPs` warning); `tunnel_details.dart` split into `LinkDetail` and
      `WireGuardDetail`; the DNS radio/field extracted into a shared `TunnelDnsEditor` used
      by both kinds that own a resolver, rather than duplicated; `.conf` accepted by the
      drop path; widget tests for the link preview, a per-kind parse error and the
      `AllowedIPs` warning, plus model tests for WireGuard add and the wrong-kind replace
      guard. Codex ran out of quota after the core half, so all of this was done by hand.
- [x] Go: untouched and green (`go test ./...`, `GOOS=windows go build ./...`). The
      *(verify)* is closed: `core/validate.go` has no outbound-type whitelist, so
      `endpoints[]` passes through it unnoticed — the config really is opaque to the service.

**Done when:** `dart format` + `dart analyze --fatal-infos` + `flutter test` green in
`windows/app`; `gofmt` + `go vet` + `go test ./...` green in
`windows/service`; the new goldens match on all three suites.
**Done 2026-09-07:** 338 Dart tests, analyze clean, Go untouched and green; the golden
replay matches all thirteen `singbox/*` variants byte for byte, which is the actual proof
that the Swift and Dart generators agree about `endpoints[]` and the three new outbounds.

### 6. Ship

- [x] CHANGELOG § Unreleased (Added / Changed / Fixed, including the fake-IP resolver fix);
      README — the badge row, the one-line pitch, the Features bullet and the Tunnels
      section now name every kind and what is refused at import. M8 / WM9 are ticked except
      for their manual checks, which are the two below.
> The release went out before these checks, on the maintainer's call. Nothing here is
> unverified in the sense of untested — the parsers, the generator and the goldens are
> covered on both clients and every new config starts under a real `sing-box run` — but no
> byte of traffic has yet crossed a real WireGuard, Shadowsocks, Trojan or VMess server
> through Wayfork. That is what these two checks are for.

- [ ] Live check, macOS (maintainer): one inbound of each kind on the Xray panel
      (wireguard, shadowsocks, trojan, vmess), imported into Wayfork; a domain rule through
      each carries traffic; **WireGuard as default** resolves DNS through the endpoint (no
      leak: `dig` from the Mac shows the tunnel's resolver path) and survives a network
      change; H3's ⚠ stays quiet on all four (UDP actually flows).
- [ ] Live check, Windows (`ssh wf-pc`): same set, plus MSI upgrade keeps the old tunnels
      loading (store forward-only, but old → new must work).

**Done when:** both checks observed by the maintainer; banner flips to "done".

### 7. Subscriptions *(approved 2026-09-12)*

Trigger: a real subscription (an Azure API Management URL whose body is one plain
`vless://…reality…` line, no base64) — the protocol was already supported, only the
delivery was not. Feature text in [ROADMAP.md](../ROADMAP.md) § F13; design in
[design/04-tunnels.md](../design/04-tunnels.md) § Subscriptions and
[design/02-ux.md](../design/02-ux.md) (the sheet); Windows delta in
[design/08-windows.md](../design/08-windows.md).

Decisions:
- **Same sheet, not a new menu item.** *Add from link…* already tells schemes apart; an
  `https://` URL is one more thing it recognises. Nothing is fetched until the user asks
  (**Fetch** button / Enter), so typing a URL never fires requests per keystroke.
- **The URL is a bearer token.** It is never stored, never logged (the log line names the
  host only) and never appears in diagnostics; there is nothing to sanitise because
  nothing is kept. Consequently: one-shot import, no auto-refresh, no "update" button —
  refresh belongs with L4 health, and would need a stored URL first.
- **Body decoding is a pure function** (`SubscriptionDecoder`, Dart twin) shared through
  a fixture: plain lines with supported schemes win; otherwise the whole body is tried as
  base64 (standard or URL-safe, padding optional, whitespace ignored); anything else
  ("looks like YAML / JSON / HTML") is refused with a reason. Lines that fail
  `ProxyLinkParser` (unknown scheme such as `hysteria2://`, invalid, unsupported) are
  reported per line, not fatal — a list with one bad server still imports the others.
- **Fetch policy**: `https://` only (`http://` refused — the body carries every secret of
  every server); redirects followed; 15 s timeout; body capped at 1 MiB; `User-Agent:
  Wayfork/<version>` and `Accept: text/plain` — the common subscription converters return
  Clash YAML for a Clash UA and raw links for everything else, so a neutral UA is the
  right one. Fetched by the app, not the daemon/service — the request needs no privilege.
- **Checklist rules**: parsed servers pre-checked; a server whose meta equals an existing
  tunnel's is shown unchecked as *already added*; the count of checked rows may not exceed
  the free slots (`Tunnel.maxSlots`), the Add button says how many it will add. Names go
  through `uniqueName` like a single link. Replace-link mode refuses a URL ("paste a
  single link").

- [x] Design notes (04-tunnels.md § Subscriptions, 02-ux.md sheet paragraph, 08-windows.md
      delta, fixtures/README.md row). Done 2026-09-12.
- [x] Core (Swift): `SubscriptionDecoder.decode(_:) -> [SubscriptionEntry]` (`.link` with
      its line and uri, or `.skipped(line:reason:)`); `SubscriptionFetcher` (URLSession, the
      policy above); `ProxyLink.tunnelKind/name/server/port` made public for the sheets;
      `Store.nextFreeSlot(excluding:)` / `freeSlotCount`; fixture
      `fixtures/links/subscription.json` (ten cases) written by `SubscriptionDecoderTests`.
      Done 2026-09-12, 229 core tests green.
- [x] App (macOS): `AddLinkSheet` recognises `http(s)://`, shows **Fetch**, then the
      checklist; `AppModel.addLinks(_:from:)` adds the checked ones in one store update with
      batch-aware `uniqueName(_:taken:)`; log line "added N tunnels from <host>". Done
      2026-09-12, app builds; the sheet itself is checked by the maintainer (below).
- [x] Core (Dart): `core/links/subscription_decoder.dart` replaying the fixture;
      `subscription_fetcher.dart` on `dart:io` `HttpClient` (no new dependency);
      `ProxyLinkInfo` extension moved out of the model into the parser. Done 2026-09-12.
- [x] App (Flutter): `add_link_dialog.dart` with the same Fetch → checklist flow, returning
      `AddLinkOutcome` (`AddLinkSingle` / `AddLinkSubscription`; `showReplaceLinkDialog` for
      the replace path); `AppModel.addLinks`; four widget tests with an injected fetch. Done
      2026-09-12, 345 tests green, analyze clean.
- [x] Docs: CHANGELOG § Unreleased, README Tunnels section; M8 / WM9 lines ticked. Done
      2026-09-12.
- [ ] Live check (maintainer): the PaperVPN subscription (plain body, one REALITY server)
      through the macOS sheet and, when convenient, on `ssh wf-pc`; a base64 subscription
      with mixed kinds if one is at hand.

**Done when:** the PaperVPN-style plain body and a base64 body with mixed kinds each add
their servers on both platforms, with masked links and a per-line reason for what was
skipped; the fixture covers plain, base64 standard, base64 URL-safe unpadded, mixed
good/bad lines, an empty body and a non-list body.

### 7b. Device-limited subscriptions *(added and approved 2026-12-09)*

Trigger: the maintainer's own subscription, on a Remnawave panel with the HWID device limit
on. Fetched with any User-Agent and no `x-hwid`, it returns `200` and six base64
`vless://…@0.0.0.0:1` lines whose names say "device not supported, the client sent no
device ID, use Happ or INCY", with `x-hwid-not-supported: true` in the response headers.
Stage 7 would offer those six lines as tunnels. Feature text in [ROADMAP.md](../ROADMAP.md)
§ F13; design in [design/04-tunnels.md](../design/04-tunnels.md) § Device ID and provider
notices, [design/02-ux.md](../design/02-ux.md) (sheet paragraph, error catalogue) and
[design/08-windows.md](../design/08-windows.md).

Decisions:
- **Send the standard device headers, not a borrowed identity.** `x-hwid`, `x-device-os`,
  `x-ver-os`, `x-device-model` — the set Happ introduced and Remnawave documents — on every
  subscription fetch. The User-Agent stays `Wayfork/<version>`. Whether this provider then
  serves the list to a non-Happ UA is the live check below; if it does not, that is the
  provider's policy, and the sheet shows its notice.
- **One device ID per provider, derived, never stored.** SHA-256 of a fixed label, the
  machine ID (`IOPlatformUUID` / `MachineGuid`) and the subscription host, cut to 32 hex
  characters. Stable across reinstalls (no extra device slot), unrelated between
  providers, and the raw machine ID never leaves the computer. No opt-out setting: a
  device-limited provider serves nothing without it, the rest ignore it.
- **Placeholder servers are notices.** A link to `0.0.0.0`, `::`, `127.0.0.0/8` or `::1`
  cannot carry traffic; the decoder returns it as `.notice` with the link's name as text,
  and the sheet shows it as the provider's message — never as a checkable server.
- **The panel's own verdict wins.** `x-hwid-max-devices-reached` → device-limit error;
  `x-hwid-not-supported` → device-refused error with the notices; profile headers
  (`announce`, `profile-title`, `subscription-userinfo`) are ignored.

- [x] Design notes (04-tunnels.md § Device ID and provider notices, 02-ux.md sheet
      paragraph + three `subscription.*` catalogue rows, 08-windows.md delta). Done
      2026-12-09.
- [x] Approval (maintainer). 2026-12-09.
- [x] Core (Swift): `SubscriptionDeviceID.derive(machineID:host:)`, `DeviceFacts`
      (IOKit `IOPlatformUUID`, `hw.model`, OS version), the four request headers and
      `SubscriptionResponse` / `DeviceLimitStatus` in `SubscriptionFetcher`,
      `SubscriptionEntry.notice` and decode step 6; fixtures `links/device-id.json` (new) and
      `links/subscription.json` (`notices` everywhere, two new cases); `fixtures/README.md`
      rows. Done 2026-12-09, 238 core tests green.
- [x] App (macOS): the caption under Fetch, notice rows in the checklist, the three
      `subscription.*` errors in `AddLinkSheet`; log warning when no machine ID. Done
      2026-12-09, app builds.
- [x] Core (Dart): the twins of the derivation and the notice rule replaying both fixtures;
      `SubscriptionResponse` in `subscription_fetcher.dart`. Done 2026-12-09.
- [x] App (Flutter): `WindowsDeviceFacts` (registry reads), notices and errors in
      `add_link_dialog.dart`, widget tests with an injected fetch returning each `DeviceLimitStatus`. Done
      2026-12-09, 397 tests green, analyze clean (Flutter 3.44.3).
- [x] Docs: CHANGELOG § Unreleased, README Tunnels section. Done 2026-12-09.
- [ ] Live check (maintainer; registers one device on the subscription): the Remnawave
      subscription returns real servers in the macOS sheet; the device shows up in the
      provider's device list with the macOS model; a second fetch does not add another.
      Then the same on `ssh wf-pc`. *(2026-12-09: macOS reported working by the
      maintainer — the sheet lists the real servers; Windows still owed.)*

**Done when:** the live check passes on both platforms, or the provider is shown to refuse
non-Happ clients — then the sheet shows the provider's notice instead of six fake tunnels,
and that is recorded here.

### 8. XHTTP via bundled Xray-core *(separate approval; gets its own roadmap file)*

> Approved 2026-10-30 and moved to [xhttp-xray.md](xhttp-xray.md); the list below is the
> original sketch, kept for history.

Kept here so the shape is not lost; it is the OpenVPN process model with a port instead of
a utun, described in ROADMAP L3. When approved, create `docs/roadmap/xhttp-xray.md` and
move these steps there.

- [ ] Pin `xray` in `versions.env` (macOS arm64/x86_64, Windows amd64/arm64), fetch/embed/
      sign as `com.wayfork.bin.xray`; `BinaryValidator` requirement.
- [ ] `XrayRuntime` in the plan (config JSON with a loopback SOCKS5 inbound on a port from a
      reserved range, XHTTP outbound); daemon `XraySession` modelled on `OpenVPNSession`
      (supervision, backoff, log tail); Go/Windows twin under the job object.
- [ ] Generator: `socks` outbound `t-<id>` → `127.0.0.1:<port>`, `process_path` direct rule
      for `xray`, DNS detour through the socks outbound; parser accepts `type=xhttp`
      (`path`, `host`, `mode`).
- [ ] UDP: check whether xray's SOCKS inbound does UDP ASSOCIATE well enough for H3 not to
      flag every XHTTP tunnel; if not, mark the tunnel TCP-only in the UI.

## Risks and open questions

- **Endpoint as outbound/detour** — the whole WireGuard stage hangs on it. Closed by the
  stage-3 spike within an hour; the fallback (per-process `wireguard-go`) is a different
  plan and not worth pre-designing.
- **WireGuard through gVisor**: userspace stack, MTU 1408 default vs. `MTU=` in the conf;
  throughput lower than a kernel tunnel. Acceptable for split-tunnel use; note in the docs.
  Peer given by hostname resolves through `route.default_domain_resolver` with no
  `domain_resolver` on the endpoint (spike, 2026-09-07).
- **`vmess://` has no standard**: the V2RayN base64-JSON form is the de-facto one; other
  forms (Shadowrocket) are rejected with a clear reason, not guessed.
- **Shadowsocks legacy ciphers / plugins**: refused at import (`import.link.unsupported`),
  matching the VLESS precedent of rejecting what sing-box would misroute or silently degrade.
- **Store forward-only**: an older build fails to load a store with a new kind. Solo
  project, accepted; if it bites, the fix is decoding unknown kinds into a disabled
  placeholder — one afternoon, not a schema version.
- **Live servers**: closed in stage 1 — the Xray panel covers all four kinds. The residual
  risk is that Xray's WireGuard inbound is Xray's own userspace implementation, so its conf
  carries no pushed `DNS =` and no server-side `AllowedIPs`: those come from whatever we
  write. Good enough to exercise the parser and the endpoint, and it is the only WireGuard
  server available; a kernel `wg` peer may behave differently on MTU.
- **`sing-box check` is not a tag checker** (spike): the apply path's config validation
  cannot catch a dangling `outbound`/`detour`. Mitigated by the optional golden-test
  assertion in stage 3 and, at runtime, by H1/H2 (a start that fails is retried and shown).

## Working order

Strictly 1 → 2 → 3 → 4 → 5 → 6 (phase gates); 7 and 8 only after 6 and only on request.
The one deliberate departure: **the endpoint spike ran before stage 2**, because every
WireGuard sentence in the design notes depends on its answer and the fallback would have
been a different plan altogether. It produced no shipped code — a throwaway config and a
`sing-box run` — so the Features → Design → Implementation gate stands.

Inside 3, after the TLS/transport refactor, kinds in the order **WireGuard → Shadowsocks →
Trojan → VMess** (implementer's call, approved 2026-09-07):

- WireGuard first — it is the only kind that changes the *shape* of the generator (a second
  tag namespace in `endpoints[]`, an INI parser instead of a URL parser, a DNS server
  detoured through the endpoint). Better to land that structure before three ordinary
  outbounds sit on top of it.
- Shadowsocks second — the simplest outbound there is (server, port, method, password, no
  TLS, no transport), so it validates the whole new-kind plumbing (model → secret key →
  parser → generator → fixtures → plan builder) with the fewest moving parts.
- Trojan third — the first consumer of the refactored TLS/transport helper; if the refactor
  was wrong, this is where it shows, with the VLESS goldens still there to compare against.
- VMess last — same helper, but the fiddliest input (base64 JSON with de-facto field names
  and numeric/string ambiguity), and nothing else depends on it.

Each kind is a self-contained commit (model + parser + generator + fixtures) so the Dart
mirror in 5 can follow kind by kind rather than waiting for all of 3. Stages 4 and 5 are
independent; stage 5 depends only on the fixtures from 3. The parser/generator work has a
crisp fixture-driven definition of done and is a good candidate for delegation; the design
notes, the refactor and the review stay here.
