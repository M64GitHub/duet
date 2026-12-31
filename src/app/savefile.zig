//! A SAVE DESTROYS NOTHING (XXXIV.2d1). `writeFile` empties the old file
//! before it writes the new one, so a full disk or a crash in between cost the
//! saved song as well. Here the new bytes go into a file BESIDE the old one,
//! and only when every file of the save is complete do they take the old ones'
//! places, by rename: whatever goes wrong before that, the old files stand.
//!
//!   var save = Save.init(gpa);
//!   defer save.deinit(); // takes away whatever did not get its place
//!   try save.add("song.it", bytes);
//!   try save.add("song.zon", more);
//!   try save.commit();
//!
//! What is too big to hold as bytes writes into `stream`'s file instead.
//!
//! Written straight, as ever: what is no plain file (a pipe, `/dev/stdout`,
//! which the command line's writers are handed), and a file in a folder that
//! takes no new one.

const std = @import("std");
const builtin = @import("builtin");
const Mark = @import("seen.zig").Mark;
const place = @import("place.zig");

/// A project's `.swm`, `.swm.chip`, `.it` and `.zon`.
const MAX = 4;

/// A file a dead DUET left beside a song is older than this; a younger one
/// may be another DUET's, being written.
const STALE_NS = 60 * std.time.ns_per_s;

