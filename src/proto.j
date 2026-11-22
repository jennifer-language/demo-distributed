# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.28.0

/**
 * The wire protocol between the master and its peers (workers, their slots, and
 * `submit`): messages, frames, and the shared-secret proof.
 *
 * **Frames.** A frame is a 4-byte big-endian length followed by that many bytes of
 * UTF-8 JSON. The length is at least 1 and at most the reader's cap (`MAX_FRAME` by
 * default); a larger one is refused before anything is read into memory.
 *
 * **Messages.** Every message is one variant of the `Msg` enum, and its JSON is
 * what `json.encode` makes of the variant: `{"Lease": {"queues": ["pi"]}}`, or the
 * bare name for a variant without fields (`"Heartbeat"`). Decoding is strict: an
 * unknown variant, a missing field or a field of the wrong type is a `"proto"`
 * error. Fields the decoder does not know are ignored.
 *
 * **Conversations.** Every connection starts with the master sending `Challenge`.
 * The peer answers with one of three openings, each carrying `proof`:
 *
 *     Hello   a worker's control connection   -> Welcome | Refused
 *     Attach  one of that worker's slots       -> Welcome | Refused
 *     Client  a submitter                      -> Welcome | Refused
 *
 * then, on a control connection: `Heartbeat` and `Control` from the worker, `Control`
 * from the master; on a slot connection: `Lease` -> `Task` | `Idle`, `Result` |
 * `Failed` -> `Ack`; on a client connection: `Submit` -> `Accepted` | `Problem`, and
 * `Query` -> `Report` | `Problem` (a job's progress and, once finished, its result).
 * `Problem` answers any request the master cannot serve.
 *
 * **Uploads.** `Submit.files` is an object of input files, name to UTF-8 text. The
 * master stores each in the job's input directory and sets the job option of the
 * same name to the stored file's path, so a kind reading `-o input=...` reads the
 * upload. Client connections take frames up to `MAX_UPLOAD`; everything else is
 * capped at `MAX_FRAME`.
 *
 * **Proof.** With a shared secret configured, `proof` is the hex HMAC-SHA256 of the
 * challenge's nonce keyed with the secret; without one it is "". The secret itself
 * never crosses the network.
 *
 * Socket reading and writing live with the master and worker; this module is pure
 * apart from `nonce`.
 * @module proto
 * @author mplx <jennifer@mplx.dev>
 * @license LGPL-3.0-only
 */

use json;
use hash;
use binary;
use crypto;
use strings;
use encoding;

import "./field.j" as field;

/**
 * Bytes in a frame header.
 */
export def const HEADER_BYTES as int init 4;

/**
 * The default cap on one frame's body, 4 MiB.
 */
export def const MAX_FRAME as int init 4_194_304;

/**
 * The cap on one frame from a client (`submit`), which may carry input files: 64 MiB.
 */
export def const MAX_UPLOAD as int init 67_108_864;

/**
 * The actions a `Control` message may carry.
 */
export def const ACTIONS as list of string init ["pause", "resume", "drain", "leave"];

/**
 * Every message of the protocol. See the module description for who sends which.
 */
export def enum Msg {
    Challenge{protocol as int, nonce as string},
    Hello{protocol as int, node as string, kinds as list of string, slots as int, proof as string},
    Attach{protocol as int, nodeId as string, slot as int, proof as string},
    Client{protocol as int, proof as string},
    Welcome{nodeId as string, queues as list of string, heartbeatMs as int},
    Refused{reason as string},
    Heartbeat,
    Control{action as string},
    Lease{queues as list of string},
    Task{taskId as string, jobId as string, kind as string, index as int, payload as json.Value},
    Idle{retryMs as int},
    Result{taskId as string, result as json.Value, units as int, computeMs as int},
    Failed{taskId as string, errorKind as string, message as string},
    Ack{accepted as bool},
    Submit{kind as string, priority as int, spec as json.Value, files as json.Value},
    Accepted{jobId as string},
    Query{jobId as string},
    Report{
        jobId as string,
        kind as string,
        status as string,
        planned as int,
        done as int,
        progress as string,
        error as string,
        result as json.Value
    },
    Problem{errorKind as string, message as string}
};

# --- frames ---------------------------------------------------------------------

/**
 * A message as one frame: header and JSON body.
 * @param m {Msg} the message
 * @param maxBytes {int} the cap on the body; `MAX_FRAME` is the default
 * @return {bytes} the frame
 * @throws {Error} kind "limit" when the body is larger than `maxBytes`
 */
export func frame(m as Msg, maxBytes as int) {
    def body as bytes init encoding.encode("utf-8", json.encode($m));
    def n as int init len($body);
    if ($n > $maxBytes) {
        throw Error{
            kind: "limit",
            message: "proto: frame of {$n} bytes is over the {$maxBytes}-byte cap"
        };
    }
    def out as bytes;
    $out[] = ($n >> 24) & 0xff;
    $out[] = ($n >> 16) & 0xff;
    $out[] = ($n >> 8) & 0xff;
    $out[] = $n & 0xff;
    return binary.concat($out, $body);
}

