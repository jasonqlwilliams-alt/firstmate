#!/usr/bin/env bash
# Spawn a direct report: a crewmate in a treehouse or Orca worktree, or a
# secondmate in its isolated firstmate home.
# Usage: fm-spawn.sh <task-id> <project-dir> --mode <no-mistakes|direct-PR|local-only> --yolo <on|off> [--harness <name>|harness|launch-command] [--model <name>] [--effort <level>] [--backend <name>]
#        fm-spawn.sh <task-id> <project-dir> --scout [--harness <name>|harness|launch-command] [--model <name>] [--effort <level>] [--backend <name>] [--pi-posture system-vault-review]
#        fm-spawn.sh <task-id> [<firstmate-home>] [--harness <name>|harness|launch-command] [--model <name>] [--effort <level>] [--backend <name>] --secondmate
#   --mode and --yolo are this task's delivery contract, REQUIRED for every ship
#   spawn and refused on --scout and --secondmate spawns. Firstmate resolves both
#   per task at intake (AGENTS.md section 7); data/projects.md holds the captain's
#   standing posture as context, not as this task's answer, so a spawn never looks
#   the mode up. A ship spawn additionally reads the brief's recorded
#   "Delivery contract: mode=<mode>" line and REFUSES a mismatch, so the worker's
#   instructions and the recorded task delivery cannot drift apart; a brief
#   scaffolded before that line existed warns once and launches on the flag. A
#   ship or scout spawn also refuses leftover `{TASK}` / `{FIRSTMATE_SPEC}`
#   placeholders, an empty Task, or an incomplete pair of Task subsections.
#   Every ship or scout spawn renders `launch-brief.md`; for a no-mistakes ship
#   it also carries the current `--intent` contract and the extracted captain
#   intent. A legacy mixed Task is accepted there only under bin/fm-dod-lib.sh's
#   provenance-marking rules; unmarked legacy Tasks stop for migration rather
#   than becoming intent. That library owns the parsing and intent rules. When
#   the explicit mode carries less rigor than the project's standing posture, a
#   loud one-line deviation notice is printed and the spawn continues.
#   no-mistakes-prod-only is a registry policy rather than a task mode and is
#   refused as a flag value.
#   Ship/scout launches always supply fm-dod-lib.sh's current worker role scope
#   using the same private launch-brief overlay. This never rewrites a project's
#   instruction files or a secondmate's charter.
#        fm-spawn.sh <task-id> --relaunch [--harness <name>] [--model <name>] [--effort <level>]
#   --relaunch launches a replacement agent for an EXISTING task into that
#   task's own recorded worktree, reusing the recorded endpoint when it still
#   exists. It is the launch half of the control plane (bin/fm-control.sh relaunch), which
#   owns the checkpoint, the progress note, stopping the previous agent, and the
#   transaction; call fm-control rather than this flag directly unless you are
#   deliberately re-launching an already-stopped task. Every identity axis -
#   backend, kind, project or home, worktree, endpoint - comes from the task's
#   validated state/<id>.meta, so --backend, --scout, --secondmate, a project
#   positional, and batch pairs are all refused alongside it; only harness,
#   model, and effort may change, which is what makes a harness switch one
#   ordinary relaunch. It refuses unless the recorded endpoint is positively
#   agent-free or authoritatively missing before launch on a backend with a
#   recovery-grade classifier (tmux or herdr), and clears the previous harness's
#   per-task wiring before activating the new incarnation. A missing endpoint is
#   recreated into the recorded worktree rather than adopted, so closing a pane
#   is not a one-way door. The replacement still never starts outside the copy
#   holding the work: an agent-free tmux or Herdr shell outside the recorded
#   worktree is told once to return and must confirm that path before launch.
#   Control's internal FM_CONTROL_RELAUNCH_PREPARE directory is accepted only
#   from the parent holding the task's control lock. The ready marker is
#   published only after prepare_relaunch succeeds under the preparation
#   contract in docs/agent-control.md.
#   It waits for control's continue marker after exit, retaining its other
#   locks and the resolved launch profile throughout.
#   A pool-slot allocation lock is held only through ownership proof and
#   worktree re-entry, then released before that wait. After continue it is
#   taken again, waiting rather than refusing, and the slot claim is proven
#   again before the post-stop return; it is released once re-entry is confirmed.
#   A live endpoint outside the recorded
#   worktree refuses preparation without sending shell commands. An exit that
#   unwinds the shell is repaired after stop;
#   transport failures at that point remain reported launch failures.
#   --harness <name> is the explicit per-spawn harness/profile adapter. The old
#   positional harness arg still works for back-compat.
#   --model <name> and --effort <low|medium|high|xhigh|max|ultra> are concrete profile
#   axes chosen by firstmate at intake. They are only threaded into harnesses whose
#   installed CLIs were verified to support that axis; unsupported axes are omitted
#   from that harness's launch rather than guessed. Ultra is the explicit
#   exception: bin/fm-harness.sh validate-native-effort owns its model scope;
#   supported Pi launches receive --codex-effort ultra, never --thinking ultra.
#   --backend <name> is the explicit runtime session-provider backend for this
#   exact task only (docs/configuration.md "Runtime backend" owns when that flag
#   is authorized). Without it, the script resolves FM_BACKEND, then
#   config/backend, then runtime auto-detection from the runtime firstmate's
#   environment: $TMUX, HERDR_ENV=1, or cmux runtime signals (via
#   bin/fm-backend.sh's fm_backend_detect, with cmux fallback details in
#   docs/cmux-backend.md),
#   then tmux.
#   Spawn-capable backends are the reference tmux adapter and experimental
#   herdr, zellij, orca, and cmux. Orca owns both the task worktree and
#   terminal, so ship/scout Orca spawns do not run treehouse get; cmux is a
#   session provider only, exactly like herdr/zellij, so it does. An
#   auto-detected herdr or cmux spawn prints a loud stderr notice;
#   auto-detected tmux stays silent; zellij and orca are never auto-detected.
#   codex-app is not a known backend yet; docs/codex-app-backend.md owns that
#   blocked backend contract. Default tmux spawns do not write backend= to meta;
#   absent backend= means tmux. cmux does not support --secondmate spawns yet.
#   A backend spawn refusal (missing dependency, version gate, unauthenticated
#   socket, or unsupported secondmate mode) is terminal for that selected backend;
#   callers must surface it instead of silently retrying another backend.
#   A herdr crewmate or scout is placed in the exact workspace of the firstmate
#   or secondmate process launching it, resolved from that process's own herdr
#   pane rather than from a workspace label (herdr enforces no label uniqueness,
#   so a label cannot tell two "firstmate" workspaces apart). A claimed parent
#   identity that is unreadable, contradictory, stale, or from another herdr
#   session stops the spawn before any worker endpoint exists. A launcher
#   outside herdr has no workspace to inherit and uses this home's own labeled
#   workspace, which must then match exactly one. --secondmate is the deliberate
#   exception: it stands up that secondmate home's own workspace.
#   Herdr worker metadata records herdr_terminal_id from the tab creation
#   response. The identity follows the terminal into its isolated worktree
#   and is refreshed when relaunch creates a replacement.
#   Herdr additionally uses a presentation-only layout by default when the
#   selected client and running server meet the Herdr 0.8.0 floor. The local
#   config/herdr-presentation-spaces file can say off to disable it or on to
#   opt in below that floor; an empty file remains the historical opt-in form.
#   A clean fresh task first writes state/<id>.herdr-presentation atomically,
#   then creates a disposable
#   workspace containing only the ordinary task pane. A successful clean create
#   upgrades its attempt journal with exact home, session, workspace, tab, pane,
#   parent, and label bindings. That complete binding plus a matching worker
#   terminal may replace one exact agent-free husk in place.
#   The journal, visible token, and labels alone are never endpoint or ownership
#   authority. See docs/herdr-backend.md "Presentation spaces" for the flat
#   fallback and refusal conditions.
#   A clean projected create or exact resume makes one bounded attempt to hold
#   the one session-scoped presentation-order lock (keyed by named session plus
#   canonical socket, outside any home's state/) through launch handoff. Lock
#   contention warns and falls back to the ordinary flat layout before any
#   projection mutation. The exact response-derived new workspace is inserted
#   immediately after its owning parent (firstmate or 2ndmate-<id>) contiguous
#   child block. Ordering never authorizes lifecycle cleanup, and any
#   unavailable, ambiguous, or failed move warns while the spawn continues.
#   Every projected create, prune, and move captures and verifies the named
#   session's exact active workspace and tab. A detected focus change restores
#   only that exact tab id; an ambiguous pre-operation snapshot refuses the
#   focus-sensitive presentation mutation.
#   Every single-task invocation holds one task-id-scoped lock across backend
#   creation through metadata publication, so concurrent same-id spawns serialize
#   even when they select different backends. A fresh spawn first takes the
#   per-home task-set lock and refuses rather than waits when forced teardown owns
#   it; relaunch is exempt because the existing task's control lock covers it.
#   A fresh Treehouse-backed spawn also takes the project-identity lock in the local
#   root Firstmate home's state directory before slot allocation and holds it through
#   task metadata publication. Teardown holds that same lock while proving and
#   returning a slot, so allocation cannot reuse a slot before its owner record
#   is published. Under that same lock it writes the slot's owner claim, which is
#   what lets teardown leave a slot reassigned since untouched; bin/fm-wake-lib.sh
#   owns the claim and bin/fm-teardown.sh owns what it protects.   A slot that
#   cannot be claimed refuses the spawn rather than launching a worker whose slot
#   could later be released out from under its successor. After treehouse get
#   settles and before this spawn claims the slot, the same cross-home record
#   scan teardown uses for exclusivity must find no live worktree= or home=
#   naming that path; bin/fm-wake-lib.sh owns the scan. A slot any home still
#   records is refused rather than claimed, returned, or launched into: returning
#   it would reset the occupying copy, and claiming it would hide that occupancy
#   behind this task's owner file. A leftover claim whose named owner is gone
#   from this same home, or whose live owner is recorded there in another
#   worktree, is recycled under that lock so later same-home slot reuse is not
#   poisoned. A leftover that names a task from another home is
#   refused rather than overwritten; bin/fm-teardown.sh
#   --release-orphaned-slot-claim is the supported drop of that leftover. A
#   spawn that aborts before publishing a record, after identifying its acquired
#   slot, returns the lease only when the slot is untouched and the lease and
#   claim still match. A modified or uncertain slot keeps its lease for
#   inspected recovery. While
#   the allocation lock is held, abort drops this spawn's own claim. An abort
#   after metadata publication has released that lock leaves the claim in
#   place, so a later spawn of the same task may reclaim it, a
#   later same-home spawn may recycle it once that task no longer records it, and
#   a spawn from another home must refuse until the leftover is released.
#   The local root is whatever bin/fm-wake-lib.sh's
#   fm_firstmate_root_home resolves, so a home seeded from another machine anchors
#   that lock itself rather than failing to resolve one;
#   contention refuses rather than waits.
#   With no harness arg, a crewmate/scout spawn resolves the CREW harness only when
#   config/crew-dispatch.json is absent. When that file exists, crewmate/scout
#   spawns require an explicit harness so firstmate cannot silently skip dispatch
#   profile consultation. A --secondmate spawn is exempt and resolves the SECONDMATE
#   harness (config/secondmate-harness -> config/crew-harness -> own), so the
#   secondmate-vs-crewmate split is DURABLE across every respawn (recovery,
#   /updatefirstmate, restart). A bare adapter name (claude|codex|opencode|pi|pi-signed|grok|kimi|cursor|gemini|muse|rovo|omp|agy)
#   overrides it for this spawn (either kind). A non-flag string containing
#   whitespace is treated as a RAW launch command - the escape hatch for verifying
#   new adapters. For pi and pi-signed, fm-spawn resolves the selected executable
#   name from PATH once, probes that concrete path with --help, and launches the
#   same path. It adds --tui-mode regular only when that help advertises the flag;
#   a failed or inconclusive probe omits it so older Pi versions remain launchable.
#   A missing selected executable refuses before endpoint creation, and pi-signed
#   never falls back to pi.
#   --pi-posture system-vault-review is the Continuum system-vault review-only Pi
#   harness. It is scout-only on pi or pi-signed, refused for ships, secondmates,
#   raw launch commands, and every other adapter. bin/fm-pi-system-vault-reviewer.sh
#   owns the pinned model, tool allowlist, prompt, reviewer skill, Fable/Hugging
#   Face refusals, catalog check, and receipt JSON. When the flag is set and
#   --model or --effort is omitted, spawn applies that pin and xhigh. A relaunch
#   restores pi_posture= from task meta when the flag is omitted. The generated
#   command keeps the Firstmate-owned -e turn-end extension and otherwise disables
#   skill, prompt-template, context-file, and extension discovery, and ignores
#   project-local files (--no-approve).
#   For omp (Oh My Pi), fm-spawn resolves the `omp` executable from PATH once and
#   refuses when it is absent. Every omp launch clears the foreign harness
#   markers (omp publishes none of its own), sets the Firstmate-owned
#   FM_OMP_HARNESS=omp detection marker, suppresses the first-run provider
#   wizard with OMP_SKIP_SETUP=1, forces --auto-approve, pins the working
#   directory with --cwd, and passes the tracked worker posture overlay
#   .omp/fm-worker-overlay.yml through --config. That overlay pins composer
#   shape, plan mode off, prewalk off, and the non-interactive usage-reserve
#   policy for the one session only (--auto-approve alone owns approval); the
#   captain's own ~/.omp/agent/config.yml (model roles, providers, theme) is
#   never written.
#   A model written as <provider>/<id> is validated against `omp models --json`
#   only when that provider appears in the listing; a provider absent from the
#   listing (an extension-registered provider such as claude-bridge, which omp
#   never lists) passes through unvalidated with a stderr notice, and a bare
#   fuzzy pattern is left to omp's own matcher. A crewmate or scout loads its
#   per-task busy-state extension with -e from state/ (outside the worktree, so
#   auto-discovery cannot load it a second time); a secondmate passes no -e at
#   all and relies on omp auto-discovering the home's tracked .omp/extensions/
#   (verified, omp 18.1.11: a file named both ways loads twice, and discovery is
#   cwd-only with no trust dialog).
#   config/secondmate-harness may also carry an optional model and effort as extra
#   whitespace-separated tokens ("<harness> [<model>] [<effort>]"). For a
#   --secondmate spawn, those tokens apply only when this spawn also resolves its
#   harness from config/secondmate-harness. An explicit per-spawn --harness,
#   positional harness arg, or raw launch command starts with clean model/effort
#   defaults unless the caller also passes explicit --model/--effort flags. When
#   the file governs the spawn, its model/effort tokens are re-resolved on every
#   respawn exactly like the harness axis, and explicit --model/--effort flags
#   still win over the file's tokens.
#   A --secondmate spawn also propagates the primary's declared inherited local
#   material, so the secondmate's OWN crewmates inherit primary config and the
#   secondmate receives the primary's read-only shared captain-preference file
#   (fm-config-inherit-lib.sh). A successful launch clears pending inherited
#   config reread generations because the new agent reads the converged files.
#   --scout records kind=scout in the task's meta (report deliverable, scratch worktree;
#   see AGENTS.md task lifecycle); --secondmate records kind=secondmate and launches in a
#   provisioned firstmate home; the default is kind=ship.
#   Before a secondmate launch, the home is fast-forwarded to the primary's
#   default-branch commit when safe: directly for a local home, or through the
#   configured host for a remote home. Skipped syncs warn and launch unchanged.
#   Ship/scout spawns refuse to launch unless the resolved task path is a real
#   git worktree root distinct from both the spawning project and its repository's
#   primary checkout, including when the spawning project is a linked worktree.
#   On the backends that discover that path by reading the task pane's own cwd,
#   the same isolation test screens every read: a pane still showing the project
#   or the repository primary while `treehouse get` prepares the slot is waited
#   out as a transient rather than adopted and then refused, so a home that is
#   itself a linked worktree of the project repository still launches. A pane
#   that never reaches an isolated worktree refuses at the end of that wait,
#   naming the last path seen and why it was rejected.
#   That placement is proven only at launch. Every ship or scout pane therefore
#   also receives `export FM_TASK_ID=<task-id>` before the launch command, on
#   the same channel as GOTMPDIR, and bin/fm-test-run.sh refuses to execute the
#   behavior suite from the repository primary checkout while that marker is
#   set (its header owns the refusal). A secondmate runs in its own home and is
#   not marked.
#   Only after this isolation check, every fresh ship or scout requires a clean
#   task worktree. When an origin configuration is detected, spawn fetches it,
#   resolves the current remote default branch, and resets to its tip. When none
#   is detected, spawn skips that remote freshness check and launches from the
#   clean worktree's current HEAD. Relaunch reuses the recorded worktree without
#   fetching or resetting its base. An unreachable detected origin, unresolved
#   default branch, or non-clean worktree refuses a fresh spawn rather than
#   risking a PR based on stale history or discarding local work.
#   A slot whose only deviation is a stale submodule gitlink is refused by that
#   same clean check, but is reported as a stale checkout naming each submodule
#   and both pins; nothing is converged or removed, and no remedy is suggested.
#   That report is only reached when each submodule's checked-out commit is
#   already contained in one of its remotes, so a submodule carrying an unpushed
#   commit keeps the conservative uncommitted-work refusal instead. That
#   containment test reads local refs only and never fetches, so this gate stays
#   usable offline; a stale remote-tracking ref can therefore make an unpushed
#   commit look contained, which is exactly why no remedy command is printed.
# Batch dispatch: pass one or more `id=repo` pairs instead of a single <id> <project>, e.g.
#     fm-spawn.sh fix-a-k3=projects/foo add-b-q7=projects/bar [--scout]
#   Each pair re-execs this script in single-task mode, so the single path stays the only
#   source of truth; shared --scout/--harness/--model/--effort/--backend/--mode/--yolo/--pi-posture
#   applies to every pair. A ship batch therefore carries one delivery contract, and each
#   pair still checks it against its own brief; a batch spanning modes is two invocations.
#   If config/crew-dispatch.json exists, shared --harness is required for crewmate
#   and scout batches. The loop lives here, in bash, so callers never hand-write a
#   multi-task shell loop (the tool shell is zsh, which does not word-split unquoted
#   $vars and silently breaks ad-hoc `for ... in $pairs` loops).
# Launch environment (config/launch-env-allowlist):
#   Absent means unchanged ambient inheritance. A present readable regular file
#   opts every launch (ship, scout, secondmate, raw command, and relaunch) into
#   /usr/bin/env -i followed by /bin/sh -c of the existing launch command.
#   Each line is one POSIX environment name, never a value or shell expression;
#   blank lines and lines beginning with # are ignored. Invalid input refuses
#   before launch, as do path inspection errors such as inaccessible config
#   directories. An empty file retains only the operational floor below.
#   Names are read once per spawn; values are expanded in the destination pane,
#   not copied from the invoking process or written into the launch text.
#   Unset names stay unset and empty values stay empty.
#   The fixed operational floor is HOME PATH USER LOGNAME SHELL TERM COLORTERM
#   LANG LC_ALL LC_CTYPE TMPDIR TMP TEMP GOTMPDIR, plus backend identity/routing:
#   TMUX TMUX_PANE HERDR_ENV HERDR_SESSION HERDR_SOCKET_PATH HERDR_PANE_ID
#   CMUX_WORKSPACE_ID CMUX_SURFACE_ID CMUX_TAB_ID CMUX_PANEL_ID CMUX_SOCKET_PATH
#   ZELLIJ ZELLIJ_SESSION_NAME ZELLIJ_PANE_ID FM_ZELLIJ_SESSION, plus the task
#   marker FM_TASK_ID that ship and scout panes receive above.
#   An enabled task trace also retains TRACEPARENT. Explicit Firstmate launch
#   assignments, including FM_CLASSIFY_RESERVED_KEY_PREFIXES, apply with or
#   without filtering. Raw commands must be POSIX sh compatible under this opt-in.
#   This is an exec environment boundary, not a sandbox for the pane's startup
#   shell, credential files, same-user processes, or later shell initialization.
#   See docs/configuration.md for provider/Git setup and supported limits.
# Claude permission mode (config/claude-permission-mode):
#   One token selecting the permission flag every claude launch (ship, scout,
#   secondmate, and relaunch) carries. Absent or `bypass` keeps today's
#   `--dangerously-skip-permissions`; `auto` launches with `--permission-mode
#   auto` instead, Claude Code's classifier-reviewed mode, for a captain who
#   refuses to run workers in bypass mode. Every other part of the claude launch
#   is unchanged. The token is the file's whitespace-trimmed content; any other
#   value, or an unreadable file, refuses the spawn before any endpoint,
#   worktree, or record exists and names the accepted values. The file is read
#   on every spawn and relaunch, so a change reaches the next launch without a
#   restart, and it is inherited into secondmate homes (bin/fm-config-inherit-lib.sh).
# Codex service tier (config/codex-service-tier):
#   Managed Codex launches check the opt-in in fm-spawn's environment.
#   See docs/configuration.md for the opt-in format, safeguards, and rollback.
# Cursor model allowlist (config/cursor-model-allowlist):
#   Spawn-time lock on every cursor launch (ship, scout, secondmate, relaunch).
#   After the live --list-models catalog check, the requested id must match a
#   glob from this file. Absent means the default glob cursor-grok-*. Auto,
#   empty, and model=default are always refused, even if a pattern would match
#   them, because omitting --model would let Cursor pick auto. A catalog id
#   that is not allowlisted is refused, so config/crew-dispatch.json can only
#   choose among allowed Grok ids and cannot reintroduce Composer, Claude,
#   Opus, Fable, GPT, Gemini, or auto. quota-axi is not consulted here: a
#   cursor,all_models exhausted_now reading is not a spawn refusal for an
#   allowlisted cursor-grok-* id. One glob per line; blank lines and lines
#   beginning with # are ignored. Invalid patterns or an unreadable
#   non-regular file refuse the cursor launch. See docs/configuration.md.
# Launch templates live in launch_template() below; placeholders replaced before launch:
#     __BRIEF__    absolute path to data/<task-id>/brief.md
#     __CLAUDEPERMFLAG__ the claude permission flag selected by config/claude-permission-mode
#     __CODEXCOMMAND__ the Codex command and any checked launch environment
#     __CODEXTIERFLAGS__ the Codex per-launch tier override
#     __PIBIN__    quoted concrete Pi-family executable path resolved from PATH
#     __PITUIMODE__ optional --tui-mode regular when that executable advertises it
#     __PIPOSTURE__ optional review-only Pi flags from --pi-posture system-vault-review
#     __TURNEND__  absolute path to state/<task-id>.turn-ended (for harnesses whose
#                  turn-end signal rides the launch command, e.g. codex -c notify=[...])
#     __PIEXT__    absolute path to state/<task-id>.pi-ext.ts (pi turn-end extension,
#                  written by this script; outside the worktree to avoid pi's trust gate)
#     __PITURNEND__ absolute path to .pi/extensions/fm-primary-turnend-guard.ts in a pi secondmate home
#     __PIWATCH__   absolute path to .pi/extensions/fm-primary-pi-watch.ts in a pi secondmate home
#     __OMPBIN__   quoted concrete omp executable path resolved from PATH
#     __OMPEXT__   absolute path to state/<task-id>.omp-ext.ts (omp busy-state and
#                  turn-end extension, written by this script; outside the worktree so
#                  omp's cwd-only auto-discovery cannot load it a second time)
#     __OMPWORKERCFG__ absolute path to the tracked .omp/fm-worker-overlay.yml posture overlay
#     __OPINPUT__   absolute path to the canonical operational-input encoder
#     __WORKTREE__  absolute path to the task worktree
#     __CURSORBIN__ resolved, cursor-verified executable for a cursor launch
#     __GEMINISETTINGS__ firstmate-owned per-task gemini settings file (busy-state hooks)
#     __ROVOBIN__   resolved, rovo-verified executable for a rovo launch
#     __AGYBIN__    resolved agy (Antigravity CLI) executable for an agy launch
#     __AGYHOOKS__  firstmate-owned per-task customization root
#                   state/<task-id>.agy-hooks, whose .agents/hooks.json carries
#                   agy's busy-state and turn-end hooks. Passed as a SECOND
#                   --add-dir workspace, because agy loads workspace-local hooks
#                   from every workspace path but a single --add-dir replaces
#                   the workspace set rather than extending it
# Verified per-harness turn-end hooks are installed automatically where enabled; some live outside the worktree.
# Kimi uses one surgically installed Firstmate region in $HOME/.kimi-code/config.toml,
# a firstmate-owned global hook and registry, and a gitignored per-task pointer.
# grok uses a firstmate-owned global hook under ${GROK_HOME:-$HOME/.grok}/hooks
# plus a gitignored .fm-grok-turnend worktree pointer and a state token.
# muse installs no hook at all - its plugin engine is off in the default build - so
# it writes state/<id>.muse-session to bind the pane to muse's own session event
# log; muse and gemini are crewmate/scout only and are refused for --secondmate.
# rovo installs no hook either - its eventHooks fire at tool granularity only,
# never turn-end - so it carries no busy-source wiring at all and no turn-end
# hook. A positional brief is dead-on-arrival (rovo loads, never works, and drops
# to an idle shell), so rovo launches BARE and receives an absolute brief pointer
# only after a TUI readiness gate, then a delivery-confirmation gate - the same
# launch-then-send shape as kimi. Its busy state is a screen-scrape fallback like
# grok. rovo is crewmate/scout only and is refused for --secondmate, like muse.
# agy (Antigravity CLI) installs no hook globally and writes nothing into the
# worktree either: its per-task PreInvocation/Stop hooks live in a
# firstmate-owned customization root under state/ that the launch names as a
# second --add-dir workspace. Every agy launch pre-registers the worktree in
# agy's own trustedWorkspaces store (bin/fm-agy-trust.sh) because
# --dangerously-skip-permissions does not cover its workspace-trust dialog, and
# validates --model against `agy models` because an unlisted model is a hard
# launch failure. agy runs Gemini models only: a launch without an explicit
# gemini-* --model, or a raw agy launch command, is refused before any side
# effect (bin/fm-agy-model-lib.sh owns that rule). agy is crewmate/scout only
# and is refused for --secondmate, like muse and rovo.
# cursor installs no per-task hook either: it writes state/<id>.cursor-session to
# bind the pane to cursor's own conversation transcript (projects root, the exact
# workspace path cursor records in .workspace-trusted, and the conversations that
# already existed for that workspace). It is launched through the verified binary
# resolver because `cursor` is not the CLI name. A cursor SECONDMATE instead runs
# the tracked project-scope .cursor/hooks.json in its own home, whose stop-hook
# park owns that home's supervision (docs/supervision-protocols/cursor.md).
# claude is the one harness whose pre-launch setup can REFUSE the spawn: before
# any per-task state exists, and before its worktree .claude/settings.local.json
# hooks are written, a non-secondmate claude launch pre-registers the worktree in
# the launching user's own Claude trust store through bin/fm-claude-trust.sh,
# because Claude's interactive workspace-trust dialog gates a fresh worktree and
# firstmate cannot answer it. That helper's header owns the structural scope test
# and every refusal; a failed registration stops this spawn rather than launching
# a worker that would wedge on the dialog. A --secondmate launch never runs it,
# so a claude secondmate home keeps its own one-time trust decision.
# Every claude launch also carries the attribution-off policy in its per-launch
# --settings JSON, so a spawned worker never writes a Co-Authored-By trailer,
# Claude-Session link, or generated-with line into a commit or PR body;
# launch_template() below owns the reason it cannot come from the captain's own
# settings.
# Publishing the record and moving this home's backlog item to In flight are one
# step, not two: bin/fm-backlog-transition-lib.sh owns that invariant, and this
# script performs the transition under the task's own meta lock before it reports
# success. A ship or scout dispatch therefore REFUSES up front, before any
# endpoint, worktree, or record exists, unless the home's backlog has an
# unheld, unblocked Queued or In flight item for the id; a transition that fails
# after publication attempts to roll back the new record and reports any
# endpoint and local copy left for manual cleanup. A relaunch re-reads the row
# instead of re-running the transition, so an eligible In-flight item is left
# untouched.
# The transition is
# skipped entirely for --secondmate spawns (persistent agents are not work
# items), on a config/backlog-backend=manual home, and in a markdown home that
# keeps no data/backlog.md. A configured non-markdown adapter remains
# active without a markdown file; any active automatic backend without
# compatible tasks-axi refuses before creating lifecycle state.
# On success prints: spawned <id> harness=<name> kind=<ship|scout|secondmate> [mode=<mode> yolo=<on|off>] window=<backend-target> worktree=<path>
# A ship task records the explicit mode/yolo it was passed; a secondmate spawn records
# mode=secondmate, yolo=off, home=, and projects=; a scout records neither, and both the
# success line and state/<id>.meta omit them.
# Every fresh spawn or relaunch records a new spawn_gen= incarnation token so durable
# consumers can distinguish a replacement worker that reuses the same task id.
# When the home session's frozen trace-context decision is enabled (see
# docs/configuration.md and bin/fm-trace-context-lib.sh), the meta also records
# one W3C traceparent= carrier, the same value injected into the pane as
# TRACEPARENT; the default-off path writes neither, leaving the generated meta
# and launch environment unchanged.
# When this home configures config/repository-policy.json, every ordinary worker
# is armed deny-by-default with bin/fm-delivery-guard.sh before an endpoint
# exists, and PR-based ships additionally require a valid policy entry. The
# shared pre-push hook then covers every worktree of that repository, while
# guarded git/gh/gh-axi PATH shims cover pushes and PR writes from the spawned
# worker. Fresh spawns and relaunches resolve the real tools outside physical
# fm-delivery-shims directories, including symlinked PATH entries/executables.
# A configured policy that has no safe entry for a PR-based ship's
# project refuses the spawn; an absent policy file arms nothing, installs no
# shim, and leaves every spawn path exactly as it is without the guard.
#   --traceparent <carrier> delivers a carrier that a REMOTE parent already
#   resolved and will record, instead of resolving one from this home's frozen
#   decision. It is accepted only for --secondmate spawns, only as a strictly
#   validated W3C traceparent, and exists because a remote secondmate's task
#   identity is owned by the parent home that holds its task metadata, while the
#   pane export happens on the remote host (bin/fm-remote-secondmate-control.sh).
#   Local spawns never pass it and resolve their own carrier exactly as before.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  # The whole leading comment block, ending at the first line that is not a
  # comment. Derived rather than a fixed line range, which silently truncated
  # this help mid-sentence every time the header above grew.
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"

# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"

