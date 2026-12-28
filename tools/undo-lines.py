#!/usr/bin/env python3
"""UNDO: ONE LINE OF STEPS PER THING (XXXIV.2d3), through the real keys. The
judge is the file: a song with every step taken back saves the bytes it was
opened with, and one with a part taken back those of the song where that part
was never done.

  python3 tools/undo-lines.py              # every case, ~20 s; exit 0 = all pass
  python3 tools/undo-lines.py --only slot

Songs are copied to a scratch folder first, HOME is one too. DUET_BIN drives
another build."""
import concurrent.futures as cf
import importlib.util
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

SWM = [(nl.SWM + "60minuteman.swm", ".swm")]
IT = [(nl.CORPUS + "dusk/acid-demo.it", ".it")]
DUST = [(nl.CORPUS + "dust/dust-demo.zon", ".zon"), (nl.CORPUS + "dust/dust-demo.it", ".it")]
DUSK = [(nl.CORPUS + "dusk/dusk-first.zon", ".zon"), (nl.CORPUS + "dusk/dusk-first.it", ".it")]
SID = [(nl.CORPUS + "coplay/co3-demo.zon", ".zon"), (nl.CORPUS + "coplay/co3-demo.it", ".it")]
BLOCK = "alt+b down down down alt+q esc "  # four rows, a semitone up
TWO = "alt+b down down down cright alt+q esc "  # ... of this track and the next
NOTHING = r"(?i)nothing to undo"

CASES = {}


def case(fn):
    CASES[fn.__name__.replace("_", "-")] = fn
    return fn


class Song:
    """One song on a desk of its own."""

    def __init__(self, home, files, name="x", args=()):
        self.box = Box(home, name)
        nl.put(self.box.dir, "a", files)
        self.d = self.box.duet("a" + files[0][1], *args)
        self.save()  # the first one may still spell a line the file's own way
        self.first = self.save()  # as DUET writes it: what every undo has to lead back to

    def keys(self, keys, said=None):
        self.d.keys(keys)
        if said:
            self.d.see(said)
        else:
            self.d.pump(0.1)
        return self

    def z(self, *said):
        for x in said:
            self.keys("^z", x)
        return self

    def y(self, *said):
        for x in said:
            self.keys("^y", x)
        return self

    def save(self):
        self.d.keys("^s").see(r"SAVED a\.")
        self.d.pump(0.1)
        if "SAVE REPORT" in self.d.text():
            self.d.keys("esc").pump(0.1)
        return nl.tree(self.box.dir)

    def is_(self, want, what):
        now = self.save()
        for f in want:
            if now.get(f) != want[f]:
                raise Fail(f"{what}: {f} is another file")

    def home(self):
        """All of it undone: `^N` does not ask, and the file is the old one."""
        self.asks(False)
        self.is_(self.first, "all of it undone")

    def asks(self, want):
        page = self.d.rows()
        self.d.keys("f2 ^n").pump(0.25)
        up = "UNSAVED CHANGES" in self.d.text()
        if up != want:
            raise Fail(f"^N {'asks' if up else 'does not ask'}; the page was {page[0].strip()}")
        if up:
            self.d.keys("esc").pump(0.05)
        elif want is False:
            # a new song is there now: the old one again, from its file
            self.d.keys("^o").pump(0.1)
            os.write(self.d.fd, b"a." + max(self.first, key=lambda f: f.endswith(".zon")).split(".")[1].encode())
            self.d.pump(0.2)
            self.d.keys("enter").see(r"OPENED a\.")
            self.save()


# ---------------------------------------------------------------- patterns

@case
def note_block_note(home):
    s = Song(home, SWM).keys("f2 cright z up " + BLOCK + "z")
    s.z(r"undo SW PHRASE 2B R\w\w  \(2 more\)", r"undo SW PHRASE 2B TRANSPOSED  \(1 more\)", r"undo SW PHRASE 2B R00  \(0 more\)")
    s.home()
    return "each on one phrase: three steps, the old song"


