#!/usr/bin/env python3
"""THE CONFORMANCE SUITE's judge (s147, XXV.j) — the board, file by file.

`tools/it-conform.sh` renders every module in local/_corpus/openmpt-tests/
with both engines and hands the directory to this script, which picks
each file's judge from THE TABLE below, measures it, and prints one row.

WHY A TABLE AND NOT ONE METRIC. These 140 modules are openmpt's own IT
player tests: each one is built so that a WRONG engine is audible, and
each one says HOW in its song name or on the wiki. Three quarters of
them do it in one of two ways that an RMS-envelope correlation — the
instrument every other row in this tree is judged with — cannot see:

  * channel 1 is panned hard LEFT and carries the effect under test,
    channel 2 is panned hard RIGHT and plays a RECORDING of what the
    left should sound like, baked into the module as a sample. The
    published pass criterion is then literally "the left and right
    channel should sound identical" — an assertion THE FILE CARRIES,
    needing no oracle and no second player.
  * the two channels are the same music through different spellings,
    one of them phase-inverted, so a correct engine CANCELS them and
    the module's own song name says "Should remain silent". A
    correlation is scale-invariant, so it reads the same whether we
    cancel to -45 dBFS or play the whole thing 35 dB loud —
    dct_smp_note_test.it did exactly that behind a pinned +0.883
    `corr` row in tools/it-ab.sh for six sessions.

So the judge is chosen per file, by how the file is built, and the
choice is DATA in the table below rather than a rule re-derived at run
time. The nine judges:

  sides   the file's own assertion: the envelope correlation of OUR
          render's own two channels, at lag 0 (they share a clock by
          construction; a lag search would hide a timing defect).
          Chosen only when the module is built L-vs-R, when neither
          render's channels are the same samples (identical channels
          make the judge VACUOUS — it would print +1.000 for any
          engine at all) and when the ORACLE's own sides correlation
          reaches 0.95, which is what certifies the premise. Bar 0.95.
  silent  the whole render's RMS in dBFS against a bar. Chosen when
          the module's own expectation is silence, or when the oracle
          renders it at or below -45 dBFS — under that a mono RMS is a
          click floor, not music, and correlating a click floor against
          anything is noise (the same trap as FINDINGS F51).
  corr    the RMS-envelope correlation against `openmpt123 --render`,
          BOTH renders cut at OUR song's end (s164b, F47 — m64's ruling:
          "it is right, and our player. I do not want to do artificial
          ramps, especially when IT also does not do it"): openmpt123
          renders 100 ms PAST the end with a linear fade, Schism's and
          ours stop there (ours pads to a 2048 chunk), and a file that
          ends mid-note then scored our padding against the fade — five
          of the pool's last GAPs were this. The cut is the last
          non-zero sample of OUR render on either channel, taken only
          when the oracle runs on past it by no more than the fade plus
          one chunk (6848 samples), so a render of ours that falls
          silent EARLY is still scored against everything the oracle
          plays there. `silent`, `sides`, `side`, `level` and the LEN
          check read the whole renders as before.
          the M4 oracle, for everything else. Bar 0.95.
  pitch   the same L-vs-R assertion measured in CENTS instead of
          amplitude. When the effect under test is a pitch effect over
          a steady tone, the sides ENVELOPE is a proxy for pitch so
          sharp that a few cents of interpolation wobble sinks it --
          VibratoDouble.it reads +0.347 there with its pitch correct to
          2.5 cents against the oracle's 1.4. Bar in cents.
  pitch90 the same in cents, judged at the 90th PERCENTILE of the
          windows instead of the median (s162, F37). For a file whose
          defect lives in a minority of its windows -- PortaSampleCompat's
          wrong render sat 500 c off for a third of its 0.5 s and read a
          median of 0.1 c, the same as the right one -- the median judge
          cannot fail and is VACUOUS; the p90 reads 502.9 c against 3.4.
          Bar in cents, wider (20) because a p90 carries the windows at
          a glide's edges.
  pitchvs OUR pitch track against the ORACLE's, |cents| at the 90th
          percentile (s164b, F48). For a pitch effect on a file whose
          channels are identical (so `pitch`/`pitch90` read 0) and whose
          envelope is flat (so `corr` reads the song's END and nothing
          else): glissando.it — S1x unimplemented here — reads 87 c where
          PortaReset reads 1.3, LinearSlides 0.09 and Fade-Porta 0.01.
          Bar in cents, the `pitch90` bar.
  level   the whole render's RMS against the oracle's, in dB. For the
          files under ~0.6 s, where 50 ms windows leave too few
          samples for a correlation to mean anything.
  side    the SIDE signal's RMS, (L-R)/2, against the oracle's, in dB
          (s164, XXVII.e). For a PAN test whose two channels cancel in
          the mono fold whatever the pan does -- every judge above reads
          the mono mix or the two sides' envelopes, and "a mono mix
          cannot see a pan bug" (CLAUDE.md). PanbrelloHold.it: the
          porta-cluster tag's render reads +17.3 dB and FAILS, HEAD +0.1,
          Schism -0.1. Bar in dB.
  swing   RANDOM by design ("you are not supposed to produce the same
          sequence of random numbers" — the wiki, swing3.it). Only the
          per-note level SPREAD can agree; tools/wav_swing.py is the
          judge, exactly as it-ab's rand-vol row uses it.
  none    nothing measurable (both engines render digital silence over
          a module with no audible content). Reported, never scored.

A JUDGE MARKED `~` IS STOCHASTIC IN THE ORACLE. Thirteen of the 140
modules re-roll their own randomness every render (random vibrato or
panbrello waveforms, RV/RP swing, a random MIDI macro) -- `--dither 0`
cannot help, because the randomness is the MODULE's, not the
renderer's. s171 measured it: a second render of each of the 140
references differs from the first in exactly these thirteen. The `~`
marks the rows whose JUDGE reads that randomness, and it widens only
`corr`, `side` and `level` (parse_table refuses it on any other judge).
A `~` row's pin is a CENTRE: the median of many oracle renders with
ours fixed, never one render (s171, m64's ruling). `--pins` keeps a `~`
row's pin and says so on stderr.
  * The four `corr~` rows carry DRIFT_CORR_RANDOM (0.10), except
    GlobalVolume-Macro: its oracle spreads too far for that, so
    DRIFT_RANDOM_RULED gives it 0.25, and its note states the cost.
  * The one `side~` row, RandomWaveform, carries DRIFT_DB_RANDOM
    (2.5 dB). Over 232 renders the oracle's side RMS moved 3.5 dB, and
    ours is the same on every run.
A `~` tolerance is wide, so a small regression of OUR render can hide
inside it. tools/lib-ab.sh is the net for that: it renders every
local/_corpus/openmpt-tests/*.it byte for byte against its tag.
The other eight re-rolling files are not marked, because the re-roll
does not reach their judge (s171, 30 renders or more each). gxsmp and
gxsmp2 are `sides` rows, and `sides`, `pitch` and `silent` judge OUR
render alone: the oracle only ever certified the premise. The `corr`
of RandomPan moves by less than 0.0001 with the re-roll, test-notes1c's
by less than 0.00001 and swing1's not at all, all far inside
DRIFT_CORR (0.03). swing3-5 are not scored.

EVERY row also checks the RENDER LENGTH against the oracle's, because a
transport divergence makes every other judge untrustworthy and no `corr`
row in this tree has ever looked (the trap FINDINGS F8 names: "moog
matches openmpt to the sample" stood in a comment for five sessions
while the two renders differed by 1216 frames). A LEN-DIFF is a GAP
whatever the judge says -- it is not "slightly wrong", it is NOT PLAYING
THE FILE, and it is never waived by a tolerance. One row is waived by a
RULING instead and prints LEN-RULED; LEN_RULED below carries the whole
argument, and adding a second entry there is a decision, not a fix.

TWO NUMBERS PER ROW, AND THEY ANSWER DIFFERENT QUESTIONS.
  * `pin` is the REGRESSION bar: what we measured at pinning. Drifting
    off it by more than the tolerance prints DRIFT — that is a change
    in OUR engine, good or bad, and it has to be explained.
  * `bar` is the CONFORMANCE bar: what passing the file means. A row
    can sit exactly on its pin and still read GAP, and 69 of them do.
    That is the point: a scored known-bad row is worth more than an
    unscored one, and until XXV.j these 125 files had no row at all.

THE SECOND WITNESS (s158). When the directory also holds
`<name>-schism.wav` — Schism Tracker's render, made by
tools/schism-render.sh at 48 kHz — every row is judged a SECOND time,
with the same judge and the same bar, on that render, and the result
is the `schism` column: PASS, GAP, or `-` when there is no render.
Schism plays Impulse Tracker's law with no tracker-stamp branch,
exactly as DUET does, so the column sorts our GAPs into two pools:
the files a second IT-law player gets RIGHT (both players agree there
is a right answer we miss — chase these) and the files it fails too
(a contested corner, or an openmpt-ism). It also lists the files WE
pass and Schism fails, which is why it is a witness and never the
oracle: the `pin`, DRIFT and LEN-DIFF stay OURS, and the schism column
carries no pin at all — it is re-measured every run and moves when
Schism does. `--cross` prints the three lists in full.

  it-conform.py <dir>            # the board
  it-conform.py <dir> --gaps     # the GAP rows only
  it-conform.py <dir> --cross    # the second witness's three lists
  it-conform.py <dir> --csv      # raw rows
  it-conform.py <dir> --pins     # THE TABLE with today's numbers in the
                                 #   pin and bar columns, to paste back
                                 #   when a row is re-pinned on purpose
"""
import array
import math
import os
import sys
import wave

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import swm_compare as sc    # noqa: E402  (the tree's ONE envelope correlator)
import wav_pitch as wp      # noqa: E402  (and its ONE pitch tracker)

