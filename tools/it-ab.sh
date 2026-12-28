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
# (I.3d+, session 31); pitch rows + classic re-pins 2026-08-07 (I.3d++,
# session 32 — the pitch-envelope UNIT SCALE went openmpt's law, half a
# semitone per unit, and razorbck jumped +0.832 -> +0.989: its
# "un-attributed residue" had been the halved scale all along). A
# measured score more than 0.03 away prints DRIFT. Known ceilings:
#   1_channel_moog — the FILTER plays since I.3d, the TRANSPORT is
#     openmpt-law since I.3d+, the pitch-envelope staircase LEAD is
#     interval-exact since I.3d++ (the solo probe's clean windows agree
#     to a fraction of a cent) and THE CLOCK AGREES since s147.
#     This paragraph used to say the residue was "the s31-characterized
#     NNA-CONTINUE voice-level pileup divergence". It was not: it was
#     mostly THE TICK (s147, T2/T4 — F7/F10/F13, archived in
#     internal_docs/HISTORY.md: The old plans/CORRECTIONS.md).
#     moog runs BPM 176, where a tick is 681.818 samples; we CARRIED
#     that remainder and openmpt FLOORS it (measured sample-exactly with
#     tools/omptick.c, 0.0 residual over 8 files / 7 BPMs), so we ran
#     0.12% slow and read 60 ms late over 45 s and an RMS envelope
#     correlation read that as beat placement. Dropping the carry —
#     internal_docs/SETTLED.md, THE TICK TRUNCATES — took this row from
#     +0.899 to +0.992 and its level row from median 0.85 dB to 0.26.
#     WHAT IS LEFT, for whoever picks it up: about 0.008 of correlation,
#     and a TRANSPORT-END difference of 1216 frames — our render is
#     3141632 frames against openmpt's 3142848, ~1.8 ticks. That is not
#     the clock (the clock now agrees per tick) and it is not the
#     durations either: a duration is a row walk in exact arithmetic and
#     both engines' agree, which is exactly the trap F8 names — this
#     comment claimed "moog matches openmpt to the sample" for five
#     sessions while the two RENDERS differed. razorbck/beyond differ
#     for an unrelated reason: openmpt123 CONCATENATES hidden subsongs
#     while we play subsong 0, like Impulse Tracker itself.
#   env-pitch — RMS is nearly blind to pitch; the CORRELATION row only
#     catches catastrophe. Its real judge exists now: the pitch row
#     below (tools/wav_pitch.py, the I.3d++ vibrato comparator).
#   EnvLoops/dct — pinned where the rows below say (+0.994, +0.883);
#     the ceilings are measured, not targets. s77 was one of them at
#     +0.999 and reaches +1.000 with the tick (s147).
# Absolute RMS differs ~2x between the engines (gain conventions);
# correlation is scale-invariant and wav_lr compares SIDE and SHAPE,
# so neither check cares.
#
# FIVE ROWS RE-PINNED s150 (D4 THE STALE-PIN SWEEP), none of them a
# regression: env-pitch +0.987 -> +0.991, nna-modes +0.995 -> +1.000,
# pitch-scale +0.981 -> +0.982, autovib +0.976 -> +0.975 and moog
# +0.994 -> +0.995. All five sit inside the 0.03 DRIFT bar, so nothing
# ever flagged and nobody looked. Four moved at s147's T4 (THE TICK
# TRUNCATES, which re-pinned the rows it went looking at and not these)
# and moog at s149's XXVI.a/7, one commit after XXVI.a/6 had pinned it
# at +0.994. EVERY ONE WAS PROVEN A STALE PIN AND NOT A MOVE THE SAME
# WAY: the render at HEAD is `cmp`-identical to the same render from a
# build of the baseline tag (`env-cluster`, 730d287), so the number the
# file carried was already wrong when the tag was cut. That is the
# check to repeat before re-pinning anything here — a pin is stale only
# if the SOUND did not move.
#
# THE PAN VERDICT (dpan-priority, pinned 2026-08-06): when both default
# pans are set, the SAMPLE's wins — openmpt renders section 1 hard LEFT.
# player.zig's noteOn (the sample pan applied last, unconditionally) is CORRECT;
# a schism reading once suggested the opposite. Do not "fix" it.
set -e
T="${IT_AB_DIR:-/tmp/it-ab}"
mkdir -p "$T"
BIN=./zig-out/bin/duet
# --dither 0 IS LOAD-BEARING (s147, T3 — F14, archived in HISTORY):
# openmpt123 defaults to --dither 1 (auto), so a 16-bit --render is
# dithered with a FRESH random sequence every run and two renders of the
# same file cmp differently. That put ~0.01 dB of run-to-run noise into
# every REF cell below (seen twice at s147) and makes no reference render
# cmp-able. Off, the oracle is bit-reproducible. DO NOT REMOVE IT.
OMP="openmpt123 --render --no-float --dither 0 --samplerate 48000 --channels 2 --force"

