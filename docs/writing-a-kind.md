# Writing a kind

A *kind* is the code of one type of job. The framework does the rest: it plans the
job lazily, hands the tasks to workers, retries lost ones, sizes tasks from
measurement, merges the results, keeps everything across restarts and shows the
progress. This guide builds a kind from scratch: `primes`, which counts the primes
below a number by splitting the range into blocks.

## The contract

A kind is a `kind.Kind` (`src/kind.j`): a name, a version, the names of its options,
which of them are input files, and six functions. The master calls five of the
functions, the worker one.

| Function | Where | Gets | Returns |
|---|---|---|---|
| `begin(spec)` | master, when the job arrives | the job's options | `Begun{acc, cursor}`: the empty accumulator, the first cursor |
| `plan(spec, cursor, units)` | master, again and again | the cursor it returned last, a size budget | `Batch{payloads, cursor, done}`: the next tasks |
| `work(payload)` | worker | one task's payload | `Output{result, units}` |
| `merge(acc, index, result)` | master, once per result, in any order | the accumulator, the task's planning index, its result | `Merged{acc, emit}`: the new accumulator, output text |
| `finish(acc)` | master, after the last merge | the accumulator | the job's result |
| `progress(acc)` | master, for the screen and `--wait` | the accumulator | one line of text |

Everything that crosses the network or is saved is a `json.Value`: specs, cursors,
payloads, results, accumulators.

## 1. The file

Create `src/kinds/primes.j`. A kind module exports one function, `define`, which
returns the kind:

```jennifer
# pragma-jennifer-version: >=0.28.0

/**
 * The `primes` kind: how many primes there are below a number.
 *
 * The range 0..below is cut into blocks; each task sieves one block (a segmented
 * sieve of Eratosthenes) and counts its primes; the counts are added up.
 *
 * Options: `below`, the bound (required, at least 2).
 * @module primes
 */

use json;
use math;
use lists;

import "../kind.j" as kind;

# Numbers per task before the master has measured anything.
def const DEFAULT_BLOCK as int init 100_000;

# The most tasks one plan call hands out.
def const BATCH as int init 4;

/**
 * The kind, for registering.
 * @return {kind.Kind} the `primes` kind
 */
export func define() {
    return kind.Kind{
        name: "primes",
        version: "1.0.0",
        options: ["below"],
        files: [],
        begin: begin,
        plan: plan,
        work: work,
        merge: merge,
        finish: finish,
        progress: progress
    };
}
```

The name is also the kind's queue and what `submit` names: a lowercase letter, then
lowercase letters or digits. The version is SemVer; a worker serves a kind only if
its version matches the master's exactly, so raise it whenever the payload, result
or meaning changes.

`options` lists every option the kind takes; `kind.begin` refuses a job naming any
other (`-o digit=100`) with kind `"value"` before the kind's own `begin` runs.
`files` lists the options that name an input file (`wordcount`: `["input"]`): on a
master such an option must be uploaded with the job (`submit -f input=PATH`), and a
path given with `-o` is refused, so a job never reads a file of the master's own.
`distributed local` reads the path as given.

## 2. `begin`: check the options

Options arrive as an object. From the command line (`-o below=1000000`) every value
is a string, so read them with `kind.optionInt` and `kind.optionString`, which accept
both strings and JSON numbers; `kind.hasOption` tells whether one is given. Refuse
bad input here, with an error of kind `"value"`, including options that contradict
each other (`sleep` refuses `seconds` with `ms`): the master then refuses the job
(`submit` prints why) instead of starting it. Range-check a value before computing
with it, so a huge one is `"value"`, not an overflow.

```jennifer
func begin(spec as json.Value) {
    def below as int init kind.optionInt($spec, "below", 0);
    if ($below < 2) {
        throw Error{kind: "value", message: "primes: option below must be at least 2"};
    }
    return kind.Begun{
        acc: json.map({"below": $below, "count": 0}),
        cursor: json.map({"next": 0, "below": $below})
    };
}
```

The **accumulator** collects the results; the **cursor** remembers how far planning
got. Both are saved with the master's state, so after a restart the job goes on where
it was.

## 3. `plan`: a few tasks at a time

