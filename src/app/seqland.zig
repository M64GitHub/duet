//! AN ORDERLIST EDIT LANDS (XXXIV.2b) — what the SWM SONG matrix writes
//! into a module's sequences, and which of its two histories takes it back.
//!
//! TWO KINDS OF GESTURE. `decide` + `land` write ONE track's list and
//! record it in that track's own `.swm_seq`. `planRow` + `repeatRow` write
//! a whole ROW, a list per track, and record it as ONE step in the
//! subtune's `.swm_rows`: a step that stood in one of the tracks' own
//! histories could only be taken back from there. DUPLICATE AS NEW
//! (`seqdup.zig`) is one of each, with its phrases linked to it (`take`).
//!
//! THE RULE THAT KEEPS THE TWO APART (`pick`): **a step is taken only if
//! every list it writes is exactly what that step left behind.** Asked
//! twice, because each half alone has a hole:
//!
//! - BY ORDER: nothing newer stands on any of those lists. (Bytes alone:
//!   repeat a row, change a phrase, change it back. The list reads like the
//!   row's again, and taking the row would strand the two edits on top.)
//! - BY BYTES: the list IS what the step left. (Order alone: a full history
//!   forgets its oldest step, and what is under it no longer fits.)
//!
//! For the order to mean anything each list has ONE line of steps, never a
//! branch: a new edit drops what was undone on the lists it writes, in both
//! histories, and with a dropped row what stood on that row (`branch`).
//!
//! Movy-free over a `*SwModule` and a `*Store`, so the tests below drive
//! the code the session runs and not a copy of it.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const swmod = duet.sid.swmod;
const undo = @import("undo.zig");
const testfiles = duet.sid.testfiles; // tests only
const seqedit = @import("ui/seqedit.zig");

const Mod = swmod.SwModule;
const Store = undo.Store;
const CAP = swmod.SEQ_CAP;

/// A bit per track.
pub const Tracks = u16;
comptime {
    std.debug.assert(swmod.MAX_TRACKS <= @bitSizeOf(Tracks));
}

fn bit(trk: usize) Tracks {
    return @as(Tracks, 1) << @intCast(trk);
}

pub fn listOf(sm: *const Mod, sub: usize, trk: usize) ?[]const u8 {
    const at = sub * sm.tracks() + trk;
    return if (at < sm.sequences.len) sm.sequences[at] else null;
}

pub fn ownScope(sub: usize, trk: usize) undo.Scope {
    return .{ .swm_seq = .{ .sub = @intCast(sub), .trk = @intCast(trk) } };
}

pub fn rowScope(sub: usize) undo.Scope {
    return .{ .swm_rows = @intCast(sub) };
}

// ------------------------------------------------------- one track's list

pub const Edit = struct {
    /// The list as it will be, in the caller's buffer.
    bytes: []const u8,
    /// Where the cursor goes with it; null = it stays.
    cursor_to: ?usize,
    /// Did it land on the row that ENDS the track? The receipt says so.
    was_end: bool,
};

pub const Verdict = union(enum) {
    /// Not an edit, or one that would change nothing.
    nothing,
    /// SID-Wizard's 126 bytes.
    full,
    edit: Edit,
};

/// What a reducer verdict makes of the list — ONE operation: insert is
/// "replace nothing", delete is "replace with nothing". Pure, so `^P` can
/// ask what a key would do before it offers the key's row.
pub fn decide(seq: []const u8, pos: usize, act: seqedit.Action, out: *[CAP]u8) Verdict {
    // WHICH ROW THE EDIT LANDS ON. Normally the cursor's — but past this
    // track's end the cursor stands on nothing (the matrix is ragged), and
    // the reducer has already decided the verb belongs to the row that ENDS
    // the track. Resolve there and take the cursor with it: an edit you
    // cannot see is an edit you cannot trust.
    const n = swmod.seqLen(seq);
    if (n == 0) return .nothing;
    var row = pos;
    var cursor_to: ?usize = null;
    if (row >= n) {
        row = n - 1;
        cursor_to = row;
    }
    const s = seqedit.entryAt(seq, row) orelse return .nothing;

    var enc: [2]u8 = undefined;
    var at = s.at;
    var old_len: usize = 0;
    var new: []const u8 = &.{};
    switch (act) {
        .set => |e| {
            old_len = s.len;
            new = swmod.encodeEntry(e, &enc);
        },
        .insert => |e| new = swmod.encodeEntry(e, &enc),
        // AFTER the entry, both of them: a jump to it keeps meaning it, so
        // the loop plays the new one too
        .insert_after, .repeat => |e| {
            at += @min(s.len, seq.len - s.at);
            new = swmod.encodeEntry(e, &enc);
            if (act == .insert_after) cursor_to = row + 1;
        },
        .delete => old_len = s.len,
        else => return .nothing,
    }
    // a write that changes nothing records nothing (the IT face's rule)
    if (old_len == new.len and at + old_len <= seq.len and
        std.mem.eql(u8, seq[at..][0..old_len], new)) return .nothing;
    return .{ .edit = .{
        .bytes = swmod.seqReplace(seq, at, old_len, new, out) orelse return .full,
        .cursor_to = cursor_to,
        .was_end = seqedit.atEnd(seq, row),
    } };
}

