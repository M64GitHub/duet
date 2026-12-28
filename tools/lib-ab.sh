#!/bin/sh
# lib-ab — THE TRANSITION ORACLE (block XXI.0, s126).
#
# THE SOUND IS NOT A CONTRACT WE BREAK: every letter of block XXI ended
# with this script ALL IDENTICAL, and it stands after the block as THE
# SOUND'S STANDING PIN. It builds the baseline tree once (tag $TAG —
# `LIB_AB_TAG` overrides; cached in ~/.cache/duet-lib-ab, a git
# worktree per tag beside a movy symlink so a tag OLDER THAN s140 —
# whose zon still names ../movy as a PATH dep; HEAD fetches movy by
# release tag since s140 — resolves; ReleaseFast, `LIB_AB_TAG_OPT`
# overrides), builds HEAD in
# the default mode (Debug — the leak gate, and identical bytes across
# the two modes is part of the proof; `LIB_AB_OPT=-Doptimize=ReleaseFast`
# for a fast run or a mode A/B), then drives BOTH binaries through the
# same roads and `cmp`s every artifact:
#
#   1. every corpus song under tests/corpus/ and local/_corpus/ (.it/
#      .swm/.sws/.swt/.swq/.zon), rendered at --seconds
#      ${LIB_AB_SECONDS:-20}. local/_corpus/ is other people's modules
#      (a tag up to 0.15.0 has them under tests/corpus/ or gallery/);
#      without it the run ends NOT COMPLETE, never ALL IDENTICAL. A file
#      both binaries refuse IDENTICALLY counts skipped-consistent;
#      DIFFERING exit codes fail like differing bytes. A file the TAG's
#      tree does not have is counted NEW and not compared: the tag
#      cannot be a baseline for a song it never rendered, and a corpus
#      file authored to pin a fix differs BY CONSTRUCTION (s147, T5 —
#      the alternative was a standing KNOWN_DIFF, which is exactly what
#      the block below says a baseline must not carry). It joins the
#      baseline by itself the next time the tag moves.
#   2. the four self-tests (--sid-test --dust-test --dusk-test
#      --swi-test) and the three trace streams (--swm-trace
#      --dust-trace --dusk-trace)
#   3. a --bounce-block, a --stems (the stems DIRECTORY compared,
#      loudly — a missing dir is a failure, never a silent skip),
#      a --fade
#   4. the text layer: --dump, --dump-pat and --dump-screen for every
#      page on three session shapes (.it / .zon / .swm)
#   5. the pixel layer: one duet-gui --gui-shot
#
# Green = "FAILURES 0" + "ALL IDENTICAL", exit 0. Any BYTE-DIFF /
# TEXT-DIFF / EXIT-DIFF line is a transition regression: stop, look.
# First run builds the tag (~minutes); later runs reuse the cache.
# POSIX sh on purpose — the battery spells `sh tools/lib-ab.sh`.
set -u
export DUET_SILENT=1 # a driven DUET plays into nothing (tools/ptydrive.py)
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CACHE=${LIB_AB_CACHE:-$HOME/.cache/duet-lib-ab}
TAG=${LIB_AB_TAG:-next-level-ui}
CAP=${LIB_AB_SECONDS:-20}
OPT=${LIB_AB_OPT:-}                                # HEAD's mode: the default (Debug) unless told — one flag
TAG_OPT=${LIB_AB_TAG_OPT:--Doptimize=ReleaseFast}  # the tag's: built once, so the fast one
cd "$ROOT" || exit 2
command -v xcrun >/dev/null 2>&1 || { echo "lib-ab: xcrun shim not on PATH (~/m64/bin/zig-sdk-shim)"; exit 2; }
TAG_SHA=$(git rev-parse --short "$TAG") || exit 2

