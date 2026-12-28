#!/usr/bin/env python3
"""TWO LIVE DUETs, ONE CLIPBOARD (XXXIV.3): the gate for ALT+C / ALT+P
between sessions. Each case starts its sessions side by side over one scratch
HOME, presses real keys through a pty and reads the screens back.

  python3 tools/clip-two.py              # every case; exit 0 = all pass
  python3 tools/clip-two.py --only chord -v

It waits for what it expects to SEE (up to a few seconds) and never for a
fixed time, so a slow machine is slow and not red. DUET_BIN drives another
build. Nothing outside the scratch HOMEs is written."""
import concurrent.futures as cf
import fcntl
import os
import pty
import re
import select
import shutil
import signal
import struct
import sys
import tempfile
import termios
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mkit  # noqa: E402  the .it writer, for the one song a case makes itself
import ptydrive as pd  # noqa: E402  the key names and the screen replay

ROWS, COLS = 40, 150
SWM = "tests/corpus/swm/"
INST = "tests/corpus/inst/"
FOLDER = ".local/share/duet/clipboard"


COLOUR = re.compile(r"([34])8;2;(\d+;\d+;\d+)")


class Fail(Exception):
    pass


class Duet:
    """One session. `see` reads until a pattern stands on a row."""

    live = []  # every session of the case: ALL are read, whoever is asked

    def __init__(self, home, *args, per=0.12, cwd=pd.ROOT):
        self.per, self.rest, self.home = per, "", home
        self.grid = [[" "] * COLS for _ in range(ROWS)]
        self.ink = [[("", "")] * COLS for _ in range(ROWS)]  # each cell's two colours: a cursor is nothing else
        self.pen = ("", "")
        self.r = self.c = 0
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.environ.update(TERM="xterm-256color", LINES=str(ROWS), COLUMNS=str(COLS), HOME=home)
            # the size BEFORE the start: a parent that sets it can come late (s187, 0x0)
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))
            os.chdir(cwd)
            os.execv(pd.BIN, [pd.BIN, *args])
        self.dec = pd.codecs.getincrementaldecoder("utf-8")("replace")
        self.answered = False
        Duet.live.append(self)
        self.see(r"DUET \d+\.")

    def pump(self, t):
        """Read every session for `t` seconds. One that nobody reads fills
        its pty, loses a frame and never redraws the rows that were in it."""
        end = time.time() + t
        while time.time() < end:
            for fd in select.select([d.fd for d in Duet.live], [], [], 0.01)[0]:
                next(d for d in Duet.live if d.fd == fd).read()

    def read(self):
        try:
            chunk = self.dec.decode(os.read(self.fd, 1 << 20))
        except OSError:
            raise Fail("a session ended")
        self.feed(chunk)
        if not self.answered and "\x1b[?u" in chunk:
            self.answered = True
            os.write(self.fd, b"\x1b[?11u\x1b[?62;c")

    def feed(self, chunk):
        """ptydrive's `screen`, a read at a time: the grid stays."""
        s, i = self.rest + chunk, 0
        while i < len(s):
            m = pd.CUP.match(s, i)
            if m:
                self.r = max(0, int(m.group(1) or 1) - 1)
                self.c = max(0, int(m.group(2) or 1) - 1)
                i = m.end()
                continue
            m = pd.OTHER.match(s, i)
            if m:
                for which, rgb in COLOUR.findall(m.group()):
                    self.pen = (rgb, self.pen[1]) if which == "3" else (self.pen[0], rgb)
                i = m.end()
                continue
            if pd.TORN.match(s, i):
                break  # the rest of this escape is in the next read
            if s[i] == "\r":
                self.c = 0
            elif s[i] >= " ":
                if self.r < ROWS and self.c < COLS:
                    self.grid[self.r][self.c] = s[i]
                    self.ink[self.r][self.c] = self.pen
                self.c += 1
            i += 1
        self.rest = s[i:]

    def keys(self, script):
        for k in script.split():
            os.write(self.fd, pd.keybytes(k, self.answered))
            self.pump(self.per)
        return self

    def rows(self):
        return ["".join(r).rstrip() for r in self.grid]

    def see(self, pattern, row=0, timeout=5.0):
        """The first match on `row` (None = anywhere), and how long it took."""
        t0, said = time.time(), []
        while True:
            rows = self.rows()
            now = re.sub(r"^.*[■▶●] |KITTY.*", "", rows[0]).strip()
            if now and now not in said:
                said.append(now)
            m = re.search(pattern, "\n".join(rows) if row is None else rows[row])
            if m:
                return m, time.time() - t0
            if time.time() - t0 > timeout:
                raise Fail(f"wanted /{pattern}/ on row {row}; it said {said}, the header: {rows[1].strip()}")
            self.pump(0.03)

    def text(self):
        self.pump(0.15)
        return "\n".join(self.rows())

    def quit(self):
        if self not in Duet.live:
            return
        Duet.live.remove(self)
        try:
            os.close(self.fd)
        except OSError:
            pass
        for _ in range(40):
            if os.waitpid(self.pid, os.WNOHANG)[0]:
                return
            time.sleep(0.05)
        os.kill(self.pid, signal.SIGKILL)
        os.waitpid(self.pid, 0)


