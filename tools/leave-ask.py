#!/usr/bin/env python3
"""THE QUESTION BEFORE A SONG GOES AWAY (XXXIV.2d2), through the real keys:

  quit   every way to quit asks, clean and unsaved, each answer: what is left
         on screen, what is in the files, and whether DUET is still there
  door   NEW, NEW IT, NEW SWM, OPEN, RECENT ask when something is unsaved, DROP
         always
  save   SAVE goes on only when the song is saved; what a save writes over is
         named first
  kept   a save of a module names what is not in the file, that and nothing
         else, and DUET stays (XXXIV.2f); the first time a note says it, too
  duet   SAVE AS DUET, the project around a lone module or .it: it holds everything,
         its two notes come when they should and never twice, and no file of
         anybody's goes unasked (XXXIV.2h), the one that was opened included
         (XXXV.2)
  first  a new song: F5 plays it, untouched it asks nothing, and no ENTER empties
         a pattern (XXXV.2)
  pair   + CO-PLAY is unsaved work, and a DROP takes that back (XXXV.2)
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


def finds(d, rx):
    """A row of the screen, the pixels between the words taken for spaces."""
    look = lambda: re.search(rx, re.sub(r"[▀▄█▌▐▁-▇]", " ", "\n".join(d.rows())), re.M)  # noqa: E731
    if not settle(look):
        raise Fail(f"no /{rx}/ on the screen; the top row: {d.rows()[0].strip()}")
    return d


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
        os.write(d.fd, pd.keybytes(k, d.answered))
        try:
            d.pump(0.08)
        except Fail:
            return


# ------------------------------------------------------------------- door

TOP = "f12 " + "up " * 9 + "left left " + "down down down "  # the row of OPEN and the NEWs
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
    row = "f12 " + "up " * 9 + "left left " + "down " * 4 + "enter down enter"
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
        # it ended with unsaved work, and the next one would be offered it
        shutil.rmtree(os.path.join(x.home, ".local/share/duet/rescue"), ignore_errors=True)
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
    only(d.keys(SAVE), f"SAVED old.it - NOT in the file: {MIX}")
    changed(x, was, "old.it")
    gone(alive(d))
    told(d, "old.it", MIX)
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
    d.keys("esc " + EDIT.replace("0 2", "0 3") + " ^s")  # they are its own now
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
IT_CHANS = nl.TOP + "down down right right "
ONE_MORE = IT_CHANS + "sright left left "  # ... and back in the first column, where TOP is TOP
AUTHOR, P_HOP, SET = nl.TOP + "down enter ", nl.TOP + "down down right right right right sright ", "SETTINGS"  # an .it's


def only(d, said):
    """The top row says exactly this."""
    d.see(r"[■▶●] " + re.escape(said) + "$")
    return d


def note(d, *says):
    """The note after a save, and what it says."""
    up(d, "╭── SAVED ")
    for s in says:
        up(d, s)
    if shows(d, "SAVE REPORT"):
        raise Fail("two popups after one save")
    return d


def told(d, file, lost):
    """`SAVED a.swm`: OK is selected. Read, and gone."""
    note(d, f" SAVED {file} ", f"NOT in the file: {lost} ", "SAVE AS DUET keeps all of it.", "OK       SAVE AS DUET")
    return gone(d.keys("enter"), "╭── SAVED ")


def no_note(d):
    d.pump(0.15)
    if shows(d, "╭── SAVED "):
        raise Fail("a note, and there is nothing new to say")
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
        told(d, "a.swm", word)
        up(d.keys("^c"), QUIT)
        only(d.keys("esc ^s"), f"SAVED a.swm - NOT in the file: {word}")
        only(no_note(d).keys(back + " ^s"), "SAVED a.swm")
        x.same(was)
        d.quit()
    return "a send, a fader, PAN, QUALITY"


def kept_all(home):
    x, d, was = tune(home)
    only(d.keys(QUALITY + PAN + SEND + "f10"), f"SAVED a.swm - NOT in the file: {MIX}, PAN, QUALITY")
    d.pump(3.3)  # long enough to read
    only(d, f"SAVED a.swm - NOT in the file: {MIX}, PAN, QUALITY")
    told(d, "a.swm", f"{MIX}, PAN, QUALITY")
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
    only(no_note(d).keys(QUALITY + "^s"), "SAVED b.swm - NOT in the file: QUALITY")
    told(d, "b.swm", "QUALITY")
    nl.open_(d, "a.swm")
    only(d.keys("^s"), "SAVED a.swm")
    d.keys(TOP + "right right right enter enter").see(r"NEW \.SWM")
    d.keys("^s").pump(0.2)
    only(d.keys("bksp " * 8 + "n enter"), "SAVED n.swm")
    return "MODEL, a mute, a solo, an edit, --sid-quality"


def kept_zon(home):
    """A `.zon` around only a module keeps all of it, and a `^S` says no more."""
    x = Box(home)
    nl.put(x.dir, "p", nl.OLD["swm"])
    nl.zon_of(x, "p.zon", "p.swm")
    d = x.duet("p.zon")
    only(d.keys("^s"), "SAVED p.zon + p.swm")
    only(d.keys(SEND + PAN + QUALITY + "^s"), "SAVED p.zon + p.swm")
    up(no_note(d).keys("^c"), QUIT)
    d.keys("esc")
    zon = tree(x.dir)["p.zon"]
    if not all(w in zon for w in (b".chip_send", b".pan = 5", b'.sid_quality = "resample"')):
        raise Fail(f"it is not in the file:\n{zon.decode()}")
    return "a send, PAN, QUALITY"


def kept_out(home):
    """SAVE on the way out: DUET stays to say it, whatever was to follow."""
    for i, (door_, says) in enumerate([("^c", "then QUIT"), ("^n", "then NEW"), ("^o b enter", "then OPEN b.swm")]):
        x, d, was = tune(home, f"x{i}")
        nl.put(x.dir, "b", nl.NEW["swm"])
        up(d.keys(EDIT + " " + SEND + door_), says)
        only(d.keys(SAVE), f"SAVED a.swm - NOT in the file: {MIX}")
        gone(alive(d))
        told(d, "a.swm", MIX)
        if "a.swm" not in d.rows()[1] or tree(x.dir)["a.swm"] == was["a.swm"]:
            raise Fail("the song is gone, or not saved")
        up(d.keys("^c"), QUIT)
        d_keys(d, "y")
        ends(d)
    return "3 doors, and the next quit ends it"


def kept_as(home):
    x, d, was = tune(home)
    only(d.keys(PAN + nl.SAVE_AS + " bksp b enter"), "SAVED b.swm - NOT in the file: PAN")
    told(d, "b.swm", "PAN")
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


def kept_it(home):
    """XXXIV.5d: an .it alone, the same: each thing it has no place for is named,
    and the note comes once."""
    for i, (keys, back, word) in enumerate([
        (SEND, "0", MIX), ("f2 cdown aright sup ", "^z", MIX), (IT_CHANS + "sright sright ", "sleft sleft", "IT CHANNELS"),
        (AUTHOR + "m 6 4 enter ", "enter bksp bksp bksp enter", "AUTHOR"), (P_HOP, "sleft", SET),
        (P_HOP.replace("right right right right", "right right right"), "sleft", SET), (QUALITY, "sleft", SET),
    ]):
        x, d, was = tune(home, f"x{i}", kind="it")
        d.keys("^s").pump(0.2)
        was = tree(x.dir)
        up(d.keys(keys + "^c"), UNSAVED)
        only(d.keys("esc ^s"), f"SAVED a.it - NOT in the file: {word}")
        told(d, "a.it", word)
        only(d.keys("^s"), f"SAVED a.it - NOT in the file: {word}")
        only(no_note(d).keys(back + " ^s"), "SAVED a.it")
        x.same(was)
        d.quit()
    x, d, was = tune(home, "y", kind="it")
    only(d.keys(ONE_MORE + "f2 cdown tab sup ^s"), f"SAVED a.it - NOT in the file: {MIX}, IT CHANNELS")
    told(d, "a.it", f"{MIX}, IT CHANNELS")
    d.quit()
    # all of it, at 80 columns: four words, one of them for CH-HOP, P-HOP and QUALITY
    x, d, was = tune(home, "all", kind="it")
    size(d, 24, 80)
    d.keys(SEND + ONE_MORE + AUTHOR + "m 6 4 enter " + P_HOP + QUALITY + "^s").see(rf"SAVED .*- NOT in the file: {MIX}, IT CHANNELS, AUTHOR, {SET}")
    note(d, " SAVED a.it ", f"NOT in the file: {MIX}, IT CHANNELS, AUTHOR, {SET} ")
    d.quit()
    x, d, was = tune(home, "z", kind="it")  # what it does keep is not named
    only(d.keys(EDIT + " ^s"), "SAVED a.it")
    # a channel more (it is 41 wide), and a note in it: the file opens that wide by itself
    d.keys(ONE_MORE + "f2 " + "cright " * 41 + "z").see(r"IT CHANNELS 42")
    only(no_note(d).keys("^s"), "SAVED a.it")
    only(no_note(d).keys(nl.SAVE_AS + " bksp b enter"), "SAVED b.it")
    x.same(was, ["a.it", "b.it"])
    return "a send, a fader, IT CHANNELS, AUTHOR, the two hops, QUALITY; an edit and SAVE AS stay as they were"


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
    only(no_note(d).keys("f2 ^s"), "SAVED o.zon + o.swm")
    return "PAN, four spellings of one project, one that moves"


def kept_narrow(home):
    """80 columns and a long name: the names give way, not the news."""
    stem = "a-very-long-name-for-a-tune-that-somebody-did-type"
    x, d, _ = tune(home, stem=stem)
    size(d, 24, 80)
    d.see(r"SID-WIZARD|SWM", None, 8.0)
    d.keys(QUALITY + PAN + SEND + "^s").see(rf"SAVED a-very-\S*\.\.\. - NOT in the file: {MIX}, PAN, QUALITY")
    return "80x24"


# ------------------------------------------------------------------- duet

BUTTON = nl.TOP + "up " * 4 + "down " * 4 + "right right right "  # the seat under + CO-PLAY
COPLAY = TOP + "right " * 4 + "enter"
ZON_AS = nl.SAVE_AS  # ... SAVE AS means the project now
KEEPS = ("mixer, FX, PAN, QUALITY", "the notes and instruments", "^S saves both from now on.")
COPY = "is a copy now."


def become(d, stem, ext=".swm", of=None):
    """`SAVED AS DUET`, read; `of` = the file it was copied from."""
    note(d, " SAVED AS DUET ", f"{stem}.zon ", f"{stem}{ext} ", *KEEPS)
    if of:
        up(up(d, f"{stem}{ext} {COPY}"), f"Your {of} stays as it was.")
    elif shows(d, COPY):
        raise Fail("it says copy, and it is the same file")
    return gone(d.keys("enter"), "╭── SAVED ")


def fade(d):
    """Another FADE in EXPORT AUDIO, and a RENDER taken back: the setting stays."""
    up(d.keys("^e down right sright sright down down down enter"), "ESC abort")
    up(d.keys("esc esc"), "ABORTED")
    return gone(d.keys("enter"), "ABORTED")


def field(x, name, key):
    m = re.search(rf'\.{key} = "([^"]*)"', tree(x.dir)[name].decode())
    return m and m.group(1)


def duet_same(home):
    """The tune's own name: nothing to ask, whatever else is called so."""
    x = Box(home)
    nl.put(x.dir, "a", nl.OLD["swm"])
    nl.put(x.dir, "a", nl.NEW["it"])
    nl.chip_file(x, "a.swm", "6581\n")
    was = tree(x.dir)
    d = x.duet("a.swm")
    finds(d.keys(SEND + BUTTON), r"▸ SAVE AS DUET: a \.zon project around this module")
    up(d.keys("enter"), " SAVE AS DUET: name.zon + name.swm ")
    only(d.keys("enter"), "SAVED a.zon + a.swm")
    become(d, "a")
    x.same(was, ["a.zon"])
    finds(finds(d, r"\[ SAVE SWM AS \]"), r"▸ SAVE SWM AS: ")  # the cursor kept its seat
    for k in "^s", "f10", TOP + "down right enter":
        only(d.keys(k), "SAVED a.zon + a.swm")
        no_note(d)
    x.same(was, ["a.zon"])
    if field(x, "a.zon", "name") != "a" or b".it =" in tree(x.dir)["a.zon"]:
        raise Fail("the project names something else")
    return "an .it beside it, a .chip; three later saves say nothing"


