#!/usr/bin/env python3
"""THE FIRST EVENING (XXXV.3), through the real keys: where the manual saw a
beginner stop. An effect typed in one go, the picked patch, the note that says
why it is silent, the keys a Mac does not take, `-12`, a .wav among instruments,
`;` and `'`. XXXV.5's right words, too: the grey effects, SHIFT+F3, SHIFT+F12, the
MAP in hex, a phrase of a lone .swm, `--help` on one screen. XXXV.8's jump: ALT
and an arrow against eight plain steps, by every cell and its colours. OPEN's one
line a song and its first hit, and a machine without a sound card. EXPORT .SID.
And the first five minutes: the welcome, ENTER ENTER F5 out of a package, F3, the
quiet grid, a song that came with DUET.

  python3 tools/first-evening.py              # every case; exit 0 = all pass
  python3 tools/first-evening.py --only pick

What a cell holds is read off the grid, under its column's own heading. Songs
are copied to a scratch folder first, HOME is one too. DUET_BIN drives another
build."""
import concurrent.futures as cf
import importlib.util
import math
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import wave

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
spec = importlib.util.spec_from_file_location("no_loss", os.path.join(HERE, "no-loss.py"))
nl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(nl)
pd, Box, Duet, Fail = nl.pd, nl.Box, nl.Duet, nl.Fail

COR = os.path.join(pd.ROOT, "tests", "corpus")
SHIFT = pd.E + "[57441;2u"  # a SHIFT alone, as kitty tells it
pd.KEYS["shift"] = SHIFT
pd.KEYS["shift+a"] = pd.E + "[97;2u"  # a capital as kitty tells it: the small letter and a flag
pd.KEYS["shift+="] = pd.E + "[61;2u"  # the '+' of a US layout, told the same way
SWI = "a1042e0f000c0064060001dc141500000009310000ffffefc000bf04041001041e4241535347554954"
# every kind of column in one song: IT, DUSK 1, DUST 1 and 2, SID 1
RACK = """.{ .version = 11, .name = "first evening", .it = "rack.it", .it_channels = 2,
    .swi_bank = .{ .{ .data = "%s", .from = "bass.swi" } },
    .sids = .{.{ .model = "8580", .channels = .{ 53, 54, 55 } }},
    .dust = .{ .slots = .{ .{ .slot = 1, .patch = 1 }, .{ .slot = 2, .patch = 2 } }, .patches = .{
        .{ .idx = 1, .name = "ONE", .pw = .{ 1023, 1200, 900 } },
        .{ .idx = 2, .name = "TWO", .pw = .{ 1024, 1200, 900 } },
        .{ .idx = 3, .name = "THREE", .pw = .{ 1025, 1200, 900 } },
        .{ .idx = 4, .name = "FOUR", .pw = .{ 1026, 1200, 900 } } } },
    .dusk = .{ .slots = .{.{ .slot = 1 }}, .patches = .{
        .{ .idx = 2, .name = "KTWO", .amp = 50 }, .{ .idx = 3, .name = "KTHREE", .amp = 51 } } },
}
""" % SWI

CASES = {}


def case(fn):
    CASES[fn.__name__.replace("_", "-")] = fn
    return fn


class Desk:
    """One live DUET over a folder of songs."""

    def __init__(self, home, *args, name="x", first="f8 f8"):
        self.box = Box(home, name)
        b = self.box.dir
        with open(os.path.join(b, "rack.zon"), "w") as f:
            f.write(RACK)
        shutil.copyfile(os.path.join(COR, "hybrid/hybrid-demo.it"), os.path.join(b, "rack.it"))
        shutil.copyfile(os.path.join(COR, "inst/notemap-split.it"), os.path.join(b, "ins.it"))
        shutil.copyfile(os.path.join(pd.ROOT, nl.SWM, "clear-sky.swm"), os.path.join(b, "tune.swm"))
        shutil.copyfile(os.path.join(COR, "sid-wizard/bass-drum.swi"), os.path.join(b, "bass-drum.swi"))
        for f in "patches.zon", "patches.it":
            shutil.copyfile(os.path.join(COR, "import", f), os.path.join(b, f))
        with wave.open(os.path.join(b, "kick.wav"), "wb") as w:
            w.setparams((1, 2, 8363, 0, "NONE", ""))
            w.writeframes(b"".join(struct.pack("<h", int(12000 * (1 - i / 1200) * math.sin(i * 0.15))) for i in range(1200)))
        self.d = self.box.duet(*args)
        self.keys(first)

    def keys(self, keys, said=None):
        self.d.keys(keys)
        if said:
            self.d.see(said)
        else:
            self.d.pump(0.12)
        return self

    def says(self, want=None, no=None, row=0):
        text = self.d.rows()[row]
        if want and not re.search(want, text):
            raise Fail(f"/{want}/ is not in row {row}: {text.strip()}")
        if no and re.search(no, text):
            raise Fail(f"/{no}/ is in row {row}: {text.strip()}")
        return self

    def cell(self, col, n, want):
        """The cell in row `n` under the heading `col`, its fields by spaces."""
        rows = self.d.rows()
        x = rows[2].find(col)
        if x < 0:
            raise Fail(f"no column {col}: {rows[2]}")
        # an SD or SW cell writes effect and value as one
        got = rows[4 + n][x : x + 14].rstrip(" │")
        # an effect without a value: its dots come and go with the cursor
        if got not in (want, want + "··"):
            raise Fail(f"{col} row {n:02X}: `{got}`, wanted `{want}`")
        return self

    def field(self, hint):
        """The PROJECT page's field whose line says this. Rows come and go with a
        chip, so nobody counts them."""
        self.keys("f12" + " up" * 16)
        for _ in range(18):
            self.d.keys("down").pump(0.03)
            if any("▸" in x and hint in x for x in self.d.rows()):
                return self.d
        raise Fail(f"no field says {hint}")

    def foot(self, want):
        return self.says(rf"(?<!\S){want}(?!\S)", row=-1)


# the way to the FX field of each kind of column, on an empty pattern
GO = {
    "1:1": ("rack.zon", "f2 + aright aright aright", 2, "··· ·· {0}{1}", "sid"),
    "SW01": ("tune.swm", "f2 ^g 7 e enter", 2, "··· ·· {0}{1}", "sid"),  # a phrase nobody plays
    "CH01": ("rack.zon", "f2 +", 3, "··· ·· ··· {0}{1}", "letter"),
    "DUSK1": ("rack.zon", "f2 + aright", 3, "··· ·· ··· {0}{1}", "letter"),
    "DUST1": ("rack.zon", "f2 + aright aright", 3, "··· ·· ··· {0}{1}", "letter"),
}


# ------------------------------------------------------- an effect in one go

def in_one_go(col):
    def run(home):
        song, go, right, shape, kind = GO[col]
        s = Desk(home, song).keys(go)
        s.keys("right " * right)
        w = lambda n, fx, val: s.cell(col, n, shape.format(fx, val))  # noqa: E731
        if kind == "sid":
            s.keys("0 8 2 8 down 0 a 1 0")
            w(0, "08", "28"), w(1, "0A", "10")
            s.keys("down 9 5 down d 4")
            w(2, "95", ""), w(3, "D4", "")
            # over what stands there, a mistake put right by hand, and back to typing
            s.keys("up up up 0 8 3 1")
            w(0, "08", "31")
            s.keys("right 4 6 5")
            w(0, "08", "65")
            s.keys("left 0 8 2 8")
            w(0, "08", "28")
            fx, val, half = "0 8", "2 8", ("08", "00")
            clear = "."
        else:
            s.keys("h 4 6 down c 0 0")
            w(0, "H", "46"), w(1, "C", "00")
            s.keys("up right 1 2 3")
            w(0, "H", "23")
            s.keys("left h 4 6")
            w(0, "H", "46")
            fx, val, half = "h", "4 6", ("H", "00")
            clear = "."
        # what plays the song, a SHIFT alone and a held digit are no ends ...
        s.keys(f"{clear} {fx} f6 shift {val.split()[0]} f8 {val.split()[1]} {fx} {val}")
        w(0, half[0], val.replace(" ", ""))
        # ... a cursor key is one, and so is an undo: the digits stay on the value
        for away in ("down up", "left right", "^z ^y", "f4 f2"):
            s.keys(f"{clear} {fx} {away} {val} 1 2")
            if away == "^z ^y":
                continue  # the undo took the effect with it; what counts is that nothing broke
            w(0, half[0], "12")
            s.keys("left")
        return "typed as it is printed; by hand it stays; what ends it"
    return run


for _c in GO:
    CASES["fx-" + _c.lower().replace(":", "-")] = in_one_go(_c)


@case
def fx_from_the_list(home):
    s = Desk(home, "rack.zon").keys("f2 + aright aright aright right right enter")
    s.d.see("08  VIBRATO", None)
    s.keys("down " * 7 + "enter 2 8").cell("1:1", 0, "··· ·· 0828")
    s.keys("down enter").d.see("2x  ATTACK", None)
    s.keys("down " * 26 + "enter").says("ATTACK").keys("9 5")  # no value: the cursor stays on the number
    s.cell("1:1", 1, "··· ·· 95")
    s.keys("aleft aleft aleft home right right right enter").d.see(r"H  .*(?i:vibrato)", None)
    s.keys("down " * 7 + "enter 4 6 c").cell("CH01", 0, "··· ·· ··· C46")
    return "ENTER, the value, and home; on a SID and an IT column"


@case
def fx_one_undo_each(home):
    """The number and its value are two steps, as with RIGHT between them."""
    s = Desk(home, "rack.zon").keys("f2 + aright aright aright right right 0 8 2 8")
    s.keys("^z").cell("1:1", 0, "··· ·· 0800").keys("^z").cell("1:1", 0, "··· ·· ····")
    s.keys("^y ^y").cell("1:1", 0, "··· ·· 0828")
    s.keys("0 a 1 0").cell("1:1", 0, "··· ·· 0A10")
    return "two ^Z, two ^Y"


@case
def fx_a_half_number(home):
    s = Desk(home, "rack.zon").keys("f2 + aright aright aright right right 0 down up 8")
    # one digit, away and back: `8` is a first digit, so the cursor waits
    s.cell("1:1", 0, "··· ·· 0800").keys("8").cell("1:1", 0, "··· ·· 88")
    # two digits far apart are two digits
    s.keys("down 0").d.pump(2.5)
    s.keys("8 2 8").cell("1:1", 1, "··· ·· 0828")
    return "a walk away ends it, time does not"


# ---------------------------------------------------------- the picked patch

def to_list(s, letter):
    for _ in range(8):
        if re.search(rf"{letter}## PATCHES", s.d.rows()[2]):
            return s
        s.keys("f4")
    raise Fail(f"no {letter}## list")


