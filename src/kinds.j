# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.28.0

/**
 * The job kinds this build runs: the one place to register a new kind. Master and
 * worker both take their kinds from here, so a worker built from the same checkout
 * serves every queue the master offers.
 *
 * To add a kind: write `src/kinds/<name>.j` exporting `define()` (see `kind.j` for
 * the contract), import it below and add it to `all()`.
 * @module kinds
 * @author mplx <jennifer@mplx.dev>
 * @license LGPL-3.0-only
 */

import "./kind.j" as kind;
import "./kinds/pi.j" as pi;
import "./kinds/sleep.j" as sleep;
import "./kinds/exec.j" as exec;
import "./kinds/wordcount.j" as wordcount;

/**
 * Every kind of this build, in display order.
 * @return {list of kind.Kind} the kinds
 */
export func all() {
    return [wordcount.define(), pi.define(), sleep.define(), exec.define()];
}

/**
 * Every kind of this build, validated and indexed by name.
 * @return {map of string to kind.Kind} the kinds by name
 * @throws {Error} kind "kind" when a kind is invalid or registered twice
 */
export func registry() {
    return kind.registry(all());
}
