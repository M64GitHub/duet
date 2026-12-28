//! DUPLICATE AS NEW ON SWM SONG (XXXV.6) — the entry under the cursor once
//! more, right below it, with every phrase in it as a copy under a number of
//! its own: a variation of what is there takes one key.
//!
//! `^D` takes the whole row, `ALT+D` the one voice under the cursor. A voice
//! that has ended by that row is left as it is, a seq-FX is repeated as it is,
//! and a phrase that two voices share becomes ONE copy that both play, as the
//! original is.
//!
//! A FREE NUMBER is the lowest one that is blank AND that no list of ANY
//! subtune names: an empty phrase somebody has placed is a rest in his tune,
//! and one nobody plays can still hold notes.
//!
//! IT IS ONE STEP over the phrases it filled and the lists that play them: the
//! row's in `.swm_rows`, the one voice's in that track's own line, for `^Z` is
//! per track there (`seqland`). The phrases stand before a list names them and
//! go back after it has let go, so the tune may play all the while.
//!
//! `plan` and `land` know a `*Song` and a `*Store` and no screen, like
//! `stepland` and `seqland`, so the tests drive the code the session runs.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const swmod = duet.sid.swmod;
const Song = duet.song.Song;
const undo = @import("undo.zig");
const seqland = @import("seqland.zig");
const stepland = @import("stepland.zig");
const testfiles = duet.sid.testfiles; // tests only
const hud = @import("ui/hud.zig");
const swmsongview = @import("ui/swmsongview.zig");

const Mod = swmod.SwModule;
const Store = undo.Store;

/// Why nothing is duplicated: each of these is a sentence for the user.
pub const No = union(enum) {
    /// Every track that was asked has ended by this row.
    ended,
    /// There are entries, and none of them is a phrase.
    no_phrase,
    /// This track's list has no byte left.
    full: usize,
    /// So many numbers are free, and the row needs `n`.
    numbers: usize,
    /// A foreign phrase of a length no phrase of ours can have.
    odd: u8,
};

pub const Dup = struct {
    /// The lists as they will be (for one voice: that one).
    row: seqland.Row = .{},
    /// The copies to make, phrase numbers: `to[i]` is `from[i]` as new.
    from: [swmod.MAX_TRACKS]u8 = @splat(0),
    to: [swmod.MAX_TRACKS]u8 = @splat(0),
    n: usize = 0,
    /// The voice it is for; null = the whole row.
    only: ?usize = null,
    /// null = it lands.
    no: ?No = .ended,
};

/// What the key would do, and nothing written: `^P` asks it for its rows.
pub fn plan(sm: *const Mod, sub: usize, row: usize, only: ?usize, out: *Dup) void {
    out.* = .{ .only = only };
    out.row.row = row;
    var free: [swmod.MAX_TRACKS]u8 = undefined;
    const n_free = freePhrases(sm, &free);
    var odd: ?u8 = null;
    for (0..@min(sm.tracks(), swmod.MAX_TRACKS)) |t| {
        if (only) |o| if (o != t) continue;
        const seq = seqland.listOf(sm, sub, t) orelse continue;
        const s = seqland.rowEntry(seq, row) orelse {
            out.row.ended |= bit(t);
            continue;
        };
        var copy: [1]u8 = undefined;
        var entry: []const u8 = seq[s.at..][0..s.len];
        if (s.entry == .pattern) {
            const p = s.entry.pattern;
            const i = std.mem.indexOfScalar(u8, out.from[0..out.n], p) orelse blk: {
                out.from[out.n] = p;
                if (out.n < n_free) out.to[out.n] = free[out.n];
                if (p > sm.patterns.len or !copies(&sm.patterns[p - 1])) odd = odd orelse p;
                out.n += 1;
                break :blk out.n - 1;
            };
            copy[0] = out.to[i];
            entry = &copy;
        }
        const new = swmod.seqReplace(seq, s.at + s.len, 0, entry, &out.row.bufs[t]) orelse {
            if (out.row.full == null) out.row.full = t;
            continue;
        };
        out.row.trks |= bit(t);
        out.row.lens[t] = new.len;
    }
    out.no = if (out.row.trks == 0 and out.row.full == null)
        .ended
    else if (out.n == 0)
        .no_phrase
    else if (out.row.full) |t|
        .{ .full = t }
    else if (odd) |p|
        .{ .odd = p }
    else if (out.n > n_free)
        .{ .numbers = n_free }
    else
        null;
}

fn bit(trk: usize) seqland.Tracks {
    return @as(seqland.Tracks, 1) << @intCast(trk);
}

/// 1 to 248 rows: what `setPatternRows` takes, on either side.
fn copies(p: *const swmod.Pattern) bool {
    return p.len() > 0 and p.len() <= swmod.ROWS_CAP;
}

/// The free numbers, lowest first, as many as a row can need.
fn freePhrases(sm: *const Mod, out: *[swmod.MAX_TRACKS]u8) usize {
    var placed: [swmod.PATTERNS_CAP + 1]bool = @splat(false);
    for (sm.sequences) |seq| {
        var it = swmod.SeqIter{ .seq = seq };
        while (it.next()) |s| if (s.entry == .pattern) {
            placed[s.entry.pattern] = true;
        };
    }
    var n: usize = 0;
    // (`usize` said out loud: `@min` answers in the smallest type that holds it)
    const last: usize = @min(sm.patterns.len, swmod.PATTERNS_CAP);
    for (1..last + 1) |p| {
        if (n == out.len) break;
        if (placed[p] or !sm.patternIsBlank(p - 1) or !copies(&sm.patterns[p - 1])) continue;
        out[n] = @intCast(p);
        n += 1;
    }
    return n;
}

/// All of it or none of it, as one step. False = the plan says no, or there is
/// no memory, and nothing has moved.
pub fn land(s: *Song, store: *Store, sub: usize, d: *const Dup, run: u64) bool {
    const sm = s.sw_module orelse return false;
    if (d.no != null) return false;
    // rows for all of them first. A phrase nobody has typed in goes back to
    // that, and not to an empty one the file would count
    var was: [swmod.MAX_TRACKS]?usize = undefined;
    for (d.to[0..d.n], 0..) |to, i| {
        const pat = &sm.patterns[to - 1];
        was[i] = if (pat.live()) null else pat.len();
        if (sm.materializePattern(to - 1)) continue;
        for (d.to[0..i], was[0..i]) |t, w| if (w) |len| {
            _ = sm.releasePattern(t - 1, len);
        };
        return false;
    }

    store.closeRun();
    store.beginGesture(.dup);
    defer store.closeRun();
    defer store.endGroup();
    for (d.from[0..d.n], d.to[0..d.n], was[0..d.n]) |from, to, untouched| {
        var bbuf: [swmod.ROWS_CAP * 4]u8 = undefined;
        var abuf: [swmod.ROWS_CAP * 4]u8 = undefined;
        const pat = &sm.patterns[to - 1];
        const before: undo.Value = if (untouched) |len|
            .{ .word = @intCast(len) }
        else
            .{ .blob = stepland.packSwRows(pat.rows_data, &bbuf) };
        const ok = sm.setPatternRows(to - 1, sm.patterns[from - 1].rows_data);
        std.debug.assert(ok); // the plan has asked for both lengths
        store.push(.{ .swm_pattern = to - 1 }, .{ .sw_pat_dup = from - 1 }, before, .{
            .blob = stepland.packSwRows(pat.rows_data, &abuf),
        }, run);
    }
    if (d.only) |t| {
        const ok = seqland.land(sm, store, sub, t, .{
            .bytes = d.row.bufs[t][0..d.row.lens[t]],
            .cursor_to = null,
            .was_end = false,
        }, run);
        std.debug.assert(ok);
    } else seqland.landRow(sm, store, sub, &d.row, run);
    return true;
}

