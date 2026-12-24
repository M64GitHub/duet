//! THE SYSTEM CLIPBOARD's TEXT (block XXIV, s139) — how a block leaves
//! DUET for the operating system's clipboard and comes back, as TEXT
//! another program can write. Movy-free, no I/O: bytes in, bytes out,
//! tested from the app root. The clipboard itself is the frontend's
//! (`frontend/term.zig` shells out, `frontend/sdl.zig` asks SDL).
//!
//! THE FORMAT IS OPENMPT'S (m64's ruling, s139). An IT block is spelled
//! exactly as OpenMPT and Schism Tracker spell theirs:
//!
//!   ModPlug Tracker  IT
//!   |C-501v64A0F|...........
//!   |...........|D#5..v40...
//!
//! one line per row, per channel `|` + NOTE(3) INS(2) VOL(3) FX(3) —
//! `C-5` (middle C), `C#5`, `...` empty, `===` off, `^^^` cut, `~~~`
//! fade; the instrument in DECIMAL (OpenMPT's law, though the grid
//! shows hex); the volume column as its letter + two decimal digits
//! (`v64`, `p32`, `a`..`h`); the effect as its letter + two HEX digits.
//! So a block copied here pastes into OpenMPT and back, and a program
//! that wants to hand DUET a melody writes twelve characters per cell.
//!
//! THE FOUR OTHER COLUMN KINDS have no OpenMPT twin — a DUST effect
//! byte is another language, and pasting it as an IT effect would be
//! wrong — so they wear DUET's own header word over the same grammar:
//! `DUET DUST` and `DUET DUSK` (the IT face, byte for byte), `DUET SID`
//! and `DUET SW` (NOTE(3) INS(2) FX(2) PARAM(2), the bytes in hex). A
//! second DUET reads them back whole, the seam law applies exactly as
//! it does to ALT+P, and OpenMPT refuses them — which is right.
//!
//! THE READER'S ONE RULE (m64, s139): **the paste writes the fields the
//! clipboard CARRIES** — from the first field that holds anything to
//! the last, in the flattened field space THE MARK uses (`patsel.Rect`)
//! — so a notes-only text places notes and leaves the channel's
//! instruments, volumes and effects standing. The writer keeps
//! OpenMPT's own distinction (dots inside the marked window, spaces
//! outside it) for the programs that honour it; this reader does not
//! need it, and a hand-written text may use either.

const std = @import("std");
const duet = @import("duet");
const itf = duet.it.format;
const swmod = duet.sid.swmod;
const patedit = @import("patedit.zig");
const patsel = @import("patsel.zig");

/// What OpenMPT writes; the reader takes any header whose last three
/// characters are a format word (Schism writes `Pasted Pattern - IT`).
pub const HEADER_IT = "ModPlug Tracker  IT";
/// DUET's own headers: this word, then the column kind's name.
pub const HEADER_DUET = "DUET ";

/// The most a clipboard can carry into one paste. A pattern is at most
/// 256 rows; the cap is only there so a megabyte of text cannot ask
/// for a megabyte of cells.
pub const ROWS_CAP: usize = 4096;
pub const CHANS_CAP: usize = itf.MAX_CHANNELS;

/// The header's word, and what it means for the cells under it.
pub const Tag = enum {
    it,
    dust,
    dusk,
    sid,
    sw,

    pub fn word(self: Tag) []const u8 {
        return switch (self) {
            .it => "IT",
            .dust => "DUST",
            .dusk => "DUSK",
            .sid => "SID",
            .sw => "SW",
        };
    }

    pub fn kind(self: Tag) patedit.ColKind {
        return switch (self) {
            .it => .it,
            .dust => .syn,
            .dusk => .dusk,
            .sid, .sw => .sd,
        };
    }

    /// The IT face — NOTE INS VOL FX, five fields — or the SID face,
    /// NOTE INS FX PARAM, four.
    pub fn itFace(self: Tag) bool {
        return switch (self) {
            .it, .dust, .dusk => true,
            .sid, .sw => false,
        };
    }

    pub fn of(k: patedit.ColKind, sw: bool) Tag {
        return switch (k) {
            .it => .it,
            .syn => .dust,
            .dusk => .dusk,
            .sd => if (sw) .sw else .sid,
        };
    }

    fn fromWord(w: []const u8) ?Tag {
        inline for (@typeInfo(Tag).@"enum".fields) |f| {
            const tg: Tag = @enumFromInt(f.value);
            if (std.ascii.eqlIgnoreCase(w, tg.word())) return tg;
        }
        return null;
    }
};

/// The field indices of the two faces — the same order
/// `patedit.fields` walks, which is what makes the window arithmetic
/// below the mark's own.
const F_NOTE: usize = 0;
const F_INS: usize = 1;
const F_VOL: usize = 2; // IT face only
const IT_FX: usize = 3;
const IT_PARAM: usize = 4;
const SD_FX: usize = 2;
const SD_PARAM: usize = 3;

