# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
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
 * second one leaves at once (the master puts its tasks back in the queues), also
 * while the worker waits for a master that does not answer. USR2 toggles pause.
 * The master can send the same commands; they arrive as the answer to a heartbeat.
 *
 * **Losing the master.** A broken control connection, or an answer missing for
 * `proto.ANSWER_MS`, ends the session: the slots stop and the worker finds the
 * master again and registers anew (a restarted master gives it a new node id). A
 * master that refuses the worker (wrong token or protocol, none of its kinds
 * served) ends it with status 1.
 *
 * **Which master.** With a token, the worker sends nothing past its opening to a
 * master that has not proved the token in `Welcome`. One found by discovery that
 * fails is skipped (the next answer, or discovery again after a growing pause);
 * one given with `--master` ends the worker with status 1.
 *
 * **Which tasks.** Only the kinds the master confirmed in `Welcome.queues` and this
 * worker serves are run; a task of any other kind is answered with `Failed`
 * (`errorKind` "kind"). A result too large for a frame is answered with `Failed`
 * (`errorKind` "limit").
 *
 * **exec.** The `exec` kind runs programs, and only from the directory given with
 * `--exec-dir` (set for the process as `exec.EXEC_DIR_ENV`); a worker without one
 * does not serve `exec`.
 * @module worker
 * @author mplx <mplx@jennifer-lang.dev>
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

# A session's outcome when the master did not prove the token.
def const IMPOSTOR as int init -2;

/**
 * The longest pause between two discoveries when only impostors answer, in
 * milliseconds.
 */
export def const MAX_BACKOFF_MS as int init 30000;

# How long a worker that is leaving waits for the master to acknowledge it.
def const LEAVE_MS as int init 2000;

# How often a waiting loop looks at signals, in milliseconds.
def const POLL_MS as int init 100;

/**
 * Run a worker with this build's kinds until it is told to stop.
 * @param c {config.WorkerConfig} the configuration
 * @return {int} the exit status: 0 after a drain or leave, 1 when refused, 2 for a bad queue
 */
export func main(c as config.WorkerConfig) as int {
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
    lg as log.Logger) as int {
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
    def served as map of string to kind.Kind;
    for (def q in $names) {
        $served[$q] = $kindsByName[$q];
    }
    def backoff as int init RETRY_MS;
    while (true) {
        def addrs as list of string init [$c.master];
        if ($c.master == "") {
            $addrs = findMaster($c.discoveryPort, $c.token, $lg);
            if (len($addrs) == 0) {
                return 0;
            }
        }
        def code as int init IMPOSTOR;
        for (def addr in $addrs) {
            $code = session($addr, $c.token, $name, $refs, $slots, $served, $lg, $c.verbose);
            if ($code != IMPOSTOR) {
                break;
            }
            if ($c.master == "") {
                log.warn($lg, "the master did not prove the token", {"address": $addr});
            }
        }
        def waitMs as int init RETRY_MS;
        if ($code == IMPOSTOR) {
            if ($c.master != "") {
                log.error(
                    $lg,
                    "the master did not prove the token: a different token, or not the master",
                    {"address": $c.master});
                return 1;
            }
            $waitMs = $backoff;
            $backoff = nextBackoff($backoff);
        } elseif ($code != AGAIN) {
            return $code;
        } else {
            $backoff = RETRY_MS;
        }
        if (pause($waitMs)) {
            return 0;
        }
    }
}

/**
 * The pause before the next discovery after only impostors answered: double the
 * last, at most `MAX_BACKOFF_MS`.
 * @param ms {int} the last pause
 * @return {int} the next
 */
export func nextBackoff(ms as int) as int {
    if ($ms * 2 > MAX_BACKOFF_MS) {
        return MAX_BACKOFF_MS;
    }
    return $ms * 2;
}

/**
 * The kinds a worker runs for a master: the ones it serves that the master named in
 * `Welcome.queues`.
 * @param served {map of string to kind.Kind} the kinds this worker serves
 * @param queues {list of string} `Welcome.queues`
 * @return {map of string to kind.Kind} the kinds to run
 * @throws {Error} kind "proto" for a queue this worker does not serve
 */
