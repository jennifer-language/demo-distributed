# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
# pragma-jennifer-capability: net
#
# Integration tests: a real master, real workers and the client, in one process,
# over loopback on ephemeral ports, with fast heartbeats. Each test starts its own
# master on a fresh data directory and stops everything it started. Run with:
#
#     jennifer test src/master_test.j

use testing;

import "./worker.j" as worker;
import "./client.j" as client;
import "./kinds/pi.j" as pi;

# --- harness --------------------------------------------------------------------

def const WAIT_MS as int init 30000;

# The tests provoke refusals and failures on purpose; their log lines go nowhere.
func quiet() {
    return log.toFile("text", "error", "/dev/null");
}

func fastLimits() {
    def l as state.Limits init state.defaults();
    $l.heartbeatMs = 100;
    $l.leaseMs = 1000;
    $l.nodeTimeoutMs = 1000;
    $l.idleRetryMs = 50;
    return $l;
}

func masterConfig(dir as string, token as string) {
    return config.MasterConfig{
        dataDir: $dir,
        port: 0,
        discoveryPort: 0,
        headless: true,
        exitWhenDone: false,
        persistMs: 50,
        taskMs: 2000,
        agingS: 600,
        token: $token
    };
}

func runMaster(m as Master, c as config.MasterConfig) {
    return spawn {
        return run($m, $c, fastLimits(), kinds.registry(), quiet(), headless());
    };
}

func workerConfig(address as string, slots as int, token as string) {
    return config.WorkerConfig{
        master: $address,
        slots: $slots,
        queues: [],
        name: "test",
        discoveryPort: 1,
        token: $token,
        verbose: 0,
        execDir: ""
    };
}

func runWorker(address as string, slots as int, token as string) {
    return spawn {
        return worker.run(workerConfig($address, $slots, $token), kinds.registry(), quiet());
    };
}

func finish(m as Master, t as task of int) {
    stop($m);
    return task.waitTimeout($t, WAIT_MS);
}

func textFile(text as string) {
    def p as string init fs.makeTempFile("", "master-test-", ".txt");
    fs.writeString($p, $text);
    return $p;
}

func sampleText() {
    def lines as list of string;
    for (def i in 0..400) {
        $lines[] = "And the earth was without form, and void; line {$i} of the test.";
    }
    return strings.join($lines, "\n") + "\n";
}

# Lease one task as a worker would, over raw protocol, and return the open
# connections; the caller drops them to play a worker that vanished mid-task.
def struct Fake {
    control as net.Conn,
    slot as net.Conn,
    taskId as string
};

func fakeWorker(address as string) {
    def control as net.Conn init net.connect($address);
    def hello as proto.Msg init proto.Msg.Hello{
        protocol: release.PROTOCOL,
        node: "fake",
        kinds: ["pi@1.0.0"],
        slots: 1,
        nonce: "",
        proof: ""
    };
    def nodeId as string init "";
    def welcome as proto.Msg init wire.open($control, $hello, "");
    match ($welcome) {
        when Welcome(w) { $nodeId = $w.nodeId; }
        else {
        }
    }
    def slot as net.Conn init net.connect($address);
    wire.open(
        $slot,
        proto.Msg.Attach{
            protocol: release.PROTOCOL,
            nodeId: $nodeId,
            slot: 0,
            nonce: "",
            proof: ""
        },
        "");
    def taskId as string init "";
    def leased as proto.Msg init wire.ask($slot, proto.Msg.Lease{queues: ["pi"]}, proto.MAX_FRAME);
    match ($leased) {
        when Task(t) { $taskId = $t.taskId; }
        else {
        }
    }
    return Fake{control: $control, slot: $slot, taskId: $taskId};
}

func submitTo(address as string, kindName as string, spec as json.Value) {
    def conn as net.Conn init client.connect($address, "");
    defer wire.closeQuietly($conn);
    return client.submit($conn, $kindName, 0, $spec, json.map());
}

func queryAt(address as string, jobId as string) {
    def conn as net.Conn init client.connect($address, "");
    defer wire.closeQuietly($conn);
    return client.query($conn, $jobId);
}

func connectWithToken(address as string, token as string) {
    client.connect($address, $token);
}

# --- tests ----------------------------------------------------------------------

