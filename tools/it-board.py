#!/usr/bin/env python3
"""THE STANDING BOARD (s151, XXV/D8): every real IT module we have, whole
song, on three axes at once.

    python3 tools/it-board.py                 # the whole pool, resumable
    python3 tools/it-board.py --only blue     # just the files whose path matches
    python3 tools/it-board.py --force FILE    # re-measure rows already on the board
    python3 tools/it-board.py --jobs 4        # this many modules at once (default:
                                              #   half the cores, at most 8)
    python3 tools/it-board.py --check         # THE BOARD PIN (s163): every row
                                              #   against tools/it-board-pins.tsv —
                                              #   DRIFT up or down, a moved bad
                                              #   count, a missing row; read-only,
                                              #   refuses a board older than the binary
    python3 tools/it-board.py --pins          # the pin table with today's numbers,
                                              #   to redirect over the .tsv on purpose

WHY A FOURTH TOOL. `tools/it-audition.sh` detects, `tools/it-locate.sh`
classifies and `tools/it-worst.sh` says WHERE — but all three render a
30 s head or one file at a time, and all three are MONO. The ranking the
correction pass picks its next target from (the old `local/LEADS.md`,
retired at s163, and CORRECTIONS F69's worst-window board) was measured BEFORE twelve engine
fixes landed, over 30 s of each file, on an axis that cannot see a pan
defect at all (F44) and never once checked a render's LENGTH. This tool
is the standing answer to "where does the engine stand on real music
TODAY": the whole song, every file we have, three axes in one row.

THE THREE AXES, one row per file:

  MONO   the worst 30 s window and its timestamp, over the WHOLE song,
         from `tools/swm_compare.py --worst-window -w 30` — the same
         scorer and the same window as `tools/it-worst.sh`, so a row
         here is directly comparable with F69's board wherever F69's
         board was sound (see THE ORACLE'S TWO TRAPS).
  STEREO the L/R BALANCE difference (median / p90 / max, in dB) from
         `tools/wav_lr.py ab`. The window COUNT is chosen as
         round(duration/30) so a stereo window is ~30 s like the mono
         one — NOT wav_lr's default of 60 windows, which would mean a
         different length on every file. This axis has never been run
         over a pool; two of the pass's nine defects (IT surround, the
         default pan) lived where the mono lens cannot see them.
         **STRIKE THE `~` ROWS BEFORE READING IT**: `ins:rand_pan` is
         re-rolled by the oracle on every render and it moves THE
         BALANCE DIRECTLY, so on this axis the mark is not a wobbling
         last digit — it is the whole measurement (s151, F99: it takes
         out the two loudest IT-stamped reads).
  LENGTH ours against the oracle's, in seconds, both measured off the
         rendered wavs. A render whose LENGTH disagrees is not playing
         the file — the severest thing a board can say — and until now
         only the 140 conformance files were checked for it.
  WITNESS (s158, THE SECOND WITNESS) Schism Tracker's render of the same
         song, made by tools/schism-render.sh at 48 kHz, scored against
         the ORACLE with the same worst-window scorer: `witness` is its
         worst window. Schism plays Impulse Tracker's law with no
         tracker-stamp branch, as DUET does, so at every window where
         OURS is bad the witness says which kind of bad it is — the
         `3-way` cell: OURS (the witness agrees with the oracle there,
         so the defect is ours, on two players), STAMP (the witness
         disagrees with the oracle in the same windows we do — the
         oracle is playing another law, the ModPlug/OpenMPT stamp
         branches that SETTLED rules we do not follow), or MIXED. On the
         five IT-stamped leads under 0.90 the two players agree to
         +0.993 or better over every window (s158), so those residuals
         are ours; on `st3_eht` (ModPlug) and `infinite tunnel` (OpenMPT
         1.17) the witness fails exactly our windows, which is the s147
         and s155 rulings measured instead of argued.

NOTHING HERE IS A SECOND IMPLEMENTATION (CORRECTIONS F58's law: one
instrument per axis, never a clone). The correlation is swm_compare's,
the balance is wav_lr's, the stochastic mark is `stochastic()` below (it
was leads-table's until s163, when that table went), the
duration is openmpt123's. This file renders, calls them, and tabulates.

THE ORACLE'S TWO TRAPS, both of which silently compare a song against
something that is not it, and both of which the boards before this one
walked into (s151, D8):

  THE CAP. `duet --render` stops at `--seconds`, whose default is 600, so
  a whole-song lens MUST pass one of its own: 12 of the 171 real modules
  under local/ run longer than 10:00, which is 36 minutes of audio that
  had never been compared at all. Ours is rendered with the oracle's own
  duration + CAP_MARGIN, which the song's own end reaches first. A row
  that still hits the cap is marked CAP, because a render outrunning the
  oracle by more than the margin is exactly the length disagreement this
  board exists to name.

  THE SUBSONG. `openmpt123` defaults to `--subsong -1` and CONCATENATES
  every hidden subsong where a tracker plays the first, so its render and
  its `--info` duration are both of a longer piece of music (s148,
  XXVI.b: that is what the `test-notes1c` LEN-DIFF turned out to be).
  8 of the 178 modules here carry more than one — `codename silver` has
  ten, 15:49 of them against our 1:41 — and `swm_compare` then truncates
  to the shorter of the two, so the tail of such a row was scoring our
  song against a different one. The oracle renders `--subsong 0`, the way
  `tools/it-conform.py` has since s148; on a single-subsong file it is
  byte-identical (measured).

A STOCHASTIC ROW IS MARKED `~`: its file carries RV (random volume) or
RP (random panning) and openmpt re-rolls those on every render (F15), so
the last digit of such a row is not a measurement. Reused from
`tools/leads-table.py`.

RESUMABLE AND CHEAP ON DISK. The board itself is the state: a file
already carrying a row is skipped unless `--force`, rows are printed as
they are produced and `local/BOARD.md` is rewritten after every one, so
an interrupted run leaves a board and a re-run finishes it. All three
wavs and the .it copy are deleted the moment the row is scored — a
13-minute song is 153 MB per side, and a sweep that keeps them needs
50 GB (s149's ENOSPC). And since s158 every render first asks the disk:
under DISK_FLOOR_GB free the job waits, and if the space does not come
back the row is marked DISK rather than filling the volume (m64's ask:
"in previous runs we rendered all files and the disk got full").

PARALLEL SINCE s158. openmpt123 writes its wav beside the module it is
given, which is why the board was serial; now each job has its own
directory under $IT_BOARD_DIR and `--jobs` modules render at once (the
scorers are pure Python and CPU-bound, so half the cores is the
default). The board is still written by ONE thread, after every row.

DUET-NATIVE MODULES ARE NOT COMPARED (s158, m64's rule). An `.it` that
is DUET's own — a `.zon` beside it, or a cell carrying one of the two
send-effect bytes past Z ($1B/$1E, `src/it/format.zig`'s DUET_SEND_FX)
that only DUET's mixer reads — cannot be judged by another player: the
sends would be silent there and the render is not the song. Such a file
is listed under its section as EXCLUDED, never scored. The three sets
below hold none today; the rule is here so that stays true.

THE BOARD PIN (s163, m64: "when a file now is 0.95 and we implement a
fix, it could go up to 0.97 without us noticing"). Until s163 this board
had no pin: local/ is git-ignored, so BOARD.md was never versioned, and a
move in a real module's score was seen only when a sitting kept a copy of
the previous board and diffed it. Now tools/it-board-pins.tsv (COMMITTED,
numbers only — the songs stay where their licences keep them) holds every
row's worst window, its position, its bad count and the witness's number,
keyed by the module's FILE NAME so a file moved between local/'s folders
keeps its pin. `--check` reads the board and prints DRIFT-UP / DRIFT-DOWN
(more than 0.03 off the pin, 0.10 on a `~` row, the conformance board's
own tolerances), BAD-MOVED, NEW and MISSING, and exits non-zero on any but
NEW; the witness's cell is information, never a verdict. A rise is
re-pinned on purpose (`--pins > tools/it-board-pins.tsv`, the reason in the
commit); a fall is a finding. AND THE BOARD KNOWS ITS BINARY: the header
carries the mtime of the duet that measured it; a FULL run on a newer
binary re-measures every row (the it-conform rule, "ours re-renders when
the binary is newer"), a partial run re-measures only what it was asked
for and leaves the stamp alone, and `--check` / `--pins` REFUSE a board
that is older than the binary or was never stamped.

Needs a built ./zig-out/bin/duet ($DUET_BIN overrides), openmpt123
(brew) and, for the WITNESS axis, Schism Tracker (the app in
/Applications, or $SCHISM) — without it the two cells read `-`.
Scratch lands in $IT_BOARD_DIR (default /tmp/it-board) — its own
directory, because these renders are full length and it-locate's are
30 s under the same names.
"""
import argparse
import concurrent.futures
import importlib.util
import math
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import wave

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORK = os.environ.get("IT_BOARD_DIR", "/tmp/it-board")
BIN = os.environ.get("DUET_BIN", os.path.join(ROOT, "zig-out", "bin", "duet"))
BOARD = os.path.join(ROOT, "local", "BOARD.md")

