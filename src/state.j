# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
# Every mutation here is a builder taking the state and returning it, threaded by
# the one caller that owns the state (`$s = state.grant($s, ...);` inside a
# function, which updates in place); lint's accumulator check does not apply.
# lint-disable-file: L205

/**
 * The master's state and every way it changes: jobs, tasks, nodes, queues and the
 * measurements that size tasks. Pure: no I/O, no clock; every function that
 * depends on time takes `now` in milliseconds.
 *
 * **Queries and mutations are separate.** A query reads (`pick`, `accepts`,
 * `nextJobId`, `counts`, ...); a mutation returns the updated state and nothing
 * else (`$s = state.grant($s, ...)`). To learn what a mutation will do, ask the
 * matching query first: `pick` before `grant`, `accepts` before `complete`,
 * `nextJobId` before `submit`.
 *
 * **Lifecycles.**
 *
 *     job:   Queued -> Running -> Finished | Failed | Cancelled
 *     task:  Queued -> Leased -> (done: removed)
 *                      Leased -> Queued again on expiry, failure or a lost node,
 *                                until `maxAttempts` leases; then the job fails
 *     node:  Active <-> Paused;  Active | Paused -> Draining -> Gone;  any -> Gone
 *
 * **Tasks leave when done.** A finished task's result is merged into its job's
 * accumulator and the task is dropped, so memory follows the work in flight, not
 * the work done; each job keeps its counters.
 *
 * **Leases.** One lease per slot: a node holds at most one task per slot, so never
 * more than its slot count. A lease lasts `leaseMs` and every heartbeat of its node
 * renews it, so a long task on a live node keeps its lease. A lease ends without a
 * result when its node goes silent (`expire`), leaves, reports the task failed, or
 * loses the slot's connection (`slotLost`). Time the master spent busy does not
 * count as a node's silence (`excuse`).
 *
 * **First result wins.** A result is used if its task is still open (queued or
 * leased, to anyone) and its job is still open; any later copy is ignored. Work
 * that arrives after a lease expired is therefore not wasted. A result's units and
 * compute time are range-checked first (`resultError`).
 *
 * **Lazy planning.** Each kind has a window of queued tasks: twice the active slots
 * that serve it, at least `minWindow`, shared by its open jobs, so every open job
 * has a few tasks ready; `refill` plans more as tasks are leased.
 *
 * **Who goes next** (`pick`): the job with the highest priority level (priority,
 * plus one level per `agingMs` waited since the job was last served, or since
 * submission); among jobs of one level, the one with the fewest tasks out on leases,
 * then the one served longest ago, so they take turns; then the older. An endless
 * job never starves another of its level. Task size comes from measurement: the
 * master keeps a moving average of units per compute millisecond per kind and asks
 * for tasks of about `taskMs`.
 *
 * **Bounds.** At most `maxOpenJobs` open jobs (`submit` throws `"limit"` past it);
 * `forget` keeps the newest `keepEndedJobs` ended jobs and `keepGoneNodes` gone
 * nodes in memory.
 *
 * **Cost.** Every mutation is written as `$s = f($s, ...); return $s;`, never
 * `return f($s, ...)`, and no other argument of such a call reads `$s` (compute it
 * into a local first): either would copy the whole state.
 *
 * Errors: `"state"` for an unknown id, a transition that is not allowed or a value
 * out of range; `"limit"` for a submit past `maxOpenJobs`. A kind
 * that throws while planning, merging or finishing fails its job instead of the
 * master; `"cancelled"` is passed on.
 * @module state
 * @author mplx <mplx@jennifer-lang.dev>
 * @license LGPL-3.0-only
 */

use json;
use maps;
use math;
use convert;

import "./kind.j" as kind;
import "./queue.j" as queue;
import "./field.j" as field;

/**
 * The lowest job priority.
 */
export def const MIN_PRIORITY as int init -100;

/**
 * The highest job priority.
 */
export def const MAX_PRIORITY as int init 100;

/**
 * The longest node name, in characters.
 */
export def const MAX_NODE_NAME as int init 255;

/**
 * The most units one task's result may report.
 */
export def const MAX_UNITS as int init 1_000_000_000_000;

/**
 * The most compute milliseconds one task's result may report (30 days).
 */
export def const MAX_COMPUTE_MS as int init 2_592_000_000;

/**
 * How far a leaseholder's reported compute time may exceed the lease's age (clocks
 * of two machines), in milliseconds.
 */
export def const CLOCK_SLACK_MS as int init 1000;

/**
 * The cap on the running totals in `KindStats`; a sum stops there.
 */
export def const STAT_CAP as int init 1_000_000_000_000_000_000;

/**
 * Where a job is in its life.
 */
export def enum JobStatus {
    Queued,
    Running,
    Finished,
    Failed,
    Cancelled
};

/**
 * Where a task is: waiting in its queue, leased to a worker's slot, or closed (done,
 * or dropped with its job). A closed task stays in the map only until the next
 * compaction (see `State.closedTasks`); it is never open again.
 */
export def enum TaskStatus {
    Queued,
    Leased,
    Closed
};

/**
 * Where a node is: serving, paused (keeps its leases, gets no new ones), draining
 * (finishes its leases, then leaves), or gone.
 */
export def enum NodeStatus {
    Active,
    Paused,
    Draining,
    Gone
};

/**
 * The scheduler's tunables. Start from `defaults()`.
 * @field heartbeatMs {int} how often workers send a heartbeat
 * @field leaseMs {int} a lease's lifetime; renewed by each heartbeat
 * @field nodeTimeoutMs {int} silence after which a node is gone
 * @field maxAttempts {int} leases a task may have before its job fails
 * @field agingMs {int} milliseconds of waiting per priority level gained; 0 is no aging
 * @field minWindow {int} the fewest queued tasks an open job keeps
 * @field windowPerSlot {int} queued tasks per active slot serving the kind
 * @field taskMs {int} target compute milliseconds per task
 * @field idleRetryMs {int} how long a slot with nothing to do waits before asking again
 * @field maxOpenJobs {int} the most jobs open at once; a submit past it throws "limit"
 * @field keepEndedJobs {int} ended jobs `forget` keeps in memory, the newest
 * @field keepGoneNodes {int} gone nodes `forget` keeps in memory, the newest
 */
export def struct Limits {
    heartbeatMs as int,
    leaseMs as int,
    nodeTimeoutMs as int,
    maxAttempts as int,
    agingMs as int,
    minWindow as int,
    windowPerSlot as int,
    taskMs as int,
    idleRetryMs as int,
    maxOpenJobs as int,
    keepEndedJobs as int,
    keepGoneNodes as int
};

/**
 * A job.
 * @field id {string} "j" and its sequence number
 * @field seq {int} submission order, from 1
 * @field kind {string} the kind's name
 * @field priority {int} higher first
 * @field spec {json.Value} the input
 * @field status {JobStatus} where it is
 * @field cursor {json.Value} the kind's planning cursor
 * @field planDone {bool} true once the kind planned its last task
 * @field planned {int} tasks planned so far
 * @field queued {int} tasks waiting in the queue
 * @field leased {int} tasks out on leases
 * @field done {int} tasks merged
 * @field acc {json.Value} the kind's accumulator
 * @field outbox {string} output text not yet written to the job's output file
 * @field outputBytes {int} bytes of output already written to the job's output file
 * @field result {json.Value} the final result, once finished
 * @field error {string} why it failed, "" otherwise
 * @field submittedMs {int} when it was submitted
 * @field startedMs {int} when its first task was leased, 0 before
 * @field lastLeasedMs {int} when a task of it was last leased, 0 before
 * @field finishedMs {int} when it ended, 0 before
 */
export def struct Job {
    id as string,
    seq as int,
    kind as string,
    priority as int,
    spec as json.Value,
    status as JobStatus,
    cursor as json.Value,
    planDone as bool,
    planned as int,
    queued as int,
    leased as int,
    done as int,
    acc as json.Value,
    outbox as string,
    outputBytes as int,
    result as json.Value,
    error as string,
    submittedMs as int,
    startedMs as int,
    lastLeasedMs as int,
    finishedMs as int
};

/**
 * An open task.
 * @field id {string} job id, ".", planning index
 * @field jobId {string} its job
 * @field index {int} its planning index within the job
 * @field payload {json.Value} what the worker gets
 * @field status {TaskStatus} queued or leased
 * @field attempts {int} leases granted so far
 * @field nodeId {string} the leaseholder, "" while queued
 * @field slot {int} the leaseholder's slot
 * @field leasedMs {int} when the current lease began
 * @field deadlineMs {int} when the current lease runs out
 * @field enqueuedMs {int} when it was first queued
 */
export def struct Task {
    id as string,
    jobId as string,
    index as int,
    payload as json.Value,
    status as TaskStatus,
    attempts as int,
    nodeId as string,
    slot as int,
    leasedMs as int,
    deadlineMs as int,
    enqueuedMs as int
};

/**
 * A worker node.
 * @field id {string} "n" and its registration number
 * @field name {string} the name it gave
 * @field queues {list of string} the kinds it serves (the ones whose versions match)
 * @field slots {int} tasks it runs at once
 * @field status {NodeStatus} where it is
 * @field joinedMs {int} when it registered
 * @field lastSeenMs {int} its last sign of life
 * @field leased {int} tasks it holds now
 * @field done {int} results it delivered that were used
 * @field failed {int} tasks it reported failed
 */
