#!/bin/sh
# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
#
# End-to-end runs of the real program on loopback: a master, workers found by
# discovery, and jobs submitted from the command line, checked against the same jobs
# run in one process (`distributed local`). In order:
#
#   0. sleep tasks shared by the workers' slots, and exec running a script from the
#      workers' exec directory
#   1. wordcount over the World English Bible (uploaded with the job) on two workers
#   2. pi, with one worker killed (SIGKILL) in the middle: nothing lost, nothing twice
#   3. a worker drained with SIGINT: finishes what it holds, exits 0
#   4. the master killed (SIGKILL) during a job and restarted: the job ends with the
#      same digits, `submit --wait` following it across the restart
#   5. pi's measured overhead stays under OVERHEAD_MAX percent
#
#     sh scripts/smoke.sh
#
# JENNIFER picks the interpreter. SMOKE_SLOW multiplies every timeout (a slow CI host);
# a foreground command (submit, local) that runs past DIST_LIMIT seconds fails the run.
# Everything runs in a temporary directory, removed at the end; on a failure its logs
# are printed first.

set -u
here=$(dirname "$0")
cd "$here/.." || exit 1
root=$(pwd)
jennifer=${JENNIFER:-jennifer}
slow=${SMOKE_SLOW:-1}
OVERHEAD_MAX=${OVERHEAD_MAX:-10}
DIST_LIMIT=${DIST_LIMIT:-180}

tmp=$(mktemp -d)
base=$((20000 + $$ % 20000))
port=$base
dport=$((base + 1))
pids=""

