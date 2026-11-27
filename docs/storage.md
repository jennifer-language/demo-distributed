# Storage

The master keeps its state in memory and records it in a **store**
(`src/store.j`). Two backends are declared:

| Backend | State | Job files |
|---|---|---|
| `Flat` (in use) | `state.json` in the data directory, written through `flatdb` | files under `jobs/` |
| `Redis` | declared, not written: every operation throws `"store"` | |

## What is kept

```
<data>/state.json             the latest snapshot
<data>/jobs/<id>/input/       files uploaded with the job (submit -f)
<data>/jobs/<id>/output.txt   output text the job's merges emitted, in order
<data>/jobs/<id>/result.json  the job's result, once finished
<data>/stale/<ms>/<id>/       job directories no job owned at a restart
```

The **snapshot** is one JSON document (`state.snapshot`):

```
{"format": 1, "savedMs": ..., "state": {
    "format": 1, "nextJob": 7, "nextNode": 3, "retries": 2,
    "jobs":  [ the jobs in memory: id, kind, priority, spec, status, cursor, counters,
               acc (the kind's accumulator), outputBytes, result, error, times ],
    "tasks": [ the open tasks: id, job, index, payload, status, attempts, ... ],
    "nodes": [ the nodes in memory, for the record ],
    "stats": { per kind: tasks, units, compute and overhead ms, units per ms, largest }
}}
```

The jobs in memory are the open ones and the newest 1000 ended ones; the nodes, the
live ones and the newest 100 gone ones. An older ended job is forgotten after a
`flush` has written its output and result: its files stay under `jobs/`, the
snapshot no longer lists it. A snapshot whose measurements are out of range (negative,
or past the caps in [architecture.md](architecture.md#limits)) is refused as
malformed (`"state"`).

Large data stays out of it: inputs, outputs and results are files. The snapshot
holds each job's accumulator, though, so a kind with a large one (`wordcount`: its
word counts) makes larger snapshots; about 160 KB for the whole demo text, saved in a
few milliseconds.

## When it is written

The master saves when something changed, at most every `--persist-ms` (500 ms), and
once more when it stops; always in this order:

```jennifer
$s = store.flush($b, $s);                         # pending output and results to the files
$s = state.forget($s);                            # ended jobs past what is kept
$b = store.save($b, state.snapshot($s), $now);    # then the snapshot
```

`flush` appends each job's pending output (what its merges emitted since the last
flush) to `output.txt`, fsyncs it, and records the bytes written in the job
(`outputBytes`); it writes `result.json` for jobs that finished (beside it, fsynced,
then renamed, then the directory fsynced). `save` replaces `state.json` the same way
(flatdb). A new `output.txt` has its directory fsynced too. So the files, and their
directory entries, are on disk before the snapshot that counts them.

`flatdb` also refuses to save over a `state.json` that changed since it was read, so
a second master started on the same data directory stops at its first save instead
of overwriting the first one's records.

## After a crash

`store.recover` loads the snapshot and restores the state (`state.restore`):

- tasks that were leased go back to their queues (the lease counts as an attempt);
- nodes are kept for the record but gone; workers register again, under new ids;
- an open job of a kind this build does not have fails, saying so;
- each job's `output.txt` is cut back to the `outputBytes` the snapshot recorded;
- a job whose `output.txt` is shorter than recorded (the disk lost written data)
  fails with `output lost: ...` if it was open, and keeps its status if it had ended;
  the master starts either way;
- job directories whose id the state has not issued yet are moved to
  `stale/<ms>/<id>`: what a submission lost in a crash left (its uploads), or an
  earlier life's jobs when `state.json` was removed and ids start again at `j1`. A
  new job never appends to old output or finds an old `result.json`. Nothing is
  deleted; remove `stale/` by hand.

The last point is what keeps output exact. A crash between `flush` and `save` leaves
output in the file that the snapshot does not know about; the tasks that produced it
are still open in the snapshot and run again, and their output is written again.
Cutting the file back first means it is written once. The smoke test kills the master
mid-job and checks the digits it ends with against a run in one process.

## Adding a backend

A backend is a variant of the `Backend` enum; every operation is a `match` over it.
To add one:

1. Add a variant with what the backend needs to keep (a connection, an address).
   Backends are values; one that changes as it is used (the flat one carries the
   state file's version) is threaded: `$b = store.save($b, ...)`.
2. Add a constructor beside `flat` and `redis`.
3. Fill in an arm in each operation: `describe`, `load`, `save`, `appendOutput`,
   `readOutput`, `outputSize`, `truncateOutput`, `writeResult`, `hasResult`,
   `readResult`, `inputDir`. Throw `Error{kind: "store"}` for anything that fails.
   `inputDir` returns a local directory in every backend: kinds read their inputs
   from files on the master.
4. Add it to `backendNames` / `newBackend` in `src/store_test.j`: the backend
   checks there (first start, snapshot round trip, output append and truncation,
   results, job ids that try to escape, flush, crash recovery, a second writer) then
   run against it too.
5. Choose it in `master.run`, which opens the flat backend today.

For Redis, a natural mapping: the snapshot as one key (`SET`, replaced whole),
`appendOutput` as `APPEND`, `outputSize` as `STRLEN`, `truncateOutput` as `GETRANGE`
plus `SET`, results as keys, and a lock key (`SET NX` with an expiry) in place of
flatdb's single-writer check.
