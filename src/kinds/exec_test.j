# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.28.0
# pragma-jennifer-capability: exec
#
# White-box tests for kinds/exec.j with real scripts in a temporary exec directory.
# Run with:
#
#     jennifer test src/kinds/exec_test.j

use testing;
use lists;

# An exec directory holding the test scripts, set for this process.
func makeExecDir() {
    def dir as string init fs.makeTempDir("", "exec-test-");
    script($dir, "echo.sh", '#!/bin/sh\necho "task $1 of $2 $3 $4"\n');
    script($dir, "fail.sh", '#!/bin/sh\necho "broken input" >&2\nexit 3\n');
    script($dir, "slow.sh", '#!/bin/sh\nsleep 5\n');
    os.setEnv(EXEC_DIR_ENV, $dir);
    return $dir;
}

func script(dir as string, name as string, body as string) {
    def p as string init path.join($dir, $name);
    fs.writeString($p, strings.replace($body, '\n', "\n"));
    fs.chmod($p, 0o755);
}

func dropExecDir(dir as string) {
    os.unsetEnv(EXEC_DIR_ENV);
    fs.removeAll($dir);
}

func opts(text as string) {
    return json.decode($text);
}

func beginWith(text as string) {
    begin(opts($text));
}

func runTask(script as string, timeoutMs as int) {
    def p as json.Value init json.map({"index": 0, "count": 1, "timeoutMs": $timeoutMs});
    $p = json.set($p, "/script", $script);
    $p = json.set($p, "/args", json.list());
    work($p);
}

func testScriptNames() {
    testing.assertTrue(isScriptName("render.sh"));
    testing.assertTrue(isScriptName("job_2-b.py"));
    testing.assertFalse(isScriptName(""));
    testing.assertFalse(isScriptName("../x"));
    testing.assertFalse(isScriptName("/bin/sh"));
    testing.assertFalse(isScriptName("a/b"));
    testing.assertFalse(isScriptName(".hidden"));
    testing.assertFalse(isScriptName(".."));
    testing.assertFalse(isScriptName("a b"));
    testing.assertFalse(isScriptName("x;rm"));
}

func testRunsEachTaskWithItsIndexInOrder() {
    def dir as string init makeExecDir();
    defer dropExecDir($dir);
    def run as kind.LocalRun init kind.runLocal(
        define(),
        opts('{"script": "echo.sh", "tasks": "3", "args": "a  b"}'),
        0,
        0);
    testing.assertEqual($run.output, "task 0 of 3 a b\ntask 1 of 3 a b\ntask 2 of 3 a b\n");
    testing.assertEqual(json.asInt($run.result, "/tasks"), 3);
}

func testOutputGoesOutInTaskOrder() {
    def dir as string init makeExecDir();
    defer dropExecDir($dir);
    def b as kind.Begun init begin(opts('{"script": "echo.sh", "tasks": "4"}'));
    def results as list of json.Value;
    for (def p in plan(json.map(), $b.cursor, 0).payloads) {
        $results[] = work($p).result;
    }
    def acc as json.Value init $b.acc;
    def out as string init "";
    def i as int init 0;
    for (def r in lists.shuffle($results)) {
        def m as kind.Merged init merge($acc, $i, $r);
        $acc = $m.acc;
        $out = $out + $m.emit;
        $i = $i + 1;
    }
    testing.assertEqual($out, "task 0 of 4  \ntask 1 of 4  \ntask 2 of 4  \ntask 3 of 4  \n");
    testing.assertEqual(progress($acc), "4 of 4 runs");
}

func testFailureAndTimeout() {
    def dir as string init makeExecDir();
    defer dropExecDir($dir);
    def caught as string init "";
    try {
        runTask("fail.sh", 0);
    } catch (e) {
        $caught = $e.kind + ": " + $e.message;
    }
    testing.assertEqual($caught, "exec: exec: fail.sh exited with status 3: broken input");
    testing.assertThrowsArgs("runTask", ["slow.sh", 200], "timeout");
}

func testOnlyTheExecDirectory() {
    def dir as string init makeExecDir();
    defer dropExecDir($dir);
    testing.assertThrowsArgs("runTask", ["missing.sh", 0], "value");
    testing.assertThrowsArgs("runTask", ["../echo.sh", 0], "value");
    os.unsetEnv(EXEC_DIR_ENV);
    testing.assertThrowsArgs("runTask", ["echo.sh", 0], "value");
}

func testRejectsBadOptions() {
    testing.assertThrowsArgs("beginWith", ['{}'], "value");
    testing.assertThrowsArgs("beginWith", ['{"script": "/bin/sh"}'], "value");
    testing.assertThrowsArgs("beginWith", ['{"script": "a.sh", "tasks": "-1"}'], "value");
    testing.assertThrowsArgs("beginWith", ['{"script": "a.sh", "timeout": "999999"}'], "value");
}

func testEndless() {
    def b as kind.Begun init begin(opts('{"script": "a.sh", "tasks": "0"}'));
    def batch as kind.Batch init plan(json.map(), $b.cursor, 0);
    testing.assertFalse($batch.done);
    testing.assertEqual(json.asInt($batch.payloads[0], "/count"), 0);
    testing.assertEqual(progress($b.acc), "0 runs, endless");
}

func testDefinitionIsValid() {
    testing.assertEqual(kind.ref(kind.validate(define())), "exec@1.0.0");
}
