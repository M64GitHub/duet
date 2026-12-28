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
# Both of these have to stay. Without `--dither 0` openmpt123 adds a little noise to each 16-bit
# render, another one each time, and two renders of the same song are never the same file.
# Without `--subsong 0` it plays all songs in a file one after the other. DUET plays the first, as
# Impulse Tracker does. test-notes1c.it has five, and would be far too long.
OMP="openmpt123 --render --no-float --dither 0 --samplerate 48000 --channels 2 --force --subsong 0"
CAP="${IT_CONFORM_SECONDS:-60}"

mkdir -p "$T"
command -v openmpt123 >/dev/null 2>&1 || {
    echo "it-conform: openmpt123 not on PATH (brew install openmpt123)"; exit 2; }
[ -x "$BIN" ] || { echo "it-conform: $BIN not built — run zig build"; exit 2; }
# The songs are OpenMPT's, and a clone comes without them.
ls "$CORPUS"/*.it >/dev/null 2>&1 || {
    echo "it-conform: NOT RUN - $CORPUS is not here. tools/fetch-openmpt-tests.sh gets the 140 modules"; exit 2; }

# OpenMPT's renders are kept for the next run, so note down what made them: the command and the
# version of openmpt123. When either is another one, they are all made again. A new openmpt123
# would else look like a change in DUET.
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

# Schism Tracker, the second opinion, if it is there. IT_CONFORM_SCHISM=0 goes without it, and
# SCHISM=<path> names another one. Its renders are kept until it or tools/schism-render.sh
# changes, DUET's until DUET does.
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
