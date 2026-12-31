#!/usr/bin/env python3
"""Writes COMPATIBILITY.md out of what the two comparisons print.

    sh tools/it-conform.sh > it.txt
    python3 tools/swm-sidmaker.py <folder of SID-Wizard 1.97> > swm.txt
    python3 tools/compat.py it.txt swm.txt [YYYY-MM-DD]

What they need is in COMPATIBILITY.md, under "Run it yourself". The numbers in FILES are put in by
hand, with their version. A test without a line
in TESTS, or a difference without a reason in WHY, stops the script: nothing is left out in
silence.
"""
import collections
import datetime
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Opened and saved again: files, and how many came back the same
FILES = dict(version="1.0.0-beta.3.1", modules=100, modules_same=99, instruments=324, instruments_same=324, it=234, it_same=234)

# Why a module of SID-Wizard's differs
WHY_SW = {
    "newwave.swt": "It plays an instrument `3E` that is not in the module. SID-Wizard reads what happens to be in memory there",
}

TESTS = {
    "Autovibrato-Reset": "A portamento does not start the sample's own vibrato again",
    "Bidi-Loops": "A ping-pong loop is one sample shorter, as in Impulse Tracker's software mixer",
    "BidiPrecision": "The length of a ping-pong loop is exact to the sample",
    "Carry0Vol": "An envelope is carried on from a note at volume 0",
    "CarryCompatGxxPortaWithIns": "Envelope carry, compatible `Gxx` and an instrument number at once",
    "CarryNNA": "Envelope carry together with new note actions",
    "DNA-NoInstr": "The duplicate note check, on a note without an instrument number",
    "DoubleSlide": "Two slides on one row: which one remembers which value",
    "DoubleSlideCompatGxx": "The same with compatible `Gxx`",
    "EnvLoopEscape": "A note-off leaves the loop of an envelope",
    "EnvLoops": "Every combination of sustain loop and loop in an envelope",
    "EnvOffLength": "An envelope that is switched off does not change how long the note is",
    "EnvReset": "When a lone instrument number starts the envelopes again",
    "Fade-Porta": "A portamento picks up a note that is fading out",
    "FilterEnvReset": "The filter envelope starts again with the note",
    "FilterPortaSmpChange": "The filter, when a portamento changes the sample",
    "FilterPortaSmpChange-InsMode": "The filter, when a portamento changes the sample, in instrument mode",
    "FilterResetPatDelay": "The filter starts again under a pattern delay",
    "FineVolColSlide": "Fine slides in the volume column run once a row, also under a pattern delay",
    "GlobalVolFirstTick": "`Vxx` counts from the first tick of its row",
    "GlobalVolume-Macro": "MIDI macros that send the global and the channel volume",
    "InitialNoteMemory": "What a lone instrument number plays before the first note",
    "InitialNoteMemoryInstrMode": "The same in instrument mode",
    "InstrAfterMultisamplePorta": "An instrument number after a portamento from one sample of an instrument to another",
    "InstrumentNumberChange": "A lone instrument number while a note plays",
    "JxxTicks": "Which tick of an arpeggio plays which note",
    "LinearSlides": "Slides move the frequency, not the period, so fine slides meet",
    "LoopBreak": "`Cxx` and `Bxx` on the last row of a pattern loop",
    "LoopStartAfterPatternEnd": "The start of a pattern loop is remembered past the end of the pattern",
    "LxxWith0Portamento-Amiga": "`Lxx` before any `Gxx`, with Amiga slides",
    "LxxWith0Portamento-Linear": "The same with linear slides",
    "MacroExtendedParam": "The macro letter `z` in a fixed MIDI macro",
    "MultiZxx": "Several MIDI messages in one macro",
    "NoMap": "Notes that an instrument maps to no sample",
    "NoMapEffects": "A row with such a note is ignored whole, jumps and tempo included",
    "NoSlide": "A slide without a value and without a memory does nothing",
    "NoteFade": "The note fade in instrument mode",
    "NoteFade-InsMode": "A note fade does not start the envelope again",
    "NoteFade-SmpMode": "In sample mode a note fade does nothing",
    "NoteOffInstr": "A note-off beside an instrument number",
    "Off-Porta": "A portamento picks up a note after its note-off",
    "Off-Porta-CompatGxx": "The same with compatible `Gxx`",
    "OffsetWithInstr": "`Oxx` beside a lone instrument number",
    "PanReset": "Only a note takes the panning back",
    "PanResetInstr": "The same with the panning of an instrument",
    "PanbrelloHold": "The panning of a panbrello stays on the rows after it",
    "PatternDelay-NoteDelay": "A delayed note under a pattern delay plays again on each repeat, and `SD0` is `SD1`",
    "PatternDelays": "`S6x` adds up, of several `SEx` only the first counts",
    "PatternDelaysRetrig": "Both kinds of pattern delay together: every repeat has a first tick",
    "PitchPanReset": "Panning by pitch stays after a note-off and gives way to a panning command",
    "PortaCutCompat": "Compatible `Gxx` with no note playing",
    "PortaInsNum": "An instrument number beside a portamento",
    "PortaInsNumCompat": "The same with compatible `Gxx`",
    "PortaJustStoppedNote": "A portamento to a note that has just stopped",
    "PortaReset": "When a portamento forgets its target",
    "PortaResetAfterRetrigger": "The target of a portamento after a retrigger",
    "PortaSample": "A portamento with the number of another sample changes the sample",
    "PortaSampleCompat": "The same with compatible `Gxx`",
    "PortaSmpSwap": "A portamento that swaps the sample in the middle of the note",
    "RandomPan": "Random panning is not lost to the instrument's panning or its envelope",
    "RandomWaveform": "The random waveform of the panbrello holds its value for a while",
    "ResetEnvNoteOffOldFx": "Envelopes after a note-off, with Old Effects on",
    "ResetEnvNoteOffOldFx2": "The second half of the same rule",
    "S7B_StillAppliesFilter": "A filter envelope that `S7B` stops at once still filters",
    "SCx-Reset": "A lone instrument number after `SCx` sets the pitch back",
    "SampleNumberChange": "Another sample number while a note plays",
    "SampleSustainAfterPorta": "The sustain loop of a sample after a portamento",
    "SampleSustainAfterPortaCompatGxx": "The same with compatible `Gxx`",
    "SampleSustainAfterPortaInstrMode": "The same in instrument mode",
    "SlideDelay": "A slide beside a tick delay",
    "SmpInsPanSurround": "The panning of a sample or an instrument switches surround off",
    "StoppedInstrSwap": "Another instrument on a note that has stopped",
    "SusAfterLoop": "A sustain loop that lies behind the sample's own loop",
    "SwapNNA": "Another instrument, and what its new note action does with the old note",
    "VibratoDouble": "Vibrato in the volume column and in the effect column add up",
    "VibratoSweep0": "The sample's own vibrato with a sweep of 0",
    "VolColMemory": "The slides `a` to `d` of the volume column share one memory",
    "VolColNoSlideMemoryPropagation": "That memory does not reach the other slides",
    "Volume-Macro-Letters": "The letters for the volume in a MIDI macro",
    "ZxxSecrets": "Undocumented corners of the MIDI macros",
    "allvalues": "Every field of the file at its highest value",
    "cut-carry": "`SCx` and envelope carry",
    "dct_smp_note_test": "What the duplicate check compares: the instrument, and the note of the pattern",
    "empty_sample_offset": "`Oxx` on a note that is mapped to an empty sample",
    "emptyslot": "Notes that are mapped to empty samples do nothing",
    "env-flt-max": "A filter envelope at its highest value switches nothing on or off",
    "envelope-ticks1": "On which tick an envelope moves",
    "envelope-ticks2": "The same, a second case",
    "envoff": "An instrument number beside a note-off",
    "extreme-filter-test-1": "The filter at its extremes",
    "extreme-filter-test-2": "The same, a second case",
    "exx-low": "`Exx` at the lowest frequencies",
    "filter-7F": "A cutoff of `7F` still filters",
    "filter-nna": "The filter of a note that goes on in the background",
    "filter-reset": "When the filter is set back",
    "filter-reset-carry": "The same with envelope carry",
    "filter-reset-envelope": "The same with a filter envelope",
    "flt-env-carry": "Carry of a filter envelope",
    "fltmacro": "The MIDI macros for the filter",
    "freqreset-noins": "A new frequency without an instrument number",
    "glissando": "`S1x`: a portamento in semitones",
    "globalvol-invalid": "`V81` to `VFF` change nothing",
    "gm-trippy01": "A whole song, full of tremor and pattern loops",
    "gxsmp": "A portamento across a change of the sample",
    "gxsmp2": "The same, a second case",
    "gxxtest": "A portamento and another sample",
    "gxxtest2temp": "The same, a second case",
    "ins-flt-porta-reset": "The filter of an instrument under a portamento",
    "ins-oc": "Instrument numbers and note maps in every combination, 1 of 4",
    "ins-ox": "2 of 4",
    "ins-xc": "3 of 4",
    "ins-xx": "4 of 4",
    "last": "A whole song, \"The Last Morning\"",
    "macro-lastnote": "The macro letter `n` sends the last note that was played",
    "midipoop": "A tenth of a second of MIDI macros",
    "multisample": "An instrument with a sample for each range of notes",
    "noteoff2": "A note-off and an envelope",
    "noteoff3": "The same, another case",
    "porta-offset": "A portamento in the volume column beside `Oxx`",
    "retrig": "`Qxy` and the envelopes of an instrument",
    "retrig-short": "A note that ends before its first retrigger is not played again",
    "s77": "`S77`, `S79` and `S7B` pause an envelope, they do not switch it off",
    "s7xinsnum": "`S7x` beside an instrument number",
    "sbx-priority": "`Bxx` and a pattern loop on the same row: the loop wins",
    "scx": "`SCx` beside an instrument number",
    "smallest": "The smallest `.it` that plays",
    "surround-pan": "A surround channel is not moved by random panning, panbrello or envelopes",
    "swaptest": "Swapping samples",
    "swing1": "Random volume does not make a silent note heard",
    "swing2": "The same for the whole song",
    "swing3": "What random volume changes",
    "swing4": "The same, a second case",
    "swing5": "The same, a third case",
    "test-notes1c": "Schism Tracker's own test of notes, from 2010",
    "tickdelay": "A note delay and a tick delay",
    "tremolo": "The waveforms of the tremolo",
    "vibrato": "The waveforms of the vibrato",
    "vibrato-oldfx": "The waveforms of the vibrato with Old Effects on: backwards, and twice as deep",
    "vol-env-carry": "Carry of a volume envelope",
    "weirdloop": "A pattern loop with an odd target",
}

