//! SWM SEQUENCE EDITOR CORE — the editing half of the SWM song face,
//! as a pure movy-free reducer in the ordedit/patedit mold: the cursor
//! lives with the caller (`hud.State.seq_pos`/`seq_track`/`sub_view`),
//! effects come back as VALUES over decoded `swmod.SeqEntry`s, and the
//! byte surgery they imply is `swmod.seqReplace`'s job, not ours.
//!
//! THE KEY MODEL (session 25) — the IT song face's grammar, spoken in
//! SID-Wizard's vocabulary:
//!
//! - DIGITS EDIT THE KIND UNDER THE CURSOR: a pattern number on a
//!   pattern, the amount on a volume/tempo, the magnitude on a
//!   transpose (sign kept), the target ROW on a jump, the subtune on a
//!   subtune jump — IT shift-entry throughout. On a mark (separator,
//!   END) digits start a fresh PATTERN entry, exactly like typing onto
//!   `+++`/`---` on the IT face: a mark has no digits to shift.
//! - THE KIND KEYS ARE THE GLYPHS THE CELL SHOWS: `t` transpose (on a
//!   transpose it FLIPS the sign), `v` volume, `s` tempo, `j` jump,
//!   `u` subtune jump. `+` is the separator RULE and `-` is END — the
//!   semantic twins of IT's `+++` skip and `---` end, deliberately on
//!   the same two keys (and deliberately NOT the visual twins: the
//!   four-dash rule LOOKS like `---` but it is the one that plays on).
//! - `n` repeats the entry under the cursor, `N` inserts the first
//!   pattern nothing in this subtune places (after the cursor, except
//!   on a terminal last entry, where "after" would never play — the IT
//!   face's END-mark rule, generalized to END and the loop jump).
//! - JUMP OPERANDS ARE ROW NUMBERS in and out (the settled `$FE`
//!   convention); the byte offset is a storage fact the reducer
//!   converts through `seqByteAt`/`seqEntryAt` at the edges.
//!
//! Every refused verb carries its receipt — a key that silently does
//! nothing reads as "the tracker cannot do this" (GOTCHAS, s24).

const std = @import("std");
const swmod = @import("../sid/swmod.zig");
const ordedit = @import("ordedit.zig");

pub const TR_MIN: i8 = -16; // $80
pub const TR_MAX: i8 = 15; // $9F
pub const VOL_MAX: u8 = 15;
pub const TEMPO_MAX: u8 = 63;

pub const Ctx = struct {
    /// Entries in THIS track's sequence. The matrix is ragged, so the
    /// shared cursor can stand past it — every verb there refuses with
    /// the same signpost.
    n_entries: usize = 0,
    /// The highest pattern that exists (SW numbers them from 1). Typing
    /// stops there — a number you cannot play is not a number you meant.
    max_pattern: u8 = 1,
    n_subtunes: usize = 1,
    /// The lowest pattern no track of this subtune places — what `N`
    /// inserts. null = every pattern is placed, so `N` asks the caller
    /// to CREATE one (IV.2).
    next_unused: ?u8 = null,
    /// Room for one more pattern in the module's table ($7F, SW's own
    /// ceiling). false + every-pattern-placed = `N` refuses with the
    /// format's number.
    can_create: bool = true,
};

pub const Key = union(enum) {
    char: u8,
    /// Shift+arrows: +-1 sideways, +-10 vertically, on whatever number
    /// the entry carries (the form kit's own convention).
    adjust: i16,
    insert, // 'n' — another one of THIS entry
    insert_new, // 'N' — a new section: the unused pattern
    delete,
    enter,
};

