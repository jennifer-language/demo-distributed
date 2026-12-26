# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0

/**
 * A priority queue of task ids: a binary heap, pure, no I/O.
 *
 * **Order.** Higher priority first; within a priority, the earlier job first; within
 * a job, the earlier task first. So jobs of equal priority are served in submission
 * order and each job's tasks in planning order.
 *
 * **Aging.** With aging on, a waiting task gains one priority level per `agingMs`
 * milliseconds waited, so low-priority work cannot starve forever. Every task ages
 * at the same rate, so comparing two of them never depends on the current time:
 *
 *     priority1 + (now - enqueued1) / agingMs  >  priority2 + (now - enqueued2) / agingMs
 *     <=>  priority1 * agingMs - enqueued1     >  priority2 * agingMs - enqueued2
 *
 * That difference is the entry's `key`, fixed when it is pushed, and the heap never
 * needs re-sorting as time passes. With aging off the key is the priority itself.
 *
 * Update with the returned value, inside a function: `$q = queue.push($q, $e);`, which
 * updates in place (lint's L205 is silenced on `push` for that reason). A queue held
 * inside a larger value (the scheduler's, in a map) is copied whenever it is handed
 * to a function, so `state` runs push and pop on it in place itself; the order is
 * `before` either way.
 * @module queue
 * @author mplx <mplx@jennifer-lang.dev>
 * @license LGPL-3.0-only
 */

use maps;

/**
 * One queued task.
 * @field taskId {string} the task
 * @field key {int} the ordering key, higher first (see the module description)
 * @field jobSeq {int} the job's submission number, lower first
 * @field index {int} the task's planning index within its job, lower first
 */
export def struct Entry {
    taskId as string,
    key as int,
    jobSeq as int,
    index as int
};

/**
 * A queue. Build with `empty()`.
 * @field heap {list of Entry} the heap in its first `size` elements, best at index 0;
 *     elements past `size` are left over from pops and mean nothing
 * @field size {int} how many entries are queued
 */
export def struct Queue {
    heap as list of Entry,
    size as int
};

/**
 * An empty queue.
 * @return {Queue} the queue
 */
export func empty() as Queue {
    def none as list of Entry;
    return Queue{heap: $none, size: 0};
}

/**
 * An entry, with its key computed from priority, aging and the time it was queued.
 * @param taskId {string} the task
 * @param priority {int} the job's priority, higher first
 * @param jobSeq {int} the job's submission number
 * @param index {int} the task's planning index
 * @param enqueuedMs {int} when the task was first queued, milliseconds
 * @param agingMs {int} milliseconds per priority level gained by waiting; 0 is no aging
 * @return {Entry} the entry
 */
export func entry(
    taskId as string,
    priority as int,
    jobSeq as int,
    index as int,
    enqueuedMs as int,
    agingMs as int) as Entry {
    def key as int init $priority;
    if ($agingMs > 0) {
        $key = $priority * $agingMs - $enqueuedMs;
    }
    return Entry{taskId: $taskId, key: $key, jobSeq: $jobSeq, index: $index};
}

/**
 * Whether `a` is served before `b`.
 * @param a {Entry} one entry
 * @param b {Entry} another
 * @return {bool} true when `a` comes first
 */
export func before(a as Entry, b as Entry) as bool {
    if ($a.key != $b.key) {
        return $a.key > $b.key;
    }
    if ($a.jobSeq != $b.jobSeq) {
        return $a.jobSeq < $b.jobSeq;
    }
    return $a.index < $b.index;
}

/**
 * The number of queued entries.
 * @param q {Queue} the queue
 * @return {int} the size
 */
export func size(q as Queue) as int {
    return $q.size;
}

/**
 * The entry served next, without removing it.
 * @param q {Queue} a non-empty queue
 * @return {Entry} the best entry
 * @throws {Error} kind "queue" when the queue is empty
 */