/// Publish it and record it. False = the list is not ours to write (a
/// foreign oversize one stays read-only).
pub fn land(sm: *Mod, store: *Store, sub: usize, trk: usize, e: Edit, run: u64) bool {
    const seq = listOf(sm, sub, trk) orelse return false;
    if (seq.len > CAP) return false;
    var was: [CAP]u8 = undefined;
    const before = was[0..seq.len];
    @memcpy(before, seq);
    if (!sm.setSeq(sub * sm.tracks() + trk, e.bytes)) return false;
    branch(store, sub, bit(trk), false);
    store.push(ownScope(sub, trk), .seq_all, .{ .blob = before }, .{ .blob = e.bytes }, run);
    return true;
}

// ----------------------------------------------------------- a whole row

/// A row once more, decided: every list that will carry it.
pub const Row = struct {
    row: usize = 0,
    /// The tracks that repeat it ...
    trks: Tracks = 0,
    /// ... those left as they are, because an END or a JUMP stands on this
    /// row or above it ...
    ended: Tracks = 0,
    /// ... and the first one that cannot take a byte more: then nothing
    /// lands at all.
    full: ?usize = null,
    lens: [swmod.MAX_TRACKS]usize = @splat(0),
    bufs: [swmod.MAX_TRACKS][CAP]u8 = undefined,

    pub fn lands(self: *const Row) bool {
        return self.trks != 0 and self.full == null;
    }
};

/// THE COPY GOES IN AFTER THE ROW, so a loop to this row plays both: a
/// jump keeps pointing at the entry it meant (`swmod.seqReplace`).
pub fn planRow(sm: *const Mod, sub: usize, row: usize, out: *Row) void {
    out.row = row;
    out.trks = 0;
    out.ended = 0;
    out.full = null;
    for (0..@min(sm.tracks(), swmod.MAX_TRACKS)) |t| {
        const seq = listOf(sm, sub, t) orelse continue;
        const s = rowEntry(seq, row) orelse {
            out.ended |= bit(t);
            continue;
        };
        const new = swmod.seqReplace(seq, s.at + s.len, 0, seq[s.at..][0..s.len], &out.bufs[t]) orelse {
            if (out.full == null) out.full = t;
            continue;
        };
        out.trks |= bit(t);
        out.lens[t] = new.len;
    }
}

/// The entry this track plays on that row; null = it has ended by then.
pub fn rowEntry(seq: []const u8, row: usize) ?swmod.SeqStep {
    var it = swmod.SeqIter{ .seq = seq };
    var n: usize = 0;
    while (it.next()) |s| : (n += 1) {
        // a foreign list can carry an end in the middle: the track never
        // walks past that one either
        if (seqedit.isTerminal(s.entry)) return null;
        if (n == row) return s;
    }
    return null;
}

/// All of it or none of it, as one step.
pub fn repeatRow(sm: *Mod, store: *Store, sub: usize, p: *const Row, run: u64) bool {
    if (!p.lands()) return false;
    store.closeRun(); // every press its own step
    landRow(sm, store, sub, p, run);
    store.closeRun();
    return true;
}

/// Every list of a row that lands (`p.lands()`), and the record of it.
pub fn landRow(sm: *Mod, store: *Store, sub: usize, p: *const Row, run: u64) void {
    var was: [undo.SeqLists.MAX]u8 = undefined;
    var now: [undo.SeqLists.MAX]u8 = undefined;
    var nw: usize = 0;
    var nn: usize = 0;
    // `seqReplace` grew each of these lists inside SEQ_MAX, so `setSeq`
    // takes every one: there is no half of a row
    for (0..swmod.MAX_TRACKS) |t| {
        if (p.trks & bit(t) == 0) continue;
        undo.SeqLists.pack(&was, &nw, t, listOf(sm, sub, t).?);
        const list = p.bufs[t][0..p.lens[t]];
        undo.SeqLists.pack(&now, &nn, t, list);
        const ok = sm.setSeq(sub * sm.tracks() + t, list);
        std.debug.assert(ok);
    }
    branch(store, sub, p.trks, true);
    store.push(
        rowScope(sub),
        .{ .seq_row = .{ .row = @intCast(@min(p.row, 0xFF)), .trks = p.trks } },
        .{ .blob = was[0..nw] },
        .{ .blob = now[0..nn] },
        run,
    );
}

/// The undo road: one side of a row step, back into every list it wrote.
/// False = one of them could not be written.
pub fn putRow(sm: *Mod, sub: usize, blob: []const u8) bool {
    var ok = true;
    var it = undo.SeqLists{ .bytes = blob };
    while (it.next()) |l| ok = sm.setSeq(sub * sm.tracks() + l.trk, l.seq) and ok;
    return ok;
}

// ------------------------------------------------------ the two histories

pub const Pick = union(enum) {
    /// Take the next step of this history.
    step: undo.Scope,
    /// A row is next, but this track has to go first. `by` = what made the
    /// row: repeated, or duplicated as new.
    first: struct { trk: usize, row: u8, by: undo.By },
    /// What the next step stood on has left a full history.
    gone,
    none,
};

const Fit = union(enum) {
    none,
    fits: u32, // its group: when it was made
    /// something else goes first: a track's own edit under a row ...
    trk: struct { trk: usize, row: u8, by: undo.By },
    /// ... or a row under a track's own edit
    row,
    gone,
};

