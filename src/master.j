# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.28.0
# pragma-jennifer-capability: net

/**
 * The master: one scheduler that owns all state, serves workers and clients over
 * TCP, answers discovery over UDP, and keeps its records in the store.
 *
 * **One owner.** `spawn` copies its scope, so tasks share no memory. The state lives
 * in one place, the actor loop in `run`; everything else talks to it through one
 * channel of `Event`s:
 *
 *     accept task  --spawns-->  one task per connection  --Event{..., reply}-->  actor
 *     discovery task (UDP, answers on its own)                                    |
 *                                                     the actor's own clock: expire,
 *                                                     refill, save, signals, exit
 *
 * A connection task reads a request from its socket, sends the actor an event
 * carrying a reply channel, and writes the answer (a `proto.Msg`) back. So every
 * connection is strictly request and reply, read by one task, and the actor never
 * touches a socket.
 *
 * **Connections.** Each starts with `Challenge`; the opening decides the rest:
 *
 *     Hello   a worker's control connection: Heartbeat, Control
 *     Attach  one of its slots: Lease, Result, Failed
 *     Client  `submit`: Submit, Query
 *
 * **Commands for a worker** (pause, drain, leave from the master's side) take effect
 * in the state at once and reach the worker as the answer to its next heartbeat;
 * the master never writes to a worker unasked. A worker whose control connection
 * closes has left: its leases return to the queues at once. A slot whose
 * connection closes loses its lease the same way.
 *
 * **Uploads.** A `Submit` may carry files; each is stored in the job's input
 * directory and the job option of the same name is set to the stored path.
 * @module master
 * @author mplx <jennifer@mplx.dev>
 * @license LGPL-3.0-only
 */

use fs;
use os;
use net;
use json;
use maps;
use path;
use task;
use time;
use io;
use term;
use channel;
use strings;
use convert;

import "log.j";
import "screen.j";
import "./tui.j" as tui;
import "./kind.j" as kind;
import "./kinds.j" as kinds;
import "./proto.j" as proto;
import "./wire.j" as wire;
import "./state.j" as state;
import "./store.j" as store;
import "./beacon.j" as beacon;
import "./config.j" as config;
import "./release.j" as release;

/**
 * How often the actor runs its clock (expiry, planning, saving, signals) when no
 * event wakes it, in milliseconds.
 */
export def const TICK_MS as int init 100;

/**
 * How long a new connection may take to send its opening message.
 */
export def const OPENING_MS as int init 10000;

/**
 * How long a connection task waits for the actor's answer before giving up.
 */
export def const ANSWER_MS as int init 30000;

/**
 * A request to the actor. Every variant with a `reply` gets exactly one answer.
 */
export def enum Event {
    Register{name as string, refs as list of string, slots as int, reply as channel of proto.Msg},
    Attach{nodeId as string, slot as int, reply as channel of proto.Msg},
    Beat{nodeId as string, reply as channel of proto.Msg},
    Command{nodeId as string, action as string, fromWorker as bool, reply as channel of proto.Msg},
    Lease{nodeId as string, slot as int, reply as channel of proto.Msg},
    Result{
        nodeId as string,
        taskId as string,
        result as json.Value,
        units as int,
        computeMs as int,
        reply as channel of proto.Msg
    },
    Failure{
        nodeId as string,
        taskId as string,
        errorKind as string,
        message as string,
        reply as channel of proto.Msg
    },
    Submit{
        kind as string,
        priority as int,
        spec as json.Value,
        files as json.Value,
        reply as channel of proto.Msg
    },
    Query{jobId as string, reply as channel of proto.Msg},
    SlotLost{nodeId as string, slot as int},
    NodeLost{nodeId as string},
    Cancel{jobId as string, reply as channel of proto.Msg},
    Clear{reply as channel of proto.Msg},
    Prioritize{jobId as string, priority as int, reply as channel of proto.Msg},
    Tick,
    Stop
};

/**
 * A started master: its sockets and the actor's inbox. Every field is a handle, so
 * copies (into tasks, into tests) all refer to the same master.
 * @field address {string} the TCP address workers and clients connect to
 * @field port {int} its port
 * @field listener {net.Listener} the TCP listener
 * @field discovery {net.UDPSocket} the discovery socket, when `discovering`
 * @field discovering {bool} whether discovery is answered
 * @field inbox {channel of Event} the actor's inbox
 */
export def struct Master {
    address as string,
    port as int,
    listener as net.Listener,
    discovery as net.UDPSocket,
    discovering as bool,
    inbox as channel of Event
};

# --- running --------------------------------------------------------------------

/**
 * Run a master with this build's kinds until it is stopped: a signal (INT, TERM),
 * `stop`, or, with `exitWhenDone`, the end of the last job.
 * @param c {config.MasterConfig} the configuration
 * @return {int} the exit status: 0 after a clean stop, 1 when the store fails
 */
