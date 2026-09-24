//! .it loader — parses an Impulse Tracker module from a byte slice.
//!
//! All reads are bounds-checked; a corrupt file yields an error, never UB.
//! Everything the module owns lives in its arena (Module.deinit frees all).

const std = @import("std");
const itf = @import("format.zig");

pub const Error = error{
    NotAnItFile,
    UnexpectedEof,
    Corrupt,
    OutOfMemory,
};

const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    fn need(self: *const Reader, n: usize) Error!void {
        if (self.pos + n > self.buf.len) return error.UnexpectedEof;
    }
    fn byte(self: *Reader) Error!u8 {
        try self.need(1);
        defer self.pos += 1;
        return self.buf[self.pos];
    }
    fn u16le(self: *Reader) Error!u16 {
        try self.need(2);
        defer self.pos += 2;
        return std.mem.readInt(u16, self.buf[self.pos..][0..2], .little);
    }
    fn u32le(self: *Reader) Error!u32 {
        try self.need(4);
        defer self.pos += 4;
        return std.mem.readInt(u32, self.buf[self.pos..][0..4], .little);
    }
    fn bytes(self: *Reader, n: usize) Error![]const u8 {
        try self.need(n);
        defer self.pos += n;
        return self.buf[self.pos..][0..n];
    }
    fn seek(self: *Reader, pos: usize) Error!void {
        if (pos > self.buf.len) return error.UnexpectedEof;
        self.pos = pos;
    }
    fn skip(self: *Reader, n: usize) Error!void {
        try self.need(n);
        self.pos += n;
    }
};

/// Copy a fixed-size name field: NULs become spaces, right side trimmed.
fn dupName(a: std.mem.Allocator, raw: []const u8) Error![]const u8 {
    var tmp: [64]u8 = undefined;
    const n = @min(raw.len, tmp.len);
    for (raw[0..n], 0..) |ch, i| tmp[i] = if (ch == 0) ' ' else ch;
    const trimmed = std.mem.trimRight(u8, tmp[0..n], " ");
    return a.dupe(u8, trimmed);
}