mkdir -p "$CACHE"
# a tag older than s140 (its zon: `.movy = .{ .path = "../movy" }`) needs
# the sibling through this symlink; HEAD does not (movy is fetched by tag).
if [ -d "$ROOT/../movy" ]; then ln -sfn "$ROOT/../movy" "$CACHE/movy"; else echo "lib-ab: no ../movy sibling — a baseline tag older than s140 cannot build"; fi
TREE="$CACHE/tree-$TAG_SHA"
git worktree prune >/dev/null 2>&1
[ -d "$TREE" ] || git worktree add "$TREE" "$TAG" >/dev/null 2>&1 || { echo "lib-ab: worktree add FAILED ($TREE)"; exit 2; }
STAMP="$CACHE/built-$TAG_SHA$(printf '%s' "$TAG_OPT" | tr -c 'A-Za-z0-9' '-')"
if [ ! -f "$STAMP" ]; then
    echo "lib-ab: building the tag ($TAG = $TAG_SHA, $TAG_OPT) ..."
    (cd "$TREE" && zig build $TAG_OPT) || { echo "lib-ab: tag build FAILED"; exit 2; }
    touch "$STAMP"
fi
# LIB_AB_PREFIX builds HEAD somewhere else (s176): zig-out/ is m64's while
# he runs or serves it (memory: never swap the served artifact)
PREFIX=${LIB_AB_PREFIX:-}
echo "lib-ab: building HEAD ${OPT:-in the default mode}${PREFIX:+ into $PREFIX} ..."
zig build $OPT ${PREFIX:+--prefix "$PREFIX"} || { echo "lib-ab: HEAD build FAILED"; exit 2; }

TAGBIN="$TREE/zig-out/bin"
HEADBIN="${PREFIX:-$ROOT/zig-out}/bin"
OUT="$CACHE/out"
rm -rf "$OUT"
mkdir -p "$OUT/tag" "$OUT/head"
n=0; fail=0; skipped=0; known=0; newfiles=0
: > "$OUT/skiplist"
: > "$OUT/knownlist"
# KNOWN DIFFS: rows the record has EXPLAINED as moved on purpose since
# the tag — reported, listed, never counted as a failure, and a row in
# this list that happens to be identical costs nothing. Every entry
# cites the session that moved it; an entry nobody can explain is a
# regression wearing a label.
#
# EMPTY AGAIN, AND THAT IS THE POINT. The tag is `porta-cluster` (s163,
# XXVII.c: eight glide laws, 25 rows — drmgreen toward both players and 24
# conformance renders — THE SIXTH BATCHED MOVE, m64's ruling); before it
# `declick` (s160, THE
# DECLICK: the mixer's ramp law, 208 PCM renders, every classic and demo,
# THE FIFTH BATCHED MOVE, m64's ruling); before it `nna-cluster` (s159,
# XXVII.b: eight NNA / duplicate-check laws, eleven conformance rows, THE
# FOURTH BATCHED MOVE, m64's ruling); before it `second-witness` (s158,
# XXVII: the S78 law + XXVII.d's seven tick-machine laws, THE THIRD BATCHED
# MOVE, both rulings m64's); before it `env-cluster` (s149,
# XXVI.a THE ENVELOPE CLUSTER — the second BATCHED BASELINE MOVE under
# m64's ruling: seven fixes, seven commits against the old tag with
# every moved row attributed to the fix that moved it, one tag step,
# and this retarget, which changes no render). The 44 entries that had
# accumulated under `dc-blocked` went INSIDE the tag with the move, the
# way XXV.k's `VibratoDouble.it` did and s141/s142's three `page:osc`
# dumps and s143's two `page:chords` dumps did before that. **A
# baseline with standing exceptions cannot tell anyone anything.** This
# one means ALL IDENTICAL or a real regression, and nothing else. It was
# empty from s135 to s140 under `chunk-exact` (THE CHIP CLOCK SLACK),
# from s147's T4 to XXV.j under `tick-truncate` (THE TICK TRUNCATES),
# and from XXV.k to XXVI.b under `dc-blocked` (THE CHIPS' DC).
#
# WHAT `env-cluster` CONTAINS, so a moved row can be read against it —
# everything `dc-blocked` had, plus XXVI.b and XXVI.a:
#   XXVI.b   an empty map slot eats the whole cell -- 8 rows, every one
#            an openmpt player test
#   XXVI.a/1 the note fade is not a key-off -- 4 rows, all openmpt tests
#   XXVI.a/2 `SCx` is `^^^` (it ENDS the voice) -- 9 rows: 8 openmpt
#            tests and `fx/class05.it`, which moved TOWARDS the oracle
#            (worst window +0.991 -> +0.994, level p90 0.27 -> 0.22 dB,
#            discontinuity histogram unchanged to the count)
#   XXVI.a/3 the bare instrument number -- 7 rows, all openmpt tests
#   XXVI.a/4 the key-off law -- 7 rows: 3 openmpt tests and DUET's own
#            four demos AS RAW .it FILES, where a `===` now lets the
#            sample ring out (the two acid demos corr 0.947/0.935 at
#            +0.3 dB median; co3-demo and hybrid-demo level-unchanged to
#            0.1 dB). THEIR PROJECTS DID NOT MOVE, and the reason is
#            worth knowing: every one of those `===` cells sits on a
#            SYNTH channel -- 40-42 for the two acid demos (DUSK) and
#            3-5 for the other two (the SID rig) -- which the .zon never
#            hands to the IT engine at all. lib-ab renders both forms of
#            every corpus song, which is why it saw this and dusk-ab
#            (9/9) and dust-ab (9/9) did not.
#   XXVI.a/5 the OLD EFFECTS note-off -- 5 rows, all openmpt tests
#   XXVI.a/6 the carry is the instrument's own -- 3 rows: 2 openmpt
#            tests and `classics/1_channel_moog.it`, which got BETTER
#            (worst window +0.992 -> +0.995, level p90 0.85 -> 0.80 dB)
#   XXVI.a/7 the two tremolo defects -- 1 row, `tremolo.it` itself
# Not one third-party module outside `fx/class05.it` and
# `classics/1_channel_moog.it` moved, and both of those were measured
# against openmpt before their commits went in.
#
# The shape of an entry, if one is ever needed again:
#   sid-test  s129: the self-test's noise hat asked for 9 kHz ... clamped
KNOWN_DIFF=" "
is_known() { case "$KNOWN_DIFF" in *" $1 "*) return 0 ;; esac; return 1; }

