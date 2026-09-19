#!/usr/bin/env python3
"""it-features — WHAT DOES THIS .it ACTUALLY ASK FOR? (s147, T6.)

A pure-Python Impulse Tracker reader that walks the file's own bytes and
reports every feature it uses: header flags, channel pans (surround and
disabled called out by name), the initial speed/tempo and its TICK
RESIDUE, a histogram of every effect letter with its parameter range, the
S-family broken out sub-command by sub-command, the volume column, the
note actions, then per instrument NNA/DCT/DCA, the three envelopes' flags,
the filter, the random swings, and per sample the bit depth, stereo,
compression, loop kind and auto-vibrato.

WHY IT DOES NOT USE THE ENGINE. Two engine defects closed in s147 were
invisible to `zig build test` BY CONSTRUCTION, not by bad luck: every
synthetic corpus file is authored at BPM 125 where a tick divides
exactly, so nothing could show the tick residue; and no corpus file
carried header pan 100 or an S91, so nothing could show that surround was
unimplemented. A reader built on `src/it/` would inherit exactly those
blind spots — it would report what DUET understands, not what the file
says. So this one re-reads ITTECH.TXT's diagrams from scratch, the way
`tools/mkit.py` writes them from scratch. `--dump` is no substitute
either: it clamps to 16 channels and never prints a parameter range.

THE FEATURE TOKEN is the unit of the audit: a flat name like `fx:Y`,
`S:5x`, `vol:vibrato`, `smp:stereo` or `env:pitch_filter`, one per thing
the file asks an engine to do. `--roll` counts tokens over a set of files
and `--cross` ranks them across several sets at once, which is how a
blind spot gets found: a token many real files carry and no corpus file
does.

  it-features.py song.it ...                    # the per-file report
  it-features.py --jsonl song.it ... > set.jsonl
  it-features.py --roll song.it ...             # token -> files, over the set
  it-features.py --cross leads=a.jsonl ok=b.jsonl corpus=d.jsonl

  --rate N        the tick residue's sample rate (default 48000, the oracle's)
  --all-patterns  count orphan patterns too (default: only what the order
                  list plays — an unreferenced pattern asks for nothing)
  --min N         --cross: hide tokens used by fewer than N files anywhere

Slots and channels are printed 1-based, as every tracker displays them.
"""
import json
import os
import struct
import sys
from collections import Counter, defaultdict

FX_LETTERS = "?ABCDEFGHIJKLMNOPQRSTUVWXYZ"  # index 1..26; 0 = none

VOL_CLASSES = [
    (0, 64, "vol"),
    (65, 74, "fine_vol_up"),
    (75, 84, "fine_vol_down"),
    (85, 94, "vol_slide_up"),
    (95, 104, "vol_slide_down"),
    (105, 114, "porta_down"),
    (115, 124, "porta_up"),
    (128, 192, "pan"),
    (193, 202, "tone_porta"),
    (203, 212, "vibrato"),
]

HDR_FLAGS = [
    (0x01, "stereo"),
    (0x02, "vol0_mix"),
    (0x04, "instruments"),
    (0x08, "linear_slides"),
    (0x10, "old_effects"),
    (0x20, "compat_gxx"),
    (0x40, "midi_pitch"),
    (0x80, "embedded_midi"),
]

SPECIAL_FLAGS = [(0x01, "message"), (0x08, "embedded_midi_cfg")]

NNA_NAMES = ["cut", "continue", "off", "fade"]
DCT_NAMES = ["off", "note", "sample", "instrument"]
DCA_NAMES = ["cut", "off", "fade"]
VIT_NAMES = ["sine", "ramp_down", "square", "random", "ramp_up"]


def vol_class(v):
    for lo, hi, name in VOL_CLASSES:
        if lo <= v <= hi:
            return name
    return "unused_range"


class Bad(Exception):
    pass


def u16(d, o):
    return struct.unpack_from("<H", d, o)[0]


def u32(d, o):
    return struct.unpack_from("<I", d, o)[0]


