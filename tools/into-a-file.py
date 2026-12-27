#!/usr/bin/env python3
"""WHAT GOES INTO A FILE (XXXV.5b), through the real keys: the tail of EXPORT
AUDIO, what the window says is not in the WAV, and the columns another tracker
must not play in a project's `.it`.

  python3 tools/into-a-file.py              # every case; exit 0 = all pass
  python3 tools/into-a-file.py --only tail

A WAV is measured, not listened to. Songs are copied to a scratch folder first,
HOME is one too. DUET_BIN drives another build."""
import concurrent.futures as cf
import importlib.util
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import wave

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
spec = importlib.util.spec_from_file_location("first_evening", os.path.join(HERE, "first-evening.py"))
fe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fe)
pd, Desk, Duet, Fail, COR = fe.pd, fe.Desk, fe.Duet, fe.Fail, fe.COR

RENDER = "down down down down enter"  # from FILE, with MIX or the list skipped
CASES = {}


def case(fn):
    CASES[fn.__name__.replace("_", "-")] = fn
    return fn


def wav(path):
    with wave.open(path) as w:
        return w.getnframes(), w.readframes(w.getnframes())


def box(d):
    """The rows of the window that is open."""
    return "\n".join(r for r in d.rows() if "│" in r)


def export(s, name, keys):
    """EXPORT AUDIO, `keys` from FILE on, RENDER; the WAV it wrote."""
    s.d.keys("^e").see("EXPORT AUDIO", None)
    s.d.keys(keys).see("BOUNCED", None, 30)
    s.d.keys("enter")
    new = max((f for f in os.listdir(s.box.dir) if f.endswith(".wav") and f != "kick.wav"),
              key=lambda f: os.path.getmtime(s.box.path(f)))
    if name and new != name:
        raise Fail(f"wrote {new}, not {name}")
    return s.box.path(new)


def rendered(s, *args):
    out = os.path.join(s.box.home, "cli.wav")
    subprocess.run([pd.BIN, "--render", out, *args], cwd=s.box.dir, capture_output=True, check=True)
    return wav(out)


@case
def tail_and_cut(home):
    s = Desk(home, "rack.zon")
    s.keys("f2 aright aright end z")  # a DUST note in the last row
    s.d.keys("^s").see("SAVED", None)
    n, b = wav(export(s, "rack.wav", RENDER))
    cut = wav(export(s, "rack-2.wav", "down right right sleft sleft sleft down down down enter"))
    end, cli = n - 96000, rendered(s, "rack.zon")
    if cut[0] != end or not end <= cli[0] <= end + 4096:
        raise Fail(f"{n} frames with the tail, {cut[0]} without, {cli[0]} from --render")
    if cut[1] != cli[1][: end * 4]:
        raise Fail("CUT is not what --render writes, up to the song's end")
    if b[: end * 4] != cut[1][: end * 4]:
        raise Fail("the song itself changed")
    if b[-4:] != b"\0" * 4 or not any(b[end * 4 : (end + 9600) * 4]):
        raise Fail("no tail, or it does not end in nothing")
    # it stays as it was set, for the next window too
    s.d.keys("^e").see(r"TAIL[ \[]+CUT", None)
    return f"{end} + 96000 frames; CUT is --render's file without its {cli[0] - end} frames of silence"


@case
def a_typed_length(home):
    s = Desk(home, "rack.zon")
    n, _ = wav(export(s, "rack.wav", "down 3 enter up " + RENDER))
    if n != 3 * 48000:
        raise Fail(f"{n} frames")
    s.d.keys("^e down right right").see("a typed LENGTH is the whole file", None)
    was = re.search(r"TAIL[ \[]+(\S+)", box(s.d)).group(1)
    s.d.keys("sright enter").pump(0.2)
    if re.search(r"TAIL[ \[]+(\S+)", box(s.d)).group(1) != was:
        raise Fail("a grey TAIL moved")
    return "3 s are 3 s"


@case
def a_lone_swm(home):
    s = Desk(home, "tune.swm")
    s.d.keys("^e down right right").see("no TAIL", None)
    return "TAIL is grey"


@case
def stems_of_one_length(home):
    s = Desk(home, "rack.zon")
    # WRITE: MIX > STEMS > MIX+STEMS; from there DOWN goes into the list
    export(s, None, "down down down enter enter down down down down down enter")
    dirs = [d for d in os.listdir(s.box.dir) if d.endswith("-stems")]
    got = {f: wav(os.path.join(s.box.dir, dirs[0], f))[0] for f in os.listdir(s.box.path(dirs[0]))}
    got["MIX"] = wav(s.box.path("rack.wav"))[0]
    if len(set(got.values())) != 1 or len(got) < 3:
        raise Fail(str(got))
    return f"{len(got)} files of {got['MIX']} frames"


