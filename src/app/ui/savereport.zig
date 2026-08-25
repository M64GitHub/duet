//! THE SAVE REPORT (M27 ruling 4, VIII.5) — what the save just kept
//! that nothing plays, as a pure movy-free reducer in the ordedit /
//! exportedit mold: the derivation is a value, the popup only draws it,
//! and the unit tests run from the player root with no terminal near
//! them.
//!
//! **THE FACT IT REPORTS**: a pattern that HOLDS CONTENT and that no
//! orderlist position names. m64's ask, verbatim: *"Then we make a new
//! popup: SAVE REPORT — IF there are patterns that SID-Wizard would
//! have discarded, we list them, so the user can clear them manually
//! when he wants a smaller file."*
//!
//! **Why it exists at all is the SW half.** IT's rule — write any
//! pattern that holds content, orderlist or not — is what both formats
//! get here (M27 ruling 4), but SID-Wizard's own editor DISCARDS an
//! unplaced phrase at save. So the destructive rule becomes
//! information: we keep them, and we say they are there. And because
//! **SWM has no sparse pattern table** (`patamo` is a count and the C64
//! walks the blocks in order), one unplaced phrase at a high number
//! drags every empty phrase below it into the file — which is why the
//! SW half of the report also carries the two COUNTS.
//!
//! The report is a SNAPSHOT taken at save time, not a live derivation:
//! it says what the file that was just written contains, and it must
//! not change under the popup while somebody reads it.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const itf = duet.it.format;
const itw = duet.it.writer;
const swmod = duet.sid.swmod;

/// Which namespace a line names. They are different address spaces with
/// different rules, and the popup says which one it is talking about.
pub const Kind = enum { it, sw };

/// One line of the report.
pub const Line = struct {
    kind: Kind,
    /// as DISPLAYED — an IT pattern is 0-based, an SW phrase 1-based
    num: u16,
    rows: u16,
    /// rows holding anything (what "content" means, counted)
    used: u16,
    /// the bytes this pattern's data occupies in the file just written
    bytes: u32,
};

/// How many lines the popup can hold. Past this the report still COUNTS
/// everything (and CLEAR ALL still clears everything — it walks the
/// module, never this list); the popup says how many it did not list,
/// because a silent cap reads as "that was all of them".
pub const LIST_CAP: usize = 64;

pub const Report = struct {
    list: [LIST_CAP]Line = undefined,
    n_listed: usize = 0,
    n_it: usize = 0,
    n_sw: usize = 0,
    /// pattern-data bytes the unplaced patterns occupy in the file
    bytes: usize = 0,
    /// SW only, and the number that makes CLEAR ALL worth pressing:
    /// `patamo` as saved, and what it would be with these cleared.
    sw_count: usize = 0,
    sw_count_after: usize = 0,

    pub fn total(self: *const Report) usize {
        return self.n_it + self.n_sw;
    }
    pub fn any(self: *const Report) bool {
        return self.total() > 0;
    }
    /// Phrases that exist ONLY because something above them does — the
    /// empty ones SWM has to write to reach the high number.
    pub fn swDragged(self: *const Report) usize {
        return self.sw_count -| self.sw_count_after;
    }
};

// ------------------------------------------------------------ IT side

/// Does any order position name this pattern? `+++` ($FE) and `---`
/// ($FF) name none, and they cannot collide with a pattern number
/// because `PATTERNS_MAX` stops below them.
pub fn itPlaced(m: *const itf.Module, idx: usize) bool {
    if (idx > 0xFD) return false;
    for (m.orders) |o| if (o == idx) return true;
    return false;
}

/// Content that nothing plays. `isBlank` is THE SLOT LAW's own
/// predicate (VIII.1), so this is the writer's emptiness rule read
/// through the orderlist — the report and the file can never disagree
/// about what "holds something" means.
pub fn itUnplaced(m: *const itf.Module, idx: usize) bool {
    if (idx >= m.patterns.len) return false;
    return !m.patterns[idx].isBlank() and !itPlaced(m, idx);
}

/// Rows with any non-empty cell.
pub fn itRowsUsed(pat: *const itf.Pattern) u16 {
    var n: u16 = 0;
    var row: usize = 0;
    while (row < pat.rows) : (row += 1) {
        var chan: usize = 0;
        while (chan < itf.MAX_CHANNELS) : (chan += 1) {
            if (!pat.at(row, chan).isEmpty()) {
                n += 1;
                break;
            }
        }
    }
    return n;
}

// ------------------------------------------------------------ SW side

