#!/usr/bin/env python3
"""THE INSTRUMENT MATRIX — can every session still take an instrument?

s69 found the same defect for the third time: a capacity guard that had
gone stale against the SLOT LAW, so LOAD and IMPORT refused every `.swi`
into a `.swm` with "bank full (36 of 36)" over a bank holding one. It
hid for many sessions because the DUET pool road was never wrong — the
identical gesture worked in [DUET] and refused in [SWM] and [CO] — and
nothing in `zig build test` could see it, because these roads live in
main.zig behind a KEYPRESS.

So this is a keypress battery. For every session shape DUET can be in,
it opens the real dialogs with the real keys and reads the real receipt
back off the screen:

    python3 tools/ins-matrix.py      every case (57)
    tools/ins-matrix.py --only swm   just the rows whose name matches
    tools/ins-matrix.py --jobs 1     serially, when a failure needs watching
    tools/ins-matrix.py -v           print the status line of every case

WHAT EACH CASE PROVES. A gesture that lands prints a receipt naming the
slot it landed in (`-> W16`, `P02 IMPORTED …`); a bank or pool that
wrongly believes itself full prints a refusal instead. So every positive
case asserts BOTH: the receipt's shape, and that no refusal is anywhere
on screen. The s69 bug fails ~14 of these.

THE DIALOG ROWS are the other half. What a mode will not take, it
declines by NOT OFFERING IT (s46's narrowing): [IT]'s instrument dialog
lists `.wav` and no `.swi` at all. Those rows pin the narrowing itself,
which is why there is no "and it refused" case — nothing gets far
enough to refuse.

ISOLATION. Every case runs with $HOME pointed at a fresh empty
directory: ~/.config/duet/config.zon is where the file dialog's
last-used folder lives and where picking a file WRITES one, so a battery
that skipped this would be neither repeatable (it would open wherever
you last browsed) nor polite (it would edit that memory). The files a
case picks are copied into a scratch directory that is the tracker's
CWD, which is where the dialog opens when nothing is remembered.

NOT COVERED, deliberately: the co-play pairing verb (+ CO-PLAY), the
per-slot [LOAD] destination (covered by the receipt naming the cursor's
own slot in tests/... — see s69's notes), and SAVE. This battery is
about one question: can an instrument still get IN.
"""
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import wave
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ptydrive  # noqa: E402

ROOT = ptydrive.ROOT
CORPUS = os.path.join(ROOT, "tests", "corpus")

# ---------------------------------------------------------------- fixtures

# The four things a case can PICK. All but the .wav come straight out of
# the tracked corpus — the .wav is generated, because no corpus .wav is
# tracked and a battery may not depend on somebody's scratch files.
PICKS = {
    "bass-drum.swi": os.path.join(CORPUS, "sid-wizard", "bass-drum.swi"),
    "chord-demo.swm": os.path.join(CORPUS, "swm", "chord-demo.swm"),
    "clear-sky.swm": os.path.join(CORPUS, "swm", "clear-sky.swm"),
    "autovib.it": os.path.join(CORPUS, "inst", "autovib.it"),
    # s107 THE PATCH IMPORT's pair — BOTH halves travel together,
    # because the .zon resolves its sibling .it relative to itself
    # (that .it is where K02 IMPWAVE's wavetable lives)
    "patches.zon": os.path.join(CORPUS, "import", "patches.zon"),
    "patches.it": os.path.join(CORPUS, "import", "patches.it"),
}


def build_pickdir(tmp):
    d = os.path.join(tmp, "pick")
    os.makedirs(d, exist_ok=True)
    for name, src in PICKS.items():
        if not os.path.exists(src):
            sys.exit(f"ins-matrix: missing corpus fixture {src}")
        shutil.copyfile(src, os.path.join(d, name))
    # a 0.14 s sine blip at IT's own C-5 rate: small, mono, loopless
    w = wave.open(os.path.join(d, "kick.wav"), "wb")
    w.setnchannels(1)
    w.setsampwidth(2)
    w.setframerate(8363)
    w.writeframes(b"".join(
        struct.pack("<h", int(12000 * (1 - i / 1200) *
                              __import__("math").sin(i * 0.15)))
        for i in range(1200)))
    w.close()
    return d


# ---------------------------------------------------------------- sessions

# THE SEVEN SHAPES a session can have when you ask it for an instrument,
# and the keys that get there. `pre` ends with the rack on screen.
#
# A launch that names no file plays the SPLASH, and the first keypress is
# spent dismissing it (main.zig: "splash: any other key dismisses it").
# Every bare recipe therefore opens with keys that are harmless whether
# or not one is eaten: a run of `up` both eats the splash and homes the
# cockpit's form cursor at row 0, so the `down`/`right` walk that follows
# starts from a known widget either way.
HOME_FORM = ["up"] * 6                      # -> the form's row 0, col 0
TO_NEW_ROW = ["down"] * 3                   # -> row 3: OPEN NEW NEW-IT …

