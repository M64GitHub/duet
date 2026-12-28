//! .it writer — serializes an in-memory Module back to a valid Impulse
//! Tracker file (the M8b editor's save path; tools/mkit.py was the
//! prototype spec).
//!
//! Output is always IT 2.14-shaped: cwtv/cmwt stamped 0x0214/0x0200,
//! 2.x IMPI instruments, uncompressed signed 16-bit PCM samples
//! (8-bit/compressed sources were widened to i16 at load — writing i16
//! is lossless w.r.t. what plays), full-mask pattern packing (no RLE —
//! every loader accepts it, ITTECH allows it). The round trip is
//! SEMANTIC, not byte-identical: load(write(m)) equals m in every
//! musical field (patterns cell-exact, sample data sample-exact, all
//! envelopes/flags), while storage details may normalize (bits16,
//! compression, cwtv). write(load(write(m))) IS byte-identical — the
//! idempotence the corpus test pins.

const std = @import("std");
const itf = @import("format.zig");

pub const Error = error{ OutOfMemory, PatternTooBig };

const CWTV: u16 = 0x0214; // what we write; loader needs >= 0x0214 for stereo
const CMWT: u16 = 0x0200; // 2.x instruments

pub fn write(gpa: std.mem.Allocator, mod: *const itf.Module) Error![]u8 {
    var out: std.ArrayList(u8) = .{};
    errdefer out.deinit(gpa);

    // THE SLOT LAW (M27): the writer is the ONLY place that knows how
    // many slots a file declares, and it asks the module to derive it —
    // the highest non-blank one. In-memory the arrays run to the CAP;
    // here they run to the content. Three numbers, and every loop below
    // is sliced by them so the header can never disagree with the body.
    //
    // PATTERNS ASK `patternSpan()`, NOT `patternCount()` (s152, C5a).
    // Since the transport skips an order byte at or past `PatNum`, the
    // count is no longer cosmetic: a song that declared a trailing
    // EMPTY pattern and let an order name it would come back from a
    // resave one pattern shorter and PLAY DIFFERENTLY. The span is the
    // count or the file's own `PatNum`, whichever reaches further, and
    // a declared-but-blank slot goes out the way it came in — with a
    // parapointer of 0, which is legal IT and costs four bytes. On the
    // 221 `.it` files under `tests/corpus/` and `gallery/` the two
    // numbers differ on exactly one file: `inst/order-oor.it`, which
    // exists to say so.
    const n_ins = mod.instrumentCount();
    const n_smp = mod.sampleCount();
    const n_pat = mod.patternSpan();

    // ------------------------------------------------------------ header
    try out.appendSlice(gpa, "IMPM");
    try name(gpa, &out, mod.name, 26);
    // pattern highlight (PHiligt): the tune's own grid since XII —
    // loaded verbatim, written back verbatim. A hand-built Module
    // carries the 4/16 that used to be hardcoded here.
    try out.append(gpa, mod.hilight_minor);
    try out.append(gpa, mod.hilight_major);
    try u16le(gpa, &out, @intCast(mod.orders.len));
    try u16le(gpa, &out, @intCast(n_ins));
    try u16le(gpa, &out, @intCast(n_smp));
    try u16le(gpa, &out, @intCast(n_pat));
    try u16le(gpa, &out, CWTV);
    try u16le(gpa, &out, CMWT);
    const f = mod.flags;
    var flags: u16 = 0;
    if (f.stereo) flags |= 1;
    if (f.vol0_mix) flags |= 2;
    if (f.instruments) flags |= 4;
    if (f.linear_slides) flags |= 8;
    if (f.old_effects) flags |= 16;
    if (f.compat_gxx) flags |= 32;
    if (f.midi_pitch) flags |= 64;
    // THE EMBEDDED MIDI CONFIGURATION (s164, XXVII.e) goes back out the
    // way IT writes it: Flags bit 7 AND Special bit 3, the block right
    // after the parapointers (no edit history precedes it — we write
    // none). A file that set the bit with no block to read loses it.
    if (mod.midi_cfg != null) flags |= 128;
    try u16le(gpa, &out, flags);
    var special: u16 = 0;
    if (mod.message.len > 0) special |= 1;
    if (mod.midi_cfg != null) special |= 8;
    try u16le(gpa, &out, special);
    try out.append(gpa, mod.global_vol);
    try out.append(gpa, mod.mix_vol);
    try out.append(gpa, mod.speed);
    try out.append(gpa, mod.tempo);
    try out.append(gpa, mod.pan_sep);
    try out.append(gpa, mod.pwd);
    const msg_len_off = out.items.len;
    try u16le(gpa, &out, 0); // message length (backpatched)
    const msg_off_off = out.items.len;
    try u32le(gpa, &out, 0); // message offset (backpatched)
    try u32le(gpa, &out, 0); // reserved
    try out.appendSlice(gpa, &mod.chan_pan);
    try out.appendSlice(gpa, &mod.chan_vol);

    try out.appendSlice(gpa, mod.orders);

    // parapointer tables (backpatched as the blocks land)
    const ins_para_off = out.items.len;
    try out.appendNTimes(gpa, 0, n_ins * 4);
    const smp_para_off = out.items.len;
    try out.appendNTimes(gpa, 0, n_smp * 4);
    const pat_para_off = out.items.len;
    try out.appendNTimes(gpa, 0, n_pat * 4);
    if (mod.midi_cfg) |cfg| try out.appendSlice(gpa, cfg);

    // ----------------------------------------------------------- message
    if (mod.message.len > 0) {
        patch16(&out, msg_len_off, @intCast(@min(mod.message.len, 0xFFFF)));
        patch32(&out, msg_off_off, @intCast(out.items.len));
        for (mod.message[0..@min(mod.message.len, 0xFFFF)]) |ch|
            try out.append(gpa, if (ch == '\n') '\r' else ch);
    }

    // ------------------------------------------------------- instruments
    for (mod.instruments[0..n_ins], 0..) |*ins, i| {
        patch32(&out, ins_para_off + i * 4, @intCast(out.items.len));
        try writeInstrument(gpa, &out, ins);
    }

    // ---------------------------------------------------- sample headers
    const smp_hdr_base = out.items.len;
    for (mod.samples[0..n_smp]) |*smp| try writeSampleHeader(gpa, &out, smp);
    for (0..n_smp) |i|
        patch32(&out, smp_para_off + i * 4, @intCast(smp_hdr_base + i * 80));

    // ----------------------------------------------------------- patterns
    var pack: std.ArrayList(u8) = .{};
    defer pack.deinit(gpa);
    for (mod.patterns[0..n_pat], 0..) |*pat, i| {
        if (pat.isBlank()) continue; // parapointer 0 — a sparse table is legal IT
        pack.clearRetainingCapacity();
        try packPattern(gpa, &pack, pat);
        if (pack.items.len > 0xFFFF) return error.PatternTooBig;
        patch32(&out, pat_para_off + i * 4, @intCast(out.items.len));
        try u16le(gpa, &out, @intCast(pack.items.len));
        try u16le(gpa, &out, pat.rows);
        try u32le(gpa, &out, 0); // reserved
        try out.appendSlice(gpa, pack.items);
    }

    // -------------------------------------------------------- sample data
    // (separated channels — all left frames, then all right — to match
    // the uncompressed-stereo layout the loader reads)
    for (mod.samples[0..n_smp], 0..) |*smp, i| {
        if (smp.data.len == 0) continue;
        patch32(&out, smp_hdr_base + i * 80 + 0x48, @intCast(out.items.len));
        const nch: usize = smp.channels;
        var ch: usize = 0;
        while (ch < nch) : (ch += 1) {
            // a channel at once: most of a big song is this, and the app
            // builds one between two frames (the rescue copy)
            const to = try out.addManyAsSlice(gpa, @as(usize, smp.length) * 2);
            for (0..smp.length) |fr|
                std.mem.writeInt(i16, to[fr * 2 ..][0..2], smp.data[fr * nch + ch], .little);
        }
    }

    return out.toOwnedSlice(gpa);
}

