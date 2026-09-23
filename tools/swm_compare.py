#!/usr/bin/env python3
"""A/B a DUET .swm render against the libcRSID render of the same
tune's .sid export (the M6b oracle).

Usage: swm_compare.py ours.wav ref.wav [--windows-ms 50] [--fold sum|abs]
       swm_compare.py ours.wav ref.wav --per-quarter-lag [--windows-ms 10]
       swm_compare.py ours.wav ref.wav --worst-window [-w 30] [--table]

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

--worst-window (s147, XXV.g) is THE LOCATING SCORE: a correlation over a
whole song, or over its quarters, cannot say WHERE it went wrong. A
quarter of a five-minute song is 75 s, so a local defect is diluted by
the bulk that agrees; quarters of a 30 s head over-weight the opening.
This mode scans the WHOLE file in fixed windows (default 30 s), SKIPS
the windows where both renders are silent - correlating silence against
silence has no variance and scores 0.000, which read as the worst file
in the pool once (FINDINGS F51) - and reports the worst survivor WITH
ITS TIMESTAMP, which is what a bisect needs. tools/it-worst.sh drives
this mode over files; --from/--to narrow the scan when the window comes
down from 30 s to the bar.
"""
import sys, wave, array, math


# THE FOLD (s158). A stereo wav is scored as ONE signal, and the default
# fold is the plain mono sum (L+R)/2 — the same fold every board in this
# tree has used, so a number here is comparable with every pinned one.
# But a SURROUND voice is L and -R (IT's pseudo-panning, s147 XXV), and
# the sum of a surround channel's STEM is exactly zero: the per-channel
# A/B read blue flame's CH14 as -1.000 (one side silent) with both
# players playing the same -51 dB lead there, because ours cancels to
# the sample and Schism's surround is 0.6 dB off exact and did not
# (GOTCHAS § THE SECOND WITNESS). `--fold abs` folds as (|L|+|R|)/2,
# the magnitude the VU meter uses, which no pan law can cancel; the
# stems tool passes it for its channel cells. The mix rows keep the sum.
FOLD = 'sum'


