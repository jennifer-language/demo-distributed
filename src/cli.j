# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * The command line: one program, three roles.
 *
 *     distributed master  [options]          run the scheduler and its terminal UI
 *     distributed worker  [options]          serve task queues for a master
 *     distributed submit  KIND [options]     add a job to a running master
 *     distributed local   KIND [options]     run a job in this process, no network
 *
 * This module turns `argv` into one validated configuration struct per role (from
 * `config`) and hands it to the role. Parsing and validation are pure, so every rule
 * here is tested without starting anything.
 *
 * Every bad command line ends the same way: one line on stderr naming the problem and
 * exit status `EXIT_USAGE`. `--help` and `--version` print to stdout and exit 0.
 *
 * The shared secret is read from `--token`, else from the environment variable named
 * by `config.TOKEN_ENV`; a flag on the command line is visible to other users in the
 * process list, so the environment is the better place for a real secret.
 * @module cli
 * @author mplx <mplx@jennifer-lang.dev>
 * @license LGPL-3.0-only
 */

use fs;
use io;
use os;
use json;
use math;
use maps;
use strings;
use convert;

import "args.j";
import "./release.j" as release;
import "./config.j" as config;
import "./kind.j" as kind;
import "./kinds.j" as kinds;
import "./master.j" as master;
import "./worker.j" as worker;
import "./client.j" as client;

/**
 * The exit status for a command line that cannot be run.
 */
export def const EXIT_USAGE as int init 2;

# --- the parser ---------------------------------------------------------------

/**
 * The full command-line parser: the three roles as subcommands.
 * @return {args.Parser} the parser
 */
export func parser() as args.Parser {
    def p as args.Parser init args.parser(
        release.NAME,
        "distributed computing demo: master, worker, submit");
    $p = args.version($p, release.VERSION);
    $p = args.command($p, "master", "run the scheduler and its terminal UI", masterParser());
    $p = args.command($p, "worker", "serve task queues for a master", workerParser());
    $p = args.command($p, "submit", "add a job to a running master", submitParser());
    $p = args.command($p, "local", "run a job in this process, no network", localParser());
    return $p;
}

func masterParser() {
    def p as args.Parser init args.parser(
        release.NAME + " master",
        "run the scheduler and its terminal UI");
    $p = args.flag($p, "data", "d", config.DEFAULT_DATA_DIR, "data directory");
    $p = args.intFlag(
        $p,
        "port",
        "p",
        config.DEFAULT_PORT,
        "TCP port for workers and submit (0: any free port)");
    $p = args.intFlag(
        $p,
        "discovery-port",
        "",
        config.DEFAULT_DISCOVERY_PORT,
        "UDP discovery port (0: no discovery)");
    $p = args.boolFlag($p, "headless", "", "log lines instead of the terminal UI");
    $p = args.boolFlag($p, "exit-when-done", "", "stop once no job is queued or running");
    $p = args.intFlag(
        $p,
        "persist-ms",
        "",
        config.DEFAULT_PERSIST_MS,
        "most milliseconds between two state saves");
    $p = args.intFlag($p, "task-ms", "", config.DEFAULT_TASK_MS, "target milliseconds per task");
    $p = args.intFlag(
        $p,
        "aging",
        "",
        config.DEFAULT_AGING_S,
        "seconds of waiting per priority level gained (0: none)");
    $p = args.flag($p, "token", "", "", "shared secret (default: $" + config.TOKEN_ENV + ")");
    return $p;
}

func workerParser() {
    def p as args.Parser init args.parser(
        release.NAME + " worker",
        "serve task queues for a master");
    $p = args.flag($p, "master", "m", "", "master host[:port] (default: discover by broadcast)");
    $p = args.intFlag($p, "slots", "s", 0, "tasks run at once (0: one per CPU)");
    $p = args.flag($p, "queues", "q", "", "comma-separated queues to serve (default: all)");
    $p = args.flag($p, "name", "n", "", "node name (default: host name)");
    $p = args.flag(
        $p,
        "exec-dir",
        "",
        "",
        "directory the exec kind may run programs from (default: none, no exec)");
    $p = args.countFlag(
        $p,
        "verbose",
        "v",
        "log tasks: -v received, -vv also finished, -vvv also contents");
    $p = args.intFlag(
        $p,
        "discovery-port",
        "",
        config.DEFAULT_DISCOVERY_PORT,
        "UDP discovery port");
    $p = args.flag($p, "token", "", "", "shared secret (default: $" + config.TOKEN_ENV + ")");
    return $p;
}

