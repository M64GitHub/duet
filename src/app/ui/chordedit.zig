//! CHORD TABLE EDITOR CORE (IV.4) — the module-level chord table as a
//! pure movy-free reducer in the seqedit mold: the cursor lives with
//! the caller (`hud.State.chord_ed`), the packed-table surgery comes
//! back as a VALUE (the whole table — the `.seq_all` argument: every
//! structural edit moves the bases, and at ≤ 255 bytes the table IS
//! small), and main.zig applies it through `SwModule.setChords`,
//! records it in the `.swm_chords` scope, and the chips hear it live.
//!
//! THE MODEL (m64's session-37 ruling): the chord table lives ON THE
//! INSTRUMENTS SCREEN — the detail zone's CHORD FACE, one chord on
//! screen at a time, **Shift+Left/Right the SELECTOR** for which chord
//! is being edited (the subtune-picker precedent; the one deliberate
//! departure from the house fine-nudge pair, by m64's own ask — the
//! vertical Shift pair still nudges ±1/±12, a semitone and an octave).
//!
//! THE FORMAT (internal_docs/RESEARCH-SIDWIZARD.md, credit Hermit): the packed
//! table is chords back to back, chord n starting after the (n-1)th
//! terminator; an entry is a SIGNED SEMITONE offset from the played
//! note — $00-$5F up, $80-$FF DOWN (two's complement: $FF = -1, $FB =
//! -5 — SW's manual § 4 "Chord-table values", its editor's `=` key
//! negates an entry, and the player ADDS the byte to the note's pitch
//! index with 8-bit wrap; s143); $7E ends the chord returning to the
//! WF-arp table, $7F loops it forever. A chord number past the packed
//! count does not exist in
//! the file — editing it MATERIALIZES the empties between (a bare $7E
//! each), which is exactly what the packed format saves.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const swmod = duet.sid.swmod;

/// Chord numbers are 1-based, $01-$20 — MAX_CHORDS minus slot 0. They
/// READ in hex since s50: a chord number is an ADDRESS (VII.1's rule),
/// the `07xx` FX that selects one has always typed hex, and the
/// instrument header's own CHORD field printed hex while the selector
/// beside it printed decimal — the two disagreed above chord 9.
pub const MAX_CHORD: u8 = swmod.MAX_CHORDS - 1;
/// The highest semitone an entry can carry UP (the arp dialect's cap:
/// FREQTBL has 96 notes, past it the index reads the player's code).
pub const MAX_SEMI: u8 = 0x5F;
/// The lowest, DOWN: $80, the far end of the two's-complement half
/// (SW's manual: `$FF..$80 Rel. pitch-shift downwards`; its editor
/// takes every byte there — "in chordtable, more than $80 is allowed").
pub const MIN_SEMI: i8 = -128;

/// THE SIGNED READING of an entry byte (s143): the player adds the
/// byte to the note's pitch index with 8-bit wrap, so $80-$FF are
/// semitones DOWN — `warissavage.swm`'s chord 01 opens with $FB, which
/// read `+251 st` until then. The marks never reach here.
pub fn semitones(e: u8) i8 {
    return @bitCast(e);
}

/// The byte an entry holds for a signed semitone count (the inverse).
pub fn entryOf(s: i8) u8 {
    return @bitCast(s);
}

/// Whether a byte is a chord ENTRY the editor accepts: the up range to
/// the cap, or any byte of the down half. $60-$7D are legal to SW's
/// manual but read past FREQTBL; $7E/$7F are the marks.
pub fn isEntry(b: u8) bool {
    return b <= MAX_SEMI or b >= 0x80;
}
pub const RETURN: u8 = 0x7E; // back to the WF-arp table
pub const LOOP: u8 = 0x7F; // repeat the chord forever

pub const Editor = struct {
    chord: u8 = 1, // 1-based — the ◀ ▶ selector picks it
    /// 0..n-1 the entries, n THE APPEND SLOT (the SWI tables' own
    /// idiom, m64's ask — type a digit and the chord grows a note),
    /// n+1 the END MARK.
    row: usize = 0,
    /// The cursor stands ON the `CHORD ◀ nn/20 ▶` selector line (the
    /// subtune selector's shape, m64's ask): UP from row 0 climbs
    /// here, LEFT/RIGHT pick the chord, DOWN drops back to the rows.
    on_sel: bool = false,
    scroll: usize = 0,
};

/// The selected chord, decoded out of the packed table.
pub const View = struct {
    entries: []const u8, // semitone bytes (a slice INTO the table)
    term: u8, // RETURN or LOOP ($7E when the chord is virtual)
    exists: bool, // false = editing will materialize it
};

/// How many chords the packed table physically contains (= its
/// terminator count; a malformed unterminated tail still counts).
pub fn count(chords: []const u8) usize {
    var n: usize = 0;
    var open = false;
    for (chords) |b| {
        if (b == RETURN or b == LOOP) {
            n += 1;
            open = false;
        } else open = true;
    }
    return n + @intFromBool(open);
}

