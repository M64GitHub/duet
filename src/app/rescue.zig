//! THE RESCUE COPY (XXXIV.2g). While something is unsaved, a DUET keeps a copy
//! of its song in a folder of its own, never beside the song. A DUET that dies
//! leaves it there, and the next start offers it (ui/rescueask.zig).
//!
//!   ~/.local/share/duet/rescue/<id>/
//!       lock          held open while its DUET lives
//!       7/song.zon    the copy: an ordinary project, with song.it / song.swm
//!       origin.zon    written last: which number is the whole one, and what a
//!                     project does not say about the song it came from
//!
//! DEAD OR ALIVE? The system lets go of a lock when its process ends, however
//! it ends. So whoever gets the lock has found a dead DUET's folder, and of two
//! that try at once only one gets it. The folder of an opened copy goes over to
//! the new session with its lock: it is never without an owner.
//!
//! ONE WHOLE COPY, ALWAYS: number 8 is complete on disk before origin.zon names
//! it, and only then does number 7 go.
//!
//! TWO THREADS. The UI thread builds a copy's bytes and hands them over (`Own`);
//! a side thread does all that touches the disk. It knows only the newest
//! wish: a copy that is handed over while an older one is being written waits
//! alone, and nobody waits for it.

const std = @import("std");
const duet = @import("duet");
const seenm = @import("seen.zig");
const savefile = @import("savefile.zig");

/// What `origin.zon` looks like. A DUET leaves a newer one's folder alone.
const FORMAT = 1;

pub const Origin = struct {
    format: u32 = FORMAT,
    gen: u32 = 0,
    /// when the copy was made, unix seconds
    time: i64 = 0,
    // the session's own paths, absolute: the next start may be anywhere
    proj_path: ?[]const u8 = null,
    module_path: ?[]const u8 = null,
    swm_path: ?[]const u8 = null,
    // ... what is in the files there, as that DUET last saw them
    seen: seenm.Seen = .{},
    // ... and what the document knew about itself
    zon: bool = false,
    name: []const u8 = "",
    it_ref: ?[]const u8 = null,
    swm_ref: ?[]const u8 = null,
    guest: ?Guest = null,
    quality_was: duet.sid.rig.Quality,

    pub fn path(self: *const Origin) ?[]const u8 {
        return self.proj_path orelse self.module_path orelse self.swm_path;
    }
};

/// Which half a + CO-PLAY brought in.
pub const Guest = enum { it, swm };

/// The song's bytes; "" = it has no such half.
pub const Files = struct {
    zon: []const u8,
    it: []const u8 = "",
    swm: []const u8 = "",

    pub const ZON = "song.zon";
    pub const IT = "song.it";
    pub const SWM = "song.swm";
};

/// One copy on its way to the disk. All of it lives in `arena`.
pub const Copy = struct {
    arena: std.heap.ArenaAllocator,
    files: Files,
    origin: Origin,

    fn len(self: *const Copy) usize {
        return self.files.zon.len + self.files.it.len + self.files.swm.len;
    }

    /// The same song under the same names has the same sum.
    fn sum(self: *Copy) !u64 {
        var h = std.hash.Wyhash.init(0);
        for ([_][]const u8{ self.files.zon, self.files.it, self.files.swm }) |b| {
            h.update(std.mem.asBytes(&@as(u64, b.len)));
            h.update(b);
        }
        h.update(try self.originText(0, 0));
        return h.final();
    }

    fn originText(self: *Copy, gen: u32, time: i64) ![]const u8 {
        var o = self.origin;
        o.gen = gen;
        o.time = time;
        var out: std.Io.Writer.Allocating = .init(self.arena.allocator());
        try std.zon.stringify.serialize(o, .{}, &out.writer);
        return out.written();
    }
};

// ---------------------------------------------------------- one folder

const LOCK = "lock";
const ORIGIN = "origin.zon";
const ID_LEN = 16;