export func main(c as config.MasterConfig) {
    def limits as state.Limits init state.defaults();
    $limits.taskMs = $c.taskMs;
    $limits.agingMs = $c.agingS * 1000;
    def screenOn as bool init not $c.headless and os.isTerminal("stdout") and
        os.isTerminal("stdin");
    # With the screen up, log lines would scribble over it: they go to a file.
    def lg as log.Logger init log.toStderr("text", "info");
    if ($screenOn) {
        fs.mkdirAll($c.dataDir);
        $lg = log.toFile("text", "info", path.join($c.dataDir, LOG_FILE));
    }
    def m as Master init start($c, $limits);
    log.info(
        $lg,
        "master listening",
        {"address": $m.address, "data": $c.dataDir, "version": release.VERSION});
    os.catchSignal("int");
    os.catchSignal("term");
    if (not $screenOn) {
        return run($m, $c, $limits, kinds.registry(), $lg, headless());
    }
    def terminal as term.State init screen.begin();
    def info as tui.Info init tui.Info{
        address: $m.address,
        dataDir: $c.dataDir,
        startedMs: now(),
        nowMs: now()
    };
    def code as int init run(
        $m,
        $c,
        $limits,
        kinds.registry(),
        $lg,
        display(screen.startInput(), $info));
    screen.end($terminal);
    io.printf("%s master stopped; its log is %s\n", release.NAME, path.join($c.dataDir, LOG_FILE));
    return $code;
}

/**
 * Bind the sockets and start accepting; the actor does not run yet (`run`).
 * @param c {config.MasterConfig} the configuration (port 0 binds a free port)
 * @param limits {state.Limits} the scheduler's tunables
 * @return {Master} the started master
 * @throws {Error} a `net` error when a port cannot be bound
 */
export func start(c as config.MasterConfig, limits as state.Limits) {
    def listener as net.Listener init net.listen(":{$c.port}");
    def bound as string init net.address($listener);
    def port as int init convert.toInt($bound[strings.lastIndexOf($bound, ":") + 1..]);
    def inbox as channel of Event init channel.make(256);
    def m as Master init Master{
        address: "127.0.0.1:{$port}",
        port: $port,
        listener: $listener,
        discovery: net.listenUDP("127.0.0.1:0"),
        discovering: false,
        inbox: $inbox
    };
    if ($c.discoveryPort > 0) {
        net.close($m.discovery);
        $m.discovery = net.listenUDP(":{$c.discoveryPort}");
        $m.discovering = true;
        task.discard(responder($m.discovery, $port));
    } else {
        net.close($m.discovery);
    }
    task.discard(acceptor($listener, $inbox, $c.token, $limits.heartbeatMs));
    return $m;
}

/**
 * Ask a running master to stop. It saves, closes its sockets, and `run` returns 0.
 * @param m {Master} the master
 */
export func stop(m as Master) {
    try {
        channel.send($m.inbox, Event.Stop);
    } catch (e) {
        if ($e.kind != "closed") {
            throw $e;
        }
    }
}

/**
 * Send a command to a node, as the master's own operator would: "pause", "resume",
 * "drain" or "leave". The worker learns it on its next heartbeat.
 * @param m {Master} the master
 * @param nodeId {string} the node
 * @param action {string} the action
 * @return {proto.Msg} `Ack`, or `Problem` for an unknown node or a refused transition
 */
export func command(m as Master, nodeId as string, action as string) {
    def reply as channel of proto.Msg init channel.make(1);
    channel.send(
        $m.inbox,
        Event.Command{nodeId: $nodeId, action: $action, fromWorker: false, reply: $reply});
    return channel.recvTimeout($reply, ANSWER_MS);
}

/**
 * The actor: restore the state from the store, then serve events and run the clock
 * until stopped. Saves on the way out.
 * @param m {Master} the started master
 * @param c {config.MasterConfig} the configuration
 * @param limits {state.Limits} the scheduler's tunables
 * @param kindsByName {map of string to kind.Kind} the kinds to run
 * @param lg {log.Logger} where to log
 * @param shown {Display} the terminal UI, or `headless()`
 * @return {int} the exit status: 0 after a clean stop, 1 when the store fails
 */
