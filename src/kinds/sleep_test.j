# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
#
# White-box tests for kinds/sleep.j. Run with:
#
#     jennifer test src/kinds/sleep_test.j

use testing;

func opts(text as string) {
    return json.decode($text);
}

func beginWith(text as string) {
    begin(opts($text));
}

func nowMs() {
    return time.unixMilliseconds(time.now());
}

func testRunsTheTasksAskedFor() {
    def started as int init nowMs();
    def run as kind.LocalRun init kind.runLocal(define(), opts('{"ms": "20", "tasks": "5"}'), 0, 0);
    testing.assertTrue(nowMs() - $started >= 100);
    testing.assertEqual($run.tasks, 5);
    testing.assertEqual(json.asInt($run.result, "/tasks"), 5);
    testing.assertEqual(json.asInt($run.result, "/sleptMs"), 100);
}

func testSecondsAndDefaults() {
    def b as kind.Begun init begin(opts('{"seconds": "3"}'));
    testing.assertEqual(json.asInt($b.cursor, "/ms"), 3000);
    testing.assertEqual(json.asInt($b.cursor, "/tasks"), 10);
    testing.assertEqual(json.asInt(begin(json.map()).cursor, "/ms"), 1000);
}

func testBudgetDoesNotChangeTheTasks() {
    def b as kind.Begun init begin(opts('{"ms": 250, "tasks": 3}'));
    def batch as kind.Batch init plan(json.map(), $b.cursor, 999999);
    testing.assertEqual(len($batch.payloads), 3);
    testing.assertEqual(json.asInt($batch.payloads[2], "/ms"), 250);
    testing.assertTrue($batch.done);
}

func testEndlessNeverEndsPlanning() {
    def b as kind.Begun init begin(opts('{"ms": 0, "tasks": 0}'));
    def batch as kind.Batch init plan(json.map(), $b.cursor, 0);
    testing.assertEqual(len($batch.payloads), 8);
    testing.assertFalse($batch.done);
    testing.assertEqual(progress($b.acc), "0 tasks, 0 s slept, endless");
}

func testProgress() {
    def m as kind.Merged init merge(
        begin(opts('{"ms": 1500, "tasks": 4}')).acc,
        0,
        json.map({"ms": 1500}));
    testing.assertEqual(progress($m.acc), "1 of 4 tasks, 1 s slept");
}

func testRejectsBadOptions() {
    testing.assertThrowsArgs("beginWith", ['{"seconds": "-1"}'], "value");
    testing.assertThrowsArgs("beginWith", ['{"seconds": "3601"}'], "value");
    testing.assertThrowsArgs("beginWith", ['{"tasks": "-2"}'], "value");
    testing.assertThrowsArgs("beginWith", ['{"ms": "soon"}'], "value");
}

func testDefinitionIsValid() {
    testing.assertEqual(kind.ref(kind.validate(define())), "sleep@1.0.0");
}

func testRefusesContradictoryAndUnknownOptions() {
    testing.assertThrowsArgs("beginWith", ['{"seconds": "2", "ms": "5"}'], "value");
    testing.assertThrowsArgs("kindBegin", ['{"secs": "2"}'], "value");
}

func testHugeSecondsIsAValueError() {
    testing.assertThrowsArgs("beginWith", ['{"seconds": "999999999999999999"}'], "value");
}

func kindBegin(text as string) {
    kind.begin(define(), opts($text));
}
