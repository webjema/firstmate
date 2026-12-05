# Configuration

The files and environment variables you set to operate firstmate.

## Orchestrator behavior (AGENTS.md)

The shared orchestrator behavior lives in [`AGENTS.md`](../AGENTS.md) - edit it like any prompt when the fleet is empty, or dispatch shared-repo edits to a crewmate while tasks are in flight.

## Backlog backend (.tasks.toml / config/backlog-backend)

The tracked `.tasks.toml` pins the default `tasks-axi` markdown backend to `data/backlog.md`, with `done_keep = 10` and an archive at `data/done-archive.md`.
When the default backend is selected and compatible `tasks-axi` is on `PATH`, firstmate uses its verbs for routine backlog mutations.
Secondmate handoffs are separate and unconditional: `fm-backlog-handoff.sh` keeps only its own fleet-level validation and always delegates the item move to `tasks-axi mv`, the single owner of the backlog format.
It moves in-scope `## Queued` items only and refuses `## In flight` and historical `## Done` records, which stay with their home for pruning or archiving.
Handoff item bodies must use at least two leading spaces, and the helper refuses a selected item with a single-space or tab-indented continuation rather than risk orphaning it.
Because bootstrap requires `tasks-axi` on `PATH` on every profile, that delegation works fleet-wide, and the `config/backlog-backend=manual` knob governs firstmate's own hand-editing of its backlog, not this validated helper.
Compatible means the shared bootstrap probe accepts `tasks-axi --version` as 0.1.1 or newer, `tasks-axi update --help` exposes `--archive-body`, and `tasks-axi mv --help` exposes `[<id>...]` for the atomic multi-ID move introduced in 0.2.2 and required by handoff delegation.
That sentence is the single owner of the tasks-axi compatibility definition; every other document points here instead of restating the version gates.
Bootstrap requires compatible `tasks-axi` on every profile; see "Toolchain" below for missing-tool reporting and `TASKS_AXI: available` behavior.
Set the local, gitignored `config/backlog-backend` file to `manual` to force manual backlog editing and suppress `TASKS_AXI: available`, not missing-tool reporting.
Absent or `tasks-axi` selects the default tasks-axi backend.
The file format is unchanged in both modes; tasks-axi and manual edits produce the same `## In flight`, `## Queued`, and `## Done` sections.

## Runtime backend

tmux is firstmate's only runtime backend: the session provider where every task window is created, captured, sent to, watched, and killed (see [`docs/tmux-backend.md`](tmux-backend.md)).
There is nothing to select and no fallback - `bin/fm-backend.sh` resolves `tmux` unconditionally, and treehouse remains the worktree provider.
Task meta records no `backend=` line; an absent `backend=` means `tmux`.
Task selectors for `fm-peek.sh`, `fm-send.sh`, and `fm-crew-state.sh` resolve centrally through `fm_backend_resolve_selector`.
A selector containing `:` is passed through as an explicit endpoint escape hatch.
Otherwise an exact task id matching `state/<id>.meta` wins before the legacy `fm-<id>` label fallback, so task ids that themselves start with `fm-` route to their own metadata instead of being stripped.
A metadata-routed selector returns the recorded `window=` target, and a matching explicit target can still recover the recorded metadata when it names the same endpoint.
Only metadata-routed task selectors carry secondmate-marker and Codex-harness context; explicit endpoint escape hatches do not.
These sentences are the single owner of the task-selector vocabulary; other documents point here instead of restating the resolution order.
`fm-teardown.sh <id>` takes a task id directly and uses the same recorded target field after loading `state/<id>.meta`.
The session-start secondmate liveness sweep uses the deeper `fm_backend_agent_alive` probe, which classifies a tmux secondmate endpoint as `alive`, `dead`, or `unknown`.

## Away-mode supervisor backend (FM_SUPERVISOR_BACKEND / FM_SUPERVISOR_TARGET)

The `/afk` sub-supervisor injects escalation digests into firstmate's own pane.
It supports only `tmux` supervisor panes.
Set `FM_SUPERVISOR_BACKEND=tmux` and `FM_SUPERVISOR_TARGET=<target>` to override both axes explicitly.
Without overrides, backend detection resolves `tmux`, and target detection uses `FM_SUPERVISOR_TARGET`, then `$TMUX_PANE`, then the legacy `firstmate:0` fallback with a warning.
Selecting any other supervisor backend refuses at daemon startup instead of trying tmux injection primitives against a non-tmux pane.

## Away-mode wedge alarm channels (config/wedge-alarm)

When away-mode injection wedges past `FM_MAX_DEFER_SECS`, the sub-supervisor raises a loud, rate-limited alarm.
Beyond the durable `state/.subsuper-inject-wedged` marker and the tmux status-line flash, it attempts a configured active alert that can reach the user even when the pane and its status-line are unreadable.
`config/wedge-alarm` (local, gitignored) lists channel directives, one per non-empty, non-comment line; every listed non-`off` channel fires, best-effort.
`FM_WEDGE_ALARM_CHANNEL` overrides the file with a single directive.
Directives are `off` (a position-independent kill switch that disables every active alert), `auto`/`default`, `osascript` (macOS Notification Center banner), and `command:<cmd>` (run `<cmd>` via `sh -c`, summary on `$1` and stdin).
An absent file means `auto`, i.e. default-on on macOS: the alarm exists precisely so a wedged away-mode primary is never silent, and it fires at most once per max-defer window after a genuine wedge.
A missing or failing channel logs and falls through to the next, never crashing the daemon.
See [`wedge-alarm.md`](wedge-alarm.md) for the channel reference and macOS verification evidence, and [`examples/wedge-alarm`](examples/wedge-alarm) for a copyable config.

## Context management thresholds (config/context-management)

