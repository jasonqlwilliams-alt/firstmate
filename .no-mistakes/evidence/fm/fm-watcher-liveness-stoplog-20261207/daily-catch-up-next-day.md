# FirstMate stop log, 2026-12-06

Source scan of the helm session and the main watcher cycle log. Times are America/Los_Angeles (PT).

<!-- fm-stop-log:begin -->

<!-- fm-stop-log:through=1796630400 -->

## Daily entry, 2026-12-06

Covers 2026-12-06 12:00:00 AM PT to 2026-12-07 12:00:00 AM PT.

<!-- fm-stop-log:helm=981879e6b999505499d67f6aaa93ff9414e471b570e66e3ae46d28d976fb000e 11111111-2222-4333-8444-555555555555 -->

| Field | Value |
| --- | --- |
| Helm session id | `11111111-2222-4333-8444-555555555555` |
| Total compact count | 3 |
| New compacts since the last entry | 1 (last entry ran to 2026-12-06 12:00:00 AM PT) |
| Longest stretch with no Stop | 16h 52m 00s, from 2026-12-06 07:18:00 AM PT (Stop) to 2026-12-07 12:10:00 AM PT (still open when this was written) |

### New compacts

| Time PT | Tokens before | Tokens after |
| --- | --- | --- |
| 2026-12-06 08:13:14 PM PT | 323,456 | 25,678 |

### Open human cards

| Header | Opened PT | Answered PT | Duration |
| --- | --- | --- | --- |
| [withheld] | 2026-12-05 04:22:00 PM PT | 2026-12-06 07:17:00 AM PT | 14h 55m 00s |

### Main watcher gaps over 300 s

| Start PT | End PT | Duration |
| --- | --- | --- |
| 2026-12-05 04:10:45 PM PT | 2026-12-06 07:10:00 AM PT | 14h 59m 15s |
| 2026-12-06 11:59:59 PM PT | recovery unverified as of 2026-12-07 12:10:00 AM PT | 10m 01s |

Gaps before sample collection are inferred from watcher cycles and the live lock.

<!-- fm-stop-log:end -->