func submitParser() {
    def p as args.Parser init args.parser(
        release.NAME + " submit",
        "add a job to a running master");
    $p = args.positional($p, "kind", "job kind (its queue)");
    $p = args.intFlag($p, "priority", "P", 0, "priority, higher first");
    $p = args.listFlag($p, "option", "o", "kind option key=value (repeatable)");
    $p = args.listFlag(
        $p,
        "file",
        "f",
        "upload a file as option key: key=path (repeatable; .gz is unpacked)");
    $p = args.boolFlag($p, "wait", "w", "wait for the job to end and print its result");
    $p = args.flag($p, "master", "m", "", "master host[:port] (default: discover by broadcast)");
    $p = args.intFlag(
        $p,
        "discovery-port",
        "",
        config.DEFAULT_DISCOVERY_PORT,
        "UDP discovery port");
    $p = args.flag($p, "token", "", "", "shared secret (default: $" + config.TOKEN_ENV + ")");
    return $p;
}

func localParser() {
    def p as args.Parser init args.parser(
        release.NAME + " local",
        "run a job in this process, no network");
    $p = args.positional($p, "kind", "job kind");
    $p = args.listFlag($p, "option", "o", "kind option key=value (repeatable)");
    $p = args.intFlag($p, "units", "u", 0, "work units per task (0: the kind's default)");
    $p = args.intFlag($p, "max-tasks", "", 0, "stop after this many tasks (0: no limit)");
    $p = args.flag($p, "output", "O", "", "write the job's output text to this file");
    return $p;
}

# --- from a parse result to a configuration -----------------------------------

/**
 * The master's configuration from a parse of `distributed master ...`.
 * @param r {args.Result} the parse result of the `master` subcommand
 * @param envToken {string} the value of `config.TOKEN_ENV`, "" if unset
 * @return {config.MasterConfig} the validated configuration
 * @throws {Error} kind "cli" for a value out of range
 */
export func masterConfig(r as args.Result, envToken as string) as config.MasterConfig {
    def dataDir as string init args.asString($r, "data");
    if ($dataDir == "") {
        fail("--data must not be empty");
    }
    return config.MasterConfig{
        dataDir: $dataDir,
        port: checkPort("--port", args.asInt($r, "port"), true),
        discoveryPort: checkPort("--discovery-port", args.asInt($r, "discovery-port"), true),
        headless: args.asBool($r, "headless"),
        exitWhenDone: args.asBool($r, "exit-when-done"),
        persistMs: checkRange("--persist-ms", args.asInt($r, "persist-ms"), 10, 60000),
        taskMs: checkRange("--task-ms", args.asInt($r, "task-ms"), 10, 600000),
        agingS: checkRange("--aging", args.asInt($r, "aging"), 0, 31_536_000),
        token: pickToken($r, $envToken)
    };
}

/**
 * A worker's configuration from a parse of `distributed worker ...`.
 * @param r {args.Result} the parse result of the `worker` subcommand
 * @param envToken {string} the value of `config.TOKEN_ENV`, "" if unset
 * @return {config.WorkerConfig} the validated configuration
 * @throws {Error} kind "cli" for a bad address, slot count or queue list
 */
export func workerConfig(r as args.Result, envToken as string) as config.WorkerConfig {
    return config.WorkerConfig{
        master: masterAddress(args.asString($r, "master")),
        slots: checkRange("--slots", args.asInt($r, "slots"), 0, config.MAX_SLOTS),
        queues: queueList(args.asString($r, "queues")),
        name: args.asString($r, "name"),
        discoveryPort: checkPort("--discovery-port", args.asInt($r, "discovery-port"), false),
        token: pickToken($r, $envToken),
        verbose: args.count($r, "verbose"),
        execDir: args.asString($r, "exec-dir")
    };
}

/**
 * A job submission from a parse of `distributed submit KIND ...`.
 * @param r {args.Result} the parse result of the `submit` subcommand
 * @param envToken {string} the value of `config.TOKEN_ENV`, "" if unset
 * @return {config.SubmitConfig} the validated submission
 * @throws {Error} kind "cli" for a bad kind, priority, option or address
 */
