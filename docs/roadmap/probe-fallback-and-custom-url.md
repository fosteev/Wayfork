# Probe Endpoint Fallback and Custom Probe URL (Issue #8)

> Status: done · 2026-12-25 · Issue #8 (macOS + Windows). All 6 stages accepted.

## Goal

Remove Wayfork's single-provider dependency on Cloudflare (`https://cp.cloudflare.com/generate_204`) for tunnel health/latency monitoring across both macOS and Windows:

1. **Automatic fallback (Part 1):** keep Cloudflare as primary and fall back to Google (`https://www.gstatic.com/generate_204`) only when primary fails, covering per-tunnel probes, **First live** groups, and **Fastest** groups (with comparable latencies across group members).
2. **Optional custom probe URL (Part 2):** allow configuring a custom HTTPS probe endpoint in Settings, applied live without restarting `sing-box`, with no hidden fallback to Cloudflare/Google when a custom URL is set.

## Context and constraints

### Verified codebase facts

- **Hardcoded probe URL today:**
  - macOS: `macos/WayforkCore/Sources/WayforkCore/XPC/Payloads.swift:367` (`LatencyProbe.url`).
  - Windows Flutter: `windows/app/lib/core/singbox/constants.dart:37` (`SingBoxConstants.probeURL`).
  - Windows Go: `windows/service/internal/core/tags.go:94` (`ProbeURL`).
- **Why `Fastest` cannot use sing-box `urltest` for fallback:**
  - `SingBoxConfigGenerator` (Swift `macos/WayforkCore/Sources/WayforkCore/SingBox/SingBoxConfigGenerator.swift:309-329`, Dart `windows/app/lib/core/singbox/sing_box_config_generator.dart:441-458`) emits `type: "urltest"` for `fastest` and `type: "selector"` for `firstLive`.
  - sing-box's `urltest` accepts only a single `"url"` field and has no built-in fallback. Meanwhile, `LatencyProber` already probes every connected tunnel every 10 s via `GET /proxies/t-<id>/delay?url=...` and already steers `selector` groups (`First live`) via `PUT /proxies/g-<id>` (`macos/Daemon/LatencyProber.swift:176-200`, `windows/service/internal/service/prober.go:245-280`).
- **Live apply without sing-box restart already works:**
  - Both `ReconcilePlanner` (`macos/WayforkCore/Sources/WayforkDaemonCore/ReconcilePlanner.swift:77`) and Go `PlanReconcile` (`windows/service/internal/core/reconcile.go:55-79`) restart sing-box only when `singBox.configHash` changes.
  - Both `Supervisor.performApply` (`macos/Daemon/Supervisor.swift:391-393`, `windows/service/internal/service/supervisor.go:405-462`) update live plan state even when `actions.singBox == .none`.
  - Both apps (`macos/App/Model/AppModel.swift:1142`, `windows/app/lib/app/model/app_model.dart:1091`) trigger debounced `apply(plan)` on `updateSettings(...)`.
- **Cross-client contracts:**
  - Active shared goldens containing `urltest` / `cp.cloudflare.com`: `fixtures/singbox/{group-fastest,group-default,group-one-member,proxy-group}/sing-box.json`. Both Swift and Dart tests replay all of `fixtures/singbox/` byte-for-byte.
  - Frozen F23 goldens (`fixtures/legacy-f23/singbox/...`) and `FrozenF23Generator` (Swift & Dart) are immutable compatibility snapshots and must not be modified.
  - Cross-client `planHash` pin in `windows/service/internal/core/plan_test.go:103` (`9bbb5a830eb85079ee4b239f10e06601bea150a1fda67d6af8712ef4b886ab2e`) matches Dart `RuntimePlan.planHash` for `two-tunnels` (no groups, no custom probe URL).
  - `Settings` encodes optional newer fields (e.g., `blockList`) only when non-default so existing `store.json` and fixture `input.json` stay byte-identical.
- **Operational constraints (`CLAUDE.md`):**
  - Never quit, restart, reinstall, or stop the live Wayfork app/daemon from an agent session on this Mac.
  - English only in code, comments, docs, and commits; no `Co-Authored-By` or AI signatures; commit/push only on explicit request.
  - Run `scripts/format.sh --lint` (Swift), `dart format` + `dart analyze --fatal-infos` (Dart), and `gofmt` + `go vet ./...` + `GOOS=windows go build ./...` (Go) before handing off.

### Assumptions (accepted defaults)

- Implement **both** Part 1 (automatic fallback) and Part 2 (custom HTTPS probe URL) in this roadmap.
- Custom probe URL requires strict `https://` (no `http://`), as requested in issue #8.
- Fallback sticky TTL is **300 s (5 min)**; `Fastest` hysteresis tolerance stays **50 ms** (same as current `urltest`).
- Out of scope: on-demand host probe (`07-rule-testing.md`), DNS `1.1.1.1` DoT fallback, `wayforkctl` settings mutation commands (F25 follow-up), mobile client.

## Decisions (do not reopen)

