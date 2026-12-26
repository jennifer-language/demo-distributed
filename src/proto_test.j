# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
#
# White-box tests for proto.j: every message survives a frame round trip, frame
# headers are checked against the cap, decoding refuses malformed input, and the
# shared-secret proof accepts exactly the right answer. Run with:
#
#     jennifer test src/proto_test.j

use testing;
use json;
use binary;
use encoding;
use math;
use strings;

# --- helpers --------------------------------------------------------------------

def const N1 as string init "00112233445566778899aabbccddeeff";
def const N2 as string init "ffeeddccbbaa99887766554433221100";

func roundTrip(m as Msg) {
    def f as bytes init frame($m, MAX_FRAME);
    def n as int init bodyLength($f[..HEADER_BYTES], MAX_FRAME);
    testing.assertEqual($n, len($f) - HEADER_BYTES);
    return decode($f[HEADER_BYTES..]);
}

func decodeText(text as string) {
    return decode(encoding.encode("utf-8", $text));
}

func header(n as int) {
    def h as bytes;
    $h[] = ($n >> 24) & 0xff;
    $h[] = ($n >> 16) & 0xff;
    $h[] = ($n >> 8) & 0xff;
    $h[] = $n & 0xff;
    return $h;
}

func lengthOf(n as int, cap as int) {
    return bodyLength(header($n), $cap);
}

func shortHeader() {
    bodyLength(binary.make(3), MAX_FRAME);
}

func frameOverCap() {
    frame(Msg.Refused{reason: "this reason is longer than ten bytes"}, 10);
}

func invalidUtf8() {
    def b as bytes;
    $b[] = 0xff;
    $b[] = 0xfe;
    decode($b);
}

func everyMessage() {
    def payload as json.Value init json.decode('{"lo": 1, "hi": [2, 3], "s": "é"}');
    return [
        Msg.Challenge{protocol: 1, nonce: N1},
        Msg.Hello{
            protocol: 1,
            node: "w1",
            kinds: ["pi@1.0.0", "wordcount@1.0.0"],
            slots: 4,
            nonce: N2,
            proof: ""
        },
        Msg.Attach{protocol: 1, nodeId: "n1", slot: 2, nonce: N2, proof: "ff"},
        Msg.Client{protocol: 1, nonce: N2, proof: ""},
        Msg.Welcome{nodeId: "n1", queues: ["pi"], heartbeatMs: 2000, proof: "ab"},
        Msg.Refused{reason: "bad proof"},
        Msg.Heartbeat,
        Msg.Control{action: "drain"},
        Msg.Lease{queues: []},
        Msg.Task{taskId: "j1.0", jobId: "j1", kind: "pi", index: 0, payload: $payload},
        Msg.Idle{retryMs: 250},
        Msg.Result{taskId: "j1.0", result: json.decode("null"), units: 8, computeMs: 1500},
        Msg.Failed{taskId: "j1.0", errorKind: "limit", message: "too big"},
        Msg.Ack{accepted: false},
        Msg.Submit{
            kind: "pi",
            priority: -5,
            spec: json.map(),
            files: json.decode('{"input": "text"}')
        },
        Msg.Accepted{jobId: "j7"},
        Msg.Query{jobId: "j7"},
        Msg.Report{
            jobId: "j7",
            kind: "pi",
            status: "Running",
            planned: 9,
            done: 4,
            progress: "4 of 9",
            error: "",
            result: json.decode("null")
        },
        Msg.Problem{errorKind: "state", message: "unknown kind"}
    ];
}

# --- frames and round trips -----------------------------------------------------

func testEveryMessageRoundTrips() {
    def all as list of Msg init everyMessage();
    testing.assertEqual(len($all), 19);
    for (def m in $all) {
        testing.assertEqual(roundTrip($m), $m);
    }
}

func testWireFormatIsTheEnumEncoding() {
    def f as bytes init frame(Msg.Lease{queues: ["pi"]}, MAX_FRAME);
    testing.assertEqual(
        encoding.decode("utf-8", $f[HEADER_BYTES..]),
        '{"Lease":{"queues":["pi"]}}');
    def h as bytes init frame(Msg.Heartbeat, MAX_FRAME);
    testing.assertEqual(encoding.decode("utf-8", $h[HEADER_BYTES..]), '"Heartbeat"');
}

func testHeaderIsBigEndian() {
    testing.assertEqual(lengthOf(0x01020304, math.MAX_INT), 0x01020304);
    def f as bytes init frame(Msg.Heartbeat, MAX_FRAME);
    testing.assertEqual($f[..HEADER_BYTES], header(11));
}