export def struct Node {
    id as string,
    name as string,
    queues as list of string,
    slots as int,
    status as NodeStatus,
    joinedMs as int,
    lastSeenMs as int,
    leased as int,
    done as int,
    failed as int
};

/**
 * Measurements for one kind.
 * @field tasks {int} results used
 * @field units {int} units of work in them
 * @field computeMs {int} worker milliseconds spent on them
 * @field overheadMs {int} lease-to-result milliseconds beyond compute (results from
 *     the leaseholder only)
 * @field unitsPerMs {float} moving average of units per compute millisecond
 * @field largest {int} the most units one task had, so far
 */
export def struct KindStats {
    tasks as int,
    units as int,
    computeMs as int,
    overheadMs as int,
    unitsPerMs as float,
    largest as int
};

/**
 * How much bigger than the largest task measured so far the next tasks may be.
 */
export def const GROWTH as int init 4;

/**
 * Totals for display.
 */
export def struct Counts {
    jobsQueued as int,
    jobsRunning as int,
    jobsFinished as int,
    jobsFailed as int,
    jobsCancelled as int,
    tasksQueued as int,
    tasksLeased as int,
    tasksDone as int,
    retries as int,
    nodesActive as int,
    nodesPaused as int,
    nodesDraining as int,
    nodesGone as int,
    slotsActive as int
};

/**
 * The whole state. Build with `create`.
 * @field limits {Limits} the tunables
 * @field kinds {map of string to kind.Kind} the kinds this master runs
 * @field nextJob {int} the last job sequence number used
 * @field nextNode {int} the last node number used
 * @field jobs {map of string to Job} every job, by id
 * @field jobOrder {list of string} job ids in submission order
 * @field tasks {map of string to Task} the open tasks by id, and closed ones not yet
 *     compacted away (removing one at a time would rebuild the map each time)
 * @field queues {map of string to queue.Queue} one queue per open job, its queued
 *     tasks in planning order
 * @field nodes {map of string to Node} every node, by id
 * @field nodeOrder {list of string} node ids in registration order
 * @field stats {map of string to KindStats} measurements per kind
 * @field retries {int} tasks put back in a queue after a lease ended without a result
 * @field closedTasks {int} closed tasks still in `tasks`; past half of it, they are
 *     removed in one pass
 * @field order {map of string to list of string} each kind's open jobs by priority,
 *     then submission, kept as jobs come and go; the order planning walks
 * @field slotLeases {map of string to string} the task each slot holds, by
 *     "node:slot"; "" for a free slot
 */
export def struct State {
    limits as Limits,
    kinds as map of string to kind.Kind,
    nextJob as int,
    nextNode as int,
    jobs as map of string to Job,
    jobOrder as list of string,
    tasks as map of string to Task,
    queues as map of string to queue.Queue,
    nodes as map of string to Node,
    nodeOrder as list of string,
    stats as map of string to KindStats,
    retries as int,
    closedTasks as int,
    order as map of string to list of string,
    slotLeases as map of string to string
};

# --- construction ---------------------------------------------------------------

/**
 * The default tunables.
 * @return {Limits} heartbeat 2 s, lease 10 s, node timeout 10 s, 3 attempts, one
 *     priority level per ten minutes of waiting, window 2 per slot (at least 2), 2 s
 *     tasks, 1000 open jobs, 1000 ended jobs and 100 gone nodes kept
 */
export func defaults() as Limits {
    return Limits{
        heartbeatMs: 2000,
        leaseMs: 10000,
        nodeTimeoutMs: 10000,
        maxAttempts: 3,
        agingMs: 600000,
        minWindow: 2,
        windowPerSlot: 2,
        taskMs: 2000,
        idleRetryMs: 500,
        maxOpenJobs: 1000,
        keepEndedJobs: 1000,
        keepGoneNodes: 100
    };
}

/**
 * An empty state for these kinds.
 * @param limits {Limits} the tunables
 * @param kinds {map of string to kind.Kind} the kinds, as `kind.registry` builds them
 * @return {State} the state
 * @throws {Error} kind "state" for a limit out of range
 */
export func create(limits as Limits, kinds as map of string to kind.Kind) as State {
    if ($limits.heartbeatMs < 1 or $limits.leaseMs <= $limits.heartbeatMs or
        $limits.nodeTimeoutMs <= $limits.heartbeatMs or $limits.maxAttempts < 1 or
        $limits.agingMs < 0 or $limits.minWindow < 1 or $limits.windowPerSlot < 1 or
        $limits.taskMs < 1 or $limits.idleRetryMs < 1 or $limits.maxOpenJobs < 1 or
        $limits.keepEndedJobs < 0 or $limits.keepGoneNodes < 0) {
        fail("limits out of range: leases and node timeouts must outlast a heartbeat, " +
            "the kept counts be 0 or more, the rest be positive");
    }
    def s as State init State{
        limits: $limits,
        kinds: $kinds,
        nextJob: 0,
        nextNode: 0,
        jobs: {},
        jobOrder: [],
        tasks: {},
        queues: {},
        nodes: {},
        nodeOrder: [],
        stats: {},
        retries: 0,
        closedTasks: 0,
        order: {},
        slotLeases: {}
    };
    for (def name in $kinds) {
        $s.order[$name] = [];
        $s.stats[$name] = KindStats{
            tasks: 0,
            units: 0,
            computeMs: 0,
            overheadMs: 0,
            unitsPerMs: 0.0,
            largest: 0
        };
    }
    return $s;
}

# --- queries --------------------------------------------------------------------

/**
 * The id the next `submit` will give its job.
 * @param s {State} the state
 * @return {string} the id
 */
export func nextJobId(s as State) as string {
    def n as int init $s.nextJob + 1;
    return "j{$n}";
}

/**
 * The id the next `register` will give its node.
 * @param s {State} the state
 * @return {string} the id
 */
export func nextNodeId(s as State) as string {
    def n as int init $s.nextNode + 1;
    return "n{$n}";
}

/**
 * A job by id.
 * @param s {State} the state
 * @param id {string} the job id
 * @return {Job} the job
 * @throws {Error} kind "state" for an unknown id
 */
export func job(s as State, id as string) as Job {
    if (not maps.has($s.jobs, $id)) {
        fail("unknown job " + $id);
    }
    return $s.jobs[$id];
}

/**
 * A node by id.
 * @param s {State} the state
 * @param id {string} the node id
 * @return {Node} the node
 * @throws {Error} kind "state" for an unknown id
 */
export func node(s as State, id as string) as Node {
    if (not maps.has($s.nodes, $id)) {
        fail("unknown node " + $id);
    }
    return $s.nodes[$id];
}

/**
 * An open task by id.
 * @param s {State} the state
 * @param id {string} the task id
 * @return {Task} the task
 * @throws {Error} kind "state" when no such task is open
 */
export func openTask(s as State, id as string) as Task {
    if (not isOpenTask($s, $id)) {
        fail("no open task " + $id);
    }
    return $s.tasks[$id];
}

/**
 * How many tasks are open (queued or leased).
 * @param s {State} the state
 * @return {int} the count
 */
export func openTaskCount(s as State) as int {
    def n as int init 0;
    for (def id in $s.tasks) {
        if ($s.tasks[$id].status != TaskStatus.Closed) {
            $n = $n + 1;
        }
    }
    return $n;
}

/**
 * Whether a job is still open (queued or running).
 * @param j {Job} the job
 * @return {bool} true when open
 */
export func isOpen(j as Job) as bool {
    return $j.status == JobStatus.Queued or $j.status == JobStatus.Running;
}

/**
 * The queues a worker offering these kind references can serve: the kinds this
 * master runs whose `name@version` matches exactly, in the master's order.
 * @param s {State} the state
 * @param refs {list of string} the worker's `name@version` references
 * @return {list of string} kind names
 */
export func servable(s as State, refs as list of string) as list of string {
    def offered as map of string to bool;
    for (def r in $refs) {
        $offered[$r] = true;
    }
    def out as list of string;
    for (def name in $s.kinds) {
        if (maps.has($offered, kind.ref($s.kinds[$name]))) {
            $out[] = $name;
        }
    }
    return $out;
}

/**
 * The task a node should get next, or "" when there is none for it. Among the open
 * jobs of the kinds it serves that have tasks queued: the highest priority level
 * (`level`), then, within a level,
 * the job with the fewest tasks out on leases, then the one served longest ago, so
 * jobs of equal priority share the slots in turn; then the older job. Within a job,
 * tasks go in planning order. Only an active node gets work.
 * @param s {State} the state
 * @param nodeId {string} the asking node
 * @param now {int} the time, ms (for aging)
 * @return {string} a task id, or ""
 * @throws {Error} kind "state" for an unknown node
 */
export func pick(s as State, nodeId as string, now as int) as string {
    def n as Node init node($s, $nodeId);
    if ($n.status != NodeStatus.Active) {
        return "";
    }
    def best as Rank init Rank{id: "", level: 0, leased: 0, lastLeasedMs: 0, seq: 0};
    for (def name in $n.queues) {
        for (def id in $s.order[$name]) {
            if ($s.jobs[$id].queued == 0) {
                continue;
            }
            def r as Rank init rank($s, $id, $now);
            if ($best.id == "" or ahead($r, $best)) {
                $best = $r;
            }
        }
    }
    if ($best.id == "") {
        return "";
    }
    return queue.peek($s.queues[$best.id]).taskId;
}