| # | Decision |
|---|----------|
| D1 | **Constants.** Primary URL: `https://cp.cloudflare.com/generate_204`. Fallback URL: `https://www.gstatic.com/generate_204`. Fallback sticky TTL: `300` s (5 min). Fastest hysteresis tolerance: `50` ms. Probe interval (`10` s), timeout (`5` s), history length (`12`), failure threshold (`3`) stay unchanged. Mirror in Swift `LatencyProbe`, Dart `SingBoxConstants` / `LatencyProbe`, Go `internal/core/tags.go`. |
| D2 | **Fastest groups become `selector` outbounds.** Both Swift and Dart `SingBoxConfigGenerator` emit `{"type": "selector", "tag": "g-<id>", "outbounds": members, "default": members[0], "interrupt_exist_connections": false}` for both `fastest` and `firstLive`. Regenerate active goldens in `fixtures/singbox/` (`group-fastest`, `group-default`, `group-one-member`, `proxy-group`). Never modify `fixtures/legacy-f23/` or `FrozenF23Generator`. Keep `FailedConnections` log parsers accepting both `outbound/selector[g-...]` and `outbound/urltest[g-...]`. |
| D3 | **Data model (`Settings.probeURL`).** Add `probeURL: String? = nil` (`nil` = default Cloudflare primary + Google fallback; non-nil = custom HTTPS URL). Omit `probeURL` from JSON when `nil` (same pattern as `blockList`). `ExportDocument` automatically preserves it via `Settings`. In Dart `Settings.copyWith`, support clearing `probeURL` back to `null` (e.g., `bool clearProbeURL = false` or sentinel). |
| D4 | **Custom probe URL validation (shared rules across UI, Swift `PlanValidator`, Go `ValidatePlanWith`).** Outer whitespace trimmed before storage/validation. Non-nil URL must satisfy: (1) 1…256 UTF-8 bytes; (2) no whitespace or ASCII control chars (`0x00..0x1F`, `0x7F`); (3) scheme strictly `https` (reject `http`, `file`, etc.); (4) non-empty host (domain, IPv4, or bracketed IPv6; private/LAN IPs allowed for self-hosted endpoints inside corporate VPNs); (5) optional port `1…65535`; (6) no userinfo (`user@` / `user:pass@`); (7) no `#fragment`; path and query are allowed. Normalize scheme lowercase (`https://`). |
| D5 | **`RuntimePlan` wire contract & `planHash`.** Add two backward-compatible optional fields to `RuntimePlan` (Swift, Dart, Go): `probeURL: String?` (omitted when nil/empty) and `groupPolicies: [String: GroupPolicy]` (Go: `map[string]string` with `"fastest"` / `"firstLive"`, omitted when empty). `RuntimePlanBuilder` sets `probeURL = store.settings.probeURL` and `groupPolicies` for every routed group (lowercased UUID keys). Decoding defaults missing `probeURL` to `nil`/empty and missing `groupPolicies` to empty. An `effectiveGroupPolicies` helper resolves each `g-<id>` from `plan.groupPolicies[id]`, falling back to `singBox.groupOutbounds[id]` (`urltest` → `fastest`, `selector` → `firstLive`) for old plans. `PlanValidator` / `ValidatePlanWith` validates `probeURL` (per D4) and verifies every `groupPolicies` key is a lowercase UUID and value is `"fastest"` or `"firstLive"`. In `planHash` / `PlanHash()`: append `"probeURL=\(probeURL)"` **only when non-empty**, and `"groupPolicy-\(id)=\(policy)"` (sorted by `id`) **only when `groupPolicies` is non-empty**. This preserves the existing cross-client pin (`9bbb5a83...`) for plans without groups or custom probe URL while ensuring drift detection reflects changes. Neither field affects `singBox.configHash`, so `Supervisor.performApply` pushes them to `LatencyProber` live without restarting sing-box. |
| D6 | **Per-tunnel sticky fallback state machine (pure, unit-tested in `WayforkDaemonCore` & Go `internal/core`).** In **custom mode** (`probeURL != nil`), attempt order is `[customURL]` only — no hidden fallback, no sticky state. In **default mode** (`probeURL == nil`), endpoints are `.primary` and `.fallback`, with per-tunnel `preferFallbackUntil: Date?`: (1) if `preferFallbackUntil > now`, order is `[.fallback, .primary]`, else `[.primary, .fallback]`; (2) try first URL, and on failure immediately try second URL in the same round; (3) if `.fallback` succeeds after `.primary` fails, set `preferFallbackUntil = now + 300s` and emit a one-time transition for `info` log (`probe: t-<id> primary failed, using fallback`); (4) if `.primary` succeeds while sticky was active or just expired, clear `preferFallbackUntil` and emit `info` log (`probe: t-<id> primary reachable again`); (5) if both fail, record failure (`nil`) and clear `preferFallbackUntil` so recovery tries `.primary` first; (6) clear sticky state on `Reset`, `Retain` drop, `ResetStreak`/`Retry`, and `probeURL` change. When `probeURL` changes in a running prober, reset sticky states and failure streaks and kick a fresh round so the new URL takes effect immediately. `LatencySample` wire format stays unchanged. |
| D7 | **Group selection (`First live` + `Fastest` with alignment & hysteresis).** `GroupSource` supplies all routed groups (`id -> (policy, members)`). After each probe round, for every group sorted by `id`: (1) **First live:** `wantedFirstLiveMember(order, samples)` picks the first member with `sample.milliseconds != nil`, regardless of whether primary or fallback answered; (2) **Fastest:** consider members with a successful latency in the current round (or latest sample for members skipped during `onlyMissing` startup round). If none are live, leave the selector alone. In default mode, if live members of a `Fastest` group succeeded on **mixed** endpoints (some `.primary`, some `.fallback`), re-probe each `.primary`-measured live member once against `.fallback` for comparison only (do not mutate its `LatencyTracker` history/streak) and set `comparisonMs[id] = alignedFallbackMs ?? roundMs` so comparable members are compared strictly against `.fallback` and no live member is dropped if it only reaches `.primary`. Then run `wantedFastestMember(order, latencies: comparisonMs, current: currentMemberID, tolerance: 50)`: pick the live member with lowest latency (ties broken by `order`); if `current` is live and `latencies[current] - latencies[best] <= 50`, keep `current`. Read `GET /proxies/g-<id>` (`now`) before choosing; `PUT /proxies/g-<id>` only when `wantedTag != current`, logging `group: g-<id> now via t-<wanted> (was <current>)`. |
| D8 | **Settings UI (macOS `GeneralSettingsView` & Windows `GeneralPage`).** Add under **Reliability** (after `Notify me when a tunnel stops working`), matching the existing `DirectDNS` radio + input pattern: label `Tunnel check` (macOS `Picker` radio / Windows `RadioGroup<bool>`) with options `Default` (caption: `Cloudflare, with Google as fallback.`) and `Custom` (text field placeholder `https://example.com/generate_204`, inline validation error, commit on submit/blur). Switching to `Default` sets `settings.probeURL = nil`. Switching to `Custom` enables the field without clearing an existing error until a valid HTTPS URL is committed. |
| D9 | **Explicit boundaries.** Do not alter on-demand `ProbeHost` (`07-rule-testing.md`), DNS `1.1.1.1` DoT settings, `fixtures/legacy-f23/`, `FrozenF23Generator`, `wayforkctl` CLI commands (except keeping `plan` compiling), or mobile docs. |

## Stages

### 1. Design docs

- [x] Update `docs/design/01-data-model.md`: add `probeURL: String? = nil` to `Settings` (`:148-159`) and update `Tunnel groups (F16)` (`:322`) to note `selector` instead of `urltest`.
- [x] Update `docs/design/02-ux.md`: add `Tunnel check` (Default / Custom URL) under General › Reliability (`:317-325`, `:678-692`) and update `Fastest` description (`:646`) so it reflects daemon-driven probing instead of `urltest`.
- [x] Update `docs/design/03-routing.md`: replace `urltest` JSON block with `selector` in `Tunnel groups (F16)` (`:491-551`), update `Tunnel latency probe (F14)` (`:671-682`) for Cloudflare primary + Google fallback + optional custom URL, and add a row in `Hot reload vs restart` (`:683-700`) showing `probeURL` and group policy selection update live without sing-box restart.
- [x] Update `docs/design/05-daemon.md`: document D6 fallback state machine, live `probeURL` update, updated privacy note in `Tunnel latency (F14)` (`:337-374`), and document both `First live` and `Fastest` (50 ms hysteresis + mixed-endpoint alignment) in `Group selection (F16)` (`:397-409`).
- [x] Update `docs/design/08-windows.md`: align `RuntimePlan` IPC (`:63-85`, `:471`, `:497`), General pane (`:1026-1120`), and F14–F18 wave (`:1231-1282`) with D1–D8.

**Done when:** every design doc above matches D1–D8 with no stale references claiming `Fastest` uses sing-box `urltest` or that the probe URL is non-configurable (`rg -n "urltest|not user-configurable" docs/design/` shows only intentional historical/compatibility notes).

**Execution:** `Gemini Helium (Medium)` subagent; sequential first (`CLAUDE.md`: Design before Implementation).

---