@case
def pick_typed_notes(home):
    s = Desk(home, "rack.zon")
    # without a pick: each slot's own
    s.keys("f2 + aright z").foot("K01").cell("DUSK1", 0, "C-4 01 ··· ···")
    s.keys("aright home z").foot("D01").cell("DUST1", 0, "C-4 01 ··· ···")
    s.keys("cright home z").foot("D02").cell("DUST2", 0, "C-4 02 ··· ···")
    to_list(s, "D").keys("home down down f2")  # D03 for the slot on the strip, DUST1
    s.keys("x").cell("DUST2", 1, "D-4 03 ··· ···").foot("D03")  # whichever slot is on the strip (m64)
    s.keys("cleft x").cell("DUST1", 2, "D-4 03 ··· ···").foot("D03")
    to_list(s, "K").keys("home down down f2 aleft x").cell("DUSK1", 3, "D-4 03 ··· ···").foot("K03")
    # into the list and out again: it is the one the cursor stands on
    to_list(s, "D").keys("f2 aright c").cell("DUST1", 4, "E-4 03 ··· ···")
    # and so is the one ENTER on a number went to
    s.keys("home right enter", r"D01 ONE on DUST1 - F2 back to the pattern").keys("f2 left end v").foot("D01")
    # nobody has moved in the list: what it stands on
    s = Desk(home, "rack.zon", name="still")
    to_list(s, "D").keys("f2 + aright aright cright home z").cell("DUST2", 0, "C-4 01 ··· ···").foot("D01")
    return "DUST and DUSK: what the list's cursor stands on, in every column"


@case
def pick_set_instrument(home):
    s = Desk(home, "rack.zon").keys("f2 + aright aright z x c")
    to_list(s, "D").keys("home down down down f2 home alt+l enter alt+s")
    for n, note in enumerate(("C-4", "D-4", "E-4")):
        s.cell("DUST1", n, f"{note} 04 ··· ···")
    return "ALT+S writes D04 on a block of 01"


@case
def pick_on_the_strip(home):
    s = Desk(home, "rack.zon")
    to_list(s, "D").keys("home down down")  # D03 for DUST1
    s.keys("right up sright", r"DUST2 - the tabs show D02 TWO")
    s.keys("esc down down")  # D04
    s.keys("right sleft", r"DUST1 - the tabs show D01 ONE").keys("sright", r"DUST2 - the tabs show D02 TWO")
    s.keys("f2 + aright aright z").cell("DUST1", 0, "C-4 02 ··· ···")
    s.keys("cright z").cell("DUST2", 1, "C-4 02 ··· ···")
    return "the strip shows the slot's own patch, and that is the one in hand then"


@case
def pick_what_lands(home):
    note = lambda s, col, want: s.keys(f"f2 home z").cell(col, 0, f"C-4 {want} ··· ···")  # noqa: E731,F541
    s = Desk(home, "rack.zon").keys("f2 + aright aright")
    # IMPORT
    to_list(s, "D").keys("i").d.see(r"IMPORT FROM", None)
    s.keys("p a t c h e s . z enter").keys("enter", r"D05 IMPORTED IMPBASS").keys("esc esc")
    note(s, "DUST1", "05")
    # its undo empties the slot, and the cursor still stands on it
    to_list(s, "D").keys("^z", r"undo D05 IMPORT")
    note(s, "DUST1", "05")
    to_list(s, "D").keys("^y", r"redo D05 IMPORT")
    note(s, "DUST1", "05")
    # DUPLICATE
    to_list(s, "D").keys("home down ^d", r"D06 COPY of TWO").keys("enter esc")
    note(s, "DUST1", "06")
    # PASTE, in the slot the cursor stands on
    to_list(s, "D").keys("home alt+c down down down down down down alt+p", r"D07 <- ")
    note(s, "DUST1", "07")
    # CLEAR the same, and ^Z
    to_list(s, "D").keys("home down down bksp", r"CLEARED D03 \"THREE\"")
    note(s, "DUST1", "03")
    to_list(s, "D").keys("^z", r"undo D03 ")
    note(s, "DUST1", "03")
    # a K## the same
    to_list(s, "K").keys("home down ^d", r"K04 COPY of KTWO").keys("enter esc")
    s.keys("f2 aleft")
    note(s, "DUSK1", "04")
    return "import, duplicate, paste, CLEAR, and their ^Z"


@case
def pick_moves_along(home):
    s = Desk(home, "rack.zon")
    to_list(s, "D").keys("home down down ^p").d.see("DUPLICATE ", None)
    s.keys("m o v e enter").d.see("MOVE D03", None)
    s.keys("0 9 enter", r"D03 THREE is D09 now")
    s.keys("f2 + aright aright z").cell("DUST1", 0, "C-4 09 ··· ···")
    to_list(s, "D").keys("^z", r"undo D09 .*MOVE").keys("f2 x").cell("DUST1", 1, "D-4 03 ··· ···")
    to_list(s, "D").keys("^y", r"redo D0[39] .*MOVE").keys("f2 c").cell("DUST1", 2, "E-4 09 ··· ···")
    return "D03 to D09, ^Z, ^Y"


@case
def pick_ends_with_the_song(home):
    s = Desk(home, "rack.zon")
    was = nl.tree(s.box.dir)
    to_list(s, "D").keys("home down down")
    to_list(s, "K").keys("home down down f2")
    # no unsaved work: an open does not ask
    s.keys("^o")
    os.write(s.d.fd, b"rack.zon")
    s.keys("enter").d.see(r"OPENED rack\.zon", timeout=3)
    s.keys("f2 + aright").foot("K01").keys("aright").foot("D01")
    s.box.same(was)
    # a .wav loaded beside it is no new song
    to_list(s, "D").keys("home down down f2 cf4")
    os.write(s.d.fd, b"bass-drum")
    s.d.pump(0.2)
    s.keys("enter", r"OPENED bass-drum").keys("f2").foot("D03")  # still in DUST 1's column (XXXV.4)
    return "an opened song starts with none, a loaded sound changes none"


@case
def pick_at_80_columns(home):
    env = {"rows": 24, "cols": 80}
    old = nl.ct.ROWS, nl.ct.COLS
    nl.ct.ROWS, nl.ct.COLS = env["rows"], env["cols"]
    try:
        for w in 80, 100:
            nl.ct.COLS = w
            s = Desk(home, "rack.zon", name=f"w{w}")
            to_list(s, "D").keys("home down down f2 aright aright")
            s.foot("D03").says(r"\^UP/DN +\S", row=-1)
            s.keys("space").says(r"\^UP/DN .* JAM", row=-1)
            s.d.quit()
    finally:
        nl.ct.ROWS, nl.ct.COLS = old
    return "the hint whole, D03 behind it"


# ----------------------------------------------------------- the silent note

@case
def silent_note(home):
    s = Desk(home).keys("f2 z", r"SILENT: P01 is empty - F4 goes to the list, I loads a sound")
    s.keys("f4", r"P## IT SAMPLES").keys("i").d.see(r"OPEN: INSTRUMENT", None)
    os.write(s.d.fd, b"kick")
    s.d.pump(0.2)
    s.keys("enter", r"IMPORTED kick\.wav -> P01").keys("f2 home f8 z").says(no="SILENT").cell("CH01", 0, "C-4 01 ··· ···")
    # a nudge is no typed note
    s.keys("f4 down f2 home f8 sright").says(no="SILENT")
    s.d.quit()
    s = Desk(home, "bass-drum.swi", name="y").keys("f2 z", r"SILENT: CH01 plays samples, and P01 is empty - your S01 plays in 1:1 \(ALT\+RIGHT\)")
    s.keys("aright f8 home z").says(no="SILENT").cell("1:1", 0, "C-4 01 ····")
    s.d.quit()
    # I##: one that plays, one that is empty, a key without a sample
    s = Desk(home, "ins.it", name="z").keys("f2 end f8 z").says(no="SILENT")
    s.keys("f4 down f2 end z", r"SILENT: I02 is empty - F4 goes to the list, I loads a sound")
    s.keys("f4 up right up right down . f2 end f8 q").says(no="nothing")
    return "P##, I##, beside a SID sound; never one that sounds, never a nudge"


# ------------------------------------------------------------------ the keys

@case
def keys_pages(home):
    s = Desk(home, "rack.zon")
    for k, title in ("sf4", r"MIXER +THE MASTER"), ("sf2", r"SONG +ARRANGE"), ("sf4", r"MIXER +THE MASTER"), ("f2", r"PATTERN +EDIT"):
        s.keys(k).says(title)
    s.d.quit()
    s = Desk(home, "tune.swm", name="y").keys("sf4").says(" MIXER ").keys("sf2").says("SWM SONG|SONG")
    s.d.quit()
    # the other layout has them too, and there F2 and F4 play
    keys = os.path.join(pd.ROOT, "keymaps/sidwizard.zon")
    s = Desk(home, "rack.zon", "--keys", keys, name="z").keys("sf4").says(" MIXER ").keys("sf2").says(" SONG ")
    return "SHIFT+F4 and SHIFT+F2, in both layouts"


@case
def keys_f4_back(home):
    s = Desk(home, "rack.zon")
    to_list(s, "D").keys("home down down right down f2")
    s.keys("f4").says(r"D##", row=0).says(r"D## PATCHES", row=2).keys("i").d.see("IMPORT FROM", None)
    s.keys("esc f12 f4").says(r"D## PATCHES", row=2)
    # from there every list is still one round away
    seen = set()
    for _ in range(6):
        seen.add(re.search(r"[A-Z]##", s.d.rows()[2]).group(0))
        s.keys("f4")
    if seen != {"D##", "K##", "P##", "S##"}:
        raise Fail(f"F4 goes round over {seen}")
    # and on the pattern the slot is the one it was
    to_list(s, "K").keys("home down down f2 f4").keys("^p").d.see(r"K03 KTHREE", None)
    return "the list and the slot; it wraps"


@case
def keys_import(home):
    s = Desk(home, "rack.zon")
    for letter in "D", "K":
        for k in "i", "cf4":
            to_list(s, letter).keys(k).d.see(r"OPEN: IMPORT FROM \(.*\.zon", None)
            s.keys("esc")
        s.keys("^p").d.see(r"IMPORT PATCH\.\.\. +I\b", None)
        s.keys("esc")
    s.keys("f2 i").keys("f12 i").d.see(r"OPEN: INSTRUMENT", None)
    return "I and ^F4 on D## and K##; elsewhere what they were"


@case
def keys_way_back(home):
    s = Desk(home, "rack.zon").keys("f2 right enter", r"P01 kick - F2 back to the pattern").keys("f2").says("1.0 +PATTERN")
    s.keys("+ aright home z up right enter", r"K01 .*on DUSK1 - F2 back to the pattern")
    s.keys("f2 aright home z up right enter", r"D01 ONE on DUST1 - F2 back to the pattern")
    s.d.quit()
    keys = os.path.join(pd.ROOT, "keymaps/sidwizard.zon")
    s = Desk(home, "rack.zon", "--keys", keys, name="z", first="f4 f4").keys("f5 right enter", r"P01 kick - F5 back to the pattern")
    s.d.quit()
    none = os.path.join(home, "none.zon")
    with open(none, "w") as f:
        f.write('.{ .page_pattern = "none" }')
    s = Desk(home, "rack.zon", "--keys", none, name="n").keys("right enter", r"P01 kick").says(no="back to")
    return "F2, F5 with SID-Wizard's keys, and in a layout without one no word of it"


# --------------------------------------------------------- if there was room

@case
def minus_first(home):
    s = Desk(home, "rack.zon")
    to_list(s, "D").keys("home right")
    for _ in range(12):  # down the VOICE face to CHORD
        if re.search(r"(?i)chord", s.d.rows()[-2]):
            break
        s.keys("down")
    s.keys("- 1 2").d.see(r"-12", None)
    s.keys("esc ^z", r"undo D01 ").d.pump(0.1)
    if re.search(r"-12", "\n".join(s.d.rows()[3:])):
        raise Fail("one ^Z did not take all of -12 back")
    s.d.quit()
    s = Desk(home, "ins.it", name="y").keys("f4 right")
    for _ in range(12):
        if re.search(r"PITCH-PAN \d", s.d.rows()[-2]):
            break
        s.keys("down")
    s.keys("- 1 2").says(r"PITCH-PAN -12", row=-2)
    return "in a D## and in an I##, one step"


