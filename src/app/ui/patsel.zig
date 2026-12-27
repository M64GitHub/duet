//! THE MARK (XII) — the pattern grid's selection, as a pure movy-free
//! reducer in the patedit mold: state lives with the caller
//! (`hud.State` embeds a `Sel`), every verb is a function of state plus
//! the grid's shape, and the tests run from the player root.
//!
//! THE MODEL, one sentence: **a block has an ANCHOR and a LEAD, and
//! while it is FOLLOWING the lead is the cursor.** Arrows therefore
//! need no special case — they move the cursor and the block grows
//! behind it — and typing, transposing and playing all keep working
//! while a block is being spanned. `lock` stops the following (ENTER,
//! or any op running); the cursor is free again and the block stays
//! where it is. Only ESC / Alt-U clear it.
//!
//! TWO WAYS IN, and they divide the labour:
//!   Alt-B  free select — field-granular, so "just the volume column"
//!          is a real block, the way IT's shift-arrows mark one.
//!   Alt-D  THE LADDER — musical spans, always the WHOLE channel entry:
//!          beat -> bar -> rest of the pattern -> channel -> side.
//!          IT's own `Alt-D` ("quick mark n/2n/4n lines") with two
//!          rungs grown on top, and the rungs are the TUNE's grid
//!          (`PHiligt`), not a constant.
//!
//! THE SEAM (law 3): a block never crosses from IT columns to SID ones.
//! The anchor picks the side and `runBounds` finds the maximal run of
//! same-kind channels around it — a run, not a half, because the M7
//! hybrid lets any channel be SID, so the two "sides" interleave in
//! general. Inside one run every channel has the same field count,
//! which is what makes the flattened column arithmetic below legal.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const itf = duet.it.format;
const swmod = duet.sid.swmod;
const swhy = duet.sid.swhybrid;
const patedit = @import("patedit.zig");

pub const ColKind = patedit.ColKind;

/// A cell address on the grid. `field` indexes the column kind's field
/// list (patedit.fields), not a character position.
pub const Pos = struct {
    chan: usize = 0,
    field: usize = 0,
    row: usize = 0,
};

/// Everything about the grid a selection verb needs. Built at the call
/// site from the live module so nothing here has to know what a Module
/// is — the same reason patedit takes cells and not patterns.
///
/// ALL THREE MASKS ARE VIEW-COLUMN MASKS, not channel masks (XII.5).
/// `hud.State` keeps the rig's own channel-space masks under the same
/// names, and `selGrid` is where they are re-plotted onto the drawn
/// columns — a duet's first DUSK column is CHANNEL 40 but COLUMN
/// `it_channels`. Handing the channel-space mask straight through
/// compiles and walls nothing, which is exactly how the synth seams
/// shipped open.
pub const Grid = struct {
    rows: usize = 64,
    chans: usize = 8,
    sd_mask: u64 = 0,
    /// The armed DUST slots' columns (XIII). A SYN column is its own
    /// DIALECT, so it is its own run: THE MARK cannot span the seam
    /// between it and an IT column, for the same reason a clip refuses
    /// the other document (XII.4). The bytes would copy; the meaning
    /// would not.
    syn_mask: u64 = 0,
    /// ... and the armed DUSK slots' (XIV): the same law, the fourth
    /// dialect — DUST↔DUSK is a wall too.
    dusk_mask: u64 = 0,
    /// The tune's own row grid (`Module.beatRows()` / `barRows()`).
    beat: u8 = 4,
    bar: u8 = 16,

    pub fn kindOf(self: Grid, chan: usize) ColKind {
        return patedit.kindOf(chan, self.sd_mask, self.syn_mask, self.dusk_mask);
    }

    pub fn fieldCount(self: Grid, chan: usize) usize {
        return patedit.fields(self.kindOf(chan)).len;
    }
};

/// The maximal run of SAME-KIND channels containing `chan` — the block's
/// world. Extending stops at its edges, which is the seam made into an
/// arithmetic fact instead of a check scattered over the verbs.
pub fn runBounds(g: Grid, chan: usize) struct { lo: usize, hi: usize } {
    const n = @max(g.chans, 1);
    const c = @min(chan, n - 1);
    const kind = g.kindOf(c);
    var lo = c;
    while (lo > 0 and g.kindOf(lo - 1) == kind) lo -= 1;
    var hi = c;
    while (hi + 1 < n and g.kindOf(hi + 1) == kind) hi += 1;
    return .{ .lo = lo, .hi = hi };
}

/// A normalized block, in the FLATTENED column space of its own run:
/// `col = (chan - lo) * fields_per_chan + field`. Legal because a run
/// is single-kind, and it turns "does this cell fall inside" into two
/// range checks instead of a three-way case on first/middle/last
/// channel.
pub const Rect = struct {
    row0: usize,
    row1: usize,
    col0: usize,
    col1: usize,
    lo: usize, // the run's first channel
    hi: usize, // ... and its last
    nf: usize, // fields per channel inside the run

    pub fn rows(self: Rect) usize {
        return self.row1 - self.row0 + 1;
    }

    pub fn cols(self: Rect) usize {
        return self.col1 - self.col0 + 1;
    }

    /// How many CHANNELS the block touches — what the readout says,
    /// because "3 channels" is a thing a musician can see and
    /// "11 columns" is not.
    pub fn chans(self: Rect) usize {
        const c0 = self.col0 / self.nf;
        const c1 = self.col1 / self.nf;
        return c1 - c0 + 1;
    }

    /// The block's first/last CHANNEL — grid channel numbers, the
    /// space the mute masks live in. NOT `lo`/`hi` (those are the
    /// RUN's bounds); the block's own span lives in the flattened
    /// columns (GOTCHAS: the mark measures columns, masks are
    /// channels). M39's bounce reads these.
    pub fn chanLo(self: Rect) usize {
        return self.lo + self.col0 / self.nf;
    }
    pub fn chanHi(self: Rect) usize {
        return self.lo + self.col1 / self.nf;
    }
};

/// Which rung of the ladder the mark stands on. `free` means it was
/// spanned by hand, so Alt-D starts a fresh ladder from the cursor.
pub const Rung = enum {
    free,
    beat,
    bar,
    rest,
    chan,
    side,

    /// What Alt-D would do NEXT — the hint line's whole job, and the
    /// reason a progressive gesture is discoverable instead of magic.
    /// `null` = the top: the ladder is idempotent there rather than
    /// wrapping, so hammering the key can never silently shrink a
    /// block back to four rows.
    pub fn next(self: Rung) ?Rung {
        return switch (self) {
            .free => .beat,
            .beat => .bar,
            .bar => .rest,
            .rest => .chan,
            .chan => .side,
            .side => null,
        };
    }

    pub fn name(self: Rung) []const u8 {
        return switch (self) {
            .free => "block",
            .beat => "beat",
            .bar => "bar",
            .rest => "rest of pattern",
            .chan => "channel",
            .side => "side",
        };
    }
};

