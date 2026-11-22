# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.28.0

/**
 * The `pi` kind: hexadecimal digits of pi, computed anywhere in the expansion.
 *
 * The Bailey-Borwein-Plouffe formula
 *
 *     pi = sum over k >= 0 of 16^-k * (4/(8k+1) - 2/(8k+4) - 1/(8k+5) - 1/(8k+6))
 *
 * gives the hexadecimal digits from any position `d` **without computing the ones
 * before it**: multiply by 16^d and keep the fractional part; the terms with
 * k <= d reduce to `(16^(d-k) mod (8k+j)) / (8k+j)` (exact integer arithmetic), the
 * rest form a tail that vanishes after a few terms. Every block of digits is
 * therefore an independent task with a tiny payload (`{start, count}`) and a cost
 * that grows with its position: steady load for the workers, almost no overhead.
 *
 * **Precision.** One evaluation yields `DIGITS_PER_EVAL` (6) reliable hex digits:
 * the sums run in 64-bit floats and their rounding error grows with the position,
 * to about 4e-9 at `MAX_POSITION` against the 6e-8 that six digits need. The modular
 * arithmetic stays exact in 64-bit integers far beyond that limit.
 *
 * **Options** (`distributed submit pi -o start=0 -o digits=1000`):
 *
 *     start   first position after the point, from 0 (default 0)
 *     digits  how many digits; 0 is endless, until MAX_POSITION (default 0)
 *
 * **Task size.** An evaluation at position `p` costs about `p + 1` series terms, so a
 * digit far out costs far more than one near the start. The work unit is therefore
 * that cost (`cost`), not the digit: the master measures units per millisecond and
 * asks for tasks of the target duration in units, which `plan` turns into whole
 * evaluations (`DEFAULT_TASK_DIGITS` before a measurement). Counted in digits, a few
 * cheap early tasks would make the master plan tasks that run for hours further out.
 *
 * Results arrive in any order; the accumulator holds blocks
 * that are ahead of the next expected position and emits the digits in order as soon
 * as they are contiguous, so the job's output file is the expansion itself.
 * @module pi
 * @author mplx <jennifer@mplx.dev>
 * @license LGPL-3.0-only
 */

use json;
use math;
use maps;
use strings;
use convert;

import "../kind.j" as kind;

/**
 * Reliable hex digits one BBP evaluation yields.
 */
export def const DIGITS_PER_EVAL as int init 6;

/**
 * The first position this kind will not compute: beyond it six digits are no longer
 * guaranteed.
 */
export def const MAX_POSITION as int init 10_000_000;

/**
 * Digits per task before the master has measured anything.
 */
export def const DEFAULT_TASK_DIGITS as int init 48;

/**
 * The widest task, in digits: a multiple of `DIGITS_PER_EVAL`, so rounding a width
 * up to whole evaluations never passes it.
 */
export def const MAX_TASK_DIGITS as int init 96_000;

/**
 * How many leading digits the result shows.
 */
export def const HEAD_DIGITS as int init 64;

def const HEX as string init "0123456789ABCDEF";

# The most tasks one plan call hands out.
def const BATCH as int init 4;

/**
 * The kind, for registering.
 * @return {kind.Kind} the `pi` kind
 */