/// A folder without a whole copy is swept when it is older than this. A younger
/// one may be another DUET's, being made.
const STALE_NS = 60 * std.time.ns_per_s;

/// One folder whose lock is ours.
const Folder = struct {
    id: [ID_LEN]u8,
    lock: std.fs.File,
    /// the number of the whole copy in it; 0 = none yet
    gen: u32 = 0,
    /// ... and its bytes, where we wrote them
    sum: ?u64 = null,

    fn make(base: std.fs.Dir) !Folder {
        var id: [ID_LEN]u8 = undefined;
        _ = std.fmt.bufPrint(&id, "{x:0>16}", .{@as(u64, @truncate(@as(u128, @bitCast(std.time.nanoTimestamp()))))}) catch unreachable;
        try base.makeDir(&id);
        errdefer base.deleteTree(&id) catch {};
        var d = try base.openDir(&id, .{});
        defer d.close();
        return .{ .id = id, .lock = try d.createFile(LOCK, .{ .lock = .exclusive, .lock_nonblocking = true }) };
    }

    /// `copy` is the whole one now, and the one before it is gone. After an
    /// error the one before it still stands.
    fn put(self: *Folder, base: std.fs.Dir, copy: *Copy, sum: u64) !void {
        var d = try base.openDir(&self.id, .{});
        defer d.close();
        var nb: [12]u8 = undefined;
        const name = genName(&nb, self.gen + 1);
        try d.deleteTree(name); // begun by a DUET that died over it
        errdefer d.deleteTree(name) catch {};
        {
            try d.makeDir(name);
            var g = try d.openDir(name, .{});
            defer g.close();
            const f = &copy.files;
            for ([_][]const u8{ f.zon, f.it, f.swm }, [_][]const u8{ Files.ZON, Files.IT, Files.SWM }) |bytes, file|
                if (bytes.len > 0) try whole(g, file, bytes);
        }
        const text = try copy.originText(self.gen + 1, std.time.timestamp());
        try whole(d, ORIGIN ++ ".tmp", text);
        try d.rename(ORIGIN ++ ".tmp", ORIGIN);
        var ob: [12]u8 = undefined;
        d.deleteTree(genName(&ob, self.gen)) catch {};
        self.gen += 1;
        self.sum = sum;
    }

    /// Without origin.zon it is no copy any more, whatever happens to the rest.
    fn remove(self: *Folder, base: std.fs.Dir) void {
        if (base.openDir(&self.id, .{})) |dir| {
            var d = dir;
            d.deleteFile(ORIGIN) catch {};
            d.close();
        } else |_| {}
        self.lock.close(); // first: Windows keeps a file that is open
        base.deleteTree(&self.id) catch {};
    }
};

fn genName(buf: *[12]u8, gen: u32) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{gen}) catch unreachable;
}

fn whole(d: std.fs.Dir, name: []const u8, bytes: []const u8) !void {
    const f = try d.createFile(name, .{});
    defer f.close();
    try f.writeAll(bytes);
    try savefile.onDisk(f);
}

// ----------------------------------------------- what dead DUETs left

/// A dead DUET's copy. Its lock is ours, so nobody else is offered it.
pub const Found = struct {
    arena: std.heap.ArenaAllocator,
    folder: Folder,
    origin: Origin,

    /// It stays where it is, for the next start.
    pub fn letGo(self: *Found) void {
        self.folder.lock.close();
        self.arena.deinit();
    }

    pub fn throwAway(self: *Found, base: []const u8) void {
        if (std.fs.cwd().openDir(base, .{})) |dir| {
            var d = dir;
            self.folder.remove(d);
            d.close();
            self.arena.deinit();
        } else |_| self.letGo();
    }

    /// The project to open.
    pub fn zonPath(self: *const Found, buf: []u8, base: []const u8) ?[]const u8 {
        return std.fmt.bufPrint(buf, "{s}/{s}/{d}/" ++ Files.ZON, .{ base, self.folder.id, self.origin.gen }) catch null;
    }
};