pub const Action = union(enum) {
    /// Not ours — let the keymap see it.
    pass,
    /// A no-op, and WHY: the receipt for the status line.
    refuse: []const u8,
    /// Overwrite the entry under the cursor (kind changes included —
    /// the surgery resizes and relocates as needed).
    set: swmod.SeqEntry,
    /// Insert AT the cursor, pushing it and everything after down.
    insert: swmod.SeqEntry,
    /// Insert AFTER the cursor; the cursor follows the new entry.
    insert_after: swmod.SeqEntry,
    delete,
    /// 'N' with every pattern placed: the caller CREATES one (IV.2 —
    /// the module owns the table) and inserts it here. `on_cursor`
    /// carries the END-mark rule the unused-pattern path already
    /// speaks: true = land ON a terminal last entry, false = after.
    create_new: struct { on_cursor: bool },
    /// ENTER on a pattern: show it on the grid (1-based SW number).
    show_pattern: u8,
    /// ENTER on a jump: follow it to its target row.
    goto_row: usize,
    /// ENTER on a subtune jump: show that subtune (0-based).
    goto_subtune: usize,
};

/// The `pos`'th ENTRY of a sequence (not its `pos`'th byte).
pub fn entryAt(seq: []const u8, pos: usize) ?swmod.SeqStep {
    var it = swmod.SeqIter{ .seq = seq };
    var n: usize = 0;
    while (it.next()) |s| : (n += 1) {
        if (n == pos) return s;
    }
    return null;
}

const PAST_END =
    "this track has ended - n repeats its last entry, N starts a section";

/// The one router. `seq` is read-only here: the reducer needs current
/// values to shift digits into and rows to convert through, and hands
/// the result back as a VALUE for the caller to encode, apply, record.
pub fn key(seq: []const u8, pos: usize, ctx: Ctx, k: Key) Action {
    const step = entryAt(seq, pos);

    switch (k) {
        .char => |ch| return charAt(seq, step, ctx, ch),
        .adjust => |d| return adjustAt(seq, step, ctx, d),
        .insert => {
            const s = step orelse return .{ .refuse = PAST_END };
            return .{ .insert = s.entry };
        },
        .insert_new => {
            const s = step orelse return .{ .refuse = PAST_END };
            // on a terminal LAST entry, "after" would never play: the
            // section lands ON it and pushes it down (the END-mark rule)
            const terminal = switch (s.entry) {
                .end => true,
                .jump => |tgt| tgt & 0x80 == 0,
                else => false,
            };
            const on_cursor = terminal and pos + 1 >= ctx.n_entries;
            const nu = ctx.next_unused orelse {
                // every pattern is placed: MAKE one (IV.2) — unless
                // the format itself is out of numbers
                if (!ctx.can_create) return .{
                    .refuse = "every pattern is placed - and the format caps at 127",
                };
                return .{ .create_new = .{ .on_cursor = on_cursor } };
            };
            if (on_cursor)
                return .{ .insert = .{ .pattern = nu } };
            return .{ .insert_after = .{ .pattern = nu } };
        },
        .delete => {
            if (step == null) return .{ .refuse = PAST_END };
            if (ctx.n_entries <= 1)
                return .{ .refuse = "the last entry stays - a track needs one" };
            return .delete;
        },
        .enter => {
            const s = step orelse return .{ .refuse = PAST_END };
            return switch (s.entry) {
                .pattern => |p| .{ .show_pattern = if (p == 0) 1 else p },
                .jump => |tgt| if (tgt & 0x80 != 0) blk: {
                    const sub: usize = tgt & 0x7F;
                    if (sub >= ctx.n_subtunes)
                        break :blk .{ .refuse = "that subtune does not exist" };
                    break :blk .{ .goto_subtune = sub };
                } else .{ .goto_row = swmod.seqEntryAt(seq, tgt) },
                else => .{ .refuse = "a seq-FX, not a pattern - ENTER opens patterns and follows jumps" },
            };
        },
    }
}

