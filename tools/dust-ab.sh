#!/bin/sh
# DUST golden pins — XIII.f THE FREEZE. DUST has no external reference
# implementation, so WE ARE OUR OWN (the determinism law: a render is a
# pure function of the file). This battery makes that standing: every
# corpus .zon is rendered AND traced, the wav must sit on its sha256
# pin and the trace must be byte-identical to the stored golden.
#
#   sh tools/dust-ab.sh          # the scoreboard (the bar: 9/9 + 9/9)
#   sh tools/dust-ab.sh bless    # re-bless EXPLICITLY after a ruled change
#
# THE RE-BLESS DISCIPLINE (DESIGN-DUST §4.2 + §8l): a moved pin is a
# REGRESSION unless the session ruled the change. A deliberate re-bless
# ships with (1) a MANIFEST/DESIGN-DUST note saying what moved and why,
# and (2) the engine-version conversation: if the change alters how an
# EXISTING v1 patch sounds, that is ENGINE_DUST_V2 + an explicit
# migration, not a quiet new truth. `bless` prints exactly what it is
# blessing away so the note can quote it.
#
# The trace (--dust-trace) is the AUDITABLE half: when a pin moves, the
# diff names the register, the sample and the SOURCE that moved. A wav
# moved with its trace identical = the PCM side (amp ramp / strip / FX),
# not the register stream — OR THE SONG'S IT SIDE (s171): every row is
# an IT song whose rows and ticks carry the synth's notes. `--render
# x.wav --stems` with a stashed build and this one names the strip; then
# wav_level/wav_pitch. So run this after any IT engine change too, not
# only after touching DUST. Goldens: tests/golden/dust/ (traces gzip
# -n, so an unchanged bless writes unchanged bytes).
#
# Rows + seconds are the MANIFEST's own render commands. Renders are
# 48 kHz PCM16; peaks in PINS are the printed render-line peaks.
set -e
T="${DUST_AB_DIR:-/tmp/dust-ab}"
mkdir -p "$T"
BIN=./zig-out/bin/duet
G=tests/golden/dust
PINS="$G/PINS"
MODE="${1:-check}"

# name:seconds — one row per corpus .zon (MANIFEST § dust/)
ROWS="dust-demo:5 dust-tables:5 dust-strips:5 dust-mod:5 dust-topos:7 \
dust-wobble:6 dust-cloud:6 dust-dialect:6 dust-ampenv:6"

wav_ok=0; trace_ok=0; n=0; fail=0

render_one() { # render_one <name> <secs> -> $T/<name>.wav + .trace, $peak set
  peak=$($BIN --render "$T/$1.wav" --dust-trace "$T/$1.trace" \
      --seconds "$2" "tests/corpus/dust/$1.zon" 2>&1 |
    sed -n 's/.*peak \([0-9.]*\).*/\1/p' | head -1)
}

sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

if [ "$MODE" = bless ]; then
  mkdir -p "$G"
  {
    echo "# DUST golden pins — blessed $(date +%Y-%m-%d) by tools/dust-ab.sh bless"
    echo "# A re-bless is EXPLICIT: it ships with a MANIFEST/DESIGN-DUST note"
    echo "# and, if a v1 patch now SOUNDS different, the engine-version bump."
    echo "# name seconds wav-sha256 peak"
  } > "$PINS.new"
  for row in $ROWS; do
    name=${row%%:*}; secs=${row##*:}
    render_one "$name" "$secs"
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

[ -f "$PINS" ] || { echo "dust-ab: no pins yet — run: sh tools/dust-ab.sh bless"; exit 1; }
echo "dust-ab: renders + traces vs $G"
for row in $ROWS; do
  name=${row%%:*}; secs=${row##*:}
  n=$((n + 1))
  render_one "$name" "$secs"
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
    echo "      trace identical = the PCM side moved (amp/strip/FX) or the song's IT side:"
    echo "      --stems vs a stashed build names the strip (CHnn = IT), wav_level/wav_pitch measure it"
  fi
done
echo "dust-ab: $wav_ok/$n renders, $trace_ok/$n traces on their pins"
if [ "$fail" -ne 0 ]; then
  echo "  a moved pin is a REGRESSION unless this session ruled the change;"
  echo "  a ruled one re-blesses: sh tools/dust-ab.sh bless (+ the MANIFEST note)"
  exit 1
fi