pub fn load(gpa: std.mem.Allocator, data: []const u8) Error!*itf.Module {
    const mod = try gpa.create(itf.Module);
    errdefer gpa.destroy(mod);
    mod.* = .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
    errdefer mod.arena.deinit();
    const a = mod.arena.allocator();

    var r = Reader{ .buf = data };

    // ------------------------------------------------------------ header
    const magic = try r.bytes(4);
    if (!std.mem.eql(u8, magic, "IMPM")) return error.NotAnItFile;

    mod.name = try dupName(a, try r.bytes(26));
    // pattern row highlight (PHiligt): minor, major. Kept VERBATIM
    // since XII — including a zero, which plenty of files carry and
    // which must survive the resave. `beatRows`/`barRows` are where the
    // fallback lives, so the bytes stay the file's and the ladder still
    // has a rung it can step.
    mod.hilight_minor = try r.byte();
    mod.hilight_major = try r.byte();
    const ordnum = try r.u16le();
    const insnum = try r.u16le();
    const smpnum = try r.u16le();
    const patnum = try r.u16le();
    mod.cwtv = try r.u16le();
    mod.cmwt = try r.u16le();
    const flags = try r.u16le();
    const special = try r.u16le();
    mod.global_vol = @min(try r.byte(), 128);
    mod.mix_vol = @min(try r.byte(), 128);
    const speed = try r.byte();
    mod.speed = if (speed != 0) speed else 6;
    mod.tempo = @max(try r.byte(), 31);
    mod.pan_sep = try r.byte();
    mod.pwd = try r.byte();
    const msg_len = try r.u16le();
    const msg_off = try r.u32le();
    try r.skip(4); // reserved

    mod.flags = .{
        .stereo = flags & 1 != 0,
        .vol0_mix = flags & 2 != 0,
        .instruments = flags & 4 != 0,
        .linear_slides = flags & 8 != 0,
        .old_effects = flags & 16 != 0,
        .compat_gxx = flags & 32 != 0,
        .midi_pitch = flags & 64 != 0,
        .embedded_midi = flags & 128 != 0,
    };

    const chnpan = try r.bytes(64);
    const chnvol = try r.bytes(64);
    @memcpy(&mod.chan_pan, chnpan);
    @memcpy(&mod.chan_vol, chnvol);

    // sanity caps against absurd allocations from corrupt counts
    if (ordnum > 257 or insnum > 256 or smpnum > 256 or patnum > 256)
        return error.Corrupt;

    // full-capacity buffer, so the editor can insert/delete without ever
    // moving the pointer the audio thread walks (format.zig ORDERS_CAP)
    try mod.initOrders(try r.bytes(ordnum));

    const ins_para = try a.alloc(u32, insnum);
    const smp_para = try a.alloc(u32, smpnum);
    const pat_para = try a.alloc(u32, patnum);
    for (ins_para) |*p| p.* = try r.u32le();
    for (smp_para) |*p| p.* = try r.u32le();
    for (pat_para) |*p| p.* = try r.u32le();

    // ----------------------------------------- embedded MIDI configuration
    // (s164, XXVII.e) ITTECH.TXT: header Flags bit 7 "Request embedded
    // MIDI configuration", Special bit 3 "MIDI configuration embedded".
    // The block follows the parapointers and, when Special bit 1 is set,
    // the edit history (`u16 count` + 8 x count). Read on EITHER bit —
    // openmpt's Load_it.cpp and schism's fmt/it.c agree, and the eight
    // real modules that carry one set both. A history that would run
    // past the first parapointer is not one (openmpt: old Schism set the
    // bit and wrote nothing), and a block cut short is no block.
    if (flags & 128 != 0 or special & 8 != 0) blk: {
        var min_para: usize = data.len;
        for ([_][]const u32{ ins_para, smp_para, pat_para }) |tbl| {
            for (tbl) |p| if (p != 0) {
                min_para = @min(min_para, p);
            };
        }
        const at = r.pos;
        if (special & 2 != 0) {
            const n = r.u16le() catch break :blk;
            if (r.pos + @as(usize, n) * 8 <= min_para) {
                r.skip(@as(usize, n) * 8) catch break :blk;
            } else r.pos = at;
        }
        const raw = r.bytes(itf.MIDI_CFG_LEN) catch break :blk;
        mod.midi_cfg = try a.dupe(u8, raw);
    }

    // ----------------------------------------------------------- message
    if (special & 1 != 0 and msg_len > 0 and msg_off != 0) blk: {
        r.seek(msg_off) catch break :blk;
        const raw = r.bytes(msg_len) catch break :blk;
        const msg = try a.dupe(u8, raw);
        for (msg) |*ch| {
            if (ch.* == '\r') ch.* = '\n';
        }
        mod.message = std.mem.trimRight(u8, msg, "\x00");
    }

    // -------------------------------------------------------- instruments
    // THE SLOT LAW (M27): the WHOLE address space, born blank; the file
    // says only which of them it filled in.
    try mod.initInstruments(&.{});
    for (mod.instruments[0..@min(insnum, mod.instruments.len)], ins_para) |*ins, para| {
        if (para == 0) continue;
        ins.* = .{};
        try r.seek(para);
        if (mod.cmwt >= 0x0200) {
            try loadInstrument(a, &r, ins);
        } else {
            try loadInstrumentOld(a, &r, ins);
        }
    }

    // ------------------------------------------------------------ samples
    try mod.initSamples(&.{});
    for (mod.samples[0..@min(smpnum, mod.samples.len)], smp_para) |*smp, para| {
        if (para == 0) continue;
        smp.* = .{};
        try r.seek(para);
        try loadSample(a, &r, smp, mod.cwtv);
    }

    // ----------------------------------------------------------- patterns
    // THE SLOT LAW (M27): `initPatterns` installs the WHOLE address
    // space, every slot born empty on the shared silence. The file only
    // says which of them it filled in — the rest were always there, and
    // an untouched one costs 24 bytes of table and no cells at all.
    try mod.initPatterns(&.{});
    // THE DECLARED SPAN (C5a): how many the file HAD, which the slot law
    // cannot re-derive afterwards — every slot exists, and a declared
    // pattern left empty is indistinguishable from one that was never
    // there unless the count is kept. The transport reads it through
    // `patternSpan()` to decide whether an order names a pattern at all.
    mod.declared_patterns = patnum;
    for (mod.patterns[0..@min(patnum, mod.patterns.len)], pat_para) |*pat, para| {
        // parapointer 0 = an empty 64-row pattern, which is exactly what
        // the slot already is — leave it borrowing the shared block
        if (para == 0) continue;
        try r.seek(para);
        const packed_len = try r.u16le();
        const rows = try r.u16le();
        if (rows == 0 or rows > itf.ROWS_MAX) return error.Corrupt;
        try r.skip(4);
        const packed_data = try r.bytes(packed_len);
        pat.* = try loadPattern(a, packed_data, rows);
    }

    return mod;
}

