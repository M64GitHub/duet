//! User config — ~/.config/duet/config.zon (ZON, like keys.zon
//! and projects). v1 holds the FILE DIALOG memory:
//!
//!   - 8 favorite directories, SHARED across every open/save dialog
//!     (keys 1-8 jump there, Shift+1-8 stores the current dir)
//!   - the last-used directory per dialog context (project / module /
//!     swm / swi / any), so each dialog reopens where it left off
//!
//!   - THE COLOUR SCHEME (s166): the project page's COLOURS pick —
//!     the user's, never a song's, so it lives here and nowhere else
//!
//!   - POPUP: whether a page says its name in big letters when one comes to it
//!   - PULSE: whether the pattern grid lights up with the notes: off, line, char
//!
//!   - whether the welcome of the first start has been shown
//!
//!   - THE RECENT LIST (s177, XXXIII): the last 12 songs opened or
//!     saved, newest first, absolute paths — the PROJECT page's FILES
//!     chapter lists them. Yours, not a song's, like the favorites
//!
//! Reads are forgiving (missing file = defaults, unknown fields
//! ignored so newer configs load in older builds); writes go through
//! a temp file + rename so a crash never eats the config.

const std = @import("std");
const builtin = @import("builtin");
const place = @import("place.zig");

pub const N_FAVS = 8;

/// THE RECENT LIST's length (s177, m64's ruling: "12" over the 8 of the
/// first sketch — the page scrolls, so a longer list costs nothing).
pub const N_RECENT = 12;

/// The user's home directory — $HOME on posix, %USERPROFILE% on windows
/// (WTF-16 there, hence the buffer; posix ignores it). Null when unset.
/// Every "~"-shaped path in DUET goes through here so the windows build
/// stays honest (M19).
pub fn homeDir(buf: []u8) ?[]const u8 {
    if (builtin.os.tag == .windows) {
        const w = std.process.getenvW(
            std.unicode.utf8ToUtf16LeStringLiteral("USERPROFILE"),
        ) orelse return null;
        const n = std.unicode.utf16LeToUtf8(buf, w) catch return null;
        return buf[0..n];
    }
    return std.posix.getenv("HOME");
}

/// Where a dialog opens: in the folder it remembers, else in the working folder,
/// else in the home folder. One that cannot be opened counts as none, and stays
/// remembered: its disk may not be plugged in today. `/` as the working folder
/// counts as none, too: the Finder starts a program there, and no song lives in it.
pub fn dialogDir(remembered: ?[]const u8, cwd: ?[]const u8, home: ?[]const u8) []const u8 {
    if (opens(remembered)) |d| return d;
    if (cwd) |d| if (!std.mem.eql(u8, d, "/")) if (opens(d)) |x| return x;
    return opens(home) orelse "/";
}

/// ... and one that saves: never in a folder that takes no files, whatever was
/// opened there.
pub fn saveDir(remembered: ?[]const u8, cwd: ?[]const u8, home: ?[]const u8) []const u8 {
    return dialogDir(takes(remembered), takes(cwd), home);
}

fn takes(dir: ?[]const u8) ?[]const u8 {
    return if (place.takesFiles(dir orelse return null)) dir else null;
}

/// `dir` if it can be listed right now.
pub fn opens(dir: ?[]const u8) ?[]const u8 {
    var d = std.fs.cwd().openDir(dir orelse return null, .{ .iterate = true }) catch return null;
    d.close();
    return dir;
}

/// The home folder where the working folder is `/`, for a file that is written
/// without a dialog. Null = the working folder is somebody's choice, and stands.
pub fn homeForRoot(buf: []u8) ?[]const u8 {
    var cwd: [std.fs.max_path_bytes]u8 = undefined;
    const at = std.process.getCwd(&cwd) catch return null;
    return if (std.mem.eql(u8, at, "/")) homeDir(buf) else null;
}

/// Which dialog is asking — selects the remembered start directory.
/// Extend freely (wav, theme, ...); unknown fields on disk are ignored.
/// `.import` is THE IMPORT's source picker (s45): it lists the same
/// four module extensions as `.swm` but means the opposite thing —
/// that file is READ FOR PARTS, it does not become the session — and
/// the pick handler dispatches on exactly this.
pub const Context = enum { any, project, module, swm, swi, import, wav, sid };

