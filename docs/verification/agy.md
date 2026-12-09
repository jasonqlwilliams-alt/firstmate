# agy (Antigravity CLI) adapter verification

Active empirical evidence for the agy crewmate and scout adapter.
Every fact below was measured against a real agy on the date named; nothing here is inferred from the vendor's documentation alone.
[`.agents/skills/harness-adapters/references/harness/agy.md`](../../.agents/skills/harness-adapters/references/harness/agy.md) is the operating reference that consumes these facts, and [`tests/fm-agy-harness.test.sh`](../../tests/fm-agy-harness.test.sh) is the portable regression that pins the resulting logic with no agy installed.

## Environment

Measured 2026-09-08 on Linux x86-64 (WSL2), Antigravity CLI 1.1.27, account signed in as a Google AI Ultra subscriber.
Skill discovery and the `no-mistakes` validation trigger were measured 2026-10-16 on the same host with Antigravity CLI 1.4.0 and `no-mistakes` v1.72.0.

```
$ agy --version
1.1.27
$ file /home/jason/.local/bin/agy
ELF 64-bit LSB pie executable, x86-64 ... dynamically linked ... stripped
```

## Detection

`ANTIGRAVITY_AGENT=1` reaches tool subprocesses, and agy scrubs nothing it inherits.
Both halves come from one run: a print-mode turn was asked to dump its own tool environment while launched from a Claude Code session.

```
$ agy --dangerously-skip-permissions -p 'Run exactly this shell command ...: env | sort > .../env-dump.txt ...'
DONE.
$ grep -E '^(ANTIGRAVITY|CLAUDECODE)' env-dump.txt
ANTIGRAVITY_AGENT=1
ANTIGRAVITY_AGENTAPI_EXE=/home/jason/.local/bin/agy
ANTIGRAVITY_CONVERSATION_ID=cb762091-470e-49fe-a884-a8ba46503144
ANTIGRAVITY_LS_ADDRESS=localhost:43441
ANTIGRAVITY_LS_VERSION=cli-1.1.27
ANTIGRAVITY_PROJECT_ID=default-cli-project
ANTIGRAVITY_TRAJECTORY_ID=1be3d5ff-5016-4a1d-bbc1-dabe46d45d0a
CLAUDECODE=1
```

The inherited `CLAUDECODE=1` in that list is why `bin/fm-harness.sh` tests agy's marker before the `CLAUDECODE` line and why `bin/fm-spawn.sh` clears foreign markers at agy's launch boundary.
The marker is nonetheless required to appear alongside anchored `agy` ancestry, because the same `ANTIGRAVITY_*` namespace belongs to the Antigravity desktop app and IDE inside the same binary (`ANTIGRAVITY_EDITOR_READY`, `ANTIGRAVITY_EXTENSION_ACTIVATED`, `ANTIGRAVITY_SIDECAR_WEB_PORT` and others are present in it), so a terminal opened inside that app could export the name with no agy CLI running.

The live process name is the bare word `agy`:

```
$ ps -eo comm=,args= | grep -w agy
agy   agy --dangerously-skip-permissions -i Reply with exactly PONG and nothing else.
```

## Launch and workspace

`-i` (`--prompt-interactive`) starts the supervised TUI and auto-submits the brief with no extra Enter; the pane rendered the reply directly under the echoed prompt.

A SINGLE `--add-dir` REPLACES the workspace set rather than extending it.
Launched from a project directory with only the firstmate-owned hook directory added, the agent's own file tool could not see the project at all:

```
$ agy --dangerously-skip-permissions --add-dir <hooks-dir> -p 'Use your file-reading tool to read README.md ...'
TOOL-CANNOT-SEE-IT
... failed to read file: open <hooks-dir>/README.md: no such file or directory
```

and the hook payload's `workspacePaths` carried only `<hooks-dir>`.
Naming both restores the project and keeps the hook workspace:

```
$ agy --dangerously-skip-permissions --add-dir <project> --add-dir <hooks-dir> -p 'read README.md ... then run pwd'
probe
/.../agyprobe
workspacePaths = ['/.../agyprobe', '/.../agyhooks']
```

With no `--add-dir` at all, a shell tool call runs in the launch cwd, but the model may set its own `Cwd` argument on the call, so briefs must keep naming absolute paths.

## Hooks: the turn-end and busy source

agy loads `<workspace>/.agents/hooks.json` from every workspace path, including one outside the launch cwd.
A hooks file placed only in the added hook directory fired both handlers, in print mode and again in a supervised tmux pane.