`config/context-management` (local, gitignored) carries the token thresholds the context gauge classifies against, one `key=value` per non-empty, non-comment line.
Keys: `soft` (default 120000), `hard` (default 160000), `ceiling` (default 200000), `proxy_tokens_per_event` (default 1500), and `autocompact_pct` (default 90).
An absent file means every default applies, so the gauge works with no configuration.
Each key also has an environment override, `FM_CONTEXT_SOFT`, `FM_CONTEXT_HARD`, `FM_CONTEXT_CEILING`, `FM_CONTEXT_PROXY_TOKENS_PER_EVENT`, and `FM_CONTEXT_AUTOCOMPACT_PCT`, which beats the file.
Every firstmate-launched claude crew is started with `CLAUDE_CODE_AUTO_COMPACT_WINDOW=<ceiling>` and `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=<autocompact_pct>`, so it auto-compacts around the managed ceiling instead of the model's full 200K or 1M window; setting `autocompact_pct` outside 1-100 (for example `0`) or a non-positive `ceiling` disables that injection and leaves the crew on the harness default.
The primary firstmate session is user-launched, so firstmate cannot inject its own env; to hold the primary to the same ceiling, launch it with those two env vars set (for example `CLAUDE_CODE_AUTO_COMPACT_WINDOW=200000 CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=90 claude ...`), or put them in the `env` block of a personal, gitignored `.claude/settings.local.json`.
Firstmate's recovery is designed for exactly this: because its conversation is a cache and all truth lives in `state/`, `data/`, and tmux, a compaction or restart is a non-event.
`bin/fm-context-gauge.sh` reads a session's live context size and reports `level: ok|high|critical` against `soft` and `hard`; `bin/fm-context-lib.sh` owns the resolution and classification contract.
A native token count is read from the claude transcript matching the session's working directory; harnesses with no readable native usage fall back to the watcher-maintained per-event counter times `proxy_tokens_per_event`, reported as `source: proxy` so an estimate is never mistaken for a measurement.
See [`proposals/context-management.md`](proposals/context-management.md) for the layered design.

## Knowledge-graph refresh (config/graph-reindex-mode)

The `codebase-memory` knowledge graph is a per-project code index the whole fleet can query instead of grepping a tree into context.
Firstmate keeps it honest from two ends: `bin/fm-fleet-sync.sh` refreshes a project's index right after that clone's default branch actually moves, and `bin/fm-brief.sh` tells a crew the graph exists only when it actually holds that project.
Both go through `bin/fm-graph-lib.sh`, the single owner of the CLI contract, and both are best-effort: an absent binary, a CLI error, a timeout, or an unindexed project is silent and never fails the caller.
`bin/fm-graph-reindex.sh` indexes only origin's default-branch tip: it fast-forwards the clone through fleet sync first and, when the clone cannot advance, prints `graph NOT refreshed` with the reason instead of indexing a stale tree.
Only projects the graph already holds are refreshed; a first index is a decision, not a side effect of a merge, so index a project once by hand to opt it into refreshes.

`config/graph-reindex-mode` (local, gitignored) carries one index mode on its first non-empty, non-comment line: `full`, `moderate`, `fast`, `cross-repo-intelligence`, or `off`.
An absent file means `full`, deliberately: on a real 14,735-node repo, `moderate` silently excluded `tools/`, `scripts/`, and the migration and terraform-fixture trees, indexing 9,080 nodes, and a graph that silently lacks the code being asked about is worse than no graph.
`off` is the feature's kill switch and disables both halves - no refresh, and no graph guidance in briefs - so firstmate never points crews at an index it is not maintaining.
An unrecognized value warns and falls back to `full`.
`FM_GRAPH_REINDEX_MODE` overrides the file.