pub const Save = struct {
    arena: std.heap.ArenaAllocator,
    files: [MAX]File = undefined,
    n: usize = 0,
    /// The file the error is about, by its name.
    failed: []const u8 = "",
    /// Is anything on disk no longer what it was?
    touched: bool = false,

    const File = struct {
        name: []const u8,
        /// behind a link, the file it leads to
        to: []const u8,
        /// where the new bytes wait; null = written straight by `commit`
        tmp: ?[]const u8,
        /// null = they are in the file already (`stream`)
        bytes: ?[]const u8,
    };

    pub fn init(gpa: std.mem.Allocator) Save {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    /// Memory that lives as long as the save: `add` borrows its bytes.
    pub fn mem(self: *Save) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn deinit(self: *Save) void {
        for (self.files[0..self.n]) |f| if (f.tmp) |tmp| std.fs.cwd().deleteFile(tmp) catch {};
        self.arena.deinit();
    }

    /// The new bytes of `path`, complete on disk, and the file itself as it was.
    /// `bytes` must stand until `commit`.
    pub fn add(self: *Save, path: []const u8, bytes: []const u8) !void {
        const name = try self.mem().dupe(u8, std.fs.path.basename(path));
        errdefer self.failed = name;
        const to = try self.follow(path);
        self.files[self.n] = .{
            .name = name,
            .to = to orelse try self.mem().dupe(u8, path),
            .tmp = if (to) |file| try self.beside(file, bytes) else null,
            .bytes = bytes,
        };
        self.n += 1;
    }

    /// ... or the file to write them into, for what is too big to hold: the
    /// caller fills and closes it before `commit`. An error on the way there is
    /// about this file.
    pub fn stream(self: *Save, path: []const u8) !std.fs.File {
        self.failed = try self.mem().dupe(u8, std.fs.path.basename(path));
        const to = try self.follow(path);
        const new: ?New = if (to) |file| try self.open(file) else null;
        if (new) |x| if (x.old) |old| {
            keep(old, x.file, x.was.?);
            old.close();
        };
        const file = if (new) |x| x.file else try std.fs.cwd().createFile(path, .{});
        if (new == null) self.touched = true;
        self.files[self.n] = .{
            .name = self.failed,
            .to = to orelse "",
            .tmp = if (new) |x| x.tmp else null,
            .bytes = null,
        };
        self.n += 1;
        return file;
    }

    /// Every file takes its place. The straight ones go first: they can still
    /// fail, a rename in one folder hardly can.
    pub fn commit(self: *Save) !void {
        for (self.files[0..self.n]) |*f| if (f.tmp == null and f.bytes != null) try self.straight(f);
        for (self.files[0..self.n]) |*f| if (f.tmp) |tmp| {
            if (f.bytes == null) {
                errdefer self.failed = f.name;
                const file = try std.fs.cwd().openFile(tmp, .{ .mode = .write_only });
                defer file.close();
                try onDisk(file);
            }
            std.fs.cwd().rename(tmp, f.to) catch {
                try self.straight(f); // somebody else's file in a sticky folder
                continue;
            };
            f.tmp = null;
            self.touched = true;
        };
    }

    /// What this save, committed, has put into `path`; null = that file is not
    /// one of its own.
    pub fn wrote(self: *const Save, path: []const u8) ?Mark {
        for (self.files[0..self.n]) |f| {
            if (std.mem.eql(u8, f.name, std.fs.path.basename(path))) return Mark.of(f.bytes orelse return null);
        }
        return null;
    }

    fn straight(self: *Save, f: *const File) !void {
        errdefer self.failed = f.name;
        self.touched = true;
        if (f.bytes) |bytes| return std.fs.cwd().writeFile(.{ .sub_path = f.to, .data = bytes });
        const from = try std.fs.cwd().openFile(f.tmp.?, .{});
        defer from.close();
        const out = try std.fs.cwd().createFile(f.to, .{});
        defer out.close();
        var buf: [1 << 16]u8 = undefined;
        while (true) {
            const n = try from.read(&buf);
            if (n == 0) return;
            try out.writeAll(buf[0..n]);
        }
    }

    /// The file behind `path`, so that a link stays a link. null = a way
    /// through /dev or /proc: those name an open file, not a place in a folder.
    fn follow(self: *Save, path: []const u8) !?[]const u8 {
        var at = try self.mem().dupe(u8, path);
        for (0..40) |_| {
            for ([_][]const u8{ "/dev/", "/proc/" }) |p| if (std.mem.startsWith(u8, at, p)) return null;
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const link = std.fs.cwd().readLink(at, &buf) catch return if (place.inApp(at)) error.InsideApp else at;
            at = if (std.fs.path.isAbsolute(link))
                try self.mem().dupe(u8, link)
            else
                try std.fs.path.join(self.mem(), &.{ std.fs.path.dirname(at) orelse ".", link });
        }
        return error.SymLinkLoop;
    }

    /// Write `bytes` into a new file in `to`'s folder and say where it is.
    /// null = `to` has to be written straight.
    fn beside(self: *Save, to: []const u8, bytes: []const u8) !?[]const u8 {
        const new = try self.open(to) orelse return null;
        defer if (new.old) |f| f.close();
        errdefer std.fs.cwd().deleteFile(new.tmp) catch {};
        defer new.file.close();
        try new.file.writeAll(bytes);
        if (new.old) |f| keep(f, new.file, new.was.?);
        try onDisk(new.file);
        return new.tmp;
    }

    const New = struct { tmp: []const u8, file: std.fs.File, old: ?std.fs.File, was: ?std.fs.File.Stat };

    /// The new file, empty, beside `to`; both open.
    fn open(self: *Save, to: []const u8) !?New {
        const cwd = std.fs.cwd();
        const was: ?std.fs.File.Stat = cwd.statFile(to) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (was) |s| if (s.kind != .file) return null;
        // A file nobody may write is refused, as ever: a rename would not ask.
        const old: ?std.fs.File = if (was != null)
            cwd.openFile(to, .{ .mode = .write_only }) catch |err| return named(err, to)
        else
            null;
        errdefer if (old) |f| f.close();
        const tmp, const new = self.create(to, was) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => {
                const f = old orelse return err;
                f.close();
                return null;
            },
            else => return named(err, to),
        };
        return .{ .tmp = tmp, .file = new, .old = old, .was = was };
    }

    fn create(self: *Save, to: []const u8, was: ?std.fs.File.Stat) !struct { []const u8, std.fs.File } {
        const cwd = std.fs.cwd();
        const mode = if (was) |s| modeOf(s) else std.fs.File.default_mode;
        for (0..100) |i| {
            // short, whatever the song's own name is, and the same one every
            // time: the next save of this song finds what a dead DUET left
            const tmp = try std.fs.path.join(self.mem(), &.{
                std.fs.path.dirname(to) orelse ".",
                try std.fmt.allocPrint(self.mem(), ".duet-save-{x:0>8}-{d}", .{
                    std.hash.Crc32.hash(std.fs.path.basename(to)), i,
                }),
            });
            const f = cwd.createFile(tmp, .{ .exclusive = true, .mode = mode }) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    const s = cwd.statFile(tmp) catch continue;
                    if (std.time.nanoTimestamp() - s.mtime > STALE_NS) cwd.deleteFile(tmp) catch {};
                    continue;
                },
                else => return err,
            };
            return .{ tmp, f };
        }
        return error.PathAlreadyExists;
    }
};

/// On the disk before it takes the old one's place, or a power cut could leave
/// the name with nothing behind it.
pub fn onDisk(new: std.fs.File) !void {
    new.sync() catch |err| switch (err) {
        error.InputOutput, error.NoSpaceLeft, error.DiskQuota => return err,
        else => {}, // a file system without it
    };
}

fn modeOf(s: std.fs.File.Stat) std.fs.File.Mode {
    return if (std.fs.has_executable_bit) s.mode & 0o7777 else s.mode;
}

/// What the old file has beside its bytes: who may read it, its group, and on
/// a Mac the Finder's tags. What the system will not let us set is let go.
fn keep(old: std.fs.File, new: std.fs.File, was: std.fs.File.Stat) void {
    if (!std.fs.has_executable_bit) return;
    if (comptime builtin.os.tag.isDarwin())
        _ = std.c.fcopyfile(old.handle, new.handle, null, .{ .ACL = true, .XATTR = true });
    if (std.posix.fstat(old.handle)) |s| new.chown(null, s.gid) catch {} else |_| {}
    new.chmod(modeOf(was)) catch {}; // after the group: a new one may clear bits
}