/// What a status message has in a window of 80 columns.
const ROOM = hud.statusRoom(80);

pub const Said = struct {
    text: []const u8,
    /// The tune has just left SID-Wizard behind.
    past: bool = false,
};

/// THE RECEIPT: the copies by name, or how many they are where the names do not
/// fit. `had` = the tune's phrases before (`patternCount`): the one time it
/// grows past what SID-Wizard holds, that is the news.
pub fn receipt(sm: *const Mod, d: *const Dup, had: usize, buf: *[120]u8) Said {
    var w = std.Io.Writer.fixed(buf);
    var lb: [8]u8 = undefined;
    const row = d.row.row;
    const cap = sm.layout.maxPhrases();
    const has = sm.patternCount();
    if (had <= cap and has > cap) {
        if (d.only == null)
            w.print("ROW {X:0>2} as new", .{row + 1}) catch {}
        else
            w.print("{X:0>2} copies {X:0>2}", .{ d.to[0], d.from[0] }) catch {};
        w.print(": {d} phrases. It plays here, SID-Wizard takes only {d}", .{ has, cap }) catch {};
        return .{ .text = w.buffered(), .past = true };
    }
    if (d.only) |t| {
        w.print("{s}, ROW {X:0>2}: {X:0>2} is a copy of {X:0>2}", .{
            swmsongview.colLabel(sm, t, &lb), row + 1, d.to[0], d.from[0],
        }) catch {};
        return .{ .text = w.buffered() };
    }
    w.print("ROW {X:0>2} is ROW {X:0>2} as new:", .{ row + 1, row }) catch {};
    const names = w.end;
    for (d.from[0..d.n], d.to[0..d.n], 0..) |from, to, i| {
        if (i == 0)
            w.print(" {X:0>2} is a copy of {X:0>2}", .{ to, from }) catch {}
        else
            w.print(", {X:0>2} of {X:0>2}", .{ to, from }) catch {};
    }
    if (w.end > ROOM) {
        w.end = names;
        w.print(" {d} phrases copied, the first is {X:0>2}", .{ d.n, d.to[0] }) catch {};
    }
    // who was left alone, where there is room for it: the page shows it too
    const all = w.end;
    const out: usize = @popCount(d.row.ended);
    if (out > 3) w.print(" - {d} have ended", .{out}) catch {} else if (out > 0) {
        w.writeAll(" -") catch {};
        for (0..sm.tracks()) |t| if (d.row.ended & bit(t) != 0)
            w.print(" {s}", .{swmsongview.colLabel(sm, t, &lb)}) catch {};
        w.writeAll(" ended") catch {};
    }
    if (w.end > ROOM) w.end = all;
    return .{ .text = w.buffered() };
}

/// ... and why nothing was duplicated.
pub fn refusal(sm: *const Mod, d: *const Dup, buf: *[120]u8) []const u8 {
    var lb: [8]u8 = undefined;
    const plain = "nothing was duplicated";
    return switch (d.no orelse return plain) {
        .ended => if (d.only) |t|
            std.fmt.bufPrint(buf, "{s} has ended here - nothing to duplicate", .{swmsongview.colLabel(sm, t, &lb)}) catch plain
        else
            std.fmt.bufPrint(buf, "ROW {X:0>2}: every track has ended here - nothing to duplicate", .{d.row.row}) catch plain,
        .no_phrase => if (d.only != null)
            "no phrase under the cursor - DUPLICATE AS NEW needs one"
        else
            std.fmt.bufPrint(buf, "ROW {X:0>2} has no phrase - DUPLICATE AS NEW needs one", .{d.row.row}) catch plain,
        .full => |t| std.fmt.bufPrint(buf, "{s} is full (126 bytes, SID-Wizard's limit) - " ++ plain, .{swmsongview.colLabel(sm, t, &lb)}) catch plain,
        .numbers => |n| if (n == 0)
            "no free phrase number left - " ++ plain
        else
            std.fmt.bufPrint(buf, "{d} new phrase numbers needed, {d} free - " ++ plain, .{ d.n, n }) catch plain,
        .odd => |p| std.fmt.bufPrint(buf, "phrase {X:0>2} has {d} rows, not 1 to {d} - " ++ plain, .{
            p, sm.patterns[p - 1].len(), swmod.ROWS_CAP,
        }) catch plain,
    };
}

// ------------------------------------------------------------------ tests

const t_ = std.testing;
const swwriter = duet.sid.swwriter;
const Undo = undo.Dir;

/// A tune with these lists in its first subtune, and its undo.
const Bench = struct {
    s: *Song,
    store: Store,

    fn init(chips: usize, seqs: []const []const u8) !Bench {
        const s = try Song.create(t_.allocator);
        errdefer s.destroy();
        s.sw_module = try swmod.createTemplate(t_.allocator, chips);
        var b = Bench{ .s = s, .store = Store.init(t_.allocator) };
        for (seqs, 0..) |l, i| try t_.expect(b.sm().setSeq(i, l));
        return b;
    }
    fn deinit(b: *Bench) void {
        b.store.deinit();
        b.s.destroy();
    }
    fn sm(b: *const Bench) *Mod {
        return b.s.sw_module.?;
    }
    fn lists(b: *const Bench, want: []const []const u8) !void {
        for (want, 0..) |w, i| try t_.expectEqualSlices(u8, w, b.sm().sequences[i]);
    }
    /// Notes in a phrase, `n` rows of them, each phrase with its own.
    fn fill(b: *Bench, p: usize, n: usize) !void {
        var rows: [swmod.ROWS_CAP]swmod.Row = undefined;
        // (the longest phrase has room for one byte a row, no more)
        for (rows[0..n], 0..) |*r, i| r.* = .{ .note = @intCast(1 + (p * 7 + i) % 90) };
        if (n <= 80) rows[n - 1] = .{ .note = 9, .ins = @intCast(1 + p % 60), .fx = 0x21 };
        try t_.expect(b.sm().setPatternRows(p - 1, rows[0..n]));
    }
    fn dup(b: *Bench, sub: usize, row: usize, only: ?usize) !Dup {
        var d = Dup{};
        plan(b.sm(), sub, row, only, &d);
        try t_.expectEqual(d.no == null, land(b.s, &b.store, sub, &d, row));
        return d;
    }
    fn file(b: *const Bench) ![]u8 {
        return swwriter.write(t_.allocator, b.sm());
    }
    fn is(b: *const Bench, want: []const u8) !void {
        const now = try b.file();
        defer t_.allocator.free(now);
        try t_.expectEqualSlices(u8, want, now);
    }
    /// `^Z` or `^Y` from the page's track, or from inside a phrase.
    fn walk(b: *Bench, here: Here, dir: Undo) !undo.Take {
        const scope = switch (here) {
            .trk => |t| seqland.pick(&b.store, b.sm(), 0, t, dir).step,
            .phrase => |p| undo.Scope{ .swm_pattern = p - 1 },
        };
        const step = seqland.take(&b.store, b.sm(), scope, dir).?;
        try t_.expect(stepland.putAll(b.s, &b.store, step));
        return step;
    }
    const Here = union(enum) { trk: usize, phrase: u16 };
};

