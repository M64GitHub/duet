#!/usr/bin/env bash
# fetch-openmpt-tests: OpenMPT's 140 Impulse Tracker player tests, from
# OpenMPT's own server into local/_corpus/openmpt-tests/.
#
#   tools/fetch-openmpt-tests.sh            # what is missing, nothing else
#   tools/fetch-openmpt-tests.sh <folder>   # ... into another folder
#
# They are not ours to pass on, so they are not in the repository. With them
# here `zig build test` also loads, writes back and walks those 140 files,
# and `sh tools/it-conform.sh` plays the whole suite. What each one tests:
# tests/corpus/MANIFEST.md, and OpenMPT's wiki,
# https://wiki.openmpt.org/Development:_Test_Cases/IT
#
# tools/openmpt-tests.sha256 is the list: a file whose sum is not the one in
# it is an error and is not kept. One file at a time, a short pause between
# two; three failed downloads in a row end the run.
set -u
cd "$(dirname "$0")/.." || exit 2
from=https://resources.openmpt.org/player_tests/it
list=tools/openmpt-tests.sha256
to=${1:-local/_corpus/openmpt-tests}

command -v curl >/dev/null || { echo "fetch-openmpt-tests: curl is not on PATH"; exit 2; }
if command -v sha256sum >/dev/null; then
    sum() { sha256sum < "$1" | cut -d' ' -f1; }
elif command -v shasum >/dev/null; then
    sum() { shasum -a 256 < "$1" | cut -d' ' -f1; }
else
    echo "fetch-openmpt-tests: neither sha256sum nor shasum is on PATH"; exit 2
fi
[ -s "$list" ] || { echo "fetch-openmpt-tests: $list is missing"; exit 2; }
mkdir -p "$to" || exit 2

part=$to/.part
trap 'rm -f "$part"' EXIT
trap 'exit 130' INT TERM

total=0 here=0 fetched=0 bad=0 in_a_row=0
while read -r want name; do
    total=$((total + 1))
    if [ -f "$to/$name" ]; then
        if [ "$(sum "$to/$name")" = "$want" ]; then here=$((here + 1)); continue; fi
        echo "$name: here, but not the published file: fetching it again"
    fi
    [ "$fetched" -gt 0 ] && sleep 0.2
    if ! curl -fsS --retry 2 --connect-timeout 20 --max-time 120 -A fetch-openmpt-tests -o "$part" "$from/$name"; then
        echo "$name: not downloaded"
        bad=$((bad + 1)) in_a_row=$((in_a_row + 1))
        [ "$in_a_row" -lt 3 ] && continue
        echo "fetch-openmpt-tests: three in a row, stopped. Run it again later: it fetches what is missing"
        exit 1
    fi
    in_a_row=0
    got=$(sum "$part")
    if [ "$got" != "$want" ]; then
        echo "$name: WRONG SUM, not kept (want $want, got $got)"
        rm -f "$part"
        bad=$((bad + 1))
        continue
    fi
    mv "$part" "$to/$name" || exit 2
    fetched=$((fetched + 1))
done < "$list"

echo "fetch-openmpt-tests: $((here + fetched)) of $total in $to ($fetched fetched, $here here before, $bad failed)"
[ "$bad" -eq 0 ]