# OTHER PEOPLE'S MODULES are in local/_corpus/, and a copy of the
# repository may stand without them. Their rows then say NOT RUN and how
# to get the file, and the last line counts them: such a board is green
# for the rows above it, never for these.
notrun=0
here() { # here <name> <file>
  [ -f "$2" ] && return 0
  notrun=$((notrun + 1))
  case $2 in
  local/_corpus/openmpt-tests/*) how="tools/fetch-openmpt-tests.sh gets it" ;;
  *) how="not ours to pass on; tests/corpus/MANIFEST.md names its source" ;;
  esac
  printf "%-16s NOT RUN  %s is not here: %s\n" "$1" "$2" "$how"
  return 1
}

corr() { # corr <name> <file> <expect> [seconds-cap]
  # THE LENGTH COLUMN IS PART OF THE ROW (s155, XXV C6/PART 0 — F119).
  # Pearson runs over the OVERLAP, so a render that simply STOPS is
  # very nearly invisible to it: s154's fixture is 42 % short and still
  # scores +0.992 against a right render's +0.998, a fifth of this
  # script's own DRIFT bar. `dur` was built as a separate judge for the
  # one fixture that needed it; every `corr` row already renders BOTH
  # sides, so the same check costs nothing here and no row can hide a
  # transport that ends in the wrong place again. Same bar as `dur` and
  # as tools/it-conform.py: max(0.15 s, 3 % of the oracle), and no
  # pinned number to go stale. A CAPPED row caps both sides, so it
  # measures only the two engines' end-time rounding (~0.016 s).
  name=$1 file=$2 expect=$3 secs=${4:-0}
  here "$name" "$file" || return 0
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
  len=$(python3 - "$T/$name-ours.wav" "$T/$name.it.wav" <<'PYEOF'
import sys, wave
def secs(p):
    with wave.open(p) as w: return w.getnframes() / float(w.getframerate())
o, r = secs(sys.argv[1]), secs(sys.argv[2])
d = o - r
print("len %+6.2fs %s" % (d, "LEN-DIFF" if abs(d) > max(0.15, 0.03 * r) else ""))
PYEOF
)
  printf "%-16s %s  expect %s  %-6s %s\n" "$name" "$c" "$expect" "$flag" "$len"
}

dur() { # dur <name> <file> — THE LENGTH JUDGE (s154, XXV C5b).
  # Correlation CANNOT see a render that simply STOPS. Pearson runs
  # over the overlap, so a render 42 % short of the oracle still scores
  # **+0.992** where a right one scores +0.998 — 0.006 apart, a fifth of
  # this script's own DRIFT bar, which is a row that can never fail. The
  # tree has called a LEN-DIFF the severest thing a board can say since
  # s148 and it-ab had no road to it; this is that road. No pinned
  # number to go stale: the oracle is rendered beside us and the two
  # WAVS are measured. The bar is it-conform.py's own,
  # max(0.15 s, 3 % of the oracle) — the oracle's tail alone is ~0.05 s.
  name=$1 file=$2
  here "$name" "$file" || return 0
  $BIN --render "$T/$name-ours.wav" "$file" >/dev/null 2>&1
  cp "$file" "$T/$name.it"
  $OMP "$T/$name.it" >/dev/null 2>&1
  python3 - "$T/$name-ours.wav" "$T/$name.it.wav" "$name" <<'PYEOF'
import sys, wave
def secs(p):
    with wave.open(p) as w: return w.getnframes() / float(w.getframerate())
o, r, name = secs(sys.argv[1]), secs(sys.argv[2]), sys.argv[3]
bar = max(0.15, 0.03 * r)
d = o - r
print("%-16s ours %7.2fs  ref %7.2fs  diff %+6.2fs  %s"
      % (name, o, r, d, "LEN-DIFF" if abs(d) > bar else ""))
PYEOF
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
  here "$name" "$file" || return 0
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

pitch() { # pitch <name> <file> <bar-cents> — THE PITCH JUDGE (I.3d++).
  # RMS correlation is NEARLY BLIND to pitch: the halved-unit-scale bug
  # (every melodic interval at half height) scored +0.98 on env-pitch
  # and hid inside moog's 0.771 for five sessions until m64's EAR named
  # it. tools/wav_pitch.py measures per-window f0 by autocorrelation
  # (rough pass with an octave guard, long-lag refinement, parabolic
  # interpolation — plateaus resolve to 1-3 cents) and diffs the two
  # renders in CENTS; the median must sit under the bar or the verdict
  # line prints PITCH-DIFF.
  name=$1 file=$2 bar=$3
  here "$name" "$file" || return 0
  $BIN --render "$T/$name-ours.wav" "$file" >/dev/null 2>&1
  cp "$file" "$T/$name.it"
  $OMP "$T/$name.it" >/dev/null 2>&1
  v=$(python3 tools/wav_pitch.py ab "$T/$name-ours.wav" "$T/$name.it.wav" --bar "$bar" | tail -1)
  printf "%-16s %s\n" "$name" "$v"
}

pitch90() { # pitch90 <name> <file> <bar-cents> — THE PITCH JUDGE AT THE 90TH PERCENTILE (s165).
  # `pitch`'s MEDIAN cannot fail a defect that lives in a minority of
  # the windows (GOTCHAS, s162's F37): glissando-snap.it's unsnapped
  # render reads a median of 0.5 c and a p90 of 61.3 c. The same p90
  # it-conform's `pitch90`/`pitchvs` judges read, bar 20.
  name=$1 file=$2 bar=$3
  here "$name" "$file" || return 0
  $BIN --render "$T/$name-ours.wav" "$file" >/dev/null 2>&1
  cp "$file" "$T/$name.it"
  $OMP "$T/$name.it" >/dev/null 2>&1
  v=$(python3 tools/wav_pitch.py ab "$T/$name-ours.wav" "$T/$name.it.wav" --bar "$bar" | tail -1)
  p=$(printf "%s" "$v" | sed -n 's/.*p90 \([0-9.]*\)c.*/\1/p')
  flag=$(python3 -c "print('PITCH90-DIFF' if float('$p') > $bar else 'OK')")
  printf "%-16s p90 %sc  bar %sc  %s\n" "$name" "$p" "$bar" "$flag"
}

