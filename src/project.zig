//! Project file — the tracker's own format (v0: load + display only).
//!
//! A project is a small ZON text file that references the plain,
//! standalone files being worked on and adds our own metadata. The
//! referenced files stay valid in their home ecosystems — that is the
//! export promise: saving always yields real .it / .swm / .swi files,
//! the project just ties them together.
//!
//! The SID side is EITHER/OR by design (m64, session 5):
//!   .swm = "song.swm"            — SW songs: SID notes live in SWM
//!                                  patterns (IT+SWM co-playback = M8,
//!                                  IT is the timing master there)
//!   .swi = .{ "a.swi", ... }     — hybrid: SID notes live in the IT
//!     .sid_channels = .{ 4,5,6 }   pattern on these channels (M7)
//! Never both, never auto-converted: where the SID notes live is the
//! user's model of the song, not a side effect of loading a file.
//! (An explicit "convert swi -> swm bank" action can come with M8.)
//!
//! Example (paths are relative to the project file):
//!   .{
//!       .version = 1,
//!       .name = "Neon Skyline",
//!       .author = "m64",
//!       .it = "skyline.it",
//!       .swi = .{ "bass.swi", "lead.swi" },
//!       .sid_channels = .{ 4, 5 },
//!       .sid_model = "8580",
//!   }

const std = @import("std");

pub const VERSION = 1;

/// The on-disk shape (everything optional so v0 files stay minimal).
const Raw = struct {
    version: u32 = VERSION,
    name: []const u8 = "",
    author: []const u8 = "",
    comment: []const u8 = "",
    it: ?[]const u8 = null,
    swm: ?[]const u8 = null,
    swi: []const []const u8 = &.{},
    sid_channels: []const u8 = &.{}, // 1-based pattern channels, order = voice
    sid_model: ?[]const u8 = null, // "6581" | "8580"
};

pub const Error = error{
    ProjectParse,
    ProjectBothSwmAndSwi,
    ProjectChannelsWithoutSwi,
    ProjectBadChannels,
    ProjectBadModel,
    ProjectNothingReferenced,
    ProjectVersionTooNew,
    OutOfMemory,
};

pub const Project = struct {
    arena: std.heap.ArenaAllocator,
    /// Directory of the project file; referenced paths resolve against it.
    dir: []const u8,
    name: []const u8,
    author: []const u8,
    comment: []const u8,
    it: ?[]const u8, // resolved paths
    swm: ?[]const u8,
    swi: []const []const u8,
    sid_channels: []const u8, // validated, 1-based
    sid_model: ?[]const u8,

    pub fn deinit(self: *Project) void {
        self.arena.deinit();
    }
};

/// Load + validate a project file. All returned strings live in the
/// project's arena.
pub fn load(gpa: std.mem.Allocator, path: []const u8) Error!Project {
    const src = std.fs.cwd().readFileAllocOptions(
        gpa,
        path,
        1 << 20,
        null,
        .of(u8),
        0,
    ) catch return error.ProjectParse;
    defer gpa.free(src);

    var diag: std.zon.parse.Diagnostics = .{};
    defer diag.deinit(gpa);
    const raw = std.zon.parse.fromSlice(Raw, gpa, src, &diag, .{
        .ignore_unknown_fields = true, // forward compat: newer fields load
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            std.debug.print("project: {s}: {f}\n", .{ path, diag });
            return error.ProjectParse;
        },
    };
    defer std.zon.parse.free(gpa, raw);

    // ---- validation --------------------------------------------------
    if (raw.version > VERSION) return error.ProjectVersionTooNew;
    if (raw.swm != null and raw.swi.len > 0) return error.ProjectBothSwmAndSwi;
    if (raw.it == null and raw.swm == null and raw.swi.len == 0)
        return error.ProjectNothingReferenced;
    if (raw.sid_channels.len > 0 and raw.swi.len == 0)
        return error.ProjectChannelsWithoutSwi;
    if (raw.sid_channels.len > 3) return error.ProjectBadChannels;
    for (raw.sid_channels, 0..) |ch, i| {
        if (ch < 1 or ch > 64) return error.ProjectBadChannels;
        for (raw.sid_channels[0..i]) |prev| {
            if (prev == ch) return error.ProjectBadChannels;
        }
    }
    if (raw.sid_model) |m| {
        if (!std.mem.eql(u8, m, "6581") and !std.mem.eql(u8, m, "8580"))
            return error.ProjectBadModel;
    }

    // ---- resolve into the arena -------------------------------------
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const dir = std.fs.path.dirname(path) orelse ".";
    var p = Project{
        .arena = arena,
        .dir = try a.dupe(u8, dir),
        .name = try a.dupe(u8, raw.name),
        .author = try a.dupe(u8, raw.author),
        .comment = try a.dupe(u8, raw.comment),
        .it = null,
        .swm = null,
        .swi = &.{},
        .sid_channels = try a.dupe(u8, raw.sid_channels),
        .sid_model = null,
    };
    if (raw.it) |f| p.it = try resolve(a, dir, f);
    if (raw.swm) |f| p.swm = try resolve(a, dir, f);
    if (raw.sid_model) |m| p.sid_model = try a.dupe(u8, m);
    if (raw.swi.len > 0) {
        const list = try a.alloc([]const u8, raw.swi.len);
        for (raw.swi, 0..) |f, i| list[i] = try resolve(a, dir, f);
        p.swi = list;
    }
    return p;
}

