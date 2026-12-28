#!/bin/sh
# OpenMPT's own tests for Impulse Tracker playback, 140 small songs, played by DUET and judged.
#
#   sh tools/it-conform.sh            every row
#   sh tools/it-conform.sh --gaps     only those that DUET does not pass
#   sh tools/it-conform.sh --cross    which of these does Schism Tracker pass, and the other way
#
# The songs are not ours to pass on: tools/fetch-openmpt-tests.sh gets them. Each one is built so
# that a wrong player can be heard, and https://wiki.openmpt.org/Development:_Test_Cases/IT says
# what it should sound like. DUET, openmpt123 and, if it is there, Schism Tracker render them, and
# tools/it-conform.py picks the right way to judge each. That is why they are not rows of it-ab.sh.
#
# PASS and GAP say whether DUET plays a song right. A GAP is known and written down, and does not
# fail the run. DRIFT does: a row has moved away from the number it had, so DUET plays the song
# differently than before. The worst a row can say is LEN-DIFF: DUET's render is longer or shorter
# than OpenMPT's, so it does not play the song that is in the file.
set -e
T="${IT_CONFORM_DIR:-/tmp/it-conform}"
CORPUS=local/_corpus/openmpt-tests
BIN=./zig-out/bin/duet
# --dither 0 IS LOAD-BEARING (s147, T3 — the same reason it-ab.sh says
# so): openmpt123 defaults to auto-dither, which puts a fresh random
# sequence into every 16-bit render and makes no reference reproducible.
#
# --subsong 0 IS LOAD-BEARING TOO (s148, XXVI.b). openmpt123 defaults to
# `--subsong -1`, "play all subsongs consecutively", and DUET — like
# Impulse Tracker itself — plays subsong 0 (GOTCHAS § openmpt123's
# duration and render CONCATENATE HIDDEN SUBSONGS). ONE of the 140
# files has more than one subsong, `test-notes1c` with five, and its
# oracle was 60 s of five songs against our 8 s of one: a LEN-DIFF the
# board reported as if our transport had failed. With the flag the two
# agree to 0.08 s. For the other 139 the flag changes nothing — proven,
# not assumed: six of them re-rendered BYTE-IDENTICAL with it.
OMP="openmpt123 --render --no-float --dither 0 --samplerate 48000 --channels 2 --force --subsong 0"
CAP="${IT_CONFORM_SECONDS:-60}"

mkdir -p "$T"
command -v openmpt123 >/dev/null 2>&1 || {
    echo "it-conform: openmpt123 not on PATH (brew install openmpt123)"; exit 2; }
[ -x "$BIN" ] || { echo "it-conform: $BIN not built — run zig build"; exit 2; }
# The modules are OpenMPT's, not ours to pass on: a copy of the repository
# may stand without them. Then there is no board, not a green one.
ls "$CORPUS"/*.it >/dev/null 2>&1 || {
    echo "it-conform: NOT RUN - $CORPUS is not here. tools/fetch-openmpt-tests.sh gets the 140 modules"; exit 2; }

# THE ORACLE CACHE KNOWS WHAT MADE IT (s148). Our renders are re-made
# whenever the binary is newer; the oracle's were kept forever, so a
# change to the command above — a flag, a rate, the cap — would have
# been scored against references the old command made, silently and for
# as long as the directory survived. The stamp is the command itself.
# ... AND WHO MADE IT (s158): brew upgrades libopenmpt silently, and a
# board judged against a NEWER oracle than the one that pinned it would
# blame the oracle's move on our engine. The version string is part of
# the stamp, so an upgrade re-renders the references and says so, and
# the header line below names both players every run.
OMP_VER=$(openmpt123 --version 2>/dev/null | head -1 | sed 's/,.*//')
STAMP="$OMP --end-time $CAP  [$OMP_VER]"
if [ "$(cat "$T/.oracle-stamp" 2>/dev/null)" != "$STAMP" ]; then
    if [ -f "$T/.oracle-stamp" ]; then
        was=$(sed -n 's/.*\[\(.*\)\]$/\1/p' "$T/.oracle-stamp")
        echo "it-conform: the oracle changed (${was:-a stamp from before s158, no version} -> $OMP_VER) — re-rendering every reference"
    fi
    rm -f "$T"/*.it.wav
    printf '%s' "$STAMP" > "$T/.oracle-stamp"
fi

# THE SECOND WITNESS (s158). Every file is rendered a THIRD time, by
# Schism Tracker through tools/schism-render.sh (headless, 48 kHz, never
# resampled — that script carries the rate law), and it-conform.py judges
# that render with the SAME judge the row gives ours. The column answers
# one question per GAP: does a second Impulse-Tracker-law player get this
# file right? 36 of our 51 GAPs it does (both players agree there is a
# right answer we miss — the chaseable pool); 15 it fails too (contested
# corners); and 16 files WE pass it fails, which is why it is a witness
# and not an authority. IT_CONFORM_SCHISM=0 skips it; without a Schism
# binary the column reads `-`. The cache is keyed on the Schism binary
# AND the wrapper, the way ours is keyed on $BIN.
SCHISM_BIN="${SCHISM:-/Applications/Schism Tracker.app/Contents/MacOS/schismtracker}"
[ -x "$SCHISM_BIN" ] || SCHISM_BIN="$(command -v schismtracker 2>/dev/null || true)"
[ "${IT_CONFORM_SCHISM:-1}" = "0" ] && SCHISM_BIN=""
[ -n "$SCHISM_BIN" ] || echo "it-conform: no Schism Tracker — the schism column reads -"

n=0
for f in "$CORPUS"/*.it; do
    name=$(basename "$f" .it)
    n=$((n + 1))
    [ -f "$T/$name-ours.wav" ] && [ "$T/$name-ours.wav" -nt "$BIN" ] || \
        $BIN --render "$T/$name-ours.wav" --seconds "$CAP" "$f" >/dev/null 2>&1
    if [ ! -f "$T/$name.it.wav" ]; then
        cp "$f" "$T/$name.it"
        $OMP --end-time "$CAP" "$T/$name.it" >/dev/null 2>&1
    fi
    if [ -n "$SCHISM_BIN" ]; then
        if ! { [ -f "$T/$name-schism.wav" ] && [ "$T/$name-schism.wav" -nt "$SCHISM_BIN" ] \
               && [ "$T/$name-schism.wav" -nt tools/schism-render.sh ]; }; then
            SCHISM="$SCHISM_BIN" sh tools/schism-render.sh "$T/$name-schism.wav" "$f" \
                || rm -f "$T/$name-schism.wav"
        fi
    fi
done
SCH_VER=""; [ -n "$SCHISM_BIN" ] && SCH_VER=$(SCHISM="$SCHISM_BIN" sh tools/schism-render.sh --version)
total=$(grep -c . tools/openmpt-tests.sha256)
short=""; [ "$n" -lt "$total" ] && short="  .  $((total - n)) MISSING"
echo "== THE CONFORMANCE SUITE — $n openmpt IT player tests  .  oracle $OMP_VER$([ -n "$SCH_VER" ] && echo "  .  witness $SCH_VER")$short =="
python3 tools/it-conform.py "$T" "$@"
[ -z "$short" ] || {
    echo "it-conform: $((total - n)) of the $total modules are not here, their rows did not run. tools/fetch-openmpt-tests.sh gets them"; exit 2; }