level() { # level <name> <file> <bar-db> [secs] — THE LOUDNESS JUDGE (s32).
  # Pearson is scale-invariant per window, so a voice playing at the
  # WRONG LEVEL barely moves a correlation row: the nna-keepvol bug
  # played the moog's lead +12.04 dB hot (an outgoing NNA voice
  # snapped to the sample default) while every row sat on its pin —
  # m64's ear caught it. tools/wav_level.py removes the engines'
  # global gain convention (~ -6 dB, itself pinned by these rows'
  # offsets) and flags residual per-window balance/envelope
  # divergence; the median must sit under the bar or LEVEL-DIFF
  # prints.
  name=$1 file=$2 bar=$3 secs=${4:-0}
  here "$name" "$file" || return 0
  if [ "$secs" -gt 0 ]; then
    $BIN --render "$T/$name-ours.wav" --seconds "$secs" "$file" >/dev/null 2>&1
  else
    $BIN --render "$T/$name-ours.wav" "$file" >/dev/null 2>&1
  fi
  cp "$file" "$T/$name.it"
  $OMP --end-time "$secs" "$T/$name.it" >/dev/null 2>&1
  v=$(python3 tools/wav_level.py ab "$T/$name-ours.wav" "$T/$name.it.wav" --bar "$bar" | tail -1)
  printf "%-16s %s\n" "$name" "$v"
}

pan() { # pan <name> <file> [sections=3]  — stereo sections; PAN-DIFF
        # if the side signature (the L/R/= letters) disagrees between
        # the renders. `sections` is 3 for the thirds rows and one per
        # BLOCK for a file built in blocks (panbrello.it: 7).
  name=$1 file=$2 secn=${3:-3}
  here "$name" "$file" || return 0
  $BIN --render "$T/$name-ours.wav" "$file" >/dev/null 2>&1
  cp "$file" "$T/$name.it"
  $OMP "$T/$name.it" >/dev/null 2>&1
  o=$(python3 tools/wav_lr.py "$T/$name-ours.wav" "$secn")
  r=$(python3 tools/wav_lr.py "$T/$name.it.wav" "$secn")
  osig=$(echo "$o" | grep -oE '[0-9]:[LR=]' | tr -d '\n')
  rsig=$(echo "$r" | grep -oE '[0-9]:[LR=]' | tr -d '\n')
  flag=""
  [ "$osig" = "$rsig" ] || flag=PAN-DIFF
  printf "%-16s ours  %s\n" "$name" "$o"
  printf "%-16s ref   %s  %s\n" "" "$r" "$flag"
}

panruled() { # panruled <name> <file> <sections> <signature>
        # THE ROW WHOSE ORACLE DOES NOT IMPLEMENT THE LAW (s153, C7).
        # Every other row here is judged against openmpt123. A
        # mono-flagged song cannot be: openmpt ignores the header's
        # stereo flag entirely (measured over eleven tracker stamps —
        # its render of tests/corpus/inst/mono-flag.it is BYTE-
        # IDENTICAL to its render of the twin with the bit set), so a
        # comparison against it would measure the oracle's omission and
        # nothing of ours. The pin is therefore the WRITTEN signature,
        # the way tools/it-conform.py's `sides` judge lets a file be
        # its own assertion, and the reference is printed beside it for
        # information only. SETTLED.md, DUET PLAYS IMPULSE TRACKER'S
        # LAW, is the ruling this row stands on.
  name=$1 file=$2 secn=$3 want=$4
  here "$name" "$file" || return 0
  $BIN --render "$T/$name-ours.wav" "$file" >/dev/null 2>&1
  cp "$file" "$T/$name.it"
  $OMP "$T/$name.it" >/dev/null 2>&1
  o=$(python3 tools/wav_lr.py "$T/$name-ours.wav" "$secn")
  r=$(python3 tools/wav_lr.py "$T/$name.it.wav" "$secn")
  osig=$(echo "$o" | grep -oE '[0-9]:[LR=]' | sed 's/^[0-9]://' | tr -d '\n')
  wsig=$(echo "$want" | tr -d ' ')
  flag=""
  [ "$osig" = "$wsig" ] || flag="PAN-DIFF (want $wsig, got $osig)"
  printf "%-16s ours  %s\n" "$name" "$o"
  printf "%-16s pin   %s  %s\n" "" "$want" "$flag"
  printf "%-16s omp   %s  (RULED: the oracle does not implement the flag)\n" "" "$r"
}