/// Every dead DUET's copy, newest first; with `only`, the copies of the song in
/// that file. The caller lets go of each and frees the list.
pub fn find(gpa: std.mem.Allocator, base: []const u8, only: ?[]const u8) []Found {
    var dir = std.fs.cwd().openDir(base, .{ .iterate = true }) catch return &.{};
    defer dir.close();
    // the names first: a sweep must not change what is being listed
    var ids: std.ArrayList([ID_LEN]u8) = .empty;
    defer ids.deinit(gpa);
    var it = dir.iterate();
    while (it.next() catch null) |e| {
        if (e.kind == .directory and e.name.len == ID_LEN) ids.append(gpa, e.name[0..ID_LEN].*) catch break;
    }
    var out: std.ArrayList(Found) = .empty;
    for (ids.items) |id| {
        out.ensureUnusedCapacity(gpa, 1) catch break;
        var f = look(gpa, dir, id) orelse continue;
        const mine = if (only) |p| if (f.origin.path()) |o| seenm.same(p, o) else false else true;
        if (mine) out.appendAssumeCapacity(f) else f.letGo();
    }
    std.mem.sort(Found, out.items, {}, struct {
        fn newer(_: void, a: Found, b: Found) bool {
            return a.origin.time > b.origin.time;
        }
    }.newer);
    return out.toOwnedSlice(gpa) catch {
        for (out.items) |*f| f.letGo();
        out.deinit(gpa);
        return &.{};
    };
}

/// null = its DUET lives, there is no whole copy in it, or this DUET cannot read
/// what is.
fn look(gpa: std.mem.Allocator, base: std.fs.Dir, id: [ID_LEN]u8) ?Found {
    var d = base.openDir(&id, .{}) catch return null;
    defer d.close();
    const old = stale(d.stat() catch return null);
    var folder = Folder{ .id = id, .lock = grab(d, old) orelse return null };
    var arena = std.heap.ArenaAllocator.init(gpa);
    const origin = read(arena.allocator(), d) catch |err| {
        arena.deinit();
        // no origin.zon: its DUET died before the first copy was whole. One that
        // is there and says nothing to us is somebody's work: it stays
        if (err == error.FileNotFound and old) folder.remove(base) else folder.lock.close();
        return null;
    };
    folder.gen = origin.gen;
    return .{ .arena = arena, .folder = folder, .origin = origin };
}

/// A folder's lock; null = its DUET lives. (Not `File.tryLock`: Zig 0.15.2's
/// does not compile for Windows.)
fn grab(d: std.fs.Dir, old: bool) ?std.fs.File {
    return d.openFile(LOCK, .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true }) catch |err| {
        if (err != error.FileNotFound) return null;
        // a young one is being made this moment, or its DUET died right there
        if (!old) return null;
        return d.createFile(LOCK, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch null;
    };
}

fn stale(s: std.fs.File.Stat) bool {
    return std.time.nanoTimestamp() - s.mtime > STALE_NS;
}

fn read(mem: std.mem.Allocator, d: std.fs.Dir) !Origin {
    const text = try d.readFileAllocOptions(mem, ORIGIN, 1 << 16, null, .@"1", 0);
    const o = try std.zon.parse.fromSlice(Origin, mem, text, null, .{ .ignore_unknown_fields = true });
    return if (o.format > FORMAT) error.Newer else o;
}

// ------------------------------------------------------ this DUET's own

/// How long after a copy of `bytes` the next one may be made: 5 seconds, and
/// for a song over about 1 MB more, up to a minute at 14 MB.
fn waitSecs(bytes: usize) u64 {
    return std.math.clamp(bytes / 250_000, 5, 60);
}

