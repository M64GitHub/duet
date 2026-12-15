//! --dump / --dump-pat: plain-text renditions of a loaded module, for
//! verification against schism/OpenMPT views and for regression diffs.

const std = @import("std");
const itf = @import("format.zig");

pub fn infoText(gpa: std.mem.Allocator, m: *const itf.Module) ![]u8 {
    var out: std.ArrayList(u8) = .{};
    errdefer out.deinit(gpa);
    const w = out.writer(gpa);

    try w.print("SONG    \"{s}\"\n", .{m.name});
    try w.print("VERSION cwtv={x:0>4} cmwt={x:0>4}\n", .{ m.cwtv, m.cmwt });
    try w.writeAll("FLAGS  ");
    if (m.flags.stereo) try w.writeAll(" stereo") else try w.writeAll(" mono");
    if (m.flags.instruments) try w.writeAll(" instruments") else try w.writeAll(" sample-mode");
    if (m.flags.linear_slides) try w.writeAll(" linear-slides") else try w.writeAll(" amiga-slides");
    if (m.flags.old_effects) try w.writeAll(" old-effects");
    if (m.flags.compat_gxx) try w.writeAll(" compat-gxx");
    try w.writeAll("\n");
    // the file's own MIDI macro table (s164) — a file without one plays
    // IT's default and prints nothing here
    if (m.midi_cfg != null) {
        var nsfx: usize = 0;
        var nzxx: usize = 0;
        for (0..16) |i| nsfx += @intFromBool(m.midiMacro(.sfx, @intCast(i)).len > 0);
        for (0..128) |i| nzxx += @intFromBool(m.midiMacro(.zxx, @intCast(i)).len > 0);
        try w.print("MIDI    embedded macros: SF0 \"{s}\"  {d} SFx  {d} Zxx\n", .{ m.midiMacro(.sfx, 0), nsfx, nzxx });
    }
    try w.print("GV {d}  MV {d}  SPD {d}  BPM {d}  SEP {d}  PWD {d}\n", .{
        m.global_vol, m.mix_vol, m.speed, m.tempo, m.pan_sep, m.pwd,
    });
    try w.print("ORD {d}  INS {d}  SMP {d}  PAT {d}\n", .{
        m.orders.len, m.instrumentCount(), m.sampleCount(), m.patternCount(),
    });

    try w.writeAll("ORDERS ");
    for (m.orders, 0..) |o, i| {
        if (i != 0 and i % 25 == 0) try w.writeAll("\n       ");
        switch (o) {
            0xFE => try w.writeAll(" +++"),
            0xFF => try w.writeAll(" ---"),
            else => try w.print(" {d:0>3}", .{o}),
        }
    }
    try w.writeAll("\n");

    if (m.sampleCount() > 0) {
        try w.writeAll("SAMPLES\n");
        for (m.samples[0..m.sampleCount()], 1..) |*s, i| {
            try w.print("  {d:0>2} \"{s}\" len={d} c5={d} vol={d} gvl={d}", .{
                i, s.name, s.length, s.c5speed, s.vol, s.global_vol,
            });
            if (s.flags.bits16) try w.writeAll(" 16bit");
            if (s.flags.stereo) try w.writeAll(" stereo");
            if (s.flags.compressed)
                try w.print(" packed({s})", .{if (s.flags.it215) "it215" else "it214"});
            if (s.flags.loop)
                try w.print(" loop={d}..{d}{s}", .{
                    s.loop_begin, s.loop_end,
                    if (s.flags.pingpong) " bidi" else "",
                });
            if (s.flags.sustain) try w.print(" sus={d}..{d}", .{ s.sus_begin, s.sus_end });
            try w.writeAll("\n");
        }
    }

    if (m.instrumentCount() > 0) {
        const NNA = [_][]const u8{ "cut", "cont", "off", "fade" };
        const DCT = [_][]const u8{ "off", "note", "smp", "ins" };
        const DCA = [_][]const u8{ "cut", "off", "fade" };
        try w.writeAll("INSTRUMENTS\n");
        for (m.instruments[0..m.instrumentCount()], 1..) |*ins, i| {
            try w.print("  {d:0>2} \"{s}\" nna={s} dct={s} dca={s} fade={d} gbv={d}", .{
                i,               ins.name,
                NNA[ins.nna],    DCT[ins.dct],
                DCA[ins.dca],    ins.fadeout,
                ins.global_vol,
            });
            if (ins.vol_env.on) try w.writeAll(" volenv");
            if (ins.pan_env.on) try w.writeAll(" panenv");
            if (ins.pitch_env.on)
                try w.writeAll(if (ins.pitch_env.filter) " fltenv" else " pitenv");
            try w.writeAll("\n");
        }
    }

    if (m.message.len > 0) {
        try w.writeAll("MESSAGE\n");
        try w.print("{s}\n", .{m.message});
    }

    return out.toOwnedSlice(gpa);
}

pub fn patternText(gpa: std.mem.Allocator, m: *const itf.Module, idx: usize) ![]u8 {
    var out: std.ArrayList(u8) = .{};
    errdefer out.deinit(gpa);
    const w = out.writer(gpa);

    if (idx >= m.patterns.len) {
        try w.print("no pattern {d} (module has {d})\n", .{ idx, m.patternCount() });
        return out.toOwnedSlice(gpa);
    }
    const pat = &m.patterns[idx];

    // widest used channel decides how many columns we print (cap 16)
    var max_chan: usize = 0;
    var any = false;
    var row: usize = 0;
    while (row < pat.rows) : (row += 1) {
        var chan: usize = 0;
        while (chan < itf.MAX_CHANNELS) : (chan += 1) {
            if (!pat.at(row, chan).isEmpty()) {
                any = true;
                if (chan > max_chan) max_chan = chan;
            }
        }
    }
    const nchan: usize = if (any) @min(max_chan + 1, 16) else 4;

    // the pattern in HEX, as the grid and `--dump-pat` spell it (s178);
    // the row count stays a count
    try w.print("PAT {X:0>2}  rows={d}  showing ch 1-{d}\n", .{ idx, pat.rows, nchan });
    row = 0;
    while (row < pat.rows) : (row += 1) {
        try w.print("{X:0>2} |", .{row});
        var chan: usize = 0;
        while (chan < nchan) : (chan += 1) {
            const cell = pat.at(row, chan);
            var nb: [3]u8 = undefined;
            var vb: [3]u8 = undefined;
            var fb: [3]u8 = undefined;
            const note: []const u8 = if (cell.note != 0) itf.noteText(cell.note, &nb) else "...";
            const vol: []const u8 = if (cell.volcmd != .none)
                itf.volText(cell.volcmd, cell.volparam, &vb)
            else
                "...";
            const fx: []const u8 = if (cell.fx != 0) itf.fxText(cell.fx, cell.fxparam, &fb) else "...";
            if (cell.ins != 0) {
                try w.print(" {s} {d:0>2} {s} {s} |", .{ note, @min(cell.ins, 99), vol, fx });
            } else {
                try w.print(" {s} .. {s} {s} |", .{ note, vol, fx });
            }
        }
        try w.writeAll("\n");
    }
    return out.toOwnedSlice(gpa);
}