pub fn view(chords: []const u8, chord: u8) View {
    var n: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < chords.len) : (i += 1) {
        if (chords[i] == RETURN or chords[i] == LOOP) {
            n += 1;
            if (n == chord) return .{
                .entries = chords[start..i],
                .term = chords[i],
                .exists = true,
            };
            start = i + 1;
        }
    }
    if (start < chords.len and n + 1 == chord) {
        // a malformed unterminated tail: show it, term virtual
        return .{ .entries = chords[start..], .term = RETURN, .exists = true };
    }
    return .{ .entries = &.{}, .term = RETURN, .exists = false };
}

pub const Key = union(enum) {
    char: u8, // hex digits shift-entry; '.' clears
    /// ±1 (SH+LEFT/RIGHT) / ±12 (SH+UP/DOWN) on an entry — and ON
    /// THE END MARK any adjust FLIPS RETURN ↔ LOOP (m64's ask: the
    /// mark nudges like a value, it does not ENTER like a verb).
    /// ON THE APPEND SLOT it BIRTHS the note it would have nudged
    /// (s80's LSDJ rule, third table to take it).
    adjust: i16,
    select: i8, // the ◀ ▶ selector: WHICH chord
    /// ENTER (s143c, m64: *"use enter to open a picker for 7e and 7f"*):
    /// on every row the caller opens THE MARK PICKER. It inserted a row
    /// below until then (`.insert` still inserts above).
    enter,
    /// THE MARK PICKER's commit: RETURN or LOOP. On an entry row the
    /// chord ends THERE (the typed `7F`/`7E` road); on the append slot
    /// or the mark row the notes stay and the mark is set.
    mark: u8,
    /// SH+BKSP / INS (s80): an "empty" note ABOVE the cursor — `+0
    /// semitones`, which is a chord's own neutral (the ROOT), where
    /// the tempo table's empty is a 1 because a 0-frame row is
    /// degenerate. The push-down every other table answers.
    insert,
    delete, // drop the entry row (the append slot and mark stay)
};

pub const Action = union(enum) {
    pass,
    refuse: []const u8,
    /// The whole packed table, rebuilt into the caller's buffer, and
    /// where the cursor lands in the edited chord. `note` is a receipt
    /// for the edits that do more than the cursor shows (s143b: a
    /// typed mark ends the chord and may drop the notes below).
    set: struct { bytes: []const u8, row: usize, note: []const u8 = "" },
    /// The selector moved; no table change.
    selected: u8,
    /// ENTER (s143c): the caller opens THE MARK PICKER — RETURN / LOOP
    /// as a list, the fx-picker widget — and commits it through `.mark`.
    pick_mark,
};

const FULL = "chord table full - 255 bytes is all a SID-Wizard module can hold";

