#!/usr/bin/env python3
"""Windowed pitch tracker + A/B comparator — the judge RMS cannot be.

RMS-envelope correlation (swm_compare.py) is NEARLY BLIND to pitch: a
melody played at half its intervals scores 0.98 (env-pitch.it's whole
story, and how 1_channel_moog's wrong lead hid inside 0.771 for five
sessions). This tool measures the pitch itself, per window, and can
diff two renders in CENTS — the "vibrato comparator" the backlog asked
for since I.2a.

  wav_pitch.py track file.wav [opts]          # per-window f0 + note names
  wav_pitch.py ab ours.wav ref.wav [opts]     # per-window cent diff + verdict
  wav_pitch.py sides file.wav [opts]          # one render, L vs R, in cents

Options:
  --from S / --to S    analyze only this time span (seconds)
  --hop MS             window hop (default 50, the house envelope unit)
  --win MS             analysis window (default 90)
  --band LO HI         4th-order band-pass first (Hz) — isolates one
                       voice inside polyphony (moog's lead: 900 2600)
  --fmin/--fmax HZ     f0 search range (default 55..2400)
  --gate-db DB         silence gate rel. full scale (default -55)
  --bar CENTS          ab verdict bar on the median |diff| (default 10)
  --csv                raw per-window rows to stdout

Method: normalized autocorrelation on a decimated copy picks the rough
period with an octave guard (smallest lag within 13% of the global
peak); a two-step refinement then re-correlates at full rate around the
k-fold period (k up to 12) with parabolic interpolation — long lags
turn one sample of error into fractions of a cent, so plateaus resolve
to ~1-3 cents with no numpy anywhere (house rule: stdlib only).
Windows below the gate or below 0.5 normalized correlation are
UNVOICED and never enter the stats. Both WAVs must be PCM16 (our
--render and openmpt123 --no-float both are).

ab prints per-second signed mean cent offsets (a SCALE error shows as
structure, noise averages out) and a median/p90/max summary; median
above the bar prints PITCH-DIFF, and it-ab.sh greps for that.
"""
import array
import math
import sys
import wave

NAMES = ("C-", "C#", "D-", "D#", "E-", "F-", "F#", "G-", "G#", "A-",
         "A#", "B-")


def load_mono(path, t_from, t_to, chan=None):
    """`chan` None downmixes; 0 takes the LEFT channel alone and 1 the
    RIGHT, which is what the `sides` mode needs (s147, XXV.j)."""
    w = wave.open(path)
    n, ch, sr = w.getnframes(), w.getnchannels(), w.getframerate()
    assert w.getsampwidth() == 2, f"{path}: 16-bit PCM expected"
    lo = min(n, int(t_from * sr))
    hi = min(n, int(t_to * sr)) if t_to else n
    w.setpos(lo)
    a = array.array("h", w.readframes(hi - lo))
    if ch == 2:
        if chan is None:
            a = array.array("h", [(a[i] + a[i + 1]) >> 1
                                  for i in range(0, len(a) - 1, 2)])
        else:
            a = a[chan::2]
    x = array.array("d", a)
    for i in range(len(x)):
        x[i] /= 32768.0
    return x, sr


def biquad(x, b0, b1, b2, a1, a2):
    y = array.array("d", bytes(8 * len(x)))
    x1 = x2 = y1 = y2 = 0.0
    for i, v in enumerate(x):
        o = b0 * v + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2, x1 = x1, v
        y2, y1 = y1, o
        y[i] = o
    return y


def rbj(kind, sr, f0, q=0.7071):
    w0 = 2 * math.pi * f0 / sr
    cw, sw = math.cos(w0), math.sin(w0)
    al = sw / (2 * q)
    a0 = 1 + al
    if kind == "hp":
        b0, b1, b2 = (1 + cw) / 2, -(1 + cw), (1 + cw) / 2
    else:
        b0, b1, b2 = (1 - cw) / 2, 1 - cw, (1 - cw) / 2
    return (b0 / a0, b1 / a0, b2 / a0, (-2 * cw) / a0, (1 - al) / a0)


def bandpass(x, sr, lo, hi):
    for _ in range(2):  # two cascades = 24 dB/oct skirts
        x = biquad(x, *rbj("hp", sr, lo))
        x = biquad(x, *rbj("lp", sr, hi))
    return x


