# distributed - overview

`distributed` spreads computations over several machines. One **master** keeps the
work: it splits each job into tasks, hands them out, and combines the results.
Any number of **workers** find the master on the local network, take tasks, run
them, and send the results back. It is written in Jennifer, and it is meant both as
a demo and as a starting point: the scheduling, networking, persistence and
monitoring are done once, and a new kind of computation is one file.

```
            submit ----------------\
                                    v
   worker A (4 slots) <---->  master  <----> worker B (2 slots)
   worker C (8 slots) <---->  (state, queues, results in var/)
```

## Quick start

On one machine, in three terminals (or anywhere on one network):

```sh
./bin/distributed master                         # terminal 1: the live screen
./bin/distributed worker                         # terminal 2: finds the master
./bin/distributed worker --slots 2               # terminal 3: another one
```

Then submit jobs from anywhere:

```sh
./bin/distributed submit pi -o digits=2000 --wait
./bin/distributed submit wordcount -f input=data/web.txt.gz -o top=10 --wait
./bin/distributed submit sleep -o seconds=3 -o tasks=20
```

`--wait` follows the job and prints its result. The master's screen shows the jobs,
their progress, and the workers; each job's output and result are written to
`var/jobs/<id>/`.

Without a network, a job runs in one process:

```sh
./bin/distributed local pi -o digits=96
```

Requirements: Jennifer 0.28.0 or later, the full `jennifer` binary (networking).

## The kinds

A *kind* is the code for one type of job. Four come with it:

| Kind | Options | What a task does | Shows |
|---|---|---|---|
| `wordcount` | `input` (a text file, upload it with `-f`), `top` | counts the words in a slice of whole lines | moving data to the workers; a large merge |
| `pi` | `start`, `digits` (0: endless) | hexadecimal digits of pi from a position (Bailey-Borwein-Plouffe) | pure computation, tiny payloads, no overhead |
| `sleep` | `seconds` or `ms`, `tasks` (0: endless) | waits | a steady, known workload for trying things out |
| `exec` | `script`, `tasks`, `args` (shell-like quoting, or a JSON list), `timeout` | runs a program from the worker's exec directory, in its own process group, with a minimal environment | real programs; only workers started with `--exec-dir` serve it |

The computing kinds' results are checked against a run in one process
(`distributed local`): the distributed result must be identical.

## Where to read on

- [architecture.md](architecture.md) - how master and workers work: scheduling,
  fairness, task sizing, leases, failures, persistence.
- [writing-a-kind.md](writing-a-kind.md) - a new kind, step by step.
- [operations.md](operations.md) - running it: options, signals, the screen,
  security, profiling.
- [protocol.md](protocol.md) - every message on the wire.
- [storage.md](storage.md) - what is kept where, crash recovery, and adding a
  storage backend.
- [resque.md](resque.md) - draft: the task queues in Redis, with Jennifer's
  `resque` module.
- [../data/README.md](../data/README.md) - the demo text and its licence.
