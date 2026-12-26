# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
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
    script($dir, "stubborn.sh", '#!/bin/sh\ntrap "" TERM\nsleep 30\n');
    script($dir, "orphan.sh", '#!/bin/sh\nsleep 30 &\necho $! > "$3"\nwait\n');
    script($dir, "env.sh", '#!/bin/sh\nenv | sort\npwd\n');
    def zeros as string init "head -c {MAX_OUTPUT} /dev/zero";
    def fewer as string init "head -c {MAX_OUTPUT - 1} /dev/zero";
    script($dir, "wide.sh", '#!/bin/sh\n' + $fewer + ' | tr "\\0" a\nprintf "\\303\\251\\n"\n');
    script($dir, "ctl.sh", '#!/bin/sh\n' + $zeros + ' | tr "\\0" "\\001"\n');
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
    runArgs($script, $timeoutMs, []);
}

func runArgs(script as string, timeoutMs as int, args as list of string) {
    def p as json.Value init json.map({"index": 0, "count": 1, "timeoutMs": $timeoutMs});
    $p = json.set($p, "/script", $script);
    $p = json.set($p, "/args", json.list($args));
    return kind.work(define(), $p).result;
}

func alive(pid as string) {
    return os.run(["kill", "-0", $pid]).exitCode == 0;
}

func kindBegin(text as string) {
    kind.begin(define(), opts($text));
}

func output(index as int, text as string) {
    def r as json.Value init json.map({"index": $index, "ms": 1});
    return json.set($r, "/stdout", $text);
}