/// This DUET's own copy. It lives where it is made: the side thread has its
/// address.
pub const Own = struct {
    /// The folder of all folders. null = a scripted run, which leaves nothing
    /// and is offered nothing; "" = there is no home folder to put it in.
    base: ?[]const u8 = null,

    // the UI thread's
    last: ?std.time.Instant = null,
    wait_ns: u64 = 0,
    /// something was handed over, and not taken back since
    held: bool = false,
    said: bool = false,
    thread: ?std.Thread = null,

    // between the two
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    want: Want = .nothing,
    adopted: ?Folder = null,
    stop: bool = false,
    /// 0 = the last thing went well, else the error
    failed: std.atomic.Value(u16) = .init(0),

    // the side thread's
    folder: ?Folder = null,

    const Want = union(enum) { nothing, drop, copy: Copy };

    /// Is it time to look at the song again?
    pub fn due(self: *const Own) bool {
        if (self.base == null) return false;
        const last = self.last orelse return true;
        const now = std.time.Instant.now() catch return true;
        return now.since(last) >= self.wait_ns;
    }

    /// ... now, whenever the last copy was made.
    pub fn soon(self: *Own) void {
        self.last = null;
    }

    fn wait(self: *Own, bytes: usize) void {
        self.last = std.time.Instant.now() catch null;
        self.wait_ns = waitSecs(bytes) * std.time.ns_per_s;
    }

    /// The song as it is now. Takes `copy` over.
    pub fn hand(self: *Own, copy: Copy) void {
        self.wait(copy.len());
        self.held = true;
        self.post(.{ .copy = copy });
    }

    /// The copy could not even be built.
    pub fn fail(self: *Own, err: anyerror) void {
        self.wait(0);
        self.failed.store(@intFromError(err), .release);
    }

    /// Nothing is unsaved any more: a save, an undo back to it, DON'T SAVE.
    pub fn forget(self: *Own) void {
        self.last = null;
        if (!self.held) return;
        self.held = false;
        self.post(.drop);
    }

    /// Go on in the folder of the copy that was opened, with its lock. A copy of
    /// what was here before goes.
    pub fn takeOver(self: *Own, f: *Found) void {
        const old = self.swap(.nothing, f.folder);
        discard(old);
        self.last = null;
        self.held = true;
        f.arena.deinit();
    }

    /// What there is to say about a copy that failed, once: then not before one
    /// has gone well again.
    pub fn trouble(self: *Own) ?anyerror {
        const code = self.failed.load(.acquire);
        if (code == 0) {
            self.said = false;
            return null;
        }
        if (self.said) return null;
        self.said = true;
        return @errorFromInt(code);
    }

    /// The session ends. `keep` = nobody said what becomes of the unsaved work.
    pub fn end(self: *Own, keep: bool) void {
        if (!keep) self.forget();
        if (self.thread) |side| {
            self.mutex.lock();
            self.stop = true;
            self.mutex.unlock();
            self.cond.signal();
            side.join();
            self.thread = null;
        }
        if (self.folder) |*f| f.lock.close();
        self.folder = null;
    }

    fn post(self: *Own, want: Want) void {
        discard(self.swap(want, null));
    }

    fn discard(old: Want) void {
        switch (old) {
            .copy => |c| c.arena.deinit(),
            else => {},
        }
    }

    /// The newest wish takes the place of one nobody has begun.
    fn swap(self: *Own, want: Want, folder: ?Folder) Want {
        self.mutex.lock();
        const old = self.want;
        self.want = want;
        if (folder) |f| self.adopted = f;
        self.mutex.unlock();
        if (self.thread == null) self.thread = std.Thread.spawn(.{}, run, .{self}) catch null;
        if (self.thread == null) self.work() else self.cond.signal();
        return old;
    }

    fn run(self: *Own) void {
        while (true) {
            self.mutex.lock();
            while (self.want == .nothing and self.adopted == null and !self.stop) self.cond.wait(&self.mutex);
            const over = self.want == .nothing and self.adopted == null;
            self.mutex.unlock();
            if (over) return;
            self.work();
        }
    }

    /// All that touches the disk, in the order it was wished for.
    fn work(self: *Own) void {
        self.mutex.lock();
        const adopted = self.adopted;
        self.adopted = null;
        var want = self.want;
        self.want = .nothing;
        self.mutex.unlock();
        defer discard(want);
        const err: anyerror!void = blk: {
            if (adopted) |f| {
                self.drop();
                self.folder = f;
            }
            switch (want) {
                .nothing => {},
                .drop => self.drop(),
                .copy => |*c| break :blk self.write(c),
            }
        };
        self.failed.store(if (err) |_| 0 else |e| @intFromError(e), .release);
    }

    fn drop(self: *Own) void {
        var f = self.folder orelse return;
        self.folder = null;
        var base = std.fs.cwd().openDir(self.base orelse "", .{}) catch return f.lock.close();
        defer base.close();
        f.remove(base);
    }

    fn write(self: *Own, copy: *Copy) !void {
        const path = self.base orelse return;
        if (path.len == 0) return error.NoHomeFolder;
        const sum = try copy.sum();
        try std.fs.cwd().makePath(path);
        var base = try std.fs.cwd().openDir(path, .{});
        defer base.close();
        if (self.folder) |*f| {
            if (f.sum == sum) return;
            if (f.put(base, copy, sum)) |_| return else |err| if (err != error.FileNotFound) return err;
            // somebody has cleaned up here: a new folder
            f.lock.close();
            self.folder = null;
        }
        var f = try Folder.make(base);
        errdefer f.remove(base);
        try f.put(base, copy, sum);
        self.folder = f;
    }
};