/// The one router. `chords` is the module's packed table (read-only
/// here); `out` receives the rebuilt table when the action is `.set`.
pub fn key(
    chords: []const u8,
    ed: *const Editor,
    k: Key,
    out: *[swmod.CHORDS_CAP]u8,
) Action {
    const v = view(chords, ed.chord);
    const n = v.entries.len;
    const row = @min(ed.row, n + 1); // n = the append slot, n+1 = the mark

    switch (k) {
        .select => |d| {
            const c = std.math.clamp(@as(i16, ed.chord) + d, 1, @as(i16, MAX_CHORD));
            return .{ .selected = @intCast(c) };
        },
        .char => |ch| {
            const nib: ?u8 = std.fmt.charToDigit(ch, 16) catch null;
            if (ch != '.' and nib == null) return .pass;
            var buf: [swmod.CHORDS_CAP]u8 = undefined;
            if (row < n) {
                // shift-entry hex over the entry: $00-$5F up, $80-$FF
                // down — a shift landing outside both ($60-$7D past the
                // table, $7E/$7F the marks) restarts at the digit (the
                // house typeDigit feel, hex-flavoured)
                const old = v.entries[row];
                var nv: u8 = if (ch == '.') 0 else (old << 4) | nib.?;
                if (nv == RETURN or nv == LOOP) {
                    // SW's OWN GESTURE (s143b, m64's ask: "7f should be
                    // possible"): typing the mark ON a row ends the chord
                    // THERE. Typed on the append slot or the mark row,
                    // the `7` births a `07` that the `F`/`E` then turns
                    // into the mark: the chord keeps its notes and takes
                    // the mark.
                    return endHere(chords, ed.chord, v, row, nv, true, out);
                }
                if (ch != '.' and !isEntry(nv)) nv = nib.?;
                const e = editedEntries(v.entries, &buf, .{ .set = .{ row, nv } });
                return rebuilt(chords, ed.chord, e, v.term, row, out);
            }
            // the APPEND SLOT (and, generously, the mark): a digit
            // GROWS the chord a note — the SWI tables' own idiom (and
            // the road to a typed mark: `7` then `F`/`E`, see above)
            if (ch == '.') return .pass;
            if (!isEntry(nib.?)) return .{ .refuse = "a chord entry is 00-5F up or FF-80 down" };
            const e = editedEntries(v.entries, &buf, .{ .append = nib.? });
            return rebuilt(chords, ed.chord, e, v.term, n, out);
        },
        .adjust => |d| {
            if (row == n + 1) {
                // the END MARK nudges like a value (m64): any adjust
                // flips RETURN <-> LOOP
                const flipped: u8 = if (v.term == LOOP) RETURN else LOOP;
                return rebuilt(chords, ed.chord, v.entries, flipped, row, out);
            }
            var buf: [swmod.CHORDS_CAP]u8 = undefined;
            if (row == n) {
                // THE LSDJ BIRTH (m64, s80): a nudge on the append slot
                // makes the note it would have nudged — SH+RIGHT births
                // a `01`, SH+UP an octave, the down pair the root
                const bv: u8 = @intCast(std.math.clamp(d, 0, @as(i16, MAX_SEMI)));
                const born = editedEntries(v.entries, &buf, .{ .append = bv });
                return rebuilt(chords, ed.chord, born, v.term, n, out);
            }
            // the nudge walks the SIGNED value (s143): `+0 st` SH+LEFT
            // is `-1 st` ($FF); the rail is -128..+95 — the format's
            // down half and the table's up cap
            const nv = entryOf(@intCast(std.math.clamp(
                @as(i16, semitones(v.entries[row])) + d,
                @as(i16, MIN_SEMI),
                @as(i16, MAX_SEMI),
            )));
            const e = editedEntries(v.entries, &buf, .{ .set = .{ row, nv } });
            return rebuilt(chords, ed.chord, e, v.term, row, out);
        },
        .enter => return .pick_mark,
        .mark => |m| {
            if (m != RETURN and m != LOOP) return .pass;
            // an entry row: the chord ends THERE (the typed mark's road)
            if (row < n) return endHere(chords, ed.chord, v, row, m, false, out);
            // the append slot or the mark row: the notes stay, the mark is set
            const note: []const u8 = if (m == LOOP)
                "LOOP picked: the chord repeats forever"
            else
                "RETURN picked: the chord ends, the WF-arp table plays on";
            const bytes = rebuild(chords, ed.chord, v.entries, m, out) orelse
                return .{ .refuse = FULL };
            return .{ .set = .{ .bytes = bytes, .row = n + 1, .note = note } };
        },
        .insert => {
            // the push-down: a `+0 st` note ABOVE the cursor. On the
            // append slot (and the mark, which sits past it) there is
            // nothing below to push, so it lands at the end — one
            // expression, because `editedEntries` treats an insert at
            // len as an append.
            const at = @min(row, n);
            var buf: [swmod.CHORDS_CAP]u8 = undefined;
            const e = editedEntries(v.entries, &buf, .{ .insert = .{ at, 0 } });
            return rebuilt(chords, ed.chord, e, v.term, at, out);
        },
        .delete => {
            if (row == n + 1) return .{
                .refuse = "the end mark stays - SH+LEFT/RIGHT flips RETURN / LOOP",
            };
            if (row == n) return .{
                .refuse = "nothing here yet - DEL drops the note rows above",
            };
            var buf: [swmod.CHORDS_CAP]u8 = undefined;
            const e = editedEntries(v.entries, &buf, .{ .del = row });
            return rebuilt(chords, ed.chord, e, v.term, @min(row, e.len), out);
        },
    }
}

/// A mark ON A ROW — typed `7F`/`7E` (s143b) or picked (s143c): the
/// chord ends THERE. This row becomes the mark, the notes below it are
/// no longer this chord's (SW would orphan them into the next chord; we
/// drop them, and the receipt says so — undo brings them back). The
/// cursor lands on the new mark row.
fn endHere(chords: []const u8, num: u8, v: View, row: usize, mark: u8, typed: bool, out: *[swmod.CHORDS_CAP]u8) Action {
    const dropped_below = v.entries.len - row - 1;
    const note: []const u8 = if (mark == LOOP)
        (if (typed)
            (if (dropped_below > 0)
                "7F typed: the chord ends here and LOOPS - the notes below are dropped, ^Z brings them back"
            else
                "7F typed: the chord ends here and LOOPS")
        else
            (if (dropped_below > 0)
                "LOOP picked: the chord ends here - the notes below are dropped, ^Z brings them back"
            else
                "LOOP picked: the chord ends here and repeats"))
    else
        (if (typed)
            (if (dropped_below > 0)
                "7E typed: the chord ends here and RETURNS to the WF-arp table - the notes below are dropped, ^Z brings them back"
            else
                "7E typed: the chord ends here and RETURNS to the WF-arp table")
        else
            (if (dropped_below > 0)
                "RETURN picked: the chord ends here - the notes below are dropped, ^Z brings them back"
            else
                "RETURN picked: the chord ends here, the WF-arp table plays on"));
    const bytes = rebuild(chords, num, v.entries[0..row], mark, out) orelse
        return .{ .refuse = FULL };
    return .{ .set = .{ .bytes = bytes, .row = row + 1, .note = note } };
}

