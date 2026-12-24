//! THE WAV SHEET, the app's half (XXXI — `plans/XXXI.md`): what the CLI
//! (`--wav-sheet`) and the dialog share. Turns an instrument address
//! (`P01`, `I01`, `S01`, `D01`, `K01`) into the target the piano would
//! play, a note value into frames at the song's tempo, and the library
//! Job's slices into the file — normalized and folded to mono on request,
//! 16-bit PCM. The library renders; this side owns the file.

const std = @import("std");
const duet = @import("duet");
const wavfile = @import("wavfile.zig");
const savefile = @import("savefile.zig");

const sheet = duet.sheet;
const graph = duet.graph;
const Song = duet.Song;

pub const Kind = enum { p, i, s, d, k };

/// An instrument as the rack names it: the letter and the slot number
/// (1-based, as drawn: `D0A` is ten).
pub const Ins = struct {
    kind: Kind,
    num: u8,

    pub fn letter(self: Ins) u8 {
        return switch (self.kind) {
            .p => 'P',
            .i => 'I',
            .s => 'S',
            .d => 'D',
            .k => 'K',
        };
    }
};

/// `D01`, `p7f` -> an Ins; the number reads HEX (an address — the s48
/// rule, the rack's own spelling).
pub fn parseIns(s: []const u8) ?Ins {
    if (s.len < 2 or s.len > 3) return null;
    const kind: Kind = switch (std.ascii.toUpper(s[0])) {
        'P' => .p,
        'I' => .i,
        'S' => .s,
        'D' => .d,
        'K' => .k,
        else => return null,
    };
    const n = std.fmt.parseInt(u8, s[1..], 16) catch return null;
    if (n == 0) return null;
    return .{ .kind = kind, .num = n };
}

pub const Opts = struct {
    ins: Ins,
    /// how many keys: the dialog offers 12 24 36 48 60 (s175), the CLI any 1-60
    notes: u8 = 24,
    len: sheet.Value = .eighth,
    tail: sheet.Value = .none,
    /// the jam octave: the first key is its C
    oct: u8 = 3,
    mixer: bool = true,
    rate: u32 = 44100,
    mono: bool = false,
    normalize: bool = false,
    /// the M8's SLICE MARKERS (ruling 10): a `cue ` point at each slice
    /// start (plans/XXXI.md § THE M8'S SLICE MARKERS)
    markers: bool = false,
    /// the DUST/DUSK slot the patch plays on; null = the first armed one
    slot: ?u8 = null,
};

pub const TargetError = error{ NoSuchInstrument, NoArmedSlot };

/// What the piano sends for that instrument (`resolveJamTarget`'s own
/// codes): an I## by its number, a P## raw (`JAM_RAW_SAMPLE`), an S## by
/// its pool index, a D##/K## as the patch on an armed slot.
pub fn targetFor(song: *const Song, ins: Ins, slot: ?u8) TargetError!graph.Jam {
    switch (ins.kind) {
        .i => {
            const m = song.module orelse return error.NoSuchInstrument;
            if (ins.num > m.instruments.len) return error.NoSuchInstrument;
            return .{ .pcm = .{ .note = 0, .ins = ins.num } };
        },
        .p => {
            const m = song.module orelse return error.NoSuchInstrument;
            if (ins.num > m.samples.len or ins.num > 0x7F) return error.NoSuchInstrument;
            return .{ .pcm = .{ .note = 0, .ins = ins.num | duet.player.JAM_RAW_SAMPLE } };
        },
        .s => {
            if (ins.num > song.swi_pool.insts.len) return error.NoSuchInstrument;
            return .{ .sw = .{ .note = 0, .ins = ins.num - 1 } };
        },
        .d => {
            if (ins.num > duet.sid.dust.PATCHES) return error.NoSuchInstrument;
            const sl = slot orelse firstArmed(song.rig.dust[0..]) orelse return error.NoArmedSlot;
            if (sl >= song.rig.dust.len or !song.rig.dust[sl].on) return error.NoArmedSlot;
            return .{ .dust = .{ .slot = sl, .note = 0, .patch = ins.num } };
        },
        .k => {
            if (ins.num > duet.sid.dusk.PATCHES) return error.NoSuchInstrument;
            const sl = slot orelse firstArmed(song.rig.dusk[0..]) orelse return error.NoArmedSlot;
            if (sl >= song.rig.dusk.len or !song.rig.dusk[sl].on) return error.NoArmedSlot;
            return .{ .dusk = .{ .slot = sl, .note = 0, .patch = ins.num } };
        },
    }
}

