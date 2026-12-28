//! THE C ABI (XXI.e; DESIGN-LIBDUET § 5.2) — libduet's face for players,
//! plugins, games and demos: opaque handles, the `duet_` prefix,
//! libopenmpt's verbs where they exist (a plugin author who has done
//! libopenmpt does libduet in an afternoon), and XXI.d's Zig surface
//! wrapped 1:1 — nothing here reasons about sound; every verb is a
//! `Song.*` or `Engine.*` behind a C signature. `include/duet.h` is the
//! header this file honours: the layout pins below, the C example
//! (examples/cplay.c, compiled by every `zig build`) and its own test
//! root (`zig build test` runs this file's tests through the REAL
//! exports) keep the two in step.
//!
//! THE LAWS, for a host (§ 5.5): the library opens no file (bytes in;
//! a `.zon`'s song files arrive through the host's resolver callback),
//! creates no thread and prints nothing. ONE thread calls the render
//! verbs; ONE other thread may call the VALUE verbs beside it (the
//! transport, the loop, mute/solo, the keyboard, position, the event
//! ring — each an atomic the render thread takes at its next span
//! head); the STRUCTURAL verbs (`new`/`free`/`rebuild`, the song-level
//! settings) require that no render is running and none will start
//! until they return.
//!
//! Memory: a C ABI has no allocator parameter, so this file owns one —
//! libc's in a release build (the wasm allocator on that target), a
//! DebugAllocator in Debug so the ABI's own tests run under the tree's
//! leak gate (s129) through the very functions a C host calls.

const std = @import("std");
const builtin = @import("builtin");
const duet = @import("duet");

const song_mod = duet.song;
const graph = duet.graph;
const events = duet.events;
const sidrig = duet.sid.rig;
const swmod = duet.sid.swmod;
const wav = duet.audio.wav;
const FX_SPAN = duet.audio.fx.FX_SPAN;

// ------------------------------------------------------------ memory

var debug_gpa: std.heap.DebugAllocator(.{}) = .init;

fn alloc() std.mem.Allocator {
    if (builtin.mode == .Debug) return debug_gpa.allocator();
    if (builtin.target.cpu.arch.isWasm()) return std.heap.wasm_allocator;
    return std.heap.c_allocator;
}

// ------------------------------------------------------------ handles

/// `duet_song`: the document plus NUL-terminated copies of its labels
/// (the Song's are slices; a C getter hands out a pointer that lives
/// as long as the handle — the labels are read-only through this ABI,
/// so the copies never go stale).
const Song = struct {
    song: *duet.Song,
    title: [:0]u8,
    author: [:0]u8,
    message: [:0]u8,

    fn destroy(self: *Song) void {
        const gpa = alloc();
        gpa.free(self.title);
        gpa.free(self.author);
        gpa.free(self.message);
        self.song.destroy();
        gpa.destroy(self);
    }
};

/// `duet_engine`: the graph plus the s16 road's scratch — ONE FX span
/// (`fx.FX_SPAN`, twice THE SPAN since XXIX.B5), the slice
/// `Engine.render` cuts a longer buffer into anyway. The size
/// is the scratch's, not the bytes': since s135 (THE CHIP CLOCK SLACK)
/// a chip is chunk-exact, so the call pattern is no longer a property
/// of the sound (THE CHUNK LAW, § 11 A4.5 — taken).
const Engine = struct {
    eng: *duet.Engine,
    scratch: [FX_SPAN * 2]f32 = undefined,
};

// ------------------------------------------------------------- errors

/// `duet_error` — the header's enum, mirrored.
pub const Err = enum(c_int) {
    ok = 0,
    out_of_memory = 1,
    invalid_argument = 2,
    unknown_format = 3,
    bad_file = 4,
    missing_file = 5,
    unsupported = 6,
};

/// `duet_open_error`: the code and the library's own words — the
/// version gate's line, the loader's refusal, the sibling the resolver
/// could not provide. Fixed-size so a C host frees nothing.
pub const OpenError = extern struct {
    code: c_int,
    message: [128]u8,
};

fn fail(err: ?*OpenError, code: Err, msg: []const u8) void {
    const e = err orelse return;
    e.code = @intFromEnum(code);
    const n = @min(msg.len, e.message.len - 1);
    @memcpy(e.message[0..n], msg[0..n]);
    e.message[n] = 0;
}

export fn duet_error_string(code: c_int) [*:0]const u8 {
    return switch (code) {
        0 => "ok",
        1 => "out of memory",
        2 => "invalid argument",
        3 => "unknown format (the name must end in .it, .swm, .sws, .swt, .swq or .zon)",
        4 => "the file could not be loaded",
        5 => "a song file the project names could not be provided",
        6 => "unsupported",
        else => "unknown error",
    };
}

export fn duet_version() [*:0]const u8 {
    return duet.version.STRING;
}

// ----------------------------------------------------------- the song

/// `duet_resolver_fn`: the host's road to a `.zon`'s song files, by the
/// spelling the container carries ("song.it", "../x.swm"). Returns the
/// bytes and their length, or NULL; the bytes stay the host's, valid
/// until `duet_song_open` returns.
pub const ResolverFn = *const fn (ud: ?*anyopaque, name: [*:0]const u8, len: *usize) callconv(.c) ?[*]const u8;

const CResolver = struct {
    f: ResolverFn,
    ud: ?*anyopaque,

    fn resolver(self: *CResolver) song_mod.Resolver {
        return .{ .ctx = self, .fetch = fetch };
    }

    fn fetch(ctx: *anyopaque, name: []const u8) ?[]const u8 {
        const self: *CResolver = @ptrCast(@alignCast(ctx));
        var zbuf: [4096]u8 = undefined;
        if (name.len >= zbuf.len) return null;
        @memcpy(zbuf[0..name.len], name);
        zbuf[name.len] = 0;
        var len: usize = 0;
        const p = self.f(self.ud, zbuf[0..name.len :0], &len) orelse return null;
        return p[0..len];
    }
};

// The labels a player shows: the project's, else the module's own —
// an SW module's one 40-character field split at its `AUTHOR:TITLE`
// colon, the halves TRIMMED (the cockpit edits the field padded; a
// getter hands out words).
fn titleOf(s: *const duet.Song) []const u8 {
    if (s.name.len > 0) return s.name;
    if (s.module) |m| if (m.name.len > 0) return m.name;
    if (s.sw_module) |sm| return std.mem.trim(u8, swmod.infoTitle(&sm.header), " ");
    return "";
}

fn authorOf(s: *const duet.Song) []const u8 {
    const a = s.author();
    if (a.len > 0) return a;
    if (s.sw_module) |sm| return std.mem.trim(u8, swmod.infoAuthor(&sm.header), " ");
    return "";
}

fn messageOf(s: *const duet.Song) []const u8 {
    if (s.module) |m| if (m.message.len > 0) return m.message;
    return s.comment;
}

fn makeHandle(song: *duet.Song) !*Song {
    const gpa = alloc();
    const h = try gpa.create(Song);
    errdefer gpa.destroy(h);
    const title = try gpa.dupeZ(u8, titleOf(song));
    errdefer gpa.free(title);
    const author = try gpa.dupeZ(u8, authorOf(song));
    errdefer gpa.free(author);
    const message = try gpa.dupeZ(u8, messageOf(song));
    h.* = .{ .song = song, .title = title, .author = author, .message = message };
    return h;
}

