//! THE SID FILES THE TESTS WALK, for tests only: six sets, each with its exact
//! count, so that a file that goes missing or comes along is seen.
//!
//! All of SID-Wizard's own are in `local/_corpus/sid-wizard/`, which a copy of
//! the repository may not have: a test over them is skipped when that FOLDER
//! is not there, as in `src/it/foreign.zig`, and only then.

const std = @import("std");

pub const Set = struct {
    path: []const u8,
    /// what a name ends in: one of these, "|" between them
    ends: []const u8,
    count: usize,
    may_miss: bool = false,

    /// The files one after the other, folders in it included, or the skip.
    pub fn open(set: Set, gpa: std.mem.Allocator) !Walk {
        var dir = std.fs.cwd().openDir(set.path, .{ .iterate = true }) catch |err| {
            if (set.may_miss and err == error.FileNotFound) return error.SkipZigTest;
            std.debug.print("{s}: {}\n", .{ set.path, err });
            return err;
        };
        errdefer dir.close();
        return .{ .set = set, .gpa = gpa, .dir = dir, .walker = try dir.walk(gpa) };
    }
};

const TUNES = ".swm|.sws|.swt|.swq";

/// m64's instruments. He goes on making them: a test may count them, no other
/// number may hang on one.
pub const M64_INS = Set{ .path = "tests/corpus/swi", .ends = ".swi", .count = 98 };
/// m64's tunes, where the web player has them, and the same holds for them.
pub const M64_TUNES = Set{ .path = "gallery/songs", .ends = TUNES, .count = 5 };
/// The few of SID-Wizard's instruments that a test or a tool names.
pub const NAMED_INS = Set{ .path = "tests/corpus/sid-wizard", .ends = ".swi", .count = 5 };
/// The same for the tunes, and two of ours.
pub const NAMED_TUNES = Set{ .path = "tests/corpus/swm", .ends = TUNES, .count = 14 };

const SID_WIZARD = "local/_corpus/sid-wizard";
/// All of SID-Wizard 1.97's instruments, and its 70 example tunes.
pub const ALL_INS = Set{ .path = SID_WIZARD ++ "/swi", .ends = ".swi", .count = 324, .may_miss = true };
pub const ALL_TUNES = Set{ .path = SID_WIZARD ++ "/swm", .ends = TUNES, .count = 70, .may_miss = true };
/// ... and beside those two folders one of the tunes as DUET has saved it.
pub const ALL_TUNES_AND_ONE = Set{ .path = SID_WIZARD, .ends = TUNES, .count = 71, .may_miss = true };

pub const File = struct { name: []const u8, bytes: []u8 };

pub const Walk = struct {
    set: Set,
    gpa: std.mem.Allocator,
    dir: std.fs.Dir,
    walker: std.fs.Dir.Walker,
    seen: usize = 0,

    /// The bytes are the caller's to free, the name holds until the next call.
    /// The end is an error when the set does not have its count.
    pub fn next(self: *Walk) !?File {
        while (try self.walker.next()) |e| {
            if (e.kind != .file or !self.wants(e.basename)) continue;
            self.seen += 1;
            return .{ .name = e.basename, .bytes = try self.dir.readFileAlloc(self.gpa, e.path, 1 << 20) };
        }
        if (self.seen == self.set.count) return null;
        std.debug.print("{s}: {d} files, and src/sid/testfiles.zig says {d}\n", .{ self.set.path, self.seen, self.set.count });
        return error.WrongCount;
    }

    fn wants(self: *const Walk, name: []const u8) bool {
        var ends = std.mem.splitScalar(u8, self.set.ends, '|');
        while (ends.next()) |end| if (std.mem.endsWith(u8, name, end)) return true;
        return false;
    }

    pub fn close(self: *Walk) void {
        self.walker.deinit();
        self.dir.close();
    }
};

/// One of `NAMED_INS`, parsed.
pub fn instrument(gpa: std.mem.Allocator, name: []const u8) !@import("swinst.zig").SwInstrument {
    var dir = try std.fs.cwd().openDir(NAMED_INS.path, .{});
    defer dir.close();
    var buf: [64]u8 = undefined;
    const bytes = try dir.readFileAlloc(gpa, try std.fmt.bufPrint(&buf, "{s}.swi", .{name}), 4096);
    defer gpa.free(bytes);
    return @import("swinst.zig").parseSwiFile(bytes);
}