// ------------------------------------------------------------- patterns

fn mapNote(raw: u8) u8 {
    return switch (raw) {
        0...119 => raw + 1,
        itf.NOTE_CUT, itf.NOTE_OFF => raw,
        else => itf.NOTE_FADE, // 120..253 all read as note fade
    };
}

const VolImport = struct { cmd: itf.VolCmd, param: u8 };

/// Volume-column byte -> (command, param), per ITTECH ranges.
fn importVol(v: u8) VolImport {
    return switch (v) {
        0...64 => .{ .cmd = .vol, .param = v },
        65...74 => .{ .cmd = .fine_vol_up, .param = v - 65 },
        75...84 => .{ .cmd = .fine_vol_down, .param = v - 75 },
        85...94 => .{ .cmd = .vol_slide_up, .param = v - 85 },
        95...104 => .{ .cmd = .vol_slide_down, .param = v - 95 },
        105...114 => .{ .cmd = .porta_down, .param = v - 105 },
        115...124 => .{ .cmd = .porta_up, .param = v - 115 },
        128...192 => .{ .cmd = .pan, .param = v - 128 },
        193...202 => .{ .cmd = .tone_porta, .param = v - 193 },
        203...212 => .{ .cmd = .vibrato, .param = v - 203 },
        else => .{ .cmd = .none, .param = 0 },
    };
}