/// The on-disk shape: flat scalar fields, "" = unset — hand-editable,
/// and flat because std.zon's comptime parser chokes on array fields
/// (branch quota, and @setEvalBranchQuota can't reach the generic).
const Disk = struct {
    fav1: []const u8 = "",
    fav2: []const u8 = "",
    fav3: []const u8 = "",
    fav4: []const u8 = "",
    fav5: []const u8 = "",
    fav6: []const u8 = "",
    fav7: []const u8 = "",
    fav8: []const u8 = "",
    last_any: []const u8 = "",
    last_project: []const u8 = "",
    last_module: []const u8 = "",
    last_swm: []const u8 = "",
    last_swi: []const u8 = "",
    last_import: []const u8 = "",
    /// XXXI: where a wav sheet was last written
    last_wav: []const u8 = "",
    /// ... and a .sid
    last_sid: []const u8 = "",
    /// the scheme's name as `theme.SCHEMES` spells it; "" = DUET
    scheme: []const u8 = "",
    /// the key layout KEYS on the PROJECT page picked: "impulse", "sidwizard", "own"; "" = never
    keys: []const u8 = "",
    /// XXVIII B1: the pattern page's order rail folded away (ALT+R)
    rail_folded: bool = false,
    /// POPUP on the PROJECT page: the big name of a page
    big_name: bool = true,
    /// PULSE under it, the grid's light: "off", "line", "char"; "" = never picked, OFF
    pulse: []const u8 = "",
    /// the welcome of the first start has been shown
    welcomed: bool = false,
    /// XXXIII THE RECENT LIST, newest first. A NESTED struct, not twelve
    /// more flat fields: std.zon's parser unrolls a struct's fields at
    /// comptime and the flat Disk ran out of branch quota the moment it
    /// grew past ~30 (the same wall the favorites comment names); a
    /// nested struct is its own instantiation with its own quota.
    recent: RecentDisk = .{},
};

/// `.recent = .{ .r1 = "/path/newest.zon", .r2 = ... }` — "" = unused.
const RecentDisk = struct {
    r1: []const u8 = "",
    r2: []const u8 = "",
    r3: []const u8 = "",
    r4: []const u8 = "",
    r5: []const u8 = "",
    r6: []const u8 = "",
    r7: []const u8 = "",
    r8: []const u8 = "",
    r9: []const u8 = "",
    r10: []const u8 = "",
    r11: []const u8 = "",
    r12: []const u8 = "",
};

/// The field for slot `i` (0 = newest), read off the struct itself —
/// a `comptimePrint` per field inside every unrolled loop ran the
/// caller out of branch quota.
fn recentField(comptime i: usize) []const u8 {
    return std.meta.fields(RecentDisk)[i].name;
}

comptime {
    std.debug.assert(std.meta.fields(RecentDisk).len == N_RECENT);
}

fn favField(disk: anytype, comptime i: usize) @TypeOf(@field(disk, "fav1")) {
    return @field(disk, std.fmt.comptimePrint("fav{d}", .{i + 1}));
}

