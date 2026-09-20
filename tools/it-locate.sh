#!/bin/sh
# it-locate — WHICH KIND of wrong is it? (s147, T1: the locator that follows
# the detector.) tools/it-audition.sh says a file plays wrong; this one says
# whether the wrongness is a CLOCK offset or a VOICE difference, which are two
# different roads. Same renders as the audition (ours vs openmpt123, 30 s,
# 48 kHz), but scored through tools/swm_compare.py --per-quarter-lag: every
# quarter is aligned against the reference ON ITS OWN, so a small drift stops
# masquerading as a wrong note (FINDINGS F1 — a 20 ms slip is inaudible and
# takes an envelope correlation from 0.75 to 0.35).
#
#   sh tools/it-locate.sh [-s SECONDS] FILE.it ...      # default 30 s
#
# Per file: the class, the worst quarter honest (corr at its best lag) and
# naive (corr at lag 0), the largest lag any quarter wanted, whether that lag
# GROWS quarter by quarter, then the three quarter vectors. The classes:
#
#   CLOCK  naive worst < 0.90, honest worst >= 0.90 — the lag explains it all
#   VOICE  honest worst < 0.90, no quarter wants more than 10 ms — notes differ
#   MIXED  honest worst < 0.90 and some quarter wants >= 20 ms — both at once
#   OK     naive worst >= 0.90 — never was a lead at this length
#
# MONO yes = every quarter's lag is at least the one before it, same sign, and
# the last is larger than the first: the tell for cumulative tick arithmetic,
# one defect that accrues rather than a note the engine gets wrong.
#
# A file that fails to load prints LOAD-FAIL and its reason. Needs a built
# ./zig-out/bin/duet and openmpt123 (brew). Renders land in $IT_AB_DIR
# (default /tmp/it-locate). Filenames with spaces are fine — quote them.
# $DUET_BIN names a DIFFERENT binary, which is how a task measures its own
# payoff: build the tag into a --prefix, point DUET_BIN at it, run the same
# files into a second $IT_AB_DIR, and diff the two boards (s147, XXV.f).
# Remember what this board CANNOT see: it is a MONO correlation, so a pan
# change moves nothing in it — read tools/wav_lr.py for that axis.
secs=30
[ "$1" = "-s" ] && { secs=$2; shift 2; }
T="${IT_AB_DIR:-/tmp/it-locate}"; mkdir -p "$T"
BIN=${DUET_BIN:-./zig-out/bin/duet}
[ -x "$BIN" ] || { echo "it-locate: $BIN missing - zig build first" >&2; exit 2; }
printf "%-42s %-5s %7s %7s %7s %4s  %-30s %-30s %s\n" \
  "file" "class" "honest" "naive" "maxlag" "mono" "honest quarters" "naive quarters" "lags (ms)"
for f in "$@"; do
  name=$(echo "$f" | tr '/ ' '__' | sed 's/\.it$//')
  if ! $BIN --render "$T/$name-ours.wav" --seconds "$secs" "$f" >"$T/$name.log" 2>&1; then
    printf "%-42s %-5s  LOAD-FAIL  %s\n" "$f" "-" "$(tail -1 "$T/$name.log" | cut -c1-60)"; continue
  fi
  cp "$f" "$T/$name.it"
  # --dither 0: the oracle dithers by default and is then not reproducible (s147 F14)
  openmpt123 --render --no-float --dither 0 --samplerate 48000 --channels 2 --force --end-time "$secs" "$T/$name.it" >/dev/null 2>&1
  out=$(python3 tools/swm_compare.py "$T/$name-ours.wav" "$T/$name.it.wav" --per-quarter-lag)
  sum=$(echo "$out" | sed -n 's/^honest: //p')
  [ -n "$sum" ] || { printf "%-42s %-5s  COMPARE-FAIL\n" "$f" "-"; continue; }
  python3 -c "
import sys
f, s = sys.argv[1], sys.argv[2]
h = [float(x) for x in s.split('naive:')[0].split()]
n = [float(x) for x in s.split('naive:')[1].split('lags:')[0].split()]
g = [int(x) for x in s.split('lags:')[1].split()]
hw, nw, ml = min(h), min(n), max(abs(x) for x in g)
cls = 'OK' if nw >= 0.90 else 'CLOCK' if hw >= 0.90 else 'VOICE' if ml <= 10 else 'MIXED'
nz = [x for x in g if x]
mono = (ml > 0 and abs(g[-1]) > abs(g[0])
        and all(abs(g[i+1]) >= abs(g[i]) for i in range(3))
        and (all(x > 0 for x in nz) or all(x < 0 for x in nz)))
q = lambda v: ' '.join(f'{x:+.3f}' for x in v)
print(f'{f:<42} {cls:<5} {hw:>+7.3f} {nw:>+7.3f} {ml:>5} ms {\"yes\" if mono else \"no\":>4}  '
      f'{q(h):<30} {q(n):<30} {\" \".join(str(x) for x in g)}')
" "$f" "$sum"
done
