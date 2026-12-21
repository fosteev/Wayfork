# wayforkctl — command line for scripts and coding assistants (F21, F24, F25)

Status: F21 design (2026-09-25), F24 rule-lists extension (2026-11-08); **F25 full-control
design approved 2026-12-20** (F25 Features approved 2026-12-18). Stages and checkboxes: [roadmap/wayforkctl-agent.md](../roadmap/wayforkctl-agent.md)
(F21) and [roadmap/wayforkctl-full-control.md](../roadmap/wayforkctl-full-control.md) (F25).

## Goal

A coding assistant (or a script) running as the logged-in user answers "why does this
site fail" and makes small routing changes without the GUI, with three properties:

1. **Cheap to read.** Logs come back filtered on the machine — by source, level, text and
   time — not as a 5 MB file or 200 unfiltered lines per source.
2. **Cannot lock itself out.** On the maintainer's Mac the assistant's own traffic
   (Cursor, Terminal) goes through Wayfork. A rule change that breaks that connection
   would leave nobody to undo it, so every change made this way is **reverted unless
   confirmed** within a deadline (§ Dead-man confirm).
3. **Never around the app.** The app owns `store.json` and is the only client the daemon
   accepts (`CodeSigningRequirement.client` pins the app's bundle identifier). Changes go
   through the app's own `update` path, the same one the popover uses; the CLI never
   writes `store.json` and never talks to the daemon.

Not a goal: an MCP server (rejected 2026-09-25 — a third interface to maintain in two
languages; assistants with a shell use the CLI directly), adding or editing tunnels
(credentials stay in the GUI), anything that needs admin rights.

## Commands (macOS)

`wayforkctl` stays the executable target of the `WayforkCore` package. `plan` keeps its
developer-mode meaning (05-daemon.md § Developer mode); the new commands:

| Command | Needs the app | Changes state |
|---|---|---|
| `logs [--source S]… [--level L] [--grep T] [--since D] [--tail N] [--json] [--raw]` | no | no |
| `status` | yes | no |
| `failed` | yes | no |
| `rules [--via EXIT]` | yes | no |
| `rules add <pattern> --via EXIT [--network tcp\|udp] [--confirm-within S] [--dry-run]` | yes | yes |
| `rules remove <pattern\|id> [--confirm-within S] [--dry-run]` | yes | yes |
| `log-level <error\|warning\|info\|debug> [--confirm-within S]` | yes | yes |
| `confirm` / `revert` | yes | yes |
| `reconnect <tunnel>` | yes | no (runtime only) |
| `help` | no | no |

`EXIT` and `<tunnel>` are a tunnel or group name (case-insensitive, exact), its id, or
`direct`. Output: `logs` prints text lines by default (`--json` → one JSON object per
line); every other command prints one pretty JSON object, like the Windows `wayforkctl`.
Exit codes: 0 success, 1 the app answered with an error, 2 usage error, 3 the app is not
running (socket missing or refusing) — so a script can tell "Wayfork is not running" from
"you asked for something wrong".

### logs

Reads the files the app already writes (06-logging.md § Storage) — `runtime.log` (every
daemon line the app received) and `wayfork.log` (the app's own lines), plus their rotated
`<name>-<stamp>.log` siblings when `--since` reaches past the current file — so it works
with the app quit and needs no privileges. The daemon's raw copies under
`/Library/Logs/Wayfork/` are root-only and are not read.

- `--source`: `app`, `daemon`, `sing-box`, `openvpn` (every `openvpn:<id>`), `xray` (every
  `xray:<id>`, the process behind a VLESS-over-XHTTP tunnel) or an exact source; repeatable.
  Default: all.
- `--level`: threshold, `error` < `warning` < `info` < `debug`; default `debug` (all).
- `--grep`: case-insensitive substring of the message; repeatable, all must match.
- `--since`: `90s`, `15m`, `2h`, `1d` or an ISO-8601 timestamp; default: no limit.
- `--tail`: the last N matching lines; default 100, `0` = no cap.
- Lines from both files are merged by timestamp (stable for equal stamps).
- **Redaction** (default on, `--raw` turns it off): every configured server host and
  literal server address (`HostResolver.serverHosts(in:)` over `store.json`, read-only)
  is replaced by a `server-N` placeholder (numbered in store order, whole tokens only);
  a `# N server address(es) redacted` note on stderr says how many. Resolved server IPs
  that the host names map to are *not* known without a lookup and are not replaced — the
  help text says so. Everything else in a line stays as it is (06-logging.md § Export
  Diagnostics: rewriting log lines beyond exact known strings is too error-prone).

The filter is a pure function in `WayforkCore` (`LogQuery`: parse → filter → merge →
tail → redact), unit-tested on fixed lines; the CLI only finds the files.

### Control socket

The app listens on `~/Library/Application Support/Wayfork/control.sock` (the store's
directory, already mode 0700) while it runs: removed and re-created at launch, mode 0600,
removed at quit. An accepted connection whose peer's effective uid (`getpeereid`) is not
the app's is closed without a reply. Being the same user already allows editing
`store.json` directly, so the socket grants nothing new; it only makes the change go
through validation, apply and the dead-man confirm.

Protocol: one request per connection, newline-terminated JSON both ways, shaped like the
Windows pipe's messages (08-windows.md):

```json
{"id":1,"method":"rules.add","params":{"pattern":"example.com","via":"Work","confirmWithin":60,"dryRun":false}}
```
```json
{"id":1,"result":{"applied":true,"pending":{"secondsLeft":60}}}
```
```json
{"id":1,"error":{"code":"pendingChange","message":"a pending change already exists"}}
```

Methods: `status`, `failed`, `rules.list`, `rules.add`, `rules.remove`, `logLevel.set`,
`confirm`, `revert`, `reconnect`. Error codes: `badRequest`, `notFound`, `invalid`
(`RuleEditing` refused the pattern — its message is passed through), `pendingChange`,
`noPendingChange`, `internal`. Request and reply types are `Codable` in `WayforkCore`
(`ControlRequest`, `ControlReply`, …) and shared by the app and the CLI. A request larger
than 64 KB or not finished within 5 s is dropped.

The server (`ControlServer`, `WayforkCore`, BSD socket + `DispatchSource`, no app
dependencies) takes a handler closure; it is tested end to end against a temporary socket
path. The app side is `AppModel+Control.swift`, which calls the existing `quickAdd`,
`removeRule`, `update`, `reconnect` — no second rule path.

### Replies (no secrets)

- `status`: `on` (desired), the runtime state per tunnel (`id`, `name`, `kind`,
  `enabled`, `state`, `lastError`), groups (`id`, `name`, members, the member in use),
  rule count, log level, the last apply's plan hash and error, and `pending` (below).
  No server addresses, no credentials, no config text.
- `failed`: the Can't reach rows (host, app, tries, reason, exit, last seen) and the
  per-exit counters (F19, F20) exactly as the app holds them.
- `rules.list`: `id`, `pattern`, `match`, `via` (exit name, `direct` for exceptions),
  `enabled`, `note`, `network` (F23; omitted when the rule covers both), in section order
  (Direct, tunnels, groups). That is the route order except that narrowed rules (F23) match
  ahead of the unnarrowed ones of every exit ([03-routing.md](03-routing.md)).

F23 on `rules add`: an absolute path ending in `.app` is an app rule (F10) — the popover's
quick add still never infers one. `--network tcp|udp` narrows an app or IP rule
([01-data-model.md](01-data-model.md) § Network-narrowed rules); with a domain pattern it is
a usage error (exit 2). An existing rule is found by `pattern` + `network`, so
`rules add /Applications/Discord.app --via direct --network udp` adds the narrowed rule
next to `Discord → Work` instead of moving it; the undo inverse removes exactly that rule.
- A change: `{"change": ChangeDescription, "applied": Bool, "applyError": String?,
  "pending": Pending?}` where `applied` is the result of the apply that the change
  triggered (the handler awaits it, 15 s cap); with Wayfork turned off it is `false` and
  `applyError` is `"Wayfork is off; stored only"`.

### Dead-man confirm

- Every state-changing method takes `confirmWithin` seconds: default **60**, range 10–600,
  or `0` to commit without a pending state (scripts that know they are not routed through
  Wayfork; the help text tells assistants not to use it).
- The app keeps **one** pending change: the forward change, its inverse, the deadline and
  a short description. A second change while one is pending fails with `pendingChange`;
  the assistant runs `confirm` or `revert` first.
- `confirm` clears it. `revert`, or the deadline passing, applies the inverse through
  `update` and logs `app WARNING control: reverted "<description>" (not confirmed within
  N s)` (or `(revert requested)`); on the deadline also a user notification *Wayfork
  undid a change made from the command line*.
- Inverses: an added rule → remove that rule id; a rule that `quickAdd` updated (the
  pattern already existed with another target) → restore the old rule value; a removed
  rule → re-insert it at its old position (before the rule that followed it in its group,
  else at the group's end); a log level → the old level. An inverse whose rule is gone or
  already changed by the GUI skips that rule and says so in the log line — the GUI's edit
  wins.
- The pending change is also written to `control-pending.json` next to `store.json` and
  removed on confirm/revert. At launch a leftover file means the app quit before the
  deadline: the inverse is applied before the first apply, with the log line and
  notification. This is what makes "confirm or it goes back" hold across a crash.
- The inverse logic is pure (`ControlChange` in `WayforkCore`: `apply(to: Store)`,
  `inverse`), unit-tested; the app only owns the timer and the file.

The assistant's loop is: change → check that the thing works *and* that it can still
reach its own API (the next tool call succeeding is that check) → `confirm`. If the change
cut it off, it never confirms and the change goes back by itself.

## Commands (Windows)

The Go `wayforkctl` already covers `status`, `diagnostics`, `connections`, `explain` over
the service pipe. F21 adds `logs` with the same flags and output as macOS, built
client-side on `collectDiagnostics` with `tail = 5000` (the service reads the log files,
see `Hub.Tails`): each `<ISO-8601> <LEVEL> <message>` line of each source file is parsed,
filtered, merged and cut exactly as above; the filter is a pure function in
`internal/core`. No redaction on Windows yet (the CLI would need the app's store; recorded
as an open item). This revisits the WM18 decision that dropped a `logs` command: the
diagnostics tail is unfiltered — 200 lines per source — which is exactly the token cost
F21 exists to remove; no new service method is added.

F23: `explain` gains `--network tcp|udp`; the planned route rules carry their `network`
and a narrowed rule matches only a query with that network. Without `--network` the reply
is evaluated for both and, when the two answers differ, carries both
(`{"tcp": …, "udp": …}`); otherwise it keeps today's shape.

Rule changes on Windows would need a control channel into the Flutter app (the service
never sees rules in source form); that is a separate milestone, not part of F21.

## Discovery

- `wayforkctl help` prints the command table above and a short *For assistants* block:
  read with `logs`, change with the default `--confirm-within`, confirm after checking,
  never `--confirm-within 0`, never quit or restart Wayfork.
- The repository's `CLAUDE.md` has a *Diagnostics* section with the same rules and the
  build command, so an assistant working in the repo learns about the tool at session
  start.
- Release builds ship the binary at `Wayfork.app/Contents/Resources/bin/wayforkctl`
  (universal, signed like the other bundled binaries, identifier `com.wayfork.bin.wayforkctl`);
  README tells users to link it into their `PATH`. Development: `swift build -c release
  --package-path macos/WayforkCore --product wayforkctl` →
  `macos/WayforkCore/.build/release/wayforkctl`.

## Rule lists (F24)

macOS source-rule control extension; implementation and acceptance are tracked in the
[rule-lists roadmap](../roadmap/rule-lists.md). Existing commands keep their dead-man
confirmation defaults. Windows gains generated-plan compatibility/`explain` support,
not source-list mutation commands.

| Command | Effect |
|---|---|
| `wayforkctl lists [--json]` | List ID/name, declared target, resolved exit, enabled/menu flags, row count, user priority |
| `wayforkctl lists set <list> --via <exit\|default>` | Set one list's target; `default` means Same as Everything else |
| `wayforkctl rules add <pattern> --list <list>` | Add/update within the selected list, inheriting its route |
| `wayforkctl rules add <pattern> --list <list> --via <exit>` | Add/update a pinned concrete override in that list |

`<list>` is UUID or unique case-insensitive name; UUID wins. Missing/ambiguous selection is
an error, never an arbitrary first match. `direct` is an explicit exception; `default`
is the dynamic follow-default binding and is valid for list target setting only. Concrete
exit names/IDs keep existing resolution rules. `lists.set` is one pending transaction and
one apply, with `--dry-run`/`--confirm-within`/confirm/revert behavior like `rules.add`.
No new `--confirm-within 0` usage for assistants.

Protocol adds `lists.list`, `lists.set`; `rules.add` accepts `list`. Replies expose list
ID/name, declared list target, resolved exit, inheritance/pin, list/row priority and current
inert warning. `rules.list` keeps row ID/pattern/match/enabled/note/network and adds list
identity plus override/inherited binding; print exception-tier order then user list/row
order, with paused rows visibly inactive. Do not claim the old section order is runtime
order in F24. `explain` uses generated row references, transport filters and outbounds;
Windows needs no access to source list names to retain correct routing answers.

Legacy `rules add … --via <exit>` chooses the first list explicitly bound to that exit,
creating an exit-named list when absent. It never selects a follow-default list just
because today's default equals the requested exit. Legacy updates are scoped to the
chosen list; duplicate patterns elsewhere are not silently moved. Row lookup includes
normalized match/pattern/network and list identity. `--list` without `--via` clears an
existing pin in that list; with `--via` sets it. Error/help text makes that effect explicit.

Pending inverses restore exact list binding or row value/membership/order, not a guessed
exit cache. List switch inverse restores only if its forward binding still matches; a
newer GUI edit wins. Include a newly created implicit list in the inverse, removing it
only if unchanged and empty after row rollback. Reinsert a removed row relative to its
list neighbor, otherwise at that list's end; if its list was deleted by the GUI, skip and
log rather than resurrecting a deleted list. Persist inverse state in the pending file
for launch rollback, including old fields needed for crash recovery. One pending change
at a time remains the rule. Old-app unknown-method/unsupported-list responses must fail
clearly; never retry by performing a global unscoped rule update.

---

## Full control through wayforkctl (F25)

> Feature scope approved 2026-12-18 ([M21](../ROADMAP.md#m21--full-control-through-wayforkctl-f25),
> [WM23](../ROADMAP-windows.md#wm23--full-control-through-wayforkctl-f25)); design status
> **approved 2026-12-20**. Platform-specific Windows transport and service
> deltas live in [08-windows.md](08-windows.md#full-control-through-wayforkctl-f25);
> `doctor` precedence and simulation rules live in
> [07-rule-testing.md](07-rule-testing.md#f25-doctor-and-cli-diagnostics).

### 1. Versioned Operation Catalog & Discovery

Both the macOS Swift CLI (`macos/WayforkCore`) and the Windows Go CLI (`windows/service/cmd/wayforkctl`)
bundle one shared, versioned machine-readable operation catalog (`catalogVersion` + `schemaVersion`),
sourced from shared fixtures (`fixtures/wayforkctl/`).

- **Task-oriented `wayforkctl help` (offline):** The first lines let a caller choose by task:

```text
Can't reach a host?   wayforkctl doctor HOST --json
Check a specific app  wayforkctl doctor HOST --process PATH --network tcp --json
List capabilities     wayforkctl help --json
Inspect one operation wayforkctl help tunnels.enable --json

doctor reads local state. Follow next only within the user's authorization.
Verify the original request and your own connection before confirming any change.
```

- **Compact catalog index (`wayforkctl help --json`):** Works offline without the app; lists
  `schemaVersion`, `catalogVersion`, `cliVersion`, `platform`, and compact operation summaries
  (`id`, `family`, `method`, `cli`, `risk`, `platforms`, `summary`). If the app is running,
  callers merge it with `capabilities` to see live support.
- **Per-operation schema (`wayforkctl help <op> --json`):** Returns the full operation contract:
  `id`, `cli` (typed argv spec, positional/flag/separator rules), `method`, `family`, `summary`,
  `arguments`, `constraints`, `prerequisites`, `capabilitiesRequired`, `platforms`, `risk`,
  `effects`, `permissionScope`, `resultCodes`, `errorRecovery`, `verification`, `undo`, and
  `examples` (always typed `argv` arrays, never shell strings to `eval`).

```json
{
  "schemaVersion": 1,
  "ok": true,
  "code": "OK",
  "catalogVersion": "2026.12.18-f25",
  "cliVersion": "1.0.0-f25",
  "platform": "macos",
  "operation": {
    "id": "FC-022",
    "method": "tunnels.enable",
    "family": "tunnels",
    "summary": "Enable a disabled tunnel profile with impact preview and dead-man rollback.",
    "cli": {
      "command": ["tunnels", "enable"],
      "positionals": [{"name": "id", "type": "tunnelRef", "required": true}],
      "flags": ["--if-state", "--dry-run", "--wait", "--confirm-within", "--request-id", "--json"]
    },
    "arguments": [
      {"name": "id", "in": "positional", "type": "tunnelRef", "required": true, "note": "UUID or unique case-insensitive name (UUID wins; suggestions emit UUIDs)"},
      {"name": "--if-state", "in": "flag", "type": "string", "requiredForWrite": true},
      {"name": "--dry-run", "in": "flag", "type": "bool", "default": false},
      {"name": "--wait", "in": "flag", "type": "duration", "default": "20s", "max": "30s"},
      {"name": "--confirm-within", "in": "flag", "type": "int", "default": 60, "min": 10, "max": 600},
      {"name": "--request-id", "in": "flag", "type": "string", "required": false}
    ],
    "constraints": [
      "Rejects --confirm-within 0 on F25 guarded writes (BAD_REQUEST).",
      "Refuses if a pending guarded change already exists (PENDING_CHANGE_EXISTS)."
    ],
    "prerequisites": ["app_running", "helper_ready", "secrets_accessible_if_required"],
    "capabilitiesRequired": ["tunnels.enable", "guarded_changes_v1"],
    "platforms": ["macos", "windows"],
    "risk": "C",
    "effects": {
      "mutatesStore": true,
      "mayRestartEngine": true,
      "guardedRollback": true,
      "defaultRollbackSeconds": 60
    },
    "permissionScope": "permission_to_enable_configured_tunnel",
    "resultCodes": [
      "TUNNEL_CONNECTED",
      "DRY_RUN_PREVIEW",
      "STALE_STATE",
      "IMPACT_CHANGED",
      "PENDING_CHANGE_EXISTS",
      "CREDENTIALS_UNAVAILABLE",
      "JOURNAL_CORRUPT"
    ],
    "errorRecovery": {
      "STALE_STATE": "Re-run read/doctor to refresh stateRef.",
      "CREDENTIALS_UNAVAILABLE": "Follow user_action to unlock Keychain/DPAPI or enter credentials in GUI."
    },
    "verification": [
      "Retry original safe read in the caller client.",
      "Run doctor TARGET --after-change CHANGE_ID --json for fresh route evidence.",
      "Run confirm CHANGE_ID --json in a separate agent round trip."
    ],
    "undo": {
      "type": "inverse",
      "description": "Restores prior enabled=false flag while preserving unrelated store/GUI edits.",
      "command": ["wayforkctl", "revert", "<change-id>", "--json"]
    },
    "examples": [
      {
        "description": "Preview enabling a tunnel",
        "argv": ["wayforkctl", "tunnels", "enable", "00000000-0000-4000-8000-000000000001", "--dry-run", "--json"]
      },
      {
        "description": "Enable with state precondition and bounded wait",
        "argv": ["wayforkctl", "tunnels", "enable", "00000000-0000-4000-8000-000000000001", "--if-state", "sr_v1_9a4f2c10", "--wait", "20s", "--json"]
      }
    ]
  }
}
```

#### Inventory coverage across `FC-001`..`FC-135`

Every row of [wayforkctl-operations.md](../roadmap/wayforkctl-operations.md) maps to an F25 operation family, a preserved legacy command, or an explicit human-only / platform-gap entry:

| Family | Inventory IDs | Operations & platform/human classification |
|---|---|---|
| `help` / `capabilities` | `FC-001`, `FC-132` | `help`, `help --json`, `help <op> --json`, `capabilities`, per-write `--dry-run` (`FC-132`). |
| `status` / `routing` / `app` | `FC-002`–`FC-005`, `FC-055` | `status` (`FC-002`), `routing.on` (`FC-003`), `routing.off` (`FC-004`, operator-only), `app.quit` (`FC-005`, operator-only), `routing.default-set` (`FC-055`). |
| `recovery` | `FC-008`–`FC-012`, `FC-020` | `recovery.status` (`FC-008`), `recovery.install-helper` (`FC-009`, macOS-only), `recovery.reinstall-helper` (`FC-010`, macOS operator-only), `recovery.approval` (`FC-011`, macOS `user_action`), `recovery.repair` (`FC-012`, Windows `user_action`), `recovery.store` (`FC-020`, read + human backup reveal). |
| `doctor` / `connections` / `watch` | `FC-013`–`FC-015` | `doctor` (`FC-013`), `connections` (`FC-014`), `watch` (`FC-015`). |
| `applications` / `ui` | `FC-016`–`FC-019`, `FC-130`, `FC-131` | `applications.list` (`FC-016`, Windows running-app picker; macOS uses `.app` path validation), `ui.reveal` (`FC-017`), `ui.window` (`FC-018`), `logs.location` (`FC-019`), `ui.view` (`FC-130`, inspect/trace filters substitute), draft/dialog cancel (`FC-131`, stateless no-op / `subscriptions.cancel` / `probes.cancel`). |
| `tunnels` / `subscriptions` / `proxies` | `FC-006`, `FC-007`, `FC-021`–`FC-044` | `tunnels.retry` (`FC-006`, legacy `reconnect` kept), `tunnels.retry-many` (`FC-007`), `tunnels.inspect` (`FC-021`), `tunnels.enable` (`FC-022`), `tunnels.disable` (`FC-023`), `tunnels.rename` (`FC-024`), `tunnels.import-openvpn` (`FC-025`), `tunnels.replace-openvpn` (`FC-026`), openvpn base-dir option (`FC-027`, private dir/path prereq), `tunnels.import-wireguard` (`FC-028`), `tunnels.replace-wireguard` (`FC-029`), `tunnels.import-link` (`FC-030`, XHTTP macOS-only), `tunnels.replace-link` (`FC-031`, XHTTP macOS-only), `subscriptions.preview` (`FC-032`), `subscriptions.import` (`FC-033`), `subscriptions.cancel` (`FC-034`), `subscriptions.recovery` (`FC-035`, `user_action`), `tunnels.credentials-set` (`FC-036`), `tunnels.passphrase-set` (`FC-037`), `tunnels.credentials-status` (`FC-038`, GUI reveal is `user_action`), `tunnels.export-link` (`FC-039`, private sink / `user_action`), `tunnels.delete` (`FC-040`, preview-bound destructive), `tunnels.dns-set` (`FC-041`), `proxies.set-enabled` (`FC-042`), `proxies.set-port` (`FC-043`), `proxies.inspect` (`FC-044`). |
| `groups` | `FC-045`–`FC-054` | `groups.inspect` (`FC-045`), `groups.create` (`FC-046`), `groups.rename` (`FC-047`), `groups.enable` (`FC-048`), `groups.disable` (`FC-049`), `groups.policy-set` (`FC-050`), `groups.members-add` (`FC-051`), `groups.members-remove` (`FC-052`, explicit delete at min size), `groups.members-reorder` (`FC-053`), `groups.delete` (`FC-054`, preview-bound destructive). |
| `lists` / `rules` | `FC-056`–`FC-080` | `lists.inspect` (`FC-056`), `lists.create` (`FC-057`), `lists.rename` (`FC-058`), `lists.color-set` (`FC-059`), `lists.set` (`FC-060`), `lists.enable` (`FC-061`), `lists.disable` (`FC-062`), `lists.menu-set` (`FC-063`), `lists.reorder` (`FC-064`), `lists.delete` (`FC-065`, preview-bound destructive), `lists.undo` (`FC-066`), `rules.inspect` (`FC-067`), `rules.add` (`FC-068`), `rules.update` (`FC-069`), `rules.network-set` (`FC-070`), `rules.enable` (`FC-071`), `rules.disable` (`FC-072`), `rules.note-set` (`FC-073`), `rules.pin` (`FC-074`), `rules.unpin` (`FC-075`), `rules.move` (`FC-076`), `rules.remove` (`FC-077`), `rules.enable-many` (`FC-078`), `rules.disable-many` (`FC-079`), `rules.remove-many` (`FC-080`, preview-bound destructive). |
| `recent` / `failed` / `exits` / `logs` / `probes` | `FC-081`–`FC-099` | `recent.list` (`FC-081`), `recent.route` (`FC-082`), `recent.hide` (`FC-083`), `failed.list` (`FC-084`), `failed.route` (`FC-085`), `failed.never-block` (`FC-086`), `failed.hide` (`FC-087`), `failed.clear` (`FC-088`), `exits.stats` (`FC-089`), `exits.reset` (`FC-090`), `logs` (`FC-091`), `logs.follow` (`FC-092`), `logs.clear-view` (`FC-093`), `logs.export` (`FC-094`, redacted), `exits.export` (`FC-095`), `probe` (`FC-096`), `probes.batch` (`FC-097`), `probes.cancel` (`FC-098`), `probes.clear` (`FC-099`). |
| `settings` / `blocking` / `backup` / `diagnostics` | `FC-100`–`FC-119` | `settings.inspect` (`FC-100`), `settings.launch-at-login` (`FC-101`, human/admin denial handoff), `settings.connect-on-launch` (`FC-102`), `settings.auto-reconnect` (`FC-103`), `settings.notify-failure` (`FC-104`, human permission handoff), `settings.system-dns` (`FC-105`), `settings.direct-dns` (`FC-106`), `log-level` (`FC-107`), `settings.log-retention` (`FC-108`, irreversible prune), `blocking.status` (`FC-109`), `blocking.set-enabled` (`FC-110`), `blocking.exceptions-add` (`FC-111`), `blocking.exceptions-remove` (`FC-112`), `backup.export` (`FC-113`), `backup.export-private` (`FC-114`, private sink/`user_action`), `backup.preview` (`FC-115`), `backup.merge` (`FC-116`), `backup.replace` (`FC-117`, destructive), `diagnostics.export` (`FC-118`, redacted/withheld raw logs), `diagnostics.export-addresses` (`FC-119`, address opt-in, secrets still stripped). |
| `guide` *(macOS only)* | `FC-120`–`FC-129` | `guide.status` (`FC-120`), `guide.open` (`FC-121`), `guide.progress` (`FC-122`), `guide.skip` (`FC-123`), `guide.finish` (`FC-124`), `guide.close` (`FC-125`), `guide.card-reset` (`FC-126`), `guide.card-dismiss` (`FC-127`), site-pick transaction via `rules.add` + `routing.default-set` (`FC-128`), `FC-129` original-read instruction + separate `probe`. All `guide.*` operations return `PLATFORM_UNSUPPORTED` on Windows until WM20. |
| `changes` (guarded lifecycle) | `FC-133`–`FC-135` | `confirm CHANGE_ID` (`FC-133`), `revert CHANGE_ID` (`FC-134`), `changes.inspect [REQUEST_ID\|CHANGE_ID]` (`FC-135`). Legacy bare `confirm` / `revert` apply only to F21/F24 un-ID'd slots. |

### 2. Component Capabilities, Pre-Write Negotiation & Mixed-Version Decision Table

The CLI exposes `wayforkctl capabilities [--json]`, backed by the app-control `capabilities` RPC:

```json
{
  "schemaVersion": 1,
  "ok": true,
  "code": "OK",
  "cliVersion": "1.0.0-f25",
  "appVersion": "1.0.0-f25",
  "helperVersion": "1.0.0-f25",
  "protocolVersion": 2,
  "catalogVersion": "2026.12.18-f25",
  "platform": "macos",
  "supportedOps": ["doctor", "tunnels.enable", "guide.status", "confirm", "revert", "changes.inspect"],
  "unavailableOps": [
    {"op": "recovery.repair", "reason": "PLATFORM_UNSUPPORTED", "detail": "Windows MSI repair only; macOS uses recovery.reinstall-helper"}
  ]
}
```

- **Mandatory pre-write negotiation:** Before sending **any** mutating RPC (`S`, `C`, `P`, `D`, `O`),
  the CLI negotiates `capabilities` (or probes the target capability) with the running app.
  If the app lacks `protocolVersion >= 2`, the operation name, or any requested write modifier
  (`--list`, `--network`, `--if-state`, `--wait`, `--dry-run`, `--confirm-within`), the CLI
  **refuses before writing** (`UNSUPPORTED_OPERATION` / `UNSUPPORTED_PARAMETER`, exit `1`)
  so an older server can never silently drop an unknown JSON key and perform a wider write.
- **Stale PATH vs bundled binary:** `capabilities` includes `cliVersion` and executable path
  metadata alongside `appVersion` so callers can detect an outdated binary in `PATH` vs the
  app-bundled binary (`Wayfork.app/Contents/Resources/bin/wayforkctl` or `%ProgramFiles%\Wayfork\wayforkctl.exe`).

#### Mixed-Version Decision Table

| Scenario | Read & discovery behavior | Mutation & recovery behavior | Exit / code |
|---|---|---|---|
| **New CLI + old app (F21/F24)** | `help` / `help <op>` work offline from CLI catalog. Legacy reads (`status`, `failed`, `rules`, `lists`) work; `capabilities` missing → synthesized as legacy subset; `doctor` refuses live probe/simulation or runs `--offline` if store schema is readable. | Pre-write negotiation detects missing `capabilities` / F25 methods. New F25 writes (`tunnels.*`, `groups.*`, `--if-state`) **refuse with zero writes**. Legacy F24 `rules add --list` still probes `lists.list` first; legacy `rules add --network` still fails if dropped. | `1` (`CAPABILITY_UNAVAILABLE`) |
| **Old CLI + new app** | Old CLI calls existing F21/F24 methods (`status`, `rules`, `lists`, `logs`). New app honors legacy `ControlMethod` shapes on `control.sock`. | Old CLI (`protocolVersion: 1`) can only send un-ID'd F21/F24 writes (`rules.add/remove`, `lists.set`, `logLevel.set`) and bare `confirm`/`revert`. Because `ControlError.Code` in F21/F24 is a closed enum, when an F25 ID-bound change is pending the app replies to legacy bare `confirm`/`revert` with `ControlError.code = "pendingChange"` and an explanatory message. | `0` / `1` (`pendingChange`) |
| **New CLI + new app + old helper/service** | `capabilities` and `recovery.status` report `helperOrServiceVersion` mismatch (`versionMismatch`). Static source reads still succeed; `doctor` marks `planSync: "unavailable"` or `"stale"`. | Connectivity edits and `tunnels.retry` refuse before mutating runtime (`HELPER_MISMATCH` / `SERVICE_MISMATCH`) with `next.kind = "user_action"` (`recovery.reinstall-helper` or `recovery.repair`). | `1` (`VERSION_MISMATCH`) |
| **Stale PATH binary vs app-bundled binary** | `capabilities` exposes version skew between `cliVersion` and `appVersion`; `help` warns if invoked binary is older than bundled binary. | Operations missing from the stale CLI's catalog are unavailable until the caller invokes the bundled binary; no unnegotiated raw JSON pass-through. | `2` / `1` |
| **App not running** | `help`, `help --json`, `help <op> --json`, `logs` (on macOS files), and explicit `doctor --offline` / `rules --offline` succeed read-only (`runtimeVerified: false`). | All live reads and all writes fail immediately with zero implicit app launch. | `3` (`APP_NOT_RUNNING`) |
| **Windows: missing Flutter / missing service / older Flutter** | Missing Flutter: `wayforkctl` exits `3` on app-owned commands while preserving service-only `info`/`status`/`diagnostics`/`logs`/`connections`/`explain` on `\\.\pipe\wayfork`. Older Flutter without app pipe: exits `3` (`APP_PIPE_UNAVAILABLE`). Missing service: app pipe answers source reads and reports `SERVICE_UNAVAILABLE`. | **Never** falls back to raw service `apply` or `stop` when the Flutter pipe is absent or older. Missing service blocks connectivity writes and returns `next.kind = "user_action"` (`recovery.repair`). | `3` / `1` |

### 3. Wire Envelope, Stdout JSON, Exit Codes & Bounded Pagination

- **Common F25 stdout JSON envelope:** Every new F25 command—and any command invoked with
  `--json`—writes a single JSON object to **stdout** for both success and error with three
  mandatory top-level fields: `schemaVersion` (`1`), `ok` (`true` on success, `false` on error),
  and `code` (stable uppercase machine code such as `OK`, `TUNNEL_DISABLED`,
  `TUNNEL_CONNECTED`, `STALE_STATE`, `CAPABILITY_UNAVAILABLE`), followed by operation-specific
  payload fields (`operation`, `target`, `pending`, `next`, `undo`, `items`, etc.) or error
  recovery details. Human-readable notes (e.g. `# N server address(es) redacted` in `logs`)
  remain on `stderr` only for non-`--json` text mode.
- **Preserved legacy shapes:** Existing F21/F24 commands without `--json` (or legacy invocations
  of `status`, `failed`, `rules`, `lists`) retain their established stdout JSON payloads;
  `logs --json` keeps NDJSON (one JSON object per line); Windows `wayforkctl` keeps legacy
  service command shapes (`info`, `status`, `diagnostics`, `connections`, `explain`, `plan`,
  `apply`, `stop`, `watch`).
- **Unified exit codes (macOS & Windows F25 commands):**
  - `0` — operation succeeded (including `--dry-run` preview).
  - `1` — operational failure, precondition failure (`STALE_STATE`, `PENDING_CHANGE_EXISTS`),
    capability refusal, OS/secret denial, or blocked verification.
  - `2` — CLI usage, syntax, unknown flag, invalid `--confirm-within 0` on F25 writes, or
    schema validation error.
  - `3` — target app control endpoint (`control.sock` / `\\.\pipe\wayfork-app-...`) not
    running or unreachable.
- **Bounded pagination & hostile names:**
  - List/log/flow queries (`rules.inspect`, `lists.inspect`, `logs`, `connections`, `recent.list`,
    `failed.list`, `applications.list`) accept `--limit N` (default **100**, max **500**) and
    `--cursor <opaque>`, capped at **64 KiB** per response body. Replies include `totalCount`,
    `returnedCount`, `truncated`, `hasMore`, and `nextCursor`.
  - CLI parses `--` end-of-options cleanly and never passes display names, notes, or rule
    patterns through a shell; control replies return typed JSON fields (`id`, `name`, `note`).

### 4. State Preconditions, Distinct IDs & Change Lifecycle

Three identifiers stay strictly separate across the entire protocol:

| Identifier | Owner & lifetime | Purpose |
|---|---|---|
| `requestId` | Client-generated UUID/token per logical mutation attempt | Idempotency & lost-reply recovery via `changes.inspect --request-id <id>`. Never reused across distinct edits. |
| `stateRef` | Server-issued opaque token (`sr_v1_<hash>`) returned by `doctor` / `*.inspect` / `--dry-run` | Optimistic concurrency precondition (`--if-state <stateRef>`). Bound to query/target, resource ID, operation family, and the relevant store/routing/secret-availability slice. |
| `changeId` | Server-assigned opaque token (`chg_v1_<id>`) created when a guarded write is accepted | Targets `confirm <changeId>`, `revert <changeId>`, `changes.inspect <changeId>`, and `doctor --after-change <changeId>`. |

- **Precondition enforcement:** Any F25 mutation supplied with `--if-state` recomputes the
  bound slice hash before mutating `Store`:
  - `STALE_STATE` — underlying resource, rule priority, or secret availability changed since
    `stateRef` was issued; zero writes performed.
  - `IMPACT_CHANGED` — e.g. `doctor` or `--dry-run` projected enabling tunnel X affects 11 rules
    with no restart, but current state differs; zero writes performed.
  - `NO_CHANGE` — requested state already matches (e.g., tunnel already enabled), returns `ok: true`
    with `code: "NO_CHANGE"` and creates no pending change or rollback timer.
  - `PENDING_CHANGE_EXISTS` — another guarded change (or legacy F21/F24 change) is currently
    active; returns the active `changeId` / `pending` metadata and refuses to stack a second
    mutation.
- **Lost-reply recovery (`changes.inspect`):** If a socket/pipe drops after sending a mutation
  with `--request-id <reqId>`, the caller **must not** blind-retry the write; it calls
  `wayforkctl changes inspect --request-id <reqId> --json` (read-only) to learn whether the
  server never saw it, applied it (`changeId`, `state`, `secondsLeft`), or already reverted it.
- **Guarded `confirm` / `revert` vs legacy bare forms:**
  - F25 guarded writes **always** assign a `changeId` and require `wayforkctl confirm <changeId> --json`
    or `wayforkctl revert <changeId> --json`.
  - Legacy bare `wayforkctl confirm` / `wayforkctl revert` (no ID) resolve **only** an un-ID'd
    legacy F21/F24 pending slot. When an ID-bound F25 guarded change is active, an F25
    (`protocolVersion: 2`) caller receives structured `ok: false, code: "CHANGE_ID_REQUIRED"`,
    whereas a legacy F21/F24 (`protocolVersion: 1`) caller receives `ControlError.code = "pendingChange"`
    so its closed `ControlError.Code` enum decodes cleanly without breaking on an unknown code.

#### Change Lifecycle States & Allowed Actions

| State | Meaning | Allowed actions |
|---|---|---|
| `accepted` | Request validated, `--if-state` matched, inverse written to `control-pending.json` | Wait, `changes.inspect`, `revert <changeId>` |
| `applied` | Forward edit persisted to `Store` and submitted to daemon/service | Wait, `changes.inspect`, `revert <changeId>` |
| `connected` | Runtime plan confirmed active (`planHash` synced) and target tunnel/group connected | `doctor --after-change <changeId>`, original read, `confirm <changeId>` (only after verification), `revert <changeId>` |
| `target_verified` | Caller completed `doctor --after-change` showing matching post-change flow | `confirm <changeId>` (in separate round trip), `revert <changeId>` |
| `confirmed` | Caller confirmed within deadline; pending slot cleared, deferred secret cleanup runs | Terminal (`changes.inspect` retains recent summary) |
| `reverted` | Explicit `revert <changeId>` or deadline expiry restored field-level inverse | Terminal; newer GUI edits preserved |
| `expired` | Deadline elapsed while app was down or unconfirmed; startup recovery applied inverse | Terminal once recovery succeeds |
| `recovery_failed` | Applying the inverse or re-applying to daemon/service failed | Inspect via `changes.inspect` / `recovery.status`; no silent overwrite |
| `corrupt_journal` | `control-pending.json` exists but cannot be parsed/validated | **Blocks all mutations** (`JOURNAL_CORRUPT`) until user resolves via `recovery.store` / manual backup inspection |

### 5. Preview, Verification, Rollback & Recovery Limits

- **Mandatory `--dry-run` preview:** Every connectivity edit (`C` risk) and destructive edit
  (`D` risk) supports `--dry-run`. Without mutating `Store` or runtime, it returns exact
  affected counts (`enabledRulesUsingExit`, `listsAffected`, `groupsAffected`, `proxiesAffected`),
  `defaultImpact`, `engineMayRestart` (from `ReconcilePlanner` / `Supervisor`),
  `rollbackSeconds`, `permissionScope`, before/after resolved route (when targeted), and a
  fresh `stateRef`.
- **Dead-man rollback deadline (60 s default):** Range **10–600 s**, default **60 s**. Guarded
  F25 operations **reject `--confirm-within 0`** (`BAD_REQUEST`, exit `2`).
- **Journal-first persistence & corruption safety:** Before calling `Store` update or daemon
  apply, the app persists the inverse record in `control-pending.json` (same-user directory,
  mode `0600` on macOS, `%LOCALAPPDATA%\Wayfork\` on Windows). If `control-pending.json` is
  unreadable or fails schema validation at startup or before any write, the app enters
  `corrupt_journal` and **blocks all further mutations** (`JOURNAL_CORRUPT`) with explicit
  recovery guidance (`recovery.store`) instead of silently deleting the file.
- **Bounded `--wait`, original read & two-step confirmation:**
  1. Mutating command waits at most `--wait <duration>` (clamped to min(30 s, deadline - 10 s))
     for runtime convergence, returning `TUNNEL_CONNECTED` (or `APPLY_PENDING` / `APPLY_FAILED`).
  2. Caller performs the **original safe read** in the original client (never replays a write).
  3. Caller runs `wayforkctl doctor TARGET --after-change <changeId> --json` to verify fresh,
     post-change route evidence (`EXPECTED_ROUTE_OBSERVED`).
  4. Only after observing target success, expected path, and a **separate agent round trip**
     (confirming the agent itself is still online) does the caller run
     `wayforkctl confirm <changeId> --json`.
- **Declared recovery limits:**
  - **`tunnels.retry` (`FC-006`) / `tunnels.retry-many` (`FC-007`):** Restarts an enabled
    OpenVPN/Xray child process or resets a native WireGuard/VLESS probe streak. It **never**
    enables a disabled tunnel, creates no store inverse, and cannot restore broken TCP/UDP
    flows.
  - **Irreversible side effects:** Deleted logs (`settings.log-retention`), executed network
    probes (`probe`, `probes.batch`), external subscription HTTP/device-registration requests
    (`subscriptions.preview`), exported diagnostics/backups (`backup.export`,
    `diagnostics.export`), and `routing.off` / `app.quit` interruptions cannot be rolled back.
- **`next` action selection & HTTP 401/403 separation:** Every diagnostic or error reply returns
  at most one structured `next` object with `next.kind` in
  `command | retry_original | wait | user_action | stop`, a stable `code`, typed `argv`
  (when `command`), `requires` (permission scope), `effects`, and `undo`. An HTTP `401`/`403`
  from a target reached via `EXPECTED_ROUTE_OBSERVED` maps to `APPLICATION_AUTH_ERROR`
  (`next.kind = "stop"`), never a VPN reconnect or tunnel change.

### 6. Security, Protected Input, Redaction, Diagnostics Privacy & Operator Actions

- **Protected input & secret staging (`P` risk):** Private material (OpenVPN config text,
  WireGuard keys, sharing links, passwords, passphrases, subscription bearer URLs, backup
  JSON with secrets) enters **only** via `stdin` (e.g. `--stdin`) or a user-selected private
  file path — **never** via CLI `argv` flags, process lists, stdout, logs, plaintext temp
  files, or `control-pending.json`. Old secrets removed/replaced during guarded edits or
  `tunnels.delete` / `backup.replace` are staged privately in Keychain / CurrentUser DPAPI
  until `confirm <changeId>` and restored on `revert <changeId>`. If safe secret staging is
  unavailable, the operation **refuses before mutating** (`SECRET_STAGING_UNAVAILABLE`).
- **Redaction & diagnostics privacy (`FC-091`, `FC-094`, `FC-118`, `FC-119`):**
  - `logs`, `logs.export`, `status`, `doctor`, and all error messages must strip credentials,
    keys, UUID secrets, and configured server endpoints (`server-N` token replacement).
  - **Diagnostics raw-log gate:** Both existing macOS and Windows `DiagnosticsExporter` paths
    currently copy raw log tails verbatim. Unattended `diagnostics.export` (`FC-118`) **must**
    pass every log tail through the server/secret redactor or **withhold raw log tails**
    (`logsWithheld: true`, `redactionStatus: "withheld"`) if redaction fails.
    `diagnostics.export-addresses` (`FC-119`) opts in to configured server addresses in the
    structured config/system sections only and **never** discloses keys, passwords, or VLESS/VMess UUIDs.
- **Same-user IPC & payload caps:** Control endpoints accept only same-user (and on Windows
  same-session) local peers, enforce a **64 KiB** request cap, a **5 s** server request-read /
  handshake timeout (while client response reads accommodate bounded `--wait` up to **30 s**
  plus short transport grace so `--wait 20s` is never aborted at 5 s), and bounded response
  pagination.
- **Lock screen & interactive MFA:** Locked-desktop same-user requests execute non-interactively;
  no modal UI dialog is awaited. If Keychain/DPAPI or OS permissions block access, the app
  returns `next.kind = "user_action"` naming the exact Settings / Keychain / Desktop step.
  Interactive MFA / challenge-response (`FC-036`) is unsupported and returns `next.kind = "stop"`
  with `code: "MFA_UNSUPPORTED"`.
- **Disruptive & destructive operator actions (`O` / `D`):** `routing.off` (`FC-004`),
  `app.quit` (`FC-005`), `recovery.reinstall-helper` (`FC-010`), `recovery.repair` (`FC-012`),
  `tunnels.delete` (`FC-040`), `groups.delete` (`FC-054`), `lists.delete` (`FC-065`),
  `rules.remove-many` (`FC-080`), `backup.replace` (`FC-117`), and Windows raw service
  `apply` / `stop` require explicit independent operator authorization and preview-bound
  confirmation (`--confirm-delete <previewHash>` or `--confirm-operator`), and are **never**
  emitted as `next` suggestions for host timeout or connectivity repair.

### 7. Shared Fixtures Layout & Synthetic Acceptance Walkthroughs (A–H)

Shared cross-platform contract fixtures live under `fixtures/wayforkctl/` (alongside the
golden suites in [fixtures/README.md](../../fixtures/README.md)) and are consumed by Swift
(`macos/WayforkCore/Tests`), Dart (`windows/app/test`), and Go (`windows/service`):

- `fixtures/wayforkctl/catalog.json` — single versioned F25 operation catalog (`FC-001`..`FC-135`).
- `fixtures/wayforkctl/capabilities/*.json` — mixed-version negotiation & refusal vectors.
- `fixtures/wayforkctl/doctor/*.json` — F24 precedence, skipped rules, simulation, and `--after-change` vectors.
- `fixtures/wayforkctl/walkthroughs/case-{a..h}.json` — synthetic request/reply/journal traces using `example.com` hosts, reserved UUIDs (`00000000-0000-4000-8000-0000000000NN`), and RFC 5737 IPs (`203.0.113.0/24`, `198.51.100.0/24`).

#### Case A — Locked desktop, disabled Office tunnel, full verified loop

1. `wayforkctl doctor jira.example.com --network tcp --json` identifies the disabled `Office`
   tunnel via counterfactual simulation (`code: "TUNNEL_DISABLED"`, `stateRef: "sr_v1_9a4f2c10"`).
2. With user permission to enable `Office`, caller invokes `tunnels enable ... --if-state sr_v1_9a4f2c10 --request-id req_v1_0001 --wait 20s --json`:

```json
{
  "schemaVersion": 1,
  "ok": true,
  "code": "TUNNEL_CONNECTED",
  "requestId": "req_v1_0001",
  "target": "jira.example.com",
  "effective": {
    "exit": "Office",
    "tunnelId": "00000000-0000-4000-8000-000000000001",
    "reason": "matched_rule"
  },
  "observed": null,
  "targetVerified": false,
  "pending": {"changeId": "chg_v1_0001", "state": "connected", "secondsLeft": 44},
  "next": {
    "kind": "retry_original",
    "then": ["wayforkctl", "doctor", "jira.example.com", "--network", "tcp", "--after-change", "chg_v1_0001", "--json"]
  },
  "undo": ["wayforkctl", "revert", "chg_v1_0001", "--json"]
}
```

3. Caller retries the original safe read in the original client (succeeds), runs
   `wayforkctl doctor jira.example.com --network tcp --after-change chg_v1_0001 --json`:

```json
{
  "schemaVersion": 1,
  "ok": true,
  "code": "EXPECTED_ROUTE_OBSERVED",
  "target": "jira.example.com",
  "observed": {
    "tunnelId": "00000000-0000-4000-8000-000000000001",
    "network": "tcp",
    "ageMs": 410,
    "changeId": "chg_v1_0001"
  },
  "pending": {"changeId": "chg_v1_0001", "state": "target_verified", "secondsLeft": 35},
  "next": {
    "kind": "command",
    "requires": "original_read_succeeded_and_agent_still_online",
    "argv": ["wayforkctl", "confirm", "chg_v1_0001", "--json"]
  },
  "undo": ["wayforkctl", "revert", "chg_v1_0001", "--json"]
}
```

4. In a **separate agent round trip** (proving the agent itself remains online), caller confirms:

```json
{
  "schemaVersion": 1,
  "ok": true,
  "code": "CHANGE_CONFIRMED",
  "changeId": "chg_v1_0001",
  "state": "confirmed"
}
```

#### Case B — Failing public probe vs HTTP 403 vs missing sample

- Connected `Office` fails a public probe (`probe public.example.com --via Office`), yet a
  tracker read returns HTTP `403`. `doctor --after-change` confirms `EXPECTED_ROUTE_OBSERVED`
  from sampled `/connections` (`observed.tunnelId == "00000000-0000-4000-8000-000000000001"`),
  so the `403` maps to `APPLICATION_AUTH_ERROR` with no blind reconnect (`observed: null`
  remains `ROUTE_UNVERIFIED` when no flow sample exists; forced `probe` never certifies the
  original client's flow).

```json
{
  "schemaVersion": 1,
  "ok": true,
  "code": "APPLICATION_AUTH_ERROR",
  "target": "jira.example.com",
  "observed": {
    "tunnelId": "00000000-0000-4000-8000-000000000001",
    "network": "tcp",
    "ageMs": 410,
    "changeId": "chg_v1_0002"
  },
  "next": {
    "kind": "stop",
    "code": "APPLICATION_AUTH_ERROR",
    "reason": "Expected tunnel carried the flow, but the target returned HTTP 403; check application credentials."
  }
}
```

#### Case C — Precedence, missing discriminator, no-permission & stale state

- Direct override, paused list, missing secret, `process` / `network` precedence, group active
  member, and duplicate display names resolve deterministically; without write authorization,
  zero mutations run. If a prior rule edit alters the winning rule before an enable,
  `--if-state` rejects with `STALE_STATE` (exit `1`):

```json
{
  "schemaVersion": 1,
  "ok": false,
  "code": "STALE_STATE",
  "expectedStateRef": "sr_v1_9a4f2c10",
  "currentStateRef": "sr_v1_b8120e44",
  "next": {
    "kind": "command",
    "requires": "read_only_refresh",
    "argv": ["wayforkctl", "doctor", "jira.example.com", "--network", "tcp", "--json"]
  }
}
```

#### Case D — Lost reply, deadline expiry, GUI race & corrupt journal

- On a dropped reply, `wayforkctl changes inspect --request-id req_v1_0001 --json` recovers
  the active `changeId` without replaying the write:

```json
{
  "schemaVersion": 1,
  "ok": true,
  "code": "OK",
  "requestId": "req_v1_0001",
  "changeId": "chg_v1_0001",
  "state": "connected",
  "secondsLeft": 41,
  "next": {
    "kind": "retry_original",
    "then": ["wayforkctl", "doctor", "jira.example.com", "--network", "tcp", "--after-change", "chg_v1_0001", "--json"]
  },
  "undo": ["wayforkctl", "revert", "chg_v1_0001", "--json"]
}
```

- On deadline expiry or `wayforkctl revert chg_v1_0001 --json`, field-level inverse
  restores only the caller's forward change while preserving newer GUI edits:

```json
{
  "schemaVersion": 1,
  "ok": true,
  "code": "CHANGE_REVERTED",
  "changeId": "chg_v1_0001",
  "state": "reverted",
  "preservedNewerGuiEdits": 1
}
```

- If `control-pending.json` is unreadable at launch or before any write, mutations block immediately:

```json
{
  "schemaVersion": 1,
  "ok": false,
  "code": "JOURNAL_CORRUPT",
  "state": "corrupt_journal",
  "next": {
    "kind": "user_action",
    "code": "RECOVER_CORRUPT_JOURNAL",
    "reason": "control-pending.json could not be parsed; all writes are blocked until inspected."
  }
}
```

#### Case E — Locked credentials, absent app, missing service & MFA

- Absent app returns exit `3` (`APP_NOT_RUNNING`). Locked Keychain / unavailable DPAPI returns
  `next.kind = "user_action"` (`CREDENTIALS_UNAVAILABLE`). Missing Windows service returns
  `SERVICE_UNAVAILABLE` with `recovery.repair` (`FC-012`). Interactive MFA returns `stop`
  (`MFA_UNSUPPORTED`):

```json
{
  "schemaVersion": 1,
  "ok": false,
  "code": "CREDENTIALS_UNAVAILABLE",
  "tunnelId": "00000000-0000-4000-8000-000000000001",
  "next": {
    "kind": "user_action",
    "code": "UNLOCK_CREDENTIAL_STORE",
    "reason": "Saved OpenVPN credentials are unreadable while the user credential store is locked.",
    "resume": ["wayforkctl", "tunnels", "credentials-status", "00000000-0000-4000-8000-000000000001", "--json"]
  }
}
```

#### Case F — Routing/settings parity, `--dry-run` preview & exact undo

- Lists, app/IP rules (`203.0.113.10/32`), groups, defaults, per-tunnel DNS, and local proxies
  share identical `--dry-run` impact projections across macOS and Windows; `revert <changeId>`
  restores exact prior IDs, list order, pins, and unrelated settings while keeping intervening
  GUI edits intact.

```json
{
  "schemaVersion": 1,
  "ok": true,
  "code": "DRY_RUN_PREVIEW",
  "operation": "rules.pin",
  "stateRef": "sr_v1_4410a9e2",
  "effects": {
    "ruleId": "00000000-0000-4000-8000-000000000101",
    "beforeExit": "Direct",
    "afterExit": "Office",
    "engineMayRestart": false,
    "rollbackSeconds": 60
  }
}
```

#### Case G — Destructive preview/cancel, secret staging failure & sanitized diagnostics

- `tunnels.delete <id> --dry-run --json` lists cascades with zero writes; canceling leaves the
  store untouched. Mid-import secret write failure restores prior Keychain/DPAPI state before
  committing `Store`. OS setting denials (`FC-101`, `FC-104`) surface explicit `user_action`
  handoffs. `diagnostics.export` guarantees redacted or withheld log tails:

```json
{
  "schemaVersion": 1,
  "ok": true,
  "code": "DIAGNOSTICS_EXPORTED",
  "path": "/Users/example/Desktop/wayfork-diagnostics-20261218-120000.zip",
  "includeServerAddresses": false,
  "redactionStatus": "redacted",
  "logsWithheld": false
}
```

#### Case H — Clean-shell discovery, mixed versions, hostile names & pagination

- Clean shell starts with `wayforkctl help --json` / `wayforkctl capabilities --json`.
  Mixed versions refuse unsupported writes before mutating (`CAPABILITY_UNAVAILABLE`, exit `1`,
  `writesPerformed: false`):

```json
{
  "schemaVersion": 1,
  "ok": false,
  "code": "CAPABILITY_UNAVAILABLE",
  "operation": "tunnels.enable",
  "appProtocolVersion": 1,
  "requiredProtocolVersion": 2,
  "writesPerformed": false,
  "next": {
    "kind": "user_action",
    "code": "UPDATE_WAYFORK_APP",
    "reason": "Running Wayfork app predates F25 guarded tunnel operations; nothing changed."
  }
}
```

- Hostile display names (e.g. `"--via Direct; rm -rf /"`) pass via `--` / JSON fields with
  zero shell evaluation. Long rule/log queries paginate deterministically:

```json
{
  "schemaVersion": 1,
  "ok": true,
  "code": "OK",
  "operation": "rules.inspect",
  "limit": 100,
  "totalCount": 240,
  "returnedCount": 100,
  "truncated": true,
  "hasMore": true,
  "nextCursor": "cur_v1_000100",
  "items": [
    {
      "id": "00000000-0000-4000-8000-000000000102",
      "listId": "00000000-0000-4000-8000-000000000021",
      "pattern": "api.example.com",
      "match": "exact",
      "enabled": true,
      "note": "--via Direct; benign display text"
    }
  ]
}
```