`plan` is called with the cursor it returned before and returns the next payloads,
the next cursor, and whether planning is over. Return a few tasks per call (at most
1000); the master calls again as tasks are leased.

```jennifer
func plan(spec as json.Value, cursor as json.Value, units as int) {
    def next as int init json.asInt($cursor, "/next");
    def below as int init json.asInt($cursor, "/below");
    def block as int init DEFAULT_BLOCK;
    if ($units > 0) {
        $block = $units;
    }
    def payloads as list of json.Value;
    while (len($payloads) < BATCH and $next < $below) {
        def hi as int init math.min($next + $block, $below);
        $payloads[] = json.map({"lo": $next, "hi": $hi});
        $next = $hi;
    }
    return kind.Batch{
        payloads: $payloads,
        cursor: json.map({"next": $next, "below": $below}),
        done: $next >= $below
    };
}
```

`units` is the size budget the master measured: how many of the kind's units make a
task of about two seconds. It is 0 until the first results are in; then use a
default. A kind that never returns `done: true` describes an endless job (`pi` and
`sleep` can be endless).

Keep payloads small: a payload is one network message. Send ranges, positions or
names, not data, unless the data is the point (`wordcount` sends its text slices).
A payload or result whose JSON encoding passes `kind.MAX_MESSAGE` (a frame, 4 MiB,
less 64 KiB) throws `"limit"` in `kind.plan` / `kind.work`. Escaping counts: a
control character or `<` encodes to six bytes.

## 4. `work`: one task, on a worker

```jennifer
func work(payload as json.Value) {
    def lo as int init json.asInt($payload, "/lo");
    def hi as int init json.asInt($payload, "/hi");
    return kind.Output{result: json.map({"count": countPrimes($lo, $hi)}), units: $hi - $lo};
}

# How many primes lo <= p < hi: cross out the multiples of every number up to
# sqrt(hi) in the block (composites too: simpler, and only a little slower).
func countPrimes(lo as int, hi as int) {
    def sieve as list of bool init lists.replicate([true], $hi - $lo);
    def p as int init 2;
    while ($p * $p < $hi) {
        # The first multiple of p in the block, but never p itself.
        def first as int init math.max($p * $p, ($lo + $p - 1) // $p * $p);
        if ($first < $hi) {
            for (def m in lists.range($first, $hi, $p)) {
                $sieve[$m - $lo] = false;
            }
        }
        $p = $p + 1;
    }
    def count as int init 0;
    for (def n in $lo..$hi) {
        if ($n >= 2 and $sieve[$n - $lo]) {
            $count = $count + 1;
        }
    }
    return $count;
}
```

`work` must be **pure**: the same payload gives the same result, on any worker, as
often as it runs. A task can run twice (its first worker vanished, its result came
late), and the first result to arrive is the one used.

`units` says how much work the task was. The master divides units by compute time
to size the next tasks, so **units must track the cost**. Here the cost of a block is
about its length. Where the cost per item varies, count the cost: `pi` counts series
terms, not digits, because a digit far out costs far more than one near the start.

Mind the guard before `lists.range`: when p's first multiple lies past the block,
the range would run backwards, which is an error. The test below caught it.

## 5. `merge`, `finish`, `progress`

```jennifer
func merge(acc as json.Value, index as int, result as json.Value) {
    def total as int init json.asInt($acc, "/count") + json.asInt($result, "/count");
    return kind.Merged{acc: json.set($acc, "/count", $total), emit: ""};
}

func finish(acc as json.Value) {
    return $acc;
}

func progress(acc as json.Value) {
    def count as int init json.asInt($acc, "/count");
    return "{$count} primes so far";
}
```

