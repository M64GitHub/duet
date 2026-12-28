//! LIBDUET — the engine as a Zig module (block XXI; the authority is
//! internal_docs/DESIGN-LIBDUET.md). This file is the module's ROOT:
//! everything a client touches is reached through it. A file belongs
//! to ONE module, so the tracker — the library's first client, under
//! src/app/ — spells every engine name `@import("duet").…` and the
//! compiler enforces the boundary (XXI.c THE MODULE BOUNDARY).
//!
//! What it is: the formats (read AND write — .it, .swm/.sws/.swt/.swq,
//! .swi, .wav, the .zon container), the two players (IT, SID-Wizard),
//! the three synth families (the rig's reSID chips, DUST, DUSK), the
//! room, the song level, the probe, the bounce. Bytes in, samples out.
//! What it is NOT: the audio device, the terminal, the window, the
//! config, the undo store, the editors — those are src/app/'s.
//! (The writers' one-line path wrappers and the WAV stream writer still
//! open files today; the I/O purge rides the surface letters, XXI.d/e —
//! DESIGN-LIBDUET § 3 "the library does no I/O".)
//!
//! Layout: src/it, src/player, src/sid, src/audio/{dsp,fx,wav,tap},
//! src/project.zig, src/song.zig (XXI.b), src/graph.zig (XXI.a),
//! src/bounce.zig (M18's job), src/version.zig; src/capi.zig is the C
//! ABI (XXI.e; a stub in XXI.c) that `zig build lib` builds into
//! libduet.a / libduet.dylib|.so. The tests: this file's `test` block
//! reaches the three library roots, so the module tests ITSELF.

/// The IT side — the format, the loader (bytes in), the writer (bytes
/// out), the text dump.
pub const it = struct {
    pub const format = @import("it/format.zig");
    pub const loader = @import("it/loader.zig");
    pub const writer = @import("it/writer.zig");
    pub const dump = @import("it/dump.zig");
};

/// The IT transport: `player.Player`, ALL playback state, owned by the
/// render thread (+ `player.tables`, the pitch tables).
pub const player = @import("player/player.zig");

/// The SID side: the chips (`engine`, reSID behind `SidBackend`), the
/// rig, the SID-Wizard formats and their drivers (module, instrument,
/// player, voice, jam, rig lanes, the SW-in-IT hybrid, the SD column's
/// dialect, the export, the two writers, the tables), the two DUET
/// synths — DUST and DUSK, each a pure core + its rack — and the
/// register-level self-test player.
pub const sid = struct {
    pub const dusk = @import("sid/dusk.zig");
    pub const duskrack = @import("sid/duskrack.zig");
    pub const dust = @import("sid/dust.zig");
    pub const dustrack = @import("sid/dustrack.zig");
    pub const engine = @import("sid/engine.zig");
    pub const fm = @import("sid/fm.zig");
    pub const fmlab = @import("sid/fmlab.zig");
    pub const rig = @import("sid/rig.zig");
    pub const sdfx = @import("sid/sdfx.zig");
    pub const swexport = @import("sid/swexport.zig");
    pub const swhybrid = @import("sid/swhybrid.zig");
    pub const swinst = @import("sid/swinst.zig");
    pub const swiwriter = @import("sid/swiwriter.zig");
    pub const swjam = @import("sid/swjam.zig");
    pub const swmod = @import("sid/swmod.zig");
    pub const swplayer = @import("sid/swplayer.zig");
    pub const swrig = @import("sid/swrig.zig");
    pub const swtables = @import("sid/swtables.zig");
    pub const swvoice = @import("sid/swvoice.zig");
    pub const swwriter = @import("sid/swwriter.zig");
    pub const testfiles = @import("sid/testfiles.zig"); // for tests only
    pub const testplayer = @import("sid/testplayer.zig");
};

/// The room (`dsp`: faders, EQs, dynamics, the master chain), the SEND
/// FX and their returns (`fx`), the WAV reader + stream writer (`wav`),
/// the master ring + the scope's probe (`tap`).
pub const audio = struct {
    pub const dsp = @import("audio/dsp.zig");
    pub const fx = @import("audio/fx.zig");
    pub const wav = @import("audio/wav.zig");
    pub const tap = @import("audio/tap.zig");
};

/// The `.zon` container's grammar: `parse` / `serialize`, bytes in,
/// bytes out, a `Diag` for the receipt. The file reads are the host's.
pub const project = @import("project.zig");

/// THE SONG IS ONE (XXI.b): the document with an owner — `Song.open`
/// from bytes through a `Resolver` the host provides, `shadow` for a
/// bounce, the verbs.
pub const song = @import("song.zig");
pub const Song = song.Song;

/// THE GRAPH IS ONE (XXI.a): `Engine`, the one assembly the device
/// callback and the bounce both drive, bound to a `*const Song`.
pub const graph = @import("graph.zig");
pub const Engine = graph.Engine;

/// THE BOUNCE (M18): the stepping offline job over an Engine — the
/// chunk loop, the exact cut, the fade ring, the stats.
pub const bounce = @import("bounce.zig");
pub const Bounce = bounce.Job;

/// THE WAV SHEET (XXXI, s174): an instrument as a multisample — N notes a
/// semitone apart in equal slices of NOTE + TAIL, each the note alone
/// (a fresh Engine per note), through the bounce's own `Sink`.
pub const sheet = @import("sheet.zig");

/// THE GRID SPELLING (XXIII.d): `Cell` — a pattern cell in any of the
/// three dialects — and `spell`/`format`, the ONE place it becomes the
/// characters DUET draws. The tracker's grid and the C ABI's
/// `duet_song_format_cell` read the same spelling.
pub const grid = @import("grid.zig");

/// THE EVENT RING (XXI.d): `Event` — what an Engine tells a host at
/// every dispatch (rows, notes, effects, THE MARKERS), stamped in the
/// output clock; `Marker` — the `.zon`'s sync table's entry.
pub const events = @import("events.zig");
pub const Event = events.Event;
pub const Marker = events.Marker;

/// One constant, three faces (s80) — and the C ABI's `duet_version()`.
pub const version = @import("version.zig");

/// THE COMPILE-TIME SIZES (XXIX.B5): the span, the tap feed's rings, the
/// event ring and the song-end map's table, as this build of the module
/// has them. The module's `duet_options` import chooses them (DUET's
/// `build.zig` passes `-Dspan_frames=…` and the rest through, and only
/// those); every size not chosen is today's (`options.defaults`).
pub const options = @import("options.zig");

test {
    // THE LIBRARY TESTS ITSELF: the loaders' corpus walk (it/), the SW
    // formats and their drivers (sid/), and the engine's own root
    _ = @import("it/tests.zig");
    _ = @import("sid/tests.zig");
    _ = @import("tests.zig");
    _ = @import("tight_tests.zig"); // TIGHT through the real Engine (XXXV.3b)
    _ = @import("parked_tests.zig"); // ... and a switched-off slot's columns (XXXV.7)
    _ = @import("atomic.zig"); // THE 64-BIT ATOMIC's two pins (XXII.a)
    _ = @import("inplace.zig"); // BIG STRUCTS BUILT IN PLACE: the mechanism's pins (XXIX.B2)
    _ = @import("options.zig"); // THE COMPILE-TIME SIZES: the defaults' pin (XXIX.B5)
    _ = @import("grid.zig"); // THE GRID SPELLING's own pins (XXIII.d)
    _ = @import("sheet.zig"); // THE WAV SHEET's pure pins (XXXI)
    _ = @import("version.zig"); // ... and what `--version` prints (XXXV.5)
}