/**
 * A job's priority level at a time: its priority, plus, when aging is on, one per
 * `agingMs` it has waited since a task of it was last leased (since submission
 * before that). Serving a job resets its waiting, so a job served all along keeps
 * its priority and one left waiting climbs past it.
 * @param s {State} the state
 * @param jobId {string} the job
 * @param now {int} the time, ms
 * @return {int} the level
 */
export func level(s as State, jobId as string, now as int) as int {
    def p as int init $s.jobs[$jobId].priority;
    if ($s.limits.agingMs > 0) {
        def since as int init math.max($s.jobs[$jobId].submittedMs, $s.jobs[$jobId].lastLeasedMs);
        $p = $p + math.max(0, $now - $since) // $s.limits.agingMs;
    }
    return $p;
}

# What `pick` compares a job by, worked out once per job and pick.
def struct Rank {
    id as string,
    level as int,
    leased as int,
    lastLeasedMs as int,
    seq as int
};

func rank(s as State, jobId as string, now as int) {
    return Rank{
        id: $jobId,
        level: level($s, $jobId, $now),
        leased: $s.jobs[$jobId].leased,
        lastLeasedMs: $s.jobs[$jobId].lastLeasedMs,
        seq: $s.jobs[$jobId].seq
    };
}

# Whether job `a` is served before job `b`: higher level; then fewer leases out;
# then the one served longer ago (so jobs of one level take turns even on one-slot
# nodes, where a finished task leaves every job with nothing out); then the older.
func ahead(a as Rank, b as Rank) {
    if ($a.level != $b.level) {
        return $a.level > $b.level;
    }
    if ($a.leased != $b.leased) {
        return $a.leased < $b.leased;
    }
    if ($a.lastLeasedMs != $b.lastLeasedMs) {
        return $a.lastLeasedMs < $b.lastLeasedMs;
    }
    return $a.seq < $b.seq;
}

/**
 * Whether a result for this task would be used: the task is open and so is its job.
 * @param s {State} the state
 * @param taskId {string} the task
 * @return {bool} true when `complete` would merge it
 */
export func accepts(s as State, taskId as string) as bool {
    if (not isOpenTask($s, $taskId)) {
        return false;
    }
    return isOpen($s.jobs[$s.tasks[$taskId].jobId]);
}

/**
 * Why `complete` would refuse this result, or "" when it would take it: units
 * outside 0..`MAX_UNITS`, compute time outside 0..`MAX_COMPUTE_MS`, or, from the
 * leaseholder, compute time longer than the lease has existed (plus
 * `CLOCK_SLACK_MS`). The query to ask before `complete`.
 * @param s {State} the state
 * @param taskId {string} the task
 * @param nodeId {string} the reporting node
 * @param units {int} work units reported
 * @param computeMs {int} worker milliseconds reported
 * @param now {int} the time, ms
 * @return {string} the reason, or ""
 */
export func resultError(
    s as State,
    taskId as string,
    nodeId as string,
    units as int,
    computeMs as int,
    now as int) as string {
    if ($units < 0 or $units > MAX_UNITS) {
        return "units {$units} out of range 0..{MAX_UNITS}";
    }
    if ($computeMs < 0 or $computeMs > MAX_COMPUTE_MS) {
        return "compute time {$computeMs} ms out of range 0..{MAX_COMPUTE_MS}";
    }
    if (isOpenTask($s, $taskId)) {
        def t as Task init $s.tasks[$taskId];
        if ($t.status == TaskStatus.Leased and $t.nodeId == $nodeId and
            $computeMs > $now - $t.leasedMs + CLOCK_SLACK_MS) {
            def age as int init $now - $t.leasedMs;
            return "compute time {$computeMs} ms is longer than the lease ({$age} ms)";
        }
    }
    return "";
}

/**
 * How many jobs are open (queued or running).
 * @param s {State} the state
 * @return {int} the count
 */
export func openJobCount(s as State) as int {
    def n as int init 0;
    for (def name in $s.order) {
        $n = $n + len($s.order[$name]);
    }
    return $n;
}

/**
 * The task a node's slot holds, or "" when it holds none.
 * @param s {State} the state
 * @param nodeId {string} the node
 * @param slot {int} the slot
 * @return {string} a task id, or ""
 */
export func slotTask(s as State, nodeId as string, slot as int) as string {
    def key as string init slotKey($nodeId, $slot);
    if (not maps.has($s.slotLeases, $key)) {
        return "";
    }
    return $s.slotLeases[$key];
}

/**
 * Output text a job produced that is not yet written out.
 * @param s {State} the state
 * @param jobId {string} the job
 * @return {string} the text, possibly ""
 */
export func outbox(s as State, jobId as string) as string {
    return job($s, $jobId).outbox;
}

/**
 * The size budget for this kind's next tasks: measured units per millisecond times
 * the target task duration, at most `GROWTH` times the largest task so far, or 0
 * (the kind's default) before any measurement.
 * @param s {State} the state
 * @param kindName {string} the kind
 * @return {int} units per task, 0 for the kind's default
 */
export func unitBudget(s as State, kindName as string) as int {
    def st as KindStats init $s.stats[$kindName];
    if ($st.tasks == 0 or $st.unitsPerMs <= 0.0) {
        return 0;
    }
    # Capped before rounding: a float past the int range cannot be rounded to one.
    def want as float init math.min(
        $st.unitsPerMs * convert.toFloat($s.limits.taskMs),
        convert.toFloat(MAX_UNITS));
    def budget as int init math.max(1, math.round($want));
    # Never far beyond what was measured: an estimate from small tasks can be badly
    # off for big ones (a kind whose units do not track its cost), and one task too
    # big ties up a slot for that long. Sizes grow GROWTH times per round of tasks.
    if ($st.largest > 0) {
        $budget = math.min($budget, GROWTH * $st.largest);
    }
    return $budget;
}

/**
 * How many queued tasks each open job of this kind keeps ready.
 * @param s {State} the state
 * @param kindName {string} the kind
 * @return {int} the window
 */
export func window(s as State, kindName as string) as int {
    def slots as int init 0;
    for (def id in $s.nodeOrder) {
        def n as Node init $s.nodes[$id];
        if ($n.status == NodeStatus.Active and contains($n.queues, $kindName)) {
            $slots = $slots + $n.slots;
        }
    }
    return math.max($s.limits.minWindow, $s.limits.windowPerSlot * $slots);
}

/**
 * Whether no job is queued or running.
 * @param s {State} the state
 * @return {bool} true when idle
 */
export func isIdle(s as State) as bool {
    for (def id in $s.jobOrder) {
        if (isOpen($s.jobs[$id])) {
            return false;
        }
    }
    return true;
}

/**
 * Totals over jobs, tasks and nodes.
 * @param s {State} the state
 * @return {Counts} the totals
 */
export func counts(s as State) as Counts {
    def c as Counts init Counts{
        jobsQueued: 0,
        jobsRunning: 0,
        jobsFinished: 0,
        jobsFailed: 0,
        jobsCancelled: 0,
        tasksQueued: 0,
        tasksLeased: 0,
        tasksDone: 0,
        retries: $s.retries,
        nodesActive: 0,
        nodesPaused: 0,
        nodesDraining: 0,
        nodesGone: 0,
        slotsActive: 0
    };
    for (def id in $s.jobOrder) {
        def j as Job init $s.jobs[$id];
        $c.tasksQueued = $c.tasksQueued + $j.queued;
        $c.tasksLeased = $c.tasksLeased + $j.leased;
        $c.tasksDone = $c.tasksDone + $j.done;
        match ($j.status) {
            when Queued { $c.jobsQueued = $c.jobsQueued + 1; }
            when Running { $c.jobsRunning = $c.jobsRunning + 1; }
            when Finished { $c.jobsFinished = $c.jobsFinished + 1; }
            when Failed { $c.jobsFailed = $c.jobsFailed + 1; }
            when Cancelled { $c.jobsCancelled = $c.jobsCancelled + 1; }
        }
    }
    for (def id in $s.nodeOrder) {
        def n as Node init $s.nodes[$id];
        match ($n.status) {
            when Active {
                $c.nodesActive = $c.nodesActive + 1;
                $c.slotsActive = $c.slotsActive + $n.slots;
            }
            when Paused { $c.nodesPaused = $c.nodesPaused + 1; }
            when Draining { $c.nodesDraining = $c.nodesDraining + 1; }
            when Gone { $c.nodesGone = $c.nodesGone + 1; }
        }
    }
    return $c;
}

# --- jobs -----------------------------------------------------------------------

/**
 * Add a job (id: `nextJobId` before the call) and plan its first tasks.
 * @param s {State} the state
 * @param kindName {string} the kind
 * @param priority {int} `MIN_PRIORITY`..`MAX_PRIORITY`, higher first
 * @param spec {json.Value} the job's input
 * @param now {int} the time, ms
 * @return {State} the updated state
 * @throws {Error} kind "state" for an unknown kind or a priority out of range; kind
 *     "limit" when `maxOpenJobs` jobs are open; whatever the kind's `begin` throws for
 *     a bad spec
 */
