#!/usr/bin/env python3
"""Per-note level SPREAD of a WAV — the random-volume judge (I.2e).

Correlation cannot judge randomness: the envelope's on/off structure
dominates Pearson, so a build that IGNORES the swing correlates with
openmpt BETTER than one that swings differently (measured 0.90 vs 0.85
on rand-vol.it, session 28 — a "test" that improves when the feature
breaks). The honest statistic is the COEFFICIENT OF VARIATION of the
per-note RMS levels: RV 50 on a half-volume gv term draws levels
uniformly in ±50 %, so CV ≈ 0.29 (uniform: (0.5/√3) ≈ 0.289) — while a
swing-less render's notes all land at the same level, CV ≈ 0. Both
engines are judged by the SAME band; only the statistic must agree,
never the sequence (the ref re-rolls its RNG every render).

Usage: wav_swing.py file.wav [notes=32] [row_ms=120]
  Note k occupies rows 2k (on) and 2k+1 (cut); the RMS window is the
  middle 80 % of each ON row, dodging trigger ramps and cut tails.
Prints:  cv 0.287  mean 1234  n 32
"""
import array
import math
import sys
import wave


def main():
    path = sys.argv[1]
    notes = int(sys.argv[2]) if len(sys.argv) > 2 else 32
    row_ms = float(sys.argv[3]) if len(sys.argv) > 3 else 120.0
    w = wave.open(path)
    n, ch, rate = w.getnframes(), w.getnchannels(), w.getframerate()
    assert w.getsampwidth() == 2, f"{path}: 16-bit PCM expected"
    a = array.array("h", w.readframes(n))
    row = rate * row_ms / 1000.0
    levels = []
    for k in range(notes):
        lo = int((2 * k + 0.1) * row)
        hi = int((2 * k + 0.9) * row)
        if hi * ch > len(a):
            break
        acc = 0.0
        for i in range(lo, hi):
            m = 0
            for c in range(ch):
                m += a[i * ch + c]
            m /= ch
            acc += m * m
        levels.append(math.sqrt(acc / max(1, hi - lo)))
    mean = sum(levels) / max(1, len(levels))
    var = sum((x - mean) ** 2 for x in levels) / max(1, len(levels))
    cv = math.sqrt(var) / mean if mean > 0 else 0.0
    print(f"cv {cv:.3f}  mean {mean:.0f}  n {len(levels)}")


if __name__ == "__main__":
    main()
