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
#   1. every corpus song under tests/corpus/ (.it/.swm/.sws/.swt/
#      .swq/.zon), rendered at --seconds ${LIB_AB_SECONDS:-20}. A file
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
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CACHE=${LIB_AB_CACHE:-$HOME/.cache/duet-lib-ab}
TAG=${LIB_AB_TAG:-dc-blocked}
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
echo "lib-ab: building HEAD ${OPT:-in the default mode} ..."
zig build $OPT || { echo "lib-ab: HEAD build FAILED"; exit 2; }

TAGBIN="$TREE/zig-out/bin"
HEADBIN="$ROOT/zig-out/bin"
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
# EIGHT ENTRIES SINCE s148, AND EVERY ONE OF THEM IS AN openmpt PLAYER
# TEST. XXVI.b closed the empty-map-slot rule (a cell whose instrument
# number lands in a note-map slot with no sample is ignored ENTIRELY --
# `NoMapEffects.it` rendered 0.5 s where the file plays 9.4 s). A
# conformance fix MOVES THE FILE THAT TESTS IT, and that is the point of
# the file; what it must not move is real music. It did not: the whole
# corpus outside `openmpt-tests/` was measured first -- 0 of its 62 IT
# modules can even reach the rule -- and lib-ab then said the same thing
# by rendering all 378 rows. So these eight stand here with their
# session, and the baseline keeps meaning what it means for everything
# else. (25 of the 189 real modules under gallery/ and local/ DO reach
# the rule, including two named leads, `a-dtranc` and `msk-oxy`; none of
# them is in the baseline.)
#
# EMPTY FROM s147 TO s148, AND THAT IS THE POINT. The tag is `dc-blocked`
# (XXV.k THE BATCHED BASELINE MOVE, m64's ruling: five held fixes and
# one tag step). The single entry that had been waiting here --
# `render:tests/corpus/openmpt-tests/VibratoDouble.it`, XXV.j's own
# doubled-vibrato test, the one file in 391 that could see the fix --
# went INSIDE the tag with the move, exactly as s141/s142's three
# `page:osc` dumps and s143's two `page:chords` dumps went inside
# `tick-truncate`. A baseline with standing exceptions cannot tell
# anyone anything. This one means ALL IDENTICAL or a real regression,
# and nothing else. It was empty from s135 to s140 under `chunk-exact`
# (THE CHIP CLOCK SLACK) and from s147's T4 to XXV.j under
# `tick-truncate` (THE TICK TRUNCATES), for the same reason.
#
# WHAT `dc-blocked` CONTAINS, so a moved row can be read against it:
#   XXV.k/1  ITTECH's `if (OldEffects) depth <<= 1` -- 0 rows here
#            (12 of its 13 files live under local/, the 13th is new
#            since `tick-truncate`)
#   XXV.k/2  IT's own waveform tables, one pair -- 1 row, vibrato.it
#   XXV.k/3  a voice that ENDS zeroes its declick gains -- 19 rows,
#            every one a corpus file carrying a `^^^` or a `~~~`
#   XXV.k/4  a DC blocker per chip strip -- 29 rows, every one with a
#            chip in it, and dust-test/dusk-test byte-identical
# plus the 129 files that were new since `tick-truncate` and join the
# comparison for the first time under this one (F24).
#
# The shape of an entry, if one is ever needed again:
#   sid-test  s129: the self-test's noise hat asked for 9 kHz ... clamped
# s148, XXVI.b — THE EMPTY MAP SLOT EATS THE WHOLE CELL. Eight of the
# 140 openmpt IT player tests build a cell on an empty note-map slot,
# so eight renders moved and NOTHING else did. Six moved up, one closed
# a LEN-DIFF, and one (`PortaInsNum`) reads LOWER on the conformance
# board while its render got BETTER -- taking out seven rows of wrong
# silence left the remaining error dominating a scale-invariant
# correlation's variance; the level residual against the oracle's own
# left channel goes p90 106.75 dB -> 5.20 and 41 bad windows -> 26.
# Every one of the eight carries its before/after in tools/it-conform.py's
# TABLE.
#
# s149, XXVI.a/1 -- THE NOTE FADE IS NOT A KEY-OFF. `~~~` starts the
# fadeout and does nothing else: it does not set the key-off flag (so a
# held volume envelope stays on its sustain point while the fade runs)
# and in SAMPLE MODE it does nothing at all. FOUR more renders moved,
# every one of them an openmpt player test again and every one a file
# whose pattern carries a `~~~`: NoteFade-SmpMode (+0.033 -> +0.997,
# PASSES), NoMapEffects (already listed above; F82's 6 dB step closed,
# +0.891 -> +0.999, PASSES), OffsetWithInstr (-31.8 -> -34.9 dBFS),
# ResetEnvNoteOffOldFx2 (+0.122 -> +0.076, still a GAP and XXVI.a/3's)
# and test-notes1c (PASS both sides). No real module moved.
# s149, XXVI.a/2 -- `SCx` IS `^^^`. schism runs one fx_note_cut for both
# and it ENDS the channel (the fade flag with the fadeout already at
# zero); DUET zeroed the volume and left the voice sounding at gain 0,
# so everything downstream that asks "is something still playing here?"
# answered yes for the rest of the song. NINE more renders moved:
# cut-carry (+0.805 -> +0.998 corr, PASSES), scx (-37.7 -> -48.9 dBFS,
# PASSES), filter-reset-carry (+0.705 -> +0.854), CarryCompatGxxPortaWithIns
# (+0.097 -> +0.125), NoteOffInstr, SCx-Reset, StoppedInstrSwap,
# PortaResetAfterRetrigger (PASS both sides) -- and ONE REAL MODULE,
# tests/corpus/fx/class05.it (maktone, 700 `SC4` cells and 32 `SC5`).
# THAT ONE WAS MEASURED AGAINST THE ORACLE BEFORE IT WAS COMMITTED,
# because this is the class of move m64's batching ruling is about: its
# worst 30 s window against openmpt goes +0.991 -> +0.994, its level
# residual median 0.06 -> 0.05 dB and p90 0.27 -> 0.22, and its
# sample-to-sample discontinuity histogram is UNCHANGED to the count
# (max step 13157 both sides, 41240 steps over 3000 both sides), so the
# instant stop adds no click where the 10 ms ramp-out used to be. It
# moved TOWARDS openmpt on every axis this tree can measure.
# s149, XXVI.a/3 -- THE BARE INSTRUMENT NUMBER. A number alone re-plays
# the channel's last note only when it names a DIFFERENT instrument (in
# sample mode, a different sample), when nothing is still sounding, or
# when the row carries an `Oxx`; we re-played it every time. ITTECH.TXT
# does not describe the cell, so all five clauses were measured against
# openmpt on a stepping probe (internal_docs/BATTERY.md § THE STEP
# PROBE, § THE BARE INSTRUMENT NUMBER). SEVEN more renders moved, every
# one an openmpt player test: EnvReset (+0.573 -> +0.997, PASSES),
# envoff (+0.735 -> +1.000, PASSES), PanReset (-32.4 -> -68.1, PASSES),
# PitchPanReset (-18.6 -> -56.8, PASSES), s7xinsnum (+0.962 -> +0.998),
# PanbrelloHold (-0.006 -> +0.692) and InstrAfterMultisamplePorta.
# s149, XXVI.a/4 -- THE KEY-OFF LAW. schism's fx_key_off has no road
# that ends a voice: in SAMPLE MODE a `===` releases the sustain loop
# and the sample plays ON, to its end or around its loop for ever (that
# is what `^^^` and `SCx` are for), and in instrument mode a LOOPING
# volume envelope with a nonzero fadeout starts the fadeout on the key,
# because a looping envelope never reaches an end. Measured on the step
# probe: openmpt renders a `===` bit-identically to no cell at all, on a
# one-shot sample and on a looping one alike. THREE openmpt tests moved
# (EnvLoops +0.723 -> +0.988 PASSES -- and its it-ab `corr` row, which
# had read +0.825 since M4 and could not say which half was wrong, goes
# +0.825 -> +0.994; SampleSustainAfterPorta +0.886 -> +0.996 PASSES;
# SampleSustainAfterPortaCompatGxx +0.711 -> +0.798; plus
# OffsetWithInstr -34.9 -> -58.5 PASSES, already listed above) -- AND
# FOUR OF DUET'S OWN DEMO SONGS, all four sample mode, where a `===`
# now lets the sample ring out instead of cutting it: `dusk/acid-demo`
# (corr 0.947, +0.0 to +1.8 dB per second, +0.3 median),
# `dusk/acid-demo2` (corr 0.935, +0.0 to +1.6 dB), `coplay/co3-demo`
# and `hybrid/hybrid-demo` (corr 0.9997 / 0.9989, per-second level
# UNCHANGED to 0.1 dB). Nothing runs away and no third-party module is
# in the list.
# s149, XXVI.a/5 -- THE OLD EFFECTS NOTE-OFF, three clauses schism
# carries and ITTECH.TXT does not: an instrument number on a NOTE-LESS
# cell re-arms all three envelope positions and the fadeout (under OLD
# EFFECTS, or under COMPATIBLE GXX on a porta row); `=== 01` then takes
# the key-off straight back, so it is not a key-off at all, though the
# SAMPLE's sustain loop stays released; and `=== 02` makes the playing
# note take the OTHER sample's volume and pan and nothing else of it.
# FIVE more renders moved, every one an openmpt player test: noteoff3
# (+0.145 -> +0.988, PASSES), ins-xc (+0.569 -> +0.995, PASSES), ins-ox
# (+0.739 -> +0.967, PASSES), ResetEnvNoteOffOldFx (-0.280 -> +0.816,
# the worst row on the board) and ins-oc (+0.466 -> +0.677);
# ResetEnvNoteOffOldFx2 (+0.076 -> +0.677) is already listed above.
# s149, XXVI.a/6 -- THE CARRY IS THE INSTRUMENT'S OWN. "Carry" means
# THIS instrument's envelope continues where IT left off, so a new note
# under a DIFFERENT instrument starts from 0 however the carry flags are
# set; DUET carried across any instrument. Measured on a ramp-envelope
# probe (a second `C-5 01` continues the ramp bit-identically, a
# `C-5 02` with the same envelope and the same carry flag drops back to
# the bottom); schism carries in both cases and openmpt does not.
# THREE renders moved: vol-env-carry (+0.351 -> +0.999, PASSES),
# flt-env-carry (PASS both sides) -- AND ONE REAL MODULE,
# `classics/1_channel_moog.it`, WHICH GOT BETTER: its worst 30 s window
# against openmpt goes +0.992 -> +0.995 and its level residual p90
# 0.85 -> 0.80 dB, which is also the it-ab `moog` corr row +0.992 ->
# +0.994 and its level p90 0.83 -> 0.68 dB (both re-pinned).
# s149, XXVI.a/7 -- THE TWO TREMOLO DEFECTS, named and measured in
# XXV.k (FINDINGS F73) and left deliberately: a fresh `Rxy` must read
# the waveform at its CURRENT position and step afterwards (schism's
# fx_tremolo, the same read-then-advance law XXV.f measured for
# panbrello), and a new note must NOT rewind the tremolo position the
# way it rewinds the vibrato's. ONE render moved, `tremolo.it` itself:
# +0.908 -> +0.976, PASSES. Not one other file in the 378 carries an
# `Rxy` where it could show.
KNOWN_DIFF=" \
render:tests/corpus/openmpt-tests/tremolo.it \
render:tests/corpus/classics/1_channel_moog.it \
render:tests/corpus/openmpt-tests/vol-env-carry.it \
render:tests/corpus/openmpt-tests/flt-env-carry.it \
render:tests/corpus/openmpt-tests/ResetEnvNoteOffOldFx.it \
render:tests/corpus/openmpt-tests/noteoff3.it \
render:tests/corpus/openmpt-tests/ins-oc.it \
render:tests/corpus/openmpt-tests/ins-ox.it \
render:tests/corpus/openmpt-tests/ins-xc.it \
render:tests/corpus/coplay/co3-demo.it \
render:tests/corpus/dusk/acid-demo.it \
render:tests/corpus/dusk/acid-demo2.it \
render:tests/corpus/hybrid/hybrid-demo.it \
render:tests/corpus/openmpt-tests/EnvLoops.it \
render:tests/corpus/openmpt-tests/SampleSustainAfterPorta.it \
render:tests/corpus/openmpt-tests/SampleSustainAfterPortaCompatGxx.it \
render:tests/corpus/openmpt-tests/EnvReset.it \
render:tests/corpus/openmpt-tests/envoff.it \
render:tests/corpus/openmpt-tests/PanReset.it \
render:tests/corpus/openmpt-tests/PitchPanReset.it \
render:tests/corpus/openmpt-tests/PanbrelloHold.it \
render:tests/corpus/openmpt-tests/s7xinsnum.it \
render:tests/corpus/openmpt-tests/InstrAfterMultisamplePorta.it \
render:tests/corpus/fx/class05.it \
render:tests/corpus/openmpt-tests/cut-carry.it \
render:tests/corpus/openmpt-tests/scx.it \
render:tests/corpus/openmpt-tests/SCx-Reset.it \
render:tests/corpus/openmpt-tests/filter-reset-carry.it \
render:tests/corpus/openmpt-tests/CarryCompatGxxPortaWithIns.it \
render:tests/corpus/openmpt-tests/NoteOffInstr.it \
render:tests/corpus/openmpt-tests/StoppedInstrSwap.it \
render:tests/corpus/openmpt-tests/PortaResetAfterRetrigger.it \
render:tests/corpus/openmpt-tests/NoteFade-SmpMode.it \
render:tests/corpus/openmpt-tests/OffsetWithInstr.it \
render:tests/corpus/openmpt-tests/ResetEnvNoteOffOldFx2.it \
render:tests/corpus/openmpt-tests/test-notes1c.it \
render:tests/corpus/openmpt-tests/NoMapEffects.it \
render:tests/corpus/openmpt-tests/NoMap.it \
render:tests/corpus/openmpt-tests/emptyslot.it \
render:tests/corpus/openmpt-tests/empty_sample_offset.it \
render:tests/corpus/openmpt-tests/gxsmp.it \
render:tests/corpus/openmpt-tests/gxsmp2.it \
render:tests/corpus/openmpt-tests/PortaInsNum.it \
render:tests/corpus/openmpt-tests/PortaInsNumCompat.it "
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
        cmp -s "$t" "$h" || {
            if is_known "$ab_label"; then
                echo "KNOWN-DIFF $ab_label  (explained in tools/lib-ab.sh)"; known=$((known + 1))
                printf '%s ' "$ab_label" >> "$OUT/knownlist"
            else
                echo "BYTE-DIFF  $ab_label"; fail=$((fail + 1))
            fi
        }
    fi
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
    cmp -s "$t" "$h" || {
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
find tests/corpus -type f \( -name '*.it' -o -name '*.swm' -o -name '*.sws' \
    -o -name '*.swt' -o -name '*.swq' -o -name '*.zon' \) | sort > "$OUT/list"
while IFS= read -r f; do
    if [ ! -f "$TREE/$f" ]; then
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
DK=$(find tests/corpus -name 'dk-tune.it' | head -1)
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
SW2=$(find tests/corpus -name 'agogo.swi' | head -1)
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
PAGES="pattern ins swi smp chords seed proj song swmsong mixer mixfx mixfx2 viz help open ptnlen undo fxreport osc pcm bounce tempo newsw export savereport fx"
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
echo "lib-ab: ALL IDENTICAL"
