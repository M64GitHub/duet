#!/bin/sh
# Does a program that uses the library get the same sound as DUET itself? Eight songs, one of each
# kind, as WAVs from `duet --render`, from cplay (the C library) and from zigplay (the Zig module):
# all three have to be the same, byte for byte.
#
#   sh tools/capi-ab.sh     after `zig build`. Ends with ALL IDENTICAL, or fails
#
# LIB_AB_SECONDS is how much of each song is rendered (20).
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