pub const Sel = struct {
    on: bool = false,
    /// The lead is the cursor while this is true (see the header).
    following: bool = false,
    anchor: Pos = .{},
    lead: Pos = .{},
    rung: Rung = .free,
    /// Where the ladder was started, so rung 2 measures from the CURSOR
    /// and not from rung 1's lead — otherwise every press would
    /// compound and "bar" would mean "a bar past the beat".
    root: Pos = .{},
    /// WHICH pattern the block was made in. Opaque here — the reducer
    /// never looks at it — but the caller stamps it and drops the mark
    /// when it stops matching, because a block that survived browsing
    /// would be a rectangle over content it never covered.
    pat: usize = 0,

    pub fn clear(self: *Sel) void {
        self.* = .{};
    }

    pub fn lock(self: *Sel) void {
        self.following = false;
    }

    /// Alt-B: anchor here and start following. Pressing it again while
    /// following re-anchors — the cheapest way to say "no, from here".
    pub fn begin(self: *Sel, g: Grid, cur: Pos) void {
        const p = clampPos(g, cur);
        self.* = .{
            .on = true,
            .following = true,
            .anchor = p,
            .lead = p,
            .rung = .free,
            .root = p,
        };
    }

    /// The cursor moved. Only a FOLLOWING block hears it — a locked one
    /// stays put while the cursor walks away to the paste target, which
    /// is the half of the model text editors do not have.
    pub fn follow(self: *Sel, g: Grid, cur: Pos) void {
        if (!self.on or !self.following) return;
        self.lead = clampToRun(g, self.anchor, cur);
        self.rung = .free;
    }

    /// Alt-E: close the block at the cursor without ever following.
    pub fn markEnd(self: *Sel, g: Grid, cur: Pos) void {
        if (!self.on) {
            self.begin(g, cur);
            self.following = false;
            return;
        }
        self.lead = clampToRun(g, self.anchor, cur);
        self.following = false;
        self.rung = .free;
    }

    /// Is the ladder still about this place? While the cursor is inside what
    /// it marked it goes on; a cursor that went on writing elsewhere means
    /// what is under it (XXXV.4), and so does a block spanned by hand.
    fn climbs(self: *const Sel, g: Grid, cur: Pos) bool {
        const c = clampPos(g, cur);
        return self.on and self.rung != .free and self.contains(g, c.chan, c.field, c.row);
    }

    /// Alt-D: step the ladder, or start one at the cursor.
    pub fn ladder(self: *Sel, g: Grid, cur: Pos) void {
        if (!self.climbs(g, cur)) return self.applyRung(g, clampPos(g, cur), .beat);
        self.applyRung(g, self.root, self.rung.next() orelse self.rung);
    }

    /// Alt-L: the whole channel, again the whole side — IT's own
    /// "mark entire column/pattern", where our "pattern" is the SIDE
    /// (law 3), because the other half is a different dialect.
    pub fn markColumn(self: *Sel, g: Grid, cur: Pos) void {
        if (!self.climbs(g, cur)) return self.applyRung(g, clampPos(g, cur), .chan);
        self.applyRung(g, self.root, if (self.rung == .chan) .side else .chan);
    }

    fn applyRung(self: *Sel, g: Grid, root: Pos, rung: Rung) void {
        const last_row = @max(g.rows, 1) - 1;
        const run = runBounds(g, root.chan);
        const nf = @max(g.fieldCount(root.chan), 1);
        var a = root;
        var l = root;
        switch (rung) {
            // the ladder is never field-granular: these are musical
            // spans, and free select (Alt-B) is the surgical road
            .free, .beat, .bar, .rest => {
                a.field = 0;
                l.field = nf - 1;
                l.row = switch (rung) {
                    .beat => beatEnd(root.row, g.beat, last_row),
                    .bar => beatEnd(root.row, g.bar, last_row),
                    else => last_row,
                };
            },
            .chan => {
                a.field = 0;
                a.row = 0;
                l.field = nf - 1;
                l.row = last_row;
            },
            .side => {
                a = .{ .chan = run.lo, .field = 0, .row = 0 };
                l = .{ .chan = run.hi, .field = nf - 1, .row = last_row };
            },
        }
        self.* = .{
            .on = true,
            .following = false,
            .anchor = a,
            .lead = l,
            .rung = rung,
            .root = root,
        };
    }

    /// The block, normalized. Callers that draw or edit go through this
    /// and never touch anchor/lead directly.
    pub fn rect(self: Sel, g: Grid) ?Rect {
        if (!self.on) return null;
        const run = runBounds(g, self.anchor.chan);
        const nf = @max(g.fieldCount(self.anchor.chan), 1);
        const a_col = flatCol(self.anchor, run.lo, nf);
        const l_col = flatCol(self.lead, run.lo, nf);
        const last_row = @max(g.rows, 1) - 1;
        return .{
            .row0 = @min(@min(self.anchor.row, self.lead.row), last_row),
            .row1 = @min(@max(self.anchor.row, self.lead.row), last_row),
            .col0 = @min(a_col, l_col),
            .col1 = @max(a_col, l_col),
            .lo = run.lo,
            .hi = run.hi,
            .nf = nf,
        };
    }

    /// Is this cell inside the block? The drawing pass asks once per
    /// drawn cell, so it stays two comparisons and no allocation.
    pub fn contains(self: Sel, g: Grid, chan: usize, field: usize, row: usize) bool {
        const r = self.rect(g) orelse return false;
        if (row < r.row0 or row > r.row1) return false;
        if (chan < r.lo or chan > r.hi) return false;
        const col = flatCol(.{ .chan = chan, .field = field }, r.lo, r.nf);
        return col >= r.col0 and col <= r.col1;
    }
};

fn flatCol(p: Pos, lo: usize, nf: usize) usize {
    const c = if (p.chan > lo) p.chan - lo else 0;
    return c * nf + @min(p.field, nf - 1);
}

fn clampPos(g: Grid, p: Pos) Pos {
    const chan = @min(p.chan, @max(g.chans, 1) - 1);
    return .{
        .chan = chan,
        .field = @min(p.field, @max(g.fieldCount(chan), 1) - 1),
        .row = @min(p.row, @max(g.rows, 1) - 1),
    };
}

