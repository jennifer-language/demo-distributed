#!/usr/bin/env -S jennifer run
# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
#
# Print a kind's measured overhead from a master's saved state, and fail when it is
# above a ceiling (used by scripts/smoke.sh):
#
#     jennifer run scripts/overhead.j var/state.json pi 10
#
# Overhead is the time from lease to result beyond the worker's compute time, as a
# percentage of the whole; the master measures it per kind (results from the
# leaseholder only). Exit status 1 when it is above the ceiling, or nothing was
# measured.

use io;
use os;
use fs;
use json;
use convert;
use math;

def argv as list of string init os.ARGS;
if (len($argv) != 4) {
    io.eprintf("usage: jennifer run scripts/overhead.j STATE_FILE KIND MAX_PERCENT\n");
    exit 2;
}
def doc as json.Value init json.decode(fs.readString($argv[1]));
def ptr as string init "/state/stats/" + $argv[2];
if (not json.has($doc, $ptr) or json.asInt($doc, $ptr + "/tasks") == 0) {
    io.eprintf("no measurements for kind %s\n", $argv[2]);
    exit 1;
}
def tasks as int init json.asInt($doc, $ptr + "/tasks");
def compute as int init json.asInt($doc, $ptr + "/computeMs");
def overhead as int init json.asInt($doc, $ptr + "/overheadMs");
def share as float init 100.0 *
    convert.toFloat($overhead) / convert.toFloat(math.max(1, $compute + $overhead));
io.printf(
    "%s: %d tasks, %d ms compute, %d ms overhead, %f|prec=1%% overhead\n",
    $argv[2],
    $tasks,
    $compute,
    $overhead,
    $share);
if ($share > convert.toFloat(convert.toInt($argv[3]))) {
    io.eprintf("overhead above the ceiling of %s%%\n", $argv[3]);
    exit 1;
}
