#!/bin/sh
# IT oracle A/B — our --render vs openmpt123 --render over the
# instrument-bearing corpus. RMS-envelope Pearson correlation via
# tools/swm_compare.py (50 ms windows, mono mix, ±1 s lag search).
# This is the M4 oracle, COMMITTED at last (I.2a) — before this it
# lived in shell history and DESIGN.md quoted unreproducible numbers.
#
#   sh tools/it-ab.sh            # the scoreboard
#
# Rows: tests/corpus/inst/ (one instrument behavior per file — see
# tests/corpus/MANIFEST.md) plus the instrument-mode openmpt tests,
# the patloop transport rows and classics. semantics.it is a PARSE
# probe (asserted field-by-field in src/it/tests.zig), not an audio
# row. beyond_the_network.it is skipped on purpose: our subsong-0
# render is 31 min and openmpt123's would be 41 (it concatenates the
# seven hidden subsongs behind the B00 — s31 settled that this is
# accounting, not a bug). The two PAN rows print STEREO THIRDS
# (tools/wav_lr.py) instead of a correlation — a mono mix cannot see a
# pan bug; compare the two lines section by section.
#
# EXPECTED column pinned 2026-08-06 (I.2a, session 26); filter rows +
# classic re-pins 2026-08-07 (I.3d, session 30); patloop rows 2026-08-07
# (I.3d+, session 31). A measured score more than 0.03 away prints
# DRIFT. Known ceilings:
#   1_channel_moog / razorbck — the FILTER plays since I.3d (flt-*) and
#     the TRANSPORT is openmpt-law since I.3d+ (patloop-*): their
#     remaining gap is neither. The old "SBx loop-timing drift" claim
#     was a LAG-MAP ARTIFACT — inside a loop the material repeats at
#     the phrase period, so a lag search re-correlates at that period
#     even when timing is exact (GOTCHAS § The oracle). Durations:
#     moog matches openmpt to the sample; razorbck/beyond only differ
#     because openmpt123 CONCATENATES hidden subsongs (--info sums all
#     of them) while we play subsong 0, which is what Impulse Tracker
#     itself does.
#   env-pitch — RMS is nearly blind to pitch; the row only catches
#     catastrophe. The vibrato comparator (backlog) is its real judge.
#   EnvLoops/s77/dct — the M4 scores exactly (0.82/0.91/0.88 in
#     DESIGN.md), now reproducible.
# Absolute RMS differs ~2x between the engines (gain conventions);
# correlation is scale-invariant and wav_lr compares SIDE and SHAPE,
# so neither check cares.
#
# THE PAN VERDICT (dpan-priority, pinned 2026-08-06): when both default
# pans are set, the SAMPLE's wins — openmpt renders section 1 hard LEFT.
# player.zig:1214 (sample pan applied last, unconditionally) is CORRECT;
# a schism reading once suggested the opposite. Do not "fix" it.
set -e
T="${IT_AB_DIR:-/tmp/it-ab}"
mkdir -p "$T"
BIN=./zig-out/bin/duetracker
OMP="openmpt123 --render --no-float --samplerate 48000 --channels 2 --force"

corr() { # corr <name> <file> <expect> [seconds-cap]
  name=$1 file=$2 expect=$3 secs=${4:-0}
  if [ "$secs" -gt 0 ]; then
    $BIN --render "$T/$name-ours.wav" --seconds "$secs" "$file" >/dev/null 2>&1
  else
    $BIN --render "$T/$name-ours.wav" "$file" >/dev/null 2>&1
  fi
  cp "$file" "$T/$name.it"
  $OMP --end-time "$secs" "$T/$name.it" >/dev/null 2>&1
  c=$(python3 tools/swm_compare.py "$T/$name-ours.wav" "$T/$name.it.wav" \
      | sed -n '1s/envelope correlation \([+-][0-9.]*\).*/\1/p')
  flag=$(python3 -c "print('DRIFT' if abs($c - ($expect)) > 0.03 else '')")
  printf "%-16s %s  expect %s  %s\n" "$name" "$c" "$expect" "$flag"
}