def duet_other(home):
    """Another name copies the module; the project's name goes with its file's."""
    x, d, was = tune(home)
    only(d.keys(EDIT + " " + SEND + BUTTON + "enter bksp b enter"), "SAVED b.zon + b.swm")
    become(d, "b", of="a.swm")
    x.same(was, ["b.zon", "b.swm"])
    if tree(x.dir)["b.swm"] == was["a.swm"] or "SONG b.swm" not in d.rows()[1]:
        raise Fail("the edit is not in b.swm, or the header names another file")
    his = tree(x.dir)
    up(d.keys(ZON_AS), " SAVE AS DUET: name.zon + name.swm ")
    only(d.keys("bksp c enter"), "SAVED c.zon + c.swm")
    become(d, "c", of="b.swm")
    x.same(his, ["c.zon", "c.swm"])
    if [field(x, f"{s}.zon", "name") for s in "bc"] != ["b", "c"]:
        raise Fail("the old name stayed")
    # its own name once more is no new project
    up(d.keys(ZON_AS + " enter"), "c.zon EXISTS - ENTER overwrites")
    only(d.keys("enter"), "SAVED c.zon + c.swm")
    no_note(d)
    return "b, c, and c again"


KEEPS_IT = ("mixer, FX, IT CHANNELS", "the notes and instruments", "^S saves both from now on.")


