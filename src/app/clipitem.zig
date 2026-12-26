//! ONE CLIPBOARD, THE ITEM (XXXIV.3) — what a copy holds, as the bytes of a
//! file `clipfile.zig` keeps: a pattern block with its song's chord table, an
//! instrument with everything it brings (`ui/insclip.zig`), or one table or
//! chord of a SID instrument (`ui/tabclip.zig`).
//!
//! AN ITEM STAYS READABLE WHEN DUET GROWS. Every value is written under its
//! field's NAME, every enum as its tag's name, every array with its length.
//! So an older item opens in a newer DUET: a field it does not know is at its
//! default, a table that grew keeps its default tail, a number that got wider
//! is read at the width it was written with. The other way round is refused:
//! a newer FORMAT is `error.Newer`, never a guess.
//!
//! THE FORMAT VERSION IS COUNTED, NOT TYPED. `SHAPES` lists a fingerprint of
//! the fields each ring has held, oldest first, and a ring's version is the
//! length of its list. A field that joins `dust.Patch` changes the last
//! fingerprint and fails the test below until a new one is APPENDED, which
//! raises the version, and until an item in the new format is stored under
//! `tests/clipboard/`. Every item there loads forever. One version a ring: a
//! new D## field must not lock an older DUET out of the patterns.
//!
//! One COLUMN per field, all elements of an array together (`put`), so a
//! block of 500 cells names its six fields once, and PCM is one run of bytes.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const itf = duet.it.format;
const dustm = duet.sid.dust;
const duskm = duet.sid.dusk;
const swinst = duet.sid.swinst;
const swmod = duet.sid.swmod;
const clipfile = @import("clipfile.zig");
const insclip = @import("ui/insclip.zig");
const tabclip = @import("ui/tabclip.zig");
const patsel = @import("ui/patsel.zig");
const patedit = @import("ui/patedit.zig");
const fxacross = @import("ui/fxacross.zig");
const chordedit = @import("ui/chordedit.zig");

const Ring = clipfile.Ring;
const Header = clipfile.Header;
const Allocator = std.mem.Allocator;

/// A pattern block: its shape, its cells (row by row), and the chord table of
/// the song it was cut from — THE TRANSLATE reads the chords its effects name.
pub const Block = struct {
    clip: patsel.Clip = .{},
    cells: []const itf.Cell = &.{},
    chords: []const u8 = &.{},
};

/// What each ring's file holds.
fn Body(comptime ring: Ring) type {
    return switch (ring) {
        .pattern => Block,
        .sample => struct { sample: itf.Sample },
        .instrument => struct { instrument: itf.Instrument, carried: []const insclip.Carried },
        .sw => insclip.Sw,
        .dust => struct { patch: dustm.Patch },
        .dusk => struct { patch: duskm.Patch, carried: []const insclip.Carried },
        .sw_wf, .sw_pulse, .sw_filter => tabclip.Table,
        .sw_chord => tabclip.Chord,
    };
}

/// THE SHAPES EACH RING HAS HAD, oldest first (the header above). APPEND,
/// never edit: a line that is here is in somebody's folder.
const SHAPES = .{
    .pattern = [_]u64{0x187b033d46efcf35},
    .sample = [_]u64{0x58b19289838fd3e1},
    .instrument = [_]u64{0x489d5a7efa2a72c0},
    .sw = [_]u64{0x26b7fd37cb35ed92},
    .dust = [_]u64{ 0x7741383806c73d35, 0x0773ae6579aff2f6 },
    .dusk = [_]u64{0x040e75edc5b9dac7},
    .sw_wf = [_]u64{0xc156d5eb1d275d59},
    .sw_pulse = [_]u64{0xc156d5eb1d275d59},
    .sw_filter = [_]u64{0xc156d5eb1d275d59},
    .sw_chord = [_]u64{0x35a7dc742b5009de},
};

/// The format this DUET writes a ring in, and the newest it can read.
pub fn format(ring: Ring) u32 {
    return switch (ring) {
        inline else => |r| @field(SHAPES, @tagName(r)).len,
    };
}

pub fn ringOf(f: insclip.Family) Ring {
    return switch (f) {
        inline else => |x| @field(Ring, @tagName(x)),
    };
}

pub fn partRing(p: tabclip.Part) Ring {
    return switch (p) {
        .wf => .sw_wf,
        .pulse => .sw_pulse,
        .filter => .sw_filter,
        .chord => .sw_chord,
    };
}

/// What kind of thing a ring keeps.
pub const What = union(enum) { pattern, ins: insclip.Family, part: tabclip.Part };

pub fn whatOf(r: Ring) What {
    return switch (r) {
        .pattern => .pattern,
        .sample => .{ .ins = .sample },
        .instrument => .{ .ins = .instrument },
        .sw => .{ .ins = .sw },
        .dust => .{ .ins = .dust },
        .dusk => .{ .ins = .dusk },
        .sw_wf => .{ .part = .wf },
        .sw_pulse => .{ .part = .pulse },
        .sw_filter => .{ .part = .filter },
        .sw_chord => .{ .part = .chord },
    };
}

// ------------------------------------------------------------- to bytes

pub const PackError = error{ OutOfMemory, TooBig };

pub fn packBlock(gpa: Allocator, b: *const Block) PackError![]u8 {
    return pack(gpa, Block, b);
}

/// The held instrument. The caller holds one (`c.held`).
pub fn packIns(gpa: Allocator, c: *const insclip.Clip) PackError![]u8 {
    return switch (c.held.?) {
        .sample => |*s| pack(gpa, Body(.sample), &.{ .sample = s.* }),
        .instrument => |*i| pack(gpa, Body(.instrument), &.{ .instrument = i.*, .carried = c.carried }),
        .sw => |*s| pack(gpa, Body(.sw), s),
        .dust => |*p| pack(gpa, Body(.dust), &.{ .patch = p.* }),
        .dusk => |*p| pack(gpa, Body(.dusk), &.{ .patch = p.*, .carried = c.carried }),
    };
}

/// One table or chord.
pub fn packPart(gpa: Allocator, h: *const tabclip.Held) PackError![]u8 {
    return switch (h.*) {
        inline else => |*v| pack(gpa, @TypeOf(v.*), v),
    };
}

fn pack(gpa: Allocator, comptime T: type, v: *const T) PackError![]u8 {
    var w = Writer{ .gpa = gpa };
    errdefer w.out.deinit(gpa);
    try w.put(T, v[0..1]);
    return w.out.toOwnedSlice(gpa);
}