const EntryEdit = union(enum) {
    set: struct { usize, u8 },
    insert: struct { usize, u8 },
    append: u8,
    del: usize,
};

fn editedEntries(src: []const u8, buf: *[swmod.CHORDS_CAP]u8, e: EntryEdit) []const u8 {
    switch (e) {
        .set => |s| {
            @memcpy(buf[0..src.len], src);
            buf[s.@"0"] = s.@"1";
            return buf[0..src.len];
        },
        .insert => |s| {
            const at = s.@"0";
            @memcpy(buf[0..at], src[0..at]);
            buf[at] = s.@"1";
            @memcpy(buf[at + 1 ..][0 .. src.len - at], src[at..]);
            return buf[0 .. src.len + 1];
        },
        .append => |val| {
            @memcpy(buf[0..src.len], src);
            buf[src.len] = val;
            return buf[0 .. src.len + 1];
        },
        .del => |at| {
            @memcpy(buf[0..at], src[0..at]);
            @memcpy(buf[at..][0 .. src.len - at - 1], src[at + 1 ..]);
            return buf[0 .. src.len - 1];
        },
    }
}

/// The packed table with chord `num` replaced by `entries` + `term` —
/// materializing the empties before it when the table is shorter (a
/// bare RETURN each, exactly what the packed format stores). null
/// from the assembler means the 255-byte rail refused.
///
/// Public since s45: THE IMPORT places a foreign chord through exactly
/// this surgery, and one implementation of the packed format's
/// arithmetic is the whole point of having it here.
pub fn rebuild(
    chords: []const u8,
    num: u8,
    entries: []const u8,
    term: u8,
    out: *[swmod.CHORDS_CAP]u8,
) ?[]const u8 {
    var w: usize = 0;
    var n: usize = 0; // chords fully written so far (source side)
    var i: usize = 0;
    var start: usize = 0;
    var replaced = false;
    while (i < chords.len) : (i += 1) {
        if (chords[i] == RETURN or chords[i] == LOOP) {
            n += 1;
            const seg = if (n == num) blk: {
                replaced = true;
                break :blk EntriesTerm{ .e = entries, .t = term };
            } else EntriesTerm{ .e = chords[start..i], .t = chords[i] };
            w = writeSeg(out, w, seg) orelse return null;
            start = i + 1;
        }
    }
    if (start < chords.len) {
        // malformed unterminated tail = one more chord, now terminated
        n += 1;
        const seg = if (n == num) blk: {
            replaced = true;
            break :blk EntriesTerm{ .e = entries, .t = term };
        } else EntriesTerm{ .e = chords[start..], .t = RETURN };
        w = writeSeg(out, w, seg) orelse return null;
    }
    if (!replaced) {
        // materialize the gap, then the edited chord itself
        while (n + 1 < num) : (n += 1) {
            if (w >= out.len) return null;
            out[w] = RETURN;
            w += 1;
        }
        w = writeSeg(out, w, .{ .e = entries, .t = term }) orelse return null;
    }
    return out[0..w];
}

/// The packed table's length with `n` notes in chord `num` — what `rebuild`
/// would write, also where it has no room to.
pub fn sizeWith(chords: []const u8, num: u8, n: usize) usize {
    const have = count(chords);
    const open: usize = @intFromBool(chords.len > 0 and chords[chords.len - 1] != RETURN and chords[chords.len - 1] != LOOP);
    const v = view(chords, num);
    if (v.exists) return chords.len + open - v.entries.len + n;
    return chords.len + open + (num - have - 1) + n + 1;
}

const EntriesTerm = struct { e: []const u8, t: u8 };

fn writeSeg(out: *[swmod.CHORDS_CAP]u8, w: usize, seg: EntriesTerm) ?usize {
    if (w + seg.e.len + 1 > out.len) return null;
    @memcpy(out[w..][0..seg.e.len], seg.e);
    out[w + seg.e.len] = seg.t;
    return w + seg.e.len + 1;
}

fn rebuilt(
    chords: []const u8,
    num: u8,
    entries: []const u8,
    term: u8,
    row: usize,
    out: *[swmod.CHORDS_CAP]u8,
) Action {
    const bytes = rebuild(chords, num, entries, term, out) orelse
        return .{ .refuse = FULL };
    return .{ .set = .{ .bytes = bytes, .row = row } };
}

