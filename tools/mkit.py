#!/usr/bin/env python3
"""mkit — minimal Impulse Tracker writer for authoring test/demo songs.

duetracker has a loader but no editor yet (that's M8); corpus songs that
need exact, reproducible content are generated here. Sample-mode IT only
(no instrument headers), uncompressed 8-bit PCM, full-mask pattern
packing (no RLE compression — loaders must accept it, ITTECH allows it).

Library use:
    s = Song("name", speed=6, tempo=125)
    k = s.add_sample("kick", kick())          # 1-based sample number
    p = s.pattern(rows=64)
    p.set(0, 0, note="C-5", ins=k)            # row, 0-based channel
    s.orders = [0]
    s.write("out.it")

CLI:
    python3 tools/mkit.py hybrid-demo out.it  # the M7 hybrid demo song
"""

import math
import random
import struct
import sys

NOTE_OFF = 255  # ===
NOTE_CUT = 254  # ^^^
NOTE_FADE = 253  # ~~~
SEMIS = {"C-": 0, "C#": 1, "D-": 2, "D#": 3, "E-": 4, "F-": 5,
         "F#": 6, "G-": 7, "G#": 8, "A-": 9, "A#": 10, "B-": 11}


def note_val(s):
    """'C-5' -> IT file note byte (0..119); OFF/CUT/FADE pass through."""
    if isinstance(s, int):
        return s
    u = s.upper()
    if u in ("OFF", "==="):
        return NOTE_OFF
    if u in ("CUT", "^^^"):
        return NOTE_CUT
    if u in ("FADE", "~~~"):
        return NOTE_FADE
    return int(u[2]) * 12 + SEMIS[u[:2]]


class Pattern:
    def __init__(self, rows):
        self.rows = rows
        self.cells = {}  # (row, chan) -> [note, ins, vol, fx, fxparam]

    def set(self, row, chan, note=None, ins=0, vol=None, fx=None):
        """fx: 'D0F' style — letter + two hex digits."""
        assert 0 <= row < self.rows and 0 <= chan < 64
        c = [None, 0, None, 0, 0]
        if note is not None:
            c[0] = note_val(note)
        c[1] = ins
        if vol is not None:
            c[2] = vol
        if fx:
            c[3] = ord(fx[0].upper()) - ord("A") + 1
            c[4] = int(fx[1:], 16)
        self.cells[(row, chan)] = c

    def pack(self):
        out = bytearray()
        for row in range(self.rows):
            for chan in range(64):
                c = self.cells.get((row, chan))
                if not c:
                    continue
                note, ins, vol, fx, fxp = c
                mask = 0
                data = bytearray()
                if note is not None:
                    mask |= 1
                    data.append(note)
                if ins:
                    mask |= 2
                    data.append(ins)
                if vol is not None:
                    mask |= 4
                    data.append(vol)
                if fx:
                    mask |= 8
                    data += bytes((fx, fxp))
                out.append(0x80 | (chan + 1))
                out.append(mask)
                out += data
            out.append(0)  # end of row
        return bytes(out)


