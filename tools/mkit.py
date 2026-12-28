#!/usr/bin/env python3
"""mkit — minimal Impulse Tracker writer for authoring test/demo songs.

Corpus songs that need exact, reproducible content are generated here —
a second, independent implementation of the format, so a misreading
shared by DUET's loader and writer cannot hide inside a round trip.
Uncompressed 8-bit
PCM, full-mask pattern packing (no RLE compression — loaders must accept
it, ITTECH allows it). Since I.2a it also authors INSTRUMENT-MODE files:
2.x IMPI blocks (554 bytes, ITTECH-nominal — 4 trailing wasted bytes),
all three envelopes, note maps, NNA/DCT/DCA. Adding an instrument sets
header flags bit 0x04; a song with none is byte-identical to what mkit
wrote before instruments existed.

mkit is deliberately a SECOND implementation of the format (the Zig
loader/writer being the first): tests/corpus/inst/semantics.it authored
here and parsed there is the cross-check a write(load(f)) round trip
cannot provide.

Library use:
    s = Song("name", speed=6, tempo=125)
    k = s.add_sample("kick", kick())          # 1-based sample number
    i = s.add_instrument(Instrument("lead", sample=k,
            vol_env=Env([(0, 64), (100, 0)])))  # 1-based instrument
    p = s.pattern(rows=64)
    p.set(0, 0, note="C-5", ins=i)            # row, 0-based channel
    s.orders = [0]
    s.write("out.it")

CLI:
    python3 tools/mkit.py hybrid-demo out.it  # the M7 hybrid demo song
    python3 tools/mkit.py inst-corpus tests/corpus/inst  # I.2a corpus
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


# M33 — DUET's four SEND commands, as `it/format.zig` declares them:
# a DELAY · b REVERB · c CHORUS · d DRIVE. THREE bytes past Z are free
# ($1C is OpenMPT's smooth MIDI macro and $1D a live command there —
# measured, see the format), so a byte carries a PAIR and the
# parameter's bit 7 picks the half. $1F is held in reserve.
DUET_SEND_FX = {"a": (0x1B, 0x00), "b": (0x1B, 0x80),
                "c": (0x1E, 0x00), "d": (0x1E, 0x80)}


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


# new note actions / duplicate checks (ITTECH instrument bytes)
NNA_CUT, NNA_CONTINUE, NNA_OFF, NNA_FADE = 0, 1, 2, 3
DCT_OFF, DCT_NOTE, DCT_SAMPLE, DCT_INS = 0, 1, 2, 3
DCA_CUT, DCA_OFF, DCA_FADE = 0, 1, 2


class Env:
    """One IT envelope (82 bytes on disk).

    points: [(tick, value)] — tick 0 first, ticks strictly increasing,
    max 25 nodes. Values: volume 0..64, pan/pitch -32..+32.
    loop / sus: (begin_node, end_node) index pairs or None. carry: a new
    note continues the envelope instead of restarting it. filt marks the
    pitch envelope as a filter envelope (bit 7).
    An Env with points is ON; Env() is the disabled empty envelope.
    """

    def __init__(self, points=None, loop=None, sus=None, carry=False,
                 filt=False, on=None):
        self.points = list(points or [])
        assert len(self.points) <= 25
        self.loop = loop
        self.sus = sus
        self.carry = carry
        self.filt = filt
        # `on=False` keeps the nodes and clears bit 0: an envelope DRAWN
        # but switched off in the instrument, which `S78`/`S7A`/`S7C`
        # turn on per note (s158, XXVII.b — the s78-env-on file)
        self.on = (bool(self.points) if on is None else on)

    def pack(self):
        b = bytearray(82)
        flg = 0
        if self.on:
            flg |= 1
        if self.loop is not None:
            flg |= 2
        if self.sus is not None:
            flg |= 4
        if self.carry:
            flg |= 8
        if self.filt:
            flg |= 128
        b[0] = flg
        b[1] = max(len(self.points), 2)
        if self.loop is not None:
            b[2], b[3] = self.loop
        if self.sus is not None:
            b[4], b[5] = self.sus
        for i, (tick, val) in enumerate(self.points):
            b[6 + 3 * i] = (val + 256) % 256  # value byte FIRST (i8)...
            struct.pack_into("<H", b, 7 + 3 * i, tick)  # ...then the tick
        return bytes(b)


class Instrument:
    """One IT 2.x instrument (IMPI, 554 bytes on disk).

    sample: 1-based default sample — the whole note map points at it
    (override ranges with map_range). fadeout is in FILE units (0..256;
    the loader keeps it <<5, and 128 fades a full-volume note out in
    8 ticks). dfp: 0..64 pans (bit 7 CLEAR = use); default is
    0x80|32 = don't use. ifc/ifr: raw filter bytes (bit 7 = enabled).
    """

    def __init__(self, name, sample=1, nna=NNA_CUT, dct=DCT_OFF,
                 dca=DCA_CUT, fadeout=0, pps=0, ppc=60, gbv=128,
                 dfp=0x80 | 32, rv=0, rp=0, ifc=0, ifr=0, mch=0, mpr=0,
                 midibnk=0, filename=b"", vol_env=None, pan_env=None,
                 pitch_env=None):
        self.name = name.encode()[:25]
        self.filename = filename[:12]
        self.nna, self.dct, self.dca = nna, dct, dca
        self.fadeout = fadeout
        self.pps, self.ppc = pps, ppc
        self.gbv, self.dfp = gbv, dfp
        self.rv, self.rp = rv, rp
        self.ifc, self.ifr = ifc, ifr
        self.mch, self.mpr, self.midibnk = mch, mpr, midibnk
        self.vol_env = vol_env or Env()
        self.pan_env = pan_env or Env()
        self.pitch_env = pitch_env or Env()
        self.note_map = [(n, sample) for n in range(120)]

    def map_range(self, lo, hi, sample, transpose=0):
        """Map written notes lo..hi (inclusive, 'C-5' or 0..119) to a
        sample, sounding transposed by `transpose` semitones."""
        lo, hi = note_val(lo), note_val(hi)
        for n in range(lo, hi + 1):
            self.note_map[n] = (max(0, min(119, n + transpose)), sample)

    def pack(self):
        b = bytearray(554)
        b[0:4] = b"IMPI"
        b[4:4 + len(self.filename)] = self.filename
        b[0x11] = self.nna
        b[0x12] = self.dct
        b[0x13] = self.dca
        struct.pack_into("<H", b, 0x14, self.fadeout)
        struct.pack_into("<b", b, 0x16, self.pps)
        b[0x17] = self.ppc
        b[0x18] = self.gbv
        b[0x19] = self.dfp
        b[0x1A] = self.rv
        b[0x1B] = self.rp
        struct.pack_into("<H", b, 0x1C, 0x0214)  # tracker version
        b[0x20:0x20 + len(self.name)] = self.name
        b[0x3A] = self.ifc
        b[0x3B] = self.ifr
        b[0x3C] = self.mch
        b[0x3D] = self.mpr
        struct.pack_into("<H", b, 0x3E, self.midibnk)
        for i, (note, smp) in enumerate(self.note_map):
            b[0x40 + 2 * i] = note
            b[0x41 + 2 * i] = smp
        b[0x130:0x182] = self.vol_env.pack()
        b[0x182:0x1D4] = self.pan_env.pack()
        b[0x1D4:0x226] = self.pitch_env.pack()
        return bytes(b)  # 0x226..0x229 stay zero: ITTECH's 4 wasted bytes


class Pattern:
    def __init__(self, rows):
        self.rows = rows
        self.cells = {}  # (row, chan) -> [note, ins, vol, fx, fxparam]

    def set(self, row, chan, note=None, ins=0, vol=None, fx=None):
        """fx: 'D0F' style — letter + two hex digits.

        CASE MATTERS for a-d: lowercase is DUET's own SEND family (M33,
        the four effect bytes past Z that no other tracker spells), and
        uppercase is IT's A..D. That is exactly what the grid draws.
        """
        assert 0 <= row < self.rows and 0 <= chan < 64
        c = [None, 0, None, 0, 0]
        if note is not None:
            c[0] = note_val(note)
        c[1] = ins
        if vol is not None:
            c[2] = vol
        if fx:
            send = DUET_SEND_FX.get(fx[0])
            if send:
                c[3], pair = send
                c[4] = pair | min(int(fx[1:], 16), 100)
            else:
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
    def __init__(self, name, speed=6, tempo=125, gvol=128, mixvol=48,
                 stereo=True, pan_sep=128, linear=True, old_effects=False):
        self.name = name.encode()[:25]
        # THE HEADER'S OLD EFFECTS FLAG (s165, XXVII.f): ITTECH, Flags bit
        # 4 "On = Old Effects, Off = IT Effects" — the switch tremor's +1
        # (ITTECH.TXT:858) and the vibrato depth's doubling hang on.
        self.old_effects = old_effects
        # THE HEADER'S LINEAR-SLIDES FLAG (s161, XXVII): ITTECH, Flags bit
        # 3 "On = Linear slides, Off = Amiga slides". `linear=False` writes
        # an Amiga-slides file; the default is what mkit always wrote.
        self.linear = linear
        self.speed = speed
        self.tempo = tempo
        self.gvol = gvol
        self.mixvol = mixvol
        # THE HEADER'S STEREO FLAG (s153, C7). ITTECH, Flags: "Bit 0:
        # On = Stereo, Off = Mono", and that is the WHOLE of what
        # either document says about it. mkit hardcoded it ON for 152
        # sessions, so tests/corpus/ had no mono-flagged file at all —
        # which is how C7's defect survived. `stereo=False` clears it.
        # THE PAN SEPARATION (0x34) is the other knob a pan probe
        # wants: 128 is full (the default every tracker writes), 0
        # collapses every channel to centre.
        self.stereo = stereo
        self.pan_sep = pan_sep
        # THE HEADER'S CHANNEL PAN (ITTECH, Chnl Pan): "0 (absolute
        # left) to 64 (absolute right). 32 = central pan, 100 =
        # Surround sound. +128 = disabled channel".
        self.chan_pan = [32] * 64
        self.samples = []  # (name, bytes, c5speed, vol, loop, dfp)
        self.instruments = []  # Instrument objects; any -> flags |= 0x04
        self.patterns = []
        self.orders = []
        self.message = b""
        # THE EMBEDDED MIDI CONFIGURATION (ITTECH, Flags bit 7 and Special
        # bit 3): ITMIDI.CFG's own layout, 153 strings of 32 bytes each: 9
        # global messages, SF0-SFF, Z80-ZFF. Here a dict of slot -> text,
        # a slot nobody names stays empty; None writes no block. `history`
        # is the edit history in front of it (Special bit 1): a count and
        # eight bytes an entry, which a reader has to step over.
        self.midi_cfg = None
        self.history = []  # 8-byte entries

    def add_sample(self, name, data, c5speed=8363, vol=64, loop=None,
                   dfp=0, vib=None, gvl=64, bits=8, pingpong=False,
                   sus=None, sus_pingpong=False):
        # data: iterable of signed ints — -128..127 at bits=8 (the
        # default, what every caller before s107 wrote), -32768..32767
        # at bits=16. dfp: sample default pan — bit 7 SET = use (the
        # inverse of the instrument byte), value 0..64. vib: sample
        # AUTO-VIBRATO (ViS speed 0-64, ViD depth 0-32 in FINE slide
        # units = 1/64 semitone each, ViR sweep — 1/256th-depth units
        # added per tick until full, ViT type 0=sine 1=rampdown
        # 2=square 3=random).
        #
        # 16-BIT IS FOR WAVETABLES (s107). A DUSK table is read as
        # frames of an oscillator, so 8-bit quantization is not tape
        # hiss down at -48 dB — it is a step pattern that repeats every
        # cycle, which the ear hears as a fixed buzz riding the note.
        #
        # THE OTHER THREE LOOP KINDS (s147, T7). ITTECH's sample Flg
        # carries four loop bits, not one: 16 use loop, 32 use sustain
        # loop, 64 ping-pong loop, 128 ping-pong sustain loop. mkit
        # wrote only the first for 147 sessions, so tests/corpus/ had
        # no file of any other kind — which is how S9E/S9F PLAY
        # BACKWARD went unnoticed. `pingpong` makes `loop` bidi, `sus`
        # is (begin, end) for the sustain loop and `sus_pingpong`
        # makes THAT one bidi.
        assert bits in (8, 16)
        self.samples.append(
            (name.encode()[:25], list(data), c5speed, vol, loop, dfp,
             vib or (0, 0, 0, 0), gvl, bits, pingpong, sus, sus_pingpong))
        return len(self.samples)  # 1-based

    def add_instrument(self, ins):
        self.instruments.append(ins)
        return len(self.instruments)  # 1-based

    def pattern(self, rows=64):
        p = Pattern(rows)
        self.patterns.append(p)
        return p

    def write(self, path):
        orders = list(self.orders) + [255]  # terminating ---
        n_ord, n_smp, n_pat = len(orders), len(self.samples), len(self.patterns)
        n_ins = len(self.instruments)

        hdr = bytearray(0xC0)
        hdr[0:4] = b"IMPM"
        hdr[4:4 + len(self.name)] = self.name
        struct.pack_into("<H", hdr, 0x1E, 4)  # pattern highlight
        struct.pack_into("<HHHH", hdr, 0x20, n_ord, n_ins, n_smp, n_pat)
        struct.pack_into("<HH", hdr, 0x28, 0x0214, 0x0200)  # cwtv, cmwt (IT 2.14)
        # flags: stereo | linear slides; any instrument = instrument mode
        flags = ((0x0008 if self.linear else 0) | (0x0001 if self.stereo else 0)
                 | (0x0004 if n_ins else 0) | (0x0010 if self.old_effects else 0))
        special = 0
        extra = b""  # between the parapointers and the first block
        if self.history:
            special |= 2
            extra += struct.pack("<H", len(self.history)) + b"".join(self.history)
        if self.midi_cfg is not None:
            flags |= 128
            special |= 8
            extra += b"".join(self.midi_cfg.get(i, "").encode().ljust(32, b"\0")
                              for i in range(9 + 16 + 128))
        struct.pack_into("<HH", hdr, 0x2C, flags, special)
        hdr[0x30] = self.gvol
        hdr[0x31] = self.mixvol
        hdr[0x32] = self.speed
        hdr[0x33] = self.tempo
        hdr[0x34] = self.pan_sep  # pan separation
        for i in range(64):
            hdr[0x40 + i] = self.chan_pan[i]
            hdr[0x80 + i] = 64  # channel vol

        pos = 0xC0 + n_ord + 4 * (n_ins + n_smp + n_pat) + len(extra)
        body = bytearray()
        ins_offsets, smp_offsets, pat_offsets = [], [], []

        for ins in self.instruments:
            ins_offsets.append(pos + len(body))
            body += ins.pack()

        smp_data_offsets = []
        for (name, data, c5, vol, loop, dfp, vib, gvl, bits,
             pingpong, sus, sus_pp) in self.samples:
            smp_offsets.append(pos + len(body))
            sh = bytearray(0x50)
            sh[0:4] = b"IMPS"
            sh[4:12] = b"mkit.smp"
            sh[0x11] = gvl  # global vol
            flg = 1  # has data, uncompressed
            if bits == 16:
                flg |= 2
            if loop:
                flg |= 16
                if pingpong:
                    flg |= 64
            if sus:
                flg |= 32
                if sus_pp:
                    flg |= 128
            sh[0x12] = flg
            sh[0x13] = vol
            sh[0x14:0x14 + len(name)] = name
            sh[0x2E] = 1  # signed PCM
            sh[0x2F] = dfp  # default pan (bit 7 SET = use)
            struct.pack_into("<I", sh, 0x30, len(data))
            if loop:
                struct.pack_into("<II", sh, 0x34, loop[0], loop[1])
            if sus:
                struct.pack_into("<II", sh, 0x40, sus[0], sus[1])
            struct.pack_into("<I", sh, 0x3C, c5)
            sh[0x4C], sh[0x4D], sh[0x4E], sh[0x4F] = vib
            smp_data_offsets.append(len(body) + 0x48)  # patch later
            body += sh

        for p in self.patterns:
            pat_offsets.append(pos + len(body))
            packed = p.pack()
            body += struct.pack("<HH4x", len(packed), p.rows)
            body += packed

        for i, smp in enumerate(self.samples):
            data, bits = smp[1], smp[8]
            struct.pack_into("<I", body, smp_data_offsets[i], pos + len(body))
            if bits == 16:
                body += b"".join(struct.pack("<h", v) for v in data)
            else:
                body += bytes((b + 256) % 256 for b in data)  # signed -> raw

        out = bytearray()
        out += hdr
        out += bytes(orders)
        for o in ins_offsets:
            out += struct.pack("<I", o)
        for o in smp_offsets:
            out += struct.pack("<I", o)
        for o in pat_offsets:
            out += struct.pack("<I", o)
        out += extra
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


def hat(length=1700, rate=8363, seed=0xC10, decay=55):
    """decay 55 = the closed tick; a small decay + a longer buffer is
    the open hat (the acid demo rides both off one generator)."""
    rng = random.Random(seed)
    out, prev = [], 0.0
    for i in range(length):
        t = i / rate
        n = rng.random() * 2 - 1
        hp = n - prev  # cheap high-pass
        prev = n
        out.append(int(95 * max(-1.0, min(1.0, hp)) * _env(t, decay)))
    return out


def tone(period=32, cycles=260, amp=95):
    """Looped sine — the sustaining pad the instrument tests ride on.
    period 32 @ c5speed 8363 sounds ~261 Hz (C-5); loop the whole thing
    (whole periods, so the seam is silent)."""
    return [int(amp * math.sin(2 * math.pi * i / period))
            for i in range(period * cycles)]


def tri(period=32, cycles=260, amp=95):
    """Looped triangle — the second timbre for note-map splits."""
    out = []
    for i in range(period * cycles):
        ph = (i % period) / period
        v = 4 * ph - 1 if ph < 0.5 else 3 - 4 * ph
        out.append(int(amp * v))
    return out


def sawtone(period=64, cycles=700, amp=100):
    """Looped sawtooth — harmonics all the way up, so a lowpass has
    something to take away (the FILTER corpus rides on this; a sine
    cannot show a cutoff). period 64 @ 8363 sounds ~130 Hz."""
    out = []
    for _ in range(cycles):
        for i in range(period):
            out.append(int(-amp + (2 * amp * i) / period))
    return out


# ------------------------------------------------------------ demo songs

def hybrid_demo(path):
    """The M7 demo: PCM drums on channels 1-3, SID on channels 4-6.

    Play with:
      duet --sid-channels 4,5,6 hybrid-demo.it \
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


