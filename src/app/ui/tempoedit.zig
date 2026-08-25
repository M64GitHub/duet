//! TEMPO TABLE EDITOR CORE (s80) — SID-Wizard's tempo programs as a
//! pure movy-free reducer in the chordedit mold, one table over: the
//! cursor lives with the caller (`hud.State.tempo_ed`), the packed
//! surgery comes back as a VALUE (the whole table — every structural
//! edit moves the program bases, and at ≤ 119 bytes the table is
//! small), and main.zig applies it through `SwModule.setTempoTable`,
//! records it in the `.swm_tempo` scope, and the player re-arms its
//! snapshot live.
//!
//! THE MODEL (m64's session-80 ruling): the table lives on the SWM
//! SONG page, a pane BESIDE the orderlist — one program on screen at
//! a time behind a `TEMPO ◀ nn/3E ▶` selector, which is SID-Wizard's
//! own presentation (its `seltemp` selector walks 1..62 over a table
//! where every program exists in RAM).
//!
//! THE FORMAT (internal_docs/RESEARCH-SIDWIZARD.md § the tempo table, credit
//! Hermit): the saved table is programs back to back; a program is a
//! run of tempo bytes whose LAST byte has bit 7 set — that byte is
//! both the last row's tempo and the loop-back marker, there is no
//! other terminator. Program numbers are 1-based ordinals, exactly
//! the operand Big-FX $12/$15 take ($12 00 is SW's no-op). An empty
//! tune saves ZERO bytes — the lone "00" row SID-Wizard shows is its
//! RAM dummy ($80, displayed masked), not the file — and SW's packer
//! CROPS trailing empty ($80) programs while keeping embedded ones,
//! which is what lets an empty program hold the numbering for the
//! ones after it (the slot law, in SW's own dialect). The rebuild
//! here does exactly what that packer does, so the editor's bytes
//! and a SID-Wizard save can never disagree.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const swmod = duet.sid.swmod;
const ordedit = @import("ordedit.zig");

/// Program numbers are 1-based, $01-$3E. SW's own selector stops at
/// `MAXTEMPOPRAMOUNT-2` (keyhandler.inc:680 — "$3f wouldn't be well
/// recognized in length at insertion"), and its packer's safety test
/// bails one later; 62 is the number both agree on. They READ in hex:
/// a program number is an ADDRESS (VII.1), and the `$12`/`$15` FX that
/// launch one have always typed hex.
pub const MAX_PROG: u8 = 0x3E;
/// A tempo program holds at most 32 bytes including its terminator —
/// SW's `maxtempolength` (SWM-spec.src:18), enforced by its INS key.
pub const MAX_PROG_LEN: usize = 32;
/// A row's tempo payload: frames per pattern row, 0-127 (the manual's
/// whole value section: "$00..$7F Tempo for one pattern-row"). It
/// READS AND TYPES DECIMAL — a tempo is a QUANTITY (VII.1's own
/// example list), and the orderlist's TRACK TEMPO one pane over has
/// typed decimal 0-63 since s25.
pub const MAX_TEMPO: u8 = 0x7F;
/// The funktempo pair's per-value rail: SW's `<`/`>` keys clamp
/// tempo 1 at $3F and `[`/`]` clamp tempo 2 at $80..$BF.
pub const MAX_PAIR_TEMPO: u8 = 0x3F;

pub const Editor = struct {
    prog: u8 = 1, // 1-based — the ◀ ▶ selector picks it
    /// 0..n-1 the rows, n THE APPEND SLOT (the SWI tables' idiom —
    /// type a digit and the program grows a row).
    row: usize = 0,
    /// The cursor stands ON the `TEMPO ◀ nn/3E ▶` selector line: UP
    /// from row 0 climbs here, LEFT/RIGHT pick the program, DOWN
    /// drops back to the rows (the chord selector's shape).
    on_sel: bool = false,
    scroll: usize = 0,
};

/// The selected program, decoded out of the packed table. `rows` is a
/// slice INTO the table, terminator byte included — a row's tempo is
/// `rows[i] & 0x7F`, and the last row IS the loop point.
pub const View = struct {
    rows: []const u8,
    exists: bool, // false = editing will materialize it
    /// A malformed foreign tail can lack its bit7; re-writing such a
    /// program terminates it (normalizing is part of the EDIT — an
    /// untouched table is never rewritten).
    terminated: bool,
};

/// How many programs the packed table physically contains (= its
/// terminator count; a malformed unterminated tail still counts).
pub fn count(table: []const u8) usize {
    var n: usize = 0;
    var open = false;
    for (table) |b| {
        if (b & 0x80 != 0) {
            n += 1;
            open = false;
        } else open = true;
    }
    return n + @intFromBool(open);
}