CASES = {}


def case(fn):
    CASES[fn.__name__.replace("_", "-")] = fn
    return fn


def items(home):
    d = os.path.join(home, FOLDER)
    return sorted(os.listdir(d)) if os.path.isdir(d) else []


# ------------------------------------------------------------------ cases

@case
def chord(home, open_):
    """W0A of clear-sky calls chord 05; it lands in a tune without one, a
    second paste uses the one that is there, and each ^Z takes both back."""
    a = open_("--page", "ins", SWM + "clear-sky.swm")
    b = open_("--page", "ins", SWM + "60minuteman.swm")
    a.keys("down " * 9 + "alt+c").see(r"COPIED W0A ORGANGLI \+ its chord - 1 IN HISTORY")
    _, took = b.see(r"CLIP W0A ORGANGLI", 1)
    b.keys("down down down alt+p").see(r"W04 <- ORGANGLI \(was .*\) \+ its chord into 01 - \^Z takes it back")
    b.keys("down alt+p").see(r"W05 <- ORGANGLI.*, its chord is 01 here - \^Z")
    b.keys("alt+p").see(r"W05 already holds ORGANGLI")
    b.keys("^z").see(r"undo .*PASTE\s+\(1 more\)")
    b.keys("^z").see(r"undo .*PASTE\s+\(0 more\)")
    t = b.text()
    if "ORGANGLI" in t.replace("CLIP W0A ORGANGLI", ""):
        raise Fail("ORGANGLI is still on the list after two ^Z")
    return f"the other header {took * 1000:.0f} ms after the receipt"


@case
def chip_latency(home, open_):
    """Another DUET's header follows a copy within half a second."""
    a = open_(SWM + "clear-sky.swm")
    b = open_(SWM + "60minuteman.swm")
    worst = 0.0
    for i in range(5):  # this tune's first pattern has six rows
        a.keys("home " + ("esc " if i else "") + "alt+b" + " down" * (i + 1))  # ESC with no mark asks to quit
        t0 = time.time()
        os.write(a.fd, pd.keybytes("alt+c"))
        b.see(rf"CLIP P\w\w 00-0{i + 1} 1 CH x {i + 2} ", 1)
        worst = max(worst, time.time() - t0)
    if worst > 0.5:
        raise Fail(f"{worst * 1000:.0f} ms from the key to the other header")
    return f"worst of 5: {worst * 1000:.0f} ms from the key to the other header"


@case
def pattern(home, open_):
    """A block from tune to tune keeps its numbers, and nothing warns."""
    a = open_(SWM + "uraniumfever.swm")
    b = open_(SWM + "warissavage.swm")
    cells = lambda d: [r[4:15] for r in d.text().split("\n")[4:34]]  # noqa: E731
    own = cells(b)
    if cells(a) == own:
        raise Fail("the two tunes are the same here: nothing to see")
    a.keys("alt+l alt+c").see(r"COPIED \d+ ROWS x 1 CH - 1 IN HISTORY")
    b.see(r"SW CLIP P\w\w 00-\w\w 1 CH x \d+", 1)
    m, _ = b.keys("alt+p").see(r"PASTED \d+ ROWS x 1 CH(.*)")
    if re.search(r"instrument|INSTRUMENT|empty|differ", m.group(1)):
        raise Fail("the paste warned: " + m.group(0))
    if cells(a) != cells(b):
        raise Fail(f"the first track differs:\n{cells(a)}\n{cells(b)}")
    numbers = {c[4:6] for c in cells(b)} - {"··"}
    b.keys("^z").see(r"undo .*\(0 more\)")
    if cells(b) != own:
        raise Fail("^Z did not bring the old rows back")
    return f"30 rows the same, instrument numbers {' '.join(sorted(numbers))} kept"


