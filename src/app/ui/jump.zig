//! ALT AND AN ARROW JUMPS (XXXV.8): how many plain steps ALT+UP and ALT+DOWN
//! are where the cursor stands. Eight in the pattern and in every list or
//! table, fewer at its end, because a jump never leaves the list it is in; one
//! where there is no list, on a page of fields. The session's loop plays them
//! as that many plain arrows, so every list keeps the walk it has.
//!
//! No place is left out by accident: the switches below name every page, tab
//! and pane, and a test asks for every popup.

const std = @import("std");
const hud = @import("hud.zig");
const swiedit = @import("swiedit.zig");
const dustedit = @import("dustedit.zig");
const duskedit = @import("duskedit.zig");

pub const STEPS = 8;

/// What can stand in front of a page, in the order the loop asks: the first one
/// that is up has the key. `list` = its arrows walk one.
const Front = struct { name: []const u8, list: bool };
const DIALOG = "the file dialog"; // the one that is no field of the State
const FRONT = [_]Front{
    .{ .name = "ask", .list = false },
    .{ .name = "offer", .list = true },
    .{ .name = "welcome", .list = false },
    .{ .name = DIALOG, .list = true },
    .{ .name = "note", .list = false },
    .{ .name = "move", .list = false }, // a number, no list
    .{ .name = "save_popup", .list = true },
    .{ .name = "fxr_popup", .list = true },
    .{ .name = "newsw_popup", .list = false },
    .{ .name = "export_popup", .list = false },
    .{ .name = "bounce_popup", .list = false },
    .{ .name = "sheet_popup", .list = false },
    .{ .name = "pcm_popup", .list = false },
    .{ .name = "help_open", .list = true },
    .{ .name = "undo_popup", .list = true },
    .{ .name = "goto_popup", .list = false },
    .{ .name = "ops_popup", .list = true },
    .{ .name = "hist_popup", .list = true },
    .{ .name = "seq_popup", .list = true },
    .{ .name = "recent_popup", .list = true },
    .{ .name = "fx_popup", .list = true },
    .{ .name = "import_popup", .list = true },
    .{ .name = "seed_popup", .list = true },
    .{ .name = "marker_popup", .list = false },
    .{ .name = "len_popup", .list = false },
};

fn isUp(st: *hud.State, dialog: bool, comptime name: []const u8) bool {
    if (comptime std.mem.eql(u8, name, DIALOG)) return dialog;
    if (comptime std.mem.eql(u8, name, "offer")) return st.offerUp() != null;
    const v = @field(st, name);
    return if (@TypeOf(v) == bool) v else v != null;
}

/// Nothing stands in front of the page: the key is the page's own.
pub fn pageHasKeys(st: *hud.State, dialog: bool) bool {
    inline for (FRONT) |f| if (isUp(st, dialog, f.name)) return false;
    return true;
}

/// How many plain steps the key is, here and now. 0 = at the list's end already.
pub fn steps(st: *hud.State, dialog: bool, up: bool) usize {
    inline for (FRONT) |f| if (isUp(st, dialog, f.name)) return if (f.list) STEPS else 1;
    return switch (st.page()) {
        .pattern => STEPS,
        .song => if (st.song.on_ruler) 1 else to(up, switch (st.song.panel) {
            .orders => st.song.order,
            .channels => st.song.col,
        }),
        .song_swm => if (st.seq_on_tempo)
            (if (st.tempo_ed.on_sel) 1 else to(up, st.tempo_ed.row))
        else if (st.seq_on_subtune) 1 else to(up, st.seq_pos),
        .instruments => switch (st.ins_focus) {
            .rack => STEPS,
            .chords => if (st.chord_ed.on_sel) 1 else to(up, st.chord_ed.row),
            .editor => editor(st, up),
        },
        .project, .mixer, .mixer_fx, .visualizer => 1,
    };
}

