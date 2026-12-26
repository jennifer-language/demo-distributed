# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
#
# White-box tests for queue.j: serving order, aging, removal, and a randomised
# comparison of the heap with a plain sort. Run with:
#
#     jennifer test src/queue_test.j

use testing;
use lists;
use math;

# --- helpers --------------------------------------------------------------------

func ids(entries as list of Entry) {
    def out as list of string;
    for (def e in $entries) {
        $out[] = $e.taskId;
    }
    return $out;
}

func drain(q as Queue) {
    def out as list of string;
    while (size($q) > 0) {
        $out[] = peek($q).taskId;
        $q = pop($q);
    }
    return $out;
}

func compareEntries(a as Entry, b as Entry) {
    if (before($a, $b)) {
        return -1;
    }
    if (before($b, $a)) {
        return 1;
    }
    return 0;
}

func without(entries as list of Entry, id as string) {
    def out as list of Entry;
    for (def e in $entries) {
        if ($e.taskId != $id) {
            $out[] = $e;
        }
    }
    return $out;
}

func peekEmpty() {
    peek(empty());
}

func popEmpty() {
    pop(empty());
}

# --- order ----------------------------------------------------------------------

func testEmptyQueue() {
    testing.assertEqual(size(empty()), 0);
    testing.assertThrows("peekEmpty", "queue");
    testing.assertThrows("popEmpty", "queue");
}

func testHigherPriorityFirst() {
    def q as Queue init empty();
    $q = push($q, entry("low", 0, 1, 0, 0, 0));
    $q = push($q, entry("high", 5, 2, 0, 0, 0));
    $q = push($q, entry("mid", 2, 3, 0, 0, 0));
    testing.assertEqual(drain($q), ["high", "mid", "low"]);
}

func testEqualPriorityIsJobThenIndexOrder() {
    def q as Queue init empty();
    $q = push($q, entry("j2.0", 1, 2, 0, 0, 0));
    $q = push($q, entry("j1.1", 1, 1, 1, 0, 0));
    $q = push($q, entry("j2.1", 1, 2, 1, 0, 0));
    $q = push($q, entry("j1.0", 1, 1, 0, 0, 0));
    testing.assertEqual(drain($q), ["j1.0", "j1.1", "j2.0", "j2.1"]);
}

func testNegativePriorities() {
    def q as Queue init empty();
    $q = push($q, entry("a", -10, 1, 0, 0, 0));
    $q = push($q, entry("b", -1, 2, 0, 0, 0));
    testing.assertEqual(drain($q), ["b", "a"]);
}

# --- aging ----------------------------------------------------------------------

func testAgingLetsOldLowPriorityWorkOvertake() {
    # One level per 1000 ms. "old" (priority 0) waited 3000 ms longer than "new"
    # (priority 2): 0 + 3 > 2, so it goes first.
    def q as Queue init empty();
    $q = push($q, entry("new", 2, 2, 0, 10000, 1000));
    $q = push($q, entry("old", 0, 1, 0, 7000, 1000));
    testing.assertEqual(drain($q), ["old", "new"]);
}

func testAgingDoesNotOvertakeTooEarly() {
    # Waited 1000 ms longer: 0 + 1 < 2.
    def q as Queue init empty();
    $q = push($q, entry("new", 2, 2, 0, 10000, 1000));
    $q = push($q, entry("old", 0, 1, 0, 9000, 1000));
    testing.assertEqual(drain($q), ["new", "old"]);
}

func testWithoutAgingTimeDoesNotMatter() {
    def q as Queue init empty();
    $q = push($q, entry("new", 2, 2, 0, 10000, 0));
    $q = push($q, entry("ancient", 0, 1, 0, 0, 0));
    testing.assertEqual(drain($q), ["new", "ancient"]);
}

# --- removal --------------------------------------------------------------------

func testRemoveTasks() {
    def q as Queue init empty();
    for (def i in 0..6) {
        $q = push($q, entry("t{$i}", 0, 1, $i, 0, 0));
    }
    $q = removeTasks($q, {"t0": true, "t3": true, "nope": true});
    testing.assertEqual(drain($q), ["t1", "t2", "t4", "t5"]);
}

func testRemoveJob() {
    def q as Queue init empty();
    for (def i in 0..4) {
        $q = push($q, entry("a{$i}", 0, 1, $i, 0, 0));
        $q = push($q, entry("b{$i}", 3, 2, $i, 0, 0));
    }
    $q = removeJob($q, 2);
    testing.assertEqual(drain($q), ["a0", "a1", "a2", "a3"]);
}

func testOrderedLeavesTheQueueAlone() {
    def q as Queue init empty();
    $q = push($q, entry("x", 0, 1, 0, 0, 0));
    $q = push($q, entry("y", 1, 2, 0, 0, 0));
    testing.assertEqual(ids(ordered($q)), ["y", "x"]);
    testing.assertEqual(size($q), 2);
}

# --- against a plain sort -------------------------------------------------------

func testHeapMatchesSortOnRandomInput() {
    math.randSeed(42);
    for (def round in 0..20) {
        def q as Queue init empty();
        def all as list of Entry;
        def n as int init math.randInt(0, 60);
        for (def i in 0..$n) {
            def e as Entry init entry(
                "r{$round}.{$i}",
                math.randInt(-3, 3),
                math.randInt(1, 5),
                $i,
                math.randInt(0, 5000),
                math.randInt(0, 1) * 500);
            $all[] = $e;
            $q = push($q, $e);
            # Interleave pops with pushes now and then.
            if (math.randInt(0, 4) == 0 and size($q) > 0) {
                def gone as string init peek($q).taskId;
                $q = pop($q);
                $all = without($all, $gone);
            }
        }
        def sorted as list of Entry init lists.sortWith($all, compareEntries);
        testing.assertEqual(drain($q), ids($sorted));
    }
}
