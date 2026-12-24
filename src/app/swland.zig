//! A SID INSTRUMENT LANDS (XXXIV.2) — the one road for everything that
//! puts a SID-Wizard instrument into a slot from outside the slot: an
//! import, IMPORT ALL, `^D`, a loaded `.swi`. S## and W## alike, because
//! which of the two a session has is the file mode's business and not
//! the instrument's.
//!
//! DECIDE, COMMIT, RECORD:
//!
//! 1. `add` / `putChords` / `importAll` decide it. They allocate
//!    everything the landing will need — the pool's labels, both sides of
//!    every undo record — and touch nothing in the song, so a failure
//!    here costs nothing. That is what makes a landing ALL OR NOTHING.
//! 2. `commit` stores it and CANNOT fail. It runs inside the
//!    device-stopped cycle; the caller owns that cycle.
//! 3. `record` pushes it as ONE GROUP: the chord table first, then a slot
//!    each. Undo walks a group backwards, so the instruments leave before
//!    the chords they name, and a redo publishes the chords first — the
//!    order an import has always kept (main.zig's `applyImport`).
//!
//! `restore` and `setChords` are the undo road's half. All of it is
//! movy-free over a `*Song`, so the tests below drive the code the
//! session runs and not a copy of it.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const swinst = duet.sid.swinst;
const swmod = duet.sid.swmod;
const Song = duet.song.Song;
const Ins = swinst.SwInstrument;
const undo = @import("undo.zig");
const insimport = @import("ui/insimport.zig");
const insclip = @import("ui/insclip.zig");

// ------------------------------------------------------ the song's two homes

/// The ACTIVE chord table (s37): the module's when an .swm is present
/// (its file is the truth), else the session's own.
pub fn chordsOf(s: *const Song) []const u8 {
    return if (s.sw_module) |sm| sm.chords else s.chords;
}

/// Can the active home hold a table this long? A foreign module whose
/// table the capacity contract cannot vouch for holds none (read-only).
pub fn chordsFit(s: *const Song, len: usize) bool {
    if (s.sw_module) |sm| return sm.chords_cap != 0 and len <= sm.chords_cap;
    return len <= swmod.CHORDS_CAP;
}

/// Publish a chord table into the active home. The module goes through
/// its own `setChords`; the session's inline buffer speaks the same
/// publish discipline — the chips re-read the slice every frame, so both
/// are LIVE.
pub fn setChords(s: *Song, bytes: []const u8) bool {
    if (s.sw_module) |sm| return sm.setChords(bytes);
    if (bytes.len > swmod.CHORDS_CAP) return false;
    if (bytes.len >= s.chords.len) {
        @memcpy(s.chords_buf[0..bytes.len], bytes);
        s.chords = s.chords_buf[0..bytes.len];
    } else {
        s.chords = s.chords_buf[0..bytes.len];
        @memcpy(s.chords_buf[0..bytes.len], bytes);
    }
    swmod.computeChordBases(s.chords, &s.chord_bases);
    return true;
}

/// The bank a landing goes into: the module's own W## when there is one
/// (it is all an SWM pattern can name), else the project's S## pool.
pub fn bankOf(s: *const Song) []const Ins {
    return if (s.sw_module) |sm| sm.instruments else s.swi_pool.insts;
}

fn pack(gpa: std.mem.Allocator, kind: undo.RackKind, at: usize, inst: *const Ins, label: []const u8) ![]u8 {
    const d = undo.RackDel{
        .kind = kind,
        .at = @intCast(at),
        .cells_on = true, // a landing never touches the song's cells
        .name = inst.nameTrim(),
        .file = label,
        .obj = std.mem.asBytes(inst),
    };
    return d.pack(gpa);
}

/// Put a package's instrument back in its slot, S## or W## (the undo
/// road). False = the slot is not there, or no memory for its label.
pub fn restore(gpa: std.mem.Allocator, s: *Song, d: *const undo.RackDel) bool {
    if (d.obj.len != @sizeOf(Ins)) return false;
    const inst = std.mem.bytesToValue(Ins, d.obj[0..@sizeOf(Ins)]);
    switch (d.kind) {
        .swi => s.swi_pool.set(gpa, d.at, inst, d.file) catch return false,
        .swm_inst => {
            const sm = s.sw_module orelse return false;
            if (d.at >= sm.instruments.len) return false;
            sm.instruments[d.at] = inst;
        },
        else => return false,
    }
    return true;
}

