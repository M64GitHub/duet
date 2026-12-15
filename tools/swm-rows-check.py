#!/usr/bin/env python3
"""swm-rows-check — `duet --swm-rows` against ultimon's swmtruth (s178c).

    python3 tools/swm-rows-check.py ROWS.txt TRUTH.txt

ROWS is `duet --swm-rows`; TRUTH is ultimon's `swmtruth FILE --truth`, a
second consumer of the same SID-Wizard player port (it copies
src/sid/sw*.zig, GOTCHAS § SID-Wizard). Every `row CALL TRACK PTN ROW` the
truth holds must sit on our line at CALL, that track at PTN:ROW, and every
line of ours must carry at least one such event: both read the AUDIBLE row
(the player's `.row` event), never the fetch-ahead counters. Exit 1 on any
disagreement.
"""
import sys


def main():
    if len(sys.argv) != 3:
        print(__doc__.strip().splitlines()[2].strip())
        return 2
    ours = {}
    for ln in open(sys.argv[1]):
        if ln.startswith("#") or not ln.strip():
            continue
        f = ln.split()
        ours[int(f[0])] = [tuple(int(x, 16) for x in c.split(":")) for c in f[2:]]
    evs = {}
    for ln in open(sys.argv[2]):
        f = ln.split()
        if f and f[0] == "row":
            call, trk, ptn, row = map(int, f[1:5])
            evs.setdefault(call, []).append((trk, ptn, row))
    bad = 0
    for call in sorted(evs):
        for trk, ptn, row in evs[call]:
            got = ours.get(call)
            if got is None or got[trk][1:] != (ptn, row):
                bad += 1
                if bad <= 5:
                    print(f"  call {call} track {trk}: truth {ptn:02X}:{row:02X}, ours "
                          f"{'no line' if got is None else '%02X:%02X' % got[trk][1:]}")
    extra = [c for c in ours if c not in evs]
    n_ev = sum(len(v) for v in evs.values())
    print(f"swm-rows-check: {len(ours)} lines, {n_ev} truth row events, {bad} bad, "
          f"{len(extra)} lines with no event")
    return 1 if bad or extra else 0


if __name__ == "__main__":
    sys.exit(main())
