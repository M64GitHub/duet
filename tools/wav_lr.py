#!/usr/bin/env python3
"""Per-section L/R RMS of a stereo 16-bit WAV — the pan-family judge.

Mono RMS correlation (swm_compare.py) cannot see a pan bug: a hard-left
note and a hard-right note mix to the same mono envelope. This prints,
for N equal time sections, the left and right RMS and which side wins,
so two renders can be compared line against line (tools/it-ab.sh does).

Usage: wav_lr.py file.wav [sections=3]
"""
import array
import math
import sys
import wave


def main():
    path = sys.argv[1]
    sections = int(sys.argv[2]) if len(sys.argv) > 2 else 3
    w = wave.open(path)
    n, ch = w.getnframes(), w.getnchannels()
    assert ch == 2, f"{path}: stereo expected, got {ch} channel(s)"
    assert w.getsampwidth() == 2, f"{path}: 16-bit PCM expected"
    a = array.array("h", w.readframes(n))
    out = []
    for s in range(sections):
        lo, hi = s * n // sections, (s + 1) * n // sections
        sum_l = sum_r = 0.0
        for i in range(lo, hi):
            sum_l += a[2 * i] * a[2 * i]
            sum_r += a[2 * i + 1] * a[2 * i + 1]
        cnt = max(1, hi - lo)
        rms_l, rms_r = math.sqrt(sum_l / cnt), math.sqrt(sum_r / cnt)
        side = "L" if rms_l > rms_r * 1.5 else ("R" if rms_r > rms_l * 1.5 else "=")
        out.append(f"{s + 1}:{side} {rms_l:5.0f}/{rms_r:<5.0f}")
    print("  ".join(out))


if __name__ == "__main__":
    main()