fn loadPattern(a: std.mem.Allocator, packed_data: []const u8, rows: u16) Error!itf.Pattern {
    const cells = try a.alloc(itf.Cell, @as(usize, rows) * itf.MAX_CHANNELS);
    @memset(cells, .{});

    var last_mask: [64]u8 = @splat(0);
    var last_note: [64]u8 = @splat(0);
    var last_ins: [64]u8 = @splat(0);
    var last_vol: [64]u8 = @splat(255);
    var last_fx: [64]u8 = @splat(0);
    var last_param: [64]u8 = @splat(0);

    var r = Reader{ .buf = packed_data };
    var row: usize = 0;
    while (row < rows) {
        const b = r.byte() catch break; // packed data may end exactly at last row
        if (b == 0) {
            row += 1;
            continue;
        }
        const chan: usize = (b - 1) & 63;
        var mask = last_mask[chan];
        if (b & 0x80 != 0) {
            mask = try r.byte();
            last_mask[chan] = mask;
        }
        const cell = &cells[row * itf.MAX_CHANNELS + chan];

        if (mask & 1 != 0) {
            const raw = try r.byte();
            last_note[chan] = raw;
            cell.note = mapNote(raw);
        }
        if (mask & 16 != 0) cell.note = mapNote(last_note[chan]);

        if (mask & 2 != 0) {
            const ins = try r.byte();
            last_ins[chan] = ins;
            cell.ins = ins;
        }
        if (mask & 32 != 0) cell.ins = last_ins[chan];

        if (mask & 4 != 0) {
            const v = try r.byte();
            last_vol[chan] = v;
            const vi = importVol(v);
            cell.volcmd = vi.cmd;
            cell.volparam = vi.param;
        }
        if (mask & 64 != 0) {
            const vi = importVol(last_vol[chan]);
            cell.volcmd = vi.cmd;
            cell.volparam = vi.param;
        }

        if (mask & 8 != 0) {
            const cmd = try r.byte();
            const param = try r.byte();
            last_fx[chan] = cmd & 0x1f;
            last_param[chan] = param;
            cell.fx = cmd & 0x1f;
            cell.fxparam = param;
        }
        if (mask & 128 != 0) {
            cell.fx = last_fx[chan];
            cell.fxparam = last_param[chan];
        }
        // canonicalize: a parameter without a command is dead editor
        // residue (the player never reads fxparam when fx == 0) — drop
        // it so cells are canonical and the writer round-trips
        if (cell.fx == 0) cell.fxparam = 0;
    }

    return .{ .rows = rows, .cells = cells };
}

// -------------------------------------------------------------- samples

fn loadSample(a: std.mem.Allocator, r: *Reader, smp: *itf.Sample, cwtv: u16) Error!void {
    const magic = try r.bytes(4);
    if (!std.mem.eql(u8, magic, "IMPS")) return error.Corrupt;

    smp.filename = try dupName(a, try r.bytes(12));
    try r.skip(1);
    smp.global_vol = @min(try r.byte(), 64);
    const flg = try r.byte();
    smp.vol = @min(try r.byte(), 64);
    smp.name = try dupName(a, try r.bytes(26));
    const cvt = try r.byte();
    smp.default_pan = try r.byte();
    smp.length = try r.u32le();
    smp.loop_begin = try r.u32le();
    smp.loop_end = try r.u32le();
    smp.c5speed = try r.u32le();
    smp.sus_begin = try r.u32le();
    smp.sus_end = try r.u32le();
    const sample_ptr = try r.u32le();
    smp.vib_speed = try r.byte();
    smp.vib_depth = try r.byte();
    smp.vib_rate = try r.byte();
    smp.vib_type = try r.byte();

    var stereo = flg & 4 != 0;
    if (cwtv < 0x0214) stereo = false; // pre-2.14 files can't be stereo
    smp.flags = .{
        .has_data = flg & 1 != 0,
        .bits16 = flg & 2 != 0,
        .stereo = stereo,
        .compressed = flg & 8 != 0,
        .it215 = (flg & 8 != 0) and (cvt & 4 != 0),
        .loop = flg & 16 != 0,
        .sustain = flg & 32 != 0,
        .pingpong = flg & 64 != 0,
        .pingpong_sus = flg & 128 != 0,
    };
    smp.channels = if (stereo) 2 else 1;

    // sanity: clamp loops into range
    if (smp.loop_end > smp.length) smp.loop_end = smp.length;
    if (smp.loop_begin >= smp.loop_end) smp.flags.loop = false;
    if (smp.sus_end > smp.length) smp.sus_end = smp.length;
    if (smp.sus_begin >= smp.sus_end) smp.flags.sustain = false;

    if (!smp.flags.has_data or smp.length == 0 or sample_ptr == 0) {
        smp.length = 0;
        return;
    }
    if (smp.length > 64 << 20) return error.Corrupt; // 64M frames cap

    try r.seek(sample_ptr);
    const nch: usize = smp.channels;
    smp.data = try a.alloc(i16, @as(usize, smp.length) * nch);

    if (smp.flags.compressed) {
        // Compressed stereo = two full streams, left then right.
        var ch: usize = 0;
        while (ch < nch) : (ch += 1) {
            if (smp.flags.bits16) {
                try decompress16(r, smp.data[ch..], nch, smp.length, smp.flags.it215);
            } else {
                try decompress8(r, smp.data[ch..], nch, smp.length, smp.flags.it215);
            }
        }
    } else {
        // Uncompressed stereo is stored separated: all left, then all right.
        const signed = cvt & 1 != 0;
        const delta = cvt & 4 != 0;
        var ch: usize = 0;
        while (ch < nch) : (ch += 1) {
            try readPcm(r, smp.data[ch..], nch, smp.length, smp.flags.bits16, signed, delta);
        }
    }
}

