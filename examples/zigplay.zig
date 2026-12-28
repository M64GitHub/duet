//! zigplay: a player for DUET's songs in one file, over the Zig module `duet`.
//!
//!   zigplay song.it              plays it, with the position and the markers as they come
//!   zigplay -o out.wav song.zon  writes a 16-bit WAV instead, the same bytes as `duet --render`
//!
//!   -r RATE      sample rate (48000)
//!   -s SECONDS   the longest a WAV gets (600)
//!   -l N         -1 = play forever, 0 = once (the default), n = n times more
//!   -i           print the length first. That renders the whole song once: seconds in a fast
//!                build, minutes in a Debug one. Most SID-Wizard modules never end, and then
//!                it goes on up to -s
//!
//! The library opens no file and no sound device. Here `FsResolver` reads the files a project
//! names, and miniaudio plays, behind the few functions of src/app/ma_shim.c. The sound card's
//! thread renders; the main thread prints and takes the events.
//!
//! The last number on the status line is how long rendering takes, compared with the time it
//! has to be heard. Over 100% there are gaps, or nothing is heard at all: build with
//! -Doptimize=ReleaseFast.

const std = @import("std");
const duet = @import("duet");
const ma = @cImport(@cInclude("ma_shim.h"));

const CHUNK = 4096;

var engine: *duet.Engine = undefined;

/// For the status line: the time spent rendering, and the frames it made. The sound card's
/// thread adds, the main thread reads.
var render_ns = std.atomic.Value(u64).init(0);
var render_frames = std.atomic.Value(u64).init(0);

/// The sound card's thread. No lock, no allocation, no file in here.
export fn sm_audio_callback(out: [*]f32, frame_count: u32, channels: u32) void {
    const n: usize = frame_count * channels;
    if (channels != 2 or engine.ended()) {
        @memset(out[0..n], 0);
        return;
    }
    const t0 = std.time.Instant.now() catch null;
    engine.render(out[0..n]);
    if (t0) |t| if (std.time.Instant.now()) |t1| {
        _ = render_ns.fetchAdd(t1.since(t), .monotonic);
        _ = render_frames.fetchAdd(frame_count, .monotonic);
    } else |_| {};
}

/// The files a project names, from its own folder. They are kept until `open` has returned.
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

/// The WAV: whole chunks as `duet --render` makes them, cut at `cap`. The header is written
/// again at the end, when the length is known.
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
    var warned = false;
    while (true) {
        std.Thread.sleep(50 * std.time.ns_per_ms);
        // a demo would move with the rows, a game with the markers
        while (engine.events.pop()) |ev| {
            if (ev.kind == .marker)
                std.debug.print("\nmarker {d} at frame {d} (order {X:0>2} pattern {X:0>2} row {X:0>2} ch {d})\n", .{
                    @as(u16, ev.a) | @as(u16, ev.b) << 8, ev.frame, ev.order, ev.pattern, ev.row, ev.channel,
                });
        }
        const pos = engine.position();
        // time spent rendering against time heard, since the start
        const ns = render_ns.load(.monotonic);
        const fr = render_frames.load(.monotonic);
        const frate: f64 = @floatFromInt(rate);
        const load: f64 = if (fr > 0) (@as(f64, @floatFromInt(ns)) / 1e9) / (@as(f64, @floatFromInt(fr)) / frate) else 0;
        std.debug.print("\r  order {X:0>2}  pattern {X:0>2}  row {X:0>2}  {d:6.1} s  (speed {d} tempo {d})  render {d:3.0}% of real time   ", .{
            pos.order, pos.pattern, pos.row, @as(f64, @floatFromInt(pos.frames)) / frate, pos.speed, pos.tempo, load * 100,
        });
        if (load > 1.0 and fr > rate and !warned) { // after a second of sound
            warned = true;
            std.debug.print("\nzigplay: rendering this song takes {d:.1}x real time here — the audio device starves and plays\n" ++
                "         silence while the counters keep moving. A Debug build? Build with: zig build -Doptimize=ReleaseFast\n", .{load});
        }
        if (pos.ended) break;
    }
    std.debug.print("\n", .{});
}

/// What a player shows. A project's own name comes first, then the module's.
fn titleOf(s: *const duet.Song) []const u8 {
    if (s.name.len > 0) return s.name;
    if (s.module) |m| if (m.name.len > 0) return m.name;
    if (s.sw_module) |sm| return std.mem.trim(u8, duet.sid.swmod.infoTitle(&sm.header), " ");
    return "";
}
fn authorOf(s: *const duet.Song) []const u8 {
    const a = s.author();
    if (a.len > 0) return a;
    if (s.sw_module) |sm| return std.mem.trim(u8, duet.sid.swmod.infoAuthor(&sm.header), " ");
    return "";
}
fn numChannels(s: *const duet.Song) usize {
    if (s.module) |m| return m.usedChannels();
    if (s.sw_module) |sm| return sm.tracks();
    return 0;
}
fn numOrders(s: *const duet.Song) usize {
    if (s.module) |m| return m.orders.len;
    if (s.sw_module) |sm| {
        const seq = @as(usize, s.subtune) * sm.tracks();
        if (seq < sm.sequences.len) return sm.sequences[seq].len;
    }
    return 0;
}
fn numPatterns(s: *const duet.Song) usize {
    if (s.module) |m| return m.patternCount();
    if (s.sw_module) |sm| return sm.patternCount();
    return 0;
}

fn usage() u8 {
    std.debug.print("usage: zigplay [-o out.wav] [-r rate] [-s seconds] [-l loops] [-i] song.(it|swm|sws|swt|swq|zon)\n", .{});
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
    var info = false;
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
        } else if (std.mem.eql(u8, a, "-i")) {
            info = true;
        } else if (a.len > 0 and a[0] == '-') {
            return usage();
        } else song_path = a;
    }
    const path = song_path orelse return usage();
    if (rate == 0) return usage();

    // the library opens no file: bytes go in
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

    // no keyboard: a player builds only what the song needs
    engine = try duet.Engine.create(gpa, song, .{ .sid_mute = song.sid_mute }, .{ .sample_rate = rate, .loop = loop, .jam = false });
    defer engine.destroy();
    std.debug.print("{s}  ({s})\n  libduet {s}  ·  {d} channels  {d} orders  {d} patterns  {d} chips  {d} marker(s)\n", .{
        titleOf(song),              authorOf(song),   duet.version.STRING,
        numChannels(song),          numOrders(song),  numPatterns(song),
        song.rig.activeCount(),     song.markerSlice().len,
    });
    const cap: u64 = @intFromFloat(@max(0.0, seconds) * @as(f64, @floatFromInt(rate)));
    if (info) { // renders the whole song once
        std.debug.print("  measuring the length: a dry render of the whole song first (up to the cap) ...\n", .{});
        const len = try engine.duration(cap);
        std.debug.print("  length {d:.2} s (cap {d:.0} s)\n", .{ @as(f64, @floatFromInt(len)) / @as(f64, @floatFromInt(rate)), seconds });
    }

    engine.play();
    if (out) |o| try bounce(gpa, o, rate, cap) else try play(rate);
    return 0;
}
