# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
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
 *     args     extra arguments (default none): a JSON list of strings, or a string
 *              split like a POSIX shell's words (see `parseArgs`); at most
 *              `MAX_ARGS` arguments, `MAX_ARGS_BYTES` bytes in all
 *     timeout  seconds a run may take before it is stopped; 0 is no limit (default 0)
 *
 * Each task runs `script INDEX COUNT [ARGS...]`: its task index from 0, and the job's
 * task count (0 when endless), so a script can pick its share of some work. No
 * standard input. A run that exits with a status other than 0, or times out, fails
 * the task (the end of its stderr is in the error); the master tries a failed task
 * again, up to three times. Each task's standard output, its first `MAX_OUTPUT`
 * bytes (cut back to a whole UTF-8 character), goes to the job's output file, in
 * task order. Tasks are fixed-size: the master's size budget does not apply; a task
 * reports its run time in milliseconds as its units.
 *
 * **How a program runs.** As the leader of a process group of its own
 * (`os.SpawnOptions.group`), in the exec directory, with only `PATH`, `HOME` and
 * `LANG` of the worker's environment (`PATH` defaults to `DEFAULT_PATH`): the
 * worker's token and other variables never reach it. At its timeout the whole group
 * gets SIGTERM, after `GRACE_MS` SIGKILL; children it started go with it, and after
 * every run any that are left in the group are killed. A child that moves itself to
 * another group (`setsid`) is out of reach.
 *
 * At most `kind.MAX_PENDING` results (`kind.MAX_PENDING_BYTES` of output) wait for an
 * earlier task; one more fails the job with `"limit"`.
 * @module exec
 * @author mplx <mplx@jennifer-lang.dev>
 * @license LGPL-3.0-only
 */

use fs;
use os;
use json;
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

/**
 * How long a timed-out program has between SIGTERM and SIGKILL, in milliseconds.
 */
export def const GRACE_MS as int init 2000;

/**
 * The variables a program gets from the worker's environment, when set.
 */
export def const PASSED_ENV as list of string init ["PATH", "HOME", "LANG"];

/**
 * A program's `PATH` when the worker has none.
 */
export def const DEFAULT_PATH as string init "/usr/local/bin:/usr/bin:/bin";

/**
 * The most extra arguments a job may pass.
 */
export def const MAX_ARGS as int init 256;

/**
 * The most bytes the extra arguments may hold together.
 */
export def const MAX_ARGS_BYTES as int init 65_536;

# Bytes of stderr quoted in a failure.
def const ERROR_TAIL as int init 400;

# How long to wait for a killed process group to go.
def const KILL_WAIT_MS as int init 5000;

# The most tasks one plan call hands out.
def const BATCH as int init 8;

def const NAME_START as string init "abcdefghijklmnopqrstuvwxyz" +
    "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";

/**
 * The kind, for registering.
 * @return {kind.Kind} the `exec` kind
 */