resolve_directory_input() {
  local name=$1 path=$2 resolved raw_bytes
  raw_bytes=$(fm_backlog_bytes_of_string "$path") || return 1
  if ! fm_backlog_control_bytes_valid 0 "$raw_bytes"; then
    echo "error: $name directory contains an invalid control byte" >&2
    return 1
  fi
  case "$path" in
    /*) printf '%s\n' "$path"; return 0 ;;
  esac
  resolved=$(CDPATH='' cd -- "$path" 2>/dev/null && pwd -P) || {
    echo "error: $name directory cannot be resolved: $path" >&2
    return 1
  }
  printf '%s\n' "$resolved"
}

FM_HOME=$(resolve_directory_input FM_HOME "$FM_HOME") || exit 1
if [ -n "${FM_STATE_OVERRIDE:-}" ]; then
  FM_STATE_OVERRIDE=$(resolve_directory_input FM_STATE_OVERRIDE "$FM_STATE_OVERRIDE") || exit 1
fi
if [ -n "${FM_DATA_OVERRIDE:-}" ]; then
  FM_DATA_OVERRIDE=$(resolve_directory_input FM_DATA_OVERRIDE "$FM_DATA_OVERRIDE") || exit 1
fi
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# The repository delivery guard is opt-in per home: every arming, shim, and
# refusal below is skipped while config/repository-policy.json is absent, so an
# unconfigured home spawns exactly as it did before the guard existed.
DELIVERY_POLICY_PRESENT=0
if [ -e "$CONFIG/repository-policy.json" ] || [ -L "$CONFIG/repository-policy.json" ]; then
  DELIVERY_POLICY_PRESENT=1
fi
# shellcheck source=bin/fm-config-inherit-lib.sh
. "$SCRIPT_DIR/fm-config-inherit-lib.sh"
if ! LAUNCH_ENV_ENABLED=$(fm_config_source_present "$CONFIG/launch-env-allowlist"); then
  exit 1
fi
LAUNCH_ENV_NAMES=
if [ "$LAUNCH_ENV_ENABLED" = 1 ]; then
  if [ ! -f "$CONFIG/launch-env-allowlist" ] || [ ! -r "$CONFIG/launch-env-allowlist" ]; then
    echo "error: config/launch-env-allowlist must be a readable regular file" >&2
    exit 1
  fi
  if ! LAUNCH_ENV_NAMES=$(jq -Rrs '
    split("\n") | map(select(. != "" and (startswith("#") | not))) |
    if all(.[]; test("^[A-Za-z_][A-Za-z0-9_]*$")) then .[]
    else error("expected environment names only") end
  ' "$CONFIG/launch-env-allowlist" 2>/dev/null); then
    echo "error: config/launch-env-allowlist must contain one environment name per line, blank lines, or # comments" >&2
    exit 1
  fi
fi
# config/claude-permission-mode (header above): resolved once per spawn or
# relaunch, before any mutation, so a malformed file refuses instead of
# launching a worker on a permission posture the captain did not choose.
# shellcheck source=bin/fm-launch-policy-lib.sh
. "$SCRIPT_DIR/fm-launch-policy-lib.sh"
fm_claude_permission_resolve "$CONFIG" || exit 1
SUB_HOME_MARKER=".fm-secondmate-home"
if [ -e "$STATE" ] || [ -L "$STATE" ]; then
  fm_backlog_directory_present "$STATE" "state directory" || {
    echo "error: spawn refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  }
fi
# shellcheck source=bin/fm-ff-lib.sh
. "$SCRIPT_DIR/fm-ff-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
fm_session_mutation_allowed "fm-spawn" || exit 1
fm_backlog_directory_present "$STATE" "state directory" || {
  echo "error: spawn refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
# shellcheck source=bin/fm-secondmate-nudge-lib.sh
. "$SCRIPT_DIR/fm-secondmate-nudge-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-cursor-lib.sh
. "$SCRIPT_DIR/fm-cursor-lib.sh"
# shellcheck source=bin/fm-agy-model-lib.sh
. "$SCRIPT_DIR/fm-agy-model-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-trace-context-lib.sh
. "$SCRIPT_DIR/fm-trace-context-lib.sh"
# shellcheck source=bin/fm-remote-readiness-lib.sh
. "$SCRIPT_DIR/fm-remote-readiness-lib.sh"
# Fail closed before any fleet mutation: a no-mistakes gate agent must never spawn
# a direct report (see bin/fm-gate-refuse-lib.sh).
fm_refuse_if_gate_agent
# Skip the watcher guard when re-exec'd for one pair of a batch (FM_SPAWN_NO_GUARD is
# set by the batch loop below), so the guard runs once for the batch, not once per pair.
[ -n "${FM_SPAWN_NO_GUARD:-}" ] || "$FM_ROOT/bin/fm-guard.sh" || true
KIND=ship
KIND_SET=0
HARNESS_ARG=
MODEL=
EFFORT=
BACKEND_ARG=
MODE=
YOLO=
TRACEPARENT_ARG=
HARNESS_SET=0
MODEL_SET=0
EFFORT_SET=0
BACKEND_SET=0
MODE_SET=0
YOLO_SET=0
TRACEPARENT_SET=0
PI_POSTURE=
PI_POSTURE_SET=0
PI_POSTURE_FLAGS=
RELAUNCH=0
RELAUNCH_RECREATE=0
POS=()
want_value=
for a in "$@"; do
  if [ -n "$want_value" ]; then
    case "$a" in
      --*) echo "error: --$want_value requires a value" >&2; exit 1 ;;
    esac
    case "$want_value" in
      harness) HARNESS_ARG=$a; HARNESS_SET=1 ;;
      model) MODEL=$a; MODEL_SET=1 ;;
      effort) EFFORT=$a; EFFORT_SET=1 ;;
      backend) BACKEND_ARG=$a; BACKEND_SET=1 ;;
      mode) MODE=$a; MODE_SET=1 ;;
      yolo) YOLO=$a; YOLO_SET=1 ;;
      traceparent) TRACEPARENT_ARG=$a; TRACEPARENT_SET=1 ;;
      pi-posture) PI_POSTURE=$a; PI_POSTURE_SET=1 ;;
      *) echo "error: internal parser state for --$want_value" >&2; exit 1 ;;
    esac
    want_value=
    continue
  fi
  case "$a" in
    --scout) KIND=scout; KIND_SET=1 ;;
    --secondmate) KIND=secondmate; KIND_SET=1 ;;
    --relaunch) RELAUNCH=1 ;;
    --harness) want_value=harness ;;
    --harness=*) HARNESS_ARG=${a#--harness=}; HARNESS_SET=1 ;;
    --model) want_value=model ;;
    --model=*) MODEL=${a#--model=}; MODEL_SET=1 ;;
    --effort) want_value=effort ;;
    --effort=*) EFFORT=${a#--effort=}; EFFORT_SET=1 ;;
    --backend) want_value=backend ;;
    --backend=*) BACKEND_ARG=${a#--backend=}; BACKEND_SET=1 ;;
    --mode) want_value=mode ;;
    --mode=*) MODE=${a#--mode=}; MODE_SET=1 ;;
    --yolo) want_value=yolo ;;
    --yolo=*) YOLO=${a#--yolo=}; YOLO_SET=1 ;;
    --traceparent) want_value=traceparent ;;
    --traceparent=*) TRACEPARENT_ARG=${a#--traceparent=}; TRACEPARENT_SET=1 ;;
    --pi-posture) want_value=pi-posture ;;
    --pi-posture=*) PI_POSTURE=${a#--pi-posture=}; PI_POSTURE_SET=1 ;;
    *) POS+=("$a") ;;
  esac
done
[ -z "$want_value" ] || { echo "error: --$want_value requires a value" >&2; exit 1; }
[ "$HARNESS_SET" -eq 0 ] || [ -n "$HARNESS_ARG" ] || { echo "error: --harness requires a non-empty value" >&2; exit 1; }
[ "$MODEL_SET" -eq 0 ] || [ -n "$MODEL" ] || { echo "error: --model requires a non-empty value" >&2; exit 1; }
[ "$EFFORT_SET" -eq 0 ] || [ -n "$EFFORT" ] || { echo "error: --effort requires a non-empty value" >&2; exit 1; }
[ "$BACKEND_SET" -eq 0 ] || [ -n "$BACKEND_ARG" ] || { echo "error: --backend requires a non-empty value" >&2; exit 1; }
[ "$MODE_SET" -eq 0 ] || [ -n "$MODE" ] || { echo "error: --mode requires a non-empty value" >&2; exit 1; }
[ "$YOLO_SET" -eq 0 ] || [ -n "$YOLO" ] || { echo "error: --yolo requires a non-empty value" >&2; exit 1; }
[ "$TRACEPARENT_SET" -eq 0 ] || [ -n "$TRACEPARENT_ARG" ] || { echo "error: --traceparent requires a non-empty value" >&2; exit 1; }
[ "$PI_POSTURE_SET" -eq 0 ] || [ -n "$PI_POSTURE" ] || { echo "error: --pi-posture requires a non-empty value" >&2; exit 1; }
if [ "$PI_POSTURE_SET" -eq 1 ] && [ "$PI_POSTURE" != system-vault-review ]; then
  echo "error: --pi-posture must be system-vault-review (got '$PI_POSTURE')" >&2
  exit 1
fi
# A parent-delivered carrier replaces this home's own resolution, so it is
# refused unless it is a secondmate spawn carrying a strictly valid W3C value.
# Nothing else may reach the pane's TRACEPARENT export.
if [ "$TRACEPARENT_SET" -eq 1 ]; then
  [ "$KIND" = secondmate ] || {
    echo "error: --traceparent applies only to --secondmate spawns; every other spawn resolves its own carrier from this home's frozen trace-context decision" >&2
    exit 1
  }
  fm_trace_context_valid "$TRACEPARENT_ARG" || {
    echo "error: --traceparent is not a valid W3C traceparent" >&2
    exit 1
  }
fi
case "$EFFORT" in
  ''|low|medium|high|xhigh|max|ultra) ;;
  *) echo "error: --effort must be one of low, medium, high, xhigh, max, ultra" >&2; exit 1 ;;
esac

# --relaunch reuses an existing task's endpoint, worktree, project, and kind,
# so every axis this block resolves for a fresh spawn instead comes from that
# task's own durable record below. Contradicting it on the command line is a
# refusal rather than a silently-ignored flag.
if [ "$RELAUNCH" -eq 1 ]; then
  [ "$BACKEND_SET" -eq 0 ] || { echo "error: --relaunch reuses the task's recorded backend; --backend cannot override it" >&2; exit 1; }
  [ "$KIND_SET" -eq 0 ] || { echo "error: --relaunch reuses the task's recorded kind; --scout/--secondmate cannot override it" >&2; exit 1; }
  [ "$MODE_SET" -eq 0 ] || { echo "error: --relaunch reuses the task's recorded delivery mode; --mode cannot override it" >&2; exit 1; }
  [ "$YOLO_SET" -eq 0 ] || { echo "error: --relaunch reuses the task's recorded yolo posture; --yolo cannot override it" >&2; exit 1; }
else
  # Delivery contract (AGENTS.md section 7). A ship task's mode and yolo are
  # firstmate's per-task decision, so they are required and closed-set validated
  # here rather than resolved from the project registry. Scouts deliver a report
  # and record no delivery posture; secondmate spawns hardcode theirs.
  if [ "$KIND" = ship ]; then
    [ "$MODE_SET" -eq 1 ] || {
      echo "error: ship spawns require --mode <no-mistakes|direct-PR|local-only>; resolve it at intake from the captain's instruction and the project's registered posture in data/projects.md" >&2
      exit 1
    }
    [ "$YOLO_SET" -eq 1 ] || {
      echo "error: ship spawns require --yolo <on|off>; it is this task's merge authority, not a project lookup" >&2
      exit 1
    }
    case "$MODE" in
      no-mistakes|direct-PR|local-only) ;;
      no-mistakes-prod-only)
        echo "error: no-mistakes-prod-only is a registry policy, not a task mode; classify this task's surface and resolve it to no-mistakes or direct-PR at intake" >&2
        exit 1 ;;
      *) echo "error: --mode must be one of no-mistakes, direct-PR, local-only (got '$MODE')" >&2; exit 1 ;;
    esac
    case "$YOLO" in
      on|off) ;;
      *) echo "error: --yolo must be on or off (got '$YOLO')" >&2; exit 1 ;;
    esac
  else
    [ "$MODE_SET" -eq 0 ] || {
      echo "error: --mode applies only to ship spawns; a scout delivers a report and a secondmate records its own fixed posture" >&2
      exit 1
    }
    [ "$YOLO_SET" -eq 0 ] || {
      echo "error: --yolo applies only to ship spawns; a scout delivers a report and a secondmate records its own fixed posture" >&2
      exit 1
    }
  fi
fi

spawn_remote_secondmate() {
  local id=$1 remote host root home harness positional model effort backend out rc meta tmp
  local remote_backend remote_target remote_harness remote_herdr_session registry_lock remote_lock remote_generation
  local remote_traceparent remote_recorded_traceparent sm_primary_head sync_out sync_rc
  local -a launch_args
  id=${POS[0]:-}
  fm_task_id_creation_valid "$id" || { echo "error: invalid task id" >&2; return 2; }
  mkdir -p "$STATE" || { echo "error: could not create parent state directory" >&2; return 1; }
  SPAWN_TASK_LOCK="$STATE/.spawn-$id.lock"
  if ! fm_lock_try_acquire "$SPAWN_TASK_LOCK"; then
    echo "error: another spawn is already creating task $id" >&2
    return 1
  fi
  registry_lock=$(secondmate_registry_lock_path "$STATE")
  if ! fm_lock_acquire_wait "$registry_lock"; then
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: secondmate registry could not be locked for remote spawn" >&2
    return 1
  fi
  remote=$(secondmate_registry_field "$DATA/secondmates.md" "$id" remote 2>/dev/null || true)
  if [ "$remote" != 1 ]; then
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    return 3
  fi
  host=$(secondmate_registry_field "$DATA/secondmates.md" "$id" host)
  root=$(secondmate_registry_field "$DATA/secondmates.md" "$id" root)
  home=$(secondmate_registry_field "$DATA/secondmates.md" "$id" home)
  positional=${POS[1]:-}
  if [ "${#POS[@]}" -gt 2 ]; then
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote secondmate spawn accepts no local home positional argument" >&2
    return 2
  fi
  if [ -n "$HARNESS_ARG" ]; then
    harness=$HARNESS_ARG
  elif [ -n "$positional" ]; then
    harness=$positional
  else
    harness=$("$FM_ROOT/bin/fm-harness.sh" secondmate)
  fi
  case "$harness" in
    claude|codex|opencode|pi|pi-signed|grok|kimi|cursor) ;;
    *)
      fm_lock_release "$registry_lock" || true
      fm_lock_release "$SPAWN_TASK_LOCK" || true
      echo "error: remote secondmate spawn requires a verified harness adapter, not a raw launch command: $harness" >&2
      return 1
      ;;
  esac
  model=${MODEL:--}
  effort=${EFFORT:--}
  if [ -z "$HARNESS_ARG" ] && [ -z "$positional" ]; then
    if [ "$MODEL_SET" -eq 0 ]; then
      model=$("$SCRIPT_DIR/fm-harness.sh" secondmate-model)
      [ -n "$model" ] || model=-
    fi
    if [ "$EFFORT_SET" -eq 0 ]; then
      effort=$("$SCRIPT_DIR/fm-harness.sh" secondmate-effort)
      [ -n "$effort" ] || effort=-
    fi
  fi
  # A remote second mate always runs on Herdr: its server belongs to the host's
  # own GUI login session, so the endpoint outlives every SSH connection that
  # supervises it. bin/fm-remote-doctor.sh gates that host on the same
  # requirement, and the remote home's config/backend never overrides it.
  case "${BACKEND_ARG:--}" in
    -|herdr) backend=herdr ;;
    *)
      fm_lock_release "$registry_lock" || true
      fm_lock_release "$SPAWN_TASK_LOCK" || true
      echo "error: a remote secondmate runs only on the herdr backend, not '$BACKEND_ARG'" >&2
      return 1
      ;;
  esac
  case "$effort" in
    -|low|medium|high|xhigh|max|ultra) ;;
    *)
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
      echo "error: invalid configured remote secondmate effort: $effort" >&2
      return 1
      ;;
  esac
  if [ "$effort" = ultra ] && ! "$SCRIPT_DIR/fm-harness.sh" validate-native-effort "$harness" "$model" "$effort"; then
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    return 1
  fi
  meta="$STATE/$id.meta"
  if [ -e "$meta" ] || [ -L "$meta" ]; then
    if ! fm_backlog_record_present "$meta" "task record" "$STATE" \
      || [ "$(fm_meta_get "$meta" kind)" != secondmate ] \
      || [ "$(fm_meta_get "$meta" remote_host)" != "$host" ] \
      || [ "$(fm_meta_get "$meta" remote_root)" != "$root" ] \
      || [ "$(fm_meta_get "$meta" home)" != "$home" ]; then
      fm_lock_release "$registry_lock" || true
      fm_lock_release "$SPAWN_TASK_LOCK" || true
      echo "error: existing metadata for $id does not identify this remote secondmate route" >&2
      return 1
    fi
  fi
  # Gate the host before anything is published or transferred, so a host that
  # cannot hold a durable Herdr endpoint refuses here rather than half-way
  # through a launch. This is also the readiness gate every liveness relaunch
  # passes through, because recovery respawns through this same route.
  rc=0
  fm_remote_readiness_ensure "$SCRIPT_DIR" "$id" || rc=$?
  if [ "$rc" -ne 0 ]; then
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    # Lead with the route-specific refusal, then forward the doctor's output
    # for repair details.
    if [ "$rc" -eq 255 ]; then
      echo "error: remote secondmate $id readiness could not be confirmed; preserved route $host:$home" >&2
    else
      echo "error: remote secondmate $id host $host is not ready for a remote second mate; launch refused" >&2
    fi
    [ -z "$FM_REMOTE_READINESS_OUT" ] || printf '%s\n' "$FM_REMOTE_READINESS_OUT" >&2
    [ "$rc" -ne 255 ] || return 255
    return 1
  fi
  # Pre-launch sync, the remote twin of the local-HEAD sync below: this home
  # follows THIS primary's default-branch commit, not the Firstmate copy on that
  # host, so the commit is resolved here and handed over for the host to import
  # and fast-forward to. A skipped sync warns and launches the home unchanged.
  if sm_primary_head=$(primary_head_commit "$FM_ROOT"); then
    if sync_out=$("$SCRIPT_DIR/fm-on.sh" "$id" fm-remote-secondmate-control.sh sync "$id" \
      "$sm_primary_head" < /dev/null 2>&1); then
      :
    else
      sync_rc=$?
      echo "warning: remote secondmate $id sync skipped before launch: $(remote_sync_failure_reason "$sync_rc" "$sync_out")" >&2
    fi
  else
    echo "warning: remote secondmate $id sync skipped before launch: primary default-branch commit cannot be resolved" >&2
  fi
  remote_lock=$(fm_remote_inherit_transaction_lock_path "$STATE" "$id")
  if ! fm_lock_acquire_wait "$remote_lock"; then
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote secondmate $id inheritance transaction could not be locked" >&2
    return 1
  fi
  remote_generation=$(fm_remote_inherit_generation_next "$STATE" "$id" 2>/dev/null || true)
  if [ -z "$remote_generation" ]; then
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote secondmate $id inheritance generation could not be published" >&2
    return 1
  fi
  if "$SCRIPT_DIR/fm-remote-inherit-push.sh" "$id" "$remote_generation" >/dev/null; then
    :
  else
    rc=$?
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    if [ "$rc" -eq 255 ]; then
      echo "error: remote secondmate $id inheritance completion is unknown; launch refused and route preserved for reconciliation" >&2
    else
      echo "error: remote secondmate $id inheritance failed; launch refused" >&2
    fi
    return "$rc"
  fi
  # This parent home owns the remote secondmate's task identity because it holds
  # the task metadata an observer reads, exactly as for a local spawn: the
  # carrier is resolved against THIS task's own meta (reused verbatim on
  # relaunch, freshly rooted otherwise, never adopting this process's ambient
  # TRACEPARENT) under this home's frozen decision, then handed to the remote
  # host to export into the agent's pane. Disabled resolves to empty and the
  # remote launch call stays byte-identical to the untraced one.
  remote_traceparent=
  if [ "$(fm_trace_context_session_effective "$STATE/.trace-context-effective")" = on ]; then
    remote_traceparent=$(FM_TRACE_CONTEXT=on fm_trace_context_resolve "$CONFIG" "$meta" || true)
  fi
  launch_args=("$id" "$harness" "$model" "$effort" "$backend")
  [ -z "$remote_traceparent" ] || launch_args+=("$remote_traceparent")
  if out=$("$SCRIPT_DIR/fm-on.sh" "$id" fm-remote-secondmate-control.sh launch \
    "${launch_args[@]}" < /dev/null 2>&1); then
    rc=0
  else
    rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    if [ "$rc" -eq 255 ]; then
      echo "error: remote secondmate $id is unavailable or launch completion is unknown; preserved route $host:$home" >&2
    fi
    return "$rc"
  fi
  remote_backend=$(printf '%s\n' "$out" | sed -n 's/^backend=//p' | tail -1)
  remote_target=$(printf '%s\n' "$out" | sed -n 's/^target=//p' | tail -1)
  remote_harness=$(printf '%s\n' "$out" | sed -n 's/^harness=//p' | tail -1)
  remote_herdr_session=$(printf '%s\n' "$out" | sed -n 's/^herdr_session=//p' | tail -1)
  if [ "$remote_backend" != herdr ]; then
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote launch returned backend '${remote_backend:-missing}', expected herdr; preserving the remote route for reconciliation" >&2
    return 1
  fi
  [ -n "$remote_target" ] && [ "$remote_harness" = "$harness" ] || {
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote launch returned malformed route metadata; preserving the remote route for reconciliation" >&2
    return 1
  }
  if [ "$remote_herdr_session" != fm-remote ] || [ "${remote_target%%:*}" != "$remote_herdr_session" ]; then
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote launch returned Herdr session '${remote_herdr_session:-missing}', expected 'fm-remote'; preserving the remote route for reconciliation" >&2
    return 1
  fi
  # Record what the remote endpoint ACTUALLY carries, read back from its own
  # launch, rather than what this side hoped to deliver. That keeps the #995
  # guarantee that the recorded carrier is the identity the child received even
  # when the remote host already had a live agent and reused its endpoint. An
  # off decision delivers no carrier, but an endpoint already holding one still
  # reports it here so the parent does not deny the agent's actual identity.
  remote_recorded_traceparent=$(printf '%s\n' "$out" | sed -n 's/^traceparent=//p' | tail -1)
  fm_trace_context_valid "$remote_recorded_traceparent" || remote_recorded_traceparent=
  tmp="$meta.tmp.$$"
  {
    echo "window=remote:$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$home"
    echo "project=$root"
    echo "harness=$harness"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "tasktmp="
    echo "model=${model#-}"
    echo "effort=${effort#-}"
    echo "home=$home"
    echo "projects=$(secondmate_registry_field "$DATA/secondmates.md" "$id" projects)"
    echo "remote_host=$host"
    echo "remote_root=$root"
    echo "remote_backend=$remote_backend"
    echo "remote_herdr_session=$remote_herdr_session"
    echo "remote_target=$remote_target"
    [ -z "$remote_recorded_traceparent" ] || echo "traceparent=$remote_recorded_traceparent"
  } > "$tmp"
  if ! fm_backlog_atomic_transition publish "$tmp" "$meta" "task record" "$STATE"; then
    if [ "$SPAWN_TASK_SET_LOCK_HELD" = 1 ]; then
      SPAWN_TASK_SET_LOCK_HELD=0
      fm_lock_release "$SPAWN_TASK_SET_LOCK" || true
    fi
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote secondmate $id launched, but its task record could not be published ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    return 1
  fi
  if [ "$SPAWN_TASK_SET_LOCK_HELD" = 1 ]; then
    SPAWN_TASK_SET_LOCK_HELD=0
    fm_lock_release "$SPAWN_TASK_SET_LOCK"
  fi
  fm_lock_release "$remote_lock" || true
  fm_lock_release "$registry_lock" || true
  fm_lock_release "$SPAWN_TASK_LOCK" || true
  "$SCRIPT_DIR/fm-home-summary-refresh.sh" --best-effort || true
  if ! "$SCRIPT_DIR/fm-procevent-remote-reply.sh" arm "$id" >/dev/null; then
    echo "error: remote secondmate $id launched, but its reply source could not be armed; endpoint metadata is preserved" >&2
    return 1
  fi
  echo "spawned $id harness=$harness kind=secondmate mode=secondmate yolo=off window=remote:$id worktree=$home remote=$host backend=$remote_backend"
  return 0
}

BACKEND=
SES=
ORCA_ABORT_CLEANUP=0
ORCA_WORKTREE_ID=
ORCA_TERMINAL=
HERDR_PROJECTION_ABORT_CLEANUP=0
HERDR_PROJECTION_ABORT_SESSION=
HERDR_PROJECTION_ABORT_TASK_PANE=
HERDR_PROJECTION_ABORT_SEEDED_PANE=
HERDR_PRESENTATION_ORDER_LOCK=
HERDR_PRESENTATION_ORDER_LOCK_HELD=0
SPAWN_TASK_LOCK=
SPAWN_TASK_LOCK_HELD=0
SPAWN_CONTROL_LOCK=
SPAWN_CONTROL_LOCK_HELD=0
SPAWN_CONTROL_PARENT=0
RELAUNCH_PREPARE=
RELAUNCH_WIRING_FILES=()
RELAUNCH_WIRING_TARGETS=()
KIMI_STAGE_HOME=
RELAUNCH_BUSY_STATE=
RELAUNCH_RETIRE_PATHS=
RELAUNCH_PATH_PROBE=
SPAWN_LAUNCH_PATH=$PATH
SPAWN_LAUNCH_HOME=
SPAWN_META_TMP=
SPAWN_META_LOCK=
SPAWN_META_LOCK_HELD=0
SPAWN_META_PUBLISH_STARTED=0
SPAWN_ENDPOINT_ABORT_CLEANUP=0
TASK_TMP=
TASK_TMP_RESOLUTION=
SPAWN_TASK_TMP_CREATED=0
SPAWN_TASK_TMP_HANDED_OFF=0
SPAWN_FRESH_COMMIT_PENDING=0
SPAWN_TASK_SET_LOCK=
SPAWN_TASK_SET_LOCK_HELD=0
SPAWN_TREEHOUSE_PROJECT_LOCK=
SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=0
SPAWN_SLOT_ACQUIRED=0
SPAWN_SLOT_CLAIMED=0
SPAWN_SLOT_BASE=
SPAWN_SLOT_LEASE_ID=
SPAWN_SLOT_ACQUIRE_FILE=
RELAUNCH_REPLACEMENT_PENDING=0
RELAUNCH_REPLACEMENT_BUSY_GEN=
RELAUNCH_REPLACEMENT_HARNESS=
RELAUNCH_REPLACEMENT_STATE=
RELAUNCH_REPLACEMENT_WT=
CONFIG_INHERIT_LOCK=
CONFIG_INHERIT_LOCK_HELD=0

spawn_fresh_commit_rollback() {
  if [ "$SPAWN_META_LOCK_HELD" != 1 ]; then
    echo "error: cannot roll back task $ID without its metadata lock" >&2
    return 1
  fi
  if fm_backlog_atomic_transition rollback "$STATE/$ID.meta" \
      "$FM_ROOT/bin/fm-busy-event.sh" "$STATE" "$ID" "$SPAWN_GEN" "${BUSY_GEN:-}"; then
    SPAWN_FRESH_COMMIT_PENDING=0
    return 0
  fi
  echo "error: $FM_BACKLOG_TRANSITION_ERROR" >&2
  return 1
}

parse_orca_worktree_result() {
  local raw=$1 rest
  ORCA_WORKTREE_ID=${raw%%$'\t'*}
  if [ "$raw" = "$ORCA_WORKTREE_ID" ]; then
    WT=
    ORCA_TERMINAL=
    return 1
  fi
  rest=${raw#*$'\t'}
  WT=${rest%%$'\t'*}
  if [ "$rest" != "$WT" ]; then
    ORCA_TERMINAL=${rest#*$'\t'}
  else
    ORCA_TERMINAL=
  fi
}

spawn_abort_return_untouched_slot() {
  local slot_state head status record_rc=0
  [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ] || return 1
  [ -n "$SPAWN_SLOT_BASE" ] && [ -n "$SPAWN_SLOT_LEASE_ID" ] || return 1
  [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ] || return 1
  fm_treehouse_pool_slot "$PROJ_ABS" "$WT" || return 1
  fm_treehouse_slot_owner_state "$WT" "$ID"
  case "$SPAWN_SLOT_CLAIMED:$FM_TREEHOUSE_SLOT_OWNER" in
    1:mine) [ "$FM_TREEHOUSE_SLOT_OWNER_HOME" = "$FM_HOME" ] || return 1 ;;
    0:absent) ;;
    *) return 1 ;;
  esac
  fm_treehouse_slot_foreign_records "$WT" "$STATE/$ID.meta" >/dev/null 2>&1 || record_rc=$?
  [ "$record_rc" = 1 ] || return 1
  head=$(git -C "$WT" rev-parse --verify HEAD 2>/dev/null) || return 1
  [ "$head" = "$SPAWN_SLOT_BASE" ] || return 1
  git -C "$WT" symbolic-ref -q HEAD >/dev/null 2>&1 && return 1
  status=$(git -C "$WT" status --porcelain --ignored --untracked-files=all 2>/dev/null) || return 1
  [ -z "$status" ] || return 1
  slot_state="${WT%/*/*}/treehouse-state.json"
  [ -f "$slot_state" ] && [ ! -L "$slot_state" ] || return 1
  jq -e --arg slot "$WT" --arg holder "$ID" --arg lease "$SPAWN_SLOT_LEASE_ID" '
    .worktrees | map(select(.path == $slot))
    | length == 1 and .[0].leased == true
      and .[0].lease_holder == $holder and .[0].lease_id == $lease
  ' "$slot_state" >/dev/null 2>&1 || return 1
  treehouse return --force --if-lease-id "$SPAWN_SLOT_LEASE_ID" "$WT" >&2 || return 1
  jq -e --arg slot "$WT" '
    .worktrees | map(select(.path == $slot))
    | length == 1 and .[0].leased != true
  ' "$slot_state" >/dev/null 2>&1
}

spawn_task_tmp_is_current() {
  if [ "$SPAWN_TASK_TMP_CREATED" = 1 ]; then
    return 0
  fi
  [ "$(fm_task_tmp_private_root "$TASK_TMP" "$ID")" = "$TASK_TMP_RESOLUTION" ]
}

spawn_publish_task_meta() {
  if ! spawn_task_tmp_is_current; then
    if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" = secondmate ]; then
      SPAWN_ENDPOINT_ABORT_CLEANUP=1
    fi
    FM_BACKLOG_TRANSITION_ERROR="temporary directory changed before metadata publication"
    return 1
  fi
  if [ "$RELAUNCH" -eq 1 ]; then
    SPAWN_META_PUBLISH_STARTED=1
  fi
  fm_backlog_atomic_transition publish "$SPAWN_META_TMP" "$STATE/$ID.meta" "task record" "$STATE"
}

