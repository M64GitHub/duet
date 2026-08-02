//! Loader tests over the on-disk corpus. Run via `zig build test`
//! (cwd = project root; corpus lives in tests/corpus/).

const std = @import("std");
const loader = @import("loader.zig");

test {
    _ = @import("writer.zig"); // round-trip corpus tests live there
}

const CORPUS_DIRS = [_][]const u8{
    "tests/corpus/classics",
    "tests/corpus/openmpt-tests",
};

test "entire corpus loads" {
    const gpa = std.testing.allocator;
    var total: usize = 0;
    for (CORPUS_DIRS) |dirpath| {
        var dir = try std.fs.cwd().openDir(dirpath, .{ .iterate = true });
        defer dir.close();
        var iter = dir.iterate();
        while (try iter.next()) |e| {
            if (e.kind != .file) continue;
            if (!std.mem.endsWith(u8, e.name, ".it")) continue;
            const bytes = try dir.readFileAlloc(gpa, e.name, 64 << 20);
            defer gpa.free(bytes);
            const mod = loader.load(gpa, bytes) catch |err| {
                std.debug.print("FAILED to load {s}/{s}: {}\n", .{ dirpath, e.name, err });
                return err;
            };
            defer mod.deinit();
            // basic invariants on every module
            try std.testing.expect(mod.patterns.len > 0 or mod.orders.len > 0);
            for (mod.samples) |s| {
                try std.testing.expectEqual(
                    @as(usize, s.length) * s.channels,
                    s.data.len,
                );
                if (s.flags.loop) try std.testing.expect(s.loop_end <= s.length);
            }
            total += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 22), total);
}

test "dk-tune counts match openmpt123 --info" {
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/classics/dk-tune.it", 16 << 20);
    defer gpa.free(bytes);
    const mod = try loader.load(gpa, bytes);
    defer mod.deinit();
    // openmpt123 --info reports: Patterns 5, Instruments 2, Samples 2
    try std.testing.expectEqual(@as(usize, 5), mod.patterns.len);
    try std.testing.expectEqual(@as(usize, 2), mod.instruments.len);
    try std.testing.expectEqual(@as(usize, 2), mod.samples.len);
    try std.testing.expect(mod.flags.instruments);
    // both samples must carry PCM data
    for (mod.samples) |s| try std.testing.expect(s.data.len > 0);
}

test "non-IT data is rejected" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.NotAnItFile, loader.load(gpa, "MThd not a module"));
    try std.testing.expectError(error.UnexpectedEof, loader.load(gpa, "IM"));
}