def bounce_voices(path):
    """M39's bounce fixture: three SD voices a listener cannot confuse.

    duet tests/corpus/hybrid/bounce-voices.zon — home-channel chip
    (SD 1:1..1:3), one plain patch on every voice: 1:1 plays LOW C-4s,
    1:2 HIGH C-7s on the off-beats, 1:3 stays EMPTY, and a kick walks
    CH01. Mark one voice and ^B: the bounce must carry that voice
    alone — and a 1:3 solo must be SILENCE (the s104 born-gated pin:
    before the gate-latch prime, the other two voices sang a whole
    render chunk plus their release tails into it).
    """
    s = Song("m39 bounce voices", speed=6, tempo=125)
    k = s.add_sample("kick", kick())

    p = s.pattern(rows=16)
    for r in range(0, 16, 4):
        p.set(r, 0, note="C-5", ins=k)  # CH01 — the IT side's own mask
    for r in (0, 8):
        p.set(r, 52, note="C-4", ins=1)  # SD 1:1 — the LOW voice
    for r in (2, 6, 10, 14):
        p.set(r, 53, note="C-7", ins=1)  # SD 1:2 — the HIGH voice
    # SD 1:3 (channel 55) stays EMPTY on purpose — the silence pin

    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def send_demo(path):
    """M33 THE SENDS FROM THE GRID: one voice, one send, written twice.

    Channel 1 holds a long tone; channel 2 holds the SAME tone with the
    REVERB send opened to 100 at row 0 and shut at row 32 — so the two
    halves of one render are the A/B, and no second file is needed.

    Play with:  duet tests/corpus/sends.zon   (the .zon arms the reverb)
    """
    s = Song("m33 send automation", speed=6, tempo=125)
    tn = s.add_sample("tone", tone(period=48, cycles=900))

    p = s.pattern(rows=64)
    DRY, WET = 0, 1
    for r in (0, 32):
        p.set(r, DRY, note="C-5", ins=tn)
    # the send OPENS on the first half and SHUTS on the second
    p.set(0, WET, note="C-5", ins=tn, fx="b64")   # SEND B -> REVERB, $64 = 100
    p.set(32, WET, note="C-5", ins=tn, fx="b00")  # ... and back to nothing
    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def dust_strips(path):
    """XIII.b+ THE SYN STRIPS: two DUST slots, so there is something to
    balance.

    SYN1 (channel 49) holds a low two-bar line, SYN2 (channel 50) answers
    an octave up on the off-beats — the two never land on the same row,
    so which strip is which is audible before a knob is touched. The
    `.zon` beside it (tests/corpus/dust/dust-strips.zon) is the mix: one
    slot placed left with its fader down, the other right.

    Play with:  duet tests/corpus/dust/dust-strips.zon   (then F12 -> the
    console, ALT+RIGHT twice to reach THE SYNTHS)
    """
    s = Song("xiii.b+ syn strips", speed=6, tempo=125)
    p = s.pattern(rows=32)
    SYN1, SYN2 = 48, 49  # the FIXED HOME, 0-based: channels 49 and 50
    low = ["C-3", "C-3", "D#3", "G-3"]
    for i, n in enumerate(low):
        p.set(i * 8, SYN1, note=n, ins=1)  # D01, the default patch
    for i, n in enumerate(["G-4", "A#4", "G-4", "D-5"]):
        p.set(i * 8 + 4, SYN2, note=n, ins=2)  # D02
    p.set(31, SYN1, note="===")
    p.set(31, SYN2, note="===")
    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def dusk_strips(path):
    """XIV.b+ THE STRIPS: two DUSK slots, so there is something to
    balance — dust-strips' shape one bank over, with the pot a BALANCE.

    DUSK1 (channel 41) holds a low two-bar line on K01, DUSK2 (channel
    42) answers an octave up on the off-beats — the two never land on
    the same row, so which strip is which is audible before a knob is
    touched. The `.zon` beside it (tests/corpus/dusk/dusk-strips.zon,
    v6) is the mix: DUSK1 balanced left with its fader down and a low
    shelf, DUSK2 balanced right feeding the delay.

    Play with:  duet tests/corpus/dusk/dusk-strips.zon   (then F12 ->
    the console, ALT+RIGHT to reach THE DUSK SYNTHS)
    """
    s = Song("xiv.b+ dusk strips", speed=6, tempo=125)
    p = s.pattern(rows=32)
    DUSK1, DUSK2 = 40, 41  # THE FIXED HOME, 0-based: channels 41 and 42
    for i, n in enumerate(["C-3", "C-3", "D#3", "G-3"]):
        p.set(i * 8, DUSK1, note=n, ins=1)  # K01, the default patch
    for i, n in enumerate(["G-4", "A#4", "G-4", "D-5"]):
        p.set(i * 8 + 4, DUSK2, note=n, ins=2)  # K02
    # both release early enough that the ~204 ms tails complete inside
    # the render — the file ends in true silence (the corpus law)
    p.set(28, DUSK1, note="===")
    p.set(28, DUSK2, note="===")
    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def dusk_first(path):
    """XIV.a THE SLOT + THE VOICE: DUSK's first corpus file — two slots
    on the built-in morph table, so the letter is audible in one listen.

    DUSK1 (channel 41) walks a line on K01 (AFTERGLOW, morph 0 = the
    saw): the notes OVERLAP through their ~204 ms release tails — the
    note-instance pool is the audible fact — then a `===` lets one ring
    and a `^^^` proves the cut beats a tail. DUSK2 (channel 42) holds
    two long notes on K02, which the `.zon` beside it dials to morph
    65% (into the pulse>sine half of the built-in table), a slow-attack
    pad ADSR (A9C6: 500 ms swell, 204 ms tail completing inside the render) and LEVEL 48 — every letter-a knob on the wire.

    The `.zon` (tests/corpus/dusk/dusk-first.zon) is v4: a pre-XIV
    build REFUSES it by version (A40's gate — the refusal IS the A/B).

    Play with:  duet tests/corpus/dusk/dusk-first.zon
    """
    s = Song("xiv.a dusk first", speed=6, tempo=125)
    p = s.pattern(rows=32)
    DUSK1, DUSK2 = 40, 41  # THE FIXED HOME, 0-based: channels 41 and 42

    # the walking line: quarter-note steps, each tail singing under the
    # next note (the pool), then the two end verbs
    for i, n in enumerate(["C-4", "D#4", "G-4", "C-5", "A#4", "G-4"]):
        p.set(i * 4, DUSK1, note=n, ins=1)  # K01, the default patch
    p.set(24, DUSK1, note="===")  # release: the tail carries out
    p.set(26, DUSK1, note="C-3", ins=1)
    p.set(30, DUSK1, note="^^^")  # the cut beats the tail

    # the pad: two long notes, the second starting UNDER the first's
    # release — K02's slow attack makes the overlap unmistakable. The
    # last release lands early enough that its 204 ms tail COMPLETES
    # inside the render, so the file ends in true silence.
    p.set(0, DUSK2, note="C-3", ins=2)
    p.set(14, DUSK2, note="===")
    p.set(16, DUSK2, note="F-3", ins=2)
    p.set(26, DUSK2, note="===")

    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def dusk_tables(path):
    """XIV.b THE MORPH TABLE + MIPS: the letter's corpus file — four
    slots, one new fact each, audible in one listen.

    DUSK1 (channel 41, K01 TIDES) holds two long pads whose MORPH TABLE
    sweeps the built-in saw>pulse>sine axis at 2 rows/step, pingpong —
    and because DUSK's scanners run PER NOTE INSTANCE, the second pad
    restarts the sweep from the top while the first one's tail is still
    finishing its own. DUSK2 (channel 42, K02 ARPWAVE) plays quarter
    notes through a 0/+3/+7 PITCH TABLE at 25 Hz — the C64 arp idiom on
    a wavetable. DUSK3 (channel 43, K03 RISER) plays a bass whose
    one-step pitch table is a GLIDE_TO +12 parked on itself: every note
    is a 500 ms portamento rise that LANDS (the continue-guard, not the
    Zeno restart). DUSK4 (channel 44, K04 GRIT) runs a high line with
    `alias = raw` — the unfiltered read, fizzing on purpose, which is
    exactly the sound `clean` (everyone else here) no longer makes.

    The `.zon` (tests/corpus/dusk/dusk-tables.zon) is v5: a pre-XIV.b
    build REFUSES it by version (A40's gate — the refusal IS the A/B).

    Play with:  duet tests/corpus/dusk/dusk-tables.zon
    """
    s = Song("xiv.b dusk tables", speed=6, tempo=125)
    p = s.pattern(rows=32)
    DUSK1, DUSK2, DUSK3, DUSK4 = 40, 41, 42, 43  # THE FIXED HOME, 0-based

    # the morphing pads: the second starts under the first one's tail,
    # and each runs the morph table from ITS OWN top
    p.set(0, DUSK1, note="C-3", ins=1)
    p.set(14, DUSK1, note="===")
    p.set(16, DUSK1, note="F-3", ins=1)
    p.set(28, DUSK1, note="===")

    # the arp: quarter notes, the pitch table chords each one
    for i, n in enumerate(["C-4", "D#4", "G-4", "C-5", "A#4", "G-4"]):
        p.set(i * 4, DUSK2, note=n, ins=2)
    p.set(26, DUSK2, note="===")

    # the risers: every note glides +12 semitones across 500 ms
    p.set(4, DUSK3, note="C-2", ins=3)
    p.set(12, DUSK3, note="D#2", ins=3)
    p.set(20, DUSK3, note="F-2", ins=3)
    p.set(27, DUSK3, note="===")

    # the raw line: high enough that level 0 audibly folds — the choice
    p.set(8, DUSK4, note="C-6", ins=4)
    p.set(10, DUSK4, note="E-6", ins=4)
    p.set(12, DUSK4, note="G-6", ins=4)
    p.set(14, DUSK4, note="C-7", ins=4)
    p.set(16, DUSK4, note="===")

    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def dusk_filter(path):
    """XIV.c THE FILTER: the letter's corpus file — five slots, one
    filter fact each, audible in one listen (re-cut in-session for
    B14: the resonance BYTE and the self-oscillation zone).

    DUSK1 (channel 41, K01 ACID) plays a bass riff whose FILTER TABLE
    sweeps the cutoff up across eight one-shot steps at 2 steps/row,
    res $C8 (Q ~18) — and because the scanners run PER NOTE INSTANCE,
    every note restarts its own sweep from the bottom: the acid line.
    DUSK2 (channel 42, K02 VOWEL) holds two long BP pads whose cutoff
    pingpongs slowly; the first pad's tail keeps walking ITS OWN sweep
    under the second (the overlap fact, filter edition). DUSK3
    (channel 43, K03 AIRLINE) is the BASE-ONLY road: a high-pass at
    ~2.5 kHz from the VOICE-face knobs, no table anywhere — the line
    turns to air. DUSK4 (channel 44, K04 HOLLOW) sums LP+HP at a mid
    cutoff — the chip family's notch trick, one synth over. DUSK5
    (channel 45, K05 WHISTLE) is B14's own fact: res $FF is PAST the
    zero-damping edge, the loop REGENERATES, and over ONE held low
    note the FILTER TABLE plays the melody — the self-oscillating
    filter IS the oscillator, the 303 party trick.

    The `.zon` (tests/corpus/dusk/dusk-filter.zon) is v7: a pre-XIV.c
    build REFUSES it by version (A40's gate — the refusal IS the A/B).

    Play with:  duet tests/corpus/dusk/dusk-filter.zon
    """
    s = Song("xiv.c dusk filter", speed=6, tempo=125)
    p = s.pattern(rows=32)
    DUSK1, DUSK2, DUSK3, DUSK4, DUSK5 = 40, 41, 42, 43, 44  # THE FIXED HOME

    # the acid bass: every note restarts its OWN cutoff sweep
    riff = ["C-2", "C-2", "D#2", "F-2", "C-2", "G-2", "F-2", "D#2"]
    for i, n in enumerate(riff):
        p.set(i * 4, DUSK1, note=n, ins=1)
    p.set(30, DUSK1, note="===")

    # the vowel pads: the second starts while the first tail sweeps on
    # (release nibble 9 = 750 ms - the tail must also die before the
    # file does, the corpus ends in true silence)
    p.set(0, DUSK2, note="C-4", ins=2)
    p.set(12, DUSK2, note="===")
    p.set(16, DUSK2, note="F-4", ins=2)
    p.set(24, DUSK2, note="===")

    # the air line: high-pass from the base knobs alone
    for i, n in enumerate(["C-5", "G-5", "E-5", "C-6", "G-5", "E-5", "C-5"]):
        p.set(2 + i * 4, DUSK3, note=n, ins=3)
    p.set(29, DUSK3, note="===")

    # the hollow melody: LP+HP summed = the notch
    for i, n in enumerate(["G-3", "A#3", "C-4", "D#4", "C-4"]):
        p.set(8 + i * 4, DUSK4, note=n, ins=4)
    p.set(29, DUSK4, note="===")

    # the whistle: ONE held sub note (A-1 = 55 Hz); the melody is the
    # FILTER's, written on the driver's own harmonic grid so the
    # regenerating loop injection-locks pitch to pitch
    p.set(0, DUSK5, note="A-1", ins=5)
    p.set(28, DUSK5, note="===")

    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def dusk_mod(path):
    """XIV.d THE MOD MATRIX: the letter's corpus file — four slots, one
    matrix fact each, audible in one listen; the patches live in
    tests/corpus/dusk/dusk-mod.zon (v8 — a pre-XIV.d build REFUSES it
    by version, A40's gate, the refusal IS the A/B).

    DUSK1 (ch 41 on screen, K01 BREATHE): the layering law's headline —
    a DISABLED morph table plus an LFO on `morph` is the classic slow
    wavetable sweep; and the patch's amp_src is ENV A (§9): the pad
    SWELLS on a DAHDSR while its timbre breathes. Two long pads, the
    first tail singing (and breathing) under the second.
    DUSK2 (K02 SQUELCH): the acid squelch as a ROUTE — env_b (decay
    160 ms to 0) into `cutoff`, NO filter table — and m64's s96 ask
    made columnar: `velocity` into `drive` (exp), so the VOL COLUMN is
    the 303 accent lane: v64 rows scream, v20 rows sit.
    DUSK3 (K03 VIBWL): B14's payoff — res $FF self-oscillation (BP,
    drive 16) with an LFO on `cutoff` (5.5 Hz, 400 ms fade): VIBRATO
    on the whistle. The filter is the oscillator and the matrix bends
    its pitch; the cutoff sits OFF the driver's harmonic grid so the
    whistle sings free instead of locking.
    DUSK4 (K04 KEYTRAK): `note` into `cutoff` (+700 over four octaves)
    — key tracking: a three-octave arp stays uniformly bright where a
    fixed cutoff would darken its top.

    Play with:  duet tests/corpus/dusk/dusk-mod.zon
    """
    s = Song("xiv.d dusk mod", speed=6, tempo=125)
    p = s.pattern(rows=32)
    DUSK1, DUSK2, DUSK3, DUSK4 = 40, 41, 42, 43  # THE FIXED HOME

    # the breathing pad: the second starts while the first tail swells
    # down its OWN envelope (amp_src env_a, release 700 ms)
    p.set(0, DUSK1, note="C-4", ins=1)
    p.set(14, DUSK1, note="===")
    p.set(16, DUSK1, note="F-4", ins=1)
    p.set(26, DUSK1, note="===")

    # the squelch riff: the VOL COLUMN is the accent lane (vel->drive)
    riff = [("C-2", 20), ("C-2", 64), ("D#2", 20), ("C-2", 20),
            ("G-2", 64), ("F-2", 20), ("D#2", 64), ("C-2", 20)]
    for i, (n, v) in enumerate(riff):
        p.set(i * 4, DUSK2, note=n, ins=2, vol=v)
    p.set(30, DUSK2, note="===")

    # the whistle: ONE held quiet sub; the LFO bends the self-osc pitch
    p.set(0, DUSK3, note="A-1", ins=3)
    p.set(26, DUSK3, note="===")

    # the key-tracked arp: three octaves, uniformly bright
    arp = ["C-3", "G-3", "C-4", "E-4", "G-4", "C-5", "G-4", "E-4",
           "C-4", "G-3", "C-3", "E-4", "G-4", "C-5"]
    for i, n in enumerate(arp):
        p.set(2 + i * 2, DUSK4, note=n, ins=4)
    p.set(30, DUSK4, note="===")

    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def dusk_poly(path):
    """XIV.e THE POLYPHONY: the letter's corpus file — four slots, one
    voice-grid fact each, audible in one listen; the patches live in
    tests/corpus/dusk/dusk-poly.zon (v9 — a pre-XIV.e build REFUSES it
    by version, A40's gate, the refusal IS the A/B).

    DUSK1 (K01 SUPERSAW): 7 voices on the detune ladder, width 64,
    spread phase — the poster pad, one cell wide. Two long pads, the
    first tail still spread under the second (16 voices of budget).
    DUSK2 (K02 CHORD): a REAL CHORD from one cell — voices 4, intervals
    0/3/7/10 (a minor 7th), no strum: stabs, each cell a whole chord.
    DUSK3 (K03 STRUM): the rake — 6 voices voiced 0/7/12/16/19/24
    like an open guitar chord, strum 35 ms, width 48: each string
    lands left to right across the field.
    DUSK4 (K04 PUNCH): phase ALIGNED at width 0 — five detuned saws
    starting coherent (the punch), and the whole patch stays exact
    dual-mono: the file's own proof that width 0 spreads nothing.

    Play with:  duet tests/corpus/dusk/dusk-poly.zon
    """
    s = Song("xiv.e dusk poly", speed=6, tempo=125)
    p = s.pattern(rows=32)
    DUSK1, DUSK2, DUSK3, DUSK4 = 40, 41, 42, 43  # THE FIXED HOME

    # the supersaw pads: the second starts while the first tail rings
    p.set(0, DUSK1, note="C-3", ins=1)
    p.set(14, DUSK1, note="===")
    p.set(16, DUSK1, note="A-2", ins=1)
    p.set(28, DUSK1, note="===")

    # the chord stabs: one CELL each, a whole minor 7th
    for r, n in ((0, "A-3"), (6, "A-3"), (12, "G-3"), (20, "F-3"), (26, "G-3")):
        p.set(r, DUSK2, note=n, ins=2)
        p.set(r + 3, DUSK2, note="===")

    # the strummed chord: long holds so the 175 ms rake reads
    p.set(2, DUSK3, note="D-3", ins=3)
    p.set(14, DUSK3, note="===")
    p.set(18, DUSK3, note="C-3", ins=3)
    p.set(27, DUSK3, note="===")

    # the aligned punch bass: staccato eighths, dual-mono on purpose
    # (the last release must die inside the render - the end pin)
    for i, n in enumerate(["C-2", "C-2", "C-2", "D#2", "C-2", "C-2", "G-1", "A#1"]):
        p.set(i * 4, DUSK4, note=n, ins=4)
        p.set(i * 4 + 2, DUSK4, note="===")

    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")