def unpack_pattern(data, off):
    """One pattern -> (rows, [cells]). A cell is (note, ins, vol, fx, param),
    every field already resolved through the per-channel last-value masks."""
    if off + 8 > len(data):
        raise Bad("pattern parapointer past EOF")
    plen, rows = u16(data, off), u16(data, off + 2)
    if rows == 0 or rows > 256:
        raise Bad("pattern rows %d" % rows)
    blob = data[off + 8 : off + 8 + plen]
    last_mask = [0] * 64
    last_note = [0] * 64
    last_ins = [0] * 64
    last_vol = [255] * 64
    last_fx = [0] * 64
    last_par = [0] * 64
    cells = []
    p, row = 0, 0
    while row < rows and p < len(blob):
        b = blob[p]
        p += 1
        if b == 0:
            row += 1
            continue
        ch = (b - 1) & 63
        if b & 0x80:
            if p >= len(blob):
                break
            last_mask[ch] = blob[p]
            p += 1
        mask = last_mask[ch]
        note = ins = fx = par = 0
        vol = None
        if mask & 1:
            last_note[ch] = blob[p]
            p += 1
        if mask & (1 | 16):
            note = last_note[ch]
        if mask & 2:
            last_ins[ch] = blob[p]
            p += 1
        if mask & (2 | 32):
            ins = last_ins[ch]
        if mask & 4:
            last_vol[ch] = blob[p]
            p += 1
        if mask & (4 | 64):
            vol = last_vol[ch]
        if mask & 8:
            last_fx[ch] = blob[p]
            last_par[ch] = blob[p + 1]
            p += 2
        if mask & (8 | 128):
            fx, par = last_fx[ch], last_par[ch]
        cells.append((ch, note, ins, vol, fx, par))
    return rows, cells


def read_envelope(d, o):
    flg = d[o]
    return {
        "on": bool(flg & 1),
        "loop": bool(flg & 2),
        "sustain": bool(flg & 4),
        "carry": bool(flg & 8),
        "filter": bool(flg & 128),
        "nodes": d[o + 1],
    }