func testJobsRunAcrossWorkers() {
    def dir as string init fs.makeTempDir("", "master-test-");
    defer fs.removeAll($dir);
    def c as config.MasterConfig init masterConfig($dir, "");
    def m as Master init start($c, fastLimits());
    def mt as task of int init runMaster($m, $c);
    def w1 as task of int init runWorker($m.address, 2, "");
    def w2 as task of int init runWorker($m.address, 2, "");

    def text as string init sampleText();
    def conn as net.Conn init client.connect($m.address, "");
    def piId as string init client.submit(
        $conn,
        "pi",
        0,
        json.map({"digits": "600"}),
        json.map());
    def wcId as string init client.submit(
        $conn,
        "wordcount",
        3,
        json.map({"top": "5"}),
        json.set(json.map(), "/input", $text));
    def piDone as client.JobReport init client.waitFor($conn, $piId, 50);
    def wcDone as client.JobReport init client.waitFor($conn, $wcId, 50);
    wire.closeQuietly($conn);

    testing.assertEqual($piDone.status, "Finished");
    testing.assertEqual(json.asInt($piDone.result, "/digits"), 600);
    testing.assertEqual($wcDone.status, "Finished");
    def local as string init textFile($text);
    defer fs.remove($local);
    def reference as kind.LocalRun init kind.runLocal(
        kinds.registry()["wordcount"],
        json.set(json.map({"top": 5}), "/input", $local),
        0,
        0);
    testing.assertEqual(json.encode($wcDone.result), json.encode($reference.result));

    testing.assertEqual(command($m, "n1", "leave"), proto.Msg.Ack{accepted: true});
    testing.assertEqual(command($m, "n2", "leave"), proto.Msg.Ack{accepted: true});
    testing.assertEqual(task.waitTimeout($w1, WAIT_MS), 0);
    testing.assertEqual(task.waitTimeout($w2, WAIT_MS), 0);
    testing.assertEqual(finish($m, $mt), 0);
    # The output file holds the expansion; the upload is in the job's input directory.
    testing.assertEqual(
        fs.readString(path.join($dir, "jobs", $piId, "output.txt")),
        pi.hexDigits(0, 600));
    testing.assertEqual(fs.readString(path.join($dir, "jobs", $wcId, "input", "input")), $text);
    testing.assertTrue(fs.isFile(path.join($dir, "jobs", $wcId, "result.json")));
}

func testRestartKeepsJobs() {
    def dir as string init fs.makeTempDir("", "master-test-");
    defer fs.removeAll($dir);
    def c as config.MasterConfig init masterConfig($dir, "");
    def m as Master init start($c, fastLimits());
    def mt as task of int init runMaster($m, $c);
    def w as task of int init runWorker($m.address, 1, "");
    def id as string init submitTo($m.address, "pi", json.map({"digits": "60"}));
    def conn as net.Conn init client.connect($m.address, "");
    def first as client.JobReport init client.waitFor($conn, $id, 50);
    wire.closeQuietly($conn);
    command($m, "n1", "leave");
    task.waitTimeout($w, WAIT_MS);
    testing.assertEqual(finish($m, $mt), 0);

    def m2 as Master init start($c, fastLimits());
    def mt2 as task of int init runMaster($m2, $c);
    def again as client.JobReport init queryAt($m2.address, $id);
    testing.assertEqual($again.status, "Finished");
    testing.assertEqual(json.encode($again.result), json.encode($first.result));
    # Ids continue where they stopped.
    testing.assertEqual(submitTo($m2.address, "pi", json.map({"digits": "6"})), "j2");
    testing.assertEqual(finish($m2, $mt2), 0);
}

func testAVanishedWorkersTaskIsDoneByAnother() {
    def dir as string init fs.makeTempDir("", "master-test-");
    defer fs.removeAll($dir);
    def c as config.MasterConfig init masterConfig($dir, "");
    def m as Master init start($c, fastLimits());
    def mt as task of int init runMaster($m, $c);
    def id as string init submitTo($m.address, "pi", json.map({"digits": "96"}));
    def fake as Fake init fakeWorker($m.address);
    testing.assertEqual($fake.taskId, $id + ".0");
    # The fake worker disappears holding the first task.
    wire.closeQuietly($fake.slot);
    wire.closeQuietly($fake.control);
    def w as task of int init runWorker($m.address, 2, "");
    def conn as net.Conn init client.connect($m.address, "");
    def r as client.JobReport init client.waitFor($conn, $id, 50);
    wire.closeQuietly($conn);
    testing.assertEqual($r.status, "Finished");
    command($m, "n2", "leave");
    task.waitTimeout($w, WAIT_MS);
    testing.assertEqual(finish($m, $mt), 0);
    testing.assertEqual(
        fs.readString(path.join($dir, "jobs", $id, "output.txt")),
        pi.hexDigits(0, 96));
}