/// A list whose first row is not its last stop upwards: from `row` no further
/// than row 0. Downwards the walk stops by itself.
fn to(up: bool, row: usize) usize {
    return if (up) @min(row, STEPS) else STEPS;
}

/// The tables inside the editors. Their other tabs are fields.
fn editor(st: *hud.State, up: bool) usize {
    switch (st.rackSec()) {
        .smp => return 1,
        .iti => {
            const ed = &st.iti_ed;
            if (ed.on_strip) return 1;
            return switch (ed.sub) {
                .general => 1,
                .map => to(up, ed.map_row),
                .vol, .pan, .pitch => to(up, ed.env.node),
            };
        },
        .pool, .bank => {
            const ed = &st.swi_ed;
            const inst = st.swiSel() orelse return 1;
            if (ed.on_rare) return 1;
            return switch (ed.cur.pane) {
                .header => 1,
                // below the row that grows the table stands the button row
                .wf, .pw, .flt => |p| if (up) to(up, ed.cur.idx) else @min(swiedit.rowCount(inst, p) -| ed.cur.idx, STEPS),
            };
        },
        .dust => {
            const ed = &st.dust_ed;
            return switch (ed.face) {
                .tables => if (ed.zone == .steps) to(up, ed.row) else 1,
                .macro => if (ed.zone == .steps) to(up, ed.mac_row) else 1, // VEL and the sixteen
                .voice, .mod, .fm => 1,
            };
        },
        .dusk => {
            const ed = &st.dusk_ed;
            return switch (ed.face) {
                .tables => if (ed.zone == .fields) to(up, ed.row) else 1,
                .macro => if (ed.zone == .fields) to(up, ed.mac_row) else 1,
                .voice, .mod => 1,
            };
        },
    }
}

// ------------------------------------------------------------------ tests

const t = std.testing;
const duet = @import("duet");
const insedit = @import("insedit.zig");
const ordedit = @import("ordedit.zig");
const fxpick = @import("fxpick.zig");
const opspick = @import("opspick.zig");
const seqpick = @import("seqpick.zig");
const insimport = @import("insimport.zig");
const clipfile = @import("../clipfile.zig");
const swinst = duet.sid.swinst;

/// Where eight plain steps end, by arithmetic and not by any list's own walk.
fn land(row: usize, last: usize, up: bool) usize {
    return if (up) row -| 8 else @min(row + 8, last);
}

/// Every list this walks by itself: the ends are the reducer's.
fn expectWalk(row: usize, last: usize, up: bool, got: usize) !void {
    if (got == land(row, last, up)) return;
    std.debug.print("jump: {s} from {d} of 0..{d} landed on {d}\n", .{ if (up) "up" else "down", row, last, got });
    return error.WrongRow;
}

test "XXXV.8: every popup says whether it is a list, and the one in front decides" {
    @setEvalBranchQuota(200_000);
    inline for (@typeInfo(hud.State).@"struct".fields) |f| {
        // a popup is a flag by that name, or a box that takes keys itself
        const box = comptime switch (@typeInfo(f.type)) {
            .optional => |o| @typeInfo(o.child) == .@"struct" and @hasDecl(o.child, "key"),
            else => false,
        };
        if (comptime !(box or std.mem.endsWith(u8, f.name, "_popup") or std.mem.eql(u8, f.name, "help_open"))) continue;
        const known = comptime for (FRONT) |x| {
            if (std.mem.eql(u8, x.name, f.name)) break true;
        } else false;
        if (!known) {
            std.debug.print("jump: nobody has said whether {s} is a list (FRONT)\n", .{f.name});
            return error.UnknownPopup;
        }
    }
    // over a page that jumps and over one that does not
    for ([_]hud.Page{ .pattern, .project }) |pg| {
        inline for (FRONT) |f| {
            const flag = comptime @hasField(hud.State, f.name) and @FieldType(hud.State, f.name) == bool;
            if (!flag) continue;
            var st = hud.State{};
            st.setPage(pg);
            @field(st, f.name) = true;
            for ([_]bool{ true, false }) |up| try t.expectEqual(@as(usize, if (f.list) 8 else 1), steps(&st, false, up));
        }
        var st = hud.State{};
        st.setPage(pg);
        try t.expectEqual(@as(usize, 8), steps(&st, true, true)); // the file dialog
        // `^E` over a list, and a list under it
        st.export_popup = true;
        st.ops_popup = true;
        try t.expectEqual(@as(usize, 1), steps(&st, false, true));
    }
}