fn firstArmed(slots: anytype) ?u8 {
    for (slots, 0..) |s, i| {
        if (s.on) return @intCast(i);
    }
    return null;
}

/// Frames in one ROW at the song's tempo: the IT header's speed/tempo
/// (the tick truncated, the player's law); an SWM-only song's subtune 0
/// funktempo pair (frames at 50 Hz, the pair's average); else IT's 6/125.
pub fn rowFrames(song: *const Song, rate: u32) u64 {
    if (song.module) |m| return sheet.rowFrames(rate, m.speed, m.tempo);
    if (song.sw_module) |sm| {
        if (sm.subtune_tempos.len > 0) {
            const pair = sm.subtune_tempos[0];
            const a: u64 = @max(pair[0] & 0x7F, 1);
            const b: u64 = @max(pair[1] & 0x7F, 1);
            return (a + b) * rate / (2 * 50);
        }
    }
    return sheet.rowFrames(rate, 6, 125);
}

/// The first key as an SW note (the piano's `jamNoteVal`, C at the octave)
pub fn firstSw(oct: u8) u8 {
    return @intCast(@min(@as(u16, oct) * 12 + 1, sheet.SW_TOP));
}

/// The key's name as the grid spells it (`C-4` at jam octave 3): the IT
/// note the piano sends (`sw + 12`) through the format's own `noteText`.
pub fn noteName(sw: u8, out: *[3]u8) []const u8 {
    return duet.it.format.noteText(@min(sw + 12, 120), out);
}

pub const Result = struct {
    stats: sheet.Stats,
    frames: u64,
    gain: f32,
};

/// NORMALIZE's target: −1 dBFS, linear — the render's `--normalize` too
/// (s178), so the one constant lives with the file roads.
pub const NORM_TARGET = wavfile.NORM_TARGET;

/// What the file gets on top of the rendered slices (the dialog's
/// write-time knobs; a change to one of these never re-renders).
pub const Finish = struct {
    normalize: bool = false,
    mono: bool = false,
    markers: bool = false,
    /// the slices' shape, for the markers
    slices: u32 = 0,
    slice_frames: u64 = 0,
};