export func run( # lint-disable: L201
    m as Master,
    c as config.MasterConfig,
    limits as state.Limits,
    kindsByName as map of string to kind.Kind,
    lg as log.Logger,
    shown as Display) {
    # The loop is one dispatch over the events; split up, its flow would be harder to
    # follow, so the statement-count check (L201) is silenced on the signature.
    def b as store.Backend init store.flat($c.dataDir);
    def s as state.State init store.recover($b, $limits, $kindsByName, now());
    if (len($s.jobOrder) > 0) {
        log.info(
            $lg,
            "state restored",
            {"jobs": "{len($s.jobOrder)}", "store": store.describe($b)});
    }
    def p as store.Pacer init store.pacer($c.persistMs);
    # Commands for workers, delivered as the answer to their next heartbeat.
    def pending as map of string to list of string;
    # The last status logged for each job.
    def announced as map of string to string;
    for (def id in $s.jobOrder) {
        $announced[$id] = statusName($s.jobs[$id].status);
    }
    def lastTick as int init 0;
    def running as bool init true;
    def code as int init 0;
    while ($running) {
        def ev as Event init nextEvent($m.inbox);
        def t as int init now();
        match ($ev) {
            when Register(r) {
                $s = onRegister($s, $r.name, $r.refs, $r.slots, $r.reply, $limits, $lg, $t);
            }
            when Attach(a) { onAttach($s, $a.nodeId, $a.slot, $a.reply, $limits); }
            when Beat(h) {
                if (maps.has($pending, $h.nodeId) and len($pending[$h.nodeId]) > 0) {
                    answer($h.reply, proto.Msg.Control{action: $pending[$h.nodeId][0]});
                    $pending[$h.nodeId] = $pending[$h.nodeId][1..];
                } else {
                    $s = onBeat($s, $h.nodeId, $h.reply, $t);
                }
            }
            when Command(x) {
                def problem as string init state.controlError($s, $x.nodeId, $x.action);
                if ($problem != "") {
                    answer($x.reply, proto.Msg.Problem{errorKind: "state", message: $problem});
                } else {
                    $s = state.control($s, $x.nodeId, $x.action, $t);
                    $pending = queueCommand($pending, $x.nodeId, $x.action, $x.fromWorker);
                    answer($x.reply, proto.Msg.Ack{accepted: true});
                    log.info(
                        $lg,
                        "node " + $x.action,
                        {"node": $x.nodeId, "by": byWhom($x.fromWorker)});
                }
            }
            when Lease(l) { $s = onLease($s, $l.nodeId, $l.slot, $l.reply, $limits, $t); }
            when Result(r) {
                answer($r.reply, proto.Msg.Ack{accepted: state.accepts($s, $r.taskId)});
                $s = state.complete(
                    $s,
                    $r.taskId,
                    $r.nodeId,
                    $r.result,
                    $r.units,
                    $r.computeMs,
                    $t);
                $s = state.refill($s, $t);
            }
            when Failure(f) {
                $s = state.reportFailure($s, $f.taskId, $f.nodeId, $f.errorKind, $f.message, $t);
                answer($f.reply, proto.Msg.Ack{accepted: true});
                log.warn(
                    $lg,
                    "task failed",
                    {
                        "task": $f.taskId,
                        "node": $f.nodeId,
                        "error": $f.errorKind + ": " + $f.message
                    });
            }
            when Submit(x) {
                $s = onSubmit($s, $b, $x.kind, $x.priority, $x.spec, $x.files, $x.reply, $lg, $t);
            }
            when Query(q) {
                if (maps.has($s.jobs, $q.jobId)) {
                    answer($q.reply, report($s.jobs[$q.jobId], $s.kinds[$s.jobs[$q.jobId].kind]));
                } else {
                    answer(
                        $q.reply,
                        proto.Msg.Problem{errorKind: "state", message: "unknown job " + $q.jobId});
                }
            }
            when SlotLost(x) {
                if (maps.has($s.nodes, $x.nodeId)) {
                    $s = state.slotLost($s, $x.nodeId, $x.slot, $t);
                }
            }
            when NodeLost(x) {
                if (isLive($s, $x.nodeId)) {
                    $s = state.control($s, $x.nodeId, "leave", $t);
                    log.info($lg, "node left", {"node": $x.nodeId});
                }
            }
            when Cancel(x) {
                def problem as string init cancelError($s, $x.jobId);
                if ($problem != "") {
                    answer($x.reply, proto.Msg.Problem{errorKind: "state", message: $problem});
                } else {
                    $s = state.cancel($s, $x.jobId, $t);
                    answer($x.reply, proto.Msg.Ack{accepted: true});
                }
            }
            when Prioritize(x) {
                def problem as string init priorityError($s, $x.jobId, $x.priority);
                if ($problem != "") {
                    answer($x.reply, proto.Msg.Problem{errorKind: "state", message: $problem});
                } else {
                    $s = state.setPriority($s, $x.jobId, $x.priority, $t);
                    answer($x.reply, proto.Msg.Ack{accepted: true});
                    log.info($lg, "job priority", {"job": $x.jobId, "priority": "{$x.priority}"});
                }
            }
            when Clear(x) {
                $s = state.clear($s);
                answer($x.reply, proto.Msg.Ack{accepted: true});
                log.info($lg, "ended jobs and gone nodes cleared", {});
            }
            when Tick {
            }
            when Stop { $running = false; }
        }
        # Any event but a few may have changed something worth saving; the pacer
        # bounds how often a save happens.
        if (not isQuiet($ev)) {
            $p = store.touch($p);
        }
        if ($t - $lastTick >= TICK_MS) {
            $lastTick = $t;
            def before as int init $s.retries;
            $s = state.expire($s, $t);
            $s = state.refill($s, $t);
            if ($s.retries != $before) {
                $p = store.touch($p);
            }
            $announced = announce($lg, $s, $announced);
            if (shouldStop($lg, $s, $c.exitWhenDone)) {
                $running = false;
            }
        }
        # Progress lines call into the kinds; they are made here, from the parts they
        # need, so the state itself is never handed to a function that calls kinds
        # (such a parameter is copied on every call).
        def notes as map of string to string;
        if ($shown.on and $t - $shown.lastMs >= FRAME_MS) {
            for (def id in tui.visibleJobs($s, $shown.ui, $shown.prev.rows)) {
                $notes[$id] = kind.progress($s.kinds[$s.jobs[$id].kind], $s.jobs[$id].acc);
            }
        }
        if ($shown.on) {
            $shown = refresh($shown, $s, $notes, $m.inbox, $t);
            if ($shown.quit) {
                log.info($lg, "quit from the terminal", {});
                $running = false;
            }
        }
        if (store.due($p, $t) or (not $running and $p.dirty)) {
            $s = store.flush($b, $s);
            def saved as Saved init saveSnapshot($b, $s, $t);
            $b = $saved.backend;
            $p = store.saved($p, $t);
            if ($saved.problem != "") {
                log.error($lg, "cannot save, stopping", {"error": $saved.problem});
                $running = false;
                $code = 1;
            }
        }
    }
    shutdown($m);
    log.info($lg, "master stopped", {});
    return $code;
}