/// The tune of the brief: 2D is its first free number.
fn example(seqs: []const []const u8) !Bench {
    var b = try Bench.init(1, seqs);
    errdefer b.deinit();
    for (1..0x2D) |p| try b.fill(p, 32);
    return b;
}

test "XXXV.6: his example, the row, the one voice and the tune with a voice that has ended" {
    const three = [_][]const u8{ &.{ 0x01, 0x11, 0x21, 0xFE }, &.{ 0x02, 0x12, 0x22, 0xFE }, &.{ 0x03, 0x13, 0x23, 0xFE } };
    var buf: [120]u8 = undefined;
    {
        var b = try example(&three);
        defer b.deinit();
        const d = try b.dup(0, 1, 1);
        try b.lists(&.{ three[0], &.{ 0x02, 0x12, 0x2D, 0x22, 0xFE }, three[2] });
        try t_.expectEqualStrings("SW02, ROW 02: 2D is a copy of 12", receipt(b.sm(), &d, 0x2C, &buf).text);
        // `n` on the other two brings the three together again
        for ([_]usize{ 0, 2 }) |t| {
            var out: [swmod.SEQ_CAP]u8 = undefined;
            const seq = b.sm().sequences[t];
            const e = seqland.decide(seq, 1, .{ .repeat = .{ .pattern = seq[1] } }, &out).edit;
            try t_.expect(seqland.land(b.sm(), &b.store, 0, t, e, t));
        }
        try b.lists(&.{ &.{ 0x01, 0x11, 0x11, 0x21, 0xFE }, &.{ 0x02, 0x12, 0x2D, 0x22, 0xFE }, &.{ 0x03, 0x13, 0x13, 0x23, 0xFE } });
        // `^Z` is per track: here it takes this one's `n`, and the copy goes from its own
        try t_.expectEqual(undo.Addr.seq_all, (try b.walk(.{ .trk = 0 }, .undo)).own().addr);
        try b.lists(&.{ three[0], &.{ 0x02, 0x12, 0x2D, 0x22, 0xFE }, &.{ 0x03, 0x13, 0x13, 0x23, 0xFE } });
        try t_.expect(seqland.pick(&b.store, b.sm(), 0, 0, .undo) == .none);
        const u = try b.walk(.{ .trk = 1 }, .undo);
        try t_.expect(u.what.whole and u.what.things == 2 and u.own().by == .dup);
        try b.lists(&.{ three[0], three[1] });
    }
    {
        var b = try example(&three);
        defer b.deinit();
        const d = try b.dup(0, 2, null);
        try b.lists(&.{ &.{ 0x01, 0x11, 0x21, 0x2D, 0xFE }, &.{ 0x02, 0x12, 0x22, 0x2E, 0xFE }, &.{ 0x03, 0x13, 0x23, 0x2F, 0xFE } });
        try t_.expectEqualStrings("ROW 03 is ROW 02 as new: 2D is a copy of 21, 2E of 22, 2F of 23", receipt(b.sm(), &d, 0x2C, &buf).text);
    }
    var b = try example(&.{ three[0], three[1], &.{ 0x03, 0xFE } });
    defer b.deinit();
    const d = try b.dup(0, 1, null);
    try b.lists(&.{ &.{ 0x01, 0x11, 0x2D, 0x21, 0xFE }, &.{ 0x02, 0x12, 0x2E, 0x22, 0xFE }, &.{ 0x03, 0xFE } });
    try t_.expectEqualStrings("ROW 02 is ROW 01 as new: 2D is a copy of 11, 2E of 12 - SW03 ended", receipt(b.sm(), &d, 0x2C, &buf).text);
}

/// What a phrase holds: its rows and its length.
fn phraseId(m: *const Mod, p: usize) u64 {
    var h = std.hash.Wyhash.init(m.patterns[p - 1].len());
    for (m.patterns[p - 1].rows_data) |r| h.update(&.{ r.note, r.ins, r.fx, r.val });
    return h.final();
}

/// A list as entries, each jump by the ROW it means: what a copy does to it
/// said without a byte offset, so the check shares nothing with `seqReplace`.
fn model(seq: []const u8, out: *[swmod.SEQ_CAP]swmod.SeqEntry) []swmod.SeqEntry {
    var n: usize = 0;
    var it = swmod.SeqIter{ .seq = seq };
    while (it.next()) |s| : (n += 1) out[n] = swmod.displayEntry(seq, s.entry);
    return out[0..n];
}

/// A list of its own: phrases, seq-FX, now and then a jump in the middle, and
/// an END or a jump at the end, to any row of it.
fn randomList(rnd: std.Random, out: *[64]u8) []const u8 {
    var n: usize = 0;
    const len = rnd.uintLessThan(usize, 9);
    for (0..len) |_| {
        const what = rnd.uintLessThan(usize, 24);
        if (what == 0 and n > 0) {
            out[n] = 0xFF;
            out[n + 1] = @intCast(rnd.uintLessThan(usize, n + 3));
            n += 2;
            continue;
        }
        out[n] = switch (what) {
            1, 2 => 0x80 + rnd.uintLessThan(u8, 0x20),
            3 => 0xA0 + rnd.uintLessThan(u8, 0x10),
            4 => 0xB0 + rnd.uintLessThan(u8, 0x40),
            5 => 0xF0 + rnd.uintLessThan(u8, 0x0E),
            6 => 0, // `$00` plays nothing and is no phrase
            else => 1 + rnd.uintLessThan(u8, 12), // few, so that voices share them
        };
        n += 1;
    }
    switch (rnd.uintLessThan(usize, 3)) {
        0 => if (n > 0) {
            out[n] = 0xFF;
            out[n + 1] = if (rnd.uintLessThan(usize, 5) == 0) 0x80 else @intCast(rnd.uintLessThan(usize, n));
            return out[0 .. n + 2];
        },
        else => {},
    }
    out[n] = 0xFE;
    return out[0 .. n + 1];
}