### 2. macOS core, plan contract, generator & shared fixtures

- [x] Add D1 constants to `LatencyProbe` (`macos/WayforkCore/Sources/WayforkCore/XPC/Payloads.swift:363-374`: `fallbackURL`, `fallbackStickyInterval`, `fastestTolerance`, keeping `url` as primary). Update doc comments on `GroupPolicy`, `GroupState`, `ClashProxy`.
- [x] Add `Settings.probeURL: String? = nil` (`macos/WayforkCore/Sources/WayforkCore/Model/Settings.swift:66-142`) with omit-when-nil encoding and backward-compatible decoding; verify `ExportDocument` round-trip in `ModelTests.swift`.
- [x] Add pure `ProbeURLValidation` in `WayforkCore` implementing D4 (usable by both App UI and `PlanValidator`), with thorough unit tests (valid HTTPS, IPv4, IPv6, custom port, path+query, whitespace trim; rejected `http://`, missing host, userinfo, fragment, control chars, >256 bytes, invalid port).
- [x] Extend `RuntimePlan` (`macos/WayforkCore/Sources/WayforkCore/XPC/RuntimePlan.swift`) with `probeURL: String?` and `groupPolicies: [String: GroupPolicy]`, backward-compatible decode, `effectiveGroupPolicies`, and D5 `planHash` rules (existing hashes unchanged when nil/empty).
- [x] Update `RuntimePlanBuilder` (`macos/WayforkCore/Sources/WayforkCore/Plan/RuntimePlanBuilder.swift:189-196`) to populate `probeURL` and `groupPolicies` for routed groups.
- [x] Update `SingBoxConfigGenerator` (`macos/WayforkCore/Sources/WayforkCore/SingBox/SingBoxConfigGenerator.swift:92-95,309-329`) to emit `selector` for `.fastest` (D2) and drop unused `urltest`-only constants (`groupProbeInterval`, `groupIdleTimeout`).
- [x] Extend `PlanValidator` (`macos/WayforkCore/Sources/WayforkDaemonCore/PlanValidator.swift`) to validate `plan.probeURL` (D4) and `plan.groupPolicies` (UUID keys, valid policies).
- [x] Add pure daemon core logic in `WayforkDaemonCore`:
  - `GroupSelection.wantedFastestMember(order:latencies:current:tolerance:)` (D7) in `GroupSelection.swift`.
  - Per-tunnel sticky fallback state machine (`ProbeEndpoint`, `ProbeFallbackTracker` or methods on `LatencyTracker`) per D6, injectable clock (`Date`) for deterministic unit tests.
- [x] Regenerate active shared fixtures with `WAYFORK_UPDATE_GOLDEN=1 swift test --package-path macos/WayforkCore`; verify only the 4 expected `fixtures/singbox/` group files changed (`group-fastest`, `group-default`, `group-one-member`, `proxy-group`) and `git diff fixtures/legacy-f23` is empty.
- [x] Add/update unit tests in `ModelTests.swift`, `RuleTests.swift`, `SingBoxGeneratorTests.swift`, `PlanningTests.swift`, `LatencyTrackerTests.swift`.

**Done when:** `swift test --package-path macos/WayforkCore` passes (including `sing-box check` on regenerated goldens), `scripts/format.sh --lint` is clean on all modified files, `git diff fixtures/legacy-f23` is empty, and `git diff fixtures/singbox` shows only `urltest` → `selector` changes in the 4 group fixtures.
*(Note: Dart golden fixture tests in `windows/app` will expect `urltest` until Stage 5 updates the Dart generator.)*

**Execution:** `Gemini Helium (High)` subagent; sequential after Stage 1.

---

### 3. macOS daemon prober & Settings UI

- [x] Refactor `macos/Daemon/LatencyProber.swift`:
  - Support live `setProbeURL(_ url: String?)` (resets sticky/streaks and triggers an immediate fresh round if running when the value actually changed).
  - Replace `GroupSource` with `[String: ManagedGroup]` (carrying `policy: GroupPolicy` + `members: [String]`).
  - Implement D6 primary → fallback probing with per-tunnel 5-min sticky TTL and one-time `info` transition logs (`primary failed, using fallback` / `primary reachable again`); custom mode probes only `customURL` with no fallback.
  - Implement D7 `selectGroups` covering both `.firstLive` and `.fastest` (including mixed-endpoint alignment probe against `.fallback` without mutating tracker history, and 50 ms hysteresis against current `now`).
- [x] Update `macos/Daemon/Supervisor.swift`:
  - Replace `firstLiveGroups()` (`:250-254`) with `managedGroups()` returning all routed groups with `plan.effectiveGroupPolicies` and ordered members.
  - In `performApply(_:)` (`:391-395`), call `await prober.setProbeURL(plan.probeURL)` unconditionally (so changing `probeURL` applies live even when `actions.singBox == .none`, with no sing-box restart).
  - Verify `retry(tunnel:)` resets both failure streak and sticky fallback state.
- [x] Update `macos/App/Views/Settings/GeneralSettingsView.swift`:
  - Add `Tunnel check` radio (`Default` / `Custom`) + URL text field + inline validation error under `Section("Reliability")` (`:24-29`), reusing `ProbeURLValidation` and matching the `DirectDNS` interaction pattern (`:34-54,183-222`).
  - Keep `onAppear` / `onChange` state in sync with `model.settings.probeURL` (including after Backup Import).
- [x] Ensure `macos/WayforkCore/Sources/wayforkctl/Plan.swift` still builds cleanly.

**Done when:** `swift test --package-path macos/WayforkCore` passes, macOS app + daemon build cleanly via `xcodebuild -project macos/Wayfork.xcodeproj -scheme Wayfork -configuration Debug build`, and `scripts/format.sh --lint` passes on all touched files.

**Execution:** `Gemini Helium (High)` subagent; after Stage 2 (can run in parallel with Stage 4 since file sets `macos/` vs `windows/service/` do not overlap).

---

### 4. Windows Go service (`windows/service`)

- [x] Update `windows/service/internal/core/tags.go`: add `ProbeFallbackURL = "https://www.gstatic.com/generate_204"`, `ProbeFallbackStickySeconds = 300`, `FastestToleranceMs = 50`.
- [x] Update `windows/service/internal/core/plan.go`: add `ProbeURL string` and `GroupPolicies map[string]string` to `RuntimePlan`, update `MarshalJSON` (omit when empty), `UnmarshalJSON` (default missing to empty), and `PlanHash()` per D5 — preserving the exact cross-client pin `9bbb5a83...` in `plan_test.go:103`.
- [x] Update `windows/service/internal/core/planjson.go`: add `EffectiveGroupPolicies(plan)` resolving `plan.GroupPolicies[id]` with fallback to `singBox.GroupOutbounds()` (`urltest` → `"fastest"`, `selector` → `"firstLive"`).
- [x] Update `windows/service/internal/core/validate.go`: add `ValidateProbeURL(raw string) (string, error)` matching D4 byte-for-byte with Swift, and validate `plan.ProbeURL` + `plan.GroupPolicies` in `ValidatePlanWith`.
- [x] Update `windows/service/internal/core/latency.go`: add `WantedFastestMember(order []string, latencies map[string]int, current string, tolerance int) string` (D7) and per-tunnel sticky fallback state machine (D6) with injected `time.Time`.
- [x] Update `windows/service/internal/service/prober.go`:
  - Add `SetProbeURL(url string)` (live update: resets sticky/streaks and triggers immediate round if running and changed).
  - Replace `GroupSource` with `map[string]core.ManagedGroup` (policy + ordered members).
  - Implement D6 primary → fallback probing with 5-min sticky TTL + transition logs, custom mode with no fallback, and D7 `selectGroups` (`firstLive` + `fastest` with mixed-endpoint alignment and 50 ms hysteresis).
