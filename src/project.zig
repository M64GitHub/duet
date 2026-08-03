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
    // channels need somewhere for SID notes to live: an swi pool, or an
    // IT song with RESERVED columns (the duet template — instruments
    // arrive later). Channels next to an .swm stay invalid (either/or).
    if (raw.sid_channels.len > 0 and (raw.swm != null or
        (raw.swi.len == 0 and raw.it == null)))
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

// ------------------------------------------------------------------ save

/// What a save writes. Paths must already be relative to the .zon's
/// own directory (or absolute) — the caller decides that policy.
pub const SaveSpec = struct {
    name: []const u8 = "",
    author: []const u8 = "",
    it: ?[]const u8 = null,
    swm: ?[]const u8 = null,
    swi: []const []const u8 = &.{},
    sid_channels: []const u8 = &.{}, // 1-based, order = voice
    sid_model: ?[]const u8 = null,
};

pub const SaveError = error{ ProjectWrite, OutOfMemory };

/// Write a project file (the config.zig std.zon.stringify recipe).
/// What load() accepts, save() emits — the round-trip test pins it.
/// The on-disk mirror carries sid_channels as u16 so stringify emits
/// the documented `.{ 5, 6, 7 }` container instead of a "\x05.."
/// string (u8 slices are strings to ZON); the parser accepts both.
pub fn save(gpa: std.mem.Allocator, path: []const u8, spec: SaveSpec) SaveError!void {
    const Out = struct {
        version: u32,
        name: []const u8,
        author: []const u8 = "",
        it: ?[]const u8 = null,
        swm: ?[]const u8 = null,
        swi: []const []const u8 = &.{},
        sid_channels: []const u16 = &.{},
        sid_model: ?[]const u8 = null,
    };
    var chans16: [3]u16 = undefined;
    const nch = @min(spec.sid_channels.len, 3);
    for (spec.sid_channels[0..nch], 0..) |ch, i| chans16[i] = ch;
    const out = Out{
        .version = VERSION,
        .name = spec.name,
        .author = spec.author,
        .it = spec.it,
        .swm = spec.swm,
        .swi = spec.swi,
        .sid_channels = chans16[0..nch],
        .sid_model = spec.sid_model,
    };
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    std.zon.stringify.serialize(out, .{
        .emit_default_optional_fields = false,
    }, &aw.writer) catch return error.OutOfMemory;
    aw.writer.writeByte('\n') catch return error.OutOfMemory;
    std.fs.cwd().writeFile(.{ .sub_path = path, .data = aw.writer.buffered() }) catch
        return error.ProjectWrite;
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
    // reserved columns: channels on a plain .it are LEGAL since M9 (the
    // duet template saves before any .swi arrives)
    {
        var rp = try parseInline(gpa,
            \\.{ .it = "a.it", .sid_channels = .{ 5, 6, 7 } }
        );
        defer rp.deinit();
        try std.testing.expectEqualSlices(u8, &.{ 5, 6, 7 }, rp.sid_channels);
    }
    // ...but channels next to an .swm stay invalid (either/or)
    try std.testing.expectError(error.ProjectChannelsWithoutSwi, parseInline(gpa,
        \\.{ .swm = "b.swm", .sid_channels = .{ 4 } }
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

test "project: save -> load round-trip (what we emit, we accept)" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const zon_path = try std.fmt.bufPrint(&pbuf, "{s}/jam.zon", .{dir});

    try save(gpa, zon_path, .{
        .name = "untitled",
        .author = "m64",
        .it = "jam.it",
        .swi = &.{ "bass.swi", "/abs/lead.swi" },
        .sid_channels = &.{ 5, 6, 7 },
    });

    var p = try load(gpa, zon_path);
    defer p.deinit();
    try std.testing.expectEqualStrings("untitled", p.name);
    try std.testing.expectEqualStrings("m64", p.author);
    try std.testing.expect(std.mem.endsWith(u8, p.it.?, "jam.it"));
    try std.testing.expect(std.fs.path.isAbsolute(p.it.?));
    try std.testing.expectEqual(@as(usize, 2), p.swi.len);
    try std.testing.expect(std.mem.endsWith(u8, p.swi[0], "bass.swi"));
    try std.testing.expectEqualStrings("/abs/lead.swi", p.swi[1]);
    try std.testing.expectEqualSlices(u8, &.{ 5, 6, 7 }, p.sid_channels);
    try std.testing.expectEqual(@as(?[]const u8, null), p.sid_model);
}

test "project: reserved-columns save (no swi yet) loads back" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const zon_path = try std.fmt.bufPrint(&pbuf, "{s}/t.zon", .{dir});
    try save(gpa, zon_path, .{ .name = "untitled", .it = "t.it", .sid_channels = &.{ 5, 6, 7 } });
    var p = try load(gpa, zon_path);
    defer p.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 5, 6, 7 }, p.sid_channels);
    try std.testing.expectEqual(@as(usize, 0), p.swi.len);
}