export func submit(
    s as State,
    kindName as string,
    priority as int,
    spec as json.Value,
    now as int) as State {
    if (not maps.has($s.kinds, $kindName)) {
        fail("unknown kind " + $kindName);
    }
    checkPriority($priority);
    if (openJobCount($s) >= $s.limits.maxOpenJobs) {
        throw Error{
            kind: "limit",
            message: "state: {$s.limits.maxOpenJobs} jobs are open, the most this master takes"
        };
    }
    def b as kind.Begun init kind.begin($s.kinds[$kindName], $spec);
    def id as string init nextJobId($s);
    $s.nextJob = $s.nextJob + 1;
    $s.jobs[$id] = Job{
        id: $id,
        seq: $s.nextJob,
        kind: $kindName,
        priority: $priority,
        spec: $spec,
        status: JobStatus.Queued,
        cursor: $b.cursor,
        planDone: false,
        planned: 0,
        queued: 0,
        leased: 0,
        done: 0,
        acc: $b.acc,
        outbox: "",
        outputBytes: 0,
        result: nullValue(),
        error: "",
        submittedMs: $now,
        startedMs: 0,
        lastLeasedMs: 0,
        finishedMs: 0
    };
    $s.jobOrder[] = $id;
    $s.queues[$id] = queue.empty();
    $s = enterOrder($s, $kindName, $id);
    $s = refillKind($s, $kindName, $now);
    return $s;
}

/**
 * Plan tasks for every kind until its queue holds a window of them (see
 * `refillKind`).
 * @param s {State} the state
 * @param now {int} the time, ms
 * @return {State} the updated state
 */
export func refill(s as State, now as int) as State {
    for (def name in $s.kinds) {
        $s = refillKind($s, $name, $now);
    }
    return $s;
}

/**
 * Cancel an open job: its queued tasks are dropped, results still out are ignored.
 * The accumulator and output so far are kept.
 * @param s {State} the state
 * @param jobId {string} the job
 * @param now {int} the time, ms
 * @return {State} the updated state
 * @throws {Error} kind "state" for an unknown or closed job
 */
export func cancel(s as State, jobId as string, now as int) as State {
    if (not isOpen(job($s, $jobId))) {
        fail("job " + $jobId + " is not open");
    }
    $s = dropTasks($s, $jobId);
    $s = retire($s, $jobId);
    $s.jobs[$jobId].status = JobStatus.Cancelled;
    $s.jobs[$jobId].finishedMs = $now;
    return $s;
}

/**
 * Change an open job's priority, for its queued tasks and those planned later, and
 * plan for it if that moves it into the kind's window.
 * @param s {State} the state
 * @param jobId {string} the job
 * @param priority {int} the new priority
 * @param now {int} the time, ms
 * @return {State} the updated state
 * @throws {Error} kind "state" for an unknown or closed job or a priority out of range
 */
export func setPriority(s as State, jobId as string, priority as int, now as int) as State {
    checkPriority($priority);
    def j as Job init job($s, $jobId);
    if (not isOpen($j)) {
        fail("job " + $jobId + " is not open");
    }
    $s.jobs[$jobId].priority = $priority;
    $s = leaveOrder($s, $jobId);
    $s = enterOrder($s, $j.kind, $jobId);
    $s = refillKind($s, $j.kind, $now);
    return $s;
}

/**
 * Record that a job's pending output (`outbox`) was written to its output file:
 * the outbox empties and `outputBytes` grows. A snapshot taken after this call
 * matches the file, which is what recovery relies on.
 * @param s {State} the state
 * @param jobId {string} the job
 * @param written {int} the bytes written
 * @return {State} the updated state
 */
export func markWritten(s as State, jobId as string, written as int) as State {
    job($s, $jobId);
    $s.jobs[$jobId].outbox = "";
    $s.jobs[$jobId].outputBytes = $s.jobs[$jobId].outputBytes + $written;
    return $s;
}

/**
 * Forget ended jobs (finished, failed, cancelled) and gone nodes: what an operator
 * clears from view. Their output and result files are not touched, and job and node
 * ids keep counting from where they were.
 * @param s {State} the state
 * @return {State} the updated state
 */
export func clear(s as State) as State {
    def endedJobs as list of string;
    for (def id in $s.jobOrder) {
        if (not isOpen($s.jobs[$id])) {
            $endedJobs[] = $id;
        }
    }
    def goneNodes as list of string;
    for (def id in $s.nodeOrder) {
        if ($s.nodes[$id].status == NodeStatus.Gone) {
            $goneNodes[] = $id;
        }
    }
    $s = dropRecords($s, $endedJobs, $goneNodes);
    return $s;
}

/**
 * Keep memory bounded: forget the oldest ended jobs past `keepEndedJobs` and the
 * oldest gone nodes past `keepGoneNodes`, as `clear` does. A job whose output is not
 * written yet (`outbox`) is kept: call after `store.flush`. Costs O(jobs + nodes)
 * only when there is something to forget.
 * @param s {State} the state
 * @return {State} the updated state
 */
export func forget(s as State) as State {
    def endedJobs as list of string;
    def excess as int init len($s.jobOrder) - openJobCount($s) - $s.limits.keepEndedJobs;
    if ($excess > 0) {
        for (def id in $s.jobOrder) {
            if (len($endedJobs) == $excess) {
                break;
            }
            if (not isOpen($s.jobs[$id]) and $s.jobs[$id].outbox == "") {
                $endedJobs[] = $id;
            }
        }
    }
    def goneNodes as list of string;
    if (len($s.nodeOrder) > $s.limits.keepGoneNodes) {
        def gone as int init 0;
        for (def id in $s.nodeOrder) {
            if ($s.nodes[$id].status == NodeStatus.Gone) {
                $gone = $gone + 1;
            }
        }
        for (def id in $s.nodeOrder) {
            if (len($goneNodes) >= $gone - $s.limits.keepGoneNodes) {
                break;
            }
            if ($s.nodes[$id].status == NodeStatus.Gone) {
                $goneNodes[] = $id;
            }
        }
    }
    if (len($endedJobs) == 0 and len($goneNodes) == 0) {
        return $s;
    }
    $s = dropRecords($s, $endedJobs, $goneNodes);
    return $s;
}

# --- nodes ----------------------------------------------------------------------

/**
 * Add a node (id: `nextNodeId` before the call). It serves the kinds whose
 * references match (`servable`); it may serve none and still be listed.
 * @param s {State} the state
 * @param name {string} the name it gave
 * @param refs {list of string} its `name@version` kind references
 * @param slots {int} tasks it runs at once, at least 1
 * @param now {int} the time, ms
 * @return {State} the updated state
 * @throws {Error} kind "state" for fewer than one slot, or a name empty or longer than
 *     `MAX_NODE_NAME`
 */
export func register(
    s as State,
    name as string,
    refs as list of string,
    slots as int,
    now as int) as State {
    if ($slots < 1) {
        fail("a node needs at least one slot");
    }
    if (len($name) < 1 or len($name) > MAX_NODE_NAME) {
        fail("a node name must be 1..{MAX_NODE_NAME} characters");
    }
    def id as string init nextNodeId($s);
    $s.nextNode = $s.nextNode + 1;
    $s.nodes[$id] = Node{
        id: $id,
        name: $name,
        queues: servable($s, $refs),
        slots: $slots,
        status: NodeStatus.Active,
        joinedMs: $now,
        lastSeenMs: $now,
        leased: 0,
        done: 0,
        failed: 0
    };
    $s.nodeOrder[] = $id;
    return $s;
}

/**
 * A sign of life: the node stays listed and its leases are renewed.
 * @param s {State} the state
 * @param nodeId {string} the node
 * @param now {int} the time, ms
 * @return {State} the updated state
 * @throws {Error} kind "state" for an unknown node or one already gone
 */
export func heartbeat(s as State, nodeId as string, now as int) as State {
    if (node($s, $nodeId).status == NodeStatus.Gone) {
        fail("node " + $nodeId + " is gone");
    }
    $s.nodes[$nodeId].lastSeenMs = $now;
    for (def id in heldTasks($s, $nodeId)) {
        $s.tasks[$id].deadlineMs = $now + $s.limits.leaseMs;
    }
    return $s;
}

/**
 * Apply a control action to a node: "pause" (no new leases), "resume", "drain"
 * (finish the leases held, then gone), "leave" (gone now, leases back to the queue).
 * Pausing a paused node or resuming an active one changes nothing.
 * @param s {State} the state
 * @param nodeId {string} the node
 * @param action {string} the action
 * @param now {int} the time, ms
 * @return {State} the updated state
 * @throws {Error} kind "state" for an unknown node or action, a gone node, or
 *     resuming a draining node
 */
export func control(s as State, nodeId as string, action as string, now as int) as State {
    def problem as string init controlError($s, $nodeId, $action);
    if ($problem != "") {
        fail($problem);
    }
    $s.nodes[$nodeId].lastSeenMs = $now;
    match ($action) {
        when "pause" { $s.nodes[$nodeId].status = NodeStatus.Paused; }
        when "resume" { $s.nodes[$nodeId].status = NodeStatus.Active; }
        when "drain" {
            $s.nodes[$nodeId].status = NodeStatus.Draining;
            $s = settleDrain($s, $nodeId);
        }
        when "leave" { $s = nodeGone($s, $nodeId, "node left", $now); }
    }
    return $s;
}

