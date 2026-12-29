#!/usr/bin/env python3
"""THE SONG GOES ON (XXXV.4), through the real keys. Every road that edits the
document runs under a playing song, with its ^Z and ^Y: the row goes on where it
was, no buffer went out silent (DUET_FLOW_LOG says so), the hand is where it was,
and a stopped song stands where it stood. Then a device that answers nobody, the
marks, ALT+S, a co-play's phrase, IS_DUET and 200 random keys.

  python3 tools/flow.py                 # every case; exit 0 = all pass
  python3 tools/flow.py --only slots --jobs 1
  python3 tools/flow.py --only roads    # what a build from before has to fail

In a case one session after the other, three cases side by side: more, or another
tool beside it, and keys get lost. Songs are copied to a scratch folder first,
HOME is one too. DUET_BIN drives another build."""
import concurrent.futures as cf
import importlib.util
import os
import random
import re
import shutil
import struct
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
spec = importlib.util.spec_from_file_location("first_evening", os.path.join(HERE, "first-evening.py"))
fe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fe)
nl, pd, Fail = fe.nl, fe.pd, fe.Fail
COR = fe.COR

HEAD = re.compile(r"(?:ORD|POS) (\w+)(?:/\w+)? +ROW (\w+)")


class Live(fe.Desk):
    """A session, its transport and the hand's place on the grid."""

    n = 0

    def __init__(self, home, song, *args, dead=False):
        Live.n += 1
        self.log = os.path.join(home, f"flow{Live.n}.log")
        os.environ["DUET_FLOW_LOG"] = self.log
        os.environ.pop("DUET_GATE_DEAD", None)
        if dead:
            os.environ["DUET_GATE_DEAD"] = "1"
        super().__init__(home, song, *args, name=f"s{Live.n}", first="f2")
        os.environ.pop("DUET_GATE_DEAD", None)
        self.per_row, self.rows_all = 0.12, 64

    def send(self, script):
        """Keys, a run of letters and digits in ONE write: a name that is typed."""
        run = []
        for k in script.split() + [None]:
            if k and len(k) == 1:
                run.append(k)
                continue
            if run:
                os.write(self.d.fd, "".join(run).encode())
                self.d.pump(0.06)
                run = []
            if k:
                self.d.keys(k)
        return self.d

    def said(self):
        """edits, cycles, silent frames: what the log's last line says."""
        try:
            m = re.findall(r"edits (\d+) cycles (\d+) silent (\d+)", open(self.log).read())
        except OSError:
            return None
        return tuple(map(int, m[-1])) if m else (0, 0, 0)

    def pos(self):
        self.d.pump(0.05)
        m = HEAD.search(self.d.rows()[1])
        if not m:
            raise Fail(f"no position in the header: {self.d.rows()[1].strip()}")
        return time.time(), int(m.group(1), 16), int(m.group(2), 16)

    def play(self, key="f5", rows=64):
        """Play, and learn how long a row is and how many come around."""
        self.keys("f2")
        m = re.search(r"SPD (\d+) BPM (\d+)", self.d.rows()[1])
        if m:
            self.per_row = int(m.group(1)) * 2.5 / int(m.group(2))
        self.rows_all = rows
        self.d.keys(key).pump(0.3)
        if "FOLLOW" in self.d.rows()[-1]:
            self.d.keys("^f")  # the screen is the hand's, not the playhead's
        t, o, r = self.pos()
        if not m:  # a .swm does not say it: measured
            self.d.pump(1.2)
            t2, _, r2 = self.pos()
            self.per_row = (t2 - t) / max((r2 - r) % rows, 1)
        elif r == 0:
            self.d.pump(self.per_row * 2)
        return self

    def went_on(self, was, now):
        """As many rows as there was time for, not from the top and not fewer."""
        want = (now[0] - was[0]) / self.per_row
        got = (now[2] - was[2]) % self.rows_all
        off = (got - want) % self.rows_all
        if min(off, self.rows_all - off) > 3:
            raise Fail(f"row {was[2]:02X} and {now[0] - was[0]:.2f} s later row {now[2]:02X}: {want:.0f} rows were due, not {got}")

    def road(self, keys, said, page="", edits=1):
        """One edit under the song. `keys` start on the page `page` leads to."""
        if page:
            self.d.keys(page).pump(0.1)
        log, was = self.said(), self.pos()
        self.send(keys).see(said, None)
        self.went_on(was, self.pos())
        now = self.said()
        if now is None:
            raise Fail("this build has no gate")
        if now[1] != log[1] or now[2] != log[2]:
            raise Fail(f"{now[1] - log[1]} device cycles, {now[2] - log[2]} silent frames")
        if now[0] - log[0] < edits:
            raise Fail(f"{now[0] - log[0]} edits went through the gate, not {edits}")
        return self

    def list_(self, letter):
        for _ in range(9):
            m = re.search(r"([PISWDK])## ", self.d.rows()[2])
            if m and m.group(1) == letter and re.search(r"1\.0 +(SAMPLES|IT INSTRUMENTS|SID|DUST|DUSK) ", self.d.rows()[0]):
                return self
            self.d.keys("f4").pump(0.1)
        raise Fail(f"no {letter}## list")

    def rack(self, letter, keys, said, back=("^z", "^y", "^z"), at=0, esc=False, **kw):
        """A road on a list, from its slot `at`; then the way back, twice. `esc`:
        it ends in the newcomer's editor, where `^Z` is the name's."""
        self.list_(letter).d.keys("home " + "down " * at)
        self.road(keys, said, **kw)
        for i, z in enumerate(back):
            self.d.keys("f2 f4" + (" esc" if esc and i == 0 else "")).pump(0.05)
            self.list_(letter)
            self.road(z, "undo" if z == "^z" else "redo")
        return self

    def hand(self, field="1", want=None):
        """The hand is where `park` put it: a note typed now stands there."""
        self.keys("f2")
        pat = re.search(r"PAT (\w+)", self.d.rows()[1]).group(1)
        if pat != self.pat:
            raise Fail(f"pattern {pat} is on the grid, not {self.pat}")
        self.d.keys("m").pump(0.1)
        rows = self.d.rows()
        x = rows[2].find("CH02")
        at = [r[1:3] for r in rows[4:-2] if r[x : x + 3] == "B-4"]
        if at != ["05"]:
            raise Fail(f"a note typed now stands in rows {at} of CH02, not in 05")
        num = next(r[x + 4 : x + 6] for r in rows[4:-2] if r[1:3] == "05")
        if want and num != want:
            raise Fail(f"a note typed now plays {num}, not {want}")
        self.d.keys("^z").see(r"undo", 0)
        return self

    def cell(self, col, row):
        """The cursor on this column and row, whatever stood there before."""
        self.keys("f2")
        for _ in range(8):  # ALT+RIGHT goes around the blocks and names the column
            self.d.keys("aright").pump(0.05)
            m = re.search(r"CH(\d\d) - the .* block|(nothing) is armed", self.d.rows()[0])
            if m:
                break
        else:
            raise Fail(f"no IT block: {self.d.rows()[0].strip()}")
        if m.group(2):  # an .it: one block, and the cursor was put into it here
            way, self.at = col - getattr(self, "at", 0), col
        else:
            way = col + 1 - int(m.group(1))
        return self.keys("home " + ("cright " if way > 0 else "cleft ") * abs(way) + "down " * row)

    def park(self):
        """CH02, row 05, the screen its own."""
        self.cell(1, 5)
        self.pat = re.search(r"PAT (\w+)", self.d.rows()[1]).group(1)
        return self


