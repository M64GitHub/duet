//! SID-Maker, Hermit's own, without a screen: a SID-Wizard module goes in, a .sid comes out.
//!
//! SID-Maker is a C64 program and comes with SID-Wizard. It runs here as it is, on zig64's 6510
//! (`Machine`). What stands around that processor is this file: the memory's three windows, the
//! raster line, a disk with one file on it, a keyboard, and somebody who reads the screen and
//! presses RETURN. Nothing in here knows how a module becomes a .sid, but for one repair (`mend`).
//!
//! What SID-Maker cannot be asked for is done to the finished file, in finish.zig: a SID of
//! another kind for each chip, a tempo that is not a C64's fifty calls a second, a header that every
//! player reads.
//!
//! No file is opened, bytes in and bytes out.

const std = @import("std");
const C64 = @import("zig64");
const duet = @import("duet");
const finish = @import("finish.zig");

pub const Model = duet.sid.rig.Model;
pub const timer = finish.timer;
pub const calls = finish.calls;

pub const Options = struct {
    /// The model of each SID, in the module's order.
    chips: [4]Model = @splat(.mos8580),
    /// The tempo as an .it counts it, 125 for fifty ticks a second.
    bpm: u8 = 125,
    /// The .sid's line "released", 31 characters at most.
    released: []const u8 = "",
};

pub const Error = error{
    OutOfMemory,
    /// Not a SID-Wizard module, or a broken one.
    NotAModule,
    /// More than SID-Maker has room for.
    TooBig,
    /// The tempo is slower than a C64's timer can count.
    TooSlow,
    /// SID-Maker did not come to an end.
    NoAnswer,
};

/// The .sid of a module (.swm, .sws, .swt, .swq), the caller's to free. The player in it is
/// SID-Wizard's normal one, the one DUET plays every module with, and it stands at $1000.
pub fn make(gpa: std.mem.Allocator, module: []const u8, opts: Options) Error![]u8 {
    const sid = try run(gpa, module, opts.chips[0], opts.released);
    defer gpa.free(sid);
    return finish.all(gpa, sid, &opts.chips, opts.bpm);
}

/// The four SID-Makers, for 1 to 4 SIDs: the memory as it is when they start, from $0801 on.
const programs = [4][]const u8{
    @embedFile("sid-maker-1"),
    @embedFile("sid-maker-2"),
    @embedFile("sid-maker-3"),
    @embedFile("sid-maker-4"),
};

/// What SID-Maker itself writes, to the byte.
pub fn run(gpa: std.mem.Allocator, module: []const u8, model: Model, released: []const u8) Error![]u8 {
    const sids = try check(gpa, module);
    const m = try gpa.create(Machine);
    defer gpa.destroy(m);
    m.start(gpa, programs[sids - 1], module, sids, model, released);
    defer m.out.deinit(gpa);
    try m.go(200 * TICK);
    while (!m.done) {
        const now = m.screen();
        const key = m.answer(&now) orelse return error.NoAnswer;
        m.key = key;
        try m.go(8 * TICK);
        m.key = .none;
        try m.go(8 * TICK);
        // It computes between two questions. A RETURN pressed then would answer the next one.
        if (key == .enter) for (0..100) |_| {
            if (m.done or !std.mem.eql(u8, &now, &m.screen())) break;
            try m.go(2 * TICK);
        };
    }
    if (!m.fenced()) return error.TooBig;
    const sid = m.out.items;
    if (sid.len < 0x7E or !std.mem.eql(u8, sid[0..4], "PSID")) return error.NoAnswer;
    return gpa.dupe(u8, sid);
}

