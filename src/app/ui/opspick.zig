//! THE OPS PICKER (XII phase 3; XXXIV.2 gave it the instruments page) —
//! m64's *"a special menu that can pop up, where we can with a picker
//! execute an operation on the selection"*, and then *"1 key to
//! memorize"*: `^P` lists what can be done with the thing UNDER THE
//! CURSOR. One popup, in the `fxpick` mold: the lists are DATA, the state
//! is a cursor and a filter, and everything here is movy-free so it tests
//! from the app's root.
//!
//! ONE BODY, TWO LISTS. `State.on` says where the cursor stood when it
//! opened: null = the pattern grid (the BLOCK's verbs), else which of the
//! six instrument lists (the SLOT's). The draw, the filter, the walk and
//! the keys never ask which. Inside a SID instrument's table, or on a chord,
//! `State.part` says which one (XXXIV.3c): COPY and PASTE are that one's
//! there, with their keys, and the whole instrument's stand under them
//! without one, because the keys would take the table.
//!
//! THREE RULES CARRY THE WHOLE DESIGN:
//!
//! 1. **It is SCOPE-AWARE, and the title says which scope.** With a
//!    block up it runs on the block; without one, opening the picker
//!    MARKS the side the cursor is on, so the scope is never invisible
//!    — you see exactly what the verb will hit before you pick it. On
//!    the instruments page the title is the slot's number and name.
//! 2. **Every row prints its own key.** The picker is the discovery
//!    road and the keys are the fast road, so the picker has to teach
//!    the keys rather than hide them — a menu whose entries have no
//!    shortcuts trains people to keep using the menu.
//! 3. **Nothing for the whole program** (m64: *"No whole program actions
//!    in the CTRL-P menu please"*). Open, save and export keep their own
//!    keys and the PROJECT page.
//!
//! Ops that need a NUMBER are not here yet (scale volume, humanize):
//! they want the form kit, and the form kit is where m64's LSDJ law
//! still says SHIFT+arrows changes a value.

const std = @import("std");
const kb = @import("keymap.zig");
const undo = @import("../undo.zig");
const Part = @import("tabclip.zig").Part;

/// Which instrument list the cursor stands on — the six the rack has, in
/// the undo store's own words (`InsSlot.kind` in main.zig).
pub const List = undo.RackKind;

/// What the picker can run. The ones with a key beside them are the same
/// verb the key runs — one implementation, two roads.
pub const Op = union(enum) { block: Block, slot: Slot };

