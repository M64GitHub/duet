//! ONE CLIPBOARD, THE FOLDER (XXXIV.3, m64's design) — what ALT+C copies is
//! a FILE in `~/.local/share/duet/clipboard/`, so every DUET on this machine
//! can paste it, today's and tomorrow's. This file knows the folder, the
//! names and the header; what an item HOLDS is `clipitem.zig`'s business.
//!
//! THE NAME IS THE ORDER. A file is called by its COPY ID and its RING
//! (`000653…-pattern.clip`), and ids only grow, so the newest file of all is
//! the CURRENT item in every DUET and no second file has to say so.
//!
//! ONE RING A FAMILY, its newest 16 kept. An identical copy moves to the top:
//! its older file goes. Files go only after the new one is in place.
//!
//! TWO DUETS AT THE SAME MOMENT. An id is claimed by creating its temp file
//! EXCLUSIVELY, and then looking whether somebody finished under that id
//! before the claim. Every id is a temp file or a finished one at any
//! moment, so no two writers ever hold the same one, and nothing is locked.
//!
//! THE HEADER IS FROZEN: the first 256 bytes of every item, whatever its
//! ring and format, so any DUET can LIST what any other one copied. A later
//! field comes out of `later`, where 0 = an older DUET wrote it. The body
//! behind it has a format version, and a newer one is refused, not guessed.
//!
//! Everything here works over a directory handle and draws nothing, so the
//! tests below run in a temp folder.

const std = @import("std");
const builtin = @import("builtin");

comptime {
    // the header is written as it stands in memory
    std.debug.assert(builtin.cpu.arch.endian() == .little);
}

/// How many items a ring keeps.
pub const KEEP = 16;
/// The largest item that becomes a file (m64: per ITEM, no limit on a ring).
pub const MAX_ITEM: usize = 64 << 20;
/// A temp file older than this was left behind by a DUET that died.
const STALE_NS: i128 = 24 * std.time.ns_per_hour;

const MAGIC = "DUETCLIP".*;
pub const HEAD_LEN = 256;

/// What an item is. The tag's name is in the file's name and in its header.
pub const Ring = enum { pattern, sample, instrument, sw, dust, dusk };

pub const Header = extern struct {
    magic: [8]u8 = MAGIC,
    /// The body's format version, counted per ring (`clipitem.format`).
    format: u32 = 0,
    /// Where the body starts.
    head_len: u32 = HEAD_LEN,
    id: u64 = 0,
    /// When it was copied, unix seconds. (The id is a clock too, but one
    /// that never goes back.)
    time: i64 = 0,
    body_len: u64 = 0,
    body_hash: u64 = 0,
    ring: [12]u8 = @splat(0),
    /// A pattern: the columns it came from, `fxacross.Dialect`'s own word.
    kind: [4]u8 = @splat(0),
    /// Where it was: "P13 00-05", "W03".
    at: [16]u8 = @splat(0),
    /// "4 CH x 32", "3 samples, 120 KB".
    size: [24]u8 = @splat(0),
    /// The instrument's name, or a pattern's first notes.
    name: [64]u8 = @splat(0),
    /// The song it came from.
    song: [64]u8 = @splat(0),
    later: [24]u8 = @splat(0),

    /// null = a ring this DUET does not know (a newer one copied it).
    pub fn ringOf(self: *const Header) ?Ring {
        return std.meta.stringToEnum(Ring, text(&self.ring));
    }
};

comptime {
    std.debug.assert(@sizeOf(Header) == HEAD_LEN);
}

/// One of the header's texts.
pub fn text(field: []const u8) []const u8 {
    return std.mem.sliceTo(field, 0);
}

/// ... and into it: what does not fit is cut, never in the middle of a
/// UTF-8 character, and a control byte (an old module's name may hold one)
/// is a space.
pub fn setText(field: []u8, s: []const u8) void {
    var n = @min(field.len, s.len);
    if (n < s.len) while (n > 0 and s[n] & 0xC0 == 0x80) : (n -= 1) {};
    @memset(field, 0);
    for (field[0..n], s[0..n]) |*d, c| d.* = if (c < 0x20) ' ' else c;
}

