//! Impulse Tracker structures — in-memory model + display helpers.
//!
//! Format reference: ITTECH.TXT. schismtracker/OpenMPT are used as
//! behavioral oracles only (docs/RESEARCH-NOTES.md has the landmark map).

const std = @import("std");

// --------------------------------------------------------------- notes
// Cell.note: 0 = empty, 1..120 = C-0..B-9 (file value + 1), then:
pub const NOTE_FADE: u8 = 253; // ~~~
pub const NOTE_CUT: u8 = 254; // ^^^
pub const NOTE_OFF: u8 = 255; // ===

pub const VolCmd = enum(u8) {
    none,
    vol, // 0-64
    pan, // 0-64
    fine_vol_up, // a
    fine_vol_down, // b
    vol_slide_up, // c
    vol_slide_down, // d
    porta_down, // e
    porta_up, // f
    tone_porta, // g (table index 0-9)
    vibrato, // h (depth)
};

pub const Cell = struct {
    note: u8 = 0,
    ins: u8 = 0, // 0 = empty, 1-based
    volcmd: VolCmd = .none,
    volparam: u8 = 0,
    fx: u8 = 0, // 0 = none, 1..26 = A..Z
    fxparam: u8 = 0,

    pub fn isEmpty(self: Cell) bool {
        return self.note == 0 and self.ins == 0 and self.volcmd == .none and self.fx == 0;
    }
};

pub const MAX_CHANNELS: usize = 64;

pub const Pattern = struct {
    rows: u16,
    /// rows * 64, row-major: cells[row * 64 + chan]
    cells: []Cell,

    pub fn at(self: *const Pattern, row: usize, chan: usize) Cell {
        return self.cells[row * MAX_CHANNELS + chan];
    }
};

// -------------------------------------------------------------- sample
pub const SampleFlags = struct {
    has_data: bool = false,
    bits16: bool = false,
    stereo: bool = false,
    compressed: bool = false,
    it215: bool = false, // compression variant (cvt bit 2)
    loop: bool = false,
    sustain: bool = false,
    pingpong: bool = false,
    pingpong_sus: bool = false,
};

pub const Sample = struct {
    name: []const u8 = "",
    filename: []const u8 = "",
    global_vol: u8 = 64, // 0-64
    vol: u8 = 64, // default volume 0-64
    default_pan: u8 = 0, // bit7 = use pan
    flags: SampleFlags = .{},
    length: u32 = 0, // in sample frames
    loop_begin: u32 = 0,
    loop_end: u32 = 0,
    c5speed: u32 = 8363,
    sus_begin: u32 = 0,
    sus_end: u32 = 0,
    vib_speed: u8 = 0,
    vib_depth: u8 = 0,
    vib_rate: u8 = 0, // sweep
    vib_type: u8 = 0,
    channels: u8 = 1,
    /// interleaved i16 frames (8-bit sources are scaled <<8), len = length*channels
    data: []i16 = &.{},
};

// ---------------------------------------------------------- instrument
pub const Envelope = struct {
    pub const Node = struct { value: i8 = 0, tick: u16 = 0 };
    on: bool = false,
    loop: bool = false,
    sustain: bool = false,
    carry: bool = false,
    filter: bool = false, // pitch envelope doubles as filter env
    nodes: u8 = 0,
    loop_begin: u8 = 0,
    loop_end: u8 = 0,
    sus_begin: u8 = 0,
    sus_end: u8 = 0,
    points: [25]Node = @splat(.{}),
};

pub const NoteMapEntry = struct { note: u8 = 0, sample: u8 = 0 };

pub const Instrument = struct {
    name: []const u8 = "",
    filename: []const u8 = "",
    nna: u8 = 0, // 0 cut, 1 continue, 2 off, 3 fade
    dct: u8 = 0, // 0 off, 1 note, 2 sample, 3 instrument
    dca: u8 = 0, // 0 cut, 1 off, 2 fade
    /// normalized: file value <<5 (2.x) / <<6 (1.x), like schism
    fadeout: u32 = 0,
    pps: i8 = 0, // pitch-pan separation
    ppc: u8 = 60, // pitch-pan center
    global_vol: u8 = 128, // 0-128
    default_pan: u8 = 32 | 128, // bit7 SET = don't use
    rand_vol: u8 = 0,
    rand_pan: u8 = 0,
    filter_cutoff: u8 = 0, // bit7 = enabled
    filter_resonance: u8 = 0,
    midi_chan: u8 = 0,
    midi_prog: u8 = 0,
    midi_bank: u16 = 0,
    /// note map: for played note n (0..119) -> {note to use (0..119), sample (1-based, 0=none)}
    note_map: [120]NoteMapEntry = @splat(.{}),
    vol_env: Envelope = .{},
    pan_env: Envelope = .{},
    pitch_env: Envelope = .{},
};

