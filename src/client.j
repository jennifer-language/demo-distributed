# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
# pragma-jennifer-capability: net

/**
 * Talking to a master as a client: submit jobs and follow them. What `distributed
 * submit` runs, and the functions a program of your own would use.
 *
 *     def conn as net.Conn init client.connect("10.0.0.5:7400", "");
 *     def id as string init client.submit($conn, "pi", 0, json.map({"digits": 1000}), json.map());
 *     def r as client.JobReport init client.waitFor($conn, $id, 500);
 *
 * Errors: `"client"` for a refusal, a problem the master reports, or a master that
 * does not prove the token; the `net` and `proto` errors of the connection pass
 * through (`"timeout"` for an answer missing for `proto.ANSWER_MS`).
 * @module client
 * @author mplx <mplx@jennifer-lang.dev>
 * @license LGPL-3.0-only
 */

use fs;
use io;
use net;
use json;
use time;
use strings;
use compress;
use encoding;

import "./proto.j" as proto;
import "./wire.j" as wire;
import "./beacon.j" as beacon;
import "./config.j" as config;
import "./release.j" as release;

/**
 * Where a job stands, as the master reports it.
 * @field jobId {string} the job
 * @field kind {string} its kind
 * @field status {string} "Queued", "Running", "Finished", "Failed" or "Cancelled"
 * @field planned {int} tasks planned so far
 * @field done {int} tasks merged
 * @field progress {string} the kind's own progress line
 * @field error {string} why it failed, "" otherwise
 * @field result {json.Value} the final result once finished, null before
 */
export def struct JobReport {
    jobId as string,
    kind as string,
    status as string,
    planned as int,
    done as int,
    progress as string,
    error as string,
    result as json.Value
};

/**
 * How long connecting to a master may take, in milliseconds.
 */
export def const CONNECT_MS as int init 10000;

/**
 * Connect to a master as a client.
 * @param address {string} the master, `host:port`
 * @param secret {string} the shared secret, "" for none
 * @return {net.Conn} the connection, past the handshake
 * @throws {Error} kind "client" when the master refuses or does not prove the
 *     secret; `net` errors when unreachable
 */
export func connect(address as string, secret as string) as net.Conn {
    return connectWithin($address, $secret, CONNECT_MS);
}

# connect, giving the TCP connect at most connectMs.
func connectWithin(address as string, secret as string, connectMs as int) {
    def conn as net.Conn init net.connectWith($address, net.ConnectOptions{timeoutMs: $connectMs});
    errdefer wire.closeQuietly($conn);
    def answer as proto.Msg init proto.Msg.Heartbeat;
    def impostor as bool init false;
    try {
        $answer = wire.open(
            $conn,
            proto.Msg.Client{protocol: release.PROTOCOL, nonce: "", proof: ""},
            $secret);
    } catch (e) {
        if ($e.kind != "auth") {
            throw $e;
        }
        $impostor = true;
    }
    if ($impostor) {
        fail("the master at " + $address +
            " did not prove the token: a different token, or not the master");
    }
    match ($answer) {
        when Welcome(w) { return $conn; }
        when Refused(r) { fail("the master refused: " + $r.reason); }
        else { fail("unexpected answer " + proto.name($answer)); }
    }
}

/**
 * Submit a job.
 * @param conn {net.Conn} a client connection
 * @param kindName {string} the job kind
 * @param priority {int} higher first
 * @param spec {json.Value} the job's options, an object
 * @param files {json.Value} input files to upload, an object of option name to text
 * @return {string} the job id
 * @throws {Error} kind "client" when the master does not accept the job
 */