pub fn view(table: []const u8, prog: u8) View {
    var n: usize = 0;
    var start: usize = 0;
    for (table, 0..) |b, i| {
        if (b & 0x80 != 0) {
            n += 1;
            if (n == prog) return .{
                .rows = table[start .. i + 1],
                .exists = true,
                .terminated = true,
            };
            start = i + 1;
        }
    }
    if (start < table.len and n + 1 == prog) return .{
        .rows = table[start..],
        .exists = true,
        .terminated = false,
    };
    return .{ .rows = &.{}, .exists = false, .terminated = true };
}

pub const Key = union(enum) {
    char: u8, // decimal digits, typeDigit-style; '.' zeroes the row
    adjust: i16, // ±1 (SH+LEFT/RIGHT) / ±10 (SH+UP/DOWN)
    select: i8, // the ◀ ▶ selector: WHICH program
    enter, // one more row below (the SWI tables' ENTER)
    /// SH+BKSP / INS (s80, m64's third notes): an "empty" row ABOVE
    /// the cursor — default tempo 1, his pick (0 is a degenerate
    /// row) — the push-down pair every other table answers.
    insert,
    delete, // drop the row; a program's last row takes the program
};

pub const Action = union(enum) {
    pass,
    refuse: []const u8,
    /// The whole packed table, rebuilt into the caller's buffer, and
    /// where the cursor lands in the edited program.
    set: struct { bytes: []const u8, row: usize },
    /// The selector moved; no table change.
    selected: u8,
};

/// The per-format byte budget's refusal, with ITS number — four
/// formats, four comptime sentences (a runtime bufPrint would hand
/// back a dangling pointer; the Action carries a plain slice).
pub fn fullMsg(budget: usize) []const u8 {
    return switch (budget) {
        119 => "tempo table full - a 1-SID module holds 119 bytes of programs",
        113 => "tempo table full - a 2-SID module holds 113 bytes of programs",
        107 => "tempo table full - a 3-SID module holds 107 bytes of programs",
        101 => "tempo table full - a 4-SID module holds 101 bytes of programs",
        else => "tempo table full",
    };
}

/// The one router. `table` is the module's packed tempo table
/// (read-only here); `budget` is `swmod.tempoBudget(chips)`; `out`
/// receives the rebuilt table when the action is `.set`.
pub fn key(
    table: []const u8,
    ed: *const Editor,
    k: Key,
    budget: usize,
    out: *[swmod.TEMPO_CAP]u8,
) Action {
    const v = view(table, ed.prog);
    const n = v.rows.len;
    const row = @min(ed.row, n); // n = the append slot

    switch (k) {
        .select => |d| {
            const p = std.math.clamp(@as(i16, ed.prog) + d, 1, @as(i16, MAX_PROG));
            return .{ .selected = @intCast(p) };
        },
        .char => |ch| {
            if (ch == '.') {
                if (row >= n) {
                    // '.' on the dots row births a 0 row — 0 is a
                    // legal value everywhere (the manual's own range)
                    if (n >= MAX_PROG_LEN) return .{
                        .refuse = "a tempo program holds 32 rows - SID-Wizard's own cap",
                    };
                    return applyRows(table, ed.prog, v.rows, .{ .append = 0 }, n, budget, out);
                }
                return applyRows(table, ed.prog, v.rows, .{ .set = .{ row, 0 } }, row, budget, out);
            }
            const d = std.fmt.charToDigit(ch, 10) catch return .pass;
            if (row < n) {
                // decimal shift-entry over the row — 6 then 3 is 63,
                // an overflowing shift restarts at the digit (the
                // orderlist's own typeDigit, the same page)
                const nv = ordedit.typeDigit(v.rows[row] & 0x7F, d, MAX_TEMPO);
                return applyRows(table, ed.prog, v.rows, .{ .set = .{ row, nv } }, row, budget, out);
            }
            // the APPEND SLOT: a digit GROWS the program a row — and
            // on a program past the packed count, MAKES the program
            // (materializing any gap as SW's own $80 empties)
            if (n >= MAX_PROG_LEN) return .{
                .refuse = "a tempo program holds 32 rows - SID-Wizard's own cap",
            };
            return applyRows(table, ed.prog, v.rows, .{ .append = d }, n, budget, out);
        },
        .adjust => |d| {
            if (row >= n) {
                // THE LSDJ BIRTH (m64, second sitting): a nudge on the
                // dots row makes the row it would have nudged —
                // SH+RIGHT births a 1, SH+UP a 10, the down pair a 0
                if (n >= MAX_PROG_LEN) return .{
                    .refuse = "a tempo program holds 32 rows - SID-Wizard's own cap",
                };
                const bv = ordedit.nudge(0, d, MAX_TEMPO);
                return applyRows(table, ed.prog, v.rows, .{ .append = bv }, n, budget, out);
            }
            const nv = ordedit.nudge(v.rows[row] & 0x7F, d, MAX_TEMPO);
            return applyRows(table, ed.prog, v.rows, .{ .set = .{ row, nv } }, row, budget, out);
        },
        .enter => {
            if (row >= n) return .{
                .refuse = "an empty slot - type a tempo 0-127 or SH+arrows to set a value",
            };
            if (n >= MAX_PROG_LEN) return .{
                .refuse = "a tempo program holds 32 rows - SID-Wizard's own cap",
            };
            // one more row below, carrying the tempo it splits (the
            // SWI tables' ENTER — for a groove, duplication is the
            // edit you almost always mean)
            return applyRows(table, ed.prog, v.rows, .{ .insert = .{ row + 1, v.rows[row] & 0x7F } }, row + 1, budget, out);
        },
        .insert => {
            if (n >= MAX_PROG_LEN) return .{
                .refuse = "a tempo program holds 32 rows - SID-Wizard's own cap",
            };
            // the push-down: a default-1 row ABOVE the cursor; on the
            // dots row it appends, on a virtual program it MAKES the
            // program (materializing any gap)
            return applyRows(table, ed.prog, v.rows, .{ .insert = .{ @min(row, n), 1 } }, @min(row, n), budget, out);
        },
        .delete => {
            if (row >= n) return .{
                .refuse = "nothing here yet - DEL drops the tempo rows above",
            };
            return applyRows(table, ed.prog, v.rows, .{ .del = row }, row, budget, out);
        },
    }
}

