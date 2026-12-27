#!/usr/bin/env python3
"""ui-sheet — THE CONTACT SHEET (block XXVIII, s167).

Every visual change in XXVIII is judged BY EYE on before/after sheets
(HISTORY § The old plans/XXVIII.md, THE LAWS). This shoots named page states through the
real GUI session (`duet-gui --gui-shot`, the only road that shows the
pixel layer AND the text colours) for one or more binaries, at several
window sizes and colour schemes, and lays them out as one labelled PNG
per (size, shot): a row per scheme, a column per binary.

    python3 tools/ui-sheet.py --bin before=/path/to/bin --bin after=zig-out/bin \\
        --sizes 99x27,186x53 --schemes duet,impulse,phosphor \\
        --shots pat,rack,proj --out /scratch/sheets

A shot is `name: keys | song` in SHOTS below (ptydrive's key vocabulary,
fed through the real SDL translate). Every run uses a scratch HOME so the
user's config.zon (his scheme, his fold states) never leaks into a sheet,
and a COPY of each song so a scripted save cannot touch the corpus
(memory: ptydrive drive copies). `--list` prints the shots.
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile

from PIL import Image, ImageDraw, ImageFont

os.environ["DUET_SILENT"] = "1"  # a driven DUET plays into nothing (ptydrive.py)

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GITAN = "local/goa/ca-gitan.it"  # XXVIII's test file: 36 channels (git-ignored)
DEMO = "tests/corpus/coplay/co3-demo.zon"
DUETDEMO = "tests/corpus/hybrid/hybrid-demo.zon"

# name: (keys, song) — keys run after the session's warm-up frames
SHOTS = {
    "pat": ("down down down down", GITAN),
    "pat-demo": ("down down down down", DEMO),
    # PLAYING (B3, s168): the grid with the transport running — use
    # --frames 200 or so; the device is live, so these are not
    # frame-exact the way the still shots are. Pattern 20 of ca-gitan
    # has notes in the first screen's channels; ^w^w is the note face
    "pat-play": ("^g 2 0 enter f6", GITAN),
    "pat-play-note": ("^w ^w ^g 2 0 enter f6", GITAN),
    "pat-play-duet": ("f5", DUETDEMO),
    "pat-play-co": ("f5", DEMO),
    # the SONG playing (the order list moves): ~600 frames reach order 2
    "pat-song": ("f5", GITAN),
    "pat-song-note": ("^w ^w f5", GITAN),
    "pat-song-fold": ("alt+r f5", GITAN),
    # the rail's anchor (s168): the cursor at a pattern's end and start —
    # the order list must not move with it
    "pat-end": ("^w ^w end", GITAN),
    "pat-top": ("^w ^w down down", GITAN),
    "rack": ("f4 down down", DEMO),
    "rack-empty": ("f4 cend", DEMO),
    "rack-smp": ("f4 tab down", DUETDEMO),
    "rack-swi": ("f4 tab tab down", DUETDEMO),
    "ins-card": ("f4 down right", DEMO),
    "song": ("f11", GITAN),
    "song-demo": ("f11", DEMO),
    "proj": ("f12", DEMO),
    "proj-btn": ("f12 down down down down down down down down down", DEMO),
    "proj-edit": ("f12 enter", DEMO),
    # XXXIII THE RECENT LIST (s177): [ RECENT ] pressed — NAME, AUTHOR,
    # SPEED, OPEN, then the button under OPEN. Give the sheet a list with
    # --recent N; on a binary older than the list the same keys land on
    # SAVE instead, so shoot this one with the new binary alone
    "proj-recent": ("f12 down down down down enter", DEMO),
    "mixer": ("cdown", DEMO),
    "help": ("?", DEMO),
    "iti-gen": ("f4 right", "tests/corpus/inst/env-loop.it"),
    "iti-map": ("f4 right up right", "tests/corpus/inst/env-loop.it"),
    "iti-env": ("f4 right up right right", "tests/corpus/inst/env-loop.it"),
    "swi": ("f4 tab right", DUETDEMO),
    "dust": ("f4 tab right", "tests/corpus/dust/dust-demo.zon"),
    "dust-tables": ("f4 tab right up right right", "tests/corpus/dust/dust-demo.zon"),
    "dust-mod": ("f4 tab right up right right right", "tests/corpus/dust/dust-demo.zon"),
    # XXX.2b THE FM FACE (s174): the cursor at the table's head, on R
    # (the first column the 80-column scroll moves for) and on HEARD
    "dust-fm": ("f4 tab right up right right right right down down down down", "tests/corpus/dust/dust-fm.zon"),
    "dust-fm-r": ("f4 tab right up right right right right down down down down"
                  " right right right right right right right", "tests/corpus/dust/dust-fm.zon"),
    "dust-fm-heard": ("f4 tab right up right right right right down down down down"
                      " right right right right right right right right right", "tests/corpus/dust/dust-fm.zon"),
    "dusk": ("f4 tab right", "tests/corpus/dusk/acid-demo.zon"),
    "dusk-mod": ("f4 tab right up right right right", "tests/corpus/dusk/acid-demo.zon"),
    "viz": ("cdown cdown", DEMO),
    "mixfx": ("cdown cdown cdown cdown cdown", DEMO),
}


# XXXIII: the names a --recent N fixture lists, newest first (under the
# scratch HOME, so the page reads `~/...` the way it does on a machine)
RECENT_FIXTURE = [
    "music/duet/acid-demo.zon", "music/duet/bam1.zon", "music/it/blue-flame.it",
    "music/sid/childhood.sws", "music/duet/co3-demo.zon", "music/it/ca-gitan.it",
    "music/sid/clear-sky.swm", "music/duet/dust-topos.zon", "music/it/moog.it",
    "music/duet/sending-demo.zon", "music/sid/congabeat.swm", "music/it/dk-tune.it",
]
_knows_recent = {}


def knows_recent(bindir):
    """Does this build have `--recent-list`? A 'before' binary from
    ahead of XXXIII does not, and gets no list rather than a refusal."""
    if bindir not in _knows_recent:
        r = subprocess.run([os.path.join(bindir, "duet-gui"), "--help", "all"], capture_output=True, text=True)
        _knows_recent[bindir] = "--recent-list" in (r.stdout + r.stderr)
    return _knows_recent[bindir]


def shoot(bindir, shot, size, scheme, out_png, frames, work, recent=0):
    keys, song = SHOTS[shot]
    src = os.path.join(ROOT, song)
    if not os.path.exists(src):
        sys.exit(f"ui-sheet: {song} is not here (local/ is git-ignored)")
    # a copy beside its siblings: a .zon names its song files relatively
    sdir = os.path.join(work, "songs", os.path.basename(os.path.dirname(src)))
    if not os.path.isdir(sdir):
        shutil.copytree(os.path.dirname(src), sdir)
    home = os.path.join(work, "home")
    os.makedirs(home, exist_ok=True)
    bmp = out_png[:-4] + ".bmp"
    cmd = [os.path.join(bindir, "duet-gui"), "--gui-shot", str(frames), bmp,
           "--gui-size", size, "--gui-keys", keys]
    if scheme:
        cmd += ["--scheme", scheme]
    if recent and knows_recent(bindir):
        lst = os.path.join(work, "recent.txt")
        with open(lst, "w") as fh:
            fh.write("\n".join(os.path.join(home, f) for f in RECENT_FIXTURE[:recent]) + "\n")
        cmd += ["--recent-list", lst]
    cmd.append(os.path.join(sdir, os.path.basename(src)))
    env = dict(os.environ, HOME=home)
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, cwd=work)
    if not os.path.exists(bmp):
        sys.exit(f"ui-sheet: no shot from {' '.join(cmd)}\n{r.stderr[-800:]}")
    Image.open(bmp).convert("RGB").save(out_png)
    os.remove(bmp)


def font(px):
    for p in ("/System/Library/Fonts/Menlo.ttc", "/System/Library/Fonts/Monaco.ttf",
              "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"):
        if os.path.exists(p):
            return ImageFont.truetype(p, px)
    return ImageFont.load_default()


def sheet(cells, cols, rows, title, out, scale):
    """cells[(row, col)] = png path; rows/cols = labels."""
    ims = {k: Image.open(v) for k, v in cells.items()}
    w0, h0 = next(iter(ims.values())).size
    w, h = int(w0 * scale), int(h0 * scale)
    pad, lab, top = 8, 150, 44
    f, fs = font(18), font(15)
    W = lab + len(cols) * (w + pad) + pad
    H = top + len(rows) * (h + pad) + pad
    img = Image.new("RGB", (W, H), (28, 28, 32))
    d = ImageDraw.Draw(img)
    d.text((pad, 10), title, fill=(230, 230, 230), font=f)
    for ci, cl in enumerate(cols):
        d.text((lab + ci * (w + pad) + pad, 26), cl, fill=(200, 200, 120), font=fs)
    for ri, rl in enumerate(rows):
        y = top + ri * (h + pad) + pad
        d.text((pad, y + 4), rl, fill=(200, 200, 120), font=fs)
        for ci, _ in enumerate(cols):
            im = ims.get((ri, ci))
            if im is None:
                continue
            x = lab + ci * (w + pad) + pad
            img.paste(im.resize((w, h), Image.LANCZOS) if scale != 1 else im, (x, y))
    img.save(out)
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bin", action="append", default=[], help="label=bindir (repeat; the columns)")
    ap.add_argument("--sizes", default="99x27,186x53")
    ap.add_argument("--schemes", default="duet")
    ap.add_argument("--shots", default="pat,rack,proj")
    ap.add_argument("--frames", type=int, default=60)
    ap.add_argument("--scale", type=float, default=0, help="thumbnail scale (0 = by size)")
    ap.add_argument("--out", required=True)
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--recent", type=int, default=0,
                    help="XXXIII: a RECENT list of N fixture songs (0-12) for builds that have one")
    a = ap.parse_args()
    if a.list:
        for k, (keys, song) in SHOTS.items():
            print(f"{k:12} {song:40} {keys}")
        return
    bins = [b.split("=", 1) for b in a.bin] or [["head", os.path.join(ROOT, "zig-out/bin")]]
    os.makedirs(a.out, exist_ok=True)
    work = tempfile.mkdtemp(prefix="ui-sheet-")
    schemes = a.schemes.split(",")
    made = []
    for size in a.sizes.split(","):
        cw, ch = (int(v) for v in size.split("x"))
        scale = a.scale or (1.0 if cw * ch <= 100 * 30 else 0.6)
        for shot in a.shots.split(","):
            cells = {}
            for ri, sc in enumerate(schemes):
                for ci, (lbl, bd) in enumerate(bins):
                    p = os.path.join(a.out, f"{shot}-{size}-{sc}-{lbl}.png")
                    shoot(os.path.abspath(bd), shot, size, sc, p, a.frames, work, a.recent)
                    cells[(ri, ci)] = p
            out = os.path.join(a.out, f"SHEET-{shot}-{size}.png")
            made.append(sheet(cells, [b[0] for b in bins], schemes,
                              f"{shot} @ {size}   ({SHOTS[shot][1]}: {SHOTS[shot][0]})", out, scale))
    shutil.rmtree(work, ignore_errors=True)
    for m in made:
        print(m)


if __name__ == "__main__":
    main()