# --- the terminal UI ------------------------------------------------------------

/**
 * The master log's file name in the data directory, used while the screen is up.
 */
export def const LOG_FILE as string init "master.log";

/**
 * How often the screen is repainted, in milliseconds.
 */
export def const FRAME_MS as int init 250;

/**
 * The terminal UI as the actor runs it: the key reader, the UI state, the last frame
 * painted, and the answers still due to actions taken from the keyboard.
 * @field on {bool} whether there is a screen at all
 * @field input {screen.Input} the key reader
 * @field ui {tui.Ui} the UI state
 * @field prev {screen.Buffer} the last frame painted
 * @field painted {bool} whether `prev` is on the screen
 * @field lastMs {int} when it was painted
 * @field replies {list of channel of proto.Msg} answers due to keyboard actions
 * @field info {tui.Info} what the header shows
 * @field quit {bool} the operator asked to quit
 */
export def struct Display {
    on as bool,
    input as screen.Input,
    ui as tui.Ui,
    prev as screen.Buffer,
    painted as bool,
    lastMs as int,
    replies as list of channel of proto.Msg,
    info as tui.Info,
    quit as bool
};

/**
 * No screen: the master logs lines instead.
 * @return {Display} the display, off
 */
export func headless() {
    def input as screen.Input;
    return Display{
        on: false,
        input: $input,
        ui: tui.initial(),
        prev: screen.newScreen(1, 1),
        painted: false,
        lastMs: 0,
        replies: [],
        info: tui.Info{address: "", dataDir: "", startedMs: 0, nowMs: 0},
        quit: false
    };
}

func display(input as screen.Input, info as tui.Info) {
    def d as Display init headless();
    $d.on = true;
    $d.input = $input;
    $d.info = $info;
    return $d;
}

# One turn of the UI: take in answers to earlier actions, apply the keys pressed,
# and repaint when a frame is due.
func refresh(
    d as Display,
    s as state.State,
    notes as map of string to string,
    inbox as channel of Event,
    t as int) {
    $d = collectReplies($d);
    while (screen.hasKey($d.input)) {
        def step as tui.Step init tui.onKey($d.ui, screen.pollKey($d.input), $s);
        $d.ui = $step.ui;
        $d = perform($d, $step.action, $inbox);
    }
    if ($t - $d.lastMs < FRAME_MS) {
        return $d;
    }
    $d.lastMs = $t;
    $d.info.nowMs = $t;
    def rows as int init 24;
    def cols as int init 80;
    try {
        def size as term.Size init screen.size();
        $rows = $size.rows;
        $cols = $size.cols;
    } catch (e) {
        if ($e.kind == "cancelled") {
            throw $e;
        }
    }
    def frame as screen.Buffer init tui.draw($s, $d.ui, $d.info, $notes, $rows, $cols);
    if ($d.painted and $d.prev.rows == $rows and $d.prev.cols == $cols) {
        io.printf("%s", screen.diff($d.prev, $frame));
    } else {
        io.printf("%s%s", screen.clear(), screen.render($frame));
    }
    $d.prev = $frame;
    $d.painted = true;
    return $d;
}

# Carry out a keyboard action: as an event to the actor's own inbox, like any
# client's, its answer collected on a later turn.
func perform(d as Display, a as tui.Action, inbox as channel of Event) {
    if ($a.verb == "") {
        return $d;
    }
    if ($a.verb == "quit") {
        $d.quit = true;
        return $d;
    }
    def reply as channel of proto.Msg init channel.make(1);
    match ($a.verb) {
        when "cancel" { channel.send($inbox, Event.Cancel{jobId: $a.target, reply: $reply}); }
        when "clear" { channel.send($inbox, Event.Clear{reply: $reply}); }
        when "priority" {
            channel.send(
                $inbox,
                Event.Prioritize{jobId: $a.target, priority: $a.value, reply: $reply});
        }
        else {
            def ev as Event init Event.Command{
                nodeId: $a.target,
                action: $a.verb,
                fromWorker: false,
                reply: $reply
            };
            channel.send($inbox, $ev);
        }
    }
    $d.replies[] = $reply;
    $d.ui.message = $a.verb + "...";
    if ($a.target != "") {
        $d.ui.message = $a.target + ": " + $d.ui.message;
    }
    return $d;
}

