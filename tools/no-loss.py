#!/usr/bin/env python3
"""NO WORK IS LOST (XXXIV.2d1). Four laws, each through the real keys:

  open   a song opened over another one IS the session `duet <that song>`:
         every page reads the same, `^Z` has nothing, `^S` writes that song's
         own files with the same bytes, and every other file stands.
         Every kind over every kind, with a loud old song.
  edit   an edit no undo step carries still counts as unsaved: `^N` asks.
  save   a save that fails leaves every old file as it was, and nothing beside
         them; links, permissions and pipes stay what they are, and a read-only
         disk (a real image, on a Mac) is named, with SAVE AS as the way out. A
         text output (`--dump x > f`) arrives whole. The name one types is the
         name of the file, and a song sounds the same after it (XXXV.2).
  chip   a module opens on the chip its `X.swm.chip` names, on every road, and
         every save of it keeps that file true, or leaves it alone (XXXIV.2e).

  python3 tools/no-loss.py              # every case, under a minute; exit 0 = all pass
  python3 tools/no-loss.py --only save

Songs are copied to a scratch folder first, HOME is one too. DUET_BIN drives
another build."""
import concurrent.futures as cf
import glob
import importlib.util
import os
import re
import resource
import shutil
import stat
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import ptydrive as pd  # noqa: E402

import mkit as mk  # noqa: E402

spec = importlib.util.spec_from_file_location("clip_two", os.path.join(HERE, "clip-two.py"))
ct = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ct)
Duet, Fail = ct.Duet, ct.Fail

SWM, CORPUS = "tests/corpus/swm/", "tests/corpus/"
# what a project can hold and a song file cannot: all of it has to go
LOUD = """    .mixer = .{
        .it_sum = .{ .fader = .{ .on = true, .db = -9 } },
        .master = .{ .eq = .{ .on = true, .lo = 6 } },
        .sid_mute = .{.{ .chip = 1, .voice = 2 }},
        .chan_send = .{.{ .idx = 1, .dly = 40, .rev = 30 }},
        .fx = .{ .reverb = .{ .on = true, .space = "hall", .decay = 80, .ret = 3.0 } },
    },
    .chords = .{ 0, 4, 7, 126 },
    .markers = .{.{ .pattern = 0, .row = 2, .chan = 1, .value = 7 }},
}"""
OLD, NEW = {}, {}


def kind(table, name, *files):
    table[name] = files


for table, stem in (OLD, "old"), (NEW, "new"):
    a = stem == "old"
    kind(table, "it", (CORPUS + ("dusk/acid-demo.it" if a else "hybrid/bam1.it"), ".it"))
    kind(table, "swm", (SWM + ("60minuteman.swm" if a else "clear-sky.swm"), ".swm"))
    kind(table, "sws", (SWM + ("chb-stickman.sws" if a else "childhood.sws"), ".sws"))
    kind(table, "zon", (CORPUS + "coplay/co3-demo.zon", ".zon"), (CORPUS + "coplay/co3-demo.it", ".it"))
    kind(table, "duo", (CORPUS + "coplay/co-demo.zon", ".zon"), (CORPUS + "coplay/co-demo.it", ".it"),
         (CORPUS + "swm/congabeat.swm", ".swm"))
kind(OLD, "pair", (CORPUS + "dusk/acid-demo.it", ".it"), (SWM + "60minuteman.swm", ".swm"))
kind(OLD, "none")

PAGES = ["f2", "f2 cdown", "f2 cdown tab", "f4", "f11", "f12"]


def put(folder, stem, files):
    """The files of one song, under a name of their own."""
    for src, ext in files:
        data = open(os.path.join(pd.ROOT, src), "rb").read()
        if ext == ".zon":
            text = re.sub(r'\.it = "[^"]*"', f'.it = "{stem}.it"', data.decode())
            text = re.sub(r'\.swm = "[^"]*"', f'.swm = "{stem}.swm"', text)
            if stem == "old":
                text = text.rstrip().removesuffix("}") + LOUD
            data = text.encode()
        with open(os.path.join(folder, stem + ext), "wb") as f:
            f.write(data)


def tree(folder):
    return {f: open(os.path.join(folder, f), "rb").read() for f in sorted(os.listdir(folder))}


class Box:
    """A HOME with a folder of songs in it."""

    def __init__(self, home, name="x"):
        self.home = os.path.join(home, name)
        self.dir = os.path.join(self.home, "songs")
        os.makedirs(self.dir)

    def path(self, name):
        return os.path.join(self.dir, name)

    def duet(self, *args):
        return Duet(self.home, *args, per=0.05, cwd=self.dir)

    def copies(self):
        """The rescue copies in this HOME."""
        return glob.glob(os.path.join(self.home, ".local/share/duet/rescue/*/*/song.zon"))

    def forget(self):
        """It ended with unsaved work, and the next one would be offered it."""
        shutil.rmtree(os.path.join(self.home, ".local/share/duet/rescue"), ignore_errors=True)

    def same(self, was, but=()):
        now = tree(self.dir)
        for f in sorted(set(was) | set(now)):
            if f not in but and was.get(f) != now.get(f):
                raise Fail(f"{f} is {'gone' if f not in now else 'new' if f not in was else 'another file now'}")


def go_on(d, said):
    """The open is done at once, or it asks about unsaved work: DON'T SAVE."""
    up = lambda: "UNSAVED CHANGES" in "\n".join(d.rows())  # noqa: E731
    if settle(lambda: up() or re.search(said, d.rows()[0])) and up():
        d.keys("left enter")
    d.see(said)


def open_(d, name):
    d.keys("^o")
    time.sleep(0.05)
    os.write(d.fd, name.encode())
    d.pump(0.2)
    go_on(d.keys("enter"), r"OPENED " + re.escape(name))


def no_sign(d):
    """Wait until the big name of a page one has just gone to has faded: it is no part of the page.
    A frame comes row by row, from the top: while the name's last corner stands, the rows above
    it may be new and the ones below them old."""
    for _ in range(20):
        if not any("┏" in r or "┛" in r for r in d.rows()):
            return
        d.pump(0.1)
    raise Fail("the big name does not go")


def body(d, hand=True):
    """The screen without the figures that move, and without the RECENT list;
    without `hand`, not the sound in hand either (the grid's last row)."""
    no_sign(d)
    out = []
    for i, r in enumerate(d.rows()):
        r = re.sub(r"[▀▄█▌▐]", " ", r).rstrip()
        if re.match(r"\s*RECENT ", r):
            break
        if i > 0:
            out.append(r if hand else re.sub(r"\S+ \S+(?=  GRID )", "", r))
    return out


def asked(d):
    """The question about unsaved work is up; ESC, and it is not."""
    d.see(r"UNSAVED CHANGES", None)
    d.keys("esc")
    if not settle(lambda: "UNSAVED CHANGES" not in "\n".join(d.rows())):
        raise Fail("ESC does not cancel the question")


def settle(ask, timeout=3.0):
    end = time.time() + timeout
    while not (held := ask()) and time.time() < end:
        Duet.live[0].pump(0.05)
    return held


def twins(a, b, what, hand):
    if settle(lambda: body(a, hand) == body(b, hand)):
        return
    for i, (x, y) in enumerate(zip(body(a, hand), body(b, hand)), 1):
        if x != y:
            raise Fail(f"{what}: another screen than started alone\n       row {i}: {x}\n       row {i}: {y}")
    raise Fail(f"{what}: another screen than started alone")