/// THE ONE WRITE (the CLI's and the dialog's): `data` is the sheet as
/// rendered — interleaved stereo f32, `slices` x `slice_frames` — and it
/// is NOT changed: normalized (one gain, −1 dBFS), folded to mono, and
/// written 16-bit PCM a piece at a time (an hour of sheet is 1.4 GB of
/// f32; a whole second copy of it was the old road), with the M8's `cue `
/// points after `data` when asked. The arithmetic is the whole-buffer
/// road's, sample for sample: each sample times the gain, then L+R / 2.
/// Returns the gain it used. A file of that name stands until the new one is
/// complete (savefile.zig); `save` says what went wrong with which.
pub fn writeData(save: *savefile.Save, data: []const f32, rate: u32, fin: Finish, path: []const u8) !f32 {
    const gpa = save.mem();
    var gain: f32 = 1;
    if (fin.normalize) gain = sheet.normalizeGain(data, NORM_TARGET);
    var tail: []u8 = &.{};
    defer if (tail.len > 0) gpa.free(tail);
    if (fin.markers and fin.slices > 0) {
        const pts = try gpa.alloc(u32, fin.slices);
        defer gpa.free(pts);
        for (pts, 0..) |*f, k| f.* = @intCast(@as(u64, k) * fin.slice_frames);
        tail = try gpa.alloc(u8, duet.audio.wav.cueChunkLen(pts.len));
        _ = duet.audio.wav.cueChunk(tail, pts);
    }
    var w = try wavfile.streamInto(try save.stream(path), rate, .pcm16, if (fin.mono) 1 else 2);
    var open = true;
    errdefer if (open) w.discard();
    var piece: [4096]f32 = undefined;
    const frames = data.len / 2;
    var f: usize = 0;
    while (f < frames) {
        // usize, explicitly: @min against the comptime 2048 narrows to a
        // u12, and `n * 2` wraps at a full piece (GOTCHAS § Zig 0.15)
        const n: usize = @min(frames - f, piece.len / 2);
        if (fin.mono) {
            for (0..n) |i| {
                const l = if (fin.normalize) data[(f + i) * 2] * gain else data[(f + i) * 2];
                const r = if (fin.normalize) data[(f + i) * 2 + 1] * gain else data[(f + i) * 2 + 1];
                piece[i] = 0.5 * (l + r);
            }
            try w.append(piece[0..n]);
        } else {
            for (0..n * 2) |i| piece[i] = if (fin.normalize) data[f * 2 + i] * gain else data[f * 2 + i];
            try w.append(piece[0 .. n * 2]);
        }
        f += n;
    }
    try w.finishTail(tail);
    open = false;
    try save.commit();
    return gain;
}

/// Render the sheet and write it. The slices are collected (normalize
/// needs the whole), then `writeData` makes the file.
pub fn write(gpa: std.mem.Allocator, song: *const Song, opts: Opts, path: []const u8) !Result {
    const target = try targetFor(song, opts.ins, opts.slot);
    const row = rowFrames(song, opts.rate);
    var mem = wavfile.MemSink{ .gpa = gpa };
    defer mem.deinit();
    const slice = row * (opts.len.rows() + opts.tail.rows());
    if (sheet.tooLong(opts.notes, slice, opts.rate)) return error.SheetTooLong;
    // the whole sheet, reserved once (a growing list would double it)
    try mem.data.ensureTotalCapacityPrecise(gpa, @intCast(@as(u64, opts.notes) * slice * 2));
    const job = try sheet.Job.create(gpa, .{
        .song = song,
        .target = target,
        .first_sw = firstSw(opts.oct),
        .notes = opts.notes,
        .note_frames = row * opts.len.rows(),
        .tail_frames = row * opts.tail.rows(),
        .sample_rate = opts.rate,
        .mixer = opts.mixer,
        .sink = mem.sink(),
    });
    defer job.destroy();
    const st = try job.runToEnd();
    var save = savefile.Save.init(gpa);
    defer save.deinit();
    const gain = try writeData(&save, mem.items(), opts.rate, .{
        .normalize = opts.normalize,
        .mono = opts.mono,
        .markers = opts.markers,
        .slices = st.slices,
        .slice_frames = st.slice_frames,
    }, path);
    return .{ .stats = st, .frames = st.slice_frames * st.slices, .gain = gain };
}

/// A note value as a file name allows it: `1/8` -> `1-8`.
fn valueFile(v: sheet.Value, buf: *[4]u8) []const u8 {
    const l = v.label();
    for (l, 0..) |ch, i| buf[i] = if (ch == '/') '-' else ch;
    return buf[0..l.len];
}

/// The default file name: `<name> <first> <N>x<len>[+<tail>].wav`.
pub fn defaultName(buf: []u8, name: []const u8, opts: Opts) []const u8 {
    var nb: [3]u8 = undefined;
    var lb: [4]u8 = undefined;
    var tb: [4]u8 = undefined;
    const clean = std.mem.trim(u8, name, " ");
    return std.fmt.bufPrint(buf, "{s} {s} {d}x{s}{s}{s}.wav", .{
        if (clean.len > 0) clean else "sheet",
        noteName(firstSw(opts.oct), &nb),
        opts.notes,
        valueFile(opts.len, &lb),
        @as([]const u8, if (opts.tail == .none) "" else "+"),
        if (opts.tail == .none) "" else valueFile(opts.tail, &tb),
    }) catch "sheet.wav";
}