@case
def wav_among_instruments(home):
    s = Desk(home, "ins.it").keys("f4 i")
    os.write(s.d.fd, b"kick")
    s.d.pump(0.2)
    s.keys("enter", r"IMPORTED kick\.wav -> P03, I02 plays it")
    if not re.search(r"I## INSTRUMENTS 02/", s.d.rows()[2]):
        raise Fail(f"not on the I## list: {s.d.rows()[2]}")
    s.keys("f2 end f8 z").says(no="SILENT").foot("I02")
    s.keys("^z f4").keys("^z", r"undo I02 \+ 1 other").keys("f4")
    if not re.search(r"P## SAMPLES 02/", s.d.rows()[2]):
        raise Fail(f"the sample stayed: {s.d.rows()[2]}")
    s.d.quit()
    # a song that plays samples has no use for one
    s = Desk(home, "rack.zon", name="y").keys("f4 i")
    os.write(s.d.fd, b"kick")
    s.d.pump(0.2)
    s.keys("enter", r"IMPORTED kick\.wav -> P04 \(")
    return "an I## that plays it, in hand; one ^Z takes both"


@case
def step_the_number(home):
    s = Desk(home, "rack.zon").keys("f2 ;", r"INS P01 kick").foot("P01").keys("'", r"INS P02 snare").foot("P02")
    s.keys("aright '", r"INS K02 KTWO").foot("K02").keys("aright '", r"INS D02 TWO").keys("'", r"INS D03 THREE").foot("D03")
    s.keys("aright '", r"INS S02").foot("S02").foot("P02").keys(";", r"INS S01 ").foot("S01")
    # on a list its own, and it stops at the ends
    to_list(s, "D").keys("home ;", r"INS D01").keys("'", r"INS D02 TWO")
    return "each column its own number, the one the bottom line shows"


# ---------------------------------------------------- XXXV.5, the right words

TEMPO = r"nothing here: the tempo is the IT song's \(Axx, Txx\)"
EXTRA = r"vv = frames - EXTRA driver only, does nothing here"


@case
def words_in_the_list(home):
    """The picker's line for a cell, by the column it stands in; ENTER says the same."""
    s = Desk(home, "rack.zon").keys("f2 + aright aright aright right right")
    line = lambda want: s.d.see(want, None)  # noqa: E731
    for typed, want in (
        ("1 0 0 4", TEMPO), ("1 5 0 1", TEMPO), ("1 d 0 2", EXTRA), ("1 e 0 2", EXTRA), ("e 4", r"does nothing - in SID-Wizard's own player as well"),
        ("1 6 1 0", r"vv = 00 rising / 10 delayed / 20 down / 30 up"), ("0 d 0 8", r"vv = detune, as it is \(Dx is times 8\)"),
        ("5 3", r"x = sustain level - a short note never gets there"),
    ):
        s.keys(f"home {typed} home enter")
        line(want)
        s.keys("esc home del")
    s.keys("home 1 0 0 4 home enter enter", r"MAIN TEMPO: nothing here")
    return "ten SID effects in a column, and the receipt"


@case
def words_on_a_track(home):
    line = lambda want: s.d.see(want, None)  # noqa: E731
    # on a track the tempo effects are real, and the sends' door is not
    s = Desk(home, "tune.swm", name="y").keys("f2 ^g 7 e enter right right 1 0 0 4 home enter")
    line(r"vv = frames per row, every track")
    s.keys("end")
    line(r"nothing here: a \.swm row has no byte for a send")
    s.keys("esc home del 1 d 0 2 home enter")
    line(EXTRA)
    return "the tempo is real there, a send is not"


@case
def words_of_letters(home):
    line = lambda want: s.d.see(want, None)  # noqa: E731
    s = Desk(home, "rack.zon", name="z").keys("f2 + right right right s 9 1 home enter")
    line(r"ENTER opens the S list")
    s.keys("enter")
    line(r"x = 0/1 surround off/on, E/F sample forward/backward")
    s.keys("esc esc home del u home enter")
    line(r"xy = as Hxy at a quarter of its swing, the same memory")
    for col, name in ("aright", "DUSK"), ("aright aright", "DUST"):
        s.d.quit()
        s = Desk(home, "rack.zon", name=name).keys(f"f2 + {col} right right right f home enter")
        line(rf"THE {name} COLUMN'S EFFECTS")
        line(r"xx = cents per TICK, until this column's next cell")
        s.keys("up down down")
        line(r"xx = cents per TICK, as Fxx - 00 repeats the last one")
    return "S9x, U, a slide on both synths"


PAGES = {"f12": "PROJECT", "f11": "SONG", "f2": "PATTERN", "f4": "INSTRUMENTS|##", "f4 right": "INSTRUMENTS|##", "sf4": " MIXER ", "sf4 tab": "MIXER", "sf3": "VISUALIZER"}


def every_page(*layout):
    def run(home):
        """SHIFT+F12 on every page of a song that plays, and SHIFT+F3 from each."""
        s = Desk(home, "rack.zon", *layout, first="f1" if layout else "f5")
        word = "TIGHT"
        for go in "f12", "f11", "f2", "f4", "f4 right", "sf4", "sf4 tab", "sf3":
            if layout:  # its transport has those two
                go = re.sub(r"\bf2\b", "tab", re.sub(r"(?<!s)f4\b", "stab", go))
            s.keys(go).keys("sf12").d.see(rf"SID TIMING: {word}")
            word = "EXACT" if word == "TIGHT" else "TIGHT"
            s.keys("sf3").says("VISUALIZER")
        return "from eight pages, while it plays"

    return run


CASES["keys-every-page"] = every_page()
CASES["keys-every-page-sw"] = every_page("--keys", os.path.join(pd.ROOT, "keymaps/sidwizard.zon"))


@case
def keys_timing_says(home):
    # the page has the key in the switch's line, and the switch has turned
    s = Desk(home, "rack.zon", name="p").keys("sf12", "SID TIMING: TIGHT").keys("f12")
    s.d.see(r"SID TIMING\W+TIGHT", None)
    s.keys("q").d.see("UNSAVED CHANGES", None)
    s.d.quit()
    # nothing to turn: one line, and nothing is unsaved
    for song, say in ("ins.it", r"SID TIMING: no SID columns in this song"), ("tune.swm", r"SID TIMING: a lone module has SID-Wizard's own"):
        s = Desk(home, song, name=song[:3]).keys("sf12", say).keys("esc")
        s.d.see(r"REALLY QUIT\?", None)
        s.d.quit()
    # a layout file that has one of them for something else keeps it
    mine = os.path.join(home, "mine.zon")
    with open(mine, "w") as f:
        f.write('.{ .page_mixer = "shift+f3", .page_song = "shift+f12" }')
    Desk(home, "rack.zon", "--keys", mine, name="m").keys("sf3").says(" MIXER ").keys("sf12").says("SONG")
    return "the switch's line, what has no switch says why, a layout file keeps its key"


@case
def map_in_hex(home):
    s = Desk(home, "ins.it", "--ins-page", "map")
    s.keys("0 a").says(r"C-5 plays P0A ", row=-2).keys("1 a").says(r"C-5 plays P1A ", row=-2)
    s.keys("down 1 a").says(r"C#5 plays P1A ", row=-2).keys("bksp").says(r"C#5 plays P01 ", row=-2)
    s.keys("down 1 b").says(r"D-5 plays P1B ", row=-2)
    s.keys("right a", r"SHIFT\+A spreads this row").says(r"D-5 plays P1B ", row=-2)
    s.keys("up").says(r"C#5 plays P01 ", row=-2).keys("shift+a down").says(r"D-5 plays P01 ", row=-2)
    s.keys("left 0 2 A up").says(r"C#5 plays P02 ", row=-2)
    return "typing, BKSP, SHIFT+A in both columns and in both spellings"


@case
def phrase_in_its_column(home):
    s = Desk(home, "tune.swm")
    for track in 3, 1, 2:
        for go in "enter", "senter":
            s.keys("f11 home down " + "left " * 3 + "right " * (track - 1) + go).says("1.0 +PATTERN")
            was = s.d.rows()
            s.keys("home m")
            now = s.d.rows()
            x = [i for i, (p, q) in enumerate(zip(was[4].ljust(140), now[4].ljust(140))) if p != q]
            heads = [m.start() for m in re.finditer(r"SW\d\d", was[2])]
            at = sum(h <= x[0] for h in heads) if x else 0
            if at != track:
                raise Fail(f"{go} on track {track}: the note went into column {at}")
            s.keys("^z", "undo")
    return "ENTER and SHIFT+ENTER, three tracks"


@case
def quality_down_is_timing(home):
    s = Desk(home, "rack.zon").keys("f12")
    for _ in range(30):
        if re.search(r"FAST > INTERP", s.d.rows()[-2]):
            break
        s.keys("down right" if "EXPORT" in s.d.rows()[-2] else "down")
    s.says(r"FAST > INTERP", row=-2).keys("down").says(r"SID TIMING|EXACT|TIGHT", row=-2)
    s.keys("down").says(r"off > 8580 > 6581", row=-2).keys("sleft").says(r"SID 1 OFF").keys("sright")
    s.says(r"off > 8580 > 6581", row=-2).keys("up").says(r"FAST > INTERP", row=-2)
    return "DOWN from QUALITY is SID TIMING, then SID 1's MODEL"


@case
def play_from_row(home):
    """CTRL+F6 and SHIFT+F6: the pattern from the cursor's row, then all of it again; F6 begins at
    its top. In a SID-Wizard tune the phrases on the screen."""
    s = Desk(home, "ins.it")

    def rows(key, n=4):
        """The first `n` rows the header names after this key. It may say 00 until the first one sounds."""
        s.keys("f8 f8").d.keys(key)
        seen, end = [], time.time() + 6
        while len(seen) < n and time.time() < end:
            at = re.search(r" ROW ([0-9A-F]+) ", s.d.rows()[1])
            if at and (not seen or seen[-1] != int(at.group(1), 16)):
                seen.append(int(at.group(1), 16))
            s.d.pump(0.02)
        return seen

    for song, row, said in ("ins.it", 0x10, "PATTERN 00 from row 10, looping"), ("tune.swm", 3, "from row 03, looping"):
        if song != "ins.it":
            s.d.quit()
            s.d = s.box.duet(song)
            s.keys("f8 f8")
        s.keys("f2 " + "down " * row)
        for key in "cf6", "sf6":
            seen = rows(key)
            s.says(said)
            if seen[0] == 0:
                seen = seen[1:]
            if not seen or not row <= seen[0] < row + 3:  # (a phrase of 6 rows is soon at 0 again)
                raise Fail(f"{song}, {key}: the rows {seen}, the cursor on {row}")
        seen = rows("f6")
        if not seen or seen[0] >= row:
            raise Fail(f"{song}, f6: the rows {seen}, not from the top")
    return "from the cursor's row with both keys, F6 from the top"