def main_file(files, stem):
    return stem + files[0][1]


# ------------------------------------------------------------------- open

def opened(home, old, new):
    x, y = Box(home, "x"), Box(home, "y")
    put(x.dir, "old", OLD[old])
    for b in x, y:
        put(b.dir, "new", NEW[new])
    name = main_file(NEW[new], "new")
    args = [f"old{ext}" for _, ext in OLD[old]] if old == "pair" else [main_file(OLD[old], "old")] if OLD[old] else []
    a = x.duet(*args)
    b = y.duet(name)
    # an edit, a fader, a send: what the old song has in its hand (and the
    # mixer back on its first face, which is the user's and not the song's)
    a.keys("up f2 right 0 2 f2 cdown sup sup f2 cdown tab sup tab tab f2")
    was = tree(x.dir)
    open_(a, name)
    # a co-play .zon over a module has W01 in hand where a fresh start has P01:
    # older than this gate, and a .zon's opening is not its subject
    hand = not (new == "duo" and old in ("swm", "sws"))
    for page in PAGES:
        for d in a, b:
            d.keys("f8 " + page)
        twins(a, b, page, hand)
    for page in PAGES:
        a.keys(page + " ^z").see(r"(?i)nothing to undo")
    for d in a, b:
        d.keys("f2 ^s").see(r"SAVED new\.")
        d.pump(0.1)
    own = [f"new{ext}" for _, ext in NEW[new]]
    x.same(was, own)
    alone = tree(y.dir)
    for f in own:
        if tree(x.dir)[f] != alone[f]:
            raise Fail(f"{f}: other bytes than `duet {name}` saves")
    if new == "it":  # an .it holds little: a chip makes it a project, which holds all
        for b in a, b:
            b.keys("f12 " + "up " * 9 + "left left " + "down " * 7 + "sright").see(r"SID 1 ON")
            b.keys("^s")
            b.pump(0.2)
            b.keys("enter enter").see(r"SAVED new\.zon")
            b.pump(0.1)
        if tree(x.dir)["new.zon"] != tree(y.dir)["new.zon"]:
            raise Fail("new.zon: other bytes than the same steps in `duet new.it`")
    return f"{len(PAGES)} pages, {len(own)} file(s)"


def stale(home, keys, page=""):
    """An undo step of the old song pointed into its memory."""
    x = Box(home)
    put(x.dir, "old", OLD["it"])
    put(x.dir, "new", NEW["it"])
    a = x.duet("old.it")
    a.keys(keys)
    open_(a, "new.it")
    a.keys(page + " ^z").see(r"(?i)nothing to undo")
    a.keys("f2").see(r"PATTERN")
    return "alive, nothing to undo"


def broken(home, ext):
    """A file that cannot be read costs nothing: song, undo and path stand."""
    x = Box(home)
    put(x.dir, "old", OLD["zon"])
    with open(x.path("bad" + ext), "wb") as f:
        f.write(b"no song at all" * 9)
    was = tree(x.dir)
    a = x.duet("old.zon")
    a.keys("f2 right 0 2")
    a.pump(0.2)
    screen = body(a)
    a.keys("^o")
    os.write(a.fd, ("bad" + ext).encode())
    a.pump(0.2)
    go_on(a.keys("enter"), r"OPEN FAILED: bad")
    if not settle(lambda: body(a) == screen):
        raise Fail("another screen than before")
    a.keys("^z").see(r"undo PATTERN")
    a.keys("^s").see(r"SAVED old\.zon")
    x.same(was, ["old.zon", "old.it"])
    return "the old session stands"


def recent(home):
    x = Box(home)
    put(x.dir, "old", OLD["zon"])
    put(x.dir, "new", NEW["it"])
    with open(os.path.join(x.home, "list"), "w") as f:
        f.write(os.path.realpath(x.path("new.it")) + "\n")
    was = tree(x.dir)
    a = x.duet("--recent-list", os.path.join(x.home, "list"), "old.zon")
    a.keys("f2 right 0 2 f12 " + "up " * 9 + "left left " + "down " * 4 + "enter down enter").see(r"then OPEN new\.it", None)
    a.keys("left enter").see(r"OPENED new\.it")
    for page in PAGES:
        a.keys(page + " ^z").see(r"(?i)nothing to undo")
    a.keys("^s").see(r"SAVED new\.it")
    x.same(was, ["new.it"])
    return "asks once, then as ^O"


def half(home):
    """XXXIV.5d: one name is the project, on the list and typed, and whoever opens
    a half of it reads which file is the whole song."""
    x = Box(home)
    put(x.dir, "p", OLD["duo"])
    put(x.dir, "q", NEW["it"])
    put(x.dir, "q", NEW["swm"])
    zon_of(x, "q.zon", "other.swm", it="p.it")  # it plays neither of them
    d = x.duet()
    d.keys("up")
    whole = lambda n: rf"OPENED p\{n} - p\.zon is the whole song"  # noqa: E731
    for typed, said in [("p", r"OPENED p\.zon"), ("p.", r"OPENED p\.zon"), ("p.it", whole(".it")), ("p.swm", whole(".swm")),
                        ("q.it", r"OPENED q\.it(?!.*whole)"), ("q.swm", r"OPENED q\.swm(?!.*whole)")]:
        d.keys("^o")
        d.see("OPEN: FILE", None)
        os.write(d.fd, typed.encode())
        d.pump(0.15)
        go_on(d.keys("enter"), said)
    d.quit()
    # RECENT opens the very file its row names
    with open(os.path.join(x.home, "list"), "w") as f:
        f.write(os.path.realpath(x.path("p.it")) + "\n")
    d = x.duet("--recent-list", os.path.join(x.home, "list"))
    d.keys("up " + TOP + "down " * 4 + "enter enter").see(whole(".it"))
    d.quit()
    for f, said in ("p.it", whole(".it")), ("./p.swm", whole(".swm")):
        d = x.duet(f)
        d.see(said)
        d.quit()
    d = x.duet("p.it", "p.swm")  # a pair is no half
    if "whole song" in d.text():
        raise Fail("two files on the command line, and it says one is a half")
    return "^O, RECENT, the command line"


def gone(home):
    """A project whose song file is not there says which one, and where (XXXV.2)."""
    x, n = Box(home), 0
    put(x.dir, "old", OLD["it"])
    os.mkdir(os.path.join(x.home, "far"))
    d = x.duet("old.it")
    where = r"\S*" + re.escape(x.dir[-20:])
    for files, zon in [("duo", None), ("swm", 'q.swm'), ("it", '../far/q.it')]:
        for f in list(tree(x.dir)):
            if f != "old.it":
                os.remove(x.path(f))
        put(x.dir, "p", OLD[files])
        if zon:
            zon_of(x, "p.zon", zon) if ".swm" in zon else open(x.path("p.zon"), "w").write(f'.{{ .version = 11, .name = "p", .it = "{zon}" }}\n')
        lost = [zon] if zon else ["p.it", "p.swm"]
        for f in lost:
            if not zon:
                os.rename(x.path(f), x.path("away"))
            d.keys("^o")
            d.see("OPEN: FILE", None)
            os.write(d.fd, b"p.zon")
            d.pump(0.2)
            name = os.path.basename(f)
            folder = where if "/" not in f else r"\S*/far"
            d.keys("enter").see(rf"OPEN FAILED: p\.zon plays {re.escape(name)}, and it is not in {folder}$")
            r = subprocess.run([pd.BIN, "--dump", "p.zon"], cwd=x.dir, capture_output=True, text=True)
            if r.returncode == 0 or f"cannot read ./{f}" not in r.stderr:
                raise Fail(f"the command line: {r.stderr}")
            if not zon:
                os.rename(x.path("away"), x.path(f))
            n += 1
    d.keys("f2 ^s").see(r"SAVED old\.it")  # the old session stood through all of it
    return f"{n} times, and on the command line"


