# FirstMate stop log, 2026-12-06

Source scan of the helm session and the main watcher cycle log. Times are America/Los_Angeles (PT).

<!-- fm-stop-log:begin -->

<!-- fm-stop-log:through=1796630400 -->

## Daily entry, 2026-12-06

Covers 2026-12-06 12:00:00 AM PT to 2026-12-07 12:00:00 AM PT.

<!-- fm-stop-log:helm=51355b8e97472bdaf508eb9e2195d82146db48ee37f865368a8b1a6b79bd1786 11111111-2222-3333-4444-555555555555 -->

| Field | Value |
| --- | --- |
| Helm session id | `11111111-2222-3333-4444-555555555555` |
| Total compact count | 3 |
| New compacts since the last entry | 1 (last entry ran to 2026-12-06 12:00:00 AM PT) |
| Longest stretch with no Stop | 15h 05m 00s, from 2026-12-05 04:12:00 PM PT (Stop) to 2026-12-06 07:17:00 AM PT (Stop) |

### New compacts

| Time PT | Tokens before | Tokens after |
| --- | --- | --- |
| 2026-12-06 08:13:27 PM PT | 700,000 | 40,000 |

### Open human cards

| Header | Opened PT | Answered PT | Duration |
| --- | --- | --- | --- |
| [withheld] | 2026-12-05 04:21:00 PM PT | 2026-12-06 07:12:00 AM PT | 14h 51m 00s |

### Main watcher gaps over 300 s

| Start PT | End PT | Duration |
| --- | --- | --- |
| 2026-12-05 04:12:00 PM PT | 2026-12-06 07:17:00 AM PT | 15h 05m 00s |
| 2026-12-06 11:59:00 PM PT | recovery unverified as of 2026-12-07 12:10:00 AM PT | 11m 00s |

Gaps before sample collection are inferred from watcher cycles and the live lock.

<!-- fm-stop-log:end -->
