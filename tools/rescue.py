#!/usr/bin/env python3
"""THE RESCUE COPY (XXXIV.2g): DUETs that die with unsaved work, and what the
next start says. Real keys, real deaths (HUP, TERM, KILL, SEGV).

  back    the copy opens as the song it was, and `^S` writes the bytes the same
          edit writes without a death: .swm, .swq, .it, .zon with S##, D##, K##
          and markers, a co-play, a new song, a module with S## beside it
  offer   who is offered what: never a living DUET's copy, of two starts at once
          only one, a start with a song only that song's; its three answers, a
          paste, 80x24, a copy that does not open, a start with work of its own
  gone    a save, an undo back to it, DON'T SAVE, a NEW, an OPEN leave nothing;
          `^C ^C` leaves the copy, and what was typed last is in it
  disk    a folder that takes nothing, a full disk, a death over a big song that
          is being written
  quiet   scripted runs, dumps and the command line's writers leave nothing and
          are offered nothing; the window's own copy is offered in a terminal

  python3 tools/rescue.py              # every case, under a minute; exit 0 = all pass
  python3 tools/rescue.py --only offer

Songs are copied to a scratch folder first, HOME is one too. DUET_BIN drives
another build; the window is the `duet-gui` beside it."""
import concurrent.futures as cf
import fcntl
import glob
import importlib.util
import os
import re
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
import wave

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
spec = importlib.util.spec_from_file_location("no_loss", os.path.join(HERE, "no-loss.py"))
nl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(nl)
pd, Duet, Fail, tree, settle = nl.pd, nl.Duet, nl.Fail, nl.tree, nl.settle

EDIT = "f2 home right 0 2 left"  # another instrument on the first note, silent
OFFER, BACK = "DUET ENDED WITH UNSAVED WORK", " IS BACK - not saved yet, ^S saves it"
FOLDER = ".local/share/duet/rescue"
NEXT = 5.6  # `02` is two keys: the copy is made at the first one, and again 5 seconds later
GUI = os.path.join(os.path.dirname(pd.BIN), "duet-gui")
# no window of ours on the screen: it would take the keys m64 types just then
os.environ.update(SDL_VIDEODRIVER="dummy", SDL_VIDEO_DRIVER="dummy")
TOP = nl.TOP + "down down down "  # the row of OPEN and the NEWs


class Box(nl.Box):
    def put(self, *names, to=""):
        folder = os.path.join(self.dir, to)
        os.makedirs(folder, exist_ok=True)
        for n in names:
            shutil.copy(os.path.join(pd.ROOT, n), folder)
        return os.path.join(folder, os.path.basename(names[0]))

    def copies(self):
        return sorted(glob.glob(f"{self.home}/{FOLDER}/*/origin.zon"))

    def folders(self):
        return sorted(glob.glob(f"{self.home}/{FOLDER}/*"))

    def has(self, n, what):
        end = time.time() + 3
        while len(self.copies()) != n or n == 0 and self.folders():
            if time.time() > end:
                raise Fail(f"{what}: {len(self.copies())} copies in {len(self.folders())} folders, not {n}")
            for d in Duet.live[:1]:
                d.pump(0.02)


def want(ok, what):
    if not ok:
        raise Fail(what)


def die(d, sig=signal.SIGKILL):
    Duet.live.remove(d)
    t0 = time.time()
    if sig != signal.SIGHUP:
        os.kill(d.pid, sig)
    os.close(d.fd)  # the terminal's window is closed: the system sends the HUP
    os.waitpid(d.pid, 0)
    want(time.time() - t0 < 1 or sig == signal.SIGSEGV, f"{sig.name} took {time.time() - t0:.1f} s")


def ends(d):
    """It is over by itself."""
    end = time.time() + 4
    while time.time() < end:
        try:
            d.pump(0.03)
        except Fail:
            pass
        pid, st = os.waitpid(d.pid, os.WNOHANG)
        if pid:
            Duet.live.remove(d)
            os.close(d.fd)
            return want(st == 0, f"it ended with {st}")
    raise Fail("DUET is still there")


