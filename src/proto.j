# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0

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
 * **Proof.** Authentication is mutual and bound to the role. Each opening carries the
 * peer's own fresh `nonce`; with a shared secret configured, the peer's `proof` is
 * the hex HMAC-SHA256 of `role|masterNonce|peerNonce` (role "hello", "attach" or
 * "client"), and `Welcome.proof` that of `master|role|masterNonce|peerNonce`, both
 * keyed with the secret. A peer with a secret checks `Welcome.proof` before sending
 * anything else. Without a secret both proofs are "". The secret itself never
 * crosses the network.
 *
 * Socket reading and writing live with the master and worker; this module is pure
 * apart from `nonce`.
 * @module proto
 * @author mplx <mplx@jennifer-lang.dev>
 * @license LGPL-3.0-only
 */

use json;
use hash;
use binary;
use crypto;
use lists;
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
 * Random bytes in a nonce; on the wire it is their lowercase hex, twice as long.
 */
export def const NONCE_BYTES as int init 16;

/**
 * The longest wait a master may ask for (`Idle.retryMs`, `Welcome.heartbeatMs`), in
 * milliseconds.
 */
export def const MAX_WAIT_MS as int init 60000;

/**
 * How long a peer waits for the answer to a request before it counts the connection
 * as lost, in milliseconds. The master answers within 30 s or closes.
 */
export def const ANSWER_MS as int init 40000;

/**
 * How long a peer waits for the master's `Challenge`, in milliseconds; also the
 * master's limit for the opening.
 */
export def const OPENING_MS as int init 10000;

/**
 * The role an opening proves, for `proof`: a worker's control connection.
 */
export def const ROLE_HELLO as string init "hello";

/**
 * The role of a worker's slot connection.
 */
export def const ROLE_ATTACH as string init "attach";

/**
 * The role of a client (`submit`) connection.
 */
export def const ROLE_CLIENT as string init "client";

# Every variant name, checked before a name is used in a JSON pointer.
def const VARIANTS as list of string init [
    "Challenge",
    "Hello",
    "Attach",
    "Client",
    "Welcome",
    "Refused",
    "Heartbeat",
    "Control",
    "Lease",
    "Task",
    "Idle",
    "Result",
    "Failed",
    "Ack",
    "Submit",
    "Accepted",
    "Query",
    "Report",
    "Problem"
];

/**
 * Every message of the protocol. See the module description for who sends which.
 */
