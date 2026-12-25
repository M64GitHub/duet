#!/usr/bin/env python3
"""ui-motion — THE FRAME STRIP (block XXVIII D, s169).

Motion cannot be judged on a still sheet. The session animates off ONE
frame clock (src/app/ui/motion.zig) and a scripted key lands on a fixed
frame, so `duet-gui --gui-motion --gui-shot N:STEP:COUNT` draws the same
frames on every machine. This runs that for one or more binaries (the
variants), crops each frame to the rows the motion lives in, and lays
them out as ONE labelled PNG: a row per frame (its number and its time
after the LAST scripted key), a column per binary. It also writes an
animated GIF per binary at real speed (STEP frames per GIF frame).

    python3 tools/ui-motion.py --keys "f12 down down down down down right right enter" \\
        --song tests/corpus/coplay/co3-demo.zon --after 0:2:16 --rows 0-12 \\
        --bin today=/scratch/beforebin --bin after=zig-out/bin --out /scratch/strips

`--after A:STEP:COUNT` counts from the frame the last key was pressed
(read off --gui-log); `--rows R0-R1` crops to text rows (inclusive);
`--scheme`/`--size` as in ui-sheet.py. Every run uses a scratch HOME and
a COPY of the song (memory: ptydrive drive copies).
"""
import argparse
import glob
import os
import re
import shutil
import subprocess
import sys
import tempfile

from PIL import Image, ImageDraw

os.environ["DUET_SILENT"] = "1"  # a driven DUET plays into nothing (ptydrive.py)

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from importlib import import_module

sheetmod = import_module("ui-sheet")
ROOT = sheetmod.ROOT
FPS = 60


def run(bindir, song, keys, size, scheme, spec, work, tag, motion=True):
    src = os.path.join(ROOT, song)
    sdir = os.path.join(work, "songs", os.path.basename(os.path.dirname(src)))
    if not os.path.isdir(sdir):
        shutil.copytree(os.path.dirname(src), sdir)
    home = os.path.join(work, "home-" + tag)
    os.makedirs(home, exist_ok=True)
    out = os.path.join(work, tag + ".bmp")
    cmd = [os.path.join(bindir, "duet-gui"), "--gui-shot", spec, out,
           "--gui-size", size, "--gui-keys", keys, "--gui-log"]
    if motion:
        cmd.append("--gui-motion")
    if scheme:
        cmd += ["--scheme", scheme]
    cmd.append(os.path.join(sdir, os.path.basename(src)))
    r = subprocess.run(cmd, env=dict(os.environ, HOME=home), capture_output=True, text=True, cwd=work)
    presses = [int(m) for m in re.findall(r"gui: key frame=(\d+) \S+ event=Press", r.stderr)]
    return r, presses, sorted(glob.glob(os.path.join(work, tag + "-f*.bmp")))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bin", action="append", default=[], help="label=bindir (repeat; the columns)")
    ap.add_argument("--keys", required=True)
    ap.add_argument("--song", default=sheetmod.DEMO)
    ap.add_argument("--after", default="0:2:16", help="A:STEP:COUNT frames after the last key")
    ap.add_argument("--rows", default="", help="text rows R0-R1 to keep (default all)")
    ap.add_argument("--size", default="99x27")
    ap.add_argument("--scheme", default="")
    ap.add_argument("--scale", type=float, default=1.0)
    ap.add_argument("--across", type=int, default=1, help="one binary: frames per sheet row")
    ap.add_argument("--name", default="strip")
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    bins = [b.split("=", 1) for b in a.bin] or [["head", os.path.join(ROOT, "zig-out/bin")]]
    off, step, count = (int(v) for v in a.after.split(":"))
    os.makedirs(a.out, exist_ok=True)
    work = tempfile.mkdtemp(prefix="ui-motion-")
    cols = int(a.size.split("x")[0])
    rows = int(a.size.split("x")[1])

    # a dry run finds the frame the last key lands on (the same for every
    # binary: the harness's schedule is the script's, not the build's)
    r, presses, _ = run(os.path.abspath(bins[0][1]), a.song, a.keys, a.size, a.scheme, "30", work, "probe")
    if not presses:
        sys.exit(f"ui-motion: no key presses logged\n{r.stderr[-800:]}")
    # pumped at frame N, the key is first DRAWN at frame N + 1: that is +0
    t0 = presses[-1] + 1
    first = t0 + off
    spec = f"{first}:{step}:{count}"

    columns = []
    for lbl, bd in bins:
        r, _, files = run(os.path.abspath(bd), a.song, a.keys, a.size, a.scheme, spec, work, lbl)
        if len(files) != count:
            sys.exit(f"ui-motion: {lbl} gave {len(files)} of {count} frames\n{r.stderr[-800:]}")
        ims = [Image.open(f).convert("RGB") for f in files]
        if a.rows:
            r0, r1 = (int(v) for v in a.rows.split("-"))
            ch = ims[0].size[1] / rows
            ims = [im.crop((0, int(r0 * ch), im.size[0], int((r1 + 1) * ch))) for im in ims]
        if a.scale != 1:
            ims = [im.resize((int(im.size[0] * a.scale), int(im.size[1] * a.scale)), Image.LANCZOS) for im in ims]
        columns.append((lbl, ims))
        gif = os.path.join(a.out, f"{a.name}-{lbl}.gif")
        ims[0].save(gif, save_all=True, append_images=ims[1:], duration=int(1000 * step / FPS), loop=0)

    w, h = columns[0][1][0].size
    pad, top = 6, 40
    f, fs = sheetmod.font(18), sheetmod.font(15)
    if len(columns) == 1 and a.across > 1:
        # one binary, a whole page: the frames in reading order, a grid
        ims = columns[0][1]
        n_r = (count + a.across - 1) // a.across
        W = a.across * (w + pad) + pad
        H = top + n_r * (h + 22 + pad) + pad
        img = Image.new("RGB", (W, H), (28, 28, 32))
        d = ImageDraw.Draw(img)
        d.text((pad, 8), f"{a.name} [{columns[0][0]}] @ {a.size}  keys: {a.keys}", fill=(230, 230, 230), font=f)
        for i in range(count):
            fr = first + i * step
            x = pad + (i % a.across) * (w + pad)
            y = top + (i // a.across) * (h + 22 + pad)
            d.text((x, y), f"f{fr}  {round((fr - t0) * 1000 / FPS):+d} ms", fill=(200, 200, 120), font=fs)
            img.paste(ims[i], (x, y + 20))
    else:
        lab = 170
        W = lab + len(columns) * (w + pad) + pad
        H = top + count * (h + pad) + pad
        img = Image.new("RGB", (W, H), (28, 28, 32))
        d = ImageDraw.Draw(img)
        d.text((pad, 8), f"{a.name} @ {a.size}  keys: {a.keys}   (+ms after the last key)", fill=(230, 230, 230), font=f)
        for ci, (lbl, _) in enumerate(columns):
            d.text((lab + ci * (w + pad) + pad, 24), lbl, fill=(200, 200, 120), font=fs)
        for i in range(count):
            fr = first + i * step
            y = top + i * (h + pad) + pad
            d.text((pad, y + 2), f"f{fr}  {round((fr - t0) * 1000 / FPS):+d} ms", fill=(200, 200, 120), font=fs)
            for ci, (_, ims) in enumerate(columns):
                img.paste(ims[i], (lab + ci * (w + pad) + pad, y))
    out = os.path.join(a.out, f"STRIP-{a.name}.png")
    img.save(out)
    shutil.rmtree(work, ignore_errors=True)
    print(out)


if __name__ == "__main__":
    main()
