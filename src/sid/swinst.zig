//! SID-Wizard instrument (.swi) — parse + typed access.
//!
//! Format fully validated against all 324 SW 1.97 example instruments and
//! the SWMconvert.c loader (see docs/RESEARCH-SIDWIZARD.md). An instrument
//! is a self-referential byte block: every table pointer, jump target and
//! gate-off pointer is an offset from the instrument base, exactly as the
//! 6502 player indexes it. We therefore KEEP the raw bytes and let the
//! voice runtime index them 6502-style; the typed accessors below are for
//! loaders and the UI.
//!
//! .swi file layout:      in-module (SWM) layout is identical minus the
//!   [0..2]  $A1 $04      2-byte C64 load address:
//!   [2..]   body         body[0..size] data, body[size] = size byte
//!   [-8..]  8-char name  (size byte sits where the filter table's $FF
//!                         terminator would be; we restore the $FF)
//!
//! SID-Wizard is WTF-licensed (Hermit / Mihaly Horvath) — ported freely
//! with credit.

const std = @import("std");

/// maxinstsize in SWM-spec.src — instrument data incl. terminator.
pub const MAX_SIZE = 128;
pub const NAME_LEN = 8;

/// Header byte offsets (SWM-spec.src lines 71-96).
pub const OFF_CTRL = 0x00;
pub const OFF_HR_AD = 0x01;
pub const OFF_HR_SR = 0x02;
pub const OFF_AD = 0x03;
pub const OFF_SR = 0x04;
pub const OFF_VIB = 0x05; // rate lo-nibble | amplitude hi-nibble
pub const OFF_VIB_DELAY = 0x06; // delay (vib types 1-3) or amp increment (type 0)
pub const OFF_ARP_SPEED = 0x07; // &$3F speed; $40 PW multispeed; $80 filter too
pub const OFF_DEF_CHORD = 0x08;
pub const OFF_OCTAVE = 0x09; // 2's complement semitones
pub const OFF_PW_PTR = 0x0A; // instrument-relative
pub const OFF_FLT_PTR = 0x0B; // instrument-relative
pub const OFF_GATEOFF_WF = 0x0C; // instrument-relative, 0 = unused
pub const OFF_GATEOFF_PW = 0x0D;
pub const OFF_GATEOFF_FLT = 0x0E;
pub const OFF_FRAME1_WF = 0x0F;
pub const WF_TABLE = 0x10; // WFTABLEPOS — hardwired

/// Instrument control byte (byte 0) — SWMconvert.c SWMinstrumentControlFlags.
pub const Ctrl = packed struct(u8) {
    hr_timer: u2, // frames of hard restart before note start (0..2)
    staccato: u1, // HR writes waveform $18 (test mute) during HR phase
    frame1_wf: u1, // 1st-frame waveform enable (byte $0F used)
    vib_type: u2, // 0 increasing, 1 normal/delayed, 2 down, 3 up
    pw_no_reset: u1, // PW table NOT reset at note start (unless ins selected)
    flt_no_reset: u1,
};