const HEX = "0123456789ABCDEF";

// ------------------------------------------------------------ the writer

/// The text for `clip` over its cells (`cells[r * clip.chans + c]`, as
/// `clipitem.Block.cells` is read). The caller frees it.
pub fn spell(alloc: std.mem.Allocator, clip: patsel.Clip, cells: []const itf.Cell) ![]u8 {
    std.debug.assert(cells.len >= clip.rows * clip.chans);
    const tag = Tag.of(clip.kind, clip.sw);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (tag == .it) {
        try out.appendSlice(alloc, HEADER_IT);
    } else {
        try out.appendSlice(alloc, HEADER_DUET);
        try out.appendSlice(alloc, tag.word());
    }
    try out.appendSlice(alloc, "\r\n");
    var r: usize = 0;
    while (r < clip.rows) : (r += 1) {
        var c: usize = 0;
        while (c < clip.chans) : (c += 1) {
            const cell = cells[r * clip.chans + c];
            try out.append(alloc, '|');
            if (tag.itFace())
                try spellItCell(&out, alloc, cell, clip, c)
            else
                try spellSidCell(&out, alloc, cell, clip, c, tag);
        }
        try out.appendSlice(alloc, "\r\n");
    }
    return out.toOwnedSlice(alloc);
}

/// NOTE(3) INS(2) VOL(3) FX(3): dots where a held field is empty,
/// spaces where the mark did not reach — OpenMPT's own two glyphs.
fn spellItCell(out: *std.ArrayList(u8), alloc: std.mem.Allocator, cell: itf.Cell, clip: patsel.Clip, c: usize) !void {
    var b: [3]u8 = undefined;
    if (!clip.holds(c, F_NOTE)) {
        try out.appendSlice(alloc, "   ");
    } else if (cell.note == 0) {
        try out.appendSlice(alloc, "...");
    } else {
        try out.appendSlice(alloc, itf.noteText(cell.note, &b));
    }
    if (!clip.holds(c, F_INS)) {
        try out.appendSlice(alloc, "  ");
    } else if (cell.ins == 0) {
        try out.appendSlice(alloc, "..");
    } else {
        // Schism's own encoding: the tens digit runs past '9' for a
        // byte over 99, which no IT cell holds — but a byte is a byte
        try out.append(alloc, '0' + cell.ins / 10);
        try out.append(alloc, '0' + cell.ins % 10);
    }
    if (!clip.holds(c, F_VOL)) {
        try out.appendSlice(alloc, "   ");
    } else if (cell.volcmd == .none) {
        try out.appendSlice(alloc, "...");
    } else {
        try out.appendSlice(alloc, itf.volText(cell.volcmd, cell.volparam, &b));
    }
    // the effect is a PAIR of cursor stops and one group of text: the
    // group travels when either stop is held, and carries both bytes
    if (!clip.holds(c, IT_FX) and !clip.holds(c, IT_PARAM)) {
        try out.appendSlice(alloc, "   ");
    } else if (cell.fx != 0) {
        try out.appendSlice(alloc, itf.fxText(cell.fx, cell.fxparam, &b));
    } else if (cell.fxparam != 0) {
        // OpenMPT's spelling of a value with no letter over it
        try out.append(alloc, '.');
        try out.append(alloc, HEX[cell.fxparam >> 4]);
        try out.append(alloc, HEX[cell.fxparam & 15]);
    } else {
        try out.appendSlice(alloc, "...");
    }
}

/// NOTE(3) INS(2) FX(2) PARAM(2), the bytes in hex — the SD dialect's
/// own shape (`grid.zig`'s `.sd`/`.sw` layout), which only DUET reads.
fn spellSidCell(out: *std.ArrayList(u8), alloc: std.mem.Allocator, cell: itf.Cell, clip: patsel.Clip, c: usize, tag: Tag) !void {
    var b: [3]u8 = undefined;
    if (!clip.holds(c, F_NOTE)) {
        try out.appendSlice(alloc, "   ");
    } else if (cell.note == 0) {
        try out.appendSlice(alloc, "...");
    } else if (tag == .sw) {
        try out.appendSlice(alloc, swmod.noteText(cell.note, &b));
    } else {
        // an SD cell of a hybrid holds an IT note byte (M7 maps it at
        // playback), so it spells like the IT columns beside it
        try out.appendSlice(alloc, itf.noteText(cell.note, &b));
    }
    try hexPiece(out, alloc, clip.holds(c, F_INS), cell.ins != 0, cell.ins);
    try hexPiece(out, alloc, clip.holds(c, SD_FX), cell.fx != 0, cell.fx);
    try hexPiece(out, alloc, clip.holds(c, SD_PARAM), cell.fxparam != 0, cell.fxparam);
}