# THE TABLE — name, judge, pin, bar.
#
# `pin` is what HEAD measured when the row was written (a correlation
# for sides/corr, dBFS for silent, dB of residual for level); `bar` is
# what PASSING the file means. Both were measured, neither is a target.
# A row's judge was chosen from how the module is built — see the
# module docstring — and the note after the '#' says what the file
# tests and, for a GAP, what we get wrong. The whole board was pinned
# 2026-09-20 (s147, XXV.j) against openmpt123 v0.8.9 / libopenmpt
# 0.8.9+r25652; ten rows were re-pinned at s148 (XXVI.b), every one of
# them named in its own note.
TABLE = """
Autovibrato-Reset                 pitch     +2.1   10.0  the autovibrato sweep is not reset by a portamento. JUDGE CHANGED s149 (XXVI.a): both channels are FLAT to 0.01 dB, so the `sides` ENVELOPE correlation on this file was pure noise (FINDINGS F51's trap, and it read +0.499 either way). The effect under test is a PITCH effect over a steady tone, so it gets VibratoDouble's judge
Bidi-Loops                        corr    +1.000   0.95  IT's software mixer shortens a ping-pong loop by one sample
BidiPrecision                     corr    +0.994   0.95  a ping-pong loop's length is exact: the two channels must not phase
Carry0Vol                         corr    +1.000   0.95  envelope carry off a zero-volume envelope
CarryCompatGxxPortaWithIns        corr    +0.191   0.95  compat-Gxx + envelope carry through IT's global last-NNA-channel variable. GAP: the pitch of the two channels must match at all times and ours do not (+0.097 -> +0.125 with s149's SCx law, XXVI.a/2, -> +0.231 with the bare instrument number, XXVI.a/3) s164b THE END CUT (F47, m64: "it is right, and our player. I do not want to do artificial ramps, especially when IT also does not do it"): the corr judge now cuts both renders at OUR song's end, where openmpt123 runs on 100 ms with a linear fade -- +0.231 -> +0.191 = the witness's own +0.193 (contested; both players fail it, at one number now)
CarryNNA                          corr    +0.994   0.95  envelope carry vs NNA: we follow IT's WAV writer, as the wiki recommends. s160 THE DECLICK moved it +0.990 -> +0.994 inside the tolerance (the mixer's ramp shapes, F19)
DNA-NoInstr                       level     -4.0    6.0  DNA/NNA checks with no instrument number. 0.26 s of audio, so a correlation has no windows. s160 THE DECLICK moved it -4.1 -> -4.0 inside the tolerance (the mixer's ramp shapes, F19)
DoubleSlide                       sides   +1.000   0.95  the porta family's row-start memory order. PASSES the L/R assertion; its own `corr` row in it-ab.sh reads +0.744 against the oracle. THIS JUDGE IS BLIND TO PITCH: until s162 (XXVII.c: the glide's memory and the slides' are TWO, linked, and a vol-col e/f beside G/L leaves the glide's alone; plus the PortaReset law) rows 09-13 sat 70-230 cents flat -- 100 ms windows >10 c off openmpt's left 71 -> 5 of 200 (Schism 72 -> 4), and it scored +1.000 the whole time
DoubleSlideCompatGxx              sides   +1.000   0.95  DoubleSlide with compatible Gxx
EnvLoopEscape                     sides   +0.999   0.95  escaping an envelope loop on note-off
EnvLoops                          sides   +0.987   0.95  every sustain/loop combination. PASSES since s149 (XXVI.a/4 THE KEY-OFF LAW): a key-off on an instrument whose volume envelope LOOPS and whose fadeout is nonzero starts the fadeout, because a looping envelope never reaches an end. +0.723 -> +0.988, and the `corr` row in it-ab.sh — which had read +0.825 since M4 and could not say which half was wrong — goes +0.825 -> +0.994. s160 THE DECLICK moved it +0.988 -> +0.987 inside the tolerance (the mixer's ramp shapes, F19)
EnvOffLength                      silent   -58.2  -52.5  an envelope turned off must not change the note's length. PASSES since s160 (THE DECLICK, plans/XXVII.md F19): tick 14 was a `^^^` stopping DEAD beside its phase-inverse twin's envelope reaching 0 on the mixer's ramp; both players ramp a cut out over 952 us, and so do we. -45.1 -> -58.2 dBFS (Schism -57.8)
EnvReset                          sides   +0.997   0.95  envelopes reset on a new note. PASSES since s149 (XXVI.a/3 THE BARE INSTRUMENT NUMBER): its four bare `01`s must re-play the note on the two that land after it has died and on neither of the two that do not, and we re-played all four. +0.573 -> +0.997
Fade-Porta                        corr    +1.000   0.95  a fading note picked up by a portamento
FilterEnvReset                    corr    +0.999   0.95  the filter envelope resets with the note s164b THE END CUT (F47, m64: "it is right, and our player. I do not want to do artificial ramps, especially when IT also does not do it"): the corr judge now cuts both renders at OUR song's end, where openmpt123 runs on 100 ms with a linear fade -- +0.969 -> +0.999; the 0.03 was the fade
FilterPortaSmpChange              corr    +0.966   0.95  a filter reset when a portamento changes the sample. PASSES since s164b THE END CUT (F47) over s164's law (XXVII.e F43: in SAMPLE MODE a glide whose instrument number swaps the sample puts the channel's filter in anew as a new note does -- row 0A's `C-5 02 g09` after a Z7F; +0.750 -> +0.887 whole, our render Schism's row for row); the rest was openmpt123's 100 ms fade past the end scored against our padding: cut at our song's end +0.966 (Schism +0.966), and the porta-cluster tag's render reads +0.862 there and FAILS. Row 0A stays: openmpt 1253 RMS where we and Schism both read 706 (the file is built to cancel; neither player's note rows do)
FilterPortaSmpChange-InsMode      corr    +0.911   0.95  the same in instrument mode. GAP -- CONTESTED (Schism +0.911). +0.319 -> +0.596 with s162's sample swap under the glide (XXVII.c); vs Schism's left, 50 ms windows, bad 11 -> 0 of 48, vs openmpt's 12 -> 5 of 49 s164b THE END CUT (F47, m64: "it is right, and our player. I do not want to do artificial ramps, especially when IT also does not do it"): the corr judge now cuts both renders at OUR song's end, where openmpt123 runs on 100 ms with a linear fade -- +0.596 -> +0.911, EXACTLY the witness's +0.911: the whole remaining gap is shared with Schism (contested at one number)
FilterResetPatDelay               corr    +1.000   0.95  the filter reset under a pattern delay. PASSES since s158-d (XXVII.d/3): +0.629 -> +0.999 — its own wiki text defers to PatternDelay-NoteDelay (a delayed note is re-triggered on every SEx repetition, so its filter resets on each), and that law was the whole gap. s160 THE DECLICK moved it +0.999 -> +1.000 inside the tolerance (the mixer's ramp shapes, F19)
FineVolColSlide                   corr    +0.984   0.95  the volume column's fine slides run once per ROW, never on SEx's repetitions. PASSES since s158-d (XXVII.d/2, ITTECH's chart: a repetition is "update-effects", not a row start). Was `sides` +0.475; with the fix our two channels come out SAMPLE-IDENTICAL — the file's own assertion met exactly — which makes `sides` vacuous, so the row is judged against the oracle like freqreset-noins (the tag's render read corr 0.776 and 4.5 dB quiet, so this judge sees the defect too; level now within 0.02 dB). s160 THE DECLICK moved it +0.985 -> +0.984 inside the tolerance (the mixer's ramp shapes, F19)
GlobalVolFirstTick                corr    +1.000   0.95  Vxx applies on the row's first tick
GlobalVolume-Macro                corr~   +0.642   0.95  the global/channel volume MIDI macros. GAP. RE-PINNED s147 XXV.k: OUR render never moved, the pin did -- +0.555 was one low roll of a `~` row whose oracle re-rolls a random MIDI macro every render. Six rolls measured +0.591 +0.654 +0.662 +0.666 +0.694 +0.695, so the CENTRE is +0.650 and every roll sits inside the 0.10 tolerance. s160 THE DECLICK moved it +0.650 -> +0.600 inside the tolerance (the mixer's ramp shapes, F19). s171 (m64's ruling): RE-CENTRED +0.600 -> +0.642 AND WIDENED to 0.25 (DRIFT_RANDOM_RULED). +0.600 was one render (s160). Over 200 the oracle reads +0.449 .. +0.807 (median +0.642, sd 0.075), and 0.10 flagged 58 of 200 correct renders around +0.600 (38 around +0.642). THE COST is a weak judge. Synthetic defects of ours over the same 200 renders: Mxx channel volume ignored (rows 02-07, 26-2B) DRIFTs on 28, the second pattern 6 dB down on 1, the instrument global volume ignored (+6 dB, rows 12-17, 36-3B) on 0, a whole-render level change on none (corr is scale-invariant), and Schism's whole render in place of ours on 0. tools/lib-ab.sh renders this file byte for byte against its tag, and that is the net for our render
InitialNoteMemory                 silent   -61.6  -55.5  a channel's initial last-note memory is C-0. PASSES since s159 (XXVII.b, F13): a lone instrument number re-plays the channel's last PATTERN note, which starts as C-0 — -21.5 -> -61.6 dBFS (Schism -58.4)
InitialNoteMemoryInstrMode        silent   -57.9  -51.7  the same in instrument mode. PASSES since s159 (XXVII.b, F14): an instrument number that falls in an empty map slot leaves the channel's instrument volume where it was — none, on a fresh channel — so the instrument-less notes after it are silent; -14.5 -> -57.9 dBFS (Schism -57.6)
InstrAfterMultisamplePorta        silent   -30.4  -55.4  an instrument number after a portamento across a multisample map. GAP: 25 dB over the oracle (-24.5 -> -24.6 with s149's bare instrument number, XXVI.a/3; -24.6 -> -30.4 with s162's glide that keeps its sample, XXVII.c -- CONTESTED, Schism -53.6)
InstrumentNumberChange            sides   +0.996   0.95  a lone instrument number on a playing note. PASSES since s159 (XXVII.b, F15): in instrument mode a number that names no instrument (past the end, or a blank slot) is ignored with its note, and so is a later note that leans on it — +0.864 -> +0.995 (Schism +0.995, the oracle 0.996). s160 THE DECLICK moved it +0.995 -> +0.996 inside the tolerance (the mixer's ramp shapes, F19)
JxxTicks                          corr    +0.996   0.95  Jxx arpeggio tick assignment
LinearSlides                      sides   +0.999   0.95  IT slides frequencies, not periods, so fine slides converge
LoopBreak                         sides   +1.000   0.95  Cxx and Bxx against the end of an SBx loop
LoopStartAfterPatternEnd          corr    +0.999   0.95  an SB0 target carried past the pattern's end
LxxWith0Portamento-Amiga          corr    +0.997   0.95  Lxx with a zero tone-portamento memory, Amiga slides. PASSES since s162 (XXVII.c: Lxx at memory 0 only glides down -- a jump when below the target): +0.831 -> +0.997
LxxWith0Portamento-Linear         corr    +0.997   0.95  the same with linear slides. PASSES since s162 (XXVII.c: ... and 1 Hz a tick down under linear slides): +0.677 -> +0.997
MacroExtendedParam                silent   -56.1  -50.1  the extended MIDI macro parameter. PASSES since s164 (XXVII.e THE MIDI MACRO): the file carries its own table and ZF0 = "zz0060 zz0160" -- `z` in a FIXED macro inserts the raw F0, building two messages (cutoff and resonance 60h); DUET ran IT's default table hard-coded for every file. -24.5 -> -56.1 dBFS (Schism -55.9)
MultiZxx                          silent   -60.9  -55.1  several Zxx on one row. PASSES since s164 (XXVII.e THE MIDI MACRO): its own table's Z90 = "F0F0007F F0F00108" is TWO messages and both are sent. -24.2 -> -60.9 dBFS (Schism -60.6)
NoMap                             sides   +0.999   0.95  an instrument's empty note-map slots. +0.286 -> +0.900 with s148's empty-map guard (XXVI.b), and its level residual against the oracle's own left channel goes median 107.22 dB -> 0.07, 51 bad windows -> 14.; PASSES since s159 (XXVII.b, F16): a note that maps to a sample with NO DATA still gives the voice it displaces its NNA before the channel falls silent (row 0x18's `D-5 02`, I02 NNA fade) — +0.900 -> +0.998 (Schism +0.999). s160 THE DECLICK moved it +0.998 -> +0.999 inside the tolerance (the mixer's ramp shapes, F19)
NoMapEffects                      sides   +0.999   0.95  effects in a cell whose note-map slot has no sample are IGNORED -- jumps, tempo, everything. PASSES since s149 (XXVI.a/1): the LEN-DIFF closed at s148 (+0.000 and 0.5 s of silence -> +0.891 and 9.39 s against the oracle's 9.375), and F82's remaining 6 dB step was THE NOTE FADE KEYING OFF -- this instrument's volume envelope sustains at 64 with its next node at 32, so our `~~~` on row 0D walked it down 6 dB over three ticks where the file's own baked reference holds. +0.891 -> +0.999
NoSlide                           corr    +0.999   0.95  a slide command with no parameter and no memory. s160 THE DECLICK moved it +0.993 -> +0.999 inside the tolerance (the mixer's ramp shapes, F19)
NoteFade                          corr    +1.000   0.95  the note-fade note in instrument mode. s160 THE DECLICK moved it +0.999 -> +1.000 inside the tolerance (the mixer's ramp shapes, F19)
NoteFade-InsMode                  corr    +1.000   0.95  a note fade must not reset the envelope
NoteFade-SmpMode                  corr    +0.997   0.95  in SAMPLE mode a note-fade note does nothing and must not stop the sample. PASSES since s149 (XXVI.a/1): we stopped it. +0.033 -> +0.997
NoteOffInstr                      silent   -62.8  -46.5  a note-off beside an instrument number. PASSES since s159 (XXVII.b, F12): its own paragraph — a cut "should stop the sample and not set its volume to 0" — was the StoppedInstrSwap law; -29.5 -> -62.8 dBFS (-28.7 -> -29.5 with s149's SCx law, XXVI.a/2). Schism fails it (-32.4)
Off-Porta                         sides   +0.997   0.95  a note-off picked up by a portamento. s160 THE DECLICK moved it +0.999 -> +0.997 inside the tolerance (the mixer's ramp shapes, F19)
Off-Porta-CompatGxx               sides   +0.989   0.95  the same with compatible Gxx. PASSES since s162 (XXVII.c: under compatible Gxx a glide WITH an instrument number re-arms the envelopes and takes the key-off back; without one it keeps it): +0.296 -> +0.989
OffsetWithInstr                   silent   -58.5  -50.1  Oxx beside a lone instrument number. PASSES since s149: -31.8 -> -34.9 (XXVI.a/1 the note-fade law) -> -58.5 (XXVI.a/4 the sample-mode key-off, which is what its rows 0A-0B were asking for)
PanReset                          silent   -68.1  -61.6  only a NOTE resets panning. PASSES since s149 (XXVI.a/3 THE BARE INSTRUMENT NUMBER): its row 04 is a bare sample number, and re-playing the note re-applied the sample's default pan. -32.4 -> -68.1 dBFS
PanResetInstr                     silent   -57.7  -51.7  the same through an instrument. THE DECLICK (s160, F19): its cut pairs with its twin's RETRIGGER, which both players crossfade (the old voice's 46-sample tail under the new note's 17-sample rise), and so do we now. -55.1 -> -57.7 dBFS, Schism -57.7
PanbrelloHold                     side      +0.1    3.0  the panbrello offset is HELD on the rows after the command -- the law XXV.f implemented. PASSES since s164 (XXVII.e): `S5x` puts the panbrello waveform back to its top (openmpt's S5x clears nPanbrelloPos), so the file's `S50` then `Y66` picks the sine up at 0 on both players; DUET ran on, and the held offset put the square out of phase with the file's own recording from row 14. JUDGE CHANGED s164, corr -> side: its two channels cancel in the MONO fold whatever the pan does, so `corr` read +0.691 on the right render AND the wrong one (the `porta-cluster` tag's: +0.691; to the song's end both +1.000 -- the rest is openmpt123's 100 ms fade past the end). The side signal: tag -30.9 dBFS (+17.3 dB, FAILS), HEAD -48.0 (+0.1 on the whole render), openmpt -48.1, Schism -48.3
PatternDelay-NoteDelay            sides   +0.990   0.95  SDx under SEx retriggers on every repetition, and SD0 is SD1. PASSES since s158-d: +0.332 -> +0.586 (XXVII.d/3, the re-arm) -> +0.982 (XXVII.d/4, SD0 = one tick, measured on both players). A steady ~0.8 dB per-note residual remains (our L below its recording at each note's tail; openmpt 0.991). s160 THE DECLICK moved it +0.982 -> +0.990 inside the tolerance (the mixer's ramp shapes, F19)
PatternDelays                     sides   +0.994   0.95  S6x adds up, only the FIRST SEx counts. +0.992 -> +0.993 with XXV.k/3 (the retrigger ramp). s160 THE DECLICK moved it +0.993 -> +0.994 inside the tolerance (the mixer's ramp shapes, F19)
PatternDelaysRetrig               sides   +0.683   0.95  every multiple of speed+tickdelay is a first tick. GAP by 0.013 against the oracle's 0.986. MOVED BY THE JUDGE, NOT THE FILE (s160, THE DECLICK): only the note's first 47 samples changed (its rise is 17 samples now, 722 vs openmpt 722 at sample 0 -- was 253), and the L side is a constant-level square whose 50 ms envelope has a standard deviation of 3.6, so the old slow rise WAS the correlation. From the third window on, the tag and the branch read the same +0.698; +0.937 -> +0.683, exactly Schism's +0.683. The gap is openmpt's L level moving (envelope sd 667) where ours and Schism's hold
PitchPanReset                     silent   -56.8  -50.8  pitch/pan separation survives a note-off and yields to a pan command. PASSES since s149 (XXVI.a/3 THE BARE INSTRUMENT NUMBER). -18.6 -> -56.8 dBFS
PortaCutCompat                    level     +0.3    3.0  compat-Gxx does not apply when no note is playing. 0.34 s of audio
PortaInsNum                       sides   +1.000   0.95  an instrument number beside a tone portamento. PASSES since s162 (XXVII.c: a note in an empty map slot is ignored, and without compatible Gxx the instrument number swaps the sample in under the glide) -- this judge is blind to pitch, so it was read on the left too: vs Schism's left, 50 ms, bad 80 -> 0 and off-pitch 28 -> 0 of 120 across the sitting; vs openmpt's 81 -> 1, off-pitch 28 -> 4. RE-PINNED s148 XXVI.b: +0.616 -> +0.534 AND THE RENDER IMPROVED -- the empty-map guard removed seven rows of wrong silence, and taking them out left the REMAINING error dominating the envelope's variance (level residual p90 106.75 dB -> 5.20)
PortaInsNumCompat                 sides   +1.000   0.95  the same with compatible Gxx. PASSES since s162 (XXVII.c: the glide keeps its sample, and a note in an empty map slot is ignored): vs Schism's left, 50 ms windows, bad 0/120 and off-pitch 0. +0.428 -> +0.679 with s162's glide that keeps its sample (XXVII.c; vs openmpt's left: bad 82 -> 27, off-pitch 28 -> 0). +0.403 -> +0.426 with s148's guard; level residual p90 111.42 dB -> 5.20, 66 bad windows -> 61. Still a GAP against the oracle's 0.959. s160 THE DECLICK moved it +0.426 -> +0.428 inside the tolerance (the mixer's ramp shapes, F19)
PortaJustStoppedNote              corr    +0.997   0.95  a portamento onto a note that has just stopped
PortaReset                        corr    +0.999   0.95  the portamento memory resets. PASSES since s162 (XXVII.c: a non-porta note leaves no glide target, an arrived glide clears it): +0.896 -> +0.999
PortaResetAfterRetrigger          silent   -60.8  -54.8  the portamento target after a retrigger. s160 THE DECLICK moved it -61.3 -> -60.8 inside the tolerance (the mixer's ramp shapes, F19)
PortaSample                       pitch90 +9.0   20.0  JUDGE p90 (the coordinator, s162): the median PASSED the old wrong render too (0.1 c), so it could not fail; the p90 reads it 502.9 c and the right render IT executes the portamento when the second row switches to sample two without compatible Gxx (the manifest's own words; this row used to say the opposite). JUDGE CHANGED s162 (XXVII.c), PortaSampleCompat's reason: 0.5 s whose two channels carry the SAME tone, so the mono `corr` judge reads the phase between them (+0.310 on the old wrong render, +0.148 on the right one, Schism's +0.926). With s162's sample swap HEAD is Schism's render window for window on the left (bad 7/9 -> 0/9); L-vs-R cents median 6.1 -> 0.6 and p90 1200.9 -> 6.6 (oracle 1.1 / 7.8, Schism 0.6 / 6.7). Was CONTESTED
PortaSampleCompat                 pitch90 +1.2   20.0  JUDGE p90 (the coordinator, s162): the median PASSED the old wrong render too (0.1 c), so it could not fail; the p90 reads it 502.9 c and the right render the same with compatible Gxx. JUDGE CHANGED s162 (XXVII.c): the `corr` judge PASSED the wrong render (+0.960: a sample swap, +4.7 dB and 500 cents off openmpt's left from 0.24 s) and read the right one +0.000 at a -1000 ms lag -- its two channels carry the SAME tone, so the mono fold's envelope is the phase between them (Schism's correct render read +0.143, the same artifact). The file is L-vs-R over a pitch effect, VibratoDouble's judge. Its median is blind to the old render (0.1 c); p90 is not: oracle 4.7 c, Schism 3.4, the declick tag 502.9, HEAD 3.4
PortaSmpSwap                      sides   +0.912   0.95  the sample swap glitch. GAP by 0.032 against the oracle's 0.974. s160 THE DECLICK moved it +0.918 -> +0.912 inside the tolerance (the mixer's ramp shapes, F19)
RandomPan                         corr    +0.996   0.95  pan swing must not be overridden by instrument pan or a pan envelope. s160 THE DECLICK moved it +0.995 -> +0.996 inside the tolerance (the mixer's ramp shapes, F19)
RandomWaveform                    side~     +0.6    3.0  panbrello's random waveform HOLDS for `speed` ticks -- vibrato and tremolo do not. JUDGE CHANGED s164b (F48), corr -> side: the file is ONE constant-level tone under a random panbrello (envelope CV 0.001), so its corr +0.995 was openmpt123's end fade correlating with our stop and NOTHING ELSE -- cut at the song's end the correlation is noise against noise (+0.205; Schism's +0.065 was the same artefact, its render ending 100 ms before the oracle's). The oracle re-rolls the random waveform (F68), so no per-window judge can see the HOLD; the side signal's RMS sees the DEPTH: ours +0.03 dB (Schism -2.23). The hold itself is player.zig's own (pan_rnd_val, ITTECH's DELAY nibble). s171 (m64's ruling, XXIX.H): MARKED `~` AND RE-PINNED +0.0 -> +0.6, the CENTRE. OUR render never moved; +0.0 was one oracle render. Over 232 of them ours-minus-ref read -0.95 .. +2.52 dB (median +0.64, sd 0.61), and one cached render read +2.0 against the old pin, which DRIFT_DB (1.5) flagged as a DRIFT. DRIFT_DB_RANDOM (2.5) holds all 232. A pan-depth defect still shows: our side shifted +4 dB reads GAP on all 232 renders, and -4 dB reads GAP on 165 and GAP or DRIFT on 230. A regression of OUR side smaller than that is lib-ab's to see: tools/lib-ab.sh renders this file byte for byte against its tag. THE BAR AND THE FENCE COLLIDE: DRIFT fires past +3.1 and the bar at 3.0, so an oracle render between +3.0 and +3.1 reads GAP with no DRIFT and moves the PASS count with no engine change. The highest of 472 renders (232 here, 240 in review 2) read +2.69, so it is rare, and the bar stays 3.0 until ruled
ResetEnvNoteOffOldFx              sides   +0.986   0.95  envelopes on note-off with Old Effects ON. -0.280 -> +0.816 with s149's three old-effects clauses (XXVI.a/5); PASSES since s159 (XXVII.b, F17): `=== nn` naming a DIFFERENT instrument hands the playing note that instrument's envelopes (not its global volume, not its waveform) — +0.816 -> +0.988 (Schism +0.986, the oracle 0.987). s160 THE DECLICK moved it +0.988 -> +0.986 inside the tolerance (the mixer's ramp shapes, F19)
ResetEnvNoteOffOldFx2             corr    +1.000   0.95  the second half of the same law. PASSES since s164b THE END CUT (F47): what was left after s149's old-effects clauses (XXVI.a/5; +0.122 -> +0.076 -> +0.677) was openmpt123's 100 ms fade past the end scored against our padding -- cut at our song's end +1.000, and the porta-cluster tag's render reads the same there: never an engine defect since s149. Schism +0.109 under the cut; the witness fails it
S7B_StillAppliesFilter            silent   -56.8  -50.8  a filter envelope stopped by S7B before its first tick still filters. PASSES since s164 (XXVII.e): the envelope stopped at position 0 applies modifier 0 -- "a filter cutoff equivalent to the midway envelope value" (the file's own paragraph; openmpt's ProcessPitchFilterEnvelope) -- where DUET applied nothing and the note played unfiltered. -19.7 -> -56.8 dBFS (Schism -56.7)
SCx-Reset                         silent   -37.0  -50.0  a lone instrument number after SCx resets the pitch. GAP: 13 dB over the oracle (-22.8 -> -22.7 with s149's SCx law, XXVI.a/2, -> -24.2 with the bare instrument number, XXVI.a/3, -> -37.0 with s159's F13: its map transposes +1 and the re-play was the MAPPED note mapped again, two semitones up). Schism fails it too (-26.7)
SampleNumberChange                sides   +0.999   0.95  a bare sample number change mid-note
SampleSustainAfterPorta           sides   +0.996   0.95  a sample's sustain loop after a portamento. PASSES since s149 (XXVI.a/4 THE SAMPLE-MODE KEY-OFF). +0.886 -> +0.996
SampleSustainAfterPortaCompatGxx  sides   +0.997   0.95  the same with compatible Gxx. PASSES since s162 (XXVII.c: under compatible Gxx the glide keeps the playing sample) -- was CONTESTED, Schism +0.928; vs openmpt's left, 50 ms windows, bad 63 -> 1 and off-pitch 35 -> 0 (+0.711 -> +0.798 with s149's sample-mode key-off, XXVI.a/4)
SampleSustainAfterPortaInstrMode  sides   +0.996   0.95  the same in instrument mode. PASSES since s162 (XXVII.c: without compatible Gxx an instrument number swaps the sample in under the glide and takes the key-off, the fade and the fadeout back; a different instrument on the same sample takes the key back too): vs openmpt's left, 100 ms windows, bad 20 -> 0 of 68 and no window off by more than 0.5 dB. +0.825 -> +0.826 with XXV.k/3 (the retrigger ramp)
SlideDelay                        silent   -49.1  -38.5  a slide under a tick delay. PASSES since s158-d (XXVII.d/5, IT.TXT's SDx: nothing in the cell is "interpreted until x frames into the row"): -18.4 -> -49.0 — no slide or vibrato before the delay tick, and a delayed note beside vol-col g is a glide target, not a retrigger (the gate alone reached -20.1). s160 THE DECLICK moved it -49.0 -> -49.1 inside the tolerance (the mixer's ramp shapes, F19)
SmpInsPanSurround                 corr    +1.000   0.95  a sample's or instrument's pan turns SURROUND off — XXV.i's law, one clause over
StoppedInstrSwap                  silent   -58.9  -52.7  swapping the instrument of a stopped note. PASSES since s159 (XXVII.b, F12): `^^^` and `SCx` end the voice and KEEP its volume, so the next instrument-less note plays at it (measured on both players, both modes) — -36.8 -> -58.8 dBFS (Schism -58.7). s160 THE DECLICK moved it -58.8 -> -58.9 inside the tolerance (the mixer's ramp shapes, F19)
SusAfterLoop                      sides   +1.000   0.95  a sustain loop after the sample's own loop
SwapNNA                           silent   -56.9  -51.0  an instrument swap under an NNA. PASSES since s159 (XXVII.b, F11): an instrument named on a tone-portamento glide gives the gliding voice ITS NNA, so the next note cuts it instead of fading it — -37.0 -> -56.9 dBFS (Schism -56.7)
VibratoDouble                     pitch     +2.5   10.0  the volume column's Hx and the effect column's Hxy are SEPARATE commands sharing one depth memory: the volume column wins and the two ADD UP. IMPLEMENTED s147, XXV.j — was +0.347
VibratoSweep0                     silent   -57.0  -50.8  a zero autovibrato sweep rate
VolColMemory                      silent   -66.6  -60.3  the volume column's a/b/c/d share one memory, separate from Dxy. s160 THE DECLICK moved it -66.8 -> -66.6 inside the tolerance (the mixer's ramp shapes, F19)
VolColNoSlideMemoryPropagation    silent   -61.2  -55.1  a volume-column slide's memory does not propagate to the others. s160 THE DECLICK moved it -61.3 -> -61.2 inside the tolerance (the mixer's ramp shapes, F19)
Volume-Macro-Letters              silent   -63.4  -50.0  the volume MIDI macro's letters (its message: "If everything is done right, the module should stay silent"). JUDGE CHANGED s164 (XXVII.e THE MIDI MACRO): its two channels are CENTRED and cancel, so the file's assertion is silence; the old `corr` +0.959 PASS was a render that did not run `u`/`v` at all. With the letters our render cancels to -63.4 dBFS (Schism -62.1) and the `porta-cluster` tag's reads -36.9 and FAILS this judge. The ORACLE fails its own file on rows 1-2 (-33.5 dBFS: 2535/161 RMS where we read 42/22 and Schism 59/23), which is why the premise prints ORACLE-MOVED and the bar is set by hand, not from the oracle
ZxxSecrets                        corr    +0.996   0.95  Zxx's undocumented corners. PASSES since s164b THE END CUT (F47) over s164's macro engine (XXVII.e F39/F40: its own table runs -- `h` the host channel, `o` the last Oxx, and a lone Oxx updates that memory, `FA`/`FC`/`FF` reset every channel to 7F/0 without touching the coefficients; +0.164 -> +0.923 whole); cut at our song's end +0.996 (Schism +0.994), and the porta-cluster tag's render reads +0.207 there and FAILS. Inside the 0.004: the resonance burst after each cutoff step at the channel's inherited Q 7F (pattern 1 rows 03/05, 70/135 RMS against the oracle's 47/110 -- Schism's 69/283), the filter's transient, not the macro
allvalues                         none       0.0    0.0  every field at its extreme -- a LOADER probe. Both engines render digital silence and only the lengths differ (ours 9.12 s, the oracle's 2.72 s), because channels 2-8 carry effect BYTES outside ITTECH's 1-26: we mask them the way schism's own IT loader does and openmpt does not. RULED a legitimate difference s148, XXVI.b -- the reasoning is LEN_RULED below, and the row prints LEN-RULED, never LEN-DIFF
cut-carry                         corr    +1.000   0.95  SCx against envelope carry. PASSES since s149 (XXVI.a/2 THE SCx LAW): its two channels are now byte-identical, which is the file's own assertion, so `sides` can no longer fail it and the oracle is the judge -- the same reason `multisample` gets a `corr` row. +0.805 sides -> +0.998 corr. s160 THE DECLICK moved it +0.998 -> +1.000 inside the tolerance (the mixer's ramp shapes, F19)
dct_smp_note_test                 silent   -45.3  -39.4  DCT sample checks only fire within one instrument; DCT note compares the PATTERN note, not the mapped one. PASSES since s159 (XXVII.b, F10): every check type is a pair with the instrument and the note is the pattern's — -10.4 -> -45.3 dBFS (Schism -45.2); it had been the loudest failure in the suite, and its `corr` row in it-ab.sh read +0.883 since M4
empty_sample_offset               corr    +0.999   0.95  an offset beside a note mapping to an empty sample slot is ignored whole. PASSES since s148's empty-map guard (XXVI.b): +0.942 -> +0.996, -> +0.999 with s159's F16 (a note on a sample with no data gives the displaced voice its NNA first)
emptyslot                         sides   +0.999   0.95  empty note-map slots do nothing. PASSES since s148's empty-map guard (XXVI.b): +0.617 -> +0.998. s160 THE DECLICK moved it +0.998 -> +0.999 inside the tolerance (the mixer's ramp shapes, F19)
env-flt-max                       sides   +0.999   0.95  a filter envelope at maximum neither enables nor disables filtering
envelope-ticks1                   corr    +0.997   0.95  the envelope tick counter. s160 THE DECLICK moved it +0.995 -> +0.997 inside the tolerance (the mixer's ramp shapes, F19)
envelope-ticks2                   corr    +0.997   0.95  the same, second shape. s160 THE DECLICK moved it +0.994 -> +0.997 inside the tolerance (the mixer's ramp shapes, F19)
envoff                            corr    +1.000   0.95  an instrument number beside a note-off. PASSES since s149 (XXVI.a/3 THE BARE INSTRUMENT NUMBER): 64 rows of bare `01`, every one of which we re-played. +0.735 -> +1.000
extreme-filter-test-1             corr    +0.999   0.95  the filter at its extremes
extreme-filter-test-2             corr    +0.976   0.95  the same, second shape. PASSES since s164b THE END CUT (F47): the whole GAP was openmpt123's 100 ms fade past the end scored against our padding -- cut at our song's end +0.976 (Schism +0.976), and the porta-cluster tag's render reads the same: this row was never an engine defect
exx-low                           corr    +0.999   0.95  Exx at the bottom of the frequency range
filter-7F                         sides   +0.766   0.95  cutoff 7F is not "no filter". GAP against the oracle's 0.980. s160 THE DECLICK moved it +0.780 -> +0.766 inside the tolerance (the mixer's ramp shapes, F19)
filter-nna                        sides   +0.997   0.95  the filter across an NNA. s160 THE DECLICK moved it +0.998 -> +0.997 inside the tolerance (the mixer's ramp shapes, F19)
filter-reset                      corr    +1.000   0.95  when the filter resets. PASSES since s164b THE END CUT (F47) over s164's law (XXVII.e F41: a Z7F NEXT TO A NOTE switches the filter off -- row 07 `C-5 .. Z7F` -- anywhere else it leaves the running filter alone; +0.367 -> +0.833 whole); cut at our song's end +1.000 (Schism +1.000), and the porta-cluster tag's render reads +0.451 there and FAILS. Built L-vs-R, but the ORACLE's own sides correlation is 0.895 -- under the 0.95 that certifies the premise -- so the row is judged against the oracle
filter-reset-carry                corr    +0.998   0.95  the filter reset against envelope carry. PASSES since s164 (XXVII.e): row 01's `C-5 .. Z7F` next to a note switches the filter off, which the note on row 00's Z20 had engaged. +0.855 -> +0.998 (Schism +0.998)
filter-reset-envelope             silent   -42.3  -36.1  the filter envelope's own reset
flt-env-carry                     sides   +0.996   0.95  filter envelope carry. s160 THE DECLICK moved it +0.995 -> +0.996 inside the tolerance (the mixer's ramp shapes, F19)
fltmacro                          sides   +0.998   0.95  the filter MIDI macros
freqreset-noins                   corr    +0.999   0.95  a sample frequency change with no instrument number. OUR two channels come out sample-identical, which makes `sides` unfailable, so the row is judged against the oracle
glissando                         pitchvs  +10.4   20.0  S1x glissando. PASSES since s165 (XXVII.f F51): under S11 a gliding voice sounds the semitone AT OR ABOVE its running pitch on its sample's own ladder until the next note -- openmpt's CHN_PORTAMENTO, which this file's EE4/E00 rows after the glide read; Schism lets go when the G rows stop, which is its 59.9 here (measured with tests/corpus/inst/glissando-snap.it; contested on that clause alone, the oracle's taken). +87.1 -> +10.4 c. Was: UNIMPLEMENTED (XXV's T6 audit); its corr +0.985 had been openmpt123's end fade on a constant-level tone (F48)
globalvol-invalid                 silent  -999.0 -993.0  V81..VFF must not change the global volume; the module must be COMPLETELY silent. PASSES since s158-d (XXVII.d/1): IT.TXT's Vxx, "values greater than 80h are ignored at playtime" — we clamped them to 128 and rendered -15.0 dBFS; now digital zero, like the oracle
gm-trippy01                       corr    +0.996   0.95  a real tune over the pattern-loop laws. s165 XXVII.f: +0.962 -> +0.996 by THE TREMOR LAW (1,155 Ixy cells: x on / y off from tick 0, the +1 Old Effects' alone, the phase carried across notes; Schism +0.844)
gxsmp                             sides   +0.996   0.95  Gxx across a sample change. PASSES since s148's empty-map guard (XXVI.b): +0.699 -> +0.996
gxsmp2                            sides   +0.997   0.95  the same, second shape. PASSES since s162 (XXVII.c: without compatible Gxx an instrument number swaps the sample in under the glide): vs Schism's left, 50 ms windows, bad 7 -> 0 of 28 and one-side-silent 4 -> 0. +0.582 -> +0.879 with s148's guard
gxxtest                           sides   +0.976   0.95  portamento plus a sample change. s160 THE DECLICK moved it +0.975 -> +0.976 inside the tolerance (the mixer's ramp shapes, F19)
gxxtest2temp                      corr    +1.000   0.95  the same, second shape
ins-flt-porta-reset               corr    +0.999   0.95  an instrument's filter reset under a portamento. PASSES since s164b THE END CUT (F47): the whole GAP was openmpt123's 100 ms fade past the end on a 2 s file that ends mid-note -- cut at our song's end +0.999 (Schism +0.999), and the porta-cluster tag's render reads the same: never an engine defect. (s160's F21 read its +0.498 -> +0.408 as two retrigger windows moving onto Schism's RMS -- true, and not the gap)
ins-oc                            sides   +0.994   0.95  the instrument/note-map matrix, one of four. PASSES since s149: +0.466 -> +0.677 (XXVI.a/5 the old-effects clauses) -> +0.994 (XXVI.a/6 the carry)
ins-ox                            sides   +0.994   0.95  the second of four. PASSES since s149 (XXVI.a/5 THE OLD EFFECTS NOTE-OFF). +0.739 -> +0.967. s160 THE DECLICK moved it +0.967 -> +0.994 inside the tolerance (the mixer's ramp shapes, F19)
ins-xc                            sides   +0.995   0.95  the third of four. PASSES since s149 (XXVI.a/5 THE OLD EFFECTS NOTE-OFF). +0.569 -> +0.995
ins-xx                            sides   +1.000   0.95  the fourth of four. s160 THE DECLICK moved it +0.999 -> +1.000 inside the tolerance (the mixer's ramp shapes, F19)
last                              corr    +1.000   0.95  a real tune, "The Last Morning"
macro-lastnote                    silent   -56.8  -50.7  the MIDI macro letter n sends the last TRIGGERED note. PASSES since s164 (XXVII.e THE MIDI MACRO): Z80 = "F0F000n" in its own table, the pattern note before any === or ^^^. -19.6 -> -56.8 dBFS (Schism -56.7)
midipoop                          none       0.0    0.0  a 0.1 s MIDI-macro probe; both engines render digital silence
multisample                       corr    +1.000   0.95  a multisample instrument's note map. Same reason as freqreset-noins: our channels are sample-identical, so `sides` would be vacuous
noteoff2                          sides   +0.999   0.95  a note-off against an envelope
noteoff3                          corr    +1.000   0.95  the third note-off shape. PASSES since s149 (XXVI.a/5 THE OLD EFFECTS NOTE-OFF). +0.145 -> +0.988, and it is the file that caught schism's position reset in that block: taking that one line put this row back to +0.214. s160 THE DECLICK moved it +0.988 -> +1.000 inside the tolerance (the mixer's ramp shapes, F19)
porta-offset                      sides   +1.000   0.95  the volume column's gx beside Oxx. PASSES since s162 (XXVII.c: an Oxx beside a glide moves the gliding voice): +0.549 -> +1.000
retrig                            sides   +0.998   0.95  Qxy retrigger against instrument envelopes. PASSES since s158-d (XXVII.d/7): +0.868 -> +0.998 — a Qxy never revives a voice that has stopped (its `^^^` rows: the cut voice stays cut). The oracle 0.999, Schism 0.998
retrig-short                      corr    +1.000   0.95  a note shorter than the first retrigger is not retriggered. PASSES since s158-d: +0.144 -> +0.119 (XXVII.d/6, Qxy's phase — the looped half) -> +1.000 (XXVII.d/7, a stopped voice is never revived — the one-shot half)
s77                               sides   +0.999   0.95  S77/S79/S7B PAUSE the envelopes, they do not turn them off. s160 THE DECLICK moved it +1.000 -> +0.999 inside the tolerance (the mixer's ramp shapes, F19)
s7xinsnum                         sides   +0.999   0.95  S7x beside an instrument number (+0.962 -> +0.998 with s149's bare instrument number, XXVI.a/3). s160 THE DECLICK moved it +0.998 -> +0.999 inside the tolerance (the mixer's ramp shapes, F19)
sbx-priority                      sides   +0.995   0.95  Bxx left of SBx lets the loop win. +0.993 -> +0.994 with XXV.k/3 (the retrigger ramp). s160 THE DECLICK moved it +0.994 -> +0.995 inside the tolerance (the mixer's ramp shapes, F19)
scx                               silent   -49.5  -41.2  SCx beside an instrument number. PASSES since s149 (XXVI.a/2 THE SCx LAW). -37.7 -> -48.9 dBFS. s160 THE DECLICK moved it -48.9 -> -49.5 inside the tolerance (the mixer's ramp shapes, F19)
smallest                          level     -1.2    3.0  the smallest playing .IT — a LOADER probe, 0.17 s of audio
surround-pan                      sides   +1.000   0.95  pan swing, panbrello and pan envelopes have NO effect on a surround channel (the mono sum is blind to this file — it cancels)
swaptest                          silent   -45.9  -39.6  sample swapping
swing1                            corr    +1.000   0.95  volume swing is multiplied by the volume, so v00 is silence
swing2                            none       0.0    0.0  the whole module must be silent for the same reason; both engines render digital zero
swing3                            swing      0.0    0.0  which variables volume swing touches. RANDOM BY DESIGN — only the per-note level SPREAD can agree
swing4                            swing      0.0    0.0  the same, second shape
swing5                            swing      0.0    0.0  the same, third shape
test-notes1c                      corr    +1.000   0.95  schism's 2010 note tests. THE LEN-DIFF WAS THE SUITE'S, NOT THE ENGINE'S (s148, XXVI.b): this is the ONE file of the 140 with more than one subsong (five), and openmpt123's default `--subsong -1` played all five consecutively -- 60 s against our 8 s of subsong 0, which is what Impulse Tracker plays and what DUET plays (GOTCHAS SS openmpt123's duration and render CONCATENATE HIDDEN SUBSONGS). The oracle now renders with `--subsong 0` and the two agree to 0.08 s
tickdelay                         sides   +0.998   0.95  a note delay against a tick delay
tremolo                           corr~   +0.984   0.95  Rxy's waveform tables. +0.870 -> +0.914 with XXV.k/2 (IT's own tables: the SQUARE was the whole of it), then PASSES at +0.976 with s149's two (XXVI.a/7, FINDINGS F73): a fresh `Rxy` reads entry 0 on its own first tick and steps afterwards, and a new note does not rewind the position. s160 THE DECLICK moved it +0.976 -> +0.982 inside the tolerance (the mixer's ramp shapes, F19). s171: RE-CENTRED +0.982 -> +0.984, the median of 200 oracle renders (+0.975 .. +0.990, sd 0.003); 0 of 200 drift
vibrato                           corr~   +0.880   0.95  Hxy's waveform tables with Old Effects OFF. +0.511 -> +0.875 with XXV.k/2. Still a GAP: the fourth pattern is the RANDOM waveform, stochastic in both engines, which is why it-ab's own row cuts this file at 11 s. s160 THE DECLICK moved it +0.875 -> +0.839 inside the tolerance (the mixer's ramp shapes, F19). s171: RE-CENTRED +0.839 -> +0.880. +0.839 was one render (s160); 200 read +0.828 .. +0.930 (median +0.880, sd 0.021); 0 of 200 drift
vibrato-oldfx                     corr~   +0.923   0.95  the same tables with Old Effects ON, where IT plays the vibrato BACKWARDS and TWICE AS DEEP. +0.095 -> +0.880 with XXV.k/1 (ITTECH's `if (OldEffects) depth <<= 1`, never implemented until then) -> +0.918 with XXV.k/2's tables beside it. Still a GAP for the same random-waveform reason as `vibrato`. s160 THE DECLICK moved it +0.918 -> +0.911 inside the tolerance (the mixer's ramp shapes, F19). s171: RE-CENTRED +0.911 -> +0.923, the median of 200 oracle renders (+0.898 .. +0.945, sd 0.009); 0 of 200 drift. THE BAR IS CLOSE: the highest oracle render seen reads +0.9445 (200 here; review 2's 320 topped at +0.9441) against the 0.95 bar, so GAP is stable today, but if OUR render improves by 0.006 or more this row will flip between PASS and GAP with the oracle's roll
vol-env-carry                     sides   +0.997   0.95  volume envelope carry. PASSES since s149 (XXVI.a/6 THE CARRY IS THE INSTRUMENT'S OWN): from its row 0x10 on the file switches instrument 01 for 03, both with carry set, and the envelope must RESTART. +0.351 -> +0.999. s160 THE DECLICK moved it +0.999 -> +0.997 inside the tolerance (the mixer's ramp shapes, F19)
weirdloop                         corr    +1.000   0.95  a pattern loop with a strange target
"""