fn charAt(seq: []const u8, step: ?swmod.SeqStep, ctx: Ctx, ch: u8) Action {
    // THE ALPHABET IS THE FIELD'S, not the screen's (patedit's rule, one
    // grid over): a-f are digits on a PATTERN or a JUMP row — addresses,
    // shown in hex since s48 — and stay hotkeys on a transpose, a volume
    // or a tempo, which are quantities and count in tens. `typeInto`
    // owns that split; here we only ask whether the key looks numeric at
    // all, so the past-the-end signpost fires for the same keys it did.
    const numeric = ordedit.hexDigit(ch) != null;
    const s = step orelse {
        // past the ragged end nothing is standing under the cursor —
        // only keys that MEAN something here get the signpost, the rest
        // stay hotkeys (the pattern hop, the transport)
        if (numeric or kindKey(ch) != null) return .{ .refuse = PAST_END };
        return .pass;
    };

    if (numeric) return typeInto(seq, s.entry, ctx, ch);

    return switch (kindKey(ch) orelse return .pass) {
        .transpose => switch (s.entry) {
            // 't' on a transpose flips it — the sign has no digit key
            .transpose => |v| .{ .set = .{ .transpose = -v } },
            else => .{ .set = .{ .transpose = 0 } },
        },
        .volume => switch (s.entry) {
            .volume => .{ .refuse = "already a MAIN VOLUME - digits 0-15 set it" },
            else => .{ .set = .{ .volume = VOL_MAX } },
        },
        .tempo => switch (s.entry) {
            .tempo => .{ .refuse = "already a TRACK TEMPO - digits 0-63 set it" },
            else => .{ .set = .{ .tempo = 6 } },
        },
        .jump => switch (s.entry) {
            .jump => |tgt| if (tgt & 0x80 == 0)
                .{ .refuse = "already a JUMP - 0-F pick the row it loops to" }
            else
                .{ .set = .{ .jump = 0 } },
            else => .{ .set = .{ .jump = 0 } }, // row 0: loop to the start
        },
        .subtune => switch (s.entry) {
            .jump => |tgt| if (tgt & 0x80 != 0)
                .{ .refuse = "already a SUBTUNE JUMP - digits pick the subtune" }
            else
                .{ .set = .{ .jump = 0x80 } },
            else => .{ .set = .{ .jump = 0x80 } }, // subtune 1
        },
        .separator => switch (s.entry) {
            .separator => .{ .refuse = "already a separator rule ('-' is END, DEL drops it)" },
            else => .{ .set = .{ .separator = 0xF0 } },
        },
        .end => switch (s.entry) {
            .end => .{ .refuse = "already the END (DEL drops it, digits put a pattern here)" },
            else => .{ .set = .end },
        },
    };
}

const Kind = enum { transpose, volume, tempo, jump, subtune, separator, end };

/// THE KIND KEYS ARE THE GLYPHS THE CELL SHOWS — t/v/s/j/u — plus IT's
/// own two: '+' the mark that plays nothing, '-' the mark that stops.
fn kindKey(ch: u8) ?Kind {
    return switch (std.ascii.toLower(ch)) {
        't' => .transpose,
        'v' => .volume,
        's' => .tempo,
        'j' => .jump,
        'u' => .subtune,
        '+' => .separator,
        '-' => .end,
        else => null,
    };
}