pub const Ref = struct { id: u64, ring: ?Ring };

// ------------------------------------------------------------- the names

const NAME_MAX = 16 + 1 + 32 + EXT.len;
const EXT = ".clip";
const TMP = ".tmp";
const TMP_LEN = 16 + TMP.len;

fn fileName(buf: *[NAME_MAX]u8, id: u64, ring: Ring) []const u8 {
    return std.fmt.bufPrint(buf, "{x:0>16}-{s}" ++ EXT, .{ id, @tagName(ring) }) catch unreachable;
}

fn tmpName(buf: *[TMP_LEN]u8, id: u64) []const u8 {
    return std.fmt.bufPrint(buf, "{x:0>16}" ++ TMP, .{id}) catch unreachable;
}

fn parseName(n: []const u8) ?Ref {
    if (n.len < 16 + 1 + 1 + EXT.len or n[16] != '-' or !std.mem.endsWith(u8, n, EXT)) return null;
    return .{
        .id = std.fmt.parseInt(u64, n[0..16], 16) catch return null,
        .ring = std.meta.stringToEnum(Ring, n[17 .. n.len - EXT.len]),
    };
}

/// The newest item of all, by its name alone: the current one.
pub fn newest(d: std.fs.Dir) ?Ref {
    var best: ?Ref = null;
    var it = d.iterate();
    while (it.next() catch null) |e| {
        const r = parseName(e.name) orelse continue;
        if (best == null or r.id > best.?.id) best = r;
    }
    return best;
}

/// One ring's ids, newest first — the newest `buf.len` of them.
pub fn list(d: std.fs.Dir, ring: Ring, buf: []u64) []u64 {
    var n: usize = 0;
    var it = d.iterate();
    while (it.next() catch null) |e| {
        const r = parseName(e.name) orelse continue;
        if ((r.ring orelse continue) != ring) continue;
        if (n == buf.len) {
            if (r.id <= buf[n - 1]) continue;
        } else n += 1;
        var i = n - 1;
        while (i > 0 and buf[i - 1] < r.id) : (i -= 1) buf[i] = buf[i - 1];
        buf[i] = r.id;
    }
    return buf[0..n];
}

// ---------------------------------------------------------------- a write

/// Write one item. `head` says what it is; its id, length and hash are
/// filled in here (`head.id` going in is the clock: the id is that or more).
/// Returns how many the ring holds now.
pub fn write(d: std.fs.Dir, head: *Header, body: []const u8) !usize {
    if (body.len > MAX_ITEM) return error.TooBig;
    const ring = head.ringOf() orelse return error.BadRing;
    head.body_len = body.len;
    head.body_hash = std.hash.XxHash64.hash(0, body);

    const f = try claim(d, &head.id);
    var tb: [TMP_LEN]u8 = undefined;
    const tmp = tmpName(&tb, head.id);
    errdefer d.deleteFile(tmp) catch {};
    {
        defer f.close();
        try f.writeAll(std.mem.asBytes(head));
        try f.writeAll(body);
    }
    var nb: [NAME_MAX]u8 = undefined;
    try d.rename(tmp, fileName(&nb, head.id, ring));

    // It is in place; now the old ones. Only an OLDER twin goes: two DUETs
    // copying the same thing at once must not each delete the other's.
    var ids: [4 * KEEP]u64 = undefined;
    var kept: usize = 0;
    for (list(d, ring, &ids)) |id| {
        const twin = id < head.id and if (readHeader(d, .{ .id = id, .ring = ring })) |o|
            o.body_len == head.body_len and o.body_hash == head.body_hash
        else |_|
            false;
        if (twin or kept == KEEP) {
            d.deleteFile(fileName(&nb, id, ring)) catch {};
        } else kept += 1;
    }
    sweep(d);
    return kept;
}

