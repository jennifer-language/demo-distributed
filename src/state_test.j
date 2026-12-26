# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
#
# White-box tests for state.j: the scheduler driven by hand, without a network.
# The kinds under test:
#
#   sum      adds 1..n; tasks are ranges `units` wide (default 10), two per plan call
#   forever  endless: tasks numbered 0, 1, 2, ...; never done
#   brittle  like sum, but planning fails past n = 50 and merging fails on a result of -1
#
# Run with:
#
#     jennifer test src/state_test.j

use testing;
use json;
use math;
use lists;
use strings;

# --- kinds ----------------------------------------------------------------------

func sumBegin(spec as json.Value) {
    return kind.Begun{acc: json.map({"total": 0}), cursor: json.map({"next": 1})};
}

func sumPlan(spec as json.Value, cursor as json.Value, units as int) {
    def n as int init json.asInt($spec, "/n");
    def width as int init $units;
    if ($width == 0) {
        $width = 10;
    }
    def next as int init json.asInt($cursor, "/next");
    def payloads as list of json.Value;
    for (def i in 0..2) {
        if ($next <= $n) {
            def hi as int init math.min($next + $width - 1, $n);
            $payloads[] = json.map({"lo": $next, "hi": $hi});
            $next = $hi + 1;
        }
    }
    return kind.Batch{payloads: $payloads, cursor: json.map({"next": $next}), done: $next > $n};
}

func sumWork(payload as json.Value) {
    def lo as int init json.asInt($payload, "/lo");
    def hi as int init json.asInt($payload, "/hi");
    def total as int init 0;
    for (def i in $lo..$hi + 1) {
        $total = $total + $i;
    }
    return kind.Output{result: json.map({"sum": $total}), units: $hi - $lo + 1};
}

func sumMerge(acc as json.Value, index as int, result as json.Value) {
    def total as int init json.asInt($acc, "/total") + json.asInt($result, "/sum");
    return kind.Merged{acc: json.map({"total": $total}), emit: "{$index};"};
}

func sumFinish(acc as json.Value) {
    return json.get($acc, "/total");
}

func sumProgress(acc as json.Value) {
    return "";
}

func sumKind() {
    return kind.Kind{
        name: "sum",
        version: "1.0.0",
        options: ["n"],
        files: [],
        begin: sumBegin,
        plan: sumPlan,
        work: sumWork,
        merge: sumMerge,
        finish: sumFinish,
        progress: sumProgress
    };
}

func foreverPlan(spec as json.Value, cursor as json.Value, units as int) {
    def next as int init json.asInt($cursor, "/next");
    return kind.Batch{
        payloads: [json.map({"lo": $next, "hi": $next})],
        cursor: json.map({"next": $next + 1}),
        done: false
    };
}

func foreverKind() {
    def k as kind.Kind init sumKind();
    $k.name = "forever";
    $k.plan = foreverPlan;
    return $k;
}

func brittlePlan(spec as json.Value, cursor as json.Value, units as int) {
    if (json.asInt($cursor, "/next") > 50) {
        throw Error{kind: "value", message: "cannot plan past 50"};
    }
    return sumPlan($spec, $cursor, $units);
}

func brittleMerge(acc as json.Value, index as int, result as json.Value) {
    if (json.asInt($result, "/sum") == -1) {
        throw Error{kind: "value", message: "poisoned result"};
    }
    return sumMerge($acc, $index, $result);
}

func brittleKind() {
    def k as kind.Kind init sumKind();
    $k.name = "brittle";
    $k.plan = brittlePlan;
    $k.merge = brittleMerge;
    return $k;
}

# --- helpers --------------------------------------------------------------------

func fresh() {
    return create(defaults(), kind.registry([sumKind(), foreverKind(), brittleKind()]));
}

func spec(n as int) {
    return json.map({"n": $n});
}

func refs() {
    return ["sum@1.0.0", "forever@1.0.0", "brittle@1.0.0"];
}

# Lease the next task to a node's first free slot, if it has one and there is a task.
func leaseNext(s as State, nodeId as string, now as int) {
    def id as string init pick($s, $nodeId, 0);
    def slot as int init freeSlot($s, $nodeId);
    if ($id != "" and $slot >= 0) {
        $s = grant($s, $id, $nodeId, $slot, $now);
    }
    return $s;
}

# A node's first slot holding no task, or -1.
func freeSlot(s as State, nodeId as string) {
    for (def i in 0..node($s, $nodeId).slots) {
        if (slotTask($s, $nodeId, $i) == "") {
            return $i;
        }
    }
    return -1;
}

# The task a node holds, assuming exactly one.
func heldBy(s as State, nodeId as string) {
    for (def id in $s.tasks) {
        if ($s.tasks[$id].status == TaskStatus.Leased and $s.tasks[$id].nodeId == $nodeId) {
            return $id;
        }
    }
    return "";
}

func resultOf(s as State, taskId as string) {
    def o as kind.Output init kind.work($s.kinds["sum"], $s.tasks[$taskId].payload);
    return $o.result;
}

# Run every task of every open job on one node, leasing and completing in turn.
func runToEnd(s as State, nodeId as string, now as int) {
    def guard as int init 0;
    while (not isIdle($s) and $guard < 100000) {
        def id as string init pick($s, $nodeId, 0);
        if ($id == "") {
            # Planning more may also end a job (a kind that fails to plan).
            $s = refill($s, $now);
        } else {
            $s = grant($s, $id, $nodeId, 0, $now);
            $s = complete($s, $id, $nodeId, resultOf($s, $id), 1, 10, $now + 5);
        }
        $guard = $guard + 1;
    }
    return $s;
}

func badLimits() {
    def l as Limits init defaults();
    $l.leaseMs = $l.heartbeatMs;
    create($l, kind.registry([sumKind()]));
}

func submitUnknown() {
    submit(fresh(), "nope", 0, spec(1), 0);
}

func submitPriority(p as int) {
    submit(fresh(), "sum", $p, spec(1), 0);
}

