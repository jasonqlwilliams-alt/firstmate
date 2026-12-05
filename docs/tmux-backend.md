# tmux runtime backend

tmux is Firstmate's verified reference runtime backend and the fully supported baseline for secondmate homes.
[`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend) owns shared backend selection and metadata semantics.

## Setup

Install tmux 3.2 or newer with `brew install tmux` or your platform package manager.
A running tmux server must support `list-windows -f`.
If the client was upgraded while an older server was running, start a new server after the old sessions are no longer needed.
The universal harness and toolchain requirements are in [`configuration.md`](configuration.md#toolchain).

tmux is the hard default when no explicit setting or runtime auto-detection selects another backend.
Select it explicitly with local `config/backend` containing `tmux`, with `FM_BACKEND=tmux` for one launch, or by asking Firstmate to use tmux.
An explicit selection is also the opt-out from Herdr or cmux runtime auto-detection.

No provisioning is required before the first task.

## Watching the crew

For the best visible experience, launch the primary harness inside a tmux session:

```sh
tmux new -s firstmate
```

Crew tasks become windows in that session.
`tmux display-message -p '#S'` prints its name.
If the primary harness runs outside tmux, Firstmate creates or reuses a detached session with the exact name `firstmate`.

```sh
tmux attach -t firstmate
```

Firstmate creates task windows with the name `fm-<id>`.

```sh
tmux list-windows -t <session-name>
tmux select-window -t <session-name>:fm-<id>
```

Typing into an attached task window is authoritative direct intervention.
Routine supervision does not require attachment: `bin/fm-peek.sh <id>` captures a bounded tail and `FM_HOME=<home> bin/fm-send.sh <id> '<text>'` steers the recorded endpoint.

Verify setup by spawning a small task and confirming its `fm-<id>` window appears in the selected session.

## Current behavior and safety

### Task window cleanup

In ordinary teardown and forced secondmate child cleanup, closing a tmux window requires a complete window list for the exact recorded session, exactly one window with the recorded name, and a readable pane ID, PID, and terminal for each pane in that window.
Teardown leaves the window open and warns if it cannot verify that information or read caller ancestry.
It also leaves the window open and warns if a pane's PID matches teardown or an ancestor, or if a pane matches the launch pane ID or controlling terminal.
On Linux, teardown also requires a verified launch process session and leaves the window open if a target tmux server in its launch ancestry shares that session or has an unreadable process session.
Before closing the window by ID, tmux rechecks that the recorded session and window name still identify exactly the verified window and that its pane inventory is unchanged.
A moved or renamed window, a second exact-name match in the recorded session, a newly split pane, or an unreadable recheck stops the close and produces a warning.
If teardown already checked that the endpoint was agent-free, the close guard also requires the earlier pane binding and skips the close if that check found the endpoint missing.

Outside Linux, a job launched by the target tmux server can evade caller detection.
A wrapper that exits early after clearing the tmux environment can also hide the caller when no controlling terminal is available.
Teardown may close the window in those cases if the other checks find no caller evidence.
A skipped or unconfirmed tmux close allows the rest of teardown to proceed, including task record removal, so an operator can close a retained window manually when it is safe.

### Recorded pane targeting

At the start of a guarded operation on a recorded `session:window` target, Firstmate matches both names literally in tmux's inventory and binds the active pane of the one matching window.
If the recorded `fm-mate` window closes while `fm-mate2` remains open, `fm-peek` reports the recorded window missing.
An inconclusive inventory or matches to multiple distinct windows leave the endpoint unreadable.
On a tmux server with `exit-empty off`, a server with no remaining sessions may leave a closed endpoint unreadable until the server has a session again or stops.
The watcher's window-loss check uses the literal window inventory, so moving an active split does not mark the recorded window missing.
Within a guarded operation, liveness checks, capture, and input use the same pane binding even if the active split or a window or pane index changes.
Each guarded tmux command checks the server, session, and window identities and verifies that the bound pane still belongs to that window.
A guarded command refuses if the bound pane moves to another window, the recorded session loses its window link, or tmux restarts on the same socket.
Once the target is verified, tmux applies its configured input behavior, including any pane synchronization.
If the recorded tmux target is ambiguous or its inventory is inconclusive, a due doorbell attempt counts toward the watcher's retry limit without sending input, and the instruction stays queued for recovery.
Explicit pane selectors such as `session:0.1` use native tmux syntax when they do not resolve to task metadata.
Fresh tmux startup uses the binding returned at pane creation for worktree discovery, input, and cleanup.
Fresh window placement and duplicate detection use the literal destination session's ID and server lifetime.
If an existing window name contains a newline, a line of that name can match the requested name and cause fresh spawn to refuse it as a duplicate.
Muse uses that same binding when authenticating from the session environment, while stored credentials defer session discovery to window placement.
If tmux restarts between duplicate detection and window creation, a window can briefly run the replacement session's default command and creation hooks before read-back detects server reuse and guarded cleanup runs.
The creation receipt must agree with the resolved server, session ID, and literal session name.
After pinning the new window name, Firstmate checks that the literal route identifies exactly one window and that it is the window just created.
A mismatch triggers guarded cleanup of the new window and aborts the spawn.
A session or window rename after this read-back can leave the recorded route stale, and a duplicate window name can make it ambiguous.
A Rovo startup error can still name the original route after a late rename or duplicate.
Standalone `interrupt` and `exit` use recorded pane bindings.
During `relaunch`, both the stop and launch steps use session-scoped window lookup for liveness and native tmux selectors for input.
That liveness lookup can report an ID-shaped session name missing if it collides with a live session ID.
When relaunch recreates a missing endpoint, it uses the new window ID for worktree discovery.
[`fm-tmux-lib.sh`](../bin/fm-tmux-lib.sh) owns the binding, and [`fm-tmux-exact-target.test.sh`](../tests/fm-tmux-exact-target.test.sh) exercises it with a private tmux server.

### Aborted replacement cleanup

When abort cleanup closes a window from fresh startup, tmux checks its creation-time server, session, and window identities, the recorded names, and the bound pane's membership in the window in the same command that closes it.
An aborted relaunch uses the native window ID and the recorded session and window names in its close guard.
A mismatch leaves the window open.
The [private-server regression](../tests/fm-tmux-exact-target.test.sh) covers a moved pane, a renamed window, and ID reuse after a server restart.

### Agent liveness probe

A target-existence check proves only that the pane exists.
After [resolving the recorded window](#recorded-pane-targeting), the deeper tmux agent-liveness probe reads process names to distinguish a running harness from a bare idle shell.
It classifies recognized Claude, Codex, OpenCode, Pi, pi-signed, Grok, Kimi, Cursor, Muse, and Rovo process identities as `alive`, common shells as `dead`, an absent recorded window or lost pane binding as `missing`, unreadable state as `unreadable`, and every other process as `ambiguous`.
The process-name vocabulary behind those verdicts is owned by `bin/fm-agent-process-lib.sh` and shared with the Herdr adapter, which proves a registered agent against the same names ([herdr-backend.md](herdr-backend.md) "Restart and liveness behavior").
Only `dead` and `missing` authorize recovery because a false dead result could launch a duplicate agent.
Secondmate startup recovery and teardown checks that require an agent-free endpoint treat `missing` after a successful pane binding as `unreadable`.

For positive attribution, the probe combines two independent name sources rather than making either one load-bearing.
`#{pane_current_command}` and the pane tty foreground process group's kernel `comm` values expose different name fields, and which one retains executable identity is platform-dependent.
The foreground probe also reads argv[0] so an exact harness install-path component can carry the verdict when the other fields expose a rewritten process name.
Either source naming a verified harness is enough for `alive`, because a false `dead` is the one verdict that can start a duplicate agent on a live worktree, while a readable foreground process group settles the negative verdicts.

Scoping the second source to the foreground process group rather than to the pane's descendants is deliberate: a harness-named process left running in the background of an otherwise idle pane must not read as an agent.
The same scoping covers multi-process launchers without a special case, so the Pi Launcher path is attributed through its `pi-signed` wrapper and `pi` engine even though its title is the exact foreground command `pi-launcher`.
Direct executable identities `pi`, `pi-signed`, and `Pi` remain accepted exactly, and similar or prefixed process names are not accepted through those exact Pi-family entries.
Muse is likewise anchored to the exact `muse` launcher identity or the installed `muse-bin-<version>` prefix, so unrelated names such as `musescore` and `amuse` remain ambiguous.
omp is anchored to the exact `omp` identity for the same reason, so `ompd` and `comp` remain ambiguous.
Cursor is identified from its exact `cursor-agent` identity or versioned install tree in the foreground process path or structured argv[0]; a bare `node` or unrelated `agent` remains ambiguous.

The CI-enforced portable regression and opt-in real-harness drift guard follow the split owned by `.agents/skills/firstmate-coding-guidelines/SKILL.md`.
Run the real-harness guard after any harness upgrade and before trusting refreshed evidence.

### Composer, busy state, and delivery

Agent liveness and composer safety are separate checks.
The tmux reader is a thin adapter over the fleet-wide classifier in `bin/fm-composer-lib.sh`: it contributes one styled full-pane capture, the `#{cursor_y}` cursor row, and foreground-process identity probes, and the shape containing the cursor - a complete bordered box (titled bottom borders tolerated), a bare agent-glyph row with its wrapped input, opencode's left bar, or Pi's identity-corroborated separator pair - normally decides the verdict.
In a guarded snapshot, the cursor, screen, and any follow-up identity probe use the [same pane binding](#recorded-pane-targeting).
Real text in an identified shape is pending, while only positively proven emptiness reads empty.
A blank or otherwise unidentified cursor row reads `unknown` in the generic classifier, so the away-mode injector defers.
A foreground process proven to be Cursor is re-read cursorlessly because Cursor parks its terminal cursor below its footer.
That identity-gated exception preserves the strict container-proof rule for every other pane, so a modal dialog, a dead shell between stale rules, or a mid-redraw pane is never an injection target.
The shared classifier accepts a shell glyph as an empty agent composer only inside a bordered container.
A bare shell prompt is `unknown`, so away-mode escalation is never injected into a dead shell.

Busy state is not read from rendered text on this backend.
A task's busy, idle, unknown, or dead verdict comes from the semantic busy-state contract owned by `bin/fm-busy-lib.sh`; [architecture](architecture.md#busy-state-is-semantic-per-adapter) owns its boundaries.
The one remaining rendered-tail reader is Grok's isolated fallback inside that contract, which can only classify a Grok task.
The submit acknowledgement and away-mode supervisor-pane busy guard below still consult rendered output, but only to decide whether input can be delivered, never to decide recorded task state.
The supervisor guard selects only the detected primary harness's signature rather than a global union of vendor patterns.

[Recorded pane targeting](#recorded-pane-targeting) also applies to inbox doorbells, named keys, and verified submits.
Named key sends require a successful presence check against their operation target.
`bin/fm-tmux-lib.sh` owns type-and-submit verification.
It types a message once and retries Enter within the attempt budget while the composer reads `pending` or `pending-unproven`.
If sending Enter fails outside relaunch, the submit reports `unknown` immediately.
During relaunch, the submit still reads the composer after a failed Enter and applies the same pending-text retry rule.
See [Automatic Claude input](agent-control.md#claude-background-tasks-exit-confirmation) for when a typed send can write to a Claude task.
A proven empty composer confirms delivery, as can the busy-state signals described below.
Text left in established structure remains `pending`, text in ambiguous structure remains unproven, and unreadable or unsafe state remains unknown.
An ordinary local `fm-send.sh` text steer and every remote text steer no longer ride this verified submit at all: they become durable steering-inbox records plus best-effort constant doorbell lines (`bin/fm-task-inbox-lib.sh`).
`fm-send.sh` uses these verdicts for local harness-native invocations and explicit backend targets.
Its header owns the delivered-unconfirmed exit status and operator response.

OpenCode 1.18.4 has one busy-queue exception.
While OpenCode is mid-turn, Enter queues the message but leaves its text visible until the turn completes.
After the normal retry budget, only structurally proven pending text in a provably busy pane is accepted as queued, while an idle pane remains `pending` as a genuine swallowed Enter.
Ambiguous pending text never receives the busy-queue conversion.
A second, baseline-gated conversion covers harnesses whose mid-turn screen the classifier cannot identify (Pi replaces its separated composer while working): when and only when the pane was idle before the text was typed, an idle-to-busy transition across the submit's own Enter confirms delivery, the same turn-started signal Herdr reads natively.
Without that baseline, a busy-looking pane supplies no delivery acknowledgement for an `unknown` readback.
`tests/fm-tmux-submit-busy.test.sh` covers busy and idle panes with proven, ambiguous, and cleared composers.

## Limits and regression entry points

- tmux is the reference path and supports secondmate homes.

```sh
tests/fm-backend-tmux-smoke.test.sh
tests/fm-tmux-agent-liveness.test.sh
tests/fm-harness-liveness-drift-live-e2e.test.sh
tests/fm-composer-ghost.test.sh
tests/fm-kimi-harness.test.sh
tests/fm-cursor-harness.test.sh
tests/fm-muse-harness.test.sh
tests/fm-omp-harness.test.sh
tests/fm-tmux-submit-busy.test.sh
tests/fm-bootstrap.test.sh
```

[`verification/runtime-backends.md`](verification/runtime-backends.md#tmux) records the pane-targeting, foreground-process, and submit evidence.
See [cleanup endpoint identity](verification/runtime-backends.md#cleanup-endpoint-identity) for the window cleanup regression and its verification record.