SILENCE_BAR_MARGIN = 6.0     # dB over the oracle's own RMS
LEN_TOL_S = 0.15             # the oracle's tail alone is ~0.05 s
LEN_TOL_FRAC = 0.03

# THE ONE RULED LENGTH DIFFERENCE (s148, XXVI.b).
#
# A LEN-DIFF is the most severe thing this board can say: not "slightly
# wrong" but NOT PLAYING THE FILE. It is never waived by a tolerance.
# This one is waived by a RULING, on a file whose own purpose is to
# hold values no legal module contains, and the ruling is written out
# here so nobody has to re-derive it from a render.
LEN_RULED = {
    "allvalues": (
        "the effect byte is out of range, and we mask it the way IT does. "
        "This file puts every field at its extreme, so channels 2-8 carry "
        "effect bytes 32/64/96/128/160/192/224 upwards where ITTECH.TXT "
        "allows 1-26 (A-Z). DUET keeps the low five bits -- `cmd & 0x1f` in "
        "src/it/loader.zig, which is byte for byte what schismtracker's own "
        "IT loader does (fmt/it.c: `effect = slurp_getc(fp) & 0x1f`) -- so "
        "row 1's eight illegal bytes all read as Axx and the last one wins: "
        "speed 225, two rows of 4.5 s, 9.12 s before row 2's Bxx ends the "
        "song. libopenmpt reads the same bytes as one Axx on channel 3 "
        "alone (its own pattern view prints `A41` there and nothing on the "
        "other seven), takes speed 65, and ends at 2.72 s. Nothing audible "
        "can choose between them: the module has 0 samples and 0 "
        "instruments, and both engines render digital silence. We stand "
        "with schism."
    ),
}
DRIFT_CORR = 0.03            # it-ab's tolerance, one board over
DRIFT_CORR_RANDOM = 0.10     # a `~` row: the oracle re-rolls, measured
DRIFT_DB = 1.5
# A `~` row on a dB judge that reads the oracle (`side`, `level`). s171
# measured RandomWaveform's `side` over 232 oracle renders with ours fixed:
# -0.95 .. +2.52 dB, median +0.64, sd 0.61. Around its +0.6 centre the
# widest roll is 1.92 dB off, so 2.5 is that plus a 0.58 dB margin.
DRIFT_DB_RANDOM = 2.5
DRIFT_CENTS = 3.0
# The judges a `~` may mark: their VALUE reads the oracle's render and they
# have a `~` tolerance. `sides`, `pitch`, `pitch90` and `silent` read ours
# alone; `pitchvs` reads the oracle but no re-rolling file uses it.
RANDOM_JUDGES = ("corr", "side", "level")
# THE RULED RANDOM TOLERANCES (s171, m64's ruling). A `~` row takes its
# family's tolerance (DRIFT_CORR_RANDOM, DRIFT_DB_RANDOM) unless the
# oracle's own spread outgrows it. Then the row is named here with its
# judge, its tolerance in that judge's unit and the measurement that set
# it. parse_table refuses a name that is not a `~` row of THE TABLE, and
# a judge that is not the row's, so a judge change cannot quietly turn
# a correlation into dB.
DRIFT_RANDOM_RULED = {
    "GlobalVolume-Macro": (
        "corr",
        0.25,
        "200 oracle renders with ours fixed: corr +0.449 .. +0.807, "
        "median +0.642 (the pin), sd 0.075. The widest is 0.193 from the "
        "centre, and 0.25 is that plus a 0.057 margin (30 %, the margin "
        "DRIFT_DB_RANDOM has). DRIFT_CORR_RANDOM (0.10) flagged 58 of 200.",
    ),
}
PITCH_OPT = {"from": 0.0, "to": 0.0, "hop": 10.0, "win": 40.0, "band": None,
             "fmin": 55.0, "fmax": 2400.0, "gate_db": -55.0, "bar": 10.0,
             "csv": False}


