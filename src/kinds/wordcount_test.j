# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
#
# White-box tests for kinds/wordcount.j: tokenising, slicing at line ends, merging in
# any order, and whole jobs that must not depend on how the text was cut. Inputs are
# written to temporary files. Run with:
#
#     jennifer test src/kinds/wordcount_test.j

use testing;
use lists;
use time;

# --- helpers --------------------------------------------------------------------

func textFile(text as string) {
    def p as string init fs.makeTempFile("", "wordcount-", ".txt");
    fs.writeString($p, $text);
    return $p;
}

func specFor(file as string) {
    def s as json.Value init json.map();
    $s = json.set($s, "/input", $file);
    return $s;
}

func beginWith(text as string) {
    begin(json.decode($text));
}

func payloadText(p as json.Value) {
    return json.asString($p, "/text");
}

# Every slice of a whole plan, at a fixed width.
func slices(file as string, units as int) {
    def b as kind.Begun init begin(specFor($file));
    def cursor as json.Value init $b.cursor;
    def out as list of string;
    def done as bool init false;
    while (not $done) {
        def batch as kind.Batch init plan(json.map(), $cursor, $units);
        for (def p in $batch.payloads) {
            $out[] = payloadText($p);
        }
        $cursor = $batch.cursor;
        $done = $batch.done;
    }
    return $out;
}

func sample() {
    def lines as list of string;
    for (def i in 0..300) {
        $lines[] = "In the beginning {$i}, God's word - and THE word; don’t panic.";
        $lines[] = "Ἐν ἀρχῇ ἦν ὁ λόγος, the end.";
    }
    return strings.join($lines, "\n") + "\n";
}

func longLine() {
    def p as string init textFile(strings.replicate("a", MAX_SLICE + 10) + "\nshort\n");
    defer fs.remove($p);
    slices($p, 100);
}

# --- words ----------------------------------------------------------------------

func testCountWordsLowercasesAndSplits() {
    def c as map of string to int init countWords("The cat, the HAT; the-end 42 Cat.");
    testing.assertEqual($c, {"the": 3, "cat": 2, "hat": 1, "end": 1});
}

func testApostrophesInsideWordsAreKept() {
    def c as map of string to int init countWords("Don't 'quote' o’er rock'n'roll's");
    testing.assertEqual($c, {"don't": 1, "quote": 1, "o’er": 1, "rock'n'roll's": 1});
}

func testLettersOfAnyScript() {
    def c as map of string to int init countWords("Ἐν ἀρχῇ ἦν ὁ λόγος. Über Öl! naïve");
    testing.assertEqual(maps.keys($c), ["ἐν", "ἀρχῇ", "ἦν", "ὁ", "λόγος", "über", "öl", "naïve"]);
}

func testTopOrdersByCountThenWord() {
    def t as list of WordCount init top({"b": 2, "a": 2, "c": 5, "d": 1}, 3);
    testing.assertEqual(
        $t,
        [
            WordCount{word: "c", count: 5},
            WordCount{word: "a", count: 2},
            WordCount{word: "b", count: 2}
        ]);
    testing.assertEqual(len(top({"x": 1}, 10)), 1);
}

# --- planning -------------------------------------------------------------------

func testSlicesEndAtLineEndsAndCoverTheText() {
    def text as string init sample();
    def p as string init textFile($text);
    defer fs.remove($p);
    def parts as list of string init slices($p, 100);
    testing.assertTrue(len($parts) > 10);
    for (def part in $parts) {
        testing.assertTrue(strings.endsWith($part, "\n"));
    }
    testing.assertEqual(strings.join($parts, ""), $text);
}

func testLastSliceWithoutNewline() {
    def p as string init textFile("one two\nthree");
    defer fs.remove($p);
    testing.assertEqual(slices($p, 3), ["one two\n", "three"]);
}

func testEmptyInputPlansNothing() {
    def p as string init textFile("");
    defer fs.remove($p);
    testing.assertEqual(len(slices($p, 0)), 0);
}