func collectReplies(d as Display) {
    def waiting as list of channel of proto.Msg;
    for (def r in $d.replies) {
        if (channel.len($r) == 0) {
            $waiting[] = $r;
        } else {
            def m as proto.Msg init channel.recv($r);
            match ($m) {
                when Problem(p) { $d.ui.message = $p.message; }
                else { $d.ui.message = "done"; }
            }
        }
    }
    $d.replies = $waiting;
    return $d;
}

# --- the actor's helpers --------------------------------------------------------

# Why a job cannot be cancelled, or "".
func cancelError(s as state.State, jobId as string) {
    if (not maps.has($s.jobs, $jobId)) {
        return "unknown job " + $jobId;
    }
    if (not state.isOpen($s.jobs[$jobId])) {
        return "job " + $jobId + " has ended";
    }
    return "";
}

# Why a job's priority cannot be set, or "".
func priorityError(s as state.State, jobId as string, priority as int) {
    def problem as string init cancelError($s, $jobId);
    if ($problem == "" and ($priority < state.MIN_PRIORITY or $priority > state.MAX_PRIORITY)) {
        $problem = "priority {$priority} is out of range";
    }
    return $problem;
}

# What a save produced: the threaded backend, and why it failed ("" when it did not).
def struct Saved {
    backend as store.Backend,
    problem as string
};

func saveSnapshot(b as store.Backend, s as state.State, t as int) {
    def problem as string init "";
    def out as store.Backend init $b;
    try {
        $out = store.save($b, state.snapshot($s), $t);
    } catch (e) {
        if ($e.kind != "store") {
            throw $e;
        }
        $problem = $e.message;
    }
    return Saved{backend: $out, problem: $problem};
}

# The next event, or Tick when none arrives within TICK_MS.
func nextEvent(inbox as channel of Event) {
    def ev as Event init Event.Tick;
    try {
        $ev = channel.recvTimeout($inbox, TICK_MS);
    } catch (e) {
        if ($e.kind != "timeout") {
            throw $e;
        }
    }
    return $ev;
}

# Events that change nothing worth saving.
func isQuiet(ev as Event) {
    match ($ev) {
        when Tick { return true; }
        when Query(q) { return true; }
        when Attach(a) { return true; }
        else { return false; }
    }
}

func shouldStop(lg as log.Logger, s as state.State, exitWhenDone as bool) {
    if (os.gotSignal("int") or os.gotSignal("term")) {
        log.info($lg, "stopping on signal", {});
        return true;
    }
    if ($exitWhenDone and len($s.jobOrder) > 0 and state.isIdle($s)) {
        log.info($lg, "all jobs done, stopping", {});
        return true;
    }
    return false;
}

# A command from the master's side reaches the worker on its next heartbeat; one
# the worker sent itself needs no echo.
func queueCommand(
    pending as map of string to list of string,
    nodeId as string,
    action as string,
    fromWorker as bool) {
    if ($fromWorker) {
        return $pending;
    }
    if (not maps.has($pending, $nodeId)) {
        $pending[$nodeId] = [];
    }
    $pending[$nodeId][] = $action;
    return $pending;
}

func onRegister(
    s as state.State,
    name as string,
    refs as list of string,
    slots as int,
    reply as channel of proto.Msg,
    limits as state.Limits,
    lg as log.Logger,
    t as int) {
    if ($slots < 1 or $slots > config.MAX_SLOTS) {
        answer($reply, proto.Msg.Refused{reason: "slots must be 1..{config.MAX_SLOTS}"});
        return $s;
    }
    def id as string init state.nextNodeId($s);
    $s = state.register($s, $name, $refs, $slots, $t);
    def queues as list of string init $s.nodes[$id].queues;
    answer(
        $reply,
        proto.Msg.Welcome{nodeId: $id, queues: $queues, heartbeatMs: $limits.heartbeatMs});
    log.info(
        $lg,
        "node joined",
        {"node": $id, "name": $name, "slots": "{$slots}", "queues": strings.join($queues, ",")});
    return $s;
}

func onAttach(
    s as state.State,
    nodeId as string,
    slot as int,
    reply as channel of proto.Msg,
    limits as state.Limits) {
    if (isLive($s, $nodeId) and $slot >= 0 and $slot < $s.nodes[$nodeId].slots) {
        answer(
            $reply,
            proto.Msg.Welcome{
                nodeId: $nodeId,
                queues: $s.nodes[$nodeId].queues,
                heartbeatMs: $limits.heartbeatMs
            });
        return;
    }
    answer($reply, proto.Msg.Refused{reason: "unknown node, node gone, or no such slot"});
}

func onBeat(s as state.State, nodeId as string, reply as channel of proto.Msg, t as int) {
    if (not isLive($s, $nodeId)) {
        answer($reply, proto.Msg.Refused{reason: "node gone"});
        return $s;
    }
    $s = state.heartbeat($s, $nodeId, $t);
    answer($reply, proto.Msg.Ack{accepted: true});
    return $s;
}