export fn duet_song_open(
    bytes: ?[*]const u8,
    len: usize,
    name: ?[*:0]const u8,
    resolver: ?ResolverFn,
    ud: ?*anyopaque,
    err: ?*OpenError,
) ?*Song {
    fail(err, .ok, "");
    const b = bytes orelse {
        fail(err, .invalid_argument, "bytes is NULL");
        return null;
    };
    const n = name orelse {
        fail(err, .invalid_argument, "name is NULL");
        return null;
    };
    if (len == 0) {
        fail(err, .invalid_argument, "len is 0");
        return null;
    }
    const nm = std.mem.span(n);
    const kind = song_mod.kindOf(nm) orelse {
        fail(err, .unknown_format, "no loader for this name: .it, .swm/.sws/.swt/.swq or .zon");
        return null;
    };
    var cres: CResolver = undefined;
    var res: ?song_mod.Resolver = null;
    if (resolver) |f| {
        cres = .{ .f = f, .ud = ud };
        res = cres.resolver();
    }
    var diag: duet.project.Diag = .{};
    const song = duet.Song.open(alloc(), b[0..len], kind, res, &diag) catch |e| {
        const code: Err = switch (e) {
            error.OutOfMemory => .out_of_memory,
            error.ItRef, error.SwmRef => .missing_file,
            else => .bad_file,
        };
        fail(err, code, if (diag.note().len > 0) diag.note() else @errorName(e));
        return null;
    };
    return makeHandle(song) catch {
        song.destroy();
        fail(err, .out_of_memory, "out of memory");
        return null;
    };
}

export fn duet_song_free(h: ?*Song) void {
    const s = h orelse return;
    s.destroy();
}

/// `duet_song_kind`: 0 = an `.it`, 1 = a SID-Wizard module, 2 = a `.zon`
/// project (whatever it holds).
export fn duet_song_kind(h: ?*const Song) c_int {
    const s = h orelse return -1;
    if (s.song.zon) return 2;
    if (s.song.module != null) return 0;
    return 1;
}

export fn duet_song_title(h: ?*const Song) [*:0]const u8 {
    const s = h orelse return "";
    return s.title.ptr;
}

export fn duet_song_author(h: ?*const Song) [*:0]const u8 {
    const s = h orelse return "";
    return s.author.ptr;
}

export fn duet_song_message(h: ?*const Song) [*:0]const u8 {
    const s = h orelse return "";
    return s.message.ptr;
}

/// Pattern channels: an IT side's USED channels (SD/SYN/DUSK columns
/// included — they are IT columns), an SWM's tracks.
export fn duet_song_num_channels(h: ?*const Song) c_int {
    const s = h orelse return 0;
    if (s.song.module) |m| return @intCast(m.usedChannels());
    if (s.song.sw_module) |sm| return @intCast(sm.tracks());
    return 0;
}

/// The order list's length: the IT side's, or an SWM's track-0 sequence
/// for the selected subtune.
export fn duet_song_num_orders(h: ?*const Song) c_int {
    const s = h orelse return 0;
    if (s.song.module) |m| return @intCast(m.orders.len);
    if (s.song.sw_module) |sm| {
        const seq = @as(usize, s.song.subtune) * sm.tracks();
        if (seq < sm.sequences.len) return @intCast(sm.sequences[seq].len);
    }
    return 0;
}

export fn duet_song_num_patterns(h: ?*const Song) c_int {
    const s = h orelse return 0;
    if (s.song.module) |m| return @intCast(m.patternCount());
    if (s.song.sw_module) |sm| return @intCast(sm.patternCount());
    return 0;
}

export fn duet_song_num_samples(h: ?*const Song) c_int {
    const s = h orelse return 0;
    if (s.song.module) |m| return @intCast(m.sampleCount());
    return 0;
}

/// IT instruments; for an SWM its SID-Wizard instruments.
export fn duet_song_num_instruments(h: ?*const Song) c_int {
    const s = h orelse return 0;
    if (s.song.module) |m| return @intCast(m.instrumentCount());
    if (s.song.sw_module) |sm| return @intCast(sm.instrumentCount());
    return 0;
}

/// SID chips the song's rig arms (0 for a pure IT song).
export fn duet_song_num_chips(h: ?*const Song) c_int {
    const s = h orelse return 0;
    return @intCast(s.song.rig.activeCount());
}

export fn duet_song_num_subtunes(h: ?*const Song) c_int {
    const s = h orelse return 0;
    if (s.song.sw_module) |sm| return @intCast(sm.subtuneCount());
    return 1;
}

export fn duet_song_subtune(h: ?*const Song) c_int {
    const s = h orelse return 0;
    return s.song.subtune;
}

/// STRUCTURAL: before `duet_engine_new`, or followed by
/// `duet_engine_rebuild` on every engine over this song.
export fn duet_song_select_subtune(h: ?*Song, subtune: c_int) c_int {
    const s = h orelse return -1;
    const sm = s.song.sw_module orelse return -1;
    if (subtune < 0 or subtune >= sm.subtuneCount()) return -1;
    s.song.subtune = @intCast(subtune);
    return 0;
}

/// `duet_sid_model`: 0 = 6581, 1 = 8580 — the model the song's chips
/// are born as (a rig may name a model per chip; this reads the default).
export fn duet_song_sid_model(h: ?*const Song) c_int {
    const s = h orelse return -1;
    return @intFromEnum(s.song.sid_model);
}

/// The host's `--sid-model`: EVERY live chip forced to `model`, and the
/// default with it (the CLI's typed flag, DESIGN-LIBDUET § 11 A2). STRUCTURAL.
export fn duet_song_set_sid_model(h: ?*Song, model: c_int) c_int {
    const s = h orelse return -1;
    if (model < 0 or model > 1) return -1;
    const m: duet.sid.engine.Model = @enumFromInt(model);
    song_mod.forceChipModels(&s.song.rig, m);
    s.song.sid_model = m;
    return 0;
}

/// `duet_sid_quality`: 0 = fast, 1 = interpolate, 2 = resample — reSID's
/// sampling, rig-wide (the `.zon`'s knob; the CLI's `--sid-quality`).
export fn duet_song_sid_quality(h: ?*const Song) c_int {
    const s = h orelse return -1;
    return @intFromEnum(s.song.rig.quality);
}

/// STRUCTURAL (s129's ruling: a host treats quality as structural —
/// set it, rebuild between renders; the tracker alone has a live road).
export fn duet_song_set_sid_quality(h: ?*Song, quality: c_int) c_int {
    const s = h orelse return -1;
    if (quality < 0 or quality > 2) return -1;
    s.song.rig.quality = @enumFromInt(quality);
    return 0;
}

export fn duet_song_num_markers(h: ?*const Song) c_int {
    const s = h orelse return 0;
    return @intCast(s.song.markerSlice().len);
}

/// THE MARKERS (§ 5.3): the sync table as the song carries it — a demo
/// reads it up front; the ring fires each entry as `DUET_EVENT_MARKER`
/// at its row's frame.
export fn duet_song_marker(h: ?*const Song, index: c_int, out: ?*events.Marker) c_int {
    const s = h orelse return -1;
    const o = out orelse return -1;
    const table = s.song.markerSlice();
    if (index < 0 or index >= table.len) return -1;
    o.* = table[@intCast(index)];
    return 0;
}

// ---------------------------------------------------- the pattern data
// XXIII.d THE GRID VIEW: four READS of the document — no state, no
// lock, no atomic, nothing on the render road. A host fetches a
// pattern once (the ring says when the pattern changed) and draws it.
// The spelling is the library's (`duet.grid`), so a page's grid and
// the tracker's own read the same characters.

/// `duet_cell` — the header's struct, and the library's `grid.Cell`.
pub const CellOut = duet.grid.Cell;

/// THE PATTERN ADDRESS SPACE. An IT side's patterns are numbered as
/// the file numbers them — 0-based; a SID-Wizard module's live above
/// `DUET_SW_PATTERN` and keep SW's OWN 1-based numbering, which is the
/// number the event ring carries (`duet_event.pattern` on a
/// `DUET_DIALECT_SW` row) and the number its sequences hold. A co-play
/// carries both modules and one number has to say which it means; a
/// pure SWM song uses the same offset, so a host never has to ask what
/// it opened.
pub const SW_PATTERN_BASE: c_int = 256;

/// Which module a pattern number addresses, and its index there.
const PatRef = union(enum) { it: usize, sw: usize };

fn patRef(pattern: c_int) ?PatRef {
    if (pattern < 0) return null;
    if (pattern >= SW_PATTERN_BASE) {
        const n = pattern - SW_PATTERN_BASE;
        if (n < 1) return null; // SW numbers its patterns from 1; 0 is "unused"
        return .{ .sw = @intCast(n - 1) };
    }
    return .{ .it = @intCast(pattern) };
}