def become_it(d, stem, of=None):
    note(d, " SAVED AS DUET ", f"{stem}.zon ", f"{stem}.it ", *KEEPS_IT)
    if of:
        up(up(d, f"{stem}.it {COPY}"), f"Your {of} stays as it was.")
    elif shows(d, COPY):
        raise Fail("it says copy, and it is the same file")
    if "[DUET]" not in d.rows()[1]:
        raise Fail(f"the badge: {d.rows()[1]}")
    return gone(d.keys("enter"), "╭── SAVED ")


def duet_it_same(home):
    """XXXIV.5d: a lone .it, its own name: the .it is the project's now."""
    x, d, was = tune(home, kind="it")
    finds(d.keys(SEND + ONE_MORE + BUTTON), r"▸ SAVE AS DUET: a \.zon project around this song")
    up(d.keys("enter"), " SAVE AS DUET: name.zon + name.it ")
    only(d.keys("enter"), "SAVED a.zon + a.it")
    become_it(d, "a")
    x.same(was, ["a.zon", "a.it"])
    if shows(d, "[ SAVE AS DUET ]"):
        raise Fail("the button is still there")
    for k in "^s", "f10", TOP + "down right enter":
        only(d.keys(k), "SAVED a.zon + a.it")
        no_note(d)
    his = tree(x.dir)
    d.quit()
    d = x.duet("a.zon")
    finds(d.keys("f2 cdown tab"), r"A DLY\s+10 ")
    only(d.keys("^s"), "SAVED a.zon + a.it")
    # (a save of an opened project writes an empty AUTHOR down: older than this)
    now = {f: b.replace(b'    .author = "",\n', b"") for f, b in tree(x.dir).items()}
    if now != {f: b.replace(b'    .author = "",\n', b"") for f, b in his.items()}:
        raise Fail("opened and saved, it is another project")
    return "the send and the width are back"


def duet_it_other(home):
    x, d, was = tune(home, kind="it")
    only(d.keys(EDIT + " " + SEND + BUTTON + "enter bksp b enter"), "SAVED b.zon + b.it")
    become_it(d, "b", of="a.it")
    x.same(was, ["b.zon", "b.it"])
    if tree(x.dir)["b.it"] == was["a.it"]:
        raise Fail("the edit is not in b.it")
    return "a.it stands, byte for byte"


def duet_it_stranger(home):
    for i, (there, says) in enumerate([
        ([".zon"], "b.zon EXISTS - ENTER overwrites"), ([".it"], "b.it EXISTS - ENTER overwrites"),
        ([".zon", ".it"], "b.zon + .it EXIST - ENTER overwrites"),
    ]):
        x, d, _ = tune(home, f"x{i}", kind="it")
        for ext in there:
            with open(x.path("b" + ext), "w") as f:
                f.write('// about another song\n.{ .version = 11, .name = "other", .it = "o.it" }\n')
        was = tree(x.dir)
        up(d.keys(SEND + BUTTON + "enter bksp b enter"), says)
        x.same(was)
        only(d.keys("enter"), "SAVED b.zon + b.it")
        become_it(d, "b", of="a.it")
        x.same(was, ["b.zon", "b.it"])
        d.quit()
    return "a .zon, an .it, both"


def duet_it_changed(home):
    x, d, _ = tune(home, kind="it")
    by_other(x, "a.it")
    was = tree(x.dir)
    d.keys(SEND + BUTTON + "enter")
    for no in "enter", "esc", "n", "^c":
        up(up(d.keys("enter"), "OVERWRITE a.it?"), SINCE)
        d.keys(no).see(r"NOT SAVED - another name keeps both files")
        gone(alive(d), "OVERWRITE")
        d.see(r"❯ a", None)
        x.same(was)
    up(d.keys("enter"), "OVERWRITE a.it?")
    only(d.keys("y"), "SAVED a.zon + a.it")
    become_it(d, "a")
    quiet(d, "SAVED a.zon + a.it")
    return "4 x no, yes"


def duet_it_road(home):
    """DUST, DUSK and the SYNC MARKER name the button, and then they work; the
    note after a save leads there, too, and stands instead of a quit."""
    x = Box(home)
    nl.put(x.dir, "a", nl.NEW["it"])  # (one that leaves DUSK its columns)
    d = x.duet("a.it")
    syn = nl.TOP + "up " * 9 + "down " * 11
    for go, word in (syn, "DUST"), (syn + "down ", "DUSK"):
        d.keys(go + "sright").see(rf"{word} needs a project: SAVE AS DUET first")
    d.keys("f2 alt+g").see(r"a SYNC MARKER needs a project: SAVE AS DUET on the PROJECT page first")
    up(d.keys(SEND + "^c"), UNSAVED)
    d.keys(SAVE)
    note(alive(d), " SAVED a.it ", f"NOT in the file: {MIX} ").keys("right enter")
    up(d, " SAVE AS DUET: name.zon + name.it ")
    become_it(d.keys("enter"), "a")
    d.keys(syn + "sright").see(r"DUST1 ON")
    d.keys(syn + "down sright").see(r"DUSK1 ON")
    up(d.keys("f2 alt+g"), "SYNC MARKER").keys("esc")
    only(d.keys("^s"), "SAVED a.zon + a.it")
    up(d.keys("^c"), QUIT)
    d_keys(d, "y")
    ends(d)
    # a new one has no file yet
    x = Box(home, "y")
    d = x.duet()
    d.keys("up " + TOP + "right right enter").see(r"NEW IT SONG")
    only(d.keys(BUTTON + "enter enter"), "SAVED untitled.zon + untitled.it")
    become_it(d, "untitled")
    return "three sentences, the note, the way out, NEW IT"


def duet_stranger(home):
    """Another song's files are named first, and none of it stays in them."""
    for i, (there, says) in enumerate([
        ([".zon"], "b.zon EXISTS - ENTER overwrites"), ([".swm"], "b.swm EXISTS - ENTER overwrites"),
        ([".zon", ".swm", ".swm.chip"], "b.zon + .swm + .swm.chip EXIST - ENTER overwrites"),
    ]):
        x, d, _ = tune(home, f"x{i}")
        for ext in there:
            if ext == ".swm":
                nl.put(x.dir, "b", nl.NEW["swm"])
            else:
                with open(x.path("b" + ext), "w") as f:
                    f.write("8580\n" if ext == ".swm.chip" else '// about another song\n.{ .version = 11, .name = "other", .it = "o.it" }\n')
        was = tree(x.dir)
        up(d.keys(SEND + BUTTON + "enter bksp b enter"), says)
        x.same(was)
        only(d.keys("enter"), "SAVED b.zon + b.swm")
        become(d, "b", of="a.swm")
        x.same(was, ["b.zon", "b.swm"])
        if b"other" in tree(x.dir)["b.zon"]:
            raise Fail("the other song's words are still in it")
        d.quit()
    return "a .zon, a .swm, all three"