def launch(home):
    """What the command line said about the chips holds for a song opened later."""
    x = Box(home)
    put(x.dir, "old", OLD["it"])
    put(x.dir, "new", NEW["swm"])
    shutil.copyfile(os.path.join(pd.ROOT, CORPUS, "hybrid/bam1.it"), x.path("next.it"))
    shutil.copyfile(os.path.join(pd.ROOT, CORPUS, "sid-wizard/bass-drum.swi"), x.path("a.swi"))
    a = x.duet("--sid-model", "6581", "--sid-channels", "5,6,7", "old.it", "a.swi")
    a.keys("f12").see(r"\[ 6581 \]", None)
    open_(a, "new.swm")
    a.keys("f12").see(r"\[ 6581 \]", None)
    open_(a, "next.it")
    a.keys("f12").see(r"\[ 6581 \].*1:1 1:2 1:3", None)
    a.keys("f2").see(r"1:1.*1:2.*1:3", None)
    return "6581 and channels 5,6,7 on both"


def dropped(home, first, second, label):
    x = Box(home)
    put(x.dir, "old", OLD["pair"])
    a = x.duet("old" + first)
    a.keys("f12 " + "down " * 3 + "right " * 4 + "enter")
    a.pump(0.2)
    os.write(a.fd, ("old" + second).encode())
    a.pump(0.2)
    a.keys("enter").see(r"CO-PLAY: old\S+ added")
    a.keys("f2 right 0 2 f11 down ains f12").see(rf"\[ {label} \]", None)
    a.keys("up " * 8 + "down " * 3 + "right " * 4 + "enter").see(rf"{label[:4]} old{second.replace('.', chr(92) + '.')}\?", None)
    a.keys("y").see(r"DROPPED")
    for page in PAGES:
        a.keys(page + " ^z").see(r"(?i)nothing to undo")
    asked(a.keys("^n"))
    return "no history, unsaved"


# ------------------------------------------------------------------- edit

EDITS = {
    "name": "f12 enter X enter",
    "author": "f12 down enter X enter",
    "multispeed": "f12 down down sright",
    "highlight": "f12 down down right sright",
    "phrase-len": "f12 down down right right sright",
    "subtune": "f11 up right enter",
}


def edited(home, keys):
    x = Box(home)
    put(x.dir, "old", OLD["swm"])
    was = tree(x.dir)
    a = x.duet("old.swm")
    a.keys(keys)
    a.pump(0.2)
    asked(a.keys("^n"))
    a.keys("f2 ^s").see(r"SAVED old\.swm")
    a.pump(0.1)
    if tree(x.dir) == was:
        raise Fail("the file is the same: that was no edit")
    a.keys("^n").see(r"NEW SONG")
    return "asks, saves, asks no more"


def rail(home):
    x = Box(home)
    put(x.dir, "old", OLD["swm"])
    a = x.duet("old.swm")
    a.keys("f12 down down sleft").see(r"MULTISPEED 1x")
    a.keys("^n").see(r"NEW SONG")
    return "a nudge against the rail is no edit"


# ------------------------------------------------------------------- save

def edit_and_fail(d, said):
    d.keys("up f2 right 0 2 ^s").see(said)
    d.pump(0.1)


def limited(home, files, said):
    """A write limit of 8 KB stands in for a full disk."""
    x = Box(home)
    put(x.dir, "old", files)
    was = tree(x.dir)
    soft, hard = resource.getrlimit(resource.RLIMIT_FSIZE)
    resource.setrlimit(resource.RLIMIT_FSIZE, (8192, hard))
    a = x.duet(main_file(files, "old"))
    resource.setrlimit(resource.RLIMIT_FSIZE, (soft, hard))
    edit_and_fail(a, said)
    x.same(was)
    asked(a.keys("^n"))
    return "every old file stands"


def duet_it(home):
    """XXXIV.5d: SAVE AS DUET of an .it that fails: no half of a project, the old
    .it stands, and the song is still that .it's."""
    x = Box(home)
    put(x.dir, "old", OLD["it"])
    was = tree(x.dir)
    soft, hard = resource.getrlimit(resource.RLIMIT_FSIZE)
    resource.setrlimit(resource.RLIMIT_FSIZE, (8192, hard))
    a = x.duet("old.it")
    resource.setrlimit(resource.RLIMIT_FSIZE, (soft, hard))
    a.keys("up f2 right 0 2")
    for name in "", "bksp " * 3 + "n e w ":
        a.keys(DUET_AS + " " + name + "enter")
        if not name:
            a.see(r"WRITE INTO old\.it\?", None)
            a.keys("left enter")
        a.see(r"SAVE FAILED: \w+\.it: too big for this disk - nothing changed")
        x.same(was)
        if "[IT]" not in a.rows()[1]:
            raise Fail(f"it is another song now: {a.rows()[1]}")
    asked(a.keys("^n"))
    return "its own name and another: nothing is written"


def sheet(home):
    """The wav sheet over an old .wav: the old one stands until the new is whole."""
    x = Box(home)
    put(x.dir, "old", OLD["it"])
    with open(x.path("old.wav"), "wb") as f:
        f.write(b"an old sheet")
    was = tree(x.dir)
    soft, hard = resource.getrlimit(resource.RLIMIT_FSIZE)
    for limit in 8192, soft:
        resource.setrlimit(resource.RLIMIT_FSIZE, (limit, hard))
        a = x.duet("old.it")
        resource.setrlimit(resource.RLIMIT_FSIZE, (soft, hard))
        a.keys("f4 ^p s h e e t enter").see(r"WRITE WAV", None, 30)
        a.keys("down " * 4 + "enter").see(r"WRITE THE WAV SHEET", None)
        a.pump(0.1)
        name = a.see(r"❯ ([^█│]*)", None)[0].group(1).strip()
        a.keys("bksp " * len(name))
        a.keys("o l d enter").see(r"old\.wav EXISTS - ENTER overwrites", None)
        x.same(was)
        if limit == 8192:
            a.keys("enter").see(r"SHEET FAILED: old\.wav: too big for this disk - nothing changed")
            x.same(was)
        else:
            a.keys("enter").see(r"WROTE old\.wav")
        a.quit()
    x.same(was, ["old.wav"])
    now = tree(x.dir)["old.wav"]
    if now[:4] != b"RIFF" or int.from_bytes(now[4:8], "little") != len(now) - 8:
        raise Fail("old.wav is no whole wav")
    return "the old one stood, then the new one"


def read_only(home):
    x = Box(home)
    put(x.dir, "old", OLD["duo"])
    os.chmod(x.path("old.zon"), 0o444)
    was = tree(x.dir)
    a = x.duet("old.zon")
    edit_and_fail(a, r"SAVE FAILED: old\.zon: no write permission - nothing changed")
    x.same(was)
    asked(a.keys("^n"))
    os.chmod(x.path("old.zon"), 0o644)
    a.keys("^s").see(r"SAVED old\.zon \+ old\.it \+ old\.swm")
    return "three files stood, then three are written"