/// WHICH HISTORY `^Z` (or `^Y`) TAKES A STEP FROM, standing on `trk`. When
/// a step of both would fit, the later one goes back first and the earlier
/// one forward. On a track the row wrote that is always the row; the choice
/// is only real on a track that had ended there.
pub fn pick(store: *const Store, sm: *const Mod, sub: usize, trk: usize, dir: undo.Dir) Pick {
    const r = rowFit(store, sm, sub, dir);
    const o = ownFit(store, sm, sub, trk, dir);
    if (r == .fits and o == .fits) {
        const row_goes = (r.fits > o.fits) == (dir == .undo);
        return .{ .step = if (row_goes) rowScope(sub) else ownScope(sub, trk) };
    }
    if (r == .fits) return .{ .step = rowScope(sub) };
    if (o == .fits) return .{ .step = ownScope(sub, trk) };
    if (r == .trk) return .{ .first = .{ .trk = r.trk.trk, .row = r.trk.row, .by = r.trk.by } };
    return if (r == .none and o == .none) .none else .gone;
}

/// THE STEP `^Z` (or `^Y`) TAKES ON ANY THING, with the rule above for the
/// lists in it. DUPLICATE AS NEW is one step for its phrases and the lists that
/// play them, so it can be asked from inside a copy, and the store counts one
/// line a thing: it does not know that two of them write the same list. Where
/// the rule says no, only the part under the cursor goes, and it says why.
pub fn take(store: *Store, sm: ?*const Mod, scope: undo.Scope, dir: undo.Dir) ?undo.Take {
    var what = store.next(scope, dir) orelse return null;
    if (what.whole and what.things > 1) if (sm) |m| if (listHeld(store, m, scope, what.group, dir)) |h| {
        what = .{ .group = what.group, .whole = false, .hold = h };
    };
    return store.takeAs(scope, dir, what);
}

/// What keeps the lists of this step where they are; null = nothing. The lists
/// of the line that was asked have been through `pick`.
fn listHeld(store: *const Store, sm: *const Mod, asked: undo.Scope, group: u32, dir: undo.Dir) ?undo.Hold {
    for (store.stacks.items) |st| {
        if (std.meta.eql(st.scope, asked)) continue;
        if ((next(store.view(st.scope), dir) orelse continue).group != group) continue;
        const sub, const fit = switch (st.scope) {
            .swm_rows => |sub| .{ @as(usize, sub), rowFit(store, sm, sub, dir) },
            .swm_seq => |q| .{ @as(usize, q.sub), ownFit(store, sm, q.sub, q.trk, dir) },
            else => continue,
        };
        return switch (fit) {
            .fits => continue,
            .trk => |x| .{ .scope = ownScope(sub, x.trk), .why = .covered },
            .row => .{ .scope = rowScope(sub), .why = .covered },
            .gone, .none => .{ .scope = st.scope, .why = .changed },
        };
    }
    return null;
}

/// The history `^U` shows: the one `^Z` would use, else the one `^Y` would.
pub fn shown(store: *const Store, sm: *const Mod, sub: usize, trk: usize) undo.Scope {
    for ([_]undo.Dir{ .undo, .redo }) |dir| switch (pick(store, sm, sub, trk, dir)) {
        .step => |scope| return scope,
        .first => return rowScope(sub),
        .gone, .none => {},
    };
    return ownScope(sub, trk);
}

fn next(v: undo.View, dir: undo.Dir) ?undo.Record {
    return switch (dir) {
        .undo => if (v.cursor > 0) v.recs[v.cursor - 1] else null,
        .redo => if (v.cursor < v.recs.len) v.recs[v.cursor] else null,
    };
}

/// Does `a` have to go before `b`, walking that way?
fn goesFirst(a: undo.Record, b: undo.Record, dir: undo.Dir) bool {
    return if (dir == .undo) a.group > b.group else a.group < b.group;
}

fn tracksOf(r: undo.Record) Tracks {
    return if (r.addr == .seq_row) r.addr.seq_row.trks else 0;
}

fn blobOf(r: undo.Record, dir: undo.Dir) []const u8 {
    const v = if (dir == .undo) r.after else r.before;
    return if (v == .blob) v.blob else &.{};
}

fn stands(sm: *const Mod, sub: usize, trk: usize, bytes: []const u8) bool {
    return std.mem.eql(u8, listOf(sm, sub, trk) orelse return false, bytes);
}

fn rowFit(store: *const Store, sm: *const Mod, sub: usize, dir: undo.Dir) Fit {
    const r = next(store.view(rowScope(sub)), dir) orelse return .none;
    var gone = false;
    var it = undo.SeqLists{ .bytes = blobOf(r, dir) };
    while (it.next()) |l| {
        if (next(store.view(ownScope(sub, l.trk)), dir)) |e| if (goesFirst(e, r, dir))
            return .{ .trk = .{ .trk = l.trk, .row = r.addr.seq_row.row, .by = r.by } };
        if (!stands(sm, sub, l.trk, l.seq)) gone = true;
    }
    return if (gone) .gone else .{ .fits = r.group };
}

