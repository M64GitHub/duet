#!/usr/bin/env python3
"""THE QUESTION BEFORE A SONG GOES AWAY (XXXIV.2d2), through the real keys:

  quit   every way to quit asks, clean and unsaved, each answer: what is left
         on screen, what is in the files, and whether DUET is still there
  door   NEW, NEW IT, NEW SWM, OPEN, RECENT ask when something is unsaved, DROP
         always
  save   SAVE goes on only when the song is saved; what a save writes over is
         named first
  from   `^C` out of every page, editor and popup, and NO is back in it; ten
         ESC there never end DUET
  odd    held keys, a paste, a resize, 80x24, the signals

  python3 tools/leave-ask.py              # every case, under a minute; exit 0 = all pass
  python3 tools/leave-ask.py --only save

Songs are copied to a scratch folder first, HOME is one too. DUET_BIN drives
another build. The window's half is `duet-gui --gui-keys "... close"`."""
import concurrent.futures as cf
import fcntl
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
import ptydrive as pd  # noqa: E402

spec = importlib.util.spec_from_file_location("no_loss", os.path.join(HERE, "no-loss.py"))
nl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(nl)
Duet, Fail, Box, tree, settle = nl.Duet, nl.Fail, nl.Box, nl.tree, nl.settle

QUIT, UNSAVED = "REALLY QUIT?", "UNSAVED CHANGES"
EDIT = "f2 home right 0 2 left"  # another instrument on the first note
SAVE, DONT = "left left enter", "left enter"


def body(d):
    """The screen without what moves by itself: the meters fall after a note."""
    return [re.sub(r"[▁-▇]", " ", r).rstrip() for r in nl.body(d)]


def shows(d, what):
    return what in "\n".join(d.rows())


def up(d, what):
    d.see(re.escape(what), None)
    return d


def gone(d, *what):
    if not settle(lambda: not any(shows(d, w) for w in what or (QUIT, UNSAVED))):
        raise Fail("the question is still there")
    return d


def alive(d, t=0.25):
    d.pump(t)  # raises when the session ended
    return d


def ends(d, how=0):
    """It is over by itself, the way it should be."""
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
            if st != how:
                raise Fail(f"it ended with {st}, not {how}")
            return
    raise Fail("DUET is still there")


def start(home, files="it", unsaved=False, name="x"):
    x = Box(home, name)
    nl.put(x.dir, "old", nl.OLD[files])
    nl.put(x.dir, "new", nl.NEW["it"])
    d = x.duet(nl.main_file(nl.OLD[files], "old"))
    d.keys(EDIT if unsaved else "f2")
    d.pump(0.1)
    return x, d, tree(x.dir)


def changed(x, was, *names):
    now = tree(x.dir)
    for n in names:
        if now.get(n) == was.get(n):
            raise Fail(f"{n} was not written")
    x.same(was, names)


# ------------------------------------------------------------------- quit

WAYS = {"esc": "esc", "q": "f12 q", "ctrl-c": "^c", "dialog": "^o ^c"}
# keys, does it end DUET, is the song saved
CLEAN = [("enter", 0, 0), ("esc", 0, 0), ("n", 0, 0), ("right enter", 0, 0),
         ("y", 1, 0), ("left enter", 1, 0), ("^c", 1, 0)]
DIRTY = [("enter", 0, 0), ("esc", 0, 0), ("y n enter", 0, 0), (DONT, 1, 0), (SAVE, 1, 1), ("^c", 1, 0)]


def quits(home, way, unsaved):
    n = 0
    for i, (keys, over, saved) in enumerate(DIRTY if unsaved else CLEAN):
        x, d, was = start(home, unsaved=unsaved, name=f"x{i}")
        if way == "q":
            d.keys("f12")
        if way == "dialog":
            d.keys("^o")
        d.pump(0.1)
        screen = body(d)
        up(d.keys(WAYS[way].split()[-1]), UNSAVED if unsaved else QUIT)
        if unsaved and not (shows(d, "old.it") and shows(d, "then QUIT")):
            raise Fail("the question names neither the song nor what follows")
        d_keys(d, keys)
        if over:
            ends(d)
        else:
            gone(alive(d))
            if not settle(lambda: body(d) == screen):
                raise Fail(f"{keys}: another screen than before")
            d.quit()
        changed(x, was, *(["old.it"] if saved else []))
        n += 1
    return f"{n} answers"


