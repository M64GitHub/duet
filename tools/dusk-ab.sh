#!/bin/sh
# DUSK golden pins — XIV.g THE FREEZE, dust-ab's twin one bank over.
# DUSK has no external reference implementation, so WE ARE OUR OWN (the
# determinism law: a render is a pure function of the file). Every
# corpus .zon is rendered AND traced; the wav must sit on its sha256
# pin and the trace must be byte-identical to the stored golden.
#
#   sh tools/dusk-ab.sh          # the scoreboard (the bar: 9/9 + 9/9)
#   sh tools/dusk-ab.sh bless    # re-bless EXPLICITLY after a ruled change
#
# THE RE-BLESS DISCIPLINE (DESIGN-DUSK §13 + §23): a moved pin is a
# REGRESSION unless the session ruled the change. A deliberate re-bless
# ships with (1) a MANIFEST/DESIGN-DUSK note saying what moved and why,
# and (2) the engine-version conversation: if the change alters how an
# EXISTING v1 patch sounds, that is ENGINE_DUSK_V2 + an explicit
# migration, not a quiet new truth. `bless` prints exactly what it is
# blessing away so the note can quote it.
#
# The trace (--dusk-trace) is the AUDITABLE half: DUSK has no chip, so
# it records the NOTE ENGINE'S DECISION STREAM — births, steals,
# releases, re-gates, glides, slides, macro writes — each line an
# absolute sample, the event, and the road it came in on. When a pin
# moves, the diff names them; a wav moved with its trace identical =
# the DSP side (oscillator/SVF/envelope/strip/FX), not the dispatch —
# OR THE SONG'S IT SIDE (s171): every row is an IT song, the acid pair
# plays an IT kit, and s160's IT mixer moved those two pins unseen for
# eleven sessions. `--render x.wav --stems` with a stashed build and
# this one names the strip; then wav_level/wav_pitch. So run this after
# any IT engine change too, not only after touching DUSK. Goldens:
# tests/golden/dusk/ (traces gzip -n, so an unchanged bless writes
# unchanged bytes).
#
# No --seconds: a DUSK corpus render stops at the song's own end (the
# BATTERY's render commands, verbatim), and the pinned length rides in
# PINS as information. Renders are 48 kHz PCM16.
set -e
T="${DUSK_AB_DIR:-/tmp/dusk-ab}"
mkdir -p "$T"
BIN=./zig-out/bin/duet
G=tests/golden/dusk
PINS="$G/PINS"
MODE="${1:-check}"

# one row per corpus .zon (MANIFEST § dusk/), the letters' own order
ROWS="dusk-first dusk-tables dusk-strips dusk-filter dusk-mod dusk-poly \
dusk-dialect acid-demo acid-demo2"

wav_ok=0; trace_ok=0; n=0; fail=0

render_one() { # render_one <name> -> $T/<name>.wav + .trace, $secs/$peak set
  line=$($BIN --render "$T/$1.wav" --dusk-trace "$T/$1.trace" \
      "tests/corpus/dusk/$1.zon" 2>&1 | sed -n 's/^rendered \([0-9.]*\)s  peak \([0-9.]*\).*/\1 \2/p')
  secs=${line%% *}
  peak=${line##* }
}

sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

if [ "$MODE" = bless ]; then
  mkdir -p "$G"
  {
    echo "# DUSK golden pins — blessed $(date +%Y-%m-%d) by tools/dusk-ab.sh bless"
    echo "# A re-bless is EXPLICIT: it ships with a MANIFEST/DESIGN-DUSK note"
    echo "# and, if a v1 patch now SOUNDS different, the engine-version bump."
    echo "# name seconds wav-sha256 peak"
  } > "$PINS.new"
  for name in $ROWS; do
    render_one "$name"
    new_sha=$(sha "$T/$name.wav")
    old_sha=$(awk -v n="$name" '$1==n{print $3}' "$PINS" 2>/dev/null || true)
    if [ -n "$old_sha" ] && [ "$old_sha" != "$new_sha" ]; then
      echo "  $name: wav pin MOVED ($old_sha -> $new_sha) — quote the reason in the note"
    fi
    if [ -f "$G/$name.trace.gz" ] && ! gunzip -c "$G/$name.trace.gz" 2>/dev/null |
        cmp -s - "$T/$name.trace"; then
      echo "  $name: trace golden MOVED — the diff being blessed away:"
      gunzip -c "$G/$name.trace.gz" | diff - "$T/$name.trace" | head -16 | sed 's/^/    /'
    fi
    gzip -n -9 -c "$T/$name.trace" > "$G/$name.trace.gz"
    echo "$name $secs $new_sha $peak" >> "$PINS.new"
  done
  mv "$PINS.new" "$PINS"
  echo "blessed $(echo $ROWS | wc -w | tr -d ' ') rows -> $G/"
  exit 0
fi

[ -f "$PINS" ] || { echo "dusk-ab: no pins yet — run: sh tools/dusk-ab.sh bless"; exit 1; }
echo "dusk-ab: renders + traces vs $G"
for name in $ROWS; do
  n=$((n + 1))
  render_one "$name"
  want_sha=$(awk -v n="$name" '$1==n{print $3}' "$PINS")
  want_peak=$(awk -v n="$name" '$1==n{print $4}' "$PINS")
  got_sha=$(sha "$T/$name.wav")
  if [ "$got_sha" = "$want_sha" ]; then
    w="wav ok"; wav_ok=$((wav_ok + 1))
  else
    w="wav MOVED (peak $want_peak -> $peak)"; fail=1
  fi
  if gunzip -c "$G/$name.trace.gz" 2>/dev/null | cmp -s - "$T/$name.trace"; then
    t="trace ok"; trace_ok=$((trace_ok + 1))
  else
    t="trace MOVED"; fail=1
  fi
  printf '  %-14s %-38s %s\n' "$name" "$w" "$t"
  if [ "$t" = "trace MOVED" ]; then
    gunzip -c "$G/$name.trace.gz" 2>/dev/null | diff - "$T/$name.trace" | head -12 | sed 's/^/      /'
    echo "      (full diff: gunzip -c $G/$name.trace.gz | diff - $T/$name.trace)"
  elif [ "$w" != "wav ok" ]; then
    echo "      trace identical = the DSP side moved (osc/SVF/env/strip/FX) or the song's IT side:"
    echo "      --stems vs a stashed build names the strip (CHnn = IT), wav_level/wav_pitch measure it"
  fi
done
echo "dusk-ab: $wav_ok/$n renders, $trace_ok/$n traces on their pins"
if [ "$fail" -ne 0 ]; then
  echo "  a moved pin is a REGRESSION unless this session ruled the change;"
  echo "  a ruled one re-blesses: sh tools/dusk-ab.sh bless (+ the MANIFEST note)"
  exit 1
fi
