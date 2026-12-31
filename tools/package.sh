#!/usr/bin/env bash
# package.sh: makes the packages of a release out of the tree it stands in.
#
#   tools/package.sh <mac|windows|linux|all> <new folder>
#
#   mac/                             DUET.app and duet, for both chips and macOS 13 or later. Not signed, and no DMG yet
#   duet-<version>-windows-x86_64.zip
#   duet-<version>-linux-x86_64.tar.gz
#
# In each: README.txt, five songs (DUET.app has them inside, too), the key layouts, and licences/ with what THIRD-PARTY.md § What goes with a release
# asks for. It needs Zig 0.15.2 and python3; the Mac's part can only be made on a Mac. The same commit gives the same
# bytes, in every folder (duet-gui for Linux has the path of Zig's package cache in it, out of a header of SDL's).
set -euo pipefail
macos=13.0 glibc=2.29 # the oldest systems

stop() { echo "package.sh: $*" >&2; exit 1; }
[[ $# == 2 && $1 =~ ^(mac|windows|linux|all)$ ]] || { sed -n '2,/^set/{/^set/d;s/^# \{0,1\}//;p;}' "$0" >&2; exit 2; }
what=$1
[[ ! -e $2 && ! -L $2 ]] || stop "$2 exists already, and I overwrite nothing"
[[ -d $(dirname "$2") ]] || stop "the folder $(dirname "$2") does not exist"
new=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
cd "$(dirname "$0")/.."
wants() { [[ $what == all || $what == "$1" ]]; }
if [[ $(uname) == Darwin ]]; then
  PATH=$PWD/tools/zig-sdk:$PATH # which SDK Zig can link with
  sdk=$(xcrun --sdk macosx --show-sdk-path)
elif wants mac; then stop "DUET.app can only be made on a Mac"; fi

version=$(sed -n 's/^pub const STRING = "\(.*\)";$/\1/p' src/version.zig)
[[ -n $version ]] || stop "src/version.zig has no version"
when=$(git log -1 --format=%ct 2>/dev/null || date +%s) # the date of every file in the archives
work=$(mktemp -d "$new.XXXXXX")
trap 'jobs -p | xargs kill 2>/dev/null || true; rm -rf "$work"' EXIT
mkdir "$work/out"

# ------------------------------------------------------------------ the programs

build() { # <name> <zig build's steps and options>...
  local name=$1; shift
  zig build "$@" -Doptimize=ReleaseFast -Dstrip=true --prefix "$work/$name" >"$work/$name.log" 2>&1 ||
    { cat "$work/$name.log" >&2; stop "the build for $name failed"; }
  echo "built   $name"
}
start() { build "$@" & pids+=($!); }
finish() { local p; for p in "${pids[@]}"; do wait "$p"; done; pids=(); }
pids=()
if wants mac; then
  start arm64 tui gui -Dtarget=aarch64-macos.$macos --sysroot "$sdk"
  start x86_64 tui gui -Dtarget=x86_64-macos.$macos --sysroot "$sdk"
  finish
fi
if wants windows; then start windows gui -Dtarget=x86_64-windows-gnu; fi
if wants linux; then start linux tui gui -Dtarget=x86_64-linux-gnu.$glibc; fi
((${#pids[@]} == 0)) || finish

# ------------------------------------------------------------------ what is beside them

zig_says() { zig env | sed -n "s/.*\.$1 = \"\(.*\)\",*$/\1/p"; }
lib=$(zig_says lib_dir) packages=$(zig_says global_cache_dir)/p
package() { # <name> <build.zig.zon>: the folder of a package that the build has fetched
  local hash; hash=$(sed -n "s/.*\.hash = \"\($1-[^\"]*\)\".*/\1/p" "$2")
  [[ -n $hash && -d $packages/$hash ]] || stop "the package $1 of $2 is not in $packages"
  echo "$packages/$hash"
}
licence() { # <folder> <its name there> <what THIRD-PARTY.md calls it> <the file> [head = its first comment only]
  sed -n '/^## What goes with a release/,/^## What we/p' THIRD-PARTY.md | tr -s '\n ' ' ' | grep -qF "$3" ||
    stop "THIRD-PARTY.md § What goes with a release does not name $3"
  [[ -s $4 ]] || stop "the licence text $4 is not there"
  if [[ ${5-} == head ]]; then sed '/\*\//q' "$4"; else cat "$4"; fi >"$1/licences/$2"
}
songs=(LICENSE.txt trance/clockwork-lullaby.{zon,it} trance/two-suns-one-sky-banger.{zon,it,swm}
  acid/litmus-jack.{zon,it} chiptune/beyond-the-border.{zon,it} one-sid/strychnine.swm)

beside() { # <mac|windows|linux> <folder>
  local s movy sdl zig=$lib/../LICENSE
  [[ -s $zig ]] || zig=$lib/../../LICENSE # an installed Zig has its library in lib/zig
  mkdir -p "$2/songs" "$2/keymaps" "$2/licences"
  for s in "${songs[@]}"; do cat "gallery/songs/$s" >"$2/songs/$(basename "$s")"; done
  for s in keymaps/*.zon; do cat "$s" >"$2/$s"; done
  sed -e "s/@VERSION@/$version/" -e "s/@MACOS@/${macos%.0}/" -e "s/@GLIBC@/$glibc/" "tools/package/README-$1.txt" >"$2/README.txt"

  movy=$(package movy build.zig.zon) sdl=$(package sdl build.zig.zon)
  cat THIRD-PARTY.md >"$2/licences/THIRD-PARTY.md"
  licence "$2" DUET-and-reSID-GPL-2.0.txt '`LICENSE` (the GPL' LICENSE
  licence "$2" movy-MIT.txt "movy's \`LICENSE\`" "$movy/LICENSE"
  licence "$2" Zig-MIT.txt "Zig's \`LICENSE\`" "$zig"
  licence "$2" LLVM-libcxx-Apache-2.0.txt '`lib/libcxx/LICENSE.TXT`' "$lib/libcxx/LICENSE.TXT"
  licence "$2" musl-MIT.txt '`lib/libc/musl/COPYRIGHT`' "$lib/libc/musl/COPYRIGHT"
  licence "$2" Go-BSD-3-Clause.txt '`tools/package/Go-LICENSE.txt`' tools/package/Go-LICENSE.txt
  licence "$2" SID-Wizard-and-SID-Maker-WTFPL.txt '`examples/webplay/LICENSES/SID-Wizard-WTFPL.txt`' examples/webplay/LICENSES/SID-Wizard-WTFPL.txt
  licence "$2" zig64-MIT.txt '`tools/package/zig64-LICENSE.txt`' tools/package/zig64-LICENSE.txt
  licence "$2" JetBrainsMono-OFL-1.1.txt '`src/app/gui/assets/OFL.txt`' src/app/gui/assets/OFL.txt
  licence "$2" SDL.txt '`LICENSE.txt` of the SDL package' "$sdl/LICENSE.txt"
  case $1 in
    windows)
      licence "$2" mingw-w64.txt '`lib/libc/mingw/COPYING`' "$lib/libc/mingw/COPYING"
      licence "$2" mingw-w64-gdtoa.txt '`lib/libc/mingw/gdtoa/gdtoaimp.h`' "$lib/libc/mingw/gdtoa/gdtoaimp.h" head
      licence "$2" mingw-w64-strtok_r.txt '`lib/libc/mingw/stdio/strtok_r.c`' "$lib/libc/mingw/stdio/strtok_r.c" head
      ;;
    linux) licence "$2" SDL_linux_deps.txt '`LICENSE.txt` of SDL_linux_deps' "$(package sdl_linux_deps "$sdl/build.zig.zon")/LICENSE.txt" ;;
  esac
}

# The archives are Python's: a Mac's tar puts files of its own in, and a zip has to keep no owner and no odd date.
pack() { # <folder> <archive>
  python3 -I - "$1" "$2" "$when" <<'PY'
import gzip, os, sys, tarfile, time, zipfile
src, out, when = sys.argv[1], sys.argv[2], int(sys.argv[3])
files = sorted(os.path.join(d, f) for d, _, names in os.walk(src) for f in names)
members = [(f, os.path.relpath(f, os.path.dirname(src)), 0o755 if os.access(f, os.X_OK) else 0o644) for f in files]
if out.endswith(".zip"):
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for f, name, mode in members:
            i = zipfile.ZipInfo(name, time.gmtime(when)[:6])
            i.compress_type, i.create_system, i.external_attr = zipfile.ZIP_DEFLATED, 3, (0o100000 | mode) << 16
            z.writestr(i, open(f, "rb").read(), compresslevel=9)
else:
    with open(out, "wb") as raw, gzip.GzipFile("", "wb", 9, raw, when) as gz, tarfile.open(fileobj=gz, mode="w") as t:
        for f, name, mode in members:
            i = tarfile.TarInfo(name)
            i.size, i.mode, i.mtime = os.path.getsize(f), mode, when
            t.addfile(i, open(f, "rb"))
PY
}

if wants mac; then
  m=$work/out/mac app=$work/out/mac/DUET.app/Contents
  mkdir -p "$app/MacOS" "$app/Resources"
  lipo -create "$work/arm64/bin/duet" "$work/x86_64/bin/duet" -output "$m/duet"
  lipo -create "$work/arm64/bin/duet-gui" "$work/x86_64/bin/duet-gui" -output "$app/MacOS/duet-gui"
  cat assets/icon/duet.icns >"$app/Resources/duet.icns"
  sed -e "s/@VERSION@/$version/" -e "s/@NUMBER@/${version%%-*}/" -e "s/@MACOS@/$macos/" tools/package/Info.plist >"$app/Info.plist"
  plutil -lint -s "$app/Info.plist"
  beside mac "$m"
  cp -R "$m/songs" "$app/Resources/songs" # and in the app, which gets dragged out of the DMG alone
fi
if wants windows; then
  mkdir -p "$work/w/duet-$version"
  cat "$work/windows/bin/duet-gui.exe" >"$work/w/duet-$version/duet-gui.exe"
  beside windows "$work/w/duet-$version"
  sed -i.lf $'s/$/\r/' "$work/w/duet-$version/README.txt"; rm "$work/w/duet-$version/README.txt.lf"
  pack "$work/w/duet-$version" "$work/out/duet-$version-windows-x86_64.zip"
fi
if wants linux; then
  mkdir -p "$work/l/duet-$version"
  cp "$work/linux/bin/duet" "$work/linux/bin/duet-gui" "$work/l/duet-$version/"
  beside linux "$work/l/duet-$version"
  pack "$work/l/duet-$version" "$work/out/duet-$version-linux-x86_64.tar.gz"
fi

# ------------------------------------------------------------------ what it made

mv "$work/out" "$new"
sum() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
line() { # <file> <what it runs on>
  printf '%-40s %5.1f MB  %s\n  %s\n' "${1#"$new"/}" "$(wc -c <"$1" | awk '{print $1 / 1048576}')" "$2" "$(sum "$1")"
}
echo; echo "DUET $version in $new"
if wants mac; then
  for f in "$new/mac/DUET.app/Contents/MacOS/duet-gui" "$new/mac/duet"; do
    chips=$(lipo -archs "$f") least=$(otool -l "$f" | awk '$1 == "minos" {print $2}' | sort -u | xargs)
    [[ $least == "$macos" ]] || stop "$f wants macOS $least, and not $macos"
    line "$f" "$chips, macOS $least"
  done
fi
if wants windows; then line "$new/duet-$version-windows-x86_64.zip" "x86_64"; fi
if wants linux; then line "$new/duet-$version-linux-x86_64.tar.gz" "x86_64, glibc $glibc"; fi
