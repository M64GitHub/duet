# The programs of the product page

https://duet.m64.io runs two small WebAssembly programs, both made from DUET itself at the tag **`v1.0.0-beta.3.1`**. They are
here so that everybody can read and build exactly what the page runs. A third one is built along with them, and is not on the
page today.

- **`duet.wasm`** is DUET's engine for the browser with `page-engine.patch`. The patch adds calls that the page needs and the
  library does not have: the mixer's knobs, the WAV sheet, what DUST and DUSK are doing and their macros, and where the
  envelopes and the SID voices stand. It changes `include/duet.h`, `src/capi.zig` and `src/wasm.zig`, and adds
  `src/pageeye.zig`, `src/pagesheet.zig` and `src/pagesynth.zig`. It belongs to that tag.
- **`viz.wasm`** is the visualizer, from `viz.zig`.
- **`xlat.wasm`**, the third, is the paste that translates effects from one kind of column to another, from `xlat.zig`.

Build all three from a clone of this repository, with Zig 0.15.2:

    page-engine/build.sh my-engine      # a new folder

They are part of DUET and have its licence: GPL-2.0-or-later (`LICENSE`).
