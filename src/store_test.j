# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
#
# White-box tests for store.j. The backend checks (`check...`) take a fresh backend
# and run once per implemented backend, listed in `backendNames()`: a new backend
# joins that list and must pass them all. Flat backends live in temporary
# directories, removed afterwards. Run with:
#
#     jennifer test src/store_test.j

use testing;

import "./kinds/pi.j" as pi;

# --- backends under test --------------------------------------------------------

func backendNames() {
    return ["flat"];
}

func newBackend(name as string) {
    match ($name) {
        when "flat" { return flat(fs.makeTempDir("", "store-test-")); }
    }
    throw Error{kind: "test", message: "no backend " + $name};
}

func dispose(b as Backend) {
    match ($b) {
        when Flat(f) { fs.removeAll($f.dir); }
        when Redis(r) {
        }
    }
}

# Run one check against every backend.
func eachBackend(check as func) {
    for (def name in backendNames()) {
        def b as Backend init newBackend($name);
        defer dispose($b);
        $check($b);
    }
}

# --- helpers --------------------------------------------------------------------

func piKinds() {
    return kind.registry([pi.define()]);
}

# A state running one finite pi job on one node, in tasks of 6 digits: the
# measurements are seeded at 6 digits per 2000 ms, the target task duration, and
# every step reports the same.
func piState(digits as int) {
    def s as state.State init state.create(state.defaults(), piKinds());
    $s.stats["pi"] = state.KindStats{
        tasks: 1,
        units: 6,
        computeMs: 2000,
        overheadMs: 0,
        unitsPerMs: 0.003,
        largest: 0
    };
    $s = state.register($s, "w", ["pi@1.0.0"], 1, 0);
    $s = state.submit($s, "pi", 0, json.map({"digits": $digits}), 0);
    return $s;
}

# Lease, work and complete one task. Units of 6 digits keep it quick.
func step(s as state.State, now as int) {
    def id as string init state.pick($s, "n1", 0);
    if ($id == "") {
        $s = state.refill($s, $now);
        $id = state.pick($s, "n1", 0);
    }
    $s = state.grant($s, $id, "n1", 0, $now);
    def out as kind.Output init kind.work($s.kinds["pi"], $s.tasks[$id].payload);
    $s = state.complete($s, $id, "n1", $out.result, $out.units, 2000, $now + 2000);
    return $s;
}

func snapshotText(b as Backend) {
    return json.encode(load($b).snapshot);
}

# --- the backend checks ---------------------------------------------------------

func checkFirstStartFindsNothing(b as Backend) {
    testing.assertFalse(load($b).found);
    def s as state.State init recover($b, state.defaults(), piKinds(), 0);
    testing.assertTrue(state.isIdle($s));
}

func checkSnapshotRoundTrip(b as Backend) {
    def s as state.State init step(piState(60), 1);
    def snap as json.Value init state.snapshot($s);
    $b = save($b, $snap, 1234);
    def got as Loaded init load($b);
    testing.assertTrue($got.found);
    testing.assertEqual($got.savedMs, 1234);
    testing.assertEqual(json.encode($got.snapshot), json.encode($snap));
    # Saving again through the threaded backend is fine.
    $b = save($b, state.snapshot(step($s, 2)), 1300);
    testing.assertEqual(load($b).savedMs, 1300);
}

func checkOutputAppendAndTruncate(b as Backend) {
    testing.assertEqual(readOutput($b, "j1"), "");
    testing.assertEqual(outputSize($b, "j1"), 0);
    appendOutput($b, "j1", "243F");
    appendOutput($b, "j1", "6A88");
    testing.assertEqual(readOutput($b, "j1"), "243F6A88");
    testing.assertEqual(outputSize($b, "j1"), 8);
    truncateOutput($b, "j1", 8);
    truncateOutput($b, "j1", 3);
    testing.assertEqual(readOutput($b, "j1"), "243");
    def caught as string init "";
    try {
        truncateOutput($b, "j1", 10);
    } catch (e) {
        $caught = $e.kind;
    }
    testing.assertEqual($caught, "store");
}

func checkResults(b as Backend) {
    testing.assertFalse(hasResult($b, "j2"));
    writeResult($b, "j2", json.decode('{"digits": 12}'));
    testing.assertTrue(hasResult($b, "j2"));
    testing.assertEqual(json.asInt(readResult($b, "j2"), "/digits"), 12);
}