def d_keys(d, script):
    """Keys that may end the session."""
    for k in script.split():
        os.write(d.fd, pd.keybytes(k))
        try:
            d.pump(0.08)
        except Fail:
            return


# ------------------------------------------------------------------- door

TOP = "f12 " + "up " * 9 + "down down down "  # the row of OPEN and the NEWs
DOORS = {
    "ctrl-n": ("^n", "then NEW", r"NEW SONG"),
    "new": (TOP + "right enter", "then NEW", r"NEW SONG"),
    "new-it": (TOP + "right right enter", "then NEW IT", r"NEW IT SONG"),
    "new-swm": (TOP + "right right right enter down enter", "then NEW .SWS", r"NEW \.SWS"),
    "open": ("^o n e w enter", "then OPEN new.it", r"OPENED new\.it"),
}


def door(home, name):
    keys, says, did = DOORS[name]
    x, d, was = start(home, name="clean")
    d.keys(keys).see(did)
    x.same(was)
    d.quit()
    for i, (answer, goes, saved) in enumerate([("enter", 0, 0), ("esc", 0, 0), ("^c", 0, 0), (DONT, 1, 0), (SAVE, 1, 1)]):
        x, d, was = start(home, unsaved=True, name=f"x{i}")
        *before, last = keys.split()
        d.keys(" ".join(before))
        d.pump(0.15)
        screen = body(d)
        up(d.keys(last), UNSAVED)
        up(d, says)
        d.keys(answer)
        if goes:
            d.see(did)
            gone(d)
            d.keys("f2 ^z").see(r"(?i)nothing to undo")
        else:
            gone(alive(d))
            if not settle(lambda: body(d) == screen):
                raise Fail(f"{answer}: another screen than before")
            d.keys("esc esc" if name in ("open", "new-swm") else "esc")
        changed(x, was, *(["old.it"] if saved else []))
        d.quit()
    return "clean: at once; unsaved: 5 answers"


def lands(home):
    """What replaces no song asks nothing: a `.wav`, a `.swi`, + CO-PLAY."""
    x, d, was = start(home, unsaved=True)
    with wave.open(x.path("beep.wav"), "wb") as w:
        w.setnchannels(1), w.setsampwidth(2), w.setframerate(8000)
        w.writeframes(b"\0\x40" * 400)
    shutil.copyfile(os.path.join(pd.ROOT, nl.SWM, "60minuteman.swm"), x.path("half.swm"))
    d.keys("^o b e e p enter").see(r"IMPORTED beep\.wav")
    d.keys(TOP + "right " * 4 + "enter").see(r"CO-PLAY: pick")
    d.keys("h a l f enter").see(r"CO-PLAY: half\.swm added")
    return "a sample and a second half"


def unpaired(home):
    """+ CO-PLAY, then ESC in its dialog: the next OPEN replaces again (s183d)."""
    x, d, was = start(home, unsaved=False)
    shutil.copyfile(os.path.join(pd.ROOT, nl.SWM, "60minuteman.swm"), x.path("half.swm"))
    d.keys(TOP + "right " * 4 + "enter").see(r"CO-PLAY: pick")
    d.keys("esc ^o h a l f enter").see(r"OPENED half\.swm.*OPEN replaces")
    return "ESC takes the pairing back"