@case
def block_note_block(home):
    s = Song(home, SWM).keys("f2 cright " + BLOCK + "up up z up up " + BLOCK)
    s.z("TRANSPOSED", r"R\w\w", "TRANSPOSED").y("TRANSPOSED", r"R\w\w", "TRANSPOSED")
    s.z("TRANSPOSED", r"R\w\w", r"TRANSPOSED  \(0 more\)")
    s.home()
    return "there, back and there again"


@case
def only_its_part(home):
    s = Song(home, SWM).keys("f2 cright " + TWO + "cleft up z cright")
    s.z(r"undo TRANSPOSED in SW PHRASE 2C only - 2B was changed after it")
    part = s.save()
    # the same song, made without that part
    w = Song(home, SWM, "y").keys("f2 cright " + BLOCK + "up z")
    if w.save() != part:
        raise Fail("not the song in which that part was never done")
    s.keys("cleft").z(r"undo SW PHRASE 2B R\w\w", r"undo TRANSPOSED in SW PHRASE 2B only - 2C has undone it already")
    s.is_(s.first, "both parts undone")
    s.y(r"redo SW PHRASE 2B \+ 1 other TRANSPOSED  \(1 more\)").z(r"undo SW PHRASE 2B \+ 1 other TRANSPOSED  \(0 more\)")
    s.is_(s.first, "whole again, and undone")
    s.keys("z cright", None).y(r"redo TRANSPOSED in SW PHRASE 2C only - 2B was changed since")
    return "by name: undo, redo, whole once more, and after a new edit"


@case
def two_tracks_whole(home):
    s = Song(home, SWM).keys("f2 cright " + TWO + "cleft")
    s.z(r"undo SW PHRASE 2B \+ 1 other TRANSPOSED")
    s.home()
    return "from either track"


@case
def another_phrase_hands_on(home):
    s = Song(home, SWM).keys("f2 cright " + BLOCK + "cleft")
    s.z(r"undo SW PHRASE 2B TRANSPOSED  \(0 more\)", r"nothing to undo in SW PHRASE 2A$|nothing to undo in SW PHRASE 2A\s")
    s.home()
    s.keys("f2 cright " + BLOCK + "up z cleft").z(r"nothing to undo in SW PHRASE 2A - 2 in SW PHRASE 2B")
    return "the last block, while nothing newer stands on it"


@case
def first_note(home):
    s = Song(home, IT).keys("f2 + + + + + + z")
    s.z(r"undo PATTERN 06 R00 C01  \(0 more\)")
    s.home()
    s.keys("f2 + + + + + + z").z("R00").y("R00")
    s.d.see(r"redo PATTERN 06 R00 C01")
    now = s.save()
    if now == s.first:
        raise Fail("the note did not come back")
    return "in an untouched pattern: the file counts no pattern more"


@case
def clear_all(home):
    s = Song(home, IT).keys("f2 + + + + + + z")
    kept = s.save()
    s.d.keys("^s").see(r"SAVED")
    s.d.pump(0.2)
    s.keys("del del", r"CLEARED 1 unplaced").z(r"undo PATTERN 06 CLEAR ALL").y(r"redo PATTERN 06 CLEAR ALL")
    s.keys("esc down x")  # in the pattern the button emptied, where the hand still is
    s.keys("+").z(NOTHING)  # not the button's step: a newer one stands on it
    s.keys("-").z(r"undo PATTERN 06 R\w\w C01  \(2 more\)", r"undo PATTERN 06 CLEAR ALL  \(1 more\)")
    s.is_(kept, "the button undone")
    s.z(r"undo PATTERN 06 R00 C01  \(0 more\)")
    s.is_(s.first, "all of it undone")
    return "^Z in the report, and through an edit made after it"