// ---------------------------------------------------------------- tests

const t = std.testing;

/// A folder for the folders, and DUETs that work in it.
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

    fn own(self: *Box) Own {
        return .{ .base = self.root };
    }

    fn count(self: *Box) !usize {
        var n: usize = 0;
        var it = self.tmp.dir.iterate();
        while (try it.next()) |_| n += 1;
        return n;
    }

    fn found(self: *Box, only: ?[]const u8) []Found {
        return find(t.allocator, self.root, only);
    }

    /// A folder as a DUET might have left it, `secs` ago.
    fn left(self: *Box, id: *const [ID_LEN]u8, lock: bool, origin: ?[]const u8, secs: i128) !void {
        try self.tmp.dir.makeDir(id);
        var d = try self.tmp.dir.openDir(id, .{ .iterate = true });
        defer d.close();
        if (origin) |o| try d.writeFile(.{ .sub_path = ORIGIN, .data = o });
        const then = std.time.nanoTimestamp() - secs * std.time.ns_per_s;
        if (lock) {
            const f = try d.createFile(LOCK, .{});
            defer f.close();
            try f.updateTimes(then, then);
        }
        const f = std.fs.File{ .handle = d.fd };
        try f.updateTimes(then, then);
    }
};

fn letAllGo(all: []Found) void {
    for (all) |*f| f.letGo();
    t.allocator.free(all);
}

fn song(bytes: []const u8, path: ?[]const u8) !Copy {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    const mem = arena.allocator();
    const files = Files{ .zon = try mem.dupe(u8, bytes), .it = try mem.dupe(u8, "IMPM") };
    const p = if (path) |x| try mem.dupe(u8, x) else null;
    return .{ .arena = arena, .files = files, .origin = .{ .module_path = p, .quality_was = .fast } };
}

/// Until the side thread has done what it was told.
fn settle(own: *Own) void {
    while (true) {
        own.mutex.lock();
        const idle = own.want == .nothing and own.adopted == null;
        own.mutex.unlock();
        if (idle) break;
        std.Thread.sleep(std.time.ns_per_ms);
    }
    // it has begun: stop it behind that, and it can start again
    own.mutex.lock();
    own.stop = true;
    own.mutex.unlock();
    own.cond.signal();
    if (own.thread) |x| x.join();
    own.thread = null;
    own.stop = false;
}

