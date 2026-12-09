# Watcher continuity

The watcher remains intentionally one-shot: one actionable reason closes one watcher cycle.
Successor ownership depends on the harness integration below; the [foreground checkpoint boundary](#foreground-checkpoint-boundary) covers model-owned continuation.

## Ownership

Pi's `.pi/extensions/fm-primary-pi-watch.ts`, omp's `.omp/extensions/fm-primary-omp-watch.ts`, and OpenCode's `.opencode/plugins/fm-primary-watch-arm.js` own continuous re-arm after an actionable child close.
Each adapter starts the next arm before delivering the wake prompt, checks current session-lock ownership at launch, preserves one child or scheduled retry at a time, and applies bounded exponential retry after an unexpected or failed close.
A failed follow-up never cancels continuity restoration.
Pi same-process session replacement follows the generation-owner contract in `.pi/extensions/fm-primary-pi-watch.ts`: an owning `session_start` arms the replacement generation without waiting for a model turn, and a state-scoped replacement handoff carries every actionable close whose delivery overlapped `session_shutdown`, including a main follow-up Pi accepted but had not yet consumed, branch handling, and a retiring child that reports after the bounded shutdown wait.
A main follow-up counts as delivered once Pi accepts it, never once the model reads it, because a follow-up queued while main is streaming joins the running run without a `before_agent_start`; the extension header owns how consumption is observed and why it only decides what a replacement replays.
omp's replacement follows the same generation-owner contract in `.omp/extensions/fm-primary-omp-watch.ts`, whose header owns the one difference: omp reports no shutdown reason, so every shutdown with a pending actionable close persists the handoff for the next owning `session_start` to reconcile.
Cursor's `.cursor/hooks.json` `stop` hook (`bin/fm-turnend-guard-cursor.sh`) owns routine tokenless re-arm for a Cursor primary by parking that awaited hook on `bin/fm-watch-arm.sh` and returning an actionable close as one follow-up; [`turnend-guard.md`](turnend-guard.md#harness-integrations) owns its Pi-host stand-down, loop bounds, and supersession baton.
Claude's `.claude/settings.json` Stop `asyncRewake` hook (`bin/fm-claude-stop-autoarm.sh`) owns routine re-arm.
Quiet waiting uses no model tokens between events, but ongoing Claude supervision needs one short maintenance turn about every six hours.
The hook bounds its foreground arm with the shared timeout runner at 21,600 seconds, before Claude's native 28,800-second hook deadline can kill that tree without delivering a wake.
The lease covers all retry attempts and produces at most one generation-owned exit-2 renewal.
Renewal rechecks supervision demand, AFK, supersession, and failure-alarm gates; a held backlog alone creates no demand.
Before notification, renewal uses the existing serialized lock helper to reclaim only a provably dead watcher lock and publishes the generation-bound handling marker, so its one handling turn can acknowledge the gap even when bounded teardown interrupted watcher cleanup.
A live lock holder remains protected, including when its identity is mismatched; a verified live attached watcher retains its lock.
No synthetic maintenance record is queued, so renewal cannot create its own supervision demand.
Handle renewal by draining and acknowledging any real wakes, then stop promptly: the next eligible Stop acquires the successor generation.
`FM_CLAUDE_AUTOARM_LEASE_SECONDS` may shorten the lease for isolated tests; zero, invalid values, and values above 21,600 use the six-hour bound.
The hook fires on every Stop, and an eligible primary with supervision need admits one home-scoped owner that foregrounds `bin/fm-watch-arm.sh` inside the hook-owned process tree.
The hook uses the [shared session-lock verifier](../bin/fm-session-lock-lib.sh) before changing auto-arm state and, outside fresh-session mode, delegates stale-owner recovery to `bin/fm-lock.sh`.
An absent lock, an unreadable owner record, or a live owner the hook cannot verify keeps it inert.
The stale-owner claim occurs only after the existing AFK and supervision-need gates pass.
See the [turn-end guard](turnend-guard.md#harness-integrations) for session-bound Stop ownership during fresh handoff and rollback.
After each non-actionable arm close, the hook rechecks the identity-matched watcher lock and fresh beacon before retrying a bounded number of times.
A cycle-end failure is benign when that live-watcher predicate is true, and the hook suppresses the arm output and continues silently.
Only an exhausted failure with no verified watcher commits one last-resort notice for the continuous failure episode; a refused notice commit stays silent for a later retry, and after a successful notice later Stop cycles exit 2 without repeating it until the turn-end guard consumes the attended fail-open.
The Claude turn-end guard owns that notice commit contract, the monotonic failure progression, one-time attended fail-open, post-alarm continuation suppression, and positive recovery reset described in [`turnend-guard.md`](turnend-guard.md#harness-integrations).
While supervision is still needed and away mode remains inactive, an actionable close wakes the idle session through exit 2.

## Actionable wake ordering

After an actionable Pi, omp, or OpenCode child close, the adapter starts and verifies one singleton successor before it delivers the original wake.
It confirms the handling handoff against that successor before scheduling the follow-up, retries confirmation once, and reports a rejected handoff with the original wake.
On a [launch-bound home](configuration.md#launch-bound-session-ownership-configsession-lock-owner), the adapter retires a rejected successor that is still waiting for handoff confirmation or whose watcher has exited.
After retirement, the bounded retry for an ordinary watcher waits for prompt delivery to settle, so a stalled prompt can leave supervision down.
It waits at most one readiness timeout per attempt, then sends TERM and waits a bounded retirement confirmation before the next lock-verified exponential retry.
If the unready arm does not retire within that bound, the adapter keeps ownership, starts no overlapping retry, and delivers the typed fallback immediately.
When that retained arm later closes, its actual close is classified as a new supervised event without replaying the earlier fallback.
After the configured retry bound is exhausted, it delivers the original wake with a typed continuity-restoration failure even if every successor arm hung without reporting readiness.
This is deliberate Option B ordering: the fleet is protected before the model handles the wake whenever restoration succeeds, but the model is never left blind when it does not.

Claude's Stop hook starts the successor arm at the next Stop after the handling turn, rather than before notification as Pi, omp, and OpenCode do.
The durable wake queue preserves actionable events during the residual active-turn window, and the bounded turn-end guard enforces recovery at Stop when no watcher is live and no open generation claim is still deciding, so a finished, hung, or identity-mismatched claim cannot suppress it ([`turnend-guard.md`](turnend-guard.md#harness-integrations) owns that boundary).
See the [watcher-gap alert](#claude-watcher-gap-alert) for the checks during this active-turn window.
The recovery-episode contract below owns once-per-generation announcement.
A handling successor skips the recovery re-announcement.
On a launch-bound home, it keeps its beacon fresh while awaiting handoff confirmation and starts polling when the handoff is released.
In Pi or omp on a launch-bound home, when the previous adapter finishes delivering an in-flight wake during session replacement, the replacement restores ordinary polling without prompting again for that wake.
Claude's model no longer re-arms after ordinary wakes.
No PreToolUse hook denies fleet commands based on watcher status.
A genuine auto-arm failure describes the automatic mechanism as broken and never directs a routine manual background arm.
Terminal arm-output classification (`started`, `attached`, or `FAILED`) remains defense in depth for the manual recovery path.
Codex retains its bounded foreground checkpoint protocol.
Grok retains its tracked background-task notification protocol.
No adapter starts a replacement with shell `&`.

The turn-end guard remains the final backstop rather than the normal continuity mechanism and cooperates with the auto-arm in its `--claude` mode.

## Claude watcher-gap alert

[`fm-turn-gap-check.sh`](../bin/fm-turn-gap-check.sh) tracks turns for the Claude primary that owns the session lock in a [main or secondmate home](turnend-guard.md#guard-predicates).
It times the turn from the first prompt submission or the owning session's auto-arm rewake, keeping the start time and any alert claim when another prompt arrives during the turn.
For a tracked turn without an alert claim, a checkpoint at or beyond the configured grace period checks for an identity-matched live watcher lock holder or a live watcher process for the effective home and state directory.
The hook checks at `PreToolUse` for every tool and at `Stop`, even when the home has no supervision demand.
A lock left by an exited watcher counts as absent, and a [healthy away daemon](turnend-guard.md#guard-predicates) also satisfies supervision.
On macOS, a verified live Bash watcher whose environment is withheld suppresses the alert because the hook cannot rule out a match for this home.

When none of those supervision checks succeeds, the hook tries to claim the alert for the turn, appends a `turn-gap:` entry to the stop log, and returns a nonblocking `Firstmate notice:` for Claude to display.
The [environment settings](configuration.md#environment-variables) control the grace period (`FM_TURN_GAP_GRACE`) and stop log path (`FM_TURN_GAP_LOG`).
The hook leaves watcher arming to the existing supervision path and never claims, drains, or writes the wake queue or any inbox.
If claiming the alert fails because the state directory cannot record the claim, the hook reports the failure and proceeds, so later eligible checkpoints can repeat the entry and notice.
If appending to the stop log fails, the notice reports that failure and a recorded claim still prevents another attempt during the turn.
A gap notice includes any turn-start write failure from the same invocation.
A hook that sees an alert claim for the tracked turn before sending a standalone tracking warning suppresses that warning.

A tool call or stretch of generation that crosses grace can only be checked at the next `PreToolUse` or `Stop`.
When `Stop` is the only checkpoint at or beyond grace, the turn can end with no log entry or notice if parallel auto-arm replaces the rewake ledger or starts a watcher before the alert hook checks.
The parallel `Stop` hooks can also silence the next turn's alert if the turn-end stamp is written after auto-arm publishes that turn's rewake.
The hook compares file times at filesystem precision, so a successor rewake can follow the previous turn-end stamp or a session-lock record within the same second.
The alert hook retires the tracked start and clears its claim at `Stop`, even when the turn-end guard rejects it.
An Escape interrupt without a closing hook or an API failure that fires `StopFailure` without `Stop` can leave the clock and alert claim in effect for the next prompt.
The first turn of a newly resumed Claude process can go untracked if its `UserPromptSubmit` hook runs before the process acquires the session lock.
A failed or suppressed auto-arm can start an untracked recovery turn without a prompt submission or a session PID in the ledger.

The [watcher-gap regression](../tests/fm-turn-gap-check.test.sh) covers both alert checkpoints and checks that the pending inbox note and wake queue survive them.

## Unfiled-work alert

[`fm-unfiled-work-check.sh`](../bin/fm-unfiled-work-check.sh) runs at the Claude primary's `Stop` hook under the same primary-home and session-owner gates as the watcher-gap alert.
The check considers top-level directories, including empty directories, and Markdown files in `data/` whose paths are valid UTF-8.
An entry counts as filed when a task row in the active backlog or either archive has its exact ID or references its path in the title or body.
The check skips fenced and indented code blocks when reading task rows and their bodies. Fence markers can be indented by up to three columns within their enclosing list item, block quote, or document.
Without a matching closing marker, the check skips the rest of the enclosing container.
Extra padding after a task's list marker can make the check treat a two-space-indented fence in that task's body as document-level. If the fence has no matching closer, later rows and references in that backlog or archive can be skipped through the end of the document.
The reader approximates CommonMark's container rules. When a paragraph continues without its quote marker or list indentation, a following Setext-style underline can make the check skip an indented filing link and raise a false overdue alert.
A Markdown link split across two task rows can also hide a filing reference and raise a false overdue alert.
Path references and archive settings use the on-disk spelling when the volume resolves a UTF-8 case alias.
An absolute reference or archive setting can also use the configured `FM_HOME` path when it resolves to the same home.
Outside Markdown link destinations, bare, quoted, angle-bracketed, and code-span paths must use the on-disk home prefix's Unicode normalization form to count as filing evidence.
A different normalization form can raise an unfiled-work alert even on a volume that resolves both spellings.
The check treats quoted prose as a literal span and skips Markdown links inside it.
The directory name or standalone Markdown filename stem supplies the ID.
A reference beneath a directory also files that directory.
The check strips trailing slashes from path references and archive settings before resolving them, including when they name regular files.
The exclusions are hidden entries, symlinks, registered secondmates and secondmate charters, the backlog and its archives, `note-archive.md`, `charter.md`, `captain.md`, `captain-shared.md`, `learnings.md`, `memory-archive.md`, `projects.md`, `secondmates.md`, `system-state.md`, dated `status-report-YYYY-MM-DD.md` files, and the `extensions/`, `handoff/`, `remote-secondmates/`, and `session-handoffs/` directories.
A top-level directory in `data/` can trigger an unfiled-work alert even if it holds only a nested configured archive.

The check supports Markdown backlogs and reads the full active backlog and both optional archives, the default Done archive and the archive selected by the project's `.tasks.toml` or the user-level `~/.tasks-axi/config.toml` fallback.
The check reads single-line TOML archive settings, decoding escapes in double-quoted paths and preserving single-quoted paths literally.
An unsupported backend, a missing active backlog, or an unresolved or unreadable Markdown source skips the scan and attempts to log one diagnostic for that Stop.

The 30-minute grace period starts when the first eligible Stop confirms and records that an entry is unfiled.
The alert comes at a later Stop, so the wait from absorption can exceed 30 minutes.
Once the grace period has elapsed, a Stop that still finds the entry unfiled appends one `unfiled-work:` line to `turn-gap.log` in the effective home-local state directory.
The `FM_TURN_GAP_LOG` override applies only to watcher-gap notices.
The check stays silent if the local append fails and can retry the alert at a later eligible Stop.
An existing log must be a regular file with a single hard link and no group or other Unix mode permissions, and the check refuses symlinks.
Filing or removing the entry retires its record, and edits to the entry leave the original first-seen time and logged status intact.
When a [Packet Router inbox](configuration.md#packet-router-inbox-configpacket-router-inbox) is configured at the local alert, the check queues an advisory ASCII note for Eleusis with the home label, the whole-minute age at that alert, and the generic label `unfiled data note`.
The check finishes the batch of local log appends and saves pending delivery records for the logged alerts before probing the inbox.
The home label uses the configured `FM_HOME` basename, including the link name for a symlinked home.
Entry names stay in the home's private records.
The check uses `cp -n` to publish a file staged in the home's private state directory.
A random event ID stays in the pending record and supplies the stable dedupe key and base filename.
A collision with different bytes advances the filename to the next numbered suffix.
A new copy uses the publication attempt's creation time.
A disk-full copy can leave a partial packet in the inbox for Packet Router to reject.
The check never deletes or overwrites entries in the inbox.
The check confirms publication by verifying the packet's bytes in the inbox.
If the router picks up the file before verification, the alert stays pending and a later attempt under the next numbered name can produce a duplicate.
A later Stop can also copy the packet again if the hook exits before saving confirmation and Packet Router has already taken the packet.
If a session reopens the home with a different `FM_HOME` basename after the copy and before the check saves completion, the changed home label can cause a retry under the next numbered attempt name.
A stalled Packet Router mount can hold the Stop hook's session-publication lock and delay session start until the inbox operation returns.
While the entry remains unfiled and an inbox is configured, later eligible Stops retry pending publication without repeating the local alert, including after an interrupted inbox lookup.
The check reports packet publication errors as `unfiled-work packet not written:` when the local log is writable.
Alerts recorded without a configured inbox stay log-only after an inbox is configured.

The [unfiled-work regression](../tests/fm-unfiled-work-check.test.sh) covers timing, filing evidence, log handling, the Eleusis packet write, local batch recovery after an inbox lookup fails, and session ownership.

## Recorded endpoint loss

On Herdr and Zellij, the watcher checks recorded endpoints per task, even when multiple task records share one pane target.
It queues one loss wake per confirmed endpoint incarnation unless a matching [retained-copy park mark](#parking-a-task-with-its-copy-retained) suppresses the report.
tmux queues `stale: <window> (the recorded endpoint is gone)`.
Herdr queues `stale: <window> (the recorded endpoint is gone for task <task>)`.
Routine polling checks local idle secondmate presence without capturing their screens and skips recorded-endpoint polling for remote mates.
A secondmate enters the pane-stale path only while its latest status declares `paused:` or `captain-held:`.
A backlog hold alone leaves the secondmate on the idle polling path.

The presence check in [`fm-backend.sh`](../bin/fm-backend.sh) returns `unreadable` when the evidence is inconclusive, and the watcher stays quiet.
tmux and Herdr can confirm loss on an idle presence check or after a failed screen capture.
Herdr can confirm replacement using the [recorded worker binding](herdr-backend.md#restart-and-liveness-behavior).
Physical absence clears the pane's pause tracking.
A verified replacement leaves the current pane's tracking to its live task.
On Zellij, the watcher uses the expected tab title to verify idle presence and screen capture for the live task, including after pane ID reuse.
On the idle polling path, it clears a resumed secondmate's pause tracking only after verifying its tab.
Missing panes and mismatched titles leave endpoint loss unconfirmed because the recorded session may have been renamed or replaced.
The watcher leaves the old task's loss unreported after Zellij reuses its pane ID.
Failed screen captures on Zellij, cmux, and Orca stay quiet in recorded-endpoint monitoring.
A cmux surface can move out of its recorded workspace, and a successful capture can read another surface in that workspace.
An Orca terminal can survive after its recorded handle goes stale.

On Herdr and Zellij, the watcher ties each saved pane hash to the task record and endpoint incarnation that supplied it.
A capture for a different task or incarnation starts a fresh stale check even when the screen contents are identical.
On upgrade, an older hash without that identity also starts a fresh check and can repeat a reminder once if the watcher cannot tie the saved reminder to the currently verified task.

For an ordinary Herdr or Zellij stale wake, the away daemon checks local task records against the live pane's Herdr worker binding or Zellij tab title, even when only one record names the pane.
It uses the status log of the task it finds at drain time and attributes any resulting stale or pause timer to that task, including after pane reuse.
If the lookup finds no verified owner, the daemon surfaces `task owner unverified` without consulting a task's status or updating its timers.
Stale and pause timer rechecks look up the recorded endpoint by the timer's task key, and rechecks on Herdr or Zellij require a capture verified for that task.
A timed recheck that cannot read the recorded pane drops the timer quietly.
When reconciling a Herdr or Zellij task record, the daemon verifies ownership before clearing the watcher's pane-keyed markers.
For these daemon checks on Zellij, a verified scoped tab title takes precedence over a matching legacy title.
The away daemon skips timer rechecks and periodic pause reconciliation for ambiguous task keys, such as when `worker.old` and `worker_old` share a key.
If one of two tasks sharing a timer key is retired while a recheck is deferred, the surviving task can inherit the timer.
See [active limits](#active-limits-and-verification) for races during ownership lookup and other attribution limits.

An endpoint loss report is keyed to the task record's backend, target, and spawn generation, so a relaunch can report a fresh loss even when it reuses the target.
A successful capture or a positive presence verdict for that task re-arms its report, and teardown keeps the loss record until it retires the task record.
The wake keeps its window key for routing.
During recovery, the drain presents the latest loss row for every named task on a window, along with the latest unnamed loss and the latest other stale row for that window when present.
If buffering an actionable alert fails and a later ordinary stale wake for the same pane arrives before the retry, the later wake can supersede the alert during the recovery drain.
Handle the presented wakes before running the drain's [printed acknowledgement](#recovery-episode-acknowledgement).
The away daemon routes endpoint losses, Herdr and Zellij steering-inbox alerts, and native Herdr blocked alerts directly to the escalation digest.
When the drain presents a Herdr or Zellij wedge alert, the away daemon includes it in the digest even if the pane's current owner declares a wait.
The digest preserves the actionable status event selected during wedge triage or its first unreadable-status notice before the daemon records the corresponding status position or error receipt.
For a tmux task with a declared wait, the daemon follows the pause cadence and surfaces any actionable status or first unreadable-status notice on its own.
For a named loss, it clears the named task's daemon pause and stale markers if the loss record still matches the task's current endpoint incarnation, leaving shared pane tracking to the watcher.
For an unnamed loss, the daemon clears task timers only if the recorded window lookup identifies a task with a current loss record for that window.
Pause reconciliation keeps that task's timers cleared while the loss record still matches, even if the task still declares a wait.

The [backend verification record](verification/runtime-backends.md#recorded-endpoint-loss) covers tmux and Herdr.
The [watcher triage regressions](../tests/fm-watch-triage.test.sh) cover wake ordering, park marks, idle secondmate polling, Zellij presence verdicts, and quiet capture failures on the experimental backends.
The [away daemon regressions](../tests/fm-daemon.test.sh) cover shared-pane attribution, timer rechecks, and delivery of presented alerts.

### Parking a task with its copy retained

On tmux or Herdr, use the `mark` action in [`fm-park-retained.sh`](../bin/fm-park-retained.sh) after deliberately closing a local ordinary task's worker window and retaining its isolated copy.
Marking requires a recovery-grade `missing` verdict for the recorded endpoint.
On Zellij, Orca, and cmux, the command refuses to set the mark and explains that the backend cannot confirm endpoint loss.
Both park actions leave the copy and its work intact.
When a current mark matches the worker incarnation selected for the row, the session-start fleet digest shows `endpoint: parked, copy retained` without probing the recorded endpoint, even when another worker now reuses that target.
If the digest detects a relaunch while reading a row, it shows `unknown` for the earlier incarnation.
Without a current mark, the regular endpoint check reports `dead` when it detects that the recorded endpoint is gone.
Deferred home-summary publication and inactive reconciliation also skip endpoint probes for tasks with a current mark under the [fleet snapshot](../bin/fm-fleet-snapshot.sh) and [crew state](../bin/fm-crew-state.sh) contracts.
Secondmates follow the reporting rule above.
A loss wake queued before marking remains pending until [normal wake acknowledgement](#per-actor-acknowledgement).
When resuming, use `clear` to remove the mark, including after the worker is running again.
Clearing restores reporting eligibility and preserves the existing loss deduplication, so an already reported loss stays deduplicated for that incarnation.
A park mark applies only to the worker incarnation that was marked.
A relaunched worker or another task that reuses the same target remains eligible for loss reporting.

The [session-start regressions](../tests/fm-session-start.test.sh) cover current, stale, and absent marks, relaunches during reads, legacy teardown stamps, exact window-name reuse on tmux, and a recycled Herdr pane during deferred startup.

## Foreground checkpoint boundary

Codex and the unknown-harness foreground fallback run one bounded watcher cycle through `bin/fm-watch-checkpoint.sh`.
The checkpoint returns the watcher result to its calling tool; it neither registers a model callback nor launches a successor.
A clean checkpoint return releases the watcher lock, leaving an interval without a polling watcher until the owning model handles the result and starts the next checkpoint.
Ending the model turn does not establish that next cycle, and a turn-end guard warning is a backstop rather than a callback adapter.
The harness protocols own the drain, handle, generation-bound acknowledgement, and repeat sequence.
Acknowledging an empty-queue recovery episode is still required when the drain requests it; omitting it can produce `check: rearm-resurface` on the next cycle.

The pull guard verifies a live watcher by its home, watcher path, process identity, and fresh beacon.
A recent beacon after the checkpoint has returned does not prove that a watcher remains alive.
Conversely, a running checkpoint wrapper or child PID does not prove complete lock publication, matching identity, or a fresh beacon: a suspended or stalled watcher can remain alive while polling has stopped.
Inspect those facts at the warning's timestamp before classifying an alarm during a foreground call.
While supervision is needed, the pull guard prints `NOTICE: between foreground checkpoints` when the watcher lock is absent and a clean-return receipt from the current lock-owning, attended Codex session is younger than `FM_GUARD_GRACE`.
The notice clears the guard's banner deduplication state so a later lapse gets a full alarm.
A quiet receipt requires a completed monitoring scan, and the guard checks that the beacon is still fresh when it reads that receipt.
If active capture cleanup cannot be confirmed after the checkpoint deadline, the checkpoint reports the cleanup failure on stderr, returns 124, and records no clean return.
If the beacon ages past the grace during the checkpoint or while the result is being handled, the guard can alarm before the quiet receipt expires.
A verified actionable wake can qualify even before the watcher writes its first beacon.
When monitoring is needed and no live watcher qualifies, a missing or expired receipt or a retained watcher lock triggers the usual alarm.
Read-only checks and sessions outside attended Codex foreground supervision use their usual liveness rules.
If removal of the previous receipt fails at checkpoint startup or during away-posture archival, the guard can still accept that receipt in the same session until its age reaches the guard grace.
[`fm-guard.sh`](../bin/fm-guard.sh) owns the receipt check and banner policy.
An unacknowledged `state/.watcher-down` generation alone does not cause a watcher-health alarm; queued wakes have their own independent warning.

A successful demonstration of a foreground wake, durable acknowledgement, and model-issued successor proves that sequence only.
It does not establish unattended notification or continuity after the owning model stops making calls.
An unknown API harness needs its own verified notification integration before it can claim that guarantee.
`tests/fm-watch-checkpoint.test.sh` exercises the foreground lifecycle, and `tests/fm-watcher-lock.test.sh` covers a suspended live watcher whose beacon becomes stale.

## Recovery episode acknowledgement

A recovery episode is one generation of `state/.watcher-down`, and it is retired only by the generation-bound acknowledgement the drain prints as `WAKE_ACK_REQUIRED`.
An unacknowledged downtime generation is announced at most once: the first recovery marks that generation announced, and later arms wait until a new down stretch mints a new generation.
A non-successor watcher start after an announced-but-unacked episode is a new down stretch and mints a fresh generation so buried decisions still resurface once.
Every watcher close and every durable queue append publishes downtime, so a downtime republication of any pending episode reuses its generation instead of minting a new one, and an already-announced generation stays announced.
That reuse keeps a watcher close inside the handling window from orphaning the acknowledgement already presented and trapping later arms in repeated recovery presentation.
An acknowledgement carries two separable facts: queue-row consumption is bound to the monotonic `--ack-through` sequence (further scoped per actor - see "Per-actor acknowledgement" below), while only retiring the episode is bound to `--recovery-generation`.
A generation mismatch therefore does not block consumption of rows through that sequence; it is a non-fatal result that names its own remedy - re-drain, then acknowledge the newer episode.
The acknowledgement retires the marker only when no rows remain after sequence-bound consumption.
A concurrently appended wake has a higher sequence, remains queued, and keeps the episode pending for presentation.
Consequently, an empty-queue downtime publication during handling can be retired by the outstanding acknowledgement without a dedicated recovery turn.
An acknowledged episode does not freeze the generation, because the next downtime after it opens an episode of its own.

## Per-actor acknowledgement

`bin/fm-wake-drain.sh` consumes the queue per actor, not per whole-queue cutoff, using `bin/fm-lease-lib.sh`'s existing `fm_lease_actor` identity (`FM_SUPERVISION_ACTOR`, unset or `main` for every non-Pi harness and Pi's own main session; `branch` only inside the Pi supervision branch's own bash tool calls, injected deterministically by the extension - never agent memory).
Every presented row is claimed to exactly one actor under the durable queue lock.
An ordinary presentation drain bounds both its initial queue-lock acquire and its later status-presentation-lock acquire at the deadline owned by the script header.
A live initial queue-lock holder produces one PID-naming advisory and skips the whole drain before any claim or mutation, while a live status-presentation-lock holder produces one such advisory after raw wake presentation and leaves status annotations, sections, and cursors retriable on the next drain.
Acknowledgement invocations and every other mutation-critical queue-lock acquire retain blocking semantics, so acknowledgement atomicity is unchanged.
Main records its presented set in `state/.main-eligible-rows`.
A branch grant is published through `bin/fm-wake-grant.sh` under that same lock in `state/.branch-eligible-rows`, bound to the live branch process and extension generation recorded in `state/.branch-eligible-owner`, and publication is refused if main already claimed any requested row.
On a launch-bound home, the owner record also ties the grant to the current session-lock generation.
A main drain validates that owner evidence under the queue lock and reclaims the grant when the check fails.
A main drain claims every currently unclaimed row and excludes an active branch grant from both presentation and acknowledgement.
Because that exclusion makes those rows invisible to main, `bin/fm-guard.sh`'s queued-wake warning counts only the rows the calling actor can itself present or retire, so an actor is never sent to a drain that provably has nothing for it.
`bin/fm-wake-lib.sh` owns that per-actor count (`fm_wake_actor_pending_count`) alongside the grant row-list and owner-record reads that the drain and `bin/fm-wake-grant.sh` share.
A row a live grant reserves is therefore never counted as drainable for main; rather than going silent about a visibly non-empty queue, the guard prints a distinct advisory naming the live supervision branch as the holder and saying not to drain those rows from here.
The branch actor's queued-wake output stays suppressed in every case.
A main drain with nothing of its own left, and a live grant still holding the queue, says so in one bounded line instead of exiting silently.
A row that lost the five appended fields or its numeric sequence can never be claimed, presented, or named by an `--ack-through` cutoff, so a main drain retires it under the queue lock and reports how many it removed together with those rows verbatim, bounded to the first 20 and a count of the rest, because the queue was their only durable record; a branch drain never does, because a grant can only name sequences that were structurally valid when it was published.
A retirement that cannot be read or written is reported and never fails the drain: the rows that remain usable are still presented with their acknowledgement command, the unusable ones stay queued for a later drain to retire, and failing the whole drain would strand the usable rows too.
Its `--ack-through <SEQ>` deletes only claimed main rows at or below the cutoff, while a branch acknowledgement deletes only claimed branch rows at or below its cutoff.
Every settled branch prompt releases any residual grant, so an omitted or failed acknowledgement leaves the durable row available to a later main drain; a successful acknowledgement has already removed it.
An acknowledgement whose cutoff removes none of the actor's rows while a presented row above the cutoff still waits is reported as having acknowledged nothing, together with the exact `--ack-through` and `--recovery-generation` command for that presented row; the presented set is read before any re-claim, so a row that arrived after presentation is never named for unseen acknowledgement.
If a branch offer loses the claim race to main, it rejects its settlement so the watcher retains the actionable close until Pi accepts its main follow-up.
[`pi-supervision-branch.md`](pi-supervision-branch.md#components-and-their-owners) owns branch eligibility, mixed-queue dispatch, the pre-drain recheck, and heartbeat's all-or-nothing rule.
A check-kind row is main-owned in every mode, including a heartbeat review, so it is never part of a branch claim and never defers one; main is woken for it on that check's own triggering close.
`fm-wake-drain.sh` filters the queue using the current actor's existing opaque claim before [presentation deduplication](#recorded-endpoint-loss), then presents and acknowledges only that actor-local view.
A missing or empty branch snapshot is refused loudly rather than read as "nothing eligible", because reaching the drain without the non-empty handoff promised by the extension is a wiring bug.
Because branch claims contain no check-kind rows, a branch acknowledgement skips check-specific receipt scans.
`tests/fm-wake-queue.test.sh`'s mixed-queue actor, stale-acknowledgement remedy, and presentation-deadline tests drive the real scripts: branch acknowledgement cannot swallow a main row, a concurrent main turn cannot present or acknowledge an active branch grant, a no-op stale acknowledgement names the current presented wake's exact command, live-holder presentation contention stays bounded and retriable, and acknowledgement locking remains blocking.
The same suite pins the counted-equals-presentable invariant against `bin/fm-guard.sh` and `bin/fm-wake-drain.sh` together: a branch-held row raises the held advisory rather than the ordinary queued-wake warning for main, and is presented with its acknowledgement command - with the ordinary warning restored - as soon as the grant clears, and structurally unusable rows are retired by main alone while every remaining row stays presentable and acknowledgeable.
`tests/fm-pi-branch-extension.test.sh` pins extension-side classification, claim publication and release, and the pre-drain recheck.

## Arm-layer cycle contract

`bin/fm-watch-arm.sh` never returns a clean empty success.
An actionable child output returns that reason normally.
A zero/empty child return rechecks the home lock and beacon, attaches to a verified healthy successor when one exists, or resolves the close against the watcher's bounded terminal-delivery ledger.
An attached arm follows verified identity-matched successors and resolves the same way when that chain ends without one, because it holds no handle on the watcher's stdout and cannot read the reason line itself.
Before releasing its singleton lock after printing an actionable reason, the watcher records that reason with its PID and process identity in `state/.watch-deliveries.log`.
A matching PID and identity lets an attached arm report the delivered reason and exit zero even after its durable wake was handled and acknowledged, while an unrelated queue producer or a recycled PID cannot satisfy the match.
Only a cycle with no matching delivery record emits `watcher: FAILED - cycle ended without an actionable reason` and exits nonzero.

The arm layer appends one tab-separated record per observed cycle to `state/.watch-cycle-exits.log`.
Each record includes arm and watcher PIDs, start and end timestamps, exit code and signal, classified reason, beacon age, lock identity before and after close, and successor disposition.
The file is size-capped through `FM_WATCH_CYCLE_LOG_MAX_BYTES` and `FM_WATCH_CYCLE_LOG_KEEP_LINES`.
`state/.watch-triage.log` remains only the watcher's bounded absorbed-wake debug log and carries no lifecycle semantics.

The watcher checks singleton lock ownership before updating `state/.last-watcher-beat` at cycle checkpoints, including between pending-reply records, around registered checks, and between slices of ordinary poll and signal-coalescing sleeps.
When deciding whether to absorb a signal batch, the watcher refreshes the beacon before each task-state read used to verify that a crew is still working, including the reads in the opt-in pane-churn fallback.
If a checkpoint in either path finds that the watcher has lost the lock, the watcher exits and leaves wake delivery to its successor.
The mtime is authoritative for freshness, and the one-line content is informational.
The sleep slice limit is half the smaller positive value of the ordinary guard threshold (`FM_GUARD_GRACE`) and the watcher's resolved pre-acquisition threshold (`FM_WATCHER_STALE_GRACE`), rounded down and clamped to 1–150 seconds.
The slices add up to the requested sleep duration, including for a poll sleep entered after native event fallback.
The beacon is a progress signal, so a watcher that stops reaching checkpoints still ages out.
A native Herdr subscription waits uninterrupted, and an individual operation such as a task-state read, check, recovery repost, or process-event launch keeps its own budget and can run past the freshness threshold between checkpoints.

When GNU `timeout` or `gtimeout` is available, the watcher uses the sleep slice limit as a deadline for each remote pending-reply observation.
At the deadline the capture process group gets a short shutdown allowance before KILL, and watcher shutdown also attempts to stop any active capture group.
After confirmed cleanup, a timed-out observation yields `unknown`, supplies no turn-completion evidence, and can be retried on a later poll while the reply is still pending.
If the watcher cannot verify that the remote capture group has no live members, it ends the cycle with an error.
Without GNU timeout, the watcher uses the ordinary remote observation path, whose queue wait can exceed the liveness grace.

## Regression coverage

`tests/fm-pi-watch-extension.test.sh` checks Pi's first-cycle-or-explicit-repair tool metadata and ownership-based redundant-call no-ops, then simulates actionable and empty child closes against the actual Pi and OpenCode close handlers, blocks prompt delivery to prove the successor launches first, verifies single-flight behavior, changes the session lock before close to prove ownership is rechecked, and hangs each successor arm to prove bounded fallback delivery includes the typed restoration failure.
The same suite covers ordinary same-process session replacement for `/new`, `/resume`, `/fork`, and reload, same-instance shutdown-plus-start, automatic re-arm before any model turn, a fresh extension-module rebind carrying all in-flight actionable closes exactly once, stale prior-generation callbacks, repeated transitions with exactly one live cycle, disappearance of the shutting-down refusal after a valid replacement activates, and terminal quit still refusing late rearm.
`tests/fm-watch-arm.test.sh` covers durable queue replay, real remote parent-replies ingestion into the authoritative status log, decision-only OPEN DECISIONS recovery, interrupted handling replay, generation-bound acknowledgement, a persistent live successor after recovery, a watcher close inside the handling window that must leave the printed acknowledgement valid, and the self-healing moved-generation acknowledgement that consumes its handled rows and names its remedy.
`tests/fm-watch-recovery-loop.test.sh` covers the once-per-generation announcement bound with the real Pi extension against a refused handling handshake, and a handling successor that must surface a real crew event instead of going blind.
`tests/fm-watcher-lock.test.sh` covers verified-successor attach, recovery publication before stale-lock removal, the typed self-eviction failure, bounded and successor-linked lifecycle rows, a poll's non-empty beacon that mtime-based readers judge by freshness alone and a size-based observer never reads as empty, and a SIGSTOP counterfactual that distinguishes a live PID from a stale beacon before classifying termination.
`tests/fm-subagent-pretool-check.test.sh` proves Claude retains only the non-status Bash seatbelts.
`tests/fm-claude-stop-autoarm.test.sh` covers the auto-arm's scope, stale and live session owners, unchanged AFK and need boundaries, single-flight, bounded failure retries, benign live-watcher cycle ends, one-notice failure episodes, and exit-2 translation.
It drives the real guard, watcher and Stop hook through a stalled remote observation, a long polling sleep, and a check sweep longer than the grace window, verifying delivery by the original owner and stale-beacon failure when the watcher stops making progress.
It checks observation cleanup on normal shutdown and Claude lease expiry, the errors and checkpoint receipt behavior when cleanup cannot be confirmed, and the operation budgets for checks, recovery reposts, and process-event launches.
It also covers generation-claim single-flight, stuck-claim supersession, superseded-owner silence, notice-marker refusal and retry, ownership-atomic episode reset, and the legacy upgrade shim; [`turnend-guard.md`](turnend-guard.md) owns those behavior contracts.
The suite's slow task-state cases check that the Stop hook attaches during a signal pass with either ordinary working-state checks or the pane-churn fallback, then receives the original watcher's wake.
The stalled-read case checks that a signal pass stalled on one read raises the stale-beacon failure.
`FM_CLAUDE_LIVE_E2E=1 tests/fm-claude-stop-autoarm-live-e2e.test.sh` starts with the reproduced stale-lock state, runs session start first, completes two immediate fixture cycles, and checks the competing-live-owner negative control.
It also runs a real parked watcher with a 40-second lease and 60-second native deadline, delivers an inbox note after that original deadline with no additional human turn, checks singleton ownership and exact acknowledgements, and verifies that held backlog alone does not renew.
Set `FM_CLAUDE_LIVE_E2E_KEEP=1` to retain the isolated transcripts and evidence.
`tests/fm-turnend-guard.test.sh` covers the cooperative `--claude` guard, including monotonic failed-epoch progression, the integrated bounded fail-open, post-alarm continuation suppression, and positive recovery reset; [`turnend-guard.md`](turnend-guard.md#regression-coverage) lists that suite's full generation and legacy claim coverage.

## Active limits and verification

A bare legacy Zellij tab title can match another task's home-scoped title when both records name the same pane.
A transient Zellij inventory read failure can let a retired record's legacy title match win ownership.
If the verified owner relaunches onto another pane while the away daemon is still resolving a stale wake's owner, the wake can be judged against that task's new endpoint.
A status signal for a task whose metadata was rolled back can match another live task sharing its timer key, which can postpone that task's pause reminder.
If an idle secondmate takes a Herdr or Zellij pane before an earlier worker's queued stale wake drains, the away daemon can start a stale timer for the secondmate and later report a false wedge.

The goal is continuity without a Pi, omp, or OpenCode model-memory re-arm step.
No zero-latency guarantee is claimed because lock verification, watcher startup, and bounded retry delays remain deliberate safety work.
OpenCode support targets persistent TUI sessions rather than headless `opencode run`.
Claude depends on the Stop `asyncRewake` rewake, Cursor depends on its awaited stop-hook park, Grok retains native background-completion notifications, and Codex retains bounded foreground checkpoints.

[`verification/supervision.md`](verification/supervision.md#watcher-continuity) records the current five-harness live evidence, the 2026-07-24 Stop-owned Claude auto-arm results, and exact opt-in commands.