# A second connection for slot 0 of node `nodeId`, past its Welcome.
func attachSlot(address as string, nodeId as string) {
    def slot as net.Conn init net.connect($address);
    wire.open(
        $slot,
        proto.Msg.Attach{
            protocol: release.PROTOCOL,
            nodeId: $nodeId,
            slot: 0,
            nonce: "",
            proof: ""
        },
        "");
    return $slot;
}

func testASupersededSlotConnectionIsIgnored() {
    def dir as string init fs.makeTempDir("", "master-test-");
    defer fs.removeAll($dir);
    def c as config.MasterConfig init masterConfig($dir, "");
    def m as Master init start($c, fastLimits());
    def mt as task of int init runMaster($m, $c);
    def id as string init submitTo($m.address, "pi", json.map({"digits": "6"}));
    def fake as Fake init fakeWorker($m.address);
    # The slot attaches again on a new connection (as after a broken one) and leases.
    def again as net.Conn init attachSlot($m.address, "n1");
    def leased as proto.Msg init wire.ask($again, proto.Msg.Lease{queues: ["pi"]}, proto.MAX_FRAME);
    def payload as json.Value init json.map();
    match ($leased) {
        when Task(t) {
            testing.assertEqual($t.taskId, $fake.taskId);
            $payload = $t.payload;
        }
        else { testing.assertEqual(proto.name($leased), "Task"); }
    }
    def outcome as proto.Msg init worker.execute(kinds.registry(), $fake.taskId, "pi", $payload);
    # The old connection is stale: no lease, no result, and its end costs nothing.
    testing.assertEqual(
        proto.name(wire.ask($fake.slot, proto.Msg.Lease{queues: ["pi"]}, proto.MAX_FRAME)),
        "Refused");
    testing.assertEqual(
        wire.ask($fake.slot, $outcome, proto.MAX_FRAME),
        proto.Msg.Ack{accepted: false});
    wire.closeQuietly($fake.slot);
    time.sleep(time.fromMilliseconds(200));
    testing.assertEqual(wire.ask($again, $outcome, proto.MAX_FRAME), proto.Msg.Ack{accepted: true});
    def r as client.JobReport init queryAt($m.address, $id);
    testing.assertEqual($r.status, "Finished");
    wire.closeQuietly($again);
    wire.closeQuietly($fake.control);
    testing.assertEqual(finish($m, $mt), 0);
}

func testTokenIsRequired() {
    def dir as string init fs.makeTempDir("", "master-test-");
    defer fs.removeAll($dir);
    def c as config.MasterConfig init masterConfig($dir, "s3cret");
    def m as Master init start($c, fastLimits());
    def mt as task of int init runMaster($m, $c);
    testing.assertEqual(task.waitTimeout(runWorker($m.address, 1, "wrong"), WAIT_MS), 1);
    testing.assertThrowsArgs("connectWithToken", [$m.address, "wrong"], "client");
    testing.assertThrowsArgs("connectWithToken", [$m.address, ""], "client");
    wire.closeQuietly(client.connect($m.address, "s3cret"));
    testing.assertEqual(finish($m, $mt), 0);
}

# The relay attack: a worker's Hello proof, offered as a Client proof on the same
# challenge, is refused.
func relayedProof(address as string, secret as string) {
    def conn as net.Conn init net.connect($address);
    defer wire.closeQuietly($conn);
    def challenge as proto.Msg init wire.receive($conn, proto.MAX_FRAME);
    def n as string init "";
    match ($challenge) {
        when Challenge(c) { $n = $c.nonce; }
        else {
        }
    }
    def mine as string init proto.nonce();
    return wire.ask(
        $conn,
        proto.Msg.Client{
            protocol: release.PROTOCOL,
            nonce: $mine,
            proof: proto.proof($secret, proto.ROLE_HELLO, $n, $mine)
        },
        proto.MAX_FRAME);
}

func testProofsAreBoundToTheRole() {
    def dir as string init fs.makeTempDir("", "master-test-");
    defer fs.removeAll($dir);
    def c as config.MasterConfig init masterConfig($dir, "s3cret");
    def m as Master init start($c, fastLimits());
    def mt as task of int init runMaster($m, $c);
    testing.assertEqual(proto.name(relayedProof($m.address, "s3cret")), "Refused");
    testing.assertEqual(finish($m, $mt), 0);
}