/**
 * Why `control` would refuse an action, or "" when it would apply it: the query to
 * ask before the mutation.
 * @param s {State} the state
 * @param nodeId {string} the node
 * @param action {string} the action
 * @return {string} the reason, or ""
 */
export func controlError(s as State, nodeId as string, action as string) as string {
    if (not maps.has($s.nodes, $nodeId)) {
        return "unknown node " + $nodeId;
    }
    def st as NodeStatus init $s.nodes[$nodeId].status;
    if ($st == NodeStatus.Gone) {
        return "node " + $nodeId + " is gone";
    }
    match ($action) {
        when "pause", "resume" {
            if ($st == NodeStatus.Draining) {
                return "node " + $nodeId + " is draining";
            }
        }
        when "drain", "leave" {
        }
        else { return "unknown action " + $action; }
    }
    return "";
}

# --- leases and results ---------------------------------------------------------

/**
 * Lease a queued task (from `pick`) to a free slot of a node (`slotTask` is "").
 * @param s {State} the state
 * @param taskId {string} the task
 * @param nodeId {string} the node
 * @param slot {int} the node's slot, 0 .. slots - 1
 * @param now {int} the time, ms
 * @return {State} the updated state
 * @throws {Error} kind "state" when the task is not queued, the node is not active,
 *     or the slot does not exist or holds a task already
 */
export func grant(
    s as State,
    taskId as string,
    nodeId as string,
    slot as int,
    now as int) as State {
    def t as Task init openTask($s, $taskId);
    if ($t.status != TaskStatus.Queued) {
        fail("task " + $taskId + " is not queued");
    }
    def n as Node init node($s, $nodeId);
    if ($n.status != NodeStatus.Active) {
        fail("node " + $nodeId + " is not active");
    }
    if ($slot < 0 or $slot >= $n.slots) {
        fail("node {$nodeId} has no slot {$slot}");
    }
    def held as string init slotTask($s, $nodeId, $slot);
    if ($held != "") {
        fail("slot {$slot} of node {$nodeId} holds task {$held}");
    }
    if ($n.leased >= $n.slots) {
        fail("node {$nodeId} holds a task in every slot");
    }
    $s.slotLeases[slotKey($nodeId, $slot)] = $taskId;
    $s = unqueue($s, $t.jobId, $taskId);
    $s.tasks[$taskId].status = TaskStatus.Leased;
    $s.tasks[$taskId].attempts = $t.attempts + 1;
    $s.tasks[$taskId].nodeId = $nodeId;
    $s.tasks[$taskId].slot = $slot;
    $s.tasks[$taskId].leasedMs = $now;
    $s.jobs[$t.jobId].lastLeasedMs = $now;
    $s.tasks[$taskId].deadlineMs = $now + $s.limits.leaseMs;
    $s.jobs[$t.jobId].queued = $s.jobs[$t.jobId].queued - 1;
    $s.jobs[$t.jobId].leased = $s.jobs[$t.jobId].leased + 1;
    if ($s.jobs[$t.jobId].status == JobStatus.Queued) {
        $s.jobs[$t.jobId].status = JobStatus.Running;
        $s.jobs[$t.jobId].startedMs = $now;
    }
    $s.nodes[$nodeId].leased = $s.nodes[$nodeId].leased + 1;
    return $s;
}

/**
 * Use a task's result: merge it into the job, drop the task, update measurements,
 * and finish the job when it was the last. Ignored unless `accepts` says yes.
 * Measurements take the compute time up to the lease's age.
 * @param s {State} the state
 * @param taskId {string} the task
 * @param nodeId {string} the reporting node
 * @param result {json.Value} the result
 * @param units {int} work units in it
 * @param computeMs {int} worker milliseconds spent
 * @param now {int} the time, ms
 * @return {State} the updated state
 * @throws {Error} kind "state" for units or a compute time `resultError` refuses
 */
export func complete(
    s as State,
    taskId as string,
    nodeId as string,
    result as json.Value,
    units as int,
    computeMs as int,
    now as int) as State {
    def problem as string init resultError($s, $taskId, $nodeId, $units, $computeMs, $now);
    if ($problem != "") {
        fail($problem);
    }
    if (not accepts($s, $taskId)) {
        return $s;
    }
    def t as Task init $s.tasks[$taskId];
    def kindName as string init $s.jobs[$t.jobId].kind;
    if ($t.status == TaskStatus.Leased and $t.nodeId == $nodeId) {
        def age as int init math.max(0, $now - $t.leasedMs);
        def used as int init math.min($computeMs, $age);
        $s = measure($s, $kindName, $units, $used, $age - $used);
    }
    $s = closeTask($s, $taskId);
    if (maps.has($s.nodes, $nodeId)) {
        $s.nodes[$nodeId].done = $s.nodes[$nodeId].done + 1;
    }
    def m as kind.Merged;
    try {
        $m = kind.merge($s.kinds[$kindName], $s.jobs[$t.jobId].acc, $t.index, $result);
    } catch (e) {
        if ($e.kind == "cancelled") {
            throw $e;
        }
        $problem = $e.kind + ": " + $e.message;
    }
    if ($problem != "") {
        $s = failJob($s, $t.jobId, "merge of task " + $taskId + " failed: " + $problem, $now);
        return $s;
    }
    $s.jobs[$t.jobId].acc = $m.acc;
    $s.jobs[$t.jobId].outbox = $s.jobs[$t.jobId].outbox + $m.emit;
    $s.jobs[$t.jobId].done = $s.jobs[$t.jobId].done + 1;
    $s = finishIfDone($s, $t.jobId, $now);
    return $s;
}

/**
 * A worker reports that a task failed. The task goes back to its queue, or its job
 * fails after `maxAttempts`. Ignored unless the task is leased to that node.
 * @param s {State} the state
 * @param taskId {string} the task
 * @param nodeId {string} the reporting node
 * @param errorKind {string} the error's kind
 * @param message {string} the error's message
 * @param now {int} the time, ms
 * @return {State} the updated state
 */
export func reportFailure(
    s as State,
    taskId as string,
    nodeId as string,
    errorKind as string,
    message as string,
    now as int) as State {
    if (not accepts($s, $taskId)) {
        return $s;
    }
    def t as Task init $s.tasks[$taskId];
    if ($t.status != TaskStatus.Leased or $t.nodeId != $nodeId) {
        return $s;
    }
    if (maps.has($s.nodes, $nodeId)) {
        $s.nodes[$nodeId].failed = $s.nodes[$nodeId].failed + 1;
    }
    $s = retry($s, $taskId, $errorKind + ": " + $message, $now);
    return $s;
}

/**
 * A slot's connection closed: the tasks leased to that slot go back to their queues
 * (each lease counts as an attempt). Heartbeats renew leases node-wide, so without
 * this a slot that died under a live node would hold its task forever.
 * @param s {State} the state
 * @param nodeId {string} the node
 * @param slot {int} the slot
 * @param now {int} the time, ms
 * @return {State} the updated state
 */
export func slotLost(s as State, nodeId as string, slot as int, now as int) as State {
    def id as string init slotTask($s, $nodeId, $slot);
    if ($id != "") {
        $s = retry($s, $id, "slot connection lost", $now);
    }
    return $s;
}

/**
 * Time passes: nodes silent past `nodeTimeoutMs` are gone and their leases return to
 * the queues; leases past their deadline return too.
 * @param s {State} the state
 * @param now {int} the time, ms
 * @return {State} the updated state
 */
export func expire(s as State, now as int) as State {
    for (def id in $s.nodeOrder) {
        def n as Node init $s.nodes[$id];
        if ($n.status != NodeStatus.Gone and $n.lastSeenMs + $s.limits.nodeTimeoutMs < $now) {
            $s = nodeGone($s, $id, "node lost", $now);
        }
    }
    def late as list of string;
    for (def id in $s.tasks) {
        if ($s.tasks[$id].status == TaskStatus.Leased and $s.tasks[$id].deadlineMs < $now) {
            $late[] = $id;
        }
    }
    for (def id in $late) {
        if (isOpenTask($s, $id)) {
            $s = retry($s, $id, "lease expired", $now);
        }
    }
    return $s;
}

/**
 * The master was busy for `ms` without reading its events: that time does not count
 * as silence. Every live node's last sign of life moves forward by `ms` (not past
 * `now`), and every lease's deadline by `ms`. Call before `expire` with the time
 * spent busy since the last call.
 * @param s {State} the state
 * @param ms {int} milliseconds spent busy
 * @param now {int} the time, ms
 * @return {State} the updated state
 */
export func excuse(s as State, ms as int, now as int) as State {
    if ($ms <= 0) {
        return $s;
    }
    for (def id in $s.nodeOrder) {
        if ($s.nodes[$id].status != NodeStatus.Gone) {
            $s.nodes[$id].lastSeenMs = math.min($s.nodes[$id].lastSeenMs + $ms, $now);
        }
    }
    for (def key in $s.slotLeases) {
        def id as string init $s.slotLeases[$key];
        if ($id != "") {
            $s.tasks[$id].deadlineMs = $s.tasks[$id].deadlineMs + $ms;
        }
    }
    return $s;
}

# --- snapshots ------------------------------------------------------------------

/**
 * The snapshot layout `snapshot` writes and `restore` reads.
 */
export def const SNAPSHOT_FORMAT as int init 1;

