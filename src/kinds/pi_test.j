# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
#
# White-box tests for kinds/pi.j. The reference digits in testdata/ were computed
# exactly, with integer arithmetic (Machin's formula), independently of BBP:
#
#     testdata/pi-hex-0-1024.txt       positions 0 .. 1023
#     testdata/pi-hex-20000-20048.txt  positions 20000 .. 20047
#
# Run from the repository root (the fixtures are read relative to it):
#
#     jennifer test src/kinds/pi_test.j

use testing;
use fs;
use lists;

def const FIXTURE_DIR as string init "src/kinds/testdata/";

# --- helpers --------------------------------------------------------------------

func reference(name as string) {
    return strings.trim(fs.readString(FIXTURE_DIR + $name));
}

func opts(text as string) {
    return json.decode($text);
}

func digitsAt(position as int, count as int) {
    return hexDigits($position, $count);
}

func beginWith(text as string) {
    begin(opts($text));
}

func widthFor(units as int) {
    def b as kind.Batch init plan(json.map(), json.map({"next": 0, "end": MAX_POSITION}), $units);
    return json.asInt($b.payloads[0], "/count");
}

func block(start as int, hex as string) {
    def r as json.Value init json.map({"start": $start});
    $r = json.set($r, "/hex", $hex);
    return $r;
}

# --- digits ---------------------------------------------------------------------

func testLeadingDigitsMatchTheReference() {
    testing.assertEqual(hexDigits(0, 512), reference("pi-hex-0-1024.txt")[..512]);
}

func testDigitsAnywhereMatchTheReference() {
    testing.assertEqual(hexDigits(1000, 24), reference("pi-hex-0-1024.txt")[1000..1024]);
    testing.assertEqual(hexDigits(20000, 6), reference("pi-hex-20000-20048.txt")[..6]);
}

func testBlocksDoNotDependOnAlignment() {
    # Evaluations start wherever the block starts; any split gives the same digits.
    testing.assertEqual(hexDigits(7, 5) + hexDigits(12, 13), hexDigits(7, 18));
}

func testDigitsRejectBadRanges() {
    testing.assertThrowsArgs("digitsAt", [-1, 5], "value");
    testing.assertThrowsArgs("digitsAt", [0, 0], "value");
    testing.assertThrowsArgs("digitsAt", [MAX_POSITION - 3, 4], "limit");
}

func testPowMod16() {
    testing.assertEqual(powMod16(0, 7), 1);
    testing.assertEqual(powMod16(5, 1), 0);
    testing.assertEqual(powMod16(3, 1000), 96);
    testing.assertEqual(powMod16(10, 9), 7);
    # Near the largest modulus the kind uses: (m - 1)^2 must still fit in 64 bits.
    def m as int init 8 * MAX_POSITION + 6;
    testing.assertEqual(powMod16(1, $m), 16);
    testing.assertTrue(powMod16(MAX_POSITION, $m) < $m);
}

# --- options and planning -------------------------------------------------------

func testBeginRejectsBadOptions() {
    testing.assertThrowsArgs("beginWith", ['{"start": -1}'], "value");
    testing.assertThrowsArgs("beginWith", ['{"digits": "-5"}'], "value");
    testing.assertThrowsArgs("beginWith", ['{"start": "9999999", "digits": "2"}'], "value");
    testing.assertThrowsArgs("beginWith", ['{"start": 10000000}'], "value");
    testing.assertThrowsArgs("beginWith", ['{"digits": "many"}'], "value");
}