def drop(home, first, second, unsaved):
    for i, yes in enumerate(("y", "left enter")):
        x = Box(home, f"x{i}")
        nl.put(x.dir, "old", nl.OLD["pair"])
        was = tree(x.dir)
        d = x.duet("old" + first)
        d.keys(TOP + "right " * 4 + "enter").see(r"CO-PLAY: pick")
        d.keys("o l d enter").see(r"CO-PLAY: old\S+ added")
        if unsaved:
            d.keys(EDIT)
        d.keys(TOP + "right " * 4).pump(0.1)
        screen = body(d)
        for no in "enter", "n", "esc", "^c":
            up(d.keys("enter"), f"DROP old{second}?")
            d.keys(no)
            gone(alive(d), f"DROP old{second}?")
            if not settle(lambda: body(d) == screen):
                raise Fail(f"{no}: another screen than before")
        up(d.keys("enter"), f"DROP old{second}?")
        d.keys(yes).see(r"DROPPED")
        x.same(was)
        d.quit()
    return "4 x no, 2 x yes"


def recent(home):
    x, d, was = start(home)
    d.quit()
    with open(os.path.join(x.home, "list"), "w") as f:
        f.write(os.path.realpath(x.path("new.it")) + "\n" + os.path.realpath(x.path("old.it")) + "x\n")
    row = "f12 " + "up " * 9 + "down " * 4 + "enter down enter"
    for answer, did in ("enter", None), (DONT, r"OPENED new\.it"):
        d = x.duet("--recent-list", os.path.join(x.home, "list"), "old.it")
        d.keys(EDIT + " " + row)
        up(d, "then OPEN new.it")
        d.keys(answer)
        d.see(did) if did else gone(alive(d))
        if not did:  # one door's question lets no other through
            up(d.keys("^n"), "then NEW")
            d.keys("esc")
        d.quit()
    x.same(was)
    return "asks, and ^N after it asks again"


# ------------------------------------------------------------------- save

def dialog(home):
    """A song without a file: SAVE is the save dialog first."""
    x = Box(home)
    nl.put(x.dir, "there", nl.NEW["it"])
    d = x.duet()
    was = tree(x.dir)
    d.keys("space f2 home z").see("PATTERN", None)
    up(d.keys("^c"), UNSAVED)
    up(d, "this song has no file yet")
    d.keys(SAVE)
    up(d, "SAVE PROJECT")
    d.keys("esc")
    gone(alive(d), "SAVE PROJECT")
    x.same(was)
    # ^C over that dialog, SAVE again: the name typed there stands
    up(d.keys("^c"), UNSAVED)
    d.keys(SAVE)
    up(d, "SAVE PROJECT")
    d.keys("bksp " * 8 + "t h e r e enter").see(r"there\.it EXISTS - ENTER overwrites", None)
    up(d.keys("^c"), UNSAVED)
    d.keys("esc")
    gone(alive(d))
    up(d.keys("^c"), UNSAVED)
    d.keys(SAVE)
    up(d, "SAVE PROJECT").see(r"❯ there", None)
    x.same(was)
    d_keys(d, "bksp " * 5 + "m i n e enter")
    ends(d)
    changed(x, was, "mine.zon", "mine.it")
    return "ESC keeps DUET, a name ends it"


def fails(home):
    """A read-only song: DUET stays, whatever was to follow."""
    for i, keys in enumerate(("^c", "^n", "^o n e w enter")):
        x, d, was = start(home, unsaved=True, name=f"x{i}")
        os.chmod(x.path("old.it"), 0o444)
        up(d.keys(keys), UNSAVED)
        d.keys(SAVE).see(r"IT SAVE FAILED: old\.it: no write permission - nothing changed")
        gone(alive(d))
        os.chmod(x.path("old.it"), 0o644)
        x.same(was)
        d.keys("esc esc f2 ^s").see(r"SAVED old\.it")  # nothing goes on after a later save
        alive(d)
        d.quit()
    return "3 doors"


def mixer(home):
    """An .it cannot hold the mixer: the save says so, and DUET stays to say it."""
    x, d, was = start(home, unsaved=True)
    d.keys("f2 cdown tab sup")  # a send
    up(d.keys("^c"), UNSAVED)
    d.keys(SAVE).see(r"SAVED old\.it - MIXER and FX settings are \.zon-only, NOT written")
    changed(x, was, "old.it")
    gone(alive(d))
    up(d.keys("^c"), QUIT)
    d_keys(d, "y")
    ends(d)
    return "it is told, then it quits"


