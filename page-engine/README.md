# The engine of the product page

`duet.wasm` on https://duet.m64.io is DUET's own engine, compiled for the browser from the tag **`v0.10.0`** plus
the one patch in this folder. It is here so that everybody can read and build exactly what the page runs.

`page-engine.patch` adds calls that the page needs and this version of the library does not have: the mixer's knobs, the
WAV sheet, what DUST and DUSK are doing and their macros, and where the envelopes and the SID voices stand. It changes `include/duet.h`, `src/capi.zig` and
`src/wasm.zig`, and adds `src/pageeye.zig`, `src/pagesheet.zig` and `src/pagesynth.zig`. It belongs to that tag and is
not meant for newer versions.

Build it from a clone of this repository, with Zig 0.15.2:

    page-engine/build.sh my-engine      # a new folder: duet.wasm, duet-web.js, duet-worklet.js

or by hand:

    git worktree add ../duet-page-engine v0.10.0
    cd ../duet-page-engine
    git apply ../duet/page-engine/page-engine.patch
    zig build wasm                      # zig-out/web/duet.wasm

The patch is part of DUET and has its licence: GPL-2.0-or-later (`LICENSE`).