/// The dialect a pattern channel wears: an IT column, or the SW-in-IT
/// face where the song's rig put a chip (the same `sdMask` the
/// tracker's grid asks).
fn cellDialect(s: *const Song, channel: usize) duet.grid.Dialect {
    if (channel < 64 and (s.song.rig.sdMask() >> @intCast(channel)) & 1 != 0) return .sd;
    return .it;
}

/// `duet_song_order_pattern`: what the order list plays at `index`.
/// LIST 0 is an `.it`'s order list; a SID-Wizard module's TRACKS are
/// its lists (list 1 = track 0, of the SELECTED subtune), and their
/// pattern numbers come back offset by `DUET_SW_PATTERN`. 254 = a skip
/// (IT's `+++`, and every SW sequence entry that is not a pattern —
/// a transpose, a volume, a tempo, a separator), 255 = the end (IT's
/// `---`, an SW `end` or `jump`), -1 = past the end or no such list.
export fn duet_song_order_pattern(h: ?*const Song, list: c_int, index: c_int) c_int {
    const s = h orelse return -1;
    if (index < 0) return -1;
    const i: usize = @intCast(index);
    if (list == 0) {
        const m = s.song.module orelse return -1;
        if (i >= m.orders.len) return -1;
        return m.orders[i]; // a pattern as the file numbers it, or 254 / 255
    }
    if (list < 1) return -1;
    const sm = s.song.sw_module orelse return -1;
    const track: usize = @intCast(list - 1);
    if (track >= sm.tracks()) return -1;
    const seq_idx = @as(usize, s.song.subtune) * sm.tracks() + track;
    if (seq_idx >= sm.sequences.len) return -1;
    var it = swmod.SeqIter{ .seq = sm.sequences[seq_idx] };
    var n: usize = 0;
    while (it.next()) |step| : (n += 1) {
        if (n != i) continue;
        return switch (step.entry) {
            .pattern => |num| @as(c_int, num) + SW_PATTERN_BASE,
            .end, .jump => 255,
            else => 254,
        };
    }
    return -1;
}

/// `duet_song_pattern_rows`: how many rows a pattern has, -1 for no
/// such pattern. A SID-Wizard pattern is ONE track's phrase, so it has
/// exactly one channel (0).
export fn duet_song_pattern_rows(h: ?*const Song, pattern: c_int) c_int {
    const s = h orelse return -1;
    const ref = patRef(pattern) orelse return -1;
    switch (ref) {
        .it => |idx| {
            const m = s.song.module orelse return -1;
            if (idx >= m.patterns.len) return -1;
            return @intCast(m.patterns[idx].rows);
        },
        .sw => |idx| {
            const sm = s.song.sw_module orelse return -1;
            if (idx >= sm.patterns.len) return -1;
            return @intCast(sm.patterns[idx].len());
        },
    }
}

/// `duet_song_cell`: the cell's bytes, as its dialect stores them —
/// never converted. 0, or -1 for no such pattern, row or channel.
export fn duet_song_cell(
    h: ?*const Song,
    pattern: c_int,
    row: c_int,
    channel: c_int,
    out: ?*CellOut,
) c_int {
    const s = h orelse return -1;
    const o = out orelse return -1;
    const ref = patRef(pattern) orelse return -1;
    if (row < 0 or channel < 0) return -1;
    const r: usize = @intCast(row);
    const ch: usize = @intCast(channel);
    switch (ref) {
        .it => |idx| {
            const m = s.song.module orelse return -1;
            if (idx >= m.patterns.len) return -1;
            const pat = &m.patterns[idx];
            if (r >= pat.rows or ch >= duet.it.format.MAX_CHANNELS) return -1;
            o.* = duet.grid.Cell.fromIt(pat.at(r, ch), cellDialect(s, ch));
            return 0;
        },
        .sw => |idx| {
            const sm = s.song.sw_module orelse return -1;
            if (idx >= sm.patterns.len) return -1;
            const pat = &sm.patterns[idx];
            if (r >= pat.len() or ch != 0) return -1;
            o.* = duet.grid.Cell.fromSw(pat.rowAt(r));
            return 0;
        },
    }
}

/// `duet_song_format_cell`: that cell as the GRID DRAWS IT — UTF-8,
/// the pieces in their places, `·` where a piece is empty. Returns the
/// length written (without the NUL), or -1. `n` must be at least
/// `DUET_CELL_TEXT_MAX`.
export fn duet_song_format_cell(
    h: ?*const Song,
    pattern: c_int,
    row: c_int,
    channel: c_int,
    buf: ?[*]u8,
    n: usize,
) c_int {
    const b = buf orelse return -1;
    if (n == 0) return -1;
    var cell: CellOut = .{};
    if (duet_song_cell(h, pattern, row, channel, &cell) != 0) return -1;
    const text = duet.grid.format(cell, b[0 .. n - 1]) catch return -1;
    b[text.len] = 0;
    return @intCast(text.len);
}

// --------------------------------------------------------- the engine

/// `duet_engine_opts` — NULL means the defaults: once, no keyboard.
pub const Opts = extern struct {
    /// -1 forever, 0 once (the library's default, ruled s129), n = n
    /// extra passes before the song-end verdict counts
    loop: c_int,
    /// 1 = THE KEYBOARD: chip 0 built and kept, the SW jam lane warm —
    /// a game's "instruments as SFX" road for `duet_engine_note_on`'s
    /// SID-Wizard family. 0 = nothing the song does not name.
    jam: c_int,
};

fn loopOf(times: c_int) graph.Loop {
    if (times < 0) return .forever;
    if (times == 0) return .once;
    return .{ .times = @intCast(@min(times, 0xFFFF)) };
}

export fn duet_engine_new(h: ?*Song, sample_rate: u32, opts: ?*const Opts) ?*Engine {
    const s = h orelse return null;
    if (sample_rate == 0) return null;
    const o: Opts = if (opts) |p| p.* else .{ .loop = 0, .jam = 0 };
    const gpa = alloc();
    const eh = gpa.create(Engine) catch return null;
    // the saved per-voice mutes ride every render (the `.zon` room fact
    // `--render` carries; `--bare` is the CLI's own switch, not a host's)
    const eng = graph.Engine.create(gpa, s.song, .{ .sid_mute = s.song.sid_mute }, .{
        .sample_rate = sample_rate,
        .loop = loopOf(o.loop),
        .jam = o.jam != 0,
    }) catch {
        gpa.destroy(eh);
        return null;
    };
    eh.* = .{ .eng = eng };
    return eh;
}

export fn duet_engine_free(h: ?*Engine) void {
    const e = h orelse return;
    e.eng.destroy();
    alloc().destroy(e);
}

/// STRUCTURAL: the graph torn down and built again over the song as it
/// stands now — after `duet_song_select_subtune` / `set_sid_model` /
/// `set_sid_quality`. -1 = the build failed (the engine then plays
/// nothing until a rebuild succeeds).
export fn duet_engine_rebuild(h: ?*Engine) c_int {
    const e = h orelse return -1;
    e.eng.rebuild() catch return -1;
    return 0;
}

export fn duet_engine_sample_rate(h: ?*const Engine) u32 {
    const e = h orelse return 0;
    return e.eng.opts.sample_rate;
}

// ---------------------------------------------------------- the render

/// Interleaved stereo f32 at the engine's rate, ANY length. Returns the
/// frames written — `frames`, or 0 once the song has ENDED (the `.once`
/// / `.times` verdict, an SWM whose tracks all halted). A stopped or
/// paused engine renders silence and still returns `frames`; a fresh
/// one plays nothing until `duet_engine_play`.
export fn duet_engine_render_f32(h: ?*Engine, out: ?[*]f32, frames: usize) usize {
    const e = h orelse return 0;
    const o = out orelse return 0;
    if (frames == 0) return 0;
    if (e.eng.ended()) return 0;
    e.eng.render(o[0 .. frames * 2]);
    return frames;
}