fn holds(f: *const Found, box: *Box, bytes: []const u8) !void {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const got = try std.fs.cwd().readFileAlloc(box.arena.allocator(), f.zonPath(&pb, box.root).?, 1 << 20);
    try t.expectEqualStrings(bytes, got);
}

test "XXXIV.2g: a living DUET's copy is nobody's, a dead one's is offered, and goes over with its lock" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var a = b.own();
    a.hand(try song("one", "/songs/a.it"));
    settle(&a);
    try t.expectEqual(1, try b.count());
    try t.expectEqual(0, b.found(null).len); // it lives

    a.hand(try song("two", "/songs/a.it"));
    a.end(true); // dead
    const all = b.found(null);
    try t.expectEqual(1, all.len);
    try holds(&all[0], &b, "two");
    try t.expectEqualStrings("/songs/a.it", all[0].origin.path().?);
    try t.expectEqual(0, b.found(null).len); // a second start at the same moment

    // the new session goes on in it: locked all the way, and one folder
    var c = b.own();
    c.takeOver(&all[0]);
    t.allocator.free(all);
    settle(&c);
    try t.expectEqual(0, b.found(null).len);
    c.hand(try song("three", "/songs/a.it"));
    settle(&c);
    try t.expectEqual(0, b.found(null).len);
    try t.expectEqual(1, try b.count());
    c.end(true);
    const again = b.found(null);
    try holds(&again[0], &b, "three");
    try t.expectEqual(3, again[0].origin.gen);
    letAllGo(again);

    // a save: nothing is left, and there was no error on the way
    const last = b.found(null);
    var d = b.own();
    d.takeOver(&last[0]);
    t.allocator.free(last);
    d.forget();
    settle(&d);
    try t.expectEqual(null, d.trouble());
    d.end(false);
    try t.expectEqual(0, try b.count());
}

test "XXXIV.2g: the copy of what was here before goes when another one is opened" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var dead = b.own();
    dead.hand(try song("old work", null));
    dead.end(true);
    const all = b.found(null);
    defer t.allocator.free(all);

    var a = b.own();
    a.hand(try song("a sample from the command line", null));
    settle(&a);
    try t.expectEqual(2, try b.count());
    a.takeOver(&all[0]);
    a.end(true);
    try t.expectEqual(1, try b.count());
    const left = b.found(null);
    try holds(&left[0], &b, "old work");
    letAllGo(left);
}

test "XXXIV.2g: the same bytes are not written again, the newest wish is the one that counts" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var a = b.own();
    for (0..3) |_| {
        a.hand(try song("one", "/songs/a.it"));
        settle(&a);
    }
    try t.expectEqual(1, a.folder.?.gen);
    a.hand(try song("one", "/songs/b.it")); // the same song, another file's
    settle(&a);
    try t.expectEqual(2, a.folder.?.gen);
    // a burst: whatever was skipped, the last one is there
    for (0..50) |i| {
        var nb: [8]u8 = undefined;
        a.hand(try song(try std.fmt.bufPrint(&nb, "{d}", .{i}), null));
        if (i % 7 == 3) a.forget();
    }
    a.end(true);
    const all = b.found(null);
    defer letAllGo(all);
    try t.expectEqual(1, all.len);
    try holds(&all[0], &b, "49");
    // one copy, not a trail of them
    var d = try b.tmp.dir.openDir(&all[0].folder.id, .{ .iterate = true });
    defer d.close();
    var n: usize = 0;
    var it = d.iterate();
    while (try it.next()) |_| n += 1;
    try t.expectEqual(3, n); // lock, origin.zon, the copy
}

