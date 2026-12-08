# Watcher liveness check and stop log

On a Claude primary, the next watcher is armed only when the helm's turn ends.
A question card left open keeps the turn open, so no watcher runs and nothing inside the helm can report it.
These two tools run outside the helm, on a systemd user timer, and only read.

## Liveness check

Every five minutes [`bin/fm-watcher-liveness.sh`](../bin/fm-watcher-liveness.sh) looks at one home and can send two alerts:

| Alert | Sent when |
| --- | --- |
| Watcher down | No healthy main watcher, and its last beat is more than 14 minutes old |
| Helm blocked on a human card | The verified helm transcript shows an unanswered `AskUserQuestion` open for more than 60 minutes |

The watcher alert therefore lands 14 to 19 minutes after the last beat.
It also fires during a single helm turn that runs that long, because no watcher runs then either.

Alerts go only through `bin/fm-urgent-alert.sh`, so the checked home needs [`config/packet-router-inbox`](configuration.md#packet-router-inbox-configpacket-router-inbox).
The check never arms, restarts, acknowledges, or answers anything, and writes nothing in the home.

The check stores the last alerted episode in its own state directory so each outage or card alerts once, however long it lasts.
A new watcher beat or a new card starts a new one.
The script's header says where the last alert is remembered.

The check exits nonzero when an alert could not be delivered or the live helm could not be verified, which marks the service failed in `systemctl --user status fm-watcher-liveness.service`.
An undelivered alert is tried again on the next tick.

The card check works only for a Claude helm.
Claude versions that write the tool call only after it is answered cannot supply a confirmed open card.
Run the [live guard](verification/runtime-backends.md#claude-open-question-card) after a Claude upgrade.

## Daily stop log

[`bin/fm-stop-log.py`](../bin/fm-stop-log.py) writes one `firstmate-stop-log-YYYYMMDD.md` per Pacific day: the helm session, its compacts, the longest stretch with no Stop, main watcher gaps over 300 seconds, and the day's human cards.
Text already in that day's file is kept, and running the same day again replaces only the generated entry.
The owner-only file is the only output that includes card headers, with credential-like text masked.

Gaps come from confirmed watcher coverage in the home's bounded cycle log and the live watcher lock.
The report identifies gaps whose recovery cannot be verified.

## Turn it on and off

Run these from the home that will hold the handoff files, after the checked home has this feature:

```sh
bin/fm-watcher-liveness-timer.sh install --home /path/to/checked-home
bin/fm-watcher-liveness-timer.sh status
bin/fm-watcher-liveness-timer.sh uninstall
```

The daily timer runs at 12:10 AM Pacific and fills missing days from installation through yesterday when WSL resumes.
The installer's help lists the log and Claude configuration directory options.
`uninstall` is the full rollback: it disables both timers and removes their unit files.

A systemd user timer runs only while the user has a login session, unless lingering is on.
`status` shows which applies.
