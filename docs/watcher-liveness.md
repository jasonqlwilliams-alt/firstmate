# Watcher liveness check and stop log

On a Claude primary, the next watcher is armed only when the helm's turn ends.
A question card left open keeps the turn open, so no watcher runs and nothing inside the helm can report it.
These two tools run outside the helm, on a systemd user timer, and only read.

## Liveness check

Every five minutes [`bin/fm-watcher-liveness.sh`](../bin/fm-watcher-liveness.sh) looks at one home and can send two alerts:

| Alert | Sent when |
| --- | --- |
| Watcher down | No healthy main watcher, and its last beat is more than 14 minutes old |
| Helm blocked on a human card | The helm has waited on a human for more than 60 minutes |

The watcher alert therefore lands 14 to 19 minutes after the last beat.
It also fires during a single helm turn that runs that long, because no watcher runs then either.

Alerts go only through `bin/fm-urgent-alert.sh`, so the checked home needs [`config/packet-router-inbox`](configuration.md#packet-router-inbox-configpacket-router-inbox).
The check never arms, restarts, acknowledges, or answers anything, and writes nothing in the home.

Each outage or card alerts once, however long it lasts.
A new watcher beat or a new card starts a new one.
The script's header says where the last alert is remembered.

The check exits nonzero when an alert could not be delivered or the helm's status could not be read, which marks the service failed in `systemctl --user status fm-watcher-liveness.service`.
An undelivered alert is tried again on the next tick.

The card check works only for a Claude helm.
It depends on Claude Code's own session record, so run the [live guard](verification/runtime-backends.md#claude-open-question-card) after a Claude upgrade.

## Daily stop log

[`bin/fm-stop-log.py`](../bin/fm-stop-log.py) writes one `firstmate-stop-log-YYYYMMDD.md` per Pacific day: the helm session, its compacts, the longest stretch with no Stop, main watcher gaps over 300 seconds, and the day's human cards.
Text already in that day's file is kept, and running the same day again replaces only the generated entry.

Gaps come from the home's watcher cycle log, which is size-capped and reaches back only a few days, so backfill soon or the entry will say the gaps cannot be derived.

## Turn it on and off

Run these from the home to be checked, after it has this feature:

```sh
bin/fm-watcher-liveness-timer.sh install --home "$PWD"
bin/fm-watcher-liveness-timer.sh status
bin/fm-watcher-liveness-timer.sh uninstall
```

Add `--stop-log-dir <dir>` to `install` to also write the stop log each night at 12:10 AM Pacific.
`uninstall` is the full rollback: it disables both timers and removes their unit files.

A systemd user timer runs only while the user has a login session, unless lingering is on.
`status` shows which applies.
