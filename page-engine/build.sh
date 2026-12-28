#!/usr/bin/env bash
# build.sh: the engine of DUET's product page, duet.wasm, from this repository.
#
#   page-engine/build.sh <new folder>
#
# It takes DUET at the tag below, applies page-engine.patch, builds, and puts duet.wasm and the two scripts that
# drive it into the new folder. It works in a temporary clone: this checkout stays as it is.
set -euo pipefail
tag=v0.10.0

stop() { printf 'STOPPED: %s\n' "$@" >&2; exit 1; }
(($# == 1)) && [[ $1 != -* ]] || { sed -n '2,7s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 2; }
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
[[ ! -e $1 ]] || stop "$1 exists already, and nothing is overwritten. Give a new folder."
[[ $(zig version 2>/dev/null) = 0.15.* ]] || stop "this DUET is built with Zig 0.15.2, and here 'zig version' says: $(zig version 2>&1 | head -1)"
root=$(git -C "$here" rev-parse --show-toplevel 2>/dev/null) ||
  stop "$here is not in a git clone. The tag $tag is needed, so clone the repository instead of downloading a zip."
git -C "$root" rev-parse --verify --quiet "$tag^{commit}" >/dev/null || stop "this clone has no tag $tag. Get the tags with: git fetch --tags"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/page-engine.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
git clone -q --shared --no-checkout "$root" "$tmp/duet"
git -C "$tmp/duet" -c advice.detachedHead=false checkout -q "$tag"
git -C "$tmp/duet" apply "$here/page-engine.patch"
(cd "$tmp/duet" && zig build wasm)

mkdir -p "$1"
cp "$tmp"/duet/zig-out/web/{duet.wasm,duet-web.js,duet-worklet.js} "$1/"
ls -l "$1"