func grantTwice() {
    def s as State init fresh();
    $s = register($s, "w", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    $s = grant($s, "j1.0", "n1", 0, 0);
    $s = grant($s, "j1.0", "n1", 0, 0);
}

func heartbeatGone() {
    def s as State init fresh();
    $s = register($s, "w", refs(), 1, 0);
    $s = control($s, "n1", "leave", 0);
    $s = heartbeat($s, "n1", 1);
}

func resumeDraining() {
    def s as State init fresh();
    $s = register($s, "w", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    $s = leaseNext($s, "n1", 0);
    $s = control($s, "n1", "drain", 0);
    $s = control($s, "n1", "resume", 0);
}

func cancelTwice() {
    def s as State init fresh();
    $s = submit($s, "sum", 0, spec(10), 0);
    $s = cancel($s, "j1", 1);
    $s = cancel($s, "j1", 2);
}

# Tasks queued for a kind, over its jobs' queues.
func kindQueued(s as State, kindName as string) {
    def n as int init 0;
    for (def id in $s.order[$kindName]) {
        $n = $n + queue.size($s.queues[$id]);
    }
    return $n;
}

# --- construction and submission ------------------------------------------------

func testCreateRejectsBadLimits() {
    testing.assertThrows("badLimits", "state");
}

func testCreateMakesAnOrderPerKind() {
    def s as State init fresh();
    testing.assertEqual(maps.keys($s.order), ["sum", "forever", "brittle"]);
    testing.assertEqual(len($s.queues), 0);
    testing.assertTrue(isIdle($s));
}

func testSubmitRejectsUnknownKindAndPriority() {
    testing.assertThrows("submitUnknown", "state");
    testing.assertThrowsArgs("submitPriority", [101], "state");
    testing.assertThrowsArgs("submitPriority", [-101], "state");
}

func testSubmitPlansTheFirstWindow() {
    def s as State init fresh();
    testing.assertEqual(nextJobId($s), "j1");
    $s = submit($s, "sum", 0, spec(100), 1000);
    def j as Job init job($s, "j1");
    testing.assertEqual($j.status, JobStatus.Queued);
    # No workers yet: the minimum window of 2, one plan call of two tasks.
    testing.assertEqual($j.planned, 2);
    testing.assertEqual($j.queued, 2);
    testing.assertFalse($j.planDone);
    testing.assertEqual(kindQueued($s, "sum"), 2);
    testing.assertEqual(nextJobId($s), "j2");
    testing.assertFalse(isIdle($s));
}

func testEmptyJobFinishesAtOnce() {
    def s as State init submit(fresh(), "sum", 0, spec(0), 5);
    def j as Job init job($s, "j1");
    testing.assertEqual($j.status, JobStatus.Finished);
    testing.assertEqual(json.asInt($j.result), 0);
    testing.assertEqual($j.finishedMs, 5);
}

# --- nodes and windows ----------------------------------------------------------

func testRegisterMatchesExactVersions() {
    def s as State init fresh();
    testing.assertEqual(nextNodeId($s), "n1");
    $s = register($s, "w1", ["sum@1.0.0", "forever@2.0.0", "other@1.0.0"], 4, 0);
    testing.assertEqual(node($s, "n1").queues, ["sum"]);
    testing.assertEqual(node($s, "n1").status, NodeStatus.Active);
    testing.assertEqual(nextNodeId($s), "n2");
}

func testWindowFollowsActiveSlots() {
    def s as State init fresh();
    testing.assertEqual(window($s, "sum"), 2);
    $s = register($s, "w1", refs(), 3, 0);
    $s = register($s, "w2", ["forever@1.0.0"], 5, 0);
    testing.assertEqual(window($s, "sum"), 6);
    testing.assertEqual(window($s, "forever"), 16);
    $s = control($s, "n1", "pause", 0);
    testing.assertEqual(window($s, "sum"), 2);
}

func testRefillTopsUpToTheWindow() {
    def s as State init fresh();
    $s = submit($s, "sum", 0, spec(1000), 0);
    $s = register($s, "w1", refs(), 3, 0);
    $s = refill($s, 0);
    testing.assertEqual(job($s, "j1").queued, 6);
}

# --- leasing --------------------------------------------------------------------

func testPickAndGrant() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    testing.assertEqual(pick($s, "n1", 0), "j1.0");
    $s = grant($s, "j1.0", "n1", 0, 100);
    def t as Task init openTask($s, "j1.0");
    testing.assertEqual($t.status, TaskStatus.Leased);
    testing.assertEqual($t.attempts, 1);
    testing.assertEqual($t.deadlineMs, 100 + defaults().leaseMs);
    testing.assertEqual(job($s, "j1").status, JobStatus.Running);
    testing.assertEqual(job($s, "j1").startedMs, 100);
    testing.assertEqual(node($s, "n1").leased, 1);
    testing.assertEqual(pick($s, "n1", 0), "j1.1");
}

func testGrantRefusesALeasedTask() {
    testing.assertThrows("grantTwice", "state");
}

func testPickPrefersPriorityAcrossQueues() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 1, spec(100), 0);
    $s = submit($s, "forever", 5, json.map(), 0);
    testing.assertEqual(pick($s, "n1", 0), "j2.0");
}

func testPickServesOnlyTheNodesQueues() {
    def s as State init fresh();
    $s = register($s, "w1", ["forever@1.0.0"], 1, 0);
    $s = submit($s, "sum", 9, spec(100), 0);
    testing.assertEqual(pick($s, "n1", 0), "");
}

func testPausedNodeGetsNothing() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    $s = control($s, "n1", "pause", 0);
    testing.assertEqual(pick($s, "n1", 0), "");
    $s = control($s, "n1", "resume", 0);
    testing.assertEqual(pick($s, "n1", 0), "j1.0");
}

func testSetPriorityReorders() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    testing.assertEqual(pick($s, "n1", 0), "j1.0");
    $s = setPriority($s, "j2", 3, 0);
    testing.assertEqual(pick($s, "n1", 0), "j2.0");
}

# --- results --------------------------------------------------------------------

