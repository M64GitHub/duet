#!/usr/bin/env bash
# make.sh OUT: draws DUET's icon (icon.html) in every size and packs OUT/duet.icns (Mac) and OUT/duet.ico (Windows).
# Needs Google Chrome and macOS's iconutil. The two files are in the repository: run it only when the drawing changes.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); mkdir -p "$1"; out=$(cd "$1" && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/duet-icon.XXXXXX"); trap 'rm -rf "$tmp"' EXIT
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --disable-gpu --no-first-run \
  --user-data-dir="$tmp/profile" --virtual-time-budget=5000 --dump-dom "file://$here/icon.html" >"$tmp/dom" 2>/dev/null
python3 -I - "$tmp" "$out" <<'PY'
import base64, os, re, struct, sys
tmp, out = sys.argv[1:]
png = {int(s): base64.b64decode(d) for s, d in re.findall(r'(\d+) ([A-Za-z0-9+/=]{60,})', open(tmp + '/dom').read())}
want = [16, 32, 48, 64, 128, 256, 512, 1024]
if sorted(png) != want: sys.exit(f'icon.html drew {sorted(png)}, wanted {want}')
os.mkdir(tmp + '/duet.iconset')
for s in (16, 32, 128, 256, 512):
    open(f'{tmp}/duet.iconset/icon_{s}x{s}.png', 'wb').write(png[s])
    open(f'{tmp}/duet.iconset/icon_{s}x{s}@2x.png', 'wb').write(png[2 * s])
ico = [16, 32, 48, 64, 128, 256]
at, head, body = 6 + 16 * len(ico), struct.pack('<HHH', 0, 1, len(ico)), b''
for s in ico:
    head += struct.pack('<BBBBHHII', s % 256, s % 256, 0, 0, 1, 32, len(png[s]), at + len(body)); body += png[s]
open(out + '/duet.ico', 'wb').write(head + body)
for s in want: open(f'{tmp}/{s}.png', 'wb').write(png[s])
PY
iconutil -c icns -o "$out/duet.icns" "$tmp/duet.iconset"
[ -z "${KEEP:-}" ] || { mkdir -p "$KEEP"; cp "$tmp"/*.png "$KEEP/"; }
ls -l "$out/duet.icns" "$out/duet.ico"