/// How many SIDs the module is for. SID-Maker believes what a module says about itself and makes
/// a .sid out of a broken one, too, so DUET's own loader looks first; and it counts a few things
/// in one byte that DUET does not.
fn check(gpa: std.mem.Allocator, module: []const u8) Error!u8 {
    const m = duet.sid.swmod.load(gpa, module) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.NotAModule;
    defer m.deinit();
    const sids: u8 = @intCast(m.layout.chips);
    if (m.header.fspeed > 8) return error.NotAModule;
    if (m.tempo_table.len > duet.sid.swmod.tempoBudget(sids)) return error.TooBig;
    // the subtunes' pointers share one page
    if (m.sequences.len / m.layout.tracks() > ([4]usize{ 32, 16, 8, 8 })[sids - 1]) return error.TooBig;
    return sids;
}

fn has(s: []const u8, what: []const u8) bool {
    return std.mem.indexOf(u8, s, what) != null;
}

const Key = enum { none, enter, right };

/// Half a frame, in cycles.
const TICK = 9828;
/// The biggest module takes 11 million cycles. One that takes this many never comes to an end.
const PATIENCE = 40_000_000;

const KERNAL = 0xE000;
const IO = 0xD000;

/// The C64 around the processor. zig64's memory is one flat 64 KB, so what a window hides is
/// kept here and changes places with it when the program writes to $01.
const Machine = struct {
    gpa: std.mem.Allocator,
    c64: C64,
    vic_mem: C64.Ram64k, // zig64's VIC counts in here, away from the RAM under the I/O
    hidden_io: [0x1000]u8,
    hidden_top: [0x2000]u8,
    port: u8,
    io_in: bool,
    kernal_in: bool,

    /// Where the room for the player and the tune ends, and more of SID-Maker begins.
    code: u16,
    key: Key,
    rights: u8,

    list: [64]u8,
    list_len: usize,
    module: []const u8,
    out: std.ArrayListUnmanaged(u8),
    name: u16,
    name_len: u8,
    at: usize,
    open: enum { nothing, list, module, sid },
    status: u8,
    done: bool,

    fn start(m: *Machine, gpa: std.mem.Allocator, program: []const u8, module: []const u8, sids: u8, model: Model, released: []const u8) void {
        m.gpa = gpa;
        const c = &m.c64;
        c.cpu = C64.Cpu.init(&c.mem, &c.sid, &c.vic, 0x0810);
        c.vic = C64.Vic.init(&c.cpu, &m.vic_mem, .pal);
        c.sid = C64.Sid.init(C64.Sid.std_base);
        c.resid = null;
        c.dbg_enabled = false;
        c.mem.clear();
        m.vic_mem.clear();
        const from = std.mem.readInt(u16, program[0..2], .little);
        @memcpy(c.mem.data[from..][0 .. program.len - 2], program[2..]);
        _ = mend(c.mem.data[from..][0 .. program.len - 2]);
        m.code = 0x1000;
        while (c.mem.data[m.code] == 0) m.code += 1;
        @memset(m.fence(), FENCE);
        // all RAM at the start: what is hidden is the I/O and the KERNAL
        c.mem.data[1] = 0x34;
        m.port = 0x34;
        m.io_in = false;
        m.kernal_in = false;
        @memset(&m.hidden_io, 0);
        m.hidden_io[0x41F] = @intFromBool(model == .mos8580); // SID-Maker asks here for the model
        m.hidden_io[0xC01] = 0xFF;
        @memset(&m.hidden_top, 0x60);
        // the clock of the host, for the line "released"
        @memset(m.hidden_top[9..][0..32], 0);
        const n = @min(released.len, 31);
        @memcpy(m.hidden_top[9..][0..n], released[0..n]);

        m.key = .none;
        m.rights = 0;
        m.module = module;
        m.out = .empty;
        m.name = 0;
        m.name_len = 0;
        m.at = 0;
        m.open = .nothing;
        m.status = 0;
        m.done = false;
        // the directory of a disk with one file: its header, the file, the end
        const dir = [_]u8{ 1, 0, 0, 0, 0, 0, 0, 'D', 0, 0, 0, 0, 0 } ++ "\"TUNE.SW?\"".* ++ [_]u8{ 0, 0, 0, 0, 0, 13 };
        m.list = @splat(0);
        @memcpy(m.list[0..dir.len], &dir);
        m.list[std.mem.indexOfScalar(u8, &dir, '?').?] = "MSTQ"[sids - 1];
        m.list_len = dir.len;
    }

    /// SID-Maker loses a carry (packdepack.inc and exporter.asm, before `temptad` and `chdptad`). It writes where every tempo
    /// program and every chord begins into a table behind the tune. If a page ends between the table before and this one, the high
    /// byte of the address stays behind, and the pointers land 256 bytes too low: a byte of a pattern is another one, and
    /// the player finds a wrong program or chord. The same 24 bytes in another order do it right: first the
    /// table's address, whole, then the one behind it. Returns how often it stood there.
    fn mend(program: []u8) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i + 24 <= program.len) : (i += 1) {
            const b = program[i..][0..24];
            // ADC low, STA to, PHP, ADC #1, STA place, LDA high, ADC #0, STA place+1, PLP, LDA high, ADC #0, STA to+1
            if (b[0] != 0x65 or b[2] != 0x85 or !std.mem.eql(u8, b[4..8], &.{ 0x08, 0x69, 0x01, 0x8D })) continue;
            const high = b[11];
            if (b[10] != 0xA5 or !std.mem.eql(u8, b[12..15], &.{ 0x69, 0x00, 0x8D }) or
                !std.mem.eql(u8, b[17..], &.{ 0x28, 0xA5, high, 0x69, 0x00, 0x85, b[3] + 1 })) continue;
            const to = b[3];
            const place = b[8..10].*;
            const above = b[15..17].*;
            b[4..].* = .{ 0xA5, high, 0x69, 0x00, 0x85, to + 1 } ++ // LDA high, ADC #0, STA to+1
                .{ 0xA5, to, 0x69, 0x01, 0x8D } ++ place ++ // LDA to, ADC #1, STA place (the address does not go past $FFFF: no carry)
                .{ 0xA5, to + 1, 0x69, 0x00, 0x8D } ++ above;
            n += 1;
        }
        return n;
    }

    fn go(m: *Machine, cycles: u32) Error!void {
        const c = &m.c64;
        const from = c.cpu.cycles_executed;
        if (from > PATIENCE) return error.NoAnswer;
        while (!m.done and c.cpu.cycles_executed - from < cycles) {
            if (m.kernal_in and c.cpu.pc >= KERNAL) {
                try m.kernal();
                continue;
            }
            if (m.lost() or c.cpu.runStep() == 0) return error.NoAnswer;
            if (c.mem.data[1] != m.port) m.bank(c.mem.data[1]);
            if (m.io_in) {
                const line = c.cpu.cycles_executed / 63 % 312;
                c.mem.data[0xD012] = @truncate(line);
                c.mem.data[0xD011] = (c.mem.data[0xD011] & 0x7F) | @as(u8, @intCast(line >> 8)) << 7;
                c.mem.data[0xDC01] = m.keys();
            }
        }
    }

    /// Has the program run into something that is no program? These are the ends of the memory
    /// that zig64 does not step over; SID-Maker comes to none of them.
    fn lost(m: *const Machine) bool {
        const mem = &m.c64.mem.data;
        const pc = m.c64.cpu.pc;
        if (pc >= 0xFFFD) return true;
        const sp = m.c64.cpu.sp;
        return switch (mem[pc]) {
            0x00 => true, // BRK
            0x60 => mem[0x100 + @as(u16, sp +% 1)] & mem[0x100 + @as(u16, sp +% 2)] == 0xFF, // RTS
            0x6C => mem[pc + 1] & mem[pc + 2] == 0xFF, // JMP ()
            else => false,
        };
    }

    const FENCE = 0xA5;

    /// SID-Maker does not count how much room a tune takes and would write over itself. It fills
    /// the room from below without a gap, so whatever goes too far has gone through here.
    fn fence(m: *Machine) []u8 {
        return m.c64.mem.data[m.code - 64 .. m.code];
    }

    fn fenced(m: *Machine) bool {
        return std.mem.allEqual(u8, m.fence(), FENCE);
    }

    fn swap(m: *Machine, at: u16, hidden: []u8) void {
        for (m.c64.mem.data[at..][0..hidden.len], hidden) |*a, *b| std.mem.swap(u8, a, b);
    }

    fn bank(m: *Machine, port: u8) void {
        m.port = port;
        const kernal_in = port & 2 != 0;
        const io_in = port & 3 != 0 and port & 4 != 0;
        if (kernal_in != m.kernal_in) m.swap(KERNAL, &m.hidden_top);
        if (io_in != m.io_in) {
            m.swap(IO, &m.hidden_io);
            // zig64 answers a read of $D400-$D418 from here
            @memcpy(&m.c64.sid.registers, m.c64.mem.data[0xD400..][0..25]);
        }
        m.kernal_in = kernal_in;
        m.io_in = io_in;
    }

    /// The RAM at an address, whatever window stands before it.
    fn ram(m: *Machine, at: u16) *u8 {
        if (at >= KERNAL and m.kernal_in) return &m.hidden_top[at - KERNAL];
        if (at >= IO and at < KERNAL and m.io_in) return &m.hidden_io[at - IO];
        return &m.c64.mem.data[at];
    }

    // the KERNAL's calls ------------------------------------------------------------------

    fn kernal(m: *Machine) Error!void {
        const cpu = &m.c64.cpu;
        const xy = @as(u16, cpu.y) << 8 | cpu.x;
        switch (cpu.pc) {
            0xFFBD => { // SETNAM
                m.name = xy;
                m.name_len = cpu.a;
                m.status = 0;
            },
            0xFFC0 => { // OPEN
                var name: [40]u8 = undefined;
                const n = @min(m.name_len, name.len);
                for (name[0..n], 0..) |*b, i| b.* = std.ascii.toLower(m.ram(m.name +% @as(u16, @intCast(i))).*);
                m.at = 0;
                m.open = if (std.mem.eql(u8, name[0..n], "$")) .list else if (has(name[0..n], ".sid")) .sid else if (has(name[0..n], ".sw")) .module else .nothing;
                if (m.open == .sid) m.out.clearRetainingCapacity();
                m.result(m.open != .nothing);
            },
            0xFFC3 => { // CLOSE
                if (m.open == .sid and m.out.items.len > 0) m.done = true;
                m.open = .nothing;
                m.status = 0;
            },
            0xFFCF => { // CHRIN
                const from: []const u8 = switch (m.open) {
                    .list => m.list[0..m.list_len],
                    .module => m.module,
                    else => "",
                };
                m.status = if (m.at < from.len or m.open == .list) 0 else 1;
                cpu.a = if (m.at < from.len) from[m.at] else 0;
                m.at += 1;
                cpu.updateFlags(cpu.a);
            },
            0xFFD2 => { // CHROUT
                if (m.open == .sid) try m.out.append(m.gpa, cpu.a);
                m.status = 0;
            },
            0xFFD5 => { // LOAD
                const end = xy + (m.module.len - 2);
                if (end > m.code - m.fence().len) return error.TooBig;
                @memcpy(m.c64.mem.data[xy..end], m.module[2..]);
                cpu.x = @truncate(end);
                cpu.y = @truncate(end >> 8);
                m.result(true);
            },
            0xFFB7 => { // READST: who calls looks at the flags at once
                cpu.a = m.status;
                cpu.updateFlags(cpu.a);
            },
            0xFFBA, 0xFFC6, 0xFFC9, 0xFFCC, 0xFF40 => {}, // SETLFS, CHKIN, CHKOUT, CLRCHN, CHDIR
            else => return error.NoAnswer,
        }
        cpu.pc = cpu.popW() +% 1;
        cpu.cycles_executed += 12;
    }

    fn result(m: *Machine, ok: bool) void {
        m.status = if (ok) 0 else 4;
        m.c64.cpu.a = m.status;
        m.c64.cpu.flags.c = @intFromBool(!ok);
    }

    // the keyboard, and the eyes ----------------------------------------------------------

    fn keys(m: *const Machine) u8 {
        const row0 = m.c64.mem.data[0xDC00] & 1 == 0;
        if (!row0) return 0xFF;
        return switch (m.key) {
            .none => 0xFF,
            .enter => 0xFD,
            .right => 0xFB,
        };
    }

    fn screen(m: *Machine) [1000]u8 {
        var s: [1000]u8 = undefined;
        for (&s, m.c64.mem.data[0x0400..][0..1000]) |*to, b| {
            const c = b & 0x7F;
            to.* = switch (c) {
                0 => '@',
                1...26 => 'A' + c - 1,
                32...63, 65...90 => c,
                else => '.',
            };
        }
        return s;
    }

    /// RETURN takes what SID-Maker offers. Two things are others: the player, and the format,
    /// .sid is the last of four. Null = it complains and wants SPACE.
    fn answer(m: *Machine, now: *const [1000]u8) ?Key {
        if (has(now, "PRESS SPACE")) return null;
        if (has(now, "FILENAME") or has(now, "RELOCATION ADDRESS")) return .enter;
        if (has(now, "PLAYER-TYPE VIA")) return if (has(now, ":NORMAL")) .enter else .right;
        if (has(now, "OUTPUT FORMAT") and m.rights < 3) {
            m.rights += 1;
            return .right;
        }
        return .enter;
    }
};