/// The same render as 16-bit PCM through THE PCM16 LAW (`wav.pcm16` —
/// what `--render` writes), one FX span of scratch at a time.
export fn duet_engine_render_s16(h: ?*Engine, out: ?[*]i16, frames: usize) usize {
    const e = h orelse return 0;
    const o = out orelse return 0;
    if (frames == 0) return 0;
    if (e.eng.ended()) return 0;
    var done: usize = 0;
    while (done < frames) {
        const n: usize = @min(frames - done, FX_SPAN);
        const buf = e.scratch[0 .. n * 2];
        e.eng.render(buf);
        for (buf, 0..) |v, i| o[done * 2 + i] = wav.pcm16(v);
        done += n;
    }
    return frames;
}

// ------------------------------------------------------- the transport

export fn duet_engine_play(h: ?*Engine) void {
    const e = h orelse return;
    e.eng.play();
}

/// `resume` — § 5.2's word (Zig's `playOn`): carry on from where the
/// transport stands; an ended one starts over.
export fn duet_engine_resume(h: ?*Engine) void {
    const e = h orelse return;
    e.eng.playOn();
}

export fn duet_engine_stop(h: ?*Engine) void {
    const e = h orelse return;
    e.eng.stop();
}

export fn duet_engine_rewind(h: ?*Engine) void {
    const e = h orelse return;
    e.eng.rewind();
}

export fn duet_engine_pause(h: ?*Engine) void {
    const e = h orelse return;
    e.eng.pause();
}

export fn duet_engine_unpause(h: ?*Engine) void {
    const e = h orelse return;
    e.eng.unpause();
}

fn orderRowOk(e: *const Engine, order: c_int, row: c_int) bool {
    if (order < 0 or row < 0 or order > 0xFFFF or row > 0xFFFF) return false;
    const m = e.eng.song.module orelse return false; // the words are the IT transport's
    return order < m.orders.len;
}

/// A fresh IT transport onto (order, row) — -1 without an IT side or
/// past the order list.
export fn duet_engine_play_from(h: ?*Engine, order: c_int, row: c_int) c_int {
    const e = h orelse return -1;
    if (!orderRowOk(e, order, row)) return -1;
    e.eng.playFrom(@intCast(order), @intCast(row));
    return 0;
}

/// Loop ONE IT pattern from `row`.
export fn duet_engine_play_pattern(h: ?*Engine, pattern: c_int, row: c_int) c_int {
    const e = h orelse return -1;
    if (pattern < 0 or row < 0 or pattern > 0xFFFF or row > 0xFFFF) return -1;
    const m = e.eng.song.module orelse return -1;
    if (pattern >= m.patternCount()) return -1;
    e.eng.playPattern(@intCast(pattern), @intCast(row));
    return 0;
}

/// Park the IT transport on (order, row) without playing (a playing one
/// jumps).
export fn duet_engine_seek(h: ?*Engine, order: c_int, row: c_int) c_int {
    const e = h orelse return -1;
    if (!orderRowOk(e, order, row)) return -1;
    e.eng.seek(@intCast(order), @intCast(row));
    return 0;
}

/// The loop law, live: -1 forever, 0 once, n = n extra passes.
export fn duet_engine_set_loop(h: ?*Engine, times: c_int) void {
    const e = h orelse return;
    e.eng.setLoop(loopOf(times));
}

/// `duet_position` — the header's struct, mirrored.
pub const Position = extern struct {
    frames: u64,
    order: u16,
    pattern: u16,
    row: u16,
    tick: u8,
    speed: u8,
    tempo: u8,
    playing: u8,
    paused: u8,
    ended: u8,
};

export fn duet_engine_position(h: ?*const Engine, out: ?*Position) void {
    const o = out orelse return;
    o.* = std.mem.zeroes(Position);
    const e = h orelse return;
    const p = e.eng.position();
    o.* = .{
        .frames = p.frames,
        .order = p.order,
        .pattern = p.pattern,
        .row = p.row,
        .tick = p.tick,
        .speed = p.speed,
        .tempo = p.tempo,
        .playing = @intFromBool(p.playing),
        .paused = @intFromBool(p.paused),
        .ended = @intFromBool(p.ended),
    };
}

// ------------------------------------------------------ the event ring

/// One event out of the ring (§ 5.3), oldest first: 1 = got one, 0 =
/// none waiting. ONE host thread.
export fn duet_engine_next_event(h: ?*Engine, out: ?*events.Event) c_int {
    const e = h orelse return 0;
    const o = out orelse return 0;
    const ev = e.eng.events.pop() orelse return 0;
    o.* = ev;
    return 1;
}

export fn duet_engine_events_pending(h: ?*const Engine) u32 {
    const e = h orelse return 0;
    return e.eng.events.pending();
}

/// Events the ring had to DROP since the last call (a full ring: the
/// host fell behind), zeroed. Nonzero = the stream has a hole; re-sync
/// from `duet_engine_position`.
export fn duet_engine_events_dropped(h: ?*Engine) u32 {
    const e = h orelse return 0;
    return e.eng.events.takeDropped();
}

export fn duet_engine_events_clear(h: ?*Engine) void {
    const e = h orelse return;
    e.eng.events.clear();
}

// --------------------------------------------------------- the glances

fn targetOf(kind: c_int, index: c_int) ?graph.Target {
    if (index < 0 or index > 255) return null;
    const i: u8 = @intCast(index);
    return switch (kind) {
        0 => if (i < 64) graph.Target{ .channel = i } else null,
        1 => .it_sum,
        2 => if (i < sidrig.MAX_SIDS) graph.Target{ .chip = i } else null,
        3 => if (i < sidrig.MAX_DUST) graph.Target{ .dust = i } else null,
        4 => if (i < sidrig.MAX_DUSK) graph.Target{ .dusk = i } else null,
        5 => if (i < sidrig.MAX_SIDS * sidrig.VOICES) graph.Target{ .voice = i } else null,
        6 => if (i < 4) graph.Target{ .fx = i } else null,
        else => null,
    };
}

/// A performance mute by target (`duet_target`) — -1 = no such target.
export fn duet_engine_set_mute(h: ?*Engine, target: c_int, index: c_int, on: c_int) c_int {
    const e = h orelse return -1;
    const tg = targetOf(target, index) orelse return -1;
    e.eng.setMute(tg, on != 0);
    return 0;
}

/// A performance solo by the same targets: any solo silences everything
/// not soloed.
export fn duet_engine_set_solo(h: ?*Engine, target: c_int, index: c_int, on: c_int) c_int {
    const e = h orelse return -1;
    const tg = targetOf(target, index) orelse return -1;
    e.eng.setSolo(tg, on != 0);
    return 0;
}

/// The song's GLOBAL VOL, live (0..128; the road a `Vxx` takes).
export fn duet_engine_set_global_volume(h: ?*Engine, volume: c_int) void {
    const e = h orelse return;
    e.eng.setGlobalVol(@intCast(std.math.clamp(volume, 0, 128)));
}

// --------------------------------------------------------- the keyboard

fn jamOf(family: c_int, slot: c_int, note: c_int, ins: c_int) ?graph.Jam {
    if (note < 0 or note > 255 or ins < 0 or slot < 0) return null;
    const nt: u8 = @intCast(note);
    const sl: u8 = @intCast(@min(slot, 255));
    const ib: u8 = @intCast(@min(ins, 255));
    return switch (family) {
        0 => .{ .pcm = .{ .note = nt, .ins = ib } },
        1 => .{ .sw = .{ .note = nt, .ins = @intCast(ins) } },
        2 => .{ .dust = .{ .slot = sl, .note = nt, .patch = ib } },
        3 => .{ .dusk = .{ .slot = sl, .note = nt, .patch = ib } },
        else => null,
    };
}

/// A note through the keyboard's road of its family (`duet_family`):
/// 1 = queued, 0 = the family has no rack or player in this graph.
export fn duet_engine_note_on(h: ?*Engine, family: c_int, slot: c_int, note: c_int, ins: c_int) c_int {
    const e = h orelse return 0;
    const j = jamOf(family, slot, note, ins) orelse return 0;
    return @intFromBool(e.eng.noteOn(j));
}

