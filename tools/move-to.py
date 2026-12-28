#!/usr/bin/env python3
"""MOVE TO ... (XXXIV.4), through the real keys: an instrument gets another
number, and what stands there takes its place. Two judges:

  keys    the popup, the receipts, ^Z and ^Y, on every list; the judge is the
          saved file: with one ^Z it has its old bytes.
  sound   SID-Wizard's tunes, the gallery's IT modules and every .zon of the corpus,
          three moves in each list with UPDATE PATTERNS: the saved song renders the
          same samples, and undone it is the old file.

  python3 tools/move-to.py              # all of it, a good minute; exit 0 = all pass
  python3 tools/move-to.py --only keys  # or sound, or a part of a name

What may change, as on the C64 and in the synths: W01 is what a track plays
before its first number (no W01 here), three tunes read past a table's end into
the next instrument (READS_ON), and a D## or K## with a random table is seeded
with its number (RANDOM). Songs are copied to a scratch folder, HOME is one too.
DUET_BIN drives another build."""
import concurrent.futures as cf
import hashlib
import importlib.util
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
spec = importlib.util.spec_from_file_location("undo_lines", os.path.join(HERE, "undo-lines.py"))
ul = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ul)
nl, ct, pd = ul.nl, ul.nl.ct, ul.pd
Box, Duet, Fail = nl.Box, nl.Duet, nl.Fail
BIN = os.environ.get("DUET_BIN") or os.path.join(pd.ROOT, "zig-out", "bin", "duet")

SWM, COR = nl.SWM, nl.CORPUS
OTHERS = "local/_corpus/sid-wizard/"  # SID-Wizard's tunes that no test names; a copy of the repository may stand without them
FOREIGN = os.path.isdir(os.path.join(pd.ROOT, OTHERS))
# internal_docs/FAULTY-FILES.md § 2; egblues: W03 reads into W09, so only a move of W03 to W09 is heard
READS_ON = {"cloudlessr", "sidhack", "egblues"}
RANDOM = {"dust-cloud", "dusk-poly", "acid-demo2"}
NOW = r"is [PISWDK]\w\w now"


def zon(path):
    """A project and its song files, as `nl.put` takes them."""
    text = open(os.path.join(pd.ROOT, path)).read()
    out = [(path, ".zon")]
    for ext in "it", "swm":
        m = re.search(rf'^\s*\.{ext} = "([^"]*)"', text, re.M)
        if m:
            out.append((os.path.join(os.path.dirname(path), m.group(1)), "." + ext))
    return out


