#!/bin/sh
# it-audition — does DUET play THIS .it right? (s145: the s137 gallery hunt's
# method, promoted from a scratchpad to a tool.) Our --render vs openmpt123's
# over the first N seconds, RMS-envelope Pearson correlation overall and per
# quarter (tools/swm_compare.py, 50 ms windows, ±1 s lag search), one line per
# file — plus what openmpt123 says the song lasts. The bar the gallery used:
# every quarter ≥ 0.95 is OK, a quarter under 0.90 is DRIFT (an IT-engine
# lead — BACKLOG's list is made of these), between is a LOOK.
#
#   sh tools/it-audition.sh [-s SECONDS] FILE.it ...     # default 60 s
#
# THE LOCATOR THAT FOLLOWS THE DETECTOR (s147): a DRIFT row says the file
# plays wrong, not what KIND of wrong. `sh tools/it-locate.sh` re-scores the
# same renders with a per-quarter lag search and splits them into CLOCK (a
# small timing offset, which this script's single alignment cannot see and
# scores as a wrong note) and VOICE (the notes really differ). Run it on
# anything that lands here under 0.90 before chasing the file.
#
# A file that fails to load prints LOAD-FAIL and its reason. Needs a built
# ./zig-out/bin/duet and openmpt123 (brew). Renders land in $IT_AB_DIR
# (default /tmp/it-audition).
secs=60
[ "$1" = "-s" ] && { secs=$2; shift 2; }
T="${IT_AB_DIR:-/tmp/it-audition}"; mkdir -p "$T"
BIN=./zig-out/bin/duet
[ -x "$BIN" ] || { echo "it-audition: $BIN missing - zig build first" >&2; exit 2; }
printf "%-34s %8s %6s  %s\n" "file" "length" "corr" "quarters"
for f in "$@"; do
  name=$(basename "$f" .it)
  dur=$(openmpt123 --info "$f" 2>/dev/null | sed -n 's/^Duration *\.*: *//p' | head -1)
  if ! $BIN --render "$T/$name-ours.wav" --seconds "$secs" "$f" >"$T/$name.log" 2>&1; then
    printf "%-34s %8s  LOAD-FAIL  %s\n" "$name" "$dur" "$(tail -1 "$T/$name.log" | cut -c1-60)"; continue
  fi
  cp "$f" "$T/$name.it"
  # --dither 0: the oracle dithers by default and is then not reproducible (s147 F14)
  openmpt123 --render --no-float --dither 0 --samplerate 48000 --channels 2 --force --end-time "$secs" "$T/$name.it" >/dev/null 2>&1
  out=$(python3 tools/swm_compare.py "$T/$name-ours.wav" "$T/$name.it.wav")
  c=$(echo "$out" | sed -n '1s/envelope correlation \([+-][0-9.]*\).*/\1/p')
  q=$(echo "$out" | sed -n '2s/per-quarter: //p')
  v=$(python3 -c "
q=[float(x) for x in '$q'.split()]
print('OK' if min(q) >= 0.95 else 'DRIFT' if min(q) < 0.90 else 'LOOK')")
  printf "%-34s %8s %6s  %s  %s\n" "$name" "$dur" "$c" "$q" "$v"
done
