//! THE SYSTEM CLIPBOARD PICKER (block XXIV, s139) — m64's *"a NEW
//! command picker ... only for clipboard operations"*: ALT+V puts up
//! the block verbs that go through the operating system's clipboard —
//! COPY, CUT, PASTE, MIX PASTE, TRANSLATE PASTE — so two DUETs, or DUET
//! and OpenMPT, can trade blocks. The `opspick` mold: the list is DATA,
//! the state is a cursor, everything here is movy-free and tests from
//! the app root; every row prints its own chord (the picker is the
//! discovery road, the keys are the fast road).
//!
//! THE INTERNAL CLIPBOARD IS NOT TOUCHED. ALT+C/ALT+P keep their own
//! buffer (`Session.clip`); these verbs read and write the SYSTEM's,
//! through the text in `sysclip.zig`. A COPY here leaves what ALT+C
//! copied exactly where it was — the two roads never overlap, which is
//! what m64 asked for.

const std = @import("std");
const kb = @import("keymap.zig");

pub const Op = enum { copy, cut, paste, mix, translate };

pub const Entry = struct {
    op: Op,
    name: []const u8,
    /// The teaching line under the list, in the user's words.
    desc: []const u8,
    /// The chord that runs the same verb, printed on the row.
    act: kb.Action,
};

pub const ENTRIES = [_]Entry{
    .{ .op = .copy, .name = "COPY", .act = .sysclip_copy, .desc = "the block out, as text another DUET or OpenMPT pastes" },
    .{ .op = .cut, .name = "CUT", .act = .sysclip_cut, .desc = "copy it out, then empty the block" },
    .{ .op = .paste, .name = "PASTE", .act = .sysclip_paste, .desc = "the system clipboard at the cursor - the fields it carries" },
    .{ .op = .mix, .name = "MIX PASTE", .act = .sysclip_mix, .desc = "paste into the GAPS only - what is already playing stays" },
    .{ .op = .translate, .name = "TRANSLATE PASTE", .act = .sysclip_translate, .desc = "paste across a seam, the EFFECTS translated - with a report" },
};

pub const State = struct {
    sel: usize = 0,
    /// Did OPENING the picker make the mark? Then cancelling takes it
    /// away again (the ops picker's rule).
    marked: bool = false,

    pub fn selected(self: *const State) Entry {
        return ENTRIES[@min(self.sel, ENTRIES.len - 1)];
    }

    pub fn move(self: *State, delta: isize) void {
        const cur: isize = @intCast(self.sel);
        const last: isize = @intCast(ENTRIES.len - 1);
        self.sel = @intCast(std.math.clamp(cur + delta, 0, last));
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

test "XXIV: every clipboard verb has a row, a teaching line and a key" {
    inline for (@typeInfo(Op).@"enum".fields) |f| {
        const op: Op = @enumFromInt(f.value);
        var seen: usize = 0;
        for (ENTRIES) |e| {
            if (e.op == op) seen += 1;
        }
        try t.expectEqual(@as(usize, 1), seen);
    }
    for (ENTRIES) |e| {
        try t.expect(e.name.len > 0);
        try t.expect(e.desc.len > 8);
        try t.expect(e.desc.len <= 60); // the popup's teaching line is 60 wide
        // ... and the key it prints is bound by default
        const km = kb.default();
        try t.expect(km.label(e.act).len > 0);
    }
}

test "XXIV: the cursor stays inside the list" {
    var st = State{};
    st.move(-5);
    try t.expectEqual(@as(usize, 0), st.sel);
    try t.expectEqual(Op.copy, st.selected().op);
    st.move(99);
    try t.expectEqual(ENTRIES.len - 1, st.sel);
    try t.expectEqual(Op.translate, st.selected().op);
    st.move(-2);
    try t.expectEqual(Op.paste, st.selected().op);
}