func testPeersWithATokenRefuseAMasterWithout() {
    def dir as string init fs.makeTempDir("", "master-test-");
    defer fs.removeAll($dir);
    def c as config.MasterConfig init masterConfig($dir, "");
    def m as Master init start($c, fastLimits());
    def mt as task of int init runMaster($m, $c);
    testing.assertThrowsArgs("connectWithToken", [$m.address, "s3cret"], "client");
    testing.assertEqual(task.waitTimeout(runWorker($m.address, 1, "s3cret"), WAIT_MS), 1);
    testing.assertEqual(finish($m, $mt), 0);
}

func testBadSubmissionsAreRefused() {
    def dir as string init fs.makeTempDir("", "master-test-");
    defer fs.removeAll($dir);
    def c as config.MasterConfig init masterConfig($dir, "");
    def m as Master init start($c, fastLimits());
    def mt as task of int init runMaster($m, $c);
    testing.assertThrowsArgs("submitTo", [$m.address, "nope", json.map()], "client");
    testing.assertThrowsArgs(
        "submitTo",
        [$m.address, "pi", json.map({"digits": "many"})],
        "client");
    testing.assertThrowsArgs("submitTo", [$m.address, "wordcount", json.map()], "client");
    testing.assertThrowsArgs("queryAt", [$m.address, "j9"], "client");
    # Nothing was accepted, so the next job is the first.
    testing.assertEqual(submitTo($m.address, "pi", json.map({"digits": "6"})), "j1");
    testing.assertEqual(finish($m, $mt), 0);
}

func submitFiles(address as string, kindName as string, spec as json.Value, files as json.Value) {
    def conn as net.Conn init client.connect($address, "");
    defer wire.closeQuietly($conn);
    return client.submit($conn, $kindName, 0, $spec, $files);
}

func testFileOptionsMustBeUploads() {
    def dir as string init fs.makeTempDir("", "master-test-");
    defer fs.removeAll($dir);
    def c as config.MasterConfig init masterConfig($dir, "");
    def m as Master init start($c, fastLimits());
    def mt as task of int init runMaster($m, $c);
    # A path would name a file on the master: refused before anything is read.
    def secret as string init textFile("not for clients\n");
    defer fs.remove($secret);
    testing.assertThrowsArgs(
        "submitFiles",
        [$m.address, "wordcount", json.map({"input": $secret}), json.map()],
        "client");
    # An upload the kind refuses in begin leaves no files behind for the next job.
    testing.assertThrowsArgs(
        "submitFiles",
        [$m.address, "wordcount", json.map({"top": "-1"}), json.map({"input": sampleText()})],
        "client");
    testing.assertFalse(fs.exists(path.join($dir, "jobs", "j1", "input", "input")));
    def id as string init submitFiles(
        $m.address,
        "wordcount",
        json.map({"top": "3"}),
        json.map({"input": sampleText()}));
    testing.assertEqual($id, "j1");
    testing.assertEqual(finish($m, $mt), 0);
}

func testDrainFromTheMaster() {
    def dir as string init fs.makeTempDir("", "master-test-");
    defer fs.removeAll($dir);
    def c as config.MasterConfig init masterConfig($dir, "");
    def m as Master init start($c, fastLimits());
    def mt as task of int init runMaster($m, $c);
    def w as task of int init runWorker($m.address, 1, "");
    def id as string init submitTo($m.address, "pi", json.map({"digits": "12"}));
    def conn as net.Conn init client.connect($m.address, "");
    client.waitFor($conn, $id, 50);
    wire.closeQuietly($conn);
    testing.assertEqual(command($m, "n1", "drain"), proto.Msg.Ack{accepted: true});
    testing.assertEqual(task.waitTimeout($w, WAIT_MS), 0);
    testing.assertEqual(proto.name(command($m, "n1", "resume")), "Problem");
    testing.assertEqual(proto.name(command($m, "n9", "pause")), "Problem");
    testing.assertEqual(finish($m, $mt), 0);
}

# --- keyboard actions -----------------------------------------------------------

func askMaster(m as Master, verb as string, jobId as string, priority as int) {
    def reply as channel of proto.Msg init channel.make(1);
    if ($verb == "cancel") {
        channel.send($m.inbox, Event.Cancel{jobId: $jobId, reply: $reply});
    } else {
        channel.send($m.inbox, Event.Prioritize{jobId: $jobId, priority: $priority, reply: $reply});
    }
    return channel.recvTimeout($reply, WAIT_MS);
}