/// Does any sequence — of any subtune, on any track — place this
/// phrase? `$00` plays as phrase 1 (the player's own floor), which is
/// `highestPlacedPattern`'s rule read one phrase at a time.
pub fn swPlaced(sm: *const swmod.SwModule, idx: usize) bool {
    const num = idx + 1;
    for (sm.sequences) |seq| {
        var it = swmod.SeqIter{ .seq = seq };
        while (it.next()) |s| switch (s.entry) {
            .pattern => |p| if (@max(@as(usize, p), 1) == num) return true,
            else => {},
        };
    }
    return false;
}

pub fn swUnplaced(sm: *const swmod.SwModule, idx: usize) bool {
    if (idx >= sm.patterns.len) return false;
    return !sm.patternIsBlank(idx) and !swPlaced(sm, idx);
}

pub fn swRowsUsed(pat: *const swmod.Pattern) u16 {
    var n: u16 = 0;
    for (pat.rows_data) |r| {
        if (r.note != 0 or r.ins != 0 or r.fx != 0 or r.val != 0) n += 1;
    }
    return n;
}

/// `patamo` if every unplaced phrase were cleared — `patternCount`
/// with the report's own predicate folded into the emptiness test. The
/// placement floor still applies, which is why this can never drop
/// below the highest phrase somebody arranged.
pub fn swCountAfterClear(sm: *const swmod.SwModule) usize {
    var n = sm.patterns.len;
    while (n > 1 and (sm.patternIsBlank(n - 1) or swUnplaced(sm, n - 1))) n -= 1;
    return @max(n, @max(sm.highestPlacedPattern(), 1));
}

// -------------------------------------------------------------- build

/// Take the report. `gpa` is only used to measure IT patterns through
/// the writer's own packer, so the byte number is the file's, not an
/// estimate of it; a measurement that fails counts as 0 bytes rather
/// than failing the save that just succeeded.
pub fn build(
    gpa: std.mem.Allocator,
    m: ?*const itf.Module,
    sm: ?*const swmod.SwModule,
) Report {
    var r: Report = .{};
    if (m) |mod| {
        for (mod.patterns, 0..) |*pat, i| {
            if (!itUnplaced(mod, i)) continue;
            const bytes = itw.patternPackedLen(gpa, pat);
            r.n_it += 1;
            r.bytes += bytes;
            if (r.n_listed < LIST_CAP) {
                r.list[r.n_listed] = .{
                    .kind = .it,
                    .num = @intCast(i),
                    .rows = pat.rows,
                    .used = itRowsUsed(pat),
                    .bytes = @intCast(bytes),
                };
                r.n_listed += 1;
            }
        }
    }
    if (sm) |mod| {
        r.sw_count = mod.patternCount();
        r.sw_count_after = swCountAfterClear(mod);
        for (mod.patterns, 0..) |*pat, i| {
            if (!swUnplaced(mod, i)) continue;
            const bytes = swmod.patternStreamLen(pat.rows_data);
            r.n_sw += 1;
            r.bytes += bytes;
            if (r.n_listed < LIST_CAP) {
                r.list[r.n_listed] = .{
                    .kind = .sw,
                    .num = @intCast(i + 1), // SW numbers phrases from 1
                    .rows = @intCast(pat.rows_data.len),
                    .used = swRowsUsed(pat),
                    .bytes = @intCast(bytes),
                };
                r.n_listed += 1;
            }
        }
    }
    return r;
}

/// One list line as the popup draws it — text, so a dump can read it.
pub fn lineText(l: Line, buf: []u8) []const u8 {
    // `used/rows` is the rack's own `2F/40` idiom (VIII.3), and both
    // halves are HEX because a row count is a LENGTH — VII.1's rule.
    // Showing one of them in base 10 beside the other would read as
    // "64 used of 40", which is the exact confusion the sweep removed.
    return (switch (l.kind) {
        .it => std.fmt.bufPrint(buf, "PAT {X:0>2}     {X:0>2}/{X:0>2} rows  {d:>6} bytes", .{
            l.num, l.used, l.rows, l.bytes,
        }),
        .sw => std.fmt.bufPrint(buf, "PHRASE {X:0>2}  {X:0>2}/{X:0>2} rows  {d:>6} bytes", .{
            l.num, l.used, l.rows, l.bytes,
        }),
    }) catch "";
}

