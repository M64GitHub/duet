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
const sidrig = @import("sid/rig.zig");

pub const VERSION = 2;

/// One chip of the v2 rig. `channels` is 1-based like sid_channels was;
/// absent means the fixed home for that slot, which is what the cockpit
/// writes — it is spelled out anyway so the file stays readable and so
/// free-form M7 bindings have somewhere to live.
const RawChip = struct {
    model: ?[]const u8 = null, // "6581" | "8580"; absent = PARKED
    pan: i8 = 0, // -100 left .. +100 right (DUET-side monitor)
    channels: []const u8 = &.{}, // 1-based, order = voice
};

/// The on-disk shape (everything optional so v0 files stay minimal).
const Raw = struct {
    version: u32 = VERSION,
    name: []const u8 = "",
    author: []const u8 = "",
    comment: []const u8 = "",
    it: ?[]const u8 = null,
    swm: ?[]const u8 = null,
    swi: []const []const u8 = &.{},
    /// v2: the chip inventory + how many PCM columns are live.
    sids: []const RawChip = &.{},
    it_channels: ?u8 = null,
    /// v1 and older: ONE chip, spelled as a channel list and a model.
    /// Still read (a v1 project must keep opening); migrated into
    /// `sids[0]` below, and never written again.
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
    sid_channels: []const u8, // validated, 1-based — chip 0, v1 shape
    sid_model: ?[]const u8,
    /// THE RIG: the resolved chip inventory (channels here are 0-based,
    /// as everything below the file format is). A v1 project arrives
    /// here as a single chip, so nothing downstream has to know which
    /// version it was read from.
    rig: sidrig.Rig,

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
        if (sidrig.Model.parse(m) == null) return error.ProjectBadModel;
    }
    if (raw.sids.len > sidrig.MAX_SIDS) return error.ProjectBadChannels;
    for (raw.sids) |ch| {
        if (ch.model) |m| {
            if (sidrig.Model.parse(m) == null) return error.ProjectBadModel;
        }
        if (ch.channels.len > sidrig.VOICES) return error.ProjectBadChannels;
        for (ch.channels) |n| {
            if (n < 1 or n > 64) return error.ProjectBadChannels;
        }
    }
    if (raw.it_channels) |n| {
        if (n == 0 or n > 64) return error.ProjectBadChannels;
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
        .rig = buildRig(&raw),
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

/// Resolve the file's SID side into a Rig, whichever version wrote it.
/// v2 reads `sids` + `it_channels`; v1 (and every project saved before
/// session 17) migrates its `sid_channels` + `sid_model` pair into chip
/// 0, keeping its free-form binding exactly where it pointed. The IT
/// column count of a v1 file is inferred the same way main.zig infers
/// it for `--sid-channels`: the PCM columns are the ones BELOW the
/// lowest bound SID channel.
fn buildRig(raw: *const Raw) sidrig.Rig {
    var r = sidrig.Rig.init();
    var limit: usize = if (raw.it_channels) |n| n else 64;

    if (raw.sids.len > 0) {
        for (raw.sids, 0..) |c, i| {
            if (c.channels.len > 0) {
                var cs: [sidrig.VOICES]u8 = @splat(sidrig.UNBOUND);
                for (c.channels, 0..) |n, v| cs[v] = n - 1; // 1-based on disk
                r.chips[i].chans = cs;
            }
            r.chips[i].pan = c.pan;
            if (c.model) |m| r.chips[i].model = sidrig.Model.parse(m);
        }
    } else if (raw.sid_channels.len > 0) {
        var cs: [sidrig.VOICES]u8 = @splat(sidrig.UNBOUND);
        for (raw.sid_channels, 0..) |n, v| {
            if (v >= sidrig.VOICES) break;
            cs[v] = n - 1;
        }
        r.chips[0].chans = cs;
        r.chips[0].model = if (raw.sid_model) |m|
            sidrig.Model.parse(m) orelse .mos8580
        else
            .mos8580;
    }

    if (raw.it_channels == null) {
        for (r.chips) |c| {
            if (c.model == null) continue;
            for (c.chans) |ch| {
                if (ch < sidrig.MAX_CHANNELS) limit = @min(limit, @as(usize, ch));
            }
        }
        if (limit == 64) limit = 4; // no chips: the template's four
    }
    r.it_channels = @intCast(@max(@as(usize, 1), @min(limit, sidrig.IT_CAP)));
    // A hand-edited file can still describe an impossible rig; fall back
    // to the migration's own answer rather than refusing to open it.
    r.validate() catch {
        r.it_channels = 1;
        r.validate() catch {
            r = sidrig.Rig.init();
        };
    };
    return r;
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
    /// The rig, saved as `.it_channels` + `.sids`. A rig with no live
    /// chip and the default column count emits neither, so a plain IT
    /// project stays as short as it ever was.
    rig: sidrig.Rig = sidrig.Rig.init(),
};

pub const SaveError = error{ ProjectWrite, OutOfMemory };

/// Write a project file (the config.zig std.zon.stringify recipe).
/// What load() accepts, save() emits — the round-trip test pins it.
/// The on-disk mirror carries sid_channels as u16 so stringify emits
/// the documented `.{ 5, 6, 7 }` container instead of a "\x05.."
/// string (u8 slices are strings to ZON); the parser accepts both.
pub fn save(gpa: std.mem.Allocator, path: []const u8, spec: SaveSpec) SaveError!void {
    const OutChip = struct {
        model: ?[]const u8 = null,
        pan: i8 = 0,
        channels: []const u16 = &.{},
    };
    const Out = struct {
        version: u32,
        name: []const u8,
        author: []const u8 = "",
        it: ?[]const u8 = null,
        swm: ?[]const u8 = null,
        swi: []const []const u8 = &.{},
        it_channels: ?u8 = null,
        sids: []const OutChip = &.{},
    };

    // Chips are written up to the LAST live one, so a rig using only
    // chip 1 stays a one-entry list while a rig with chip 3 parked in
    // the middle keeps its slot numbering (the index IS the chip).
    var chips: [sidrig.MAX_SIDS]OutChip = @splat(.{});
    var chans16: [sidrig.MAX_SIDS][sidrig.VOICES]u16 = undefined;
    var n_chips: usize = 0;
    for (spec.rig.chips, 0..) |c, i| {
        var n: usize = 0;
        for (c.chans) |ch| {
            if (ch >= sidrig.MAX_CHANNELS) continue;
            chans16[i][n] = @as(u16, ch) + 1; // 1-based on disk
            n += 1;
        }
        chips[i] = .{
            .model = if (c.model) |m| m.name() else null,
            .pan = c.pan,
            .channels = chans16[i][0..n],
        };
        if (c.model != null) n_chips = i + 1;
    }

    const out = Out{
        .version = VERSION,
        .name = spec.name,
        .author = spec.author,
        .it = spec.it,
        .swm = spec.swm,
        .swi = spec.swi,
        .it_channels = if (n_chips > 0) spec.rig.it_channels else null,
        .sids = chips[0..n_chips],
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
        .rig = templateRig(),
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
    try std.testing.expectEqual(@as(usize, 1), p.rig.activeCount());
    try std.testing.expectEqualSlices(u8, &.{ 4, 5, 6 }, &p.rig.chips[0].chans);
    try std.testing.expectEqual(@as(u8, 4), p.rig.it_channels);
}

/// The duet template's rig, as the tests below want it: chip 0 on the
/// old free-form SD05-07 (0-based 4,5,6) under four PCM columns.
fn templateRig() sidrig.Rig {
    var r = sidrig.Rig.init();
    r.it_channels = 4;
    r.chips[0].chans = .{ 4, 5, 6 };
    r.chips[0].model = .mos8580;
    return r;
}

test "project: reserved-columns save (no swi yet) loads back" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const zon_path = try std.fmt.bufPrint(&pbuf, "{s}/t.zon", .{dir});
    try save(gpa, zon_path, .{ .name = "untitled", .it = "t.it", .rig = templateRig() });
    var p = try load(gpa, zon_path);
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 1), p.rig.activeCount());
    try std.testing.expectEqual(@as(usize, 0), p.swi.len);
}