@case
def duplicate_as_new(home):
    """XXXIV.5d: a pattern of every section again under its own number, and one
    ^Z takes back the position and the pattern."""
    n = 0
    for i, files in enumerate((DUST, DUSK, SID)):
        s = Song(home, files, f"x{i}").keys("f11 home ^d", r"order 001: pattern 0[1-3] is a copy of 00$")
        one = s.save()
        # the copy where the original stood: the very song it was
        orders = lambda b: 0xC0 + (b[0xC1] == b[0xC0])  # noqa: E731
        old, new = s.first["a.it"], one["a.it"]
        if len(new) <= len(old) or new[0xC1] == new[0xC0] or orders(new) != 0xC0:
            raise Fail("no new pattern in the file")
        s.keys("f11").z(r"undo ORDERLIST \+ 1 other DUPLICATE  \(0 more\)")
        s.is_(s.first, "the copy taken back")
        s.keys("f11").y(r"redo ORDERLIST \+ 1 other DUPLICATE")
        s.is_(one, "the copy again")
        # changed, it stays when its position goes, and says so
        s.keys("f11 enter end z f11").z(r"undo DUPLICATE in ORDERLIST only - PATTERN 0\w was changed after it")
        s.keys("^y", r"redo DUPLICATE in ORDERLIST only").keys("enter")
        s.z(r"undo PATTERN 0\w R\w\w C01  \(1 more\)", r"undo PATTERN 0\w \+ 1 other DUPLICATE  \(0 more\)")
        s.is_(s.first, "all of it undone")
        s.d.quit()
        n += 1
    s = Song(home, IT, "y").keys("f11 home + ^d", r"\+\+\+ plays nothing - DUPLICATE AS NEW needs a pattern").z("ORDER")
    s.keys("end ^d", r"--- is the end of the song - DUPLICATE AS NEW needs a pattern").home()
    return f"{n} songs, there and back; +++ and --- refuse"


@case
def row_as_new(home):
    """XXXV.6: a row of SWM SONG once more, its phrases as copies: one step for
    the lists and the phrases, from the page and from inside a copy."""
    s = Song(home, SWM).keys("f11 home down ^d", r"ROW 02 is ROW 01 as new: 33 is a copy of 23, 34 of 26, 35 of 27")
    one = s.save()
    if one == s.first:
        raise Fail("nothing new in the file")
    s.d.keys("^u").see(r"001 DUPLICATE  ROW 02 plays 33 34 35", None)
    s.keys("esc").z(r"undo ROW 01 duplicated on 3 tracks  \(0 more\)")
    s.is_(s.first, "the row taken back")
    s.y(r"redo ROW 01 duplicated on 3 tracks")
    s.is_(one, "the row again")
    # the cursor stands on the copy: ENTER is the phrase to change
    s.keys("up down enter up z").z(r"undo SW PHRASE 33 R\w\w  \(1 more\)", r"undo SW PHRASE 33 \+ 3 others DUPLICATE  \(0 more\)")
    s.is_(s.first, "a note, then the copy itself, from inside it")
    s.y(r"redo SW PHRASE 33 \+ 3 others DUPLICATE", r"redo SW PHRASE 33 R\w\w")
    # changed, it stays when the lists go, and says so
    s.keys("f11").z(r"undo DUPLICATE in SWM ROWS only - SW PHRASE 33 was changed after it")
    s.y(r"redo DUPLICATE in SWM ROWS only")
    s.keys("enter").z(r"undo SW PHRASE 33 R\w\w", r"undo SW PHRASE 33 \+ 3 others DUPLICATE")
    s.home()
    return "there and back, and through a changed copy"


@case
def voice_as_new(home):
    """... and one voice: a step of its own track, and a list that was changed
    since is never overwritten from inside the copy."""
    s = Song(home, SWM).keys("f11 home down right alt+d", r"SW02, ROW 02: 33 is a copy of 26")
    s.keys("alt+d", r"SW02, ROW 03: 34 is a copy of 33")
    two = s.save()
    s.keys("left").z(r"nothing to undo in SWM SEQ 1:1")
    s.is_(two, "^Z on another track")
    s.keys("right").z(r"undo SWM SEQ 1:2 \+ 1 other DUPLICATE  \(1 more\)", r"undo SWM SEQ 1:2 \+ 1 other DUPLICATE  \(0 more\)")
    s.is_(s.first, "both taken back")
    s.keys("home down alt+d", r"33 is a copy of 26").keys("enter f11 n", r"33 again")
    more = s.save()
    s.keys("enter").z(r"undo DUPLICATE in SW PHRASE 33 only - SWM SEQ 1:2 was changed after it")
    s.y(r"redo DUPLICATE in SW PHRASE 33 only")
    s.is_(more, "the copy there and back under a changed list")
    s.keys("f11").z(r"undo SWM SEQ 1:2 ", r"undo SWM SEQ 1:2 \+ 1 other DUPLICATE  \(0 more\)")
    s.is_(s.first, "all of it undone")
    return "track by track, and never over a newer list"