fn readPcm(
    r: *Reader,
    out: []i16, // strided view starting at channel offset
    stride: usize,
    frames: u32,
    bits16: bool,
    signed: bool,
    delta: bool,
) Error!void {
    var acc16: i16 = 0;
    var acc8: i8 = 0;
    var i: usize = 0;
    while (i < frames) : (i += 1) {
        var v: i16 = undefined;
        if (bits16) {
            const raw = try r.u16le();
            if (delta) {
                acc16 +%= @bitCast(raw);
                v = acc16;
            } else if (signed) {
                v = @bitCast(raw);
            } else {
                v = @bitCast(raw ^ 0x8000);
            }
        } else {
            const raw = try r.byte();
            if (delta) {
                acc8 +%= @bitCast(raw);
                v = @as(i16, acc8) << 8;
            } else if (signed) {
                v = @as(i16, @as(i8, @bitCast(raw))) << 8;
            } else {
                v = @as(i16, @as(i8, @bitCast(raw ^ 0x80))) << 8;
            }
        }
        out[i * stride] = v;
    }
}

// ------------------------------------------- IT214/IT215 decompression
// Algorithm per the known format (itsex/schism lineage): per 0x8000-byte
// block: u16 packed length, then an LSB-first bitstream; adaptive bit
// width with three escape mechanisms; two integrator passes (d1, d2);
// IT215 outputs d2, IT214 outputs d1.

const BitReader = struct {
    buf: []const u8,
    pos: usize = 0,
    bitbuf: u32 = 0,
    bits: u5 = 0,

    fn read(self: *BitReader, n: u5) Error!u32 {
        while (self.bits < n) {
            if (self.pos >= self.buf.len) return error.UnexpectedEof;
            self.bitbuf |= @as(u32, self.buf[self.pos]) << self.bits;
            self.pos += 1;
            self.bits += 8;
        }
        const mask: u32 = if (n == 32) 0xFFFF_FFFF else (@as(u32, 1) << n) - 1;
        const v = self.bitbuf & mask;
        self.bitbuf >>= n;
        self.bits -= n;
        return v;
    }
};

fn signExtend(v: u32, width: u5) i32 {
    const shift: u5 = @intCast(32 - @as(u6, width));
    return @as(i32, @bitCast(v << shift)) >> shift;
}

fn decompress8(r: *Reader, out: []i16, stride: usize, frames: u32, it215: bool) Error!void {
    var written: usize = 0;
    while (written < frames) {
        const blk_bytes = try r.u16le();
        var br = BitReader{ .buf = try r.bytes(blk_bytes) };
        const blk_samples: usize = @min(@as(usize, 0x8000), frames - written);

        var width: u5 = 9;
        var d1: i8 = 0;
        var d2: i8 = 0;
        var n: usize = 0;
        while (n < blk_samples) {
            const v = try br.read(width);
            if (width < 7) {
                // method A: escape value = topmost
                if (v == @as(u32, 1) << (width - 1)) {
                    const w = try br.read(3) + 1;
                    width = @intCast(if (w < width) w else w + 1);
                    if (width > 9) return error.Corrupt;
                    continue;
                }
            } else if (width < 9) {
                // method B: border zone
                const border = (@as(u32, 0xFF) >> @intCast(9 - @as(u6, width))) - 4;
                if (v > border and v <= border + 8) {
                    const w = v - border;
                    width = @intCast(if (w < width) w else w + 1);
                    if (width > 9) return error.Corrupt;
                    continue;
                }
            } else {
                // method C: bit 8 set -> low byte + 1 is the new width
                if (v & 0x100 != 0) {
                    const w = (v + 1) & 0xFF;
                    if (w == 0 or w > 9) return error.Corrupt;
                    width = @intCast(w);
                    continue;
                }
            }
            const sv = signExtend(v, width);
            d1 +%= @truncate(sv);
            d2 +%= d1;
            out[(written + n) * stride] = @as(i16, if (it215) d2 else d1) << 8;
            n += 1;
        }
        written += blk_samples;
    }
}