func checkJobIdsCannotEscape(b as Backend) {
    for (def bad in ["", "j", "x1", "j1/../../etc", "../j1", "j-1", "j1 "]) {
        def caught as string init "";
        try {
            appendOutput($b, $bad, "x");
        } catch (e) {
            $caught = $e.kind;
        }
        testing.assertEqual($caught, "store");
    }
}

func checkFlushWritesOutputAndResults(b as Backend) {
    def s as state.State init piState(12);
    $s = step($s, 1);
    testing.assertEqual(state.outbox($s, "j1"), "243F6A");
    $s = flush($b, $s);
    testing.assertEqual(state.outbox($s, "j1"), "");
    testing.assertEqual(state.job($s, "j1").outputBytes, 6);
    $s = flush($b, $s);
    testing.assertEqual(readOutput($b, "j1"), "243F6A");
    $s = step($s, 2);
    $s = flush($b, $s);
    testing.assertEqual(state.job($s, "j1").status, state.JobStatus.Finished);
    testing.assertEqual(readOutput($b, "j1"), "243F6A8885A3");
    testing.assertEqual(json.asInt(readResult($b, "j1"), "/digits"), 12);
}

func checkRecoveryAfterACrashMatchesAnUninterruptedRun(b as Backend) {
    def s as state.State init piState(36);
    for (def i in 1..3) {
        $s = step($s, $i);
    }
    $s = flush($b, $s);
    $b = save($b, state.snapshot($s), 3);
    # Two more results reach the output file, then the master dies before the next
    # snapshot.
    $s = step(step($s, 4), 5);
    $s = flush($b, $s);
    testing.assertEqual(outputSize($b, "j1"), 24);
    # Restart: the output is cut back to what the snapshot recorded, and the job
    # finishes from there.
    def r as state.State init recover($b, state.defaults(), piKinds(), 100);
    testing.assertEqual(outputSize($b, "j1"), 12);
    $r = state.register($r, "w", ["pi@1.0.0"], 1, 100);
    def guard as int init 0;
    while (not state.isIdle($r) and $guard < 50) {
        def id as string init state.pick($r, "n2", 0);
        if ($id == "") {
            $r = state.refill($r, 101);
        } else {
            $r = state.grant($r, $id, "n2", 0, 101);
            def out as kind.Output init kind.work($r.kinds["pi"], $r.tasks[$id].payload);
            $r = state.complete($r, $id, "n2", $out.result, $out.units, 2000, 2101);
        }
        $r = flush($b, $r);
        $guard = $guard + 1;
    }
    testing.assertEqual(readOutput($b, "j1"), pi.hexDigits(0, 36));
}

func checkSecondWriterIsRefused(b as Backend) {
    match ($b) {
        when Flat(f) {
            def other as Backend init flat($f.dir);
            $b = save($b, state.snapshot(piState(6)), 1);
            def caught as string init "";
            try {
                save($other, state.snapshot(piState(6)), 2);
            } catch (e) {
                $caught = $e.kind;
            }
            testing.assertEqual($caught, "store");
        }
        when Redis(r) {
        }
    }
}

# --- tests ----------------------------------------------------------------------

func testFirstStartFindsNothing() {
    eachBackend(checkFirstStartFindsNothing);
}

func testSnapshotRoundTrip() {
    eachBackend(checkSnapshotRoundTrip);
}

func testOutputAppendAndTruncate() {
    eachBackend(checkOutputAppendAndTruncate);
}

func testResults() {
    eachBackend(checkResults);
}

func testJobIdsCannotEscape() {
    eachBackend(checkJobIdsCannotEscape);
}

func testFlushWritesOutputAndResults() {
    eachBackend(checkFlushWritesOutputAndResults);
}

func testRecoveryAfterACrashMatchesAnUninterruptedRun() {
    eachBackend(checkRecoveryAfterACrashMatchesAnUninterruptedRun);
}

func testSecondWriterIsRefused() {
    eachBackend(checkSecondWriterIsRefused);
}

func testFlatLayout() {
    def dir as string init fs.makeTempDir("", "store-test-");
    defer fs.removeAll($dir);
    def b as Backend init flat($dir);
    testing.assertEqual(describe($b), "flat:" + $dir);
    testing.assertTrue(fs.isDir(path.join($dir, JOBS_DIR)));
    $b = save($b, state.snapshot(piState(6)), 1);
    testing.assertTrue(fs.isFile(path.join($dir, STATE_FILE)));
    appendOutput($b, "j1", "x");
    testing.assertTrue(fs.isFile(path.join($dir, JOBS_DIR, "j1", OUTPUT_FILE)));
    testing.assertEqual(inputDir($b, "j1"), path.join($dir, JOBS_DIR, "j1", INPUT_DIR));
    testing.assertTrue(fs.isDir(inputDir($b, "j1")));
}