/// The seam, enforced: a lead outside the anchor's run stops at the
/// run's edge instead of jumping the fence.
fn clampToRun(g: Grid, anchor: Pos, cur: Pos) Pos {
    const p = clampPos(g, cur);
    const run = runBounds(g, anchor.chan);
    const chan = std.math.clamp(p.chan, run.lo, run.hi);
    return .{
        .chan = chan,
        .field = @min(p.field, @max(g.fieldCount(chan), 1) - 1),
        .row = p.row,
    };
}

/// The last row of the grid unit `row` stands in — so a cursor sitting
/// ON a boundary marks exactly one unit, and one sitting inside marks
/// the tail of the one it is in. Ending AT the next boundary instead
/// would hand back a block that straddles two beats, which is never
/// what a musician means by "this beat".
fn beatEnd(row: usize, unit: u8, last_row: usize) usize {
    const u = @max(@as(usize, unit), 1);
    return @min(row - (row % u) + u - 1, last_row);
}

// ------------------------------------------------------------------ tests

const t = std.testing;

const IT8 = Grid{ .rows = 64, .chans = 8, .sd_mask = 0, .beat = 4, .bar = 16 };

test "XII: anchor and lead — following, then locked" {
    var s = Sel{};
    try t.expect(!s.on);
    s.begin(IT8, .{ .chan = 2, .field = 1, .row = 10 });
    try t.expect(s.on and s.following);

    // while following, the lead IS the cursor
    s.follow(IT8, .{ .chan = 3, .field = 0, .row = 14 });
    var r = s.rect(IT8).?;
    try t.expectEqual(@as(usize, 10), r.row0);
    try t.expectEqual(@as(usize, 14), r.row1);
    try t.expectEqual(@as(usize, 5), r.rows());
    try t.expectEqual(@as(usize, 2), r.chans());

    // ENTER locks: the cursor walks away, the block stays put
    s.lock();
    s.follow(IT8, .{ .chan = 7, .field = 0, .row = 40 });
    r = s.rect(IT8).?;
    try t.expectEqual(@as(usize, 14), r.row1);
    try t.expectEqual(@as(usize, 2), r.chans());

    // ESC is the only thing that ends it
    s.clear();
    try t.expect(!s.on);
    try t.expectEqual(@as(?Rect, null), s.rect(IT8));
}

test "XII: the ladder walks the TUNE's grid and tops out" {
    var s = Sel{};
    const cur = Pos{ .chan = 1, .field = 2, .row = 6 };

    // rung 1 — the beat the cursor stands in, ending where it ends
    s.ladder(IT8, cur);
    try t.expectEqual(Rung.beat, s.rung);
    var r = s.rect(IT8).?;
    try t.expectEqual(@as(usize, 6), r.row0);
    try t.expectEqual(@as(usize, 7), r.row1);
    // never field-granular: the whole channel entry, all five IT fields
    try t.expectEqual(@as(usize, 5), r.cols());

    // rung 2 measures from the ROOT, not from rung 1's lead
    s.ladder(IT8, .{ .chan = 1, .field = 4, .row = 7 }); // another cell of the mark
    try t.expectEqual(Rung.bar, s.rung);
    r = s.rect(IT8).?;
    try t.expectEqual(@as(usize, 6), r.row0);
    try t.expectEqual(@as(usize, 15), r.row1);

    s.ladder(IT8, cur); // rest of the pattern
    r = s.rect(IT8).?;
    try t.expectEqual(@as(usize, 6), r.row0);
    try t.expectEqual(@as(usize, 63), r.row1);

    s.ladder(IT8, cur); // the whole channel
    r = s.rect(IT8).?;
    try t.expectEqual(@as(usize, 0), r.row0);
    try t.expectEqual(@as(usize, 1), r.chans());

    s.ladder(IT8, cur); // the whole side
    try t.expectEqual(Rung.side, s.rung);
    r = s.rect(IT8).?;
    try t.expectEqual(@as(usize, 8), r.chans());

    // ... and it STOPS there rather than wrapping back to four rows
    s.ladder(IT8, cur);
    try t.expectEqual(Rung.side, s.rung);
    try t.expectEqual(@as(?Rung, null), s.rung.next());
    try t.expectEqual(@as(usize, 8), s.rect(IT8).?.chans());

    // a tune written in 3 marks in 3 (PHiligt is the file's, not ours)
    const waltz = Grid{ .rows = 48, .chans = 4, .beat = 3, .bar = 12 };
    var w = Sel{};
    w.ladder(waltz, .{ .chan = 0, .field = 0, .row = 4 });
    try t.expectEqual(@as(usize, 5), w.rect(waltz).?.row1); // rows 3..5
    w.ladder(waltz, .{ .chan = 0, .field = 0, .row = 4 });
    try t.expectEqual(@as(usize, 11), w.rect(waltz).?.row1);
}

test "XXXV.4: the ladder goes on inside its mark and begins again outside of it" {
    const g = Grid{ .rows = 64, .chans = 4 };
    var s = Sel{};
    s.ladder(g, .{ .chan = 1, .row = 0 });
    s.ladder(g, .{ .chan = 1, .field = 2, .row = 3 }); // walked, and still inside
    try std.testing.expectEqual(Rung.bar, s.rung);
    try std.testing.expectEqual(@as(usize, 0), s.rect(g).?.row0); // from where it began
    s.ladder(g, .{ .chan = 1, .row = 20 }); // below it
    try std.testing.expectEqual(Rung.beat, s.rung);
    try std.testing.expectEqual(@as(usize, 20), s.rect(g).?.row0);
    s.ladder(g, .{ .chan = 2, .row = 20 }); // beside it
    try std.testing.expectEqual(Rung.beat, s.rung);
    try std.testing.expectEqual(@as(usize, 2), s.rect(g).?.chanLo());

    // ALT+L the same way: the channel, inside of it the side, outside another one
    s.clear();
    s.markColumn(g, .{ .chan = 0, .row = 9 });
    s.markColumn(g, .{ .chan = 3, .row = 9 });
    try std.testing.expectEqual(Rung.chan, s.rung);
    try std.testing.expectEqual(@as(usize, 3), s.rect(g).?.chanLo());
    s.markColumn(g, .{ .chan = 3, .row = 40 });
    try std.testing.expectEqual(Rung.side, s.rung);
    s.markColumn(g, .{ .chan = 0, .row = 0 });
    try std.testing.expectEqual(Rung.chan, s.rung); // all of it is inside: around again
    // a beat's mark widens to its channel, by either key's own road
    s.clear();
    s.ladder(g, .{ .chan = 1, .row = 8 });
    s.markColumn(g, .{ .chan = 1, .row = 9 });
    try std.testing.expectEqual(Rung.chan, s.rung);
    // a block that follows the cursor begins a ladder at it, as ever
    s.begin(g, .{ .chan = 1, .row = 8 });
    s.follow(g, .{ .chan = 1, .row = 30 });
    s.ladder(g, .{ .chan = 1, .row = 30 });
    try std.testing.expectEqual(@as(usize, 30), s.rect(g).?.row0);
}