def project(home, stranger):
    """`p.zon` plays old.it: ^S writes p.it, and may not take another song's."""
    x = Box(home)
    nl.put(x.dir, "old", nl.OLD["duo"])
    os.rename(x.path("old.zon"), x.path("p.zon"))
    for ext in stranger:
        nl.put(x.dir, "p", nl.NEW["it" if ext == ".it" else "swm"])
    was = tree(x.dir)
    d = x.duet("p.zon")
    d.keys(EDIT)
    says = "OVERWRITE " + " + ".join("p" + e for e in stranger) + "?"
    out = ["p.zon", "p.it", "p.swm"]
    if stranger:
        for no in "enter", "esc", "n", "^c":
            up(d.keys("^s"), says)
            d.keys(no).see(r"NOT SAVED - SAVE AS")
            gone(d, says)
            x.same(was)
        up(d.keys("^c"), UNSAVED)  # SAVE on the way out meets the same question
        up(d.keys(SAVE), says)
        d.keys("enter").see(r"NOT SAVED")
        gone(alive(d), says)
        x.same(was)
        up(d.keys("^s"), says)
        d.keys("y")
    else:
        d.keys("^s")
    d.see(r"SAVED p\.zon \+ p\.it \+ p\.swm")
    changed(x, was, *out)
    d.keys("esc " + EDIT.replace("2", "3") + " ^s")  # they are its own now
    d.pump(0.2)
    if shows(d, "OVERWRITE"):
        raise Fail("it asks about its own file")
    return says if stranger else "nothing to ask"


def way_out(home):
    """SAVE, OVERWRITE? YES, and out."""
    x = Box(home)
    nl.put(x.dir, "old", nl.OLD["zon"])
    os.rename(x.path("old.zon"), x.path("p.zon"))
    nl.put(x.dir, "p", nl.NEW["it"])
    was = tree(x.dir)
    d = x.duet("p.zon")
    up(d.keys(EDIT + " esc"), UNSAVED)
    up(d.keys(SAVE), "OVERWRITE p.it?")
    d_keys(d, "left enter")
    ends(d)
    changed(x, was, "p.zon", "p.it")
    return "saved and gone"


def save_as(home):
    """SAVE AS counts every file it will write."""
    for i, (there, says) in enumerate([
        ([".swm"], r"victim\.swm EXISTS - ENTER overwrites"),
        ([".it"], r"victim\.it EXISTS - ENTER overwrites"),
        ([".zon", ".it", ".swm"], r"victim\.zon \+ \.it \+ \.swm EXIST - ENTER overwrites"),
        ([], None),
    ]):
        x = Box(home, f"x{i}")
        nl.put(x.dir, "old", nl.OLD["duo"])
        for ext in there:
            nl.put(x.dir, "victim", [f for f in nl.NEW["swm" if ext == ".swm" else "zon"] if f[1] == ext])
        was = tree(x.dir)
        d = x.duet("old.zon")
        d.keys(TOP + "down right right enter")
        up(d, "SAVE PROJECT: name.zon + name.it + name.swm")
        d.keys("bksp bksp bksp v i c t i m enter")
        if says:
            d.see(says, None)
            x.same(was)
            d.keys("enter")
        d.see(r"SAVED victim\.zon")
        changed(x, was, "victim.zon", "victim.it", "victim.swm")
        d.quit()
    return "one, one, three, none"


def report(home):
    """The save report comes after a ^S, and not on the way out."""
    x, d, was = start(home)
    d.keys("f2 l")
    d.keys("esc")
    d.keys("c= " * 8 + "home z").pump(0.1)  # a note on a pattern nothing plays
    d.keys("^s").see(r"SAVED old\.it")
    said = settle(lambda: shows(d, "CLEAR ALL"), 1.0)
    if not said:
        raise Fail("no save report after ^S: the case shows nothing")
    d.keys("esc " + EDIT)
    up(d.keys("^c"), UNSAVED)
    d.keys("left left")
    os.write(d.fd, b"\r")
    ends(d)
    return "there after ^S, not on the way out"