/**
 * The body length a frame header announces.
 * @param header {bytes} exactly `HEADER_BYTES` bytes
 * @param maxBytes {int} the cap on the body
 * @return {int} the body length, 1..`maxBytes`
 * @throws {Error} kind "proto" for a malformed header or an empty body; "limit" over the cap
 */
export func bodyLength(header as bytes, maxBytes as int) {
    if (len($header) != HEADER_BYTES) {
        fail("frame header of " + num(len($header)) + " bytes, expected " + num(HEADER_BYTES));
    }
    def n as int init ($header[0] << 24) | ($header[1] << 16) | ($header[2] << 8) | $header[3];
    if ($n == 0) {
        fail("empty frame");
    }
    if ($n > $maxBytes) {
        throw Error{
            kind: "limit",
            message: "proto: frame of {$n} bytes is over the {$maxBytes}-byte cap"
        };
    }
    return $n;
}

/**
 * Decode a frame body into a message.
 * @param body {bytes} the body, without its header
 * @return {Msg} the message
 * @throws {Error} kind "proto" for anything but a well-formed message; "limit" passed on
 */
export func decode(body as bytes) {
    def text as string;
    def doc as json.Value;
    try {
        $text = encoding.decode("utf-8", $body);
        $doc = json.decode($text);
    } catch (e) {
        if ($e.kind == "limit") {
            throw $e;
        }
        fail("malformed body: " + $e.message);
    }
    return fromJson($doc);
}

/**
 * Decode a message from its JSON document: the half of `decode` after the bytes.
 * @param doc {json.Value} the document
 * @return {Msg} the message
 * @throws {Error} kind "proto" for an unknown variant or a missing or mistyped field
 */
export func fromJson(doc as json.Value) {
    if (json.typeOf($doc) == "string") {
        def bare as string init json.asString($doc);
        if ($bare == "Heartbeat") {
            return Msg.Heartbeat;
        }
        fail("unknown message \"" + $bare + "\"");
    }
    if (json.typeOf($doc) != "map" or json.length($doc) != 1) {
        fail("a message is an object with exactly one member");
    }
    def name as string init json.keys($doc)[0];
    def v as json.Value init json.get($doc, "/" + $name);
    if (json.typeOf($v) != "map") {
        fail($name + ": fields must be an object");
    }
    match ($name) {
        when "Challenge" {
            return Msg.Challenge{
                protocol: intField($doc, $name, "protocol"),
                nonce: strField($doc, $name, "nonce")
            };
        }
        when "Hello" {
            return Msg.Hello{
                protocol: intField($doc, $name, "protocol"),
                node: strField($doc, $name, "node"),
                kinds: strListField($doc, $name, "kinds"),
                slots: intField($doc, $name, "slots"),
                proof: strField($doc, $name, "proof")
            };
        }
        when "Attach" {
            return Msg.Attach{
                protocol: intField($doc, $name, "protocol"),
                nodeId: strField($doc, $name, "nodeId"),
                slot: intField($doc, $name, "slot"),
                proof: strField($doc, $name, "proof")
            };
        }
        when "Client" {
            return Msg.Client{
                protocol: intField($doc, $name, "protocol"),
                proof: strField($doc, $name, "proof")
            };
        }
        when "Welcome" {
            return Msg.Welcome{
                nodeId: strField($doc, $name, "nodeId"),
                queues: strListField($doc, $name, "queues"),
                heartbeatMs: intField($doc, $name, "heartbeatMs")
            };
        }
        when "Refused" { return Msg.Refused{reason: strField($doc, $name, "reason")}; }
        when "Control" {
            def action as string init strField($doc, $name, "action");
            if (not isAction($action)) {
                fail("Control: unknown action \"" + $action + "\"");
            }
            return Msg.Control{action: $action};
        }
        when "Lease" { return Msg.Lease{queues: strListField($doc, $name, "queues")}; }
        when "Task" {
            return Msg.Task{
                taskId: strField($doc, $name, "taskId"),
                jobId: strField($doc, $name, "jobId"),
                kind: strField($doc, $name, "kind"),
                index: intField($doc, $name, "index"),
                payload: valueField($doc, $name, "payload")
            };
        }
        when "Idle" { return Msg.Idle{retryMs: intField($doc, $name, "retryMs")}; }
        when "Result" {
            return Msg.Result{
                taskId: strField($doc, $name, "taskId"),
                result: valueField($doc, $name, "result"),
                units: intField($doc, $name, "units"),
                computeMs: intField($doc, $name, "computeMs")
            };
        }
        when "Failed" {
            return Msg.Failed{
                taskId: strField($doc, $name, "taskId"),
                errorKind: strField($doc, $name, "errorKind"),
                message: strField($doc, $name, "message")
            };
        }
        when "Ack" { return Msg.Ack{accepted: boolField($doc, $name, "accepted")}; }
        when "Submit" {
            return Msg.Submit{
                kind: strField($doc, $name, "kind"),
                priority: intField($doc, $name, "priority"),
                spec: valueField($doc, $name, "spec"),
                files: filesField($doc, $name, "files")
            };
        }
        when "Accepted" { return Msg.Accepted{jobId: strField($doc, $name, "jobId")}; }
        when "Query" { return Msg.Query{jobId: strField($doc, $name, "jobId")}; }
        when "Report" {
            return Msg.Report{
                jobId: strField($doc, $name, "jobId"),
                kind: strField($doc, $name, "kind"),
                status: strField($doc, $name, "status"),
                planned: intField($doc, $name, "planned"),
                done: intField($doc, $name, "done"),
                progress: strField($doc, $name, "progress"),
                error: strField($doc, $name, "error"),
                result: valueField($doc, $name, "result")
            };
        }
        when "Problem" {
            return Msg.Problem{
                errorKind: strField($doc, $name, "errorKind"),
                message: strField($doc, $name, "message")
            };
        }
    }
    fail("unknown message \"" + $name + "\"");
}