def box_of(d):
    """The offer's own rows."""
    rows = d.rows()
    top = next((i for i, r in enumerate(rows) if OFFER in r), None)
    if top is None:
        return ""
    left = rows[top].index("╭")
    end = next((i for i in range(top, len(rows)) if len(rows[i]) > left and rows[i][left] == "╰"), len(rows) - 1)
    return "\n".join(r[left:left + 62] for r in rows[top:end + 1])


def offered(d, *names):
    # ... whole: the box is read while it is being drawn
    want(settle(lambda: re.match("╰.*NOT NOW", box_of(d).split("\n")[-1]) and all(n in box_of(d) for n in names)), f"no offer of {names}; the box: {box_of(d) or None}")
    return box_of(d)


def quiet(d):
    d.pump(0.5)
    want(not box_of(d), "an offer nobody needs:\n" + box_of(d))
    return d


def away(d):
    want(settle(lambda: not box_of(d)), "the offer is still there")
    return d


def opened(d, name):
    d.keys("enter").see(re.escape(name + BACK))
    return away(d)


def title(d):
    return re.sub(r" +", " ", re.sub(r"PAT.*(?=\[)", "", d.rows()[1])).strip()


def tiny(d, rows, cols):
    d.grid = [[" "] * nl.ct.COLS for _ in range(nl.ct.ROWS)]
    fcntl.ioctl(d.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


CASES = {}


def case(name, *args):
    def add(fn):
        CASES[name] = (fn, *args)
        return fn
    return add


# ------------------------------------------------------------------- back

CORPUS, SWM = "tests/corpus/", "tests/corpus/swm/"
CO3 = [CORPUS + "coplay/co3-demo.zon", CORPUS + "coplay/co3-demo.it"]


def there_and_back(home, files, sig, with_song, edit=EDIT, step=None):
    """An edit, a death, the copy, ^S: the file is what the same edit saved without a death makes."""
    x, plain, idle = Box(home, "x"), Box(home, "plain"), Box(home, "idle")
    path = x.put(*files)
    plain.put(*files)
    idle.put(*files)
    name = os.path.basename(path)
    d = idle.duet(name)
    d.keys("f2 ^s").see("SAVED")
    d.pump(0.2)
    d.quit()
    d = plain.duet(name)
    d.keys(edit)
    if step:
        d.keys("^z").see(f"nothing to undo in PATTERN 00 - 1 in {step}$")
    d.pump(0.3)
    head = title(d)
    d.keys("^s").see("SAVED")
    d.pump(0.2)
    plain.has(0, "after a save")
    d.quit()

    was = tree(x.dir)
    d = x.duet(path)
    d.keys(edit)
    x.has(1, "after an edit")
    d.pump(NEXT)
    die(d, sig)
    x.same(was)
    d = x.duet(*[path] * with_song)
    offered(d, name)
    opened(d, name)
    want(settle(lambda: title(d) == head), f"the header is another one: {title(d)} / {head}")
    x.same(was)
    x.has(1, "opened")
    d.keys("^s").see("SAVED")
    d.pump(0.2)
    x.has(0, "after ^S")
    now, alone = tree(x.dir), tree(plain.dir)
    want(sorted(now) == sorted(alone), f"files {sorted(now)} / {sorted(alone)}")
    for f in now:
        want(now[f] == alone[f], f"{f} is not what a plain save makes")
    want(now != tree(idle.dir), "the edit is not in the files")
    d.quit()
    quiet(x.duet())
    return f"{sig.name}, {len(now)} file(s), the same bytes"


CASES |= {
    "back .swm": (there_and_back, [SWM + "60minuteman.swm"], signal.SIGHUP, False),
    "back .swq": (there_and_back, [SWM + "4sid-example.swq"], signal.SIGTERM, True, EDIT.replace("2 left", "3 left")),
    "back .it": (there_and_back, [CORPUS + "sends.it"], signal.SIGKILL, True),
    "back .zon": (there_and_back, [CORPUS + "dusk/acid-demo.zon", CORPUS + "dusk/acid-demo.it"], signal.SIGSEGV, False),
    "back co-play": (there_and_back, CO3, signal.SIGKILL, False),
    "back S##": (there_and_back, [CORPUS + "hybrid/bam1.zon", CORPUS + "hybrid/bam1.it"], signal.SIGKILL, True, "f4 tab right down down 7 esc f2", "S01"),
    "back D##": (there_and_back, [CORPUS + "dust/dust-demo.zon", CORPUS + "dust/dust-demo.it"], signal.SIGHUP, True, "f4 tab right down sup esc f2", "D01"),
    "back K##": (there_and_back, [CORPUS + "dusk/dusk-first.zon", CORPUS + "dusk/dusk-first.it"], signal.SIGTERM, False, "f4 tab right down down sup esc f2", "K01"),
    "back marker": (there_and_back, [CORPUS + "sends.zon", CORPUS + "sends.it"], signal.SIGKILL, False, "f2 down alt+g 7 enter up"),
    "back mixer": (there_and_back, [CORPUS + "sends.zon", CORPUS + "sends.it"], signal.SIGKILL, False, "f2 cdown sdown sdown f2"),
}


@case("back new song")
def new_song(home):
    x = Box(home)
    d = x.duet("--page", "pattern")
    d.keys("home right 0 2 left")
    x.has(1, "a new song")
    d.pump(NEXT)
    row = next(r for r in d.rows() if re.match(r"\s*▶? ?00 ", r))
    die(d)
    d = x.duet()
    offered(d, "a new song, never saved")
    opened(d, "YOUR NEW SONG")
    d.keys("f2").pump(0.2)
    want(row in d.rows(), "another first row than the one that was typed")
    d.keys("^s").see("SAVE PROJECT", None)  # it has no file yet
    d.keys("esc").pump(0.1)
    return "and ^S asks for a name"


@case("back S## beside")
def beside(home):
    """A `^Z` brings an S## back beside the module of a co-play: the copy leaves it out."""
    x = Box(home)
    nl.put(x.dir, "s", nl.OLD["it"])
    nl.put(x.dir, "a", nl.OLD["swm"])
    x.put("tests/corpus/sid-wizard/bass-drum.swi")
    d = x.duet("s.it", "bass-drum.swi")
    d.keys("f4 f4 bksp").see(r"CLEARED S01")
    d.keys(TOP + "right " * 4 + "enter").see(r"CO-PLAY: pick the SID module")
    d.keys("a . s w m enter").see(r"CO-PLAY: a\.swm added")
    d.keys("f4").pump(0.1)
    d.keys("^z").see(r"undo S01 DELETE")
    d.keys(EDIT)  # a pairing alone does not count as unsaved
    x.has(1, "an edit")
    d.pump(NEXT)
    die(d)
    d = x.duet()
    offered(d, "s.it")
    opened(d, "s.it").see(r"\[CO\]", 1)
    d.keys("f12").pump(0.2)
    want("DROP SWM" in d.text(), "the button drops another half than before")
    d.keys("^s").pump(0.2)
    d.keys("bksp p enter").see(r"SAVED p\.zon \+ p\.it \+ p\.swm")
    x.has(0, "after ^S")
    return "both modules are back, and it saves"


@case("back guest")
def guest(home):
    """Which half a + CO-PLAY brought in is known after a death: DROP takes that one."""
    x = Box(home)
    nl.put(x.dir, "s", nl.OLD["it"])
    nl.put(x.dir, "a", nl.OLD["swm"])
    d = x.duet("a.swm")
    d.keys(TOP + "right " * 4 + "enter").see(r"CO-PLAY: pick")
    d.keys("s . i t enter").see(r"CO-PLAY: s\.it added")
    d.keys(EDIT + " f12").see(r"DROP IT", None)
    d.pump(NEXT)
    die(d, signal.SIGHUP)
    d = x.duet()
    offered(d, "s.it")
    opened(d, "s.it").keys("f12").see(r"DROP IT", None)
    return "DROP IT, not DROP SWM"


@case("back changed since")
def changed_since(home):
    x = Box(home)
    path = x.put(SWM + "60minuteman.swm")
    d = x.duet(path)
    d.keys(EDIT).pump(NEXT)
    die(d)
    with open(path, "ab") as f:
        f.write(b"\0")  # ultimon, meanwhile
    other = tree(x.dir)
    d = x.duet()
    offered(d, "60minuteman.swm")
    opened(d, "60minuteman.swm").keys("^s").see(r"OVERWRITE 60minuteman\.swm\?", None)
    want("it changed on disk since you opened it" in d.text(), "it does not say why")
    d.keys("n").see("NOT SAVED")
    x.same(other)
    x.has(1, "after a NO")
    d.keys("^s").see(r"OVERWRITE", None)
    d.keys("y").see(r"SAVED 60minuteman\.swm")
    x.has(0, "after a YES")
    return "^S asks, NO keeps both"


@case("back relative path")
def relative(home):
    """`duet x.swm` from its folder, and the next start from another one."""
    x = Box(home)
    path = x.put(SWM + "60minuteman.swm", to="deep")
    x.put(SWM + "60minuteman.swm")  # the same name where the next one starts
    was = tree(x.dir + "/deep")
    top = {f: open(x.path(f), "rb").read() for f in ("60minuteman.swm",)}
    d = Duet(x.home, "60minuteman.swm", per=0.05, cwd=x.dir + "/deep")
    d.keys(EDIT).pump(NEXT)
    die(d)
    quiet(x.duet("60minuteman.swm")).quit()  # not that song
    d = x.duet("deep/60minuteman.swm")
    offered(d, "60minuteman.swm")
    opened(d, "60minuteman.swm").keys("^s").see("SAVED")
    want(tree(x.dir + "/deep") != was, "^S did not write the song's own file")
    want(open(x.path("60minuteman.swm"), "rb").read() == top["60minuteman.swm"], "^S wrote another song's file")
    d.keys("f12").pump(0.2)
    want(f'.r1 = "{os.path.realpath(path)}"' in open(x.home + "/.config/duet/config.zon").read(), "RECENT names another file")
    return "its own file, and its place in RECENT"


# ------------------------------------------------------------------ offer

@case("offer two")
def two(home):
    """Two dead ones and a living one: the living one's copy is nobody's business."""
    x = Box(home)
    names = "60minuteman.swm", "clear-sky.swm", "euphoria.swm"
    all3 = []
    for n in names:
        d = x.duet(x.put(SWM + n))
        d.keys(EDIT)
        all3.append(d)
        x.has(len(all3), "one each")
    quiet(x.duet(x.path(names[2])))  # alive: no offer
    all3[1].pump(NEXT + 1)  # both have their last one, and the list is in seconds
    all3[1].keys("right 3 ^c esc").pump(0.3)  # a question about a quit brings the copy up to date
    die(all3[0], signal.SIGHUP)
    die(all3[1], signal.SIGHUP)
    d = x.duet()
    b = offered(d, *names[:2])
    want(names[2] not in b, "the living one is offered")
    want(b.index(names[1]) < b.index(names[0]), "not the newest first:\n" + b)
    quiet(x.duet())  # a second start while the first one still asks
    opened(d.keys("down"), names[0])
    e = x.duet()
    want(names[0] not in offered(e, names[1]), "a copy in use is offered")
    opened(e, names[1])
    x.has(3, "one each, still")
    return "both, one a start, never the third"


@case("offer answers")
def answers(home):
    x = Box(home)
    d = x.duet(x.put(SWM + "60minuteman.swm"))
    d.keys(EDIT)
    x.has(1, "an edit")
    die(d)
    quiet(x.duet(x.put(SWM + "clear-sky.swm"))).quit()  # another song
    d = x.duet()
    offered(d)
    away(d.keys("esc")).see("the copy stays - DUET asks again at the next start")
    d.quit()
    d = x.duet()
    offered(d)
    away(d.keys("right enter")).quit()  # NOT NOW
    d = x.duet()
    offered(d)
    d.keys("right right enter").see(r"THROW AWAY 60minuteman\.swm\?", None)
    d.keys("enter")
    offered(d)  # NO is where it stands
    d.keys("right right enter").see(r"THROW AWAY 60minuteman\.swm\?", None)
    d.keys("esc")
    offered(d)
    x.has(1, "after two NO")
    d.keys("^c").see("REALLY QUIT", None)  # ... from here, too
    d.keys("esc")
    offered(d)
    d.keys("right right enter left enter")
    away(d)
    x.has(0, "after a YES")
    d.quit()
    quiet(x.duet())
    return "ESC, NOT NOW, THROW AWAY with NO, ESC and YES, ^C"


@case("offer held ENTER")
def held(home):
    """The ENTER that answers, held: nothing behind it is pressed."""
    x = Box(home)
    d = x.duet(x.put(SWM + "60minuteman.swm"))
    d.keys(EDIT)
    x.has(1, "an edit")
    die(d)
    d = x.duet()
    offered(d)
    d.keys("right enter " + "repenter " * 15)
    away(d).pump(0.3)
    want("OPEN: FILE" not in d.text() and "OPEN" in d.text(), "it pressed the button behind")
    d.quit()
    d = x.duet()
    offered(d)
    d.keys("enter " + "repenter " * 15)
    away(d).pump(0.3)
    want("OPEN: FILE" not in d.text(), "it pressed the button behind")
    return "NOT NOW and OPEN THE COPY"


@case("offer paste")
def paste(home):
    x = Box(home)
    d = x.duet(x.put(SWM + "60minuteman.swm"))
    d.keys(EDIT)
    x.has(1, "an edit")
    die(d)
    d = x.duet()
    offered(d)
    for keys in "", "right", "right":
        d.keys(keys)
        for text in b"yes\ry\r\n", b"y\r", b"\r\r\r", b"rm -rf y\r" * 200:
            os.write(d.fd, text)
            d.pump(0.25)
            offered(d)
    x.has(1, "after all that")
    d.keys("enter").see("THROW AWAY 60minuteman", None)
    for text in b"y\r", b"\r\r":
        os.write(d.fd, text)
        d.pump(0.25)
        want("THROW AWAY 60minuteman.swm?" in d.text(), "a paste answered")
    x.has(1, "after a paste into THROW AWAY")
    return "nothing answered"


@case("offer 80x24")
def narrow(home):
    """Eleven copies, a long name: a list that scrolls."""
    x = Box(home)
    d = x.duet(x.put(SWM + "60minuteman.swm"))
    d.keys(EDIT)
    x.has(1, "an edit")
    die(d)
    one = x.folders()[0]
    text = open(one + "/origin.zon").read()
    long = "a-very-long-name-for-a-tune-that-somebody-did-type.swm"
    for i in range(10):
        to = f"{x.home}/{FOLDER}/00000000000000{i:02}"
        shutil.copytree(one, to)
        t = re.sub(r"\.time = \d+", f".time = {int(time.time()) - 3600 * (i + 1)}", text)
        with open(to + "/origin.zon", "w") as f:
            f.write(t.replace("60minuteman.swm", long if i == 0 else f"tune{i}.swm"))
    d = x.duet()
    tiny(d, 24, 80)
    d.see(r"╭── DUET ENDED WITH UNSAVED WORK ─+╮", None, 8.0)
    b = offered(d, "60minuteman.swm", "a-very-long-name-for-", "1 hour ago", " 1 of 11 ")
    want("tune8.swm" not in b and b.count("\n") == 16, "another box:\n" + b)
    b = offered(d.keys("down " * 14), "tune9.swm", "10 hours ago", " 11 of 11 ")
    want("60minuteman.swm" not in b, "it does not scroll:\n" + b)
    d.see(r"OPEN THE COPY +NOT NOW +THROW AWAY", None)
    opened(d.keys("up " * 14), "60minuteman.swm")
    return "eleven copies in eight rows"


@case("offer does not open")
def broken(home):
    x = Box(home)
    d = x.duet(x.put(SWM + "60minuteman.swm"))
    d.keys(EDIT)
    x.has(1, "an edit")
    die(d)
    module = glob.glob(x.folders()[0] + "/*/song.swm")[0]
    whole = open(module, "rb").read()
    with open(module, "wb") as f:
        f.write(whole[:20])
    d = x.duet("--page", "pattern")
    offered(d)
    d.keys("enter").see(r"THE COPY OF 60minuteman\.swm STAYS: OPEN FAILED")
    offered(d)
    x.has(1, "it stays")
    with open(module, "wb") as f:
        f.write(whole)
    opened(d, "60minuteman.swm")
    return "it says so, stays, and the offer with it"


@case("offer own work")
def own_work(home):
    """`duet kick.wav` has unsaved work of its own: OPEN THE COPY asks about it."""
    x = Box(home)
    d = x.duet(x.put(SWM + "60minuteman.swm"))
    d.keys(EDIT)
    x.has(1, "an edit")
    die(d)
    sample(x.path("kick.wav"), 1000)
    for keys in "enter", "right right enter", "left enter":
        d = x.duet("kick.wav")
        offered(d)
        x.has(2, "one of its own")
        d.keys("enter").see("UNSAVED CHANGES", None)
        want("then OPEN THE COPY" in d.text(), "it does not say what comes then")
        d.keys("enter")  # CANCEL
        offered(d)
        if keys == "left enter":
            break
        d.keys("^c").see("then QUIT", None)
        d.keys("left enter")
        ends(d)
        x.has(1, "its own is gone, the other one stays")
    d.keys("enter").see("then OPEN THE COPY", None)
    d.keys("left left enter").see("SAVE PROJECT", None)  # SAVE: the dialog stands in front
    d.keys("esc")
    offered(d)
    d.keys("enter").see("then OPEN THE COPY", None)
    d.keys("left enter").see(re.escape("60minuteman.swm" + BACK))
    away(d)
    x.has(1, "one folder, and it is the old one")
    return "CANCEL and SAVE are back in the offer, DON'T SAVE opens"


# ------------------------------------------------------------------- gone

@case("gone ways out")
def ways_out(home):
    x = Box(home)
    p = x.put(SWM + "60minuteman.swm")
    x.put(CORPUS + "hybrid/bam1.it")
    for keys, after in ("^z", None), ("^s", "SAVED"), ("^n left enter", "NEW SONG"):
        d = x.duet(p)
        d.keys(EDIT)
        x.has(1, "an edit")
        d.keys("^z ^z" if keys == "^z" else keys)
        if after:
            d.see(after)
        x.has(0, keys)
        d.quit()
    d = x.duet(p)
    d.keys(EDIT.replace("0 2", "0 3"))
    x.has(1, "an edit")
    d.keys("^o")
    time.sleep(0.05)
    os.write(d.fd, b"bam1.it")
    d.pump(0.2)
    d.keys("enter").see("UNSAVED CHANGES", None)
    x.has(1, "nobody has answered")
    d.keys("left enter").see(r"OPENED bam1\.it")
    x.has(0, "an OPEN with DON'T SAVE")
    d.keys(EDIT.replace("0 2", "0 1 right right 2"))
    x.has(1, "an edit in the other song")
    d.keys("^c").see("UNSAVED CHANGES", None)
    d.keys("left enter")
    ends(d)
    x.has(0, "DON'T SAVE and a quit")
    quiet(x.duet())
    return "^Z, ^S, NEW, OPEN, DON'T SAVE"


@case("gone not")
def twice(home):
    """^C ^C: nobody answered, so the copy stays, with the last key in it."""
    x = Box(home)
    p = x.put(SWM + "60minuteman.swm")
    d = x.duet(p)
    d.keys(EDIT).pump(0.1)
    row = next(r for r in d.rows() if re.search(r"\b00 .*02", r))
    d.keys("^c").see("UNSAVED CHANGES", None)
    t0 = time.time()
    d.keys("^c")
    ends(d)
    want(time.time() - t0 < 0.6, f"it took {time.time() - t0:.2f} s")
    x.has(1, "after ^C ^C")
    d = x.duet(p)
    offered(d, "60minuteman.swm")
    opened(d, "60minuteman.swm")
    d.pump(0.2)
    want(row in d.rows(), "what was typed last is not in the copy")
    return "the copy stays, up to the last key"


# ------------------------------------------------------------------- disk

SAID = r"no rescue copy of this song: {} - DUET tries again"


@case("disk closed folder")
def closed(home):
    x = Box(home)
    p = x.put(SWM + "60minuteman.swm")
    base = f"{x.home}/{FOLDER}"
    os.makedirs(base)
    os.chmod(base, 0o555)
    d = x.duet(p)
    d.keys(EDIT).see(SAID.format("no write permission"))
    d.keys("z").pump(0.2)  # DUET goes on
    end = time.time() + 5  # ... and says it once
    while time.time() < end:
        d.pump(0.2)
    want("no rescue copy" not in d.rows()[0], "it says it again")
    os.chmod(base, 0o755)
    d.pump(NEXT)
    x.has(1, "the folder is open again")
    die(d)
    offered(x.duet(), "60minuteman.swm")
    return "said once, tried again, there"


@case("disk full")
def full(home):
    """A real one, 1 MB: the song fits once, and not twice."""
    if sys.platform != "darwin":
        return "not run: it makes a disk image, on a Mac"
    x = Box(home)
    base, img = f"{x.home}/{FOLDER}", x.home + "/d.dmg"
    os.makedirs(base)
    sample(x.path("a.wav"), 700_000 // 2)
    run_ = lambda *a: subprocess.run(a, check=True, capture_output=True)  # noqa: E731
    run_("hdiutil", "create", "-size", "2m", "-fs", "HFS+", "-volname", "duet2g", "-layout", "NONE", img)
    run_("hdiutil", "attach", "-nobrowse", "-mountpoint", base, img)
    try:
        d = x.duet("--page", "pattern", "a.wav")
        x.has(1, "the first one fits")
        whole = {f: open(f, "rb").read() for f in glob.glob(base + "/*/*/*")}
        with open(base + "/filler", "wb") as f:  # what is left is too little for a second one
            free = os.statvfs(base)
            f.write(b"\0" * (free.f_bavail * free.f_frsize - 300_000))
        d.keys("home z").see(SAID.format("the disk is full"), 0, NEXT + 3)
        now = {f: open(f, "rb").read() for f in glob.glob(base + "/*/*/*")}
        want(now == whole, f"the first copy is not what it was: {sorted(now)}")
        os.remove(base + "/filler")
        d.pump(NEXT)
        now = {f: open(f, "rb").read() for f in glob.glob(base + "/*/*/*")}
        want(sorted(now) != sorted(whole) and len(now) == len(whole), "no new copy after there was room")
        die(d)
        d = x.duet()
        offered(d, "a new song, never saved")
        opened(d, "YOUR NEW SONG")
        for d in list(Duet.live):
            die(d)
    finally:
        for d in list(Duet.live):
            d.quit()
        subprocess.run(["hdiutil", "detach", "-force", base], capture_output=True)
    return "the first one stood, the next one came"


def sample(path, frames):
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(44100)
        w.writeframes(b"".join(struct.pack("<h", (i * 7919) % 65521 - 32760) for i in range(4096)) * (frames // 4096 + 1))


@case("disk death at work")
def at_work(home):
    """Killed while a song of 12 MB is being written, at several moments."""
    x = Box(home)
    sample(x.path("big.wav"), 6_000_000)
    hit = whole = 0
    for i in range(8):
        d = x.duet("--page", "pattern", "big.wav")
        if i:
            offered(d)
            away(d.keys("esc"))  # the rounds before
        end = time.time() + 10
        while len(x.copies()) <= i:
            d.pump(0.02)
            want(time.time() < end, "no first copy")
        mine = max(x.folders(), key=os.path.getmtime)
        d.keys("home z")
        os.write(d.fd, b"\x03")  # ^C: a copy of what is there now, at once
        end = time.time() + 5
        while not os.path.isdir(mine + "/2"):
            want(time.time() < end, "no second copy")
        time.sleep(i * 0.0007)
        os.kill(d.pid, signal.SIGKILL)
        Duet.live.remove(d)
        os.close(d.fd)
        os.waitpid(d.pid, 0)
        gen = re.search(r"\.gen = (\d+)", open(mine + "/origin.zon").read()).group(1)
        size = os.path.getsize(f"{mine}/{gen}/song.it")
        want(size > 12_000_000, f"round {i}: copy {gen} has {size} bytes")
        hit += gen == "1"
        whole += gen == "2"
    want(hit, "no death hit the writing")
    d = x.duet()
    b = offered(d, "a new song, never saved")
    want(b.count("a new song") == 8, "not every one is offered:\n" + b)
    for k in range(3):
        if k:
            d = x.duet()
            offered(d)
        d.keys("down " * k + "enter").see(re.escape("YOUR NEW SONG" + BACK), 0, 15)
        die(d)
    return f"{hit} over the writing, {whole} after it: a whole copy each time"


# ------------------------------------------------------------------ quiet

@case("quiet scripted")
def scripted(home):
    x = Box(home)
    path = x.put(SWM + "60minuteman.swm")
    x.put(*CO3, CORPUS + "dusk/acid-demo.it")
    d = x.duet(path)
    d.keys(EDIT)
    x.has(1, "an edit")
    die(d)
    was = {f: open(f, "rb").read() for f in glob.glob(f"{x.home}/{FOLDER}/**", recursive=True) if os.path.isfile(f)}
    env = dict(os.environ, HOME=x.home)
    out = x.home + "/out"
    os.mkdir(out)
    runs = [[pd.BIN, "--dump-screen", "--page", "proj"], [pd.BIN, "--dump-screen", path], [pd.BIN, "--dump", path],
            [pd.BIN, "--resave", out + "/a.swm", path], [pd.BIN, "--save-project", out + "/p.zon", x.path("acid-demo.it")],
            [pd.BIN, "--render", out + "/a.wav", "--seconds", "1", path],
            [pd.BIN, "--export-swm", out + "/e.swm", x.path("co3-demo.zon")]]
    if os.path.exists(GUI):
        for keys in "f2 home right 0 2 left", "enter", "f2 home right 0 2 ^c ^c":
            runs.append([GUI, "--gui-shot", "90", out + "/a.bmp", "--gui-keys", keys, path])
        runs.append([GUI, "--gui-shot", "30", out + "/b.bmp"])
        runs.append([GUI, "--gui-keys", "f2 home right 0 2 left ^c ^c", path])
    for r in runs:
        p = subprocess.run(r, env=env, cwd=x.dir, capture_output=True, timeout=60)
        want(p.returncode == 0, f"{' '.join(r[1:4])}: {p.returncode} {p.stderr[-300:]}")
        want(OFFER.encode() not in p.stdout, f"{r[1]} offers")
    now = {f: open(f, "rb").read() for f in glob.glob(f"{x.home}/{FOLDER}/**", recursive=True) if os.path.isfile(f)}
    want(now == was, "something was left or taken")
    if os.path.exists(GUI):  # the picture without a song, where nothing was left
        subprocess.run([GUI, "--gui-shot", "30", out + "/c.bmp"], env=dict(env, HOME=out), check=True, capture_output=True, timeout=60)
        b, c = (open(f"{out}/{n}.bmp", "rb").read() for n in "bc")
        top = 1080 * 4 * 20  # the top row has the CPU figure; a .bmp ends with it
        want(len(b) == len(c) and b[:-top] == c[:-top], "the window's picture is another one")
    return f"{len(runs)} runs"


@case("quiet window")
def window(home):
    """The window's DUET without a screen: born with unsaved work, killed, and offered."""
    if not os.path.exists(GUI):
        return "not run: no duet-gui beside " + pd.BIN
    x = Box(home)
    path = x.put(SWM + "60minuteman.swm")
    x.put("tests/corpus/sid-wizard/bass-drum.swi")
    env = dict(os.environ, HOME=x.home)
    p = subprocess.Popen([GUI, path, "bass-drum.swi"], env=env, cwd=x.dir, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        end = time.time() + 8
        while not x.copies():
            want(p.poll() is None, "duet-gui ended: " + str(p.returncode))
            want(time.time() < end, "no copy")
            time.sleep(0.05)
        d = x.duet()
        quiet(d).quit()  # it lives
    finally:
        p.kill()
        p.wait()
    d = x.duet(path)
    offered(d, "60minuteman.swm")
    opened(d, "60minuteman.swm").keys("^s").see(r"SAVED 60minuteman\.swm")
    return "a copy, and a terminal takes it"


def run(name):
    home = tempfile.mkdtemp(prefix="duet-rescue-")
    fn, *args = CASES[name]
    t0 = time.time()
    try:
        return name, True, fn(home, *args), time.time() - t0
    except Exception as e:  # a case that breaks is a red one, not the end of the run
        return name, False, f"{type(e).__name__}: {e}", time.time() - t0
    finally:
        for d in list(Duet.live):
            try:
                d.quit()
            except (OSError, ChildProcessError):
                pass
        subprocess.run(["chmod", "-R", "u+rwx", home], capture_output=True)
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
