# Watcher liveness check and stop log

On a Claude primary, the next watcher is armed only when the helm's turn ends.
A question card left open keeps the turn open, so no watcher runs and nothing inside the helm can report it.
These two tools run outside the helm, on a systemd user timer, and only read.

## Liveness check

Every five minutes [`bin/fm-watcher-liveness.sh`](../bin/fm-watcher-liveness.sh) looks at one home and can send two alerts:

| Alert | Sent when |
| --- | --- |
| Watcher down | No healthy main watcher, and its last beat is more than 14 minutes old |
| Helm waiting on a human prompt | The verified helm's terminal is sampled as blocked more than 60 minutes after the first consecutive blocked tick |

The watcher alert therefore lands 14 to 19 minutes after the last beat.
It also fires during a single helm turn that runs that long, because no watcher runs then either.

Alerts go only through `bin/fm-urgent-alert.sh`, so the checked home needs [`config/packet-router-inbox`](configuration.md#packet-router-inbox-configpacket-router-inbox).
The check never arms, restarts, acknowledges, or answers anything, and writes nothing in the home.

The check stores the last alerted episode in its own state directory so each watcher outage or sampled prompt wait alerts once.
Prompt alerts use the `helm-waiting-on-human` packet kind and cover both cards and permission prompts.
A new watcher beat starts a new watcher episode.
An unblocked tick, a failed read, a gap of more than seven minutes between ticks, or a change of helm endpoint resets the clock for the next blocked tick.
The scheduled terminal probe times out after 30 seconds.
Answering one prompt and opening another between ticks can look like one continuous wait.
The script's header says where the last alert is remembered.

The check exits nonzero when an alert could not be delivered or the recorded helm's prompt state could not be verified, which marks the service failed in `systemctl --user status fm-watcher-liveness.service`.
An undelivered alert is tried again on the next tick.

The prompt check uses Herdr's native blocked state for the pane containing the live session-lock holder.
When that mapping is unavailable, it can use the pane from the [primary launch receipt](primary-recovery.md) if the verified lock holder is in that pane.
Claude may withhold the card from the transcript until the answer.

## Daily stop log

[`bin/fm-stop-log.py`](../bin/fm-stop-log.py) writes one `firstmate-stop-log-YYYYMMDD.md` per Pacific day: the helm session, its compacts, the longest stretch with no Stop, main watcher gaps over 300 seconds, and the day's human cards.
Text already in that day's file is kept, and running the same day again replaces only the generated entry.
The no-secrets requirement takes precedence over the requested header field.
Every card row shows `[withheld]` in place of the header and records the opening time, outcome, and duration.
Scheduled runs update every report the card overlapped once its answer, dismissal, or abandonment appears in the transcript.
The daily entry reports when the prompt check is unavailable or a prompt is open before the transcript provides its timing.
The report verifies ownership against the current session lock and retains that evidence for later reports.
Historical sessions without that evidence are omitted.
A helm replaced before its first daily report can be missed.
The one-time backfill selects each of the three QA receipt events by its exact session ID and receipt timestamp to the second.
It skips compacts already reported and adds missing rows to a separate table that later daily runs preserve.

The liveness job keeps a bounded ledger of five-minute watcher health samples and beacon ages in its own state directory.
Daily reports use this ledger to show outages and flag missing observation intervals, even if the same watcher resumed before the report ran.
When a restart cannot be verified independently, the next healthy sample gives an upper bound on recovery.
Periods before collection began use labeled estimates from the cycle log and live lock.
Scheduled runs close recorded watcher gaps when recovery is verified.

## Turn it on and off

Run these from the home that will hold the handoff files, after the checked home has this feature:

```sh
bin/fm-watcher-liveness-timer.sh install --home /path/to/checked-home
bin/fm-watcher-liveness-timer.sh status
bin/fm-watcher-liveness-timer.sh uninstall
```

The daily timer runs at 12:10 AM Pacific and fills missing days in the installer's `data/` directory from installation through yesterday when WSL resumes.
Set `CLAUDE_CONFIG_DIR` in the installer's environment when the helm uses a nondefault Claude store.
Reinstalling for the same home and destination preserves the start date.
`uninstall` disables both timers, stops their services, and removes the unit files.

A systemd user timer runs only while the user has a login session, unless lingering is on.
`status` shows which applies.