func testCompleteMergesAndFinishes() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(15), 0);
    $s = leaseNext($s, "n1", 0);
    testing.assertTrue(accepts($s, "j1.0"));
    $s = complete($s, "j1.0", "n1", json.map({"sum": 55}), 10, 40, 50);
    testing.assertFalse(accepts($s, "j1.0"));
    testing.assertEqual(json.asInt(job($s, "j1").acc, "/total"), 55);
    testing.assertEqual(outbox($s, "j1"), "0;");
    testing.assertEqual(node($s, "n1").done, 1);
    testing.assertEqual(node($s, "n1").leased, 0);
    $s = leaseNext($s, "n1", 60);
    $s = complete($s, "j1.1", "n1", json.map({"sum": 65}), 5, 10, 80);
    def j as Job init job($s, "j1");
    testing.assertEqual($j.status, JobStatus.Finished);
    testing.assertEqual(json.asInt($j.result), 120);
    testing.assertEqual($j.outbox, "0;1;");
    testing.assertTrue(isIdle($s));
    $s = markWritten($s, "j1", 4);
    testing.assertEqual(outbox($s, "j1"), "");
    testing.assertEqual(job($s, "j1").outputBytes, 4);
}

func testRunMatchesTheLocalRunner() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 2, 0);
    $s = submit($s, "sum", 0, spec(997), 0);
    $s = submit($s, "sum", 4, spec(10), 0);
    $s = runToEnd($s, "n1", 10);
    testing.assertEqual(
        json.asInt(job($s, "j1").result),
        json.asInt(kind.runLocal(sumKind(), spec(997), 0, 0).result));
    testing.assertEqual(json.asInt(job($s, "j2").result), 55);
    def c as Counts init counts($s);
    testing.assertEqual($c.jobsFinished, 2);
    testing.assertEqual($c.tasksQueued, 0);
    testing.assertEqual($c.tasksLeased, 0);
    testing.assertEqual(openTaskCount($s), 0);
}

func testResultsInAnyOrder() {
    # Four nodes take tasks; results come back in a shuffled order.
    math.randSeed(7);
    def s as State init fresh();
    for (def i in 0..4) {
        $s = register($s, "w{$i}", refs(), 1, 0);
    }
    $s = submit($s, "sum", 0, spec(500), 0);
    def guard as int init 0;
    while (not isIdle($s) and $guard < 1000) {
        def held as list of string;
        for (def n in $s.nodeOrder) {
            $s = leaseNext($s, $n, $guard);
            def h as string init heldBy($s, $n);
            if ($h != "") {
                $held[] = $h;
            }
        }
        for (def id in lists.shuffle($held)) {
            $s = complete($s, $id, $s.tasks[$id].nodeId, resultOf($s, $id), 1, 1, $guard);
        }
        $s = refill($s, $guard);
        $guard = $guard + 1;
    }
    testing.assertEqual(json.asInt(job($s, "j1").result), 125250);
}

func testDuplicateResultIsIgnored() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    $s = leaseNext($s, "n1", 0);
    $s = complete($s, "j1.0", "n1", json.map({"sum": 55}), 1, 1, 1);
    $s = complete($s, "j1.0", "n1", json.map({"sum": 55}), 1, 1, 2);
    testing.assertEqual(json.asInt(job($s, "j1").acc, "/total"), 55);
    testing.assertEqual(job($s, "j1").done, 1);
}

func testLateResultFromALostNodeStillCounts() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = register($s, "w2", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    $s = leaseNext($s, "n1", 0);
    # n1 goes silent (a network partition, say); n2 keeps beating. n1 is declared gone
    # and its task goes back to the queue.
    def later as int init defaults().nodeTimeoutMs + 1;
    $s = heartbeat($s, "n2", $later);
    $s = expire($s, $later);
    testing.assertEqual(node($s, "n1").status, NodeStatus.Gone);
    testing.assertEqual(openTask($s, "j1.0").status, TaskStatus.Queued);
    # Then n1's result arrives after all: first result wins, the queued copy is withdrawn.
    $s = complete($s, "j1.0", "n1", json.map({"sum": 55}), 1, 1, $later + 1);
    testing.assertFalse(accepts($s, "j1.0"));
    # Two nodes of one slot: a window of 4, so j1.1 .. j1.3 are still queued.
    testing.assertEqual(job($s, "j1").queued, 3);
    testing.assertEqual(pick($s, "n2", 0), "j1.1");
    testing.assertEqual(json.asInt(job($s, "j1").acc, "/total"), 55);
}

func testLostSlotReturnsOnlyItsTask() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 2, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    $s = grant($s, "j1.0", "n1", 0, 0);
    $s = grant($s, "j1.1", "n1", 1, 0);
    $s = slotLost($s, "n1", 1, 5);
    testing.assertEqual(openTask($s, "j1.0").status, TaskStatus.Leased);
    testing.assertEqual(openTask($s, "j1.1").status, TaskStatus.Queued);
    testing.assertEqual(node($s, "n1").leased, 1);
    testing.assertEqual($s.retries, 1);
}

func testLeaseWithoutHeartbeatExpires() {
    # A node that registered but whose heartbeats stopped: both its lease and the
    # node run out; the lease's task is queued once, not twice.
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    $s = leaseNext($s, "n1", 0);
    $s = expire($s, defaults().leaseMs + defaults().nodeTimeoutMs);
    testing.assertEqual(openTask($s, "j1.0").status, TaskStatus.Queued);
    testing.assertEqual($s.retries, 1);
    testing.assertEqual(kindQueued($s, "sum"), 2);
}

func testOnlyTheLeaseholderIsMeasured() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = register($s, "w2", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    $s = leaseNext($s, "n1", 0);
    $s = complete($s, "j1.0", "n2", json.map({"sum": 55}), 10, 100, 500);
    testing.assertEqual($s.stats["sum"].tasks, 0);
    $s = leaseNext($s, "n1", 1000);
    $s = complete($s, "j1.1", "n1", json.map({"sum": 155}), 10, 100, 1300);
    testing.assertEqual($s.stats["sum"].tasks, 1);
    testing.assertEqual($s.stats["sum"].computeMs, 100);
    testing.assertEqual($s.stats["sum"].overheadMs, 200);
}

# --- sizing tasks ---------------------------------------------------------------

