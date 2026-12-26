# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
#
# White-box tests for field.j. Run with:
#
#     jennifer test src/field_test.j

use testing;

def const DOC as string init '{"s": "x", "i": 3, "f": 1.5, "b": true, "l": ["a", "b"], ' +
    '"m": {"k": null}, "bad": [1], "huge": 99999999999999999999}';

func read(kindOf as string, ptr as string) {
    def doc as json.Value init json.decode(DOC);
    match ($kindOf) {
        when "string" { getString($doc, $ptr, "test"); }
        when "int" { getInt($doc, $ptr, "test"); }
        when "float" { getFloat($doc, $ptr, "test"); }
        when "bool" { getBool($doc, $ptr, "test"); }
        when "strings" { getStrings($doc, $ptr, "test"); }
        when "value" { getValue($doc, $ptr, "test"); }
        when "list" { getLength($doc, $ptr, "list", "test"); }
    }
}

func testReadsEachType() {
    def doc as json.Value init json.decode(DOC);
    testing.assertEqual(getString($doc, "/s", "test"), "x");
    testing.assertEqual(getInt($doc, "/i", "test"), 3);
    testing.assertEqual(getFloat($doc, "/f", "test"), 1.5);
    testing.assertEqual(getFloat($doc, "/i", "test"), 3.0);
    testing.assertTrue(getBool($doc, "/b", "test"));
    testing.assertEqual(getStrings($doc, "/l", "test"), ["a", "b"]);
    testing.assertTrue(json.isNull(getValue($doc, "/m/k", "test")));
    testing.assertEqual(getLength($doc, "/m", "map", "test"), 1);
}

func testMissingOrMistypedThrowsTheCallersKind() {
    testing.assertThrowsArgs("read", ["string", "/nope"], "test");
    testing.assertThrowsArgs("read", ["string", "/i"], "test");
    testing.assertThrowsArgs("read", ["int", "/f"], "test");
    testing.assertThrowsArgs("read", ["float", "/s"], "test");
    testing.assertThrowsArgs("read", ["bool", "/s"], "test");
    testing.assertThrowsArgs("read", ["strings", "/bad"], "test");
    testing.assertThrowsArgs("read", ["strings", "/s"], "test");
    testing.assertThrowsArgs("read", ["value", "/m/x"], "test");
    testing.assertThrowsArgs("read", ["list", "/m"], "test");
    testing.assertThrowsArgs("read", ["int", "/huge"], "test");
}

func testMessageNamesThePointer() {
    def msg as string init "";
    try {
        getInt(json.decode(DOC), "/m/k", "state");
    } catch (e) {
        $msg = $e.message;
    }
    testing.assertEqual($msg, "state: /m/k is null, expected int");
}
