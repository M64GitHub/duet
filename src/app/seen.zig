//! WHAT DUET LAST SAW OF A SONG'S FILES (XXXIV.2f). Two DUETs can have one
//! song open, and ultimon writes `.swm` files too, so a save asks before it
//! overwrites a file that something else has changed. Changed means OTHER
//! BYTES than DUET last read from it or wrote to it: a file that was only
//! touched, or written again as it was, is the same file.
//!
//! A song has up to four files, each with its `Mark`, and the marks belong to
//! the session's paths: whatever sets one sets the other (main.zig). Nothing
//! looks at the disk but a save.

const std = @import("std");

/// The bytes of a file, by their number and a hash.
pub const Mark = struct {
    len: u64,
    hash: u64,

    pub fn of(bytes: []const u8) Mark {
        return .{ .len = bytes.len, .hash = std.hash.Wyhash.hash(0, bytes) };
    }

    /// The file at `path` as it is now. null = there is none, or none that can
    /// be read: then the save has its own words for what is wrong.
    pub fn at(path: []const u8) ?Mark {
        // a pipe or a device has no bytes to compare, and reading one can wait
        // for ever
        if ((std.fs.cwd().statFile(path) catch return null).kind != .file) return null;
        const f = std.fs.cwd().openFile(path, .{}) catch return null;
        defer f.close();
        var h = std.hash.Wyhash.init(0);
        var len: u64 = 0;
        var buf: [1 << 16]u8 = undefined;
        while (true) {
            const n = f.read(&buf) catch return null;
            if (n == 0) return .{ .len = len, .hash = h.final() };
            h.update(buf[0..n]);
            len += n;
        }
    }
};

/// The song's files. null = DUET saw no file there.
pub const Seen = struct {
    it: ?Mark = null,
    swm: ?Mark = null,
    /// the `.chip` beside the `.swm`
    chip: ?Mark = null,
    zon: ?Mark = null,
};

/// Does something stand at `path` that DUET has not seen? A file that is gone
/// is no change: there is nothing to lose.
pub fn changed(path: []const u8, was: ?Mark) bool {
    const now = Mark.at(path) orelse return false;
    return !std.meta.eql(was, now);
}

/// One file under both names: the same path, another spelling of it, a link.
pub fn same(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    var ab: [std.fs.max_path_bytes]u8 = undefined;
    var bb: [std.fs.max_path_bytes]u8 = undefined;
    const x = std.fs.cwd().realpath(a, &ab) catch return false;
    const y = std.fs.cwd().realpath(b, &bb) catch return false;
    return std.mem.eql(u8, x, y);
}

/// May a save write over `path` unasked: nothing is there, or it is `own`, the
/// file this half of the song lives in?
pub fn ours(path: []const u8, own: ?[]const u8) bool {
    std.fs.cwd().access(path, .{}) catch return true;
    return same(path, own orelse return false);
}

// ------------------------------------------------------------------ tests

const t = std.testing;

test "XXXIV.2h: one file under two names, and whose it is" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    const root = try tmp.dir.realpathAlloc(mem, ".");
    try tmp.dir.writeFile(.{ .sub_path = "a.swm", .data = "song" });
    try tmp.dir.writeFile(.{ .sub_path = "b.swm", .data = "song" }); // the same bytes are no one file
    const a = try std.fs.path.join(mem, &.{ root, "a.swm" });
    const a2 = try std.fmt.allocPrint(mem, "{s}/./a.swm", .{root});
    const b = try std.fs.path.join(mem, &.{ root, "b.swm" });
    const none = try std.fs.path.join(mem, &.{ root, "none.swm" });
    try t.expect(same(a, a2) and !same(a, b));
    try t.expect(same(none, none) and !same(none, a) and !same(a, none));
    try t.expect(ours(a2, a) and !ours(b, a) and !ours(a, null) and !ours(a, none));
    try t.expect(ours(none, null) and ours(none, a)); // nothing to lose
    if (!std.fs.has_executable_bit) return;
    try tmp.dir.symLink("a.swm", "l.swm", .{});
    try t.expect(ours(try std.fs.path.join(mem, &.{ root, "l.swm" }), a));
}

test "XXXIV.2f: a file is changed when its bytes are others, and only then" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    const root = try tmp.dir.realpathAlloc(mem, ".");
    const path = try std.fs.path.join(mem, &.{ root, "a.swm" });

    // longer than one read, so that the pieces hash like the whole
    const song = try mem.alloc(u8, (1 << 16) * 2 + 77);
    for (song, 0..) |*b, i| b.* = @truncate(i *% 31);
    const was = Mark.of(song);
    try t.expect(!changed(path, was)); // gone
    try t.expect(!changed(path, null));
    try tmp.dir.writeFile(.{ .sub_path = "a.swm", .data = song });
    try t.expectEqual(was, Mark.at(path).?);
    try t.expect(!changed(path, was));
    try t.expect(changed(path, null)); // there was none

    // touched, and written again as it was
    const f = try tmp.dir.openFile("a.swm", .{ .mode = .read_write });
    try f.updateTimes(1, 1);
    f.close();
    try t.expect(!changed(path, was));
    try tmp.dir.writeFile(.{ .sub_path = "a.swm", .data = song });
    try t.expect(!changed(path, was));

    // one byte, at either end, with the length and the times as they were
    for ([_]usize{ 0, song.len - 1 }) |i| {
        const s = try tmp.dir.statFile("a.swm");
        song[i] ^= 1;
        try tmp.dir.writeFile(.{ .sub_path = "a.swm", .data = song });
        const g = try tmp.dir.openFile("a.swm", .{ .mode = .read_write });
        try g.updateTimes(s.atime, s.mtime);
        g.close();
        try t.expect(changed(path, was));
        song[i] ^= 1;
    }
    // ... and one more, one less, none at all
    for ([_][]const u8{ song[0 .. song.len - 1], "", "x" }) |other| {
        try tmp.dir.writeFile(.{ .sub_path = "a.swm", .data = other });
        try t.expect(changed(path, was));
        try t.expectEqual(Mark.of(other), Mark.at(path).?);
    }
}

test "XXXIV.2f: a link is what it leads to; what is no file is never changed" {
    if (!std.fs.has_executable_bit) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mem = arena.allocator();
    const root = try tmp.dir.realpathAlloc(mem, ".");
    const was = Mark.of("song");
    try tmp.dir.writeFile(.{ .sub_path = "far.swm", .data = "song" });
    try tmp.dir.symLink("far.swm", "a.swm", .{});
    try tmp.dir.symLink("nowhere.swm", "b.swm", .{});
    try tmp.dir.symLink("/dev/zero", "c.swm", .{});
    try tmp.dir.makeDir("d.swm");
    const link = try std.fs.path.join(mem, &.{ root, "a.swm" });
    try t.expect(!changed(link, was));
    try tmp.dir.writeFile(.{ .sub_path = "far.swm", .data = "gnos" });
    try t.expect(changed(link, was));
    for ([_][]const u8{ "b.swm", "c.swm", "d.swm" }) |name|
        try t.expect(!changed(try std.fs.path.join(mem, &.{ root, name }), was));
    try t.expect(!changed("/dev/null", was));
}