fn hexPiece(out: *std.ArrayList(u8), alloc: std.mem.Allocator, held: bool, used: bool, v: u8) !void {
    if (!held) {
        try out.appendSlice(alloc, "  ");
    } else if (!used) {
        try out.appendSlice(alloc, "..");
    } else {
        try out.append(alloc, HEX[v >> 4]);
        try out.append(alloc, HEX[v & 15]);
    }
}

// ------------------------------------------------------------ the reader

pub const Parsed = struct {
    clip: patsel.Clip,
    /// `cells[r * clip.chans + c]`; the caller frees it.
    cells: []itf.Cell,
    /// Pieces the text carried that DUET could not take: an effect from
    /// an XM/MOD block (another alphabet), a volume command DUET's IT
    /// column has no word for, a note it cannot read.
    dropped: usize = 0,
    /// The header named XM or MOD — the effects were dropped wholesale.
    foreign: bool = false,
};

pub const Error = error{
    /// No header DUET knows, or no `|` row under it.
    NotAPatternBlock,
    /// Rows, and nothing in them.
    EmptyBlock,
    OutOfMemory,
};

/// The clipboard's text as a clip. The window (`clip.col0..col1`) is
/// the span of fields the text CARRIES — the reader's one rule.
pub fn parse(alloc: std.mem.Allocator, text: []const u8) Error!Parsed {
    var lines = std.mem.splitScalar(u8, text, '\n');
    // the header: the first line that says anything
    var head: []const u8 = "";
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0) continue;
        head = l;
        break;
    }
    const hd = headerOf(head) orelse return error.NotAPatternBlock;
    const tag = hd.tag;
    const nf: usize = if (tag.itFace()) 5 else 4;

    // ONE pass to size it: the rows are the `|` lines that follow, the
    // width is the widest of them
    var rows: usize = 0;
    var chans: usize = 0;
    var body = lines; // a copy of the iterator, standing after the header
    while (body.next()) |raw| {
        const l = rowLine(raw) orelse break;
        rows += 1;
        chans = @max(chans, std.mem.count(u8, l, "|"));
        if (rows >= ROWS_CAP) break;
    }
    if (rows == 0) return error.NotAPatternBlock;
    chans = @min(chans, CHANS_CAP);

    const cells = try alloc.alloc(itf.Cell, rows * chans);
    errdefer alloc.free(cells);
    @memset(cells, .{});
    var dropped: usize = 0;

    var sw_table: ?NoteTable = null;
    if (tag == .sw) sw_table = NoteTable.build();

    var r: usize = 0;
    while (r < rows) : (r += 1) {
        const l = rowLine(lines.next().?).?;
        var groups = std.mem.splitScalar(u8, l[1..], '|'); // after the leading bar
        var c: usize = 0;
        while (groups.next()) |g| : (c += 1) {
            if (c >= chans) break;
            const cell = &cells[r * chans + c];
            if (tag.itFace()) {
                dropped += parseItCell(cell, g, hd.foreign);
            } else {
                dropped += parseSidCell(cell, g, tag, if (sw_table) |*tbl| tbl else null);
            }
        }
    }

    // THE WINDOW: what the text carries, in the mark's flattened space
    var col0: usize = std.math.maxInt(usize);
    var col1: usize = 0;
    r = 0;
    while (r < rows) : (r += 1) {
        var c: usize = 0;
        while (c < chans) : (c += 1) {
            const cell = cells[r * chans + c];
            var f: usize = 0;
            while (f < nf) : (f += 1) {
                if (!fieldUsed(cell, f, tag.itFace())) continue;
                col0 = @min(col0, c * nf + f);
                col1 = @max(col1, c * nf + f);
            }
        }
    }
    if (col0 == std.math.maxInt(usize)) return error.EmptyBlock;

    return .{
        .clip = .{
            .rows = rows,
            .chans = chans,
            .col0 = col0,
            .col1 = col1,
            .nf = nf,
            .kind = tag.kind(),
            .sw = tag == .sw,
        },
        .cells = cells,
        .dropped = dropped,
        .foreign = hd.foreign,
    };
}

const Header = struct { tag: Tag, foreign: bool };

/// `DUET <KIND>`, or anything ending in one of OpenMPT's right-aligned
/// format words. XM and MOD blocks read, but their effect letters are
/// another alphabet and are dropped with a count.
fn headerOf(line: []const u8) ?Header {
    if (line.len > HEADER_DUET.len and std.ascii.eqlIgnoreCase(line[0..HEADER_DUET.len], HEADER_DUET)) {
        const w = std.mem.trim(u8, line[HEADER_DUET.len..], " ");
        return .{ .tag = Tag.fromWord(w) orelse return null, .foreign = false };
    }
    if (line.len < 3) return null;
    const w = line[line.len - 3 ..];
    if (std.ascii.eqlIgnoreCase(w, " IT") or std.ascii.eqlIgnoreCase(w, "S3M") or std.ascii.eqlIgnoreCase(w, "MPT"))
        return .{ .tag = .it, .foreign = false };
    if (std.ascii.eqlIgnoreCase(w, " XM") or std.ascii.eqlIgnoreCase(w, "MOD"))
        return .{ .tag = .it, .foreign = true };
    return null;
}