export func define() as kind.Kind {
    return kind.Kind{
        name: "exec",
        version: "1.0.0",
        options: ["script", "tasks", "args", "timeout"],
        files: [],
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
export func isScriptName(name as string) as bool {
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
export func execDir() as string {
    if (not os.hasEnv(EXEC_DIR_ENV)) {
        return "";
    }
    return os.getEnv(EXEC_DIR_ENV);
}

/**
 * A string split into arguments as a POSIX shell splits words, without expansions:
 * spaces, tabs and newlines separate them; `'...'` is taken literally; in `"..."` a
 * backslash escapes only `"` and itself; elsewhere a backslash takes the next
 * character literally. `''` and `""` are an empty argument.
 * @param text {string} the text
 * @return {list of string} the arguments
 * @throws {Error} kind "value" for an unterminated quote or a trailing backslash;
 *     "limit" past `MAX_ARGS` arguments or `MAX_ARGS_BYTES` bytes
 */
export func parseArgs(text as string) as list of string {
    def out as list of string;
    def word as list of string;
    def inWord as bool init false;
    def quote as string init "";
    def escaped as bool init false;
    for (def c in strings.chars($text)) {
        if ($escaped) {
            if ($quote == '"' and $c != '"' and $c != '\') {
                $word[] = '\';
            }
            $word[] = $c;
            $escaped = false;
        } elseif ($quote == "'") {
            if ($c == "'") {
                $quote = "";
            } else {
                $word[] = $c;
            }
        } elseif ($quote == '"') {
            if ($c == '"') {
                $quote = "";
            } elseif ($c == '\') {
                $escaped = true;
            } else {
                $word[] = $c;
            }
        } elseif ($c == " " or $c == "\t" or $c == "\n") {
            if ($inWord) {
                $out[] = strings.join($word, "");
                $word = [];
                $inWord = false;
            }
        } else {
            $inWord = true;
            if ($c == "'" or $c == '"') {
                $quote = $c;
            } elseif ($c == '\') {
                $escaped = true;
            } else {
                $word[] = $c;
            }
        }
    }
    if ($quote != "") {
        throw Error{kind: "value", message: "exec: args: unterminated " + $quote + " quote"};
    }
    if ($escaped) {
        throw Error{kind: "value", message: "exec: args: a backslash at the end"};
    }
    if ($inWord) {
        $out[] = strings.join($word, "");
    }
    return checkedArgs($out);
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
    $cursor = json.set($cursor, "/args", json.list(argsOption($spec)));
    def acc as json.Value init json.map({
        "tasks": $tasks,
        "done": 0,
        "next": 0,
        "ms": 0,
        "pendingBytes": 0
    });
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
    def r as os.BytesResult init runFor($script, $dir, $argv, json.asInt($payload, "/timeoutMs"));
    def ms as int init nowMs() - $started;
    if ($r.exitCode != 0) {
        throw Error{
            kind: "exec",
            message: "exec: " + $script + " exited with status {$r.exitCode}: " + tail($r.stderr)
        };
    }
    def out as bytes init $r.stdout;
    if (len($out) > MAX_OUTPUT) {
        $out = $out[..runeStart($out, MAX_OUTPUT)];
    }
    def result as json.Value init json.map({"index": $index, "ms": $ms});
    $result = json.set($result, "/stdout", text($out));
    return kind.Output{result: $result, units: $ms};
}

# Output is released in task order: a result that arrives ahead of its turn waits in
# `pending` (keyed by index) until the ones before it are in. Changed in place, so a
# merge costs what its own output does, not what is waiting.
func merge(acc as json.Value, index as int, result as json.Value) {
    def stdout as string init json.asString($result, "/stdout");
    def waiting as int init json.asInt($acc, "/pendingBytes") + encoding.lenBytes($stdout);
    def out as json.Value init json.set(
        $acc,
        "/pending/" + convert.toString(json.asInt($result, "/index")),
        $stdout);
    def next as int init json.asInt($acc, "/next");
    def emitted as list of string;
    def ptr as string init "/pending/" + convert.toString($next);
    while (json.has($out, $ptr)) {
        def text as string init json.asString($out, $ptr);
        $out = json.remove($out, $ptr);
        $emitted[] = $text;
        $waiting = $waiting - encoding.lenBytes($text);
        $next = $next + 1;
        $ptr = "/pending/" + convert.toString($next);
    }
    def results as int init json.length($out, "/pending");
    if ($results > kind.MAX_PENDING or $waiting > kind.MAX_PENDING_BYTES) {
        throw Error{
            kind: "limit",
            message: "exec: {$results} results ({$waiting} bytes) wait for task {$next}"
        };
    }
    $out = json.set($out, "/done", json.asInt($acc, "/done") + 1);
    $out = json.set($out, "/ms", json.asInt($acc, "/ms") + json.asInt($result, "/ms"));
    $out = json.set($out, "/next", $next);
    $out = json.set($out, "/pendingBytes", $waiting);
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

# How a program is started: in `dir`, leading a process group of its own, with only
# the PASSED_ENV variables.
func spawnOptions(dir as string) {
    def env as map of string to string;
    for (def name in PASSED_ENV) {
        if (os.hasEnv($name)) {
            $env[$name] = os.getEnv($name);
        } elseif ($name == "PATH") {
            $env[$name] = DEFAULT_PATH;
        }
    }
    return os.SpawnOptions{dir: $dir, env: $env, cleanEnv: true, group: true};
}

# Run argv in dir, waiting at most timeoutMs (0: no limit). A run past it, or a wait
# that fails, stops the process group; so does the end of every run, for children
# left behind.
func runFor(script as string, dir as string, argv as list of string, timeoutMs as int) {
    def p as os.Process init os.spawnWith($argv, spawnOptions($dir));
    def r as os.BytesResult;
    def late as bool init false;
    try {
        if ($timeoutMs == 0) {
            $r = os.waitBytes($p);
        } else {
            $r = os.waitBytesTimeout($p, $timeoutMs);
        }
    } catch (e) {
        if ($e.kind != "timeout") {
            stop($p);
            throw $e;
        }
        $late = true;
    }
    if ($late) {
        def gone as bool init stop($p);
        def note as string init "";
        if (not $gone) {
            $note = "; a process of it is still running";
        }
        throw Error{
            kind: "timeout",
            message: "exec: " + $script + " ran past its {$timeoutMs} ms timeout" + $note
        };
    }
    os.signal($p, "kill");
    os.release($p);
    return $r;
}

# Stop a process group: SIGTERM, GRACE_MS to go, then SIGKILL; then SIGKILL again for
# what the leader left behind. Whether the process is gone (its handle released).
func stop(p as os.Process) {
    os.signal($p, "term");
    if (not exited($p, GRACE_MS)) {
        os.signal($p, "kill");
    }
    def gone as bool init exited($p, KILL_WAIT_MS);
    os.signal($p, "kill");
    if ($gone) {
        os.release($p);
    }
    return $gone;
}

# Whether the process ends (and its output pipes close) within ms.
func exited(p as os.Process, ms as int) {
    def done as bool init true;
    try {
        os.waitBytesTimeout($p, $ms);
    } catch (e) {
        if ($e.kind != "timeout") {
            throw $e;
        }
        $done = false;
    }
    return $done;
}

# The args option: a list of strings, or a string for parseArgs; none when absent.
func argsOption(spec as json.Value) {
    if (not kind.hasOption($spec, "args")) {
        return [];
    }
    def t as string init json.typeOf($spec, "/args");
    if ($t == "string") {
        return parseArgs(json.asString($spec, "/args"));
    }
    if ($t != "list") {
        throw Error{
            kind: "value",
            message: "exec: option args must be a string or a list of strings"
        };
    }
    def n as int init json.length($spec, "/args");
    if ($n > MAX_ARGS) {
        tooMany($n);
    }
    def out as list of string;
    for (def i in 0..$n) {
        if (json.typeOf($spec, "/args/{$i}") != "string") {
            throw Error{kind: "value", message: "exec: option args must be a list of strings"};
        }
        $out[] = json.asString($spec, "/args/{$i}");
    }
    return checkedArgs($out);
}

# Arguments within MAX_ARGS and MAX_ARGS_BYTES, none holding a NUL (which an
# argument cannot carry).
func checkedArgs(args as list of string) {
    if (len($args) > MAX_ARGS) {
        tooMany(len($args));
    }
    def total as int init 0;
    for (def a in $args) {
        if (strings.contains($a, "\0")) {
            throw Error{kind: "value", message: "exec: args: an argument cannot hold a NUL"};
        }
        $total = $total + encoding.lenBytes($a);
    }
    if ($total > MAX_ARGS_BYTES) {
        throw Error{kind: "limit", message: "exec: args: {$total} bytes, at most {MAX_ARGS_BYTES}"};
    }
    return $args;
}

func tooMany(n as int) {
    throw Error{kind: "limit", message: "exec: args: {$n} arguments, at most {MAX_ARGS}"};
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
    while ($start < len($b) and $b[$start] & 0xC0 == 0x80) {
        $start = $start + 1;
    }
    def s as string init "";
    try {
        $s = strings.trim(encoding.decode("utf-8", $b[$start..]));
    } catch (e) {
        $s = "(stderr is not UTF-8)";
    }
    return $s;
}

# The largest position <= at that starts a UTF-8 character: where a cut keeps whole
# characters.
func runeStart(b as bytes, at as int) {
    def i as int init $at;
    while ($i > 0 and $i < len($b) and $b[$i] & 0xC0 == 0x80) {
        $i = $i - 1;
    }
    return $i;
}

func nowMs() {
    return time.unixMilliseconds(time.now());
}