pub const Config = struct {
    gpa: std.mem.Allocator,
    favorites: [N_FAVS]?[]u8 = @splat(null),
    last: std.EnumArray(Context, ?[]u8) =
        std.EnumArray(Context, ?[]u8).initFill(null),
    /// The COLOURS pick (s166), null = never picked (DUET).
    scheme: ?[]u8 = null,
    /// The KEYS pick, null = never picked: the user's own file when there is one.
    keys: ?[]u8 = null,
    /// The ORDER RAIL's fold (ALT+R, s168) — a view preference, kept
    /// like the scheme so the next start opens the page the same way.
    rail_folded: bool = false,
    /// The POPUP switch: a page's name in big letters when one comes to it.
    big_name: bool = true,
    /// The PULSE switch's word, null = never picked (OFF).
    pulse: ?[]u8 = null,
    /// The welcome has been shown on this machine.
    welcomed: bool = false,
    /// XXXIII THE RECENT LIST: owned absolute paths, newest first.
    recent: [N_RECENT][]const u8 = @splat(""),
    recent_n: usize = 0,
    /// A FIXTURE LIST (`--recent-list`, and every scripted shot or dump):
    /// the list is this run's alone — read, shown, pushed to, and never
    /// written back over the user's own.
    recent_fixed: bool = false,

    pub fn deinit(self: *Config) void {
        for (&self.favorites) |*f| {
            if (f.*) |s| self.gpa.free(s);
            f.* = null;
        }
        var it = self.last.iterator();
        while (it.next()) |e| {
            if (e.value.*) |s| self.gpa.free(s);
            e.value.* = null;
        }
        if (self.scheme) |sc| self.gpa.free(sc);
        self.scheme = null;
        if (self.keys) |k| self.gpa.free(k);
        self.keys = null;
        if (self.pulse) |p| self.gpa.free(p);
        self.pulse = null;
        self.clearRecent();
    }

    // ------------------------------------------- XXXIII THE RECENT LIST

    /// The list, newest first — the slice the PROJECT page draws. It
    /// borrows this config's strings: re-take it after every change.
    pub fn recentList(self: *const Config) []const []const u8 {
        return self.recent[0..self.recent_n];
    }

    fn clearRecent(self: *Config) void {
        for (self.recent[0..self.recent_n]) |p| self.gpa.free(p);
        self.recent = @splat("");
        self.recent_n = 0;
    }

    /// Put `path` (absolute) at the top: an entry already in the list
    /// MOVES there, and the oldest falls off the end past `N_RECENT`.
    /// Pure — no disk; `noteRecent` is the road that also writes.
    pub fn pushRecent(self: *Config, path: []const u8) void {
        if (path.len == 0) return;
        const copy = self.gpa.dupe(u8, path) catch return;
        self.dropRecent(path);
        if (self.recent_n == N_RECENT) {
            self.gpa.free(self.recent[N_RECENT - 1]);
            self.recent_n -= 1;
        }
        var i = self.recent_n;
        while (i > 0) : (i -= 1) self.recent[i] = self.recent[i - 1];
        self.recent[0] = copy;
        self.recent_n += 1;
    }

    /// Take `path` out of the list, wherever it stands. Pure.
    pub fn dropRecent(self: *Config, path: []const u8) void {
        var i: usize = 0;
        while (i < self.recent_n) {
            if (std.mem.eql(u8, self.recent[i], path)) {
                self.gpa.free(self.recent[i]);
                var j = i;
                while (j + 1 < self.recent_n) : (j += 1) self.recent[j] = self.recent[j + 1];
                self.recent_n -= 1;
                self.recent[self.recent_n] = "";
            } else i += 1;
        }
    }

    /// m64's rule: only files that can be READ stay listed — a song
    /// that was deleted or moved goes. `readable` is the test (the app
    /// passes `fileReadable`; the unit tests pass their own). Returns
    /// how many entries went.
    pub fn pruneRecent(self: *Config, readable: *const fn ([]const u8) bool) usize {
        var gone: usize = 0;
        var i: usize = 0;
        while (i < self.recent_n) {
            if (readable(self.recent[i])) {
                i += 1;
                continue;
            }
            self.dropRecent(self.recent[i]);
            gone += 1;
        }
        return gone;
    }

    /// THE ROAD THAT WRITES: re-read the list on disk first (a second
    /// DUET may have opened something since this one loaded), put
    /// `path` on top, save. A fixture list never touches the disk.
    pub fn noteRecent(self: *Config, path: []const u8) void {
        if (!self.recent_fixed) self.reloadRecent();
        self.pushRecent(path);
        if (!self.recent_fixed) self.save();
    }

    /// ... and its twin for DEL on an entry: the same re-read, out, save.
    pub fn forgetRecent(self: *Config, path: []const u8) void {
        if (!self.recent_fixed) self.reloadRecent();
        self.dropRecent(path);
        if (!self.recent_fixed) self.save();
    }

    /// Replace the in-memory list with the one on disk. Only the list:
    /// favorites and last directories keep this session's own values,
    /// exactly as they always have. A missing or broken file leaves the
    /// list as it stands.
    fn reloadRecent(self: *Config) void {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = configPath(&path_buf) orelse return;
        var parsed = readDisk(self.gpa, path) orelse return;
        defer parsed.deinit(self.gpa);
        self.clearRecent();
        self.takeRecent(parsed.disk);
    }

    fn takeRecent(self: *Config, disk: Disk) void {
        inline for (0..N_RECENT) |i| {
            const v = @field(disk.recent, recentField(i));
            if (v.len > 0 and self.recent_n < N_RECENT) {
                if (self.gpa.dupe(u8, v)) |copy| {
                    self.recent[self.recent_n] = copy;
                    self.recent_n += 1;
                } else |_| {}
            }
        }
    }

    /// `--recent-list FILE` (and the blank list every scripted shot and
    /// dump gets): this run's list, one absolute path per line, never
    /// written back.
    pub fn fixRecent(self: *Config, paths: []const []const u8) void {
        self.clearRecent();
        self.recent_fixed = true;
        for (paths) |p| {
            if (self.recent_n == N_RECENT) break;
            const copy = self.gpa.dupe(u8, p) catch break;
            self.recent[self.recent_n] = copy;
            self.recent_n += 1;
        }
    }

    pub fn favorite(self: *const Config, slot: usize) ?[]const u8 {
        if (slot >= N_FAVS) return null;
        return self.favorites[slot];
    }

    /// Store `dir` in a favorite slot (dupes; frees the old one) and save.
    pub fn setFavorite(self: *Config, slot: usize, dir: []const u8) void {
        if (slot >= N_FAVS) return;
        const copy = self.gpa.dupe(u8, dir) catch return;
        if (self.favorites[slot]) |old| self.gpa.free(old);
        self.favorites[slot] = copy;
        self.save();
    }

    /// Remember the COLOURS pick and write the config at once — a
    /// scheme is picked by eye, so it has to survive the next start.
    pub fn setScheme(self: *Config, name: []const u8) void {
        const copy = self.gpa.dupe(u8, name) catch return;
        if (self.scheme) |old| self.gpa.free(old);
        self.scheme = copy;
        self.save();
    }

    /// ... and the KEYS pick, by the same rule.
    pub fn setKeys(self: *Config, name: []const u8) void {
        const copy = self.gpa.dupe(u8, name) catch return;
        if (self.keys) |old| self.gpa.free(old);
        self.keys = copy;
        self.save();
    }

    pub fn setRailFolded(self: *Config, folded: bool) void {
        self.rail_folded = folded;
        self.save();
    }

    pub fn setBigName(self: *Config, on: bool) void {
        self.big_name = on;
        self.save();
    }

    pub fn setWelcomed(self: *Config) void {
        self.welcomed = true;
        self.save();
    }

    pub fn setPulse(self: *Config, name: []const u8) void {
        const copy = self.gpa.dupe(u8, name) catch return;
        if (self.pulse) |old| self.gpa.free(old);
        self.pulse = copy;
        self.save();
    }

    pub fn lastDir(self: *const Config, ctx: Context) ?[]const u8 {
        return self.last.get(ctx);
    }

    /// Remember the directory a file was picked from (dupes) and save.
    pub fn setLastDir(self: *Config, ctx: Context, dir: []const u8) void {
        const copy = self.gpa.dupe(u8, dir) catch return;
        if (self.last.get(ctx)) |old| self.gpa.free(old);
        self.last.set(ctx, copy);
        self.save();
    }

    /// Write ~/.config/duet/config.zon (temp + rename). Failures
    /// only cost the memory of favorites — never the session — so they
    /// warn on stderr and move on.
    pub fn save(self: *const Config) void {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = configPath(&path_buf) orelse return;
        const dir_path = std.fs.path.dirname(path) orelse return;
        std.fs.cwd().makePath(dir_path) catch |err| {
            std.debug.print("config: cannot create {s}: {}\n", .{ dir_path, err });
            return;
        };

        var disk: Disk = .{};
        inline for (0..N_FAVS) |i| {
            @field(disk, std.fmt.comptimePrint("fav{d}", .{i + 1})) =
                self.favorites[i] orelse "";
        }
        disk.last_any = self.last.get(.any) orelse "";
        disk.last_project = self.last.get(.project) orelse "";
        disk.last_module = self.last.get(.module) orelse "";
        disk.last_swm = self.last.get(.swm) orelse "";
        disk.last_swi = self.last.get(.swi) orelse "";
        disk.last_import = self.last.get(.import) orelse "";
        disk.last_wav = self.last.get(.wav) orelse "";
        disk.last_sid = self.last.get(.sid) orelse "";
        disk.scheme = self.scheme orelse "";
        disk.keys = self.keys orelse "";
        disk.rail_folded = self.rail_folded;
        disk.big_name = self.big_name;
        disk.pulse = self.pulse orelse "";
        disk.welcomed = self.welcomed;
        inline for (0..N_RECENT) |i| {
            @field(disk.recent, recentField(i)) = if (i < self.recent_n) self.recent[i] else "";
        }
        // A FIXTURE LIST IS NEVER WRITTEN: a favorite stored during a
        // `--recent-list` run keeps the list that is already on disk
        var kept = if (self.recent_fixed) readDisk(self.gpa, path) else null;
        defer if (kept) |*k| k.deinit(self.gpa);
        if (self.recent_fixed) {
            inline for (0..N_RECENT) |i| {
                @field(disk.recent, recentField(i)) = if (kept) |k| @field(k.disk.recent, recentField(i)) else "";
            }
        }

        var aw = std.Io.Writer.Allocating.init(self.gpa);
        defer aw.deinit();
        std.zon.stringify.serialize(disk, .{}, &aw.writer) catch return;

        var dir = std.fs.cwd().openDir(dir_path, .{}) catch return;
        defer dir.close();
        var af = dir.atomicFile(std.fs.path.basename(path), .{ .write_buffer = &.{} }) catch |err| {
            std.debug.print("config: cannot write {s}: {}\n", .{ path, err });
            return;
        };
        defer af.deinit();
        af.file_writer.interface.writeAll(aw.writer.buffered()) catch return;
        af.finish() catch |err| {
            std.debug.print("config: cannot write {s}: {}\n", .{ path, err });
            return;
        };
    }
};