# Why a row is no pass, or has no result
WHY = {
    "CarryCompatGxxPortaWithIns": "The pitch of the two sides should stay the same, and moves apart",
    "FilterPortaSmpChange-InsMode": "Close: a few short passages are too far off",
    "GlobalVolume-Macro": "The macro is random, so OpenMPT plays it differently each time, too",
    "InstrAfterMultisamplePorta": "It should cancel out to silence, and something is left",
    "PatternDelaysRetrig": "OpenMPT's notes change their level a little on the repeats, ours hold it",
    "PortaSmpSwap": "Close. The cause is not found yet",
    "SCx-Reset": "It should cancel out to silence, and something quiet is left",
    "filter-7F": "The cause is not found yet",
    "vibrato": "Its last part uses the random waveform, which sounds different each time",
    "vibrato-oldfx": "The same: its last part is random",
    "allvalues": "silent, nothing to compare",
    "midipoop": "silent, nothing to compare",
    "swing2": "silent in both, as it should be",
    "swing3": "random by design",
    "swing4": "random by design",
    "swing5": "random by design",
}


def stop(text):
    sys.exit("compat: " + text)


def read_it(path):
    """name, judge, number, bar, verdict of each test, and the head line's OpenMPT version."""
    src = open(os.path.join(ROOT, "tools", "it-conform.py"), encoding="utf-8").read()
    table = src.split('TABLE = """', 1)[1].split('"""', 1)[0]
    bars = {l.split()[0]: float(l.split()[3]) for l in table.strip().splitlines()}
    text = open(path, encoding="utf-8").read()
    rows = []
    for l in text.splitlines():
        f = l.split()
        if len(f) > 4 and f[0] in bars:
            rows.append((f[0], f[1], None if f[2] == "-" else float(f[2]), bars[f[0]], f[4]))
    if len(rows) != len(bars):
        stop(f"{path} has {len(rows)} of the {len(bars)} tests")
    return rows, re.search(r"openmpt123 v([\d.]+)", text)[1]


