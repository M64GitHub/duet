#!/usr/bin/env python3
"""THE PER-CHANNEL A/B (s158) — which CHANNEL of a real song goes wrong,
and WHEN.

    python3 tools/it-stems.py song.it                    # the whole song, 30 s windows
    python3 tools/it-stems.py song.it --from 2:00 --to 3:30 -w 10
    python3 tools/it-stems.py song.it --keep             # leave the renders in place

WHY. Every lens before this one scored the MIX: `tools/it-board.py` says
a song's worst 30 s window and its timestamp, and the road from there
was `--dump-pat` on the patterns playing at that time and a guess across
sixteen channels of effects. This tool renders the song ONE CHANNEL AT A
TIME on both sides — ours with `--render --stems` (one wav per console
strip, `NN-CHnn.wav`), the witness with Schism Tracker's own per-channel
disk writer (`tools/schism-render.sh 'x-%c.wav'`) — and scores every
(channel, window) cell with the tree's one correlator, so the answer is
"CH07 at 2:30", not "somewhere at 2:30".

THE WITNESS, NOT THE ORACLE. openmpt123 cannot render a channel alone
(libopenmpt can, through its interactive interface's channel mute — a
small C tool over the brew headers, shelved in BACKLOG until a case
needs the third witness per channel). So the per-channel side is Schism,
which plays Impulse Tracker's law with no stamp branch like DUET does,
and whose MIX agrees with openmpt's to +0.993 or better on every
IT-stamped lead (s158). The MIX row at the top of the report is scored
against BOTH — ours vs openmpt, ours vs Schism, Schism vs openmpt — so a
song where the witness itself disagrees with the oracle is flagged
before its channels are read.

WHAT A CELL MEANS. The correlator is swm_compare's worst-window mode
per channel: RMS envelopes at 50 ms, Pearson over each window, lag 0.
A window where BOTH renders are silent is skipped (`.`); one where
exactly ONE side is silent scores -1.000 (F51), which on a stem is the
loudest possible verdict — one player has a voice there and the other
has none. Cells under the bar are marked `*` and ranked at the end.
Both sides' stems are the strip ALONE: ours skip the master's nonlinear
stages (the stems law), Schism's are its channels dry; neither carries
the other's master chain, which is why the mix row and the cells are
read separately. The cells are folded as (|L|+|R|)/2 (`--fold abs`),
because a SURROUND channel's stem is L and -R and the plain mono sum
cancels it — blue flame's CH14 read -1.000 that way with both players
playing the same lead at -51 dB (s158).

DISK. A 6-minute 18-channel song is ~36 stems of 70 MB each per side —
2.5 GB — so the renders are deleted on the way out unless `--keep`, and
nothing starts under DISK_FLOOR_GB free ($IT_STEMS_DIR, default
/tmp/it-stems). Needs a built ./zig-out/bin/duet ($DUET_BIN — a
ReleaseFast build renders the same samples faster), openmpt123 and
Schism Tracker.
"""
import argparse
import glob
import math
import os
import re
import shutil
import subprocess
import sys
import wave

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORK = os.environ.get("IT_STEMS_DIR", "/tmp/it-stems")
BIN = os.environ.get("DUET_BIN", os.path.join(ROOT, "zig-out", "bin", "duet"))
SCHISM_SH = os.path.join(ROOT, "tools", "schism-render.sh")
OMP = ["openmpt123", "--render", "--no-float", "--dither", "0", "--subsong", "0",
       "--samplerate", "48000", "--channels", "2", "--force"]
BAR = 0.90
DISK_FLOOR_GB = 8.0
CAP_MARGIN = 5.0


def run(cmd, **kw):
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, **kw)


def parse_time(s):
    if s is None:
        return None
    if ":" in s:
        m, sec = s.split(":", 1)
        return int(m) * 60 + float(sec)
    return float(s)


def mmss(t):
    return f"{int(t) // 60}:{int(t) % 60:02d}"


def duration(path):
    p = run(["openmpt123", "--info", path])
    m = re.search(r"^Duration *\.*: *(\d+):(\d+(?:\.\d+)?)", p.stdout, re.M)
    return int(m.group(1)) * 60 + float(m.group(2)) if m else None


def silent(path):
    """True when the wav holds no sample above the click floor."""
    with wave.open(path) as w:
        n = w.getnframes()
        if n == 0:
            return True
        import array
        a = array.array("h", w.readframes(n))
    return max(abs(x) for x in a) < 8