func testBodyLengthCap() {
    testing.assertEqual(lengthOf(MAX_FRAME, MAX_FRAME), MAX_FRAME);
    testing.assertThrowsArgs("lengthOf", [MAX_FRAME + 1, MAX_FRAME], "limit");
    testing.assertThrowsArgs("lengthOf", [0, MAX_FRAME], "proto");
    testing.assertThrows("shortHeader", "proto");
}

func testFrameCap() {
    testing.assertThrows("frameOverCap", "limit");
}

func testNameOfMessage() {
    testing.assertEqual(name(Msg.Heartbeat), "Heartbeat");
    testing.assertEqual(name(Msg.Lease{queues: ["a"]}), "Lease");
    testing.assertEqual(name(Msg.Problem{errorKind: "x", message: "\":"}), "Problem");
}

# --- strict decoding ------------------------------------------------------------

func testDecodeRefusesMalformedInput() {
    testing.assertThrows("invalidUtf8", "proto");
    testing.assertThrowsArgs("decodeText", ['{'], "proto");
    testing.assertThrowsArgs("decodeText", ["42"], "proto");
    testing.assertThrowsArgs("decodeText", ['"Bye"'], "proto");
    testing.assertThrowsArgs("decodeText", ['{}'], "proto");
    testing.assertThrowsArgs(
        "decodeText",
        ['{"Ack": {"accepted": true}, "Idle": {"retryMs": 1}}'],
        "proto");
    testing.assertThrowsArgs("decodeText", ['{"Nope": {}}'], "proto");
    testing.assertThrowsArgs("decodeText", ['{"Ack": true}'], "proto");
    # Names that are no JSON pointer token, and the bare-only Heartbeat as an object.
    testing.assertThrowsArgs("decodeText", ['{"a/b": {}}'], "proto");
    testing.assertThrowsArgs("decodeText", ['{"a~b": {}}'], "proto");
    testing.assertThrowsArgs("decodeText", ['{"": {}}'], "proto");
    testing.assertThrowsArgs("decodeText", ['{"Heartbeat": {}}'], "proto");
}

func testDecodeRefusesIntegersPastInt64() {
    testing.assertThrowsArgs(
        "decodeText",
        ['{"Idle": {"retryMs": 99999999999999999999}}'],
        "proto");
    testing.assertThrowsArgs(
        "decodeText",
        [
            '{"Task": {"taskId": "a", "jobId": "j", "kind": "k", "index": -99999999999999999999, ' +
                '"payload": null}}'
        ],
        "proto");
}

func testDecodeBoundsTheWaitsAMasterAsksFor() {
    testing.assertThrowsArgs("decodeText", ['{"Idle": {"retryMs": 0}}'], "proto");
    testing.assertThrowsArgs("decodeText", ['{"Idle": {"retryMs": -5}}'], "proto");
    testing.assertThrowsArgs(
        "decodeText",
        ['{"Idle": {"retryMs": ' + "{MAX_WAIT_MS + 1}" + '}}'],
        "proto");
    testing.assertEqual(
        decodeText('{"Idle": {"retryMs": ' + "{MAX_WAIT_MS}" + '}}'),
        Msg.Idle{retryMs: MAX_WAIT_MS});
    testing.assertThrowsArgs(
        "decodeText",
        ['{"Welcome": {"nodeId": "", "queues": [], "heartbeatMs": -1, "proof": ""}}'],
        "proto");
}

func testDecodeChecksNonces() {
    testing.assertThrowsArgs(
        "decodeText",
        ['{"Challenge": {"protocol": 2, "nonce": "00"}}'],
        "proto");
    testing.assertThrowsArgs(
        "decodeText",
        ['{"Challenge": {"protocol": 2, "nonce": "' + strings.upper(N1) + '"}}'],
        "proto");
    testing.assertThrowsArgs(
        "decodeText",
        ['{"Client": {"protocol": 2, "nonce": "' + N1 + 'x", "proof": ""}}'],
        "proto");
    testing.assertThrowsArgs("decodeText", ['{"Client": {"protocol": 2, "proof": ""}}'], "proto");
    testing.assertEqual(
        decodeText('{"Client": {"protocol": 2, "nonce": "' + N1 + '", "proof": ""}}'),
        Msg.Client{protocol: 2, nonce: N1, proof: ""});
}

func testDecodeRefusesMissingOrMistypedFields() {
    testing.assertThrowsArgs("decodeText", ['{"Ack": {}}'], "proto");
    testing.assertThrowsArgs("decodeText", ['{"Ack": {"accepted": 1}}'], "proto");
    testing.assertThrowsArgs("decodeText", ['{"Idle": {"retryMs": 1.5}}'], "proto");
    testing.assertThrowsArgs("decodeText", ['{"Lease": {"queues": "pi"}}'], "proto");
    testing.assertThrowsArgs("decodeText", ['{"Lease": {"queues": ["pi", 2]}}'], "proto");
    testing.assertThrowsArgs(
        "decodeText",
        ['{"Task": {"taskId": "a", "jobId": "j", "kind": "k", "index": 0}}'],
        "proto");
}