/// One row's text for the pane and the dumps: `IDX  HEX  +DDst`, the
/// APPEND SLOT as dots (the SWI tables' idiom), the end mark as its
/// word. The two-layer convention — this line IS the ptydrive face.
pub fn rowText(v: View, row: usize, buf: []u8) []const u8 {
    if (row < v.entries.len) {
        const e = v.entries[row];
        // the INDEX is an address (hex, VII.1 — and the SWI tables one
        // column over have been hex since M13); `+DD st` / `-DD st` is
        // a SIGNED COUNT of semitones (the byte's two's-complement
        // reading, s143), which is the other half of the same rule
        const s = semitones(e);
        return std.fmt.bufPrint(buf, "{X:0>2}  {X:0>2}  {c}{d} st", .{
            row, e, @as(u8, if (s < 0) '-' else '+'), @abs(s),
        }) catch "?";
    }
    if (row == v.entries.len) // ASCII dots: putStr is byte-wise
        return std.fmt.bufPrint(buf, "{X:0>2}  ..", .{row}) catch "?";
    return if (v.term == LOOP) "  LOOP  repeat forever" else "  RET   back to WF-arp";
}

/// The hint line (the UI-explains-itself rule): what the keys do HERE.
/// `avail` is the width the caller can show (s143b): the long form
/// where it fits, the compact one where it does not — the caller
/// still truncates, so the compact form leads with the value law.
pub fn hint(v: View, row: usize, on_sel: bool, avail: usize, buf: []u8) []const u8 {
    _ = buf;
    if (on_sel)
        return "CHORD SELECTOR: LEFT/RIGHT pick which chord (01-20) - DOWN edits its rows";
    if (row == v.entries.len)
        return fit(avail, "type a semitone 00-5F up, FF-80 down, or SH+arrows to set a value - ENTER picks the end mark (7F loop, 7E return)", "type 00-5F up, FF-80 down - ENTER picks the mark (7F loop, 7E return) - SH+arrows to set a value");
    if (row > v.entries.len)
        return fit(avail, "END MARK: ENTER picks RETURN (back to WF-arp) / LOOP (repeat forever) - SH+LEFT/RIGHT flips it - or type 7E / 7F", "END MARK: ENTER picks RETURN / LOOP - SH+LEFT/RIGHT flips - or type 7E / 7F");
    return fit(avail, "semitones 00-5F up, FF-80 down, 7F or 7E ends the chord here - ENTER picks the mark - SH+BKSP above - DEL drops - SH arrows nudge", "00-5F up, FF-80 down, 7F/7E ends - ENTER picks - SH+BKSP above - DEL drops - SH arrows nudge");
}

fn fit(avail: usize, long: []const u8, compact: []const u8) []const u8 {
    return if (long.len <= avail) long else compact;
}

// ------------------------------------------------------------------ tests

const t = std.testing;

// chord 1 = [0C 10] RET · chord 2 = [] LOOP · chord 3 = [30] RET
const TABLE = [_]u8{ 0x0C, 0x10, RETURN, LOOP, 0x30, RETURN };

test "sizeWith is the length rebuild writes, and the one it has no room for" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    const notes: [250]u8 = @splat(3);
    for ([_][]const u8{ &TABLE, &.{}, &.{ 0x0C, 0x10 }, &.{ 0x0C, RETURN, 0x10 } }) |table| for (1..MAX_CHORD + 1) |c| {
        for ([_]usize{ 0, 1, 7 }) |n|
            try t.expectEqual(rebuild(table, @intCast(c), notes[0..n], LOOP, &out).?.len, sizeWith(table, @intCast(c), n));
    };
    // chord 3 with one note is 6 bytes: 250 notes make it 255, the last size
    try t.expectEqual(@as(usize, 255), rebuild(&TABLE, 3, &notes, LOOP, &out).?.len);
    try t.expectEqual(@as(?[]const u8, null), rebuild(&TABLE, 4, &notes, LOOP, &out));
    try t.expectEqual(@as(usize, 257), sizeWith(&TABLE, 4, 250));
}

test "view/count decode the packed table" {
    try t.expectEqual(@as(usize, 3), count(&TABLE));
    const c1 = view(&TABLE, 1);
    try t.expectEqualSlices(u8, &[_]u8{ 0x0C, 0x10 }, c1.entries);
    try t.expectEqual(RETURN, c1.term);
    const c2 = view(&TABLE, 2);
    try t.expectEqual(@as(usize, 0), c2.entries.len);
    try t.expectEqual(LOOP, c2.term);
    const c4 = view(&TABLE, 4);
    try t.expect(!c4.exists);
    // empty table: nothing exists, everything is virtual
    try t.expectEqual(@as(usize, 0), count(&.{}));
    try t.expect(!view(&.{}, 1).exists);
}

