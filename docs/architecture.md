# Architecture

## Roles

| | Runs | Holds |
|---|---|---|
| **master** (`src/master.j`) | the scheduler, discovery, the screen | all state: jobs, tasks, nodes, measurements |
| **worker** (`src/worker.j`) | tasks, one per slot | nothing that survives it |
| **client** (`src/client.j`) | `submit`, `submit --wait` | nothing |

Words used throughout:

- A **kind** is the code of one type of computation (`src/kinds/`), and a queue.
- A **job** is one request to run a kind with some options (a *spec*).
- A **task** is one piece of a job, run by one worker slot.
- A **node** is a registered worker; a **slot** is one of its tasks-at-a-time.
- A **lease** is a task handed to a slot, until its result comes back. A slot holds
  at most one lease, so a node never holds more tasks than it has slots.

```
job:   Queued -> Running -> Finished | Failed | Cancelled
task:  Queued -> Leased -> done
                 Leased -> Queued again (lease lost), until 3 leases: the job fails
node:  Active <-> Paused;  Active | Paused -> Draining -> Gone;  any -> Gone
```

## How a job runs

1. A client sends `Submit` with the kind, priority, options and any files. The
   master stores the files in the job's input directory, calls the kind's `begin`,
   and plans a first few tasks with `plan`.
2. Each worker slot asks for work (`Lease`). The master picks a task (below), marks
   it leased to that slot, and sends it. Workers *pull*: the master never sends work
   unasked, and never connects to a worker.
3. The slot runs the kind's `work` on the task's payload and sends the result back.
4. The master folds the result into the job with the kind's `merge` (results arrive
   in any order), writes any output text the merge produced, and plans more tasks
   as the queue drains.
5. When the kind's planning is done and every task's result is in, `finish` makes the
   job's result.

The kind functions are the whole of what a kind provides; see
[writing-a-kind.md](writing-a-kind.md).

## Who gets the next task