test "XXXV.8: the order list and CHANNELS, of any length, stop at their ends" {
    const orders: [256]u8 = @splat(0);
    for ([_]usize{ 1, 2, 7, 8, 9, 64, 256 }) |n| for ([_]ordedit.Panel{ .orders, .channels }) |panel| {
        if (panel == .channels and n > 64) continue;
        for (0..n) |row| for ([_]bool{ true, false }) |up| {
            var st = hud.State{};
            st.setPage(.song);
            st.song = .{ .panel = panel, .order = row, .col = row };
            // the ruler is one UP above row 0
            const ctx = ordedit.Ctx{ .n_orders = n, .n_pcm = n, .has_channels = true, .strip_max_off = 5 };
            for (0..steps(&st, false, up)) |_| _ = ordedit.key(&st.song, ctx, if (up) .up else .down, orders[0..n], orders[0..64], orders[0..64]);
            try t.expect(!st.song.on_ruler);
            try expectWalk(row, n - 1, up, if (panel == .orders) st.song.order else st.song.col);
        };
    };
    var st = hud.State{};
    st.setPage(.song);
    st.song.on_ruler = true;
    try t.expectEqual(@as(usize, 1), steps(&st, false, false));
}

test "XXXV.8: SWM SONG, the TEMPO pane and the chords stop below their line on top" {
    const sm = try duet.sid.swmod.createTemplate(t.allocator, 1);
    defer sm.deinit();
    for ([_]usize{ 0, 1, 7, 8, 30 }) |row| {
        var st = hud.State{ .swm = sm };
        st.syncFaces();
        st.setPage(.song_swm);
        try t.expectEqual(hud.Page.song_swm, st.page());
        st.seq_pos = row;
        try t.expectEqual(@min(row, 8), steps(&st, false, true));
        try t.expectEqual(@as(usize, 8), steps(&st, false, false));
        st.seq_on_tempo = true;
        st.tempo_ed.row = row;
        st.seq_pos = 99;
        try t.expectEqual(@min(row, 8), steps(&st, false, true));
        st.tempo_ed.on_sel = true;
        try t.expectEqual(@as(usize, 1), steps(&st, false, true));
        st.seq_on_tempo = false;
        st.seq_on_subtune = true;
        try t.expectEqual(@as(usize, 1), steps(&st, false, false));
        st.setPage(.instruments);
        st.ins_focus = .chords;
        st.chord_ed.on_sel = false;
        st.chord_ed.row = row;
        try t.expectEqual(@min(row, 8), steps(&st, false, true));
        st.chord_ed.on_sel = true;
        try t.expectEqual(@as(usize, 1), steps(&st, false, true));
    }
}

/// Did a set have an instrument with an empty table, and one with a long one?
const Seen = struct { empty: bool = false, long: bool = false };