/// One file, out.
pub fn one(gpa: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    var save = Save.init(gpa);
    defer save.deinit();
    try save.add(path, bytes);
    try save.commit();
}

/// Zig 0.15 opens a file on a read-only disk (a DMG, a CD) with `Unexpected`.
/// The folder itself says what it is.
pub fn named(err: anytype, path: []const u8) (@TypeOf(err) || error{ReadOnlyFileSystem}) {
    if (err == error.Unexpected)
        std.fs.cwd().access(std.fs.path.dirname(path) orelse ".", .{ .mode = .write_only }) catch |why_not|
            if (why_not == error.ReadOnlyFileSystem) return error.ReadOnlyFileSystem;
    return err;
}

/// Why a file could not be written, in words short enough for the top row.
pub fn why(err: anyerror) []const u8 {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => "no write permission",
        error.NoSpaceLeft => "the disk is full",
        error.DiskQuota => "the disk quota is used up",
        error.FileTooBig => "too big for this disk",
        error.FileNotFound, error.NotDir => "its folder is not there",
        error.ReadOnlyFileSystem => "the disk is read-only",
        error.InsideApp => "it lies in an app, pick another folder",
        error.IsDir => "a folder has that name",
        error.NameTooLong, error.BadPathName => "the system does not take that name",
        error.SymLinkLoop => "a link that leads back to itself",
        error.InputOutput => "the disk reports an error",
        error.OutOfMemory => "out of memory",
        else => @errorName(err),
    };
}

// ---------------------------------------------------------------- tests

const t = std.testing;

/// A folder of our own, and what is in it.
const Box = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    arena: std.heap.ArenaAllocator,

    fn init(self: *Box) !void {
        self.arena = std.heap.ArenaAllocator.init(t.allocator);
        self.tmp = std.testing.tmpDir(.{ .iterate = true });
        self.root = try self.tmp.dir.realpathAlloc(self.arena.allocator(), ".");
    }

    fn deinit(self: *Box) void {
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn path(self: *Box, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), &.{ self.root, name });
    }

    fn put(self: *Box, name: []const u8, data: []const u8, mode: std.fs.File.Mode) !void {
        try self.tmp.dir.writeFile(.{ .sub_path = name, .data = data });
        const f = try self.tmp.dir.openFile(name, .{});
        defer f.close();
        try f.chmod(mode);
    }

    fn holds(self: *Box, name: []const u8, data: []const u8) !void {
        try t.expectEqualStrings(data, try self.tmp.dir.readFileAlloc(self.arena.allocator(), name, 1 << 20));
    }

    /// `n` names in the folder: nothing was left beside the songs.
    fn count(self: *Box, n: usize) !void {
        var seen: usize = 0;
        var it = self.tmp.dir.iterate();
        while (try it.next()) |_| seen += 1;
        try t.expectEqual(n, seen);
    }
};

test "a save takes the old file's place: permissions and links stay, nothing is left beside it" {
    if (!std.fs.has_executable_bit) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.put("song.it", "old and longer", 0o640);
    try one(t.allocator, try b.path("song.it"), "new");
    try b.holds("song.it", "new");
    try t.expectEqual(0o640, modeOf(try b.tmp.dir.statFile("song.it")));

    // through two links, one of them relative; and one that leads nowhere yet
    try b.tmp.dir.symLink("song.it", "a.it", .{});
    try b.tmp.dir.symLink(try b.path("a.it"), "b.it", .{});
    try b.tmp.dir.symLink("later.it", "c.it", .{});
    try one(t.allocator, try b.path("b.it"), "through");
    try one(t.allocator, try b.path("c.it"), "made");
    var lb: [std.fs.max_path_bytes]u8 = undefined;
    try t.expectEqualStrings("song.it", try b.tmp.dir.readLink("a.it", &lb));
    try t.expectEqualStrings("later.it", try b.tmp.dir.readLink("c.it", &lb));
    try b.holds("song.it", "through");
    try b.holds("later.it", "made");
    try b.count(5);

    try b.tmp.dir.symLink("round.it", "round.it", .{});
    try t.expectError(error.SymLinkLoop, one(t.allocator, try b.path("round.it"), "x"));
}