fn ownFit(store: *const Store, sm: *const Mod, sub: usize, trk: usize, dir: undo.Dir) Fit {
    const e = next(store.view(ownScope(sub, trk)), dir) orelse return .none;
    const v = store.view(rowScope(sub));
    const waiting = if (dir == .undo) v.recs[0..v.cursor] else v.recs[v.cursor..];
    for (waiting) |r|
        if (tracksOf(r) & bit(trk) != 0 and goesFirst(r, e, dir)) return .row;
    return if (stands(sm, sub, trk, blobOf(e, dir))) .{ .fits = e.group } else .gone;
}

/// A new edit writes these lists: what was undone on them is gone, in both
/// histories. A row that goes takes along what was done on top of it on its
/// OTHER tracks, because those edits stood on lists that will never be
/// there again. `is_row`: the edit is a row itself, and its own history
/// drops all it had undone.
fn branch(store: *Store, sub: usize, trks: Tracks, is_row: bool) void {
    const v = store.view(rowScope(sub));
    var i = v.cursor;
    while (!is_row and i < v.recs.len and tracksOf(v.recs[i]) & trks == 0) i += 1;
    for (v.recs[i..]) |r| for (0..swmod.MAX_TRACKS) |t| {
        if (tracksOf(r) & bit(t) == 0) continue;
        const o = store.view(ownScope(sub, t));
        var k = o.cursor;
        while (k < o.recs.len and o.recs[k].group < r.group) k += 1;
        store.dropRedoFrom(ownScope(sub, t), k);
    };
    store.dropRedoFrom(rowScope(sub), i);
    for (0..swmod.MAX_TRACKS) |t| {
        if (trks & bit(t) != 0) store.dropRedo(ownScope(sub, t));
    }
}

// ------------------------------------------------------------------ tests

const t_ = std.testing;

/// A module whose first subtune has these lists.
const Bench = struct {
    sm: *Mod,
    store: Store,
    /// What `^Z` on this track says, the way main asks.
    fn init(chips: usize, seqs: []const []const u8) !Bench {
        const sm = try swmod.createTemplate(t_.allocator, chips);
        for (seqs, 0..) |l, i| try t_.expect(sm.setSeq(i, l));
        return .{ .sm = sm, .store = Store.init(t_.allocator) };
    }
    fn deinit(self: *Bench) void {
        self.store.deinit();
        self.sm.deinit();
    }
    fn lists(self: *const Bench, want: []const []const u8) !void {
        for (want, 0..) |w, i| try t_.expectEqualSlices(u8, w, self.sm.sequences[i]);
    }
    fn key(self: *Bench, trk: usize, pos: usize, k: seqedit.Key) !void {
        try t_.expect(self.tryKey(trk, pos, k));
    }
    fn tryKey(self: *Bench, trk: usize, pos: usize, k: seqedit.Key) bool {
        const seq = listOf(self.sm, 0, trk).?;
        const act = seqedit.key(seq, pos, .{
            .n_entries = swmod.seqLen(seq),
            .max_pattern = 9,
            .next_unused = 8,
        }, k);
        var out: [CAP]u8 = undefined;
        self.store.closeRun(); // the cursor came from somewhere else
        return switch (decide(seq, pos, act, &out)) {
            .edit => |e| land(self.sm, &self.store, 0, trk, e, pos),
            else => false,
        };
    }
    fn row(self: *Bench, pos: usize) Row {
        var p = Row{};
        planRow(self.sm, 0, pos, &p);
        _ = repeatRow(self.sm, &self.store, 0, &p, pos);
        return p;
    }
    fn walk(self: *Bench, trk: usize, dir: undo.Dir) Pick {
        const p = pick(&self.store, self.sm, 0, trk, dir);
        if (p != .step) return p;
        self.store.closeRun();
        const recs = self.store.step(p.step, dir).?;
        const v = if (dir == .undo) recs[0].before else recs[0].after;
        switch (p.step) {
            .swm_rows => |sub| std.debug.assert(putRow(self.sm, sub, v.blob)),
            .swm_seq => |s| _ = self.sm.setSeq(s.trk, v.blob),
            else => unreachable,
        }
        return p;
    }
};

test "XXXIV.2b: a row once more on three live tracks, whatever stands in it" {
    // a phrase, a transpose, a separator: each track repeats its own entry
    var b = try Bench.init(1, &.{ &.{ 1, 2, 0xFE }, &.{ 3, 0x92, 0xFE }, &.{ 4, 0xF3, 0xFE } });
    defer b.deinit();
    const p = b.row(1);
    try t_.expectEqual(@as(Tracks, 0b111), p.trks);
    try t_.expectEqual(@as(Tracks, 0), p.ended);
    try b.lists(&.{ &.{ 1, 2, 2, 0xFE }, &.{ 3, 0x92, 0x92, 0xFE }, &.{ 4, 0xF3, 0xF3, 0xFE } });
    // one ^Z, from any track, takes it from all three
    try t_.expect(b.walk(2, .undo) == .step);
    try b.lists(&.{ &.{ 1, 2, 0xFE }, &.{ 3, 0x92, 0xFE }, &.{ 4, 0xF3, 0xFE } });
    try t_.expect(b.walk(0, .undo) == .none);
    try t_.expect(b.walk(1, .redo) == .step);
    try b.lists(&.{ &.{ 1, 2, 2, 0xFE }, &.{ 3, 0x92, 0x92, 0xFE }, &.{ 4, 0xF3, 0xF3, 0xFE } });
}

