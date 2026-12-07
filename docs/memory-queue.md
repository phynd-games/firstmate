# Low-memory policy and the waiting-on-memory queue

How firstmate keeps work moving, and never loses a request, when this workstation is short on memory.

This document owns the policy and the reasoning behind it.
[`bin/fm-memory-queue.sh`](../bin/fm-memory-queue.sh)'s header owns the queue mechanics, [`bin/fm-memory-gate.sh`](../bin/fm-memory-gate.sh)'s header owns the readings, [`bin/fm-autonomous-mode.sh`](../bin/fm-autonomous-mode.sh)'s header owns the mode, and [configuration.md](configuration.md) "Memory gate" and "Autonomous mode" own every setting and its default.
The agent-side procedure for each event is the internal [`memory-queue` skill](../.agents/skills/memory-queue/SKILL.md).

## The policy in brief

1. A new worker is refused while this Mac is short on memory, exactly as before.
2. A refused request is no longer dropped: it is recorded in one durable queue shared by every firstmate home on the machine.
3. The captain is told once, in plain words, that work is waiting for memory and will start on its own.
4. When memory has recovered and stayed recovered, waiting requests start one at a time, most important first and oldest first.
5. While work is waiting, firstmate may free memory by stopping idle workers whose work is safely kept.
   During working hours it only suggests which ones and asks the captain; in autonomous mode it stops them itself.
6. If nothing has started for an hour, the captain is alerted once.

Nothing in this policy interrupts a worker that may be busy, removes a worker's local copy, or touches the captain's own applications.

## What "short on memory" means

The check reads two kernel values and nothing else: macOS memory pressure and swap used.
Either one refuses a new worker: pressure at `warn` or `critical`, or swap used above the swap limit.
The swap limit scales with the workstation, as a percentage of physical RAM with a floor, so one default suits a 16 GB laptop and a 128 GB desktop alike.
A second, lower figure, the resume threshold, decides when waiting work may start again.

That gives three levels, reported by `bin/fm-memory-gate.sh --status`:

| Level | Meaning | New request | Waiting requests |
| --- | --- | --- | --- |
| `clear` | Swap at or below the resume threshold and pressure normal | Starts, unless others are already waiting | May start after the settling period |
| `tight` | Swap between the resume threshold and the limit | Starts, unless others are already waiting | Keep waiting |
| `refuse` | Swap above the limit, or pressure `warn` or `critical` | Refused and queued | Keep waiting |

On this 48 GB workstation the defaults work out to a limit of 19.2 GB of swap and a resume threshold of 16.3 GB.

## No request is lost

A refused request is written to the queue before the refusal returns, with the exact arguments of the start that was refused.
The record is written whole or not at all, and it lives under the user's state directory rather than a temporary directory, so it survives a firstmate restart, a crash in the middle of a start, and a reboot.
A request leaves the queue in only two ways: its worker now exists in its home, or someone removes it on purpose with a recorded reason.
A queued start that fails for a reason other than memory stays in the queue, marked failed, until it is retried or removed.

The work item itself is untouched by a refusal: it stays queued in the backlog, and no local copy, branch, or endpoint is created until the start actually happens.

The queue is the delivery guarantee, and it is deliberately not perfect at the edges.
If the queue directory cannot be written, the refusal says so in a separate line instead of claiming the request was queued, and the work item is still queued in the backlog.
With `queue=off` the refusal says the request was not queued.

## One queue for the whole machine

Memory is a property of the machine, not of one firstmate home, so the main home and every second mate home share one queue.
Three rules keep them from colliding:

- Every change to the queue happens under one machine-wide lock.
- A request belongs to the home that queued it, and only that home starts it, because only that home holds its instructions and its backlog record.
- Only one request starts at a time across the whole machine.

Order is by priority, then by arrival, across all homes.
A home whose request is not next simply waits; it is never told to start out of turn.
Two escape valves stop one absent home from blocking the rest: a home that has not checked in for five minutes is not waited on, and a request whose home was offered its turn and did not take it for ten minutes stops holding up the others.
A new request that would pass the memory check while others are still waiting joins the queue behind them instead of jumping it.

The primary home's memory settings and working-hours window are inherited by its second mate homes, so one set of thresholds and one clock decide for the whole machine.

## When waiting work starts

Starting the moment a reading dips below the limit would start a worker, push memory back over the limit, and refuse the next one: a start-and-refuse loop.
Three settings prevent that:

- **The resume threshold** sits below the limit, so recovery has to be real before anything starts.
- **The settling period** requires the level to stay `clear` for a while before the first start.
- **The spacing period** separates consecutive starts, so one worker's memory cost is visible in the readings before the next is added.