// ------------------------------------------------------------ instruments

fn writeInstrument(gpa: std.mem.Allocator, out: *std.ArrayList(u8), ins: *const itf.Instrument) Error!void {
    try out.appendSlice(gpa, "IMPI");
    try name(gpa, out, ins.filename, 12);
    try out.append(gpa, 0);
    try out.append(gpa, ins.nna);
    try out.append(gpa, ins.dct);
    try out.append(gpa, ins.dca);
    try u16le(gpa, out, @intCast(@min(ins.fadeout >> 5, 0xFFFF)));
    try out.append(gpa, @bitCast(ins.pps));
    try out.append(gpa, ins.ppc);
    try out.append(gpa, ins.global_vol);
    try out.append(gpa, ins.default_pan);
    try out.append(gpa, ins.rand_vol);
    try out.append(gpa, ins.rand_pan);
    try u16le(gpa, out, CWTV); // tracker version
    try out.append(gpa, 0); // number of samples (informational)
    try out.append(gpa, 0); // reserved
    try name(gpa, out, ins.name, 26);
    try out.append(gpa, ins.filter_cutoff);
    try out.append(gpa, ins.filter_resonance);
    try out.append(gpa, ins.midi_chan);
    try out.append(gpa, ins.midi_prog);
    try u16le(gpa, out, ins.midi_bank);
    for (&ins.note_map) |m| {
        try out.append(gpa, m.note);
        try out.append(gpa, m.sample);
    }
    try writeEnvelope(gpa, out, &ins.vol_env);
    try writeEnvelope(gpa, out, &ins.pan_env);
    try writeEnvelope(gpa, out, &ins.pitch_env);
}