MONO_WIN = 30      # seconds per mono window — it-worst.sh's own default
STEREO_WIN = 30    # seconds per stereo window, via a window COUNT
CAP_MARGIN = 5.0   # seconds of --seconds headroom over the oracle's duration
BAR = 0.90         # the class bar, it-locate's and it-worst's
AGREE = 0.95       # the witness AGREES with the oracle at a window from here up
SCHISM_SH = os.path.join(ROOT, "tools", "schism-render.sh")
DISK_FLOOR_GB = 8.0    # no render starts under this much free space
DISK_WAIT_S = 600      # ... and a job waits this long for it to come back
DUET_SEND_FX = (0x1B, 0x1E)   # src/it/format.zig's DUET_SEND_FX — DUET's own bytes

# THE LENGTH TOLERANCE, and why it is not tools/it-conform.py's.
# That board uses max(0.15 s, 3 % of the oracle) over files of a few
# seconds; 3 % of a 13-minute module is 24 s, which would hide exactly
# the disagreement this axis is for. Ours is ABSOLUTE, and the pool says
# it is the right shape: of the 178 modules, 164 agree to within
# **0.100 s** with a median of 0.050 s and the oracle running past us in
# EVERY ONE of them (164 of 164 — a tail, not a rate), while the other
# 14 miss by 1.6 to 112 seconds. There is nothing in between, so the
# tolerance only has to clear the tail. Every row prints its real
# difference whatever the flag says, so nothing hides behind the number.
LEN_TOL = 0.25

# What the whole pool costs: 178 files, 940 minutes of audio. 29 minutes
# of wall clock serial at s151 (ReleaseFast; a Debug binary renders the
# same samples, only slower); at s158 the witness added a third render
# and two more correlations per file, and `--jobs` (per-job directories,
# so openmpt123's beside-the-module wav cannot collide) took the whole
# pool to the number below on m64's machine at 4 jobs (10.9 min, s158).
SWEEP_MINUTES = 11

# (title noun, directory, what the set is). The COUNT in a title is
# formatted from the files on disk, never written down — a hand-written
# "THE 71 LEADS" is the stale pin D4 spent a session sweeping up.
SECTIONS = [
    ("LEADS", "local/_leads",
     "The modules DUET plays measurably wrong, kept as bug reports"),
    ("TALK SONGS", "local",
     "m64's talk pile — auditioned over their first 30 s at s145 and "
     "never scored over their whole duration by anything"),
    ("GALLERY MODULES", "gallery/it",
     "The IT modules the web player ships, scored once at s137"),
]