def scan(path, rate=48000, all_patterns=False):
    d = open(path, "rb").read()
    if d[:4] != b"IMPM":
        raise Bad("not an IT module")
    f = {"file": path, "ok": True, "bytes": len(d)}
    f["name"] = d[4:30].split(b"\0")[0].decode("latin-1").strip()
    ordnum, insnum, smpnum, patnum = struct.unpack_from("<HHHH", d, 0x20)
    cwtv, cmwt, flags, special = struct.unpack_from("<HHHH", d, 0x28)
    f["cwtv"], f["cmwt"] = "%04x" % cwtv, "%04x" % cmwt
    f["counts"] = {"ord": ordnum, "ins": insnum, "smp": smpnum, "pat": patnum}
    f["gv"], f["mv"] = d[0x30], d[0x31]
    f["speed"], f["tempo"] = d[0x32], d[0x33]
    f["sep"], f["pwd"] = d[0x34], d[0x35]
    f["flags"] = {n: bool(flags & b) for b, n in HDR_FLAGS}
    f["special"] = {n: bool(special & b) for b, n in SPECIAL_FLAGS}

    pan = list(d[0x40:0x80])
    vol = list(d[0x80:0xC0])
    orders = list(d[0xC0 : 0xC0 + ordnum])
    base = 0xC0 + ordnum
    ins_off = list(struct.unpack_from("<%dI" % insnum, d, base)) if insnum else []
    base += 4 * insnum
    smp_off = list(struct.unpack_from("<%dI" % smpnum, d, base)) if smpnum else []
    base += 4 * smpnum
    pat_off = list(struct.unpack_from("<%dI" % patnum, d, base)) if patnum else []

    played = sorted({o for o in orders if o < patnum})
    f["counts"]["played_pat"] = len(played)
    f["counts"]["orphan_pat"] = patnum - len(played)
    want = range(patnum) if all_patterns else played

    # ------------------------------------------------------- pattern walk
    fx_hist = defaultdict(lambda: {"n": 0, "pmin": 256, "pmax": -1, "rows": Counter()})
    s_hist = Counter()
    s_verb = Counter()
    s_param = defaultdict(lambda: {"pmin": 256, "pmax": -1})
    vol_hist = Counter()
    note_hist = Counter()
    fx_raw_high = Counter()
    used_ch = set()
    tempos = {d[0x33]}
    total_rows = 0
    bad_pat = []
    for pi in want:
        off = pat_off[pi]
        if off == 0:
            continue
        try:
            rows, cells = unpack_pattern(d, off)
        except Exception as e:  # a truncated or lying parapointer
            bad_pat.append((pi, str(e)))
            continue
        total_rows += rows
        for ch, note, ins, v, fx, par in cells:
            if note or ins or v is not None or fx:
                used_ch.add(ch)
            if note:
                if note <= 119:
                    note_hist["note"] += 1
                elif note == 253:
                    note_hist["fade"] += 1
                elif note == 254:
                    note_hist["cut"] += 1
                elif note == 255:
                    note_hist["off"] += 1
                else:
                    note_hist["other"] += 1
            if v is not None:
                vol_hist[vol_class(v)] += 1
            if fx:
                if fx > 26:
                    fx_raw_high[fx] += 1
                letter = FX_LETTERS[fx] if fx <= 26 else ">Z%d" % fx
                h = fx_hist[letter]
                h["n"] += 1
                h["pmin"] = min(h["pmin"], par)
                h["pmax"] = max(h["pmax"], par)
                if letter == "S":
                    sub = "%Xx" % (par >> 4)
                    s_hist[sub] += 1
                    sp = s_param[sub]
                    sp["pmin"] = min(sp["pmin"], par & 15)
                    sp["pmax"] = max(sp["pmax"], par & 15)
                    # S7x and S9x are the two families where the LOW
                    # NIBBLE picks a different verb rather than a
                    # magnitude (S70 past-note cut vs S77 envelope off;
                    # S91 surround vs S9F play backward), so each one
                    # is its own feature and gets its own token.
                    if sub in ("7x", "9x"):
                        s_verb["S%X%X" % (par >> 4, par & 15)] += 1
                if letter == "T" and par >= 0x20:
                    tempos.add(par)
    f["counts"]["rows"] = total_rows
    if bad_pat:
        f["bad_patterns"] = bad_pat
    f["channels"] = (max(used_ch) + 1) if used_ch else 0
    # THE DUET-COLUMN MARKERS (s147 T6, m64's partition). A corpus `.it`
    # that is really a DUET project song drives DUSK at 40..47, DUST at
    # 48..51 and the SD dialect at 52..63, and may carry an effect byte
    # past Z. Counted here so the audit can hold those files OUT of the
    # IT feature statistics — their wide channel counts are synth columns,
    # not sample voices. A DISABLED channel is NOT such a marker: every
    # real `.it` disables the channels it does not use, IT itself wrote
    # them that way, and `tools/mkit.py` is the one that does not.
    f["used_ch_40_63"] = sum(1 for c in used_ch if 40 <= c <= 63)
    f["disabled_total"] = sum(1 for b in pan if b & 128)
    f["disabled_unused"] = sum(1 for c, b in enumerate(pan) if b & 128 and c not in used_ch)
    f["fx"] = {k: dict(v, rows=None) for k, v in fx_hist.items()}
    for v in f["fx"].values():
        v.pop("rows", None)
    f["s"] = {k: dict(n=s_hist[k], pmin=s_param[k]["pmin"], pmax=s_param[k]["pmax"]) for k in sorted(s_hist)}
    f["s_verb"] = dict(s_verb)
    f["vol"] = dict(vol_hist)
    f["notes"] = dict(note_hist)
    if fx_raw_high:
        f["fx_raw_gt26"] = dict(fx_raw_high)

    # ------------------------------------------------------------ channels
    surround, disabled, panned = [], [], Counter()
    for c in sorted(used_ch):
        raw = pan[c]
        if raw & 128:
            disabled.append(c + 1)
        p7 = raw & 127
        if p7 == 100:
            surround.append(c + 1)
        panned[p7] += 1
    f["pan"] = {
        "surround": surround,
        "disabled": disabled,
        "hist": {str(k): v for k, v in sorted(panned.items())},
        "chan_vol_below_64": sorted(c + 1 for c in used_ch if vol[c] < 64),
    }

    # -------------------------------------------------------------- tempos
    def residue(bpm):
        return (2.5 * rate / bpm) % 1.0 if bpm else 0.0

    f["tempos"] = sorted(tempos)
    f["residue"] = round(residue(d[0x33]), 4)
    f["residue_max"] = round(max(residue(t) for t in tempos), 4)

    # --------------------------------------------------------- instruments
    ins_rows = []
    for i, off in enumerate(ins_off):
        if off == 0 or off + 4 > len(d) or d[off : off + 4] != b"IMPI":
            continue
        old = cmwt < 0x0200
        if old:
            ins_rows.append({"slot": i + 1, "old": True, "nna": d[off + 0x12] if off + 0x12 < len(d) else 0})
            continue
        r = {
            "slot": i + 1,
            "nna": min(d[off + 0x11], 3),
            "dct": min(d[off + 0x12], 3),
            "dca": min(d[off + 0x13], 2),
            "fadeout": u16(d, off + 0x14),
            "pps": struct.unpack_from("<b", d, off + 0x16)[0],
            "ppc": d[off + 0x17],
            "gbv": d[off + 0x18],
            "dfp": d[off + 0x19],
            "rv": d[off + 0x1A],
            "rp": d[off + 0x1B],
            "ifc": d[off + 0x3A],
            "ifr": d[off + 0x3B],
            "mch": d[off + 0x3C],
            "mpr": d[off + 0x3D],
            "mbank": u16(d, off + 0x3E),
            "env_vol": read_envelope(d, off + 0x130),
            "env_pan": read_envelope(d, off + 0x182),
            "env_pitch": read_envelope(d, off + 0x1D4),
        }
        ins_rows.append(r)
    f["ins"] = ins_rows

    # ------------------------------------------------------------- samples
    smp_rows = []
    for i, off in enumerate(smp_off):
        if off == 0 or off + 4 > len(d) or d[off : off + 4] != b"IMPS":
            continue
        flg, cvt = d[off + 0x12], d[off + 0x2E]
        smp_rows.append(
            {
                "slot": i + 1,
                "has_data": bool(flg & 1),
                "bits16": bool(flg & 2),
                "stereo": bool(flg & 4),
                "compressed": bool(flg & 8),
                "it215": bool(flg & 8) and bool(cvt & 4),
                "signed": bool(cvt & 1),
                "loop": bool(flg & 16),
                "sustain": bool(flg & 32),
                "pingpong": bool(flg & 64),
                "pingpong_sus": bool(flg & 128),
                "gvl": d[off + 0x11],
                "vol": d[off + 0x13],
                "dfp": d[off + 0x2F],
                "length": u32(d, off + 0x30),
                "c5": u32(d, off + 0x3C),
                "vis": d[off + 0x4C],
                "vid": d[off + 0x4D],
                "vir": d[off + 0x4E],
                "vit": d[off + 0x4F],
            }
        )
    f["smp"] = smp_rows
    f["tokens"] = sorted(tokens_of(f))
    return f


