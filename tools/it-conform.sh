#!/bin/sh
# THE CONFORMANCE SUITE — every one of openmpt's IT player tests,
# scored (s147, XXV.j; m64's ask: "we should at one point add all
# openmpt test files to our ab check").
#
#   sh tools/it-conform.sh            # the board
#   sh tools/it-conform.sh --gaps     # only the rows we fail, with the
#                                     #   note that says what each tests
#
# WHAT THIS IS. tests/corpus/openmpt-tests/ holds all 140 modules
# published at https://resources.openmpt.org/player_tests/it/ — the
# suite OpenMPT itself uses to pin IT replay semantics, each module
# built so a wrong engine is AUDIBLE and each one documented on
# https://wiki.openmpt.org/Development:_Test_Cases/IT. Until this
# session DUET held 15 of them and scored FIVE, in tools/it-ab.sh's
# `openmpt instrument tests` section. The other 135 had no row.
#
# WHY IT IS NOT JUST MORE it-ab ROWS. A `corr` row is an RMS-envelope
# correlation against openmpt123, and for most of these files that is
# the WRONG instrument — three quarters of them are built to be judged
# by the left channel against the right, or by a silence that a
# scale-invariant correlation cannot see at all. tools/it-conform.py
# carries the reasoning, the four judges, and THE TABLE that says which
# judge each file gets and why. Read that header before adding a row.
#
# THE BAR. `-- N files: P PASS, G GAP` and DRIFT 0. A GAP is a known,
# named, scored defect — 69 of them today — and the count is the honest
# statement of DUET's IT conformance. DRIFT is the regression bar: a row
# that moved off the number this tree measured at pinning, which is a
# change in OUR engine and has to be explained. The script exits
# non-zero on DRIFT, never on a GAP.
#
# LEN-DIFF IS THE SEVEREST THING THE BOARD SAYS: a render whose LENGTH
# disagrees with the oracle's is not slightly wrong, it is not playing
# the file. There were three at pinning and there are none now (s148,
# XXVI.b): NoMapEffects was a real engine defect, test-notes1c was the
# SUITE's own accounting (the oracle played all five of its subsongs),
# and allvalues is RULED legitimate and prints LEN-RULED.
#
# it-ab.sh's five openmpt rows STAY where they are: they are the M4
# board's own history, cited across internal_docs/, and three of them
# (EnvLoops, dct, s77) now have a second, sharper row here.
set -e
T="${IT_CONFORM_DIR:-/tmp/it-conform}"
CORPUS=tests/corpus/openmpt-tests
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

# THE ORACLE CACHE KNOWS WHAT MADE IT (s148). Our renders are re-made
# whenever the binary is newer; the oracle's were kept forever, so a
# change to the command above — a flag, a rate, the cap — would have
# been scored against references the old command made, silently and for
# as long as the directory survived. The stamp is the command itself.
STAMP="$OMP --end-time $CAP"
if [ "$(cat "$T/.oracle-stamp" 2>/dev/null)" != "$STAMP" ]; then
    rm -f "$T"/*.it.wav
    printf '%s' "$STAMP" > "$T/.oracle-stamp"
fi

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
done
echo "== THE CONFORMANCE SUITE — $n openmpt IT player tests, both engines =="
python3 tools/it-conform.py "$T" "$@"
