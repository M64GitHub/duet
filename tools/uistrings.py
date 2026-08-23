#!/usr/bin/env python3
"""Every string DUET can put on screen, so a copy pass can read them all.

Grep is the wrong tool for this and it is worth saying why: a comment may
hold any word it likes ("the rig owns the chips" is correct prose about
the code), so a plain grep drowns the real hits in commentary — and
`right`/`bright` contain "rig", so it drowns them again in substrings.
This strips comments per line with a tiny string-aware scanner, pulls the
literals out, and matches WHOLE words.

  tools/uistrings.py                      # every literal, file:line
  tools/uistrings.py --grep 'rig|room'    # ... matching a regex (whole words)
  tools/uistrings.py --min 25 --grep owns # ... at least N characters long

It cannot tell a status message from a test name — nothing can, they are
both `"..."` in the same file — so read the file:line before rewriting.
Test names live next to `test`, and `.zon` keys next to `.` fields.

The rule this exists to serve (s61, m64): **a word the screen never
teaches is a word the screen may not use.** "SWI POOL" is a row label on
the project page, so *the pool* is fair; nothing anywhere on screen says
"room", so every use of it was slang. See `internal_docs/REFERENCE.md` § *The
words on screen*.
"""
import argparse
import glob
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def literals(path):
    """(line, text) for every string literal that is CODE, not comment."""
    out = []
    with open(path, encoding="utf-8", errors="replace") as f:
        for n, line in enumerate(f, 1):
            kept = []
            i = 0
            instr = False
            esc = False
            while i < len(line):
                c = line[i]
                if instr:
                    kept.append(c)
                    if esc:
                        esc = False
                    elif c == "\\":
                        esc = True
                    elif c == '"':
                        instr = False
                elif c == '"':
                    instr = True
                    kept.append(c)
                elif c == "/" and line[i + 1:i + 2] == "/":
                    break  # a line comment: everything after is prose
                elif c == "\\" and line[i + 1:i + 2] == "\\":
                    break  # a \\ multiline string literal: not one-line text
                else:
                    kept.append(c)
                i += 1
            for m in re.finditer(r'"((?:[^"\\]|\\.)*)"', "".join(kept)):
                out.append((n, m.group(1)))
    return out


def main(argv):
    ap = argparse.ArgumentParser(add_help=True)
    ap.add_argument("--grep", help="regex; matched as WHOLE words, case-insensitive")
    ap.add_argument("--min", type=int, default=0, help="skip literals shorter than N")
    ap.add_argument("--paths", default="src/**/*.zig", help="glob (default: src/**/*.zig)")
    a = ap.parse_args(argv)

    pat = None
    if a.grep:
        pat = re.compile(r"\b(?:%s)\b" % a.grep, re.I)

    n_hit = 0
    for f in sorted(glob.glob(os.path.join(ROOT, a.paths), recursive=True)):
        rel = os.path.relpath(f, ROOT)
        for line, lit in literals(f):
            if len(lit) < a.min or lit.endswith(".zig"):
                continue
            if pat and not pat.search(lit):
                continue
            n_hit += 1
            print(f"{rel}:{line}\n    {lit}")
    print(f"\n{n_hit} literals", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
