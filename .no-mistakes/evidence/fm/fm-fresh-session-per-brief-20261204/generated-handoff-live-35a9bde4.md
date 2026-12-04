# Brief handoff: sample

Captured at 2026-12-04T23:31:54Z.

## Goal

Coordinate local delivery for sample

## Current state

Synthetic review received for sample

## Evidence paths

- data/sample/report.md

## Next exact step

Read the review, then steer the synthetic worker

## Fences

- Wait for approval before merging

## Recorded captain decisions (UTC)

- 2026-12-04T01:02:03Z Keep the rollout gated

## Backlog and holds

Source: {run-worktree}/.v/p/data/backlog.md

- [ ] sample - Coordinate delivery (blocked-by: approval)
- [ ] approval - Approve rollout (hold: rollout approval) (hold-kind: captain)
  Hold owner: captain. Reason: rollout approval
- [ ] vendor - Await vendor (hold: Vendor team must confirm) (hold-kind: external)
  Hold owner: external. Reason: Vendor team must confirm
- [ ] schedule - Find a window (hold: Schedule a window) (hold-kind: parked)
  Hold owner: unspecified. Reason: Schedule a window

## In-flight workers and recorded panes

### sample

Source: {run-worktree}/.v/p/state/sample.meta
Endpoint: herdr default:w2:p1
Evidence: {run-worktree}/.v/p/state/sample.status
Evidence: {run-worktree}/.v/p/data/sample/report.md

## Open decision events

### {run-worktree}/.v/p/state/sample.status (wake-event history)

sample-review	needs-decision	review the result

## Unacknowledged wakes

Source: {run-worktree}/.v/p/state/.wake-queue

1796427100	1	check	startup-network	check: startup-network: deferred startup network checks finished (done); read them with {run-worktree}/.v/p/bin/fm-startup-network.sh report
1796427106	2	check	inbox:1796427106-NeGTxX	check: captain inbox note 1796427106-NeGTxX - Synthetic inbox note retained across the brief