The `Stop` payload observed at a normal turn end:

```json
{
  "conversationId": "8b9d0bd7-86f0-4210-a633-62e5b26aa4d4",
  "executionNum": 0,
  "error": "",
  "fullyIdle": true,
  "modelName": "gemini-3.8-flash-high",
  "terminationReason": "NO_TOOL_CALL",
  "transcriptPath": "/home/jason/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript_full.jsonl",
  "artifactDirectoryPath": "/home/jason/.gemini/antigravity-cli/brain/<id>",
  "workspacePaths": ["<hooks-dir>", "<project>"]
}
```

Two cautions recorded from that payload.
`workspacePaths` order is not stable: it matched the launch order in one run and was reversed in another, so nothing may key off position.
`fullyIdle` read `true` while a backgrounded shell task the same turn had started was still running, so it is not a reliable "everything finished" signal and firstmate does not read it.

`Stop` does NOT fire on a manual interrupt.
Escape sent mid-stream rendered `Interrupted . What should Antigravity CLI do instead?` and left the composer empty, and the hook's marker file was never recreated:

```
$ rm -f stop-hook.json ; <send Escape mid-turn> ; ls -l stop-hook.json
ls: cannot access 'stop-hook.json': No such file or directory
```

agy also exposes no session-end event; its five hook types are `PreToolUse`, `PostToolUse`, `PreInvocation`, `PostInvocation`, and `Stop`.
An interrupted or exited turn therefore leaves an open busy record standing, exactly as Claude's interrupt does, and the live endpoint read is what reclassifies it.

## Workspace trust

A fresh worktree is gated before the brief is read.
The dialog as captured from the pane:

```
Do you trust the contents of this project?

Antigravity CLI requires permission to read, edit, and execute files here.

> Yes, I trust this folder
  No, exit
```

`--dangerously-skip-permissions` does not suppress it; the launch above carried that flag and still showed the dialog.
Accepting it appended exactly the launched path to `trustedWorkspaces` in `~/.gemini/antigravity-cli/settings.json`, and the next launch in the same directory showed no dialog:

```
$ diff settings-before.json ~/.gemini/antigravity-cli/settings.json
14c14,15
<     "/home/jason/kun-agent-workspace"
---
>     "/home/jason/kun-agent-workspace",
>     "/.../scratchpad/agyprobe"
```

That store is a two-space pretty-printed JSON object whose other keys are `enableTelemetry` and `permissions`, which is the format [`bin/fm-agy-trust.sh`](../../bin/fm-agy-trust.sh) preserves.

## Autonomy, exit, and interrupt

`--dangerously-skip-permissions` auto-approved a bash tool call in a supervised pane with no gate; the busy pane rendered a braille spinner plus `Running command...` and a footer reading `esc to cancel`, against `? for shortcuts` at idle.

`/exit` (alias `/quit`) plus Enter exits cleanly and prints the resume line:

```
Resume with -c (or command below):
agy --conversation=84436b82-9899-4eb8-83be-cad8dd909af8
```

## Model and effort vocabularies

`agy models` reaches the account and lists ids the launch accepts.
The listing on the measured account was Gemini 3.8, 3.7, and 3.6 Flash at three efforts each, Gemini 3.1 Pro at two, `claude-sonnet-4-6`, `claude-opus-4-6-thinking`, and `gpt-oss-120b-medium`.
Both axes fail HARD rather than being ignored, which is why the spawn validates the model and caps the effort:

```
$ agy --effort xhigh -p 'hi'
Error: invalid model selection (--model "" --effort "xhigh"): invalid --effort "xhigh" (valid: low, medium, high)
$ agy --model not-a-real-model -p 'hi'
Error: invalid model selection (--model "not-a-real-model" --effort ""): model not-a-real-model is not recognized as a known model or custom model in settings
$ agy --effort high -p 'Reply OK'
OK
```

## Composer classification

The idle and short-draft captures of Antigravity CLI 1.4.12 on 2026-11-02 showed one composer row between two solid horizontal rules.
The captures used Herdr 0.9.5 (`herdr pane read <pane> --source visible --format ansi`) and a private tmux server.
The row opened with agy's `>` glyph, recorded in truecolor `38;2;122;162;247`.