def read_only_disk(home):
    """A song opened inside a DMG: SAVE says that nothing goes there and asks for
    a folder, the home folder first, under the song's own name. A WAV goes there, too."""
    if not shutil.which("hdiutil"):
        return "NOT RUN: a disk image needs a Mac"
    x = Box(home)
    src, disk = os.path.join(home, "src"), x.path("disk")
    os.makedirs(src)
    os.makedirs(disk)
    for k in "duo", "it", "swm":
        put(src, k, OLD[k])
    image = os.path.join(home, "songs.dmg")
    subprocess.run(["hdiutil", "create", "-quiet", "-srcfolder", src, image], check=True)
    subprocess.run(["hdiutil", "attach", "-quiet", "-readonly", "-nobrowse", "-mountpoint", disk, image], check=True)
    try:
        for name in "it.it", "swm.swm", "duo.zon":
            d = Duet(x.home, name, per=0.05, cwd=disk)
            edit_and_fail(d, re.escape(name) + r" lies where nothing can be written - pick a folder for yours")
            d.see(r"DIR ▾ ~ ", None)
            d.see(r"❯ " + os.path.splitext(name)[0], None)
            asked(d.keys("esc ^n"))
            if name != "duo.zon":
                d.quit()
                x.forget()
        d.keys("^e").see("EXPORT AUDIO", None)
        d.see("the name - written in your home folder", None)
        d.keys("down " * 4 + "enter").see(r"BOUNCED  duo\.wav in your home folder", None, 60)
        d.keys("enter")
        # BKSP takes the name's letters
        d.keys("^s" + " bksp" * len("duo")).see(r"❯ [ █]*│", None)
        d.keys("m i n e enter").see(r"SAVED mine\.zon \+ mine\.it \+ mine\.swm")
        d.keys("^n")
        if settle(lambda: "UNSAVED CHANGES" in "\n".join(d.rows()), 0.3):
            raise Fail("saved elsewhere, and still unsaved")
        d.quit()
    finally:
        subprocess.run(["hdiutil", "detach", "-quiet", "-force", disk], check=False)
    got = sorted(f for f in os.listdir(x.home) if os.path.isfile(os.path.join(x.home, f)))
    want(got, ["duo.wav", "mine.it", "mine.swm", "mine.zon"], "in the home folder")
    return "three kinds asked where, a WAV and the project in the home folder"


def closed_folder(home):
    """No new file may be made here, and the old ones may be written."""
    x, y = Box(home, "x"), Box(home, "y")
    for b in x, y:
        put(b.dir, "old", OLD["zon"])
    os.chmod(x.dir, 0o555)
    try:
        for b in x, y:
            edit_and_fail(b.duet("old.zon"), r"SAVED old\.zon")
        if tree(x.dir) != tree(y.dir):
            raise Fail("other bytes than in an open folder")
    finally:
        os.chmod(x.dir, 0o755)
    return "saved the old way"


def linked(home):
    x, y = Box(home, "x"), Box(home, "y")
    for b in x, y:
        put(b.dir, "old", OLD["zon"])
    real = os.path.join(x.home, "real")
    os.mkdir(real)
    shutil.move(x.path("old.it"), os.path.join(real, "far.it"))
    os.symlink("../real/far.it", x.path("old.it"))
    os.chmod(x.path("old.zon"), 0o600)
    for b in x, y:
        edit_and_fail(b.duet("old.zon"), r"SAVED old\.zon")
    if os.readlink(x.path("old.it")) != "../real/far.it":
        raise Fail("the link is a file now")
    if tree(x.dir) != tree(y.dir) or os.listdir(real) != ["far.it"]:
        raise Fail("other bytes than without a link, or a file left behind")
    if stat.S_IMODE(os.stat(x.path("old.zon")).st_mode) != 0o600:
        raise Fail("other permissions than before")
    return "the link and 0600 stay"


def piped(home):
    """The command line's writers into a pipe: straight, whatever its name."""
    x = Box(home)
    put(x.dir, "old", OLD["zon"])
    put(x.dir, "tune", OLD["swm"])
    n = 0
    for args, out in ((["--resave"], "it"), (["--resave"], "swm"), (["--resave"], "zon"), (["--export-swm"], "swm")):
        src = "tune.swm" if (args[0], out) == ("--resave", "swm") else "old.zon" if out != "it" else "old.it"
        plain, pipe, link = (x.path(f"{s}.{out}") for s in ("plain", "pipe", "link"))
        subprocess.run([pd.BIN, *args, plain, x.path(src)], check=True, capture_output=True)
        want = open(plain, "rb").read()
        os.symlink("/dev/stdout", link)
        got = subprocess.run([pd.BIN, *args, link, x.path(src)], check=True, capture_output=True).stdout
        with open(x.path("caught"), "wb") as f:  # ... and stdout can BE a file
            subprocess.run([pd.BIN, *args, link, x.path(src)], check=True, stdout=f, stderr=subprocess.DEVNULL)
        os.mkfifo(pipe)
        cat = subprocess.Popen(["cat", pipe], stdout=subprocess.PIPE)
        subprocess.run([pd.BIN, *args, pipe, x.path(src)], check=True, capture_output=True, timeout=20)
        if not want or not want == got == cat.communicate(timeout=20)[0] == open(x.path("caught"), "rb").read():
            raise Fail(f"{args[0]} .{out}: other bytes through a pipe")
        if not os.path.islink(link) or not stat.S_ISFIFO(os.stat(pipe).st_mode):
            raise Fail(f"{args[0]} .{out}: the pipe is a file now")
        for f in plain, pipe, link, x.path("caught"):
            os.remove(f)
        n += 1
    return f"{n} writers: /dev/stdout, a file behind it, a named pipe"


def named(home):
    """XXXV.2, the save dialog: what one types is the name, whatever folder it
    fits; a folder opens with the cursor on it; a held BKSP stays in this one."""
    x = Box(home)
    os.mkdir(x.path("mysongs"))
    here = lambda: sorted(os.listdir(x.dir)) + sorted(os.listdir(x.path("mysongs")))  # noqa: E731
    at = lambda name: rf"DIR ▾ \S*{re.escape(name)} +(OCT \d +)?\[tab"  # noqa: E731
    d = x.duet()
    d.keys("space f2 home z f10").see(r"❯ untitled", None)
    d.keys("m y s o n g").see(r"❯ mysong[ █]*│", None)
    d.see(r"▸ mysongs/", None)
    d.keys("enter").see(r"SAVED mysong\.zon \+ mysong\.it$")
    if here() != ["mysong.it", "mysong.zon", "mysongs"]:
        raise Fail(f"in the folder: {here()}")
    # an arrow or BKSP keeps the name; and a name of one's own is no suggestion
    for keys, name in ("2", "mysong2"), ("left 2", "mysong2"), ("bksp 2", "myson2"):
        d.keys(SAVE_AS).see(r"❯ mysong[ █]*│", None)
        d.keys(keys).see(rf"❯ {name}[ █]*│", None)
        d.keys("esc")
    # DOWN is on the folder, and ENTER opens it; UP is back on the name
    d.keys(SAVE_AS + " down up enter").see(r"mysong\.zon \+ \.it EXIST - ENTER overwrites", None)
    d.keys("down enter").see(at("/songs/mysongs"), None)
    d.keys("enter").see(r"SAVE: type a name first")
    d.see(at("/songs/mysongs"), None)
    d.keys("i n enter").see(r"SAVED in\.zon \+ in\.it$")
    if here() != ["mysong.it", "mysong.zon", "mysongs", "in.it", "in.zon"]:
        raise Fail(f"in the folders: {here()}")
    # a held BKSP, and the next press
    d.keys(SAVE_AS + " bksp " + "repbksp " * 20).see(at("/songs/mysongs"), None)
    d.keys("bksp").see(at(x.dir[-12:]), None)
    d.keys("n e w enter").see(r"SAVED new\.zon \+ new\.it$")
    # a dialog that opens a file goes up with a held BKSP, as before
    d.keys("^o bksp repbksp repbksp").see(at("/" + os.path.basename(os.path.dirname(home))), None)
    return "typed, kept, a folder, a held BKSP"


