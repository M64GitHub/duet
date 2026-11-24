#!/usr/bin/env python3
"""DUST FM's listening set (block XXX, Phase 1): renders a folder of WAVs
with `duet --fm-render` and writes a RECIPES.txt beside them in every
folder: per file, what it is, what to listen for, and the exact command
(run from the repo root), so any sound can be copied, edited and re-run.

    python3 tools/fm-listen.py                 # into wav-renders/v2/
    python3 tools/fm-listen.py --only c64      # the folders/files matching
    python3 tools/fm-listen.py --out DIR --bin zig-out/bin/duet --jobs 4

Layout (v2, s173 — v1 put the ratios on a saw, where a whole-number
ratio is nearly inaudible, and is kept beside it in wav-renders/fm):
wav-renders/v2/fm/01-tri-ratios .. 09-c64 (audio-rate FM on one SID
voice; most files play every note plain, then with FM: --compare) and
wav-renders/v2/wave-seq/ (the waveform switched at audio rate: each base
sound plain, then under each table). wav-renders/ is git-ignored. Notes
are IT names: C-5 is middle C.
"""
import argparse
import os
import shlex
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

PLUCK = ["--notes", "C-3,C-4,C-5,C-6", "--gate", "0.5", "--tail", "1.0", "--adsr", "0A6A"]
HELD = ["--notes", "C-4,C-5", "--gate", "1.6", "--tail", "0.4", "--adsr", "00F6"]
# the depth falls from its peak to 20 % over 1.5 s: FM you can follow
SLOW_STRIKE = ["--depth-env", "0,1500,20,300"]
AB = ["--compare"]
AB_NOTE = "Every note twice: first plain (the carrier alone), then with FM."


def sweep(note, top, secs=8):
    """one held note, the depth swept linearly 0 -> top % over `secs`"""
    return ["--notes", note, "--gate", str(secs + 0.5), "--tail", "1.0", "--adsr", "00F9",
            "--depth", str(top), "--depth-env", f"{secs * 1000},0,100,300"]


def kind(r):
    rf = float(r)
    if rf == int(rf):
        return "a whole-number ratio: the sidebands land on the note's harmonics, the tone stays pitched"
    if (1 / rf) == int(1 / rf):
        return ("a sub-harmonic ratio: the sidebands land on the harmonics of the note's lower octave, "
                "so the FM pass sounds an octave down")
    return "an inharmonic ratio: the sidebands land between the harmonics - metallic, bell-like"


SETS = []


def add(folder, name, about, args):
    SETS.append((folder, name, about, args))


# ---- 01: the ratios on a TRIANGLE, the SID's closest thing to a sine, where FM shows
for r, rn in [("1", "1"), ("2", "2"), ("3", "3"), ("0.5", "0p5"), ("1.41", "1p41"), ("2.76", "2p76"),
              ("3.5", "3p5")]:
    add("fm/01-tri-ratios", f"tri-r{rn}",
        f"{AB_NOTE} Triangle, ratio {r}, depth 100 % held (FM index {1 / float(r):.2f}): {kind(r)}. "
        f"C-4 then C-5.",
        ["--wave", "tri", "--ratio", r, "--depth", "100"] + AB + HELD)

# ---- 02: the saw - why v1 was quiet, and where it is not
add("fm/02-saw-inharmonic", "saw-r1",
    f"{AB_NOTE} Saw, ratio 1, depth 100 % - the case v1 was built on, kept as the warning: a saw already "
    "has every harmonic and a whole-number ratio only moves energy between them (measured: under 1 dB per "
    "harmonic). Plucks C-3..C-6, the depth falling over 1.5 s.",
    ["--wave", "saw", "--ratio", "1", "--depth", "100"] + SLOW_STRIKE + AB + PLUCK)
for r, rn in [("1.41", "1p41"), ("2.76", "2p76"), ("3.5", "3p5"), ("7.13", "7p13")]:
    add("fm/02-saw-inharmonic", f"saw-r{rn}",
        f"{AB_NOTE} Saw, ratio {r}, depth 100 %: every harmonic k of the saw sees k x the index "
        f"({1 / float(r):.2f}), so the top end turns to clang while the bottom stays put. Plucks C-3..C-6, "
        f"the depth falling over 1.5 s.",
        ["--wave", "saw", "--ratio", r, "--depth", "100"] + SLOW_STRIKE + AB + PLUCK)

# ---- 03: past 100 %, the pitch lock
for wave, extra, r, lock, why in [
    ("tri", [], "1", "on", "the triangle bends into ever sharper shapes and stays on the note"),
    ("saw", [], "1", "on", "even locked, a saw at 1:1 barely moves: the honest case"),
    ("pulse", ["--pw", "800"], "1", "on", "the square: FM adds the even harmonics it lacks"),
    ("tri", [], "2", "on", "2:1: every sideband sits at an odd harmonic (the carrier +/- 2k), so the "
     "triangle keeps its hollow, odd-only character while its shape changes"),
    ("tri", [], "1", "off", "the raw clamp, what you heard in v1: the average frequency rises (about "
     "+36 % at 250 %), the tone goes sharp and the harmonics drift into a warble"),
    ("saw", [], "1", "off", "the raw clamp on the saw: the v1 crack-then-warble, in slow motion"),
]:
    add("fm/03-deep", f"{wave}-r{r}-lock-{lock}",
        f"{wave.capitalize()}, ratio {r}, C-4 held, depth swept 0 -> 400 % over 8 s, --pitch-lock {lock}: "
        f"{why}. Past 100 % the clamp stalls the oscillator for part of every cycle; the lock divides the "
        f"carrier by the average that makes, so the note stays put.",
        ["--wave", wave] + extra + ["--ratio", r, "--pitch-lock", lock] + sweep("C-4", 400))