def duet_changed(home, name, says):
    """The song's own file, and something else has changed it: that is asked in
    front of the dialog, NO is back in it, and nothing was written."""
    x, d, _ = tune(home)
    if name == "a.zon":
        become(d.keys(BUTTON + "enter enter"), "a")
    elif name == "a.swm.chip":
        nl.chip_file(x, "a.swm", "8580\n")
        d.keys(nl.MODEL + "enter").see(r"MOS 6581")
    if name != "a.swm.chip":
        by_other(x, name)
    was = tree(x.dir)
    d.keys(SEND + (ZON_AS if name == "a.zon" else BUTTON + "enter"))
    if name == "a.zon":
        up(d.keys("enter"), "a.zon EXISTS - ENTER overwrites")
    for no in "enter", "esc", "n", "^c":
        up(up(d.keys("enter"), f"OVERWRITE {name}?"), SINCE)
        d.keys(no).see(r"NOT SAVED - another name keeps both files")
        gone(alive(d), "OVERWRITE")
        d.see(r"❯ a", None)
        x.same(was)
        if name == "a.zon":
            d.keys("enter")
    up(d.keys("enter"), f"OVERWRITE {name}?")
    only(d.keys("y"), says)
    note(d, " SAVED AS DUET ").keys("esc") if name != "a.zon" else no_note(d)
    if tree(x.dir)[name] == was[name]:
        raise Fail(f"{name} was not written")
    quiet(d, "SAVED a.zon + a.swm")
    return "4 x no, yes"


def duet_changed_else(home):
    """Changed, and another name taken: nobody's file is at stake."""
    x, d, _ = tune(home)
    by_other(x, "a.swm")
    was = tree(x.dir)
    only(d.keys(BUTTON + "enter bksp b enter"), "SAVED b.zon + b.swm")
    become(d, "b", of="a.swm")
    x.same(was, ["b.zon", "b.swm"])
    return "saved as b"


def duet_new(home, chips):
    """NEW SWM has no file yet; one to four chips, a MODEL and a PAN on each."""
    ext = nl.TUNES[chips - 1][1]
    x = Box(home)
    d = x.duet()
    d.keys(TOP + "right right right enter " + "down " * (chips - 1) + "enter").see(r"NEW " + re.escape(ext.upper()))
    for i in range(chips):
        d.keys(nl.MODEL + "down " * i + ("enter " if i % 2 == 0 else "") + "right " + "sright " * (i + 1))
    up(d.keys(BUTTON + "enter"), f"name.zon + name{ext} ")
    only(d.keys("bksp " * 8 + "n enter"), f"SAVED n.zon + n{ext} + n{ext}.chip")
    become(d, "n", ext)
    models, pans = [nl.A if i % 2 == 0 else nl.B for i in range(chips)], [5 * (i + 1) for i in range(chips)]
    nl.want(nl.shown(x, "n.zon")[0], models, "n.zon")
    nl.want(nl.shown(x, "n" + ext)[0], models, "the module alone")
    if [int(p) for p in re.findall(r"\.pan = (-?\d+)", tree(x.dir)["n.zon"].decode())] != pans:
        raise Fail("another PAN")
    only(d.keys("^s"), f"SAVED n.zon + n{ext}")
    return f"n{ext}, {chips} chip(s)"


def duet_holds(home):
    """Saved and opened again it is the same session, on every page; and it is
    no longer the sound of the bare module."""
    x, d, _ = tune(home, kind="sws")
    # (the mixer back on its first face: that one is the user's, not the song's)
    d.keys(FADER + SEND + "tab tab " + PAN + QUALITY + nl.MODEL + "down enter right sleft")
    become(fade(d).keys(BUTTON + "enter enter"), "a", ".sws")
    was = tree(x.dir)
    e = x.duet("a.zon")
    for page in nl.PAGES:
        for one in d, e:
            one.keys("f8 " + page)
        nl.twins(d, e, page, False)
    only(e.keys("f2 ^s"), "SAVED a.zon + a.sws + a.sws.chip" if "a.sws.chip" not in was else "SAVED a.zon + a.sws")
    if tree(x.dir)["a.zon"] != was["a.zon"]:
        raise Fail("saved again it is another file")
    for w in b".chip_send", b".fader", b".pan = 5", b".pan = -5", b".sid_quality", b".bounce", b".fade = 2":
        if w not in was["a.zon"]:
            raise Fail(f"{w} is not in the project")
    return f"{len(nl.PAGES)} pages, the same file again"


HAND = '''// Written by hand.
// Two lines about it.
.{
    .version = 11,
    .name = "My Tune",
    .author = "somebody",
    .comment = "a note to itself",
    .swm = "p.swm",
    .sids = .{.{ .model = "6581", .pan = -40 }},
    .sid_quality = "fast",
    .chan_hop = 2,
    .pat_hop = 7,
    .bounce = .{ .seconds = 12, .fade = 3, .write = 1, .stems = .{1} },
''' + nl.LOUD


def duet_hand(home):
    """Written by hand: a `^S` loses nothing, and moves no sample."""
    x = Box(home)
    nl.put(x.dir, "p", nl.OLD["swm"])
    with open(x.path("p.zon"), "w") as f:
        f.write(HAND)

    def out(src, *args):
        p = x.path("out" + args[0][2:5] + (".zon" if args[0] == "--resave" else ".wav"))
        subprocess.run([pd.BIN, *args, p, "--seconds", "8", src] if args[0] == "--render" else [pd.BIN, *args, p, src],
                       cwd=x.dir, check=True, capture_output=True)
        data = open(p, "rb").read()
        os.remove(p)
        return data

    said, heard, bare = out("p.zon", "--resave"), out("p.zon", "--render"), out("p.swm", "--render")
    if heard == bare:
        raise Fail("the project sounds like the bare module: the case shows nothing")
    d = x.duet("p.zon")
    only(d.keys("^s"), "SAVED p.zon + p.swm + p.swm.chip")
    no_note(d)
    if out("p.zon", "--render") != heard:
        raise Fail("another sound after the save")
    lines = lambda b: [r for r in b.decode().split("\n") if ".it_channels" not in r]  # noqa: E731
    if lines(tree(x.dir)["p.zon"]) != lines(said):
        raise Fail(f"the save dropped something:\n{tree(x.dir)['p.zon'].decode()}\nand it was\n{said.decode()}")
    if out("p.zon", "--resave") != tree(x.dir)["p.zon"]:
        raise Fail("--resave of it is another file")
    # another file, and the name somebody gave it stays
    only(d.keys(ZON_AS + " bksp q enter"), "SAVED q.zon + q.swm + q.swm.chip")
    become(d, "q", of="p.swm")
    if (field(x, "q.zon", "name"), field(x, "q.zon", "comment")) != ("My Tune", "a note to itself"):
        raise Fail("its name or its comment is gone")
    return "every field, the // lines, the render, --resave, SAVE AS"