/// A row is a line that begins with `|` (leading blanks forgiven).
fn rowLine(raw: []const u8) ?[]const u8 {
    var l = std.mem.trim(u8, raw, " \t\r");
    if (l.len == 0 or l[0] != '|') return null;
    // a closing bar after the last cell is not a channel
    if (l.len > 1 and l[l.len - 1] == '|') l = l[0 .. l.len - 1];
    return l;
}

/// Is this field written? The effect and its value are a pair: a
/// letter with a zero value still means "this effect", so the value
/// stop counts as carried whenever the letter is.
fn fieldUsed(cell: itf.Cell, f: usize, it_face: bool) bool {
    if (it_face) {
        return switch (f) {
            F_NOTE => cell.note != 0,
            F_INS => cell.ins != 0,
            F_VOL => cell.volcmd != .none,
            IT_FX => cell.fx != 0,
            IT_PARAM => cell.fx != 0 or cell.fxparam != 0,
            else => false,
        };
    }
    return switch (f) {
        F_NOTE => cell.note != 0,
        F_INS => cell.ins != 0,
        SD_FX => cell.fx != 0,
        SD_PARAM => cell.fx != 0 or cell.fxparam != 0,
        else => false,
    };
}

/// The group padded to its width with spaces, so a hand-written `|C-5`
/// reads as a note with nothing after it (the strict parsers want all
/// eleven characters; this one forgives).
fn padded(comptime n: usize, g: []const u8) [n]u8 {
    var b: [n]u8 = @splat(' ');
    const m = @min(n, g.len);
    @memcpy(b[0..m], g[0..m]);
    return b;
}

fn blank(s: []const u8) bool {
    for (s) |ch| {
        if (ch != '.' and ch != ' ') return false;
    }
    return true;
}

/// One IT-face cell out of its group; returns how many pieces were
/// dropped.
fn parseItCell(cell: *itf.Cell, g: []const u8, foreign: bool) usize {
    const b = padded(11, g);
    var dropped: usize = 0;
    switch (parseNoteIt(b[0..3])) {
        .empty => {},
        .note => |n| cell.note = n,
        .invalid => dropped += 1,
    }
    cell.ins = parseInsDec(b[3..5]);
    switch (parseVol(b[5..8])) {
        .empty => {},
        .vol => |v| {
            cell.volcmd = v.cmd;
            cell.volparam = v.param;
        },
        .invalid => dropped += 1,
    }
    switch (parseFx(b[8..11])) {
        .empty => {},
        .fx => |x| {
            if (foreign) {
                dropped += 1;
            } else {
                cell.fx = x.fx;
                cell.fxparam = x.param;
            }
        },
        .invalid => dropped += 1,
    }
    return dropped;
}

/// One SID-face cell: the note in its own dialect's names, the three
/// bytes in hex.
fn parseSidCell(cell: *itf.Cell, g: []const u8, tag: Tag, sw_table: ?*const NoteTable) usize {
    const b = padded(9, g);
    var dropped: usize = 0;
    if (tag == .sw) {
        switch (sw_table.?.lookup(b[0..3])) {
            .empty => {},
            .note => |n| cell.note = n,
            .invalid => dropped += 1,
        }
    } else {
        switch (parseNoteIt(b[0..3])) {
            .empty => {},
            .note => |n| cell.note = n,
            .invalid => dropped += 1,
        }
    }
    cell.ins = parseHex2(b[3..5]);
    cell.fx = parseHex2(b[5..7]);
    cell.fxparam = parseHex2(b[7..9]);
    return dropped;
}

const NoteRead = union(enum) { empty, note: u8, invalid };

/// A note name into its pieces: the semitone (0..11, the accidental
/// applied) and the octave digit. `C-5`, `c#5`, `Db5`, `B-3`.
const NoteName = struct { semi: i8, oct: u8 };

fn noteName(tok: *const [3]u8) ?NoteName {
    const semi: i8 = switch (std.ascii.toUpper(tok[0])) {
        'C' => 0,
        'D' => 2,
        'E' => 4,
        'F' => 5,
        'G' => 7,
        'A' => 9,
        'B' => 11,
        else => return null,
    };
    const acc: i8 = switch (tok[1]) {
        '#' => 1,
        'b' => -1,
        '-', ' ', '.' => 0,
        else => return null,
    };
    if (!std.ascii.isDigit(tok[2])) return null;
    return .{ .semi = semi + acc, .oct = tok[2] - '0' };
}

