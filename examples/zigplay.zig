//! zigplay — libduet as a ZIG MODULE in one file (DESIGN-LIBDUET § 5.1):
//! `@import("duet")`, `Song.open` from bytes (a `.zon`'s song files
//! through a resolver), an `Engine` at the device's rate, `render` from
//! miniaudio's callback (the app's four-function shim), the host thread
//! reading `position()` and draining the event ring.
//!
//!   zigplay song.it              play it; the position and every marker
//!   zigplay -o out.wav song.zon  bounce it instead — `duet --render`'s
//!                                4096-frame chunks, so the file compares
//!                                byte for byte (tools/capi-ab.sh)
//!   -r RATE (48000) · -s SECONDS the cap (600) · -l N the loop law
//!   (-1 forever, 0 once, n passes)

const std = @import("std");
const duet = @import("duet");
const ma = @cImport(@cInclude("ma_shim.h"));

const CHUNK = 4096;

var engine: *duet.Engine = undefined;

/// miniaudio's realtime thread: the one render call. Lock-free,
/// allocation-free — the callback law.
export fn sm_audio_callback(out: [*]f32, frame_count: u32, channels: u32) void {
    const n: usize = frame_count * channels;
    if (channels != 2 or engine.ended()) {
        @memset(out[0..n], 0);
        return;
    }
    engine.render(out[0..n]);
}

/// THE RESOLVER: the container's spelling joined to the project's
/// directory, read, kept until `open` returns.
const FsResolver = struct {
    gpa: std.mem.Allocator,
    dir: []const u8,
    bufs: [8][]u8 = undefined,
    n: usize = 0,

    fn fetch(ctx: *anyopaque, name: []const u8) ?[]const u8 {
        const self: *FsResolver = @ptrCast(@alignCast(ctx));
        if (self.n >= self.bufs.len) return null;
        var pbuf: [4096]u8 = undefined;
        const path = if (std.fs.path.isAbsolute(name)) name else std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ self.dir, name }) catch return null;
        const bytes = std.fs.cwd().readFileAlloc(self.gpa, path, 256 << 20) catch {
            std.debug.print("zigplay: cannot read {s}\n", .{path});
            return null;
        };
        self.bufs[self.n] = bytes;
        self.n += 1;
        return bytes;
    }

    fn deinit(self: *FsResolver) void {
        for (self.bufs[0..self.n]) |b| self.gpa.free(b);
    }
};

/// The bounce's law, as `--render` spells it: check ENDED before each
/// chunk, render a whole one, write min(CHUNK, cap - total), PCM16 by
/// `wav.pcm16` (the one conversion), the 44-byte header patched last.
fn bounce(gpa: std.mem.Allocator, path: []const u8, rate: u32, cap: u64) !void {
    _ = gpa;
    const wav = duet.audio.wav;
    const file = try std.fs.cwd().createFile(path, .{});
    defer file.close();
    try file.writeAll(&wav.header(rate, .pcm16, 2, 0));
    var fbuf: [CHUNK * 2]f32 = undefined;
    var sbuf: [CHUNK * 2]i16 = undefined;
    var total: u64 = 0;
    while (total < cap and !engine.ended()) {
        engine.render(&fbuf);
        const take: usize = @intCast(@min(@as(u64, CHUNK), cap - total));
        for (fbuf[0 .. take * 2], 0..) |v, i| sbuf[i] = wav.pcm16(v);
        try file.writeAll(std.mem.sliceAsBytes(sbuf[0 .. take * 2]));
        total += take;
    }
    try file.seekTo(0);
    try file.writeAll(&wav.header(rate, .pcm16, 2, @intCast(total * 4)));
    std.debug.print("{s}: {d} frames ({d:.2} s)\n", .{ path, total, @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(rate)) });
}