test "XII: a block never crosses the seam" {
    // channels 0-2 IT, 3-4 SID, 5-7 IT — the M7 hybrid interleaves, so
    // the block's world is the RUN around the anchor, not a half
    const hy = Grid{ .rows = 64, .chans = 8, .sd_mask = 0b11000, .beat = 4, .bar = 16 };

    var s = Sel{};
    s.begin(hy, .{ .chan = 1, .field = 0, .row = 0 });
    s.follow(hy, .{ .chan = 7, .field = 0, .row = 8 }); // way past the wall
    var r = s.rect(hy).?;
    try t.expectEqual(@as(usize, 0), r.lo);
    try t.expectEqual(@as(usize, 2), r.hi); // stopped at the last IT column
    try t.expect(!s.contains(hy, 3, 0, 0)); // the SID side is untouched
    try t.expect(s.contains(hy, 2, 0, 0));

    // anchored on the SID side, the run is the two SID columns — and
    // an SD channel has FOUR fields, not five, which is exactly why the
    // flattened column arithmetic is per-run
    var d = Sel{};
    d.begin(hy, .{ .chan = 3, .field = 0, .row = 0 });
    d.follow(hy, .{ .chan = 0, .field = 0, .row = 0 });
    r = d.rect(hy).?;
    try t.expectEqual(@as(usize, 3), r.lo);
    try t.expectEqual(@as(usize, 4), r.hi);
    try t.expectEqual(@as(usize, 4), r.nf);
    try t.expect(!d.contains(hy, 2, 0, 0));

    // "the whole side" is the run, and stops at the wall too
    d.markColumn(hy, .{ .chan = 3, .field = 0, .row = 0 });
    d.markColumn(hy, .{ .chan = 3, .field = 0, .row = 0 });
    try t.expectEqual(Rung.side, d.rung);
    try t.expectEqual(@as(usize, 2), d.rect(hy).?.chans());
    try t.expect(!d.contains(hy, 5, 0, 0));
}

test "XII.5: each synth is its own run — five dialects, four walls" {
    // the duet view order (rig.columns: PCM · DUSK · DUST · SD), in the
    // mark's own COLUMN space: 0-1 IT, 2-3 DUSK, 4 the ONE armed DUST
    // slot, 5-7 SD
    const zg = Grid{
        .rows = 32,
        .chans = 8,
        .sd_mask = 0b11100000,
        .syn_mask = 0b00010000,
        .dusk_mask = 0b00001100,
        .beat = 4,
        .bar = 16,
    };
    try t.expectEqual(ColKind.it, zg.kindOf(1));
    try t.expectEqual(ColKind.dusk, zg.kindOf(2));
    try t.expectEqual(ColKind.syn, zg.kindOf(4));
    try t.expectEqual(ColKind.sd, zg.kindOf(5));
    // a DUSK column wears the five-field IT face; SD keeps its four —
    // which is why the wall must be the KIND and never the field count
    try t.expectEqual(@as(usize, 5), zg.fieldCount(2));
    try t.expectEqual(@as(usize, 5), zg.fieldCount(4));
    try t.expectEqual(@as(usize, 4), zg.fieldCount(5));

    // an IT drag stops at the DUSK wall
    var s = Sel{};
    s.begin(zg, .{ .chan = 0, .field = 0, .row = 0 });
    s.follow(zg, .{ .chan = 7, .field = 0, .row = 4 });
    var r = s.rect(zg).?;
    try t.expectEqual(@as(usize, 1), r.hi);
    try t.expect(!s.contains(zg, 2, 0, 0));

    // a DUSK drag stops at BOTH its walls: IT on the left, DUST on the
    // right — two synths are two dialects, never one "synth side"
    s.begin(zg, .{ .chan = 3, .field = 0, .row = 0 });
    s.follow(zg, .{ .chan = 0, .field = 0, .row = 0 });
    try t.expectEqual(@as(usize, 2), s.rect(zg).?.lo);
    s.follow(zg, .{ .chan = 7, .field = 0, .row = 0 });
    r = s.rect(zg).?;
    try t.expectEqual(@as(usize, 3), r.hi);
    try t.expect(!s.contains(zg, 4, 0, 0));

    // the ONE armed DUST slot is a run of ONE (m64's own case): the
    // lead can go nowhere left or right, and "the whole side" is that
    // single column
    s.begin(zg, .{ .chan = 4, .field = 0, .row = 0 });
    s.follow(zg, .{ .chan = 7, .field = 2, .row = 3 });
    r = s.rect(zg).?;
    try t.expectEqual(@as(usize, 4), r.lo);
    try t.expectEqual(@as(usize, 4), r.hi);
    try t.expectEqual(@as(usize, 1), r.chans());
    try t.expect(s.contains(zg, 4, 2, 3)); // rows still follow the cursor
    try t.expect(!s.contains(zg, 5, 0, 0));
    s.markColumn(zg, .{ .chan = 4, .field = 0, .row = 0 });
    s.markColumn(zg, .{ .chan = 4, .field = 0, .row = 0 });
    try t.expectEqual(Rung.side, s.rung);
    try t.expectEqual(@as(usize, 1), s.rect(zg).?.chans());

    // ... and the ladder's side on the SD run reaches exactly the SD
    // columns, as it always did
    var d = Sel{};
    d.markColumn(zg, .{ .chan = 6, .field = 0, .row = 0 });
    d.markColumn(zg, .{ .chan = 6, .field = 0, .row = 0 });
    r = d.rect(zg).?;
    try t.expectEqual(@as(usize, 5), r.lo);
    try t.expectEqual(@as(usize, 7), r.hi);
    try t.expectEqual(@as(usize, 3), r.chans());
}

test "XII: contains walks fields, not whole channels" {
    var s = Sel{};
    // just the VOLUME column (IT field 2), four rows of it
    s.begin(IT8, .{ .chan = 1, .field = 2, .row = 4 });
    s.follow(IT8, .{ .chan = 1, .field = 2, .row = 7 });
    try t.expect(s.contains(IT8, 1, 2, 4));
    try t.expect(s.contains(IT8, 1, 2, 7));
    try t.expect(!s.contains(IT8, 1, 1, 4)); // the ins column beside it
    try t.expect(!s.contains(IT8, 1, 3, 4)); // ... and the fx column
    try t.expect(!s.contains(IT8, 1, 2, 8)); // one row past the end
    try t.expect(!s.contains(IT8, 2, 2, 4)); // the next channel

    // spanning two channels fills the MIDDLE of the flattened run: from
    // ch1's vol to ch2's ins is vol/fx/param + note/ins, not a column
    // sliver of each
    s.follow(IT8, .{ .chan = 2, .field = 1, .row = 4 });
    try t.expect(s.contains(IT8, 1, 4, 4)); // ch1 param
    try t.expect(s.contains(IT8, 2, 0, 4)); // ch2 note
    try t.expect(s.contains(IT8, 2, 1, 4)); // ch2 ins
    try t.expect(!s.contains(IT8, 2, 2, 4)); // ... and no further
    try t.expect(!s.contains(IT8, 1, 1, 4)); // nor back before the start
}