# ---- 04: a high FM index the clean way
for c in ["2", "3", "4"]:
    add("fm/04-high-index", f"carrier{c}",
        f"{AB_NOTE} Triangle with carrier ratio {c}: the SID runs at {c} x the note, the modulator at the "
        f"note, so depth 100 % is FM index {c} and the spectrum stays harmonic on the note. The plain "
        f"pass is the carrier alone, {c} x up; the FM pass brings the note's own fundamental back in.",
        ["--wave", "tri", "--carrier", c, "--ratio", "1", "--depth", "100"] + AB + HELD)
for r, rn, idx in [("0.5", "0p5", "2"), ("0.25", "0p25", "4")]:
    add("fm/04-high-index", f"ratio{rn}",
        f"{AB_NOTE} Triangle, ratio {r}: the modulator {('an octave' if r == '0.5' else 'two octaves')} "
        f"below the note, depth 100 % = FM index {idx}; the tone's fundamental drops to the modulator "
        f"(the FM pass sounds lower).",
        ["--wave", "tri", "--ratio", r, "--depth", "100"] + AB + HELD)

# ---- 05: what the floor does past 100 %
for wave, fl, lock, why in [
    ("tri", "clamp", "on", "the frequency stops at 0 Hz for part of every cycle: the oscillator stalls"),
    ("tri", "clamp", "off", "the same clamp unlocked: sharp, and the harmonics drift"),
    ("tri", "reflect", "on", "the frequency folds back up at 0 Hz: smoother than the clamp"),
    ("tri", "reflect", "off", "the same unlocked: sharper still than the clamp"),
    ("tri", "wrap", "on", "16-bit wraparound, what a 6502 add does unchecked: below 0 Hz the register jumps "
     "to the top (3.8 kHz) - screaming blips (the lock does not apply)"),
    ("saw", "wrap", "on", "the wrap on a saw: the one floor that changes a saw at 1:1, because each jump to "
     "the top races the ramp through extra resets"),
]:
    add("fm/05-floor", f"{wave}-{fl}" + ("-raw" if lock == "off" else ""),
        f"{AB_NOTE} {wave.capitalize()}, ratio 1, depth 250 % held, --floor {fl} --pitch-lock {lock}: {why}.",
        ["--wave", wave, "--ratio", "1", "--depth", "250", "--floor", fl, "--pitch-lock", lock] + AB + HELD)

# ---- 06: the carrier's waveform, one inharmonic ratio
for wave, extra, tag, about in [
    ("tri", [], "tri", "the cleanest bell"),
    ("saw", [], "saw", "the brightest clang"),
    ("pulse", ["--pw", "800"], "pulse", "a square: hollow and metallic"),
    ("pulse", ["--pw", "1E0"], "pulse12", "a narrow pulse (12 %): nasal and very bright"),
    ("noise", [], "noise", "FM on the noise: the noise's clock is the accumulator, so the depth moves the "
     "noise's colour, not a pitch"),
    ("ps", [], "ps", "pulse + saw, the 6581's combined waveform: thin, metallic and ~20 dB quieter - the "
     "combined output sits near the bottom of the range, so the envelope's DC thump is louder than the tone"),
]:
    add("fm/06-carriers", f"{tag}-r1p41",
        f"{AB_NOTE} Ratio 1.41 (inharmonic), depth 100 % falling over 1.5 s, plucks C-3..C-6 on {wave}"
        f"{' ' + ' '.join(extra) if extra else ''}: {about}.",
        ["--wave", wave] + extra + ["--ratio", "1.41", "--depth", "100"] + SLOW_STRIKE + AB + PLUCK)

# ---- 07: the chip model, through the filter
for model in ["6581", "8580"]:
    add("fm/07-model", f"saw-r2p76-lp-{model}",
        f"{AB_NOTE} The ratio 2.76 saw pluck through the low-pass (cutoff 400, resonance A) on a {model}: "
        f"the filter is the chip's, so the two models disagree most here.",
        ["--model", model, "--filter", "lp:400:A", "--wave", "saw", "--ratio", "2.76", "--depth", "100"]
        + SLOW_STRIKE + AB + PLUCK)

# ---- 08: reSID's sampling quality, where FM pushes energy past 24 kHz
for q in ["interpolate", "resample"]:
    add("fm/08-quality", f"tri-r3p5-high-{q}",
        f"Triangle, ratio 3.5, depth 300 % (locked) on C-6 and C-7, --quality {q}. 'interpolate' (the "
        f"default) does not band-limit, so FM energy above 24 kHz folds back as inharmonic hash; "
        f"'resample' filters it. Decide whether the hash is a bug or a colour.",
        ["--quality", q, "--wave", "tri", "--ratio", "3.5", "--depth", "300", "--notes", "C-6,C-7",
         "--gate", "1.5", "--tail", "0.5", "--adsr", "00F6"])

