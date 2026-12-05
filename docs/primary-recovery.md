# Recover a missing primary

Firstmate owns cold boot of its primary; the terminal backend restores topology, while the new primary restores fleet supervision from durable records.
Use [`bin/fm-primary-start.sh`](../bin/fm-primary-start.sh) from an ordinary operator terminal when the primary is absent.
Its header and `--help` own the exact flags, launch receipt, refusal behavior, readiness fields, and exit statuses.
The first version supports Herdr with Claude only.
It does not configure host autostart or restart a running primary.

## Start

If the home uses fresh sessions per brief, follow the [brief handoff procedure](#fresh-session-per-brief).

Run the command from an installed Firstmate checkout, selecting the operational home and named Herdr session explicitly:

```sh
bin/fm-primary-start.sh start \
  --home /absolute/path/to/firstmate --backend herdr --session default \
  --harness claude
```

The home must already be a primary checkout with its tracked Claude hooks and private state directory.
Use the actual operational home rather than a task worktree or secondmate home.
The launch adopts the home's [Claude permission mode](configuration.md#claude-permission-mode-configclaude-permission-mode), including its fail-closed handling of invalid settings.
It selects no model or effort override.
The initial instruction is supplied once to interactive Claude; do not send another `fm` prompt after submission.

The launcher reuses a running compatible Herdr server or starts a positively stopped selected server through the existing backend owner.
It preserves other workspaces and creates a fresh launch pane only in a workspace with both the home's exact Herdr label and structural primary-home evidence, or creates a new home workspace.
A display-renamed helm workspace is not adopted on cold boot; the launcher creates a fresh primary workspace.
A label or old endpoint ID alone never authorizes adoption.
An already-live primary is reported without another launch or prompt.
It never stops, updates, deletes, moves, or reconfigures a server or pre-existing pane.

On a timeout or unknown create/launch outcome, inspect the retained launch receipt and exact pane before retrying.
The command deliberately refuses a queued or unaccounted partial launch rather than sending the startup instruction again.
Resolve any trust or first-use permission dialog interactively; the launcher does not answer it with keys.
Never delete the session lock to make a second primary start.
Run `bin/fm-lock.sh status` to inspect the current lock.
Treat `uncertain` or `unreadable` as a reason to investigate before attempting recovery.
See the [lock command](../bin/fm-lock.sh) for the status verdicts and [launch-bound ownership](configuration.md#launch-bound-session-ownership-configsession-lock-owner) for the per-home rollout.

## Finish recovery in the primary

1. Read the native SessionStart digest and verify lock acquisition and completed initialization.
   If the hook did not deliver it, run session-start exactly once inside the new primary, following its normal startup contract.
2. Keep private utility tabs and relabel helpers deferred while the current startup generation recovers secondmates.
   The digest is composed concurrently with that recovery, so a completed digest does not establish that the deferred work finished.
3. Read `bin/fm-startup-network.sh report`, handle its results, and follow the existing secondmate recovery owners.
   If the stage is still running, use its bounded wait or ordinary completion wake; do not start a competing sweep.
   After a settled failed or incomplete run, its foreground `run --locked 1` path can retry under the lock-owning primary.
4. Verify readiness with the exact discovered primary workspace and session.
   Only after recovery is ready may a home-specific layout run, with those exact IDs.

```sh
bin/fm-primary-start.sh ready \
  --home /absolute/path/to/firstmate --backend herdr --session default \
  --harness claude --workspace <exact-workspace-id>
```

`agent_detected` proves an interactive primary was found.
`primary_initialized` additionally binds its live process to the session lock and [completed startup record](sessionstart-nudge.md#source-routing).
`recovery_ready` requires the current successful locked startup generation and verified secondmate endpoint ownership.
Readiness exits successfully for the initialized, recovered primary so it can gate a private layout.
It performs no repairs or lifecycle actions and starts no server.

Recovery verification needs the separate second-mate home-binding support whenever registered secondmates exist.
If local binding support is absent or remote control rejects the bound-home state check, readiness reports recovery as unverified and keeps the other results independent.
Missing, malformed, duplicate, foreign, or unreadable routes remain unready, including remote secondmates whose current binding cannot be confirmed.
An unreachable mate can therefore defer cosmetic tabs while the primary continues supervision.

`supervision_healthy` is a separate result: [Claude's emitted supervision protocol](supervision-protocols/claude.md) owns Stop-hook watcher arming and re-arming.
The outer launcher and readiness check never arm a second watcher.
During the first recovery turn, readiness can succeed before the first Stop arms the watcher; verify supervision health after that Stop when supervision is required.
Under Claude autoarm, a fresh watcher beacon remains healthy during the next turn after the watcher exits; stale or absent evidence is unhealthy unless the current autoarm recovery generation proves the handoff.
No watcher is needed when the home has no supervision demand.

## Fresh session per brief

The primary coordinates and supervises the brief, and delegates build work to workers.
Preparation requires a live Claude that owns the lock with a verified process start token.
If the current Claude owns a PID-only lock, run `bin/fm-lock.sh` from inside that Claude with the flag disabled, then verify that `state/.lock.start` contains the PID from `state/.lock` and its start token and that `bin/fm-lock.sh status` reports the owner live.
Follow the [quota watch retirement procedure](backup-helm.md#arm) before enabling the [local flag](configuration.md#fresh-claude-session-per-brief-configfresh-session-per-brief).

1. Within the current lock-owning Claude, save a JSON checkpoint that resolves inside the home's private `data/` directory.
   Include the brief's goal, completed work (use "none yet" when applicable), current state, evidence paths, exact next action, fences, and any dated decisions.
   Supply at least one evidence path or a single `none - <reason>` entry when no evidence exists.
   The `prepare-fresh` help describes the fields.
   Preparation rejects a symlinked `.tasks.toml` when resolving a backlog adapter.
   Run `bin/fm-primary-start.sh prepare-fresh --home <absolute-home> --brief <id> --checkpoint <json-file>`.
   If the wake queue mutex disappears during inspection, preparation can refuse, and you can retry after the queue settles.
   If writing the snapshot fails, preparation declines to publish a new note or receipt.
   After preparation succeeds, keep the printed path to the note in `data/session-handoffs/` and finish the outgoing session normally.
   You can copy the private note if you need a record elsewhere.
2. From an operator terminal, use the [start command](#start) with the same `--brief <id>`.
   It launches a new Claude session without restoring a transcript.
   The bound lock owner receives the private note's path during full startup, including when startup runs manually.
   Compaction can replay the handoff pointer if initial startup emitted it but did not publish its completion record.
   If the note becomes unavailable after lock acquisition, follow the durable records in the digest.
   The note captures in-flight work, open holds with their owners, workers and their recorded panes, open decision events and their source paths, and unacknowledged wakes.
   Persistent secondmate routes can appear even when idle, so check pending replies and the startup digest's secondmate inventory to identify active work.
   The handoff reads the same operator-configured backlog as the home's own backlog tools, including any selected adapter ([backlog configuration](configuration.md#backlog-backend-taskstoml--configbacklog-backend)).
   The adapter resolves its own data path.
   For non-captain holds, the note uses the recorded category and reason, and the category alone may leave the person responsible unclear.
   Decision headings can be empty, and the open-decision section can reference a status log with no open events.
   The checkpoint supplies the current brief state.
   Ordinary worker metadata does not record a worker state field.
   If a Markdown task title contains hold-annotation syntax, the handoff may misreport that hold, so verify it in the original backlog.
   Reconcile this snapshot against the normal startup digest, which can include newer events.

If preparation reports an unsettled prior launch, retry `start` without a brief argument in its recorded Herdr session while its owner is live, or archive the receipt only after verifying the prior launch is retired.
After a lost launch response, settling a prepared receipt can confirm the lock owner even if its pane has yet to receive the usual `helm` name.
The outgoing process must exit before the successor can claim the lock.
The lock continues to name the outgoing PID until the bound successor publishes its own PID and process start token through the home's existing lock writer.
With the flag enabled, only a verified Claude process in the Herdr terminal recorded for the prepared handoff can take ownership, including after an interrupted publication.
If the final liveness check finds that the successor exited during pane verification, the lock still names the predecessor and the handoff remains pending.
If publication stops between writing the start token and PID and the predecessor's PID is reused, a retry can temporarily mistake the unrelated harness for the outgoing owner and refuse takeover.
The recorded Herdr client must remain available for that ownership check.
The [Claude Stop hooks](turnend-guard.md#harness-integrations) follow the new owner, and the successor uses the usual inbox and wake-drain procedures.

Wait for any outstanding launch attempt to settle before removing the flag, because a fresh claimant already verifying its recorded pane can still acquire the lock.
To roll back, exit the fresh session if it owns the lock, remove `config/fresh-session-per-brief`, and run `claude --resume <prior-session-id>` in the home.
A fresh launch that has yet to acquire the lock is refused while the flag is absent, even if its pane stays open and a later `start` replaces the launch receipt.
The refusal uses the handoff note path carried by the session and still applies if the note has been moved or deleted.
The resumed Claude takes the lock through the normal startup path.
Use the [session launcher](configuration.md#launch-bound-session-ownership-configsession-lock-owner) to run the resume command if the home uses launch-bound ownership.
Exit any read-only fresh Claude left by rollback before preparing or launching another brief.
If both the refused and resumed sessions stay open in the same Herdr session, `start` and `ready` can report ambiguous readiness, and a later start can select the previous brief's pane.
The handoff files require no migration and can stay in place.

## Ownership boundaries

Keep any home-specific layout behind the read-only readiness gate, immediately before its first side effect.
Private wrappers should select the home and session, then delegate to the tracked command.
The tracked launcher never executes private layout scripts.
Changing private helpers or standing home preferences is a separate operation for that home's owner.

The [backup helm](backup-helm.md) remains the owner of quota-triggered live handover to a successor in an existing pane.
The secondmate restart tool remains the owner of persist-before-restart updates to running secondmates.
Neither is a cold-boot prerequisite.

The fake-backed regression entry point is `bin/fm-test-run.sh tests/fm-primary-start.test.sh`.
`tests/fm-session-start.test.sh` covers handoff delivery to the new lock owner and compaction after completed startup.
These fixture suites simulate recovery and leave interactive recovery verification to the operator.