test "XII: the hint line's next rung" {
    try t.expectEqualStrings("beat", (Rung.free.next().?).name());
    try t.expectEqualStrings("bar", (Rung.beat.next().?).name());
    try t.expectEqualStrings("rest of pattern", (Rung.bar.next().?).name());
    try t.expectEqualStrings("channel", (Rung.rest.next().?).name());
    try t.expectEqualStrings("side", (Rung.chan.next().?).name());
    try t.expectEqual(@as(?Rung, null), Rung.side.next());
}

// ------------------------------------------------------- the clipboard

/// THE CLIPBOARD's SHAPE (XII phase 2). The cells live in a buffer the
/// caller owns — a whole side of a 256-row pattern is sixteen thousand
/// of them, which is not something the UI state should carry — and this
/// says how to read it: `buf[r * chans + c]`, with `col0..col1` naming
/// the FIELD window in the same flattened space `Rect` uses.
///
/// THE PASTE LAW: a clip remembers WHICH FIELDS it holds, and paste
/// lands them on those same fields. The cursor supplies the row and the
/// channel, never the field — so a volume column cannot land in an
/// effect column, and "paste" never has to ask what you meant.
pub const Clip = struct {
    rows: usize = 0,
    chans: usize = 0,
    col0: usize = 0, // clip-local flattened column (see Rect)
    col1: usize = 0,
    nf: usize = 0, // fields per channel — the kind's field count
    kind: ColKind = .it,
    /// WHICH DOCUMENT it was cut from (XII.4). `kind` says how many
    /// fields a column has; this says whether those bytes are an IT
    /// pattern's or a SID-Wizard PHRASE's — the two spell a note and an
    /// instrument number differently (an SD cell holds an IT note and a
    /// pool index, an SW row holds an SW note byte and a W## number), so
    /// a clip may only ever land back in the document it came from.
    sw: bool = false,

    pub fn empty(self: Clip) bool {
        return self.rows == 0 or self.chans == 0;
    }

    /// Is this clip-local (channel, field) part of what was copied?
    /// The middle channels of a multi-channel clip are full; only the
    /// first and last are cut short, which is the flattened space's
    /// whole point.
    pub fn holds(self: Clip, c: usize, f: usize) bool {
        if (self.nf == 0) return false;
        const col = c * self.nf + f;
        return col >= self.col0 and col <= self.col1;
    }
};

/// Copy ONE field across. Paste is a per-field merge and never a cell
/// assignment: the fields outside the clip's window must survive it.
pub fn copyField(dst: itf.Cell, src: itf.Cell, f: patedit.Field) itf.Cell {
    var o = dst;
    switch (f) {
        .note => o.note = src.note,
        .ins => o.ins = src.ins,
        // the volume column is a PAIR (command + parameter) and moves
        // as one — half of it would be a different command
        .vol => {
            o.volcmd = src.volcmd;
            o.volparam = src.volparam;
        },
        .fx => o.fx = src.fx,
        .param => o.fxparam = src.fxparam,
    }
    return o;
}

pub fn clearField(c: itf.Cell, f: patedit.Field) itf.Cell {
    return copyField(c, .{}, f);
}

/// Is this field unwritten? MIX PASTE's whole question — it fills the
/// gaps and leaves everything that is already playing alone.
pub fn fieldEmpty(c: itf.Cell, f: patedit.Field) bool {
    return switch (f) {
        .note => c.note == 0,
        .ins => c.ins == 0,
        .vol => c.volcmd == .none,
        .fx => c.fx == 0,
        .param => c.fxparam == 0,
    };
}

// -------------------------------------------- THE SW SIDE (XII.4)
//
// A block on the SWM grid edits a SID-Wizard PHRASE, whose row is four
// bytes and not an `itf.Cell`. Rather than write every verb twice, the
// ops carry SW rows in the SD dialect's cell face — the two are the
// same four bytes under different names — so `copyField`, `clearField`,
// `fieldEmpty` and every transform above serve both documents.

/// One phrase row, wearing a cell's face.
pub fn swCell(r: swmod.Row) itf.Cell {
    return .{ .note = r.note, .ins = r.ins, .fx = r.fx, .fxparam = r.val };
}

/// ... and back. The volume pair is not carried: the SD field list has
/// no volume stop, so nothing in a block op can ever have written one.
pub fn swRow(c: itf.Cell) swmod.Row {
    return .{ .note = c.note, .ins = c.ins, .fx = c.fx, .val = c.fxparam };
}

/// A block verb's pitch shift. `top` is the highest byte that IS a
/// pitch in this document — 120 for an IT pattern (its SD columns
/// included: the M7 hybrid stores an IT note and maps it at playback),
/// $5F for a phrase row, whose $6x vibrato and $7E gate-off sit above
/// the notes. Anything past it is a marker, and a marker is never
/// transposed; null means the cell did not move, so no record is owed.
pub fn transposeNote(c: itf.Cell, top: u8, delta: i16) ?itf.Cell {
    if (c.note < 1 or c.note > top) return null;
    var o = c;
    o.note = @intCast(std.math.clamp(@as(i16, c.note) + delta, 1, @as(i16, top)));
    return if (o.note == c.note) null else o;
}

// ------------------------------------ THE SEAM CROSSING (XII.6)
//
// PASTE lands a clip on whatever columns the cursor points at, and the
// five dialects do not agree about what a NOTE is. FOUR of them do:
// `.it`, `.syn` (DUST), `.dusk` and an `.sd` column inside an IT
// document all store the same byte — IT's 1..120, with 253/254/255
// above it — so IT -> DUSK is a copy and not a conversion at all. The
// one real seam is the DOCUMENT: a SID-Wizard PHRASE row spells a note
// 1..$5F, with $6x note-FX and $7E gate-off stacked above the pitches.
//
// Which is why everything here asks about the DOCUMENT and never about
// a `ColKind`: an `.sd` column in an M7 hybrid answers "SID" to the
// kind question and "IT notes" to the spelling one. Reading the
// COLUMN's kind instead of the FILE's is the same mistake the
// transpose rail above was written to pin.