@case
def the_line(home):
    s = Desk(home, "rack.zon")
    line = r"in the WAV .* not count"

    def says(want):
        s.d.keys("^e").see("EXPORT AUDIO", None)
        m = re.search(line, box(s.d))
        got = m.group(0) if m else ""
        if got != want:
            raise Fail(f"{got!r}, wanted {want!r}")
        s.d.keys("down down down down")  # it stands under every field
        s.d.pump(0.1)
        if want and want not in box(s.d):
            raise Fail("gone on RENDER")
        s.d.keys("esc")

    says("")
    s.keys("f2 aright aright af9", "DUST1 MUTED")
    says("in the WAV a strip's MUTE does not count")
    s.keys("af10", "SOLO")
    says("in the WAV a strip's MUTE and a SOLO do not count")
    s.keys("af9")
    says("in the WAV a SOLO does not count")
    s.keys("af10")
    says("")
    return "nothing, MUTE, both, SOLO, nothing"


def pans(path):
    with open(path, "rb") as f:
        b = f.read(0x80)
    return [ch + 1 for ch, p in enumerate(b[0x40:0x80]) if p & 128]


@case
def silent_elsewhere(home):
    s = Desk(home, "rack.zon")
    s.keys("f2 af9", "MUTED")  # CH01, a mute of his own
    s.d.keys("^s").see("SAVED", None)
    if pans(s.box.path("rack.it")) != [1, *range(41, 65)]:
        raise Fail(str(pans(s.box.path("rack.it"))))
    first = open(s.box.path("rack.it"), "rb").read()
    s.d.quit()
    # opened again: the same song, and a save writes the same file
    d = s.box.duet("rack.zon")
    d.keys("f8").pump(0.3)
    d.keys("^s").see("SAVED", None)
    if open(s.box.path("rack.it"), "rb").read() != first:
        raise Fail("the second save wrote another file")
    d.quit()
    return "CH01, his, and CH41-CH64; twice the same file"


@case
def switched_off_and_on_again(home):
    """XXXV.7: a SID's break and a DUST note, every slot off, a save, an open: as
    long as before, the two columns with notes marked. All on again: the file
    from before."""
    sid = "off > 8580 > 6581 > off (ENTER"
    s = Desk(home, "rack.zon")
    s.keys("f2 aright aright aright right right 0 3 2 0 aleft down z")
    s.d.keys("^s").see("SAVED", None)
    first, whole = open(s.box.path("rack.it"), "rb").read(), rendered(s, "rack.zon")[0]
    s.field(sid).keys("sleft").see("SID 1 OFF")
    s.field("DUST1:").keys("sright").see("DUST1 OFF")
    s.d.keys("right sright").see("DUST2 OFF")
    s.field("DUSK1:").keys("enter").see("DUSK1 OFF")
    s.d.keys("^s").see("SAVED", None)
    if pans(s.box.path("rack.it")) != [49, 53]:
        raise Fail(str(pans(s.box.path("rack.it"))))
    alone, off = rendered(s, "rack.zon"), open(s.box.path("rack.it"), "rb").read()
    if alone[0] != whole:
        raise Fail(f"{whole} frames with the slots, {alone[0]} without")
    if off[0x80:] != first[0x80:]:
        raise Fail("a parked cell changed in the file")
    s.d.quit()
    s.d = s.box.duet("rack.zon")
    s.keys("f8 f8").field(sid).keys("sright").see("SID 1 ON")
    s.field("DUST1:").keys("sleft").see("DUST1 ON")
    s.d.keys("right sleft").see("DUST2 ON")
    s.field("DUSK1:").keys("enter").see("DUSK1 ON")
    s.d.keys("^s").see("SAVED", None)
    if open(s.box.path("rack.it"), "rb").read() != first or rendered(s, "rack.zon")[0] != whole:
        raise Fail("on again, it is another song")
    return f"{whole} frames on, off and on again"


@case
def a_co_play_keeps_its_samples(home):
    for f in "coplay/co-demo.zon", "coplay/co-demo.it", "swm/congabeat.swm":
        os.makedirs(os.path.join(home, os.path.dirname(f)), exist_ok=True)
        shutil.copyfile(os.path.join(COR, f), os.path.join(home, f))
    b, it = os.path.join(home, "coplay"), os.path.join(home, "coplay/co-demo.it")
    was = pans(it)
    d = Duet(os.path.join(home, "h"), "co-demo.zon", per=0.05, cwd=b)
    d.keys("^s").see("SAVED", None)
    if pans(it) != was:
        raise Fail(f"{was} became {pans(it)}")
    return f"muted before and after: {was or 'none'}"


def run(name):
    home = tempfile.mkdtemp(prefix="into-a-file-")
    t0 = time.time()
    try:
        return name, True, CASES[name](home), time.time() - t0
    except Fail as e:
        rows = "\n".join(Duet.live[-1].rows()) if Duet.live and "-v" in sys.argv else ""
        return name, False, f"{e}\n{rows}", time.time() - t0
    finally:
        for d in list(Duet.live):
            d.quit()
        shutil.rmtree(home, ignore_errors=True)


def main(argv):
    if "-h" in argv or "--help" in argv:
        print(__doc__)
        return 0
    only = argv[argv.index("--only") + 1] if "--only" in argv else ""
    names = [n for n in CASES if only in n]
    bad = 0
    with cf.ProcessPoolExecutor(4) as pool:
        for name, ok, note, took in pool.map(run, names):
            bad += not ok
            print(f"{'ok  ' if ok else 'FAIL'} {name:28} {took:5.1f} s  {note}", flush=True)
    print(f"{len(names) - bad} of {len(names)} pass")
    return bad != 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