- [x] Update `windows/service/internal/service/supervisor.go`:
  - Replace `firstLiveGroups()` (`:286-299`) with `managedGroups()` using `EffectiveGroupPolicies`.
  - In `performApply` (`:405-462`), push `s.sampler.Prober().SetProbeURL(plan.ProbeURL)` regardless of `actions.SingBox.Kind` (no sing-box restart).
- [x] Add/update Go tests: `plan_test.go` (existing pin unchanged + new tests with `ProbeURL` & `GroupPolicies`), `validate_test.go` (D4 cases), `wave_test.go` (keep `urltest` log compatibility + `selector` groups), `prober_test.go` (fallback, sticky TTL expiry, recovery, custom URL no-fallback, `Fastest` hysteresis, mixed-endpoint alignment, live `SetProbeURL`), `supervisor_test.go` (live `ProbeURL` apply without sing-box restart).

**Done when:** in `windows/service`, `gofmt -l .` is empty, `go vet ./...`, `go test ./...`, and `GOOS=windows go build ./...` all succeed.

**Execution:** `Gemini Helium (High)` subagent; after Stage 2 (parallelizable with Stage 3).

---

### 5. Windows Flutter app (`windows/app`)

- [x] Update `windows/app/lib/core/singbox/constants.dart` and `windows/app/lib/core/ipc/payloads.dart`: add `probeFallbackURL`, `probeFallbackStickySeconds = 300`, keep `groupTolerance = 50`; update doc comments on `LatencyProbe`, `GroupState`, `TunnelGroup`.
- [x] Update `windows/app/lib/core/model/settings.dart`: add `final String? probeURL` (default `null`), `fromJson`, `toJson` (omit when `null`), `copyWith` with `bool clearProbeURL = false`, `==`, `hashCode`.
- [x] Add pure `ProbeURLValidation` in `windows/app/lib/core/` implementing D4 identically to Swift/Go, with unit tests.
- [x] Update `windows/app/lib/core/singbox/sing_box_config_generator.dart:441-458`: emit `selector` for `GroupPolicy.fastest` (D2), matching Stage 2's regenerated `fixtures/singbox/` byte-for-byte. Leave `frozen_f23_generator.dart` untouched.
- [x] Update `windows/app/lib/core/ipc/runtime_plan.dart` and `windows/app/lib/core/plan/runtime_plan_builder.dart`: add `probeURL` and `groupPolicies`, omit when null/empty in `toJson`, implement D5 `planHash` (identical to Swift & Go; verify cross-client pin on `two-tunnels` plus pinned vectors with `probeURL` and `groupPolicies`).
- [x] Update `windows/app/lib/app/ui/pages/general_page.dart`: add `Tunnel check` radio (`Default` / `Custom`) + `FieldWithError` + `TextBox` under Reliability (`:267-297`), matching the `DirectDNS` pattern (`:318-357`) and using `ProbeURLValidation`.
- [x] Add/update Flutter tests: `model_test.dart`, `ipc_test.dart`, `runtime_plan_builder_test.dart`, `sing_box_config_generator_test.dart`, `general_page_test.dart`.

**Done when:** in `windows/app`, `dart format --output=none --set-exit-if-changed .`, `dart analyze --fatal-infos`, and `flutter test` all pass (including full `fixtures/singbox/` golden parity).

**Execution:** `Gemini Helium (High)` subagent; after Stage 2 (recommended after Stage 4 so cross-client `planHash` vectors can be verified directly against Go).

---

### 6. Cross-platform verification & release notes

- [x] Run full verification suite across all three stacks in one pass:
  - macOS: `swift test --package-path macos/WayforkCore`, `xcodebuild -project macos/Wayfork.xcodeproj -scheme Wayfork -configuration Debug build`, `scripts/format.sh --lint`.
  - Windows Go: `gofmt -l .`, `go vet ./...`, `go test ./...`, `GOOS=windows go build ./...` in `windows/service`.
  - Windows Flutter: `dart format --output=none --set-exit-if-changed .`, `dart analyze --fatal-infos`, `flutter test` in `windows/app`.
- [x] Verify cross-client invariants:
  - `git diff fixtures/legacy-f23` is empty.
  - `planHash` matches byte-for-byte across Swift, Dart, and Go for both plain plans and plans with `probeURL` + `groupPolicies`.
  - `docs/design/` matches the final implementation (capture any deviations found in Stages 2–5).
- [x] Add a concise entry under `CHANGELOG.md` `## Unreleased` (English).
- [x] Record the manual verification checklist for the maintainer (live macOS + Windows VM `ssh wf-win`: normal Cloudflare probe, blocked Cloudflare → Google fallback + sticky log, mixed Fastest group comparison, custom HTTPS probe URL live switch without dropping active connections).

**Done when:** every automated check above is green, `CHANGELOG.md` and `docs/design/` are in sync with the code, and no live Wayfork instance was touched.

**Execution:** `Gemini Helium (Medium)` subagent (or main coordinator `Gemini Neon` for final acceptance review).

---

## Executor Prompts

### Stage 1 — Design docs

```text
Work in /Users/fost/Projects/Wayfork. Recommended model: Gemini Helium (Medium).
Task: Update design documentation for issue #8 (probe endpoint fallback, Fastest via selector, optional custom HTTPS probe URL) before implementation begins.

Read: /Users/fost/Projects/Wayfork/CLAUDE.md; docs/roadmap/probe-fallback-and-custom-url.md (Decisions D1–D9, Stage 1);
and the target sections in:
- docs/design/01-data-model.md (:148-159, :307-339)
- docs/design/02-ux.md (:317-325, :614-650, :678-692)
- docs/design/03-routing.md (:491-551, :671-700)
- docs/design/05-daemon.md (:337-409)
- docs/design/08-windows.md (:63-85, :471-505, :1026-1120, :1231-1282)

Already decided: D1–D9 in the roadmap. All docs are English only.
Do not: edit any code, fixtures, or unrelated design sections; commit or push; touch live Wayfork.

Order: update the five design docs cleanly, matching each document's existing prose style and section depth.
DoD: Every doc reflects D1–D8 accurately; `rg -n "urltest|not user-configurable" docs/design/` shows only intentional historical/compatibility mentions; no code files modified.
Report: done (files + summary), deviations, not verified, open questions.
```

### Stage 2 — macOS core, plan contract, generator & shared fixtures

