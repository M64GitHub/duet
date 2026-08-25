//! SID-Wizard instrument (.swi) writer — the inverse of
//! swinst.parseSwiFile, and what makes an edited instrument savable.
//!
//!   [0..2]   $A1 $04       the C64 load address: SID-Wizard's
//!                          instrument EDIT BUFFER, which is exactly
//!                          what a .swi is a dump of
//!   [2..]    data[0..size] the instrument body
//!            size byte     in the seat of the filter table's $FF
//!                          terminator (the loader restores it)
//!   [-8..]   8-char name   space-padded
//!
//! Round-trip contract, pinned by the corpus test below: write(load(f))
//! == f byte for byte over all 324 SW 1.97 example instruments — the
//! bar the .swm writer cleared at 90/90 in session 13.
//!
//! The size cap is the FORMAT's, not the buffer's: maxinstsize (128) in
//! SWM-spec.src is the whole slot including the 8-char name, so a body
//! gets 120 bytes. swinst's parser is looser (it only guards its own
//! array); refusing here is what keeps our output loadable in real
//! SID-Wizard.
//!
//! SID-Wizard is WTF-licensed (Hermit / Mihaly Horvath) — with credit.

const std = @import("std");
const swinst = @import("swinst.zig");

pub const Error = error{
    OutOfMemory,
    InstrumentTooBig, // body over 120 bytes (maxinstsize - name)
    BadTablePointers, // pointers outside the body: would not load back
};

/// $A1 $04 — the load address every SW 1.97 example instrument carries.
pub const LOAD_ADDR = [2]u8{ 0xA1, 0x04 };

pub const MAX_BODY: usize = swinst.MAX_SIZE - swinst.NAME_LEN; // 120

pub fn write(gpa: std.mem.Allocator, inst: *const swinst.SwInstrument) Error![]u8 {
    const size: usize = inst.size;
    if (size + 1 > MAX_BODY) return Error.InstrumentTooBig;
    // the same structural invariants parseBody validates, checked on the
    // way OUT: a file we cannot read back is not a file worth writing
    const pw = inst.data[swinst.OFF_PW_PTR];
    const flt = inst.data[swinst.OFF_FLT_PTR];
    if (pw <= swinst.WF_TABLE or flt <= pw or flt >= size + 1)
        return Error.BadTablePointers;
    if (inst.data[pw - 1] != 0xFF or inst.data[flt - 1] != 0xFF)
        return Error.BadTablePointers;

    var out = try gpa.alloc(u8, 2 + size + 1 + swinst.NAME_LEN);
    @memcpy(out[0..2], &LOAD_ADDR);
    @memcpy(out[2 .. 2 + size], inst.data[0..size]);
    out[2 + size] = inst.size; // takes the terminator's seat
    @memcpy(out[2 + size + 1 ..], &inst.name);
    return out;
}

pub fn writeFile(
    gpa: std.mem.Allocator,
    inst: *const swinst.SwInstrument,
    path: []const u8,
) !void {
    const bytes = try write(gpa, inst);
    defer gpa.free(bytes);
    try std.fs.cwd().writeFile(.{ .sub_path = path, .data = bytes });
}

// ---------------------------------------------------------------- tests

const t = std.testing;

test "corpus: write(load(f)) is byte-identical for all 324 example .swi" {
    const gpa = t.allocator;
    var dir = try std.fs.cwd().openDir("tests/corpus/swi", .{ .iterate = true });
    defer dir.close();
    var count: usize = 0;
    var iter = dir.iterate();
    while (try iter.next()) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".swi")) continue;
        const orig = try dir.readFileAlloc(gpa, e.name, 4096);
        defer gpa.free(orig);
        const inst = try swinst.parseSwiFile(orig);
        const back = try write(gpa, &inst);
        defer gpa.free(back);
        t.expectEqualSlices(u8, orig, back) catch |err| {
            std.debug.print("MISMATCH {s}\n", .{e.name});
            return err;
        };
        count += 1;
    }
    try t.expectEqual(@as(usize, 324), count);
}

// The two tests that fed the EDITOR's instruments through this writer
// (SID-Wizard's blank grown a row per table; the size cap the editor
// stops at) live beside the editor since XXI.c — ui/swiedit.zig § the
// writer meets the editor: the library may not import the app, and a
// test body is an import too.