test "XXXV.6: random lists on 3 to 12 voices: the copy, every other entry, every other phrase, and both ways back" {
    var prng = std.Random.DefaultPrng.init(0x35_06);
    const rnd = prng.random();
    var landed: usize = 0;
    var shared: usize = 0;
    var beside_ended: usize = 0;
    var second: usize = 0;
    var refused = std.EnumArray(std.meta.Tag(No), usize).initFill(0);
    for (0..700) |round| {
        const chips = 1 + round % 4;
        var b = try Bench.init(chips, &.{});
        defer b.deinit();
        const m = b.sm();
        const subs: usize = if (chips <= 2) 2 else 1;
        if (subs == 2) _ = m.addSubtune().?;
        for (m.sequences, 0..) |_, i| {
            var lb: [64]u8 = undefined;
            try t_.expect(m.setSeq(i, randomList(rnd, &lb)));
        }
        // some phrases with notes, of any length, one of them where nothing
        // plays it; some that somebody has emptied; and now and then nearly
        // all numbers taken
        for (1..14) |p| if (rnd.boolean()) try b.fill(p, 1 + rnd.uintLessThan(usize, swmod.ROWS_CAP));
        for (1..18) |p| if (rnd.uintLessThan(usize, 6) == 0) {
            try t_.expect(m.materializePattern(p - 1));
        };
        if (round % 9 == 0) for (14..128 - rnd.uintLessThan(usize, 5)) |p| try b.fill(p, 3);
        if (round % 5 == 0) m.header.default_pattern_len = 24; // PHRASE LEN, set since

        const first = try b.file();
        defer t_.allocator.free(first);
        const sub = rnd.uintLessThan(usize, subs);
        const row = rnd.uintLessThan(usize, 9);
        const only: ?usize = if (rnd.boolean()) rnd.uintLessThan(usize, m.tracks()) else null;
        var was: [24][]u8 = undefined;
        for (m.sequences, 0..) |l, i| was[i] = try t_.allocator.dupe(u8, l);
        defer for (was[0..m.sequences.len]) |l| t_.allocator.free(l);
        var held: [128]u64 = undefined;
        var blank: [128]bool = undefined;
        var touched: [128]bool = undefined;
        for (1..128) |p| {
            held[p] = phraseId(m, p);
            touched[p] = m.patterns[p - 1].live();
            blank[p] = m.patternIsBlank(p - 1);
        }
        var placed: [128]bool = @splat(false);
        for (m.sequences) |l| {
            var it = swmod.SeqIter{ .seq = l };
            while (it.next()) |s| if (s.entry == .pattern) {
                placed[s.entry.pattern] = true;
            };
        }
        const edits = b.store.edits;

        const d = try b.dup(sub, row, only);
        if (d.no) |no| {
            refused.getPtr(no).* += 1;
            try t_.expectEqual(edits, b.store.edits);
            for (1..128) |p| try t_.expectEqual(held[p], phraseId(m, p));
            try b.is(first);
            continue;
        }
        landed += 1;
        second += sub;
        if (d.row.ended != 0 and only == null) beside_ended += 1;

        // the copies: numbers that were empty and in no list, each the rows and
        // the length of its original; every other phrase is what it was
        var copy: [128]u8 = @splat(0);
        for (d.from[0..d.n], d.to[0..d.n], 0..) |from, to, i| {
            try t_.expect(blank[to] and !placed[to] and copy[from] == 0);
            for (1..to) |p| // the lowest there was
                try t_.expect(placed[p] or !blank[p] or std.mem.indexOfScalar(u8, d.to[0..i], @intCast(p)) != null);
            copy[from] = to;
            const a = m.patterns[from - 1].rows_data;
            const c = m.patterns[to - 1].rows_data;
            try t_.expectEqualSlices(swmod.Row, a, c);
            try t_.expect(a.ptr != c.ptr and m.patterns[to - 1].rows == c.len);
        }
        for (1..128) |p| if (std.mem.indexOfScalar(u8, d.to[0..d.n], @intCast(p)) == null)
            try t_.expectEqual(held[p], phraseId(m, p));

        // the lists: this row once more, and nothing else has moved
        var phrases: usize = 0;
        for (m.sequences, 0..) |now, i| {
            const t = i % m.tracks();
            var eb: [swmod.SEQ_CAP]swmod.SeqEntry = undefined;
            var want = model(was[i], &eb);
            var lives = row < want.len;
            if (lives) for (want[0 .. row + 1]) |e| switch (e) {
                .end, .jump => lives = false,
                else => {},
            };
            if (i / m.tracks() != sub or (only orelse t) != t or !lives) {
                try t_.expectEqualSlices(u8, was[i], now);
                continue;
            }
            for (want) |*e| switch (e.*) {
                .jump => |to| if (to & 0x80 == 0 and to > row) {
                    e.* = .{ .jump = to + 1 };
                },
                else => {},
            };
            std.mem.copyBackwards(swmod.SeqEntry, eb[row + 1 .. want.len + 1], eb[row..want.len]);
            want = eb[0 .. want.len + 1];
            if (want[row] == .pattern) {
                phrases += 1;
                want[row + 1] = .{ .pattern = copy[want[row].pattern] };
            }
            var nb: [swmod.SEQ_CAP]swmod.SeqEntry = undefined;
            try t_.expectEqualSlices(swmod.SeqEntry, want, model(now, &nb));
        }
        if (phrases > d.n) shared += 1;

        // and back, from the page and from inside a copy, there and back
        const after = try b.file();
        defer t_.allocator.free(after);
        const on = only orelse @ctz(d.row.trks);
        const scope = if (only) |t| seqland.ownScope(sub, t) else seqland.rowScope(sub);
        for ([_]undo.Scope{ scope, .{ .swm_pattern = d.to[d.n - 1] - 1 } }) |here| for ([_]Undo{ .undo, .redo }) |dir| {
            try t_.expectEqual(scope, seqland.pick(&b.store, m, sub, on, dir).step);
            const step = seqland.take(&b.store, m, here, dir).?;
            try t_.expect(step.what.whole and step.what.things == d.n + 1);
            try t_.expect(stepland.putAll(b.s, &b.store, step));
            try b.is(if (dir == .undo) first else after);
            if (dir == .undo) for (1..128) |p| {
                try t_.expectEqual(held[p], phraseId(m, p));
                try t_.expectEqual(touched[p], m.patterns[p - 1].live());
            };
        };
    }
    // the round was where it hurts, not beside it
    try t_.expect(landed > 300 and shared > 30 and beside_ended > 100 and second > 60);
    for ([_]std.meta.Tag(No){ .ended, .no_phrase, .numbers }) |k| try t_.expect(refused.get(k) > 3);
}

