#!/usr/bin/env python3
"""A/B a DUET .swm render against the libcRSID render of the same
tune's .sid export (the M6b oracle).

Usage: swm_compare.py ours.wav ref.wav [--windows-ms 50]
       swm_compare.py ours.wav ref.wav --per-quarter-lag [--windows-ms 10]

Prints RMS-envelope Pearson correlation (scale-invariant), with a small
lag search (+-1 s) to absorb init-time offsets, and per-quarter
correlations to localize divergence.

--per-quarter-lag (s147) is THE HONEST SCORE: one correlation cannot
tell a small clock offset from a wrong note - a 20 ms drift is inaudible
and wrecks an envelope correlation. So each quarter gets its OWN lag
search (+-600 ms in window steps) and prints both numbers: corr@lag (what
the music does once the clock is aligned) and corr@0 (what the plain
per-quarter score saw). A lag that GROWS across the quarters is the tell
for cumulative tick arithmetic; a flat lag with falling correlation means
the notes themselves differ. tools/it-locate.sh drives this mode.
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


def per_quarter_lag(e1, e2, win_ms):
    """Each quarter of OURS, best-aligned against REF on its own.

    Returns [(best_lag_ms, corr_at_lag, corr_at_0)] * 4. A negative lag
    means the matching stretch of REF starts earlier - ours runs late.
    """
    n = min(len(e1), len(e2))
    q = n // 4
    span = max(1, 600 // win_ms)          # +-600 ms, in whole windows
    out = []
    for k in range(4):
        lo, hi = k * q, (k + 1) * q
        xa = e1[lo:hi]
        best_c, best_lag = -2.0, 0
        for lag in range(-span, span + 1):
            s, e = lo + lag, hi + lag
            if s < 0 or e > len(e2):
                continue
            c = pearson(xa, e2[s:e])
            if c > best_c:
                best_c, best_lag = c, lag
        out.append((best_lag * win_ms, best_c, pearson(xa, e2[lo:hi])))
    return out


def main():
    ours_p, ref_p = sys.argv[1], sys.argv[2]
    lag_mode = '--per-quarter-lag' in sys.argv
    win_ms = 10 if lag_mode else 50
    if '--windows-ms' in sys.argv:
        win_ms = int(sys.argv[sys.argv.index('--windows-ms') + 1])
    ours, sr1 = load_mono(ours_p)
    ref, sr2 = load_mono(ref_p)
    assert sr1 == sr2, f"sample rates differ: {sr1} vs {sr2}"
    e1 = envelope(ours, sr1, win_ms)
    e2 = envelope(ref, sr2, win_ms)

    if lag_mode:
        rows = per_quarter_lag(e1, e2, win_ms)
        n = min(len(e1), len(e2))
        print(f"{ours_p.split('/')[-1]}  vs  {ref_p.split('/')[-1]}"
              f"   ({n * win_ms / 1000:.1f}s, {win_ms} ms windows)")
        print(f"{'quarter':>8} {'best lag':>10} {'corr@lag':>9} {'corr@0':>8}")
        for k, (lag, cl, c0) in enumerate(rows):
            print(f"{k + 1:>8} {lag:>8} ms {cl:>+9.3f} {c0:>+8.3f}")
        print("honest: " + " ".join(f"{c:+.3f}" for _, c, _ in rows)
              + "  naive: " + " ".join(f"{c:+.3f}" for _, _, c in rows)
              + "  lags: " + " ".join(str(l) for l, _, _ in rows))
        return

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