# Results 1..n merged while task 0 never arrives.
func mergeAroundAGap(n as int) {
    def acc as json.Value init begin(opts('{"script": "a.sh", "tasks": "0"}')).acc;
    for (def i in 1..$n + 1) {
        $acc = merge($acc, $i, output($i, "x\n")).acc;
    }
    return $acc;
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

func testArgsSplitLikeAShell() {
    testing.assertEqual(parseArgs(""), []);
    testing.assertEqual(parseArgs("  a  b\tc\n"), ["a", "b", "c"]);
    testing.assertEqual(parseArgs("\"two words\" 'it is' x"), ["two words", "it is", "x"]);
    testing.assertEqual(parseArgs("a\\ b '' \"\""), ["a b", "", ""]);
    testing.assertEqual(
        parseArgs("\"say \\\"hi\\\" \\\\ \\n\" '\\x' \\\\"),
        ['say "hi" \ \n', '\x', '\']);
    testing.assertEqual(parseArgs('pre"mid dle"post'), ["premid dlepost"]);
    testing.assertEqual(parseArgs("ü'ñ ï'"), ["üñ ï"]);
}

func testArgsAreStrict() {
    testing.assertThrowsArgs("parseArgs", ['"open'], "value");
    testing.assertThrowsArgs("parseArgs", ["'open"], "value");
    testing.assertThrowsArgs("parseArgs", ['tail\'], "value");
    testing.assertThrowsArgs("parseArgs", [strings.replicate("a ", MAX_ARGS + 1)], "limit");
    testing.assertThrowsArgs("parseArgs", [strings.replicate("a", MAX_ARGS_BYTES + 1)], "limit");
    testing.assertEqual(len(parseArgs(strings.replicate("a ", MAX_ARGS))), MAX_ARGS);
    testing.assertThrowsArgs("beginWith", ['{"script": "a.sh", "args": 3}'], "value");
    testing.assertThrowsArgs("beginWith", ['{"script": "a.sh", "args": ["a", 1]}'], "value");
    testing.assertThrowsArgs("beginWith", ['{"script": "a.sh", "args": ["a\u0000"]}'], "value");
    def many as list of string;
    for (def i in 0..MAX_ARGS + 1) {
        $many[] = "x";
    }
    def spec as json.Value init json.set(json.map({"script": "a.sh"}), "/args", json.list($many));
    testing.assertThrowsArgs("begin", [$spec], "limit");
}

func testArgsMayHoldSpaces() {
    def dir as string init makeExecDir();
    defer dropExecDir($dir);
    def listed as kind.LocalRun init kind.runLocal(
        define(),
        opts('{"script": "echo.sh", "args": ["a  b", "c d"]}'),
        0,
        0);
    testing.assertEqual($listed.output, "task 0 of 1 a  b c d\n");
    def spec as json.Value init json.set(json.map({"script": "echo.sh"}), "/args", "'a  b' c\\ d");
    testing.assertEqual(kind.runLocal(define(), $spec, 0, 0).output, "task 0 of 1 a  b c d\n");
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

func testTimeoutKillsAProgramThatIgnoresTerm() {
    def dir as string init makeExecDir();
    defer dropExecDir($dir);
    def started as int init nowMs();
    testing.assertThrowsArgs("runTask", ["stubborn.sh", 200], "timeout");
    testing.assertTrue(nowMs() - $started < 200 + GRACE_MS + 3000);
}

func testTimeoutKillsTheProgramsChildren() {
    def dir as string init makeExecDir();
    defer dropExecDir($dir);
    def pidFile as string init path.join($dir, "child.pid");
    testing.assertThrowsArgs("runArgs", ["orphan.sh", 300, [$pidFile]], "timeout");
    def pid as string init strings.trim(fs.readString($pidFile));
    testing.assertFalse(alive($pid));
}

func testProgramsGetAMinimalEnvironmentInTheExecDirectory() {
    def dir as string init makeExecDir();
    defer dropExecDir($dir);
    os.setEnv("DISTRIBUTED_TOKEN", "s3cret");
    defer os.unsetEnv("DISTRIBUTED_TOKEN");
    def out as string init json.asString(runArgs("env.sh", 0, []), "/stdout");
    testing.assertFalse(strings.contains($out, "s3cret"));
    testing.assertFalse(strings.contains($out, EXEC_DIR_ENV));
    testing.assertTrue(strings.contains($out, "PATH="));
    def lines as list of string init strings.split(strings.trim($out), "\n");
    testing.assertEqual($lines[len($lines) - 1], fs.realpath($dir));
    for (def line in $lines[..len($lines) - 1]) {
        def name as string init $line[..strings.indexOf($line, "=")];
        # sh sets PWD, SHLVL and _ itself.
        testing.assertTrue(lists.contains(lists.concat(PASSED_ENV, ["PWD", "SHLVL", "_"]), $name));
    }
}

func testOutputIsCutOnACharacterBoundary() {
    def dir as string init makeExecDir();
    defer dropExecDir($dir);
    # MAX_OUTPUT - 1 bytes of "a", then a two-byte character across the cut.
    def out as string init json.asString(runArgs("wide.sh", 0, []), "/stdout");
    testing.assertEqual(encoding.lenBytes($out), MAX_OUTPUT - 1);
    # The last ERROR_TAIL bytes of stderr start inside a character: it is skipped.
    def stderr as bytes init encoding.encode("utf-8", "x" + strings.replicate("é", 300) + "z");
    testing.assertEqual(tail($stderr), strings.replicate("é", 199) + "z");
}

func testOutputThatEncodesPastAFrameIsALimit() {
    def dir as string init makeExecDir();
    defer dropExecDir($dir);
    # 1 MiB of control characters: 6 MiB once JSON-escaped.
    testing.assertThrowsArgs("runTask", ["ctl.sh", 0], "limit");
}

func testWaitingResultsAreCapped() {
    def acc as json.Value init mergeAroundAGap(kind.MAX_PENDING);
    testing.assertEqual(json.length($acc, "/pending"), kind.MAX_PENDING);
    testing.assertThrowsArgs("mergeAroundAGap", [kind.MAX_PENDING + 1], "limit");
    def m as kind.Merged init merge($acc, 0, output(0, "x\n"));
    testing.assertEqual(len($m.emit), 2 * (kind.MAX_PENDING + 1));
    testing.assertEqual(json.asInt($m.acc, "/pendingBytes"), 0);
}

func testRefusesUnknownOptions() {
    testing.assertThrowsArgs("kindBegin", ['{"script": "a.sh", "task": "3"}'], "value");
}