CASES = {}


def case(*kinds):
    def add(fn):
        CASES[fn.__name__.replace("_", "-")] = (fn, kinds)
        return fn

    return add


# ----------------------------------------------------------------- the roads
#
# name, what it does with a playing session. Each is judged for itself: when one
# stops the song (a build from before), it is started again for the next.

WAV = "cf4 k i c k enter"
DUET = [
    ("load .wav", lambda s: s.road(WAV, r"IMPORTED kick\.wav -> P04", "f4").hand(want="04")),
    ("load .wav, ^Z ^Y", lambda s: s.road("^z", "undo", "f4").road("^y", "redo").road("^z", "undo").hand()),
    ("load .swi", lambda s: s.road("cf4 b a s s - d r u m enter", r"OPENED bass-drum\.swi -> S02", "f4").hand()),
    ("load .swi, ^Z ^Y", lambda s: s.road("^z", "undo", "f4").road("^y", "redo").hand()),
    ("^D on P##", lambda s: s.rack("P", "^d", "COPY of").hand()),
    ("^D on S##", lambda s: s.rack("S", "^d", r"COPY|copied").hand()),
    ("^D on D##", lambda s: s.rack("D", "^d", "COPY of").hand()),
    ("^D on K##", lambda s: s.rack("K", "^d", "COPY of", at=1).hand()),
    ("clear P##", lambda s: s.rack("P", "bksp", "CLEARED").hand()),
    ("clear P## and its notes", lambda s: s.rack("P", "sbksp sbksp", "CLEARED", back=("^z",)).hand()),
    ("paste over P##", lambda s: (s.list_("P").d.keys("home down alt+c").see("COPIED P02"), s.rack("P", "alt+p", "P01 <-").hand())),
    ("paste over K##", lambda s: (s.list_("K").d.keys("home down alt+c").see("COPIED K02"), s.rack("K", "alt+p", "K01 <-").hand())),
    ("MOVE P##", lambda s: s.rack("P", "^p m o v e enter 0 9 space enter", "is P09 now").hand()),
    ("MOVE S##", lambda s: s.rack("S", "^p m o v e enter 0 9 space enter", "is S09 now").hand()),
    ("MOVE D##", lambda s: s.rack("D", "^p m o v e enter 0 9 space enter", "is D09 now").hand()),
    ("MOVE K##", lambda s: s.rack("K", "^p m o v e enter 0 9 space enter", "is K09 now").hand()),
    ("import P##", lambda s: s.rack("P", "^p i m p o r t enter i n s . i enter enter", r"P\w\w IMPORTED", esc=True).hand()),
    ("import S##", lambda s: s.rack("S", "^p i m p o r t enter t u n e enter enter", r"S\w\w IMPORTED", esc=True).hand()),
    ("import D##", lambda s: s.rack("D", "^p i m p o r t enter p a t c h e s . z enter enter", r"D\w\w IMPORTED", esc=True).hand()),
    ("import K##", lambda s: s.rack("K", "^p i m p o r t enter p a t c h e s . z enter down down enter", r"K\w\w IMPORTED \w+ \+ wavetable", esc=True).hand()),
    ("EDIT SAMPLE, SAVE", lambda s: (
        s.list_("P").d.keys("home a").see("EDIT SAMPLE", None),
        s.d.keys("right enter").pump(0.1),
        s.road("down down left enter", r"P01 <- EDIT"), s.keys("esc"), s.road("^z", "undo").road("^y", "redo").road("^z", "undo").hand())),
    ("the pattern's length", lambda s: (
        s.play(rows=80).park().d.keys("l").see("PATTERN LENGTH", None),
        s.road("5 0 enter", "PAT 00 = 50 rows").road("^z", "undo").road("^y", "redo").road("^z", "undo").hand(), s.play().park())),
    ("paste in the pattern", lambda s: (
        s.cell(0, 0).keys("alt+d alt+c esc" + " down" * 3), s.road("alt+p", "PASTED", edits=0).road("^z", "undo").road("^y", "redo").road("^z", "undo"), s.park().hand())),
    ("a block verb", lambda s: (
        s.park().keys("alt+l"), s.road("alt+q", "TRANSPOSED|SEMI|BLOCK", edits=0).road("^z", "undo").road("^y", "redo").road("^z", "undo"), s.keys("esc").park().hand())),
    ("DUPLICATE AS NEW", lambda s: (
        s.road("home ^d", "is a copy of 00", "f11", edits=0).road("^z", "undo", edits=0).road("^y", "redo", edits=0).road("^z", "undo", edits=0).hand())),
]
INS = [
    ("load .wav, an I## with it", lambda s: s.road(WAV, r"I02 plays it", "f4").hand(want="02")),
    ("... ^Z ^Y", lambda s: s.road("^z", "undo", "f4").road("^y", "redo").road("^z", "undo").hand()),
    ("^D on I##", lambda s: s.rack("I", "^d", "COPY of").hand()),
    ("MOVE I##", lambda s: s.rack("I", "^p m o v e enter 0 9 space enter", "is I09 now").hand()),
    ("MOVE P## that an I## plays", lambda s: s.rack("P", "^p m o v e enter 0 9 enter", "is P09 now").hand()),
    ("clear I##", lambda s: s.rack("I", "bksp", "CLEARED").hand()),
    ("paste over I##", lambda s: (s.list_("I").d.keys("home alt+c").see("COPIED I01"), s.rack("I", "down alt+p", "I02 <-").hand())),
]
SWM = [
    ("load .swi, W##", lambda s: s.road("cf4 b a s s - d r u m enter", r"OPENED bass-drum\.swi -> W", "f4").road("^z", "undo").road("^y", "redo")),
    ("^D on W##", lambda s: s.rack("W", "^d", r"COPY|copied")),
    ("MOVE W##", lambda s: s.rack("W", "^p m o v e enter 0 9 space enter", "is W09 now")),
    ("clear W##", lambda s: s.rack("W", "bksp", "CLEARED")),
    ("import W##", lambda s: s.rack("W", "^p i m p o r t enter t u n e enter enter", r"W\w\w IMPORTED", esc=True)),
]