SESSIONS = [
    # name        args                                        pre keys
    dict(name="new-swm", mode="SWM",
         args=["--page", "newsw"],
         # the format picker is handled ahead of the splash gate, so its
         # ENTER lands; `up` then eats the splash and `f4` opens the rack
         pre=["enter", "up", "f4"]),
    dict(name="load-swm", mode="SWM",
         args=[os.path.join(CORPUS, "swm", "congabeat.swm"), "--page", "ins"],
         pre=[]),
    dict(name="new-it", mode="IT",
         args=["--page", "proj"],
         pre=HOME_FORM + TO_NEW_ROW + ["right", "right", "enter", "f4"]),
    dict(name="load-it", mode="IT",
         args=[os.path.join(CORPUS, "inst", "autovib.it"), "--page", "ins"],
         pre=[]),
    dict(name="new-duet", mode="DUET",
         args=["--page", "proj"],
         pre=["up", "f4"]),
    dict(name="load-duet", mode="DUET",
         args=[os.path.join(CORPUS, "hybrid", "hybrid-demo.zon"), "--page", "ins"],
         pre=[]),
    dict(name="coplay", mode="CO",
         args=[os.path.join(CORPUS, "coplay", "co-demo.zon"), "--page", "ins"],
         pre=[]),
    # s107 — THE SYNTH-ARMED DUET: the only shape whose rack HAS the
    # D##/K## sections, and therefore the only one a patch may be
    # imported into (m64's ruling: no instance, no import). No other
    # corpus .zon arms both families, so the fixture carries its own
    # target session; `synth` is what tells the tables that this shape
    # is offered a .zon and can land a patch.
    dict(name="synth-duet", mode="DUET", synth=True,
         args=[os.path.join(CORPUS, "import", "target.zon"), "--page", "ins"],
         pre=[]),
]

# WHAT EACH MODE'S TWO DIALOGS OFFER (s46's narrowing, and the only
# reason a mode never has to refuse a kind it has no home for).
OFFERS = {
    "SWM":  dict(ins=".swi", imp=".swm .sws .swt .swq"),
    "IT":   dict(ins=".wav", imp=".it"),
    "DUET": dict(ins=".swi .wav", imp=".swm .sws .swt .swq .it"),
    "CO":   dict(ins=".swi .wav", imp=".swm .sws .swt .swq .it"),
}

# s107: a `.zon` joins the IMPORT dialog's list ONLY where a patch can
# actually land — a DUET session with a DUST/DUSK slot armed. Every
# other row above pins its ABSENCE, which is the whole of s46's
# narrowing: what a session cannot take, it declines by not offering.
ZON_EXT = " .zon"

# WHERE A KIND LANDS, per mode. None = this mode is not offered the kind
# at all, and the dialog row above is what pins that.
#   swi -> the module's own W## bank, else the session's S## pool
#   wav -> the IT song's P## samples
LANDS = {
    "swi": {"SWM": "W", "CO": "W", "DUET": "S", "IT": None},
    "wav": {"SWM": None, "CO": "P", "DUET": "P", "IT": "P"},
}

# ^F4 is `open_instrument` — global, so it needs no cursor. IMPORT... and
# IMPORT ALL... are rows of the list's `^P` (XXXIV.2; the buttons under the
# list are gone): the filter's first match is under the cursor, so typing
# `import` stands on IMPORT... and `all` on IMPORT ALL....
G_LOAD_SWI = ["cf4", "bass-drum", "enter"]
G_LOAD_WAV = ["cf4", "kick", "enter"]
IMPORT = ["^p", "import", "enter"]
G_IMP_SWM = IMPORT + ["chord", "enter", "enter"]
G_IMP_IT = IMPORT + ["autovib", "enter", "enter"]

# XXXIV.5d THE NUMBER IN HAND. In a song whose cells name I## a look at the
# P## list, or a sample that comes in, changes nothing: a note typed after it
# (B-4, which neither song has) gets the I## from before. A .wav brings an I##
# of its own, and that one is in hand (XXXV.3). The SOUNDS switch and its seed
# put the I## in hand that plays the sample from before.
INS_SONG = os.path.join(CORPUS, "inst", "notemap-split.it")
SMP_SONG = os.path.join(CORPUS, "dusk", "acid-demo.it")
TYPE = ["f2", "end", "cright", "m"]
HAND = [
    ("look", INS_SONG, ["f4", "f4", "down"], "01"),
    ("import-it", INS_SONG, ["f4"] + G_IMP_IT + ["esc"], "01"),
    ("load-wav", INS_SONG, ["f4"] + G_LOAD_WAV, "02"),
    ("duplicate", INS_SONG, ["f4", "f4", "^d", "enter", "esc"], "01"),
    ("step", INS_SONG, ["f4", "f4", "down", "f2", "'"], "02"),  # ' steps the I##, not the P##
    ("sounds", SMP_SONG, ["f4", "down", "down", "f12"] + ["up"] * 9 + ["right", "enter", "enter"], "03"),
]

