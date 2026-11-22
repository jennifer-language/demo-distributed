# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.28.0

/**
 * Job kinds: the code a user writes to put a computation on the cluster.
 *
 * A kind is a `Kind` struct of six functions. The master calls four of them, the
 * worker one, and both know the kind by its name and version:
 *
 *     begin(spec)                  -> Begun{acc, cursor}   master: a job arrives
 *     plan(spec, cursor, units)    -> Batch{payloads, cursor, done}
 *                                                          master: more tasks, please
 *     work(payload)                -> Output{result, units} worker: run one task
 *     merge(acc, index, result)    -> Merged{acc, emit}     master: fold one result in
 *     finish(acc)                  -> json.Value            master: the job's result
 *     progress(acc)                -> string                master: one line for the UI
 *
 * **Planning is lazy.** `plan` is called again and again, each time with the cursor
 * it returned before, and hands out a few tasks at a time; `done: true` ends it. A
 * kind that never says `done` describes an endless job. `units` is a size budget
 * for each task in the kind's own unit (lines, digits, numbers), measured by the
 * master from earlier tasks so that one task takes about the target duration; it is
 * 0 until there is a measurement, and the kind then picks its own default.
 *
 * **Results arrive in any order.** `merge` gets the task's `index` (its position in
 * planning order, from 0) and must reach the same final accumulator whatever the
 * order. `emit` is text the master appends to the job's output file; a kind with
 * nothing to stream returns "".
 *
 * Specs, cursors, payloads, results and accumulators are `json.Value`: that is what
 * crosses the network and what the master persists. A spec is an object of
 * options; read them with `optionString` and `optionInt`, which also accept the
 * strings the command line sends.
 *
 * `work` runs on a worker and should be pure. The master-side functions may read
 * files the spec names (a job's input), but never write: the master owns the job's
 * output through `emit`.
 *
 * The functions here wrap each call, so a kind returning the wrong shape fails with
 * a clear `"kind"` error instead of somewhere deep in the scheduler.
 * @module kind
 * @author mplx <jennifer@mplx.dev>
 * @license LGPL-3.0-only
 */

use json;
use maps;
use strings;
use convert;

import "semver.j";

/**
 * The most tasks one `plan` call may return.
 */
export def const MAX_BATCH as int init 1000;

/**
 * The longest kind name.
 */
export def const MAX_NAME as int init 32;

/**
 * What `begin` returns: the empty accumulator and the first cursor.
 * @field acc {json.Value} the accumulator `merge` starts from
 * @field cursor {json.Value} handed to the first `plan` call
 */
export def struct Begun {
    acc as json.Value,
    cursor as json.Value
};

/**
 * What `plan` returns: the next tasks' payloads, the cursor for the next call, and
 * whether planning is over.
 * @field payloads {list of json.Value} one payload per new task, at most `MAX_BATCH`
 * @field cursor {json.Value} passed to the next `plan` call
 * @field done {bool} true when this job has no more tasks
 */
export def struct Batch {
    payloads as list of json.Value,
    cursor as json.Value,
    done as bool
};

/**
 * What `work` returns.
 * @field result {json.Value} the task's result, sent to the master
 * @field units {int} how much work this was, in the kind's unit; sizes later tasks
 */
export def struct Output {
    result as json.Value,
    units as int
};

/**
 * What `merge` returns.
 * @field acc {json.Value} the new accumulator
 * @field emit {string} text to append to the job's output file, "" for none
 */
export def struct Merged {
    acc as json.Value,
    emit as string
};

/**
 * What `runLocal` returns.
 * @field result {json.Value} what `finish` returned
 * @field output {string} the text the merges emitted, in order
 * @field tasks {int} how many tasks ran
 */
export def struct LocalRun {
    result as json.Value,
    output as string,
    tasks as int
};

/**
 * A job kind. See the module description for each function's contract.
 * @field name {string} the kind's name, which is also its queue's name
 * @field version {string} SemVer; master and worker must agree on it exactly
 * @field begin {func} `func(spec as json.Value)` returning `Begun`
 * @field plan {func} `func(spec as json.Value, cursor as json.Value, units as int)`,
 *     returning `Batch`
 * @field work {func} `func(payload as json.Value)` returning `Output`
 * @field merge {func} `func(acc as json.Value, index as int, result as json.Value)`,
 *     returning `Merged`
 * @field finish {func} `func(acc as json.Value)` returning `json.Value`
 * @field progress {func} `func(acc as json.Value)` returning `string`
 */
export def struct Kind {
    name as string,
    version as string,
    begin as func,
    plan as func,
    work as func,
    merge as func,
    finish as func,
    progress as func
};

# --- names and registries -------------------------------------------------------

/**
 * Whether `s` is a valid kind (and queue) name: a lowercase letter, then lowercase
 * letters or digits, at most `MAX_NAME` characters.
 * @param s {string} the candidate
 * @return {bool} true when valid
 */
