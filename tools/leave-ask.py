#!/usr/bin/env python3
"""THE QUESTION BEFORE A SONG GOES AWAY (XXXIV.2d2), through the real keys:

  quit   every way to quit asks, clean and unsaved, each answer: what is left
         on screen, what is in the files, and whether DUET is still there
  door   NEW, NEW IT, NEW SWM, OPEN, RECENT ask when something is unsaved, DROP
         always
  save   SAVE goes on only when the song is saved; what a save writes over is
         named first
  kept   a save of a module names what is not in the file, that and nothing
         else, and DUET stays (XXXIV.2f)
  other  `^S` asks over a file that something else has changed: other bytes, not
         another date, and it follows the song wherever it goes (XXXIV.2f)
  from   `^C` out of every page, editor and popup, and NO is back in it; ten
         ESC there never end DUET
  odd    held keys, a paste, a resize, 80x24, the signals

  python3 tools/leave-ask.py              # every case, about a minute; exit 0 = all pass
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


# ------------------------------------------------------------------- kept

SEND, FADER = "f2 cdown tab sup ", "f2 cdown sup "
PAN, QUALITY = nl.MODEL + "right sright ", nl.TOP + "down " * 6 + "sright "
MIX = "MIXER and FX"


def only(d, said):
    """The top row says exactly this."""
    d.see(r"[■▶●] " + re.escape(said) + "$")
    return d


def tune(home, name="x", stem="a", kind="swm", args=()):
    x = Box(home, name)
    nl.put(x.dir, stem, nl.OLD[kind])
    return x, x.duet(*args, stem + nl.OLD[kind][0][1]), tree(x.dir)


def kept(home):
    """Each thing alone, unsaved until the save that names it, and nothing once
    it is back where it was."""
    for i, (keys, back, word) in enumerate([
        (SEND, "0", MIX), (FADER, "^z", MIX),
        (PAN, nl.MODEL + "right sleft", "PAN"), (QUALITY, nl.TOP + "down " * 6 + "sleft", "QUALITY"),
    ]):
        x, d, was = tune(home, f"x{i}")
        d.keys(keys + "^c")
        up(d, UNSAVED)
        only(d.keys("esc ^s"), f"SAVED a.swm - NOT in the file: {word}")
        up(d.keys("^c"), QUIT)
        only(d.keys("esc ^s"), f"SAVED a.swm - NOT in the file: {word}")
        only(d.keys(back + " ^s"), "SAVED a.swm")
        x.same(was)
        d.quit()
    return "a send, a fader, PAN, QUALITY"


def kept_all(home):
    x, d, was = tune(home)
    only(d.keys(QUALITY + PAN + SEND + "f10"), f"SAVED a.swm - NOT in the file: {MIX}, PAN, QUALITY")
    d.pump(3.3)  # long enough to read
    only(d, f"SAVED a.swm - NOT in the file: {MIX}, PAN, QUALITY")
    x.same(was)
    only(d.keys(nl.MODEL + "enter ^s"), f"SAVED a.swm + a.swm.chip - NOT in the file: {MIX}, PAN, QUALITY")
    x.same(was, ["a.swm.chip"])
    d.quit()
    # the last chip of a tune counts as the first does
    x, d, was = tune(home, "y", kind="sws")
    only(d.keys(nl.MODEL + "down right sright ^s"), "SAVED a.sws - NOT in the file: PAN")
    return "all at once, for over three seconds"


def kept_none(home):
    """What a save does keep, and what no save ever kept, is not named."""
    x, d, was = tune(home)
    only(d.keys(nl.MODEL + "enter ^s"), "SAVED a.swm + a.swm.chip")
    d.keys("f2 af9").see(r"MUTED \(never saved\)")
    d.keys("right af10").see(r"SOLO")
    only(d.keys("^s"), "SAVED a.swm")
    only(d.keys(EDIT + " ^s"), "SAVED a.swm")
    changed(x, was, "a.swm", "a.swm.chip")
    d.quit()
    x, d, was = tune(home, "y", args=["--sid-quality", "fast"])  # his launch, no change of his
    nl.put(x.dir, "b", nl.NEW["swm"])
    only(d.keys("^s"), "SAVED a.swm")
    nl.open_(d, "b.swm")
    only(d.keys("^s"), "SAVED b.swm")
    only(d.keys(QUALITY + "^s"), "SAVED b.swm - NOT in the file: QUALITY")
    nl.open_(d, "a.swm")
    only(d.keys("^s"), "SAVED a.swm")
    d.keys(TOP + "right right right enter enter").see(r"NEW \.SWM")
    d.keys("^s").pump(0.2)
    only(d.keys("bksp " * 8 + "n enter"), "SAVED n.swm")
    return "MODEL, a mute, a solo, an edit, --sid-quality"


def kept_zon(home):
    """A `.zon` around only a module keeps none of it either."""
    x = Box(home)
    nl.put(x.dir, "p", nl.OLD["swm"])
    nl.zon_of(x, "p.zon", "p.swm")
    d = x.duet("p.zon")
    only(d.keys("^s"), "SAVED p.zon + p.swm (SWM project)")
    only(d.keys(SEND + PAN + "^s"), f"SAVED p.zon + p.swm (SWM project) - NOT in the file: {MIX}, PAN")
    up(d.keys("^c"), QUIT)
    d.keys("esc")
    d.quit()
    # one that somebody wrote by hand: the save takes it out of the file
    with open(x.path("p.zon"), "w") as f:
        f.write('.{ .version = 11, .name = "p", .swm = "p.swm", .sid_quality = "fast", '
                '.sids = .{ .{ .model = "8580", .pan = -40 } }, .mixer = .{ .master = .{ .fader = .{ .on = true, .db = -6 } } } }\n')
    d = x.duet("p.zon")
    only(d.keys("^s"), f"SAVED p.zon + p.swm (SWM project) - NOT in the file: {MIX}, PAN, QUALITY")
    if any(w in tree(x.dir)["p.zon"] for w in (b"mixer", b"pan", b"quality")):
        raise Fail("it is in the file")
    return "changed here, or written by hand"


def kept_out(home):
    """SAVE on the way out: DUET stays to say it, whatever was to follow."""
    for i, (door_, says) in enumerate([("^c", "then QUIT"), ("^n", "then NEW"), ("^o b enter", "then OPEN b.swm")]):
        x, d, was = tune(home, f"x{i}")
        nl.put(x.dir, "b", nl.NEW["swm"])
        up(d.keys(EDIT + " " + SEND + door_), says)
        only(d.keys(SAVE), f"SAVED a.swm - NOT in the file: {MIX}")
        gone(alive(d))
        if "a.swm" not in d.rows()[1] or tree(x.dir)["a.swm"] == was["a.swm"]:
            raise Fail("the song is gone, or not saved")
        up(d.keys("^c"), QUIT)
        d_keys(d, "y")
        ends(d)
    return "3 doors, and the next quit ends it"


def kept_as(home):
    x, d, was = tune(home)
    only(d.keys(PAN + nl.SAVE_AS + " bksp b enter"), "SAVED b.swm - NOT in the file: PAN")
    changed(x, was, "b.swm")
    d.quit()
    x = Box(home, "y")  # a project keeps them: nothing to say
    nl.put(x.dir, "p", nl.OLD["duo"])
    d = x.duet("p.zon")
    d.keys(nl.MODEL_IT + "right sright").see(r"SID 1 pan R +5 - SAVE keeps it in the \.zon$")
    d.keys(nl.SWM_AS + " bksp q enter").see(r"SAVED q\.swm - project points here now \(save it too\)$")
    only(d.keys("^s y"), "SAVED p.zon + p.it + p.swm - the module was copied here, q.swm is untouched")
    d.quit()
    d = x.duet("p.zon")
    d.keys(nl.MODEL_IT + "right sright").see(r"SID 1 pan R +10 ")
    return "SAVE AS says it, SAVE SWM AS in a project does not"


def kept_words(home):
    """PAN where no save keeps it; `copied here` only for another file."""
    x, d, _ = tune(home)
    d.keys(PAN).see(r"SID 1 pan R +5 - a save does NOT keep it: a SID-Wizard file has no stereo field$")
    d.quit()
    x = Box(home, "y")
    nl.put(x.dir, "p", nl.OLD["duo"])
    nl.put(x.dir, "m", nl.OLD["swm"])
    os.symlink("p.swm", x.path("same.swm"))
    nl.zon_of(x, "o.zon", "m.swm")
    for i, arg in enumerate(["p.zon", "./p.zon", "../songs/p.zon", os.path.realpath(x.path("p.zon"))]):
        d = x.duet(arg)
        for _ in range(2):
            only(d.keys("^s"), "SAVED p.zon + p.it + p.swm")
            d.keys("f2").pump(0.1)
        d.quit()
    d = x.duet("o.zon")
    only(d.keys("^s"), "SAVED o.zon + o.swm - the module was copied here, m.swm is untouched")
    if "SONG o.swm" not in d.rows()[1]:
        raise Fail(f"the header names another file: {d.rows()[1]}")
    only(d.keys("f2 ^s"), "SAVED o.zon + o.swm (SWM project)")
    return "PAN, four spellings of one project, one that moves"


def kept_narrow(home):
    """80 columns and a long name: the names give way, not the news."""
    stem = "a-very-long-name-for-a-tune-that-somebody-did-type"
    x, d, _ = tune(home, stem=stem)
    size(d, 24, 80)
    d.see(r"SID-WIZARD|SWM", None, 8.0)
    d.keys(QUALITY + PAN + SEND + "^s").see(rf"SAVED a-very-\S*\.\.\. - NOT in the file: {MIX}, PAN, QUALITY")
    return "80x24"


# ------------------------------------------------------------------ other

SINCE = "it changed on disk since you opened it"
NOT = r"NOT SAVED - SAVE AS"


def by_other(x, name, how="more"):
    """Another program has the file now."""
    p = x.path(name)
    old = open(p, "rb").read() if os.path.exists(p) else b""
    if how == "touched":
        os.utime(p, (1, 1))
    elif how == "gone":
        os.remove(p)
    elif how == "again":  # as ultimon and DUET write: a new file in its place
        with open(p + "~", "wb") as f:
            f.write(old)
        os.rename(p + "~", p)
    elif ".sw" in name and not name.endswith(".chip"):  # another letter in the author's name
        at = 4 + re.search(rb"[A-Y]{4}", old[4:64]).start()
        with open(p, "r+b") as f:
            f.seek(at)
            f.write(bytes([old[at] + 1]))
    else:
        with open(p, "ab") as f:  # (what the loaders do not read)
            f.write(b"\n" if name.endswith((".zon", ".chip")) else b"another program")


def quiet(d, said, key="^s"):
    """Saved without a question."""
    only(d.keys(key), said)
    if shows(d, "OVERWRITE"):
        raise Fail("it asks, and nothing changed")
    d.keys("f2").pump(0.05)


def asks(d, names, why=SINCE, key="^s"):
    up(d.keys(key), f"OVERWRITE {names}?")
    if why:
        up(d, why)
    elif shows(d, "changed on disk"):
        raise Fail("it says that something changed, and it is only another song's")
    return d


def other(home, kind, name, says):
    """One file of a song, changed: NO in every way writes nothing, YES writes,
    and then the file is DUET's again."""
    x, d, _ = tune(home, stem="p", kind=kind)
    quiet(d, says)
    d.keys(EDIT)
    by_other(x, name)
    was = tree(x.dir)
    for no in "enter", "esc", "n", "^c", "right enter":
        asks(d, name)
        d.keys(no).see(NOT)
        gone(alive(d), "OVERWRITE")
        x.same(was)
    asks(d, name).keys("y")
    only(d, says)
    now = tree(x.dir)
    if now[name] == was[name]:
        raise Fail(f"{name} was not written")
    quiet(d, says)
    if tree(x.dir) != now:
        raise Fail("the same song saved again is another file")
    by_other(x, name)  # ... and it is watched from there on
    asks(d, name, key="f10").keys("left enter")
    only(d, says)
    return "5 x no, 2 x yes"