func testUnitBudgetFollowsMeasurements() {
    def s as State init fresh();
    testing.assertEqual(unitBudget($s, "sum"), 0);
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100000), 0);
    $s = leaseNext($s, "n1", 0);
    # 50 units in 500 ms: 0.1 per ms; a 2000 ms task is 200 units, within 4 x 50.
    $s = complete($s, "j1.0", "n1", json.map({"sum": 0}), 50, 500, 510);
    testing.assertEqual(unitBudget($s, "sum"), 200);
    $s = refill($s, 600);
    def last as int init job($s, "j1").planned - 1;
    def p as json.Value init openTask($s, "j1.{$last}").payload;
    testing.assertEqual(json.asInt($p, "/hi") - json.asInt($p, "/lo") + 1, 200);
    # A faster sample moves the average 30 % of the way: 0.7 * 0.1 + 0.3 * 1.0 = 0.37,
    # 740 units per task; the largest task so far (100) caps it at 400.
    $s = leaseNext($s, "n1", 700);
    $s = complete($s, "j1.1", "n1", json.map({"sum": 0}), 100, 100, 800);
    testing.assertEqual(unitBudget($s, "sum"), 400);
}

func testBudgetGrowsAtMostFourfoldPerStep() {
    # Tiny fast tasks suggest a huge rate; the budget still only quadruples.
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100000000), 0);
    $s = leaseNext($s, "n1", 0);
    $s = complete($s, "j1.0", "n1", json.map({"sum": 0}), 10, 1, 2);
    testing.assertEqual(unitBudget($s, "sum"), GROWTH * 10);
}

# --- failures, expiry and lost nodes --------------------------------------------

func testReportedFailureRequeuesThenFailsTheJob() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    for (def attempt in 1..defaults().maxAttempts + 1) {
        testing.assertEqual(pick($s, "n1", 0), "j1.0");
        $s = grant($s, "j1.0", "n1", 0, $attempt);
        $s = reportFailure($s, "j1.0", "n1", "limit", "too big", $attempt);
    }
    def j as Job init job($s, "j1");
    testing.assertEqual($j.status, JobStatus.Failed);
    testing.assertContains($j.error, "j1.0 failed 3 times, last: limit: too big");
    testing.assertEqual($s.retries, 2);
    testing.assertEqual(node($s, "n1").failed, 3);
    testing.assertEqual(node($s, "n1").leased, 0);
    testing.assertEqual(openTaskCount($s), 0);
    testing.assertEqual(kindQueued($s, "sum"), 0);
}

func testFailureFromANonHolderIsIgnored() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = register($s, "w2", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    $s = leaseNext($s, "n1", 0);
    $s = reportFailure($s, "j1.0", "n2", "x", "y", 1);
    testing.assertEqual(openTask($s, "j1.0").status, TaskStatus.Leased);
}

func testHeartbeatRenewsLeases() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    $s = leaseNext($s, "n1", 0);
    def step as int init defaults().heartbeatMs;
    for (def i in 1..20) {
        $s = heartbeat($s, "n1", $i * $step);
        $s = expire($s, $i * $step);
    }
    testing.assertEqual(openTask($s, "j1.0").status, TaskStatus.Leased);
    testing.assertEqual($s.retries, 0);
}

func testSilentNodeIsGoneAndItsTasksReturn() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 2, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    $s = leaseNext($s, "n1", 0);
    $s = leaseNext($s, "n1", 0);
    $s = expire($s, defaults().nodeTimeoutMs);
    testing.assertEqual(node($s, "n1").status, NodeStatus.Active);
    $s = expire($s, defaults().nodeTimeoutMs + 1);
    testing.assertEqual(node($s, "n1").status, NodeStatus.Gone);
    testing.assertEqual(node($s, "n1").leased, 0);
    testing.assertEqual(job($s, "j1").leased, 0);
    testing.assertEqual($s.retries, 2);
    testing.assertEqual(counts($s).nodesGone, 1);
}

func testGoneNodeCannotHeartbeat() {
    testing.assertThrows("heartbeatGone", "state");
}

# --- node control ---------------------------------------------------------------

func testDrainFinishesLeasesThenLeaves() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    $s = leaseNext($s, "n1", 0);
    $s = control($s, "n1", "drain", 1);
    testing.assertEqual(node($s, "n1").status, NodeStatus.Draining);
    testing.assertEqual(pick($s, "n1", 0), "");
    $s = complete($s, "j1.0", "n1", json.map({"sum": 55}), 1, 1, 2);
    testing.assertEqual(node($s, "n1").status, NodeStatus.Gone);
    testing.assertEqual(job($s, "j1").done, 1);
}

func testDrainWithNothingHeldLeavesAtOnce() {
    def s as State init register(fresh(), "w1", refs(), 1, 0);
    $s = control($s, "n1", "drain", 1);
    testing.assertEqual(node($s, "n1").status, NodeStatus.Gone);
}

func testLeaveReturnsLeases() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    $s = leaseNext($s, "n1", 0);
    $s = control($s, "n1", "leave", 1);
    testing.assertEqual(node($s, "n1").status, NodeStatus.Gone);
    testing.assertEqual(openTask($s, "j1.0").status, TaskStatus.Queued);
}

func testResumeOfADrainingNodeIsRefused() {
    testing.assertThrows("resumeDraining", "state");
}

# --- cancelling -----------------------------------------------------------------

func testCancelDropsTasksAndIgnoresLateResults() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100), 0);
    $s = leaseNext($s, "n1", 0);
    $s = cancel($s, "j1", 5);
    def j as Job init job($s, "j1");
    testing.assertEqual($j.status, JobStatus.Cancelled);
    testing.assertEqual($j.finishedMs, 5);
    testing.assertEqual(openTaskCount($s), 0);
    testing.assertEqual(node($s, "n1").leased, 0);
    testing.assertFalse(accepts($s, "j1.0"));
    $s = complete($s, "j1.0", "n1", json.map({"sum": 55}), 1, 1, 6);
    testing.assertEqual(job($s, "j1").done, 0);
    testing.assertTrue(isIdle($s));
    testing.assertEqual(counts($s).jobsCancelled, 1);
}

func testCancelAClosedJobIsRefused() {
    testing.assertThrows("cancelTwice", "state");
}

# --- endless jobs and failing kinds ---------------------------------------------