/// THE MODEL OF THE WALK: every list and every phrase is one thing with one
/// line of gestures, whichever of the store's histories wrote it.
const Line = struct {
    done: [128]u32 = undefined,
    n: usize = 0,

    fn top(l: *const Line) ?u32 {
        return if (l.n == 0) null else l.done[l.n - 1];
    }
};
const TRKS = 6;
const PHRASES = 12; // the rest is full of notes, so the numbers run out too
const THINGS = TRKS + PHRASES;

const Shot = struct { group: u32, wrote: [THINGS]bool, was: [THINGS]u64, now: [THINGS]u64 };

fn state(m: *const Mod) [THINGS]u64 {
    var out: [THINGS]u64 = @splat(0);
    for (0..@min(m.tracks(), TRKS)) |t| out[t] = std.hash.Wyhash.hash(7, m.sequences[t]);
    for (0..PHRASES) |p| out[TRKS + p] = phraseId(m, p + 1);
    return out;
}

test "XXXV.6: as new, `n`, ALT+INS, notes, ^Z and ^Y at random: a step only goes where nothing stands on it, and all of it goes back" {
    var prng = std.Random.DefaultPrng.init(0xD0_35);
    const rnd = prng.random();
    var dups: usize = 0;
    var whole: usize = 0;
    var part: usize = 0;
    var inside: usize = 0; // a list stood in the way of a `^Z` in a copy
    var held: usize = 0;
    var clean: usize = 0;
    for (0..50) |round| {
        var b = try Bench.init(1 + round % 2, &.{ &.{ 1, 2, 0xFF, 0 }, &.{ 1, 0xFE }, &.{ 2, 0xF1, 3, 0xFF, 1 } });
        defer b.deinit();
        const m = b.sm();
        for (PHRASES + 1..128) |p| try b.fill(p, 2);
        try b.fill(2, 9);
        const first = try b.file();
        defer t_.allocator.free(first);
        var saved = try t_.allocator.dupe(u8, first);
        defer t_.allocator.free(saved);
        var lines: [THINGS]Line = @splat(.{});
        var log: std.ArrayList(Shot) = .{};
        defer log.deinit(t_.allocator);
        var note: usize = 0;

        for (0..100) |press| {
            if (b.store.isClean()) {
                clean += 1;
                try b.is(saved);
            }
            if (press % 17 == 16) {
                b.store.markSaved();
                t_.allocator.free(saved);
                saved = try b.file();
            }
            const trk = rnd.uintLessThan(usize, m.tracks());
            const pos = rnd.uintLessThan(usize, 5);
            const p = 1 + rnd.uintLessThan(usize, PHRASES);
            const was = state(m);
            b.store.closeRun(); // the cursor came from somewhere else
            const what = rnd.uintLessThan(usize, 20);
            if (what < 11) {
                var wrote: [THINGS]bool = @splat(false);
                switch (what) {
                    0...5 => {
                        const d = try b.dup(0, pos, if (what < 3) null else trk);
                        if (d.no != null) continue;
                        dups += 1;
                        // (an empty phrase as new: the number is as empty as before)
                        for (d.to[0..d.n]) |to| wrote[TRKS + to - 1] = true;
                    },
                    6 => { // ALT+INS
                        var r = seqland.Row{};
                        seqland.planRow(m, 0, pos, &r);
                        _ = seqland.repeatRow(m, &b.store, 0, &r, press);
                    },
                    7 => { // `n`, DEL
                        const seq = m.sequences[trk];
                        const e = seqland.rowEntry(seq, pos) orelse continue;
                        var out: [swmod.SEQ_CAP]u8 = undefined;
                        const go = rnd.boolean() and swmod.seqLen(seq) > 2;
                        switch (seqland.decide(seq, pos, if (go) .delete else .{ .repeat = e.entry }, &out)) {
                            .edit => |x| try t_.expect(seqland.land(m, &b.store, 0, trk, x, press)),
                            else => {},
                        }
                    },
                    else => { // a note, a new one each time, where there is a row for it
                        note += 1;
                        try stepland.typeRow(b.s, &b.store, p - 1, rnd.uintLessThan(usize, m.patterns[p - 1].len()), .{
                            .note = @intCast(1 + note % 90),
                            .ins = @intCast(1 + note / 90),
                            .fx = 0x22,
                        }, press);
                    },
                }
                const now = state(m);
                if (std.mem.eql(u64, &was, &now)) continue; // it came to nothing
                for (&wrote, was, now) |*w, x, y| w.* = w.* or x != y;
                try log.append(t_.allocator, .{ .group = b.store.group_seq, .wrote = wrote, .was = was, .now = now });
                for (&lines, wrote) |*l, w| if (w) {
                    l.done[l.n] = b.store.group_seq;
                    l.n += 1;
                };
                continue;
            }
            const dir: Undo = if (what < 16) .undo else .redo;
            const on_page = rnd.boolean();
            const scope = if (!on_page) undo.Scope{ .swm_pattern = @intCast(p - 1) } else switch (seqland.pick(&b.store, m, 0, trk, dir)) {
                .step => |x| x,
                .first => |f| {
                    held += 1;
                    try t_.expect(seqland.pick(&b.store, m, 0, f.trk, dir) == .step);
                    continue;
                },
                .none => continue,
                .gone => return error.TestUnexpectedResult,
            };
            const step = seqland.take(&b.store, m, scope, dir) orelse continue;
            const g = step.what.group;
            const s = for (log.items) |*x| {
                if (x.group == g) break x;
            } else return error.TestUnexpectedResult;
            // UNDO goes whole exactly when it is the last thing done on every
            // list and every phrase it wrote
            var free = true;
            for (&lines, s.wrote) |*l, w| if (w and l.top() != g) {
                free = false;
            };
            if (dir == .undo) try t_.expectEqual(free, step.what.whole);
            if (step.what.whole) whole += 1 else {
                part += 1;
                const h = step.what.hold.?;
                if (!on_page and h.why == .covered and h.scope != .swm_pattern) inside += 1;
            }
            try t_.expect(stepland.putAll(b.s, &b.store, step));
            // each thing that moved was what the gesture had left (or found) there,
            // and is now what it was on the other side of it; nothing else moved
            var moves: [THINGS]bool = @splat(false);
            var it = step;
            while (it.next()) |x| switch (x.scope) {
                .swm_pattern => |i| moves[TRKS + i] = true,
                .swm_seq => |q| moves[q.trk] = true,
                .swm_rows => for (0..TRKS) |t| {
                    if (x.rec.addr.seq_row.trks >> @intCast(t) & 1 != 0) moves[t] = true;
                },
                else => unreachable,
            };
            const now = state(m);
            for (0..THINGS) |i| {
                if (!moves[i]) {
                    try t_.expectEqual(was[i], now[i]);
                    continue;
                }
                try t_.expectEqual(if (dir == .undo) s.now[i] else s.was[i], was[i]);
                try t_.expectEqual(if (dir == .undo) s.was[i] else s.now[i], now[i]);
                if (dir == .undo) lines[i].n -= 1 else {
                    lines[i].done[lines[i].n] = g;
                    lines[i].n += 1;
                }
            }
        }

        // ALL OF IT UNDONE, from wherever the hand is: the old file
        var i = round;
        var quiet: usize = 0;
        while (quiet < THINGS) : (i += 1) {
            quiet += 1;
            const at = i % THINGS;
            const scope = if (at >= TRKS) undo.Scope{ .swm_pattern = @intCast(at - TRKS) } else blk: {
                if (at >= m.tracks()) continue;
                const x = seqland.pick(&b.store, m, 0, at, .undo);
                break :blk if (x == .step) x.step else continue;
            };
            const step = seqland.take(&b.store, m, scope, .undo) orelse continue;
            try t_.expect(stepland.putAll(b.s, &b.store, step));
            quiet = 0;
        }
        try b.is(first);
    }
    // the walk was where it hurts, not beside it
    try t_.expect(dups > 300 and whole > 600 and part > 150 and inside > 70 and held > 90 and clean > 300);
}