@case
def refusals(home, open_):
    """Nothing copied; an instrument on the grid; a block on the list."""
    b = open_(SWM + "60minuteman.swm")
    b.keys("alt+p").see(r"the clipboard is empty - ALT\+C copies")
    if items(home):
        raise Fail("looking made a file")
    b.keys("f4 alt+p").see(r"the clipboard is empty")
    b.keys("alt+c").see(r"COPIED W01 ")
    b.keys("f2 alt+p").see(r"the clipboard holds W01 \S.* - paste on instruments page, S## or W## list")
    b.keys("alt+t").see(r"the clipboard holds W01 ")
    b.keys("alt+d alt+c esc f4 alt+p").see(r"the clipboard holds P\w\w \S+, 1 CH x \d+ - paste on pattern page")
    c = open_("--page", "ins", INST + "notemap-split.it")
    c.keys("alt+c tab alt+p").see(r"the clipboard holds I01 split - paste on I## list")


@case
def samples(home, open_):
    """An I## brings its samples into the other song; one ^Z for all of it."""
    a = open_("--page", "ins", INST + "notemap-split.it")
    b = open_("--page", "ins", INST + "autovib.it")
    a.keys("alt+c").see(r"COPIED I01 split \+ its 2 samples - 1 IN HISTORY")
    b.see(r"CLIP I01 split", 1)
    b.keys("down alt+p").see(r"I02 <- split \+ 2 samples into P02-P03 - \^Z takes it back")
    b.keys("^z").see(r"undo .*PASTE\s+\(0 more\)")
    b.keys("alt+p").see(r"I02 <- split \+ 2 samples into P02-P03")


@case
def patches(home, open_):
    """A D## between two duets, from a project that is closed by then."""
    a = open_("--page", "ins", "tests/corpus/dust/dust-fm.zon")
    b = open_("--page", "ins", "tests/corpus/dust/dust-demo.zon")
    a.keys("tab alt+c").see(r"COPIED D01 BEND METAL - 1 IN HISTORY")
    a.quit()
    b.keys("tab down down alt+p").see(r"D03 <- BEND METAL \(was THREE SAWS\) - \^Z takes it back")


@case
def restart(home, open_):
    """Copy, quit, start again: the history is on disk."""
    a = open_("--page", "ins", SWM + "clear-sky.swm")
    a.keys("alt+c down alt+c down alt+c").see(r"COPIED W03 .* - 3 IN HISTORY")
    a.keys("up up alt+c").see(r"COPIED W01 .* - 3 IN HISTORY")  # an identical copy moves to the top
    a.quit()
    b = open_("--page", "ins", SWM + "60minuteman.swm")
    b.see(r"CLIP W01 ", 1)
    b.keys("alt+p").see(r"W01 <- ")


@case
def cut_and_list(home, open_):
    """CUT and ^P's rows write the item too."""
    a = open_(SWM + "clear-sky.swm")
    b = open_(SWM + "60minuteman.swm")
    a.keys("alt+d alt+z").see(r"BLOCK CUT: \d+ ROWS x 1 CH.* - 1 IN HISTORY")
    b.see(r"SW CLIP P", 1)
    a.keys("^z esc")
    a.keys("down down alt+d ^p enter").see(r"COPIED \d+ ROWS x 1 CH - 2 IN HISTORY")
    b.keys("^p p a s t e enter").see(r"PASTED \d+ ROWS x 1 CH")


ARPS = ["J27", "J72", "J47", "J74", "J47", "J74", "J72", "J57"]


def arpeggios(path):
    """A four-channel chip tune: arpeggios in CH02, and in CH03 notes with an
    SC4 each, for the paste to write over."""
    s = mkit.Song("arpeggios")
    t = s.add_sample("chip", mkit.tone(period=32, cycles=4), loop=(0, 128))
    p = s.pattern(rows=64)
    for r in range(64):
        if r % 4 == 0:
            p.set(r, 0, note="C-5", ins=t)
        if r < len(ARPS):
            p.set(r, 1, note=("C-6", "G-5")[r % 2], ins=t, fx=ARPS[r])
        p.set(r, 2, note=("C-6", "E-6", "G-6", "E-5")[r % 4], ins=t, fx="SC4")
        if r % 8 == 6:
            p.set(r, 3, note="A-5", ins=t)
    s.orders = [0]
    s.write(path)
    return path


