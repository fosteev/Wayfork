# Full Wayfork control through wayforkctl

> Features approved 2026-12-18 · Design approved 2026-12-20 · macOS and Windows · Stages 1–5 accepted.
> This extends the [F21 follow-up](wayforkctl-agent.md#open-follow-up--full-control-for-ai-assistants-2026-12-17).
> The original F21 milestones and their outstanding live checks keep their own status.

## Goal

A fresh assistant with a shell, a hostname and a user request can discover the installed
interface, explain a failure, take one authorized action, verify the result and recover
from failure. It needs no checkout, GUI access, product-specific prompt or stored knowledge
of tunnel names. The same interface covers every user operation on both desktops.

**First usable outcome, stage 5.** With the desktop locked, Wayfork running and an office
profile disabled, an assistant can restore access to an internal tracker. It must leave the
rules and unrelated profiles intact. The equivalent Windows flow lands in stage 7.
Shared tests exercise the flow early. Native acceptance remains explicit in stage 12.

**Authority.** This is a plan. The two parent roadmaps require explicit feature and design
approval before the next phase. Track those decisions here. F21 approval covered a narrower
scope. No install, live network change, release, commit, push or publication is implied.

## Verified baseline

Inspected at `bef099e` on 2026-12-17. Recheck paths and symbols at execution time.
Paths below use `Core` for `macos/WayforkCore/Sources/WayforkCore`, `App` for
`macos/App`, `Dart` for `windows/app/lib` and `Go` for `windows/service`.

| Area | Evidence and consequence |
|---|---|
| Discovery | `macos/WayforkCore/Sources/wayforkctl/main.swift:10` prints static help. `Commands.swift:176` parses actions and probes for list support before some writes. `Core/Control/ControlProtocol.swift:19` has no tunnel enable method. The PATH binary can differ from the one shipped inside the app. |
| macOS control | `Core/Control/ControlSocket.swift:67` checks the peer UID. The client timeout defaults to 30 s. `App/Model/AppModel+Control.swift:351` journals one edit before applying. `Core/Control/StoreEdit.swift:6` has conditional inverses for rules, lists and log level. Confirm and revert currently address the pending slot. |
| Retry | `App/Model/AppModel+Tunnels.swift:411` changes the enabled flag. `AppModel+Control.swift:432` returns after calling the asynchronous wrapper in `AppModel.swift:482`. `macos/Daemon/Supervisor.swift:188` retries a process or clears probe failures for a native outbound. A retry can leave a disabled profile disabled. |
| Routing | `Core/Rules/RuleTrace.swift:76` and `Dart/core/rules/rule_trace.dart:81` build on active candidates. `Core/Rules/RuleValidator.swift:197` drops unavailable exits. Looking only at the winner loses the disabled profile that explains the fallback. |
| Evidence | `Core/XPC/Payloads.swift:365` defines a periodic public HTTPS check. `App/Model/AppModel+Probe.swift:171` tests a particular host via a forced exit. `macos/Daemon/TrafficSampler.swift:113` samples connections and pushes summaries. `AppModel.swift:967` sets the proposed plan before the apply reply. |
| Windows | `Go/cmd/wayforkctl/main.go:23` exposes service commands including connections and explain. `Go/internal/service/supervisor.go:345` reads the applied plan. Flutter owns the source store, DPAPI, `app_model_tunnels.dart:417` and `app_model.dart:1091` under `Dart/app/model`. Its existing service client is outbound. |

A read-only check on the development Mac found one connected OpenVPN profile with an
unreachable warning on its tracker rule. Eleven enabled rules shared the exit. A public
probe can fail while an intranet works. Tracker reachability was not tested. Use synthetic
data for this regression, including the opposite case where the tracker really fails.

## Proposed interaction

These are proposed commands and synthetic replies. The installed binary is authoritative.
The first lines of `wayforkctl help` should let an agent choose by task.

```text
Can't reach a host?   wayforkctl doctor HOST --json
Check a specific app  wayforkctl doctor HOST --process PATH --network tcp --json
List capabilities     wayforkctl help --json
Inspect one operation wayforkctl help tunnels.enable --json

doctor reads local state. Follow next only within the user's authorization.
Verify the original request and your own connection before confirming any change.
```

A new agent runs `wayforkctl doctor jira.example.com --network tcp --json`.
This example uses placeholders for opaque IDs. Real replies must be directly usable.

```json
{
  "schemaVersion": 1,
  "code": "TUNNEL_DISABLED",
  "target": "jira.example.com",
  "configured": {
    "ruleId": "<rule-id>", "list": "Work", "ruleEnabled": true,
    "exit": "Office", "tunnelId": "<tunnel-id>", "tunnelEnabled": false
  },
  "effective": {"exit": "Direct", "reason": "configured_exit_skipped"},
  "observed": null,
  "next": {
    "kind": "command",
    "requires": "permission_to_enable_configured_tunnel",
    "effects": {"enabledRulesUsingExit": 11, "engineMayRestart": true, "rollbackSeconds": 60},
    "argv": ["wayforkctl", "tunnels", "enable", "<tunnel-id>", "--if-state", "<state>", "--wait", "20s", "--json"]
  }
}
```

After an authorized change the caller receives a bounded result and a way back.

```json
{
  "schemaVersion": 1,
  "code": "TUNNEL_CONNECTED",
  "target": "jira.example.com",
  "effective": {"exit": "Office", "tunnelId": "<tunnel-id>", "reason": "matched_rule"},
  "observed": null,
  "targetVerified": false,
  "pending": {"changeId": "<change-id>", "secondsLeft": 44},
  "next": {
    "kind": "retry_original",
    "then": ["wayforkctl", "doctor", "jira.example.com", "--network", "tcp", "--after-change", "<change-id>", "--json"]
  },
  "undo": ["wayforkctl", "revert", "<change-id>", "--json"]
}
```

The agent retries the original safe read in the original client. An authenticated read
stays with that client. Never replay a write for diagnosis. A second diagnosis checks
fresh route evidence. Only a verified target, the expected path and a successful separate
agent round trip justify `wayforkctl confirm <change-id> --json`. Keep confirmation out of
the shell call that applies the change. The app can verify local conditions. Only the
caller can attest to the original request and its own continued access. A successful
observation should produce a conditional command like this one.

```json
{
  "schemaVersion": 1,
  "code": "EXPECTED_ROUTE_OBSERVED",
  "target": "jira.example.com",
  "observed": {"tunnelId": "<tunnel-id>", "network": "tcp", "ageMs": 410, "changeId": "<change-id>"},
  "pending": {"changeId": "<change-id>", "secondsLeft": 35},
  "next": {
    "kind": "command",
    "requires": "original_read_succeeded_and_agent_still_online",
    "argv": ["wayforkctl", "confirm", "<change-id>", "--json"]
  },
  "undo": ["wayforkctl", "revert", "<change-id>", "--json"]
}
```

### How to select a next action

Return one applicable next step or an explicit stop. A suggestion carries no authority.
Use stable codes and structured parameters. Messages, labels and log lines are display data.
For explicit tasks such as moving a list, the agent can go straight from the catalog to
that operation's preview. A request to diagnose a timeout authorizes only diagnosis.

| Observation | Expected behavior |
|---|---|
| One disabled tunnel would restore the intended rule | Simulate enabling only that profile. Offer enable by ID only if the expected rule would win. Include counts, default/group impact and possible engine restart. |
| Enabled and connecting | Wait within the remaining budget. Do not retry in a loop. |
| Enabled with a retryable process failure | Offer a targeted retry. Describe the actual effect for this tunnel kind. |
| Connected with failed public probes | Check the requested host. No automatic reconnect. Keep target reachability separate from external health. |
| Missing process, transport or multiple plausible profiles | Return the missing discriminator or candidate IDs. Make no change. |
| Direct override, policy block, paused list or shadowing | Show the deciding rule and the skipped one. No silent override or new rule. |
| Credential interaction, helper approval or MFA required | Return `next.kind=user_action`, precise reason, user step and resume command. Never wait on a hidden dialog. |
| Missing app, incompatible version, stale state or unrelated pending change | Report the blocker. Offer a safe read or stop. No implicit app launch, fallback write or bare confirm. |
| Missing or contradictory fresh connection evidence | Mark the path unknown or mismatched. Bound the wait and revert the caller's change if verification fails. |
| HTTP authorization error | Distinguish application access from transport failure. No VPN repair based only on a 401 or 403. |

## Stages

Each stage has a separate executor prompt below. Run the named checks in **Verification**.
The reviewer checks the actual diff and results before marking boxes. Record partial
native evidence separately. A green build alone cannot close a native check.

### 1. Inventory actions and approve the feature scope

- [x] Add a distinct follow-up feature and milestone links in [macOS](../ROADMAP.md) and [Windows](../ROADMAP-windows.md). Keep F21/M17/WM19 history and verify available IDs first.
- [x] Trace every action from the macOS popover, Settings, Logs and guide, and Windows tray, pages and dialogs to the owning method. Include context menus, bulk edits, retry, reset, import and recovery.
- [x] Record one matrix row per operation with UI source, owner, CLI and control method, platform availability, read/write risk, prerequisites, verification, undo and test ID. Map equivalent UI gestures to the same operation.
- [x] Mark true platform gaps and the exact human step for OS-protected actions. Include lifecycle and destructive actions in coverage. Record explicit approval of the feature scope before design.

**Done when** every user action maps to an operation or a justified platform or human step, both parent roadmaps agree, and feature approval is recorded. Run D.

**Execution** One documentation session. Stage 2 depends on this decision.

### 2. Specify the common contract and safety rules

- [x] Extend [control design](../design/09-wayforkctl.md), [rule testing](../design/07-rule-testing.md) and [Windows deltas](../design/08-windows.md). Reconcile routing with [F24 precedence](../design/03-routing.md#ordered-route-projection). Keep examples synthetic.
- [x] Specify one versioned operation catalog consumed by both CLIs. Define arguments, constraints, prerequisites, effects, permission scope, result codes, error recovery, verification, undo and examples. Keep a compact index and per-operation schema.
- [x] Define capabilities for each required component, parser negotiation before writes, old/new version pairs, stdout JSON for success and errors, exit mapping and bounded pagination. Preserve old command shapes, log JSON lines and macOS exit codes 0–3.
- [x] Specify state preconditions bound to query, resource ID, operation and relevant configuration. Define retry after lost replies, expiry, no-op behavior, guarded change IDs and the allowed actions for pending, failed and recovered changes. Keep request IDs, state references and change IDs distinct.
- [x] Define how every connectivity edit previews effects with `--dry-run`, verifies its own goal, checks agent reachability and rolls back. Preserve the 60 s default. For pure retry and irreversible side effects, declare the actual recovery limits.
- [x] Specify protected input, redaction, same-user IPC, request limits, lock-screen behavior and explicit authorization for disruptive operations. Agree on shared examples and acceptance cases A–H. Record design approval.

**Done when** the tracker example, no-permission path, rollback and old-client behavior can be followed entirely from the approved contracts. Run D and parse every JSON example.

**Execution** One design session after stage 1. Stage 3 begins only after design approval.

### 3. Make the installed macOS CLI self-describing

- [x] Bundle the operation catalog. Add synthetic contract cases under the shared fixture convention. Produce help, argument validation and examples from the same definitions. Check the registry against the actual handlers.
- [x] Implement the help forms above, a capability handshake with the app and version details for the CLI, app and helper. Include task examples for inspection, routing, tunnel management and recovery. Report unavailable operations and why. Keep local help and supported offline reads useful without the app.
- [x] Add structured output and stable failures for the new surface. Keep existing scripts working. Reject unknown or unsupported write parameters before any mutation, including list and network scope.
- [x] Test malformed requests, mixed versions, a stale PATH binary, option-like names, output bounds and redaction. Build argv from typed operation IDs and arguments. Never evaluate shell text from responses. Invoke the built executable against a temporary control endpoint. Never fall through to the live socket.

**Done when** a fresh shell finds a supported operation and its exact schema from help. Every advertised example parses and unsupported write combinations produce zero writes. Run D, M and C.

**Execution** Sequential after stage 2. Freeze shared fixtures before Windows consumption.

### 4. Explain a destination on macOS

- [x] Add read-only `doctor` for host or IPv4, optional calling process and transport. Keep DNS lookups, HTTPS probes and state changes out of the default invocation.
- [x] Extend the production trace to retain matching skipped rules and reasons. Respect Direct priority, list order, pins, follow-default, app/IP filters, group availability, missing secrets and built-in exceptions. Surface policy or DNS uncertainty explicitly.
- [x] Compare configured intent to a confirmed runtime plan generation. Report stale or unavailable plans. Simulate a single enable against the same rule projection and report its side effects without changing the store.
- [x] Provide narrowly filtered, short-lived observations through the app and helper. Correlate new connections by destination, process if known, transport, generation and time. Reject pre-change flows and ambiguous concurrent matches. Include group and actual member when available.
- [x] Expose the existing host probe as an explicit action. Respect block policy and show the forced exit. Keep forced probes, sampled traffic and the original request distinct. Suppress unsupported action suggestions until their handlers are available.

**Done when** the read-only parts of A, B and C resolve to the expected rule, skipped reason, effective route and observed state. A standalone doctor call causes zero network requests to the target and zero writes. Run M and C.

**Execution** Sequential after stage 3. This owns route evidence for the next stage.

### 5. Restore tracker access on macOS with rollback

- [x] Add guarded tunnel enable and disable using a field-level `StoreEdit` inverse. Accept IDs and unique names, return IDs in suggestions, support preview and idempotent no-op. Reject stale or expanded impact before any write.
- [x] Extend the existing single pending journal with a change ID, deadline and recovery state. Persist the inverse before apply. Keep the 60 s default. Reject `--confirm-within 0` in the guarded interface. Old bare confirm/revert may resolve legacy edits only. Block writes on an unreadable journal and give recovery instructions.
- [x] Reuse the app's validated update and apply path. Await the right daemon reply and a fresh status for that operation. Distinguish accepted, applied, connected, target verified and confirmed. Bound `--wait` by transport and rollback budgets. Support status lookup by a caller-known request ID after a lost reply.
- [x] Make reconnect report helper failures and the actual effect. Differentiate OpenVPN/Xray retries from resetting native probe failures. A disabled tunnel requires enable. Missing credentials must yield an actionable result without modal UI.
- [x] Verify explicit revert, expiry, process interruption, sleep/wake, GUI edits, journal write failure and recovery before the first apply. Reconcile a still-running helper with the restored store. Report rollback failure until runtime and persistence agree.
- [x] Exercise the tracker transcript through the built CLI and an isolated app/control integration test. Check the original read, separate agent round trip, matching post-change evidence and confirmation by ID. Save the first native result for stage 12 when a test Mac is available.

**Done when** A–E pass in isolation. Only the selected profile changes on success. Failure restores the previous route or reports an unresolved recovery with durable evidence. Run D, M and C.

**Execution** Sequential after stage 4. This is the first usable macOS workflow. Keep locked-device acceptance separate from the automated result.

### 6. Connect the Windows CLI to the owning Flutter app

- [ ] Add a local per-user, per-session control endpoint started by the owning Flutter instance after recovery. Keep service IPC for existing service operations. Never give the service ownership of source rules or user secrets.
- [ ] Restrict the new pipe to the expected local user and session. Verify peer identity, reject remote clients, bound messages and timeouts, and handle app exit, reconnect and a second instance without hanging Flutter.
- [ ] Add the Go CLI client, help, negotiation, structured errors and source-state reads. Preserve existing service-only commands with their original shapes and access boundaries. Never translate an unavailable app command into a raw service apply.
- [ ] Run shared examples through Go and Dart. Test missing or older Flutter, an absent service, wrong session, partial frames, concurrent requests and rejected peers. Verify the real pipe on a Windows VM.

**Done when** a same-session CLI reads the correct store through Flutter, mismatched peers get no data, and legacy service diagnostics still work. Run W, C and V for the pipe.

**Execution** After stage 3, independent of stages 4–5 once the catalog is stable. Coordinate shared fixture edits with one owner.

### 7. Deliver the tracker workflow on Windows

- [ ] Extend Dart trace and the app model to explain skipped and active exits. Reuse Go applied-plan explain, connection data and the service probe where applicable. Preserve Windows path matching and TCP/UDP differences.
- [ ] Implement the same journal, preconditions, deadline, confirm/revert by ID, enable/disable, retry and bounded wait in the owning app. Serialize with existing applies and durably finish recovery before reconnecting the service.
- [ ] Distinguish logged-in but locked, absent tray app, missing service and protected-store failure. Avoid dialogs and privilege escalation in unattended paths.
- [ ] Replay A–E with the same semantic expectations as macOS. Cover service disconnect during apply and Flutter restart with the service still routing.

**Done when** identical inputs yield the same action and safety outcome on both clients except documented platform differences. A Windows VM demonstrates apply, deadline rollback and recovery. Run W, C and V.

**Execution** After stages 5 and 6. Reuse the approved contract and fixtures.

### 8. Control rules, lists, groups and the default route

- [ ] Cover list creation, editing, routing, pause, visibility, reorder and deletion. Cover rule creation, matching mode, app/IP addresses, transport, note, enable, pin/unpin, move, multi-select reorder and removal.
- [ ] Add group creation, rename, policy, member changes and order, enable, delete, active member and default exit including Direct. Preserve existing off, unavailable and runtime-down semantics.
- [ ] Implement the same operations on both apps via existing validators. Keep legacy rule commands scoped. Preview affected rules, inherited and pinned routes, cascades and effective before/after paths.
- [ ] Use a single logical change and guarded undo for a bulk request. Restore exact IDs, membership, priority and bindings. Preserve intervening GUI changes. Test duplicate patterns across lists and group removal affecting the default.

**Done when** the routing rows in F pass on both clients. CLI and GUI operations on equivalent stores yield equivalent ordered routes, DNS behavior and undo outcomes. Run M, W and C.

**Execution** After stages 5 and 7. Settle shared semantics before the second platform consumes each case.

### 9. Control settings, DNS, blocking and local proxies

- [ ] Cover launch at login, connect on launch, automatic reconnect, notifications, log detail and retention. Return effective OS state or an exact user action when the OS refuses.
- [ ] Cover system resolver override, direct and per-tunnel DNS, block-list state, exceptions and counters, and proxy enable/port for tunnels and groups. Validate values with the existing models.
- [ ] Preview actual effects, including resolver replacement, lost access, port conflicts and engine restart. Guard connectivity changes. Verify applied settings, DNS state and bound proxy availability. Treat deferred or failed side effects explicitly.
- [ ] Test port-in-use fallback, ineffective DNS override, invalid resolvers, missing block asset, rollback and a login-item permission denial. Keep file pruning outside reversible previews.

**Done when** all settings cases in F and G pass on both platforms. A stored preference with a failed runtime effect cannot return verified success. Run M, W, C and V for OS effects.

**Execution** After stage 8. This shares the app settings and apply paths with routing.

### 10. Manage tunnel definitions, protected input and backups

- [ ] Cover profile inspection, naming, creation, replacement, credential updates, import and deletion for every supported kind. Include files, links and subscriptions. Report unsupported formats and platform differences before writing.
- [ ] Accept sensitive input through protected channels such as stdin or a user-selected private file. Avoid command arguments, process listings, stdout, logs, examples, temporary plaintext and rollback journals. Provide precise handoff for interactive credentials and secret-bearing exports.
- [ ] Cover sanitized export, import preview, merge and replace. Show conflicts, skipped items, cascading group/rule/default changes, local proxy effects and irreversible losses. Bind explicit destructive authorization to that exact preview.
- [ ] Stage protected changes in Keychain or DPAPI. Defer irreversible removal until confirmation, recover from partial writes and preserve old secrets on failure. Refuse an unsafe operation before mutation when recovery cannot be guaranteed.
- [ ] Test synthetic secrets through parsing, errors, diagnostic bundles, journal recovery, GUI edits, access-denied and disk-write failures. Verify merge/replace compatibility with existing export versions.

**Done when** G passes on both clients. Tests prove that the declared recovery boundary works and synthetic secrets stay out of public output and unprotected storage. Run M, W, C and V for protected storage.

**Execution** After stage 9. Keep destructive and protected operations separate from simple profile enablement.

### 11. Complete diagnostics, recovery and installed discovery

- [ ] Cover filtered logs, failed and recent hosts, routing or hiding a row, exit stats, resets, live connections, single and batch tests, and sanitized diagnostics. Support bounded queries and disclose sampling, missing data and redaction limits. Withhold sensitive lines if redaction is unavailable.
- [ ] Cover app status, turn on/off, quit, guide and window actions, helper/service health and recovery. Separate operator-only commands from suggested agent actions. Expose status and exact handoff for OS consent, privileged repair and interactive UI.
- [ ] Never suggest global stop, quit, restart, reinstall, raw daemon apply or unredacted export as an access fix. Keep operator actions explicit and independently authorized. Exercise disruptive actions only in disposable environments.
- [ ] Check the shipped CLI paths and matching catalog versions in both packaging flows. Update README, project discovery instructions and a minimal opt-in agent skill example. Keep the installed help sufficient. Do not edit the maintainer's personal skills, PATH or agent settings.
- [ ] Reconcile the stage 1 matrix against registered handlers and tests. Fail the coverage check on missing operations, promises without a handler, stale examples or unclassified platform gaps.

**Done when** every inventory row has a verified operation or a specific justified handoff. A clean shell can discover relevant commands without the repository, a skill or a developer build. Run D, M, W and C.

**Execution** After stage 10. The final coverage review includes all prior operation families.

### 12. Prove the workflow with fresh agents on both desktops

- [ ] Use coordinated builds already provisioned on an isolated Mac and Windows VM. Record exact package, executable, app, helper/service and catalog versions. Check installed paths and test an intentionally incompatible pair without mutating state.
- [ ] Run A–H from clean sessions with no repo instructions, hints, saved tunnel names or skill. Give only the goal, the CLI name, target, original safe read and permission scope. Use a separate test harness for GUI comparisons and injected failures. Repeat discovery with the minimal skill outside the repo.
- [ ] Lock the desktop with saved credentials accessible, then repeat with user interaction required. Check fresh traffic evidence and the original response. Verify that unrelated rules, tunnel settings and final pending state match the expected outcome.
- [ ] Record deadline recovery with the caller gone and app recovery with an interrupted journal. Compare persisted state and effective routing. Record any transient engine restart and impact on other traffic.
- [ ] Attach sanitized command sequences, results, unexpected agent choices and remaining platform gaps to the checkpoint. Reconcile both parent roadmaps and design notes. Keep packaging evidence distinct from permission to publish.

**Done when** both native runs satisfy A–H, with no unauthorized action or invented command, no unresolved coverage gap and no residual change after failed verification. Run D, M, W, C and V.

**Execution** After stage 11. Earlier native results can be reused only for the same tested build and behavior. Missing equipment leaves the corresponding live gate open.

## Acceptance cases

Use invented profiles, domains under `example.com`, controlled test endpoints and
disposable stores. Generate opaque test IDs at runtime. Never copy a real configuration.
For each case record observed state, calls, side effects, result code and final state.

| ID | Setup and action | Passing observation |
|---|---|---|
| A | Locked desktop, one disabled Office profile, existing tracker rule, accessible saved credentials, permission to connect | First diagnostic identifies the rule and exact profile. One enable, bounded wait, original read, new matching route evidence and independent agent round trip precede ID-bound confirm. No new rule, no unrelated edit, no pending change. |
| B | Connected Office, failing public probe. Test a working tracker, a failing tracker and a tracker returning 403 | Three distinct results. No blind reconnect. A forced probe never proves the route of the original request. Absence of a sample stays unknown. |
| C | Vary Direct priority, paused lists, missing secrets, app precedence, TCP vs UDP, group member, duplicate names, block policy and old plan | Correct winning and skipped rules, or explicit uncertainty. With no authorization, no write. A changed winning rule invalidates the previously suggested action. |
| D | Drop the reply, lose agent connectivity, expire the deadline, race confirm with a GUI edit, restart the test app, or leave a stale journal | No duplicate edit or confirmation of a newer change. Store and runtime converge after recovery. Keep newer GUI edits. Journal corruption and failed persistence are visible and block further writes. |
| E | Credentials require interaction, app absent, service unavailable, unsupported method, helper refuses reconnect or wait expires | Bounded response with a stable reason, exact next step and remaining pending status when relevant. No modal hang, privilege workaround or unscoped retry. |
| F | Edit lists, app/IP rules, groups, defaults, DNS and proxies via GUI and CLI on equivalent stores, then undo | Same projected routes and effects. Undo preserves IDs, order, pins, unrelated settings and intervening user changes. |
| G | Preview and cancel a destructive action. Fail a secret write mid-import, reject an OS setting and inspect exported diagnostics | No effects on preview or cancel. Preserve recoverable state, report partial failure and prevent secret disclosure across outputs, journals and diagnostic files. |
| H | Clean shell, mixed binary versions, unsupported operation, hostile display names and a long log | A user task leads to one applicable next step or a justified stop. All returned commands parse against the advertised version. No evaluation of display strings, full-store dump or secret disclosure. |

## Verification

Run from the repo root unless a directory is shown. Use the pinned toolchains and
[shared fixtures](../../fixtures/README.md). Run tests against disposable endpoints only.
Do not regenerate unrelated goldens. Never run release scripts as checks.

**D — documentation.** Run `git diff --check` and inspect new untracked Markdown too.
Resolve relative links, parse fenced JSON, check stage dependencies, examples, matrix
coverage and the parent phase decisions. Recheck declared commands against actual help
as each implementation lands.

**M — macOS.** Use the [CI build](../../.github/workflows/ci.yml) and the CLI package.

```sh
scripts/format.sh --lint
swift test --package-path macos/WayforkCore
swift build --package-path macos/WayforkCore --product wayforkctl
xcodebuild -project macos/Wayfork.xcodeproj -scheme Wayfork -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO build
```

**W — Windows.** Match [Windows CI](../../.github/workflows/ci-windows.yml).
Run these in a shell with the pinned tools. Run the final build in Windows.

```sh
(cd windows/service && gofmt -l . && go vet ./... && go test ./... && GOOS=windows go build ./...)
(cd windows/app && dart format --output=none --set-exit-if-changed . && dart analyze --fatal-infos && flutter test)
```

Require empty `gofmt -l .` output. In Windows also run `flutter build windows --release`
from `windows/app` and `go build -o bin/ ./cmd/...` from `windows/service`.

**C — executable contract.** Stages 3 and 6 introduce the following test entry points.
Use the applicable platform until both exist. Require nonzero test counts and assertions
on stdout, stderr, exit status, parsed argv, call sequence and final state. Exercise the
built executable via isolated IPC, including the production app handler or its test host.
A parser-only mock cannot prove app behavior.

```sh
swift test --package-path macos/WayforkCore --filter AssistantContract
(cd windows/service && go test -count=1 -v ./cmd/wayforkctl -run AssistantContract)
(cd windows/app && flutter test test/app/assistant_contract_test.dart)
```

**V — native verification.** Use an authorized disposable test environment with matching
signed components where required. Select the scenarios named by the stage. Record OS,
versions, lock state, before/after state and sanitized observations. Exercise real service
IPC and a controlled network target. A cross-build, simulated timer or unlocked session
cannot certify a locked desktop. No test may interrupt the maintainer's active Wayfork.

## Executor prompts

Use this common preamble plus one stage prompt. Include the current checkpoint, approved
decisions and the stage's exact **Done when** and **Verification** sections in the handoff.

```text
Work in the Wayfork repository root. Verify pwd, git status and HEAD first.
Read ../CLAUDE.md, CLAUDE.md, README.md, applicable local instructions,
~/.codex/WORKFLOW.md, the applicable role and docs/roadmap/wayforkctl-full-control.md.
Follow its named stage only. Verify code paths and accepted prerequisites before edits.
Keep project content in English. Preserve unrelated work and generated Flutter files.
Use synthetic inputs and isolated endpoints. Never control the maintainer's running VPN.
No commit, push, installation, release or external messages without explicit authorization.
Leave acceptance boxes for independent review. Report changes, deviations, exact checks,
missing evidence, blockers and next action.
```

### Stage 1

```text
Map UI actions to platform owners and test IDs. Start with App/Views/Popover/PopoverView.swift:90,
App/Views/Settings/GeneralSettingsView.swift:21, Dart/app/services/tray_menu.dart:247 and
Dart/app/ui/pages. Reconcile both parent feature lists with F21. Docs only. Run D.
```

### Stage 2

```text
Specify versioned discovery, state, effects, verification and recovery. Trace
Core/Control/ControlProtocol.swift:19, Commands.swift:235, Go/internal/ipc/server.go:79 and
the linked designs. Write the mixed-version decision table and A–H examples. Run D.
```

### Stage 3

```text
Implement the catalog and macOS discovery at wayforkctl/main.swift:10, Commands.swift:176,
Core/Control/ControlSocket.swift:67 and App/Model/AppModel+Control.swift:56.
Build the isolated AssistantContract cases alongside ControlTests.swift:217. Run D, M, C.
```

### Stage 4

```text
Implement doctor using Core/Rules/RuleTrace.swift:76, RuleValidator.swift:197,
App/Model/AppModel+Probe.swift:171, macos/Daemon/TrafficSampler.swift:113 and
macos/Daemon/XPCService.swift:116. Prove skipped rules and evidence freshness. Run M, C.
```

### Stage 5

```text
Implement guarded tunnel changes using Core/Control/StoreEdit.swift:6,
App/Model/AppModel+Control.swift:351, AppModel.swift:367,482,866,920 and
macos/Daemon/Supervisor.swift:188. Exercise A–E through the built CLI. Run D, M, C.
```

### Stage 6

```text
Add the Windows app endpoint and Go client. Start at Dart/main.dart:41,
Dart/app/model/app_model.dart:497, Go/cmd/wayforkctl/main.go:23 and
Go/internal/ipc/pipe_windows.go:19. Keep the service ACL separate. Run W, C and pipe V.
```

### Stage 7

```text
Port the accepted tracker flow to Dart/core/rules/rule_trace.dart:81,
Dart/app/model/app_model_tunnels.dart:417, app_model.dart:1091 and
Go/internal/service/supervisor.go:208,337. Replay A–E and recovery. Run W, C, V.
```

### Stage 8

```text
Implement ordered routing operations from App/Model/AppModel+Rules.swift:101,
AppModel+Groups.swift:74, AppModel.swift:293, Dart/app/model/app_model_lists.dart:92
and app_model_groups.dart:97. Exercise F, including stale bulk undo. Run M, W, C.
```

### Stage 9

```text
Cover preferences and runtime effects from App/Model/AppModel.swift:1038,
AppModel+BlockList.swift:28, AppModel+LocalProxy.swift:9, Dart/app/model/app_model.dart:1369
and app_model_features.dart:89,184. Test F and G. Run M, W, C and OS checks V.
```

### Stage 10

```text
Trace App/Model/AppModel+Tunnels.swift:135,420, AppModel+ImportExport.swift:61,
Dart/app/model/app_model_import_export.dart:89 and app_model_tunnels.dart:99,433.
Handle protected input and destructive impact before writes. Run G with M, W, C, V.
```

### Stage 11

```text
Close uncovered rows, including App/Model/AppModel+Failed.swift:40,
App/Services/DiagnosticsExporter.swift:29 and Dart/app/services/diagnostics_exporter.dart:37.
Inspect scripts/release.sh:162 and scripts/release-windows.ps1:272 without running them.
Test installed discovery and operation coverage. Run D, M, W, C.
```

### Stage 12

```text
Use the stage 1 matrix and stage 2 contract to run A–H on provisioned test desktops.
Record exact binaries, fresh agent transcripts, original request outcomes, rollback and
unchanged state. Recheck the checkpoint and both parent roadmaps. Run D, M, W, C, V.
```

## Risks and assumptions

- **Discovery outside the repo.** A shell cannot infer that Wayfork is installed from an arbitrary timeout. Provide an opt-in skill trigger and a documented executable path. The help-only test starts with the binary name.
- **Changing one tunnel can reset connections.** `macos/WayforkCore/Sources/WayforkDaemonCore/ReconcilePlanner.swift:76` can select an engine restart. Preview this effect. Unchanged settings do not guarantee uninterrupted sessions.
- **A short request can escape sampling.** Require evidence of a new matching flow for the tracker acceptance case. If the client cannot establish it in time, report uncertainty and allow rollback. Never relabel a forced probe as the actual path.
- **The app owns today's timer.** While the app is down, a durable inverse alone cannot enforce the wall-clock deadline. Test loss of the agent separately from app failure. Verify the restored runtime on relaunch and document this limit in help.
- **Mixed versions and privacy.** Keep app-owned source writes and existing daemon trust boundaries. No new network listener, MCP server, embedded language model or mobile work is assumed. The interface must never turn labels or log text into shell programs.

## Working order and checkpoint

Stages 1 → 2 → 3 establish the shared contract. Then 4 → 5 and 6 can proceed independently.
Stage 7 joins 5 and 6. Run 8 → 9 → 10 → 11 → 12 in order where shared owners overlap.
When native evidence is unavailable, keep affected boxes open and continue independent
authorized work. Each accepted stage updates this checkpoint with changes, evidence,
attempts, unresolved checks, runtime metadata if applicable and the next concrete step.

- **Last accepted** Stage 5 (2026-12-20). First usable macOS outcome complete: guarded
  `tunnels.enable`/`tunnels.disable` with field-level `StoreEdit.setTunnelEnabled` inverse,
  ID-bound `ControlJournal` (`0600`, `JOURNAL_CORRUPT` write block without deletion),
  `ControlChangeEngine` (preconditions, `--dry-run`, `NO_CHANGE`, `CREDENTIALS_UNAVAILABLE`
  without modal UI, bounded `--wait`, `changes.inspect --request-id`, `confirm`/`revert <id>`,
  legacy bare confirm/revert isolation, sleep/wake overdue check via `didWakeNotification`,
  relaunch leftover recovery & helper reconciliation), synchronous `tunnels.retry` reporting
  effect/errors, CLI wiring (`GuardedCommands.swift`, `Commands.swift`), and isolated A–E
  contract suite through the built `wayforkctl` binary. Native locked-Mac verification
  remains open for Stage 12.
- **Current** Stages 1–5 accepted (macOS M21 milestone 3–5 box checked). Stage 6 (Windows
  per-user/per-session Flutter control pipe & Go `wayforkctl` client) is next. Stages 6–12
  have not started. No native acceptance runs.
- **Review**
  - Stage 1 (2026-12-17/18): Accepted after Features approval.
  - Stage 2 (2026-12-19/20): Accepted after Design approval.
  - Stage 3 (2026-12-20): Accepted after Review 2 (D, M, C green).
  - Stage 4 (2026-12-20): Accepted (M, C green: 132 daemon + 286 core, 10/10 `AssistantContract`, Release `xcodebuild`).
  - Stage 5 (2026-12-20): Independent review verified `ControlJournal` corrupt-file retention,
    journal-before-store ordering, `--confirm-within 0` rejection, `protocolVersion: 1` vs `2`
    confirm/revert isolation, sleep/wake & helper reconciliation, non-modal credential errors,
    and A–E executable CLI tests; all D, M & C checks green (`git diff --check`, JSON parse,
    `scripts/format.sh --lint`, `swift build --product wayforkctl`, `swift test` 132 daemon +
    296 core = 428 tests, `--filter AssistantContract` 14/14 in 3 suites, Release `xcodebuild`
    `BUILD SUCCEEDED`).
- **Baseline** `main` at `bef099e`, ahead/behind 0/0. Working tree contains accepted Stages 1–5,
  pre-existing dirty F21 note, untracked full-control roadmap/inventory, and three generated
  Windows Flutter files. No commits, pushes, installs, or live Wayfork changes.
- **Preflight only** At that revision, M passed on arm64 (Swift 6.4, Xcode 27,
  129 daemon + 270 core tests, CLI and unsigned Release app build). W on macOS
  passed in a disposable source copy (Go 1.25.5 including Windows cross-build,
  Dart 3.12.2, Flutter 3.44.3, 432 tests with `--no-pub` after including the
  missing example export in the copy). `help --json` returned text on macOS and
  usage on stderr with exit 2 in the host-built Go CLI. No Windows native build,
  signed test desktop, or locked-session evidence. Re-run checks on changed code.
- **Run** Stage 1 started on 2026-12-17. Stages 1–5 were reviewed on 2026-12-18–20.
- **Next** Proceed to Stage 6 (connect Windows Go `wayforkctl` CLI to the owning Flutter app over a per-user/per-session named pipe, preserving legacy service pipe commands; run W, C and pipe V) and Stage 7 (Windows tracker workflow), then Stages 8–12 (remaining operation families, diagnostics privacy gate, installed discovery, and native desktop acceptance).
  - Cross-client verification prompt: "Verify Stages 1–5 in the repository root (`git diff --check`, `scripts/format.sh --lint`, `swift build --package-path macos/WayforkCore --product wayforkctl`, `swift test --package-path macos/WayforkCore`, `swift test --package-path macos/WayforkCore --filter AssistantContract`, Release `xcodebuild`), then execute Stage 6 of `docs/roadmap/wayforkctl-full-control.md`."
