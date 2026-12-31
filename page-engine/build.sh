#!/usr/bin/env bash
# build.sh: the WebAssembly programs of DUET's product page, from this repository, and one that is not on it today.
#
#   page-engine/build.sh <new folder>
#
# duet.wasm is the engine, with page-engine.patch, and comes with the two scripts that drive it. viz.wasm is the
# visualizer, xlat.wasm the translating paste. All of them are built from the tag below, in a temporary clone: this
# checkout stays as it is.
set -euo pipefail
tag=v1.0.0-beta.3.1
tag=${FROM:-$tag} # FROM=HEAD tries the last commit

stop() { printf 'STOPPED: %s\n' "$@" >&2; exit 1; }
(($# == 1)) && [[ $1 != -* ]] || { sed -n '2,8s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 2; }
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
[[ ! -e $1 ]] || stop "$1 exists already, and nothing is overwritten. Give a new folder."
[[ $(zig version 2>/dev/null) = 0.15.* ]] || stop "this DUET is built with Zig 0.15.2, and here 'zig version' says: $(zig version 2>&1 | head -1)"
root=$(git -C "$here" rev-parse --show-toplevel 2>/dev/null) ||
  stop "$here is not in a git clone. The tag $tag is needed, so clone the repository instead of downloading a zip."
git -C "$root" rev-parse --verify --quiet "$tag^{commit}" >/dev/null || stop "this clone has no tag $tag. Get the tags with: git fetch --tags"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/page-engine.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
clone() { git clone -q --shared --no-checkout "$root" "$tmp/$1" && git -C "$tmp/$1" -c advice.detachedHead=false checkout -q "$tag"; }

# the engine
clone engine
git -C "$tmp/engine" apply "$here/page-engine.patch"
(cd "$tmp/engine" && zig build wasm)

# the other two are small programs around DUET as it is
clone duet
cd "$tmp/duet"
cp "$here"/{viz,xlat}.zig .
: >sizes.zig # the buffer sizes of src/options.zig: none is chosen
common=(-target wasm32-wasi -mexec-model=reactor -fno-entry -rdynamic -O ReleaseSmall)

# movy draws for the visualizer, and DUET's screens name what EXPORT .SID says. The build above has fetched both
fetched=$(zig env | sed -n 's/^ *\.global_cache_dir = "\(.*\)",$/\1/p')/p
movy=$fetched/$(grep -o 'movy-[0-9][^"]*' build.zig.zon) zig64=$fetched/$(grep -o 'zig64-[0-9][^"]*' build.zig.zon)
png=$(dirname "$(find "$movy" -name lodepng.h | head -1)")
cat >src/app/page_app.zig <<'Z'
pub const vizview = @import("ui/vizview.zig");
pub const logoview = @import("ui/logoview.zig");
pub const hud = @import("ui/hud.zig");
pub const theme = @import("ui/theme.zig");
pub const TextCanvas = @import("ui/canvas.zig").TextCanvas;
Z
zig build-exe "${common[@]}" -fsingle-threaded -lc -lc++ --name viz \
  --dep app --dep movy --dep duet -Mroot=viz.zig \
  --dep movy --dep duet --dep duet_logo_png --dep sidmaker --dep keymap_sidwizard -Mapp=src/app/page_app.zig \
  -I "$png" "$png/lodepng.c" -Mmovy="$movy/src/movy.zig" \
  --dep duet_options -I vendor/resid -I src/sid -cflags -DVERSION='"0.16"' -- vendor/resid/*.cc src/sid/sid_shim.cpp -Mduet=src/duet.zig \
  --dep duet --dep zig64 --dep sid-maker-1 --dep sid-maker-2 --dep sid-maker-3 --dep sid-maker-4 -Msidmaker=src/sidmaker/sidmaker.zig \
  -Mzig64="$zig64/src/zig64.zig" -Msid-maker-1=vendor/sid-maker/SID-Maker.prg -Msid-maker-2=vendor/sid-maker/SID-Maker-2SID.prg \
  -Msid-maker-3=vendor/sid-maker/SID-Maker-3SID.prg -Msid-maker-4=vendor/sid-maker/SID-Maker-4SID.prg \
  -Mkeymap_sidwizard=keymaps/sidwizard.zon -Mduet_options=sizes.zig -Mduet_logo_png=assets/duet.png

echo 'pub const page_chordedit = @import("chordedit.zig");' >>src/app/ui/fxacross.zig
zig build-exe "${common[@]}" -lc --name xlat \
  --dep fxacross --dep duet -Mroot=xlat.zig \
  --dep duet -Mfxacross=src/app/ui/fxacross.zig \
  --dep duet_options -Mduet=src/duet.zig -Mduet_options=sizes.zig

cd "$OLDPWD"
mkdir -p "$1"
cp "$tmp"/engine/zig-out/web/{duet.wasm,duet-web.js,duet-worklet.js} "$tmp"/duet/{viz,xlat}.wasm "$1/"
ls -l "$1"