const RowEdit = union(enum) {
    set: struct { usize, u8 },
    insert: struct { usize, u8 },
    append: u8,
    del: usize,
};

/// Decode the program's PAYLOADS, apply one edit, rebuild the table.
fn applyRows(
    table: []const u8,
    prog: u8,
    raw: []const u8,
    e: RowEdit,
    land: usize,
    budget: usize,
    out: *[swmod.TEMPO_CAP]u8,
) Action {
    // 256, not MAX_PROG_LEN: a FOREIGN file can carry a program past
    // SW's 32-row cap (tempolen is a whole byte), and decoding it must
    // not overflow — the growth verbs are already gated at 32, and an
    // over-budget rebuild refuses, so such a table is edit-refused but
    // never crashed on
    var vals: [256]u8 = undefined;
    for (raw, 0..) |b, i| vals[i] = b & 0x7F;
    var vlen = raw.len;
    switch (e) {
        .set => |s| vals[s.@"0"] = s.@"1",
        .append => |val| {
            vals[vlen] = val;
            vlen += 1;
        },
        .insert => |s| {
            const at = s.@"0";
            std.mem.copyBackwards(u8, vals[at + 1 .. vlen + 1], vals[at..vlen]);
            vals[at] = s.@"1";
            vlen += 1;
        },
        .del => |at| {
            std.mem.copyForwards(u8, vals[at .. vlen - 1], vals[at + 1 .. vlen]);
            vlen -= 1;
        },
    }
    const bytes = rebuild(table, prog, vals[0..vlen], out) orelse
        return .{ .refuse = fullMsg(budget) };
    if (bytes.len > budget) return .{ .refuse = fullMsg(budget) };
    const nv = view(bytes, prog);
    return .{ .set = .{ .bytes = bytes, .row = @min(land, nv.rows.len) } };
}