/// The headline, in whichever voice the session's halves ask for.
pub fn headline(r: *const Report, buf: []u8) []const u8 {
    if (r.n_it > 0 and r.n_sw > 0)
        return std.fmt.bufPrint(buf, "{d} patterns + {d} phrases hold content nothing plays", .{
            r.n_it, r.n_sw,
        }) catch "";
    if (r.n_sw > 0)
        return std.fmt.bufPrint(buf, "{d} phrase{s} hold{s} content no orderlist places", .{
            r.n_sw, plural(r.n_sw), verb(r.n_sw),
        }) catch "";
    return std.fmt.bufPrint(buf, "{d} pattern{s} hold{s} content no orderlist places", .{
        r.n_it, plural(r.n_it), verb(r.n_it),
    }) catch "";
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

fn verb(n: usize) []const u8 {
    return if (n == 1) "s" else "";
}

// ---------------------------------------------------------------- tests

const t = std.testing;

test "VIII.5: the report is content minus the orderlist, and blanks never count" {
    const m = try itf.Module.createSeeded(t.allocator, "r");
    defer m.deinit();
    var pcm = [_]i16{ 1, 2, 3, 4 };
    _ = try m.appendSample("beep", "", 8363, 1, &pcm);

    // pattern 00 is placed and empty; 05 holds a note nothing places;
    // 07 is placed AND holds one; 09 is empty and unplaced
    try m.materializePattern(5);
    m.patterns[5].cells[0] = .{ .note = 61, .ins = 1 };
    m.patterns[5].cells[3 * itf.MAX_CHANNELS + 1] = .{ .note = 49, .ins = 1 };
    try m.materializePattern(7);
    m.patterns[7].cells[0] = .{ .note = 61, .ins = 1 };
    try t.expect(m.insertOrder(1, 7));
    try m.materializePattern(9);

    try t.expect(itUnplaced(m, 5));
    try t.expect(!itUnplaced(m, 7)); // placed
    try t.expect(!itUnplaced(m, 9)); // materialized, but still blank
    try t.expect(!itUnplaced(m, 0)); // placed and blank: not content

    const r = build(t.allocator, m, null);
    try t.expectEqual(@as(usize, 1), r.total());
    try t.expectEqual(@as(usize, 1), r.n_listed);
    try t.expectEqual(@as(u16, 5), r.list[0].num);
    try t.expectEqual(@as(u16, 2), r.list[0].used); // two rows carry a note
    var lb: [64]u8 = undefined;
    // 64 row terminators + two 4-byte cells: the writer's own count
    try t.expectEqualStrings("PAT 05     02/40 rows      72 bytes", lineText(r.list[0], &lb));
    try t.expectEqual(@as(u16, 64), r.list[0].rows);
    try t.expect(r.list[0].bytes > 0); // the writer's own measurement
    try t.expectEqual(@as(usize, r.list[0].bytes), r.bytes);

    // ... and placing it makes the report empty again, with no edit
    try t.expect(m.insertOrder(1, 5));
    const r2 = build(t.allocator, m, null);
    try t.expect(!r2.any());
}

test "VIII.5: an SW phrase reports the COUNT it drags with it" {
    const gpa = t.allocator;
    const sm = try swmod.createTemplate(gpa, 1);
    defer sm.deinit();
    // the VIII.4 template: 01 02 03 placed, all empty -> nothing to say
    const clean = build(gpa, null, sm);
    try t.expect(!clean.any());
    try t.expectEqual(@as(usize, 3), clean.sw_count);

    // a note in phrase 0A, which no sequence places: SWM has no sparse
    // table, so the file must now declare TEN phrases to reach it
    var rows: [64]swmod.Row = @splat(.{});
    rows[0] = .{ .note = 0x25, .ins = 1 };
    try t.expect(sm.setPatternRows(9, &rows));
    try t.expect(swUnplaced(sm, 9));
    try t.expect(!swPlaced(sm, 9));
    try t.expect(swPlaced(sm, 0)); // phrase 01 is on track 0

    const r = build(gpa, null, sm);
    try t.expectEqual(@as(usize, 1), r.n_sw);
    try t.expectEqual(@as(u16, 0x0A), r.list[0].num); // 1-based, as shown
    try t.expectEqual(@as(u16, 1), r.list[0].used);
    try t.expectEqual(@as(usize, 10), r.sw_count);
    try t.expectEqual(@as(usize, 3), r.sw_count_after);
    try t.expectEqual(@as(usize, 7), r.swDragged());
}

test "VIII.5: the list caps, the COUNTS do not" {
    const m = try itf.Module.createSeeded(t.allocator, "cap");
    defer m.deinit();
    var pcm = [_]i16{ 1, 2 };
    _ = try m.appendSample("s", "", 8363, 1, &pcm);
    for (1..LIST_CAP + 8) |i| {
        try m.materializePattern(i);
        m.patterns[i].cells[0] = .{ .note = 61, .ins = 1 };
    }
    const r = build(t.allocator, m, null);
    try t.expectEqual(LIST_CAP + 7, r.total()); // every one of them counted
    try t.expectEqual(LIST_CAP, r.n_listed); // ... and the popup says so
}
