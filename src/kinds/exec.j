# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.28.0
# pragma-jennifer-capability: exec

/**
 * The `exec` kind: run a script or program, once per task, on the workers.
 *
 * **Where programs come from.** A worker runs only programs in the directory it was
 * started with (`worker --exec-dir DIR`, which sets `EXEC_DIR_ENV` for the worker
 * process); a worker without one does not serve `exec`. A job names the program by
 * its file name alone (`-o script=render.sh`): letters, digits, `.`, `_`, `-`,
 * starting with a letter or digit, so a job can never reach outside that directory.
 * Whoever runs the worker decides what may run on it.
 *
 * **Options** (`distributed submit exec -o script=job.sh -o tasks=8`):
 *
 *     script   the program's file name in the workers' exec directory (required)
 *     tasks    how many times to run it; 0 is endless (default 1)
 *     args     extra arguments, separated by spaces (default none)
 *     timeout  seconds a run may take before it is stopped; 0 is no limit (default 0)
 *
 * Each task runs `script INDEX COUNT [ARGS...]`: its task index from 0, and the job's
 * task count (0 when endless), so a script can pick its share of some work. No
 * standard input. A run that exits with a status other than 0, or times out, fails
 * the task (the end of its stderr is in the error); the master tries a failed task
 * again, up to three times. Each task's standard output, its first `MAX_OUTPUT`
 * bytes, goes to the job's output file, in task order. Tasks are fixed-size: the
 * master's size budget does not apply; a task reports its run time in milliseconds
 * as its units.
 * @module exec
 * @author mplx <jennifer@mplx.dev>
 * @license LGPL-3.0-only
 */

use fs;
use os;
use json;
use maps;
use math;
use path;
use time;
use convert;
use strings;
use encoding;

import "../kind.j" as kind;

/**
 * The environment variable holding a worker's exec directory.
 */
export def const EXEC_DIR_ENV as string init "DISTRIBUTED_EXEC_DIR";

/**
 * The most bytes of a run's standard output kept for the job's output.
 */
export def const MAX_OUTPUT as int init 1_048_576;

/**
 * The longest timeout a job may set, in seconds: a day.
 */
export def const MAX_TIMEOUT_S as int init 86400;

# Bytes of stderr quoted in a failure.
def const ERROR_TAIL as int init 400;

# The most tasks one plan call hands out.
def const BATCH as int init 8;

def const NAME_START as string init "abcdefghijklmnopqrstuvwxyz" +
    "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";

/**
 * The kind, for registering.
 * @return {kind.Kind} the `exec` kind
 */
export func define() {
    return kind.Kind{
        name: "exec",
        version: "1.0.0",
        begin: begin,
        plan: plan,
        work: work,
        merge: merge,
        finish: finish,
        progress: progress
    };
}

/**
 * Whether `name` may name a program in the exec directory: a plain file name of
 * letters, digits, `.`, `_` and `-`, starting with a letter or digit, at most 255
 * characters. No `/`, so nothing outside the directory; no leading dot, so no `..`.
 * @param name {string} the candidate
 * @return {bool} true when allowed
 */
export func isScriptName(name as string) {
    if ($name == "" or len($name) > 255) {
        return false;
    }
    if (strings.trimSet($name[..1], NAME_START) != "") {
        return false;
    }
    return strings.trimSet($name, NAME_START + "._-") == "";
}

/**
 * The exec directory of this process: `EXEC_DIR_ENV`, or "" when it has none.
 * @return {string} the directory, or ""
 */
export func execDir() {
    if (not os.hasEnv(EXEC_DIR_ENV)) {
        return "";
    }
    return os.getEnv(EXEC_DIR_ENV);
}

# --- the kind's functions -------------------------------------------------------

func begin(spec as json.Value) {
    def script as string init kind.optionString($spec, "script", "");
    if (not isScriptName($script)) {
        throw Error{
            kind: "value",
            message: "exec: option script must be a file name in the workers' exec directory " +
                "(letters, digits, . _ -; no path)"
        };
    }
    def tasks as int init kind.optionInt($spec, "tasks", 1);
    def timeout as int init kind.optionInt($spec, "timeout", 0);
    if ($tasks < 0) {
        throw Error{kind: "value", message: "exec: tasks must not be negative (0 is endless)"};
    }
    if ($timeout < 0 or $timeout > MAX_TIMEOUT_S) {
        throw Error{kind: "value", message: "exec: timeout is 0 (none) to {MAX_TIMEOUT_S} seconds"};
    }
    def cursor as json.Value init json.map({
        "next": 0,
        "tasks": $tasks,
        "timeoutMs": $timeout * 1000
    });
    $cursor = json.set($cursor, "/script", $script);
    $cursor = json.set(
        $cursor,
        "/args",
        json.list(splitArgs(kind.optionString($spec, "args", ""))));
    def acc as json.Value init json.map({"tasks": $tasks, "done": 0, "next": 0, "ms": 0});
    $acc = json.set($acc, "/pending", json.map());
    return kind.Begun{acc: $acc, cursor: $cursor};
}