Results arrive **in any order**: `merge` must reach the same accumulator whatever the
order. Adding counts is order-free. A kind whose output has an order (`pi` writes the
digits in sequence) keeps early arrivals aside in the accumulator and releases them
when the gap before them is filled; `index` (the task's planning position) helps.
Bound what waits: `pi` and `exec` throw `"limit"` once more than `kind.MAX_PENDING`
results (or `kind.MAX_PENDING_BYTES` of output) wait for one that does not come, and
change the accumulator in place (`json.set`, `json.remove`) instead of rebuilding it.

`emit` is text appended to the job's output file (`var/jobs/<id>/output.txt`), for
kinds that produce a stream rather than one result. `""` for none.

`merge` runs on the master for every result, so keep it cheap: if it has to rebuild
something large, do it every few results rather than every one (`wordcount` folds
its pending counts every eighth result).

## 6. Register it

Add the kind to `src/kinds.j`, the one list both master and worker take their kinds
from:

```jennifer
import "./kinds/primes.j" as primes;
```

```jennifer
export func all() {
    return [wordcount.define(), pi.define(), sleep.define(), exec.define(), primes.define()];
}
```

## 7. Try it in one process

`distributed local` plans, works and merges in order, in one process, without a
master. It is the reference a distributed run must match.

```sh
$ ./bin/distributed local primes -o below=1000000
{
  "below": 1000000,
  "count": 78498
}
```

`-u` fixes the task size and `--max-tasks` stops early, for trying a kind on a few
tasks (`-u 10 --max-tasks 3` counts 0..30).

## 8. Test it

A test file next to the module (`src/kinds/primes_test.j`) sees its private
functions too:

```jennifer
# pragma-jennifer-version: >=0.28.0

use testing;

func testCountsInABlock() {
    testing.assertEqual(countPrimes(0, 10), 4);
    testing.assertEqual(countPrimes(10, 30), 6);
    testing.assertEqual(countPrimes(0, 2), 0);
}

func testWholeJobsMatchKnownCounts() {
    def r as kind.LocalRun init kind.runLocal(define(), json.map({"below": 100000}), 0, 0);
    testing.assertEqual(json.asInt($r.result, "/count"), 9592);
}

func testTheResultDoesNotDependOnTheBlockSize() {
    def spec as json.Value init json.map({"below": 50000});
    def small as kind.LocalRun init kind.runLocal(define(), $spec, 999, 0);
    def large as kind.LocalRun init kind.runLocal(define(), $spec, 0, 0);
    testing.assertEqual(json.encode($small.result), json.encode($large.result));
}

func testBelowMustBeAtLeastTwo() {
    testing.assertThrowsArgs("begin", [json.map({"below": 1})], "value");
}

func beginChecked(spec as json.Value) {
    kind.begin(define(), $spec);
}

func testUnknownOptionsAreRefused() {
    testing.assertThrowsArgs("beginChecked", [json.map({"bellow": 10})], "value");
}
```

```sh
$ jennifer test src/kinds/primes_test.j
...
5 passed, 0 failed, 5 total
```

The third test is the one to keep in every kind: the result must not depend on how
the job was cut. With blocks of 999 the last one is short (49 950 to 50 000), and for
some p its first multiple lies past its end; that is where the missing guard in
`countPrimes` showed.
For a kind with order-sensitive merging, also merge shuffled results
(`lists.shuffle`) and compare.

`sh scripts/check.sh` runs every test file it finds, formats and lints, and runs the
end-to-end smoke test.

## 9. Run it on the cluster

Restart the master and the workers so they load the new kind (a worker built
without it does not serve its queue), then:

```sh
$ ./bin/distributed submit primes -o below=2000000 --wait
j1
{
  "below": 2000000,
  "count": 148933
}
```

On four slots this takes about half the time of the local run. The master's screen
shows the job, and under KIND the measured units per second and overhead.

## Checklist

- `name` is the queue name; `version` changes whenever payloads, results or their
  meaning change.
- `options` names every option, `files` the input files among them.
- Options are read with `kind.optionInt` / `optionString`; bad or contradictory ones
  throw `"value"` in `begin`.
- `plan` hands out a few tasks per call and keeps its position in the cursor.
- Payloads are small and self-contained; `work` is pure and reports units that track
  its cost.
- `merge` is order-free and cheap; output that must be in order is released in
  order, and what waits for it is bounded.
- The result is the same however the job is cut (test it), and the same as
  `distributed local`.
- Files a job needs are listed in `files` and uploaded with `submit -f key=path`; the
  kind gets the stored path in option `key` and reads it in `begin` / `plan` (on the
  master). Workers get only payloads.