pub const SwInstrument = struct {
    /// data[0..size] = instrument bytes, data[size] = $FF (restored
    /// terminator). Bytes past that are $FF so degenerate reads behave
    /// like table-end instead of UB.
    data: [MAX_SIZE]u8,
    /// size of the instrument without name (= offset of the terminator).
    size: u8,
    name: [NAME_LEN]u8,

    // ---- 6502-style access (the voice runtime uses only this) ----------

    /// inst[i] as the player reads it. Reads past the buffer (degenerate
    /// pointers/jumps; the C64 would read the NEXT instrument's memory)
    /// yield $FF = table end, parking the table deterministically.
    pub inline fn byte(self: *const SwInstrument, i: u8) u8 {
        if (i >= MAX_SIZE) return 0xFF;
        return self.data[i];
    }

    // ---- typed header accessors (loader + UI) --------------------------

    pub fn ctrl(self: *const SwInstrument) Ctrl {
        return @bitCast(self.data[OFF_CTRL]);
    }
    pub fn octaveShift(self: *const SwInstrument) i8 {
        return @bitCast(self.data[OFF_OCTAVE]);
    }
    pub fn arpSpeed(self: *const SwInstrument) u8 {
        return self.data[OFF_ARP_SPEED] & 0x3F;
    }
    pub fn pwMultispeed(self: *const SwInstrument) bool {
        return self.data[OFF_ARP_SPEED] & 0x40 != 0;
    }
    pub fn fltMultispeed(self: *const SwInstrument) bool {
        return self.data[OFF_ARP_SPEED] & 0x80 != 0;
    }
    pub fn vibAmplitude(self: *const SwInstrument) u4 {
        return @truncate(self.data[OFF_VIB] >> 4);
    }
    pub fn vibRate(self: *const SwInstrument) u4 {
        return @truncate(self.data[OFF_VIB]);
    }

    /// Trimmed name (drops trailing spaces/zeros).
    pub fn nameTrim(self: *const SwInstrument) []const u8 {
        var end: usize = NAME_LEN;
        while (end > 0 and (self.name[end - 1] == ' ' or self.name[end - 1] == 0)) end -= 1;
        return self.name[0..end];
    }

    // ---- table views (UI/dump; the runtime walks raw bytes) ------------

    pub const Row = [3]u8;

    /// 3-byte rows of a table starting at instrument offset `start`,
    /// ending at the first row whose first byte is $FF (or `limit`).
    fn tableRows(self: *const SwInstrument, start: u8, limit: u8) []const Row {
        var i: usize = start;
        var n: usize = 0;
        while (i + 2 < limit and self.data[i] != 0xFF) : (i += 3) n += 1;
        const base: [*]const Row = @ptrCast(self.data[start..].ptr);
        return base[0..n];
    }

    pub fn wfTable(self: *const SwInstrument) []const Row {
        return self.tableRows(WF_TABLE, self.data[OFF_PW_PTR]);
    }
    pub fn pwTable(self: *const SwInstrument) []const Row {
        return self.tableRows(self.data[OFF_PW_PTR], self.data[OFF_FLT_PTR]);
    }
    pub fn fltTable(self: *const SwInstrument) []const Row {
        return self.tableRows(self.data[OFF_FLT_PTR], self.size);
    }

    /// Row index of an instrument-relative gate-off pointer into a table
    /// starting at `table_base`, or null when the pointer is 0/invalid.
    pub fn gateoffRow(self: *const SwInstrument, ptr_off: u8, table_base: u8) ?usize {
        const p = self.data[ptr_off];
        if (p == 0 or p < table_base) return null;
        return (p - table_base) / 3;
    }
};

pub const ParseError = error{
    TooShort,
    TooLong,
    BadSizeByte,
    BadTablePointers,
    UnterminatedTable,
};

/// Parse an instrument body (in-module layout: data + size byte at
/// [size]) plus its name. Restores the $FF terminator the module/file
/// format replaced with the size byte.
pub fn parseBody(body: []const u8, name: *const [NAME_LEN]u8) ParseError!SwInstrument {
    // smallest real instrument: 16 header + 3 empty tables ($FF,$FF,size)
    if (body.len < WF_TABLE + 3) return ParseError.TooShort;
    if (body.len > MAX_SIZE) return ParseError.TooLong;
    const size: u8 = @intCast(body.len - 1);
    if (body[size] != size) return ParseError.BadSizeByte;

    var inst = SwInstrument{
        .data = @splat(0xFF),
        .size = size,
        .name = name.*,
    };
    @memcpy(inst.data[0..size], body[0..size]);
    inst.data[size] = 0xFF; // restore the terminator the size byte replaced

    // structural invariants (validated across the whole 324-file corpus):
    // WF table starts at $10 and its $FF terminator sits at pw_ptr-1;
    // the PW table's terminator sits at flt_ptr-1; the filter table's
    // is the restored byte at [size].
    const pw_ptr = inst.data[OFF_PW_PTR];
    const flt_ptr = inst.data[OFF_FLT_PTR];
    if (pw_ptr <= WF_TABLE or flt_ptr <= pw_ptr or flt_ptr >= size + 1)
        return ParseError.BadTablePointers;
    if (inst.data[pw_ptr - 1] != 0xFF or inst.data[flt_ptr - 1] != 0xFF)
        return ParseError.UnterminatedTable;
    return inst;
}

