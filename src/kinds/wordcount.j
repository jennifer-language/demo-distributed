# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.28.0

/**
 * The `wordcount` kind: word frequencies of a text, map-reduce style.
 *
 * The master reads the input file and cuts it into slices of whole lines; each task
 * counts the words of one slice; the counts are summed as results arrive, in any
 * order. The opposite of `pi`: little computing per byte, so the payload (the text)
 * is a real part of each task's cost, and slices that are too small make the
 * overhead visible.
 *
 * **Words.** The text is lowercased; a word is a run of letters (any script),
 * possibly joined by apostrophes inside it (`don't`, `o'er`, typographic `’` too).
 * Digits and punctuation separate words.
 *
 * **Options** (`distributed submit wordcount -o input=data/web.txt -o top=20`):
 *
 *     input  the text file, UTF-8, read by the master (required)
 *     top    how many of the most frequent words the result lists (default 50)
 *
 * Tasks are planned `units` bytes wide (the master measures how many make a task of
 * the target duration), extended to the end of the line; `DEFAULT_SLICE` before a
 * measurement. A slice is cut at most `MAX_SLICE / 2` wide, so its extension to the
 * line's end fits under `MAX_SLICE` for any line up to half of it; a slice that
 * finds no line end within `MAX_SLICE` is an error. The file must not change while
 * the job runs: planning checks its size each time.
 * @module wordcount
 * @author mplx <jennifer@mplx.dev>
 * @license LGPL-3.0-only
 */

use fs;
use json;
use math;
use maps;
use regex;
use binary;
use strings;
use encoding;

import "../kind.j" as kind;

/**
 * A word: letters, optionally joined by inner apostrophes (ASCII or U+2019).
 */
export def const WORD_PATTERN as string init '\p{L}+(?:[\x{27}\x{2019}]\p{L}+)*';

/**
 * Bytes per task before the master has measured anything.
 */
export def const DEFAULT_SLICE as int init 65_536;

/**
 * The widest slice, in bytes, its line ending included. Slices are cut at most half
 * as wide, so a line up to half of this always fits.
 */
export def const MAX_SLICE as int init 1_048_576;

/**
 * The default length of the result's list of most frequent words.
 */
export def const DEFAULT_TOP as int init 50;

# Pending results gathered before they are folded into the totals.
def const FOLD_AT as int init 8;

# The most tasks one plan call hands out.
def const BATCH as int init 4;

/**
 * One word and how often it occurs.
 * @field word {string} the word, lowercase
 * @field count {int} its occurrences
 */
export def struct WordCount {
    word as string,
    count as int
};

/**
 * The kind, for registering.
 * @return {kind.Kind} the `wordcount` kind
 */
export func define() {
    return kind.Kind{
        name: "wordcount",
        version: "1.0.0",
        begin: begin,
        plan: plan,
        work: work,
        merge: merge,
        finish: finish,
        progress: progress
    };
}

/**
 * The word counts of a text.
 * @param text {string} the text
 * @return {map of string to int} occurrences per lowercase word, in first-seen order
 */
export func countWords(text as string) {
    def counts as map of string to int;
    for (def m in regex.findAll(WORD_PATTERN, strings.lower($text))) {
        if (maps.has($counts, $m.text)) {
            $counts[$m.text] = $counts[$m.text] + 1;
        } else {
            $counts[$m.text] = 1;
        }
    }
    return $counts;
}

/**
 * The most frequent words: by count, most first, ties in alphabetical order.
 * @param counts {map of string to int} occurrences per word
 * @param n {int} how many to return at most
 * @return {list of WordCount} the top `n`
 */
export func top(counts as map of string to int, n as int) {
    # One pass, keeping only the best n: a full sort of every word (tens of
    # thousands) to read off a few dozen costs far more.
    def best as list of WordCount;
    if ($n <= 0) {
        return $best;
    }
    for (def w in $counts) {
        def wc as WordCount init WordCount{word: $w, count: $counts[$w]};
        if (len($best) < $n or ahead($wc, $best[len($best) - 1])) {
            $best = ranked($best, $wc, $n);
        }
    }
    return $best;
}