export func submitConfig(r as args.Result, envToken as string) as config.SubmitConfig {
    def kindName as string init args.asString($r, "kind");
    if (not kind.isName($kindName)) {
        fail("kind \"" + $kindName + "\" is not a kind name: a lowercase letter, then " +
            "lowercase letters or digits");
    }
    return config.SubmitConfig{
        kind: $kindName,
        priority: checkRange(
            "--priority",
            args.asInt($r, "priority"),
            config.MIN_PRIORITY,
            config.MAX_PRIORITY),
        options: optionMap(args.asList($r, "option")),
        files: fileMap(args.asList($r, "file"), optionMap(args.asList($r, "option"))),
        wait: args.asBool($r, "wait"),
        master: masterAddress(args.asString($r, "master")),
        discoveryPort: checkPort("--discovery-port", args.asInt($r, "discovery-port"), false),
        token: pickToken($r, $envToken)
    };
}

/**
 * A local run from a parse of `distributed local KIND ...`.
 * @param r {args.Result} the parse result of the `local` subcommand
 * @return {config.LocalConfig} the validated configuration
 * @throws {Error} kind "cli" for an unknown kind, a bad option or a negative count
 */
export func localConfig(r as args.Result) as config.LocalConfig {
    def kindName as string init args.asString($r, "kind");
    if (not maps.has(kinds.registry(), $kindName)) {
        fail("unknown kind \"" + $kindName + "\"; this build has: " +
            strings.join(maps.keys(kinds.registry()), ", "));
    }
    return config.LocalConfig{
        kind: $kindName,
        options: optionMap(args.asList($r, "option")),
        units: checkRange("--units", args.asInt($r, "units"), 0, math.MAX_INT),
        maxTasks: checkRange("--max-tasks", args.asInt($r, "max-tasks"), 0, math.MAX_INT),
        output: args.asString($r, "output")
    };
}

/**
 * Run a job in this process and print its result as JSON. The job's output text
 * goes to the `--output` file, or to stdout before the result.
 * @param c {LocalConfig} what to run
 * @return {int} the exit status: 0, or 1 when the job failed
 */
export func runLocal(c as config.LocalConfig) as int {
    def run as kind.LocalRun;
    try {
        $run = kind.runLocal(
            kinds.registry()[$c.kind],
            json.map($c.options),
            $c.units,
            $c.maxTasks);
    } catch (e) {
        if ($e.kind == "cancelled") {
            throw $e;
        }
        io.eprintf("%s local %s: %s: %s\n", release.NAME, $c.kind, $e.kind, $e.message);
        return 1;
    }
    if ($c.output != "") {
        fs.writeString($c.output, $run.output);
    } elseif ($run.output != "") {
        io.printf("%s\n", $run.output);
    }
    io.printf("%s\n", json.encodePretty($run.result));
    return 0;
}

/**
 * Normalise a master address to `host:port`, adding `config.DEFAULT_PORT` when none is
 * given. IPv6 literals are written in brackets (`[::1]:7400`, `[::1]`). An empty
 * address stays empty: it means "discover the master".
 * @param addr {string} `host`, `host:port`, `[v6]` or `[v6]:port`
 * @return {string} the address with a port, or ""
 * @throws {Error} kind "cli" for a malformed address or a port out of range
 * @example
 * masterAddress("10.0.0.5")   # "10.0.0.5:7400"
 * masterAddress("[::1]:9000") # "[::1]:9000"
 */
export func masterAddress(addr as string) as string {
    if ($addr == "") {
        return "";
    }
    def host as string init $addr;
    def port as string init "";
    def hasPort as bool init false;
    if (strings.startsWith($addr, "[")) {
        def close as int init strings.indexOf($addr, "]");
        if ($close < 0) {
            fail("--master \"" + $addr + "\": missing \"]\"");
        }
        $host = $addr[..$close + 1];
        def rest as string init $addr[$close + 1..];
        if ($rest != "") {
            if (not strings.startsWith($rest, ":")) {
                fail("--master \"" + $addr + "\": expected \":port\" after \"]\"");
            }
            $port = $rest[1..];
            $hasPort = true;
        }
    } else {
        def colons as int init strings.count($addr, ":");
        if ($colons > 1) {
            fail("--master \"" + $addr + "\": write an IPv6 address in brackets, as [" +
                $addr + "]");
        }
        if ($colons == 1) {
            def at as int init strings.indexOf($addr, ":");
            $host = $addr[..$at];
            $port = $addr[$at + 1..];
            $hasPort = true;
        }
    }
    if ($host == "" or $host == "[]") {
        fail("--master \"" + $addr + "\": no host");
    }
    if (not $hasPort) {
        return $host + ":" + convert.toString(config.DEFAULT_PORT);
    }
    return $host + ":" + convert.toString(checkPort("--master port", parsePort($port), false));
}

# --- running ------------------------------------------------------------------

