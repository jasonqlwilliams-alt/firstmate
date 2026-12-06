# Herdr runtime backend

Herdr is an agent-native terminal backend with native per-pane agent state and push events.
Firstmate requires Herdr protocol 14 or newer; broad backend verification covers versions 0.7.1, 0.7.3, 0.7.4, 0.7.5, and 0.8.0, while protocol-16 features remain gated by availability.
Default-on presentation spaces have a higher floor of Herdr 0.8.0 for the reason given under [Presentation spaces](#presentation-spaces).
Herdr provides the terminal session while Treehouse continues to provide task worktrees.
[`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend) owns shared backend selection and metadata semantics.

## Setup

Pick Herdr when you want native busy, idle, and blocked state and accept the active limits below.

Prerequisites:

- Herdr protocol 14 or newer, installed from [herdr.dev](https://herdr.dev).
- `jq` for JSON responses.
- The universal harness and toolchain requirements in [`configuration.md`](configuration.md#toolchain).
- `python3` only for optional protocol-16 presentation-space ordering and native event subscription.

Herdr is dual-licensed AGPL-3.0-or-later or commercial.
Firstmate invokes its CLI as a separate process.

Select Herdr with local `config/backend` containing `herdr`, `FM_BACKEND=herdr` for one launch, or an explicit request to Firstmate.
A remote second-mate agent is the one case with no choice: it always runs on Herdr, and [`remote-secondmates.md`](remote-secondmates.md) owns that requirement and the readiness its host must meet.
It is also auto-detected when the primary runs natively under `HERDR_ENV=1` and is not inside tmux.
A tmux pane nested inside Herdr resolves to tmux because the innermost multiplexer wins.
An auto-detected Herdr spawn prints an opt-out notice.

Spawn stops before creating a Herdr container or acquiring a task worktree when `herdr`, `jq`, or the protocol floor is unavailable.
No separate first-run provisioning is required.

The required CI lane uses the pinned installers in [`bin/fm-install-herdr.sh`](../bin/fm-install-herdr.sh) and [`bin/fm-install-treehouse.sh`](../bin/fm-install-treehouse.sh).
Those script headers own release assets, checksums, download bounds, and post-install gates.
The lane includes the [detached-pane lease regression](../tests/fm-treehouse-lease-safety.test.sh), which uses a simulated terminal and requires real Treehouse with `--root` and lease repair support.
Real harness credential tests remain opt-in rather than part of default CI.

## Client selection

Each operation routed through the adapter's session-scoped CLI helper starts with the first `herdr` on `PATH` unless that session has already selected another client.
A host can carry more than one client, such as a self-updated copy in `~/.local/bin` beside a package-managed one, and a client older than the running server can receive error code `protocol_mismatch` on operational commands.
On that refusal the adapter reads `status --json --session <name>` from each distinct `herdr` on `PATH` in order, adopts the first one the running server reports compatible, and retries the command on it once.
The choice is reused only for later calls to the same session in that process; another session starts with the `PATH` default, and a later mismatch forces selection again so a changed server can return to that default.
Ordinary adapter operations make no selection read on the happy path, status that supplies neither `.server.compatible` nor both client and server protocols leaves compatibility unknown, and no other failure triggers a reselection.
`fm-remote-doctor.sh` reports the client selected for the remote session.
Removing or upgrading the shadowing client is the durable fix; `bin/backends/herdr.sh` "client selection" owns the mechanics.

## Watching and task containers

The ordinary topology puts one task tab per endpoint in the exact workspace of the Firstmate or secondmate that launches it.
When the launcher has no Herdr workspace to inherit, the adapter maintains one durable home-labeled workspace instead.
The primary home label is `firstmate`.
A secondmate home label is `2ndmate-<secondmate-id>`, derived from its validated `.fm-secondmate-home` marker.
A secondmate launched by the primary receives a narrowly scoped home override during container creation.

Attach to the selected named Herdr session and switch to the relevant home workspace to watch its task tabs.
Routine supervision uses `bin/fm-peek.sh <id>` and `FM_HOME=<home> bin/fm-send.sh <id> '<text>'` without attaching.

Workspace and tab creation use `--no-focus`.
The first workspace in a completely empty Herdr session must become focused because no prior target exists, but later task creation does not intentionally steal focus.

Herdr does not enforce workspace or tab label uniqueness, so a label can never decide where a worker goes.
Herdr 0.7.5 exports `HERDR_ENV`, `HERDR_PANE_ID`, `HERDR_SESSION`, `HERDR_SOCKET_PATH`, `HERDR_TAB_ID`, and `HERDR_WORKSPACE_ID` into every process it manages a pane for, and a Firstmate or secondmate agent's own commands inherit them.
Older injection shapes are unverified, so a claimed launcher pane without the injected socket identity cannot be trusted.
With presentation spaces disabled, a crewmate or scout is created in the exact workspace that identity currently resolves to, read live from Herdr rather than from the injected snapshot, so the worker always appears beside the agent that launched it.
Duplicate labels elsewhere in the session are irrelevant, and the globally focused workspace is never the target.
A `--secondmate` launch is the deliberate exception: it stands up that secondmate home's own workspace instead of joining the launcher's.

A claimed parent identity that cannot be resolved exactly stops the spawn before any worker endpoint exists, rather than falling back to a label search.
That covers a missing or unusable socket identity, a closed or unreadable launcher pane, a pane and tab that disagree about their workspace, a workspace missing from the session, and a pane belonging to another named session or Herdr server.
When relaunch recreates a missing task pane, it keeps the recorded worktree and places the new pane from the current launcher's verified identity, or in the home's workspace when there is no launcher pane; a stale or foreign launcher identity still refuses.

Firstmate running outside Herdr entirely has no launcher workspace to inherit, so its workers use this home's own labeled workspace, created on first use.
That path needs the home label to identify exactly one workspace: two workspaces sharing it are an unresolvable placement and refuse rather than adopting either.
Avoid naming a personal workspace `firstmate` or `2ndmate-<id>` for that reason, and because the adapter cannot distinguish that label collision from its own container.
An older secondmate workspace using `firstmate-<id>` is not migrated automatically; rename it manually before expecting new tasks or recovery to use it.
Recovery and list-live still scan the first workspace matching the home label, because they address panes they already recorded rather than choosing where new work goes.

Existing task operations use recorded endpoint ids and do not move a live task when labels change.
The per-home workspace is reused while it has task tabs.
Closing its last tab can remove the workspace, and the next spawn recreates it.

## Presentation spaces

Each new crewmate or scout is placed in a disposable one-task workspace by default, on Herdr 0.8.0 and newer.
A home opts out by writing `off` into local gitignored `config/herdr-presentation-spaces`, and forces the projection on by writing `on`.
An absent file leaves the choice to the version floor below, an empty file and the value `on` are both a deliberate opt-in, values are compared with whitespace stripped and case ignored, and an unrecognized value warns and follows the unconfigured default rather than failing a spawn over a purely visual setting.
The empty file is the historical presence-based opt-in form, so every home that had already enabled the projection stays enabled with no migration step, and no previously enabled home can be turned off by the default or by the floor.
A home that never created the file gains the projection at its next Herdr spawn on a supported release; that flip is deliberate, and it reaches only the Herdr backend because no other runtime backend has a projection path.

Projecting each task into its own workspace makes every default task cleanup a workspace-emptying removal, which is the only removal shape Herdr's pre-0.8.0 focus defect touches, and the focus-safe removal plan below can only avoid it while the closing pane's shell can be proved lone, childless, and idle.
A persistent child of that shell - a `gitstatusd`, a `zsh-async` worker, or `direnv` - fails that proof permanently and forces the plain explicit close, which on those releases moves the active workspace for roughly a seventh of a second before the restore backstop pulls it back, once per task cleanup.
An unconfigured home is therefore projected only on a release at or above the 0.8.0 floor, where every workspace-removal primitive preserves focus and that proof stops being load-bearing.
Below the floor an unconfigured home uses the ordinary flat per-home layout instead and warns once per home per detected release, naming the running release and the upgrade that restores the projection.
That one-warning-per-release record is a `state/.herdr-presentation-floor-<release>` marker; deleting it only makes the same warning appear again, and an upgrade or downgrade re-announces itself because the release is part of the key.
The floor reads both the installed client's protocol and version and the selected named session's server signals while that server is running, requires both applicable releases to pass, and uses only the client when status positively reports no running server because that client will start it.
The unconfigured default is rechecked after the server is started or adopted and before any presentation journal or workspace is created, while an unreadable server state or release is treated as unsupported rather than guessed at.
An explicit `on` is honored below the floor, so a home that deliberately opted in is never silently downgraded; it accepts that documented focus move, and the exact prior-tab restore stays its backstop.
The floor has a single owner, the spawn-time gate, so default cleanup for a projection that already exists always runs and never strands a workspace, whatever release the home is on now.
Upgrading Herdr to 0.8.0 or newer is the fix; writing `off` is the immediate mitigation for a home that cannot upgrade yet.
The setting is inherited into secondmate homes through the normal configuration-convergence owner, and the default needs no special convergence: the primary's absent file and the secondmate's absent file both mean the same unconfigured default, so leaving it converges a secondmate to that same default rather than turning it off, and only an explicit primary `off` propagates the opt-out.
A secondmate agent itself always stays in its ordinary parent workspace; only children launched by that home are eligible.
An unconverged opt-out keeps the default projection in that home until convergence.

Presentation is a best-effort visual projection, never task ownership or lifecycle authority.
Only a fresh task with neither metadata nor an existing presentation journal is eligible for projected creation.
Firstmate atomically publishes a three-field version 1 journal containing a random 128-bit base64url token before asking Herdr to create anything.
After the new workspace converges to one exact task endpoint beneath one exact parent workspace id, the journal advances to a version 2 binding that records the physical home, named session, endpoint, parent, and immutable expected labels.
Another parent with the same presentation label does not prevent publication or participate in restart reclaim.
The token is visible in the workspace title because Herdr exposes no verified hidden persistent field, but neither token, title, nor journal authorizes send, capture, task ownership, Treehouse return, or general recovery.

The owning parent is the launcher's own exact workspace, resolved from the same identity the flat path uses, and falls back to a unique home-label lookup only for a Firstmate outside Herdr.
Projected children are never collapsed back into that parent; it is the placement and ordering reference the projection is bound under.
The normal `fm-<id>` task tab is created in the exact new workspace returned by Herdr.
Only the exact seeded default tab returned by the same workspace-create response can be pruned.
Before and after create, prune, order, abort cleanup, and normal cleanup, Firstmate verifies exact workspace, tab, pane, and active-focus ids.
Projected seed pruning and abort cleanup also check the terminal identity returned by the relevant create response before closing a pane.
An ambiguous response grants no mutation or cleanup authority.

Protocol 16 exposes `workspace.move` over the named session socket but no CLI subcommand.
`bin/backends/herdr-workspace-move.py` sends only that whitelisted method and verifies the complete returned workspace order.
Projected children are placed in one contiguous block immediately after their owning home when the session layout, protocol, socket, `python3`, and machine-private per-session lock are all verifiable.
Existing legacy child labels may extend an already adjacent block read-only but are never renamed or migrated.
A foreign, ambiguous, detached, or manually interleaved child makes ordering skip with a warning rather than rewriting the layout.

Ordering failure never fails the task spawn.
Firstmate does not retry, adopt, reuse, close, delete, or rename anything in response to an unavailable method, lock contention, ambiguous socket, lost response, failed move, or verification mismatch.
The worker remains on the ordinary flat or Herdr-current-order path.

Normal task metadata remains the sole endpoint authority after creation.
Default cleanup closes only the exact recorded task pane and never calls `workspace close`.
Herdr 0.7.5's explicit close moves focus to a neighbor whenever it empties a non-focused workspace, while its pane-death removal preserves the focused workspace whenever the dying workspace sits behind it or the focused workspace is last; both behaviors are fixed in Herdr 0.8.0, and the exact rules live in the adapter header of `bin/backends/herdr.sh`.
Projected cleanup therefore runs under the same session lock, refuses to delete the tab a live foreground client is viewing, and treats a workspace-emptying close as a focus-safe removal: it verifies the close would empty the workspace, repositions the doomed workspace behind the focused one through the verified `workspace.move` transport when needed, proves the pane holds one lone idle shell, and ends that shell so Herdr removes the emptied workspace through its focus-preserving pane-death path.
The persisted `.focused` pointer is not a live viewer: when `herdr terminal title clear` reports `no_foreground_client`, cleanup proceeds on that tab because no human is attached and skips restoration of the tab it destroys.
Herdr currently has no atomic client-aware mutation, so a fresh target-focus and foreground-client checkpoint runs immediately before each move, signal, or explicit close; when a live viewer has switched to another tab, that fresh tab becomes the restore target.
A client can still attach or switch focus in the residual checkpoint-to-mutation window, and a durable atomic close is deferred until Herdr exposes that primitive.
The repositioning move-to-last preserves every surviving workspace's relative order, and removal is confirmed against the exact moved workspace rather than inferred from pane disappearance before an unconfirmed removal makes one verified attempt under the same session lock to roll the doomed workspace back to its exact original position.
If that rollback cannot restore the verified original order, cleanup warns loudly and leaves the retained records for inspection rather than retrying the shared-layout mutation.
The pane-death signals are pid-exact: the escalation re-reads the pane's process information and refuses unless the same shell pid still passes the strict bare-idle ownership proof, so an exited and reused pid is never signaled.
A move-plan ambiguity, unsupported or failed move, or unproved shell falls back to the plain explicit close, and exact tab restoration remains the backstop whenever a surviving tab must be preserved, so degraded behavior is never worse than the pre-mitigation sub-second restore.
Ordinary non-projected task removal serializes through the same session lock, applies the same focus-safe plan when its close would empty a non-focused workspace, keeps the legitimate plain close when the target is the active tab, and refuses an unlocked close if the lock cannot be acquired.
Task cleanup acquires that session lock before the task's isolated copy is returned, so a contended lock refuses up front while the copy, every durable record, and the endpoint are all intact for a plain rerun.
Forced secondmate cleanup recursively preflights every Herdr child endpoint and acquires every affected named-session lock before mutating any child, then retains each child's durable identity unless that exact pane returns structured not-found after its close.
On default cleanup, durable task records are erased only once the exact pane is confirmed gone through its structured presence: after every close path, only a structured not-found response counts as gone, while a present or unknown result retains every record with a visible, retryable error.
The teardown preflight refuses a foreign or unreadable binding and preserves the task record and worktree.
Missing confirmation machinery also prevents record removal.
If lock, snapshot, pane identity, or restoration is ambiguous, default cleanup warns and preserves the journal for manual inspection.

Recovery is deliberately conservative and presentation-only.
An existing journal suppresses another projected create.
Before any recovery mutation, Firstmate holds both the task spawn lock and the named-session presentation lock.
A version 2 binding may replace one exact agent-free husk in place only when the recorded terminal still matches and the physical home, session, metadata endpoint, unique token match, workspace shape and labels, parent identity and placement, and non-target focus snapshot all agree.
The replacement tab and pane are created and verified before the old pane is rechecked and closed, then the journal advances atomically to the replacement endpoint before metadata publication.
The reclaim path never moves, closes, deletes, or renames a workspace and never touches a parent, sibling, captain, or foreign pane.
A failed replacement rolls back only the new pane whose terminal matches the create response, when focus-safe verification permits it.
Version 1 journals, missing panes, duplicate or absent tokens, renamed or detached spaces, mismatched journal associations, active target tabs, and ambiguous focus fall back flat without mutating the old projection when duplicate-agent risk is positively absent.
Before in-place reclaim begins, a live or unreadable recorded or token-matched endpoint refuses duplicate launch.
A different terminal found in the recorded pane during that initial check also refuses ordinary projection recovery and directs the operator to relaunch in the recorded worktree.
If the recorded terminal stops matching or becomes unreadable during reclaim, the terminal check can lead to a flat launch without closing that pane.
An incomplete replacement create response can leave an unverified tab in the projection while launch proceeds flat after focus is restored.

Locked session start has one narrower cleanup for a restored projected child that is no longer current task state.
It runs only when the current home has at least one ordinary presentation journal and considers only that home; a primary never recursively sweeps a secondmate home.
Discovery starts from the exact current `└ <concise-task> · p:<22-character-token>` grammar, but a title or token alone is never mutation authority.
The title must contain exactly one token occurrence across the named-session snapshot and must equal the title derived from exactly one valid presentation journal in this home's own `state/`; a version 2 journal additionally must bind this exact physical home, named session, workspace, tab, and pane.
The task's ordinary metadata must be absent, and the candidate must have exactly one tab and exactly one pane.
Before cleanup, Firstmate acquires the existing task-id spawn lock and then the shared named-session presentation lock.
Inside both locks it takes one exact snapshot, requires one unambiguous non-target focus and the exact title, token, tab, and pane shape, positively confirms no registered agent, and reads Herdr's process information for the exact named-session pane.
The process proof requires one recognized idle shell as both the shell process and the sole foreground process-group member, an operating-system process-table row for that shell, no child process, and a sleeping or idle shell state.
The proof retries strict single samples for a bounded settle window because an idle interactive shell transiently hosts short-lived prompt helpers; a genuinely busy pane fails every sample.
Any foreground command, child process, active shell job, unknown shell, unreadable process table, missing field, or API error preserves the pane.
Firstmate immediately revalidates the same journal, metadata absence, workspace title and token uniqueness, one-tab and one-pane topology, exact pane relationship, absent agent, process proof, and non-target focus before calling the existing exact-pane focus-preserving close helper.
It closes only that pane, never a workspace.
The matching journal is retired only after the exact pane is positively confirmed gone; an unconfirmed close retains the journal, while a confirmed close may retire it even when focus restoration reported an error after the close.
A second run finds no matching title or journal and is a no-op.
A malformed or missing title or token, duplicate token, zero or multiple journal matches, cross-home version 2 binding, current metadata, registered or unknown agent, extra tab or pane, active target, busy lock, changed revalidation, unreadable check, or any error preserves the candidate and lets session startup continue with at most a concise warning.

Operational compromises:

- Grouping is best-effort.
- A failed journal publication or projected workspace create stops that spawn instead of falling back flat, so a Herdr create failure surfaces as a spawn failure in every Herdr home rather than only in homes that opted in; every earlier degradation on the fresh projected-create path (no session server, contended presentation lock, absent or ambiguous parent) still warns and continues flat.
- Recovery of an existing presentation journal deliberately refuses the spawn when the shared presentation lock is contended rather than falling back flat, and default-on makes that refusal reachable in any Herdr home.
- Existing layouts are not force-renamed or rearranged.
- Crashes, lost responses, failed exact-pane cleanup, or human renames can leave quarantined spaces; session start removes only the exact home-local, uniquely journal-correlated, childless idle-shell shape above.
- Spaces have no cross-home cleanup path, and a secondmate child can clean up only from its exact home.
- Every stale-looking space outside that narrow startup proof still requires manual cleanup in Herdr's UI after human inspection.
- Regaining a dedicated space after degradation requires stopping the flat task, manually checking the stale projection, and clearing its journal before a genuinely fresh launch.
- The visible token is only a restart-stable correlator and never substitutes for the exact binding.

`tests/fm-backend-herdr-presentation-e2e.test.sh` covers multi-home ordering, concurrency, lock contention, legacy coexistence, focus preservation, reclaim of a still-matching agent-free terminal, ambiguous bindings and tokens, and exact-pane cleanup through the guarded lab path.
`tests/fm-herdr-session-cleanup.test.sh` covers every discovery, ownership, topology, process, locking, revalidation, focus, retirement, and continue-on-error boundary.
`tests/fm-herdr-session-cleanup-e2e.test.sh` covers the restored-shell cleanup in a guarded non-default named lab.
`tests/fm-backend-herdr-focus-flash-e2e.test.sh` reproduces the raw explicit-close focus steal on the installed release and proves the focus-safe emptying-close plan removes a doomed workspace with no wrong-focus interval; [`verification/runtime-backends.md`](verification/runtime-backends.md#workspace-removal-focus-safety) owns the active versioned evidence.
`tests/fm-backend-herdr-stale-active-tab-e2e.test.sh` proves a persisted-focused tab still closes when no foreground client is attached.
`tests/fm-herdr-attached-viewer-live-e2e.test.sh` proves the other half against a real attached viewer, which `bin/fm-herdr-lab.sh viewer start` supplies over a pty sized before the fork; [`verification/runtime-backends.md`](verification/runtime-backends.md#attached-foreground-viewer) owns the active versioned evidence and the re-run trigger.

### Aborted replacement cleanup

When a relaunch or secondmate recovery aborts and attempts to close a pane it created, Firstmate uses bounded Herdr calls under the session lock and rechecks the pane's creation-time terminal identity and location.
Cleanup refuses when its focus check finds the target on the active tab and requires a sibling-pane check before an explicit close.
If pane removal is confirmed and its repositioned workspace survives, Firstmate attempts to restore the workspace's original order, with focus restoration handled separately.
See [active limits](#active-limits) for cases where abort cleanup can leave the presentation changed.

## Default-tab prune safety

`herdr workspace create` seeds one default tab.
Firstmate prunes it only after a real task tab exists and only when the same create response supplied the seeded tab id.
An adopted workspace never supplies that id and can never enter the prune path, regardless of labels or tab count.
Immediately before close, Firstmate rechecks the exact tab, expected seed label, and native agent state.
A working seed pane is never closed.

This created-versus-adopted gate is a destructive safety boundary.
A prior label heuristic could adopt a captain-owned workspace named `firstmate` and close its live seed-shaped tab.
The current structural gate removes label inference from cleanup authority.
`tests/fm-backend-herdr-prune-safety-e2e.test.sh` reproduces the collision in an isolated named session and proves the adopted pane remains untouched.

## Endpoint metadata

```text
backend=herdr
window=<session>:<pane-id>
herdr_session=<session>
herdr_workspace_id=<workspace-id>
herdr_tab_id=<tab-id>
herdr_pane_id=<pane-id>
```

A Herdr pane id contains a colon, so the adapter splits `window=` on the first colon only.
New ship and scout records also carry `herdr_terminal_id=` from the tab creation response.
The [live endpoint checks](#restart-and-liveness-behavior) determine whether the recorded pane still belongs to the task.
Workspace and tab ids support verification and cleanup but are not inferred from mutable labels during normal operation.

Ordinary Herdr ship tasks can retire their records and any owned pool slot while retaining the exact pane through the explicit `--keep-pane` opt-in owned by [`fm-teardown.sh`](../bin/fm-teardown.sh).
The command's header owns shutdown prerequisites, shell detachment, supported limits and refusal behavior.
The focused regression and token-free real-lab entry point are recorded in [runtime backend verification](verification/runtime-backends.md#pane-preserving-retirement).

### Manual recovery for pre-binding workers

During an explicit Firstmate update, the updater warns when pre-binding Herdr ship or scout records in a local home point to confirmed existing panes.
The check runs before the fetch and fast-forward eligibility checks, so an advisory warning can also appear for an already-current or skipped checkout.
Remote secondmate updates, older updaters, bootstrap, and spawn-time sync skip this check.
The [updater regression](../tests/fm-update.test.sh) covers warning timing, local scope, and preservation of worker records.

For a [pre-binding worker with an unreadable pane](#restart-and-liveness-behavior), apply the following checks on the host that owns the pane.
For a worker supervised by a remote secondmate, perform these checks on the remote host against the worker record in that secondmate's home.

1. Locate the affected home's `state/<task>.meta` and set `meta` to its path and `task` to its task ID.
   If the affected home ran the explicit update with `FM_STATE_OVERRIDE`, use the state directory selected by that override.
   Confirm that it belongs to the intended local Herdr ship or scout and has no `herdr_terminal_id=` line.
   Stop for a secondmate record, any `remote_host=` line, or any existing terminal binding.
2. In Bash, source `bin/fm-backend.sh` from the updated checkout and require `fm_backend_validate_task_endpoint "$meta" "$task"` to succeed for the selected file and exact task ID, with `FM_BACKEND_VALIDATED_BACKEND` equal to `herdr`.
   An update warning can identify older records that lack an exact `endpoint_task_id=` binding, which makes them ineligible for manual adoption.
   Set `target=$FM_BACKEND_VALIDATED_TARGET` and take the session and pane from the validated `herdr_session=` and `herdr_pane_id=` fields.
   Load the adapter with `fm_backend_source herdr` and query the exact pane using `fm_backend_herdr_cli "$session" pane get "$pane"`.
   Confirm the returned pane ID and verify that `foreground_cwd` resolves to the same directory as the record's `worktree=`.
   Check the returned terminal ID with `fm_backend_herdr_terminal_id_valid "$terminal_id"`.
   The pane's creation `cwd` is insufficient for this check.
3. Require this task's own launch line in the retained scrollback for both live and exited agents.
   Start with `fm_backend_herdr_cli "$session" pane read "$pane" --source recent --lines 200` and increase `--lines` as needed to search the full retained scrollback.
   For a live agent, require both `fm_backend_herdr_cli "$session" agent get "$pane"` confirming the record's `harness=` and positive process evidence that the agent from that launch is still running in the pane.
   Use `fm_backend_herdr_cli "$session" pane process-info --pane "$pane"` and the host process table to inspect the foreground process group and the pane shell's descendants.
   For an exited agent, establish from those processes that the agent has exited and that there is no replacement agent.
   Stop if the launch line is missing, generic, or could belong to a different task or agent.
4. With the affected home and state directory selected, source `bin/fm-wake-lib.sh`, get the lock path with `fm_meta_lock_path "$meta"`, and acquire it with `fm_lock_try_acquire "$lock"`.
   Hold this lock in the same shell through the final reread and append.
   Reread the regular record under the lock and repeat steps 2 and 3, including verification of the same task-specific launch line.
   Leave the record untouched if the record or evidence changed, if the lock or any proof is unavailable, or if any evidence is mismatched or ambiguous.
   Once all checks pass and the record still ends with a newline and has no `herdr_terminal_id=` line, append exactly one line with `printf 'herdr_terminal_id=%s\n' "$terminal_id" >> "$meta"`.
   Release the lock with `fm_lock_release "$lock"` after the append or on abandoning the edit.
5. Run `FM_BACKEND_HERDR_ENDPOINT_META="$meta" fm_backend_herdr_task_identity_state "$target"` and require it to print `match`.

## Current transport behavior

Launch and unbound terminal access can start a named server.
Passive liveness and live identity checks query the named session without starting it.
Every Herdr invocation goes through `fm_backend_herdr_cli`, which sets the environment and passes an explicit trailing `--session <name>`.
An environment variable alone is not reliable when another Herdr server is running.
When the selected named server is not running, the adapter launches it without inherited Firstmate home and directory overrides, harness identity markers, or the supervision-model override.
That headless launch redirects standard streams and, on hosts with `/proc/self/fd` such as Linux, closes other inherited file descriptors so a caller's output capture can finish once the server reports running.
During a [launch-bound continuing startup sweep](configuration.md#launch-bound-session-ownership-configsession-lock-owner), the adapter starts the server in its own process session so it survives sweep cleanup.
Herdr passes its server startup environment to every later pane, so retaining those values could misroute panes for another Firstmate home or harness.
An already-running server is reused without restart or environment changes.
Explicit named-session routing and unrelated launch environment remain intact.

Literal text and Enter are separate operations on `fm-send.sh`'s typed plane; ordinary local text steers instead use the durable steering inbox and send only its best-effort constant doorbell through this adapter, behind the ring's screen gate (`bin/fm-task-inbox-lib.sh`).
Spawn-time fixed commands may use Herdr's atomic run primitive.
Enter, Escape, and Ctrl-C are supported.
Typed-plane slash input, and dollar-prefixed skill input for Codex, uses the shared harness-aware settle before the first Enter so a completion popup cannot consume it.
Typed-plane text is typed once; only Enter is retried.
For ordinary typed sends, Herdr reads native agent status after typing and before the first Enter.
A timeout or endpoint binding failure at that step withholds Enter, so inspect the composer for the typed text before retrying.

On an idle or done native baseline, submit confirmation first waits for `working` or `blocked` across a bounded polling window.
If native status stays idle, the shared composer verdict is the next positive signal: a cleared composer is delivery, and proven pending text retries Enter.
After the retry budget, `fm_composer_queued_enter_verdict` treats proven pending text plus a generating busy signal as a queued delivered Enter, and keeps an idle pending composer as a genuine swallow.
On an already active or unreadable baseline, the adapter falls back to conservative composer clearance, with a pre-Enter rendered-footer transition when that baseline is unavailable.
An unreadable submit readback stops Enter retries when the adapter has no positive acknowledgement.
See [automatic Claude input](agent-control.md#claude-background-tasks-exit-confirmation) for the proof needed before writing to a Claude task.
blocked is not treated as a queued-Enter busy signal, so a Cursor pane that reports blocked in every state does not receive that conversion.

Some harnesses never present a legibly idle native baseline at all, so the composer fallback is their only path.
Herdr reports a Cursor pane `blocked` in every state, and Cursor's mid-turn composer renders its placeholder beside a right-aligned busy token, which is composer content and therefore `pending` on a composer that holds no user text.
That fallback alone reported every delivered steer as unconfirmed, so it is paired with a rendered-footer transition: the pane's verified busy footer is read once before the first Enter, and an idle-to-busy transition across that Enter confirms the submit.
It is the same semantic signal the native path uses and the same one the tmux submit core reads.
A pane already mid-turn cannot borrow a rendered-footer transition as proof of this delivery; after retries, only proven pending text plus native `working` can establish that its Enter was accepted and queued.
The composer verdict itself is deliberately unchanged: a right-aligned status token on the composer row stays content for every other caller, including the away-mode pre-injection guard.
The poll density bounds the residual possibility of an extremely fast complete turn; a missed native transition falls through to the composer verdict rather than reporting a false swallow.

`pane read --lines N` can return empty output when N is below the viewport height.
For recent-output reads, the capture owner requests at least 200 lines from Herdr and trims locally to the caller's bound.
This generous floor is required for small composer and peek reads.

Herdr's native agent state can read idle while a harness waits on its own long foreground tool.
The shared crew-state path therefore accepts a native `busy` as evidence of activity but never a native `idle` as evidence that a worker has stopped; the task's own semantic busy state (`bin/fm-busy-lib.sh`) decides that.
A human-blocked permission dialog has no busy banner and still surfaces.

## Composer and injection safety

Herdr has no direct cursor-row primitive.
For composer classification the adapter hands a bounded ANSI tail plus Herdr's capability facts to the fleet-wide classifier in `bin/fm-composer-lib.sh`, which owns every shape - bordered boxes, bare agent-glyph rows (including muse's `⟩`, which the adapter's retired local pattern silently omitted), opencode's left bar, and the Pi separator region this adapter pioneered, admitted only when native `agent get` identity is exactly Pi and state is idle or done.
A blocked Pi is parked on an interactive prompt, so its blank composer region is a menu's and not a free composer's; that state defers instead of proving emptiness.
A working Pi, pending middle row, missing identity, incomplete separator pair, or over-tall candidate remains unknown or pending.
Identity stays a lazy second read, consulted only when a separator pair could change the verdict.

ANSI capture preserves de-emphasized placeholder style.
`bin/fm-composer-lib.sh` is the fleet-wide owner that strips dim or faint runs and dark truecolor placeholders while retaining bright typed input.
If ANSI capture fails, the plain fallback declares itself unstyled and the classifier returns `unknown` for a glyph row carrying trailing text, which defers injection.

A bare shell prompt is never an empty agent composer.
The [away delivery guard](#away-mode-supervisor-support) uses that distinction to keep a dead agent pane from executing an escalation as shell input.

The current operational envelope starts with U+2063 and `FIRSTMATE_OP: `.
The separate routed-request carrier uses `[fm-from-firstmate]` plus U+2063.
U+2063 survives Herdr terminal input as text, unlike the legacy ASCII control separator that could erase the visible routing label.
`bin/fm-operational-input.sh` owns current operational construction and parsing, and the AFK skill owns legacy away-input compatibility.
No Herdr-specific copy of that protocol exists.

## Restart and liveness behavior

Stopping and restarting a named Herdr server can restore workspace, tab, pane, and label ids, but the underlying harness processes and live agent registrations do not survive.
Ids can also be reassigned after a host restart, so a recorded id alone does not establish endpoint ownership.
`fm_backend_herdr_task_identity_state` in [`bin/fm-backend.sh`](../bin/fm-backend.sh) owns the live binding used for worker liveness and terminal access.
The adapter applies the recorded binding when the caller selects a task record, and a worker's binding follows its terminal into the worktree.
A newly created pane uses its own terminal id during launch, including when a new secondmate takes a pane id still claimed by a worker record.
Secondmates start directly in their home, so subsequent task-selected access uses the canonical pane creation directory, including for [remote endpoint operations](remote-secondmates.md#normal-operation).
An older worker record with a still-present pane and no recorded terminal id is unreadable and retained.
See [manual recovery for pre-binding workers](#manual-recovery-for-pre-binding-workers) for eligibility and required checks.
Capture, key and text delivery, and terminal close require a match when a binding is supplied.
Capture rechecks that binding before returning output.
Herdr mutations use a separate request from the identity check, leaving a race if the server restarts and reuses the pane id between requests.
An ordinary steer can still record its instruction in the task inbox when the doorbell cannot reach the terminal.

A restored shell with a different terminal id is missing to the recorded worker, even when the pane id is unchanged.
An explicit relaunch can create a fresh terminal in the recorded worktree, subject to the ordinary placement and tab collision checks.
A same-labeled tab is eligible for replacement only when the adapter can identify its single pane and terminal, verify that the binding permits access, and confirm it is a husk.
The adapter creates the replacement before closing the old tab and rechecks the candidate before close.
A same-labeled foreign tab in the destination workspace blocks relaunch and stays open.

A registration alone never proves an agent.
Herdr keeps a Pi registration (`agent get` still reports `agent=pi` with its last status) after the Pi process has exited to a plain shell whenever a nested interactive shell sits under the pane's top shell, which is the crew shape `treehouse get` leaves behind (measured on Herdr 0.9.0 - [verification](verification/runtime-backends.md) "Stale agent registration"; upstream issue #4115).
So before a registered agent counts as live, the pane classifier reads `pane process-info` and the real process table through the shared harness-process classifier in `bin/fm-agent-process-lib.sh`, the same rule the tmux adapter proves liveness with: a harness in the foreground process group, or still a descendant of the pane shell, keeps the registration live; a foreground that is nothing but shells with no harness descendant is a `stale-agent` pane, agent-free with that explicit reason; a foreground holding anything else keeps the registration live, but only after the same bounded settle window the idle-shell proof uses, because an idle shell transiently hosts prompt helpers such as starship in its foreground group and the first agent or shell sample in that window decides; an unreadable process view makes the pane `unknown`, trusting neither the registration nor its absence.
No registered status outranks the process view, because an agent killed mid-turn leaves `working` behind just as a quit one leaves `idle`, and the native busy verdict is verified the same way so a shell-only pane never reads busy.
The `pane process-info` subcommand that this process-level proof depends on is present in every supported release client from the 0.7.1 floor upward (measured 2026-09-10 on the pinned 0.7.1, 0.7.3, 0.7.4, and 0.7.5 release clients - [verification](verification/runtime-backends.md) "Stale agent registration").
The response shape the adapter parses (`result.type` of `pane_process_info`, `process_info.shell_pid`, and `foreground_processes` entries carrying `name`, `argv0`, `argv`, and `cmdline`) is verified live only on Herdr 0.9.0, with the idle-shell proof's narrower parse previously verified on 0.7.5.
A server response below 0.9.0 has not been measured for this parse.
An unreadable or unparseable process view reads `unknown`, which refuses lifecycle verbs and recovery rather than trusting the registration.

The generic Herdr agent-liveness probe reuses that pane classifier and also checks any task binding.
A structurally gone pane, a session positively reported as having no running server, or a confirmed foreign terminal is `missing`.
A matching or unbound pane is `dead` when agent-less or holding a stale registration over a shell-only pane, and `alive` when its registration is backed by a live process.
An inconclusive probe or binding is `unreadable`.
The regular Herdr endpoint check in the session-start digest reports a foreign pane as `dead` for the recorded task and an unreadable binding as `unknown`.
See [parking a task with its copy retained](watcher-continuity.md#parking-a-task-with-its-copy-retained) for when the digest shows the parked verdict.
Neither the stopped-server exception nor the stale-registration verdict widens husk detection or any close authority; those paths still refuse an unreadable pane, and a `stale-agent` pane is reused by recovery, never closed as a husk, because the shell it holds may be a nested worktree shell.
Native registration still identifies Pi by name where tmux would see a generic interpreter; the process-level proof only decides whether that registration is backed by a running process.
`tests/fm-backend-herdr-agent-exit-shell-e2e.test.sh` pins the live-Pi versus leftover-shell distinction; [`verification/runtime-backends.md`](verification/runtime-backends.md#agent-lifecycle-control) owns the versioned evidence.
The [worker terminal identity verification](verification/runtime-backends.md#worker-terminal-identity) covers recycled pane ids, changed foreground directories, restored layouts, and remote access.

When a secondmate's home can be resolved, the session-start sweep supplies it to the liveness probe for local and remote routes.
Liveness probes remain concurrent, while recovery spawns are serialized within the sweep so they do not compete for the home's task-set lock.
An unrelated operation holding that lock still refuses recovery rather than weakening the teardown guard.
`tests/fm-secondmate-herdr-identity-e2e.test.sh` exercises both recycled routes and multi-home recovery in an isolated named session with fake agents and stubbed launch screens.
The [watcher guide](watcher-continuity.md#recorded-endpoint-loss) covers mid-session endpoint presence checks for local secondmates.

## Push events and polling fallback

Protocol 16 can subscribe to `pane.agent_status_changed` over one bounded Unix-socket reader.
`bin/fm-transition-lib.sh` owns the backend-neutral transition vocabulary and policy.
The Herdr adapter subscribes before reconciling current levels, buffers edges during reconciliation, and returns fresh blocked transitions for this home's panes.
For both ordinary pane polling and push supervision, the watcher requires exactly one task record whose binding matches the pane before sampling activity for that task.
Fast escalation skips secondmate endpoints, declared `paused:` waits, and verified `captain-held` transfers, because a declared wait already names the human the fast escalation would report and is left to the watcher's own bounded pause cadence; a captain-held transfer remains silent without rechecks while the away-posture record exists.

The push path only shortens latency.
Polling runs every cycle and remains the permanent fallback when protocol 16, the event schema, Python, connection, subscription, or repeated reader execution is unavailable.
There is still one watcher process; the event reader is a bounded child of that watcher.

`tests/fm-backend-herdr-eventwait-smoke.test.sh`, `tests/fm-transition-lib.test.sh`, and `tests/fm-supervision-events.test.sh` cover capability, subscribe-then-reconcile ordering, dedupe, exemptions, and polling fallback.

## Away-mode supervisor support

Away mode starts only after the operator confirms the away posture.
The away daemon supports tmux and Herdr supervisor panes only.
Herdr startup refuses Cursor as the supervisor because Herdr reports it as blocked even when idle.
For Herdr, target existence, native state, capture, composer state, and verified submit all route through the shared backend dispatcher and the explicit named-session CLI owner.
The away daemon and backup helm address the supervisor pane directly, so both can reach it even when a stale worker record names the same pane id.
At startup the daemon verifies the Herdr terminal ID or the tmux pane and server identity before publishing readiness.
Detached launch and launcher refresh require that readiness, and delivery defers when the binding no longer matches or the daemon cannot identify the live foreground harness.
The [runtime backend verification](verification/runtime-backends.md#worker-terminal-identity) links to the regressions for direct supervisor access, task-selected access, and secondmate launch at a recycled pane id.
The pane-independent max-defer alert is configured in [`wedge-alarm.md`](wedge-alarm.md).

Harnesses with native tracked background execution can run the daemon in their terminal.
Pi and pi-signed no longer launch the away daemon; their ordinary supervision session continues under the posture record.
For another supported harness without native tracked background execution, `bin/fm-afk-launch.sh` creates a dedicated unfocused workspace on Herdr or a detached session on tmux.
It runs the daemon there with the selected supervisor target and binding, and records the daemon's own terminal for cleanup.
It never splits the captain's active tab and never uses shell `&`.
Stop and recovery use the recorded exact ID to close the daemon terminal.

On stop, the daemon receives termination while `state/.afk` still exists so it can try a final flush unless an unconfirmed delivery record is present.
After the daemon exits, the launcher closes its recorded terminal if present, clears the AFK flag, and archives the posture last after successful cleanup.
A fresh entry clears stale transient escalation caches, and a refresh preserves the current away session's buffer.
An escalation tied to a durable wake stays buffered while its wake sequence is still queued, including during shutdown.
For every supported harness, the shared input guard requires a proven empty composer before typing a fresh digest and a composer that matches the typed digest before pressing Enter.
The digest comparison accepts captures that omit the leading U+2063 envelope marker, which is still sent in the literal input.
At a displayed row boundary, the comparison allows one expected space to be absent in a Claude frame or a run of expected spaces to be absent in other composer layouts.
Delivery defers while the supervisor is busy or a guard fails, including at a recognized exit confirmation, an active update picker, or a prompt that obscures the composer.
For Claude, it uses the [automatic Claude input proof](agent-control.md#claude-background-tasks-exit-confirmation) without a task lifecycle lock because the supervisor pane has no task record to lock.
The daemon retires a submitted batch only after confirmation.
Herdr requires a native transition from idle or done to `working` in the bound terminal.
Tmux requires an idle baseline and a busy footer below the cleared composer, with the [original pane identity](tmux-backend.md#composer-busy-state-and-delivery) still matching.
On tmux, an operator turn started after clearing a swallowed digest during readback can supply that busy signal.
The typed digest uses printable ASCII after the envelope marker, replacing unsupported characters with `?` after whitespace normalization.
The buffer keeps the original event text for return catch-up.
The daemon writes text-bearing delivery files, including the buffer, staged or prepared remainder, and unconfirmed record, with owner-only permissions.
Verification reads have a per-read deadline, and a timeout during submit readback leaves the batch buffered.
An unconfirmed batch stays buffered, and its recovery record holds the exact typed digest until delivery is confirmed or the retry is exhausted and the composer clears.
A full state filesystem can leave that record empty. The next marked re-delivery may then include newer wakes and use their retry allowance.
The next flush sends only Enter when a Claude composer still matches the recorded digest under the same comparison rules.
Otherwise, once the composer is empty, it allows one re-delivery under a "Previous digest delivery unconfirmed, may repeat:" header.
The daemon records that attempt after the pre-typing checks pass and before dispatching the literal write.
If that attempt also remains unconfirmed and the composer clears, the batch stays buffered for the existing wedge alarm and return catch-up while newer events can form their own digest.
A Herdr Claude primary can accept a digest while its native status stays idle.
On tmux, an accepted digest can also remain unconfirmed when Cursor displays its busy indicator on the composer row or Codex still shows an older update picker above the composer.
These cases follow the same buffered recovery path and can trigger the [wedge alarm](wedge-alarm.md).
Return catch-up reports any remaining buffered escalations, using the prepared remainder once a confirmed submit has been recorded, and flags any remaining unconfirmed delivery.
The [AFK reliability notes](../.agents/skills/afk/SKILL.md#reliability-properties) cover remaining startup, delivery, and recovery limits.

## Destructive lab safety

Never use ambient `herdr server stop` for Firstmate verification.
An environment-only session selection can silently reach a different running server, and the ambient stop command has no explicit target.

`bin/fm-herdr-lab.sh` is the sole supported lifecycle helper for isolated verification.
It provisions only non-default names beginning with `fm-lab-`, appends an explicit `--session` to allowed task commands, refuses caller-supplied session flags and server/session lifecycle subcommands, and performs destructive stop/delete only through its guarded lifecycle actions.
Immediately before every destructive call it re-queries the named session and refuses empty, missing, literal `default`, or `default:true` identities.
Its before/after tripwire requires the live default-session snapshot to remain byte-identical.

A failed tripwire is recorded as a durable breach marker as well as a non-zero exit status, because a caller can discard a status and a suppressed teardown once hid a real breach.
While a breach is unacknowledged, every lab command refuses and `bin/fm-test-run.sh` fails the whole suite run naming the marker; `bin/fm-herdr-lab.sh breaches` lists open markers and `acknowledge` retires one after the live default session has been checked.

Provisioning also records the shell that asked for the lab, which is what lets the adapter tell a lab caller from the supervisor.
`fm_backend_herdr_session` keeps its ambient `HERDR_SESSION` fallback to the live `default` session, because that is the correct selection for the supervisor and every ordinary spawn.
In a lab context it refuses instead: an unset session there means the lab lost its isolation, and the resulting command would be indistinguishable from routine fleet work.
A lab context is recognized from either the lab helper being loaded in the calling shell or a live lab-owner record naming the caller or one of its ancestors, so neither a script that sources the helpers nor one that only runs them as a subprocess can omit its way past the check.

The helper's header and `--help` own exact commands, and `bin/fm-herdr-lab-lib.sh` owns the owner-record and breach-marker formats.
Tests use thin compatibility wrappers in `tests/herdr-test-safety.sh` and never duplicate the destructive policy.

## Active limits

- Presentation ordering needs protocol 16 and Python and is best-effort only.
- After `SIGHUP` or `SIGKILL` during Herdr abort cleanup, Firstmate may restore the tab that was active before the last signal even if the viewer switched tabs while waiting, whether the pane closes or survives.
- If a pane close during Herdr abort cleanup takes effect but its response times out, cleanup may leave a surviving workspace in its temporary position.
- Mutable labels can collide; they are never placement or destructive authority.
- A Firstmate outside Herdr cannot resolve a launcher workspace, so a colliding home label refuses new spawns until the collision is cleared.
- Ghost and placeholder recognition uses ANSI de-emphasis when available; an unstyled glyph row carrying trailing non-idle text fails safely to `unknown`.
- Mid-session secondmate agent-process liveness is not implemented.

## Regression entry points

```sh
tests/fm-backend-herdr.test.sh
tests/fm-composer-lib.test.sh
tests/fm-herdr-submit-confirm-live-e2e.test.sh
tests/fm-backend-herdr-smoke.test.sh
tests/fm-backend-herdr-prune-safety-e2e.test.sh
tests/fm-backend-herdr-respawn-idem-e2e.test.sh
tests/fm-backend-herdr-workspace-per-home-e2e.test.sh
tests/fm-backend-herdr-launcher-workspace-e2e.test.sh
tests/fm-backend-herdr-presentation-e2e.test.sh
tests/fm-backend-herdr-agent-exit-shell-e2e.test.sh
tests/fm-herdr-pi-stale-registration-live-e2e.test.sh
tests/fm-backend-herdr-eventwait-smoke.test.sh
tests/fm-control-herdr-smoke.test.sh
tests/fm-herdr-lab.test.sh
tests/fm-herdr-session-cleanup.test.sh
tests/fm-herdr-session-cleanup-e2e.test.sh
tests/fm-herdr-attached-viewer-live-e2e.test.sh
tests/fm-afk-inject-herdr-e2e.test.sh
tests/fm-afk-pi-herdr-return-e2e.test.sh
```

Real Herdr tests use the named lab helper and default-session tripwire.
[`verification/runtime-backends.md`](verification/runtime-backends.md#herdr) records the active version, CLI, projection, event, and lifecycle evidence without task-specific chronology.