# run_sub BINDIR EXE OUTFILE ARGS...  — every @OUT@ in ARGS becomes OUTFILE
run_sub() {
    rs_bin=$1; rs_exe=$2; rs_out=$3; shift 3
    rs_i=0; rs_n=$#
    while [ "$rs_i" -lt "$rs_n" ]; do
        rs_x=$1; shift
        case $rs_x in
        *@OUT@*) rs_x="${rs_x%%@OUT@*}$rs_out${rs_x#*@OUT@}" ;;
        esac
        set -- "$@" "$rs_x"
        rs_i=$((rs_i + 1))
    done
    "$rs_bin/$rs_exe" "$@" >/dev/null 2>&1
}

# ab LABEL RELOUT EXE ARGS...   (file artifacts; @OUT@ = the side's file)
ab() {
    ab_label=$1; ab_rel=$2; ab_exe=$3; shift 3
    t="$OUT/tag/$ab_rel"; h="$OUT/head/$ab_rel"
    mkdir -p "$(dirname "$t")" "$(dirname "$h")"
    run_sub "$TAGBIN" "$ab_exe" "$t" "$@"; et=$?
    run_sub "$HEADBIN" "$ab_exe" "$h" "$@"; eh=$?
    n=$((n + 1))
    if [ "$et" -ne "$eh" ]; then echo "EXIT-DIFF  $ab_label  (tag=$et head=$eh)"; fail=$((fail + 1)); return; fi
    if [ "$et" -ne 0 ]; then skipped=$((skipped + 1)); printf '%s(%s) ' "$ab_label" "$et" >> "$OUT/skiplist"; return; fi
    if [ -e "$t" ] || [ -e "$h" ]; then
        cmp -s "$t" "$h" || { [ "$ab_label" = gui-shot ] && same_shot "$t" "$h"; } || {
            if is_known "$ab_label"; then
                echo "KNOWN-DIFF $ab_label  (explained in tools/lib-ab.sh)"; known=$((known + 1))
                printf '%s ' "$ab_label" >> "$OUT/knownlist"
            else
                echo "BYTE-DIFF  $ab_label"; fail=$((fail + 1))
            fi
        }
    fi
}

