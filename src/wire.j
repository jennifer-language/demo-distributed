# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.28.0
# pragma-jennifer-capability: net

/**
 * Protocol messages on a TCP connection: `proto` frames written and read whole.
 *
 * A read waits for the 4-byte header, checks the announced length against the cap
 * before reading the body (so a peer cannot make the reader allocate more than the
 * cap), then reads exactly that many bytes. A peer that closes mid-frame is a
 * `"closed"` error, never a partial message.
 * @module wire
 * @author mplx <jennifer@mplx.dev>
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
export func send(conn as net.Conn, m as proto.Msg, maxBytes as int) {
    net.writeBytes($conn, proto.frame($m, $maxBytes));
}

/**
 * Read one message, waiting for it as long as the connection's read deadline allows.
 * @param conn {net.Conn} the connection
 * @param maxBytes {int} the cap on the frame body
 * @return {proto.Msg} the message
 * @throws {Error} kind "closed" when the peer closes, "timeout" past a read deadline,
 *     "limit" for a frame over the cap, "proto" for a malformed one
 */
export func receive(conn as net.Conn, maxBytes as int) {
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
export func ask(conn as net.Conn, m as proto.Msg, maxBytes as int) {
    send($conn, $m, $maxBytes);
    return receive($conn, $maxBytes);
}

/**
 * Close a connection, ignoring a failure: for cleanup paths, where the connection
 * may already be gone.
 * @param conn {net.Conn} the connection
 */
export func closeQuietly(conn as net.Conn) {
    try {
        net.close($conn);
    } catch (e) {
        return;
    }
}