def stochastic(files):
    """The files whose OWN BYTES make the reference render irreproducible
    (leads-table's, moved here at s163 when that table went).

    RV (random volume) and RP (random panning) are re-rolled by openmpt
    on EVERY render — measured at s147 T3/F15: `1_channel_moog.it` still
    differs run to run with `--dither 0` because instrument 3 carries
    RP 12, and zeroing every RV/RP byte in a copy makes it byte-identical
    twice over. So a row whose file carries either is a row whose score
    moves a little each time nobody touched anything: it is marked `~`
    and judged with the wider tolerance."""
    itf = it_features()
    out = set()
    for f in files:
        try:
            t = itf.tokens_of(itf.scan(f))
        except Exception:               # noqa: BLE001 - unreadable = not marked
            continue
        if "ins:rand_vol" in t or "ins:rand_pan" in t:
            out.add(f)
    return out


def it_files(d):
    out = []
    for dirpath, dirnames, names in os.walk(os.path.join(ROOT, d)):
        dirnames[:] = [n for n in dirnames if not n.startswith("_")]
        for n in names:
            if n.lower().endswith(".it"):
                out.append(os.path.relpath(os.path.join(dirpath, n), ROOT))
    return sorted(out)


def it_features():
    """tools/it-features.py, loaded by path (a hyphen in the name)."""
    spec = importlib.util.spec_from_file_location(
        "it_features", os.path.join(ROOT, "tools", "it-features.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def duet_native(path):
    """Why this `.it` is DUET's own and cannot be judged by another
    player — a reason string, or None. Two tells: a `.zon` beside it
    (the container that holds its mixer, patches and sends), or a cell
    whose effect byte is one of DUET's two send bytes past Z, which the
    IT loader of any other tracker masks or drops (fx.zig's law: `& 0x1f`
    keeps them, and only DUET's mixer reads them). One file on this
    machine trips the byte test without being ours: the conformance
    corpus's `allvalues.it`, a LOADER PROBE with every field at its
    extreme — the board never scores that corpus, so it never meets it."""
    full = os.path.join(ROOT, path)
    if os.path.exists(full[:-3] + ".zon"):
        return ".zon beside it"
    try:
        import struct
        d = open(full, "rb").read()
        if d[:4] != b"IMPM":
            return None
        ordnum, insnum, smpnum, patnum = struct.unpack_from("<HHHH", d, 0x20)
        base = 0xC0 + ordnum + 4 * insnum + 4 * smpnum
        pat_off = struct.unpack_from("<%dI" % patnum, d, base) if patnum else ()
        feat = it_features()
        for off in pat_off:
            if off == 0:
                continue
            try:
                _, cells = feat.unpack_pattern(d, off)
            except Exception:           # noqa: BLE001 - a lying parapointer
                continue
            for cell in cells:
                if cell[4] in DUET_SEND_FX:
                    return "carries a DUET send effect ($%02X)" % cell[4]
    except Exception:                   # noqa: BLE001 - unreadable = not ours
        return None
    return None


# Filled by pool(): section title -> [(file, reason)] for the excluded.
EXCLUDED = {}


def pool():
    """[(section, [files])] — the three sets, in the board's order,
    DUET-native modules taken out (and remembered in EXCLUDED).

    THE LEADS and THE TALK SONGS are both under local/ and are DISJOINT
    by construction: local/_leads/ is a `_` folder, which the player's
    list and this walk both leave out (local/README.md)."""
    out = []
    for sec, d in ((SECTIONS[0], "local/_leads"), (SECTIONS[1], "local"),
                   (SECTIONS[2], "gallery/it")):
        files, gone = [], []
        for f in it_files(d):          # `_leads` pruned by the walk
            why = duet_native(f)
            (gone if why else files).append((f, why) if why else f)
        EXCLUDED[sec[0]] = gone
        out.append((sec, files))
    return out


def run(cmd, **kw):
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, **kw)


def info(path):
    """`openmpt123 --info` -> (duration in seconds, TRACKER STRING).

    The stamp is openmpt's OWN answer, verbatim, and it is not cosmetic:
    openmpt BRANCHES ITS REPLAY on it, and both branches this pass has
    found are PAN laws — two panbrellos (F45: ModPlug mode reads a
    64-entry table at `pos >> 2`, at roughly twice the depth and from a
    different phase) and three default-pan laws (F57). DUET plays
    Impulse Tracker's law always and never branches, which is m64's
    ruling (SETTLED, DUET PLAYS IMPULSE TRACKER'S LAW), so on a
    foreign-stamped file a STEREO residual may be the oracle playing a
    different law rather than a defect of ours — `winterstar` (ModPlug)
    is the measured case: XXV.i's default-pan fix moved it AWAY from the
    oracle, p90 0.42 -> 0.66 dB, and that was accepted with the number in
    view. The stamp is READ, never derived: `cwtv`/`cmwt` do not decide
    it (F70 — openmpt's real detection reads more than those two fields)
    and this file must not try to improve on openmpt's answer, because
    the only thing that matters here is which law THE ORACLE played."""
    p = run(["openmpt123", "--info", path])
    m = re.search(r"^Duration *\.*: *(\d+):(\d+(?:\.\d+)?)", p.stdout, re.M)
    t = re.search(r"^Tracker *\.*: *(.+?)\s*$", p.stdout, re.M)
    if not m:
        return None, ""
    return int(m.group(1)) * 60 + float(m.group(2)), (t.group(1) if t else "")


def family(tracker):
    """The coarse family, for counting. `other` keeps its own string in
    the row beside it, so nothing is lost to the bucket."""
    for key, fam in (("Impulse Tracker", "IT"), ("ModPlug", "ModPlug"),
                     ("OpenMPT", "OpenMPT"), ("Schism", "Schism")):
        if key in tracker:
            return fam
    return "other"


def wav_seconds(path):
    with wave.open(path) as w:
        return w.getnframes() / float(w.getframerate())


def mmss(secs):
    return f"{int(secs) // 60}:{int(secs) % 60:02d}"


def mono(ours, ref):
    """swm_compare's --worst-window --table, read whole: the summary
    (`worst at live dead bad`, what --brief prints) PLUS every window's
    own score, which the WITNESS axis needs window by window."""
    p = run([sys.executable, "tools/swm_compare.py", ours, ref,
             "--worst-window", "-w", str(MONO_WIN), "--table"])
    rows = {}
    for line in p.stdout.splitlines():
        m = re.match(r"\s*\d+:\d+\s+([\d.]+) s\s+([+-]\d\.\d+)", line)
        if m:
            rows[float(m.group(1))] = float(m.group(2))
    m = re.search(r"worst ([+-]\d\.\d+) at \d+:\d+\s+\(([\d.]+)-[\d.]+ s\)"
                  r"\s+\.\s+live (\d+) dead (\d+) windows.*?under0\.9 (\d+)", p.stdout)
    if not m:
        if "no window carries sound" in p.stdout:
            return (0.0, 0.0, 0, 0, 0, rows)
        raise RuntimeError("worst-window: " + (p.stdout + p.stderr).strip()[:120])
    return (float(m.group(1)), float(m.group(2)), int(m.group(3)),
            int(m.group(4)), int(m.group(5)), rows)


def three_way(bad_at, sch_ref, ours_sch):
    """The 3-way cell from the windows where OURS is bad against the
    oracle: OURS when the witness agrees with the oracle at every one
    of them (>= AGREE), STAMP when it disagrees at every one (< BAR —
    the oracle plays another law there), MIXED otherwise, and blank
    when nothing is bad."""
    if not bad_at:
        return ""
    agree = [sch_ref.get(t, float("nan")) >= AGREE for t in bad_at]
    differ = [sch_ref.get(t, float("nan")) < BAR for t in bad_at]
    if all(agree):
        return "OURS"
    if all(differ):
        return "STAMP"
    return "MIXED"


_disk_lock = threading.Lock()


def wait_for_disk(where):
    """Block until DISK_FLOOR_GB is free under `where`, up to DISK_WAIT_S;
    -> the free GB, or None when it never came back."""
    t0 = time.time()
    while True:
        free = shutil.disk_usage(where).free / 2**30
        if free >= DISK_FLOOR_GB:
            return free
        if time.time() - t0 > DISK_WAIT_S:
            return None
        time.sleep(5)


def schism_ok():
    return os.path.exists(SCHISM_SH) and (
        os.environ.get("SCHISM") or
        os.path.exists("/Applications/Schism Tracker.app/Contents/MacOS/schismtracker")
        or shutil.which("schismtracker"))


def stereo(ours, ref, windows):
    """wav_lr's ab mode: median / p90 / max of the |balance difference|."""
    p = run([sys.executable, "tools/wav_lr.py", "ab", ours, ref, str(windows)])
    m = re.search(r"median *([\d.]+) dB *p90 *([\d.]+) dB *max *([\d.]+) dB",
                  p.stdout)
    if not m:
        return None
    return tuple(float(m.group(i)) for i in (1, 2, 3))


def score(path, jobdir=None):
    """One file -> a row dict, or a row carrying `fail`. Deletes every
    byte it rendered before it returns. `jobdir` is this job's own
    scratch directory (openmpt123 writes beside the module it is given)."""
    work = jobdir or WORK
    os.makedirs(work, exist_ok=True)
    row = {"file": path}
    name = path.replace("/", "_").replace(" ", "_")[:-3]
    ours = os.path.join(work, name + "-ours.wav")
    itc = os.path.join(work, name + ".it")
    ref = itc + ".wav"
    sch = os.path.join(work, name + "-schism.wav")
    try:
        dur, tracker = info(path)
        row["tracker"], row["family"] = tracker, family(tracker)
        if dur is None:
            row["fail"] = "INFO-FAIL (openmpt123 --info gives no duration)"
            return row
        row["dur"] = dur
        cap = int(math.ceil(dur + CAP_MARGIN))
        free = wait_for_disk(work)
        if free is None:
            row["fail"] = (f"DISK (under {DISK_FLOOR_GB:.0f} GB free for "
                           f"{DISK_WAIT_S // 60} min - nothing rendered)")
            return row
        p = run([BIN, "--render", ours, "--seconds", str(cap), path])
        if p.returncode != 0 or not os.path.exists(ours):
            row["fail"] = "LOAD-FAIL " + (p.stdout + p.stderr).strip()[:80]
            return row
        shutil.copyfile(path, itc)
        # --dither 0: the oracle dithers by default and is then not
        # reproducible (s147, F14).  --subsong 0: openmpt123 defaults to
        # `--subsong -1` and CONCATENATES every hidden subsong, where a
        # tracker plays the first (s148, XXVI.b — that is what the
        # `test-notes1c` LEN-DIFF was, and 8 of the 178 real modules here
        # carry more than one subsong: `codename silver` has ten, so the
        # oracle plays 15:49 against our 1:41 of the same song).  It is
        # byte-identical on a single-subsong file, measured both here and
        # at XXVI.b.
        p = run(["openmpt123", "--render", "--no-float", "--dither", "0",
                 "--subsong", "0", "--samplerate", "48000", "--channels",
                 "2", "--force", itc])
        if not os.path.exists(ref):
            row["fail"] = "ORACLE-FAIL " + (p.stdout + p.stderr).strip()[:80]
            return row
        row["ours_s"] = wav_seconds(ours)
        row["ref_s"] = wav_seconds(ref)
        row["cap"] = row["ours_s"] >= cap - 0.05
        row["worst"], row["at"], row["live"], row["dead"], row["bad"], win = \
            mono(ours, ref)
        row["windows"] = max(1, int(round(row["ref_s"] / STEREO_WIN)))
        row["bal"] = stereo(ours, ref, row["windows"])
        # THE WITNESS: Schism's render against the ORACLE, and the
        # 3-way verdict over the windows where ours is bad.
        row["sch"], row["w3"] = None, ""
        if schism_ok():
            p = run(["sh", SCHISM_SH, sch, path])
            if p.returncode == 0 and os.path.exists(sch):
                sch_worst, _, _, _, _, sch_win = mono(sch, ref)
                row["sch"] = sch_worst
                bad_at = sorted(t for t, c in win.items() if c < BAR)
                row["w3"] = three_way(bad_at, sch_win, None)
            else:
                row["w3"] = "SCHISM-FAIL"
    except Exception as e:                      # noqa: BLE001 - a row, not a crash
        row["fail"] = f"{type(e).__name__}: {e}"[:100]
    finally:
        for f in (ours, itc, ref, sch):
            if os.path.exists(f):
                os.remove(f)
    return row


# ---------------------------------------------------------------- the board

HEAD = """# local/BOARD.md — the standing board, whole song, three axes

**GENERATED by `python3 tools/it-board.py`** — every `.it` module on this
machine that is real music, scored over its WHOLE duration against
`openmpt123`. Edit the tool, not this file. `local/` is git-ignored, so
this board is local like the songs it scores.

**MEASURED WITH** `zig-out/bin/duet` built {built} (stamp {stamp}). A full
run on a newer binary re-measures every row; `--check` and `--pins` refuse a
board older than the binary. The pin is `tools/it-board-pins.tsv` (s163).

**THE LENS, and how it differs from the old `local/LEADS.md`** (retired s163).
That table was the first 30 s of each lead with a per-quarter best-fit lag
search — a DETECTOR, built to say whether a file is worth opening. This one is the
whole song in fixed {mono} s windows at lag 0, which is the same window
and the same scorer as `tools/it-worst.sh` (CORRECTIONS F69's board), plus
two axes that ranking never had:

- **MONO** — `worst` is the lowest-scoring {mono} s window of the song and
  `at` is when it starts; `live` counts the windows that carried sound in
  at least one render, `bad` the ones under {bar:.2f}. A window where
  exactly ONE side is silent scores **-1.000** (F51).
- **STEREO** — the L/R balance difference in dB (median / p90 / max) over
  round(duration/{stereo}) windows, so a stereo window is ~{stereo} s like the
  mono one. **A mono correlation cannot see a pan defect at all** (F44:
  the panbrello pin scores +0.999 with the feature and +0.999 without),
  and this axis has never before been run over a pool.
- **LENGTH** — `ours` and `ref` are the two rendered wavs' own lengths in
  seconds. A disagreement over **{tol}s** is flagged `LEN`: a render whose
  length disagrees is not playing the file. The two sides do not end on
  the same sample even when they agree — the oracle runs ~0.06 s past us
  on a typical row — which is why the tolerance is not 0.

- **STAMP** — `openmpt123 --info`'s own `Tracker:` string and its coarse
  family. **READ IT BEFORE BELIEVING A RESIDUAL, especially a stereo
  one.** openmpt branches its replay on that stamp and both branches
  found so far are PAN laws — two panbrellos (F45) and three default-pan
  laws (F57) — while DUET plays Impulse Tracker's law always and never
  branches (m64's ruling, SETTLED). So on a ModPlug- or OpenMPT-written
  file a difference may be the ORACLE playing another law, not a defect
  of ours: `winterstar` (ModPlug) moved AWAY from the oracle when the
  default pan was fixed, p90 0.42 → 0.66 dB, and that was accepted. The
  stamp is openmpt's answer verbatim — `cwtv`/`cmwt` do not decide it
  (F70).

**`~` IS A STOCHASTIC ROW**: the file carries RV or RP and `openmpt123`
re-rolls them on every render (F15), so the row's last digit is not a
measurement. **On the STEREO columns a `~` is worse than that** — random
panning moves the balance directly, so strike those rows from that axis
rather than reading them small.

**BOTH SIDES PLAY THE WHOLE OF THE SAME SONG, which took two fixes**
(s151, D8): ours is rendered with `--seconds` past the oracle's duration,
because `--render` otherwise stops at 10:00, and the oracle is rendered
`--subsong 0`, because `openmpt123` otherwise concatenates every hidden
subsong. A board taken before those two compared a truncated render
against a longer piece of music and said nothing about it.

- **WITNESS / 3-WAY** (s158, THE SECOND WITNESS) — Schism Tracker's
  render of the same song (`tools/schism-render.sh`, 48 kHz, never
  resampled) scored against the ORACLE with the same worst-window
  scorer: `witness` is its worst window. Schism plays Impulse Tracker's
  law with no tracker-stamp branch, as DUET does, so at every window
  where OURS is under {bar:.2f} the `3-way` cell says which kind of bad
  it is: **OURS** — the witness agrees with the oracle there ({agree:.2f} or
  better), so the defect is ours on two players; **STAMP** — the witness
  disagrees with the oracle in the same windows we do, so the oracle is
  playing another law (the stamp branches SETTLED rules we do not
  follow); **MIXED** — some of each. Blank when nothing is bad, `-` when
  Schism is not installed.

**DUET-native modules are not on this board** (s158, m64's rule): an `.it`
with a `.zon` beside it, or carrying DUET's send bytes past Z, cannot be
judged by another player. Each section lists what it excluded.

**RE-MEASURE** (~{cost} minutes for the whole pool at the default job
count; each job renders in its own directory, and no render starts under
{floor:.0f} GB free):

```sh
python3 tools/it-board.py              # resumable: a row already here is kept
python3 tools/it-board.py --force      # re-measure everything
python3 tools/it-board.py --jobs 4     # this many modules at once
```
"""

COLS = ("| file | ~ | worst | at | live | bad | witness | 3-way | bal med | p90 | max "
        "| ours | ref | len | stamp | tracker |\n"
        "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|\n")

# The row as CELLS, so a board can be re-rendered from itself. `cell`
# renders, `parse` reads back, and the two are each other's inverse —
# which is what makes a cached row survive a change to the table.
FIELDS = ("st", "worst", "at", "live", "bad", "sch", "w3", "med", "p90", "mx",
          "ours", "ref", "len", "family", "tracker")
# The table before s158 had no witness columns; a row of that shape is
# still read back, with the two new cells blank — a `--force` fills them.
FIELDS_S151 = ("st", "worst", "at", "live", "bad", "med", "p90", "mx",
               "ours", "ref", "len", "family", "tracker")

# The stochastic set, computed once in main() and read by the renderer.
STOCH = set()


def fmt_row(r, stoch):
    """One row dict -> one markdown line. A dict that came off the board
    and a dict that was just measured render identically."""
    if "fail" in r:
        return (f"| `{r['file']}` |  | **{r['fail']}** |"
                + " |" * (len(FIELDS) - 2) + "\n")
    if "worst" not in r:            # a row read back off the board
        raise KeyError(r["file"])
    bold = "**" if r["worst"] < BAR else ""
    cells = dict(r)
    cells["st"] = "~" if r["file"] in stoch else r.get("st", "")
    cells["worst"] = f"{bold}{r['worst']:+.3f}{bold}"
    for k in ("med", "p90", "mx", "ours", "ref"):
        cells[k] = f"{r[k]:.2f}"
    sch = r.get("sch")
    cells["sch"] = (f"{sch:+.3f}" if isinstance(sch, float) and not math.isnan(sch)
                    else (sch if isinstance(sch, str) else ""))
    cells["w3"] = r.get("w3", "") or ""
    return ("| `%s` | " % r["file"]
            + " | ".join(str(cells.get(k, "")) for k in FIELDS) + " |\n")


def measured(r):
    """A scored row dict -> the dict the table renders and parses."""
    if "fail" in r:
        return r
    b = r["bal"] or (float("nan"),) * 3
    flags = []
    if abs(r["ours_s"] - r["ref_s"]) > LEN_TOL:
        flags.append("**LEN**")
    if r.get("cap"):
        flags.append("CAP")
    sch = r.get("sch")
    if sch is None:
        sch = "-" if not schism_ok() else ""
    return {"file": r["file"], "worst": r["worst"], "at": mmss(r["at"]),
            "live": r["live"], "bad": r["bad"],
            "sch": sch, "w3": r.get("w3", "") or ("-" if sch == "-" else ""),
            "med": b[0], "p90": b[1], "mx": b[2],
            "ours": r["ours_s"], "ref": r["ref_s"],
            "len": " ".join(flags) if flags
                   else f"{r['ours_s'] - r['ref_s']:+.2f}",
            "family": r.get("family", ""), "tracker": r.get("tracker", "")}


def read_board(path):
    """The board is its own state file: every row already measured, read
    back into the same dict `measured` produces (the trick the old
    leads-table played on its LEADS.md, one step further — these rows are
    DATA again, so the table can grow a column without a re-measure)."""
    rows = {}
    if not os.path.exists(path):
        return rows
    for line in open(path, encoding="utf-8", errors="replace"):
        m = re.match(r"\| `(.+?)` \|(.*)\|\s*$", line)
        if not m:
            continue
        cells = [c.strip() for c in m.group(2).split("|")]
        if len(cells) == len(FIELDS):
            fields = FIELDS
        elif len(cells) == len(FIELDS_S151):
            fields = FIELDS_S151           # a board from before the witness
        else:
            continue                       # a header, or a row of another shape
        r = {"file": m.group(1)}
        r.update(dict(zip(fields, cells)))
        r.setdefault("sch", "")
        r.setdefault("w3", "")
        try:
            r["worst"] = float(r["worst"].replace("*", ""))
            for k in ("live", "bad"):
                r[k] = int(r[k])
            for k in ("med", "p90", "mx", "ours", "ref"):
                r[k] = float(r[k])
            try:
                r["sch"] = float(r["sch"])
            except ValueError:
                pass                       # "", "-" or SCHISM-FAIL stay strings
        except ValueError:
            r = {"file": m.group(1), "fail": r["worst"].replace("*", "")}
        rows[m.group(1)] = r
    return rows


def write_board(path, order, rendered):
    """Rewrite the whole board from what has been measured so far.

    `order` is always the FULL pool plus an OTHER section for anything
    measured by name, never the filtered selection — a `--only` run must
    not drop the rows it did not look at."""
    seen = {f for _, files in order for f in files}
    loose = [f for f in rendered if f not in seen]
    if loose:
        order = order + [(("FILES OUTSIDE THE POOL", "",
                           "Measured by name, not part of any set above"),
                          sorted(loose))]
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(HEAD.format(mono=MONO_WIN, stereo=STEREO_WIN, bar=BAR,
                             tol=LEN_TOL, cost=SWEEP_MINUTES, agree=AGREE,
                             floor=DISK_FLOOR_GB, stamp=STAMP,
                             built=(iso(STAMP) if STAMP else "never")))
        for (title, _, blurb), files in order:
            have = [rendered[f] for f in files if f in rendered]
            fh.write(f"\n## THE {len(files)} {title}\n\n{blurb}.\n\n")
            gone = EXCLUDED.get(title, [])
            if gone:
                fh.write(f"*Excluded as DUET-native ({len(gone)}): "
                         + ", ".join(f"`{f}` ({why})" for f, why in gone)
                         + ".*\n\n")
            if not have:
                fh.write("*not measured yet*\n")
                continue
            scored = [r for r in have if "fail" not in r]
            bad = [r for r in scored if r["worst"] < BAR]
            bad_it = sum(1 for r in bad if r.get("family") == "IT")
            fams = {}
            for r in scored:
                fams[r.get("family", "?")] = fams.get(r.get("family", "?"), 0) + 1
            flagged = sum(1 for r in scored if "LEN" in str(r.get("len", "")))
            w3 = {}
            for r in bad:
                k = r.get("w3") or "?"
                w3[k] = w3.get(k, 0) + 1
            fh.write(f"**{len(have)} scored · {len(bad)} under {BAR:.2f} "
                     f"({bad_it} IT-stamped, {len(bad) - bad_it} foreign"
                     + ("; 3-way " + " ".join(f"{k} {v}" for k, v in sorted(w3.items()))
                        if bad else "")
                     + f") · {flagged} length disagreement"
                     f"{'' if flagged == 1 else 's'} · stamps "
                     + " ".join(f"{k} {v}" for k, v in sorted(fams.items()))
                     + ".**\n\n")
            fh.write(COLS)
            for r in sorted(have, key=sort_key):
                fh.write(fmt_row(r, STOCH))


PINS = os.path.join(ROOT, "tools", "it-board-pins.tsv")
STAMP = 0                       # the mtime of the duet the board was measured with
DRIFT_TOL, DRIFT_TOL_STOCH = 0.03, 0.10   # it-conform's own two tolerances
STAMP_RE = re.compile(r"\*\*MEASURED WITH\*\* .*?\(stamp (\d+)\)")


def iso(t):
    return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(t))