/// Load the config; a missing/broken file is simply the default config
/// (broken warns — the user typed something into it).
pub fn load(gpa: std.mem.Allocator) Config {
    var cfg = Config{ .gpa = gpa };
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = configPath(&path_buf) orelse return cfg;
    var parsed = readDisk(gpa, path) orelse return cfg;
    defer parsed.deinit(gpa);
    const raw = parsed.disk;

    inline for (0..N_FAVS) |i| {
        const f = favField(raw, i);
        if (f.len > 0) cfg.favorites[i] = gpa.dupe(u8, f) catch null;
    }
    setIf(&cfg, .any, raw.last_any);
    setIf(&cfg, .project, raw.last_project);
    setIf(&cfg, .module, raw.last_module);
    setIf(&cfg, .swm, raw.last_swm);
    setIf(&cfg, .swi, raw.last_swi);
    setIf(&cfg, .import, raw.last_import);
    setIf(&cfg, .wav, raw.last_wav);
    setIf(&cfg, .sid, raw.last_sid);
    if (raw.scheme.len > 0) cfg.scheme = gpa.dupe(u8, raw.scheme) catch null;
    if (raw.keys.len > 0) cfg.keys = gpa.dupe(u8, raw.keys) catch null;
    cfg.rail_folded = raw.rail_folded;
    cfg.big_name = raw.big_name;
    cfg.welcomed = raw.welcomed;
    if (raw.pulse.len > 0) cfg.pulse = gpa.dupe(u8, raw.pulse) catch null;
    cfg.takeRecent(raw);
    return cfg;
}