// A project written before session 17 has ONE chip spelled as a channel
// list and a model. It must keep opening, land on chip 0 with its
// free-form binding intact, and infer its PCM column count the way the
// CLI does — the columns BELOW the lowest SID channel.
test "project: a v1 file migrates into chip 0, binding and all" {
    const gpa = std.testing.allocator;
    const src =
        \\.{ .version = 1, .name = "old", .it = "a.it", .swi = .{"b.swi"},
        \\   .sid_channels = .{ 5, 6, 7 }, .sid_model = "6581" }
    ;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const zon_path = try std.fmt.bufPrint(&pbuf, "{s}/v1.zon", .{dir});
    try std.fs.cwd().writeFile(.{ .sub_path = zon_path, .data = src });

    var p = try load(gpa, zon_path);
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 1), p.rig.activeCount());
    try std.testing.expectEqual(@as(?sidrig.Model, .mos6581), p.rig.chips[0].model);
    try std.testing.expectEqualSlices(u8, &.{ 4, 5, 6 }, &p.rig.chips[0].chans);
    try std.testing.expectEqual(@as(u8, 4), p.rig.it_channels); // below SD05
    try std.testing.expectEqual(@as(u64, 0b1110000), p.rig.sdMask());
    // and the v1 fields still read, for the code that has not moved yet
    try std.testing.expectEqualSlices(u8, &.{ 5, 6, 7 }, p.sid_channels);
}

// The v2 shape: several chips, per-chip models and pan, the fixed home.
test "project: a multi-chip rig round-trips with its models and pan" {
    const gpa = std.testing.allocator;
    var r = sidrig.Rig.init();
    r.it_channels = 8;
    r.chips[0].model = .mos8580;
    r.chips[0].pan = -40;
    r.chips[2].model = .mos6581; // chip 2 live, chip 1 PARKED in between
    r.chips[2].pan = 55;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &buf);
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const zon_path = try std.fmt.bufPrint(&pbuf, "{s}/rig.zon", .{dir});
    try save(gpa, zon_path, .{ .name = "rig", .it = "r.it", .rig = r });

    var p = try load(gpa, zon_path);
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 2), p.rig.activeCount());
    try std.testing.expectEqual(@as(u8, 8), p.rig.it_channels);
    try std.testing.expectEqual(@as(?sidrig.Model, .mos8580), p.rig.chips[0].model);
    try std.testing.expectEqual(@as(?sidrig.Model, null), p.rig.chips[1].model);
    try std.testing.expectEqual(@as(?sidrig.Model, .mos6581), p.rig.chips[2].model);
    try std.testing.expectEqual(@as(i8, -40), p.rig.chips[0].pan);
    try std.testing.expectEqual(@as(i8, 55), p.rig.chips[2].pan);
    // the fixed home survives the trip, and the view still packs the
    // parked chip's gap closed
    try std.testing.expectEqualSlices(u8, &.{ 52, 53, 54 }, &p.rig.chips[0].chans);
    try std.testing.expectEqualSlices(u8, &.{ 58, 59, 60 }, &p.rig.chips[2].chans);
    try std.testing.expectEqual(@as(usize, 14), p.rig.colCount());
    try std.testing.expectEqual(@as(?usize, 11), p.rig.colOf(58));
}
