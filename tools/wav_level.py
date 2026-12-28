#!/usr/bin/env python3
"""Windowed LEVEL tracker + A/B comparator — the loudness judge.

One Pearson number (swm_compare.py) says two renders breathe alike; it
cannot say WHERE ours is 3 dB hot or WHEN a voice dropped out that the
reference kept. This prints the per-window RMS level in dBFS, and in
`ab` mode the per-window DIFFERENCE after removing how much louder one
of the two is all the way through (on most songs less than 0.2 dB, on
dk-tune.it 3.5), so what remains is BALANCE and ENVELOPE divergence,
localized on the timeline. The row<->time map comes from omptrace or the tick
math; this tool speaks seconds.

  wav_level.py track file.wav [opts]        # per-window dBFS
  wav_level.py ab ours.wav ref.wav [opts]   # residual dB diff + verdict
  wav_level.py silence file.wav --bar DB    # whole-render RMS vs a bar

Options:
  --from S / --to S    analyze only this span (seconds)
  --hop MS             window hop (default 50, the house unit)
  --win MS             window length (default 50)
  --gate-db DB         windows below this (dBFS, either file) leave
                       the stats (default -60)
  --bar DB             ab verdict bar on the median |residual|
                       (default 1.5)
  --csv                raw rows: t,ours_db,ref_db,residual

ab prints the fitted global offset (ours minus ref, dB), a per-second
mean-residual table (positive = OURS LOUDER), the five worst windows
with timestamps, and LEVEL-DIFF when the median residual magnitude
clears the bar. Windows below the gate in either render are skipped by
the stats but still listed in --csv. Both WAVs must be PCM16 (our
--render and openmpt123 --no-float both are). stdlib only, house rule.
"""
import array
import math
import sys
import wave


def load_mono(path, t_from, t_to):
    w = wave.open(path)
    n, ch, sr = w.getnframes(), w.getnchannels(), w.getframerate()
    assert w.getsampwidth() == 2, f"{path}: 16-bit PCM expected"
    lo = min(n, int(t_from * sr))
    hi = min(n, int(t_to * sr)) if t_to else n
    w.setpos(lo)
    a = array.array("h", w.readframes(hi - lo))
    if ch == 2:
        a = array.array("h", [(a[i] + a[i + 1]) >> 1
                              for i in range(0, len(a) - 1, 2)])
    return a, sr


def level_track(path, opt):
    x, sr = load_mono(path, opt["from"], opt["to"])
    wlen = max(1, int(sr * opt["win"] / 1000))
    hop = max(1, int(sr * opt["hop"] / 1000))
    out = []
    off = 0
    while off + wlen <= len(x):
        e = 0.0
        for i in range(off, off + wlen):
            v = x[i] / 32768.0
            e += v * v
        rms = math.sqrt(e / wlen)
        db = 20.0 * math.log10(rms) if rms > 1e-7 else -140.0
        out.append((opt["from"] + off / sr, db))
        off += hop
    return out


def silence(path, bar):
    """THE SILENCE JUDGE (s147, XXV.j -- the conformance suite).

    A dozen of openmpt's IT player tests are built to CANCEL: two
    centre-panned channels play the same thing through different
    spellings, one of them phase-inverted, so a correct engine sums them
    to nothing and the module's own song name says "Should remain
    silent". An RMS-envelope CORRELATION cannot judge those at all -- it
    is scale-invariant, so it reads the same +0.88 whether we cancel to
    -45 dBFS or play the whole thing 35 dB loud (dct_smp_note_test.it
    did exactly that behind a pinned +0.883 row for six sessions). The
    assertion those files want is a LEVEL, absolute: how loud is what
    is left. Prints the whole render's RMS and peak in dBFS and fails
    when the RMS clears the bar.
    """
    x, sr = load_mono(path, 0.0, 0.0)
    e = 0.0
    pk = 0
    for v in x:
        e += (v / 32768.0) ** 2
        if abs(v) > pk:
            pk = abs(v)
    rms = math.sqrt(e / len(x)) if len(x) else 0.0
    rdb = 20.0 * math.log10(rms) if rms > 1e-9 else -999.0
    pdb = 20.0 * math.log10(pk / 32768.0) if pk else -999.0
    verdict = "OK" if rdb <= bar else "NOT-SILENT"
    print("rms %7.1f dBFS   peak %7.1f dBFS   bar %7.1f   %s"
          % (rdb, pdb, bar, verdict))


def main():
    args = sys.argv[1:]
    if not args or args[0] not in ("track", "ab", "silence"):
        print(__doc__)
        sys.exit(1)
    mode = args.pop(0)
    opt = {"from": 0.0, "to": 0.0, "hop": 50.0, "win": 50.0,
           "gate_db": -60.0, "bar": 1.5, "csv": False}
    files = []
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--csv":
            opt["csv"] = True
            i += 1
        elif a.startswith("--"):
            opt[a[2:].replace("-", "_")] = float(args[i + 1])
            i += 2
        else:
            files.append(a)
            i += 1

    if mode == "silence":
        silence(files[0], opt["bar"])
        return

    if mode == "track":
        for t, db in level_track(files[0], opt):
            print("%8.3fs  %7.2f dB" % (t, db))
        return

    ta = level_track(files[0], opt)
    tb = level_track(files[1], opt)
    n = min(len(ta), len(tb))
    pairs = [(ta[w][0], ta[w][1], tb[w][1]) for w in range(n)
             if ta[w][1] > opt["gate_db"] and tb[w][1] > opt["gate_db"]]
    if not pairs:
        print("no windows above the gate in both renders")
        sys.exit(1)
    diffs = sorted(a - b for _, a, b in pairs)
    offset = diffs[len(diffs) // 2]  # median = the global gain offset
    res = [(t, a - b - offset) for t, a, b in pairs]
    if opt["csv"]:
        for t, a, b in pairs:
            print("%.3f,%.2f,%.2f,%.2f" % (t, a, b, a - b - offset))
    per_sec = {}
    for t, r in res:
        per_sec.setdefault(int(t), []).append(r)
    ar = sorted((abs(r), t) for t, r in res)
    med = ar[len(ar) // 2][0]
    p90 = ar[min(len(ar) - 1, int(len(ar) * 0.9))][0]
    print("windows %d  in-stats %d  global offset %+.2f dB (ours-ref)"
          % (n, len(pairs), offset))
    row = ["per-second mean dB (+=ours louder):"]
    for s in sorted(per_sec):
        v = per_sec[s]
        row.append("%d:%+.1f" % (s, sum(v) / len(v)))
    print("  ".join(row))
    worst = sorted(res, key=lambda p: -abs(p[1]))[:5]
    print("worst:", "  ".join("%.2fs %+.1fdB" % (t, r)
                              for t, r in sorted(worst)))
    verdict = "OK" if med <= opt["bar"] else "LEVEL-DIFF"
    print("median|d| %.2fdB  p90 %.2fdB  max %.2fdB  bar %.1fdB  %s"
          % (med, p90, ar[-1][0], opt["bar"], verdict))


if __name__ == "__main__":
    main()