def read_stereo(path):
    w = wave.open(path)
    n, ch, sr = w.getnframes(), w.getnchannels(), w.getframerate()
    assert ch == 2, f"{path}: stereo expected, got {ch}"
    a = array.array("h", w.readframes(n))
    return a[0::2], a[1::2], sr


def db(v):
    return -999.0 if v <= 0 else 20.0 * math.log10(v / 32768.0)


def rms_db(a):
    if not len(a):
        return -999.0
    s = 0
    for x in a:
        s += x * x
    return db(math.sqrt(s / len(a)))


def mono(left, right):
    m = min(len(left), len(right))
    return array.array("h", [(left[i] + right[i]) // 2 for i in range(m)])


def pitch_sides(path):
    """(median, p90) |cents| between one render's own two channels, or
    None. The MEDIAN is the `pitch` judge's number; the P90 is the
    `pitch90` judge's (s162, XXVII.c F37): on a file whose defect lives
    in a MINORITY of the windows — PortaSampleCompat's wrong render sat
    500 cents off for a third of its 0.5 s — the median reads 0.1 c on
    right and wrong alike, so a median judge there cannot fail."""
    st = wp.ab_stats(wp.track_file(path, PITCH_OPT, 0),
                     wp.track_file(path, PITCH_OPT, 1))
    return None if st is None else (st[0], st[1])


def lag_corr(e1, e2):
    """The envelope correlation with it-ab's +-1 s lag search."""
    best = -2.0
    for lag in range(-20, 21):
        c = sc.pearson(e1[max(0, -lag):], e2[max(0, lag):])
        if c > best:
            best = c
    return best


def one_render(path, sr_want=None):
    """One stereo wav -> its two channels, mono, envelopes, sides, rms."""
    l, r, sr = read_stereo(path)
    if sr_want is not None and sr != sr_want:
        raise RuntimeError(f"{path}: {sr} Hz against {sr_want} — never resample "
                           "(GOTCHAS § THE SECOND WITNESS)")
    m = mono(l, r)
    side = array.array("h", [(a - b) // 2 for a, b in zip(l, r)])
    return {"sr": sr, "dur": len(l) / sr, "rms": rms_db(m), "side": rms_db(side),
            "mono": m, "end": sound_end(l, r),
            "env": sc.envelope(m, sr, 50),
            "sides": sc.pearson(sc.envelope(l, sr, 50), sc.envelope(r, sr, 50)),
            "vac": l == r}


def sound_end(left, right):
    """One past the last sample that is not digital zero on EITHER
    channel — the song's end in a render that pads with silence. Read
    on both channels, not the mono fold: a surround voice sums to zero."""
    n = min(len(left), len(right))
    while n > 0 and left[n - 1] == 0 and right[n - 1] == 0:
        n -= 1
    return n


END_FADE_SAMPLES = 4800 + 2048   # openmpt123's fade + one chunk of our padding


def corr_cut(ours, ref):
    """Where the `corr` judge cuts both renders (F47): our sound's end,
    when the reference runs on past it by no more than the fade and a
    chunk; None = no cut, score the whole renders."""
    end, n_ref = ours["end"], len(ref["mono"])
    if 0 < end < n_ref <= end + END_FADE_SAMPLES:
        return end
    return None


def env_to(rend, cut):
    return rend["env"] if cut is None else sc.envelope(rend["mono"][:cut], rend["sr"], 50)


def pitch_vs(a, b):
    """p90 |cents| between two RENDERS' pitch tracks (left channel), or
    None — the `pitchvs` judge's number (F48): our pitch against the
    oracle's, where `pitch_sides` reads one render's L against its R."""
    st = wp.ab_stats(wp.track_file(a, PITCH_OPT, 0), wp.track_file(b, PITCH_OPT, 0))
    return None if st is None else st[1]


def measure(d, name, want_pitch=False, want_pitchvs=False):
    """Everything any judge could want, for one file, both engines —
    and, when `<name>-schism.wav` is there, THE SECOND WITNESS's numbers
    under the `_s` keys (s158)."""
    o = one_render(f"{d}/{name}-ours.wav")
    r = one_render(f"{d}/{name}.it.wav", o["sr"])
    cut = corr_cut(o, r)
    po = pr = None
    if want_pitch:
        po = pitch_sides(f"{d}/{name}-ours.wav")
        pr = pitch_sides(f"{d}/{name}.it.wav")
    m = {
        "pitch_o": po and po[0], "pitch_r": pr and pr[0],
        "pitch90_o": po and po[1], "pitch90_r": pr and pr[1],
        "pitchvs_o": pitch_vs(f"{d}/{name}-ours.wav", f"{d}/{name}.it.wav") if want_pitchvs else None,
        "dur_o": o["dur"], "dur_r": r["dur"],
        "rms_o": o["rms"], "rms_r": r["rms"],
        "side_o": o["side"], "side_r": r["side"],
        "sides_o": o["sides"], "sides_r": r["sides"],
        "vac_o": o["vac"], "vac_r": r["vac"],
        "corr": lag_corr(env_to(o, cut), env_to(r, cut)),
        "cut": cut,
        "schism": False,
    }
    sp = f"{d}/{name}-schism.wav"
    if os.path.exists(sp):
        w = one_render(sp, o["sr"])
        m.update({"schism": True, "dur_s": w["dur"], "rms_s": w["rms"], "side_s": w["side"],
                  "sides_s": w["sides"], "vac_s": w["vac"],
                  "corr_s": lag_corr(env_to(w, cut), env_to(r, cut)),
                  })
        ps = pitch_sides(sp) if want_pitch else None
        m.update({"pitch_s": ps and ps[0], "pitch90_s": ps and ps[1],
                  "pitchvs_s": pitch_vs(sp, f"{d}/{name}.it.wav") if want_pitchvs else None})
    return m


def parse_table():
    rows = []
    for line in TABLE.strip().splitlines():
        parts = line.split(None, 4)
        name, judge, pin, bar = parts[0], parts[1], parts[2], parts[3]
        note = parts[4] if len(parts) > 4 else ""
        # the `~` widens a tolerance, so it is fenced to the judges whose
        # value reads the oracle's roll (s171): anywhere else it would
        # widen nothing, or widen a judge the roll cannot move
        if judge.endswith("~") and judge.rstrip("~") not in RANDOM_JUDGES:
            sys.exit(f"it-conform: THE TABLE: {name}: `~` on `{judge}`, but a `~` "
                     f"widens only {', '.join(RANDOM_JUDGES)}")
        rows.append((name, judge, float(pin), float(bar), note))
    marked = {r[0]: r[1].rstrip("~") for r in rows if r[1].endswith("~")}
    for name, (judge, _, _) in DRIFT_RANDOM_RULED.items():
        if name not in marked:
            sys.exit(f"it-conform: DRIFT_RANDOM_RULED names {name}, "
                     "which is not a `~` row of THE TABLE")
        if marked[name] != judge:
            sys.exit(f"it-conform: DRIFT_RANDOM_RULED rules {name} as `{judge}`, "
                     f"but THE TABLE judges it `{marked[name]}`: re-measure its tolerance")
    return rows


def judge_row(judge, pin, bar, m, who="o", name=None):
    """-> (value, unit, passed, drift, premise) for one row.

    `who` picks the render the judge reads: "o" is OURS (the pinned
    engine — DRIFT means something), "s" is THE SECOND WITNESS (s158:
    the same judge and bar on Schism's render, no pin, so `drift` is
    always False there). `name` finds a ruled tolerance
    (DRIFT_RANDOM_RULED) for a `~` row."""
    premise = ""
    rnd = judge.endswith("~")
    judge = judge.rstrip("~")
    ruled = DRIFT_RANDOM_RULED[name][1] if rnd and name in DRIFT_RANDOM_RULED else None
    # a `~` widens only the judge it marks, never `sides` (s171)
    if rnd and judge == "corr":
        tol = ruled if ruled is not None else DRIFT_CORR_RANDOM
    else:
        tol = DRIFT_CORR
    if rnd and judge in ("side", "level"):
        db_tol = ruled if ruled is not None else DRIFT_DB_RANDOM
    else:
        db_tol = DRIFT_DB
    pinned = who == "o"
    if judge == "sides":
        ours = m["sides_" + who]
        # VACUOUS is about OUR render: identical channels make the judge
        # unfailable. The ORACLE's being identical only means it passes
        # its own file perfectly, which is the premise, not a problem.
        if m["vac_" + who]:
            premise = "VACUOUS"
        elif m["sides_r"] < 0.95:
            premise = "ORACLE-MOVED"
        return ours, "", ours >= bar, pinned and abs(ours - pin) > tol, premise
    if judge in ("pitch", "pitch90"):
        ours = m[judge + "_" + who]
        if ours is None:
            return 0.0, "c", False, False, "NO-PITCH"
        if m[judge + "_r"] is None or m[judge + "_r"] > bar:
            premise = "ORACLE-MOVED"
        return ours, "c", ours <= bar, pinned and abs(ours - pin) > DRIFT_CENTS, premise
    if judge == "pitchvs":
        ours = m["pitchvs_" + who]
        if ours is None:
            return 0.0, "c", False, False, "NO-PITCH"
        return ours, "c", ours <= bar, pinned and abs(ours - pin) > DRIFT_CENTS, premise
    if judge == "corr":
        ours = m["corr" if pinned else "corr_s"]
        return ours, "", ours >= bar, pinned and abs(ours - pin) > tol, premise
    if judge == "silent":
        ours = m["rms_" + who]
        want = round(m["rms_r"] + SILENCE_BAR_MARGIN, 1)
        if abs(want - bar) > DRIFT_DB:
            premise = "ORACLE-MOVED"
        return ours, "dB", ours <= bar, pinned and abs(ours - pin) > DRIFT_DB, premise
    if judge == "side":
        ours = m["side_" + who] - m["side_r"]
        return ours, "dB", abs(ours) <= bar, pinned and abs(ours - pin) > db_tol, premise
    if judge == "level":
        ours = m["rms_" + who] - m["rms_r"]
        return ours, "dB", abs(ours) <= bar, pinned and abs(ours - pin) > db_tol, premise
    return 0.0, "", None, False, premise


def emit_pins(d, rows):
    """THE TABLE again, with today's numbers in the pin and bar columns.

    Re-pinning is a deliberate act: measure, read the diff row by row,
    paste it back, and say in the commit which rows moved and why."""
    for name, judge, pin, bar, note in rows:
        j = judge.rstrip("~")
        if not os.path.exists(f"{d}/{name}-ours.wav") or j in ("none", "swing"):
            print(f"{name:<34}{judge:<8}{pin:>6.1f} {bar:>6.1f}  {note}")
            continue
        m = measure(d, name, j in ("pitch", "pitch90"), j == "pitchvs")
        ours, unit, _, _, _ = judge_row(judge, pin, bar, m)
        nbar = bar
        if j == "silent":
            nbar = round(m["rms_r"] + SILENCE_BAR_MARGIN, 1)
        if judge.endswith("~"):
            # a `~` pin is a CENTRE over many renders (s171): keep it, so
            # pasting this back never re-pins the row from ONE render
            fmt = "+.3f" if unit == "" else "+.1f"    # as THE TABLE prints it
            print(f"it-conform --pins: {name} is a `~` row: its pin "
                  f"{pin:{fmt}} is kept (one render reads {ours:{fmt}}); "
                  "re-pin it from the median of many renders", file=sys.stderr)
            ours = pin
        if unit == "":
            print(f"{name:<34}{judge:<8}{ours:+.3f} {nbar:>6.2f}  {note}")
        else:
            print(f"{name:<34}{judge:<8}{ours:+6.1f} {nbar:>6.1f}  {note}")


def witness(judge, bar, m):
    """THE SECOND WITNESS's cell: (verdict word, value string). The same
    judge and bar as ours, on Schism's render; `-` when there is none.
    A length disagreement is APPENDED, never folded into the verdict:
    Schism's disk writer stops at the song's end where openmpt123 plays
    to the cap, so its length is information, not a judgement."""
    if not m.get("schism") or judge.rstrip("~") in ("none", "swing"):
        return "-", ""
    v, unit, ok, _, _ = judge_row(judge, 0.0, bar, m, who="s")
    vs = f"{v:+.3f}" if unit == "" else f"{v:+.1f}"
    word = "PASS" if ok else "GAP"
    if abs(m["dur_s"] - m["dur_r"]) > max(LEN_TOL_S, LEN_TOL_FRAC * max(m["dur_r"], 0.01)):
        word += " LEN"
    return word, vs


def main():
    d = sys.argv[1]
    only_gaps = "--gaps" in sys.argv
    cross = "--cross" in sys.argv
    csv = "--csv" in sys.argv
    rows = parse_table()
    if "--pins" in sys.argv:
        emit_pins(d, rows)
        return
    npass = ngap = nnone = ndrift = nlen = nruled = 0
    ws_pass = ws_gap = 0
    out = []
    for name, judge, pin, bar, note in rows:
        if not os.path.exists(f"{d}/{name}-ours.wav"):
            out.append((name, judge, "", "", "MISSING", note, "-", ""))
            continue
        m = measure(d, name, judge.rstrip("~") in ("pitch", "pitch90"), judge.rstrip("~") == "pitchvs")
        lendiff = abs(m["dur_o"] - m["dur_r"]) > max(
            LEN_TOL_S, LEN_TOL_FRAC * max(m["dur_r"], 0.01))
        ruled = lendiff and name in LEN_RULED
        if ruled:
            lendiff = False
        if judge.rstrip("~") in ("none", "swing"):
            nnone += 1
            verdict = "n/a"
            ours_s = "-"
        else:
            ours, unit, ok, drift, premise = judge_row(judge, pin, bar, m, name=name)
            ours_s = f"{ours:+.3f}" if unit == "" else f"{ours:+.1f}"
            verdict = "PASS" if ok else "GAP"
            if lendiff:
                verdict = "GAP"
            if ok and not lendiff:
                npass += 1
            else:
                ngap += 1
            if drift:
                verdict += " DRIFT"
                ndrift += 1
            if premise:
                verdict += " " + premise
        if lendiff:
            verdict += " LEN-DIFF"
            nlen += 1
        elif ruled:
            verdict += " LEN-RULED"
            nruled += 1
        w_word, w_val = witness(judge, bar, m)
        if w_word.startswith("PASS"):
            ws_pass += 1
        elif w_word.startswith("GAP"):
            ws_gap += 1
        out.append((name, judge, ours_s,
                    f"{pin:+.3f}" if judge.rstrip("~") in ("sides", "corr")
                    else (f"{pin:+.1f}"
                          if judge.rstrip("~") in ("silent", "level", "side", "pitch", "pitch90", "pitchvs")
                          else "-"),
                    verdict, note, w_word, w_val))
    if csv:
        for r in out:
            print(",".join(str(x).replace(",", ";") for x in r))
        return
    have_w = any(r[6] != "-" for r in out)
    # THE CROSS: our verdict against the witness's, per file
    chase = [r for r in out if r[4].startswith("GAP") and r[6].startswith("PASS")]
    both = [r for r in out if r[4].startswith("GAP") and r[6].startswith("GAP")]
    theirs = [r for r in out if r[4].startswith("PASS") and r[6].startswith("GAP")]
    if cross:
        for title, rs in (("OUR GAP, SCHISM PASS — both players agree there is a "
                           "right answer we miss: THE CHASEABLE POOL", chase),
                          ("BOTH GAP — a contested corner, or an openmpt-ism", both),
                          ("WE PASS, SCHISM GAP — why the witness is not the oracle", theirs)):
            print(f"\n== {title} ({len(rs)})")
            print(f"   {'file':<34}{'judge':<7}{'ours':>8}{'schism':>8}")
            for name, judge, ours_s, _, verdict, note, w_word, w_val in rs:
                print(f"   {name:<34}{judge:<7}{ours_s:>8}{w_val:>8}")
        print()
    if not cross or only_gaps:
        head = f"{'file':<34}{'judge':<7}{'ours':>8}{'pin':>8}  verdict"
        if have_w:
            head += f"{'':<{max(1, 30 - 8)}}schism"
        print(head)
        for name, judge, ours_s, pin_s, verdict, note, w_word, w_val in out:
            if only_gaps and verdict.startswith("PASS"):
                continue
            line = f"{name:<34}{judge:<7}{ours_s:>8}{pin_s:>8}  {verdict}"
            if have_w and w_word != "-":
                line = f"{line:<87} {w_word} {w_val}"
            print(line)
            if only_gaps and note:
                print(f"{'':<34}{note}")
    total = npass + ngap + nnone
    print(f"-- {total} files: {npass} PASS, {ngap} GAP, {nnone} not scored"
          f"  .  DRIFT {ndrift}  LEN-DIFF {nlen}"
          + (f"  LEN-RULED {nruled}" if nruled else ""))
    if have_w:
        # worded so that battery-check's conformance facts ("83 PASS",
        # "51 GAP" — OUR numbers) never read the witness's as ours
        print(f"-- the second witness passes {ws_pass}, fails {ws_gap}  .  "
              f"our GAP + schism PASS {len(chase)}  .  both GAP {len(both)}  .  "
              f"we PASS + schism GAP {len(theirs)}")
    for name in sorted(n for n in LEN_RULED if any(r[0] == n for r in out)):
        if only_gaps:
            print(f"   LEN-RULED {name}: {LEN_RULED[name]}")
    if ndrift:
        print("DRIFT: a row moved off its pin — our engine changed, "
              "explain it or fix it")
        sys.exit(1)


if __name__ == "__main__":
    main()
