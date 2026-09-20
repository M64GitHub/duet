#!/usr/bin/env python3
"""leads-table — re-score every lead and rewrite local/LEADS.md. (s147, T6.)

`tools/it-locate.sh` says what KIND of wrong one file is; this keeps the
whole pool's table current. It runs the locator over every `.it` under
`local/_leads/`, carries each file's `by` and source URL across from
`local/SHORTLIST.md`'s leads table, carries the PREVIOUS scores across
from the LEADS.md it is about to replace (so every row says what it was),
and writes the class counts, the worst-first table, both quarter vectors
and the lags.

WHY IT EXISTS. The table has been rebuilt by hand three times in one
session — T1 wrote it, T4's tick fix re-ranked every row, T5's surround
fix retired eight more files — and a table rebuilt by hand is a table
that goes stale between tasks. `local/LEADS.md` is GENERATED from here
on: edit this tool, not the file.

  python3 tools/leads-table.py                 # re-score and rewrite
  python3 tools/leads-table.py -s 60           # a longer window
  python3 tools/leads-table.py --dry-run       # print, write nothing

`local/` is git-ignored (the talk pile, s145) and `local/SHORTLIST.md` is
m64's own curation surface — this tool READS it and never writes it.
Needs a built `./zig-out/bin/duet` and `openmpt123`; about 40 s at
`-Doptimize=ReleaseFast` for the 71 files.
"""
import importlib.util
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LEADS_DIR = "local/_leads"
OUT = "local/LEADS.md"
SHORTLIST = "local/SHORTLIST.md"

CLASS_ORDER = ["CLOCK", "VOICE", "MIXED", "OK"]

# THE CLASS BAR, and how close to it a score has to sit before a
# RE-ROLLED reference render can push a row across it. 0.90 is
# it-locate's own bar; 0.01 is three times the widest wobble measured
# (spx-shuttledeparture, +0.899 / +0.899 / +0.898 over three runs).
BAR, WOBBLE = 0.90, 0.01