def panned(home):
    """XXXV.2: samples on CH53-CH64 and no chip on: the same sound after a save
    and a reopen. With a chip on no column from CH53 up holds samples, wherever
    the chip stands, and all of them go out muted (XXXV.5b)."""
    x = Box(home)
    s = mk.Song("wide")
    tone = s.add_sample("tone", mk.tone(period=48, cycles=900))
    p = s.pattern(rows=64)
    for i in range(12):
        p.set(4 * i, 52 + i, note="C-5", ins=tone)
    s.orders = [0]
    s.write(x.path("p.it"))
    with open(x.path("p.zon"), "w") as f:
        f.write('.{ .version = 11, .name = "p", .it = "p.it" }\n')

    def wav():
        subprocess.run([pd.BIN, "--render", "o.wav", "p.zon"], cwd=x.dir, check=True, capture_output=True)
        data = open(x.path("o.wav"), "rb").read()
        os.remove(x.path("o.wav"))
        return data

    muted = lambda: [c + 1 for c, b in enumerate(open(x.path("p.it"), "rb").read()[0x40:0x80]) if b & 128]  # noqa: E731
    was = wav()
    if max(was[44:]) == 0:
        raise Fail("the song is silent: the case shows nothing")
    for i in range(2):  # saved, opened again, saved again
        d = x.duet("p.zon")
        d.see(r"\[DUET\]", 1)
        d.keys("^s").see(r"SAVED p\.zon \+ p\.it")
        d.pump(0.1)
        if muted() or wav() != was:
            raise Fail(f"save {i + 1}: muted are {muted()}, and the sound is {'the same' if wav() == was else 'another one'}")
        d.quit()
    for f in "p.it", "p.zon":
        os.remove(x.path(f))
    put(x.dir, "p", OLD["zon"])  # ... and one whose SID 1 has CH04-CH06
    was = wav()
    d = x.duet("p.zon")
    d.keys("^s").see(r"SAVED p\.zon \+ p\.it")
    d.pump(0.1)
    if muted() != [4, 5, 6, *range(53, 65)] or wav() != was:
        raise Fail(f"with a chip on: muted are {muted()}")
    return "saved twice; with a chip on, its columns and CH53-CH64 are muted"


def both(home):
    """A project holds a module or S## instruments: the pair is never written."""
    pair = TOP + "down " * 3 + "right " * 4 + "enter"
    x = Box(home)
    put(x.dir, "s", OLD["it"])
    put(x.dir, "a", OLD["swm"])
    shutil.copyfile(os.path.join(pd.ROOT, CORPUS, "sid-wizard", "bass-drum.swi"), x.path("bass-drum.swi"))
    was = tree(x.dir)
    d = x.duet("s.it", "bass-drum.swi")
    d.keys(pair).see(r"CO-PLAY: a module brings its own instruments - clear the S## list first")
    d.keys("f4 f4 bksp").see(r"CLEARED S01")
    d.keys(pair).see(r"CO-PLAY: pick the SID module")
    d.keys("a . s w m enter").see(r"CO-PLAY: a\.swm added")
    d.keys("f4").pump(0.1)
    d.keys("^z").see(r"undo S01 DELETE")  # ... and S01 is back, beside the module
    d.keys("^s").pump(0.2)
    d.keys("bksp p enter").see(r"NOT SAVED: a project holds a module or S## instruments, not both")
    x.same(was)
    d.keys("f4").pump(0.1)
    d.keys("^y").see(r"redo S01 DELETE")
    d.keys("^s").pump(0.2)
    d.keys("bksp p enter").see(r"SAVED p\.zon \+ p\.it \+ p\.swm")
    d.quit()
    x.duet("p.zon").see(r"\[CO\]", 1)
    return "at the pairing, and after a ^Z"


def texts(home):
    """A text output lands in a file as it does in a pipe, behind what stands there."""
    x = Box(home)
    put(x.dir, "a", OLD["it"] + OLD["swm"])
    for name in "bass-drum", "arp-major":
        shutil.copyfile(os.path.join(pd.ROOT, CORPUS, "sid-wizard", name + ".swi"), x.path(name + ".swi"))
    modes = ["--dump a.swm", "--dump a.it", "--dump-pat 1 a.swm", "--dump-pat 1 a.it", "--help all",
             "--swi-dump bass-drum.swi arp-major.swi", "--dump-screen a.it", "--dump-screen --page proj a.swm"]
    for mode in modes:
        run_ = lambda out: subprocess.run([pd.BIN, *mode.split()], cwd=x.dir, check=True, stdout=out, stderr=subprocess.DEVNULL)  # noqa: E731,B023
        want = run_(subprocess.PIPE).stdout
        if len(want) < 200:
            raise Fail(f"{mode}: {len(want)} bytes through a pipe")
        for how in "wb", "ab":
            with open(x.path("out"), "wb") as f:
                f.write(b"HEAD\n")
            with open(x.path("out"), how) as f:
                f.write(b"MORE\n")
                f.flush()
                run_(f)
                run_(f)
                f.write(b"TAIL\n")
            got = open(x.path("out"), "rb").read()
            if got != (b"HEAD\n" if how == "ab" else b"") + b"MORE\n" + want * 2 + b"TAIL\n":
                raise Fail(f"{mode} {'>>' if how == 'ab' else '>'} out: {len(got)} bytes, not the {len(want)} of the pipe twice and the lines around them")
    return f"{len(modes)} texts, > and >>"


