# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.28.0
# pragma-jennifer-capability: net

/**
 * Finding the master on the local network by UDP broadcast.
 *
 * The master answers on its discovery port: a `query` datagram gets an `offer`
 * naming the master's TCP port and protocol version. A worker (or `submit`) that
 * was not told where the master is sends one query to the limited broadcast address
 * and one to loopback, then collects offers for a short window.
 *
 * **Why both.** A broadcast can be refused outright (a container without a
 * broadcast route, a firewall, a missing privilege) and does not always reach a
 * listener on the same machine; loopback finds a master on this machine whatever
 * the network allows. Either may fail; discovery fails only when both find nothing.
 *
 * **Where the master is** comes from the address the offer arrived from; only the
 * port comes from the message, so a responder cannot point anyone at a machine
 * other than its own. A master reached both ways is listed under both addresses;
 * both work.
 *
 * Datagrams are small JSON objects; anything else arriving on the port, including a
 * query for another protocol version, is ignored.
 * @module beacon
 * @author mplx <jennifer@mplx.dev>
 * @license LGPL-3.0-only
 */

use net;
use json;
use strings;
use encoding;

import "./release.j" as release;

/**
 * The limited broadcast address: every host on this link.
 */
export def const BROADCAST_ADDRESS as string init "255.255.255.255";

/**
 * The loopback address, asked alongside the broadcast.
 */
export def const LOOPBACK_ADDRESS as string init "127.0.0.1";

/**
 * How long `discover` listens for offers, in milliseconds.
 */
export def const DISCOVER_MS as int init 700;

# Datagram read size: a query or an offer is well under a hundred bytes.
def const READ_SIZE as int init 1024;

/**
 * Answer discovery queries on a bound UDP socket until it is closed. Run it in its
 * own task; close the socket from elsewhere to stop it.
 * @param sock {net.UDPSocket} the discovery socket, bound by the caller
 * @param tcpPort {int} the master's TCP port, announced in each offer
 * @return {int} how many queries were answered
 */
export func serve(sock as net.UDPSocket, tcpPort as int) {
    def offer as bytes init encoding.encode("utf-8", offerText($tcpPort));
    def answered as int init 0;
    def open as bool init true;
    while ($open) {
        try {
            def d as net.Datagram init net.recvFrom($sock, READ_SIZE);
            if (isQuery($d.data)) {
                sendQuietly($sock, $d.peer, $offer);
                $answered = $answered + 1;
            }
        } catch (e) {
            # Closed (the master stops) or cancelled: either way the responder ends.
            # Anything else on a UDP read is a transient fault; keep answering.
            if ($e.kind == "closed" or $e.kind == "cancelled") {
                $open = false;
            }
        }
    }
    return $answered;
}

/**
 * Look for masters answering on `port`, listening for `timeoutMs`.
 * @param port {int} the discovery port
 * @param timeoutMs {int} how long to collect offers
 * @return {list of string} the masters' TCP addresses (`host:port`), in the order
 *     they answered, without repeats
 */
export func discover(port as int, timeoutMs as int) {
    def sock as net.UDPSocket init net.listenUDP(":0");
    defer closeQuietly($sock);
    enableBroadcast($sock);
    def query as bytes init encoding.encode("utf-8", queryText());
    sendQuietly($sock, BROADCAST_ADDRESS + ":{$port}", $query);
    sendQuietly($sock, LOOPBACK_ADDRESS + ":{$port}", $query);
    def found as list of string;
    net.setReadDeadline($sock, $timeoutMs);
    def listening as bool init true;
    while ($listening) {
        try {
            def d as net.Datagram init net.recvFrom($sock, READ_SIZE);
            def addr as string init offeredAddress($d.data, $d.peer);
            if ($addr != "" and not contains($found, $addr)) {
                $found[] = $addr;
            }
        } catch (e) {
            if ($e.kind == "cancelled") {
                throw $e;
            }
            $listening = false;
        }
    }
    return $found;
}

/**
 * The text of a query datagram.
 * @return {string} the query
 */
export func queryText() {
    def v as json.Value init json.map({"protocol": release.PROTOCOL});
    $v = json.set($v, "/distributed", "query");
    return json.encode($v);
}

/**
 * The text of an offer datagram.
 * @param tcpPort {int} the master's TCP port
 * @return {string} the offer
 */
export func offerText(tcpPort as int) {
    def v as json.Value init json.map({"protocol": release.PROTOCOL, "port": $tcpPort});
    $v = json.set($v, "/distributed", "offer");
    return json.encode($v);
}

/**
 * Whether a datagram is a query of this protocol version.
 * @param raw {bytes} the datagram
 * @return {bool} true for a query
 */
export func isQuery(raw as bytes) {
    def v as json.Value init parse($raw);
    return json.typeOf($v, "/distributed") == "string" and
        json.asString($v, "/distributed") == "query" and
        json.typeOf($v, "/protocol") == "int" and json.asInt($v, "/protocol") == release.PROTOCOL;
}

/**
 * The master address an offer datagram describes: the sender's host and the
 * announced port; "" when the datagram is not a valid offer of this protocol.
 * @param raw {bytes} the datagram
 * @param peer {string} where it came from, `host:port`
 * @return {string} `host:port`, or ""
 */
export func offeredAddress(raw as bytes, peer as string) {
    def v as json.Value init parse($raw);
    if (json.typeOf($v, "/distributed") != "string" or
        json.asString($v, "/distributed") != "offer" or
        json.typeOf($v, "/protocol") != "int" or json.asInt($v, "/protocol") != release.PROTOCOL or
        json.typeOf($v, "/port") != "int") {
        return "";
    }
    def port as int init json.asInt($v, "/port");
    def colon as int init strings.lastIndexOf($peer, ":");
    if ($port < 1 or $port > 65535 or $colon < 1) {
        return "";
    }
    return $peer[..$colon] + ":{$port}";
}

# --- helpers --------------------------------------------------------------------

# A datagram as JSON; anything unreadable becomes null, which matches nothing.
func parse(raw as bytes) {
    def v as json.Value init json.decode("null");
    try {
        $v = json.decode(encoding.decode("utf-8", $raw));
    } catch (e) {
        if ($e.kind == "cancelled") {
            throw $e;
        }
    }
    return $v;
}

# Broadcast may be refused (a container, a missing privilege); the loopback query
# still goes out, so discovery degrades to "this machine only" instead of failing.
func enableBroadcast(sock as net.UDPSocket) {
    try {
        net.setBroadcast($sock, true);
    } catch (e) {
        return;
    }
}

func sendQuietly(sock as net.UDPSocket, peer as string, data as bytes) {
    try {
        net.sendTo($sock, $peer, $data);
    } catch (e) {
        return;
    }
}

func closeQuietly(sock as net.UDPSocket) {
    try {
        net.close($sock);
    } catch (e) {
        return;
    }
}

func contains(xs as list of string, x as string) {
    for (def v in $xs) {
        if ($v == $x) {
            return true;
        }
    }
    return false;
}