/// IT's numbering: C-0 = 1, C-5 = 61 (middle C), B-9 = 120; the three
/// stop glyphs; OpenMPT's `PC ` parameter control has no home here.
fn parseNoteIt(tok: *const [3]u8) NoteRead {
    if (blank(tok)) return .empty;
    if (std.mem.eql(u8, tok, "===")) return .{ .note = itf.NOTE_OFF };
    if (std.mem.eql(u8, tok, "^^^")) return .{ .note = itf.NOTE_CUT };
    if (std.mem.eql(u8, tok, "~~~")) return .{ .note = itf.NOTE_FADE };
    const nn = noteName(tok) orelse return .invalid;
    const n: i16 = @as(i16, nn.oct) * 12 + nn.semi;
    if (n < 0 or n > 119) return .invalid;
    return .{ .note = @intCast(n + 1) };
}

/// Every SW note byte's own spelling, so the SW face reads back exactly
/// what `swmod.noteText` wrote — the names AND the mnemonics (`vb3`,
/// `gt+`, `===`). A hand-written name goes through the same door once
/// it is put in canonical form.
const NoteTable = struct {
    t: [256][3]u8,

    fn build() NoteTable {
        var nt: NoteTable = .{ .t = undefined };
        var b: [3]u8 = undefined;
        var i: usize = 0;
        while (i < 256) : (i += 1) {
            nt.t[i] = "???".*;
            if (i == 0) continue;
            const s = swmod.noteText(@intCast(i), &b);
            if (s.len == 3) nt.t[i] = s[0..3].*;
        }
        return nt;
    }

    fn find(self: *const NoteTable, tok: *const [3]u8) ?u8 {
        var i: usize = 1;
        while (i < 256) : (i += 1) {
            if (std.mem.eql(u8, &self.t[i], tok) and !std.mem.eql(u8, tok, "???")) return @intCast(i);
        }
        return null;
    }

    fn lookup(self: *const NoteTable, tok: *const [3]u8) NoteRead {
        if (blank(tok)) return .empty;
        if (self.find(tok)) |n| return .{ .note = n };
        // not a mnemonic: a name in some spelling — canonical form is
        // the sharp of its semitone, which is what the table holds
        const nn = noteName(tok) orelse return .invalid;
        var semi: i16 = nn.semi;
        var oct: i16 = nn.oct;
        if (semi < 0) {
            semi += 12;
            oct -= 1;
        } else if (semi > 11) {
            semi -= 12;
            oct += 1;
        }
        if (oct < 0 or oct > 9) return .invalid;
        const names = "C-C#D-D#E-F-F#G-G#A-A#B-";
        const can = [3]u8{ names[@intCast(semi * 2)], names[@intCast(semi * 2 + 1)], '0' + @as(u8, @intCast(oct)) };
        if (self.find(&can)) |n| return .{ .note = n };
        return .invalid;
    }
};

/// Schism's decoding of OpenMPT's decimal instrument: tens `0`..`I`,
/// ones `0`..`9`. Blank or unreadable is no instrument.
fn parseInsDec(tok: *const [2]u8) u8 {
    if (blank(tok)) return 0;
    if (tok[0] < '0' or tok[0] > 'I' or tok[1] < '0' or tok[1] > '9') return 0;
    const v: u16 = @as(u16, tok[0] - '0') * 10 + (tok[1] - '0');
    return if (v > 255) 0 else @intCast(v);
}

fn parseHex2(tok: *const [2]u8) u8 {
    if (blank(tok)) return 0;
    const hi = std.fmt.charToDigit(tok[0], 16) catch return 0;
    const lo = std.fmt.charToDigit(tok[1], 16) catch return 0;
    return hi * 16 + lo;
}

fn parseDec2(tok: *const [2]u8) u8 {
    var v: u8 = 0;
    for (tok) |ch| {
        v *= 10;
        if (std.ascii.isDigit(ch)) v += ch - '0';
    }
    return v;
}

const VolRead = union(enum) { empty, vol: struct { cmd: itf.VolCmd, param: u8 }, invalid };

/// The volume column: IT's ten letters (OpenMPT's `u`/`l`/`r`/`o` are
/// XM's and MPTM's — DUET's IT column has no word for them).
fn parseVol(tok: *const [3]u8) VolRead {
    if (tok[0] == '.' or tok[0] == ' ') return .empty;
    const cmd: itf.VolCmd = switch (std.ascii.toLower(tok[0])) {
        'v' => .vol,
        'p' => .pan,
        'a' => .fine_vol_up,
        'b' => .fine_vol_down,
        'c' => .vol_slide_up,
        'd' => .vol_slide_down,
        'e' => .porta_down,
        'f' => .porta_up,
        'g' => .tone_porta,
        'h' => .vibrato,
        else => return .invalid,
    };
    return .{ .vol = .{ .cmd = cmd, .param = parseDec2(tok[1..3]) } };
}

