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
//! - `n` repeats the entry under the cursor, right below it, so that a
//!   loop to it plays both (m64, s185); `N` inserts the first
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
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const swmod = duet.sid.swmod;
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
    /// The lowest phrase number no track of this subtune places — what
    /// `N` inserts. null = every one of them is placed already, which
    /// M27 makes a plain refusal: nothing is ever created.
    next_unused: ?u8 = null,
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
    /// THE PICKER's road (s72): a kind, straight in. The letters below
    /// resolve to the same values, so the popup and the chord are one
    /// implementation and not two.
    kind: Kind,
};

/// What an entry can BE. The letters are the glyphs the cell shows;
/// `pattern` has no letter of its own because digits type it.
pub const Kind = enum { pattern, transpose, volume, tempo, jump, subtune, separator, end };

/// Does this entry END a track? SID-Wizard's own rule, and the law this
/// editor keeps: **every orderlist column ends in an END or a JUMP**
/// (m64, s72). Both halt the walk down the list — the jump by leaving
/// it — so both are terminators and neither may be walked past.
pub fn isTerminal(e: swmod.SeqEntry) bool {
    return switch (e) {
        .end, .jump => true,
        else => false,
    };
}

pub fn kindIsTerminal(k: Kind) bool {
    return switch (k) {
        .end, .jump, .subtune => true,
        else => false,
    };
}

/// The LAST entry of a sequence, and whether it terminates it. A file
/// somebody else wrote can arrive unterminated — DUET never rewrites
/// loaded bytes — so this is a question, not an assumption.
pub fn lastEntry(seq: []const u8) ?swmod.SeqEntry {
    var it = swmod.SeqIter{ .seq = seq };
    var last: ?swmod.SeqEntry = null;
    while (it.next()) |s| last = s.entry;
    return last;
}

pub fn terminated(seq: []const u8) bool {
    return isTerminal(lastEntry(seq) orelse return false);
}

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
    /// The entry under the cursor once more, AFTER it; the cursor stays.
    repeat: swmod.SeqEntry,
    /// Insert AFTER the cursor; the cursor follows the new entry.
    insert_after: swmod.SeqEntry,
    delete,
    /// 'N' with every pattern placed: the caller CREATES one (IV.2 —
    /// the module owns the table) and inserts it here. `on_cursor`
    /// carries the END-mark rule the unused-pattern path already
    /// speaks: true = land ON a terminal last entry, false = after.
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
    "this track has ended - typing here ADDS a row at its end ('N' too)";