def tokens_of(f):
    """The flat feature set — one token per thing the file asks for."""
    t = set()
    for name, on in f["flags"].items():
        if on:
            t.add("hdr:" + name)
    if f["special"].get("embedded_midi_cfg"):
        t.add("hdr:embedded_midi_cfg")
    if f["sep"] != 128:
        t.add("hdr:pan_sep!=128")
    if f["pwd"]:
        t.add("hdr:pwd!=0")
    if f["gv"] != 128:
        t.add("hdr:gv!=128")
    if f["pan"]["surround"]:
        t.add("hdr:chan_pan_surround")
    if f["pan"]["disabled"]:
        t.add("hdr:chan_disabled")
    if f["pan"]["chan_vol_below_64"]:
        t.add("hdr:chan_vol<64")
    if f["channels"] > 16:
        t.add("hdr:channels>16")
    if f["channels"] > 32:
        t.add("hdr:channels>32")
    if f["residue_max"] > 0:
        t.add("tick:fractional")
    for letter in f["fx"]:
        t.add("fx:" + letter)
    for sub in f["s"]:
        t.add("S:" + sub)
    for verb in f.get("s_verb", {}):
        t.add("S:" + verb[1:])  # S7x/S9x verbs: "S:91", "S:9F"
    for k in f["vol"]:
        t.add("vol:" + k)
    for k in ("off", "cut", "fade", "other"):
        if f["notes"].get(k):
            t.add("note:" + k)
    # SAMPLE MODE: with header flag bit 2 clear the note column's numbers
    # are SAMPLE numbers and NEITHER engine consults the instrument bank,
    # however many headers the file carries (s147 F20 — majestic.it has
    # 14 it never reads). Emitting ins:*/env:* tokens for those headers
    # would invent demand that nothing in the render can feel.
    if f["ins"] and not f["flags"]["instruments"]:
        t.add("ins:bank_unused")
        return t | smp_tokens(f)
    for i in f["ins"]:
        if i.get("old"):
            t.add("ins:old_format")
            continue
        t.add("ins:nna_" + NNA_NAMES[i["nna"]])
        if i["dct"]:
            t.add("ins:dct_" + DCT_NAMES[i["dct"]])
            t.add("ins:dca_" + DCA_NAMES[i["dca"]])
        if i["rv"]:
            t.add("ins:rand_vol")
        if i["rp"]:
            t.add("ins:rand_pan")
        if i["pps"]:
            t.add("ins:pps")
        if i["dfp"] & 128:
            t.add("ins:default_pan")
        if i["ifc"] & 128:
            t.add("ins:filter_cutoff")
        if i["ifr"] & 128:
            t.add("ins:filter_res")
        if i["mch"]:
            t.add("ins:midi_chan")
        if i["fadeout"] == 0 and i["nna"] == 3:
            t.add("ins:fadeout0_nna_fade")
        for which in ("vol", "pan", "pitch"):
            e = i["env_" + which]
            if not e["on"]:
                continue
            t.add("env:%s_on" % which)
            if e["loop"]:
                t.add("env:%s_loop" % which)
            if e["sustain"]:
                t.add("env:%s_sustain" % which)
            if e["carry"]:
                t.add("env:%s_carry" % which)
        if i["env_pitch"]["on"] and i["env_pitch"]["filter"]:
            t.add("env:filter_mode")
    return t | smp_tokens(f)


