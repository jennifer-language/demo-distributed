# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.28.0
# pragma-jennifer-capability: net

/**
 * The worker: finds a master, registers, and runs tasks in parallel slots.
 *
 * **Shape.** One control connection and one connection per slot, each driven by its
 * own task, so every loop is a plain sequential program:
 *
 *     control:  Hello -> Welcome, then every heartbeat: Heartbeat -> Ack | Control
 *     slot i:   Attach -> Welcome, then: Lease -> Task (work, Result -> Ack) | Idle
 *
 * Slots are the worker's concurrency (`--slots`, one per CPU by default): each
 * runs one task at a time, and the master hands out as many tasks as there are
 * slots asking.
 *
 * **Stopping.** The first INT or TERM drains: the worker asks the master for no new
 * tasks, finishes the ones it holds, and exits once the master has let it go. A
 * second one leaves at once (the master puts its tasks back in the queues). USR2
 * toggles pause. The master can send the same commands; they arrive as the answer
 * to a heartbeat.
 *
 * **Losing the master.** A broken control connection ends the session: the slots
 * stop and the worker finds the master again and registers anew (a restarted
 * master gives it a new node id). A master that refuses the worker (wrong token or
 * protocol, none of its kinds served) ends it with status 1.
 *
 * **exec.** The `exec` kind runs programs, and only from the directory given with
 * `--exec-dir` (set for the process as `exec.EXEC_DIR_ENV`); a worker without one
 * does not serve `exec`.
 * @module worker
 * @author mplx <jennifer@mplx.dev>
 * @license LGPL-3.0-only
 */

use fs;
use os;
use net;
use json;
use maps;
use lists;
use task;
use time;
use strings;

import "log.j";
import "./kind.j" as kind;
import "./kinds.j" as kinds;
import "./kinds/exec.j" as execkind;
import "./proto.j" as proto;
import "./wire.j" as wire;
import "./beacon.j" as beacon;
import "./config.j" as config;
import "./release.j" as release;

/**
 * How long to wait before trying the master again, in milliseconds.
 */
export def const RETRY_MS as int init 1000;

# A session's outcome when the worker should connect again.
def const AGAIN as int init -1;

# How often a waiting loop looks at signals, in milliseconds.
def const POLL_MS as int init 100;

/**
 * Run a worker with this build's kinds until it is told to stop.
 * @param c {config.WorkerConfig} the configuration
 * @return {int} the exit status: 0 after a drain or leave, 1 when refused, 2 for a bad queue
 */
export func main(c as config.WorkerConfig) {
    os.catchSignal("int");
    os.catchSignal("term");
    os.catchSignal("usr2");
    return run($c, kinds.registry(), log.toStderr("text", "info"));
}

/**
 * Run a worker: find the master, serve it, and do so again whenever the master is
 * lost, until a drain, a leave, or a refusal ends it.
 * @param c {config.WorkerConfig} the configuration
 * @param kindsByName {map of string to kind.Kind} the kinds this worker can run
 * @param lg {log.Logger} where to log
 * @return {int} the exit status
 */
export func run(
    c as config.WorkerConfig,
    kindsByName as map of string to kind.Kind,
    lg as log.Logger) {
    if ($c.execDir != "") {
        if (not fs.isDir($c.execDir)) {
            log.error($lg, "the exec directory does not exist", {"dir": $c.execDir});
            return 2;
        }
        os.setEnv(execkind.EXEC_DIR_ENV, fs.realpath($c.execDir));
    }
    def names as list of string;
    def problem as string init "";
    try {
        $names = servedKinds($c.queues, maps.keys($kindsByName), execkind.execDir() != "");
    } catch (e) {
        if ($e.kind != "cli") {
            throw $e;
        }
        $problem = $e.message;
    }
    if ($problem != "") {
        log.error($lg, $problem, {"kinds": strings.join(maps.keys($kindsByName), ",")});
        return 2;
    }
    def refs as list of string;
    for (def q in $names) {
        $refs[] = kind.ref($kindsByName[$q]);
    }
    def slots as int init $c.slots;
    if ($slots == 0) {
        $slots = os.NCPU;
    }
    def name as string init $c.name;
    if ($name == "") {
        $name = hostName();
    }
    while (true) {
        def addr as string init $c.master;
        if ($addr == "") {
            $addr = findMaster($c.discoveryPort, $lg);
            if ($addr == "") {
                return 0;
            }
        }
        def code as int init session(
            $addr,
            $c.token,
            $name,
            $refs,
            $slots,
            $kindsByName,
            $lg,
            $c.verbose);
        if ($code != AGAIN) {
            return $code;
        }
        if (pause(RETRY_MS)) {
            return 0;
        }
    }
}