cleanup() {
    for p in $pids; do
        kill -9 "$p" 2>/dev/null
    done
    rm -rf "$tmp"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*"
    for f in "$tmp"/*.log; do
        [ -f "$f" ] || continue
        echo "---- $(basename "$f")"
        tail -n 30 "$f"
    done
    exit 1
}

say() {
    echo "== $*"
}

# A foreground run, stopped (status 124) past DIST_LIMIT seconds.
dist() {
    timeout "$((DIST_LIMIT * slow))" "$jennifer" run "$root/bin/distributed" "$@"
}

# Run in the background, logging to $tmp/NAME.log; the PID lands in $last.
spawn() {
    name=$1
    shift
    # The interpreter itself, not a shell function: $! must be the process to signal.
    "$jennifer" run "$root/bin/distributed" "$@" >>"$tmp/$name.log" 2>&1 &
    last=$!
    pids="$pids $last"
}

# wait_gone PID SECONDS: wait for a process to end; its exit status in $status.
wait_gone() {
    limit=$(($2 * slow * 10))
    n=0
    while kill -0 "$1" 2>/dev/null; do
        n=$((n + 1))
        [ "$n" -gt "$limit" ] && return 1
        sleep 0.1
    done
    wait "$1"
    status=$?
    return 0
}

# wait_for SECONDS COMMAND...: retry a check until it holds.
wait_for() {
    limit=$(($1 * slow * 10))
    shift
    n=0
    until "$@" >/dev/null 2>&1; do
        n=$((n + 1))
        [ "$n" -gt "$limit" ] && return 1
        sleep 0.1
    done
    return 0
}

logged() {
    grep -q "$2" "$tmp/$1.log"
}

# job_running OUTFILE: the job whose id `submit` printed first into OUTFILE runs.
job_running() {
    job=$(head -n1 "$1" 2>/dev/null)
    [ -n "$job" ] && grep -q "job=$job status=Running" "$tmp/master.log"
}

size_is() {
    [ -f "$1" ] && [ "$(wc -c <"$1")" -eq "$2" ]
}

start_master() {
    spawn master master -d "$tmp/var" -p "$port" --discovery-port "$dport" --headless --persist-ms 200
    master=$last
    wait_for 15 logged master "master listening" || fail "the master did not start"
}

start_worker() {
    spawn "$1" worker --discovery-port "$dport" -s "$2" -n "$1" --exec-dir "$tmp/bin"
    eval "$1=$last"
    wait_for 15 logged "$1" "joined" || fail "worker $1 did not join"
}

say "interpreter: $("$jennifer" version), ports $port/$dport"
# The exec kind's directory: one script, printing its task index.
mkdir -p "$tmp/bin"
printf '#!/bin/sh\necho "run $1 of $2: $3"\n' >"$tmp/bin/hello.sh"
chmod 755 "$tmp/bin/hello.sh"
start_master
start_worker w1 2
start_worker w2 2

# --- 0. sleep: four slots share eight half-second tasks ------------------------------
say "sleep: 8 tasks of 500 ms on 4 slots"
dist submit sleep -m "127.0.0.1:$port" -o ms=500 -o tasks=8 -w >"$tmp/sleep.out" 2>>"$tmp/submit.log" || fail "submit sleep"
grep -q '"sleptMs": 4000' "$tmp/sleep.out" || fail "sleep: unexpected result"
echo "   8 tasks, 4000 ms slept in all"

# --- 0b. exec: a script from the workers' exec directory -----------------------------
say "exec: hello.sh, 4 runs"
dist submit exec -m "127.0.0.1:$port" -o script=hello.sh -o tasks=4 -o args=hi -w >"$tmp/exec.out" 2>>"$tmp/submit.log" ||
    fail "submit exec"
id=$(head -n1 "$tmp/exec.out")
printf 'run 0 of 4: hi\nrun 1 of 4: hi\nrun 2 of 4: hi\nrun 3 of 4: hi\n' >"$tmp/exec.ref"
wait_for 5 size_is "$tmp/var/jobs/$id/output.txt" "$(wc -c <"$tmp/exec.ref")" || fail "exec output incomplete"
cmp -s "$tmp/var/jobs/$id/output.txt" "$tmp/exec.ref" || fail "exec: unexpected output"
echo "   4 runs, their output in task order"

# --- 1. wordcount over the corpus --------------------------------------------------
say "wordcount over data/web.txt.gz"
gunzip -c data/web.txt.gz >"$tmp/web.txt"
dist local wordcount -o input="$tmp/web.txt" -o top=20 >"$tmp/wc.ref" || fail "local wordcount"
dist submit wordcount -m "127.0.0.1:$port" -f input=data/web.txt.gz -o top=20 -w >"$tmp/wc.out" 2>>"$tmp/submit.log" ||
    fail "submit wordcount"
tail -n +2 "$tmp/wc.out" | cmp -s - "$tmp/wc.ref" || fail "wordcount: the distributed result differs from the local one"
echo "   $(grep -m1 '"words"' "$tmp/wc.ref" | tr -d ' ,') words, same result distributed and local"

# --- 2. pi with a worker killed mid-job ---------------------------------------------
say "pi, killing worker w1 mid-job (the shell reports the kill)"
dist local pi -o digits=1800 -O "$tmp/pi.ref" >/dev/null || fail "local pi"
"$jennifer" run "$root/bin/distributed" submit pi -m "127.0.0.1:$port" -o digits=1800 -w >"$tmp/pi.out" 2>"$tmp/pi.log" &
submit=$!
pids="$pids $submit"
wait_for 20 job_running "$tmp/pi.out" || fail "the pi job did not start"
sleep 1
kill -9 "$w1"
wait_for 10 logged master "node left" || fail "the master did not notice worker w1 leaving"
wait_gone "$submit" 120 || fail "the pi job did not finish"
[ "$status" -eq 0 ] || fail "submit pi exited $status"
id=$(head -n1 "$tmp/pi.out")
wait_for 5 size_is "$tmp/var/jobs/$id/output.txt" 1800 || fail "pi output incomplete"
cmp -s "$tmp/var/jobs/$id/output.txt" "$tmp/pi.ref" || fail "pi: the digits differ from the local run"
echo "   1800 digits, identical to the local run, after losing a worker"

# --- 3. drain a worker ---------------------------------------------------------------
say "draining worker w2 with SIGINT"
kill -INT "$w2"
wait_gone "$w2" 30 || fail "worker w2 did not drain"
[ "$status" -eq 0 ] || fail "worker w2 exited $status"
logged w2 "drained, leaving" || fail "worker w2 did not report draining"

# --- 4. master crash and restart -------------------------------------------------------
say "killing the master mid-job and restarting it (the shell reports the kill)"
start_worker w3 2
dist local pi -o start=600 -o digits=1200 -O "$tmp/pi2.ref" >/dev/null || fail "local pi"
"$jennifer" run "$root/bin/distributed" submit pi -m "127.0.0.1:$port" -o start=600 -o digits=1200 -w \
    >"$tmp/pi2.out" 2>"$tmp/pi2.log" &
submit=$!
pids="$pids $submit"
wait_for 20 job_running "$tmp/pi2.out" || fail "the second pi job did not start"
sleep 2
kill -9 "$master"
sleep 0.5
start_master
wait_for 20 logged master "state restored" || fail "the master did not restore its state"
wait_gone "$submit" 180 || fail "the second pi job did not finish after the restart"
[ "$status" -eq 0 ] || fail "submit pi (restart) exited $status"
id=$(head -n1 "$tmp/pi2.out")
wait_for 5 size_is "$tmp/var/jobs/$id/output.txt" 1200 || fail "pi output after restart incomplete"
cmp -s "$tmp/var/jobs/$id/output.txt" "$tmp/pi2.ref" || fail "pi after restart: the digits differ from the local run"
logged pi2 "lost the master, reconnecting" || fail "submit did not see the restart"
echo "   1200 digits from position 600, identical to the local run, across a master crash"

# --- 5. overhead -----------------------------------------------------------------------
say "pi overhead"
"$jennifer" run scripts/overhead.j "$tmp/var/state.json" pi "$OVERHEAD_MAX" || fail "pi overhead"

# --- the end ---------------------------------------------------------------------------
kill -INT "$w3"
wait_gone "$w3" 30 || fail "worker w3 did not stop"
kill -TERM "$master"
wait_gone "$master" 15 || fail "the master did not stop"
[ "$status" -eq 0 ] || fail "the master exited $status"
say "smoke passed"
