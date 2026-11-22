# Draft: task queues in Redis with `resque`

> **Draft.** Design notes for someone who wants the task queues in Redis, using
> Jennifer's bundled `resque` module. Nothing here is implemented. The code below
> formats, lints and type-checks against the `resque` and `redis` modules, but has
> not been run against a Redis server.

## What `resque` gives you

`resque.j` (bundled with Jennifer, `import "resque.j";`, needs the full binary) keeps
background jobs in Redis in the layout Ruby's Resque made the de-facto standard:

| | Redis | Call |
|---|---|---|
| a queue | list `resque:queue:NAME` | `enqueue(db, queue, class, args)` pushes a job |
| the queue registry | set `resque:queues` | `queues(db)`, `queueLength(db, q)`, `size(db)` |
| a job | `{"class": "...", "args": ["...", ...]}` | `reserve(db, queues)` / `reserveBlocking(db, queues, timeoutSec)` pop one, trying the queues in the order given |
| a failure | list `resque:failed` | `fail(db, job, message)` |

`args` are strings. Because the layout is Resque's, a job enqueued from Jennifer can
be taken by a Ruby or PHP Resque worker, and the other way round. The connection is
a `redis.Session` from `redis.connect(redis.Options{host, port, security, user,
password, db})`.

## Two different things "in Redis" can mean

1. **The master's records in Redis.** The scheduler stays as it is (queues in the
   master's memory, workers talking to the master); only what is saved moves from
   `state.json` to Redis. That is the store's `Redis` backend, sketched in
   [storage.md](storage.md). `resque` is not needed for it.
2. **The task queues in Redis.** The master stops handing tasks out itself: it
   enqueues them on Resque queues, workers take them from Redis, results come back
   through Redis. This is what `resque` is for, and what the rest of this page is
   about.

Choose 2 when the point is Redis as the hand-off: workers that only reach Redis,
workers written in another language, or tasks that must outlive the master being
down. Otherwise 1 keeps everything this framework does (below) and is less work.

## What changes with Resque queues

The master today decides, for every free slot, which task runs next: per job, by
priority level, aging, fewest leases and turns (see
[architecture.md](architecture.md)). A Resque queue is a plain FIFO list, and
`reserve` pops from the first non-empty queue in the order the worker gives. So:

| Today | With Resque queues |
|---|---|
| any number of priority levels, aging, fair turns between jobs | a few fixed **bands** (one queue per kind and band, e.g. `distributed-pi-high`, `-normal`, `-low`); a worker reserves high before normal before low; FIFO within a band |
| a lease per task, renewed by heartbeats; a lost worker's tasks go back at once | `reserve` **removes** the task from Redis: a worker that dies holding it loses it. The master must keep its own record of tasks taken and re-enqueue those whose result does not come within a deadline (below) |
| the master sizes tasks from measured speed | still possible: the master plans and enqueues; measurements come back with the results |
| results over the worker's connection | results pushed by workers to a Redis list the master reads |
| payload is any JSON, up to 4 MiB | payload as a JSON string in `args`; Redis allows large values, keep them small anyway |
| nothing runs what the master did not plan | anyone who can write to Redis can enqueue: protect Redis (password, network) |

Keep the master as the planner and merger: it is still the one place that runs
`begin`, `plan`, `merge` and `finish`, keeps accumulators and writes output. Only the
hand-off between "planned" and "result" moves to Redis.

## A sketch

A module beside the scheduler, `src/redisqueue.j`:

