#!/usr/bin/env python3
"""Build an offline reference dump (.ezwiki) for the ezOS Wiki reader.

Input is either a directory of .md/.txt files (title = file name without
extension, or the first "# " heading) or a JSON Lines file with one
{"title": ..., "text": ...} object per line (e.g. a Wikivoyage extract).

Output, for `-o guide`:
  guide.ezwiki      title index, fixed 128-byte records (see
                    lua/util/wiki_index.lua for the layout)
  guide.wiki.md     article bodies, each starting with "# <title>"

Copy both files into the same directory on the SD card and open the
.ezwiki file from Files. Titles are reduced to printable ASCII (accents
removed) because the on-device fonts draw nothing else; bodies keep their
UTF-8 and are folded on the device while reading.
"""
import argparse
import json
import os
import sys
import unicodedata

REC = 128
TITLE = 96
MAGIC = "EZWIKI1"


def ascii_title(title):
    t = unicodedata.normalize("NFKD", title)
    t = "".join(c for c in t if not unicodedata.combining(c))
    t = "".join(c if " " <= c <= "~" else "?" for c in t)
    t = " ".join(t.split())
    return t.encode("ascii")[:TITLE].decode("ascii").rstrip()


def from_dir(path):
    for root, _, files in os.walk(path):
        for name in sorted(files):
            stem, ext = os.path.splitext(name)
            if ext.lower() not in (".md", ".txt"):
                continue
            with open(os.path.join(root, name), encoding="utf-8", errors="replace") as f:
                text = f.read()
            title = stem
            first = text.lstrip().split("\n", 1)[0]
            if first.startswith("# "):
                title = first[2:].strip()
                text = text.lstrip().split("\n", 1)[1] if "\n" in text.lstrip() else ""
            yield title, text


def from_jsonl(path):
    with open(path, encoding="utf-8") as f:
        for n, line in enumerate(f, 1):
            line = line.strip()
            if not line:
                continue
            obj = json.loads(line)
            if not isinstance(obj.get("title"), str) or not isinstance(obj.get("text"), str):
                sys.exit(f"{path}:{n}: needs string 'title' and 'text'")
            yield obj["title"], obj["text"]


def build(articles, out):
    base = os.path.basename(out)
    body_name = base + ".wiki.md"
    if len(body_name) > 60:
        sys.exit("output name too long")
    entries = {}
    with open(out + ".wiki.md", "wb") as body:
        for title, text in articles:
            t = ascii_title(title)
            if not t:
                continue
            key = t.lower()
            if key in entries:
                print(f"skipping duplicate title: {t}", file=sys.stderr)
                continue
            data = f"# {title.strip()}\n\n{text.strip()}\n".encode("utf-8")
            entries[key] = (t, body.tell(), len(data))
            body.write(data)
    with open(out + ".ezwiki", "wb") as idx:
        header = f"{MAGIC} {len(entries)} {body_name}"
        idx.write(header.ljust(REC - 1).encode("ascii") + b"\n")
        for key in sorted(entries, key=lambda k: k.encode("ascii")):
            t, off, ln = entries[key]
            rec = f"{t.ljust(TITLE)} {off:015d} {ln:014d}\n".encode("ascii")
            assert len(rec) == REC
            idx.write(rec)
    print(f"{len(entries)} articles -> {out}.ezwiki + {body_name}")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("source", help="directory of .md/.txt files or a .jsonl file")
    ap.add_argument("-o", "--out", required=True, help="output path without extension")
    a = ap.parse_args()
    src = from_dir(a.source) if os.path.isdir(a.source) else from_jsonl(a.source)
    build(src, a.out)


if __name__ == "__main__":
    main()
