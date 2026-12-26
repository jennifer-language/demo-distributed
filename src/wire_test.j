# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
# pragma-jennifer-capability: net
#
# White-box tests for wire.j over a real loopback connection. A helper task plays
# the peer: it accepts one connection and runs a script. Run with:
#
#     jennifer test src/wire_test.j

use testing;
use task;
use channel;
use binary;
use strings;
use encoding;

# Accept one connection and echo every message back until the client closes.
func echoPeer(l as net.Listener) {
    return spawn {
        def c as net.Conn init net.accept($l);
        def going as bool init true;
        while ($going) {
            try {
                send($c, receive($c, proto.MAX_FRAME), proto.MAX_FRAME);
            } catch (e) {
                $going = false;
            }
        }
        closeQuietly($c);
        return true;
    };
}

# Accept one connection and write raw bytes to it, then close.
func rawPeer(l as net.Listener, data as bytes) {
    return spawn {
        def c as net.Conn init net.accept($l);
        net.writeBytes($c, $data);
        closeQuietly($c);
        return true;
    };
}

func receiveFrom(data as bytes, cap as int) {
    def l as net.Listener init net.listen("127.0.0.1:0");
    def peer as task of bool init rawPeer($l, $data);
    def c as net.Conn init net.connect(net.address($l));
    defer net.close($l);
    defer closeQuietly($c);
    defer task.wait($peer);
    receive($c, $cap);
}

func header(n as int) {
    def h as bytes;
    $h[] = ($n >> 24) & 0xff;
    $h[] = ($n >> 16) & 0xff;
    $h[] = ($n >> 8) & 0xff;
    $h[] = $n & 0xff;
    return $h;
}

func testMessagesCrossAConnection() {
    def l as net.Listener init net.listen("127.0.0.1:0");
    defer net.close($l);
    def peer as task of bool init echoPeer($l);
    def c as net.Conn init net.connect(net.address($l));
    def big as string init strings.replicate("x", 100000);
    def msgs as list of proto.Msg init [
        proto.Msg.Heartbeat,
        proto.Msg.Lease{queues: ["pi", "wordcount"]},
        proto.Msg.Refused{reason: $big}
    ];
    for (def m in $msgs) {
        testing.assertEqual(ask($c, $m, proto.MAX_FRAME), $m);
    }
    closeQuietly($c);
    testing.assertTrue(task.wait($peer));
}

func testOversizedFrameIsRefusedBeforeReading() {
    testing.assertThrowsArgs("receiveFrom", [header(1000), 999], "limit");
}

func testPeerClosingMidFrameIsClosed() {
    def data as bytes init binary.concat(header(50), encoding.encode("utf-8", '"Heart'));
    testing.assertThrowsArgs("receiveFrom", [$data, proto.MAX_FRAME], "closed");
    testing.assertThrowsArgs("receiveFrom", [binary.make(2), proto.MAX_FRAME], "closed");
}

func testGarbageIsAProtocolError() {
    def data as bytes init binary.concat(header(5), encoding.encode("utf-8", "hello"));
    testing.assertThrowsArgs("receiveFrom", [$data, proto.MAX_FRAME], "proto");
}

func testSendRespectsTheCap() {
    def l as net.Listener init net.listen("127.0.0.1:0");
    defer net.close($l);
    def peer as task of bool init echoPeer($l);
    def c as net.Conn init net.connect(net.address($l));
    def caught as string init "";
    try {
        send($c, proto.Msg.Refused{reason: "far too long"}, 5);
    } catch (e) {
        $caught = $e.kind;
    }
    testing.assertEqual($caught, "limit");
    closeQuietly($c);
    task.wait($peer);
}

# Accept one connection, read one message and never answer.
func silentPeer(l as net.Listener) {
    return spawn {
        def c as net.Conn init net.accept($l);
        try {
            receive($c, proto.MAX_FRAME);
            receive($c, proto.MAX_FRAME);
        } catch (e) {
            closeQuietly($c);
            return true;
        }
        closeQuietly($c);
        return true;
    };
}

func askSilent(waitMs as int) {
    def l as net.Listener init net.listen("127.0.0.1:0");
    defer net.close($l);
    def peer as task of bool init silentPeer($l);
    def c as net.Conn init net.connect(net.address($l));
    defer task.wait($peer);
    defer closeQuietly($c);
    request($c, proto.Msg.Heartbeat, proto.MAX_FRAME, $waitMs);
}

func testRequestGivesUpOnASilentPeer() {
    testing.assertThrowsArgs("askSilent", [200], "timeout");
}

# Accept one connection, hold it without reading until `release` gets a value, then
# close.
func deafPeer(l as net.Listener, release as channel of bool) {
    return spawn {
        def c as net.Conn init net.accept($l);
        channel.recv($release);
        closeQuietly($c);
        return true;
    };
}

# Messages of about a MiB each, to a peer that never reads, until a write times out;
# how many went out.
func sendUntilStalled(c as net.Conn) {
    def big as proto.Msg init proto.Msg.Refused{reason: strings.replicate("x", 1_000_000)};
    def sent as int init 0;
    while ($sent < 1000) {
        sendWithin($c, $big, proto.MAX_FRAME, 200);
        $sent = $sent + 1;
    }
    return $sent;
}

func testSendWithinTimesOutOnAPeerThatDoesNotRead() {
    def l as net.Listener init net.listen("127.0.0.1:0");
    defer net.close($l);
    def release as channel of bool init channel.make(1);
    def peer as task of bool init deafPeer($l, $release);
    def c as net.Conn init net.connect(net.address($l));
    defer closeQuietly($c);
    testing.assertThrowsArgs("sendUntilStalled", [$c], "timeout");
    channel.send($release, true);
    task.wait($peer);
}