// ------------------------------------------------------------- the landing

pub const Landing = struct {
    /// The song's own allocator: a pool label changes hands at `commit`.
    gpa: std.mem.Allocator,
    kind: undo.RackKind,
    slots: std.ArrayList(Slot) = .{},
    /// The chord table before and after; null = it does not change.
    chords: ?struct { was: Table, now: Table } = null,

    const Table = struct {
        buf: [swmod.CHORDS_CAP]u8 = undefined,
        len: usize = 0,

        fn of(b: []const u8) Table {
            var r = Table{ .len = b.len };
            @memcpy(r.buf[0..b.len], b);
            return r;
        }
        fn bytes(self: *const Table) []const u8 {
            return self.buf[0..self.len];
        }
    };

    pub const Slot = struct {
        at: usize,
        inst: Ins,
        /// The S##'s origin label; the pool takes it over at `commit`.
        label: []const u8,
        before: []u8,
        after: []u8,
    };

    pub fn init(gpa: std.mem.Allocator, s: *const Song) Landing {
        return .{ .gpa = gpa, .kind = if (s.sw_module != null) .swm_inst else .swi };
    }

    /// The bank it lands in. `init` takes the one a newcomer goes to; a paste
    /// onto the slot under the cursor sets `kind` to the list that slot is on
    /// (a project with S##s and a .swm shows both).
    fn bank(self: *const Landing, s: *const Song) []const Ins {
        if (self.kind == .swi) return s.swi_pool.insts;
        return if (s.sw_module) |sm| sm.instruments else &.{};
    }

    pub fn deinit(self: *Landing) void {
        for (self.slots.items) |sl| {
            self.gpa.free(sl.label);
            self.gpa.free(sl.before);
            self.gpa.free(sl.after);
        }
        self.slots.deinit(self.gpa);
    }

    /// `inst` will land in slot `at`, over whatever is there.
    pub fn add(self: *Landing, s: *const Song, at: usize, inst: Ins, label: []const u8) !void {
        const pool = self.kind == .swi;
        const slots = self.bank(s);
        if (at >= slots.len) return error.BadSlot;
        const own = try self.gpa.dupe(u8, if (pool) label else "");
        errdefer self.gpa.free(own);
        const before = try pack(self.gpa, self.kind, at, &slots[at], if (pool) s.swi_pool.names[at] else "");
        errdefer self.gpa.free(before);
        const after = try pack(self.gpa, self.kind, at, &inst, own);
        errdefer self.gpa.free(after);
        try self.slots.append(self.gpa, .{ .at = at, .inst = inst, .label = own, .before = before, .after = after });
    }

    /// The chord table as it will be. False = the home cannot hold it,
    /// and the landing goes on without.
    pub fn putChords(self: *Landing, s: *const Song, bytes: []const u8) bool {
        const was = chordsOf(s);
        if (!chordsFit(s, bytes.len) or bytes.len > swmod.CHORDS_CAP or was.len > swmod.CHORDS_CAP) return false;
        self.chords = .{ .was = .of(was), .now = .of(bytes) };
        return true;
    }

    /// The whole of it, into the song. Graph torn down, device stopped.
    pub fn commit(self: *Landing, s: *Song) void {
        if (self.chords) |*c| _ = setChords(s, c.now.bytes()); // `putChords` asked already
        for (self.slots.items) |*sl| {
            if (self.kind == .swm_inst) {
                s.sw_module.?.instruments[sl.at] = sl.inst; // `add` found it there
            } else {
                s.swi_pool.insts[sl.at] = sl.inst;
                std.mem.swap([]const u8, &s.swi_pool.names[sl.at], &sl.label);
            }
        }
    }

    /// One `^Z` for the whole of it, in THE RACK's history. `what` is
    /// what the history calls it (`.rack_import`, `.rack_dup`,
    /// `.rack_set`). A landed slot's OWN history goes: it edited the
    /// object that was here, and on the list `^Z` reads it first
    /// (GOTCHAS § Undo).
    ///
    /// Whoever calls this sets no sticky `sess.dirty`: the store's
    /// save-point counter has it, and `^Z` puts the `*` out again.
    pub fn record(self: *const Landing, store: *undo.Store, what: undo.Addr, run: u64) void {
        store.closeRun();
        store.beginGroup();
        if (self.chords) |*c|
            store.push(.rack, .chords_all, .{ .blob = c.was.bytes() }, .{ .blob = c.now.bytes() }, run);
        for (self.slots.items) |sl| {
            store.clearScope(.{ .swi = .{ .bank = if (self.kind == .swi) .pool else .swm, .idx = @intCast(sl.at) } });
            store.closeRun(); // a record per slot, never folded
            store.push(.rack, what, .{ .blob = sl.before }, .{ .blob = sl.after }, run);
        }
        store.endGroup();
        store.closeRun();
    }
};

