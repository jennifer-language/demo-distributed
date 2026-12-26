# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
# pragma-jennifer-capability: net

/**
 * Protocol messages on a TCP connection: `proto` frames written and read whole.
 *
 * A read waits for the 4-byte header, checks the announced length against the cap
 * before reading the body (so a peer cannot make the reader allocate more than the
 * cap), then reads exactly that many bytes. A peer that closes mid-frame is a
 * `"closed"` error, never a partial message.
 * @module wire
 * @author mplx <mplx@jennifer-lang.dev>
 * @license LGPL-3.0-only
 */

use net;

import "./proto.j" as proto;

/**
 * Write one message.
 * @param conn {net.Conn} the connection
 * @param m {proto.Msg} the message
 * @param maxBytes {int} the cap on the frame body
 * @throws {Error} kind "limit" for a message over the cap; the `net` errors of a write
 */
export func send(conn as net.Conn, m as proto.Msg, maxBytes as int) as null {
    net.writeBytes($conn, proto.frame($m, $maxBytes));
}

/**
 * Write one message, taking at most `waitMs` for it; the write deadline is cleared
 * afterwards.
 * @param conn {net.Conn} the connection
 * @param m {proto.Msg} the message
 * @param maxBytes {int} the cap on the frame body
 * @param waitMs {int} the longest the write may take, in milliseconds (at least 1)
 * @throws {Error} as `send`; kind "timeout" when the peer did not take it in time
 */
export func sendWithin(conn as net.Conn, m as proto.Msg, maxBytes as int, waitMs as int) as null {
    net.setWriteDeadline($conn, $waitMs);
    send($conn, $m, $maxBytes);
    net.setWriteDeadline($conn, 0);
}

/**
 * Read one message, waiting for it as long as the connection's read deadline allows.
 * @param conn {net.Conn} the connection
 * @param maxBytes {int} the cap on the frame body
 * @return {proto.Msg} the message
 * @throws {Error} kind "closed" when the peer closes, "timeout" past a read deadline,
 *     "limit" for a frame over the cap, "proto" for a malformed one
 */
export func receive(conn as net.Conn, maxBytes as int) as proto.Msg {
    def n as int init proto.bodyLength(net.readN($conn, proto.HEADER_BYTES), $maxBytes);
    return proto.decode(net.readN($conn, $n));
}

/**
 * Send a request and read the answer.
 * @param conn {net.Conn} the connection
 * @param m {proto.Msg} the request
 * @param maxBytes {int} the cap on either frame
 * @return {proto.Msg} the answer
 */
export func ask(conn as net.Conn, m as proto.Msg, maxBytes as int) as proto.Msg {
    send($conn, $m, $maxBytes);
    return receive($conn, $maxBytes);
}

/**
 * Read one message, waiting at most `waitMs` for all of it; the deadline is cleared
 * afterwards.
 * @param conn {net.Conn} the connection
 * @param maxBytes {int} the cap on the frame body
 * @param waitMs {int} the longest wait, in milliseconds (at least 1)
 * @return {proto.Msg} the message
 * @throws {Error} as `receive`; kind "timeout" when nothing whole arrived in time
 */
export func receiveWithin(conn as net.Conn, maxBytes as int, waitMs as int) as proto.Msg {
    net.setReadDeadline($conn, $waitMs);
    def m as proto.Msg init receive($conn, $maxBytes);
    net.setReadDeadline($conn, 0);
    return $m;
}

/**
 * Send a request and read the answer, waiting at most `waitMs` for it once the
 * request is written.
 * @param conn {net.Conn} the connection
 * @param m {proto.Msg} the request
 * @param maxBytes {int} the cap on either frame
 * @param waitMs {int} the longest wait for the answer, in milliseconds
 * @return {proto.Msg} the answer
 * @throws {Error} as `send` and `receiveWithin`
 */
export func request(conn as net.Conn, m as proto.Msg, maxBytes as int, waitMs as int) as proto.Msg {
    send($conn, $m, $maxBytes);
    return receiveWithin($conn, $maxBytes, $waitMs);
}

/**
 * The peer's side of an opening: read the master's `Challenge`, send `opening` with
 * a fresh nonce and its proof, and read the answer. A `Welcome` is returned only
 * once its proof checks out, so nothing else is sent to a master that has not
 * proved the secret (with no secret, nothing is checked).
 * @param conn {net.Conn} a new connection to the master
 * @param opening {proto.Msg} `Hello`, `Attach` or `Client`; its nonce and proof are filled in
 * @param secret {string} the shared secret, "" for none
 * @return {proto.Msg} the answer: `Welcome`, `Refused`, or whatever else the master sent
 * @throws {Error} kind "auth" for a `Welcome` without the right proof; "proto" when
 *     the first message is no `Challenge`; the errors of `receiveWithin`
 */
export func open(conn as net.Conn, opening as proto.Msg, secret as string) as proto.Msg {
    def first as proto.Msg init receiveWithin($conn, proto.MAX_FRAME, proto.OPENING_MS);
    def masterNonce as string init "";
    match ($first) {
        when Challenge(c) { $masterNonce = $c.nonce; }
        else {
            throw Error{
                kind: "proto",
                message: "proto: expected Challenge, got " + proto.name($first)
            };
        }
    }
    def mine as string init proto.nonce();
    def answer as proto.Msg init request(
        $conn,
        proto.sign($opening, $secret, $masterNonce, $mine),
        proto.MAX_FRAME,
        proto.ANSWER_MS);
    match ($answer) {
        when Welcome(w) {
            if (not proto.checkMasterProof(
                $secret,
                proto.roleOf($opening),
                $masterNonce,
                $mine,
                $w.proof)) {
                throw Error{
                    kind: "auth",
                    message: "wire: the master did not prove the shared secret"
                };
            }
        }
        else {
        }
    }
    return $answer;
}

/**
 * Close a connection, ignoring a failure: for cleanup paths, where the connection
 * may already be gone.
 * @param conn {net.Conn} the connection
 */
export func closeQuietly(conn as net.Conn) as null {
    try {
        net.close($conn);
    } catch (e) {
        return;
    }
}