```text
Work in /Users/fost/Projects/Wayfork. Recommended model: Gemini Helium (High). After Stage 1.
Task: Implement Swift core types, custom probe URL validation, RuntimePlan extensions, Fastest selector generation, pure daemon core fallback/fastest logic, unit tests, and regenerate active shared fixtures.

Read: /Users/fost/Projects/Wayfork/CLAUDE.md; docs/roadmap/probe-fallback-and-custom-url.md (D1–D7, D9, Stage 2); fixtures/README.md.
Entry points:
- macos/WayforkCore/Sources/WayforkCore/XPC/Payloads.swift:328-374
- macos/WayforkCore/Sources/WayforkCore/Model/Settings.swift:44-142
- macos/WayforkCore/Sources/WayforkCore/Model/TunnelGroup.swift:4-9
- macos/WayforkCore/Sources/WayforkCore/XPC/RuntimePlan.swift:5-110,161-230
- macos/WayforkCore/Sources/WayforkCore/Plan/RuntimePlanBuilder.swift:145-200
- macos/WayforkCore/Sources/WayforkCore/SingBox/SingBoxConfigGenerator.swift:92-95,309-329
- macos/WayforkCore/Sources/WayforkDaemonCore/PlanValidator.swift:9-120
- macos/WayforkCore/Sources/WayforkDaemonCore/GroupSelection.swift:1-13
- macos/WayforkCore/Sources/WayforkDaemonCore/LatencyTracker.swift:1-62
- macos/WayforkCore/Tests/WayforkCoreTests/{ModelTests,RuleTests,SingBoxGeneratorTests}.swift
- macos/WayforkCore/Tests/WayforkDaemonCoreTests/{LatencyTrackerTests,PlanningTests}.swift

Already decided: D1–D7, D9 verbatim.
Key invariants:
- `Settings.probeURL` omitted from JSON when `nil` (preserve fixture `input.json` bytes).
- `RuntimePlan.probeURL` and `groupPolicies` omitted from JSON when nil/empty; `planHash` appends them ONLY when non-empty (cross-client pin `9bbb5a83...` must remain unchanged for plans without them).
- `ProbeURLValidation` enforces D4 strictly (HTTPS only, IP/port allowed, no userinfo/fragment/whitespace/control chars, <=256 bytes).
- Regenerate active goldens via `WAYFORK_UPDATE_GOLDEN=1 swift test --package-path macos/WayforkCore`; verify only the 4 `fixtures/singbox/` group files change.

Do not: edit macos/Daemon/, macos/App/, windows/, fixtures/legacy-f23/, or FrozenF23Generator.swift; run/restart live Wayfork; commit or push.

Order: constants + Settings + ProbeURLValidation → RuntimePlan + Builder + SingBoxConfigGenerator → PlanValidator + GroupSelection + sticky fallback tracker → regenerate fixtures/singbox → unit tests → format lint.
DoD: `swift test --package-path macos/WayforkCore` passes (including `sing-box check` on goldens); `scripts/format.sh --lint` clean on modified files; `git diff fixtures/legacy-f23` empty; `git diff --stat fixtures/singbox` shows only the 4 group fixtures.
Report: done (files), deviations, not verified, open questions.
```

### Stage 3 — macOS daemon prober & Settings UI

```text
Work in /Users/fost/Projects/Wayfork. Recommended model: Gemini Helium (High). After Stage 2.
Task: Wire automatic fallback, Fastest selector steering (with mixed-endpoint alignment and 50 ms hysteresis), and live custom probeURL updates into macOS Daemon and Settings UI.

Read: /Users/fost/Projects/Wayfork/CLAUDE.md; docs/roadmap/probe-fallback-and-custom-url.md (D1, D4–D9, Stage 3).
Entry points:
- macos/Daemon/LatencyProber.swift:8-248
- macos/Daemon/Supervisor.swift:23-60,160-260,281-405
- macos/Daemon/TrafficSampler.swift:19-135
- macos/App/Views/Settings/GeneralSettingsView.swift:24-56,115-130,183-225
- macos/App/Model/AppModel.swift:1056-1155
- macos/WayforkCore/Sources/wayforkctl/Plan.swift:15-130

Already decided: D5, D6, D7, D8, D9.
Key invariants:
- Changing `settings.probeURL` applies live via `Supervisor.performApply` without restarting sing-box (`actions.singBox == .none`); `LatencyProber.setProbeURL` resets sticky/streaks and triggers a fresh round if the value changed while running.
- Mixed-endpoint alignment probe in `Fastest` must NOT mutate `LatencyTracker` history or failure streak.
- `Retry` resets both failure streak and sticky fallback state.
- `GeneralSettingsView` Tunnel check radio (`Default` / `Custom`) lives in `Section("Reliability")` and mirrors the `DirectDNS` UX pattern, validating with `ProbeURLValidation`.

Do not: edit windows/, fixtures/, or on-demand `probeHost`; quit, restart, or reinstall live Wayfork; commit or push.

Order: LatencyProber (fallback + alignment + Fastest/First live + live setProbeURL) → Supervisor wiring → GeneralSettingsView UI → verify wayforkctl compiles → tests + xcodebuild + format lint.
DoD: `swift test --package-path macos/WayforkCore` green; `xcodebuild -project macos/Wayfork.xcodeproj -scheme Wayfork -configuration Debug build` succeeds; `scripts/format.sh --lint` clean on modified files.
Report: done (files), deviations, not verified, open questions.
```

### Stage 4 — Windows Go service (`windows/service`)

```text
Work in /Users/fost/Projects/Wayfork. Recommended model: Gemini Helium (High). After Stage 2.
Task: Implement Go service parity for issue #8 (plan contract, validation, sticky fallback state machine, Fastest selector steering with alignment & hysteresis, live probeURL apply without sing-box restart).

Read: /Users/fost/Projects/Wayfork/CLAUDE.md; docs/roadmap/probe-fallback-and-custom-url.md (D1, D4–D7, D9, Stage 4); and cross-check Swift D4/D5/D6/D7 implementations from Stage 2 for exact wire/hash parity.
Entry points:
- windows/service/internal/core/tags.go:92-105
- windows/service/internal/core/plan.go:225-315
- windows/service/internal/core/planjson.go:55-86
- windows/service/internal/core/validate.go:27-125
- windows/service/internal/core/latency.go:1-150
- windows/service/internal/service/prober.go:23-298
- windows/service/internal/service/supervisor.go:55-60,285-299,372-496
- windows/service/internal/core/{plan_test,validate_test,wave_test}.go
- windows/service/internal/service/{prober_test,supervisor_test}.go

Already decided: D1, D4, D5, D6, D7, D9.
Key invariants:
- `TestPlanHash` cross-client pin (`9bbb5a830eb85079ee4b239f10e06601bea150a1fda67d6af8712ef4b886ab2e`) must remain unchanged; add tests covering `ProbeURL` and `GroupPolicies` hash additions matching Swift's exact format (`probeURL=<url>`, `groupPolicy-<id>=<policy>`).
- `ValidateProbeURL` must enforce the exact same D4 rules as Swift.
- `Supervisor.performApply` pushes `plan.ProbeURL` to `LatencyProber` even when `actions.SingBox.Kind == SingBoxNone` (no sing-box restart).
- Keep all Win32 code behind build tags so `go test ./...` passes on macOS.

Do not: edit macos/, windows/app/, or fixtures/; commit or push.

Order: core tags/plan/planjson/validate/latency + unit tests → service prober/supervisor + tests → gofmt, go vet, go test, GOOS=windows go build.
DoD: in `windows/service`, `gofmt -l .` is empty, `go vet ./...`, `go test ./...`, and `GOOS=windows go build ./...` all pass.
Report: done (files), deviations, not verified, open questions.
```