func plan(spec as json.Value, cursor as json.Value, units as int) {
    def next as int init json.asInt($cursor, "/next");
    def tasks as int init json.asInt($cursor, "/tasks");
    def payloads as list of json.Value;
    while (len($payloads) < BATCH and ($tasks == 0 or $next < $tasks)) {
        def p as json.Value init json.map({
            "index": $next,
            "count": $tasks,
            "timeoutMs": json.asInt($cursor, "/timeoutMs")
        });
        $p = json.set($p, "/script", json.asString($cursor, "/script"));
        $p = json.set($p, "/args", json.get($cursor, "/args"));
        $payloads[] = $p;
        $next = $next + 1;
    }
    return kind.Batch{
        payloads: $payloads,
        cursor: json.set($cursor, "/next", $next),
        done: $tasks > 0 and $next >= $tasks
    };
}

func work(payload as json.Value) {
    def dir as string init execDir();
    if ($dir == "") {
        throw Error{
            kind: "value",
            message: "exec: this worker has no exec directory (worker --exec-dir)"
        };
    }
    def script as string init json.asString($payload, "/script");
    if (not isScriptName($script)) {
        throw Error{kind: "value", message: "exec: not a script name: " + $script};
    }
    def program as string init path.join($dir, $script);
    if (not fs.isFile($program)) {
        throw Error{
            kind: "value",
            message: "exec: no program " + $script + " in the exec directory"
        };
    }
    def index as int init json.asInt($payload, "/index");
    def argv as list of string init [
        $program,
        "{$index}",
        convert.toString(json.asInt($payload, "/count"))
    ];
    for (def a in json.asStrings($payload, "/args")) {
        $argv[] = $a;
    }
    def started as int init nowMs();
    def r as os.BytesResult init runFor($argv, json.asInt($payload, "/timeoutMs"));
    def ms as int init nowMs() - $started;
    if ($r.exitCode != 0) {
        throw Error{
            kind: "exec",
            message: "exec: " + $script + " exited with status {$r.exitCode}: " + tail($r.stderr)
        };
    }
    def out as bytes init $r.stdout;
    if (len($out) > MAX_OUTPUT) {
        $out = $out[..MAX_OUTPUT];
    }
    def result as json.Value init json.map({"index": $index, "ms": $ms});
    $result = json.set($result, "/stdout", text($out));
    return kind.Output{result: $result, units: $ms};
}

# Output is released in task order: a result that arrives ahead of its turn waits in
# `pending` (keyed by index) until the ones before it are in.
func merge(acc as json.Value, index as int, result as json.Value) {
    def next as int init json.asInt($acc, "/next");
    def pending as map of string to string;
    for (def k in json.keys($acc, "/pending")) {
        $pending[$k] = json.asString($acc, "/pending/" + $k);
    }
    $pending[convert.toString(json.asInt($result, "/index"))] = json.asString($result, "/stdout");
    def emitted as list of string;
    while (maps.has($pending, convert.toString($next))) {
        $emitted[] = $pending[convert.toString($next)];
        $pending = maps.without($pending, [convert.toString($next)]);
        $next = $next + 1;
    }
    def out as json.Value init json.set($acc, "/done", json.asInt($acc, "/done") + 1);
    $out = json.set($out, "/ms", json.asInt($acc, "/ms") + json.asInt($result, "/ms"));
    $out = json.set($out, "/next", $next);
    $out = json.set($out, "/pending", json.map($pending));
    return kind.Merged{acc: $out, emit: strings.join($emitted, "")};
}

func finish(acc as json.Value) {
    return json.map({"tasks": json.asInt($acc, "/done"), "ms": json.asInt($acc, "/ms")});
}

func progress(acc as json.Value) {
    def done as int init json.asInt($acc, "/done");
    def tasks as int init json.asInt($acc, "/tasks");
    if ($tasks == 0) {
        return "{$done} runs, endless";
    }
    return "{$done} of {$tasks} runs";
}

# --- helpers --------------------------------------------------------------------

# Run argv, waiting at most timeoutMs (0: no limit); a run past it is stopped.
func runFor(argv as list of string, timeoutMs as int) {
    def p as os.Process init os.spawn($argv);
    if ($timeoutMs == 0) {
        return os.waitBytes($p);
    }
    def r as os.BytesResult;
    def late as bool init false;
    try {
        $r = os.waitBytesTimeout($p, $timeoutMs);
    } catch (e) {
        if ($e.kind != "timeout") {
            throw $e;
        }
        $late = true;
    }
    if ($late) {
        os.kill($p);
        os.waitBytes($p);
        throw Error{
            kind: "timeout",
            message: "exec: " + $argv[0] + " ran past its {$timeoutMs} ms timeout"
        };
    }
    return $r;
}

func splitArgs(text as string) {
    def out as list of string;
    def flat as string init strings.replace(strings.replace($text, "\t", " "), "\n", " ");
    for (def a in strings.split($flat, " ")) {
        if ($a != "") {
            $out[] = $a;
        }
    }
    return $out;
}

# Output as text; bytes that are not UTF-8 are refused rather than mangled.
func text(b as bytes) {
    def s as string init "";
    def bad as bool init false;
    try {
        $s = encoding.decode("utf-8", $b);
    } catch (e) {
        $bad = true;
    }
    if ($bad) {
        throw Error{kind: "exec", message: "exec: the program's output is not UTF-8 text"};
    }
    return $s;
}

func tail(b as bytes) {
    def start as int init math.max(0, len($b) - ERROR_TAIL);
    def s as string init "";
    try {
        $s = strings.trim(encoding.decode("utf-8", $b[$start..]));
    } catch (e) {
        $s = "(stderr is not UTF-8)";
    }
    return $s;
}

func nowMs() {
    return time.unixMilliseconds(time.now());
}