/**
 * Everything worth keeping across a restart, as one JSON document: counters, jobs
 * (with accumulators and cursors), open tasks, nodes and measurements. The limits
 * and kinds are not in it; they come from the configuration and the build that
 * restores it.
 * @param s {State} the state
 * @return {json.Value} the snapshot
 */
export func snapshot(s as State) as json.Value {
    def jobs as list of Job;
    for (def id in $s.jobOrder) {
        $jobs[] = $s.jobs[$id];
    }
    def nodes as list of Node;
    for (def id in $s.nodeOrder) {
        $nodes[] = $s.nodes[$id];
    }
    def doc as json.Value init json.map({
        "format": SNAPSHOT_FORMAT,
        "nextJob": $s.nextJob,
        "nextNode": $s.nextNode,
        "retries": $s.retries
    });
    $doc = json.set($doc, "/jobs", json.list($jobs));
    def open as list of Task;
    for (def id in $s.tasks) {
        if ($s.tasks[$id].status != TaskStatus.Closed) {
            $open[] = $s.tasks[$id];
        }
    }
    $doc = json.set($doc, "/tasks", json.list($open));
    $doc = json.set($doc, "/nodes", json.list($nodes));
    $doc = json.set($doc, "/stats", json.map($s.stats));
    return $doc;
}

/**
 * Rebuild a state from a snapshot after a restart. Open tasks go back to their
 * queues (a lease held before the restart counts as an attempt); nodes are kept
 * for the record but gone, and workers register again; open jobs of a kind this
 * build does not have fail.
 * @param limits {Limits} the tunables
 * @param kinds {map of string to kind.Kind} the kinds of this build
 * @param doc {json.Value} the snapshot
 * @param now {int} the time, ms
 * @return {State} the state
 * @throws {Error} kind "state" for a malformed snapshot or another format
 */
export func restore(
    limits as Limits,
    kinds as map of string to kind.Kind,
    doc as json.Value,
    now as int) as State {
    def format as int init field.getInt($doc, "/format", "state");
    if ($format != SNAPSHOT_FORMAT) {
        fail("snapshot format {$format}, this build reads {SNAPSHOT_FORMAT}");
    }
    def s as State init create($limits, $kinds);
    $s.nextJob = field.getInt($doc, "/nextJob", "state");
    $s.nextNode = field.getInt($doc, "/nextNode", "state");
    $s.retries = field.getInt($doc, "/retries", "state");
    for (def i in 0..field.getLength($doc, "/jobs", "list", "state")) {
        def j as Job init readJob($doc, "/jobs/{$i}");
        $j.queued = 0;
        $j.leased = 0;
        if (isOpen($j) and not maps.has($kinds, $j.kind)) {
            $j.status = JobStatus.Failed;
            $j.error = "kind " + $j.kind + " is not in this build";
            $j.finishedMs = $now;
        }
        $s.jobs[$j.id] = $j;
        $s.jobOrder[] = $j.id;
    }
    for (def id in $s.jobOrder) {
        if (isOpen($s.jobs[$id])) {
            def kindOf as string init $s.jobs[$id].kind;
            $s.queues[$id] = queue.empty();
            $s = enterOrder($s, $kindOf, $id);
        }
    }
    for (def i in 0..field.getLength($doc, "/nodes", "list", "state")) {
        def n as Node init readNode($doc, "/nodes/{$i}");
        $n.status = NodeStatus.Gone;
        $n.leased = 0;
        $s.nodes[$n.id] = $n;
        $s.nodeOrder[] = $n.id;
    }
    for (def name in json.keys($doc, "/stats")) {
        if (maps.has($kinds, $name)) {
            $s.stats[$name] = readStats($doc, "/stats/" + kind.pointerToken($name));
        }
    }
    for (def i in 0..field.getLength($doc, "/tasks", "list", "state")) {
        def t as Task init readTask($doc, "/tasks/{$i}");
        if ($t.status != TaskStatus.Closed and maps.has($s.jobs, $t.jobId) and
            isOpen($s.jobs[$t.jobId])) {
            $t.status = TaskStatus.Queued;
            $t.nodeId = "";
            $t.slot = 0;
            $t.leasedMs = 0;
            $t.deadlineMs = 0;
            $s.tasks[$t.id] = $t;
            $s.jobs[$t.jobId].queued = $s.jobs[$t.jobId].queued + 1;
            def e as queue.Entry init entryFor($t);
            $s = heapPush($s, $t.jobId, $e);
        }
    }
    return $s;
}

func readJob(doc as json.Value, p as string) {
    return Job{
        id: field.getString($doc, $p + "/id", "state"),
        seq: field.getInt($doc, $p + "/seq", "state"),
        kind: field.getString($doc, $p + "/kind", "state"),
        priority: field.getInt($doc, $p + "/priority", "state"),
        spec: field.getValue($doc, $p + "/spec", "state"),
        status: jobStatusOf(field.getString($doc, $p + "/status", "state")),
        cursor: field.getValue($doc, $p + "/cursor", "state"),
        planDone: field.getBool($doc, $p + "/planDone", "state"),
        planned: field.getInt($doc, $p + "/planned", "state"),
        queued: field.getInt($doc, $p + "/queued", "state"),
        leased: field.getInt($doc, $p + "/leased", "state"),
        done: field.getInt($doc, $p + "/done", "state"),
        acc: field.getValue($doc, $p + "/acc", "state"),
        outbox: field.getString($doc, $p + "/outbox", "state"),
        outputBytes: field.getInt($doc, $p + "/outputBytes", "state"),
        result: field.getValue($doc, $p + "/result", "state"),
        error: field.getString($doc, $p + "/error", "state"),
        submittedMs: field.getInt($doc, $p + "/submittedMs", "state"),
        startedMs: field.getInt($doc, $p + "/startedMs", "state"),
        lastLeasedMs: optionalInt($doc, $p + "/lastLeasedMs"),
        finishedMs: field.getInt($doc, $p + "/finishedMs", "state")
    };
}

func readTask(doc as json.Value, p as string) {
    return Task{
        id: field.getString($doc, $p + "/id", "state"),
        jobId: field.getString($doc, $p + "/jobId", "state"),
        index: field.getInt($doc, $p + "/index", "state"),
        payload: field.getValue($doc, $p + "/payload", "state"),
        status: taskStatusOf(field.getString($doc, $p + "/status", "state")),
        attempts: field.getInt($doc, $p + "/attempts", "state"),
        nodeId: field.getString($doc, $p + "/nodeId", "state"),
        slot: field.getInt($doc, $p + "/slot", "state"),
        leasedMs: field.getInt($doc, $p + "/leasedMs", "state"),
        deadlineMs: field.getInt($doc, $p + "/deadlineMs", "state"),
        enqueuedMs: field.getInt($doc, $p + "/enqueuedMs", "state")
    };
}

func readNode(doc as json.Value, p as string) {
    return Node{
        id: field.getString($doc, $p + "/id", "state"),
        name: field.getString($doc, $p + "/name", "state"),
        queues: field.getStrings($doc, $p + "/queues", "state"),
        slots: field.getInt($doc, $p + "/slots", "state"),
        status: nodeStatusOf(field.getString($doc, $p + "/status", "state")),
        joinedMs: field.getInt($doc, $p + "/joinedMs", "state"),
        lastSeenMs: field.getInt($doc, $p + "/lastSeenMs", "state"),
        leased: field.getInt($doc, $p + "/leased", "state"),
        done: field.getInt($doc, $p + "/done", "state"),
        failed: field.getInt($doc, $p + "/failed", "state")
    };
}

func readStats(doc as json.Value, p as string) {
    def st as KindStats init KindStats{
        tasks: field.getInt($doc, $p + "/tasks", "state"),
        units: field.getInt($doc, $p + "/units", "state"),
        computeMs: field.getInt($doc, $p + "/computeMs", "state"),
        overheadMs: field.getInt($doc, $p + "/overheadMs", "state"),
        unitsPerMs: field.getFloat($doc, $p + "/unitsPerMs", "state"),
        largest: optionalInt($doc, $p + "/largest")
    };
    if (not inStatRange($st.tasks) or not inStatRange($st.units) or
        not inStatRange($st.computeMs) or not inStatRange($st.overheadMs) or
        $st.largest < 0 or $st.largest > MAX_UNITS or $st.unitsPerMs < 0.0 or
        $st.unitsPerMs > convert.toFloat(MAX_UNITS)) {
        fail("measurements at " + $p + " out of range");
    }
    return $st;
}

func inStatRange(n as int) {
    return $n >= 0 and $n <= STAT_CAP;
}

# A field added after the snapshot format was fixed: absent in older snapshots.
func optionalInt(doc as json.Value, p as string) {
    if (not json.has($doc, $p)) {
        return 0;
    }
    return field.getInt($doc, $p, "state");
}

/**
 * A job status by name, as snapshots and displays write it.
 * @param name {string} "Queued", "Running", "Finished", "Failed" or "Cancelled"
 * @return {JobStatus} the status
 * @throws {Error} kind "state" for another name
 */
export func jobStatusOf(name as string) as JobStatus {
    match ($name) {
        when "Queued" { return JobStatus.Queued; }
        when "Running" { return JobStatus.Running; }
        when "Finished" { return JobStatus.Finished; }
        when "Failed" { return JobStatus.Failed; }
        when "Cancelled" { return JobStatus.Cancelled; }
    }
    fail("unknown job status " + $name);
}

