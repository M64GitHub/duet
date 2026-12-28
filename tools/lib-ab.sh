#!/bin/sh
# Has anything changed that should not have? Builds an older DUET and this one, lets both do the
# same things, and compares every file that comes out, byte for byte.
#
#   LIB_AB_TAG=v0.16.1 sh tools/lib-ab.sh     against that version; any tag or commit will do
#
# What it compares: every song in tests/corpus/ and local/_corpus/ as a WAV, the first
# LIB_AB_SECONDS (20) of it. The self-tests, and the SID and synth traces. An export of a block,
# of stems, and with a fade. Every page of the program as text, and one picture of the window.
#
# It ends with ALL IDENTICAL, or names what differs and fails. A song that the older DUET does not
# have is counted as new and not compared. Without local/_corpus/, other people's songs that are
# not ours to pass on, it ends with NOT COMPLETE.
#
# The first run builds the older DUET, which takes minutes. It is kept in ~/.cache/duet-lib-ab
# (LIB_AB_CACHE), as a git worktree. This one is built the usual way, with the safety checks; for a
# faster run: LIB_AB_OPT=-Doptimize=ReleaseFast. The bytes are the same.
set -u
export DUET_SILENT=1 # nobody hears what DUET plays in here
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CACHE=${LIB_AB_CACHE:-$HOME/.cache/duet-lib-ab}
TAG=${LIB_AB_TAG:-next-level-ui}
CAP=${LIB_AB_SECONDS:-20}
OPT=${LIB_AB_OPT:-}                                # how this one is built
TAG_OPT=${LIB_AB_TAG_OPT:--Doptimize=ReleaseFast}  # and the older one: only once, so the fast way
cd "$ROOT" || exit 2
command -v xcrun >/dev/null 2>&1 || { echo "lib-ab: no xcrun on PATH; try PATH=\"\$PWD/tools/zig-sdk:\$PATH\" (README.md)"; exit 2; }
TAG_SHA=$(git rev-parse --short --verify -q "$TAG") || { echo "lib-ab: there is no $TAG here; name a version: LIB_AB_TAG=v0.16.1 sh tools/lib-ab.sh"; exit 2; }

mkdir -p "$CACHE"
# A DUET from before 28 August 2026 expects the source of movy beside it. Later ones fetch it.
if [ -d "$ROOT/../movy" ]; then ln -sfn "$ROOT/../movy" "$CACHE/movy"; else echo "lib-ab: no movy beside this folder, so a DUET from before 28 August 2026 cannot be built"; fi
TREE="$CACHE/tree-$TAG_SHA"
git worktree prune >/dev/null 2>&1
[ -d "$TREE" ] || git worktree add "$TREE" "$TAG" >/dev/null 2>&1 || { echo "lib-ab: worktree add FAILED ($TREE)"; exit 2; }
STAMP="$CACHE/built-$TAG_SHA$(printf '%s' "$TAG_OPT" | tr -c 'A-Za-z0-9' '-')"
if [ ! -f "$STAMP" ]; then
    echo "lib-ab: building the tag ($TAG = $TAG_SHA, $TAG_OPT) ..."
    (cd "$TREE" && zig build $TAG_OPT) || { echo "lib-ab: tag build FAILED"; exit 2; }
    touch "$STAMP"
fi
# LIB_AB_PREFIX=<folder> builds this one there, so that a DUET that runs from zig-out/ keeps its file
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
# What may differ. After a change that is meant to be heard or seen, put the names of the files it
# moves in here, as the script prints them, with a space before and after each one, and the reason
# in a comment. They are then printed as KNOWN-DIFF and do not fail the run.
#
# It is empty, and that is how it should be: with a list of exceptions nobody can tell what ALL
# IDENTICAL means. So when a change is accepted, compare with a DUET that has it (LIB_AB_TAG), and
# empty the list again.
KNOWN_DIFF=" "
is_known() { case "$KNOWN_DIFF" in *" $1 "*) return 0 ;; esac; return 1; }

# run_sub <folder> <program> <file> <arguments>: runs it, with <file> wherever they say @OUT@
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

# ab <name> <file> <program> <arguments>: both write a file, and the two have to be the same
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

# The version is no difference. It is in the title of every page, and in the picture's first row.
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

# abtxt <name> <file> <program> <arguments>: the same for what they print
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

# ---- every song ----
FOREIGN=local/_corpus
missing=0
for d in classics fx openmpt-tests sid-wizard; do
    [ -d "$FOREIGN/$d" ] || { echo "MISSING    $FOREIGN/$d: its songs are not compared"; missing=$((missing + 1)); }
done
FOREIGN_DIR=; [ -d "$FOREIGN" ] && FOREIGN_DIR=$FOREIGN
find tests/corpus $FOREIGN_DIR -type f \( -name '*.it' -o -name '*.swm' -o -name '*.sws' \
    -o -name '*.swt' -o -name '*.swq' -o -name '*.zon' \) | sort > "$OUT/list"
in_the_tag() { # <song>: does the older one have it, there or where it used to be?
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

# ---- the self-tests, and the traces of the chips and synths ----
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

# ---- a block, stems, a fade ----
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

# ---- options ----
# What the songs above do not need: which chip, which columns, how it is sampled, files put
# together on the command line, exports, and saving a file again.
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
# (nothing for --subtune: no module in tests/corpus/ has a second tune)
[ -n "$DK" ] && ab flag:resave-it f/resave.it duet --resave @OUT@ "$DK"
[ -n "$SW2" ] && ab flag:resave-swi f/resave.swi duet --resave @OUT@ "$SW2"
[ -n "$SW1" ] && [ -n "$SW2" ] && abtxt flag:swi-dump f/swi-dump.txt duet --swi-dump "$SW2" "$SW1"
CO=$(find tests/corpus -name 'co-demo.zon' | head -1)
[ -n "$CO" ] && abtxt flag:dump-zon f/dump-zon.txt duet --dump "$CO"
for p in proj pattern ins swi mixer; do
    abtxt "flag:bare-launch:$p" "f/bare-launch.$p.txt" duet --dump-screen --page "$p"
done

# ---- every page as text ----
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

# ---- a picture of the window ----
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