test "XXXIV.2b: a track that has ended stays as it is, and with none left nothing lands" {
    // track 2 ends ON row 2, track 3 above it (a jump), and a foreign list
    // that goes on behind its jump has ended there too
    const jump = [_]u8{ 4, 0xFF, 0x00, 5, 6, 0xFE };
    var b = try Bench.init(1, &.{ &.{ 1, 2, 3, 0xFE }, &.{ 4, 5, 0xFE }, &jump });
    defer b.deinit();
    const p = b.row(2);
    try t_.expectEqual(@as(Tracks, 0b001), p.trks);
    try t_.expectEqual(@as(Tracks, 0b110), p.ended);
    try b.lists(&.{ &.{ 1, 2, 3, 3, 0xFE }, &.{ 4, 5, 0xFE }, &jump });
    // the row that ends the last one, and every row below it
    for ([_]usize{ 4, 5, 90 }) |row| {
        const q = b.row(row);
        try t_.expect(!q.lands());
        try t_.expectEqual(@as(Tracks, 0b111), q.ended);
    }
    try t_.expectEqual(@as(usize, 1), b.store.steps(rowScope(0), .undo));
}

test "XXXIV.2b: a loop to the row plays both, before it stays, after it follows" {
    // row 1 repeats. Loops to byte 1 (this row), 0 (before), 2 (after), and
    // a subtune jump, which names no row at all
    for ([_][2]u8{ .{ 1, 1 }, .{ 0, 0 }, .{ 2, 3 }, .{ 0x81, 0x81 } }) |j| {
        var b = try Bench.init(1, &.{ &.{ 1, 2, 3, 0xFF, j[0] }, &.{ 5, 0xFE }, &.{ 6, 0xFE } });
        defer b.deinit();
        _ = b.row(1);
        try b.lists(&.{&.{ 1, 2, 2, 3, 0xFF, j[1] }});
        // ... and so does `n`, on its own track (m64, s185)
        try t_.expect(b.walk(0, .undo) == .step);
        try b.key(0, 1, .insert);
        try b.lists(&.{ &.{ 1, 2, 2, 3, 0xFF, j[1] }, &.{ 5, 0xFE }, &.{ 6, 0xFE } });
        try t_.expect(b.walk(0, .undo) == .step);
        try b.lists(&.{&.{ 1, 2, 3, 0xFF, j[0] }});
    }
    // the case he met: the top row of a tune that loops as a whole
    var b = try Bench.init(1, &.{ &.{ 1, 2, 0xFF, 0 }, &.{ 5, 0xFE }, &.{ 6, 0xFE } });
    defer b.deinit();
    for (0..2) |_| try b.key(0, 0, .insert);
    try b.lists(&.{&.{ 1, 1, 1, 2, 0xFF, 0 }});
}

/// A list as entries, each jump by the ROW it means: what a repeat does to it
/// said without a byte offset, so the check below shares nothing with
/// `swmod.seqReplace`.
fn model(seq: []const u8, a: std.mem.Allocator) !std.ArrayList(swmod.SeqEntry) {
    var out: std.ArrayList(swmod.SeqEntry) = .{};
    var it = swmod.SeqIter{ .seq = seq };
    while (it.next()) |s| try out.append(a, swmod.displayEntry(seq, s.entry));
    return out;
}

/// What a walk over tunes saw: its rows, and in how many of them a track had
/// ended beside live ones.
const Rows = struct { all: usize = 0, stopped: usize = 0 };

fn everyRowAgainstTheModel(set: testfiles.Set) !Rows {
    const a = t_.allocator;
    var walk = try set.open(a);
    defer walk.close();
    var seen = Rows{};
    while (try walk.next()) |f| {
        const bytes = f.bytes;
        defer a.free(bytes);
        const sm = try swmod.load(a, bytes);
        defer sm.deinit();
        for (0..sm.subtuneCount()) |sub| {
            var len: usize = 0;
            for (0..sm.tracks()) |t| len = @max(len, swmod.seqLen(listOf(sm, sub, t).?));
            for (0..len) |row| {
                var p = Row{};
                planRow(sm, sub, row, &p);
                seen.all += 1;
                if (p.ended != 0 and p.trks != 0) seen.stopped += 1;
                for (0..sm.tracks()) |t| {
                    const seq = listOf(sm, sub, t).?;
                    var m = try model(seq, a);
                    defer m.deinit(a);
                    var ended = row >= m.items.len;
                    if (!ended) for (m.items[0 .. row + 1]) |e| {
                        if (seqedit.isTerminal(e)) ended = true;
                    };
                    try t_.expectEqual(ended, p.ended & bit(t) != 0);
                    if (ended) continue;
                    if (p.trks & bit(t) == 0) { // no room: 126 bytes and over
                        try t_.expect(seq.len >= swmod.SEQ_MAX);
                        continue;
                    }
                    for (m.items) |*e| switch (e.*) {
                        .jump => |to| if (to & 0x80 == 0 and to > row) {
                            e.* = .{ .jump = to + 1 };
                        },
                        else => {},
                    };
                    // a real copy: the compiler elides a `const` one, and
                    // `insert` would read the slot it has just shifted away
                    var again = m.items[row];
                    _ = &again;
                    try m.insert(a, row + 1, again);
                    // `n` on this track alone is the same edit, and the cursor stays
                    var out: [CAP]u8 = undefined;
                    const n = decide(seq, row, seqedit.key(seq, row, .{ .n_entries = swmod.seqLen(seq) }, .insert), &out);
                    try t_.expectEqualSlices(u8, p.bufs[t][0..p.lens[t]], n.edit.bytes);
                    try t_.expectEqual(null, n.edit.cursor_to);
                    var now = try model(p.bufs[t][0..p.lens[t]], a);
                    defer now.deinit(a);
                    t_.expectEqualSlices(swmod.SeqEntry, m.items, now.items) catch |e| {
                        std.debug.print("{s}: subtune {d}, track {d}, row {d}: {x} > {x}\n", .{ f.name, sub + 1, t + 1, row, seq, p.bufs[t][0..p.lens[t]] });
                        return e;
                    };
                }
            }
        }
    }
    return seen;
}