@case
def translate(home, open_):
    """The chord an arpeggio names comes from the block's OWN tune: SD fx
    07xx, copied in a hybrid, onto the IT columns of another song."""
    song = arpeggios(os.path.join(home, "arps.it"))
    a = open_(song, "--sid-channels", "5,6,7", "tests/corpus/swi/arp-major.swi")
    # IT arpeggios into SID column 1: this builds chords 01-05 in A's table
    a.keys("right " * 5 + "alt+b " + "right " * 4 + "down " * 7 + "alt+c cleft cright cright cright cright "
           + "up " * 7 + "alt+t").see(r"TRANSLATED 8 ROWS x 1 CH - 8 FX ACROSS, 0 DROPPED, 5 CHORDS")
    a.keys("esc esc alt+l alt+c").see(r"COPIED 64 ROWS x 1 CH - 2 IN HISTORY")
    b = open_(song)
    b.see(r"SID CLIP P00 00-3F 1 CH x 64 -> NOTES ONLY, ALT\+T TRANSLATES", 1)
    b.keys("cright cright alt+t").see(r"TRANSLATED 64 ROWS x 1 CH")
    b.keys("esc")
    t = b.text()
    got = [c for r in t.split("\n") for c in re.findall(r"J\d\d", r)]
    # CH02 holds the tune's own; CH03 has to read the same, row by row
    pairs = [re.findall(r"J\d\d", r) for r in t.split("\n") if re.search(r"J\d\d", r)][:8]
    if [p[0] for p in pairs] != ARPS or any(len(p) < 2 or p[0] != p[1] for p in pairs):
        raise Fail(f"the arpeggios did not come back: {pairs or got}")


@case
def damaged(home, open_):
    """A newer format, a damaged body, a file cut short, no permission."""
    a = open_("--page", "ins", SWM + "clear-sky.swm")
    a.keys("alt+c").see(r"1 IN HISTORY")
    d = os.path.join(home, FOLDER)
    f = os.path.join(d, items(home)[0])
    good = open(f, "rb").read()
    for bad, why in (
        (good[:8] + b"\x63" + good[9:], r"W01 \S.* is from a newer DUET, this one cannot read it - nothing pasted"),
        (good[:300] + bytes([good[300] ^ 1]) + good[301:], r"W01 \S.* is damaged - nothing pasted"),
        (good[:290], r"W01 \S.* is damaged - nothing pasted"),
        (good[:100], r"the last copy is damaged - nothing pasted"),
    ):
        with open(f, "wb") as o:
            o.write(bad)
        a.keys("down alt+p").see(why)
    os.chmod(d, 0o555)
    try:
        a.keys("home alt+c").see(r"COPIED W01 .* - NO FILE WRITTEN, IN THIS DUET ONLY")
        a.see(r"CLIP W01", 1)
        a.keys("down alt+p").see(r"W02 <- ")  # the copy, and not the item before it
    finally:
        os.chmod(d, 0o755)
    b = open_("--page", "ins", SWM + "60minuteman.swm")
    b.keys("down down alt+c").see(r"COPIED W03 ")
    a.see(r"CLIP W03", 1)  # the next copy anywhere ends it


def popup(d):
    """The history's rows as they stand on the screen, without its frame."""
    rows, on = [], False
    for r in d.text().split("\n"):
        if re.search(r"╭── .*HISTORY - \d+ OF 16 ─", r):
            on = True
        elif on and "╰──" in r:
            return rows
        elif on:
            rows.append(re.search(r"│  (.*?)\s*│", r).group(1))
    raise Fail("no history on the screen")


def wants(d, *starts):
    got = popup(d)
    if len(got) != len(starts) or not all(g.startswith(s) for g, s in zip(got, starts)):
        raise Fail(f"wanted rows {starts}, the history shows {got}")