# THE VERSION IS NO DIFFERENCE (s189): it moves with every step, and every page dump's title bar prints it
# (`DUET 0.9  ::`), the picture too (row 0, the columns 6-9 of --gui-shot's 120x40 grid, both files masked).
same_text() {
    sed -E 's/^( ?DUET) [0-9]+\.[0-9]+ */\1 /' "$1" > "$OUT/m1"; sed -E 's/^( ?DUET) [0-9]+\.[0-9]+ */\1 /' "$2" > "$OUT/m2"
    cmp -s "$OUT/m1" "$OUT/m2"
}
same_shot() {
    python3 - "$1" "$2" <<'PY'
import struct, sys
def masked(p):
    b = bytearray(open(p, "rb").read())
    off, w, h, bpp = struct.unpack_from("<I", b, 10)[0], *struct.unpack_from("<ii", b, 18), struct.unpack_from("<H", b, 28)[0]
    step, row = bpp // 8, (w * bpp // 8 + 3) & ~3
    cw, ch = w // 120, abs(h) // 40
    for y in range(ch):
        at = off + (y if h < 0 else abs(h) - 1 - y) * row
        b[at + 6 * cw * step:at + 10 * cw * step] = bytes(4 * cw * step)
    return b
sys.exit(masked(sys.argv[1]) != masked(sys.argv[2]))
PY
}

# abtxt LABEL RELOUT EXE ARGS...  (stdout+stderr captured; cmp when exit 0)
abtxt() {
    ax_label=$1; ax_rel=$2; ax_exe=$3; shift 3
    t="$OUT/tag/$ax_rel"; h="$OUT/head/$ax_rel"
    mkdir -p "$(dirname "$t")" "$(dirname "$h")"
    "$TAGBIN/$ax_exe" "$@" > "$t" 2>&1; et=$?
    "$HEADBIN/$ax_exe" "$@" > "$h" 2>&1; eh=$?
    n=$((n + 1))
    if [ "$et" -ne "$eh" ]; then echo "EXIT-DIFF  $ax_label  (tag=$et head=$eh)"; fail=$((fail + 1)); return; fi
    if [ "$et" -ne 0 ]; then skipped=$((skipped + 1)); printf '%s(%s) ' "$ax_label" "$et" >> "$OUT/skiplist"; return; fi
    cmp -s "$t" "$h" || same_text "$t" "$h" || {
        if is_known "$ax_label"; then
            echo "KNOWN-DIFF $ax_label  (explained in tools/lib-ab.sh)"; known=$((known + 1))
            printf '%s ' "$ax_label" >> "$OUT/knownlist"
        else
            echo "TEXT-DIFF  $ax_label"; fail=$((fail + 1))
        fi
    }
}

echo "lib-ab: HEAD${OPT:+ ($OPT)} vs $TAG ($TAG_SHA, $TAG_OPT), corpus renders at --seconds $CAP"

# ---- 1. every corpus song ----
FOREIGN=local/_corpus
missing=0
for d in classics fx openmpt-tests sid-wizard; do
    [ -d "$FOREIGN/$d" ] || { echo "MISSING    $FOREIGN/$d: its songs are not compared"; missing=$((missing + 1)); }
done
FOREIGN_DIR=; [ -d "$FOREIGN" ] && FOREIGN_DIR=$FOREIGN
find tests/corpus $FOREIGN_DIR -type f \( -name '*.it' -o -name '*.swm' -o -name '*.sws' \
    -o -name '*.swt' -o -name '*.swq' -o -name '*.zon' \) | sort > "$OUT/list"
in_the_tag() { # <song>: there, or where that tree had it
    for p in "$1" "tests/corpus/${1#"$FOREIGN"/}" "tests/corpus/swm/${1##*/}" "gallery/swm/${1##*/}" "gallery/duet/${1##*/}"; do
        [ -f "$TREE/$p" ] && return 0
    done
    return 1
}
while IFS= read -r f; do
    if ! in_the_tag "$f"; then
        newfiles=$((newfiles + 1)); printf '%s ' "$f" >> "$OUT/newlist"; continue
    fi
    ab "render:$f" "r/$(printf '%s' "$f" | tr '/' '_').wav" duet --render @OUT@ --seconds "$CAP" "$f"
done < "$OUT/list"