test "XXXIV.2b: every row of every tune, against a model of its own" {
    for ([_]testfiles.Set{ testfiles.NAMED_TUNES, testfiles.M64_TUNES }) |set| _ = try everyRowAgainstTheModel(set);
}

test "XXXIV.2b: the same over all 70 of SID-Wizard's example tunes" {
    try t_.expectEqual(Rows{ .all = 2583, .stopped = 61 }, try everyRowAgainstTheModel(testfiles.ALL_TUNES));
}

test "XXXIV.2b: one full list and nothing changes, the plan names the track" {
    var long: [swmod.SEQ_MAX]u8 = @splat(1);
    long[long.len - 1] = 0xFE;
    var b = try Bench.init(1, &.{ &.{ 1, 2, 0xFE }, &long, &.{ 4, 5, 0xFE } });
    defer b.deinit();
    const p = b.row(0);
    try t_.expectEqual(@as(?usize, 1), p.full);
    try t_.expect(!p.lands());
    try b.lists(&.{ &.{ 1, 2, 0xFE }, &long, &.{ 4, 5, 0xFE } });
    try t_.expectEqual(@as(usize, 0), b.store.view(rowScope(0)).recs.len);
    // the full one ended above this row: then it is not in the way
    long[0] = 0xFE;
    try t_.expect(b.sm.setSeq(1, &long));
    try t_.expectEqual(@as(Tracks, 0b101), b.row(0).trks);
}

test "XXXIV.2b: six tracks and twelve, every one of them" {
    for ([_]usize{ 2, 3, 4 }) |chips| {
        var b = try Bench.init(chips, &.{});
        defer b.deinit();
        const n = b.sm.tracks();
        try t_.expectEqual(n, chips * swmod.VOICES);
        const p = b.row(0); // the template: phrase n+1, then the END
        try t_.expectEqual(n, @popCount(p.trks));
        for (0..n) |i| {
            const e: u8 = @intCast(i + 1);
            try t_.expectEqualSlices(u8, &.{ e, e, 0xFE }, b.sm.sequences[i]);
        }
        try t_.expect(b.walk(n - 1, .undo) == .step);
        for (0..n) |i| try t_.expectEqualSlices(u8, &.{ @intCast(i + 1), 0xFE }, b.sm.sequences[i]);
    }
}

test "XXXIV.2b: an edit on top of the row goes first, and the pick names its track" {
    var b = try Bench.init(1, &.{ &.{ 1, 2, 0xFE }, &.{ 3, 4, 0xFE }, &.{ 5, 6, 0xFE } });
    defer b.deinit();
    try b.key(1, 0, .{ .char = '9' }); // an older edit on track 2
    _ = b.row(1);
    try b.key(0, 0, .{ .char = '7' });
    const now = [_][]const u8{ &.{ 7, 2, 2, 0xFE }, &.{ 9, 4, 4, 0xFE }, &.{ 5, 6, 6, 0xFE } };
    // from track 2: neither its own edit (under the row) nor the row (under
    // track 1's edit) - nothing moves and the message has a track to name
    for (1..3) |trk| {
        const p = b.walk(trk, .undo);
        try t_.expectEqual(@as(usize, 0), p.first.trk);
        try t_.expectEqual(@as(u8, 1), p.first.row);
        try t_.expectEqual(rowScope(0), shown(&b.store, b.sm, 0, trk));
    }
    try b.lists(&now);
    // on track 1 its own edit is next, then the row from anywhere, then
    // track 2's own
    try t_.expectEqual(ownScope(0, 0), shown(&b.store, b.sm, 0, 0));
    try t_.expectEqual(ownScope(0, 0), b.walk(0, .undo).step);
    try t_.expectEqual(rowScope(0), b.walk(2, .undo).step);
    try t_.expectEqual(ownScope(0, 1), b.walk(1, .undo).step);
    try b.lists(&.{ &.{ 1, 2, 0xFE }, &.{ 3, 4, 0xFE }, &.{ 5, 6, 0xFE } });
    // ... and forward the same way round: the row waits for track 2
    const f = b.walk(0, .redo);
    try t_.expectEqual(@as(usize, 1), f.first.trk);
    try t_.expectEqual(ownScope(0, 1), b.walk(1, .redo).step);
    try t_.expectEqual(rowScope(0), b.walk(0, .redo).step);
    try t_.expectEqual(ownScope(0, 0), b.walk(0, .redo).step);
    try b.lists(&now);
}