spawn_abort_cleanup() {
  local status=$? staged_file return_cmd
  [ -z "$RELAUNCH_PATH_PROBE" ] || rm -f -- "$RELAUNCH_PATH_PROBE" || true
  for staged_file in "${RELAUNCH_WIRING_FILES[@]:-}"; do
    [ -z "$staged_file" ] || rm -f -- "$staged_file" || true
  done
  if [ "$RELAUNCH_REPLACEMENT_PENDING" = 1 ] \
     && [ "$SPAWN_META_PUBLISH_STARTED" = 1 ] \
     && [ -n "$SPAWN_META_TMP" ] \
     && [ ! -e "$SPAWN_META_TMP" ] \
     && [ ! -L "$SPAWN_META_TMP" ]; then
    RELAUNCH_REPLACEMENT_PENDING=0
  fi
  if [ "$RELAUNCH_REPLACEMENT_PENDING" = 1 ]; then
    RELAUNCH_REPLACEMENT_PENDING=0
    if ! clear_relaunch_harness_wiring \
        "$RELAUNCH_REPLACEMENT_HARNESS" \
        "$RELAUNCH_REPLACEMENT_WT" \
        "$RELAUNCH_REPLACEMENT_STATE" \
        "$ID"; then
      echo "warning: could not remove replacement wiring after aborted relaunch of $ID" >&2
    fi
    if [ -n "$RELAUNCH_REPLACEMENT_BUSY_GEN" ]; then
      if ! "$FM_ROOT/bin/fm-busy-event.sh" retire \
          "$RELAUNCH_REPLACEMENT_STATE" "$ID" \
          --gen "$RELAUNCH_REPLACEMENT_BUSY_GEN"; then
        echo "warning: could not retire replacement busy generation after aborted relaunch of $ID" >&2
      fi
    fi
  fi
  if [ "$HERDR_PROJECTION_ABORT_CLEANUP" = 1 ] \
     && [ "$HERDR_PRESENTATION_ORDER_LOCK_HELD" != 1 ]; then
    if ! spawn_herdr_presentation_order_lock_acquire "${HERDR_PROJECTION_ABORT_SESSION:-}"; then
      echo "warning: herdr presentation focus lock unavailable; retaining the projection journal and refusing concurrent abort cleanup" >&2
      HERDR_PROJECTION_ABORT_CLEANUP=0
    fi
  fi
  if [ "$HERDR_PROJECTION_ABORT_CLEANUP" = 1 ]; then
    HERDR_PROJECTION_ABORT_CLEANUP=0
    fm_backend_herdr_projection_close_bound_pane \
      "$HERDR_PROJECTION_ABORT_SESSION" "$HERDR_PROJECTION_ABORT_TASK_PANE" \
      "$FM_BACKEND_HERDR_PROJECTION_TERMINAL_ID" || true
    if [ -n "$HERDR_PROJECTION_ABORT_SEEDED_PANE" ]; then
      fm_backend_herdr_projection_close_bound_pane \
        "$HERDR_PROJECTION_ABORT_SESSION" "$HERDR_PROJECTION_ABORT_SEEDED_PANE" \
        "$FM_BACKEND_HERDR_PROJECTION_SEEDED_TERMINAL_ID" || true
    fi
  fi
  if [ "$HERDR_PRESENTATION_ORDER_LOCK_HELD" = 1 ]; then
    HERDR_PRESENTATION_ORDER_LOCK_HELD=0
    fm_lock_release "$HERDR_PRESENTATION_ORDER_LOCK" || true
  fi
  if [ "$ORCA_ABORT_CLEANUP" = 1 ]; then
    ORCA_ABORT_CLEANUP=0
    if [ -n "${ORCA_TERMINAL:-}" ]; then
      fm_backend_kill orca "$ORCA_TERMINAL" 2>/dev/null || true
    fi
    if [ -n "${ORCA_WORKTREE_ID:-}" ]; then
      if ! fm_backend_remove_worktree orca "$ORCA_WORKTREE_ID" 2>/dev/null; then
        if [ "$SPAWN_FRESH_COMMIT_PENDING" = 1 ]; then
          if ! spawn_fresh_commit_rollback; then
            status=1
          fi
          SPAWN_FRESH_COMMIT_PENDING=0
        fi
        mkdir -p "$STATE" 2>/dev/null || true
        if [ -d "$STATE" ]; then
          SPAWN_META_TMP="$STATE/.$ID.meta.orca-recovery.${BASHPID:-$$}"
          {
            echo "window=$W"
            echo "endpoint_task_id=$ID"
            echo "cleanup_recovery=orca"
            echo "worktree=${WT:-}"
            echo "project=$PROJ_ABS"
            echo "harness=$HARNESS"
            echo "kind=$KIND"
            [ -z "${MODE:-}" ] || echo "mode=$MODE"
            [ -z "${YOLO:-}" ] || echo "yolo=$YOLO"
            printf 'tasktmp=%s\n' "$TASK_TMP"
            echo "model=${MODEL:-default}"
            echo "effort=${EFFORT:-default}"
            echo "backend=orca"
            echo "orca_worktree_id=$ORCA_WORKTREE_ID"
            [ -z "${ORCA_TERMINAL:-}" ] || echo "terminal=$ORCA_TERMINAL"
          } > "$SPAWN_META_TMP" 2>/dev/null \
            && fm_backlog_atomic_transition publish "$SPAWN_META_TMP" "$STATE/$ID.meta" "task record" "$STATE" \
            || true
        fi
      fi
    fi
  fi
  if [ "$status" -ne 0 ] \
     && [ "$SPAWN_ENDPOINT_ABORT_CLEANUP" = 1 ] \
     && [ "$SPAWN_META_PUBLISH_STARTED" != 1 ]; then
    case "$BACKEND" in
      tmux)
        # The guarded close leaves the window open unless the created id still
        # names this task's exact session and window (bin/backends/tmux.sh).
        { fm_backend_source tmux && fm_backend_tmux_kill_created "$T" "${WID:-}"; } 2>/dev/null || true
        ;;
      herdr)
        if fm_backend_source herdr && fm_backend_herdr_abort_kill "$T"; then
          :
        elif [ "$?" -eq 124 ]; then
          printf 'warning: Herdr abort cleanup timed out for %s at %s.\n' "$ID" "$T" >&2
        else
          printf 'warning: Herdr abort cleanup could not confirm pane %s closed for %s. Inspect it for manual cleanup.\n' "$T" "$ID" >&2
        fi
        ;;
    esac
  fi
  if [ "$SPAWN_TASK_LOCK_HELD" = 1 ]; then
    SPAWN_TASK_LOCK_HELD=0
    fm_lock_release "$SPAWN_TASK_LOCK" || true
  fi
  if [ "$SPAWN_FRESH_COMMIT_PENDING" = 1 ]; then
    if ! spawn_fresh_commit_rollback; then
      status=1
    fi
  fi
  if [ "$SPAWN_META_LOCK_HELD" = 1 ]; then
    SPAWN_META_LOCK_HELD=0
    fm_lock_release "$SPAWN_META_LOCK" || true
  fi
  # Before removing its claim, an aborted spawn returns only the exact lease it
  # took on an untouched, unrecorded slot. Otherwise it retains the lease and
  # prints a guarded return command for inspection. Claim release is a
  # read-then-remove, so it runs only while the project lock that wrote the
  # claim is still held; a later abort leaves the claim rather than racing a
  # successor. A later spawn of this same task may reclaim it; a later
  # same-home spawn may recycle it once this task no longer records it; a spawn
  # from another home must refuse until bin/fm-teardown.sh
  # --release-orphaned-slot-claim drops the leftover. The release itself never
  # removes another task's claim.
  if [ "$SPAWN_SLOT_ACQUIRED" = 1 ] && [ -n "${WT:-}" ] \
     && [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ]; then
    if ! spawn_abort_return_untouched_slot; then
      if [ -n "$SPAWN_SLOT_LEASE_ID" ]; then
        printf -v return_cmd 'treehouse return --force --if-lease-id %q %q' "$SPAWN_SLOT_LEASE_ID" "$WT"
      else
        printf -v return_cmd 'treehouse return --force --if-lease-holder %q %q' "$ID" "$WT"
      fi
      printf 'warning: keeping Treehouse lease for aborted task %s at %s; inspect the slot before running: %s\n' "$ID" "$WT" "$return_cmd" >&2
    fi
    if [ "$SPAWN_SLOT_CLAIMED" = 1 ]; then
      SPAWN_SLOT_CLAIMED=0
      if [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
        fm_treehouse_slot_owner_release "$WT" "$ID" || true
      else
        echo "warning: leaving task $ID's slot claim on $WT in place; the Treehouse project lock is no longer held, so a later spawn of $ID may reclaim it, a later same-home spawn may recycle it once $ID no longer records it, and a spawn from another home must refuse until $FM_ROOT/bin/fm-teardown.sh --release-orphaned-slot-claim $WT drops the leftover claim" >&2
      fi
    fi
  fi
  if [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
    SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=0
    fm_lock_release "$SPAWN_TREEHOUSE_PROJECT_LOCK" || true
  fi
  if [ "$SPAWN_TASK_SET_LOCK_HELD" = 1 ]; then
    SPAWN_TASK_SET_LOCK_HELD=0
    fm_lock_release "$SPAWN_TASK_SET_LOCK" || true
  fi
  if [ "$SPAWN_CONTROL_LOCK_HELD" = 1 ]; then
    SPAWN_CONTROL_LOCK_HELD=0
    fm_lock_release "$SPAWN_CONTROL_LOCK" || true
  fi
  [ -z "$SPAWN_META_TMP" ] || rm -f "$SPAWN_META_TMP" 2>/dev/null || true
  if [ "$CONFIG_INHERIT_LOCK_HELD" = 1 ]; then
    CONFIG_INHERIT_LOCK_HELD=0
    fm_lock_release "$CONFIG_INHERIT_LOCK" || true
  fi
  [ -z "$SPAWN_SLOT_ACQUIRE_FILE" ] || rm -f -- "$SPAWN_SLOT_ACQUIRE_FILE" 2>/dev/null || true
  if [ "$status" -ne 0 ] && [ -n "$TASK_TMP" ] \
     && [ "$(fm_meta_get "$STATE/$ID.meta" tasktmp 2>/dev/null)" != "$TASK_TMP" ]; then
    if [ "$SPAWN_TASK_TMP_CREATED" = 1 ] && [ "$SPAWN_TASK_TMP_HANDED_OFF" = 0 ]; then
      rmdir -- "$TASK_TMP/gotmp" "$TASK_TMP" 2>/dev/null || true
    fi
    if [ -d "$TASK_TMP" ]; then
      echo "warning: task $ID's temporary directory remains at $TASK_TMP; inspect it after closing endpoint $T" >&2
    fi
  fi
  return "$status"
}
trap spawn_abort_cleanup EXIT

# One bounded lock per live Herdr session/socket, shared across all homes.
# <session> is required so secondmate and primary spawns serialize against the
# same session without writing any other home's state directory.
spawn_herdr_presentation_order_lock_acquire() {
  local session=${1:-} attempt lock_path
  [ -n "$session" ] || session=$(fm_backend_herdr_session) || return 1
  lock_path=$(fm_backend_herdr_presentation_session_lock_path "$session") || return 1
  HERDR_PRESENTATION_ORDER_LOCK="$lock_path"
  attempt=0
  while [ "$attempt" -lt 50 ]; do
    if fm_lock_try_acquire "$HERDR_PRESENTATION_ORDER_LOCK"; then
      HERDR_PRESENTATION_ORDER_LOCK_HELD=1
      return 0
    fi
    sleep 0.1
    attempt=$((attempt + 1))
  done
  return 1
}

clear_relaunch_harness_wiring() {
  local harness=$1 wt=$2 state=$3 id=$4 paths path
  paths=${5-}
  if [ "$#" -lt 5 ]; then
    paths=$(fm_control_harness_retirement_paths "$harness" "$wt" "$state" "$id") || return 1
  fi
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    rm -f -- "$path" || return 1
  done <<< "$paths"
}

spawn_herdr_presentation_order_lock_release() {
  [ "$HERDR_PRESENTATION_ORDER_LOCK_HELD" = 1 ] || return 0
  HERDR_PRESENTATION_ORDER_LOCK_HELD=0
  fm_lock_release "$HERDR_PRESENTATION_ORDER_LOCK" || true
}

# Batch dispatch (see header): when the first positional is an `id=repo` pair, treat every
# positional as one and spawn each by re-execing this script in single-task mode. We use
# the FM_ROOT path (not $0) so it works whatever cwd or relative path invoked us, and reuse
# the single path verbatim. A failed pair is reported and skipped; the rest still launch;
# exit is non-zero if any pair failed. Single-task invocations never carry an '=' in arg
# one (task ids are bare slugs), so they fall straight through to the logic below.
idpart=${POS[0]:-}
idpart=${idpart%%=*}
if [ "$RELAUNCH" -eq 1 ] && [ "${#POS[@]}" -gt 0 ] && [ "${POS[0]}" != "$idpart" ]; then
  echo "error: --relaunch is single-task only; relaunch each task explicitly" >&2
  exit 1
fi
if [ "${#POS[@]}" -gt 0 ] && [ "${POS[0]}" != "$idpart" ] && case "$idpart" in */*) false ;; *) true ;; esac; then
  if [ "$KIND" != secondmate ] && [ -z "$HARNESS_ARG" ] && [ -f "$CONFIG/crew-dispatch.json" ]; then
    echo "error: config/crew-dispatch.json is active - pass an explicit harness resolved from the dispatch rules (the consultation backstop, so the rules are never silently skipped)." >&2
    exit 1
  fi
  rc=0
  shared_args=()
  [ -z "$HARNESS_ARG" ] || shared_args+=(--harness "$HARNESS_ARG")
  [ -z "$MODEL" ] || shared_args+=(--model "$MODEL")
  [ -z "$EFFORT" ] || shared_args+=(--effort "$EFFORT")
  [ -z "$BACKEND_ARG" ] || shared_args+=(--backend "$BACKEND_ARG")
  # One delivery contract applies to every pair in a batch, exactly like the shared
  # harness. Each pair still re-validates it against its own brief, so a batch
  # spanning several modes is two invocations rather than a silent mixed dispatch.
  [ "$MODE_SET" -eq 0 ] || shared_args+=(--mode "$MODE")
  [ "$YOLO_SET" -eq 0 ] || shared_args+=(--yolo "$YOLO")
  [ "$PI_POSTURE_SET" -eq 0 ] || shared_args+=(--pi-posture "$PI_POSTURE")
  for pair in "${POS[@]}"; do
    case "$pair" in
      *=*) : ;;
      *) echo "error: batch dispatch expects every argument as id=repo; got '$pair'" >&2; rc=2; continue ;;
    esac
    if [ "$KIND" = secondmate ]; then
      echo "error: batch dispatch does not support --secondmate; spawn each secondmate explicitly" >&2
      rc=2
      continue
    elif [ "$KIND" = scout ]; then
      if FM_SPAWN_NO_GUARD=1 "$FM_ROOT/bin/fm-spawn.sh" "${pair%%=*}" "${pair#*=}" "${shared_args[@]+"${shared_args[@]}"}" --scout; then :; else echo "batch: FAILED to spawn ${pair%%=*} (${pair#*=})" >&2; rc=1; fi
    else
      if FM_SPAWN_NO_GUARD=1 "$FM_ROOT/bin/fm-spawn.sh" "${pair%%=*}" "${pair#*=}" "${shared_args[@]+"${shared_args[@]}"}"; then :; else echo "batch: FAILED to spawn ${pair%%=*} (${pair#*=})" >&2; rc=1; fi
    fi
  done
  exit "$rc"
fi
ID=${POS[0]}
fm_task_id_creation_valid "$ID" || { echo "error: invalid task id" >&2; exit 2; }
if [ -e "$STATE" ] || [ -L "$STATE" ]; then
  fm_backlog_directory_present "$STATE" "state directory" || {
    echo "error: spawn refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  }
elif [ "$RELAUNCH" -eq 1 ]; then
  echo "error: spawn refused: state directory does not exist at $STATE" >&2
  exit 1
fi
# Role partition: spawning NEW work is MAIN-owned. A relaunch of an existing
# task is legitimate branch recovery (fm-control drives it through this same
# entrypoint), so only a fresh spawn refuses the branch actor (contract:
# bin/fm-lease-lib.sh; no-op in homes without a branch actor).
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
if [ "$RELAUNCH" -ne 1 ]; then
  fm_lease_forbid_branch "new-task spawn (fm-spawn)"
fi
if [ "$RELAUNCH" -eq 1 ]; then
  SPAWN_CONTROL_LOCK="$STATE/.control-$ID.lock"
  control_owner=$(cat "$SPAWN_CONTROL_LOCK/pid" 2>/dev/null || true)
  if [ "$control_owner" = "$PPID" ] && fm_pid_alive "$control_owner"; then
    SPAWN_CONTROL_PARENT=1
    RELAUNCH_PREPARE=${FM_CONTROL_RELAUNCH_PREPARE:-}
    if [ -n "$RELAUNCH_PREPARE" ]; then
      case "$RELAUNCH_PREPARE" in
        "$STATE/.$ID.relaunch-prepare."*) ;;
        *) echo "error: invalid relaunch preparation directory" >&2; exit 1 ;;
      esac
      [ -d "$RELAUNCH_PREPARE" ] && [ ! -L "$RELAUNCH_PREPARE" ] || {
        echo "error: relaunch preparation directory is missing or unsafe" >&2
        exit 1
      }
    fi
  elif [ "$(fm_lease_actor)" = branch ]; then
    # Role partition refinement: branch recovery relaunches only through the
    # fm-control transaction that owns the control lock, never by invoking
    # this entrypoint directly (contract: bin/fm-lease-lib.sh).
    echo "error: relaunch (fm-spawn) refused - the supervision branch must relaunch through fm-control" >&2
    exit "$FM_LEASE_REFUSE_EXIT"
  elif fm_lock_try_acquire "$SPAWN_CONTROL_LOCK"; then
    SPAWN_CONTROL_LOCK_HELD=1
  else
    echo "error: another lifecycle action is already running for task $ID" >&2
    exit 1
  fi
fi
if [ "$RELAUNCH" -eq 0 ]; then
  mkdir -p "$STATE" || {
    echo "error: could not create parent state directory" >&2
    exit 1
  }
  fm_backlog_directory_present "$STATE" "state directory" || {
    echo "error: spawn refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  }
  # A FRESH spawn changes which tasks this home has, so it must not interleave
  # with a forced teardown that has already enumerated that set: a record
  # published inside the enumerate-then-remove window is invisible to the
  # teardown's per-task preflight but visible to its cleanup, and gets mutated
  # while never lifecycle-locked (bin/fm-wake-lib.sh's fm_task_set_lock_path
  # owns the evidence; bin/fm-teardown.sh holds the same lock from enumeration
  # through cleanup). Taken before this task's own locks, matching the
  # acquisition order documented there, and held through publication.
  #
  # A relaunch is exempt: it republishes a task that already exists, so it is
  # already covered by that task's control lock, which the teardown preflight
  # tests.
  #
  # Refusing rather than waiting is the fail-closed direction: the home may be
  # moments from removal, so there is nothing worth waiting for.
  SPAWN_TASK_SET_LOCK=$(fm_task_set_lock_path "$STATE") || {
    echo "error: could not resolve the task-set lock for $STATE" >&2
    exit 1
  }
  if ! fm_lock_try_acquire "$SPAWN_TASK_SET_LOCK"; then
    echo "error: this home's task set is locked by another operation (a forced teardown is enumerating or removing its tasks); refusing to create task $ID rather than racing it" >&2
    exit 1
  fi
  SPAWN_TASK_SET_LOCK_HELD=1
fi
if [ "$KIND" = secondmate ]; then
  if spawn_remote_secondmate "$ID"; then
    exit 0
  else
    remote_spawn_rc=$?
  fi
  [ "$remote_spawn_rc" -eq 3 ] || exit "$remote_spawn_rc"
fi
# Backend selection (data/fm-backend-design-d7): explicit --backend, else
# FM_BACKEND env, else config/backend, else runtime auto-detection, else
# default tmux (fm_backend_name). fm_backend_validate_spawn refuses unknown or
# non-spawn-capable backends. The resolved value is
# recorded in meta only when it is NOT tmux (fm-teardown.sh and fm-watch.sh's
# window_backend/fm_backend_of_meta already treat an absent backend= as tmux),
# so the default path's meta stays byte-identical.
if [ "$RELAUNCH" -eq 0 ]; then
  if [ "$BACKEND_SET" -eq 1 ]; then
    BACKEND=$BACKEND_ARG
  else
    BACKEND=$(fm_backend_name)
  fi
  fm_backend_validate_spawn "$BACKEND" || exit 1
  fm_backend_source "$BACKEND" || exit 1
  if [ "$BACKEND" = orca ] && [ "$KIND" = secondmate ]; then
    echo "error: backend=orca does not support --secondmate spawns yet" >&2
    exit 1
  fi
  if [ "$BACKEND" = cmux ] && [ "$KIND" = secondmate ]; then
    echo "error: backend=cmux does not support --secondmate spawns yet" >&2
    exit 1
  fi
  if [ "$BACKEND" = orca ]; then
    fm_backend_orca_runtime_check || exit 1
  fi
fi
SPAWN_TASK_LOCK="$STATE/.spawn-$ID.lock"
if ! fm_lock_try_acquire "$SPAWN_TASK_LOCK"; then
  echo "error: another spawn is already creating task $ID" >&2
  exit 1
fi
SPAWN_TASK_LOCK_HELD=1
PROJ=
ARG3=
FIRSTMATE_HOME=
RAW_LAUNCH=0

# --relaunch adoption: every identity axis comes from the task's own validated
# durable record, never from the command line, so a relaunch can only ever
# re-launch the task it names. The endpoint identity check is the same shared
# validation teardown uses, so a malformed, ambiguous, or foreign record
# refuses here exactly as it refuses there.
RELAUNCH_PRIOR_HARNESS=
if [ "$RELAUNCH" -eq 1 ]; then
  [ "${#POS[@]}" -eq 1 ] || {
    echo "error: --relaunch takes the task id only; its project or home comes from the task's own record" >&2
    exit 1
  }
  RELAUNCH_META="$STATE/$ID.meta"
  if [ ! -e "$RELAUNCH_META" ] && [ ! -L "$RELAUNCH_META" ]; then
    echo "error: --relaunch needs an existing task record; no $RELAUNCH_META" >&2
    exit 1
  fi
  fm_backlog_record_present "$RELAUNCH_META" "task record" "$STATE" || {
    echo "error: --relaunch refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  }
  SPAWN_META_LOCK=$(fm_meta_lock_path "$RELAUNCH_META") || exit 1
  fm_lock_acquire_wait "$SPAWN_META_LOCK"
  SPAWN_META_LOCK_HELD=1
  fm_backlog_record_present "$RELAUNCH_META" "task record" "$STATE" || {
    echo "error: --relaunch refused after locking: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  }
  fm_backend_validate_task_endpoint "$RELAUNCH_META" "$ID" || exit 1
  BACKEND=$FM_BACKEND_VALIDATED_BACKEND
  RELAUNCH_TARGET=$FM_BACKEND_VALIDATED_TARGET
  fm_backend_validate_spawn "$BACKEND" || exit 1
  fm_backend_source "$BACKEND" || exit 1
  # A relaunch must PROVE the previous agent is gone before it launches another
  # one into the same endpoint, and only tmux and herdr have a recovery-grade
  # classifier that can (bin/fm-control-lib.sh owns that capability table).
  fm_control_backend_state_verified "$BACKEND" || {
    echo "error: backend '$BACKEND' has no recovery-grade agent-state classifier, so a relaunch cannot prove the previous agent exited; refusing rather than risking two agents in one endpoint" >&2
    exit 1
  }
  RELAUNCH_STATE=$(FM_BACKEND_HERDR_ENDPOINT_META="$RELAUNCH_META" fm_backend_agent_state "$BACKEND" "$RELAUNCH_TARGET")
  RELAUNCH_RECREATE=0
  if [ "$RELAUNCH_STATE" = missing ]; then
    RELAUNCH_RECREATE=1
  elif [ "$RELAUNCH_STATE" = dead ] || { [ -n "$RELAUNCH_PREPARE" ] && [ "$RELAUNCH_STATE" = alive ]; }; then
    :
  else
    echo "error: task $ID's endpoint reads '$RELAUNCH_STATE'; a relaunch requires a positively agent-free endpoint (stop the agent first with bin/fm-control.sh $ID exit)" >&2
    exit 1
  fi
  RELAUNCH_PRIOR_HARNESS=$(fm_meta_get "$RELAUNCH_META" harness)
  KIND=$(fm_meta_get "$RELAUNCH_META" kind)
  [ -n "$KIND" ] || KIND=ship
  MODE=$(fm_meta_get "$RELAUNCH_META" mode)
  YOLO=$(fm_meta_get "$RELAUNCH_META" yolo)
  if [ "$PI_POSTURE_SET" -eq 0 ]; then
    PI_POSTURE=$(fm_meta_get "$RELAUNCH_META" pi_posture)
    [ -z "$PI_POSTURE" ] || PI_POSTURE_SET=1
  fi
  RELAUNCH_WT=$(fm_meta_get "$RELAUNCH_META" worktree)
  [ -n "$RELAUNCH_WT" ] && [ -d "$RELAUNCH_WT" ] || {
    echo "error: task $ID's recorded worktree '${RELAUNCH_WT:-none}' is missing; refusing to relaunch without the local copy its work lives in" >&2
    exit 1
  }
  if [ "$KIND" = secondmate ]; then
    FIRSTMATE_HOME=$(fm_meta_get "$RELAUNCH_META" home)
    [ -n "$FIRSTMATE_HOME" ] || FIRSTMATE_HOME=$RELAUNCH_WT
  else
    PROJ=$(fm_meta_get "$RELAUNCH_META" project)
    [ -n "$PROJ" ] || {
      echo "error: task $ID has no recorded project; refusing to relaunch" >&2
      exit 1
    }
  fi
  if [ "$BACKEND" = herdr ]; then
    HERDR_SES=$(fm_meta_get "$RELAUNCH_META" herdr_session)
    # The recorded ids name the task's OWN endpoint, under the very names Herdr
    # injects into this launching process as ITS identity
    # (fm_backend_herdr_launcher_identity). An adopted endpoint needs them; a
    # missing one is recreated under the launcher's live workspace, so they
    # must not overwrite that identity with the vanished pane's.
    if [ "$RELAUNCH_RECREATE" -eq 0 ]; then
      FM_BACKEND_HERDR_ENDPOINT_META=$RELAUNCH_META
      HERDR_WORKSPACE_ID=$(fm_meta_get "$RELAUNCH_META" herdr_workspace_id)
      HERDR_TAB_ID=$(fm_meta_get "$RELAUNCH_META" herdr_tab_id)
      HERDR_PANE_ID=$(fm_meta_get "$RELAUNCH_META" herdr_pane_id)
      HERDR_TERMINAL_ID=$(fm_meta_get "$RELAUNCH_META" herdr_terminal_id)
    fi
  fi
  # With no explicit harness, a relaunch reuses the harness already recorded
  # for this task. It must NOT fall through to the fresh-spawn config
  # resolution, which would silently move an existing task onto whatever the
  # crew or secondmate default currently says. Choosing a different harness is
  # the caller's explicit decision, made with --harness (bin/fm-control.sh
  # resolves that decision, including a secondmate's durable pin).
  ARG3=${HARNESS_ARG:-$RELAUNCH_PRIOR_HARNESS}
  [ -n "$ARG3" ] || {
    echo "error: task $ID has no recorded harness; pass --harness to relaunch it" >&2
    exit 1
  }
elif [ "$KIND" = secondmate ]; then
  case "${POS[1]:-}" in
    ''|claude|codex|opencode|pi|pi-signed|grok|kimi|cursor|gemini|muse|rovo|omp|agy)
      ARG3=${POS[1]:-}
      ;;
    *' '*)
      if [ "${#POS[@]}" -gt 2 ] || [ -d "${POS[1]}" ]; then
        FIRSTMATE_HOME=${POS[1]}
        ARG3=${POS[2]:-}
      else
        ARG3=${POS[1]}
      fi
      ;;
    *)
      FIRSTMATE_HOME=${POS[1]}
      ARG3=${POS[2]:-}
      ;;
  esac
else
  PROJ=${POS[1]}
  ARG3=${POS[2]:-}
fi
[ -z "$HARNESS_ARG" ] || ARG3=$HARNESS_ARG

SECONDMATE_OWNER_WRAPPER=0
if [ "$KIND" = secondmate ]; then
  if [ -z "$FIRSTMATE_HOME" ] && { [ -e "$STATE/$ID.meta" ] || [ -L "$STATE/$ID.meta" ]; }; then
    fm_backlog_record_present "$STATE/$ID.meta" "task record" "$STATE" || {
      echo "error: secondmate task record is unsafe: $FM_BACKLOG_TRANSITION_ERROR" >&2
      exit 1
    }
    FIRSTMATE_HOME=$(grep '^home=' "$STATE/$ID.meta" | cut -d= -f2- || true)
  fi
  if [ -z "$FIRSTMATE_HOME" ]; then
    FIRSTMATE_HOME=$(secondmate_registry_field "$DATA/secondmates.md" "$ID" home || true)
  fi
  if [ -n "$FIRSTMATE_HOME" ] && FM_HOME="$FIRSTMATE_HOME" fm_session_owner_enabled; then
    SECONDMATE_OWNER_WRAPPER=1
  fi
fi

shell_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

resolve_spawn_executable() {
  local candidate dir
  candidate=$(type -P -- "$1" 2>/dev/null) || return 1
  [ -f "$candidate" ] && [ -x "$candidate" ] || return 1
  case "$candidate" in
    /*) printf '%s\n' "$candidate" ;;
    *)
      dir=$(cd "$(dirname "$candidate")" 2>/dev/null && pwd -P) || return 1
      printf '%s/%s\n' "$dir" "$(basename "$candidate")"
      ;;
  esac
}

# Resolve one relaunch executable token against the pane HOME, PATH, and
# recorded worktree. Never eval or execute the token. Returns an absolute
# existing executable path, or refuses.
resolve_relaunch_executable_token() {
  local token=$1 home=$SPAWN_LAUNCH_HOME path=$SPAWN_LAUNCH_PATH worktree=$RELAUNCH_WT
  local expanded candidate dir parent
  case "$token" in
    '') return 1 ;;
    \~|\~/*)
      [ -n "$home" ] || return 1
      expanded=$home${token#\~}
      ;;
    /*)
      expanded=$token
      ;;
    */*)
      [ -n "$worktree" ] || return 1
      expanded=$worktree/$token
      ;;
    *)
      IFS=:
      for dir in $path; do
        unset IFS
        case "$dir" in
          ''|.)
            [ -n "$worktree" ] || continue
            candidate=$worktree/$token
            ;;
          /*) candidate=$dir/$token ;;
          *)
            [ -n "$worktree" ] || continue
            candidate=$worktree/$dir/$token
            ;;
        esac
        [ -f "$candidate" ] && [ -x "$candidate" ] || continue
        parent=${candidate%/*}
        dir=$(cd "${parent:-/}" 2>/dev/null && pwd -P) || continue
        printf '%s/%s\n' "$dir" "${candidate##*/}"
        return 0
      done
      unset IFS
      return 1
      ;;
  esac
  [ -f "$expanded" ] && [ -x "$expanded" ] || return 1
  parent=${expanded%/*}
  dir=$(cd "${parent:-/}" 2>/dev/null && pwd -P) || return 1
  printf '%s/%s\n' "$dir" "${expanded##*/}"
}

spawn_pane_leader_pid() {
  local pids pid pgid info
  case "$BACKEND" in
    tmux)
      fm_backend_tmux_foreground_leader_pid "$RELAUNCH_TARGET"
      return
      ;;
    herdr)
      info=$(fm_backend_herdr_cli "$HERDR_SES" pane process-info --pane "$HERDR_PANE_ID") || return 1
      pids=$(printf '%s' "$info" | jq -er --arg pane "$HERDR_PANE_ID" '
        .result.process_info | select(.pane_id == $pane) | .foreground_processes[].pid
        | select(type == "number" and . > 1) | floor') || return 1
      ;;
    *) return 1 ;;
  esac
  [ -n "$pids" ] || return 1
  while IFS= read -r pid; do
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    pgid=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d '[:space:]')
    [ "$pgid" = "$pid" ] || continue
    printf '%s\n' "$pid"
    return 0
  done <<< "$pids"
  return 1
}

spawn_pane_launch_path() {
  local pid attempt probe_command probe_target
  if [ "$RELAUNCH_STATE" = dead ] || [ "$RELAUNCH_RECREATE" -eq 1 ]; then
    RELAUNCH_PATH_PROBE=$(mktemp "$STATE/.$ID.relaunch-path.XXXXXXXX") || return 1
    rm -f -- "$RELAUNCH_PATH_PROBE"
    probe_command="printf '%s\\n%s\\n' \"\$PATH\" \"\$HOME\" > $(shell_quote "$RELAUNCH_PATH_PROBE")"
    # A missing endpoint was just recreated into $T; a dead pane still lives at
    # the recorded target. Both are agent-free shells that can print PATH.
    probe_target=$T
    [ "$RELAUNCH_RECREATE" -eq 1 ] || probe_target=$RELAUNCH_TARGET
    "fm_backend_${BACKEND}_send_text_line" "$probe_target" "$probe_command" || return 1
    for ((attempt = 0; attempt < 50; attempt++)); do
      if [ -f "$RELAUNCH_PATH_PROBE" ] \
        && { IFS= read -r SPAWN_LAUNCH_PATH && IFS= read -r SPAWN_LAUNCH_HOME; } < "$RELAUNCH_PATH_PROBE"; then
        rm -f -- "$RELAUNCH_PATH_PROBE"
        RELAUNCH_PATH_PROBE=
        [ -n "$SPAWN_LAUNCH_PATH" ] || return 1
        return 0
      fi
      sleep 0.1
    done
    return 1
  fi
  pid=$(spawn_pane_leader_pid) || return 1
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  SPAWN_LAUNCH_PATH=$(python3 "$SCRIPT_DIR/fm-process-path.py" "$pid") || return 1
  [ -n "$SPAWN_LAUNCH_PATH" ] || return 1
  SPAWN_LAUNCH_HOME=$(python3 "$SCRIPT_DIR/fm-process-path.py" "$pid" HOME) || return 1
  [ -n "$SPAWN_LAUNCH_HOME" ] || return 1
}