# ---- 09: the C64 profile
C64_SOUNDS = [
    ("tri-deep", "Triangle 1:1 at depth 300 % (locked), held C-3..C-6",
     ["--wave", "tri", "--ratio", "1", "--depth", "300", "--notes", "C-3,C-4,C-5,C-6", "--gate", "1.0",
      "--tail", "0.3", "--adsr", "00F6"]),
    ("saw-bell", "Saw at ratio 2.76, depth 100 % falling over 1.5 s, plucks C-3..C-6",
     ["--wave", "saw", "--ratio", "2.76", "--depth", "100"] + SLOW_STRIKE + PLUCK),
]
for sname, sabout, sargs in C64_SOUNDS:
    add("fm/09-c64", f"{sname}-ref", f"{sabout}, the per-sample road: the reference.", sargs)
    for rate, period in [("8000", 123), ("4000", 246)]:
        for screen in ["off", "on"]:
            nyq = 985248 / period / 2
            add("fm/09-c64", f"{sname}-c64-{rate}-screen-{screen}",
                f"{sabout}, under the C64 profile: a CIA interrupt every {period} cycles "
                f"({985248 / period:.0f} Hz), a 256-entry 8-bit sine, an 8-bit depth (and the pitch lock) "
                f"set at 50 Hz, screen {screen}"
                f"{' (bad lines delay some interrupts by 1-2 samples)' if screen == 'on' else ''}. The "
                f"modulator is a staircase of {985248 / period:.0f} steps a second: on the high notes (ratio x "
                f"note approaching {nyq:.0f} Hz) a cycle is only a few steps, so listen there first. The "
                f"depth's 8-bit steps are coarse on the low notes (a zipper as it falls).",
                sargs + ["--c64", rate, "--c64-screen", screen])

# ---- wave-seq: three base sounds, plain and under each table
SOUNDS = [
    ("pad", "a held saw pad, C-4 then G-4 (2.5 s each)",
     ["--wave", "saw", "--notes", "C-4,G-4", "--gate", "2.5", "--tail", "0.8", "--adsr", "00F9"]),
    ("pluck", "pulse plucks C-3..C-6 (pulse width 800 wherever a pulse step sounds)",
     ["--wave", "pulse", "--pw", "800"] + PLUCK),
    ("fmbell", "the ratio 2.76 FM saw pluck from fm/02, C-3..C-6",
     ["--wave", "saw", "--ratio", "2.76", "--depth", "100"] + SLOW_STRIKE + PLUCK),
]
TABLES = [
    ("saw-pulse", ["--wave-seq", "saw,pulse", "--seq-ratio", "2"],
     "saw for the first half of every cycle, pulse for the second: a new single-cycle shape, "
     "locked to the oscillator's phase"),
    ("quarters", ["--wave-seq", "tri,saw,pulse,-", "--seq-ratio", "4"],
     "a cycle in four quarters: triangle, saw, pulse, nothing (- selects no waveform: the output "
     "drops to the bottom of the voice's range, so the gap is a step that is part of the shape)"),
    ("sub-gap", ["--wave-seq", "saw,-", "--seq-ratio", "1"],
     "one whole cycle saw, one whole cycle nothing: the period doubles, an octave down with a hollow, "
     "gated colour"),
    ("combos", ["--wave-seq", "ps,pt,pst,ts", "--seq-ratio", "4"],
     "the four combined waveforms (the 6581's quirkiest outputs) a quarter cycle each - quiet: the "
     "combined outputs sit near the bottom of the range, so the envelope's DC thump is louder than the tone"),
    ("free-440", ["--wave-seq", "tri,saw,pulse,ts", "--seq-hz", "440"],
     "free-running at 440 steps a second, NOT locked to the note: the switching beats against "
     "every pitch differently - inharmonic, rough, moving"),
]
for sname, sabout, sargs in SOUNDS:
    add("wave-seq", f"{sname}-plain", f"The base sound, no wave sequence: {sabout}.", sargs)
    for tname, targs, tabout in TABLES:
        add("wave-seq", f"{sname}-{tname}", f"{sabout}, under the table '{tname}': {tabout}.",
            sargs + targs)


V2 = SETS
SETS = []

# =========================================================== v3: THE GRAPH
# s173: up to four software operators and the SID in one matrix. Grouped by
# where the SID sits; every file is an A/B (--compare: every connection off,
# then on) unless it names its A file, and every A/B is MEASURED before it
# ships (see measure()).
P3 = ["--notes", "C-3,C-4,C-5", "--gate", "0.6", "--tail", "0.9", "--adsr", "0A6A"]
H3 = ["--notes", "C-4,C-5", "--gate", "1.4", "--tail", "0.4", "--adsr", "00F6"]
G_AB = "Every note twice: first with every connection off, then as set."


def g(folder, name, about, args, vs=None):
    SETS.append((folder, name, about, args if vs else args + ["--compare"], vs))


A = "graph/a-sid-last"
g(A, "stack", f"{G_AB} The SID heard (triangle); in front of it a two-operator stack, op2 (x3) into op1 (x1) "
  "at index 2, and op1 into the SID's register at 100 %. The modulator is no longer a sine but the depth into "
  "the chip is still bounded.",
  ["--wave", "tri", "--op1", "sine ratio=1", "--op2", "sine ratio=3", "--mod", "op2>op1:2, op1>sid:100"] + H3)
g(A, "stack-strike", f"{G_AB} A triangle pluck: op2 (x7, a 0.3 s strike) into op1 (x2.76, a 0.6 s strike) into "
  "the SID at 100 %: the attack clangs, the tail is the plain triangle. (On a saw this same patch measured under "
  "2 dB: a saw hides FM into the register.)",
  ["--wave", "tri", "--op1", "sine ratio=2.76 env=0,600,0,200", "--op2", "sine ratio=7 env=0,300,0,100",
   "--mod", "op2>op1:3, op1>sid:100"] + P3)
