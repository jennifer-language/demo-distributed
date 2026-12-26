# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
#
# White-box tests for tui.j: keys against a real state, and frames read back row by
# row. Run with:
#
#     jennifer test src/tui_test.j

use testing;
use json;
use regex;

import "./kind.j" as kind;
import "./kinds.j" as kinds;

# --- helpers --------------------------------------------------------------------

func key(name as string) {
    return screen.Key{name: $name, char: ""};
}

func ch(c as string) {
    return screen.Key{name: "char", char: $c};
}

# A state with two nodes (the second paused) and three pi jobs of priority 0, 1
# and 2; one task of the last is leased.
func sample() {
    def s as state.State init state.create(state.defaults(), kinds.registry());
    $s = state.register($s, "alpha", ["pi@1.0.0"], 4, 0);
    $s = state.register($s, "beta", ["pi@1.0.0", "wordcount@1.0.0"], 2, 0);
    $s = state.control($s, "n2", "pause", 0);
    for (def i in 0..3) {
        $s = state.submit($s, "pi", $i, json.map({"digits": 60}), 0);
    }
    def id as string init state.pick($s, "n1", 0);
    $s = state.grant($s, $id, "n1", 0, 10);
    return $s;
}

# The progress lines the master would make for the visible jobs.
func notesOf(s as state.State) {
    def notes as map of string to string;
    for (def id in visibleJobs($s, initial(), 24)) {
        $notes[$id] = kind.progress($s.kinds[$s.jobs[$id].kind], $s.jobs[$id].acc);
    }
    return $notes;
}

func info() {
    return Info{address: "127.0.0.1:7400", dataDir: "var", startedMs: 0, nowMs: 252000};
}

func press(ui as Ui, k as screen.Key) {
    return onKey($ui, $k, sample()).ui;
}

# One row of a frame as plain text, colours stripped and trailing blanks trimmed.
func row(buf as screen.Buffer, y as int) {
    def cells as list of string init $buf.cells[$y * $buf.cols..($y + 1) * $buf.cols];
    return strings.trimRight(regex.replace('\x1b\[[0-9;]*m', strings.join($cells, ""), ""));
}

func frameText(buf as screen.Buffer) {
    def rows as list of string;
    for (def y in 0..$buf.rows) {
        $rows[] = row($buf, $y);
    }
    return strings.join($rows, "\n");
}

# --- keys -----------------------------------------------------------------------

func testInitialSelectionFollowsTheNewestJob() {
    def st as Step init onKey(initial(), ch("+"), sample());
    testing.assertEqual($st.action, Action{verb: "priority", target: "j3", value: 3});
}

func testTabAndArrowsMoveTheSelection() {
    def ui as Ui init press(initial(), key("up"));
    testing.assertEqual($ui.job, 1);
    $ui = press($ui, key("up"));
    $ui = press($ui, key("up"));
    testing.assertEqual($ui.job, 0);
    $ui = press($ui, key("tab"));
    testing.assertEqual($ui.focus, "nodes");
    $ui = press($ui, ch("j"));
    $ui = press($ui, ch("j"));
    testing.assertEqual($ui.node, 1);
    $ui = press($ui, key("left"));
    testing.assertEqual($ui.focus, "jobs");
}

func testNodeKeys() {
    def ui as Ui init press(initial(), key("tab"));
    testing.assertEqual(
        onKey($ui, ch("p"), sample()).action,
        Action{verb: "pause", target: "n1", value: 0});
    testing.assertEqual(
        onKey($ui, ch("d"), sample()).action,
        Action{verb: "drain", target: "n1", value: 0});
    testing.assertEqual(
        onKey($ui, ch("l"), sample()).action,
        Action{verb: "leave", target: "n1", value: 0});
    $ui = press($ui, key("down"));
    # n2 is paused: p resumes it.
    testing.assertEqual(
        onKey($ui, ch("p"), sample()).action,
        Action{verb: "resume", target: "n2", value: 0});
}

func testCancelAsksFirst() {
    def st as Step init onKey(initial(), ch("x"), sample());
    testing.assertEqual($st.action.verb, "");
    testing.assertEqual($st.ui.message, "cancel job j3? y/n");
    def yes as Step init onKey($st.ui, ch("y"), sample());
    testing.assertEqual($yes.action, Action{verb: "cancel", target: "j3", value: 0});
    def no as Step init onKey($st.ui, ch("n"), sample());
    testing.assertEqual($no.action.verb, "");
    testing.assertEqual($no.ui.message, "not done");
}

func testQuitAsksFirst() {
    def st as Step init onKey(initial(), key("ctrl-c"), sample());
    testing.assertEqual($st.action.verb, "");
    testing.assertEqual(onKey($st.ui, ch("y"), sample()).action.verb, "quit");
    testing.assertEqual(
        onKey(onKey(initial(), ch("q"), sample()).ui, ch("y"), sample()).action.verb,
        "quit");
}

