#!/usr/bin/env python3
"""Every module that comes with SID-Wizard: what SID-Maker makes of it, against DUET.

    sh tools/build-oracle.sh <folder of SID-Wizard 1.97>
    python3 tools/swm-sidmaker.py <folder of SID-Wizard 1.97> [--seconds 180] [--bytes] [part of a name ...]

SID-Maker, Hermit's own, turns each module into a .sid (tools/sidmaker.c), always with the normal
player, the one DUET has. That .sid plays in his emulation of a C64 (tools/sidrender.c), and DUET
plays the module. After every call of the player the two are compared, in every subtune:

  held    what is in the registers of all SIDs
  writes  every single write and its order. The player for 2 to 4 SIDs writes all registers in each
          call and DUET only those that change, so there this one always differs

And the file itself: `duet --export-sid` runs the same SID-Maker on another C64, so its .sid has to be
this one, byte for byte, but for two things in the header that DUET changes: no spaces around title and
author, version 4 for three SIDs, and the line "released". --bytes looks at that alone, a second or two for all modules.

A line for each module: its file, the SIDs, the player it was made for, the speed, the subtunes, in
how many calls it differs, and whether --export-sid writes the same file. The same module under two
names counts once. DUET_BIN is another DUET.
"""
import argparse
import collections
import concurrent.futures as cf
import hashlib
import os
import re
import struct
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DUET = os.environ.get("DUET_BIN", os.path.join(ROOT, "zig-out", "bin", "duet"))
MAKER = os.path.join(ROOT, ".oracle-build", "sidmaker")
RENDER = os.path.join(ROOT, "tools", "sidrender")
PLAYERS = ["normal", "medium", "light", "extra", "bare", "demo"]
# the emulation counts in samples: 985248 cycles a second, in sixteenths, whole ones for a sample
SAMPLE = ((985248 << 4) // 48000) / 16


def run(*args, **env):
    return subprocess.run(args, capture_output=True, text=True, errors="replace", env=dict(os.environ, **env))


def states(calls):
    """What the SIDs hold after each call."""
    now, out = {}, []
    for writes in calls:
        now = {**now, **dict(writes)}
        out.append(now)
    return out


def same(x, y):
    return all(x.get(r, 0) == y.get(r, 0) for r in x.keys() | y.keys())


def compare(ours, theirs, calls):
    """Calls that differ in what is held, in the writes, and the first of them. A .sid starts a few
    calls later than DUET counts: the shift is where the two hold the same most often."""
    a, b = states(ours), states(theirs)
    fits = lambda by: sum(same(a[i], b[i + by]) for i in range(10, min(calls, 500)) if 0 <= i + by < len(b))
    shift = max(sorted(range(-9, 40), key=abs), key=fits)
    held = writes = first = 0
    for i in range(1, calls):
        if 0 <= i + shift < len(b):
            if not same(a[i], b[i + shift]):
                held += 1
                first = first or i
            writes += ours[i] != theirs[i + shift]
    return held, writes, first


def finished(sid):
    """What DUET changes in the header of a .sid at 125 with all chips alike (src/sidmaker/finish.zig)."""
    b = bytearray(sid)
    if b[5] == 3 and b[0x7B]:
        b[5] = 4
    for at in 0x16, 0x36:
        b[at:at + 32] = bytes(b[at:at + 32]).split(b"\0")[0].strip(b" ").ljust(32, b"\0")
    return bytes(b)


def exported(path, sid, tmp):
    """Is `duet --export-sid` the file that SID-Maker wrote?"""
    mine = os.path.join(tmp, "mine.sid")
    said = run(DUET, "--export-sid", mine, path)
    if said.returncode:
        return said.stderr.strip()
    a, b = open(mine, "rb").read(), finished(open(sid, "rb").read())
    # the line "released" is DUET's: the year of the export and the author
    made = a[0x56:0x76].split(b"\0")[0].decode("latin-1")
    if made != f"{time.gmtime().tm_year} {b[0x36:0x56].split(bytes(1))[0].decode('latin-1')}".strip()[:31]:
        return f"released says {made!r}"
    a = a[:0x56] + b[0x56:0x76] + a[0x76:]
    return "same" if a == b else f"{sum(x != y for x, y in zip(a, b)) + abs(len(a) - len(b))} bytes differ"


def one(job):
    path, folder, seconds = job
    head = open(path, "rb").read(24)
    kind = "1STQ".index(chr(head[5]))
    player = head[2 + (19 if kind < 2 else 11)]
    with tempfile.TemporaryDirectory() as tmp:
        sid, trace, ref = (os.path.join(tmp, n) for n in ("x.sid", "ours", "theirs"))
        made = run(MAKER, folder, path, sid, "normal")
        if made.returncode:
            return path, kind + 1, player, 0, [], made.stderr.strip(), ""
        file = exported(path, sid, tmp)
        if not seconds:
            return path, kind + 1, player, head[6], [], "", file
        tunes = int.from_bytes(open(sid, "rb").read(16)[14:16], "big")
        out, speed = [], 0
        for tune in range(tunes):
            said = run(DUET, "--swm-trace", trace, "--subtune", str(tune), "--seconds", str(seconds), path)
            speed = int(re.search(r"fspeed (\d+)x", said.stdout + said.stderr)[1])
            said = run(RENDER, sid, os.path.join(tmp, "wav"), str(seconds), str(tune + 1), str(kind + 1), REGTRACE=ref)
            step = int(re.search(r"framecycles (\d+)", said.stderr)[1]) / SAMPLE
            calls = seconds * 50 * speed
            ours, theirs = [[] for _ in range(calls + 60)], [[] for _ in range(calls + 60)]
            for call, reg, val in struct.iter_unpack("<IBB", open(trace, "rb").read()):
                if call < len(ours) and reg & 31 < 25:
                    ours[call].append((reg, val))
            for line in open(ref):
                at, reg, val = line.split()
                call, reg = int(int(at) / step), int(reg, 16)
                if call < len(theirs) and reg & 31 < 25:
                    theirs[call].append((reg, int(val, 16)))
            chips = {r >> 5 for w in theirs for r, _ in w}
            if len(chips) != kind + 1:
                return path, kind + 1, player, speed, [], f"only {len(chips)} of {kind + 1} SIDs heard in the .sid", file
            out.append(compare(ours, theirs, calls - 4))
    return path, kind + 1, player, speed, out, "", file


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("folder")
    ap.add_argument("only", nargs="*")
    ap.add_argument("--seconds", type=int, default=180)
    ap.add_argument("--bytes", action="store_true")
    o = ap.parse_args()
    if o.bytes:
        o.seconds = 0
    folder = os.path.abspath(o.folder)
    for f in MAKER, RENDER, DUET:
        if not os.path.exists(f):
            sys.exit(f"{os.path.relpath(f, ROOT)} is not there: zig build, and sh tools/build-oracle.sh {o.folder}")
    files = sorted(os.path.join(d, f) for d, _, names in os.walk(folder) for f in names if re.search(r"\.sw[mstq]$", f, re.I))
    once = {}
    for f in files:
        once.setdefault(hashlib.sha256(open(f, "rb").read()).digest(), f)
    jobs = [(f, folder, o.seconds) for f in once.values() if not o.only or any(w in f for w in o.only)]
    print(f"== {len(jobs)} modules, {o.seconds} s of each subtune ==")
    print(f"{'module':52} SIDs player speed tunes  held    writes  --export-sid")
    total = collections.defaultdict(collections.Counter)
    broken = files_same = 0
    with cf.ProcessPoolExecutor() as pool:
        for path, sids, player, speed, tunes, error, file in pool.map(one, jobs):
            name = os.path.relpath(path, folder)
            t = total[PLAYERS[player]]
            t["modules"] += 1
            files_same += file == "same"
            if error:
                broken += 1
                print(f"{name:52} {sids:4} {PLAYERS[player]:6} NO RESULT {error}")
                continue
            held, writes = sum(x[0] for x in tunes), sum(x[1] for x in tunes)
            t["held"] += not held
            t["tunes"] += len(tunes)
            t["same"] += sum(not x[0] for x in tunes)
            t["writes"] += not writes
            t["one"] += sids == 1
            print(f"{name:52} {sids:4} {PLAYERS[player]:6} {speed:4}x {len(tunes):5}  {held:<7} {writes if sids == 1 else '-':<7} {file}")
    for player in PLAYERS:
        if o.seconds and (t := total.get(player)):
            print(f"-- {player}: {t['held']} of {t['modules']} modules hold the same after every call, {t['same']} of {t['tunes']} subtunes; "
                  f"{t['writes']} of {t['one']} with one SID write for write")
    print(f"-- --export-sid writes SID-Maker's file, byte for byte: {files_same} of {len(jobs)}")
    return 1 if broken or files_same < len(jobs) else 0


if __name__ == "__main__":
    sys.exit(main())