/// The packed table with program `num` replaced by `values` (bit 7
/// goes on the last one) — materializing the gap before it as SW's
/// own $80 empties when the table is shorter. Deleting a program's
/// last row (`values` empty) DROPS it when it is the table's last
/// program and leaves SW's `$80` placeholder when it is embedded, so
/// `$12`/`$15` operands never renumber.
///
/// **No save-time cleanup happens here (s80, second sitting).** The
/// first cut cropped trailing empty programs the way SW's packer does
/// (packdepack.inc:216-226) — and a program whose only row is 0 IS
/// the byte `$80`, so typing 0 as a program's first row created it
/// and silently cropped it (m64's first-test catch). What the hand
/// typed stays visible now; a lone 0 row displays exactly the "00"
/// row SID-Wizard's own editor shows for the same state, and DEL is
/// the one verb that takes it away. (SW's save would still crop a
/// trailing one — keeping it is the safe direction; CROPPING embedded
/// ones was the numbering hazard.)
///
/// null means the buffer refused (caller turns that into the budget
/// sentence).
///
/// `out` MUST NOT ALIAS `table`: the rebuild reads the old table
/// program by program while writing the new one, and a program that
/// grows would write over bytes not yet read (the app hands a fresh
/// scratch — `tempoApply`'s local — and copies the result back). The
/// tests used to chain edits through one buffer, which "worked" in
/// ReleaseFast only because memcpy tolerated the overlap (s128b: an
/// `@memcpy arguments alias` panic in Debug).
pub fn rebuild(
    table: []const u8,
    num: u8,
    values: []const u8,
    out: *[swmod.TEMPO_CAP]u8,
) ?[]const u8 {
    if (table.len > 0) {
        const tb = @intFromPtr(table.ptr);
        const ob = @intFromPtr(out);
        std.debug.assert(tb + table.len <= ob or ob + out.len <= tb);
    }
    const total = count(table);
    var w: usize = 0;
    var n: usize = 0; // programs fully written so far (source side)
    var start: usize = 0;
    var replaced = false;
    for (table, 0..) |b, i| {
        if (b & 0x80 != 0) {
            n += 1;
            if (n == num) {
                replaced = true;
                w = writeProg(out, w, values, num >= total) orelse return null;
            } else {
                w = copyProg(out, w, table[start .. i + 1]) orelse return null;
            }
            start = i + 1;
        }
    }
    if (start < table.len) {
        // malformed unterminated tail = one more program, terminated now
        n += 1;
        if (n == num) {
            replaced = true;
            w = writeProg(out, w, values, true) orelse return null;
        } else {
            var vals: [256]u8 = undefined; // foreign tails can exceed TEMPO_CAP
            const tail = table[start..];
            for (tail, 0..) |b, i| vals[i] = b & 0x7F;
            w = writeProg(out, w, vals[0..tail.len], false) orelse return null;
        }
    }
    if (!replaced) {
        // materialize the gap, then the edited program itself
        while (n + 1 < num) : (n += 1) {
            if (w >= out.len) return null;
            out[w] = 0x80;
            w += 1;
        }
        w = writeProg(out, w, values, true) orelse return null;
    }
    return out[0..w];
}

fn writeProg(out: *[swmod.TEMPO_CAP]u8, w: usize, values: []const u8, last: bool) ?usize {
    if (values.len == 0) {
        // a deleted LAST program leaves no byte; an embedded one
        // leaves SW's $80 placeholder — it holds the numbering for
        // the programs after it
        if (last) return w;
        if (w + 1 > out.len) return null;
        out[w] = 0x80;
        return w + 1;
    }
    if (w + values.len > out.len) return null;
    for (values, 0..) |val, i| out[w + i] = val & 0x7F;
    out[w + values.len - 1] |= 0x80;
    return w + values.len;
}

fn copyProg(out: *[swmod.TEMPO_CAP]u8, w: usize, raw: []const u8) ?usize {
    if (w + raw.len > out.len) return null;
    @memcpy(out[w..][0..raw.len], raw);
    return w + raw.len;
}

// ------------------------------------------------- the funktempo pair

/// The subtune pair's two meanings (player.asm 2732-2751, the
/// SWMconvert.c mirror): LEFT bit7 SET = a single tempo, `left&$7F`,
/// with the right byte PARKED; bit7 CLEAR = funktempo, rows alternate
/// `left` and `right&$7F`. The right byte keeps bit7 in every state —
/// it terminates the two-entry program the moment funk is on.
pub fn pairIsFunk(pair: [2]u8) bool {
    return pair[0] & 0x80 == 0;
}

/// "TEMPO 6" / "TEMPO 6/3" — the field's text, decimal (a tempo is a
/// QUANTITY).
pub fn pairText(pair: [2]u8, buf: []u8) []const u8 {
    if (pairIsFunk(pair))
        return std.fmt.bufPrint(buf, "TEMPO {d}/{d}", .{
            pair[0] & 0x7F, pair[1] & 0x7F,
        }) catch "TEMPO"
    else
        return std.fmt.bufPrint(buf, "TEMPO {d}", .{pair[0] & 0x7F}) catch "TEMPO";
}

/// ENTER on the field: single ↔ funktempo. SW's own C=+T is exactly
/// this EOR on the left byte; the right byte's bit7 is REPAIRED here
/// (a foreign file may park a plain value — never normalized on load,
/// but a toggle is an edit).
pub fn pairToggle(pair: [2]u8) [2]u8 {
    return .{ pair[0] ^ 0x80, pair[1] | 0x80 };
}