fn everyTableFromEveryRow(set: duet.sid.testfiles.Set) !Seen {
    var d: hud.FullDuet = undefined;
    try d.init();
    defer d.deinit();
    const st = &d.st;
    d.list(.pool, 0);
    st.ins_focus = .editor;
    var walk = try set.open(t.allocator);
    defer walk.close();
    var seen = Seen{};
    while (try walk.next()) |f| {
        defer t.allocator.free(f.bytes);
        d.pool[0] = try swinst.parseSwiFile(f.bytes);
        const inst = st.swiSel().?;
        for (swiedit.TABLES) |p| {
            const last = swiedit.rowCount(inst, p); // the row that grows it
            seen.empty = seen.empty or last == 0;
            seen.long = seen.long or last > 16;
            for (0..last + 1) |row| for ([_]bool{ true, false }) |up| {
                st.swi_ed = .{ .cur = .{ .pane = p, .idx = row, .col = 2 } };
                for (0..steps(st, false, up)) |_| swiedit.moveVert(&st.swi_ed, inst, if (up) -1 else 1);
                try t.expect(!st.swi_ed.on_rare);
                try t.expectEqual(p, st.swi_ed.cur.pane);
                try t.expectEqual(@as(usize, 2), st.swi_ed.cur.col);
                try expectWalk(row, last, up, st.swi_ed.cur.idx);
            };
        }
    }
    st.swi_ed.on_rare = true;
    try t.expectEqual(@as(usize, 1), steps(st, false, true));
    st.swi_ed = .{}; // the header is fields
    for ([_]bool{ true, false }) |up| try t.expectEqual(@as(usize, 1), steps(st, false, up));
    return seen;
}

test "XXXV.8: every table of m64's SID instruments and the named ones, from every row" {
    const sets = duet.sid.testfiles;
    for ([_]sets.Set{ sets.M64_INS, sets.NAMED_INS }) |set| _ = try everyTableFromEveryRow(set);
}

test "XXXV.8: every table of all 324 of SID-Wizard's instruments, from every row" {
    try t.expectEqual(Seen{ .empty = true, .long = true }, try everyTableFromEveryRow(duet.sid.testfiles.ALL_INS));
}

test "XXXV.8: the MAP and the envelopes of an I##; GENERAL and a P## keep the step" {
    var d: hud.FullDuet = undefined;
    try d.init();
    defer d.deinit();
    d.m.flags.instruments = true;
    const st = &d.st;
    d.list(.iti, 0);
    try t.expectEqual(hud.RackSec.iti, st.rackSec());
    st.ins_focus = .editor;
    const ins = &d.m.instruments[0];
    for (std.enums.values(insedit.SubPage)) |sub| for ([_]u8{ 1, 2, 7, 8, 9, 25 }) |nodes| {
        ins.vol_env.nodes = nodes;
        ins.pan_env.nodes = nodes;
        ins.pitch_env.nodes = nodes;
        const n: usize = switch (sub) {
            .general => 0,
            .map => 120,
            .vol, .pan, .pitch => nodes,
        };
        for (0..n) |row| for ([_]bool{ true, false }) |up| {
            st.iti_ed = .{ .sub = sub, .map_row = @intCast(row), .env = .{ .node = @intCast(@min(row, 24)), .col = 1 } };
            for (0..steps(st, false, up)) |_| insedit.moveVert(&st.iti_ed, ins, if (up) -1 else 1);
            try t.expect(!st.iti_ed.on_strip);
            try expectWalk(row, n - 1, up, if (sub == .map) st.iti_ed.map_row else st.iti_ed.env.node);
        };
        st.iti_ed = .{ .sub = sub, .on_strip = true };
        try t.expectEqual(@as(usize, 1), steps(st, false, false));
    };
    st.iti_ed = .{};
    try t.expectEqual(@as(usize, 1), steps(st, false, false));
    d.list(.smp, 0);
    st.ins_focus = .editor;
    try t.expectEqual(@as(usize, 1), steps(st, false, false));
    st.ins_focus = .rack;
    for ([_]bool{ true, false }) |up| try t.expectEqual(@as(usize, 8), steps(st, false, up));
}

test "XXXV.8: DUST's and DUSK's TABLES of every length; their other tabs keep the step" {
    var d: hud.FullDuet = undefined;
    try d.init();
    defer d.deinit();
    const st = &d.st;
    try patchTables(&d, .dust, dustedit, &st.dust_ed, &d.dust[0], duet.sid.dust, .steps);
    try patchTables(&d, .dusk, duskedit, &st.dusk_ed, &d.dusk[0], duet.sid.dusk, .fields);
}