/**
 * The kinds a worker serves: the ones asked for (`--queues`), or every kind it has;
 * `exec` only with an exec directory to run programs from.
 * @param requested {list of string} the kinds asked for, empty for all
 * @param available {list of string} the kinds this build has
 * @param canExec {bool} whether there is an exec directory
 * @return {list of string} the kinds to serve
 * @throws {Error} kind "cli" for a kind this build lacks, or exec without a directory
 */
export func servedKinds(requested as list of string, available as list of string, canExec as bool) {
    def out as list of string;
    if (len($requested) == 0) {
        for (def k in $available) {
            if ($k != "exec" or $canExec) {
                $out[] = $k;
            }
        }
        return $out;
    }
    for (def q in $requested) {
        if (not lists.contains($available, $q)) {
            throw Error{kind: "cli", message: "this worker has no kind " + $q};
        }
        if ($q == "exec" and not $canExec) {
            throw Error{kind: "cli", message: "serving exec needs an exec directory (--exec-dir)"};
        }
        $out[] = $q;
    }
    return $out;
}

# --- the control connection -----------------------------------------------------

# One registration with one master, until it ends: an exit status, or AGAIN.
func session(
    addr as string,
    secret as string,
    name as string,
    refs as list of string,
    slots as int,
    kindsByName as map of string to kind.Kind,
    lg as log.Logger,
    verbose as int) {
    def conn as net.Conn;
    def welcome as proto.Msg init proto.Msg.Refused{reason: "no answer"};
    try {
        $conn = net.connect($addr);
        def nonce as string init challengeNonce($conn);
        $welcome = wire.ask(
            $conn,
            proto.Msg.Hello{
                protocol: release.PROTOCOL,
                node: $name,
                kinds: $refs,
                slots: $slots,
                proof: proto.proof($secret, $nonce)
            },
            proto.MAX_FRAME);
    } catch (e) {
        if ($e.kind == "cancelled") {
            throw $e;
        }
        log.warn(
            $lg,
            "cannot reach the master",
            {"address": $addr, "error": $e.kind + ": " + $e.message});
        return AGAIN;
    }
    defer wire.closeQuietly($conn);
    match ($welcome) {
        when Welcome(w) {
            if (len($w.queues) == 0) {
                log.error(
                    $lg,
                    "the master runs none of this worker's kinds",
                    {"kinds": strings.join($refs, ",")});
                leaveQuietly($conn);
                return 1;
            }
            log.info(
                $lg,
                "joined",
                {
                    "master": $addr,
                    "node": $w.nodeId,
                    "slots": "{$slots}",
                    "queues": strings.join($w.queues, ",")
                });
            def workers as list of task of int;
            for (def i in 0..$slots) {
                $workers[] = slotTask(
                    $addr,
                    $secret,
                    $w.nodeId,
                    $i,
                    $w.queues,
                    $kindsByName,
                    $lg,
                    $verbose);
            }
            defer stopAll($workers);
            return beat($conn, $w.heartbeatMs, $lg);
        }
        when Refused(r) {
            log.error($lg, "the master refused this worker", {"reason": $r.reason});
            return 1;
        }
        else {
            log.warn($lg, "unexpected answer to Hello", {"answer": proto.name($welcome)});
            return AGAIN;
        }
    }
}

