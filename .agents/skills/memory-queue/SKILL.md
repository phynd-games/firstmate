---
name: memory-queue
description: >-
  Agent-only procedure for work that is waiting on this workstation's memory.
  Use when `bin/fm-spawn.sh` exits 75 or prints an `FM_SPAWN_MEMORY_` line, on any `check: memory-queue ...` wake, before steering or reporting on a worker that was stopped to free memory, and when the captain asks what is waiting for memory or answers which idle workers to stop.
  Owns what firstmate does for each queue event, what the captain is told and how often, and the working-hours versus autonomous-mode boundary for stopping idle workers.
user-invocable: false
metadata:
  internal: true
---

# memory-queue

A new ship worker or scout is refused while this workstation is short on memory, and the refused request is kept in one machine-wide queue that starts it again when memory recovers.
[`docs/memory-queue.md`](../../../docs/memory-queue.md) owns the policy and its reasoning, [`bin/fm-memory-queue.sh`](../../../bin/fm-memory-queue.sh)'s header owns every command, output line, and exit code, and [`docs/configuration.md`](../../../docs/configuration.md) "Memory gate" and "Autonomous mode" own the settings.
This skill owns only what firstmate does at each event.

`bin/fm-memory-queue.sh list` is the one read for current truth: the memory level, the current mode, what is waiting in start order and why it is not starting yet, and this home's workers that were stopped to free memory.
Run it before answering any question about waiting work rather than reasoning from an earlier wake.

## When a spawn is refused or queued

`bin/fm-spawn.sh` exits `75` and prints one of these lines.

- `FM_SPAWN_MEMORY_QUEUED: ... notice=owed`: the request is recorded and this is the first one of a low-memory episode.
  Tell the captain once, in plain words, that the work is waiting for memory and will start on its own, then run `bin/fm-memory-queue.sh ack-notice`.
- `FM_SPAWN_MEMORY_QUEUED: ... notice=already-told`: the request is recorded and the captain already knows work is waiting.
  Send no new message for it.
- `FM_SPAWN_MEMORY_NOT_QUEUED:`: the queue is switched off in this home's settings, so nothing will restart the request.
  Tell the captain the work was not started and is not queued, and start it again yourself once `list` reads `level=clear`.
- `FM_SPAWN_MEMORY_QUEUE_FAILED:`: the request could not be recorded.
  Treat it as a real failure: report it to the captain with the printed reason, and keep the work item queued in the backlog.

In every case the work item is still queued in the backlog and no worker, local copy, or endpoint exists.
Do not retry the spawn by hand, do not pass `--skip-memory-check` on your own initiative, and do not mark the work in flight.
`--skip-memory-check` is the captain's override for one named piece of work.
Keep supervision running: queued work moves only from the watcher's poll loop.

A second mate never addresses the captain.
Wherever this skill says to tell the captain, a second mate instead reports the same fact up once through its own status line, then runs the same acknowledgement, and the main firstmate tells the captain when it reads that status.

## Wakes

Each wake is a durable `check: memory-queue <event>: ...` record whose text names the command to run.

| Event | What it means | What to do |
| --- | --- | --- |
| `ready` | Memory has recovered and this home's request is next. | Run `bin/fm-memory-queue.sh dispatch`, then handle the result below. |
| `notice` | Work is waiting and the captain has not been told. | Tell the captain once, then `bin/fm-memory-queue.sh ack-notice`. |
| `stuck` | Nothing has started for the stuck-alert period. | Run `list`, then tell the captain once what is waiting and why it is not starting. |
| `failed` | A queued start failed for a reason other than memory. | Diagnose from the output, then `retry <id>` once the cause is fixed, or `drop <id> --reason <why>` if the work no longer applies. Tell the captain if it needs their call. |
| `reclaim` | Autonomous mode, and idle workers could be stopped. | Run `bin/fm-memory-queue.sh reclaim --apply`, then record what it stopped. |
| `reclaim-suggest` | Working hours, and idle workers could be stopped. | Run `bin/fm-memory-queue.sh reclaim` to list them, then ask the captain which to stop. |

### After `dispatch`

`dispatch` re-runs the original start with its recorded arguments and ends with one `FM_MEMORY_QUEUE_DISPATCH:` line.

- `result=started`: a worker now exists.
  Treat it exactly like any spawn you ran yourself: confirm it took up its instructions and handle any trust prompt through `harness-adapters`.
- `result=refused`: memory tightened again at the last moment, and the request is still queued.
  Do nothing; it will be offered again.
- `result=failed`: the start failed for another reason and the request is kept as failed.
  Handle it as the `failed` event above.
- `result=none`: nothing was startable from this home right now.
  Do nothing.

Only one request starts per `dispatch`, and the queue spaces starts apart on purpose.
Never loop `dispatch` to drain the queue faster, and never start a queued request with a direct spawn; if the captain wants one piece of work started immediately, that is `--skip-memory-check` on their word.

## Stopping idle workers to free memory

`reclaim` decides which workers are safe to stop; never substitute your own judgment for its list, and never stop a worker for memory any other way.
It stops only the agent process, through the idle-only stop, and keeps the local copy, the branch, the task record, the decision record, and the endpoint.
It is never a teardown.

**Autonomous mode.**
On a `reclaim` wake run `bin/fm-memory-queue.sh reclaim --apply`.
It stops a small batch, oldest idle first, and prints one line per worker.
Mention what was stopped in your next natural update to the captain; it needs no immediate message.

**Working hours.**
On a `reclaim-suggest` wake run `bin/fm-memory-queue.sh reclaim`, which lists the `safe-to-stop` workers and why each other worker is not.
Ask the captain one question naming those workers in their own terms (the fix, the investigation, the PR), saying that stopping one keeps all of its work and that it can be resumed.
Stop only the ones the captain names, with `bin/fm-memory-queue.sh reclaim --apply --captain-approved --task <id>` for each.
`--captain-approved` records the captain's word for exactly those workers; never pass it without that answer, and never pass it to widen what the captain named.
If the captain declines or does not answer, do nothing: the queued work simply keeps waiting.

`bin/fm-autonomous-mode.sh` alone decides which mode applies, and `reclaim --apply` enforces it, so a refusal in working hours is the correct result rather than an obstacle to work around.
Autonomous mode widens nothing else: merges, findings, destructive actions, and discarding work keep their own rules.

## A worker that was stopped to free memory

`list` names this home's stopped workers, and each has a `state/<id>.memory-reclaim` marker.
Such a worker is not stuck, dead, or failed, so do not run stuck-worker recovery on it and do not tear it down for being idle.
Its endpoint is deliberately quiet.

Resume it with `bin/fm-control.sh <id> relaunch --note "<what to pick up>"` before you need it to do anything:

- before sending it an instruction, including the captain's answer to the decision it was parked on;
- when its PR gets review comments or a failing check it must address;
- when the captain asks for it.

Do not resume it merely because memory recovered; an idle worker with nothing to do should stay stopped.
A resume is a relaunch, not a fresh start, so it is not held behind the queue.
After resuming, deliver the instruction through the normal steering path and confirm take-up as usual.

## What the captain is told

Follow `communication-discipline` and speak in outcomes: "the fix for X is waiting for memory to free up and will start on its own", never queue positions, levels, thresholds, or command names.

- One message per low-memory episode that work is waiting, however many requests are queued.
- One alert per stuck episode.
- During working hours only, one question about which idle workers to stop.
- A failed queued start, when it needs the captain's call.

Do not report a request starting, the queue draining, or routine waiting; those are ordinary progress.
The episode and stuck clocks are kept by the queue, so do not track them yourself: act on the wakes, and they stay once-only.
