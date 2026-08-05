#!/usr/bin/env python3
"""Diff duetracker's SWM register trace against the cRSID reference trace.

ours: binary records [u32le call][u8 reg][u8 val]  (--swm-trace)
ref:  text lines "sample reg_hex val_hex"          (REGTRACE= sidrender)

Both streams are reduced to per-player-call {reg: last_value} maps and
compared at call granularity. The reference's calls are NOT 1/50 s
apart: cRSID paces .sid playback by C64 cycles — 19656/call for vblank,
or the exported player's CIA timer for multispeed — and renders with an
integer sample clock ((985248<<4)/rate truncated = 20.5 cycles/sample
at 48 kHz), so a 19656-cycle frame spans 958.83 samples in the WAV.
sidrender prints the tune's actual cycle value ("framecycles N"); pass
it via --cycles for multispeed tunes (default 19656/fspeed). Bucketing
the ref by cRSID's effective time keeps the call alignment constant
over the whole tune instead of slipping a frame every ~7 s.

Usage: trace_diff.py ours.trace ref.rtrace fspeed [--calls N] [--cycles C]
"""
import sys

SAMPLERATE = 48000
PAL_CPUCLK = 985248


def crsid_step(cycles_per_call):
    """Samples per player call as cRSID actually renders them."""
    ratio16 = (PAL_CPUCLK << 4) // SAMPLERATE
    return cycles_per_call * 16.0 / ratio16


def load_ours(path):
    calls = {}
    data = open(path, 'rb').read()
    for i in range(0, len(data) - 5, 6):
        call = int.from_bytes(data[i:i + 4], 'little')
        reg, val = data[i + 4], data[i + 5]
        calls.setdefault(call, {})[reg] = val
    return calls


def load_ref(path, cycles_per_call):
    step = crsid_step(cycles_per_call)
    calls = {}
    for line in open(path):
        parts = line.split()
        if len(parts) != 3:
            continue
        sample, reg, val = int(parts[0]), int(parts[1], 16), int(parts[2], 16)
        calls.setdefault(int(sample / step), {})[reg] = val
    return calls


def score(ours, ref, off, lo, hi):
    bad = 0
    for f in range(lo, hi):
        a = ours.get(f, {})
        b = ref.get(f + off, {})
        for reg, v in a.items():
            if reg in b and b[reg] != v:
                bad += 1
    return bad


def main():
    ours_p, ref_p, fspeed = sys.argv[1], sys.argv[2], int(sys.argv[3])
    ncalls = 1500
    if '--calls' in sys.argv:
        ncalls = int(sys.argv[sys.argv.index('--calls') + 1])
    if '--frames' in sys.argv:  # legacy alias
        ncalls = int(sys.argv[sys.argv.index('--frames') + 1])
    cycles = 19656.0 / fspeed
    if '--cycles' in sys.argv:
        cycles = float(sys.argv[sys.argv.index('--cycles') + 1])
    ours = load_ours(ours_p)
    ref = load_ref(ref_p, cycles)

    # constant offset search, scored over the whole compared range
    # (skip the first 5 calls: init-write bucketing noise)
    best_off, best = 0, 1 << 30
    for off in range(-10, 30):
        s = score(ours, ref, off, 5, ncalls)
        if s < best:
            best, best_off = s, off
    print(f"call offset {best_off} (mismatch score {best} over calls 5..{ncalls}, "
          f"ref paced {cycles:.1f} cyc/call = {PAL_CPUCLK / cycles:.4f} Hz)")

    regname = {0: 'FRQLO1', 1: 'FRQHI1', 2: 'PWLO1', 3: 'PWHI1', 4: 'CTRL1',
               5: 'AD1', 6: 'SR1', 7: 'FRQLO2', 8: 'FRQHI2', 9: 'PWLO2',
               10: 'PWHI2', 0x0B: 'CTRL2', 0x0C: 'AD2',
               0x0D: 'SR2', 0x0E: 'FRQLO3', 0x0F: 'FRQHI3', 0x10: 'PWLO3',
               0x11: 'PWHI3', 0x12: 'CTRL3', 0x13: 'AD3', 0x14: 'SR3',
               0x15: 'FCLO', 0x16: 'FCHI', 0x17: 'RESFLT', 0x18: 'VOLBAND'}

    def rname(reg):
        """Register byte -> name. A multi-SID trace carries the CHIP in
        bits 5-6 (both sides pack it the same way), so name the register
        from the low 5 bits and prefix the chip when it is not the
        first: 2:CTRL3, 4:FCHI."""
        base = regname.get(reg & 0x1F, hex(reg & 0x1F))
        chip = (reg >> 5) & 3
        return base if chip == 0 else f'{chip + 1}:{base}'
    shown = 0
    per_reg = {}
    for f in range(ncalls):
        a = ours.get(f, {})
        b = ref.get(f + best_off, {})
        for reg in sorted(a):
            if reg in b and b[reg] != a[reg]:
                per_reg[reg] = per_reg.get(reg, 0) + 1
                if shown < 40:
                    print(f"call {f:5d} ({f / (fspeed * 50.0):6.2f}s)  "
                          f"{rname(reg):10s} "
                          f"ours {a[reg]:02X}  ref {b[reg]:02X}")
                    shown += 1
    print("mismatches per reg over", ncalls, "calls:")
    for reg in sorted(per_reg):
        print(f"  {rname(reg):10s} {per_reg[reg]}")


if __name__ == '__main__':
    main()