# ------------------------------------------------------------------- from

I = "f4 enter "
PLACES = {
    "pattern": "f2", "mark": "f2 alt+b down", "length": "f2 l", "goto": "^g", "ops": "f2 ^p", "undo": "^u",
    "markers": "f2 alt+k", "fx": "f2 right right right enter", "history": "f2 alt+shift+p", "bounce": "f2 alt+b down ^b",
    "help": "?", "instruments": "f4", "editor": I, "name": I + "up up enter X", "pcm": "f4 a", "import": "f4 ^p i m p o r t",
    "ins-ops": "f4 ^p", "song": "f11", "song-ops": "f11 ^p", "project": "f12", "project-name": "f12 " + "up " * 9 + "enter X",
    "number": "f12 " + "up " * 9 + "down down 7", "mixer": "f2 cdown", "mixer-ops": "f2 cdown ^p", "mixer-fx": "f2 cdown tab",
    "export": "^e", "dialog": "^o", "dialog-favs": "^o tab", "load": "f4 i", "save-as": TOP + "down right right enter",
    "newswm": TOP + "right right right enter", "scope": "f4 o",
}
SWM = {"swm-song": "f11", "swm-ops": "f11 ^p", "swm-seq": "f11 enter", "swm-ins": "f4 enter", "swm-chords": "f4 tab", "swm-subtune": "f11 up"}


def place(home, name):
    swm = name in SWM
    x = Box(home)
    nl.put(x.dir, "old", nl.OLD["swm" if swm else "it"])
    d = x.duet("old.swm" if swm else "old.it")
    was = tree(x.dir)
    d.keys(SWM[name] if swm else PLACES[name])
    d.pump(0.25)
    screen = body(d)
    for no in "esc", "enter", "n":
        d.keys("^c")
        d.see(r"REALLY QUIT\?|UNSAVED CHANGES", None)
        if no == "n" and shows(d, UNSAVED):
            no = "esc"
        d.keys(no)
        gone(alive(d))
        if not settle(lambda: body(d) == screen):
            now = body(d)
            i = next(i for i, (a, b) in enumerate(zip(screen, now)) if a != b)
            raise Fail(f"{no}: not where it was\n       row {i + 1}: {screen[i]}\n       row {i + 1}: {now[i]}")
    for i in range(10):
        d.keys("esc")
    alive(d)
    d_keys(d, "repesc " * 5)
    alive(d)
    # the second ^C, from wherever that was
    d.keys("esc") if shows(d, QUIT) or shows(d, UNSAVED) else None
    up(d.keys("^c"), "QUIT")
    d_keys(d, "^c")
    ends(d)
    x.same(was)
    return "^C asks, NO is back in it, 10 ESC stay, ^C ^C ends"


# ------------------------------------------------------------------- odd

def held(home):
    x, d, was = start(home, unsaved=True)
    d.keys("esc")
    up(d, UNSAVED)
    d.keys("repesc " * 15 + "repenter " * 15)
    up(d, UNSAVED)
    d.keys("esc " + "repesc " * 10)
    gone(alive(d))
    # the ENTER that says CANCEL, held: the button behind it stays unpressed
    d.keys(TOP + "right enter")
    up(d, "then NEW")
    d.keys("repenter " * 10 + "enter " + "repenter " * 15)
    gone(alive(d))
    x.same(was)
    return "ESC and ENTER"