@case
def popup_switch(home):
    """POPUP on PROJECT, under KEYS: OFF, and no page comes with its big name, now and at the next
    start; the label in the top line stays. ON again, and it comes."""
    to_popup = "f12 up up up up right right down down"
    big = lambda: any("┏━" in r for r in s.d.rows())

    def pages(want, n=4):
        for key, label in (("f2", "PATTERN"), ("f4", "SAMPLES|IT INSTRUMENTS"), ("f11", "SONG"), ("f12", "PROJECT"))[:n]:
            at_once(s.d, key)
            s.d.pump(0.25)
            if big() != want:
                raise Fail(f"POPUP {'ON' if want else 'OFF'}, and {label} {'has no' if want else 'has a'} big name")
            s.says(rf"1\.0 +({label})")
            if want:
                s.d.pump(0.9)  # it goes by itself

    s = Desk(home, "ins.it", name="p").keys(to_popup)
    s.d.see(r"POPUP\W+ON +\]", None)
    s.says(r"POPUP: a page's name", row=-2)
    pages(True, 1)
    s.keys("f12").d.pump(1)
    s.keys("sright").says("POPUP OFF").d.see(r"POPUP\W+OFF +\]", None)
    pages(False)
    s.d.quit()
    for options in (), ("--scheme", "impulse"):
        s.d = s.box.duet(*options, "ins.it")
        s.keys("f2").says(r"1\.0 +PATTERN")
        pages(False)
        if not options:
            s.d.quit()
    s.keys(to_popup)
    s.keys("enter").says("POPUP ON").d.see(r"POPUP\W+ON +\]", None)
    pages(True)
    return "ON, OFF, the next start, ON"


@case
def keys_switch(home):
    """KEYS on PROJECT, under COLOURS: SID-Wizard's layout is there at once, on the bottom line and
    in the hand, and at the next start. With a keys.zon of one's own there is a third one."""
    to_keys = "f12 up up up up right right down"
    s = Desk(home, "ins.it", name="k").keys(to_keys)
    s.says(r"KEYS: Impulse Tracker's", row=-2).keys("sright").says(r"KEYS: SID-Wizard's", row=-2)
    s.says(r"F1 play +F2 cont +F3 \S+ +F4 stop", row=-1)
    s.keys("f5").says("1.0 +PATTERN +EDIT").keys("f7").says("1.0 +(SAMPLES|IT INSTRUMENTS)").keys("f6").says("1.0 +SONG").keys("f8").says("1.0 +PROJECT")
    s.d.quit()
    s.d = s.box.duet("ins.it")
    s.keys("f4 f4 f7").says("1.0 +(SAMPLES|IT INSTRUMENTS)")
    s.d.quit()
    conf = os.path.join(s.box.home, ".config", "duet")
    with open(os.path.join(conf, "keys.zon"), "w") as f:
        f.write('.{ .name = "mine", .page_song = "f3" }')
    s.d = s.box.duet("ins.it")
    s.keys("f4 f4 f8 up up up up right right down").says(r"KEYS: SID-Wizard's", row=-2)  # the choice stays
    s.keys("sright").says(r"KEYS: your own file", row=-2).keys("f3").says("1.0 +SONG")
    s.keys(to_keys + " sright").says(r"KEYS: Impulse Tracker's", row=-2)
    s.d.quit()
    s.d = s.box.duet("--keys", "sidwizard", "ins.it")
    s.keys("f4 f4 f5").says("1.0 +PATTERN +EDIT")
    return "both layouts, one's own, the next start, --keys sidwizard"


@case
def export_sid(home):
    """[ EXPORT .SID ]: a duet at 136, a module, a co-play; the name, the file that is there, a refusal."""
    s = Desk(home, "tune.swm")
    b = s.box
    made = lambda name: open(b.path(name), "rb").read()  # noqa: E731

    def go(d, keys, *wants, row=None):
        d.keys(keys)
        for want in wants:
            d.see(want, row)

    def same(name, song):
        """The button's file is the command's."""
        out = b.path("cli.sid")
        subprocess.run([pd.BIN, "--export-sid", out, b.path(song)], check=True, capture_output=True)
        if made(name) != made("cli.sid"):
            raise Fail(f"{name}: the button and --export-sid write two files")
        os.remove(out)

    # a module: the button beside EXPORT WAV, the song's name in the dialog
    to_wav = "f12" + " up" * 16 + " down" * 5
    dialog, line = r"── EXPORT \.SID: name\.sid ──", r"▸.EXPORT \.SID: "
    d = s.d
    go(d, to_wav, r"▸.EXPORT WAV", r"\[ EXPORT WAV \][ ▄]+\[ EXPORT \.SID \]")
    go(d, "right", line + "the module")
    go(d, "enter", dialog, r"❯ tune")
    go(d, "esc", line)
    if os.path.exists(b.path("tune.sid")):
        raise Fail("ESC wrote a file")
    go(d, "enter enter", r"── EXPORTED tune\.sid ──", r"1 SID, 8580, \d+ bytes, 50 Hz", "Hermit's SID-Wizard")
    same("tune.sid", "tune.swm")
    # the box waits for ENTER, and a second time the dialog asks
    go(d, "down enter enter", dialog)
    was = os.stat(b.path("tune.sid")).st_mtime_ns
    go(d, "enter", r"tune\.sid EXISTS - ENTER overwrites")
    if os.stat(b.path("tune.sid")).st_mtime_ns != was:
        raise Fail("it did not ask")
    go(d, "enter", r"── EXPORTED tune\.sid ──")
    d.quit()

    # a duet at 136, with a chip, DUST and DUSK on
    song = bytearray(made("rack.it"))
    song[0x33] = 136
    open(b.path("rack.it"), "wb").write(song)
    d = b.duet("rack.zon")
    go(d, to_wav, r"\[ EXPORT WAV \][ ▄]+\[ EXPORT \.SWM \][ ▄]+\[ EXPORT \.SID \]")
    go(d, "right right", line + "the SID columns")
    go(d, "enter enter", r"── EXPORTED rack\.sid ──", r"136 BPM = 54\.40 Hz")
    same("rack.sid", "rack.zon")
    head = made("rack.sid")
    if head[0x0A:0x0C] != b"\x0f\xf3" or head[0x12:0x16] != b"\xff" * 4:
        raise Fail("no start of its own for 136 BPM")
    d.quit()

    # too slow for a C64: said at once, and no dialog
    song[0x33] = 33
    open(b.path("slow.it"), "wb").write(song)
    open(b.path("slow.zon"), "w").write(RACK.replace("rack.it", "slow.it"))
    d = b.duet("slow.zon")
    go(d, to_wav + " right right enter", r"NO \.SID: 33 BPM, and a C64 counts no slower than 38")
    if re.search(dialog, d.text()):
        raise Fail("a dialog for a song that cannot be one")
    d.quit()

    # a co-play: its module. An .it alone has no SID half and no button
    d = b.duet("ins.it", "tune.swm")
    go(d, to_wav + " right", line + "the module")
    go(d, "enter", r"❯ tune")
    go(d, "bksp " * 4 + "c o enter", r"── EXPORTED co\.sid ──", "NOT in the file: SAMPLES")
    if made("co.sid")[:4] != b"PSID":
        raise Fail("co.sid is no .sid")
    d.quit()
    d = b.duet("ins.it")
    go(d, to_wav, r"▸.EXPORT WAV")
    if ".SID ]" in d.text():
        raise Fail("a button for a song without a SID half")
    return "a module, a duet at 136, a co-play, the file that is there, too slow, no SID half"


@case
def help_on_one_screen(home):
    number = re.search(r'STRING = "([^"]+)"', open(os.path.join(pd.ROOT, "src/version.zig")).read()).group(1)
    exes = [pd.BIN] + [e for e in [pd.BIN + "-gui"] if os.path.exists(e)]

    def said(*args):
        out = [subprocess.run([e, *args], capture_output=True, text=True) for e in exes]
        if any(o.returncode or o.stderr or o.stdout != out[0].stdout for o in out):
            raise Fail(f"{args}: {[(o.returncode, o.stderr[:80]) for o in out]}, or the two exes differ")
        return out[0].stdout

    short, full = said("--help"), said("--help", "all")
    lines = short.splitlines()
    if len(lines) > 22 or max(map(len, lines)) > 80:
        raise Fail(f"{len(lines)} lines, {max(map(len, lines))} columns")
    for want in ("▄▄▄", f"v{number}", "song.it", "tune.swm", "inst.swi", "project.zon", "--play", "--render", "writes over",
                 "--seconds", "--stems", "--scheme", "--version"):
        if want not in short:
            raise Fail(f"no {want} in the short help")
    if lines[-1] != "duet --help all shows everything" or said("-h") != short or said("-h", "all") != full:
        raise Fail("the last line, or -h is not --help")
    if len(full.splitlines()) < 190 or "--gui-shot" not in full or f"v{number}" not in full:
        raise Fail("--help all is not the whole list")
    for args in ("-v",), ("--version",), ("--play", "-v"), ("x.it", "--version", "--help"):
        if said(*args) != f"duet {number}\n":
            raise Fail(f"{args} says {said(*args)!r}")
    for args in ("--page",), ("--page", "nope"), ("--nope",):
        err = subprocess.run([pd.BIN, *args], capture_output=True, text=True)
        if err.returncode != 2 or "`duet --help all`" not in err.stderr:
            raise Fail(f"{args}: {err.stderr}")
    return f"{len(lines)} lines, {max(map(len, lines))} columns; -v; {len(exes)} exe(s)"


# ------------------------------------------------------- OPEN, one line a song

def songs(home, name="x"):
    """A bare DUET in a folder `songs`: two projects with their `.it`, one that
    plays the other's, one that is cut short, and what a Desk has."""
    s = Desk(home, name=name)
    b = s.box
    for stem, it in ("clockwork-lullaby", "clockwork-lullaby.it"), ("clock-mix", "clockwork-lullaby.it"), ("torn", None):
        with open(b.path(stem + ".zon"), "w") as f:
            f.write(RACK.replace("rack.it", it) if it else RACK[:200])
        shutil.copyfile(b.path("rack.it"), b.path(stem + ".it"))
    s.keys("^o").d.see("OPEN: FILE", None)
    return s


def listed(d):
    """The dialog's rows: the name with what stands beside it."""
    rows = d.rows()
    x, y = next(m.span() for m in (re.search("╭── OPEN: .*?╮", r) for r in rows) if m)
    rows = [re.fullmatch(r" +(\S+\.\w+(?: \+ \.it)?) +\d+[kM]? ", r[x + 1 : y - 1]) for r in rows]
    return [m.group(1) for m in rows if m]


@case
def open_lights_the_first_hit(home):
    """Three DOWN before a name is typed, and it is the project all the same."""
    for i, walk in enumerate(("", "down down down ", "end ", "down c bksp down down down ")):
        s = songs(home, f"w{i}")
        s.keys(walk + "c l o c k w enter").d.see(r"OPENED clockwork-lullaby\.zon")
        s.d.quit()
    s = songs(home, "typed").keys("down down down c l o c k w . i t enter")
    s.d.see(r"OPENED clockwork-lullaby\.it - clockwork-lullaby\.zon is the whole song")
    # out of a folder the light is on that folder, and a letter is the first hit's
    s.keys("^o bksp").d.see(r"DIR \S+ \S*/typed ", None)
    s.keys("enter").d.see(r"DIR \S+ \S*/songs ", None)
    s.keys("bksp s o n g s enter").d.see(r"DIR \S+ \S*/songs ", None)
    return "after no DOWN, three, END, a letter taken back; `.it` typed; out of a folder"