/**
 * A task status by name.
 * @param name {string} "Queued" or "Leased"
 * @return {TaskStatus} the status
 * @throws {Error} kind "state" for another name
 */
export func taskStatusOf(name as string) as TaskStatus {
    match ($name) {
        when "Queued" { return TaskStatus.Queued; }
        when "Leased" { return TaskStatus.Leased; }
        when "Closed" { return TaskStatus.Closed; }
    }
    fail("unknown task status " + $name);
}

/**
 * A node status by name.
 * @param name {string} "Active", "Paused", "Draining" or "Gone"
 * @return {NodeStatus} the status
 * @throws {Error} kind "state" for another name
 */
export func nodeStatusOf(name as string) as NodeStatus {
    match ($name) {
        when "Active" { return NodeStatus.Active; }
        when "Paused" { return NodeStatus.Paused; }
        when "Draining" { return NodeStatus.Draining; }
        when "Gone" { return NodeStatus.Gone; }
    }
    fail("unknown node status " + $name);
}

# --- internals ------------------------------------------------------------------

func fail(msg as string) {
    throw Error{kind: "state", message: "state: " + $msg};
}

func nullValue() {
    return json.decode("null");
}

func contains(xs as list of string, x as string) {
    for (def v in $xs) {
        if ($v == $x) {
            return true;
        }
    }
    return false;
}

func checkPriority(priority as int) {
    if ($priority < MIN_PRIORITY or $priority > MAX_PRIORITY) {
        fail("priority {$priority} is out of range {MIN_PRIORITY}..{MAX_PRIORITY}");
    }
}

# A task's place in its job's queue: planning order (a retried task goes back to its
# place). Priority and fairness are decided between jobs, by `pick`.
func entryFor(t as Task) {
    return queue.entry($t.id, 0, 0, $t.index, 0, 0);
}

