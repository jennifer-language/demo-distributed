# Demo data

## `web.txt.gz` - the World English Bible

The text of the World English Bible, as plain UTF-8 text, gzipped: 1402 chapters,
42 234 lines, 4 988 246 bytes unpacked. It is the input of the `wordcount` demo.
Submitted to a running master (`submit` unpacks the `.gz` before uploading it):

```sh
./bin/distributed submit wordcount -f input=data/web.txt.gz -o top=20 --wait
```

Or run in this process, without a master; `local` reads the file as it is, so
unpack it first (two commands):

```sh
gunzip -c data/web.txt.gz > /tmp/web.txt
./bin/distributed local wordcount -o input=/tmp/web.txt -o top=20
```

**Licence: public domain.** The publisher, eBible.org, states:

> The World English Bible is in the Public Domain. That means that it is not
> copyrighted. However, "World English Bible" is a Trademark of eBible.org.
> You may copy, publish, proclaim, distribute, redistribute, sell, give away,
> quote, ... and use the World English Bible as much as you want, and others
> may also do so. All we ask is that if you CHANGE the actual text of the World
> English Bible in any way, you not call the result the World English Bible any
> more.

(<https://ebible.org/eng-web/copyright.htm>, read 2026-11-26.) The text here is
unchanged; only its form is (below). If you change the wording, call the result
something else.

It was chosen over other public texts of similar size: the King James Version is
public domain in most of the world but under perpetual Crown copyright in the
United Kingdom, and Project Gutenberg's files carry its trademark licence unless
its header and footer are removed.

**Source.** eBible.org's read-aloud edition of the World English Bible (the
"Classic" edition with the full ecumenical book set: 81 books, the Old Testament,
the deuterocanonical books and the New Testament), downloaded 2026-11-26:

    https://ebible.org/Scriptures/eng-web_readaloud.zip
    sha256 8f5928dc165ba84ff17099b28e04b7f7e6ea8b180e6f027e0ef6d52f6911367c

That edition has one file per chapter with verse numbers, footnotes and
introductions already removed. `scripts/corpus.j` joins the chapter files in
canonical order, one blank line between chapters, leaving out the introductory
file; it drops the byte-order mark of each file and spaces at the ends of lines.
Nothing else is changed. To rebuild:

```sh
curl -LO https://ebible.org/Scriptures/eng-web_readaloud.zip
jennifer run scripts/corpus.j eng-web_readaloud.zip data/web.txt.gz
```

    web.txt.gz            sha256 7b0523e1d397aaad79c0b16eb6297108c6c39fd0e1f3d52df9091aa7c56e9a10
    web.txt (unpacked)    sha256 f16e82837d89a33fb2cae4bd1e328707aa65f8c8596434516185bcd7f5086049

The publisher may correct typos in later downloads, so a rebuild can differ.