fn play(rate: u32) !void {
    if (ma.sm_audio_start(rate, 2) != 0) return error.NoAudioDevice;
    defer ma.sm_audio_stop();
    while (true) {
        std.Thread.sleep(50 * std.time.ns_per_ms);
        // the host thread: the ring drained (a demo syncs on the rows'
        // frames, a game on the markers), the position word read
        while (engine.events.pop()) |ev| {
            if (ev.kind == .marker)
                std.debug.print("\nmarker {d} at frame {d} (order {X:0>2} pattern {X:0>2} row {X:0>2} ch {d})\n", .{
                    @as(u16, ev.a) | @as(u16, ev.b) << 8, ev.frame, ev.order, ev.pattern, ev.row, ev.channel,
                });
        }
        const pos = engine.position();
        std.debug.print("\r  order {X:0>2}  pattern {X:0>2}  row {X:0>2}  {d:6.1} s  (speed {d} tempo {d})   ", .{
            pos.order, pos.pattern, pos.row, @as(f64, @floatFromInt(pos.frames)) / @as(f64, @floatFromInt(rate)), pos.speed, pos.tempo,
        });
        if (pos.ended) break;
    }
    std.debug.print("\n", .{});
}

fn usage() u8 {
    std.debug.print("usage: zigplay [-o out.wav] [-r rate] [-s seconds] [-l loops] song.(it|swm|sws|swt|swq|zon)\n", .{});
    return 2;
}

pub fn main() !u8 {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();
    const args = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, args);

    var out: ?[]const u8 = null;
    var song_path: ?[]const u8 = null;
    var rate: u32 = 48000;
    var seconds: f64 = 600;
    var loop: duet.graph.Loop = .once;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const next = if (i + 1 < args.len) args[i + 1] else null;
        if (std.mem.eql(u8, a, "-o") and next != null) {
            out = next;
            i += 1;
        } else if (std.mem.eql(u8, a, "-r") and next != null) {
            rate = try std.fmt.parseInt(u32, next.?, 10);
            i += 1;
        } else if (std.mem.eql(u8, a, "-s") and next != null) {
            seconds = try std.fmt.parseFloat(f64, next.?);
            i += 1;
        } else if (std.mem.eql(u8, a, "-l") and next != null) {
            const n = try std.fmt.parseInt(i32, next.?, 10);
            loop = if (n < 0) .forever else if (n == 0) .once else .{ .times = @intCast(@min(n, 0xFFFF)) };
            i += 1;
        } else if (a.len > 0 and a[0] == '-') {
            return usage();
        } else song_path = a;
    }
    const path = song_path orelse return usage();
    if (rate == 0) return usage();

    // bytes in — the library opens no file
    const bytes = std.fs.cwd().readFileAlloc(gpa, path, 256 << 20) catch {
        std.debug.print("zigplay: cannot read {s}\n", .{path});
        return 1;
    };
    defer gpa.free(bytes);
    const kind = duet.song.kindOf(path) orelse {
        std.debug.print("zigplay: no loader for {s} (.it, .swm/.sws/.swt/.swq, .zon)\n", .{path});
        return 1;
    };
    var res = FsResolver{ .gpa = gpa, .dir = std.fs.path.dirname(path) orelse "." };
    defer res.deinit();
    var diag: duet.project.Diag = .{};
    const song = duet.Song.open(gpa, bytes, kind, .{ .ctx = &res, .fetch = FsResolver.fetch }, &diag) catch |err| {
        std.debug.print("zigplay: {s}: {s}\n", .{ path, if (diag.note().len > 0) diag.note() else @errorName(err) });
        return 1;
    };
    defer song.destroy();

    // the graph: no keyboard (a player builds nothing the song does not name)
    engine = try duet.Engine.create(gpa, song, .{ .sid_mute = song.sid_mute }, .{ .sample_rate = rate, .loop = loop, .jam = false });
    defer engine.destroy();
    std.debug.print("{s}  ({s})\n  libduet {s}  ·  {d} orders  {d} patterns  {d} chips  {d} marker(s)\n", .{
        if (song.name.len > 0) song.name else if (song.module) |m| m.name else "",
        song.author(),
        duet.version.STRING,
        if (song.module) |m| m.orders.len else 0,
        if (song.module) |m| m.patternCount() else 0,
        song.rig.activeCount(),
        song.markerSlice().len,
    });
    const cap: u64 = @intFromFloat(@max(0.0, seconds) * @as(f64, @floatFromInt(rate)));
    if (out == null) {
        const len = try engine.duration(cap);
        std.debug.print("  length {d:.2} s (cap {d:.0} s)\n", .{ @as(f64, @floatFromInt(len)) / @as(f64, @floatFromInt(rate)), seconds });
    }

    engine.play();
    if (out) |o| try bounce(gpa, o, rate, cap) else try play(rate);
    return 0;
}