export func submit(
    conn as net.Conn,
    kindName as string,
    priority as int,
    spec as json.Value,
    files as json.Value) as string {
    def m as proto.Msg init wire.request(
        $conn,
        proto.Msg.Submit{kind: $kindName, priority: $priority, spec: $spec, files: $files},
        proto.MAX_UPLOAD,
        proto.ANSWER_MS);
    match ($m) {
        when Accepted(a) { return $a.jobId; }
        when Problem(p) { fail($p.errorKind + ": " + $p.message); }
        else { fail("unexpected answer " + proto.name($m)); }
    }
}

/**
 * Where a job stands.
 * @param conn {net.Conn} a client connection
 * @param jobId {string} the job
 * @return {JobReport} the report
 * @throws {Error} kind "client" for an unknown job
 */
export func query(conn as net.Conn, jobId as string) as JobReport {
    def m as proto.Msg init wire.request(
        $conn,
        proto.Msg.Query{jobId: $jobId},
        proto.MAX_FRAME,
        proto.ANSWER_MS);
    match ($m) {
        when Report(r) {
            return JobReport{
                jobId: $r.jobId,
                kind: $r.kind,
                status: $r.status,
                planned: $r.planned,
                done: $r.done,
                progress: $r.progress,
                error: $r.error,
                result: $r.result
            };
        }
        when Problem(p) { fail($p.errorKind + ": " + $p.message); }
        else { fail("unexpected answer " + proto.name($m)); }
    }
}

/**
 * Whether a job is still queued or running.
 * @param r {JobReport} the report
 * @return {bool} true while open
 */
export func isOpen(r as JobReport) as bool {
    return $r.status == "Queued" or $r.status == "Running";
}

/**
 * Ask about a job every `intervalMs` until it ends.
 * @param conn {net.Conn} a client connection
 * @param jobId {string} the job
 * @param intervalMs {int} the time between two questions
 * @return {JobReport} the final report
 */
export func waitFor(conn as net.Conn, jobId as string, intervalMs as int) as JobReport {
    def r as JobReport init query($conn, $jobId);
    while (isOpen($r)) {
        time.sleep(time.fromMilliseconds($intervalMs));
        $r = query($conn, $jobId);
    }
    return $r;
}

/**
 * A file's text for upload; a `.gz` file is unpacked first.
 * @param p {string} the local path
 * @return {string} the text
 * @throws {Error} kind "client" for a file that is missing or not UTF-8 text
 */
export func readUpload(p as string) as string {
    if (not fs.isFile($p)) {
        fail("no file " + $p);
    }
    def data as bytes init fs.readBytes($p);
    if (strings.endsWith($p, ".gz")) {
        $data = compress.unpack("gzip", $data);
    }
    def text as string init "";
    def problem as string init "";
    try {
        $text = encoding.decode("utf-8", $data);
    } catch (e) {
        $problem = $e.message;
    }
    if ($problem != "") {
        fail($p + " is not UTF-8 text: " + $problem);
    }
    return $text;
}

/**
 * `distributed submit`: submit one job, print its id, and with `wait` follow it to
 * the end and print its result.
 * @param c {config.SubmitConfig} the configuration
 * @return {int} the exit status: 0 once submitted (with `wait`: once finished), 1 otherwise
 */
export func main(c as config.SubmitConfig) as int {
    def code as int init 1;
    try {
        $code = submitAndFollow($c);
    } catch (e) {
        if ($e.kind == "cancelled") {
            throw $e;
        }
        io.eprintf("%s submit: %s: %s\n", release.NAME, $e.kind, $e.message);
    }
    return $code;
}

