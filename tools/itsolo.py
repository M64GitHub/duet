#!/usr/bin/env python3
"""The gbv-solo probe — mute IT instruments (or samples) without touching a note.

Zeroes the global-volume byte of every slot NOT listed, so a polyphonic
module renders exactly one voice's material while every trigger, speed
change, NNA move and envelope runs on its original timeline — no pattern
surgery, both engines honor it.

TWO BANKS, and the FILE'S MODE picks which. The header's flag bit 2 is
"use instruments"; with it OFF the note column's numbers are SAMPLE
numbers and the instrument bank, even when the file carries one, is not
consulted by either engine. So:

  instrument mode  ->  IMPI GvL, offset 0x18 of each instrument header
  sample mode      ->  IMPS GvL, offset 0x11 of each sample header

(ITTECH.TXT gives both: "GvL: Global volume for instrument, ranges from
0->64" under each format's diagram.) The mode is PRINTED on every run —
soloing the wrong bank is a silent no-op, not an error, which is exactly
how a sample-mode file used to slip through: majestic.it carries 14
instrument headers it never uses, so the instrument path zeroed 14 bytes
and changed nothing (s147, T5).

Born in s32, where it isolated 1_channel_moog's pitch-envelope lead for
tools/wav_pitch.py; with tools/wav_level.py it audits the mix one voice
at a time. The sample path is s147's, and it is what makes the 20-odd
sample-mode leads in local/_leads/ bisectable at all.

  itsolo.py in.it out.it 2       # keep only slot 02
  itsolo.py in.it out.it 1 3     # keep 01 and 03

Slots are 1-based, as every tracker displays them.
"""
import struct
import sys

USE_INSTRUMENTS = 0x04  # header flag bit 2


def main():
    if len(sys.argv) < 4:
        print(__doc__)
        sys.exit(1)
    src, dst = sys.argv[1], sys.argv[2]
    keep = {int(a) for a in sys.argv[3:]}
    data = bytearray(open(src, "rb").read())
    assert data[:4] == b"IMPM", f"{src}: not an IT module"
    ordnum, insnum, smpnum = struct.unpack_from("<HHH", data, 0x20)
    (flags,) = struct.unpack_from("<H", data, 0x2C)

    if flags & USE_INSTRUMENTS:
        if not insnum:
            sys.exit(f"{src}: instrument mode but no instruments — nothing to solo")
        mode, num, base, gvl = "instrument", insnum, 0xC0 + ordnum, 0x18
    else:
        if not smpnum:
            sys.exit(f"{src}: sample mode but no samples — nothing to solo")
        mode, num, base, gvl = "sample", smpnum, 0xC0 + ordnum + 4 * insnum, 0x11

    offs = struct.unpack_from("<%dI" % num, data, base)
    kept = []
    for i, off in enumerate(offs):
        if i + 1 in keep:
            kept.append(i + 1)
        else:
            data[off + gvl] = 0
    unknown = keep - set(kept)
    if unknown:
        sys.exit(f"{src}: no such {mode}(s): {sorted(unknown)}")
    open(dst, "wb").write(bytes(data))
    print(f"{dst}: {mode} mode - kept {mode} {kept}, muted {num - len(kept)} of {num}")


if __name__ == "__main__":
    main()