# What the worker has been told to do so far.
def struct Mode {
    draining as bool,
    paused as bool,
    leaving as bool
};

# Heartbeats and commands until the session ends.
func beat(conn as net.Conn, heartbeatMs as int, lg as log.Logger) {
    def mode as Mode init Mode{draining: false, paused: false, leaving: false};
    while (true) {
        $mode = awaitBeat($conn, $heartbeatMs, $mode, $lg);
        if ($mode.leaving) {
            log.info($lg, "leaving now", {});
            leaveQuietly($conn);
            return 0;
        }
        def reply as proto.Msg init proto.Msg.Refused{reason: ""};
        try {
            $reply = wire.ask($conn, proto.Msg.Heartbeat, proto.MAX_FRAME);
        } catch (e) {
            if ($e.kind == "cancelled") {
                throw $e;
            }
            if ($mode.draining) {
                # Nothing left to drain to: the tasks held are the master's to requeue.
                log.info($lg, "lost the master while draining, leaving", {});
                return 0;
            }
            log.warn($lg, "lost the master", {"error": $e.kind + ": " + $e.message});
            return AGAIN;
        }
        match ($reply) {
            when Ack(a) {
            }
            when Control(x) {
                log.info($lg, "the master says " + $x.action, {});
                if ($x.action == "leave") {
                    return 0;
                }
                $mode = obey($mode, $x.action);
            }
            when Refused(r) {
                if ($mode.draining) {
                    log.info($lg, "drained, leaving", {});
                    return 0;
                }
                log.warn(
                    $lg,
                    "the master no longer knows this node; joining again",
                    {"reason": $r.reason});
                return AGAIN;
            }
            else { return AGAIN; }
        }
    }
}

# Wait one heartbeat, acting on signals as they arrive.
func awaitBeat(conn as net.Conn, heartbeatMs as int, mode as Mode, lg as log.Logger) {
    def waited as int init 0;
    while ($waited < $heartbeatMs and not $mode.leaving) {
        sleepMs(POLL_MS);
        $waited = $waited + POLL_MS;
        $mode = onSignals($conn, $mode, $lg);
    }
    return $mode;
}

# INT or TERM: drain the first time, leave the second. USR2: toggle pause.
func onSignals(conn as net.Conn, mode as Mode, lg as log.Logger) {
    if (os.gotSignal("int") or os.gotSignal("term")) {
        if ($mode.draining) {
            $mode.leaving = true;
            return $mode;
        }
        log.info($lg, "draining: finishing the tasks held, then leaving", {});
        $mode.draining = true;
        tellMaster($conn, "drain");
    }
    if (os.gotSignal("usr2") and not $mode.draining) {
        $mode.paused = not $mode.paused;
        tellMaster($conn, pauseAction($mode.paused));
    }
    return $mode;
}

func obey(mode as Mode, action as string) {
    match ($action) {
        when "drain" { $mode.draining = true; }
        when "pause" { $mode.paused = true; }
        when "resume" { $mode.paused = false; }
    }
    return $mode;
}

func pauseAction(paused as bool) {
    if ($paused) {
        return "pause";
    }
    return "resume";
}

# Send a Control and read its answer; a failure shows up at the next heartbeat.
func tellMaster(conn as net.Conn, action as string) {
    try {
        wire.ask($conn, proto.Msg.Control{action: $action}, proto.MAX_FRAME);
    } catch (e) {
        if ($e.kind == "cancelled") {
            throw $e;
        }
    }
}

func leaveQuietly(conn as net.Conn) {
    tellMaster($conn, "leave");
}

# --- slots ----------------------------------------------------------------------

func slotTask(
    addr as string,
    secret as string,
    nodeId as string,
    slot as int,
    queues as list of string,
    kindsByName as map of string to kind.Kind,
    lg as log.Logger,
    verbose as int) {
    return spawn {
        return slotLoop($addr, $secret, $nodeId, $slot, $queues, $kindsByName, $lg, $verbose);
    };
}

