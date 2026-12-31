![License](https://img.shields.io/badge/License-GPL--2.0--or--later-d678ff?style=flat)
![Version](https://img.shields.io/badge/Version-1.0.0--beta.3.1-d678ff?style=flat)
![Zig](https://img.shields.io/badge/Zig-0.15.2-orange?style=flat)

# DUET

DUET is a music tracker, and two trackers in one: open an `.it` and it is an
Impulse Tracker, open an `.swm` and it is a SID-Wizard. Both play together on
one grid and one clock, with two synths of its own, DUST and DUSK, and a mixer.

- **See and hear it**: <https://duet.m64.io>
- **Documentation**: <https://docs.duet.m64.io>
- **Downloads**: <https://github.com/M64GitHub/duet/releases>
- **What changed**: [CHANGELOG.md](CHANGELOG.md)
- **How exactly DUET plays and saves both formats**, measured: [COMPATIBILITY.md](COMPATIBILITY.md)

`duet` runs in a terminal, `duet-gui` is the same program in a window of its
own. On Windows there is only the window.

**Tried so far:** macOS 26 on an Apple chip, Windows 11, and Ubuntu 24.04. The
packages are built for macOS 13 and later, Apple and Intel.

## Build

You need [Zig](https://ziglang.org/download/) 0.15.2, and a network connection for
the first build: it downloads movy and SDL3.

```sh
git clone https://github.com/M64GitHub/duet
cd duet
zig build -Doptimize=ReleaseFast
zig-out/bin/duet gallery/songs/trance/clockwork-lullaby.zon    # F5 plays, ? shows the keys
zig-out/bin/duet-gui                         # the window
```

**On a Mac with Apple's macOS 26 SDK** this stops with `undefined symbol:
_abort` and many more: Zig 0.15.2 cannot link against that SDK. Apple's Command
Line Tools install the macOS 15 SDK beside it, and this makes Zig take that one.
Put the same in front of every `zig build`:

```sh
PATH="$PWD/tools/zig-sdk:$PATH" zig build -Doptimize=ReleaseFast
```

## What DUET uses

Three older projects of m64 are at work in here, and each is there for others as well:

- [movy](https://github.com/M64GitHub/movy), a graphics engine for the terminal: it draws DUET.
- [zig64](https://github.com/M64GitHub/zig64), a C64's processor in Zig: Hermit's SID-Maker runs
  on it when you export a `.sid`.
- [zigreSID](https://github.com/M64GitHub/zigreSID), the SID in Zig: the files of reSID in DUET
  were taken from it.

## Contribute

Contributions are welcome: issues, ideas and pull requests.

- `zig build test` passes, and what you fix or add has a test.
- Nothing in it is copied from Schism Tracker or OpenMPT. DUET is compared with
  both, its code is its own.
- What you contribute is under DUET's licence, GPL-2.0-or-later.

## Licence and thanks

DUET is free software under the GNU General Public License, version 2 or later:
[LICENSE](LICENSE). What is not ours, and under which licence, is in
[THIRD-PARTY.md](THIRD-PARTY.md). The songs in `gallery/` have licences of their
own, listed in [gallery/MANIFEST.md](gallery/MANIFEST.md).

Thanks to Jeffrey Lim for Impulse Tracker and to Hermit (Mihály Horváth) for
SID-Wizard: DUET builds on both. To Johan Kotlinski for LSDj: the way you change a
value in DUET comes from there. To Dag Lem for reSID, the SID chip in here. To the
people of OpenMPT and Schism Tracker: their players are what we measure ours
against. And to the musicians whose songs are in `gallery/`.