def smp_tokens(f):
    t = set()
    for s in f["smp"]:
        if not s["has_data"]:
            continue
        if s["bits16"]:
            t.add("smp:16bit")
        if s["stereo"]:
            t.add("smp:stereo")
        if s["compressed"]:
            t.add("smp:compressed")
            t.add("smp:it215" if s["it215"] else "smp:it214_compress")
        if s["loop"]:
            t.add("smp:pingpong" if s["pingpong"] else "smp:loop_fwd")
        if s["sustain"]:
            t.add("smp:sustain_pingpong" if s["pingpong_sus"] else "smp:sustain_fwd")
        if s["dfp"] & 128:
            t.add("smp:default_pan")
        if s["vid"] & 0x7F and s["vis"]:
            t.add("smp:autovib")
            t.add("smp:autovib_" + (VIT_NAMES[s["vit"]] if s["vit"] < 5 else "type%d" % s["vit"]))
        if s["gvl"] < 64:
            t.add("smp:gvl<64")
    return t


# ------------------------------------------------------------- the reports

def report(f):
    print("=" * 78)
    print("%s   %r" % (f["file"], f["name"]))
    c = f["counts"]
    print(
        "  cwtv %s cmwt %s · %d ch (%d disabled, %d used in 40..63) · ord %d · pat %d (%d played, %d orphan, %d rows)"
        % (f["cwtv"], f["cmwt"], f["channels"], f["disabled_total"], f["used_ch_40_63"],
           c["ord"], c["pat"], c["played_pat"], c["orphan_pat"], c["rows"])
    )
    print(
        "  GV %d  MV %d  SEP %d  PWD %d  SPD %d  BPM %d  tick residue %.3f (max over tempos %s: %.3f)"
        % (f["gv"], f["mv"], f["sep"], f["pwd"], f["speed"], f["tempo"], f["residue"],
           ",".join(str(x) for x in f["tempos"][:8]), f["residue_max"])
    )
    print("  flags: " + (" ".join(k for k, v in f["flags"].items() if v) or "(none)")
          + "   special: " + (" ".join(k for k, v in f["special"].items() if v) or "(none)"))
    p = f["pan"]
    print("  pan: %d distinct positions%s%s%s"
          % (len(p["hist"]),
             "  SURROUND ch %s" % p["surround"] if p["surround"] else "",
             "  DISABLED ch %s" % p["disabled"] if p["disabled"] else "",
             "  chan_vol<64 ch %s" % p["chan_vol_below_64"] if p["chan_vol_below_64"] else ""))
    if f["fx"]:
        print("  effects:")
        for k in sorted(f["fx"], key=lambda k: -f["fx"][k]["n"]):
            v = f["fx"][k]
            print("    %-3s %6d   param %02X..%02X" % (k, v["n"], v["pmin"], v["pmax"]))
    if f["s"]:
        print("  S family: " + "  ".join("S%s:%d(%X..%X)" % (k, v["n"], v["pmin"], v["pmax"])
                                          for k, v in f["s"].items()))
        if f.get("s_verb"):
            print("    S7x/S9x verbs: " + "  ".join("%s:%d" % (k, v) for k, v in sorted(f["s_verb"].items())))
    if f["vol"]:
        print("  volume column: " + "  ".join("%s:%d" % (k, v) for k, v in sorted(f["vol"].items(), key=lambda x: -x[1])))
    if f["notes"]:
        print("  notes: " + "  ".join("%s:%d" % (k, v) for k, v in sorted(f["notes"].items(), key=lambda x: -x[1])))
    if f["ins"]:
        nna = Counter(NNA_NAMES[i["nna"]] for i in f["ins"] if not i.get("old"))
        dct = Counter(DCT_NAMES[i["dct"]] for i in f["ins"] if not i.get("old"))
        dca = Counter(DCA_NAMES[i["dca"]] for i in f["ins"] if not i.get("old") and i["dct"])
        print("  %d instrument headers%s · NNA %s · DCT %s · DCA %s"
              % (len(f["ins"]), "" if f["flags"]["instruments"] else " (SAMPLE MODE — bank unused)",
                 dict(nna), dict(dct), dict(dca) or "-"))
        for which in ("vol", "pan", "pitch"):
            on = [i for i in f["ins"] if not i.get("old") and i["env_" + which]["on"]]
            if on:
                print("    env %-5s on:%d loop:%d sustain:%d carry:%d%s"
                      % (which, len(on),
                         sum(i["env_" + which]["loop"] for i in on),
                         sum(i["env_" + which]["sustain"] for i in on),
                         sum(i["env_" + which]["carry"] for i in on),
                         "  filter-mode:%d" % sum(i["env_pitch"]["filter"] for i in on) if which == "pitch" else ""))
        flt = [i for i in f["ins"] if not i.get("old") and (i["ifc"] & 128 or i["ifr"] & 128)]
        rnd = [i for i in f["ins"] if not i.get("old") and (i["rv"] or i["rp"])]
        mid = [i for i in f["ins"] if not i.get("old") and i["mch"]]
        if flt:
            print("    filter: %d instruments (cutoff %s)" % (len(flt), [i["ifc"] & 127 for i in flt][:8]))
        if rnd:
            print("    random: %d instruments (RV/RP %s)" % (len(rnd), [(i["rv"], i["rp"]) for i in rnd][:8]))
        if mid:
            print("    MIDI: %d instruments (ch %s)" % (len(mid), [i["mch"] for i in mid][:8]))
    if f["smp"]:
        s = f["smp"]
        live = [x for x in s if x["has_data"]]
        print("  %d samples (%d with data) · 16bit:%d stereo:%d compressed:%d"
              % (len(s), len(live), sum(x["bits16"] for x in live),
                 sum(x["stereo"] for x in live), sum(x["compressed"] for x in live)))
        print("    loops fwd:%d pingpong:%d · sustain fwd:%d pingpong:%d · autovib:%d"
              % (sum(x["loop"] and not x["pingpong"] for x in live),
                 sum(x["loop"] and x["pingpong"] for x in live),
                 sum(x["sustain"] and not x["pingpong_sus"] for x in live),
                 sum(x["sustain"] and x["pingpong_sus"] for x in live),
                 sum(bool(x["vid"] & 0x7F and x["vis"]) for x in live)))
    print("  tokens (%d): %s" % (len(f["tokens"]), " ".join(f["tokens"])))


def roll(files, rate, all_patterns):
    seen, bad = Counter(), []
    n = 0
    for p in files:
        try:
            f = scan(p, rate, all_patterns)
        except Exception as e:
            bad.append((p, str(e)))
            continue
        n += 1
        for t in f["tokens"]:
            seen[t] += 1
    print("# %d files read, %d unreadable" % (n, len(bad)))
    for p, e in bad:
        print("# UNREADABLE %s: %s" % (p, e))
    print("%-28s %6s %6s" % ("token", "files", "pct"))
    for t, c in sorted(seen.items(), key=lambda x: (-x[1], x[0])):
        print("%-28s %6d %5.0f%%" % (t, c, 100.0 * c / max(n, 1)))
    return seen, n


def cross(specs, min_files):
    sets = []
    for spec in specs:
        label, _, path = spec.partition("=")
        rows = [json.loads(l) for l in open(path) if l.strip()]
        cnt = Counter()
        for r in rows:
            for t in r.get("tokens", []):
                cnt[t] += 1
        sets.append((label, cnt, len(rows)))
    every = sorted({t for _, c, _ in sets for t in c})
    head = "%-30s" % "token" + "".join("%12s" % ("%s(%d)" % (l, n)) for l, _, n in sets)
    print(head)
    print("-" * len(head))
    for t in sorted(every, key=lambda t: (-max(c[t] for _, c, _ in sets), t)):
        if max(c[t] for _, c, _ in sets) < min_files:
            continue
        print("%-30s" % t + "".join("%12d" % c[t] for _, c, _ in sets))


def main():
    args = sys.argv[1:]
    mode, rate, all_patterns, min_files = "report", 48000, False, 1
    files = []
    i = 0
    while i < len(args):
        a = args[i]
        if a in ("--jsonl", "--roll", "--cross"):
            mode = a[2:]
        elif a == "--all-patterns":
            all_patterns = True
        elif a == "--rate":
            i += 1
            rate = int(args[i])
        elif a == "--min":
            i += 1
            min_files = int(args[i])
        elif a in ("-h", "--help"):
            print(__doc__)
            return 0
        else:
            files.append(a)
        i += 1
    if not files:
        print(__doc__)
        return 1
    if mode == "cross":
        cross(files, min_files)
        return 0
    if mode == "roll":
        roll(files, rate, all_patterns)
        return 0
    rc = 0
    for p in files:
        try:
            f = scan(p, rate, all_patterns)
        except Exception as e:
            rc = 1
            if mode == "jsonl":
                print(json.dumps({"file": p, "ok": False, "error": str(e), "tokens": []}))
            else:
                print("%s: UNREADABLE — %s" % (p, e), file=sys.stderr)
            continue
        if mode == "jsonl":
            print(json.dumps(f))
        else:
            report(f)
    return rc


if __name__ == "__main__":
    sys.exit(main())