spawn_resolve_launch_binary() (
  local candidate
  if [ "$RELAUNCH" -eq 1 ]; then
    if [ "$RAW_LAUNCH" -eq 1 ] && [ -n "${RAW_BIN:-}" ]; then
      printf '%s\n' "$RAW_BIN"
      exit 0
    fi
    cd -- "$RELAUNCH_WT" || exit 1
    export PATH="$SPAWN_LAUNCH_PATH"
  fi
  candidate=$("$@") || exit 1
  case "$candidate" in
    /*) printf '%s\n' "$candidate" ;;
    *) resolve_spawn_executable "$candidate" ;;
  esac
)

# Pi's CLI surface is version-dependent, so probe the resolved executable's help
# before composing the optional regular-TUI flag. An absent or inconclusive probe
# omits the flag so older Pi versions can still spawn.
pi_supports_tui_mode() {
  local executable=$1 help
  help=$("$executable" --help 2>&1) || return 1
  printf '%s\n' "$help" | grep -Eq -- '(^|[[:space:]])--tui-mode([[:space:]=]|$)'
}

# omp pre-launch model validation. `omp models --json` (omp 18.1.11) prints
# {"models":[{"provider","id","selector":"<provider>/<id>",...}]} for built-in and
# auto-discovered providers only; it never lists a provider an extension
# registers at runtime (claude-bridge is the verified example), so the check is
# scoped exactly to what the listing can prove: a <provider>/<id> whose provider
# IS listed must be listed too, a provider the listing does not know passes
# through with a notice, a bare fuzzy pattern is omp's own matcher's job, and an
# unreadable listing establishes nothing (harness-adapters model-and-effort.md).
omp_model_validate() {  # <omp-bin> <model>
  local bin=$1 model=$2 provider listing providers
  [ -n "$model" ] && [ "$model" != default ] || return 0
  case "$model" in */*) ;; *) return 0 ;; esac
  command -v jq >/dev/null 2>&1 || return 0
  listing=$(OMP_SKIP_SETUP=1 "$bin" models --json 2>/dev/null) || return 0
  providers=$(printf '%s' "$listing" | jq -r '.models[]?.provider // empty' 2>/dev/null | sort -u) || return 0
  [ -n "$providers" ] || return 0
  provider=${model%%/*}
  if ! printf '%s\n' "$providers" | grep -qxF -- "$provider"; then
    echo "notice: omp provider '$provider' is not in 'omp models --json' (extension-registered providers are never listed); launching '$model' unvalidated" >&2
    return 0
  fi
  if printf '%s' "$listing" | jq -e --arg m "$model" '.models[]? | select(.selector == $m)' >/dev/null 2>&1; then
    return 0
  fi
  echo "error: omp model '$model' is not listed by 'omp models --json' although provider '$provider' is; choose a listed <provider>/<id> or omit --model" >&2
  return 1
}

# agy (Antigravity CLI) installs as a single native binary. PATH is the primary
# source, with the published installer's default location as the fallback, the
# same two-step shape kimi and rovo use. A missing binary refuses the spawn
# rather than leaving a pane that dies with a command-not-found the supervisor
# would read as a wedged worker.
resolve_agy_binary() {
  local candidate dir fallback
  candidate=$(command -v agy 2>/dev/null || true)
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    case "$candidate" in
      /*) printf '%s\n' "$candidate"; return 0 ;;
      *)
        dir=$(cd "$(dirname "$candidate")" 2>/dev/null && pwd -P) || dir=
        if [ -n "$dir" ]; then
          printf '%s/%s\n' "$dir" "$(basename "$candidate")"
          return 0
        fi
        ;;
    esac
  fi
  fallback="${HOME:-}/.local/bin/agy"
  if [ -n "${HOME:-}" ] && [ -x "$fallback" ]; then
    printf '%s\n' "$fallback"
    return 0
  fi
  echo "error: agy executable not found; searched PATH for 'agy' and fallback '$fallback'" >&2
  return 1
}

# agy pre-launch model validation. `agy models` (agy 1.1.27) prints one
# "<id>\t<label>" row per model available to the authenticated account, and an
# unlisted --model is a HARD launch failure: `agy --model not-a-real-model -p hi`
# printed "model not-a-real-model is not recognized as a known model or custom
# model in settings" and ran nothing. Catching that here keeps a bad profile a
# loud spawn refusal instead of a pane that dies before reading its brief.
# An unreachable or empty listing establishes nothing and is not a verdict
# (harness-adapters references/common/model-and-effort.md), so it passes
# through unvalidated.
agy_model_validate() {  # <agy-bin> <model>
  local bin=$1 model=$2 listing
  [ -n "$model" ] && [ "$model" != default ] || return 0
  listing=$("$bin" models 2>/dev/null) || return 0
  [ -n "$listing" ] || return 0
  if printf '%s\n' "$listing" | cut -f1 | grep -qxF -- "$model"; then
    return 0
  fi
  echo "error: agy model '$model' is not listed by 'agy models' for this account; choose a listed gemini-* id" >&2
  return 1
}

# The verified launch command per adapter. The knowledge half of each adapter
# (busy-state source, exit command, dialogs, quirks) lives in the harness-adapters skill.
launch_template() {
  local harness=$1 kind=${2:-ship}
  # shellcheck disable=SC2016  # single quotes are deliberate: $(cat ...) expands in the crewmate pane, not here
  case "$harness" in
    # CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false disables claude's interactive
    # predicted-next-prompt ghost text, which renders as dim/faint text inside an
    # otherwise-empty composer and would otherwise read like real typed input when
    # firstmate captures the pane (see the harness-adapters skill). It is a per-launch env
    # prefix scoped to this firstmate-launched agent; it never touches the captain's
    # global config. The CLI's --prompt-suggestions flag is print/SDK-mode only and
    # does NOT suppress the interactive ghost text (verified empirically), so the env
    # var is the correct control. The dim-aware composer reader in fm-tmux-lib.sh is
    # the defense-in-depth backstop for any pane this flag cannot reach.
    # Two independent controls disable claude's `/bug`/`/feedback` model-drafted
    # feedback flow (the SendFeedback tool), deliberately layered so a fleet-launched
    # agent never queues or submits a bug-report draft on the captain's behalf even
    # under a managed Claude settings policy: CLAUDE_CODE_SEND_FEEDBACK=0 is read
    # directly and is not subject to managed-settings precedence, while --settings
    # '{"feedbackDrafts":"off"}' sets the documented settings key (Claude Code
    # changelog 2.1.247) that a managed policy CAN override back on. Either control
    # alone disables the feature; keep both so a managed override of one still
    # leaves the other in force. Both are per-launch, scoped to this invocation only,
    # and never touch the captain's global ~/.claude/settings.json.
    # The same inline --settings JSON also carries the attribution policy
    # ("attribution": {"commit": "", "pr": "", "sessionUrl": false}), which
    # suppresses Claude Code's Co-Authored-By trailer, Claude-Session link, and
    # generated-with line in commits and PR bodies. The captain sets that
    # policy in the `user` settings scope, but a launched worker's settings
    # sources are not guaranteed to load that scope, so a worker would
    # otherwise run with attribution back on; carrying it per launch keeps the
    # policy in force regardless of which settings scopes end up loaded.
    # __CLAUDEPERMFLAG__ is the permission flag config/claude-permission-mode
    # selects (header above): --dangerously-skip-permissions by default, or
    # --permission-mode auto for a captain who refuses bypass mode.
    claude) printf '%s' 'CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false CLAUDE_CODE_SEND_FEEDBACK=0 __HARNESSBIN__ __CLAUDEPERMFLAG__ --settings '\''{"feedbackDrafts":"off","attribution":{"commit":"","pr":"","sessionUrl":false}}'\'' __MODELFLAG____EFFORTFLAG__"$(__OPINPUT__ encode launch-brief < __BRIEF__)"' ;;
    codex)
      if [ "$kind" = secondmate ]; then
        printf '%s' '__CODEXCOMMAND__ __CODEXTIERFLAGS____MODELFLAG____EFFORTFLAG__--dangerously-bypass-approvals-and-sandbox "$(__OPINPUT__ encode launch-brief < __BRIEF__)"'
      else
        printf '%s' '__CODEXCOMMAND__ __CODEXTIERFLAGS____MODELFLAG____EFFORTFLAG__--dangerously-bypass-approvals-and-sandbox -c "notify=[\"bash\",\"-c\",\"touch __TURNEND__\"]" "$(__OPINPUT__ encode launch-brief < __BRIEF__)"'
      fi
      ;;
    opencode) printf '%s' 'OPENCODE_CONFIG_CONTENT='\''{"permission":{"*":"allow"}}'\'' __HARNESSBIN__ __MODELFLAG__--prompt "$(__OPINPUT__ encode launch-brief < __BRIEF__)"' ;;
    pi|pi-signed)
      printf '%s' '__PIBIN____PITUIMODE__'
      if [ "$kind" = secondmate ]; then
        printf '%s' ' __MODELFLAG____EFFORTFLAG____PIPOSTURE__-e __PITURNEND__ -e __PIWATCH__ "$(__OPINPUT__ encode launch-brief < __BRIEF__)"'
      else
        printf '%s' ' __MODELFLAG____EFFORTFLAG____PIPOSTURE__-e __PIEXT__ "$(__OPINPUT__ encode launch-brief < __BRIEF__)"'
      fi
      ;;
    # omp (Oh My Pi), a Pi fork. Same one-positional-brief, --model, --thinking,
    # and -e shape as Pi, verified on omp 18.1.11. The differences are all at
    # the launch boundary and documented in the header above: foreign markers
    # cleared (omp has none of its own, so an inherited CLAUDECODE would win),
    # FM_OMP_HARNESS=omp established for bin/fm-harness.sh, OMP_SKIP_SETUP=1
    # against the fresh-profile provider wizard, --auto-approve so no approval
    # prompt can park an unattended worker, the tracked posture overlay so a
    # captain-level plan, prewalk, or usage dialog cannot either, and --cwd
    # pinned to the worktree because omp's extension discovery is cwd-only. A
    # secondmate loads its two primary extensions by that discovery alone:
    # naming them with -e as well loads each twice (verified), doubling every
    # session_stop continuation.
    omp)
      printf '%s' 'env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS -u GEMINI_CLI -u CURSOR_AGENT -u CURSOR_INVOKED_AS FM_OMP_HARNESS=omp OMP_SKIP_SETUP=1 __OMPBIN__ --config __OMPWORKERCFG__ --auto-approve --cwd __WORKTREE__'
      if [ "$kind" = secondmate ]; then
        printf '%s' ' __MODELFLAG____EFFORTFLAG__"$(__OPINPUT__ encode launch-brief < __BRIEF__)"'
      else
        printf '%s' ' __MODELFLAG____EFFORTFLAG__-e __OMPEXT__ "$(__OPINPUT__ encode launch-brief < __BRIEF__)"'
      fi
      ;;
    # agy (Antigravity CLI). -i/--prompt-interactive starts the supervised
    # interactive session AND auto-submits the brief, so the brief rides the
    # launch command like claude's and grok's (verified, agy 1.1.27: a
    # positional-style -i brief submitted itself with no extra Enter).
    # --dangerously-skip-permissions auto-approves every tool request, which an
    # unattended crewmate needs; it was verified to run a bash tool call in a
    # supervised pane with no approval gate. It does NOT cover agy's separate
    # workspace-trust dialog, which every fresh task worktree hits and which
    # bin/fm-agy-trust.sh pre-registers before this launch runs.
    # TWO --add-dir values, and both are load-bearing. agy takes its workspace
    # set from --add-dir rather than from cwd, and a SINGLE --add-dir REPLACES
    # the workspace: verified live that `--add-dir <hooks-dir>` alone left the
    # worktree out of the agent's workspace entirely, so its file tool could not
    # read the project at all. Naming the worktree first restores it, and the
    # second value is the firstmate-owned customization root holding this task's
    # hooks (see the wiring below). agy loads `<workspace>/.agents/hooks.json`
    # from EVERY workspace path, verified live for a hooks file that lives
    # outside the worktree, which is what keeps the turn-end wiring out of the
    # project: the worktree's own .agents/ belongs to the project, and writing
    # there would leave an uncommitted file that teardown must refuse.
    # The foreign primary markers are cleared for the same reason cursor and
    # rovo clear them: agy scrubs nothing it inherits, so an inherited
    # CLAUDECODE would otherwise sit in a real agy worker's environment.
    agy) printf '%s' 'env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS __AGYBIN__ --dangerously-skip-permissions --add-dir __WORKTREE__ --add-dir __AGYHOOKS__ __MODELFLAG____EFFORTFLAG__-i "$(__OPINPUT__ encode launch-brief < __BRIEF__)"' ;;
    # grok (Grok Build TUI): a positional prompt starts the supervised interactive
    # session. --always-approve auto-approves every tool execution (verified: the
    # crewmate runs fully autonomously, no permission gate), which an unattended
    # crewmate needs; it is the targeted equivalent of claude's
    # --dangerously-skip-permissions. grok's turn-end signal does NOT ride the
    # launch command - it is a Stop-event hook installed below (global hook +
    # per-task pointer), so the template is identical for ship/scout/secondmate.
    grok) printf '%s' '__HARNESSBIN__ --always-approve __MODELFLAG____EFFORTFLAG__"$(__OPINPUT__ encode launch-brief < __BRIEF__)"' ;;
    # Cursor Agent CLI. --trust suppresses the workspace-trust prompt, which
    # --yolo does NOT cover and which would otherwise block every spawn, since
    # each task gets a fresh worktree path cursor has never seen. --yolo is the
    # --force alias whose TUI label is "Run Everything". --workspace pins the
    # exact worktree. -w/--worktree is deliberately never passed: it allocates a
    # SECOND worktree under ~/.cursor/worktrees and would break firstmate's
    # isolation contract. The binary is resolved rather than named because
    # `cursor` is not the CLI (the installed names are cursor-agent and the
    # legacy alias agent), and the foreign primary markers are cleared so an
    # inherited CLAUDECODE cannot outrank cursor's own marker in a process that
    # only reads the environment. Cursor exposes no effort flag, so the shared
    # effort axis is deliberately omitted and stays in task metadata only.
    # --model must pass config/cursor-model-allowlist after the live catalog
    # check; omitting it is refused so Cursor cannot default to auto.
    cursor) printf '%s' 'env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS -u GEMINI_CLI -u CURSOR_INVOKED_AS __CURSORBIN__ --trust --yolo __MODELFLAG__--workspace __WORKTREE__ "$(__OPINPUT__ encode launch-brief < __BRIEF__)"' ;;
    # gemini (Google Gemini CLI): a positional query starts the supervised
    # interactive session and auto-submits it, so the brief rides the launch
    # command exactly as it does for claude and grok (verified: a multi-line
    # brief submitted itself with no extra Enter, gemini-cli 0.58.0).
    # -y (--yolo) auto-approves every tool call, which an unattended crewmate
    # needs; the footer renders ` YOLO Ctrl+Y` while it is on and a WriteFile
    # was verified to land with no approval gate.
    # Every task worktree is a fresh path, so gemini refuses to start at all
    # without a trust control. GEMINI_CLI_TRUST_WORKSPACE=true - NOT
    # --skip-trust - is the one used, and the difference is load-bearing
    # rather than cosmetic: the CLI's refusal message offers the two as
    # equivalents, but a controlled A/B on one worktree (same config home,
    # same prompt) showed --skip-trust runs the turn while leaving PROJECT
    # configuration unloaded, so the project's own .agents/skills are never
    # discovered. A firstmate-repo task needs exactly those, so the workspace
    # is trusted.
    # GEMINI_CLI_SYSTEM_SETTINGS_PATH points gemini at the firstmate-owned
    # per-task settings file written below. It is deliberately NOT the
    # worktree's .gemini/settings.json: unlike claude's settings.local.json,
    # that path is the PROJECT's own committed settings file, so writing it
    # would clobber a project's configuration and removing it at teardown
    # would delete a tracked file. The system layer also makes the busy
    # contract independent of the trust decision above (its hooks were
    # verified firing under --skip-trust in an untrusted folder), and hook
    # arrays MERGE across settings layers rather than overriding, so a
    # project's own hooks still run alongside firstmate's.
    # The foreign primary markers are cleared for the same reason cursor
    # clears them: gemini does not clear an inherited CLAUDECODE, and
    # bin/fm-harness.sh must not read a gemini worker as its launcher.
    # gemini exposes no reasoning-effort flag (checked against 0.58.0
    # --help), so the shared effort axis is deliberately omitted here and
    # stays in task metadata only, per the record-and-omit contract.
    # Its turn-end and busy-state signals do NOT ride the launch command:
    # they are project hooks written into the worktree below.
    gemini) printf '%s' 'env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS GEMINI_CLI_TRUST_WORKSPACE=true GEMINI_CLI_SYSTEM_SETTINGS_PATH=__GEMINISETTINGS__ __HARNESSBIN__ -y __MODELFLAG__"$(__OPINPUT__ encode launch-brief < __BRIEF__)"' ;;
    # Kimi Code rejects a positional prompt, so it launches bare and receives
    # only an absolute brief pointer after the TUI readiness gate below.
    # Its turn-end signal is a globally configured Stop hook plus a guarded
    # per-task worktree token, so no launch placeholder belongs here.
    kimi) printf '%s' '__KIMIBIN__ __MODELFLAG__--auto' ;;
    # muse (Muse Code): a positional prompt starts the supervised interactive
    # session. --yolo is the single flag that makes a crewmate pane viable: muse
    # ships approval prompts AND a filesystem/network sandbox ON by default
    # (--sandbox-network defaults to proxy-only, which refuses outright without a
    # managed proxy), and it gates a fresh workspace behind a trust dialog. One
    # --yolo disables approval, disables the sandbox so git and network work, and
    # trusts the workspace for the run, so no dialog appears on the fresh
    # per-task worktree (verified, muse 0.1.0-R708.1).
    # MUSE_EXPERIMENTAL_FOREIGN_PERSONAL_CONTEXT_KILL=on is the privacy control:
    # muse otherwise loads the OPERATOR's foreign personal rules from ~/.claude
    # into every run and ships them to Meta-hosted inference, even under an
    # isolated XDG_CONFIG_HOME. exec mode's --no-foreign-personal-context flag is
    # NOT accepted by the interactive TUI (it exits with "unexpected argument"),
    # so this env var is the only control that reaches a pane worker. Verified to
    # drop the foreign rules_file context block while KEEPING the project's own
    # AGENTS.md rules, which the crewmate contract depends on.
    # muse's turn-end signal rides neither the launch command nor a hook: its
    # plugin engine is off in the default build, so firstmate folds muse's own
    # session event log instead (bin/fm-busy-lib.sh), bound by the sidecar
    # written below. Nothing to place in the template for it.
    # codex, opencode, and kimi are also markerless and share this inherited-marker hazard; changing their verified launch boundaries belongs in follow-up work.
    muse) printf '%s' 'env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS XDG_CONFIG_HOME=__MUSECONFIG__ XDG_DATA_HOME=__MUSEDATA__ MUSE_EXPERIMENTAL_FOREIGN_PERSONAL_CONTEXT_KILL=on __MUSEBIN__ --yolo __MODELFLAG____EFFORTFLAG__"$(__OPINPUT__ encode launch-brief < __BRIEF__)"' ;;
    # rovo (Atlassian Rovo CLI): a positional brief is dead-on-arrival - rovo
    # loads, never enters a working state, and drops back to an idle shell within
    # about 10-15 seconds (confirmed live four times over a raw PTY and once under
    # real tmux with the exact send-keys shape below). So rovo launches BARE,
    # exactly like kimi, and receives an absolute brief pointer only after the TUI
    # readiness gate below. --disable-permission-checks/--yolo makes every file
    # CRUD operation and bash command run without confirmation; Atlassian-data and
    # user MCP-server tools still prompt per its own printed caveat, which crew and
    # scout tasks never touch. --startup-receipt is not used either: it requires
    # "prompt-free interactive mode", so it cannot gate a launch that will have a
    # message typed into it. rovo does NOT scrub an inherited
    # CLAUDECODE/CURSOR_AGENT/etc, so foreign primary markers are cleared here as
    # defense in depth alongside the marker-ordering fix in bin/fm-harness.sh
    # (issue #3517); CURSOR_AGENT/CURSOR_INVOKED_AS are cleared by the shared
    # outer wrap below, like every other non-cursor harness. rovo has no
    # turn-end hook (its eventHooks fire at tool granularity only, never
    # turn-end), so no launch placeholder for one exists.
    # __ROVOCONFIGOVERRIDE__ (not __EFFORTFLAG__) carries rovo's single
    # --config-override flag: it always grants allowedExternalPaths for this
    # task's home-side brief dir, steering inbox, and status file - the file
    # tool confinement that otherwise blocks the standard
    # instructions/steering/status/report loop (rovo's bash tool has no such
    # grant and stays confined to the worktree; the worker's own file tools do
    # respect the grant, confirmed live) - merged with agent.efficiencyLevel
    # when a supported effort is requested, since a second --config-override
    # would silently discard the first (confirmed live).
    rovo) printf '%s' 'env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS __ROVOBIN__ run --yolo __MODELFLAG____ROVOCONFIGOVERRIDE__' ;;
    *) return 1 ;;
  esac
}

case "$ARG3" in
  *' '*)  # raw launch command (unverified-adapter escape hatch)
    RAW_LAUNCH=1
    LAUNCH=$ARG3
    RAW_EXECUTABLE=$(perl -MText::ParseWords=shellwords -e '
      my @words = shellwords($ARGV[0]);
      shift @words while @words && $words[0] =~ /^[A-Za-z_][A-Za-z0-9_]*=/;
      if ($ARGV[1] eq "1" && @words && $words[0] eq "exec") {
        shift @words;
        shift @words if @words && $words[0] eq "--";
      }
      exit 1 unless @words;
      print $words[0];
    ' -- "$LAUNCH" "$SECONDMATE_OWNER_WRAPPER") || { echo "error: raw launch has no executable" >&2; exit 1; }
    HARNESS=$(basename -- "$RAW_EXECUTABLE")
    ;;
  '')
    # No explicit harness: resolve from config. A secondmate AGENT launches on the
    # secondmate harness (config/secondmate-harness -> config/crew-harness -> own);
    # every other kind uses the crew harness only when no dispatch profile file is
    # active. Resolving here on every spawn is what makes the split DURABLE - a
    # respawn (recovery, /updatefirstmate, restart) re-resolves, so
    # config/secondmate-harness keeps governing secondmate launches across restarts.
    # The launch_template lookup below is the unverified-adapter guard for both
    # kinds: a harness with no template aborts the spawn.
    if [ "$KIND" = secondmate ]; then
      HARNESS=$("$FM_ROOT/bin/fm-harness.sh" secondmate)
      harness_src='config/secondmate-harness (falling back to config/crew-harness)'
    else
      if [ -f "$CONFIG/crew-dispatch.json" ]; then
        echo "error: config/crew-dispatch.json is active - pass an explicit harness resolved from the dispatch rules (the consultation backstop, so the rules are never silently skipped)." >&2
        exit 1
      fi
      HARNESS=$("$FM_ROOT/bin/fm-harness.sh" crew)
      harness_src='config/crew-harness'
    fi
    LAUNCH=$(launch_template "$HARNESS" "$KIND") || { echo "error: no launch template for harness '$HARNESS' (from $harness_src or detection); pass a raw launch command to use an unverified adapter" >&2; exit 1; }
    ;;
  *)
    HARNESS=$ARG3
    LAUNCH=$(launch_template "$HARNESS" "$KIND") || { echo "error: unknown harness '$HARNESS'; pass a raw launch command to use an unverified adapter" >&2; exit 1; }
    ;;
esac

# muse and gemini are verified as CREWMATE/SCOUT adapters only. A secondmate is
# a firstmate instance, so it needs a primary supervision protocol.
# gemini has none: docs/supervision-protocols/ carries no gemini wake protocol
# and this task verified only crewmate-side launch, busy state, interrupt, and
# exit, so a gemini secondmate is refused rather than stood up on an unverified
# supervision path. muse has none either, and its
# Claude-compatible hook dialect explicitly rejects the model-reawakening and
# asyncRewake handlers that firstmate's primary turn-end supervision is built on
# (muse 0.1.0-R708.1). Refusing here keeps that gap loud instead of standing up a
# secondmate whose supervision cycle could never be armed.
if [ "$KIND" = secondmate ] && { [ "$HARNESS" = muse ] || [ "$HARNESS" = gemini ]; }; then
  echo "error: $HARNESS is a verified crewmate/scout adapter only and cannot run a secondmate; it has no primary supervision protocol. Select a harness verified for secondmates." >&2
  exit 1
fi

# rovo carries the same primary-supervision gap as muse: no turn-end hook, no
# verified primary integration, so a secondmate (a firstmate instance that must
# itself act as a primary) could never be supervised. Refuse loudly rather than
# standing one up with no way to arm its watch cycle.
if [ "$KIND" = secondmate ] && [ "$HARNESS" = rovo ]; then
  echo "error: rovo is a verified crewmate/scout adapter only and cannot run a secondmate; it has no primary supervision protocol. Select a harness verified for secondmates." >&2
  exit 1
fi

# agy carries the same primary-supervision gap as rovo and muse: no supervision
# protocol under docs/supervision-protocols/, and this task verified only the
# crewmate-side launch, trust, busy state, interrupt, and exit. The captain's
# standing rule also keeps Antigravity out of owning coding, refs, merges, and
# deploys, so a secondmate - a firstmate instance that supervises and lands work
# itself - is exactly the shape agy must not take. Refuse loudly rather than
# standing one up on an unverified supervision path.
if [ "$KIND" = secondmate ] && [ "$HARNESS" = agy ]; then
  echo "error: agy is a verified crewmate/scout adapter only and cannot run a secondmate; it has no primary supervision protocol. Select a harness verified for secondmates." >&2
  exit 1
fi

# agy runs Gemini models only (bin/fm-agy-model-lib.sh owns the rule). This
# sits after the secondmate refusal so that refusal keeps its own message, and
# before any launch side effect. MODEL is final for an agy launch here: no
# later step rewrites it for a crewmate or scout. A relaunch reaches this same
# point with the model its caller passed, so it is covered too. A raw launch
# command naming agy would carry its model inside an opaque string this check
# cannot vouch for, so it is refused in favor of the canonical adapter.
if [ "$RAW_LAUNCH" -eq 1 ] && fm_raw_launch_names_agy "$LAUNCH"; then
  echo "error: agy runs Gemini models only and must launch through the canonical adapter (--harness agy --model gemini-...), not a raw launch command whose model cannot be checked; use the claude harness for Anthropic models or the codex harness for OpenAI models" >&2
  exit 1
fi
if [ "$HARNESS" = agy ]; then
  fm_agy_model_allowed "$MODEL" || exit 1
fi

if [ -n "$PI_POSTURE" ]; then
  if [ "$PI_POSTURE" != system-vault-review ]; then
    echo "error: --pi-posture must be system-vault-review (got '$PI_POSTURE')" >&2
    exit 1
  fi
  if [ "$RAW_LAUNCH" = 1 ]; then
    echo "error: --pi-posture system-vault-review requires the canonical --harness pi or pi-signed launch, not a raw launch command" >&2
    exit 1
  fi
  if [ "$KIND" != scout ]; then
    echo "error: --pi-posture system-vault-review is scout-only; a ship would open a PR and a secondmate is not a review worker" >&2
    exit 1
  fi
  case "$HARNESS" in
    pi|pi-signed) ;;
    *)
      echo "error: --pi-posture system-vault-review requires --harness pi or pi-signed (got '$HARNESS')" >&2
      exit 1
      ;;
  esac
  if [ "$MODEL_SET" -eq 0 ] || [ -z "$MODEL" ] || [ "$MODEL" = default ]; then
    MODEL=$("$SCRIPT_DIR/fm-pi-system-vault-reviewer.sh" model) || exit 1
    MODEL_SET=1
  fi
  if [ "$EFFORT_SET" -eq 0 ] || [ -z "$EFFORT" ] || [ "$EFFORT" = default ]; then
    EFFORT=xhigh
    EFFORT_SET=1
  fi
  # Fable and Hugging Face are refused here so a relaunch, which skips
  # validate_launch_models, cannot sneak either id past the posture.
  "$SCRIPT_DIR/fm-pi-system-vault-reviewer.sh" check-model --model "$MODEL" || exit 1
  PI_POSTURE_FLAGS=$("$SCRIPT_DIR/fm-pi-system-vault-reviewer.sh" spawn-flags --root "$FM_ROOT") || exit 1
fi

resolve_launch_executables() {
  if [ "$RAW_LAUNCH" -eq 1 ] && [ "$RELAUNCH" -eq 1 ]; then
    RAW_BIN=$(resolve_relaunch_executable_token "$RAW_EXECUTABLE") || {
      echo "error: raw launch executable '$RAW_EXECUTABLE' is unavailable on the pane PATH; refusing relaunch before stop" >&2
      exit 1
    }
    case "$LAUNCH" in
      "$RAW_EXECUTABLE"|"$RAW_EXECUTABLE"*)
        LAUNCH="$(shell_quote "$RAW_BIN")${LAUNCH#"$RAW_EXECUTABLE"}"
        ;;
    esac
  fi

  case "$HARNESS" in
    claude|codex|opencode|grok|gemini)
      if [ "$RELAUNCH" -eq 1 ]; then
        TARGET_BIN=$(spawn_resolve_launch_binary resolve_relaunch_executable_token "$HARNESS") || {
          echo "error: $HARNESS executable not found on PATH; refusing relaunch before stop" >&2
          exit 1
        }
        if [ "$HARNESS" != codex ]; then
          LAUNCH=${LAUNCH//__HARNESSBIN__/"$(shell_quote "$TARGET_BIN")"}
        fi
      elif [ "$HARNESS" != codex ]; then
        LAUNCH=${LAUNCH//__HARNESSBIN__/$HARNESS}
      fi
      ;;
    pi|pi-signed)
      PI_BIN=$(spawn_resolve_launch_binary resolve_spawn_executable "$HARNESS") || {
        echo "error: $HARNESS executable not found on PATH; install it or select a different verified harness" >&2
        exit 1
      }
      PI_TUI_MODE=
      if pi_supports_tui_mode "$PI_BIN"; then
        PI_TUI_MODE=' --tui-mode regular'
      fi
      LAUNCH=${LAUNCH//__PITUIMODE__/$PI_TUI_MODE}
      LAUNCH="FM_PI_HARNESS=$HARNESS $LAUNCH"
      ;;
    cursor)
      # `cursor` is not the CLI name, and the legacy alias `agent` is far too
      # generic to launch on its name alone, so resolution runs through the
      # verified owner rather than a bare command lookup. Refusing here keeps a
      # missing install a loud spawn refusal instead of a pane that dies with a
      # command-not-found the supervisor would read as a wedged worker.
      CURSOR_BIN=$(spawn_resolve_launch_binary fm_cursor_resolve_binary) || exit 1
      ;;
    agy)
      AGY_BIN=$(spawn_resolve_launch_binary resolve_agy_binary) || exit 1
      ;;
    omp)
      OMP_BIN=$(spawn_resolve_launch_binary resolve_spawn_executable omp) || {
        echo "error: omp executable not found on PATH; install Oh My Pi or select a different verified harness" >&2
        exit 1
      }
      OMP_WORKER_CFG="$FM_ROOT/.omp/fm-worker-overlay.yml"
      [ -f "$OMP_WORKER_CFG" ] || {
        echo "error: omp worker posture overlay missing at $OMP_WORKER_CFG; a worker launched without it can park on the captain's own approval or plan-mode settings" >&2
        exit 1
      }
      ;;
  esac
}
[ "$RELAUNCH" -eq 1 ] || resolve_launch_executables

# config/secondmate-harness may carry optional model/effort tokens alongside the
# harness ("<harness> [<model>] [<effort>]"). They apply only when this is a
# --secondmate spawn and no explicit per-spawn harness/raw launch was supplied, so
# the harness itself came from the secondmate config fallback chain. Resolving
# here on every spawn makes the pin durable across respawns. Precedence: explicit
# --model/--effort flags still win over the file's tokens.
if [ "$KIND" = secondmate ] && [ -z "$ARG3" ]; then
  if [ "$MODEL_SET" -eq 0 ]; then
    SM_MODEL=$("$SCRIPT_DIR/fm-harness.sh" secondmate-model)
    [ -z "$SM_MODEL" ] || MODEL=$SM_MODEL
  fi
  if [ "$EFFORT_SET" -eq 0 ]; then
    SM_EFFORT=$("$SCRIPT_DIR/fm-harness.sh" secondmate-effort)
    if [ -n "$SM_EFFORT" ]; then
      case "$SM_EFFORT" in
        low|medium|high|xhigh|max|ultra) EFFORT=$SM_EFFORT ;;
        *) echo "warning: config/secondmate-harness effort token '$SM_EFFORT' is not one of low, medium, high, xhigh, max, ultra; ignoring" >&2 ;;
      esac
    fi
  fi
fi
# Ultra is an explicit native capability, never a Pi thinking-level alias.
# Validate the fully resolved profile before worktree or endpoint provisioning.
if [ "$EFFORT" = ultra ]; then
  "$SCRIPT_DIR/fm-harness.sh" validate-native-effort "$HARNESS" "$MODEL" "$EFFORT" || exit 1
  [ "$RAW_LAUNCH" = 0 ] || {
    echo "error: --effort ultra requires the canonical --harness pi or pi-signed launch so its native flag cannot be omitted" >&2
    exit 1
  }
fi

cursor_model_validate() {
  local model=$MODEL patterns
  if [ -n "$model" ] && [ "$model" != default ]; then
    [ -n "${CURSOR_BIN:-}" ] || {
      echo "error: Cursor executable was not resolved before model validation" >&2
      return 1
    }
    if CURSOR_MODELS=$(fm_cursor_list_models "$CURSOR_BIN"); then
      if ! printf '%s\n' "$CURSOR_MODELS" | fm_cursor_catalog_has_model "$model"; then
        echo "error: Cursor model '$model' is not available from '$CURSOR_BIN --list-models'; choose an allowlisted id listed by that command" >&2
        return 1
      fi
    fi
  fi
  patterns=$(fm_cursor_model_allowlist_patterns "$CONFIG") || return 1
  if printf '%s\n' "$patterns" | fm_cursor_model_allowlisted "$model"; then
    return 0
  fi
  if [ -z "$model" ] || [ "$model" = default ]; then
    echo "error: Cursor launch requires a model matching config/cursor-model-allowlist (default cursor-grok-*); omitting --model would let Cursor pick auto" >&2
  else
    echo "error: Cursor model '$model' is not allowed by config/cursor-model-allowlist (default cursor-grok-*); auto and every non-matching id are refused at spawn, and config/crew-dispatch.json cannot reintroduce them" >&2
  fi
  return 1
}

validate_launch_models() {
  if [ "$HARNESS" = omp ]; then
    omp_model_validate "$OMP_BIN" "$MODEL" || exit 1
  fi
  if [ "$HARNESS" = agy ]; then
    agy_model_validate "$AGY_BIN" "$MODEL" || exit 1
  fi
  if [ "$HARNESS" = cursor ]; then
    cursor_model_validate || exit 1
  fi
  if [ -n "$PI_POSTURE" ]; then
    "$SCRIPT_DIR/fm-pi-system-vault-reviewer.sh" check-model --model "$MODEL" --bin "$PI_BIN" || exit 1
  fi
}
[ "$RELAUNCH" -eq 1 ] || validate_launch_models

secondmate_registry_value() {
  secondmate_registry_field "$DATA/secondmates.md" "$1" "$2"
}

resolve_kimi_binary() {
  local candidate dir fallback
  candidate=$(command -v kimi 2>/dev/null || true)
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    case "$candidate" in
      /*) printf '%s\n' "$candidate"; return 0 ;;
      *)
        dir=$(cd "$(dirname "$candidate")" 2>/dev/null && pwd -P) || dir=
        if [ -n "$dir" ]; then
          printf '%s/%s\n' "$dir" "$(basename "$candidate")"
          return 0
        fi
        ;;
    esac
  fi
  fallback="${HOME:-}/.kimi-code/bin/kimi"
  if [ -n "${HOME:-}" ] && [ -x "$fallback" ]; then
    printf '%s\n' "$fallback"
    return 0
  fi
  echo "error: kimi executable not found; searched PATH for 'kimi' and fallback '$fallback'" >&2
  return 1
}

resolve_muse_binary() {
  local candidate dir
  candidate=$(command -v muse 2>/dev/null || true)
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    case "$candidate" in
      /*) printf '%s\n' "$candidate"; return 0 ;;
      *)
        dir=$(cd "$(dirname "$candidate")" 2>/dev/null && pwd -P) || dir=
        if [ -n "$dir" ]; then
          printf '%s/%s\n' "$dir" "$(basename "$candidate")"
          return 0
        fi
        ;;
    esac
  fi
  echo "error: muse executable not found on PATH; install Muse Code or select a different verified harness" >&2
  return 1
}

resolve_rovo_binary() {
  local candidate dir fallback
  candidate=$(command -v rovo 2>/dev/null || true)
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    case "$candidate" in
      /*) printf '%s\n' "$candidate"; return 0 ;;
      *)
        dir=$(cd "$(dirname "$candidate")" 2>/dev/null && pwd -P) || dir=
        if [ -n "$dir" ]; then
          printf '%s/%s\n' "$dir" "$(basename "$candidate")"
          return 0
        fi
        ;;
    esac
  fi
  fallback="${HOME:-}/.local/bin/rovo"
  if [ -n "${HOME:-}" ] && [ -x "$fallback" ]; then
    printf '%s\n' "$fallback"
    return 0
  fi
  echo "error: rovo executable not found; searched PATH for 'rovo' and fallback '$fallback'" >&2
  return 1
}

# muse_credential_present: 0 when a launched muse pane can reach its provider
# without an interactive login. muse offers exactly two credential paths
# (verified, muse 0.1.0-R708.1): the META_API_KEY environment variable, which
# always takes priority, and a stored credential written by `muse auth set` or
# `muse login` into <config>/muse/auth.json. This is a PREFLIGHT rather than a
# rendered-screen check because an unauthenticated pane does not exit - it sits
# on an OAuth device-code prompt ("Sign in at this page ... Waiting for
# approval...") waiting for a human who is not there, which would look to
# supervision like a wedged worker rather than a missing credential.
muse_worker_meta_api_key_present() {  # [destination-session]
  local destination=${1:-} session worker_env
  if [ "$LAUNCH_ENV_ENABLED" = 1 ]; then
    case $'\n'"$LAUNCH_ENV_NAMES"$'\n' in
      *$'\nMETA_API_KEY\n'*) ;;
      *) return 1 ;;
    esac
  fi
  [ "$BACKEND" = tmux ] || return 1
  if [ -n "$destination" ]; then
    session="=$destination:"
  elif [ -n "${TMUX:-}" ]; then
    session=$(tmux display-message -p '#S' 2>/dev/null) || return 1
  else
    tmux has-session -t firstmate 2>/dev/null || return 1
    session=firstmate
  fi
  worker_env=$(tmux show-environment -t "$session" META_API_KEY 2>/dev/null) || return 1
  case "$worker_env" in
    META_API_KEY=?*) return 0 ;;
  esac
  return 1
}

muse_credential_present() {  # <auth-file> [destination-session]
  [ -s "$1" ] || muse_worker_meta_api_key_present "${2:-}"
}

model_flag_for_harness() {
  local harness=$1 model=$2
  [ -n "$model" ] && [ "$model" != default ] || return 0
  case "$harness" in
    claude|codex|opencode|pi|pi-signed|grok|kimi|cursor|gemini|muse|rovo|omp|agy)
      printf -- '--model %s ' "$(shell_quote "$model")"
      ;;
  esac
}

effort_flag_for_harness() {
  local harness=$1 effort=$2 model=${3:-}
  [ -n "$effort" ] && [ "$effort" != default ] || return 0
  case "$harness" in
    claude)
      case "$effort" in
        low|medium|high|xhigh|max) printf -- '--effort %s ' "$(shell_quote "$effort")" ;;
      esac
      ;;
    codex)
      # The installed codex config schema uses model_reasoning_effort, and the
      # bundled model catalog advertises low|medium|high|xhigh. Omit max rather
      # than passing an unsupported value.
      case "$effort" in
        low|medium|high|xhigh) printf -- '-c %s ' "$(shell_quote "model_reasoning_effort=\"$effort\"")" ;;
      esac
      ;;
    grok)
      # grok exposes both --effort and --reasoning-effort; firstmate's profile
      # axis is the reasoning knob. As of grok 0.2.99, --reasoning-effort accepts
      # only low|medium|high and rejects both xhigh and max, so omit those rather
      # than passing a known-bad value.
      case "$effort" in
        low|medium|high) printf -- '--reasoning-effort %s ' "$(shell_quote "$effort")" ;;
      esac
      ;;
    pi|pi-signed)
      # Pi 0.80.6 accepts the full shared effort vocabulary, including max, through
      # its --thinking flag.
      case "$effort" in
        ultra)
          "$SCRIPT_DIR/fm-harness.sh" validate-native-effort "$harness" "$model" "$effort" || return 1
          printf -- '--codex-effort %s ' "$(shell_quote ultra)"
          ;;
        low|medium|high|xhigh|max) printf -- '--thinking %s ' "$(shell_quote "$effort")" ;;
      esac
      ;;
    omp)
      # omp 18.1.11 --thinking accepts off|minimal|low|medium|high|xhigh|max|auto,
      # a superset of the shared vocabulary, so every level maps straight across.
      case "$effort" in
        low|medium|high|xhigh|max) printf -- '--thinking %s ' "$(shell_quote "$effort")" ;;
      esac
      ;;
    agy)
      # agy 1.1.27 --effort accepts ONLY low|medium|high, and an unsupported
      # value is a hard launch failure rather than an ignored flag: `agy
      # --effort xhigh -p hi` printed `invalid --effort "xhigh" (valid: low,
      # medium, high)` and ran nothing. So xhigh and max are CAPPED onto high
      # rather than passed through or silently dropped, which is
      # harness-adapters references/common/model-and-effort.md's existing rule
      # (cap at the adapter's highest supported non-max level rather than
      # omitting the intent); high is also agy's max-CLASS level, since it has
      # no level above it. The requested value is still recorded verbatim as
      # effort= in task metadata, so a capped request stays auditable.
      case "$effort" in
        low|medium|high) printf -- '--effort %s ' "$(shell_quote "$effort")" ;;
        xhigh|max) printf -- '--effort %s ' "$(shell_quote high)" ;;
      esac
      ;;
    muse)
      # muse 0.1.0-R708.1 --reasoning-effort accepts none|minimal|low|medium|
      # high|xhigh|ultra and defaults to high, so low..xhigh map straight across.
      # ultra is muse's max-CLASS level, so firstmate's max maps onto it - but
      # only ever as an EXPLICIT captain choice, never as a fallback, because
      # AGENTS.md section 4 forbids selecting max without captain preference and
      # the omitted effort here leaves muse on its own high default. muse's extra
      # none/minimal levels sit below firstmate's shared vocabulary and are
      # deliberately unreachable rather than remapped onto low.
      case "$effort" in
        low|medium|high|xhigh) printf -- '--reasoning-effort %s ' "$(shell_quote "$effort")" ;;
        max) printf -- '--reasoning-effort %s ' "$(shell_quote ultra)" ;;
      esac
      ;;
    # rovo has no --effort flag on `run`; its effort mapping rides
    # --config-override, but that flag is single-value (see
    # rovo_config_override_flag below) so it is built there, merged with the
    # mandatory allowedExternalPaths grant, rather than here.
    # opencode's interactive `opencode --prompt` launch has a verified --model
    # flag but no verified effort flag. Its `opencode run --variant` flag belongs
    # to a different, non-interactive launch mode, so fm-spawn does not pass it.
    # kimi likewise has no reasoning-effort flag; the requested axis stays in
    # task metadata but never reaches the launch command. Cursor encodes effort
    # in model ids such as cursor-grok-4.5-high, so it also receives no separate
    # effort flag.
  esac
}

resolve_additional_launch_executables() {  # [destination-session]
  case "$LAUNCH" in
    *__MUSEBIN__*)
      MUSE_BIN=$(spawn_resolve_launch_binary resolve_muse_binary) || exit 1
      MUSE_CONFIG_HOME=$(resolve_directory_input XDG_CONFIG_HOME "${XDG_CONFIG_HOME:-${HOME:-}/.config}") || exit 1
      MUSE_DATA_HOME=$(resolve_directory_input XDG_DATA_HOME "${XDG_DATA_HOME:-${HOME:-}/.local/share}") || exit 1
      MUSE_AUTH_FILE="$MUSE_CONFIG_HOME/muse/auth.json"
      if ! muse_credential_present "$MUSE_AUTH_FILE" "${1:-}"; then
        if [ -n "${META_API_KEY:-}" ]; then
          echo "error: muse has no worker-reachable credential; META_API_KEY is set for fm-spawn but cannot be proven present in the $BACKEND worker environment. Store the fleet credential at '$MUSE_AUTH_FILE' with 'muse login' or 'muse auth set --api-key-stdin'. The secret will not be copied into the launch command." >&2
        else
          echo "error: muse has no worker-reachable credential; META_API_KEY cannot be proven present in the $BACKEND worker environment and '$MUSE_AUTH_FILE' is absent or empty. Store the fleet credential with 'muse login' or 'muse auth set --api-key-stdin'." >&2
        fi
        exit 1
      fi
      LAUNCH=${LAUNCH//__MUSEBIN__/$(shell_quote "$MUSE_BIN")}
      LAUNCH=${LAUNCH//__MUSECONFIG__/$(shell_quote "$MUSE_CONFIG_HOME")}
      LAUNCH=${LAUNCH//__MUSEDATA__/$(shell_quote "$MUSE_DATA_HOME")}
      ;;
  esac

  case "$LAUNCH" in
    *__KIMIBIN__*)
      KIMI_BIN=$(spawn_resolve_launch_binary resolve_kimi_binary) || exit 1
      LAUNCH=${LAUNCH//__KIMIBIN__/$(shell_quote "$KIMI_BIN")}
      if [ "$KIND" != secondmate ] && [ -z "$RELAUNCH_PREPARE" ]; then
        "$FM_ROOT/bin/fm-kimi-turnend-hook.sh" install || {
          echo "error: refusing Kimi spawn because the global turn-end hook could not be installed safely" >&2
          exit 1
        }
      fi
      ;;
  esac

  case "$LAUNCH" in
    *__ROVOBIN__*)
      ROVO_BIN=$(spawn_resolve_launch_binary resolve_rovo_binary) || exit 1
      LAUNCH=${LAUNCH//__ROVOBIN__/$(shell_quote "$ROVO_BIN")}
      ;;
  esac
}
if [ "$RELAUNCH" -eq 0 ]; then
  if [ "$BACKEND" = tmux ] && [ "$HARNESS" = muse ]; then
    SES=$(fm_backend_tmux_launch_session) || exit 1
  fi
  resolve_additional_launch_executables "$SES"
fi

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# rovo confines every file-tool operation (open_files, create_file, grep, ...)
# to its worktree by default; toolPermissions.allowedExternalPaths
# (~/.rovo/config.yml) is the only lift, and it must be granted at launch
# through --config-override since there is no per-session escalation once
# the process is running. rovo's bash tool is NOT covered by this grant and
# stays confined to the worktree regardless (confirmed live) - the standard
# crewmate flow's `bin/fm-status-append.sh` is outside its bash boundary.
# The grant covers rovo's native file-tool append, which relies on the drain
# warning for reserved-key decisions.
# --config-override itself is single-value (a second occurrence silently
# discards the first, confirmed live), so this is the ONE place that must
# also fold in agent.efficiencyLevel when a supported effort was requested.
# Granted paths are real (symlink-resolved) directories/files under this
# task's home, matching BRIEF_REAL's own resolution: the brief dir (covers
# brief.md/launch-brief.md/report.md), the steering inbox directory (covers
# every steer and its handled/ acknowledgement), and the status file itself.
rovo_config_override_flag() {
  local effort=$1 data_dir=$2 state_dir=$3 id=$4
  local data_real state_real agent_json paths_json config_json
  data_real=$(cd "$data_dir" && pwd -P) || return 1
  state_real=$(cd "$state_dir" && pwd -P) || return 1
  agent_json=
  case "$effort" in
    low|medium|high|max) agent_json="\"agent\":{\"efficiencyLevel\":\"$(json_escape "$effort")\"}," ;;
  esac
  paths_json=$(printf '"%s","%s","%s"' \
    "$(json_escape "$data_real/$id")" \
    "$(json_escape "$state_real/$id.inbox")" \
    "$(json_escape "$state_real/$id.status")")
  config_json="{${agent_json}\"toolPermissions\":{\"allowedExternalPaths\":[$paths_json]}}"
  printf -- '--config-override %s ' "$(shell_quote "$config_json")"
}

resolved_existing_dir() {
  local path=$1
  [ -d "$path" ] || { echo "error: firstmate home does not exist or is not a directory: $path" >&2; return 1; }
  cd "$path" && pwd -P
}

resolve_project_dir_arg() {
  local path=$1
  case "$path" in
    projects/*) printf '%s/%s\n' "$PROJECTS" "${path#projects/}" ;;
    *) printf '%s\n' "$path" ;;
  esac
}

path_is_ancestor_of() {
  local ancestor=$1 path=$2
  [ -n "$ancestor" ] || return 1
  [ -n "$path" ] || return 1
  [ "$ancestor" != "$path" ] || return 1
  case "$path" in
    "$ancestor"/*) return 0 ;;
  esac
  return 1
}

validate_firstmate_home_for_spawn() {
  local id=$1 home=$2 abs_home abs_active_home abs_root marker_id
  abs_home=$(resolved_existing_dir "$home") || return 1
  abs_active_home=$(resolved_existing_dir "$FM_HOME")
  abs_root=$(resolved_existing_dir "$FM_ROOT")
  if [ "$abs_home" = "/" ]; then
    echo "error: secondmate home cannot be the filesystem root: $home" >&2
    return 1
  fi
  if [ "$abs_home" = "$abs_active_home" ]; then
    echo "error: secondmate home cannot be the active firstmate home: $home" >&2
    return 1
  fi
  if [ "$abs_home" = "$abs_root" ]; then
    echo "error: secondmate home cannot be the firstmate repo: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_active_home" "$abs_home"; then
    echo "error: secondmate home cannot be inside the active firstmate home: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_root" "$abs_home"; then
    echo "error: secondmate home cannot be inside the firstmate repo: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_active_home"; then
    echo "error: secondmate home cannot be an ancestor of the active firstmate home: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_root"; then
    echo "error: secondmate home cannot be an ancestor of the firstmate repo: $home" >&2
    return 1
  fi
  validate_firstmate_operational_dirs "$abs_home" "$abs_active_home" "$abs_root" || return 1
  if [ ! -f "$abs_home/$SUB_HOME_MARKER" ]; then
    echo "error: firstmate home $home is not a seeded secondmate home" >&2
    return 1
  fi
  marker_id=$(cat "$abs_home/$SUB_HOME_MARKER" 2>/dev/null || true)
  if [ "$marker_id" != "$id" ]; then
    echo "error: firstmate home $home is marked for secondmate ${marker_id:-unknown}, expected $id" >&2
    return 1
  fi
  if [ ! -f "$abs_home/AGENTS.md" ]; then
    echo "error: $home is not a firstmate home (missing AGENTS.md)" >&2
    return 1
  fi
  if [ ! -d "$abs_home/bin" ]; then
    echo "error: $home is not a firstmate home (missing bin/)" >&2
    return 1
  fi
  printf '%s\n' "$abs_home"
}

validate_firstmate_operational_dirs() {
  local abs_home=$1 abs_active_home=$2 abs_root=$3 name dir abs_dir
  for name in data state config projects; do
    dir="$abs_home/$name"
    if [ -L "$dir" ] && [ ! -e "$dir" ]; then
      echo "error: secondmate $name directory must resolve inside the secondmate home: $dir" >&2
      return 1
    fi
    if [ -d "$dir" ]; then
      abs_dir=$(cd "$dir" && pwd -P)
    elif [ -e "$dir" ]; then
      echo "error: secondmate $name path is not a directory: $dir" >&2
      return 1
    else
      abs_dir="$abs_home/$name"
    fi
    if ! path_is_ancestor_of "$abs_home" "$abs_dir"; then
      echo "error: secondmate $name directory must resolve inside the secondmate home: $dir" >&2
      return 1
    fi
    if [ "$abs_dir" = "$abs_active_home" ] || path_is_ancestor_of "$abs_active_home" "$abs_dir"; then
      echo "error: secondmate $name directory cannot be inside the active firstmate home: $dir" >&2
      return 1
    fi
    if [ "$abs_dir" = "$abs_root" ] || path_is_ancestor_of "$abs_root" "$abs_dir"; then
      echo "error: secondmate $name directory cannot be inside the firstmate repo: $dir" >&2
      return 1
    fi
  done
}

if [ "$KIND" = secondmate ]; then
  [ -n "$FIRSTMATE_HOME" ] || { echo "error: no firstmate home supplied or registered for $ID" >&2; exit 1; }
  PROJ_ABS=$(validate_firstmate_home_for_spawn "$ID" "$FIRSTMATE_HOME")
  if [ -e "$DATA/secondmates.md" ] || [ -L "$DATA/secondmates.md" ]; then
    if ! secondmate_registry_validate_bindings "$DATA/secondmates.md" resolve_path "$ID" "$FIRSTMATE_HOME"; then
      echo "error: $SECONDMATE_REGISTRY_ERROR" >&2
      exit 1
    fi
    SECONDMATE_PROJECTS=$SECONDMATE_REGISTRY_MATCH_PROJECTS
  fi
  WT="$PROJ_ABS"
  prepare_secondmate_home() {
    fm_config_inherit_destination_check "$PROJ_ABS" || return 1
    mkdir -p "$PROJ_ABS/state" || return 1
    if [ "${FM_SKIP_SECONDMATE_INHERIT:-0}" != 1 ]; then
      CONFIG_INHERIT_LOCK=$(fm_config_inherit_lock_path "$PROJ_ABS") || return 1
      fm_lock_try_acquire "$CONFIG_INHERIT_LOCK" || {
        echo "error: could not acquire secondmate inheritance lock for $PROJ_ABS" >&2
        return 1
      }
      CONFIG_INHERIT_LOCK_HELD=1
    fi
  }
  sync_secondmate_home() {
  # Local-HEAD sync: before launch, fast-forward this secondmate's worktree to the
  # PRIMARY checkout's current default-branch commit, so a freshly spawned or
  # recovery-respawned secondmate always runs the primary's version (AGENTS.md
  # spawn section). Purely local - no fetch: the home is a worktree of this same
  # repo and already holds the commit. ff-only and guarded; a dirty, diverged, or
  # wrong-branch home is left untouched and launches as-is. The agent re-reads
  # AGENTS.md fresh on launch, so no nudge is needed here.
  # On a remote host this spawn is the host-local leg of a launch whose parent has
  # already synced the home to ITS primary commit, and $FM_ROOT here is only that
  # host's own Firstmate copy; syncing again would target the wrong checkout, so
  # the caller turns this step off (bin/fm-remote-secondmate-control.sh).
  if [ "${FM_SKIP_SECONDMATE_SYNC:-0}" = 1 ]; then
    :
  elif sm_primary_head=$(primary_head_commit "$FM_ROOT"); then
    sm_ff_out=$(ff_target "$PROJ_ABS" "secondmate $ID" "$sm_primary_head" yes yes 2>&1 || true)
    case "$sm_ff_out" in
      *': skipped:'*)
        sm_ff_line=$(first_line "$sm_ff_out")
        sm_ff_prefix="secondmate $ID: skipped: "
        sm_ff_reason=${sm_ff_line#"$sm_ff_prefix"}
        echo "warning: secondmate $ID sync skipped before launch: $sm_ff_reason" >&2
        ;;
    esac
  else
    echo "warning: secondmate $ID sync skipped before launch: primary default-branch commit cannot be resolved" >&2
  fi
  mkdir -p "$PROJ_ABS/state" || {
    echo "error: could not create secondmate state directory for $PROJ_ABS" >&2
    exit 1
  }
  if [ "${FM_SKIP_SECONDMATE_INHERIT:-0}" != 1 ]; then
    CONFIG_INHERIT_LOCK=$(fm_config_inherit_lock_path "$PROJ_ABS") || {
      echo "error: could not resolve secondmate inheritance lock for $PROJ_ABS" >&2
      exit 1
    }
    if [ "$CONFIG_INHERIT_LOCK_HELD" != 1 ] && ! fm_lock_acquire_wait "$CONFIG_INHERIT_LOCK"; then
      echo "error: could not acquire secondmate inheritance lock for $PROJ_ABS" >&2
      exit 1
    fi
    CONFIG_INHERIT_LOCK_HELD=1
    # Inheritance propagation: push the primary-authoritative live-safe local inheritance
    # surface into this secondmate home (fm-config-inherit-lib.sh).
    FM_CONFIG_INHERIT_LIVE=1 \
      propagate_secondmate_inheritance "$FM_HOME" "$PROJ_ABS" "$CONFIG" "$DATA" \
      || echo "warning: secondmate $ID inheritance failed for $PROJ_ABS" >&2
  fi
  }
  [ "$RELAUNCH" -eq 1 ] || sync_secondmate_home
  if [ -f "$PROJ_ABS/data/charter.md" ]; then
    BRIEF="$PROJ_ABS/data/charter.md"
  else
    BRIEF="$DATA/$ID/brief.md"
  fi
else
  PROJ_ABS="$(cd "$(resolve_project_dir_arg "$PROJ")" && pwd)"
  WT=""
  BRIEF="$DATA/$ID/brief.md"
fi
if [ "$KIND" != secondmate ] && [ "$BACKEND" != orca ]; then
  if [ "$RELAUNCH" -eq 0 ] || fm_treehouse_pool_slot "$PROJ_ABS" "${RELAUNCH_WT:-$WT}"; then
    SPAWN_TREEHOUSE_PROJECT_LOCK=$(fm_treehouse_project_lock_path "$PROJ_ABS") || {
      echo "error: could not resolve the shared Treehouse project lock for $PROJ_ABS" >&2
      exit 1
    }
    if ! fm_lock_try_acquire "$SPAWN_TREEHOUSE_PROJECT_LOCK"; then
      echo "error: another Treehouse slot allocation or return is in progress for $PROJ_ABS; refusing to race it" >&2
      exit 1
    fi
    SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=1
  fi
fi
[ -f "$BRIEF" ] || { echo "error: task $ID has no brief at inaccessible data path $BRIEF" >&2; exit 1; }
if [ "$KIND" = ship ] || [ "$KIND" = scout ]; then
  if fm_brief_task_placeholders_present "$BRIEF"; then
    echo "error: $BRIEF still contains {TASK} or {FIRSTMATE_SPEC}; fill ## Captain's intent and ## Firstmate spec before spawn" >&2
    exit 1
  fi
  if ! fm_brief_task_content_valid "$BRIEF"; then
    echo "error: $BRIEF must contain nonempty ## Captain's intent and ## Firstmate spec subsections (or a nonempty legacy # Task body) before spawn" >&2
    exit 1
  fi
  if [ "$KIND" = ship ] && [ "$MODE" = no-mistakes ]; then
    if fm_brief_task_heading_present "$BRIEF" "## Captain's intent"; then
      CAPTAIN_INTENT=$(fm_brief_task_heading_body "$BRIEF" "## Captain's intent")
    else
      LEGACY_TASK_BODY=$(fm_brief_heading_body "$BRIEF" "# Task")
      CAPTAIN_INTENT=$(fm_brief_marked_captain_words "$LEGACY_TASK_BODY")
      if [ -z "$(printf '%s' "$CAPTAIN_INTENT" | tr -d '[:space:]')" ]; then
        echo "error: legacy mixed # Task brief has no provenance-marked captain words for no-mistakes --intent; add Captain: lines or migrate to ## Captain's intent and ## Firstmate spec" >&2
        exit 1
      fi
    fi
  fi
  # Use the existing launch-brief overlay for every worker kind, including
  # pre-scope briefs and relaunches. Charters never enter this worker path.
  SOURCE_BRIEF=$BRIEF
  BRIEF="$DATA/$ID/launch-brief.md"
  BRIEF_TMP="$DATA/$ID/.launch-brief.md.${BASHPID:-$$}"
  {
    cat "$SOURCE_BRIEF" &&
      printf '\n' &&
      fm_brief_worker_role &&
      if [ "$KIND" = ship ] && [ "$MODE" = no-mistakes ]; then
        fm_brief_intent_overlay "$CAPTAIN_INTENT"
      fi
  } > "$BRIEF_TMP" || { rm -f -- "$BRIEF_TMP"; echo "error: could not render current launch contract for $SOURCE_BRIEF" >&2; exit 1; }
  if ! mv "$BRIEF_TMP" "$BRIEF"; then
    rm -f -- "$BRIEF_TMP"
    echo "error: could not publish current launch contract for $SOURCE_BRIEF" >&2
    exit 1
  fi
fi

delivery_rigor_rank() {  # <mode> -> 3 (most rigor) .. 1 (least); 0 = not a task mode
  case "$1" in
    no-mistakes) echo 3 ;;
    direct-PR) echo 2 ;;
    local-only) echo 1 ;;
    *) echo 0 ;;
  esac
}

# Resolve the durable repository key once. The firstmate code repository may be
# entered through any of its linked worktrees, so basename alone is insufficient
# for that one shared common Git directory.
PROJ_NAME=$(basename "$PROJ_ABS")
DELIVERY_PROJECT=$PROJ_NAME
DELIVERY_POLICY_VALIDATED=0
if [ "$KIND" != secondmate ] && [ "$DELIVERY_POLICY_PRESENT" -eq 1 ]; then
  FM_COMMON=$(git -C "$FM_ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
  PROJ_COMMON=$(git -C "$PROJ_ABS" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
  if [ -n "$FM_COMMON" ] && [ "$FM_COMMON" = "$PROJ_COMMON" ]; then
    DELIVERY_PROJECT=firstmate
  fi
  if [ "${FM_GATE_REFUSE_BYPASS:-0}" != 1 ]; then
    FM_HOME="$FM_HOME" FM_ROOT_OVERRIDE="$FM_ROOT" FM_CONFIG_OVERRIDE="$CONFIG" \
      "$FM_ROOT/bin/fm-delivery-guard.sh" arm-refuse "$DELIVERY_PROJECT" "$PROJ_ABS" >/dev/null || {
        echo "error: repository delivery guard could not fail-close $ID before endpoint creation" >&2
        exit 1
      }
    # This home has an explicit repository policy, so validate it for every new
    # worker, including scouts and local-only tasks. That makes the accepted
    # captain fork and primary default jointly constrain the worktree baseline;
    # neither an upstream origin nor a stale mirror may hide accepted local work.
    if ! FM_HOME="$FM_HOME" FM_ROOT_OVERRIDE="$FM_ROOT" FM_CONFIG_OVERRIDE="$CONFIG" \
      "$FM_ROOT/bin/fm-delivery-guard.sh" validate; then
      echo "error: repository delivery policy is invalid; refusing $ID before endpoint creation" >&2
      exit 1
    fi
    if jq -e --arg project "$DELIVERY_PROJECT" \
      '.repositories | has($project)' "$CONFIG/repository-policy.json" >/dev/null 2>&1; then
      FM_HOME="$FM_HOME" FM_ROOT_OVERRIDE="$FM_ROOT" FM_CONFIG_OVERRIDE="$CONFIG" \
        "$FM_ROOT/bin/fm-delivery-guard.sh" arm "$DELIVERY_PROJECT" "$PROJ_ABS" >/dev/null || {
          echo "error: repository delivery guard refused $ID before endpoint creation" >&2
          exit 1
        }
      DELIVERY_POLICY_VALIDATED=1
    fi
  fi
fi

# Brief/spawn delivery agreement, checked before any endpoint exists.
# fm-brief.sh records a ship brief's mode as a fixed "Delivery contract: mode=<mode>"
# line. A spawn that disagrees would launch a worker whose instructions and whose
# recorded task delivery differ, which is the exact drift this contract prevents.
if [ "$KIND" = ship ]; then
  BRIEF_MODE=$(sed -n 's/^Delivery contract: mode=\([^ ]*\).*$/\1/p' "$BRIEF" | head -n 1)
  if [ -z "$BRIEF_MODE" ]; then
    echo "warning: $BRIEF records no delivery contract line (scaffolded before ship briefs recorded one); launching on the explicit --mode $MODE - confirm its definition of done matches" >&2
  elif [ "$BRIEF_MODE" != "$MODE" ]; then
    echo "error: delivery mismatch for $ID: the brief says mode=$BRIEF_MODE but this spawn passed --mode $MODE; correct the flag or re-scaffold the brief so the worker's instructions and the task record agree" >&2
    exit 1
  fi
  # The registry holds the captain's standing posture, so dropping below it is
  # allowed (a current explicit captain instruction wins) but never silent. An
  # unregistered project resolves to the same no-mistakes standing default, which
  # is why the notice names the standing posture rather than the registry line. A
  # conditional policy is excluded: both of its legs are legitimate classifications.
  STANDING_MODE=$("$FM_ROOT/bin/fm-project-mode.sh" --raw "$PROJ_NAME" 2>/dev/null | cut -d' ' -f1) || STANDING_MODE=
  if [ -n "$STANDING_MODE" ] && [ "$STANDING_MODE" != no-mistakes-prod-only ] \
     && [ "$(delivery_rigor_rank "$MODE")" -lt "$(delivery_rigor_rank "$STANDING_MODE")" ]; then
    echo "notice: $ID ships mode=$MODE while the standing posture for $PROJ_NAME is $STANDING_MODE - less rigor than the captain's standing posture; proceed only on a current explicit captain instruction or an intake judgment you can state" >&2
  fi
  # A PR-based ship in a configured home needs its own policy entry. The block
  # above already armed and validated one when the policy covers this project,
  # so reaching here means it does not, and arm refuses rather than delivering
  # to whatever repository the clone's remotes happen to name.
  if [ "$MODE" != local-only ] && [ "$DELIVERY_POLICY_PRESENT" -eq 1 ] \
     && [ "$DELIVERY_POLICY_VALIDATED" -ne 1 ] \
     && [ "${FM_GATE_REFUSE_BYPASS:-0}" != 1 ]; then
    FM_HOME="$FM_HOME" FM_ROOT_OVERRIDE="$FM_ROOT" FM_CONFIG_OVERRIDE="$CONFIG" \
      "$FM_ROOT/bin/fm-delivery-guard.sh" arm "$DELIVERY_PROJECT" "$PROJ_ABS" || {
        echo "error: repository delivery guard refused $ID before endpoint creation" >&2
        exit 1
      }
    DELIVERY_POLICY_VALIDATED=1
  fi
fi

BRIEF_DIR_REAL=$(cd "$(dirname "$BRIEF")" && pwd -P)
BRIEF_REAL="$BRIEF_DIR_REAL/$(basename "$BRIEF")"

# PROJ_ABS can still carry a symlinked path component (e.g. macOS's /tmp ->
# /private/tmp) when it came from the ship/scout branch's logical `pwd` above.
# Every backend's own current-path read (tmux's pane_current_path, herdr's
# foreground_cwd, zellij/cmux's active pwd probe against the live shell) can
# report the OS-level, physically-resolved cwd, so comparing it against a
# still-symlinked PROJ_ABS can misfire both ways: false-negative (the poll
# below never notices the pane left the project) or false-positive (the
# isolation guard refuses a spawn that never actually tangled). Canonicalize
# once here so every downstream comparison uses the same physical form
# (docs/herdr-backend.md "Known gaps").
PROJ_ABS_REAL=$(cd "$PROJ_ABS" 2>/dev/null && pwd -P) || PROJ_ABS_REAL="$PROJ_ABS"

real_path_or_raw() {  # <path>
  local path=$1 real
  if real=$(cd "$path" 2>/dev/null && pwd -P); then
    printf '%s\n' "$real"
  else
    printf '%s\n' "$path"
  fi
}

# Session-provider container-ensure + task creation. tmux stays exactly as P1
# left it (same session-name / new-window sequence, see bin/backends/tmux.sh);
# a herdr spawn goes through the version-gated, workspace-per-HOME,
# tab-per-task sequence in bin/backends/herdr.sh instead (D4/D5 as refined by
# docs/herdr-backend.md's "workspace-per-home" pass, AGENTS.md task
# herdr-sm-spaces-k4). Both branches converge on the same $T ("target") string
# that every downstream operation (send/capture/kill) already treats as opaque
# per-backend routing (fm_backend_resolve_selector).

# True when <path> is an isolated worktree of the spawning project: a real
# directory that is its own worktree root, is not the spawning project itself,
# and does not share the project repository's common git dir. SPAWN_WT_TOP is
# left holding the worktree root the check read, and SPAWN_WT_REASON a short
# phrase naming why a rejected path failed, both for the refusal messages.
#
# The worktree-discovery poll below reads this same predicate, so it can never
# adopt a path the guard would then refuse. That matters because a pane's cwd
# read is a snapshot of whatever process is in the foreground: while `treehouse
# get` is still fetching and checking a slot out, it reports the REPOSITORY's
# primary checkout as its own cwd. That path differs from a linked spawning
# project, so a poll comparing only against the project accepted it, and the
# guard then refused a launch whose slot treehouse went on to create normally.
# A read like that is a transient, not a destination: the poll keeps waiting.
SPAWN_WT_TOP=
SPAWN_WT_REASON=
spawn_worktree_isolated() {  # <path>
  local path=$1 wt_real wt_top_real wt_git_dir proj_common
  SPAWN_WT_TOP=
  SPAWN_WT_REASON=
  wt_real=
  if ! wt_real=$(cd "$path" 2>/dev/null && pwd -P); then
    wt_real=
  fi
  if [ -z "$wt_real" ]; then
    SPAWN_WT_REASON="it is not a readable directory"
    return 1
  fi
  SPAWN_WT_TOP=$(git -C "$path" rev-parse --show-toplevel 2>/dev/null || true)
  # A path in no repository leaves the toplevel empty, and that empty value must
  # never reach `cd`: bash before 5.3 accepts `cd ""` as a successful no-op, so
  # it would resolve to fm-spawn's OWN cwd and report the path as a subdirectory
  # of whatever checkout firstmate happens to be running from.
  wt_top_real=
  if [ -n "$SPAWN_WT_TOP" ] && ! wt_top_real=$(cd "$SPAWN_WT_TOP" 2>/dev/null && pwd -P); then
    wt_top_real=
  fi
  if [ -z "$wt_top_real" ]; then
    SPAWN_WT_REASON="it is not inside a git worktree"
    return 1
  fi
  if [ "$wt_real" != "$wt_top_real" ]; then
    SPAWN_WT_REASON="it is a subdirectory of worktree root '$wt_top_real', not a worktree root"
    return 1
  fi
  if [ "$wt_real" = "$PROJ_ABS_REAL" ]; then
    SPAWN_WT_REASON="it is the spawning project itself"
    return 1
  fi
  # The primary checkout uses the repository's common git dir as its own git
  # dir. A linked spawning home has a different top-level, but the same common
  # dir, so comparing only the two working directories cannot protect primary.
  wt_git_dir=$(git -C "$path" rev-parse --absolute-git-dir 2>/dev/null) \
    && wt_git_dir=$(cd "$wt_git_dir" 2>/dev/null && pwd -P) || wt_git_dir=
  proj_common=$(git -C "$PROJ_ABS" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) \
    && proj_common=$(cd "$proj_common" 2>/dev/null && pwd -P) || proj_common=
  if [ -z "$wt_git_dir" ] || [ -z "$proj_common" ]; then
    SPAWN_WT_REASON="its git directory could not be resolved"
    return 1
  fi
  if [ "$wt_git_dir" = "$proj_common" ]; then
    SPAWN_WT_REASON="it is the repository's primary checkout (its git dir is the spawning project's common git dir)"
    return 1
  fi
  return 0
}

validate_spawn_worktree() {  # <source> <inspect-target>
  local source=$1 inspect_target=$2
  if ! spawn_worktree_isolated "$WT"; then
    echo "error: $source did not yield an isolated worktree (resolved '$WT'; worktree root '${SPAWN_WT_TOP:-none}'; spawning project '$PROJ_ABS'); refusing to launch to avoid tangling the primary checkout. Inspect target $inspect_target" >&2
    exit 1
  fi
}

# A pooled slot whose only deviation is a submodule gitlink is stale, not dirty:
# an earlier refresh moved the superproject and left the submodule checkout on
# the pin the previous base recorded. The refusal still stands and this gate
# never touches the slot; it only names the cause, because "is not clean" while
# the operator's own `git status` reads clean gives neither a cause nor a remedy.
# A pin is only reported as stale when the commit the slot holds is already
# contained in one of the submodule's remotes. Anything that cannot be proven
# contained - an unpushed commit, a submodule with no remote, a git error - falls
# through to the conservative uncommitted-work refusal, as does any entry that is
# not exactly a clean submodule sitting on a different pin. The diagnosis is
# buffered and only emitted once every entry qualifies, so it can never
# contradict the verdict.
#
# No remedy command is printed, deliberately. That containment check reads local
# refs only and never fetches, because this gate has to stay usable offline. A
# remote-tracking ref that has gone stale - its upstream branch deleted or
# force-pushed, and never pruned - therefore still reads as containment, so a
# commit that is really unpushed can look contained. Naming the submodule and both
# pins is what the operator actually needs; printing a checkout command on a
# judgement that can be fooled could cost them that commit, so the remedy is left
# to the operator, who can see the whole picture.
describe_stale_submodule_pins() {  # <worktree> <status>
  local worktree=$1 status=$2 line path want have unpushed lines=
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case $line in ' M '*) path=${line#' M '} ;; *) return 1 ;; esac
    [ "$(git -C "$worktree" ls-files --stage -- "$path" 2>/dev/null | cut -c1-6)" = 160000 ] || return 1
    [ -z "$(git -C "$worktree/$path" status --porcelain 2>/dev/null)" ] || return 1
    want=$(git -C "$worktree" rev-parse --verify --quiet "HEAD:$path" 2>/dev/null) || return 1
    have=$(git -C "$worktree/$path" rev-parse --verify --quiet HEAD 2>/dev/null) || return 1
    [ "$want" != "$have" ] || return 1
    unpushed=$(git -C "$worktree/$path" log --format=%H --max-count=1 "$have" --not --remotes -- 2>/dev/null) || return 1
    [ -z "$unpushed" ] || return 1
    lines+="error: submodule '$path' is checked out at $have, but this base records $want"$'\n'
  done <<EOF
$status
EOF
  [ -n "$lines" ] || return 1
  printf '%s' "$lines" >&2
}

spawn_worktree_has_origin_config() {  # <worktree>
  # Resolved remote.origin.* variables cover Git's effective include/includeIf chain; raw headers are also detected in the worktree config and any included file Git names through another variable. Git cannot enumerate a variable-less included file, so an empty origin section that is its only content remains indistinguishable from absence and intentionally proceeds rather than reimplementing Git's config parser.
  local worktree=$1 config origin key seen=$'\n'
  git -C "$worktree" config --get-regexp '^remote\.origin\.' >/dev/null 2>&1 && return 0
  while IFS=$'\t' read -r origin key; do
    case $origin in file:*) config=${origin#file:} ;; *) continue ;; esac
    [ -f "$config" ] || continue
    case $seen in *$'\n'"$config"$'\n'*) continue ;; esac
    seen+="$config"$'\n'
    awk '/^[[:space:]]*\[[[:space:]]*[Rr][Ee][Mm][Oo][Tt][Ee][[:space:]]+"origin"[[:space:]]*\][[:space:]]*([#;].*)?$/ || /^[[:space:]]*\[[[:space:]]*[Rr][Ee][Mm][Oo][Tt][Ee]\.origin[[:space:]]*\][[:space:]]*([#;].*)?$/ { found=1 } END { exit !found }' "$config" && return 0
  done < <(git -C "$worktree" config --list --show-origin 2>/dev/null || true)
  return 1
}

freshen_spawn_worktree_base() {  # <worktree>
  local worktree=$1 default target expected actual status
  if [ "$DELIVERY_POLICY_VALIDATED" -eq 1 ]; then
    FM_HOME="$FM_HOME" FM_ROOT_OVERRIDE="$FM_ROOT" FM_CONFIG_OVERRIDE="$CONFIG" \
      "$FM_ROOT/bin/fm-upstream-sync.sh" baseline "$DELIVERY_PROJECT" "$worktree" "$PROJ_ABS"
    return $?
  fi
  status=$(git -C "$worktree" -c core.quotePath=false status --porcelain) || {
    echo "error: could not inspect pooled worktree '$worktree' before refreshing its base" >&2
    return 1
  }
  if [ -n "$status" ]; then
    if describe_stale_submodule_pins "$worktree" "$status"; then
      echo "error: pooled worktree '$worktree' has a stale submodule checkout, not uncommitted work; refusing to launch and leaving it untouched" >&2
    else
      echo "error: pooled worktree '$worktree' is not clean; refusing to discard uncommitted work while refreshing its base" >&2
    fi
    return 1
  fi
  if ! spawn_worktree_has_origin_config "$worktree"; then
    return 0
  fi
  if ! git -C "$worktree" fetch --quiet origin; then
    echo "error: could not fetch origin for pooled worktree '$worktree'; refusing to launch from a potentially stale base" >&2
    return 1
  fi
  if ! git -C "$worktree" remote set-head origin --auto >/dev/null 2>&1; then
    echo "error: could not resolve origin's current default branch for pooled worktree '$worktree'; refusing to launch from a potentially stale base" >&2
    return 1
  fi
  default=$(default_branch "$worktree") || {
    echo "error: could not determine origin's default branch for pooled worktree '$worktree'; refusing to launch from a potentially stale base" >&2
    return 1
  }
  target="origin/$default"
  if ! git -C "$worktree" fetch --quiet origin "+refs/heads/$default:refs/remotes/origin/$default"; then
    echo "error: could not fetch '$target' for pooled worktree '$worktree'; refusing to launch from a potentially stale base" >&2
    return 1
  fi
  expected=$(git -C "$worktree" rev-parse --verify --quiet "$target^{commit}" 2>/dev/null) || {
    echo "error: '$target' is not a commit for pooled worktree '$worktree'; refusing to launch from a potentially stale base" >&2
    return 1
  }
  if ! git -C "$worktree" reset --hard "$target" >/dev/null; then
    echo "error: could not reset pooled worktree '$worktree' to '$target'; refusing to launch from a potentially stale base" >&2
    return 1
  fi
  actual=$(git -C "$worktree" rev-parse --verify --quiet HEAD 2>/dev/null || true)
  if [ "$actual" != "$expected" ]; then
    echo "error: pooled worktree '$worktree' is at '${actual:-unknown}', not current '$target' ('$expected'); refusing to launch" >&2
    return 1
  fi
}

herdr_projection_meta_field_exact() {  # <meta> <key>
  local meta=$1 key=$2 count
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  count=$(grep -c "^${key}=" "$meta" 2>/dev/null || true)
  [ "$count" = 1 ] || return 1
  grep "^${key}=" "$meta" 2>/dev/null | cut -d= -f2-
}

# A stale presentation journal never grants launch authority.
# Under the session lock, authoritative metadata must identify one positively
# dead or agent-free endpoint before token inspection may allow flat fallback.
# Exact Herdr fields are retained for the narrower version 2 reclaim path.
herdr_projection_existing_meta_allows_flat() {  # <meta>
  local meta=$1 old_backend old_target old_session old_pane old_state target_session target_pane identity
  HERDR_RECOVERY_BACKEND=""
  HERDR_RECOVERY_WORKSPACE_ID=""
  HERDR_RECOVERY_TAB_ID=""
  HERDR_RECOVERY_PANE_ID=""
  HERDR_RECOVERY_TERMINAL_ID=""
  old_backend=$(fm_backend_of_meta "$meta")
  old_target=$(fm_backend_target_of_meta "$meta")
  [ -n "$old_target" ] || {
    echo "error: existing metadata for $ID has no endpoint; refusing duplicate launch while its herdr presentation journal is quarantined" >&2
    return 1
  }
  HERDR_RECOVERY_BACKEND=$old_backend
  if [ "$old_backend" = herdr ]; then
    fm_backend_herdr_parse_target "$old_target" || {
      echo "error: existing herdr endpoint for $ID is malformed; refusing duplicate launch" >&2
      return 1
    }
    target_session=$FM_BACKEND_HERDR_SESSION
    target_pane=$FM_BACKEND_HERDR_PANE
    old_session=$(herdr_projection_meta_field_exact "$meta" herdr_session) || {
      echo "error: existing herdr metadata for $ID has an ambiguous session; refusing duplicate launch" >&2
      return 1
    }
    HERDR_RECOVERY_WORKSPACE_ID=$(herdr_projection_meta_field_exact "$meta" herdr_workspace_id) || {
      echo "error: existing herdr metadata for $ID has an ambiguous workspace; refusing duplicate launch" >&2
      return 1
    }
    HERDR_RECOVERY_TAB_ID=$(herdr_projection_meta_field_exact "$meta" herdr_tab_id) || {
      echo "error: existing herdr metadata for $ID has an ambiguous tab; refusing duplicate launch" >&2
      return 1
    }
    old_pane=$(herdr_projection_meta_field_exact "$meta" herdr_pane_id) || {
      echo "error: existing herdr metadata for $ID has an ambiguous pane; refusing duplicate launch" >&2
      return 1
    }
    [ "$target_session" = "$old_session" ] && [ "$target_pane" = "$old_pane" ] || {
      echo "error: existing herdr metadata for $ID has inconsistent endpoint identities; refusing duplicate launch" >&2
      return 1
    }
    HERDR_RECOVERY_PANE_ID=$old_pane
    fm_backend_herdr_server_ensure "$old_session" || {
      echo "error: existing herdr endpoint for $ID could not be inspected; refusing duplicate launch" >&2
      return 1
    }
    identity=$(FM_BACKEND_HERDR_ENDPOINT_META="$meta" fm_backend_herdr_task_identity_state "$old_target")
    case "$identity" in
      match) HERDR_RECOVERY_TERMINAL_ID=$(fm_backend_meta_exact_value "$meta" herdr_terminal_id) || return 1 ;;
      missing)
        HERDR_RECOVERY_BACKEND=""
        return 0
        ;;
      mismatch)
        echo "error: existing Herdr worker $ID has no matching terminal; use --relaunch to keep its recorded worktree" >&2
        return 1
        ;;
      *)
        echo "error: existing Herdr endpoint identity for $ID is unreadable; preserving the current task record" >&2
        return 1
        ;;
    esac
    old_state=$(fm_backend_herdr_pane_agent_state "$old_session" "$old_pane")
    case "$old_state" in
      # A stale registration over a shell-only pane is agent-free for RECOVERY
      # (--relaunch reuses the pane, issue #4115), but the duplicate-launch
      # corridor keeps refusing it like every other non-husk state, so a fresh
      # spawn is refused here consistently with the reclaim and presentation
      # gates downstream.
      dead|no-agent) return 0 ;;
      live|stale-agent|unknown)
        echo "error: existing herdr endpoint for $ID is $old_state; refusing duplicate launch" >&2
        return 1
        ;;
    esac
  fi
  old_state=$(fm_backend_agent_alive "$old_backend" "$old_target")
  case "$old_state" in
    dead) return 0 ;;
    alive|unknown)
      echo "error: existing $old_backend endpoint for $ID is $old_state; refusing duplicate launch" >&2
      return 1
      ;;
  esac
}

# Backlog preflight (bin/fm-backlog-transition-lib.sh). This spawn is about to
# become the sole owner of the row's In-flight transition, so prove the row is
# transitionable BEFORE any endpoint, worktree, or record exists: a refusal here
# costs nothing to unwind, while the same refusal after publication would strand
# a live pane. The authoritative mutation still runs under the meta lock below.
BACKLOG_TRANSITION=0
BACKLOG_ROW_STATE=
if fm_backlog_transition_applies "$CONFIG" "$DATA" "$KIND"; then
  BACKLOG_TRANSITION=1
  if fm_backlog_row_probe "$DATA" "$ID"; then
    BACKLOG_ROW_STATE=$FM_BACKLOG_ROW_STATE
  elif [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
    echo "error: task $ID has no backlog item in this home, so dispatching it would leave a worker no record owns; add it first (bin/fm-tasks-axi.sh add $ID '<title>' --kind $KIND) and re-run" >&2
    exit 1
  else
    echo "error: task $ID's backlog item could not be read before dispatch ($FM_BACKLOG_ROW_ERROR)" >&2
    exit 1
  fi
  if ! fm_backlog_row_dispatchable "$BACKLOG_ROW_STATE"; then
    echo "error: this home's backlog item $ID is not dispatchable in state $BACKLOG_ROW_STATE; refusing before creating its endpoint or local copy" >&2
    exit 1
  fi
else
  BACKLOG_GATE_STATUS=$?
  if [ "$BACKLOG_GATE_STATUS" -eq 2 ]; then
    echo "error: task $ID cannot be dispatched because its backlog data directory is inaccessible: $DATA ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    exit 1
  fi
fi

if [ "$SPAWN_META_LOCK_HELD" != 1 ]; then
  SPAWN_META_LOCK=$(fm_meta_lock_path "$STATE/$ID.meta") || exit 1
  fm_lock_acquire_wait "$SPAWN_META_LOCK"
  SPAWN_META_LOCK_HELD=1
fi
if [ -e "$STATE/$ID.backlog-close" ] || [ -L "$STATE/$ID.backlog-close" ]; then
  echo "error: task $ID has a pending authoritative backlog close at $STATE/$ID.backlog-close; finish or repair that close before dispatching a new worker" >&2
  exit 1
fi

if [ "$HARNESS" = codex ] && [ "$RAW_LAUNCH" -eq 0 ]; then
  codex_tier_result=
  codex_launch_env_overrides=(
    OPENAI_API_KEY CODEX_API_KEY CODEX_ACCESS_TOKEN OPENAI_BASE_URL
    OPENAI_FEDERATION_RULE_ID OPENAI_IDENTITY_TOKEN_FILE OPENAI_IDENTITY_TOKEN_SOURCE
    OPENAI_SPIFFE_AUDIENCE OPENAI_SPIFFE_ID SPIFFE_ENDPOINT_SOCKET OPENAI_WORKLOAD_IDENTITY_CONTEXT
  )
  codex_tier_file="$CONFIG/codex-service-tier"
  codex_tier_secondmate=0
  codex_tier_home=${HOME:+$HOME/.codex}
  if [ "$KIND" = secondmate ]; then
    codex_tier_secondmate=1
    codex_tier_file="$PROJ_ABS/config/codex-service-tier"
  elif [ -e "$FM_HOME/$SUB_HOME_MARKER" ] || [ -L "$FM_HOME/$SUB_HOME_MARKER" ]; then
    codex_tier_secondmate=1
    codex_tier_file="$FM_HOME/config/codex-service-tier"
  fi
  [[ "$codex_tier_file" = /* ]] || codex_tier_file="$PWD/$codex_tier_file"
  if [ "$(fm_config_source_present "$codex_tier_file" 2>/dev/null)" != 0 ]; then
    codex_tier_allowlisted_env=
    for codex_env_name in CODEX_HOME "${codex_launch_env_overrides[@]}"; do
      if [[ $'\n'"$LAUNCH_ENV_NAMES"$'\n' == *$'\n'"$codex_env_name"$'\n'* ]]; then
        codex_tier_allowlisted_env=$codex_env_name
        break
      fi
    done
    if [ "$codex_tier_secondmate" = 1 ]; then
      codex_tier_result='the rollout is primary-home only'
    elif [ -n "$codex_tier_allowlisted_env" ]; then
      codex_tier_result="$codex_tier_allowlisted_env is retained by the launch environment allowlist"
    elif [ "${CODEX_HOME-$codex_tier_home}" != "$codex_tier_home" ]; then
      codex_tier_result='Fast requires the default Codex home'
    elif codex_tier_bin=$(resolve_spawn_executable codex); then
      codex_tier_result=$(
        cd -- "$PROJ_ABS" || exit 1
        CODEX_HOME="$codex_tier_home" "$SCRIPT_DIR/fm-codex-tier-launch.sh" \
          "$codex_tier_file" "$STATE" "$MODEL" "$codex_tier_bin"
      ) || codex_tier_result='Codex preflight failed'
    else
      codex_tier_result='Codex preflight failed'
    fi
  fi
fi

W="fm-$ID"
if [ "$RELAUNCH" -eq 1 ]; then
  # A secondmate's home already resolved WT above through the same validation a
  # fresh secondmate spawn uses; every other kind takes the recorded worktree.
  [ "$KIND" = secondmate ] || WT=$RELAUNCH_WT
fi
if [ "$RELAUNCH" -eq 1 ] && [ "$RELAUNCH_RECREATE" -eq 0 ]; then
  # Adopt the recorded endpoint instead of creating one. This is what keeps a
  # relaunch a REPLACEMENT rather than a second copy of the task: no new
  # terminal, no second worktree, and every uncommitted change left exactly
  # where the previous agent left it.
  T=$RELAUNCH_TARGET
  WT_TARGET=$T
  SES=${T%%:*}
elif [ "$RELAUNCH" -eq 1 ] && [ "$RELAUNCH_RECREATE" -eq 1 ]; then
  # The recorded pane is authoritatively gone. Recreate an endpoint in the
  # recorded worktree rather than adopting a missing target, so closing a pane
  # is not a one-way door.
  case "$BACKEND" in
    tmux)
      SES=$(fm_backend_tmux_container_ensure) || exit 1
      T="$SES:$W"
      WID=$(fm_backend_tmux_create_task "$SES" "$W" "$WT") || exit 1
      WT_TARGET="$WID"
      ;;
    herdr)
      HERDR_LABEL_HOME=$FM_HOME
      HERDR_LAUNCHER_RELATIONSHIP="launcher-home"
      if [ "$KIND" = secondmate ]; then
        HERDR_LABEL_HOME=$PROJ_ABS
        HERDR_LAUNCHER_RELATIONSHIP="other-home"
      fi
      HERDR_CONTAINER_RAW=$(FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_container_ensure "$PROJ_ABS" "$HERDR_LAUNCHER_RELATIONSHIP") || exit 1
      CONTAINER=${HERDR_CONTAINER_RAW%%$'\t'*}
      HERDR_SEEDED_DEFAULT_TAB_ID=${HERDR_CONTAINER_RAW#*$'\t'}
      HERDR_SES=${CONTAINER%%:*}
      HERDR_WORKSPACE_ID=${CONTAINER#*:}
      HERDR_TASK_IDS=$(FM_STATE_OVERRIDE="$STATE" FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_create_task "$CONTAINER" "$W" "$WT" \
        "$HERDR_SEEDED_DEFAULT_TAB_ID" bound) || exit 1
      read -r HERDR_TAB_ID HERDR_PANE_ID HERDR_TERMINAL_ID <<EOF
$HERDR_TASK_IDS
EOF
      T="$HERDR_SES:$HERDR_PANE_ID"
      if [ -z "$HERDR_TAB_ID" ] || [ -z "$HERDR_PANE_ID" ]; then
        echo "error: herdr did not return a tab/pane id for $W" >&2
        exit 1
      fi
      ;;
    *)
      echo "error: backend '$BACKEND' cannot recreate a missing endpoint; refusing relaunch" >&2
      exit 1
      ;;
  esac
else
case "$BACKEND" in
  tmux)
    SES=$(fm_backend_tmux_container_ensure "$SES") || exit 1
    T="$SES:$W"
    # #134 robustness (tmux): fm_backend_tmux_create_task captures a stable window
    # id and pins the window name (automatic-rename/allow-rename off) so a captain's
    # non-default tmux config cannot rename the window away from fm-<id> once
    # treehouse cd's into the worktree. WT_TARGET carries that stable id for the
    # rename-critical worktree-detection steps below; the persisted window= handle
    # stays $T (the name form), which is safe now that rename is disabled.
    WID=$(fm_backend_tmux_create_task "$SES" "$W" "$PROJ_ABS") || exit 1
    WT_TARGET="$WID"
    ;;
  herdr)
    # fm_backend_herdr_workspace_label resolves the target workspace from
    # FM_HOME. For every KIND except secondmate, this process's own FM_HOME is
    # already the right home (the primary spawning its own crewmate/scout, or
    # a secondmate spawning ITS OWN crewmate/scout from its own process's
    # FM_HOME - the latter needs no glue at all). A --secondmate spawn is the
    # one case that does: it is the PRIMARY's own fm-spawn.sh process
    # launching a DIFFERENT home (PROJ_ABS, already validated above as the
    # secondmate's home), so FM_HOME here still names the primary. Shadow it
    # to PROJ_ABS for just these two calls (bash restores it automatically
    # after each prefixed simple-command call) so the secondmate's tab lands
    # in the secondmate's own workspace, not the primary's "firstmate" one.
    #
    # Placement, separately from labeling: a crewmate/scout belongs in the
    # EXACT herdr workspace this launching process is itself running in, which
    # only its own herdr pane identity can name (a same-labeled sibling
    # workspace must never be adopted). A --secondmate launch is the exception -
    # it stands up a DIFFERENT home's own workspace by design - so it asks for
    # the per-home container instead of inheriting this launcher's.
    HERDR_LABEL_HOME=$FM_HOME
    HERDR_LAUNCHER_RELATIONSHIP="launcher-home"
    if [ "$KIND" = secondmate ]; then
      HERDR_LABEL_HOME=$PROJ_ABS
      HERDR_LAUNCHER_RELATIONSHIP="other-home"
    fi
    HERDR_PRESENTATION_JOURNAL=$(fm_backend_herdr_projection_journal_path "$STATE" "$ID")
    HERDR_PROJECTED=0
    if [ "$KIND" != secondmate ] && fm_backend_herdr_presentation_enabled "$CONFIG" "$STATE"; then
      HERDR_SES=$(fm_backend_herdr_session) || exit 1
      HERDR_PARENT_LABEL=$(FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_workspace_label)
      if [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; then
        fm_backend_herdr_server_ensure "$HERDR_SES" || {
          echo "error: herdr presentation recovery could not ensure its exact named session" >&2
          exit 1
        }
        spawn_herdr_presentation_order_lock_acquire "$HERDR_SES" || {
          echo "error: herdr presentation recovery could not acquire its session lock; refusing a concurrent resume" >&2
          exit 1
        }
        if [ -e "$STATE/$ID.meta" ] || [ -L "$STATE/$ID.meta" ]; then
          herdr_projection_existing_meta_allows_flat "$STATE/$ID.meta" || exit 1
        fi
        fm_backend_herdr_projection_recovery_allows_flat \
          "$HERDR_SES" "$HERDR_PRESENTATION_JOURNAL" "$ID" || exit 1
        if [ "${HERDR_RECOVERY_BACKEND:-}" = herdr ]; then
          set +e
          FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_projection_reclaim_task \
            "$HERDR_SES" "$HERDR_PRESENTATION_JOURNAL" "$ID" "$HERDR_LABEL_HOME" \
            "$HERDR_RECOVERY_WORKSPACE_ID" "$HERDR_RECOVERY_TAB_ID" "$HERDR_RECOVERY_PANE_ID" \
            "$HERDR_PARENT_LABEL" "$W" "$PROJ_ABS" "$HERDR_RECOVERY_TERMINAL_ID"
          HERDR_RECLAIM_STATUS=$?
          set -e
          case "$HERDR_RECLAIM_STATUS" in
            0)
              HERDR_PROJECTED=1
              HERDR_WORKSPACE_ID=$HERDR_RECOVERY_WORKSPACE_ID
              HERDR_SEEDED_DEFAULT_TAB_ID=""
              HERDR_TAB_ID=$FM_BACKEND_HERDR_PROJECTION_TAB_ID
              HERDR_PANE_ID=$FM_BACKEND_HERDR_PROJECTION_PANE_ID
              HERDR_TERMINAL_ID=$FM_BACKEND_HERDR_PROJECTION_TERMINAL_ID
              HERDR_PROJECTION_ABORT_CLEANUP=1
              HERDR_PROJECTION_ABORT_SESSION=$HERDR_SES
              HERDR_PROJECTION_ABORT_TASK_PANE=$HERDR_PANE_ID
              HERDR_PROJECTION_ABORT_SEEDED_PANE=""
              ;;
            2)
              spawn_herdr_presentation_order_lock_release
              ;;
            *) exit 1 ;;
          esac
        else
          spawn_herdr_presentation_order_lock_release
        fi
      elif [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ]; then
        # Session lock path resolution and exact parent binding both need a
        # live named-session socket before journal publication.
        if ! fm_backend_herdr_server_ensure "$HERDR_SES"; then
          echo "warning: herdr presentation could not ensure its session server; using the ordinary flat layout without projection" >&2
        elif [ "${FM_BACKEND_HERDR_PRESENTATION_PREFERENCE:-default}" = default ] \
          && ! fm_backend_herdr_presentation_default_supported "$STATE" "$HERDR_SES"; then
          :
        elif spawn_herdr_presentation_order_lock_acquire "$HERDR_SES"; then
          # The projected child is placed and bound UNDER this launcher's exact
          # parent workspace. Its own herdr pane identity names that workspace
          # directly; the label lookup is only the fallback for a launcher with
          # no herdr ancestry at all. A claimed-but-broken identity refuses here
          # rather than projecting under a guessed parent.
          set +e
          fm_backend_herdr_launcher_identity "$HERDR_SES"
          HERDR_LAUNCHER_STATUS=$?
          set -e
          case "$HERDR_LAUNCHER_STATUS" in
            0) HERDR_PARENT_WORKSPACE_ID=$FM_BACKEND_HERDR_LAUNCHER_WORKSPACE_ID ;;
            2) HERDR_PARENT_WORKSPACE_ID=$(fm_backend_herdr_projection_parent_workspace_exact \
                 "$HERDR_SES" "$HERDR_PARENT_LABEL" 2>/dev/null || true) ;;
            *) spawn_herdr_presentation_order_lock_release; exit 1 ;;
          esac
          if [ -z "$HERDR_PARENT_WORKSPACE_ID" ]; then
            echo "warning: herdr presentation parent is absent or ambiguous; using the ordinary flat layout without projection" >&2
            spawn_herdr_presentation_order_lock_release
          else
            HERDR_PROJECTION_ID=$(fm_backend_herdr_projection_journal_create "$STATE" "$ID") || exit 1
            HERDR_PROJECTION_LABEL=$(fm_backend_herdr_projection_workspace_label "$ID" "$HERDR_PROJECTION_ID")
            if ! FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_projection_create_task \
              "$PROJ_ABS" "$HERDR_PROJECTION_LABEL" "$W"; then
              if [ "${FM_BACKEND_HERDR_PROJECTION_CLEANUP_SAFE:-0}" = 1 ]; then
                HERDR_PROJECTION_ABORT_CLEANUP=1
                HERDR_PROJECTION_ABORT_SESSION=$FM_BACKEND_HERDR_PROJECTION_SESSION
                HERDR_PROJECTION_ABORT_TASK_PANE=$FM_BACKEND_HERDR_PROJECTION_PANE_ID
                HERDR_PROJECTION_ABORT_SEEDED_PANE=$FM_BACKEND_HERDR_PROJECTION_SEEDED_PANE_ID
              fi
              exit 1
            fi
            HERDR_PROJECTED=1
            HERDR_SES=$FM_BACKEND_HERDR_PROJECTION_SESSION
            HERDR_WORKSPACE_ID=$FM_BACKEND_HERDR_PROJECTION_WORKSPACE_ID
            HERDR_SEEDED_DEFAULT_TAB_ID=$FM_BACKEND_HERDR_PROJECTION_SEEDED_TAB_ID
            HERDR_TAB_ID=$FM_BACKEND_HERDR_PROJECTION_TAB_ID
            HERDR_PANE_ID=$FM_BACKEND_HERDR_PROJECTION_PANE_ID
            HERDR_TERMINAL_ID=$FM_BACKEND_HERDR_PROJECTION_TERMINAL_ID
            HERDR_PROJECTION_ABORT_CLEANUP=1
            HERDR_PROJECTION_ABORT_SESSION=$HERDR_SES
            HERDR_PROJECTION_ABORT_TASK_PANE=$HERDR_PANE_ID
            HERDR_PROJECTION_ABORT_SEEDED_PANE=$FM_BACKEND_HERDR_PROJECTION_SEEDED_PANE_ID
            fm_backend_herdr_projection_order_best_effort \
              "$HERDR_SES" "$HERDR_WORKSPACE_ID" "$HERDR_PARENT_LABEL" "$HERDR_PARENT_WORKSPACE_ID"
            HERDR_HOME_ID=$(fm_backend_herdr_projection_home_identity "$HERDR_LABEL_HOME" 2>/dev/null || true)
            if [ -n "$HERDR_HOME_ID" ] \
               && fm_backend_herdr_projection_live_binding_matches \
                 "$HERDR_SES" "$HERDR_PROJECTION_ID" "$HERDR_WORKSPACE_ID" \
                 "$HERDR_TAB_ID" "$HERDR_PANE_ID" "$HERDR_PARENT_WORKSPACE_ID" \
                 "$HERDR_PARENT_LABEL" "$HERDR_PROJECTION_LABEL" "$W" \
               && fm_backend_herdr_projection_journal_bind \
                 "$HERDR_PRESENTATION_JOURNAL" "$ID" "$HERDR_HOME_ID" "$HERDR_SES" \
                 "$HERDR_WORKSPACE_ID" "$HERDR_TAB_ID" "$HERDR_PANE_ID" \
                 "$HERDR_PARENT_WORKSPACE_ID" "$HERDR_PARENT_LABEL" "$HERDR_PROJECTION_LABEL" "$W"; then
              :
            else
              echo "warning: herdr presentation could not publish an exact restart binding; this task will use flat fallback after a restart" >&2
            fi
          fi
        else
          echo "warning: herdr presentation focus lock unavailable; using the ordinary flat layout without projection" >&2
        fi
      fi
    fi
    if [ "$HERDR_PROJECTED" -ne 1 ]; then
      HERDR_CONTAINER_RAW=$(FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_container_ensure "$PROJ_ABS" "$HERDR_LAUNCHER_RELATIONSHIP") || exit 1
      # fm_backend_herdr_container_ensure echoes "<session>:<workspace_id>\t<seeded_default_tab_id>"
      # (the second field empty when this call ADOPTED a pre-existing workspace
      # rather than creating a fresh one). Split on the guaranteed single tab
      # character; the seeded tab id is threaded through to create_task
      # untouched, which is the only function permitted to prune it (never
      # re-derived from labels - see docs/herdr-backend.md "Default-tab prune").
      CONTAINER=${HERDR_CONTAINER_RAW%%$'\t'*}
      HERDR_SEEDED_DEFAULT_TAB_ID=${HERDR_CONTAINER_RAW#*$'\t'}
      HERDR_SES=${CONTAINER%%:*}
      HERDR_WORKSPACE_ID=${CONTAINER#*:}
      HERDR_TASK_IDS=$(FM_STATE_OVERRIDE="$STATE" FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_create_task "$CONTAINER" "$W" "$PROJ_ABS" \
        "$HERDR_SEEDED_DEFAULT_TAB_ID" bound) || exit 1
      read -r HERDR_TAB_ID HERDR_PANE_ID HERDR_TERMINAL_ID <<EOF
$HERDR_TASK_IDS
EOF
    fi
    if [ -z "$HERDR_TAB_ID" ] || [ -z "$HERDR_PANE_ID" ]; then
      echo "error: herdr did not return a tab/pane id for $W" >&2
      exit 1
    fi
    T="$HERDR_SES:$HERDR_PANE_ID"
    ;;
  zellij)
    ZELLIJ_SES=$(fm_backend_zellij_container_ensure) || exit 1
    ZELLIJ_TASK_IDS=$(fm_backend_zellij_create_task "$ZELLIJ_SES" "$W" "$PROJ_ABS") || exit 1
    read -r ZELLIJ_TAB_ID ZELLIJ_PANE_ID <<EOF
$ZELLIJ_TASK_IDS
EOF
    if [ -z "$ZELLIJ_TAB_ID" ] || [ -z "$ZELLIJ_PANE_ID" ]; then
      echo "error: zellij did not return a tab/pane id for $W" >&2
      exit 1
    fi
    T="$ZELLIJ_SES:$ZELLIJ_PANE_ID"
    ;;
  cmux)
    fm_backend_cmux_container_ensure || exit 1
    CMUX_TASK_IDS=$(fm_backend_cmux_create_task "$W" "$PROJ_ABS") || exit 1
    read -r CMUX_WORKSPACE_ID CMUX_SURFACE_ID <<EOF
$CMUX_TASK_IDS
EOF
    if [ -z "$CMUX_WORKSPACE_ID" ] || [ -z "$CMUX_SURFACE_ID" ]; then
      echo "error: cmux did not return a workspace/surface id for $W" >&2
      exit 1
    fi
    T="$CMUX_WORKSPACE_ID:$CMUX_SURFACE_ID"
    ;;
  orca)
    set +e
    ORCA_WT_RAW=$(fm_backend_orca_worktree_create "$PROJ_ABS" "$W")
    ORCA_WT_STATUS=$?
    set -e
    if [ "$ORCA_WT_STATUS" -ne 0 ]; then
      if [ "$ORCA_WT_STATUS" -eq 2 ] && [ -n "$ORCA_WT_RAW" ]; then
        if parse_orca_worktree_result "$ORCA_WT_RAW" && [ -n "$ORCA_WORKTREE_ID" ]; then
          ORCA_ABORT_CLEANUP=1
        fi
      fi
      exit 1
    fi
    parse_orca_worktree_result "$ORCA_WT_RAW" || true
    ORCA_ABORT_CLEANUP=1
    if [ -z "$ORCA_WORKTREE_ID" ] || [ -z "$WT" ]; then
      echo "error: orca did not return a worktree id/path for $W" >&2
      exit 1
    fi
    validate_spawn_worktree "orca worktree create" "$W"
    if [ -z "$ORCA_TERMINAL" ]; then
      ORCA_TERMINAL=$(fm_backend_orca_terminal_create "$ORCA_WORKTREE_ID" "$W") || exit 1
    fi
    T="$ORCA_TERMINAL"
    ;;
esac
fi
if [ "$RELAUNCH_RECREATE" = 1 ]; then
  SPAWN_ENDPOINT_ABORT_CLEANUP=1
fi
if [ "$BACKEND" = herdr ] && { [ "$RELAUNCH" -eq 0 ] || [ "$RELAUNCH_RECREATE" -eq 1 ]; }; then
  fm_backend_herdr_terminal_id_valid "${HERDR_TERMINAL_ID:-}" || {
    echo "error: Herdr task $ID has no readable terminal identity; refusing launch" >&2
    exit 1
  }
  # Use the creation binding until the replacement record is published. This
  # also covers a new terminal that happens to reuse the old record's pane id.
  FM_BACKEND_HERDR_SPAWN_TARGET=$T
  FM_BACKEND_HERDR_SPAWN_TERMINAL=$HERDR_TERMINAL_ID
fi
if [ "$KIND" = secondmate ] && [ "$RELAUNCH" -eq 0 ]; then
  FM_INHERITABLE_CONFIG=trace-context \
    propagate_inheritable_config "$CONFIG" "$PROJ_ABS/config" \
    || echo "warning: secondmate $ID trace-context inheritance failed for $PROJ_ABS" >&2
fi
# #134 robustness: only tmux needs a worktree-detection target distinct from $T -
# its rename-safe stable window id, set as WT_TARGET=$WID in the tmux branch above.
# Every other backend addresses its pane/surface by the id already in $T, so default
# WT_TARGET to $T for them (and for any future backend) - the shared treehouse-get +
# worktree-detection steps below must never reference an unbound WT_TARGET under set -u.
: "${WT_TARGET:=$T}"
spawn_send_text_line() {  # <target> <text>
  case "$BACKEND" in
    tmux) fm_backend_tmux_send_text_line "$1" "$2" ;;
    herdr) fm_backend_herdr_send_text_line "$1" "$2" ;;
    zellij) fm_backend_zellij_send_text_line "$1" "$2" "$W" ;;
    orca) fm_backend_orca_send_text_line "$1" "$2" ;;
    cmux) fm_backend_cmux_send_text_line "$1" "$2" "$W" ;;
  esac
}
spawn_current_path() {  # <target>
  case "$BACKEND" in
    tmux) fm_backend_tmux_current_path "$1" ;;
    herdr) fm_backend_herdr_current_path "$1" ;;
    zellij) fm_backend_zellij_current_path "$1" "$W" ;;
    cmux) fm_backend_cmux_current_path "$1" "$W" ;;
  esac
}
spawn_send_literal() {  # <target> <text>
  case "$BACKEND" in
    tmux) fm_backend_tmux_send_literal "$1" "$2" ;;
    herdr) fm_backend_herdr_send_literal "$1" "$2" ;;
    zellij) fm_backend_zellij_send_literal "$1" "$2" "$W" ;;
    orca) fm_backend_orca_send_literal "$1" "$2" ;;
    cmux) fm_backend_cmux_send_literal "$1" "$2" "$W" ;;
  esac
}
spawn_send_key() {  # <target> <key>
  case "$BACKEND" in
    tmux) fm_backend_tmux_send_key "$1" "$2" ;;
    herdr) fm_backend_herdr_send_key "$1" "$2" ;;
    zellij) fm_backend_zellij_send_key "$1" "$2" "$W" ;;
    orca) fm_backend_orca_send_key "$1" "$2" ;;
    cmux) fm_backend_cmux_send_key "$1" "$2" "$W" ;;
  esac
}

kimi_capture() {
  fm_backend_capture "$BACKEND" "$T" 120 "$W" 2>/dev/null || true
}

# Kimi launch-readiness and delivery route their composer-emptiness half
# through the shared classifier (bin/fm-composer-lib.sh via
# fm_backend_composer_state), the same owner every steer and injection guard
# reads. This retired a fourth, spawn-local copy of composer shape knowledge -
# a hardcoded bordered `│ > │` regex that would have silently broken kimi
# spawn readiness fleet-wide the day kimi's TUI goes borderless the way
# claude's did. The banner and brief-echo greps below are launch-progress
# signals, not composer shapes, so they stay here.
kimi_composer_is_empty() {
  [ "$(fm_backend_composer_state "$BACKEND" "$T" "$W" 2>/dev/null)" = empty ]
}

kimi_wait_for_ready() {
  local pane i=0 max=${FM_KIMI_READY_POLLS:-60} interval=${FM_KIMI_POLL_INTERVAL:-0.5}
  while [ "$i" -lt "$max" ]; do
    pane=$(kimi_capture)
    if printf '%s\n' "$pane" | grep -Fq 'Welcome to Kimi Code!' \
       || kimi_composer_is_empty; then
      return 0
    fi
    i=$((i + 1))
    [ "$i" -ge "$max" ] || sleep "$interval"
  done
  return 1
}

kimi_delivery_is_confirmed() {  # <plain-pane-capture>
  local pane=$1
  kimi_composer_is_empty || return 1
  if { printf '%s\n' "$pane" | grep -Fq '✨' \
       && printf '%s\n' "$pane" | grep -Fq 'Read the brief at'; } \
     || printf '%s\n' "$pane" \
       | grep -qiE 'context:[[:space:]]*(0\.[0-9]*[1-9][0-9]*|[1-9][0-9]*([.][0-9]+)?)[[:space:]]*%'; then
    return 0
  fi
  return 1
}

kimi_wait_for_delivery() {
  local pane i=0 max=${FM_KIMI_DELIVERY_POLLS:-40} interval=${FM_KIMI_POLL_INTERVAL:-0.5}
  while [ "$i" -lt "$max" ]; do
    pane=$(kimi_capture)
    kimi_delivery_is_confirmed "$pane" && return 0
    i=$((i + 1))
    [ "$i" -ge "$max" ] || sleep "$interval"
  done
  return 1
}

kimi_spawn_fail() {  # <detail>
  printf 'failed: %s\n' "$1" >> "$STATE/$ID.status"
  echo "error: $1; inspect window $T" >&2
}

# rovo mirrors kimi's launch-then-send shape exactly: a positional brief is
# dead-on-arrival, so rovo launches bare and takes its brief pointer only after a
# readiness gate, then a delivery-confirmation gate. Both route their
# composer-emptiness half through the shared classifier (fm_backend_composer_state)
# like kimi. The banner and context-usage greps are launch-progress signals, not
# composer shapes.
rovo_capture() {
  fm_backend_capture "$BACKEND" "$T" 120 "$W" 2>/dev/null || true
}

rovo_composer_is_empty() {
  [ "$(fm_backend_composer_state "$BACKEND" "$T" "$W" 2>/dev/null)" = empty ]
}

rovo_wait_for_ready() {
  local pane i=0 max=${FM_ROVO_READY_POLLS:-60} interval=${FM_ROVO_POLL_INTERVAL:-0.5}
  while [ "$i" -lt "$max" ]; do
    pane=$(rovo_capture)
    # Lead with rovo's fresh-launch ASCII welcome banner (confirmed live), the
    # same primary evidence kimi's own 'Welcome to Kimi Code!' match uses. The
    # composer-empty fallback is WEAKER for rovo than for kimi: rovo's idle
    # composer renders an inline placeholder chip (luminance ~163, above the
    # fleet-wide ghost-strip threshold). This spawn read has no recorded-harness
    # fact, so the Rovo-scoped rule does not strip it and it can read non-empty;
    # hence the banner is the primary signal.
    if printf '%s\n' "$pane" | grep -Fq 'Welcome to Rovo!' \
       || rovo_composer_is_empty; then
      return 0
    fi
    i=$((i + 1))
    [ "$i" -ge "$max" ] || sleep "$interval"
  done
  return 1
}

rovo_delivery_is_confirmed() {  # <plain-pane-capture>
  local pane=$1
  rovo_composer_is_empty || return 1
  # rovo's real footer is `Context: <bar> N.N% NN.NK/NNNK` (e.g.
  # "Context: ▎ 3.3% 30.1K/922K"). Confirm delivery when the sent pointer has
  # scrolled into view OR the context-usage PERCENTAGE has advanced off zero. The
  # regex tolerates the bar glyph and arbitrary spacing between the colon and the
  # number (the [^%]* runs, unlike kimi's exact spacing) but is anchored to the
  # digits BEFORE the % sign, so the always-nonzero total in the denominator
  # (e.g. .../922K) can never masquerade as a nonzero usage percentage.
  if printf '%s\n' "$pane" | grep -Fq 'Read the brief at' \
     || printf '%s\n' "$pane" | grep -qiE 'context:[^%]*[1-9][^%]*%'; then
    return 0
  fi
  return 1
}

rovo_wait_for_delivery() {
  local pane i=0 max=${FM_ROVO_DELIVERY_POLLS:-40} interval=${FM_ROVO_POLL_INTERVAL:-0.5}
  while [ "$i" -lt "$max" ]; do
    pane=$(rovo_capture)
    rovo_delivery_is_confirmed "$pane" && return 0
    i=$((i + 1))
    [ "$i" -ge "$max" ] || sleep "$interval"
  done
  return 1
}

rovo_spawn_fail() {  # <detail>
  printf 'failed: %s\n' "$1" >> "$STATE/$ID.status"
  echo "error: $1; inspect window $T" >&2
  rovo_endpoint_cleanup
}

# No task record is ever published on this failure path, so nothing else
# (teardown, the watcher) will ever learn this endpoint exists to close it:
# without this, the already-launched --yolo rovo process keeps running as an
# orphaned autonomous agent outside task control. Mirrors fm-teardown.sh's own
# generic non-orca kill call; orca's worktree+terminal are owned by the
# separate ORCA_ABORT_CLEANUP trap path and are out of scope here.
rovo_endpoint_cleanup() {
  [ "$BACKEND" = orca ] && return 0
  local tab_id=
  [ "$BACKEND" = zellij ] && tab_id=$ZELLIJ_TAB_ID
  fm_backend_kill "$BACKEND" "$T" "$tab_id" "fm-$ID" 2>/dev/null || true
}

# Only send shell commands after the recovery-grade classifier proves that
# no agent can consume them. An exited treehouse subshell may leave its parent
# in the home or pool directory; the metadata still owns the worktree identity.
relaunch_return_to_worktree() {
  local relaunch_wt_real relaunch_seen relaunch_cd_path
  [ "$(fm_backend_agent_state "$BACKEND" "$T")" = dead ] || {
    echo "error: task $ID is not positively agent-free; refusing to send a worktree return command. Inspect with bin/fm-crew-state.sh $ID" >&2
    exit 1
  }
  relaunch_wt_real=$(real_path_or_raw "$WT")
  relaunch_seen=
  for _ in $(seq 1 10); do
    relaunch_seen=$(spawn_current_path "$WT_TARGET" || true)
    [ -z "$relaunch_seen" ] || [ "$(real_path_or_raw "$relaunch_seen")" != "$relaunch_wt_real" ] || break
    sleep 0.5
  done
  if [ -z "$relaunch_seen" ] || [ "$(real_path_or_raw "$relaunch_seen")" != "$relaunch_wt_real" ]; then
    relaunch_cd_path=${WT//\'/\'\\\'\'}
    spawn_send_text_line "$WT_TARGET" "cd -- '$relaunch_cd_path'" || {
      echo "error: task $ID's endpoint is in '${relaunch_seen:-unknown}' and could not be told to return to its recorded worktree '$WT'; refusing to relaunch an agent outside the copy holding its work. Inspect with bin/fm-crew-state.sh $ID" >&2
      exit 1
    }
    for _ in $(seq 1 10); do
      relaunch_seen=$(spawn_current_path "$WT_TARGET" || true)
      [ -z "$relaunch_seen" ] || [ "$(real_path_or_raw "$relaunch_seen")" != "$relaunch_wt_real" ] || break
      sleep 0.5
    done
    if [ -z "$relaunch_seen" ] || [ "$(real_path_or_raw "$relaunch_seen")" != "$relaunch_wt_real" ]; then
      echo "error: task $ID's endpoint is in '${relaunch_seen:-unknown}' and did not return to its recorded worktree '$WT' when told to; refusing to relaunch an agent outside the copy holding its work. Inspect with bin/fm-crew-state.sh $ID" >&2
      exit 1
    fi
  fi
}

# A pool slot any live record still names is not this spawn's to take. A
# leftover claim whose named owner is gone from this same home, or whose live
# owner is recorded there in another worktree, is recycled here under the
# allocation lock so later same-home slot reuse is not poisoned. A leftover
# that names a task from another home, or an owner whose record still names
# the slot or no worktree, is refused without claiming and without treehouse
# return. Returning
# the slot would reset an occupying copy; claiming a foreign leftover would
# overwrite the evidence that another home still holds it.
spawn_require_unrecorded_pool_slot() {  # <worktree>
  local worktree=$1 occupants rc=0 recycle_rc=0 live_rc=0 other_id field marker
  local -a names=()
  occupants=$(fm_treehouse_slot_foreign_records "$worktree" "$STATE/$ID.meta") || rc=$?
  case "$rc" in
    0) ;;
    1)
      fm_treehouse_slot_owner_state "$worktree" "$ID"
      case "$FM_TREEHOUSE_SLOT_OWNER" in
        mine|absent) return 0 ;;
        other)
          fm_treehouse_slot_owner_recycle_same_home_gone "$worktree" "$FM_HOME" "$STATE" \
            || recycle_rc=$?
          case "$recycle_rc" in
            0) return 0 ;;
            2)
              echo "error: could not scan live task records for Treehouse pool slot $worktree; refusing to take a slot whose occupancy cannot be proved; inspect window $T" >&2
              return 1
              ;;
          esac
          echo "error: Treehouse pool slot $worktree is claimed by task $FM_TREEHOUSE_SLOT_OWNER_ID${FM_TREEHOUSE_SLOT_OWNER_HOME:+ (home $FM_TREEHOUSE_SLOT_OWNER_HOME)}; refusing to overwrite that claim or launch into a slot another task still holds; inspect window $T" >&2
          live_rc=0
          fm_treehouse_slot_owner_record_live "$FM_TREEHOUSE_SLOT_OWNER_ID" "$STATE" || live_rc=$?
          if [ "$live_rc" = 1 ]; then
            echo "error: if that task has no live record, release the leftover claim with: $FM_ROOT/bin/fm-teardown.sh --release-orphaned-slot-claim $worktree" >&2
          fi
          return 1
          ;;
        *)
          marker=$(fm_treehouse_slot_owner_marker "$worktree" 2>/dev/null) || marker="beside $worktree"
          echo "error: Treehouse pool slot $worktree carries a slot-owner claim that cannot be read, so occupancy cannot be proved; inspect or repair the claim file at $marker (task= and home= lines); inspect window $T" >&2
          return 1
          ;;
      esac
      ;;
    *)
      echo "error: could not scan live task records for Treehouse pool slot $worktree; refusing to take a slot whose occupancy cannot be proved; inspect window $T" >&2
      return 1
      ;;
  esac
  while IFS=$'\t' read -r other_id field || [ -n "$other_id" ]; do
    [ -n "$other_id" ] || continue
    names+=("task $other_id ($field)")
  done <<< "$occupants"
  if [ "${#names[@]}" -gt 0 ]; then
    local joined
    joined=$(IFS=', '; echo "${names[*]}")
    echo "error: Treehouse pool slot $worktree is still recorded by $joined; refusing to claim or launch into a slot another live record still names (returning it would reset that copy); inspect window $T" >&2
  else
    echo "error: Treehouse pool slot $worktree occupancy could not be determined; inspect window $T" >&2
  fi
  echo "error: if that record's copy holds none of its work, retire it with: $FM_ROOT/bin/fm-teardown.sh <id> --retire-stale-record" >&2
  return 1
}

relaunch_require_slot_claim() {  # <refusal-point>
  fm_treehouse_slot_owner_state "$WT" "$ID"
  case "$FM_TREEHOUSE_SLOT_OWNER" in
    mine|absent) ;;
    *)
      echo "error: recorded Treehouse slot $WT is not owned by task $ID (claim: $FM_TREEHOUSE_SLOT_OWNER, owner: ${FM_TREEHOUSE_SLOT_OWNER_ID:-none}); refusing relaunch $1" >&2
      exit 1
      ;;
  esac
}

if [ "$RELAUNCH" -eq 1 ]; then
  if [ "$KIND" != secondmate ] && fm_treehouse_pool_slot "$PROJ_ABS" "$WT"; then
    # Hold the allocation lock only through ownership proof and re-entry.
    relaunch_require_slot_claim "before worktree entry or stop"
  fi
  [ "$KIND" = secondmate ] || validate_spawn_worktree "relaunch" "$T"
  if [ "$RELAUNCH_STATE" = dead ] || [ "$RELAUNCH_RECREATE" -eq 1 ]; then
    relaunch_return_to_worktree
  else
    relaunch_seen=$(spawn_current_path "$WT_TARGET" || true)
    if [ -z "$relaunch_seen" ] || [ "$(real_path_or_raw "$relaunch_seen")" != "$(real_path_or_raw "$WT")" ]; then
      echo "error: task $ID's live endpoint is in '${relaunch_seen:-unknown}', not its recorded worktree '$WT'; refusing before stop because a live agent cannot receive a shell return command. Inspect with bin/fm-crew-state.sh $ID" >&2
      exit 1
    fi
  fi
  if [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
    SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=0
    fm_lock_release "$SPAWN_TREEHOUSE_PROJECT_LOCK"
  fi
  spawn_pane_launch_path || {
    echo "error: could not read the pane PATH; refusing relaunch before stop" >&2
    exit 1
  }
  resolve_launch_executables
  validate_launch_models
  if [ "$RELAUNCH_RECREATE" -eq 1 ]; then
    resolve_additional_launch_executables "$SES"
  else
    resolve_additional_launch_executables
  fi
elif [ "$KIND" != secondmate ] && [ "$BACKEND" != orca ]; then
  # Check legacy or lost leases before get can reset any reusable slot.
  fm_treehouse_require_recorded_leases "$PROJ_ABS" "$STATE" || exit 1
  SPAWN_SLOT_ACQUIRE_FILE=$(umask 077; mktemp "$STATE/.$ID.treehouse-acquire.XXXXXX") || exit 1
  # A process lease ends with the shell, while a task record can remain held.
  # Acquire durably and enter that exact path in the existing pane shell.
  # shellcheck disable=SC2016 # Expansion belongs to the destination pane shell.
  spawn_send_text_line "$WT_TARGET" "fm_acquired_slot=\$(treehouse get --lease --lease-holder $(printf '%q' "$ID")) && fm_acquired_base=\$(git -C \"\$fm_acquired_slot\" rev-parse --verify HEAD) && printf '%s\n%s\n' \"\$fm_acquired_slot\" \"\$fm_acquired_base\" > $(printf '%q' "$SPAWN_SLOT_ACQUIRE_FILE") && cd -- \"\$fm_acquired_slot\""

  # Wait for the acquired path: the pane's cwd moves from project to worktree.
  # Target the stable window id, not the name: if the name is ever lost (e.g. an
  # automatic-rename slips through), display-message -t <bad-name> falls back to the
  # active client's window, which would misread firstmate's OWN pane path as the
  # worktree and tangle a hook into the primary checkout. The window id never lies.
  # The project comparison is physical: spawn_worktree_isolated screens each
  # read against PROJ_ABS_REAL, not PROJ_ABS, because a symlinked project prefix
  # would otherwise make the pane's OS-level cwd read differ from PROJ_ABS on
  # the very first poll, before the pane has actually moved.
  #
  # A single read that already looks isolated is not proof the pane settled
  # there: on some tmux/WSL setups a brand-new window's pane_current_path
  # transiently reports an unrelated stale path (seen live as another real git
  # checkout entirely) before the shell enters the durably acquired path. That
  # stale path passes spawn_worktree_isolated too (it resolves to a real,
  # distinct worktree top-level), so accepting it on one read alone silently
  # records the wrong worktree= in state/<id>.meta. Require two consecutive
  # reads to agree on the same isolated path before accepting it; a mismatch
  # just becomes the new candidate rather than resetting the wait, so a pane
  # that is already settled by the first real read only costs the one existing
  # inter-poll sleep as confirmation, not a whole extra cycle on top.
  #
  # Every candidate is screened with the isolation guard's own predicate, so a
  # read of the project itself or of the repository primary checkout is treated
  # as the transient it is and the wait continues, instead of being adopted and
  # then refused by the guard.
  # A candidate the screen rejects is never adopted, so a host where the pane
  # never reaches an isolated worktree spends the whole window before refusing.
  # That wait is deliberate - telling a transient apart from a terminal
  # misconfiguration would need machinery this path does not want - so the
  # refusal has to be self-explaining instead: carry the last path seen and the
  # reason it was rejected, and report both at the deadline.
  candidate=""
  last_seen=""
  last_reason="the pane reported no path"
  for _ in $(seq 1 60); do
    p=$(spawn_current_path "$WT_TARGET" || true)
    [ -z "$p" ] || last_seen="$p"
    if [ -n "$p" ] && spawn_worktree_isolated "$p"; then
      p_real=$(real_path_or_raw "$p")
      last_reason="it is an isolated worktree, but no second read agreed with it"
      if [ -n "$candidate" ] && [ "$p_real" = "$candidate" ]; then
        WT="$p"
        break
      fi
      candidate="$p_real"
    else
      candidate=""
      [ -z "$p" ] || last_reason=$SPAWN_WT_REASON
    fi
    sleep 1
  done
  if [ -z "$WT" ]; then
    echo "error: treehouse get did not enter an isolated worktree within 60s (last seen '${last_seen:-none}': $last_reason; spawning project '$PROJ_ABS'); inspect window $T" >&2
    exit 1
  fi

  if fm_treehouse_pool_slot "$PROJ_ABS" "$WT"; then
    SPAWN_SLOT_ACQUIRED=1
    if [ -f "$SPAWN_SLOT_ACQUIRE_FILE" ] && [ ! -L "$SPAWN_SLOT_ACQUIRE_FILE" ]; then
      SPAWN_SLOT_ACQUIRE_PATH=$(sed -n '1p' "$SPAWN_SLOT_ACQUIRE_FILE")
      if [ -n "$SPAWN_SLOT_ACQUIRE_PATH" ] \
         && [ "$(fm_treehouse_canonical_dir "$SPAWN_SLOT_ACQUIRE_PATH" || true)" = "$(fm_treehouse_canonical_dir "$WT" || true)" ]; then
        SPAWN_SLOT_BASE=$(sed -n '2p' "$SPAWN_SLOT_ACQUIRE_FILE")
      fi
    fi
    SPAWN_SLOT_LEASE_ID=$(jq -er --arg slot "$WT" --arg holder "$ID" '
      [.worktrees[] | select(.path == $slot and .leased == true and .lease_holder == $holder)]
      | if length == 1 then .[0].lease_id else empty end
      | select(type == "string" and length > 0)
    ' "${WT%/*/*}/treehouse-state.json" 2>/dev/null) || SPAWN_SLOT_LEASE_ID=
  fi

  validate_spawn_worktree "treehouse get" "$T"

  # The durable lease prevents future allocation after the worker exits.
  # The task claim additionally protects teardown from returning a slot whose
  # ownership changed, and is checked against every local live record.
  # Written under the Treehouse project lock held from before slot allocation
  # through metadata publication, so no other spawn or return sees a half-claim.
  if fm_treehouse_pool_slot "$PROJ_ABS" "$WT"; then
    spawn_require_unrecorded_pool_slot "$WT" || exit 1
    if ! fm_treehouse_slot_owner_claim "$WT" "$ID" "$FM_HOME"; then
      echo "error: could not claim Treehouse pool slot $WT for task $ID; refusing to launch a worker whose slot cannot later be proved to be its own; inspect window $T" >&2
      exit 1
    fi
    SPAWN_SLOT_CLAIMED=1
  fi
