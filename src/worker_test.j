# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.28.0
# pragma-jennifer-capability: net
#
# White-box tests for worker.j's pieces that need no master: running a task, and
# what each verbosity level logs. The networked worker is tested in master_test.j
# and scripts/smoke.sh. Run with:
#
#     jennifer test src/worker_test.j

use testing;

func logFile() {
    return fs.makeTempFile("", "worker-test-", ".log");
}

# What one received-and-finished task logs at a verbosity level.
func logged(verbose as int, outcome as proto.Msg) {
    def p as string init logFile();
    defer fs.remove($p);
    def lg as log.Logger init log.toFile("text", "info", $p);
    logReceived($lg, $verbose, 1, "j1.0", "j1", "pi", json.map({"start": 0, "count": 6}));
    logFinished($lg, $verbose, 1, $outcome);
    return fs.readString($p);
}

func done() {
    return proto.Msg.Result{
        taskId: "j1.0",
        result: json.map({"start": 0}),
        units: 1,
        computeMs: 12
    };
}

func testExecuteReturnsAResult() {
    def m as proto.Msg init execute(
        kinds.registry(),
        "j1.0",
        "pi",
        json.map({"start": 0, "count": 6}));
    match ($m) {
        when Result(r) {
            testing.assertEqual($r.taskId, "j1.0");
            testing.assertEqual(json.asString($r.result, "/hex"), "243F6A");
            testing.assertEqual($r.units, 1);
        }
        else { testing.assertEqual(proto.name($m), "Result"); }
    }
}

func testExecuteReportsFailures() {
    def bad as proto.Msg init execute(
        kinds.registry(),
        "j1.0",
        "pi",
        json.map({"start": -1, "count": 6}));
    testing.assertEqual(
        $bad,
        proto.Msg.Failed{
            taskId: "j1.0",
            errorKind: "value",
            message: "pi: position must be >= 0 and count >= 1"
        });
    def unknown as proto.Msg init execute(kinds.registry(), "j1.0", "nope", json.map());
    testing.assertEqual(proto.name($unknown), "Failed");
}

func testVerbosityLevels() {
    testing.assertEqual(logged(0, done()), "");
    def one as string init logged(1, done());
    testing.assertContains($one, "task received");
    testing.assertFalse(strings.contains($one, "task done"));
    def two as string init logged(2, done());
    testing.assertContains($two, "task done");
    testing.assertContains($two, "ms=12");
    testing.assertFalse(strings.contains($two, "payload"));
    def three as string init logged(3, done());
    testing.assertContains($three, "payload=");
    testing.assertContains($three, "result=");
}

func testFailuresAreAlwaysLogged() {
    def text as string init logged(
        0,
        proto.Msg.Failed{taskId: "j1.0", errorKind: "value", message: "bad"});
    testing.assertContains($text, "task failed");
    testing.assertContains($text, "value: bad");
}

func testShorten() {
    testing.assertEqual(shorten("abc"), "abc");
    def long as string init strings.replicate("x", SHOW_CHARS + 5);
    testing.assertEqual(len(shorten($long)), SHOW_CHARS + 3);
}

func served(requested as list of string, canExec as bool) {
    return servedKinds($requested, ["wordcount", "pi", "sleep", "exec"], $canExec);
}

func testExecIsServedOnlyWithAnExecDirectory() {
    testing.assertEqual(served([], false), ["wordcount", "pi", "sleep"]);
    testing.assertEqual(served([], true), ["wordcount", "pi", "sleep", "exec"]);
    testing.assertEqual(served(["exec"], true), ["exec"]);
    testing.assertThrowsArgs("served", [["exec"], false], "cli");
    testing.assertThrowsArgs("served", [["nope"], true], "cli");
}