// ---------------------------------------------------------------- tests

const t = std.testing;

fn corpus(name: []const u8) ![]u8 {
    var buf: [100]u8 = undefined;
    return std.fs.cwd().readFileAlloc(t.allocator, try std.fmt.bufPrint(&buf, "tests/corpus/swm/{s}", .{name}), 1 << 20);
}

// The other side is SID-Maker on Hermit's own emulation of a C64 (tools/sidmaker.c, with "normal"):
// tools/swm-sidmaker.py compares all of SID-Wizard's modules with it, these are the SHA-256 of its
// files for the modules in the tree.
test "a .sid is what SID-Maker writes on Hermit's own C64, to the byte" {
    for ([_][2][]const u8{
        .{ "4sid-example.swq", "0527ac0055bb847e834f07be42e6e08120b167c8bf0385d811f5f5aabdb40922" },
        .{ "60minuteman.swm", "06d9359c92bd34616a3a55953564b43ec8a4ec7ce3c4e6629f42068f2527614e" },
        .{ "chb-stickman.sws", "4f80223f506850b30e788033fed749fb0d66d17b234546e0bf33a6a206ecf4d3" },
        .{ "childhood.sws", "6b3c4251507f42da2f24935d9944e7f034a9d36c8004775d0258bf3ec3960e8c" },
        .{ "chord-demo.swm", "a83d59f97c8c62e27a27fd91c5e5efd6e0b94b4d49c9afdf80f0b801e279e33e" },
        .{ "clear-sky.swm", "b61a170daf76036656d834b1b1fb8dbc60072d700fdae582fc46dc25606470a2" },
        .{ "cloudlessr.swm", "87ee6c34d38e923b86d276f68b442de8fb5f9742cd60af30b326170ea7172e29" },
        .{ "congabeat.swm", "828d51a56235dd394f396b78495b0ed6ad1b6b69d11f7ebed23ea0a66987cb8e" },
        .{ "demo-example.swm", "6b7f971089db160d10cacc28e82fba82425bf877453748e3288e2fb1646e0319" },
        .{ "euphoria.swm", "922a402f31980a5192c04e13c0261b5b6f57ed206aa7b316231d0d20489dce59" },
        .{ "futuco.swm", "2b5835ec110f8f9e8818353cd2ca2af4240c360bc22aa584203927b8fc9cb8e9" },
        .{ "phrase-lens.swm", "fa341541c759c21da228556e45263b1539b58492229da0c170a437f51d222f59" },
        .{ "samar20-out.swm", "aed27bf1b1fefaecb2f5a7e34fd8a69eea5421592a35b2236af3fb66bc49cb6d" },
        .{ "thizizda.swt", "fc71fb7e48bf1d928bf5d8b74e43080615038e972efdec4fb7ce0b14793d2d5b" },
    }) |c| {
        const module = try corpus(c[0]);
        defer t.allocator.free(module);
        const sid = try run(t.allocator, module, .mos8580, "");
        defer t.allocator.free(sid);
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(sid, &sum, .{});
        t.expectEqualStrings(c[1], &std.fmt.bytesToHex(sum, .lower)) catch |err| {
            std.debug.print("{s} is another file now\n", .{c[0]});
            return err;
        };
    }
}