def bin_stamp():
    return int(os.path.getmtime(BIN))


def read_stamp(path):
    """The mtime of the binary that measured this board, or 0 (unstamped:
    a board from before s163, or none)."""
    if not os.path.exists(path):
        return 0
    for line in open(path, encoding="utf-8", errors="replace"):
        m = STAMP_RE.search(line)
        if m:
            return int(m.group(1))
    return 0


def stale(path):
    """Why this board cannot be pinned or checked, or None."""
    st = read_stamp(path)
    if not st:
        return "the board is not stamped (measured before s163, or missing)"
    if bin_stamp() > st:
        return (f"the binary ({iso(bin_stamp())}) is newer than the board "
                f"({iso(st)})")
    return None


def read_pins():
    pins = {}
    if not os.path.exists(PINS):
        return pins
    for line in open(PINS, encoding="utf-8"):
        if not line.strip() or line.startswith("#"):
            continue
        name, st, worst, at, bad, sch = line.rstrip("\n").split("\t")
        pins[name] = {"st": st, "worst": float(worst), "at": at,
                      "bad": int(bad), "sch": sch}
    return pins


def emit_pins(rendered, stoch):
    """THE PIN TABLE with today's numbers, one row per measured module,
    keyed by FILE NAME (never by path: a file moved between local/'s
    folders keeps its pin). Redirect it over tools/it-board-pins.tsv on
    purpose, and say in the commit which rows moved and why."""
    print("# tools/it-board-pins.tsv — THE BOARD PIN (s163): every real module's")
    print("# worst 30 s window against openmpt123, where it sits, its bad-window")
    print("# count and the witness's number. GENERATED by `python3 tools/it-board.py")
    print("# --pins` from a board the current binary measured; `--check` reads it.")
    print("# name\t~\tworst\tat\tbad\twitness")
    for f in sorted(rendered, key=lambda f: os.path.basename(f).lower()):
        r = rendered[f]
        if "worst" not in r:
            continue
        sch = r.get("sch")
        sch = f"{sch:+.3f}" if isinstance(sch, float) and not math.isnan(sch) else "-"
        print("\t".join([os.path.basename(f), "~" if f in stoch else "",
                         f"{r['worst']:+.3f}", r["at"], str(r["bad"]), sch]))