@case
def open_one_line_a_song(home):
    hint = r"type \.it for the \.it files"
    s = songs(home)
    want = ["bass-drum.swi", "clock-mix.zon", "clock-mix.it", "clockwork-lullaby.zon + .it", "ins.it", "kick.wav", "patches.zon + .it",
            "rack.zon + .it", "torn.zon", "torn.it", "tune.swm"]
    if listed(s.d) != want:
        raise Fail(f"{listed(s.d)}")
    s.d.see(hint, None)
    for typed, want, says in (
        ("t o r n", ["torn.zon", "torn.it"], False),
        ("bksp " * 4 + "r a c k", ["rack.zon + .it"], True),
        (". i t", ["rack.it"], False),
        ("bksp", [], True),  # `rack.i`, on the way there
        ("bksp " * 6 + ". I T", ["ins.it", "rack.it", "torn.it", "clock-mix.it", "patches.it", "clockwork-lullaby.it"], False),
    ):
        s.keys(typed)
        if sorted(listed(s.d)) != sorted(want) or bool(re.search(hint, s.d.text())) != says:
            raise Fail(f"{typed}: {listed(s.d)}")
    # a dialog for parts lists every file it did
    s.keys("esc f4 ^p i m p o r t enter").d.see("IMPORT FROM", None)
    if "rack.it" not in listed(s.d) or re.search(hint, s.d.text()):
        raise Fail(f"IMPORT: {listed(s.d)}")
    s.d.quit()
    old = nl.ct.ROWS, nl.ct.COLS
    nl.ct.ROWS, nl.ct.COLS = 24, 80
    try:
        s = songs(home, "narrow")
        s.d.see(hint, None)
        if "clockwork-lullaby.zon + .it" not in listed(s.d):
            raise Fail(f"80 x 24: {listed(s.d)}")
    finally:
        s.d.quit()
        nl.ct.ROWS, nl.ct.COLS = old
    return "what is left out, what says so, `.it` typed, IMPORT, 80 x 24"


# --------------------------------------------------------------- no sound card

@case
def no_sound_card(home):
    """DUET_NO_CARD: a machine without one (ma_shim.c)."""
    env = {**os.environ, "DUET_NO_CARD": "1", "HOME": home}
    out = subprocess.run([pd.BIN, "--audio-test"], env=env, capture_output=True, text=True, timeout=20)
    if out.returncode != 1 or "audio: no sound device" not in out.stderr or "OK" in out.stderr:
        raise Fail(f"--audio-test: {out.returncode}, {out.stderr}")
    os.environ["DUET_NO_CARD"] = "1"
    try:
        s = Desk(home, "rack.zon", first="f2")
    finally:
        del os.environ["DUET_NO_CARD"]
    s.d.see(r"■ KITTY ON  AUDIO OFF$", timeout=8)
    for key in "f5", "f6", "f7":
        s.keys(key, r"■ NO SOUND DEVICE: nothing can play - EXPORT WAV still writes the song")
    # an edit, a jam, a chip more, and back
    s.keys("+ z").cell("CH01", 0, "C-4 01 ··· ···").keys("space z x c space")
    s.keys("^z", "undo").cell("CH01", 0, "··· ·· ··· ···")
    s.field("off > 8580 > 6581")
    s.keys("down enter", r"SID 2 ON").keys("enter enter", r"SID 2 (off|OFF)").keys("f4 bksp", "CLEARED").keys("^z", "undo").keys("^s", "SAVED rack.zon")
    # both bounces, and it ends
    s.d.keys("^e").see("EXPORT AUDIO", None)
    s.d.keys(("down " * 12 + "enter")).see("BOUNCED", None, 30)
    s.d.keys("enter f2 ^b").see(r"WRITE P\w\w", None, 10)
    s.keys("esc")
    if not any(f.endswith(".wav") and f != "kick.wav" for f in os.listdir(s.box.dir)):
        raise Fail("EXPORT WAV wrote nothing")
    s.keys("esc").d.see(r"REALLY QUIT\?", None)
    s.d.pump(0.2)
    t0 = time.time()
    os.write(s.d.fd, b"y")
    while (end := os.waitpid(s.d.pid, os.WNOHANG)) == (0, 0):
        if time.time() - t0 > 3:
            raise Fail("it does not end")
        try:
            s.d.pump(0.03)
        except Fail:
            pass  # its last words are read
    nl.Duet.live.remove(s.d)
    os.close(s.d.fd)
    if end[1]:
        raise Fail(f"it ended with {end[1]}")
    return "AUDIO OFF, play says why, edits, both bounces, the quit"


# ------------------------------------------------------ ALT and an arrow jump

LONG_IT = "gallery/it/breakingthrough.it"  # 43 orders, 14 I##, 21 P##
LONG_SW = "tests/corpus/swm/congabeat.swm"  # over 50 rows a track
TO_WF = "home" + " down" * 5  # from an S##'s first field to its first table's first row

# a list: the song, the way in, how to its first row (from anywhere in it) and
# to its last one, None = it has more rows than one walks here
LISTS = {
    "pattern": ("rack.zon", "f2", "home", "end"),
    "pattern-in-jam": ("rack.zon", "f2 space", "home", "end"),
    "pattern-of-a-tune": ("tune.swm", "f2", "home", "end"),
    "orders": (LONG_IT, "sf2", "home", "end"),
    "channels": (LONG_IT, "sf2 right", "home", "end"),
    "swm-song": (LONG_SW, "sf2", "home", "end"),
    "tempo-pane": ("tune.swm", "sf2 aright home 5" + " ins" * 14, "home", "end"),
    "list-of-samples": (LONG_IT, "f4 f4", "home", None),
    "list-of-instruments": (LONG_IT, "f4", "home", None),
    "list-of-sid": ("rack.zon", "f4 f4", "home", "pgdn " * 4),
    "list-of-a-bank": ("tune.swm", "f4", "home", "pgdn " * 4),
    "list-of-dust": ("rack.zon", "f4 f4 f4", "home", "pgdn " * 4),
    "list-of-dusk": ("rack.zon", "f4 f4 f4 f4", "home", "pgdn " * 4),
    "sid-table": ("tune.swm", "f4 enter " + TO_WF + " ins" * 14, TO_WF, "adown " * 4),
    "chord": ("tune.swm", "f4 enter " + TO_WF + " right" * 9 + " down" + " ins" * 14, "home", "end"),
    "map": ("ins.it", "f4 enter up right down", "home", "adown " * 16),
    "envelope": ("tests/corpus/inst/pitch-scale.it", "f4 enter up right right right right down", "up " * 30 + "down", "adown " * 5),
    "dust-table": ("rack.zon", "f4 f4 f4 enter up right down down down down down" + " enter" * 14, "home", "adown " * 5),
    "dusk-table": ("rack.zon", "f4 f4 f4 f4 enter up right down down down down down" + " enter" * 14, "home", "adown " * 5),
    "dust-macro": ("rack.zon", "f4 f4 f4 enter up right right right down", "aup " * 3, "adown " * 3),
    "dusk-macro": ("rack.zon", "f4 f4 f4 f4 enter up right right right down", "aup " * 3, "adown " * 3),
    "dialog": ("rack.zon", "^o", "home", "end"),
    "commands": ("rack.zon", "f2 ^p", "home", "end"),
    "effects": ("rack.zon", "f2 + right right right enter", "home", "end"),
    "help": (LONG_IT, "f2 ?", "home", "end"),
    "history-of-undo": ("rack.zon", "f2 + z s x d c v g b h n j m z s x d c v g b h n ^u", "up " * 40, "down " * 40),
    "kinds-of-entry": ("tune.swm", "sf2 end enter", "home", "end"),
    "import": ("rack.zon", "f4 ^p i m p o r t enter t u n e . s w m enter", "home", "end"),
}


def picture(d):
    """Every cell under the two lines on top, once they rest: its character, and
    whether a cursor or a bar lights it. A cursor blinks, the glow fades and the
    meters fall, so no shade counts, and no block."""
    def cell(c, bg):
        block = "\u2580" <= c <= "\u259f"
        return " " if block else c, bool(bg) and not block and max(map(int, bg.split(";"))) >= 50

    def look():
        return [[cell(c, bg) for c, (_, bg) in zip(g, i)] for g, i in zip(d.grid[2:], d.ink[2:])]
    was = None
    for _ in range(40):
        d.pump(0.05)
        now = look()
        if now == was:
            return now
        was = now
    raise Fail("the screen does not come to rest")


def moved(d, was):
    """The picture after a key that changes something. On a busy machine DUET
    draws later than two looks take, and `was` would count as the answer."""
    now = was
    for _ in range(10):
        now = picture(d)
        if now != was:
            break
    return now


def at_once(d, keys):
    """All of them in one write, as a held key's are in one frame."""
    os.write(d.fd, b"".join(pd.keybytes(k, d.answered) for k in keys.split()))
    return d


def differ(a, b):
    """The first cells that are not the same: row, column, the one and the other."""
    return [(y + 2, x, m, n) for y, (p, q) in enumerate(zip(a, b)) for x, (m, n) in enumerate(zip(p, q)) if m != n][:3]


def jumps_in(place):
    def run(home):
        song, go, first, last = LISTS[place]
        if "/" in song:
            shutil.copyfile(os.path.join(pd.ROOT, song), os.path.join(home, os.path.basename(song)))
            song = os.path.join(home, os.path.basename(song))
        s = Desk(home, song)
        for i in range(30):  # a long folder
            shutil.copyfile(os.path.join(COR, "inst/notemap-split.it"), os.path.join(s.box.dir, f"song{i:02}.it"))
        d = s.keys(go).d

        def after(keys, at=""):
            """The picture after these keys, pressed on this row."""
            for k in first, at:  # frames of their own: a list scrolls once a frame
                at_once(d, k).pump(0.05)
            at_once(d, keys)
            return picture(d)

        def same(what, at, jump, steps):
            a, b = after(jump, at), after(steps, at)
            if a != b:
                raise Fail(f"{what}: {differ(a, b)}")

        if after("down") == after(""):
            raise Fail("DOWN shows nothing: is this a list?")
        same("ALT+UP on the first row", "", "aup", "")
        same("ALT+DOWN from the first row", "", "adown", "down " * 8)
        same("a held one", "", "adown repadown", "adown adown")
        same("ALT+UP from row 5", "down " * 5, "aup", "up " * 5)
        same("ALT+UP from row 11", "down " * 11, "aup", "up " * 8)
        if last:
            same("ALT+DOWN on the last row", last, "adown", "")
            same("ALT+UP from the last row", last, "aup", "up " * 8)
            same("ALT+DOWN three above it", last + " up up up", "adown", "down " * 3)
        return "8 at once, from the first row, the middle and the last"
    return run


for _p in LISTS:
    CASES["jump-" + _p] = jumps_in(_p)


@case
def jump_grows_a_block(home):
    """A mark follows, and its line of numbers is the one of eight DOWNs."""
    s = Desk(home, "rack.zon").keys("f2 home down down alt+b")
    at_once(s.d, "adown adown aup")
    s.keys("enter alt+c", r"COPIED\w* .*9 ROWS|9 ROWS")
    s.keys("esc home alt+b").keys("adown right right right right right down enter alt+c", r"\D10 ROWS")
    return "nine rows down from the third, ten from the first"


