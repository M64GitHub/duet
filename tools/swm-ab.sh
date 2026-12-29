#!/bin/sh
# SWM oracle A/B over every .swm/.sid export pair in the SID-Wizard tree.
#
#   sh tools/swm-ab.sh reg   [seconds]   register-level scoreboard (primary)
#   sh tools/swm-ab.sh audio [seconds]   envelope-correlation sweep
#
# reg:   our --swm-trace vs REGTRACE'd sidrender, per-call via
#        trace_diff.py (cycle-true bucketing, constant offset = the ref's
#        one-frame init lead). Score = mismatched register writes; the
#        NORMAL-driver rows are the exactness bar (0 = byte-exact).
# audio: regplay(trace) vs sidrender(.sid) — same emulator, same pacing
#        (framecycles), same SID model (from the header), writes
#        interleaved at instruction spacing. Secondary, rig-limited.
#
# Driver types come from the tune header (+$13) and match what SID-Maker
# embedded (verified: the byte inside each export equals the .swm's).
# We implement NORMAL; light/extra/bare/demo rows document the gap.
set -e
MODE="${1:-reg}"
SECS="${2:-30}"
SW="${SW:-../SID-Wizard-1.97-sources-examples}"
EX=$SW/native/examples
RX=$SW/resources/examples
T="${SWM_AB_DIR:-/tmp/swm-ab}"
# $DUET_BIN names a DIFFERENT binary, the way tools/it-worst.sh does:
# build the baseline tag into a --prefix, point DUET_BIN at it, run into
# a second $SWM_AB_DIR and diff the two boards. That is how a task
# measures its own payoff without swapping what is in zig-out (s147).
BIN=${DUET_BIN:-./zig-out/bin/duet}
mkdir -p "$T"

PAIRS="
bronkosaurus:$EX/bronkosaurus.swm:$EX/sid-exports/bronkosaurus.sid:normal
c0z-50shades:$EX/c0z-50shades.swm:$EX/sid-exports/c0z-50shades.sid:normal
csillag102:$EX/swm-more/csillag102.swm:$EX/sid-exports/csillag102.sid:normal
euphoria:$EX/euphoria.swm:$EX/sid-exports/euphoria.sid:normal
flashitback:$EX/flashitback.swm:$EX/sid-exports/flashitback.sid:normal
futuco:$EX/futuco.swm:$EX/sid-exports/futuco.sid:normal
kerekesintro:$EX/kerekesintro.swm:$EX/sid-exports/kerekesintro.sid:normal
lenore:$EX/swm-more/lenore.swm:$EX/sid-exports/lenore.sid:normal
nepzenek:$EX/nepzenek.swm:$EX/sid-exports/nepzenek.sid:normal
pimpmycomm:$EX/pimpmycomm.swm:$EX/sid-exports/pimpmycomm.sid:normal
rain8580:$EX/rain8580.swm:$EX/sid-exports/rain8580.sid:normal
vn-waiting:$EX/vn-waiting.swm:$EX/sid-exports/vn-waiting.sid:normal
congabeat:$EX/swm-more/extra/congabeat.swm:$EX/sid-exports/congabeat.sid:extra
glacialblues:$EX/swm-more/extra/glacialblues.swm:$EX/sid-exports/glacialblues.sid:extra
oakyardmemo:$EX/swm-more/extra/oakyardmemo.swm:$EX/sid-exports/oakyardmemo.sid:extra
cloudlessr:$EX/swm-more/light/cloudlessr.swm:$EX/sid-exports/cloudlessr.sid:light
versenyvagym:$EX/swm-more/light/versenyvagym.swm:$EX/sid-exports/versenyvagym.sid:light
kicksamule:$EX/swm-more/bare/kickslamule.swm:$EX/sid-exports/kicksamule.sid:bare
demo-example:$EX/swm-more/demo/demo-example.swm:$EX/sid-exports/demo-example.sid:demo
childhood:$EX/childhood.sws:$EX/sid-exports/childhood-2SID.sid:normal-2SID
egblues:$RX/egblues.sws:$EX/sid-exports/egblues-2SID.sid:normal-2SID
chb-stickman:$RX/chb-stickman.sws:$RX/new-sid-exports/chb-stickman.sid:normal-2SID
newwave:$EX/newwave.swt:$EX/sid-exports/newwave-3SID.sid:normal-3SID
ramos:$RX/ramos.swt:$EX/sid-exports/ramos-3SID.sid:normal-3SID
techno:$EX/techno.swt:$EX/sid-exports/techno-3SID.sid:normal-3SID
thizizda:$RX/thizizda.swt:$EX/sid-exports/thizizda-3SID.sid:normal-3SID
4sid-example:$RX/4sid-example.swq:$RX/new-sid-exports/4SID-example.sid:normal-4SID
"

echo "$PAIRS" | while IFS=: read -r name swm sid drv; do
  [ -z "$name" ] && continue
  out=$($BIN --swm-trace "$T/$name.trace" --seconds "$SECS" "$swm" 2>&1)
  fspeed=$(echo "$out" | sed -n 's/.*fspeed \([0-9]*\)x.*/\1/p')
  [ -z "$fspeed" ] && { echo "$name: TRACE FAILED: $out"; continue; }
  case "$swm" in *.sws) sids=2 ;; *.swt) sids=3 ;; *.swq) sids=4 ;; *) sids=1 ;; esac
  info=$(REGTRACE=$T/$name.rtrace ./tools/sidrender "$sid" "$T/$name-ref.wav" "$SECS" 1 $sids 2>&1 >/dev/null)
  cyc=$(echo "$info" | sed -n 's/.*framecycles \([0-9]*\).*/\1/p')
  model=$(echo "$info" | sed -n 's/.*model \([0-9]*\).*/\1/p')
  [ -z "$cyc" ] && cyc=19656
  [ -z "$model" ] && model=8580

  if [ "$MODE" = reg ]; then
    calls=$((SECS * 50 * fspeed))
    res=$(python3 tools/trace_diff.py "$T/$name.trace" "$T/$name.rtrace" "$fspeed" \
          --calls "$calls" --cycles "$cyc" 2>/dev/null)
    off=$(echo "$res" | sed -n 's/call offset \(-*[0-9]*\) (mismatch score \([0-9]*\).*/off=\1 score=\2/p')
    top=$(echo "$res" | awk '/mismatches per reg/{f=1;next} f{gsub(/^ +/,"");print $1"="$2}' \
          | sort -t= -k2 -rn | head -4 | tr '\n' ' ')
    printf "%-13s %-6s %sx  %-18s top: %s\n" "$name" "$drv" "$fspeed" "$off" "$top"
  else
    ./tools/regplay "$T/$name.trace" "$T/$name-ours.wav" "$fspeed" "$SECS" "$cyc" "$model" >/dev/null 2>&1
    corr=$(python3 tools/swm_compare.py "$T/$name-ours.wav" "$T/$name-ref.wav")
    line1=$(echo "$corr" | sed -n '1s/envelope correlation //p')
    line2=$(echo "$corr" | sed -n '2s/per-quarter: //p')
    printf "%-13s %-6s %sx %s %s   Q: %s\n" "$name" "$drv" "$fspeed" "$model" "$line1" "$line2"
  fi
done