def other_not(home):
    """Touched, written again as it was, gone: nobody's work is at stake."""
    n = 0
    for kind, files, says in [("swm", ["p.swm"], "SAVED p.swm"), ("it", ["p.it"], "SAVED p.it"),
                              ("duo", ["p.zon", "p.it", "p.swm"], "SAVED p.zon + p.it + p.swm")]:
        x, d, _ = tune(home, kind, stem="p", kind=kind)
        d.keys("^s").see(r"SAVED")
        now = tree(x.dir)
        for how in "touched", "again", "gone":
            for f in files:
                by_other(x, f, how)
                n += 1
            quiet(d, says)
            x.same(now, ["p.zon"] if how == "gone" else [])  # (its comment was in the file only)
        d.quit()
    return f"{n} files"


def other_chip(home):
    """The `.chip` file, when the save would write it."""
    x, d, _ = tune(home)
    d.keys(nl.MODEL + "enter").see(r"MOS 6581")
    nl.chip_file(x, "a.swm", "8580\n")  # there was none when the tune was opened
    asks(d, "a.swm.chip").keys("n").see(NOT)
    nl.chip_is(x, "a.swm", "8580\n")
    only(asks(d, "a.swm.chip").keys("y"), "SAVED a.swm + a.swm.chip")
    nl.chip_is(x, "a.swm", "6581\n")
    quiet(d, "SAVED a.swm")
    d.keys(nl.MODEL + "enter").see(r"MOS 8580")
    quiet(d, "SAVED a.swm + a.swm.chip")  # his own change over DUET's own file
    nl.chip_file(x, "a.swm", "8580 8580")  # the same meaning: the save leaves it alone
    quiet(d, "SAVED a.swm")
    nl.chip_is(x, "a.swm", "8580 8580")
    d.keys(nl.MODEL + "enter").see(r"MOS 6581")
    quiet(d, "SAVED a.swm + a.swm.chip")  # DUET read it at the save before
    nl.chip_file(x, "a.swm", "8580\n")  # ultimon, an export over both
    by_other(x, "a.swm")
    only(asks(d, "a.swm + a.swm.chip", "they changed on disk since you opened them").keys("y"), "SAVED a.swm + a.swm.chip")
    nl.chip_file(x, "a.swm", "8580\n")
    os.remove(x.path("a.swm.chip"))
    quiet(d, "SAVED a.swm + a.swm.chip")
    return "new, changed, the same meaning, with its module, gone"