fn patchTables(d: *hud.FullDuet, sec: hud.RackSec, comptime ed: type, cur: *ed.Editor, patch: anytype, comptime synth: type, zone: ed.Zone) !void {
    const st = &d.st;
    d.list(sec, 0);
    st.ins_focus = .editor;
    for (std.enums.values(synth.Table)) |tb| for ([_]usize{ 0, 1, 7, 8, 9, synth.TABLE_LEN }) |len| {
        patch.clockOf(tb).len = @intCast(len);
        const last: usize = ed.appendRow(patch, tb);
        for (0..last + 1) |row| for ([_]bool{ true, false }) |up| {
            cur.* = .{ .face = .tables, .tab = tb, .zone = zone, .row = @intCast(row) };
            for (0..steps(st, false, up)) |_| try t.expect(ed.moveVert(cur, patch, if (up) -1 else 1));
            try t.expectEqual(zone, cur.zone);
            try expectWalk(row, last, up, cur.row);
        };
    };
    const last: usize = ed.MACRO_ROWS - 1;
    for (0..last + 1) |row| for ([_]bool{ true, false }) |up| {
        cur.* = .{ .face = .macro, .zone = zone, .mac_row = @intCast(row) };
        for (0..steps(st, false, up)) |_| try t.expect(ed.moveVert(cur, patch, if (up) -1 else 1));
        try t.expectEqual(zone, cur.zone);
        try expectWalk(row, last, up, cur.mac_row);
    };
    for (std.enums.values(ed.Face)) |face| for (std.enums.values(ed.Zone)) |z| {
        if ((face == .tables or face == .macro) and z == zone) continue;
        cur.* = .{ .face = face, .zone = z };
        for ([_]bool{ true, false }) |up| try t.expectEqual(@as(usize, 1), steps(st, false, up));
    };
}

test "XXXV.8: eight steps in every popup's list end on its ends" {
    for ([_]bool{ true, false }) |up| {
        const by: isize = if (up) -1 else 1;
        for (std.enums.values(fxpick.Kind)) |kind| {
            const n = fxpick.list(kind).len;
            for (0..n) |row| {
                var p = fxpick.State{ .kind = kind, .sel = row };
                for (0..STEPS) |_| fxpick.move(&p, 14, if (up) .up else .down);
                try expectWalk(row, n - 1, up, p.sel);
            }
        }
        for ([_]usize{ 0, 1, 5, 9, 120 }) |n| for (0..@max(n, 1)) |row| {
            var p = insimport.Picker{ .sel = row };
            for (0..STEPS) |_| insimport.move(&p, n, 10, if (up) .up else .down);
            try expectWalk(row, n -| 1, up, p.sel);
        };
        for (std.enums.values(opspick.List)) |on| {
            const n = (opspick.State{ .on = on }).count();
            for (0..n) |row| {
                var p = opspick.State{ .on = on, .sel = row };
                for (0..STEPS) |_| p.move(12, by);
                try expectWalk(row, n - 1, up, p.sel);
            }
        }
        for (std.enums.values(seqpick.Scope)) |scope| {
            const n = seqpick.count("", scope);
            for (0..n) |row| {
                var p = seqpick.State{ .scope = scope, .sel = row };
                for (0..STEPS) |_| p.move(8, by);
                try expectWalk(row, n - 1, up, p.sel);
            }
        }
        for ([_]usize{ 0, 1, 5, clipfile.KEEP }) |n| for (0..@max(n, 1)) |row| {
            var h = clipfile.History{ .ring = @enumFromInt(0), .n = n, .sel = row };
            for (0..STEPS) |_| h.move(by);
            try expectWalk(row, n -| 1, up, h.sel);
        };
    }
}
