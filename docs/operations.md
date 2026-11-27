# Operations

## Commands

One program, four roles:

```
distributed master  [options]          the scheduler, with its screen
distributed worker  [options]          runs tasks for a master
distributed submit  KIND [options]     adds a job to a running master
distributed local   KIND [options]     runs a job in this process, no network
```

`distributed --help` and `distributed ROLE --help` list every option. Exit status:
0 for success, 1 when the role failed (a refused worker, a failed job with
`--wait`, a store that cannot be written), 2 for a command line that cannot be run.

### master

| Option | Default | |
|---|---|---|
| `-d, --data DIR` | `var` | data directory: state, job inputs, outputs, results |
| `-p, --port N` | 7400 | TCP port for workers and clients; 0 picks a free one |
| `--discovery-port N` | 7401 | UDP port answering discovery; 0 turns discovery off |
| `--headless` | | log lines instead of the screen |
| `--exit-when-done` | | stop once jobs were run and none is queued or running |
| `--persist-ms N` | 500 | most milliseconds between two saves |
| `--task-ms N` | 2000 | target compute time of one task |
| `--aging S` | 600 | seconds of waiting per priority level a job gains; 0: none |
| `--token T` | `$DISTRIBUTED_TOKEN` | shared secret workers and clients must prove |

### worker

| Option | Default | |
|---|---|---|
| `-m, --master HOST[:PORT]` | discover | the master; without it, found by UDP broadcast |
| `-s, --slots N` | one per CPU | tasks run at once |
| `-q, --queues a,b` | all | the kinds to serve |
| `-n, --name NAME` | host name | shown on the master's screen |
| `-v`, `-vv`, `-vvv` | | log each task received; also each finished; also payloads and results |
| `--exec-dir DIR` | none | the only directory the `exec` kind runs programs from; without it the worker does not serve `exec` |
| `--discovery-port N` | 7401 | where to send discovery queries |
| `--token T` | `$DISTRIBUTED_TOKEN` | shared secret |

### submit

| Option | |
|---|---|
| `KIND` | the job's kind |
| `-P, --priority N` | -100..100, higher first (default 0) |
| `-o, --option key=value` | a kind option, repeatable |
| `-f, --file key=path` | upload a file as option `key` (a `.gz` file is unpacked first), repeatable; a file option (wordcount `input`) must be uploaded this way: a path naming a file on the master is refused |
| `-w, --wait` | follow the job to its end and print its result |
| `-m`, `--discovery-port`, `--token` | as for the worker |

`submit` prints the job id. With `--wait` it then reports progress on stderr and the
result as JSON on stdout, and exits 1 if the job failed or was cancelled. It
survives a master restart: it reconnects for up to a minute (wall-clock, connect
attempts included) and keeps following the job. An answer missing for 40 s counts as
a lost connection.

### local

| Option | |
|---|---|
| `KIND`, `-o key=value` | as for `submit` (files are read in place: give the path) |
| `-u, --units N` | fixed task size in the kind's units (0: the kind's default) |
| `--max-tasks N` | stop after N tasks (for endless kinds) |
| `-O, --output FILE` | write the job's output text there instead of stdout |

## The master's screen

On a terminal (unless `--headless`) the master shows:

- the header: version, address, data directory, uptime;
- totals: jobs by status, tasks queued / leased / done / retried, nodes by status
  and the active slots;
- per kind: tasks done, units per worker-second, mean compute time and overhead per
  task, overhead share;
- the jobs: id, kind, priority (an aged one as `0+1`: priority 0, served as 1),
  status, tasks done / planned (`+` while planning goes on), progress or error;
- the nodes: id, name, status, slots, tasks leased, done and failed, time since
  last heard from, the kinds served.

| Key | |
|---|---|
| `tab`, left, right | switch between the job and node lists |
| up, down (`k`, `j`) | select |
| `p` | node: pause, or resume a paused one (it keeps its tasks, gets no new ones) |
| `d` | node: drain (no new tasks; it leaves when its tasks are done) |
| `l` | node: leave now (its tasks go back to the queues) |
| `x` | job: cancel (asks first) |
| `+`, `-` | job: raise or lower its priority |
| `c` | clear ended jobs and gone nodes from the lists (asks first; files stay) |
| `q`, Ctrl-C | quit (asks first) |

A command for a node reaches the worker with its next heartbeat (within 2 s). While
the screen is up the log goes to `<data>/master.log`; with `--headless`, or when
stdout is not a terminal, log lines go to stderr.

## Stopping, signals

| | INT / Ctrl-C | TERM | USR2 |
|---|---|---|---|
| master (headless) | save and stop | save and stop | |
| master (screen) | the `q` key: Ctrl-C asks to quit | save and stop | |
| worker | first: drain; second: leave now (also while a master does not answer) | the same | pause / resume |

A stopped master loses nothing: it saves on the way out (and every half second
while running), and continues from there when started again on the same data
directory. Workers that lost it find it again by themselves; `submit --wait`
reconnects. Even a master killed outright (SIGKILL) resumes from its last save:
tasks in flight run again, and output written after the save is cut back so none is
written twice.

