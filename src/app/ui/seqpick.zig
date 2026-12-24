//! THE SEQUENCE KIND PICKER (s72) — m64's *"Maybe we make press ENTER a
//! pickup for JMP, END, TRANSPOSE …?"* One popup over the SWM song
//! matrix, in the `opspick`/`fxpick` mold: the list is DATA, the state
//! is a cursor, and everything here is movy-free so it tests from the
//! player root.
//!
//! **WHY IT EXISTS.** A SWM orderlist cell is not a pattern number the
//! way IT's is — it can be a phrase, a transpose, a volume, a tempo, a
//! jump, a subtune jump, a rule or the END, and the only road to six of
//! those was a letter you had to know already. On an EMPTY cell (past a
//! shorter track's end) the hint named two of them and nothing placed
//! anything, which is exactly where m64 went looking for a JUMP.
//!
//! **THE SCOPE RULE.** The list is what this row may BECOME, and the
//! terminator law (`seqedit.isTerminal`) narrows it: on the row that
//! ends a track — every SID-Wizard column ends in an END or a JUMP —
//! only the other terminators are offered, because *"the End can via
//! ENTER only be changed to a JMP"* (m64). Everything else you place
//! there goes ABOVE it, which is the letter keys' own rule and is where
//! the picker sends it too.
//!
//! Every row prints the key that does the same thing: the picker is the
//! discovery road and the letters are the fast road, so it has to teach
//! them rather than replace them.

const std = @import("std");
const seqedit = @import("seqedit.zig");

pub const Kind = seqedit.Kind;

pub const Entry = struct {
    kind: Kind,
    name: []const u8,
    /// The key that does the same thing, printed on the row. Phrases
    /// have no letter — the DIGITS are their key, and that is what the
    /// row says.
    key: []const u8,
    desc: []const u8,
    /// The same kind as a row of `^P`'s list (XXXIV.2b), which has a page of
    /// other rows beside it and so a shorter name and sentence. null = not
    /// there: a phrase is typed.
    ops: ?Ops = null,
};

pub const Ops = struct {
    name: []const u8,
    desc: []const u8,
    /// ... and on the row that ENDS a track, where it lands above that row.
    /// A kind that ends a track replaces the end and has no such sentence.
    above: []const u8 = "",
};

/// THE ONE TABLE of what an orderlist row may be: ENTER's own list below,
/// and the kinds in `^P`'s (`opspick.PLACE_ROWS`).
pub const ENTRIES = [_]Entry{
    .{ .kind = .pattern, .name = "PHRASE", .key = "0-F", .desc = "a phrase plays here, then the list moves on" },
    .{ .kind = .transpose, .name = "TRANSPOSE", .key = "t", .desc = "semitones, from the next phrase on ('t' again flips the sign)", .ops = .{
        .name = "TRANSPOSE",
        .desc = "semitones, from the next phrase on (again: other sign)",
        .above = "above the end: semitones, from the next phrase on",
    } },
    .{ .kind = .volume, .name = "MAIN VOLUME", .key = "v", .desc = "this chip's level 0-15, from the next row on", .ops = .{
        .name = "MAIN VOLUME",
        .desc = "this chip's level 0-15, from the next row on",
        .above = "above the end: this chip's level 0-15, from there on",
    } },
    .{ .kind = .tempo, .name = "TRACK TEMPO", .key = "s", .desc = "frames per row for THIS track, from the next row on", .ops = .{
        .name = "TRACK TEMPO",
        .desc = "frames per row for this track, from the next row on",
        .above = "above the end: this track's frames per row, from there",
    } },
    .{ .kind = .separator, .name = "SEPARATOR RULE", .key = "+", .desc = "a line across the matrix - it does nothing to the sound", .ops = .{
        .name = "SEPARATOR",
        .desc = "a line across the matrix, no sound",
        .above = "above the end: a line across the matrix, no sound",
    } },
    .{ .kind = .jump, .name = "JUMP", .key = "j", .desc = "the track loops back to a row - one of the two ways to end one", .ops = .{
        .name = "JUMP",
        .desc = "the track loops back to a row",
    } },
    .{ .kind = .subtune, .name = "SUBTUNE JUMP", .key = "u", .desc = "hand the track over to another subtune", .ops = .{
        .name = "SUBTUNE JUMP",
        .desc = "the track goes on in another subtune",
    } },
    .{ .kind = .end, .name = "END", .key = "-", .desc = "the track halts here and the others play on", .ops = .{
        .name = "END",
        .desc = "the track stops here, the others play on",
    } },
};

/// What may be placed on THIS row — and the two halves do not overlap.
/// `.terminal` is the row that ENDS the track: the three kinds that can
/// end one, and nothing else. `.body` is every other row: everything
/// that is NOT a terminator, because SID-Wizard allows an `$FE`/`$FF`
/// in exactly one place (s73) and a picker row that refuses teaches
/// nothing.
pub const Scope = enum { body, terminal };