export fn duet_engine_note_off(h: ?*Engine, family: c_int, slot: c_int, note: c_int) void {
    const e = h orelse return;
    const j = jamOf(family, slot, note, 0) orelse return;
    e.eng.noteOff(j);
}

export fn duet_engine_all_notes_off(h: ?*Engine) void {
    const e = h orelse return;
    e.eng.allNotesOff();
}

/// THE KEYBOARD's arming (needs `opts.jam` for the SW family).
export fn duet_engine_set_jam_armed(h: ?*Engine, on: c_int) void {
    const e = h orelse return;
    e.eng.setJamArmed(on != 0);
}

// ---------------------------------------------------------- the length

/// THE LENGTH in frames (§ 5.1, libopenmpt's own way): a dry run of a
/// private engine over the same song until the song-end verdict or
/// `cap_frames`. STRUCTURAL-class (it builds a graph; never from the
/// render thread), costs the song's render time — cache it. 0 = the dry
/// run could not be built.
export fn duet_engine_duration_frames(h: ?*const Engine, cap_frames: u64) u64 {
    const e = h orelse return 0;
    return e.eng.duration(cap_frames) catch 0;
}

export fn duet_engine_duration_seconds(h: ?*const Engine, cap_seconds: f64) f64 {
    const e = h orelse return 0;
    const rate: f64 = @floatFromInt(e.eng.opts.sample_rate);
    const cap: u64 = @intFromFloat(std.math.clamp(cap_seconds, 0.0, 1.0e9) * rate);
    const fr = e.eng.duration(cap) catch return 0;
    return @as(f64, @floatFromInt(fr)) / rate;
}

// ------------------------------------------------------ the layout pins
// The header's structs, byte for byte: a change here without the same
// change in include/duet.h is a silent ABI break, so the offsets the
// header documents are asserted against the Zig types.

comptime {
    std.debug.assert(@sizeOf(Position) == 24);
    std.debug.assert(@offsetOf(Position, "frames") == 0);
    std.debug.assert(@offsetOf(Position, "order") == 8);
    std.debug.assert(@offsetOf(Position, "pattern") == 10);
    std.debug.assert(@offsetOf(Position, "row") == 12);
    std.debug.assert(@offsetOf(Position, "tick") == 14);
    std.debug.assert(@offsetOf(Position, "speed") == 15);
    std.debug.assert(@offsetOf(Position, "tempo") == 16);
    std.debug.assert(@offsetOf(Position, "playing") == 17);
    std.debug.assert(@offsetOf(Position, "paused") == 18);
    std.debug.assert(@offsetOf(Position, "ended") == 19);

    std.debug.assert(@sizeOf(events.Event) == 24);
    std.debug.assert(@offsetOf(events.Event, "frame") == 0);
    std.debug.assert(@offsetOf(events.Event, "kind") == 8);
    std.debug.assert(@offsetOf(events.Event, "dialect") == 9);
    std.debug.assert(@offsetOf(events.Event, "channel") == 10);
    std.debug.assert(@offsetOf(events.Event, "tick") == 11);
    std.debug.assert(@offsetOf(events.Event, "order") == 12);
    std.debug.assert(@offsetOf(events.Event, "pattern") == 14);
    std.debug.assert(@offsetOf(events.Event, "row") == 16);
    std.debug.assert(@offsetOf(events.Event, "a") == 18);
    std.debug.assert(@offsetOf(events.Event, "b") == 19);
    std.debug.assert(@offsetOf(events.Event, "c") == 20);
    // the header's enum values ARE the Zig tags
    std.debug.assert(@intFromEnum(events.Kind.row) == 0);
    std.debug.assert(@intFromEnum(events.Kind.marker) == 9);
    std.debug.assert(@intFromEnum(events.Dialect.it) == 0);
    std.debug.assert(@intFromEnum(events.Dialect.sw) == 4);

    // XXIII.d: `duet_cell`, the grid's own eight bytes
    std.debug.assert(@sizeOf(CellOut) == 8);
    std.debug.assert(@offsetOf(CellOut, "dialect") == 0);
    std.debug.assert(@offsetOf(CellOut, "note") == 1);
    std.debug.assert(@offsetOf(CellOut, "ins") == 2);
    std.debug.assert(@offsetOf(CellOut, "volcmd") == 3);
    std.debug.assert(@offsetOf(CellOut, "vol") == 4);
    std.debug.assert(@offsetOf(CellOut, "effect") == 5);
    std.debug.assert(@offsetOf(CellOut, "param") == 6);
    std.debug.assert(@offsetOf(CellOut, "pad") == 7);
    std.debug.assert(@intFromEnum(duet.grid.Dialect.it) == 0);
    std.debug.assert(@intFromEnum(duet.grid.Dialect.sd) == 1);
    std.debug.assert(@intFromEnum(duet.grid.Dialect.sw) == 2);
    std.debug.assert(duet.grid.FORMAT_MAX <= 40);

    std.debug.assert(@sizeOf(events.Marker) == 6);
    std.debug.assert(@offsetOf(events.Marker, "pattern") == 0);
    std.debug.assert(@offsetOf(events.Marker, "chan") == 1);
    std.debug.assert(@offsetOf(events.Marker, "row") == 2);
    std.debug.assert(@offsetOf(events.Marker, "value") == 4);

    std.debug.assert(@sizeOf(OpenError) == 132);
    std.debug.assert(@sizeOf(Opts) == 8);
    std.debug.assert(@intFromEnum(sidrig.Model.mos6581) == 0);
    std.debug.assert(@intFromEnum(sidrig.Model.mos8580) == 1);
    std.debug.assert(@intFromEnum(duet.sid.engine.Model.mos6581) == 0);
    std.debug.assert(@intFromEnum(duet.sid.engine.Model.mos8580) == 1);
    std.debug.assert(@intFromEnum(sidrig.Quality.fast) == 0);
    std.debug.assert(@intFromEnum(sidrig.Quality.resample) == 2);
}

// --------------------------------------------------------------- tests
// THE ABI TESTS ITSELF: `zig build test` runs this root through the
// REAL exports (the Debug allocator above is the leak gate).

const t = std.testing;

fn noLeaks() !void {
    if (builtin.mode == .Debug) try t.expect(!debug_gpa.detectLeaks());
}

/// A song of the tree's own: one that is not there FAILS its test.
fn readCorpus(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.fs.cwd().readFileAlloc(gpa, path, 16 << 20) catch |err| {
        std.debug.print("{s}: {}\n", .{ path, err });
        return err;
    };
}

test "duet_version is the tree's one string" {
    try t.expectEqualStrings(duet.version.STRING, std.mem.span(duet_version()));
    try t.expectEqualStrings("ok", std.mem.span(duet_error_string(0)));
}

test "open refuses NULL, an unknown name and garbage — with a code and words" {
    var err: OpenError = undefined;
    try t.expect(duet_song_open(null, 0, "x.it", null, null, &err) == null);
    try t.expectEqual(@intFromEnum(Err.invalid_argument), err.code);
    const junk = "not a module at all";
    try t.expect(duet_song_open(junk.ptr, junk.len, "song.xyz", null, null, &err) == null);
    try t.expectEqual(@intFromEnum(Err.unknown_format), err.code);
    try t.expect(std.mem.indexOf(u8, std.mem.sliceTo(&err.message, 0), ".zon") != null);
    try t.expect(duet_song_open(junk.ptr, junk.len, "song.it", null, null, &err) == null);
    try t.expectEqual(@intFromEnum(Err.bad_file), err.code);
    try t.expect(std.mem.sliceTo(&err.message, 0).len > 0);
    // a project whose song file nobody provides: MISSING, naming it
    const zon = ".{ .version = 12, .it = \"gone.it\" }";
    try t.expect(duet_song_open(zon.ptr, zon.len, "p.zon", null, null, &err) == null);
    try t.expectEqual(@intFromEnum(Err.missing_file), err.code);
    try t.expect(std.mem.indexOf(u8, std.mem.sliceTo(&err.message, 0), "gone.it") != null);
    // the metadata getters are null-safe
    try t.expectEqual(@as(c_int, 0), duet_song_num_channels(null));
    try t.expectEqualStrings("", std.mem.span(duet_song_title(null)));
    duet_song_free(null);
    try noLeaks();
}