# --- the kind's functions -------------------------------------------------------

func begin(spec as json.Value) {
    def input as string init kind.optionString($spec, "input", "");
    if ($input == "") {
        throw Error{kind: "value", message: "wordcount: option input (the text file) is required"};
    }
    def topN as int init kind.optionInt($spec, "top", DEFAULT_TOP);
    if ($topN < 0) {
        throw Error{kind: "value", message: "wordcount: option top must not be negative"};
    }
    if (not fs.exists($input)) {
        throw Error{kind: "value", message: "wordcount: input " + $input + " does not exist"};
    }
    def size as int init fs.stat($input).size;
    if ($size < 0) {
        throw Error{kind: "value", message: "wordcount: input " + $input + " is a directory"};
    }
    def acc as json.Value init json.map({
        "size": $size,
        "top": $topN,
        "bytes": 0,
        "lines": 0,
        "words": 0
    });
    $acc = writeCounts($acc, {});
    $acc = json.set($acc, "/pending", json.list());
    def cursor as json.Value init json.map({"offset": 0, "size": $size});
    $cursor = json.set($cursor, "/input", $input);
    return kind.Begun{acc: $acc, cursor: $cursor};
}

func plan(spec as json.Value, cursor as json.Value, units as int) {
    def input as string init json.asString($cursor, "/input");
    def size as int init json.asInt($cursor, "/size");
    def offset as int init json.asInt($cursor, "/offset");
    def payloads as list of json.Value;
    if ($offset < $size) {
        def data as bytes init fs.readBytes($input);
        if (len($data) != $size) {
            throw Error{
                kind: "value",
                message: "wordcount: input " + $input + " changed while the job ran"
            };
        }
        def width as int init DEFAULT_SLICE;
        if ($units > 0) {
            $width = math.min(MAX_SLICE // 2, $units);
        }
        def newline as bytes init encoding.encode("utf-8", "\n");
        while (len($payloads) < BATCH and $offset < $size) {
            def end as int init sliceEnd($data, $newline, $offset, $width);
            def p as json.Value init json.map();
            $p = json.set($p, "/text", encoding.decode("utf-8", $data[$offset..$end]));
            $payloads[] = $p;
            $offset = $end;
        }
    }
    def next as json.Value init json.map({"offset": $offset, "size": $size});
    $next = json.set($next, "/input", $input);
    return kind.Batch{payloads: $payloads, cursor: $next, done: $offset >= $size};
}

func work(payload as json.Value) {
    def text as string init json.asString($payload, "/text");
    def counts as map of string to int init countWords($text);
    def words as int init 0;
    for (def w in $counts) {
        $words = $words + $counts[$w];
    }
    def bytesIn as int init encoding.lenBytes($text);
    def r as json.Value init json.map({
        "bytes": $bytesIn,
        "lines": strings.count($text, "\n"),
        "words": $words
    });
    $r = writeCounts($r, $counts);
    return kind.Output{result: $r, units: $bytesIn};
}

# A merge adds up the counters and puts the result's word counts aside in `pending`
# (appending to a document is cheap); the pending counts are folded into the totals
# once FOLD_AT have gathered, and by `finish`. Folding rebuilds the word map, so
# doing it every FOLD_AT merges instead of every merge divides that cost by it.
func merge(acc as json.Value, index as int, result as json.Value) {
    def next as json.Value init json.set(
        $acc,
        "/bytes",
        json.asInt($acc, "/bytes") + json.asInt($result, "/bytes"));
    $next = json.set($next, "/lines", json.asInt($acc, "/lines") + json.asInt($result, "/lines"));
    $next = json.set($next, "/words", json.asInt($acc, "/words") + json.asInt($result, "/words"));
    def part as json.Value init json.set(json.map(), "/vocab", json.get($result, "/vocab"));
    $part = json.set($part, "/freq", json.get($result, "/freq"));
    $next = json.append($next, "/pending", $part);
    if (json.length($next, "/pending") >= FOLD_AT) {
        $next = fold($next);
    }
    return kind.Merged{acc: $next, emit: ""};
}

# The accumulator with its pending word counts added into the totals.
func fold(acc as json.Value) {
    def counts as map of string to int init readCounts($acc);
    for (def i in 0..json.length($acc, "/pending")) {
        def vocab as list of string init json.asStrings($acc, "/pending/{$i}/vocab");
        def freq as list of int init json.asInts($acc, "/pending/{$i}/freq");
        for (def j in 0..len($vocab)) {
            def w as string init $vocab[$j];
            if (maps.has($counts, $w)) {
                $counts[$w] = $counts[$w] + $freq[$j];
            } else {
                $counts[$w] = $freq[$j];
            }
        }
    }
    def out as json.Value init writeCounts($acc, $counts);
    $out = json.set($out, "/pending", json.list());
    return $out;
}

func finish(acc as json.Value) {
    def counts as map of string to int init readCounts(fold($acc));
    def ranked as list of json.Value;
    for (def wc in top($counts, json.asInt($acc, "/top"))) {
        def e as json.Value init json.set(json.map(), "/word", $wc.word);
        $e = json.set($e, "/count", $wc.count);
        $ranked[] = $e;
    }
    def r as json.Value init json.map({
        "bytes": json.asInt($acc, "/bytes"),
        "lines": json.asInt($acc, "/lines"),
        "words": json.asInt($acc, "/words"),
        "distinct": len($counts)
    });
    $r = json.set($r, "/top", json.list($ranked));
    return $r;
}

func progress(acc as json.Value) {
    def size as int init json.asInt($acc, "/size");
    def done as int init json.asInt($acc, "/bytes");
    def words as int init json.asInt($acc, "/words");
    def pct as int init 100;
    if ($size > 0) {
        $pct = $done * 100 // $size;
    }
    return "{$pct}% of {$size} bytes, {$words} words";
}

# --- helpers --------------------------------------------------------------------

# Where a slice starting at `offset` ends: `width` bytes on, then on to just past the
# end of that line, or the end of the data.
func sliceEnd(data as bytes, newline as bytes, offset as int, width as int) {
    def size as int init len($data);
    def end as int init $offset + $width;
    if ($end >= $size) {
        return $size;
    }
    def limit as int init math.min($size, $offset + MAX_SLICE);
    def nl as int init binary.indexOf($data, $newline, $end - 1, $limit);
    if ($nl >= 0) {
        return $nl + 1;
    }
    if ($limit == $size) {
        return $size;
    }
    throw Error{
        kind: "value",
        message: "wordcount: no line end within {MAX_SLICE} bytes of byte {$offset}"
    };
}

# Counts travel and rest as two parallel lists, `vocab` (the words) and `freq` (their
# counts): each reads back in one native call, where an object keyed by word would
# cost a pointer lookup per word on every merge.
func readCounts(doc as json.Value) {
    def vocab as list of string init json.asStrings($doc, "/vocab");
    def freq as list of int init json.asInts($doc, "/freq");
    def counts as map of string to int;
    for (def i in 0..len($vocab)) {
        $counts[$vocab[$i]] = $freq[$i];
    }
    return $counts;
}

func writeCounts(doc as json.Value, counts as map of string to int) {
    def out as json.Value init json.set($doc, "/vocab", json.list(maps.keys($counts)));
    $out = json.set($out, "/freq", json.list(maps.values($counts)));
    return $out;
}

# Whether `a` ranks before `b`: more occurrences, then alphabetical.
func ahead(a as WordCount, b as WordCount) {
    if ($a.count != $b.count) {
        return $a.count > $b.count;
    }
    return $a.word < $b.word;
}

# `best` (ranked, at most n long) with `wc` put in its place, cut back to n.
func ranked(best as list of WordCount, wc as WordCount, n as int) {
    def out as list of WordCount;
    def placed as bool init false;
    for (def x in $best) {
        if (not $placed and ahead($wc, $x)) {
            $out[] = $wc;
            $placed = true;
        }
        $out[] = $x;
    }
    if (not $placed) {
        $out[] = $wc;
    }
    return $out[..math.min($n, len($out))];
}
