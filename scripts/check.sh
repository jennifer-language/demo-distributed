#!/bin/sh
# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
#
# The full gate, as CI runs it: version consistency, formatting, lint (zero findings,
# info level included), every test suite, then the end-to-end smoke run
# (scripts/smoke.sh; SKIP_SMOKE=1 leaves it out). Exits non-zero if any step fails.
#
#     sh scripts/check.sh
#
# JENNIFER picks the interpreter (default: `jennifer` on PATH).

set -u
here=$(dirname "$0")
cd "$here/.." || exit 1
jennifer=${JENNIFER:-jennifer}
status=0

fail() {
    echo "FAIL: $*"
    status=1
}

# Every Jennifer source file of the project: modules, tests, the launcher.
sources=$(find src scripts -name '*.j' | sort)
sources="$sources bin/distributed"

echo "== interpreter: $($jennifer version)"

echo "== version"
manifest=$(sed -n 's/^version = "\(.*\)"$/\1/p' deck.toml | head -n1)
provided=$(sed -n 's/^distributed = "\(.*\)"$/\1/p' deck.toml | head -n1)
built=$(sed -n 's|^export def const VERSION as string init "\(.*\)";$|\1|p' src/release.j)
[ "$manifest" = "$built" ] || fail "deck.toml version $manifest, src/release.j VERSION $built"
[ "$manifest" = "$provided" ] || fail "deck.toml version $manifest, [provides] $provided"

echo "== format"
# shellcheck disable=SC2086
unformatted=$($jennifer fmt -l $sources)
if [ -n "$unformatted" ]; then
    fail "not formatted (run: jennifer fmt -w <file>):"
    echo "$unformatted"
fi

echo "== lint"
# shellcheck disable=SC2086
findings=$($jennifer lint $sources 2>&1)
if [ $? -ne 0 ] || [ -n "$findings" ]; then
    fail "lint findings:"
    echo "$findings"
fi

echo "== test"
for t in $(find src -name '*_test.j' | sort); do
    if out=$($jennifer test "$t" 2>&1); then
        echo "ok   $t ($(echo "$out" | tail -n1))"
    else
        echo "$out" | grep -E "^(FAIL| +\[)"
        fail "$t ($(echo "$out" | tail -n1))"
    fi
done

if [ "${SKIP_SMOKE:-0}" = 1 ]; then
    echo "== smoke skipped (SKIP_SMOKE=1)"
elif [ $status -eq 0 ]; then
    echo "== smoke"
    sh scripts/smoke.sh || fail "smoke"
fi

if [ $status -eq 0 ]; then
    echo "== all checks passed"
fi
exit $status