g(A, "feedback", f"{G_AB} The SID heard (triangle); op1 with feedback 1.2 (its sine bends toward a saw) into the "
  "SID at 100 %.",
  ["--wave", "tri", "--op1", "sine ratio=1", "--mod", "op1>op1:1.2, op1>sid:100"] + H3)
g(A, "branch", f"{G_AB} The SID heard (saw); two modulators summed into its register, x1.41 and x3.5 at 70 % "
  "each: two families of inharmonic sidebands at once.",
  ["--wave", "saw", "--op1", "sine ratio=1.41", "--op2", "sine ratio=3.5", "--mod", "op1>sid:70, op2>sid:70"] + H3)

B = "graph/b-sid-first"
g(B, "saw-into-sine", f"{G_AB} The SID (saw pluck) is NOT heard: its audio phase-modulates a sine carrier, op1, "
  "at index 2.5. The SID's own envelope is now the FM envelope: bright at the attack, sine in the tail. "
  "A is the bare sine.",
  ["--wave", "saw", "--op1", "sine ratio=1", "--mod", "sid>op1:2.5", "--out", "op1:1"] + P3)
g(B, "pulse-into-sine", f"{G_AB} A narrow SID pulse (pw 400) modulates a sine an octave up (op1 x2) at index 3: "
  "the pulse's many harmonics turn into sidebands of the sine.",
  ["--wave", "pulse", "--pw", "400", "--op1", "sine ratio=2", "--mod", "sid>op1:3", "--out", "op1:1"] + H3)
g(B, "noise-into-sine", f"{G_AB} The SID's noise modulates a sine at index 1.5: a pitched tone with a noisy, "
  "breathy halo.",
  ["--wave", "noise", "--op1", "sine ratio=1", "--mod", "sid>op1:1.5", "--out", "op1:1"] + H3)
g(B, "resonant-filter-into-sine", f"{G_AB} The SID saw through its own resonant low-pass (cutoff 300, res F) "
  "modulates a sine at index 4: the chip's filter shapes the modulator, a colour no FM synth has.",
  ["--wave", "saw", "--filter", "lp:300:F", "--op1", "sine ratio=1", "--mod", "sid>op1:4", "--out", "op1:1"] + H3)
g(B, "saw-into-tri-plus-sid", f"{G_AB} The SID saw pluck modulates a triangle operator an octave up at index 2, "
  "and both are heard: the chip and the digital carrier together.",
  ["--wave", "saw", "--op1", "tri ratio=2", "--mod", "sid>op1:2", "--out", "op1:1, sid:0.5", "--gain", "4"] + P3)

C = "graph/c-sid-middle"
g(C, "fm-in-fm-out", f"{G_AB} op2 (x2) into the SID's register at 80 %, and the SID's audio into a sine, op1, at "
  "index 2.5; only op1 is heard. The chip sits in the middle of the chain.",
  ["--wave", "tri", "--op2", "sine ratio=2", "--op1", "sine ratio=1", "--mod", "op2>sid:80, sid>op1:2.5",
   "--out", "op1:1"] + H3)
g(C, "inharmonic-middle", f"{G_AB} op2 (x2.76, a 0.8 s strike) into the SID saw at 100 %, the SID into a sine at "
  "index 2; both heard.",
  ["--wave", "saw", "--op2", "sine ratio=2.76 env=0,800,0,200", "--op1", "sine ratio=1",
   "--mod", "op2>sid:100, sid>op1:2", "--out", "op1:0.7, sid:0.5"] + P3)

D = "graph/d-bend"
g(D, "harmonic-bend", f"{G_AB} The SID saw's OUTPUT bent after the chip by op1 (x1) at index 2: the SID's own "
  "sound, phase-modulated with no 0 Hz floor.",
  ["--wave", "saw", "--op1", "sine ratio=1", "--mod", "op1>bend:2"] + H3)
g(D, "metal-bend", f"{G_AB} A saw pluck bent by op1 at x2.76 (a 0.8 s strike) at index 3: the chip's saw turned "
  "to metal.",
  ["--wave", "saw", "--op1", "sine ratio=2.76 env=0,800,10,200", "--mod", "op1>bend:3"] + P3)
g(D, "through-zero", f"{G_AB} A SID pulse bent by a sub-octave sine (op1 x0.5) at index 8: deep enough that the "
  "read head runs BACKWARDS for part of each cycle - through-zero FM on the chip's own output.",
  ["--wave", "pulse", "--op1", "sine ratio=0.5", "--mod", "op1>bend:8"] + H3)
g(D, "stack-bend", f"{G_AB} A two-operator stack, op2 (x4) into op1 (x1) at index 2, bending the SID triangle at "
  "index 3.",
  ["--wave", "tri", "--op2", "sine ratio=4", "--op1", "sine ratio=1", "--mod", "op2>op1:2, op1>bend:3"] + H3)
g(D, "filter-then-bend", f"{G_AB} The SID saw through a resonant low-pass (cutoff 400, res C), then bent by op1 "
  "(x1.5) at index 4: the resonant peak itself gets frequency-modulated.",
  ["--wave", "saw", "--filter", "lp:400:C", "--op1", "sine ratio=1.5", "--mod", "op1>bend:4"] + H3)