const Writer = struct {
    gpa: Allocator,
    out: std.ArrayList(u8) = .{},

    fn bytes(self: *Writer, b: []const u8) PackError!void {
        // the limit is asked BEFORE the memory: a song's worth of samples
        // must not be gathered only to be thrown away
        if (self.out.items.len + b.len > clipfile.MAX_ITEM) return error.TooBig;
        try self.out.appendSlice(self.gpa, b);
    }

    fn int(self: *Writer, comptime T: type, v: usize) PackError!void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, std.math.cast(T, v) orelse return error.TooBig, .little);
        try self.bytes(&b);
    }

    fn name(self: *Writer, s: []const u8) PackError!void {
        try self.int(u8, s.len);
        try self.bytes(s);
    }

    /// A column with its length in front, so a reader can step over it.
    fn sized(self: *Writer, comptime T: type, items: []const T) PackError!void {
        const at = self.out.items.len;
        try self.int(u32, 0);
        try self.put(T, items);
        std.mem.writeInt(u32, self.out.items[at..][0..4], @intCast(self.out.items.len - at - 4), .little);
    }

    /// `items`, all of one type, as one column.
    fn put(self: *Writer, comptime T: type, items: []const T) PackError!void {
        switch (@typeInfo(T)) {
            .int, .float, .bool => {
                try self.bytes(&.{ kindOf(T), @sizeOf(T) });
                if (Stored(T) == T) return self.bytes(std.mem.sliceAsBytes(items));
                for (items) |x| {
                    const s: Stored(T) = if (T == bool) @intFromBool(x) else x;
                    try self.bytes(std.mem.asBytes(&s));
                }
            },
            .@"enum" => for (items) |x| try self.name(@tagName(x)),
            .array => |a| {
                try self.int(u32, a.len);
                try self.put(a.child, flat(a.child, a.len, T, items));
            },
            .pointer => |p| {
                comptime std.debug.assert(p.size == .slice);
                for (items) |s| {
                    try self.int(u32, s.len);
                    try self.sized(p.child, s);
                }
            },
            .optional => |o| for (items) |x| {
                try self.bytes(&.{@intFromBool(x != null)});
                if (x) |v| try self.sized(o.child, &.{v});
            },
            .@"struct" => |s| {
                try self.int(u16, s.fields.len);
                inline for (s.fields) |f| {
                    const col = try self.gpa.alloc(f.type, items.len);
                    defer self.gpa.free(col);
                    for (items, col) |*it, *c| c.* = @field(it, f.name);
                    try self.name(f.name);
                    try self.sized(f.type, col);
                }
            },
            else => @compileError("clipitem: an item cannot hold a " ++ @typeName(T)),
        }
    }
};

/// How a number stands in the file: the whole bytes it takes in memory.
fn Stored(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .int => |i| std.meta.Int(i.signedness, @sizeOf(T) * 8),
        .bool => u8,
        else => T,
    };
}

fn kindOf(comptime T: type) u8 {
    return switch (@typeInfo(T)) {
        .int => |i| if (i.signedness == .signed) 'i' else 'u',
        .bool => 'b',
        else => 'f',
    };
}

fn flat(comptime C: type, comptime n: usize, comptime T: type, items: []const T) []const C {
    return @as([*]const C, @ptrCast(items.ptr))[0 .. items.len * n];
}

// ----------------------------------------------------------- from bytes

pub const UnpackError = error{ OutOfMemory, Damaged };

/// The block, its cells and chords in `arena`.
pub fn unpackBlock(gpa: Allocator, arena: Allocator, b: []const u8) UnpackError!Block {
    const v = try unpack(gpa, arena, Block, b);
    const c = &v.clip;
    // what the paste walk indexes with
    if (c.rows == 0 or c.rows > itf.ROWS_MAX or c.chans == 0 or c.chans > itf.MAX_CHANNELS or
        v.cells.len != c.rows * c.chans or c.nf != patedit.fields(c.kind).len or
        c.col0 > c.col1 or c.col1 >= c.chans * c.nf or v.chords.len > swmod.CHORDS_CAP)
        return error.Damaged;
    return v;
}

/// The instrument, as the clip a copy of our own would have made.
pub fn unpackIns(gpa: Allocator, fam: insclip.Family, b: []const u8) UnpackError!insclip.Clip {
    var c = insclip.Clip.init(gpa);
    errdefer c.deinit();
    const a = c.arena.allocator();
    switch (fam) {
        .sample => c.held = .{ .sample = (try unpack(gpa, a, Body(.sample), b)).sample },
        .sw => c.held = .{ .sw = try unpack(gpa, a, Body(.sw), b) },
        .dust => c.held = .{ .dust = (try unpack(gpa, a, Body(.dust), b)).patch },
        .instrument => {
            const v = try unpack(gpa, a, Body(.instrument), b);
            c.held = .{ .instrument = v.instrument };
            c.carried = v.carried;
        },
        .dusk => {
            const v = try unpack(gpa, a, Body(.dusk), b);
            c.held = .{ .dusk = v.patch };
            c.carried = v.carried;
        },
    }
    if (c.carried.len > insclip.MAX_CARRIED) return error.Damaged;
    for (c.carried) |*x| if (x.num == 0) return error.Damaged;
    return c;
}

/// The table or chord, its rows and notes in `arena`.
pub fn unpackPart(gpa: Allocator, arena: Allocator, part: tabclip.Part, b: []const u8) UnpackError!tabclip.Held {
    const h: tabclip.Held = switch (part) {
        .wf, .pulse, .filter => .{ .table = try unpack(gpa, arena, tabclip.Table, b) },
        .chord => .{ .chord = try unpack(gpa, arena, tabclip.Chord, b) },
    };
    return if (tabclip.sound(&h)) h else error.Damaged;
}

fn unpack(gpa: Allocator, arena: Allocator, comptime T: type, b: []const u8) UnpackError!T {
    var r = Reader{ .b = b, .gpa = gpa, .arena = arena };
    var v: [1]T = undefined;
    try r.get(T, &v, false);
    if (r.b.len != 0) return error.Damaged;
    return v[0];
}

