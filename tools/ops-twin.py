#!/usr/bin/env python3
"""A ROW OF ^P IS ITS KEY (XXXIV.2b). On SONG, SWM SONG, MIXER and MIXER FX
each row of the list prints the key it stands for. This opens the list at every
place, picks each row in one live DUET, presses the printed key in another, and
asks three things: did the row do anything, do both screens read the same, and
do both saved files hold the same bytes?

  python3 tools/ops-twin.py              # every place, under a minute; exit 0 = all pass
  python3 tools/ops-twin.py --only mixer -v

PLAY FROM HERE is listed and not pressed: it plays on the speakers. DUET_BIN
drives another build. Songs are copied to a scratch folder first."""
import concurrent.futures as cf
import importlib.util
import os
import re
import shutil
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

pd.KEYS["asbksp"] = pd.E + "[127;4u"
KEY = {"ENTER": "enter", "SHIFT+ENTER": "senter", "INS": "ins", "DEL": "del",
       "ALT+INS": "ains", "ALT+D": "alt+d", "^M ALT+F9": "af9", "^D": "^d"}
SWM, ZON = "tests/corpus/swm/60minuteman.swm", "tests/corpus/coplay/co3-demo.zon"

# place: (song, the keys that put the cursor there from a fresh start)
PLACES = {
    "swm-phrase": (SWM, "f11 down"),
    "swm-top": (SWM, "f11"),
    "swm-end": (SWM, "f11 end"),
    "swm-transpose": (SWM, "f11 down t sright"),
    "swm-volume": (SWM, "f11 down v"),
    "swm-separator": (SWM, "f11 right down +"),
    "swm-below-end": (SWM, "f11 right down del del del end"),
    "swm-subtune": (SWM, "f11 up"),
    "swm-tempo": (SWM, "f11 up right right"),
    "swm-pane": (SWM, "f11 right right right 6 down 3 up"),
    "song-order": (ZON, "f11 down"),
    "song-skip": (ZON, "f11 down +"),
    "song-end": (ZON, "f11 end"),
    "song-channel": (ZON, "f11 right down"),
    "song-chip": (ZON, "f11 right end"),
    "mixer-vol": (ZON, "f2 cdown"),
    "mixer-pan": (ZON, "f2 cdown down sright"),
    "mixer-eq": (ZON, "f2 cdown down down down down down sup"),
    "mixer-master": (ZON, "f2 cdown aright aright right"),
    "mixer-comp": (ZON, "f2 cdown aright aright right right down sup"),
    "mixer-chip": (ZON, "f2 cdown aright sup"),
    "fx-send": (ZON, "f2 cdown tab sup"),
    "fx-return": (ZON, "f2 cdown tab tab down sright"),
    "fx-meter": (ZON, "f2 cdown tab tab"),
    "fx-unit": (ZON, "f2 cdown tab tab right down sright"),
}


def listed(d):
    """The open list: its title and its rows, (name, key)."""
    rows = d.rows()
    top = next((i for i, r in enumerate(rows) if re.search(r"[┌╭┏╔].*[┐╮┓╗]", r)), None)
    if top is None:
        return None, []
    left = re.search(r"[┌╭┏╔]", rows[top]).start()
    if not any(r[left:left + 1] in tuple("└╰┗╚") for r in rows[top + 1:]):
        return None, []  # the rest of it is still on its way
    right = max(m.start() for m in re.finditer(r"[┐╮┓╗]", rows[top]))
    title = re.sub(r"[─━═]", "", rows[top][left + 1:right]).strip()
    out = []
    for r in rows[top + 1:]:
        cell = r[left + 1:right]
        if not cell.strip():
            break
        m = re.match(r"\s*(\S.*?)(?:\s{3,}(\S.*?))?\s*[│┃║█░▒▓]?\s*$", cell)
        out.append((m.group(1), m.group(2) or ""))
    return title, out


def opens(d, title, rows, wait=0.8):
    """^P, and the very list we came for. Else it is closed again."""
    d.keys("^p")
    if settle(lambda: listed(d) == (title, rows), wait):
        return True
    if wait > 1:
        raise Fail(f"another list than the first time: {listed(d)}, it says '{said(d)}'\n" + body(d))
    d.keys("esc")
    return False