fi
if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" != secondmate ]; then
  if [ "$SPAWN_SLOT_ACQUIRED" = 1 ] && [ -n "$SPAWN_SLOT_BASE" ]; then
    current_slot_head=$(git -C "$WT" rev-parse --verify HEAD 2>/dev/null || true)
    if [ "$current_slot_head" != "$SPAWN_SLOT_BASE" ]; then
      echo "error: acquired Treehouse slot $WT gained a commit before base refresh; refusing to launch" >&2
      exit 1
    fi
  fi
  freshen_spawn_worktree_base "$WT" || exit 1
  if [ "$SPAWN_SLOT_ACQUIRED" = 1 ] && [ -n "$SPAWN_SLOT_BASE" ]; then
    SPAWN_SLOT_BASE=$(git -C "$WT" rev-parse --verify HEAD 2>/dev/null) || exit 1
  fi
fi

# Pre-register Claude's workspace trust for the worktree, at the first point the
# worktree is known and before any per-task state is created below. The dialog
# gates the pane before the brief is ever read, and it also gates loading the
# project settings written further down, so nothing armed below takes effect
# without it. bin/fm-claude-trust.sh owns the structural scope test and refuses
# any path that is not this project's own isolated worktree; a refusal blocks the
# spawn rather than launching a worker that would wedge on a dialog firstmate
# cannot answer. Refusing here rather than beside the arm keeps this in the same
# class as the two worktree refusals just above: no temp root, no retired
# relaunch wiring and no busy record exists yet to strand, so the refusal names
# the endpoint the same way they do and leaves nothing else behind.
if [ "$KIND" != secondmate ]; then
  case "$HARNESS" in
    claude*)
      if ! "$FM_ROOT/bin/fm-claude-trust.sh" "$WT" "$PROJ_ABS" >/dev/null; then
        echo "error: could not pre-register Claude workspace trust for $WT; refusing to launch a claude worker that would wedge on the trust dialog; inspect window $T" >&2
        exit 1
      fi
      ;;
    # agy gates a folder it has never seen behind its own trust dialog, which
    # --dangerously-skip-permissions does NOT cover, so it is pre-registered
    # here for exactly the reason claude's is and at the same point in the
    # spawn. bin/fm-agy-trust.sh owns the structural scope test and the store
    # write; a refusal blocks the spawn rather than launching a worker that
    # would park on a dialog before reading its brief.
    agy)
      if ! "$FM_ROOT/bin/fm-agy-trust.sh" "$WT" "$PROJ_ABS" >/dev/null; then
        echo "error: could not pre-register agy workspace trust for $WT; refusing to launch an agy worker that would wedge on the trust dialog; inspect window $T" >&2
        exit 1
      fi
      ;;
  esac