echo "== the instrument corpus (tests/corpus/inst) =="
corr env-decay      tests/corpus/inst/env-decay.it      +1.000
corr s78-env-on     tests/corpus/inst/s78-env-on.it     +1.000   # s158 XXVII.b: S78 turns a switched-off envelope ON for the note
corr d0f-first-tick tests/corpus/inst/d0f-first-tick.it +1.000   # s161 XXVII F23: D0F/DF0 also slide on tick 0 (was +0.980)
corr amiga-porta-top tests/corpus/inst/amiga-porta-top.it +1.000   # s161 XXVII: an Amiga glide past the ladder's top lands on its target (was +0.553)
corr offset-past-end tests/corpus/inst/offset-past-end.it +1.000   # s161 XXVII: an Oxx past the end is ignored, the note plays (was +0.671)
corr retrig-y0     tests/corpus/inst/retrig-y0.it     +1.000   # s161 XXVII: Qxy with y = 0 retriggers every tick (was +0.523)
corr dxy-both      tests/corpus/inst/dxy-both.it      +1.000   # s161 XXVII: D35 matches none of Dx0/D0x/DxF/DFx and does nothing (was +0.916)
corr tremor        tests/corpus/inst/tremor.it        +1.000   # s165 XXVII.f: Ixy gates x on / y off from tick 0, the +1 Old Effects' alone (was +0.807)
corr tremor-oldfx  tests/corpus/inst/tremor-oldfx.it  +1.000   # s165 XXVII.f: the same under Old Effects, x+1 / y+1 (was +0.781)
corr note-cut-sc0  tests/corpus/inst/note-cut-sc0.it  +0.996   # s165 XXVII.f: SC0 cuts on tick 1, as SC1 (was +0.328; Schism +0.996)
corr env-sustain    tests/corpus/inst/env-sustain.it    +1.000
corr env-loop       tests/corpus/inst/env-loop.it       +0.992
corr env-carry      tests/corpus/inst/env-carry.it      +1.000
corr env-pitch      tests/corpus/inst/env-pitch.it      +0.991   # re-pinned s150, D4
corr nna-modes      tests/corpus/inst/nna-modes.it      +1.000   # re-pinned s150, D4
corr fadeout-rates  tests/corpus/inst/fadeout-rates.it  +1.000
corr notemap-split  tests/corpus/inst/notemap-split.it  +0.999
swing rand-vol      tests/corpus/inst/rand-vol.it
# THE FILTER FOUR (I.3d) — the per-voice resonant lowpass against
# openmpt's own render: static cutoffs and the resonance ladder score
# PERFECT; the envelope sweep and the Zxx staircase carry small
# transition-timing residue (first-tick/interp), nothing spectral.
corr flt-static     tests/corpus/inst/flt-static.it     +1.000
corr flt-res        tests/corpus/inst/flt-res.it        +1.000
# flt-env +0.966 -> +0.968 in I.3d++: the filter role now consumes the
# same 1/8-unit envEvalScaled interpolation openmpt feeds
# SetupChannelFilter, so ramp sweeps stop snapping to whole units.
corr flt-env        tests/corpus/inst/flt-env.it        +0.968
corr flt-zxx        tests/corpus/inst/flt-zxx.it        +0.977
# THE TICK'S RESIDUE (s147, T4) — the row that would have caught the
# clock. Every other file in this corpus runs at tempo 125, where a tick
# at 48 kHz is 960 samples EXACTLY; this one walks 176/110/241 (residues
# .818/.909/.925) through Txx+Axx over 82.8 s, so the per-tick floor and
# a remainder carry end ~105 ms apart. Measured at authoring: the floor
# +1.000 at lag 0, a carry +0.704 at lag -50 ms. The arithmetic's own
# half of the pin is the unit test in src/player/player.zig.
corr tick-residue   tests/corpus/inst/tick-residue.it   +1.000
# IT SURROUND (s147, T5) — the row that would have caught the pan value
# that is not a position. ITTECH: "32 = central pan, 100 = Surround
# sound"; IT.TXT gives it an effect too (S91) and its own reset rule
# ("issuing either Xxx or S8x will cause the surround sound to be
# reset"). It mixes dead centre with ONE SIDE INVERTED, so this file's
# eight blocks alternate LOUD / SILENT in the MONO SUM and an engine
# that centres it without the flip plays them all loud. Measured at
# authoring: with surround +1.000, without it +0.478. Note the mono
# sum is the right judge here and wav_lr is not — surround reads '='
# on stereo thirds exactly like a centre pan, because only the SIGN
# differs. The small residue in blocks 5 and 7 (one 10 ms declick
# window each, ~1.3 % of the block) is the retrigger ramp starting
# from the stale gains of the note before, player.zig:2679 — it is
# not the surround law.
corr surround       tests/corpus/inst/surround.it       +1.000
# S9E / S9F PLAY BACKWARD (s147, T7) — the row that would have caught
# the SAMPLE'S DIRECTION. Neither command is in ITTECH.TXT or IT.TXT:
# they are ModPlug's S9x extensions, and they are in because BOTH
# reference players run them and real modules use them (7 of the 30
# leads still under 0.90 carry S9F; 0 of the 41 now OK do). The file's
# sample is three bursts at falling levels, so forward reads
# LOUD-MID-QUIET and reversed reads QUIET-MID-LOUD; seven of its nine
# blocks differ between an engine that plays the command and one that
# ignores it. Measured at authoring: with the commands +1.000 at lag 0,
# without them +0.375 at lag 250 ms (quarters +0.329 +0.037 +0.435
# +0.737). It is also the corpus's FIRST file with a ping-pong loop, a
# sustain loop of either kind, or any S9x past S91 — mkit could not
# even write those flags until this session.
corr play-backward  tests/corpus/inst/play-backward.it  +1.000
# THE DEFAULT PAN IS THE NOTE'S, NOT THE CHANNEL'S (s147, XXV.i) — the
# row that would have caught a default-panned sample TAKING the
# channel's pan, and its surround flag, for the rest of the song.
# ITTECH gives DfP as "Default Pan ... Bit 7 ON to USE" and is silent
# on how long it lasts; measured on openmpt, and schism carries the
# same rule under the quirk it names IT_DO_NOT_OVERRIDE_CHANNEL_PAN:
# the default pan lasts for THAT NOTE and the channel's own pan comes
# back at the next one. THIS FILE NEEDS BOTH JUDGES — the mono row
# below sees blocks 2 and 4 (a surround voice restored, so the sum
# cancels; an engine that latched the pan plays them LOUD) and the pan
# row sees block 7 (an Xxx pan restored, which a mono downmix cannot
# see at all, F44). Measured at authoring: with the restore +1.000,
# without it +0.594 (quarters +1.000 +0.279 +0.315 +1.000), and the
# side signature = = = R = L R L against a latching engine's
# = = = R R L R R. Sample mode on purpose: the corpus is nearly all
# instrument mode and the file that found this is not.
corr dpan-restore   tests/corpus/inst/dpan-restore.it   +1.000
# THE MONO-FLAGGED SONG (s153, C7) — the header's Flags bit 0 OFF, and
# a PAIR of files that differ in exactly that one byte. IT.TXT's SONG
# VARIABLES page, the screen every other Flags bit comes off, says what
# the bit does: "Playback - Mono: When you select mono playback, all
# stereo commands are essentially ignored", and of the separation two
# entries above it, "This value has no significance unless stereo
# playback is selected". So a mono-flagged song plays DEAD CENTRE and
# every road to a pan goes with it — the channel pan, S8x, Xxx, the
# default pan, SURROUND and PANBRELLO.
#
# THE TWIN IS THE ORACLE-JUDGED HALF and it carries both faces: it must
# score +1.000 and its side signature must match openmpt's cell for
# cell, which proves all eight pan roads still work. The MONO file's
# pan face is the `panruled` row below; its CORRELATION row is pinned
# at a DIVERGENCE, +0.510, and the whole of that divergence is block 2:
# a SURROUND voice, which openmpt cancels in the mono sum (it plays the
# file as if the flag were not there) and which IT plays at full in
# both channels because in a mono mix there is no other side to invert
# it into. DUET scored +1.000 here until s153 by cancelling it too —
# the pan POSITION was forced to centre and surround and panbrello were
# let past the override anyway.
corr mono-stereo    tests/corpus/inst/mono-flag-stereo.it  +1.000
corr mono-flag      tests/corpus/inst/mono-flag.it         +0.510