/// A MemSink in miniature (the app has the real one): the C ABI's own
/// tests capture the library's render through the Job's Sink callback.
const Collect = struct {
    data: std.ArrayList(f32) = .{},
    gpa: std.mem.Allocator,
    fn write(ctx: *anyopaque, x: []const f32) anyerror!void {
        const self: *Collect = @ptrCast(@alignCast(ctx));
        try self.data.appendSlice(self.gpa, x);
    }
    fn sink(self: *Collect) duet.bounce.Sink {
        return .{ .ctx = self, .write = write };
    }
};

/// The C road against the bounce's: the same bytes in, `--render`'s
/// 4096-frame chunks, the s16 law — what tools/capi-ab.sh proves from
/// the shell with the real binaries, pinned here in-process.
fn expectRenderParity(path: []const u8, name: [*:0]const u8, kind: song_mod.Kind) !bool {
    const gpa = t.allocator;
    const bytes = try readCorpus(gpa, path);
    defer gpa.free(bytes);
    // the library's own render: a bounce Job to a collect sink (XXI.e —
    // the Job does no I/O; the samples come back through the callback)
    const doc = try duet.Song.open(gpa, bytes, kind, null, null);
    defer doc.destroy();
    var col = Collect{ .gpa = gpa };
    defer col.data.deinit(gpa);
    const job = try duet.Bounce.create(gpa, .{
        .sample_rate = 48000,
        .sink = col.sink(),
        .max_frames = 20 * 48000,
        .song = doc,
    });
    defer job.destroy();
    const st = try job.runToEnd();
    try t.expect(st.frames > 0);
    // the C road
    var err: OpenError = undefined;
    const s = duet_song_open(bytes.ptr, bytes.len, name, null, null, &err).?;
    defer duet_song_free(s);
    try t.expectEqual(@intFromEnum(Err.ok), err.code);
    const e = duet_engine_new(s, 48000, null).?;
    defer duet_engine_free(e);
    try t.expectEqual(@as(u32, 48000), duet_engine_sample_rate(e));
    duet_engine_play(e);
    var out: std.ArrayList(i16) = .{};
    defer out.deinit(gpa);
    var buf: [4096 * 2]i16 = undefined;
    var total: u64 = 0;
    const cap: u64 = 20 * 48000;
    while (total < cap) {
        const n = duet_engine_render_s16(e, &buf, 4096);
        if (n == 0) break;
        const take: usize = @intCast(@min(@as(u64, 4096), cap - total));
        try out.appendSlice(gpa, buf[0 .. take * 2]);
        total += take;
    }
    try t.expectEqual(st.frames, total);
    try t.expectEqual(col.data.items.len, out.items.len);
    for (col.data.items, out.items) |a, b| try t.expectEqual(wav.pcm16(a), b);
    var pos: Position = undefined;
    duet_engine_position(e, &pos);
    // ended exactly when the render road said 0 before the cap
    try t.expectEqual(total < cap, pos.ended == 1);
    try t.expect(pos.frames >= total);
    return total < cap;
}

test "an .it through the C ABI renders what the bounce renders (the cap cuts it)" {
    // instrument mode, 83 s, and four tempos whose tick is no whole sample
    try t.expect(!try expectRenderParity("tests/corpus/inst/tick-residue.it", "tick-residue.it", .it));
    try noLeaks();
}

test "an SWM through the C ABI renders what the bounce renders (the cap cuts it)" {
    try t.expect(!try expectRenderParity("tests/corpus/swm/congabeat.swm", "congabeat.swm", .swm));
    try noLeaks();
}

test "a song that ENDS inside the cap: the render road returns 0 where the bounce stops" {
    try t.expect(try expectRenderParity("tests/corpus/inst/autovib.it", "autovib.it", .it));
    try noLeaks();
}

fn runToEnd(e: *Engine, buf: []f32) usize {
    var total: usize = 0;
    while (true) {
        const n = duet_engine_render_f32(e, buf.ptr, 4096);
        if (n == 0) return total;
        total += n;
        if (total > 48000 * 60) return total;
    }
}

test "a song that ENDED comes back: play, resume, rewind + resume, play_from render it again; seek parks it" {
    {
        const gpa = t.allocator;
        const bytes = try readCorpus(gpa, "tests/corpus/inst/autovib.it");
        defer gpa.free(bytes);
        var err: OpenError = undefined;
        const s = duet_song_open(bytes.ptr, bytes.len, "autovib.it", null, null, &err).?;
        defer duet_song_free(s);
        const e = duet_engine_new(s, 48000, null).?;
        defer duet_engine_free(e);
        var buf: [4096 * 2]f32 = undefined;
        duet_engine_play(e);
        const first = runToEnd(e, &buf);
        try t.expect(first > 0);
        try t.expectEqual(@as(usize, 0), duet_engine_render_f32(e, &buf, 4096));
        var pos: Position = undefined;
        duet_engine_position(e, &pos);
        try t.expectEqual(@as(u8, 1), pos.ended);
        // every transport verb after the end brings it back — the same
        // length again, not a dead engine returning 0 forever
        duet_engine_resume(e);
        try t.expectEqual(first, runToEnd(e, &buf));
        duet_engine_play(e);
        try t.expectEqual(first, runToEnd(e, &buf));
        duet_engine_rewind(e);
        duet_engine_resume(e);
        try t.expectEqual(first, runToEnd(e, &buf));
        try t.expectEqual(@as(c_int, 0), duet_engine_play_from(e, 0, 0));
        try t.expectEqual(first, runToEnd(e, &buf));
        // a seek after the end parks the transport: the render is
        // silence that still counts, and the position says parked
        try t.expectEqual(@as(c_int, 0), duet_engine_seek(e, 0, 0));
        try t.expectEqual(@as(usize, 4096), duet_engine_render_f32(e, &buf, 4096));
        duet_engine_position(e, &pos);
        try t.expectEqual(@as(u8, 0), pos.ended);
        try t.expectEqual(@as(u8, 0), pos.playing);
        duet_engine_resume(e);
        try t.expect(runToEnd(e, &buf) > 0);
    }
    try noLeaks();
}

test "the f32 road and the s16 road render the same samples" {
    {
        const gpa = t.allocator;
        const bytes = try readCorpus(gpa, "tests/corpus/inst/tick-residue.it");
        defer gpa.free(bytes);
        var err: OpenError = undefined;
        const s = duet_song_open(bytes.ptr, bytes.len, "tick-residue.it", null, null, &err).?;
        defer duet_song_free(s);
        const a = duet_engine_new(s, 48000, null).?;
        defer duet_engine_free(a);
        const b = duet_engine_new(s, 48000, null).?;
        defer duet_engine_free(b);
        duet_engine_play(a);
        duet_engine_play(b);
        var fbuf: [4096 * 2]f32 = undefined;
        var sbuf: [4096 * 2]i16 = undefined;
        var chunks: usize = 0;
        while (chunks < 40) : (chunks += 1) {
            const nf = duet_engine_render_f32(a, &fbuf, 4096);
            const ns = duet_engine_render_s16(b, &sbuf, 4096);
            try t.expectEqual(nf, ns);
            if (nf == 0) break;
            for (fbuf, sbuf) |x, y| try t.expectEqual(wav.pcm16(x), y);
        }
        try t.expect(chunks > 2);
    }
    try noLeaks();
}

