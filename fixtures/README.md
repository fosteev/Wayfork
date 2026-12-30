# Shared test fixtures

Inputs and golden outputs used by the Swift tests (`macos/WayforkCore/Tests`), the Dart
tests (`windows/app`) and the Go tests (`windows/service`). Every client must
produce or accept exactly what is recorded here; a change to a golden file is a deliberate,
reviewed change to the product.

| Path | What | Producer / consumers |
|------|------|----------------------|
| `singbox/<variant>/input.json` | Generator input: `store` (the `store.json` v4 document), the per-kind secret maps (`vlessUUIDs`, and from F13 `wireGuardKeys`, `passwords`, `vmessUUIDs`), `openVPNBinaryPath`, `resolvedServerAddresses`, `systemDNSServers`, `networkResolvers` | Written by `SingBoxGeneratorTests.generatedConfigMatchesGoldenFiles` in update mode; replayed by the Dart generator tests; the Go plan/validator tests read `two-tunnels` and its rule-sets |
| `singbox/<variant>/sing-box.json`, `rules-*.json` | Expected `sing-box.json` and rule-set files for that input, byte for byte | Same test, plus `sing-box check` runs on macOS (`TrafficTests`) and Windows |
| `ovpn/*.ovpn`, `*.expected.ovpn` | OpenVPN profile importer samples (placeholder keys only) | `OpenVPNConfigParserTests`, Dart parser tests |
| `vless/links.json` | VLESS links every client accepts (with the parse result) or rejects | `VLESSURIParserTests`, Dart parser tests |
| `links/<scheme>.json` | F13: `ss`, `trojan`, `vmess` links every client accepts (expected meta + secret) or rejects (with the reason), one file per scheme so a new kind is a new file rather than a churned golden | `ProxyLinkParserTests`, Dart parser tests |
| `links/subscription.json` | F13 stage 7: subscription bodies (plain, base64, comments, non-lists) with the links every client extracts, the lines it skips and why, the provider notices (stage 7b: placeholder `0.0.0.0` / loopback servers), or the error | `SubscriptionDecoderTests`, Dart decoder tests |
| `links/device-id.json` | F13 stage 7b: the `x-hwid` every client derives from a machine ID and a subscription host (made-up machine IDs only) | `SubscriptionDecoderTests`, Dart decoder tests |
| `wireguard/*.conf`, `*.expected.json` | F13: WireGuard profile importer samples — placeholder keys only, one per shape (full tunnel, split `AllowedIPs`, preshared key, multiple peers, the invalid ones) | `WireGuardConfParserTests`, Dart parser tests |
| `vless/xhttp-links.json` | XHTTP stage 2: `type=xhttp` VLESS links accepted (with the parse result) or rejected (with the reason), same shape as `links.json`. Swift-only until the Windows twin (stage W): `links.json` is shared with Dart and Go, so these cases are kept apart | `VLESSURIParserTests` |
| `xray/<variant>/{input.json, sing-box.json, xray-<id>.json}` | XHTTP stage 3: a plan built from `input.json` — the `sing-box.json` with the `socks` outbound to a loopback xray port, and the config of each `xray` process. Swift-only until the Windows twin (stage W): Dart and Go do not enumerate this directory, and `fixtures/singbox/` must not gain XHTTP variants | `XHTTPPlanTests` (golden comparison, plus `xray run -test` and `sing-box check` on the pinned binaries) |
| `clash/connections.json` | A `GET /connections` sample from sing-box's Clash API | `TrafficTests`, `RuleSetSelectorsTests`, Go traffic tests |
| `clash/block-events.jsonl` | Synthetic `GET /logs?level=debug` events in sing-box 1.14.9 format, including DNS and route matches with and without exceptions | Swift and Go block counter tests |
| `logs/sing-box-1.13.19.log` | Raw stdout lines of the pinned sing-box at `log.level: info` (timestamped, connection ids ANSI-coloured as printed), anonymised from a live run on 2026-09-19: a direct TCP connection, a tunnel TCP connection that times out, one that succeeds with the repeated outbound line, a UDP flow, a refused direct connection, DNS lines. The shapes F19/F20 parse | `FailedConnectionsTests`, `SingBoxLogTests`, Go `failed` tests |
| `wayforkctl/catalog.json` | F25 machine-readable operation catalog (`FC-001`..`FC-135`) matching `docs/roadmap/wayforkctl-operations.md` and embedded in `ControlCatalogJSON.swift` | `ControlCatalog`, Swift contract tests, future Go CLI parity |
| `wayforkctl/capabilities/mixed-versions.json` | F25 mixed-version negotiation and refusal vectors (new/old CLI, old/new app, helper mismatch, stale PATH binary, app not running, unsupported write modifiers) | `ControlCapabilities` / AssistantContract tests |

Regenerating the recorded results after an intentional change:

```sh
WAYFORK_UPDATE_GOLDEN=1 swift test --package-path macos/WayforkCore
```

then review the diff. F24 emits one `rules-r-<row UUID>.json` per active row, plus
`rules-direct.json` for built-in local names. Stable row IDs (`…-0000000001NN`) and list
IDs are assigned before generation because IDs now reach the output; `openVPNBinaryPath` is the macOS bundle path and appears
verbatim in `sing-box.json` — the Dart generator takes the path as input like the Swift one,
and its golden test replays `input.json` with the macOS platform flavour (`utun` names)
so the comparison is byte for byte. Never put real servers, UUIDs or keys
here: `<SERVER>`-style placeholders and the reserved test UUIDs
(`00000000-0000-4000-8000-0000000000NN`) only. WireGuard and Shadowsocks-2022 keys are
32 bytes of a fixed byte pattern, base64-encoded — they must decode to the right length or
sing-box rejects the config at start, so they cannot be `<KEY>` strings; they are still not
secrets, since the pattern is written down here.

New golden variants added by F13: `singbox/wireguard` (one WireGuard tunnel, peer by IP),
`singbox/proxy-links` (one tunnel of each link kind), `singbox/default-wireguard` (a
WireGuard tunnel as the default with a named peer). The `wireguard-ddns` case keeps
the peer hostname despite a stale IP in the input and covers tunnel and group routes
and proxy ports with separate peer and destination resolvers.

F24 compatibility reference: `legacy-f23/singbox/` is an immutable copy of the 22
pre-F24 schema-3 inputs and output sets. Do not regenerate it. Swift replays these inputs
as schemas 1/2/3 and compares route/DNS outcomes after migration. The frozen test-only F23
runtime builder is the authority for secret-availability witnesses: it disables missing
secrets before validation. Only legacy duplicates enter paused migration archives;
shadowed rows remain in normal split lists for that same runtime fallback behavior.

`f24-ordered-lists`, `f24-follow-direct` and `f24-follow-tunnel` cover native schema-4
order, pins and follow-default rather than migrated stores. The current Swift fixtures
intentionally require the coordinated Dart/Go F24 stage before cross-platform replay;
there is no intermediate cross-platform release.
