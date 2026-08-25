#!/usr/bin/env python3
"""Two renders, how far apart — the sub-cycle judge (s135, THE CHIP CLOCK SLACK).

`cmp` says two wavs differ; it cannot say by HOW MUCH. This prints, for
a pair of PCM16 wavs (ours are 48 kHz stereo), the frame count, the
first differing frame, the largest sample difference in LSB, and the
diff/signal RMS ratio — the number the chunk-law pin in src/graph.zig
speaks (0 = identical; s131 measured 0.061 for a write landing ~0.4
sample late; a dropped tick reads ~1).

  wav_diff.py a.wav b.wav               # one pair
  wav_diff.py --dirs TAGDIR HEADDIR     # every wav under TAGDIR against
                                        #   the same relative path under
                                        #   HEADDIR (lib-ab's out/tag and
                                        #   out/head), one line each,
                                        #   identical pairs listed last
  --bar R        the ratio above which a pair is called MOVED-LOUDLY
                 (default 0.1 — the old pin's tolerance; sub-cycle write
                 timing stays well under it)

Exit 1 when any pair clears the bar, else 0. Pairs whose headers differ
(rate, channels, length) are reported as such, never averaged.
"""
import os, struct, sys, wave


def read(path):
    with wave.open(path, 'rb') as w:
        if w.getsampwidth() != 2:
            raise SystemExit(f"{path}: not PCM16")
        n = w.getnframes()
        raw = w.readframes(n)
        return w.getframerate(), w.getnchannels(), n, struct.unpack('<%dh' % (len(raw) // 2), raw)


def compare(a, b):
    ra, ca, na, xa = read(a)
    rb, cb, nb, xb = read(b)
    if (ra, ca, na) != (rb, cb, nb):
        return None, f"HEADER-DIFF {ra}Hz/{ca}ch/{na}f vs {rb}Hz/{cb}ch/{nb}f"
    e2 = 0.0
    s2 = 0.0
    t2 = 0.0
    xy = 0.0
    first = -1
    maxabs = 0
    for i, (x, y) in enumerate(zip(xa, xb)):
        d = x - y
        if d:
            if first < 0:
                first = i // ca
            ad = abs(d)
            if ad > maxabs:
                maxabs = ad
            e2 += d * d
        s2 += x * x
        t2 += y * y
        xy += x * y
    corr = xy / (s2 * t2) ** 0.5 if s2 > 0 and t2 > 0 else float('nan')
    ratio = (e2 / s2) ** 0.5 if s2 > 0 else (0.0 if e2 == 0 else float('inf'))
    return ratio, (f"identical  {na} frames" if first < 0 else
                   f"ratio {ratio:.4g}  corr {corr:.5f}  max|diff| {maxabs} LSB  first diff at frame {first} ({first / ra:.3f} s)  {na} frames")


def main(argv):
    bar = 0.1
    args = []
    i = 0
    while i < len(argv):
        if argv[i] == '--bar':
            bar = float(argv[i + 1]); i += 2
        else:
            args.append(argv[i]); i += 1
    loud = 0
    if args and args[0] == '--dirs':
        tag, head = args[1], args[2]
        rows = []
        for root, _, files in os.walk(tag):
            for f in sorted(files):
                if not f.endswith('.wav'):
                    continue
                rel = os.path.relpath(os.path.join(root, f), tag)
                other = os.path.join(head, rel)
                if not os.path.exists(other):
                    rows.append((2, rel, "MISSING on the head side")); continue
                ratio, text = compare(os.path.join(root, f), other)
                if ratio is None:
                    rows.append((2, rel, text))
                elif ratio == 0:
                    rows.append((0, rel, text))
                else:
                    rows.append((1, rel, text))
                    if ratio > bar:
                        loud += 1
        rows.sort(key=lambda r: (-r[0], r[1]))
        moved = sum(1 for r in rows if r[0] == 1)
        for kind, rel, text in rows:
            tagw = {0: "same ", 1: "MOVED", 2: "?????"}[kind]
            print(f"{tagw}  {rel:48s} {text}")
        print(f"wav_diff: {len(rows)} pairs  moved {moved}  identical {sum(1 for r in rows if r[0] == 0)}  "
              f"over the bar ({bar}) {loud}")
    else:
        ratio, text = compare(args[0], args[1])
        print(text)
        if ratio is not None and ratio > bar:
            loud = 1
    return 1 if loud else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
