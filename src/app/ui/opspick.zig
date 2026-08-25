//! THE OPS PICKER (XII phase 3) — m64's *"a special menu that can pop
//! up, where we can with a picker execute an operation on the
//! selection"*. One popup, in the `fxpick` mold: the list is DATA, the
//! state is a cursor, and everything here is movy-free so it tests from
//! the player root.
//!
//! TWO RULES CARRY THE WHOLE DESIGN:
//!
//! 1. **It is SCOPE-AWARE, and the title says which scope.** With a
//!    block up it runs on the block; without one, opening the picker
//!    MARKS the side the cursor is on, so the scope is never invisible
//!    — you see exactly what the verb will hit before you pick it. That
//!    halves the list too: there is no "copy channel" beside "copy
//!    block", because the scope is shown rather than spelled.
//! 2. **Every row prints its own key.** The picker is the discovery
//!    road and the keys are the fast road, so the picker has to teach
//!    the keys rather than hide them — a menu whose entries have no
//!    shortcuts trains people to keep using the menu.
//!
//! Ops that need a NUMBER are not here yet (scale volume, humanize):
//! they want the form kit, and the form kit is where m64's LSDJ law
//! still says SHIFT+arrows changes a value.

const std = @import("std");
const kb = @import("keymap.zig");

/// What the picker can run. The ones with a keymap action beside them
/// are the same verb the chord runs — one implementation, two roads.
pub const Op = enum {
    copy,
    cut,
    paste,
    mix,
    translate,
    clear,
    semi_up,
    semi_down,
    oct_up,
    oct_down,
    set_ins,
    interpolate,
    reverse,
    roll_up,
    roll_down,
    bounce,
};

pub const Entry = struct {
    op: Op,
    name: []const u8,
    /// The teaching line under the list — what it does, in the user's
    /// words, and what it needs if it needs anything.
    desc: []const u8,
    /// The chord that runs the same verb, printed on the row. `null` =
    /// this one lives only here (which is a reason to give it a key
    /// later, not a reason to hide it).
    act: ?kb.Action = null,
};

pub const ENTRIES = [_]Entry{
    .{ .op = .copy, .name = "COPY", .act = .block_copy, .desc = "take the block to the clipboard" },
    .{ .op = .cut, .name = "CUT", .act = .block_cut, .desc = "copy it, then empty it" },
    .{ .op = .paste, .name = "PASTE", .act = .block_paste, .desc = "the clipboard at the cursor, on the fields it was cut from" },
    .{ .op = .mix, .name = "MIX PASTE", .act = .block_mix, .desc = "paste into the GAPS only - what is already playing stays" },
    .{ .op = .translate, .name = "TRANSLATE PASTE", .act = .block_translate, .desc = "paste across a seam with the EFFECTS translated - a report says what crossed" },
    .{ .op = .clear, .name = "CLEAR", .desc = "empty every field the block covers (DEL does it too)" },
    .{ .op = .semi_up, .name = "TRANSPOSE +1", .act = .block_semi_up, .desc = "every note up a semitone" },
    .{ .op = .semi_down, .name = "TRANSPOSE -1", .act = .block_semi_down, .desc = "every note down a semitone" },
    .{ .op = .oct_up, .name = "OCTAVE +1", .act = .block_oct_up, .desc = "every note up twelve semitones" },
    .{ .op = .oct_down, .name = "OCTAVE -1", .act = .block_oct_down, .desc = "every note down twelve semitones" },
    .{ .op = .set_ins, .name = "SET INSTRUMENT", .act = .block_set_ins, .desc = "re-voice every note to the selected instrument" },
    .{ .op = .interpolate, .name = "INTERPOLATE", .desc = "ramp each column from its first value to its last - the gap fills itself" },
    .{ .op = .reverse, .name = "REVERSE ROWS", .desc = "last row first, first row last" },
    .{ .op = .roll_up, .name = "ROLL UP", .desc = "rotate the rows up inside the block; the top wraps to the bottom" },
    .{ .op = .roll_down, .name = "ROLL DOWN", .desc = "rotate the rows down; the bottom wraps to the top" },
    .{ .op = .bounce, .name = "BOUNCE TO AUDIO", .act = .export_sample, .desc = "render the block - listen, save a wav, or fill a P## sample" },
    // NO DOUBLE/HALVE LENGTH. They shipped in s68 and came straight
    // back out: our "stretch inside the block's own rows" dropped every
    // second note off the block's end, which is a delete wearing a
    // resize's name. IT spends Alt-F/Alt-G on this and we could not
    // verify what schism actually does with them — and the house rule
    // is that IT semantics come from ITTECH.TXT and the corpus, never
    // from a guess. They come back when there is something to check
    // them against. (m64, s68)
};

/// Does this entry match what has been typed? Case-insensitive
/// substring on the NAME, because that is what people type at a filter
/// box, and an empty filter matches everything.
pub fn matches(e: Entry, filter: []const u8) bool {
    if (filter.len == 0) return true;
    if (filter.len > e.name.len) return false;
    var i: usize = 0;
    while (i + filter.len <= e.name.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(e.name[i .. i + filter.len], filter)) return true;
    }
    return false;
}

pub fn count(filter: []const u8) usize {
    var n: usize = 0;
    for (ENTRIES) |e| {
        if (matches(e, filter)) n += 1;
    }
    return n;
}