test "the song's metadata reads off the handle" {
    {
        const gpa = t.allocator;
        const bytes = try readCorpus(gpa, "tests/corpus/inst/tick-residue.it");
        defer gpa.free(bytes);
        var err: OpenError = undefined;
        const s = duet_song_open(bytes.ptr, bytes.len, "tick-residue.it", null, null, &err).?;
        defer duet_song_free(s);
        try t.expectEqual(@as(c_int, 0), duet_song_kind(s));
        try t.expect(std.mem.span(duet_song_title(s)).len > 0);
        try t.expect(duet_song_num_channels(s) > 0);
        try t.expect(duet_song_num_orders(s) > 0);
        try t.expect(duet_song_num_patterns(s) > 0);
        try t.expect(duet_song_num_samples(s) > 0);
        try t.expectEqual(@as(c_int, 0), duet_song_num_chips(s));
        try t.expectEqual(@as(c_int, 1), duet_song_num_subtunes(s));
        try t.expectEqual(@as(c_int, -1), duet_song_select_subtune(s, 1));
        try t.expectEqual(@as(c_int, 0), duet_song_num_markers(s));
        var mk: events.Marker = undefined;
        try t.expectEqual(@as(c_int, -1), duet_song_marker(s, 0, &mk));
        try t.expectEqual(@as(c_int, 1), duet_song_sid_model(s)); // a plain .it's default
        try t.expectEqual(@as(c_int, 0), duet_song_set_sid_model(s, 0));
        try t.expectEqual(@as(c_int, 0), duet_song_sid_model(s));
        try t.expectEqual(@as(c_int, -1), duet_song_set_sid_model(s, 7));
        try t.expectEqual(@as(c_int, 0), duet_song_set_sid_quality(s, 2));
        try t.expectEqual(@as(c_int, 2), duet_song_sid_quality(s));
    }
    try noLeaks();
}

/// The hybrid folder's own resolver — `hybrid-demo.zon` names its song
/// file by bare name and it lives beside it, not at the corpus root.
const HybridResolver = struct {
    var buf: ?[]u8 = null;

    fn fetch(ud: ?*anyopaque, name: [*:0]const u8, len: *usize) callconv(.c) ?[*]const u8 {
        _ = ud;
        var pbuf: [512]u8 = undefined;
        const path = std.fmt.bufPrint(&pbuf, "tests/corpus/hybrid/{s}", .{std.mem.span(name)}) catch return null;
        const bytes = std.fs.cwd().readFileAlloc(std.heap.page_allocator, path, 16 << 20) catch return null;
        buf = bytes;
        len.* = bytes.len;
        return bytes.ptr;
    }

    fn release() void {
        if (buf) |b| std.heap.page_allocator.free(b);
        buf = null;
    }
};

test "XXIII.d the pattern data: known cells out of an .it, and the two faces over one byte" {
    {
        const gpa = t.allocator;
        const bytes = try readCorpus(gpa, "tests/corpus/coplay/co3-demo.it");
        defer gpa.free(bytes);
        var err: OpenError = undefined;
        const s = duet_song_open(bytes.ptr, bytes.len, "co3-demo.it", null, null, &err).?;
        defer duet_song_free(s);
        // the order list: list 0 is the .it's, and it starts on pattern 0
        try t.expectEqual(@as(c_int, 0), duet_song_order_pattern(s, 0, 0));
        try t.expectEqual(@as(c_int, -1), duet_song_order_pattern(s, 0, 9999));
        try t.expectEqual(@as(c_int, -1), duet_song_order_pattern(s, 1, 0)); // no SW module
        try t.expectEqual(@as(c_int, 64), duet_song_pattern_rows(s, 0));
        try t.expectEqual(@as(c_int, -1), duet_song_pattern_rows(s, 9999));
        // `--dump-pat 0`: "C-6 03 v28 ..." on row 00 channel 2, "H64" on row 0A channel 5
        var cell: CellOut = .{};
        try t.expectEqual(@as(c_int, 0), duet_song_cell(s, 0, 0, 2, &cell));
        try t.expectEqual(@intFromEnum(duet.grid.Dialect.it), cell.dialect);
        try t.expectEqual(@as(u8, 73), cell.note); // C-6
        try t.expectEqual(@as(u8, 3), cell.ins);
        try t.expectEqual(@as(u8, 28), cell.vol);
        var buf: [duet.grid.FORMAT_MAX]u8 = undefined;
        // 14 CHARACTERS, 17 bytes — the three dots are two bytes each
        const wrote = duet_song_format_cell(s, 0, 0, 2, &buf, buf.len);
        try t.expectEqual(@as(c_int, 17), wrote);
        try t.expectEqualStrings("C-6 03  28 ···", buf[0..@intCast(wrote)]);
        try t.expectEqual(@as(u8, 0), buf[@intCast(wrote)]); // ... and it is NUL-terminated
        const n = duet_song_format_cell(s, 0, 0x0A, 5, &buf, buf.len);
        try t.expectEqualStrings("··· ·· ··· H64", buf[0..@intCast(n)]);
        // an empty cell is dots all the way across, and off the pattern is -1
        try t.expectEqual(@as(c_int, -1), duet_song_cell(s, 0, 64, 0, &cell));
        try t.expectEqual(@as(c_int, -1), duet_song_cell(s, 0, 0, 64, &cell));
        try t.expectEqual(@as(c_int, -1), duet_song_format_cell(s, 0, 0, 2, &buf, 4));
        try t.expectEqual(@as(c_int, -1), duet_song_cell(null, 0, 0, 0, &cell));
        try t.expectEqual(@as(c_int, -1), duet_song_cell(s, 0, 0, 0, null));
    }
    {
        // THE SAME BYTE, TWO FACES: hybrid-demo's channel 4 is a SID
        // column (its rig says so), so its cells wear the SID-Wizard
        // face — the note through `sw = it - 12` and SW's own octave
        // base, which is one higher, so the PITCH reads the same and
        // the vocabulary around it does not (no volume column, a
        // two-byte effect).
        const gpa = t.allocator;
        const zon = try readCorpus(gpa, "tests/corpus/hybrid/hybrid-demo.zon");
        defer gpa.free(zon);
        var err: OpenError = undefined;
        const s = duet_song_open(zon.ptr, zon.len, "hybrid-demo.zon", HybridResolver.fetch, null, &err).?;
        defer duet_song_free(s);
        HybridResolver.release();
        var buf: [duet.grid.FORMAT_MAX]u8 = undefined;
        var cell: CellOut = .{};
        try t.expectEqual(@as(c_int, 0), duet_song_cell(s, 0, 4, 4, &cell));
        try t.expectEqual(@intFromEnum(duet.grid.Dialect.sd), cell.dialect);
        try t.expectEqual(@as(u8, 63), cell.note); // D-5, as the .it stores it
        const n = duet_song_format_cell(s, 0, 4, 4, &buf, buf.len);
        try t.expectEqualStrings("D-5 02 ····", buf[0..@intCast(n)]); // ... and the SD face
        // channel 0 is a plain IT column of the same pattern
        try t.expectEqual(@as(c_int, 0), duet_song_cell(s, 0, 0, 0, &cell));
        try t.expectEqual(@intFromEnum(duet.grid.Dialect.it), cell.dialect);
    }
    {
        // A SID-WIZARD MODULE: its TRACKS are the order lists, and its
        // patterns live above DUET_SW_PATTERN.
        const gpa = t.allocator;
        const bytes = try readCorpus(gpa, "tests/corpus/swm/congabeat.swm");
        defer gpa.free(bytes);
        var err: OpenError = undefined;
        const s = duet_song_open(bytes.ptr, bytes.len, "congabeat.swm", null, null, &err).?;
        defer duet_song_free(s);
        try t.expectEqual(@as(c_int, -1), duet_song_order_pattern(s, 0, 0)); // no .it side
        // track 0's sequence opens with a TEMPO entry (B6) — a skip —
        // and then pattern $01
        try t.expectEqual(@as(c_int, 254), duet_song_order_pattern(s, 1, 0));
        try t.expectEqual(@as(c_int, SW_PATTERN_BASE + 1), duet_song_order_pattern(s, 1, 1));
        try t.expectEqual(@as(c_int, -1), duet_song_order_pattern(s, 99, 0)); // no such track
        try t.expectEqual(@as(c_int, 40), duet_song_pattern_rows(s, SW_PATTERN_BASE + 1));
        var cell: CellOut = .{};
        try t.expectEqual(@as(c_int, 0), duet_song_cell(s, SW_PATTERN_BASE + 1, 0, 0, &cell));
        try t.expectEqual(@intFromEnum(duet.grid.Dialect.sw), cell.dialect);
        try t.expectEqual(@as(u8, 1), cell.ins);
        // an SW pattern is ONE track's phrase: channel 0 is all it has
        try t.expectEqual(@as(c_int, -1), duet_song_cell(s, SW_PATTERN_BASE + 1, 0, 1, &cell));
        var buf: [duet.grid.FORMAT_MAX]u8 = undefined;
        const n = duet_song_format_cell(s, SW_PATTERN_BASE + 1, 0, 0, &buf, buf.len);
        try t.expectEqualStrings("D-5 01 ····", buf[0..@intCast(n)]);
    }
    try noLeaks();
}

