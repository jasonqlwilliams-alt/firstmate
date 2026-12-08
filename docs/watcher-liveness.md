# Watcher liveness check and stop log

On a Claude primary, a human prompt can keep the turn open and delay [Stop-hook re-arm](watcher-continuity.md#ownership).
Two optional systemd user timers on WSL check liveness and write daily reports outside the helm.

## Liveness check

On a five-minute schedule, [`bin/fm-watcher-liveness.sh`](../bin/fm-watcher-liveness.sh) checks one home and can send two alerts:

| Alert | Sent when |
| --- | --- |
| Watcher down | The main watcher fails the [lock and beacon health check](../bin/fm-wake-lib.sh), and its last recorded beat is more than 14 minutes old |
| Helm waiting on a human prompt | The verified helm's terminal is sampled as blocked more than 60 minutes after the first consecutive blocked tick |

With regular ticks, the watcher alert is due roughly 14 to 19 minutes after the last beat, including during a long Claude turn.
A missing beacon leaves the check without an age and suppresses the watcher alert.

Both alerts are URGENT-ALERT packets for Spur and go through `bin/fm-urgent-alert.sh` to the checked home's [configured Packet Router inbox](configuration.md#packet-router-inbox-configpacket-router-inbox).
The check leaves watcher and helm state untouched and never arms or restarts the watcher, acknowledges wakes, or answers prompts.

The check keeps its alert and observation state outside the checked home so each watcher outage or sampled prompt wait alerts once.
Prompt alerts cover both question cards and permission prompts.
A new watcher beat starts a new watcher episode.
An unblocked tick, a failed read, a gap of more than seven minutes between ticks, or a change of helm endpoint resets the clock for the next blocked tick.
The liveness check gives its terminal probe 30 seconds.
Answering one prompt and opening another between ticks can look like one continuous wait.
The liveness script's help identifies its state directory.

The liveness service reports a failure if it cannot verify the recorded helm's prompt state, save its observations, or write a due alert packet.
It retries a packet write on the next tick if the alert is still due.

The prompt check uses Herdr's native blocked state for the pane containing the live session-lock holder.
When that mapping is unavailable, it can use the pane from the [primary launch receipt](primary-recovery.md) if the verified lock holder is in that pane.
Claude may withhold the card from the transcript until the answer, as observed in [Claude transcript verification](verification/runtime-backends.md#claude-open-question-card).

## Daily stop log

[`bin/fm-stop-log.py`](../bin/fm-stop-log.py) writes one `firstmate-stop-log-YYYYMMDD.md` per Pacific day.
It reports each verified Claude helm session's ID, total compact count through the report cutoff, new compacts since the previous entry, and the longest stretch without a Stop that overlaps the day.
Each new compact lists its Pacific time and the token counts before and after when those counts are available.
The report also lists main watcher gaps over 300 seconds and the day's recorded question cards.
Text already in that day's file is kept, and running the same day again replaces only the generated entry.
The no-secrets requirement takes precedence over the requested header field.
Every card row shows `[withheld]` in place of the header and records the opening time, outcome, and duration.
Once the transcript records an answer, dismissal, or abandonment, scheduled runs can revise the daily reports the card overlapped.
The report flags an unavailable prompt check and can show a currently blocked prompt whose timing is missing from the transcript.
The report verifies ownership against the current session lock and retains that evidence for later reports.
Historical sessions without that evidence are omitted.
A helm replaced before its first daily report can be missed.

For the one-time backfill, put only the three QA-verified receipt entries in a private allowlist.
The allowlist is a JSON object keyed by Pacific date (`YYYY-MM-DD`).
Each value contains the verified session UUID in `session_id` and the exact Pacific time in `time_pt` (`HH:MM:SS`, 24-hour clock).
This example uses synthetic values.

```json
{
  "2026-04-06": {
    "session_id": "11111111-2222-3333-4444-555555555555",
    "time_pt": "21:00:00"
  }
}
```

Choose a past Pacific date to select its allowlist entry.
Adding a row requires a unique compact at that second in the selected session's transcript for the checked home.
Run `bin/fm-stop-log.py --help` for the default allowlist path, path override, and invocation.
Backfill skips compacts already reported and adds missing rows to a separate table that later daily runs preserve.

The liveness job keeps a bounded ledger of five-minute watcher health samples and beacon ages in its own state directory.
Daily reports use this ledger to show outages and flag missing observation intervals, even if the same watcher resumed before the report ran.
When a restart cannot be verified independently, the next healthy sample gives an upper bound on recovery.
Periods before collection began use labeled estimates from the cycle log and live lock.
Scheduled runs close recorded watcher gaps when recovery is verified.

## Turn it on and off

Run the installer from the home that will hold the handoff files, with an existing `data/` directory beside its `bin/` directory.
The checked home must already have this feature, and the WSL systemd user manager must be running.
The services need Python 3.9 or newer as `python3`, with `America/Los_Angeles` time-zone data.
The prompt check needs Herdr and `jq` available to the user service.

```sh
bin/fm-watcher-liveness-timer.sh install --home /path/to/checked-home
bin/fm-watcher-liveness-timer.sh status
bin/fm-watcher-liveness-timer.sh uninstall
```

The daily timer runs at 12:10 AM Pacific and catches up after downtime.
It fills missing or partial entries there from the installation date through yesterday.
Set `CLAUDE_CONFIG_DIR` in the installer's environment when the helm uses a nondefault Claude store.
Reinstalling for the same home and destination preserves the start date.
`uninstall` disables both timers, stops their services, and removes the unit files.

A systemd user timer runs only while the user has a login session, unless lingering is on.
`status` shows which applies.