def body(d):
    """The screen under the header line that carries the CPU figure."""
    for _ in range(20):  # the big name of the page is no part of it, and goes by itself
        if not any("┏" in r or "┛" in r for r in d.rows()):  # the first corner and the last
            break
        d.pump(0.1)
    # (the half blocks are the pixel layer under the text: it glows, so it moves)
    return "\n".join(re.sub(r"[▀▄█▌▐]", " ", r).rstrip() for r in d.rows()[2:])


def settle(ask, timeout=2.0):
    """Pump until `ask()` holds: a slow machine is slow and not red."""
    end = time.time() + timeout
    while not (held := ask()) and time.time() < end:
        Duet.live[0].pump(0.05)
    return held


def differ(a, b):
    """The first row the two screens do not share."""
    for i, (x, y) in enumerate(zip(body(a).split("\n"), body(b).split("\n")), 2):
        if x != y:
            return f"\n       row {i}: {x}\n       row {i}: {y}"
    return ""


def said(d):
    return re.sub(r"^.*[■▶●] |KITTY.*", "", d.rows()[0]).strip()


def one(name):
    song, go = PLACES[name]
    home = tempfile.mkdtemp(prefix="duet-ops-")
    notes, back, t0 = [], 0, time.time()
    # a .zon saves its song into the .it beside it: a song is ALL its files
    folder, base = os.path.split(os.path.join(pd.ROOT, song))
    files = [f for f in os.listdir(folder) if os.path.splitext(f)[0] == os.path.splitext(base)[0]]
    for side in "ab":
        os.mkdir(os.path.join(home, side))

    def start():
        for d in list(Duet.live):
            d.quit()
        # they ended with unsaved work, and the next ones would be offered it
        shutil.rmtree(os.path.join(home, ".local/share/duet/rescue"), ignore_errors=True)
        for side in "ab":  # the row before this one saved its files
            for f in files:
                shutil.copyfile(os.path.join(folder, f), os.path.join(home, side, f))
        pair = [Duet(home, os.path.join(home, side, base), per=0.05) for side in "ab"]
        for d in pair:
            d.keys("f8 " + go)
        return pair

    def saved(d, side):
        d.keys("^s").see(r"(?i)sav|wrote|written")
        d.pump(0.15)
        return {f: open(os.path.join(home, side, f), "rb").read() for f in files}

    try:
        a, b = start()
        a.keys("^p")
        settle(lambda: listed(a)[1])
        title, rows = listed(a)
        if not rows:
            raise Fail(f"no list: {said(a)}")
        a.keys("esc")
        was = body(b)
        for i, (label, key) in enumerate(rows):
            if label == "PLAY FROM HERE":
                continue
            # as it was? The cursor is a colour, and the list's title names its row
            if settle(lambda: body(a) == body(b) == was, 0.8) and opens(a, title, rows):
                back += 1
            else:
                a, b = start()
                if not settle(lambda: body(a) == body(b)):
                    raise Fail(f"{label}: the two sessions differ before the key{differ(a, b)}")
                was = body(b)
                opens(a, title, rows, 4.0)
            a.keys("down " * i + "enter")
            b.keys(KEY.get(key, key))
            settle(lambda: body(a) != was and body(b) != was)
            if not settle(lambda: body(a) == body(b)):
                raise Fail(f"{label} ({key}): the row and the key show two screens{differ(a, b)}")
            if not settle(lambda: said(a) == said(b)):
                raise Fail(f"{label} ({key}): '{said(a)}' and '{said(b)}'")
            if body(a) == was and not re.search("MUTED|SOLO", said(a)):
                raise Fail(f"{label} ({key}): nothing changed; it said '{said(a)}'")
            if saved(a, "a") != saved(b, "b"):
                raise Fail(f"{label} ({key}): two different files")
            notes.append(label)
            for d in (a, b):
                d.keys("^z")
        return name, True, f"[{title}] {len(notes)} rows, {max(back - 1, 0)} taken back by ^Z", rows, time.time() - t0
    except Fail as e:
        return name, False, str(e), [], time.time() - t0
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
    names = [n for n in PLACES if only in n]
    bad = 0
    with cf.ProcessPoolExecutor(jobs) as pool:
        for name, ok, note, rows, took in pool.map(one, names):
            bad += not ok
            print(f"{'ok  ' if ok else 'FAIL'} {name:15} {took:5.1f} s  {note}", flush=True)
            if "-v" in argv:
                for label, key in rows:
                    print(f"       {label:28} {key}")
    print(f"{len(names) - bad} of {len(names)} pass")
    return bad != 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