@case
def jump_while_it_plays(home):
    """The song plays on, and where the cursor is one sees by what it writes."""
    s = Desk(home, "rack.zon").keys("f2 f5 ^f + home")
    s.keys("adown adown aup z").keys("up up up up up up adown x f8")
    rows = [r for r in range(32) if re.search(r"^ *\w\w [A-G]", s.d.rows()[4 + r])]
    if rows != [8, 11]:
        raise Fail(f"the notes are in rows {rows}, not 8 and 11")
    return "8 + 8 - 8, and 8 more after six up"


@case
def envelope_lines(home):
    """From the instrument's first page into its envelopes: DOWN onto the line, ENTER, a node typed."""
    s = Desk(home, "ins.it").keys("f4", "I## IT INSTRUMENTS")
    s.keys("right " + "down " * 6)
    s.d.see(r"ENTER opens the nodes +e on/off", None)
    s.d.see(r"VOLUME ENVELOPE: (on|off), \d+ nodes - ENTER opens them", None)
    was = re.search(r"VOL-ENV +(ON|--)", "\n".join(s.d.rows())).group(1)
    s.keys("e")
    now = re.search(r"VOL-ENV +(ON|--)", "\n".join(s.d.rows())).group(1)
    if now == was:
        raise Fail(f"e on VOL-ENV: it stays {was}")
    s.keys("down down").d.see(r"PITCH ENVELOPE: ", None)
    s.keys("enter").d.see(r"SH\+arrows drag +ENTER \+node", None)
    s.keys("right 7").d.see(r" 00[^0-9A-F]+0[^0-9A-F]+7\b", None)
    s.keys("^z ^z")
    return "e, ENTER, a value typed"


@case
def held_arrows(home):
    """A held arrow goes on moving the cursor, on every page that has one."""
    pages = {"PROJECT": "f12", "SONG": "f11 n n n n n n", "MIXER": "sf4", "MIXER FX": "sf4 tab", "INSTRUMENTS": "f4", "PATTERN": "f2"}

    def at(s):
        """Where the cursor is: the cells as bright as it is, a button's are darker."""
        picture(s.d)
        return [(y, x) for y, r in enumerate(s.d.ink[2:]) for x, (_, bg) in enumerate(r) if bg and max(map(int, bg.split(";"))) >= 100]
    stuck = []
    for name, go in pages.items():
        s = Desk(home, "rack.zon", name=name.replace(" ", "-")).keys(go)
        for held, back in ("down", "up"), ("up", "down"):
            s.keys((back + " ") * 9)
            seen = [at(s.keys(k)) for k in (held, "rep" + held, "rep" + held)]
            if seen[0] == seen[1] or seen[1] == seen[2]:
                stuck.append(f"{name} {held.upper()}")
        s.d.quit()
    if stuck:
        raise Fail("held, and it stands: " + ", ".join(stuck))
    return f"{len(pages)} pages, DOWN and UP"


@case
def octave_like_sid_wizard(home):
    """An S##'s OCTAVE is a sign and one digit: typed, turned and stepped in whole octaves."""
    s = Desk(home, "tune.swm").keys("f4 enter down down " + "right " * 4).d
    s.see(r"OCTAVE +-3(?!\d)", None)
    s.see(r"3 octaves down - 0-7 type it", None)
    for keys, shows in ("enter", r"\+3"), ("2", r"\+2"), ("- 1", "-1"), ("shift+=", r"\+1"), ("sright", r"\+2"), ("sup", r"\+3"), ("0", "0"), ("sleft", "-1"), ("0 -", "-0"), ("4", "-4"):
        s.keys(keys).see(rf"OCTAVE +{shows}(?!\d)", None)
    s.keys("8").see(r"OCTAVE goes from -7 to \+7")
    s.keys("^z").see(r"OCTAVE +-3(?!\d)", None)
    return "typed, turned, stepped, and ^Z"


@case
def plus_on_a_us_keyboard(home):
    """kitty tells `+` as `=` with SHIFT: a mark on both order lists, an octave in a chord. The
    key without SHIFT is the same mark, in a chord it is nothing. And DEL on the row that ends a track names the key that changes it."""
    for n, key in enumerate(("shift+=", "=")):
        s = Desk(home, "ins.it", name=f"it{n}").keys("f11 " + key)
        s.d.see(r"00 +\+\+\+", None)
        s.d.quit()
        s = Desk(home, "tune.swm", name=f"swm{n}").keys("f11 down").d
        s.see(r"\b01 +13 +15 +14", None)
        s.keys(key).see(r"\b01 +-- +15 +14", None)
        if n == 0:
            s.quit()
    s.keys("^z end del").see(r"the last row stays - '-' makes it an END, or DEL a row above it")
    s.keys("-").see(r"\b14 +END +J00 +J00", None)
    s.keys("del").see(r"the last row stays - 'j' makes it a JUMP, or DEL a row above it")
    s.keys("u").see(r"SUBTUNE JUMP - the track goes on in the subtune", None)
    s.keys("j").see(r"(?<!SUBTUNE )JUMP - the orderlist loops to this position", None)
    s.quit()
    s = Desk(home, "tune.swm", name="chord").keys("f4 enter " + "down " * 7 + "right " * 12).d
    s.see(r"\b00 +FB +-5 st", None)
    s.keys("shift+=").see(r"\b00 +07 +\+7 st", None)
    s.keys("-").see(r"\b00 +FB +-5 st", None)
    return "SONG, SWM SONG and a chord take it, the lists take = as well; DEL says - and j"


# ... and where there is no list, ALT+DOWN is DOWN and ALT+UP is UP
FORMS = {
    "mixer": "sf4", "mixer-fx": "sf4 tab", "export": "^e", "length": "f2 l", "subtune-line": "sf2 home up",
    "sample": "f4 enter", "sid-header": "f4 f4 enter", "voice": "f4 f4 f4 enter",
    "mod": "f4 f4 f4 enter up right right down", "mod-of-dusk": "f4 f4 f4 f4 enter up right right down",
}


def one_field(form):
    def run(home):
        song = "tune.swm" if form == "subtune-line" else "rack.zon"

        def walk(*keys):
            """In a session of its own, under one name: the page prints the path."""
            s = Desk(home, song).keys(FORMS[form])
            seen = [picture(s.d)]
            for k in keys:
                seen.append(moved(at_once(s.d, k), seen[-1]))
            s.d.quit()
            shutil.rmtree(s.box.home)
            return seen

        keys = ["down", "down", "up"][: 1 if form == "subtune-line" else 3]  # under that line is a list
        jumps, steps = walk(*("a" + k for k in keys)), walk(*keys)
        if jumps != steps:
            n = [a == b for a, b in zip(jumps, steps)].index(False)
            raise Fail(f"key {n}: {differ(jumps[n], steps[n])}")
        return "one field a key"
    return run


for _f in FORMS:
    CASES["no-jump-" + _f] = one_field(_f)


@case
def names_take_capitals(home):
    """kitty tells a capital as the small letter with SHIFT. A song's name takes both, a SID-Wizard
    tune's is capitals whatever is typed, as a patch's; a sample's name takes both as well."""
    def typed(s, keys):
        at_once(s.d, "enter " + "bksp " * 26 + keys + " enter")
        return s.d

    s = typed(Desk(home, "ins.it", name="it").keys("f12 up up up up"), "shift+d a r k space shift+m 4 shift+1")
    s.see(r"SONG Dark M4! ", None)
    s.quit()
    d = Desk(home, "tune.swm", name="swm").keys("f12 up up up up")
    typed(d, "shift+d a r k").see(r"NAME\W+DARK\W", None)
    s = typed(d.keys("down"), "m 6 4")
    s.see(r"AUTHOR\W+M64\W", None)
    s.quit()
    s.quit()
    s = Desk(home, "rack.zon", name="rack").keys("f4 enter")
    typed(s, "shift+k i c k").see(r"NAME\W+Kick\W", None)
    typed(s.keys("esc f4 f4 enter"), "shift+a c i d").see(r"NAME\W+ACID\W", None)
    return "Dark M4! in an .it, DARK and M64 in a .swm, Kick on a sample, ACID on a D##"


@case
def project_from_heading_to_heading(home):
    """ALT+DOWN: SETUP's first chip, the first recent file, and there it stays. ALT+UP: the heading
    one stands under, then the one above. An open name keeps its field."""
    d = Desk(home, "rack.zon").keys("f12 up up up up up up").d
    for key, says in ("adown", "MODEL|SID 1|6581|8580"), ("adown", "ENTER"), ("adown", "ENTER"):
        d.keys(key).see("▸.*(" + says + ")", None)
    stands = [r for r in d.rows() if "▸" in r]
    d.keys("aup").see("▸.*(MODEL|SID 1|6581|8580)", None)
    d.keys("down down down aup").see("▸.*(MODEL|SID 1|6581|8580)", None)
    d.keys("aup")
    top = [r for r in d.rows() if "▸" in r]
    d.keys("aup")
    if [r for r in d.rows() if "▸" in r] != top or top == stands:
        raise Fail(f"ALT+UP on the first field: {top} {stands}")
    d.keys("enter adown shift+x enter").see(r"SONG m7 hybrid demoX ", None)
    return "SONG, SETUP, FILES and back"


@case
def where_am_i(home):
    """The label in the top line names the list one is on, always in the same column. The big name
    comes when the place changes, not at the start, and goes by itself or by a key."""
    d = Desk(home, "rack.zon").d
    big = lambda: any("┏━" in r for r in d.rows())
    if big():
        raise Fail("the start has a big name")
    d.keys("f4")
    seen = []
    for _ in range(4):
        at_once(d, "f4")
        d.pump(0.25)
        up = big()
        d.pump(1.1)
        if not up or big():
            raise Fail(f"the big name: after a quarter of a second {up}, after another 1.1 s {big()}")
        seen.append(re.match(r" DUET 1\.0 {3}(.+?)  ", d.rows()[0]).group(1))
    if sorted(seen) != ["DUSK", "DUST", "SAMPLES", "SID"]:
        raise Fail(f"the lists call themselves {seen}")
    at_once(d, "f2")
    d.pump(0.2)
    d.keys("down").pump(0.2)
    if big():
        raise Fail("a key that goes nowhere leaves the big name up")
    d.see(r"1\.0 +PATTERN +EDIT", None)
    return "SAMPLES, SID, DUST, DUSK, each big for a moment"


@case
def project_recent_files(home):
    """CTRL+P lists the recent files. Typing filters, ENTER opens, with unsaved work it asks. It
    opens on the song before, so the same two keys go back and forth."""
    s = Desk(home, "ins.it").keys("f12 ^p")
    d = s.d
    d.see("RECENT FILES", None)
    d.see(r"ins\.it +open now +IT SONG", None)
    d.keys("z z").see("nothing matches", None)
    d.keys("bksp bksp shift+i n s").see(r"/Ins +ENTER opens", None)
    d.see(r"ins\.it +open now", None)
    d.keys("esc")
    if "RECENT FILES" in "\n".join(d.rows()):
        raise Fail("ESC leaves it open")
    d.keys("up up up up enter x enter ^p enter").see(r"SAVE.*DON'T SAVE", None)
    d.quit()
    s = Desk(home, "ins.it", name="two").keys("f12")
    s.d.quit()
    s.d = s.box.duet("rack.zon")
    s.keys("f8 f8 f12")
    for name in "ins", "rack", "ins":
        s.keys("^p enter").keys("f12").d.see(r"(IT SONG|PROJECT)\W+" + name, None)
    return "a list, a filter, ENTER, ESC, the question, and back and forth"


