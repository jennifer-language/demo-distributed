# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * Persistence for the master: where its state survives a restart, and where each
 * job's output and result end up.
 *
 * **Backends.** A `Backend` is an enum, one variant per storage technology; every
 * operation dispatches on it with `match`, so adding a backend means adding a
 * variant and one arm per operation, and callers do not change. Two exist:
 *
 *     Flat   files in a data directory, the state through `flatdb` (implemented)
 *     Redis  a Redis server (declared; every operation throws "store" until written)
 *
 * The flat layout, under the data directory:
 *
 *     state.json              the latest snapshot (flatdb: crash-atomic, refuses a
 *                             file another process changed)
 *     jobs/<id>/output.txt    the job's output text, appended as it is produced
 *     jobs/<id>/result.json   the job's final result
 *     jobs/<id>/input/        files a job reads (uploaded with the job)
 *     stale/<ms>/<id>/        job directories `recover` found but no job owns
 *
 * **The master's memory is authoritative; the store is its record.** The master
 * saves a snapshot when something changed, at most every few hundred milliseconds
 * (`Pacer`), and once more at shutdown, always in this order:
 *
 *     $s = store.flush($b, $s);                         # pending output to the files
 *     $b = store.save($b, state.snapshot($s), $now);    # then the snapshot
 *
 * so a snapshot never claims output the files do not have: output and result files
 * are fsynced before the snapshot is written. The files may have more (a crash
 * between the two steps); `recover` cuts each output file back to the length its
 * snapshot recorded, and the tasks whose results were lost run again. An output
 * file shorter than recorded (lost on a disk that does not keep its writes) fails
 * that job, not the master. Large data never goes into the snapshot: inputs,
 * outputs and results are files.
 *
 * **Job directories are never reused.** At `recover`, a directory under `jobs/` whose
 * id the state has not issued yet (left from a submission lost in a crash, or from
 * an earlier state file that was removed) is moved to `stale/<time>/<id>`, so a new
 * job with that id starts empty.
 *
 * A backend is a value (the flat one carries the state file's version for
 * flatdb's conflict check): thread it, `$b = store.save($b, ...)`.
 * @module store
 * @author mplx <mplx@jennifer-lang.dev>
 * @license LGPL-3.0-only
 */

use fs;
use json;
use path;
use strings;
use convert;
use encoding;

import "flatdb.j";
import "./kind.j" as kind;
import "./state.j" as state;

/**
 * The state file in a flat data directory.
 */
export def const STATE_FILE as string init "state.json";

/**
 * The directory holding one directory per job.
 */
export def const JOBS_DIR as string init "jobs";

/**
 * A job's output file.
 */
export def const OUTPUT_FILE as string init "output.txt";

/**
 * A job's result file.
 */
export def const RESULT_FILE as string init "result.json";

/**
 * A job's input directory.
 */
export def const INPUT_DIR as string init "input";

/**
 * Where `recover` moves job directories no job owns.
 */
export def const STALE_DIR as string init "stale";

/**
 * Where the master's records live.
 */
export def enum Backend {
    Flat{dir as string, db as flatdb.DB},
    Redis{address as string}
};

/**
 * What `load` found.
 * @field found {bool} false on a first start (nothing saved yet)
 * @field snapshot {json.Value} the snapshot, null when not found
 * @field savedMs {int} when it was saved, 0 when not found
 */
export def struct Loaded {
    found as bool,
    snapshot as json.Value,
    savedMs as int
};

/**
 * When to save: at most every `intervalMs`, and only after a change.
 * @field intervalMs {int} the least time between two saves
 * @field lastMs {int} when the last save happened
 * @field dirty {bool} whether something changed since
 */
export def struct Pacer {
    intervalMs as int,
    lastMs as int,
    dirty as bool
};

# --- opening --------------------------------------------------------------------

/**
 * The flat backend over a data directory, created if needed.
 * @param dir {string} the data directory
 * @return {Backend} the backend
 * @throws {Error} kind "store" when the directory cannot be created or read
 */
export func flat(dir as string) as Backend {
    if ($dir == "") {
        fail("the data directory must not be empty");
    }
    def db as flatdb.DB;
    def problem as string init "";
    try {
        fs.mkdirAll(path.join($dir, JOBS_DIR));
        $db = flatdb.open(path.join($dir, STATE_FILE));
    } catch (e) {
        if ($e.kind == "limit") {
            throw $e;
        }
        $problem = $e.kind + ": " + $e.message;
    }
    if ($problem != "") {
        fail("cannot open data directory " + $dir + ": " + $problem);
    }
    return Backend.Flat{dir: $dir, db: $db};
}

/**
 * The Redis backend. Declared so the shape is fixed; every operation throws until
 * it is written.
 * @param address {string} the server, `host:port`
 * @return {Backend} the backend
 */
export func redis(address as string) as Backend {
    return Backend.Redis{address: $address};
}

/**
 * A one-line description, for logs and the UI: `flat:var`, `redis:host:6379`.
 * @param b {Backend} the backend
 * @return {string} the description
 */
export func describe(b as Backend) as string {
    match ($b) {
        when Flat(f) { return "flat:" + $f.dir; }
        when Redis(r) { return "redis:" + $r.address; }
    }
}

# --- the snapshot ---------------------------------------------------------------

/**
 * The saved snapshot, if any.
 * @param b {Backend} the backend
 * @return {Loaded} what was found
 * @throws {Error} kind "store" for a state file that is not a snapshot
 */
export func load(b as Backend) as Loaded {
    match ($b) {
        when Flat(f) {
            if (not flatdb.has($f.db, "/format")) {
                return Loaded{found: false, snapshot: json.decode("null"), savedMs: 0};
            }
            if (not flatdb.has($f.db, "/state") or not flatdb.has($f.db, "/savedMs")) {
                fail(STATE_FILE + " in " + $f.dir + " is not a snapshot");
            }
            return Loaded{
                found: true,
                snapshot: flatdb.get($f.db, "/state"),
                savedMs: json.asInt(flatdb.get($f.db, "/savedMs"))
            };
        }
        when Redis(r) { notYet($r.address); }
    }
}

/**
 * Save a snapshot, replacing the previous one atomically.
 * @param b {Backend} the backend
 * @param snapshot {json.Value} from `state.snapshot`
 * @param now {int} the time, ms
 * @return {Backend} the backend, to thread
 * @throws {Error} kind "store" when another process changed the state file, or a write fails
 */
export func save(b as Backend, snapshot as json.Value, now as int) as Backend {
    match ($b) {
        when Flat(f) {
            def db as flatdb.DB init flatdb.set(
                $f.db,
                "/format",
                json.decode("{state.SNAPSHOT_FORMAT}"));
            $db = flatdb.set($db, "/savedMs", json.decode("{$now}"));
            $db = flatdb.set($db, "/state", $snapshot);
            def problem as string init "";
            try {
                $db = flatdb.save($db);
            } catch (e) {
                if ($e.kind == "limit") {
                    throw $e;
                }
                $problem = $e.kind + ": " + $e.message;
            }
            if ($problem != "") {
                fail("cannot save " + STATE_FILE + " (is another master using " + $f.dir + "?): " +
                    $problem);
            }
            return Backend.Flat{dir: $f.dir, db: $db};
        }
        when Redis(r) { notYet($r.address); }
    }
}

# --- job files ------------------------------------------------------------------

/**
 * Append text to a job's output.
 * @param b {Backend} the backend
 * @param jobId {string} the job
 * @param text {string} the text
 * @throws {Error} kind "store" for an invalid job id
 */
export func appendOutput(b as Backend, jobId as string, text as string) as null {
    match ($b) {
        when Flat(f) {
            fs.mkdirAll(jobDir($f.dir, $jobId));
            def p as string init path.join(jobDir($f.dir, $jobId), OUTPUT_FILE);
            def created as bool init not fs.exists($p);
            def out as fs.File init fs.open($p, "append");
            defer fs.close($out);
            fs.writeString($out, $text);
            fs.sync($out);
            if ($created) {
                # A new file's directory entry must survive a crash too.
                fs.syncDir(jobDir($f.dir, $jobId));
            }
        }
        when Redis(r) { notYet($r.address); }
    }
}

/**
 * A job's output so far.
 * @param b {Backend} the backend
 * @param jobId {string} the job
 * @return {string} the output, "" when there is none
 */
export func readOutput(b as Backend, jobId as string) as string {
    match ($b) {
        when Flat(f) {
            def p as string init path.join(jobDir($f.dir, $jobId), OUTPUT_FILE);
            if (not fs.exists($p)) {
                return "";
            }
            return fs.readString($p);
        }
        when Redis(r) { notYet($r.address); }
    }
}

/**
 * The size of a job's output in bytes.
 * @param b {Backend} the backend
 * @param jobId {string} the job
 * @return {int} the size, 0 when there is none
 */
export func outputSize(b as Backend, jobId as string) as int {
    match ($b) {
        when Flat(f) {
            def p as string init path.join(jobDir($f.dir, $jobId), OUTPUT_FILE);
            if (not fs.exists($p)) {
                return 0;
            }
            return fs.stat($p).size;
        }
        when Redis(r) { notYet($r.address); }
    }
}

/**
 * Cut a job's output back to `size` bytes (recovery after a crash between writing
 * output and saving the snapshot).
 * @param b {Backend} the backend
 * @param jobId {string} the job
 * @param size {int} the length to keep
 * @throws {Error} kind "store" when the output is shorter than `size` (lost output)
 */
export func truncateOutput(b as Backend, jobId as string, size as int) as null {
    def have as int init outputSize($b, $jobId);
    if ($have == $size) {
        return;
    }
    if ($have < $size) {
        fail("output of job " + $jobId +
            " has {$have} bytes, the snapshot recorded {$size}: output was lost");
    }
    match ($b) {
        when Flat(f) {
            def p as string init path.join(jobDir($f.dir, $jobId), OUTPUT_FILE);
            writeAtomic($p, fs.readBytes($p)[..$size]);
        }
        when Redis(r) { notYet($r.address); }
    }
}

/**
 * Store a job's final result.
 * @param b {Backend} the backend
 * @param jobId {string} the job
 * @param result {json.Value} the result
 */
export func writeResult(b as Backend, jobId as string, result as json.Value) as null {
    match ($b) {
        when Flat(f) {
            fs.mkdirAll(jobDir($f.dir, $jobId));
            writeAtomic(
                path.join(jobDir($f.dir, $jobId), RESULT_FILE),
                encoding.encode("utf-8", json.encodePretty($result) + "\n"));
        }
        when Redis(r) { notYet($r.address); }
    }
}

/**
 * Whether a job's result is stored.
 * @param b {Backend} the backend
 * @param jobId {string} the job
 * @return {bool} true when stored
 */
export func hasResult(b as Backend, jobId as string) as bool {
    match ($b) {
        when Flat(f) { return fs.exists(path.join(jobDir($f.dir, $jobId), RESULT_FILE)); }
        when Redis(r) { notYet($r.address); }
    }
}

/**
 * A job's stored result.
 * @param b {Backend} the backend
 * @param jobId {string} the job
 * @return {json.Value} the result
 * @throws {Error} kind "store" when there is none
 */
export func readResult(b as Backend, jobId as string) as json.Value {
    if (not hasResult($b, $jobId)) {
        fail("job " + $jobId + " has no stored result");
    }
    match ($b) {
        when Flat(f) {
            return json.decode(fs.readString(path.join(jobDir($f.dir, $jobId), RESULT_FILE)));
        }
        when Redis(r) { notYet($r.address); }
    }
}

/**
 * The directory for a job's input files, created if needed. Kinds read their input
 * from files, so even a remote backend keeps inputs on the master's disk.
 * @param b {Backend} the backend
 * @param jobId {string} the job
 * @return {string} the directory
 */
export func inputDir(b as Backend, jobId as string) as string {
    match ($b) {
        when Flat(f) {
            def d as string init path.join(jobDir($f.dir, $jobId), INPUT_DIR);
            fs.mkdirAll($d);
            return $d;
        }
        when Redis(r) { notYet($r.address); }
    }
}

# --- with the state -------------------------------------------------------------

/**
 * Write every job's pending output to its file and the result of every job that
 * finished since, and record it in the state. Call before `save`.
 * @param b {Backend} the backend
 * @param s {state.State} the state
 * @return {state.State} the state, outboxes emptied
 */
export func flush(b as Backend, s as state.State) as state.State {
    for (def id in $s.jobOrder) {
        if ($s.jobs[$id].outbox != "") {
            def text as string init $s.jobs[$id].outbox;
            appendOutput($b, $id, $text);
            $s = state.markWritten($s, $id, encoding.lenBytes($text));
        }
        if ($s.jobs[$id].status == state.JobStatus.Finished and not hasResult($b, $id)) {
            writeResult($b, $id, $s.jobs[$id].result);
        }
    }
    return $s;
}

/**
 * The state to start with: restored from the saved snapshot, output files cut back
 * to what it recorded; or a fresh state on a first start. Either way, job
 * directories with ids the state has not issued are moved to `STALE_DIR`. A job
 * whose output file is shorter than recorded fails (an open one) or keeps its
 * status (an ended one), its recorded size set to what is there.
 * @param b {Backend} the backend
 * @param limits {state.Limits} the tunables
 * @param kinds {map of string to kind.Kind} the kinds of this build
 * @param now {int} the time, ms
 * @return {state.State} the state
 * @throws {Error} kind "store" or "state" for records that cannot be used
 */
export func recover(
    b as Backend,
    limits as state.Limits,
    kinds as map of string to kind.Kind,
    now as int) as state.State {
    def found as Loaded init load($b);
    def s as state.State;
    if ($found.found) {
        $s = state.restore($limits, $kinds, $found.snapshot, $now);
    } else {
        $s = state.create($limits, $kinds);
    }
    moveStale($b, $s.nextJob, $now);
    for (def id in $s.jobOrder) {
        def have as int init outputSize($b, $id);
        if ($have < $s.jobs[$id].outputBytes) {
            def reason as string init "output lost: {$have} bytes on disk, " +
                "{$s.jobs[$id].outputBytes} recorded";
            if (state.isOpen($s.jobs[$id])) {
                $s = state.cancel($s, $id, $now);
                $s.jobs[$id].status = state.JobStatus.Failed;
                $s.jobs[$id].error = $reason;
            }
            $s.jobs[$id].outputBytes = $have;
        } else {
            truncateOutput($b, $id, $s.jobs[$id].outputBytes);
        }
    }
    return $s;
}

# Move the job directories with an id above `issued` (no job has it yet) aside.
func moveStale(b as Backend, issued as int, now as int) {
    match ($b) {
        when Flat(f) {
            def jobs as string init path.join($f.dir, JOBS_DIR);
            for (def name in fs.list($jobs)) {
                if (isJobId($name) and convert.toInt($name[1..]) > $issued) {
                    def to2 as string init path.join($f.dir, STALE_DIR, "{$now}");
                    fs.mkdirAll($to2);
                    fs.rename(path.join($jobs, $name), path.join($to2, $name));
                }
            }
        }
        when Redis(r) { notYet($r.address); }
    }
}

# --- pacing ---------------------------------------------------------------------

/**
 * A pacer that saves at most every `intervalMs`.
 * @param intervalMs {int} the least time between two saves, >= 1
 * @return {Pacer} the pacer, clean
 */
export func pacer(intervalMs as int) as Pacer {
    if ($intervalMs < 1) {
        fail("the save interval must be at least 1 ms");
    }
    return Pacer{intervalMs: $intervalMs, lastMs: 0, dirty: false};
}

/**
 * Note a change.
 * @param p {Pacer} the pacer
 * @return {Pacer} the pacer, dirty
 */
export func touch(p as Pacer) as Pacer {
    $p.dirty = true;
    return $p;
}

/**
 * Whether a save is due: something changed and the interval has passed.
 * @param p {Pacer} the pacer
 * @param now {int} the time, ms
 * @return {bool} true when due
 */
export func due(p as Pacer, now as int) as bool {
    return $p.dirty and $now - $p.lastMs >= $p.intervalMs;
}

/**
 * Note a save.
 * @param p {Pacer} the pacer
 * @param now {int} the time, ms
 * @return {Pacer} the pacer, clean
 */
export func saved(p as Pacer, now as int) as Pacer {
    $p.dirty = false;
    $p.lastMs = $now;
    return $p;
}

# --- helpers --------------------------------------------------------------------

func fail(msg as string) {
    throw Error{kind: "store", message: "store: " + $msg};
}

func notYet(address as string) {
    fail("the redis backend (" + $address + ") is not implemented yet");
}

# A job's directory. Job ids come from the state ("j" and digits); anything else is
# refused, so an id can never name a path outside the data directory.
func jobDir(dir as string, jobId as string) {
    if (not isJobId($jobId)) {
        fail("invalid job id \"" + $jobId + "\"");
    }
    return path.join($dir, JOBS_DIR, $jobId);
}

func isJobId(s as string) {
    return strings.startsWith($s, "j") and len($s) >= 2 and len($s) <= 19 and
        strings.trimSet($s[1..], "0123456789") == "";
}

# Replace a file in one step: write beside it, fsync, rename over it, then fsync the
# directory so the rename survives a crash.
func writeAtomic(p as string, data as bytes) {
    def tmp as string init $p + ".tmp";
    def f as fs.File init fs.open($tmp, "write");
    fs.writeBytes($f, $data);
    fs.sync($f);
    fs.close($f);
    fs.rename($tmp, $p);
    fs.syncDir(path.dir($p));
}