def dusk_dialect(path):
    """XIV.f THE DIALECT: the letter's corpus file — four slots, one
    dialect fact each, audible in one listen; the patches live in
    tests/corpus/dusk/dusk-dialect.zon (v10 — a pre-XIV.f build
    REFUSES it by version, A40's gate, the refusal IS the A/B).

    DUSK1 (K01 SLIDE303): the GLIDE — a mono acid line where `Gxx`
    bends the sounding note to the cell's note with NO retrigger (the
    303 slide), a glide chain walking one accumulator — and at row 18
    a `Gxx` lands ON THE RELEASED TAIL: B7's re-gate, `amp_trig keep`
    resuming the attack from where the release stands.
    DUSK2 (K02 MACRO): `SF0` selects M01 (bound 0..1400 at `cutoff` on
    the MACRO face) and a `Zxx` staircase sweeps the pad open; the
    value PERSISTS across the next note (channel state) and steps back
    down under the held note.
    DUSK3 (K03 VELO): the DEFAULT velocity binding — the vol column at
    12/28/44/empty is a four-step swell (empty IS full velocity, and
    full velocity is arithmetically INERT); two vol-only cells then
    swell a HELD note down and back up.
    DUSK4 (K04 SPACE): `SDx` holds whole stabs back onto the off-beat,
    `Exx`/`Fxx` slide the tails in the pattern's own time, and at row
    16 the strip's own SEND letter (`a40`, M33) pours the column into
    the DELAY from the grid.

    Play with:  duet tests/corpus/dusk/dusk-dialect.zon
    """
    s = Song("xiv.f dusk dialect", speed=6, tempo=125)
    p = s.pattern(rows=32)
    DUSK1, DUSK2, DUSK3, DUSK4 = 40, 41, 42, 43  # THE FIXED HOME

    # the 303 line: plain notes retrigger, Gxx bends — the glide at r18
    # lands on the RELEASED tail (=== at r16) and re-gates it (B7 keep)
    p.set(0, DUSK1, note="C-2", ins=1)
    p.set(4, DUSK1, note="D#2", fx="G30")
    p.set(8, DUSK1, note="C-2")
    p.set(12, DUSK1, note="G-2", fx="G20")
    p.set(16, DUSK1, note="===")
    p.set(18, DUSK1, note="C-3", fx="G40")
    p.set(24, DUSK1, note="===")

    # the macro staircase: SF0 with the note, then Zxx rows (no notes);
    # G-2 at r16 proves the value persists; Z20 dials it down held
    p.set(0, DUSK2, note="C-3", ins=2, fx="SF0")
    for i, z in enumerate((0x10, 0x28, 0x40, 0x58, 0x70, 0x7F)):
        p.set(2 + i * 2, DUSK2, fx="Z%02X" % z)
    p.set(16, DUSK2, note="G-2")
    p.set(20, DUSK2, fx="Z20")
    p.set(28, DUSK2, note="===")

    # the velocity ladder (the DEFAULT binding, inert at full), then a
    # held note swelled by vol-only cells
    p.set(0, DUSK3, note="A-2", ins=3, vol=12)
    p.set(4, DUSK3, note="A-2", vol=28)
    p.set(8, DUSK3, note="A-2", vol=44)
    p.set(12, DUSK3, note="A-2")
    p.set(16, DUSK3, note="C-3", vol=56)
    p.set(20, DUSK3, vol=24)
    p.set(24, DUSK3, vol=56)
    p.set(26, DUSK3, note="===")

    # the space column: SDx off-beats, slides on the tails, and the
    # send letter arming the DELAY from the grid at r16
    p.set(4, DUSK4, note="E-4", ins=4, fx="SD3")
    p.set(6, DUSK4, fx="E18")
    p.set(8, DUSK4, note="B-3", fx="SD3")
    p.set(10, DUSK4, fx="E10")
    p.set(12, DUSK4, note="G-4", fx="SD2")
    p.set(14, DUSK4, fx="F30")
    p.set(16, DUSK4, fx="a40")
    p.set(18, DUSK4, note="E-4", fx="SD3")
    p.set(20, DUSK4, fx="E20")
    p.set(24, DUSK4, note="===")

    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def acid_demo(path):
    """THE ACID DEMO (s96, B14's victory lap): a real 303-style line on
    DUSK1, riding a four-on-the-floor kit on the IT side — the duet in
    one file, and the whole 303 idiom said in DUET's own words:

    - the INS COLUMN is the 303's modifier lane: K01 AC1D is the
      workhorse, K02 ACCENT (louder, brighter sweep, more drive), K03
      SLIDE (a pitch table that starts -300 cents and glides in — the
      up-slide), K04 OPEN (the square-ish lifted section), K05 SCREAM
      (res $E8, the peak);
    - the per-NOTE FILTER TABLE is the 303's envelope mod: a one-shot
      cutoff decay parked on its last step, restarted by every note —
      the squelch;
    - the DELAY SEND is the classic dub echo (dotted-8th: rows2 3).

    Four patterns at 140 BPM (a row is a 16th): INTRO (drums, then the
    root pumping eighths), THE LINE (the full riff, accents + slides),
    THE OPEN (K04 lift, open hats), THE PEAK (K05 scream, then the
    floor drops out and the tails + delay die into true silence).

    The `.zon` (tests/corpus/dusk/acid-demo.zon) is v7 and carries the
    five patches + the delay wiring.

    Play with:  duet tests/corpus/dusk/acid-demo.zon --play
    """
    s = Song("badda bam acid", speed=6, tempo=140)
    k = s.add_sample("kick", kick())
    sn = s.add_sample("snare", snare())
    h = s.add_sample("hat", hat())
    oh = s.add_sample("openhat", hat(length=6200, seed=0xC11, decay=9))
    KICK, SNARE, HAT = 0, 1, 2
    ACID = 40  # DUSK1's fixed home, 0-based

    def four_floor(p, snares=True, ohats=False):
        for r in range(0, 32, 4):
            p.set(r, KICK, note="C-5", ins=k)
        for r in range(0, 32, 2):
            if ohats and r % 8 == 6:
                p.set(r, HAT, note="C-6", ins=oh, vol=44)
            else:
                p.set(r, HAT, note="C-6", ins=h, vol=52 if r % 4 == 2 else 24)
        if snares:
            for r in (4, 12, 20, 28):
                p.set(r, SNARE, note="C-5", ins=sn, vol=52)

    # one riff, three wardrobes: (row, note, role) with role n=work,
    # a=accent, s=slide, None=note-off
    RIFF = [
        (0, "A-2", "a"), (1, "A-2", "n"), (2, None, None), (3, "A-3", "n"),
        (4, "A-2", "n"), (6, "C-3", "s"), (7, "A-2", "n"),
        (8, "A-3", "a"), (9, None, None), (10, "G-2", "n"), (11, "A-2", "n"),
        (12, "E-3", "s"), (13, None, None), (14, "D-3", "n"), (15, "C-3", "n"),
        (16, "A-2", "a"), (17, "A-2", "n"), (18, None, None), (19, "A-3", "n"),
        (20, "A-2", "n"), (21, "A-3", "n"), (22, None, None), (23, "G-2", "s"),
        (24, "A-2", "a"), (25, None, None), (26, "C-3", "n"), (27, "A-3", "n"),
        (28, "G-3", "a"), (29, "E-3", "n"), (30, "D-3", "s"), (31, "B-2", "n"),
    ]

    def riff(p, work, accent, slide):
        ins_of = {"n": work, "a": accent, "s": slide}
        for row, note, role in RIFF:
            if note is None:
                p.set(row, ACID, note="OFF")
            else:
                p.set(row, ACID, note=note, ins=ins_of[role])

    # P0 — INTRO: the kit alone, then the root pumping eighths
    p0 = s.pattern(rows=32)
    four_floor(p0, snares=False)
    for r in range(16, 32, 2):
        p0.set(r, ACID, note="A-2", ins=1 if r == 16 else 0)
        p0.set(r + 1, ACID, note="OFF")

    # P1 — THE LINE
    p1 = s.pattern(rows=32)
    four_floor(p1)
    riff(p1, work=1, accent=2, slide=3)

    # P2 — THE OPEN: the square-ish lift, open hats breathing
    p2 = s.pattern(rows=32)
    four_floor(p2, ohats=True)
    riff(p2, work=4, accent=2, slide=3)

    # P3 — THE PEAK, then the drop: bar 1 screams, the rest lets the
    # tails and the delay die (the corpus ends in true silence — a
    # demo whose payoff is a tail needs empty rows under it, the s89
    # GOTCHA)
    p3 = s.pattern(rows=48)
    for r in range(0, 16, 4):
        p3.set(r, KICK, note="C-5", ins=k)
    for r in range(0, 16, 2):
        p3.set(r, HAT, note="C-6", ins=h, vol=52 if r % 4 == 2 else 24)
    for r in (4, 12):
        p3.set(r, SNARE, note="C-5", ins=sn, vol=52)
    for row, note, role in RIFF:
        if row >= 16:
            break
        if note is None:
            p3.set(row, ACID, note="OFF")
        else:
            p3.set(row, ACID, note=note, ins={"n": 5, "a": 5, "s": 3}[role])
    p3.set(16, KICK, note="C-5", ins=k)
    p3.set(16, ACID, note="A-2", ins=5)
    p3.set(18, ACID, note="A-3", ins=3)
    p3.set(20, ACID, note="A-2", ins=1)
    p3.set(22, ACID, note="OFF")

    s.orders = [0, 1, 1, 2, 2, 3]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def acid_demo2(path):
    """THE ACID DEMO II (s99, XIV.f's victory lap): the s96 jam's own
    riff, RE-SAID — where acid-demo needed FIVE patches as its
    modifier lane (the pattern could not speak), this file plays ONE
    workhorse patch and types everything else:

    - `Gxx` IS the slide (glide from the sounding note, legato — the
      real 303 tie, including the re-gate onto a released tail);
    - the VOL COLUMN is the accent, THREE WAYS off one number: a
      RANGED velocity binding into `amp` (-26..0, §5.4's point),
      `velocity -> drive` exp (the growl) and `velocity -> cutoff`
      exp (the accent's filter kick);
    - `Zxx` IS the cutoff knob (M01 CUTOFF, 0..1500) — the acid
      build is a typed staircase across the patterns — and M02
      SCREAM pushes the res byte toward the $F0 edge for the peak;
    - `SDx` is the ghost-note shuffle; the STAB throws itself into
      the DELAY with typed `a` letters (dry again one letter later);
    - the squelch is `env_b -> cutoff` (no filter table at all), and
      a slow LFO drifts the morph — the wavetable breathing under
      the line.

    Plus the letters since s96: K02 STAB is a REAL Am7 from one cell
    (XIV.e — voices 4, width, spread), and K03 WSTL is B14's
    self-oscillating filter as the LEAD, its melody TYPED AS Zxx
    (the cutoff register is exponential, ~205 steps/octave, so a
    macro at cutoff is a pitch lane — ~1.8 cents per Z unit).

    Six patterns at 140 BPM: INTRO (closed, pumping) -> THE LINE
    (slides + accents) x2 -> THE BUILD (the staircase opens, stabs
    enter) -> THE PEAK (res over the edge) -> THE WHISTLE (the lead
    over sparse roots) -> THE DROP (res back, the knob walks down,
    one last dub throw, the tails die).

    The `.zon` (tests/corpus/dusk/acid-demo2.zon) is v10 and carries
    the three patches + the delay wiring.

    Play with:  duet tests/corpus/dusk/acid-demo2.zon --play
    """
    s = Song("badda bam acid II", speed=6, tempo=140)
    k = s.add_sample("kick", kick())
    sn = s.add_sample("snare", snare())
    h = s.add_sample("hat", hat())
    oh = s.add_sample("openhat", hat(length=6200, seed=0xC11, decay=9))
    KICK, SNARE, HAT = 0, 1, 2
    ACID, STAB, WSTL = 40, 41, 42  # DUSK1..3, the fixed home

    def four_floor(p, snares=True, ohats=False, rows=32):
        for r in range(0, rows, 4):
            p.set(r, KICK, note="C-5", ins=k)
        for r in range(0, rows, 2):
            if ohats and r % 8 == 6:
                p.set(r, HAT, note="C-6", ins=oh, vol=44)
            else:
                p.set(r, HAT, note="C-6", ins=h, vol=52 if r % 4 == 2 else 24)
        if snares:
            for r in range(4, rows, 8):
                p.set(r, SNARE, note="C-5", ins=sn, vol=52)

    # the s96 riff, verbatim — same rows, same notes; only the
    # WARDROBE changed: n=work (vol 42), a=accent (vol 64), s=slide
    # (Gxx + vol 42, the glide FROM the sounding note)
    RIFF = [
        (0, "A-2", "a"), (1, "A-2", "n"), (2, None, None), (3, "A-3", "n"),
        (4, "A-2", "n"), (6, "C-3", "s"), (7, "A-2", "n"),
        (8, "A-3", "a"), (9, None, None), (10, "G-2", "n"), (11, "A-2", "n"),
        (12, "E-3", "s"), (13, None, None), (14, "D-3", "n"), (15, "C-3", "n"),
        (16, "A-2", "a"), (17, "A-2", "n"), (18, None, None), (19, "A-3", "n"),
        (20, "A-2", "n"), (21, "A-3", "n"), (22, None, None), (23, "G-2", "s"),
        (24, "A-2", "a"), (25, None, None), (26, "C-3", "n"), (27, "A-3", "n"),
        (28, "A-2", "a"), (29, "E-3", "n"), (30, "D-3", "s"), (31, "B-2", "n"),
    ]

    def riff(p, z_steps=None, fx_extra=None):
        """The riff in the DIALECT. z_steps: {row: zval} rides the
        accent rows' fx column (they carry no Gxx); fx_extra:
        {row: fxstring} wins over everything on that row."""
        fx_extra = fx_extra or {}
        z_steps = z_steps or {}
        for row, note, role in RIFF:
            fx = fx_extra.get(row)
            if fx is None and row in z_steps:
                fx = "Z%02X" % z_steps[row]
            if note is None:
                p.set(row, ACID, note="OFF", fx=fx)
            elif role == "a":
                p.set(row, ACID, note=note, vol=64, fx=fx)
            elif role == "s":
                p.set(row, ACID, note=note, vol=42, fx=fx or "G38")
            else:
                p.set(row, ACID, note=note, vol=42, fx=fx)
        # the ghost: a shuffled 16th, three ticks late, barely there
        p.set(5, ACID, note="A-2", vol=16, fx="SD3")

    # the WHISTLE's pitch lane: the cutoff register is exponential
    # (10 octaves over $000..$7FF), so a target frequency maps to a
    # Z value through the patch's base (700) and macro span (+400)
    def wz(hz):
        cut = 204.7 * math.log2(hz / 20.0)
        z = round((cut - 700.0) / 400.0 * 127.0)
        assert 0 <= z <= 127, hz
        return "Z%02X" % z

    # P0 — INTRO: kit without snares; the acid enters CLOSED, pumping
    # eighths; SF0 said once (the channel's macro select is state)
    p0 = s.pattern(rows=32)
    four_floor(p0, snares=False)
    for i, r in enumerate(range(16, 32, 2)):
        fx = "SF0" if r == 16 else ("Z14" if r == 18 else None)
        p0.set(r, ACID, note="A-2", ins=1 if r == 16 else 0,
               vol=64 if r == 24 else 42, fx=fx)
        p0.set(r + 1, ACID, note="OFF")

    # P1 — THE LINE: the riff with slides + accents; the knob creeps
    p1 = s.pattern(rows=32)
    four_floor(p1)
    riff(p1, z_steps={0: 0x18, 8: 0x1A, 16: 0x1D, 24: 0x20})

    # P2 — THE BUILD: open hats; the staircase opens; the STAB enters
    p2 = s.pattern(rows=32)
    four_floor(p2, ohats=True)
    riff(p2, z_steps={0: 0x28, 8: 0x30, 16: 0x38, 24: 0x40})
    p2.set(6, STAB, note="A-3", ins=2, vol=64, fx="a3C")  # thrown into the delay
    p2.set(7, STAB, note="OFF")
    p2.set(22, STAB, note="A-3", ins=0, vol=52, fx="a00")  # ... and dry again
    p2.set(23, STAB, note="OFF")

    # P3 — THE PEAK: SF1 lifts the RES toward the edge (the scream),
    # SF0 hands the knob back; stabs answer on the off-beats
    p3 = s.pattern(rows=32)
    four_floor(p3, ohats=True)
    riff(p3, z_steps={0: 0x48, 8: 0x50, 16: 0x58, 24: 0x60},
         fx_extra={1: "SF1", 2: "Z2C", 3: "SF0"})
    for r, v, throw in ((6, 64, "a3C"), (14, 52, None), (22, 64, "a00"), (30, 52, None)):
        p3.set(r, STAB, note="A-3", ins=2 if r == 6 else 0, vol=v, fx=throw)
        p3.set(r + 1, STAB, note="OFF")

    # P4 — THE WHISTLE: the floor thins, the acid holds sparse roots,
    # and B14's self-oscillating filter plays the hook AS Zxx
    p4 = s.pattern(rows=32)
    for r in range(0, 32, 4):
        p4.set(r, KICK, note="C-5", ins=k)
    for r in range(0, 32, 2):
        p4.set(r, HAT, note="C-6", ins=h, vol=40 if r % 4 == 2 else 18)
    for r in (0, 8, 16, 24):
        p4.set(r, ACID, note="A-2", vol=64 if r == 0 else 42,
               fx="Z30" if r == 0 else None)
        p4.set(r + 2, ACID, note="OFF")
    p4.set(0, WSTL, note="A-1", ins=3, fx="SF0")
    HOOK = [(1, 440.0), (4, 523.25), (6, 440.0), (8, 329.63),
            (12, 392.0), (14, 440.0), (18, 523.25), (20, 659.26),
            (22, 523.25), (24, 440.0), (28, 392.0), (30, 329.63)]
    for r, hz in HOOK:
        p4.set(r, WSTL, fx=wz(hz))

    # P5 — THE DROP: the res walks back, the knob closes, one last
    # slide up and a DUB THROW on the dying tail; then 24 empty rows
    # so the tails and the delay die to silence (the s89 rule)
    p5 = s.pattern(rows=48)
    for r in range(0, 16, 4):
        p5.set(r, KICK, note="C-5", ins=k)
    for r in range(0, 16, 2):
        p5.set(r, HAT, note="C-6", ins=h, vol=44 if r % 4 == 2 else 20)
    for row, note, role in RIFF:
        if row >= 16:
            break
        fx = {1: "SF1", 2: "Z0A", 3: "SF0", 8: "Z30"}.get(row)
        if note is None:
            p5.set(row, ACID, note="OFF", fx=fx)
        else:
            p5.set(row, ACID, note=note, vol=64 if role == "a" else 40,
                   fx=fx or ("G38" if role == "s" else None))
    p5.set(0, WSTL, note="OFF")
    p5.set(16, KICK, note="C-5", ins=k)
    p5.set(16, ACID, note="A-2", vol=64, fx="Z20")
    p5.set(16, STAB, note="A-3", vol=60, fx="a45")
    p5.set(17, STAB, note="OFF")
    p5.set(18, ACID, note="A-3", vol=42, fx="G28")
    p5.set(19, ACID, fx="Z12")
    p5.set(20, ACID, note="A-2", vol=40, fx="G28")  # ... and back down
    p5.set(21, ACID, fx="a50")  # the dub throw, on the dying tail
    p5.set(22, ACID, note="OFF")

    s.orders = [0, 1, 1, 2, 3, 4, 5]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def dust_topos(path):
    """XIII.d THE TOPOLOGIES: three DUST slots, one topology each, so the
    letter is audible in one listen.

    SYN1 (channel 49) plays four chord ROOTS — the patch turns each into
    a strummed triad. SYN2 (channel 50) holds two long notes for the
    GRAIN engine to window. SYN3 (channel 51) plays a fast repeated bass
    where every note spends a FULL hard restart, which is exactly the
    case the restart exists for.

    The `.zon` beside it (tests/corpus/dust/dust-topos.zon) carries the
    three patches. A build from before XIII.d ignores every topology
    field in it and renders the same file flat — the file IS the A/B.

    Play with:  duet tests/corpus/dust/dust-topos.zon
    """
    s = Song("xiii.d topologies", speed=6, tempo=125)
    p = s.pattern(rows=32)
    SYN1, SYN2, SYN3 = 48, 49, 50  # THE FIXED HOME, 0-based

    # the chord roots: I - IV - V - I, one per bar, D01 strums each
    for i, n in enumerate(["C-4", "F-3", "G-3", "C-4"]):
        p.set(i * 8, SYN1, note=n, ins=1)
    p.set(31, SYN1, note="===")

    # two long notes for the grain cloud to chop, D02
    p.set(0, SYN2, note="C-6", ins=2)
    p.set(15, SYN2, note="===")
    p.set(16, SYN2, note="G-5", ins=2)
    p.set(31, SYN2, note="===")

    # ... and a bass on every other row, D03: at this rate a note starts
    # while the last one is still ringing, which is what a hard restart
    # is for
    bass = ["C-2", "C-2", "D#2", "C-2", "G-1", "C-2", "A#1", "G-1"]
    for i in range(16):
        p.set(i * 2, SYN3, note=bass[i % len(bass)], ins=3)
    p.set(31, SYN3, note="===")

    s.orders = [0, 0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def dust_dialect(path):
    """XIII.e THE DIALECT: everything the SYN COLUMN can say, on one
    pattern, so the letter is audible in one listen.

    SYN1 (channel 49) is the VELOCITY line — the same note four times at
    64 / 40 / 20 / 8, into a patch whose velocity binding is the default
    one (the chip's master volume). It is a decrescendo typed in the vol
    column, which is a thing DUST could not do before this letter.

    SYN2 (channel 50) is the MACROS: `SF0` picks macro M01 (bound to the
    cutoff on D02) and a column of `Zxx` sweeps it under one held note,
    then `SF1` switches to M02 (pulse width) and sweeps that. One note,
    two macros, no route dialed.

    SYN3 (channel 51) is THE FOUR GESTURES A ROUTE CANNOT MAKE: a `Gxx`
    glide between two notes, an `Fxx` slide up, an `Exx` slide back
    down, and an `SD3` note delay that lands a note three ticks off the
    row it is written on.

    A build from before XIII.e reads none of it: it takes the notes and
    the ins column and ignores the vol and fx columns entirely, so the
    same file renders FLAT — which is what makes it the A/B.

    Play with:  duet tests/corpus/dust/dust-dialect.zon
    """
    s = Song("xiii.e the dialect", speed=6, tempo=125)
    p = s.pattern(rows=32)
    SYN1, SYN2, SYN3 = 48, 49, 50  # THE FIXED HOME, 0-based

    # ---- velocity: one note, four dynamics ---------------------------
    for i, v in enumerate([64, 40, 20, 8]):
        p.set(i * 8, SYN1, note="C-4", ins=1, vol=v)
    # ... and THE SWELL, which is the case that decides whether velocity
    # is smooth: vol cells with NO note under the last one, walking the
    # level back up. Driving $D418's four-bit nibble this reads as four
    # hard DAC steps you can hear as clicks (m64, s88); driving the
    # patch's own ramped level it is a crescendo.
    for i, v in enumerate([16, 28, 44, 64]):
        p.set(25 + i, SYN1, vol=v)
    p.set(31, SYN1, note="===")

    # ---- the macros: one held note, two of them swept ----------------
    p.set(0, SYN2, note="C-5", ins=2)
    p.set(0, SYN2, note="C-5", ins=2, fx="SF0")   # M01 = the cutoff
    for i, z in enumerate([0x10, 0x30, 0x50, 0x70, 0x7F]):
        p.set(1 + i * 2, SYN2, fx="Z%02X" % z)
    p.set(12, SYN2, fx="SF1")                      # M02 = the pulse width
    for i, z in enumerate([0x7F, 0x60, 0x40, 0x20, 0x00]):
        p.set(13 + i * 2, SYN2, fx="Z%02X" % z)
    p.set(24, SYN2, note="===")

    # ---- the four gestures -------------------------------------------
    p.set(0, SYN3, note="C-3", ins=3)
    p.set(4, SYN3, note="G-3", fx="G20")           # glide up to G-3
    p.set(8, SYN3, note="C-3", ins=3)
    for r in range(9, 13):
        p.set(r, SYN3, fx="F28")                   # slide up, four rows
    for r in range(13, 17):
        p.set(r, SYN3, fx="E28")                   # ... and back down
    p.set(20, SYN3, note="C-3", ins=3)
    p.set(24, SYN3, note="G-2", ins=3, fx="SD3")   # three ticks late
    p.set(31, SYN3, note="===")

    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def dust_fm_macro(path):
    """XXX.2c FM AS DESTINATIONS: m64's DIGITAL bass (s174, "this sounds
    INSANE!!") on SYN1, with the pattern turning its FM per row.

    Rows 0-31: M01 (selected from the start, `SF0` is the default) is
    bound to `fm_link_1`, OP2>OP1, over -750..0 — so `Z00` is index 0 (OP1
    a bare saw) and `Z7F` the dialed 7.50, and every note's `Zxx` climbs
    one step: the bass opens up under the line. Row 33 `SF1` picks M02,
    bound to `fm_ratio_2` (OP2's RATIO, 0..+500 thousandths), and the
    second half's `Zxx` walks OP2 from 1.001 to 1.501 — off the integer
    and into the inharmonic.

    The A/B is the same file with the two bindings unbound: the `Zxx`
    then send into nothing and the bass plays as dialed (an unsent
    macro is an absence, not a zero).

    Play with:  duet tests/corpus/dust/dust-fm-macro.zon
    """
    s = Song("xxx.2c fm macros", speed=6, tempo=125)
    p = s.pattern(rows=64)
    SYN1 = 48  # THE FIXED HOME, 0-based
    line = ["C-2", "C-2", "C-3", "C-2", "D#2", "C-2", "G-1", "A#1"]
    zs = [0x00, 0x12, 0x24, 0x36, 0x48, 0x5A, 0x6C, 0x7F]
    # ---- the depth: OP2>OP1, index 0 -> 7.50 ----------------------------
    for i, (n, z) in enumerate(zip(line, zs)):
        p.set(i * 4, SYN1, note=n, ins=1, fx="Z%02X" % z)
    # ---- the roll: OP2's ratio, 1.001 -> 1.501 --------------------------
    p.set(32, SYN1, note=line[0], ins=1)
    p.set(33, SYN1, fx="SF1")
    for i, (n, z) in enumerate(zip(line[1:], zs[1:])):
        p.set(36 + i * 4, SYN1, note=n, ins=1, fx="Z%02X" % z)
    p.set(63, SYN1, note="===")
    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def dust_fm_sidin(path):
    """XXX Phase 3 THE SID IN ROW: FM onto the chip's own registers, one
    target a column, one after the other so each is heard alone.

    SYN1 (rows 0-15)  D01 PW FM    pulse voices, OP1 at the note swinging
                                   the pulse width every sample
    SYN2 (rows 16-31) D02 CUT FM   a resonant low-pass on a saw, OP1 at the
                                   note swinging the cutoff
    SYN3 (rows 32-47) D03 SYNC     a saw at carrier 2.50, hard-synced to OP1
                                   at the note (the pitch is the master's)

    The A/B is the same file with the three targets unset.

    Play with:  duet tests/corpus/dust/dust-fm-sidin.zon
    """
    s = Song("xxx.3 fm onto the sid", speed=6, tempo=125)
    p = s.pattern(rows=48)
    line = ["C-3", "C-3", "G-2", "A#2"]
    for col, start in ((48, 0), (49, 16), (50, 32)):
        for i, n in enumerate(line):
            p.set(start + i * 4, col, note=n, ins=col - 47)
        p.set(start + 15, col, note="===")
    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def dust_fm_sweep(path):
    """XXX Phase 3+ THE SWEEPS: the CARRIER and a SID IN depth turned by
    the pattern.

    SYN1 (rows 0-31)  D01 SYNC SWEEP  one held C-2, hard-synced to OP1 at
                      the note; M01 (fm_carrier, 0..+600 hundredths) climbs
                      Z00..Z7F two rows a step — CARRIER 1.00 -> 7.00, the
                      classic sync sweep — and comes back down on G-1
    SYN2 (rows 32-63) D02 PW DEPTH    one held C-3 on pulse voices, OP1 at
                      half the note into the width; M01 (fm_pw_amt,
                      0..+3000) opens the depth 0 -> 3000 and closes it

    The A/B is the same file with the bindings unbound.

    Play with:  duet tests/corpus/dust/dust-fm-sweep.zon
    """
    s = Song("xxx.3 fm sweeps", speed=6, tempo=125)
    p = s.pattern(rows=64)
    up = [round(i * 127 / 15) for i in range(16)]
    for col, start, notes in ((48, 0, ("C-2", "G-1")), (49, 32, ("C-3", "G-2"))):
        p.set(start, col, note=notes[0], ins=col - 47, fx="Z00")
        for i, z in enumerate(up[1:8] + [127]):
            p.set(start + 2 + i * 2, col, fx="Z%02X" % z)
        p.set(start + 16, col, note=notes[1], ins=col - 47, fx="Z7F")
        for i, z in enumerate(list(reversed(up))[1:8]):
            p.set(start + 18 + i * 2, col, fx="Z%02X" % z)
        p.set(start + 31, col, note="===")
    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def dust_ampenv(path):
    """XIII.e++ THE AMP ENVELOPE: the three things `SRC env` can say that
    nothing before it could, one armed slot each.

    SYN1 (channel 49) is THE SOFTWARE RELEASE: three pad notes, each cut
    with `===` into a GAP. The patch's own chip pair carries RELEASE 0,
    so a build that ignores `amp_src` cuts every note dead at its `===`;
    with ENV A owning the level the gate is HELD past note-off and a
    900 ms release sings into each gap — the tail IS the letter.

    SYN2 (channel 50) is RETRIG KEEP: a fast line with no note-offs into
    a 150 ms attack. Each retrigger attacks from where the envelope
    STANDS, so the notes melt together — legato typed as plain notes.

    SYN3 (channel 51) is RETRIG ZERO: the same line, one patch over,
    where every note snaps to silence first — a clean articulation per
    note. Under a build that ignores the fields SYN2 and SYN3 render
    IDENTICALLY, which is the pin: the difference you hear is the
    checkbox.

    Play with:  duet tests/corpus/dust/dust-ampenv.zon
    """
    # 40 rows so the LAST tail fits inside the song: the third `===`
    # lands at 3.6 s and the 900 ms release needs the floor under it —
    # a render that ends at the pattern's edge would cut the very thing
    # this file exists to play.
    s = Song("xiii.e++ the amp envelope", speed=6, tempo=125)
    p = s.pattern(rows=40)
    SYN1, SYN2, SYN3 = 48, 49, 50  # THE FIXED HOME, 0-based

    # ---- the release: note, cut, GAP — the tail rings where nothing
    # plays, which no chip release-0 patch could do
    for i, n in enumerate(["C-3", "E-3", "G-3"]):
        p.set(i * 12, SYN1, note=n, ins=1)
        p.set(i * 12 + 6, SYN1, note="===")

    # ---- keep: the line slurs ----------------------------------------
    run = ["C-4", "E-4", "G-4", "B-4"]
    for i, n in enumerate(run):
        p.set(8 + i * 2, SYN2, note=n, ins=2)
    p.set(16, SYN2, note="===")

    # ---- zero: the same line articulates -----------------------------
    for i, n in enumerate(run):
        p.set(16 + i * 2, SYN3, note=n, ins=3)
    p.set(24, SYN3, note="===")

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

      duet tests/corpus/coplay/co-demo.zon
    """
    # mixvol 112: the drums sit next to a full-level 3-voice SID tune —
    # an s20-era trick: back then MV levelled only the PCM side. Since
    # XIX (s117) IT's MV is the WHOLE song's, chips included, so this
    # no longer balances the halves (internal_docs/BACKLOG.md, m64's ear); the
    # file is kept as it is because its bytes are pinned.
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


def patch_import(path):
    """s107 THE PATCH IMPORT's fixture: the `.it` half of the corpus
    pair `tests/corpus/import/patches.{zon,it}` — the import picker's
    source project (the `.zon` beside it is hand-written; this song is
    only its sample bank and a token pattern).

    ONE sample, "impwave": 4 frames x 64 samples morphing saw -> square
    — a real wavetable for K02 IMPWAVE (`.sample = 1, .frame_len = 64`)
    to drag along, small enough that content-equality dedupe is tested
    in a blink. The pattern is a single C-5 so the file is a playable
    song, not a bare container.
    """
    s = Song("patch import fixture", speed=6, tempo=125)

    def frame(k):
        out = []
        for i in range(64):
            saw = -100 + round(200 * i / 63)
            sq = 100 if i < 32 else -100
            out.append(round(saw * (1 - k / 3) + sq * (k / 3)))
        return out

    data = []
    for k in range(4):
        data += frame(k)
    s.add_sample("impwave", data, c5speed=8363)

    p = s.pattern(rows=16)
    p.set(0, 0, note="C-5", ins=1)
    p.set(8, 0, note="===")
    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def wavetables(path):
    """s107 — the sample-backed DUSK source, `tests/corpus/import/
    wavetables.it`: the `.it` half of a preset shelf whose K##
    patches read REAL P## wavetables (`wavetables.zon` beside it).

    It exists because the corpus had none. Every DUSK patch in
    tests/corpus/dusk/ rides the BUILT-IN morph table, so the whole
    `sample != 0` road — the mip chain over authored frames, and
    s107's "the wavetable travels" import — had no musical fixture,
    only the 4-frame synthetic blip in patches.it.

    TWO TABLES, 16-bit (8-bit quantization on a wavetable is not hiss
    at -48 dB — it repeats every cycle, so the ear hears a fixed buzz
    riding the note), 256 samples per frame, which mips cleanly down
    to 16:

    P01 "harmonix" — 16 frames, the PPG ladder: frame k sums
    harmonics 1..k+1 at 1/n, so morph 0 is a pure sine and morph 1 a
    band-limited saw. Sweeping the morph IS the wavetable sound.
    P02 "vowels" — 8 frames walking five vowel formants (a-e-i-o-u
    and back), each frame a sum of three formant partials over a
    quiet fundamental. A morph sweep talks.
    """
    import math
    s = Song("dusk wavetables", speed=6, tempo=125)
    FLEN = 256

    def norm(frame, peak=30000):
        m = max(abs(v) for v in frame) or 1
        return [int(round(v * peak / m)) for v in frame]

    harmonix = []
    for k in range(16):
        f = []
        for i in range(FLEN):
            t = 2 * math.pi * i / FLEN
            v = sum(math.sin(n * t) / n for n in range(1, k + 2))
            f.append(v)
        harmonix += norm(f)
    s.add_sample("harmonix", harmonix, c5speed=8363, bits=16)

    # (formant Hz, weight) triples per vowel, then walked a-e-i-o-u-o-i-e
    VOWELS = {
        "a": ((730, 1.0), (1090, 0.5), (2440, 0.25)),
        "e": ((530, 1.0), (1840, 0.45), (2480, 0.3)),
        "i": ((270, 1.0), (2290, 0.4), (3010, 0.3)),
        "o": ((570, 1.0), (840, 0.55), (2410, 0.15)),
        "u": ((300, 1.0), (870, 0.4), (2240, 0.1)),
    }
    vox = []
    for name in ("a", "e", "i", "o", "u", "o", "i", "e"):
        f = []
        for i in range(FLEN):
            t = 2 * math.pi * i / FLEN
            v = 0.30 * math.sin(t)  # the fundamental under the formants
            for hz, w in VOWELS[name]:
                # the partial nearest that formant, at ~110 Hz spacing
                n = max(1, int(round(hz / 110.0)))
                v += w * math.sin(n * t)
            f.append(v)
        vox += norm(f)
    s.add_sample("vowels", vox, c5speed=8363, bits=16)

    # a phrase so the file plays on its own (P## SAMPLES mode); the
    # patches that READ these tables live in wavetables.zon
    p = s.pattern(rows=16)
    p.set(0, 0, note="C-5", ins=1)
    p.set(8, 0, note="C-5", ins=2)
    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def patch_target(path):
    """s107 THE PATCH IMPORT's other half: the `.it` of the TARGET
    session `tests/corpus/import/target.zon` — a duet with one DUST
    and one DUSK slot armed, which is what the import gate requires
    (m64's ruling: no instance, no import) and what no other corpus
    `.zon` provides (they arm one family or the other, never both).

    Deliberately EMPTY of samples: the K## import must have a free
    P01 to bring its wavetable into, so the matrix pins the BRING
    path and not the dedupe.

    IT CARRIES NOTES, on both armed slots (DUSK1 = channel 41, DUST1
    = channel 49, the fixed homes), because the point of importing a
    patch is to hear it: open this, press F5, and the DEFAULT
    patches play; import over K01/D01 and press F5 again, and the
    same phrase plays the imported sound. That A/B is the hand test.
    """
    s = Song("patch import target", speed=6, tempo=125)
    p = s.pattern(rows=32)
    DUSK1, DUST1 = 40, 48  # THE FIXED HOMES, 0-based
    for i, n in enumerate(["C-4", "D#4", "G-4", "A#4"]):
        p.set(i * 8, DUSK1, note=n, ins=1)  # K01
    p.set(30, DUSK1, note="===")
    for i, n in enumerate(["C-2", "C-2", "G-2", "F-2"]):
        p.set(i * 8 + 4, DUST1, note=n, ins=1)  # D01
    p.set(30, DUST1, note="===")
    s.orders = [0]
    n = s.write(path)
    print(f"wrote {path} ({n} bytes)")


def co3_demo(path):
    """The session-12 demo: the DUET shape with SD FX EXECUTING — the
    third 'both worlds together' demo (co-demo/co2 = co-play with an
    SWM; co3 = the native home: IT + .swi pool + SD columns speaking
    the SW-in-IT dialect).

      duet tests/corpus/coplay/co3-demo.zon

    SID pool (the .zon lists them in this order): 1 bass-funkfil,
    2 brass-synth, 3 bell-glassy, 4 arp-major. mkit fx letters ARE the
    dialect bytes (A=$01.. so C=big-FX $03 tone porta, K=$0B filter
    jump, L=$0C arp speed, M=$0D detune, V=$16 vib type, W=$17 = the
    small-FX escape with the small byte in the param; SD3 = IT SDx,
    the sanctioned time-family crossover). ins column: $3F = legato,
    $5x = sustain small-FX (the echo trick), plain = pool select.
    """
    # mixvol 96: the same pre-XIX balancing trick as co-demo's 112 (see
    # there) — since s117 MV moves the SD chips with the drums.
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


# ------------------------------------------------- the I.2a inst corpus

def inst_corpus(dirpath):
    """tests/corpus/inst/ — one instrument behavior per file, authored
    here so the bytes are reproducible and INDEPENDENT of the Zig
    writer. Every file: speed 6 / tempo 125 (tick = 20 ms, row = 120 ms)
    on a looped sine so nothing but the feature under test shapes the
    amplitude. tests/corpus/MANIFEST.md documents what each file must
    do; tools/it-ab.sh scores the audible ones against openmpt123.
    """
    import os
    os.makedirs(dirpath, exist_ok=True)
    LOOP = (0, 32 * 260)

    def song(name):
        s = Song(name, speed=6, tempo=125)
        return s, s.add_sample("tone", tone(), loop=LOOP)

    def emit(s, fname):
        n = s.write(os.path.join(dirpath, fname))
        print(f"wrote {dirpath}/{fname} ({n} bytes)")

    # env-decay: the volume envelope IS the amplitude story — 64 -> 0
    # over 150 ticks (3.0 s), then silence to the pattern's end.
    s, t = song("env decay")
    s.add_instrument(Instrument("decay", sample=t,
        vol_env=Env([(0, 64), (25, 52), (75, 20), (150, 0)])))
    p = s.pattern(rows=64)
    p.set(0, 0, note="C-5", ins=1)
    s.orders = [0]
    emit(s, "env-decay.it")

    # s78-env-on (s158, XXVII.b): THE ENVELOPE SWITCHED ON PER NOTE. The
    # instrument carries a pluck — 64 for 3 ticks, 8 by tick 10, 0 at
    # tick 100 — with its flag OFF, so a plain note plays FLAT; `S78`
    # beside a note turns the envelope on for that note (IT.TXT: "you may
    # just want to use it a few times - this is the command that lets you
    # do that!"), and the next plain note is flat again. Four bars: flat,
    # plucked, flat, plucked. Until s158 DUET's S78 only re-enabled an
    # envelope the instrument already had on, so every note here read
    # flat — the law `blue flame`'s bass (26 S78 cells, 2-4 dB loud for
    # five seconds of every pattern) was asking for.
    s, t = song("s78 envelope on")
    s.add_instrument(Instrument("pluck off", sample=t, fadeout=64,
        vol_env=Env([(0, 64), (3, 64), (10, 8), (100, 0)], on=False)))
    p = s.pattern(rows=64)
    p.set(0, 0, note="C-5", ins=1)
    p.set(16, 0, note="C-5", ins=1, fx="S78")
    p.set(32, 0, note="C-5", ins=1)
    p.set(48, 0, note="C-5", ins=1, fx="S78")
    s.orders = [0]
    emit(s, "s78-env-on.it")

    # d0f-first-tick (s161, XXVII F23): D0F AND DF0 ALSO SLIDE ON TICK 0.
    # ITTECH.TXT:838/841 — "Dx0 … If x = F, then slide up volume by 15
    # straight away also (for S3M compat)", the mirror for D0x — so the
    # two are a normal slide PLUS a fine one. One sequence at speed 3,
    # then again at speed 6 (A06): D0F from v64, DF0 up into the clip,
    # D0F down into the floor on tick 0 itself, DF0 from v08, D00
    # recalling D0F, K0F and LF0 (both are D here: measured on openmpt
    # and Schism), and two controls, D0E (tick 0 flat) and DFF (fine up,
    # tick 0 only). Until s161 DUET ran D0F one tick late all row
    # (`aciddreams`' v64 D0F chopper, CH05/CH06).
    s, t = song("d0f first tick")
    s.speed = 3
    for pi, head in enumerate((None, "A06")):
        p = s.pattern(rows=64)
        for r, vol, fx in [(0, 64, head), (4, None, "D0F"), (8, 40, "DF0"),
                           (12, 64, "D0F"), (16, 10, "D0F"),
                           (20, 8, "DF0"), (24, 64, "D0F"), (26, None, "D00"),
                           (28, 64, "K0F"), (32, 20, "LF0"),
                           (36, 64, "D0E"), (40, 40, "DFF"),
                           (44, 64, None)]:
            p.set(r, 0, note="C-5" if r == 0 else None,
                  ins=t if r == 0 else 0, vol=vol, fx=fx)
        p.set(48, 0, note="^^^")  # silence judges no end-of-song rounding
        s.orders.append(pi)
    emit(s, "d0f-first-tick.it")

    # amiga-porta-top (s161, XXVII — `tangerine fascination`): A GLIDE
    # PAST THE PERIOD LADDER'S TOP LANDS ON ITS TARGET. Amiga slides
    # (header flag 3 off). One Gxx step is period-domain: f' = 1712*8363
    # * f / (1712*8363 - f*n), and at G#6 (c5 8232) a GF0 step (n = 960)
    # makes the divisor negative. Out of range for Fxx; under Gxx both
    # players go straight to the target. Pairs: G#6 -> A-6 GF0, G#6 ->
    # E-7 GF0, C-5 -> C-3 GF0 (down never leaves the ladder: a control),
    # G#6 -> A-6 G20 (a step in range: a control), G#6 -> A-6 GF0 + G00
    # (the memory). Until s161 DUET cut the voice on the glide's first
    # later tick: +0.553 against openmpt, +1.000 with the law.
    s = Song("amiga porta top", speed=4, tempo=125, linear=False)
    t = s.add_sample("tone", tone(), c5speed=8232, loop=LOOP)
    p = s.pattern(rows=64)
    for r, n, fx in [(0, "G#6", None), (4, "A-6", "GF0"),
                     (8, "G#6", None), (10, "E-7", "GF0"),
                     (24, "C-5", None), (26, "C-3", "GF0"),
                     (32, "G#6", None), (34, "A-6", "G20"),
                     (40, "G#6", None), (42, "A-6", "GF0"), (44, None, "G00")]:
        p.set(r, 0, note=n, ins=t if n else 0, fx=fx)
    p.set(48, 0, note="^^^")
    s.orders = [0]
    emit(s, "amiga-porta-top.it")

    # offset-past-end (s161, XXVII — `tangerine fascination`): AN Oxx PAST
    # THE SAMPLE'S END IS IGNORED — THE NOTE PLAYS FROM ITS START.
    # ITTECH.TXT:489: "Oxx past the sample end will be ignored, unless
    # 'Old Effects' is ON, in which case the Oxx will play from the end
    # of the sample"; IT.TXT:1688 the same. Instrument mode, two unlooped
    # tones (A 28,800 samples, B 1,920 at v40): a note on another
    # instrument past its end (`C-5 02 O50`), the same instrument past
    # its end (`C-5 01 O90`), an offset in range (`C-5 02 O05`, a
    # control), and past the end after the note had ended. openmpt and
    # Schism play all three past-end notes whole; until s161 DUET
    # silenced them (an M4 rule no test ever reached).
    s, t = song("offset past end")
    s.speed = 4
    a = s.add_sample("long", tone(cycles=900))
    b = s.add_sample("short", tone(cycles=60), vol=40)
    ia = s.add_instrument(Instrument("A", sample=a))
    ib = s.add_instrument(Instrument("B", sample=b))
    p = s.pattern(rows=64)
    for r, n, i, fx in [(0, "C-5", ia, None), (4, "C-5", ib, "O50"),
                        (12, "C-5", ia, None), (16, "C-5", ia, "O90"),
                        (24, "C-5", ia, None), (28, "C-5", ib, "O05"),
                        (36, "C-5", ib, None), (40, "C-5", ib, "O50")]:
        p.set(r, 0, note=n, ins=i, fx=fx)
    p.set(48, 0, note="^^^")
    s.orders = [0]
    emit(s, "offset-past-end.it")

    # retrig-y0 (s161, XXVII — `onslaught`): Qxy WITH y = 0 RETRIGGERS
    # ON EVERY LATER TICK. No text says so; measured on openmpt and
    # Schism with a position-ramp probe: `Q60` restarts the note on
    # ticks 1, 2, 3 … at x2/3 each time, and a Q00 with no memory
    # restarts it every tick. On the looped sine, where a restart alone
    # is inaudible, the volume ladders carry it: Q60 (x2/3), Q70 (1/2),
    # QA0 (+2 up from v32), then Q03 and a Q00 recalling it as controls.
    # Until s161 DUET returned early on y = 0 and every ladder read flat.
    s, t = song("retrig y0")
    p = s.pattern(rows=64)
    for r, vol, fx in [(0, 64, "Q60"), (8, 64, "Q70"), (16, 32, "QA0"),
                       (24, 64, "Q03"), (32, 64, "Q00")]:
        p.set(r, 0, note="C-5", ins=t, vol=vol, fx=fx)
        p.set(r + 1, 0, fx=fx)
    p.set(40, 0, note="^^^")
    s.orders = [0]
    emit(s, "retrig-y0.it")

    # dxy-both (s161, XXVII): A Dxy WITH BOTH NIBBLES SET AND NEITHER F
    # DOES NOTHING. ITTECH.TXT:835, "Order of testing: Dx0, D0x, DxF,
    # DFx" — D35 is none of them. Measured on openmpt and Schism: D35,
    # D53 and a D00 recalling D53 all hold the volume; D30 and D05 slide
    # (controls). Until s161 DUET slid a both-nibbles value up by x.
    s, t = song("dxy both nibbles")
    p = s.pattern(rows=64)
    p.set(0, 0, note="C-5", ins=t, vol=32)
    for r, vol, fx in [(4, 32, "D35"), (8, 32, "D53"), (12, 32, "D00"),
                       (16, 32, "D30"), (20, 48, "D05"), (24, 32, "D35")]:
        for k in range(3):
            p.set(r + k, 0, vol=vol if k == 0 else None, fx=fx)
    p.set(32, 0, note="^^^")
    s.orders = [0]
    emit(s, "dxy-both.it")

    # tremor / tremor-oldfx (s165, XXVII.f): Ixy GATES x TICKS ON, y OFF
    # — THE +1 IS OLD EFFECTS' ALONE. ITTECH.TXT:858: "if (x != 0) {
    # ontime = x; if (oldeffects) ontime++; }", the same for y. Measured
    # tick for tick on openmpt and Schism (identical, both DUMB's
    # machine): the gate runs from the row's tick 0, carries across a
    # new note, stands still on a row without an I, and a zero nibble is
    # ONE tick (+1 under Old Effects) where the text would keep the old
    # time. Blocks: I11, I21, I12, I21 -> I10, I21 -> I01, I32 -> I00,
    # I11 with a gap row, I43 — each a fresh note, a key-cut and a rest.
    # Until s165 DUET waited out tick 0 and added one to both times
    # (I11 gated 2 / 2).
    for old, fname in ((False, "tremor.it"), (True, "tremor-oldfx.it")):
        s, t = song("tremor oldfx" if old else "tremor")
        s.old_effects = old
        p = s.pattern(rows=64)
        r = 0
        for b in (["I11"] * 4, ["I21"] * 4, ["I12"] * 4,
                  ["I21", "I10", "I10", "I10"], ["I21", "I01", "I01", "I01"],
                  ["I32", "I00", "I00", "I00"], ["I11", None, "I11", "I11"],
                  ["I43"] * 4):
            for k, fx in enumerate(b):
                p.set(r + k, 0, note="C-5" if k == 0 else None,
                      ins=t if k == 0 else 0, vol=64 if k == 0 else None, fx=fx)
            p.set(r + len(b), 0, note="^^^")
            r += len(b) + 2
        s.orders = [0]
        emit(s, fname)

    # note-cut-sc0 (s165, XXVII.f): SC0 CUTS ON TICK 1, AS SC1 DOES.
    # IT.TXT: "SCx Note cut after x frames" (ITTECH has no entry).
    # Measured on openmpt and Schism: SC0 beside a note, an S00 recalling
    # SC2 and one recalling SC0, SC0 on a row with no note, SC1 and SC0
    # side by side, SC0 under SE1 — every SC0 cuts on tick 1. Until s165
    # DUET's SC0 did nothing: the notes rang on to the next one.
    s, t = song("note cut sc0")
    p = s.pattern(rows=64)
    for r, n, fx in [(0, "C-5", "SC0"), (4, "C-5", "SC2"), (8, "C-5", "S00"),
                     (12, "C-5", "SC0"), (16, "C-5", "S00"),
                     (20, "C-5", None), (22, None, "SC0"),
                     (26, "C-5", "SC1"), (30, "C-5", "SC0"), (34, "C-5", "SC0")]:
        p.set(r, 0, note=n, ins=t if n else 0, vol=64 if n else None, fx=fx)
    p.set(34, 1, fx="SE1")
    p.set(40, 0, note="^^^")
    s.orders = [0]
    emit(s, "note-cut-sc0.it")

    # glissando-snap (s165, XXVII.f): S11 SNAPS A TONE PORTAMENTO UP TO
    # THE SAMPLE'S NEXT SEMITONE. No IT text names S1x (an S3M
    # inheritance); measured with a pitch tracker on openmpt and Schism.
    # A: C-5 -> E-5 G02 under S11 (C#5, D-5, D#5, E-5 — the semitone AT
    # OR ABOVE the running pitch, never the nearest). B: E-5 -> C-5, S10
    # mid-glide (the true pitch at once). C: C-5 -> C-6, the G rows stop
    # after three — openmpt holds the snapped D-5 until the next note,
    # Schism lets go (the oracle's is taken). D: E02 slides on a fresh
    # note: never snapped. E: a sample at c5speed 10000 — ITS ladder,
    # 309.5 c above the first sample's. Until s165 DUET ignored S1x.
    s = Song("glissando snap", speed=6, tempo=125)
    t = s.add_sample("tone", tone(), loop=LOOP)
    u = s.add_sample("tone 10k", tone(), c5speed=10000, loop=LOOP)
    p = s.pattern(rows=128)
    p.set(0, 0, note="C-5", ins=t, fx="S11")
    p.set(1, 0, note="E-5", fx="G02")
    for r in range(2, 16):
        p.set(r, 0, fx="G00")
    p.set(16, 0, note="E-5", ins=t)
    p.set(17, 0, note="C-5", fx="G02")
    for r in range(18, 32):
        p.set(r, 0, fx="G00")
    p.set(22, 0, fx="S10")
    p.set(26, 0, fx="S11")
    p.set(32, 0, note="C-5", ins=t)
    p.set(33, 0, note="C-6", fx="G02")
    for r in range(34, 36):
        p.set(r, 0, fx="G00")
    p.set(40, 0, note="C-5", ins=t)
    for r in range(41, 46):
        p.set(r, 0, fx="E02")
    p.set(48, 0, note="C-5", ins=u)
    p.set(49, 0, note="E-5", fx="G02")
    for r in range(50, 64):
        p.set(r, 0, fx="G00")
    p.set(64, 0, note="^^^")
    s.orders = [0]
    emit(s, "glissando-snap.it")

    # env-sustain: attack to a SUSTAIN-LOOP plateau, note off at row 32
    # (3.84 s) releases it down the 30->80-tick ramp (1.0 s).
    s, t = song("env sustain")
    s.add_instrument(Instrument("organ", sample=t,
        vol_env=Env([(0, 0), (10, 64), (30, 64), (80, 0)], sus=(1, 2))))
    p = s.pattern(rows=64)
    p.set(0, 0, note="C-5", ins=1)
    p.set(32, 0, note="OFF")
    s.orders = [0]
    emit(s, "env-sustain.it")

    # env-loop: a LOOPING envelope tremolos a held note forever —
    # 64->16->64 over 24 ticks (0.48 s period), key never released.
    s, t = song("env loop")
    s.add_instrument(Instrument("trem", sample=t,
        vol_env=Env([(0, 64), (12, 16), (24, 64)], loop=(0, 2))))
    p = s.pattern(rows=64)
    p.set(0, 0, note="C-5", ins=1)
    s.orders = [0]
    emit(s, "env-loop.it")

    # env-carry: the same 4 s decay envelope, retriggered every 6 rows.
    # Rows 0-24: carry OFF, every note RESTARTS the decay (a loudness
    # saw). Rows 32-56: carry ON, the envelope keeps falling straight
    # through the retriggers. One channel, sequential, so mono RMS
    # tells the two stories apart.
    s, t = song("env carry")
    s.add_instrument(Instrument("restart", sample=t,
        vol_env=Env([(0, 64), (200, 0)])))
    s.add_instrument(Instrument("carry", sample=t,
        vol_env=Env([(0, 64), (200, 0)], carry=True)))
    p = s.pattern(rows=64)
    for r in (0, 6, 12, 18):
        p.set(r, 0, note="C-5", ins=1)
    p.set(24, 0, note="CUT")
    for r in (32, 38, 44, 50):
        p.set(r, 0, note="C-5", ins=2)
    p.set(56, 0, note="CUT")
    s.orders = [0]
    emit(s, "env-carry.it")

    # env-pan: a LOOPING pan envelope sweeps hard L -> hard R -> L over
    # 100 ticks (2.0 s). Mono RMS is blind here — judge the L/R split
    # (tools/it-ab.sh does, via its stereo-thirds check).
    s, t = song("env pan")
    s.add_instrument(Instrument("panner", sample=t,
        pan_env=Env([(0, -32), (50, 32), (100, -32)], loop=(0, 2))))
    p = s.pattern(rows=64)
    p.set(0, 0, note="C-5", ins=1)
    s.orders = [0]
    emit(s, "env-pan.it")

    # env-pitch: a looping ±2-semitone pitch-envelope wobble (1.0 s
    # period). RMS is NEARLY BLIND to pitch — this file exists for the
    # parse cross-check and the future vibrato comparator; the A/B only
    # catches catastrophe (silence, wrong duration).
    s, t = song("env pitch")
    s.add_instrument(Instrument("wobble", sample=t,
        pitch_env=Env([(0, 0), (12, 2), (25, 0), (37, -2), (50, 0)],
                      loop=(0, 4))))
    p = s.pattern(rows=64)
    p.set(0, 0, note="C-5", ins=1)
    s.orders = [0]
    emit(s, "env-pitch.it")

    # pitch-scale: THE UNIT-SCALE LADDER (I.3d++) — plateaus of KNOWN
    # pitch-envelope values, each held 50 ticks (1.0 s):
    # 0 +4 +8 +16 +24 +32 0 -8 -24. The openmpt law
    # (ProcessPitchFilterEnvelope) is HALF A SEMITONE per unit — the
    # raw value x8 into the coarse 1/192-octave slide table, magnitude
    # capped at 255 — so the ladder must read 0 +200 +400 +800 +1200
    # +1594 (the 255 cap shaves +32's last 6 cents) 0 -400 -1200 in
    # cents under tools/wav_pitch.py. RMS correlation is BLIND to all
    # of it (the correlation row reads ~1.0 either way); the pitch row
    # in it-ab.sh is the real assertion.
    s, t = song("pitch scale")
    s.add_instrument(Instrument("ladder", sample=t,
        pitch_env=Env([(0, 0), (49, 0), (50, 4), (99, 4), (100, 8),
                       (149, 8), (150, 16), (199, 16), (200, 24),
                       (249, 24), (250, 32), (299, 32), (300, 0),
                       (349, 0), (350, -8), (399, -8), (400, -24),
                       (449, -24)])))
    p = s.pattern(rows=96)
    p.set(0, 0, note="C-5", ins=1)
    s.orders = [0]
    emit(s, "pitch-scale.it")

    # autovib: SAMPLE AUTO-VIBRATO (s32) — one held C-5 on a sample
    # wearing 1_channel_moog's own vibrato bytes: ViS 21 (phase per
    # tick -> 256/21 ticks ~ 4.1 Hz at 20 ms), ViD 22 (peak ±22 FINE
    # slide units = ±34 cents), sweep 80 (full depth at 22*256/80 ~ 70
    # ticks = 1.4 s), sine. The pitch track must show the sweep RAMP
    # then the steady wobble; RMS correlation reads ~1.0 with the
    # feature missing entirely, so the it-ab pitch row is the judge.
    s = Song("autovib", speed=6, tempo=125)
    t = s.add_sample("wobbletone", tone(), loop=LOOP, vib=(21, 22, 80, 0))
    s.add_instrument(Instrument("autovib", sample=t))
    p = s.pattern(rows=96)
    p.set(0, 0, note="C-5", ins=1)
    s.orders = [0]
    emit(s, "autovib.it")

    # nna-keepvol: THE NNA VOLUME LAW (s32) — an outgoing voice keeps
    # the volume it PLAYED at. Four sections: (A) anchor C-5 on the
    # house sine = the in-file gain convention; (B) a bright
    # one-period 96-sample loop at c5 25048 gvl 48 (1_channel_moog's
    # lead regime), bare; (C) the same under vol column 16; (D) v16
    # again but nna=OFF with a v05 SD1 grace retrigger — the outgoing
    # v16 voice must move to the background STILL AT 16. Ours reset
    # it to the sample default first (the ins-column volume reset ran
    # BEFORE the NNA move; openmpt runs CheckNNA before
    # InstrumentChange's reset): +12.04 dB = 64/16 exactly, heard by
    # m64 as "the lead sounds too loud" while every correlation row
    # sat on its pin. Judged by tools/wav_level.py — section D's
    # residual must stay flat inside the bar. The one-line fix moved
    # moog +0.750 -> +0.899.
    s = Song("nna keepvol", speed=6, tempo=125)
    t0 = s.add_sample("anchor", tone(), loop=LOOP)
    saw96 = [int(-95 + 190 * (i / 95.0)) for i in range(96)]
    t1 = s.add_sample("saw96", saw96, c5speed=25048, loop=(0, 96),
                      gvl=48)
    ia = s.add_instrument(Instrument("anchor", sample=t0))
    ib = s.add_instrument(Instrument("regime", sample=t1))
    ig = s.add_instrument(Instrument("grace", sample=t1, nna=NNA_OFF))
    p = s.pattern(rows=96)
    p.set(0, 0, note="C-5", ins=ia)
    p.set(16, 0, note="CUT")
    p.set(20, 0, note="C-6", ins=ib)
    p.set(36, 0, note="CUT")
    p.set(40, 0, note="C-6", ins=ib, vol=16)
    p.set(56, 0, note="CUT")
    p.set(60, 0, note="C-6", ins=ig, vol=16)
    p.set(64, 0, note="C-6", ins=ig, vol=5, fx="SD1")
    p.set(80, 0, note="CUT")
    s.orders = [0]
    emit(s, "nna-keepvol.it")

    # nna-modes: four 16-row sections, one NNA each — CUT (monophonic),
    # CONTINUE (four voices pile up and hold), OFF (each release rides
    # the sustain envelope's 0.3 s tail), FADE (1.28 s fadeout
    # overlaps). All four share one sustain-plateau envelope and
    # fadeout 16; S70 + ^^^ sweep the stack before each next section.
    s, t = song("nna modes")
    for nm, nna in (("nna cut", NNA_CUT), ("nna continue", NNA_CONTINUE),
                    ("nna off", NNA_OFF), ("nna fade", NNA_FADE)):
        s.add_instrument(Instrument(nm, sample=t, nna=nna, fadeout=16,
            vol_env=Env([(0, 64), (10, 64), (25, 0)], sus=(0, 1))))
    p = s.pattern(rows=64)
    for sec in range(4):
        base = sec * 16
        for k, nm in enumerate(("C-5", "E-5", "G-5", "C-6")):
            p.set(base + 4 * k, 0, note=nm, ins=sec + 1)
        p.set(base + 14, 0, fx="S70")  # past-note cut sweeps the tails
        p.set(base + 15, 0, note="CUT")
    s.orders = [0]
    emit(s, "nna-modes.it")

    # fadeout-rates: no envelope, so note-off starts the fade at once.
    # fadeout 16 -> a 1.28 s tail; fadeout 128 -> 0.16 s. The 8:1 tail
    # ratio pins the <<5 fadeout scale (a <<6 misread halves it).
    s, t = song("fadeout rates")
    s.add_instrument(Instrument("fade slow", sample=t, fadeout=16))
    s.add_instrument(Instrument("fade fast", sample=t, fadeout=128))
    p = s.pattern(rows=64)
    p.set(0, 0, note="C-5", ins=1)
    p.set(8, 0, note="OFF")
    p.set(24, 0, note="C-5", ins=2)
    p.set(32, 0, note="OFF")
    s.orders = [0]
    emit(s, "fadeout-rates.it")

    # dpan-priority: WHO WINS when both default pans are set? Three
    # 16-row sections: (1) sample pan hard LEFT + instrument pan hard
    # RIGHT — the verdict; (2) instrument pan alone -> must be RIGHT;
    # (3) sample pan alone -> must be LEFT. openmpt123's render is the
    # judge (tools/it-ab.sh prints the thirds); never transcribe the
    # answer from another tracker's source.
    s = Song("dpan priority", speed=6, tempo=125)
    sl = s.add_sample("tone L", tone(), loop=LOOP, dfp=0x80 | 0)
    sn = s.add_sample("tone", tone(), loop=LOOP, dfp=0)
    s.add_instrument(Instrument("both set", sample=sl, dfp=64, fadeout=128))
    s.add_instrument(Instrument("ins only", sample=sn, dfp=64, fadeout=128))
    s.add_instrument(Instrument("smp only", sample=sl, dfp=0x80 | 32,
                                fadeout=128))
    p = s.pattern(rows=48)
    for sec in range(3):
        p.set(sec * 16, 0, note="C-5", ins=sec + 1)
        p.set(sec * 16 + 14, 0, note="CUT")
    s.orders = [0]
    emit(s, "dpan-priority.it")

    # notemap-split: notes below C-5 play the sine as written; C-5 and
    # up play the TRIANGLE transposed an octave down. The two samples
    # carry different volumes (64 vs 32) so a wrong map is a wrong
    # loudness — visible to RMS, not just to ears.
    s = Song("notemap split", speed=6, tempo=125)
    s1 = s.add_sample("sine", tone(), loop=LOOP)
    s2 = s.add_sample("tri", tri(), vol=32, loop=LOOP)
    ins = Instrument("split", sample=s1, fadeout=128)
    ins.map_range("C-5", "B-9", s2, transpose=-12)
    s.add_instrument(ins)
    p = s.pattern(rows=64)
    for k, nm in enumerate(("C-4", "C-5", "E-4", "E-5",
                            "G-4", "G-5", "C-6", "C-4")):
        p.set(8 * k, 0, note=nm, ins=1)
        p.set(8 * k + 6, 0, note="OFF")
    s.orders = [0]
    emit(s, "notemap-split.it")

    # pps-pan: PITCH-PAN SEPARATION (I.2e) — PPS 32 / PPC C-5, three
    # 16-row sections on one channel: (1) C-4, 12 semitones below the
    # center -> hard LEFT; (2) C-6, 12 above -> hard RIGHT; (3) C-5,
    # the center itself -> centred. The stereo-thirds judge reads
    # L / R / = (tools/wav_lr.py); the formula under test is
    # (note - PPC) * PPS / 2 on the 0..256 pan scale (= /8 on the
    # 0..64 scale), schism-verified, applied at trigger to the MAPPED
    # note.
    s, t = song("pps pan")
    s.add_instrument(Instrument("pitch pan", sample=t, pps=32, ppc=60,
                                fadeout=128))
    p = s.pattern(rows=48)
    for sec, nm in enumerate(("C-4", "C-6", "C-5")):
        p.set(sec * 16, 0, note=nm, ins=1)
        p.set(sec * 16 + 14, 0, note="CUT")
    s.orders = [0]
    emit(s, "pps-pan.it")

    # rand-vol: RANDOM VOLUME VARIATION (I.2e) — RV 50 on an
    # instrument whose gv term sits at HALF (gbv 64 -> iv 32), so the
    # +-50% swing breathes both ways without touching IT's 0..64 clamp.
    # The same C-5 retriggers every OTHER row = 32 independent draws.
    # Judged by tools/wav_swing.py (per-note level CV, both engines in
    # [0.15, 0.35]) — NOT by correlation: the on/off structure
    # dominates Pearson, so a swing-less build correlates BETTER than
    # a differently-swung one (0.90 vs 0.85, measured s28). Ours is
    # fixed-seed deterministic; openmpt re-rolls every render.
    s, t = song("rand vol")
    s.add_instrument(Instrument("swing", sample=t, rv=50, gbv=64,
                                fadeout=128))
    p = s.pattern(rows=64)
    for k in range(32):
        p.set(2 * k, 0, note="C-5", ins=1)
        p.set(2 * k + 1, 0, note="CUT")
    s.orders = [0]
    emit(s, "rand-vol.it")

    # semantics: the PARSE PROBE — every instrument field carries a
    # distinct, asymmetric value, asserted field-by-field by the Zig
    # loader tests (src/it/tests.zig). Not an audio test: mkit and the
    # loader are independent implementations, and this file is where
    # they must agree. Change it and the test together or not at all.
    s = Song("semantics probe", speed=6, tempo=125)
    s.add_sample("alpha", tone(), loop=LOOP)
    s.add_sample("beta", tri(), vol=32, loop=LOOP)
    ins = Instrument("SEMANTICS PROBE ALPHA", filename=b"probe.iti",
        sample=1, nna=NNA_OFF, dct=DCT_NOTE, dca=DCA_FADE, fadeout=37,
        pps=-7, ppc=48, gbv=99, dfp=0x80 | 20, rv=13, rp=27, ifc=0xBC,
        ifr=0x89, mch=5, mpr=17, midibnk=0x0203,
        vol_env=Env([(0, 0), (10, 64), (20, 48), (120, 32)],
                    sus=(1, 2), carry=True),
        pan_env=Env([(0, -32), (64, 32), (128, -32)], loop=(0, 2)),
        pitch_env=Env([(0, 31), (99, -15)], filt=True))
    ins.map_range(60, 71, 2, transpose=-12)
    s.add_instrument(ins)
    p = s.pattern(rows=16)
    p.set(0, 0, note="C-5", ins=1)
    s.orders = [0]
    emit(s, "semantics.it")

    # ---- THE FILTER FOUR (I.3d) — all on the SAW (a sine has nothing
    # for a lowpass to take away). The law under test is
    # schism/openmpt's shared math: fc = 110*2^(c/48 + 1/4) with
    # c = cutoff*(mod+256)/256, damping 10^(-3*res/320), and openmpt's
    # seeding (an ENABLED IFC/IFR half seeds at every trigger, a
    # DISABLED half keeps the channel's value).

    def sawsong(name):
        s = Song(name, speed=6, tempo=125)
        return s, s.add_sample("saw", sawtone(), loop=(0, 64 * 700))

    # flt-static: five 12-row notes — no filter, then IFC 30/60/90/127
    # (res 0). Brightness steps down as the cutoff falls; IFC 127 with
    # no resonance is THE DISABLE RULE (must sound = no filter).
    s, t = sawsong("flt static")
    for co in (None, 30, 60, 90, 127):
        s.add_instrument(Instrument(
            "nofilt" if co is None else f"ifc{co}", sample=t,
            ifc=0 if co is None else 0x80 | co, ifr=0))
    p = s.pattern(rows=64)
    for i in range(5):
        p.set(i * 12, 0, note="C-5", ins=i + 1)
        p.set(i * 12 + 10, 0, note="CUT")
    s.orders = [0]
    emit(s, "flt-static.it")

    # flt-res: IFC 50 held, resonance 0/40/80/120 — the peak grows and
    # the ring sharpens (res 111 is 1_channel_moog's own register).
    s, t = sawsong("flt res")
    for res in (0, 40, 80, 120):
        s.add_instrument(Instrument(f"res{res}", sample=t,
                                    ifc=0x80 | 50, ifr=0x80 | res))
    p = s.pattern(rows=64)
    for i in range(4):
        p.set(i * 12, 0, note="C-5", ins=i + 1)
        p.set(i * 12 + 10, 0, note="CUT")
    s.orders = [0]
    emit(s, "flt-res.it")

    # flt-env: the pitch envelope in its FILTER role (bit 7), values
    # SIGNED like the pitch role (ITTECH): +32 = the no-envelope
    # neutral, 0 = cutoff x1, -32 = shut. Open -> shut over 2 s ->
    # half-open; IFC 127 + res 40 so the sweep is the whole story.
    s, t = sawsong("flt env")
    s.add_instrument(Instrument(
        "sweep", sample=t, ifc=0x80 | 127, ifr=0x80 | 40,
        pitch_env=Env([(0, 32), (100, -32), (200, 0)], filt=True)))
    p = s.pattern(rows=64)
    p.set(0, 0, note="C-5", ins=1)
    s.orders = [0]
    emit(s, "flt-env.it")

    # flt-zxx: Zxx through IT's default macro config on a NO-FILTER
    # instrument — Z60/Z40/Z20/Z10 stepping the cutoff down (SF0 = set
    # cutoff), Z30 half-way back, then Z88/Z8F = fixed macros, i.e.
    # resonance 64 then 120 at the held cutoff. Zxx has NO memory:
    # Z00 would mean cutoff 0, not "repeat".
    s, t = sawsong("flt zxx")
    s.add_instrument(Instrument("plain", sample=t))
    p = s.pattern(rows=64)
    p.set(0, 0, note="C-5", ins=1)
    for i, co in enumerate((0x60, 0x40, 0x20, 0x10)):
        p.set(8 + i * 8, 0, fx=f"Z{co:02X}")
    p.set(40, 0, fx="Z30")
    p.set(48, 0, fx="Z88")
    p.set(56, 0, fx="Z8F")
    s.orders = [0]
    emit(s, "flt-zxx.it")

    # ---- tick-residue (s147, T4) — THE ONE FILE WHOSE TICK DOES NOT
    # DIVIDE. Every other file in this directory runs at tempo 125,
    # where a tick at 48 kHz is 960 samples EXACTLY — so for 147
    # sessions the synthetic corpus could not see how the engine
    # resolves a fractional tick, and it did it differently from every
    # other player (a remainder carry, average-exact; openmpt and
    # schismtracker both floor per tick and discard the residue). The
    # blindness was by construction, and this file is the cure: four
    # tempos whose ticks are all fractional, so the two laws diverge
    # from the first row and keep diverging.
    #
    #   tempo 176 speed  6 -> 681.818 samples/tick (residue .818)
    #   tempo 110 speed  6 -> 1090.909            (.909)
    #   tempo 241 speed 12 -> 497.925             (.925, the fattest
    #                                              residue under 255)
    #   tempo 176 speed  6 again, through a Txx/Axx round trip
    #
    # The tempo CHANGES are the second half of the law: a tick is
    # floored at the tempo standing when it starts, so an engine that
    # rounded, or that carried across a Txx, drifts differently again.
    # Drum hits on every beat with silence between them is what makes
    # an RMS envelope correlation able to see it at all: over the
    # three passes the two laws end ~105 ms apart, which no global lag
    # search can align away.
    s = Song("tick residue", speed=6, tempo=176)
    kd = s.add_sample("kick", kick())
    sn = s.add_sample("snare", snare())
    hh = s.add_sample("hat", hat())
    s.add_instrument(Instrument("kick", sample=kd))
    s.add_instrument(Instrument("snare", sample=sn))
    s.add_instrument(Instrument("hat", sample=hh))

    def beat(p, rows=64, fx0=()):
        """One bar of the same figure, so every pattern differs only in
        its CLOCK: kick on the beat, snare on 2 and 4, hat on eighths.
        `fx0` rides row 0 of channels 0.. — the clock command sits ON a
        cell that plays, the way a real module writes it."""
        for r in range(rows):
            for ch, kw in ((0, dict(ins=1)), (1, dict(ins=2)),
                           (2, dict(ins=3, vol=40 if r % 4 else 56))):
                hit = (ch == 0 and r % 4 == 0) or \
                      (ch == 1 and r % 16 == 8) or \
                      (ch == 2 and r % 2 == 0)
                f = fx0[ch] if (r == 0 and ch < len(fx0)) else None
                if not hit and not f:
                    continue
                p.set(r, ch, note="C-5" if hit else None,
                      fx=f, **(kw if hit else {}))

    p = s.pattern(rows=64)
    beat(p)                                    # header tempo: 176 / 6
    p = s.pattern(rows=64)
    beat(p, fx0=("T6E",))                      # -> 110, still speed 6
    p = s.pattern(rows=64)
    beat(p, fx0=("TF1", "A0C"))                # -> 241, speed 12
    p = s.pattern(rows=64)
    beat(p, fx0=("TB0", "A06"))                # back to 176 / 6
    s.orders = [0, 1, 2, 3] * 3
    emit(s, "tick-residue.it")

    # ---- surround (s147, T5) — IT SURROUND, THE PHASE-INVERTED CENTRE.
    # ITTECH's channel-pan byte has a value that is not a position:
    # "32 = central pan, 100 = Surround sound", and IT.TXT gives it an
    # effect too (S91, "Set surround sound!"). It mixes DEAD CENTRE with
    # one side's sign flipped, so a Pro Logic decoder steers it to the
    # rear and a MONO FOLD-DOWN CANCELS IT TO NOTHING. DUET centred it
    # and never flipped anything for 147 sessions; the synthetic corpus
    # had no file that asked, while FORTY of the seventy-one leads in
    # local/_leads/ use one road or the other.
    #
    # The mono sum is what this file is built for: the eight blocks
    # alternate LOUD / SILENT by construction, and an engine that does
    # not implement surround plays them ALL loud — a flat envelope, so
    # the correlation collapses instead of drifting.
    #
    #   block 0 (r00) ch1, plain centre pan          LOUD
    #   block 1 (r08) ch2, header pan 100            SILENT
    #   block 2 (r16) ch3, S91 the row before        SILENT
    #   block 3 (r24) ch3, S90 the row before        LOUD
    #   block 4 (r32) ch2, X80 the row before        LOUD
    #   block 5 (r40) ch2, S91 again                 SILENT
    #   block 6 (r48) ch2, S88 the row before        LOUD
    #   block 7 (r56) ch2, S91 again                 SILENT
    #
    # Blocks 4 and 6 are IT.TXT's own reset rule under S91 — "issuing
    # either Xxx or S8x will cause the surround sound to be reset" —
    # and they are the reason the pan command sits one row AHEAD of the
    # note: a flag that survives a row is the thing being pinned, and
    # no same-row ordering question can muddy the reading.
    s, t = song("surround")
    s.chan_pan[1] = 100  # channel 2 is surround from the header
    s.add_instrument(Instrument("tone", sample=t))
    p = s.pattern(rows=64)
    p.set(0, 0, note="C-5", ins=1)          # centre control
    p.set(7, 0, note="^^^")
    p.set(8, 1, note="C-5", ins=1)          # header surround
    p.set(15, 1, note="^^^")
    p.set(16, 2, fx="S91")                  # arm by effect
    p.set(17, 2, note="C-5", ins=1)
    p.set(23, 2, note="^^^")
    p.set(24, 2, fx="S90")                  # disarm by effect
    p.set(25, 2, note="C-5", ins=1)
    p.set(31, 2, note="^^^")
    p.set(32, 1, fx="X80")                  # Xxx resets the header's
    p.set(33, 1, note="C-5", ins=1)
    p.set(39, 1, note="^^^")
    p.set(40, 1, fx="S91")                  # re-arm
    p.set(41, 1, note="C-5", ins=1)
    p.set(47, 1, note="^^^")
    p.set(48, 1, fx="S88")                  # S8x resets it too
    p.set(49, 1, note="C-5", ins=1)
    p.set(55, 1, note="^^^")
    p.set(56, 1, fx="S91")                  # and it arms again after
    p.set(57, 1, note="C-5", ins=1)
    p.set(63, 1, note="^^^")
    s.orders = [0]
    emit(s, "surround.it")

    # ---- play-backward (s147, T7) — S9E / S9F, THE DIRECTION.
    # ModPlug's two S9x extensions: S9F plays the sample BACKWARD, S9E
    # puts it forward again. Neither is in ITTECH.TXT or IT.TXT, and
    # DUET ignored both until s147 — while SEVEN of the thirty leads
    # still scoring under 0.90 carry S9F against NONE of the forty-one
    # that came back OK, and tests/corpus/ had not one file with any
    # S9x past S91.
    #
    # THE SIGNAL IS THE SAMPLE'S OWN ENVELOPE, not its waveform: three
    # equal bursts at falling levels (110 / 48 / 14, a 17 dB range)
    # with silent gaps. Forward it reads LOUD-MID-QUIET; reversed it
    # reads QUIET-MID-LOUD, which an RMS-envelope correlation cannot
    # miss. A ramp would have been blind here — reversing a sawtooth
    # leaves its envelope flat.
    #
    #   block 0 (r00)  ins 1, plain note              FORWARD (control)
    #   block 1 (r08)  ins 1, note + S9F              BACKWARD whole
    #   block 2 (r16)  ins 1, note, S9F two rows on   turn in place, then
    #                                                 backward off the
    #                                                 start = SILENCE
    #   block 3 (r24)  ins 1, note + S9E              FORWARD (a no-op)
    #   block 4 (r32)  ins 1, note + S9F, S9E at r34  back, then forward
    #   block 5 (r40)  ins 2, forward LOOP + S9F      loops BACKWARD
    #   block 6 (r48)  ins 3, PING-PONG loop + S9F    starts backward,
    #                                                 then bounces
    #   block 7 (r56)  ins 4, SUSTAIN loop + S9F,     backward swells,
    #                  === at r59                     then the release
    #                                                 turns it FORWARD
    #   block 8 (r64)  ins 5, SUSTAIN PING-PONG        backward, then it
    #                  + S9F, === at r67               bounces; then the
    #                                                  release turns it
    #
    # Blocks 0 and 3 are the two an engine with no S9x gets right; the
    # other seven are what it gets wrong, which is why the file scores
    # +1.000 with the command and far less without it. Blocks 5-8 are
    # also the corpus's FIRST coverage of a ping-pong loop and of both
    # sustain loop kinds — mkit could not write those flags before.
    BURST = 1200
    GAP = 200

    def bursts():
        out = []
        for amp in (110, 48, 14):
            if out:
                out += [0] * GAP
            for i in range(BURST):
                out.append(int(round(amp * math.sin(2 * math.pi * i / 20))))
        return out  # 4000 frames: 3 bursts, 2 gaps

    s = Song("play backward", speed=6, tempo=125)
    b = bursts()
    FULL = (0, len(b))
    one = s.add_sample("burst", b)                       # no loop
    lp = s.add_sample("burst loop", b, loop=FULL)
    pp = s.add_sample("burst bidi", b, loop=FULL, pingpong=True)
    su = s.add_sample("burst sus", b, sus=FULL)
    sp = s.add_sample("burst sus bidi", b, sus=FULL, sus_pingpong=True)
    for n, smp in (("one", one), ("loop", lp), ("bidi", pp),
                   ("sus", su), ("sus bidi", sp)):
        s.add_instrument(Instrument(n, sample=smp))
    p = s.pattern(rows=72)
    p.set(0, 0, note="C-5", ins=1)                       # forward control
    p.set(8, 0, note="C-5", ins=1, fx="S9F")             # backward whole
    p.set(16, 0, note="C-5", ins=1)                      # turn in place...
    p.set(18, 0, fx="S9F")                               # ...and run out
    p.set(24, 0, note="C-5", ins=1, fx="S9E")            # S9E = no-op
    p.set(32, 0, note="C-5", ins=1, fx="S9F")            # back...
    p.set(34, 0, fx="S9E")                               # ...then forward
    p.set(40, 0, note="C-5", ins=2, fx="S9F")            # a loop, backward
    p.set(47, 0, note="^^^")
    p.set(48, 0, note="C-5", ins=3, fx="S9F")            # ping-pong, backward
    p.set(55, 0, note="^^^")
    p.set(56, 0, note="C-5", ins=4, fx="S9F")            # sustain, backward
    p.set(59, 0, note="===")                             # the release turns it
    p.set(64, 0, note="C-5", ins=5, fx="S9F")            # sustain ping-pong
    p.set(67, 0, note="===")
    s.orders = [0]
    emit(s, "play-backward.it")

    # ---- panbrello (s147, XXV.f) — Yxy AND ITS S5x WAVEFORM SELECTOR.
    # NATIVE IT, not a ModPlug extension: IT.TXT names it ("Panbrello
    # with speed x, depth y" — Jeffrey Lim coined the word "late one
    # night after a friend suggested that there should be a random pan
    # position command") and ITTECH.TXT gives the two implementation
    # facts, "a table 4 times larger (hence 4 times slower) than
    # vibrato or tremelo" and "if the waveform is set to random, then
    # the 'speed' part of the command is interpreted as a delay".
    # DUET ran neither for 147 sessions, while ELEVEN of m64's hundred
    # talk songs use Yxy and tests/corpus/ had not one file with it.
    #
    # THE SIGNAL IS STEREO, AND IT HAS TO BE. Every other row in
    # tools/it-ab.sh scores an RMS-envelope correlation over a MONO
    # DOWNMIX, and a mono sum is very nearly invariant to where a
    # signal is panned — such a row would pass whether or not this file
    # plays. So this one is judged by tools/wav_lr.py: SEVEN sections,
    # one per block, each an unambiguous side. Each block lives on its
    # OWN CHANNEL so its panbrello position starts at zero and nothing
    # carries in from the block before.
    #
    #   ours    R  L  =  R  R  =  =
    #   no Yxy  =  =  =  =  =  L  =
    #
    #   block 0 ch1  SINE, the positive half (Y1F, 120 ticks)       R
    #   block 1 ch2  THE HOLD: three rows of YFF park it left       L
    #   block 2 ch3  ... and X80 CLEARS the park                    =
    #   block 3 ch4  SQUARE: UNIPOLAR, 64 then 0, never -64         R
    #   block 4 ch5  RAMP DOWN, a slow right-to-centre fall         R
    #   block 5 ch6  THE BASE: X00 hard left + a +120 swing         =
    #   block 6 ch7  RANDOM (S53): the speed nibble is a DELAY      =
    #
    # Block 3 is the one that separates IT's square from the bipolar
    # one this tree's vibrato/tremolo carry: unipolar it averages +64
    # and reads RIGHT, bipolar it averages zero and reads CENTRE.
    # Block 5 reads the other way round — CENTRE with panbrello, LEFT
    # without — because Yxy rides the pan the channel already has.
    # Block 6 is STOCHASTIC in both engines (ours draws from the
    # channel LCG, openmpt from its own): only the '=' is claimed, its
    # numbers are never pinned.
    #
    # SPEED 4, not the corpus's usual 6: a block has to be a whole
    # number of rows AND a whole number of the waveform's half-cycles,
    # and 128 ticks is 32 rows only at speed 4.
    s = Song("panbrello", speed=4, tempo=125)
    t = s.add_sample("tone", tone(), loop=LOOP)
    s.add_instrument(Instrument("tone", sample=t))

    def block(ch, head_fx, cells):
        """one 32-row pattern: the note + a set-up effect on row 0, the
        block's own cells after it, and a cut on the last row."""
        q = s.pattern(rows=32)
        q.set(0, ch, note="C-5", ins=1, fx=head_fx)
        for r, fx in cells:
            q.set(r, ch, fx=fx)
        q.set(31, ch, note="^^^")
        s.orders.append(len(s.patterns) - 1)

    s.orders = []
    # 0 — the plain oscillation: speed 1 walks entry 0 to 119 over the
    # block, which is the sine's whole positive half. RIGHT throughout.
    block(0, "S50", [(r, "Y1F") for r in range(1, 31)])
    # 1 — THE HOLD. Three rows of YFF (12 ticks at speed 15) land the
    # read on entry 165, the sine at -50, and then the effect column
    # goes empty: the offset STAYS and the pan is parked at 35/256 for
    # twenty-seven rows. An engine that drops the offset with the
    # command plays this block dead centre.
    block(1, "S50", [(r, "YFF") for r in (1, 2, 3)])
    # 2 — ... and what ENDS the park: the same three rows, then an X80.
    # A command that SETS a pan clears the hold; a key-off and a pan
    # SLIDE do not (that half is the unit test's).
    block(2, "S50", [(r, "YFF") for r in (1, 2, 3)] + [(5, "X80")])
    # 3 — THE SQUARE IS UNIPOLAR. Speed 4 runs nearly two full cycles,
    # so the block averages +64 of pan, not zero.
    block(3, "S52", [(r, "Y4F") for r in range(1, 31)])
    # 4 — THE RAMP falls 64 -> 4 over the block: one slow sweep from
    # hard right back towards the middle, the shape you can hear.
    block(4, "S51", [(r, "Y1F") for r in range(1, 31)])
    # 5 — THE BASE. X00 puts the channel hard left; the +120 square
    # swing lands it at 120/256, which is CENTRE. Without panbrello the
    # block is hard left — the one block that reads the other way.
    block(5, "X00", [(1, "S52")] + [(r, "Y1F") for r in range(2, 31)])
    # 6 — RANDOM: a fresh value every `speed` ticks (ITTECH's delay),
    # depth 8 so the swing is +-64 and the block cannot leave centre.
    block(6, "S53", [(r, "Y48") for r in range(1, 31)])
    emit(s, "panbrello.it")

    # ---- dpan-restore (s147, XXV.i) — THE DEFAULT PAN IS THE NOTE'S,
    # NOT THE CHANNEL'S. ITTECH's sample header gives DfP as "Default
    # Pan. Bits 0->6 = Pan value, Bit 7 ON to USE" and says nothing
    # about how long it lasts; DUET read it as a channel assignment
    # and wrote it straight into the channel, so ONE default-panned
    # note took the channel's pan — and its SURROUND flag — for the
    # rest of the song. Measured on openmpt (and schism carries the
    # rule under the quirk it names IT_DO_NOT_OVERRIDE_CHANNEL_PAN):
    # the default pan lasts for THAT NOTE, the channel's own pan is
    # parked, and the next NEW NOTE gets it back.
    #
    # SAMPLE MODE on purpose — tests/corpus/ is nearly all instrument
    # mode, while the file that found this (techno/majestic.it, IT
    # 2.14-stamped) is a sample-mode module whose two surround lead
    # channels lost the flag at 1:08 to a centred default-pan sample
    # and never got it back.
    #
    # Eight 8-row blocks, and BOTH judges are needed, because the
    # defect has a mono face and a stereo face:
    #
    #   block 0 (r00) ch1 plain          SURROUND      mono SILENT  =
    #   block 1 (r08) ch1 dfp centre     centre        mono LOUD    =
    #   block 2 (r16) ch1 plain          SURROUND back mono SILENT  =
    #   block 3 (r24) ch1 dfp hard R     right         mono LOUD    R
    #   block 4 (r32) ch1 plain          SURROUND back mono SILENT  =
    #   block 5 (r40) ch2 X00 the row before, plain    mono LOUD    L
    #   block 6 (r48) ch2 dfp hard R     right         mono LOUD    R
    #   block 7 (r56) ch2 plain          Xxx pan back  mono LOUD    L
    #
    # An engine that latches the default pan plays blocks 2 and 4 as
    # plain centre and hard right — LOUD where the mono sum must
    # cancel — and block 7 hard right instead of back at the Xxx pan.
    # The side signature is the only judge that can see block 7 (a
    # mono downmix is very nearly invariant to pan, F44); the mono
    # correlation is the only one that can see blocks 2 and 4 (a
    # surround voice reads '=' on stereo sides exactly like a centre
    # pan — only the SIGN differs, the note under surround.it).
    # The pan command sits one row AHEAD of the note, as surround.it's
    # does, so no same-row ordering question can muddy the reading.
    s = Song("dpan restore", speed=6, tempo=125)
    plain = s.add_sample("plain", tone(), loop=LOOP, dfp=0)
    ctr = s.add_sample("dfp ctr", tone(), loop=LOOP, dfp=0x80 | 32)
    right = s.add_sample("dfp R", tone(), loop=LOOP, dfp=0x80 | 64)
    s.chan_pan[0] = 100  # channel 1 is surround from the header
    p = s.pattern(rows=64)
    for blk, (chan, smp) in enumerate([(0, plain), (0, ctr), (0, plain),
                                       (0, right), (0, plain), (1, plain),
                                       (1, right), (1, plain)]):
        p.set(blk * 8, chan, note="C-5", ins=smp)
        p.set(blk * 8 + 7, chan, note="^^^")
    p.set(39, 1, fx="X00")  # channel 2 hard LEFT, one row ahead
    s.orders = [0]
    emit(s, "dpan-restore.it")

    # ---- order-oor (s152, XXV C5a) — THE ORDER LIST'S OUT-OF-RANGE
    # ENTRY. ITTECH's Orders paragraph is four lines long — "Valid
    # values are from 0->199. 255 = '---', End of song marker. 254 =
    # '+++', Skip to next order" — and says nothing about a value that
    # is valid by that sentence and still names a pattern the file does
    # not have. Measured on openmpt (both `--info` and a render, over
    # seven detected tracker stamps from IT 2.00 to OpenMPT and the
    # 200..253 band as well as the ordinary one): such an entry is
    # SKIPPED, exactly like `+++`, and the law does not branch on the
    # stamp.
    #
    # DUET played it as an empty 64-row pattern — THE SLOT LAW makes
    # all 256 slots exist, so the guard that asked `>= patterns.len`
    # could never fire — and eight real modules ran 1.6 to 35.5 s long
    # because of it (`local/techno/green azid.it` +30.65 on six such
    # entries).
    #
    # THE FILE CARRIES BOTH CLAUSES, because the second is what makes
    # the first hard: FOUR patterns are declared, and the fourth is
    # DECLARED AND EMPTY. An entry past the count costs NOTHING; a
    # declared one costs its 64 rows even though there is not a cell in
    # it. An engine that cannot tell them apart is wrong twice.
    #
    #   order 0 -> pattern 0   32 rows, a ladder        3.84 s
    #   order 1 -> 5           past PatNum 4            SKIPPED
    #   order 2 -> pattern 1   32 rows, a ladder        3.84 s
    #   order 3 -> pattern 3   declared, EMPTY, 64 rows 7.68 s SILENT
    #   order 4 -> 200         ITTECH's invalid band    SKIPPED
    #   order 5 -> pattern 2   32 rows, a ladder        3.84 s
    #
    # 19.2 s played right; 34.56 s if the two skips cost a pattern
    # each — and because the gaps are in the MIDDLE, everything after
    # the first one is displaced in time, so the correlation collapses
    # instead of merely truncating. The last row of every ladder is a
    # `^^^`, so the declared-empty pattern is DIGITAL SILENCE and the
    # two kinds of gap are the two things an envelope can see.
    s, t = song("order oor")
    LADDER = [64, 20, 48, 12, 56, 28, 40, 8]  # adjacent rows differ hard
    NOTES = ["C-5", "D-5", "E-5", "G-5", "A-5", "C-6", "D-6", "E-6"]
    for idx in range(3):
        pat = s.pattern(rows=32)
        for r in range(31):
            pat.set(r, 0, note=NOTES[(idx * 3 + r) % 8], ins=t,
                    vol=LADDER[(idx * 5 + r) % 8])
        pat.set(31, 0, note="^^^")
    s.pattern(rows=64)  # pattern 3: DECLARED, and not one cell in it
    s.orders = [0, 5, 1, 3, 200, 2]
    emit(s, "order-oor.it")

    # ---- mono-flag / mono-flag-stereo (s153, XXV C7) — THE HEADER'S
    # STEREO FLAG, AND THE ONE BIT THAT IS THE WHOLE DIFFERENCE BETWEEN
    # THE TWO FILES. ITTECH.TXT:49 gives the bit and nothing else
    # ("Flags: Bit 0: On = Stereo, Off = Mono"), but IT.TXT's SONG
    # VARIABLES page — the screen every other Flags bit comes from —
    # says what it DOES: "Playback - Mono: When you select mono
    # playback, all stereo commands are essentially ignored", and two
    # entries above it, of the separation, "This value has no
    # significance unless stereo playback is selected".
    #
    # So the law is: a mono-flagged song plays DEAD CENTRE, and every
    # road to a pan goes with it. Eight blocks, eight roads, one per
    # channel so nothing carries in:
    #
    #                                     mono    stereo twin
    #   block 0 ch1  header pan 0           =         L
    #   block 1 ch2  header pan 64          =         R
    #   block 2 ch3  header pan 100         =         =   (SURROUND:
    #                                                      equal RMS
    #                                                      either way —
    #                                                      only the mono
    #                                                      SUM sees it)
    #   block 3 ch4  X00, the fine pan      =         L
    #   block 4 ch5  S8F, the coarse pan    =         R
    #   block 5 ch6  the sample's DfP       =         L
    #   block 6 ch7  Y8F over S52           =         R   (PANBRELLO:
    #                                                      the unipolar
    #                                                      square rides
    #                                                      right of the
    #                                                      base pan)
    #   block 7 ch8  header pan 32          =         =   (the control)
    #
    # THE ORACLE CANNOT JUDGE THE MONO FILE. openmpt does not implement
    # this flag at all — measured over ELEVEN tracker stamps including
    # Impulse Tracker 1.01's own, the render byte-identical to the same
    # file with the bit set — so it plays the mono file exactly as it
    # plays the twin. That is why the pair exists: the TWIN is judged
    # against openmpt the ordinary way and proves every one of the eight
    # roads still pans, and the MONO file is judged against the written
    # signature above (tools/it-ab.sh's `panruled` row) plus the unit
    # test in player.zig.
    #
    # Blocks 2 and 6 are the ones a 152-session-old DUET got wrong: it
    # forced the pan POSITION to centre and then let surround and
    # panbrello past the override anyway.
    #
    # Speed 6, 16 rows a block: 96 ticks, which is exactly three cycles
    # of the panbrello square at speed 8 (the table steps `speed`
    # entries a tick over 256 entries), so block 6 is a whole number of
    # cycles and its average is the square's own, not a phase accident.
    def mono_flag(stereo, fname):
        s = Song("mono flag", speed=6, tempo=125, stereo=stereo)
        t = s.add_sample("tone", tone(), loop=LOOP)
        left = s.add_sample("dfp L", tone(), loop=LOOP, dfp=0x80 | 0)
        s.chan_pan[0] = 0     # block 0 — hard left from the header
        s.chan_pan[1] = 64    # block 1 — hard right from the header
        s.chan_pan[2] = 100   # block 2 — SURROUND from the header
        s.chan_pan[6] = 32    # block 6 — panbrello rides a centred base
        for blk, (ch, smp, head, rest) in enumerate([
            (0, t, None, None),
            (1, t, None, None),
            (2, t, None, None),
            (3, t, "X00", None),
            (4, t, "S8F", None),
            (5, left, None, None),
            (6, t, "S52", "Y8F"),
            (7, t, None, None),
        ]):
            q = s.pattern(rows=16)
            q.set(0, ch, note="C-5", ins=smp, fx=head)
            if rest:
                for r in range(1, 15):
                    q.set(r, ch, fx=rest)
            q.set(15, ch, note="^^^")
            s.orders.append(blk)
        emit(s, fname)

    mono_flag(False, "mono-flag.it")
    mono_flag(True, "mono-flag-stereo.it")

    # midi-macros: THE EMBEDDED MIDI CONFIGURATION, a parse probe like
    # semantics.it (src/it/tests.zig asserts it, s164's test). OpenMPT's
    # ZxxSecrets.it asked first; that file is not ours to pass on, so
    # this one carries the same kinds of slot: SF0 and SF1 with one of
    # the two letters no document names (h = the host channel, o = the
    # last Oxx), SF2 EMPTY where IT's own table is empty too, Z80-Z8F as
    # IT ships them, and three fixed macros that are one MIDI status byte
    # each. Two entries of edit history stand in front of the block and
    # are not zero, so a reader that does not step over them reads
    # garbage. One empty 32-row pattern, no sample: nothing sounds.
    s = Song("midi macros")
    s.history = [bytes((0x9C, 0x5B, 0x41, 0x63, 0x10, 0x27, 0, 0)),
                 bytes((0x9D, 0x5B, 0x07, 0x5A, 0x20, 0x4E, 0, 0))]
    s.midi_cfg = {9: "F0F000h", 10: "F0F000o"}
    for i in range(16):
        s.midi_cfg[25 + i] = f"F0F001{i * 8:02X}"
    for z, text in ((0xFA, "FA"), (0xFC, "FC"), (0xFF, "FF")):
        s.midi_cfg[25 + z - 0x80] = text
    s.pattern(rows=32)
    s.orders = [0]
    emit(s, "midi-macros.it")


def patloop_corpus(dirpath):
    """tests/corpus/patloop/ — the IT pattern-loop TRANSPORT laws
    (I.3d+), one construct per file, every position stream verified
    against libopenmpt before pinning (session 31). The flow cells sit
    on channels 0-1 (their LEFT/RIGHT arrangement IS the semantics);
    channel 2 plays a note EVERY ROW down a per-row volume ladder, so
    the row walk itself is the RMS envelope — a transport that walks
    one row differently scores visibly, which a sustained tone cannot
    do (the first draft held one note and correlation had no shape to
    grip). Speed 6 / tempo 125: row = 120 ms.
    """
    import os
    os.makedirs(dirpath, exist_ok=True)
    LADDER = [64, 20, 48, 12, 56, 28, 40, 8]  # adjacent rows differ hard
    NOTES = ["C-5", "D-5", "E-5", "G-5", "A-5", "C-6", "D-6", "E-6"]

    def song(name):
        s = Song(name, speed=6, tempo=125)
        return s, s.add_sample("tone", tone(), loop=(0, 32 * 260))

    def rungs(s, pat, base):
        """a note every row on channel 2, volume laddered per row"""
        for r in range(pat.rows):
            pat.set(r, 2, note=NOTES[(base + r) % 8], ins=1,
                    vol=LADDER[(base + r) % 8])

    def emit(s, fname):
        n = s.write(os.path.join(dirpath, fname))
        print(f"wrote {dirpath}/{fname} ({n} bytes)")

    # patloop-armcarry: SB4 on the same row as a B01 RIGHT of it. The
    # jump wins the row — but the count ARMS anyway, carries through
    # pat1's B00 restart, and decrements once per pass: five distinct
    # states, and the sixth arrival at (0,0) ends the song. 20 rows,
    # 2.40 s (openmpt-traced).
    s, t = song("patloop armcarry")
    p0 = s.pattern(rows=2)
    p0.set(0, 0, fx="SB0")
    p0.set(1, 0, fx="SB4")
    p0.set(1, 1, fx="B01")
    rungs(s, p0, 0)
    p1 = s.pattern(rows=2)
    p1.set(1, 0, fx="B00")
    rungs(s, p1, 4)
    s.orders = [0, 1]
    emit(s, "patloop-armcarry.it")

    # patloop-listend: the same armed count, but (0,0) is reached by
    # walking off the ORDER LIST — IT wraps to order 0 and the carried
    # state still drives five passes. Same 20 rows, 2.40 s.
    s, t = song("patloop listend")
    p0 = s.pattern(rows=2)
    p0.set(0, 0, fx="SB0")
    p0.set(1, 0, fx="SB4")
    p0.set(1, 1, fx="B01")
    rungs(s, p0, 0)
    p1 = s.pattern(rows=2)
    rungs(s, p1, 4)
    s.orders = [0, 1]
    emit(s, "patloop-listend.it")

    # patloop-plain: the control row — SB0 / SB4 with no jumps: rows
    # 0-1 play five times (x+1), then pat1, then the wrap ends it.
    # 12 rows, 1.44 s.
    s, t = song("patloop plain")
    p0 = s.pattern(rows=2)
    p0.set(0, 0, fx="SB0")
    p0.set(1, 0, fx="SB4")
    rungs(s, p0, 0)
    p1 = s.pattern(rows=2)
    rungs(s, p1, 4)
    s.orders = [0, 1]
    emit(s, "patloop-plain.it")

    # patloop-carrytarget: pat0 loops rows 1-3 twice, the expiry bumps
    # the target to 4 (kITPatternLoopTargetReset); pat1's SB1 has NO
    # SB0 and jumps FORWARD to that carried row 4, skipping its own
    # row 3. The wrap pass dies at (0,2) — its count=1 state was
    # recorded during pass one's loop. 19 rows (openmpt-traced).
    s, t = song("patloop carrytarget")
    p0 = s.pattern(rows=8)
    p0.set(1, 0, fx="SB0")
    p0.set(3, 0, fx="SB1")
    rungs(s, p0, 0)
    p1 = s.pattern(rows=8)
    p1.set(2, 0, fx="SB1")
    rungs(s, p1, 3)
    s.orders = [0, 1]
    emit(s, "patloop-carrytarget.it")

    # patloop-breakinflight: a Cxx on a row while ANOTHER channel's
    # count is in flight (armed in pat0, beaten by B01). IT's law: only
    # a loop jump ON THE SAME ROW suppresses a break — the foreign
    # count does NOT (schism suppresses here; the oracle says fire).
    # C01 lands row 1 of pat2 every pass; five passes to cycle the
    # carried count. 30 rows, 3.60 s (openmpt-traced).
    s, t = song("patloop breakinflight")
    p0 = s.pattern(rows=2)
    p0.set(0, 0, fx="SB0")
    p0.set(1, 0, fx="SB4")
    p0.set(1, 1, fx="B01")
    rungs(s, p0, 0)
    p1 = s.pattern(rows=4)
    p1.set(0, 1, fx="C01")
    rungs(s, p1, 2)
    p2 = s.pattern(rows=4)
    rungs(s, p2, 5)
    s.orders = [0, 1, 2]
    emit(s, "patloop-breakinflight.it")

    # patloop-pastend: pat0's SB1 has no SB0 (loops to row 0, expiry
    # bump = row 8); pat1's SB1 inherits target 8 >= its 4 rows, so the
    # loop falls through to the NEXT ORDER, row 0
    # (LoopStartAfterPatternEnd.it). The wrap dies at (0,0), whose
    # count=1 state was recorded on pat0's loop return. 22 rows.
    s, t = song("patloop pastend")
    p0 = s.pattern(rows=8)
    p0.set(7, 0, fx="SB1")
    rungs(s, p0, 0)
    p1 = s.pattern(rows=4)
    p1.set(1, 0, fx="SB1")
    rungs(s, p1, 3)
    p2 = s.pattern(rows=4)
    rungs(s, p2, 6)
    s.orders = [0, 1, 2]
    emit(s, "patloop-pastend.it")

    # patloop-fullcount (s154, XXV C5b) — THE LOOP THAT MUST RUN ITS
    # WHOLE COUNT. Every other file here pins what the transport DOES;
    # this one pins the thing that decides when a render is OVER, and
    # the two are not the same machine. An offline render ends at the
    # first arrival it has seen before, and an arrival is
    # (order, row, the in-flight loop counts) — so a pattern loop
    # revisits its rows LEGALLY, once per pass, with a different count
    # each time. The map is a hash SET, so two arrivals that share a
    # key are one arrival and the second one ends the song; both hashes
    # absorbed a whole word per FNV step, which is one multiply of
    # diffusion, and `pos` and the count entered through the SAME
    # multiplier. A row index walking UP while a repeat count walks
    # DOWN is exactly a pattern loop, and 3.9 % of the (row, count)
    # lattice collided.
    #
    #   order 0 -> pattern 0    8 rows, a ladder
    #   order 1 -> pattern 1   48 rows; SB0 on row 24, SB6 on row 47,
    #                          so rows 24-47 play SEVEN times in all
    #   order 2 -> pattern 2    8 rows, a DIFFERENT ladder
    #
    # 208 rows = 24.96 s, which is openmpt's duration to the
    # millisecond. The pre-fix engine collided on pass four and ended
    # the song at 14.59 s, 42 % short, with pattern 2 never reached.
    #
    # THE ASSERTION IS THE LENGTH, and it has to be: the RMS-envelope
    # correlation reads **+0.992 on that 42 %-short render** against
    # +0.998 on a right one, because Pearson over the overlap cannot
    # see music that is simply missing from the end. it-ab's `dur`
    # judge exists for this row.
    s, t = song("patloop fullcount")
    p0 = s.pattern(rows=8)
    rungs(s, p0, 0)
    p1 = s.pattern(rows=48)
    p1.set(24, 0, fx="SB0")
    p1.set(47, 0, fx="SB6")
    rungs(s, p1, 3)
    p2 = s.pattern(rows=8)
    rungs(s, p2, 5)
    s.orders = [0, 1, 2]
    emit(s, "patloop-fullcount.it")

    # patloop-rowdelay: THE ROW THAT STANDS LONGER. SEx plays a row x+1
    # times, S6x adds x ticks to each time round (ITTECH: "Pattern row
    # delay", "Pattern delay for x ticks"), and what comes AFTER such a
    # row is what this file is for: src/player/player.zig predicts the
    # next row from the current one, and a delayed row asks that several
    # times. Two SEx on one row do not add up (the first one counts),
    # several S6x do; a break stands on a delayed row, and a loop has
    # one in its body. (SBx on the delayed row itself is left out: both
    # players count it once per time round and end the song there.)
    #
    #   pat0  r0 SE2 | r1 SE1 + SE3 | r2 S62 + S63 | r3 SE1 + S62
    #         r4 SE1 + C02 (the break, taken after the second time round)
    #   pat1  r2 SB0 | r4 SE1 | r5 SB1
    #
    # 15 rows, 2.82 s (openmpt-traced, row for row).
    s, t = song("patloop rowdelay")
    p0 = s.pattern(rows=8)
    p0.set(0, 0, fx="SE2")
    p0.set(1, 0, fx="SE1")
    p0.set(1, 1, fx="SE3")
    p0.set(2, 0, fx="S62")
    p0.set(2, 1, fx="S63")
    p0.set(3, 0, fx="SE1")
    p0.set(3, 1, fx="S62")
    p0.set(4, 0, fx="SE1")
    p0.set(4, 1, fx="C02")
    rungs(s, p0, 0)
    p1 = s.pattern(rows=8)
    p1.set(2, 0, fx="SB0")
    p1.set(4, 1, fx="SE1")
    p1.set(5, 0, fx="SB1")
    rungs(s, p1, 3)
    s.orders = [0, 1]
    emit(s, "patloop-rowdelay.it")


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "hybrid-demo":
        hybrid_demo(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "bounce-voices":
        bounce_voices(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "send-demo":
        send_demo(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "dust-strips":
        dust_strips(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "dusk-strips":
        dusk_strips(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "dusk-first":
        dusk_first(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "dusk-tables":
        dusk_tables(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "dusk-filter":
        dusk_filter(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "dusk-mod":
        dusk_mod(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "dusk-poly":
        dusk_poly(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "dusk-dialect":
        dusk_dialect(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "acid-demo2":
        acid_demo2(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "acid-demo":
        acid_demo(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "dust-topos":
        dust_topos(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "dust-dialect":
        dust_dialect(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "dust-fm-sweep":
        dust_fm_sweep(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "dust-fm-sidin":
        dust_fm_sidin(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "dust-fm-macro":
        dust_fm_macro(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "dust-ampenv":
        dust_ampenv(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "co-demo":
        co_demo(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "co3-demo":
        co3_demo(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "patch-import":
        patch_import(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "patch-target":
        patch_target(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "wavetables":
        wavetables(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "inst-corpus":
        inst_corpus(sys.argv[2])
        return
    if len(sys.argv) == 3 and sys.argv[1] == "patloop-corpus":
        patloop_corpus(sys.argv[2])
        return
    print(__doc__)
    sys.exit(1)


if __name__ == "__main__":
    main()