def other_two(home):
    """Two DUETs on one tune: neither writes over the other's work unasked."""
    x = Box(home)
    nl.put(x.dir, "a", nl.OLD["swm"])
    a, b = x.duet("a.swm"), x.duet("a.swm")
    a.keys(EDIT)
    b.keys(EDIT.replace("2", "3"))
    quiet(b, "SAVED a.swm")
    his = tree(x.dir)
    asks(a, "a.swm").keys("n").see(NOT)
    x.same(his)
    only(asks(a, "a.swm").keys("y"), "SAVED a.swm")
    if tree(x.dir) == his:
        raise Fail("YES wrote nothing")
    quiet(a, "SAVED a.swm")
    only(asks(b, "a.swm").keys("y"), "SAVED a.swm")
    x.same(his)
    quiet(b, "SAVED a.swm")
    asks(a, "a.swm").keys("n")
    return "the first asks, then the second"


def other_link(home):
    x = Box(home)
    real = os.path.join(x.home, "real")
    os.mkdir(real)
    nl.put(real, "far", nl.OLD["swm"])
    os.symlink("../real/far.swm", x.path("a.swm"))
    d = x.duet("a.swm")
    quiet(d, "SAVED a.swm")
    by_other(x, "a.swm")  # through the link, which is the file behind it
    asks(d, "a.swm").keys("n").see(NOT)
    only(asks(d, "a.swm").keys("y"), "SAVED a.swm")
    nl.put(real, "near", nl.NEW["swm"])  # the link leads to another tune now
    os.remove(x.path("a.swm"))
    os.symlink("../real/near.swm", x.path("a.swm"))
    asks(d, "a.swm").keys("n").see(NOT)
    if os.readlink(x.path("a.swm")) != "../real/near.swm":
        raise Fail("the link is another one")
    return "changed behind it, and led elsewhere"


