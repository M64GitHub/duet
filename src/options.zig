//! THE COMPILE-TIME SIZES (XXIX.B5; the finding is
//! `../duet-pocket/docs/engine.md` § 9). Four kinds of buffer inside every
//! Engine are sized for a desktop host: the tap feed's two rings, the event
//! ring, the song-end map's key table, and the span buffers (the player's
//! two scratch buffers, the chips', the synth racks', the FX bus). In an IT
//! song's Engine they are about half a megabyte, and DUET POCKET's heap is
//! 508 KB. So a PROGRAM may choose their sizes at compile time, and every
//! program that does not gets the sizes below, which are the ones DUET
//! always had.
//!
//! THE ROAD: the `duet` module imports a module named `duet_options`, and
//! this file reads it. Whoever builds the module supplies that import.
//! DUET's own `build.zig` gives every instance it builds (the app, the
//! tests, the C ABI, the web player, the examples, and a `b.dependency`
//! consumer's) a module that carries only the sizes `-D` named: by default
//! none, so the defaults stand. A consumer of the package passes them as
//! dependency args (`b.dependency("duet", .{ .span_frames = 128 })`); a
//! program that builds the module from the source tree itself (DUET POCKET's
//! firmware does) adds the import with its own `b.addOptions()`. A module
//! import, not a declaration in the root file (`std.options`'s idiom),
//! because in a `zig build test` the root is the test runner, so a test
//! build could never see the program's sizes (GOTCHAS § Zig 0.15).
//!
//! Each knob is a `usize` declaration of that name. A declaration this file
//! does not know is a compile error, so on the BY-PATH road (a program that
//! hands the module its own `duet_options`) a misspelled size is refused
//! instead of silently left at its default, and on DUET's own build a
//! misspelled `-D` is refused by `zig build` itself. NOT on the
//! `b.dependency` road: there a misspelled dependency arg never reaches this
//! file (the build passes only the names it declares), and Zig 0.15.2 only
//! PRINTS `invalid option: -D…` with a stack trace for a sub-builder, exits
//! 0 and builds at the default (GOTCHAS § Zig 0.15). A consumer pins what
//! it asked for in its own code — `comptime std.debug.assert(
//! duet.options.span_frames == 128)` — as DUET POCKET's `probe-host` does
//! for all four of its sizes.
//!
//! THE SPAN AND THE HOST'S BLOCK. Each stage works in spans of at most
//! `span_frames` (its buffers' size), and `Engine.render` cuts a host
//! block longer than twice that into pieces of `fx.FX_SPAN` (twice the
//! span: the default build's 8,192, the slice it always had). So an Engine
//! built at a span N NO LARGER THAN THE DEFAULT'S 4,096 and called with at
//! most N frames at a time slices nothing, and neither does the default
//! Engine with the same calls: the two render byte for byte the same
//! (DUET POCKET's road: 128 and 128). Called with longer blocks, it slices
//! where the default would not; and a span ABOVE 4,096 called with N
//! frames is not sliced where the default is (its player at 4,096, its
//! Engine at 8,192). Either way THE CHUNK LAW decides whether that is
//! heard: graph.zig pins it, and it is not exact on every real song
//! (GOTCHAS § Our own architecture). The three capacities change no
//! sample, as long as the song fits them: the rings only feed readers, and the map
//! ends a song where its table FILLS (`player.VisitedMap.insert`), so a
//! table must stay above what the song's pattern loops need (measured: at
//! most 2,560 entries over 185 real songs,
//! `../duet-pocket/tools/memory/engine-sizes.zig`).

const std = @import("std");
const given = @import("duet_options");