fn writeEnvelope(gpa: std.mem.Allocator, out: *std.ArrayList(u8), env: *const itf.Envelope) Error!void {
    var flg: u8 = 0;
    if (env.on) flg |= 1;
    if (env.loop) flg |= 2;
    if (env.sustain) flg |= 4;
    if (env.carry) flg |= 8;
    if (env.filter) flg |= 128;
    try out.append(gpa, flg);
    try out.append(gpa, env.nodes);
    try out.append(gpa, env.loop_begin);
    try out.append(gpa, env.loop_end);
    try out.append(gpa, env.sus_begin);
    try out.append(gpa, env.sus_end);
    for (&env.points) |p| {
        try out.append(gpa, @bitCast(p.value));
        try u16le(gpa, out, p.tick);
    }
    try out.append(gpa, 0); // trailing reserved byte
}

// ---------------------------------------------------------------- samples

fn writeSampleHeader(gpa: std.mem.Allocator, out: *std.ArrayList(u8), smp: *const itf.Sample) Error!void {
    const has_data = smp.data.len > 0;
    try out.appendSlice(gpa, "IMPS");
    try name(gpa, out, smp.filename, 12);
    try out.append(gpa, 0);
    try out.append(gpa, smp.global_vol);
    var flg: u8 = 0;
    if (has_data) flg |= 1 | 2; // has data, always 16-bit out
    if (smp.channels == 2) flg |= 4;
    if (smp.flags.loop) flg |= 16;
    if (smp.flags.sustain) flg |= 32;
    if (smp.flags.pingpong) flg |= 64;
    if (smp.flags.pingpong_sus) flg |= 128;
    try out.append(gpa, flg);
    try out.append(gpa, smp.vol);
    try name(gpa, out, smp.name, 26);
    try out.append(gpa, 1); // cvt: signed PCM
    try out.append(gpa, smp.default_pan);
    try u32le(gpa, out, if (has_data) smp.length else 0);
    try u32le(gpa, out, smp.loop_begin);
    try u32le(gpa, out, smp.loop_end);
    try u32le(gpa, out, smp.c5speed);
    try u32le(gpa, out, smp.sus_begin);
    try u32le(gpa, out, smp.sus_end);
    try u32le(gpa, out, 0); // sample pointer (backpatched at +0x48)
    try out.append(gpa, smp.vib_speed);
    try out.append(gpa, smp.vib_depth);
    try out.append(gpa, smp.vib_rate);
    try out.append(gpa, smp.vib_type);
}

// --------------------------------------------------------------- patterns

// (patternEmpty moved to `itf.Pattern.isBlank` in M27 — the writer's
// emptiness test and the saved COUNT must be the same function or a
// pattern can be declared and not written.)

/// Volume column (command, param) -> file byte, inverse of the loader's
/// importVol ranges. (@as widens first — @min with a comptime bound
/// range-narrows the type, the documented Zig 0.15 gotcha.)
fn volByte(cmd: itf.VolCmd, param: u8) u8 {
    const p64 = @as(u8, @min(param, 64));
    const p9 = @as(u8, @min(param, 9));
    return switch (cmd) {
        .none => 255,
        .vol => p64,
        .pan => 128 + p64,
        .fine_vol_up => 65 + p9,
        .fine_vol_down => 75 + p9,
        .vol_slide_up => 85 + p9,
        .vol_slide_down => 95 + p9,
        .porta_down => 105 + p9,
        .porta_up => 115 + p9,
        .tone_porta => 193 + p9,
        .vibrato => 203 + p9,
    };
}

/// How many bytes this pattern's data occupies in a written file —
/// measured by running the WRITER'S OWN packer, so the SAVE REPORT
/// (VIII.5) and the file can never disagree about what a pattern costs.
/// A measurement that cannot allocate answers 0 rather than failing a
/// report about a save that already succeeded.
pub fn patternPackedLen(gpa: std.mem.Allocator, pat: *const itf.Pattern) usize {
    var out: std.ArrayList(u8) = .{};
    defer out.deinit(gpa);
    packPattern(gpa, &out, pat) catch return 0;
    return out.items.len;
}