/// A digit, into whatever number the entry carries (IT shift-entry via
/// ordedit's helpers — same overflow-restarts rule, same feel). ADDRESSES
/// type in HEX since s48 (the pattern number, and the jump's row) because
/// that is the base the matrix SHOWS them in; the QUANTITIES beside them
/// keep base 10 — a transpose is semitones, a volume is a level, and a
/// tempo is a tempo.
fn typeInto(seq: []const u8, e: swmod.SeqEntry, ctx: Ctx, ch: u8) Action {
    // hex for the addresses, decimal for the quantities — and a field
    // that does not have this character in its alphabet passes it on
    const hexd = ordedit.hexDigit(ch) orelse return .pass;
    const dec: ?u8 = if (ch >= '0' and ch <= '9') ch - '0' else null;
    switch (e) {
        .pattern => |p| return .{ .set = .{
            .pattern = ordedit.typeHexDigit(p, hexd, ctx.max_pattern),
        } },
        .transpose => |v| {
            // digits type the MAGNITUDE, the sign stays ('t' flips it)
            const d = dec orelse return .pass;
            const cap: u8 = if (v < 0) @abs(TR_MIN) else @intCast(TR_MAX);
            const mag = ordedit.typeDigit(@abs(v), d, cap);
            const signed: i8 = @intCast(@min(mag, @abs(TR_MIN)));
            return .{ .set = .{ .transpose = if (v < 0) -signed else signed } };
        },
        .volume => |v| return .{ .set = .{
            .volume = ordedit.typeDigit(v, dec orelse return .pass, VOL_MAX),
        } },
        .tempo => |v| return .{ .set = .{
            .tempo = ordedit.typeDigit(v, dec orelse return .pass, TEMPO_MAX),
        } },
        .jump => |tgt| {
            if (tgt & 0x80 != 0) {
                // subtunes count 1-based on screen, like the picker
                const d = dec orelse return .pass;
                const subs: u8 = @intCast(@min(ctx.n_subtunes, 0x7F));
                const shown = ordedit.typeDigit((tgt & 0x7F) + 1, d, subs);
                return .{ .set = .{ .jump = 0x80 | (@max(shown, 1) - 1) } };
            }
            // typed digits are the ROW; the byte offset is storage
            const last: u8 = @intCast(@min(ctx.n_entries -| 1, 0x7F));
            const row = ordedit.typeHexDigit(
                @intCast(@min(swmod.seqEntryAt(seq, tgt), 0x7F)),
                hexd,
                last,
            );
            const off = swmod.seqByteAt(seq, row);
            return .{ .set = .{ .jump = @intCast(@min(off, 0x7F)) } };
        },
        // a mark has no digits to shift: typing starts a fresh pattern
        .separator, .end => return .{ .set = .{
            .pattern = ordedit.typeHexDigit(0, hexd, ctx.max_pattern),
        } },
    }
}

/// Shift+arrows, on whatever number the entry carries. On a mark they
/// rejoin the number line at pattern 01 (IT's own rule, floor 1 here
/// because SW patterns count from 1).
fn adjustAt(seq: []const u8, step: ?swmod.SeqStep, ctx: Ctx, delta: i16) Action {
    const s = step orelse return .{ .refuse = PAST_END };
    switch (s.entry) {
        .pattern => |p| {
            const base: i32 = @max(p, 1);
            const v = std.math.clamp(base + delta, 1, @as(i32, ctx.max_pattern));
            return .{ .set = .{ .pattern = @intCast(v) } };
        },
        .transpose => |tr| return .{ .set = .{
            .transpose = @intCast(std.math.clamp(@as(i32, tr) + delta, TR_MIN, TR_MAX)),
        } },
        .volume => |v| return .{ .set = .{ .volume = ordedit.nudge(v, delta, VOL_MAX) } },
        .tempo => |v| return .{ .set = .{ .tempo = ordedit.nudge(v, delta, TEMPO_MAX) } },
        .jump => |tgt| {
            if (tgt & 0x80 != 0) {
                const subs: i32 = @intCast(@max(ctx.n_subtunes, 1));
                const shown = std.math.clamp(@as(i32, tgt & 0x7F) + 1 + delta, 1, subs);
                return .{ .set = .{ .jump = 0x80 | @as(u8, @intCast(shown - 1)) } };
            }
            const last: i32 = @intCast(@min(ctx.n_entries -| 1, 0x7F));
            const row = std.math.clamp(
                @as(i32, @intCast(@min(swmod.seqEntryAt(seq, tgt), 0x7F))) + delta,
                0,
                last,
            );
            const off = swmod.seqByteAt(seq, @intCast(row));
            return .{ .set = .{ .jump = @intCast(@min(off, 0x7F)) } };
        },
        .separator, .end => return .{ .set = .{
            .pattern = @intCast(std.math.clamp(@as(i32, delta), 1, @as(i32, ctx.max_pattern))),
        } },
    }
}