The queue itself is checked from the watcher's ordinary poll loop, not from a new background process.
When a request is ready, the watcher wakes firstmate with a durable record, and firstmate starts the request with one command that re-runs the original start with its recorded arguments.
Firstmate, not the watcher, performs the start because a start is followed by work only an agent can do: confirming the worker took up its instructions and handling any trust prompt.
The wake record is durable, so a firstmate that restarts between the wake and the start is told again.
Because queued work only moves while the watcher runs, waiting requests count as work that needs supervision, and the turn-end checks say so if supervision has stopped.

## Freeing memory by stopping idle workers

Waiting for memory to recover on its own can take a long time when the memory is held by finished workers that are simply sitting idle.
Stopping such a worker's agent process returns its memory while keeping everything it produced.

### Which workers are safe to stop

A worker is safe to stop only when every one of these holds:

- It is a ship or scout worker of this home, never a second mate.
- Its agent is running and provably idle.
  A worker that reads busy, or whose activity cannot be read, is left alone.
- It is finished, or it is parked on a decision that has a durable keyed record and no validation run in flight.
- Nothing would be lost: no uncommitted change in its local copy, a finished ship worker's commits pushed (or kept locally for work that never leaves the machine), and a finished scout's report written.
- Its instructions still exist, so it can be brought back.

"Stopping" means exiting the agent process and nothing more.
The local copy, the branch, the task record, the decision record, and the endpoint all stay, and the stopped worker resumes through the ordinary relaunch path with a note saying what to pick up.
This is never a teardown, and it never discards unlanded work.

The idle check is made by the same command that performs the stop, at the moment of the stop, so a worker that starts working between the listing and the stop is left alone.

### Who decides: autonomous mode

Whether firstmate acts or asks depends on whether the captain is expected to be at the keyboard.
That question has one owner, [`bin/fm-autonomous-mode.sh`](../bin/fm-autonomous-mode.sh), a general helper any future behavior can ask; this policy is its first consumer.

- **Working hours** (by default 08:30 to 17:00 Pacific, Monday to Friday): firstmate lists the workers that are safe to stop and asks the captain, once per low-memory episode.
  It stops only the ones the captain names.
- **Autonomous mode** (every other time, including weekends): firstmate stops safe idle workers itself, oldest idle first, a small batch at a time, and reports what it stopped at the next natural update.

Autonomous mode changes who decides, never what is safe: the eligibility rules above are identical in both modes.
It also grants nothing else; merges, findings, and destructive actions keep their own authority rules.

## What the captain hears

- **Once per low-memory episode**: that work is waiting for memory and will start on its own.
  An episode runs from the first request queued until no request is waiting or starting, across all homes, so ten refused starts produce one message.
  A request held as failed does not keep an episode open.
- **Once per stuck episode**: that nothing has started for an hour (configurable).
  The clock restarts whenever a request starts, so a queue that is draining slowly is not reported as stuck.
- **During working hours only**: one question naming the idle workers that could be stopped.
- **When a queued start fails for another reason**: the failure, because that request will not start until it is retried or removed.

Both once-only messages are claimed machine-wide, by the main home when it is running, so a second mate home does not repeat them.

## Escape hatches

Everything that existed before this policy still works:

- `--skip-memory-check` starts one worker regardless of the readings and of the queue.
- `enabled=off` switches the check off; nothing is refused or held.
- `queue=off` keeps the refusal but records nothing, the pre-queue behavior.
- `reclaim=off` keeps the queue but never suggests or performs a stop.
- A reading that cannot be taken, a non-macOS host, or a queue that cannot be read never blocks a start.
- Relaunches, second mate starts, and scout promotions are never checked or queued.

## Why these choices

**Why scale the limit to RAM.**
A fixed swap figure is wrong for most machines: generous on a small laptop and needlessly tight on a large desktop.
A percentage of physical RAM with a floor adapts without configuration, and an explicit figure in the local settings always wins for a captain who knows their machine.

**Why a queue outside any one home.**
A per-home queue could not order work across homes or stop two homes from starting workers into the same recovering memory at once.

**Why the home that queued a request starts it.**
Only that home has the instructions, the backlog record, and the supervision that the new worker needs.
A central dispatcher starting work in other homes would bypass each home's own start checks.

**Why weekends count as autonomous.**
The captain's decision defines autonomous mode as outside standard working hours, and a Saturday morning is outside them.
`working-days` in the local settings changes this.

**Why stopping is limited to provably idle, provably preserved workers.**
A wrong stop costs real work, while a missed stop only costs waiting time, so every uncertain case resolves to leaving the worker alone.

## Verification

- `tests/fm-memory-queue.test.sh` - durability across restart and a killed start, concurrent homes, ordering, the settling and spacing rules, the once-only messages, the stuck alert, and every reason a worker is not stopped.
- `tests/fm-spawn-memory-gate.test.sh` - the readings and limits, and a refused start being queued and replayed through the real start command.
- `tests/fm-control-if-idle.test.sh` - the idle-only stop against the real control path, and a stopped worker resuming.
- `tests/fm-autonomous-mode.test.sh` - the working-hours window, its boundaries, daylight-saving changes, and the local settings.