/**
 * The variant name of a message, for logs and error messages.
 * @param m {Msg} the message
 * @return {string} the name, e.g. "Lease"
 */
export func name(m as Msg) {
    def text as string init json.encode($m);
    if (strings.startsWith($text, "\"")) {
        return $text[1..len($text) - 1];
    }
    return $text[2..strings.indexOf($text, "\":")];
}

/**
 * Whether `action` is one a `Control` message may carry.
 * @param action {string} the candidate
 * @return {bool} true for one of `ACTIONS`
 */
export func isAction(action as string) {
    for (def a in ACTIONS) {
        if ($a == $action) {
            return true;
        }
    }
    return false;
}

# --- proof of the shared secret -------------------------------------------------

/**
 * A fresh challenge nonce: 16 random bytes, hex.
 * @return {string} the nonce
 */
export func nonce() {
    return encoding.toText("hex", crypto.randBytes(16));
}

/**
 * The proof of knowing `secret` for this `nonce`; "" when there is no secret.
 * @param secret {string} the shared secret, "" for none
 * @param challenge {string} the nonce from `Challenge`
 * @return {string} hex HMAC-SHA256, or ""
 */
export func proof(secret as string, challenge as string) {
    if ($secret == "") {
        return "";
    }
    def mac as bytes init hash.hmac(
        "sha256",
        encoding.encode("utf-8", $challenge),
        encoding.encode("utf-8", $secret));
    return encoding.toText("hex", $mac);
}

/**
 * Whether `given` proves knowledge of `secret` for this nonce, compared in constant
 * time. With no secret configured every proof is accepted.
 * @param secret {string} the shared secret, "" for none
 * @param challenge {string} the nonce that was sent
 * @param given {string} the peer's proof
 * @return {bool} true when accepted
 */
export func checkProof(secret as string, challenge as string, given as string) {
    if ($secret == "") {
        return true;
    }
    return hash.equal(
        encoding.encode("utf-8", proof($secret, $challenge)),
        encoding.encode("utf-8", $given));
}

# --- helpers --------------------------------------------------------------------

func fail(msg as string) {
    throw Error{kind: "proto", message: "proto: " + $msg};
}

func num(n as int) {
    return "{$n}";
}

func strField(doc as json.Value, msg as string, name as string) {
    return field.getString($doc, "/" + $msg + "/" + $name, "proto");
}

func intField(doc as json.Value, msg as string, name as string) {
    return field.getInt($doc, "/" + $msg + "/" + $name, "proto");
}

func boolField(doc as json.Value, msg as string, name as string) {
    return field.getBool($doc, "/" + $msg + "/" + $name, "proto");
}

func strListField(doc as json.Value, msg as string, name as string) {
    return field.getStrings($doc, "/" + $msg + "/" + $name, "proto");
}

func filesField(doc as json.Value, msg as string, name as string) {
    def files as json.Value init field.getValue($doc, "/" + $msg + "/" + $name, "proto");
    if (json.typeOf($files) != "map") {
        fail($msg + ": files must be an object of name to text");
    }
    for (def k in json.keys($files)) {
        if (json.typeOf($files, "/" + pointerToken($k)) != "string") {
            fail($msg + ": file " + $k + " must be text");
        }
    }
    return $files;
}

func pointerToken(key as string) {
    return strings.replace(strings.replace($key, "~", "~0"), "/", "~1");
}

func valueField(doc as json.Value, msg as string, name as string) {
    return field.getValue($doc, "/" + $msg + "/" + $name, "proto");
}