def duet_once(home):
    """The other note: once a song, on every road, never for the EXPORT settings alone."""
    roads = {"^s": "a.swm", "f10": "a.swm", TOP + "down right enter": "a.swm", nl.SAVE_AS + " bksp b enter": "b.swm"}
    x, d, _ = tune(home)
    only(fade(d).keys("^s"), "SAVED a.swm")
    no_note(d)
    only(d.keys(SEND + "^s"), f"SAVED a.swm - NOT in the file: {MIX}")
    told(d, "a.swm", f"{MIX}, EXPORT settings")
    for i, (road, file) in enumerate(roads.items()):
        only(d.keys(road), f"SAVED {file} - NOT in the file: {MIX}")
        no_note(d)
    d.quit()
    for i, (road, file) in enumerate(roads.items()):
        x, d, _ = tune(home, f"y{i}")
        nl.put(x.dir, "c", nl.NEW["swm"])
        only(d.keys(SEND + road), f"SAVED {file} - NOT in the file: {MIX}")
        told(d, file, MIX)
        if i == 0:  # another song, and this one again: it has something new to say
            for s in "c.swm", "a.swm":
                nl.open_(d, s)
                only(d.keys(PAN + "^s"), f"SAVED {s} - NOT in the file: PAN")
                told(d, s, "PAN")
        d.quit()
    return "4 roads, once each; after ^O again"


def duet_note(home):
    """Its keys, and SAVE AS DUET in it."""
    x, d, was = tune(home)
    d.keys(SEND + "^s")
    note(d, " SAVED a.swm ")
    screen = body(d)
    for k in "z", "^s", "f2", "tab", "up", "down", "space", "f5":
        d.keys(k)
    if not settle(lambda: body(d) == screen):
        raise Fail("a key reached the page behind the note")
    up(d.keys("^c"), QUIT)
    gone(d.keys("esc"))
    if not settle(lambda: body(d) == screen):
        raise Fail("NO is not back in the note")
    up(d.keys("right enter"), " SAVE AS DUET: name.zon + name.swm ")
    gone(d.keys("esc"), "SAVE AS DUET:", "╭── SAVED ")  # ESC there: the song is as it was
    x.same(was)
    only(d.keys("^s"), f"SAVED a.swm - NOT in the file: {MIX}")
    d.quit()
    x, d, was = tune(home, "y")
    d.keys(SEND + "^s right enter enter")
    become(d, "a")
    up(d.keys("^c"), QUIT)  # it is saved, all of it
    d_keys(d, "y")
    ends(d)
    d = x.duet("a.zon")
    finds(d.keys("f2 cdown tab"), r"A DLY\s+10 ")
    return "nothing reaches the page, ^C and back, the dialog and out, the project"


def duet_out(home):
    """The note stands instead of the quit, and of whatever else was to follow."""
    x, d, was = tune(home)
    up(d.keys(SEND + "^c"), UNSAVED)
    d.keys(SAVE)
    note(alive(d), " SAVED a.swm ").keys("right enter")
    up(d, " SAVE AS DUET: name.zon + name.swm ")
    # ^C over that dialog, with a new edit behind it: SAVE is the song's own
    # save, as over every SAVE AS, and it cannot hold the send
    up(d.keys("esc " + EDIT + " " + BUTTON + "enter"), " SAVE AS DUET: name.zon + name.swm ")
    up(d.keys("^c"), UNSAVED)
    only(d.keys(SAVE), f"SAVED a.swm - NOT in the file: {MIX}")
    no_note(gone(alive(d), "SAVE AS DUET: name"))
    become(d.keys(BUTTON + "enter enter"), "a")
    changed(x, was, "a.zon", "a.swm")
    up(d.keys("^c"), QUIT)
    d_keys(d, "y")
    ends(d)
    # in the project SAVE on the way out goes on: there is nothing to tell
    d = x.duet("a.zon")
    up(d.keys(SEND + "^c"), UNSAVED)
    d_keys(d, SAVE)
    ends(d)
    return "it stays for the note, and quits from the project"


def duet_report(home):
    """A pattern nothing plays: one popup after a save, the report after the next."""
    lost = "f2 " + "c= " * 14 + "home z "
    x, d, _ = tune(home)
    only(d.keys(lost + SEND + "^s"), f"SAVED a.swm - NOT in the file: {MIX}")
    told(d, "a.swm", MIX)
    if shows(d, "SAVE REPORT"):
        raise Fail("the report came behind the note")
    up(d.keys("^s"), "SAVE REPORT - a.swm")
    d.keys("esc " + BUTTON + "enter enter")
    become(d, "a")
    if shows(d, "SAVE REPORT"):
        raise Fail("the report came behind the note")
    up(d.keys("^s"), "SAVE REPORT - a.zon")
    return "both notes first"


def duet_pair(home):
    """+ CO-PLAY in such a project and back: the mixer stays through all of it."""
    x, d, _ = tune(home, stem="p")
    nl.put(x.dir, "s", nl.OLD["it"])
    become(d.keys(SEND + BUTTON + "enter enter"), "p")
    d.keys(COPLAY).see(r"CO-PLAY: pick")
    d.keys("s enter").see(r"CO-PLAY: s\.it added")
    only(d.keys("^s"), "SAVED p.zon + p.it + p.swm")
    pair = tree(x.dir)
    up(d.keys(COPLAY), "DROP p.it?")
    d.keys("y").see(r"DROPPED")
    only(d.keys("^s"), "SAVED p.zon + p.swm")
    no_note(d)
    zon = tree(x.dir)["p.zon"]
    if b".it =" in zon or b".chip_send" not in zon or b".chip_send" not in pair["p.zon"]:
        raise Fail(f"the project after DROP IT:\n{zon.decode()}")
    x.same(pair, ["p.zon"])  # p.it stands, and is nobody's now
    d.quit()
    with open(os.path.join(x.home, "list"), "w") as f:
        f.write(os.path.realpath(x.path("p.zon")) + "\n")
    d = x.duet("--recent-list", os.path.join(x.home, "list"))
    d.keys("space f12 " + "up " * 9 + "down " * 4 + "enter down enter").see(r"OPENED p\.zon")
    finds(d.keys("f2 cdown tab"), r"A DLY\s+10 ")
    d.keys(SEND + "^s").see(r"SAVED p\.zon \+ p\.swm$")
    return "+ CO-PLAY, DROP IT, RECENT"


def duet_swm_as(home):
    """SAVE SWM AS in such a project, as in a co-play."""
    x, d, _ = tune(home, stem="p")
    become(d.keys(BUTTON + "enter enter"), "p")
    up(d.keys(nl.SWM_AS), " SAVE SW MODULE: name.swm ")
    d.keys("bksp q enter").see(r"SAVED q\.swm - project points here now \(save it too\)$")
    no_note(d)
    asks(d, "p.swm", None).keys("y")
    only(d, "SAVED p.zon + p.swm - the module was copied here, q.swm is untouched")
    no_note(d)
    return "q.swm, and the project after it"


def duet_words(home):
    """Where a save keeps PAN and MODEL, before and after."""
    x, d, _ = tune(home)
    d.keys(nl.MODEL + "enter").see(r"SID 1: MOS 6581 - SAVE keeps it in a \.chip file beside the module$")
    up(d, "MODEL: .chip file · PAN: not saved")
    up(d, "SAVE writes the .swm · SAVE AS picks a new file · SAVE AS DUET keeps the mixer, too.")
    become(d.keys(BUTTON + "enter enter"), "a")
    up(d, "MODEL and PAN: in the .zon")
    up(d, "SAVE writes the .zon and the module · the .zon keeps the mixer.")
    d.keys(PAN).see(r"SID 1 pan R +5 - SAVE keeps it in the \.zon$")
    d.keys(nl.MODEL + "enter").see(r"SID 1: MOS 8580 - SAVE keeps it in the \.zon$")
    finds(d.keys(TOP + "down right"), r"▸ SAVE writes the \.zon project and its module *$")
    finds(d.keys("right"), r"▸ SAVE AS: a new \.zon project, its module beside it *$")
    return "the page and the top row"


