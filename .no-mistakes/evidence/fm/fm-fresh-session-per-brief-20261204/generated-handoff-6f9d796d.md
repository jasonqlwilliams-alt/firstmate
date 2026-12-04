# Brief handoff: sample

Captured at 2026-12-04T20:36:55Z.

## Goal

Coordinate the synthetic archive review

## Current state

The review packet has arrived

## Evidence paths

- data/sample/report.md

## Next exact step

Read the synthetic review before steering the worker

## Fences

- Wait for approval before changing the synthetic archive

## Recorded captain decisions (UTC)

- 2026-12-04T10:20:30Z Keep the synthetic release gated

## Backlog and holds

Source: <lab-home>/data/backlog.md

- [ ] approval - Approve release (hold: Approval required) (hold-kind: captain)
  Hold owner: captain. Reason: Approval required
- [ ] vendor - External review (hold: Vendor team must confirm) (hold-kind: external)
  Hold owner: external. Reason: Vendor team must confirm
- [ ] later - Hold for scheduling (hold: Schedule a window) (hold-kind: parked)
  Hold owner: unspecified. Reason: Schedule a window

## In-flight workers and recorded panes

### sample

Source: <lab-home>/state/sample.meta
Endpoint: herdr default:w3:p1
Evidence: <lab-home>/state/sample.status
Evidence: <lab-home>/data/sample/report.md

## Open decision events

### <lab-home>/state/sample.status (wake-event history)

sample-review	needs-decision	Choose a review date

## Unacknowledged wakes

Source: <lab-home>/state/.wake-queue

1796416606	1	check	startup-network	check: startup-network: deferred startup network checks finished (done); read them with <lab-home>/bin/fm-startup-network.sh report
1796416613	71	heartbeat	-	SYNTHETIC_PENDING_HANDOFF_WAKE
