//! SID-WIZARD'S 70 EXAMPLE TUNES, for tests only. The ones a test or a tool
//! names stand in `tests/corpus/swm/`, the others in
//! `local/_corpus/sid-wizard/`. A copy of the repository may stand without
//! that folder: then a test over all 70 is skipped. Everything else fails: a
//! file missing in a folder that is there (each test counts to `COUNT`), or
//! one that does not read.

const std = @import("std");
const swmod = @import("duet").sid.swmod;

pub const COUNT = 70;
const NAMED = "tests/corpus/swm";
const OTHERS = "local/_corpus/sid-wizard";
/// In `NAMED` and none of the 70: two tunes of ours, and one that DUET has
/// saved over. That one's original is with the others.
const OURS = [_][]const u8{ "chord-demo.swm", "phrase-lens.swm", "banditradio.swm" };

pub const Tunes = struct {
    dirs: [2]std.fs.Dir,
    its: [2]std.fs.Dir.Iterator,
    at: usize = 0,

    /// All 70 one after the other, or the skip.
    pub fn open() !Tunes {
        var others = std.fs.cwd().openDir(OTHERS, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => return err,
        };
        errdefer others.close();
        const named = try std.fs.cwd().openDir(NAMED, .{ .iterate = true });
        return .{ .dirs = .{ named, others }, .its = .{ named.iterate(), others.iterate() } };
    }

    pub fn close(self: *Tunes) void {
        for (&self.dirs) |*d| d.close();
    }

    /// The bytes are the caller's to free, the name holds until the next call.
    pub fn next(self: *Tunes, gpa: std.mem.Allocator) !?struct { name: []const u8, bytes: []u8 } {
        while (self.at < self.its.len) {
            const f = try self.its[self.at].next() orelse {
                self.at += 1;
                continue;
            };
            if (f.kind != .file or !swmod.isModuleName(f.name)) continue;
            if (self.at == 0 and for (OURS) |o| {
                if (std.mem.eql(u8, o, f.name)) break true;
            } else false) continue;
            return .{ .name = f.name, .bytes = try self.dirs[self.at].readFileAlloc(gpa, f.name, 1 << 20) };
        }
        return null;
    }
};