pub fn inScope(e: Entry, scope: Scope) bool {
    const terminal = seqedit.kindIsTerminal(e.kind);
    return switch (scope) {
        .body => !terminal,
        .terminal => terminal,
    };
}

/// Case-insensitive substring on the NAME — what people type at a
/// filter box; an empty filter matches everything.
pub fn matches(e: Entry, filter: []const u8, scope: Scope) bool {
    if (!inScope(e, scope)) return false;
    if (filter.len == 0) return true;
    if (filter.len > e.name.len) return false;
    var i: usize = 0;
    while (i + filter.len <= e.name.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(e.name[i .. i + filter.len], filter)) return true;
    }
    return false;
}

pub fn count(filter: []const u8, scope: Scope) usize {
    var n: usize = 0;
    for (ENTRIES) |e| {
        if (matches(e, filter, scope)) n += 1;
    }
    return n;
}

/// The `i`th entry that survives the filter — the ONE place the list and
/// the cursor agree on what "row 3" means.
pub fn nth(filter: []const u8, scope: Scope, i: usize) ?Entry {
    var n: usize = 0;
    for (ENTRIES) |e| {
        if (!matches(e, filter, scope)) continue;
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
    scope: Scope = .body,
    /// Which row the pick will land on, and whether the cursor was past
    /// the track's end when it opened — the title says both, because a
    /// popup that edits a row you are not standing on owes you that.
    row: usize = 0,
    past: bool = false,

    pub fn filter(self: *const State) []const u8 {
        return self.filter_buf[0..self.filter_len];
    }

    pub fn selected(self: *const State) ?Entry {
        return nth(self.filter(), self.scope, self.sel);
    }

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
        const n = count(self.filter(), self.scope);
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

test "s72: every kind has exactly one row, a key and a description" {
    inline for (@typeInfo(Kind).@"enum".fields) |f| {
        const kd: Kind = @enumFromInt(f.value);
        var seen: usize = 0;
        for (ENTRIES) |e| {
            if (e.kind == kd) seen += 1;
        }
        try t.expectEqual(@as(usize, 1), seen);
    }
    for (ENTRIES) |e| {
        try t.expect(e.name.len > 0);
        try t.expect(e.key.len > 0);
        // the UI-explains-itself rule as a test: a row that teaches
        // nothing is the one thing a picker must not contain
        try t.expect(e.desc.len > 8);
    }
}

test "s72: the terminator row offers the terminators and nothing else" {
    // the END row: END, JUMP, SUBTUNE JUMP — the three that can end a
    // track, and the reason the law holds by construction
    try t.expectEqual(@as(usize, 3), count("", .terminal));
    var i: usize = 0;
    while (nth("", .terminal, i)) |e| : (i += 1)
        try t.expect(seqedit.kindIsTerminal(e.kind));
    // ... and the BODY is the other five: the two halves partition the
    // list, so every row a scope offers is a row that will land
    try t.expectEqual(ENTRIES.len - 3, count("", .body));
    var j: usize = 0;
    while (nth("", .body, j)) |e| : (j += 1)
        try t.expect(!seqedit.kindIsTerminal(e.kind));

    // a filter narrows inside the scope, never past it
    try t.expectEqual(@as(usize, 2), count("jump", .terminal)); // JUMP, SUBTUNE JUMP
    try t.expectEqual(@as(usize, 0), count("phrase", .terminal));
    try t.expectEqual(@as(usize, 0), count("jump", .body));
    try t.expectEqual(@as(usize, 1), count("phrase", .body));
}

test "s72: the cursor stays inside the list the scope leaves" {
    var st = State{ .scope = .terminal };
    st.move(8, 99);
    try t.expectEqual(Kind.end, st.selected().?.kind); // the last of the three
    st.move(8, -99);
    try t.expectEqual(Kind.jump, st.selected().?.kind);

    // typing narrows and puts the cursor on the first survivor
    st.scope = .body;
    st.sel = 4;
    st.type_('T');
    st.type_('e');
    try t.expectEqualStrings("Te", st.filter());
    try t.expectEqual(@as(usize, 1), count(st.filter(), .body)); // TRACK TEMPO
    try t.expectEqual(Kind.tempo, st.selected().?.kind);
    st.backspace();
    st.backspace();
    try t.expectEqual(ENTRIES.len - 3, count(st.filter(), .body));

    // a filter nothing matches leaves no selection, which is the
    // correct answer rather than a wrong one
    var none = State{};
    for ("zzz") |ch| none.type_(ch);
    try t.expectEqual(@as(?Entry, null), none.selected());
}