/// A TABLE LANDS (XXXIV.3c): `now` over the live instrument, with the chord
/// table it needs (null = the one there is), as ONE GROUP in `scope` — the
/// slot's own history, because that is what `^Z` reads with the cursor in its
/// table. LIVE, as every edit of a table is: the chords first, then the
/// instrument that names one of them. `chordsFit` was asked already.
pub fn putTable(
    s: *Song,
    store: *undo.Store,
    scope: undo.Scope,
    slot: *Ins,
    now: *const Ins,
    chords: ?[]const u8,
    run: u64,
) void {
    store.closeRun(); // never folded into a digit typed just before
    store.beginGroup();
    if (chords) |c| {
        store.push(scope, .chords_all, .{ .blob = chordsOf(s) }, .{ .blob = c }, run);
        _ = setChords(s, c);
    }
    const was = slot.*;
    slot.* = now.*;
    store.push(scope, .ins_whole, .{ .blob = std.mem.asBytes(&was) }, .{ .blob = std.mem.asBytes(slot) }, run);
    store.endGroup();
    store.closeRun();
}

/// What an IMPORT ALL came to, for its receipt.
pub const All = struct {
    plan: insimport.AllPlan,
    /// Instruments whose chord found no room: they land as authored.
    stuck: usize = 0,
    /// The lowest slot it fills.
    first: usize = 0,
};

/// IMPORT ALL (m64, s181b): every instrument of a tune, on its own number
/// first (`insimport.planAll`). Into a home with no instrument and no
/// chord the tune's chord table comes WHOLE, so a pattern's chord numbers
/// fit too; else each instrument brings the one it calls.
pub fn importAll(l: *Landing, s: *const Song, src: *const swmod.SwModule, label: []const u8) !All {
    const from = src.instruments[0..src.instrumentCount()];
    const bank = bankOf(s);
    var land_buf: [256]?usize = undefined;
    const land = land_buf[0..@min(from.len, land_buf.len)];
    var r = All{ .plan = insimport.planAll(bank, from, land), .first = bank.len };
    if (r.plan.landed == 0) return r;

    const empty = for (bank) |*b| {
        if (!b.isBlank()) break false;
    } else chordsOf(s).len == 0;
    const whole = empty and l.putChords(s, src.chords);

    var table = Landing.Table.of(chordsOf(s)[0..@min(chordsOf(s).len, swmod.CHORDS_CAP)]);
    var grew = false;
    for (land, from[0..land.len]) |to, *ins| {
        const at = to orelse continue;
        var inst = ins.*;
        if (!whole) {
            var buf: [swmod.CHORDS_CAP]u8 = @splat(0);
            const p = insimport.plan(ins, src.chords, table.bytes(), true, &buf);
            if (p.full != null or (p.chords != null and !chordsFit(s, p.chords.?.len))) {
                r.stuck += 1;
            } else {
                inst = p.inst;
                if (p.chords) |now| {
                    table = .of(now);
                    grew = true;
                }
            }
        }
        try l.add(s, at, inst, label);
        r.first = @min(r.first, at);
    }
    if (grew) _ = l.putChords(s, table.bytes());
    return r;
}

