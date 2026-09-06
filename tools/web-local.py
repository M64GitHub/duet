#!/usr/bin/env python3
"""web-local — the merged song list for `zig build wasm-local` (s145).

    python3 tools/web-local.py gallery/songs.json local/songs.json out.json

The gallery's rows followed by the local folder's (written by
`node tools/gallery-manifest.mjs --local`); a missing local list is not an
error — the local build is then the public page with nothing added.
"""
import json, os, sys

gallery, local, out = sys.argv[1:4]
rows = json.load(open(gallery))
n = 0
if os.path.exists(local):
    more = json.load(open(local))
    rows += more
    n = len(more)
with open(out, 'w') as f:
    f.write(json.dumps(rows, indent=1) + '\n')
print(f'web-local: songs.json = {len(rows) - n} gallery + {n} local')
