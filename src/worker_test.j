# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
# pragma-jennifer-capability: net
#
# White-box tests for worker.j's pieces that need no master: running a task, and
# what each verbosity level logs. The networked worker is tested in master_test.j
# and scripts/smoke.sh. Run with:
#
#     jennifer test src/worker_test.j

use testing;
use channel;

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

func onlySleep() {
    def all as map of string to kind.Kind init kinds.registry();
    return {"sleep": $all["sleep"]};
}

func runnableOf(queues as list of string) {
    return runnable(onlySleep(), $queues);
}

func testOnlyKindsTheMasterConfirmedAndTheWorkerServesRun() {
    testing.assertEqual(maps.keys(runnableOf(["sleep"])), ["sleep"]);
    testing.assertEqual(len(runnableOf([])), 0);
    # A master naming a kind the worker does not serve is refused.
    testing.assertThrowsArgs("runnableOf", [["exec"]], "proto");
    # A task of a kind not served fails, though the build has the kind.
    def m as proto.Msg init execute(
        runnableOf(["sleep"]),
        "j1.0",
        "pi",
        json.map({"start": 0, "count": 6}));
    match ($m) {
        when Failed(f) { testing.assertEqual($f.errorKind, "kind"); }
        else { testing.assertEqual(proto.name($m), "Failed"); }
    }
}

func testAResultOverTheFrameCapIsSentAsFailed() {
    def big as proto.Msg init proto.Msg.Result{
        taskId: "j1.0",
        result: json.map({"text": strings.replicate("x", 500)}),
        units: 1,
        computeMs: 1
    };
    testing.assertEqual(fitted($big, "j1.0", proto.MAX_FRAME), $big);
    def m as proto.Msg init fitted($big, "j1.0", 100);
    match ($m) {
        when Failed(f) {
            testing.assertEqual($f.taskId, "j1.0");
            testing.assertEqual($f.errorKind, "limit");
        }
        else { testing.assertEqual(proto.name($m), "Failed"); }
    }
}

func testBackoffDoublesUpToItsCap() {
    testing.assertEqual(nextBackoff(1000), 2000);
    testing.assertEqual(nextBackoff(MAX_BACKOFF_MS - 1), MAX_BACKOFF_MS);
    testing.assertEqual(nextBackoff(MAX_BACKOFF_MS), MAX_BACKOFF_MS);
}

# --- against a fake master --------------------------------------------------------

func quiet() {
    return log.toFile("text", "error", "/dev/null");
}

func workerAt(address as string, token as string) {
    return config.WorkerConfig{
        master: $address,
        slots: 1,
        queues: ["sleep"],
        name: "test",
        discoveryPort: 1,
        token: $token,
        verbose: 0,
        execDir: ""
    };
}

func runWorker(address as string, token as string) {
    return spawn {
        return run(workerAt($address, $token), kinds.registry(), quiet());
    };
}

# The master's side of an opening: Challenge, then a Welcome whose proof is right
# when `honest`, or a peer-style proof (what a relaying attacker could offer).
func fakeOpen(c as net.Conn, secret as string, honest as bool) {
    def n as string init proto.nonce();
    wire.send($c, proto.Msg.Challenge{protocol: release.PROTOCOL, nonce: $n}, proto.MAX_FRAME);
    def o as proto.Msg init wire.receive($c, proto.MAX_FRAME);
    def peer as string init "";
    match ($o) {
        when Hello(h) { $peer = $h.nonce; }
        when Attach(a) { $peer = $a.nonce; }
        else {
        }
    }
    def role as string init proto.roleOf($o);
    def p as string init proto.masterProof($secret, $role, $n, $peer);
    if (not $honest) {
        $p = proto.proof($secret, $role, $n, $peer);
    }
    wire.send(
        $c,
        proto.Msg.Welcome{nodeId: "n1", queues: ["sleep"], heartbeatMs: 100, proof: $p},
        proto.MAX_FRAME);
}

# Answer heartbeats with Ack until `done` has a message, then with Control leave.
func fakeControl(c as net.Conn, done as channel of bool) {
    return spawn {
        def going as bool init true;
        while ($going) {
            try {
                wire.receive($c, proto.MAX_FRAME);
                wire.send($c, beatAnswer($done), proto.MAX_FRAME);
            } catch (e) {
                $going = false;
            }
        }
        wire.closeQuietly($c);
        return true;
    };
}

func beatAnswer(done as channel of bool) {
    if (channel.size($done) > 0) {
        return proto.Msg.Control{action: "leave"};
    }
    return proto.Msg.Ack{accepted: true};
}

# A master that welcomes the worker, hands its slot one task of `taskKind`, and
# returns what the slot answered.
func fakeMaster(l as net.Listener, secret as string, taskKind as string) {
    return spawn {
        def control as net.Conn init net.accept($l);
        fakeOpen($control, $secret, true);
        def done as channel of bool init channel.make(1);
        def beats as task of bool init fakeControl($control, $done);
        def slot as net.Conn init net.accept($l);
        fakeOpen($slot, $secret, true);
        wire.receive($slot, proto.MAX_FRAME);
        wire.send(
            $slot,
            proto.Msg.Task{
                taskId: "j1.0",
                jobId: "j1",
                kind: $taskKind,
                index: 0,
                payload: json.map({"start": 0, "count": 6})
            },
            proto.MAX_FRAME);
        def outcome as proto.Msg init wire.receive($slot, proto.MAX_FRAME);
        wire.send($slot, proto.Msg.Ack{accepted: true}, proto.MAX_FRAME);
        channel.send($done, true);
        task.waitTimeout($beats, 10000);
        wire.closeQuietly($slot);
        return $outcome;
    };
}

func testATaskOfAKindNotServedIsRefused() {
    def l as net.Listener init net.listen("127.0.0.1:0");
    defer net.close($l);
    def m as task of proto.Msg init fakeMaster($l, "s3cret", "pi");
    def w as task of int init runWorker(net.address($l), "s3cret");
    def outcome as proto.Msg init task.waitTimeout($m, 10000);
    match ($outcome) {
        when Failed(f) { testing.assertEqual($f.errorKind, "kind"); }
        else { testing.assertEqual(proto.name($outcome), "Failed"); }
    }
    testing.assertEqual(task.waitTimeout($w, 10000), 0);
}

# A master that does not prove the token: it sees the opening and nothing more.
func impostor(l as net.Listener, secret as string) {
    return spawn {
        def c as net.Conn init net.accept($l);
        fakeOpen($c, $secret, false);
        def more as string init "nothing";
        try {
            $more = proto.name(wire.receive($c, proto.MAX_FRAME));
        } catch (e) {
            $more = "nothing";
        }
        wire.closeQuietly($c);
        return $more;
    };
}

func testAWorkerRefusesAMasterWithoutTheProof() {
    def l as net.Listener init net.listen("127.0.0.1:0");
    defer net.close($l);
    def m as task of string init impostor($l, "s3cret");
    testing.assertEqual(task.waitTimeout(runWorker(net.address($l), "s3cret"), 10000), 1);
    testing.assertEqual(task.waitTimeout($m, 10000), "nothing");
}