def killed(home):
    """The plug, pulled in the middle: the file is the old one or the new one."""
    x = Box(home)
    for name, src in ("a.it", "dusk/acid-demo.it"), ("b.it", "hybrid/bam1.it"):
        subprocess.run([pd.BIN, "--resave", x.path(name), os.path.join(pd.ROOT, CORPUS, src)], check=True, capture_output=True)
    whole = {n: open(x.path(n), "rb").read() for n in ("a.it", "b.it")}
    song, seen, left = x.path("song.it"), {"a.it": 0, "b.it": 0}, 0
    shutil.copyfile(x.path("a.it"), song)
    t0 = time.time()
    subprocess.run([pd.BIN, "--resave", song, x.path("b.it")], check=True, capture_output=True)
    took = time.time() - t0
    for i in range(120):
        now = "b.it" if open(song, "rb").read() == whole["b.it"] else "a.it"
        p = subprocess.Popen([pd.BIN, "--resave", song, x.path("a.it" if now == "b.it" else "b.it")],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(took * (i % 40) / 30)
        p.kill()
        p.wait()
        is_ = [n for n in whole if whole[n] == open(song, "rb").read()]
        if not is_:
            raise Fail(f"kill {i}: neither the old song nor the new one")
        seen[is_[0]] += is_[0] != now
        for f in os.listdir(x.dir):
            if f.startswith(".duet-save"):
                left += 1
                os.remove(x.path(f))
    return f"120 kills: {sum(seen.values())} after the swap, {left} in the middle of the write, the rest before it"


# ------------------------------------------------------------------- chip

A, B = "6581", "8580"
TUNES = [(SWM + "clear-sky.swm", ".swm"), (SWM + "childhood.sws", ".sws"),
         (CORPUS + "swm/thizizda.swt", ".swt"), (CORPUS + "swm/4sid-example.swq", ".swq")]
TOP = "f12 " + "up " * 9 + "left left "  # NAME, wherever the cursor stood
MODEL = TOP + "down " * 7  # the switch of SID 1 ...
MODEL_IT = MODEL + "left left "  # ... with SID TIMING at the end of its row, where the way down comes by
SAVE_AS, SWM_AS = TOP + "down " * 4 + "right right enter", TOP + "down " * 4 + "right right right enter"
DUET_AS = SWM_AS  # SAVE AS DUET has that seat for a song that is one file
EXPORT = TOP + "down " * 5 + "right enter"


def chip_file(b, name, text):
    """The file beside `name`; None = none."""
    if text is None:
        if os.path.exists(b.path(name + ".chip")):
            os.remove(b.path(name + ".chip"))
    else:
        with open(b.path(name + ".chip"), "wb") as f:
            f.write(text.encode())


def chip_is(b, name, text):
    try:
        got = open(b.path(name + ".chip"), "rb").read().decode()
    except FileNotFoundError:
        got = None
    if got != text:
        raise Fail(f"{name}.chip holds {got!r}, not {text!r}")


def shown(b, *args):
    """The chips the PROJECT page shows, and what stderr said."""
    p = subprocess.run([pd.BIN, "--dump-screen", "--page", "proj", *args], cwd=b.dir, capture_output=True, text=True, check=True)
    return re.findall(r"\[ (6581|8580) \]", p.stdout), p.stderr.strip()


def want(got, chips, what):
    if got != chips:
        raise Fail(f"{what}: the page shows {got}, not {chips}")


def zon_of(b, name, swm, *models, it=None):
    sids = ".sids = .{ " + ", ".join(f'.{{ .model = "{m}" }}' for m in models) + " }," if models else ""
    song = f'.it = "{it}", ' if it else ""
    with open(b.path(name), "w") as f:
        f.write(f'.{{ .version = 11, .name = "p", {song}.swm = "{swm}", {sids} }}\n')


def chip_order(home):
    """--sid-model, a .zon that names the model, the file, 8580: every pair."""
    x, n = Box(home), 0
    put(x.dir, "a", TUNES[:1])
    put(x.dir, "s", OLD["it"])
    for typed in None, A, B:
        flag = ["--sid-model", typed] if typed else []
        for text in None, A, B:
            chip_file(x, "a.swm", text)
            for args in ["a.swm"], ["s.it", "a.swm"]:
                want(shown(x, *flag, *args)[0], [typed or text or B], f"{flag} {args} .chip {text}")
                n += 1
            for named in None, A, B:
                for it in None, "s.it":
                    zon_of(x, "p.zon", "a.swm", *[named] if named else [], it=it)
                    want(shown(x, *flag, "p.zon")[0], [typed or named or text or B], f"{flag} .zon {named} {it} .chip {text}")
                    n += 1
    # a .zon that names one of two: the file fills the other
    put(x.dir, "b", TUNES[1:2])
    chip_file(x, "b.sws", f"{A} {A}")
    zon_of(x, "q.zon", "b.sws", B)
    want(shown(x, "q.zon")[0], [B, A], "a .zon that names SID 1 only")
    return f"{n + 1} ways"


def chip_lines(home):
    """1 to 4 chips, 1 to 4 values, and every odd file."""
    x, n = Box(home), 0
    put(x.dir, "a", TUNES)
    for k, (_, ext) in enumerate(TUNES, 1):
        name = "a" + ext
        for vals in [A], [B], [A, B], [B, A], [A, B, A], [B, B, A, A]:
            chip_file(x, name, " ".join(vals) + "\n")
            got, err = shown(x, name)
            want(got, [vals[min(i, len(vals) - 1)] for i in range(k)], f"{name} {vals}")
            if err:
                raise Fail(f"{name} {vals}: {err}")
            n += 1
    for text, chips, says in [
        (A, [A, A], ""), (f"  {A}\t{B} \r\n", [A, B], ""), (f"{A}\r\n", [A, A], ""),
        ("6582\n", [B, B], 'SID 8580: "6582" in a.sws.chip is no SID DUET knows'),
        (f"{A} MOS{A}\n", [A, B], 'SID 6581 8580: "MOS6581" in a.sws.chip is no SID DUET knows'),
        ("\x1b[2J\n", [B, B], 'SID 8580: "?[2J" in a.sws.chip is no SID DUET knows'),
        ("", [B, B], "SID 8580: a.sws.chip is empty"), (None, [B, B], ""),
    ]:
        chip_file(x, "a.sws", text)
        got, err = shown(x, "a.sws")
        want(got, chips, f"{text!r}")
        if err != says:
            raise Fail(f"{text!r}: said {err!r}")
        n += 1
    chip_file(x, "a.sws", A)
    os.chmod(x.path("a.sws.chip"), 0)
    if shown(x, "a.sws") != ([B, B], "SID 8580: a.sws.chip cannot be read"):
        raise Fail("a file nobody may read")
    chip_file(x, "a.sws", None)
    os.mkdir(x.path("a.sws.chip"))
    if shown(x, "a.sws") != ([B, B], ""):
        raise Fail("a folder of that name counts")
    return f"{n + 2} files"


def chip_render(home):
    x = Box(home)
    put(x.dir, "a", TUNES[:2])

    def wav(*args):
        r = subprocess.run([pd.BIN, "--render", "o.wav", "--seconds", "4", *args], cwd=x.dir, capture_output=True, text=True, check=True)
        return open(x.path("o.wav"), "rb").read(), r.stderr
    plain, typed = wav("a.swm")[0], wav("--sid-model", A, "a.swm")[0]
    chip_file(x, "a.swm", A + "\n")
    if plain == typed or wav("a.swm")[0] != typed or wav("--sid-model", B, "a.swm")[0] != plain:
        raise Fail("a.swm: not the bytes of --sid-model")
    chip_file(x, "a.swm", "?")
    bad, said = wav("a.swm")
    if bad != plain or 'SID 8580: "?" in a.swm.chip is no SID DUET knows' not in said:
        raise Fail(f"an unknown value: {said}")
    zon_of(x, "p.zon", "a.sws", A, B)
    mixed = wav("p.zon")[0]
    chip_file(x, "a.sws", f"{A} {B}\n")
    if wav("a.sws")[0] != mixed or mixed == wav("--sid-model", A, "a.sws")[0]:
        raise Fail("a.sws: not the bytes of a .zon that names both")
    return "6581, unknown, 6581 8580"


def chip_open(home):
    """Every way in says where the chip came from, and the sound is not NEW's."""
    x = Box(home)
    put(x.dir, "a", TUNES[:2])
    put(x.dir, "s", OLD["it"])
    chip_file(x, "a.swm", A + "\n")
    chip_file(x, "a.sws", f"{A} {B}\n")
    zon_of(x, "p.zon", "a.sws")
    with open(x.path("list"), "w") as f:
        f.write(os.path.realpath(x.path("a.swm")) + "\n")
    was = tree(x.dir)
    d = x.duet("--recent-list", x.path("list"), "a.swm")
    d.see(r"OPENED a\.swm - SID 6581 \(\.chip\)")
    d.keys("f12").see(r"\[ 6581 \]", None)
    d.keys("f2 ^n").see(r"NEW SONG")  # nothing unsaved; and NEW is an 8580
    d.keys("f12").see(r"\[ 8580 \]", None)
    open_(d, "a.sws")
    d.see(r"OPENED a\.sws - SID 6581 8580 \(\.chip\)")
    d.keys(TOP + "down " * 4 + "enter").pump(0.2)
    d.keys("down enter").see(r"OPENED a\.swm - SID 6581 \(\.chip\)")
    open_(d, "p.zon")
    d.see(r"OPENED p\.zon - SID 6581 8580 \(\.chip\)")
    open_(d, "s.it")
    d.see(r"OPENED s\.it - the SID module half was released")
    d.keys(TOP + "down " * 3 + "right " * 4 + "enter").pump(0.2)
    d.keys("a . s w s enter").see(r"CO-PLAY: a\.sws added - SID 6581 8580 \(\.chip\)")
    want(re.findall(r"\[ (6581|8580) \]", "\n".join(d.keys("f12").rows())), [A, B], "+ CO-PLAY")
    d.quit()
    x.forget()
    chip_file(x, "a.swm", "6582")
    d = x.duet("a.swm")
    d.see(r'OPENED a\.swm - SID 8580: "6582" in a\.swm\.chip is no SID DUET knows')
    d.quit()
    chip_file(x, "a.swm", A + "\n")
    d = x.duet("--sid-model", B, "s.it")  # typed: it outranks the file, later too
    d.keys(TOP + "down " * 3 + "right " * 4 + "enter").pump(0.2)
    d.keys("a . s w m enter").see(r"CO-PLAY: a\.swm added - the IT song")
    d.keys("f12").see(r"\[ 8580 \]", None)
    open_(d, "a.sws")
    want(re.findall(r"\[ (6581|8580) \]", "\n".join(d.keys("f12").rows())), [B, B], "--sid-model, then ^O")
    x.same(was)
    return "start, NEW, ^O, RECENT, .zon, + CO-PLAY, unknown, typed"


def chip_save(home):
    """`^S`: made for a 6581, kept true, never touched when it says the same."""
    x = Box(home)
    put(x.dir, "a", TUNES[:2])
    swm, sws = (open(x.path(f), "rb").read() for f in ("a.swm", "a.sws"))
    d = x.duet("a.swm")
    d.keys("^s").see(r"SAVED a\.swm(?! \+)")
    chip_is(x, "a.swm", None)
    d.keys(MODEL + "enter").see(r"SID 1: MOS 6581 - SAVE keeps it in a \.chip file")
    asked(d.keys("^n"))
    d.keys("^s").see(r"SAVED a\.swm \+ a\.swm\.chip")
    chip_is(x, "a.swm", A + "\n")
    d.keys("^n").see(r"NEW SONG")
    open_(d, "a.swm")
    d.keys(MODEL + "enter").see(r"SID 1: MOS 8580")
    d.keys("^s").see(r"SAVED a\.swm \+ a\.swm\.chip")
    chip_is(x, "a.swm", B + "\n")
    d.quit()
    for text in A + "\n", f" {A} \r\n", A, B, "6582", "":  # open, ^S: the same two files
        chip_file(x, "a.swm", text)
        d = x.duet("a.swm")
        d.keys("^s").see(r"SAVED a\.swm(?! \+)")
        d.pump(0.1)
        chip_is(x, "a.swm", text)
        d.quit()
    d = x.duet("--sid-model", A, "a.swm")  # the page shows it, so the file says it
    d.keys("^s").see(r"SAVED a\.swm \+ a\.swm\.chip")
    chip_is(x, "a.swm", A + "\n")
    open_(d, "a.sws")
    d.keys("^s").see(r"SAVED a\.sws \+ a\.sws\.chip")
    chip_is(x, "a.sws", A + "\n")
    d.keys(MODEL + "down enter").see(r"SID 2: MOS 8580")
    d.keys("^s").see(r"SAVED a\.sws \+ a\.sws\.chip")
    chip_is(x, "a.sws", f"{A} {B}\n")
    if (open(x.path("a.swm"), "rb").read(), open(x.path("a.sws"), "rb").read()) != (swm, sws):
        raise Fail("the module's own bytes moved")
    return "6581, 8580, mixed, six spellings"


def chip_over(home):
    """SAVE AS over a tune with the other chip, and under a new name."""
    x = Box(home)
    put(x.dir, "a", TUNES[:1])
    put(x.dir, "victim", OLD["swm"])
    chip_file(x, "a.swm", A + "\n")
    chip_file(x, "victim.swm", B + "\n")
    d = x.duet("a.swm")
    d.keys(SAVE_AS + " bksp f r e s h enter").see(r"SAVED fresh\.swm \+ fresh\.swm\.chip")
    chip_is(x, "fresh.swm", A + "\n")
    d.keys(SAVE_AS + " " + "bksp " * 5 + "v i c t i m enter")
    d.see(r"victim\.swm \+ \.swm\.chip EXIST - ENTER overwrites", None)
    chip_is(x, "victim.swm", B + "\n")
    d.keys("enter").see(r"SAVED victim\.swm \+ victim\.swm\.chip")
    chip_is(x, "victim.swm", A + "\n")
    d.keys(MODEL + "enter").see(r"MOS 8580")  # ... and an 8580 over a 6581
    d.keys(SAVE_AS + " " + "bksp " * 6 + "f r e s h enter enter").see(r"SAVED fresh\.swm \+ fresh\.swm\.chip")
    chip_is(x, "fresh.swm", B + "\n")
    d.keys(SAVE_AS + " " + "bksp " * 5 + "n o n e enter").see(r"SAVED none\.swm(?! \+)")
    chip_is(x, "none.swm", None)
    chip_is(x, "a.swm", A + "\n")
    return "new, over an 8580, over a 6581, none for an 8580"


def chip_project(home):
    """A .zon that names the models makes no file, and keeps one that lies there."""
    x = Box(home)
    put(x.dir, "p", OLD["duo"])
    d = x.duet("p.zon")
    d.keys(MODEL_IT + "enter").see(r"SID 1: MOS 6581 - SAVE keeps it in the \.zon")
    d.keys("^s").see(r"SAVED p\.zon \+ p\.it \+ p\.swm(?! \+)")
    chip_is(x, "p.swm", None)
    chip_file(x, "p.swm", B + "\n")  # one that says otherwise: true again, once he allows it
    d.keys("^s").see(r"OVERWRITE p\.swm\.chip\?", None)
    d.keys("y").see(r"SAVED p\.zon \+ p\.it \+ p\.swm \+ p\.swm\.chip")
    chip_is(x, "p.swm", A + "\n")
    want(shown(x, "p.swm")[0], [A], "the module opened alone")
    # ... the module under a name of its own is a tune like any other
    d.keys(SWM_AS + " bksp q enter").see(r"SAVED q\.swm \+ q\.swm\.chip - project points here")
    chip_is(x, "q.swm", A + "\n")
    d.quit()
    # another tune lies where the project saves: the question names its file too
    put(x.dir, "m", TUNES[:1])
    put(x.dir, "z", OLD["it"])
    zon_of(x, "z.zon", "m.swm", A, it="z.it")
    put(x.dir, "z", OLD["swm"])
    chip_file(x, "z.swm", B + "\n")
    d = x.duet("z.zon")
    d.keys("^s").see(r"OVERWRITE z\.swm \+ z\.swm\.chip\?", None)
    chip_is(x, "z.swm", B + "\n")
    d.keys("esc")
    d.quit()
    # a .zon with only a module names its model from the first save on, and the
    # module opened alone has the file (XXXIV.2h)
    zon_of(x, "o.zon", "m.swm")
    d = x.duet("o.zon")
    d.keys(MODEL + "enter").see(r"MOS 6581")
    d.keys("^s").see(r"SAVED o\.zon \+ o\.swm \+ o\.swm\.chip")
    chip_is(x, "o.swm", A + "\n")
    chip_is(x, "m.swm", None)
    want(shown(x, "o.zon")[0], [A], "o.zon")
    return "co-play, SAVE SWM AS, a stranger, only a module"


def chip_export(home):
    """EXPORT .SWM: the rig's live chips, in order. The command line writes one file."""
    x = Box(home)
    put(x.dir, "p", OLD["zon"])
    n = len(shown(x, "p.zon")[0])
    out = "e" + [ext for _, ext in TUNES][n - 1]
    d = x.duet("p.zon")
    chips = shown(x, "p.zon")[0]
    said = lambda more: rf"exported {re.escape(out)}{more} - "  # noqa: E731
    line = lambda c: (c[0] if len(set(c)) == 1 else " ".join(c)) + "\n"  # noqa: E731
    for i in range(2):
        made = chips != [B] * n
        there = os.path.exists(x.path(out + ".chip"))
        d.keys(EXPORT + " " + "bksp e enter" + (" enter" if i else ""))
        d.see(said(rf" \+ {re.escape(out)}\.chip" if made or there else ""))
        chip_is(x, out, line(chips) if made or there else None)
        want(shown(x, out)[0], chips, "the export opened")
        # the switch: 8580 > 6581 > off > 8580
        if chips[0] == A:
            d.keys(MODEL_IT + "enter enter").see(r"SID 1")
        else:
            d.keys(MODEL_IT + "enter").see(r"SID 1")
        chips[0] = B if chips[0] == A else A
    # SID 2 stays off: the module's second chip is the rig's third
    if chips[0] == B:
        d.keys(MODEL_IT + "enter").see(r"SID 1")
    d.keys(MODEL_IT + "down down enter").see(r"SID 3 ON")
    d.keys(EXPORT + " bksp g enter").see(r"exported g\.sws \+ g\.sws\.chip - ")
    chip_is(x, "g.sws", f"{A} {B}\n")
    d.quit()
    subprocess.run([pd.BIN, "--export-swm", x.path("cli" + out[1:]), "p.zon"], cwd=x.dir, check=True, capture_output=True)
    subprocess.run([pd.BIN, "--sid-model", A, "--resave", x.path("re" + out[1:]), out], cwd=x.dir, check=True, capture_output=True)
    chip_is(x, "cli" + out[1:], None)
    chip_is(x, "re" + out[1:], None)
    return "one chip twice, then SID 1 and 3"


def chip_fails(home):
    """All files or none: whichever of the two cannot be written."""
    x = Box(home)
    put(x.dir, "a", TUNES[:1])
    chip_file(x, "a.swm", B + "\n")
    d = x.duet("a.swm")
    d.keys("up f2 right 0 2 " + MODEL + "enter").see(r"MOS 6581")
    was = tree(x.dir)
    for f in "a.swm.chip", "a.swm":
        os.chmod(x.path(f), 0o444)
        d.keys("^s").see(rf"SWM SAVE FAILED: {re.escape(f)}: no write permission - nothing changed")
        d.pump(0.1)
        x.same(was)
        os.chmod(x.path(f), 0o644)
    chip_file(x, "a.swm", None)
    os.mkdir(x.path("a.swm.chip"))
    d.keys("^s").see(r"SWM SAVE FAILED: a\.swm\.chip: a folder has that name - nothing changed")
    if open(x.path("a.swm"), "rb").read() != was["a.swm"]:
        raise Fail("a.swm was written")
    asked(d.keys("^n"))
    os.rmdir(x.path("a.swm.chip"))
    d.keys("^s").see(r"SAVED a\.swm \+ a\.swm\.chip")
    chip_is(x, "a.swm", A + "\n")
    if open(x.path("a.swm"), "rb").read() == was["a.swm"]:
        raise Fail("the edit is not in a.swm")
    return "read-only file, read-only module, a folder; then both"


CASES = {f"open {o} > {n}": (opened, o, n) for o in OLD for n in NEW}
CASES |= {
    "open stale block": (stale, "f2 alt+b down alt+q"),
    "open stale row": (stale, "f2 bksp"),
    "open stale sample": (stale, "f4 bksp", "f4"),
    "open stale list": (stale, "f11 down ains", "f11"),
    "open broken it": (broken, ".it"),
    "open broken swm": (broken, ".swm"),
    "open recent": (recent,),
    "open launch": (launch,),
    "open gone": (gone,),
    "open half": (half,),
    "open drop swm": (dropped, ".it", ".swm", "DROP SWM"),
    "open drop it": (dropped, ".swm", ".it", "DROP IT"),
}
CASES |= {f"edit {k}": (edited, v) for k, v in EDITS.items()}
CASES |= {
    "edit rail": (rail,),
    "save limit it": (limited, OLD["it"], r"IT SAVE FAILED: old\.it: too big for this disk - nothing changed"),
    "save limit zon": (limited, OLD["zon"], r"SAVE FAILED: old\.it: too big for this disk - nothing changed"),
    "save limit duo": (limited, OLD["duo"], r"SAVE FAILED: old\.\w+: too big for this disk - nothing changed"),
    "save duet it": (duet_it,),
    "save sheet": (sheet,),
    "save read-only": (read_only,),
    "save disk": (read_only_disk,),
    "save closed folder": (closed_folder,),
    "save link": (linked,),
    "save pipe": (piped,),
    "save text": (texts,),
    "save both": (both,),
    "save name": (named,),
    "save pan": (panned,),
    "save kill": (killed,),
}
CASES |= {f"chip {f.__name__[5:]}": (f,) for f in (
    chip_order, chip_lines, chip_render, chip_open, chip_save, chip_over, chip_project, chip_export, chip_fails)}


def run(name):
    home = tempfile.mkdtemp(prefix="duet-loss-")
    fn, *args = CASES[name]
    t0 = time.time()
    try:
        return name, True, fn(home, *args), time.time() - t0
    except (Fail, OSError, subprocess.SubprocessError) as e:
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
    jobs = int(argv[argv.index("--jobs") + 1]) if "--jobs" in argv else 8
    names = [n for n in CASES if only in n]
    bad = 0
    with cf.ProcessPoolExecutor(jobs) as pool:
        for name, ok, note, took in pool.map(run, names):
            bad += not ok
            print(f"{'ok  ' if ok else 'FAIL'} {name:20} {took:5.1f} s  {note}", flush=True)
    print(f"{len(names) - bad} of {len(names)} pass")
    return bad != 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