export func runnable(
    served as map of string to kind.Kind,
    queues as list of string) as map of string to kind.Kind {
    def out as map of string to kind.Kind;
    for (def q in $queues) {
        if (not maps.has($served, $q)) {
            throw Error{
                kind: "proto",
                message: "proto: the master named kind " + $q + ", which this worker does not serve"
            };
        }
        $out[$q] = $served[$q];
    }
    return $out;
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
export func servedKinds(
    requested as list of string,
    available as list of string,
    canExec as bool) as list of string {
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

# The outcome of one exchange run in a task of its own: the answer, or the error.
def struct Reply {
    ok as bool,
    msg as proto.Msg,
    conn as net.Conn,
    errKind as string,
    errMessage as string
};

# What the worker has been told to do so far, and the command it still owes the
# master (one that arrived as a signal while a request was in flight).
def struct Mode {
    draining as bool,
    paused as bool,
    leaving as bool,
    owed as string
};

# A reply waited for while watching signals: `abandoned` when a signal made the
# worker leave before the reply came.
def struct Watched {
    reply as Reply,
    mode as Mode,
    abandoned as bool
};

func noReply() {
    def conn as net.Conn;
    return Reply{ok: false, msg: proto.Msg.Heartbeat, conn: $conn, errKind: "", errMessage: ""};
}

# One registration with one master, until it ends: an exit status, AGAIN or IMPOSTOR.
func session(
    addr as string,
    secret as string,
    name as string,
    refs as list of string,
    slots as int,
    served as map of string to kind.Kind,
    lg as log.Logger,
    verbose as int) {
    # Nothing is held yet, so the first INT or TERM ends the wait.
    def opened as Watched init watch(
        opener(
            $addr,
            proto.Msg.Hello{
                protocol: release.PROTOCOL,
                node: $name,
                kinds: $refs,
                slots: $slots,
                nonce: "",
                proof: ""
            },
            $secret),
        Mode{draining: true, paused: false, leaving: false, owed: ""},
        $lg);
    if ($opened.abandoned) {
        log.info($lg, "stopping", {});
        return 0;
    }
    def r as Reply init $opened.reply;
    if (not $r.ok) {
        wire.closeQuietly($r.conn);
        if ($r.errKind == "auth") {
            return IMPOSTOR;
        }
        log.warn(
            $lg,
            "cannot reach the master",
            {"address": $addr, "error": $r.errKind + ": " + $r.errMessage});
        return AGAIN;
    }
    def conn as net.Conn init $r.conn;
    defer wire.closeQuietly($conn);
    match ($r.msg) {
        when Welcome(w) {
            if (len($w.queues) == 0) {
                log.error(
                    $lg,
                    "the master runs none of this worker's kinds",
                    {"kinds": strings.join($refs, ",")});
                leaveQuietly($conn);
                return 1;
            }
            def kindsToRun as map of string to kind.Kind;
            def problem as string init "";
            try {
                $kindsToRun = runnable($served, $w.queues);
            } catch (e) {
                $problem = $e.message;
            }
            if ($problem == "" and $w.heartbeatMs < 1) {
                $problem = "heartbeatMs must be positive";
            }
            if ($problem != "") {
                log.warn($lg, "unusable Welcome", {"address": $addr, "error": $problem});
                return AGAIN;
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
                    $kindsToRun,
                    $lg,
                    $verbose);
            }
            defer stopAll($workers);
            return beat($conn, $w.heartbeatMs, $lg);
        }
        when Refused(x) {
            log.error($lg, "the master refused this worker", {"reason": $x.reason});
            return 1;
        }
        else {
            log.warn($lg, "unexpected answer to Hello", {"answer": proto.name($r.msg)});
            return AGAIN;
        }
    }
}

# Connect and open in a task of its own, so that signals are seen meanwhile.
func opener(addr as string, opening as proto.Msg, secret as string) {
    return spawn {
        def r as Reply init noReply();
        try {
            $r.conn = net.connect($addr);
            $r.msg = wire.open($r.conn, $opening, $secret);
            $r.ok = true;
        } catch (e) {
            if ($e.kind == "cancelled") {
                wire.closeQuietly($r.conn);
                throw $e;
            }
            $r.errKind = $e.kind;
            $r.errMessage = $e.message;
        }
        return $r;
    };
}

# One request and its answer, in a task of its own.
func asker(conn as net.Conn, m as proto.Msg) {
    return spawn {
        def r as Reply init noReply();
        try {
            $r.msg = wire.request($conn, $m, proto.MAX_FRAME, proto.ANSWER_MS);
            $r.ok = true;
        } catch (e) {
            if ($e.kind == "cancelled") {
                throw $e;
            }
            $r.errKind = $e.kind;
            $r.errMessage = $e.message;
        }
        return $r;
    };
}

# Wait for a reply, acting on signals every POLL_MS; a signal that makes the worker
# leave abandons the request.
func watch(t as task of Reply, mode as Mode, lg as log.Logger) {
    while (true) {
        def done as bool init true;
        def r as Reply init noReply();
        try {
            $r = task.waitTimeout($t, POLL_MS);
        } catch (e) {
            if ($e.kind != "timeout" or task.poll($t)) {
                throw $e;
            }
            $done = false;
        }
        if ($done) {
            return Watched{reply: $r, mode: $mode, abandoned: false};
        }
        $mode = onSignals($mode, $lg);
        if ($mode.leaving) {
            task.cancel($t);
            task.discard($t);
            return Watched{reply: noReply(), mode: $mode, abandoned: true};
        }
    }
}

# Heartbeats and commands until the session ends.
func beat(conn as net.Conn, heartbeatMs as int, lg as log.Logger) {
    def mode as Mode init Mode{draining: false, paused: false, leaving: false, owed: ""};
    while (true) {
        $mode = awaitBeat($heartbeatMs, $mode, $lg);
        while (not $mode.leaving and $mode.owed != "") {
            def action as string init $mode.owed;
            $mode.owed = "";
            def told as Watched init watch(
                asker($conn, proto.Msg.Control{action: $action}),
                $mode,
                $lg);
            $mode = $told.mode;
            if ($told.abandoned) {
                log.info($lg, "leaving now", {});
                return 0;
            }
            if (not $told.reply.ok) {
                return lost($mode, $told.reply, $lg);
            }
        }
        if ($mode.leaving) {
            log.info($lg, "leaving now", {});
            leaveQuietly($conn);
            return 0;
        }
        def beaten as Watched init watch(asker($conn, proto.Msg.Heartbeat), $mode, $lg);
        $mode = $beaten.mode;
        if ($beaten.abandoned) {
            # The connection is mid-request: closing it tells the master the node left.
            log.info($lg, "leaving now", {});
            return 0;
        }
        if (not $beaten.reply.ok) {
            return lost($mode, $beaten.reply, $lg);
        }
        def reply as proto.Msg init $beaten.reply.msg;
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
            else {
                log.warn($lg, "unexpected answer to Heartbeat", {"answer": proto.name($reply)});
                return AGAIN;
            }
        }
    }
}