def roads(name, song, table, key="f5", rows=64, start="", hand=True):
    def run(home):
        s = Live(home, song)
        if start:
            s.keys(start)
        s.play(key, rows)
        if hand:
            s.park()
        bad = []
        for what, do in table:
            try:
                do(s)
            except Fail as e:
                bad.append(f"{what}: {e}")
                # whatever is up goes, and the song plays again for the next one
                s.keys("esc esc")
                if "QUIT" in s.d.text() or "UNSAVED" in s.d.text():
                    s.keys("esc")
                s.play(key, rows)
                if hand:
                    s.park()
        s.d.quit()
        if bad:
            raise Fail(f"{len(bad)} of {len(table)} roads:\n        " + "\n        ".join(bad))
        return f"{len(table)} roads, no buffer silent"

    run.__name__ = "roads_" + name
    CASES["roads-" + name] = (run, ())


roads("slots", "rack.zon", DUET[:12])
roads("moves", "rack.zon", DUET[12:20])
roads("grid", "rack.zon", DUET[20:])
roads("ins", "ins.it", INS)
roads("swm", os.path.join(COR, "swm", "chord-demo.swm"), SWM, hand=False)


@case()
def seed(home):
    """The SOUNDS switch's offer, and an I## made from a sample."""
    s = Live(home, "rack.zon").play().park()
    s.keys("f12" + " up" * 9 + " right enter").road("enter", r"seeded I01-I03").hand(want="01")
    s.keys("f4").list_("I").d.keys("^p n e w").see("NEW FROM A SAMPLE", None)
    s.keys("enter").road("enter", r"I04 created - every key plays P\w\w").keys("f2").hand(want="04")
    s.list_("I").road("^z", "undo I04").road("^y", "redo I04")
    return "I01-I03 seeded and I04 made, the song plays on"


