//! THE SCREEN LIST (m64, session 20) — where the app's screens live and
//! how you walk between them. A pure movy-free reducer in the form-kit
//! mold, so the navigation model is unit-tested away from any drawing.
//!
//! The old shape was an LSDJ 3x3 map with Ctrl+arrows moving a cursor in
//! two dimensions. m64 straightened it: the screens are ONE VERTICAL
//! COLUMN, and the two you actually work in share a rung.
//!
//!     PROJECT
//!     SONG
//!     PATTERN │ INSTRUMENTS     <- TAB flips inside this rung
//!     VOLUME/FX
//!     VISUALS
//!
//! Three rules, and everything else follows:
//!
//!   1. Ctrl+Up/Down walk the RUNGS and nothing else. No wrap, so the
//!      ends are somewhere you can feel without looking.
//!   2. The work rung is STICKY: leaving it and coming back returns to
//!      the half you were last in, so ^DOWN from SONG lands where you
//!      were working rather than where a table says.
//!   3. TAB means "the notes", SHIFT+TAB means "the sounds" — and
//!      standing on either one, both FLIP, because the other face is
//!      the only place a toggle can go.
//!
//! Why the pair is a rung and not a sixth stop: the notes and the sounds
//! are one activity with two faces. Walking the list is for going
//! somewhere ELSE.

const std = @import("std");

pub const Page = enum { project, song, pattern, instruments, volfx, visualizer };

pub const ROWS = [_][2]Page{
    .{ .project, .project },
    .{ .song, .song },
    .{ .pattern, .instruments }, // THE WORK RUNG
    .{ .volfx, .volfx },
    .{ .visualizer, .visualizer },
};

/// The rung holding both working screens (TAB's home).
pub const WORK_ROW: usize = 2;

/// Where a page sits: `.{ half, rung }`. A single-screen rung answers
/// with half 0, but moving THROUGH it never touches the sticky half —
/// see Cursor.move, which only ever changes the rung.
pub fn cellOf(p: Page) [2]usize {
    return switch (p) {
        .project => .{ 0, 0 },
        .song => .{ 0, 1 },
        .pattern => .{ 0, WORK_ROW },
        .instruments => .{ 1, WORK_ROW },
        .volfx => .{ 0, 3 },
        .visualizer => .{ 0, 4 },
    };
}

pub fn title(p: Page) []const u8 {
    return switch (p) {
        .project => "PROJECT",
        .song => "SONG",
        .pattern => "PATTERN",
        .instruments => "INSTRUMENTS",
        .volfx => "VOLUME/FX",
        .visualizer => "VISUALIZER",
    };
}

/// The cursor over the list. `half` is the work rung's memory and
/// survives every vertical move — that is rule 2, in one field.
pub const Cursor = struct {
    half: usize = 0,
    row: usize = WORK_ROW, // home = PATTERN

    pub fn page(self: Cursor) Page {
        return ROWS[@min(self.row, ROWS.len - 1)][@min(self.half, 1)];
    }

    pub fn setPage(self: *Cursor, p: Page) void {
        const cell = cellOf(p);
        self.half = cell[0];
        self.row = cell[1];
    }

    /// Walk the rungs; clamps at the ends (the list does not wrap).
    pub fn move(self: *Cursor, dy: i8) Page {
        const ny = @as(i32, @intCast(self.row)) + dy;
        if (ny >= 0 and ny < ROWS.len) self.row = @intCast(ny);
        return self.page();
    }

    /// TAB (`want` = .pattern) and SHIFT+TAB (`want` = .instruments):
    /// go there, or flip to the other face when already standing on it.
    pub fn toggleWork(self: *Cursor, want: Page) void {
        const here = self.page();
        self.setPage(if (here != want)
            want
        else if (want == .pattern)
            .instruments
        else
            .pattern);
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

test "screen list: vertical only, and it does not wrap" {
    var c = Cursor{};
    try t.expectEqual(Page.pattern, c.page()); // home
    try t.expectEqual(Page.song, c.move(-1));
    try t.expectEqual(Page.project, c.move(-1));
    try t.expectEqual(Page.project, c.move(-1)); // the top is the top
    try t.expectEqual(Page.song, c.move(1));
    try t.expectEqual(Page.pattern, c.move(1));
    try t.expectEqual(Page.volfx, c.move(1));
    try t.expectEqual(Page.visualizer, c.move(1));
    try t.expectEqual(Page.visualizer, c.move(1)); // ... and the bottom
}

// Rule 2. The whole point of the shared rung: ^DOWN from SONG lands on
// the screen you were last WORKING in, not on whichever one a table
// names first.
test "screen list: the work rung is sticky in both halves" {
    var c = Cursor{};
    c.setPage(.instruments);
    _ = c.move(-1); // SONG
    try t.expectEqual(Page.song, c.page());
    _ = c.move(1);
    try t.expectEqual(Page.instruments, c.page()); // came back to the sounds
    _ = c.move(1); // VOLUME/FX
    _ = c.move(-1);
    try t.expectEqual(Page.instruments, c.page()); // ... from below too

    c.setPage(.pattern);
    _ = c.move(-2);
    _ = c.move(2);
    try t.expectEqual(Page.pattern, c.page()); // and the notes stay the notes
}

// Rule 3. Each key is named by where it takes you from somewhere else;
// standing inside the rung, both are the flip.
test "screen list: TAB is the notes, SHIFT+TAB is the sounds, both flip" {
    var c = Cursor{};
    c.setPage(.visualizer);
    c.toggleWork(.pattern);
    try t.expectEqual(Page.pattern, c.page());
    c.toggleWork(.pattern); // standing on it: flip
    try t.expectEqual(Page.instruments, c.page());
    c.toggleWork(.pattern);
    try t.expectEqual(Page.pattern, c.page());

    c.setPage(.project);
    c.toggleWork(.instruments);
    try t.expectEqual(Page.instruments, c.page());
    c.toggleWork(.instruments); // standing on it: flip
    try t.expectEqual(Page.pattern, c.page());
    c.toggleWork(.instruments);
    try t.expectEqual(Page.instruments, c.page());

    // a toggle also leaves the rung STICKY where it put you
    c.toggleWork(.pattern); // -> instruments' twin, the notes
    _ = c.move(-1);
    _ = c.move(1);
    try t.expectEqual(Page.pattern, c.page());
}

test "screen list: every page has a cell, and the cell answers with it" {
    for (std.enums.values(Page)) |p| {
        var c = Cursor{};
        c.setPage(p);
        try t.expectEqual(p, c.page());
        try t.expect(title(p).len > 0);
    }
    // the work rung is the only one with two faces
    for (ROWS, 0..) |r, i| {
        if (i == WORK_ROW) {
            try t.expect(r[0] != r[1]);
        } else {
            try t.expectEqual(r[0], r[1]);
        }
    }
}