@case
def jump_not_through_the_logo(home):
    """The logo of a bare start takes one key, and the cursor has not moved."""
    s = Desk(home, first="")
    s.d.pump(0.3)
    for says in "OPEN: a project", ".*off > 8580 > 6581":  # the second is the jump, to SETUP
        at_once(s.d, "adown").see("▸." + says, None)
    return "the first key ends it, the second is the jump"


@case
def jump_in_any_layout(home):
    """A layout file that has IT CHANNELS on the two keys, as every copy of the old
    impulse.zon: it loads and they jump. On any other key it does what it did."""
    f = os.path.join(home, "keys.zon")
    with open(f, "w") as out:
        out.write('.{ .name = "old", .stop = "f8", .it_chans_more = "alt+up,ctrl+f7", .it_chans_less = "alt+down" }')
    s = Desk(home, "rack.zon", "--keys", f).keys("f2 + home adown z")
    s.cell("CH01", 8, "C-4 01 ··· ···").says(no="IT CHANNELS")
    s.keys("cf7", r"IT CHANNELS 3$").keys("?").d.see(r"\^F7 +one IT channel more", None)
    return "it loads, they jump, CTRL+F7 is IT CHANNELS"


# ------------------------------------------------------- the first five minutes

class Stranger:
    """A DUET that has never been started here: an empty HOME, no DUET_NO_WELCOME, and
    where asked for another binary, folder, size or program argument."""

    def __init__(self, home, *args, cwd="/", size=(40, 150), bin=None):
        self.home = home
        os.makedirs(home, exist_ok=True)
        old = nl.ct.ROWS, nl.ct.COLS, pd.BIN
        os.environ.pop("DUET_NO_WELCOME", None)
        nl.ct.ROWS, nl.ct.COLS = size
        pd.BIN = bin or pd.BIN
        try:
            self.d = Duet(home, *args, per=0.12, cwd=cwd)
        finally:
            os.environ["DUET_NO_WELCOME"] = "1"
            nl.ct.ROWS, nl.ct.COLS, pd.BIN = old

    def up(self):
        return "WELCOME TO DUET" in self.d.text()

    def config(self):
        f = os.path.join(self.home, ".config/duet/config.zon")
        return open(f).read() if os.path.exists(f) else ""


NAMES = {  # what the welcome has to say in each layout, by its heading
    "impulse": ("HEAR IT    CTRL+O open a song     F5 play     F8 stop",
                "LOOK       F2 PATTERN   F3 SAMPLES   F4 INSTRUMENTS   F12 PROJECT"),
    "sidwizard": ("HEAR IT    CTRL+O open a song     F1 play     F4 stop",
                  "LOOK       F5 PATTERN     F7 INSTRUMENTS     F8 PROJECT"),
}


@case
def welcome(home):
    """The first start of a fresh home folder, in both layouts, narrow and wide: once, whatever
    closed it, and again from CTRL+P. `^C` and `q` ask over it, its own keys do what it says."""
    n = 0
    for layout, lines in NAMES.items():
        for size in (24, 80), (40, 150):
            n += 1
            h = os.path.join(home, f"h{n}")
            s = Stranger(h, "--keys", layout, size=size)
            d = s.d
            if s.up():
                raise Fail("it does not wait for the logo")
            d.keys("space")  # any key skips the logo
            d.see("WELCOME TO DUET", None)
            for l in lines + ("CHANGE IT  ARROWS walk     SHIFT+ARROWS change a value",
                              "PLAY IT    SPACE  the keys are a piano, SPACE again: they type",
                              "LOST?      CTRL+P all you can do here   ? all the keys   CTRL+Z undo",
                              "OPEN A SONG", "START EMPTY"):
                if l not in d.text():
                    raise Fail(f"{layout} {size}: no line `{l}`")
            if ("SAMPLES " in lines[1]) != (layout == "impulse"):
                raise Fail("SAMPLES")
            if ".welcomed = true" not in s.config():
                raise Fail(f"config.zon does not know it: {s.config()}")
            # ^C asks in front of it, NO is back in it
            d.keys("^c").see(r"REALLY QUIT\?", None)
            d.keys("esc")
            d.pump(0.3)
            if not s.up() or "REALLY QUIT" in d.text():
                raise Fail("NO does not lead back to it")
            if n == 1:
                d.keys("esc")
            elif n == 2:
                d.keys("right enter")
            elif n == 3:
                d.keys("q").see(r"REALLY QUIT\?", None)
                d.keys("esc")
            else:
                d.keys("f5").see("PATTERN", 0)  # SID-Wizard's own key for the page it names
            d.pump(0.3)
            if s.up():
                raise Fail("it does not close")
            d.quit()
            # the second start is quiet, and CTRL+P has it
            s = Stranger(h, "--keys", layout, size=size)
            s.d.keys("space").pump(0.4)
            if s.up():
                raise Fail("the second start shows it again")
            s.d.keys("^p").see(r"WELCOME", None)
            s.d.keys("w e l c enter").see("WELCOME TO DUET", None)
            s.d.keys("tab enter").pump(0.2)
            if s.up() or "OPEN: FILE" in s.d.text():
                raise Fail("TAB does not go to START EMPTY")
            s.d.quit()
    # the logo goes by itself, too
    s = Stranger(os.path.join(home, "waits"))
    s.d.see("WELCOME TO DUET", None, 9)
    return "4 first starts, 4 second ones, and one that waited"


@case
def welcome_stays_away(home):
    """A song named, --play, a page asked for, and a start that offers a rescued song: none of
    them shows it, and the next plain start does."""
    song = os.path.join(pd.ROOT, "gallery/songs/trance/clockwork-lullaby.zon")
    for i, args in enumerate(([song], ["--play"], ["--page", "pattern"])):
        s = Stranger(os.path.join(home, f"a{i}"), *args)
        s.d.keys("space").pump(0.5)
        if s.up():
            raise Fail(f"{args}: it is up")
        s.d.quit()
        s = Stranger(s.home)
        s.d.keys("space").see("WELCOME TO DUET", None)
        s.d.quit()
    # a DUET that died with unsaved work, and the start after it
    h = os.path.join(home, "r")
    s = Stranger(h, "--page", "pattern")
    s.d.keys("space f2 z x c")
    if not nl.settle(lambda: os.path.isdir(os.path.join(h, ".local/share/duet/rescue")) and
                     any("song.zon" in f for _, _, f in os.walk(os.path.join(h, ".local/share/duet/rescue"))), 20):
        raise Fail("no rescue copy")
    os.kill(s.d.pid, 9)
    time.sleep(0.3)
    Duet.live.remove(s.d)
    os.waitpid(s.d.pid, 0)
    s = Stranger(h)
    s.d.see("OPEN THE COPY", None, 8)
    if s.up() or "welcomed = true" in s.config():
        raise Fail("it stands beside the offer")
    s.d.keys("esc").pump(0.5)
    if s.up():
        raise Fail("it comes up behind the offer")
    return "a song, --play, a page, the offer"


FIVE = ("trance/clockwork-lullaby.zon trance/clockwork-lullaby.it trance/two-suns-one-sky-banger.zon "
        "trance/two-suns-one-sky-banger.it trance/two-suns-one-sky-banger.swm acid/litmus-jack.zon acid/litmus-jack.it "
        "chiptune/beyond-the-border.zon chiptune/beyond-the-border.it one-sid/strychnine.swm").split()


def package(folder, mac):
    """The program with its songs, as tools/package.sh lays them out; the terminal's DUET stands
    in for the window's."""
    app = os.path.join(folder, "DUET.app/Contents") if mac else os.path.join(folder, "duet-1.0")
    exe, songs = (os.path.join(app, "MacOS"), os.path.join(app, "Resources/songs")) if mac else (app, os.path.join(app, "songs"))
    os.makedirs(exe), os.makedirs(songs)
    shutil.copy2(pd.BIN, os.path.join(exe, "duet"))
    for f in FIVE:
        shutil.copyfile(os.path.join(pd.ROOT, "gallery/songs", f), os.path.join(songs, os.path.basename(f)))
    return os.path.join(exe, "duet"), songs


@case
def enter_enter_f5(home):
    """Out of a package, started from `/` as the Finder does: ENTER on OPEN A SONG, ENTER on the
    first project, F5, and it plays. The first ^O goes to the songs as well, a later one does not."""
    for mac in (True, False) if sys.platform == "darwin" else (False,):
        exe, songs = package(os.path.join(home, "mac" if mac else "zip"), mac)
        h = os.path.join(home, f"h{mac}")
        s = Stranger(h, bin=exe)
        s.d.keys("space").see("WELCOME TO DUET", None)
        s.d.keys("enter").see("OPEN: FILE", None)
        s.d.see(r"beyond-the-border\.zon \+ \.it", None)
        s.d.keys("enter").see(r"OPENED beyond-the-border\.zon")
        s.d.keys("f5").see(r"▶", 0)
        s.d.see(r"ROW 0[4-9]", 1, 8)
        s.d.quit()
        # with START EMPTY: ^O, nothing remembered, the working folder is `/`
        s = Stranger(h + "2", bin=exe)
        s.d.keys("space").see("WELCOME TO DUET", None)
        s.d.keys("esc ^o enter").see(r"OPENED beyond-the-border\.zon")
        s.d.quit()
        # ... from a folder somebody chose it opens there, as ever
        s = Stranger(h + "3", bin=exe, cwd=os.path.join(pd.ROOT, "tests/corpus/swm"))
        s.d.keys("space esc ^o").see("clear-sky.swm", None)
        s.d.quit()
    # a DUET without songs: the dialog as it was
    h = os.path.join(home, "bare")
    s = Stranger(h)
    s.d.keys("space enter").see("OPEN: FILE", None)
    s.d.see(r"DIR ▾ ~ ", None)
    return "an app, a folder, ^O, and without songs"