func testPriorityStaysInRange() {
    def s as state.State init state.create(state.defaults(), kinds.registry());
    $s = state.submit($s, "pi", state.MAX_PRIORITY, json.map({"digits": 6}), 0);
    testing.assertEqual(onKey(initial(), ch("+"), $s).action.value, state.MAX_PRIORITY);
    $s = state.setPriority($s, "j1", state.MIN_PRIORITY, 0);
    testing.assertEqual(onKey(initial(), ch("-"), $s).action.value, state.MIN_PRIORITY);
}

func testEmptyListsSayso() {
    def empty as state.State init state.create(state.defaults(), kinds.registry());
    testing.assertEqual(onKey(initial(), ch("x"), $empty).ui.message, "no jobs");
    def ui as Ui init onKey(initial(), key("tab"), $empty).ui;
    testing.assertEqual(onKey($ui, ch("p"), $empty).ui.message, "no nodes");
}

# --- frames ---------------------------------------------------------------------

func testFrameShowsTheMasterJobsAndNodes() {
    def buf as screen.Buffer init draw(sample(), initial(), info(), notesOf(sample()), 24, 120);
    testing.assertEqual(
        row($buf, 0),
        "distributed master " + release.VERSION + "   127.0.0.1:7400   data var   up 4m12s");
    testing.assertContains(row($buf, 1), "jobs 1 running 2 queued 0 finished");
    testing.assertEqual(row($buf, 2), "nodes 1 active (4 slots) 1 paused 0 draining 0 gone");
    def text as string init frameText($buf);
    testing.assertContains($text, "  wordcount          0");
    testing.assertContains($text, "* JOBS");
    testing.assertContains($text, "  j2    pi             1  Queued");
    # The highest priority job is the one leased.
    testing.assertContains($text, "> j3    pi             2  Running");
    testing.assertContains($text, "  n2    beta         Paused");
    testing.assertEqual(row($buf, 23), HELP);
}

func testSelectionIsKeptInView() {
    def s as state.State init state.create(state.defaults(), kinds.registry());
    for (def i in 0..40) {
        $s = state.submit($s, "pi", 0, json.map({"digits": 6}), 0);
    }
    def ui as Ui init initial();
    $ui.job = 2;
    def text as string init frameText(draw($s, $ui, info(), {}, 20, 100));
    testing.assertContains($text, "> j3 ");
    testing.assertFalse(strings.contains($text, "j40 "));
}

func testATinyTerminalStillDraws() {
    def buf as screen.Buffer init draw(sample(), initial(), info(), {}, 4, 10);
    testing.assertEqual($buf.rows, 4);
    testing.assertEqual(row($buf, 0), "distribute");
}

func testKindRow() {
    def st as state.KindStats init state.KindStats{
        tasks: 4,
        units: 400,
        computeMs: 8000,
        overheadMs: 80,
        unitsPerMs: 0.05,
        largest: 0
    };
    testing.assertEqual(
        kindRow("pi", $st),
        "pi                 4       50.0    2.00 s     20 ms       1.0%");
}

func testAgo() {
    testing.assertEqual(ago(-5), "0s");
    testing.assertEqual(ago(59999), "59s");
    testing.assertEqual(ago(65000), "1m05s");
    testing.assertEqual(ago(7500000), "2h05m");
    testing.assertEqual(ago(273600000), "3d04h");
}

func testVisibleJobsMatchTheFrame() {
    def s as state.State init state.create(state.defaults(), kinds.registry());
    for (def i in 0..30) {
        $s = state.submit($s, "pi", 0, json.map({"digits": 6}), 0);
    }
    def ids as list of string init visibleJobs($s, initial(), 20);
    testing.assertEqual($ids[len($ids) - 1], "j30");
    def text as string init frameText(draw($s, initial(), info(), {}, 20, 100));
    for (def id in $ids) {
        testing.assertContains($text, " " + $id + " ");
    }
    def before as string init "j{30 - len($ids)} ";
    testing.assertFalse(strings.contains($text, "  " + $before));
}

func testClearAsksFirst() {
    def st as Step init onKey(initial(), ch("c"), sample());
    testing.assertEqual($st.action.verb, "");
    testing.assertEqual($st.ui.message, "clear ended jobs and gone nodes? y/n");
    testing.assertEqual(onKey($st.ui, ch("y"), sample()).action.verb, "clear");
}

func testAgedPriorityIsShown() {
    # One level per ten minutes: after 25 minutes a priority 2 job is served as 4.
    def s as state.State init state.create(state.defaults(), kinds.registry());
    $s = state.submit($s, "pi", 2, json.map({"digits": 6}), 0);
    def at as Info init info();
    $at.nowMs = 25 * 60000;
    testing.assertContains(
        frameText(draw($s, initial(), $at, {}, 20, 100)),
        "> j1    pi           2+2  Queued");
    testing.assertContains(
        frameText(draw($s, initial(), info(), {}, 20, 100)),
        "> j1    pi             2  Queued");
}