def duet_narrow(home, stem):
    """80x24, names long and foreign: both notes whole."""
    x, d, _ = tune(home, stem=stem)
    size(d, 24, 80)
    d.see(r"SID-WIZARD|SWM", None, 8.0)
    box = lambda what: (finds(d, rf"╭── {what} ─+╮"), finds(d, r"╰─+ (LT/RT  )?ENTER ──╯"))  # noqa: E731
    d.keys(QUALITY + PAN + SEND + "^s")
    box(r"SAVED \S+\.swm")
    finds(d, rf"│   NOT in the file: {MIX}, PAN, QUALITY +│")
    d.keys("right enter enter")
    box("SAVED AS DUET")
    finds(d, r"│   \S+\.zon +mixer, FX, PAN, QUALITY +│")
    finds(d, r"│   \S+\.swm +the notes and instruments +│")
    d.keys("enter " + ZON_AS + " x enter")
    box("SAVED AS DUET")
    finds(d, r"│   \S+x\.swm is a copy now\. +│")
    finds(d, r"│   Your \S+\.swm stays as it was\. +│")
    return f"{len(stem)} letters"


def duet_fails(home):
    """A save that fails: no note, no project, and the song stays unsaved."""
    x, d, was = tune(home)
    os.chmod(x.path("a.swm"), 0o444)
    d.keys(SEND + BUTTON + "enter enter").see(r"SAVE FAILED: a\.swm: no write permission - nothing changed")
    no_note(d)
    x.same(was)
    finds(d, r"\[ SAVE AS DUET \]")
    up(d.keys("^c"), UNSAVED)
    d.keys("esc")
    os.chmod(x.path("a.swm"), 0o644)
    become(d.keys(BUTTON + "enter enter"), "a")
    return "a read-only module, then both"


# ------------------------------------------------------------------- into

INTO = "You opened this file, and the save would change it."


def foreign(home, name="x"):
    """An .it from another tracker: DUET writes it in other bytes."""
    x = Box(home, name)
    shutil.copyfile(os.path.join(pd.ROOT, "gallery/it/neptunium237_-_stars.it"), x.path("a.it"))
    return x, x.duet("a.it"), tree(x.dir)


def into(home, kind):
    """The opened file would change: asked once, and it opens on ANOTHER NAME."""
    x, d, was = foreign(home) if kind == "foreign" else tune(home, kind=kind)
    ext, both = (".swm", "a.zon + a.swm") if kind == "swm" else (".it", "a.zon + a.it")
    d.keys(EDIT if kind == "swm" else nl.TOP + "down down sright").pump(0.1)
    d.keys(BUTTON + "enter")
    for no in "esc", "right enter", "^c", "y n esc":  # CANCEL: the dialog as it was
        up(up(d.keys("enter"), f"WRITE INTO a{ext}?"), INTO)
        finds(d, r"WRITE INTO IT +ANOTHER NAME +CANCEL")
        d.keys(no).see(r"NOT SAVED")
        gone(alive(d), "WRITE INTO")
        d.see(r"❯ a[ █]*│", None)
        x.same(was)
    up(d.keys("enter"), f"WRITE INTO a{ext}?")
    d.keys("enter").see(r"❯ a-duet[ █]*│", None)
    x.same(was)
    only(d.keys("enter"), f"SAVED a-duet.zon + a-duet{ext}")
    (become if kind == "swm" else become_it)(d, "a-duet", of=f"a{ext}")
    x.same(was, ["a-duet.zon", f"a-duet{ext}"])
    only(d.keys("^s"), f"SAVED a-duet.zon + a-duet{ext}")
    d.quit()
    # ... and WRITE INTO IT: the project's own, and no word about it again
    d = x.duet(f"a{ext}")
    d.keys((EDIT if kind == "swm" else nl.TOP + "down down sright") + " " + BUTTON + "enter enter")
    up(d, f"WRITE INTO a{ext}?")
    only(d.keys("left enter"), f"SAVED {both}")
    (become if kind == "swm" else become_it)(d, "a")
    if tree(x.dir)[f"a{ext}"] == was[f"a{ext}"]:
        raise Fail("the edit is not in the file")
    d.keys(EDIT.replace("0 2", "0 3") + " ^s")
    only(d, f"SAVED {both}")
    if kind == "swm":
        d.keys(ZON_AS + " enter").see(r"a\.zon EXISTS - ENTER overwrites", None)
        only(d.keys("enter"), f"SAVED {both}")
    if shows(d, "WRITE INTO"):
        raise Fail("it asks about its own file")
    return "4 x cancel, another name, into it"


def into_not(home):
    """Nothing of his changes, or he has saved into it already: no question."""
    for i, (kind, ext) in enumerate((("swm", ".swm"), ("it", ".it"))):
        x, d, was = tune(home, f"mix{i}", kind=kind)  # only the mixer
        only(d.keys(SEND + BUTTON + "enter enter"), f"SAVED a.zon + a{ext}")
        x.same(was, ["a.zon"])
        d.quit()
        x, d, was = tune(home, f"own{i}", kind=kind)  # ^S, and then more work
        only(d.keys(EDIT + " ^s"), f"SAVED a{ext}")
        only(d.keys(EDIT.replace("0 2", "0 3") + " " + BUTTON + "enter enter"), f"SAVED a.zon + a{ext}")
        d.quit()
    x, d, was = tune(home, "away", kind="swm")  # nothing there to lose
    os.remove(x.path("a.swm"))
    only(d.keys(EDIT + " " + BUTTON + "enter enter"), "SAVED a.zon + a.swm")
    d.quit()
    x, d, was = tune(home, "new", kind="swm")  # DUET's own from the start
    d.keys(TOP + "right right right enter enter").see(r"NEW \.SWM")
    only(d.keys(EDIT + " " + BUTTON + "enter n enter"), "SAVED n.zon + n.swm")
    x.same(was, ["n.zon", "n.swm"])
    return "the mixer alone, after a ^S, a file that is gone, NEW SWM"


def into_plays(home):
    """`p.zon` plays somebody's tune.swm: SAVE AS DUET as `tune` would change it."""
    x = Box(home)
    nl.put(x.dir, "tune", nl.OLD["swm"])
    nl.zon_of(x, "p.zon", "tune.swm")
    was = tree(x.dir)
    d = x.duet("p.zon")
    d.keys(EDIT + " " + ZON_AS + " bksp t u n e enter")
    up(d, "WRITE INTO tune.swm?")
    d.keys("enter").see(r"❯ tune-duet[ █]*│", None)
    x.same(was)
    d.keys("esc")
    only(d.keys("^s"), "SAVED p.zon + p.swm - the module was copied here, tune.swm is untouched")
    x.same(was, ["p.zon", "p.swm"])
    return "asked, and ^S copies it as before"


