# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
#
# White-box tests for kind.j: names, references, validation, the registry, the
# checked calls and the local runner. The kinds under test are defined here:
#
#   sum    adds the integers 1..n; a task is a range, `units` numbers wide (default 10);
#          the output streams each range's sum as "index:sum\n"
#   bad    returns shapes the wrappers must refuse
#
# Run with:
#
#     jennifer test src/kind_test.j

use testing;
use json;
use math;
use strings;

# --- the sum kind ---------------------------------------------------------------

func sumBegin(spec as json.Value) {
    return Begun{acc: json.map({"total": 0, "tasks": 0}), cursor: json.map({"next": 1})};
}

func sumPlan(spec as json.Value, cursor as json.Value, units as int) {
    def n as int init json.asInt($spec, "/n");
    def width as int init $units;
    if ($width == 0) {
        $width = 10;
    }
    def next as int init json.asInt($cursor, "/next");
    def payloads as list of json.Value;
    # Two tasks per call, so planning takes several calls.
    for (def i in 0..2) {
        if ($next <= $n) {
            def hi as int init math.min($next + $width - 1, $n);
            $payloads[] = json.map({"lo": $next, "hi": $hi});
            $next = $hi + 1;
        }
    }
    return Batch{payloads: $payloads, cursor: json.map({"next": $next}), done: $next > $n};
}

func sumWork(payload as json.Value) {
    def lo as int init json.asInt($payload, "/lo");
    def hi as int init json.asInt($payload, "/hi");
    def total as int init 0;
    for (def i in $lo..$hi + 1) {
        $total = $total + $i;
    }
    return Output{result: json.map({"sum": $total}), units: $hi - $lo + 1};
}

func sumMerge(acc as json.Value, index as int, result as json.Value) {
    def s as int init json.asInt($result, "/sum");
    def next as json.Value init json.map({
        "total": json.asInt($acc, "/total") + $s,
        "tasks": json.asInt($acc, "/tasks") + 1
    });
    return Merged{acc: $next, emit: "{$index}:{$s}\n"};
}

func sumFinish(acc as json.Value) {
    return json.get($acc, "/total");
}

func sumProgress(acc as json.Value) {
    def tasks as int init json.asInt($acc, "/tasks");
    return "{$tasks} tasks";
}

