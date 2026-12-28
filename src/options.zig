//! The sizes of an Engine's buffers, chosen when the module is built. With the defaults below
//! they take about half a megabyte, too much for a microcontroller.
//!
//!   zig build -Dspan_frames=128                          DUET's own build
//!   b.dependency("duet", .{ .span_frames = 128 })        DUET as a package
//!   duet.addImport("duet_options", sizes.createModule()) a module you put together yourself,
//!                                                        with `const sizes = b.addOptions();`
//!
//! A name that is not a size here is an error, except as an argument of `b.dependency`: Zig
//! 0.15.2 only prints a line about it and builds with the default. So check what you asked for:
//! `comptime std.debug.assert(duet.options.span_frames == 128);`
//!
//! Do they change the sound? The span may: `Engine.render` cuts a longer buffer into pieces of
//! two spans, and a few songs come out slightly different when they are cut elsewhere (see
//! `Engine.render`). With a span of N, at most 4096, and never more than N frames a call, nothing
//! is cut: the samples are the default build's for the same calls. The two rings change nothing.
//! The song-end table can end a song early when it is too small.

const std = @import("std");
const given = @import("duet_options");

/// What each size is when the build names none.
pub const defaults = struct {
    /// Frames that one stage renders at a time: the length of the players', the chips' and the
    /// synths' buffers. The send effects' buses are twice as long.
    pub const span_frames: usize = 4096;
    /// Stereo frames in each of the two rings that keep the last of the sound for whoever draws
    /// it: 170 ms at 48 kHz. A power of two. The programs read up to 4096 of them at once and
    /// do not build with less.
    pub const tap_ring_frames: usize = 8192;
    /// Events the event ring holds before it drops new ones and counts them. A power of two.
    pub const event_ring_cap: usize = 4096;
    /// Entries in the table that finds the end of a song with pattern loops (`SBx`): one for
    /// each new state of such a loop. When it is full, the song ends there. Of 185 songs the
    /// hungriest needs 2560. A power of two.
    pub const song_end_table_len: usize = 1 << 14;
};

pub const span_frames: usize = pick("span_frames");
pub const tap_ring_frames: usize = pick("tap_ring_frames");
pub const event_ring_cap: usize = pick("event_ring_cap");
pub const song_end_table_len: usize = pick("song_end_table_len");

fn pick(comptime name: []const u8) usize {
    return if (@hasDecl(given, name)) @field(given, name) else @field(defaults, name);
}

/// Did the build choose any size?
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
    // head and tail are u32 counters that wrap: `head - tail` has to be able to reach the capacity
    if (event_ring_cap > 1 << 31) @compileError("duet_options.event_ring_cap is past 2^31: the ring's u32 counters could not tell it full");
}

fn pow2(comptime name: []const u8, comptime v: usize, comptime why: []const u8) void {
    if (v == 0 or v & (v - 1) != 0) @compileError(std.fmt.comptimePrint(
        "duet_options.{s} is {d}: it must be a power of two ({s})",
        .{ name, v, why },
    ));
}

test "the sizes: a build that names none gets today's" {
    // the tests run with chosen sizes as well: `zig build test -Dspan_frames=128`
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
