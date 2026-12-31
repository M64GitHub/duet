//! WHERE A SONG MAY BE KEPT. DUET brings five songs along, and on a Mac they lie
//! inside DUET.app: a program there is signed, and one changed byte breaks that.
//! So nothing is ever written into an app (`inApp`, asked by every writer), and a
//! song from a folder that takes no files, a disk image or a system's own, is
//! `away` from home: SAVE asks for a folder instead of failing.

const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");

const Path = [std.fs.max_path_bytes]u8;

/// Does this file or folder lie inside a Mac's app, its own or another one's?
pub fn inApp(path: []const u8) bool {
    if (builtin.os.tag != .macos) return false;
    if (named(path)) return true;
    // behind a link, or as a short name from inside
    var buf: Path = undefined;
    const real = std.fs.cwd().realpath(path, &buf) catch
        std.fs.cwd().realpath(std.fs.path.dirname(path) orelse ".", &buf) catch return false;
    return named(real);
}

fn named(path: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| if (part.len > 4 and std.ascii.endsWithIgnoreCase(part, ".app")) return true;
    return false;
}

/// Can a new file be made in this folder?
pub fn takesFiles(dir: []const u8) bool {
    if (inApp(dir)) return false;
    var d = std.fs.cwd().openDir(dir, .{}) catch return false;
    defer d.close();
    if (builtin.os.tag != .windows) {
        d.access(".", .{ .mode = .write_only }) catch return false;
        return true;
    }
    // Windows says yes to that and no to the file: so ask with one
    const probe = ".duet-may-i";
    const f = d.createFile(probe, .{}) catch return false;
    f.close();
    d.deleteFile(probe) catch {};
    return true;
}

/// Is `file` a song whose own place takes no save? (A folder that is gone, a disk
/// that is not plugged in, is no such place: the save says so itself.)
pub fn away(file: []const u8) bool {
    if (inApp(file)) return true;
    const dir = std.fs.path.dirname(file) orelse ".";
    if (config.opens(dir) == null) return false;
    if (std.fs.cwd().openFile(file, .{ .mode = .write_only })) |f| {
        f.close();
        return false;
    } else |_| {}
    return !takesFiles(dir);
}

/// The folder for a song that is `away`: the one a save went to last, else
/// Documents, else the home folder.
pub fn homeFor(buf: *Path, remembered: ?[]const u8) []const u8 {
    if (config.opens(remembered)) |d| if (takesFiles(d)) return d;
    var hb: Path = undefined;
    const home = config.homeDir(&hb) orelse return ".";
    const docs = std.fmt.bufPrint(buf, "{s}/Documents", .{home}) catch return ".";
    return if (takesFiles(docs)) docs else docs[0..home.len];
}

/// The songs DUET came with: `songs` beside the program, on a Mac in the app it
/// is in. Null = this DUET came without any.
pub fn songsDir(buf: *Path) ?[]const u8 {
    var eb: Path = undefined;
    const exe = std.fs.selfExeDirPath(&eb) catch return null;
    return songsOf(buf, exe);
}

fn songsOf(buf: *Path, exe: []const u8) ?[]const u8 {
    const in_app = std.mem.endsWith(u8, exe, ".app/Contents/MacOS");
    const dir = if (in_app)
        std.fmt.bufPrint(buf, "{s}/Resources/songs", .{std.fs.path.dirname(exe).?})
    else
        std.fmt.bufPrint(buf, "{s}{c}songs", .{ exe, std.fs.path.sep });
    return config.opens(dir catch return null);
}

// ---------------------------------------------------------------- tests

const t = std.testing;

test "a song in an app or in a folder that takes no files is away, any other is at home" {
    if (builtin.os.tag == .windows) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rb: Path = undefined;
    const root = try tmp.dir.realpath(".", &rb);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "mine", "closed", "DUET.app/Contents/MacOS", "DUET.app/Contents/Resources/songs", "prog/songs" }) |d| try tmp.dir.makePath(d);
    const S = struct {
        fn in(m: std.mem.Allocator, r: []const u8, rel: []const u8) ![]const u8 {
            return std.fs.path.join(m, &.{ r, rel });
        }
    };
    for ([_][]const u8{ "mine/a.zon", "closed/a.zon", "DUET.app/Contents/Resources/songs/a.zon" }) |f|
        try tmp.dir.writeFile(.{ .sub_path = f, .data = "x" });

    try t.expect(!away(try S.in(a, root, "mine/a.zon")));
    try t.expect(!away(try S.in(a, root, "mine/new.zon")));
    try t.expect(!away(try S.in(a, root, "gone/a.zon"))); // its folder is not there: the save says that
    const app = try S.in(a, root, "DUET.app/Contents/Resources/songs/a.zon");
    try t.expectEqual(builtin.os.tag == .macos, away(app));
    try t.expectEqual(builtin.os.tag != .macos, takesFiles(std.fs.path.dirname(app).?));
    // through a link from outside it is the same place
    try tmp.dir.symLink("DUET.app/Contents/Resources/songs", "link", .{});
    try t.expectEqual(builtin.os.tag == .macos, inApp(try S.in(a, root, "link/a.zon")));
    try t.expectEqual(builtin.os.tag == .macos, inApp(try S.in(a, root, "link/new.zon")));

    // a folder that takes nothing new: its own files may still be written, and then they are at home
    const closed = try S.in(a, root, "closed");
    const file = try S.in(a, root, "closed/a.zon");
    var d = try tmp.dir.openDir("closed", .{ .iterate = true });
    defer d.close();
    try d.chmod(0o555);
    defer d.chmod(0o755) catch {};
    try t.expect(!takesFiles(closed) and !away(file));
    try t.expect(away(try S.in(a, root, "closed/new.zon")));
    const f = try std.fs.cwd().openFile(file, .{});
    defer f.close();
    try f.chmod(0o444);
    try t.expect(away(file));

    // the songs: in the app of the program, or beside it
    var sb: Path = undefined;
    try t.expectEqualStrings(try S.in(a, root, "DUET.app/Contents/Resources/songs"), songsOf(&sb, try S.in(a, root, "DUET.app/Contents/MacOS")).?);
    try t.expectEqualStrings(try S.in(a, root, "prog/songs"), songsOf(&sb, try S.in(a, root, "prog")).?);
    try t.expectEqual(@as(?[]const u8, null), songsOf(&sb, try S.in(a, root, "mine")));
}
