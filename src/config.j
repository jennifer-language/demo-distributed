# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0

/**
 * The configuration of each role, and its defaults: what `cli` builds from the
 * command line and `master`, `worker` and `client` run with. A module of its own
 * so the roles can take their configuration without importing the command line.
 * @module config
 * @author mplx <mplx@jennifer-lang.dev>
 * @license LGPL-3.0-only
 */

/**
 * The master's default TCP port for workers and `submit`.
 */
export def const DEFAULT_PORT as int init 7400;

/**
 * The default UDP port the master answers discovery queries on.
 */
export def const DEFAULT_DISCOVERY_PORT as int init 7401;

/**
 * The master's default data directory, relative to the working directory.
 */
export def const DEFAULT_DATA_DIR as string init "var";

/**
 * The default upper bound, in milliseconds, between two saves of the master's state.
 */
export def const DEFAULT_PERSIST_MS as int init 500;

/**
 * The default target duration of one task, in milliseconds. Tasks are sized so that
 * compute time dominates the fixed per-task overhead.
 */
export def const DEFAULT_TASK_MS as int init 2000;

/**
 * The default seconds of waiting per priority level a job gains (aging): ten minutes,
 * so waiting lifts a low priority over time without blurring the levels.
 */
export def const DEFAULT_AGING_S as int init 600;

/**
 * The most slots one worker may run.
 */
export def const MAX_SLOTS as int init 1024;

/**
 * The range a job's priority must lie in, both ends included. Higher runs first.
 */
export def const MIN_PRIORITY as int init -100;

/**
 * The upper end of the priority range.
 */
export def const MAX_PRIORITY as int init 100;

/**
 * The environment variable holding the shared secret when `--token` is not given.
 */
export def const TOKEN_ENV as string init "DISTRIBUTED_TOKEN";

/**
 * How a master is run.
 * @field dataDir {string} where state, job inputs and results are kept
 * @field port {int} TCP port for workers and `submit`; 0 picks a free one
 * @field discoveryPort {int} UDP port answering discovery; 0 turns discovery off
 * @field headless {bool} log lines instead of the full-screen UI
 * @field exitWhenDone {bool} stop once no job is queued or running
 * @field persistMs {int} upper bound between two state saves, milliseconds
 * @field taskMs {int} target duration of one task, milliseconds
 * @field agingS {int} seconds of waiting per priority level a job gains; 0 is no aging
 * @field token {string} shared secret workers must prove; "" for none
 */
export def struct MasterConfig {
    dataDir as string,
    port as int,
    discoveryPort as int,
    headless as bool,
    exitWhenDone as bool,
    persistMs as int,
    taskMs as int,
    agingS as int,
    token as string
};

/**
 * How a worker is run.
 * @field master {string} the master's `host:port`; "" to discover it
 * @field slots {int} tasks run at once; 0 means one per CPU
 * @field queues {list of string} the queues to serve; empty means every kind built in
 * @field name {string} the node name shown on the master; "" for the host name
 * @field discoveryPort {int} UDP port discovery queries are sent to
 * @field token {string} shared secret; "" for none
 * @field verbose {int} what to log about tasks: 0 nothing, 1 each task received,
 *     2 also each task finished, 3 also payloads and results (shortened)
 * @field execDir {string} the only directory the `exec` kind runs programs from;
 *     "" for none (the worker then does not serve `exec`)
 */
export def struct WorkerConfig {
    master as string,
    slots as int,
    queues as list of string,
    name as string,
    discoveryPort as int,
    token as string,
    verbose as int,
    execDir as string
};

/**
 * One job to submit.
 * @field kind {string} the job kind, which is also its queue
 * @field priority {int} higher runs first, within `MIN_PRIORITY`..`MAX_PRIORITY`
 * @field options {map of string to string} the kind's own options, from `--option key=value`
 * @field files {map of string to string} files to upload, option name to local path,
 *     from `--file key=path`; the master stores each and sets the option to its copy
 * @field wait {bool} wait for the job to end and print its result
 * @field master {string} the master's `host:port`; "" to discover it
 * @field discoveryPort {int} UDP port discovery queries are sent to
 * @field token {string} shared secret; "" for none
 */
export def struct SubmitConfig {
    kind as string,
    priority as int,
    options as map of string to string,
    files as map of string to string,
    wait as bool,
    master as string,
    discoveryPort as int,
    token as string
};

/**
 * A job run in this process (`distributed local`).
 * @field kind {string} the job kind
 * @field options {map of string to string} the kind's options, from `--option key=value`
 * @field units {int} size budget per task, 0 for the kind's default
 * @field maxTasks {int} stop after this many tasks, 0 for no limit
 * @field output {string} file for the job's output text; "" prints it to stdout
 */
export def struct LocalConfig {
    kind as string,
    options as map of string to string,
    units as int,
    maxTasks as int,
    output as string
};