Each open job keeps a few tasks ready (its share of its kind's window, below). When
a slot asks, the master looks at the open jobs of the kinds that node serves and
takes:

1. the highest **priority level**: the job's priority (-100..100, `submit -P`) plus
   one level per ten minutes it has waited since a task of it was last leased, or
   since submission before that (aging, so low priorities are never starved for
   ever; the master's `--aging` sets the step, 0 turns it off, and the screen shows
   an aged job's level as `0+1`). Being served resets the wait, so a job served all
   along keeps its priority's level;
2. within a level, the job with the **fewest tasks out** on leases;
3. then the job **served longest ago**;
4. then the older job.

So jobs of equal priority share the slots, taking turns: a long or endless job never
holds up a short one submitted after it. Within a job, tasks run in planning order.
A paused or draining node gets nothing.

Priority decides who gets the **next free slot**; a task already running is never
interrupted. A high-priority job submitted while every slot is busy starts as soon as
a slot finishes its task, which with the default task size is about two seconds,
but with a kind of fixed-length tasks (`sleep -o seconds=60`) can be that long.

## Planning and task size

Planning is lazy. Each kind has a **window** of queued tasks: twice the active
slots serving it, at least 2. The window is shared by the kind's open jobs (at least
2 tasks each), and the master asks a job's `plan` for more as its tasks are leased.
So memory follows the work in flight, not the size of the jobs, and an endless job
is just a job whose planning never ends.

Tasks are **sized by measurement**. Each kind's `work` reports how many *units* a
task was (lines, digits, milliseconds: the kind decides). The master keeps a moving
average of units per compute millisecond per kind and asks `plan` for tasks of
about `--task-ms` (2 s): long enough that the fixed cost of a task (network, JSON,
bookkeeping) is small beside it, short enough that work is spread and a lost task
costs little. Two safeguards:

- before any measurement the kind uses its own default size;
- the budget grows at most four times the largest task measured so far, so a wrong
  estimate cannot jump to a huge task in one step.

A kind's units must track its cost. `pi` shows why: a digit far out costs much more
than one near the start, so `pi` counts series terms, not digits.

The screen shows, per kind, units per worker-second, mean compute and overhead per
task, and **overhead %**: the time from lease to result beyond the worker's compute
time, as a share of the whole. `pi` runs at well under 1 %.

## Leases and failures

| What happens | What the master does |
|---|---|
| a task's work throws | the worker reports `Failed`; the task is queued again |
| a result's units or compute time out of range (below) | refused; counts as a failure of the task |
| a slot asks for a task while it holds one | refused (`Problem`) |
| a slot attaches again | the task it held returns to the queue |
| a slot's connection closes | that slot's lease returns to the queue at once |
| a worker's control connection closes | the node is gone; all its leases return |
| a worker goes silent (no heartbeat for 10 s) | the same |
| a task has been leased 3 times without a result | its job fails, naming the task and the last error |
| a result arrives late (its lease was lost, the task requeued) | used, if the task is still open: the first result wins |
| a second result for the same task | ignored |
| a kind's `plan`, `merge` or `finish` throws | that job fails; the master and other jobs carry on |

Heartbeats (every 2 s) keep a node's leases alive, so a long task on a live worker
keeps its lease; a heartbeat answered with a command renews them too. Silence counts
only while the master reads its events: time it spent busy (a long plan, merge or
save) moves every node's last heartbeat and every lease's deadline forward by as
much, so heartbeats queued meanwhile are not counted as missed.

## Limits

| Limit | Value | Past it |
|---|---|---|
| open jobs | 1000 | `Submit` refused, error kind `"limit"` |
| ended jobs kept in memory | 1000 | the oldest forgotten once its output and result are written; its files stay |
| gone nodes kept in memory | 100 | the oldest forgotten |
| node name | 1..255 characters | `Hello` refused |
| units in one result | 0..10^12 | result refused |
| compute time in one result | 0..30 days, and at most the lease's age plus 1 s | result refused |

A forgotten job is unknown to `Query` and is not in the snapshot. Measurement
totals stop at 10^18 instead of overflowing, and task budgets at 10^12 units.

## Persistence

The master's memory is the truth; the store (`src/store.j`) is its record. When
something changed it saves a snapshot of the whole state, at most every
`--persist-ms` (500 ms), and on shutdown; after a restart it continues from the last
snapshot: leased tasks go back to the queues, workers register again, jobs go on.
The snapshot holds the jobs and nodes in memory (see Limits).
Output a job produced after the last snapshot is cut back, and the tasks that
produced it run again, so output is never duplicated. Details in
[storage.md](storage.md).

## Concurrency inside the master

`spawn` copies its scope, so tasks in Jennifer share no memory. The master is built
around one owner of the state:

```
accept task --spawns--> one task per connection --Event{..., reply}--> actor (run)
discovery task (UDP), on its own                                       |  owns the state
                                                                        |  ticks every 100 ms:
keys (screen) ---- as events to its own inbox ------------------------->|  leases, refill, save
```

A connection task reads a request from its socket, sends the actor an `Event`
carrying a reply channel, and writes the answer back. A reply channel has room for
its one answer, so the actor never waits on a connection, however slow the peer; a
write the peer does not take within 30 s ends that connection. Commands for a worker (pause,
drain, leave) are answered on its next heartbeat. The terminal screen runs inside
the actor's loop, so the state is never copied to another task; the terminal is
restored however the loop ends, an error included.

The scheduler itself (`src/state.j`) is pure: no I/O and no clock, every function
takes `now`. It is tested on its own, without sockets.

## Inside a worker

One control connection (registration, heartbeats, commands) and one connection per
slot, each driven by its own task, so every loop is a plain sequential program. A
worker that loses its master finds it again and registers anew; one that is refused
(wrong token, none of its kinds wanted) stops with status 1.

## Sources

| File | What |
|---|---|
| `src/cli.j`, `src/config.j` | the command line and each role's configuration |
| `src/kind.j`, `src/kinds.j`, `src/kinds/` | the kind interface, the registry, the kinds |
| `src/state.j`, `src/queue.j` | the scheduler: jobs, tasks, nodes, queues (pure) |
| `src/master.j`, `src/tui.j` | the master's actor and connections; its screen |
| `src/worker.j`, `src/client.j` | the worker; submitting and following jobs |
| `src/proto.j`, `src/wire.j`, `src/beacon.j`, `src/field.j` | messages, framing, discovery, checked JSON reads |
| `src/store.j` | persistence |