// ------------------------------------------------------------------ tests

const t = std.testing;

/// A tune with instruments on `at`; the ones in `arps` call that chord.
fn tune(at: []const usize, arps: []const u8, chords: []const u8) !*swmod.SwModule {
    const sm = try swmod.createTemplate(t.allocator, 1);
    for (at, 0..) |i, k| {
        var ins = swinst.defaultInstrument();
        ins.name = @splat(' ');
        _ = std.fmt.bufPrint(&ins.name, "ins{d}", .{i + 1}) catch unreachable;
        if (k < arps.len and arps[k] != 0) {
            ins.data[swinst.WF_TABLE + 1] = 0x7F; // the first row calls it
            ins.data[swinst.OFF_DEF_CHORD] = arps[k];
        }
        sm.instruments[i] = ins;
    }
    if (!sm.setChords(chords)) return error.TestUnexpectedResult;
    return sm;
}

/// What the session does with a `.rack` group: main.zig's
/// `applyUndoRecord` arms, over the same two functions.
fn walk(s: *Song, store: *undo.Store, dir: undo.Dir) !void {
    const recs = store.step(.rack, dir) orelse return error.TestUnexpectedResult;
    for (0..recs.len) |i| {
        const rec = recs[if (dir == .undo) recs.len - 1 - i else i];
        const v = if (dir == .undo) rec.before else rec.after;
        switch (rec.addr) {
            .chords_all => try t.expect(setChords(s, v.blob)),
            else => {
                const d = undo.RackDel.unpack(v.blob).?;
                try t.expect(restore(s.gpa, s, &d));
            },
        }
    }
}

const CH = [_]u8{ 0x00, 0x04, 0x07, 0x7F, 0x00, 0x03, 0x07, 0x7E }; // two chords

test "IMPORT ALL into an empty tune: its own numbers, its chord table whole, one ^Z for all of it" {
    const src = try tune(&.{ 0, 2, 6 }, &.{ 0, 2, 0 }, &CH);
    defer src.deinit();
    // both homes: a fresh .swm's bank, and a duet's pool
    for ([_]bool{ true, false }) |swm| {
        const s = try Song.create(t.allocator);
        defer s.destroy();
        if (swm) s.sw_module = try swmod.createTemplate(t.allocator, 1);
        var store = undo.Store.init(t.allocator);
        defer store.deinit();

        var l = Landing.init(s.gpa, s);
        defer l.deinit();
        const r = try importAll(&l, s, src, "src.swm");
        try t.expectEqual(insimport.AllPlan{ .landed = 3 }, r.plan);
        try t.expectEqual(@as(usize, 0), r.first);
        // decided, and nothing has moved yet
        for (bankOf(s)) |*b| try t.expect(b.isBlank());
        try t.expectEqual(@as(usize, 0), chordsOf(s).len);

        l.commit(s);
        l.record(&store, .rack_import, 0);
        const landed = struct {
            fn check(song: *Song, from: *const swmod.SwModule) !void {
                for (from.instruments, bankOf(song)[0..from.instruments.len]) |*a, *b|
                    try t.expectEqualDeep(a.*, b.*);
                try t.expectEqualSlices(u8, from.chords, chordsOf(song));
            }
        };
        try landed.check(s, src);
        if (!swm) try t.expectEqualStrings("src.swm", s.swi_pool.names[2]);
        // a press, not four: the chords and the three slots are one step
        try t.expectEqual(@as(usize, 1), store.steps(.rack, .undo));
        try t.expect(!store.isClean());

        try walk(s, &store, .undo);
        for (bankOf(s)) |*b| try t.expect(b.isBlank());
        try t.expectEqual(@as(usize, 0), chordsOf(s).len);
        if (!swm) try t.expectEqualStrings("", s.swi_pool.names[2]);
        try t.expect(store.isClean()); // ... so the `*` goes out

        try walk(s, &store, .redo);
        try landed.check(s, src);
        try walk(s, &store, .undo);
        for (bankOf(s)) |*b| try t.expect(b.isBlank());
    }
}