Both halves need `jq` and a `timeout` binary (`timeout`, else macOS's `gtimeout`) alongside the `codebase-memory` CLI; every graph call is bounded, so a call that cannot be bounded is not made and the graph simply counts as unavailable.
The session-start clone refresh runs fleet sync under its own aggregate timeout (see the bootstrap fleet-sync section), and that timeout is a process-group kill, so a refresh that does not fit the window dies with its parent rather than outliving the session-start step; the index stays stale until the next sync of that clone.

Firstmate never passes `"persistence": true`, which would write `.codebase-memory/graph.db.zst` into a project clone firstmate must not modify.

A refresh that fails is still best-effort, but it is never silent: the warning quotes the CLI's own diagnostic, so a surface change reads as a surface change rather than as noise.
[`docs/graph-cli-backend.md`](graph-cli-backend.md) is the verification record for the CLI surface firstmate builds against, and the procedure for re-verifying it after a binary update.

## Per-project local env files (config/project-env/)

`config/project-env/<project>/` holds the canonical copy of a project's gitignored local env files, and `bin/fm-spawn.sh` copies that tree into every ship or scout crew's checkout at spawn.

**It holds real secrets.**
It is gitignored and never leaves the box.
Never read, echo, log, or copy a value out of it - into a commit, a PR body, a report, or a test fixture.
Seeded files are written with mode `600`, and each seeded path is added to the checkout's `.git/info/exclude`, so a credential stays invisible to git even in a project whose own ignore rules miss it.

The directory mirrors the project checkout's own layout, so a file's path under `config/project-env/<project>/` is exactly its path in the checkout:

```
config/project-env/optiroq/.env.e2e
config/project-env/optiroq/src/portal-ui/.env.e2e
config/project-env/optiroq/src/portal-ui/.env.local
```

`<project>` is the project's directory name under `projects/`, the same name `data/projects.md` and `bin/fm-project-mode.sh` use.
A project with no `config/project-env/<project>/` directory is the normal case and seeds nothing.

Seeding never clobbers.
A file that is absent from the checkout is copied; one that is already byte-identical is left as-is; one that is present and different is the crew's own local edit, so it is left untouched and named in a `warn:` line.
A path the project *tracks* is refused outright, because seeding one would stage a credential for commit.
Every ship or scout spawn prints one `env-seed: project=<name> seeded=N unchanged=N conflict=N` line, so the behaviour is visible rather than invisible.

This exists because a treehouse pool slot cannot inherit gitignored files.
A workspace reset runs `git clean -fd` with no `-x` (`bin/fm-pool-warm.sh`), so a slot keeps forever whatever ignored files it happened to be warmed with, and slots drift permanently.
A crew that lands in a bare slot then honestly reports a credential absent that the box already holds.
Seeding at spawn makes every slot correct the next time it is used, instead of a one-off sync that re-rots on the next warm.

## Product tracker for filed findings (config/product-tracker)

`config/product-tracker` (local, gitignored) names the board `bin/fm-file-finding.sh` files product-scoped findings into, one `key=value` per line: `project=<gid>` and `section=<gid>`.
A repository that needs a board of its own adds `project.<repo>=<gid>` and `section.<repo>=<gid>` beside them; everything else keeps using the bare pair, so a home with one board writes only those two lines.
Three optional name keys name sections by name, on every board: `roadmap-section=` (default `Roadmap`) takes non-defect findings and triaged really big cards, `queue-section=` (default `Agent queue`) takes a triaged clear and urgent card, and `captain-section=` (default `Needs captain`) takes a card the owner must decide or schedule.
A board with no section of that name holds the finding or leaves the card in Triage.
`bin/fm-file-finding.sh --help` owns the format, including what a mapping that is present but unusable does.
`FM_ASANA_PROJECT` and `FM_ASANA_SECTION` override the file from the environment, and `FM_ASANA_API` overrides the API base for tests.

```
project=1200000000000001
section=1200000000000002
project.acme-workstation=1200000000000003
section.acme-workstation=1200000000000004
```

There is deliberately no built-in default.
Which tracker a fleet files into is a decision only its user can make, and a shipped default would point every other install - and every second home on this box - at a board it does not own.
With no project configured, a product finding is held locally with the reason `no product tracker configured` rather than filed anywhere, and `bin/fm-file-finding.sh flush` re-files everything held once the file exists.
That reason is worded differently from an unreachable tracker on purpose: only one of the two clears itself by waiting.
With a project but no section, the card is filed into the project's default place and the run warns; the section should be a triage one, so that a filed finding is read by a human before it becomes authorized work.
Findings scoped to firstmate's own repo never touch this board at all - they go to this home's `data/backlog.md`, held.

## User preferences (data/user.md)

Personal preferences for one user's fleet live locally in `data/user.md`; it is gitignored and printed in the session-start context digest after `data/projects.md` and optional `data/secondmates.md`.
Before changing it, inspect the current file and rewrite or prune the matching bullet in place; add a new bullet only for a genuinely new durable preference.

## Operational learnings (data/learnings.md)

Fleet-local operational facts and gotchas live locally in `data/learnings.md`; it is gitignored and printed right after `data/user.md` in the session-start context digest.
The file is created lazily on first learning and follows the same dated, evidence-backed, curated style as `data/user.md`: inspect the current file first, then rewrite or prune stale entries instead of appending forever.

## Secondmate routes (data/secondmates.md)

Persistent secondmate routes live locally in `data/secondmates.md`.
Each line records the secondmate id, charter summary, absolute home path, natural-language scope, project clone list, and added date; `fm-home-seed.sh validate` refuses duplicate ids, duplicate homes, and nested or overlapping homes.
The main first mate routes by reading those scopes with judgment; the project list is provisioning data, not exclusive ownership.
Use `fm-home-seed.sh <id> - {<project>...|--no-projects}` to lease a fresh firstmate worktree for the secondmate home.
Use the deliberate `--no-projects` signal only for a firstmate-repo domain that needs no separate project clones.
It cannot be combined with a project list, and omitting both still fails loudly.
A project-less seed requires no existing project clones or `data/projects.md` entries in the home, so it refuses a populated-home conversion without changing that home.
A preexisting project-bearing charter is also refused until it is re-scaffolded with `--no-projects` or removed.
The lease is held under the secondmate id until explicit retirement or seed rollback returns it, so normal restarts do not free or recycle the home.
Teardown of a leased home fails closed if `treehouse return` cannot release the lease; plain-clone homes with no treehouse pool slot are removed directly.
Secondmate routes cover `PR` projects; `local-only` projects remain main-firstmate work.
After creating a secondmate, move existing main-backlog queued items that you have judged in-scope with `fm-backlog-handoff.sh <secondmate-id> <item-key>...`; it is idempotent and refuses In flight, Done, or non-secondmate homes.
Set `FM_SECONDMATE_CHARTER` to seed from inline charter text when no filled charter brief exists; set `FM_SECONDMATE_SCOPE` when the routing scope should differ from the charter text.
Each seed writes an `.fm-secondmate-home` identity marker at the home root.
The tracked root `.gitignore` ignores that marker, so validation can read it without making a freshly seeded home appear dirty to porcelain-based safety checks.
This does not relax protection for any other untracked file.
An existing linked-worktree home that predates this rule advances through its marker-only state during its next bootstrap or spawn local sync, after which Git ignores the marker normally.
A standalone-clone home cannot receive a primary-local commit through that no-fetch sync, so it receives the rule through `/updatefirstmate`'s origin refresh instead.

## FM_HOME

`FM_HOME` selects the operational home for one firstmate instance.
When it is unset, most scripts use the repo root as the home; when it is set, scripts still run from this repo's `bin/`, but `state/`, `data/`, `config/`, and `projects/` come from `$FM_HOME`.
`FM_ROOT_OVERRIDE` overrides the firstmate repo root used by scripts, including the primary checkout watched by the worktree-tangle guard.
When `FM_HOME` is unset, it also behaves as the old whole-root override.
`bin/fm-send.sh` is intentionally stricter than that general fallback: it requires `FM_HOME` to be set before resolving a target, so operator steers cannot silently resolve against the wrong home.
`FM_STATE_OVERRIDE`, `FM_DATA_OVERRIDE`, `FM_PROJECTS_OVERRIDE`, and `FM_CONFIG_OVERRIDE` override individual operational directories.
`FM_PROJECTS_OVERRIDE` additionally carries the supported shared-instance arrangement below; the other three are for tests and specialized harness setup.

## Shared instances (one checkout, one projects/, one pool per host)

Several firstmate instances can run on one host sharing the expensive things and keeping private only what must be.
They share one checkout, one clone per repository under a single `projects/`, and one treehouse worktree pool per repository.
Each instance keeps its own bare `$FM_HOME`, which is `state/`, `data/`, `config/` and nothing else.

Create one with `bin/fm-home-init.sh <home-dir> [--projects <dir>]`, and re-check an existing one with `--verify`.
It writes `<home>/env.sh`, which the operator sources before starting that instance's session; that file is how `FM_PROJECTS_OVERRIDE` reaches an instance whose home holds no code to set it.
The home stays bare on purpose, and the script's header owns why that is load-bearing rather than tidy.

Sharing turns three previously private things into contended ones, all owned by [`bin/fm-peer-lib.sh`](../bin/fm-peer-lib.sh): a per-clone write lock so two instances syncing one clone take turns instead of one going stale, a live-peer session registry so `bin/fm-update.sh` refuses to swap `bin/` beneath a peer that is mid-turn, and a per-task temp root named from the home so two instances running a task with the same id do not share one directory or delete each other's.

The worktree pool is shared already, and `bin/fm-pool-lib.sh` derives the warm lock from the canonical repository identity, so every spelling of one remote contends for one lock; its `fm_pool_key` header owns that key and why it is deliberately no longer treehouse's own.
treehouse keys a pool on the clone's basename plus a literal hash of the origin URL, and matches that URL literally.
Clone every instance's copy of a repository into the same directory name and with the same URL spelling, or they will not share a pool - one repository once occupied four pools holding 41.3 GB exactly this way.

`FM_CLONE_LOCK_WAIT_SECS` bounds how long an instance waits for the per-clone write lock, defaulting to 60; on expiry the caller reports and skips rather than hanging.
A full-fleet sync tries every clone without waiting first, so a clone a peer is holding never delays the rest of the sweep.
`FM_PEER_CACHE_DIR` relocates the lock and registry directory, which defaults to `${XDG_CACHE_HOME:-$HOME/.cache}/firstmate` and is per-user rather than per-home because its whole job is to be shared.
Nothing is ever written inside a clone.

The tmux window namespace is not scoped by home: every instance's task windows are named `fm-<id>` in the same namespace.
Give tasks distinct ids across instances, or address a window through its session.

## Harness support

claude, codex, opencode, pi, and grok are all empirically verified; new harnesses get verified through a supervised trial task before joining the set.
The verified adapter knowledge - busy signatures, interrupt and exit commands, skill-invocation syntax, and per-harness quirks - lives in [`.agents/skills/harness-adapters/SKILL.md`](../.agents/skills/harness-adapters/SKILL.md).
Launch mechanics, including the verified command templates, live in [`bin/fm-spawn.sh`](../bin/fm-spawn.sh).
Primary-session turn-end guard integrations for verified harnesses are tracked as repo-level hook files and documented in [`docs/turnend-guard.md`](turnend-guard.md).
Primary-session watcher wake protocols are rendered at session start by [`bin/fm-supervision-instructions.sh`](../bin/fm-supervision-instructions.sh) from [`docs/supervision-protocols/`](supervision-protocols/).
Claude and Grok use background-notify cycles, Codex uses bounded foreground checkpoints, Pi uses its two tracked primary extensions, and OpenCode uses its TUI plugin.
`config/crew-harness` is a local, gitignored file containing one adapter name for crewmate and scout launches.
When it is absent or contains `default`, crewmates mirror the firstmate's own harness.
`config/secondmate-harness` is a separate local, gitignored file containing the adapter the primary uses to launch secondmate agents, optionally followed by model and effort tokens on the same line.
The first non-empty, non-comment line is parsed as `<harness> [<model>] [<effort>]`.
A bare `<harness>` preserves the previous behavior: harness only, with no model or effort launch flag.
When the harness token is absent or `default`, secondmate launch falls back through `config/crew-harness` and then the primary's own harness, and no model or effort is read from that file.
`fm-harness.sh secondmate-model` and `fm-harness.sh secondmate-effort` expose only the optional tokens from `config/secondmate-harness`; `config/crew-harness` remains a bare adapter-name file.
An explicit harness argument to `fm-spawn.sh` still overrides either config file for that spawn only.
An explicit `--model` or `--effort` overrides the matching token from `config/secondmate-harness`; an explicit harness or raw launch command starts with clean model and effort defaults unless those flags are also passed.
The primary propagates `config/crew-harness` and `config/backlog-backend` into secondmate homes at secondmate spawn, during the locked session-start bootstrap secondmate sweep, and during explicit `bin/fm-config-push.sh` runs, so a secondmate's own crewmates and backlog backend use the primary values.
`config/secondmate-harness` is not inherited because secondmates do not launch secondmates.
For grok, `fm-spawn.sh` installs one firstmate-owned global turn-end hook under `$GROK_HOME/hooks/`, or `~/.grok/hooks/` when `GROK_HOME` is unset, and drops a per-task `.fm-grok-turnend` pointer in the worktree, with teardown removing the task token and pointer.
For Pi secondmate launches, `fm-spawn.sh` starts Pi with `-e` pointed at the secondmate home's own tracked `.pi/extensions/fm-primary-pi-watch.ts` and `.pi/extensions/fm-primary-turnend-guard.ts`, both already present from the secondmate home's git worktree.

## Toolchain

On session start the first mate detects what its required toolchain is missing or too old and lists each problem with an exact install command.
It installs those tools only after you say go.
Required tools come in two parts: a universal toolchain every home needs, and the backend delta owned in code by `fm_backend_required_tools` in `bin/fm-backend.sh`.
The universal toolchain is node, git, gh with GitHub auth via `gh auth login`, gh-axi, chrome-devtools-axi, lavish-axi, and compatible tasks-axi per "Backlog backend" above.
This section is the single owner of that universal toolchain list; the backend guide's prerequisites point here and add only backend-specific tools.
In that list, gh-axi, chrome-devtools-axi, and lavish-axi cover GitHub reads, browser, and rich-review operations, and tasks-axi backs backlog mutations.
GitHub mutations and every `bin/` script stay on plain gh, because gh-axi is a per-agent read convenience and never a script dependency.
The backend delta is `tmux` itself plus the `treehouse` worktree provider, and the `treehouse` durable-lease upgrade check runs against the installed binary.
`tasks-axi` is a required bootstrap tool, the same class as `lavish-axi`.
An absent or incompatible `tasks-axi` reports `MISSING: tasks-axi (install: npm install -g tasks-axi)`; when `config/backlog-backend` is not `manual` and compatible `tasks-axi` is on `PATH`, bootstrap also prints `TASKS_AXI: available` and firstmate uses its verbs for routine backlog mutations, otherwise it hand-edits `data/backlog.md` until installation is approved and completed.
Bootstrap also reports a `TANGLE:` line when `FM_ROOT` is on a named non-default branch; follow the printed checkout remediation rather than treating it as an installable tool problem.
In a read-only session that did not get the fleet lock, the same line is advisory and omits the checkout command.
The locked session-start bootstrap step also runs a best-effort project clone refresh through `fm-fleet-sync.sh`.
It emits `FLEET_SYNC:` for skipped refreshes that may matter, recovered self-heals, and `STUCK:` alarms.
Normal completed runs keep local-only and no-origin skips silent.
If bootstrap kills a timed-out refresh, it replays any completed `fm-fleet-sync.sh` output before the aggregate timeout skip so no finished result is lost.
A killed refresh (or a teardown process kill) can leave an orphaned `.git/packed-refs.lock` in a clone, which makes the next refresh's fetch fail with Git's `Unable to create '...packed-refs.lock': File exists`.
On that signature only, `fm-fleet-sync.sh` retries the fetch with a bounded wait for the lock to self-clear, then removes the lock and retries once more only when it can prove the lock stale, exactly like the `fm-teardown.sh` `index.lock` recovery.
It never removes a live lock, leaves any other failure shape untouched, and prints every wait, retry, and removal to stderr plus a one-line `recovered:` summary to stdout on success so that this session-start relay still surfaces the recovery.
The locked session-start bootstrap step also runs the guarded local secondmate sync for recorded live secondmate homes, then propagates declared inheritable local config into each validated live home.
It emits `SECONDMATE_SYNC:` only when a home was skipped for an actionable sync reason or config inheritance failed, and `NUDGE_SECONDMATES:` only when a running home advanced and its instruction surface (`AGENTS.md`, `bin/`, or `.agents/skills/`) changed.
`NUDGE_SECONDMATES:` lists stable `fm-<id>` task selectors; the `bootstrap-diagnostics` skill owns the send procedure.
The same bootstrap run also emits `SECONDMATE_LIVENESS:` for live secondmate endpoints: `already-live` and `respawned` are handled states, while `skipped` or `respawn failed` means the secondmate still needs attention.
For a mid-session inherited config edit where tracked-file sync and reread nudges are not needed, run `bin/fm-config-push.sh`.
It uses the same live secondmate discovery and propagation helper as bootstrap, prints each live home's `crew-harness` and `backlog-backend` result as `pushed`, `unchanged`, `skipped`, or `error`, and exits non-zero only for real propagation errors.
That live discovery starts from `state/*.meta` records with `kind=secondmate`; `data/secondmates.md` only backfills `home=` for older or incomplete meta records.
Skipped items, such as a destination checkout that does not yet gitignore the item, are visible warnings but not hard failures.

## Environment variables

Runtime tuning via environment variables (defaults shown):

```sh
FM_HOME=                 # optional operational home for most scripts, unset means this repo root; fm-send requires it explicitly
FM_ROOT_OVERRIDE=        # override firstmate repo root and tangle-guard target; also legacy whole-root override when FM_HOME is unset
FM_STATE_OVERRIDE=       # alternate state dir, mainly for tests
FM_DATA_OVERRIDE=        # alternate data dir, mainly for tests
FM_PROJECTS_OVERRIDE=    # alternate projects dir, mainly for tests
FM_CONFIG_OVERRIDE=      # alternate config dir, mainly for tests
FM_SESSION_START_STATUS_TAIL=5   # state/*.status lines printed per task in the session-start digest
FM_BOOTSTRAP_DETECT_ONLY=0   # internal/read-only session-start mode: skip bootstrap's mutating sweeps and print advisory TANGLE wording
FM_GUARD_READ_ONLY=0    # internal/read-only guard mode: keep alarms but suppress drain, supervision repair, and checkout repair commands
FM_GUARD_CONTINUE_LINE='This is a supervision warning only; the guarded operation WILL still run.'   # banner continuation line; fm-send.sh overrides it to name the requested message specifically
FM_SPAWN_WORKTREE_TIMEOUT=900   # absolute ceiling, seconds, on waiting for `treehouse get` to hand over a worktree; only reached while the pane is visibly still working (a measured cold optiroq install is 137s)
FM_SPAWN_WORKTREE_STALL=300     # seconds a busy-but-silent provisioning pane may produce nothing before it is called stuck; 0 disables
FM_SPAWN_WORKTREE_SETTLE=5      # seconds before an IDLE provisioning pane may be believed at all: for the first ~35ms after send-keys the shell has not consumed the command, so a healthy pane looks exactly like one whose command exited
FM_SPAWN_WORKTREE_IDLE_CONFIRM=3  # consecutive idle probes (after the settle) required before a pane is called failed
FM_POOL_WARM=1                  # 0 disables preventive pool warming entirely (bin/fm-pool-warm.sh, triggered by the watcher on the FM_CHECK_INTERVAL cadence)
FM_POOL_WARM_TIMEOUT=1800       # ceiling on ONE warm, seconds; a hung install must never hold the pool lock and its treehouse lease forever (13x the measured 137s cold install)
FM_POOL_DISK_BUDGET_GB=20       # per-project-pool disk ceiling; warming STOPS and reports rather than filling the disk. Also settable per home in config/pool-disk-budget-gb. Sized by project, not slot count: optiroq is ~2.8 GB/slot, firstmate ~6 MB/slot
FM_POOL_DISK_BUDGET_KB=         # internal/test override of the above in KB, so the budget can be exercised without staging 20 GB
FM_MEM_RESERVE_GB=4             # memory reserve: while MemAvailable is below it, a spawn waits before creating its window and a pool warm skips its pass. Also settable per home in config/mem-reserve-gb. Sized for a 15.6 GB box whose crews peak at a median 2.4 GB
FM_SPAWN_MEM_WAIT_MAX=1800      # seconds a spawn waits for the memory reserve before launching anyway; a spawn queues, never refuses
FM_SPAWN_MEM_POLL=30            # seconds between a waiting spawn's memory re-checks
FM_CREW_MEMORY_HIGH=8G          # MemoryHigh for the user systemd scope each ship/scout crew launches in; a crew past it is throttled, never killed. 0 or off disables. Also settable per home in config/crew-memory-high. A box without a usable user systemd launches crews unscoped
FM_MEMINFO=/proc/meminfo        # internal/test override of the file MemAvailable is read from; an unreadable file never makes anything wait
FM_TREEHOUSE_ROOT=~/.treehouse  # treehouse's pool root; also where the POOL-scoped warm lock lives, so secondmate homes sharing a pool contend for one lock
FM_DISK_PATH=/tmp               # filesystem bin/fm-disk-guard.sh measures; the sweeps always act on their own allowlisted roots regardless
FM_DISK_WARN_FREE_GB=20         # free space at or below which the guard's warn tier fires. Paired with a percentage below because neither survives both box sizes alone: a 4T disk at 92% has 320G free and needs nothing
FM_DISK_CRITICAL_FREE_GB=8      # ... and the critical tier
FM_DISK_WARN_USED_PCT=85        # used percentage at or above which the warn tier fires; whichever of the two signals reads worse picks the tier
FM_DISK_CRITICAL_USED_PCT=92    # ... and the critical tier
FM_DISK_CACHES='npm tmpbuild playwright'  # which cache families the guard may clear; empty disables all of them. Complements FM_POOL_DISK_BUDGET_GB, which is preventive and per-pool, where this is reactive and whole-disk
FM_DISK_NPM_WARN_AGE_DAYS=7     # npm cache files unwritten and unread for more than this many days go at the warn tier; the cache itself always stays
FM_DISK_NPM_CRITICAL_AGE_DAYS=1 # ... and at the critical tier
FM_DISK_CDK_AGE_DAYS=3          # age past which a cdk.out* synth staging dir is dead. These are output, not a cache - the next synth rebuilds them - so the age window is the whole safety model; raise it if you inspect cloud assemblies after the run
FM_DISK_TMP_ROOT=/tmp           # where the cdk sweep looks for staging dirs
FM_DISK_GUARD_INTERVAL=900      # seconds between watcher disk checks. Flat, unlike the backing-off heartbeat: a disk fills fastest exactly when the fleet is busiest
FM_DISK_GUARD_TIMEOUT=120       # ceiling on one guard run from the watcher; the supervision loop must never be stalled by a janitor
FM_POLL=15              # seconds between watcher poll cycles
FM_HEARTBEAT=600        # base seconds between heartbeat scans; no-change heartbeats are absorbed while idle
FM_HEARTBEAT_MAX=7200   # heartbeat backoff cap
FM_CHECK_INTERVAL=300   # seconds between slow checks (e.g. merge polls)
FM_CHECK_TIMEOUT=30     # seconds allowed per slow check script
FM_CODEX_WATCH_CHECKPOINT=180   # seconds per foreground watcher checkpoint in Codex primary supervision
FM_CREW_STATE_BIN=bin/fm-crew-state.sh   # test override for the current-state reader used by working/paused watcher triage
FM_LOCK_STALE_AFTER=2   # seconds before dead-pid lock records can be reclaimed; mid-acquire locks keep at least 2s grace
FM_GUARD_GRACE=300      # seconds before guard warnings, arm health checks, and the primary turn-end guard treat a watcher beacon as stale
FM_ARM_CONFIRM_TIMEOUT=10   # seconds fm-watch-arm waits to confirm a fresh watcher before reporting FAILED
FM_ARM_ATTACH_POLL=0.5  # seconds between checks while fm-watch-arm is attached to an existing healthy watcher cycle
FM_ARM_STANDBY_POLL=1   # seconds between checks while a duplicate arm is parked waiting for the arm that owns supervision to end
FM_ARM_STANDBY_SETTLE=0.5   # seconds a parked arm waits after taking the arming marker before trusting it won the promotion race
FM_ARMING_GRACE=30      # seconds an UNVERIFIABLE state/.watch.arming marker (a SIGKILLed arm's orphan) is still tolerated by the guards; a live identity-matched arm counts regardless of marker age
FM_ARM_RELAUNCH_MAX=8   # information-free watcher deaths fm-watch-arm replaces in place before reporting FAILED instead of relaunching again
FM_ARM_CHURN_WINDOW=600 # seconds after which the quiet-exit count resets, so slow churn over hours never accumulates into a false alarm
FM_ARM_BACKOFF_MAX=30   # cap on the exponential backoff between quiet-death relaunches
FM_ARM_LOG_MAX=200      # lines kept in state/.watch-arm.log, the per-relaunch churn record
FM_OPENCODE_ARM_READY_TIMEOUT_MS=12000   # milliseconds the OpenCode primary watcher plugin waits for an arm attempt to report started, healthy, wake, or failure
FM_WATCHER_STALE_GRACE=300   # defaults to FM_GUARD_GRACE; seconds a live watcher lock may have a stale beacon before re-arm errors
FM_SIGNAL_GRACE=30      # seconds to coalesce nearby status and turn-end signals into one wake
FM_CAPTAIN_RE='done:|needs-decision:|blocked:|failed:'   # OPT-IN whole-line regex; UNSET (the default), a status line is captain-relevant only when its LEADING VERB is done/needs-decision/blocked/failed, so prose in a working: note never escalates
FM_CLASSIFY_PAUSED_VERB=paused     # leading status verb for a declared external wait; not captain-relevant, and distinct from blocked
FM_WT_PROBE=1                      # 0 disables the worktree-activity probe entirely (turn-end bodies and the watcher's per-poll work evidence)
FM_WT_PROBE_MAX_FILES=20000        # tracked-file cap above which the probe skips its modified-file leg and reports dirty=? honestly
FM_WT_FRESH_SECS=120               # a worktree that moved this recently counts as still-moving work, so the spinning check does not fire on it
FM_WT_STAT_BATCH=200               # modified-file paths per stat invocation in the worktree probe (forks, not files, are the cost)
FM_WT_STILL_SECS=1800              # a LIVE pane whose worktree has not moved this long surfaces once as class=spinning; 0 disables
FM_STALE_ESCALATE_SECS=240         # idle seconds before a provably-working stale pane escalates; stale panes whose crew is not provably working surface immediately unless they declare the pause verb
FM_PAUSE_RESURFACE_SECS=3600       # seconds before an idle declared external wait re-surfaces for a recheck in the watcher or away-mode daemon
FM_WEDGE_DEMAND_INSPECT_COUNT=3    # consecutive provably-working stale escalations on the same unchanged pane before demand-deep-inspection is added
FM_WATCH_TRIAGE_LOG_MAX_BYTES=262144   # size cap for the watcher's absorbed-wake debug log
FM_FLEET_SYNC_BOOTSTRAP_TIMEOUT=     # optional seconds allowed for bootstrap's best-effort clone refresh; unset/blank defaults to max(20, 5 + 3 * origin-backed-project-count)
FM_FLEET_PRUNE=1        # set to 0 to skip pruning local branches whose upstream is gone
FM_GRAPH_REINDEX_MODE=  # codebase-memory index mode override; unset/blank means config/graph-reindex-mode, then full. `off` disables both the refresh and the brief's graph guidance
FM_GRAPH_CLI=           # codebase-memory binary override (path or PATH name); unset means `codebase-memory-mcp` on PATH, then ~/.local/bin/codebase-memory-mcp
FM_GRAPH_LOOKUP_TIMEOUT_SECS=10   # ceiling on one graph lookup, which sits in front of a brief scaffold
FM_GRAPH_REINDEX_TIMEOUT_SECS=480 # ceiling on one graph refresh; it stops a hung CLI only, since a healthy refresh takes 20-30s
FM_STALE_WORKTREE_LOCK_AGE_SECS=30       # min mtime age before fm-teardown.sh treats a leftover worktree git index.lock as provably stale
FM_TREEHOUSE_RETURN_LOCK_RETRIES=3        # retries after a treehouse return fails on the transient git index.lock signature
FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=1 # seconds fm-teardown.sh waits before each retry after that signature
FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=   # legacy alias for FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS when the new variable is unset
FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=3        # fetch retries after fm-fleet-sync.sh hits the orphaned .git/packed-refs.lock signature
FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=1 # seconds fm-fleet-sync.sh waits before each of those retries
FM_FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS=30       # min mtime age before fm-fleet-sync.sh treats a leftover packed-refs.lock as provably stale
FM_BUSY_REGEX='esc (to )?interrupt|Working\.\.\.|Ctrl\+c:cancel'   # busy-pane signatures, shared by the watcher, fm-crew-state's pane fallback, and the tmux helper
FM_COMPOSER_IDLE_RE=    # optional empty-composer regex, applied after ghost and border stripping
FM_COMPOSER_GHOST_LUMA_MAX=128   # max perceived luminance (0.299R+0.587G+0.114B, 0-255) for a TRUECOLOR foreground to count as de-emphasised ghost/placeholder text and be stripped; dim/faint (SGR 2) is stripped regardless. Assumes a dark terminal theme (bin/fm-composer-lib.sh's fm_composer_strip_ghost)
# filed findings (bin/fm-file-finding.sh); the target itself is config/product-tracker above
FM_ASANA_PROJECT=       # board gid override, pinning every repository to one board; unset means config/product-tracker's project=/project.<repo>=, and with neither the finding is held locally instead of filed
FM_ASANA_SECTION=       # triage section gid override for the DEFAULT board only, since a section gid names nothing on another board; unset means config/product-tracker's section=, and with neither the card is filed into the project's default place
FM_ASANA_API=https://app.asana.com/api/1.0   # API base; overridden only by tests, which must never reach the real API
FM_FINDING_SCAN_PAGES=20    # pages of 100 open tasks scanned for the dedupe trailer before the scan reports "cannot verify" and defers rather than risk a duplicate
FM_FINDING_HTTP_TIMEOUT=20  # seconds per tracker HTTP call; a slow tracker defers the finding, it never fails the crew's task
FM_FINDING_COMPARE_CMD=     # the model command that compares a finding with the open Triage cards (prompt on stdin, answer on stdout); unset means 'claude -p --model haiku', and a failed compare files a new card
FM_FINDING_COMPARE_TIMEOUT=60  # seconds before the compare counts as unreachable
GROK_HOME=              # optional Grok config home for firstmate's global grok turn-end hook; defaults to ~/.grok
FM_SEND_RETRIES=3       # fm-send Enter-retry attempts after typing the line once
FM_SEND_SLEEP=0.4       # seconds between fm-send submit checks
FM_SEND_SETTLE=1        # seconds fm-send waits after a successful text submit; 0 disables
# sub-supervisor (bin/fm-supervise-daemon.sh); presence-gated via /afk
FM_SUPERVISOR_BACKEND=             # optional supervisor pane backend override; tmux only, otherwise detects $TMUX_PANE before the tmux fallback
FM_SUPERVISOR_TARGET=              # optional supervisor pane target override; a tmux target, otherwise auto-detected
FM_INJECT_SKIP=heartbeat           # |-prefixes force-self-handled bypassing classification; empty disables
FM_ESCALATE_BATCH_SECS=90          # buffer window for batched escalation digests; 0 = flush immediately
FM_MAX_DEFER_SECS=300              # max buffered escalation age before retry plus wedge alarm; 0 disables
FM_PENDING_FROZEN_SECS=600         # seconds a pending composer must stay byte-identical under continuous observation before the force flush drains it; 0 restores the unbounded refusal
FM_PENDING_SAMPLE_GAP_MAX=120      # longest gap between two composer observations that still counts as continuous; a longer gap restarts the freeze window
FM_AFK_PREFLIGHT=1                 # away-mode entry proves the supervisor composer reads empty before starting; 0 skips the check and leaves the wake path unverified
FM_WEDGE_ALARM_CHANNEL=            # override config/wedge-alarm with one active-alert directive for the wedge alarm; off|auto|osascript|command:<cmd>; absent = auto (macOS -> an OS notification)
FM_WEDGE_ALARM_EXEC=              # notifier seam: route every channel (osascript, command:) through this command as `<cmd> <channel> <summary>`; "discard" fires nothing; unset in production; the daemon defaults it to "discard" when sourced so no test posts a real notification (docs/wedge-alarm.md)
FM_WEDGE_ALARM_TIMEOUT_SECS=10    # maximum seconds for each osascript, override, or command: notifier before its watchdog terminates it and continues to the next channel; invalid or zero values use 10
FM_INJECT_FAIL_SLEEP=30            # seconds to back off when the supervisor pane is unavailable
FM_INJECT_CONFIRM_RETRIES=3        # daemon Enter-retry attempts after typing a digest once
FM_INJECT_CONFIRM_SLEEP=0.5        # seconds between daemon submit checks
FM_HEARTBEAT_SCAN_SECS=300         # cadence of the catch-all status scan for missed user verbs
FM_HOUSEKEEPING_TICK=15            # seconds between batch-flush, stale/pause-recheck, and scan passes
FM_CRASH_THRESHOLD=10              # watcher crashes allowed inside FM_CRASH_WINDOW before daemon backoff
FM_CRASH_WINDOW=60                 # seconds in the crash-loop detection window
FM_CRASH_BACKOFF=60                # seconds to wait after crossing the crash threshold
FM_CRASH_NORMAL_SLEEP=5            # seconds to wait after an isolated watcher crash
FM_LOG_MAX_BYTES=1048576           # daemon log size that triggers trimming
FM_LOG_KEEP_LINES=2000             # daemon log lines kept when trimming
# mission mode envelope (bin/fm-mission.sh); the single outer tripwire per mission
FM_MISSION_MAX_TASKS=15            # default max tasks in a mission plan before a runaway-plan pause; per-mission overridable with `new --max-tasks`
FM_MISSION_MAX_SPEND=50            # default max mission spend in USD before a pause; per-mission overridable with `new --max-spend`
FM_MISSION_MAX_HOURS=12            # default max mission wall-clock hours before a pause; per-mission overridable with `new --max-hours`
FM_MISSION_SUFFIX=                 # internal/test override for the random id suffix minted by `fm-mission.sh new`
FM_RECOVERY_CAP=3                  # max autonomous recovery attempts (retry/replan) per task before a mission's recovery rung must escalate to the captain (bin/fm-recovery-ledger.sh)
```

`fm-teardown.sh` retries only Git's `Unable to create '...index.lock': File exists` return failure up to `FM_TREEHOUSE_RETURN_LOCK_RETRIES` times.
`FM_TREEHOUSE_RETURN_LOCK_RETRIES` accepts a nonnegative integer, and an unset, blank, or invalid value uses the default of 3.
`FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS` accepts nonnegative whole or fractional seconds between attempts.
When it is unset or blank, `FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS` remains a compatible fallback, and a blank fallback uses the 1-second default.
An invalid nonblank wait falls back to 1 second rather than interrupting teardown.
Teardown never removes a lock during the retry window, and after that window it attempts stale-lock cleanup only for a still-present lock that passes the configured age and live-holder checks.

`fm-fleet-sync.sh` applies the same shape to an orphaned `.git/packed-refs.lock`: it retries only Git's `Unable to create '...packed-refs.lock': File exists` fetch failure up to `FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES` times (nonnegative integer; unset, blank, or invalid uses the default of 3), waiting `FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS` seconds (nonnegative whole or fractional; invalid falls back to 1 second) before each.
Only after those retries exhaust does it remove the lock, and only when it is provably stale - still present, mtime age at least `FM_FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS` (default 30), and no `lsof` holder of the lock file or of the clone worktree itself (a live `git` keeps that as its cwd even in the window after it closes the lock and before it exits).
A live lock, a missing `lsof`, any failed check, or any other fetch failure keeps today's behavior.
Every wait, retry, and removal is printed to stderr, and a successful recovery also prints one `recovered:` summary line to stdout so a session-start refresh - which discards fleet-sync stderr and relays only stdout - still surfaces it.
The shared staleness proof lives in `bin/fm-lock-lib.sh`, which both `fm-teardown.sh` and `fm-fleet-sync.sh` use.
