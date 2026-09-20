#!/bin/sh
# it-worst — WHERE is it wrong? (s147, XXV.g: the third lens, after the
# detector and the classifier.) tools/it-audition.sh says a file plays wrong
# and tools/it-locate.sh says what KIND of wrong; neither says WHERE, and on
# a five-minute song that is the only question a bisect can act on.
#
#   sh tools/it-worst.sh [-w WINDOW] [-s SECONDS] FILE.it ...   # default 30 s
#
# Both engines render the WHOLE song (not a 30 s head — that is the other two
# tools' window, and the two disagree ON PURPOSE), then the pair is scanned in
# fixed WINDOW-second blocks by tools/swm_compare.py --worst-window: the worst
# surviving block WITH ITS TIMESTAMP, how many blocks are live, how many are
# dead, how many fall under 0.90, and when each bad one starts.
#
# WHY NOT QUARTERS, EITHER LENGTH (FINDINGS F50). A quarter of a 5-minute song
# is 75 s, so a local defect is diluted by the bulk that agrees: all 71 leads
# scored over their whole duration put only 10 under 0.90 against the 30 s
# head's 29. Quarters of a 30 s head have the opposite flaw — they see the
# opening and nothing else. A fixed window sees every part of the song at the
# same weight.
#
# WHY THE SILENCE GUARD (FINDINGS F51). A block where BOTH renders are silent
# is SKIPPED, because correlating silence against silence has no variance and
# scores 0.000 — which made `areality` (music ends at 3:30, --info claims 7:08)
# read as the worst file in the pool. A block where exactly ONE side is silent
# is NOT skipped: it scores -1.000, being the worst thing an engine can do.
#
# NARROWING. The board names the bad block; re-run the scorer alone on the two
# renders it left behind to take the window down to the bar:
#   python3 tools/swm_compare.py $T/NAME-ours.wav $T/NAME.it.wav \
#     --worst-window -w 2 --from 150 --to 180 --table
#
# A file that fails to load prints LOAD-FAIL and its reason. Needs a built
# ./zig-out/bin/duet and openmpt123 (brew). Renders land in $IT_AB_DIR
# (default /tmp/it-worst) — a directory of its OWN, because these renders are
# full-length and it-locate's are 30 s under the same names. Filenames with
# spaces are fine — quote them. $DUET_BIN names a DIFFERENT binary, which is
# how a task measures its own payoff (build the tag into a --prefix, point
# DUET_BIN at it, run into a second $IT_AB_DIR, diff the boards).
# Remember what this board CANNOT see: it is a MONO correlation, so a pan
# change moves nothing in it — read tools/wav_lr.py for that axis.
win=30; secs=
while :; do
  case "$1" in
    -w) win=$2; shift 2 ;;
    -s) secs=$2; shift 2 ;;
    *) break ;;
  esac
done
T="${IT_AB_DIR:-/tmp/it-worst}"; mkdir -p "$T"
BIN=${DUET_BIN:-./zig-out/bin/duet}
[ -x "$BIN" ] || { echo "it-worst: $BIN missing - zig build first" >&2; exit 2; }
printf "%-42s %8s %7s %7s %5s %5s %5s  %s\n" \
  "file" "length" "worst" "at" "live" "dead" "bad" "bad windows"
for f in "$@"; do
  name=$(echo "$f" | tr '/ ' '__' | sed 's/\.it$//')
  dur=$(openmpt123 --info "$f" 2>/dev/null | sed -n 's/^Duration *\.*: *//p' | head -1)
  if ! $BIN --render "$T/$name-ours.wav" ${secs:+--seconds "$secs"} "$f" >"$T/$name.log" 2>&1; then
    printf "%-42s %8s  LOAD-FAIL  %s\n" "$f" "$dur" "$(tail -1 "$T/$name.log" | cut -c1-60)"; continue
  fi
  cp "$f" "$T/$name.it"
  # --dither 0: the oracle dithers by default and is then not reproducible (s147 F14)
  openmpt123 --render --no-float --dither 0 --samplerate 48000 --channels 2 --force \
    ${secs:+--end-time "$secs"} "$T/$name.it" >/dev/null 2>&1
  out=$(python3 tools/swm_compare.py "$T/$name-ours.wav" "$T/$name.it.wav" --worst-window -w "$win")
  sum=$(echo "$out" | sed -n 's/^worst //p')
  [ -n "$sum" ] || { printf "%-42s %8s  SCAN-FAIL  %s\n" "$f" "$dur" "$(echo "$out" | tail -1 | cut -c1-60)"; continue; }
  python3 -c "
import re, sys
f, dur, s = sys.argv[1], sys.argv[2], sys.argv[3]
m = re.match(r'([+-][\d.]+) at (\S+).*live (\d+) dead (\d+).*under0.9 (\d+)', s)
bad = s.split('  .  bad ', 1)[1] if '  .  bad ' in s else ''
c, at, live, dead, nbad = m.group(1), m.group(2), m.group(3), m.group(4), m.group(5)
print(f'{f:<42} {dur:>8} {c:>7} {at:>7} {live:>5} {dead:>5} {nbad:>5}  {bad}')
" "$f" "$dur" "$sum"
done