def measured(judge, now, bar):
    """The number and what it has to be, in words."""
    if judge.endswith("~"):
        return "~ " + measured(judge[:-1], now, bar)
    if judge == "silent":
        return f"silence: {now:.0f} dB, {bar:.0f} or less"
    if judge.startswith("pitch"):
        return f"pitch: {now:.0f} cents off, {bar:.0f} at most"
    if judge == "level":
        return f"level: {abs(now):.1f} dB off, {bar:.0f} at most"
    if judge == "side":
        return f"panning: {abs(now):.1f} dB off, {bar:.0f} at most"
    return f"{'both sides' if judge == 'sides' else 'loudness'}: {now:.3f}, {bar:.2f} or more"


def read_swm(path):
    """file, SIDs, player, speed, subtunes, calls that differ, and that in the writes (None: 2 to 4 SIDs); the seconds;
    and of how many modules --export-sid writes SID-Maker's file, of how many."""
    text = open(path, encoding="utf-8").read()
    rows = []
    for l in text.splitlines():
        m = re.match(r"(\S.*?\.sw[mstq])\s+(\d) (\w+)\s+(\d)x\s+(\d+)\s+(\d+)\s+(\d+|-)(?:\s+\S.*)?$", l)
        if m:
            name = re.sub(r"^\S+( yer cma\.swm)$", r"\\*\\*\\*\1", os.path.basename(m[1]))  # its author chose a rude word
            rows.append((name, int(m[2]), m[3], int(m[4]), int(m[5]), int(m[6]), None if m[7] == "-" else int(m[7])))
    if not rows or "NO RESULT" in text:
        stop(f"{path} is no whole output of tools/swm-sidmaker.py")
    files = re.search(r"--export-sid writes SID-Maker's file, byte for byte: (\d+) of (\d+)", text)
    if not files or files[1] != files[2] or int(files[2]) != len(rows):
        stop(f"{path}: the text about the .sid says that all are the same: read it again")
    return rows, int(re.search(r"(\d+) s of each subtune", text)[1]), int(files[1])