func onLease(
    s as state.State,
    nodeId as string,
    slot as int,
    reply as channel of proto.Msg,
    limits as state.Limits,
    t as int) {
    if (not isLive($s, $nodeId)) {
        answer($reply, proto.Msg.Refused{reason: "node gone"});
        return $s;
    }
    def id as string init state.pick($s, $nodeId, $t);
    if ($id == "") {
        answer($reply, proto.Msg.Idle{retryMs: $limits.idleRetryMs});
        return $s;
    }
    $s = state.grant($s, $id, $nodeId, $slot, $t);
    def jobId as string init $s.tasks[$id].jobId;
    answer(
        $reply,
        proto.Msg.Task{
            taskId: $id,
            jobId: $jobId,
            kind: $s.jobs[$jobId].kind,
            index: $s.tasks[$id].index,
            payload: $s.tasks[$id].payload
        });
    $s = state.refill($s, $t);
    return $s;
}

func onSubmit(
    s as state.State,
    b as store.Backend,
    kindName as string,
    priority as int,
    spec as json.Value,
    files as json.Value,
    reply as channel of proto.Msg,
    lg as log.Logger,
    t as int) {
    def id as string init state.nextJobId($s);
    def problem as string init submitProblem($s, $kindName, $priority, $spec, $files);
    if ($problem == "") {
        $problem = beginError($s.kinds[$kindName], withFiles($b, $id, $spec, $files));
    }
    if ($problem != "") {
        answer($reply, proto.Msg.Problem{errorKind: "value", message: $problem});
        return $s;
    }
    # The kind's begin accepted this very spec just above, so submit does not throw.
    $s = state.submit($s, $kindName, $priority, withFiles($b, $id, $spec, $files), $t);
    answer($reply, proto.Msg.Accepted{jobId: $id});
    log.info($lg, "job submitted", {"job": $id, "kind": $kindName, "priority": "{$priority}"});
    return $s;
}

func now() {
    return time.unixMilliseconds(time.now());
}

func answer(reply as channel of proto.Msg, m as proto.Msg) {
    channel.send($reply, $m);
}

func isLive(s as state.State, nodeId as string) {
    return maps.has($s.nodes, $nodeId) and $s.nodes[$nodeId].status != state.NodeStatus.Gone;
}

func byWhom(fromWorker as bool) {
    if ($fromWorker) {
        return "worker";
    }
    return "master";
}

/**
 * A job status's name, as `Report` and the logs show it.
 * @param st {state.JobStatus} the status
 * @return {string} "Queued", "Running", "Finished", "Failed" or "Cancelled"
 */
export func statusName(st as state.JobStatus) {
    match ($st) {
        when Queued { return "Queued"; }
        when Running { return "Running"; }
        when Finished { return "Finished"; }
        when Failed { return "Failed"; }
        when Cancelled { return "Cancelled"; }
    }
}

# A job's Report. Takes the job and its kind, not the state: a function that calls
# into a kind copies any compound parameter it gets.
func report(j as state.Job, k as kind.Kind) {
    return proto.Msg.Report{
        jobId: $j.id,
        kind: $j.kind,
        status: statusName($j.status),
        planned: $j.planned,
        done: $j.done,
        progress: kind.progress($k, $j.acc),
        error: $j.error,
        result: $j.result
    };
}

# Log each job whose status changed since the last look.
func announce(lg as log.Logger, s as state.State, seen as map of string to string) {
    for (def id in $s.jobOrder) {
        def name as string init statusName($s.jobs[$id].status);
        if (not maps.has($seen, $id) or $seen[$id] != $name) {
            $seen[$id] = $name;
            def fields as map of string to string init {
                "job": $id,
                "status": $name,
                "tasks": "{$s.jobs[$id].done}"
            };
            if ($s.jobs[$id].error != "") {
                $fields["error"] = $s.jobs[$id].error;
            }
            log.info($lg, "job " + strings.lower($name), $fields);
        }
    }
    return $seen;
}

# Why a submission cannot be accepted, or "": checked before any file is written.
func submitProblem(
    s as state.State,
    kindName as string,
    priority as int,
    spec as json.Value,
    files as json.Value) {
    if (not maps.has($s.kinds, $kindName)) {
        return "this master does not run kind " + $kindName;
    }
    if ($priority < state.MIN_PRIORITY or $priority > state.MAX_PRIORITY) {
        return "priority {$priority} is out of range {state.MIN_PRIORITY}..{state.MAX_PRIORITY}";
    }
    def t as string init json.typeOf($spec);
    if ($t != "map" and $t != "null") {
        return "a job spec must be an object of options";
    }
    for (def name in json.keys($files)) {
        if (not isFileName($name)) {
            return "file name " + $name + " must be letters, digits, - or _";
        }
    }
    return "";
}