test "XXXIV.2g: a death over a copy half written leaves the one before it" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var a = b.own();
    a.hand(try song("whole", null));
    a.end(true);
    {
        const all = b.found(null);
        defer letAllGo(all);
        var d = try b.tmp.dir.openDir(&all[0].folder.id, .{});
        defer d.close();
        try d.makeDir("2");
        try d.writeFile(.{ .sub_path = "2/song.zon", .data = "hal" });
        try d.writeFile(.{ .sub_path = "2/song.swm", .data = "not of this song" });
        try d.writeFile(.{ .sub_path = "origin.zon.tmp", .data = ".{ .gen" });
    }
    const all = b.found(null);
    defer t.allocator.free(all);
    try holds(&all[0], &b, "whole");
    // ... and the next copy is a clean number 2
    var c = b.own();
    c.takeOver(&all[0]);
    c.hand(try song("next", null));
    c.end(true);
    const next = b.found(null);
    defer letAllGo(next);
    try holds(&next[0], &b, "next");
    var d = try b.tmp.dir.openDir(&next[0].folder.id, .{});
    defer d.close();
    try t.expectError(error.FileNotFound, d.access("2/song.swm", .{}));
    try t.expectError(error.FileNotFound, d.access("1", .{}));
}

test "XXXIV.2g: a folder without a whole copy is swept, never a young one; what we cannot read stays" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    try b.left("0000000000000001", true, null, 3600); // died before its first copy
    try b.left("0000000000000002", false, null, 3600); // ... before its lock
    try b.left("0000000000000003", true, null, 0); // being made
    try b.left("0000000000000004", false, null, 0);
    try b.left("0000000000000005", true, ".{ .gen = 1, .time", 3600); // damaged
    try b.left("0000000000000006", true, "", 3600);
    try b.left("0000000000000007", true, ".{ .format = 2, .gen = 1, .quality_was = .fast }", 3600);
    try b.left("0000000000000008", true, ".{ .gen = 1, .quality_was = .better_than_ever }", 3600);
    try b.left("not one of ours!", true, "", 3600);
    try b.tmp.dir.writeFile(.{ .sub_path = "0000000000000009", .data = "a file" });
    try t.expectEqual(0, b.found(null).len);
    for ("123456789", "001111111") |n, stays| {
        var id = "0000000000000000".*;
        id[ID_LEN - 1] = n;
        const there = if (b.tmp.dir.access(&id, .{})) |_| true else |_| false;
        try t.expectEqual(stays == '1', there);
    }
    // a field this DUET does not know is no reason to say no
    try b.left("000000000000000a", true, ".{ .gen = 4, .mood = \"good\", .quality_was = .fast }", 3600);
    const all = b.found(null);
    defer letAllGo(all);
    try t.expectEqual(1, all.len);
    try t.expectEqual(4, all[0].origin.gen);
}

test "XXXIV.2g: newest first, and a start with a song is offered only that one's" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    const mem = b.arena.allocator();
    var songs = std.testing.tmpDir(.{});
    defer songs.cleanup();
    try songs.dir.writeFile(.{ .sub_path = "a.it", .data = "x" });
    const root = try songs.dir.realpathAlloc(mem, ".");
    const a = try std.fs.path.join(mem, &.{ root, "a.it" });
    // more than a screen has rows
    for (0..30) |i| {
        const id = try std.fmt.allocPrint(mem, "{x:0>16}", .{i + 1});
        try b.left(id[0..ID_LEN], true, try std.fmt.allocPrint(
            mem,
            ".{{ .gen = 1, .time = {d}, .module_path = \"{s}\", .quality_was = .fast }}",
            .{ (i * 7) % 30, if (i % 10 == 3) a else "/gone/b.it" },
        ), 0);
    }
    const all = b.found(null);
    try t.expectEqual(30, all.len);
    for (all, 0..) |f, i| try t.expectEqual(@as(i64, @intCast(29 - i)), f.origin.time);
    letAllGo(all);
    const other = try std.fmt.allocPrint(mem, "{s}/./a.it", .{root});
    const its = b.found(other);
    defer letAllGo(its);
    try t.expectEqual(3, its.len);
    try t.expectEqual(0, b.found("/gone/c.it").len);
}

