#!/usr/bin/env python3
"""THE FIRST EVENING (XXXV.3), through the real keys: where the manual saw a
beginner stop. An effect typed in one go, the picked patch, the note that says
why it is silent, the keys a Mac does not take, `-12`, a .wav among instruments,
`;` and `'`.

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
        shutil.copyfile(os.path.join(COR, "swi/agogo.swi"), os.path.join(b, "agogo.swi"))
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
    os.write(s.d.fd, b"agogo")
    s.d.pump(0.2)
    s.keys("enter", r"OPENED agogo").keys("f2").foot("D03")  # still in DUST 1's column (XXXV.4)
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
    s = Desk(home, "agogo.swi", name="y").keys("f2 z", r"SILENT: CH01 plays samples, and P01 is empty - your S01 plays in 1:1 \(ALT\+RIGHT\)")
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
    for k, title in ("sf4", r"THE MIXER"), ("sf2", r"SONG // ARRANGE"), ("sf4", r"THE MIXER"), ("f2", r":: PATTERN"):
        s.keys(k).says(title)
    s.d.quit()
    s = Desk(home, "tune.swm", name="y").keys("sf4").says("THE MIXER").keys("sf2").says("SWM SONG|SONG")
    s.d.quit()
    # the other layout has them too, and there F2 and F4 play
    keys = os.path.join(pd.ROOT, "docs/keymaps/sidwizard.zon")
    s = Desk(home, "rack.zon", "--keys", keys, name="z").keys("sf4").says("THE MIXER").keys("sf2").says("SONG // ARRANGE")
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
    s = Desk(home, "rack.zon").keys("f2 right enter", r"P01 kick - F2 back to the pattern").keys("f2").says(":: PATTERN")
    s.keys("+ aright home z up right enter", r"K01 .*on DUSK1 - F2 back to the pattern")
    s.keys("f2 aright home z up right enter", r"D01 ONE on DUST1 - F2 back to the pattern")
    s.d.quit()
    keys = os.path.join(pd.ROOT, "docs/keymaps/sidwizard.zon")
    s = Desk(home, "rack.zon", "--keys", keys, name="z").keys("right enter", r"P01 kick").says(no="back to")
    return "F2, and in a layout without one no word of it"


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