### Stage 5 — Windows Flutter app (`windows/app`)

```text
Work in /Users/fost/Projects/Wayfork. Recommended model: Gemini Helium (High). After Stage 2 (and ideally Stage 4).
Task: Implement Flutter app parity for issue #8 (Settings.probeURL, ProbeURLValidation, Fastest selector config generation, RuntimePlan fields/hash, GeneralPage UI, tests).

Read: /Users/fost/Projects/Wayfork/CLAUDE.md; docs/roadmap/probe-fallback-and-custom-url.md (D1–D5, D8, D9, Stage 5); and cross-check Swift/Go D4 & D5 implementations for exact parity.
Entry points:
- windows/app/lib/core/singbox/constants.dart:34-48
- windows/app/lib/core/singbox/sing_box_config_generator.dart:441-458
- windows/app/lib/core/model/settings.dart:91-195
- windows/app/lib/core/model/tunnel_group.dart:10-16
- windows/app/lib/core/ipc/payloads.dart:972-986,1139
- windows/app/lib/core/ipc/runtime_plan.dart:7-87
- windows/app/lib/core/plan/runtime_plan_builder.dart:290-305
- windows/app/lib/app/ui/pages/general_page.dart:48-140,267-357
- windows/app/test/core/{model_test,ipc_test}.dart
- windows/app/test/core/plan/runtime_plan_builder_test.dart
- windows/app/test/core/singbox/sing_box_config_generator_test.dart
- windows/app/test/app/ui/general_page_test.dart

Already decided: D1–D5, D8, D9.
Key invariants:
- `Settings.toJson()` omits `probeURL` when `null`; `copyWith` supports clearing back to `null` (`clearProbeURL: true`).
- `SingBoxConfigGenerator` emits `selector` for `GroupPolicy.fastest` and matches regenerated `fixtures/singbox/` byte-for-byte.
- `RuntimePlan.planHash` matches Swift and Go identically for empty and populated `probeURL` / `groupPolicies`.
- `GeneralPage` Tunnel check radio (`Default` / `Custom`) lives under Reliability and follows the `DirectDNS` pattern (`RadioGroup<bool>`, `FieldWithError`, `TextBox`).

Do not: edit macos/, windows/service/, fixtures/, or `frozen_f23_generator.dart`; commit or push.

Order: constants + Settings + ProbeURLValidation → SingBoxConfigGenerator → RuntimePlan + Builder → GeneralPage UI → unit/widget/golden tests → format & analyze.
DoD: in `windows/app`, `dart format --output=none --set-exit-if-changed .`, `dart analyze --fatal-infos`, and `flutter test` all pass.
Report: done (files), deviations, not verified, open questions.
```

### Stage 6 — Cross-platform verification & release notes

```text
Work in /Users/fost/Projects/Wayfork. Recommended model: Gemini Helium (Medium). After Stages 3, 4, and 5.
Task: Run the complete cross-platform test/lint/build matrix, verify doc sync and cross-client parity, and update CHANGELOG.md.

Read: /Users/fost/Projects/Wayfork/CLAUDE.md; docs/roadmap/probe-fallback-and-custom-url.md (all stages + checkpoints); CHANGELOG.md (top 60 lines).
Verify:
1. macOS: `swift test --package-path macos/WayforkCore`, `xcodebuild -project macos/Wayfork.xcodeproj -scheme Wayfork -configuration Debug build`, `scripts/format.sh --lint`.
2. Windows Go (`windows/service`): `gofmt -l .`, `go vet ./...`, `go test ./...`, `GOOS=windows go build ./...`.
3. Windows Flutter (`windows/app`): `dart format --output=none --set-exit-if-changed .`, `dart analyze --fatal-infos`, `flutter test`.
4. `git diff fixtures/legacy-f23` is empty; `planHash` test vectors agree across Swift, Dart, and Go; `docs/design/` accurately matches the shipped code.
5. Add concise Unreleased entry to `CHANGELOG.md` (English only).

Do not: quit, restart, or reinstall live Wayfork; commit or push.
DoD: All commands green, docs & CHANGELOG synced, manual verification checklist for macOS + Windows VM recorded.
Report: done, verification command results, any remaining deviations or manual checks owed.
```

## Risks and open questions

- **Dead-tunnel round latency (5 s + 5 s):** when a tunnel is genuinely dead and both Cloudflare and Google time out (rather than failing fast with RST/TLS error), one probe takes up to 10 s instead of 5 s. With sequential probing, N simultaneously dead tunnels stretch a round by up to `10 * N` s. Accepted for simplicity (matches existing sequential prober invariant in `05-daemon.md`); revisit only if users report sluggish cards with many dead tunnels.
- **Cold-start hysteresis in `Fastest`:** `selector` starts on `default: members[0]`. On the very first probe round, if `members[1]` is faster than `members[0]` by ≤ 50 ms, hysteresis keeps `members[0]` (consistent with steady-state anti-flap behavior; switches immediately if > 50 ms faster or if `members[0]` fails).
- **Cross-client `planHash` drift:** Swift, Dart, and Go must serialize the exact same `probeURL=...` and `groupPolicy-<id>=...` lines in `planHash`. Mitigated by D5's explicit line format and pinned vector tests in Stages 2, 4, and 5.
- **Interim golden mismatch between Stage 2 and Stage 5:** regenerating `fixtures/singbox/` in Stage 2 intentionally turns the 4 Dart group golden tests red until Stage 5 updates `sing_box_config_generator.dart`. Do not treat that as a bug in Stage 2; Stage 5 restores full green.
- **Live runtime checks:** the live Wayfork instance on this Mac carries the agent's own network traffic and must never be stopped or restarted from a session. Final end-to-end checks (blocking Cloudflare to observe fallback + sticky log, switching custom URL live without dropping connections, Windows VM run via `ssh wf-win`) are performed by the maintainer after Stage 6.
- **Deferred follow-up:** exposing `settings.probeURL` in `wayforkctl` (F25 full control) is intentionally out of scope for issue #8 and can be added separately.

## Work order

1. Execute **Stage 1** (design docs) and review against D1–D8.
2. Execute **Stage 2** (macOS core, plan contract, generator, shared fixtures) and review.
3. Execute **Stage 3** (macOS daemon + UI) and **Stage 4** (Windows Go service) — sequentially or in parallel (disjoint files).
4. Execute **Stage 5** (Windows Flutter app) after Stage 2 (ideally after Stage 4 for direct cross-client hash verification).
5. Execute **Stage 6** (full verification matrix + `CHANGELOG.md` + manual check list).
6. After each accepted stage, update checkboxes and append a checkpoint note (accepted stage, changed files, checks run, models/subagent IDs, blockers, next step). Commit and push only on explicit maintainer command.