func testEndlessJobKeepsItsWindowFull() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 2, 0);
    $s = submit($s, "forever", 0, json.map(), 0);
    testing.assertEqual(job($s, "j1").queued, 4);
    for (def i in 0..50) {
        $s = leaseNext($s, "n1", $i);
        def id as string init heldBy($s, "n1");
        $s = complete($s, $id, "n1", resultOf($s, $id), 1, 1, $i);
        $s = refill($s, $i);
    }
    def j as Job init job($s, "j1");
    testing.assertEqual($j.status, JobStatus.Running);
    testing.assertEqual($j.done, 50);
    testing.assertEqual($j.queued, 4);
    # The endless kind numbers its tasks from 1: 1 + ... + 50.
    testing.assertEqual(json.asInt($j.acc, "/total"), 1275);
}

func testPlanningErrorFailsOnlyThatJob() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "brittle", 0, spec(1000), 0);
    $s = submit($s, "sum", 0, spec(10), 0);
    $s = runToEnd($s, "n1", 1);
    testing.assertEqual(job($s, "j1").status, JobStatus.Failed);
    testing.assertContains(job($s, "j1").error, "planning failed: value: cannot plan past 50");
    testing.assertEqual(job($s, "j2").status, JobStatus.Finished);
}

func testMergeErrorFailsTheJob() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "brittle", 0, spec(100), 0);
    $s = leaseNext($s, "n1", 0);
    $s = complete($s, "j1.0", "n1", json.map({"sum": -1}), 1, 1, 1);
    testing.assertEqual(job($s, "j1").status, JobStatus.Failed);
    testing.assertContains(
        job($s, "j1").error,
        "merge of task j1.0 failed: value: poisoned result");
    testing.assertEqual(node($s, "n1").leased, 0);
}

# --- snapshots ------------------------------------------------------------------

# A snapshot as it travels: encoded to text and decoded again.
func throughText(s as State) {
    return json.decode(json.encode(snapshot($s)));
}

def const HEAD as string init '{"format": 1, "nextJob": 0, "nextNode": 0, "retries": 0, ';

func restoreText(text as string) {
    restore(defaults(), fresh().kinds, json.decode($text), 0);
}

func midRun() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 2, 0);
    $s = submit($s, "sum", 2, spec(200), 0);
    $s = submit($s, "sum", 0, spec(10), 0);
    $s = submit($s, "forever", 0, json.map(), 0);
    $s = leaseNext($s, "n1", 10);
    $s = complete($s, "j1.0", "n1", resultOf($s, "j1.0"), 10, 100, 120);
    $s = leaseNext($s, "n1", 130);
    $s = leaseNext($s, "n1", 130);
    $s = cancel($s, "j3", 140);
    $s = refill($s, 150);
    return $s;
}

func testSnapshotRoundTrip() {
    def before as State init midRun();
    def after as State init restore(defaults(), fresh().kinds, throughText($before), 1000);
    testing.assertEqual($after.jobOrder, $before.jobOrder);
    testing.assertEqual($after.nextJob, 3);
    testing.assertEqual($after.nextNode, 1);
    testing.assertEqual($after.stats["sum"].tasks, 1);
    testing.assertEqual($after.stats["sum"].unitsPerMs, $before.stats["sum"].unitsPerMs);
    def j as Job init job($after, "j1");
    testing.assertEqual($j.status, JobStatus.Running);
    testing.assertEqual($j.done, 1);
    testing.assertEqual($j.planned, job($before, "j1").planned);
    testing.assertEqual(json.encode($j.acc), json.encode(job($before, "j1").acc));
    testing.assertEqual(json.encode($j.cursor), json.encode(job($before, "j1").cursor));
    testing.assertEqual(job($after, "j3").status, JobStatus.Cancelled);
}

func testRestoreRequeuesLeasesAndForgetsNodes() {
    def before as State init midRun();
    testing.assertEqual(job($before, "j1").leased, 2);
    def after as State init restore(defaults(), fresh().kinds, throughText($before), 1000);
    testing.assertEqual(job($after, "j1").leased, 0);
    testing.assertEqual(job($after, "j1").queued, job($before, "j1").queued + 2);
    testing.assertEqual(openTask($after, "j1.1").status, TaskStatus.Queued);
    testing.assertEqual(openTask($after, "j1.1").attempts, 1);
    testing.assertEqual(node($after, "n1").status, NodeStatus.Gone);
    testing.assertEqual(node($after, "n1").leased, 0);
    testing.assertEqual(openTaskCount($after), openTaskCount($before));
    # The queue holds exactly the open tasks, in serving order.
    testing.assertEqual(kindQueued($after, "sum"), openTaskCount($after));
}

func testRestoredRunEndsWithTheSameResult() {
    def after as State init restore(defaults(), fresh().kinds, throughText(midRun()), 1000);
    $after = register($after, "w2", refs(), 2, 1000);
    testing.assertEqual(node($after, "n2").status, NodeStatus.Active);
    $after = runToEnd($after, "n2", 1001);
    testing.assertEqual(json.asInt(job($after, "j1").result), 20100);
    testing.assertEqual(json.asInt(job($after, "j2").result), 55);
}

func testRestoreFailsOpenJobsOfAMissingKind() {
    def kindsNow as map of string to kind.Kind init kind.registry([sumKind()]);
    def after as State init restore(defaults(), $kindsNow, throughText(midRun()), 1000);
    testing.assertEqual(job($after, "j1").status, JobStatus.Running);
    # j3 (forever) was cancelled before: it stays cancelled, not failed.
    testing.assertEqual(job($after, "j3").status, JobStatus.Cancelled);
    def s as State init fresh();
    $s = submit($s, "forever", 0, json.map(), 0);
    $after = restore(defaults(), $kindsNow, throughText($s), 1000);
    testing.assertEqual(job($after, "j1").status, JobStatus.Failed);
    testing.assertEqual(job($after, "j1").error, "kind forever is not in this build");
    testing.assertEqual(openTaskCount($after), 0);
}

func testRestoreRejectsMalformedSnapshots() {
    testing.assertThrowsArgs("restoreText", ['{}'], "state");
    testing.assertThrowsArgs("restoreText", ['{"format": 2}'], "state");
    testing.assertThrowsArgs(
        "restoreText",
        [HEAD + '"jobs": {}, "tasks": [], "nodes": [], "stats": {}}'],
        "state");
    testing.assertThrowsArgs(
        "restoreText",
        [HEAD + '"jobs": [{"id": "j1"}], "tasks": [], "nodes": [], "stats": {}}'],
        "state");
}