test "IMPORT ALL beside instruments and chords: what is here stays, and comes back untouched" {
    const src = try tune(&.{ 0, 1 }, &.{ 2, 1 }, &CH);
    defer src.deinit();
    const s = try Song.create(t.allocator);
    defer s.destroy();
    s.sw_module = try tune(&.{0}, &.{1}, &.{ 0x00, 0x0C, 0x7F });
    const mine = s.sw_module.?.instruments[0];
    var store = undo.Store.init(t.allocator);
    defer store.deinit();

    var l = Landing.init(s.gpa, s);
    defer l.deinit();
    const r = try importAll(&l, s, src, "src.swm");
    // 02 keeps its number, 01 is taken and moves to the first free one
    try t.expectEqual(insimport.AllPlan{ .landed = 2, .moved = 1 }, r.plan);
    try t.expectEqual(@as(usize, 0), r.stuck);
    l.commit(s);
    l.record(&store, .rack_import, 0);

    const bank = bankOf(s);
    try t.expectEqualDeep(mine, bank[0]);
    try t.expectEqualStrings("ins2", bank[1].nameTrim());
    try t.expectEqualStrings("ins1", bank[2].nameTrim());
    // chord 1 is this tune's own still; theirs follow it, and the two
    // instruments name them where they are NOW
    try t.expectEqualSlices(u8, &([_]u8{ 0x00, 0x0C, 0x7F } ++ [_]u8{ 0x00, 0x03, 0x07, 0x7E } ++ [_]u8{ 0x00, 0x04, 0x07, 0x7F }), chordsOf(s));
    try t.expectEqual(@as(u8, 2), bank[2].data[swinst.OFF_DEF_CHORD]);
    try t.expectEqual(@as(u8, 3), bank[1].data[swinst.OFF_DEF_CHORD]);

    try walk(s, &store, .undo);
    try t.expectEqualDeep(mine, bank[0]);
    try t.expect(bank[1].isBlank() and bank[2].isBlank());
    try t.expectEqualSlices(u8, &.{ 0x00, 0x0C, 0x7F }, chordsOf(s));
    try walk(s, &store, .redo);
    try t.expectEqualStrings("ins1", bank[2].nameTrim());
    try t.expectEqual(@as(usize, 11), chordsOf(s).len);
}

test "a landing over an occupied slot: ^Z brings the old one back, and its field history is gone" {
    for ([_]bool{ true, false }) |swm| {
        const s = try Song.create(t.allocator);
        defer s.destroy();
        if (swm) s.sw_module = try swmod.createTemplate(t.allocator, 1);
        var old = swinst.defaultInstrument();
        old.name = "OLD     ".*;
        if (s.sw_module) |sm| sm.instruments[4] = old else try s.swi_pool.set(s.gpa, 4, old, "old.swi");
        var store = undo.Store.init(t.allocator);
        defer store.deinit();
        const own = undo.Scope{ .swi = .{ .bank = if (swm) .swm else .pool, .idx = 4 } };
        store.push(own, .{ .ins_byte = 3 }, .{ .byte = 1 }, .{ .byte = 2 }, 0);

        var l = Landing.init(s.gpa, s);
        defer l.deinit();
        try l.add(s, 4, swinst.defaultInstrument(), "new.swi");
        l.commit(s);
        l.record(&store, .rack_set, 0);
        try t.expectEqual(@as(usize, 0), store.depth(own, .undo));
        try walk(s, &store, .undo);
        try t.expectEqualStrings("OLD", bankOf(s)[4].nameTrim());
        if (!swm) try t.expectEqualStrings("old.swi", s.swi_pool.names[4]);
    }
}

test "a landing is all or nothing: whatever allocation fails, the song has not moved" {
    const src = try tune(&.{ 0, 2, 6 }, &.{ 0, 2, 0 }, &CH);
    defer src.deinit();
    const s = try Song.create(t.allocator); // a duet: the pool's labels are allocations too
    defer s.destroy();
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn run(gpa: std.mem.Allocator, song: *Song, from: *const swmod.SwModule) !void {
            var l = Landing.init(gpa, song);
            defer l.deinit();
            errdefer {
                for (bankOf(song)) |*b| std.debug.assert(b.isBlank());
                std.debug.assert(chordsOf(song).len == 0);
            }
            _ = try importAll(&l, song, from, "src.swm");
        }
    }.run, .{ s, src });
}