/**
 * Run the program: parse `argv`, validate, start the chosen role.
 * @param argv {list of string} the full argument vector, program name first
 * @return {int} the exit status
 */
export func main(argv as list of string) as int {
    def r as args.Result;
    try {
        $r = args.parse(parser(), $argv);
    } catch (e) {
        if ($e.kind != "args") {
            throw $e;
        }
        return usageError($e.message);
    }
    if ($r.done) {
        io.printf("%s", $r.helpText);
        if (not strings.endsWith($r.helpText, "\n")) {
            io.printf("\n");
        }
        return 0;
    }
    if ($r.command == "") {
        io.eprintf("%s", args.usage(parser()));
        return EXIT_USAGE;
    }
    def envToken as string init "";
    if (os.hasEnv(config.TOKEN_ENV)) {
        $envToken = os.getEnv(config.TOKEN_ENV);
    }
    # Validate first, inside the try; run outside it, so a role's own errors are not
    # mistaken for a bad command line.
    def mc as config.MasterConfig;
    def wc as config.WorkerConfig;
    def sc as config.SubmitConfig;
    def lc as config.LocalConfig;
    try {
        match ($r.command) {
            when "master" { $mc = masterConfig($r, $envToken); }
            when "worker" { $wc = workerConfig($r, $envToken); }
            when "submit" { $sc = submitConfig($r, $envToken); }
            when "local" { $lc = localConfig($r); }
        }
    } catch (e) {
        if ($e.kind != "cli" and $e.kind != "args") {
            throw $e;
        }
        return usageError($e.message);
    }
    match ($r.command) {
        when "master" { return master.main($mc); }
        when "worker" { return worker.main($wc); }
        when "submit" { return client.main($sc); }
        else { return runLocal($lc); }
    }
}

# --- helpers ------------------------------------------------------------------

func fail(msg as string) {
    throw Error{kind: "cli", message: $msg};
}

func usageError(msg as string) {
    io.eprintf("%s: %s\n", release.NAME, $msg);
    io.eprintf("try \"%s --help\"\n", release.NAME);
    return EXIT_USAGE;
}

func checkRange(flagName as string, value as int, lo as int, hi as int) {
    if ($value < $lo or $value > $hi) {
        fail(io.sprintf("%s %d is out of range %d..%d", $flagName, $value, $lo, $hi));
    }
    return $value;
}

func checkPort(flagName as string, value as int, zeroAllowed as bool) {
    def lo as int init 1;
    if ($zeroAllowed) {
        $lo = 0;
    }
    return checkRange($flagName, $value, $lo, 65535);
}

func parsePort(text as string) {
    if ($text == "" or len($text) > 5 or strings.trimSet($text, "0123456789") != "") {
        fail("port \"" + $text + "\" is not a number");
    }
    return convert.toInt($text);
}

func pickToken(r as args.Result, envToken as string) {
    if (args.has($r, "token")) {
        return args.asString($r, "token");
    }
    return $envToken;
}

func queueList(text as string) {
    def out as list of string;
    if (strings.trim($text) == "") {
        return $out;
    }
    for (def part in strings.split($text, ",")) {
        def q as string init strings.trim($part);
        if (not kind.isName($q)) {
            fail("--queues: \"" + $q + "\" is not a queue name");
        }
        for (def seen in $out) {
            if ($seen == $q) {
                fail("--queues: \"" + $q + "\" is listed twice");
            }
        }
        $out[] = $q;
    }
    return $out;
}

# `--file key=path`: the key is the option the master will set to its copy, so it
# must not also be given with `--option`, and must be a plain name (it becomes a file
# name on the master).
func fileMap(items as list of string, options as map of string to string) {
    def out as map of string to string init optionMap($items);
    for (def key in $out) {
        if (maps.has($options, $key)) {
            fail("--file " + $key + " is also given as --option");
        }
        if (strings.trimSet(
            $key,
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") != "") {
            fail("--file " + $key + ": the key must be letters, digits, - or _");
        }
        if ($out[$key] == "") {
            fail("--file " + $key + ": no path");
        }
    }
    return $out;
}

func optionMap(items as list of string) {
    def out as map of string to string;
    for (def item in $items) {
        def at as int init strings.indexOf($item, "=");
        if ($at < 1) {
            fail("--option \"" + $item + "\": expected key=value");
        }
        def key as string init $item[..$at];
        if (maps.has($out, $key)) {
            fail("--option \"" + $key + "\" is given twice");
        }
        $out[$key] = $item[$at + 1..];
    }
    return $out;
}