fn packPattern(gpa: std.mem.Allocator, out: *std.ArrayList(u8), pat: *const itf.Pattern) Error!void {
    var row: usize = 0;
    while (row < pat.rows) : (row += 1) {
        var chan: usize = 0;
        while (chan < itf.MAX_CHANNELS) : (chan += 1) {
            const cell = pat.at(row, chan);
            if (cell.isEmpty()) continue;
            var mask: u8 = 0;
            if (cell.note != 0) mask |= 1;
            if (cell.ins != 0) mask |= 2;
            if (cell.volcmd != .none) mask |= 4;
            if (cell.fx != 0) mask |= 8;
            try out.append(gpa, @intCast((chan + 1) | 0x80));
            try out.append(gpa, mask);
            if (mask & 1 != 0) try out.append(gpa, switch (cell.note) {
                1...120 => cell.note - 1,
                else => cell.note, // 253 fade / 254 cut / 255 off
            });
            if (mask & 2 != 0) try out.append(gpa, cell.ins);
            if (mask & 4 != 0) try out.append(gpa, volByte(cell.volcmd, cell.volparam));
            if (mask & 8 != 0) {
                try out.append(gpa, cell.fx & 0x1f);
                try out.append(gpa, cell.fxparam);
            }
        }
        try out.append(gpa, 0); // end of row
    }
}

// ---------------------------------------------------------------- helpers

fn u16le(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: u16) Error!void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    try out.appendSlice(gpa, &b);
}

fn u32le(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: u32) Error!void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try out.appendSlice(gpa, &b);
}

fn patch16(out: *std.ArrayList(u8), off: usize, v: u16) void {
    std.mem.writeInt(u16, out.items[off..][0..2], v, .little);
}

fn patch32(out: *std.ArrayList(u8), off: usize, v: u32) void {
    std.mem.writeInt(u32, out.items[off..][0..4], v, .little);
}

/// Fixed-width name field: bytes then zero padding (loader turns NULs
/// into spaces and right-trims, so trimmed names round-trip exactly).
fn name(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8, width: usize) Error!void {
    const n = @min(s.len, width);
    try out.appendSlice(gpa, s[0..n]);
    try out.appendNTimes(gpa, 0, width - n);
}

// ------------------------------------------------------------------ tests

const loader = @import("loader.zig");
const foreign = @import("foreign.zig");

fn expectModulesEqual(m1: *const itf.Module, m2: *const itf.Module) !void {
    const t = std.testing;
    try t.expectEqualStrings(m1.name, m2.name);
    try t.expectEqualStrings(m1.message, m2.message);
    // the embedded MIDI configuration travels whole (s164); the flag
    // follows the block, so a bit with no block behind it is dropped
    var f1 = m1.flags;
    f1.embedded_midi = m1.midi_cfg != null;
    try t.expectEqual(f1, m2.flags);
    try t.expectEqual(m1.midi_cfg == null, m2.midi_cfg == null);
    if (m1.midi_cfg) |c1| try t.expectEqualSlices(u8, c1, m2.midi_cfg.?);
    try t.expectEqual(m1.global_vol, m2.global_vol);
    try t.expectEqual(m1.mix_vol, m2.mix_vol);
    try t.expectEqual(m1.speed, m2.speed);
    try t.expectEqual(m1.tempo, m2.tempo);
    try t.expectEqual(m1.pan_sep, m2.pan_sep);
    try t.expectEqual(m1.pwd, m2.pwd);
    try t.expectEqualSlices(u8, &m1.chan_pan, &m2.chan_pan);
    try t.expectEqualSlices(u8, &m1.chan_vol, &m2.chan_vol);
    try t.expectEqualSlices(u8, m1.orders, m2.orders);

    try t.expectEqual(m1.patternCount(), m2.patternCount());
    // the DECLARED span survives the round trip too (C5a) — it is what
    // decides whether an order names a pattern at all
    try t.expectEqual(m1.patternSpan(), m2.patternSpan());
    for (m1.patterns[0..m1.patternCount()], m2.patterns[0..m2.patternCount()]) |*p1, *p2| {
        try t.expectEqual(p1.rows, p2.rows);
        try t.expectEqualSlices(itf.Cell, p1.cells, p2.cells);
    }

    try t.expectEqual(m1.sampleCount(), m2.sampleCount());
    for (m1.samples, m2.samples) |*s1, *s2| {
        try t.expectEqualStrings(s1.name, s2.name);
        try t.expectEqualStrings(s1.filename, s2.filename);
        try t.expectEqual(s1.global_vol, s2.global_vol);
        try t.expectEqual(s1.vol, s2.vol);
        try t.expectEqual(s1.default_pan, s2.default_pan);
        // storage details (bits16/compressed/it215/has_data) normalize;
        // the musical loop flags must survive
        try t.expectEqual(s1.flags.loop, s2.flags.loop);
        try t.expectEqual(s1.flags.sustain, s2.flags.sustain);
        try t.expectEqual(s1.flags.pingpong, s2.flags.pingpong);
        try t.expectEqual(s1.flags.pingpong_sus, s2.flags.pingpong_sus);
        try t.expectEqual(s1.length, s2.length);
        try t.expectEqual(s1.loop_begin, s2.loop_begin);
        try t.expectEqual(s1.loop_end, s2.loop_end);
        try t.expectEqual(s1.c5speed, s2.c5speed);
        try t.expectEqual(s1.sus_begin, s2.sus_begin);
        try t.expectEqual(s1.sus_end, s2.sus_end);
        try t.expectEqual(s1.vib_speed, s2.vib_speed);
        try t.expectEqual(s1.vib_depth, s2.vib_depth);
        try t.expectEqual(s1.vib_rate, s2.vib_rate);
        try t.expectEqual(s1.vib_type, s2.vib_type);
        try t.expectEqual(s1.channels, s2.channels);
        try t.expectEqualSlices(i16, s1.data, s2.data);
    }

    try t.expectEqual(m1.instrumentCount(), m2.instrumentCount());
    for (m1.instruments, m2.instruments) |*a, *b| {
        try t.expectEqualStrings(a.name, b.name);
        try t.expectEqualStrings(a.filename, b.filename);
        try t.expectEqual(a.nna, b.nna);
        try t.expectEqual(a.dct, b.dct);
        try t.expectEqual(a.dca, b.dca);
        try t.expectEqual(a.fadeout, b.fadeout);
        try t.expectEqual(a.pps, b.pps);
        try t.expectEqual(a.ppc, b.ppc);
        try t.expectEqual(a.global_vol, b.global_vol);
        try t.expectEqual(a.default_pan, b.default_pan);
        try t.expectEqual(a.rand_vol, b.rand_vol);
        try t.expectEqual(a.rand_pan, b.rand_pan);
        try t.expectEqual(a.filter_cutoff, b.filter_cutoff);
        try t.expectEqual(a.filter_resonance, b.filter_resonance);
        try t.expectEqual(a.midi_chan, b.midi_chan);
        try t.expectEqual(a.midi_prog, b.midi_prog);
        try t.expectEqual(a.midi_bank, b.midi_bank);
        try t.expectEqualSlices(itf.NoteMapEntry, &a.note_map, &b.note_map);
        try t.expectEqual(a.vol_env, b.vol_env);
        try t.expectEqual(a.pan_env, b.pan_env);
        try t.expectEqual(a.pitch_env, b.pitch_env);
    }
}