E = "graph/e-feedback"
g(E, "sid-self", f"{G_AB} The SID's audio into its own frequency register at 60 %, one sample late: the chip "
  "modulates itself.",
  ["--wave", "saw", "--mod", "sid>sid:60"] + H3)
g(E, "sid-self-filtered", f"{G_AB} The same loop at 120 % through the 6581's resonant low-pass (cutoff 300, "
  "res E): the filter sits inside the feedback.",
  ["--wave", "pulse", "--filter", "lp:300:E", "--mod", "sid>sid:120", "--gain", "3"] + H3)
g(E, "op-feedback", f"{G_AB} A software sine heard alone with feedback 1.5: the sine leans into a saw. "
  "A is the plain sine.",
  ["--op1", "sine ratio=1", "--mod", "op1>op1:1.5", "--out", "op1:1"] + H3)
g(E, "op-feedback-noise", f"{G_AB} The same sine with feedback 3: past the saw, into noise.",
  ["--op1", "sine ratio=1", "--mod", "op1>op1:3", "--out", "op1:1"] + H3)
g(E, "sid-op-loop", f"{G_AB} A loop through the chip: the SID's audio into op1 at index 2, op1 into the SID's "
  "register at 80 %; both heard.",
  ["--wave", "saw", "--op1", "sine ratio=1", "--mod", "sid>op1:2, op1>sid:80", "--out", "sid:1, op1:0.5"] + H3)

F = "graph/f-digital"
STACK4 = ["--op4", "sine ratio=7 env=0,200,0,100", "--op3", "sine ratio=3 env=0,600,20,200",
          "--op2", "sine ratio=1 env=0,1200,30,300"]
g(F, "four-op-stack", f"{G_AB} Pure software, the reference for digital FM: op4 (x7) > op3 (x3) > op2 (x1) > "
  "op1, each with its own falling envelope; the SID plays but is not heard.",
  STACK4 + ["--op1", "sine ratio=1", "--mod", "op4>op3:1.5, op3>op2:2, op2>op1:2.5", "--out", "op1:1"] + P3)
g(F, "four-op-sid-last", f"{G_AB} The same stack with the SID triangle as the last operator: op2 into its "
  "register at 100 %. Compare with four-op-stack: the chip's floor tames the stack.",
  ["--wave", "tri"] + STACK4 + ["--mod", "op4>op3:1.5, op3>op2:2, op2>sid:100"] + P3)
g(F, "two-carriers", f"{G_AB} Two carriers heard: a software sine, op1, modulated by op2 (x3) at index 2.5, and "
  "the SID saw modulated by op3 (x1.41) at 80 %.",
  ["--wave", "saw", "--op1", "sine ratio=1", "--op2", "sine ratio=3", "--op3", "sine ratio=1.41",
   "--mod", "op2>op1:2.5, op3>sid:80", "--out", "op1:0.7, sid:0.7"] + H3)
g(F, "sid-as-one-of-four", f"{G_AB} The SID as one operator of four: op3 (x2) > op2 (x1) > the SID's register at "
  "80 % > its audio into op1 at index 2. Heard: op1 and, quieter, the SID.",
  ["--wave", "pulse", "--op3", "sine ratio=2", "--op2", "sine ratio=1", "--op1", "sine ratio=1",
   "--mod", "op3>op2:2, op2>sid:80, sid>op1:2", "--out", "op1:1, sid:0.4", "--gain", "4"] + H3)
g(F, "bell-feedback-bend", f"{G_AB} A bell: op2 (x3.5, feedback 0.8, a 0.9 s strike) modulates a sine carrier at "
  "index 3 AND bends the SID triangle at index 1.5; both heard.",
  ["--wave", "tri", "--op2", "sine ratio=3.5 env=0,900,0,300", "--op1", "sine ratio=1",
   "--mod", "op2>op2:0.8, op2>op1:3, op2>bend:1.5", "--out", "op1:0.7, sid:0.7"] + P3)

O = "graph/g-oversample"
HARSH = ["--op2", "sine ratio=3.5", "--op1", "sine ratio=1", "--mod", "op2>op1:14, op1>op1:1", "--out", "op1:1",
         "--notes", "C-6,C-7", "--gate", "1.4", "--tail", "0.4", "--adsr", "00F6", "--gain", "6"]
g(O, "harsh-1x", "A deliberately harsh software stack (op2 x3.5 into op1 at index 14, op1 feedback 1) on C-6 "
  "and C-7, at 48 kHz: the sidebands above 24 kHz fold back down. (At index 8 an octave lower, 1x and 2x "
  "measured under 2 dB apart: the aliasing only matters this high and this deep.)", HARSH, vs="self")
g(O, "harsh-2x", "The same at --oversample 2: computed at 96 kHz and filtered down. Compare with harsh-1x: what "
  "disappears is the aliasing.", HARSH + ["--oversample", "2"], vs="harsh-1x")
V3 = SETS
SETS = []

# ============================================================= v4: THE BASS
# s173, m64: "it is often a VERY specific value that shapes a sound" and "I
# like to create bass sounds, notes below C-4". The six graph positions on
# C-2/C-3, each as an A/B and as a SWEEP of the value that matters most for
# it (a -steps.txt beside each sweep holds every step's own command). A
# sweep is measured first step against last.
BP = ["--notes", "C-2,C-3", "--gate", "0.5", "--tail", "0.7", "--adsr", "0A6A"]
BH = ["--notes", "C-2,C-3", "--gate", "1.0", "--tail", "0.3", "--adsr", "00F6"]
SWP = ["--notes", "C-3", "--gate", "0.6", "--tail", "0.3", "--adsr", "0A6A"]
SWH = ["--notes", "C-3", "--gate", "1.2", "--tail", "0.2", "--adsr", "00F6"]
B_AB = "C-2 then C-3, each twice: first with every connection off, then as set."