/// The file on disk, parsed — or null when it is missing (silently) or
/// broken (with a warning: the user typed something into it).
const Parsed = struct {
    disk: Disk,
    fn deinit(self: *Parsed, gpa: std.mem.Allocator) void {
        std.zon.parse.free(gpa, self.disk);
    }
};

fn readDisk(gpa: std.mem.Allocator, path: []const u8) ?Parsed {
    const src = std.fs.cwd().readFileAllocOptions(
        gpa,
        path,
        1 << 20,
        null,
        .of(u8),
        0,
    ) catch return null;
    defer gpa.free(src);
    var diag: std.zon.parse.Diagnostics = .{};
    defer diag.deinit(gpa);
    const raw = std.zon.parse.fromSlice(Disk, gpa, src, &diag, .{
        .ignore_unknown_fields = true,
    }) catch {
        std.debug.print("config: {s}: parse failed — using defaults\n", .{path});
        return null;
    };
    return .{ .disk = raw };
}

/// m64's rule for THE RECENT LIST: listed means READABLE — opened for
/// reading right now, not merely present (a file whose permissions
/// changed is as gone as a deleted one).
pub fn fileReadable(path: []const u8) bool {
    const f = std.fs.cwd().openFile(path, .{}) catch return false;
    f.close();
    return true;
}

