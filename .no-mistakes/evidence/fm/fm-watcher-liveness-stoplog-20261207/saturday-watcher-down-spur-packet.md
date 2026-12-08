---
type: continuum-packet
schema: packet-router/v1
kind: urgent-alert
id: pkt-urgent-main-watcher-down-1796515845
from: firstmate
role_target: spur
priority: high
ask_of: spur
created_at_pt: "2026-12-05T16:25:00"
ttl_hours: 6
dedupe_key: "fm:main-watcher-down-1796515845"
source_class: H
---

URGENT-ALERT v1
dedupe_key: fm:main-watcher-down-1796515845
source: firstmate / main-watcher-down-1796515845
class: H
why: No healthy main watcher: its last beat was 2026-12-05 04:10 PM PT, 14 minutes ago.
blocked: Wakes, inbox notes and worker events are not reaching the helm.
ask: Open the helm terminal and see what is holding its turn open.
action_hint: Check the helm terminal
link:
