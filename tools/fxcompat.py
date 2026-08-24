#!/usr/bin/env python3
"""fxcompat — do DUET's own .it effect bytes stay INAUDIBLE in openmpt?

DUET spells effects past IT's A..Z inside .it files (M33: the sends,
`a`-`d` on bytes $1B/$1E). Other players must not HEAR those bytes —
that is the compat law the letters were chosen under (DESIGN.md M33).
But in-cell inertness is a per-parameter, per-openmpt-version fact:
the s125 sweep found libopenmpt 0.8.9 reacting to $1E (and $1F) at
EVERY parameter on a channel with a sounding note, while the s66
measurement had called both inert. This tool pins the CURRENT truth:

  1. THE CORPUS PIN — tests/corpus/sends.it rendered by openmpt123
     with and without its past-Z cells must be cmp-identical.
  2. THE TABLE — per byte ($1B/$1E/$1F) x parameter range (the two
     legal send halves 0..100, the two illegal gaps) x channel kind
     (sounding / silent), authored fresh via tools/mkit.py, rendered
     through openmpt123, compared to an untouched reference. The
     result must MATCH THE EXPECTED MAP below; a mismatch means
     openmpt moved again — re-measure, re-rule, update the map AND
     internal_docs/GOTCHAS.md (§ the oracle's past-Z entry).

Exit 0 only when both hold. Needs openmpt123 (brew) on PATH.
Run it after touching the send letters, the IT writer's fx bytes, or
after an openmpt upgrade. ~15 s.
"""
import os, subprocess, struct, sys, tempfile

sys.path.insert(0, os.path.join(os.path.dirname(__file__)))
import mkit

Song = next(v for v in vars(mkit).values()
            if isinstance(v, type) and hasattr(v, "add_sample"))

# The truth as measured s125 (libopenmpt 0.8.9): only $1B is inert on a
# sounding channel; $1E/$1F react at every parameter (a pitch-class
# change ~ the diff RMS exceeds the signal). On a silent channel all
# three are inert. THE SHIPPING EXPOSURE: c/d sends ride $1E.
EXPECTED = {
    (0x1B, "sound"): "inert", (0x1B, "silent"): "inert",
    (0x1E, "sound"): "reacts", (0x1E, "silent"): "inert",
    (0x1F, "sound"): "reacts", (0x1F, "silent"): "inert",
}
RANGES = [range(0x00, 0x65), range(0x65, 0x80), range(0x80, 0xE5), range(0xE5, 0x100)]


def build(path, byte=None, params=None, chan=0):
    m = Song("fxcompat", speed=6, tempo=125)
    data = mkit.tone()
    smp = m.add_sample("tone", data, loop=(0, len(data)))
    pat = m.pattern(64)
    pat.set(0, 0, note=mkit.note_val("C-5"), ins=smp)
    if byte is not None:
        for r in range(64):
            prm = params[r % len(params)]
            cur = pat.cells.get((r, chan), [None, 0, None, 0, 0])
            cur[3] = byte
            cur[4] = prm
            pat.cells[(r, chan)] = cur
    m.orders.append(0)
    m.write(path)


def render(files, cwd):
    subprocess.run(["openmpt123", "--render", "--no-float", "--dither", "0",
                    "--force", "--quiet"] + files,
                   cwd=cwd, check=True, capture_output=True)


def wav(p):
    return open(p, "rb").read()


def find_schism():
    import glob
    cands = (glob.glob("/opt/homebrew/Caskroom/schism-tracker/*/Schism Tracker.app"
                       "/Contents/MacOS/schismtracker")
             + glob.glob("/Applications/Schism Tracker.app/Contents/MacOS/schismtracker"))
    env = os.environ.get("SCHISM")
    if env:
        cands.insert(0, env)
    for c in cands:
        if os.path.exists(c):
            return c
    return None


def schism_render(exe, td, name):
    out = os.path.join(td, "schism-" + name + ".wav")
    subprocess.run([exe, "--headless", "--diskwrite=" + out,
                    os.path.join(td, name + ".it")],
                   check=True, capture_output=True, timeout=120)
    return wav(out)


def strip_past_z(src, dst):
    b = bytearray(open(src, "rb").read())
    n_ord, n_ins, n_smp, n_pat = struct.unpack_from("<HHHH", b, 0x20)
    base = 0xC0 + n_ord + 4 * n_ins + 4 * n_smp
    stripped = 0
    for i in range(n_pat):
        pp = struct.unpack_from("<I", b, base + 4 * i)[0]
        if pp == 0:
            continue
        length = struct.unpack_from("<H", b, pp)[0]
        p, end, chanvar = pp + 8, pp + 8 + length, {}
        while p < end:
            cv = b[p]; p += 1
            if cv == 0:
                continue
            ch = (cv - 1) & 63
            if cv & 0x80:
                mask = b[p]; p += 1; chanvar[ch] = mask
            else:
                mask = chanvar.get(ch, 0)
            p += (mask & 1 != 0) + (mask & 2 != 0) + (mask & 4 != 0)
            if mask & 8:
                if b[p] > 26:
                    b[p] = 0; b[p + 1] = 0; stripped += 1
                p += 2
    open(dst, "wb").write(b)
    return stripped


def main():
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    fails = []
    with tempfile.TemporaryDirectory() as td:
        # 1. THE CORPUS PIN
        orig = os.path.join(td, "sends.it")
        strip = os.path.join(td, "sends-stripped.it")
        open(orig, "wb").write(
            open(os.path.join(root, "tests/corpus/sends.it"), "rb").read())
        n = strip_past_z(orig, strip)
        render(["sends.it", "sends-stripped.it"], td)
        ok = wav(orig + ".wav") == wav(strip + ".wav")
        print("corpus pin  sends.it (%d past-Z cells stripped): %s"
              % (n, "identical" if ok else "DIFFERS"))
        if not ok:
            fails.append("sends.it corpus pin")
        # 2. THE TABLE
        build(os.path.join(td, "ref.it"))
        names = ["ref.it"]
        cases = []
        for byte in (0x1B, 0x1E, 0x1F):
            for kind, chan in (("sound", 0), ("silent", 1)):
                got_react = False
                for ri, rng in enumerate(RANGES):
                    f = "p-%02X-%s-%d.it" % (byte, kind, ri)
                    build(os.path.join(td, f), byte, list(rng), chan)
                    names.append(f)
                    cases.append((byte, kind, f))
        render(names, td)
        ref = wav(os.path.join(td, "ref.it.wav"))
        got = {}
        for byte, kind, f in cases:
            if wav(os.path.join(td, f + ".wav")) != ref:
                got[(byte, kind)] = "reacts"
            else:
                got.setdefault((byte, kind), "inert")
        for (byte, kind), want in sorted(EXPECTED.items()):
            have = got[(byte, kind)]
            mark = "ok" if have == want else "DRIFT"
            print("  $%02X %-6s : %-6s (expected %-6s) %s"
                  % (byte, kind, have, want, mark))
            if have != want:
                fails.append("$%02X/%s" % (byte, kind))
        # 3. SCHISM (s126): both send bytes must be ERASED at load —
        # byte-identical renders with a sounding note, every range.
        exe = find_schism()
        if exe:
            sref = schism_render(exe, td, "ref")
            for byte in (0x1B, 0x1E):
                for ri in range(len(RANGES)):
                    nm = "p-%02X-sound-%d" % (byte, ri)
                    if schism_render(exe, td, nm) != sref:
                        print("  schism: $%02X range %d AUDIBLE" % (byte, ri))
                        fails.append("schism $%02X/%d" % (byte, ri))
            if not any(x.startswith("schism") for x in fails):
                print("  schism: $1B/$1E inert (erased at load) — ok")
        else:
            print("  schism: not found — skipped (set SCHISM=/path/to/binary)")
    if fails:
        print("FXCOMPAT: FAIL —", ", ".join(fails))
        print("openmpt moved (or a writer did): re-measure, update EXPECTED")
        print("and internal_docs/GOTCHAS.md, and take the finding to m64.")
        return 1
    print("FXCOMPAT: OK — the corpus pin holds and the table matches s125")
    return 0


if __name__ == "__main__":
    sys.exit(main())