@case
def pick(home, open_):
    """A pick in B: B's header and ALT+P follow it, A's do not; A's DEL of
    another item leaves it, A's next copy ends it."""
    a = open_("--page", "ins", SWM + "clear-sky.swm")
    b = open_("--page", "ins", SWM + "60minuteman.swm")
    b.keys("alt+shift+p").see(r"no S## / W## history yet - ALT\+C copies")
    a.keys("alt+c down alt+c down alt+c").see(r"COPIED W03 .* - 3 IN HISTORY")
    b.see(r"CLIP W03 ", 1)
    b.keys("alt+shift+p").see(r"S## / W## HISTORY - 3 OF 16", None)
    wants(b, "W03  ", "W02  ", "W01  ")
    b.keys("down down up enter").see(r"W01 <- .* - \^Z takes it back")
    b.see(r"CLIP W02 ", 1)
    a.see(r"CLIP W03 ", 1)
    b.keys("down down alt+p").see(r"W03 <- ")
    b.see(r"CLIP W02 ", 1)
    a.keys("alt+shift+p del").see(r"CLIP W02 ", 1)  # the newest left is A's now, at once
    a.keys("esc")
    b.keys("f8")
    b.see(r"CLIP W02 ", 1)
    # from inside an instrument, and the way back to the first of them
    b.keys("right alt+shift+p end enter").see(r"W03 <- ")
    b.see(r"CLIP W01 ", 1)
    a.keys("down alt+c").see(r"COPIED W04 ")
    _, took = b.see(r"CLIP W04 ", 1)
    b.keys("down alt+p").see(r"W04 <- ")
    return f"A's copy ended the pick in {took * 1000:.0f} ms"


@case
def frozen(home, open_):
    """B's list is open while A copies and removes."""
    a = open_("--page", "ins", SWM + "clear-sky.swm")
    b = open_("--page", "ins", SWM + "60minuteman.swm")
    a.keys("alt+c down alt+c down alt+c down alt+c").see(r"COPIED W04 .* - 4 IN HISTORY")
    b.keys("alt+shift+p").see(r"HISTORY - 4 OF 16", None)
    a.keys("home alt+c").see(r"COPIED W01 .* - 4 IN HISTORY")  # moved to the top
    a.keys("alt+shift+p down down del").see(r"HISTORY - 3 OF 16", None)  # W03 goes
    wants(a, "W01  ", "W04  ", "W02  ")
    b.see(r"CLIP W01 ", 1)
    wants(b, "W04  ", "W03  ", "W02  ", "W01  ")
    b.keys("down enter").see(r"W03 \S.* is gone from the clipboard - copy it again")
    b.see(r"HISTORY - 4 OF 16", None)  # the list stays
    b.see(r"CLIP W01 ", 1)  # ... and so does what was current
    b.keys("end enter").see(r"W01 <- ")  # the moved one is found
    # ^Z in A brings W03 back for both; then B picks it and A removes it
    a.keys("^z").see(r"HISTORY - 4 OF 16", None)
    wants(a, "W01  ", "W04  ", "W03  ", "W02  ")
    b.keys("alt+shift+p").see(r"HISTORY - 4 OF 16", None)
    b.keys("down down enter").see(r"W01 <- ")
    b.see(r"CLIP W03 ", 1)
    a.keys("del").see(r"HISTORY - 3 OF 16", None)
    b.see(r"^(?!.*CLIP)", 1)  # ALT+P has nothing to paste, so no chip
    for _ in range(2):
        b.keys("f8 down alt+p").see(r"W03 \S.* is gone from the clipboard - copy it again")
    # nothing left, and all of it back
    a.keys("home bksp bksp bksp").see(r"nothing left - \^Z brings back what DEL removed", None)
    a.keys("^z ^z ^z ^z").see(r"HISTORY - 4 OF 16", None)
    a.keys("esc")
    b.see(r"CLIP W03 ", 1)
    b.keys("alt+p").see(r"W0\w <- ")