func submitAndFollow(c as config.SubmitConfig) {
    def files as json.Value init json.map();
    for (def key in $c.files) {
        $files = json.set($files, "/" + $key, readUpload($c.files[$key]));
    }
    def found as list of string init [$c.master];
    if ($c.master == "") {
        $found = beacon.discover($c.discoveryPort, beacon.DISCOVER_MS, $c.token);
        if (len($found) == 0) {
            fail("no master answered on discovery port {$c.discoveryPort}; give one with --master");
        }
    }
    def picked as Picked init pick($found, $c.token);
    def address as string init $picked.address;
    def conn as net.Conn init $picked.conn;
    defer wire.closeQuietly($conn);
    def id as string init submit($conn, $c.kind, $c.priority, json.map($c.options), $files);
    io.printf("%s\n", $id);
    if (not $c.wait) {
        return 0;
    }
    def r as JobReport init follow($address, $c.token, $conn, $id);
    if ($r.status != "Finished") {
        io.eprintf("%s %s: %s\n", $id, $r.status, $r.error);
        return 1;
    }
    io.printf("%s\n", json.encodePretty($r.result));
    return 0;
}

# A master found by discovery and connected to.
def struct Picked {
    address as string,
    conn as net.Conn
};

# Connect to the first of the addresses that answers and proves the token; the last
# error when none does.
func pick(addresses as list of string, secret as string) {
    def last as string init "";
    for (def a in $addresses) {
        try {
            return Picked{address: $a, conn: connect($a, $secret)};
        } catch (e) {
            if ($e.kind == "cancelled" or len($addresses) == 1) {
                throw $e;
            }
            $last = $a + ": " + $e.kind + ": " + $e.message;
        }
    }
    fail("no master that answered discovery could be used; last: " + $last);
}

/**
 * How long `submit --wait` keeps trying to reach a master that went away (a
 * restart) before giving up, in milliseconds.
 */
export def const RECONNECT_MS as int init 60000;

# Follow a job to its end, printing progress to stderr as it changes. A lost
# connection (the master restarting) is reconnected for up to RECONNECT_MS; the job
# continues on the restarted master under the same id.
func follow(address as string, secret as string, conn as net.Conn, jobId as string) {
    def last as string init "";
    while (true) {
        def got as Polled init poll($conn, $jobId);
        if (not $got.ok) {
            wire.closeQuietly($conn);
            io.eprintf("%s lost the master, reconnecting\n", $jobId);
            $conn = reconnect($address, $secret);
            continue;
        }
        def r as JobReport init $got.report;
        if (not isOpen($r)) {
            wire.closeQuietly($conn);
            return $r;
        }
        def line as string init "{$r.status}: {$r.done}/{$r.planned} tasks, {$r.progress}";
        if ($line != $last) {
            io.eprintf("%s %s\n", $jobId, $line);
            $last = $line;
        }
        time.sleep(time.fromMilliseconds(500));
    }
}

# One query: the report, or ok false when the connection is gone.
def struct Polled {
    ok as bool,
    report as JobReport
};

func poll(conn as net.Conn, jobId as string) {
    def r as JobReport;
    try {
        $r = query($conn, $jobId);
    } catch (e) {
        if ($e.kind == "cancelled" or $e.kind == "client") {
            throw $e;
        }
        return Polled{ok: false, report: $r};
    }
    return Polled{ok: true, report: $r};
}

# Connect again within RECONNECT_MS of wall-clock time, connect attempts included.
func reconnect(address as string, secret as string) {
    def deadline as int init nowMs() + RECONNECT_MS;
    while (nowMs() < $deadline) {
        time.sleep(time.fromMilliseconds(500));
        def left as int init $deadline - nowMs();
        if ($left < 1) {
            break;
        }
        def conn as net.Conn;
        def ok as bool init true;
        try {
            $conn = connectWithin($address, $secret, minimum($left, CONNECT_MS));
        } catch (e) {
            if ($e.kind == "cancelled" or $e.kind == "client") {
                throw $e;
            }
            $ok = false;
        }
        if ($ok) {
            return $conn;
        }
    }
    fail("lost the master at " + $address + " and could not reach it again");
}

func minimum(a as int, b as int) {
    if ($a < $b) {
        return $a;
    }
    return $b;
}

func nowMs() {
    return time.unixMilliseconds(time.now());
}

func fail(msg as string) {
    throw Error{kind: "client", message: $msg};
}