## Checkpoints

### Checkpoint 1 — Stage 1 accepted (2026-12-25)
- **Accepted stage:** Stage 1 (Design docs)
- **Changed files:** `docs/design/01-data-model.md`, `docs/design/02-ux.md`, `docs/design/03-routing.md`, `docs/design/05-daemon.md`, `docs/design/08-windows.md` (5 files, +141 / -61)
- **Branch / worktree:** `main` (`/Users/fost/Projects/Wayfork`)
- **Checks run (independent):** `git status --short`, `git diff --stat`, `rg -n "urltest|not user-configurable" docs/design/` (0 hits for `not user-configurable`; 6 remaining `urltest` hits verified as intentional historical/compatibility notes), full diff review against D1–D8 in `/tmp/wayfork-stage1.diff`
- **Models / IDs:** main chat `Orchestrator (Neon)`; subagent `Model: "Gemini Helium (Medium)"`, `conversationId: cc8c15a7-deb6-4fcf-a737-a83d23b38a52`
- **Verified `cwd`:** `/Users/fost/Projects/Wayfork`
- **Dirty / unpushed:** 5 modified design docs (uncommitted), untracked `docs/roadmap/probe-fallback-and-custom-url.md` and pre-existing `windows/app/windows/flutter/generated_plugin*`
- **Blockers:** none
- **Next step:** Stage 2 (macOS core, plan contract, generator & shared fixtures)

### Checkpoint 2 — Stage 2 accepted (2026-12-25)
- **Accepted stage:** Stage 2 (macOS core, plan contract, generator & shared fixtures)
- **Changed files:**
  - `macos/WayforkCore/Sources/WayforkCore/Support/ProbeURLValidation.swift` (new)
  - `macos/WayforkCore/Sources/WayforkCore/XPC/Payloads.swift`
  - `macos/WayforkCore/Sources/WayforkCore/Model/TunnelGroup.swift`
  - `macos/WayforkCore/Sources/WayforkCore/Model/Settings.swift`
  - `macos/WayforkCore/Sources/WayforkCore/XPC/RuntimePlan.swift`
  - `macos/WayforkCore/Sources/WayforkCore/Plan/RuntimePlanBuilder.swift`
  - `macos/WayforkCore/Sources/WayforkCore/SingBox/SingBoxConfigGenerator.swift`
  - `macos/WayforkCore/Sources/WayforkDaemonCore/ClashAPI.swift`
  - `macos/WayforkCore/Sources/WayforkDaemonCore/GroupSelection.swift`
  - `macos/WayforkCore/Sources/WayforkDaemonCore/LatencyTracker.swift`
  - `macos/WayforkCore/Sources/WayforkDaemonCore/PlanValidator.swift`
  - `macos/WayforkCore/Tests/WayforkCoreTests/{ModelTests,SingBoxGeneratorTests}.swift`
  - `macos/WayforkCore/Tests/WayforkDaemonCoreTests/{LatencyTrackerTests,PlanningTests}.swift`
  - `fixtures/singbox/{group-default,group-fastest,group-one-member,proxy-group}/sing-box.json`
- **Pinned cross-client `planHash` vector (for Stages 4 & 5):**
  - Input: `singBox = SingBoxPlan(config: "{}", ruleSets: [:])`, `openVPN = []`, `xray = []`, `overrideSystemDNS = true`, `probeURL = "https://probe.example/204"`, `groupPolicies = {"22222222-2222-2222-2222-222222222222": "firstLive", "11111111-1111-1111-1111-111111111111": "fastest"}`
  - SHA-256: `9592e5a5405ad2df23cd0cb35b7e02c51c4bd170dea43e7f7ec25bf28c6cd724` (verified independently in Python)
- **Branch / worktree:** `main` (`/Users/fost/Projects/Wayfork`)
- **Checks run (independent):** `swift test --package-path macos/WayforkCore` (`exit 0`, 300 tests in 11 suites passed, including `singBoxAcceptsGeneratedConfigs`), `scripts/format.sh --lint` (`exit 0`), `git diff fixtures/legacy-f23` (empty), `git diff fixtures/singbox` (only the 4 group fixtures, `urltest` → `selector`), Python SHA-256 cross-check, full diff read in `/tmp/wayfork-stage2-src.diff`
- **Models / IDs:** main chat `Orchestrator (Neon)`; subagent `Model: "Gemini Helium (High)"`, `conversationId: eafca12a-3e06-4d2c-83e0-ba60eec76dc6`
- **Verified `cwd`:** `/Users/fost/Projects/Wayfork`
- **Dirty / unpushed:** Stage 1 + Stage 2 edits (uncommitted); untracked `docs/roadmap/probe-fallback-and-custom-url.md`, `ProbeURLValidation.swift`, and pre-existing `windows/app/windows/flutter/generated_plugin*`
- **Blockers:** none
- **Next step:** Stages 3 (macOS daemon prober & Settings UI) and 4 (Windows Go service) in parallel (disjoint paths `macos/` vs `windows/service/`)

### Checkpoint 3 — Stage 3 accepted (2026-12-25)
- **Accepted stage:** Stage 3 (macOS daemon prober & Settings UI)
- **Changed files:** `macos/Daemon/LatencyProber.swift`, `macos/Daemon/Supervisor.swift`, `macos/App/Views/Settings/GeneralSettingsView.swift` (3 files, +287 / -31)
- **Branch / worktree:** `main` (`/Users/fost/Projects/Wayfork`)
- **Checks run (independent):** `xcodebuild -project macos/Wayfork.xcodeproj -scheme Wayfork -configuration Debug build` (`exit 0`, `** BUILD SUCCEEDED **`), `scripts/format.sh --lint` (`exit 0`), full diff read in `/tmp/wayfork-stage3.diff`. Note: subagent also verified `swift test --package-path macos/WayforkCore` (`300/300`) and `swift build --package-path macos/WayforkCore --product wayforkctl` (`exit 0`).
- **Models / IDs:** main chat `Orchestrator (Neon)`; subagent `Model: "Gemini Helium (High)"`, `conversationId: 499319af-cc21-4e42-991e-a780249ac235`
- **Verified `cwd`:** `/Users/fost/Projects/Wayfork`
- **Dirty / unpushed:** Stages 1–3 edits (uncommitted); Stage 4 in progress in `windows/service/`; untracked `docs/roadmap/probe-fallback-and-custom-url.md`, `ProbeURLValidation.swift`, and pre-existing `windows/app/windows/flutter/generated_plugin*`
- **Blockers:** none
- **Next step:** Finish Stage 4 acceptance, then launch Stage 5 (Windows Flutter app)