/// The phrase row's gate-off byte — IT's `===` one document over.
/// (`swmod.noteText` draws it, `patedit.swKey` types it.)
const SW_GATE_OFF: u8 = 0x7E;

/// One note byte after the crossing.
///
/// `folded` is the honest half. SW's range is narrower than IT's at
/// BOTH ends — C-1..A#8 against C-0..B-9 — and `swhybrid.mapNote`
/// wraps by OCTAVES rather than clamping, so an out-of-range note
/// keeps its pitch class and changes register. That is the one outcome
/// that is silently wrong to the EAR rather than visibly missing on
/// the page, so the paste counts them and the receipt says so.
pub const Crossed = struct {
    note: u8,
    folded: bool = false,
};

/// A note byte from one document's spelling into the other's. Same
/// document (which includes every IT-side kind wall — IT/DUST/DUSK/SD
/// all hold IT notes) is the identity, empty included.
///
/// A byte with no note meaning on the far side — SW's $6x note-FX, its
/// $7F, an IT byte outside 1..120 — lands EMPTY rather than as itself.
/// A paste replaces a block: a row the seam cannot carry must read
/// blank, not keep whatever happened to be underneath it.
pub fn noteAcross(note: u8, from_sw: bool, to_sw: bool) Crossed {
    if (from_sw == to_sw or note == 0) return .{ .note = note };
    if (to_sw) {
        // IT -> a phrase row
        return switch (note) {
            1...120 => blk: {
                const n = swhy.mapNote(note);
                // what it WOULD have been with no wrapping: the two
                // disagree exactly when an octave was borrowed
                const straight: i16 = @as(i16, note) - 12;
                break :blk .{ .note = n, .folded = straight != @as(i16, n) };
            },
            // all three IT stops are one gate-off here: a SID voice has
            // no NNA to fade into and no sample to cut (swhybrid's own
            // NOTE_FADE/CUT/OFF ruling)
            itf.NOTE_FADE, itf.NOTE_CUT, itf.NOTE_OFF => .{ .note = SW_GATE_OFF },
            else => .{ .note = 0 },
        };
    }
    // ... and a phrase row -> IT. Never folds: 1..$5F maps inside
    // 13..107, which IT holds whole.
    return switch (note) {
        1...0x5F => .{ .note = note + 12 },
        SW_GATE_OFF => .{ .note = itf.NOTE_OFF },
        else => .{ .note = 0 }, // $6x vibrato, $7F, anything else
    };
}

/// Does a destination column take the clip WHOLE, or only its notes?
/// THE PASTE's own question (XII.6) — and it lives here, alone, because
/// two readers ask it: the paste asks per destination column, and the
/// header's CLIP chip asks about the column under the cursor so the
/// answer is on screen while there is still time to move.
///
/// The KIND decides which FIELDS can travel (five dialects, five
/// meanings for the ins and fx bytes); the DOCUMENT decides how the
/// note is SPELLED.
///
/// **AND SD AND SW ARE KIN (XXIV, s139f — m64's ruling:** *"I would
/// like to be able to paste from clipboard to SW or SD columns,
/// regardless if the source was a SD or SW ... SD and SW are the same
/// anyways"*). They are two DOCUMENTS — a hybrid's SID column holds an
/// IT note byte, a module's track an SW one — so XII.6 sent the note
/// across alone and dropped the effect with it. But the law's own
/// reason does not hold for THIS pair: it drops the fx byte because it
/// is "a different language", and between SD and SW it is the SAME
/// language — `sid/sdfx.zig` is the one decoder the player, the SWM
/// export and the grid all share, and `034C` is tone portamento speed
/// $4C on both sides. So the EFFECT crosses verbatim now and the note
/// crosses converted, exactly as it always did.
///
/// The INSTRUMENT still does not cross that seam, and that IS the
/// law's reason standing: the same byte selects the S## pool on the
/// hybrid's side and the module's own bank on the other, so it names a
/// different instrument. `ALT+S` stamps the destination's own bank —
/// the port gesture the receipt points at.
pub const Lands = enum {
    /// Same kind AND same document: every field the clip holds, verbatim.
    whole,
    /// Both sides are SID columns, across the two documents: the note
    /// crosses CONVERTED and the effect VERBATIM; the instrument stays.
    sid_kin,
    /// Anything else: the note alone, converted.
    notes,

    /// Does this field travel? The paste's per-field question, asked in
    /// ONE place so the pre-pass, the loop and the header chip cannot
    /// disagree about it.
    pub fn carries(self: Lands, f: patedit.Field) bool {
        return switch (self) {
            .whole => true,
            .sid_kin => f == .note or f == .fx or f == .param,
            .notes => f == .note,
        };
    }
};

pub fn landsOn(clip: Clip, kind: ColKind, col_sw: bool) Lands {
    if (kind != clip.kind) return .notes;
    if (col_sw == clip.sw) return .whole;
    // the same kind across the two documents. Only the SID columns are
    // kin: an IT channel, a DUST slot and a DUSK slot each live in one
    // document only, so this can be reached by no other kind.
    return if (kind == .sd) .sid_kin else .notes;
}

/// The old two-state question, kept for the readers that only ask
/// "verbatim or not" (the header chip's colour, the receipt's verb).
pub fn landsWhole(clip: Clip, kind: ColKind, col_sw: bool) bool {
    return landsOn(clip, kind, col_sw) == .whole;
}

test "XXIV: SD and SW are kin - the effect crosses, the instrument does not" {
    const sd: Clip = .{ .rows = 1, .chans = 1, .col0 = 0, .col1 = 3, .nf = 4, .kind = .sd, .sw = false };
    const sw: Clip = .{ .rows = 1, .chans = 1, .col0 = 0, .col1 = 3, .nf = 4, .kind = .sd, .sw = true };

    // each lands WHOLE on its own document
    try t.expectEqual(Lands.whole, landsOn(sd, .sd, false));
    try t.expectEqual(Lands.whole, landsOn(sw, .sd, true));
    // ... and KIN on the other's, which is the s139f ruling
    try t.expectEqual(Lands.sid_kin, landsOn(sd, .sd, true));
    try t.expectEqual(Lands.sid_kin, landsOn(sw, .sd, false));
    // what kin carries: the note and the effect PAIR, never the ins
    try t.expect(Lands.sid_kin.carries(.note));
    try t.expect(Lands.sid_kin.carries(.fx));
    try t.expect(Lands.sid_kin.carries(.param));
    try t.expect(!Lands.sid_kin.carries(.ins));
    try t.expect(!Lands.sid_kin.carries(.vol));
    // whole carries everything, notes only the note
    for (patedit.fields(.it)) |f| try t.expect(Lands.whole.carries(f));
    try t.expect(Lands.notes.carries(.note));
    try t.expect(!Lands.notes.carries(.fx));

    // NO OTHER KIND is kin: an IT channel, a DUST slot and a DUSK slot
    // each live in one document, and a cross-KIND paste is notes-only
    // exactly as XII.6 left it
    for ([_]ColKind{ .it, .syn, .dusk }) |k| {
        const c: Clip = .{ .rows = 1, .chans = 1, .col0 = 0, .col1 = 4, .nf = 5, .kind = k, .sw = false };
        try t.expectEqual(Lands.whole, landsOn(c, k, false));
        try t.expectEqual(Lands.notes, landsOn(c, k, true));
        try t.expectEqual(Lands.notes, landsOn(c, .sd, false));
        try t.expectEqual(Lands.notes, landsOn(sd, k, false));
    }
}