fn setIf(cfg: *Config, ctx: Context, val: []const u8) void {
    if (val.len == 0) return;
    cfg.last.set(ctx, cfg.gpa.dupe(u8, val) catch null);
}

fn configPath(buf: *[std.fs.max_path_bytes]u8) ?[]u8 {
    var hbuf: [std.fs.max_path_bytes]u8 = undefined;
    const home = homeDir(&hbuf) orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.config/duet/config.zon", .{home}) catch null;
}

// ---------------------------------------------------------------- tests

const tst = std.testing;

fn listIs(cfg: *const Config, want: []const []const u8) !void {
    try tst.expectEqual(want.len, cfg.recent_n);
    for (want, cfg.recentList()) |w, got| try tst.expectEqualStrings(w, got);
}

/// Three folders that are there, and the path of one that is not.
const Folders = struct {
    tmp: std.testing.TmpDir,
    buf: [4][std.fs.max_path_bytes]u8 = undefined,
    songs: []const u8 = "",
    work: []const u8 = "",
    home: []const u8 = "",
    gone: []const u8 = "",

    fn make(self: *Folders) !void {
        for ([_][]const u8{ "songs", "work", "home", "gone" }) |n| try self.tmp.dir.makeDir(n);
        self.songs = try self.tmp.dir.realpath("songs", &self.buf[0]);
        self.work = try self.tmp.dir.realpath("work", &self.buf[1]);
        self.home = try self.tmp.dir.realpath("home", &self.buf[2]);
        self.gone = try self.tmp.dir.realpath("gone", &self.buf[3]);
        try self.tmp.dir.deleteDir("gone");
    }
};

test "a dialog opens in the folder it remembers" {
    var f = Folders{ .tmp = tst.tmpDir(.{}) };
    defer f.tmp.cleanup();
    try f.make();
    try tst.expectEqualStrings(f.songs, dialogDir(f.songs, f.work, f.home));
    try tst.expectEqualStrings(f.songs, dialogDir(f.songs, "/", null));
    try tst.expectEqualStrings("/", dialogDir("/", f.work, f.home)); // somebody picked a file there
}

test "a remembered folder that is gone counts as none: the working folder" {
    var f = Folders{ .tmp = tst.tmpDir(.{}) };
    defer f.tmp.cleanup();
    try f.make();
    try tst.expectEqualStrings(f.work, dialogDir(f.gone, f.work, f.home));
    try tst.expectEqualStrings(f.work, dialogDir(null, f.work, f.home));
    try f.tmp.dir.writeFile(.{ .sub_path = "gone", .data = "a file has its name now" });
    try tst.expectEqualStrings(f.work, dialogDir(f.gone, f.work, f.home));
}

test "a working folder that is gone counts as none: the home folder" {
    var f = Folders{ .tmp = tst.tmpDir(.{}) };
    defer f.tmp.cleanup();
    try f.make();
    try tst.expectEqualStrings(f.home, dialogDir(f.gone, f.gone, f.home));
    try tst.expectEqualStrings(f.home, dialogDir(null, null, f.home));
    try tst.expectEqualStrings("/", dialogDir(null, f.gone, f.gone));
}

test "started from the Finder the working folder is `/`: the home folder" {
    var f = Folders{ .tmp = tst.tmpDir(.{}) };
    defer f.tmp.cleanup();
    try f.make();
    try tst.expectEqualStrings(f.home, dialogDir(f.gone, "/", f.home));
    try tst.expectEqualStrings(f.home, dialogDir(null, "/", f.home));
    try tst.expectEqualStrings("/", dialogDir(null, "/", null)); // no home: `/` it is
}

test "XXXIII: the recent list is newest first, moves a repeat to the top, and keeps twelve" {
    var cfg = Config{ .gpa = tst.allocator };
    defer cfg.deinit();
    cfg.pushRecent("/a.zon");
    cfg.pushRecent("/b.it");
    cfg.pushRecent("/c.swm");
    try listIs(&cfg, &.{ "/c.swm", "/b.it", "/a.zon" });
    // reopening one MOVES it, never lists it twice
    cfg.pushRecent("/a.zon");
    try listIs(&cfg, &.{ "/a.zon", "/c.swm", "/b.it" });
    cfg.pushRecent(""); // nothing to remember
    try tst.expectEqual(@as(usize, 3), cfg.recent_n);
    // past twelve the OLDEST falls off the end
    var buf: [16]u8 = undefined;
    for (0..N_RECENT) |i| cfg.pushRecent(std.fmt.bufPrint(&buf, "/n{d}.it", .{i}) catch unreachable);
    try tst.expectEqual(@as(usize, N_RECENT), cfg.recent_n);
    try tst.expectEqualStrings("/n11.it", cfg.recentList()[0]);
    try tst.expectEqualStrings("/n0.it", cfg.recentList()[N_RECENT - 1]);
    for (cfg.recentList()) |p| try tst.expect(!std.mem.eql(u8, p, "/a.zon"));
}

