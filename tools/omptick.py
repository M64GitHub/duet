#!/usr/bin/env python3
"""omptick.py — FIT THE ORACLE'S SAMPLES-PER-TICK (s147, T2).

Reads tools/omptick.c's sample-exact row-transition stream on stdin (or a
file) and answers ONE question: is libopenmpt's tick length the TRUNCATED
floor(2.5*rate/BPM) or the EXACT rational 2.5*rate/BPM carried across
ticks?  The two differ by frac(2.5*rate/BPM) samples per tick — 0.818 at
BPM 176 — so a single row cannot tell them apart and the whole file can.

The test needs no knowledge of the song's speeds: under the TRUE tick
length every transition's frame index is an integer multiple of it, so
n_i = frames_i / spt lands on an integer every time; under a wrong one
the fractional part walks a full cycle every spt/err ticks.  Prints, for
each candidate, the worst distance-to-integer over all transitions, and a
zero-intercept least-squares fit of the measured length.

  /tmp/omptick song.it | python3 tools/omptick.py --bpm 176 --rate 48000
"""
import sys, argparse

ap = argparse.ArgumentParser()
ap.add_argument("file", nargs="?", default="-")
ap.add_argument("--bpm", type=float, required=True)
ap.add_argument("--rate", type=int, default=48000)
a = ap.parse_args()

src = sys.stdin if a.file == "-" else open(a.file)
rows, end = [], None
for ln in src:
    p = ln.split()
    if not p: continue
    if p[0] == "END": end = int(p[1]); continue
    rows.append((int(p[0]), int(p[1]), int(p[2]), int(p[3])))
# the LAST line is the drain tail's post-jump position, not a played row
if len(rows) > 1 and rows[-1][0] >= (end or 0) - 1: pass
rows = rows[:-1] if len(rows) > 2 and rows[-1][3] == 0 and rows[-1][0] > rows[-2][0] else rows

exact = 2.5 * a.rate / a.bpm
cands = [("floor(2.5*rate/BPM)", float(int(exact))), ("exact 2.5*rate/BPM", exact)]
print(f"{len(rows)} played transitions, end {end} frames "
      f"({(end or 0)/a.rate:.3f} s), BPM {a.bpm} @ {a.rate} Hz")
print(f"exact samples/tick = {exact:.6f}   floor = {int(exact)}")
for name, spt in cands:
    worst, worst_at = 0.0, None
    for fr, o, p, r in rows:
        n = fr / spt
        d = abs(n - round(n))
        if d > worst: worst, worst_at = d, (fr, o, p, r)
    verdict = "CONSISTENT" if worst < 0.02 else "RULED OUT"
    print(f"  {name:22s} spt={spt:11.6f}  worst |n - round(n)| = {worst:.4f}"
          f"  at {worst_at}  -> {verdict}")
# zero-intercept LS fit using the consistent candidate's tick indices
best = min(cands, key=lambda c: max(abs(fr/c[1] - round(fr/c[1])) for fr, *_ in rows))
sn2 = sfn = 0.0
for fr, *_ in rows:
    n = round(fr / best[1])
    sn2 += n * n; sfn += n * fr
fit = sfn / sn2 if sn2 else 0.0
print(f"  FIT (zero-intercept LS over those tick indices): {fit:.6f} samples/tick")
for name, spt in cands:
    resid = max(abs(fr - spt * round(fr / best[1])) for fr, *_ in rows)
    print(f"  residual vs {name:22s}: max |frames - spt*n| = {resid:.1f} samples")