export func peek(q as Queue) as Entry {
    if ($q.size == 0) {
        throw Error{kind: "queue", message: "queue: peek on an empty queue"};
    }
    return $q.heap[0];
}

/**
 * Add an entry.
 * @param q {Queue} the queue
 * @param e {Entry} the entry
 * @return {Queue} the updated queue
 */
export func push(q as Queue, e as Entry) as Queue { # lint-disable: L205
    if ($q.size < len($q.heap)) {
        $q.heap[$q.size] = $e;
    } else {
        $q.heap[] = $e;
    }
    $q.size = $q.size + 1;
    def i as int init $q.size - 1;
    while ($i > 0) {
        def parent as int init ($i - 1) // 2;
        if (not before($q.heap[$i], $q.heap[$parent])) {
            break;
        }
        def t as Entry init $q.heap[$i];
        $q.heap[$i] = $q.heap[$parent];
        $q.heap[$parent] = $t;
        $i = $parent;
    }
    return $q;
}

/**
 * Remove the entry served next (`peek` reads it first).
 * @param q {Queue} a non-empty queue
 * @return {Queue} the updated queue
 * @throws {Error} kind "queue" when the queue is empty
 */
export func pop(q as Queue) as Queue {
    if ($q.size == 0) {
        throw Error{kind: "queue", message: "queue: pop on an empty queue"};
    }
    $q.size = $q.size - 1;
    $q.heap[0] = $q.heap[$q.size];
    $q = siftDown($q, 0);
    return $q;
}

/**
 * Remove the entries of the given tasks, wherever they are. O(n): for cancelling a
 * job or taking back a task that was answered while queued, not for serving.
 * @param q {Queue} the queue
 * @param taskIds {map of string to bool} the tasks to remove
 * @return {Queue} the updated queue
 */
export func removeTasks(q as Queue, taskIds as map of string to bool) as Queue {
    def kept as list of Entry;
    for (def e in $q.heap[..$q.size]) {
        if (not maps.has($taskIds, $e.taskId)) {
            $kept[] = $e;
        }
    }
    def out as Queue init heapify($kept);
    return $out;
}

/**
 * Remove every entry of one job. O(n).
 * @param q {Queue} the queue
 * @param jobSeq {int} the job's submission number
 * @return {Queue} the updated queue
 */
export func removeJob(q as Queue, jobSeq as int) as Queue {
    def kept as list of Entry;
    for (def e in $q.heap[..$q.size]) {
        if ($e.jobSeq != $jobSeq) {
            $kept[] = $e;
        }
    }
    def out as Queue init heapify($kept);
    return $out;
}

/**
 * The entries in serving order, for display and tests. O(n log n); the queue is
 * unchanged.
 * @param q {Queue} the queue
 * @return {list of Entry} best first
 */
export func ordered(q as Queue) as list of Entry {
    def out as list of Entry;
    def rest as Queue init $q;
    while ($rest.size > 0) {
        $out[] = $rest.heap[0];
        $rest = pop($rest);
    }
    return $out;
}

# --- heap internals -------------------------------------------------------------

func heapify(entries as list of Entry) {
    def q as Queue init Queue{heap: $entries, size: len($entries)};
    def i as int init len($entries) // 2 - 1;
    while ($i >= 0) {
        $q = siftDown($q, $i);
        $i = $i - 1;
    }
    return $q;
}

func siftDown(q as Queue, start as int) {
    def n as int init $q.size;
    def i as int init $start;
    while (true) {
        def best as int init $i;
        def left as int init 2 * $i + 1;
        def right as int init $left + 1;
        if ($left < $n and before($q.heap[$left], $q.heap[$best])) {
            $best = $left;
        }
        if ($right < $n and before($q.heap[$right], $q.heap[$best])) {
            $best = $right;
        }
        if ($best == $i) {
            return $q;
        }
        def t as Entry init $q.heap[$i];
        $q.heap[$i] = $q.heap[$best];
        $q.heap[$best] = $t;
        $i = $best;
    }
}