/// SH+LEFT/RIGHT nudge tempo 1, SH+UP/DOWN tempo 2 (funk only) —
/// both clamped at SW's own $3F rail, bit 7 carried untouched on the
/// left and enforced on the right.
pub fn pairNudge(pair: [2]u8, which: u1, delta: i16) [2]u8 {
    if (which == 0) {
        const v = ordedit.nudge(pair[0] & 0x7F, delta, MAX_PAIR_TEMPO);
        return .{ v | (pair[0] & 0x80), pair[1] };
    }
    const v = ordedit.nudge(pair[1] & 0x7F, delta, MAX_PAIR_TEMPO);
    return .{ pair[0], v | 0x80 };
}

/// Digits type tempo 1 (the field's headline number), decimal.
pub fn pairType(pair: [2]u8, d: u8) [2]u8 {
    const v = ordedit.typeDigit(pair[0] & 0x7F, d, MAX_PAIR_TEMPO);
    return .{ v | (pair[0] & 0x80), pair[1] };
}

// ------------------------------------------------------- text layer

/// One row's text for the pane and the dumps: `IDX  DDD`, the row
/// index hex (an address, like every table row beside it), the tempo
/// decimal (a quantity). The loop mark on a program's last row is the
/// DRAW code's glyph (put(), never a byte string); the dump twin
/// carries it too, so tests read it there.
pub fn rowText(v: View, row: usize, buf: []u8) []const u8 {
    if (row < v.rows.len)
        return std.fmt.bufPrint(buf, "{X:0>2}  {d:>3}", .{
            row, v.rows[row] & 0x7F,
        }) catch "?";
    return std.fmt.bufPrint(buf, "{X:0>2}   ..", .{row}) catch "?";
}

/// The hint line (the UI-explains-itself rule): what the keys do HERE.
pub fn hint(v: View, row: usize, on_sel: bool) []const u8 {
    if (on_sel)
        return "LEFT/RIGHT pick the program 01-3E - DOWN edits rows - FX $12/$15 launch it";
    if (row >= v.rows.len)
        return "type a tempo 0-127 or SH+arrows to set a value";
    if (row + 1 == v.rows.len)
        return "the LAST row loops the program - SH+BKSP above - DEL drops - SH arrows nudge";
    return "frames per row - ENTER below - SH+BKSP above - DEL drops - SH arrows nudge";
}

// ------------------------------------------------------------------ tests

const t = std.testing;

// prog 1 = 6,6,5,6↺ (banditradio's groove) · prog 2 = 8↺ · prog 3 = 3,4↺
const TABLE = [_]u8{ 0x06, 0x06, 0x05, 0x86, 0x88, 0x03, 0x84 };
const BUDGET = 119; // 1SID

test "view/count decode the packed programs" {
    try t.expectEqual(@as(usize, 3), count(&TABLE));
    const p1 = view(&TABLE, 1);
    try t.expectEqualSlices(u8, &[_]u8{ 0x06, 0x06, 0x05, 0x86 }, p1.rows);
    try t.expect(p1.exists and p1.terminated);
    const p2 = view(&TABLE, 2);
    try t.expectEqualSlices(u8, &[_]u8{0x88}, p2.rows);
    const p4 = view(&TABLE, 4);
    try t.expect(!p4.exists);
    // empty table: nothing exists (SW saves an empty tune as 0 bytes)
    try t.expectEqual(@as(usize, 0), count(&.{}));
    try t.expect(!view(&.{}, 1).exists);
    // a malformed unterminated tail still counts, flagged
    const open = [_]u8{ 0x86, 0x04 };
    try t.expectEqual(@as(usize, 2), count(&open));
    try t.expect(!view(&open, 2).terminated);
}

test "the real corpus tables decode and rebuild identically" {
    // congabeat's 9-step shuffle, banditradio, chb-stickman, and
    // easyliving's 8 programs — every SW-shipped shape survives an
    // identity rewrite (replace a program with its own values)
    const tables = [_][]const u8{
        &.{ 0x0A, 0x0A, 0x0A, 0x0A, 0x0A, 0x0A, 0x05, 0x0A, 0x8A },
        &.{ 0x06, 0x06, 0x05, 0x86 },
        &.{ 0x04, 0x83 },
        &.{ 0x0B, 0x8B, 0x06, 0x85, 0x09, 0x08, 0x08, 0x88, 0x84, 0x8C, 0x07, 0x86, 0x8A, 0x8D },
    };
    var out: [swmod.TEMPO_CAP]u8 = undefined;
    for (tables) |tbl| {
        const n = count(tbl);
        for (1..n + 1) |p| {
            const v = view(tbl, @intCast(p));
            var vals: [MAX_PROG_LEN]u8 = undefined;
            for (v.rows, 0..) |b, i| vals[i] = b & 0x7F;
            const back = rebuild(tbl, @intCast(p), vals[0..v.rows.len], &out).?;
            try t.expectEqualSlices(u8, tbl, back);
        }
    }
}