def other_follows(home):
    """What DUET saw belongs to the song it has open."""
    x, d, _ = tune(home)
    nl.put(x.dir, "b", nl.NEW["swm"])
    d.keys(nl.SAVE_AS + " bksp c enter").see(r"SAVED c\.swm$")
    by_other(x, "a.swm")  # the file it came from is no longer the song's
    quiet(d, "SAVED c.swm")
    by_other(x, "c.swm")
    asks(d, "c.swm").keys("n")
    nl.open_(d, "b.swm")
    quiet(d, "SAVED b.swm")
    nl.open_(d, "a.swm")  # read again, as the other program left it
    quiet(d, "SAVED a.swm")
    by_other(x, "a.swm")
    asks(d, "a.swm").keys("n")
    d.keys("^n").see(r"NEW SONG")
    d.keys("^s")
    up(d, "SAVE PROJECT")
    d.keys("bksp " * 8 + "n enter").see(r"SAVED n\.zon \+ n\.it")
    quiet(d, "SAVED n.zon + n.it")
    by_other(x, "n.it")
    asks(d, "n.it").keys("n")
    d.quit()
    nl.put(x.dir, "s", nl.OLD["it"])  # an .it under another name
    d = x.duet("s.it")
    d.keys(nl.TOP + "down " * 4 + "right right enter").pump(0.2)
    d.keys("bksp t enter").see(r"SAVED t\.it$")
    by_other(x, "s.it")
    quiet(d, "SAVED t.it")
    by_other(x, "t.it")
    asks(d, "t.it").keys("n")
    return "SAVE AS, ^O, ^O back, NEW, a first save, an .it"