class Song:
    def __init__(self, name, speed=6, tempo=125, gvol=128, mixvol=48):
        self.name = name.encode()[:25]
        self.speed = speed
        self.tempo = tempo
        self.gvol = gvol
        self.mixvol = mixvol
        self.samples = []  # (name, bytes, c5speed, vol, loop)
        self.patterns = []
        self.orders = []
        self.message = b""

    def add_sample(self, name, data, c5speed=8363, vol=64, loop=None):
        # data: iterable of signed ints -128..127 (converted at write time)
        self.samples.append((name.encode()[:25], list(data), c5speed, vol, loop))
        return len(self.samples)  # 1-based

    def pattern(self, rows=64):
        p = Pattern(rows)
        self.patterns.append(p)
        return p

    def write(self, path):
        orders = list(self.orders) + [255]  # terminating ---
        n_ord, n_smp, n_pat = len(orders), len(self.samples), len(self.patterns)

        hdr = bytearray(0xC0)
        hdr[0:4] = b"IMPM"
        hdr[4:4 + len(self.name)] = self.name
        struct.pack_into("<H", hdr, 0x1E, 4)  # pattern highlight
        struct.pack_into("<HHHH", hdr, 0x20, n_ord, 0, n_smp, n_pat)
        struct.pack_into("<HH", hdr, 0x28, 0x1402, 0x0200)  # cwtv, cmwt
        # flags: stereo | linear slides  (sample mode: no instruments bit)
        struct.pack_into("<HH", hdr, 0x2C, 0x0001 | 0x0008, 0)
        hdr[0x30] = self.gvol
        hdr[0x31] = self.mixvol
        hdr[0x32] = self.speed
        hdr[0x33] = self.tempo
        hdr[0x34] = 128  # pan separation
        for i in range(64):
            hdr[0x40 + i] = 32  # pan center
            hdr[0x80 + i] = 64  # channel vol

        pos = 0xC0 + n_ord + 4 * n_smp + 4 * n_pat
        body = bytearray()
        smp_offsets, pat_offsets = [], []

        smp_data_offsets = []
        for name, data, c5, vol, loop in self.samples:
            smp_offsets.append(pos + len(body))
            sh = bytearray(0x50)
            sh[0:4] = b"IMPS"
            sh[4:12] = b"mkit.smp"
            sh[0x11] = 64  # global vol
            flg = 1  # has data, 8-bit, uncompressed
            if loop:
                flg |= 16
            sh[0x12] = flg
            sh[0x13] = vol
            sh[0x14:0x14 + len(name)] = name
            sh[0x2E] = 1  # signed PCM
            struct.pack_into("<I", sh, 0x30, len(data))
            if loop:
                struct.pack_into("<II", sh, 0x34, loop[0], loop[1])
            struct.pack_into("<I", sh, 0x3C, c5)
            smp_data_offsets.append(len(body) + 0x48)  # patch later
            body += sh

        for p in self.patterns:
            pat_offsets.append(pos + len(body))
            packed = p.pack()
            body += struct.pack("<HH4x", len(packed), p.rows)
            body += packed

        for i, (name, data, c5, vol, loop) in enumerate(self.samples):
            struct.pack_into("<I", body, smp_data_offsets[i], pos + len(body))
            body += bytes((b + 256) % 256 for b in data)  # signed -> raw

        out = bytearray()
        out += hdr
        out += bytes(orders)
        for o in smp_offsets:
            out += struct.pack("<I", o)
        for o in pat_offsets:
            out += struct.pack("<I", o)
        out += body
        with open(path, "wb") as f:
            f.write(out)
        return len(out)


# ------------------------------------------------------- sample generators

def _env(t, rate):
    return math.exp(-t * rate)


def kick(length=4200, rate=8363):
    out = []
    phase = 0.0
    for i in range(length):
        t = i / rate
        f = 45 + 130 * math.exp(-t * 35)  # pitch sweep 175 -> 45 Hz
        phase += 2 * math.pi * f / rate
        out.append(int(110 * math.sin(phase) * _env(t, 14)))
    return out


def snare(length=5200, rate=8363, seed=0x5EED):
    rng = random.Random(seed)
    out = []
    phase = 0.0
    for i in range(length):
        t = i / rate
        phase += 2 * math.pi * 185 / rate
        tone = 0.45 * math.sin(phase) * _env(t, 30)
        nz = 0.75 * (rng.random() * 2 - 1) * _env(t, 17)
        out.append(int(110 * max(-1.0, min(1.0, tone + nz))))
    return out


def hat(length=1700, rate=8363, seed=0xC10):
    rng = random.Random(seed)
    out, prev = [], 0.0
    for i in range(length):
        t = i / rate
        n = rng.random() * 2 - 1
        hp = n - prev  # cheap high-pass
        prev = n
        out.append(int(95 * max(-1.0, min(1.0, hp)) * _env(t, 55)))
    return out


# ------------------------------------------------------------ demo songs