/// Where the note sits in a column's field list — 0 in BOTH of them,
/// which is what makes a notes-only paste safe across kinds whose
/// field COUNTS differ (IT has five, SD has four). Pinned by the test
/// below, because the notes-only path indexes with it.
pub const NOTE_FIELD: usize = 0;

test "XII.4: a phrase row and a cell are the same four bytes" {
    const r = swmod.Row{ .note = 0x25, .ins = 0x0C, .fx = 0x11, .val = 0x40 };
    const c = swCell(r);
    try t.expectEqual(@as(u8, 0x25), c.note);
    try t.expectEqual(@as(u8, 0x0C), c.ins);
    try t.expectEqual(@as(u8, 0x11), c.fx);
    try t.expectEqual(@as(u8, 0x40), c.fxparam); // the big-FX value
    try t.expectEqual(r, swRow(c)); // ... and the round trip is exact

    // the four SD fields reach exactly those four bytes and no others
    for (patedit.fields(.sd)) |f| try t.expect(!fieldEmpty(c, f));
    try t.expectEqual(itf.VolCmd.none, swCell(.{}).volcmd);
}

test "XII.4: each document transposes inside its OWN note space" {
    // IT (and the hybrid's SD columns, which hold IT notes): 1..120
    try t.expectEqual(@as(u8, 62), transposeNote(.{ .note = 61 }, 120, 1).?.note);
    try t.expectEqual(@as(u8, 108), transposeNote(.{ .note = 96 }, 120, 12).?.note);
    try t.expectEqual(@as(u8, 120), transposeNote(.{ .note = 119 }, 120, 12).?.note); // the rail
    try t.expect(transposeNote(.{ .note = 120 }, 120, 12) == null); // at it: no record
    try t.expect(transposeNote(.{ .note = itf.NOTE_OFF }, 120, 1) == null); // === is not a pitch

    // SW phrase rows: 1..$5F, with $6x vibrato and $7E gate-off above
    try t.expectEqual(@as(u8, 0x26), transposeNote(.{ .note = 0x25 }, 0x5F, 1).?.note);
    try t.expectEqual(@as(u8, 0x5F), transposeNote(.{ .note = 0x5E }, 0x5F, 12).?.note);
    try t.expect(transposeNote(.{ .note = 0x64 }, 0x5F, 1) == null); // a vibrato byte
    try t.expect(transposeNote(.{ .note = 0x7E }, 0x5F, -1) == null); // gate off
    // ... and the IT rail is NOT the SW one: a hybrid SD cell at IT note
    // 96 moves, where the SW rail would have refused it (the bug this
    // pair pins — ALT+Q used to read the COLUMN's kind, not the file's)
    try t.expect(transposeNote(.{ .note = 96 }, 0x5F, 1) == null);
    try t.expect(transposeNote(.{ .note = 96 }, 120, 1) != null);
}

test "XII.6: the note is field 0 in EVERY dialect" {
    // what makes a notes-only paste legal across kinds whose field
    // COUNTS differ — the loop indexes with NOTE_FIELD and never has to
    // ask which list it is walking
    for ([_]ColKind{ .it, .sd, .syn, .dusk }) |k| {
        try t.expectEqual(patedit.Field.note, patedit.fields(k)[NOTE_FIELD]);
        try t.expectEqual(patedit.Field.note, patedit.fieldAt(k, NOTE_FIELD));
    }
    // ... and the two lists really are different lengths
    try t.expectEqual(@as(usize, 5), patedit.fields(.it).len);
    try t.expectEqual(@as(usize, 4), patedit.fields(.sd).len);
}

test "XII.6: inside ONE document a note byte does not convert at all" {
    // IT / DUST / DUSK / hybrid-SD are four kinds and ONE spelling, so
    // the crossing between them is the identity — markers, note-FX
    // bytes and empties included. This is why an IT block lands on a
    // DUSK column with nothing lost but the fields.
    for ([_]u8{ 0, 1, 49, 61, 120, itf.NOTE_FADE, itf.NOTE_CUT, itf.NOTE_OFF }) |n| {
        try t.expectEqual(n, noteAcross(n, false, false).note);
        try t.expect(!noteAcross(n, false, false).folded);
    }
    for ([_]u8{ 0, 1, 0x5F, 0x6A, SW_GATE_OFF, 0x7F }) |n| {
        try t.expectEqual(n, noteAcross(n, true, true).note);
        try t.expect(!noteAcross(n, true, true).folded);
    }
}

test "XII.6: across the document seam the NOTE NAME survives, or it FOLDS" {
    // The -12 offset is exactly the two octave bases (IT note 1 = C-0,
    // SW note 1 = C-1), so inside SW's window the crossing is
    // name-preserving both ways — C-5 stays C-5.
    var ib: [3]u8 = undefined;
    var sb: [3]u8 = undefined;
    for ([_]u8{ 13, 49, 61, 96, 107 }) |it_n| {
        const x = noteAcross(it_n, false, true);
        try t.expect(!x.folded);
        try t.expectEqualStrings(itf.noteText(it_n, &ib), swmod.noteText(x.note, &sb));
        // ... and back again, exactly
        try t.expectEqual(it_n, noteAcross(x.note, true, false).note);
    }

    // THE RAILS: C-1 (13) and A#8 (107) are the last notes that fit.
    try t.expectEqual(@as(u8, 1), noteAcross(13, false, true).note);
    try t.expectEqual(@as(u8, 0x5F), noteAcross(107, false, true).note);

    // BELOW the window IT's C-0..B-0 borrow an octave UP...
    try t.expect(noteAcross(1, false, true).folded);
    try t.expectEqual(@as(u8, 1), noteAcross(1, false, true).note); // C-0 -> C-1
    try t.expect(noteAcross(12, false, true).folded);
    try t.expectEqual(@as(u8, 12), noteAcross(12, false, true).note); // B-0 -> B-1

    // ... and ABOVE it B-8/B-9 borrow one and two octaves DOWN, both
    // landing on B-7: the fold keeps the pitch CLASS and moves the
    // register, which is why the receipt has to speak it.
    try t.expect(noteAcross(108, false, true).folded);
    try t.expectEqual(@as(u8, 84), noteAcross(108, false, true).note);
    try t.expect(noteAcross(120, false, true).folded);
    try t.expectEqual(@as(u8, 84), noteAcross(120, false, true).note);
    try t.expectEqualStrings("B-7", swmod.noteText(84, &sb));

    // the other direction NEVER folds — 1..$5F lands inside 13..107
    for ([_]u8{ 1, 0x30, 0x5F }) |sw_n|
        try t.expect(!noteAcross(sw_n, true, false).folded);
}

