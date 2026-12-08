# Agent lifecycle control plane

Firstmate talks to a running agent two ways, and they are not the same channel.

The **data plane** is [`bin/fm-send.sh`](../bin/fm-send.sh): conversational text for the agent to read.
For a `kind=secondmate` target it always prepends the from-firstmate routing marker, because a secondmate is itself a firstmate and its reply must come back through the status path rather than a chat nobody reads.

The **control plane** is [`bin/fm-control.sh`](../bin/fm-control.sh): allowlisted lifecycle verbs addressed to an exact task id.

The split exists because the data plane's marking is exactly right for a message and exactly wrong for a lifecycle command.
A routing-marked `/quit` arrives as ordinary chat - `[fm-from-firstmate] /quit` - which the agent reasons about instead of executing.
The failure repeated across harnesses and homes, and the workaround (remember to use an unmarked send for agent-control commands, and improvise the right key or command per harness) lived only in agent prose, so it failed again every time a session did not happen to recall it.

## What the control plane owns

`bin/fm-control-lib.sh` owns three capability tables alongside per-harness wiring paths and read-only retirement validation; sourcing it has no side effects:

- The **verb allowlist**: `interrupt`, `exit`, `relaunch`.
  There is no arbitrary-text and no generic raw-key entry point.
  A caller either names an allowlisted verb or is refused.
- **Per-harness mechanics**: the key that cancels a running turn, how many times it must be delivered, whether the composer needs clearing afterwards, the command that exits the agent, and which task kinds the adapter is verified to run.
  These were previously carried only in the [`harness-adapters`](../.agents/skills/harness-adapters/SKILL.md) skill's tool references, which now point here.
  `bin/fm-send.sh`'s `--key` path reads the composer-clear table from this owner too, rather than keeping a second copy of it.
- **Per-backend capability**: which named keys a runtime backend can deliver, and whether it has a recovery-grade agent-state classifier able to prove an agent stopped.

A recorded `harness=` is not always an exact adapter name: a task launched from a raw command records that command's basename instead.
`fm_control_harness_family` is the one place that prefix rule is stated, and an unrecognized value resolves to no adapter rather than being guessed into one.

## Verbs

| Verb | Effect | Postcondition |
| --- | --- | --- |
| `interrupt` | Deliver the harness's verified interrupt sequence while leaving the agent running. | Delivery succeeds while the endpoint still exists and the agent is still alive where the backend can classify that; cancellation is confirmed only from an adapter-owned acknowledgement and otherwise reports `cancel=unconfirmed`. |
| `exit` | Stop the agent, preserving the endpoint, the worktree, and every uncommitted change. | The backend's recovery-grade classifier reports the agent gone. Already-stopped is idempotent success, including when the recorded endpoint is authoritatively missing. A Codex process stopped after lifecycle input has an explicit unconfirmed-safe-quit result. |
| `relaunch` | Start a replacement for a running or exited agent in its recorded worktree, on the exact recorded adapter or an explicitly chosen harness, model, and effort. Reuse an endpoint that still belongs to the task or create a new one when the recorded endpoint is authoritatively missing and placement permits it. | The new agent is alive on the endpoint named in the durable record, which also names the harness that is actually running. |