const FxRead = union(enum) { empty, fx: struct { fx: u8, param: u8 }, invalid };

/// The effect: `A`..`Z` + two hex digits; `.` + digits is a value with
/// no letter over it (OpenMPT's spelling); `a`..`d` lowercase are
/// DUET's four sends, as the grid spells them (M33).
fn parseFx(tok: *const [3]u8) FxRead {
    const param = parseHex2(tok[1..3]);
    switch (tok[0]) {
        '.', ' ' => return if (param == 0) .empty else .{ .fx = .{ .fx = 0, .param = param } },
        'A'...'Z' => return .{ .fx = .{ .fx = tok[0] - 'A' + 1, .param = param } },
        'a'...'d' => {
            const i = tok[0] - 'a';
            const amount = param & itf.DUET_SEND_VAL;
            return .{ .fx = .{
                .fx = itf.DUET_SEND_FX[i / 2],
                .param = amount | (if (i & 1 != 0) itf.DUET_SEND_PAIR else 0),
            } };
        },
        'e'...'z' => return .{ .fx = .{ .fx = tok[0] - 'a' + 1, .param = param } },
        else => return .invalid,
    }
}

// ------------------------------------------------------------------ tests

const t = std.testing;

fn clipOf(kind: patedit.ColKind, sw: bool, rows: usize, chans: usize) patsel.Clip {
    const nf: usize = patedit.fields(kind).len;
    return .{ .rows = rows, .chans = chans, .col0 = 0, .col1 = chans * nf - 1, .nf = nf, .kind = kind, .sw = sw };
}

test "XXIV: an IT block round-trips through OpenMPT's text, every field" {
    const cells = [_]itf.Cell{
        .{ .note = 61, .ins = 1, .volcmd = .vol, .volparam = 64, .fx = 1, .fxparam = 0x0F }, // C-5 01 v64 A0F
        .{ .note = itf.NOTE_OFF, .ins = 10 }, // === 10 (decimal!)
        .{ .note = 62, .volcmd = .pan, .volparam = 32, .fx = 19, .fxparam = 0xD1 }, // C#5 p32 SD1
        .{ .fxparam = 0x40 }, // a value with no letter: .40
        .{ .note = itf.NOTE_CUT, .fx = itf.DUET_SEND_FX[1], .fxparam = 0x64 | itf.DUET_SEND_PAIR }, // ^^^ + send d64
        .{}, // empty
    };
    const clip = clipOf(.it, false, 3, 2);
    const text = try spell(t.allocator, clip, &cells);
    defer t.allocator.free(text);
    try t.expectEqualStrings(
        "ModPlug Tracker  IT\r\n" ++
            "|C-501v64A0F|===10......\r\n" ++
            "|C#5..p32SD1|........" ++ ".40\r\n" ++
            "|^^^.....d64|...........\r\n",
        text,
    );
    const p = try parse(t.allocator, text);
    defer t.allocator.free(p.cells);
    try t.expectEqual(@as(usize, 3), p.clip.rows);
    try t.expectEqual(@as(usize, 2), p.clip.chans);
    try t.expectEqual(@as(usize, 5), p.clip.nf);
    try t.expectEqual(patedit.ColKind.it, p.clip.kind);
    try t.expect(!p.clip.sw);
    try t.expectEqual(@as(usize, 0), p.dropped);
    for (cells, 0..) |c, i| try t.expectEqual(c, p.cells[i]);
    // the window is what the text carries: everything, here
    try t.expectEqual(@as(usize, 0), p.clip.col0);
    try t.expectEqual(@as(usize, 9), p.clip.col1);
}