def hybrid_demo(path):
    """The M7 demo: PCM drums on channels 1-3, SID on channels 4-6.

    Play with:
      duetracker --sid-channels 4,5,6 hybrid-demo.it \
          bass-funkfil.swi brass-synth.swi bell-glassy.swi
    (SID ins column = 1-based index into the loaded .swi pool.)
    """
    s = Song("m7 hybrid demo", speed=6, tempo=125)
    k = s.add_sample("kick", kick())
    sn = s.add_sample("snare", snare())
    h = s.add_sample("hat", hat())

    p = s.pattern(rows=64)
    CH_KICK, CH_SNARE, CH_HAT = 0, 1, 2
    CH_BASS, CH_STAB, CH_BELL = 3, 4, 5  # --sid-channels 4,5,6

    for r in range(0, 64, 8):
        p.set(r, CH_KICK, note="C-5", ins=k)
    for r in (12, 28, 44, 60):
        p.set(r, CH_SNARE, note="C-5", ins=sn)
    for r in range(0, 64, 2):
        p.set(r, CH_HAT, note="C-6", ins=h, vol=48 if r % 4 else 26)

    # SID bass: 16-row funk figure x4 (bass-funkfil = pool ins 1).
    # BASSGUIT carries octave -36 — author three octaves up, like SW
    # composers do (G-6 sounds at ~98 Hz).
    figure = [(0, "G-6"), (3, "G-6"), (6, "A#6"), (8, "OFF"),
              (10, "G-6"), (12, "F-6"), (14, "A#6")]
    for base in range(0, 64, 16):
        for off, n in figure:
            p.set(base + off, CH_BASS, note=n, ins=1 if off == 0 else 0)
    # last figure walks up instead
    p.set(60, CH_BASS, note="C-7")
    p.set(62, CH_BASS, note="D-7")

    # SID stabs (brass-synth = pool ins 2), held 3 rows
    for r, n in ((4, "D-5"), (20, "D#5"), (36, "D-5"), (52, "F-5")):
        p.set(r, CH_STAB, note=n, ins=2)
        p.set(r + 3, CH_STAB, note="OFF")

    # SID bell answers in the second half (bell-glassy = pool ins 3)
    for r, n in ((32, "G-5"), (36, "A#5"), (40, "D-6"), (44, "A#5"),
                 (48, "G-5"), (54, "F-5"), (58, "G-5")):
        p.set(r, CH_BELL, note=n, ins=3)
    p.set(62, CH_BELL, note="OFF")

    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def co_demo(path):
    """The M8 co-playback demo: PCM drums that ride along SID-Wizard's
    'Feel The Conga Beat' (tests/corpus/swm/congabeat.swm).

    congabeat runs single-tempo 6 (6 player calls per row); the IT side
    at speed 6 / 125 BPM makes every tracker tick a bit-authentic 50 Hz
    player call, so both songs share the same row grid — 32-row
    patterns, beat = 4 rows, and the backbeat lands on the congas.

      duetracker tests/corpus/coplay/co-demo.zon
    """
    # mixvol 112: the drums sit next to a full-level 3-voice SID tune
    s = Song("m8 co-play drums", speed=6, tempo=125, mixvol=112)
    k = s.add_sample("kick", kick())
    sn = s.add_sample("snare", snare())
    h = s.add_sample("hat", hat())

    a = s.pattern(rows=32)  # 32 rows = one congabeat pattern
    for r in range(0, 32, 8):
        a.set(r, 0, note="C-5", ins=k)  # kick on beats 1/3/5/7
    for r in range(4, 32, 8):
        a.set(r, 1, note="C-5", ins=sn, vol=52)  # snare backbeat
    for r in range(0, 32, 2):
        a.set(r, 2, note="C-6", ins=h, vol=44 if r % 4 else 24)

    b = s.pattern(rows=32)  # fill variant: kick pickup + snare roll
    b.cells = dict(a.cells)
    b.set(26, 0, note="C-5", ins=k)
    for i, r in enumerate((28, 29, 30, 31)):
        b.set(r, 1, note="C-5", ins=sn, vol=28 + i * 12)

    s.orders = [0, 0, 0, 1] * 4  # ~61 s before the IT side ends
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def co3_demo(path):
    """The session-12 demo: the DUET shape with SD FX EXECUTING — the
    third 'both worlds together' demo (co-demo/co2 = co-play with an
    SWM; co3 = the native home: IT + .swi pool + SD columns speaking
    the SW-in-IT dialect).

      duetracker tests/corpus/coplay/co3-demo.zon

    SID pool (the .zon lists them in this order): 1 bass-funkfil,
    2 brass-synth, 3 bell-glassy, 4 arp-major. mkit fx letters ARE the
    dialect bytes (A=$01.. so C=big-FX $03 tone porta, K=$0B filter
    jump, L=$0C arp speed, M=$0D detune, V=$16 vib type, W=$17 = the
    small-FX escape with the small byte in the param; SD3 = IT SDx,
    the sanctioned time-family crossover). ins column: $3F = legato,
    $5x = sustain small-FX (the echo trick), plain = pool select.
    """
    s = Song("co3 sd fx duet", speed=6, tempo=125, mixvol=96)
    k = s.add_sample("kick", kick())
    sn = s.add_sample("snare", snare())
    h = s.add_sample("hat", hat())
    KICK, SNARE, HAT, BASS, BRASS, BELL = 0, 1, 2, 3, 4, 5

    # ---- P0: INTRO — bell alone, drums assemble, bass takes the stage
    a = s.pattern(rows=64)
    for r in range(0, 16, 4):
        a.set(r, HAT, note="C-6", ins=h, vol=28)
    for r in range(16, 64, 2):
        a.set(r, HAT, note="C-6", ins=h, vol=44 if r % 4 == 0 else 24)
    for r in (16, 24, 32, 40, 48, 56):
        a.set(r, KICK, note="C-5", ins=k)
    for r in (44, 60):
        a.set(r, SNARE, note="C-5", ins=sn, vol=52)
    # lonely glass bell with a vibrato swell (H = big-FX $08 amp+rate)
    a.set(8, BELL, note="G-5", ins=3)
    a.set(10, BELL, fx="H64")
    a.set(15, BELL, note="OFF")
    a.set(24, BELL, note="A#5", ins=3)
    a.set(26, BELL, fx="H64")
    a.set(30, BELL, note="OFF")
    # bass enters: the porta figure (C = tone portamento, glides live)
    for base in (32, 48):
        a.set(base, BASS, note="G-6", ins=1 if base == 32 else 0)
        a.set(base + 3, BASS, note="G-6")
        a.set(base + 6, BASS, note="A#6", fx="C08")  # glide up...
        a.set(base + 10, BASS, note="G-6", fx="C08")  # ...and back
        a.set(base + 14, BASS, note="OFF")
    a.set(62, BASS, note="A#5", fx="A28")  # slide-up riser into P1
    # brass teases the stab
    a.set(56, BRASS, note="D-5", ins=2)
    a.set(59, BRASS, note="OFF")

    # ---- P1: THE GROOVE — every voice carries a legible FX story
    b = s.pattern(rows=64)
    for r in range(0, 64, 8):
        b.set(r, KICK, note="C-5", ins=k)
    for r in (12, 28, 44, 60):
        b.set(r, SNARE, note="C-5", ins=sn, vol=52)
    for r in range(0, 64, 2):
        b.set(r, HAT, note="C-6", ins=h, vol=44 if r % 4 == 0 else 24)
    # bass: the figure x4 — glides, a noise rip, filter wahs MID-GLIDE
    # (a fresh note restarts the filter table anyway — the K re-slam is
    # only an audible statement on rows without a note)
    for base in (0, 16, 32, 48):
        first = 1 if base == 0 else 0
        b.set(base, BASS, note="G-6", ins=first)
        b.set(base + 3, BASS, note="G-6")
        up = "C04" if base == 16 else "C08"  # one slower, darker glide
        b.set(base + 6, BASS, note="A#6" if base != 16 else "D#6", fx=up)
        b.set(base + 10, BASS, note="G-6", fx="C08")
        b.set(base + 14, BASS, note="OFF")
    b.set(56, BASS, fx="K00")  # filter table re-slam WHILE gliding...
    b.set(60, BASS, fx="K00")  # ...the porta+wah combo only FX can do
    b.set(62, BASS, note="A#5", fx="A28")  # the riser hook
    # brass: stabs, the SUSTAIN ECHO (ins $5x), the LEGATO run (ins $3F)
    b.set(4, BRASS, note="D-5", ins=2)
    b.set(7, BRASS, note="OFF")
    b.set(20, BRASS, note="D#5", ins=2)
    b.set(22, BRASS, ins=0x41)  # $4x waveform small-FX: the held pulse
    #   stab ducks to TRIANGLE for a row — the harmonics collapse
    b.set(23, BRASS, note="OFF")
    b.set(36, BRASS, note="D-5", ins=2)  # the call...
    b.set(38, BRASS, note="D-5", ins=0x5A)  # ...and the fading echoes
    b.set(40, BRASS, note="D-5", ins=0x57)
    b.set(42, BRASS, note="D-5", ins=0x54)
    b.set(44, BRASS, note="OFF")
    b.set(52, BRASS, note="C-5", ins=2)  # legato slur, rising
    b.set(54, BRASS, note="D-5", ins=0x3F)
    b.set(56, BRASS, note="F-5", ins=0x3F)
    b.set(58, BRASS, note="G-5", ins=0x3F)
    b.set(60, BRASS, note="A#5", ins=0x3F)
    b.set(62, BRASS, note="OFF")
    # bell: vibrato workshop + the SDx push
    b.set(8, BELL, note="D-6", ins=3)
    b.set(10, BELL, fx="H64")  # vibrato in (early: the bell RINGS out)
    b.set(12, BELL, fx="W9C")  # ...rate only, doubled (small $9C)
    b.set(15, BELL, note="OFF")
    b.set(24, BELL, note="A#5", ins=3)
    b.set(26, BELL, fx="H85")  # deeper, slower
    b.set(31, BELL, note="OFF")
    b.set(40, BELL, note="D-6", ins=3, fx="SD3")  # IT SDx: 60 ms push
    b.set(43, BELL, note="OFF")
    b.set(56, BELL, note="G-5", ins=3)
    b.set(57, BELL, fx="H63")  # vibrato while the strike is loud...
    b.set(59, BELL, fx="V20")  # ...then the TYPE morph mid-swing ($16)
    b.set(62, BELL, note="OFF")

    # ---- P2: BREAKDOWN — three spotlights, then the drive back up
    c = s.pattern(rows=64)
    c.set(0, KICK, note="C-5", ins=k)
    for r in range(0, 48, 4):
        c.set(r, HAT, note="C-6", ins=h, vol=22)
    for r in (48, 52, 56, 60):
        c.set(r, KICK, note="C-5", ins=k)
    for r in range(48, 64, 2):
        c.set(r, HAT, note="C-6", ins=h, vol=40 if r % 4 == 0 else 22)
    for i, r in enumerate((60, 61, 62, 63)):
        c.set(r, SNARE, note="C-5", ins=sn, vol=28 + i * 12)
    # bass spotlight: the long ladder climbs an octave, then the FALL
    c.set(0, BASS, note="G-6", ins=1)
    c.set(2, BASS, note="D-7", fx="C06")
    c.set(6, BASS, note="G-7", fx="C05")
    c.set(10, BASS, note="D-7", fx="C03")
    c.set(14, BASS, fx="B20")  # fall off the cliff (slide down)
    c.set(18, BASS, note="OFF")
    # brass spotlight: slow-attack swell (small $2A), legato ladder,
    # instant vibrato (small $84 — amp now, rate from the instrument)
    c.set(16, BRASS, note="D-5", ins=2, fx="W2A")
    c.set(20, BRASS, note="F-5", ins=0x3F)
    c.set(23, BRASS, note="G-5", ins=0x3F)
    c.set(26, BRASS, note="A#5", ins=0x3F)
    c.set(28, BRASS, fx="W84")
    c.set(30, BRASS, fx="B18")  # brass fall
    c.set(32, BRASS, note="OFF")
    # arp spotlight: SD06 SWITCHES INSTRUMENT (pool 4), arp-speed play,
    # a detune warble — restored on the way out (detune persists!)
    c.set(32, BELL, note="C-6", ins=4)
    c.set(36, BELL, fx="L06")  # lazy roll
    c.set(40, BELL, fx="L01")  # sparkle
    c.set(42, BELL, note="F-5", ins=4)
    c.set(44, BELL, fx="L04")
    c.set(46, BELL, fx="M10")  # tape-warble detune...
    c.set(47, BELL, note="OFF", fx="M00")  # ...cleaned up at the off
    # bass returns: glides with mid-glide filter wahs, riser reprise
    c.set(48, BASS, note="G-6", ins=1)
    c.set(50, BASS, note="G-6")
    c.set(52, BASS, note="A#6", fx="C08")
    c.set(54, BASS, fx="K00")  # wah inside the glide
    c.set(56, BASS, note="G-6", fx="C08")
    c.set(58, BASS, fx="K00")
    c.set(60, BASS, note="F-6", fx="C06")
    c.set(62, BASS, note="A#5", fx="A28")

    s.orders = [0, 1, 2, 1]  # ~31 s
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "hybrid-demo":
        hybrid_demo(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "co-demo":
        co_demo(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "co3-demo":
        co3_demo(sys.argv[2])
        return
    print(__doc__)
    sys.exit(1)


if __name__ == "__main__":
    main()