swing() { # swing <name> <file> — the RANDOM-VOLUME judge (I.2e).
  # Correlation CANNOT judge randomness: a no-swing build correlates
  # with openmpt BETTER than a differently-swung one (0.90 vs 0.85,
  # measured s28), because the on/off structure dominates Pearson. The
  # judge is the per-note level SPREAD (tools/wav_swing.py): RV 50 on
  # a half gv term -> CV ~0.22-0.26 on BOTH engines, 0.000 with the
  # swing missing. Both must land in [0.15, 0.35]; the ref re-rolls
  # its RNG every render, ours is fixed-seed — only the STATISTIC has
  # to agree, never the sequence.
  name=$1 file=$2
  $BIN --render "$T/$name-ours.wav" "$file" >/dev/null 2>&1
  cp "$file" "$T/$name.it"
  $OMP "$T/$name.it" >/dev/null 2>&1
  o=$(python3 tools/wav_swing.py "$T/$name-ours.wav")
  r=$(python3 tools/wav_swing.py "$T/$name.it.wav")
  ocv=$(echo "$o" | awk '{print $2}')
  rcv=$(echo "$r" | awk '{print $2}')
  flag=$(python3 -c "print('' if 0.15 <= $ocv <= 0.35 and 0.15 <= $rcv <= 0.35 else 'SWING-DIFF')")
  printf "%-16s ours %s   ref %s  %s\n" "$name" "$o" "$r" "$flag"
}

pan() { # pan <name> <file>  — stereo thirds; PAN-DIFF if the side
        # signature (the L/R/= letters) disagrees between the renders
  name=$1 file=$2
  $BIN --render "$T/$name-ours.wav" "$file" >/dev/null 2>&1
  cp "$file" "$T/$name.it"
  $OMP "$T/$name.it" >/dev/null 2>&1
  o=$(python3 tools/wav_lr.py "$T/$name-ours.wav" 3)
  r=$(python3 tools/wav_lr.py "$T/$name.it.wav" 3)
  osig=$(echo "$o" | grep -oE '[0-9]:[LR=]' | tr -d '\n')
  rsig=$(echo "$r" | grep -oE '[0-9]:[LR=]' | tr -d '\n')
  flag=""
  [ "$osig" = "$rsig" ] || flag=PAN-DIFF
  printf "%-16s ours  %s\n" "$name" "$o"
  printf "%-16s ref   %s  %s\n" "" "$r" "$flag"
}

echo "== the instrument corpus (tests/corpus/inst) =="
corr env-decay      tests/corpus/inst/env-decay.it      +1.000
corr env-sustain    tests/corpus/inst/env-sustain.it    +1.000
corr env-loop       tests/corpus/inst/env-loop.it       +0.992
corr env-carry      tests/corpus/inst/env-carry.it      +1.000
corr env-pitch      tests/corpus/inst/env-pitch.it      +0.986
corr nna-modes      tests/corpus/inst/nna-modes.it      +0.995
corr fadeout-rates  tests/corpus/inst/fadeout-rates.it  +1.000
corr notemap-split  tests/corpus/inst/notemap-split.it  +0.999
swing rand-vol      tests/corpus/inst/rand-vol.it
# THE FILTER FOUR (I.3d) — the per-voice resonant lowpass against
# openmpt's own render: static cutoffs and the resonance ladder score
# PERFECT; the envelope sweep and the Zxx staircase carry small
# transition-timing residue (first-tick/interp), nothing spectral.
corr flt-static     tests/corpus/inst/flt-static.it     +1.000
corr flt-res        tests/corpus/inst/flt-res.it        +1.000
corr flt-env        tests/corpus/inst/flt-env.it        +0.966
corr flt-zxx        tests/corpus/inst/flt-zxx.it        +0.977

echo "== the pan rows (stereo thirds — expect 1:L 2:R 3:L on dpan, 1:L 2:R 3:= on pps) =="
pan env-pan       tests/corpus/inst/env-pan.it
pan dpan-priority tests/corpus/inst/dpan-priority.it
# pps-pan (I.2e): PPS 32 / PPC C-5 — C-4 hard L, C-6 hard R, C-5
# centred; the side signature must MATCH openmpt's (it does: 1:L 2:R
# 3:=, pinned session 28).
pan pps-pan       tests/corpus/inst/pps-pan.it