test "XXIV: the window is the span of fields the text carries" {
    // a melody tool's text: notes only, dots everywhere else
    const melody =
        "ModPlug Tracker  IT\n" ++
        "|C-5........\n" ++
        "|...........\n" ++
        "|E-5........\n" ++
        "|G-5........\n";
    const p = try parse(t.allocator, melody);
    defer t.allocator.free(p.cells);
    try t.expectEqual(@as(usize, 4), p.clip.rows);
    try t.expectEqual(@as(usize, 1), p.clip.chans);
    try t.expectEqual(@as(usize, 0), p.clip.col0);
    try t.expectEqual(@as(usize, 0), p.clip.col1); // the NOTE field alone
    try t.expectEqual(@as(u8, 61), p.cells[0].note);
    try t.expectEqual(@as(u8, 0), p.cells[1].note);
    try t.expectEqual(@as(u8, 65), p.cells[2].note);
    try t.expectEqual(@as(u8, 68), p.cells[3].note);

    // a volume-only block: the writer spells spaces outside the mark,
    // the reader finds the one field that carries anything
    const cells = [_]itf.Cell{
        .{ .note = 61, .volcmd = .vol, .volparam = 40 },
        .{ .note = 63, .volcmd = .vol, .volparam = 20 },
    };
    var clip = clipOf(.it, false, 2, 1);
    clip.col0 = 2;
    clip.col1 = 2;
    const text = try spell(t.allocator, clip, &cells);
    defer t.allocator.free(text);
    try t.expectEqualStrings("ModPlug Tracker  IT\r\n|     v40   \r\n|     v20   \r\n", text);
    const q = try parse(t.allocator, text);
    defer t.allocator.free(q.cells);
    try t.expectEqual(@as(usize, 2), q.clip.col0);
    try t.expectEqual(@as(usize, 2), q.clip.col1);
    try t.expectEqual(@as(u8, 0), q.cells[0].note); // the note did not travel
    try t.expectEqual(itf.VolCmd.vol, q.cells[1].volcmd);
    try t.expectEqual(@as(u8, 20), q.cells[1].volparam);

    // an effect letter with a zero value still carries its value stop
    const eff = "Pasted Pattern - IT\r\n|C-5.....A00\r\n";
    const e = try parse(t.allocator, eff);
    defer t.allocator.free(e.cells);
    try t.expectEqual(@as(usize, 0), e.clip.col0);
    try t.expectEqual(@as(usize, 4), e.clip.col1);
}

test "XXIV: the reader forgives what a hand or another tracker writes" {
    // Schism's header, bare newlines, lowercase, a flat, a short cell,
    // ragged rows, a stray blank line at the end
    const text =
        "Pasted Pattern - IT\n" ++
        "|c#5|Db5........\n" ++
        "|B-3\n" ++
        "\n";
    const p = try parse(t.allocator, text);
    defer t.allocator.free(p.cells);
    try t.expectEqual(@as(usize, 2), p.clip.rows);
    try t.expectEqual(@as(usize, 2), p.clip.chans);
    try t.expectEqual(@as(u8, 62), p.cells[0].note); // C#5
    try t.expectEqual(@as(u8, 62), p.cells[1].note); // Db5 is the same note
    try t.expectEqual(@as(u8, 48), p.cells[2].note); // B-3
    try t.expectEqual(@as(u8, 0), p.cells[3].note); // the ragged row's missing cell

    // an XM block: notes and instruments read, the effects are another
    // alphabet and are counted out
    const xm = "ModPlug Tracker  XM\r\n|C-401v40105|D-4..v40...\r\n";
    const x = try parse(t.allocator, xm);
    defer t.allocator.free(x.cells);
    try t.expect(x.foreign);
    try t.expectEqual(@as(usize, 1), x.dropped);
    try t.expectEqual(@as(u8, 49), x.cells[0].note);
    try t.expectEqual(@as(u8, 1), x.cells[0].ins);
    try t.expectEqual(@as(u8, 0), x.cells[0].fx);
    try t.expectEqual(itf.VolCmd.vol, x.cells[1].volcmd);
    try t.expectEqual(@as(usize, 0), x.clip.col0);
    try t.expectEqual(@as(usize, 7), x.clip.col1); // ch 2's volume

    // a volume word DUET has no column for is dropped, not invented
    const u = "ModPlug Tracker MPT\r\n|C-5..u12...\r\n";
    const uu = try parse(t.allocator, u);
    defer t.allocator.free(uu.cells);
    try t.expectEqual(@as(usize, 1), uu.dropped);
    try t.expectEqual(itf.VolCmd.none, uu.cells[0].volcmd);
}

test "XXIV: what is not a block says so" {
    try t.expectError(error.NotAPatternBlock, parse(t.allocator, "hello world\n"));
    try t.expectError(error.NotAPatternBlock, parse(t.allocator, ""));
    try t.expectError(error.NotAPatternBlock, parse(t.allocator, "ModPlug Tracker  IT\r\n"));
    try t.expectError(error.NotAPatternBlock, parse(t.allocator, "DUET NOPE\r\n|C-5\r\n"));
    // a real header with rows of nothing: a block, and an empty one
    try t.expectError(error.EmptyBlock, parse(t.allocator, "ModPlug Tracker  IT\r\n|...........|...........\r\n"));
}