test "digits shift-entry: the up cap, the down half, the marks restart; '.' clears" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    const ed = Editor{ .chord = 1, .row = 0 };
    // 0C then 'c' -> CC: the DOWN half (-52 st) is an entry (s143)
    const a = key(&TABLE, &ed, .{ .char = 'c' }, &out).set;
    try t.expectEqual(@as(u8, 0xCC), a.bytes[0]);
    try t.expectEqual(@as(i8, -52), semitones(a.bytes[0]));
    // 06 then '7' -> 67: past the table -> restart at 07
    const six = [_]u8{ 0x06, RETURN };
    const b = key(&six, &ed, .{ .char = '7' }, &out).set;
    try t.expectEqual(@as(u8, 0x07), b.bytes[0]);
    // 07 then 'e' / 'f' is the MARK — the chord ends here (s143b, its
    // own test below)
    // 08 then '0' -> 80: the far end of the down half, -128 st
    const eight = [_]u8{ 0x08, RETURN };
    try t.expectEqual(@as(u8, 0x80), key(&eight, &ed, .{ .char = '0' }, &out).set.bytes[0]);
    // 0F then 'b' -> FB: warissavage's own -5 st
    const fifteen = [_]u8{ 0x0F, RETURN };
    try t.expectEqual(@as(u8, 0xFB), key(&fifteen, &ed, .{ .char = 'b' }, &out).set.bytes[0]);
    const z = key(&TABLE, &ed, .{ .char = '.' }, &out).set;
    try t.expectEqual(@as(u8, 0x00), z.bytes[0]);
    // the rest of the table rides along untouched
    try t.expectEqualSlices(u8, TABLE[1..], z.bytes[1..]);
}

test "typing 7F / 7E ends the chord THERE (s143b, SW's own gesture)" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    // chord 1 = [0C 10] RET. On the append slot (row 2): '7' births a
    // 07, 'f' on it makes the mark — the chord keeps its two notes,
    // LOOPS, the cursor lands on the mark row, nothing was dropped
    const a = key(&TABLE, &Editor{ .chord = 1, .row = 2 }, .{ .char = '7' }, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x0C, 0x10, 0x07, RETURN }, a.bytes[0..4]);
    var after7: [swmod.CHORDS_CAP]u8 = undefined;
    @memcpy(after7[0..a.bytes.len], a.bytes);
    const b = key(after7[0..a.bytes.len], &Editor{ .chord = 1, .row = 2 }, .{ .char = 'f' }, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x0C, 0x10, LOOP, LOOP, 0x30, RETURN }, b.bytes);
    try t.expectEqual(@as(usize, 3), b.row);
    try t.expectEqualStrings("7F typed: the chord ends here and LOOPS", b.note);
    // 7E on the FIRST row of a three-note chord: the notes below are
    // dropped, the receipt says so, the term is RETURN
    const three = [_]u8{ 0x07, 0x04, 0x0C, LOOP };
    const c = key(&three, &Editor{ .chord = 1, .row = 0 }, .{ .char = 'e' }, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{RETURN}, c.bytes);
    try t.expectEqual(@as(usize, 1), c.row);
    try t.expect(std.mem.indexOf(u8, c.note, "notes below are dropped") != null);
    try t.expect(std.mem.startsWith(u8, c.note, "7E typed"));
    // a lone 'f' on a +7 st LAST row is the same gesture: [07] -> LOOP
    const seven = [_]u8{ 0x07, RETURN };
    const d = key(&seven, &Editor{ .chord = 1, .row = 0 }, .{ .char = 'f' }, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{LOOP}, d.bytes);
    // an ordinary set carries no note
    try t.expectEqual(@as(usize, 0), key(&TABLE, &Editor{ .chord = 1, .row = 0 }, .{ .char = '3' }, &out).set.note.len);
}

test "the nudge walks the SIGNED value through zero, railed -128..+95 (s143)" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    const ed = Editor{ .chord = 1, .row = 0 };
    // +0 st SH+LEFT -> -1 st = $FF
    const root = [_]u8{ 0x00, RETURN };
    try t.expectEqual(@as(u8, 0xFF), key(&root, &ed, .{ .adjust = -1 }, &out).set.bytes[0]);
    // +2 st SH+DOWN (an octave) -> -10 st = $F6
    const two = [_]u8{ 0x02, RETURN };
    try t.expectEqual(@as(u8, 0xF6), key(&two, &ed, .{ .adjust = -12 }, &out).set.bytes[0]);
    // -5 st SH+UP -> +7 st; -5 st SH+RIGHT -> -4 st = $FC
    const fb = [_]u8{ 0xFB, RETURN };
    try t.expectEqual(@as(u8, 0x07), key(&fb, &ed, .{ .adjust = 12 }, &out).set.bytes[0]);
    try t.expectEqual(@as(u8, 0xFC), key(&fb, &ed, .{ .adjust = 1 }, &out).set.bytes[0]);
    // the rails: -128 st stays, +95 st stays
    const low = [_]u8{ 0x80, RETURN };
    try t.expectEqual(@as(u8, 0x80), key(&low, &ed, .{ .adjust = -12 }, &out).set.bytes[0]);
    const high = [_]u8{ MAX_SEMI, RETURN };
    try t.expectEqual(MAX_SEMI, key(&high, &ed, .{ .adjust = 1 }, &out).set.bytes[0]);
    // semitones/entryOf are inverses over the whole entry range
    var b: u16 = 0;
    while (b < 256) : (b += 1) {
        const e: u8 = @intCast(b);
        try t.expectEqual(e, entryOf(semitones(e)));
    }
    try t.expect(!isEntry(RETURN) and !isEntry(LOOP) and !isEntry(0x60) and isEntry(0x80) and isEntry(0xFF));
}