# The control connection broke or the master stopped answering.
func lost(mode as Mode, r as Reply, lg as log.Logger) {
    if ($mode.draining) {
        # Nothing left to drain to: the tasks held are the master's to requeue.
        log.info($lg, "lost the master while draining, leaving", {});
        return 0;
    }
    log.warn($lg, "lost the master", {"error": $r.errKind + ": " + $r.errMessage});
    return AGAIN;
}

# Wait one heartbeat, acting on signals as they arrive.
func awaitBeat(heartbeatMs as int, mode as Mode, lg as log.Logger) {
    def waited as int init 0;
    while ($waited < $heartbeatMs and not $mode.leaving and $mode.owed == "") {
        sleepMs(POLL_MS);
        $waited = $waited + POLL_MS;
        $mode = onSignals($mode, $lg);
    }
    return $mode;
}

# INT or TERM: drain the first time, leave the second. USR2: toggle pause. What the
# master must hear is left in `owed` for the next request.
func onSignals(mode as Mode, lg as log.Logger) {
    if (os.gotSignal("int") or os.gotSignal("term")) {
        if ($mode.draining) {
            $mode.leaving = true;
            return $mode;
        }
        log.info($lg, "draining: finishing the tasks held, then leaving", {});
        $mode.draining = true;
        $mode.owed = "drain";
    }
    if (os.gotSignal("usr2") and not $mode.draining) {
        $mode.paused = not $mode.paused;
        $mode.owed = pauseAction($mode.paused);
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

# Tell the master the node leaves, waiting briefly for its answer; the closing
# connection tells it anyway.
func leaveQuietly(conn as net.Conn) {
    try {
        wire.request($conn, proto.Msg.Control{action: "leave"}, proto.MAX_FRAME, LEAVE_MS);
    } catch (e) {
        if ($e.kind == "cancelled") {
            throw $e;
        }
    }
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
        def welcome as proto.Msg init wire.open(
            $conn,
            proto.Msg.Attach{
                protocol: release.PROTOCOL,
                nodeId: $nodeId,
                slot: $slot,
                nonce: "",
                proof: ""
            },
            $secret);
        if (proto.name($welcome) == "Welcome") {
            return serveSlot($conn, $queues, $kindsByName, $slot, $lg, $verbose);
        }
        match ($welcome) {
            when Refused(r) {
                log.warn(
                    $lg,
                    "the master refused a slot",
                    {"slot": "{$slot}", "reason": $r.reason});
                return 0;
            }
            when Problem(p) {
                log.warn(
                    $lg,
                    "the master refused a slot",
                    {"slot": "{$slot}", "error": $p.errorKind + ": " + $p.message});
                return AGAIN;
            }
            else {
                log.warn(
                    $lg,
                    "unexpected answer to Attach",
                    {"slot": "{$slot}", "answer": proto.name($welcome)});
                return AGAIN;
            }
        }
    } catch (e) {
        if ($e.kind == "cancelled") {
            throw $e;
        }
        if ($e.kind == "auth") {
            log.warn($lg, "the master did not prove the token", {"slot": "{$slot}"});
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
        def m as proto.Msg init wire.request(
            $conn,
            proto.Msg.Lease{queues: $queues},
            proto.MAX_FRAME,
            proto.ANSWER_MS);
        match ($m) {
            when Task(t) {
                logReceived($lg, $verbose, $slot, $t.taskId, $t.jobId, $t.kind, $t.payload);
                def outcome as proto.Msg init fitted(
                    execute($kindsByName, $t.taskId, $t.kind, $t.payload),
                    $t.taskId,
                    proto.MAX_FRAME);
                logFinished($lg, $verbose, $slot, $outcome);
                wire.request($conn, $outcome, proto.MAX_FRAME, proto.ANSWER_MS);
            }
            when Idle(i) { sleepMs($i.retryMs); }
            when Refused(r) {
                log.info(
                    $lg,
                    "the master stopped a slot",
                    {"slot": "{$slot}", "reason": $r.reason});
                return 0;
            }
            else {
                log.warn(
                    $lg,
                    "unexpected answer to Lease",
                    {"slot": "{$slot}", "answer": proto.name($m)});
                return AGAIN;
            }
        }
    }
}

/**
 * The outcome to send for a task: `outcome` itself, or `Failed` with `errorKind`
 * "limit" when it does not fit in a frame of `maxBytes`.
 * @param outcome {proto.Msg} `Result` or `Failed`
 * @param taskId {string} the task
 * @param maxBytes {int} the frame cap
 * @return {proto.Msg} the message to send
 */
export func fitted(outcome as proto.Msg, taskId as string, maxBytes as int) as proto.Msg {
    def problem as string init "";
    try {
        proto.frame($outcome, $maxBytes);
    } catch (e) {
        if ($e.kind != "limit") {
            throw $e;
        }
        $problem = $e.message;
    }
    if ($problem == "") {
        return $outcome;
    }
    return proto.Msg.Failed{
        taskId: $taskId,
        errorKind: "limit",
        message: "the result is too large to send: " + $problem
    };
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
    payload as json.Value) as proto.Msg {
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
export func shorten(text as string) as string {
    if (len($text) <= SHOW_CHARS) {
        return $text;
    }
    return $text[..SHOW_CHARS] + "...";
}

# --- helpers --------------------------------------------------------------------

# Discover masters, asking again every RETRY_MS: every address that answered, in
# the order of the answers; none when a signal ends the wait.
func findMaster(port as int, secret as string, lg as log.Logger) {
    def told as bool init false;
    while (true) {
        def found as list of string init beacon.discover($port, beacon.DISCOVER_MS, $secret);
        if (len($found) > 0) {
            return $found;
        }
        if (not $told) {
            log.info($lg, "looking for a master", {"port": "{$port}"});
            $told = true;
        }
        if (pause(RETRY_MS)) {
            return [];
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