### Checkpoint 4 — Stage 4 accepted (2026-12-25)
- **Accepted stage:** Stage 4 (Windows Go service `windows/service`)
- **Changed files:** `windows/service/internal/core/{tags,plan,planjson,validate,latency,plan_test,validate_test,wave_test}.go`, `windows/service/internal/service/{prober,supervisor,prober_test,supervisor_test}.go` (12 files, +1284 / -67)
- **Branch / worktree:** `main` (`/Users/fost/Projects/Wayfork`)
- **Checks run (independent):** in `windows/service`, `gofmt -l .` (empty), `go vet ./...` (`exit 0`), `go test -count=1 ./...` (`exit 0`), `GOOS=windows go build ./...` (`exit 0`), full production diff read in `/tmp/wayfork-stage4-prod.diff`. Both pins verified: `two-tunnels` `9bbb5a83...` unchanged; populated vector `9592e5a5405ad2df23cd0cb35b7e02c51c4bd170dea43e7f7ec25bf28c6cd724` matches Swift.
- **Models / IDs:** main chat `Orchestrator (Neon)`; subagent `Model: "Gemini Helium (High)"`, `conversationId: 8f1cbc74-d5e2-4b41-83b4-73f8a8f24a89`
- **Verified `cwd`:** `/Users/fost/Projects/Wayfork`
- **Dirty / unpushed:** Stages 1–4 edits (uncommitted); untracked `docs/roadmap/probe-fallback-and-custom-url.md`, `ProbeURLValidation.swift`, and pre-existing `windows/app/windows/flutter/generated_plugin*`
- **Notes:** Minor non-blocking difference noted for Stage 6 doc sync — Go `SetProbeURL` calls `ResetFallbackAndStreaks()` (keeps sample slices until the immediate `onlyMissing=false` round overwrites them), whereas Swift `setProbeURL` calls `tracker.clear()` (clears sample slices immediately). Also Go calls `SetProbeURL` before `engine.Stop()` on restart (harmless, cancelled immediately by `Stop()`).
- **Blockers:** none
- **Next step:** Stage 5 (Windows Flutter app `windows/app`)

### Checkpoint 5 — Stage 5 accepted (2026-12-25)
- **Accepted stage:** Stage 5 (Windows Flutter app `windows/app`)
- **Changed files:** `windows/app/lib/core/support/probe_url_validation.dart` (new), `windows/app/lib/core/{singbox/constants,singbox/sing_box_config_generator,model/settings,model/tunnel_group,ipc/payloads,ipc/runtime_plan,plan/runtime_plan_builder}.dart`, `windows/app/lib/app/ui/pages/general_page.dart`, `windows/app/test/core/support/probe_url_validation_test.dart` (new), `windows/app/test/core/{model_test,ipc_test,plan/runtime_plan_builder_test,singbox/sing_box_config_generator_test}.dart`, `windows/app/test/app/ui/general_page_test.dart` (13 modified, 2 new, +523 / -48)
- **Branch / worktree:** `main` (`/Users/fost/Projects/Wayfork`)
- **Checks run (independent):** with `PATH="/Users/fost/flutter/bin:$PATH"` in `windows/app`: `dart format --output=none --set-exit-if-changed .` (`0 changed`), `dart analyze --fatal-infos` (`No issues found!`), `flutter test` (`exit 0`, `+443: All tests passed!`, including full `fixtures/singbox/` golden parity and `sing-box` validation). Cross-client `planHash` pins verified via `rg` across Swift, Go, and Dart (`9bbb5a83...` and `9592e5a5...`).
- **Models / IDs:** main chat `Orchestrator (Neon)`; subagent `Model: "Gemini Helium (High)"`, `conversationId: 5287fcb6-0630-4aad-a2c3-d22f6394f801`
- **Verified `cwd`:** `/Users/fost/Projects/Wayfork`
- **Dirty / unpushed:** Stages 1–5 edits (uncommitted); untracked `docs/roadmap/probe-fallback-and-custom-url.md`, `ProbeURLValidation.swift`, `probe_url_validation.dart`, `probe_url_validation_test.dart`, and pre-existing `windows/app/windows/flutter/generated_plugin*`
- **Notes:** `SingBoxConstants.groupProbeInterval` and `groupIdleTimeout` retained with comment because `frozen_f23_generator.dart` references them (not modified).
- **Blockers:** none
- **Next step:** Stage 6 (Cross-platform verification & release notes)

### Checkpoint 6 — Stage 6 accepted (2026-12-25)
- **Accepted stage:** Stage 6 (Cross-platform verification & release notes)
- **Changed files:** `CHANGELOG.md` (+17); `docs/design/05-daemon.md` and `docs/design/08-windows.md` checked (no edits needed)
- **Branch / worktree:** `main` (`/Users/fost/Projects/Wayfork`)
- **Checks run (independent + Stage 6 matrix):**
  - macOS: `swift test --package-path macos/WayforkCore` (`exit 0`, 300 tests in 11 suites), `xcodebuild -project macos/Wayfork.xcodeproj -scheme Wayfork -configuration Debug build` (`exit 0`, `** BUILD SUCCEEDED **`), `scripts/format.sh --lint` (`exit 0`)
  - Windows Go (`windows/service`): `gofmt -l .` (empty), `go vet ./...` (`exit 0`), `go test ./...` (`exit 0`), `GOOS=windows go build ./...` (`exit 0`)
  - Windows Flutter (`windows/app`, `PATH="/Users/fost/flutter/bin:$PATH"`): `dart format --output=none --set-exit-if-changed .` (`0 changed`), `dart analyze --fatal-infos` (`No issues found!`), `flutter test` (`exit 0`, `+443: All tests passed!`)
  - Invariants: `git diff fixtures/legacy-f23` empty; `git diff --stat fixtures/singbox` only the 4 group fixtures; cross-client `planHash` pins verified (`9bbb5a83...` and `9592e5a5...`); `git diff CHANGELOG.md` reviewed; `git status --short` clean of unexpected files (52 modified, 3 new code/test files, roadmap + pre-existing `generated_plugin*` untracked).
- **Models / IDs:** main chat `Orchestrator (Neon)`; subagent `Model: "Gemini Helium (Medium)"`, `conversationId: 8a9eb420-d383-4305-9725-e06c2e9c79ea`
- **Verified `cwd`:** `/Users/fost/Projects/Wayfork`
- **Dirty / unpushed:** All Stages 1–6 changes remain uncommitted and unpushed awaiting maintainer review/command.
- **Blockers:** none
- **Manual checks owed (maintainer):**
  1. Default mode: `Tunnel check = Default`, normal Cloudflare latency, no fallback log.
  2. Blocked `cp.cloudflare.com`: stays reachable via `www.gstatic.com/generate_204`, one-time `info` log `probe: t-<id> primary failed, using fallback`, stays sticky ~5 min, recovers with `probe: t-<id> primary reachable again`.
  3. Mixed `Fastest` group: primary-answered member re-probed against Google for alignment, switches only when faster by > 50 ms.
  4. Custom HTTPS probe URL: invalid inputs show inline error; valid `https://` applies live without dropping connections or changing `sing-box` PID, no fallback to Cloudflare/Google; switching back to `Default` restores fallback live.
  5. Windows VM (`ssh wf-win`): repeat checks 1, 2, 4 and verify persistence across restart + reset to `Default`.
- **Next step:** Maintainer manual verification, then explicit commit/push if desired.
