# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * What this build is: the program name and its version.
 *
 * A module of its own, with no logic in it, so that a release script can rewrite it
 * without touching code. `scripts/check.sh` fails when `VERSION` differs from the
 * version in `deck.toml`.
 * @module release
 * @author mplx <mplx@jennifer-lang.dev>
 * @license LGPL-3.0-only
 */

/**
 * The program name, as the command is installed and as it names itself in messages.
 */
export def const NAME as string init "distributed";

/**
 * This build's version, SemVer.
 */
export def const VERSION as string init "0.1.0";

/**
 * The version of the wire protocol between master, workers and `submit`. Raised on
 * any incompatible change; a peer speaking another version is refused at the
 * handshake.
 */
export def const PROTOCOL as int init 3;