func sumKind() {
    return Kind{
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

func spec(n as int) {
    return json.map({"n": $n});
}

# --- a kind that misbehaves -----------------------------------------------------

func badPlanTooMany(spec as json.Value, cursor as json.Value, units as int) {
    def payloads as list of json.Value;
    for (def i in 0..MAX_BATCH + 1) {
        $payloads[] = json.map({"i": $i});
    }
    return Batch{payloads: $payloads, cursor: $cursor, done: true};
}

func badPlanStuck(spec as json.Value, cursor as json.Value, units as int) {
    def none as list of json.Value;
    return Batch{payloads: $none, cursor: $cursor, done: false};
}

func badWorkNegative(payload as json.Value) {
    return Output{result: $payload, units: -1};
}

func badWorkWrongType(payload as json.Value) {
    return "not an Output";
}

func withPlan(k as Kind, fn as func) {
    $k.plan = $fn;
    return $k;
}

func withWork(k as Kind, fn as func) {
    $k.work = $fn;
    return $k;
}

func planTooMany() {
    plan(withPlan(sumKind(), badPlanTooMany), spec(5), json.map(), 0);
}

func runStuck() {
    runLocal(withPlan(sumKind(), badPlanStuck), spec(5), 0, 0);
}

func workNegative() {
    work(withWork(sumKind(), badWorkNegative), json.map());
}

func workWrongType() {
    work(withWork(sumKind(), badWorkWrongType), json.map());
}

func planNegativeBudget() {
    plan(sumKind(), spec(5), json.map({"next": 1}), -1);
}

func validateWith(name as string, version as string) {
    def k as Kind init sumKind();
    $k.name = $name;
    $k.version = $version;
    validate($k);
}

func validateMissingFunction() {
    def k as Kind init sumKind();
    def none as func;
    $k.finish = $none;
    validate($k);
}

func registerTwice() {
    registry([sumKind(), sumKind()]);
}

# --- names and references -------------------------------------------------------

func testIsName() {
    testing.assertTrue(isName("pi"));
    testing.assertTrue(isName("wordcount2"));
    testing.assertFalse(isName(""));
    testing.assertFalse(isName("2pi"));
    testing.assertFalse(isName("Pi"));
    testing.assertFalse(isName("word-count"));
    testing.assertFalse(isName("word_count"));
    testing.assertTrue(isName("abcdefghijklmnopqrstuvwxyzabcdef"));
    testing.assertFalse(isName("abcdefghijklmnopqrstuvwxyzabcdefg"));
}

func testRefAndRefName() {
    testing.assertEqual(ref(sumKind()), "sum@1.0.0");
    testing.assertEqual(refName("sum@1.0.0"), "sum");
    testing.assertEqual(refName("pi@2.1.0-beta.1"), "pi");
}

func testRefNameRejectsMalformed() {
    testing.assertThrowsArgs("refName", ["sum"], "kind");
    testing.assertThrowsArgs("refName", ["@1.0.0"], "kind");
    testing.assertThrowsArgs("refName", ["sum@"], "kind");
    testing.assertThrowsArgs("refName", ["sum@one"], "kind");
    testing.assertThrowsArgs("refName", ["Sum@1.0.0"], "kind");
}

# --- validation and registry ----------------------------------------------------

func testValidateAcceptsTheSumKind() {
    testing.assertEqual(validate(sumKind()).name, "sum");
}

func testValidateRejectsBadNameOrVersion() {
    testing.assertThrowsArgs("validateWith", ["Sum", "1.0.0"], "kind");
    testing.assertThrowsArgs("validateWith", ["sum", "1.0"], "kind");
    testing.assertThrowsArgs("validateWith", ["sum", ""], "kind");
}

func testValidateRejectsMissingFunction() {
    testing.assertThrows("validateMissingFunction", "kind");
}

func testRegistryIndexesByName() {
    def r as map of string to Kind init registry([sumKind()]);
    testing.assertEqual(len($r), 1);
    testing.assertEqual($r["sum"].version, "1.0.0");
}

func testRegistryRejectsDuplicates() {
    testing.assertThrows("registerTwice", "kind");
}

# --- checked calls --------------------------------------------------------------

func testPlanIsLazyAndCursorDriven() {
    def k as Kind init sumKind();
    def b as Begun init begin($k, spec(45));
    def first as Batch init plan($k, spec(45), $b.cursor, 0);
    testing.assertEqual(len($first.payloads), 2);
    testing.assertFalse($first.done);
    testing.assertEqual(json.asInt($first.payloads[1], "/lo"), 11);
    def second as Batch init plan($k, spec(45), $first.cursor, 0);
    testing.assertEqual(json.asInt($second.payloads[0], "/lo"), 21);
    def third as Batch init plan($k, spec(45), $second.cursor, 0);
    testing.assertEqual(len($third.payloads), 1);
    testing.assertTrue($third.done);
}

func testPlanUsesTheUnitBudget() {
    def b as Batch init plan(sumKind(), spec(100), json.map({"next": 1}), 50);
    testing.assertEqual(json.asInt($b.payloads[0], "/hi"), 50);
}

func testPlanRefusesTooManyTasks() {
    testing.assertThrows("planTooMany", "limit");
}

func testPlanRefusesNegativeBudget() {
    testing.assertThrows("planNegativeBudget", "kind");
}

func testWorkReportsUnits() {
    def o as Output init work(sumKind(), json.map({"lo": 1, "hi": 4}));
    testing.assertEqual(json.asInt($o.result, "/sum"), 10);
    testing.assertEqual($o.units, 4);
}

func testWorkRefusesNegativeUnits() {
    testing.assertThrows("workNegative", "kind");
}

func testWorkRefusesWrongType() {
    testing.assertThrows("workWrongType", "runtime");
}

func testMergeEmitsText() {
    def m as Merged init merge(
        sumKind(),
        json.map({"total": 1, "tasks": 1}),
        3,
        json.map({"sum": 9}));
    testing.assertEqual(json.asInt($m.acc, "/total"), 10);
    testing.assertEqual($m.emit, "3:9\n");
    testing.assertEqual(progress(sumKind(), $m.acc), "2 tasks");
}

# --- the local runner -----------------------------------------------------------

func testRunLocalMatchesTheFormula() {
    def r as LocalRun init runLocal(sumKind(), spec(1000), 0, 0);
    testing.assertEqual(json.asInt($r.result), 500500);
    testing.assertEqual($r.tasks, 100);
    testing.assertTrue(strings.startsWith($r.output, "0:55\n1:155\n"));
}

func testRunLocalResultDoesNotDependOnTaskSize() {
    def a as LocalRun init runLocal(sumKind(), spec(997), 1, 0);
    def b as LocalRun init runLocal(sumKind(), spec(997), 333, 0);
    testing.assertEqual(json.asInt($a.result), json.asInt($b.result));
}

func testRunLocalStopsAtMaxTasks() {
    # Ten numbers per task, three tasks: 1..30.
    testing.assertEqual(json.asInt(runLocal(sumKind(), spec(1000), 0, 3).result), 465);
}

func testRunLocalEmptyJob() {
    testing.assertEqual(json.asInt(runLocal(sumKind(), spec(0), 0, 0).result), 0);
}

func testRunLocalRefusesAStuckPlan() {
    testing.assertThrows("runStuck", "kind");
}

# --- options --------------------------------------------------------------------

func intOption(text as string, name as string) {
    return optionInt(json.decode($text), $name, -7);
}

func stringOption(text as string, name as string) {
    return optionString(json.decode($text), $name, "dflt");
}

func testOptionIntAcceptsIntsAndDigitStrings() {
    testing.assertEqual(intOption('{"n": 12}', "n"), 12);
    testing.assertEqual(intOption('{"n": "12"}', "n"), 12);
    testing.assertEqual(intOption('{"n": "-3"}', "n"), -3);
    testing.assertEqual(intOption('{}', "n"), -7);
    testing.assertEqual(intOption('null', "n"), -7);
}

func testOptionIntRejectsOtherValues() {
    testing.assertThrowsArgs("intOption", ['{"n": "1e3"}', "n"], "value");
    testing.assertThrowsArgs("intOption", ['{"n": ""}', "n"], "value");
    testing.assertThrowsArgs("intOption", ['{"n": "-"}', "n"], "value");
    testing.assertThrowsArgs("intOption", ['{"n": 1.5}', "n"], "value");
    testing.assertThrowsArgs("intOption", ['{"n": "9999999999999999999"}', "n"], "value");
    testing.assertThrowsArgs("intOption", ['[1]', "n"], "value");
}

func testOptionString() {
    testing.assertEqual(stringOption('{"in": "a.txt"}', "in"), "a.txt");
    testing.assertEqual(stringOption('{}', "in"), "dflt");
    testing.assertThrowsArgs("stringOption", ['{"in": 3}', "in"], "value");
}

func testOptionNamesAreEscaped() {
    testing.assertEqual(pointerToken("a/b~c"), "a~1b~0c");
    testing.assertEqual(stringOption('{"a/b": "x"}', "a/b"), "x");
}

# --- declared options, uploads, sizes -------------------------------------------

func withFileOption() {
    def k as Kind init sumKind();
    $k.options = ["n", "input"];
    $k.files = ["input"];
    return $k;
}

func beginWithSpec(text as string) {
    begin(sumKind(), json.decode($text));
}

func validateWithOptions(options as list of string, files as list of string) {
    def k as Kind init sumKind();
    $k.options = $options;
    $k.files = $files;
    validate($k);
}

func filesCheck(text as string, uploaded as list of string) {
    checkFiles(withFileOption(), json.decode($text), $uploaded);
}

func bigWork(payload as json.Value) {
    # 700 000 control characters: 700 KB of text, 4.2 MB once JSON-escaped.
    def text as string init strings.replicate("\u0001", 700_000);
    return Output{result: json.set(json.map(), "/text", $text), units: 1};
}

func bigPlan(spec as json.Value, cursor as json.Value, units as int) {
    def p as json.Value init json.set(json.map(), "/text", strings.replicate("<", 700_000));
    return Batch{payloads: [$p], cursor: $cursor, done: true};
}

func workTooBig() {
    work(withWork(sumKind(), bigWork), json.map());
}

func planTooBig() {
    plan(withPlan(sumKind(), bigPlan), spec(1), json.map(), 0);
}

func testBeginRefusesUnknownOptions() {
    testing.assertEqual(json.asInt(begin(sumKind(), spec(3)).acc, "/total"), 0);
    begin(sumKind(), json.decode("null"));
    testing.assertThrowsArgs("beginWithSpec", ['{"n": 3, "digit": 100}'], "value");
    testing.assertThrowsArgs("beginWithSpec", ['[1]'], "value");
}

func testValidateChecksOptionNames() {
    validateWithOptions(["a", "b"], ["b"]);
    testing.assertThrowsArgs("validateWithOptions", [["a", "a"], []], "kind");
    testing.assertThrowsArgs("validateWithOptions", [[""], []], "kind");
    testing.assertThrowsArgs("validateWithOptions", [["a"], ["b"]], "kind");
}

func testFileOptionsMustBeUploaded() {
    filesCheck('{"n": 1}', ["input"]);
    filesCheck('{"n": 1}', []);
    # A path given as an option would be read from the master's disk.
    testing.assertThrowsArgs("filesCheck", ['{"input": "/etc/passwd"}', []], "value");
    # Only file options may be uploaded.
    testing.assertThrowsArgs("filesCheck", ['{}', ["n"]], "value");
}

func testOversizedPayloadsAndResultsThrowLimit() {
    testing.assertThrows("workTooBig", "limit");
    testing.assertThrows("planTooBig", "limit");
}