| State | Composer row (plain) | Text styling |
|---|---|---|
| Idle, after any input | `>` | none |
| Idle or working, before the session's first input | `> Accept-edits mode: file edits auto-approved (shift+tab to cycle)` | truecolor `38;2;154;165;206` through Herdr, a palette colour under tmux |
| Typed, not submitted | `> zz probe` | default foreground |
| Idle after a completed turn, sometimes | rules and row absent; `How's the CLI experience so far? Help us improve:` / `[1] Good  [2] Fine  [3] Bad  [0] Skip` | - |

The footer row below the composer read `? for shortcuts` at idle and `esc to cancel` while working, as measured on 1.1.27 above.
Fed a real captured idle pane, pi's row rule reads the `>` glyph as typed content, which is why agy has its own harness-scoped rule rather than a widened pi one:

```
$ fm_composer_classify_screen "styled=1 cursor=1 identity=1" "$screen" 8 "pi<TAB>idle"
pending
```

On 2026-11-27, [`tests/fm-agy-composer-live-e2e.test.sh`](../../tests/fm-agy-composer-live-e2e.test.sh) captured Antigravity CLI 1.5.18 in a private 80x30 tmux 3.7c server with network egress blocked and a private home.
The capture shows the first-use mode hint in palette colour `38;5;103` and the `>` glyph in `38;5;111`.
The classifier reads the recorded hint as `pending`, so the doorbell withholds typing while this hint is visible.
The historical guard run reported the refusal before typing.

```
# agy 1.5.18 launched with no network egress and a private home
not ok - agy (1.5.18): idle composer never classified empty (last verdict: pending)
```

The [redacted screen](agy-composer/tmux-first-use-1.5.18.ansi) has its [cursor](agy-composer/tmux-first-use-1.5.18.cursor) at column 2, row 27.
In a separate verification with a disposable offline Gemini API profile, agy 1.5.24 passed the idle and fit checks and removed `? for shortcuts` after the guard typed `zz probe`.
The exact-draft check returned `unknown`, so the guard stopped before extending the draft.
The live wrapped-input capture remains deferred.

The opt-in guard uses the doorbell's classifier in its own 80-column tmux pane and leaves the probe text unsubmitted.
It requires a proven idle composer, checks the notice-width limit, and extends the short draft only after proving its exact text and rejecting a different expectation on the same frame.
For a wrapped draft it verifies that the rendered rows contain the whole draft and that the same frame neither reads `empty` nor proves the first row alone.
Run the OAuth-profile guard on Linux with network namespace support and an existing agy OAuth sign-in.

```bash
FM_AGY_COMPOSER_LIVE=1 FM_AGY_COMPOSER_LIVE_OAUTH=1 bash tests/fm-agy-composer-live-e2e.test.sh
```