@case()
def report(home):
    """CLEAR ALL in the report after a save."""
    s = Live(home, "rack.zon").play().park().keys("+ m")
    s.d.keys("^s").see("SAVED")
    s.d.see(r"DEL", None)
    s.keys("del").road("del", "CLEARED 1 unplaced").keys("esc")
    if "PAT 01" not in s.d.rows()[1]:
        raise Fail(f"the hand was on pattern 01: {s.d.rows()[1].strip()}")
    s.road("^z", "undo PATTERN 01 CLEAR ALL").road("^y", "redo").road("^z", "undo")
    return "CLEAR ALL and its ^Z, on the pattern one was on"


@case()
def stopped(home):
    """A song that is stopped stays so, where it stood, and WRITE of a bounce."""
    s = Live(home, "rack.zon").play().park()
    s.d.pump(0.6)
    at = s.pos()[2]
    s.d.keys("f8").pump(0.1)

    def stands(what):
        n = s.said()
        if n[1] or n[2]:
            raise Fail(f"{what}: {n}")
        if s.d.rows()[0].count("■") != 1:
            raise Fail(f"{what}: it plays")
        s.d.keys("f2 f7").pump(0.15)
        now = s.pos()[2]
        s.d.keys("f8").pump(0.1)
        if not 0 <= (now - stands.at) % 64 <= 6:
            raise Fail(f"{what}: it stood at row {stands.at:02X}, F7 goes on from {now:02X}")
        stands.at = now

    stands.at = at
    s.d.keys("f4 " + WAV).see("IMPORTED kick")
    stands("a .wav")
    s.list_("P").d.keys("home ^p m o v e enter 0 9 space enter").see("is P09 now")
    stands("MOVE TO")
    s.d.keys("^z").see("undo")
    stands("its ^Z")
    s.cell(0, 0).d.keys("alt+d ^b").see(r"WRITE P\w\w", None)
    s.d.pump(1.2)
    s.d.keys("down down down down right enter").see(r"P\w\w <- BOUNCE", None)
    s.keys("esc")
    stands("WRITE of a bounce")
    return "a .wav, MOVE, ^Z, WRITE P##: F7 goes on where F8 left it"