/// A resolver a C host would write: the project's song files out of
/// tests/corpus/, by the spelling the container carries.
const TableResolver = struct {
    var buf: ?[]u8 = null;

    fn fetch(ud: ?*anyopaque, name: [*:0]const u8, len: *usize) callconv(.c) ?[*]const u8 {
        _ = ud;
        var pbuf: [512]u8 = undefined;
        const path = std.fmt.bufPrint(&pbuf, "tests/corpus/{s}", .{std.mem.span(name)}) catch return null;
        const bytes = std.fs.cwd().readFileAlloc(std.heap.page_allocator, path, 16 << 20) catch return null;
        buf = bytes;
        len.* = bytes.len;
        return bytes.ptr;
    }

    fn release() void {
        if (buf) |b| std.heap.page_allocator.free(b);
        buf = null;
    }

    fn none(ud: ?*anyopaque, name: [*:0]const u8, len: *usize) callconv(.c) ?[*]const u8 {
        _ = ud;
        _ = name;
        len.* = 0;
        return null;
    }
};

test "a .zon through the resolver callback: the transport moves and the ring speaks" {
    {
        const gpa = t.allocator;
        const zon = try readCorpus(gpa, "tests/corpus/sends.zon");
        defer gpa.free(zon);
        var err: OpenError = undefined;
        // the host that cannot provide the sibling is told which one
        try t.expect(duet_song_open(zon.ptr, zon.len, "sends.zon", TableResolver.none, null, &err) == null);
        try t.expectEqual(@intFromEnum(Err.missing_file), err.code);
        try t.expect(std.mem.indexOf(u8, std.mem.sliceTo(&err.message, 0), "sends.it") != null);
        // ... and the one that can gets a project
        const s = duet_song_open(zon.ptr, zon.len, "sends.zon", TableResolver.fetch, null, &err).?;
        TableResolver.release(); // the bytes were the host's until open returned
        defer duet_song_free(s);
        try t.expectEqual(@as(c_int, 2), duet_song_kind(s));
        const opts = Opts{ .loop = -1, .jam = 0 };
        const e = duet_engine_new(s, 48000, &opts).?;
        defer duet_engine_free(e);
        var pos: Position = undefined;
        duet_engine_position(e, &pos);
        try t.expectEqual(@as(u8, 0), pos.playing);
        duet_engine_play(e);
        var fbuf: [1024 * 2]f32 = undefined;
        var i: usize = 0;
        while (i < 200) : (i += 1) _ = duet_engine_render_f32(e, &fbuf, 1024); // ~4.3 s
        duet_engine_position(e, &pos);
        try t.expectEqual(@as(u8, 1), pos.playing);
        try t.expectEqual(@as(u8, 0), pos.ended);
        try t.expectEqual(@as(u64, 200 * 1024), pos.frames);
        try t.expect(pos.row > 0 or pos.order > 0);
        try t.expect(pos.speed > 0 and pos.tempo > 0);
        // the ring: rows in output-clock order, the first at frame 0
        try t.expect(duet_engine_events_pending(e) > 0);
        var ev: events.Event = undefined;
        var rows: u32 = 0;
        var last_frame: u64 = 0;
        var first = true;
        while (duet_engine_next_event(e, &ev) == 1) {
            try t.expect(ev.frame >= last_frame);
            last_frame = ev.frame;
            if (ev.kind == .row) {
                if (first) try t.expectEqual(@as(u64, 0), ev.frame);
                first = false;
                rows += 1;
            }
        }
        try t.expect(rows > 8);
        try t.expectEqual(@as(u32, 0), duet_engine_events_dropped(e));
        // the glances take a target and refuse a bad one
        try t.expectEqual(@as(c_int, 0), duet_engine_set_mute(e, 0, 1, 1));
        try t.expectEqual(@as(c_int, -1), duet_engine_set_mute(e, 2, 9, 1));
        try t.expectEqual(@as(c_int, -1), duet_engine_set_solo(e, 99, 0, 1));
        try t.expectEqual(@as(c_int, 0), duet_engine_set_solo(e, 1, 0, 0));
        // pause: the clock moves, the row does not
        duet_engine_pause(e);
        duet_engine_position(e, &pos);
        const row_before = pos.row;
        const ord_before = pos.order;
        i = 0;
        while (i < 50) : (i += 1) _ = duet_engine_render_f32(e, &fbuf, 1024);
        duet_engine_position(e, &pos);
        try t.expectEqual(@as(u8, 1), pos.paused);
        try t.expectEqual(row_before, pos.row);
        try t.expectEqual(ord_before, pos.order);
        try t.expectEqual(@as(u64, 250 * 1024), pos.frames);
        duet_engine_unpause(e);
        // the seek family validates its words
        try t.expectEqual(@as(c_int, -1), duet_engine_play_from(e, 999, 0));
        try t.expectEqual(@as(c_int, 0), duet_engine_seek(e, 0, 4));
        try t.expectEqual(@as(c_int, 0), duet_engine_play_pattern(e, 0, 0));
        duet_engine_set_loop(e, 0);
        duet_engine_stop(e);
        duet_engine_rewind(e);
        duet_engine_events_clear(e);
        try t.expectEqual(@as(u32, 0), duet_engine_events_pending(e));
        // the length: a dry run, capped
        const frames = duet_engine_duration_frames(e, 3 * 48000);
        try t.expectEqual(@as(u64, 3 * 48000), frames); // sends.zon loops longer than the cap
        try t.expect(@abs(duet_engine_duration_seconds(e, 3.0) - 3.0) < 1e-9);
    }
    try noLeaks();
}

test "the keyboard: a note through every family answers, or says the family is absent" {
    {
        const gpa = t.allocator;
        const bytes = try readCorpus(gpa, "tests/corpus/inst/fadeout-rates.it");
        defer gpa.free(bytes);
        var err: OpenError = undefined;
        const s = duet_song_open(bytes.ptr, bytes.len, "fadeout-rates.it", null, null, &err).?;
        defer duet_song_free(s);
        const opts = Opts{ .loop = -1, .jam = 1 };
        const e = duet_engine_new(s, 48000, &opts).?;
        defer duet_engine_free(e);
        duet_engine_set_jam_armed(e, 1);
        try t.expectEqual(@as(c_int, 1), duet_engine_note_on(e, 0, 0, 60, 1)); // pcm: I01 C-5
        try t.expectEqual(@as(c_int, 1), duet_engine_note_on(e, 1, 0, 49, 0)); // sw: the lane
        try t.expectEqual(@as(c_int, 0), duet_engine_note_on(e, 2, 0, 60, 0)); // no DUST rack here
        try t.expectEqual(@as(c_int, 0), duet_engine_note_on(e, 3, 0, 60, 0)); // no DUSK rack
        try t.expectEqual(@as(c_int, 0), duet_engine_note_on(e, 9, 0, 60, 0)); // no such family
        var fbuf: [1024 * 2]f32 = undefined;
        var i: usize = 0;
        while (i < 20) : (i += 1) _ = duet_engine_render_f32(e, &fbuf, 1024);
        var peak: f32 = 0;
        for (fbuf) |v| peak = @max(peak, @abs(v));
        try t.expect(peak > 0.001); // the note sounds through a stopped transport
        duet_engine_note_off(e, 0, 0, 60);
        duet_engine_note_off(e, 1, 0, 49);
        duet_engine_all_notes_off(e);
        duet_engine_set_jam_armed(e, 0);
        duet_engine_set_global_volume(e, 64);
    }
    try noLeaks();
}