def other_pair(home):
    """+ CO-PLAY and DROP, from either side."""
    for i, (first, second) in enumerate(((".it", ".swm"), (".swm", ".it"))):
        x = Box(home, f"x{i}")
        nl.put(x.dir, "a", nl.OLD["pair"])
        d = x.duet("a" + first)
        by_other(x, "a" + second)  # before it is read: no change
        d.keys(TOP + "right " * 4 + "enter").see(r"CO-PLAY: pick")
        d.keys("a enter").see(r"CO-PLAY: a\S+ added")
        d.keys(TOP + "right " * 4 + "enter y").see(r"DROPPED")
        by_other(x, "a" + second)  # not the session's any more
        quiet(d, f"SAVED a{first}")
        by_other(x, "a" + first)
        asks(d, "a" + first).keys("n")
        # ... and the pair as a project: the module moves beside it
        d.keys(TOP + "right " * 4 + "enter").see(r"CO-PLAY: pick")
        d.keys("a enter").see(r"CO-PLAY: a\S+ added")
        d.keys("^s").pump(0.2)
        d.keys("bksp p enter").see(r"SAVED p\.zon \+ p\.it \+ p\.swm - the module was copied here, a\.swm is untouched$")
        by_other(x, "a.swm")
        by_other(x, "a.it")
        quiet(d, "SAVED p.zon + p.it + p.swm")
        by_other(x, "p.swm")
        asks(d, "p.swm").keys("y").see(r"SAVED p\.zon \+ p\.it \+ p\.swm$")
        d.quit()
    return "from the .it, from the .swm, and saved together"


