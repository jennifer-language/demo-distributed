# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * The master's terminal UI, pure: drawing the state into a `screen.Buffer`, and
 * turning keys into actions. No I/O; the master paints the buffer and carries out
 * the actions.
 *
 *     distributed master 0.1.0   127.0.0.1:7400   data var   up 4m12s
 *     jobs 1 running 0 queued 2 finished | tasks 8 queued 6 leased 412 done | nodes 3 ...
 *
 *     KIND        TASKS   UNITS/S  COMPUTE  OVERHEAD  OVERHEAD%
 *     pi            204      41.3   1.94 s    12 ms       0.6%
 *
 *     JOBS        PRIO  STATUS     TASKS      PROGRESS
 *   > j3  pi         5  Running    204/210    1224 hex digits from position 0, ...
 *
 *     NODES  NAME     STATUS    SLOTS  LEASED  DONE  FAILED  SEEN  QUEUES
 *     n1     alpha    Active        4       4   120       0    1s  wordcount,pi
 *
 *     tab jobs/nodes  up/down select  p pause/resume  d drain  l leave  x cancel  ...
 *
 * **Keys.** `tab` (or left/right) moves between the job and node lists; up/down (or
 * `k`/`j`) selects. On a node: `p` pause or resume, `d` drain, `l` leave. On a job:
 * `x` cancel, `+`/`-` priority. `c` clears ended jobs and gone nodes from the lists
 * (their files stay). `q` (or Ctrl-C) quits. Cancel, clear and quit ask first: `y`
 * confirms, any other key backs out.
 *
 * Units per second count worker time: what one slot gets through. Overhead is the
 * time from lease to result beyond the worker's compute time (network, queueing on
 * the master, JSON), as a share of the whole.
 * @module tui
 * @author mplx <jennifer@mplx.dev>
 * @license LGPL-3.0-only
 */

use io;
use math;
use maps;
use strings;
use convert;

import "screen.j";
import "./state.j" as state;
import "./release.j" as release;

/**
 * What the UI shows besides the state.
 * @field address {string} the master's TCP address
 * @field dataDir {string} its data directory
 * @field startedMs {int} when it started
 * @field nowMs {int} the time of this frame
 */
export def struct Info {
    address as string,
    dataDir as string,
    startedMs as int,
    nowMs as int
};

/**
 * Something the operator asked for: `verb` on `target`. Node verbs: "pause",
 * "resume", "drain", "leave"; job verbs: "cancel", "priority" (`value` is the new
 * priority); "clear"; "quit"; "" for nothing.
 * @field verb {string} the verb, "" for none
 * @field target {string} the node or job id
 * @field value {int} the new priority, for "priority"
 */
export def struct Action {
    verb as string,
    target as string,
    value as int
};

/**
 * The UI's own state.
 * @field focus {string} "jobs" or "nodes"
 * @field job {int} the selected job, an index into the state's job order
 * @field node {int} the selected node, an index into the node order
 * @field confirm {Action} an action waiting for `y`, verb "" when none
 * @field message {string} the status line
 */
export def struct Ui {
    focus as string,
    job as int,
    node as int,
    confirm as Action,
    message as string
};

/**
 * What a key did: the new UI state and the action to carry out (verb "" for none).
 * @field ui {Ui} the UI state
 * @field action {Action} the action
 */
export def struct Step {
    ui as Ui,
    action as Action
};

/**
 * The UI state at start: the job list focused, nothing selected yet.
 * @return {Ui} the state
 */
export func initial() as Ui {
    return Ui{focus: "jobs", job: -1, node: 0, confirm: none(), message: ""};
}

/**
 * Apply one key.
 * @param ui {Ui} the UI state
 * @param k {screen.Key} the key
 * @param s {state.State} the master's state (for what is selected)
 * @return {Step} the new UI state and any action
 */