/// The `i`th entry that survives the filter — the ONE place the list
/// and the cursor agree on what "row 3" means.
pub fn nth(filter: []const u8, i: usize) ?Entry {
    var n: usize = 0;
    for (ENTRIES) |e| {
        if (!matches(e, filter)) continue;
        if (n == i) return e;
        n += 1;
    }
    return null;
}

pub const State = struct {
    sel: usize = 0,
    scroll: usize = 0,
    filter_buf: [16]u8 = @splat(0),
    filter_len: usize = 0,
    /// Did OPENING the picker make the mark? Then cancelling takes it
    /// away again — a menu that leaves a selection behind after you
    /// backed out of it is a menu that edited your screen.
    marked: bool = false,

    pub fn filter(self: *const State) []const u8 {
        return self.filter_buf[0..self.filter_len];
    }

    pub fn selected(self: *const State) ?Entry {
        return nth(self.filter(), self.sel);
    }

    /// Typing narrows the list, so the cursor has to come back inside
    /// it — landing on the first row, because that is the one the next
    /// letter is most likely aiming at.
    pub fn type_(self: *State, ch: u8) void {
        if (self.filter_len >= self.filter_buf.len) return;
        if (ch < 0x20 or ch >= 0x7f) return;
        self.filter_buf[self.filter_len] = ch;
        self.filter_len += 1;
        self.sel = 0;
        self.scroll = 0;
    }

    pub fn backspace(self: *State) void {
        self.filter_len -|= 1;
        self.sel = 0;
        self.scroll = 0;
    }

    pub fn move(self: *State, vis: usize, delta: isize) void {
        const n = count(self.filter());
        if (n == 0) return;
        const cur: isize = @intCast(self.sel);
        const last: isize = @intCast(n - 1);
        self.sel = @intCast(std.math.clamp(cur + delta, 0, last));
        if (self.sel < self.scroll) self.scroll = self.sel;
        if (vis > 0 and self.sel >= self.scroll + vis) self.scroll = self.sel + 1 - vis;
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

test "XII: every op the picker lists is reachable and described" {
    try t.expect(ENTRIES.len > 0);
    for (ENTRIES) |e| {
        try t.expect(e.name.len > 0);
        // the UI-explains-itself rule, as a test: a row with no
        // description teaches nothing, which is the whole point of
        // having a picker rather than a key
        try t.expect(e.desc.len > 8);
    }
    // ... and every Op has exactly one row (a missing one would be an
    // op with no discovery road at all)
    inline for (@typeInfo(Op).@"enum".fields) |f| {
        const op: Op = @enumFromInt(f.value);
        var seen: usize = 0;
        for (ENTRIES) |e| {
            if (e.op == op) seen += 1;
        }
        try t.expectEqual(@as(usize, 1), seen);
    }
}

test "XII: the filter narrows, and the cursor stays inside the list" {
    var st = State{};
    try t.expectEqual(ENTRIES.len, count(st.filter()));

    // typing narrows and resets the cursor to the top
    st.sel = 5;
    st.type_('r');
    st.type_('o');
    st.type_('l');
    try t.expectEqualStrings("rol", st.filter());
    try t.expectEqual(@as(usize, 2), count(st.filter())); // ROLL UP / ROLL DOWN
    try t.expectEqual(@as(usize, 0), st.sel);
    try t.expectEqual(Op.roll_up, st.selected().?.op);

    // ... and the cursor cannot walk off the narrowed list
    st.move(8, 5);
    try t.expectEqual(Op.roll_down, st.selected().?.op);
    st.move(8, -5);
    try t.expectEqual(Op.roll_up, st.selected().?.op);

    // case does not matter, and the match is a SUBSTRING. Since XII.7
    // there are THREE `tra` rows — TRANSLATE PASTE joined the two
    // TRANSPOSEs — and the list order decides which one is under the
    // cursor, which is the whole reason `nth` exists.
    var up = State{};
    up.type_('T');
    up.type_('r');
    up.type_('A');
    try t.expectEqual(@as(usize, 3), count(up.filter()));
    try t.expectEqual(Op.translate, up.selected().?.op);
    // ... and one more letter still isolates the pair
    up.type_('n');
    up.type_('s');
    up.type_('p');
    try t.expectEqual(@as(usize, 2), count(up.filter()));
    try t.expectEqual(Op.semi_up, up.selected().?.op);

    // backspace widens it again
    for (0..6) |_| up.backspace();
    try t.expectEqual(ENTRIES.len, count(up.filter()));

    // a filter nothing matches leaves the picker with no selection —
    // and no way to run a verb, which is the correct answer
    var none = State{};
    for ("zzz") |ch| none.type_(ch);
    try t.expectEqual(@as(usize, 0), count(none.filter()));
    try t.expectEqual(@as(?Entry, null), none.selected());
}

test "XII: the picker teaches the keys it duplicates" {
    // every op that HAS a chord prints it, and the chord is a real
    // binding in the default layout — a row naming a key that does not
    // exist would be worse than a row naming none
    const km = kb.default();
    var with_keys: usize = 0;
    for (ENTRIES) |e| {
        const a = e.act orelse continue;
        with_keys += 1;
        try t.expect(km.label(a).len > 0);
    }
    try t.expect(with_keys >= 9);
}