fn decompress16(r: *Reader, out: []i16, stride: usize, frames: u32, it215: bool) Error!void {
    var written: usize = 0;
    while (written < frames) {
        const blk_bytes = try r.u16le();
        var br = BitReader{ .buf = try r.bytes(blk_bytes) };
        const blk_samples: usize = @min(@as(usize, 0x4000), frames - written);

        var width: u5 = 17;
        var d1: i16 = 0;
        var d2: i16 = 0;
        var n: usize = 0;
        while (n < blk_samples) {
            const v = try br.read(width);
            if (width < 7) {
                if (v == @as(u32, 1) << (width - 1)) {
                    const w = try br.read(4) + 1;
                    width = @intCast(if (w < width) w else w + 1);
                    if (width > 17) return error.Corrupt;
                    continue;
                }
            } else if (width < 17) {
                const border = (@as(u32, 0xFFFF) >> @intCast(17 - @as(u6, width))) - 8;
                if (v > border and v <= border + 16) {
                    const w = v - border;
                    width = @intCast(if (w < width) w else w + 1);
                    if (width > 17) return error.Corrupt;
                    continue;
                }
            } else {
                if (v & 0x10000 != 0) {
                    const w = (v + 1) & 0xFF;
                    if (w == 0 or w > 17) return error.Corrupt;
                    width = @intCast(w);
                    continue;
                }
            }
            const sv = signExtend(v, width);
            d1 +%= @truncate(sv);
            d2 +%= d1;
            out[(written + n) * stride] = if (it215) d2 else d1;
            n += 1;
        }
        written += blk_samples;
    }
}

// ---------------------------------------------------------- instruments

fn loadEnvelope(r: *Reader, env: *itf.Envelope) Error!void {
    const flg = try r.byte();
    env.on = flg & 1 != 0;
    env.loop = flg & 2 != 0;
    env.sustain = flg & 4 != 0;
    env.carry = flg & 8 != 0;
    env.filter = flg & 128 != 0;
    env.nodes = std.math.clamp(try r.byte(), 2, 25);
    env.loop_begin = try r.byte();
    env.loop_end = try r.byte();
    env.sus_begin = try r.byte();
    env.sus_end = try r.byte();
    for (&env.points) |*p| {
        p.value = @bitCast(try r.byte());
        p.tick = try r.u16le();
    }
    try r.skip(1); // trailing reserved byte
    sanitizeEnvelope(env);
}

/// Validity fixups shared by the 2.x and 1.x instrument paths: pin the
/// first node to tick 0 and DROP loop/sustain flags whose indices name
/// no real node — envTick indexes points[] through them under the
/// flags, so a malformed file must lose the flag, not keep the index.
/// The indices themselves are NOT clamped: flags-off junk values
/// round-trip byte-identically.
pub fn sanitizeEnvelope(env: *itf.Envelope) void {
    env.points[0].tick = 0;
    if (env.loop_end >= env.nodes) env.loop = false;
    if (env.loop_begin > env.loop_end) env.loop = false;
    if (env.sus_end >= env.nodes) env.sustain = false;
    if (env.sus_begin > env.sus_end) env.sustain = false;
}