echo "== the pitch rows (I.3d++ — tools/wav_pitch.py, cents not correlation) =="
# pitch-scale.it is the UNIT-SCALE LADDER: plateaus of known envelope
# values whose openmpt render MEASURES the law — HALF A SEMITONE per
# unit, the x8 magnitude capped at 255 (the +32 rung really reads
# +1594c, the cap's 6-cent shave included). Its RMS row pins +0.981
# and would read the same with the scale halved — which is the whole
# argument for judging these files in cents.
corr  pitch-scale   tests/corpus/inst/pitch-scale.it    +0.982   # re-pinned s150, D4
pitch pitch-scale   tests/corpus/inst/pitch-scale.it    10
pitch env-pitch     tests/corpus/inst/env-pitch.it      10
# autovib.it (s32) wears 1_channel_moog's own sample-vibrato bytes
# (ViS 21 / ViD 22 / sweep 80, sine): the pitch row must show ours
# riding openmpt's exact curve — same phase, same 1.4 s sweep-in,
# ±34 cents at ~4.1 Hz (measured median 0.2c at pinning). The
# correlation row would read +0.976 with the feature MISSING TOO.
corr  autovib       tests/corpus/inst/autovib.it        +0.975   # re-pinned s150, D4
pitch autovib       tests/corpus/inst/autovib.it        10
# glissando-snap.it (s165, XXVII.f): S11 snaps a tone portamento UP to
# the sample's next semitone. A constant-level tone, so its corr reads
# +1.000 with the command MISSING, and the median reads 0.5 c: the p90
# is the judge (the unsnapped render 61.3 c, Schism 0.1).
pitch90 glissando-snap tests/corpus/inst/glissando-snap.it 20

echo "== the level rows (s32 — tools/wav_level.py, dB not correlation) =="
# nna-keepvol.it: an outgoing NNA voice KEEPS the volume it played at
# (openmpt runs CheckNNA before InstrumentChange's volume reset).
# Section D held a v16 voice snapped to 64 — +12.04 dB — while the
# correlation row reads +1.000 either way; the level row is the
# assertion. The one-line fix moved moog +0.750 -> +0.899.
corr  nna-keepvol   tests/corpus/inst/nna-keepvol.it    +1.000
level nna-keepvol   tests/corpus/inst/nna-keepvol.it    1.5
# the full moog's level trajectory, pinned flat — the lead-era +4..+7 dB
# bulge this guards against is exactly what m64 heard as "too loud".
# READ THE median AND THE p90; THE max CELL IS ADVISORY (s147, T3/T4 —
# CORRECTIONS F15). Instrument 3 of this module carries RP 12 (random
# panning) and the oracle re-rolls its RNG every render, exactly like
# rand-vol's RV, so `max` wanders and no flag can fix it (--dither 0
# does not: the randomness is the MODULE's). Measured over ten reference
# renders after the tick fix: median 0.26-0.27 dB, p90 0.83 dB steady,
# max 2.00-2.29. The bar reads the median, and that is the assertion.
# (Before the tick fix: median 0.85, p90 2.46, max ~8.8 — the clock's
# misalignment was most of this row too.)
level moog          local/_corpus/classics/1_channel_moog.it 1.5 30