@case
def paste_leaves_no_mark(home):
    """XXXIV.5d: ^P marks a side to name it, and after a paste that mark is
    gone: DEL means one row. The user's own mark stays."""
    for i, (files, cell) in enumerate(((IT, "channel"), (SWM, "track"))):
        s = Song(home, files, f"x{i}").keys("f2 home alt+b down alt+c esc down down down")
        for row in "PASTE", "MIX", "TRANSL", "HIST":
            s.keys("^p").d.see("TRANSPOSE", None)
            s.keys(" ".join(row) + " enter" + (" enter" if row == "HIST" else ""))
            s.d.see(r"[■▶●] \S")
            s.keys("del", rf"DELETED ROW \w\w - this {cell}")
        s.keys("alt+b down ^p p a s t e enter").keys("del", r"BLOCK CLEARED: \w+ ROWS x 1 CH")
        s.keys("esc ^p t r a n s p o s e enter").keys("del", r"BLOCK CLEARED: \w+ ROWS x (?!1 CH)")
        s.d.quit()
    return "four ways to paste, on both grids"


@case
def moved_columns(home):
    for how in "IT CHANNELS", "MOVE SIDS HOME":
        box = Box(home, how[:2])
        nl.put(box.dir, "a", IT)
        shutil.copyfile(os.path.join(pd.ROOT, nl.CORPUS, "sid-wizard", "bass-drum.swi"), box.path("bass-drum.swi"))
        d = box.duet("--sid-channels", "9,10,11", "a.it", "bass-drum.swi")
        d.keys("f2 x " + "cright " * 8 + "z " + (nl.TOP if how[0] == "M" else nl.TOP + "down down right right")).pump(0.1)
        for _ in range(12):  # one channel more, or one row further down the page
            said = d.rows()[0]
            d.keys("sright" if how[0] == "I" else "down").pump(0.1)
            if how[0] == "I":  # one press, one answer: a slow machine must not run past it
                nl.settle(lambda: d.rows()[0] != said, 2.0)  # noqa: B023
            if "MOVE SIDS HOME: put every" in d.text():
                d.keys("enter").pump(0.1)
            if "undo starts over" in d.rows()[0]:
                break
        d.see(how + r".* \(\d+ cells.*\), the patterns' undo starts over")
        d.keys("f2").pump(0.1)
        grid = lambda: [re.sub(r"[▀▄█▌▐]", " ", r)[:120] for r in d.rows()[4:20]]  # noqa: E731,B023
        was = grid()
        d.keys("^z").see(NOTHING)
        if grid() != was:
            raise Fail("^Z wrote into the grid:\n" + "\n".join(a + "\n" + b for a, b in zip(was, grid()) if a != b))
        d.quit()
    return "IT CHANNELS and MOVE SIDS HOME: no step names a column that has moved"


# ------------------------------------------------------------------- slots

@case
def slot_cleared_and_edited(home):
    s = Song(home, SWM).keys("f4 bksp", "CLEARED W01")
    blank = s.save()
    s.keys("right down down 7 down 5")
    typed = s.save()
    s.z(r"undo W01 BYTE \w\w  \(2 more\)", r"undo W01 BYTE \w\w  \(1 more\)")
    s.is_(blank, "both bytes undone")
    s.keys("esc").z(r"undo W01 DELETE  \(0 more\)")
    s.is_(s.first, "all of it undone")
    s.y(r"redo W01 DELETE  \(2 more\)")
    s.is_(blank, "^Y: W01 is cleared, and nothing more")
    s.y("BYTE", r"BYTE \w\w  \(0 more\)")
    s.is_(typed, "^Y to the end")
    return "through the CLEAR and back"


