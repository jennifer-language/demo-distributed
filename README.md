# distributed

A framework for distributed computing in [Jennifer](https://jennifer-lang.dev/), and a
demo of it. A **master** schedules tasks from priority queues; **workers** find the
master on the local network, take tasks for the queues they serve and return results;
the master combines them into each job's result.

> **Status: under construction.** The command line is in place; the scheduler, the
> workers and the demo job kinds follow. The design is in [docs/plan.md](docs/plan.md).

## Requirements

Jennifer 0.28.0 or later (a 0.28.0 development build works), the full `jennifer`
binary (networking is not available on `jennifer-tiny`).

## Usage

```sh
./bin/distributed master                      # scheduler with its terminal UI
./bin/distributed worker --slots 4            # finds the master by UDP broadcast
./bin/distributed worker --master 10.0.0.5    # or is told where it is
./bin/distributed submit pi --priority 5      # add a job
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
