# Brief handoff: archive

Captured at 2026-12-04T21:01:58Z.

## Goal

Coordinate the synthetic archive review

## Current state

The review packet has arrived

## Evidence paths

- data/review/report.md

## Next exact step

Read the review packet before steering the worker

## Fences

- Wait for approval before changing the synthetic archive

## Recorded captain decisions (UTC)

- 2026-12-04T10:20:30Z Keep the synthetic release gated

## Backlog and holds

Source: <lab-home>/data/backlog.md

- [ ] review - Coordinate the review
- [ ] approval - Approve release (hold: Approval required) (hold-kind: captain)
  Hold owner: captain. Reason: Approval required
- [ ] vendor - Vendor review (hold: Vendor team must confirm) (hold-kind: external)
  Hold owner: external. Reason: Vendor team must confirm
- [ ] later - Schedule review (hold: Schedule a window) (hold-kind: parked)
  Hold owner: unspecified. Reason: Schedule a window

## In-flight workers and recorded panes

### review

Source: <lab-home>/state/review.meta
Endpoint: herdr default:w3:p1
Evidence: <lab-home>/state/review.status
Evidence: <lab-home>/data/review/report.md

## Open decision events

### <lab-home>/state/review.status (wake-event history)

review-due	needs-decision	Choose a review date

## Unacknowledged wakes

Source: <lab-home>/state/.wake-queue

1796418102	1	check	startup-network	check: startup-network: deferred startup network checks finished (done); read them with <lab-home>/bin/fm-startup-network.sh report
1796418116	2	check	inbox:1796418116-U0jcIs	check: captain inbox note 1796418116-U0jcIs - SYNTHETIC_ARCHIVE_INBOX