/// Every `.it` of a folder: load -> write -> load says the same, and the
/// second write gives the first one's bytes.
fn roundTripsWhole(dir: std.fs.Dir, dirpath: []const u8) !usize {
    const gpa = std.testing.allocator;
    var total: usize = 0;
    var iter = dir.iterate();
    while (try iter.next()) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".it")) continue;
        // m64's WIP lives beside the corpus, untracked on purpose
        // (co2-demo, session 7) — and since I.4d a ^S writes the
        // .zon+.it PAIR, so the WIP now has an .it sibling too.
        // The walk pins the CORPUS, not the workbench.
        if (std.mem.startsWith(u8, e.name, "co2-demo")) continue;
        const bytes = try dir.readFileAlloc(gpa, e.name, 64 << 20);
        defer gpa.free(bytes);
        const m1 = try loader.load(gpa, bytes);
        defer m1.deinit();

        const b2 = write(gpa, m1) catch |err| {
            std.debug.print("WRITE failed for {s}/{s}: {}\n", .{ dirpath, e.name, err });
            return err;
        };
        defer gpa.free(b2);
        const m2 = loader.load(gpa, b2) catch |err| {
            std.debug.print("RELOAD failed for {s}/{s}: {}\n", .{ dirpath, e.name, err });
            return err;
        };
        defer m2.deinit();

        expectModulesEqual(m1, m2) catch |err| {
            std.debug.print("ROUND-TRIP diff in {s}/{s}\n", .{ dirpath, e.name });
            return err;
        };

        // writing the reloaded module must reproduce the bytes exactly
        const b3 = try write(gpa, m2);
        defer gpa.free(b3);
        try std.testing.expectEqualSlices(u8, b2, b3);
        total += 1;
    }
    return total;
}

test "writer round-trips the entire corpus (semantic + byte idempotence)" {
    var total: usize = 0;
    for ([_][]const u8{
        "tests/corpus/hybrid",
        "tests/corpus/coplay",
        "tests/corpus/inst",
        "gallery/it",
    }) |dirpath| {
        var dir = try std.fs.cwd().openDir(dirpath, .{ .iterate = true });
        defer dir.close();
        total += try roundTripsWhole(dir, dirpath);
    }
    // 3 hybrid + 2 coplay + 39 inst + the gallery's 7 by other musicians
    try std.testing.expectEqual(@as(usize, 51), total); // +midi-macros, and gallery/it for the foreign ones that moved out; +glissando-snap, +tremor, +tremor-oldfx, +note-cut-sc0 s165; +dxy-both, +retrig-y0, +offset-past-end, +amiga-porta-top, +d0f-first-tick s161; +s78-env-on s158; +mono-flag{,-stereo} s153
}