test "digits type decimal with the orderlist's shift-entry" {
    var out: [swmod.TEMPO_CAP]u8 = undefined;
    var out2: [swmod.TEMPO_CAP]u8 = undefined; // a chained edit reads the last result: never its own buffer
    // prog 1 row 0 holds 6; '3' shifts to 63
    const a = key(&TABLE, &Editor{ .prog = 1, .row = 0 }, .{ .char = '3' }, BUDGET, &out).set;
    try t.expectEqual(@as(u8, 63), a.bytes[0]);
    // 63 then '9' would be 639 -> restarts at 9
    const b = key(a.bytes, &Editor{ .prog = 1, .row = 0 }, .{ .char = '9' }, BUDGET, &out2).set;
    try t.expectEqual(@as(u8, 9), b.bytes[0]);
    // '.' zeroes; the terminator byte keeps its bit through an edit
    const z = key(&TABLE, &Editor{ .prog = 1, .row = 3 }, .{ .char = '.' }, BUDGET, &out).set;
    try t.expectEqual(@as(u8, 0x80), z.bytes[3]);
    try t.expectEqualSlices(u8, TABLE[4..], z.bytes[4..]);
}

test "the append slot grows the program; the terminator moves with it" {
    var out: [swmod.TEMPO_CAP]u8 = undefined;
    // prog 2 = [8↺]; append 5 -> [8, 5↺]
    const a = key(&TABLE, &Editor{ .prog = 2, .row = 1 }, .{ .char = '5' }, BUDGET, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x06, 0x06, 0x05, 0x86, 0x08, 0x85, 0x03, 0x84 }, a.bytes);
    try t.expectEqual(@as(usize, 1), a.row);
    // ENTER duplicates the row below; DEL drops one
    const b = key(&TABLE, &Editor{ .prog = 1, .row = 2 }, .enter, BUDGET, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x06, 0x06, 0x05, 0x05, 0x86 }, b.bytes[0..5]);
    const c = key(&TABLE, &Editor{ .prog = 1, .row = 1 }, .delete, BUDGET, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x06, 0x05, 0x86 }, c.bytes[0..3]);
}

test "a program past the count materializes SW's $80 empties" {
    var out: [swmod.TEMPO_CAP]u8 = undefined;
    // type onto virtual prog 5 of the 3-program table: prog 4
    // materializes as $80, then [7↺]
    const a = key(&TABLE, &Editor{ .prog = 5, .row = 0 }, .{ .char = '7' }, BUDGET, &out).set;
    try t.expectEqualSlices(u8, &(TABLE ++ [_]u8{ 0x80, 0x87 }), a.bytes);
    // ... and from a completely EMPTY table, prog 1 births from the
    // first digit — one byte, value|bit7
    const b = key(&.{}, &Editor{ .prog = 1, .row = 0 }, .{ .char = '6' }, BUDGET, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{0x86}, b.bytes);
    // ... INCLUDING a 0 (m64's first-test catch: the first cut cropped
    // the lone $80 the way SW's packer would, so typing 0 as a
    // program's first row created it and silently ate it). It shows
    // as `00 0 «` — the very "00" row SID-Wizard displays for the
    // same state.
    const z = key(&.{}, &Editor{ .prog = 1, .row = 0 }, .{ .char = '0' }, BUDGET, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{0x80}, z.bytes);
    const zv = view(z.bytes, 1);
    try t.expectEqual(@as(usize, 1), zv.rows.len);
}

test "the LSDJ birth: a nudge on the dots row makes the row (m64)" {
    var out: [swmod.TEMPO_CAP]u8 = undefined;
    // prog 2 = [8↺], append slot at row 1: SH+RIGHT births a 1
    const a = key(&TABLE, &Editor{ .prog = 2, .row = 1 }, .{ .adjust = 1 }, BUDGET, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x06, 0x06, 0x05, 0x86, 0x08, 0x81, 0x03, 0x84 }, a.bytes);
    try t.expectEqual(@as(usize, 1), a.row);
    // SH+UP births a 10; the down pair clamps to a 0 row
    const b = key(&.{}, &Editor{ .prog = 1, .row = 0 }, .{ .adjust = 10 }, BUDGET, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{0x8A}, b.bytes);
    const c = key(&.{}, &Editor{ .prog = 1, .row = 0 }, .{ .adjust = -1 }, BUDGET, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{0x80}, c.bytes);
    // '.' on the dots row births a 0 row too
    const d = key(&TABLE, &Editor{ .prog = 2, .row = 1 }, .{ .char = '.' }, BUDGET, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x06, 0x06, 0x05, 0x86, 0x08, 0x80, 0x03, 0x84 }, d.bytes);
}