echo "== openmpt instrument tests =="
# EnvLoops +0.823 -> +0.825 and s77 +0.912 -> +0.999 in I.3d+ (s31):
# the envelope counter went openmpt's 1-shifted IT law (advance FIRST,
# apply at pos-1) and S7x became a PAUSE — the frozen value keeps
# applying, the counter stops — instead of a disable. s77's whole
# ceiling since M4 was that disable snapping the volume to 64.
corr EnvLoops tests/corpus/openmpt-tests/EnvLoops.it            +0.825
corr s77      tests/corpus/openmpt-tests/s77.it                 +0.999
corr dct      tests/corpus/openmpt-tests/dct_smp_note_test.it   +0.883

echo "== the transport laws (I.3d+ — tests/corpus/patloop + the two openmpt loop tests) =="
# Authored by mkit.py patloop-corpus; every position stream was traced
# against libopenmpt before pinning (the omptrace technique, GOTCHAS
# § The oracle). The DURATION is the assertion as much as the shape:
# pre-I.3d+ these read 0.4-6.3 s where the oracle plays 1.4-31.6 s.
corr pl-armcarry  tests/corpus/patloop/patloop-armcarry.it      +0.984
corr pl-listend   tests/corpus/patloop/patloop-listend.it       +0.984
corr pl-plain     tests/corpus/patloop/patloop-plain.it         +1.000
corr pl-target    tests/corpus/patloop/patloop-carrytarget.it   +0.996
corr pl-break     tests/corpus/patloop/patloop-breakinflight.it +0.956
corr pl-pastend   tests/corpus/patloop/patloop-pastend.it       +1.000
# the two openmpt originals the laws were named after: LoopBreak's
# five-pass Cxx/SBx dance (was +0.930 over a 1.6-vs-2.5 s truncation),
# sbx-priority's 31.5 s carried-count cycle (was 6.3 s of it)
corr LoopBreak     tests/corpus/openmpt-tests/LoopBreak.it      +0.965
corr sbx-priority  tests/corpus/openmpt-tests/sbx-priority.it   +0.999

echo "== instrument-mode classics (30 s cap) =="
corr dk-tune  tests/corpus/classics/dk-tune.it        +0.941 30
corr amber    tests/corpus/classics/amber.it          +0.999 30
# razorbck: +0.853 -> +0.831 when I.3d made its filters audible (s30).
# I.3d+ (s31) cleared the transport as a suspect: its one SB0/SB1 pair
# sits at ~38 s (outside this window) and plays to the openmpt law;
# the "7 s short" was openmpt123 concatenating the hidden subsong
# after its `---` (patterns 31/32). The residue is un-attributed —
# same class as moog's below.
corr razorbck tests/corpus/classics/razorbck.it       +0.832 30
# moog +0.706 -> +0.707 (I.2e PPS/RP) -> +0.771 (I.3d: IFC/IFR +
# filter envelopes + the openmpt seeding law + the feedback clamp).
# I.3d+ (s31) ELIMINATED the suspects one by one: the transport is
# INNOCENT (duration matches openmpt to the sample; the lag-map
# "drift" was the loop-period artifact), interpolation quality is
# worth only +0.01 (openmpt forced to linear/nearest: 0.780), volume
# ramping nothing, and the envelope-counter law landed without moving
# this row. What REMAINS is characterized: a 6-10 s window whose
# envelopes ANTI-correlate (-0.13) at every interpolation setting —
# the NNA-CONTINUE echo pileup (ins 1: 50-tick echo volenv, fade 0,
# looping filter env, IFC/IFR disabled = inherit) diverges at the
# VOICE level there. Next lead: how the reference's channel cutoff
# evolves under a filter env while CONT voices inherit from it.
corr moog     tests/corpus/classics/1_channel_moog.it +0.771 30