def paste(home):
    for i, unsaved in enumerate((False, True)):
        x, d, was = start(home, unsaved=unsaved, name=f"x{i}")
        up(d.keys("^c"), UNSAVED if unsaved else QUIT)
        for text in b"yes\ry\r\n", b"y\r", b"\r\r\r", b"rm -rf y\r" * 200, b"yy":
            os.write(d.fd, text)
            alive(d)
            up(d, UNSAVED if unsaved else QUIT)
        d.keys("left left")
        os.write(d.fd, b"y\ry\r")  # with the cursor on YES or SAVE
        up(alive(d), UNSAVED if unsaved else QUIT)
        x.same(was)
        d_keys(d, "esc")
        gone(alive(d))
        d.quit()
    return "nothing answered"


def size(d, rows, cols):
    d.grid = [[" "] * nl.ct.COLS for _ in range(nl.ct.ROWS)]
    fcntl.ioctl(d.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


def resize(home):
    x, d, _ = start(home, unsaved=True)
    d.keys("^o")
    up(d.keys("^c"), UNSAVED)
    for rows, cols in (24, 80), (40, 150):
        size(d, rows, cols)
        d.see(r"╭── UNSAVED CHANGES ─+╮", None, 8.0)
        d.see(r"SAVE +DON'T SAVE +CANCEL", None)
        at = next(i for i, r in enumerate(d.rows()) if UNSAVED in r)
        if not 0 < at < rows - 9:
            raise Fail(f"{cols}x{rows}: the popup is at row {at}")
    d.keys("esc")
    gone(alive(d))
    up(d, "OPEN: FILE")
    return "80x24 and back, still over the dialog"


def signals(home):
    n = 0
    for sig in signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGKILL:
        for keys in "", "^c":
            x, d, was = start(home, unsaved=True, name=f"x{n}")
            if keys:
                up(d.keys(keys), UNSAVED)
            t0 = time.time()
            os.kill(d.pid, sig)
            ends(d, int(sig))
            if time.time() - t0 > 1:
                raise Fail(f"{sig.name} took {time.time() - t0:.1f} s")
            x.same(was)
            n += 1
    return "4 signals, with the question up and without"


def plays_on(home):
    x, d, _ = start(home)
    d.keys("f5")
    up(d.keys("^c"), QUIT)
    d.pump(0.2)
    clock = lambda: re.findall(r"\d+:\d\d(?:\.\d+)?", d.rows()[-1] + d.rows()[1])  # noqa: E731
    rows = lambda: d.rows()[1:] and d.rows()[1]  # noqa: E731
    a, c = rows(), clock()
    d.pump(1.5)
    if rows() == a and clock() == c:
        raise Fail(f"nothing moves: {a} {c}")
    return "the song goes on under the question"


CASES = {f"quit {w} {'unsaved' if u else 'clean'}": (quits, w, u) for w in WAYS for u in (False, True)}
CASES |= {f"door {n}": (door, n) for n in DOORS}
CASES |= {
    "door drop swm": (drop, ".it", ".swm", False),
    "door drop swm unsaved": (drop, ".it", ".swm", True),
    "door drop it": (drop, ".swm", ".it", False),
    "door drop it unsaved": (drop, ".swm", ".it", True),
    "door recent": (recent,),
    "door lands": (lands,),
    "door co-play taken back": (unpaired,),
    "save dialog": (dialog,),
    "save fails": (fails,),
    "save mixer": (mixer,),
    "save own": (project, []),
    "save over .it": (project, [".it"]),
    "save over .swm": (project, [".swm"]),
    "save over both": (project, [".it", ".swm"]),
    "save way out": (way_out,),
    "save as": (save_as,),
    "save report": (report,),
}
CASES |= {f"from {p}": (place, p) for p in list(PLACES) + list(SWM)}
CASES |= {"odd held": (held,), "odd paste": (paste,), "odd resize": (resize,), "odd signals": (signals,), "odd plays": (plays_on,)}


def run(name):
    home = tempfile.mkdtemp(prefix="duet-ask-")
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
            print(f"{'ok  ' if ok else 'FAIL'} {name:22} {took:5.1f} s  {note}", flush=True)
    print(f"{len(names) - bad} of {len(names)} pass")
    return bad != 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
