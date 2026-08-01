#!/usr/bin/env python3
"""Diff sid-movy's SWM register trace against the cRSID reference trace.

ours: binary records [u32le call][u8 reg][u8 val]  (--swm-trace)
ref:  text lines "sample reg_hex val_hex"          (REGTRACE= sidrender)

Both are reduced to per-frame {reg: last_value} maps; a constant frame
offset is searched, then mismatches are reported chronologically.

Usage: trace_diff.py ours.trace ref.rtrace fspeed [--frames N]
"""
import sys

SAMPLES_PER_FRAME = 960  # 48000 / 50


def load_ours(path, fspeed):
    frames = {}
    data = open(path, 'rb').read()
    for i in range(0, len(data) - 5, 6):
        call = int.from_bytes(data[i:i + 4], 'little')
        reg, val = data[i + 4], data[i + 5]
        f = call // fspeed
        frames.setdefault(f, {})[reg] = val
    return frames


def load_ref(path):
    frames = {}
    for line in open(path):
        parts = line.split()
        if len(parts) != 3:
            continue
        sample, reg, val = int(parts[0]), int(parts[1], 16), int(parts[2], 16)
        f = sample // SAMPLES_PER_FRAME
        frames.setdefault(f, {})[reg] = val
    return frames


def score(ours, ref, off, upto):
    bad = 0
    for f in range(upto):
        a = ours.get(f, {})
        b = ref.get(f + off, {})
        for reg, v in a.items():
            if reg in b and b[reg] != v:
                bad += 1
    return bad


def main():
    ours_p, ref_p, fspeed = sys.argv[1], sys.argv[2], int(sys.argv[3])
    nframes = 300
    if '--frames' in sys.argv:
        nframes = int(sys.argv[sys.argv.index('--frames') + 1])
    ours = load_ours(ours_p, fspeed)
    ref = load_ref(ref_p)

    best_off, best = 0, 1 << 30
    for off in range(-10, 30):
        s = score(ours, ref, off, 100)
        if s < best:
            best, best_off = s, off
    print(f"frame offset {best_off} (mismatch score {best} over 100 frames)")

    regname = {0: 'FRQLO1', 1: 'FRQHI1', 2: 'PWLO1', 3: 'PWHI1', 4: 'CTRL1',
               5: 'AD1', 6: 'SR1', 7: 'FRQLO2', 8: 'FRQHI2', 9: 'PWLO2',
               10: 'PWHI2', 11: 'PWHI2?', 0x0B: 'CTRL2', 0x0C: 'AD2',
               0x0D: 'SR2', 0x0E: 'FRQLO3', 0x0F: 'FRQHI3', 0x10: 'PWLO3',
               0x11: 'PWHI3', 0x12: 'CTRL3', 0x13: 'AD3', 0x14: 'SR3',
               0x15: 'FCLO', 0x16: 'FCHI', 0x17: 'RESFLT', 0x18: 'VOLBAND'}
    shown = 0
    per_reg = {}
    for f in range(nframes):
        a = ours.get(f, {})
        b = ref.get(f + best_off, {})
        for reg in sorted(a):
            if reg in b and b[reg] != a[reg]:
                per_reg[reg] = per_reg.get(reg, 0) + 1
                if shown < 40:
                    print(f"frame {f:5d}  {regname.get(reg, hex(reg)):8s} "
                          f"ours {a[reg]:02X}  ref {b[reg]:02X}")
                    shown += 1
    print("mismatches per reg over", nframes, "frames:")
    for reg in sorted(per_reg):
        print(f"  {regname.get(reg, hex(reg)):8s} {per_reg[reg]}")


if __name__ == '__main__':
    main()