class Song(ul.Song):
    def burst(self, keys, wait=0.05):
        os.write(self.d.fd, b"".join(pd.keybytes(k) for k in keys.split()))
        self.d.pump(wait)
        return self

    def list_(self):
        """The list on screen: its letter, how many it holds, its last slot."""
        m = re.search(r"([PISWDK])## .*?([0-9A-F]{2})/([0-9A-F]{2})", self.d.rows()[2])
        return (m.group(1), int(m.group(2), 16), int(m.group(3), 16)) if m else None

    def to_list(self, letter):
        for _ in range(9):
            if (self.list_() or "?")[0] == letter:
                return self
            self.d.keys("f4").pump(0.12)
        raise Fail(f"no {letter}## list; the last one was {self.list_()}")

    def lists(self):
        out = []
        for _ in range(9):
            self.d.keys("f4").pump(0.12)
            now = self.list_()
            if now:
                if now in out:
                    break
                out.append(now)
        return out

    def popup(self, n):
        """The popup on slot `n` of the list, by its title. Each step is ONE
        write and waits for the one before: movy drops the keys it has not
        parsed yet when new ones arrive, and a PGDN behind another key."""
        self.at = f"{self.list_()[0]}{n:02X}"
        self.burst("home " + "down " * (n - 1) + "^p").d.see(r"DUPLICATE ", None)
        self.burst("m o v e").d.see(r"/move ", None)
        self.d.keys("enter").see(rf"── MOVE {self.at} ", None)
        return self

    def slot(self, n):
        self.popup(n).d.keys("esc")
        return self

    def move(self, at, to, patterns=False, said=NOW):
        self.popup(at)
        self.burst(" ".join(f"{to:02x}") + (" space" if patterns else ""), 0.06)
        if patterns and "[x] UPDATE PATTERNS" not in self.d.text():
            raise Fail("SPACE did not check UPDATE PATTERNS")
        # by name: the receipt of the move before can still stand there
        self.d.keys("enter").see(rf"{self.at} .*is {self.at[0]}{to:02X} now" if said == NOW else said)
        return self

    def says(self, *wants, no=()):
        t = self.d.text()
        for w in wants:
            if not re.search(w, t):
                raise Fail(f"/{w}/ is not on the screen:\n{t}")
        for w in no:
            if re.search(w, t):
                raise Fail(f"/{w}/ is on the screen:\n{t}")
        return self

    def hear(self):
        """The saved song as a render hears it: a copy, so that the session goes
        on while it renders. Call what it returns for the samples' hash."""
        folder = tempfile.mkdtemp(dir=self.box.home)
        for f, data in nl.tree(self.box.dir).items():
            with open(os.path.join(folder, f), "wb") as out:
                out.write(data)
        name, wav = max(self.first, key=lambda f: f.endswith(".zon")), os.path.join(folder, "o.wav")
        p = subprocess.Popen([BIN, "--render", wav, "--sid-quality", "fast", "--seconds", "30", os.path.join(folder, name)],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        def done():
            if p.wait():
                raise Fail(f"no render of {name}")
            with open(wav, "rb") as f:
                return hashlib.md5(f.read()).hexdigest()
        return done

    def sound(self):
        return self.hear()()

    def changed(self, *files):
        now = self.save()
        got = sorted(f for f in self.first if now.get(f) != self.first[f])
        if got != sorted(files):
            raise Fail(f"the save changed {got}, not {sorted(files)}")
        return self


CASES = {}


def case(fn):
    CASES["keys-" + fn.__name__.replace("_", "-")] = fn
    return fn


# -------------------------------------------------------------------- keys

LISTS = {
    "W": ([(SWM + "60minuteman.swm", ".swm")], 3, 5),
    "S": (zon(COR + "hybrid/bam1.zon"), 1, 4),
    "D": (zon(COR + "dust/dust-demo.zon"), 1, 9),
    "K": (zon(COR + "dusk/dusk-first.zon"), 1, 5),
    "P": ([(COR + "dusk/acid-demo.it", ".it")], 1, 3),
    "I": ([(COR + "inst/env-decay.it", ".it")], 1, 7),
}


def one_list(letter):
    def run(home):
        files, at, to = LISTS[letter]
        s = Song(home, files)
        was = s.sound()
        a, b = f"{letter}{at:02X}", f"{letter}{to:02X}"
        s.to_list(letter).move(at, to, True, rf"{a} .*{NOW}.* - the patterns went with it - \^Z takes it back")
        s.save()
        if s.sound() != was:
            raise Fail("another sound")
        moved = s.save()
        s.z(rf"undo {b} \+ \d+ others? MOVE  \(0 more\)").y(rf"redo {a} \+ \d+ others? MOVE  \(0 more\)")
        s.is_(moved, "^Y")
        s.z(rf"undo {b} \+ \d+ others? MOVE").is_(s.first, "one ^Z")
        # ... and the patterns stay: the notes play another one then
        s.to_list(letter).move(at, to, False, r"the patterns stay - \^Z")
        if letter in "DK":  # the default patch in both: the same sound, another number
            s.changed("a.zon")
        else:
            s.save()
            if s.sound() == was:
                raise Fail("the patterns stay, and the sound is the same: nothing was moved")
        s.move(to, at, False, r"the patterns stay - \^Z").is_(s.first, "moved back by hand")
        s.asks(False)
        return f"{a} to {b}: the same sound with its patterns, one ^Z, ^Y, and back by hand"
    return run


for _l in LISTS:
    CASES["keys-list-" + _l.lower()] = one_list(_l)


@case
def sample_in_a_song_with_instruments(home):
    s = Song(home, [(COR + "inst/env-decay.it", ".it")])
    was = s.sound()
    s.to_list("P").popup(1).burst("0 2")
    s.says("What plays it goes with it:", r"\d+ I## follows?", no=("UPDATE PATTERNS",))
    s.keys("space enter", rf"P01 .*{NOW}.* - its I## and K## follow - \^Z takes it back")
    s.save()
    if s.sound() != was:
        raise Fail("another sound")
    s.z(r"undo P02 \+ \d+ others? MOVE").is_(s.first, "one ^Z")
    return "no checkbox; its I## follow; the same sound"


@case
def what_it_says(home):
    s = Song(home, [(SWM + "60minuteman.swm", ".swm")]).to_list("W").popup(3)
    s.says(r"MOVE W03 CLAPS", r"TO\s+03\S*\s+its number now", r"\[ \] UPDATE PATTERNS", no=("notes in",))
    s.keys("enter").says("MOVE W03")  # its own number: nothing
    s.burst("0 5").says(r"W05 VOCCHORD - they swap places", r"\d+ notes in \d+ patterns say W05: they play CLAPS", r"\d+ notes in \d+ patterns say W03: they play VOCCHORD")
    s.burst("space").says(r"\[x\] UPDATE PATTERNS", r"\d+ notes in \d+ patterns go with it, \d+ in \d+ come the other way")
    s.keys("down").says(r"W06 SOLOVOC2").keys("up up").says(r"W04 GUITAR")
    s.burst("1 4").says(r"W14 is empty", r"go with it", no=("the other way",))
    s.burst("2 5").says(r"no such slot: 01 to 24").keys("enter").says("MOVE W03")
    s.burst("0 0").says(r"no such slot").keys("enter").says("MOVE W03")
    s.keys("esc").says(no=("MOVE W03",))
    s.asks(False)
    s.to_list("W").move(20, 21, False, "both slots are empty - nothing to move")
    return "who stands there, both counts, the end; ENTER on its own number and past the end does nothing"


def first_of(ext):
    return [(SWM + next(f for f in sorted(os.listdir(os.path.join(pd.ROOT, SWM))) if f.endswith(ext)), ext)]


def list_end(files, letter, last):
    def run(home):
        s = Song(home, files)
        s.to_list(letter).popup(1).burst("0 0" if last == "FF" else "f f").says(rf"no such slot: 01 to {last}")
        s.keys("down").burst(" ".join(last.lower())).keys("enter", rf"is {letter}{last} now")
        s.z(rf"undo {letter}{last} \+ \d+ others? MOVE").home()
        return f"{letter}{last} takes one, and nothing is past it"
    return run


for _n, *_a in (
        ("w-1-sid", [(SWM + "60minuteman.swm", ".swm")], "W", "24"), ("w-2-sid", first_of(".sws"), "W", "1D"),
        ("w-4-sid", first_of(".swq"), "W", "16"), ("s", zon(COR + "hybrid/bam1.zon"), "S", "24"), ("d", zon(COR + "dust/dust-demo.zon"), "D", "20"),
        ("k", zon(COR + "dusk/dusk-first.zon"), "K", "20"), ("p", [(COR + "dusk/acid-demo.it", ".it")], "P", "FF")):
    CASES["keys-end-" + _n] = list_end(*_a)


@case
def co_play(home):
    s = Song(home, zon(COR + "coplay/co-demo.zon"))
    zn = s.sound()
    s.to_list("W").move(2, 9, True)
    s.save()
    if s.sound() != zn:
        raise Fail("W02 to W09: another sound")
    s.changed("a.swm")
    s.to_list("P").move(1, 4, True)
    s.save()
    if s.sound() != zn:
        raise Fail("P01 to P04: another sound")
    s.changed("a.swm", "a.it")
    s.z(r"undo P04 .*MOVE").changed("a.swm")
    s.to_list("W").slot(9).z(r"undo W09 .*MOVE").is_(s.first, "both undone")
    return "each half its own file, the same sound"


@case
def while_it_plays(home):
    for files, letter, at, to in ([(SWM + "60minuteman.swm", ".swm")], "W", 3, 5), (zon(COR + "dust/dust-demo.zon"), "D", 1, 9), ([(COR + "dusk/acid-demo.it", ".it")], "P", 1, 2):
        s = Song(home, files, letter)
        was = s.sound()
        s.keys("f5").to_list(letter).move(at, to, True).keys("f5").d.pump(0.5)
        s.save()
        if s.sound() != was:
            raise Fail(f"{letter}##: another sound")
        s.keys("f8").z("MOVE").is_(s.first, "one ^Z")
        s.d.quit()
    return "a W##, a D## and a P##, moved and taken back in a playing song"


@case
def in_hand(home):
    # the next note says the new number; after ^Z the old one
    s = Song(home, [(COR + "dusk/acid-demo.it", ".it")]).to_list("P").move(1, 4, False, NOW)
    s.keys("f2 + + + + + + home z").says(r"C-\d 04 ")
    s.keys("^z").to_list("P").z(r"undo P04 \+ 1 other MOVE")
    if not re.search(r"P01", "\n".join(s.d.rows()[2:5])):
        raise Fail("where is P01?")
    s.keys("f2 z").says(r"C-\d 01 ")
    s.keys("^z")
    s.home()
    # W##, the grid of a .swm
    w = Song(home, [(SWM + "60minuteman.swm", ".swm")], "w").to_list("W").move(3, 20, False, NOW)
    w.keys("f2 z").says(r"00 \S+ 14 ")
    return "P04 on the grid after the move, P01 again after ^Z"


@case
def in_an_editor(home):
    s = Song(home, [(SWM + "60minuteman.swm", ".swm")]).to_list("W").slot(3).keys("right down down")
    page = s.d.rows()[2][24:60]
    s.keys("^p").burst("m o v e enter").d.see("── MOVE W03 ", None)
    s.burst("0 5").keys("enter", rf"W03 .*{NOW}")
    if s.d.rows()[2][24:60] != page:
        raise Fail(f"another instrument in the editor: {page} / {s.d.rows()[2][24:60]}")
    s.keys("7", None).z(r"undo W05 BYTE \w\w  \(1 more\)").z(r"undo W05 \+ 1 other MOVE  \(0 more\)")
    if s.d.rows()[2][24:60] != page:
        raise Fail("^Z in the editor shows another instrument")
    s.keys("7", None).z(r"undo W03 BYTE")
    s.home()
    return "its editor stays open on it, there and back"


@case
def slot_patch(home):
    s = Song(home, zon(COR + "dust/dust-demo.zon")).keys("f12")
    row = lambda: next((r for r in s.d.rows() if re.search(r"DUST1: .*playing patch", r)), "")  # noqa: E731
    for _ in range(40):
        if row():
            break
        s.d.keys("down").pump(0.05)
    if "patch D01" not in row():
        raise Fail("no DUST1 row on the PROJECT page")
    s.to_list("D").popup(1).burst("0 9").says(r"D09 is free: the default patch", r"1 DUST slot follows")
    s.keys("enter", r"D01 .* is D09 now, D01 is the default patch - the patterns stay").keys("f12").says(r"patch D09")
    text = s.save()["a.zon"].decode()
    if ".patch = 9" not in text:
        raise Fail("the saved slot does not say D09")
    s.to_list("D").z(r"undo D09 \+ 2 others MOVE  \(0 more\)").keys("f12").says(r"patch D01")
    s.is_(s.first, "^Z on the list")
    s.keys("f12").y(r"redo DUST1 \+ 2 others MOVE").says(r"patch D09").z(r"undo DUST1 \+ 2 others MOVE").says(r"patch D01")
    s.is_(s.first, "^Z on the PROJECT page")
    return "DUST1 plays D01, D09, D01: ^Z on the list, or on its row of the PROJECT page"


@case
def paste(home):
    s = Song(home, [(SWM + "60minuteman.swm", ".swm")]).to_list("W").popup(3).burst("0 5")
    for text in b"05\r", b"5\r\r", b" 7\r", b"\r06", b"w05\r":
        os.write(s.d.fd, text)
        s.d.pump(0.25)
        s.says("MOVE W03")
    s.keys("esc").d.pump(0.1)
    s.asks(False)
    s.is_(s.first, "after the pastes")
    s.to_list("W").move(3, 5).z("MOVE")
    return "five of them, and nothing has moved; an ENTER alone does"


@case
def small_window(home):
    ct.ROWS, ct.COLS = 24, 80
    s = Song(home, [(SWM + "60minuteman.swm", ".swm")]).to_list("W").popup(3).burst("0 5")
    s.says(r"╭── MOVE W03 CLAPS\S* ─+╮", r"they swap places", r"\d+ notes in \d+ patterns say W05: they play CLAPS\S* then", r"╰─+ 0-F .* ESC ──╯")
    s.burst("space").says(r"\d+ notes in \d+ patterns go with it, \d+ in \d+ come the other way")
    s.keys("enter", r"W03 CLAPS\S* is W05 now").z("MOVE").home()
    return "80x24: the popup and its lines whole"


@case
def the_patterns_stay(home):
    """His own case: the pattern asks for 05, the instrument stands on 03."""
    s = Song(home, [(COR + "dusk/acid-demo.it", ".it")])
    dump = lambda: [subprocess.run([BIN, "--dump-pat", f"{p:X}", s.box.path("a.it")], capture_output=True, text=True).stdout for p in range(8)]  # noqa: E731
    was = dump()
    if not any(re.search(r"[A-G][-#]\d 01", p) for p in was):
        raise Fail("this song has no P01 notes")
    s.to_list("P").move(1, 2, False, r"P01 \S+.* is P02 now, .* - the patterns stay")
    s.save()
    if dump() != was:
        raise Fail("a pattern has changed")
    return "every pattern reads as before"


@case
def a_part_alone(home):
    s = Song(home, [(COR + "inst/env-decay.it", ".it")]).to_list("P").move(1, 2, False, NOW)
    # P01 gets a newer step: a value of its editor
    s.slot(1).keys("right down down down sright esc")
    s.slot(2).z(r"undo MOVE in P02 only - P01 was changed after it")
    s.slot(1).z(r"undo P01 .*\(1 more\)", r"undo MOVE in P01 only - P02 has undone it already")
    s.to_list("I").slot(1).z(r"undo MOVE in I01 only - P\d\d \(and 1 more\) has undone it already")
    s.home()
    return "P02, then P01, then I01: each its own part, and the old song"


@case
def the_history(home):
    s = Song(home, [(SWM + "60minuteman.swm", ".swm")]).to_list("W").move(3, 5, True)
    s.keys("right down down 7 esc").d.keys("^u").see(r"UNDO - W05", None)
    s.says(r"BYTE .*\n.*MOVE W03 > W05 .CLAPS\S*. +\d+ things")
    s.keys("down enter", r"travel: undid 2 step\(s\) in W05").says(r"UNDO - W05").keys("esc")
    s.is_(s.first, "travelled back")
    s.slot(3).d.keys("^u").see(r"UNDO - W03", None)
    s.says(r"MOVE W03 > W05 .CLAPS")
    s.keys("esc")
    s.home()
    # an I## that followed, and a phrase
    p = Song(home, [(COR + "inst/env-decay.it", ".it")], "p").to_list("P").move(1, 2, False, NOW)
    p.to_list("I").slot(1).d.keys("^u").see(r"MOVE  SAMPLE MAP", None)
    p.keys("esc").z(r"undo I01 \+ 2 others MOVE").home()
    return "ALT+U on both slots and on an I## that followed; the travel"


@case
def over_the_export_cap(home):
    s = Song(home, zon(COR + "hybrid/twosid-demo.zon")).to_list("S")
    s.move(1, 0x24, True, r"S01 is S24 now, the patterns went with it - pool is 36, over a 2SID SID-Wizard's cap of 29: EXPORT WILL REFUSE")
    s.z(r"undo S24 .*MOVE").move(1, 0x1D, True, r"the patterns went with it").z("MOVE").home()
    return "S24 in a rig of two: the receipt says it; S1D is still inside"


# ------------------------------------------------------------------- sound

def swap_all(home, files):
    s = Song(home, files)
    was = s.hear()
    name = os.path.basename(files[0][0]).split(".")[0]
    done, back = 0, []
    lists = s.lists()
    for letter, used, last in lists:
        lo = 2 if letter == "W" else 1
        if letter in "DK":
            used = max(used, 1)  # the default patch counts as none, and D01 plays it
        if used < lo or (letter in "DK" and name in RANDOM):
            continue
        s.to_list(letter)
        # to an empty one at the end, the last one to its place, and a swap
        far = min(last, used + 3) if letter in "PI" else last
        plan = [(lo, far)] + ([(used, lo)] if used > lo else []) + [(far, lo + 1)]
        for at, to in plan:
            if at == to:
                continue
            # a P## in a song with instruments has no checkbox: the I## list is there then
            s.move(at, to, letter != "P" or "I" not in [x[0] for x in lists], NOW)
            back.append((letter, to))
            done += 1
    if not done:
        raise Fail("no list with an instrument to move")
    s.save()
    now = s.hear()
    for letter, to in reversed(back):
        s.to_list(letter).slot(to).z(rf"undo {letter}{to:02X}( \+ \d+ others?)? MOVE")
    s.is_(s.first, "all of it undone")
    if now() != was():
        raise Fail(f"another sound after {done} moves")
    return f"{done} moves, the same sound, and the old file"


def songs():
    out = {}
    root = lambda *p: sorted(os.listdir(os.path.join(pd.ROOT, *p)))  # noqa: E731
    for folder in [SWM] + [OTHERS] * FOREIGN:  # banditradio is in both: the second is SID-Wizard's own
        for f in root(folder):
            stem, ext = os.path.splitext(f)
            if ext in (".swm", ".sws", ".swt", ".swq") and stem not in READS_ON and stem not in ("chord-demo", "phrase-lens"):  # two small files of ours
                out["swm-" + stem] = [(folder + f, ext)]
    for f in root("gallery/it"):
        out["it-" + f[:-3]] = [("gallery/it/" + f, ".it")]
    out["it-hybrid-demo"] = [(COR + "hybrid/hybrid-demo.it", ".it")]
    out["zon-sends"] = zon(COR + "sends.zon")
    if FOREIGN:
        out["zon-test1"] = zon("local/_corpus/old-demos/test1.zon")  # 58 channels, two chips
    only = ("dust-cloud.zon", "dusk-poly.zon")  # RANDOM, and no other list
    for folder in "dust", "dusk", "hybrid", "coplay":
        for f in root(COR, folder):
            if f.endswith(".zon") and f not in only:
                out["zon-" + f[:-4]] = zon(f"{COR}{folder}/{f}")
    return out


for _n, _f in songs().items():
    CASES["sound-" + _n] = lambda home, f=_f: swap_all(home, f)


def run(name):
    home = tempfile.mkdtemp(prefix="move-to-")
    t0 = time.time()
    try:
        return name, True, CASES[name](home), time.time() - t0
    except Fail as e:
        return name, False, str(e), time.time() - t0
    except Exception as e:  # a tool's own slip is a red case, not a dead run
        return name, False, f"{type(e).__name__}: {e}", time.time() - t0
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
    with cf.ProcessPoolExecutor(jobs, max_tasks_per_child=1) as pool:
        for name, ok, note, took in pool.map(run, names):
            bad += not ok
            if not ok or not name.startswith("sound") or "-v" in argv:
                print(f"{'ok  ' if ok else 'FAIL'} {name:40} {took:5.1f} s  {note}", flush=True)
    print(f"{len(names) - bad} of {len(names)} pass")
    if not FOREIGN:
        print(f"NOT RUN: 47 of SID-Wizard's tunes and one project, {os.path.dirname(OTHERS[:-1])}/ is not here")
    return bad != 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