/// The temp file of an id nobody else has, this one or the next free one.
fn claim(d: std.fs.Dir, id: *u64) !std.fs.File {
    if (newest(d)) |r| id.* = @max(id.*, r.id +| 1);
    var tries: usize = 0;
    while (tries < 1000) : (tries += 1) {
        var tb: [TMP_LEN]u8 = undefined;
        const tmp = tmpName(&tb, id.*);
        const f = d.createFile(tmp, .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => { // another DUET is writing under it
                id.* += 1;
                continue;
            },
            else => return err,
        };
        const top = newest(d) orelse return f;
        if (top.id < id.*) return f;
        // one finished between our look and our claim
        f.close();
        d.deleteFile(tmp) catch {};
        id.* = top.id +| 1;
    }
    return error.NoId;
}

/// Temp files a dead DUET left. Never a young one: it is being written.
fn sweep(d: std.fs.Dir) void {
    var old: [8][TMP_LEN]u8 = undefined;
    var n: usize = 0;
    const now = std.time.nanoTimestamp();
    var it = d.iterate();
    while (it.next() catch null) |e| {
        if (n == old.len) break;
        if (e.name.len != TMP_LEN or !std.mem.endsWith(u8, e.name, TMP)) continue;
        const s = d.statFile(e.name) catch continue;
        if (now - s.mtime < STALE_NS) continue;
        @memcpy(&old[n], e.name);
        n += 1;
    }
    for (old[0..n]) |*name| d.deleteFile(name) catch {};
}

// ----------------------------------------------------------------- a read

pub const ReadError = error{
    /// The file is not there any more: an identical copy moved to the top.
    Gone,
    /// Cut short, or its bytes are not the ones that were written.
    Damaged,
    /// A newer DUET wrote it.
    Newer,
    Unreadable,
    OutOfMemory,
};

fn open(d: std.fs.Dir, r: Ref, h: *Header) ReadError!std.fs.File {
    const ring = r.ring orelse return error.Newer;
    var nb: [NAME_MAX]u8 = undefined;
    const f = d.openFile(fileName(&nb, r.id, ring), .{}) catch |err| return switch (err) {
        error.FileNotFound => error.Gone,
        else => error.Unreadable,
    };
    errdefer f.close();
    const n = f.readAll(std.mem.asBytes(h)) catch return error.Unreadable;
    if (n != HEAD_LEN or !std.mem.eql(u8, &h.magic, &MAGIC) or h.head_len < HEAD_LEN or
        h.id != r.id or h.ringOf() != ring) return error.Damaged;
    return f;
}

/// What an item is, without its body.
pub fn readHeader(d: std.fs.Dir, r: Ref) ReadError!Header {
    var h: Header = undefined;
    (try open(d, r, &h)).close();
    return h;
}

/// An item's body, checked. `format` is the newest one the caller can read.
pub fn read(gpa: std.mem.Allocator, d: std.fs.Dir, r: Ref, format: u32) ReadError![]u8 {
    var h: Header = undefined;
    const f = try open(d, r, &h);
    defer f.close();
    if (h.format > format) return error.Newer;
    const size = (f.stat() catch return error.Unreadable).size;
    if (h.body_len > MAX_ITEM or size != h.head_len + h.body_len) return error.Damaged;
    const body = try gpa.alloc(u8, @intCast(h.body_len));
    errdefer gpa.free(body);
    f.seekTo(h.head_len) catch return error.Unreadable;
    const n = f.readAll(body) catch return error.Unreadable;
    if (n != body.len or std.hash.XxHash64.hash(0, body) != h.body_hash) return error.Damaged;
    return body;
}

// ----------------------------------------------- one DUET's own view of it