func testEmptySnapshotRestoresAnEmptyState() {
    def after as State init restore(defaults(), fresh().kinds, throughText(fresh()), 0);
    testing.assertTrue(isIdle($after));
    testing.assertEqual(nextJobId($after), "j1");
}

# --- planning in serving order --------------------------------------------------

func testEveryOpenJobHasTasksReady() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 2, 0);
    for (def i in 0..30) {
        $s = submit($s, "sum", 0, spec(1000), 0);
    }
    # Window 4 shared by 30 jobs: each keeps at least minWindow (2) ready.
    for (def id in $s.jobOrder) {
        testing.assertTrue(job($s, $id).queued >= 2);
    }
    testing.assertTrue(kindQueued($s, "sum") <= 4 + 2 * 30);
}

func testEqualPriorityJobsShareTheSlots() {
    # An endless job and a later one of the same priority: the later one is not
    # starved; with two slots each job holds one.
    def s as State init fresh();
    $s = register($s, "w1", refs(), 2, 0);
    $s = submit($s, "forever", 0, json.map(), 0);
    $s = submit($s, "forever", 0, json.map(), 0);
    $s = leaseNext($s, "n1", 1);
    $s = leaseNext($s, "n1", 1);
    testing.assertEqual(job($s, "j1").leased, 1);
    testing.assertEqual(job($s, "j2").leased, 1);
}

func testHigherPriorityGoesFirst() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 2, 0);
    $s = submit($s, "forever", 0, json.map(), 0);
    $s = submit($s, "forever", 1, json.map(), 0);
    $s = leaseNext($s, "n1", 1);
    $s = leaseNext($s, "n1", 1);
    testing.assertEqual(job($s, "j2").leased, 2);
    testing.assertEqual(job($s, "j1").leased, 0);
}

func testJobsOfDifferentPriorityBothFinish() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 2, 0);
    $s = submit($s, "sum", 1, spec(30), 0);
    $s = submit($s, "sum", 0, spec(1000), 0);
    # j1 has three tasks in all; j2 gets its share of the window of 4 as well.
    testing.assertEqual(job($s, "j1").queued, 3);
    testing.assertEqual(job($s, "j2").queued, 2);
    $s = runToEnd($s, "n1", 1);
    testing.assertEqual(json.asInt(job($s, "j1").result), 465);
    testing.assertEqual(json.asInt(job($s, "j2").result), 500500);
}

func testRaisedJobGoesFirstAtOnce() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(1000), 0);
    $s = submit($s, "sum", 0, spec(1000), 0);
    testing.assertEqual(pick($s, "n1", 0), "j1.0");
    $s = setPriority($s, "j2", 5, 0);
    testing.assertEqual(pick($s, "n1", 0), "j2.0");
}

func testAgingCountsFromSubmission() {
    # One level per ten minutes: j2 (priority 0) waited thirty minutes longer than j3
    # (priority 2), so it is served first.
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 2, spec(1000), 0);
    $s = cancel($s, "j1", 0);
    $s = submit($s, "sum", 0, spec(1000), 0);
    def later as int init 30 * 60000 + 1;
    $s = submit($s, "sum", 2, spec(1000), $later);
    testing.assertEqual(level($s, "j2", $later), 3);
    testing.assertEqual(level($s, "j3", $later), 2);
    testing.assertEqual(pick($s, "n1", $later), "j2.0");
}

func testPriorityWinsWithinTheAgingStep() {
    # Nine minutes of waiting is no level yet: the fresh priority 1 job goes first.
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(1000), 0);
    $s = submit($s, "sum", 1, spec(1000), 9 * 60000);
    testing.assertEqual(pick($s, "n1", 9 * 60000), "j2.0");
}

func testClosedTasksAreCompactedAway() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(5000), 0);
    $s = runToEnd($s, "n1", 1);
    testing.assertEqual(json.asInt(job($s, "j1").result), 12502500);
    # 500 tasks were closed; the map holds only what is left since the last pass.
    testing.assertTrue(len($s.tasks) <= 130);
    testing.assertEqual(openTaskCount($s), 0);
    testing.assertEqual(json.length(snapshot($s), "/tasks"), 0);
}

func testClearForgetsEndedJobsAndGoneNodes() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = register($s, "w2", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(10), 0);
    $s = submit($s, "sum", 0, spec(1000), 0);
    $s = submit($s, "forever", 0, json.map(), 0);
    $s = cancel($s, "j3", 1);
    $s = leaseNext($s, "n1", 2);
    $s = complete($s, "j1.0", "n1", json.map({"sum": 55}), 1, 1, 3);
    $s = control($s, "n2", "leave", 4);
    $s = clear($s);
    testing.assertEqual($s.jobOrder, ["j2"]);
    testing.assertEqual($s.nodeOrder, ["n1"]);
    testing.assertEqual(nextJobId($s), "j4");
    testing.assertEqual(nextNodeId($s), "n3");
    # A late result for a forgotten job is ignored; the open job runs on.
    testing.assertFalse(accepts($s, "j3.0"));
    $s = runToEnd($s, "n1", 5);
    testing.assertEqual(json.asInt(job($s, "j2").result), 500500);
    testing.assertEqual(json.length(snapshot($s), "/jobs"), 1);
}

func testJobsTakeTurnsOnOneSlot() {
    # One slot: a long job and two short ones of the same priority take turns, so
    # the short ones finish while the long one is still running.
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(1000), 0);
    $s = submit($s, "sum", 0, spec(10), 0);
    $s = submit($s, "sum", 0, spec(10), 0);
    for (def t in 1..5) {
        def id as string init pick($s, "n1", $t);
        $s = grant($s, $id, "n1", 0, $t);
        $s = complete($s, $id, "n1", resultOf($s, $id), 1, 1, $t);
    }
    testing.assertEqual(job($s, "j2").status, JobStatus.Finished);
    testing.assertEqual(job($s, "j3").status, JobStatus.Finished);
    testing.assertEqual(job($s, "j1").done, 2);
}