fn resolve(a: std.mem.Allocator, dir: []const u8, rel: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(rel)) return a.dupe(u8, rel);
    return std.fs.path.join(a, &.{ dir, rel });
}

// ------------------------------------------------------------------ tests

fn parseInline(gpa: std.mem.Allocator, comptime zon: [:0]const u8) Error!Project {
    // route through a temp file so load()'s full path (incl. dir
    // resolution) is exercised
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    tmp.dir.writeFile(.{ .sub_path = "t.zon", .data = zon }) catch
        return error.ProjectParse;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = tmp.dir.realpath("t.zon", &buf) catch return error.ProjectParse;
    return load(gpa, p);
}

test "project: hybrid swi form parses, paths resolve to the project dir" {
    const gpa = std.testing.allocator;
    var p = try parseInline(gpa,
        \\.{
        \\    .name = "Test Song",
        \\    .author = "m64",
        \\    .it = "song.it",
        \\    .swi = .{ "bass.swi", "lead.swi" },
        \\    .sid_channels = .{ 4, 5 },
        \\    .sid_model = "8580",
        \\}
    );
    defer p.deinit();
    try std.testing.expectEqualStrings("Test Song", p.name);
    try std.testing.expect(p.it != null);
    try std.testing.expect(std.mem.endsWith(u8, p.it.?, "song.it"));
    try std.testing.expect(std.fs.path.isAbsolute(p.it.?)); // joined to tmp dir
    try std.testing.expectEqual(@as(usize, 2), p.swi.len);
    try std.testing.expectEqualSlices(u8, &.{ 4, 5 }, p.sid_channels);
}

test "project: it+swm co-playback form (corpus co-demo.zon)" {
    const gpa = std.testing.allocator;
    var p = try load(gpa, "tests/corpus/coplay/co-demo.zon");
    defer p.deinit();
    try std.testing.expect(p.it != null);
    try std.testing.expect(std.mem.endsWith(u8, p.it.?, "co-demo.it"));
    try std.testing.expect(p.swm != null);
    try std.testing.expect(std.mem.endsWith(u8, p.swm.?, "congabeat.swm"));
    try std.testing.expectEqual(@as(usize, 0), p.swi.len);
    try std.testing.expectEqual(@as(usize, 0), p.sid_channels.len);
    // both referenced files exist relative to the project dir
    try std.fs.cwd().access(p.it.?, .{});
    try std.fs.cwd().access(p.swm.?, .{});
}

test "project: swm form; both-sources and orphan channels are rejected" {
    const gpa = std.testing.allocator;
    var p = try parseInline(gpa,
        \\.{ .name = "SW", .swm = "tune.swm" }
    );
    defer p.deinit();
    try std.testing.expect(p.swm != null);
    try std.testing.expectEqual(@as(usize, 0), p.swi.len);

    try std.testing.expectError(error.ProjectBothSwmAndSwi, parseInline(gpa,
        \\.{ .it = "a.it", .swm = "b.swm", .swi = .{ "c.swi" } }
    ));
    try std.testing.expectError(error.ProjectChannelsWithoutSwi, parseInline(gpa,
        \\.{ .it = "a.it", .sid_channels = .{ 4 } }
    ));
    try std.testing.expectError(error.ProjectBadChannels, parseInline(gpa,
        \\.{ .it = "a.it", .swi = .{ "c.swi" }, .sid_channels = .{ 4, 4 } }
    ));
    try std.testing.expectError(error.ProjectNothingReferenced, parseInline(gpa,
        \\.{ .name = "empty" }
    ));
    try std.testing.expectError(error.ProjectBadModel, parseInline(gpa,
        \\.{ .it = "a.it", .sid_model = "6582" }
    ));
}