echo "== the pan rows (stereo sections — expect 1:L 2:R 3:L on dpan, 1:L 2:R 3:= on pps, R L = R R = = on panbrello, = = = R = L R L on dpan-restore) =="
pan env-pan       tests/corpus/inst/env-pan.it
pan dpan-priority tests/corpus/inst/dpan-priority.it
# pps-pan (I.2e): PPS 32 / PPC C-5 — C-4 hard L, C-6 hard R, C-5
# centred; the side signature must MATCH openmpt's (it does: 1:L 2:R
# 3:=, pinned session 28).
pan pps-pan       tests/corpus/inst/pps-pan.it
# dpan-restore (s147, XXV.i) — eight blocks, one per section, and the
# two the correlation row cannot see are blocks 3 and 6-8: a default
# pan borrows the channel's pan for its note and gives it back. The
# pin is the LAST cell, L: block 7 plays a plain sample on a channel
# whose pan an Xxx set two blocks earlier, and a latching engine
# reads R there (block 6's default pan, never returned).
pan dpan-restore  tests/corpus/inst/dpan-restore.it  8
# PANBRELLO (s147, XXV.f) — the row that would have caught Yxy, and it
# is a PAN row for a reason. Yxy is native IT (IT.TXT: "Panbrello with
# speed x, depth y"; ITTECH: "a table 4 times larger (hence 4 times
# slower) than vibrato or tremelo" and the random waveform's speed is
# "interpreted as a delay"), DUET ran none of it until s147, and
# ELEVEN of m64's hundred talk songs use it. A `corr` row here would
# be WORTHLESS: measured at authoring, the mono-downmix correlation of
# this very file is +0.999 WITH the feature AND +0.999 WITHOUT it —
# summing L+R is very nearly invariant to where a signal is panned,
# which is the same blind spot that made IT SURROUND read as silence.
# Seven sections, one per block, and the SIDE SIGNATURE is the pin:
#   ours / openmpt   R L = R R = =
#   no panbrello     = = = = = L =
# Block 4 separates IT's UNIPOLAR square (64 then 0) from the bipolar
# one vibrato/tremolo carry here; block 6 is the one that reads the
# other way, because Yxy rides the pan the channel already has. Block
# 7 is RANDOM and therefore stochastic in BOTH engines: only its '='
# is claimed, never its numbers.
pan panbrello     tests/corpus/inst/panbrello.it 7
# THE MONO FLAG (s153, C7) — the pair, both faces. The TWIN's row is
# ordinary: eight blocks, eight roads to a pan, and ours must read what
# openmpt reads. The MONO file's is `panruled` — see that function's
# comment for why the oracle cannot judge it. Block 6 is the one a
# 152-session-old DUET got wrong on this face: it read R, because
# panbrello was added to the pan AFTER the centring override.
#   the twin   L R = L R L R =   (ours and openmpt, cell for cell)
#   the mono   = = = = = = = =   (ours; openmpt renders it as the twin)
#   before s153 = = = = = = R =
pan      mono-stereo  tests/corpus/inst/mono-flag-stereo.it 8
panruled mono-flag    tests/corpus/inst/mono-flag.it        8  "= = = = = = = ="