def check(rendered, stoch):
    """Every board row against its pin. Returns the exit code."""
    pins = read_pins()
    if not pins:
        print(f"it-board --check: no pins at {os.path.relpath(PINS, ROOT)} — "
              "make them with --pins")
        return 2
    by_name = {os.path.basename(f): (f, r) for f, r in rendered.items() if "worst" in r}
    up = down = badm = missing = 0
    lines = []
    for name, p in sorted(pins.items(), key=lambda kv: kv[0].lower()):
        if name not in by_name:
            missing += 1
            lines.append(f"MISSING     pinned {p['worst']:+.3f} at {p['at']}, not on the board  {name}")
            continue
        f, r = by_name[name]
        tol = DRIFT_TOL_STOCH if (f in stoch or p["st"] == "~") else DRIFT_TOL
        d = r["worst"] - p["worst"]
        sch = r.get("sch")
        sch = f"{sch:+.3f}" if isinstance(sch, float) and not math.isnan(sch) else "-"
        tag = None
        if d > tol:
            up += 1
            tag = "DRIFT-UP  "
        elif d < -tol:
            down += 1
            tag = "DRIFT-DOWN"
        if r["bad"] != p["bad"]:
            badm += 1
            tag = tag or "BAD-MOVED "
        if tag:
            lines.append(f"{tag}  {p['worst']:+.3f} -> {r['worst']:+.3f} at {p['at']} -> {r['at']}"
                         f"  bad {p['bad']} -> {r['bad']}  witness {p['sch']} -> {sch}  {f}")
    new = [f for n, (f, r) in by_name.items() if n not in pins]
    for f in sorted(new):
        r = rendered[f]
        lines.append(f"NEW         {r['worst']:+.3f} at {r['at']} bad {r['bad']} — not pinned yet  {f}")
    for l in lines:
        print(l)
    print(f"it-board --check: {len(pins)} pinned · {len(by_name)} on the board · "
          f"DRIFT {up + down} (up {up}, down {down}) · BAD-MOVED {badm} · "
          f"NEW {len(new)} · MISSING {missing}  ({iso(read_stamp(BOARD))}, "
          f"tolerance {DRIFT_TOL} / {DRIFT_TOL_STOCH} on ~)")
    return 1 if (up or down or badm or missing) else 0