REFUSAL = re.compile(r"REFUSED|bank full|pool full|no more|holds an instrument")


def cases():
    """Every row of the matrix, as (name, keys, checks)."""
    out = []
    for s in SESSIONS:
        m = s["mode"]
        off = OFFERS[m]

        def add(tag, keys, want, forbid_refusal=True):
            out.append(dict(name=f"{s['name']}/{tag}", sess=s,
                            keys=s["pre"] + keys, want=want,
                            refusal=forbid_refusal))

        # the two dialogs say what this session will take
        imp = off["imp"] + (ZON_EXT if s.get("synth") else "")
        add("dialog-ins", ["cf4"],
            re.compile(r"OPEN: INSTRUMENT \(" + re.escape(off["ins"]) + r"\)"),
            forbid_refusal=False)
        add("dialog-import", IMPORT,
            re.compile(r"OPEN: IMPORT FROM \(" + re.escape(imp) + r"\)"),
            forbid_refusal=False)

        # ... and then the gestures that mode actually has a home for
        if LANDS["swi"][m]:
            add("load-swi", G_LOAD_SWI,
                re.compile(r"OPENED bass-drum\.swi -> " + LANDS["swi"][m] + r"[0-9A-F]{2}"))
            # the NAME is the half that pins the second s69 defect: the
            # bare "W02 IMPORTED - this tune's own bank" is
            # swiAddInstrument's own receipt, which stands whether or
            # not the import's outer one was built. Only the outer one
            # names the instrument and carries the chord clause — and it
            # was dead for as long as the guards were, because it asked
            # whether an ARRAY HAD GROWN. chord-demo.swm's W01 arps a
            # chord, so the clause is on this line too.
            add("import-swm", G_IMP_SWM,
                re.compile(LANDS["swi"][m] + r"[0-9A-F]{2} IMPORTED saw-solo"))
        # XXXIV.2 IMPORT ALL, where it is easiest to judge: an empty bank
        # takes the whole tune on its own numbers
        if s["name"] == "new-swm":
            add("import-all", ["^p", "all", "enter", "clear-sky", "enter"],
                re.compile(r"IMPORTED 17 - every number kept"))
        if LANDS["wav"][m]:
            add("load-wav", G_LOAD_WAV,
                re.compile(r"IMPORTED kick\.wav -> P[0-9A-F]{2}"))
            add("import-it", G_IMP_IT,
                re.compile(r"P[0-9A-F]{2} IMPORTED wobbletone"))

        # s107 THE PATCH IMPORT — a .zon read for its D##/K## banks,
        # in the ONE shape that has somewhere to put one. The filter
        # is "patches.z" and not "patches": the fixture's sibling .it
        # is in the same folder and is itself a legal import source.
        # The K row is the loaded one — its receipt proves the
        # WAVETABLE travelled into a P## slot beside the patch.
        if s.get("synth"):
            add("import-zon-d",
                IMPORT + ["patches.z", "enter", "enter"],
                re.compile(r"D[0-9A-F]{2} IMPORTED IMPBASS"))
            add("import-zon-k",
                IMPORT + ["patches.z", "enter", "down", "down", "enter"],
                re.compile(r"K[0-9A-F]{2} IMPORTED IMPWAVE"
                           r" \+ wavetable -> P[0-9A-F]{2}"))

        # M39 THE BLOCK BOUNCE — the newest road that ADDRESSES a slot:
        # ^B on the pattern page auto-marks the cursor's side, renders
        # it, and [WRITE P##] commits into a sample slot through the
        # device-stopped cycle. Same charter, same two assertions. The
        # `f8` after ^b buys the auto-render a key's beat; the walk is
        # NAME -> MIXER -> FMT -> SLOT -> [WRITE WAV] -> [WRITE P##].
        # EIGHT beats since s129: the default build is Debug, and a
        # Debug render of a hybrid/synth block takes ~1 s of wall time
        # where ReleaseFast took 40 ms — one beat left the walk landing
        # on a popup still rendering, and `[WRITE P##]` on a running
        # bounce does nothing (the four synth/SID shapes failed, the
        # two pure-PCM ones passed).
        if LANDS["wav"][m]:
            add("bounce-p", ["f2", "^b"] + ["f8"] * 8 + ["down", "down", "down",
                             "down", "right", "enter"],
                re.compile(r"P[0-9A-F]{2} <- BOUNCE"))
        else:
            # an SWM-only session has no IT transport to clock a block:
            # the road must refuse with a sentence, never half-open
            add("bounce-refuse", ["f2", "^b"],
                re.compile(r"BOUNCE: no IT clock"))
    for tag, song, keys, num in HAND:
        out.append(dict(name=f"hand/{tag}", sess=dict(args=[song]), keys=keys + TYPE,
                        want=re.compile(r"B-4 " + num + r"(?s:.*) I" + num + r" ---"), refusal=True))
    return out