const Reader = struct {
    b: []const u8,
    /// for the columns on their way
    gpa: Allocator,
    /// for what the value points at
    arena: Allocator,

    fn take(self: *Reader, n: usize) UnpackError![]const u8 {
        if (n > self.b.len) return error.Damaged;
        defer self.b = self.b[n..];
        return self.b[0..n];
    }

    fn int(self: *Reader, comptime T: type) UnpackError!usize {
        return std.mem.readInt(T, (try self.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    fn name(self: *Reader) UnpackError![]const u8 {
        return self.take(try self.int(u8));
    }

    fn sized(self: *Reader) UnpackError!Reader {
        return .{ .b = try self.take(try self.int(u32)), .gpa = self.gpa, .arena = self.arena };
    }

    /// ... and all of it: bytes left over are damage.
    fn whole(self: *Reader, comptime T: type, out: []T, has: bool) UnpackError!void {
        try self.get(T, out, has);
        if (self.b.len != 0) return error.Damaged;
    }

    /// One column into `out`. `has`: `out` holds each element's default
    /// already, which is what a table that grew since keeps at its end.
    fn get(self: *Reader, comptime T: type, out: []T, has: bool) UnpackError!void {
        switch (@typeInfo(T)) {
            .int, .float, .bool => {
                const h = try self.take(2);
                const wide = h[1];
                if (h[0] != kindOf(T) or wide == 0 or wide > 8) return error.Damaged;
                const raw = try self.take(std.math.mul(usize, wide, out.len) catch return error.Damaged);
                if (Stored(T) == T and wide == @sizeOf(T))
                    return @memcpy(std.mem.sliceAsBytes(out), raw);
                for (out, 0..) |*x, i| x.* = try number(T, raw[i * wide ..][0..wide]);
            },
            .@"enum" => for (out) |*x| {
                x.* = std.meta.stringToEnum(T, try self.name()) orelse return error.Damaged;
            },
            .array => |a| {
                const n = try self.int(u32);
                const all = @constCast(flat(a.child, a.len, T, out));
                if (n == a.len) return self.get(a.child, all, has);
                if (n > a.len or !has) return error.Damaged;
                const old = try self.gpa.alloc(a.child, out.len * n);
                defer self.gpa.free(old);
                try self.get(a.child, old, false);
                for (0..out.len) |i| @memcpy(all[i * a.len ..][0..n], old[i * n ..][0..n]);
            },
            .pointer => |p| for (out) |*x| {
                const n = try self.int(u32);
                var sub = try self.sized();
                // an element takes a byte at least: a count the bytes
                // cannot hold is damage, not an allocation
                if (n > sub.b.len) return error.Damaged;
                const own = try self.arena.alloc(p.child, n);
                try sub.whole(p.child, own, false);
                x.* = own;
            },
            .optional => |o| for (out) |*x| switch ((try self.take(1))[0]) {
                0 => x.* = null,
                1 => {
                    var sub = try self.sized();
                    var one: [1]o.child = undefined;
                    try sub.whole(o.child, &one, false);
                    x.* = one[0];
                },
                else => return error.Damaged,
            },
            .@"struct" => |s| {
                var found: [s.fields.len]?Reader = @splat(null);
                for (0..try self.int(u16)) |_| {
                    const nm = try self.name();
                    const sub = try self.sized(); // a name we do not know is stepped over
                    inline for (s.fields, 0..) |f, i| {
                        if (std.mem.eql(u8, nm, f.name)) found[i] = sub;
                    }
                }
                inline for (s.fields, 0..) |f, i| {
                    const col = try self.gpa.alloc(f.type, out.len);
                    defer self.gpa.free(col);
                    const born = f.defaultValue();
                    if (born) |v| @memset(col, v);
                    if (found[i]) |*sub|
                        try sub.whole(f.type, col, born != null)
                    else if (born == null) return error.Damaged;
                    for (out, col) |*x, *c| @field(x, f.name) = c.*;
                }
            },
            else => @compileError("clipitem: an item cannot hold a " ++ @typeName(T)),
        }
    }
};

fn number(comptime T: type, raw: []const u8) UnpackError!T {
    switch (@typeInfo(T)) {
        .bool => return switch (raw[0]) {
            0 => false,
            1 => true,
            else => error.Damaged,
        },
        .int => |i| {
            const neg = i.signedness == .signed and raw[raw.len - 1] & 0x80 != 0;
            var b: [8]u8 = @splat(if (neg) 0xFF else 0);
            @memcpy(b[0..raw.len], raw);
            const v = std.mem.readInt(std.meta.Int(i.signedness, 64), &b, .little);
            return std.math.cast(T, v) orelse error.Damaged;
        },
        else => return switch (raw.len) {
            4 => @floatCast(std.mem.bytesToValue(f32, raw[0..4])),
            8 => @floatCast(std.mem.bytesToValue(f64, raw[0..8])),
            else => error.Damaged,
        },
    }
}

// ------------------------------------------------- what an item says it is

/// A block's header. `at` is where it was ("P13 00-05").
pub fn blockHead(b: *const Block, at: []const u8, song: []const u8) Header {
    var h = head(.pattern, at, song);
    clipfile.setText(&h.kind, @tagName(fxacross.dialectOf(b.clip.kind, b.clip.sw)));
    var sb: [24]u8 = undefined;
    clipfile.setText(&h.size, std.fmt.bufPrint(&sb, "{d} CH x {d}", .{ b.clip.chans, b.clip.rows }) catch "");
    var nb: [64]u8 = undefined;
    clipfile.setText(&h.name, firstNotes(b, &nb));
    return h;
}

/// The held instrument's header.
pub fn insHead(c: *const insclip.Clip, at: []const u8, song: []const u8) Header {
    const held = &c.held.?;
    var h = head(ringOf(std.meta.activeTag(held.*)), at, song);
    const nm = c.name();
    clipfile.setText(&h.name, if (nm.len > 0) nm else "(unnamed)");
    var pcm: usize = if (held.* == .sample) held.sample.data.len * 2 else 0;
    for (c.carried) |*x| pcm += x.smp.data.len * 2;
    var kb: [12]u8 = undefined;
    const mem = if (pcm < 10 << 20)
        std.fmt.bufPrint(&kb, "{d} KB", .{(pcm + 1023) / 1024}) catch ""
    else
        std.fmt.bufPrint(&kb, "{d} MB", .{pcm >> 20}) catch "";
    var sb: [24]u8 = undefined;
    clipfile.setText(&h.size, switch (held.*) {
        .sample => mem,
        .sw => |*s| std.fmt.bufPrint(&sb, "{d} bytes{s}", .{
            s.inst.size, if (s.bringsChord()) @as([]const u8, " + chord") else "",
        }) catch "",
        .instrument, .dusk => if (c.carried.len == 0)
            ""
        else
            std.fmt.bufPrint(&sb, "{d} sample{s}, {s}", .{
                c.carried.len, if (c.carried.len == 1) @as([]const u8, "") else "s", mem,
            }) catch "",
        .dust => "",
    });
    return h;
}

/// A table's header: `slot` ("W03") and `inst` are where it was copied.
pub fn tableHead(tab: *const tabclip.Table, part: tabclip.Part, inst: *const swinst.SwInstrument, slot: []const u8, song: []const u8) Header {
    var h = head(partRing(part), slot, song);
    const nm = inst.nameTrim();
    clipfile.setText(&h.ins, if (nm.len > 0) nm else "unnamed");
    var sb: [24]u8 = undefined;
    clipfile.setText(&h.size, std.fmt.bufPrint(&sb, "{d} row{s}{s}", .{
        tab.rows.len,
        if (tab.rows.len == 1) @as([]const u8, "") else "s",
        if (insclip.bringsChord(tab.chord)) @as([]const u8, " + chord") else "",
    }) catch "");
    var nb: [64]u8 = undefined;
    clipfile.setText(&h.name, tabclip.rowsText(inst, part.pane().?, &nb));
    return h;
}

/// A chord's: its number, and its notes.
pub fn chordHead(c: *const tabclip.Chord, num: u8, song: []const u8) Header {
    var ab: [4]u8 = undefined;
    var h = head(.sw_chord, std.fmt.bufPrint(&ab, "{X:0>2}", .{num}) catch "", song);
    var sb: [24]u8 = undefined;
    clipfile.setText(&h.size, std.fmt.bufPrint(&sb, "{d} note{s}{s}", .{
        c.entries.len,
        if (c.entries.len == 1) @as([]const u8, "") else "s",
        if (c.term == chordedit.LOOP) @as([]const u8, ", LOOP") else "",
    }) catch "");
    var nb: [64]u8 = undefined;
    clipfile.setText(&h.name, tabclip.chordText(c, &nb));
    return h;
}

/// What an item is called where there is room for one name: "W03 BASS",
/// "W03 PULSE BASS", "CHORD 05", "P13 00-05 D-6 F-6".
pub fn called(h: *const Header, buf: []u8) []const u8 {
    const at = clipfile.text(&h.at);
    if (h.ringOf()) |ring| switch (whatOf(ring)) {
        .part => |p| return (if (p == .chord)
            std.fmt.bufPrint(buf, "{s} {s}", .{ p.word(), at })
        else
            std.fmt.bufPrint(buf, "{s} {s} {s}", .{ at, p.word(), clipfile.text(&h.ins) })) catch at,
        else => {},
    };
    const nm = clipfile.text(&h.name);
    return std.fmt.bufPrint(buf, "{s} {s}", .{ at, nm[0..@min(nm.len, 20)] }) catch at;
}

fn head(ring: Ring, at: []const u8, song: []const u8) Header {
    var h = Header{ .format = format(ring) };
    clipfile.setText(&h.ring, @tagName(ring));
    clipfile.setText(&h.at, at);
    clipfile.setText(&h.song, song);
    return h;
}

/// What a block sounds like: the first notes of the first column that has
/// any — of those a paste would land.
fn firstNotes(b: *const Block, buf: *[64]u8) []const u8 {
    for (0..b.clip.chans) |c| {
        if (!b.clip.holds(c, patsel.NOTE_FIELD)) continue;
        var n: usize = 0;
        for (0..b.clip.rows) |row| {
            const note = b.cells[row * b.clip.chans + c].note;
            if (note == 0) continue;
            var tb: [3]u8 = undefined;
            const s = if (b.clip.sw) swmod.noteText(note, &tb) else itf.noteText(note, &tb);
            if (n + s.len + 1 > buf.len) break;
            @memcpy(buf[n..][0..s.len], s);
            buf[n + s.len] = ' ';
            n += s.len + 1;
        }
        if (n > 0) return buf[0 .. n - 1];
    }
    return "(no notes)";
}

/// A ring in the words of its history: "no P## history yet".
pub fn word(ring: Ring) []const u8 {
    return switch (whatOf(ring)) {
        .pattern => "pattern",
        .ins => |fam| if (fam == .sw) "S## / W##" else fam.list(),
        .part => |p| p.place(),
    };
}

/// Which page a paste was pressed on.
pub const Here = enum { pattern, instruments, elsewhere };

/// A paste on a view the item does not fit: what the clipboard holds and
/// which page takes it. `armed` = its list exists in this session (only D##
/// and K## can be missing for a reason the user can fix here).
pub fn refusal(h: *const Header, ring: Ring, here: Here, armed: bool, buf: []u8) []const u8 {
    const fallback = "the clipboard holds something this page does not take";
    var nb: [48]u8 = undefined;
    const name = called(h, &nb);
    const page: []const u8 = if (here == .instruments) "" else "instruments page, ";
    return switch (whatOf(ring)) {
        .pattern => std.fmt.bufPrint(buf, "the clipboard holds {s}, {s} - paste on pattern page", .{
            clipfile.text(&h.at), clipfile.text(&h.size),
        }),
        .ins => |fam| if (!armed)
            std.fmt.bufPrint(buf, "the clipboard holds {s} - arm a {s} slot on the PROJECT page for its list", .{
                name, if (fam == .dust) @as([]const u8, "DUST") else "DUSK",
            })
        else
            std.fmt.bufPrint(buf, "the clipboard holds {s} - paste on {s}{s} list", .{ name, page, fam.list() }),
        .part => |p| std.fmt.bufPrint(buf, "the clipboard holds {s} - paste on {s}{s}", .{ name, page, p.place() }),
    } catch fallback;
}

// ------------------------------------------------------------------ tests

const t = std.testing;

/// The fields of a type as text, the way the file names them.
fn shape(comptime T: type, out: *std.ArrayList(u8)) !void {
    const w = out.writer(t.allocator);
    switch (@typeInfo(T)) {
        .int => |i| try w.print("{c}{d}", .{ kindOf(T), i.bits }),
        .float => |f| try w.print("f{d}", .{f.bits}),
        .bool => try w.writeAll("b"),
        .@"enum" => |e| {
            try w.writeAll("<");
            inline for (e.fields) |f| try w.writeAll(f.name ++ " ");
            try w.writeAll(">");
        },
        .array => |a| {
            try w.print("[{d}]", .{a.len});
            try shape(a.child, out);
        },
        .pointer => |p| {
            try w.writeAll("[]");
            try shape(p.child, out);
        },
        .optional => |o| {
            try w.writeAll("?");
            try shape(o.child, out);
        },
        .@"struct" => |s| {
            try w.writeAll("{");
            inline for (s.fields) |f| {
                try w.writeAll(f.name ++ ":");
                try shape(f.type, out);
                try w.writeAll(" ");
            }
            try w.writeAll("}");
        },
        else => comptime unreachable,
    }
}

test "XXXIV.3: a held struct that changes raises its ring's format, and every stored item opens" {
    var bad: usize = 0;
    inline for (comptime std.enums.values(Ring)) |ring| {
        const shapes = @field(SHAPES, @tagName(ring));
        var s: std.ArrayList(u8) = .{};
        defer s.deinit(t.allocator);
        try shape(Body(ring), &s);
        // a block's window counts in its kind's fields, so they are its shape too
        if (ring == .pattern) for (std.enums.values(patedit.ColKind)) |k| {
            for (patedit.fields(k)) |f| try s.writer(t.allocator).print(" {s}.{s}", .{ @tagName(k), @tagName(f) });
        };
        const now = std.hash.XxHash64.hash(0, s.items);
        if (now != shapes[shapes.len - 1]) {
            bad += 1;
            std.debug.print(
                \\
                \\clipitem: what the ring "{s}" holds has CHANGED, and people have such items stored.
                \\  APPEND 0x{x:0>16} to SHAPES.{s} (edit no line that is there): format {d}
                \\  give a new field a default, then copy one in the app and store it:
                \\    duet --clipboard-dir <d> ... ; cp <d>/*-{s}.clip tests/clipboard/{s}-{d}.clip
                \\
            , .{ @tagName(ring), now, @tagName(ring), shapes.len + 1, @tagName(ring), @tagName(ring), shapes.len + 1 });
        }
        for (1..shapes.len + 1) |n| {
            var pb: [64]u8 = undefined;
            const item = stored(try std.fmt.bufPrint(&pb, "tests/clipboard/{s}-{d}.clip", .{ @tagName(ring), n })) catch |err| {
                bad += 1;
                std.debug.print("clipitem: tests/clipboard/{s}-{d}.clip: {s}\n", .{ @tagName(ring), n, @errorName(err) });
                continue;
            };
            defer t.allocator.free(item.body);
            try t.expectEqual(@as(u32, @intCast(n)), item.head.format);
            try t.expectEqual(ring, item.head.ringOf().?);
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            switch (whatOf(ring)) {
                .pattern => _ = try unpackBlock(t.allocator, arena.allocator(), item.body),
                .ins => |fam| {
                    var c = try unpackIns(t.allocator, fam, item.body);
                    c.deinit();
                },
                .part => |p| _ = try unpackPart(t.allocator, arena.allocator(), p, item.body),
            }
        }
    }
    try t.expectEqual(@as(usize, 0), bad);
}

test "XXXIV.3: the items stored in format 1 still say and hold what they did" {
    // copied by the app on 2026-12-24 (tests/corpus/MANIFEST.md's songs)
    const gpa = t.allocator;
    for ([_]struct { Ring, []const u8, []const u8, []const u8, []const u8 }{
        .{ .pattern, "P13 00-05", "3 CH x 6", "D-6", "clear-sky.swm" },
        .{ .sample, "P01", "17 KB", "sine", "notemap-split.it" },
        .{ .instrument, "I01", "2 samples, 33 KB", "split", "notemap-split.it" },
        .{ .sw, "W0A", "36 bytes + chord", "ORGANGLI", "clear-sky.swm" },
        .{ .dust, "D01", "", "BEND METAL", "dust-fm.zon" },
        .{ .dusk, "K01", "1 sample, 8 KB", "PPG SWEEP", "wt-armed.zon" },
    }) |want| {
        var pb: [64]u8 = undefined;
        const item = try stored(try std.fmt.bufPrint(&pb, "tests/clipboard/{s}-1.clip", .{@tagName(want[0])}));
        defer gpa.free(item.body);
        try t.expectEqualStrings(want[1], clipfile.text(&item.head.at));
        try t.expectEqualStrings(want[2], clipfile.text(&item.head.size));
        try t.expectEqualStrings(want[3], clipfile.text(&item.head.name));
        try t.expectEqualStrings(want[4], clipfile.text(&item.head.song));
        if (want[0] == .pattern) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const b = try unpackBlock(gpa, arena.allocator(), item.body);
            try t.expectEqual(@as(usize, 18), b.cells.len);
            try t.expect(b.clip.sw and b.clip.kind == .sd);
            try t.expectEqual(@as(usize, 93), b.chords.len); // the tune's table, whole
            continue;
        }
        var c = try unpackIns(gpa, whatOf(want[0]).ins, item.body);
        defer c.deinit();
        try t.expectEqualStrings(want[3], c.name());
        switch (c.held.?) {
            .sample => |*s| try t.expectEqual(s.length, s.data.len),
            .instrument => |*i| {
                try t.expectEqual(@as(usize, 2), c.carried.len);
                try t.expectEqual(@as(u8, 1), i.note_map[0].sample);
                try t.expectEqual(@as(u8, 2), i.note_map[119].sample);
            },
            .sw => |*s| {
                try t.expectEqual(@as(u8, 36), s.inst.size);
                try t.expectEqual(@as(u8, 5), s.chord.?.num);
            },
            // (XXXV.1: a D## copied before RETRIG was there says GATE)
            .dust => |*p| try t.expect(p.fm.on and p.fm.retrig == .gate),
            .dusk => |*p| try t.expectEqual(p.sample, c.carried[0].num),
        }
    }
}

test "XXXV.1: a D## stored in format 2 brings its RETRIG along" {
    // copied by the app on 2026-12-26: dust-fm.zon's D01, RETRIG put on NOTE
    const item = try stored("tests/clipboard/dust-2.clip");
    defer t.allocator.free(item.body);
    try t.expectEqualStrings("BEND METAL", clipfile.text(&item.head.name));
    var c = try unpackIns(t.allocator, .dust, item.body);
    defer c.deinit();
    try t.expect(c.held.?.dust.fm.on and c.held.?.dust.fm.retrig == .note);
}

test "XXXIV.3c: the tables and the chord stored in format 1 still say and hold what they did" {
    // copied by the app on 2026-12-24, with the cursor in them; --dump of the
    // three tunes shows the same rows
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var held: [4]tabclip.Held = undefined;
    for ([_]struct { Ring, [5][]const u8 }{
        .{ .sw_wf, .{ "W08", "CUTE MEL", "1 row + chord", "21 7F 00", "euphoria.swm" } },
        .{ .sw_pulse, .{ "W08", "CUTE MEL", "6 rows", "86 45 00  1E 30 00  86 45 00  1E 30 00  88 45 00  1E 30 00", "euphoria.swm" } },
        .{ .sw_filter, .{ "W09", "WIND   .", "4 rows", "9F 08 00  70 10 00  FE 02 00  70 F0 00", "samar20-out.swm" } },
        .{ .sw_chord, .{ "05", "", "14 notes", "+0 +0 +2 +2 +5 +5 +7 +9 +12 +14 +18 +20 +22 +24", "clear-sky.swm" } },
    }, &held) |want, *h| {
        var pb: [64]u8 = undefined;
        const item = try stored(try std.fmt.bufPrint(&pb, "tests/clipboard/{s}-1.clip", .{@tagName(want[0])}));
        defer t.allocator.free(item.body);
        for (want[1], [_][]const u8{ &item.head.at, &item.head.ins, &item.head.size, &item.head.name, &item.head.song }) |w, got|
            try t.expectEqualStrings(w, clipfile.text(got));
        h.* = try unpackPart(t.allocator, arena.allocator(), whatOf(want[0]).part, item.body);
    }
    // its release row is the END MARK, and it brings its chord
    try t.expectEqual(@as(?u8, 1), held[0].table.gate);
    try t.expectEqual(held[0].table.calls.?, held[0].table.chord.?.num);
    try t.expect(insclip.bringsChord(held[0].table.chord));
    try t.expectEqual(@as(?u8, 3), held[2].table.gate); // the 4th row
    try t.expectEqual(@as(usize, 14), held[3].chord.entries.len);
}

test "XXXIV.3c: a folder from before the tables still lists, and is still current" {
    // the six kinds there were, as that DUET wrote them
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const old = [_]Ring{ .pattern, .sample, .instrument, .sw, .dust, .dusk };
    var newest: u64 = 0;
    for (old) |ring| {
        var pb: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&pb, "tests/clipboard/{s}-1.clip", .{@tagName(ring)});
        var h: Header = undefined;
        const f = try std.fs.cwd().openFile(path, .{});
        defer f.close();
        try t.expectEqual(@as(usize, clipfile.HEAD_LEN), try f.readAll(std.mem.asBytes(&h)));
        newest = @max(newest, h.id);
        var nb: [64]u8 = undefined;
        try std.fs.cwd().copyFile(path, tmp.dir, try std.fmt.bufPrint(&nb, "{x:0>16}-{s}.clip", .{ h.id, @tagName(ring) }), .{});
    }
    var db: [std.fs.max_path_bytes]u8 = undefined;
    var clips = clipfile.Clipboard{ .where = .{ .folder = try tmp.dir.realpath(".", &db) } };
    for (std.enums.values(Ring)) |ring| {
        const h = clipfile.History.open(&clips, ring);
        const is_old = std.mem.indexOfScalar(Ring, &old, ring) != null;
        try t.expectEqual(@as(usize, @intFromBool(is_old)), h.n);
        if (!is_old) continue;
        try t.expectEqual(@as(u32, 1), h.rows[0].format);
        try t.expectEqualStrings("", clipfile.text(&h.rows[0].ins)); // nobody wrote there yet
    }
    try t.expectEqual(newest, clips.now().file.id);
}

const Item = struct { head: Header, body: []u8 };

/// A stored item, through the reader a session uses.
fn stored(path: []const u8) !Item {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const f = try std.fs.cwd().openFile(path, .{});
    defer f.close();
    var h: Header = undefined;
    if (try f.readAll(std.mem.asBytes(&h)) != clipfile.HEAD_LEN) return error.Damaged;
    const ring = h.ringOf() orelse return error.BadRing;
    var nb: [64]u8 = undefined;
    try std.fs.cwd().copyFile(path, tmp.dir, try std.fmt.bufPrint(&nb, "{x:0>16}-{s}.clip", .{ h.id, @tagName(ring) }), .{});
    return .{ .head = h, .body = try clipfile.read(t.allocator, tmp.dir, .{ .id = h.id, .ring = ring }, format(ring)) };
}

/// A value with something in every field: what a round trip can lose.
fn fill(comptime T: type, r: std.Random, a: Allocator) !T {
    switch (@typeInfo(T)) {
        .int => return r.int(T),
        .bool => return r.boolean(),
        .float => return @floatCast(r.float(f64) * 2000 - 1000),
        .@"enum" => return r.enumValue(T),
        .array => |arr| {
            var v: T = undefined;
            for (&v) |*x| x.* = try fill(arr.child, r, a);
            return v;
        },
        .pointer => |p| {
            const v = try a.alloc(p.child, r.intRangeAtMost(usize, 0, 5));
            for (v) |*x| x.* = try fill(p.child, r, a);
            return v;
        },
        .optional => |o| return if (r.boolean()) try fill(o.child, r, a) else null,
        .@"struct" => |s| {
            var v: T = undefined;
            inline for (s.fields) |f| @field(v, f.name) = try fill(f.type, r, a);
            return v;
        },
        else => comptime unreachable,
    }
}

test "XXXIV.3: every ring there and back, byte for byte, whatever its fields hold" {
    var prng = std.Random.DefaultPrng.init(182);
    inline for (comptime std.enums.values(Ring)) |ring| for (0..8) |_| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const T = Body(ring);
        const v = try fill(T, prng.random(), arena.allocator());
        const b = try pack(t.allocator, T, &v);
        defer t.allocator.free(b);
        const back = try unpack(t.allocator, arena.allocator(), T, b);
        try t.expectEqualDeep(v, back);
        const again = try pack(t.allocator, T, &back);
        defer t.allocator.free(again);
        try t.expectEqualSlices(u8, b, again);
    };
}

test "XXXIV.3: an I## there and back through its clip, its samples' PCM with it" {
    const m = try itf.Module.createEmpty(t.allocator, "a");
    defer m.deinit();
    var pcm: [5000]i16 = undefined;
    for (&pcm, 0..) |*x, i| x.* = @bitCast(@as(u16, @truncate(i *% 40503)));
    _ = try m.appendSample("one", "one.wav", 44100, 1, pcm[0..1234]);
    _ = try m.appendSample("two", "", 8363, 2, &pcm);
    var ins = itf.blankInstrument();
    ins.name = "keys";
    for (&ins.note_map, 0..) |*e, n| e.sample = if (n < 60) 2 else 1;
    var c = insclip.Clip.init(t.allocator);
    defer c.deinit();
    try c.copyInstrument(&ins, m.samples);
    const b = try packIns(t.allocator, &c);
    defer t.allocator.free(b);
    var back = try unpackIns(t.allocator, .instrument, b);
    defer back.deinit();
    try t.expect(insclip.sameInstrument(&c.held.?.instrument, &back.held.?.instrument));
    try t.expectEqual(@as(usize, 2), back.carried.len);
    for (c.carried, back.carried) |*x, *y| {
        try t.expectEqual(x.num, y.num);
        try t.expect(insclip.sameSample(&x.smp, &y.smp));
        try t.expectEqualSlices(i16, x.smp.data, y.smp.data);
        try t.expect(x.smp.data.ptr != y.smp.data.ptr);
    }
    const h = insHead(&c, "I03", "a.it");
    try t.expectEqualStrings("I03", clipfile.text(&h.at));
    try t.expectEqualStrings("keys", clipfile.text(&h.name));
    try t.expectEqualStrings("2 samples, 13 KB", clipfile.text(&h.size));
}

test "XXXIV.3: an older item in a newer DUET, and what is damage" {
    const Mode = enum { one, two };
    const Old = struct {
        gone: u32 = 7,
        level: u8 = 0,
        bend: i8 = 0,
        mode: Mode = .one,
        steps: [3]struct { a: u8 = 0 } = @splat(.{}),
        list: []const u16 = &.{},
    };
    const Step = struct { a: u8 = 0, b: u8 = 9 };
    const New = struct { // reordered, wider, longer, with fields of its own
        list: []const u16 = &.{},
        steps: [5]Step = .{ .{}, .{}, .{}, .{ .a = 44 }, .{ .a = 55 } },
        mode: enum { zero, two, one } = .zero,
        bend: i16 = 0,
        level: u16 = 1,
        fresh: f32 = 0.5,
    };
    const old = Old{ .level = 200, .bend = -3, .mode = .two, .steps = .{ .{ .a = 1 }, .{ .a = 2 }, .{ .a = 3 } }, .list = &.{ 500, 600 } };
    const b = try pack(t.allocator, Old, &old);
    defer t.allocator.free(b);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const new = try unpack(t.allocator, arena.allocator(), New, b);
    try t.expectEqual(@as(u16, 200), new.level);
    try t.expectEqual(@as(i16, -3), new.bend);
    try t.expectEqualStrings("two", @tagName(new.mode));
    try t.expectEqual(@as(f32, 0.5), new.fresh);
    try t.expectEqualSlices(u16, &.{ 500, 600 }, new.list);
    try t.expectEqualSlices(Step, &.{ .{ .a = 1 }, .{ .a = 2 }, .{ .a = 3 }, .{ .a = 44 }, .{ .a = 55 } }, &new.steps);

    // a number that does not fit, a word it does not have, a field that has
    // no default and is not there, a table that got shorter
    try t.expectError(error.Damaged, unpack(t.allocator, arena.allocator(), struct { level: u4 = 0 }, b));
    try t.expectError(error.Damaged, unpack(t.allocator, arena.allocator(), struct { mode: enum { one, three } = .one }, b));
    try t.expectError(error.Damaged, unpack(t.allocator, arena.allocator(), struct { level: u8 = 0, must: u8 }, b));
    try t.expectError(error.Damaged, unpack(t.allocator, arena.allocator(), struct { steps: [2]Step = @splat(.{}) }, b));

    // cut anywhere it is damage; with a byte turned over it is damage or
    // another value, and never a crash
    for (0..b.len) |n| try t.expectError(error.Damaged, unpack(t.allocator, arena.allocator(), Old, b[0..n]));
    const bent = try t.allocator.dupe(u8, b);
    defer t.allocator.free(bent);
    for (0..b.len) |i| {
        bent[i] ^= 0xFF;
        _ = unpack(t.allocator, arena.allocator(), Old, bent) catch {};
        bent[i] = b[i];
    }
}

fn testBlock() Block {
    const C = struct {
        const cells = [_]itf.Cell{
            .{ .fx = 3 },            .{ .note = 61, .ins = 2 },
            .{ .volcmd = .vol, .volparam = 9 }, .{ .note = itf.NOTE_OFF },
            .{},                     .{ .note = 65 },
        };
    };
    return .{
        .clip = .{ .rows = 3, .chans = 2, .col0 = 0, .col1 = 9, .nf = 5, .kind = .it },
        .cells = &C.cells,
        .chords = &.{ 0, 4, 7, 0x7F },
    };
}

test "XXXIV.3: a block, its header, and a shape the paste cannot walk" {
    const b = testBlock();
    const h = blockHead(&b, "P13 00-02", "a tune.swm");
    try t.expectEqualStrings("P13 00-02", clipfile.text(&h.at));
    try t.expectEqualStrings("2 CH x 3", clipfile.text(&h.size));
    try t.expectEqualStrings("C-5 === E-5", clipfile.text(&h.name));
    try t.expectEqualStrings("it", clipfile.text(&h.kind));
    try t.expectEqualStrings("a tune.swm", clipfile.text(&h.song));
    var fx_only = b;
    fx_only.clip.col0 = 1; // the first column's note is outside the mark
    fx_only.clip.col1 = 4;
    try t.expectEqualStrings("(no notes)", clipfile.text(&blockHead(&fx_only, "", "").name));

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const good = try packBlock(t.allocator, &b);
    defer t.allocator.free(good);
    try t.expectEqualDeep(b, try unpackBlock(t.allocator, arena.allocator(), good));
    for ([_]patsel.Clip{
        .{},
        .{ .rows = 4, .chans = 2, .col1 = 9, .nf = 5 }, // more rows than cells
        .{ .rows = 3, .chans = 2, .col1 = 10, .nf = 5 }, // a window past the last field
        .{ .rows = 3, .chans = 2, .col1 = 9, .nf = 4 }, // four fields in an IT column
        .{ .rows = 3, .chans = 2, .col0 = 4, .col1 = 3, .nf = 5 },
    }) |clip| {
        const x = try packBlock(t.allocator, &.{ .clip = clip, .cells = b.cells });
        defer t.allocator.free(x);
        try t.expectError(error.Damaged, unpackBlock(t.allocator, arena.allocator(), x));
    }
}

test "XXXIV.3: out of memory at any point loses nothing and leaks nothing" {
    const Run = struct {
        fn go(gpa: Allocator, c: *const insclip.Clip) !void {
            const b = try packIns(gpa, c);
            defer gpa.free(b);
            var back = try unpackIns(gpa, .dusk, b);
            back.deinit();
        }
    };
    const m = try itf.Module.createEmpty(t.allocator, "a");
    defer m.deinit();
    _ = try m.appendSample("table", "", 8363, 1, &.{ 1, 2, 3, 4 });
    var k = duskm.defaultPatch();
    k.sample = 1;
    var c = insclip.Clip.init(t.allocator);
    defer c.deinit();
    try c.copyDusk(&k, m.samples);
    try t.checkAllAllocationFailures(t.allocator, Run.go, .{&c});
}

test "XXXIV.3: an item over 64 MB is refused before its bytes are gathered" {
    const n = clipfile.MAX_ITEM / 2;
    const pcm = try t.allocator.alloc(i16, n);
    defer t.allocator.free(pcm);
    // room for the item's head and not for its samples: it has to say TooBig
    // from the length alone
    var small: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&small);
    var c = insclip.Clip.init(t.allocator);
    defer c.deinit();
    c.held = .{ .sample = .{ .length = @intCast(n), .data = pcm } };
    try t.expectError(error.TooBig, packIns(fba.allocator(), &c));
}

test "XXXIV.3c: a table's and a chord's header, and where a paste of them goes" {
    const swiedit = @import("ui/swiedit.zig");
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var inst = try swiedit.replaceTable(&swiedit.blank(), .pw, &.{
        .{ .b = .{ 0x88, 0x10, 0x00 } }, .{ .b = .{ 0xFE, 0, 0x00 }, .jump = true },
    }, null);
    inst.name = "BASS    ".*;
    inst.data[swinst.WF_TABLE + 1] = 0x7F;
    const chords = [_]u8{ 0x00, 0x04, 0xFB, 0x7F };
    var buf: [120]u8 = undefined;
    const p = tableHead(&(try tabclip.copyTable(arena.allocator(), &inst, .pw, &chords)), .pulse, &inst, "W03", "a.swm");
    try t.expectEqual(Ring.sw_pulse, p.ringOf().?);
    for ([_][2][]const u8{
        .{ "W03", &p.at }, .{ "BASS", &p.ins }, .{ "2 rows", &p.size }, .{ "88 10 00  FE 00 00", &p.name }, .{ "a.swm", &p.song },
    }) |w| try t.expectEqualStrings(w[0], clipfile.text(w[1]));
    // m64's own words
    try t.expectEqualStrings("the clipboard holds W03 PULSE BASS - paste on pulse table", refusal(&p, .sw_pulse, .instruments, true, &buf));
    try t.expectEqualStrings("the clipboard holds W03 PULSE BASS - paste on instruments page, pulse table", refusal(&p, .sw_pulse, .pattern, true, &buf));
    const w = tableHead(&(try tabclip.copyTable(arena.allocator(), &inst, .wf, &chords)), .wf, &inst, "S01", "");
    try t.expectEqualStrings("1 row + chord", clipfile.text(&w.size));
    try t.expectEqualStrings("the clipboard holds S01 WF/ARP BASS - paste on WF/ARP table", refusal(&w, .sw_wf, .instruments, true, &buf));
    const c = chordHead(&(try tabclip.copyChord(arena.allocator(), &chords, 1)), 0x1F, "a.swm");
    try t.expectEqualStrings("3 notes, LOOP", clipfile.text(&c.size));
    try t.expectEqualStrings("+0 +4 -5", clipfile.text(&c.name));
    try t.expectEqualStrings("the clipboard holds CHORD 1F - paste on chord table", refusal(&c, .sw_chord, .instruments, true, &buf));
    inst.name = @splat(' ');
    const u = tableHead(&(try tabclip.copyTable(arena.allocator(), &inst, .pw, &chords)), .pulse, &inst, "W24", "");
    try t.expectEqualStrings("W24 PULSE unnamed", called(&u, &buf));

    // there and back through the bytes, and one the paste could not walk
    for ([_]tabclip.Part{ .wf, .pulse, .chord }) |part| {
        const held: tabclip.Held = if (part.pane()) |pane|
            .{ .table = try tabclip.copyTable(arena.allocator(), &inst, pane, &chords) }
        else
            .{ .chord = try tabclip.copyChord(arena.allocator(), &chords, 1) };
        const b = try packPart(t.allocator, &held);
        defer t.allocator.free(b);
        try t.expectEqualDeep(held, try unpackPart(t.allocator, arena.allocator(), part, b));
    }
    const bad = try packPart(t.allocator, &.{ .table = .{ .rows = &.{.{}}, .gate = 9 } });
    defer t.allocator.free(bad);
    try t.expectError(error.Damaged, unpackPart(t.allocator, arena.allocator(), .pulse, bad));
}

test "XXXIV.3: the refusal says what is held and which page takes it" {
    var buf: [128]u8 = undefined;
    const b = testBlock();
    const p = blockHead(&b, "P13 00-02", "");
    try t.expectEqualStrings(
        "the clipboard holds P13 00-02, 2 CH x 3 - paste on pattern page",
        refusal(&p, .pattern, .instruments, true, &buf),
    );
    var c = insclip.Clip.init(t.allocator);
    defer c.deinit();
    var d = dustm.defaultPatch();
    d.setName("PAD");
    c.copyDust(&d);
    const h = insHead(&c, "D05", "");
    try t.expectEqualStrings(
        "the clipboard holds D05 PAD - paste on D## list",
        refusal(&h, .dust, .instruments, true, &buf),
    );
    try t.expectEqualStrings(
        "the clipboard holds D05 PAD - paste on instruments page, D## list",
        refusal(&h, .dust, .pattern, true, &buf),
    );
    try t.expectEqualStrings(
        "the clipboard holds D05 PAD - arm a DUST slot on the PROJECT page for its list",
        refusal(&h, .dust, .instruments, false, &buf),
    );
    // the longest it gets still fits the status line
    var long = h;
    clipfile.setText(&long.at, "P13 00-FF");
    clipfile.setText(&long.name, "a name of forty characters or a bit more");
    try t.expect(refusal(&long, .sw, .elsewhere, true, &buf).len <= 120);
}