/// What this DUET thinks of the clipboard. Lives on the Session.
pub const Clipboard = struct {
    where: Where = .none,
    /// The last copy made HERE that is no file. It is current until the next
    /// copy anywhere: without it a failed write would leave the item BEFORE
    /// it current, and ALT+P would paste that one.
    own: ?Own = null,

    pub const Where = union(enum) {
        /// The folder's path; made by the first copy, not by looking.
        folder: []const u8,
        /// A scripted run: nothing is written, nothing else is seen.
        memory,
        /// No home directory, so no folder.
        none,
    };
    const Own = struct { head: Header, seen: u64 };

    pub const Now = union(enum) { nothing, own: Header, file: Ref };

    /// What became of a copy.
    pub const Kept = union(enum) {
        /// A file, and this many in its ring.
        file: usize,
        /// This DUET's own only, and why.
        own: anyerror,
    };

    fn dir(self: *const Clipboard) !std.fs.Dir {
        const path = switch (self.where) {
            .folder => |p| p,
            .memory => return error.MemoryOnly,
            .none => return error.NoFolder,
        };
        return std.fs.cwd().openDir(path, .{ .iterate = true });
    }

    /// The current item: the last thing copied, in any DUET.
    pub fn now(self: *Clipboard) Now {
        const top: ?Ref = if (self.dir()) |dh| blk: {
            var d = dh;
            defer d.close();
            break :blk newest(d);
        } else |_| null;
        if (self.own) |*o| {
            if (top == null or top.?.id <= o.seen) return .{ .own = o.head };
            self.own = null;
        }
        return if (top) |r| .{ .file = r } else .nothing;
    }

    /// A copy just made: `body` is its bytes, or why there are none.
    pub fn publish(self: *Clipboard, item: Header, body: anyerror![]const u8) Kept {
        var head = item;
        const clock: u64 = @intCast(@max(std.time.microTimestamp(), 1));
        head.id = clock;
        head.time = @intCast(clock / std.time.us_per_s);
        const n = self.store(&head, body) catch |err| {
            var seen: u64 = 0;
            if (self.dir()) |dh| {
                var d = dh;
                defer d.close();
                if (newest(d)) |r| seen = r.id;
            } else |_| {}
            self.own = .{ .head = head, .seen = seen };
            return .{ .own = err };
        };
        self.own = null;
        return .{ .file = n };
    }

    fn store(self: *const Clipboard, head: *Header, body: anyerror![]const u8) !usize {
        const bytes = try body;
        if (self.where == .folder) try std.fs.cwd().makePath(self.where.folder);
        var d = try self.dir();
        defer d.close();
        return write(d, head, bytes);
    }

    pub fn header(self: *const Clipboard, r: Ref) ReadError!Header {
        var d = self.dir() catch return error.Gone;
        defer d.close();
        return readHeader(d, r);
    }

    pub fn load(self: *const Clipboard, gpa: std.mem.Allocator, r: Ref, format: u32) ReadError![]u8 {
        var d = self.dir() catch return error.Gone;
        defer d.close();
        return read(gpa, d, r, format);
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

fn headOf(ring: Ring, name: []const u8) Header {
    var h = Header{ .format = 1 };
    setText(&h.ring, @tagName(ring));
    setText(&h.name, name);
    return h;
}

fn put(d: std.fs.Dir, ring: Ring, body: []const u8) !Ref {
    var h = headOf(ring, body[0..@min(body.len, 20)]);
    _ = try write(d, &h, body);
    return .{ .id = h.id, .ring = ring };
}

fn entries(d: std.fs.Dir, suffix: []const u8) usize {
    var n: usize = 0;
    var it = d.iterate();
    while (it.next() catch null) |e| n += @intFromBool(std.mem.endsWith(u8, e.name, suffix));
    return n;
}

test "XXXIV.3: the newest file of all is current, whatever its ring, and ids only grow" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try t.expectEqual(@as(?Ref, null), newest(tmp.dir));
    const a = try put(tmp.dir, .pattern, "a block");
    const b = try put(tmp.dir, .sw, "a bass");
    try t.expect(b.id > a.id);
    try t.expectEqual(b, newest(tmp.dir).?);
    // a clock that went back an hour still hands out a higher id
    var h = headOf(.dust, "x");
    h.id = 5;
    _ = try write(tmp.dir, &h, "x");
    try t.expect(h.id > b.id);
    const body = try read(t.allocator, tmp.dir, a, 1);
    defer t.allocator.free(body);
    try t.expectEqualStrings("a block", body);
    try t.expectEqualStrings("a block", text(&(try readHeader(tmp.dir, a)).name));
}

test "XXXIV.3: a ring keeps its newest 16, and only its own files go" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const other = try put(tmp.dir, .dusk, "older than all of them");
    var refs: [KEEP + 4]Ref = undefined;
    for (&refs, 0..) |*r, i| {
        var b: [8]u8 = undefined;
        var h = headOf(.pattern, "p");
        const n = try write(tmp.dir, &h, try std.fmt.bufPrint(&b, "{d}", .{i}));
        try t.expectEqual(@min(i + 1, KEEP), n); // what the receipt says
        r.* = .{ .id = h.id, .ring = .pattern };
    }
    var ids: [64]u64 = undefined;
    const have = list(tmp.dir, .pattern, &ids);
    try t.expectEqual(@as(usize, KEEP), have.len);
    for (have, 0..) |id, i| try t.expectEqual(refs[refs.len - 1 - i].id, id);
    try t.expectError(error.Gone, readHeader(tmp.dir, refs[3]));
    _ = try readHeader(tmp.dir, other);
    // a list shorter than the ring holds the NEWEST ones
    var few: [3]u64 = undefined;
    try t.expectEqualSlices(u64, have[0..3], list(tmp.dir, .pattern, &few));
}