def windows(a, b, win, t0, t1, fold="sum"):
    """swm_compare --worst-window --table -> {window start: corr}.

    The channel cells use `fold="abs"` ((|L|+|R|)/2): a SURROUND channel's
    stem is L and -R and the plain mono sum cancels it to nothing, which
    read blue flame's CH14 as -1.000 with both players playing the same
    -51 dB lead (s158). The mix rows keep the sum, the board's fold."""
    cmd = [sys.executable, "tools/swm_compare.py", a, b, "--worst-window",
           "-w", str(win), "--table", "--from", str(t0), "--fold", fold]
    if t1 is not None:
        cmd += ["--to", str(t1)]
    p = run(cmd)
    rows = {}
    for line in p.stdout.splitlines():
        m = re.match(r"\s*\d+:\d+\s+([\d.]+) s\s+([+-]\d\.\d+)", line)
        if m:
            rows[float(m.group(1))] = float(m.group(2))
    return rows


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("song")
    ap.add_argument("--from", dest="t0", default="0:00")
    ap.add_argument("--to", dest="t1", default=None)
    ap.add_argument("-w", type=int, default=30, help="window seconds (30)")
    ap.add_argument("--keep", action="store_true", help="keep the renders")
    args = ap.parse_args()
    song = os.path.abspath(args.song)
    if not os.path.exists(BIN):
        sys.exit(f"it-stems: {BIN} missing - zig build first")
    t0, t1 = parse_time(args.t0), parse_time(args.t1)

    name = os.path.basename(song)[:-3].replace(" ", "_")
    d = os.path.join(WORK, name)
    if os.path.isdir(d):
        shutil.rmtree(d)
    os.makedirs(d)
    free = shutil.disk_usage(WORK).free / 2**30
    if free < DISK_FLOOR_GB:
        sys.exit(f"it-stems: {free:.1f} GB free under {WORK}, floor {DISK_FLOOR_GB:.0f} GB")

    dur = duration(song)
    if dur is None:
        sys.exit("it-stems: openmpt123 --info gives no duration")
    cap = int(math.ceil((t1 if t1 is not None else dur) + CAP_MARGIN))
    print(f"it-stems: {os.path.basename(song)}  {mmss(dur)}  window {args.w} s  "
          f"from {mmss(t0)} to {mmss(t1) if t1 is not None else 'end'}  ({free:.0f} GB free)")

    try:
        # ---- the three mixes and the two stem sets
        ours = os.path.join(d, "ours.wav")
        p = run([BIN, "--render", ours, "--stems", "--seconds", str(cap), song])
        if p.returncode != 0:
            sys.exit("it-stems: our render failed: " + (p.stdout + p.stderr)[-200:])
        stems_dir = os.path.join(d, "ours-stems")
        itc = os.path.join(d, name + ".it")
        shutil.copyfile(song, itc)
        run(OMP + ["--end-time", str(cap), itc])
        omp = itc + ".wav"
        sch = os.path.join(d, "schism.wav")
        p = run(["sh", SCHISM_SH, sch, song])
        if p.returncode != 0:
            sys.exit("it-stems: schism failed: " + p.stderr[-200:])
        p = run(["sh", SCHISM_SH, os.path.join(d, "sch-%c.wav"), song])
        if p.returncode != 0:
            sys.exit("it-stems: schism stems failed: " + p.stderr[-200:])

        # ---- the mix row: is the witness itself trustworthy on this song?
        mo = windows(ours, omp, args.w, t0, t1)
        ms = windows(ours, sch, args.w, t0, t1)
        so = windows(sch, omp, args.w, t0, t1)
        starts = sorted(set(mo) | set(ms) | set(so))
        print("\n== THE MIX  (ours~openmpt / ours~schism / schism~openmpt)")
        print("   " + " ".join(f"{mmss(t):>6}" for t in starts))
        for lab, rows in (("o~m", mo), ("o~s", ms), ("s~m", so)):
            print(f"{lab} " + " ".join(f"{rows[t]:+6.3f}" if t in rows else "     ." for t in starts))
        witness_bad = [t for t in starts if so.get(t, 1.0) < BAR]
        if witness_bad:
            print(f"   ! the witness disagrees with the oracle at "
                  + " ".join(mmss(t) for t in witness_bad)
                  + " — read those columns as CONTESTED, not as ours")

        # ---- the channels
        ours_stems = sorted(glob.glob(os.path.join(stems_dir, "*-CH*.wav")))
        sch_stems = {int(re.search(r"sch-(\d+)\.wav$", f).group(1)): f
                     for f in glob.glob(os.path.join(d, "sch-*.wav"))}
        cells = []
        print(f"\n== THE CHANNELS  ({len(ours_stems)} ours, {len(sch_stems)} schism; "
              f"ours~schism per {args.w} s window; * under {BAR:.2f}; . both silent)")
        print("      " + " ".join(f"{mmss(t):>6}" for t in starts) + "   worst")
        for f in ours_stems:
            ch = int(re.search(r"-CH(\d+)\.wav$", f).group(1))
            g = sch_stems.get(ch)
            if g is None:
                print(f"CH{ch:02d}  (no schism stem)")
                continue
            if silent(f) and silent(g):
                print(f"CH{ch:02d}  " + " ".join("     ." for _ in starts) + "   silent both")
                continue
            rows = windows(f, g, args.w, t0, t1, fold="abs")
            worst = min(rows.values()) if rows else float("nan")
            line = f"CH{ch:02d}  "
            for t in starts:
                if t in rows:
                    c = rows[t]
                    line += f"{c:+6.3f}" + ("*" if c < BAR else " ")
                    if c < BAR:
                        cells.append((c, ch, t))
                else:
                    line += "     . "
            print(line + f"  {worst:+.3f}")
        cells.sort()
        print(f"\n== THE WORST CELLS  ({len(cells)} under {BAR:.2f})")
        for c, ch, t in cells[:20]:
            tag = "  (witness contested here)" if t in witness_bad else ""
            print(f"   CH{ch:02d} at {mmss(t):>5}  {c:+.3f}{tag}")
        if args.keep:
            print(f"\nrenders kept in {d}")
    finally:
        if not args.keep and os.path.isdir(d):
            shutil.rmtree(d)


if __name__ == "__main__":
    main()