# --- aging counts waiting, not age ----------------------------------------------

func testEndlessJobDoesNotStarveALaterJobOfItsPriority() {
    # An endless job submitted eleven minutes before a short one of the same
    # priority: served all along, it does not stay a level ahead, so the two take
    # turns on the one slot.
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "forever", 0, json.map(), 0);
    def t0 as int init 11 * 60000;
    $s = submit($s, "sum", 0, spec(10), $t0);
    def served as int init 0;
    for (def i in 0..50) {
        def now as int init $t0 + $i * 1000;
        def id as string init pick($s, "n1", $now);
        $s = grant($s, $id, "n1", 0, $now);
        if (job($s, "j2").leased > 0) {
            $served = $served + 1;
        }
        $s = complete($s, $id, "n1", resultOf($s, $id), 1, 1, $now);
        $s = refill($s, $now);
    }
    testing.assertEqual($served, 1);
    testing.assertEqual(job($s, "j2").status, JobStatus.Finished);
}

func testServingAJobResetsItsAging() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "forever", 0, json.map(), 0);
    testing.assertEqual(level($s, "j1", 20 * 60000), 2);
    $s = grant($s, "j1.0", "n1", 0, 20 * 60000);
    testing.assertEqual(level($s, "j1", 20 * 60000), 0);
    testing.assertEqual(level($s, "j1", 30 * 60000), 1);
}

func testAWaitingLowPriorityJobOvertakesAServedHigherOne() {
    # An endless priority 1 job holds the slot; a priority 0 job submitted at once
    # waits. After ten minutes of waiting it is level 1 and has nothing out, so it is
    # served next; then it waits again.
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "forever", 1, json.map(), 0);
    $s = submit($s, "sum", 0, spec(1000), 0);
    def servedAt as list of int;
    for (def i in 0..25) {
        def now as int init $i * 60000;
        def id as string init pick($s, "n1", $now);
        $s = grant($s, $id, "n1", 0, $now);
        if (job($s, "j2").leased > 0) {
            $servedAt[] = $i;
        }
        $s = complete($s, $id, "n1", resultOf($s, $id), 1, 1, $now);
        $s = refill($s, $now);
    }
    testing.assertEqual($servedAt, [10, 20]);
}

# --- results out of range -------------------------------------------------------

func leasedSum() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(100000), 0);
    $s = grant($s, "j1.0", "n1", 0, 1000);
    return $s;
}

func completeWith(units as int, computeMs as int) {
    def s as State init leasedSum();
    $s = complete($s, "j1.0", "n1", resultOf($s, "j1.0"), $units, $computeMs, 2000);
}

func testOutOfRangeResultsAreRefused() {
    def s as State init leasedSum();
    testing.assertEqual(resultError($s, "j1.0", "n1", 10, 1000, 2000), "");
    testing.assertEqual(resultError($s, "j1.0", "n1", 10, 1000 + CLOCK_SLACK_MS, 2000), "");
    testing.assertContains(resultError($s, "j1.0", "n1", -1, 1, 2000), "units -1");
    testing.assertContains(resultError($s, "j1.0", "n1", MAX_UNITS + 1, 1, 2000), "units");
    testing.assertContains(resultError($s, "j1.0", "n1", 1, -1, 2000), "compute time -1");
    testing.assertContains(
        resultError($s, "j1.0", "n1", 1, 2000 + CLOCK_SLACK_MS, 2000),
        "longer than the lease");
    # Only the leaseholder's lease bounds the compute time; the range applies to all.
    testing.assertEqual(resultError($s, "j1.0", "n2", 1, 600000, 2000), "");
    testing.assertContains(
        resultError($s, "j1.0", "n2", 1, MAX_COMPUTE_MS + 1, 2000),
        "out of range");
    testing.assertThrowsArgs("completeWith", [4000000000000000000, 1], "state");
    testing.assertThrowsArgs("completeWith", [1, -9223372036854775807], "state");
    testing.assertThrowsArgs("completeWith", [1, 5000], "state");
}

func testTheLargestResultsKeepSizingInRange() {
    def s as State init leasedSum();
    $s = complete($s, "j1.0", "n1", resultOf($s, "j1.0"), MAX_UNITS, 0, 1000);
    $s = refill($s, 1001);
    testing.assertEqual(unitBudget($s, "sum"), MAX_UNITS);
    testing.assertEqual($s.stats["sum"].units, MAX_UNITS);
}

func testComputeTimeIsMeasuredUpToTheLeaseAge() {
    def s as State init leasedSum();
    $s = complete($s, "j1.0", "n1", resultOf($s, "j1.0"), 10, 1500, 2000);
    testing.assertEqual($s.stats["sum"].computeMs, 1000);
    testing.assertEqual($s.stats["sum"].overheadMs, 0);
}

func testStatTotalsStopAtTheCap() {
    def s as State init leasedSum();
    $s.stats["sum"].units = STAT_CAP - 5;
    $s = complete($s, "j1.0", "n1", resultOf($s, "j1.0"), MAX_UNITS, 10, 1100);
    testing.assertEqual($s.stats["sum"].units, STAT_CAP);
}

func testRestoreRejectsMeasurementsOutOfRange() {
    def s as State init fresh();
    $s.stats["sum"].computeMs = -5;
    testing.assertThrowsArgs("restoreText", [json.encode(snapshot($s))], "state");
}

# --- one lease per slot ---------------------------------------------------------

func grantTo(slot as int) {
    def s as State init fresh();
    $s = register($s, "w", refs(), 2, 0);
    $s = submit($s, "sum", 0, spec(1000), 0);
    $s = grant($s, "j1.0", "n1", 0, 0);
    $s = grant($s, "j1.1", "n1", $slot, 0);
}