test "writer round-trips OpenMPT's 140 player tests (skips without local/_corpus/openmpt-tests)" {
    // the widest the round trip has ever been (s147): modules written to
    // break a player, each load -> write -> load -> write byte-identical
    var dir = try foreign.open("openmpt-tests");
    defer dir.close();
    try std.testing.expectEqual(@as(usize, foreign.OPENMPT_TESTS), try roundTripsWhole(dir, "openmpt-tests"));
}

test "writer round-trips the scene modules (skips without local/_corpus/classics)" {
    var classics = try foreign.open("classics");
    defer classics.close();
    try std.testing.expectEqual(@as(usize, foreign.CLASSICS), try roundTripsWhole(classics, "classics"));
    var fx = try foreign.open("fx");
    defer fx.close();
    try std.testing.expectEqual(@as(usize, foreign.FX), try roundTripsWhole(fx, "fx"));
}

test "a fresh createEmpty song round-trips through write + load" {
    const gpa = std.testing.allocator;
    const m1 = try itf.Module.createEmpty(gpa, "untitled");
    defer m1.deinit();
    const bytes = try write(gpa, m1);
    defer gpa.free(bytes);
    const m2 = try loader.load(gpa, bytes);
    defer m2.deinit();
    try expectModulesEqual(m1, m2);
    // VIII.4: the way IT opens — the orderlist is EMPTY (one `---`) and
    // no pattern is placed, so the file declares none and the reload
    // still offers every one of the 254 addresses, all blank.
    try std.testing.expectEqualSlices(u8, &.{0xFF}, m2.orders);
    try std.testing.expectEqual(@as(usize, 1), m2.patternCount()); // schism's floor
    try std.testing.expectEqual(itf.PATTERNS_MAX, m2.patterns.len);
    try std.testing.expect(!m2.patterns[0].live());
    try std.testing.expectEqual(@as(u16, 64), m2.patterns[0].rows);
    try std.testing.expectEqual(@as(u8, 6), m2.speed);
    try std.testing.expectEqual(@as(u8, 125), m2.tempo);
    try std.testing.expect(!m2.flags.instruments); // sample mode
    try std.testing.expect(m2.flags.stereo and m2.flags.linear_slides);
}

// PARKING NEVER DESTROYS, instrument flavour (I.2d): the SOUNDS switch
// flips a song to sample mode WITHOUT touching its I## list, so a
// sample-mode file must carry its parked instruments through save and
// load — flag off, IMPI blocks present, byte-stable. This is the pin
// the cockpit's receipt ("parked, not deleted - saved with the file")
// stands on.
test "sample mode PARKS instruments: they survive write + load with the flag off" {
    const gpa = std.testing.allocator;
    const m1 = try itf.Module.createEmpty(gpa, "parked");
    defer m1.deinit();
    try std.testing.expect(!m1.flags.instruments); // a fresh duet is sample mode
    _ = try m1.appendInstrument("parked bass", 1);
    _ = try m1.appendInstrument("parked lead", 2);
    m1.instruments[0].fadeout = 96;
    m1.instruments[1].nna = 2;

    const bytes = try write(gpa, m1);
    defer gpa.free(bytes);
    const m2 = try loader.load(gpa, bytes);
    defer m2.deinit();
    try expectModulesEqual(m1, m2);
    try std.testing.expect(!m2.flags.instruments); // still sample mode
    try std.testing.expectEqual(@as(usize, 2), m2.instrumentCount());
    try std.testing.expectEqualStrings("parked bass", m2.instruments[0].name);
    try std.testing.expectEqual(@as(u32, 96), m2.instruments[0].fadeout);
    try std.testing.expectEqual(@as(u8, 2), m2.instruments[1].nna);

    // and the round trip is byte-stable: write(load(write(m))) == write(m)
    const b2 = try write(gpa, m2);
    defer gpa.free(b2);
    try std.testing.expectEqualSlices(u8, bytes, b2);
}