test "what is no module, or a broken one, is an error and never a loop" {
    const whole = try corpus("congabeat.swm");
    defer t.allocator.free(whole);
    for ([_][]const u8{ "", "SWM1", "PSID" ** 40, whole[1..], whole[0..70], whole[0 .. whole.len - 1], whole[0 .. whole.len / 2] }) |bytes|
        try t.expectError(error.NotAModule, make(t.allocator, bytes, .{}));

    // bytes turned anywhere: refused, or a tune with another sound
    var random = std.Random.DefaultPrng.init(2026);
    const r = random.random();
    var made: usize = 0;
    for ([_][]const u8{ "demo-example.swm", "chb-stickman.sws", "4sid-example.swq" }) |name| {
        const bytes = try corpus(name);
        defer t.allocator.free(bytes);
        for (0..30) |_| {
            const broken = try t.allocator.dupe(u8, bytes);
            defer t.allocator.free(broken);
            for (0..r.intRangeAtMost(usize, 1, 4)) |_| broken[r.uintLessThan(usize, broken.len)] = r.int(u8);
            const sid = make(t.allocator, broken, .{ .bpm = 140 }) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            };
            t.allocator.free(sid);
            made += 1;
        }
    }
    try t.expect(made > 5);
}

/// A module for `sids` SIDs with `patterns` of `rows` notes, on the header of one of the corpus.
fn big(sids: u8, patterns: u8, rows: u8) ![]u8 {
    const lay = duet.sid.swmod.layoutForChips(sids);
    var b: std.ArrayList(u8) = .empty;
    errdefer b.deinit(t.allocator);
    const head = try corpus(([_][]const u8{ "congabeat.swm", "chb-stickman.sws", "thizizda.swt", "4sid-example.swq" })[sids - 1]);
    defer t.allocator.free(head);
    try b.appendSlice(t.allocator, head[0 .. 2 + @as(usize, lay.size)]);
    const h = b.items[2..];
    h[lay.seqamo] = @intCast(lay.tracks());
    h[lay.patamo] = patterns;
    h[lay.insamo] = 0;
    h[lay.chordlen] = 0;
    h[lay.tempolen] = 0;
    for (0..lay.tracks()) |i| try b.appendSlice(t.allocator, &.{ @intCast(i + 1), 0xFF, 0, 3 });
    for (0..patterns) |p| {
        for (0..rows) |i| try b.appendSlice(t.allocator, &.{ 0x80 | @as(u8, @intCast(1 + (p + i) % 95)), 1 });
        try b.appendSlice(t.allocator, &.{ 2 * rows + 1, rows });
    }
    try b.appendSlice(t.allocator, &.{ 0x86, 0x86 });
    return b.toOwnedSlice(t.allocator);
}