export func isName(s as string) {
    if ($s == "" or len($s) > MAX_NAME) {
        return false;
    }
    if (strings.trimSet($s[..1], "abcdefghijklmnopqrstuvwxyz") != "") {
        return false;
    }
    return strings.trimSet($s, "abcdefghijklmnopqrstuvwxyz0123456789") == "";
}

/**
 * A kind's reference, `name@version`: what a worker advertises and the master
 * matches exactly.
 * @param k {Kind} the kind
 * @return {string} the reference
 */
export func ref(k as Kind) {
    return $k.name + "@" + $k.version;
}

/**
 * The name part of a `name@version` reference.
 * @param r {string} the reference
 * @return {string} the name
 * @throws {Error} kind "kind" when `r` is not a reference
 */
export func refName(r as string) {
    def at as int init strings.indexOf($r, "@");
    if ($at < 1 or not isName($r[..$at]) or not semver.isValid($r[$at + 1..])) {
        fail("\"" + $r + "\" is not a name@version reference");
    }
    return $r[..$at];
}

/**
 * Check a kind's name, version and functions.
 * @param k {Kind} the kind
 * @return {Kind} the same kind
 * @throws {Error} kind "kind" naming the first problem
 */
export func validate(k as Kind) {
    if (not isName($k.name)) {
        fail("kind name \"" + $k.name +
            "\" must be a lowercase letter, then lowercase letters or digits");
    }
    if (not semver.isValid($k.version)) {
        fail("kind " + $k.name + ": version \"" + $k.version + "\" is not SemVer");
    }
    if ($k.begin == null or $k.plan == null or $k.work == null or $k.merge == null or
        $k.finish == null or $k.progress == null) {
        fail("kind " + $k.name + ": every function must be set");
    }
    return $k;
}

/**
 * Validate kinds and index them by name.
 * @param kinds {list of Kind} the kinds
 * @return {map of string to Kind} the kinds by name
 * @throws {Error} kind "kind" for an invalid kind or a name given twice
 */
export func registry(kinds as list of Kind) {
    def out as map of string to Kind;
    for (def k in $kinds) {
        validate($k);
        if (maps.has($out, $k.name)) {
            fail("kind " + $k.name + " is registered twice");
        }
        $out[$k.name] = $k;
    }
    return $out;
}

# --- calling a kind -------------------------------------------------------------

/**
 * Start a job: the kind's `begin`.
 * @param k {Kind} the kind
 * @param spec {json.Value} the job's input
 * @return {Begun} the first accumulator and cursor
 */
export func begin(k as Kind, spec as json.Value) {
    def b as Begun init $k.begin($spec);
    return $b;
}

/**
 * Plan more tasks: the kind's `plan`, with the batch checked.
 * @param k {Kind} the kind
 * @param spec {json.Value} the job's input
 * @param cursor {json.Value} the cursor from the previous call (or `begin`)
 * @param units {int} size budget per task, 0 for the kind's default
 * @return {Batch} the batch
 * @throws {Error} kind "kind" for a negative budget; "limit" for more than `MAX_BATCH` tasks
 */
export func plan(k as Kind, spec as json.Value, cursor as json.Value, units as int) {
    if ($units < 0) {
        fail("kind " + $k.name + ": negative unit budget " + num($units));
    }
    def b as Batch init $k.plan($spec, $cursor, $units);
    if (len($b.payloads) > MAX_BATCH) {
        throw Error{
            kind: "limit",
            message: "kind " + $k.name + ": plan returned " + num(len($b.payloads)) +
                " tasks, more than " + num(MAX_BATCH)
        };
    }
    return $b;
}

/**
 * Run one task: the kind's `work`.
 * @param k {Kind} the kind
 * @param payload {json.Value} the task's payload
 * @return {Output} the result and its size in units
 * @throws {Error} kind "kind" for negative units
 */
export func work(k as Kind, payload as json.Value) {
    def o as Output init $k.work($payload);
    if ($o.units < 0) {
        fail("kind " + $k.name + ": work reported negative units");
    }
    return $o;
}

/**
 * Fold one result into the accumulator: the kind's `merge`.
 * @param k {Kind} the kind
 * @param acc {json.Value} the accumulator so far
 * @param index {int} the task's planning index
 * @param result {json.Value} the task's result
 * @return {Merged} the new accumulator and any output text
 */
export func merge(k as Kind, acc as json.Value, index as int, result as json.Value) {
    def m as Merged init $k.merge($acc, $index, $result);
    return $m;
}

/**
 * The job's final result: the kind's `finish`.
 * @param k {Kind} the kind
 * @param acc {json.Value} the final accumulator
 * @return {json.Value} the result
 */
