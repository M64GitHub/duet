//! The DUET engine as a Zig module. Everything a program needs to play DUET's songs is
//! reached from here:
//!
//!   const song = try duet.Song.open(gpa, bytes, .it, null, null);
//!   const engine = try duet.Engine.create(gpa, song, .{}, .{ .sample_rate = 48000 });
//!   engine.play();
//!   engine.render(buffer); // interleaved stereo, f32
//!
//! A `Song` is the document: patterns, instruments, mixer settings. An `Engine` plays one:
//! the players, the SID chips, the synths and the mixer. Bytes go in, samples come out.
//! The module opens no file and no sound device, starts no thread and prints nothing.
//!
//! It reads and writes Impulse Tracker's .it, SID-Wizard's .swm, .sws, .swt, .swq and .swi,
//! and DUET's own projects (.zon). examples/zigplay.zig is a whole player in one file.
//! The same engine for C: src/capi.zig, with include/duet.h.

/// Impulse Tracker modules: the format, reading, writing, and a dump as text.
pub const it = struct {
    pub const format = @import("it/format.zig");
    pub const loader = @import("it/loader.zig");
    pub const writer = @import("it/writer.zig");
    pub const dump = @import("it/dump.zig");
};

/// `player.Player` plays an IT module and holds everything that changes while it does.
/// The render thread owns it.
pub const player = @import("player/player.zig");

/// Everything around the SID: the chip itself (`engine`, over reSID), which chips and synths
/// a song has (`rig`), SID-Wizard's modules and instruments (`sw...`), and DUET's two synths,
/// DUST (on SID chips) and DUSK (wavetables).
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

/// The mixer: channel strips and master (`dsp`), the send effects (`fx`), WAV as bytes
/// (`wav`), and the finished sound for whoever wants to draw it (`tap`).
pub const audio = struct {
    pub const dsp = @import("audio/dsp.zig");
    pub const fx = @import("audio/fx.zig");
    pub const wav = @import("audio/wav.zig");
    pub const tap = @import("audio/tap.zig");
};

/// DUET's project file, a .zon: `parse` and `serialize`, from bytes and to bytes. `Diag` has
/// the reason when one is refused.
pub const project = @import("project.zig");

/// The document. `Song.open` makes one from a file's bytes.
pub const song = @import("song.zig");
pub const Song = song.Song;

/// The engine, bound to one `Song`. The programs, the export and the examples all play
/// through this one.
pub const graph = @import("graph.zig");
pub const Engine = graph.Engine;

/// A song rendered to its end, step by step: what an export is made with.
pub const bounce = @import("bounce.zig");
pub const Bounce = bounce.Job;

/// An instrument as one WAV of many notes, a semitone apart and all equally long, to be cut
/// up by a sampler.
pub const sheet = @import("sheet.zig");

/// A pattern's cell as the text that DUET draws, for all three kinds of column.
pub const grid = @import("grid.zig");

/// What an `Engine` tells while it plays: rows, notes, effects and the song's own markers,
/// each with the frame it sounds at.
pub const events = @import("events.zig");
pub const Event = events.Event;
pub const Marker = events.Marker;

/// The version, `duet.version.STRING`.
pub const version = @import("version.zig");

/// The buffer sizes this module was built with. A small machine can choose smaller ones.
pub const options = @import("options.zig");

test {
    _ = @import("it/tests.zig");
    _ = @import("sid/tests.zig");
    _ = @import("tests.zig");
    _ = @import("tight_tests.zig"); // SID notes that start exactly on their row
    _ = @import("parked_tests.zig"); // columns whose synth is switched off
    _ = @import("atomic.zig");
    _ = @import("inplace.zig");
    _ = @import("options.zig");
    _ = @import("grid.zig");
    _ = @import("sheet.zig");
    _ = @import("version.zig");
}
