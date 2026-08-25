#!/bin/sh
# wasm-ab — THE WEB PLAYER's byte-identity pin (block XXII, s136).
#
# zig-out/web/duet.wasm (`zig build wasm`) driven by tools/wasmplay.mjs
# under Node's WASI: the capi-ab eight bounced in `duet --render`'s
# chunks and cmp'd against the tracker's own render. Six rows are
# IDENTICAL, header included. Two — the DUST project and the sends'
# room — differ by at most 1 LSB: their float DSP calls @sin/@exp/@cos
# per sample, and those are Apple's libm natively and wasi-libc's in
# the module (reSID's whole sample path is integer and lands bit-exact,
# resample quality included; so do DUSK, the IT mixer, the co-play).
# KNOWN_DIFF names those rows and tools/wav_diff.py judges them: max 1
# LSB and corr >= 0.99999, or the row FAILS like any other.
#
# Green = "ALL WITHIN THE LAW", exit 0. Runs the installed binaries
# (`zig build && zig build wasm` first). Needs node >= 20 (node:wasi).
# LIB_AB_SECONDS caps each render (20).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 2
CAP=${LIB_AB_SECONDS:-20}
OUT=${WASM_AB_OUT:-$ROOT/.zig-cache/wasm-ab}
KNOWN_DIFF="dust-topos.zon sends.zon"
rm -rf "$OUT"; mkdir -p "$OUT"
[ -x zig-out/bin/duet ] || { echo "wasm-ab: zig-out/bin/duet missing - run zig build"; exit 2; }
[ -f zig-out/web/duet.wasm ] || { echo "wasm-ab: zig-out/web/duet.wasm missing - run zig build wasm"; exit 2; }
command -v node >/dev/null 2>&1 || { echo "wasm-ab: node not found (node >= 20 is the harness)"; exit 2; }
n=0; fail=0; known=0
for f in \
    tests/corpus/classics/dk-tune.it \
    tests/corpus/swm/congabeat.swm \
    tests/corpus/swm/childhood.sws \
    tests/corpus/dust/dust-topos.zon \
    tests/corpus/dusk/dusk-first.zon \
    tests/corpus/coplay/co-demo.zon \
    tests/corpus/sends.zon \
    tests/corpus/hybrid/hybrid-demo.it; do
    n=$((n + 1))
    [ -f "$f" ] || { echo "MISSING $f"; fail=$((fail + 1)); continue; }
    b=$(basename "$f")
    ./zig-out/bin/duet --render "$OUT/$b.ref.wav" --seconds "$CAP" "$f" >/dev/null 2>&1; r=$?
    node tools/wasmplay.mjs -s "$CAP" zig-out/web/duet.wasm "$f" "$OUT/$b.wasm.wav" >/dev/null 2>&1; w=$?
    if [ "$r" -ne "$w" ]; then
        echo "EXIT-DIFF $b (render=$r wasm=$w)"; fail=$((fail + 1))
    elif cmp -s "$OUT/$b.ref.wav" "$OUT/$b.wasm.wav"; then
        echo "identical   $b ($(wc -c < "$OUT/$b.ref.wav" | tr -d ' ') bytes)"
    else
        case " $KNOWN_DIFF " in
            *" $b "*)
                line=$(python3 tools/wav_diff.py "$OUT/$b.ref.wav" "$OUT/$b.wasm.wav" 2>/dev/null | tail -1)
                verdict=$(printf '%s\n' "$line" | awk '{for (i = 1; i <= NF; i++) { if ($i == "corr") c = $(i + 1); if ($i == "max|diff|") m = $(i + 1) } if (m != "" && m + 0 <= 1 && c + 0 >= 0.99999) print "ok"; else print "bad" }')
                if [ "$verdict" = "ok" ]; then
                    echo "known-diff  $b  (the libm class: $line)"; known=$((known + 1))
                else
                    echo "BYTE-DIFF   $b  beyond the law: $line"; fail=$((fail + 1))
                fi ;;
            *) echo "BYTE-DIFF   $b  $(python3 tools/wav_diff.py "$OUT/$b.ref.wav" "$OUT/$b.wasm.wav" 2>/dev/null | tail -1)"; fail=$((fail + 1)) ;;
        esac
    fi
done
echo "rows $n  identical $((n - known - fail))  known-diff $known  FAILURES $fail"
if [ "$fail" -eq 0 ]; then echo "ALL WITHIN THE LAW"; exit 0; fi
exit 1