fi

# Per-task temp root: /tmp/fm-<id>+XXXXXX/ with Go's build temp nested at gotmp/.
# mktemp creates the root atomically under a fresh random suffix, so no other
# home spawning the same task id can share it. Go won't create GOTMPDIR, so mkdir
# before it is used. Record the root as tasktmp= for teardown to validate.
# Nested (not a bare root used as GOTMPDIR) so other per-task temp can live
# alongside later. The short suffix keeps paths inside the socket-path limits
# Go and tmux impose. GOTMPDIR (not TMPDIR) is the targeted knob: TMPDIR is too
# broad (affects every program's temp, not just Go's).
task_tmp_meta="$STATE/$ID.meta"
if [ "$RELAUNCH" -eq 1 ] || {
  [ "$KIND" = secondmate ] && [ -f "$task_tmp_meta" ] && [ ! -L "$task_tmp_meta" ] \
    && [ "$(fm_meta_get "$task_tmp_meta" kind)" = secondmate ] \
    && [ "$(fm_meta_get "$task_tmp_meta" home)" = "$PROJ_ABS" ] \
    && [ -z "$(fm_meta_get "$task_tmp_meta" remote_host)" ]
}; then
  recorded_task_tmp=$(fm_meta_get "$task_tmp_meta" tasktmp)
  if fm_task_tmp_spelling_eligible "$recorded_task_tmp" "$ID" &&
     TASK_TMP_RESOLUTION=$(fm_task_tmp_private_root "$recorded_task_tmp" "$ID"); then
    if fm_task_tmp_has_canonical_spelling "$recorded_task_tmp" "${TASK_TMP_RESOLUTION#*$'\n'}" "$ID"; then
      TASK_TMP=$recorded_task_tmp
    fi
  elif [ "$?" -eq 3 ]; then
    printf 'error: cannot confirm identity of task temporary directory %s for %s\n' "$recorded_task_tmp" "$ID" >&2
    if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" = secondmate ]; then
      SPAWN_ENDPOINT_ABORT_CLEANUP=1
    fi
    exit 1
  fi