test "a project that cannot write one of its files writes none" {
    if (!std.fs.has_executable_bit) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.put("p.it", "old song", 0o644);
    try b.put("p.zon", "old project", 0o444);
    var save = Save.init(t.allocator);
    {
        defer save.deinit();
        try save.add(try b.path("p.swm"), "a module that was not there");
        try save.add(try b.path("p.it"), "new song");
        try t.expectEqual(Mark.of("new song"), save.wrote("elsewhere/p.it").?);
        try t.expectEqual(null, save.wrote(try b.path("p.zon")));
        try b.count(4);
        try t.expectError(error.AccessDenied, save.add(try b.path("p.zon"), "new project"));
        try t.expectEqualStrings("p.zon", save.failed);
        try t.expect(!save.touched);
    }
    try b.count(2);
    try b.holds("p.it", "old song");
    try b.holds("p.zon", "old project");
    try t.expectError(error.FileNotFound, one(t.allocator, try b.path("no/such/folder.it"), "x"));
}

test "a folder that takes no new file: the old way, and never for a file that is not there" {
    if (!std.fs.has_executable_bit) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.put("song.it", "old", 0o644);
    try b.tmp.dir.chmod(0o555);
    defer b.tmp.dir.chmod(0o755) catch {};
    // (root may write anywhere, and then this folder is like any other)
    try one(t.allocator, try b.path("song.it"), "new");
    try b.holds("song.it", "new");
    if (std.posix.getuid() != 0)
        try t.expectError(error.AccessDenied, one(t.allocator, try b.path("other.it"), "x"));
    try b.count(1);
}

test "a disk that is read-only says so" {
    // the root of a Mac is one for everybody; elsewhere none is sure to be there
    if (builtin.os.tag != .macos or std.posix.getuid() == 0) return error.SkipZigTest;
    const path = "/duet-savefile-test.it";
    try t.expectError(error.ReadOnlyFileSystem, one(t.allocator, path, "x"));
    var save = Save.init(t.allocator);
    defer save.deinit();
    try t.expectError(error.ReadOnlyFileSystem, save.stream(path));
    try t.expectEqualStrings("duet-savefile-test.it", save.failed);
    try t.expect(!save.touched);
    try t.expectEqual(error.Unexpected, named(@as(error{Unexpected}, error.Unexpected), "/tmp/x"));
}

test "what is no plain file is written straight" {
    if (!std.fs.has_executable_bit) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.tmp.dir.symLink("/dev/null", "null.it", .{});
    try one(t.allocator, "/dev/null", "gone");
    try one(t.allocator, try b.path("null.it"), "gone too");
    try t.expectEqual(.character_device, (try std.fs.cwd().statFile("/dev/null")).kind);
    var lb: [std.fs.max_path_bytes]u8 = undefined;
    try t.expectEqualStrings("/dev/null", try b.tmp.dir.readLink("null.it", &lb));
    try t.expectError(error.IsDir, one(t.allocator, b.root, "x"));
    try b.count(1);
}

test "a streamed file is as good: the old one stands until it is complete, or for good" {
    if (!std.fs.has_executable_bit) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.put("a.wav", "old", 0o640);
    try b.tmp.dir.symLink("a.wav", "l.wav", .{});
    for ([_]bool{ false, true }) |whole| {
        var save = Save.init(t.allocator);
        defer save.deinit();
        const f = try save.stream(try b.path("l.wav"));
        try f.writeAll("new and ");
        try f.writeAll("longer");
        f.close();
        try b.holds("a.wav", "old");
        try t.expect(!save.touched);
        if (whole) try save.commit();
    }
    try b.holds("a.wav", "new and longer");
    try t.expectEqual(0o640, modeOf(try b.tmp.dir.statFile("a.wav")));
    try b.count(2);

    // read-only: refused; a folder that takes no new file, /dev: straight
    try b.put("r.wav", "old", 0o444);
    var save = Save.init(t.allocator);
    defer save.deinit();
    try t.expectError(error.AccessDenied, save.stream(try b.path("r.wav")));
    try t.expectEqualStrings("r.wav", save.failed);
    try b.tmp.dir.chmod(0o555);
    defer b.tmp.dir.chmod(0o755) catch {};
    for ([_][]const u8{ try b.path("a.wav"), "/dev/null" }) |path| {
        const f = try save.stream(path);
        try f.writeAll("straight");
        f.close();
    }
    try save.commit();
    try b.holds("a.wav", "straight");
    try b.count(3);
}

test "what a dead DUET left beside a song goes with the next save, another one's file does not" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var save = Save.init(t.allocator);
    defer save.deinit();
    try save.add(try b.path("song.it"), "dead");
    const left = save.files[0].tmp.?;
    // young: it may be another DUET's
    try one(t.allocator, try b.path("song.it"), "one");
    try b.count(2);
    const f = try std.fs.cwd().openFile(left, .{ .mode = .read_write });
    const then = std.time.nanoTimestamp() - 2 * STALE_NS;
    try f.updateTimes(then, then);
    f.close();
    try one(t.allocator, try b.path("song.it"), "two");
    try b.holds("song.it", "two");
    try b.count(1);
}