@case
def songs_of_the_app(home):
    """A song out of the app or from a folder nobody can write to: changed, then SAVE asks where,
    in Documents, under its own name. The files it came from are what they were."""
    if sys.platform == "win32":
        return "not here"
    said = []
    for where in ("app", "closed") if sys.platform == "darwin" else ("closed",):
        for song in "beyond-the-border.zon", "two-suns-one-sky-banger.zon", "strychnine.swm", "litmus-jack.it":
            box = os.path.join(home, where + song)
            exe, songs = package(box, where == "app")
            root = os.path.join(box, "DUET.app") if where == "app" else songs
            whole = lambda: {f: open(os.path.join(d, f), "rb").read() for d, _, fs in os.walk(root) for f in fs}  # noqa: E731
            was = whole()
            if where == "closed":
                for f in os.listdir(songs):
                    os.chmod(os.path.join(songs, f), 0o444)
                os.chmod(songs, 0o555)
            try:
                h = os.path.join(box, "home")
                docs = os.path.join(h, "Documents")
                os.makedirs(docs)
                d = Stranger(h, os.path.join(songs, song), bin=exe).d
                # a note on a row of its own, and the save
                d.keys("f2 end z").pump(0.2)
                stem, ext = os.path.splitext(song)
                d.keys("^s").see(r"came with DUET|nothing can be written")
                d.see(r"SAVE", None)
                d.see(r"DIR ▾ .*Documents", None)
                if stem not in d.text():
                    raise Fail(f"{song}: its name is not in the dialog")
                d.keys("enter").see(r"SAVED", None, 8)
                got = sorted(os.listdir(docs))
                if stem + ext not in got:
                    raise Fail(f"{song}: {got} in Documents")
                # it is the user's own now: another change goes there without a word
                stamp = open(os.path.join(docs, stem + ext), "rb").read(), len(got)
                d.keys("esc f2 end x ^s").pump(0.4)
                d.keys("esc").pump(0.2)
                if "DIR ▾" in d.text() or len(os.listdir(docs)) != stamp[1]:
                    raise Fail(f"{song}: the second save asks again")
                if whole() != was:
                    raise Fail(f"{song}: a file of the package has changed")
                d.quit()
                # a wav goes beside its song, and beside this one that is Documents
                if song == "litmus-jack.it":
                    d = Stranger(h, os.path.join(songs, song), bin=exe).d
                    d.keys("f2 alt+b down down down enter ^b").see(r"WRITE P\w\w", None, 20)
                    d.keys("down down down down enter").see(r"WROTE .*\.wav in Documents", None, 5)
                    d.quit()
                    if not any(f.endswith(".wav") for f in os.listdir(docs)):
                        raise Fail(f"no .wav in Documents: {os.listdir(docs)}")
                # leaving with SAVE asks where as well, and then it ends
                h2 = os.path.join(box, "home2")
                os.makedirs(h2)  # and no Documents in it: the home folder
                d = Stranger(h2, os.path.join(songs, song), bin=exe).d
                d.keys("f2 end z ^c").see(r"SAVE.*DON'T SAVE", None)
                d.keys("left left enter").see(r"DIR ▾ ~ ", None)
                Duet.live.remove(d)
                os.write(d.fd, pd.keybytes("enter", True))
                t0 = time.time()
                while os.waitpid(d.pid, os.WNOHANG) == (0, 0):
                    if time.time() - t0 > 8:
                        raise Fail(f"{song}: SAVE does not end it")
                    try:
                        os.read(d.fd, 1 << 20)
                    except OSError:
                        pass
                if not os.path.exists(os.path.join(h2, song)):
                    raise Fail(f"{song}: not in the home folder: {os.listdir(h2)}")
                if whole() != was:
                    raise Fail(f"{song}: a file of the package has changed")
                said.append(song)
            finally:
                if where == "closed":
                    os.chmod(songs, 0o755)
    return f"{len(said)} songs, their packages untouched"


@case
def f3_is_samples(home):
    """F3 goes to the P## list from every page and out of an editor, and stays there; ^F3 has the
    dialog for a .wav open. A lone module has no samples, and the top line says so."""
    pages = "f2 f11 f12 f4 sf4 sf3".split() + ["f4 enter", "f4 f4", "f4 f4 enter", "sf4 tab"]
    for song in "rack.zon", "ins.it", None, "tune.swm":
        s = Desk(home, *([song] if song else []), name=f"s{song}")
        for page in pages:
            s.keys(page).keys("f3")
            if song == "tune.swm":
                s.says("SAMPLES: a SID-Wizard module has none").d.see(r"W## SWM BANK", 2)
                continue
            s.says(r"P## IT SAMPLES - \w\w of").d.see(r"P## SAMPLES", 2)
            s.keys("f3").says(r"P## IT SAMPLES").d.see(r"P## SAMPLES", 2)  # it stays
            s.keys(page + " cf3").d.see(r"OPEN: INSTRUMENT \(\.wav\)", None)
            s.keys("esc").d.see(r"P## SAMPLES", 2)
        if song == "tune.swm":
            s.keys("cf3")
            if "OPEN:" in s.d.text():
                raise Fail("^F3 opens a dialog in a lone module")
        else:
            s.keys("cf3").keys("k i c k enter", r"IMPORTED kick\.wav -> P\w\w")
        s.d.quit()
    # SID-Wizard's layout plays the pattern with it; a file that has the key keeps it
    s = Desk(home, "rack.zon", "--keys", "sidwizard", name="sw", first="f4")
    s.keys("f3").d.see("[▶●]", 0)
    s.keys("f4 cf3").says("GRID PULSE LINE")
    s.d.quit()
    f = os.path.join(home, "keys.zon")
    with open(f, "w") as out:
        out.write('.{ .pulse_toggle = "f3" }')
    s = Desk(home, "rack.zon", "--keys", f, name="own").keys("f3")
    s.says("GRID PULSE LINE")
    return "10 places in 4 kinds of session, and two other layouts"


@case
def pulse_is_remembered(home):
    """The grid starts quiet. PULSE on the PROJECT page and GRID PULSE in CTRL+P turn it, the next
    start knows it, --pulse is for one run."""
    s = Desk(home, "rack.zon")
    d = s.d
    d.keys("f12" + " up" * 16 + " right right down down down").see("PULSE: the grid lights up", None)
    d.see(r"PULSE\W+OFF", None)
    s.keys("sright", "GRID PULSE LINE").keys("enter", "GRID PULSE CHAR").keys("sright", "GRID PULSE OFF").keys("sleft", "GRID PULSE CHAR")
    d.quit()
    conf = os.path.join(s.box.home, ".config/duet/config.zon")
    if '.pulse = "char"' not in open(conf).read():
        raise Fail(open(conf).read())
    again = lambda *a: s.box.duet("rack.zon", *a)  # noqa: E731
    d = again("--pulse", "line")
    d.keys("f12").see(r"PULSE\W+LINE", None)
    d.quit()
    d = again()
    d.keys("f12").see(r"PULSE\W+CHAR", None)
    d.keys("f2 ^p").see("SIDE OPS", None)
    d.keys("p u l s e").see(r"GRID PULSE", None)
    d.keys("enter").see("GRID PULSE OFF")
    # the list had marked the side to name it, and that is gone with it
    if "MARK" in d.rows()[0] or not nl.settle(lambda: '.pulse = "off"' in open(conf).read()):
        raise Fail("CTRL+P's row is not remembered")
    return "OFF, the ring, config.zon, one run, CTRL+P"


GUI = os.path.join(os.path.dirname(pd.BIN), "duet-gui")


def window(home, keys, *args, cwd=None, exe=None):
    """A script through the window's own keyboard road (a hidden window, a picture nobody looks at)."""
    n = len(keys.split()) * 2 + 60
    r = subprocess.run([exe or GUI, "--gui-shot", str(n), os.path.join(home, "shot.bmp"), "--gui-size", "80x24", "--gui-keys", keys, *args],
                       env={**os.environ, "HOME": home}, cwd=cwd or home, capture_output=True, text=True, timeout=60)
    if r.returncode != 0:
        raise Fail(f"the window: {r.returncode} {r.stderr[-300:]}")


def notes(song, col=0, rows=12):
    """The notes of a channel, off the file."""
    out = subprocess.run([pd.BIN, "--dump-pat", "0", song], capture_output=True, text=True, timeout=20).stdout
    got = [re.findall(r"[A-G][-#]\d|===|~~~|\^\^\^|\.\.\.|···", l) for l in out.splitlines()]
    return [g[col] for g in got if len(g) > col][:rows]


@case
def other_keyboards(home):
    """The window at a German and a French keyboard (`aty=z`: the key where a US one has its Y,
    and it writes z): the piano by the place, ü ö ä and the like as the US key there, a name and
    a letter that is a command by what is written on the key. A US script types the same notes."""
    boards = {
        # one octave down with [, two notes, up with the keypad's *, a third with ALT+PGDN
        "US": ("z y [ z kp* q apgdn m ` 1 ~ . s d", "C-4 A-5 C-3 C-5 B-3 === ^^^ ~~~ ... C#3 D#3"),
        "German": ("atz=y aty=z at[=ü atz=y kp* atq=q apgdn atm=m at`=^ at1=1 sat`=^ at.=. ats=s atd=d", None),
        "French": ("atz=w aty=y at[=^ atz=w kp* atq=a apgdn atm=, at`=² at1=1 sat`=² at.=: ats=s atd=d", None),
    }
    want = boards["US"][1].split()
    for name, (keys, _) in boards.items():
        b = Box(home, name)
        song = b.path("a.it")
        shutil.copyfile(os.path.join(COR, "inst/notemap-split.it"), song)
        window(b.home, "f2 " + keys + " ^s", song, cwd=b.dir)
        got = notes(song, 0, len(want))
        if got != want:
            raise Fail(f"{name}: {got}, wanted {want}")
    # a name takes the letters that are on the keys, and ü none
    b = Box(home, "name")
    song = b.path("a.it")
    shutil.copyfile(os.path.join(COR, "inst/notemap-split.it"), song)
    window(b.home, "f12 up up up up up up enter " + "bksp " * 25 + "atz=y aty=z at[=ü atu=u atq=a enter ^s", song, cwd=b.dir)
    head = open(song, "rb").read()[4:30].rstrip(b"\0 ")
    if head != b"yzua":
        raise Fail(f"the name: {head}")
    # a terminal: the letters as they are written, and the octave's second pair in both layouts
    for layout, page in ("impulse", "f2"), ("sidwizard", "f5"):
        s = Desk(home, "rack.zon", "--keys", layout, name="t" + layout, first=page + " +")
        s.keys("z apgup z apgdn apgdn z")
        for n, note in enumerate(("C-4", "C-5", "C-3")):
            s.cell("CH01", n, note + " 01 ··· ···")
        s.keys("f7" if layout == "sidwizard" else "f4").keys("apgup", "OCTAVE 3")
        s.d.quit()
    return "3 keyboards, 11 rows each, a name, and a terminal in both layouts"


@case
def the_window_says_hello(home):
    """The same first minutes in the window, out of a package: the welcome's buttons, the songs,
    and a save that asks where."""
    exe, songs = package(home, sys.platform == "darwin")
    exe = os.path.join(os.path.dirname(exe), "duet-gui")
    shutil.copy2(GUI, exe)
    was = {f: open(os.path.join(songs, f), "rb").read() for f in os.listdir(songs)}
    h = os.path.join(home, "h")
    os.makedirs(os.path.join(h, "Documents"))
    window(h, "enter enter f2 end z ^s enter", "--page", "welcome", cwd="/", exe=exe)
    got = sorted(os.listdir(os.path.join(h, "Documents")))
    if got != ["beyond-the-border.it", "beyond-the-border.zon"]:
        raise Fail(f"in Documents: {got}")
    if was != {f: open(os.path.join(songs, f), "rb").read() for f in os.listdir(songs)}:
        raise Fail("a song of the package has changed")
    return "ENTER, ENTER, a note, ^S, ENTER"


def run(name):
    home = tempfile.mkdtemp(prefix="first-evening-")
    t0 = time.time()
    try:
        return name, True, CASES[name](home), time.time() - t0
    except Fail as e:
        rows = "\n".join(Duet.live[-1].rows()) if Duet.live and "-v" in sys.argv else ""
        return name, False, f"{e}\n{rows}", time.time() - t0
    finally:
        for d in list(Duet.live):
            d.quit()
        shutil.rmtree(home, ignore_errors=True)


def main(argv):
    if "-h" in argv or "--help" in argv:
        print(__doc__)
        return 0
    only = argv[argv.index("--only") + 1] if "--only" in argv else ""
    jobs = int(argv[argv.index("--jobs") + 1]) if "--jobs" in argv else 6
    names = [n for n in CASES if only in n]
    bad = 0
    with cf.ProcessPoolExecutor(jobs) as pool:
        for name, ok, note, took in pool.map(run, names):
            bad += not ok
            print(f"{'ok  ' if ok else 'FAIL'} {name:24} {took:5.1f} s  {note}", flush=True)
    print(f"{len(names) - bad} of {len(names)} pass")
    return bad != 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