@case
def history_rows(home, open_):
    """`^P`'s row on both pages, the wrong page's hint, and what cannot be
    read: ENTER says why, DEL removes it."""
    a = open_(SWM + "clear-sky.swm")
    a.keys("alt+shift+p").see(r"no pattern history yet - ALT\+C copies")
    a.keys("alt+b down down alt+c esc").see(r"unmarked")
    a.keys("alt+b down down down alt+c esc").see(r"unmarked")
    a.keys("home down f4 alt+p").see(r"the clipboard holds P\w\w \S+, 1 CH x 4 - paste on pattern page$")  # no list for here yet
    a.keys("alt+c f2 alt+p").see(r"holds W01 \S.* - paste on instruments page, S## or W## list - ALT\+SHIFT\+P: history")
    a.keys("^p h i s t").see(r"PASTE FROM HISTORY\.\.\. +ALT\+SHIFT\+P", None)
    a.keys("enter").see(r"PATTERN HISTORY - 2 OF 16", None)
    a.keys("down enter").see(r"PASTED 3 ROWS x 1 CH")
    a.see(r"SW CLIP P\w\w \S+ 1 CH x 3", 1)  # no mark left behind to hide it
    a.keys("alt+m").see(r"MIX PASTE: every field it would fill is already taken")
    a.keys("f4 ^p h i s t enter").see(r"S## / W## HISTORY - 1 OF 16", None)
    a.keys("esc")
    # a newer format, a damaged body, a file cut short
    d = os.path.join(home, FOLDER)
    f = os.path.join(d, next(n for n in items(home) if n.endswith("-sw.clip")))
    good = open(f, "rb").read()
    for bad, row, why in (
        (good[:8] + b"\x63" + good[9:], "W01  ", r"W01 \S.* is from a newer DUET, this one cannot read it"),
        (good[:300] + bytes([good[300] ^ 1]) + good[301:], "W01  ", r"W01 \S.* is damaged - nothing pasted"),
        (good[:100], "?  ", r"that copy is damaged - nothing pasted"),
    ):
        with open(f, "wb") as o:
            o.write(bad)
        a.keys("alt+shift+p").see(r"HISTORY - 1 OF 16", None)
        wants(a, row)
        a.keys("enter").see(why)
        a.see(r"HISTORY - 1 OF 16", None)
        a.keys("esc")
    a.keys("alt+shift+p del").see(r"nothing left", None)
    a.keys("esc alt+shift+p").see(r"no S## / W## history yet")
    # a folder that cannot be written: said, and the row stays
    a.keys("f2")
    os.chmod(d, 0o555)
    try:
        a.keys("alt+shift+p del").see(r"it cannot be removed")
        a.see(r"HISTORY - 2 OF 16", None)
    finally:
        os.chmod(d, 0o755)


# ------------------------------------ one table, or a chord (XXXIV.3c)

IN = "right home down down down down down "  # from the list into the WF/ARP table, or the one it was in last
PULSE, FILTER = IN + "right " * 3, IN + "right " * 6
CHORD = IN + "right " * 9


def tables(d):
    """The three tables as they stand on the screen: rows, jumps, release row."""
    rows = [r.replace("▄", " ") for r in d.text().split("\n")]
    top = next(i for i, r in enumerate(rows) if "WF ARP DET" in r)
    out = {}
    for name in ("WF ARP DET", "PULSE", "FILTER"):
        x, got = rows[top].index(name), []
        for r in rows[top + 1:]:
            if not re.match(r"[0-9A-F]{2} [0-9A-F·]", r[x:x + 5]):
                break
            got.append(r[x:x + 13].rstrip())
        out[name.split()[0]] = got
    return out


@case
def table(home, open_):
    """A pulse table from A to B: the rows are A's, the other two tables B's
    own, the cursor stays in the table, one ^Z from there."""
    a = open_("--page", "ins", SWM + "clear-sky.swm")
    b = open_("--page", "ins", SWM + "60minuteman.swm")
    a.keys("down " * 4 + PULSE + "alt+c").see(r"COPIED PULSE of W05 GUITAR\.\. - 1 IN HISTORY")
    b.see(r"CLIP W05 PULSE GUITAR\.\.  4 rows  \w\w \w\w \w\w  ", 1)
    b.keys(PULSE)
    src, was = tables(a), tables(b)
    b.keys("alt+p").see(r"W01 PULSE <- W05 GUITAR\.\., 4 ROWS \(was 5\) - \^Z takes it back")
    now = tables(b)
    if now["PULSE"] != src["PULSE"] or [now[k] for k in ("WF", "FILTER")] != [was[k] for k in ("WF", "FILTER")]:
        raise Fail(f"A has {src}\nB had {was}\nand now {now}")
    b.keys("alt+p").see(r"the pulse table of W01 is the same already - nothing to paste")
    b.keys("^p").see(r"╭── W01 BOGO\.\.\.\. - PULSE TABLE ─", None)
    b.keys("esc ^z").see(r"undo .*TABLE EDIT\s+\(0 more\)")
    if tables(b) != was:
        raise Fail(f"^Z: B had {was}\nand now {tables(b)}")
    # A digit typed at the same cursor is a step of its own
    b.keys("4 alt+p").see(r"W01 PULSE <- W05 GUITAR\.\., 4 ROWS \(was 5\)")
    b.keys("^z").see(r"undo .*TABLE EDIT\s+\(1 more\)")
    # the filter's release row comes along
    c = open_("--page", "ins", SWM + "samar20-out.swm")
    c.keys("down " * 8 + FILTER + "alt+c").see(r"COPIED FILTER of W09 WIND ")
    b.keys("right right right alt+p").see(r"W01 FILTER <- W09 WIND .*, 4 ROWS \(was 4\)")
    got = tables(b)["FILTER"]
    if got != tables(c)["FILTER"] or not got[3].endswith("«"):
        raise Fail(f"the filter: {tables(c)['FILTER']} became {got}")