func testFlatRejectsAStateFileThatIsNoSnapshot() {
    def dir as string init fs.makeTempDir("", "store-test-");
    defer fs.removeAll($dir);
    fs.writeString(path.join($dir, STATE_FILE), '{"format": 1}');
    def caught as string init "";
    try {
        load(flat($dir));
    } catch (e) {
        $caught = $e.kind;
    }
    testing.assertEqual($caught, "store");
}

func testFlatNeedsADirectory() {
    testing.assertThrowsArgs("flat", [""], "store");
    testing.assertThrowsArgs("flat", ["/proc/no-such-dir/x"], "store");
}

func testRedisIsDeclaredButNotImplemented() {
    def b as Backend init redis("localhost:6379");
    testing.assertEqual(describe($b), "redis:localhost:6379");
    def caught as string init "";
    try {
        load($b);
    } catch (e) {
        $caught = $e.message;
    }
    testing.assertEqual(
        $caught,
        "store: the redis backend (localhost:6379) is not implemented yet");
}

func testPacer() {
    def p as Pacer init pacer(500);
    testing.assertFalse(due($p, 10000));
    $p = touch($p);
    testing.assertTrue(due($p, 10000));
    $p = saved($p, 10000);
    testing.assertFalse(due($p, 10001));
    $p = touch($p);
    testing.assertFalse(due($p, 10499));
    testing.assertTrue(due($p, 10500));
    testing.assertThrowsArgs("pacer", [0], "store");
}

func testLostOutputFailsTheJobNotTheMaster() {
    def dir as string init fs.makeTempDir("", "store-test-");
    defer fs.removeAll($dir);
    def b as Backend init flat($dir);
    def s as state.State init step(step(piState(36), 1), 2);
    $s = flush($b, $s);
    $b = save($b, state.snapshot($s), 3);
    # The disk kept less than the snapshot says (power lost before the data).
    fs.writeString(path.join($dir, JOBS_DIR, "j1", OUTPUT_FILE), "243F");
    def r as state.State init recover($b, state.defaults(), piKinds(), 100);
    testing.assertEqual(statusOfJ1($r), "failed");
    testing.assertTrue(strings.contains($r.jobs["j1"].error, "output lost"));
    testing.assertEqual($r.jobs["j1"].outputBytes, 4);
    testing.assertTrue(state.isIdle($r));
}

func statusOfJ1(s as state.State) {
    if ($s.jobs["j1"].status == state.JobStatus.Failed) {
        return "failed";
    }
    return "other";
}

func testDirectoriesOfUnissuedIdsAreMovedAside() {
    def dir as string init fs.makeTempDir("", "store-test-");
    defer fs.removeAll($dir);
    def b as Backend init flat($dir);
    # An earlier life's j1 and j2; state.json is gone.
    appendOutput($b, "j1", "old output");
    writeResult($b, "j2", json.map({"old": 1}));
    def s as state.State init recover($b, state.defaults(), piKinds(), 77);
    testing.assertFalse(fs.exists(path.join($dir, JOBS_DIR, "j1")));
    testing.assertFalse(hasResult($b, "j2"));
    testing.assertEqual(
        fs.readString(path.join($dir, STALE_DIR, "77", "j1", OUTPUT_FILE)),
        "old output");
    # The new j1 starts empty.
    $s = state.register($s, "w", ["pi@1.0.0"], 1, 0);
    $s = state.submit($s, "pi", 0, json.map({"digits": 6}), 0);
    testing.assertEqual($s.jobOrder, ["j1"]);
    testing.assertEqual(outputSize($b, "j1"), 0);
    # A job the state knows stays where it is.
    appendOutput($b, "j1", "new");
    $s = state.markWritten($s, "j1", 3);
    $b = save($b, state.snapshot($s), 80);
    recover($b, state.defaults(), piKinds(), 90);
    testing.assertEqual(readOutput($b, "j1"), "new");
    testing.assertFalse(fs.exists(path.join($dir, STALE_DIR, "90")));
}