func testCancelAndPriorityThroughTheActor() {
    def dir as string init fs.makeTempDir("", "master-test-");
    defer fs.removeAll($dir);
    def c as config.MasterConfig init masterConfig($dir, "");
    def m as Master init start($c, fastLimits());
    def mt as task of int init runMaster($m, $c);
    def id as string init submitTo($m.address, "pi", json.map());
    testing.assertEqual(askMaster($m, "priority", $id, 7), proto.Msg.Ack{accepted: true});
    testing.assertEqual(proto.name(askMaster($m, "priority", $id, 101)), "Problem");
    testing.assertEqual(askMaster($m, "cancel", $id, 0), proto.Msg.Ack{accepted: true});
    testing.assertEqual(queryAt($m.address, $id).status, "Cancelled");
    testing.assertEqual(proto.name(askMaster($m, "cancel", $id, 0)), "Problem");
    testing.assertEqual(proto.name(askMaster($m, "cancel", "j9", 0)), "Problem");
    def reply as channel of proto.Msg init channel.make(1);
    channel.send($m.inbox, Event.Clear{reply: $reply});
    testing.assertEqual(channel.recvTimeout($reply, WAIT_MS), proto.Msg.Ack{accepted: true});
    testing.assertThrowsArgs("queryAt", [$m.address, $id], "client");
    testing.assertEqual(finish($m, $mt), 0);
}

func testKeyboardActionsBecomeEvents() {
    def inbox as channel of Event init channel.make(4);
    def d as Display init perform(
        headless(),
        tui.Action{verb: "cancel", target: "j2", value: 0},
        $inbox);
    $d = perform($d, tui.Action{verb: "drain", target: "n1", value: 0}, $inbox);
    $d = perform($d, tui.Action{verb: "quit", target: "", value: 0}, $inbox);
    testing.assertTrue($d.quit);
    testing.assertEqual(len($d.replies), 2);
    testing.assertEqual($d.ui.message, "n1: drain...");
    def first as Event init channel.recv($inbox);
    match ($first) {
        when Cancel(x) {
            testing.assertEqual($x.jobId, "j2");
            channel.send(
                $x.reply,
                proto.Msg.Problem{errorKind: "state", message: "job j2 has ended"});
        }
        else { testing.assertTrue(false); }
    }
    def second as Event init channel.recv($inbox);
    match ($second) {
        when Command(x) {
            testing.assertEqual($x.action, "drain");
            testing.assertFalse($x.fromWorker);
        }
        else { testing.assertTrue(false); }
    }
    $d = collectReplies($d);
    testing.assertEqual($d.ui.message, "job j2 has ended");
    testing.assertEqual(len($d.replies), 1);
}

# Raw connections that read the master's Challenge and then say nothing: a flood of
# openings from this host.
func floodOpenings(address as string, n as int) {
    def conns as list of net.Conn;
    for (def i in 0..$n) {
        def c as net.Conn init net.connect($address);
        wire.receiveWithin($c, proto.MAX_FRAME, WAIT_MS);
        $conns[] = $c;
    }
    return $conns;
}

# Whether the master closed a connection (as opposed to still waiting on it).
func closedByMaster(c as net.Conn) {
    def closed as bool init false;
    try {
        wire.receiveWithin($c, proto.MAX_FRAME, 50);
    } catch (e) {
        $closed = $e.kind == "closed";
    }
    return $closed;
}

func testAFloodOfOpeningsDoesNotLockOutPeers() {
    def dir as string init fs.makeTempDir("", "master-test-");
    defer fs.removeAll($dir);
    def c as config.MasterConfig init masterConfig($dir, "s3cret");
    def m as Master init startLogged($c, fastLimits(), quiet());
    def mt as task of int init runMaster($m, $c);
    def flood as list of net.Conn init floodOpenings($m.address, MAX_OPENINGS_PER_HOST + 20);
    # A worker and a client, proving the token, get in and run a job meanwhile.
    def w as task of int init runWorker($m.address, 2, "s3cret");
    def conn as net.Conn init client.connect($m.address, "s3cret");
    def id as string init client.submit($conn, "pi", 0, json.map({"digits": "64"}), json.map());
    testing.assertEqual(client.waitFor($conn, $id, 50).status, "Finished");
    wire.closeQuietly($conn);
    # The oldest openings were closed to make room; at most the cap still wait.
    def closed as int init 0;
    for (def f in $flood) {
        if (closedByMaster($f)) {
            $closed = $closed + 1;
        }
        wire.closeQuietly($f);
    }
    testing.assertTrue($closed >= len($flood) - MAX_OPENINGS_PER_HOST);
    testing.assertEqual(command($m, "n1", "leave"), proto.Msg.Ack{accepted: true});
    testing.assertEqual(task.waitTimeout($w, WAIT_MS), 0);
    testing.assertEqual(finish($m, $mt), 0);
}