def features():
    """tools/it-features.py, loaded by path — its name has a hyphen, so
    `import` cannot reach it and every caller has to do this."""
    spec = importlib.util.spec_from_file_location(
        "it_features", os.path.join(ROOT, "tools", "it-features.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def stochastic(files):
    """The files whose OWN BYTES make the reference render irreproducible.

    RV (random volume) and RP (random panning) are re-rolled by openmpt
    on EVERY render — measured at s147 T3/F15: `1_channel_moog.it` still
    differs run to run with `--dither 0` because instrument 3 carries
    RP 12, and zeroing every RV/RP byte in a copy makes it
    byte-identical twice over. So a row whose file carries either is a
    row whose score moves a little each time nobody touched anything,
    and a class bar it sits on is not a measurement.
    """
    itf = features()
    out = set()
    for f in files:
        try:
            t = itf.tokens_of(itf.scan(f))
        except Exception:
            continue
        if "ins:rand_vol" in t or "ins:rand_pan" in t:
            out.add(f)
    return out


def lead_files(d):
    out = []
    for dirpath, _, names in os.walk(d):
        for n in names:
            if n.lower().endswith(".it"):
                out.append(os.path.join(dirpath, n))
    return sorted(out)


def shortlist_meta(path):
    """{'techno/majestic.it': ('by', 'url')} from SHORTLIST's leads table."""
    meta = {}
    if not os.path.exists(path):
        return meta
    for line in open(path, encoding="utf-8", errors="replace"):
        if not line.startswith("| `"):
            continue
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if len(cells) < 4:
            continue
        m = re.match(r"`(.+?)`", cells[0])
        if not m or "/" not in m.group(1):
            continue  # the per-genre tables hold bare names; leads carry a dir
        src = cells[-1]
        if not src.startswith("http"):
            continue
        meta[m.group(1)] = (cells[1], src)
    return meta


def previous(path):
    """{'techno/majestic.it': 'VOICE -0.395/-0.395'} from the old LEADS.md."""
    prev = {}
    if not os.path.exists(path):
        return prev
    for line in open(path, encoding="utf-8", errors="replace"):
        if not line.startswith("| `"):
            continue
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if len(cells) < 4:
            continue
        m = re.match(r"`(.+?)`", cells[0])
        if not m:
            continue
        cls = cells[1].replace("*", "").strip()
        prev[m.group(1)] = "%s %s/%s" % (cls, cells[2], cells[3])
    return prev


def locate(files, secs):
    """Run it-locate over the pool and parse its rows. Paths may contain
    spaces and may overflow the printf field, so rows are matched back to
    the paths we handed in, longest first — never split by column."""
    cmd = ["sh", "tools/it-locate.sh", "-s", str(secs)] + files
    p = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if p.returncode != 0 and not p.stdout:
        sys.exit("leads-table: it-locate failed:\n" + p.stderr)
    by_len = sorted(files, key=len, reverse=True)
    rows, failed = {}, {}
    for line in p.stdout.splitlines():
        hit = next((f for f in by_len if line.startswith(f)), None)
        if hit is None:
            continue
        rest = line[len(hit):].split()
        if not rest:
            continue
        if "LOAD-FAIL" in line or "COMPARE-FAIL" in line:
            failed[hit] = rest[1] if len(rest) > 1 else "FAIL"
            continue
        # class honest naive maxlag "ms" mono h1..h4 n1..n4 g1..g4
        try:
            cls = rest[0]
            honest, naive = float(rest[1]), float(rest[2])
            maxlag = int(rest[3])
            mono = rest[5]
            h = [float(x) for x in rest[6:10]]
            n = [float(x) for x in rest[10:14]]
            g = [int(x) for x in rest[14:18]]
        except (ValueError, IndexError):
            failed[hit] = "UNPARSED"
            continue
        rows[hit] = dict(cls=cls, honest=honest, naive=naive, maxlag=maxlag,
                         mono=mono, h=h, n=n, g=g)
    return rows, failed, p.stderr


def fmt(v):
    return " ".join("%+.3f" % x for x in v)


def main():
    args = sys.argv[1:]
    secs, dry = 30, False
    i = 0
    while i < len(args):
        if args[i] == "-s":
            i += 1
            secs = int(args[i])
        elif args[i] == "--dry-run":
            dry = True
        elif args[i] in ("-h", "--help"):
            print(__doc__)
            return 0
        i += 1

    os.chdir(ROOT)
    files = lead_files(LEADS_DIR)
    if not files:
        sys.exit("leads-table: no .it under %s — local/ is git-ignored, is it populated?" % LEADS_DIR)
    print("leads-table: %d files, %d s each, both engines — this takes a while" % (len(files), secs),
          file=sys.stderr)
    meta = shortlist_meta(SHORTLIST)
    prev = previous(OUT)
    rows, failed, err = locate(files, secs)

    def short(p):
        return os.path.relpath(p, LEADS_DIR)

    # THE STOCHASTIC ROWS, and the class counts they make a RANGE.
    # A row whose file carries RV or RP is scored against a reference
    # the oracle re-rolls every render; when such a row sits within
    # WOBBLE of the class bar its class is not reproducible, and the
    # counts must say so rather than move by one between two tasks
    # that changed nothing.
    stoch = stochastic(list(rows))
    for f, r in rows.items():
        r["stoch"] = f in stoch
        r["wobbly"] = r["stoch"] and (abs(r["naive"] - BAR) <= WOBBLE
                                      or abs(r["honest"] - BAR) <= WOBBLE)
        # the class this row would take if the re-roll pushed it across
        r["alt"] = None
        if r["wobbly"]:
            r["alt"] = ("OK" if r["cls"] != "OK" else
                        ("CLOCK" if r["honest"] >= BAR else
                         "MIXED" if r["maxlag"] >= 20 else "VOICE"))

    counts = {c: 0 for c in CLASS_ORDER}
    spread = {c: 0 for c in CLASS_ORDER}  # rows that could land elsewhere
    for r in rows.values():
        counts[r["cls"]] = counts.get(r["cls"], 0) + 1
        if r["alt"]:
            spread[r["alt"]] = spread.get(r["alt"], 0) + 1
            spread[r["cls"]] = spread.get(r["cls"], 0) - 1

    def count_str(c):
        lo = hi = counts.get(c, 0)
        n = spread.get(c, 0)
        if n > 0:
            hi += n
        elif n < 0:
            lo += n
        return "%d" % lo if lo == hi else "%d–%d" % (lo, hi)

    ordered = sorted(rows.items(), key=lambda kv: kv[1]["honest"])
    zero_lag = sum(1 for r in rows.values() if r["maxlag"] == 0)
    mono_yes = sum(1 for r in rows.values() if r["mono"] == "yes")
    gap = (sum(r["honest"] - r["naive"] for r in rows.values()) / len(rows)) if rows else 0.0

    L = []
    L.append("# local/LEADS.md — the engine leads, worst first\n")
    L.append("**GENERATED by `python3 tools/leads-table.py`** — the class counts, the "
             "worst-first table, both quarter vectors and the lags, re-measured from the files "
             "themselves. Edit the tool, not this file. `local/SHORTLIST.md` is m64's own "
             "curation surface and is only ever READ here (for each file's author and source URL).\n")
    L.append("**THE CLASSES.** " + " · ".join("**%s %s**" % (c, count_str(c)) for c in CLASS_ORDER)
             + " — over **%d** files under `%s`.%s\n" % (len(rows), LEADS_DIR,
               "  **%d unreadable:** %s" % (len(failed), ", ".join(short(f) for f in failed)) if failed else ""))
    nstoch = sum(1 for r in rows.values() if r["stoch"])
    nwob = sum(1 for r in rows.values() if r["wobbly"])
    L.append("**A COUNT GIVEN AS A RANGE IS A STOCHASTIC ROW.** %d of the %d files carry RV "
             "(random volume) or RP (random panning), and `openmpt123` re-rolls those every "
             "render — measured at s147 T3 (FINDINGS F15), where `1_channel_moog.it` stayed "
             "irreproducible under `--dither 0` until every RV/RP byte in a copy was zeroed. "
             "Such a row is marked **`~`** below, and a class that could go either way is "
             "written `VOICE–OK`. **%d** of them %s within %.2f of the 0.90 class bar, so "
             "the counts above are RANGES rather than numbers that move between two tasks "
             "which changed nothing — `jewels/spx-shuttledeparture.it` scored +0.899, "
             "+0.899, +0.898 over three consecutive runs (FINDINGS F35). A range is never a "
             "regression.\n" % (nstoch, len(rows), nwob,
                                 "sits" if nwob == 1 else "sit", WOBBLE))
    L.append("**THE SHAPE OF THE POOL.** %d of %d files want lag 0 in every quarter; %d still walk%s a "
             "monotone lag ladder (`mono yes`, the tell for cumulative tick arithmetic); the mean gap "
             "between the honest and the naive score is **%.4f**. A pool whose lags have collapsed to "
             "zero is a pool whose scores are content numbers with nothing subtracted.\n"
             % (zero_lag, len(rows), mono_yes, "s" if mono_yes == 1 else "", gap))
    if rows:
        worst = ordered[0]
        L.append("**THE WORST FILE** is `%s` at **%+.3f** honest.  **THE SPREAD:** %d under 0.60, "
                 "%d at 0.60–0.80, %d at 0.80–0.90, %d at or above 0.90.\n"
                 % (short(worst[0]), worst[1]["honest"],
                    sum(1 for _, r in ordered if r["honest"] < 0.60),
                    sum(1 for _, r in ordered if 0.60 <= r["honest"] < 0.80),
                    sum(1 for _, r in ordered if 0.80 <= r["honest"] < 0.90),
                    sum(1 for _, r in ordered if r["honest"] >= 0.90)))
    L.append("**THE METHOD.** Each lead is rendered twice over the first %d s — ours (`--render`, "
             "48 kHz) and `openmpt123`'s (`--dither 0`) — and the two RMS envelopes are correlated in "
             "10 ms windows, each quarter aligned against the reference on its own "
             "(`sh tools/it-locate.sh` over `tools/swm_compare.py --per-quarter-lag`, ±600 ms search). "
             "*honest* is the worst quarter once its own best lag is removed, *naive* is the same "
             "quarter at lag 0. The classes: **CLOCK** naive < 0.90 and honest ≥ 0.90 · **VOICE** "
             "honest < 0.90, no quarter wanting more than 10 ms · **MIXED** honest < 0.90 and some "
             "quarter wanting ≥ 20 ms · **OK** naive ≥ 0.90.\n" % secs)
    L.append("**RE-MEASURE:**\n\n```sh\npython3 tools/leads-table.py\n```\n")
    L.append("| file | class | honest | naive | was (class honest/naive) | honest quarters | "
             "naive quarters | lags (ms) | maxlag | mono | rnd | by | source |")
    L.append("|---|---|---|---|---|---|---|---|---|---|---|---|---|")
    for path, r in ordered:
        s = short(path)
        by, src = meta.get(s, ("", ""))
        L.append("| `%s` | **%s**%s | %+.3f | %+.3f | %s | %s | %s | %s | %d | %s | %s | %s | %s |"
                 % (s, r["cls"], "–%s" % r["alt"] if r["alt"] else "",
                    r["honest"], r["naive"], prev.get(s, "—"),
                    fmt(r["h"]), fmt(r["n"]), " ".join(str(x) for x in r["g"]),
                    r["maxlag"], r["mono"], "~" if r["stoch"] else "", by,
                    "[%s](%s)" % (re.sub(r"^https?://(www\.)?([^/]+).*", r"\2", src), src) if src else ""))
    for path, why in sorted(failed.items()):
        L.append("| `%s` | **FAIL** | | | | | | | | | | | %s |" % (short(path), why))
    text = "\n".join(L) + "\n"

    if dry:
        sys.stdout.write(text)
    else:
        open(OUT, "w", encoding="utf-8").write(text)
        print("leads-table: wrote %s — %d rows, %s" % (OUT, len(rows),
              " ".join("%s %s" % (c, count_str(c)) for c in CLASS_ORDER)), file=sys.stderr)
    if err.strip():
        print(err.strip(), file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
