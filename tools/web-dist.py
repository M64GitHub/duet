#!/usr/bin/env python3
"""web-dist — THE DIST (XXIII.e): the web player as one zip.

    python3 tools/web-dist.py <web dir> <out dir>       # what `zig build web-dist` runs

Zips a FRESHLY INSTALLED web directory (build.zig empties its staging
dir and installs into it again first — an install never prunes, and a
zip of zig-out/web would ship every ghost the directory ever held:
GOTCHAS § THE WEB PLAYER) into `<out dir>/duet-web-<version>.zip`,
with everything under a top folder of the same name. The version is
`src/version.zig`'s STRING, read here so it is written once. `std.zip`
does not write in Zig 0.15.2, which is why this is Python; python3 is
a tool dependency of the tree already.

Refuses a directory that is not a built player (no duet.wasm, no
index.html, no gallery), skips the desktop's droppings (.DS_Store),
deflates, then reopens the zip and tests every member before it says
what it wrote.
"""
import os
import re
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SKIP = {".DS_Store", "__pycache__", "Thumbs.db"}


def version():
    src = open(os.path.join(ROOT, "src", "version.zig"), encoding="utf-8").read()
    m = re.search(r'pub const STRING = "([^"]+)"', src)
    if not m:
        sys.exit("web-dist: src/version.zig has no `pub const STRING = \"...\"`")
    return m.group(1)


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    web, out_dir = map(os.path.abspath, sys.argv[1:3])
    for must in ("duet.wasm", "index.html", "duet-web.js", "duet-worklet.js", "songs.json", "LICENSES/README.txt"):
        if not os.path.exists(os.path.join(web, must)):
            sys.exit(f"web-dist: {web} is not a built web player ({must} missing) — run zig build wasm")
    name = f"duet-web-{version()}"
    out = os.path.join(out_dir, name + ".zip")
    os.makedirs(out_dir, exist_ok=True)
    if os.path.exists(out):
        os.remove(out)
    members = 0
    raw = 0
    with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for d, dirs, files in os.walk(web):
            dirs[:] = sorted(x for x in dirs if x not in SKIP)
            for f in sorted(files):
                if f in SKIP:
                    continue
                p = os.path.join(d, f)
                arc = os.path.join(name, os.path.relpath(p, web))
                zf.write(p, arc)
                members += 1
                raw += os.path.getsize(p)
    with zipfile.ZipFile(out) as zf:
        bad = zf.testzip()
        if bad:
            sys.exit(f"web-dist: {out} is corrupt at {bad}")
        songs = sum(1 for n in zf.namelist() if n.startswith(name + "/songs/") and not n.endswith("/"))
    size = os.path.getsize(out)
    print(f"web-dist: {out}")
    print(f"  {members} files, {raw / 1048576:.1f} MB packed into {size / 1048576:.1f} MB; {songs} files under songs/; top folder {name}/")


if __name__ == "__main__":
    main()
