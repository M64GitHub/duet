//! OTHER PEOPLE'S MODULES, for tests only: `local/_corpus/`. They are not
//! ours to pass on, so a copy of the repository may stand without them:
//!
//!   openmpt-tests/  OpenMPT's 140 IT player tests; tools/fetch-openmpt-tests.sh
//!                   gets them from OpenMPT's own server
//!   classics/       7 scene modules, fx/ one more: no licence lets us pass them on
//!
//! A FOLDER that is not there skips the test that wants it. Everything else
//! fails: a file missing in a folder that is there, or one that does not read.

const std = @import("std");

pub const ROOT = "local/_corpus/";

/// How many `.it` files each folder holds.
pub const OPENMPT_TESTS = 140;
pub const CLASSICS = 7;
pub const FX = 1;

/// The folder, or the skip.
pub fn open(comptime folder: []const u8) !std.fs.Dir {
    return std.fs.cwd().openDir(ROOT ++ folder, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => error.SkipZigTest,
        else => err,
    };
}

/// One file of a folder: skips when the FOLDER is not there.
pub fn read(gpa: std.mem.Allocator, comptime folder: []const u8, name: []const u8) ![]u8 {
    var dir = try open(folder);
    defer dir.close();
    return dir.readFileAlloc(gpa, name, 64 << 20) catch |err| {
        std.debug.print("{s}{s}/{s}: {}\n", .{ ROOT, folder, name, err });
        return err;
    };
}
