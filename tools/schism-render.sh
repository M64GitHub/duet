#!/bin/sh
# THE SECOND WITNESS (s158) — render an IT module with Schism Tracker,
# headless, at 48 kHz, the way every oracle render in this tree is made.
#
#   sh tools/schism-render.sh out.wav song.it        # the stereo mix
#   sh tools/schism-render.sh 'out-%c.wav' song.it   # one wav PER CHANNEL
#                                                    #   (Schism's own %c:
#                                                    #   out-01.wav, out-02.wav …)
#   sh tools/schism-render.sh --version              # which Schism this is
#
# WHY A SECOND PLAYER. Every IT verdict in this tree was judged against
# ONE oracle, openmpt123 — and openmpt BRANCHES ITS REPLAY on a file's
# tracker stamp (a ModPlug-written module gets ModPlug's panbrello, an
# old-OpenMPT one gets the ProTracker period ladder), so three
# differences had to be RULED ours by reading openmpt's source rather
# than measured. Schism Tracker plays Impulse Tracker's law with no
# stamp branch, exactly as DUET does, and its disk writer runs
# headless in a tenth of a second. Where the two players agree against
# us the defect is ours; where Schism sides with us against openmpt,
# the ruling is confirmed by a measurement. It is a WITNESS, not an
# authority: its player shares ModPlug ancestry with openmpt, it fails
# 16 of the 140 conformance files we pass, and ITTECH.TXT + IT.TXT
# remain the law. Its source (../space_outta/schismtracker) stays
# READ-ONLY, GPL — running the binary is use, not transcription.
#
# THE RATE LAW — RENDER NATIVELY AT 48000, NEVER RESAMPLE. Schism's disk
# writer takes its rate from the user's config ([Diskwriter] rate=…,
# default 44100) and has no flag for it. A 44100 render resampled to
# 48000 is NOT comparable at lag 0: IT's tick is floor(2.5*rate/tempo)
# whole samples at EACH rate, so the two clocks drift apart — measured
# 30, 70, 100, 160 ms across the quarters of a six-minute song, which
# wrecks a 50 ms envelope correlation and reads as a wrong engine
# (GOTCHAS § THE SECOND WITNESS). So this script sets the rate in the
# config ONCE (backing the file up as config.pre-duet), and REFUSES a
# render whose header says anything else.
#
# WHERE THE CONFIG IS. macOS: ~/Library/Application Support/Schism
# Tracker/config — found through the system API, so a scratch $HOME
# does NOT move it (tried, s158). Linux: $XDG_CONFIG_HOME/schism/config
# or ~/.schism/config. $SCHISM_CONFIG overrides. A headless --diskwrite
# run reads the config and does not rewrite it.
set -u

SCHISM="${SCHISM:-}"
if [ -z "$SCHISM" ]; then
    if [ -x "/Applications/Schism Tracker.app/Contents/MacOS/schismtracker" ]; then
        SCHISM="/Applications/Schism Tracker.app/Contents/MacOS/schismtracker"
    elif command -v schismtracker >/dev/null 2>&1; then
        SCHISM="$(command -v schismtracker)"
    else
        echo "schism-render: no Schism Tracker found (set SCHISM=<binary>; macOS: the app in /Applications)" >&2
        exit 2
    fi
fi

RATE=48000
noise() { grep -v 'NSEventModifierFlagFunction' ; }

if [ "${1:-}" = "--version" ]; then
    "$SCHISM" --version 2>&1 | noise | head -1
    exit 0
fi
[ $# -eq 2 ] || { echo "usage: sh tools/schism-render.sh <out.wav | 'out-%c.wav' | --version> <song.it>" >&2; exit 2; }
OUT="$1"; SONG="$2"
[ -f "$SONG" ] || { echo "schism-render: no such module: $SONG" >&2; exit 2; }

# ---- the config: [Diskwriter] rate=48000, set once, backed up once
cfg="${SCHISM_CONFIG:-}"
if [ -z "$cfg" ]; then
    case "$(uname)" in
        Darwin) cfg="$HOME/Library/Application Support/Schism Tracker/config" ;;
        *) cfg="${XDG_CONFIG_HOME:-$HOME/.config}/schism/config"
           [ -f "$cfg" ] || cfg="$HOME/.schism/config" ;;
    esac
fi
have=$(awk -F= '/^\[/{s=$0} s=="[Diskwriter]" && $1=="rate"{print $2}' "$cfg" 2>/dev/null | tail -1)
if [ "$have" != "$RATE" ]; then
    mkdir -p "$(dirname "$cfg")"
    if [ -f "$cfg" ]; then
        [ -f "$cfg.pre-duet" ] || cp "$cfg" "$cfg.pre-duet"
        if grep -q '^\[Diskwriter\]' "$cfg"; then
            awk -v r="$RATE" '
                /^\[/ { if (s == "[Diskwriter]" && !done) { print "rate=" r; done = 1 } s = $0 }
                s == "[Diskwriter]" && $0 ~ /^rate=/ { if (!done) { print "rate=" r; done = 1 } next }
                { print }
                END { if (!done) { if (s != "[Diskwriter]") print "[Diskwriter]"; print "rate=" r } }
            ' "$cfg" > "$cfg.tmp" && mv "$cfg.tmp" "$cfg"
        else
            printf '\n[Diskwriter]\nrate=%s\n' "$RATE" >> "$cfg"
        fi
    else
        printf '[Diskwriter]\nrate=%s\n' "$RATE" > "$cfg"
    fi
    echo "schism-render: set [Diskwriter] rate=$RATE in $cfg (was '${have:-unset}'; backup: config.pre-duet)" >&2
fi

# ---- the render
# Schism paints its status page to the terminal even headless, so its
# output is kept only when something went wrong (or SCHISM_VERBOSE=1).
log=$(mktemp -t schism-render)
"$SCHISM" --headless --diskwrite="$OUT" "$SONG" >"$log" 2>&1
st=$?
if [ $st -ne 0 ] || [ -n "${SCHISM_VERBOSE:-}" ]; then
    noise <"$log" | tr -cd '[:print:]\n' | grep -v '^ *$' >&2 || true
fi
rm -f "$log"
if [ $st -ne 0 ]; then
    echo "schism-render: Schism exited $st on $SONG" >&2
    exit $st
fi

# ---- the check: the header must say 48000, or the render is not comparable
first="$OUT"
case "$OUT" in *%c*) first=$(printf '%s' "$OUT" | sed 's/%c/01/') ;; esac
[ -f "$first" ] || { echo "schism-render: Schism wrote nothing at $first" >&2; exit 3; }
got=$(python3 -c "import wave,sys; print(wave.open(sys.argv[1]).getframerate())" "$first" 2>/dev/null)
if [ "$got" != "$RATE" ]; then
    echo "schism-render: $first is ${got:-unreadable} Hz, not $RATE — the config was not honoured; refusing (never resample: GOTCHAS § THE SECOND WITNESS)" >&2
    exit 3
fi