export def enum Msg {
    Challenge{protocol as int, nonce as string},
    Hello{
        protocol as int,
        node as string,
        kinds as list of string,
        slots as int,
        nonce as string,
        proof as string
    },
    Attach{protocol as int, nodeId as string, slot as int, nonce as string, proof as string},
    Client{protocol as int, nonce as string, proof as string},
    Welcome{nodeId as string, queues as list of string, heartbeatMs as int, proof as string},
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
export func frame(m as Msg, maxBytes as int) as bytes {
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
export func bodyLength(header as bytes, maxBytes as int) as int {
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
export func decode(body as bytes) as Msg {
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
 * @throws {Error} kind "proto" for an unknown variant, a missing or mistyped field, a
 *     malformed nonce, or a wait out of range
 */
export func fromJson(doc as json.Value) as Msg {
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
    if (not lists.contains(VARIANTS, $name) or $name == "Heartbeat") {
        fail("unknown message \"" + $name + "\"");
    }
    def v as json.Value init json.get($doc, "/" + $name);
    if (json.typeOf($v) != "map") {
        fail($name + ": fields must be an object");
    }
    match ($name) {
        when "Challenge" {
            return Msg.Challenge{
                protocol: intField($doc, $name, "protocol"),
                nonce: nonceField($doc, $name)
            };
        }
        when "Hello" {
            return Msg.Hello{
                protocol: intField($doc, $name, "protocol"),
                node: strField($doc, $name, "node"),
                kinds: strListField($doc, $name, "kinds"),
                slots: intField($doc, $name, "slots"),
                nonce: nonceField($doc, $name),
                proof: strField($doc, $name, "proof")
            };
        }
        when "Attach" {
            return Msg.Attach{
                protocol: intField($doc, $name, "protocol"),
                nodeId: strField($doc, $name, "nodeId"),
                slot: intField($doc, $name, "slot"),
                nonce: nonceField($doc, $name),
                proof: strField($doc, $name, "proof")
            };
        }
        when "Client" {
            return Msg.Client{
                protocol: intField($doc, $name, "protocol"),
                nonce: nonceField($doc, $name),
                proof: strField($doc, $name, "proof")
            };
        }
        when "Welcome" {
            return Msg.Welcome{
                nodeId: strField($doc, $name, "nodeId"),
                queues: strListField($doc, $name, "queues"),
                heartbeatMs: waitField($doc, $name, "heartbeatMs", 0),
                proof: strField($doc, $name, "proof")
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
        when "Idle" { return Msg.Idle{retryMs: waitField($doc, $name, "retryMs", 1)}; }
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
export func name(m as Msg) as string {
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
export func isAction(action as string) as bool {
    for (def a in ACTIONS) {
        if ($a == $action) {
            return true;
        }
    }
    return false;
}

# --- proof of the shared secret -------------------------------------------------

/**
 * A fresh nonce: `NONCE_BYTES` random bytes, lowercase hex.
 * @return {string} the nonce
 */
export func nonce() as string {
    return encoding.toText("hex", crypto.randBytes(NONCE_BYTES));
}

/**
 * Whether `text` has the form of a nonce: `2 * NONCE_BYTES` lowercase hex digits.
 * @param text {string} the candidate
 * @return {bool} true when well-formed
 */
export func isNonce(text as string) as bool {
    if (len($text) != 2 * NONCE_BYTES) {
        return false;
    }
    for (def c in strings.chars($text)) {
        if (not strings.contains("0123456789abcdef", $c)) {
            return false;
        }
    }
    return true;
}

/**
 * A peer's proof of knowing `secret` in this role on this connection; "" when there
 * is no secret.
 * @param secret {string} the shared secret, "" for none
 * @param role {string} `ROLE_HELLO`, `ROLE_ATTACH` or `ROLE_CLIENT`
 * @param masterNonce {string} the nonce from `Challenge`
 * @param peerNonce {string} the peer's nonce from its opening
 * @return {string} hex HMAC-SHA256 of `role|masterNonce|peerNonce`, or ""
 */
export func proof(
    secret as string,
    role as string,
    masterNonce as string,
    peerNonce as string) as string {
    return mac($secret, $role + "|" + $masterNonce + "|" + $peerNonce);
}

/**
 * The master's proof of knowing `secret`, sent in `Welcome`; "" when there is no
 * secret. It differs from every peer proof, so a peer's proof cannot be replayed as
 * the master's.
 * @param secret {string} the shared secret, "" for none
 * @param role {string} the role of the opening it answers
 * @param masterNonce {string} the nonce from `Challenge`
 * @param peerNonce {string} the peer's nonce from its opening
 * @return {string} hex HMAC-SHA256 of `master|role|masterNonce|peerNonce`, or ""
 */
export func masterProof(
    secret as string,
    role as string,
    masterNonce as string,
    peerNonce as string) as string {
    return mac($secret, "master|" + $role + "|" + $masterNonce + "|" + $peerNonce);
}

/**
 * Whether a peer's `given` proof is right, compared in constant time. With no secret
 * configured every proof is accepted.
 * @param secret {string} the shared secret, "" for none
 * @param role {string} the role of the opening
 * @param masterNonce {string} the nonce that was sent
 * @param peerNonce {string} the peer's nonce
 * @param given {string} the peer's proof
 * @return {bool} true when accepted
 */
export func checkProof(
    secret as string,
    role as string,
    masterNonce as string,
    peerNonce as string,
    given as string) as bool {
    if ($secret == "") {
        return true;
    }
    return same(proof($secret, $role, $masterNonce, $peerNonce), $given);
}

/**
 * Whether the master's `Welcome.proof` is right, compared in constant time. With no
 * secret configured every proof is accepted; with one, "" is refused.
 * @param secret {string} the shared secret, "" for none
 * @param role {string} the role of the opening
 * @param masterNonce {string} the nonce from `Challenge`
 * @param peerNonce {string} the peer's own nonce
 * @param given {string} `Welcome.proof`
 * @return {bool} true when accepted
 */
export func checkMasterProof(
    secret as string,
    role as string,
    masterNonce as string,
    peerNonce as string,
    given as string) as bool {
    if ($secret == "") {
        return true;
    }
    return same(masterProof($secret, $role, $masterNonce, $peerNonce), $given);
}

/**
 * The master's proof in a discovery offer, answering the query's nonce; "" when
 * there is no secret.
 * @param secret {string} the shared secret, "" for none
 * @param queryNonce {string} the nonce of the query answered
 * @param port {int} the TCP port the offer names
 * @return {string} hex HMAC-SHA256 of `offer|queryNonce|port`, or ""
 */
export func offerProof(secret as string, queryNonce as string, port as int) as string {
    return mac($secret, "offer|" + $queryNonce + "|{$port}");
}

/**
 * Whether an offer's `given` proof is right, compared in constant time. With no
 * secret configured every proof is accepted; with one, "" is refused.
 * @param secret {string} the shared secret, "" for none
 * @param queryNonce {string} the nonce of this peer's query
 * @param port {int} the TCP port the offer names
 * @param given {string} the offer's proof
 * @return {bool} true when accepted
 */
export func checkOfferProof(
    secret as string,
    queryNonce as string,
    port as int,
    given as string) as bool {
    if ($secret == "") {
        return true;
    }
    return same(offerProof($secret, $queryNonce, $port), $given);
}

/**
 * The role an opening proves.
 * @param opening {Msg} `Hello`, `Attach` or `Client`
 * @return {string} `ROLE_HELLO`, `ROLE_ATTACH` or `ROLE_CLIENT`
 * @throws {Error} kind "proto" for any other message
 */
export func roleOf(opening as Msg) as string {
    match ($opening) {
        when Hello(h) { return ROLE_HELLO; }
        when Attach(a) { return ROLE_ATTACH; }
        when Client(c) { return ROLE_CLIENT; }
        else { fail(name($opening) + " is no opening"); }
    }
}

/**
 * An opening with the peer's nonce and its proof filled in.
 * @param opening {Msg} `Hello`, `Attach` or `Client`; its `nonce` and `proof` are replaced
 * @param secret {string} the shared secret, "" for none
 * @param masterNonce {string} the nonce from `Challenge`
 * @param peerNonce {string} this peer's fresh nonce
 * @return {Msg} the opening to send
 * @throws {Error} kind "proto" for a message that is no opening
 */
export func sign(
    opening as Msg,
    secret as string,
    masterNonce as string,
    peerNonce as string) as Msg {
    def p as string init proof($secret, roleOf($opening), $masterNonce, $peerNonce);
    match ($opening) {
        when Hello(h) {
            return Msg.Hello{
                protocol: $h.protocol,
                node: $h.node,
                kinds: $h.kinds,
                slots: $h.slots,
                nonce: $peerNonce,
                proof: $p
            };
        }
        when Attach(a) {
            return Msg.Attach{
                protocol: $a.protocol,
                nodeId: $a.nodeId,
                slot: $a.slot,
                nonce: $peerNonce,
                proof: $p
            };
        }
        when Client(c) { return Msg.Client{protocol: $c.protocol, nonce: $peerNonce, proof: $p}; }
        else { fail(name($opening) + " is no opening"); }
    }
}

func mac(secret as string, message as string) {
    if ($secret == "") {
        return "";
    }
    return encoding.toText(
        "hex",
        hash.hmac("sha256", encoding.encode("utf-8", $message), encoding.encode("utf-8", $secret)));
}

func same(want as string, given as string) {
    return hash.equal(encoding.encode("utf-8", $want), encoding.encode("utf-8", $given));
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

func nonceField(doc as json.Value, msg as string) {
    def n as string init strField($doc, $msg, "nonce");
    if (not isNonce($n)) {
        fail($msg + ": nonce must be {2 * NONCE_BYTES} lowercase hex digits");
    }
    return $n;
}

# A wait in milliseconds the master asks for: lowest..MAX_WAIT_MS.
func waitField(doc as json.Value, msg as string, name as string, lowest as int) {
    def ms as int init intField($doc, $msg, $name);
    if ($ms < $lowest or $ms > MAX_WAIT_MS) {
        fail($msg + ": " + $name + " must be {$lowest}..{MAX_WAIT_MS}");
    }
    return $ms;
}

func valueField(doc as json.Value, msg as string, name as string) {
    return field.getValue($doc, "/" + $msg + "/" + $name, "proto");
}