test "XXXV.6: the copy stays when it was changed, and from inside it the lists stay when they were" {
    var b = try example(&.{ &.{ 0x01, 0x11, 0xFE }, &.{ 0x02, 0x12, 0xFE }, &.{ 0x03, 0x13, 0xFE } });
    defer b.deinit();
    const first = try b.file();
    defer t_.allocator.free(first);
    var hb: [64]u8 = undefined;
    _ = try b.dup(0, 0, null);
    // a note in one copy: from the page the lists go alone, by name ...
    try stepland.typeRow(b.s, &b.store, 0x2D, 3, .{ .note = 0x30 }, 1);
    b.store.closeRun();
    var step = try b.walk(.{ .trk = 1 }, .undo);
    try t_.expect(!step.what.whole);
    try t_.expectEqualStrings("SW PHRASE 2E was changed after it", undo.holdText(step.what.hold.?, step.scope, .undo, &hb));
    try b.lists(&.{ &.{ 0x01, 0x11, 0xFE }, &.{ 0x02, 0x12, 0xFE }, &.{ 0x03, 0x13, 0xFE } });
    try t_.expectEqual(@as(u8, 0x30), b.sm().patterns[0x2D].rowAt(3).note);
    // ... and no number is free as long as it holds something
    var d = Dup{};
    plan(b.sm(), 0, 0, null, &d);
    try t_.expectEqualSlices(u8, &.{ 0x30, 0x31, 0x32 }, d.to[0..d.n]);
    // back again, the note and then the copy itself, from inside it
    _ = try b.walk(.{ .trk = 1 }, .redo);
    _ = try b.walk(.{ .phrase = 0x2E }, .undo);
    step = try b.walk(.{ .phrase = 0x2E }, .undo);
    try t_.expect(step.what.whole and step.what.things == 4);
    try b.is(first);

    // one track's list changed after it: taking the lists from inside a copy
    // would put an old one over that edit. The store alone would do it
    _ = try b.dup(0, 0, null);
    var out: [swmod.SEQ_CAP]u8 = undefined;
    const seq = b.sm().sequences[2];
    try t_.expect(seqland.land(b.sm(), &b.store, 0, 2, seqland.decide(seq, 0, .{ .repeat = .{ .pattern = 3 } }, &out).edit, 9));
    try t_.expect(b.store.next(.{ .swm_pattern = 0x2C }, .undo).?.whole);
    step = try b.walk(.{ .phrase = 0x2D }, .undo);
    try t_.expect(!step.what.whole);
    try t_.expectEqualStrings("SWM SEQ 1:3 was changed after it", undo.holdText(step.what.hold.?, step.scope, .undo, &hb));
    try t_.expect(!b.sm().patterns[0x2C].live()); // the part here went
    try b.lists(&.{ &.{ 0x01, 0x2D, 0x11, 0xFE }, &.{ 0x02, 0x2E, 0x12, 0xFE }, &.{ 0x03, 0x03, 0x2F, 0x13, 0xFE } });
    // and on the page the track says that it goes first
    const p = seqland.pick(&b.store, b.sm(), 0, 0, .undo).first;
    try t_.expect(p.trk == 2 and p.row == 0 and p.by == .dup);

    // the one voice, and a whole row repeated over it since
    for ([_]Bench.Here{ .{ .trk = 2 }, .{ .trk = 0 } }) |h| _ = try b.walk(h, .undo);
    for ([_]u16{ 0x2E, 0x2F }) |q| _ = try b.walk(.{ .phrase = q }, .undo);
    try b.is(first);
    _ = try b.dup(0, 1, 1);
    var r = seqland.Row{};
    seqland.planRow(b.sm(), 0, 0, &r);
    try t_.expect(seqland.repeatRow(b.sm(), &b.store, 0, &r, 1));
    step = try b.walk(.{ .phrase = 0x2D }, .undo);
    try t_.expectEqualStrings("SWM ROWS was changed after it", undo.holdText(step.what.hold.?, step.scope, .undo, &hb));
    for (0..2) |_| _ = try b.walk(.{ .trk = 1 }, .undo);
    try b.is(first);
}

test "XXXV.6: a track's history that is full has forgotten the edits on the row: from a copy the list still stays" {
    var b = try example(&.{ &.{ 0x01, 0xFE }, &.{ 0x02, 0xFE }, &.{ 0x03, 0xFE } });
    defer b.deinit();
    _ = try b.dup(0, 0, null);
    for (0..undo.CAP_RECORDS + 1) |i| {
        var out: [swmod.SEQ_CAP]u8 = undefined;
        const e = seqland.decide(b.sm().sequences[0], 0, .{ .set = .{ .pattern = @intCast(4 + i % 9) } }, &out).edit;
        b.store.closeRun();
        try t_.expect(seqland.land(b.sm(), &b.store, 0, 0, e, i));
    }
    while (seqland.pick(&b.store, b.sm(), 0, 0, .undo) == .step) _ = try b.walk(.{ .trk = 0 }, .undo);
    const list = b.sm().sequences[0];
    try t_.expectEqualSlices(u8, &.{ 4, 0x2D, 0xFE }, list);
    const step = try b.walk(.{ .phrase = 0x2D }, .undo);
    try t_.expect(!step.what.whole and step.what.hold.?.why == .changed);
    try t_.expectEqualSlices(u8, &.{ 4, 0x2D, 0xFE }, b.sm().sequences[0]);
}