A worker that lost its master (a closed connection, or no answer for 40 s) keeps
looking for it; one that is told to leave, is drained, or is refused stops.

## Data

```
var/state.json             the saved state (jobs, open tasks, nodes, measurements)
var/master.log             the log, while the screen is up
var/jobs/<id>/input/       files uploaded with the job
var/jobs/<id>/output.txt   the job's output text (pi: the digits)
var/jobs/<id>/result.json  the job's result, once finished
```

Two masters cannot share a data directory: the second one's first save is refused,
and it stops. See [storage.md](storage.md).

## Networks and security

The master listens on TCP 7400 and UDP 7401 on all interfaces; workers and clients
only connect out. Discovery uses broadcast on the local network and loopback; across
networks, or where broadcast is filtered, give `--master`.

Without a token anyone who can reach port 7400 can register a worker, submit jobs or
read results, and anyone who answers discovery can feed tasks to workers: nothing is
protected. With `--token` (better: `DISTRIBUTED_TOKEN`, which other users cannot see
in the process list) both sides prove the secret on every connection, by an HMAC
over both sides' random nonces and the connection's role (worker, slot, client; see
[protocol.md](protocol.md)); the secret is never sent, and a proof taken from one
connection is useless on another. A worker or `submit` with a token sends nothing
past its opening to a master that does not prove it: a worker given `--master`
stops with status 1, one using discovery skips that answer and looks again.
Discovery is authenticated too: each query carries a fresh nonce, the master's offer
an HMAC over it and its port, and a worker or `submit` with a token ignores offers
without a valid one, so a host without the secret cannot answer first. The
traffic is not encrypted: payloads, results and uploads travel in the clear. Run it
on a network you trust, or tunnel it.

Workers run only the kinds built into them and confirmed by the master for this
worker; a task of another kind fails without running. Nothing a master sends is
executed as code, with one deliberate exception: `exec` runs programs, but only
programs in the directory the worker was started with (`--exec-dir`), named by a
bare file name (no `/`, no leading dot). Whoever starts the worker decides what may
run there; put only programs in that directory that are safe to run with any task
index and with the `args` a job may pass (at most 256 arguments, 64 KiB in all). A
worker without `--exec-dir` does not run `exec` at all.

An `exec` program runs in the exec directory, as the leader of its own process
group, with only `PATH`, `HOME` and `LANG` from the worker's environment;
`DISTRIBUTED_TOKEN` never reaches it. At its timeout the group gets SIGTERM, 2 s
later SIGKILL, and children the program started go with it. A child that leaves
the group (`setsid`) is out of reach.
A job's output is readable by any client holding the token: do not print secrets.

Frames are capped (4 MiB, 64 MiB for uploads) and checked before they are read; a
result over the cap fails its task with error kind `limit`. The master holds at most
4096 connections (more are closed, logged with kind `limit`). Of those, at most 256
may be in their opening (not yet proved), 64 from one address; past that the oldest
such connection is closed (logged with kind `limit`), so a flood of idle connections
cannot keep out a peer that proves itself at once. The master closes slot and client
connections idle for 2 minutes, control connections silent for 5 heartbeats, and a
connection whose peer does not take a message within 30 s; it pauses after a
failing accept. Workers and `submit` give up on an answer after 40 s.

## When something looks wrong

| Symptom | Likely cause |
|---|---|
| a worker logs "looking for a master" for ever | broadcast does not reach the master: give `--master`; or, with a token, the master has another or none (its offers are ignored) |
| a worker is refused | different token, or a different protocol version (mixed builds) |
| a worker or `submit` logs "the master did not prove the token" | different token, or a master without one |
| a worker joins but gets no tasks | the master runs none of its kinds in the same version (`QUEUES` on the screen), or the node is paused |
| a job stays Queued while slots are free | the free slots belong to nodes not serving its kind |
| a job stays Queued while all slots are busy | it gets the next free slot of its priority level; running tasks are not interrupted |
| a priority-0 job goes before a newer priority-1 one | aging: it waited long enough to reach level 1 (shown as `0+1`); see `--aging` |
| a task fails repeatedly | the kind's `work` throws: a worker logs every failure; after 3 attempts the job fails with the error |
| an `exec` job is never started | no worker has an exec directory: none serves `exec` |
| high overhead % on the screen | tasks too small for what they carry: raise `--task-ms`, or the kind's units do not track its cost |

## Profiling

`jennifer profile` runs any role under the profiler. For the master, which runs
until stopped, use `--exit-when-done` or `--out`:

```sh
jennifer profile --by=function --top 25 --out master.prof bin/distributed master --headless --exit-when-done
jennifer profile --allocs bin/distributed local wordcount -o input=/tmp/web.txt
```

`--allocs` lists the places that copy compound values; in this code the thing to
watch is any copy of the master's whole state (`state.State`), which should not
appear at all.

## Checks

```sh
sh scripts/check.sh              # format, lint, every test, the end-to-end smoke run
SKIP_SMOKE=1 sh scripts/check.sh # without the smoke run
sh scripts/smoke.sh              # end to end: workers killed and drained, master crashed
```