def sweep_entry(folder, name, about, args):
    SETS.append((folder, name, about, args, "sweep"))


PA = ["--wave", "tri", "--op1", "sine ratio=1", "--op2", "sine ratio=2 env=0,400,0,100",
      "--mod", "op2>op1:1.5, op1>sid:100"]
g("bass/a-sid-last", "pluck", f"{B_AB} The SID triangle heard; op2 (x2, a 0.4 s strike) into op1 (x1) into the "
  "SID's register at 100 %. (A narrow pulse here measured about 3 dB: a bright carrier hides FM into the "
  "register, as the saw does.)", PA + BP)
sweep_entry("bass/a-sid-last", "sweep-depth", "The same patch on C-3, op1>sid swept 0 -> 200 % in 9 steps: the depth "
            "into the chip, from the plain triangle past the floor (the pitch lock holds the note).",
            PA + SWP + ["--sweep", "op1>sid=0..200:9"])
sweep_entry("bass/a-sid-last", "sweep-ratio-fine", "The same patch held on C-3, op1's ratio swept 0.97 -> 1.03 in 7 "
            "steps: a hair off 1:1 the carrier and modulator drift against each other, and the timbre moves; "
            "listen for which step you like.", PA + SWH + ["--sweep", "op1.ratio=0.97..1.03:7"])

PB = ["--wave", "saw", "--op1", "sine", "--mod", "sid>op1:3", "--out", "op1:1"]
g("bass/b-sid-first", "pluck", f"{B_AB} The SID saw (not heard) phase-modulates a sine at index 3: the SID's "
  "envelope is the FM envelope - a growl that decays into a sine sub.", PB + BP)
sweep_entry("bass/b-sid-first", "sweep-index", "The same on C-3, sid>op1 swept 0.5 -> 6 in 12 steps: from a sine sub "
            "with a hint of edge to full grind.", PB + SWP + ["--sweep", "sid>op1=0.5..6:12"])

PC = ["--wave", "tri", "--op2", "sine ratio=2", "--op1", "sine", "--mod", "op2>sid:80, sid>op1:2.5",
      "--out", "op1:1, sid:0.4"]
g("bass/c-sid-middle", "held", f"{B_AB} op2 (x2) into the SID triangle at 80 %, the SID into a sine at index 2.5; "
  "the sine heard, the SID quieter.", PC + BH)
sweep_entry("bass/c-sid-middle", "sweep-ratio", "The same on C-3, op2's ratio swept 0.5 -> 4 in 8 steps (0.5 steps: "
            "whole and half ratios).", PC + SWH + ["--sweep", "op2.ratio=0.5..4:8"])

PD = ["--wave", "saw", "--op1", "sine ratio=1", "--mod", "op1>bend:3"]
g("bass/d-bend", "held", f"{B_AB} The SID saw's own output bent by op1 (x1) at index 3, after the chip.", PD + BH)
sweep_entry("bass/d-bend", "sweep-index", "The same on C-3, op1>bend swept 0 -> 10 in 11 steps: from the plain saw "
            "through to a read head that runs backwards (index above 1 at ratio 1 already passes through zero).",
            PD + SWH + ["--sweep", "op1>bend=0..10:11"])
sweep_entry("bass/d-bend", "sweep-ratio-fine", "The bend around ratio 0.5 (a sub-octave growl) on C-3, the ratio "
            "swept 0.45 -> 0.55 in 11 steps: exactly 0.5 (step 6) is steady; a hair off it starts to roll, further "
            "off it turns inharmonic. (0.48 -> 0.52 measured under 1 dB end to end: the roll is motion over "
            "time, which a band average cannot see - listen for it.)",
            ["--wave", "saw", "--op1", "sine ratio=0.5", "--mod", "op1>bend:3"] + SWH
            + ["--sweep", "op1.ratio=0.45..0.55:11"])

PE = ["--wave", "pulse", "--pw", "800", "--filter", "lp:200:C", "--mod", "sid>sid:80", "--gain", "4"]
g("bass/e-feedback", "held", f"{B_AB} A SID square through its resonant low-pass (cutoff 200, res C), its audio "
  "fed back into its own register at 80 %.", PE + BH)
sweep_entry("bass/e-feedback", "sweep-amount", "The same on C-3, sid>sid swept 0 -> 200 % in 9 steps.",
            PE + SWH + ["--sweep", "sid>sid=0..200:9"])
sweep_entry("bass/e-feedback", "sweep-cutoff", "The loop at 80 % on C-3, the filter's cutoff swept 064 -> 2BC (hex; "
            "100 -> 700) in 7 steps: the filter sits INSIDE the feedback, so its cutoff reshapes the FM itself.",
            PE + SWH + ["--sweep", "cutoff=100..700:7"])

PF = ["--wave", "tri", "--op1", "sine", "--op2", "sine ratio=1 env=0,900,10,200", "--op3", "sine ratio=0.5",
      "--mod", "op2>op1:4, op3>sid:60", "--out", "op1:1, sid:0.5"]
g("bass/f-digital", "pluck", f"{B_AB} Two carriers: a sine (op1) struck by op2 at index 4 (a 0.9 s strike), and "
  "the SID triangle modulated by a sub-octave op3 at 60 %.", PF + BP)