func testTaskWidthFollowsTheCost() {
    testing.assertEqual(widthFor(0), DEFAULT_TASK_DIGITS);
    # From position 0 evaluations cost 1, 7, 13, ...: a budget of 1 buys one, of 8
    # two, of 20 still two.
    testing.assertEqual(widthFor(1), 6);
    testing.assertEqual(widthFor(8), 12);
    testing.assertEqual(widthFor(20), 12);
    testing.assertEqual(widthFor(math.MAX_INT // 2), MAX_TASK_DIGITS);
}

func testTheSameBudgetBuysFewerDigitsFurtherOut() {
    def far as kind.Batch init plan(
        json.map(),
        json.map({"next": 60000, "end": MAX_POSITION}),
        120008);
    testing.assertEqual(json.asInt($far.payloads[0], "/count"), 12);
    testing.assertEqual(cost(60000, 12), 60001 + 60007);
}

func testWorkReportsTheCost() {
    def o as kind.Output init work(json.map({"start": 0, "count": 12}));
    testing.assertEqual($o.units, 8);
}

func testFiniteJobPlansExactlyItsDigits() {
    def b as kind.Begun init begin(opts('{"start": "10", "digits": "100"}'));
    def batch as kind.Batch init plan(json.map(), $b.cursor, 0);
    testing.assertEqual(len($batch.payloads), 3);
    testing.assertEqual(json.asInt($batch.payloads[2], "/start"), 106);
    testing.assertEqual(json.asInt($batch.payloads[2], "/count"), 4);
    testing.assertTrue($batch.done);
}

func testEndlessJobStopsAtTheLimit() {
    def cursor as json.Value init json.map({"next": MAX_POSITION - 10, "end": MAX_POSITION});
    def batch as kind.Batch init plan(json.map(), $cursor, 0);
    testing.assertEqual(len($batch.payloads), 1);
    testing.assertEqual(json.asInt($batch.payloads[0], "/count"), 10);
    testing.assertTrue($batch.done);
}

# --- merging --------------------------------------------------------------------

func testMergeEmitsOnlyContiguousDigits() {
    def acc as json.Value init begin(opts('{"start": 4, "digits": 12}')).acc;
    def m as kind.Merged init merge($acc, 1, block(8, "CDEF"));
    testing.assertEqual($m.emit, "");
    testing.assertEqual(progress($m.acc), "0 hex digits from position 4, 1 blocks waiting");
    $m = merge($m.acc, 0, block(4, "89AB"));
    testing.assertEqual($m.emit, "89ABCDEF");
    $m = merge($m.acc, 2, block(12, "0123"));
    testing.assertEqual($m.emit, "0123");
    def r as json.Value init finish($m.acc);
    testing.assertEqual(json.asInt($r, "/start"), 4);
    testing.assertEqual(json.asInt($r, "/digits"), 12);
    testing.assertEqual(json.asString($r, "/head"), "89ABCDEF0123");
}

func testMergeOrderDoesNotMatter() {
    math.randSeed(3);
    def blocks as list of json.Value;
    def expected as string init "";
    for (def i in 0..20) {
        def hex as string init "{$i}ABC";
        $blocks[] = block(100 + len($expected), $hex);
        $expected = $expected + $hex;
    }
    def acc as json.Value init begin(opts('{"start": 100}')).acc;
    def out as string init "";
    def i as int init 0;
    for (def b in lists.shuffle($blocks)) {
        def m as kind.Merged init merge($acc, $i, $b);
        $acc = $m.acc;
        $out = $out + $m.emit;
        $i = $i + 1;
    }
    testing.assertEqual($out, $expected);
    testing.assertEqual(json.asString(finish($acc), "/head"), $expected[..HEAD_DIGITS]);
}

# --- whole jobs -----------------------------------------------------------------

func testLocalRunWritesTheExpansion() {
    def run as kind.LocalRun init kind.runLocal(define(), opts('{"digits": "300"}'), 0, 0);
    testing.assertEqual($run.output, reference("pi-hex-0-1024.txt")[..300]);
    testing.assertEqual($run.tasks, 7);
    testing.assertEqual(json.asInt($run.result, "/digits"), 300);
}

func testLocalRunFromAnOffset() {
    def run as kind.LocalRun init kind.runLocal(
        define(),
        opts('{"start": "700", "digits": "60"}'),
        18,
        0);
    testing.assertEqual($run.output, reference("pi-hex-0-1024.txt")[700..760]);
    # A budget of 18 units buys one evaluation per task out here: ten tasks.
    testing.assertEqual($run.tasks, 10);
}

func testEndlessLocalRunNeedsMaxTasks() {
    def run as kind.LocalRun init kind.runLocal(define(), opts('{}'), 0, 3);
    testing.assertEqual($run.output, reference("pi-hex-0-1024.txt")[..3 * DEFAULT_TASK_DIGITS]);
}

func testDefinitionIsValid() {
    testing.assertEqual(kind.ref(kind.validate(define())), "pi@1.0.0");
}

# Blocks after a gap at position 0 that never fills: the job fails once more than
# kind.MAX_PENDING wait.
func mergeAroundAGap(blocks as int) {
    def acc as json.Value init begin(opts('{"start": 0}')).acc;
    for (def i in 1..$blocks + 1) {
        $acc = merge($acc, $i, block($i * 6, "ABCDEF")).acc;
    }
    return $acc;
}

func testWaitingBlocksAreCapped() {
    def acc as json.Value init mergeAroundAGap(kind.MAX_PENDING);
    testing.assertEqual(
        progress($acc),
        "0 hex digits from position 0, {kind.MAX_PENDING} blocks waiting");
    testing.assertThrowsArgs("mergeAroundAGap", [kind.MAX_PENDING + 1], "limit");
    # Filling the gap releases them all.
    def m as kind.Merged init merge($acc, 0, block(0, "012345"));
    testing.assertEqual(len($m.emit), 6 * (kind.MAX_PENDING + 1));
    testing.assertEqual(json.length($m.acc, "/pending"), 0);
    testing.assertEqual(json.asInt($m.acc, "/pendingBytes"), 0);
}

func testRefusesUnknownOptions() {
    testing.assertThrowsArgs("kindBegin", ['{"digit": "100"}'], "value");
}

func kindBegin(text as string) {
    kind.begin(define(), opts($text));
}