test "XII.6: the stops cross the seam, the note-FX bytes do not" {
    // IT has three ways to stop a note and a SID voice has one: all
    // three become the phrase row's gate-off.
    for ([_]u8{ itf.NOTE_FADE, itf.NOTE_CUT, itf.NOTE_OFF }) |n|
        try t.expectEqual(SW_GATE_OFF, noteAcross(n, false, true).note);
    try t.expectEqual(itf.NOTE_OFF, noteAcross(SW_GATE_OFF, true, false).note);

    // SW's note column also holds things that are not notes at all.
    // They land EMPTY, never as themselves and never as a leftover:
    // a paste replaces a block.
    for ([_]u8{ 0x60, 0x6A, 0x6F, 0x78, 0x7D, 0x7F }) |n|
        try t.expectEqual(@as(u8, 0), noteAcross(n, true, false).note);
    // ... and the same rule for an IT byte that is not a note either
    for ([_]u8{ 121, 200, 252 }) |n|
        try t.expectEqual(@as(u8, 0), noteAcross(n, false, true).note);
    // an empty stays empty in both directions
    try t.expectEqual(@as(u8, 0), noteAcross(0, false, true).note);
    try t.expectEqual(@as(u8, 0), noteAcross(0, true, false).note);
}

test "XII.6: landsWhole asks the KIND and the DOCUMENT, and needs both" {
    const it_clip = Clip{ .rows = 1, .chans = 1, .nf = 5, .col1 = 4, .kind = .it, .sw = false };
    try t.expect(landsWhole(it_clip, .it, false)); // home
    try t.expect(!landsWhole(it_clip, .dusk, false)); // another kind
    try t.expect(!landsWhole(it_clip, .syn, false));
    try t.expect(!landsWhole(it_clip, .sd, false));

    // THE HYBRID's trap: an .sd column inside an IT song and an .sd
    // column inside an SWM answer the KIND question identically and
    // the DOCUMENT question differently — a clip cut from one takes
    // every field on the first and only the note on the second.
    const sd_it = Clip{ .rows = 1, .chans = 1, .nf = 4, .col1 = 3, .kind = .sd, .sw = false };
    const sd_sw = Clip{ .rows = 1, .chans = 1, .nf = 4, .col1 = 3, .kind = .sd, .sw = true };
    try t.expect(landsWhole(sd_it, .sd, false));
    try t.expect(!landsWhole(sd_it, .sd, true));
    try t.expect(landsWhole(sd_sw, .sd, true));
    try t.expect(!landsWhole(sd_sw, .sd, false));
}

test "XII: paste is a per-field merge, and vol moves as a pair" {
    const src = itf.Cell{ .note = 49, .ins = 3, .volcmd = .vol, .volparam = 40, .fx = 7, .fxparam = 0x12 };
    const dst = itf.Cell{ .note = 61, .ins = 9 };

    // one field at a time — everything else survives
    var o = copyField(dst, src, .note);
    try t.expectEqual(@as(u8, 49), o.note);
    try t.expectEqual(@as(u8, 9), o.ins); // untouched

    // the volume PAIR travels together
    o = copyField(dst, src, .vol);
    try t.expectEqual(itf.VolCmd.vol, o.volcmd);
    try t.expectEqual(@as(u8, 40), o.volparam);
    try t.expectEqual(@as(u8, 61), o.note);

    // fx and its param are separate fields (the cursor stops on both)
    o = copyField(dst, src, .fx);
    try t.expectEqual(@as(u8, 7), o.fx);
    try t.expectEqual(@as(u8, 0), o.fxparam);

    // clear is the same road with an empty source
    o = clearField(src, .vol);
    try t.expectEqual(itf.VolCmd.none, o.volcmd);
    try t.expectEqual(@as(u8, 0), o.volparam);
    try t.expectEqual(@as(u8, 49), o.note);

    // ... and MIX PASTE's question
    try t.expect(fieldEmpty(dst, .vol));
    try t.expect(!fieldEmpty(dst, .note));
    try t.expect(!fieldEmpty(src, .fx));
}

test "XII: a clip remembers which fields it holds" {
    // two IT channels, from ch0's VOL to ch1's INS
    const c = Clip{ .rows = 4, .chans = 2, .nf = 5, .col0 = 2, .col1 = 1 * 5 + 1, .kind = .it };
    try t.expect(!c.empty());
    try t.expect(!c.holds(0, 0)); // ch0 note — before the window
    try t.expect(!c.holds(0, 1)); // ch0 ins
    try t.expect(c.holds(0, 2)); // ch0 vol — the start
    try t.expect(c.holds(0, 4)); // ch0 param
    try t.expect(c.holds(1, 0)); // ch1 note
    try t.expect(c.holds(1, 1)); // ch1 ins — the end
    try t.expect(!c.holds(1, 2)); // ch1 vol — past it
    try t.expect((Clip{}).empty());
}

test "Rect.chanLo/chanHi: the block's channels, never the run's (M39)" {
    // a one-channel block inside a wide run: lo/hi span the RUN,
    // the block's own channel comes from the flattened columns
    const r = Rect{ .row0 = 0, .row1 = 3, .col0 = 4, .col1 = 7, .lo = 2, .hi = 9, .nf = 4 };
    try t.expectEqual(@as(usize, 3), r.chanLo());
    try t.expectEqual(@as(usize, 3), r.chanHi());
    try t.expectEqual(@as(usize, 1), r.chans());
    // a three-channel block starting mid-run
    const r2 = Rect{ .row0 = 0, .row1 = 0, .col0 = 5, .col1 = 14, .lo = 1, .hi = 9, .nf = 5 };
    try t.expectEqual(@as(usize, 2), r2.chanLo());
    try t.expectEqual(@as(usize, 3), r2.chanHi());
}