/// IT 2.x instrument (cmwt >= 0x0200), 554 bytes on disk.
fn loadInstrument(a: std.mem.Allocator, r: *Reader, ins: *itf.Instrument) Error!void {
    const magic = try r.bytes(4);
    if (!std.mem.eql(u8, magic, "IMPI")) return error.Corrupt;

    ins.filename = try dupName(a, try r.bytes(12));
    try r.skip(1);
    ins.nna = @min(try r.byte(), 3);
    ins.dct = @min(try r.byte(), 3);
    ins.dca = @min(try r.byte(), 2);
    ins.fadeout = @as(u32, try r.u16le()) << 5;
    ins.pps = @bitCast(try r.byte());
    ins.ppc = try r.byte();
    ins.global_vol = @min(try r.byte(), 128);
    ins.default_pan = try r.byte();
    ins.rand_vol = try r.byte();
    ins.rand_pan = try r.byte();
    try r.skip(4); // tracker version + number of samples + reserved
    ins.name = try dupName(a, try r.bytes(26));
    ins.filter_cutoff = try r.byte();
    ins.filter_resonance = try r.byte();
    ins.midi_chan = try r.byte();
    ins.midi_prog = try r.byte();
    ins.midi_bank = try r.u16le();

    for (&ins.note_map) |*m| {
        m.note = try r.byte();
        m.sample = try r.byte();
    }
    try loadEnvelope(r, &ins.vol_env);
    try loadEnvelope(r, &ins.pan_env);
    try loadEnvelope(r, &ins.pitch_env);
}

/// IT 1.x instrument (cmwt < 0x0200) — old envelope layout, fadeout <<6.
fn loadInstrumentOld(a: std.mem.Allocator, r: *Reader, ins: *itf.Instrument) Error!void {
    const magic = try r.bytes(4);
    if (!std.mem.eql(u8, magic, "IMPI")) return error.Corrupt;

    ins.filename = try dupName(a, try r.bytes(12));
    try r.skip(1);
    const env_flg = try r.byte();
    const vls = try r.byte(); // vol loop start/end, sustain start/end (node indices)
    const vle = try r.byte();
    const sls = try r.byte();
    const sle = try r.byte();
    try r.skip(2);
    ins.fadeout = @as(u32, try r.u16le()) << 6;
    ins.nna = @min(try r.byte(), 3);
    const dnc = try r.byte(); // duplicate note check (boolean in 1.x)
    if (dnc != 0) {
        ins.dct = 1; // DCT_NOTE
        ins.dca = 0; // DCA_NOTECUT
    }
    try r.skip(4); // tracker version + number of samples + reserved
    ins.name = try dupName(a, try r.bytes(26));
    try r.skip(6);
    for (&ins.note_map) |*m| {
        m.note = try r.byte();
        m.sample = try r.byte();
    }
    try r.skip(200); // pre-computed envelope curve — node list follows

    // 25 (tick, value) pairs, terminated by tick == 0xFF
    ins.vol_env.on = env_flg & 1 != 0;
    ins.vol_env.loop = env_flg & 2 != 0;
    ins.vol_env.sustain = env_flg & 4 != 0;
    ins.vol_env.loop_begin = vls;
    ins.vol_env.loop_end = vle;
    ins.vol_env.sus_begin = sls;
    ins.vol_env.sus_end = sle;
    var n: u8 = 0;
    for (0..25) |i| {
        const tick = try r.byte();
        const value = try r.byte();
        if (tick == 0xFF) break;
        ins.vol_env.points[i] = .{ .tick = tick, .value = @bitCast(value) };
        n += 1;
    }
    ins.vol_env.nodes = @max(n, 2);
    sanitizeEnvelope(&ins.vol_env); // 1.x files carry the same junk 2.x can
    ins.global_vol = 128;
}