func testOneLeasePerSlot() {
    # Slot 0 holds a task: a second grant to it is refused, and so is a slot the node
    # does not have.
    testing.assertThrowsArgs("grantTo", [0], "state");
    testing.assertThrowsArgs("grantTo", [2], "state");
    testing.assertThrowsArgs("grantTo", [-1], "state");
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(1000), 0);
    for (def i in 0..20) {
        $s = leaseNext($s, "n1", 1);
        $s = refill($s, 1);
    }
    testing.assertEqual(node($s, "n1").leased, 1);
    testing.assertEqual(job($s, "j1").leased, 1);
    testing.assertEqual(slotTask($s, "n1", 0), "j1.0");
    # The slot is free again once its task is done.
    $s = complete($s, "j1.0", "n1", resultOf($s, "j1.0"), 1, 1, 2);
    testing.assertEqual(slotTask($s, "n1", 0), "");
    $s = leaseNext($s, "n1", 3);
    testing.assertEqual(slotTask($s, "n1", 0), "j1.1");
}

func testHeartbeatRenewsOnlyTheNodesOwnLeases() {
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = register($s, "w2", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(1000), 0);
    $s = leaseNext($s, "n1", 0);
    $s = leaseNext($s, "n2", 0);
    $s = heartbeat($s, "n1", 5000);
    testing.assertEqual(openTask($s, slotTask($s, "n1", 0)).deadlineMs, 5000 + defaults().leaseMs);
    testing.assertEqual(openTask($s, slotTask($s, "n2", 0)).deadlineMs, defaults().leaseMs);
}

# --- bounded memory -------------------------------------------------------------

func bounded() {
    def l as Limits init defaults();
    $l.maxOpenJobs = 3;
    $l.keepEndedJobs = 2;
    $l.keepGoneNodes = 1;
    return create($l, kind.registry([sumKind(), foreverKind(), brittleKind()]));
}

func submitPastTheCap() {
    def s as State init bounded();
    for (def i in 0..4) {
        $s = submit($s, "forever", 0, json.map(), 0);
    }
}

func testSubmitPastMaxOpenJobsIsALimit() {
    testing.assertThrows("submitPastTheCap", "limit");
    # Ended jobs do not count.
    def s as State init bounded();
    for (def i in 0..3) {
        $s = submit($s, "forever", 0, json.map(), 0);
    }
    testing.assertEqual(openJobCount($s), 3);
    $s = cancel($s, "j1", 1);
    $s = submit($s, "forever", 0, json.map(), 2);
    testing.assertEqual(openJobCount($s), 3);
}

func testForgetKeepsTheNewestEndedJobsAndGoneNodes() {
    def s as State init bounded();
    for (def i in 0..3) {
        $s = register($s, "w{$i}", refs(), 1, 0);
    }
    for (def i in 0..3) {
        $s = submit($s, "forever", 0, json.map(), 0);
        $s = cancel($s, nextJobIdBefore($s), 1);
    }
    $s = submit($s, "forever", 0, json.map(), 2);
    $s = leaseNext($s, "n3", 3);
    $s = control($s, "n1", "leave", 4);
    $s = control($s, "n2", "leave", 4);
    $s = forget($s);
    testing.assertEqual($s.jobOrder, ["j2", "j3", "j4"]);
    testing.assertEqual($s.nodeOrder, ["n2", "n3"]);
    testing.assertEqual(slotTask($s, "n3", 0), "j4.0");
    # Nothing more to forget: the state is unchanged.
    $s = forget($s);
    testing.assertEqual($s.jobOrder, ["j2", "j3", "j4"]);
    testing.assertEqual(nextJobId($s), "j5");
    testing.assertEqual(json.length(snapshot($s), "/jobs"), 3);
}

func testForgetKeepsAJobWhoseOutputIsNotWritten() {
    def s as State init bounded();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(10), 0);
    $s = leaseNext($s, "n1", 0);
    $s = complete($s, "j1.0", "n1", resultOf($s, "j1.0"), 1, 1, 1);
    for (def i in 0..3) {
        $s = submit($s, "forever", 0, json.map(), 2);
        $s = cancel($s, nextJobIdBefore($s), 3);
    }
    testing.assertEqual(job($s, "j1").status, JobStatus.Finished);
    testing.assertEqual(outbox($s, "j1"), "0;");
    # Four ended, two kept: j1 is the oldest but its output is pending, so j2 and j3
    # go.
    $s = forget($s);
    testing.assertEqual($s.jobOrder, ["j1", "j4"]);
    $s = markWritten($s, "j1", 2);
    $s = submit($s, "forever", 0, json.map(), 4);
    $s = cancel($s, "j5", 5);
    $s = forget($s);
    testing.assertEqual($s.jobOrder, ["j4", "j5"]);
}

# The id `submit` gave last.
func nextJobIdBefore(s as State) {
    def n as int init $s.nextJob;
    return "j{$n}";
}

func registerNamed(name as string) {
    register(fresh(), $name, refs(), 1, 0);
}

func testRegisterRefusesBadNames() {
    testing.assertThrowsArgs("registerNamed", [""], "state");
    testing.assertThrowsArgs("registerNamed", [strings.replicate("x", MAX_NODE_NAME + 1)], "state");
    def s as State init register(fresh(), strings.replicate("x", MAX_NODE_NAME), refs(), 1, 0);
    testing.assertEqual(len(node($s, "n1").name), MAX_NODE_NAME);
}

# --- a busy master is not a silent node -----------------------------------------

func testBusyTimeIsNotSilence() {
    # The master was busy for 9 s, its heartbeats unread: at 12 s the node has been
    # silent for 3 s of the master's attention, not 12, and its lease holds.
    def s as State init fresh();
    $s = register($s, "w1", refs(), 1, 0);
    $s = submit($s, "sum", 0, spec(1000), 0);
    $s = leaseNext($s, "n1", 0);
    $s = excuse($s, 9000, 9000);
    $s = expire($s, 12000);
    testing.assertEqual(node($s, "n1").status, NodeStatus.Active);
    testing.assertEqual(openTask($s, "j1.0").status, TaskStatus.Leased);
    testing.assertEqual($s.retries, 0);
    # Silence after that counts as before.
    $s = expire($s, 9000 + defaults().nodeTimeoutMs + 1);
    testing.assertEqual(node($s, "n1").status, NodeStatus.Gone);
}

func testExcuseNeverMovesALastSignPastNow() {
    def s as State init register(fresh(), "w1", refs(), 1, 0);
    $s = heartbeat($s, "n1", 100);
    $s = excuse($s, 500, 300);
    testing.assertEqual(node($s, "n1").lastSeenMs, 300);
}