// THE SONG SCREEN's two structural verbs, end to end: growing the order
// list and growing the pattern TABLE both have to survive a save. Until
// session 24 a fresh duet had exactly one pattern and no way to get a
// second, so this is the path that makes a song longer than one screen
// possible at all.
test "a grown arrangement round-trips: new patterns and new order positions" {
    const gpa = std.testing.allocator;
    // the SEEDED fixture: this pin is about GROWING an arrangement, so
    // it starts from one already placed (VIII.4 made the fresh song's
    // own orderlist empty)
    const m1 = try itf.Module.createSeeded(gpa, "grown");
    defer m1.deinit();

    // M27: the numbers were always there — a length is what claims them
    const p1: usize = 1;
    const p2: usize = 2;
    try m1.resizePattern(p1, 32);
    try m1.resizePattern(p2, 48);
    m1.patterns[p1].cells[0] = .{ .note = 61, .ins = 1 }; // C-5 01, so it is not empty
    m1.patterns[p2].cells[3 * itf.MAX_CHANNELS + 1] = .{ .note = 49, .ins = 1 };
    // orders: 00 01 02 01 ---
    try std.testing.expect(m1.insertOrder(1, @intCast(p1)));
    try std.testing.expect(m1.insertOrder(2, @intCast(p2)));
    try std.testing.expect(m1.insertOrder(3, @intCast(p1)));
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 1, 0xFF }, m1.orders);
    // ... and the channel table the same screen edits
    m1.chan_pan[1] = 0; // hard left
    m1.chan_pan[2] = 100 | 128; // surround AND muted
    m1.chan_vol[3] = 17;

    const bytes = try write(gpa, m1);
    defer gpa.free(bytes);
    const m2 = try loader.load(gpa, bytes);
    defer m2.deinit();
    try expectModulesEqual(m1, m2);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 1, 0xFF }, m2.orders);
    try std.testing.expectEqual(@as(usize, 3), m2.patternCount());
    try std.testing.expectEqual(@as(u16, 32), m2.patterns[1].rows);
    try std.testing.expectEqual(@as(u16, 48), m2.patterns[2].rows);
    try std.testing.expectEqual(@as(u8, 61), m2.patterns[1].at(0, 0).note);
    try std.testing.expectEqual(@as(u8, 49), m2.patterns[2].at(3, 1).note);
    try std.testing.expectEqual(@as(u8, 0), m2.chan_pan[1]);
    try std.testing.expectEqual(@as(u8, 100 | 128), m2.chan_pan[2]);
    try std.testing.expectEqual(@as(u8, 17), m2.chan_vol[3]);
    // the reload is still editable — the buffers came back at capacity
    try std.testing.expect(m2.ordersCanGrow());
    try std.testing.expectEqual(itf.PATTERNS_MAX, m2.patterns.len);
}

test "appendSample round-trips imported PCM (mono + stereo)" {
    const gpa = std.testing.allocator;
    const m1 = try itf.Module.createEmpty(gpa, "untitled");
    defer m1.deinit();
    const mono = [_]i16{ 0, 1000, -1000, 32767, -32768, 12345 };
    const stereo = [_]i16{ 100, -100, 200, -200 }; // L R L R
    try std.testing.expectEqual(@as(u8, 1), try m1.appendSample("kick", "kick.wav", 44100, 1, &mono));
    try std.testing.expectEqual(@as(u8, 2), try m1.appendSample("pad", "pad.wav", 22050, 2, &stereo));
    const bytes = try write(gpa, m1);
    defer gpa.free(bytes);
    const m2 = try loader.load(gpa, bytes);
    defer m2.deinit();
    try expectModulesEqual(m1, m2);
    try std.testing.expectEqual(@as(u32, 44100), m2.samples[0].c5speed);
    try std.testing.expectEqualSlices(i16, &mono, m2.samples[0].data);
    try std.testing.expectEqual(@as(u8, 2), m2.samples[1].channels);
    try std.testing.expectEqualSlices(i16, &stereo, m2.samples[1].data);
}