@case()
def loop(home):
    """F6's pattern, which no order names, and a shorter one under it."""
    s = Live(home, "rack.zon").park().keys("+")
    s.play("f6")
    s.pat = "01"
    s.cell(1, 5)
    s.road(WAV, "IMPORTED", "f4").hand(want="04").list_("P").road("^z", "undo")
    s.d.keys("f2 l").see("PATTERN LENGTH", None)
    while not 1 < s.pos()[2] < 10:
        pass
    s.rows_all = 16
    s.road("1 0 enter", "PAT 01 = 10 rows")
    s.d.pump(2.2)  # around the end of it
    for _ in range(3):
        if s.pos()[2] > 15:
            raise Fail("it plays a row the pattern has not got")
        s.d.pump(0.5)
    s.road("^z", "undo")
    if "pattern 1 " not in open(s.log).read().splitlines()[-1]:
        raise Fail("it left the pattern it loops")
    return "the loop stays in its pattern, 40 rows and 10"


def parked_song(home):
    """A beat on CH01, SID 1 and DUST1 on. What stands in their columns and in
    the parked DUSK5's is a break, a speed and a jump to Impulse Tracker."""
    raw = bytearray(open(os.path.join(COR, "hybrid/hybrid-demo.it"), "rb").read())
    no, ni, ns, _ = struct.unpack_from("<4H", raw, 0x20)
    raw[0xC0 : 0xC0 + no] = bytes([0] + [255] * (no - 1))
    cells = {(r, 1): (60, 1, 0, 0) for r in range(0, 64, 4)}
    cells |= {(5, 53): (0, 0, 3, 0x30), (7, 54): (0, 0, 1, 0x20), (9, 49): (0, 0, 3, 0x30), (11, 45): (60, 1, 2, 0)}
    data = b""
    for row in range(64):
        for (r, ch), (note, ins, fx, val) in sorted(cells.items()):
            if r == row:
                data += bytes([128 | ch, 11, note, ins, fx, val] if note else [128 | ch, 8, fx, val])
        data += b"\0"
    struct.pack_into("<I", raw, 0xC0 + no + 4 * ni + 4 * ns, len(raw))
    raw += struct.pack("<2H4x", len(data), 64) + data
    os.makedirs(home, exist_ok=True)
    with open(os.path.join(home, "parked.it"), "wb") as f:
        f.write(raw)
    with open(os.path.join(home, "parked.zon"), "w") as f:
        f.write(""".{ .version = 18, .name = "parked", .it = "parked.it", .it_channels = 4,
 .sids = .{ .{ .model = "8580", .channels = .{ 53, 54, 55 } } },
 .dust = .{ .slots = .{ .{ .slot = 1, .patch = 1 } }, .patches = .{ .{ .idx = 1, .name = "A" } } } }""")
    return os.path.join(home, "parked.zon")