def into_other_too(home):
    """Something else has changed the file as well: one question, the older one."""
    x, d, _ = tune(home)
    by_other(x, "a.swm")
    d.keys(EDIT + " " + BUTTON + "enter enter")
    up(up(d, "OVERWRITE a.swm?"), SINCE)
    only(d.keys("y"), "SAVED a.zon + a.swm")
    become(d, "a")
    return "OVERWRITE, and nothing behind it"


# ------------------------------------------------------------------ first

NEWS = {"start": "space ", "new": "space " + TOP + "right enter ", "new it": "space " + TOP + "right right enter "}


def first(home, name):
    """Pattern 00 is in the list, F5 plays it; and nobody has done anything yet."""
    x = Box(home)
    d = x.duet()
    finds(d.keys(NEWS[name] + "f11"), r"^ +00  00  40  0:00 ")
    finds(d, r"^ +01 +--- ")
    up(d.keys("^c"), QUIT)  # and not UNSAVED CHANGES
    gone(d.keys("esc"))
    if x.copies() or re.search(r"\(unsaved session\) \*", d.keys("f12").text()):
        raise Fail(f"nobody touched it, and it counts as unsaved: {x.copies()}")
    d.keys("^n").see(r"NEW SONG")
    if name == "new it":
        d.keys(NEWS[name])
    d.keys("f2 home z f5")
    finds(d, r"ORD 00/02 ROW")
    up(d.keys("f8 ^c"), UNSAVED)  # a note is work
    return "00, ---; clean; F5 plays"


def first_empty(home):
    """An order list without a pattern: F5 and EXPORT say what is wrong."""
    x = Box(home)
    f5, export = r"ORDERLIST EMPTY: F6 plays this pattern - SHIFT\+N on SONG places it$", r"ORDERLIST EMPTY: nothing to export - SHIFT\+N on SONG places a pattern$"
    subprocess.run([pd.BIN, "--resave", x.path("e.it")], check=True, capture_output=True)
    for i, (args, keys) in enumerate((([], "space f11 del"), (["e.it"], "f11"))):
        d = x.duet(*args)
        for go, says in ("f5", f5), ("^e", export), ("f7", f5), (nl.EXPORT.replace("down " * 5 + "right", "down " * 5), export):
            d.keys(keys if go == "f5" else "f8").pump(0.05)
            d.keys(go).see(says)
        d.keys("f11 N").pump(0.1)
        finds(d, r"^ +00  00  40 ")
        up(d.keys("^e"), "EXPORT AUDIO")
        d.quit()
        x.forget()
    if [f for f in tree(x.dir) if f.endswith(".wav")]:
        raise Fail("a WAV of 0:00")
    return "by hand and opened: F5, F7, ^E, the button; SHIFT+N mends it"


def first_save(home):
    """The first evening: notes, F10, a name, and ENTER once more than needed."""
    x = Box(home)
    d = x.duet()
    notes = lambda: finds(finds(d, r" 00 C-4 01"), r" 01 D-4 01")  # noqa: E731
    d.keys("space f2 home z x f10 m y enter enter enter").pump(0.2)
    notes()
    if shows(d, "SAVE REPORT"):
        raise Fail("a report, and pattern 00 is in the list")
    d.quit()
    x.forget()
    # ... on a pattern that no position plays
    x = Box(home, "y")
    d = x.duet()
    d.keys("space f2 c= home z x f10 m y").pump(0.05)
    d.keys("enter")
    report = lambda: up(d, "SAVE REPORT - my.it")  # noqa: E731
    finds(report(), r"\[ DEL: CLEAR ALL \]")
    finds(d, r"DEL DEL clears all  ENTER closes")
    d.keys("repenter repenter").pump(0.1)  # the ENTER that saved, still held
    report()
    gone(d.keys("enter"), "SAVE REPORT")
    notes()
    for close in "enter", "esc":
        d.keys("^s")
        gone(report().keys(close), "SAVE REPORT")
        notes()
    # DEL: twice, and nothing between; one that is held is no second
    d.keys("^s")
    finds(report().keys("del repdel repdel repdel"), r"\[ DEL AGAIN: CLEAR ALL \]")
    finds(d.keys("down"), r"\[ DEL: CLEAR ALL \]")
    d.keys("del").see(r"CLEAR ALL: DEL again empties them \(\^Z takes it back\)")
    d.keys("del").see(r"CLEARED 1 unplaced")
    up(d, "CLEARED 1 - the next save is")
    finds(d.keys("^z"), r"\[ DEL: CLEAR ALL \]")
    gone(d.keys("enter"), "SAVE REPORT")
    notes()
    return "ENTER ENTER ENTER keeps the notes, DEL DEL clears them, ^Z"


def first_title(home):
    """A new song takes the file's name as its title, once, and only then."""
    x = Box(home)
    title = lambda f: open(x.path(f), "rb").read()[4:30].split(b"\0")[0].decode()  # noqa: E731
    name = lambda d: re.sub(r"  .*", "", d.rows()[1].strip())  # noqa: E731
    d = x.duet()
    d.keys("space f2 home z f10 b a s s space l i n e enter").see(r"SAVED bass line\.zon")
    nl.want((name(d), title("bass line.it")), ("SONG bass line", "bass line"), "the first save")
    d.keys(ZON_AS + " bksp 2 enter").see(r"SAVED bass lin2\.zon")
    nl.want((name(d), title("bass lin2.it")), ("SONG bass line", "bass line"), "SAVE AS")
    d.keys("^n").see(r"NEW SONG")  # a title of his own
    d.keys(AUTHOR.replace("down ", "", 1) + "X enter f10 o w n enter").see(r"SAVED own\.zon")
    nl.want(title("own.it"), "untitledX", "his own title")
    d.keys(NEWS["new it"].replace("space ", "") + "f10 a l o n e enter").see(r"SAVED alone\.it")
    nl.want((name(d), title("alone.it")), ("SONG alone", "alone"), "NEW IT")
    d.quit()
    os.mkdir(x.path("no.it"))  # a save that fails gives it no title
    d = x.duet()
    d.keys("space f2 home z f10 n o enter").see(r"no\.it EXISTS - ENTER overwrites", None)
    d.keys("enter").see(r"SAVE FAILED")
    nl.want(name(d), "SONG untitled", "a save that failed")
    return "a project, SAVE AS, a title of his own, NEW IT, a save that fails"


# ------------------------------------------------------------------- pair