# A slot serves until the master refuses it (its node is gone); a broken connection
# is retried, since the control connection decides whether the master is lost.
func slotLoop(
    addr as string,
    secret as string,
    nodeId as string,
    slot as int,
    queues as list of string,
    kindsByName as map of string to kind.Kind,
    lg as log.Logger,
    verbose as int) {
    while (true) {
        def code as int init slotSession(
            $addr,
            $secret,
            $nodeId,
            $slot,
            $queues,
            $kindsByName,
            $lg,
            $verbose);
        if ($code != AGAIN) {
            return $code;
        }
        sleepMs(RETRY_MS);
    }
}

func slotSession(
    addr as string,
    secret as string,
    nodeId as string,
    slot as int,
    queues as list of string,
    kindsByName as map of string to kind.Kind,
    lg as log.Logger,
    verbose as int) {
    def conn as net.Conn;
    try {
        $conn = net.connect($addr);
    } catch (e) {
        if ($e.kind == "cancelled") {
            throw $e;
        }
        return AGAIN;
    }
    defer wire.closeQuietly($conn);
    try {
        def nonce as string init challengeNonce($conn);
        def welcome as proto.Msg init wire.ask(
            $conn,
            proto.Msg.Attach{
                protocol: release.PROTOCOL,
                nodeId: $nodeId,
                slot: $slot,
                proof: proto.proof($secret, $nonce)
            },
            proto.MAX_FRAME);
        if (proto.name($welcome) != "Welcome") {
            return 0;
        }
        return serveSlot($conn, $queues, $kindsByName, $slot, $lg, $verbose);
    } catch (e) {
        if ($e.kind == "cancelled") {
            throw $e;
        }
    }
    return AGAIN;
}

func serveSlot(
    conn as net.Conn,
    queues as list of string,
    kindsByName as map of string to kind.Kind,
    slot as int,
    lg as log.Logger,
    verbose as int) {
    while (true) {
        def m as proto.Msg init wire.ask($conn, proto.Msg.Lease{queues: $queues}, proto.MAX_FRAME);
        match ($m) {
            when Task(t) {
                logReceived($lg, $verbose, $slot, $t.taskId, $t.jobId, $t.kind, $t.payload);
                def outcome as proto.Msg init execute($kindsByName, $t.taskId, $t.kind, $t.payload);
                logFinished($lg, $verbose, $slot, $outcome);
                wire.ask($conn, $outcome, proto.MAX_FRAME);
            }
            when Idle(i) { sleepMs($i.retryMs); }
            when Refused(r) { return 0; }
            else { return AGAIN; }
        }
    }
}

/**
 * Run one task and describe the outcome as the message to send: `Result`, or
 * `Failed` with the error's kind and message. A kind that throws fails the task,
 * not the worker.
 * @param kindsByName {map of string to kind.Kind} the worker's kinds
 * @param taskId {string} the task
 * @param kindName {string} its kind
 * @param payload {json.Value} its payload
 * @return {proto.Msg} `Result` or `Failed`
 */
export func execute(
    kindsByName as map of string to kind.Kind,
    taskId as string,
    kindName as string,
    payload as json.Value) {
    if (not maps.has($kindsByName, $kindName)) {
        return proto.Msg.Failed{
            taskId: $taskId,
            errorKind: "kind",
            message: "this worker does not run kind " + $kindName
        };
    }
    def started as int init nowMs();
    def out as kind.Output;
    def failure as proto.Msg init proto.Msg.Ack{accepted: true};
    try {
        $out = kind.work($kindsByName[$kindName], $payload);
    } catch (e) {
        if ($e.kind == "cancelled") {
            throw $e;
        }
        $failure = proto.Msg.Failed{taskId: $taskId, errorKind: $e.kind, message: $e.message};
    }
    if (proto.name($failure) == "Failed") {
        return $failure;
    }
    return proto.Msg.Result{
        taskId: $taskId,
        result: $out.result,
        units: $out.units,
        computeMs: nowMs() - $started
    };
}