# ---------------------------------------------------------------- running

def run_case(c, pickdir, tmp, per):
    home = tempfile.mkdtemp(prefix="home-", dir=tmp)  # fresh config per case
    # THE THROWAWAY LEAD (s53 — internal_docs/HISTORY.md): ptydrive's settle races the
    # audio device, so the FIRST key can be dropped — and on a bare
    # launch the splash eats one besides. `f8` is stop, which a stopped
    # tracker answers by staying stopped, so it costs nothing whether it
    # arrives or not. Without it these scripts would answer differently
    # on two runs, which is worse than failing.
    data = ptydrive.run(c["sess"]["args"], ["f8"] + c["keys"], per=per,
                        cwd=pickdir, env={"HOME": home})
    lines = ptydrive.screen(data)
    flat = "\n".join(lines)
    status = lines[0] if lines else ""
    ok = bool(c["want"].search(flat))
    why = ""
    if not ok:
        why = f"wanted /{c['want'].pattern}/"
    elif c["refusal"]:
        hit = REFUSAL.search(flat)
        if hit:
            ok, why = False, f"refusal on screen: {hit.group(0)!r}"
    return ok, why, status.strip()


def main(argv):
    only = None
    jobs = 4
    per = 0.30
    verbose = False
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--only":
            only = argv[i + 1]
            i += 1
        elif a == "--jobs":
            jobs = int(argv[i + 1])
            i += 1
        elif a == "--per":
            per = float(argv[i + 1])
            i += 1
        elif a in ("-v", "--verbose"):
            verbose = True
        else:
            sys.exit(f"ins-matrix: unknown option {a}")
        i += 1

    if not os.path.exists(ptydrive.BIN):
        sys.exit(f"ins-matrix: no {ptydrive.BIN} — run `zig build` first")
    # a battery that drives a STALE binary proves nothing about the tree
    # you are standing in (GOTCHAS: the s38 chord-save mystery)
    newest = max((os.path.getmtime(os.path.join(r, f))
                  for r, _, fs in os.walk(os.path.join(ROOT, "src"))
                  for f in fs if f.endswith(".zig")), default=0)
    if newest > os.path.getmtime(ptydrive.BIN):
        print(f"ins-matrix: WARNING — {ptydrive.BIN} is older than src/*.zig; "
              "run `zig build` (or point DUET_BIN at a fresh --prefix build)", file=sys.stderr)

    # A SESSION FILE THAT IS NOT THERE reads as a crash, not a typo: the
    # tracker exits at boot and ptydrive's first key hits a dead pty with
    # `OSError: [Errno 5]` (GOTCHAS, s36/s69). Say it plainly instead.
    for s in SESSIONS:
        for a in s["args"]:
            if os.sep in a and not os.path.exists(a):
                sys.exit(f"ins-matrix: {s['name']} wants a corpus file that "
                         f"is not here: {a}")

    rows = [c for c in cases() if only is None or only in c["name"]]
    if not rows:
        sys.exit(f"ins-matrix: --only {only!r} matched nothing")

    tmp = tempfile.mkdtemp(prefix="ins-matrix-")
    try:
        pickdir = build_pickdir(tmp)
        print(f"THE INSTRUMENT MATRIX — {len(rows)} cases, {jobs} at a time")
        print(f"  picks in {pickdir}, one fresh $HOME per case\n")
        with ThreadPoolExecutor(max_workers=jobs) as ex:
            results = list(ex.map(
                lambda c: run_case(c, pickdir, tmp, per), rows))
        bad = 0
        for c, (ok, why, status) in zip(rows, results):
            mark = "  ok  " if ok else "  FAIL"
            print(f"{mark}  {c['name']:<26}{'' if ok else '  ' + why}")
            if not ok:
                bad += 1
                print(f"          screen said: {status[:110]}")
            elif verbose:
                print(f"          {status[:110]}")
        print()
        if bad:
            print(f"{bad} of {len(rows)} FAILED")
        else:
            print(f"all {len(rows)} pass — every session can still take an "
                  "instrument")
        return 1 if bad else 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