export func define() {
    return kind.Kind{
        name: "pi",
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
 * `count` hexadecimal digits of pi starting at `position` after the point
 * (position 0 is the `2` of `3.243F6A88...`).
 * @param position {int} the first position, from 0
 * @param count {int} how many digits, at least 1
 * @return {string} the digits, uppercase
 * @throws {Error} kind "value" for a negative position or a count below 1; "limit"
 *     when the digits reach `MAX_POSITION`
 * @example
 * pi.hexDigits(0, 8)   # "243F6A88"
 */
export func hexDigits(position as int, count as int) {
    if ($position < 0 or $count < 1) {
        throw Error{kind: "value", message: "pi: position must be >= 0 and count >= 1"};
    }
    if ($position + $count > MAX_POSITION) {
        throw Error{
            kind: "limit",
            message: "pi: digits past position {MAX_POSITION} are not reliable"
        };
    }
    def parts as list of string;
    def p as int init $position;
    def end as int init $position + $count;
    while ($p < $end) {
        def n as int init math.min(DIGITS_PER_EVAL, $end - $p);
        $parts[] = digitsOf(fractionAt($p), $n);
        $p = $p + $n;
    }
    return strings.join($parts, "");
}

# --- the kind's functions -------------------------------------------------------

func begin(spec as json.Value) {
    def start as int init kind.optionInt($spec, "start", 0);
    def digits as int init kind.optionInt($spec, "digits", 0);
    if ($start < 0 or $digits < 0) {
        throw Error{kind: "value", message: "pi: start and digits must not be negative"};
    }
    if ($start + $digits > MAX_POSITION or $start >= MAX_POSITION) {
        throw Error{
            kind: "value",
            message: "pi: start + digits must not pass position {MAX_POSITION}"
        };
    }
    def end as int init MAX_POSITION;
    if ($digits > 0) {
        $end = $start + $digits;
    }
    return kind.Begun{
        acc: json.map({"start": $start}),
        cursor: json.map({"next": $start, "end": $end})
    };
}

func plan(spec as json.Value, cursor as json.Value, units as int) {
    def next as int init json.asInt($cursor, "/next");
    def end as int init json.asInt($cursor, "/end");
    def payloads as list of json.Value;
    while (len($payloads) < BATCH and $next < $end) {
        def count as int init math.min(taskDigits($next, $units), $end - $next);
        $payloads[] = json.map({"start": $next, "count": $count});
        $next = $next + $count;
    }
    return kind.Batch{
        payloads: $payloads,
        cursor: json.map({"next": $next, "end": $end}),
        done: $next >= $end
    };
}

/**
 * The work units of computing digits from `start` on, `count` of them: the sum of
 * `position + 1` over the evaluations, about what each costs (one term of each
 * series per position before it). What `work` reports and `plan` budgets in, so a
 * task's duration tracks its budget at any position.
 * @param start {int} the first position
 * @param count {int} how many digits
 * @return {int} the units
 */
export func cost(start as int, count as int) {
    def units as int init 0;
    def p as int init $start;
    while ($p < $start + $count) {
        $units = $units + $p + 1;
        $p = $p + DIGITS_PER_EVAL;
    }
    return $units;
}

# How many digits from `start` fit `units` work units: whole evaluations, at least
# one, at most MAX_TASK_DIGITS; DEFAULT_TASK_DIGITS without a budget.
func taskDigits(start as int, units as int) {
    if ($units <= 0) {
        return DEFAULT_TASK_DIGITS;
    }
    def digits as int init DIGITS_PER_EVAL;
    def spent as int init $start + 1;
    while ($digits < MAX_TASK_DIGITS and $spent + $start + $digits + 1 <= $units) {
        $spent = $spent + $start + $digits + 1;
        $digits = $digits + DIGITS_PER_EVAL;
    }
    return $digits;
}

func work(payload as json.Value) {
    def start as int init json.asInt($payload, "/start");
    def count as int init json.asInt($payload, "/count");
    def hex as string init hexDigits($start, $count);
    return kind.Output{
        result: json.map({"start": $start, "hex": $hex}),
        units: cost($start, $count)
    };
}

# The accumulator: the position after the last digit emitted, the job's first
# position, the leading digits for the result, and the blocks that arrived ahead of
# their turn, keyed by their start position.
func merge(acc as json.Value, index as int, result as json.Value) {
    def st as Acc init readAcc($acc);
    $st.pending[convert.toString(json.asInt($result, "/start"))] = json.asString($result, "/hex");
    def emitted as list of string;
    def key as string init convert.toString($st.next);
    while (maps.has($st.pending, $key)) {
        def hex as string init $st.pending[$key];
        $emitted[] = $hex;
        $st.pending = maps.without($st.pending, [$key]);
        $st.next = $st.next + len($hex);
        if (len($st.head) < HEAD_DIGITS) {
            $st.head = $st.head + $hex[..math.min(len($hex), HEAD_DIGITS - len($st.head))];
        }
        $key = convert.toString($st.next);
    }
    return kind.Merged{acc: writeAcc($st), emit: strings.join($emitted, "")};
}

func finish(acc as json.Value) {
    def st as Acc init readAcc($acc);
    def doc as json.Value init json.map({"start": $st.start, "digits": $st.next - $st.start});
    $doc = json.set($doc, "/head", $st.head);
    return $doc;
}

func progress(acc as json.Value) {
    def st as Acc init readAcc($acc);
    def n as int init $st.next - $st.start;
    def waiting as int init len($st.pending);
    return "{$n} hex digits from position {$st.start}, {$waiting} blocks waiting";
}

# --- the accumulator ------------------------------------------------------------

def struct Acc {
    start as int,
    next as int,
    head as string,
    pending as map of string to string
};

func readAcc(acc as json.Value) {
    def st as Acc init Acc{
        start: json.asInt($acc, "/start"),
        next: json.asInt($acc, "/start"),
        head: "",
        pending: {}
    };
    if (json.has($acc, "/next")) {
        $st.next = json.asInt($acc, "/next");
        $st.head = json.asString($acc, "/head");
        for (def k in json.keys($acc, "/pending")) {
            $st.pending[$k] = json.asString($acc, "/pending/" + $k);
        }
    }
    return $st;
}

func writeAcc(st as Acc) {
    def doc as json.Value init json.map({"start": $st.start, "next": $st.next});
    $doc = json.set($doc, "/head", $st.head);
    $doc = json.set($doc, "/pending", json.map($st.pending));
    return $doc;
}

# --- BBP ------------------------------------------------------------------------

# The fractional part of 16^d * pi.
func fractionAt(d as int) {
    def x as float init 4.0 * series(1, $d) - 2.0 * series(4, $d) - series(5, $d) - series(6, $d);
    return frac($x);
}

# The fractional part of sum over k of 16^(d-k) / (8k+j).
func series(j as int, d as int) {
    def s as float init 0.0;
    for (def k in 0..$d + 1) {
        def m as int init 8 * $k + $j;
        $s = frac($s + convert.toFloat(powMod16($d - $k, $m)) / convert.toFloat($m));
    }
    # The tail: terms shrink by 16 each; stop below float resolution.
    def p as float init 1.0 / 16.0;
    def k as int init $d + 1;
    def term as float init $p / convert.toFloat(8 * $k + $j);
    while ($term > 1.0e-17) {
        $s = $s + $term;
        $p = $p / 16.0;
        $k = $k + 1;
        $term = $p / convert.toFloat(8 * $k + $j);
    }
    return frac($s);
}

# 16^e mod m, by squaring. m stays below 8 * MAX_POSITION + 7, so every product
# fits in 64 bits.
func powMod16(e as int, m as int) {
    if ($m == 1) {
        return 0;
    }
    def result as int init 1;
    def b as int init 16 % $m;
    def rest as int init $e;
    while ($rest > 0) {
        if ($rest & 1 == 1) {
            $result = $result * $b % $m;
        }
        $b = $b * $b % $m;
        $rest = $rest >> 1;
    }
    return $result;
}

func frac(x as float) {
    return $x - convert.toFloat(math.floor($x));
}

func digitsOf(x as float, n as int) {
    def out as string init "";
    def y as float init $x;
    for (def i in 0..$n) {
        $y = $y * 16.0;
        def d as int init math.floor($y);
        $out = $out + HEX[$d..$d + 1];
        $y = $y - convert.toFloat($d);
    }
    return $out;
}