An exit that delivers lifecycle input but cannot prove the agent stopped fails with `exit=unconfirmed`, reports the observed agent state and any interrupt cancellation claim, and never claims that nothing changed.
On tmux and Herdr, a positively identified Codex sign-in screen uses `TERM` on one verified native Codex foreground process and returns `stopped-sign-in` after the backend proves the agent stopped.
It sends no keys or text, rechecks screen and endpoint ownership plus process birth identity before signalling, and refuses if any observation changes or cannot identify exactly one native process.
The [Codex adapter reference](../.agents/skills/harness-adapters/references/harness/codex.md) owns the authentication screen facts.
The [authentication verification record](verification/runtime-backends.md#codex-authentication-stop-regression) links the captured-screen regression and the explicitly opt-in live guard.
This same exit path permits `relaunch` to proceed past sign-in; unreadable and unattributed endpoints remain refused.
Other Codex exits type `/quit` only when the current composer is proven empty.
It refuses an active global-update picker or an uncertain screen before typing, before each confirming or retry Enter, and after Enter without sending another Enter; a dismissed picker retained above a proven current composer does not block ordinary quit.
If a capture becomes uncertain after Enter, a later pending read does not permit a retry; exit waits for process death only within `FM_CONTROL_EXIT_WAIT`.
Codex exit also returns nonzero with `process-stopped-safe-quit-unconfirmed` when the process stops after lifecycle input, because process death and a shell redraw cannot distinguish an ordinary `/quit` from accepting the global-update picker.
This includes an ordinary successful `/quit`: the endpoint and worktree remain available, but the result does not certify a safe quit.
A subsequent exit against an already dead Codex process remains idempotent `already-stopped`; it does not retroactively certify the earlier quit.
Interrupt never rewrites busy state as proof of its own success.
Claude exposes no lifecycle acknowledgement for a manual interrupt, so delivery succeeds with `cancel=unconfirmed` and its adapter-owned busy state remains as observed.
muse's session log records `terminal=cancelled` for the interrupted run, so the control plane reports `cancel=confirmed` only after observing that exact acknowledgement.

An interrupt is not complete until the composer is empty.
muse is the one verified adapter that restores the cancelled prompt back into its composer as real text, so its interrupt key is followed by a Ctrl+U clear; without it the next submitted line - including this plane's own exit command - would concatenate onto the restored prompt and submit both as one line.
The clear is refused before anything is sent when the recorded backend cannot deliver it.

**Teardown and discard are not verbs and will not become verbs.**
`exit` stops an agent and preserves everything else.
Removing a worktree, closing an endpoint, or discarding work stays with [`bin/fm-teardown.sh`](../bin/fm-teardown.sh), which owns the landed-work test.

**`resume` is not a verb.**
It is not deterministic across the verified adapters: codex, grok, and gemini resume only from a session id printed at exit, opencode continues the most recent session for the cwd, and claude, pi, pi-signed, omp, and kimi have no verified pane-resume contract.
`relaunch` covers the same need on every adapter, because the brief on disk - not a harness-private session - is the durable instruction.

### Claude background-tasks exit confirmation

The second-mate restart asks a mate recorded as running Claude to stop its own background shell tasks when it asks the mate to save its open work.
If the restart sees the confirmation before sending that request or a fallback re-read nudge, it reports the mate as `unreached` and leaves the dialog for manual recovery.

The Claude exit path used by `exit` and `relaunch` checks the visible screen before interrupting a busy agent, before typing `/exit`, before submitting it, and while waiting for the agent to stop.
A recognized confirmation stops that path with `exit=unconfirmed` before it sends further input, and a second-mate restart reports the mate as `unreached`.
The exit path uses the automatic Claude input proof below under the task's lifecycle lock, including an empty composer before any busy interrupt or typing and proof of `/exit` before the first Enter.
An unsent draft therefore refuses `exit` and `relaunch` with `exit=unconfirmed` and a diagnostic saying the composer holds unsent text; the draft is never cleared or submitted, so inspect it with `bin/fm-peek.sh <task-id>`, then submit or clear it in the pane before retrying.
A submit retry requires a live agent and a capture showing `/exit` still in the composer.
Stop checks, further screen reads, and retries after the first Enter share the `FM_CONTROL_EXIT_WAIT` budget.
After a composer read times out, exit checks agent liveness again within the remaining budget and can still confirm the stop.
If the stop cannot be confirmed in time, the restart may report a timeout without naming the dialog.

The automatic input guard applies to inbox doorbells and other typed sends that resolve to a task recorded as Claude, including native commands and explicit backend targets matched to that record.
The same doorbell guard applies to watcher re-rings and on the remote secondmate's host.
Recorded local typed and key sends recheck the route and read the current harness under the task's lifecycle lock, then hold it through submission or the key and any harness-specific follow-up.
Typed sends give each composer verification read about seven seconds, and tmux and Herdr apply the same deadline to submit identity and activity reads.
A verification timeout before the first Enter prevents submission, and a timeout after Enter leaves delivery unconfirmed so the send can end and release the lock.
See [tmux submit verification](tmux-backend.md#composer-busy-state-and-delivery) for how confirmation is bound to the original pane.
A local `$`-prefixed task send reads the current harness under that same lock before choosing the inbox or typed route.
Prose and fire-and-forget steers to task selectors can enqueue under the task metadata lock while lifecycle control is busy.
Doorbells verify the recorded backend and target under the lifecycle lock and use the current recorded harness to choose the composer guard.
When the guard compares a wrapped doorbell with the expected text, it allows at most one missing space where two displayed rows meet.
Local doorbells allow up to seven seconds for the liveness probe and up to seven seconds for each composer read.
A timeout stops the ring and leaves the steer queued.
A remote host that accepts the doorbell budget shares up to 15 seconds across the home-bound liveness probe and all screen reads after enqueue, with a lower limit for shorter parent transport windows.
If that budget runs out, the send returns with the steer still queued, and reply-tracked requests remain eligible for the parent's pending-reply recovery.
If the parent transport expires before it receives the enqueue result, it reports delivery as unconfirmed even when the steer is already queued.
Herdr, Zellij, and cmux apply a separate deadline to write-time endpoint checks, which can outlast the shared doorbell screen budget.
The compatibility retry on an older remote host uses that host's unbudgeted doorbell, so a slow screen read can leave the steer durably queued while the parent reports delivery as unconfirmed.
See [remote secondmate operation](remote-secondmates.md#normal-operation) for safe retries after an unconfirmed transport.
Automatic Claude input requires a readable composer frame that classifies as empty across all its input rows before typing.
Before each Enter, the guard compares the composer rows with the expected text.
An unreadable screen or a dialog that obscures the composer blocks the write even when the exact confirmation layout is absent.
Guarded typed sends refuse text containing control characters, including tabs and newlines, and text ending in a space, because the composer read trims trailing spaces and could never prove the typed text.
If the guard withholds the first Enter after typing, inspect the pane before retrying because the text may still be in the composer.
The [Herdr submit contract](herdr-backend.md#current-transport-behavior) also covers agent status timeouts that withhold Enter.
The [`fm-send.sh` header](../bin/fm-send.sh) owns the exit status and retry guidance when a typed send is refused or submission remains unconfirmed.
A composer containing only spaces reads as empty because a screen capture cannot distinguish typed spaces from padding, so a doorbell line can be typed ahead of those spaces.
The pre-Enter check joins the composer's visible rows, so a soft wrap and a newline an operator inserts during delivery look the same to it.
The lifecycle lock serializes Firstmate's guarded sends and lifecycle commands while terminal input or an exit outside those commands can still change the pane between capture and write.
The standalone Claude recovery interrupt requires a readable, proven-empty composer under the same lock before sending Escape and reports `interrupt-refused` if that proof fails.
On a backend that supports Escape, an operator can inspect the pane and use `fm-send.sh <task-id> --key Escape` to dismiss the confirmation explicitly.
The [Claude adapter reference](../.agents/skills/harness-adapters/references/harness/claude.md#background-tasks-exit-confirmation) owns the screen layout and recognition limits.
See [away-mode supervisor support](herdr-backend.md#away-mode-supervisor-support) for the digest comparison rules and for delivery and recovery in a primary pane.

## Transactional relaunch

`relaunch` is the only verb that changes durable records, so it runs as a transaction with a journal at `state/<id>.control-relaunch`, the prior record preserved beside it, and a ship or scout's prior instructions preserved when a progress note is appended.
An already registered PR merge poll remains armed and authenticated across relaunch without re-registration; [`bin/fm-pr-lib.sh`](../bin/fm-pr-lib.sh) owns its metadata validation boundary.

1. **Resolve the profile.**
   An explicit `--harness`, `--model`, or `--effort` wins.
   Otherwise a `kind=secondmate` task re-resolves its durable `config/secondmate-harness` pin, including that file's optional model and effort tokens, exactly as every other respawn does - so setting the pin and relaunching is the ordinary way to move a secondmate's runtime.
   A ship or scout keeps the harness already recorded for it, because that harness comes from firstmate's dispatch-profile judgment at intake and must not be silently re-read from configuration.
   A recorded raw-command basename that differs from its resolved adapter cannot reproduce the command actually running, so relaunch refuses before the checkpoint unless the caller passes an explicit `--harness` to choose the replacement runtime deliberately.
   A harness change resets model and effort unless they are named too, because a model chosen for one adapter does not transfer to another.
2. **Safe checkpoint.**
   The recorded worktree must exist and be a worktree root; its head and dirty state are recorded.
   For a `kind=secondmate` task, the home's identity marker must match and its child records must be readable, so a relaunch can never strand child work behind an unreadable home.
   A secondmate's own crewmates run in their own endpoints and outlive its relaunch; the relaunched secondmate reconciles them from its home's durable records at startup.
3. **Record the note.**
   A ship or scout relaunch requires `--note`, because the replacement inherits the local copy but none of the conversation; the note is appended to the instructions it reads.
   A secondmate relaunch does not require one and never rewrites its standing charter.
4. **Prepare the replacement** through its single owner, `bin/fm-spawn.sh --relaunch`, before stopping the old agent.
   Preparation checks launch configuration, instructions, delivery policy, backlog eligibility, recorded worktree isolation, and workspace trust.
   A recorded Treehouse pool slot must pass task ownership (`mine` or `absent`) under the shared project lock before worktree re-entry or stop; that lock is released once re-entry or the live cwd check is confirmed, before the continue-marker wait.
   Cross-clone Claude or AGY trust preparation also requires a same-home slot-owner claim under the authority check owned by [`bin/fm-wake-lib.sh`](../bin/fm-wake-lib.sh).
   After stop, the spawn waits for that lock again and proves the claim again before returning the shell into the slot, so a slot reassigned while the agent was stopped refuses the return; the lock is released once re-entry is confirmed.
   Executable resolution uses the pane `HOME`, `PATH`, and recorded worktree.
   An exited shell returns there before those values are captured.
   A live endpoint reads them from the foreground process-group leader only, with native environment entry boundaries preserved.
   A harness executable is selected by its owner resolver on that `PATH`, including the owner's fallback install locations.
   For a direct raw-command relaunch through `fm-spawn.sh`, the explicitly selected executable token is resolved against the pane `HOME`, `PATH`, and worktree.
   Before readiness, `prepare_relaunch` passes the selected executable through that one token resolver and verifies staged hook and plugin files and their destinations.
   It obtains validated retirement paths through `bin/fm-control-lib.sh`, including any Grok or Kimi token sidecar and its resolved registry entry.
   For a secondmate, it also proves inheritance destination access and acquires the required inheritance lock through the shared lock owner, including recovery of abandoned legacy locks; home synchronization and inherited-file publication wait until the old agent has stopped.
   Preparation preserves the previous wiring, active busy generation, and task record.
   Apart from that Treehouse project lock, the same spawn process holds its locks and resolved launch inputs until control authorizes it to continue; the script's header owns this internal handoff.
5. **Stop the old agent** through the `exit` verb, with its postcondition, then release the prepared launch.
   A missing endpoint is already-stopped.
   The replacement retires the previous harness's per-task wiring, publishes the staged wiring, and activates the prepared busy generation where one was armed.
   A Codex `process-stopped-safe-quit-unconfirmed` result keeps the prepared replacement from launching and preserves the prior record and worktree for recovery.
   Kimi's installer reapplies its owned hook region to the current configuration after stop, preserving unrelated edits made during preparation and leaving an unchanged configuration file untouched.

Switching harness is therefore one ordinary relaunch rather than a separate mechanism.

### Failure and rollback

- A refusal **before** the agent is stopped leaves the durable record and the instructions byte-identical.
- A launch failure **after** the agent is stopped restores the prior durable record, keeps the progress note so a later recovery still has it, marks the journal `failed:launching`, and reports plainly that no agent is running and where the work is preserved.
- If the launch owner already published the new record but no running agent can be confirmed, the new record is kept: the task is recorded on the new harness with no agent confirmed, which is exactly what recovery reconciles.
  Rewriting it back to the old harness would be a second, worse inaccuracy.

## Task temporary directories

Each fresh task dispatch creates a private temporary root on the agent's host, even when an earlier task or a task in another home has the same ID.
An explicit task relaunch or recovery of the same recorded secondmate can reuse the root in that task's `tasktmp=` metadata on the agent's host.
Ownership checks require an absolute recorded path naming an existing directory owned by the current user with no symlink at its final component.
The shared resolver compares directory identities across equivalent spellings, including doubled slashes, `.` segments, a trailing slash, `..` segments, or a stable symlinked parent.
Reuse, process reaping by temp root, and removal require the recorded spelling to match the physical path.
Firstmate also accepts its exact generated `/tmp` child paths when the system `/tmp` resolves to another directory.
A symlinked parent must continue to name the same directory during and between relaunch and teardown commands.
A concurrent storage move can redirect `gotmp` creation during relaunch or secondmate recovery, or scratch removal during teardown, if it replaces the validated root or one of its parents with another directory or a symlink between validation and the operation.
If another process creates `gotmp` during relaunch or recovery, Firstmate accepts the directory after rechecking the reused root's identity and physical path.
For a reused root, Firstmate preserves the recorded spelling in `tasktmp=` and rechecks the prepared root's identity and physical path both before publishing the replacement record and before exporting its `gotmp` subdirectory as `GOTMPDIR`.
If the resolver reports an identity-read failure for a candidate or a reused root fails revalidation before publication, Firstmate preserves the prior record and attempts to close the endpoint created by that relaunch or recovery, using the [tmux](tmux-backend.md#aborted-replacement-cleanup) or [Herdr](herdr-backend.md#aborted-replacement-cleanup) abort cleanup guards where supported.
Relaunch, recovery, and teardown skip recorded paths that are relative or contain doubled slashes, `.` or `..` components, a newline, or a trailing slash before looking up the directory.
The resolver also excludes the filesystem root and physical paths containing a newline.
Temporary files and any detached processes still using the directory can carry over to the replacement.
Firstmate allocates a fresh root for missing or ineligible paths, including spellings skipped before lookup and aliases of the old fixed directory `/tmp/fm-<id>` that same-ID tasks may share.

Direct teardown rechecks the recorded root's device and inode before scanning or removing it.
Forced secondmate home teardown resolves each eligible child root immediately before removal.
Teardown skips a recorded root whose parent symlink already loops on first inspection and refuses cleanup if a previously verified root develops a loop.
A failure to inspect an eligible recorded root stops teardown before the final task-record removal step.
Secondmate teardown checks and removes eligible scratch after endpoint cleanup and before retiring the home, including during forced descendant cleanup.
If only the legacy alias cannot be inspected, teardown warns once, preserves the scratch, and retires the task record.
Orca teardown requires a successful close response confirming that the recorded terminal's PTY stopped before removing the task temp root.
When Orca cannot confirm shutdown, an initial teardown or a retry can retire the task record while leaving scratch files in place.
Save the `tasktmp=` path from each relevant task record before teardown so you can locate leftover files for manual removal after the process has stopped.
Direct ship and scout teardown uses `lsof` to scan for processes with a readable working directory under the checked physical root when its spelling qualifies for reaping.
When the scan includes that root, teardown checks its physical path and identity again before acting on the results.
Detached processes may survive secondmate teardown and forced child cleanup even when those operations remove the directory.
Teardown leaves the fixed legacy directory for manual reconciliation under any spelling, skipping both the scan and removal for it.

Before handoff, an aborted spawn tries to remove an unreferenced root it allocated, using `rmdir` so any remaining files are preserved.
If an unreferenced root remains, the launch warning identifies its path for inspection after endpoint closure.
When bootstrap receives that warning during failed secondmate recovery, it includes the path in the `SECONDMATE_LIVENESS` summary.

## Fail-closed boundaries

- Targeting is exact.
  Only a bare task id with a `state/<id>.meta` record in this home is accepted, and that record must pass the shared endpoint-identity validation.
  A legacy `fm-<id>` window label, an explicit `session:window` endpoint, and a record whose `endpoint_task_id` names another task are all refused.
- A remotely placed secondmate is refused by name.
  Its agent runs on another host, so none of the postconditions this plane verifies could be read for it here; local endpoint validation would refuse the record regardless, because `window=remote:<id>` can never match a local backend's required shape.
  Drive that lifecycle on its own host and reconcile it through the secondmate recovery path.
  For `relaunch` that host-side drive is `bin/fm-on.sh <id> fm-remote-secondmate-control.sh relaunch ...`, whose host-local leg runs this same plane against a record that is ordinary and local there, so every checkpoint, journal, rollback, and postcondition below applies unchanged ([`docs/remote-secondmates.md`](remote-secondmates.md)); `interrupt` and `exit` have no such route.
- An unverified harness is refused rather than guessed at.
- An implicit relaunch from a prefixed raw-command basename is refused before the agent or durable state is touched because its original launch command cannot be reconstructed.
- An adapter that is not verified for this task's kind is refused **before** the running agent is stopped, not after.
  Muse is a crewmate and scout adapter only, so relaunching a secondmate onto it refuses while its agent is still up rather than leaving that secondmate with no agent when the launch owner refuses.
- A backend that cannot deliver the harness's interrupt key, or the composer clear that key needs, is refused rather than sent a different key.
  Orca's terminal API exposes only an interrupt and an Enter, so it can deliver neither Escape nor Ctrl+U.
- `exit` and `relaunch` require a backend with a recovery-grade agent-state classifier - tmux and herdr - because without one the "the agent stopped" postcondition cannot be proven.
  zellij, orca, and cmux are refused rather than reported as successful blind.
- An ambiguous or unreadable endpoint state refuses.
  Only a positively classified state acts.
- `fm-spawn --relaunch` independently requires a positively agent-free or authoritatively missing endpoint before launch; only control's authorized preparation phase may proceed while the old agent is alive.
  On tmux and Herdr, an agent-free shell outside the recorded worktree receives one `cd` to the validated recorded path and must confirm the move before launch.
  This includes shells that unwound to the home or pool parent after the agent exited.
  The [Herdr restart contract](herdr-backend.md#restart-and-liveness-behavior) covers recycled and unreadable endpoints and same-label collisions.
  A live endpoint outside that path refuses preparation before stop; shell commands are never sent to a live agent.
  The path is checked again after stop because exiting can itself unwind a subshell.
  A later transport or filesystem failure remains a launch failure with an explicit recovery record; preparation cannot guarantee that the environment will remain available.

## Capability matrix

Backend capability comes from each adapter's real surface, not from a policy choice.

| Backend | Escape | Enter | Ctrl+C | Ctrl+U | Recovery-grade agent state |
| --- | --- | --- | --- | --- | --- |
| tmux | yes | yes | yes | yes | yes |
| herdr | yes | yes | yes | yes | yes |
| zellij | yes | yes | yes | yes | no |
| cmux | yes | yes | yes | yes | no |
| orca | no | yes | yes | no | no |

Per-harness interrupt keys, repeat counts, composer clears, exit commands, and supported task kinds live in `bin/fm-control-lib.sh` and are exercised for every verified harness by `tests/fm-control.test.sh`.
The empirical basis for each adapter's value is the `harness-adapters` skill's verification record for that adapter.

## Verification

- `tests/fm-control.test.sh` - the adapter contract for every verified harness, the backend capability matrix, exact-id scoping, the closed verb list, the busy, idle, dead, and idempotent lifecycle cases, Codex picker and uncertain-screen refusals, slow quit and shell redraw, retained picker history, Herdr plain capture fallback, and marker non-regression, all against a stubbed session provider.
- [Claude automatic-input verification](verification/runtime-backends.md#claude-automatic-input-and-exit-confirmation) - portable coverage and live guard status for captured dialogs, submission, and restart reporting.
- `tests/fm-control-relaunch.test.sh` - the relaunch transaction, preparation refusals, exited-shell recovery, temporary-root reuse and migration, registered merge-poll continuity, and rollback; [runtime verification](verification/runtime-backends.md) records the reusable evidence.
- [`tests/fm-kimi-harness.test.sh`](../tests/fm-kimi-harness.test.sh) and [`tests/fm-gotmp.test.sh`](../tests/fm-gotmp.test.sh) - same-ID isolation between homes, preservation of shared legacy roots, and teardown scratch-path and identity checks.
- [`tests/fm-secondmate-liveness.test.sh`](../tests/fm-secondmate-liveness.test.sh) - reporting the retained root after failed secondmate recovery.
- `tests/fm-control-herdr-smoke.test.sh` - the second state-verified backend against the real herdr binary, on an isolated throwaway lab session.
