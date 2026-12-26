# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0

/**
 * Checked reads from a JSON document received from outside: a protocol message, a
 * snapshot read back from disk. Each reader checks that the pointer resolves and
 * the node has the expected type, and throws an error of the caller's kind naming
 * the pointer otherwise, so a malformed document is a clear `"proto"` or
 * `"state"` error rather than a runtime fault somewhere later.
 *
 *     def id as string init field.getString($doc, "/jobs/0/id", "state");
 * @module field
 * @author mplx <mplx@jennifer-lang.dev>
 * @license LGPL-3.0-only
 */

use json;

/**
 * A string node.
 * @param doc {json.Value} the document
 * @param ptr {string} JSON Pointer to the node
 * @param errKind {string} the kind of the error thrown when it is not there
 * @return {string} the string
 * @throws {Error} kind `errKind` when the node is missing or not a string
 */
export func getString(doc as json.Value, ptr as string, errKind as string) as string {
    need($doc, $ptr, "string", $errKind);
    return json.asString($doc, $ptr);
}

/**
 * An integer node.
 * @param doc {json.Value} the document
 * @param ptr {string} JSON Pointer to the node
 * @param errKind {string} the kind of the error thrown when it is not there
 * @return {int} the integer
 * @throws {Error} kind `errKind` when the node is missing, not an integer, or past
 *     int64
 */
export func getInt(doc as json.Value, ptr as string, errKind as string) as int {
    need($doc, $ptr, "int", $errKind);
    def n as int init 0;
    def fits as bool init true;
    try {
        $n = json.asInt($doc, $ptr);
    } catch (e) {
        if ($e.kind == "limit") {
            throw $e;
        }
        $fits = false;
    }
    if (not $fits) {
        fail($errKind, $ptr + " does not fit a 64-bit integer");
    }
    return $n;
}

/**
 * A number node, integer or not.
 * @param doc {json.Value} the document
 * @param ptr {string} JSON Pointer to the node
 * @param errKind {string} the kind of the error thrown when it is not there
 * @return {float} the number
 * @throws {Error} kind `errKind` when the node is missing or not a number
 */
export func getFloat(doc as json.Value, ptr as string, errKind as string) as float {
    def t as string init json.typeOf($doc, $ptr);
    if ($t != "int") {
        need($doc, $ptr, "float", $errKind);
    }
    return json.asFloat($doc, $ptr);
}

/**
 * A boolean node.
 * @param doc {json.Value} the document
 * @param ptr {string} JSON Pointer to the node
 * @param errKind {string} the kind of the error thrown when it is not there
 * @return {bool} the boolean
 * @throws {Error} kind `errKind` when the node is missing or not a boolean
 */
export func getBool(doc as json.Value, ptr as string, errKind as string) as bool {
    need($doc, $ptr, "bool", $errKind);
    return json.asBool($doc, $ptr);
}

/**
 * A list of strings.
 * @param doc {json.Value} the document
 * @param ptr {string} JSON Pointer to the list
 * @param errKind {string} the kind of the error thrown when it is not there
 * @return {list of string} the strings
 * @throws {Error} kind `errKind` when the node is missing, not a list, or holds a
 *     non-string; "limit" passed on
 */
export func getStrings(doc as json.Value, ptr as string, errKind as string) as list of string {
    need($doc, $ptr, "list", $errKind);
    def out as list of string;
    def problem as string init "";
    try {
        $out = json.asStrings($doc, $ptr);
    } catch (e) {
        if ($e.kind == "limit") {
            throw $e;
        }
        $problem = $ptr + " must be a list of strings";
    }
    if ($problem != "") {
        fail($errKind, $problem);
    }
    return $out;
}

/**
 * Any node, as a sub-document.
 * @param doc {json.Value} the document
 * @param ptr {string} JSON Pointer to the node
 * @param errKind {string} the kind of the error thrown when it is not there
 * @return {json.Value} the node
 * @throws {Error} kind `errKind` when the node is missing
 */
export func getValue(doc as json.Value, ptr as string, errKind as string) as json.Value {
    if (not json.has($doc, $ptr)) {
        fail($errKind, $ptr + " is missing");
    }
    return json.get($doc, $ptr);
}

/**
 * The length of a list or object node.
 * @param doc {json.Value} the document
 * @param ptr {string} JSON Pointer to the node
 * @param want {string} "list" or "map"
 * @param errKind {string} the kind of the error thrown when it is not there
 * @return {int} its element or member count
 * @throws {Error} kind `errKind` when the node is missing or of another type
 */
export func getLength(doc as json.Value, ptr as string, want as string, errKind as string) as int {
    need($doc, $ptr, $want, $errKind);
    return json.length($doc, $ptr);
}

# --- helpers --------------------------------------------------------------------

func need(doc as json.Value, ptr as string, want as string, errKind as string) {
    def got as string init json.typeOf($doc, $ptr);
    if ($got == "missing") {
        fail($errKind, $ptr + " is missing");
    }
    if ($got != $want) {
        fail($errKind, $ptr + " is " + $got + ", expected " + $want);
    }
}

func fail(errKind as string, msg as string) {
    throw Error{kind: $errKind, message: $errKind + ": " + $msg};
}