// -------------------------------------------------------------- module
pub const Flags = struct {
    stereo: bool = false,
    vol0_mix: bool = false,
    instruments: bool = false, // instrument mode vs sample mode
    linear_slides: bool = false,
    old_effects: bool = false,
    compat_gxx: bool = false,
    midi_pitch: bool = false,
    embedded_midi: bool = false,
};

pub const Module = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,

    name: []const u8 = "",
    cwtv: u16 = 0, // created-with tracker version
    cmwt: u16 = 0, // compatible-with version
    flags: Flags = .{},
    global_vol: u8 = 128, // 0-128
    mix_vol: u8 = 48, // 0-128
    speed: u8 = 6,
    tempo: u8 = 125,
    pan_sep: u8 = 128,
    pwd: u8 = 0,
    chan_pan: [MAX_CHANNELS]u8 = @splat(32),
    chan_vol: [MAX_CHANNELS]u8 = @splat(64),
    orders: []u8 = &.{}, // 0xFE = skip (+++), 0xFF = end (---)
    patterns: []Pattern = &.{},
    samples: []Sample = &.{},
    instruments: []Instrument = &.{},
    message: []const u8 = "",

    pub fn deinit(self: *Module) void {
        const gpa = self.gpa;
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// A fresh, playable, saveable song: sample mode, stereo + linear
    /// slides, one empty 64-row pattern, orderlist [00, ---]. Owned
    /// exactly like a loaded module (heap + arena, deinit destroys).
    pub fn createEmpty(gpa: std.mem.Allocator, name: []const u8) !*Module {
        const mod = try gpa.create(Module);
        errdefer gpa.destroy(mod);
        mod.* = .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
        errdefer mod.arena.deinit();
        const a = mod.arena.allocator();
        mod.name = try a.dupe(u8, name);
        mod.cwtv = 0x0214;
        mod.cmwt = 0x0200;
        mod.flags = .{ .stereo = true, .linear_slides = true };
        mod.orders = try a.dupe(u8, &[_]u8{ 0, 0xFF });
        const cells = try a.alloc(Cell, 64 * MAX_CHANNELS);
        @memset(cells, .{});
        const pats = try a.alloc(Pattern, 1);
        pats[0] = .{ .rows = 64, .cells = cells };
        mod.patterns = pats;
        return mod;
    }

    /// Append PCM as a new sample slot (module surgery — only call with
    /// the audio graph torn down). Returns the 1-based sample number.
    pub fn appendSample(
        self: *Module,
        name_str: []const u8,
        filename: []const u8,
        rate: u32,
        channels: u8,
        frames: []const i16,
    ) !u8 {
        if (self.samples.len >= 99) return error.TooManySamples; // IT's P## ceiling
        if (channels == 0 or channels > 2 or frames.len % channels != 0 or frames.len == 0)
            return error.BadSample;
        const a = self.arena.allocator();
        const list = try a.alloc(Sample, self.samples.len + 1);
        @memcpy(list[0..self.samples.len], self.samples);
        list[self.samples.len] = .{
            .name = try a.dupe(u8, name_str),
            .filename = try a.dupe(u8, filename),
            .flags = .{ .has_data = true, .bits16 = true, .stereo = channels == 2 },
            .length = @intCast(frames.len / channels),
            .c5speed = rate,
            .channels = channels,
            .data = try a.dupe(i16, frames),
        };
        self.samples = list; // old slice stays in the arena until deinit
        return @intCast(list.len);
    }

    /// Another slot carrying the same PCM and the same settings (module
    /// surgery — only call with the audio graph torn down, since voices
    /// point INTO the sample slice). Returns the new 1-based number.
    pub fn duplicateSample(self: *Module, idx: usize) !u8 {
        if (idx >= self.samples.len) return error.BadSample;
        if (self.samples.len >= 99) return error.TooManySamples;
        const a = self.arena.allocator();
        const list = try a.alloc(Sample, self.samples.len + 1);
        @memcpy(list[0..self.samples.len], self.samples);
        var copy = self.samples[idx];
        copy.name = try a.dupe(u8, self.samples[idx].name);
        copy.filename = try a.dupe(u8, self.samples[idx].filename);
        copy.data = try a.dupe(i16, self.samples[idx].data);
        list[self.samples.len] = copy;
        self.samples = list; // old slice stays in the arena until deinit
        return @intCast(list.len);
    }

    /// Drop a sample slot (same surgery rules). The CALLER renumbers the
    /// references first — the 1-based slot number is what a sample-mode
    /// cell's ins byte and an instrument's note map both store, so a
    /// silent removal would repoint half a song.
    pub fn removeSample(self: *Module, idx: usize) !void {
        if (idx >= self.samples.len) return error.BadSample;
        const a = self.arena.allocator();
        const list = try a.alloc(Sample, self.samples.len - 1);
        @memcpy(list[0..idx], self.samples[0..idx]);
        @memcpy(list[idx..], self.samples[idx + 1 ..]);
        self.samples = list;
    }

    /// Resize a pattern in place (module surgery — audio graph torn
    /// down). Rows beyond the new length are dropped; new rows arrive
    /// empty. The old cell slice stays in the arena until deinit.
    pub fn resizePattern(self: *Module, idx: usize, rows: u16) !void {
        if (idx >= self.patterns.len or rows == 0) return error.BadPattern;
        const pat = &self.patterns[idx];
        if (pat.rows == rows) return;
        const a = self.arena.allocator();
        const cells = try a.alloc(Cell, @as(usize, rows) * MAX_CHANNELS);
        @memset(cells, .{});
        const keep: usize = @min(pat.rows, rows);
        @memcpy(
            cells[0 .. keep * MAX_CHANNELS],
            pat.cells[0 .. keep * MAX_CHANNELS],
        );
        pat.* = .{ .rows = rows, .cells = cells };
    }

    /// Highest channel with any pattern content, +1 (min 4, max 64).
    pub fn usedChannels(self: *const Module) usize {
        var max_chan: usize = 0;
        var any = false;
        for (self.patterns) |*pat| {
            var row: usize = 0;
            while (row < pat.rows) : (row += 1) {
                var chan: usize = 0;
                while (chan < MAX_CHANNELS) : (chan += 1) {
                    if (!pat.at(row, chan).isEmpty()) {
                        any = true;
                        if (chan > max_chan) max_chan = chan;
                    }
                }
            }
        }
        return if (any) @max(max_chan + 1, 4) else 4;
    }
};