test "XXXIV.3: a pasted instrument and its chord, new, used and left behind - one ^Z each, on the cursor's list" {
    const src = try tune(&.{2}, &.{2}, &CH); // W03 calls chord 2
    defer src.deinit();
    var clip = insclip.Clip.init(t.allocator);
    defer clip.deinit();
    try clip.copySw(&src.instruments[2], "", src.chords);
    const sw = &clip.held.?.sw;

    // a project with S##s AND a .swm: both lists are on screen
    const s = try Song.create(t.allocator);
    defer s.destroy();
    s.sw_module = try swmod.createTemplate(t.allocator, 1);
    var own = swinst.defaultInstrument();
    own.name = "mine    ".*;
    try s.swi_pool.set(s.gpa, 4, own, "mine.swi");
    var store = undo.Store.init(t.allocator);
    defer store.deinit();

    const full = [_]u8{ 0x01, 0x7F } ** 32;
    for ([_]undo.RackKind{ .swi, .swm_inst }) |kind| {
        for ([_]struct { []const u8, []const u8, u8 }{
            // this song's chords; what they become; the number it names here
            .{ &.{ 0x05, 0x7F }, &.{ 0x05, 0x7F, 0x00, 0x03, 0x07, 0x7E }, 2 },
            .{ CH[4..], CH[4..], 1 },
            .{ &full, &full, 2 },
        }) |case| {
            try t.expect(setChords(s, case[0]));
            const pool = s.swi_pool.insts[4];
            const bank = s.sw_module.?.instruments[4];
            var out: [swmod.CHORDS_CAP]u8 = undefined;
            const p = insclip.planChord(sw, chordsOf(s), &out);
            try t.expectEqual(case[2], p.inst.data[swinst.OFF_DEF_CHORD]);
            var l = Landing.init(s.gpa, s);
            defer l.deinit();
            l.kind = kind;
            if (p.chords) |b| try t.expect(l.putChords(s, b));
            try l.add(s, 4, p.inst, "");
            l.commit(s);
            l.record(&store, .rack_paste, 0);
            try t.expectEqualSlices(u8, case[1], chordsOf(s));
            // the slot the cursor was on, and not its namesake on the other list
            try t.expectEqualDeep(if (kind == .swi) p.inst else pool, s.swi_pool.insts[4]);
            try t.expectEqualDeep(if (kind == .swi) bank else p.inst, s.sw_module.?.instruments[4]);
            try t.expectEqual(@as(usize, 1), store.steps(.rack, .undo));
            try walk(s, &store, .undo);
            try t.expectEqualSlices(u8, case[0], chordsOf(s));
            try t.expectEqualDeep(pool, s.swi_pool.insts[4]);
            try t.expectEqualStrings("mine.swi", s.swi_pool.names[4]);
            try t.expectEqualDeep(bank, s.sw_module.?.instruments[4]);
        }
    }
}