/// SID-Wizard's own default instrument, byte for byte — editor.asm's
/// `instbuffer` ("saw-solo", with DEFAULTHRADSR = $0F00 from
/// settings.cfg): what a fresh SW 1.97 hands you as instrument 1.
/// Header $00-$0F, WF program at the hardwired $10 ($21 saw+gate),
/// empty PW/filter programs; size $15 = the filter terminator's slot
/// (parseBody's own invariant). Credit Hermit.
pub fn defaultInstrument() SwInstrument {
    var inst = SwInstrument{
        .data = @splat(0xFF),
        .size = 0x15,
        .name = "saw-solo".*,
    };
    const bytes = [_]u8{
        0x1A, 0x0F, 0x00, 0x00, 0xF4, 0x84, 0x10, 0x00,
        0x01, 0x00, 0x14, 0x15, 0x00, 0x00, 0x00, 0x09,
        0x21, 0x00, 0x00, 0xFF, // WF program (hardwired at $10)
        0xFF, // PW program ($14); the filter's $FF is data[size]
    };
    @memcpy(inst.data[0..bytes.len], &bytes);
    return inst;
}

/// Parse a .swi file (2-byte load address + body + 8-char name).
pub fn parseSwiFile(bytes: []const u8) ParseError!SwInstrument {
    if (bytes.len < 2 + WF_TABLE + 3 + NAME_LEN) return ParseError.TooShort;
    const body = bytes[2 .. bytes.len - NAME_LEN];
    const name: *const [NAME_LEN]u8 = @ptrCast(bytes[bytes.len - NAME_LEN ..]);
    return parseBody(body, name);
}

// ---------------------------------------------------------------- tests

test "corpus: every example .swi parses with valid structure" {
    const gpa = std.testing.allocator;
    var dir = std.fs.cwd().openDir("tests/corpus/swi", .{ .iterate = true }) catch |err| {
        std.debug.print("swi corpus missing: {}\n", .{err});
        return err;
    };
    defer dir.close();
    var count: usize = 0;
    var iter = dir.iterate();
    while (try iter.next()) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".swi")) continue;
        const bytes = try dir.readFileAlloc(gpa, e.name, 4096);
        defer gpa.free(bytes);
        const inst = parseSwiFile(bytes) catch |err| {
            std.debug.print("FAILED {s}: {}\n", .{ e.name, err });
            return err;
        };
        // every parsed instrument walks its three tables cleanly
        _ = inst.wfTable();
        _ = inst.pwTable();
        _ = inst.fltTable();
        try std.testing.expect(inst.wfTable().len >= 1); // all corpus files have WF rows
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 324), count);
}

test "bass-drum.swi decodes to the researched values" {
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swi/bass-drum.swi", 4096);
    defer gpa.free(bytes);
    const inst = try parseSwiFile(bytes);

    try std.testing.expectEqualStrings("DRUMBASS", inst.nameTrim());
    try std.testing.expectEqual(@as(u8, 0x1A), inst.byte(OFF_CTRL));
    const c = inst.ctrl();
    try std.testing.expectEqual(@as(u2, 2), c.hr_timer);
    try std.testing.expectEqual(@as(u1, 0), c.staccato);
    try std.testing.expectEqual(@as(u1, 1), c.frame1_wf);
    try std.testing.expectEqual(@as(u2, 1), c.vib_type);
    try std.testing.expectEqual(@as(u8, 0x0F), inst.byte(OFF_HR_AD));
    try std.testing.expectEqual(@as(u8, 0xF0), inst.byte(OFF_HR_SR));
    try std.testing.expectEqual(@as(u8, 0x0D), inst.byte(OFF_AD));
    try std.testing.expectEqual(@as(u8, 0x83), inst.byte(OFF_SR));
    try std.testing.expectEqual(@as(i8, -36), inst.octaveShift());
    try std.testing.expectEqual(@as(usize, 4), inst.wfTable().len);
    try std.testing.expectEqual(@as(usize, 3), inst.pwTable().len);
    try std.testing.expectEqual(@as(usize, 5), inst.fltTable().len);
    // first WF row: waveform $81 (noise+gate), absolute-ish arp $D4, no detune
    const wf0 = inst.wfTable()[0];
    try std.testing.expectEqual(@as(u8, 0x81), wf0[0]);
    try std.testing.expectEqual(@as(u8, 0xD4), wf0[1]);
    // pulse row 0: set PW $800
    const pw0 = inst.pwTable()[0];
    try std.testing.expectEqual(@as(u8, 0x88), pw0[0]);
    // terminator restored at [size]
    try std.testing.expectEqual(@as(u8, 0xFF), inst.byte(inst.size));
}