test "XXXIV.2b: a phrase changed and changed back still stands on the row" {
    var b = try Bench.init(1, &.{ &.{ 1, 2, 0xFE }, &.{ 3, 4, 0xFE }, &.{ 5, 6, 0xFE } });
    defer b.deinit();
    _ = b.row(1);
    try b.key(0, 0, .{ .adjust = 1 });
    try b.key(0, 0, .{ .adjust = -1 });
    // the bytes are the row's again, and the row still may not go
    try t_.expect(b.walk(1, .undo) == .first);
    for (0..2) |_| try t_.expectEqual(ownScope(0, 0), b.walk(0, .undo).step);
    try t_.expectEqual(rowScope(0), b.walk(1, .undo).step);
    try b.lists(&.{ &.{ 1, 2, 0xFE }, &.{ 3, 4, 0xFE }, &.{ 5, 6, 0xFE } });
}

test "XXXIV.2b: on a track the row did not write, the later step goes first" {
    var b = try Bench.init(1, &.{ &.{ 1, 0xFE }, &.{ 3, 4, 0xFE }, &.{ 5, 6, 0xFE } });
    defer b.deinit();
    _ = b.row(1); // track 1 has ended there
    try b.key(0, 0, .{ .char = '7' });
    try t_.expectEqual(ownScope(0, 0), b.walk(0, .undo).step);
    try t_.expectEqual(rowScope(0), b.walk(0, .undo).step);
    try t_.expectEqual(rowScope(0), b.walk(0, .redo).step);
    try t_.expectEqual(ownScope(0, 0), b.walk(0, .redo).step);
}

test "XXXIV.2b: a new edit drops the undone row and what stood on it, nothing else" {
    var b = try Bench.init(1, &.{ &.{ 1, 2, 0xFE }, &.{ 3, 4, 0xFE }, &.{ 5, 6, 0xFE } });
    defer b.deinit();
    try b.key(1, 0, .{ .char = '8' }); // before the row
    _ = b.row(1);
    try b.key(1, 0, .{ .char = '9' }); // on top of it
    for (0..3) |_| try t_.expect(b.walk(1, .undo) == .step);
    try b.key(0, 0, .{ .char = '7' }); // track 1 goes another way
    try t_.expectEqual(@as(usize, 0), b.store.steps(rowScope(0), .redo));
    // track 2 keeps the one that came before the row
    try t_.expectEqual(@as(usize, 1), b.store.steps(ownScope(0, 1), .redo));
    try t_.expectEqual(ownScope(0, 1), b.walk(1, .redo).step);
    try b.lists(&.{ &.{ 7, 2, 0xFE }, &.{ 8, 4, 0xFE }, &.{ 5, 6, 0xFE } });
    try t_.expect(b.walk(1, .redo) == .none);
}

/// What the random walk knows about a step, beside the store: every list
/// before it and after it, so a step can be checked against the day it was
/// made and not against the record it came from.
const Shot = struct {
    group: u32,
    trks: Tracks,
    was: [6]List,
    now: [6]List,

    const List = struct {
        n: usize = 0,
        b: [CAP]u8 = undefined,
        fn of(s: []const u8) List {
            var l = List{ .n = s.len };
            @memcpy(l.b[0..s.len], s);
            return l;
        }
        fn is(self: *const List, s: []const u8) bool {
            return std.mem.eql(u8, self.b[0..self.n], s);
        }
    };
};