@case
def slot_walk(home):
    s = Song(home, SWM).keys("f4 right down down 7 esc").keys("down down alt+c", "COPIED W03")
    s.keys("up up alt+p", r"W01 <- ").keys("right down down down 3 esc")
    s.d.keys("^u").see(r"UNDO - W01", None)
    page = s.d.text()
    if not re.search(r"BYTE.*\n.*PASTE W01.*\n.*BYTE", page):
        raise Fail("^U does not list the three of them:\n" + page)
    s.keys("esc")
    s.z(r"undo W01 BYTE \w\w  \(2 more\)", r"undo W01 PASTE  \(1 more\)", r"undo W01 BYTE \w\w  \(0 more\)")
    s.home()
    return "a value, a paste over it, a value: one line, and ^U shows it"


@case
def slot_and_slot(home):
    s = Song(home, SWM).keys("f4 right down down 7 esc")
    one = s.save()
    s.keys("down right down down 3 esc")
    both = s.save()
    s.keys("up").z(r"undo W01 BYTE \w\w  \(0 more\)").y(r"redo W01 BYTE")
    s.is_(both, "^Y on W01")
    s.keys("down").z(r"undo W02 BYTE \w\w  \(0 more\)")
    s.is_(one, "^Z on W02")
    s.keys("up").z(r"undo W01 BYTE")
    s.is_(s.first, "all of it undone")
    return "edit W01, edit W02, come back: each takes its own"


@case
def slot_travel(home):
    s = Song(home, SWM).keys("f4 right down down 7 esc bksp").keys("^u down enter", r"travel: undid 2 step\(s\) in W01").keys("esc")
    s.is_(s.first, "travelled to the beginning")
    return "ENTER on the oldest step"


@case
def slot_from_another(home):
    s = Song(home, SWM).keys("f4 bksp right down down 7 esc")
    kept = s.save()
    s.keys("f4 down").z(r"nothing to undo in W02 - 2 in W01")
    s.asks(False)
    s.is_(kept, "^Z on W02")
    return "the CLEAR under a newer edit stays; ^N does not ask, the file is the same"


@case
def patch(home):
    s = Song(home, DUST).keys("f4 tab").keys("right down sup esc").keys("bksp", r"CLEARED D01").keys("right down sup esc")
    kept = s.save()
    s.keys("down").z(r"nothing to undo in D02 - 3 in D01")
    s.is_(kept, "^Z on D02")
    s.keys("up").z(r"undo D01 ", r"undo D01 DELETE  \(1 more\)", r"undo D01 .*\(0 more\)")
    s.is_(s.first, "all of it undone")
    return "a D##"