def sort_key(r):
    """Worst first; a row that failed to measure sorts above every score."""
    return (1, r["worst"]) if "worst" in r else (0, 0.0)


def main():
    global STOCH, STAMP
    ap = argparse.ArgumentParser()
    ap.add_argument("files", nargs="*", help="measure these instead of the pool")
    ap.add_argument("--force", action="store_true",
                    help="re-measure rows already on the board")
    ap.add_argument("--only", default=None, help="only paths containing this")
    ap.add_argument("--out", default=BOARD)
    ap.add_argument("--jobs", type=int, default=0,
                    help="modules rendered at once (default: half the cores, at most 8)")
    ap.add_argument("--check", action="store_true",
                    help="THE BOARD PIN: every row against tools/it-board-pins.tsv (read-only)")
    ap.add_argument("--pins", action="store_true",
                    help="print the pin table with today's numbers (read-only)")
    args = ap.parse_args()
    if args.check or args.pins:
        why = stale(args.out)
        if why:
            sys.exit(f"it-board: {why} — run `python3 tools/it-board.py --jobs 4` "
                     "(a full run on a newer binary re-measures every row) first")
        rendered = read_board(args.out)
        st = stochastic([os.path.join(ROOT, f) for f in rendered])
        st = {os.path.relpath(f, ROOT) for f in st}
        if args.pins:
            emit_pins(rendered, st)
            return
        sys.exit(check(rendered, st))

    os.makedirs(WORK, exist_ok=True)
    if not os.path.exists(BIN):
        sys.exit(f"it-board: {BIN} missing - zig build first")
    jobs = args.jobs or max(1, min(8, (os.cpu_count() or 2) // 2))

    order = pool()
    gone = sum(len(v) for v in EXCLUDED.values())
    if gone:
        print(f"it-board: {gone} DUET-native module{'s' if gone != 1 else ''} excluded "
              "(a .zon beside it, or DUET's send bytes) — listed on the board, never compared")
    if not schism_ok():
        print("it-board: no Schism Tracker — the witness and 3-way cells read -")
    todo = [f for _, fs in order for f in fs]
    if args.files:
        rel = [os.path.relpath(os.path.abspath(f), ROOT) for f in args.files]
        todo = rel
    if args.only:
        todo = [f for f in todo if args.only in f]

    rendered = read_board(args.out)
    board_stamp = read_stamp(args.out)
    full = not args.files and not args.only
    if bin_stamp() > board_stamp and rendered and not args.force:
        if full:
            print(f"it-board: the binary ({iso(bin_stamp())}) is newer than the board "
                  f"({iso(board_stamp) if board_stamp else 'never stamped'}) — "
                  "re-measuring every row")
            rendered = {}
        else:
            print("it-board: the binary is newer than the board — re-measuring the rows "
                  "asked for; the rest stay STALE until a full run")
            for f in todo:
                rendered.pop(f, None)
    if args.force:
        for f in todo:
            rendered.pop(f, None)
    # A FULL run stamps the board with the binary that measured it; a
    # partial one leaves the stamp alone, so --check keeps refusing until
    # every row has been measured by this binary.
    STAMP = bin_stamp() if full else board_stamp
    # The `~` mark is for every row on the board, not only the ones this
    # run measures — a re-render must not drop it from the rest.
    stoch = stochastic([os.path.join(ROOT, f) for f in set(todo) | set(rendered)])
    STOCH = {os.path.relpath(f, ROOT) for f in stoch}
    left = [f for f in todo if f not in rendered]
    free = shutil.disk_usage(WORK).free / 2**30
    print(f"it-board: {len(todo)} files, {len(left)} to measure "
          f"({len(todo) - len(left)} already on the board), {jobs} job"
          f"{'s' if jobs != 1 else ''}, {free:.0f} GB free (floor {DISK_FLOOR_GB:.0f})")

    # THE JOB SLOTS: a bounded pool of scratch directories, one per
    # worker at a time, so openmpt123's beside-the-module wav and the
    # three renders of one song never meet another song's.
    import queue
    slots = queue.Queue()
    for k in range(jobs):
        slots.put(os.path.join(WORK, f"j{k}"))

    def job(f):
        d = slots.get()
        try:
            return f, measured(score(f, d))
        finally:
            slots.put(d)

    t0 = time.time()
    done = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as ex:
        for f, r in ex.map(job, left) if jobs == 1 else \
                (fut.result() for fut in concurrent.futures.as_completed(
                    [ex.submit(job, f) for f in left])):
            done += 1
            rendered[f] = r
            print(f"[{done}/{len(left)}] {fmt_row(r, STOCH).rstrip()}", flush=True)
            write_board(args.out, order, rendered)
    write_board(args.out, order, rendered)
    print(f"wrote {os.path.relpath(args.out, ROOT)} - {len(rendered)} rows, "
          f"{len(left)} measured in {(time.time() - t0) / 60:.1f} min")


if __name__ == "__main__":
    main()