@case()
def parked(home):
    """XXXV.7: SID 1 off, DUST1 off, both: the rows come as with them on. (A
    switch takes the graph down and the song stops; F5 starts it.) Then IT
    CHANNELS under the playing song: no stop, the rows go on."""
    s = Live(home, parked_song(os.path.join(home, "song"))).play()

    def around():
        """From the top over all four cells."""
        s.d.keys("f5").pump(0.2)
        a = s.pos()
        s.d.pump(1.8)
        s.went_on(a, s.pos())

    around()  # both on; DUSK5's jump is parked already
    sid, dust = "off > 8580 > 6581 > off (ENTER", "DUST1:"
    # both rings are off > 8580 > 6581 > off: the SID is an 8580, DUST1 a 6581
    for name, hint, off in ("SID 1", sid, "sleft"), ("DUST1", dust, "sright"):
        s.field(hint).keys(off).see(rf"{name} OFF - its columns? (is|are) parked, not deleted")
        around()
        s.d.keys("sright").see(rf"{name} ON")
    s.field(sid).keys("sleft").see("SID 1 OFF")
    s.field(dust).keys("sleft").see("DUST1 OFF")  # it came back an 8580
    around()  # nothing on at all
    s.field("SPEED:")
    log, was = s.said(), s.pos()
    s.d.keys("right right sleft").see("IT CHANNELS 3 - 4 parked channels silent, the notes stay")
    s.d.keys("sright sright").see("IT CHANNELS 5")
    s.went_on(was, s.pos())
    now = s.said()
    if now[1:] != log[1:]:
        raise Fail(f"IT CHANNELS: {now[1] - log[1]} device cycles, {now[2] - log[2]} silent frames")
    s.d.see("4 parked channels above it: silent", None)
    return "SID 1, DUST1 and both off: the rows as with them; IT CHANNELS without a stop"


@case()
def coplay(home):
    """Both halves go on. ENTER on a phrase, SHIFT+ENTER on a row: in its column,
    and the IT pattern stays. F7 on SONG and on SWM SONG starts both, and says where."""
    b = nl.Box(home, "co")
    for f, to in ("coplay/co-demo.zon", "co.zon"), ("coplay/co-demo.it", "co-demo.it"), ("swm/congabeat.swm", "congabeat.swm"):
        shutil.copyfile(os.path.join(COR, f), os.path.join(b.dir, to))
    text = open(b.path("co.zon")).read()
    open(b.path("co.zon"), "w").write(re.sub(r'\.swm = "[^"]*"', '.swm = "congabeat.swm"', text))
    s = Live(home, os.path.join(b.dir, "co.zon")).play(rows=32)
    s.road(WAV, "IMPORTED", "f4").road("^z", "undo")
    s.rack("W", "^p m o v e enter 0 9 space enter", "is W09 now").rack("W", "^d", "COPY|copied")
    s.keys("f8 f2 home")
    pat = re.search(r"PAT (\w+)", s.d.rows()[1]).group(1)

    def song(face):
        s.keys("f11")
        for _ in range(3):
            if face in s.d.rows()[0]:
                return
            s.keys("tab")
        raise Fail(f"no {face} page: {s.d.rows()[0].strip()}")

    for keys in "right enter", "senter":
        song("SWM SONG")
        for k in keys, "down " + keys.split()[-1], "down " + keys.split()[-1]:  # to the first phrase
            s.keys(k)
            if "PATTERN" in s.d.rows()[0]:
                break
        rows = s.d.rows()
        if "PATTERN" not in rows[0] or re.search(r"PAT (\w+)", rows[1]).group(1) != pat:
            raise Fail(f"{keys}: the IT pattern was {pat}: {rows[1].strip()}")
        was = [r for r in rows]
        s.d.keys("m").pump(0.15)
        new = s.d.rows()
        x = [i for i, (p, q) in enumerate(zip(was[4].ljust(140), new[4].ljust(140))) if p != q and q in "B-"]
        heads = [m.start() for m in re.finditer(r"\S+", rows[2])]
        if not x:
            raise Fail(f"{keys}: a note typed now is not in row 00: {new[4]}")
        name = re.search(r"\S+", rows[2][max(h for h in heads if h <= x[0]) :]).group(0)
        if not re.search(r"SW02", name):
            raise Fail(f"{keys}: the note went into {name}")
        s.d.keys("^z").see("undo")
    song("  SONG  ARRANGE")
    # both from a place: what the top line promises is what the grid shows, and it goes on from there
    def places():
        rows = s.d.rows()
        return re.search(r"ORD (\w+)", rows[1]).group(1), re.findall(r"SW\d\d:(\w+)", rows[2])
    s.d.keys("home f7").see(r"F7: ORDER 00 ROW 00 - TUNE POS 01 ROW 00")  # POS 00 sets a volume
    s.keys("f2")
    top = places()
    s.keys("f8")
    song("  SONG  ARRANGE")
    s.d.keys("home down f7").see(r"F7: ORDER 01 ROW 00 - TUNE POS (\w+) ROW (\w+)")
    s.keys("f2")
    if (top[0], places()[0]) != ("00", "01"):
        raise Fail(f"F7 on the orders 00 and 01 plays {top[0]} and {places()[0]}")
    s.keys("f8")
    song("SWM SONG")
    s.d.keys("home f7").see(r"F7: ORDER 00 ROW 00 - TUNE POS 01 ROW 00")  # from the line that sets, the phrase after it
    s.keys("f8")
    song("SWM SONG")
    s.d.keys("home down down f7").see(r"F7: ORDER (\w+) ROW (\w+) - TUNE POS (\w+) ROW (\w+)")
    s.keys("f2").d.pump(0.4)
    if places()[1] == top[1]:
        raise Fail(f"F7 on POS 02 plays the first phrases: {top[1]}")
    s.keys("f8")
    song("SWM SONG")
    s.d.keys("end f7").see(r"F7: ORDER \w+ ROW \w+ - TUNE POS 01 ROW 00")  # the jump leads to the top
    s.keys("f8")
    song("  SONG  ARRANGE")
    s.d.keys("end f7").see(r"F7: ORDER 00 ROW 00 - TUNE POS 01 ROW 00")  # ... and so does the end mark
    return "both halves go on; the phrase in its own column; F7 starts both from either list"