test "XXXV.6: at the limits nothing moves, and it says why" {
    var buf: [120]u8 = undefined;
    // the last free number, and then none, or fewer than the row needs
    {
        var b = try Bench.init(1, &.{ &.{ 1, 2, 0xFE }, &.{ 3, 4, 0xFE }, &.{ 5, 0xF2, 0xFE } });
        defer b.deinit();
        for (1..127) |p| if (p != 0x40) try b.fill(p, 4);
        const first = try b.file();
        defer t_.allocator.free(first);
        var d = Dup{};
        plan(b.sm(), 0, 0, null, &d);
        try t_.expectEqualStrings("3 new phrase numbers needed, 2 free - nothing was duplicated", refusal(b.sm(), &d, &buf));
        d = try b.dup(0, 1, null); // two phrases and a separator: just enough
        try t_.expectEqualSlices(u8, &.{ 0x40, 0x7F }, d.to[0..d.n]);
        try b.lists(&.{ &.{ 1, 2, 0x40, 0xFE }, &.{ 3, 4, 0x7F, 0xFE }, &.{ 5, 0xF2, 0xF2, 0xFE } });
        d = try b.dup(0, 0, 2);
        try t_.expectEqualStrings("no free phrase number left - nothing was duplicated", refusal(b.sm(), &d, &buf));
        _ = try b.walk(.{ .trk = 2 }, .undo);
        try b.is(first);
        // a list no page shows can name a number, too
        _ = b.sm().addSubtune().?;
        for ([_][]const u8{ &.{0xFE}, &.{0xFE}, &.{ 0x40, 0xFE } }, 3..) |l, i| try t_.expect(b.sm().setSeq(i, l));
        d = try b.dup(0, 0, 1);
        try t_.expectEqual(@as(u8, 0x7F), d.to[0]);
    }
    // 126 bytes: one full list and the row stays, whoever has the room
    var long: [swmod.SEQ_MAX]u8 = @splat(1);
    long[long.len - 1] = 0xFE;
    var b = try Bench.init(1, &.{ &.{ 1, 2, 0xFE }, &long, &.{ 0x92, 0xF3, 4, 0xFE } });
    defer b.deinit();
    const first = try b.file();
    defer t_.allocator.free(first);
    var d = try b.dup(0, 0, null);
    try t_.expectEqualStrings("SW02 is full (126 bytes, SID-Wizard's limit) - nothing was duplicated", refusal(b.sm(), &d, &buf));
    d = try b.dup(0, 0, 1);
    try t_.expect(d.no.? == .full);
    // a voice on a seq-FX or past its end, and rows without a phrase
    d = try b.dup(0, 0, 2);
    try t_.expectEqualStrings("no phrase under the cursor - DUPLICATE AS NEW needs one", refusal(b.sm(), &d, &buf));
    d = try b.dup(0, 2, 0);
    try t_.expectEqualStrings("SW01 has ended here - nothing to duplicate", refusal(b.sm(), &d, &buf));
    d = try b.dup(0, 200, null);
    try t_.expectEqualStrings("ROW C8: every track has ended here - nothing to duplicate", refusal(b.sm(), &d, &buf));
    try b.is(first);
    try t_.expectEqual(@as(u64, 0), b.store.edits);
    long[1] = 0xFE; // the full one has ended above that row
    try t_.expect(b.sm().setSeq(1, &long) and b.sm().setSeq(0, &.{ 1, 0xA5, 0xFE }));
    d = try b.dup(0, 1, null);
    try t_.expectEqualStrings("ROW 01 has no phrase - DUPLICATE AS NEW needs one", refusal(b.sm(), &d, &buf));
    // no memory for the second of two copies: the first number is untouched again
    try t_.expect(b.sm().setSeq(0, &.{ 1, 0xFE }) and b.sm().setSeq(1, &.{ 2, 0xFE }));
    const now = try b.file();
    defer t_.allocator.free(now);
    plan(b.sm(), 0, 0, null, &d);
    try t_.expectEqual(@as(usize, 2), d.n);
    var tight = std.testing.FailingAllocator.init(t_.allocator, .{ .fail_index = 1 });
    b.sm().allocator = tight.allocator();
    const landed = land(b.s, &b.store, 0, &d, 0);
    b.sm().allocator = t_.allocator;
    try t_.expect(!landed and !b.sm().patterns[d.to[0] - 1].live());
    try b.is(now);
}

test "XXXV.6: every message fits 80 columns, and SID-Wizard's own number is said once" {
    var buf: [120]u8 = undefined;
    for (1..5) |chips| {
        var b = try Bench.init(chips, &.{});
        defer b.deinit();
        const n = b.sm().tracks();
        const cap = b.sm().layout.maxPhrases();
        for (0..n) |t| try t_.expect(b.sm().setSeq(t, &.{ @intCast(t + 1), 0xFE }));
        // each voice its own phrase: by name up to three, then by number
        var d = try b.dup(0, 0, null);
        const names = receipt(b.sm(), &d, n, &buf);
        try t_.expect(!names.past and names.text.len <= ROOM);
        try t_.expectEqual(n > 3, std.mem.indexOf(u8, names.text, "phrases copied, the first is ") != null);
        // half of them ended, one after the other
        for (0..n - 1) |t| {
            try t_.expect(b.sm().setSeq(t, &.{0xFE}));
            d = try b.dup(0, 0, null);
            const said = receipt(b.sm(), &d, b.sm().patternCount(), &buf);
            try t_.expect(d.no == null and said.text.len <= ROOM);
            if (n - 1 - t <= 2) try t_.expect(std.mem.indexOf(u8, said.text, " ended") != null);
        }
        // past the number: this once, on a row and on one voice
        for (1..cap + 1) |p| try b.fill(p, 1);
        for ([_]?usize{ null, n - 1 }) |only| {
            const had = b.sm().patternCount();
            try t_.expectEqual(cap, had);
            d = try b.dup(0, 0, only);
            const past = receipt(b.sm(), &d, had, &buf);
            try t_.expect(past.past and past.text.len <= ROOM);
            const text = try t_.allocator.dupe(u8, past.text);
            defer t_.allocator.free(text);
            const has = b.sm().patternCount();
            d = try b.dup(0, 0, only);
            try t_.expect(!receipt(b.sm(), &d, has, &buf).past); // no news any more
            var want: [120]u8 = undefined;
            try t_.expectEqualStrings(if (only == null)
                try std.fmt.bufPrint(&want, "ROW 01 as new: {d} phrases. It plays here, SID-Wizard takes only {d}", .{ cap + 1, cap })
            else
                try std.fmt.bufPrint(&want, "{X:0>2} copies {X:0>2}: {d} phrases. It plays here, SID-Wizard takes only {d}", .{ cap + 1, n, cap + 1, cap }), text);
            for (0..2) |_| _ = try b.walk(.{ .trk = n - 1 }, .undo);
        }
    }
}

/// What a walk over tunes saw: rows of all lists, and how many of them landed
/// as a row and as one voice.
const Rows = struct { all: usize = 0, landed: usize = 0, voices: usize = 0 };