const t = std.testing;

test "wavsheet: the addresses read hex, the first key is the octave's C" {
    try t.expectEqual(Ins{ .kind = .d, .num = 1 }, parseIns("D01").?);
    try t.expectEqual(Ins{ .kind = .p, .num = 0x7F }, parseIns("p7f").?);
    try t.expectEqual(@as(?Ins, null), parseIns("X01"));
    try t.expectEqual(@as(?Ins, null), parseIns("D00"));
    try t.expectEqual(@as(u8, 37), firstSw(3));
    var nb: [3]u8 = undefined;
    try t.expectEqualStrings("C-4", noteName(37, &nb)); // the grid's spelling of the piano's C
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("BASS C-4 32x1-8+1-4.wav", defaultName(&buf, "BASS ", .{
        .ins = .{ .kind = .d, .num = 1 }, .notes = 32, .len = .eighth, .tail = .quarter,
    }));
}

test "wavsheet: the one write - normalize, mono, and the M8's cue at every slice start" {
    const gpa = t.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(root);
    const pa = try std.fs.path.join(gpa, &.{ root, "plain.wav" });
    defer gpa.free(pa);
    const pm = try std.fs.path.join(gpa, &.{ root, "m8.wav" });
    defer gpa.free(pm);
    // three slices of four frames, stereo: L = 0.25 everywhere, R = -0.5
    var data: [3 * 4 * 2]f32 = undefined;
    for (0..12) |f| {
        data[f * 2] = 0.25;
        data[f * 2 + 1] = -0.5;
    }
    const keep = data;
    // no markers: the plain file, the reader's own frames
    var s0 = savefile.Save.init(gpa);
    defer s0.deinit();
    const g0 = try writeData(&s0, &data, 44100, .{ .slices = 3, .slice_frames = 4 }, pa);
    try t.expectEqual(@as(f32, 1), g0);
    try t.expectEqualSlices(f32, &keep, &data); // the rendered sheet is not touched
    const plain = try std.fs.cwd().readFileAlloc(gpa, pa, 1 << 20);
    defer gpa.free(plain);
    try t.expectEqual(@as(usize, 44 + 12 * 2 * 2), plain.len);
    var pts: [8]u32 = undefined;
    try t.expectEqual(@as(usize, 0), duet.audio.wav.cuePoints(plain, &pts));
    // normalize + mono + markers: one gain to −1 dBFS on the peak, the
    // fold, and a `cue ` point at 0, 4, 8 past the data
    var s1 = savefile.Save.init(gpa);
    defer s1.deinit();
    const g1 = try writeData(&s1, &data, 44100, .{
        .normalize = true, .mono = true, .markers = true, .slices = 3, .slice_frames = 4,
    }, pm);
    try t.expectApproxEqAbs(NORM_TARGET / 0.5, g1, 1e-6);
    const m8 = try std.fs.cwd().readFileAlloc(gpa, pm, 1 << 20);
    defer gpa.free(m8);
    try t.expectEqual(@as(usize, 44 + 12 * 2 + duet.audio.wav.cueChunkLen(3)), m8.len);
    try t.expectEqual(@as(u32, @intCast(m8.len - 8)), std.mem.readInt(u32, m8[4..8], .little));
    try t.expectEqual(@as(usize, 3), duet.audio.wav.cuePoints(m8, &pts));
    try t.expectEqualSlices(u32, &.{ 0, 4, 8 }, pts[0..3]);
    var w = try duet.audio.wav.read(gpa, m8);
    defer w.deinit(gpa);
    try t.expectEqual(@as(u8, 1), w.channels);
    try t.expectEqual(@as(usize, 12), w.frames.len);
    // (0.25 - 0.5) / 2 * 1.782 = -0.2228 of full scale
    try t.expectEqual(duet.audio.wav.pcm16(-0.125 * g1), w.frames[5]);
}