# What the kind's begin says about a spec, or "" when it accepts it: the check
# before `state.submit`, so the submit itself runs outside any `try`.
func beginError(k as kind.Kind, spec as json.Value) {
    def problem as string init "";
    try {
        kind.begin($k, $spec);
    } catch (e) {
        if ($e.kind == "cancelled") {
            throw $e;
        }
        $problem = $e.kind + ": " + $e.message;
    }
    return $problem;
}

# The job's spec with each uploaded file written to the job's input directory and
# its option set to the stored path. Writing twice writes the same content.
func withFiles(b as store.Backend, jobId as string, spec as json.Value, files as json.Value) {
    def out as json.Value init specOrEmpty($spec);
    if (len(json.keys($files)) == 0) {
        return $out;
    }
    def dir as string init store.inputDir($b, $jobId);
    for (def name in json.keys($files)) {
        def p as string init path.join($dir, $name);
        fs.writeString($p, json.asString($files, "/" + $name));
        $out = json.set($out, "/" + $name, $p);
    }
    return $out;
}

func specOrEmpty(spec as json.Value) {
    if (json.typeOf($spec) == "null") {
        return json.map();
    }
    return $spec;
}

def const FILE_NAME_CHARS as string init "abcdefghijklmnopqrstuvwxyz" +
    "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_";

func isFileName(name as string) {
    return $name != "" and len($name) <= 64 and strings.trimSet($name, FILE_NAME_CHARS) == "";
}

func shutdown(m as Master) {
    closeListener($m.listener);
    if ($m.discovering) {
        closeSocket($m.discovery);
    }
    channel.close($m.inbox);
}

func closeListener(l as net.Listener) {
    try {
        net.close($l);
    } catch (e) {
        return;
    }
}

func closeSocket(sock as net.UDPSocket) {
    try {
        net.close($sock);
    } catch (e) {
        return;
    }
}

# --- tasks ----------------------------------------------------------------------
# Each spawn sits in a small function of its own, so the scope it copies is only
# its parameters.

func responder(sock as net.UDPSocket, port as int) {
    return spawn {
        return beacon.serve($sock, $port);
    };
}

func acceptor(
    listener as net.Listener,
    inbox as channel of Event,
    secret as string,
    heartbeatMs as int) {
    return spawn {
        return acceptLoop($listener, $inbox, $secret, $heartbeatMs);
    };
}

# Accept until the listener closes; every connection gets its own task.
func acceptLoop(
    listener as net.Listener,
    inbox as channel of Event,
    secret as string,
    heartbeatMs as int) {
    def served as int init 0;
    while (true) {
        def conn as net.Conn;
        try {
            $conn = net.accept($listener);
        } catch (e) {
            if ($e.kind == "closed" or $e.kind == "cancelled") {
                return $served;
            }
            continue;
        }
        task.discard(connection($conn, $inbox, $secret, $heartbeatMs));
        $served = $served + 1;
    }
}

func connection(conn as net.Conn, inbox as channel of Event, secret as string, heartbeatMs as int) {
    return spawn {
        serveConnection($conn, $inbox, $secret, $heartbeatMs);
        return 0;
    };
}

# One connection from its challenge to its end. Any failure (the peer went away, a
# malformed frame, the master stopping) just ends it; what the connection held is
# released by the actor through NodeLost or SlotLost.
func serveConnection(
    conn as net.Conn,
    inbox as channel of Event,
    secret as string,
    heartbeatMs as int) {
    defer wire.closeQuietly($conn);
    try {
        def nonce as string init proto.nonce();
        wire.send(
            $conn,
            proto.Msg.Challenge{protocol: release.PROTOCOL, nonce: $nonce},
            proto.MAX_FRAME);
        net.setReadDeadline($conn, OPENING_MS);
        def opening as proto.Msg init wire.receive($conn, proto.MAX_FRAME);
        net.setReadDeadline($conn, 0);
        match ($opening) {
            when Hello(h) {
                if (refuse($conn, $h.protocol, $secret, $nonce, $h.proof)) {
                    return;
                }
                def reply as channel of proto.Msg init channel.make(1);
                channel.send(
                    $inbox,
                    Event.Register{name: $h.node, refs: $h.kinds, slots: $h.slots, reply: $reply});
                def welcome as proto.Msg init channel.recvTimeout($reply, ANSWER_MS);
                wire.send($conn, $welcome, proto.MAX_FRAME);
                match ($welcome) {
                    when Welcome(w) { controlLoop($conn, $inbox, $w.nodeId, $heartbeatMs); }
                    else { return; }
                }
            }
            when Attach(a) {
                if (refuse($conn, $a.protocol, $secret, $nonce, $a.proof)) {
                    return;
                }
                def reply as channel of proto.Msg init channel.make(1);
                channel.send($inbox, Event.Attach{nodeId: $a.nodeId, slot: $a.slot, reply: $reply});
                def welcome as proto.Msg init channel.recvTimeout($reply, ANSWER_MS);
                wire.send($conn, $welcome, proto.MAX_FRAME);
                if (proto.name($welcome) == "Welcome") {
                    slotLoop($conn, $inbox, $a.nodeId, $a.slot);
                }
            }
            when Client(x) {
                if (refuse($conn, $x.protocol, $secret, $nonce, $x.proof)) {
                    return;
                }
                wire.send(
                    $conn,
                    proto.Msg.Welcome{nodeId: "", queues: [], heartbeatMs: 0},
                    proto.MAX_FRAME);
                clientLoop($conn, $inbox);
            }
            else {
                wire.send(
                    $conn,
                    proto.Msg.Refused{reason: "expected Hello, Attach or Client"},
                    proto.MAX_FRAME);
            }
        }
    } catch (e) {
        if ($e.kind == "cancelled") {
            throw $e;
        }
    }
}