test "XXIV: the four SID-side kinds wear DUET's word and come back byte-exact" {
    // DUST and DUSK: the IT face under their own header
    const syn = [_]itf.Cell{
        .{ .note = 61, .ins = 2, .fx = 4, .fxparam = 0x83 }, // D02 + a DUST effect byte
        .{ .note = 73, .volcmd = .vol, .volparam = 50 },
    };
    const sc = clipOf(.syn, false, 2, 1);
    const st = try spell(t.allocator, sc, &syn);
    defer t.allocator.free(st);
    try t.expect(std.mem.startsWith(u8, st, "DUET DUST\r\n|C-502...D83\r\n"));
    const sp = try parse(t.allocator, st);
    defer t.allocator.free(sp.cells);
    try t.expectEqual(patedit.ColKind.syn, sp.clip.kind);
    for (syn, 0..) |c, i| try t.expectEqual(c, sp.cells[i]);

    const kc = clipOf(.dusk, false, 1, 1);
    const kt = try spell(t.allocator, kc, syn[0..1]);
    defer t.allocator.free(kt);
    try t.expect(std.mem.startsWith(u8, kt, "DUET DUSK\r\n"));
    const kp = try parse(t.allocator, kt);
    defer t.allocator.free(kp.cells);
    try t.expectEqual(patedit.ColKind.dusk, kp.clip.kind);

    // a hybrid's SID column: an IT note, a pool index, the SD bytes —
    // the $17 small-FX escape included, verbatim
    const sd = [_]itf.Cell{
        .{ .note = 49, .ins = 0x3F, .fx = 0x17, .fxparam = 0x9F },
        .{ .note = itf.NOTE_OFF, .ins = 3, .fx = 0x03, .fxparam = 0x48 },
        .{ .ins = 0x41 },
    };
    const dc = clipOf(.sd, false, 3, 1);
    const dt = try spell(t.allocator, dc, &sd);
    defer t.allocator.free(dt);
    try t.expectEqualStrings("DUET SID\r\n|C-43F179F\r\n|===030348\r\n|...41....\r\n", dt);
    const dp = try parse(t.allocator, dt);
    defer t.allocator.free(dp.cells);
    try t.expectEqual(patedit.ColKind.sd, dp.clip.kind);
    try t.expect(!dp.clip.sw);
    try t.expectEqual(@as(usize, 4), dp.clip.nf);
    for (sd, 0..) |c, i| try t.expectEqual(c, dp.cells[i]);

    // a SID-Wizard phrase: SW's own note bytes and mnemonics
    const sw = [_]itf.Cell{
        .{ .note = 49, .ins = 1, .fx = 0x0A, .fxparam = 0x80 }, // C-5 in SW's numbering
        .{ .note = 0x63, .fx = 0x27 }, // vb3 + a small-FX (no parameter)
        .{ .note = 0x7D }, // gt+
        .{ .note = 0x7E, .ins = 0x3F }, // === (gate off) + legato
    };
    const wc = clipOf(.sd, true, 4, 1);
    const wt = try spell(t.allocator, wc, &sw);
    defer t.allocator.free(wt);
    try t.expectEqualStrings("DUET SW\r\n|C-5010A80\r\n|vb3..27..\r\n|gt+......\r\n|===3F....\r\n", wt);
    const wp = try parse(t.allocator, wt);
    defer t.allocator.free(wp.cells);
    try t.expect(wp.clip.sw);
    try t.expectEqual(patedit.ColKind.sd, wp.clip.kind);
    for (sw, 0..) |c, i| try t.expectEqual(c, wp.cells[i]);

    // ... and a hand-written SW note lands through the same table
    const hp = try parse(t.allocator, "DUET SW\n|db5\n");
    defer t.allocator.free(hp.cells);
    try t.expectEqual(@as(u8, 50), hp.cells[0].note); // C#5 in SW's numbering
}

test "XXIV: a multi-channel mark that starts and ends mid-column keeps its shape" {
    // ch 1 from the VOLUME on, ch 2 up to the INSTRUMENT: the flattened
    // window 2..6 of a two-channel IT clip
    const cells = [_]itf.Cell{
        .{ .note = 61, .ins = 1, .volcmd = .vol, .volparam = 64, .fx = 1, .fxparam = 0x0F },
        .{ .note = 63, .ins = 2, .volcmd = .vol, .volparam = 32, .fx = 2, .fxparam = 0x10 },
    };
    var clip = clipOf(.it, false, 1, 2);
    clip.col0 = 2;
    clip.col1 = 6;
    const text = try spell(t.allocator, clip, &cells);
    defer t.allocator.free(text);
    try t.expectEqualStrings("ModPlug Tracker  IT\r\n|     v64A0F|D-502      \r\n", text);
    const p = try parse(t.allocator, text);
    defer t.allocator.free(p.cells);
    try t.expectEqual(@as(usize, 2), p.clip.col0);
    try t.expectEqual(@as(usize, 6), p.clip.col1);
    try t.expectEqual(@as(u8, 0), p.cells[0].note);
    try t.expectEqual(@as(u8, 0x0F), p.cells[0].fxparam);
    try t.expectEqual(@as(u8, 63), p.cells[1].note);
    try t.expectEqual(@as(u8, 2), p.cells[1].ins);
    try t.expectEqual(itf.VolCmd.none, p.cells[1].volcmd);
}