test "SH+BKSP inserts a default-1 row ABOVE the cursor (m64, third notes)" {
    var out: [swmod.TEMPO_CAP]u8 = undefined;
    // prog 1 row 2 (value 5): the 5 slides down, a 1 takes its place
    const a = key(&TABLE, &Editor{ .prog = 1, .row = 2 }, .insert, BUDGET, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x06, 0x06, 0x01, 0x05, 0x86 }, a.bytes[0..5]);
    try t.expectEqual(@as(usize, 2), a.row); // the cursor is ON the new row
    // on the dots row it appends a 1 (nothing below to push down)
    const b = key(&TABLE, &Editor{ .prog = 2, .row = 1 }, .insert, BUDGET, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x08, 0x81 }, b.bytes[4..6]);
    // and on a virtual program it MAKES the program
    const c = key(&.{}, &Editor{ .prog = 1, .row = 0 }, .insert, BUDGET, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{0x81}, c.bytes);
}

test "deleting a program's last row drops it - embedded ones hold place" {
    // one buffer per step: a chained edit READS the last result while
    // it writes, and `g` compares against `c` after four more edits —
    // through one shared buffer that comparison was a slice against
    // itself (s128b)
    var o1: [swmod.TEMPO_CAP]u8 = undefined;
    var o2: [swmod.TEMPO_CAP]u8 = undefined;
    var o3: [swmod.TEMPO_CAP]u8 = undefined;
    var o4: [swmod.TEMPO_CAP]u8 = undefined;
    var o5: [swmod.TEMPO_CAP]u8 = undefined;
    var o6: [swmod.TEMPO_CAP]u8 = undefined;
    var o7: [swmod.TEMPO_CAP]u8 = undefined;
    // prog 3 = [3,4↺]: drop both rows -> the table ends after prog 2
    const a = key(&TABLE, &Editor{ .prog = 3, .row = 1 }, .delete, BUDGET, &o1).set;
    const b = key(a.bytes, &Editor{ .prog = 3, .row = 0 }, .delete, BUDGET, &o2).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x06, 0x06, 0x05, 0x86, 0x88 }, b.bytes);
    // prog 2's only row: EMBEDDED, so it stays as SW's $80 empty and
    // prog 3 keeps its number ($12/$15 operands in patterns point at it)
    const c = key(&TABLE, &Editor{ .prog = 2, .row = 0 }, .delete, BUDGET, &o3).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x06, 0x06, 0x05, 0x86, 0x80, 0x03, 0x84 }, c.bytes);
    // dropping prog 3 behind it leaves the placeholder VISIBLE (no
    // silent cascade — what the hand made, only DEL takes away)...
    const d = key(c.bytes, &Editor{ .prog = 3, .row = 1 }, .delete, BUDGET, &o4).set;
    const e2 = key(d.bytes, &Editor{ .prog = 3, .row = 0 }, .delete, BUDGET, &o5).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x06, 0x06, 0x05, 0x86, 0x80 }, e2.bytes);
    // ... and DEL on ITS only row (now the last program) drops it too
    const f = key(e2.bytes, &Editor{ .prog = 2, .row = 0 }, .delete, BUDGET, &o6).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x06, 0x06, 0x05, 0x86 }, f.bytes);
    // DEL on an EMBEDDED placeholder's row rebuilds the same bytes —
    // the caller's identical-bytes check turns that into the teaching
    // receipt instead of a no-op undo record
    const g = key(c.bytes, &Editor{ .prog = 2, .row = 0 }, .delete, BUDGET, &o7).set;
    try t.expectEqualSlices(u8, c.bytes, g.bytes);
}

