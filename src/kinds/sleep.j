# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * The `sleep` kind: tasks that do nothing for a set time. A workload with a known,
 * steady duration, for trying out the cluster: how many slots are busy, what happens
 * when a worker is paused, drained or killed, how priorities share the slots.
 *
 * **Options** (`distributed submit sleep -o seconds=5 -o tasks=20`):
 *
 *     seconds  how long each task sleeps (default 1)
 *     ms       the same in milliseconds, for finer steps; not with seconds
 *     tasks    how many tasks; 0 is endless (default 10)
 *
 * Every task takes the time asked, however fast the worker is, so the master's
 * measured task size does not apply: `plan` ignores its budget. A task reports the
 * milliseconds it slept as its units. The result counts the tasks and the time slept.
 * @module sleep
 * @author mplx <mplx@jennifer-lang.dev>
 * @license LGPL-3.0-only
 */

use json;
use time;

import "../kind.j" as kind;

/**
 * The longest a task may sleep: one hour.
 */
export def const MAX_MS as int init 3_600_000;

# The most tasks one plan call hands out.
def const BATCH as int init 8;

/**
 * The kind, for registering.
 * @return {kind.Kind} the `sleep` kind
 */
export func define() as kind.Kind {
    return kind.Kind{
        name: "sleep",
        version: "1.0.0",
        options: ["seconds", "ms", "tasks"],
        files: [],
        begin: begin,
        plan: plan,
        work: work,
        merge: merge,
        finish: finish,
        progress: progress
    };
}

func begin(spec as json.Value) {
    if (kind.hasOption($spec, "seconds") and kind.hasOption($spec, "ms")) {
        throw Error{kind: "value", message: "sleep: give seconds or ms, not both"};
    }
    # Range-check seconds before multiplying: a huge value must be "value", not an
    # overflow.
    def seconds as int init kind.optionInt($spec, "seconds", 1);
    if ($seconds < 0 or $seconds > MAX_MS // 1000) {
        throw Error{kind: "value", message: "sleep: a task sleeps 0 to {MAX_MS} ms"};
    }
    def ms as int init kind.optionInt($spec, "ms", $seconds * 1000);
    def tasks as int init kind.optionInt($spec, "tasks", 10);
    if ($ms < 0 or $ms > MAX_MS) {
        throw Error{kind: "value", message: "sleep: a task sleeps 0 to {MAX_MS} ms"};
    }
    if ($tasks < 0) {
        throw Error{kind: "value", message: "sleep: tasks must not be negative (0 is endless)"};
    }
    return kind.Begun{
        acc: json.map({"tasks": $tasks, "done": 0, "sleptMs": 0}),
        cursor: json.map({"next": 0, "tasks": $tasks, "ms": $ms})
    };
}

func plan(spec as json.Value, cursor as json.Value, units as int) {
    def next as int init json.asInt($cursor, "/next");
    def tasks as int init json.asInt($cursor, "/tasks");
    def ms as int init json.asInt($cursor, "/ms");
    def payloads as list of json.Value;
    while (len($payloads) < BATCH and ($tasks == 0 or $next < $tasks)) {
        $payloads[] = json.map({"ms": $ms});
        $next = $next + 1;
    }
    return kind.Batch{
        payloads: $payloads,
        cursor: json.map({"next": $next, "tasks": $tasks, "ms": $ms}),
        done: $tasks > 0 and $next >= $tasks
    };
}

func work(payload as json.Value) {
    def ms as int init json.asInt($payload, "/ms");
    time.sleep(time.fromMilliseconds($ms));
    return kind.Output{result: json.map({"ms": $ms}), units: $ms};
}

func merge(acc as json.Value, index as int, result as json.Value) {
    def next as json.Value init json.set($acc, "/done", json.asInt($acc, "/done") + 1);
    $next = json.set($next, "/sleptMs", json.asInt($acc, "/sleptMs") + json.asInt($result, "/ms"));
    return kind.Merged{acc: $next, emit: ""};
}

func finish(acc as json.Value) {
    return json.map({"tasks": json.asInt($acc, "/done"), "sleptMs": json.asInt($acc, "/sleptMs")});
}

func progress(acc as json.Value) {
    def done as int init json.asInt($acc, "/done");
    def tasks as int init json.asInt($acc, "/tasks");
    def seconds as int init json.asInt($acc, "/sleptMs") // 1000;
    if ($tasks == 0) {
        return "{$done} tasks, {$seconds} s slept, endless";
    }
    return "{$done} of {$tasks} tasks, {$seconds} s slept";
}
