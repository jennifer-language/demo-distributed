#!/usr/bin/env -S jennifer run
# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
#
# Build data/web.txt.gz, the demo corpus, from eBible.org's read-aloud edition of the
# World English Bible (see data/README.md for the source and its licence):
#
#     curl -LO https://ebible.org/Scriptures/eng-web_readaloud.zip
#     jennifer run scripts/corpus.j eng-web_readaloud.zip data/web.txt.gz
#
# The zip holds one file per chapter, named eng-web_<order>_<book>_<chapter>_read.txt,
# already free of verse numbers and footnotes. They are joined in canonical order (the
# order in the names), one blank line between chapters; the introductory file is left
# out. The only other changes are formatting: the byte-order mark at the start of each
# file and spaces at the end of lines are dropped. The wording is untouched.

use io;
use os;
use fs;
use lists;
use strings;
use archive;
use compress;
use encoding;
use maps;

def const BOM as string init "﻿";

func chapterText(raw as bytes) {
    def text as string init encoding.decode("utf-8", $raw);
    if (strings.startsWith($text, BOM)) {
        $text = $text[1..];
    }
    def lines as list of string;
    for (def line in strings.split(strings.replace($text, "\r\n", "\n"), "\n")) {
        $lines[] = strings.trimRight($line);
    }
    return strings.trim(strings.join($lines, "\n")) + "\n";
}

func build(zipPath as string, outPath as string) {
    def chapters as map of string to string;
    for (def e in archive.unpack("zip", fs.readBytes($zipPath))) {
        if (strings.endsWith($e.name, "_read.txt") and
            not strings.contains($e.name, "_000_000_000_")) {
            $chapters[$e.name] = chapterText($e.data);
        }
    }
    def parts as list of string;
    for (def name in lists.sort(maps.keys($chapters))) {
        $parts[] = $chapters[$name];
    }
    def text as string init strings.join($parts, "\n");
    fs.writeBytes(
        $outPath,
        compress.packWith(
            "gzip",
            encoding.encode("utf-8", $text),
            compress.PackOptions{level: "best"}));
    io.printf(
        "%d chapters, %d bytes of text, written to %s\n",
        len($parts),
        encoding.lenBytes($text),
        $outPath);
}

def argv as list of string init os.ARGS;
if (len($argv) != 3) {
    io.eprintf("usage: jennifer run scripts/corpus.j eng-web_readaloud.zip data/web.txt.gz\n");
    exit 2;
}
build($argv[1], $argv[2]);