test "the rails refuse with their reasons" {
    var out: [swmod.TEMPO_CAP]u8 = undefined;
    // program length: 32 rows is SW's own cap
    var long: [32]u8 = @splat(0x05);
    long[31] = 0x85;
    try t.expect(key(&long, &Editor{ .prog = 1, .row = 32 }, .{ .char = '5' }, BUDGET, &out) == .refuse);
    // the byte budget names the format's number
    var big: [113]u8 = @splat(0x81); // 113 one-byte programs
    try t.expect(key(&big, &Editor{ .prog = 62, .row = 1 }, .{ .char = '5' }, 113, &out) == .refuse);
    try t.expect(std.mem.indexOf(u8, fullMsg(113), "113") != null);
    // the selector clamps at 01..3E and edits nothing
    try t.expectEqual(@as(u8, 2), key(&TABLE, &Editor{ .prog = 1 }, .{ .select = 1 }, BUDGET, &out).selected);
    try t.expectEqual(@as(u8, 1), key(&TABLE, &Editor{ .prog = 1 }, .{ .select = -5 }, BUDGET, &out).selected);
    try t.expectEqual(MAX_PROG, key(&TABLE, &Editor{ .prog = MAX_PROG }, .{ .select = 1 }, BUDGET, &out).selected);
    // the append slot: DEL still refuses with the reason (a nudge
    // BIRTHS a row since the second sitting — tested above)
    try t.expect(key(&TABLE, &Editor{ .prog = 1, .row = 4 }, .delete, BUDGET, &out) == .refuse);
}

test "a malformed unterminated tail is editable and normalizes on edit" {
    var out: [swmod.TEMPO_CAP]u8 = undefined;
    const open = [_]u8{ 0x86, 0x04, 0x05 }; // prog 2 = [4,5] with no bit7
    const v = view(&open, 2);
    try t.expect(!v.terminated);
    // nudging a row of it rewrites the program properly terminated
    const a = key(&open, &Editor{ .prog = 2, .row = 0 }, .{ .adjust = 1 }, BUDGET, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x86, 0x05, 0x85 }, a.bytes);
    // editing prog 1 keeps the malformed tail VERBATIM (only the
    // edited program normalizes — an edit may not move bytes the
    // hand never touched)... except the tail, which the format
    // cannot carry un-terminated; it terminates.
    const b = key(&open, &Editor{ .prog = 1, .row = 0 }, .{ .adjust = 1 }, BUDGET, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x87, 0x04, 0x85 }, b.bytes);
}

test "the funktempo pair: text, toggle, nudge, type" {
    var buf: [24]u8 = undefined;
    // SW's default: single 6, 3 parked bit7-set
    try t.expectEqualStrings("TEMPO 6", pairText(swmod.DEF_SUBTEMPO, &buf));
    try t.expect(!pairIsFunk(swmod.DEF_SUBTEMPO));
    // toggle -> funktempo 6/3 (SW's C=+T, an EOR on the left byte)
    const funk = pairToggle(swmod.DEF_SUBTEMPO);
    try t.expect(pairIsFunk(funk));
    try t.expectEqualStrings("TEMPO 6/3", pairText(funk, &buf));
    try t.expectEqual(swmod.DEF_SUBTEMPO, pairToggle(funk));
    // a foreign pair with a PLAIN parked byte gets its bit repaired
    // by the toggle (an edit), never by the load
    try t.expectEqual([2]u8{ 0x06, 0x86 }, pairToggle(.{ 0x86, 0x06 }));
    // nudges clamp at SW's own $3F rail, carrying the mode bit
    try t.expectEqual([2]u8{ 0x87, 0x83 }, pairNudge(swmod.DEF_SUBTEMPO, 0, 1));
    try t.expectEqual([2]u8{ 0x80, 0x83 }, pairNudge(swmod.DEF_SUBTEMPO, 0, -99));
    try t.expectEqual([2]u8{ 0x86, 0x84 }, pairNudge(swmod.DEF_SUBTEMPO, 1, 1));
    // digits type tempo 1 decimal: 6 -> 63, then restart at 9
    const a = pairType(swmod.DEF_SUBTEMPO, 3);
    try t.expectEqual([2]u8{ 0x80 | 63, 0x83 }, a);
    try t.expectEqual([2]u8{ 0x89, 0x83 }, pairType(a, 9));
}

test "rowText and hint: the pane's text layer" {
    var buf: [24]u8 = undefined;
    const v = view(&TABLE, 1);
    try t.expectEqualStrings("00    6", rowText(v, 0, &buf));
    try t.expectEqualStrings("03    6", rowText(v, 3, &buf)); // the loop row's VALUE
    try t.expectEqualStrings("04   ..", rowText(v, 4, &buf)); // the append slot
    try t.expect(std.mem.indexOf(u8, hint(v, 0, true), "01-3E") != null);
    try t.expect(std.mem.indexOf(u8, hint(v, 4, false), "to set a value") != null);
    try t.expect(std.mem.indexOf(u8, hint(v, 3, false), "LAST row loops") != null);
    try t.expect(std.mem.indexOf(u8, hint(v, 0, false), "frames per row") != null);
    try t.expect(std.mem.indexOf(u8, hint(v, 0, false), "SH+BKSP above") != null);
}