# ---- 2. self-tests + traces ----
ab sid-test  s/sid.wav  duet --sid-test  @OUT@
ab dust-test s/dust.wav duet --dust-test @OUT@
ab dusk-test s/dusk.wav duet --dusk-test @OUT@
SWI=$(find tests/corpus -name '*.swi' | sort | head -1)
[ -n "$SWI" ] && ab swi-test s/swi.wav duet --swi-test @OUT@ "$SWI"
SWM=$(find tests/corpus -name 'congabeat.swm' | head -1)
[ -n "$SWM" ] && ab swm-trace t/swm.trace duet --swm-trace @OUT@ --seconds 30 "$SWM"
DUSTZ=$(ls tests/corpus/dust/*.zon 2>/dev/null | sort | head -1)
[ -n "$DUSTZ" ] && ab dust-trace t/dust.trace duet --dust-trace @OUT@ "$DUSTZ"
DUSKZ=$(ls tests/corpus/dusk/*.zon 2>/dev/null | sort | head -1)
[ -n "$DUSKZ" ] && ab dusk-trace t/dusk.trace duet --dusk-trace @OUT@ "$DUSKZ"

# ---- 3. bounce / stems / fade ----
BV=$(find tests/corpus -name 'bounce-voices.zon' | head -1)
[ -n "$BV" ] && ab bounce-block b/bounce.wav duet --render @OUT@ --bounce-block 0:0-F "$BV"
DS=$(find tests/corpus -name 'dust-strips.zon' | head -1)
if [ -n "$DS" ]; then
    ab stems b/stems.wav duet --render @OUT@ --stems --seconds 4 "$DS"
    n=$((n + 1))
    tdirs=$(find "$OUT/tag/b" -type d -name '*-stems*' | sort)
    hdirs=$(find "$OUT/head/b" -type d -name '*-stems*' | sort | sed "s|$OUT/head|$OUT/tag|")
    if [ -z "$tdirs" ]; then
        echo "STEMS-DIR  missing — the --stems road produced no directory"; fail=$((fail + 1))
    elif [ "$tdirs" != "$hdirs" ]; then
        echo "STEMS-DIR  the two sides made different directories"; fail=$((fail + 1))
    else
        for d in $tdirs; do
            diff -rq "$d" "$(printf '%s' "$d" | sed "s|$OUT/tag|$OUT/head|")" >/dev/null 2>&1 \
                || { echo "BYTE-DIFF  stems-dir $d"; fail=$((fail + 1)); }
        done
    fi
fi
DK=$FOREIGN/classics/dk-tune.it
[ -f "$DK" ] || { echo "MISSING    $DK: the fade, flag, page and picture rows that use it"; missing=$((missing + 1)); DK=; }
[ -n "$DK" ] && ab fade b/fade.wav duet --render @OUT@ --fade 2 "$DK"

# ---- 3b. the flag roads (XXI.b: one boot road for every mode) ----
# The CLI shapes the corpus walk above never spells: a typed
# --sid-channels / --sid-model / --sid-quality / --subtune, --bare, a
# CLI co-play (.it beside .swm), loose .swi beside an .it or an .swm,
# the SWM export off a rig, the two small resaves, --swi-dump, --dump
# of a .zon — and the page dumps of the same shapes. Byte-pinned here
# so a letter that moves the boot road again (XXI.c, XXI.d) cannot
# drift a flag corner the sound rows do not reach.
HZ2=$(find tests/corpus -name 'hybrid-demo.zon' | head -1)
SW1=$(find tests/corpus -name 'arp-major.swi' | head -1)
SW2=$(find tests/corpus -name 'bass-drum.swi' | head -1)
SENDS=$(find tests/corpus -name 'sends.zon' | head -1)
if [ -n "$DK" ] && [ -n "$SW1" ] && [ -n "$SW2" ]; then
    ab flag:sidchans f/sidchans.wav duet --render @OUT@ --seconds 6 --sid-channels 5,6,7 "$DK" "$SW1" "$SW2"
    ab flag:export-cli f/export-cli.swm duet --export-swm @OUT@ --sid-channels 5,6,7 "$DK" "$SW1"
    for p in proj pattern ins swi mixer; do
        abtxt "flag:sidchans:$p" "f/sidchans.$p.txt" duet --dump-screen --page "$p" --sid-channels 5,6,7 "$DK" "$SW1" "$SW2"
        abtxt "flag:swi-only:$p" "f/swi-only.$p.txt" duet --dump-screen --page "$p" "$SW1"
    done
fi
if [ -n "$DK" ] && [ -n "$SWM" ]; then
    ab flag:cli-coplay f/cli-coplay.wav duet --render @OUT@ --seconds 6 "$DK" "$SWM"
    for p in proj pattern ins; do
        abtxt "flag:cli-coplay:$p" "f/cli-coplay.$p.txt" duet --dump-screen --page "$p" "$DK" "$SWM"
        [ -n "$SW1" ] && abtxt "flag:swm-swi:$p" "f/swm-swi.$p.txt" duet --dump-screen --page "$p" "$SWM" "$SW1"
    done
fi
if [ -n "$HZ2" ]; then
    ab flag:sidmodel f/sidmodel.wav duet --render @OUT@ --seconds 6 --sid-model 6581 "$HZ2"
    ab flag:quality f/quality.wav duet --render @OUT@ --seconds 6 --sid-quality fast "$HZ2"
    ab flag:export-zon f/export-zon.swm duet --export-swm @OUT@ "$HZ2"
    for p in proj ins mixer; do
        abtxt "flag:sidmodel:$p" "f/sidmodel.$p.txt" duet --dump-screen --page "$p" --sid-model 6581 "$HZ2"
    done
fi
[ -n "$SENDS" ] && ab flag:bare f/bare.wav duet --render @OUT@ --seconds 6 --bare "$SENDS"
# (no --subtune row: no corpus module carries a second subtune — s129)
[ -n "$DK" ] && ab flag:resave-it f/resave.it duet --resave @OUT@ "$DK"
[ -n "$SW2" ] && ab flag:resave-swi f/resave.swi duet --resave @OUT@ "$SW2"
[ -n "$SW1" ] && [ -n "$SW2" ] && abtxt flag:swi-dump f/swi-dump.txt duet --swi-dump "$SW2" "$SW1"
CO=$(find tests/corpus -name 'co-demo.zon' | head -1)
[ -n "$CO" ] && abtxt flag:dump-zon f/dump-zon.txt duet --dump "$CO"
for p in proj pattern ins swi mixer; do
    abtxt "flag:bare-launch:$p" "f/bare-launch.$p.txt" duet --dump-screen --page "$p"
done

# ---- 4. the text layer ----
PAGES="pattern ins swi smp chords seed proj song swmsong mixer mixfx mixfx2 viz help open ptnlen undo fxreport osc pcm bounce sheet tempo newsw export savereport fx"
HZ=$(find tests/corpus -name 'hybrid-demo.zon' | head -1)
for f in "$DK" "$HZ" "$SWM"; do
    [ -n "$f" ] || continue
    base=$(basename "$f")
    abtxt "dump:$base" "d/$base.dump" duet --dump "$f"
    abtxt "dumppat:$base" "d/$base.pat" duet --dump-pat 0 "$f"
    for p in $PAGES; do
        abtxt "page:$p:$base" "d/$base.$p.txt" duet --dump-screen --page "$p" "$f"
    done
done

# ---- 5. the pixel layer ----
[ -n "$DK" ] && ab gui-shot g/shot.bmp duet-gui --gui-shot 60 @OUT@ --gui-keys "down cdown tab" "$DK"

echo "lib-ab: rows $n  skipped-consistent $skipped  new-since-tag $newfiles  known-diff $known  FAILURES $fail"
[ -s "$OUT/skiplist" ] && { printf 'lib-ab: skipped: '; cat "$OUT/skiplist"; echo; }
[ -s "$OUT/newlist" ] && { printf 'lib-ab: new since the tag (no baseline to compare against): '; cat "$OUT/newlist"; echo; }
[ -s "$OUT/knownlist" ] && { printf 'lib-ab: known-diff: '; cat "$OUT/knownlist"; echo; }
if [ "$fail" -gt 0 ]; then
    echo "lib-ab: NOT IDENTICAL — the transition moved the binary"
    exit 1
fi
if [ "$missing" -gt 0 ]; then
    echo "lib-ab: NOT COMPLETE — $missing things are not in this copy, see MISSING above"
    exit 1
fi
echo "lib-ab: ALL IDENTICAL"