test "importSample carries a foreign sample WHOLE, and the file keeps it" {
    // THE IMPORT's sample primitive (V.3, and V.4's building block):
    // a sample references nothing, so "the whole of it" is the bar —
    // and the file has to still hold it after a save/load round trip,
    // or the import only worked until you closed the tracker.
    const gpa = std.testing.allocator;
    const src_bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/inst/autovib.it", 16 << 20);
    defer gpa.free(src_bytes);
    const src = try loader.load(gpa, src_bytes);
    defer src.deinit();
    const from = &src.samples[0]; // "wobbletone": looped, auto-vibrato'd
    try std.testing.expect(from.flags.loop and from.vib_depth > 0);

    const dst = try itf.Module.createEmpty(gpa, "untitled");
    defer dst.deinit();
    try std.testing.expectEqual(@as(u8, 1), try dst.importSample(from));
    const got = &dst.samples[0];

    // every self-contained field, by value ...
    try std.testing.expectEqualStrings(from.name, got.name);
    try std.testing.expectEqualStrings(from.filename, got.filename);
    try std.testing.expectEqual(from.c5speed, got.c5speed);
    try std.testing.expectEqual(from.length, got.length);
    try std.testing.expectEqual(from.vol, got.vol);
    try std.testing.expectEqual(from.global_vol, got.global_vol);
    try std.testing.expectEqual(from.default_pan, got.default_pan);
    try std.testing.expectEqual(from.loop_begin, got.loop_begin);
    try std.testing.expectEqual(from.loop_end, got.loop_end);
    try std.testing.expectEqual(from.sus_begin, got.sus_begin);
    try std.testing.expectEqual(from.sus_end, got.sus_end);
    try std.testing.expectEqual(from.vib_speed, got.vib_speed);
    try std.testing.expectEqual(from.vib_depth, got.vib_depth);
    try std.testing.expectEqual(from.vib_rate, got.vib_rate);
    try std.testing.expectEqual(from.vib_type, got.vib_type);
    try std.testing.expectEqual(from.channels, got.channels);
    try std.testing.expectEqual(from.flags, got.flags);
    try std.testing.expectEqualSlices(i16, from.data, got.data);
    // ... and the strings and the PCM are OURS: the source module is
    // about to be freed by the picker's ESC (the lifetime rule)
    try std.testing.expect(got.name.ptr != from.name.ptr);
    try std.testing.expect(got.data.ptr != from.data.ptr);

    // the file keeps it
    const out = try write(gpa, dst);
    defer gpa.free(out);
    const back = try loader.load(gpa, out);
    defer back.deinit();
    const r = &back.samples[0];
    try std.testing.expectEqualStrings(from.name, r.name);
    try std.testing.expectEqual(from.c5speed, r.c5speed);
    try std.testing.expectEqual(from.loop_begin, r.loop_begin);
    try std.testing.expectEqual(from.loop_end, r.loop_end);
    try std.testing.expectEqual(from.vib_depth, r.vib_depth);
    try std.testing.expectEqual(from.vib_speed, r.vib_speed);
    try std.testing.expect(r.flags.loop);
    try std.testing.expectEqualSlices(i16, from.data, r.data);
}

test "M27: an add fills THE FIRST BLANK SLOT, and $FF of them is the rail" {
    const gpa = std.testing.allocator;
    const m = try itf.Module.createEmpty(gpa, "full");
    defer m.deinit();
    const pcm = [_]i16{ 1, 2, 3, 4 };
    try std.testing.expectEqual(itf.SAMPLES_MAX, m.samples.len); // every slot exists

    // an add lands in the LOWEST empty slot, never "at the end"
    try std.testing.expectEqual(@as(u8, 1), try m.appendSample("a", "", 8363, 1, &pcm));
    try std.testing.expectEqual(@as(u8, 2), try m.appendSample("b", "", 8363, 1, &pcm));
    try m.clearSample(0);
    try std.testing.expectEqual(@as(u8, 1), try m.appendSample("c", "", 8363, 1, &pcm));
    // ... and CLEAR left slot 2 exactly where it was: no renumbering
    try std.testing.expectEqualStrings("b", m.samples[1].name);

    var i: usize = 0;
    while (i < itf.SAMPLES_MAX) : (i += 1) {
        if (m.samples[i].isBlank()) _ = try m.appendSample("x", "x.wav", 8363, 1, &pcm);
    }
    // full means every ADDRESS is taken — a refusal, not a warning
    try std.testing.expectError(error.TooManySamples, m.importSample(&m.samples[0]));
    try std.testing.expectError(error.TooManySamples, m.duplicateSample(0));
    try std.testing.expectEqual(itf.SAMPLES_MAX, m.samples.len);
    try std.testing.expectEqual(itf.SAMPLES_MAX, m.sampleCount());
}

test "written files carry our version stamp and stay loadable" {
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "gallery/it/pxf_squarevox.it", 16 << 20);
    defer gpa.free(bytes);
    const m1 = try loader.load(gpa, bytes);
    defer m1.deinit();
    // OpenMPT 1.23 wrote it, with 8-bit samples: there is something to change
    try std.testing.expect(m1.cwtv != CWTV);
    try std.testing.expect(!m1.samples[0].flags.bits16 and m1.samples[0].data.len > 0);
    const b2 = try write(gpa, m1);
    defer gpa.free(b2);
    const m2 = try loader.load(gpa, b2);
    defer m2.deinit();
    try std.testing.expectEqual(CWTV, m2.cwtv);
    try std.testing.expectEqual(CMWT, m2.cmwt);
    // 16-bit normalization: every data-carrying sample is bits16 now
    for (m2.samples) |s| {
        if (s.data.len > 0) try std.testing.expect(s.flags.bits16);
    }
}