fi
if [ -z "$TASK_TMP" ]; then
  TASK_TMP=$(mktemp -d "/tmp/fm-$ID+XXXXXX") || {
    echo "error: could not create a private task temp root under /tmp for $ID" >&2
    exit 1
  }
  SPAWN_TASK_TMP_CREATED=1
fi
if [ ! -d "$TASK_TMP/gotmp" ] &&
   ! task_tmp_mkdir_error=$(mkdir -- "$TASK_TMP/gotmp" 2>&1) &&
   ! { [ "$SPAWN_TASK_TMP_CREATED" != 1 ] && [ -d "$TASK_TMP/gotmp" ] && spawn_task_tmp_is_current; }; then
  [ -z "$task_tmp_mkdir_error" ] || printf '%s\n' "$task_tmp_mkdir_error" >&2
  if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" = secondmate ] && ! spawn_task_tmp_is_current; then
    SPAWN_ENDPOINT_ABORT_CLEANUP=1
  fi
  exit 1
fi

# Per-harness turn-end hook where enabled: a file that touches
# state/<id>.turn-ended when the agent finishes a turn. Worktree-resident hooks
# and token pointers stay out of git's view so they never block teardown's dirty
# check or leak into a commit.
mkdir -p "$STATE"
STATE_REAL=$(cd "$STATE" && pwd -P)
TURNEND="$STATE_REAL/$ID.turn-ended"
exclude_path() {
  local rel=$1 EXCL
  EXCL=$(git -C "$WT" rev-parse --git-path info/exclude 2>/dev/null || true)
  [ -n "$EXCL" ] || return 0
  mkdir -p "$(dirname "$EXCL")"
  grep -qxF "$rel" "$EXCL" 2>/dev/null || echo "$rel" >> "$EXCL"
}
spawn_wiring_target_check() {
  local target=$1
  if [ -e "$target" ] || [ -L "$target" ]; then
    [ -f "$target" ] && [ ! -L "$target" ] || {
      echo "error: replacement wiring requires a regular file at $target" >&2
      return 1
    }
  fi
  mkdir -p -- "${target%/*}" || return 1
  [ -w "${target%/*}" ] && [ -x "${target%/*}" ] || {
    echo "error: replacement wiring directory is not writable: ${target%/*}" >&2
    return 1
  }
}

spawn_wiring_file() {
  WIRING_FILE=$1
  [ -n "$RELAUNCH_PREPARE" ] || return 0
  spawn_wiring_target_check "$1" || return 1
  case "$1" in "$WT"/*) exclude_path '.fm-*.relaunch.*' ;; esac
  WIRING_FILE=$(mktemp "${1%/*}/.fm-$ID.relaunch.XXXXXXXX") || return 1
  RELAUNCH_WIRING_FILES+=("$WIRING_FILE")
  RELAUNCH_WIRING_TARGETS+=("$1")
}

spawn_arm_busy() {
  "$FM_ROOT/bin/fm-busy-event.sh" arm "${RELAUNCH_BUSY_STATE:-$STATE_REAL}" "$ID"
}

retire_relaunch_wiring() {
  [ "$RELAUNCH" -eq 1 ] || return 0
  # Retire the previous incarnation's per-task harness wiring before activating the
  # new one. Without this, a harness switch would leave the old adapter's hook
  # files and turn-end token registry entries behind, and even a same-harness
  # relaunch would orphan the retired busy generation's token
  # (bin/fm-control-lib.sh owns where those artifacts live).
  clear_relaunch_harness_wiring "$RELAUNCH_PRIOR_HARNESS" "$WT" "$STATE_REAL" "$ID" "$RELAUNCH_RETIRE_PATHS" || {
    echo "error: could not retire $RELAUNCH_PRIOR_HARNESS wiring for task $ID; refusing to arm the replacement" >&2
    exit 1
  }
  RELAUNCH_REPLACEMENT_PENDING=1
  RELAUNCH_REPLACEMENT_HARNESS=$HARNESS
  RELAUNCH_REPLACEMENT_STATE=$STATE_REAL
  RELAUNCH_REPLACEMENT_WT=$WT
}

if [ -n "$RELAUNCH_PREPARE" ]; then
  RELAUNCH_BUSY_STATE="$RELAUNCH_PREPARE/busy"
  mkdir -p "$RELAUNCH_BUSY_STATE"
else
  if [ "$RELAUNCH" -eq 1 ]; then
    RELAUNCH_RETIRE_PATHS=$(fm_control_harness_retirement_paths "$RELAUNCH_PRIOR_HARNESS" "$WT" "$STATE_REAL" "$ID")
    [ "$KIND" != secondmate ] || prepare_secondmate_home
  fi
  retire_relaunch_wiring
fi
if [ "$KIND" != secondmate ]; then
  # Arm the semantic busy-state contract (bin/fm-busy-lib.sh) for every
  # adapter with a verified semantic source. The launch brief sent below IS a
  # submitted turn, so the seed record is busy/fm-spawn. The minted gen is
  # embedded into each adapter's wiring so an event from a superseded
  # incarnation is rejected as stale. Grok and rovo stay on their isolated
  # rendered-tail fallbacks and standalone Kimi stays unknown until
  # fm_busy_kimi_verified opens, so none of the three is armed here. Gemini IS
  # armed: its BeforeAgent / AfterAgent / SessionEnd hooks are a verified
  # open-close pair.
  BUSY_GEN=
  case "$HARNESS" in
    codex*)
      if fm_busy_codex_semantic_source; then
        echo "error: codex semantic busy-state wiring is not implemented; extend the probe only together with verified wiring" >&2
        exit 1
      fi
      ;;
  esac
  case "$HARNESS" in
    claude*|opencode*|pi|pi-signed|omp)
      BUSY_GEN=$(spawn_arm_busy) || {
        echo "error: failed to arm the busy-state contract for $ID" >&2
        exit 1
      }
      [ "$RELAUNCH_REPLACEMENT_PENDING" != 1 ] || RELAUNCH_REPLACEMENT_BUSY_GEN=$BUSY_GEN
      ;;
    agy)
      # agy's PreInvocation / Stop hooks are a verified open-close pair, so it
      # is armed like gemini. A raw launch command carries no --add-dir for the
      # hook workspace, so nothing would ever write the record; arming there
      # would seed a busy state nothing can clear.
      if [ "$RAW_LAUNCH" -eq 0 ]; then
        BUSY_GEN=$(spawn_arm_busy) || {
          echo "error: failed to arm the busy-state contract for $ID" >&2
          exit 1
        }
        [ "$RELAUNCH_REPLACEMENT_PENDING" != 1 ] || RELAUNCH_REPLACEMENT_BUSY_GEN=$BUSY_GEN
      fi
      ;;
    gemini)
      if [ "$RAW_LAUNCH" -eq 0 ]; then
        BUSY_GEN=$(spawn_arm_busy) || {
          echo "error: failed to arm the busy-state contract for $ID" >&2
          exit 1
        }
        [ "$RELAUNCH_REPLACEMENT_PENDING" != 1 ] || RELAUNCH_REPLACEMENT_BUSY_GEN=$BUSY_GEN
      fi
      ;;
    kimi*)
      # Standalone Kimi stays unknown until fm_busy_kimi_verified opens on a
      # live-verified installed version (bin/fm-busy-lib.sh owns the gate and
      # the required evidence). Arming without wiring would seed a busy record
      # nothing can ever clear, so the arm waits for the wiring.
      if fm_busy_kimi_verified; then
        echo "error: kimi semantic busy-state wiring is not implemented; open the gate only together with verified wiring" >&2
        exit 1
      fi
      ;;
  esac
  case "$HARNESS" in
    claude*)
      # Semantic busy-state hooks (bin/fm-busy-lib.sh): UserPromptSubmit opens
      # a turn; Stop (normal completion), StopFailure (API-error turn end),
      # and SessionEnd (process shutdown) all close it, so an abnormal end can
      # never leave a stale busy record. Claude fires no hook for a manual
      # interrupt: fm-control preserves the adapter-owned state, while the
      # legacy fm-send --key Escape path records idle/fm-interrupt. Stop keeps
      # the turn-ended NOTIFICATION touch for the watcher. Every
      # hook command tolerates a refused event (|| true) so a stale-gen writer
      # can never break Claude's own lifecycle.
      mkdir -p "$WT/.claude"
      busy_cmd_prefix="$(shell_quote "$FM_ROOT/bin/fm-busy-event.sh") apply $(shell_quote "$STATE_REAL") $(shell_quote "$ID")"
      busy_suffix="--gen $(shell_quote "$BUSY_GEN") --source claude-hook"
      j_submit=$(json_escape "$busy_cmd_prefix busy $busy_suffix --event user-prompt-submit 2>/dev/null || true")
      j_stop=$(json_escape "touch $(shell_quote "$TURNEND"); $busy_cmd_prefix idle $busy_suffix --event stop 2>/dev/null || true")
      j_stopfail=$(json_escape "$busy_cmd_prefix idle $busy_suffix --event stop-failure 2>/dev/null || true")
      j_sessionend=$(json_escape "$busy_cmd_prefix idle $busy_suffix --event session-end 2>/dev/null || true")
      spawn_wiring_file "$WT/.claude/settings.local.json"
      cat > "$WIRING_FILE" <<EOF
{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"$j_submit"}]}],"Stop":[{"hooks":[{"type":"command","command":"$j_stop"}]}],"StopFailure":[{"hooks":[{"type":"command","command":"$j_stopfail"}]}],"SessionEnd":[{"hooks":[{"type":"command","command":"$j_sessionend"}]}]}}
EOF
      exclude_path '.claude/settings.local.json'
      ;;
    gemini)
      if [ "$RAW_LAUNCH" -eq 0 ]; then
      # Semantic busy-state hooks (bin/fm-busy-lib.sh): BeforeAgent opens a
      # turn and AfterAgent closes it, with SessionEnd closing on process
      # shutdown so an abnormal end can never leave a stale busy record.
      # Verified live on gemini-cli 0.58.0 as a clean open/close pair:
      # mid-turn only BeforeAgent had fired, and AfterAgent followed at turn
      # end. AfterAgent ALSO fires on a manual Escape interrupt (carrying
      # prompt_response "[no response text]"), so unlike Claude a cancelled
      # gemini turn closes its own record instead of leaving it busy.
      # SessionEnd was observed firing TWICE for one /quit; the busy writer is
      # idempotent for a repeated idle event, so the duplicate is harmless and
      # deliberately not de-duplicated here.
      # These are written into a FIRSTMATE-OWNED settings file under state/,
      # reached through GEMINI_CLI_SYSTEM_SETTINGS_PATH on the launch command,
      # never into the worktree's own .gemini/settings.json - that path is the
      # PROJECT's committed settings file, so writing it would clobber a
      # project's configuration and retiring it would delete a tracked file.
      # Hook arrays MERGE across gemini's settings layers rather than
      # overriding, so a project's own hooks still run alongside these.
      # AfterAgent keeps the turn-ended NOTIFICATION touch for the watcher.
      # Every hook command tolerates a refused event (|| true) so a stale-gen
      # writer can never break gemini's own lifecycle, and each prints the
      # empty JSON object gemini's hook contract requires on stdout.
      busy_cmd_prefix="$(shell_quote "$FM_ROOT/bin/fm-busy-event.sh") apply $(shell_quote "$STATE_REAL") $(shell_quote "$ID")"
      busy_suffix="--gen $(shell_quote "$BUSY_GEN") --source gemini-hook"
      g_before=$(json_escape "$busy_cmd_prefix busy $busy_suffix --event before-agent >/dev/null 2>&1 || true; printf '{}'")
      g_after=$(json_escape "touch $(shell_quote "$TURNEND"); $busy_cmd_prefix idle $busy_suffix --event after-agent >/dev/null 2>&1 || true; printf '{}'")
      g_sessionend=$(json_escape "$busy_cmd_prefix idle $busy_suffix --event session-end >/dev/null 2>&1 || true; printf '{}'")
      spawn_wiring_file "$STATE_REAL/$ID.gemini-settings.json"
      cat > "$WIRING_FILE" <<EOF
{"hooks":{"BeforeAgent":[{"hooks":[{"type":"command","command":"$g_before"}]}],"AfterAgent":[{"hooks":[{"type":"command","command":"$g_after"}]}],"SessionEnd":[{"hooks":[{"type":"command","command":"$g_sessionend"}]}]}}
EOF
      fi
      ;;
    agy)
      if [ "$RAW_LAUNCH" -eq 0 ]; then
      # Semantic busy-state hooks (bin/fm-busy-lib.sh): PreInvocation opens a
      # turn and Stop closes it. Verified live on agy 1.1.27 as a clean
      # open/close pair in BOTH print mode and a supervised interactive pane.
      # agy has NO session-end event (its five hook types are PreToolUse,
      # PostToolUse, PreInvocation, PostInvocation, and Stop) and its Stop hook
      # was verified NOT to fire on a manual Escape interrupt, so an interrupted
      # or exited turn leaves its open record standing exactly as Claude's does;
      # the live endpoint read is what reclassifies it, and fm-control preserves
      # the adapter-owned state rather than forging an idle event.
      # Every hook command tolerates a refused event (|| true) so a stale-gen
      # writer can never break agy's own lifecycle, and each prints the empty
      # JSON object agy's hook contract requires on stdout - a Stop reply
      # without "decision":"continue" lets the turn end normally.
      # These live in a FIRSTMATE-OWNED customization root under state/, reached
      # by the second --add-dir on the launch command, never in the worktree's
      # own .agents/: that directory belongs to the project (it is where
      # firstmate's own repo keeps .agents/skills/), so writing there would both
      # collide with a project's customizations and leave an uncommitted file
      # that teardown must refuse. The flat handler-array shape below is the one
      # agy documents for the non-tool events and the one verified to fire.
      mkdir -p "$STATE_REAL/$ID.agy-hooks/.agents"
      busy_cmd_prefix="$(shell_quote "$FM_ROOT/bin/fm-busy-event.sh") apply $(shell_quote "$STATE_REAL") $(shell_quote "$ID")"
      busy_suffix="--gen $(shell_quote "$BUSY_GEN") --source agy-hook"
      a_pre=$(json_escape "$busy_cmd_prefix busy $busy_suffix --event pre-invocation >/dev/null 2>&1 || true; printf '{}'")
      a_stop=$(json_escape "touch $(shell_quote "$TURNEND"); $busy_cmd_prefix idle $busy_suffix --event stop >/dev/null 2>&1 || true; printf '{}'")
      spawn_wiring_file "$STATE_REAL/$ID.agy-hooks/.agents/hooks.json"
      cat > "$WIRING_FILE" <<EOF
{"fm-busy-state":{"PreInvocation":[{"type":"command","command":"$a_pre"}],"Stop":[{"type":"command","command":"$a_stop"}]}}
EOF
      fi
      ;;
    opencode*)
      mkdir -p "$WT/.opencode/plugins"
      spawn_wiring_file "$WT/.opencode/plugins/fm-busy-state.js"
      cat > "$WIRING_FILE" <<EOF
// Firstmate semantic busy-state events + turn-end notification; written by
// fm-spawn under the contract owned by bin/fm-busy-lib.sh.
// Semantic state comes from OpenCode's session.status events: busy and retry
// are active, idle is inactive. Scoping latches the first session that
// reports activity (the worker's main session - a subagent child session can
// only start while the main session is already busy) and ignores other
// sessions' status until the latched session settles, so a child's idle can
// never clear the worker's busy state. The session.idle touch stays the
// watcher's wake NOTIFICATION, never current-state truth.
import { execFile } from "node:child_process";
const busyEvent = (state, event) =>
  new Promise((resolve) => {
    execFile("$FM_ROOT/bin/fm-busy-event.sh", [
      "apply", "$STATE_REAL", "$ID", state,
      "--gen", "$BUSY_GEN", "--source", "opencode-plugin", "--event", event,
    ], () => resolve());
  });
export const FmBusyState = async () => {
  let activeSession = null;
  return {
    event: async ({ event }) => {
      if (event.type === "session.status") {
        const sessionID = event.properties.sessionID;
        const statusType = event.properties.status && event.properties.status.type;
        if (statusType === "busy" || statusType === "retry") {
          if (activeSession === null) activeSession = sessionID;
          if (sessionID === activeSession) await busyEvent("busy", "session-" + statusType);
          return;
        }
        if (statusType === "idle" && sessionID === activeSession) {
          activeSession = null;
          await busyEvent("idle", "session-status-idle");
        }
        return;
      }
      if (event.type === "session.idle") {
        if (event.properties.sessionID === activeSession) {
          activeSession = null;
          await busyEvent("idle", "session-idle");
        }
        await new Promise((resolve) => {
          execFile("touch", ["$TURNEND"], () => resolve());
        });
      }
    },
  };
};
EOF
      exclude_path '.opencode/plugins/fm-busy-state.js'
      ;;
    pi|pi-signed)
      # Written OUTSIDE the worktree: pi's project-trust gate fires on any extension
      # loaded from inside the project (verified live), but an explicit -e path
      # elsewhere loads without a dialog. Lives in state/, cleaned by teardown.
      spawn_wiring_file "$STATE/$ID.pi-ext.ts"
      cat > "$WIRING_FILE" <<EOF
// Firstmate semantic busy-state events + turn-end notification; written by
// fm-spawn under the contract owned by bin/fm-busy-lib.sh.
// Semantic state: "agent_start" -> busy when a low-level agent run begins;
// "agent_settled" -> idle only when ctx.isIdle() confirms Pi will not
// continue automatically - auto-retries, auto-compaction retries, tool
// loops, and queued continuations all keep the run un-settled, and a settle
// that raced another extension's fresh run keeps state busy via isIdle().
// "turn_end" fires at every inner turn boundary (one LLM response plus its
// tool calls) and stays a wake NOTIFICATION touch for the watcher, never
// current-state truth.
import { execFile } from "node:child_process";
const busyEvent = (state: string, event: string) =>
  new Promise<void>((resolve) => {
    execFile("$FM_ROOT/bin/fm-busy-event.sh", [
      "apply", "$STATE_REAL", "$ID", state,
      "--gen", "$BUSY_GEN", "--source", "pi-ext", "--event", event,
    ], () => resolve());
  });
export default function (pi: any) {
  pi.on("agent_start", () => busyEvent("busy", "agent-start"));
  pi.on("agent_settled", (_event: any, ctx: any) => {
    if (ctx && typeof ctx.isIdle === "function" && !ctx.isIdle()) return;
    return busyEvent("idle", "agent-settled");
  });
  pi.on("turn_end", () => execFile("touch", ["$TURNEND"]));
  // A native harness can make progress inside one Pi turn. This separate
  // marker prevents false wedge alarms without fabricating a completed turn.
  let lastProgress = 0;
  pi.events?.on?.("codex-native:progress", () => {
    const now = Date.now();
    if (now - lastProgress < 1000) return;
    lastProgress = now;
    execFile("$FM_ROOT/bin/fm-busy-event.sh", [
      "progress", "$STATE_REAL", "$ID", "--gen", "$BUSY_GEN",
    ]);
  });
}
EOF
      ;;
    omp)
      # Written OUTSIDE the worktree like Pi's, but for a different reason: omp
      # has no trust gate, yet its cwd-only extension auto-discovery would load a
      # worktree-resident copy a SECOND time next to the explicit -e (verified,
      # omp 18.1.11). Lives in state/, cleaned by teardown.
      spawn_wiring_file "$STATE/$ID.omp-ext.ts"
      cat > "$WIRING_FILE" <<EOF
// Firstmate semantic busy-state events + turn-end notification for omp (Oh My
// Pi); written by fm-spawn under the contract owned by bin/fm-busy-lib.sh.
// Semantic state: "agent_start" -> busy when a low-level agent run begins;
// "agent_end" -> idle only when event.willContinue is not true. omp has no
// agent_settled at all (verified, omp 18.1.2 and 18.1.11: zero occurrences in
// the binary); agent_end is its loop boundary and willContinue is the reliable
// "another loop is coming" flag, covering auto-retries, compaction retries,
// queued follow-ups, and a session_stop-forced continuation. ctx.isIdle() is
// deliberately NOT consulted: at a natural TUI agent_end it still reads false
// because session_stop is awaited before the session settles, so gating on it
// would leave every completed turn recorded busy. "turn_end" fires at every
// inner turn boundary and stays a wake NOTIFICATION touch for the watcher,
// never current-state truth.
import { execFile } from "node:child_process";
const busyEvent = (state: string, event: string) =>
  new Promise<void>((resolve) => {
    execFile("$FM_ROOT/bin/fm-busy-event.sh", [
      "apply", "$STATE_REAL", "$ID", state,
      "--gen", "$BUSY_GEN", "--source", "omp-ext", "--event", event,
    ], () => resolve());
  });
export default function (pi: any) {
  pi.on("agent_start", () => busyEvent("busy", "agent-start"));
  pi.on("agent_end", (event: any) => {
    if (event && event.willContinue === true) return;
    return busyEvent("idle", "agent-end");
  });
  pi.on("turn_end", () => execFile("touch", ["$TURNEND"]));
}
EOF
      ;;
    codex*)
      # Semantic busy-state source negotiation (bin/fm-busy-lib.sh owns the
      # probes and the evidence). Neither Codex path is usable on the
      # installed binary: a pane worker's turns are not observable through
      # the app-server protocol, and its lifecycle hooks did not fire for a
      # firstmate-launched worker. Codex therefore classifies unknown with
      # an explicit reason rather than falling back to idle, and no busy
      # wiring is installed. The turn-end NOTIFICATION marker still rides
      # the launch command via -c notify=[...] and __TURNEND__.
      ;;
    grok*)
      # grok fires a Stop hook at every turn boundary (verified, grok 0.2.73), the
      # clean equivalent of codex's notify= and pi's turn_end. But grok only loads
      # PROJECT hooks (<worktree>/.grok/hooks/, <worktree>/.claude/settings.local.json)
      # after the folder is granted hook-trust, which is not automatic and which
      # firstmate cannot establish at launch without editing grok's own managed
      # trust store (a high-blast-radius write). GLOBAL hooks in ~/.grok/hooks/ are
      # always trusted and load on first launch with no gate. So the turn-end hook
      # lives OUTSIDE the worktree as a single firstmate-owned global hook that is a
      # guarded no-op for every non-firstmate grok session: it fires only when the
      # current workspace holds a .fm-grok-turnend token pointer that matches the
      # firstmate-owned hook registry. firstmate then drops that per-task pointer
      # (gitignored, like the other harnesses' worktree hook files).
      # Result: the hook is outside the worktree, needs no trust grant, and never
      # touches grok's managed config - only firstmate-owned files.
      GROK_HOOKS_DIR="${GROK_HOME:-$HOME/.grok}/hooks"
      GROK_AUTH_DIR="$GROK_HOOKS_DIR/fm-turn-end.d"
      mkdir -p "$GROK_AUTH_DIR"
      old_umask=$(umask)
      umask 077
      auth_file=$(mktemp "${RELAUNCH_PREPARE:-$GROK_AUTH_DIR}/fm.XXXXXXXXXXXX")
      auth_file="$GROK_AUTH_DIR/${auth_file##*/}"
      umask "$old_umask"
      spawn_wiring_file "$auth_file"
      printf '%s\n' "$TURNEND" > "$WIRING_FILE"
      spawn_wiring_file "$STATE/$ID.grok-turnend-token"
      printf '%s\n' "${auth_file##*/}" > "$WIRING_FILE"
      sq_grok_auth_dir=$(shell_quote "$GROK_AUTH_DIR")
      spawn_wiring_file "$GROK_HOOKS_DIR/fm-turn-end.sh"
      cat > "$WIRING_FILE" <<EOF
#!/usr/bin/env bash
set -u
auth_dir=$sq_grok_auth_dir
workspace=\${GROK_WORKSPACE_ROOT:-}
[ -n "\$workspace" ] || exit 0
p="\$workspace/.fm-grok-turnend"
[ -f "\$p" ] || exit 0
first=
IFS= read -r -n 256 first < "\$p" 2>/dev/null || [ -n "\$first" ] || exit 0
case "\$first" in token=*) token=\${first#token=} ;; *) exit 0 ;; esac
case "\$token" in fm.????????????) : ;; *) exit 0 ;; esac
case "\$token" in *[!A-Za-z0-9._-]*) exit 0 ;; esac
t=\$(cat "\$auth_dir/\$token" 2>/dev/null) || exit 0
case "\$t" in /*.turn-ended) : ;; *) exit 0 ;; esac
touch "\$t" 2>/dev/null || true
exit 0
EOF
      chmod +x "$WIRING_FILE"
      hook_command=$(json_escape "bash $(shell_quote "$GROK_HOOKS_DIR/fm-turn-end.sh")")
      spawn_wiring_file "$GROK_HOOKS_DIR/fm-turn-end.json"
      printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"%s"}]}]}}\n' "$hook_command" > "$WIRING_FILE"
      spawn_wiring_file "$WT/.fm-grok-turnend"
      printf 'token=%s\n' "${auth_file##*/}" > "$WIRING_FILE"
      exclude_path '.fm-grok-turnend'
      ;;
    muse*)
      # muse's turn lifecycle is neither a hook nor a launch flag: its plugin
      # engine (the only hook surface) is disabled in the default build, so
      # firstmate reads muse's own durable session event log instead
      # (bin/fm-busy-lib.sh owns the fold). That is a PULL
      # source with no writer, so nothing is armed and no record is seeded -
      # exactly the reason standalone Kimi is not armed either.
      # This sidecar is the whole binding: it pins the sessions root, the
      # workspace root that muse records in each log's metadata, this pane's
      # binding identity, and every matching main log that predates this pane.
      # The classifier then accepts only one new matching log, so it never
      # guesses between pane incarnations. Recording the resolved root here
      # also means a later change to XDG_DATA_HOME cannot silently re-point an
      # already-running task at a different log tree.
      MUSE_SESSIONS_ROOT="${MUSE_DATA_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}}/muse/sessions"
      MUSE_BINDING_ID="$$.$RANDOM.$(date +%s)"
      [ -n "$RELAUNCH_PREPARE" ] || rm -f "$STATE/$ID.muse-session-current"
      spawn_wiring_file "$STATE/$ID.muse-session"
      {
        printf 'sessions_root=%s\n' "$MUSE_SESSIONS_ROOT"
        printf 'workspace_root=%s\n' "$WT"
        printf 'binding_id=%s\n' "$MUSE_BINDING_ID"
        while IFS= read -r MUSE_PRIOR_LOG; do
          [ -n "$MUSE_PRIOR_LOG" ] && printf 'prior_log=%s\n' "$MUSE_PRIOR_LOG"
        done <<EOF
$(fm_busy_muse_matching_logs "$MUSE_SESSIONS_ROOT" "$WT" || true)
EOF
      } > "$WIRING_FILE"
      ;;
    cursor*)
      # Cursor's turn lifecycle is neither a hook nor a launch flag: it writes
      # its own durable per-conversation transcript and brackets every turn
      # there (bin/fm-busy-lib.sh owns the fold). Like muse that is a PULL
      # source with no writer, so nothing is armed and no record is seeded.
      # This sidecar is the whole binding. It pins the projects root and the
      # exact workspace path cursor records in each project's
      # .workspace-trusted, plus every conversation that already exists for
      # that workspace, so a relaunch into a reused worktree folds its OWN
      # conversation instead of its predecessor's. The classifier then accepts
      # only one remaining conversation and never guesses between incarnations.
      CURSOR_PROJECTS_ROOT="${CURSOR_PROJECTS_ROOT_OVERRIDE:-$HOME/.cursor/projects}"
      spawn_wiring_file "$STATE/$ID.cursor-session"
      {
        printf 'projects_root=%s\n' "$CURSOR_PROJECTS_ROOT"
        printf 'workspace_root=%s\n' "$WT"
        if CURSOR_PRIOR_PROJECT=$(fm_busy_cursor_project_dir "$CURSOR_PROJECTS_ROOT" "$WT" 2>/dev/null); then
          for CURSOR_PRIOR_DIR in "$CURSOR_PRIOR_PROJECT"/agent-transcripts/*/; do
            [ -d "$CURSOR_PRIOR_DIR" ] || continue
            printf 'prior_conversation=%s\n' "$(basename -- "${CURSOR_PRIOR_DIR%/}")"
          done
        fi
      } > "$WIRING_FILE"
      ;;
    kimi*)
      # Kimi's Stop hook is global, but it is inert unless cwd contains this
      # task's token pointer and the token resolves through Firstmate's private
      # registry. The installer above owns the format-preserving config edit and
      # the always-zero, silent hook script.
      if [ -n "$RELAUNCH_PREPARE" ]; then
        KIMI_STAGE_HOME="$RELAUNCH_PREPARE/kimi-home"
        for kimi_dir in "$HOME/.kimi-code" "$HOME/.kimi-code/fm-turn-end.d"; do
          [ ! -L "$kimi_dir" ] || {
            echo "error: Kimi wiring directory is a symlink: $kimi_dir" >&2
            exit 1
          }
        done
        spawn_wiring_target_check "$HOME/.kimi-code/config.toml"
        mkdir -p "$KIMI_STAGE_HOME/.kimi-code"
        if [ ! -d "$HOME/.kimi-code/fm-turn-end.d" ]; then
          mkdir -m 700 "$HOME/.kimi-code/fm-turn-end.d"
        fi
        cp -p "$HOME/.kimi-code/config.toml" "$KIMI_STAGE_HOME/.kimi-code/config.toml"
        if [ -e "$HOME/.kimi-code/fm-turn-end.sh" ] || [ -L "$HOME/.kimi-code/fm-turn-end.sh" ]; then
          spawn_wiring_target_check "$HOME/.kimi-code/fm-turn-end.sh"
          cp -p "$HOME/.kimi-code/fm-turn-end.sh" "$KIMI_STAGE_HOME/.kimi-code/fm-turn-end.sh"
        fi
        HOME="$KIMI_STAGE_HOME" "$FM_ROOT/bin/fm-kimi-turnend-hook.sh" install
        spawn_wiring_file "$HOME/.kimi-code/fm-turn-end.sh"
        cp -p "$KIMI_STAGE_HOME/.kimi-code/fm-turn-end.sh" "$WIRING_FILE"
      fi
      KIMI_AUTH_DIR="$HOME/.kimi-code/fm-turn-end.d"
      old_umask=$(umask)
      umask 077
      auth_file=$(mktemp "${RELAUNCH_PREPARE:-$KIMI_AUTH_DIR}/fm.XXXXXXXXXXXX")
      auth_file="$KIMI_AUTH_DIR/${auth_file##*/}"
      umask "$old_umask"
      spawn_wiring_file "$auth_file"
      printf '%s\n' "$TURNEND" > "$WIRING_FILE"
      spawn_wiring_file "$STATE/$ID.kimi-turnend-token"
      printf '%s\n' "${auth_file##*/}" > "$WIRING_FILE"
      spawn_wiring_file "$WT/.fm-kimi-turnend"
      printf 'token=%s\n' "${auth_file##*/}" > "$WIRING_FILE"
      exclude_path '.fm-kimi-turnend'
      ;;
  esac
fi

prepare_relaunch() {
  local busy_file wiring_index executable_var token executable
  if [ "$RAW_LAUNCH" -eq 1 ]; then
    executable_var=RAW_BIN
  else
    case "$HARNESS" in
      pi|pi-signed) executable_var=PI_BIN ;;
      omp) executable_var=OMP_BIN ;;
      cursor) executable_var=CURSOR_BIN ;;
      agy) executable_var=AGY_BIN ;;
      muse) executable_var=MUSE_BIN ;;
      kimi) executable_var=KIMI_BIN ;;
      rovo) executable_var=ROVO_BIN ;;
      *) executable_var=TARGET_BIN ;;
    esac
  fi
  token=${!executable_var:-}
  executable=$(resolve_relaunch_executable_token "$token") || {
    echo "error: replacement executable is unavailable: ${token:-$HARNESS}" >&2
    return 1
  }
  printf -v "$executable_var" '%s' "$executable"
  for wiring_index in "${!RELAUNCH_WIRING_FILES[@]}"; do
    [ -f "${RELAUNCH_WIRING_FILES[$wiring_index]}" ] && [ -r "${RELAUNCH_WIRING_FILES[$wiring_index]}" ] || return 1
    spawn_wiring_target_check "${RELAUNCH_WIRING_TARGETS[$wiring_index]}" || return 1
  done
  RELAUNCH_RETIRE_PATHS=$(fm_control_harness_retirement_paths "$RELAUNCH_PRIOR_HARNESS" "$WT" "$STATE_REAL" "$ID") || return 1
  if [ -n "${BUSY_GEN:-}" ]; then
    for busy_file in busy-gen busy-state progress; do
      spawn_wiring_target_check "$STATE_REAL/$ID.$busy_file" || return 1
    done
  fi
  [ "$KIND" != secondmate ] || prepare_secondmate_home
}