```jennifer
# pragma-jennifer-version: >=0.28.0
# pragma-jennifer-capability: net

use json;

import "resque.j";
import "redis.j";
import "transport.j";

# The Resque class every task is enqueued under; a foreign worker dispatches on it.
export def const TASK_CLASS as string init "DistributedTask";

# Where workers push results for the master to collect.
export def const RESULTS as string init "distributed:results";

export func open(host as string, port as int, password as string) {
    return redis.connect(redis.Options{
        host: $host,
        port: $port,
        security: transport.Security.None,
        user: "",
        password: $password,
        db: 0
    });
}

# The Resque queue of a kind at a priority band.
export func queueName(kindName as string, band as string) {
    return "distributed-" + $kindName + "-" + $band;
}

# Master: put one planned task on its kind's queue. args: task id, job id, index,
# payload (as JSON text: Resque arguments are strings).
export func push(
    db as redis.Session,
    kindName as string,
    band as string,
    taskId as string,
    jobId as string,
    index as int,
    payload as json.Value) {
    resque.enqueue(
        $db,
        queueName($kindName, $band),
        TASK_CLASS,
        [$taskId, $jobId, "{$index}", json.encode($payload)]);
}

# Worker: the next task from the given queues (in priority order), waiting up to
# timeoutSec; an empty Job (class "") when none came.
export func take(db as redis.Session, queues as list of string, timeoutSec as int) {
    return resque.reserveBlocking($db, $queues, $timeoutSec);
}

# Worker: hand a result back.
export func report(
    db as redis.Session,
    taskId as string,
    result as json.Value,
    units as int,
    computeMs as int) {
    def doc as json.Value init json.map({"units": $units, "computeMs": $computeMs});
    $doc = json.set($doc, "/taskId", $taskId);
    $doc = json.set($doc, "/result", $result);
    redis.rpush($db, RESULTS, json.encode($doc));
}

# Master: the next result, or "" when there is none.
export func collect(db as redis.Session) {
    return redis.lpop($db, RESULTS);
}
```

A Redis session is a connection: give each task (the master's actor, each worker
slot) its own, as the TCP connections are today.

## Where it plugs in

**Master** (`src/master.j`, `src/state.j`):

1. Planning stays: `state.refill` still plans each job's share of the window. Where a
   planned task is put on the job's in-memory queue (`addTask`), push it with
   `redisqueue.push` instead; map the job's priority level to a band (for example
   `>= 1` high, `0` normal, `< 0` low). Keep the task in the state's task map, marked
   *enqueued* with the time.
2. The actor's tick calls `redisqueue.collect` until it returns "", and feeds each
   result to `state.complete` exactly as a `Result` message is fed today (first
   result wins, late copies are ignored: that logic stays and is now essential).
3. Leases become **deadlines**: a task enqueued or taken longer ago than a limit
   (say four times the target task time, at least a minute) without a result is
   pushed again, counting an attempt; after three, the job fails, as today. Workers
   can no longer be told apart per task, so pause and drain work by workers simply
   not reserving (a worker-side flag), not by the master.
4. Cancelling a job cannot pull its tasks out of a Resque list cheaply: leave them,
   and let workers or the master drop results of closed jobs (already the case).

**Worker** (`src/worker.j`): a slot loop becomes

```
loop:
    job = redisqueue.take(db, queues for my kinds, high to low band, 5)
    if job.class == "": continue                      # nothing within 5 s
    out = execute(kinds, job.args[0], kind of the queue, json.decode(job.args[3]))
    Result -> redisqueue.report(...);  Failed -> resque.fail(db, job, message)
```

Registration and heartbeats can stay on the master's TCP port (for the screen and
for commands), or be dropped for a worker that only knows Redis.

**Failures**: `resque.fail` puts the job on `resque:failed` (visible to any Resque
tooling); the master should also learn of it, e.g. by a second result list for
failures, so it can retry the task and count the attempt.

## Testing it

- The pure parts (band mapping, deadline re-enqueueing) as `state` tests, like the
  existing lease tests.
- `redisqueue` against a real Redis (a container on a random port) in a test that is
  skipped when none is available.
- The smoke run with the master and workers on Redis: the same results as the
  local runs, a worker killed mid-task (now caught by the deadline, not the
  connection), and a master restart (tasks stay in Redis).