func testDecodeRefusesUnknownControlAction() {
    testing.assertThrowsArgs("decodeText", ['{"Control": {"action": "explode"}}'], "proto");
}

func testDecodeIgnoresUnknownFields() {
    testing.assertEqual(decodeText('{"Idle": {"retryMs": 5, "extra": [1]}}'), Msg.Idle{retryMs: 5});
}

func testPayloadMayBeAnyJson() {
    def m as Msg init decodeText('{"Submit": {"kind": "pi", "priority": 0, "spec": null, ' +
        '"files": {}}}');
    match ($m) {
        when Submit(s) { testing.assertTrue(json.isNull($s.spec)); }
        else { testing.assertEqual(name($m), "Submit"); }
    }
}

# --- proof ----------------------------------------------------------------------

func testProofIsEmptyWithoutSecret() {
    testing.assertEqual(proof("", ROLE_HELLO, N1, N2), "");
    testing.assertEqual(masterProof("", ROLE_HELLO, N1, N2), "");
    testing.assertTrue(checkProof("", ROLE_HELLO, N1, N2, "anything"));
    testing.assertTrue(checkMasterProof("", ROLE_HELLO, N1, N2, ""));
}

func testProofIsHmacSha256Hex() {
    # Known answers, computed with Python's hmac: key "Jefe", data
    # "hello|N1|N2" and "master|hello|N1|N2".
    testing.assertEqual(
        proof("Jefe", ROLE_HELLO, N1, N2),
        "992cea07d3e9480e7c84fb19424eb2071bb83f3930cc1fcf78e997c036f2387d");
    testing.assertEqual(
        masterProof("Jefe", ROLE_HELLO, N1, N2),
        "b3dfb38f6d8cb05a58f065c0f71c74aea436277239a80994b7fcb6d591467615");
}

func testCheckProof() {
    def n as string init nonce();
    def p as string init nonce();
    testing.assertEqual(len($n), 2 * NONCE_BYTES);
    testing.assertTrue(isNonce($n));
    def good as string init proof("s3cret", ROLE_CLIENT, $n, $p);
    testing.assertTrue(checkProof("s3cret", ROLE_CLIENT, $n, $p, $good));
    testing.assertFalse(checkProof(
        "s3cret",
        ROLE_CLIENT,
        $n,
        $p,
        proof("other", ROLE_CLIENT, $n, $p)));
    testing.assertFalse(checkProof(
        "s3cret",
        ROLE_CLIENT,
        $n,
        $p,
        proof("s3cret", ROLE_CLIENT, nonce(), $p)));
    testing.assertFalse(checkProof(
        "s3cret",
        ROLE_CLIENT,
        $n,
        $p,
        proof("s3cret", ROLE_CLIENT, $n, nonce())));
    testing.assertFalse(checkProof("s3cret", ROLE_CLIENT, $n, $p, ""));
}

func testProofsAreBoundToTheRole() {
    def n as string init nonce();
    def p as string init nonce();
    # A worker's Hello proof is no Client proof (the relay attack), and no peer proof
    # passes as the master's.
    def hello as string init proof("s3cret", ROLE_HELLO, $n, $p);
    testing.assertFalse(checkProof("s3cret", ROLE_CLIENT, $n, $p, $hello));
    testing.assertFalse(checkProof("s3cret", ROLE_ATTACH, $n, $p, $hello));
    testing.assertFalse(checkMasterProof("s3cret", ROLE_HELLO, $n, $p, $hello));
    def master as string init masterProof("s3cret", ROLE_HELLO, $n, $p);
    testing.assertTrue(checkMasterProof("s3cret", ROLE_HELLO, $n, $p, $master));
    testing.assertFalse(checkMasterProof("s3cret", ROLE_CLIENT, $n, $p, $master));
    testing.assertFalse(checkMasterProof("s3cret", ROLE_HELLO, $n, $p, ""));
}

func testNoncesDiffer() {
    testing.assertNotEqual(nonce(), nonce());
    testing.assertFalse(isNonce(""));
    testing.assertFalse(isNonce(strings.replicate("g", 2 * NONCE_BYTES)));
}

func testIsAction() {
    for (def a in ACTIONS) {
        testing.assertTrue(isAction($a));
    }
    testing.assertFalse(isAction("Pause"));
}

func testSubmitFilesMustBeTextByName() {
    testing.assertThrowsArgs(
        "decodeText",
        ['{"Submit": {"kind": "k", "priority": 0, "spec": {}, "files": []}}'],
        "proto");
    testing.assertThrowsArgs(
        "decodeText",
        ['{"Submit": {"kind": "k", "priority": 0, "spec": {}, "files": {"a": 1}}}'],
        "proto");
}