# --- verbose output -------------------------------------------------------------

/**
 * The longest payload or result shown at `-vvv`, in characters.
 */
export def const SHOW_CHARS as int init 200;

# -v: each task as it arrives; -vvv: with its payload.
func logReceived(
    lg as log.Logger,
    verbose as int,
    slot as int,
    taskId as string,
    jobId as string,
    kindName as string,
    payload as json.Value) {
    if ($verbose < 1) {
        return;
    }
    def fields as map of string to string init {
        "task": $taskId,
        "job": $jobId,
        "kind": $kindName,
        "slot": "{$slot}"
    };
    if ($verbose >= 3) {
        $fields["payload"] = shorten(json.encode($payload));
    }
    log.info($lg, "task received", $fields);
}

# -vv: each task as it ends, with its time and units; -vvv: with its result. A failed
# task is always logged.
func logFinished(lg as log.Logger, verbose as int, slot as int, outcome as proto.Msg) {
    match ($outcome) {
        when Result(r) {
            if ($verbose < 2) {
                return;
            }
            def fields as map of string to string init {
                "task": $r.taskId,
                "slot": "{$slot}",
                "ms": "{$r.computeMs}",
                "units": "{$r.units}"
            };
            if ($verbose >= 3) {
                $fields["result"] = shorten(json.encode($r.result));
            }
            log.info($lg, "task done", $fields);
        }
        when Failed(f) {
            log.warn(
                $lg,
                "task failed",
                {"task": $f.taskId, "slot": "{$slot}", "error": $f.errorKind + ": " + $f.message});
        }
        else {
        }
    }
}

/**
 * Text cut to `SHOW_CHARS` characters, marked when cut.
 * @param text {string} the text
 * @return {string} the text, or its start and "..."
 */
export func shorten(text as string) {
    if (len($text) <= SHOW_CHARS) {
        return $text;
    }
    return $text[..SHOW_CHARS] + "...";
}

# --- helpers --------------------------------------------------------------------

# Read the master's Challenge and return its nonce.
func challengeNonce(conn as net.Conn) {
    net.setReadDeadline($conn, 10000);
    def m as proto.Msg init wire.receive($conn, proto.MAX_FRAME);
    net.setReadDeadline($conn, 0);
    match ($m) {
        when Challenge(c) { return $c.nonce; }
        else {
            throw Error{kind: "proto", message: "proto: expected Challenge, got " + proto.name($m)};
        }
    }
}

# Discover the master, asking again every RETRY_MS; "" when a signal ends the wait.
func findMaster(port as int, lg as log.Logger) {
    def told as bool init false;
    while (true) {
        def found as list of string init beacon.discover($port, beacon.DISCOVER_MS);
        if (len($found) > 0) {
            return $found[0];
        }
        if (not $told) {
            log.info($lg, "looking for a master", {"port": "{$port}"});
            $told = true;
        }
        if (pause(RETRY_MS)) {
            return "";
        }
    }
}

# Wait, watching for INT and TERM; true when one arrived.
func pause(ms as int) {
    def waited as int init 0;
    while ($waited < $ms) {
        sleepMs(POLL_MS);
        $waited = $waited + POLL_MS;
        if (os.gotSignal("int") or os.gotSignal("term")) {
            return true;
        }
    }
    return false;
}

func stopAll(workers as list of task of int) {
    for (def t in $workers) {
        task.cancel($t);
        task.discard($t);
    }
}

func hostName() {
    if (os.hasEnv("HOSTNAME") and os.getEnv("HOSTNAME") != "") {
        return os.getEnv("HOSTNAME");
    }
    if (fs.isFile("/etc/hostname")) {
        def h as string init strings.trim(fs.readString("/etc/hostname"));
        if ($h != "") {
            return $h;
        }
    }
    return "worker";
}

func sleepMs(ms as int) {
    time.sleep(time.fromMilliseconds($ms));
}

func nowMs() {
    return time.unixMilliseconds(time.now());
}
