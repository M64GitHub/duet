#!/usr/bin/env bash
# make.sh OUT: draws DUET's icon (icon.html) in every size and packs OUT/duet.icns (Mac) and OUT/duet.ico (Windows).
# Needs Google Chrome and macOS's iconutil. The two files are in the repository: run it only when the drawing changes.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); mkdir -p "$1"; out=$(cd "$1" && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/duet-icon.XXXXXX"); trap 'rm -rf "$tmp"' EXIT
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --disable-gpu --no-first-run \
  --user-data-dir="$tmp/profile" --virtual-time-budget=5000 --dump-dom "file://$here/icon.html" >"$tmp/dom" 2>/dev/null
python3 -I - "$tmp" "$out" <<'PY'
import base64, os, re, struct, sys, zlib
tmp, out = sys.argv[1:]
png = {int(s): base64.b64decode(d) for s, d in re.findall(r'(\d+) ([A-Za-z0-9+/=]{60,})', open(tmp + '/dom').read())}
want = [16, 32, 48, 64, 128, 256, 512, 1024]
if sorted(png) != want: sys.exit(f'icon.html drew {sorted(png)}, wanted {want}')
os.mkdir(tmp + '/duet.iconset')
for s in (16, 32, 128, 256, 512):
    open(f'{tmp}/duet.iconset/icon_{s}x{s}.png', 'wb').write(png[s])
    open(f'{tmp}/duet.iconset/icon_{s}x{s}@2x.png', 'wb').write(png[2 * s])
def dib(data, s): # a PNG as Windows' own kind of picture, upside down and BGRA: only the largest size of an .ico is a PNG by custom
    at, idat = 8, b''
    while at < len(data):
        n, kind = struct.unpack('>I4s', data[at:at + 8]); body = data[at + 8:at + 8 + n]; at += 12 + n
        if kind == b'IHDR' and body != struct.pack('>IIBBBBB', s, s, 8, 6, 0, 0, 0): sys.exit(f'{s}: not a plain RGBA picture')
        if kind == b'IDAT': idat += body
    raw, w, rows = zlib.decompress(idat), 4 * s, [bytearray(4 * s)]
    for y in range(s):
        how, line, up = raw[y * (w + 1)], bytearray(raw[y * (w + 1) + 1:(y + 1) * (w + 1)]), rows[-1]
        for i in range(w):
            a, b, c = (line[i - 4], up[i], up[i - 4]) if i > 3 else (0, up[i], 0)
            p = a + b - c; near = min((abs(p - a), 0, a), (abs(p - b), 1, b), (abs(p - c), 2, c))[2]
            line[i] = (line[i] + (0, a, b, (a + b) // 2, near)[how]) & 255
        rows.append(line)
    rows = rows[:0:-1]
    mask = b''.join(int(''.join('01'[r[i + 3] == 0] for i in range(0, w, 4)).ljust((s + 31) // 32 * 32, '0'), 2).to_bytes((s + 31) // 32 * 4, 'big') for r in rows)
    return struct.pack('<IiiHHIIiiII', 40, s, 2 * s, 1, 32, 0, w * s + len(mask), 0, 0, 0, 0) + b''.join(bytes(r[i + j] for i in range(0, w, 4) for j in (2, 1, 0, 3)) for r in rows) + mask
ico = [16, 32, 48, 64, 128, 256]
at, head, body = 6 + 16 * len(ico), struct.pack('<HHH', 0, 1, len(ico)), b''
for s in ico:
    picture = png[s] if s == 256 else dib(png[s], s)
    head += struct.pack('<BBBBHHII', s % 256, s % 256, 0, 0, 1, 32, len(picture), at + len(body)); body += picture
open(out + '/duet.ico', 'wb').write(head + body)
for s in want: open(f'{tmp}/{s}.png', 'wb').write(png[s])
PY
iconutil -c icns -o "$out/duet.icns" "$tmp/duet.iconset"
[ -z "${KEEP:-}" ] || { mkdir -p "$KEEP"; cp "$tmp"/*.png "$KEEP/"; }
ls -l "$out/duet.icns" "$out/duet.ico"