# Refuse a peer speaking another protocol or failing the secret; true when refused.
func refuse(conn as net.Conn, protocol as int, secret as string, nonce as string, given as string) {
    def reason as string init "";
    if ($protocol != release.PROTOCOL) {
        $reason = "protocol {$protocol}, this master speaks {release.PROTOCOL}";
    } elseif (not proto.checkProof($secret, $nonce, $given)) {
        $reason = "wrong or missing token";
    }
    if ($reason == "") {
        return false;
    }
    wire.send($conn, proto.Msg.Refused{reason: $reason}, proto.MAX_FRAME);
    return true;
}

func controlLoop(
    conn as net.Conn,
    inbox as channel of Event,
    nodeId as string,
    heartbeatMs as int) {
    defer tell($inbox, Event.NodeLost{nodeId: $nodeId});
    while (true) {
        # A worker beats every heartbeatMs; one silent for several beats is gone.
        net.setReadDeadline($conn, 5 * $heartbeatMs + 1000);
        def m as proto.Msg init wire.receive($conn, proto.MAX_FRAME);
        def reply as channel of proto.Msg init channel.make(1);
        match ($m) {
            when Heartbeat { channel.send($inbox, Event.Beat{nodeId: $nodeId, reply: $reply}); }
            when Control(x) {
                channel.send(
                    $inbox,
                    Event.Command{
                        nodeId: $nodeId,
                        action: $x.action,
                        fromWorker: true,
                        reply: $reply
                    });
            }
            else {
                wire.send(
                    $conn,
                    proto.Msg.Problem{
                        errorKind: "proto",
                        message: "a control connection takes Heartbeat and Control"
                    },
                    proto.MAX_FRAME);
                return;
            }
        }
        wire.send($conn, channel.recvTimeout($reply, ANSWER_MS), proto.MAX_FRAME);
    }
}

func slotLoop(conn as net.Conn, inbox as channel of Event, nodeId as string, slot as int) {
    defer tell($inbox, Event.SlotLost{nodeId: $nodeId, slot: $slot});
    while (true) {
        def m as proto.Msg init wire.receive($conn, proto.MAX_FRAME);
        def reply as channel of proto.Msg init channel.make(1);
        match ($m) {
            when Lease(l) {
                channel.send($inbox, Event.Lease{nodeId: $nodeId, slot: $slot, reply: $reply});
            }
            when Result(r) {
                channel.send(
                    $inbox,
                    Event.Result{
                        nodeId: $nodeId,
                        taskId: $r.taskId,
                        result: $r.result,
                        units: $r.units,
                        computeMs: $r.computeMs,
                        reply: $reply
                    });
            }
            when Failed(f) {
                channel.send(
                    $inbox,
                    Event.Failure{
                        nodeId: $nodeId,
                        taskId: $f.taskId,
                        errorKind: $f.errorKind,
                        message: $f.message,
                        reply: $reply
                    });
            }
            else {
                wire.send(
                    $conn,
                    proto.Msg.Problem{
                        errorKind: "proto",
                        message: "a slot connection takes Lease, Result and Failed"
                    },
                    proto.MAX_FRAME);
                return;
            }
        }
        wire.send($conn, channel.recvTimeout($reply, ANSWER_MS), proto.MAX_FRAME);
    }
}

func clientLoop(conn as net.Conn, inbox as channel of Event) {
    while (true) {
        def m as proto.Msg init wire.receive($conn, proto.MAX_UPLOAD);
        def reply as channel of proto.Msg init channel.make(1);
        match ($m) {
            when Submit(x) {
                channel.send(
                    $inbox,
                    Event.Submit{
                        kind: $x.kind,
                        priority: $x.priority,
                        spec: $x.spec,
                        files: $x.files,
                        reply: $reply
                    });
            }
            when Query(q) { channel.send($inbox, Event.Query{jobId: $q.jobId, reply: $reply}); }
            else {
                wire.send(
                    $conn,
                    proto.Msg.Problem{
                        errorKind: "proto",
                        message: "a client connection takes Submit and Query"
                    },
                    proto.MAX_FRAME);
                return;
            }
        }
        wire.send($conn, channel.recvTimeout($reply, ANSWER_MS), proto.MAX_FRAME);
    }
}

# Send an event without waiting for an answer; nothing to do if the master stopped.
func tell(inbox as channel of Event, ev as Event) {
    try {
        channel.send($inbox, $ev);
    } catch (e) {
        if ($e.kind != "closed") {
            throw $e;
        }
    }
}