test "XXXIV.3: an identical copy moves to the top, in its own ring" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const a = try put(tmp.dir, .sw, "bass");
    const d1 = try put(tmp.dir, .dust, "bass"); // the same bytes, another ring
    const b = try put(tmp.dir, .sw, "lead");
    const again = try put(tmp.dir, .sw, "bass");
    var ids: [8]u64 = undefined;
    try t.expectEqualSlices(u64, &.{ again.id, b.id }, list(tmp.dir, .sw, &ids));
    try t.expectError(error.Gone, readHeader(tmp.dir, a));
    _ = try readHeader(tmp.dir, d1);
}

test "XXXIV.3: a half-written file is never an item, and is swept a day later, not at once" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const far: u64 = std.math.maxInt(u64) - 9;
    var tb: [TMP_LEN]u8 = undefined;
    try tmp.dir.writeFile(.{ .sub_path = tmpName(&tb, far), .data = "DUETCL" });
    const a = try put(tmp.dir, .pattern, "a");
    try t.expectEqual(a, newest(tmp.dir).?);
    try t.expectEqual(@as(usize, 1), entries(tmp.dir, TMP));
    {
        const f = try tmp.dir.openFile(tmpName(&tb, far), .{ .mode = .read_write });
        defer f.close();
        const old = std.time.nanoTimestamp() - STALE_NS - std.time.ns_per_s;
        try f.updateTimes(old, old);
    }
    _ = try put(tmp.dir, .pattern, "b");
    try t.expectEqual(@as(usize, 0), entries(tmp.dir, TMP));
}