def load_mono(path):
    w = wave.open(path)
    n, ch, sr = w.getnframes(), w.getnchannels(), w.getframerate()
    a = array.array('h', w.readframes(n))
    if ch == 2:
        if FOLD == 'abs':
            a = array.array('h', [(abs(a[i]) + abs(a[i + 1])) // 2 for i in range(0, len(a) - 1, 2)])
        else:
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


SILENCE_FLOOR = 25.0        # PCM16 LSB: a 50 ms window under this is silence


def mmss(secs):
    return f"{int(secs) // 60}:{int(secs) % 60:02d}"


def worst_window(e1, e2, win_ms, secs, from_s=0.0, to_s=None):
    """Fixed windows over the whole file, the silent ones skipped.

    Returns (rows, dead): rows is [(start_seconds, corr)] for every
    window that carried sound in at least one render, in order. A window
    is DEAD only when NEITHER render clears SILENCE_FLOOR in it - a song
    whose music ends before its reported duration would otherwise
    correlate silence against silence, score 0.000 for having no
    variance, and outrank every real defect (FINDINGS F51).

    A window where exactly ONE side is flat scores -1.000, not dead: we
    render silence where the oracle plays (or the reverse) and that is
    the worst outcome there is, not a window to skip.
    """
    per = max(1, secs * 1000 // win_ms)
    n = min(len(e1), len(e2))
    first = int(from_s * 1000 // win_ms) // per
    last = n // per
    if to_s is not None:
        last = min(last, -(-int(to_s * 1000 // win_ms) // per))
    rows, dead = [], 0
    for k in range(first, last):
        x, y = e1[k * per:(k + 1) * per], e2[k * per:(k + 1) * per]
        live_x, live_y = max(x) >= SILENCE_FLOOR, max(y) >= SILENCE_FLOOR
        if not live_x and not live_y:
            dead += 1
            continue
        if live_x != live_y:
            rows.append((k * per * win_ms / 1000.0, -1.0))
            continue
        rows.append((k * per * win_ms / 1000.0, pearson(x, y)))
    return rows, dead


def opt(flag, default=None):
    return sys.argv[sys.argv.index(flag) + 1] if flag in sys.argv else default


def load_sides(path):
    """One stereo file -> (left, right, rate), and whether they are the
    SAME SAMPLES. Identical channels make the --sides judge VACUOUS: it
    would print +1.000 for any engine at all, which is worse than no row
    (s147, XXV.j), so the caller is told."""
    w = wave.open(path)
    n, ch, sr = w.getnframes(), w.getnchannels(), w.getframerate()
    assert ch == 2, f"{path}: stereo expected, got {ch} channel(s)"
    a = array.array('h', w.readframes(n))
    left, right = a[0::2], a[1::2]
    return left, right, sr, left == right


def sides(path, win_ms):
    """THE FILE'S OWN ASSERTION (s147, XXV.j -- the conformance suite).

    Most of openmpt's IT player tests are built the same way: channel 1
    is panned hard LEFT and carries the effect under test, channel 2 is
    panned hard RIGHT and plays a RECORDING of what the left should
    sound like, baked into the module as a sample. The wiki's pass
    criterion is then literally "the left and right channel should sound
    identical" -- an assertion the file carries with it, needing NO
    oracle and no second player. This mode is that assertion: the
    envelope correlation of ONE render's own two channels, AT LAG 0,
    because the two channels share a clock by construction and a lag
    search would only hide a timing defect.
    """
    left, right, sr, identical = load_sides(path)
    e1, e2 = envelope(left, sr, win_ms), envelope(right, sr, win_ms)
    c = pearson(e1, e2)
    name = path.split('/')[-1]
    if identical:
        print(f"sides correlation {c:+.3f}  VACUOUS (L and R are the same "
              f"samples -- this file is not an L/R test)  {name}")
    else:
        print(f"sides correlation {c:+.3f}  ({len(e1) * win_ms / 1000:.1f}s, "
              f"{win_ms} ms windows, lag 0)  {name}")


def main():
    global FOLD
    if '--fold' in sys.argv:
        FOLD = sys.argv[sys.argv.index('--fold') + 1]
        assert FOLD in ('sum', 'abs'), "--fold sum|abs"
    lag_mode = '--per-quarter-lag' in sys.argv
    worst_mode = '--worst-window' in sys.argv
    if '--sides' in sys.argv:
        win = int(opt('--windows-ms', 50))
        sides(sys.argv[1], win)
        return
    ours_p, ref_p = sys.argv[1], sys.argv[2]
    win_ms = 10 if lag_mode else 50
    if '--windows-ms' in sys.argv:
        win_ms = int(sys.argv[sys.argv.index('--windows-ms') + 1])
    ours, sr1 = load_mono(ours_p)
    ref, sr2 = load_mono(ref_p)
    assert sr1 == sr2, f"sample rates differ: {sr1} vs {sr2}"
    e1 = envelope(ours, sr1, win_ms)
    e2 = envelope(ref, sr2, win_ms)

    if worst_mode:
        secs = int(opt('-w', 30))
        from_s = float(opt('--from', 0))
        to_s = float(opt('--to')) if '--to' in sys.argv else None
        rows, dead = worst_window(e1, e2, win_ms, secs, from_s, to_s)
        if not rows:
            print(f"worst-window: no window carries sound "
                  f"({dead} dead of {secs} s)")
            return
        bad = [t for t, c in rows if c < 0.90]
        wc, wt = min(rows, key=lambda r: r[1])[::-1]
        if '--brief' in sys.argv:
            print(f"{wc:+.3f} {wt:.1f} {len(rows)} {dead} {len(bad)}")
            return
        print(f"{ours_p.split('/')[-1]}  vs  {ref_p.split('/')[-1]}"
              f"   ({min(len(e1), len(e2)) * win_ms / 1000:.1f}s, "
              f"{secs} s windows, {win_ms} ms envelope)")
        if '--table' in sys.argv:
            for t, c in rows:
                mark = '  <-- worst' if t == wt else (' bad' if c < 0.90 else '')
                print(f"{mmss(t):>8} {t:8.1f} s {c:>+8.3f}{mark}")
        print(f"worst {wc:+.3f} at {mmss(wt)}  ({wt:.1f}-{wt + secs:.1f} s)"
              f"  .  live {len(rows)} dead {dead} windows of {secs} s"
              f"  .  under0.9 {len(bad)}"
              + ("  .  bad " + " ".join(mmss(t) for t in bad) if bad else ""))
        return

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
