# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.28.0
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

func bytesOf(text as string) {
    return encoding.encode("utf-8", $text);
}

func testQueryAndOfferRoundTrip() {
    testing.assertTrue(isQuery(bytesOf(queryText())));
    testing.assertEqual(
        offeredAddress(bytesOf(offerText(7400)), "10.0.0.5:51000"),
        "10.0.0.5:7400");
    testing.assertEqual(offeredAddress(bytesOf(offerText(9)), "[fe80::1]:51000"), "[fe80::1]:9");
}

func testOtherDatagramsAreIgnored() {
    testing.assertFalse(isQuery(bytesOf(offerText(7400))));
    testing.assertFalse(isQuery(bytesOf("hello")));
    testing.assertFalse(isQuery(bytesOf('{"distributed": "query", "protocol": 99}')));
    def bad as bytes;
    $bad[] = 0xff;
    testing.assertFalse(isQuery($bad));
    testing.assertEqual(offeredAddress(bytesOf(queryText()), "1.2.3.4:5"), "");
    testing.assertEqual(
        offeredAddress(
            bytesOf('{"distributed": "offer", "protocol": ' + "{release.PROTOCOL}" +
                ', "port": 0}'),
            "1.2.3.4:5"),
        "");
    testing.assertEqual(
        offeredAddress(
            bytesOf('{"distributed": "offer", "protocol": ' + "{release.PROTOCOL}" +
                ', "port": "80"}'),
            "1.2.3.4:5"),
        "");
    testing.assertEqual(
        offeredAddress(
            bytesOf('{"distributed": "offer", "protocol": 99, "port": 80}'),
            "1.2.3.4:5"),
        "");
}

func testResponderIsFoundOnLoopback() {
    def sock as net.UDPSocket init net.listenUDP("127.0.0.1:0");
    def addr as string init net.address($sock);
    def port as int init convert.toInt($addr[strings.lastIndexOf($addr, ":") + 1..]);
    def responder as task of int init spawn {
        return serve($sock, 7999);
    };
    def found as list of string init discover($port, 300);
    testing.assertContains($found, "127.0.0.1:7999");
    net.close($sock);
    testing.assertTrue(task.wait($responder) >= 1);
}

func testNobodyAnswering() {
    # A port nothing listens on: discovery returns empty after its window.
    def sock as net.UDPSocket init net.listenUDP("127.0.0.1:0");
    def addr as string init net.address($sock);
    net.close($sock);
    def port as int init convert.toInt($addr[strings.lastIndexOf($addr, ":") + 1..]);
    testing.assertEqual(len(discover($port, 100)), 0);
}