@case()
def dead(home):
    """No callback answers: the old road, and it works."""
    s = Live(home, "rack.zon", dead=True).play().park()
    s.d.keys("f4 " + WAV).see("IMPORTED kick")
    s.d.pump(0.2)
    n = s.said()
    if n[1] != 1:
        raise Fail(f"{n[1]} device cycles, 1 was due")
    s.hand(want="04")
    s.play()
    a = s.pos()
    s.d.pump(0.6)
    s.went_on(a, s.pos())
    s.d.keys("f4 ^z").see("undo")
    s.d.pump(0.2)
    if s.said()[1] != 2:
        raise Fail("^Z took no cycle")
    s.play()
    return "a cycle each, and F5 plays"


@case()
def marks(home):
    """ALT+D and ALT+L go on inside their mark and begin again outside; ALT+S
    sets the instrument on every note of the marked rows, once a cell."""
    s = Live(home, "rack.zon").cell(0, 0)
    s.d.keys("alt+d").see(r"MARK 4 ROWS x 1 CH")
    s.d.keys("down alt+d").see(r"MARK 16 ROWS x 1 CH")
    s.d.keys("down " * 20 + "alt+d").see(r"MARK \d ROWS x 1 CH")
    s.d.keys("esc home alt+l").see(r"MARK 64 ROWS x 1 CH")
    s.d.keys("cright alt+l").see(r"MARK 64 ROWS x 1 CH")
    s.d.keys("down alt+l").see(r"MARK 64 ROWS x 2 CH")
    # three notes with the P## from before, then the next one in hand
    s.keys("esc").cell(1, 1).keys("m m m f4").list_("P").keys("home down down")
    s.cell(1, 1).keys("alt+b down down").d.keys("alt+s").see("BLOCK .*3 ROWS x 1 CH")
    rows, x = s.d.rows(), s.d.rows()[2].find("CH02")
    got = [r[x : x + 6] for r in rows[5:8]]
    if got != ["B-4 03"] * 3:
        raise Fail(f"ALT+S over the notes' own field: {got}")
    s.d.keys("^z").see(r"undo")
    if s.d.rows()[5][x : x + 6] != "B-4 01":
        raise Fail("one ^Z does not take it back")
    return "the ladder, the column, ALT+S from the note field"


