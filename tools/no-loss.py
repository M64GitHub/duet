#!/usr/bin/env python3
"""NO WORK IS LOST (XXXIV.2d1). Three laws, each through the real keys:

  open   a song opened over another one IS the session `duet <that song>`:
         every page reads the same, `^Z` has nothing, `^S` writes that song's
         own files with the same bytes, and every other file stands.
         Every kind over every kind, with a loud old song.
  edit   an edit no undo step carries still counts as unsaved: `^N` asks.
  save   a save that fails leaves every old file as it was, and nothing beside
         them; links, permissions and pipes stay what they are.

  python3 tools/no-loss.py              # every case, under a minute; exit 0 = all pass
  python3 tools/no-loss.py --only save

Songs are copied to a scratch folder first, HOME is one too. DUET_BIN drives
another build."""
import concurrent.futures as cf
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

spec = importlib.util.spec_from_file_location("clip_two", os.path.join(HERE, "clip-two.py"))
ct = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ct)
Duet, Fail = ct.Duet, ct.Fail

DUO, SWM, CORPUS = "gallery/duet/", "gallery/swm/", "tests/corpus/"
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
    kind(table, "it", (DUO + ("acid-demo.it" if a else "bam1.it"), ".it"))
    kind(table, "swm", (SWM + ("60minuteman.swm" if a else "clear-sky.swm"), ".swm"))
    kind(table, "sws", (SWM + ("chb-stickman.sws" if a else "childhood.sws"), ".sws"))
    kind(table, "zon", (DUO + "co3-demo.zon", ".zon"), (DUO + "co3-demo.it", ".it"))
    kind(table, "duo", (CORPUS + "coplay/co-demo.zon", ".zon"), (CORPUS + "coplay/co-demo.it", ".it"),
         (CORPUS + "swm/congabeat.swm", ".swm"))
kind(OLD, "pair", (DUO + "acid-demo.it", ".it"), (SWM + "60minuteman.swm", ".swm"))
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


def body(d, hand=True):
    """The screen without the figures that move, and without the RECENT list;
    without `hand`, not the sound in hand either (the grid's last row)."""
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
    while not ask() and time.time() < end:
        Duet.live[0].pump(0.05)
    return ask()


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
            b.keys("f12 " + "up " * 9 + "down " * 7 + "sright").see(r"SID 1 ON")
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
    a.keys("f2 right 0 2 f12 " + "up " * 9 + "down " * 4 + "enter down enter").see(r"then OPEN new\.it", None)
    a.keys("left enter").see(r"OPENED new\.it")
    for page in PAGES:
        a.keys(page + " ^z").see(r"(?i)nothing to undo")
    a.keys("^s").see(r"SAVED new\.it")
    x.same(was, ["new.it"])
    return "asks once, then as ^O"


def launch(home):
    """What the command line said about the chips holds for a song opened later."""
    x = Box(home)
    put(x.dir, "old", OLD["it"])
    put(x.dir, "new", NEW["swm"])
    shutil.copyfile(os.path.join(pd.ROOT, DUO, "bam1.it"), x.path("next.it"))
    shutil.copyfile(os.path.join(pd.ROOT, CORPUS, "swi/agogo.swi"), x.path("a.swi"))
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


def killed(home):
    """The plug, pulled in the middle: the file is the old one or the new one."""
    x = Box(home)
    for name, src in ("a.it", "acid-demo.it"), ("b.it", "bam1.it"):
        subprocess.run([pd.BIN, "--resave", x.path(name), os.path.join(pd.ROOT, DUO, src)], check=True, capture_output=True)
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
    "open drop swm": (dropped, ".it", ".swm", "DROP SWM"),
    "open drop it": (dropped, ".swm", ".it", "DROP IT"),
}
CASES |= {f"edit {k}": (edited, v) for k, v in EDITS.items()}
CASES |= {
    "edit rail": (rail,),
    "save limit it": (limited, OLD["it"], r"IT SAVE FAILED: old\.it: too big for this disk - nothing changed"),
    "save limit zon": (limited, OLD["zon"], r"SAVE FAILED: old\.it: too big for this disk - nothing changed"),
    "save limit duo": (limited, OLD["duo"], r"SAVE FAILED: old\.\w+: too big for this disk - nothing changed"),
    "save sheet": (sheet,),
    "save read-only": (read_only,),
    "save closed folder": (closed_folder,),
    "save link": (linked,),
    "save pipe": (piped,),
    "save kill": (killed,),
}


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