test "XXXIV.3: a damaged item, a newer one, and one from a ring we do not know" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const gpa = t.allocator;
    var nb: [NAME_MAX]u8 = undefined;
    const a = try put(tmp.dir, .sample, "0123456789");
    const name = fileName(&nb, a.id, .sample);
    const whole = try tmp.dir.readFileAlloc(gpa, name, 1 << 20);
    defer gpa.free(whole);
    try t.expectEqual(@as(usize, HEAD_LEN + 10), whole.len);

    // one bit of the body, the file cut short, bytes behind it, no magic
    whole[HEAD_LEN + 3] ^= 1;
    try tmp.dir.writeFile(.{ .sub_path = name, .data = whole });
    try t.expectError(error.Damaged, read(gpa, tmp.dir, a, 1));
    _ = try readHeader(tmp.dir, a); // the list still shows what it was
    whole[HEAD_LEN + 3] ^= 1;
    try tmp.dir.writeFile(.{ .sub_path = name, .data = whole[0 .. whole.len - 1] });
    try t.expectError(error.Damaged, read(gpa, tmp.dir, a, 1));
    try tmp.dir.writeFile(.{ .sub_path = name, .data = whole[0..100] });
    try t.expectError(error.Damaged, readHeader(tmp.dir, a));
    try tmp.dir.writeFile(.{ .sub_path = name, .data = "" });
    try t.expectError(error.Damaged, readHeader(tmp.dir, a));
    whole[0] = 'X';
    try tmp.dir.writeFile(.{ .sub_path = name, .data = whole });
    try t.expectError(error.Damaged, readHeader(tmp.dir, a));
    whole[0] = 'D';
    try tmp.dir.writeFile(.{ .sub_path = name, .data = whole });
    gpa.free(try read(gpa, tmp.dir, a, 1));

    // format 2 for a DUET that reads 1: refused, but its header lists
    var h = headOf(.dust, "NEW THING");
    h.format = 2;
    _ = try write(tmp.dir, &h, "??");
    const r = Ref{ .id = h.id, .ring = .dust };
    try t.expectError(error.Newer, read(gpa, tmp.dir, r, 1));
    try t.expectEqualStrings("NEW THING", text(&(try readHeader(tmp.dir, r)).name));

    // a ring of a later DUET is the newest item all the same
    var fb: [64]u8 = undefined;
    const theirs = try std.fmt.bufPrint(&fb, "{x:0>16}-pulsetable.clip", .{h.id + 1});
    try tmp.dir.writeFile(.{ .sub_path = theirs, .data = whole });
    const top = newest(tmp.dir).?;
    try t.expectEqual(h.id + 1, top.id);
    try t.expectError(error.Newer, readHeader(tmp.dir, top));
}

test "XXXIV.3: a copy that is no file stays current HERE until the next copy anywhere" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &pb);
    var here = Clipboard{ .where = .{ .folder = path } };
    var there = Clipboard{ .where = .{ .folder = path } };
    try t.expect(here.now() == .nothing);
    try t.expectEqual(@as(usize, 1), there.publish(headOf(.sw, "before"), "before").file);
    try t.expectEqual(Ring.sw, here.now().file.ring.?);

    // over the limit: never the item before it
    const big = try t.allocator.alloc(u8, MAX_ITEM + 1);
    defer t.allocator.free(big);
    @memset(big, 0);
    try t.expectEqual(error.TooBig, here.publish(headOf(.sample, "big"), big).own);
    try t.expectEqualStrings("big", text(&here.now().own.name));
    try t.expectEqual(Ring.sw, there.now().file.ring.?); // the other sees the last file
    try t.expectEqual(@as(usize, 0), entries(tmp.dir, TMP));
    // exactly at the limit it is a file
    try t.expectEqual(@as(usize, 1), here.publish(headOf(.sample, "just"), big[0..MAX_ITEM]).file);
    try t.expectEqual(Ring.sample, there.now().file.ring.?);

    // no memory for its bytes: the same rule, and the other's next copy ends it
    try t.expectEqual(error.OutOfMemory, here.publish(headOf(.dust, "poor"), error.OutOfMemory).own);
    try t.expectEqualStrings("poor", text(&here.now().own.name));
    _ = there.publish(headOf(.pattern, "next"), "next");
    try t.expectEqual(Ring.pattern, here.now().file.ring.?);
    try t.expect(here.own == null);

    // ... and a copy of our own that IS a file
    _ = here.publish(headOf(.dust, "poor"), error.OutOfMemory);
    _ = here.publish(headOf(.dusk, "fine"), "fine");
    try t.expectEqual(Ring.dusk, here.now().file.ring.?);
}

