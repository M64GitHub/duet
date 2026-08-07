#!/usr/bin/env python3
"""The gbv-solo probe — mute IT instruments without touching a note.

Zeroes the IMPI global-volume byte (offset 0x18) of every instrument
NOT listed, so a polyphonic module renders exactly one instrument's
voices while every trigger, speed change, NNA move and envelope runs
on its original timeline — no pattern surgery, both engines honor it.
Born in s32, where it isolated 1_channel_moog's pitch-envelope lead
for tools/wav_pitch.py; with tools/wav_level.py it audits the mix
one instrument at a time.

  itsolo.py in.it out.it 2       # keep only instrument 02
  itsolo.py in.it out.it 1 3     # keep 01 and 03

Instruments are 1-based, as every tracker displays them.
"""
import struct
import sys


def main():
    if len(sys.argv) < 4:
        print(__doc__)
        sys.exit(1)
    src, dst = sys.argv[1], sys.argv[2]
    keep = {int(a) for a in sys.argv[3:]}
    data = bytearray(open(src, "rb").read())
    assert data[:4] == b"IMPM", f"{src}: not an IT module"
    ordnum, insnum = struct.unpack_from("<HH", data, 0x20)
    if not insnum:
        sys.exit(f"{src}: no instruments (sample mode) — nothing to solo")
    offs = struct.unpack_from("<%dI" % insnum, data, 0xC0 + ordnum)
    kept = []
    for i, off in enumerate(offs):
        if i + 1 in keep:
            kept.append(i + 1)
        else:
            data[off + 0x18] = 0
    unknown = keep - set(kept)
    if unknown:
        sys.exit(f"{src}: no such instrument(s): {sorted(unknown)}")
    open(dst, "wb").write(bytes(data))
    print(f"{dst}: kept ins {kept}, muted {insnum - len(kept)} of {insnum}")


if __name__ == "__main__":
    main()