echo "== openmpt instrument tests =="
# THE FIVE ROWS BELOW ARE NOT THE WHOLE SUITE ANY MORE (s147, XXV.j).
# local/_corpus/openmpt-tests/ went 15 files to 140 — every IT player
# test openmpt publishes — and `sh tools/it-conform.sh` scores ALL of
# them with the judge each file's own construction calls for (most of
# these modules put the effect under test hard LEFT and a baked
# recording of the right answer hard RIGHT, which a mono correlation
# cannot see). Read that board for the conformance question: 61 PASS,
# 73 GAP at pinning. These five stay here because they are the M4
# board's own history and the record cites them by these numbers.
# EnvLoops +0.823 -> +0.825 and s77 +0.912 -> +0.999 in I.3d+ (s31):
# the envelope counter went openmpt's 1-shifted IT law (advance FIRST,
# apply at pos-1) and S7x became a PAUSE — the frozen value keeps
# applying, the counter stops — instead of a disable. s77's whole
# ceiling since M4 was that disable snapping the volume to 64.
# s77 +0.999 -> +1.000 in s147 (THE TICK TRUNCATES): its tick carries a
# .143-sample residue, small but not zero. dk-tune and amber moved the
# same way, and EnvLoops/dct (integral ticks) did not move at all —
# which is the fix's blast radius stated as a scoreboard.
# EnvLoops +0.825 -> +0.994 in s149 (XXVI.a/4 THE KEY-OFF LAW): a
# key-off on an instrument whose VOLUME ENVELOPE LOOPS and whose
# fadeout is nonzero starts the fadeout, because a looping envelope
# never reaches an end and the fadeout is the only thing left that can
# finish the note (schism's fx_key_off, last line). This row had read
# +0.825 since M4 and could not say which half of the file was wrong;
# the conformance board's `sides` row could, and reads +0.723 -> +0.988
# on the same fix. THE OTHER OLD PIN, `dct` +0.883, STILL CANNOT SEE
# ITSELF — see the warning under it.
corr EnvLoops local/_corpus/openmpt-tests/EnvLoops.it            +0.994
corr s77      local/_corpus/openmpt-tests/s77.it                 +1.000
corr dct      local/_corpus/openmpt-tests/dct_smp_note_test.it   +0.999
# dct +0.883 -> +0.999 in s159 (XXVII.b, F10 — plans/XXVII.md): the
# duplicate check pairs EVERY type with the instrument, and DCT note
# compares the PATTERN note; the `silent` row went -10.4 -> -45.3 dBFS.
# THE WARNING THAT ROW CARRIED (s147, XXV.j), kept for its lesson: +0.883 was NOT a near
# miss. dct_smp_note_test.it is a CANCELLATION test — its two channels
# are centred and phase-inverse, its song name is "Should remain
# silent", and openmpt renders it at -45.4 dBFS. We render it at
# -10.4 dBFS: 35 dB of notes that should not be there, the loudest
# failure in the whole suite. A correlation is scale-invariant, so this
# row reads +0.883 either way and has done since M4. The judge that can
# see it is the `silent` row in tools/it-conform.sh.
# THE WAVEFORM TABLES (s147, XXV.j measured it — FINDINGS F47,
# un-shelved — and XXV.k took it). vibrato.it walks IT's four waveforms one per
# pattern: sine, ramp down, square, random. The fourth is STOCHASTIC in
# both engines (the module's own randomness, which --dither 0 cannot
# touch), so this row stops at 11 s — the three deterministic patterns
# — and that is what makes it a pin instead of a flapping cell.
# The row was pinned at +0.081 by XXV.j as a KNOWN-BAD number, the
# shape moog's old "missing filter" row had, and XXV.k took the fix.
# What it measures, span by span: the SINE always matched (0-3 s reads
# +0.958, and tables.zig's sine_table was measured identical to
# openmpt's in XXV.f); the RAMP span is UNCHANGED by the fix, to the
# digit, because its one-step difference lives at ODD table indices and
# vibrato steps by speed*4 (tables.zig proves that as a test); and the
# SQUARE was the whole of it — tables.zig's square_table was BIPOLAR
# (64 then -64) where IT's is UNIPOLAR (64 then 0). There is ONE
# waveform pair in tables.zig since XXV.k, IT's own, and this row went
# +0.081 -> +0.816 with it (tremolo.it's equivalent +0.875 -> +0.914).
# internal_docs/GOTCHAS.md § THE WAVEFORM TABLES has the rest, including
# the correction to XXV.j's reading that the two commands disagree
# about the ramp's SIGN — they do not.
corr vibrato  local/_corpus/openmpt-tests/vibrato.it              +0.866 11   # s165c F55: the coarse slide tables round (the vibrato delta rides them) — +0.816 -> +0.866; a `~` file on it-conform (its oracle re-rolls a random waveform), so the pin carries a roll too

echo "== the transport laws (I.3d+ — tests/corpus/patloop + the two openmpt loop tests) =="
# Authored by mkit.py patloop-corpus; every position stream was traced
# against libopenmpt before pinning (the omptrace technique, GOTCHAS
# § The oracle). The DURATION is the assertion as much as the shape:
# pre-I.3d+ these read 0.4-6.3 s where the oracle plays 1.4-31.6 s.
# THE ORDER LIST'S OUT-OF-RANGE ENTRY (s152, XXV C5a) — the row that
# would have caught eight real modules ending in the wrong place. Its
# file lives in inst/ with the rest of this pass's pins. An order byte
# at or past the file's PatNum is SKIPPED like `+++` (measured on
# openmpt over seven detected tracker stamps and the 200..253 band;
# ITTECH stops at "Valid values are from 0->199"), while a pattern the
# file DECLARED and left empty still costs its 64 rows — and the file
# carries both clauses, because telling them apart is the whole law.
# THE SLOT LAW is why this survived to s151: all 256 slots exist, so
# the guard that asked `>= patterns.len` could never fire and every
# out-of-range entry played as an empty pattern. Measured at
# authoring: skipping +1.000 (19.2 s vs 19.2 s), playing them
# **+0.108** (34.6 s vs 19.2 s, lag 950 ms) — the gaps sit in the
# MIDDLE of the list, so everything after the first one is displaced
# and the correlation collapses instead of truncating.
corr order-oor    tests/corpus/inst/order-oor.it               +1.000
corr pl-armcarry  tests/corpus/patloop/patloop-armcarry.it      +0.984
corr pl-listend   tests/corpus/patloop/patloop-listend.it       +0.984
corr pl-plain     tests/corpus/patloop/patloop-plain.it         +1.000
corr pl-target    tests/corpus/patloop/patloop-carrytarget.it   +0.996
corr pl-break     tests/corpus/patloop/patloop-breakinflight.it +0.956
corr pl-pastend   tests/corpus/patloop/patloop-pastend.it       +1.000
corr pl-rowdelay  tests/corpus/patloop/patloop-rowdelay.it      +0.986   # 0.15.0: SEx, S6x, both on a row, a break on one; below 1 for the 100 ms openmpt123 plays on past the end
# THE LOOP THAT MUST RUN ITS WHOLE COUNT (s154, XXV C5b) — and the one
# row here whose assertion is the LENGTH, because on this defect the
# correlation is nearly blind. `patloop-fullcount.it` loops rows 24-47
# of a 48-row pattern seven times over and then plays an eighth order:
# 208 rows, 24.96 s, openmpt's duration to the millisecond. An offline
# render ends at the first arrival it has seen before and an arrival is
# (order, row, the in-flight loop counts) — but the map is a hash SET,
# and BOTH its hashes absorbed a whole word per FNV step, which is one
# multiply of diffusion, with `pos` and the count entering through the
# SAME multiplier. A row walking UP against a count walking DOWN
# cancelled: 3.9 % of the (row, count) lattice collided, and this file
# collided on pass four and ended at **14.59 s**, 42 % short, its last
# order never reached. Measured at authoring: **diff +0.04 s with the
# avalanche, -10.37 s without** — while the CORRELATION reads +0.998
# against +0.992, which is why this row is a `dur` and not a `corr`.
dur  pl-fullcount tests/corpus/patloop/patloop-fullcount.it
# the two openmpt originals the laws were named after: LoopBreak's
# five-pass Cxx/SBx dance (was +0.930 over a 1.6-vs-2.5 s truncation),
# sbx-priority's 31.5 s carried-count cycle (was 6.3 s of it)
corr LoopBreak     local/_corpus/openmpt-tests/LoopBreak.it      +0.965
# sbx-priority +0.999 -> +0.996 (s147, XXV.k/3 THE RETRIGGER RAMP): the
# file carries a `^^^`, so the declick window at every re-arm moved. The
# render is 0.99936-correlated with the old one and the change is 20 rows
# wide across the corpus, all of the same class.
corr sbx-priority  local/_corpus/openmpt-tests/sbx-priority.it   +0.996