test "XXXIV.3c: a WF/ARP table brings its chord: the one that is here, a free number, or none left; one ^Z" {
    const tabclip = @import("ui/tabclip.zig");
    const chordedit = @import("ui/chordedit.zig");
    const loop = [_]u8{ 0x00, 0x04, 0x07, 0x7F };
    const src = try tune(&.{0}, &.{1}, &CH); // calls chord 1, which is `loop`
    defer src.deinit();
    var mem = std.heap.ArenaAllocator.init(t.allocator);
    defer mem.deinit();
    const tab = try tabclip.copyTable(mem.allocator(), &src.instruments[0], .wf, src.chords);
    try t.expectEqual(@as(?u8, 1), tab.calls);

    var full: [32 * 2]u8 = undefined; // 32 numbers, every one of them taken
    for (0..32) |i| full[i * 2 ..][0..2].* = .{ @intCast(i), 0x7E };
    var long: [swmod.CHORDS_CAP]u8 = @splat(1); // one chord, and no byte left
    long[long.len - 1] = 0x7E;
    const Case = struct { here: []const u8, num: u8, after: []const u8 };
    for ([_]Case{
        .{ .here = &loop, .num = 1, .after = &loop }, // its own number
        .{ .here = &([_]u8{ 0x05, 0x7E } ++ loop), .num = 2, .after = &([_]u8{ 0x05, 0x7E } ++ loop) },
        .{ .here = &.{ 0x05, 0x7E, 0x7E, 0x06, 0x7E }, .num = 2, .after = &([_]u8{ 0x05, 0x7E } ++ loop ++ [_]u8{ 0x06, 0x7E }) }, // the lowest free one
        .{ .here = &.{}, .num = 1, .after = &loop },
        .{ .here = &full, .num = 1, .after = &full }, // it stays behind
        .{ .here = &long, .num = 1, .after = &long },
    }) |c| for ([_]bool{ true, false }) |swm| {
        const s = try Song.create(t.allocator);
        defer s.destroy();
        if (swm) s.sw_module = try swmod.createTemplate(t.allocator, 1);
        try t.expect(setChords(s, c.here));
        const slot = @constCast(&bankOf(s)[3]);
        slot.* = swinst.defaultInstrument();
        slot.data[swinst.OFF_DEF_CHORD] = 9;
        const was = slot.*;
        const scope = undo.Scope{ .swi = .{ .bank = if (swm) .swm else .pool, .idx = 3 } };
        var store = undo.Store.init(t.allocator);
        defer store.deinit();
        // a digit typed just before, at the same cursor
        store.push(scope, .ins_whole, .{ .blob = std.mem.asBytes(&was) }, .{ .blob = std.mem.asBytes(&was) }, 7);

        const sw = try tabclip.landTable(slot, .wf, &tab);
        var out: [swmod.CHORDS_CAP]u8 = undefined;
        const p = insclip.planChord(&sw, chordsOf(s), &out);
        putTable(s, &store, scope, slot, &p.inst, p.chords, 7);
        try t.expectEqual(c.num, slot.data[swinst.OFF_DEF_CHORD]);
        try t.expectEqualSlices(u8, c.after, chordsOf(s));
        try t.expectEqual(c.here.ptr == &full or c.here.ptr == &long, p.full != null);
        if (p.full == null) try t.expectEqualSlices(u8, loop[0..3], chordedit.view(chordsOf(s), c.num).entries);
        const now = slot.*;

        // one press for the chord and the table, and the digit stays
        try t.expectEqual(@as(usize, 2), store.steps(scope, .undo));
        for ([_]undo.Dir{ .undo, .redo, .undo }) |dir| {
            const recs = store.step(scope, dir).?;
            try t.expectEqual(@as(usize, if (p.chords != null) 2 else 1), recs.len);
            // main.zig's `.swi` arms, over the same two stores
            for (0..recs.len) |i| {
                const rec = recs[if (dir == .undo) recs.len - 1 - i else i];
                const v = if (dir == .undo) rec.before else rec.after;
                switch (rec.addr) {
                    .chords_all => try t.expect(setChords(s, v.blob)),
                    .ins_whole => @memcpy(std.mem.asBytes(slot), v.blob),
                    else => return error.TestUnexpectedResult,
                }
            }
            try t.expectEqualDeep(if (dir == .undo) was else now, slot.*);
            try t.expectEqualSlices(u8, if (dir == .undo) c.here else c.after, chordsOf(s));
        }
        try t.expectEqual(@as(usize, 1), store.steps(scope, .undo));
    };

    // one that calls none leaves the number alone
    const quiet = try tabclip.copyTable(mem.allocator(), &swinst.defaultInstrument(), .wf, &CH);
    try t.expectEqual(@as(?u8, null), quiet.calls);
    var x = swinst.defaultInstrument();
    x.data[swinst.OFF_DEF_CHORD] = 9;
    try t.expectEqual(@as(u8, 9), (try tabclip.landTable(&x, .wf, &quiet)).inst.data[swinst.OFF_DEF_CHORD]);
}
