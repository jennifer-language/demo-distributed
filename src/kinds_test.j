# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
#
# White-box tests for kinds.j: the registered kinds are valid and unique. Run with:
#
#     jennifer test src/kinds_test.j

use testing;
use maps;

func testRegistryHoldsTheDemoKinds() {
    testing.assertEqual(maps.keys(registry()), ["wordcount", "pi", "sleep", "exec"]);
}

func testEveryKindIsValid() {
    for (def k in all()) {
        testing.assertEqual(kind.validate($k).name, $k.name);
    }
}