def wav(box, name):
    with wave.open(box.path(name), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(22050)
        w.writeframes(struct.pack("<100h", *range(100)))


@case
def load_wav(home):
    s = Song(home, IT)
    wav(s.box, "zz.wav")
    s.first = {"a.it": s.first["a.it"]}
    s.keys("f4 bksp", "CLEARED P01").keys("^o").keys("z z . w a v enter", r"IMPORTED zz\.wav -> P01")
    s.keys("down").z(r"undo P01 LOAD  \(1 more\)").y(r"redo P01 LOAD")
    s.keys("up").z(r"undo P01 LOAD  \(1 more\)", r"undo P01 DELETE  \(0 more\)")
    s.home()
    return "a step: over the CLEAR, taken back from the list"


@case
def write_slot(home):
    s = Song(home, IT).keys("f4 bksp", "CLEARED P01")
    s.keys("f2 ^b" + " f8" * 8 + " down down down down right enter", r"P01 <- BOUNCE").keys("esc f4")
    s.z(r"undo P01 LOAD  \(1 more\)", r"undo P01 DELETE  \(0 more\)")
    s.home()
    return "a bounce into P01: a step"


@case
def clear_with_notes(home):
    s = Song(home, SWM).keys("f4" + " down" * 8 + " ^p").keys("n o t e s enter", r"CLEARED W09 .* \+ \d+ note")
    whole = s.save()
    s.keys("f2 cright right 0 5")
    typed = s.save()
    s.keys("f4 home" + " down" * 9).z(r"nothing to undo in W0A - \d in SW PHRASE 2B")  # a newer step stands on 2B
    s.is_(typed, "^Z on W0A")
    s.keys("up").z(r"undo DELETE in W09 only - SW PHRASE 2B was changed after it").y(r"redo DELETE in W09 only")
    s.is_(typed, "its part, there and back")
    s.keys("f2").z(r"undo SW PHRASE 2B R00  \(1 more\)")
    s.is_(whole, "the cell undone")
    s.z(r"undo SW PHRASE 2B \+ \d others CLEAR\+NOTES  \(0 more\)")
    s.is_(s.first, "all of it undone")
    return "the slot and every phrase, from the pattern too"


@case
def paste_with_a_chord(home):
    s = Song(home, SWM)
    shutil.copyfile(os.path.join(pd.ROOT, nl.SWM, "euphoria.swm"), s.box.path("e.swm"))
    e = s.box.duet("e.swm")
    e.keys("f4" + " down" * 7 + " alt+c").see(r"COPIED W08")
    e.quit()
    s.keys("f4 down alt+p", r"W02 <- ")
    if "chord" not in s.d.rows()[0]:
        raise Fail("this instrument brings no chord")
    s.keys("down").z(r"undo W02 \+ 1 other PASTE  \(0 more\)")
    s.home()
    return "taken back together"


@case
def copies(home):
    s = Song(home, IT).keys("f4 ^d", r"COPY of").keys("enter esc")
    s.z(r"undo P\w\w DUPLICATE  \(0 more\)")
    s.home()
    k = Song(home, DUSK, "k").keys("f4 tab ^d", r"COPY of").keys("enter esc")
    k.z(r"undo [DK]\w\w DUPLICATE  \(0 more\)")
    k.home()
    i = Song(home, [(nl.CORPUS + "inst/s78-env-on.it", ".it")], "i").keys("f4 ^d", r"I\w\w COPY of").keys("enter esc")
    i.z(r"undo I\w\w DUPLICATE  \(0 more\)")
    i.home()
    return "^D on a P##, a K## and an I##: a step, and the star goes out"


@case
def imports(home):
    target = [(nl.CORPUS + "import/target.zon", ".zon"), (nl.CORPUS + "import/target.it", ".it")]
    for k, (what, pick, got, back) in enumerate((
            ("p a t c h e s . z", "", r"D\w\w IMPORTED IMPBASS", r"undo D\w\w IMPORT  \(0 more\)"),
            ("p a t c h e s . z", "down down ", r"K\w\w IMPORTED IMPWAVE \+ wavetable", r"undo K\w\w \+ 1 other IMPORT  \(0 more\)"),
            ("a u t o v i b", "", r"P\w\w IMPORTED wobbletone", r"undo P\w\w IMPORT  \(0 more\)"))):
        s = Song(home, target, f"i{k}")
        for f in "import/patches.zon", "import/patches.it", "inst/autovib.it":
            shutil.copy(os.path.join(pd.ROOT, nl.CORPUS, f), s.box.dir)
        s.keys("f4 ^p i m p o r t enter").keys(what + " enter").keys(pick + "enter", got).keys("esc")  # the picker stays for more
        s.z(back)
        s.home()
        s.d.quit()
    return "a D##, a K## with its wavetable, a P##"


@case
def star_goes_out(home):
    for files, keys in (SWM, "f4 right down down 7"), (DUSK, "f4 tab right down down sup"), (DUST, "f4 tab right down down sup"):
        s = Song(home, files, str(len(keys)) + files[0][0][-9:-4]).keys(keys).z(r"undo [WKD]\w\w ")
        s.home()
        s.d.quit()
    return "after the ^Z of an edit in a W##, a K##, a D##"


def run(name):
    home = tempfile.mkdtemp(prefix="undo-lines-")
    t0 = time.time()
    try:
        return name, True, CASES[name](home), time.time() - t0
    except Fail as e:
        return name, False, str(e), time.time() - t0
    finally:
        for d in list(Duet.live):
            d.quit()
        shutil.rmtree(home, ignore_errors=True)


def main(argv):
    if "-h" in argv or "--help" in argv:
        print(__doc__)
        return 0
    only = argv[argv.index("--only") + 1] if "--only" in argv else ""
    jobs = int(argv[argv.index("--jobs") + 1]) if "--jobs" in argv else 8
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