test "XXXIII: DEL takes one entry out, and the prune drops what cannot be read" {
    var cfg = Config{ .gpa = tst.allocator };
    defer cfg.deinit();
    cfg.pushRecent("/gone.it");
    cfg.pushRecent("/here.zon");
    cfg.pushRecent("/gone2.swm");
    cfg.dropRecent("/here.zon");
    try listIs(&cfg, &.{ "/gone2.swm", "/gone.it" });
    cfg.dropRecent("/not-listed.it"); // a no-op, not an error
    try tst.expectEqual(@as(usize, 2), cfg.recent_n);

    cfg.pushRecent("/here.zon");
    const R = struct {
        fn readable(p: []const u8) bool {
            return std.mem.indexOf(u8, p, "gone") == null;
        }
    };
    try tst.expectEqual(@as(usize, 2), cfg.pruneRecent(&R.readable));
    try listIs(&cfg, &.{"/here.zon"});
}

test "XXXIII: a fixture list is this run's own - pushed to in memory, never saved" {
    var cfg = Config{ .gpa = tst.allocator };
    defer cfg.deinit();
    cfg.fixRecent(&.{ "/x.zon", "/y.it" });
    try tst.expect(cfg.recent_fixed);
    // noteRecent/forgetRecent take the fixture road: no reload, no save
    // (a save here would write the test runner's own $HOME config)
    cfg.noteRecent("/y.it");
    try listIs(&cfg, &.{ "/y.it", "/x.zon" });
    cfg.forgetRecent("/x.zon");
    try listIs(&cfg, &.{"/y.it"});
}

test "XXXIII: the list survives the config's own text, slot for slot" {
    const gpa = tst.allocator;
    var cfg = Config{ .gpa = gpa };
    defer cfg.deinit();
    cfg.pushRecent("/one.it");
    cfg.pushRecent("/two.zon");
    var disk: Disk = .{};
    inline for (0..N_RECENT) |i| {
        @field(disk.recent, recentField(i)) = if (i < cfg.recent_n) cfg.recent[i] else "";
    }
    var aw = std.Io.Writer.Allocating.init(gpa);
    defer aw.deinit();
    try std.zon.stringify.serialize(disk, .{}, &aw.writer);
    const src = try gpa.dupeZ(u8, aw.writer.buffered());
    defer gpa.free(src);
    const raw = try std.zon.parse.fromSlice(Disk, gpa, src, null, .{ .ignore_unknown_fields = true });
    defer std.zon.parse.free(gpa, raw);
    var back = Config{ .gpa = gpa };
    defer back.deinit();
    back.takeRecent(raw);
    try listIs(&back, &.{ "/two.zon", "/one.it" });
}

test "POPUP is on in a config that does not know it, and stays as it was switched" {
    const gpa = tst.allocator;
    const old = try std.zon.parse.fromSlice(Disk, gpa, ".{ .scheme = \"IMPULSE\", .rail_folded = true }", null, .{ .ignore_unknown_fields = true });
    defer std.zon.parse.free(gpa, old);
    try tst.expect(old.big_name);
    try tst.expectEqualStrings("", old.pulse); // ... and PULSE is off in it
    for ([_]bool{ false, true }) |on| {
        var aw = std.Io.Writer.Allocating.init(gpa);
        defer aw.deinit();
        try std.zon.stringify.serialize(Disk{ .big_name = on }, .{}, &aw.writer);
        const src = try gpa.dupeZ(u8, aw.writer.buffered());
        defer gpa.free(src);
        const back = try std.zon.parse.fromSlice(Disk, gpa, src, null, .{ .ignore_unknown_fields = true });
        defer std.zon.parse.free(gpa, back);
        try tst.expectEqual(on, back.big_name);
    }
}
