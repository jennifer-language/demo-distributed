# distributed

A framework for distributed computing in [Jennifer](https://jennifer-lang.dev/), and a
demo of it. A **master** schedules tasks from priority queues; **workers** find the
master on the local network, take tasks for the queues they serve and return results;
the master combines them into each job's result.

> **Status: under construction.** The scheduler core and the two demo job kinds
> work and can be run in one process (`distributed local`); the networked master and
> workers follow.

## Job kinds

A *kind* is the code for one type of job: how to split it into tasks, how to run a
task, how to combine the results. Two come with the demo:

- **`wordcount`** - word frequencies of a text file, map-reduce style: the master
  cuts the text into slices of whole lines, each task counts one slice.
- **`pi`** - hexadecimal digits of pi from any position, by the
  Bailey-Borwein-Plouffe formula: every block of digits is an independent task.
  Endless unless told how many digits.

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
./bin/distributed local pi -o digits=96       # run a job in this process
./bin/distributed local wordcount -o input=book.txt -o top=10
./bin/distributed --help                      # every option of every role
```

The shared secret is taken from `--token` or the `DISTRIBUTED_TOKEN` environment
variable.

## Development

```sh
sh scripts/check.sh              # the full gate: version, fmt, lint, tests
jennifer test src/cli_test.j     # one suite
```

## Licence

LGPL-3.0-only; see [LICENSE](LICENSE) and [LICENSE.GPL-3.0](LICENSE.GPL-3.0).