/// ... on the grid
pub const Block = enum {
    copy,
    cut,
    paste,
    history,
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

/// ... and on an instrument
pub const Slot = enum {
    /// the table or chord the cursor is in, not the instrument around it
    part_copy,
    part_paste,
    copy,
    paste,
    history,
    new_ins,
    edit,
    import,
    import_all,
    duplicate,
    load,
    save,
    clear,
    clear_notes,
    sheet,
    osc,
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
    /// A key its page spells itself, outside the keymap (`insNav`'s ^D,
    /// BKSP, DEL; the sample's A) — so nothing can print it but the row.
    key: []const u8 = "",
    /// The instrument lists that offer it (the grid's rows ignore it).
    on: Lists = ALL,
    /// Where on such a list or in its editor.
    at: At = .any,

    /// The key as the row prints it; empty = it has none.
    pub fn keyLabel(self: *const Entry, km: *const kb.Keymap) []const u8 {
        return if (self.act) |a| km.label(a) else self.key;
    }
};

/// A row is offered everywhere, on the slot as a whole, in any of its parts,
/// or in one of them alone.
const At = union(enum) {
    any,
    whole,
    in_part,
    part: Part,

    fn holds(self: At, here: ?Part) bool {
        return switch (self) {
            .any => true,
            .whole => here == null,
            .in_part => here != null,
            .part => |p| here == p,
        };
    }
};

const Lists = std.EnumSet(List);
const ALL = Lists.initFull();
const SW = Lists.initMany(&.{ .swi, .swm_inst });
const SYNTH = Lists.initMany(&.{ .dust, .dusk });
const NOT_SYNTH = SYNTH.complement();

/// The popup's width on each — the grid's own, and the one an instrument's
/// longest sentence needs.
pub const BLOCK_W: usize = 62;
pub const SLOT_W: usize = 66;

/// THE GRID'S LIST.
pub const BLOCK_ROWS = [_]Entry{
    .{ .op = .{ .block = .copy }, .name = "COPY", .act = .block_copy, .desc = "take the block - to paste here or in another DUET" },
    .{ .op = .{ .block = .cut }, .name = "CUT", .act = .block_cut, .desc = "copy it, then empty it" },
    .{ .op = .{ .block = .paste }, .name = "PASTE", .act = .block_paste, .desc = "the clipboard at the cursor, on the fields it was cut from" },
    .{ .op = .{ .block = .history }, .name = "PASTE FROM HISTORY...", .act = .clip_history, .desc = "pick one of the last 16 copies, from any DUET" },
    .{ .op = .{ .block = .mix }, .name = "MIX PASTE", .act = .block_mix, .desc = "paste into the GAPS only - what is already playing stays" },
    .{ .op = .{ .block = .translate }, .name = "TRANSLATE PASTE", .act = .block_translate, .desc = "paste across a seam with the EFFECTS translated - a report says what crossed" },
    .{ .op = .{ .block = .clear }, .name = "CLEAR", .desc = "empty every field the block covers (DEL does it too)" },
    .{ .op = .{ .block = .semi_up }, .name = "TRANSPOSE +1", .act = .block_semi_up, .desc = "every note up a semitone" },
    .{ .op = .{ .block = .semi_down }, .name = "TRANSPOSE -1", .act = .block_semi_down, .desc = "every note down a semitone" },
    .{ .op = .{ .block = .oct_up }, .name = "OCTAVE +1", .act = .block_oct_up, .desc = "every note up twelve semitones" },
    .{ .op = .{ .block = .oct_down }, .name = "OCTAVE -1", .act = .block_oct_down, .desc = "every note down twelve semitones" },
    .{ .op = .{ .block = .set_ins }, .name = "SET INSTRUMENT", .act = .block_set_ins, .desc = "re-voice every note to the selected instrument" },
    .{ .op = .{ .block = .interpolate }, .name = "INTERPOLATE", .desc = "ramp each column from its first value to its last - the gap fills itself" },
    .{ .op = .{ .block = .reverse }, .name = "REVERSE ROWS", .desc = "last row first, first row last" },
    .{ .op = .{ .block = .roll_up }, .name = "ROLL UP", .desc = "rotate the rows up inside the block; the top wraps to the bottom" },
    .{ .op = .{ .block = .roll_down }, .name = "ROLL DOWN", .desc = "rotate the rows down; the bottom wraps to the top" },
    .{ .op = .{ .block = .bounce }, .name = "BOUNCE TO AUDIO", .act = .export_sample, .desc = "render the block - listen, save a wav, or fill a P## sample" },
    // NO DOUBLE/HALVE LENGTH. They shipped in s68 and came straight
    // back out: our "stretch inside the block's own rows" dropped every
    // second note off the block's end, which is a delete wearing a
    // resize's name. IT spends Alt-F/Alt-G on this and we could not
    // verify what schism actually does with them — and the house rule
    // is that IT semantics come from ITTECH.TXT and the corpus, never
    // from a guess. They come back when there is something to check
    // them against. (m64, s68)
};

/// AN INSTRUMENT'S LIST. A verb two families spell differently is two rows
/// with the same op, each on its own lists — no list ever shows both.
pub const SLOT_ROWS = [_]Entry{
    .{ .op = .{ .slot = .copy }, .at = .whole, .name = "COPY", .act = .block_copy, .desc = "take it - for another slot, another song or another DUET" },
    .{ .op = .{ .slot = .paste }, .at = .whole, .name = "PASTE OVER", .act = .block_paste, .desc = "put the copied one in this slot, over what it holds" },
    .{ .op = .{ .slot = .part_copy }, .at = .{ .part = .wf }, .name = "COPY WF/ARP TABLE", .act = .block_copy, .desc = "only this table, its release row and the chord it calls" },
    .{ .op = .{ .slot = .part_paste }, .at = .{ .part = .wf }, .name = "PASTE OVER WF/ARP TABLE", .act = .block_paste, .desc = "the copied WF/ARP table in place of this one, all of it" },
    .{ .op = .{ .slot = .part_copy }, .at = .{ .part = .pulse }, .name = "COPY PULSE TABLE", .act = .block_copy, .desc = "only this table, and its release row" },
    .{ .op = .{ .slot = .part_paste }, .at = .{ .part = .pulse }, .name = "PASTE OVER PULSE TABLE", .act = .block_paste, .desc = "the copied pulse table in place of this one, all of it" },
    .{ .op = .{ .slot = .part_copy }, .at = .{ .part = .filter }, .name = "COPY FILTER TABLE", .act = .block_copy, .desc = "only this table, and its release row" },
    .{ .op = .{ .slot = .part_paste }, .at = .{ .part = .filter }, .name = "PASTE OVER FILTER TABLE", .act = .block_paste, .desc = "the copied filter table in place of this one, all of it" },
    .{ .op = .{ .slot = .part_copy }, .at = .{ .part = .chord }, .name = "COPY CHORD", .act = .block_copy, .desc = "only this chord, its notes and its end mark" },
    .{ .op = .{ .slot = .part_paste }, .at = .{ .part = .chord }, .name = "PASTE OVER CHORD", .act = .block_paste, .desc = "the copied chord here, for every instrument that calls it" },
    .{ .op = .{ .slot = .history }, .name = "PASTE FROM HISTORY...", .act = .clip_history, .desc = "pick one of the last 16 copies, from any DUET" },
    .{ .op = .{ .slot = .copy }, .at = .in_part, .name = "COPY INSTRUMENT", .desc = "all of it - for another slot, another song or another DUET" },
    .{ .op = .{ .slot = .paste }, .at = .in_part, .name = "PASTE OVER INSTRUMENT", .desc = "the copied instrument in this slot, over what it holds" },
    .{ .op = .{ .slot = .new_ins }, .on = Lists.initOne(.instrument), .name = "NEW FROM A SAMPLE...", .desc = "a new I## in the first empty slot - you pick its sample" },
    .{ .op = .{ .slot = .edit }, .on = Lists.initOne(.sample), .name = "EDIT THE SAMPLE...", .key = "A", .desc = "crop, reverse, normalize, fade - hear it before you keep it" },
    .{ .op = .{ .slot = .import }, .name = "IMPORT...", .desc = "pick parts out of another file, one at a time" },
    .{ .op = .{ .slot = .import_all }, .on = SW, .name = "IMPORT ALL...", .desc = "every instrument of another tune, on its own number if free" },
    .{ .op = .{ .slot = .duplicate }, .name = "DUPLICATE", .key = "^D", .desc = "a second one of it in an empty slot" },
    .{ .op = .{ .slot = .load }, .on = Lists.initOne(.sample), .name = "LOAD .WAV...", .desc = "a sound file into THIS slot" },
    .{ .op = .{ .slot = .load }, .on = SW, .name = "LOAD .SWI...", .desc = "an instrument file into THIS slot" },
    .{ .op = .{ .slot = .save }, .on = Lists.initOne(.sample), .name = "SAVE AS .WAV", .act = .export_sample, .desc = "this sample as a file, beside the song" },
    .{ .op = .{ .slot = .save }, .on = SW, .name = "SAVE AS .SWI...", .desc = "this instrument as a file of its own" },
    .{ .op = .{ .slot = .clear }, .on = NOT_SYNTH, .name = "CLEAR", .key = "BKSP", .desc = "empty this slot - no other number moves" },
    .{ .op = .{ .slot = .clear }, .on = SYNTH, .name = "CLEAR", .key = "BKSP", .desc = "the default patch back - no other number moves" },
    .{ .op = .{ .slot = .clear_notes }, .on = NOT_SYNTH, .name = "CLEAR + NOTES", .key = "DEL", .desc = "empty it, and wipe every note that plays it" },
    .{ .op = .{ .slot = .clear_notes }, .on = SYNTH, .name = "CLEAR + NOTES", .key = "DEL", .desc = "the default patch back, and wipe every note that plays it" },
    .{ .op = .{ .slot = .sheet }, .name = "WAV SHEET...", .desc = "16 or 32 notes of it in one .wav, for a sampler" },
    .{ .op = .{ .slot = .osc }, .name = "OSCILLOSCOPE", .act = .osc_toggle, .desc = "look at the sound while you play it" },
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

pub const State = struct {
    /// Where it stands: null = the grid, else that instrument list ...
    on: ?List = null,
    /// ... and the table or chord of a SID instrument it was opened in.
    part: ?Part = null,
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

    fn rows(self: *const State) []const Entry {
        return if (self.on == null) &BLOCK_ROWS else &SLOT_ROWS;
    }

    fn shows(self: *const State, e: *const Entry) bool {
        if (self.on) |l| if (!e.on.contains(l) or !e.at.holds(self.part)) return false;
        return matches(e.*, self.filter());
    }

    pub fn count(self: *const State) usize {
        var n: usize = 0;
        for (self.rows()) |*e| n += @intFromBool(self.shows(e));
        return n;
    }

    /// The `i`th row that is offered here and survives the filter — the
    /// ONE place the list and the cursor agree on what "row 3" means.
    pub fn nth(self: *const State, i: usize) ?Entry {
        var n: usize = 0;
        for (self.rows()) |*e| {
            if (!self.shows(e)) continue;
            if (n == i) return e.*;
            n += 1;
        }
        return null;
    }

    pub fn selected(self: *const State) ?Entry {
        return self.nth(self.sel);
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
        const n = self.count();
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
    for ([_][]const Entry{ &BLOCK_ROWS, &SLOT_ROWS }) |rows| {
        for (rows) |e| {
            try t.expect(e.name.len > 0);
            // the UI-explains-itself rule, as a test: a row with no
            // description teaches nothing, which is the whole point of
            // having a picker rather than a key
            try t.expect(e.desc.len > 8);
        }
    }
    // ... and every grid op has exactly one row (a missing one would be
    // an op with no discovery road at all)
    for (std.enums.values(Block)) |op| {
        var seen: usize = 0;
        for (BLOCK_ROWS) |e| seen += @intFromBool(e.op.block == op);
        try t.expectEqual(@as(usize, 1), seen);
    }
}

test "XII: the filter narrows, and the cursor stays inside the list" {
    var st = State{};
    try t.expectEqual(BLOCK_ROWS.len, st.count());

    // typing narrows and resets the cursor to the top
    st.sel = 5;
    st.type_('r');
    st.type_('o');
    st.type_('l');
    try t.expectEqualStrings("rol", st.filter());
    try t.expectEqual(@as(usize, 2), st.count()); // ROLL UP / ROLL DOWN
    try t.expectEqual(@as(usize, 0), st.sel);
    try t.expectEqual(Block.roll_up, st.selected().?.op.block);

    // ... and the cursor cannot walk off the narrowed list
    st.move(8, 5);
    try t.expectEqual(Block.roll_down, st.selected().?.op.block);
    st.move(8, -5);
    try t.expectEqual(Block.roll_up, st.selected().?.op.block);

    // case does not matter, and the match is a SUBSTRING. Since XII.7
    // there are THREE `tra` rows — TRANSLATE PASTE joined the two
    // TRANSPOSEs — and the list order decides which one is under the
    // cursor, which is the whole reason `nth` exists.
    var up = State{};
    up.type_('T');
    up.type_('r');
    up.type_('A');
    try t.expectEqual(@as(usize, 3), up.count());
    try t.expectEqual(Block.translate, up.selected().?.op.block);
    // ... and one more letter still isolates the pair
    up.type_('n');
    up.type_('s');
    up.type_('p');
    try t.expectEqual(@as(usize, 2), up.count());
    try t.expectEqual(Block.semi_up, up.selected().?.op.block);

    // backspace widens it again
    for (0..6) |_| up.backspace();
    try t.expectEqual(BLOCK_ROWS.len, up.count());

    // a filter nothing matches leaves the picker with no selection —
    // and no way to run a verb, which is the correct answer
    var none = State{};
    for ("zzz") |ch| none.type_(ch);
    try t.expectEqual(@as(usize, 0), none.count());
    try t.expectEqual(@as(?Entry, null), none.selected());
}

test "XII: the picker teaches the keys it duplicates" {
    // every op that HAS a chord prints it, and the chord is a real
    // binding in the default layout — a row naming a key that does not
    // exist would be worse than a row naming none
    const km = kb.default();
    var with_keys: usize = 0;
    for ([_][]const Entry{ &BLOCK_ROWS, &SLOT_ROWS }) |rows| {
        for (rows) |*e| {
            if (e.act == null) continue;
            with_keys += 1;
            try t.expect(e.keyLabel(&km).len > 0);
        }
    }
    try t.expect(with_keys >= 13);
}

/// The rows a list offers, in order.
fn offered(on: List, part: ?Part, out: *[SLOT_ROWS.len]Slot) []const Slot {
    const st = State{ .on = on, .part = part };
    for (0..st.count()) |i| out[i] = st.nth(i).?.op.slot;
    return out[0..st.count()];
}

test "XXXIV.2: which rows each instrument list offers, in the trial's order" {
    var b: [SLOT_ROWS.len]Slot = undefined;
    const sw = [_]Slot{ .copy, .paste, .history, .import, .import_all, .duplicate, .load, .save, .clear, .clear_notes, .sheet, .osc };
    try t.expectEqualSlices(Slot, &sw, offered(.swi, null, &b));
    try t.expectEqualSlices(Slot, &sw, offered(.swm_inst, null, &b));
    try t.expectEqualSlices(Slot, &.{ .copy, .paste, .history, .edit, .import, .duplicate, .load, .save, .clear, .clear_notes, .sheet, .osc }, offered(.sample, null, &b));
    try t.expectEqualSlices(Slot, &.{ .copy, .paste, .history, .new_ins, .import, .duplicate, .clear, .clear_notes, .sheet, .osc }, offered(.instrument, null, &b));
    const synth = [_]Slot{ .copy, .paste, .history, .import, .duplicate, .clear, .clear_notes, .sheet, .osc };
    try t.expectEqualSlices(Slot, &synth, offered(.dust, null, &b));
    try t.expectEqualSlices(Slot, &synth, offered(.dusk, null, &b));

    for (std.enums.values(List)) |l| {
        const st = State{ .on = l };
        // no list offers one verb twice (the split rows are disjoint) ...
        for (0..st.count()) |i| {
            for (i + 1..st.count()) |j|
                try t.expect(st.nth(i).?.op.slot != st.nth(j).?.op.slot);
            // ... and every sentence fits the popup whole
            try t.expect(st.nth(i).?.desc.len <= SLOT_W - 6);
        }
        // the whole list stands in an 80x24 window without scrolling
        try t.expect(st.count() + 5 <= 22);
    }
}

test "XXXIV.3c: in a table its own COPY and PASTE stand first, with the keys" {
    const km = kb.default();
    var b: [SLOT_ROWS.len]Slot = undefined;
    for ([_]List{ .swi, .swm_inst }) |l| for (std.enums.values(Part)) |p| {
        try t.expectEqualSlices(Slot, &.{
            .part_copy, .part_paste, .history, .copy,        .paste, .import, .import_all, .duplicate,
            .load,      .save,       .clear,   .clear_notes, .sheet, .osc,
        }, offered(l, p, &b));
        const st = State{ .on = l, .part = p };
        try t.expect(st.count() + 5 <= 22); // whole in an 80x24 window
        for (0..st.count()) |i| try t.expect(st.nth(i).?.desc.len <= SLOT_W - 6);
        // the row says which table, and the key prints beside that one alone
        const word = if (p == .chord) "CHORD" else p.word();
        try t.expect(std.mem.endsWith(u8, st.nth(0).?.name, if (p == .chord) "CHORD" else "TABLE"));
        for (0..2) |i| try t.expect(std.mem.indexOf(u8, st.nth(i).?.name, word) != null);
        try t.expectEqualStrings(km.label(.block_copy), st.nth(0).?.keyLabel(&km));
        try t.expectEqualStrings(km.label(.block_paste), st.nth(1).?.keyLabel(&km));
        for (3..5) |i| {
            try t.expect(std.mem.indexOf(u8, st.nth(i).?.name, "INSTRUMENT") != null);
            try t.expectEqualStrings("", st.nth(i).?.keyLabel(&km));
        }
        // `copy` and `paste` + ENTER stay what the keys do
        var f = st;
        for ("copy") |ch| f.type_(ch);
        try t.expectEqual(Slot.part_copy, f.selected().?.op.slot);
        f = st;
        for ("paste") |ch| f.type_(ch);
        try t.expectEqual(Slot.part_paste, f.selected().?.op.slot);
    };
}

test "XXXIV.2: the filter on each instrument list" {
    for (std.enums.values(List)) |l| {
        const sw = l == .swi or l == .swm_inst;
        // `import` + ENTER is IMPORT... everywhere, IMPORT ALL under it on
        // the SID-Wizard lists alone; `all` names that one directly
        var imp = State{ .on = l };
        for ("import") |ch| imp.type_(ch);
        try t.expectEqual(@as(usize, if (sw) 2 else 1), imp.count());
        try t.expectEqual(Slot.import, imp.selected().?.op.slot);
        var all = State{ .on = l };
        for ("all") |ch| all.type_(ch);
        try t.expectEqual(@as(usize, if (sw) 1 else 0), all.count());
        if (sw) try t.expectEqual(Slot.import_all, all.selected().?.op.slot);
        // CLEAR first, CLEAR + NOTES one DOWN — never the other way round
        var clr = State{ .on = l };
        for ("clear") |ch| clr.type_(ch);
        try t.expectEqual(@as(usize, 2), clr.count());
        try t.expectEqual(Slot.clear, clr.selected().?.op.slot);
        clr.move(12, 1);
        try t.expectEqual(Slot.clear_notes, clr.selected().?.op.slot);
        // XXXIV.3b: `paste` + ENTER stays the paste, `hist` is the list
        var pst = State{ .on = l };
        for ("paste") |ch| pst.type_(ch);
        try t.expectEqual(Slot.paste, pst.selected().?.op.slot);
        var his = State{ .on = l };
        for ("hist") |ch| his.type_(ch);
        try t.expectEqual(@as(usize, 1), his.count());
        try t.expectEqual(Slot.history, his.selected().?.op.slot);
        // nothing of the grid's leaks in, and nothing for the program
        for ([_][]const u8{ "transpose", "bounce", "project", "export" }) |word| {
            var no = State{ .on = l };
            for (word) |ch| no.type_(ch);
            try t.expectEqual(@as(usize, 0), no.count());
        }
    }
}