@case
def table_chord(home, open_):
    """W08 of euphoria: it calls a chord, and its release row is the end mark."""
    a = open_("--page", "ins", SWM + "euphoria.swm")
    b = open_("--page", "ins", SWM + "60minuteman.swm")
    a.keys("down " * 7 + IN)
    if [r[-1] for r in tables(a)["WF"]] != ["0", "«"]:
        raise Fail(f"the end mark is not shown: {tables(a)['WF']}")
    # a row of the pulse table goes, and the note still rings on
    a.keys("right right right bksp")
    if [r[-1] for r in tables(a)["WF"]] != ["0", "«"]:
        raise Fail(f"a deleted pulse row took it: {tables(a)['WF']}")
    a.keys("^z left left left alt+c").see(r"COPIED WF/ARP of W08 CUTE MEL \+ its chord - 1 IN HISTORY")
    b.keys("down down down " + IN)
    was = tables(b)
    for _ in range(2):  # the second time the chord is gone again: one ^Z took both
        b.keys("alt+p").see(r"W04 WF/ARP <- W08 CUTE MEL, 1 ROW \(was 2\) \+ its chord into 01 - \^Z takes it back")
        if tables(b)["WF"] != tables(a)["WF"] or tables(b)["PULSE"] != was["PULSE"]:
            raise Fail(f"B: {tables(b)}")
        b.keys("^z").see(r"undo .*TABLE EDIT\s+\(0 more\)")
        if tables(b) != was:
            raise Fail(f"^Z: {was}\nand now {tables(b)}")
    b.keys("alt+p").see(r"\+ its chord into 01")
    b.keys("esc down " + IN + "alt+p").see(r"W05 WF/ARP <- W08 CUTE MEL, 1 ROW \(was 1\), its chord is 01 here - \^Z")


@case
def chord_over(home, open_):
    """A chord onto another number, from its selector and from its rows."""
    a = open_("--page", "ins", SWM + "clear-sky.swm")
    b = open_("--page", "ins", SWM + "euphoria.swm")
    a.keys("down " * 9 + CHORD + "alt+c").see(r"COPIED CHORD 05, 14 notes - 1 IN HISTORY")
    b.see(r"CLIP CHORD 05  14 notes  \+0 \+0 \+2 ", 1)
    b.keys(CHORD + "alt+p").see(r"CHORD (\w\w) <- CHORD 05, 14 notes \(was \d+\) - \^Z takes it back")
    b.keys("alt+p").see(r"CHORD \w\w is the same already - nothing to paste")
    b.keys("^z").see(r"undo .*CHORDS\s+\(0 more\)")
    b.keys("up up up up left right right right").see(r"CHORD \w\w/20: ")
    b.keys("alt+p").see(r"CHORD \w\w <- CHORD 05, 14 notes \(was (\d+|empty)\)")
    b.keys("^z").see(r"undo .*CHORDS\s+\(0 more\)")
    b.keys("right " * 32 + "alt+c").see(r"CHORD 20 is empty - nothing to copy")
    b.keys("esc " + IN + "alt+p").see(r"the clipboard holds CHORD 05 - paste on chord table$")


