#!/usr/bin/env python3
"""A/B a duetracker .swm render against the libcRSID render of the same
tune's .sid export (the M6b oracle).

Usage: swm_compare.py ours.wav ref.wav [--windows-ms 50]

Prints RMS-envelope Pearson correlation (scale-invariant), with a small
lag search (+-1 s) to absorb init-time offsets, and per-quarter
correlations to localize divergence.
"""
import sys, wave, array, math


def load_mono(path):
    w = wave.open(path)
    n, ch, sr = w.getnframes(), w.getnchannels(), w.getframerate()
    a = array.array('h', w.readframes(n))
    if ch == 2:
        a = array.array('h', [(a[i] + a[i + 1]) // 2 for i in range(0, len(a) - 1, 2)])
    return a, sr


def envelope(a, sr, win_ms):
    win = max(1, sr * win_ms // 1000)
    env = []
    for i in range(0, len(a) - win, win):
        s = 0
        for x in a[i:i + win]:
            s += x * x
        env.append(math.sqrt(s / win))
    return env


def pearson(x, y):
    n = min(len(x), len(y))
    if n < 8:
        return 0.0
    x, y = x[:n], y[:n]
    mx, my = sum(x) / n, sum(y) / n
    sx = math.sqrt(sum((v - mx) ** 2 for v in x))
    sy = math.sqrt(sum((v - my) ** 2 for v in y))
    if sx == 0 or sy == 0:
        return 0.0
    return sum((a - mx) * (b - my) for a, b in zip(x, y)) / (sx * sy)


def main():
    ours_p, ref_p = sys.argv[1], sys.argv[2]
    win_ms = 50
    if '--windows-ms' in sys.argv:
        win_ms = int(sys.argv[sys.argv.index('--windows-ms') + 1])
    ours, sr1 = load_mono(ours_p)
    ref, sr2 = load_mono(ref_p)
    assert sr1 == sr2, f"sample rates differ: {sr1} vs {sr2}"
    e1 = envelope(ours, sr1, win_ms)
    e2 = envelope(ref, sr2, win_ms)

    # lag search: shift ref by -20..+20 windows (about +-1 s at 50 ms)
    best, best_lag = -2.0, 0
    for lag in range(-20, 21):
        a = e1[max(0, -lag):]
        b = e2[max(0, lag):]
        c = pearson(a, b)
        if c > best:
            best, best_lag = c, lag
    a = e1[max(0, -best_lag):]
    b = e2[max(0, best_lag):]
    n = min(len(a), len(b))
    quarters = []
    for q in range(4):
        lo, hi = q * n // 4, (q + 1) * n // 4
        quarters.append(pearson(a[lo:hi], b[lo:hi]))
    print(f"envelope correlation {best:+.3f}  (lag {best_lag * win_ms} ms, "
          f"{len(e1) * win_ms / 1000:.1f}s vs {len(e2) * win_ms / 1000:.1f}s)")
    print("per-quarter: " + "  ".join(f"{q:+.3f}" for q in quarters))


if __name__ == '__main__':
    main()