export func finish(k as Kind, acc as json.Value) {
    def r as json.Value init $k.finish($acc);
    return $r;
}

/**
 * A one-line progress note: the kind's `progress`.
 * @param k {Kind} the kind
 * @param acc {json.Value} the accumulator so far
 * @return {string} the note
 */
export func progress(k as Kind, acc as json.Value) {
    def s as string init $k.progress($acc);
    return $s;
}

/**
 * Run a whole job in this process: plan, work and merge every task in order, then
 * finish. The reference a distributed run must match, and a quick way to try a
 * kind. An endless kind needs `maxTasks`.
 * @param k {Kind} the kind
 * @param spec {json.Value} the job's input
 * @param units {int} size budget per task, 0 for the kind's default
 * @param maxTasks {int} stop planning after this many tasks, 0 for no limit
 * @return {LocalRun} what `finish` returned, the output text and the task count
 * @example
 * def run as kind.LocalRun init kind.runLocal(pi.define(), json.map({"digits": 96}), 0, 0);
 */
export func runLocal(k as Kind, spec as json.Value, units as int, maxTasks as int) {
    def b as Begun init begin($k, $spec);
    def acc as json.Value init $b.acc;
    def cursor as json.Value init $b.cursor;
    def output as list of string;
    def index as int init 0;
    def planning as bool init true;
    while ($planning) {
        def batch as Batch init plan($k, $spec, $cursor, $units);
        $cursor = $batch.cursor;
        for (def payload in $batch.payloads) {
            if ($maxTasks > 0 and $index >= $maxTasks) {
                break;
            }
            def out as Output init work($k, $payload);
            def m as Merged init merge($k, $acc, $index, $out.result);
            $acc = $m.acc;
            if ($m.emit != "") {
                $output[] = $m.emit;
            }
            $index = $index + 1;
        }
        if ($batch.done or ($maxTasks > 0 and $index >= $maxTasks)) {
            $planning = false;
        } elseif (len($batch.payloads) == 0) {
            fail("kind " + $k.name + ": plan returned no tasks and is not done");
        }
    }
    return LocalRun{result: finish($k, $acc), output: strings.join($output, ""), tasks: $index};
}

# --- options --------------------------------------------------------------------

/**
 * A string option from a job spec. A spec is a JSON object (or null for "no
 * options"); options given on the command line arrive as strings.
 * @param spec {json.Value} the spec
 * @param name {string} the option
 * @param deflt {string} the value when the option is absent
 * @return {string} the value
 * @throws {Error} kind "value" when the spec is not an object or the option not a string
 */
export func optionString(spec as json.Value, name as string, deflt as string) {
    if (not hasOption($spec, $name)) {
        return $deflt;
    }
    def ptr as string init "/" + pointerToken($name);
    if (json.typeOf($spec, $ptr) != "string") {
        throw Error{kind: "value", message: "option " + $name + " must be a string"};
    }
    return json.asString($spec, $ptr);
}

/**
 * An integer option from a job spec: a JSON integer, or a string of decimal digits
 * with an optional leading `-` (how the command line passes it).
 * @param spec {json.Value} the spec
 * @param name {string} the option
 * @param deflt {int} the value when the option is absent
 * @return {int} the value
 * @throws {Error} kind "value" when the spec is not an object or the option not an integer
 */
export func optionInt(spec as json.Value, name as string, deflt as int) {
    if (not hasOption($spec, $name)) {
        return $deflt;
    }
    def ptr as string init "/" + pointerToken($name);
    def t as string init json.typeOf($spec, $ptr);
    if ($t == "int") {
        return json.asInt($spec, $ptr);
    }
    if ($t == "string") {
        def text as string init json.asString($spec, $ptr);
        def digits as string init $text;
        if (strings.startsWith($digits, "-")) {
            $digits = $digits[1..];
        }
        if ($digits != "" and len($digits) <= 18 and strings.trimSet($digits, "0123456789") == "") {
            return toInt($text);
        }
    }
    throw Error{kind: "value", message: "option " + $name + " must be an integer"};
}

/**
 * A key as one JSON Pointer reference token: `~` as `~0`, `/` as `~1`.
 * @param key {string} the key
 * @return {string} the token
 */
export func pointerToken(key as string) {
    return strings.replace(strings.replace($key, "~", "~0"), "/", "~1");
}

# --- helpers --------------------------------------------------------------------

func fail(msg as string) {
    throw Error{kind: "kind", message: $msg};
}

func hasOption(spec as json.Value, name as string) {
    def t as string init json.typeOf($spec);
    if ($t == "null") {
        return false;
    }
    if ($t != "map") {
        throw Error{kind: "value", message: "a job spec must be an object of options"};
    }
    return json.has($spec, "/" + pointerToken($name));
}

func toInt(text as string) {
    return convert.toInt($text);
}

func num(n as int) {
    return "{$n}";
}