export func onKey(ui as Ui, k as screen.Key, s as state.State) as Step {
    $ui = clamp($ui, $s);
    def ch as string init $k.char;
    if ($ui.confirm.verb != "") {
        def pending as Action init $ui.confirm;
        $ui.confirm = none();
        if ($k.name == "char" and $ch == "y") {
            $ui.message = "";
            return Step{ui: $ui, action: $pending};
        }
        $ui.message = "not done";
        return Step{ui: $ui, action: none()};
    }
    $ui.message = "";
    if ($k.name == "tab" or $k.name == "left" or $k.name == "right") {
        $ui.focus = other($ui.focus);
        return Step{ui: $ui, action: none()};
    }
    if ($k.name == "up" or ($k.name == "char" and $ch == "k")) {
        return Step{ui: move($ui, $s, -1), action: none()};
    }
    if ($k.name == "down" or ($k.name == "char" and $ch == "j")) {
        return Step{ui: move($ui, $s, 1), action: none()};
    }
    if ($k.name == "char" and $ch == "c") {
        return ask(
            $ui,
            Action{verb: "clear", target: "", value: 0},
            "clear ended jobs and gone nodes? y/n");
    }
    if ($k.name == "ctrl-c" or ($k.name == "char" and $ch == "q")) {
        return ask($ui, Action{verb: "quit", target: "", value: 0}, "quit the master? y/n");
    }
    if ($k.name != "char") {
        return Step{ui: $ui, action: none()};
    }
    if ($ui.focus == "nodes") {
        return nodeKey($ui, $ch, $s);
    }
    return jobKey($ui, $ch, $s);
}

/**
 * Draw a frame.
 * @param s {state.State} the master's state
 * @param ui {Ui} the UI state
 * @param info {Info} the master's address, data directory and times
 * @param notes {map of string to string} each visible job's progress line, by job id
 *     (`visibleJobs` names them; the kind's `progress` makes them)
 * @param rows {int} the terminal's rows
 * @param cols {int} the terminal's columns
 * @return {screen.Buffer} the frame
 */
export func draw(
    s as state.State,
    ui as Ui,
    info as Info,
    notes as map of string to string,
    rows as int,
    cols as int) as screen.Buffer {
    $ui = clamp($ui, $s);
    def spans as list of screen.Span;
    def c as state.Counts init state.counts($s);
    def up as string init ago($info.nowMs - $info.startedMs);
    $spans[] = screen.Span{
        x: 0,
        y: 0,
        text: release.NAME + " master " + release.VERSION + "   " + $info.address + "   data " +
            $info.dataDir + "   up " + $up,
        color: "cyan"
    };
    def lines as list of string init totals($c);
    $spans[] = screen.Span{x: 0, y: 1, text: $lines[0], color: ""};
    $spans[] = screen.Span{x: 0, y: 2, text: $lines[1], color: ""};
    def y as int init 4;
    $spans[] = screen.Span{x: 2, y: $y, text: kindHeader(), color: "gray"};
    $y = $y + 1;
    for (def name in $s.kinds) {
        $spans[] = screen.Span{x: 2, y: $y, text: kindRow($name, $s.stats[$name]), color: ""};
        $y = $y + 1;
    }
    $y = $y + 1;
    def jobRows as int init jobLines($rows, len($s.kinds));
    def nodeRows as int init math.max(1, $rows - $y - 4 - $jobRows - 2);
    $spans[] = screen.Span{
        x: 0,
        y: $y,
        text: marker($ui.focus == "jobs") + jobHeader(),
        color: "gray"
    };
    $y = $y + 1;
    def first as int init window(len($s.jobOrder), $ui.job, $jobRows);
    for (def i in $first..math.min(len($s.jobOrder), $first + $jobRows)) {
        def j as state.Job init $s.jobs[$s.jobOrder[$i]];
        def sel as bool init $ui.focus == "jobs" and $i == $ui.job;
        $spans[] = screen.Span{
            x: 0,
            y: $y,
            text: pointer($sel) + jobRow(
                $j,
                priorityText($s, $j, $info.nowMs),
                noteFor($notes, $j)),
            color: jobColor($j.status)
        };
        $y = $y + 1;
    }
    $y = math.max($y, 0);
    $y = $y + 1;
    $spans[] = screen.Span{
        x: 0,
        y: $y,
        text: marker($ui.focus == "nodes") + nodeHeader(),
        color: "gray"
    };
    $y = $y + 1;
    def firstNode as int init window(len($s.nodeOrder), $ui.node, $nodeRows);
    for (def i in $firstNode..math.min(len($s.nodeOrder), $firstNode + $nodeRows)) {
        def n as state.Node init $s.nodes[$s.nodeOrder[$i]];
        def sel as bool init $ui.focus == "nodes" and $i == $ui.node;
        $spans[] = screen.Span{
            x: 0,
            y: $y,
            text: pointer($sel) + nodeRow($n, $info.nowMs),
            color: nodeColor($n.status)
        };
        $y = $y + 1;
    }
    def note as string init $ui.message;
    if ($ui.confirm.verb != "") {
        $note = $ui.message;
    }
    $spans[] = screen.Span{x: 0, y: $rows - 2, text: $note, color: "yellow"};
    $spans[] = screen.Span{x: 0, y: $rows - 1, text: HELP, color: "gray"};
    return screen.textMany(screen.newScreen($rows, $cols), $spans);
}