/// What the keys can do to the entry under the cursor, in one line that
/// FITS — the SWM face is where a first-time user meets a sequence that
/// is not a list of pattern numbers, and every kind reads differently.
/// The short twins keep an 80-column window honest.
pub fn hint(seq: []const u8, pos: usize, ctx: Ctx, w: usize, buf: []u8) []const u8 {
    const wide = w >= 100;
    const step = entryAt(seq, pos) orelse {
        const last = ctx.n_entries -| 1;
        return std.fmt.bufPrint(
            buf,
            "this track ends at {d:0>3} - n repeats its last entry, N starts a section",
            .{last},
        ) catch "this track has ended";
    };
    return switch (step.entry) {
        .pattern => if (wide)
            "0-F set the pattern  -  t/v/s seq-FX, j/u jumps, '+' rule, '-' END  -  n repeat, N new, DEL drop"
        else
            "0-F=pattern  t/v/s FX  j/u jump  '+' rule  '-' END  n/N/DEL",
        .transpose => if (wide)
            "TRANSPOSE: digits set the amount, 't' flips the sign, Shift+arrows count through zero"
        else
            "TRANSPOSE: digits amount, 't' flips sign, Shift+arrows count",
        .volume => "MAIN VOLUME 0-15: digits type it, Shift+arrows nudge",
        .tempo => "TRACK TEMPO 0-63: digits type it, Shift+arrows nudge",
        .jump => |tgt| if (tgt & 0x80 != 0)
            "SUBTUNE JUMP: digits pick the subtune - ENTER goes there"
        else
            "JUMP: digits pick the ROW it loops to - ENTER follows it",
        .separator => "a visual rule: digits put a pattern here, '-' makes it the END",
        .end => "END: digits put a pattern here instead - DEL drops it",
    };
}

// ------------------------------------------------------------------ tests

const t = std.testing;

// P01 TR-2 V05 S06 ---- P02 J(byte 5 = entry 5): every kind, and a
// two-byte tail so row and byte offset disagree past it.
const SEQ = [_]u8{ 0x01, 0x8E, 0xA5, 0xB6, 0xF0, 0x02, 0xFF, 0x05 };
const CTX = Ctx{ .n_entries = 7, .max_pattern = 9, .n_subtunes = 3, .next_unused = 3 };

fn press(pos: usize, k: Key) Action {
    return key(&SEQ, pos, CTX, k);
}

test "digits edit the kind under the cursor, shift-entry style" {
    // pattern: 01, type 5 -> 15 overflows max 9 -> restart at 5
    try t.expectEqual(swmod.SeqEntry{ .pattern = 5 }, press(0, .{ .char = '5' }).set);
    // volume 05, type 1 -> 51 overflows 15 -> restart 1; then shifting works
    try t.expectEqual(swmod.SeqEntry{ .volume = 1 }, press(2, .{ .char = '1' }).set);
    // tempo 06, type 3 -> 63 fits exactly
    try t.expectEqual(swmod.SeqEntry{ .tempo = 63 }, press(3, .{ .char = '3' }).set);
    // transpose -2: digits set MAGNITUDE, sign kept
    try t.expectEqual(swmod.SeqEntry{ .transpose = -5 }, press(1, .{ .char = '5' }).set);
    // marks are not numbers: typing starts a fresh pattern entry
    try t.expectEqual(swmod.SeqEntry{ .pattern = 7 }, press(4, .{ .char = '7' }).set);
    // a letter nobody bound falls through to the hotkeys
    try t.expectEqual(Action.pass, press(0, .{ .char = 'q' }));
}