The guard checks the shared live gate first.
An enabled guard skips without OAuth consent and checks for required tools only after consent.
The OAuth opt-in authorizes copying the operator's sign-in token into the temporary profile with mode `0600` after the launcher verifies network isolation.
The guard attempts to unlink the token copy when it sees the signed-in startup banner and requires its removal before sending any keystrokes.
On normal exit or a handled signal such as TERM, the guard attempts to unlink the token before contacting tmux, including when it cannot stop the server.
SIGKILL can interrupt cleanup, so the next enabled run checks for abandoned guard profiles under the same `TMPDIR` (default `/tmp`) before creating a new profile.
The guard owns the profile marker, so the shared fixture sweep leaves it in place.
Cleanup preserves active runs and only stops a tmux server in the same socket directory when its session workspace matches the profile.
After confirming tmux has stopped for that profile, cleanup uses `flock` to wait up to five seconds for the isolated process to release its profile lock before removing the files.
An inconclusive lookup, failed stop, or profile that cannot be removed leaves the marker for a later enabled run to retry.
Set `FM_AGY_COMPOSER_LIVE_CAPTURE_DIR` to save each wrapped screen and its cursor geometry together in a new subdirectory.
The export uses the frame checked for wrapping and blanks the rows above the opening composer rule while preserving cursor coordinates.
[`tests/fm-composer-lib.test.sh`](../../tests/fm-composer-lib.test.sh) uses the recorded rows and truecolor values to check the classifier's verdicts, including refusal on plain-text and multirow captures.
[`tests/fm-task-inbox.test.sh`](../../tests/fm-task-inbox.test.sh) uses an agy-shaped stub in a real tmux server to check screen refusals and the one-row fit boundary for the path-bearing notice.
Its 80-column regression scaffolds a brief with a symlink alias for a UTF-8 inbox path, checks launch-brief precedence, and verifies that the stub submits the exact short notice and acknowledges the queued record.
See [Harness support](../configuration.md#harness-support) for the operator-facing doorbell limits.

## Skills and no-mistakes validation trigger

Measured 2026-10-16 on `/home/jason/.local/bin/agy` (`1.4.0`, ELF 64-bit Go binary) and `/home/jason/.local/bin/no-mistakes` (`v1.72.0`) with `no-mistakes` installed at `~/.agents/skills/no-mistakes` and `~/.claude/skills/no-mistakes`, and absent from `~/.gemini/config/skills/` and the isolated project workspace:

```
$ /home/jason/.local/bin/agy --version
1.4.0
$ /home/jason/.local/bin/no-mistakes --version
no-mistakes v1.72.0 (9fcc865) 2026-09-08T13:12:43Z
$ agy --dangerously-skip-permissions --add-dir <isolated-project> --add-dir <hooks-dir> --model gemini-4-argon-high --effort high -p '/skills'
Available skills:
- **agy-customizations**: Comprehensive guide and reference for the Antigravity Customization System...
- **antigravity-guide**: Provides a comprehensive guide, quick reference, and sitemap for Google Antigravity (AGY)...
- **continuum-master-librarian**: ...
- **fable-adversarial-review**: ...
- **internet-research-courier**: ...
```

In a supervised interactive TUI session (`agy -i` in an isolated Herdr lab pane, verified on both the authorized worker profile `--model gemini-4-argon-high --effort high` and `--model gemini-3.8-flash-high --effort high`), sending `/no-mistakes` + `Enter` to the idle composer is rejected by the client-side TUI slash-command parser without firing `PreInvocation` or starting a model turn:

```
> Unknown command: /no-mistakes
```

By contrast, non-interactive print mode (`agy -p '/no-mistakes'`) does not run the interactive TUI composer slash gate on unrecognized `/<name>` strings; it forwards `/no-mistakes` to the model as a regular user message (in one run the model guessed and invoked `no-mistakes axi run` with a fabricated `--intent`; in a second run the model replied `` `/no-mistakes` is not a built-in slash command or active custom skill/workflow in this workspace, so it was sent as a regular message. ``).

Two counterfactual checks isolate the discovery rule:

1. Adding `<workspace>/.agents/skills/no-mistakes/SKILL.md` to the `--add-dir` project workspace caused `-p '/skills'` to list `no-mistakes`, `-p '/no-mistakes'` to load the skill, and the interactive `-i` TUI on `--model gemini-4-argon-high --effort high` to accept `/no-mistakes` + `Enter`, fire `PreInvocation`, and start a turn (`> /no-mistakes` / `Working...`) instead of printing `> Unknown command: /no-mistakes`.
2. Placing `.agents/skills.json` with `{"entries":[{"path":"/home/jason/.agents/skills","enabled":true}]}` in `<hooks-dir>/.agents/skills.json` did NOT cause `-p '/skills'` to discover `no-mistakes`.

Because `no-mistakes init` configures only the repository gate and does not vendor `.agents/skills/no-mistakes` into project worktrees, `/no-mistakes` is unavailable in ordinary `agy` project workspaces.
When a supervisor sends `/no-mistakes` through `bin/fm-send.sh`, the leading `/` also routes the text to the typed slash-command plane rather than `state/<id>.inbox/`, where the interactive TUI composer rejects `/no-mistakes` without starting a turn (`rakazo-gemini-4-model-support-20261013`).
Steering in natural language (without a leading `/`) routes through `state/<id>.inbox/`, and a fresh interactive `agy` 1.4.0 worker (`--model gemini-4-argon-high --effort high`) in the same isolated project copy lacking `.agents/skills/no-mistakes` followed the updated [`bin/fm-dod-lib.sh`](../../bin/fm-dod-lib.sh) Definition of done by running `no-mistakes axi run --help` and invoking `no-mistakes axi run --intent "<Captain's intent>"` directly.

## Workspace residue

None.
After a full launch, tool call, interrupt, and exit cycle, the project directory contained only its own files; agy's transcripts and artifacts live under `~/.gemini/antigravity-cli/`.

## Refreshing this record

Re-run the commands above against the installed agy after a version bump, and run [`tests/fm-agy-harness.test.sh`](../../tests/fm-agy-harness.test.sh) for the portable half.
Use the [agy-specific guard and fixture regressions](#composer-classification) to refresh composer verification.