@case
def table_places(home, open_):
    """What the keys take where, on the list, in the editor, on the buttons;
    a paste in the wrong place says which is right."""
    a = open_("--page", "ins", SWM + "60minuteman.swm")
    a.keys("alt+c " + IN + "alt+p").see(r"the clipboard holds W01 BOGO\.\.\.\. - paste on S## or W## list$")
    a.keys("alt+c").see(r"COPIED WF/ARP of W01 BOGO\.\.\.\. - 1 IN HISTORY")
    a.keys("right right right alt+p").see(r"the clipboard holds W01 WF/ARP BOGO\.\.\.\. - paste on WF/ARP table$")
    a.keys("alt+shift+p").see(r"no pulse table history yet - ALT\+C copies")
    a.keys("alt+c").see(r"COPIED PULSE of W01 ")
    a.keys("up alt+p").see(r"the clipboard holds W01 PULSE BOGO\.\.\.\. - paste on pulse table")
    a.keys("up " * 9 + "alt+p").see(r"holds W01 PULSE .* - paste on pulse table - ALT\+SHIFT\+P: history$")
    a.keys("alt+c").see(r"COPIED W01 BOGO")  # on the fields on top: the instrument
    a.keys("esc right home " + "down " * 14 + "alt+c").see(r"COPIED W01 BOGO")  # and on [SHEET]
    a.keys("alt+shift+p").see(r"S## / W## HISTORY - 1 OF 16", None)
    # the history of a table, picked from inside another instrument
    a.keys("esc esc down " + IN + "alt+shift+p").see(r"PULSE TABLE HISTORY - 1 OF 16", None)
    wants(a, "W01  BOGO....  5 rows  ")
    a.keys("enter").see(r"W02 PULSE <- W01 BOGO\.\.\.\., 5 ROWS \(was 2\) - \^Z")
    # ^P names both, and the instrument's rows do what they say
    a.keys("^p").see(r"COPY PULSE TABLE +ALT\+C", None)
    a.keys("i n s t r enter").see(r"COPIED W02 SOLOVOC")
    a.keys("^p c o p y enter").see(r"COPIED PULSE of W02 ")
    a.keys("^p o v e r space i n s enter").see(r"the clipboard holds W02 PULSE SOLOVOC.* - paste on pulse table")
    a.keys("f2 alt+p").see(r"the clipboard holds W02 PULSE SOLOVOC.* - paste on instruments page, pulse table")
    a.keys("f4 home down down down down " + IN + "alt+c").see(r"the pulse table of W05 is empty - nothing to copy")


@case
def no_room(home, open_):
    """29 rows of futuco's W04: one byte too many for clear-sky's W01, 25 for
    W06. Nothing changes, and there is nothing to undo."""
    a = open_("--page", "ins", SWM + "futuco.swm")
    b = open_("--page", "ins", SWM + "clear-sky.swm")
    a.keys("down down down " + PULSE + "alt+c").see(r"COPIED PULSE of W04 LEAD - 1 IN HISTORY")
    b.keys(PULSE)
    was = tables(b)
    b.keys("alt+p").see(r"NO ROOM in W01, 1 byte is missing - nothing pasted")
    if tables(b) != was:
        raise Fail(f"it changed: {was}\n{tables(b)}")
    b.keys("^z").see(r"nothing to undo")
    b.keys("esc " + "down " * 5 + IN + "alt+p").see(r"NO ROOM in W06, 25 bytes are missing - nothing pasted")
    b.keys("esc down down " + IN + "alt+p").see(r"W08 PULSE <- W04 LEAD, 29 ROWS \(was 4\)")


# --------------------------------------------------------------- the runner

def run(name):
    home = tempfile.mkdtemp(prefix="duet-clip-")

    def open_(*args):
        return Duet(home, *args)

    t0 = time.time()
    try:
        note = CASES[name](home, open_)
        return name, True, note or "", time.time() - t0
    except Fail as e:
        return name, False, str(e), time.time() - t0
    finally:
        for d in list(Duet.live):
            try:
                d.quit()
            except (OSError, ChildProcessError):
                pass
        shutil.rmtree(home, ignore_errors=True)


def main(argv):
    if "-h" in argv or "--help" in argv:
        print(__doc__)
        return 0
    only = argv[argv.index("--only") + 1] if "--only" in argv else ""
    jobs = int(argv[argv.index("--jobs") + 1]) if "--jobs" in argv else 4
    names = [n for n in CASES if only in n]
    bad = 0
    with cf.ProcessPoolExecutor(jobs) as pool:
        for name, ok, note, took in pool.map(run, names):
            bad += not ok
            print(f"{'ok  ' if ok else 'FAIL'} {name:14} {took:5.1f} s  {note}", flush=True)
    print(f"{len(names) - bad} of {len(names)} pass")
    return bad != 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