sweep_entry("bass/f-digital", "sweep-strike", "The same on C-3, the strike op2>op1 swept 0 -> 8 in 9 steps.",
            PF + SWP + ["--sweep", "op2>op1=0..8:9"])
V4 = SETS


# ------------------------------------------------------------- the measure
def _fft(x):
    n = len(x)
    a = [complex(v) for v in x]
    j = 0
    for i in range(1, n):
        bit = n >> 1
        while j & bit:
            j ^= bit
            bit >>= 1
        j ^= bit
        if i < j:
            a[i], a[j] = a[j], a[i]
    size = 2
    import cmath
    while size <= n:
        w = cmath.exp(-2j * cmath.pi / size)
        for start in range(0, n, size):
            wk = 1
            for k in range(size // 2):
                u = a[start + k]
                v = a[start + k + size // 2] * wk
                a[start + k] = u + v
                a[start + k + size // 2] = u - v
                wk *= w
        size <<= 1
    return a


def _bands(x, rate):
    import math
    n = 1
    while n * 2 <= len(x) and n * 2 <= 16384:
        n *= 2
    seg = [x[i] * (0.5 - 0.5 * math.cos(2 * math.pi * i / n)) for i in range(n)]
    sp = _fft(seg)
    pw = [abs(c) ** 2 for c in sp[: n // 2]]
    out = []
    f = 25.0
    while f < 16000:
        lo, hi = f / 2 ** (1 / 6), f * 2 ** (1 / 6)
        a, b = int(lo * n / rate), max(int(hi * n / rate), int(lo * n / rate) + 1)
        out.append(sum(pw[a:b]) + 1e-12)
        f *= 2 ** (1 / 3)
    return out


def _read(path):
    import wave
    import array
    w = wave.open(path)
    rate, ch = w.getframerate(), w.getnchannels()
    a = array.array("h")
    a.frombytes(w.readframes(w.getnframes()))
    return [v / 32768.0 for v in a[::ch]], rate


def _arg(args, flag, default):
    return float(args[args.index(flag) + 1]) if flag in args else default


def measure_sweep(path, args):
    """A sweep: its first step against its last, the same way (the step
    times come from the -steps.txt the command wrote)."""
    import math
    import re
    x, rate = _read(path)
    stem = path[:-4] if path.endswith(".wav") else path
    times = [float(m) for m in re.findall(r"^step\s+\d+\s+at\s+([0-9.]+) s", open(stem + "-steps.txt").read(), re.M)]
    gate = _arg(args, "--gate", 1.0)
    span = int(min(gate, 1.0) * rate)
    a0, b0 = int(times[0] * rate), int(times[-1] * rate)
    ba, bb = _bands(x[a0:a0 + span], rate), _bands(x[b0:b0 + span], rate)
    top = max(max(ba), max(bb))
    diffs = [min(30.0, abs(10 * math.log10(q / p))) for p, q in zip(ba, bb) if max(p, q) > top * 1e-5]
    return sum(diffs) / max(len(diffs), 1)


def _motion(x, rate):
    """How much the sound MOVES: the mean, over bands within 50 dB of the
    loudest, of each band's level swing over time (std of dB in 43 ms
    windows). A steady tone is near 0; a rolling, beating one is not."""
    import math
    win, hop = 2048, 1024
    frames = []
    for st in range(0, len(x) - win, hop):
        frames.append(_bands(x[st:st + win], rate))
    if len(frames) < 3:
        return 0.0
    nb = len(frames[0])
    top = max(max(f) for f in frames)
    out = []
    for b in range(nb):
        vals = [10 * math.log10(f[b]) for f in frames]
        if max(f[b] for f in frames) < top * 1e-5:
            continue
        m = sum(vals) / len(vals)
        out.append(math.sqrt(sum((v - m) ** 2 for v in vals) / len(vals)))
    return sum(out) / max(len(out), 1)


def measure_motion(path, args):
    """A fine sweep: how much each step moves (the held part of each). It is
    audible when the steadiest step moves at most 2/3 as much as the most
    restless (returned as that ratio, max/min)."""
    import re
    x, rate = _read(path)
    stem = path[:-4] if path.endswith(".wav") else path
    times = [float(m) for m in re.findall(r"^step\s+\d+\s+at\s+([0-9.]+) s", open(stem + "-steps.txt").read(), re.M)]
    span = int(min(_arg(args, "--gate", 1.0), 1.2) * rate)
    ms = [_motion(x[int(t * rate) + span // 6:int(t * rate) + span], rate) for t in times]
    return max(ms) / max(min(ms), 1e-3), ms


def measure(path, args, vs_path=None):
    """dB of change between the A and the B of the first note: the mean, over
    third-octave bands within 50 dB of the loudest, of |B - A| in dB (capped
    at 30 a band), taken over the held part (at most 1 s) of each."""
    import math
    x, rate = _read(path)
    gate = _arg(args, "--gate", 1.0)
    span = int(min(gate, 1.0) * rate)
    if vs_path is None:
        seg = int((gate + _arg(args, "--tail", 1.0)) * rate)
        a, b = x[:span], x[seg:seg + span]
    else:
        y, _ = _read(vs_path)
        a, b = y[:span], x[:span]
    ba, bb = _bands(a, rate), _bands(b, rate)
    top = max(max(ba), max(bb))
    # capped at 30 dB a band: a bare sine against a full spectrum is "very
    # different", not "60 dB"
    diffs = [min(30.0, abs(10 * math.log10(q / p))) for p, q in zip(ba, bb) if max(p, q) > top * 1e-5]
    return sum(diffs) / max(len(diffs), 1)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--set", default="v4", choices=["v2", "v3", "v4"])
    ap.add_argument("--out", default=None)
    ap.add_argument("--bin", default="zig-out/bin/duet")
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--only", default="")
    a = ap.parse_args()
    if a.out is None:
        a.out = "wav-renders/" + a.set
    sets = [(f, n, ab, ar, None) for f, n, ab, ar in V2] if a.set == "v2" else (V3 if a.set == "v3" else V4)
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    os.chdir(root)
    if not os.path.exists(a.bin):
        sys.exit(f"fm-listen: {a.bin} not found - run `zig build` first")
    bin_cmd = a.bin if os.path.isabs(a.bin) or a.bin.startswith(".") else "./" + a.bin

    todo = [s for s in sets if a.only in f"{s[0]}/{s[1]}"]
    if not todo:
        sys.exit(f"fm-listen: nothing matches --only {a.only!r}")
    folders = sorted({s[0] for s in todo})
    for f in folders:
        os.makedirs(os.path.join(a.out, f), exist_ok=True)

    def cmd_of(folder, name, args):
        return [bin_cmd, "--fm-render", os.path.join(a.out, folder, name + ".wav")] + args

    def run(item):
        folder, name, _, args, _vs = item
        p = subprocess.run(cmd_of(folder, name, args), capture_output=True, text=True)
        return item, p.returncode, p.stderr

    results = {}
    with ThreadPoolExecutor(max_workers=max(a.jobs, 1)) as ex:
        for item, rc, err in ex.map(run, todo):
            results[(item[0], item[1])] = (rc, err)
            mark = "ok " if rc == 0 else "FAIL"
            clip = "  CLIPPED" if "CLIPPED" in err else ""
            print(f"{mark} {item[0]}/{item[1]}.wav{clip}")
            if rc != 0:
                print(err)

    # THE MEASURE (s173): an effect nobody can hear is not shipped as one
    measured = {}
    motion = {}
    for item in todo:
        folder, name, _, args, vs = item
        if results.get((folder, name), (1, ""))[0] != 0:
            continue
        if vs == "sweep" and "fine" in name:
            d, ms = measure_motion(os.path.join(a.out, folder, name + ".wav"), args)
            motion[(folder, name)] = ms
        elif vs == "sweep":
            d = measure_sweep(os.path.join(a.out, folder, name + ".wav"), args)
        else:
            if "--compare" not in args and vs in (None, "self"):
                continue
            vs_path = None if vs in (None, "self") else os.path.join(a.out, folder, vs + ".wav")
            if vs_path and not os.path.exists(vs_path):
                continue
            d = measure(os.path.join(a.out, folder, name + ".wav"), args, vs_path)
        measured[(folder, name)] = d
        if (folder, name) in motion:
            ms = motion[(folder, name)]
            flag = "  SUBTLE" if d < 1.5 else ""
            print(f"     motion x{d:.1f}  {folder}/{name}.wav  steadiest: step {ms.index(min(ms)) + 1}{flag}")
        else:
            flag = "  SUBTLE" if d < 3.0 else ""
            print(f"     {d:5.1f} dB  {folder}/{name}.wav{flag}")

    for f in folders:
        lines = [f"DUST FM - {f}", "",
                 "Each entry: the file, what it is and what to listen for, and the exact command that",
                 "made it. Run a command from the repo root; edit any value and run it again.",
                 "Notes are IT names (C-5 = middle C). `--fm-render --help` lists every option.", ""]
        for folder, name, about, args, vs in sets:
            if folder != f or (folder, name) not in results:
                continue
            lines.append(f"{name}.wav")
            lines.append("  " + about)
            if vs == "sweep":
                lines.append(f"  every step's value and its own command: {name}-steps.txt")
            if (folder, name) in motion:
                ms = motion[(folder, name)]
                lines.append("  measured MOTION per step (dB of level swing over time, 0 = steady): "
                             + " ".join(f"{m:.1f}" for m in ms)
                             + f" - the steadiest is step {ms.index(min(ms)) + 1}")
            elif (folder, name) in measured:
                what = ("its first step (last step against first)" if vs == "sweep"
                        else "its A" if vs in (None, "self") else vs + ".wav")
                lines.append(f"  measured: B differs from {what} by {measured[(folder, name)]:.1f} dB "
                             "(mean over third-octave bands, first note)")
            lines.append("  " + " ".join(shlex.quote(x) for x in cmd_of(folder, name, args)))
            lines.append("")
        with open(os.path.join(a.out, f, "RECIPES.txt"), "w") as fh:
            fh.write("\n".join(lines))

    bad = [k for k, (rc, _) in results.items() if rc != 0]
    clipped = [k for k, (_, err) in results.items() if "CLIPPED" in err]
    subtle = [k for k, d in measured.items() if d < (1.5 if k in motion else 3.0)]
    if subtle:
        print("fm-listen: SUBTLE (under 3 dB): " + ", ".join(f"{f}/{n}" for f, n in subtle))
    print(f"\nfm-listen: {len(results) - len(bad)}/{len(results)} rendered into {a.out}/"
          f" ({len(folders)} folders, a RECIPES.txt in each)")
    if clipped:
        print("fm-listen: clipped: " + ", ".join(f"{f}/{n}" for f, n in clipped))
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
