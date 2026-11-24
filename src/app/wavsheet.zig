//! THE WAV SHEET, the app's half (XXXI — `plans/XXXI.md`): what the CLI
//! (`--wav-sheet`) and the dialog share. Turns an instrument address
//! (`P01`, `I01`, `S01`, `D01`, `K01`) into the target the piano would
//! play, a note value into frames at the song's tempo, and the library
//! Job's slices into the file — normalized and folded to mono on request,
//! 16-bit PCM. The library renders; this side owns the file.

const std = @import("std");
const duet = @import("duet");
const wavfile = @import("wavfile.zig");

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
    notes: u8 = 16,
    len: sheet.Value = .eighth,
    tail: sheet.Value = .none,
    /// the jam octave: the first key is its C
    oct: u8 = 3,
    mixer: bool = true,
    rate: u32 = 44100,
    mono: bool = false,
    normalize: bool = false,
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

/// Render the sheet and write it. The slices are collected (normalize
/// needs the whole), then normalized (one gain, −1 dBFS), folded to mono
/// if asked, and written 16-bit PCM.
pub fn write(gpa: std.mem.Allocator, song: *const Song, opts: Opts, path: []const u8) !Result {
    const target = try targetFor(song, opts.ins, opts.slot);
    const row = rowFrames(song, opts.rate);
    var mem = wavfile.MemSink{ .gpa = gpa };
    defer mem.deinit();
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
    const data = mem.data.items;
    var gain: f32 = 1;
    if (opts.normalize) {
        gain = sheet.normalizeGain(data, 0.891); // −1 dBFS
        for (data) |*x| x.* *= gain;
    }
    const out: []f32 = if (opts.mono) sheet.toMono(data) else data;
    var w = try wavfile.streamBegin(path, opts.rate, .pcm16, if (opts.mono) 1 else 2);
    errdefer w.discard();
    try w.append(out);
    try w.finish();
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