/**
 * A duration in short form: `45s`, `3m05s`, `2h07m`, `3d04h`.
 * @param ms {int} milliseconds
 * @return {string} the duration
 */
export func ago(ms as int) as string {
    def sec as int init math.max(0, $ms) // 1000;
    if ($sec < 60) {
        return "{$sec}s";
    }
    if ($sec < 3600) {
        return "{$sec // 60}m" + two($sec % 60) + "s";
    }
    if ($sec < 86400) {
        return "{$sec // 3600}h" + two($sec % 3600 // 60) + "m";
    }
    return "{$sec // 86400}d" + two($sec % 86400 // 3600) + "h";
}

func two(n as int) {
    if ($n < 10) {
        return "0{$n}";
    }
    return "{$n}";
}

/**
 * The jobs a frame of `rows` lines shows, in order: what `draw` needs progress
 * lines for. Kept apart from `draw` so the caller makes those lines (calling into
 * each kind) without handing the whole state to a function that calls kinds.
 * @param s {state.State} the master's state
 * @param ui {Ui} the UI state
 * @param rows {int} the terminal's rows
 * @return {list of string} job ids
 */
export func visibleJobs(s as state.State, ui as Ui, rows as int) as list of string {
    $ui = clamp($ui, $s);
    def size as int init jobLines($rows, len($s.kinds));
    def first as int init window(len($s.jobOrder), $ui.job, $size);
    return $s.jobOrder[$first..math.min(len($s.jobOrder), $first + $size)];
}

# How many job rows a frame has: of the lines left below the header (four), the
# kinds table (its header, one line per kind, a blank) and above the footer (two),
# the job list gets three fifths less its header line, the node list the rest.
func jobLines(rows as int, kindCount as int) {
    def room as int init math.max(2, $rows - (4 + 1 + $kindCount + 1) - 4);
    return math.max(1, $room * 3 // 5 - 1);
}

func noteFor(notes as map of string to string, j as state.Job) {
    if ($j.error != "") {
        return $j.error;
    }
    if (maps.has($notes, $j.id)) {
        return $notes[$j.id];
    }
    return "";
}

# --- keys -----------------------------------------------------------------------

def const HELP as string init "tab jobs/nodes  up/down select  p pause/resume  d drain  l leave  " +
    "x cancel  +/- priority  c clear  q quit";

func none() {
    return Action{verb: "", target: "", value: 0};
}

func ask(ui as Ui, a as Action, question as string) {
    $ui.confirm = $a;
    $ui.message = $question;
    return Step{ui: $ui, action: none()};
}

func other(focus as string) {
    if ($focus == "jobs") {
        return "nodes";
    }
    return "jobs";
}

# Keep selections inside their lists; an unset job selection follows the newest job.
func clamp(ui as Ui, s as state.State) {
    def jobs as int init len($s.jobOrder);
    if ($ui.job < 0 or $ui.job >= $jobs) {
        $ui.job = $jobs - 1;
    }
    $ui.node = math.max(0, math.min($ui.node, len($s.nodeOrder) - 1));
    return $ui;
}

func move(ui as Ui, s as state.State, by as int) {
    if ($ui.focus == "nodes") {
        $ui.node = math.max(0, math.min($ui.node + $by, len($s.nodeOrder) - 1));
    } else {
        $ui.job = math.max(0, math.min($ui.job + $by, len($s.jobOrder) - 1));
    }
    return $ui;
}

func nodeKey(ui as Ui, ch as string, s as state.State) {
    if (len($s.nodeOrder) == 0) {
        $ui.message = "no nodes";
        return Step{ui: $ui, action: none()};
    }
    def n as state.Node init $s.nodes[$s.nodeOrder[$ui.node]];
    match ($ch) {
        when "p" {
            def verb as string init "pause";
            if ($n.status == state.NodeStatus.Paused) {
                $verb = "resume";
            }
            return Step{ui: $ui, action: Action{verb: $verb, target: $n.id, value: 0}};
        }
        when "d" { return Step{ui: $ui, action: Action{verb: "drain", target: $n.id, value: 0}}; }
        when "l" { return Step{ui: $ui, action: Action{verb: "leave", target: $n.id, value: 0}}; }
    }
    return Step{ui: $ui, action: none()};
}

func jobKey(ui as Ui, ch as string, s as state.State) {
    if (len($s.jobOrder) == 0) {
        $ui.message = "no jobs";
        return Step{ui: $ui, action: none()};
    }
    def j as state.Job init $s.jobs[$s.jobOrder[$ui.job]];
    match ($ch) {
        when "x" {
            return ask(
                $ui,
                Action{verb: "cancel", target: $j.id, value: 0},
                "cancel job " + $j.id + "? y/n");
        }
        when "+", "=" {
            def p as int init math.min(state.MAX_PRIORITY, $j.priority + 1);
            return Step{ui: $ui, action: Action{verb: "priority", target: $j.id, value: $p}};
        }
        when "-" {
            def p as int init math.max(state.MIN_PRIORITY, $j.priority - 1);
            return Step{ui: $ui, action: Action{verb: "priority", target: $j.id, value: $p}};
        }
    }
    return Step{ui: $ui, action: none()};
}

# --- rows -----------------------------------------------------------------------

func totals(c as state.Counts) {
    def jobs as string init io.sprintf(
        "jobs %d running %d queued %d finished %d failed %d cancelled",
        $c.jobsRunning,
        $c.jobsQueued,
        $c.jobsFinished,
        $c.jobsFailed,
        $c.jobsCancelled);
    def tasks as string init io.sprintf(
        "tasks %d queued %d leased %d done %d retried",
        $c.tasksQueued,
        $c.tasksLeased,
        $c.tasksDone,
        $c.retries);
    def nodes as string init io.sprintf(
        "nodes %d active (%d slots) %d paused %d draining %d gone",
        $c.nodesActive,
        $c.slotsActive,
        $c.nodesPaused,
        $c.nodesDraining,
        $c.nodesGone);
    return [$jobs + " | " + $tasks, $nodes];
}

func kindHeader() {
    return io.sprintf(
        "%s|pad=12|align=left%s|pad=8|align=right%s|pad=11|align=right%s|pad=10|align=right" +
            "%s|pad=10|align=right%s|pad=11|align=right",
        "KIND",
        "TASKS",
        "UNITS/S",
        "COMPUTE",
        "OVERHEAD",
        "OVERHEAD%");
}

/**
 * One kind's measurements as a table row: tasks, units per worker-second, mean
 * compute and overhead per task, overhead share.
 * @param name {string} the kind
 * @param st {state.KindStats} its measurements
 * @return {string} the row
 */
export func kindRow(name as string, st as state.KindStats) as string {
    if ($st.tasks == 0) {
        return io.sprintf("%s|pad=12|align=left%d|pad=8", $name, 0);
    }
    def compute as float init convert.toFloat($st.computeMs) / convert.toFloat($st.tasks);
    def overhead as float init convert.toFloat($st.overheadMs) / convert.toFloat($st.tasks);
    def perSec as float init convert.toFloat($st.units) *
        1000.0 / convert.toFloat(math.max(1, $st.computeMs));
    def share as float init 0.0;
    if ($st.computeMs + $st.overheadMs > 0) {
        $share = 100.0 *
            convert.toFloat($st.overheadMs) / convert.toFloat($st.computeMs + $st.overheadMs);
    }
    return io.sprintf(
        "%s|pad=12|align=left%d|pad=8%f|pad=11|prec=1%s|pad=10|align=right%s|pad=10|align=right" +
            "%f|pad=10|prec=1%%",
        $name,
        $st.tasks,
        $perSec,
        millis($compute),
        millis($overhead),
        $share);
}

func millis(ms as float) {
    if ($ms >= 1000.0) {
        return io.sprintf("%f|prec=2 s", $ms / 1000.0);
    }
    return io.sprintf("%d ms", math.round($ms));
}

func jobHeader() {
    return io.sprintf(
        "%s|pad=6|align=left%s|pad=11|align=left%s|pad=5|align=right%s|pad=11|align=left" +
            "%s|pad=13|align=left%s",
        "JOBS",
        "KIND",
        "PRIO",
        "  STATUS",
        "TASKS",
        "PROGRESS");
}

# A job's priority as shown: the priority, and the levels aging has added while the
# job is open ("0+1": priority 0, served as 1).
func priorityText(s as state.State, j as state.Job, nowMs as int) {
    if (not state.isOpen($j)) {
        return "{$j.priority}";
    }
    def gained as int init state.level($s, $j.id, $nowMs) - $j.priority;
    if ($gained == 0) {
        return "{$j.priority}";
    }
    return "{$j.priority}+{$gained}";
}

func jobRow(j as state.Job, prio as string, note as string) {
    def tasks as string init "{$j.done}/{$j.planned}";
    if (not $j.planDone and state.isOpen($j)) {
        $tasks = $tasks + "+";
    }
    return io.sprintf(
        "%s|pad=6|align=left%s|pad=11|align=left%s|pad=5|align=right  " +
            "%s|pad=9|align=left%s|pad=13|align=left%s",
        $j.id,
        $j.kind,
        $prio,
        statusText($j.status),
        $tasks,
        $note);
}

func nodeHeader() {
    return io.sprintf(
        "%s|pad=6|align=left%s|pad=13|align=left%s|pad=10|align=left" +
            "%s|pad=6|align=right%s|pad=8|align=right%s|pad=7|align=right%s|pad=8|align=right" +
            "%s|pad=7|align=right  %s",
        "NODES",
        "NAME",
        "STATUS",
        "SLOTS",
        "LEASED",
        "DONE",
        "FAILED",
        "SEEN",
        "QUEUES");
}

func nodeRow(n as state.Node, nowMs as int) {
    def name as string init $n.name;
    if (len($name) > 12) {
        $name = $name[..12];
    }
    return io.sprintf(
        "%s|pad=6|align=left%s|pad=13|align=left%s|pad=10|align=left" +
            "%d|pad=6%d|pad=8%d|pad=7%d|pad=8%s|pad=7|align=right  %s",
        $n.id,
        $name,
        nodeText($n.status),
        $n.slots,
        $n.leased,
        $n.done,
        $n.failed,
        ago($nowMs - $n.lastSeenMs),
        strings.join($n.queues, ","));
}

func statusText(st as state.JobStatus) {
    match ($st) {
        when Queued { return "Queued"; }
        when Running { return "Running"; }
        when Finished { return "Finished"; }
        when Failed { return "Failed"; }
        when Cancelled { return "Cancelled"; }
    }
}

func nodeText(st as state.NodeStatus) {
    match ($st) {
        when Active { return "Active"; }
        when Paused { return "Paused"; }
        when Draining { return "Draining"; }
        when Gone { return "Gone"; }
    }
}

func jobColor(st as state.JobStatus) {
    match ($st) {
        when Queued { return "yellow"; }
        when Running { return "green"; }
        when Finished { return ""; }
        when Failed { return "red"; }
        when Cancelled { return "gray"; }
    }
}

func nodeColor(st as state.NodeStatus) {
    match ($st) {
        when Active { return "green"; }
        when Paused { return "yellow"; }
        when Draining { return "yellow"; }
        when Gone { return "gray"; }
    }
}

func marker(focused as bool) {
    if ($focused) {
        return "* ";
    }
    return "  ";
}

func pointer(selected as bool) {
    if ($selected) {
        return "> ";
    }
    return "  ";
}

# The first row to show so that `selected` is visible in `size` rows of `total`:
# the end of the list unless the selection is further up.
func window(total as int, selected as int, size as int) {
    def first as int init math.max(0, $total - $size);
    if ($selected >= 0 and $selected < $first) {
        $first = $selected;
    }
    return $first;
}
