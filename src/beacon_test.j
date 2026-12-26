# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
# pragma-jennifer-capability: net
#
# White-box tests for beacon.j: datagram parsing, and a real responder on an
# ephemeral port found through the loopback query (which works even where a
# broadcast route does not). Run with:
#
#     jennifer test src/beacon_test.j

use testing;
use task;
use convert;
use time;

func bytesOf(text as string) {
    return encoding.encode("utf-8", $text);
}

def const N1 as string init "00112233445566778899aabbccddeeff";
def const N2 as string init "ffeeddccbbaa99887766554433221100";

func testQueryAndOfferRoundTrip() {
    testing.assertEqual(queryNonce(bytesOf(queryText(N1))), N1);
    testing.assertEqual(
        offeredAddress(bytesOf(offerText(7400, "")), "10.0.0.5:51000", N1, ""),
        "10.0.0.5:7400");
    testing.assertEqual(
        offeredAddress(bytesOf(offerText(9, "")), "[fe80::1]:51000", N1, ""),
        "[fe80::1]:9");
}

func testOfferProofs() {
    def good as bytes init bytesOf(offerText(7400, proto.offerProof("s3cret", N1, 7400)));
    testing.assertEqual(offeredAddress($good, "10.0.0.5:1", N1, "s3cret"), "10.0.0.5:7400");
    # Without a token the proof is not looked at.
    testing.assertEqual(offeredAddress($good, "10.0.0.5:1", N1, ""), "10.0.0.5:7400");
    # Another query's nonce, another port, another secret, none at all: ignored.
    testing.assertEqual(offeredAddress($good, "10.0.0.5:1", N2, "s3cret"), "");
    testing.assertEqual(offeredAddress($good, "10.0.0.5:1", N1, "other"), "");
    def moved as bytes init bytesOf(offerText(7401, proto.offerProof("s3cret", N1, 7400)));
    testing.assertEqual(offeredAddress($moved, "10.0.0.5:1", N1, "s3cret"), "");
    testing.assertEqual(
        offeredAddress(bytesOf(offerText(7400, "")), "10.0.0.5:1", N1, "s3cret"),
        "");
    # An offer without a proof field is malformed even without a token.
    def bare as string init '{"distributed": "offer", "protocol": ' + "{release.PROTOCOL}" +
        ', "port": 80}';
    testing.assertEqual(offeredAddress(bytesOf($bare), "1.2.3.4:5", N1, ""), "");
}

func testOtherDatagramsAreIgnored() {
    testing.assertEqual(queryNonce(bytesOf(offerText(7400, ""))), "");
    testing.assertEqual(queryNonce(bytesOf("hello")), "");
    testing.assertEqual(
        queryNonce(bytesOf('{"distributed": "query", "protocol": 99, "nonce": "' + N1 + '"}')),
        "");
    # A query of this version without a nonce, or with a malformed one.
    def v as string init "{release.PROTOCOL}";
    testing.assertEqual(
        queryNonce(bytesOf('{"distributed": "query", "protocol": ' + $v + '}')),
        "");
    testing.assertEqual(
        queryNonce(bytesOf('{"distributed": "query", "protocol": ' + $v + ', "nonce": "abc"}')),
        "");
    testing.assertEqual(
        queryNonce(
            bytesOf(
                '{"distributed": "query", "protocol": ' + $v + ', "nonce": "' +
                    strings.upper(N1) + '"}')),
        "");
    def bad as bytes;
    $bad[] = 0xff;
    testing.assertEqual(queryNonce($bad), "");
    testing.assertEqual(offeredAddress(bytesOf(queryText(N1)), "1.2.3.4:5", N1, ""), "");
    testing.assertEqual(
        offeredAddress(
            bytesOf('{"distributed": "offer", "protocol": ' + $v + ', "port": 0, "proof": ""}'),
            "1.2.3.4:5",
            N1,
            ""),
        "");
    testing.assertEqual(
        offeredAddress(
            bytesOf('{"distributed": "offer", "protocol": ' + $v + ', "port": "80", "proof": ""}'),
            "1.2.3.4:5",
            N1,
            ""),
        "");
    testing.assertEqual(
        offeredAddress(
            bytesOf('{"distributed": "offer", "protocol": 99, "port": 80, "proof": ""}'),
            "1.2.3.4:5",
            N1,
            ""),
        "");
}

func portOf(sock as net.UDPSocket) {
    def addr as string init net.address($sock);
    return convert.toInt($addr[strings.lastIndexOf($addr, ":") + 1..]);
}

func answering(sock as net.UDPSocket, tcpPort as int, secret as string) {
    return spawn {
        return serve($sock, $tcpPort, $secret);
    };
}

func testResponderIsFoundOnLoopback() {
    def sock as net.UDPSocket init net.listenUDP("127.0.0.1:0");
    def responder as task of int init answering($sock, 7999, "");
    def found as list of string init discover(portOf($sock), 300, "");
    testing.assertContains($found, "127.0.0.1:7999");
    net.close($sock);
    testing.assertTrue(task.wait($responder) >= 1);
}

func testWithATokenOnlyAProvedOfferCounts() {
    def sock as net.UDPSocket init net.listenUDP("127.0.0.1:0");
    def responder as task of int init answering($sock, 7999, "s3cret");
    testing.assertContains(discover(portOf($sock), 300, "s3cret"), "127.0.0.1:7999");
    testing.assertEqual(len(discover(portOf($sock), 300, "other")), 0);
    net.close($sock);
    testing.assertTrue(task.wait($responder) >= 2);
}

# A responder without the secret answers at once; the peer with a token ignores it and
# keeps listening, so the master answering after it is still found.
func testAForgedOfferDoesNotHideTheMaster() {
    def sock as net.UDPSocket init net.listenUDP("127.0.0.1:0");
    def forger as task of int init spawn {
        return forge($sock);
    };
    def found as list of string init discover(portOf($sock), 400, "s3cret");
    testing.assertEqual($found, ["127.0.0.1:7999"]);
    net.close($sock);
    task.wait($forger);
}

# Answer one query with an unproved offer for port 6666, then, 100 ms later, with a
# proved one for 7999.
func forge(sock as net.UDPSocket) {
    def d as net.Datagram init net.recvFrom($sock, 1024);
    def nonce as string init queryNonce($d.data);
    net.sendTo($sock, $d.peer, bytesOf(offerText(6666, "")));
    net.sendTo($sock, $d.peer, bytesOf(offerText(6667, proto.offerProof("other", $nonce, 6667))));
    time.sleep(time.fromMilliseconds(100));
    net.sendTo($sock, $d.peer, bytesOf(offerText(7999, proto.offerProof("s3cret", $nonce, 7999))));
    return 0;
}

func testNobodyAnswering() {
    # A port nothing listens on: discovery returns empty after its window.
    def sock as net.UDPSocket init net.listenUDP("127.0.0.1:0");
    def port as int init portOf($sock);
    net.close($sock);
    testing.assertEqual(len(discover($port, 100, "")), 0);
}