# Internal prepare/continue handshake, accepted only from the process holding
# this task's control lock. Preparation keeps the old wiring and metadata
# intact. Control stops the old agent only after readiness, then releases this
# same launch process; losing the parent never authorizes a replacement.
if [ -n "$RELAUNCH_PREPARE" ]; then
  prepare_relaunch
  : > "$RELAUNCH_PREPARE/ready"
  while [ ! -f "$RELAUNCH_PREPARE/continue" ]; do
    fm_pid_alive "$PPID" && [ -d "$RELAUNCH_PREPARE" ] || {
      echo "error: relaunch controller disappeared before launch authorization; refusing replacement" >&2
      exit 1
    }
    sleep 0.1
  done
  # Exit may itself unwind a treehouse subshell after the pre-stop cwd check.
  if [ -n "$SPAWN_TREEHOUSE_PROJECT_LOCK" ]; then
    fm_lock_acquire_wait "$SPAWN_TREEHOUSE_PROJECT_LOCK"
    SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=1
    relaunch_require_slot_claim "after stop; the slot was reassigned while its agent was stopped"
  fi
  relaunch_return_to_worktree
  if [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
    SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=0
    fm_lock_release "$SPAWN_TREEHOUSE_PROJECT_LOCK"
  fi
fi

if [ "$RELAUNCH" -eq 1 ] && [ "$KIND" = secondmate ]; then
  sync_secondmate_home
  FM_INHERITABLE_CONFIG=trace-context \
    propagate_inheritable_config "$CONFIG" "$PROJ_ABS/config" \
    || echo "warning: secondmate $ID trace-context inheritance failed for $PROJ_ABS" >&2
fi

if [ -n "$RELAUNCH_PREPARE" ]; then
  if [ -n "${KIMI_STAGE_HOME:-}" ]; then
    # Reapply only the owned region to the current config. Publishing the
    # preparation snapshot would overwrite unrelated edits made before stop.
    "$FM_ROOT/bin/fm-kimi-turnend-hook.sh" install
  fi
  retire_relaunch_wiring
  if [ -n "${BUSY_GEN:-}" ]; then
    RELAUNCH_REPLACEMENT_BUSY_GEN=$BUSY_GEN
    "$FM_ROOT/bin/fm-busy-event.sh" activate "$STATE_REAL" "$ID" "$RELAUNCH_BUSY_STATE"
  fi
  for wiring_index in "${!RELAUNCH_WIRING_FILES[@]}"; do
    mv -f -- "${RELAUNCH_WIRING_FILES[$wiring_index]}" "${RELAUNCH_WIRING_TARGETS[$wiring_index]}"
  done
  RELAUNCH_WIRING_FILES=()
fi

# Delivery posture recorded in meta so fm-teardown's safety check and the
# validate/merge stages can branch on it. A ship task carries the explicit
# per-task decision validated above; a secondmate's posture is fixed; a scout
# records none at all, because its deliverable is a report rather than a merge
# (fm-teardown.sh defaults an absent mode to no-mistakes, and fm-promote.sh
# requires an explicit mode when a scout is promoted to a ship task).
if [ "$KIND" = secondmate ]; then
  MODE=secondmate
  YOLO=off
  : "${SECONDMATE_PROJECTS:=}"
elif [ "$KIND" = scout ]; then
  MODE=
  YOLO=
fi

# Resolve the optional default-off W3C trace context (bin/fm-trace-context-lib.sh,
# docs/configuration.md): the one carrier both recorded in meta and injected into
# the pane, so an observer reads exactly what the child receives. Empty only when
# disabled or on entropy/validation failure. Reuses this task's already-recorded
# value on relaunch; any other spawn roots a fresh trace, never adopting this
# process's own ambient TRACEPARENT, so each routed task is its own trace
# boundary even under a persistent supervisor. Never aborts the spawn and adds
# only the cost of reading a few bytes of entropy.
#
# The session-start path owns input resolution. Spawn consumes only the frozen
# home-session state and reuses it for the carrier and Secondmate launch prefix.
#
# A remote secondmate launch is the one case where this process is not the home
# that owns the task's identity: the parent home resolved and will record the
# carrier, and this host only delivers it. The validated --traceparent value
# then IS the decision, so the enablement snapshot handed to the new Secondmate
# agrees with the carrier it receives exactly as on the local path.
if [ "$TRACEPARENT_SET" -eq 1 ]; then
  SPAWN_TRACE_EFFECTIVE=on
  SPAWN_TRACEPARENT=$TRACEPARENT_ARG
else
  SPAWN_TRACE_EFFECTIVE=$(fm_trace_context_session_effective "$STATE/.trace-context-effective")
  if [ "$SPAWN_TRACE_EFFECTIVE" = on ]; then
    SPAWN_TRACEPARENT=$(FM_TRACE_CONTEXT=on fm_trace_context_resolve "$CONFIG" "$STATE/$ID.meta" || true)
  else
    SPAWN_TRACEPARENT=
  fi
fi

META_WINDOW=$T
[ "$BACKEND" = orca ] && META_WINDOW=$W
SPAWN_GEN="s$(date +%s).${BASHPID:-$$}.$RANDOM"
SPAWN_META_PATH="$STATE/$ID.meta"
if [ "$SPAWN_META_LOCK_HELD" != 1 ]; then
  SPAWN_META_LOCK=$(fm_meta_lock_path "$STATE/$ID.meta") || exit 1
  fm_lock_acquire_wait "$SPAWN_META_LOCK"
  SPAWN_META_LOCK_HELD=1
fi
if [ "$RELAUNCH" -eq 1 ]; then
  SPAWN_META_TMP="$STATE/.$ID.meta.relaunch.${BASHPID:-$$}"
else
  SPAWN_META_TMP="$STATE/.$ID.meta.spawn.${BASHPID:-$$}"
  SPAWN_FRESH_COMMIT_PENDING=1
fi
SPAWN_META_PATH=$SPAWN_META_TMP
preserve_relaunch_meta() {
  awk -F= '
    BEGIN {
      split("window endpoint_task_id worktree project harness kind mode yolo tasktmp model effort busy_gen spawn_gen traceparent backend herdr_session herdr_workspace_id herdr_tab_id herdr_pane_id herdr_terminal_id zellij_session zellij_tab_id zellij_pane_id orca_worktree_id terminal cmux_workspace_id cmux_surface_id home projects control_relaunch_tx pi_posture", keys, " ")
      for (i in keys) owned[keys[i]] = 1
    }
    !($1 in owned)
  ' "$RELAUNCH_META"
}
{
  echo "window=$META_WINDOW"
  echo "endpoint_task_id=$ID"
  echo "worktree=$WT"
  echo "project=$PROJ_ABS"
  echo "harness=$HARNESS"
  echo "kind=$KIND"
  [ -z "$MODE" ] || echo "mode=$MODE"
  [ -z "$YOLO" ] || echo "yolo=$YOLO"
  printf 'tasktmp=%s\n' "$TASK_TMP"
  echo "model=${MODEL:-default}"
  echo "effort=${EFFORT:-default}"
  [ -z "$PI_POSTURE" ] || echo "pi_posture=$PI_POSTURE"
  [ -z "${BUSY_GEN:-}" ] || echo "busy_gen=$BUSY_GEN"
  echo "spawn_gen=$SPAWN_GEN"
  # Default-off writes no traceparent= line.
  # backend= is written only for a non-default (non-tmux) backend, so the
  # default path's meta stays byte-identical (absent backend= means tmux;
  # data/fm-backend-design-d7's P1 compatibility contract).
  [ "$BACKEND" = tmux ] || echo "backend=$BACKEND"
  if [ "$BACKEND" = herdr ]; then
    echo "herdr_session=$HERDR_SES"
    echo "herdr_workspace_id=$HERDR_WORKSPACE_ID"
    echo "herdr_tab_id=$HERDR_TAB_ID"
    echo "herdr_pane_id=$HERDR_PANE_ID"
    [ "$KIND" = secondmate ] || echo "herdr_terminal_id=$HERDR_TERMINAL_ID"
  fi
  if [ "$BACKEND" = zellij ]; then
    echo "zellij_session=$ZELLIJ_SES"
    echo "zellij_tab_id=$ZELLIJ_TAB_ID"
    echo "zellij_pane_id=$ZELLIJ_PANE_ID"
  fi
  if [ "$BACKEND" = orca ]; then
    echo "orca_worktree_id=$ORCA_WORKTREE_ID"
    echo "terminal=$ORCA_TERMINAL"
  fi
  if [ "$BACKEND" = cmux ]; then
    echo "cmux_workspace_id=$CMUX_WORKSPACE_ID"
    echo "cmux_surface_id=$CMUX_SURFACE_ID"
  fi
  if [ "$KIND" = secondmate ]; then
    echo "home=$PROJ_ABS"
    echo "projects=$SECONDMATE_PROJECTS"
  fi
  if [ "$RELAUNCH" -eq 1 ]; then
    preserve_relaunch_meta
  fi
  if [ "$SPAWN_CONTROL_PARENT" = 1 ] && [ -n "${FM_CONTROL_RELAUNCH_TX:-}" ]; then
    echo "control_relaunch_tx=$FM_CONTROL_RELAUNCH_TX"
  fi
} > "$SPAWN_META_PATH" || {
  echo "error: task record for $ID could not be prepared at $SPAWN_META_PATH" >&2
  exit 1
}
if [ "$RELAUNCH" -eq 0 ]; then
  if ! spawn_publish_task_meta; then
    echo "error: task record for $ID could not be published ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    exit 1
  fi
  SPAWN_META_TMP=
fi

# Fuse the backlog In-flight transition into the publication that just created
# the record (bin/fm-backlog-transition-lib.sh owns the invariant). It runs under
# this task's own meta lock, so a steer or teardown racing the same id stays
# serialized exactly as before. The call itself is deferred to the final commit
# point below so every earlier launch-delivery failure remains unwindable.
spawn_commit_backlog_transition() {
  [ "$BACKLOG_TRANSITION" = 1 ] || return 0
  fm_backlog_atomic_transition dispatch "$STATE/$ID.meta" "$DATA" "$ID" "$STATE"
}

# The deferred-signal exit path's preservation report. A claim about preserved
# state is only trustworthy if that state is read back after the commit: the
# commit's own exit status has been observed to agree with a row that did not
# actually move (fm-yi4j evidence, 2026-09-05). This re-reads the paired record
# and the backlog row under the same per-task lock as the commit, repairs a row
# the commit believed it moved, and sets SPAWN_PRESERVED_CLAIM to exactly what
# was verified or attempted - never intent phrased as outcome.
spawn_report_preserved_state() {
  local repair_error=
  if ! fm_backlog_record_present "$STATE/$ID.meta" "task record" "$STATE"; then
    SPAWN_PRESERVED_CLAIM="preservation could not be verified: its paired task record is missing; close out its backlog item by hand"
    return 1
  fi
  if ! fm_backlog_row_probe "$DATA" "$ID"; then
    if [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
      SPAWN_PRESERVED_CLAIM="preservation could not be verified: its backlog item was not found; close out its paired task record by hand"
    else
      SPAWN_PRESERVED_CLAIM="preservation could not be verified: its backlog item state is unreadable (${FM_BACKLOG_ROW_ERROR:-no error recorded}); close out its paired task record and backlog item by hand"
    fi
    return 1
  fi
  if [ "$FM_BACKLOG_ROW_STATE" = "in_flight no no" ]; then
    SPAWN_PRESERVED_CLAIM="verified preserved: its paired task record is present and its backlog item is In flight"
    return 0
  fi
  # The commit reported success, but the row does not read back In flight:
  # move it now under the same lock and verify the result before naming it.
  fm_backlog_start "$DATA" "$ID" || repair_error=$FM_BACKLOG_TRANSITION_ERROR
  if [ -z "$repair_error" ] \
     && fm_backlog_row_probe "$DATA" "$ID" \
     && [ "$FM_BACKLOG_ROW_STATE" = "in_flight no no" ]; then
    SPAWN_PRESERVED_CLAIM="its backlog item did not read back In flight after the commit; it was moved to In flight now and verified, together with its paired task record"
    return 0
  fi
  SPAWN_PRESERVED_CLAIM="preservation could not be verified: its backlog item reads ${FM_BACKLOG_ROW_STATE:-unreadable}${repair_error:+, and moving it to In flight failed ($repair_error)}; close out its paired task record and backlog item by hand"
  return 1
}

if [ "$RELAUNCH" -eq 1 ]; then
  if ! spawn_publish_task_meta; then
    echo "error: replacement task record for $ID could not be published ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    exit 1
  fi
  RELAUNCH_REPLACEMENT_PENDING=0
  SPAWN_META_PUBLISH_STARTED=0
  SPAWN_META_TMP=
fi
# A dispatch or relaunch keeps the per-task meta lock through launch delivery.
# The backlog mutation is deliberately the final fallible commit below, so
# teardown cannot remove a relaunched record while its replacement worker is
# still being delivered, cannot observe or complete a fresh provisional record
# between its state check and `tasks-axi start`, and a delivery failure cannot
# follow a committed In-flight transition.
# Fresh dispatch releases here; relaunch already released after re-entry.
if [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
  SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=0
  fm_lock_release "$SPAWN_TREEHOUSE_PROJECT_LOCK"
fi
if [ "$SPAWN_TASK_SET_LOCK_HELD" = 1 ]; then
  # The record is published, so this task is now part of the set a teardown
  # enumerates and locks per task. The set lock is only needed across that
  # publication.
  SPAWN_TASK_SET_LOCK_HELD=0
  fm_lock_release "$SPAWN_TASK_SET_LOCK"
fi
"$SCRIPT_DIR/fm-home-summary-refresh.sh" --best-effort || true
[ "$BACKEND" = orca ] && ORCA_ABORT_CLEANUP=0

sq_brief=$(shell_quote "$BRIEF")
sq_turnend=$(shell_quote "$TURNEND")
sq_piext=$(shell_quote "$STATE/$ID.pi-ext.ts")
sq_piturnend=$(shell_quote "$PROJ_ABS/.pi/extensions/fm-primary-turnend-guard.ts")
sq_piwatch=$(shell_quote "$PROJ_ABS/.pi/extensions/fm-primary-pi-watch.ts")
sq_ompext=$(shell_quote "$STATE/$ID.omp-ext.ts")
sq_ompcfg=$(shell_quote "${OMP_WORKER_CFG:-$FM_ROOT/.omp/fm-worker-overlay.yml}")
sq_opinput=$(shell_quote "$FM_ROOT/bin/fm-operational-input.sh")
sq_worktree=$(shell_quote "$WT")
sq_delivery_root=$(shell_quote "$FM_ROOT")
sq_delivery_shims=$(shell_quote "$FM_ROOT/bin/fm-delivery-shims")
# Fresh spawns and control relaunches share this resolution boundary. A caller
# may already carry a guarded PATH, including another checkout's shims. Search
# physical directories outside every delivery-shim directory, and also reject
# individual symlinks into one. Do not trust inherited FM_REAL_* values or the
# shell's command hash. Perl/Cwd is already a required Firstmate dependency.
spawn_real_delivery_tool() {
  perl -MCwd=abs_path -MFile::Basename=dirname,basename -e '
    my ($tool) = @ARGV;
    for my $entry (split /:/, $ENV{PATH}, -1) {
      my $dir = abs_path(length($entry) ? $entry : ".");
      next unless defined($dir) && -d $dir;
      next if basename($dir) eq "fm-delivery-shims";
      my $candidate = "$dir/$tool";
      next unless -f $candidate && -x $candidate;
      my $real = abs_path($candidate);
      next unless defined($real);
      next if basename(dirname($real)) eq "fm-delivery-shims";
      print "$candidate\n";
      exit 0;
    }
    exit 1;
  ' "$1"
}
REAL_GH_AXI=$(spawn_real_delivery_tool gh-axi || true)
REAL_GH=$(spawn_real_delivery_tool gh || true)
REAL_GIT=$(spawn_real_delivery_tool git || true)
sq_real_gh_axi=$(shell_quote "$REAL_GH_AXI")
sq_real_gh=$(shell_quote "$REAL_GH")
sq_real_git=$(shell_quote "$REAL_GIT")
MODELFLAG=$(model_flag_for_harness "$HARNESS" "$MODEL")
EFFORTFLAG=$(effort_flag_for_harness "$HARNESS" "$EFFORT" "$MODEL") || exit 1
LAUNCH=${LAUNCH//__MODELFLAG__/$MODELFLAG}
LAUNCH=${LAUNCH//__EFFORTFLAG__/$EFFORTFLAG}
LAUNCH=${LAUNCH//__PIPOSTURE__/$PI_POSTURE_FLAGS}
LAUNCH=${LAUNCH//__CLAUDEPERMFLAG__/$CLAUDE_PERM_FLAG}
spawn_apply_codex_tier() {
  [ "$HARNESS" = codex ] && [ "$RAW_LAUNCH" -eq 0 ] || return 0
  local codex_command=codex codex_tier_flags='' codex_tier_reason=$codex_tier_result
  local checked_config=$codex_tier_result checked_model='' codex_env_name
  if [[ "$checked_config" = *$'\n'model\ * ]]; then
    checked_model=${checked_config##*$'\n'model }
    checked_config=${checked_config%$'\n'model *}
  fi
  if [ "$RELAUNCH" -eq 1 ]; then
    codex_command=$(shell_quote "$TARGET_BIN")
  fi
  case "$checked_config" in
    fast|fast$'\n'credit-cap\ *)
      if [ "$RELAUNCH" -eq 1 ] && [ "$TARGET_BIN" != "$codex_tier_bin" ]; then
        codex_tier_reason='the replacement Codex executable differs from the checked executable'
      else
        codex_tier_reason=$("$SCRIPT_DIR/fm-codex-tier-launch.sh" --recheck \
          "$codex_tier_file" "$STATE_REAL" "$checked_config") || codex_tier_reason='Codex preflight recheck failed'
      fi
      if [ -z "$codex_tier_reason" ]; then
        codex_command=/usr/bin/env
        for codex_env_name in "${codex_launch_env_overrides[@]}"; do
          codex_command+=" -u $codex_env_name"
        done
        codex_command+=" CODEX_HOME=$(shell_quote "$codex_tier_home") $(shell_quote "$codex_tier_bin")"
        codex_tier_flags='--enable fast_mode -c '\''service_tier="fast"'\'' -c '\''model_provider="openai"'\'' '
        codex_tier_flags+="$(model_flag_for_harness codex "$checked_model")"
      fi
      ;;
  esac
  if [ -n "$codex_tier_reason" ]; then
    codex_tier_flags='-c '\''service_tier="default"'\'' '
    printf 'notice: codex fast mode skipped (%s); launching in standard mode\n' "$codex_tier_reason" >&2
  fi
  LAUNCH=${LAUNCH//__CODEXCOMMAND__/"$codex_command"}
  LAUNCH=${LAUNCH//__CODEXTIERFLAGS__/"$codex_tier_flags"}
}
if [ "$KIND" = secondmate ]; then
  spawn_apply_codex_tier
fi
if [ "$HARNESS" = rovo ]; then
  ROVOCONFIGOVERRIDE=$(rovo_config_override_flag "$EFFORT" "$DATA" "$STATE" "$ID") || {
    echo "error: could not resolve this task's home paths for rovo's allowedExternalPaths grant" >&2
    exit 1
  }
  LAUNCH=${LAUNCH//__ROVOCONFIGOVERRIDE__/$ROVOCONFIGOVERRIDE}
fi
LAUNCH=${LAUNCH//__BRIEF__/$sq_brief}
LAUNCH=${LAUNCH//__TURNEND__/$sq_turnend}
LAUNCH=${LAUNCH//__PIEXT__/$sq_piext}
LAUNCH=${LAUNCH//__PITURNEND__/$sq_piturnend}
LAUNCH=${LAUNCH//__PIWATCH__/$sq_piwatch}
LAUNCH=${LAUNCH//__OMPEXT__/$sq_ompext}
LAUNCH=${LAUNCH//__OMPWORKERCFG__/$sq_ompcfg}
LAUNCH=${LAUNCH//__OPINPUT__/$sq_opinput}
case "$HARNESS" in
  pi|pi-signed) LAUNCH=${LAUNCH//__PIBIN__/"$(shell_quote "$PI_BIN")"} ;;
  cursor) LAUNCH=${LAUNCH//__CURSORBIN__/"$(shell_quote "$CURSOR_BIN")"} ;;
  gemini) LAUNCH=${LAUNCH//__GEMINISETTINGS__/"$(shell_quote "$STATE_REAL/$ID.gemini-settings.json")"} ;;
  omp) LAUNCH=${LAUNCH//__OMPBIN__/"$(shell_quote "$OMP_BIN")"} ;;
  agy)
    LAUNCH=${LAUNCH//__AGYBIN__/"$(shell_quote "$AGY_BIN")"}
    LAUNCH=${LAUNCH//__AGYHOOKS__/"$(shell_quote "$STATE_REAL/$ID.agy-hooks")"}
    ;;
esac
LAUNCH=${LAUNCH//__WORKTREE__/$sq_worktree}
raw_harness_unset=
case "$HARNESS" in
  claude|codex|opencode|pi|pi-signed|grok|kimi|gemini|muse|rovo|agy)
    if [ "$SECONDMATE_OWNER_WRAPPER" -eq 1 ] && [ "$RAW_LAUNCH" -eq 1 ]; then
      raw_harness_unset=' CURSOR_AGENT CURSOR_INVOKED_AS GEMINI_CLI'
    else
      LAUNCH="env -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GEMINI_CLI $LAUNCH"
    fi
    ;;
esac
# Crewmate panes are created by a long-lived tmux/herdr daemon that does not
# inherit firstmate's current environment, so a bare `claude` in the pane falls
# back to the default ~/.claude store even when firstmate itself runs under a
# different CLAUDE_CONFIG_DIR (for example a work-vs-personal subscription split).
# Forward firstmate's own resolved store onto the claude launch so the crewmate
# uses the same credential/config firstmate is authenticated with. Only when set;
# an unset value is the single-store default and needs no prefix.
if [ "$HARNESS" = claude ] && [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
  LAUNCH="CLAUDE_CONFIG_DIR=$(shell_quote "$CLAUDE_CONFIG_DIR") $LAUNCH"
fi
if [ "$KIND" != secondmate ] && [ "$DELIVERY_POLICY_PRESENT" -eq 1 ]; then
  LAUNCH="FM_DELIVERY_GUARD_ROOT=$sq_delivery_root FM_REAL_GH_AXI=$sq_real_gh_axi FM_REAL_GH=$sq_real_gh FM_REAL_GIT=$sq_real_git PATH=$sq_delivery_shims:\$PATH $LAUNCH"
fi
if [ "$KIND" = secondmate ]; then
  sq_home=$(shell_quote "$PROJ_ABS")
  sq_primary_home=$(shell_quote "$FM_HOME")
  # Keep this in step with fm_supervision_model (bin/fm-wake-lib.sh): Claude's
  # Stop auto-arm and Cursor's stop-hook park both run the watcher only BETWEEN
  # turns, so a fresh beacon with no live watcher is their healthy mid-turn state.
  # Pi and pi-signed secondmates previously received persistent here and now
  # receive extension to match fm_supervision_model's own table, so their pull
  # guard tolerates the extension hand-off exactly as a Pi primary does.
  case "$HARNESS" in
    claude|cursor) supervision_model=autoarm ;;
    pi|pi-signed|omp) supervision_model=extension ;;
    *) supervision_model=persistent ;;
  esac
  # Deliver the primary's EFFECTIVE trace-context decision as a normalized on/off
  # literal (never the raw FM_TRACE_CONTEXT string) so a FM_TRACE_CONTEXT override
  # on the primary reaches the secondmate's OWN workers, not just the copied
  # config/trace-context file: otherwise off would not disable them and on would
  # not enable them across the launch boundary (bin/fm-trace-context-lib.sh header).
  # Reuse the single frozen decision from the carrier resolution above so the
  # injected carrier and this on/off snapshot are guaranteed to agree.
  if [ "$SECONDMATE_OWNER_WRAPPER" -eq 1 ]; then
    if [ "$RAW_LAUNCH" -eq 0 ]; then LAUNCH="exec env $LAUNCH"; fi
    LAUNCH="$(shell_quote "$PROJ_ABS/bin/fm-session-launch.sh") -- /bin/bash -c $(shell_quote "$LAUNCH")"
  fi
  LAUNCH="FM_ROOT_OVERRIDE= FM_STATE_OVERRIDE= FM_DATA_OVERRIDE= FM_PROJECTS_OVERRIDE= FM_CONFIG_OVERRIDE= FM_PUBLIC_FOLLOWUP_PRIMARY_HOME=$sq_primary_home FM_HOME=$sq_home FM_TRACE_CONTEXT=$SPAWN_TRACE_EFFECTIVE FM_SUPERVISION_MODEL=$supervision_model $LAUNCH"
fi
_fm_wake_require_classify || exit 1
reserved_key_prefixes=${FM_CLASSIFY_RESERVED_KEY_PREFIXES:-$FM_CLASSIFY_RESERVED_KEY_PREFIXES_DEFAULT}
LAUNCH="unset FM_SESSION_OWNER_ID FM_SESSION_OWNER_HOME FM_SESSION_OWNER_PID FM_SESSION_OWNER_START FM_SESSION_OWNER_KIND FM_BOOTSTRAP_NETWORK_LOCK_PID FM_BOOTSTRAP_NETWORK_LOCK_GEN FM_BOOTSTRAP_NETWORK_WORKER_PID FM_BOOTSTRAP_NETWORK_WORKER_START FM_TIMEOUT_STARTUP_SCOPE$raw_harness_unset; export FM_CLASSIFY_RESERVED_KEY_PREFIXES=$(shell_quote "$reserved_key_prefixes"); $LAUNCH"
if [ -z "$SPAWN_TRACEPARENT" ] && [ "$RELAUNCH" -eq 1 ]; then
  LAUNCH="unset TRACEPARENT; $LAUNCH"
fi

spawn_record_traceparent() {
  local meta="$STATE/$ID.meta" status=0 acquired=0
  # Fresh publication still owns the lock. Relaunch deliberately uses a short
  # independent critical section so other metadata interfaces can serialize.
  if [ "$SPAWN_META_LOCK_HELD" != 1 ]; then
    SPAWN_META_LOCK=$(fm_meta_lock_path "$meta") || return 1
    fm_lock_acquire_wait "$SPAWN_META_LOCK"
    SPAWN_META_LOCK_HELD=1
    acquired=1
  fi
  SPAWN_META_TMP="$STATE/.$ID.meta.trace.${BASHPID:-$$}"
  if [ ! -f "$meta" ] || [ ! -w "$meta" ] \
     || ! awk -F= '$1 != "traceparent"' "$meta" > "$SPAWN_META_TMP" \
     || ! printf 'traceparent=%s\n' "$SPAWN_TRACEPARENT" >> "$SPAWN_META_TMP" \
     || ! fm_backlog_atomic_transition publish "$SPAWN_META_TMP" "$meta" "task record" "$STATE"; then
    status=1
    rm -f "$SPAWN_META_TMP" 2>/dev/null || true
  fi
  SPAWN_META_TMP=
  if [ "$acquired" = 1 ]; then
    fm_lock_release "$SPAWN_META_LOCK" || status=1
    SPAWN_META_LOCK_HELD=0
  fi
  return "$status"
}

# Export GOTMPDIR into the crewmate's pane shell so the agent and every child
# process (go build, go test, ...) inherit it. Sent before the launch command so
# the env is set when the agent starts; the brief sleep lets the export land.
if ! spawn_task_tmp_is_current; then
  echo "error: task $ID's temporary directory changed before launch delivery" >&2
  exit 1
fi
SPAWN_TASK_TMP_HANDED_OFF=1
spawn_send_text_line "$T" "export GOTMPDIR=$(printf '%q' "$TASK_TMP/gotmp")"
# Mark the pane as a task worker so bin/fm-test-run.sh can refuse to run the
# suite in the repository's primary checkout. Ship and scout workers are the
# ones assigned an isolated worktree; a secondmate runs its own home instead.
# The id reached a validated bare-slug charset above, so it carries no shell
# syntax of its own.
if [ "$KIND" = ship ] || [ "$KIND" = scout ]; then
  spawn_send_text_line "$T" "export FM_TASK_ID=$ID"
fi
# The repository delivery guard is inert while this home configures no policy,
# so an unconfigured home keeps its unguarded PATH exactly as before.
if [ "$KIND" != secondmate ] && [ "$DELIVERY_POLICY_PRESENT" -eq 1 ]; then
  spawn_send_text_line "$T" "export FM_DELIVERY_GUARD_ROOT=$sq_delivery_root FM_REAL_GH_AXI=$sq_real_gh_axi FM_REAL_GH=$sq_real_gh FM_REAL_GIT=$sq_real_git PATH=$sq_delivery_shims:\$PATH"
fi
# Send through the exact channel that already ships GOTMPDIR, so every backend
# and harness - ship, scout, and secondmate - gets it before launch. Skipped
# entirely when trace context is off.
if [ -n "$SPAWN_TRACEPARENT" ]; then
  if spawn_send_text_line "$T" "export TRACEPARENT=$SPAWN_TRACEPARENT"; then
    if ! spawn_record_traceparent; then
      LAUNCH="unset TRACEPARENT; $LAUNCH"
    fi
  else
    TRACE_SEND_STATUS=$?
    if [ "$TRACE_SEND_STATUS" -eq 2 ]; then
      echo "error: trace-context input could not be cleared for $W; refusing to append the launch command" >&2
      exit 1
    fi
    LAUNCH="unset TRACEPARENT; $LAUNCH"
  fi
fi
sleep 0.3
if [ "$KIND" != secondmate ]; then
  spawn_apply_codex_tier
fi
if [ "$LAUNCH_ENV_ENABLED" = 1 ]; then
  LAUNCH_ENV_PREFIX='/usr/bin/env -i'
  for env_name in HOME PATH USER LOGNAME SHELL TERM COLORTERM LANG LC_ALL LC_CTYPE \
    TMPDIR TMP TEMP GOTMPDIR TMUX TMUX_PANE HERDR_ENV HERDR_SESSION HERDR_SOCKET_PATH \
    HERDR_PANE_ID CMUX_WORKSPACE_ID CMUX_SURFACE_ID CMUX_TAB_ID CMUX_PANEL_ID \
    CMUX_SOCKET_PATH ZELLIJ ZELLIJ_SESSION_NAME ZELLIJ_PANE_ID FM_ZELLIJ_SESSION \
    FM_TASK_ID \
    $LAUNCH_ENV_NAMES; do
    # Only validated names enter shell syntax. Values expand once, quoted, in
    # the pane shell and never become source text or spawn-process snapshots.
    # shellcheck disable=SC2016
    printf -v env_arg '${%s+"%s=$%s"}' "$env_name" "$env_name" "$env_name"
    LAUNCH_ENV_PREFIX="$LAUNCH_ENV_PREFIX $env_arg"
  done
  if [ -n "$SPAWN_TRACEPARENT" ]; then
    # shellcheck disable=SC2016
    LAUNCH_ENV_PREFIX="$LAUNCH_ENV_PREFIX "'${TRACEPARENT+"TRACEPARENT=$TRACEPARENT"}'
  fi
  LAUNCH="$LAUNCH_ENV_PREFIX /bin/sh -c $(shell_quote "$LAUNCH")"
fi
spawn_send_literal "$T" "$LAUNCH"
sleep 0.3
if [ "${HERDR_PROJECTED:-0}" -eq 1 ]; then
  HERDR_PROJECTION_ABORT_CLEANUP=0
  spawn_herdr_presentation_order_lock_release
fi
spawn_send_key "$T" Enter
if [ "$HARNESS" = kimi ]; then
  if ! kimi_wait_for_ready; then
    kimi_spawn_fail "kimi did not show a verified ready signal before brief delivery"
    exit 1
  fi
  KIMI_POINTER="Read the brief at $BRIEF_REAL and follow it exactly."
  KIMI_SUBMIT_RETRIES=${FM_KIMI_SUBMIT_RETRIES:-3}
  KIMI_SUBMIT_SLEEP=${FM_KIMI_SUBMIT_SLEEP:-${FM_KIMI_POLL_INTERVAL:-0.5}}
  KIMI_SUBMIT_SETTLE=${FM_KIMI_SUBMIT_SETTLE:-0}
  if ! KIMI_SUBMIT_VERDICT=$(fm_backend_send_text_submit \
      "$BACKEND" "$T" "$KIMI_POINTER" "$KIMI_SUBMIT_RETRIES" \
      "$KIMI_SUBMIT_SLEEP" "$KIMI_SUBMIT_SETTLE" "$W"); then
    kimi_spawn_fail "kimi brief pointer could not be submitted"
    exit 1
  fi
  if [ "$KIMI_SUBMIT_VERDICT" = send-failed ]; then
    kimi_spawn_fail "kimi brief pointer could not be submitted"
    exit 1
  fi
  if ! kimi_wait_for_delivery; then
    kimi_spawn_fail "kimi brief pointer delivery was not confirmed"
    exit 1
  fi
fi
if [ "$HARNESS" = rovo ]; then
  if ! rovo_wait_for_ready; then
    rovo_spawn_fail "rovo did not show a verified ready signal before brief delivery in window $T"
    exit 1
  fi
  ROVO_POINTER="Read the brief at $BRIEF_REAL and carry out its instructions. For each status report, use your native file tool to append one line to $STATE_REAL/$ID.status. Follow the brief's status format and key rules. For any [key=<slug>], avoid these reserved key prefixes (whitespace-separated): \`$reserved_key_prefixes\`"
  ROVO_SUBMIT_RETRIES=${FM_ROVO_SUBMIT_RETRIES:-3}
  ROVO_SUBMIT_SLEEP=${FM_ROVO_SUBMIT_SLEEP:-${FM_ROVO_POLL_INTERVAL:-0.5}}
  ROVO_SUBMIT_SETTLE=${FM_ROVO_SUBMIT_SETTLE:-0}
  if ! ROVO_SUBMIT_VERDICT=$(fm_backend_send_text_submit \
      "$BACKEND" "$T" "$ROVO_POINTER" "$ROVO_SUBMIT_RETRIES" \
      "$ROVO_SUBMIT_SLEEP" "$ROVO_SUBMIT_SETTLE" "$W"); then
    rovo_spawn_fail "rovo brief pointer could not be submitted into window $T"
    exit 1
  fi
  if [ "$ROVO_SUBMIT_VERDICT" = send-failed ]; then
    rovo_spawn_fail "rovo brief pointer could not be submitted into window $T"
    exit 1
  fi
  if ! rovo_wait_for_delivery; then
    rovo_spawn_fail "rovo brief pointer delivery was not confirmed in window $T"
    exit 1
  fi
fi
if [ "$KIND" = secondmate ] && [ "${FM_SKIP_SECONDMATE_INHERIT:-0}" != 1 ]; then
  if ! fm_config_reread_discard_pending "$PROJ_ABS" "$ID" "$FM_HOME"; then
    if fm_config_reread_quarantine_pending "$PROJ_ABS" "$ID" "$FM_HOME"; then
      echo "CONFIG_REREAD: secondmate $ID: quarantined pre-relaunch generations after cleanup failure (destination=$PROJ_ABS/state/.fm-inherited-config-reread-quarantine source=$FM_HOME/state/.fm-inherited-config-reread-quarantine)" >&2
    else
      echo "CONFIG_REREAD: secondmate $ID: cleanup failed; pre-relaunch generations were force-cleared where possible (destination=$PROJ_ABS source=$FM_HOME)" >&2
    fi
  fi
fi

# This is the commit point: all endpoint and harness delivery that can reject
# the spawn has succeeded. Re-read and transition while holding the same
# per-task lock as metadata publication, then and only then report success.
if [ "$SPAWN_META_LOCK_HELD" != 1 ]; then
  SPAWN_META_LOCK=$(fm_meta_lock_path "$STATE/$ID.meta") || exit 1
  fm_lock_acquire_wait "$SPAWN_META_LOCK"
  SPAWN_META_LOCK_HELD=1
fi
SPAWN_DEFERRED_SIGNAL=
if [ "$BACKLOG_TRANSITION" = 1 ]; then
  trap 'SPAWN_DEFERRED_SIGNAL=HUP' HUP
  trap 'SPAWN_DEFERRED_SIGNAL=INT' INT
  trap 'SPAWN_DEFERRED_SIGNAL=TERM' TERM
fi
SPAWN_BACKLOG_COMMIT_STATUS=0
# Both the commit and its preservation read-back run under this task's meta
# lock, so an unresponsive tasks-axi there would hold the lock - and every
# lifecycle operation waiting on it - open ended, with even the deferred
# signals parked in a trap. Bound each invocation
# (bin/fm-backlog-transition-lib.sh's fm_tasks_axi): a timed-out call
# fails through the ordinary error plumbing, and the interrupted exit path
# reports it as the reason the preservation could not be verified.
FM_TASKS_AXI_TIMEOUT=${FM_TASKS_AXI_TIMEOUT:-30}
if spawn_commit_backlog_transition; then
  SPAWN_FRESH_COMMIT_PENDING=0
else
  SPAWN_BACKLOG_COMMIT_STATUS=$?
  if spawn_commit_backlog_transition; then
    SPAWN_BACKLOG_COMMIT_STATUS=0
    SPAWN_FRESH_COMMIT_PENDING=0
  fi
fi
if [ "$SPAWN_BACKLOG_COMMIT_STATUS" -ne 0 ]; then
  if [ "$RELAUNCH" -eq 0 ]; then
    if spawn_fresh_commit_rollback && [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ]; then
      echo "error: task $ID's backlog item could not be moved to In flight ($FM_BACKLOG_TRANSITION_ERROR); its record was removed - close out endpoint $T and local copy $WT by hand, then re-run the spawn" >&2
    else
      echo "error: task $ID's backlog item could not be moved to In flight ($FM_BACKLOG_TRANSITION_ERROR), and failed-dispatch cleanup is incomplete; inspect $STATE/$ID.meta, the busy state, endpoint $T, and local copy $WT before retrying" >&2
    fi
  else
    echo "error: task $ID was republished but its backlog item could not be moved to In flight ($FM_BACKLOG_TRANSITION_ERROR); fix the backlog and re-run the relaunch" >&2
  fi
fi
trap - HUP INT TERM
if [ "$SPAWN_BACKLOG_COMMIT_STATUS" -ne 0 ]; then
  exit "$SPAWN_BACKLOG_COMMIT_STATUS"
fi
if [ -n "$SPAWN_DEFERRED_SIGNAL" ]; then
  case "$SPAWN_DEFERRED_SIGNAL" in
    HUP) SPAWN_DEFERRED_SIGNAL_STATUS=129 ;;
    INT) SPAWN_DEFERRED_SIGNAL_STATUS=130 ;;
    TERM) SPAWN_DEFERRED_SIGNAL_STATUS=143 ;;
  esac
  # Keep deferring further signals so the read-back below cannot itself be
  # killed halfway through verifying or correcting the preserved state.
  trap 'SPAWN_DEFERRED_SIGNAL=$SPAWN_DEFERRED_SIGNAL' HUP INT TERM
  # Deliberately unguarded against errexit: a failed verification still set
  # the honest attempted-preservation claim the exit below reports.
  spawn_report_preserved_state || true
  trap - HUP INT TERM
  echo "error: spawn of $ID was interrupted after launch delivery began; $SPAWN_PRESERVED_CLAIM" >&2
  exit "$SPAWN_DEFERRED_SIGNAL_STATUS"
fi
fm_lock_release "$SPAWN_META_LOCK"
SPAWN_META_LOCK_HELD=0

SPAWN_DELIVERY=
[ -z "$MODE" ] || SPAWN_DELIVERY=" mode=$MODE yolo=$YOLO"
echo "spawned $ID harness=$HARNESS kind=$KIND$SPAWN_DELIVERY window=$META_WINDOW worktree=$WT"