# Plan a job's tasks until its window is full, planning is over, or the kind has
# nothing to hand out right now.
# Plan tasks for one kind: every open job keeps its share of the kind's window
# queued (the window over the open jobs, at least `minWindow`), so each has tasks
# ready for `pick` to choose from, and the queued total stays near the window, or
# `minWindow` per job when there are many.
func refillKind(s as State, kindName as string, now as int) {
    def ids as list of string init $s.order[$kindName];
    if (len($ids) == 0) {
        return $s;
    }
    def w as int init window($s, $kindName);
    def share as int init math.max($s.limits.minWindow, ($w + len($ids) - 1) // len($ids));
    for (def id in $ids) {
        if (isOpen($s.jobs[$id]) and not $s.jobs[$id].planDone and $s.jobs[$id].queued < $share) {
            $s = planJob($s, $id, $share, $now);
        }
    }
    return $s;
}

# Put an open job into its kind's planning order: priority, then submission. It
# changes when a job arrives, leaves, or changes priority, never as time passes;
# `pick` ranks the jobs itself, aging included.
func enterOrder(s as State, kindName as string, jobId as string) {
    def mine as queue.Entry init jobEntry($s, $jobId);
    def out as list of string;
    def placed as bool init false;
    for (def id in $s.order[$kindName]) {
        if (not $placed and queue.before($mine, jobEntry($s, $id))) {
            $out[] = $jobId;
            $placed = true;
        }
        $out[] = $id;
    }
    if (not $placed) {
        $out[] = $jobId;
    }
    $s.order[$kindName] = $out;
    return $s;
}

# A job ended: out of its kind's order, its queue gone.
func retire(s as State, jobId as string) {
    $s = leaveOrder($s, $jobId);
    $s.queues = maps.without($s.queues, [$jobId]);
    return $s;
}

func leaveOrder(s as State, jobId as string) {
    def kindName as string init $s.jobs[$jobId].kind;
    def out as list of string;
    for (def id in $s.order[$kindName]) {
        if ($id != $jobId) {
            $out[] = $id;
        }
    }
    $s.order[$kindName] = $out;
    return $s;
}

func jobEntry(s as State, jobId as string) {
    def j as Job init $s.jobs[$jobId];
    return queue.entry($jobId, $j.priority, $j.seq, 0, 0, 0);
}

func slotKey(nodeId as string, slot as int) {
    return "{$nodeId}:{$slot}";
}

# The tasks a node holds, one per busy slot: O(slots), not O(tasks).
func heldTasks(s as State, nodeId as string) {
    def out as list of string;
    for (def i in 0..$s.nodes[$nodeId].slots) {
        def id as string init slotTask($s, $nodeId, $i);
        if ($id != "") {
            $out[] = $id;
        }
    }
    return $out;
}

# Forget these jobs and nodes, and everything that points at them: closed tasks of
# the jobs, slot entries of the nodes.
func dropRecords(s as State, jobIds as list of string, nodeIds as list of string) {
    if (len($jobIds) > 0) {
        $s = dropJobs($s, $jobIds);
    }
    if (len($nodeIds) > 0) {
        $s = dropNodes($s, $nodeIds);
    }
    return $s;
}

func dropJobs(s as State, jobIds as list of string) {
    def dropped as map of string to bool;
    for (def id in $jobIds) {
        $dropped[$id] = true;
    }
    def kept as list of string;
    for (def id in $s.jobOrder) {
        if (not maps.has($dropped, $id)) {
            $kept[] = $id;
        }
    }
    $s.jobs = maps.without($s.jobs, $jobIds);
    $s.jobOrder = $kept;
    def stale as list of string;
    for (def id in $s.tasks) {
        if (maps.has($dropped, $s.tasks[$id].jobId)) {
            $stale[] = $id;
        }
    }
    $s.tasks = maps.without($s.tasks, $stale);
    $s.closedTasks = 0;
    for (def id in $s.tasks) {
        if ($s.tasks[$id].status == TaskStatus.Closed) {
            $s.closedTasks = $s.closedTasks + 1;
        }
    }
    return $s;
}

func dropNodes(s as State, nodeIds as list of string) {
    def dropped as map of string to bool;
    def keys as list of string;
    for (def id in $nodeIds) {
        $dropped[$id] = true;
        for (def i in 0..$s.nodes[$id].slots) {
            if (maps.has($s.slotLeases, slotKey($id, $i))) {
                $keys[] = slotKey($id, $i);
            }
        }
    }
    def kept as list of string;
    for (def id in $s.nodeOrder) {
        if (not maps.has($dropped, $id)) {
            $kept[] = $id;
        }
    }
    $s.nodes = maps.without($s.nodes, $nodeIds);
    $s.nodeOrder = $kept;
    $s.slotLeases = maps.without($s.slotLeases, $keys);
    return $s;
}

func isOpenTask(s as State, taskId as string) {
    return maps.has($s.tasks, $taskId) and $s.tasks[$taskId].status != TaskStatus.Closed;
}

# Close a task: it is never open again. The map is compacted in one pass once
# closed tasks are more than half of it, so closing costs O(1) amortized instead of
# a map rebuild each time.
func markClosed(s as State, taskId as string) {
    $s.tasks[$taskId].status = TaskStatus.Closed;
    $s.tasks[$taskId].payload = nullValue();
    $s.closedTasks = $s.closedTasks + 1;
    if ($s.closedTasks > 64 and $s.closedTasks * 2 > len($s.tasks)) {
        def closed as list of string;
        for (def id in $s.tasks) {
            if ($s.tasks[$id].status == TaskStatus.Closed) {
                $closed[] = $id;
            }
        }
        $s.tasks = maps.without($s.tasks, $closed);
        $s.closedTasks = 0;
    }
    return $s;
}

# Plan a job's tasks until it has `want` queued, planning is over, or the kind has
# nothing to hand out right now.
func planJob(s as State, jobId as string, want as int, now as int) {
    def kindName as string init $s.jobs[$jobId].kind;
    def k as kind.Kind init $s.kinds[$kindName];
    def budget as int init unitBudget($s, $kindName);
    def more as bool init true;
    while ($more and not $s.jobs[$jobId].planDone and $s.jobs[$jobId].queued < $want) {
        def b as kind.Batch;
        def problem as string init "";
        try {
            $b = kind.plan($k, $s.jobs[$jobId].spec, $s.jobs[$jobId].cursor, $budget);
        } catch (e) {
            if ($e.kind == "cancelled") {
                throw $e;
            }
            $problem = $e.kind + ": " + $e.message;
        }
        if ($problem != "") {
            $s = failJob($s, $jobId, "planning failed: " + $problem, $now);
            return $s;
        }
        $s.jobs[$jobId].cursor = $b.cursor;
        for (def payload in $b.payloads) {
            $s = addTask($s, $jobId, $payload, $now);
        }
        if ($b.done) {
            $s.jobs[$jobId].planDone = true;
        } elseif (len($b.payloads) == 0) {
            $more = false;
        }
    }
    $s = finishIfDone($s, $jobId, $now);
    return $s;
}

func addTask(s as State, jobId as string, payload as json.Value, now as int) {
    def index as int init $s.jobs[$jobId].planned;
    def t as Task init Task{
        id: $jobId + "." + convert.toString($index),
        jobId: $jobId,
        index: $index,
        payload: $payload,
        status: TaskStatus.Queued,
        attempts: 0,
        nodeId: "",
        slot: 0,
        leasedMs: 0,
        deadlineMs: 0,
        enqueuedMs: $now
    };
    $s.tasks[$t.id] = $t;
    def e as queue.Entry init entryFor($t);
    $s = heapPush($s, $jobId, $e);
    $s.jobs[$jobId].planned = $index + 1;
    $s.jobs[$jobId].queued = $s.jobs[$jobId].queued + 1;
    return $s;
}

# Push and pop on a job's queue in place. Handing the queue to `queue.push` /
# `queue.pop` would copy it (a value inside the state's map) on every task; here the
# heap is written through `$s.queues[k].heap[i]`, which does not copy. Same order as
# `queue.before`, same layout as `queue.Queue` (the heap in the first `size` slots).
func heapPush(s as State, jobId as string, e as queue.Entry) {
    def n as int init $s.queues[$jobId].size;
    if ($n < len($s.queues[$jobId].heap)) {
        $s.queues[$jobId].heap[$n] = $e;
    } else {
        $s.queues[$jobId].heap[] = $e;
    }
    $s.queues[$jobId].size = $n + 1;
    def i as int init $n;
    while ($i > 0) {
        def parent as int init ($i - 1) // 2;
        if (not queue.before($s.queues[$jobId].heap[$i], $s.queues[$jobId].heap[$parent])) {
            return $s;
        }
        $s = heapSwap($s, $jobId, $i, $parent);
        $i = $parent;
    }
    return $s;
}

func heapPop(s as State, jobId as string) {
    def n as int init $s.queues[$jobId].size - 1;
    $s.queues[$jobId].size = $n;
    $s.queues[$jobId].heap[0] = $s.queues[$jobId].heap[$n];
    def i as int init 0;
    while (true) {
        def best as int init $i;
        def left as int init 2 * $i + 1;
        if ($left < $n and
            queue.before($s.queues[$jobId].heap[$left], $s.queues[$jobId].heap[$best])) {
            $best = $left;
        }
        if ($left + 1 < $n and
            queue.before($s.queues[$jobId].heap[$left + 1], $s.queues[$jobId].heap[$best])) {
            $best = $left + 1;
        }
        if ($best == $i) {
            return $s;
        }
        $s = heapSwap($s, $jobId, $i, $best);
        $i = $best;
    }
}

func heapSwap(s as State, jobId as string, a as int, b as int) {
    def t as queue.Entry init $s.queues[$jobId].heap[$a];
    $s.queues[$jobId].heap[$a] = $s.queues[$jobId].heap[$b];
    $s.queues[$jobId].heap[$b] = $t;
    return $s;
}

# Take a task out of its job's queue: a pop when it is the head (the usual case,
# after `pick`), else a rebuild.
func unqueue(s as State, jobId as string, taskId as string) {
    # Read through the state, not a local copy: a copy of the queue costs O(n).
    if (queue.size($s.queues[$jobId]) > 0 and
        queue.peek($s.queues[$jobId]).taskId == $taskId) {
        $s = heapPop($s, $jobId);
    } else {
        $s.queues[$jobId] = queue.removeTasks($s.queues[$jobId], {$taskId: true});
    }
    return $s;
}

# Drop an open task from every count and from its queue or leaseholder.
func closeTask(s as State, taskId as string) {
    def t as Task init $s.tasks[$taskId];
    if ($t.status == TaskStatus.Leased) {
        $s.jobs[$t.jobId].leased = $s.jobs[$t.jobId].leased - 1;
        $s = releaseLease($s, $taskId);
    } else {
        $s = unqueue($s, $t.jobId, $taskId);
        $s.jobs[$t.jobId].queued = $s.jobs[$t.jobId].queued - 1;
    }
    $s = markClosed($s, $taskId);
    return $s;
}

# A leased task leaves its slot (call while the task still names its holder).
func releaseLease(s as State, taskId as string) {
    def nodeId as string init $s.tasks[$taskId].nodeId;
    def key as string init slotKey($nodeId, $s.tasks[$taskId].slot);
    if (maps.has($s.slotLeases, $key) and $s.slotLeases[$key] == $taskId) {
        $s.slotLeases[$key] = "";
    }
    if (maps.has($s.nodes, $nodeId)) {
        $s.nodes[$nodeId].leased = $s.nodes[$nodeId].leased - 1;
        $s = settleDrain($s, $nodeId);
    }
    return $s;
}

# A draining node holding nothing has left.
func settleDrain(s as State, nodeId as string) {
    if ($s.nodes[$nodeId].status == NodeStatus.Draining and $s.nodes[$nodeId].leased == 0) {
        $s.nodes[$nodeId].status = NodeStatus.Gone;
    }
    return $s;
}

# A leased task's lease ended without a result: back to the queue, or the job fails.
func retry(s as State, taskId as string, reason as string, now as int) {
    def t as Task init $s.tasks[$taskId];
    $s.jobs[$t.jobId].leased = $s.jobs[$t.jobId].leased - 1;
    $s = releaseLease($s, $taskId);
    if ($t.attempts >= $s.limits.maxAttempts) {
        $s = markClosed($s, $taskId);
        $s = failJob(
            $s,
            $t.jobId,
            "task " + $taskId + " failed " + convert.toString($t.attempts) +
                " times, last: " + $reason,
            $now);
        return $s;
    }
    $s.tasks[$taskId].status = TaskStatus.Queued;
    $s.tasks[$taskId].nodeId = "";
    $s.tasks[$taskId].slot = 0;
    $s.tasks[$taskId].deadlineMs = 0;
    def e as queue.Entry init entryFor($s.tasks[$taskId]);
    $s = heapPush($s, $t.jobId, $e);
    $s.jobs[$t.jobId].queued = $s.jobs[$t.jobId].queued + 1;
    $s.retries = $s.retries + 1;
    return $s;
}

func nodeGone(s as State, nodeId as string, reason as string, now as int) {
    $s.nodes[$nodeId].status = NodeStatus.Gone;
    for (def id in heldTasks($s, $nodeId)) {
        if (isOpenTask($s, $id)) {
            $s = retry($s, $id, $reason, $now);
        }
    }
    return $s;
}

# Remove every open task of a job: queued ones from the queue, leased ones from
# their holders (a result that comes later is ignored).
func dropTasks(s as State, jobId as string) {
    $s.queues[$jobId] = queue.empty();
    def mine as list of string;
    for (def id in $s.tasks) {
        if ($s.tasks[$id].jobId == $jobId and $s.tasks[$id].status != TaskStatus.Closed) {
            $mine[] = $id;
        }
    }
    for (def id in $mine) {
        if ($s.tasks[$id].status == TaskStatus.Leased) {
            $s = releaseLease($s, $id);
        }
        $s = markClosed($s, $id);
    }
    $s.jobs[$jobId].queued = 0;
    $s.jobs[$jobId].leased = 0;
    return $s;
}

func failJob(s as State, jobId as string, reason as string, now as int) {
    $s = dropTasks($s, $jobId);
    $s = retire($s, $jobId);
    $s.jobs[$jobId].status = JobStatus.Failed;
    $s.jobs[$jobId].error = $reason;
    $s.jobs[$jobId].finishedMs = $now;
    return $s;
}

func finishIfDone(s as State, jobId as string, now as int) {
    if (not isOpen($s.jobs[$jobId]) or not $s.jobs[$jobId].planDone or
        $s.jobs[$jobId].done != $s.jobs[$jobId].planned) {
        return $s;
    }
    def r as json.Value;
    def problem as string init "";
    try {
        $r = kind.finish($s.kinds[$s.jobs[$jobId].kind], $s.jobs[$jobId].acc);
    } catch (e) {
        if ($e.kind == "cancelled") {
            throw $e;
        }
        $problem = $e.kind + ": " + $e.message;
    }
    if ($problem != "") {
        $s = failJob($s, $jobId, "finish failed: " + $problem, $now);
        return $s;
    }
    $s = retire($s, $jobId);
    $s.jobs[$jobId].result = $r;
    $s.jobs[$jobId].status = JobStatus.Finished;
    $s.jobs[$jobId].finishedMs = $now;
    return $s;
}

# Fold one leaseholder's result into the kind's measurements (units and times range-
# checked by the caller, all >= 0). The moving average weighs the newest sample 30 %,
# so task size follows a change in worker speed within a few tasks without jumping on
# one outlier. The totals stop at STAT_CAP instead of overflowing.
func measure(s as State, kindName as string, units as int, computeMs as int, overheadMs as int) {
    def st as KindStats init $s.stats[$kindName];
    def sample as float init convert.toFloat($units) / convert.toFloat(math.max(1, $computeMs));
    if ($st.tasks == 0) {
        $st.unitsPerMs = $sample;
    } else {
        $st.unitsPerMs = 0.7 * $st.unitsPerMs + 0.3 * $sample;
    }
    $st.tasks = capped($st.tasks, 1);
    $st.units = capped($st.units, $units);
    $st.largest = math.max($st.largest, $units);
    $st.computeMs = capped($st.computeMs, $computeMs);
    $st.overheadMs = capped($st.overheadMs, $overheadMs);
    $s.stats[$kindName] = $st;
    return $s;
}

# a + b for 0 <= a <= STAT_CAP and 0 <= b, at most STAT_CAP.
func capped(a as int, b as int) {
    if ($b >= STAT_CAP - $a) {
        return STAT_CAP;
    }
    return $a + $b;
}