test "XXXIV.3: a folder that cannot be written, and no folder at all" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath(".", &pb);
    var c = Clipboard{ .where = .{ .folder = path } };
    _ = c.publish(headOf(.sw, "before"), "before");
    try tmp.dir.chmod(0o555);
    defer tmp.dir.chmod(0o755) catch {};
    try t.expect(c.publish(headOf(.sw, "kept"), "kept") == .own);
    try t.expectEqualStrings("kept", text(&c.now().own.name));

    // looking makes no folder; the first copy does
    try tmp.dir.chmod(0o755);
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    var fresh = Clipboard{ .where = .{ .folder = try std.fmt.bufPrint(&sb, "{s}/share/duet/clipboard", .{path}) } };
    try t.expect(fresh.now() == .nothing);
    try t.expectError(error.FileNotFound, tmp.dir.access("share", .{}));
    try t.expectEqual(@as(usize, 1), fresh.publish(headOf(.sw, "a"), "a").file);

    // a scripted run: in memory, and nothing else
    var scripted = Clipboard{ .where = .memory };
    try t.expect(scripted.now() == .nothing);
    try t.expectEqual(error.MemoryOnly, scripted.publish(headOf(.dust, "d"), "d").own);
    try t.expectEqualStrings("d", text(&scripted.now().own.name));
}

test "XXXIV.3: DUETs copying at the same moment never overwrite each other" {
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const Writer = struct {
        fn run(d: std.fs.Dir, who: u8, ids: *[12]u64, bad: *std.atomic.Value(u32)) void {
            // a handle of its own, as another process has
            var own = d.openDir(".", .{ .iterate = true }) catch return;
            defer own.close();
            for (ids, 0..) |*id, i| {
                const body = [_]u8{ who, @intCast(i) } ** 700;
                var h = headOf(if (i % 2 == 0) .pattern else .sw, "w");
                h.id = 1000 + i; // the very same clock in every one of them
                _ = write(own, &h, &body) catch {
                    _ = bad.fetchAdd(1, .monotonic);
                };
                id.* = h.id;
            }
        }
    };
    var ids: [4][12]u64 = undefined;
    var threads: [4]std.Thread = undefined;
    var bad = std.atomic.Value(u32).init(0);
    for (&threads, 0..) |*th, i| th.* = try std.Thread.spawn(.{}, Writer.run, .{ tmp.dir, @as(u8, @intCast('A' + i)), &ids[i], &bad });
    for (&threads) |*th| th.join();
    try t.expectEqual(@as(u32, 0), bad.load(.monotonic));
    var all: [48]u64 = undefined;
    for (ids, 0..) |mine, i| @memcpy(all[i * 12 ..][0..12], &mine);
    std.mem.sort(u64, &all, {}, std.sort.asc(u64));
    for (all[1..], all[0 .. all.len - 1]) |b, a| try t.expect(b > a);
    // the two rings hold their newest 16 of 24, whole, and no temp file stays
    for ([_]Ring{ .pattern, .sw }) |ring| {
        var buf: [64]u64 = undefined;
        const have = list(tmp.dir, ring, &buf);
        try t.expectEqual(@as(usize, KEEP), have.len);
        for (have) |id| t.allocator.free(try read(t.allocator, tmp.dir, .{ .id = id, .ring = ring }, 1));
    }
    try t.expectEqual(@as(usize, 0), entries(tmp.dir, TMP));
}

test "XXXIV.3: a header's text is cut between characters, and holds no control byte" {
    var f: [6]u8 = undefined;
    setText(&f, "abcde\xC3\xA4z"); // the umlaut does not fit
    try t.expectEqualStrings("abcde", text(&f));
    setText(&f, "a\x01b\nc");
    try t.expectEqualStrings("a b c", text(&f));
    setText(&f, "123456");
    try t.expectEqualStrings("123456", text(&f));
}