// ------------------------------------------------------ display helpers

const NOTE_NAMES = "C-C#D-D#E-F-F#G-G#A-A#B-";

/// note must be != 0; returns 3 chars into out.
pub fn noteText(note: u8, out: *[3]u8) []const u8 {
    switch (note) {
        NOTE_OFF => out.* = "===".*,
        NOTE_CUT => out.* = "^^^".*,
        NOTE_FADE => out.* = "~~~".*,
        1...120 => {
            const n = note - 1;
            const semi = @as(usize, n % 12);
            out[0] = NOTE_NAMES[semi * 2];
            out[1] = NOTE_NAMES[semi * 2 + 1];
            out[2] = '0' + @as(u8, @intCast(n / 12));
        },
        else => out.* = "???".*,
    }
    return out;
}

/// volcmd must be != .none; returns 3 chars into out.
pub fn volText(volcmd: VolCmd, param: u8, out: *[3]u8) []const u8 {
    const letter: u8 = switch (volcmd) {
        .none => ' ',
        .vol => 'v',
        .pan => 'p',
        .fine_vol_up => 'a',
        .fine_vol_down => 'b',
        .vol_slide_up => 'c',
        .vol_slide_down => 'd',
        .porta_down => 'e',
        .porta_up => 'f',
        .tone_porta => 'g',
        .vibrato => 'h',
    };
    out[0] = letter;
    out[1] = '0' + @as(u8, @intCast(@min(param, 99) / 10));
    out[2] = '0' + @as(u8, @intCast(param % 10));
    return out;
}

/// fx must be != 0; returns 3 chars into out ("A08" style).
pub fn fxText(fx: u8, param: u8, out: *[3]u8) []const u8 {
    const HEX = "0123456789ABCDEF";
    out[0] = if (fx >= 1 and fx <= 26) 'A' + fx - 1 else '?';
    out[1] = HEX[param >> 4];
    out[2] = HEX[param & 15];
    return out;
}