test "jump digits are ROWS; the stored operand is the byte offset" {
    // the jump at entry 6 points at byte 5 = row 5; type 2 -> row 52
    // overflows (last row 6) -> restart at row 2 = byte 2
    const a = press(6, .{ .char = '2' });
    try t.expectEqual(swmod.SeqEntry{ .jump = 2 }, a.set);
    // nudge follows rows too: row 5 + 1 = row 6, which STARTS at byte 6
    const b = press(6, .{ .adjust = 1 });
    try t.expectEqual(swmod.SeqEntry{ .jump = 6 }, b.set);
    // ... and clamps at the last row
    const c = press(6, .{ .adjust = 10 });
    try t.expectEqual(swmod.SeqEntry{ .jump = 6 }, c.set);
}

test "the kind keys are the glyphs the cell shows" {
    try t.expectEqual(swmod.SeqEntry{ .transpose = 0 }, press(0, .{ .char = 't' }).set);
    try t.expectEqual(swmod.SeqEntry{ .volume = 15 }, press(0, .{ .char = 'v' }).set);
    try t.expectEqual(swmod.SeqEntry{ .tempo = 6 }, press(0, .{ .char = 'S' }).set);
    try t.expectEqual(swmod.SeqEntry{ .jump = 0 }, press(0, .{ .char = 'j' }).set);
    try t.expectEqual(swmod.SeqEntry{ .jump = 0x80 }, press(0, .{ .char = 'u' }).set);
    try t.expectEqual(swmod.SeqEntry{ .separator = 0xF0 }, press(0, .{ .char = '+' }).set);
    try t.expectEqual(swmod.SeqEntry.end, press(0, .{ .char = '-' }).set);
    // 't' on a transpose FLIPS it; the others refuse their own kind
    try t.expectEqual(swmod.SeqEntry{ .transpose = 2 }, press(1, .{ .char = 't' }).set);
    try t.expect(press(2, .{ .char = 'v' }) == .refuse);
    try t.expect(press(3, .{ .char = 's' }) == .refuse);
    try t.expect(press(6, .{ .char = 'j' }) == .refuse);
    // ... but j/u convert BETWEEN the two jump flavours
    try t.expectEqual(swmod.SeqEntry{ .jump = 0x80 }, press(6, .{ .char = 'u' }).set);
}

test "subtune jumps count 1-based on screen" {
    const sub = [_]u8{ 0x01, 0xFF, 0x81 }; // U02 (subtune index 1)
    const ctx = Ctx{ .n_entries = 2, .max_pattern = 9, .n_subtunes = 3 };
    // type 3: shown 2 -> 23 overflows 3 subtunes -> restart shown 3 -> index 2
    const a = key(&sub, 1, ctx, .{ .char = '3' });
    try t.expectEqual(swmod.SeqEntry{ .jump = 0x82 }, a.set);
    // nudge up from shown 2 -> shown 3; clamped at the count
    try t.expectEqual(swmod.SeqEntry{ .jump = 0x82 }, key(&sub, 1, ctx, .{ .adjust = 1 }).set);
    try t.expectEqual(swmod.SeqEntry{ .jump = 0x82 }, key(&sub, 1, ctx, .{ .adjust = 10 }).set);
    try t.expectEqual(swmod.SeqEntry{ .jump = 0x80 }, key(&sub, 1, ctx, .{ .adjust = -10 }).set);
    // ENTER goes there (0-based for the caller)
    try t.expectEqual(@as(usize, 1), key(&sub, 1, ctx, .enter).goto_subtune);
}