test "XXXIV.2b: edits, rows, ^Z and ^Y at random - no edit is lost, and all of it goes back" {
    var prng = std.Random.DefaultPrng.init(0x2B_1983);
    const rnd = prng.random();
    var total: usize = 0;
    var rows: usize = 0;
    var held: usize = 0; // a press that named another track
    var clean: usize = 0; // the store said "this is the saved song"

    for (0..60) |round| {
        const chips: usize = 1 + round % 2;
        // short lists and three phrases: the same bytes come round again all
        // the time, which is where a rule about bytes alone goes wrong
        var b = try Bench.init(chips, &.{ &.{ 1, 2, 0xFF, 0 }, &.{ 1, 0xFE }, &.{ 2, 0xF1, 3, 0xFF, 1 } });
        defer b.deinit();
        const n = b.sm.tracks();
        var first: [6]Shot.List = undefined;
        for (0..n) |i| first[i] = Shot.List.of(b.sm.sequences[i]);

        var log: std.ArrayList(Shot) = .{};
        defer log.deinit(t_.allocator);
        var done: usize = 0; // steps that stand, as the presses count them

        // XXXIV.2c: two histories write these lists, and the song is the
        // saved one only when both stand where they stood
        var saved = first;

        const presses: usize = 100;
        for (0..presses) |press| {
            if (b.store.isClean()) {
                clean += 1;
                for (0..n) |i| try t_.expect(saved[i].is(b.sm.sequences[i]));
            }
            if (press % 13 == 12) {
                b.store.markSaved();
                for (0..n) |i| saved[i] = Shot.List.of(b.sm.sequences[i]);
            }
            total += 1;
            const trk = rnd.uintLessThan(usize, n);
            var was: [6]Shot.List = undefined;
            for (0..n) |i| was[i] = Shot.List.of(b.sm.sequences[i]);
            const pos = rnd.uintLessThan(usize, 6);
            const what = rnd.uintLessThan(usize, 10);
            if (what < 5) {
                const landed = if (what == 0) b.row(pos).lands() else b.tryKey(trk, pos, switch (what) {
                    1 => .insert,
                    2 => .delete,
                    3 => .{ .adjust = if (rnd.boolean()) 1 else -1 },
                    else => .{ .char = "123tvs+ju-"[rnd.uintLessThan(usize, 10)] },
                });
                if (!landed) {
                    for (0..n) |i| try t_.expect(was[i].is(b.sm.sequences[i]));
                    continue;
                }
                done += 1;
                rows += @intFromBool(what == 0);
                var s = Shot{ .group = b.store.group_seq, .trks = 0, .was = was, .now = undefined };
                for (0..n) |i| {
                    s.now[i] = Shot.List.of(b.sm.sequences[i]);
                    if (!was[i].is(b.sm.sequences[i])) s.trks |= bit(i);
                }
                try log.append(t_.allocator, s);
                continue;
            }
            const dir: undo.Dir = if (what < 8) .undo else .redo;
            const p = pick(&b.store, b.sm, 0, trk, dir);
            const g = if (p == .step) next(b.store.view(p.step), dir).?.group else 0;
            _ = b.walk(trk, dir);
            switch (p) {
                .step => {
                    // it is the step of that day: its lists were what it left,
                    // are what it found, and no other list moved
                    const s = for (log.items) |*x| {
                        if (x.group == g) break x;
                    } else return error.TestUnexpectedResult;
                    for (0..n) |i| {
                        const from = if (dir == .undo) &s.now[i] else &s.was[i];
                        const to = if (dir == .undo) &s.was[i] else &s.now[i];
                        if (s.trks & bit(i) != 0) {
                            try t_.expect(from.is(was[i].b[0..was[i].n]));
                            try t_.expect(to.is(b.sm.sequences[i]));
                        } else try t_.expect(was[i].is(b.sm.sequences[i]));
                    }
                    if (dir == .undo) done -= 1 else done += 1;
                },
                .first => |f| {
                    held += 1;
                    for (0..n) |i| try t_.expect(was[i].is(b.sm.sequences[i]));
                    // the track it names CAN go, now
                    try t_.expect(pick(&b.store, b.sm, 0, f.trk, dir) == .step);
                },
                .none => for (0..n) |i| try t_.expect(was[i].is(b.sm.sequences[i])),
                .gone => return error.TestUnexpectedResult, // 100 presses fill no history
            }
        }

        // UNDO EVERYTHING, on whatever track the hand is: exactly the steps
        // that stood, and then the first bytes. Then all of it forward again.
        var last: [6]Shot.List = undefined;
        for (0..n) |i| last[i] = Shot.List.of(b.sm.sequences[i]);
        for ([_]undo.Dir{ .undo, .redo }) |dir| {
            // what was undone before the walk belongs to the way back only
            var ahead = b.store.steps(rowScope(0), .redo);
            for (0..n) |i| ahead += b.store.steps(ownScope(0, i), .redo);
            var went: usize = 0;
            var quiet: usize = 0;
            var trk = rnd.uintLessThan(usize, n);
            while (quiet < n) {
                if (b.walk(trk, dir) == .step) {
                    went += 1;
                    quiet = 0;
                } else {
                    quiet += 1;
                    trk = (trk + 1) % n;
                }
            }
            if (dir == .undo) {
                try t_.expectEqual(done, went);
                for (0..n) |i| try t_.expect(first[i].is(b.sm.sequences[i]));
            } else {
                // forward goes at least to where the walk began, and to the
                // end of what is there: nothing is left hanging
                try t_.expectEqual(ahead, went);
                try t_.expect(went >= done);
                if (went == done) for (0..n) |i| try t_.expect(last[i].is(b.sm.sequences[i]));
            }
        }
    }
    try t_.expectEqual(@as(usize, 6000), total);
    // the walk was where it hurts, not beside it
    try t_.expect(rows > 200);
    try t_.expect(held > 100);
    try t_.expect(clean > 500);
}

test "XXXIV.2b: a full history forgets its oldest step, and never takes a wrong one" {
    var b = try Bench.init(1, &.{ &.{ 1, 2, 0xFE }, &.{ 3, 4, 0xFE }, &.{ 5, 6, 0xFE } });
    defer b.deinit();
    _ = b.row(1);
    for (0..undo.CAP_RECORDS + 1) |i|
        try b.key(0, 0, .{ .adjust = if (i % 9 < 8) 1 else -10 });
    while (b.walk(0, .undo) == .step) {}
    // track 1's first edit is out of reach, so the row under it is too
    try t_.expect(b.walk(0, .undo) == .gone);
    try t_.expect(b.walk(1, .undo) == .gone);
    try t_.expectEqualSlices(u8, &.{ 3, 4, 4, 0xFE }, b.sm.sequences[1]);
}