def other_several(home):
    """One question for all of them, another song's file among them."""
    x, d, _ = tune(home, stem="p", kind="duo")
    d.keys("^s").see(r"SAVED")
    for names, why in [(["p.it"], SINCE), (["p.zon", "p.swm"], "they changed on disk since you opened them"),
                       (["p.zon", "p.it", "p.swm"], "they changed on disk since you opened them")]:
        for f in names:
            by_other(x, f)
        only(asks(d, " + ".join(names), why).keys("y"), "SAVED p.zon + p.it + p.swm")
        quiet(d, "SAVED p.zon + p.it + p.swm")
    d.quit()
    x = Box(home, "y")
    nl.put(x.dir, "old", nl.OLD["duo"])
    os.rename(x.path("old.zon"), x.path("p.zon"))
    nl.put(x.dir, "p", nl.NEW["it"])
    d = x.duet("p.zon")
    asks(d, "p.it", None).keys("n").see(NOT)
    by_other(x, "p.zon")
    asks(d, "p.zon + p.it", "p.zon changed on disk since you opened it").keys("n").see(NOT)
    by_other(x, "old.swm")  # it is read from there and not written
    asks(d, "p.zon + p.it", "p.zon changed on disk since you opened it").keys("y").see(r"SAVED p\.zon \+ p\.it \+ p\.swm")
    quiet(d, "SAVED p.zon + p.it + p.swm")
    return "one, two and three of a project, and a stranger's"


def other_out(home):
    """SAVE on the way out meets the same question; the SAVE button too."""
    x, d, _ = tune(home)
    by_other(x, "a.swm")
    was = tree(x.dir)
    up(d.keys(EDIT + " ^c"), UNSAVED)
    asks(d, "a.swm", key=SAVE).keys("enter").see(NOT)
    gone(alive(d), "OVERWRITE")
    x.same(was)
    asks(d, "a.swm", key=nl.TOP + "down " * 4 + "right enter").keys("esc").see(NOT)
    up(d.keys("^c"), UNSAVED)
    asks(d, "a.swm", key=SAVE)
    d_keys(d, "y")
    ends(d)
    changed(x, was, "a.swm")
    # what is left behind keeps DUET here, asked or not
    x, d, _ = tune(home, "y")
    by_other(x, "a.swm")
    up(d.keys(SEND + "^c"), UNSAVED)
    asks(d, "a.swm", key=SAVE)
    only(d.keys("y"), f"SAVED a.swm - NOT in the file: {MIX}")
    up(alive(d).keys("^c"), QUIT)
    return "NO stays, YES ends, and with a send it stays"


def other_fails(home):
    """A file DUET may not write is no question: the save says what is wrong."""
    x, d, _ = tune(home)
    was = tree(x.dir)
    for mode in 0o444, 0o000:
        os.chmod(x.path("a.swm"), mode)
        d.keys("^s").see(r"SWM SAVE FAILED: a\.swm: no write permission - nothing changed")
        os.chmod(x.path("a.swm"), 0o644)
    x.same(was)
    os.remove(x.path("a.swm"))
    os.mkdir(x.path("a.swm"))
    d.keys("^s").see(r"SWM SAVE FAILED: a\.swm: ")
    os.rmdir(x.path("a.swm"))
    quiet(d, "SAVED a.swm")
    x.same(was)
    return "read-only, closed, a folder"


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
CASES |= {f"kept {n}": (f,) for n, f in {
    "each": kept, "all": kept_all, "none": kept_none, "zon": kept_zon, "way out": kept_out, "save as": kept_as,
    "words": kept_words, "80x24": kept_narrow}.items()}
ALL3 = "SAVED p.zon + p.it + p.swm"
CASES |= {
    "other .swm": (other, "swm", "p.swm", "SAVED p.swm"),
    "other .it": (other, "it", "p.it", "SAVED p.it"),
    "other project's .zon": (other, "duo", "p.zon", ALL3),
    "other project's .it": (other, "duo", "p.it", ALL3),
    "other project's .swm": (other, "duo", "p.swm", ALL3),
    "other .chip": (other_chip,),
    "other not": (other_not,),
    "other two DUETs": (other_two,),
    "other link": (other_link,),
    "other follows": (other_follows,),
    "other pair": (other_pair,),
    "other several": (other_several,),
    "other way out": (other_out,),
    "other fails": (other_fails,),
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