def main():
    if len(sys.argv) not in (3, 4):
        sys.exit(__doc__.strip())
    it, openmpt = read_it(sys.argv[1])
    swm, seconds, sid_files = read_swm(sys.argv[2])
    date = sys.argv[3] if len(sys.argv) > 3 else datetime.date.today().isoformat()
    version = re.search(r'STRING = "(.*)"', open(os.path.join(ROOT, "src", "version.zig")).read())[1]
    if missing := [r[0] for r in it if r[0] not in TESTS]:
        stop("no line in TESTS for " + ", ".join(missing))
    if missing := [r[0] for r in it if r[4] != "PASS" and r[0] not in WHY]:
        stop("no reason in WHY for " + ", ".join(missing))
    if FILES["version"] != version:
        stop(f"the numbers in FILES are {FILES['version']}'s, and this is {version}")

    won = [r for r in it if r[4] == "PASS"]
    lost = [r for r in it if r[4] == "GAP"]
    none = [r for r in it if r[4] not in ("PASS", "GAP")]
    normal = [r for r in swm if r[2] == "normal"]
    other = [r for r in swm if r[2] != "normal"]
    exact = [r for r in normal if not r[5]]
    off = [r for r in swm if r[5]]
    if missing := [r[0] for r in off if r[0] not in WHY_SW]:
        stop("no reason in WHY_SW for " + ", ".join(missing))
    single = [r for r in normal if r[1] == 1]
    if [r for r in normal if r[3] > 1 and r[5]]:
        stop("the text about multispeed no longer fits the rows: read it again")
    f = FILES
    fast = [r for r in normal if r[3] > 1]
    chance = sum(r[1].endswith("~") for r in lost)

    out = f"""# Compatibility

How DUET {version} plays and saves Impulse Tracker and SID-Wizard files, compared with the programs they come
from. Measured on {date}. This page is written by a script out of the test results, the differences included.

SID-Maker is the program that comes with SID-Wizard and makes a `.sid` or a `.prg` out of a module.

| | the same | compared with |
|---|---|---|
| **SID-Wizard**, all modules that come with it, made for the normal player | **{len(exact)} of {len(normal)}** | the `.sid` that SID-Maker makes: every register of every SID, after every call of the player |
| **SID-Wizard**, files opened and saved | **{f['modules_same']} of {f['modules']}** modules, **{f['instruments_same']} of {f['instruments']}** instruments | the file, byte for byte |
| **SID-Wizard**, all modules that come with it, exported as a `.sid` | **{sid_files} of {len(swm)}** | the file that SID-Maker makes, byte for byte, but for its header |
| **Impulse Tracker**, OpenMPT's player tests | **{len(won)} of {len(won) + len(lost)}** | openmpt123 {openmpt}: loudness, pitch and length, measured |
| **Impulse Tracker**, files opened and saved | **{f['it_same']} of {f['it']}** | the sound before and after, sample for sample |

**Does a module of yours play differently? Please [send it to us](https://github.com/M64GitHub/duet/issues).**

## SID-Wizard

DUET has Hermit's player, the 6502 code of SID-Wizard, rewritten in Zig. It can be checked exactly: the original writes
numbers to the SID, DUET writes numbers to the SID, and they are the same or they are not.

**DUET has the normal player.** SID-Wizard has others as well, smaller and larger ones: medium, light, extra, bare and demo.
A module says which one it was made for. DUET plays every module with the normal one, so a tune made for another can sound
different than it does in SID-Wizard.

### Every module that comes with SID-Wizard

SID-Wizard 1.97 comes with {len(swm)} different modules, {len(normal)} of them for the normal player. SID-Maker, Hermit's own program, makes a `.sid` of
each, with the normal player in it. The `.sid` runs on an emulated C64, Hermit's as well, and DUET plays the module. After every
single call of the player the registers of all SIDs are compared, for {seconds // 60} minutes of every subtune.

- **{len(exact)} of the {len(normal)} for the normal player are the same**, from the first call to the last. They are for 1 to 4 SIDs and have {sum(r[4] for r in exact)} subtunes.
- Of the {len(single)} with one SID, {sum(r[6] == 0 for r in single)} are the same write for write, in the same order.
- The {len(other)} made for another player are the same as well, {sum(not r[5] for r in other)} of {len(other)}, when SID-Maker gives them the normal one.

"""
    if off:
        out += "| what differs | in how many calls | why |\n|---|---|---|\n"
        for name, _, _, speed, tunes, held, _ in off:
            out += f"| {name} | {held} of {seconds * 50 * speed * tunes:,} | {WHY_SW[name]} |\n"
    out += "\n| module | SIDs | speed | subtunes | made for | result |\n|---|---|---|---|---|---|\n"
    for name, sids, player, speed, tunes, held, _ in sorted(swm, key=lambda r: (r[2] != "normal", r[0].lower())):
        out += f"| {name} | {sids} | {speed}x | {tunes} | {player} | {'**differs**' if held else 'the same'} |\n"
    out += f"""
### Multispeed

A multispeed tune calls the player up to 8 times a picture. {len(fast)} of the {len(normal)} modules above are such, at {' and '.join(f'{x}x' for x in sorted({r[3] for r in fast}))}, and all
of them are the same. DUET plays and sets every speed up to 8x, the others are not compared here.

### Files

All {f['modules']} modules and {f['instruments']} instruments that come with SID-Wizard 1.97, opened in DUET and saved again: {f['modules_same']} and {f['instruments_same']} are the same,
byte for byte. The other one, `sixpack.swm`, has a pattern that is too long for the format, and DUET says so instead of saving it.

### As a `.sid`

`EXPORT .SID` on the PROJECT page, and `--export-sid`, make a C64 music file. Hermit's SID-Maker itself does it: his program
runs inside DUET, on [zig64](https://github.com/M64GitHub/zig64), a C64's processor in Zig. All {len(swm)} modules above were exported, and
{sid_files} of {len(swm)} files are the one that SID-Maker writes on Hermit's emulated C64, byte for byte, but for three things in the header:

- There are no spaces around the title and the author.
- The line "released" has the year and the author.
- A tune with three SIDs says version 4, because players look for a third SID only from there on. SID-Maker writes 3.

That is at 125 BPM and with SIDs of one kind, which is what SID-Maker knows. In DUET each SID of a tune can be another one, and
then the header says so for each. At another tempo 13 bytes come before the player and set the C64's timer, and in a multispeed
tune two bytes of its timer change. The player and the tune are never changed.

A `.prg` is still made with SID-Maker, out of the `.swm`.

## Impulse Tracker

There is no player of Impulse Tracker one could compare number by number. But the people of
[OpenMPT](https://openmpt.org) have collected {len(it)} small songs, each built so that a wrong player can be heard: many
play the effect on the left and a recording of how it should sound on the right, others cancel out to silence when all is right.
[Their wiki](https://wiki.openmpt.org/Development:_Test_Cases/IT) describes them. Without that work this
page would not exist.

**{len(won)} of {len(won) + len(lost)} pass.** {len(lost)} do not, and {len(none)} have no result, because they are silent or random by design.

A pass does not mean that every sample is the same: two mixers never do that. It means that a program found, between
DUET and the right answer:

- **both sides**: left and right get louder and quieter together, 1.000 is the best
- **loudness**: DUET and OpenMPT get louder and quieter together, 1.000 is the best
- **silence**: how loud the rest is that should not be there
- **pitch**: how far apart two notes are, 100 cents are a semitone
- **level** and **panning**: how far DUET is from OpenMPT
- **~** in front: the song uses chance, so this number is a little different in each run

And the length has to be the same. For each test there is a number that it has to reach.

### What does not pass

"""
    out += f"{chance} of the {len(lost)} depend on chance.\n\n" if chance else ""
    out += "| test | what it checks | measured | what is different |\n|---|---|---|---|\n"
    for name, judge, now, bar, _ in lost:
        out += f"| {name} | {TESTS[name]} | {measured(judge, now, bar)} | {WHY[name]} |\n"
    out += "\n### All tests\n\n| test | what it checks | measured | result |\n|---|---|---|---|\n"
    for name, judge, now, bar, verdict in sorted(it, key=lambda r: r[0].lower()):
        if verdict == "PASS":
            out += f"| {name} | {TESTS[name]} | {measured(judge, now, bar)} | pass |\n"
        elif verdict == "GAP":
            out += f"| {name} | {TESTS[name]} | {measured(judge, now, bar)} | **differs** |\n"
        else:
            out += f"| {name} | {TESTS[name]} | {WHY[name]} | no result |\n"
    out += f"""
### Files

{f['it']} different `.it` files, OpenMPT's tests among them, opened in DUET and saved again. DUET writes an `.it` in its own order,
so the file is not the same byte for byte. The first 20 seconds of its sound are the same, sample for sample, in {f['it_same']} of {f['it']}.

## Run it yourself

You need [Zig 0.15.2](https://ziglang.org/download/), python3 and openmpt123. This is how it runs on a Mac.

    zig build
    tools/fetch-openmpt-tests.sh                                    # OpenMPT's {len(it)} tests, from their server
    sh tools/it-conform.sh                                          # the table for Impulse Tracker

    sh tools/build-oracle.sh <the folder of SID-Wizard 1.97>        # from https://sourceforge.net/projects/sid-wizard/
    python3 tools/swm-sidmaker.py <the folder of SID-Wizard 1.97>   # the table for SID-Wizard, half a minute

`tools/it-conform.py` says for each test how it is judged and why.

## Thanks

To Hermit for SID-Wizard, SID-Maker and their source, to the musicians whose modules come with it, to Jeffrey
Lim for Impulse Tracker and its documents, and to the people of OpenMPT for their tests and their wiki. The songs belong to
those who made them.
"""
    path = os.path.join(ROOT, "COMPATIBILITY.md")
    open(path, "w", encoding="utf-8").write(out)
    print(f"{path}: SID-Wizard {len(exact)}/{len(normal)}, Impulse Tracker {len(won)}/{len(won) + len(lost)}, {len(out.splitlines())} lines")


if __name__ == "__main__":
    main()