/// The one router. `seq` is read-only here: the reducer needs current
/// values to shift digits into and rows to convert through, and hands
/// the result back as a VALUE for the caller to encode, apply, record.
pub fn key(seq: []const u8, pos: usize, ctx: Ctx, k: Key) Action {
    // PAST THIS TRACK'S END the cursor is standing on nothing — the
    // matrix is ragged, and those rows belong to the longer tracks
    // beside it. A placing verb still MEANS this track, so it resolves
    // onto the row that ends it and adds there (s72). Everything below
    // then reads as "at the end", which is the terminator law's own
    // case: a phrase goes ABOVE the end, and END/JUMP convert it.
    // (`applySeqEdit` lands the edit on that row and takes the cursor
    // with it, so what you typed is where you are.)
    const past = pos >= ctx.n_entries and ctx.n_entries > 0;
    // the raw cell for the verbs that are ABOUT a row (repeat it, drop
    // it, open what it names), the resolved one for the verbs that PLACE
    // something — those mean the track, and the track ends where it ends
    const raw = entryAt(seq, pos);
    const step = if (past) entryAt(seq, ctx.n_entries - 1) else raw;

    switch (k) {
        .char => |ch| return charAt(seq, step, ctx, ch, past),
        .kind => |kd| {
            const s = step orelse return .{ .refuse = PAST_END };
            return kindAt(seq, s, ctx, kd, past);
        },
        .adjust => |d| return adjustAt(seq, step, ctx, d, past),
        .insert => {
            // 'n' is "another one of THIS entry", and past the end there
            // is no this — repeating the terminator would give a track
            // two ends
            const s = raw orelse return .{ .refuse = PAST_END };
            // ... AND ON THE ROW THAT ENDS THE TRACK IT MAKES A PHRASE,
            // not a second end (m64, s73). **01**, which is what
            // SID-Wizard's own insert writes into the freed place
            // (`commonsubs.seqInst`: *"lda #$01 — value to write into
            // empty place"*) — m64 checked it against the real thing:
            // *"It seems to me it ALWAYS just inserts a pattern 01"*.
            if (atTrackEnd(seq, s)) return .{ .insert = .{ .pattern = 1 } };
            return .{ .repeat = s.entry };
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
            // M27: `N` places the lowest phrase number this subtune
            // does not place yet. It never CREATES — all 127 of
            // SID-Wizard's numbers exist from load — so running out of
            // unplaced ones is simply a refusal.
            const nu = ctx.next_unused orelse return .{
                .refuse = "every phrase number is already placed here",
            };
            if (on_cursor)
                return .{ .insert = .{ .pattern = nu } };
            return .{ .insert_after = .{ .pattern = nu } };
        },
        .delete => {
            const s = raw orelse return .{ .refuse = PAST_END };
            if (ctx.n_entries <= 1)
                return .{ .refuse = "the last entry stays - a track needs one" };
            // THE TERMINATOR LAW: the row that ends the track is not a
            // row you can drop — every SID-Wizard orderlist ends in an
            // END or a JUMP, and one that ended in a phrase would walk
            // the C64 into whatever bytes came next.
            if (atTrackEnd(seq, s))
                return .{ .refuse = if (s.entry == .end)
                    "the last row stays - 'j' makes it a JUMP, or DEL a row above it"
                else
                    "the last row stays - '-' makes it an END, or DEL a row above it" };
            return .delete;
        },
        .enter => {
            const s = raw orelse return .{ .refuse = PAST_END };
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

fn charAt(seq: []const u8, step: ?swmod.SeqStep, ctx: Ctx, ch: u8, past: bool) Action {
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

    // A DIGIT ON THE ROW THAT ENDS THE TRACK ADDS A PHRASE ABOVE IT.
    // The END has no digits of its own to shift, and replacing it is
    // the one thing the terminator law forbids — so the obvious gesture
    // (stand on the end, type the next phrase number) grows the list
    // instead. A JUMP's digits ARE its value, the row it loops to, so it
    // keeps them — unless the cursor came from PAST the end, where the
    // digit was never about the terminator at all.
    if (numeric and (past or (atTrackEnd(seq, s) and s.entry == .end))) {
        return .{ .insert = .{ .pattern = ordedit.typeHexDigit(
            0,
            ordedit.hexDigit(ch) orelse return .pass,
            ctx.max_pattern,
        ) } };
    }
    if (numeric) return typeInto(seq, s.entry, ctx, ch);

    return kindAt(seq, s, ctx, kindKey(ch) orelse return .pass, past);
}

/// Is this step the one that ENDS the track? Both halves matter: it has
/// to BE a terminator, and it has to be the LAST entry — a foreign file
/// can carry a jump in the middle of a list, and that one is an
/// ordinary row.
fn atTrackEnd(seq: []const u8, s: swmod.SeqStep) bool {
    return isTerminal(s.entry) and s.at + s.len >= seq.len;
}

/// ... by row, for the caller (the picker asks it to pick its scope).
pub fn atEnd(seq: []const u8, pos: usize) bool {
    return atTrackEnd(seq, entryAt(seq, pos) orelse return false);
}

/// PLACE A KIND on the entry under the cursor — the one road the letters
/// and the picker both take.
///
/// **THE TERMINATOR LAW** lives here (m64, s72: *"in sid wizard every
/// orderlist column ends with either END or a JMP … there may never be
/// an 'empty' slot at the end"*). On the row that ENDS the track:
///
///   - another TERMINATOR converts it in place — END becomes a jump,
///     a jump becomes an END. That is the only thing the last row can
///     turn into.
///   - anything else INSERTS ABOVE it instead of replacing it, so the
///     track grows and its end goes on being its end. Typing a phrase
///     number onto the END is how you add a row, and it stays legal.
fn kindAt(seq: []const u8, s: swmod.SeqStep, ctx: Ctx, kd: Kind, past: bool) Action {
    if ((past or atTrackEnd(seq, s)) and !kindIsTerminal(kd))
        return .{ .insert = defaultOf(kd, ctx) };
    // "Orderlist must not begin with $FE/$FF!" — the SID-Wizard manual's
    // own exclamation mark (section III.3). A list whose first byte is a
    // terminator has nothing to play and its jump would loop on itself.
    if (kindIsTerminal(kd) and s.at == 0)
        return .{ .refuse = "an orderlist cannot BEGIN with an END or a JUMP - put a phrase first" };
    // ... AND A TERMINATOR ONLY EVER LANDS ON THE ROW THAT ALREADY ENDS
    // THE TRACK (m64, s73: *"you can not place a JMP arbitrary in the
    // orderlist. Only on the END marker. Same with U."*). SID-Wizard has
    // no END/JUMP keys at all — you type hex, and its writer allows
    // `$FE`/`$FF` in exactly one place: `chkfeff` is reached only when
    // the byte under the cursor is ALREADY one, and refuses any result
    // below `$FE`; every other row takes the `cmp #$fe / bcs notwri1`
    // road, commented *"but don't allow typing $fe/$ff anywhere"*. To
    // move a track's end, drop the rows above it — the end comes up.
    if (kindIsTerminal(kd) and !(past or atTrackEnd(seq, s)))
        return .{ .refuse = "an END or a JUMP only goes on the row that ENDS the track - DEL rows to move it up" };
    return switch (kd) {
        .pattern => switch (s.entry) {
            .pattern => .{ .refuse = "already a phrase - 0-F set its number" },
            else => .{ .set = .{ .pattern = 1 } },
        },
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
            .end => .{ .refuse = "already the END ('j' loops instead, DEL drops the row)" },
            else => .{ .set = .end },
        },
    };
}

/// A TYPED PHRASE NUMBER IS NEVER `$00`. SID-Wizard's value writer says
/// it in one line — *"don't let pattern number to be $00 (it's special
/// value)"*, followed by *"write 1 if user wants to write 0"* — because
/// `$00` is the EMPTY slot and not a phrase (m64, s73: *"why can I enter
/// 00? I thought 00 is the 'empty' mark"*). Typing `0` gives phrase 01,
/// and the empty slot is placed by its own road, never by a digit.
fn phraseOf(v: u8) swmod.SeqEntry {
    return .{ .pattern = @max(v, 1) };
}

/// What a kind is BORN as when it is placed rather than typed.
fn defaultOf(kd: Kind, ctx: Ctx) swmod.SeqEntry {
    _ = ctx;
    return switch (kd) {
        .pattern => .{ .pattern = 1 },
        .transpose => .{ .transpose = 0 },
        .volume => .{ .volume = VOL_MAX },
        .tempo => .{ .tempo = 6 },
        .jump => .{ .jump = 0 },
        .subtune => .{ .jump = 0x80 },
        .separator => .{ .separator = 0xF0 },
        .end => .end,
    };
}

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
        // A `$00` FROM A FOREIGN FILE takes a number, so it is never a
        // dead cell — DUET's own editor cannot make one (SW's cannot
        // either: `$00` is the zero-fill after the end), but a converter
        // could, and a row you cannot fill would be a hole with a cursor
        // in it
        .empty => return .{ .set = phraseOf(ordedit.typeHexDigit(0, hexd, ctx.max_pattern)) },
        .pattern => |p| return .{ .set = phraseOf(
            ordedit.typeHexDigit(p, hexd, ctx.max_pattern),
        ) },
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
fn adjustAt(seq: []const u8, step: ?swmod.SeqStep, ctx: Ctx, delta: i16, past: bool) Action {
    const s = step orelse return .{ .refuse = PAST_END };
    // PAST THE END there is no number under the cursor to count, and
    // what the nudge means is *put one here*: phrase 01, added above
    // the track's end (m64, s72 — *"shift R on an empty cell need to
    // increase 'empty' to 01"*).
    if (past) return .{ .insert = .{
        .pattern = @intCast(std.math.clamp(@as(i32, delta), 1, @as(i32, ctx.max_pattern))),
    } };
    switch (s.entry) {
        // `$00` is the empty slot, and one step up from it is 01
        .empty => return .{ .set = .{
            .pattern = @intCast(std.math.clamp(@as(i32, delta), 1, @as(i32, ctx.max_pattern))),
        } },
        .pattern => |p| {
            // `00` is SW's empty phrase byte, and one step up from it is
            // **01** — `@max(p, 1) + delta` handed back 02 and skipped
            // the number the nudge was reaching for (m64, s72). The
            // FLOOR is still 1: there is no phrase 0 to count down to.
            const v = std.math.clamp(@as(i32, p) + delta, 1, @as(i32, ctx.max_pattern));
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
        .separator, .end => {
            // a mark rejoins the number line at phrase 01 — but on the
            // row that ENDS the track it does it by ADDING one above,
            // because the end goes on being the end (the terminator law)
            const p: u8 = @intCast(std.math.clamp(@as(i32, delta), 1, @as(i32, ctx.max_pattern)));
            if (atTrackEnd(seq, s)) return .{ .insert = .{ .pattern = p } };
            return .{ .set = .{ .pattern = p } };
        },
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
        // PAST THE TRACK'S END the old line taught two keys and stopped
        // — which is where m64 went looking for a way to place a JUMP
        // and found none (s72). It names the road now: any placing key
        // lands on the track's own end, and ENTER lists them.
        // the row is an ADDRESS, so it reads HEX — the base the matrix
        // shows its rows in (s48's rule; this line had been decimal)
        return std.fmt.bufPrint(
            buf,
            "this track ends at {X:0>3} - typing here ADDS a row there, ENTER lists the kinds",
            .{last},
        ) catch "this track has ended - ENTER lists what to add";
    };
    return switch (step.entry) {
        // the keys that edit it; the line above says what opens it and
        // names `^P`, which lists all of them (XXXIV.2b)
        .pattern => if (w >= 132)
            "0-F phrase  t v s seq-FX  '+' separator  n repeat, ALT+INS repeat ROW  ^D ROW as new, ALT+D phrase as new  N unused  DEL delete"
        else if (wide)
            "0-F phrase  t v s seq-FX  n repeat, ALT+INS repeat ROW  ^D ROW as new, ALT+D phrase  N unused"
        else
            "0-F phrase  t v s FX  n repeat, ALT+INS ROW  ^D ROW as new, ALT+D phrase",
        .transpose => if (wide)
            "TRANSPOSE: digits set the amount, 't' flips the sign, Shift+arrows count through zero"
        else
            "TRANSPOSE: digits amount, 't' flips sign, Shift+arrows count",
        .volume => "MAIN VOLUME 0-15: digits type it, Shift+arrows nudge",
        .tempo => "TRACK TEMPO 0-63: digits type it, Shift+arrows nudge",
        .jump => |tgt| if (tgt & 0x80 != 0)
            "SUBTUNE JUMP ends the track: digits pick it, '-' halts instead, 'j' loops"
        else
            "JUMP ends the track: digits pick the ROW - ENTER follows it, '-' halts instead",
        .empty => "$00 - not a song value in SID-Wizard: 0-F make it a phrase",
        .separator => "SECTION MARK: Shift+arrows count its ID, 0-F put a phrase here",
        // the terminator's own line, and it says what the two keys that
        // reach it do — 'j' is the only OTHER thing this row can be
        // the ONE row j/u/- are legal on, so it is the row that says so
        .end => "END of the track: 'j'/'u' loop instead, 0-F add a phrase above it",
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
    try t.expectEqual(swmod.SeqEntry{ .separator = 0xF0 }, press(0, .{ .char = '+' }).set);
    // ... but a TERMINATOR only on the row that already ends the track
    // (s73): SEQ's entry 6 is its jump, so j/u/- land only there
    try t.expect(press(0, .{ .char = 'j' }) == .refuse);
    try t.expect(press(2, .{ .char = 'u' }) == .refuse);
    try t.expect(press(4, .{ .char = '-' }) == .refuse);
    try t.expectEqual(swmod.SeqEntry{ .jump = 0x80 }, press(6, .{ .char = 'u' }).set);
    try t.expectEqual(swmod.SeqEntry.end, press(6, .{ .char = '-' }).set);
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
    try t.expectEqual(swmod.SeqEntry{ .volume = 5 }, press(2, .insert).repeat);
    // 'N' inserts AFTER mid-list...
    try t.expectEqual(swmod.SeqEntry{ .pattern = 3 }, press(2, .insert_new).insert_after);
    // ... but ON a terminal last entry (here the loop jump)
    try t.expectEqual(swmod.SeqEntry{ .pattern = 3 }, press(6, .insert_new).insert);
    // every phrase number placed: N refuses with the reason (M27 — it
    // never CREATED anything; the numbers were always there)
    var full = CTX;
    full.next_unused = null;
    try t.expect(key(&SEQ, 2, full, .insert_new) == .refuse);
    try t.expect(key(&SEQ, 6, full, .insert_new) == .refuse);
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

test "s72: past the ragged end a PLACING verb adds a row at the track's end" {
    // SEQ ends in a JUMP at entry 6, so entry 6 IS the terminator and
    // everything placed from out here goes ABOVE it (the terminator law)
    try t.expectEqual(swmod.SeqEntry{ .pattern = 5 }, press(20, .{ .char = '5' }).insert);
    try t.expectEqual(swmod.SeqEntry{ .volume = 15 }, press(20, .{ .char = 'v' }).insert);
    try t.expectEqual(swmod.SeqEntry{ .transpose = 0 }, press(20, .{ .kind = .transpose }).insert);
    // ... and the nudge means "put one here": phrase 01, not 02 and not
    // a nudge of whatever the terminator carries (m64's own ask)
    try t.expectEqual(swmod.SeqEntry{ .pattern = 1 }, press(20, .{ .adjust = 1 }).insert);
    // a TERMINATOR placed out here converts the end instead of doubling it
    try t.expectEqual(swmod.SeqEntry.end, press(20, .{ .kind = .end }).set);
    try t.expectEqual(swmod.SeqEntry{ .jump = 0x80 }, press(20, .{ .kind = .subtune }).set);
    // 'N' adds the unused phrase above the end; 'n' has no THIS entry to
    // repeat out here, and repeating the terminator would give a track
    // two ends
    try t.expectEqual(swmod.SeqEntry{ .pattern = 3 }, press(20, .insert_new).insert);
    try t.expect(press(20, .insert) == .refuse);
    try t.expect(press(20, .delete) == .refuse);
    try t.expect(press(20, .enter) == .refuse);
    // a letter nobody bound is still a hotkey, wherever the cursor is
    try t.expectEqual(Action.pass, press(20, .{ .char = 'q' }));
}

test "s72: THE TERMINATOR LAW - a track ends in an END or a JUMP" {
    // P01 END: two entries, the second one the end of the track
    const seq = [_]u8{ 0x01, 0xFE };
    const ctx = Ctx{ .n_entries = 2, .max_pattern = 9, .n_subtunes = 1, .next_unused = 2 };

    // it can only become the OTHER terminator (m64: "the End can via
    // ENTER only be changed to a JMP")
    try t.expectEqual(swmod.SeqEntry{ .jump = 0 }, key(&seq, 1, ctx, .{ .kind = .jump }).set);
    try t.expectEqual(swmod.SeqEntry{ .jump = 0x80 }, key(&seq, 1, ctx, .{ .char = 'u' }).set);
    try t.expect(key(&seq, 1, ctx, .{ .kind = .end }) == .refuse); // already it

    // everything else lands ABOVE it, so the end goes on being the end
    try t.expectEqual(swmod.SeqEntry{ .pattern = 7 }, key(&seq, 1, ctx, .{ .char = '7' }).insert);
    try t.expectEqual(swmod.SeqEntry{ .pattern = 1 }, key(&seq, 1, ctx, .{ .adjust = 1 }).insert);
    try t.expectEqual(swmod.SeqEntry{ .tempo = 6 }, key(&seq, 1, ctx, .{ .kind = .tempo }).insert);
    try t.expectEqual(swmod.SeqEntry{ .separator = 0xF0 }, key(&seq, 1, ctx, .{ .char = '+' }).insert);

    // ... and it cannot be dropped: a column that ended in a phrase
    // would walk the C64 into whatever bytes came next
    try t.expect(std.mem.indexOf(u8, key(&seq, 1, ctx, .delete).refuse, "'j' makes it a JUMP") != null);
    try t.expectEqual(Action.delete, key(&seq, 0, ctx, .delete)); // a row above it: fine

    // A JUMP's OWN DIGITS still pick the row it loops to — that is its
    // value, not a phrase number (the one thing the END has not got)
    const loop = [_]u8{ 0x01, 0x02, 0xFF, 0x00 };
    const lctx = Ctx{ .n_entries = 3, .max_pattern = 9, .n_subtunes = 1 };
    try t.expectEqual(swmod.SeqEntry{ .jump = 1 }, key(&loop, 2, lctx, .{ .char = '1' }).set);
    try t.expectEqual(swmod.SeqEntry.end, key(&loop, 2, lctx, .{ .char = '-' }).set);
    // DEL there names the key that takes the jump away, a `U##` the same
    const sub = [_]u8{ 0x01, 0x02, 0xFF, 0x80 };
    for ([_][]const u8{ &loop, &sub }) |s|
        try t.expect(std.mem.indexOf(u8, key(s, 2, lctx, .delete).refuse, "'-' makes it an END") != null);

    // A JUMP IN THE MIDDLE of a foreign list is an ordinary row: the law
    // is about the LAST entry, not about the byte
    const mid = [_]u8{ 0xFF, 0x00, 0x01, 0xFE };
    const mctx = Ctx{ .n_entries = 3, .max_pattern = 9, .n_subtunes = 1 };
    try t.expectEqual(Action.delete, key(&mid, 0, mctx, .delete));
    // ... so a kind REPLACES it there, where the same key one row down
    // (on the real end) would have inserted above instead
    try t.expectEqual(swmod.SeqEntry{ .transpose = 0 }, key(&mid, 0, mctx, .{ .kind = .transpose }).set);
    try t.expectEqual(swmod.SeqEntry{ .transpose = 0 }, key(&mid, 2, mctx, .{ .kind = .transpose }).insert);
}

test "s72: the empty phrase byte nudges to 01, not past it" {
    // `00` is SW's empty phrase: one step up is 01 (it used to be 02,
    // because the floor was applied before the delta)
    const seq = [_]u8{ 0x00, 0xFE };
    const ctx = Ctx{ .n_entries = 2, .max_pattern = 9 };
    try t.expectEqual(swmod.SeqEntry{ .pattern = 1 }, key(&seq, 0, ctx, .{ .adjust = 1 }).set);
    try t.expectEqual(swmod.SeqEntry{ .pattern = 1 }, key(&seq, 0, ctx, .{ .adjust = -1 }).set);
    try t.expectEqual(swmod.SeqEntry{ .pattern = 9 }, key(&seq, 0, ctx, .{ .adjust = 10 }).set);
    // ... and from a real phrase it still counts one at a time
    const one = [_]u8{ 0x01, 0xFE };
    try t.expectEqual(swmod.SeqEntry{ .pattern = 2 }, key(&one, 0, ctx, .{ .adjust = 1 }).set);
}

test "s73: $00 IS WHAT COMES AFTER THE END - never a song value" {
    // m64, having started the real SID-Wizard: *"It seems to me it
    // ALWAYS just inserts a pattern 01! and i have NO WAY to enter a 00.
    // 00 can not be in the song, i guess it is what is after end."* Its
    // sources say the same in four places — `datawriter.inc`: "don't let
    // pattern number to be $00 (it's special value)" / "write 1 if user
    // wants to write 0" / "don't let pattern $00 to be overwritten";
    // `commonsubs.sseqend`: the cursor SNAPS off a `$00` to the end.
    const seq = [_]u8{ 0x05, 0x00, 0xFE };
    const ctx = Ctx{ .n_entries = 3, .max_pattern = 0x7F, .n_subtunes = 1 };
    // shift-entry still shifts: 05 + '0' = 50
    try t.expectEqual(swmod.SeqEntry{ .pattern = 0x50 }, key(&seq, 0, ctx, .{ .char = '0' }).set);
    // ... and where the shift OVERFLOWS and restarts at zero, the zero
    // becomes ONE rather than the empty slot
    const z = [_]u8{ 0x10, 0xFE };
    const zctx = Ctx{ .n_entries = 2, .max_pattern = 0x20, .n_subtunes = 1 };
    try t.expectEqual(swmod.SeqEntry{ .pattern = 1 }, key(&z, 0, zctx, .{ .char = '0' }).set);

    // THE EMPTY SLOT IS A ROW: a digit fills it, a nudge starts it at 01
    try t.expectEqual(swmod.SeqEntry{ .pattern = 7 }, key(&seq, 1, ctx, .{ .char = '7' }).set);
    try t.expectEqual(swmod.SeqEntry{ .pattern = 1 }, key(&seq, 1, ctx, .{ .adjust = 1 }).set);
    // ... and NOTHING can create one: it decodes (a foreign file could
    // carry one) and it draws as dots, but no key, nudge or picker row
    // makes one, because it is not a value a song has
    inline for (@typeInfo(Kind).@"enum".fields) |f| {
        const kd: Kind = @enumFromInt(f.value);
        const a = key(&seq, 0, ctx, .{ .kind = kd });
        if (a == .set) try t.expect(a.set != .empty);
        if (a == .insert) try t.expect(a.insert != .empty);
    }
}

test "s73: INS on the END makes a PHRASE 01, never a second end" {
    // SID-Wizard's `seqInst` writes `$01` into the freed place, and m64
    // confirmed it against the running editor
    const seq = [_]u8{ 0x05, 0x07, 0xFE };
    const ctx = Ctx{ .n_entries = 3, .max_pattern = 0x20, .n_subtunes = 1 };
    try t.expectEqual(swmod.SeqEntry{ .pattern = 1 }, key(&seq, 2, ctx, .insert).insert);
    // ... on an ordinary row it still repeats THAT row (DUET's own 'n',
    // the IT face's verb — only the END row differs)
    try t.expectEqual(swmod.SeqEntry{ .pattern = 5 }, key(&seq, 0, ctx, .insert).repeat);
    // a track that is ONLY an end gets the same phrase 01
    const lone = [_]u8{0xFE};
    const lctx = Ctx{ .n_entries = 1, .max_pattern = 0x20, .n_subtunes = 1 };
    try t.expectEqual(swmod.SeqEntry{ .pattern = 1 }, key(&lone, 0, lctx, .insert).insert);
    const lj = [_]u8{ 0xFF, 0x00 };
    try t.expectEqual(swmod.SeqEntry{ .pattern = 1 }, key(&lj, 0, lctx, .insert).insert);
}

test "s73: a terminator goes ONLY on the row that ends the track" {
    // m64: "you can not place a JMP arbitrary in the orderlist. Only on
    // the END marker. Same with U." SID-Wizard has no END/JUMP keys —
    // its writer reaches `$FE`/`$FF` only through `chkfeff`, which runs
    // when the byte under the cursor is ALREADY one.
    const seq = [_]u8{ 0x01, 0x02, 0x03, 0xFE };
    const ctx = Ctx{ .n_entries = 4, .max_pattern = 0x20, .n_subtunes = 2 };
    for ([_]Kind{ .end, .jump, .subtune }) |kd| {
        try t.expect(key(&seq, 0, ctx, .{ .kind = kd }) == .refuse);
        try t.expect(key(&seq, 1, ctx, .{ .kind = kd }) == .refuse);
        try t.expect(key(&seq, 2, ctx, .{ .kind = kd }) == .refuse);
    }
    // ... and on the end they convert, which is the only edit it takes
    try t.expectEqual(swmod.SeqEntry{ .jump = 0 }, key(&seq, 3, ctx, .{ .kind = .jump }).set);
    try t.expectEqual(swmod.SeqEntry{ .jump = 0x80 }, key(&seq, 3, ctx, .{ .kind = .subtune }).set);
    // the BODY kinds are the mirror image: fine anywhere, and above the
    // end rather than over it
    try t.expectEqual(swmod.SeqEntry{ .tempo = 6 }, key(&seq, 1, ctx, .{ .kind = .tempo }).set);
    try t.expectEqual(swmod.SeqEntry{ .tempo = 6 }, key(&seq, 3, ctx, .{ .kind = .tempo }).insert);
}

fn seqedit_kind_is_terminal_or_same(kd: Kind) bool {
    // row 0 of SEQ is a phrase: only the three terminators refuse there
    return kindIsTerminal(kd);
}

test "s72: the picker's kinds are the letters' kinds" {
    // every kind reachable by letter is reachable by Key.kind, and both
    // land on the same entry — one implementation, two roads
    const pairs = [_]struct { ch: u8, kd: Kind }{
        .{ .ch = 't', .kd = .transpose },
        .{ .ch = 'v', .kd = .volume },
        .{ .ch = 's', .kd = .tempo },
        .{ .ch = 'j', .kd = .jump },
        .{ .ch = 'u', .kd = .subtune },
        .{ .ch = '+', .kd = .separator },
        .{ .ch = '-', .kd = .end },
    };
    for (pairs) |p| {
        // compare the ACTIONS, not their payloads: on a row where the
        // kind is refused both roads must refuse, and reading `.set` off
        // a refusal is how a test stops testing what it says it does
        const a = press(0, .{ .char = p.ch });
        const b = press(0, .{ .kind = p.kd });
        try t.expectEqual(@as(std.meta.Tag(Action), a), @as(std.meta.Tag(Action), b));
        if (a == .set) try t.expectEqual(a.set, b.set);
        if (a == .refuse) try t.expect(seqedit_kind_is_terminal_or_same(p.kd));
    }
    // PHRASE has no letter — the digits are its key — so the picker is
    // the only road to "make this row a phrase" without typing a number
    try t.expectEqual(swmod.SeqEntry{ .pattern = 1 }, press(4, .{ .kind = .pattern }).set);
    try t.expect(press(0, .{ .kind = .pattern }) == .refuse); // already one
}

test "hint: one line per kind, and the ragged-end signpost names the row" {
    var buf: [96]u8 = undefined;
    try t.expect(std.mem.startsWith(u8, hint(&SEQ, 1, CTX, 120, &buf), "TRANSPOSE"));
    try t.expect(std.mem.startsWith(u8, hint(&SEQ, 6, CTX, 80, &buf), "JUMP"));
    const past = hint(&SEQ, 20, CTX, 80, &buf);
    try t.expect(std.mem.indexOf(u8, past, "006") != null);
    // the pattern line fits its window beside the frame, at every width, and
    // names the keys that make more of the row and of the phrase
    for ([_]usize{ 80, 99, 100, 131, 132, 150 }) |w| {
        const h = hint(&SEQ, 0, CTX, w, &buf);
        try t.expect(h.len <= w - 4);
        for ([_][]const u8{ "n repeat, ALT+INS ", "^D ROW as new, ALT+D phrase" }) |k|
            try t.expect(std.mem.indexOf(u8, h, k) != null);
    }
}