test "the selector clamps at 1..32 and edits nothing" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    var ed = Editor{ .chord = 1 };
    try t.expectEqual(@as(u8, 2), key(&TABLE, &ed, .{ .select = 1 }, &out).selected);
    try t.expectEqual(@as(u8, 1), key(&TABLE, &ed, .{ .select = -5 }, &out).selected);
    ed.chord = MAX_CHORD;
    try t.expectEqual(MAX_CHORD, key(&TABLE, &ed, .{ .select = 1 }, &out).selected);
}

test "ENTER opens THE MARK PICKER on every row (s143c); the APPEND SLOT takes digits" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    for ([_]usize{ 0, 1, 2, 3 }) |row|
        try t.expect(key(&TABLE, &Editor{ .chord = 1, .row = row }, .enter, &out) == .pick_mark);
    // chord 1 has 2 entries: row 2 = the append slot — a digit grows
    // a note there (the SWI tables' idiom), the cursor lands ON it
    const b = key(&TABLE, &Editor{ .chord = 1, .row = 2 }, .{ .char = '7' }, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x0C, 0x10, 0x07, RETURN }, b.bytes[0..4]);
    try t.expectEqual(@as(usize, 2), b.row);
}

test "THE MARK PICKER's commit: the notes stay on the append slot and the mark row, an entry row ends there (s143c)" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    // chord 1 = [0C 10] RET: LOOP picked on the append slot keeps both
    // notes, the cursor lands on the mark row, the receipt says so
    const a = key(&TABLE, &Editor{ .chord = 1, .row = 2 }, .{ .mark = LOOP }, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x0C, 0x10, LOOP, LOOP, 0x30, RETURN }, a.bytes);
    try t.expectEqual(@as(usize, 3), a.row);
    try t.expectEqualStrings("LOOP picked: the chord repeats forever", a.note);
    // ... and on the mark row of chord 2 (empty, LOOP): RETURN
    const b = key(&TABLE, &Editor{ .chord = 2, .row = 1 }, .{ .mark = RETURN }, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x0C, 0x10, RETURN, RETURN, 0x30, RETURN }, b.bytes);
    try t.expect(std.mem.startsWith(u8, b.note, "RETURN picked"));
    // on an entry row the chord ends THERE — the typed mark's road, the
    // pick's own words
    const c = key(&TABLE, &Editor{ .chord = 1, .row = 0 }, .{ .mark = RETURN }, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ RETURN, LOOP, 0x30, RETURN }, c.bytes);
    try t.expectEqual(@as(usize, 1), c.row);
    try t.expect(std.mem.indexOf(u8, c.note, "notes below are dropped") != null);
    try t.expect(std.mem.startsWith(u8, c.note, "RETURN picked"));
    // a byte that is not a mark is not a pick
    try t.expect(key(&TABLE, &Editor{ .chord = 1, .row = 0 }, .{ .mark = 0x05 }, &out) == .pass);
}

test "the END MARK nudges: any adjust flips RETURN <-> LOOP" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    // chord 1: entries at 0-1, append 2, END MARK at 3
    const a = key(&TABLE, &Editor{ .chord = 1, .row = 3 }, .{ .adjust = 1 }, &out).set;
    try t.expectEqual(LOOP, a.bytes[2]);
    // chord 2 is empty: append 0, mark at 1 — LOOP flips back to RET
    const b = key(&TABLE, &Editor{ .chord = 2, .row = 1 }, .{ .adjust = -1 }, &out).set;
    try t.expectEqual(RETURN, b.bytes[3]);
}

test "the LSDJ birth: a nudge on the append slot makes the note (m64)" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    // chord 1 = [0C 10], append slot at row 2: SH+RIGHT births a 01
    const a = key(&TABLE, &Editor{ .chord = 1, .row = 2 }, .{ .adjust = 1 }, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x0C, 0x10, 0x01, RETURN }, a.bytes[0..4]);
    try t.expectEqual(@as(usize, 2), a.row); // the cursor lands ON it
    // SH+UP births an octave; the down pair clamps to the root
    const b = key(&TABLE, &Editor{ .chord = 2, .row = 0 }, .{ .adjust = 12 }, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x0C, 0x10, RETURN, 0x0C, LOOP }, b.bytes[0..5]);
    const c = key(&TABLE, &Editor{ .chord = 2, .row = 0 }, .{ .adjust = -1 }, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x0C, 0x10, RETURN, 0x00, LOOP }, c.bytes[0..5]);
}