fn everyRowAsNew(set: testfiles.Set) !Rows {
    const a = t_.allocator;
    var walk = try set.open(a);
    defer walk.close();
    var seen = Rows{};
    while (try walk.next()) |f| {
        const bytes = f.bytes;
        defer a.free(bytes);
        var b = Bench{ .s = try Song.open(a, bytes, .swm, null, null), .store = Store.init(a) };
        defer b.deinit();
        const m = b.sm();
        const first = try b.file();
        defer a.free(first);
        for (0..m.subtuneCount()) |sub| {
            var len: usize = 0;
            for (0..m.tracks()) |t| len = @max(len, swmod.seqLen(seqland.listOf(m, sub, t).?));
            for (0..len) |row| {
                seen.all += 1;
                // the row, and one voice of it, another one each time
                for ([_]?usize{ null, row % m.tracks() }) |only| {
                    var again = seqland.Row{};
                    seqland.planRow(m, sub, row, &again);
                    const d = try b.dup(sub, row, only);
                    if (d.no != null) continue;
                    if (only == null) seen.landed += 1 else seen.voices += 1;
                    // ALT+INS, but for the numbers, and each of those the same rows
                    for (0..m.tracks()) |t| {
                        if (d.row.trks & bit(t) == 0) continue;
                        const now = seqland.listOf(m, sub, t).?;
                        const want = again.bufs[t][0..again.lens[t]];
                        try t_.expectEqual(want.len, now.len);
                        for (want, now) |x, y| if (x != y)
                            try t_.expectEqualSlices(swmod.Row, m.patterns[x - 1].rows_data, m.patterns[y - 1].rows_data);
                    }
                    const scope = if (only) |t| seqland.ownScope(sub, t) else seqland.rowScope(sub);
                    const step = seqland.take(&b.store, m, scope, .undo).?;
                    try t_.expect(step.what.whole and stepland.putAll(b.s, &b.store, step));
                    try b.is(first);
                }
            }
        }
    }
    return seen;
}

test "XXXV.6: every row of every tune as new, its phrases read back, and taken back: the old file" {
    for ([_]testfiles.Set{ testfiles.NAMED_TUNES, testfiles.M64_TUNES }) |set| _ = try everyRowAsNew(set);
}

test "XXXV.6: the same over all 70 of SID-Wizard's example tunes" {
    // 2583 rows; what does not land are seq-FX and ends
    try t_.expectEqual(Rows{ .all = 2583, .landed = 2309, .voices = 2301 }, try everyRowAsNew(testfiles.ALL_TUNES));
}

test "XXXV.6: under a playing tune: as new is heard as a repeat is, and ^Z inside the copy plays on" {
    const Engine = duet.Engine;
    const bytes = try std.fs.cwd().readFileAlloc(t_.allocator, "tests/corpus/swm/congabeat.swm", 1 << 20);
    defer t_.allocator.free(bytes);
    for ([_]?usize{ null, 1 }) |only| {
        var bench: [2]Bench = undefined;
        var eng: [2]*Engine = undefined;
        var out: [2]std.ArrayList(f32) = .{ .{}, .{} };
        for (&bench, &eng) |*b, *e| {
            b.* = .{ .s = try Song.open(t_.allocator, bytes, .swm, null, null), .store = Store.init(t_.allocator) };
            for (0..b.sm().patternCount()) |p| if (b.sm().patterns[p].len() > 6) {
                try t_.expect(b.sm().setPatternLen(p, 6)); // so that the copy comes soon
            };
            e.* = try Engine.create(t_.allocator, b.s, .{}, .{ .sample_rate = 48000, .loop = .forever, .send_fx = false });
            e.*.start();
        }
        defer for (&bench, &eng, &out) |*b, e, *o| {
            o.deinit(t_.allocator);
            e.destroy();
            b.deinit();
        };
        const old = try bench[1].file();
        defer t_.allocator.free(old);
        const Play = struct {
            fn on(e: *Engine, o: *std.ArrayList(f32), buffers: usize) !void {
                for (0..buffers) |_| e.render(try o.addManyAsSlice(t_.allocator, 960));
            }
        };
        for (0..2) |i| try Play.on(eng[i], &out[i], 7);
        // the very row that plays (01, under three tempo entries), on one deck
        // repeated and on the other as new
        const m = bench[0].sm();
        if (only) |t| {
            var buf: [swmod.SEQ_CAP]u8 = undefined;
            const seq = seqland.listOf(m, 0, t).?;
            const e = seqland.decide(seq, 1, .{ .repeat = seqland.rowEntry(seq, 1).?.entry }, &buf).edit;
            try t_.expect(seqland.land(m, &bench[0].store, 0, t, e, 0));
        } else {
            var r = seqland.Row{};
            seqland.planRow(m, 0, 1, &r);
            try t_.expect(seqland.repeatRow(m, &bench[0].store, 0, &r, 0));
        }
        const d = try bench[1].dup(0, 1, only);
        try t_.expect(d.no == null);
        for (0..2) |i| try Play.on(eng[i], &out[i], 110);
        try t_.expectEqualSlices(f32, out[0].items, out[1].items);
        // it stands in the copy, and the copy goes
        try t_.expectEqual(d.to[0], eng[1].sw_player.?.trackPub(only orelse 0).ptn);
        _ = try bench[1].walk(.{ .phrase = d.to[0] }, .undo);
        try bench[1].is(old);
        try Play.on(eng[1], &out[1], 60);
        _ = try bench[1].walk(.{ .phrase = d.to[0] }, .redo);
        try Play.on(eng[1], &out[1], 60);
        var peak: f32 = 0;
        for (out[1].items[out[1].items.len - 60 * 960 ..]) |x| peak = @max(peak, @abs(x));
        try t_.expect(peak > 0.01);
    }
}

test "XXXV.6: beside an IT song: the module's own lists and phrases, and the .it is the same file" {
    var b = try Bench.init(1, &.{ &.{ 1, 2, 0xFE }, &.{ 3, 0xFF, 0 }, &.{0xFE} });
    defer b.deinit();
    b.s.module = try duet.it.format.Module.createSeeded(t_.allocator, "beside");
    const it = try duet.it.writer.write(t_.allocator, b.s.module.?);
    defer t_.allocator.free(it);
    const first = try b.file();
    defer t_.allocator.free(first);
    const d = try b.dup(0, 0, null);
    try b.lists(&.{ &.{ 1, 4, 2, 0xFE }, &.{ 3, 5, 0xFF, 0 }, &.{0xFE} });
    // the order list beside it duplicates into its own patterns, and each `^Z`
    // takes its own side's
    try t_.expect(stepland.duplicatePattern(b.s, &b.store, 0, 7, 1, 1));
    try t_.expect((try b.walk(.{ .phrase = d.to[1] }, .undo)).what.whole);
    try b.is(first);
    try t_.expectEqual(@as(u8, 7), b.s.module.?.orders[1]);
    try t_.expect(stepland.putAll(b.s, &b.store, seqland.take(&b.store, b.sm(), .orders, .undo).?));
    const now = try duet.it.writer.write(t_.allocator, b.s.module.?);
    defer t_.allocator.free(now);
    try t_.expectEqualSlices(u8, it, now);
}