echo "== instrument-mode classics (30 s cap) =="
# dk-tune +0.941 -> +0.952 with the s32 NNA volume law (it also
# retriggers vol-columned notes over live NNA tails).
corr dk-tune  local/_corpus/classics/dk-tune.it        +0.955 30
corr amber    local/_corpus/classics/amber.it          +1.000 30
# razorbck: +0.853 -> +0.831 when I.3d made its filters audible (s30),
# +0.831 -> +0.989 when I.3d++ fixed the pitch-envelope UNIT SCALE,
# then +0.989 -> +0.999 with the s32 NNA volume law. The whole
# "un-attributed residue" of s30/s31 is now attributed: half-height
# pitch envelopes + NNA tails snapped to sample-default volume.
# (I.3d+ had already cleared the transport: the one SB0/SB1 pair sits
# at ~38 s, outside this window, and the "7 s short" was openmpt123
# concatenating the hidden subsong after its `---`.)
corr razorbck local/_corpus/classics/razorbck.it       +0.999 30
# moog +0.706 -> +0.707 (I.2e PPS/RP) -> +0.771 (I.3d: IFC/IFR +
# filter envelopes + the openmpt seeding law + the feedback clamp) ->
# +0.762 (I.3d++ pitch-envelope unit scale: the 23-node staircase
# lead played QUARTER semitones per unit, half of openmpt's law —
# measured on pitch-scale.it) -> +0.750 (sample AUTO-VIBRATO: the
# lead wobbles ±34c at ~4.1 Hz and its release rides the vibrato) ->
# **+0.899 (the s32 NNA VOLUME LAW)**. That last one WAS the
# "voice-level NNA pileup divergence" s31 characterized: the lead's
# own v05 grace retrigger under nna=off snapped the outgoing v16
# voice to the sample default 64 — +12.04 dB — so phrase 1 blasted
# (m64: "too loud"), phrase 2 drowned ("too silent"), and the
# blasted voice's envelope death at ~row 0x43 read as an
# interruption. Then **+0.899 -> +0.992 (s147, THE TICK TRUNCATES)**
# and **+0.992 -> +0.994 (s149 XXVI.a/6, THE CARRY IS THE INSTRUMENT'S
# OWN — level p90 0.83 -> 0.68 dB with it)**:
# the remaining 0.10 was never "un-attributed spectral/timing fine
# structure" — it was the 0.12% clock offset this module's BPM 176
# makes, and the paragraph below is kept as written because its
# diagnoses stand; only its last claim did not.
# Diagnosed with tools/wav_level.py + tools/itsolo.py
# (the gbv-solo audit: ins 01/03 sat exactly on the -6 dB engine
# convention, the lead alone was +8.9 dB hot; the leadchain probe's
# section D read the exact 64/16 ratio; vol column, interpolation,
# IT215 decode and filter inheritance all probed CLEAN on the way).
# The pitch fixes never moved this number because Pearson cannot
# rank a right melody above a wrong one; the level rows above are
# the guard that finally can. The old channel-cutoff-evolution lead
# was probed and DISPROVEN (disabling ins 01's filter envelope
# changes the reference's lead by 0.00 dB; both engines react
# identically to the IFC/IFR seed). What the s32 board then called
# "the remaining 0.10, un-attributed spectral/timing fine structure"
# is now attributed too: THE TICK. This module runs BPM 176, its tick
# is 681.818 samples, and we carried the .818 while openmpt floored
# it — 0.12%, 60 ms over 45 s, which is the whole of it. s147 dropped
# the carry and the row reads +0.992 with its level median at 0.26 dB.
# What survives is ~0.008 of correlation and a 1216-frame transport-END
# difference (3141632 vs 3142848), which is a lead, not a ceiling.
corr moog     local/_corpus/classics/1_channel_moog.it +0.995 30  # re-pinned s150, D4

if [ "$notrun" -gt 0 ]; then
  echo "-- $notrun rows NOT RUN: their songs are not in this copy (local/_corpus)"
fi