/// Today's sizes. `pub` so a host, a test or a doc can read what the
/// library was built with beside what it would be by default.
pub const defaults = struct {
    /// Frames per render span (`dsp.SPAN_FRAMES`): every buffer that
    /// holds one stage's span is this many frames — the player's
    /// `sum_buf` and `eq_scratch`, the SID engine's `tmp`/`ftmp`/`stmp`,
    /// DUST's and DUSK's span buffers — and twice it is `fx.FX_SPAN`: the
    /// FX rack's four buses and its ducker scratch, the C ABI's s16
    /// scratch, and the slice `Engine.render` cuts a longer host block
    /// into. `--render` renders 4,096-frame chunks (`bounce.CHUNK`), so at
    /// the default span a render is never sliced by the Engine. A
    /// small-span build's `--render` IS sliced (at its `FX_SPAN`), and
    /// where THE CHUNK LAW is not exact its bytes are NOT the default
    /// build's — at span 128 `1_channel_moog` differs from frame 44,946 —
    /// so a small-span `--render` is never an oracle.
    pub const span_frames: usize = 4096;
    /// Stereo frames in EACH of the tap feed's two rings (`tap.RING_FRAMES`:
    /// the master ring the visualizer and the meters read, and the scope's
    /// probe). ~170 ms at 48 kHz: a scope sweep plus an FFT window. A power
    /// of two (the ring index is masked). The APP reads windows of up to
    /// 4,096 frames (the scope's) and refuses to build under them
    /// (src/app/main.zig); the library itself takes any size.
    pub const tap_ring_frames: usize = 8192;
    /// Events the event ring holds (`events.CAP`) before it drops the
    /// newest and counts them. A power of two (the u32 counters wrap).
    pub const event_ring_cap: usize = 4096;
    /// Entries in the song-end map's key table (`player.VisitedMap`): one
    /// per (order, row, loop-count state) arrival inside an `SBx` loop. A
    /// table that fills ENDS the song there, so this bounds the pattern-loop
    /// complexity a `.once` render plays to its true end. A power of two
    /// (open addressing, masked).
    pub const song_end_table_len: usize = 1 << 14;
};

pub const span_frames: usize = pick("span_frames");
pub const tap_ring_frames: usize = pick("tap_ring_frames");
pub const event_ring_cap: usize = pick("event_ring_cap");
pub const song_end_table_len: usize = pick("song_end_table_len");

fn pick(comptime name: []const u8) usize {
    return if (@hasDecl(given, name)) @field(given, name) else @field(defaults, name);
}

/// Did the build override anything? (A host can say which sizes it runs.)
pub const overridden: bool = @typeInfo(given).@"struct".decls.len != 0;

comptime {
    for (@typeInfo(given).@"struct".decls) |d| {
        if (!@hasDecl(defaults, d.name)) @compileError("duet_options." ++ d.name ++
            " is not a size the library has: span_frames, tap_ring_frames, event_ring_cap, song_end_table_len (src/options.zig)");
    }
    if (span_frames == 0) @compileError("duet_options.span_frames is 0: a span holds at least one frame");
    pow2("tap_ring_frames", tap_ring_frames, "the ring index is masked");
    pow2("event_ring_cap", event_ring_cap, "the ring's u32 counters wrap, and the slot is the counter modulo the capacity");
    pow2("song_end_table_len", song_end_table_len, "the table is probed with a mask");
    // the ring's head and tail are u32 counters that wrap: `head - tail`
    // must be able to reach the capacity to see the ring full
    if (event_ring_cap > 1 << 31) @compileError("duet_options.event_ring_cap is past 2^31: the ring's u32 counters could not tell it full");
}

fn pow2(comptime name: []const u8, comptime v: usize, comptime why: []const u8) void {
    if (v == 0 or v & (v - 1) != 0) @compileError(std.fmt.comptimePrint(
        "duet_options.{s} is {d}: it must be a power of two ({s})",
        .{ name, v, why },
    ));
}

test "the sizes: a build that names none gets today's" {
    // `zig build test` builds the module with no -D size, so this is the
    // default build's own pin; a build with sizes (`zig build test
    // -Dspan_frames=128`) says so and checks they are what it asked for
    if (!overridden) {
        try std.testing.expectEqual(@as(usize, 4096), span_frames);
        try std.testing.expectEqual(@as(usize, 8192), tap_ring_frames);
        try std.testing.expectEqual(@as(usize, 4096), event_ring_cap);
        try std.testing.expectEqual(@as(usize, 16384), song_end_table_len);
    }
    inline for (.{ "span_frames", "tap_ring_frames", "event_ring_cap", "song_end_table_len" }) |name| {
        const want: usize = if (@hasDecl(given, name)) @field(given, name) else @field(defaults, name);
        try std.testing.expectEqual(want, @field(@This(), name));
    }
}
