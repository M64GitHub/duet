#!/usr/bin/env python3
"""The STEREO judge: per-section L/R RMS, and an A/B of the stereo image.

Mono RMS correlation (swm_compare.py) cannot see a pan bug: a hard-left
note and a hard-right note mix to the same mono envelope, so every
`corr` row in tools/it-ab.sh is very nearly invariant to where a signal
is panned. That blind spot has cost this project twice — IT SURROUND
read as SILENCE (s147, T5) and Yxy panbrello moved no score at all
(s147, XXV.f: the same file correlates +0.999 with the feature and
+0.999 without it). This file is the other axis.

Two modes:

  wav_lr.py file.wav [sections=3]
      For N equal time sections, the left and right RMS and which side
      wins, so two renders can be compared line against line (that is
      what tools/it-ab.sh's `pan` rows print). `sections` is 3 for a
      file built in thirds and one per BLOCK for a file built in blocks.

  wav_lr.py ab ours.wav ref.wav [windows=60] [--from SECONDS]
      THE STEREO IMAGE, A vs B. Per window, each file's BALANCE in dB
      (20*log10(Rrms/Lrms) — 0 is centred, positive is right), then the
      difference between them. Prints the median and p90 of |difference|
      over the windows that carry sound in both, and the worst window.
      A balance error is exactly what a pan defect makes and exactly
      what a correlation cannot see; the two engines' absolute gains
      differ ~2x, which a RATIO of one file's own two channels cannot
      care about. Windows quieter than -60 dBFS in either file are
      skipped (a balance is meaningless in silence).
"""
import array
import math
import sys
import wave


def read(path):
    w = wave.open(path)
    n, ch = w.getnframes(), w.getnchannels()
    assert ch == 2, f"{path}: stereo expected, got {ch} channel(s)"
    assert w.getsampwidth() == 2, f"{path}: 16-bit PCM expected"
    return array.array("h", w.readframes(n)), n


def rms_pair(a, lo, hi):
    sum_l = sum_r = 0.0
    for i in range(lo, hi):
        sum_l += a[2 * i] * a[2 * i]
        sum_r += a[2 * i + 1] * a[2 * i + 1]
    cnt = max(1, hi - lo)
    return math.sqrt(sum_l / cnt), math.sqrt(sum_r / cnt)


def sections(path, n_sec):
    a, n = read(path)
    out = []
    for s in range(n_sec):
        lo, hi = s * n // n_sec, (s + 1) * n // n_sec
        rms_l, rms_r = rms_pair(a, lo, hi)
        side = "L" if rms_l > rms_r * 1.5 else ("R" if rms_r > rms_l * 1.5 else "=")
        out.append(f"{s + 1}:{side} {rms_l:5.0f}/{rms_r:<5.0f}")
    print("  ".join(out))


def balance_db(rms_l, rms_r):
    """positive = right of centre, in dB. Both sides floored so a silent
    channel reads a large finite number instead of infinity."""
    return 20.0 * math.log10(max(rms_r, 1e-3) / max(rms_l, 1e-3))


def ab(pa, pb, windows, start=0.0, rate=48000):
    a, na = read(pa)
    b, nb = read(pb)
    n = min(na, nb)
    base = min(int(start * rate), max(0, n - 1))
    n -= base
    floor = 32768.0 * (10.0 ** (-60.0 / 20.0))  # -60 dBFS
    diffs = []
    worst = (0.0, -1, 0.0, 0.0)
    for w in range(windows):
        lo, hi = base + w * n // windows, base + (w + 1) * n // windows
        al, ar = rms_pair(a, lo, hi)
        bl, br = rms_pair(b, lo, hi)
        if max(al, ar) < floor or max(bl, br) < floor:
            continue
        da, db_ = balance_db(al, ar), balance_db(bl, br)
        d = abs(da - db_)
        diffs.append(d)
        if d > worst[0]:
            worst = (d, w, da, db_)
    if not diffs:
        print("balance: no window carries sound in both files")
        return
    diffs_sorted = sorted(diffs)
    med = diffs_sorted[len(diffs_sorted) // 2]
    p90 = diffs_sorted[min(len(diffs_sorted) - 1, int(0.9 * len(diffs_sorted)))]
    print(
        "balance |d| median %5.2f dB  p90 %5.2f dB  max %5.2f dB "
        "(window %d of %d: ours %+.2f vs ref %+.2f)  n=%d"
        % (med, p90, worst[0], worst[1] + 1, windows, worst[2], worst[3], len(diffs))
    )


def main():
    argv = sys.argv[1:]
    start = 0.0
    if "--from" in argv:
        i = argv.index("--from")
        start = float(argv[i + 1])
        del argv[i : i + 2]
    if argv and argv[0] == "ab":
        ab(argv[1], argv[2], int(argv[3]) if len(argv) > 3 else 60, start)
        return
    sections(argv[0], int(argv[1]) if len(argv) > 1 else 3)


if __name__ == "__main__":
    main()