@case()
def small(home):
    """`a` on the sends page is one ^Z; ENTER turns a switch on a synth's face."""
    s = Live(home, "rack.zon").keys("f2 cdown tab")
    s.d.keys("right enter").see(r"CH02 -> DELAY 35")
    s.d.keys("a").see(r"DELAY SEND 35 on \d strip")
    s.d.keys("^z").see(r"undo .*\(1 more\)")
    s.d.keys("^y").see(r"redo")
    s.list_("K").d.keys("home right down down down right right").see("^.*LOW-PASS output", 38)
    for want in r"LP.on", r"LP.--":
        s.d.keys("enter").pump(0.1)
        if not re.search(want.replace(".", "[ ▄]"), s.d.rows()[11]):
            raise Fail(f"ENTER on LP: no {want} in {s.d.rows()[11].strip()}")
    return "one ^Z for `a`, ENTER on a switch"


@case()
def is_duet(home):
    """The window's user variable, set at the start and gone at the end."""
    os.environ.pop("DUET_FLOW_LOG", None)
    out = pd.run([], ["f8", "f8", "f12", "q", "y"], per=0.15, env={"HOME": home}, cwd=home)
    on, off = "\x1b]1337;SetUserVar=IS_DUET=MQ==\x07", "\x1b]1337;SetUserVar=IS_DUET\x07"
    if out.count(on) != 1 or out.count(off) != 1:
        raise Fail(f"set {out.count(on)} times, taken back {out.count(off)} times")
    if not out.index(on) < out.index(off):
        raise Fail("taken back before it was set")
    if "IS_DUET" in "\n".join(pd.screen(out)):
        raise Fail("one can see it")
    return "set once, taken back once"


@case()
def at_random(home):
    """200 edits, undos and redos in any order, and the song still plays."""
    s = Live(home, "rack.zon").play()
    s.d.per = 0.02
    rnd = random.Random(35)
    some = ["^d esc", "bksp", "alt+c down alt+p", "^z", "^y", "^z", "^y", "down", "up", "^p m o v e enter 0 5 space enter"]
    s.keys("f4")
    n = 0
    while n < 200:
        k = rnd.choice(some)
        s.send(k)
        n += k not in ("down", "up")
        if rnd.random() < 0.15:
            s.send("esc f2 f4 " + "f4 " * rnd.randrange(4))
    s.d.pump(0.2)
    n = s.said()
    if n[1] or n[2]:
        raise Fail(f"{n[1]} device cycles, {n[2]} silent frames in {n[0]} edits")
    s.keys("esc f2")
    a = s.pos()
    s.d.pump(0.6)
    s.went_on(a, s.pos())
    return f"{n[0]} edits went through the gate, it plays on"


def run(name):
    home, t0 = tempfile.mkdtemp(prefix="duet-flow-"), time.time()
    try:
        return name, True, CASES[name][0](home), time.time() - t0
    except Fail as e:
        return name, False, str(e), time.time() - t0
    finally:
        for d in list(nl.Duet.live):
            d.quit()
        shutil.rmtree(home, ignore_errors=True)


def main(argv):
    only = argv[argv.index("--only") + 1] if "--only" in argv else ""
    jobs = int(argv[argv.index("--jobs") + 1]) if "--jobs" in argv else 3
    names, t0, good = [n for n in CASES if only in n], time.time(), 0
    with cf.ProcessPoolExecutor(jobs) as pool:
        for name, ok, says, took in pool.map(run, names):
            good += ok
            print(f"  {'ok  ' if ok else 'FAIL'} {name:12} {says}  ({took:.1f} s)", flush=True)
    print(f"flow: {good} of {len(names)} pass, {time.time() - t0:.0f} s")
    return 0 if good == len(names) and names else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