test "SH+BKSP inserts a +0 st note ABOVE the cursor (m64)" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    // chord 1 row 1 (the $10): it slides down, the root takes its place
    const a = key(&TABLE, &Editor{ .chord = 1, .row = 1 }, .insert, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x0C, 0x00, 0x10, RETURN }, a.bytes[0..4]);
    try t.expectEqual(@as(usize, 1), a.row);
    // on the append slot AND on the end mark it lands at the end —
    // there is nothing below either of them to push down
    const b = key(&TABLE, &Editor{ .chord = 1, .row = 2 }, .insert, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x0C, 0x10, 0x00, RETURN }, b.bytes[0..4]);
    const c = key(&TABLE, &Editor{ .chord = 1, .row = 3 }, .insert, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x0C, 0x10, 0x00, RETURN }, c.bytes[0..4]);
    // ... and on a chord past the packed count it MATERIALIZES it
    const d = key(&TABLE, &Editor{ .chord = 5, .row = 0 }, .insert, &out).set;
    try t.expectEqualSlices(u8, &(TABLE ++ [_]u8{ RETURN, 0x00, RETURN }), d.bytes);
}

test "delete drops the entry, never the append slot or the end mark" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    const a = key(&TABLE, &Editor{ .chord = 1, .row = 1 }, .delete, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x0C, RETURN, LOOP, 0x30, RETURN }, a.bytes);
    try t.expect(key(&TABLE, &Editor{ .chord = 1, .row = 2 }, .delete, &out) == .refuse);
    try t.expect(key(&TABLE, &Editor{ .chord = 1, .row = 3 }, .delete, &out) == .refuse);
}

test "editing a chord past the count materializes the empties" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    // type '4' onto virtual chord 5 of a 3-chord table: chord 4
    // materializes as a bare RETURN, then [04] RET
    const a = key(&TABLE, &Editor{ .chord = 5, .row = 0 }, .{ .char = '4' }, &out).set;
    try t.expectEqualSlices(u8, &(TABLE ++ [_]u8{ RETURN, 0x04, RETURN }), a.bytes);
    // ... and from a completely EMPTY table, the append slot IS row 0:
    // chord 1 births from the first digit, no end-mark detour (m64)
    const b = key(&.{}, &Editor{ .chord = 1, .row = 0 }, .{ .char = '7' }, &out).set;
    try t.expectEqualSlices(u8, &[_]u8{ 0x07, RETURN }, b.bytes);
    try t.expectEqual(@as(usize, 0), b.row);
}

test "the 255-byte rail refuses with the reason" {
    var big: [swmod.CHORDS_CAP]u8 = @splat(0x01);
    big[big.len - 1] = RETURN;
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    const a = key(&big, &Editor{ .chord = 1, .row = 0 }, .insert, &out);
    try t.expect(a == .refuse);
}

test "rowText and hint: the pane's text layer" {
    var buf: [40]u8 = undefined;
    const v = view(&TABLE, 1);
    // the row INDEX reads hex (s50) — the SWI tables beside it always did
    try t.expectEqualStrings("00  0C  +12 st", rowText(v, 0, &buf));
    // the down half reads SIGNED (s143): warissavage's $FB is -5 st,
    // $80 the far end, and a byte past the cap still tells the truth
    const down = [_]u8{ 0xFB, 0x80, 0x7D, LOOP };
    const dv = view(&down, 1);
    try t.expectEqualStrings("00  FB  -5 st", rowText(dv, 0, &buf));
    try t.expectEqualStrings("01  80  -128 st", rowText(dv, 1, &buf));
    try t.expectEqualStrings("02  7D  +125 st", rowText(dv, 2, &buf));
    try t.expectEqualStrings("02  ..", rowText(v, 2, &buf)); // the append slot
    try t.expect(std.mem.indexOf(u8, rowText(v, 3, &buf), "RET") != null);
    try t.expect(std.mem.indexOf(u8, hint(v, 0, false, 80, &buf), "SH+BKSP above") != null);
    try t.expect(std.mem.indexOf(u8, hint(v, 2, false, 80, &buf), "to set a value") != null);
    try t.expect(std.mem.indexOf(u8, hint(v, 3, false, 80, &buf), "SH+LEFT/RIGHT flips") != null);
    try t.expect(std.mem.indexOf(u8, hint(v, 0, true, 80, &buf), "LEFT/RIGHT pick") != null);
    // s143b: the typed mark is on every hint, in both widths — the long
    // form where it fits (m64's 186 columns), the compact one at 80
    for ([_]usize{ 80, 160 }) |avail| {
        try t.expect(std.mem.indexOf(u8, hint(v, 0, false, avail, &buf), "7F") != null);
        try t.expect(std.mem.indexOf(u8, hint(v, 2, false, avail, &buf), "7F") != null);
        try t.expect(std.mem.indexOf(u8, hint(v, 3, false, avail, &buf), "7E / 7F") != null);
    }
    try t.expect(hint(v, 0, false, 160, &buf).len > hint(v, 0, false, 80, &buf).len);
    try t.expect(hint(v, 0, false, 80, &buf).len <= 93); // 120 columns' room
}