def pair(home, one, two):
    """+ CO-PLAY is work no file holds; a DROP of the guest takes that back."""
    x = Box(home)
    nl.put(x.dir, "old", nl.OLD["pair"])
    was = tree(x.dir)
    d = x.duet("old" + one)
    add = lambda: d.keys(COPLAY).see(r"CO-PLAY: pick") and d.keys("o l d enter").see(r"CO-PLAY: old\S+ added")  # noqa: E731

    def drop_it():
        up(d.keys(COPLAY), f"DROP old{two}?")
        d.keys("y").see(r"DROPPED")

    screen = body(d.keys(TOP + "right " * 4))
    add()
    up(up(d.keys("^c"), UNSAVED), "old" + one)
    gone(d.keys("esc"))
    if not settle(x.copies, 8):
        raise Fail("no rescue copy")
    drop_it()
    up(d.keys("^c"), QUIT)
    gone(d.keys("esc"))
    if not settle(lambda: body(d) == screen):
        raise Fail("another page than before the pairing")
    if not settle(lambda: not x.copies(), 8):
        raise Fail("the rescue copy stayed")
    # with work of one's own in it, it stays unsaved
    add()
    d.keys(EDIT)
    drop_it()
    up(d.keys("^c"), UNSAVED)
    gone(d.keys("esc"))
    # an edit taken back is none
    d.quit()
    x.forget()
    d = x.duet("old" + one)
    add()
    d.keys(EDIT + " ^z").see(r"undo ")
    drop_it()
    up(d.keys("^c"), QUIT)
    gone(d.keys("esc"))
    # it dies, and the next start has both halves
    add()
    if not settle(x.copies, 8):
        raise Fail("no rescue copy")
    d.pump(0.3)
    os.kill(d.pid, signal.SIGKILL)
    ends(d, int(signal.SIGKILL))
    d = x.duet()  # (`duet old.swm` is offered nothing: a pair goes by its .it)
    up(d, "OPEN THE COPY")
    d.pump(0.2)
    d.keys("enter").see(r"IS BACK - not saved yet")
    d.see(r"\[CO\]", 1)
    x.same(was)
    return "unsaved, a copy; DROP; an edit; an edit taken back; a kill"


def pair_saved(home):
    """In a project: the width it names is back after a DROP, and what is saved
    as a pair is not taken back."""
    x = Box(home)
    nl.put(x.dir, "p", nl.NEW["it"])
    nl.put(x.dir, "s", nl.OLD["swm"])
    with open(x.path("p.zon"), "w") as f:
        f.write('.{ .version = 11, .name = "p", .it = "p.it", .it_channels = 21 }\n')
    d = x.duet("p.zon")
    only(d.keys("^s"), "SAVED p.zon + p.it")
    was = tree(x.dir)
    if b".it_channels = 21" not in was["p.zon"]:
        raise Fail("the width is not in the file: the case shows nothing")
    d.keys(COPLAY).see(r"CO-PLAY: pick")
    d.keys("s enter").see(r"CO-PLAY: s\.swm added")
    up(d.keys(COPLAY), "DROP s.swm?")
    d.keys("y").see(r"DROPPED")
    up(d.keys("^c"), QUIT)
    d.keys("esc")
    only(d.keys("^s"), "SAVED p.zon + p.it")
    x.same(was)
    d.keys(COPLAY).see(r"CO-PLAY: pick")
    d.keys("s enter").see(r"CO-PLAY: s\.swm added")
    only(d.keys("^s"), "SAVED p.zon + p.it + p.swm - the module was copied here, s.swm is untouched")
    up(d.keys("^c"), QUIT)
    d.keys("esc")
    up(d.keys(COPLAY), "DROP p.swm?")
    d.keys("y").see(r"DROPPED")
    up(d.keys("^c"), UNSAVED)
    return "the same project after a DROP; a saved pair counts"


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
    b.keys(EDIT.replace("0 2", "0 3"))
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
    gone(asks(a, "a.swm").keys("n"), "OVERWRITE")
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
    gone(asks(d, "c.swm").keys("n"), "OVERWRITE")
    nl.open_(d, "b.swm")
    quiet(d, "SAVED b.swm")
    nl.open_(d, "a.swm")  # read again, as the other program left it
    quiet(d, "SAVED a.swm")
    by_other(x, "a.swm")
    gone(asks(d, "a.swm").keys("n"), "OVERWRITE")
    d.keys("^n").see(r"NEW SONG")
    d.keys("^s")
    up(d, "SAVE PROJECT")
    d.keys("bksp " * 8 + "n enter").see(r"SAVED n\.zon \+ n\.it")
    quiet(d, "SAVED n.zon + n.it")
    by_other(x, "n.it")
    gone(asks(d, "n.it").keys("n"), "OVERWRITE")
    d.quit()
    nl.put(x.dir, "s", nl.OLD["it"])  # an .it under another name
    d = x.duet("s.it")
    d.keys(nl.TOP + "down " * 4 + "right right enter").pump(0.2)
    d.keys("bksp t enter").see(r"SAVED t\.it$")
    by_other(x, "s.it")
    quiet(d, "SAVED t.it")
    by_other(x, "t.it")
    gone(asks(d, "t.it").keys("n"), "OVERWRITE")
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
        gone(asks(d, "a" + first).keys("n"), "OVERWRITE")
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
    told(alive(d), "a.swm", MIX)
    up(d.keys("^c"), QUIT)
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
    "ins-ops": "f4 ^p", "song": "f11", "song-ops": "f11 ^p", "project": "f12", "project-name": "f12 " + "up " * 9 + "left left " + "enter X",
    "number": "f12 " + "up " * 9 + "left left " + "down down 7", "mixer": "f2 cdown", "mixer-ops": "f2 cdown ^p", "mixer-fx": "f2 cdown tab",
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
    "words": kept_words, "80x24": kept_narrow, "it": kept_it}.items()}
CASES |= {f"duet {f.__name__[5:].replace('_', ' ')}": (f,) for f in (
    duet_same, duet_other, duet_stranger, duet_changed_else, duet_holds, duet_hand, duet_once, duet_note, duet_out,
    duet_report, duet_pair, duet_swm_as, duet_words, duet_fails,
    duet_it_same, duet_it_other, duet_it_stranger, duet_it_changed, duet_it_road)}
CASES |= {f"duet new {n}": (duet_new, n) for n in (1, 2, 3, 4)}
CASES |= {f"duet into {k}": (into, k) for k in ("foreign", "it", "swm")}
CASES |= {"duet into not": (into_not,), "duet into played": (into_plays,), "duet into other": (into_other_too,)}
CASES |= {f"first {n}": (first, n) for n in NEWS}
CASES |= {"first empty list": (first_empty,), "first save": (first_save,), "first title": (first_title,)}
CASES |= {"pair swm": (pair, ".it", ".swm"), "pair it": (pair, ".swm", ".it"), "pair saved": (pair_saved,)}
CASES |= {
    "duet changed .swm": (duet_changed, "a.swm", "SAVED a.zon + a.swm"),
    "duet changed .chip": (duet_changed, "a.swm.chip", "SAVED a.zon + a.swm + a.swm.chip"),
    "duet changed .zon": (duet_changed, "a.zon", "SAVED a.zon + a.swm"),
    "duet 80x24 long": (duet_narrow, "a-very-long-name-for-a-tune-that-somebody"[:36]),
    "duet 80x24 foreign": (duet_narrow, "\u00fcber-gr\u00f6\u00dfe-\u00e4\u00f6\u00fc"),
}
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