test "adjust counts within each kind's range" {
    try t.expectEqual(swmod.SeqEntry{ .pattern = 2 }, press(0, .{ .adjust = 1 }).set);
    try t.expectEqual(swmod.SeqEntry{ .pattern = 9 }, press(0, .{ .adjust = 10 }).set); // clamp
    try t.expectEqual(swmod.SeqEntry{ .pattern = 1 }, press(0, .{ .adjust = -10 }).set); // floor 1
    try t.expectEqual(swmod.SeqEntry{ .transpose = -12 }, press(1, .{ .adjust = -10 }).set);
    try t.expectEqual(swmod.SeqEntry{ .transpose = -16 }, press(1, .{ .adjust = -100 }).set);
    try t.expectEqual(swmod.SeqEntry{ .volume = 6 }, press(2, .{ .adjust = 1 }).set);
    try t.expectEqual(swmod.SeqEntry{ .tempo = 16 }, press(3, .{ .adjust = 10 }).set);
    // a mark rejoins the number line at pattern 01
    try t.expectEqual(swmod.SeqEntry{ .pattern = 1 }, press(4, .{ .adjust = 1 }).set);
    try t.expectEqual(swmod.SeqEntry{ .pattern = 1 }, press(4, .{ .adjust = -1 }).set);
}

test "n repeats, N places the unused pattern with the END-mark rule" {
    // 'n' copies whatever is under the cursor, seq-FX included
    try t.expectEqual(swmod.SeqEntry{ .volume = 5 }, press(2, .insert).insert);
    // 'N' inserts AFTER mid-list...
    try t.expectEqual(swmod.SeqEntry{ .pattern = 3 }, press(2, .insert_new).insert_after);
    // ... but ON a terminal last entry (here the loop jump)
    try t.expectEqual(swmod.SeqEntry{ .pattern = 3 }, press(6, .insert_new).insert);
    // every pattern placed: N asks the caller to MAKE one (IV.2), the
    // END-mark rule riding along...
    var full = CTX;
    full.next_unused = null;
    try t.expect(!key(&SEQ, 2, full, .insert_new).create_new.on_cursor);
    try t.expect(key(&SEQ, 6, full, .insert_new).create_new.on_cursor);
    // ... unless the format is out of numbers — then the reason comes
    // back, not silence
    full.can_create = false;
    try t.expect(key(&SEQ, 0, full, .insert_new) == .refuse);
}

test "delete keeps one entry; ENTER opens, follows, or explains" {
    try t.expectEqual(Action.delete, press(2, .delete));
    const one = [_]u8{0x01};
    const ctx1 = Ctx{ .n_entries = 1, .max_pattern = 9 };
    try t.expect(key(&one, 0, ctx1, .delete) == .refuse);

    try t.expectEqual(@as(u8, 1), press(0, .enter).show_pattern);
    try t.expectEqual(@as(usize, 5), press(6, .enter).goto_row);
    try t.expect(press(3, .enter) == .refuse); // a tempo is not a pattern
}

test "past the ragged end every verb signposts, hotkeys still pass" {
    try t.expect(press(20, .{ .char = '5' }) == .refuse);
    try t.expect(press(20, .{ .char = 'v' }) == .refuse);
    try t.expect(press(20, .insert) == .refuse);
    try t.expect(press(20, .delete) == .refuse);
    try t.expect(press(20, .enter) == .refuse);
    try t.expect(press(20, .{ .adjust = 1 }) == .refuse);
    try t.expectEqual(Action.pass, press(20, .{ .char = 'q' }));
}

test "hint: one line per kind, and the ragged-end signpost names the row" {
    var buf: [96]u8 = undefined;
    try t.expect(std.mem.startsWith(u8, hint(&SEQ, 1, CTX, 120, &buf), "TRANSPOSE"));
    try t.expect(std.mem.startsWith(u8, hint(&SEQ, 6, CTX, 80, &buf), "JUMP"));
    const past = hint(&SEQ, 20, CTX, 80, &buf);
    try t.expect(std.mem.indexOf(u8, past, "006") != null);
    // the narrow pattern line fits an 80-column window beside the frame
    try t.expect(hint(&SEQ, 0, CTX, 80, &buf).len <= 76);
}