def norm_corr(x, lag, n):
    """Normalized autocorrelation of x[0:n] at one lag."""
    s = e0 = e1 = 0.0
    m = n - lag
    if m < 8:
        return 0.0
    for i in range(m):
        a = x[i]
        b = x[i + lag]
        s += a * b
        e0 += a * a
        e1 += b * b
    d = math.sqrt(e0 * e1)
    return s / d if d > 0 else 0.0


def window_f0(x, off, wlen, sr, fmin, fmax):
    """One window's f0 in Hz (0.0 = unvoiced). Rough pass on a x4
    decimation with the smallest-lag octave guard, then refine at full
    rate around lag k*T (long lags: 1 sample -> fractions of a cent),
    parabolic at the end."""
    dec = 4
    dn = wlen // dec
    d = array.array("d", bytes(8 * dn))
    for i in range(dn):
        j = off + i * dec
        d[i] = x[j] + x[j + 1] + x[j + 2] + x[j + 3]
    dsr = sr / dec
    lmin = max(2, int(dsr / fmax))
    lmax = min(dn - 8, int(dsr / fmin))
    if lmax <= lmin:
        return 0.0
    best = 0.0
    rs = array.array("d", bytes(8 * (lmax + 2)))
    for lag in range(lmin, lmax + 1):
        r = norm_corr(d, lag, dn)
        rs[lag] = r
        if r > best:
            best = r
    if best < 0.5:
        return 0.0
    # Skip the ZERO-LAG MAIN LOBE first: a sine's autocorrelation is
    # still ~cos(2pi lag/T) near lag 0, so at low f0 the smallest-lag
    # rule would read the lobe as a period (the 130 Hz plateau of
    # pitch-scale.it found this the hard way — a constant 3555 Hz).
    # Candidates only start once r has dropped below 0.5.
    start = lmin
    while start <= lmax and rs[start] >= 0.5:
        start += 1
    pick = 0
    for lag in range(start + 1, lmax):  # smallest strong local max wins
        if rs[lag] >= 0.87 * best and rs[lag] >= 0.5 and \
           rs[lag] >= rs[lag - 1] and rs[lag] >= rs[lag + 1]:
            pick = lag
            break
    if pick == 0 and start <= lmax:
        pick = max(range(start, lmax + 1), key=lambda l: rs[l])
        if rs[pick] < 0.5:
            pick = 0
    if pick == 0:
        return 0.0

    view = x[off:off + wlen]

    def refined(center, span, k):
        lo = max(2, center - span)
        hi = min(wlen - 16, center + span)
        bl, br = lo, 0.0
        vals = {}
        for lag in range(lo, hi + 1):
            r = norm_corr(view, lag, wlen)
            vals[lag] = r
            if r > br:
                bl, br = lag, r
        if br <= 0.0:
            return 0.0, 0.0
        rm = vals.get(bl - 1, br)
        rp = vals.get(bl + 1, br)
        den = rm - 2 * br + rp
        delta = 0.5 * (rm - rp) / den if den < 0 else 0.0
        return k * sr / (bl + delta), br

    t1 = pick * dec  # step 1: pin the single period at full rate
    f1, r1 = refined(t1, dec + 2, 1)
    if f1 <= 0 or r1 < 0.5:
        return 0.0
    t_full = sr / f1
    k = max(1, min(12, int((wlen * 0.7) / t_full)))
    if k == 1:
        return f1
    f2, r2 = refined(int(round(k * t_full)), k // 2 + 3, k)
    return f2 if r2 >= 0.5 else f1


def cents(f):
    return 1200.0 * math.log2(f / 440.0) + 900.0  # 0 = C-4, IT octaves


def note_name(f):
    c = cents(f)
    midi = int(round(c / 100.0)) + 48
    off = c - (midi - 48) * 100
    if 0 <= midi < 120:  # IT octaves: C-5 = middle C = 261.63 Hz
        return "%s%d %+5.1fc" % (NAMES[midi % 12], midi // 12 + 1, off)
    return "?"


def track_file(path, opt, chan=None):
    x, sr = load_mono(path, opt["from"], opt["to"], chan)
    if opt["band"]:
        x = bandpass(x, sr, *opt["band"])
    wlen = int(sr * opt["win"] / 1000)
    hop = int(sr * opt["hop"] / 1000)
    gate = 10.0 ** (opt["gate_db"] / 20.0)
    out = []
    off = 0
    while off + wlen <= len(x):
        e = 0.0
        for i in range(off, off + wlen, 4):
            e += x[i] * x[i]
        rms = math.sqrt(e / (wlen // 4))
        f0 = 0.0
        if rms >= gate:
            f0 = window_f0(x, off, wlen, sr, opt["fmin"], opt["fmax"])
        out.append((opt["from"] + off / sr, f0))
        off += hop
    return out


def ab_stats(ta, tb):
    """Two pitch tracks -> (median, p90, max, both-voiced, windows) in
    CENTS. Factored out of `ab` so tools/it-conform.py can reach it."""
    n = min(len(ta), len(tb))
    diffs = []
    for w in range(n):
        fa, fb = ta[w][1], tb[w][1]
        if fa > 0 and fb > 0:
            diffs.append(1200.0 * math.log2(fa / fb))
    if not diffs:
        return None
    ad = sorted(abs(d) for d in diffs)
    return (ad[len(ad) // 2], ad[min(len(ad) - 1, int(len(ad) * 0.9))],
            ad[-1], len(diffs), n)


def main():
    args = sys.argv[1:]
    if not args or args[0] not in ("track", "ab", "sides"):
        print(__doc__)
        sys.exit(1)
    mode = args.pop(0)
    opt = {"from": 0.0, "to": 0.0, "hop": 50.0, "win": 90.0, "band": None,
           "fmin": 55.0, "fmax": 2400.0, "gate_db": -55.0, "bar": 10.0,
           "csv": False}
    files = []
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--band":
            opt["band"] = (float(args[i + 1]), float(args[i + 2]))
            i += 3
        elif a == "--csv":
            opt["csv"] = True
            i += 1
        elif a.startswith("--"):
            key = a[2:].replace("-", "_")
            opt[key] = float(args[i + 1])
            i += 2
        else:
            files.append(a)
            i += 1

    if mode == "track":
        tr = track_file(files[0], opt)
        for t, f0 in tr:
            if opt["csv"]:
                print("%.3f,%.2f" % (t, f0))
            elif f0 > 0:
                print("%7.2fs  %8.2f Hz  %s" % (t, f0, note_name(f0)))
            else:
                print("%7.2fs         -" % t)
        return

    if mode == "sides":
        # THE FILE'S OWN ASSERTION, IN CENTS (s147, XXV.j). Channel 1 of
        # an openmpt test module carries the effect under test hard
        # LEFT, channel 2 the baked reference recording hard RIGHT. When
        # the effect is a PITCH effect and the sample is a steady tone,
        # the envelope correlation of the two sides is a proxy for pitch
        # so sharp that a few cents of interpolation wobble sinks it
        # (VibratoDouble.it reads +0.347 there with its pitch correct to
        # 2.5 cents). This measures the pitch itself.
        ta = track_file(files[0], opt, 0)
        tb = track_file(files[0], opt, 1)
    else:
        ta = track_file(files[0], opt)
        tb = track_file(files[1], opt)
    n = min(len(ta), len(tb))
    diffs, per_sec = [], {}
    for w in range(n):
        t, fa = ta[w]
        fb = tb[w][1]
        if fa > 0 and fb > 0:
            dc = 1200.0 * math.log2(fa / fb)
            diffs.append(dc)
            per_sec.setdefault(int(t), []).append(dc)
            if opt["csv"]:
                print("%.3f,%.2f,%.2f,%.2f" % (t, fa, fb, dc))
        elif opt["csv"]:
            print("%.3f,%.2f,%.2f," % (t, fa, fb))
    if not diffs:
        print("no windows voiced in both renders")
        sys.exit(1)
    ad = sorted(abs(d) for d in diffs)
    med = ad[len(ad) // 2]
    p90 = ad[min(len(ad) - 1, int(len(ad) * 0.9))]
    print("windows %d  both-voiced %d (%d%%)" % (n, len(diffs),
                                                 100 * len(diffs) // n))
    row = ["per-second mean cents:"]
    for s in sorted(per_sec):
        v = per_sec[s]
        row.append("%d:%+.0f" % (s, sum(v) / len(v)))
    print("  ".join(row))
    verdict = "OK" if med <= opt["bar"] else "PITCH-DIFF"
    print("median|d| %.1fc  p90 %.1fc  max %.1fc  bar %.0fc  %s"
          % (med, p90, ad[-1], opt["bar"], verdict))


if __name__ == "__main__":
    main()
