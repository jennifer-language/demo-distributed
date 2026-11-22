# distributed

A framework for distributed computing in [Jennifer](https://jennifer-lang.dev/), and a
demo of it. A **master** schedules tasks from priority queues; **workers** find the
master on the local network, take tasks for the queues they serve and return results;
the master combines them into each job's result.

> **Status: under construction.** Master (with its terminal UI), workers, job
> submission and the demo corpus work; profiling and the docs follow.

## Job kinds

A *kind* is the code for one type of job: how to split it into tasks, how to run a
task, how to combine the results. Three come with the demo:

- **`wordcount`** - word frequencies of a text file, map-reduce style: the master
  cuts the text into slices of whole lines, each task counts one slice.
- **`pi`** - hexadecimal digits of pi from any position, by the
  Bailey-Borwein-Plouffe formula: every block of digits is an independent task.
  Endless unless told how many digits.
- **`sleep`** - tasks that just wait a set time (`-o seconds=5` or `-o ms=250`,
  `-o tasks=20`, 0 for endless): a steady workload for trying out the cluster.

A new kind is one file in `src/kinds/` registered in `src/kinds.j`; `src/kind.j`
describes the six functions it provides.

## Requirements

Jennifer 0.28.0 or later (a 0.28.0 development build works), the full `jennifer`
binary (networking is not available on `jennifer-tiny`).

## Usage

```sh
./bin/distributed master                      # scheduler with its terminal UI
./bin/distributed worker --slots 4            # finds the master by UDP broadcast
./bin/distributed worker --master 10.0.0.5    # or is told where it is
./bin/distributed submit pi --priority 5      # add a job
./bin/distributed submit pi -o digits=1000 --wait     # ... and wait for its result
./bin/distributed submit wordcount -f input=data/web.txt.gz -o top=20 -w   # the demo corpus
./bin/distributed local pi -o digits=96       # run a job in this process
./bin/distributed local wordcount -o input=book.txt -o top=10
./bin/distributed --help                      # every option of every role
```

Workers find the master by UDP broadcast (port 7401) unless given `--master`; the
master serves on TCP port 7400. A worker runs one task per slot (`--slots`, one per
CPU by default). Stop a worker with Ctrl-C: it finishes the tasks it holds, then
leaves; a second Ctrl-C leaves at once. The master keeps its state in `var/` (or
`--data`) and picks up where it stopped after a restart; each job's output and
result are in `var/jobs/<id>/`. A worker run with `-v` logs each task it receives,
`-vv` also each one it finishes, `-vvv` also their contents.

Jobs of a higher priority go first; a job gains one priority level per minute it
waits. Jobs of the same level share the workers' slots, taking turns, so a long or
endless job never holds up a later one of the same priority. Each task is sized from
measurement to take about two seconds (`--task-ms` on the master).

In a terminal the master shows a live screen: totals, each kind's throughput and
overhead, the jobs with their progress, and the nodes. `tab` switches between the
job and node lists, up/down selects; on a node `p` pauses or resumes, `d` drains,
`l` makes it leave; on a job `x` cancels, `+`/`-` change its priority; `c` clears
ended jobs and gone nodes from the lists (their files stay); `q` quits.
Its log then goes to `var/master.log`. With `--headless`, or when not on a terminal,
it logs lines to stderr instead.

The shared secret is taken from `--token` or the `DISTRIBUTED_TOKEN` environment
variable.

The demo corpus, `data/web.txt.gz`, is the World English Bible (public domain; see
[data/README.md](data/README.md) for its source and how it was made).

## Development

```sh
sh scripts/check.sh              # the full gate: version, fmt, lint, tests, smoke
SKIP_SMOKE=1 sh scripts/check.sh # the same without the end-to-end run
sh scripts/smoke.sh              # end to end: workers killed, drained, master crashed
jennifer test src/cli_test.j     # one suite
```

## Licence

LGPL-3.0-only; see [LICENSE](LICENSE) and [LICENSE.GPL-3.0](LICENSE.GPL-3.0).
