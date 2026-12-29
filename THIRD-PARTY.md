# What is not ours

DUET is by m64 and is under the GNU General Public License, version 2 or later
([LICENSE](LICENSE)); m64's songs have their own licence,
[gallery/songs/LICENSE.txt](gallery/songs/LICENSE.txt). DUET builds on the work of
others. This page names every part, who made it, its licence, and where that
licence can be read.

"Binaries" are the programs of a release: `duet` (the terminal), `duet-gui` (the
window), the library `libduet`, the two example players and `duet.wasm` (the web
player).

## In this repository

| part | by | version | licence | its text | also in the binaries |
|---|---|---|---|---|---|
| reSID, the SID chip | Dag Lem | 0.16 | GPL-2.0-or-later | `vendor/resid/COPYING`, and the head of each file | all of them |
| [zigreSID](https://github.com/M64GitHub/zigreSID), where the files of `vendor/resid/` were taken from, unchanged | m64 | 0.5.0 | MIT, reSID's own for reSID | `LICENSE` in its repository | nothing but reSID |
| miniaudio, the way to the sound card | David Reid | 0.11.22 | public domain or MIT-0, as you like | the end of `vendor/miniaudio/miniaudio.h` | all but `libduet` and `duet.wasm` |
| stb_truetype, draws the font | Sean Barrett | 1.26 | public domain or MIT, as you like | the end of `vendor/stb/stb_truetype.h` | `duet-gui` |
| JetBrains Mono, the font | The JetBrains Mono Project Authors | 2.305 | SIL Open Font License 1.1 | `src/app/gui/assets/OFL.txt` | `duet-gui`, and beside `duet.wasm` |
| SID-Wizard's player and file formats, rewritten in Zig in `src/sid/` | Hermit (Mihály Horváth) | 1.97 | "WTF licence": do what you want, a mention would be nice | `examples/webplay/LICENSES/SID-Wizard-WTFPL.txt` | all of them |
| SID-Maker, four C64 programs that make a `.sid`, unchanged, in `vendor/sid-maker/` | Hermit (Mihály Horváth) | from SID-Wizard 1.97 | the same | the same | `duet`, `duet-gui` |
| 12 SID-Wizard modules in `tests/corpus/swm/`, five instruments in `tests/corpus/sid-wizard/` | Hermit and the musicians named in the modules | from SID-Wizard 1.97 | the same | the same | no |
| cRSID, a SID emulation, inside the two test programs `tools/sidrender` and `tools/regplay` | Hermit (Mihály Horváth) | from SID-Wizard 1.97 | the same | the same | no |
| 7 Impulse Tracker modules in `gallery/it/` | NEPTUNIUM237, Beyond, elPatrixF, Djego Flochs, K. Jose | | public domain, CC0 1.0 or CC BY 4.0, each named | `gallery/MANIFEST.md` | the web player's gallery |
| descriptions of OpenMPT's IT tests, quoted in `tests/corpus/MANIFEST.md` | the authors of the [OpenMPT wiki](https://wiki.openmpt.org/Development:_Test_Cases/IT) | | [CC BY-SA 3.0](https://creativecommons.org/licenses/by-sa/3.0/) | the foot of that page | no |

## Downloaded by the first build

`build.zig.zon` names them by version and checksum. They land in Zig's package
cache (`~/.cache/zig/p/`), the licence files are in there.

| part | by | version | licence | its text | also in the binaries |
|---|---|---|---|---|---|
| [movy](https://github.com/M64GitHub/movy), draws the terminal | m64 | 0.4.2 | MIT | `LICENSE` in the package | `duet`, `duet-gui` |
| LodePNG, inside movy | Lode Vandevenne | 20230410 | zlib | the head of `src/core/lodepng/lodepng.h` | `duet`, `duet-gui` |
| the fonts JetBrains Mono and DejaVu Sans Mono, inside movy | named in the licence files | | OFL 1.1, and Bitstream Vera's licence for DejaVu | `src/export/fonts/` in the package | no |
| [zig64](https://github.com/M64GitHub/zig64), a C64's processor, for SID-Maker | m64 | 0.8.0 | MIT | `tools/package/zig64-LICENSE.txt`, a copy of the `LICENSE` in its repository; the package has none | `duet`, `duet-gui` |
| [flagZ](https://github.com/M64GitHub/flagZ), used by the own tools of movy and zig64 | m64 | 1.1.0 | MIT, by its `README.md` | no licence file in the package | no |
| [SDL](https://www.libsdl.org), the window | Sam Lantinga and the SDL contributors | 3.4.4 | zlib | `LICENSE.txt` in the package | `duet-gui` |
| parts of other projects inside SDL | named in `REUSE.toml` in the package | | BSD-3-Clause, MIT, SunPro, HIDAPI, Unlicense, CC0, Apache-2.0, HPND | `LICENSE.txt` in the package has all of them | `duet-gui`, some of them |
| [SDL's build for Zig](https://github.com/castholm/SDL) | Carl Åstholm | 0.4.2 | MIT | the head of its `build.zig` | no |
| [SDL_linux_deps](https://github.com/castholm/SDL_linux_deps), headers and Wayland code, only for a Linux build | Carl Åstholm, and the projects named in its `REUSE.toml` | commit `fd34994` | MIT, HPND, LGPL-2.1-or-later and more | `LICENSE.txt` in the package | the Wayland code (MIT, HPND) in `duet-gui` for Linux |

## What the compiler adds

Every program built with Zig 0.15.2 has parts of Zig's own library in it. Their
licences are in the Zig download, all but Go's.

| part | licence | its text | in the binaries |
|---|---|---|---|
| Zig's standard library and compiler-rt | MIT, © Zig contributors | `LICENSE` | all of them |
| musl's mathematics, written in Zig in `lib/std/math/` and `lib/compiler_rt/` (`tanh.zig`, `sin.zig` and more say so in their heads) | MIT, © Rich Felker and others | `lib/libc/musl/COPYRIGHT` | all of them |
| Go's `pow`, written in Zig in `lib/std/math/pow.zig` (its head says so) | BSD-3-Clause, © The Go Authors | `tools/package/Go-LICENSE.txt` in this repository, a copy of Go's `LICENSE` (<https://go.dev/LICENSE>) | all of them |
| libc++ and libc++abi, for reSID's C++, and libunwind | Apache-2.0 with LLVM Exceptions | `LICENSE.TXT` in `lib/libcxx/`, `lib/libcxxabi/` and `lib/libunwind/` | all of them, libunwind on Windows and Linux |
| mingw-w64's runtime | ZPL 2.1, parts of it public domain, BSD or LGPL | `lib/libc/mingw/COPYING` | those for Windows |
| gdtoa, inside mingw-w64: numbers as text | a short one of its own, © Lucent Technologies | the head of `lib/libc/mingw/gdtoa/gdtoaimp.h` | those for Windows |
| `strtok_r`, inside mingw-w64 | BSD-3-Clause, © Softweyr LLC and the University of California | the head of `lib/libc/mingw/stdio/strtok_r.c` | those for Windows |
| the start code of the GNU C library | LGPL-2.1-or-later with an exception: a program with this code in it can be passed on without conditions. `csu/init.c`, one number, is without it | the heads of `lib/libc/glibc/sysdeps/x86_64/start.S` and of the files in `lib/libc/glibc/csu/` | those for Linux |
| wasi-libc, with dlmalloc, musl and cloudlibc in it | Apache-2.0 (with or without the LLVM Exceptions) or MIT, CC0, MIT, BSD-2-Clause | `lib/libc/wasi/LICENSE` and the files it names | `duet.wasm` |

## What goes with a release

A zip, a DMG or a web folder with DUET in it carries this page and the texts
below. The source of each release is this repository at the release's tag.

- **Every one**: `LICENSE` (the GPL, for DUET and reSID), movy's `LICENSE` (MIT),
  Zig's `LICENSE` (MIT), of the Zig download also `lib/libcxx/LICENSE.TXT` and
  `lib/libc/musl/COPYRIGHT`, and `tools/package/Go-LICENSE.txt`.
- **With `duet` or `duet-gui`**: `examples/webplay/LICENSES/SID-Wizard-WTFPL.txt` (Hermit's
  words, for SID-Maker and the player) and `tools/package/zig64-LICENSE.txt` (MIT).
- **With `duet-gui`**: `src/app/gui/assets/OFL.txt` (the font), and `LICENSE.txt` of
  the SDL package (zlib, and the BSD, MIT and other notices inside SDL).
- **For Windows**: of the Zig download `lib/libc/mingw/COPYING` as well, and the
  heads of `lib/libc/mingw/gdtoa/gdtoaimp.h` and `lib/libc/mingw/stdio/strtok_r.c`.
- **For Linux with `duet-gui`**: `LICENSE.txt` of SDL_linux_deps as well.
- **The web player**: `LICENSES/` as `zig build web-dist` makes it (the GPL, the OFL,
  SID-Wizard's text), Zig's `LICENSE`, `lib/libcxx/LICENSE.TXT`,
  `tools/package/Go-LICENSE.txt`, and the licence files of `lib/libc/wasi/`. movy is
  not in it.

`tools/package.sh` puts them beside the programs, for the Mac, Windows and Linux.

miniaudio, stb_truetype, LodePNG and SDL itself ask for nothing beside a binary.
They are named here because we are glad to have them.

## What we only compare with

Impulse Tracker is by Jeffrey Lim, and DUET's Impulse Tracker player is written from
the documents that came with it. OpenMPT (BSD-3-Clause) and Schism
Tracker (GPL-2.0-or-later) play the same files in our tests, so that we can
compare. No code of theirs is in DUET.
