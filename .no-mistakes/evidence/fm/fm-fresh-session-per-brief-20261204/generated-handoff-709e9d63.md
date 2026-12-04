# Brief handoff: sample

Captured at 2026-12-04T22:34:53Z.

## Goal

Coordinate delivery of sample artifact

## Current state

Worker review received

## Evidence paths

- data/sample/report.md

## Next exact step

Read the existing review before steering

## Fences

- Wait for approval before merging

## Recorded captain decisions (UTC)

- 2026-12-04T01:02:03Z Keep rollout gated

## Backlog and holds

Source: {run-worktree}/.fv/f4/p/data/backlog.md

- [ ] sample - Coordinate artifact delivery (blocked-by: approval)
- [ ] approval - Approve rollout (hold: rollout approval) (hold-kind: captain)
  Hold owner: captain. Reason: rollout approval
- [ ] vendor - Await vendor (hold: Vendor team must confirm) (hold-kind: external)
  Hold owner: external. Reason: Vendor team must confirm
- [ ] schedule - Hold for scheduling (hold: Schedule a window) (hold-kind: parked)
  Hold owner: unspecified. Reason: Schedule a window

## In-flight workers and recorded panes

### sample

Source: {run-worktree}/.fv/f4/p/state/sample.meta
Endpoint: herdr default:w2:p1
Evidence: {run-worktree}/.fv/f4/p/state/sample.status
Evidence: {run-worktree}/.fv/f4/p/data/sample/report.md

## Open decision events

### {run-worktree}/.fv/f4/p/state/sample.status (wake-event history)

sample-review	needs-decision	review the result

## Unacknowledged wakes

Source: {run-worktree}/.fv/f4/p/state/.wake-queue

1796423670	450	signal	sample	local synthetic wake requiring acknowledgement
