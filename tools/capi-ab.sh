#!/bin/sh
# capi-ab — THE C ABI's byte-identity pin (block XXI.e, s132).
#
# The two library examples bounce a song to a wav the way `duet
# --render` does (4096-frame chunks, the PCM16 law, the 44-byte header)
# — `examples/cplay.c` through include/duet.h + libduet.a, `examples/
# zigplay.zig` through the Zig module — and this script `cmp`s both
# against the tracker's own render of the same file, one song per
# family: a plain .it, a 1-chip and a 2-chip SID-Wizard module, a DUST
# project, a DUSK project, a co-play project, the sends' room, a
# hybrid .it. The library's surface is the tracker's render, byte for
# byte, or this says which road moved.
#
# Green = "ALL IDENTICAL", exit 0. Runs the installed zig-out/bin
# binaries (`zig build` first). LIB_AB_SECONDS caps each render (20).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 2
CAP=${LIB_AB_SECONDS:-20}
OUT=${CAPI_AB_OUT:-$ROOT/.zig-cache/capi-ab}
rm -rf "$OUT"; mkdir -p "$OUT"
for b in duet cplay zigplay; do
    [ -x "zig-out/bin/$b" ] || { echo "capi-ab: zig-out/bin/$b missing - run zig build"; exit 2; }
done
n=0; fail=0
for f in \
    tests/corpus/inst/tick-residue.it \
    tests/corpus/swm/congabeat.swm \
    tests/corpus/swm/childhood.sws \
    tests/corpus/dust/dust-topos.zon \
    tests/corpus/dusk/dusk-first.zon \
    tests/corpus/coplay/co-demo.zon \
    tests/corpus/sends.zon \
    tests/corpus/hybrid/hybrid-demo.it; do
    [ -f "$f" ] || { echo "MISSING $f"; fail=$((fail + 1)); continue; }
    b=$(basename "$f")
    ./zig-out/bin/duet --render "$OUT/$b.ref.wav" --seconds "$CAP" "$f" >/dev/null 2>&1; r=$?
    ./zig-out/bin/cplay -o "$OUT/$b.c.wav" -s "$CAP" "$f" >/dev/null 2>&1; c=$?
    ./zig-out/bin/zigplay -o "$OUT/$b.z.wav" -s "$CAP" "$f" >/dev/null 2>&1; z=$?
    for road in c z; do
        n=$((n + 1))
        case $road in c) rc=$c; who=cplay;; *) rc=$z; who=zigplay;; esac
        if [ "$r" -ne "$rc" ]; then
            echo "EXIT-DIFF $who $b (render=$r $who=$rc)"; fail=$((fail + 1))
        elif cmp -s "$OUT/$b.ref.wav" "$OUT/$b.$road.wav"; then
            echo "identical $who $b ($(wc -c < "$OUT/$b.ref.wav" | tr -d ' ') bytes)"
        else
            echo "BYTE-DIFF $who $b"; fail=$((fail + 1))
        fi
    done
done
echo "rows $n  FAILURES $fail"
if [ "$fail" -eq 0 ]; then echo "ALL IDENTICAL"; exit 0; fi
exit 1