test "a tune SID-Maker has no room for is refused, and one that just fits is whole" {
    for ([_]struct { u8, u8, u8 }{ .{ 2, 120, 110 }, .{ 3, 120, 90 }, .{ 4, 110, 70 } }) |c| {
        var rows = c[2];
        while (true) : (rows += 1) {
            const module = try big(c[0], c[1], rows);
            defer t.allocator.free(module);
            const sid = run(t.allocator, module, .mos8580, "") catch |err| {
                try t.expectEqual(error.TooBig, err);
                try t.expect(rows > c[2]);
                break;
            };
            defer t.allocator.free(sid);
            // the patterns stand in the file as they were, a $FF behind each
            var at: usize = 0;
            for (0..c[1]) |p| {
                var notes: [256]u8 = undefined;
                for (0..rows) |i| notes[2 * i ..][0..2].* = .{ 0x80 | @as(u8, @intCast(1 + (p + i) % 95)), 1 };
                notes[2 * @as(usize, rows)] = 0xFF;
                at = std.mem.indexOfPos(u8, sid, at, notes[0 .. 2 * @as(usize, rows) + 1]) orelse return error.NotWhole;
            }
        }
    }
}

test "where a page ends makes no difference to a tune with tempo programs and chords" {
    const chords = [_]u8{ 4, 7, 0x7E, 3, 7, 10, 0x7E, 5, 0x7F };
    const tempos = [_]u8{ 6, 0x85, 6, 6, 6, 0x85, 0x87 };
    for (programs) |p| {
        const copy = try t.allocator.dupe(u8, p);
        defer t.allocator.free(copy);
        try t.expectEqual(2, Machine.mend(copy)); // once for each table
        try t.expectEqual(0, Machine.mend(copy));
    }
    for (1..5) |sids| {
        const lay = duet.sid.swmod.layoutForChips(@intCast(sids));
        const rows = 40;
        const plain = try big(@intCast(sids), 3, rows);
        defer t.allocator.free(plain);
        // where the programs and the chords begin, as the player reads it: the tables stand one behind the other
        const first: u8 = @intCast(2 + 2 * lay.tracks());
        const pointers = [_]u8{ first, first + 2, first + 6, first + 7, 0, 3, 7 };
        // the orderlists make the tune longer, byte by byte, until a page has ended at every place of the tables at its end
        var more: usize = 0;
        var left: usize = 1;
        while (left > 0) : (more += 1) {
            var b: std.ArrayList(u8) = .empty;
            defer b.deinit(t.allocator);
            const head = 2 + @as(usize, lay.size);
            try b.appendSlice(t.allocator, plain[0..head]);
            b.items[2 + @as(usize, lay.chordlen)] = chords.len;
            b.items[2 + @as(usize, lay.tempolen)] = tempos.len;
            for (0..lay.tracks()) |i| {
                const longer = if (i < 3) (more + 2 - i) / 3 else 0;
                try b.appendNTimes(t.allocator, @intCast(i % 3 + 1), 1 + longer);
                try b.appendSlice(t.allocator, &.{ 0xFF, 0, @intCast(3 + longer) });
            }
            try b.appendSlice(t.allocator, plain[head + 4 * lay.tracks() .. plain.len - 2]);
            try b.appendSlice(t.allocator, &chords);
            try b.appendSlice(t.allocator, &tempos);
            try b.appendSlice(t.allocator, plain[plain.len - 2 ..]);
            const sid = try run(t.allocator, b.items, .mos8580, "");
            defer t.allocator.free(sid);
            const end = 0x1000 + sid.len - 0x7E;
            if (more == 0) {
                // so far it is to the next page, and then once through the tables
                const far = 0x100 - end % 0x100;
                more = far - 1;
                left = 64; // more than the tables behind the chords' pointers take
                continue;
            }
            left -= 1;
            errdefer std.debug.print("{d} SIDs, a tune to ${X:0>4}\n", .{ sids, end });
            try t.expectEqual(1, std.mem.count(u8, sid[0x7E..], &pointers));
            for (0..3) |k| {
                var notes: [2 * rows + 1]u8 = undefined;
                for (0..rows) |r| notes[2 * r ..][0..2].* = .{ 0x80 | @as(u8, @intCast(1 + (k + r) % 95)), 1 };
                notes[2 * rows] = 0xFF;
                try t.expectEqual(1, std.mem.count(u8, sid, &notes));
            }
        }
    }
}

test {
    _ = finish;
}