test "XXXIV.2g: an origin comes back as it was written, whatever the names are" {
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var c = try song("x", "/m\u{fc}ller \"9\"\\\n\xff\xfe.it");
    c.origin.proj_path = "/p.zon";
    c.origin.swm_path = "";
    c.origin.zon = true;
    c.origin.name = "it's { .a = 1 }";
    c.origin.it_ref = "../x.it";
    c.origin.guest = .it;
    c.origin.quality_was = .resample;
    c.origin.seen = .{ .it = .{ .len = 1, .hash = std.math.maxInt(u64) }, .chip = .{ .len = 0, .hash = 0 } };
    var want = c.origin;
    want.gen = 1;
    want.module_path = "/m\u{fc}ller \"9\"\\\n\xff\xfe.it";
    var a = b.own();
    a.hand(c);
    a.end(true);
    const all = b.found(null);
    defer letAllGo(all);
    want.time = all[0].origin.time;
    try t.expectEqualDeep(want, all[0].origin);
    try t.expect(@abs(std.time.timestamp() - want.time) < 60);
}

test "XXXIV.2g: how long until the next copy, by size" {
    try t.expectEqual(5, waitSecs(0));
    try t.expectEqual(5, waitSecs(5_000));
    try t.expectEqual(5, waitSecs(1_250_000));
    try t.expectEqual(18, waitSecs(4_600_000));
    try t.expectEqual(59, waitSecs(14_900_000));
    try t.expectEqual(60, waitSecs(200 << 20));

    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var a = b.own();
    try t.expect(a.due()); // the first change
    a.hand(try song("x", null));
    try t.expect(!a.due());
    a.soon();
    try t.expect(a.due());
    a.hand(try song("y", null));
    a.forget(); // a save: the next change is a first one again
    try t.expect(a.due());
    a.fail(error.OutOfMemory);
    try t.expect(!a.due());
    a.end(false);
    var off = Own{};
    try t.expect(!off.due());
    off.forget();
    off.end(false);
}

test "XXXIV.2g: a copy that cannot be written is said once, and tried again" {
    if (!std.fs.has_executable_bit) return error.SkipZigTest;
    var b: Box = undefined;
    try b.init();
    defer b.deinit();
    var a = b.own();
    a.hand(try song("one", null));
    settle(&a);
    try t.expectEqual(null, a.trouble());

    const id = a.folder.?.id;
    var d = try b.tmp.dir.openDir(&id, .{ .iterate = true });
    defer d.close();
    try d.chmod(0o555); // root is asked nothing: then there is nothing to see
    a.hand(try song("two", null));
    settle(&a);
    const err = a.trouble();
    if (err == null) return error.SkipZigTest;
    try t.expectEqual(error.AccessDenied, err.?);
    try t.expectEqual(null, a.trouble());
    a.hand(try song("two", null));
    settle(&a);
    try t.expectEqual(null, a.trouble()); // the same trouble

    try d.chmod(0o755);
    a.hand(try song("two", null)); // the same bytes: not on disk yet
    settle(&a);
    try t.expectEqual(null, a.trouble());
    try t.expectEqual(2, a.folder.?.gen);

    // the folder is cleaned away under us: a new one
    try b.tmp.dir.deleteTree(&id);
    a.hand(try song("three", null));
    a.end(true);
    try t.expectEqual(null, a.trouble());
    const all = b.found(null);
    defer letAllGo(all);
    try holds(&all[0], &b, "three");

    var nowhere = Own{ .base = "" };
    nowhere.hand(try song("x", null));
    nowhere.end(true);
    try t.expectEqual(error.NoHomeFolder, nowhere.trouble().?);
}