func testOverlongLineIsRefused() {
    testing.assertThrows("longLine", "value");
}

func testChangedInputIsRefused() {
    def p as string init textFile("alpha beta\ngamma\n");
    defer fs.remove($p);
    def b as kind.Begun init begin(specFor($p));
    fs.appendString($p, "delta\n");
    def caught as string init "";
    try {
        plan(json.map(), $b.cursor, 0);
    } catch (e) {
        $caught = $e.kind;
    }
    testing.assertEqual($caught, "value");
}

# Rewritten in place with the same size: the modification time tells.
func testSameSizeRewriteIsRefused() {
    def p as string init textFile("alpha beta\ngamma\n");
    defer fs.remove($p);
    def b as kind.Begun init begin(specFor($p));
    time.sleep(time.fromMilliseconds(20));
    fs.writeString($p, "ALPHA BETA\nGAMMA\n");
    def caught as string init "";
    try {
        plan(json.map(), $b.cursor, 0);
    } catch (e) {
        $caught = $e.kind;
    }
    testing.assertEqual($caught, "value");
}

# Planning resumes from the cursor's offset deep in a file of several MiB, and the
# slices still cover the text exactly, whole lines and whole characters.
func testSlicesDeepInTheFile() {
    def lines as list of string;
    def line as string init "Ἐν ἀρχῇ ἦν ὁ λόγος, and the word was text; ";
    for (def i in 0..(12 * MAX_SLICE // encoding.lenBytes($line) + 50)) {
        $lines[] = $line + "{$i}";
    }
    def text as string init strings.join($lines, "\n") + "\n";
    def p as string init textFile($text);
    defer fs.remove($p);
    def parts as list of string init slices($p, 300_000);
    testing.assertTrue(len($parts) > 40);
    for (def part in $parts) {
        testing.assertTrue(strings.endsWith($part, "\n"));
    }
    testing.assertEqual(strings.join($parts, ""), $text);
}

func testBeginRejectsBadOptions() {
    testing.assertThrowsArgs("beginWith", ['{}'], "value");
    testing.assertThrowsArgs("beginWith", ['{"input": "/nonexistent/x.txt"}'], "value");
    testing.assertThrowsArgs("beginWith", ['{"input": "/tmp", "top": "3"}'], "value");
    testing.assertThrowsArgs("beginWith", ['{"input": "/tmp", "top": "-1"}'], "value");
}

# --- whole jobs -----------------------------------------------------------------

func testResultDoesNotDependOnSliceWidth() {
    def p as string init textFile(sample());
    defer fs.remove($p);
    def small as kind.LocalRun init kind.runLocal(define(), specFor($p), 50, 0);
    def large as kind.LocalRun init kind.runLocal(define(), specFor($p), 0, 0);
    testing.assertTrue($small.tasks > $large.tasks);
    testing.assertEqual(json.encode($small.result), json.encode($large.result));
    def r as json.Value init $large.result;
    testing.assertEqual(json.asInt($r, "/lines"), 600);
    testing.assertEqual(json.asInt($r, "/words"), 300 * 10 + 300 * 7);
    testing.assertEqual(json.asString($r, "/top/0/word"), "the");
    testing.assertEqual(json.asInt($r, "/top/0/count"), 300 * 3);
    testing.assertEqual(json.asInt($r, "/bytes"), encoding.lenBytes(sample()));
}

func testMergeOrderDoesNotMatter() {
    def p as string init textFile(sample());
    defer fs.remove($p);
    def b as kind.Begun init begin(specFor($p));
    def results as list of json.Value;
    for (def part in slices($p, 200)) {
        def payload as json.Value init json.map();
        $payload = json.set($payload, "/text", $part);
        $results[] = work($payload).result;
    }
    def acc as json.Value init $b.acc;
    def i as int init 0;
    for (def r in lists.shuffle($results)) {
        $acc = merge($acc, $i, $r).acc;
        $i = $i + 1;
    }
    def reference as kind.LocalRun init kind.runLocal(define(), specFor($p), 0, 0);
    testing.assertEqual(json.encode(finish($acc)), json.encode($reference.result));
    def size as int init encoding.lenBytes(sample());
    testing.assertEqual(progress($acc), "100% of {$size} bytes, 5100 words");
}

func testTopOption() {
    def p as string init textFile("b a a c c c\n");
    defer fs.remove($p);
    def s as json.Value init json.set(specFor($p), "/top", "2");
    def r as json.Value init kind.runLocal(define(), $s, 0, 0).result;
    testing.assertEqual(json.length($r, "/top"), 2);
    testing.assertEqual(json.asInt($r, "/distinct"), 3);
}

func testDefinitionIsValid() {
    testing.assertEqual(kind.ref(kind.validate(define())), "wordcount@1.0.0");
}

func testWideBudgetStillEndsSlicesAtLineEnds() {
    # A measured budget can exceed the widest slice; slices must still end at line
    # ends and stay under MAX_SLICE (a 1-byte search window once reported a
    # "line longer than" error here).
    def text as string init strings.replicate("a short line of text\n", 120000);
    def p as string init textFile($text);
    defer fs.remove($p);
    def parts as list of string init slices($p, MAX_SLICE * 4);
    testing.assertTrue(len($parts) >= 4);
    for (def part in $parts) {
        testing.assertTrue(strings.endsWith($part, "\n"));
        testing.assertTrue(encoding.lenBytes($part) <= MAX_SLICE);
    }
    testing.assertEqual(strings.join($parts, ""), $text);
}

func testPendingCountsFoldEveryFewMerges() {
    def p as string init textFile(sample());
    defer fs.remove($p);
    def b as kind.Begun init begin(specFor($p));
    def acc as json.Value init $b.acc;
    def i as int init 0;
    for (def part in slices($p, 300)) {
        def payload as json.Value init json.set(json.map(), "/text", $part);
        $acc = merge($acc, $i, work($payload).result).acc;
        $i = $i + 1;
        testing.assertTrue(json.length($acc, "/pending") < FOLD_AT);
    }
    testing.assertTrue($i > FOLD_AT);
    def reference as kind.LocalRun init kind.runLocal(define(), specFor($p), 0, 0);
    testing.assertEqual(json.encode(finish($acc)), json.encode($reference.result));
}

func testTopIsCapped() {
    def p as string init textFile("a b\n");
    defer fs.remove($p);
    def s as json.Value init json.set(specFor($p), "/top", MAX_TOP);
    testing.assertEqual(json.asInt(begin($s).acc, "/top"), MAX_TOP);
    testing.assertThrowsArgs("beginWith", ['{"input": "' + $p + '", "top": "10001"}'], "value");
}

func testTopOfManyWordsIsASort() {
    def counts as map of string to int;
    for (def i in 0..20000) {
        $counts["w{$i}"] = $i % 97;
    }
    def started as int init time.unixMilliseconds(time.now());
    def all as list of WordCount init top($counts, MAX_TOP);
    testing.assertTrue(time.unixMilliseconds(time.now()) - $started < 5000);
    testing.assertEqual(len($all), MAX_TOP);
    testing.assertEqual($all[0].count, 96);
    for (def i in 1..len($all)) {
        def a as WordCount init $all[$i - 1];
        def b as WordCount init $all[$i];
        testing.assertTrue($a.count > $b.count or ($a.count == $b.count and $a.word < $b.word));
    }
}

func testInputIsAFileOption() {
    def k as kind.Kind init define();
    testing.assertEqual($k.files, ["input"]);
    testing.assertThrowsArgs("checkUploads", ['{"input": "/etc/passwd"}'], "value");
}

func checkUploads(text as string) {
    kind.checkFiles(define(), json.decode($text), []);
}
