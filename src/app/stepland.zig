//! WHAT A STEP WRITES (XXXIV.2d3) — the document's half of undo, for every
//! thing that has a line of steps: a phrase, an IT pattern, an instrument
//! slot, the chord table, the order lists of both kinds.
//!
//! THE RULE the whole of it stands on: **all that is ever done to a thing is
//! in ITS line, in order.** Then the last step always fits what is there, and
//! `^Z` never puts an old thing over newer work. So every road that writes
//! one of them goes through here, or through `swland.zig` (a SID instrument
//! and its chord), or says `Store.unrecorded`.
//!
//! - `put` writes one side of a record back.
//! - The VERBS write the song and record it: a typed cell, a block, a length,
//!   CLEAR ALL, CLEAR and CLEAR+NOTES, and `Slots` for whatever fills a slot.
//!   A verb over several things makes ONE linked gesture (`Store.take`).
//!
//! An IT pattern's snapshot is a POINTER into the module's arena, which never
//! frees. That holds only while every change of the pointer has a record of
//! its own, the slot's first keystroke included (`typeCell`): the buffer a
//! snapshot names is then written to only by steps that stand between.
//!
//! Movy-free over a `*Song` and a `*Store`, so the tests below drive the code
//! the session runs and not a copy of it. The caller owns the gate
//! (`needsGate`) and the screen.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const itf = duet.it.format;
const swmod = duet.sid.swmod;
const swinst = duet.sid.swinst;
const dustm = duet.sid.dust;
const duskm = duet.sid.dusk;
const sidrig = duet.sid.rig;
const Song = duet.song.Song;
const undo = @import("undo.zig");
const swland = @import("swland.zig");
const seqland = @import("seqland.zig");
const savereport = @import("ui/savereport.zig");
const songview = @import("ui/songview.zig");
const smpedit = @import("ui/smpedit.zig");
const insedit = @import("ui/insedit.zig");
const envedit = @import("ui/envedit.zig");
const dustedit = @import("ui/dustedit.zig");
const duskedit = @import("ui/duskedit.zig");

const Store = undo.Store;
const Kind = undo.RackKind;

// ------------------------------------------------------- the store functions

/// THE ONE PLACE A PATTERN CELL IS STORED. Support bytes land FIRST
/// and the note byte LAST: the audio thread reads pattern memory live
/// (no locks by design), so a torn cell can only ever be the OLD note
/// with new support bytes — never a new note missing them.
///
/// It is a function so that UNDO restores through it too (session 23).
/// An undo that writes state less carefully than the edit that made it
/// is a new class of bug; one function is how that stays impossible.
pub fn writeCell(pat: *itf.Pattern, row: usize, chan: usize, c: itf.Cell) void {
    const cp = &pat.cells[row * itf.MAX_CHANNELS + chan];
    cp.ins = c.ins;
    cp.volcmd = c.volcmd;
    cp.volparam = c.volparam;
    cp.fx = c.fx;
    cp.fxparam = c.fxparam;
    cp.note = c.note;
}

/// The same discipline for an SWM row (fixed 4-byte structs the audio
/// thread reads live): support bytes first, note byte LAST.
pub fn writeSwRow(pat: *swmod.Pattern, row: usize, r: swmod.Row) void {
    const cp = &pat.rows_data[row];
    cp.ins = r.ins;
    cp.fx = r.fx;
    cp.val = r.val;
    cp.note = r.note;
}

/// An SWM pattern's rows as an undo blob: 4 explicit bytes a row (an
/// auto struct's layout is not a serialization format).
pub fn packSwRows(rows: []const swmod.Row, buf: *[swmod.ROWS_CAP * 4]u8) []const u8 {
    // `usize` said out loud: `@min` with a small constant answers in the
    // smallest type that holds it, a u8 here, and `n * 4` wrapped from 64
    // rows on - an empty blob, and a ^Z that restored nothing (s182)
    const n: usize = @min(rows.len, swmod.ROWS_CAP);
    for (rows[0..n], 0..) |r, i| {
        buf[i * 4 + 0] = r.note;
        buf[i * 4 + 1] = r.ins;
        buf[i * 4 + 2] = r.fx;
        buf[i * 4 + 3] = r.val;
    }
    return buf[0 .. n * 4];
}

pub fn unpackSwRows(bytes: []const u8, out: *[swmod.ROWS_CAP]swmod.Row) ?[]const swmod.Row {
    if (bytes.len % 4 != 0) return null;
    const n = bytes.len / 4;
    if (n == 0 or n > swmod.ROWS_CAP) return null;
    for (0..n) |i| out[i] = .{
        .note = bytes[i * 4 + 0],
        .ins = bytes[i * 4 + 1],
        .fx = bytes[i * 4 + 2],
        .val = bytes[i * 4 + 3],
    };
    return out[0..n];
}

pub fn dustTableRestore(p: *dustm.Patch, tb: dustm.Table, img: []const u8) void {
    const clock = std.mem.asBytes(p.clockOf(tb));
    const steps: []u8 = switch (tb) {
        .wave => std.mem.sliceAsBytes(p.wave[0..]),
        .pitch => std.mem.sliceAsBytes(p.pitch[0..]),
        .pulse => std.mem.sliceAsBytes(p.pulse[0..]),
        .filter => std.mem.sliceAsBytes(p.filter[0..]),
    };
    if (img.len != clock.len + steps.len) return;
    @memcpy(clock, img[0..clock.len]);
    @memcpy(steps, img[clock.len..]);
}

pub fn dustStepRestore(p: *dustm.Patch, tb: dustm.Table, row: u8, img: []const u8) void {
    if (row >= dustm.TABLE_LEN) return;
    const dst: []u8 = switch (tb) {
        .wave => std.mem.asBytes(&p.wave[row]),
        .pitch => std.mem.asBytes(&p.pitch[row]),
        .pulse => std.mem.asBytes(&p.pulse[row]),
        .filter => std.mem.asBytes(&p.filter[row]),
    };
    if (img.len != dst.len) return;
    @memcpy(dst, img);
}

pub fn duskTableRestore(p: *duskm.Patch, tb: duskm.Table, img: []const u8) void {
    const clock = std.mem.asBytes(p.clockOf(tb));
    const steps: []u8 = switch (tb) {
        .morph => std.mem.sliceAsBytes(p.morph_steps[0..]),
        .pitch => std.mem.sliceAsBytes(p.pitch_steps[0..]),
        .filter => std.mem.sliceAsBytes(p.filter_steps[0..]),
    };
    if (img.len != clock.len + steps.len) return;
    @memcpy(clock, img[0..clock.len]);
    @memcpy(steps, img[clock.len..]);
}

pub fn duskStepRestore(p: *duskm.Patch, tb: duskm.Table, row: u8, img: []const u8) void {
    if (row >= duskm.TABLE_LEN) return;
    const dst: []u8 = switch (tb) {
        .morph => std.mem.asBytes(&p.morph_steps[row]),
        .pitch => std.mem.asBytes(&p.pitch_steps[row]),
        .filter => std.mem.asBytes(&p.filter_steps[row]),
    };
    if (img.len != dst.len) return;
    @memcpy(dst, img);
}

// --------------------------------------------------------------------- slots

/// A slot's instrument, S## or W##.
fn insOf(s: *Song, bank: undo.Bank, at: usize) ?*swinst.SwInstrument {
    const list = switch (bank) {
        .pool => s.swi_pool.insts,
        .swm => (s.sw_module orelse return null).instruments,
    };
    return if (at < list.len) &list[at] else null;
}

/// What stands in the slot, packed as one side of a record. The caller frees.
pub fn packSlot(gpa: std.mem.Allocator, s: *Song, kind: Kind, at: usize) error{ OutOfMemory, BadSlot }![]u8 {
    var d = undo.RackDel{ .kind = kind, .at = @intCast(at) };
    switch (kind) {
        .sample => {
            const m = s.module orelse return error.BadSlot;
            if (at >= m.samples.len) return error.BadSlot;
            d.name = m.samples[at].name;
            d.obj = std.mem.asBytes(&m.samples[at]);
        },
        .instrument => {
            const m = s.module orelse return error.BadSlot;
            if (at >= m.instruments.len) return error.BadSlot;
            d.name = m.instruments[at].name;
            d.obj = std.mem.asBytes(&m.instruments[at]);
        },
        .swi, .swm_inst => {
            const ins = insOf(s, if (kind == .swi) .pool else .swm, at) orelse return error.BadSlot;
            // the name the LIST shows (the instrument's own), not the pool's
            // origin label — that one rides along for the restore
            d.name = ins.nameTrim();
            d.obj = std.mem.asBytes(ins);
            if (kind == .swi) d.file = s.swi_pool.names[at];
        },
        .dust => {
            if (at >= dustm.PATCHES) return error.BadSlot;
            d.name = s.dust_bank[at].nameTrim();
            d.obj = std.mem.asBytes(&s.dust_bank[at]);
        },
        .dusk => {
            if (at >= duskm.PATCHES) return error.BadSlot;
            d.name = s.dusk_bank[at].nameTrim();
            d.obj = std.mem.asBytes(&s.dusk_bank[at]);
        },
    }
    return d.pack(gpa);
}

/// ... and back into it, verbatim. Nobody renders. False = it did not fit
/// there, or no memory for its label.
fn putSlot(s: *Song, d: *const undo.RackDel) bool {
    switch (d.kind) {
        .sample => {
            const m = s.module orelse return false;
            if (d.obj.len != @sizeOf(itf.Sample)) return false;
            m.setSample(d.at, std.mem.bytesToValue(itf.Sample, d.obj[0..@sizeOf(itf.Sample)])) catch return false;
        },
        .instrument => {
            const m = s.module orelse return false;
            if (d.obj.len != @sizeOf(itf.Instrument)) return false;
            m.setInstrument(d.at, std.mem.bytesToValue(itf.Instrument, d.obj[0..@sizeOf(itf.Instrument)])) catch return false;
        },
        .swi, .swm_inst => return swland.restore(s.gpa, s, d),
        .dust => {
            if (d.obj.len != @sizeOf(dustm.Patch) or d.at >= dustm.PATCHES) return false;
            @memcpy(std.mem.asBytes(&s.dust_bank[d.at]), d.obj);
        },
        .dusk => {
            if (d.obj.len != @sizeOf(duskm.Patch) or d.at >= duskm.PATCHES) return false;
            @memcpy(std.mem.asBytes(&s.dusk_bank[d.at]), d.obj);
        },
    }
    return true;
}

/// THE SLOT GOES BACK TO BLANK and stays where it is (THE SLOT LAW, M27), so
/// every typed number in the song still means what it meant. A patch slot is
/// never empty: its blank is the default patch (s123).
fn blankSlot(s: *Song, kind: Kind, at: usize) void {
    switch (kind) {
        .sample => if (s.module) |m| m.clearSample(at) catch {},
        .instrument => if (s.module) |m| m.clearInstrument(at) catch {},
        .swi => s.swi_pool.clear(s.gpa, at),
        .swm_inst => if (insOf(s, .swm, at)) |ins| {
            ins.* = swinst.blankInstrument();
        },
        .dust => if (at < dustm.PATCHES) {
            s.dust_bank[at] = dustm.defaultPatch();
        },
        .dusk => if (at < duskm.PATCHES) {
            s.dusk_bank[at] = duskm.defaultPatch();
        },
    }
}

/// WHATEVER FILLS SLOTS — a load, a paste, an import, a duplicate, a bounce:
/// `keep` every slot before it is written, write them, `record`. One gesture,
/// in the order they were kept.
pub const Slots = struct {
    gpa: std.mem.Allocator,
    kept: std.ArrayList(Kept) = .{},

    const Kept = struct { kind: Kind, at: usize, was: []u8 };

    pub fn deinit(self: *Slots) void {
        for (self.kept.items) |k| self.gpa.free(k.was);
        self.kept.deinit(self.gpa);
    }

    pub fn keep(self: *Slots, s: *Song, kind: Kind, at: usize) !void {
        try self.kept.ensureUnusedCapacity(self.gpa, 1);
        self.kept.appendAssumeCapacity(.{ .kind = kind, .at = at, .was = try packSlot(self.gpa, s, kind, at) });
    }

    /// `what` is what the history calls it: `.rack_set`, `.rack_paste` ...
    /// No sticky `sess.dirty` beside it: the save point has it (II.4).
    pub fn record(self: *const Slots, s: *Song, store: *Store, what: undo.Addr, run: u64) void {
        store.closeRun();
        store.beginGesture(.rack);
        for (self.kept.items) |k| {
            const scope = undo.slotScope(k.kind, k.at);
            const now = packSlot(self.gpa, s, k.kind, k.at) catch {
                store.unrecorded(scope);
                continue;
            };
            defer self.gpa.free(now);
            store.push(scope, what, .{ .blob = k.was }, .{ .blob = now }, run);
        }
        store.endGroup();
        store.closeRun();
    }

    /// The landing failed half way: every slot as it was, and no record.
    pub fn giveBack(self: *const Slots, s: *Song) void {
        for (self.kept.items) |k| {
            const d = undo.RackDel.unpack(k.was).?;
            _ = putSlot(s, &d);
        }
    }
};

// ----------------------------------------------------------- one record, back

/// Does this module write the scope's records?
pub fn owns(scope: undo.Scope) bool {
    return switch (scope) {
        .it_pattern, .swm_pattern, .swi, .sample, .it_instrument, .dust, .dusk, .synth, .swm_chords, .orders, .swm_seq, .swm_rows => true,
        else => false,
    };
}

/// Does the write move something the audio thread walks — a pattern's cells or
/// its length, a slot, a sample's PCM? Then the callback stays out for it
/// (main.zig's `Edit`). An IT pattern that keeps its length and only gets its
/// first cells (`Module.materializePattern`), or becomes a DUPLICATE AS NEW, is
/// one pointer, and that swap needs no gate.
pub fn needsGate(rec: *const undo.Record) bool {
    return switch (rec.addr) {
        .pat_len, .pat_dup => rec.before.pat_geo.rows != rec.after.pat_geo.rows,
        .rack_del, .rack_set, .rack_paste, .rack_import, .rack_dup, .rack_new, .rack_move, .synth_patch, .pat_clear, .pat_block, .smp_data => true,
        else => false,
    };
}

/// The two slots of a MOVE TO that is taken back or done again; null = the step
/// is something else.
pub fn movedBy(step: undo.Take) ?duet.Engine.Moved {
    var it = step;
    var out: ?duet.Engine.Moved = null;
    var cells = false;
    while (it.next()) |x| {
        if (x.scope == .it_pattern or x.scope == .swm_pattern) cells = true;
        if (out == null and x.rec.addr == .rack_move) out = .{
            .list = listOf(undo.RackDel.unpack(x.rec.before.blob).?.kind),
            .a = @intCast(x.rec.addr.rack_move.from),
            .b = @intCast(x.rec.addr.rack_move.to),
            .cells = false,
        };
    }
    if (out) |*m| m.cells = cells;
    return out;
}

pub fn listOf(kind: undo.RackKind) @FieldType(duet.Engine.Moved, "list") {
    return switch (kind) {
        inline else => |k| @field(@FieldType(duet.Engine.Moved, "list"), @tagName(k)),
    };
}

/// One side of a record, into the song, through the SAME stores the editors
/// use. False = it could not be written: the line no longer fits.
pub fn put(s: *Song, scope: undo.Scope, rec: *const undo.Record, dir: undo.Dir) bool {
    const v = if (dir == .undo) rec.before else rec.after;
    switch (rec.addr) {
        // a clear has nothing on the far side
        .rack_del => {
            const d = undo.RackDel.unpack(rec.before.blob) orelse return false;
            if (dir == .undo) return putSlot(s, &d);
            blankSlot(s, d.kind, d.at);
            return true;
        },
        // everything that fills a slot has a slot on each side
        .rack_set, .rack_paste, .rack_import, .rack_dup, .rack_new, .rack_move => {
            const d = undo.RackDel.unpack(v.blob) orelse return false;
            return putSlot(s, &d);
        },
        else => {},
    }
    switch (scope) {
        .orders => return putOrders(s, rec.addr, v),
        .it_pattern => |p| return putCells(s, p, rec.addr, v),
        .swm_pattern => |p| return putRows(s, p, rec.addr, v),
        .swi => |at| {
            const ins = insOf(s, at.bank, at.idx) orelse return false;
            switch (rec.addr) {
                // one byte is one store — the audio thread can only read
                // the old value or the new one
                .ins_byte => |off| {
                    if (off >= swinst.MAX_SIZE) return false;
                    ins.data[off] = v.byte;
                },
                // the whole value, the way a structural edit publishes
                // it: worst case one frame of a shifted table, which is
                // what SID-Wizard's own editor does under its IRQ player
                .ins_whole => {
                    if (v.blob.len != @sizeOf(swinst.SwInstrument)) return false;
                    @memcpy(std.mem.asBytes(ins), v.blob);
                },
                else => return false,
            }
        },
        .sample => |i| {
            const m = s.module orelse return false;
            if (i >= m.samples.len) return false;
            const smp = &m.samples[i];
            switch (rec.addr) {
                .smp_field => |f| {
                    if (f >= @typeInfo(smpedit.Field).@"enum".fields.len) return false;
                    smpedit.store(smp, @enumFromInt(f), v.word);
                },
                // a restored name needs bytes that outlive the record
                .smp_name => smp.name = m.arena.allocator().dupe(u8, v.blob) catch return false,
                // M40: the whole struct back, verbatim — the blob's
                // name/PCM pointers aim into the arena, which never frees
                .smp_data => {
                    if (v.blob.len != @sizeOf(itf.Sample)) return false;
                    @memcpy(std.mem.asBytes(smp), v.blob);
                },
                else => return false,
            }
        },
        .it_instrument => |i| {
            const m = s.module orelse return false;
            if (i >= m.instruments.len) return false;
            const ins = &m.instruments[i];
            switch (rec.addr) {
                .ii_field => |f| {
                    if (f >= @typeInfo(insedit.Field).@"enum".fields.len) return false;
                    insedit.store(ins, @enumFromInt(f), @bitCast(v.word));
                },
                .ii_name => ins.name = m.arena.allocator().dupe(u8, v.blob) catch return false,
                .ii_map => |row| {
                    if (row >= ins.note_map.len) return false;
                    ins.note_map[row] = .{
                        .note = @intCast(@min(v.word >> 8, 119)),
                        .sample = @intCast(v.word & 0xFF),
                    };
                },
                .ii_map_all => {
                    if (v.blob.len != @sizeOf(@TypeOf(ins.note_map))) return false;
                    @memcpy(std.mem.sliceAsBytes(ins.note_map[0..]), v.blob);
                },
                .ii_env => |which| {
                    const env = itf.Envelope.unpack(v.blob) orelse return false;
                    // the same ordered live-store path the edit used
                    envedit.storeSafe(switch (which) {
                        0 => &ins.vol_env,
                        1 => &ins.pan_env,
                        2 => &ins.pitch_env,
                        else => return false,
                    }, env);
                },
                else => return false,
            }
        },
        .dust => |i| {
            if (i >= dustm.PATCHES) return false;
            return putDust(&s.dust_bank[i], rec.addr, v);
        },
        .dusk => |i| {
            if (i >= duskm.PATCHES) return false;
            return putDusk(&s.dusk_bank[i], rec.addr, v);
        },
        .synth => |x| {
            if (rec.addr != .synth_patch) return false;
            (synthPatch(s, x.bank == .dusk, x.slot) orelse return false).* = v.byte;
        },
        .swm_chords => {
            if (rec.addr != .chords_all) return false;
            return swland.setChords(s, v.blob);
        },
        // a whole list both ways, through the store the editor uses (`setSeq`:
        // grow payload first, shrink length first), so the tune may play on
        .swm_seq => |q| {
            const sm = s.sw_module orelse return false;
            return rec.addr == .seq_all and sm.setSeq(@as(usize, q.sub) * sm.tracks() + q.trk, v.blob);
        },
        .swm_rows => |sub| {
            const sm = s.sw_module orelse return false;
            return rec.addr == .seq_row and seqland.putRow(sm, sub, v.blob);
        },
        else => return false,
    }
    return true;
}

/// THE ORDER LIST. A value edit is one byte; a structural op is the whole
/// list, because an insert moves every byte after the cursor. Both write
/// through the module's own helpers, so the buffer never moves and the
/// transport can be mid-song throughout.
fn putOrders(s: *Song, addr: undo.Addr, v: undo.Value) bool {
    const m = s.module orelse return false;
    switch (addr) {
        .order => |i| {
            if (i >= m.orders.len) return false;
            m.orders[i] = v.byte;
        },
        .orders_all => return m.setOrders(v.blob),
        else => return false,
    }
    return true;
}

fn putCells(s: *Song, p: usize, addr: undo.Addr, v: undo.Value) bool {
    const m = s.module orelse return false;
    if (p >= m.patterns.len) return false;
    const pat = &m.patterns[p];
    switch (addr) {
        .cell => |c| {
            if (!pat.live() or c.row >= pat.rows or c.chan >= itf.MAX_CHANNELS) return false;
            writeCell(pat, c.row, c.chan, v.cell);
        },
        // THE SNAPSHOT CLASS (II.2): the arena still holds the cells, so a
        // whole pattern goes back as two words
        .pat_len, .pat_block, .pat_clear, .pat_dup => {
            const g = v.pat_geo;
            if (g.rows == 0 or g.cells.len < @as(usize, g.rows) * itf.MAX_CHANNELS) return false;
            pat.* = .{ .rows = g.rows, .cells = g.cells };
        },
        else => return false,
    }
    return true;
}

fn putRows(s: *Song, p: usize, addr: undo.Addr, v: undo.Value) bool {
    const sm = s.sw_module orelse return false;
    // a copy goes back to the phrase nobody had typed in
    if (addr == .sw_pat_dup and v == .word) return sm.releasePattern(p, v.word);
    if (p >= sm.patterns.len or !sm.materializePattern(p)) return false;
    const pat = &sm.patterns[p];
    switch (addr) {
        .swrow => |row| {
            if (row >= pat.len()) return false;
            writeSwRow(pat, row, v.swrow);
        },
        .swm_pat_len, .sw_pat_clear, .sw_block, .sw_pat_dup => {
            var buf: [swmod.ROWS_CAP]swmod.Row = undefined;
            const rows = unpackSwRows(v.blob, &buf) orelse return false;
            // the transport may be playing this phrase: a block never
            // resizes one, so its rows go back one at a time
            if (addr != .sw_block or rows.len != pat.len()) return sm.setPatternRows(p, rows);
            for (rows, 0..) |r, i| writeSwRow(pat, i, r);
        },
        else => return false,
    }
    return true;
}

fn putBytes(dst: []u8, v: undo.Value) bool {
    if (v.blob.len != dst.len) return false;
    @memcpy(dst, v.blob);
    return true;
}

/// DUST (XIII.b): every class goes back through the SAME store the edit
/// used, into the LIVE patch the audio thread reads.
fn putDust(patch: *dustm.Patch, addr: undo.Addr, v: undo.Value) bool {
    switch (addr) {
        .du_field => |f| {
            if (f >= @typeInfo(dustedit.Field).@"enum".fields.len) return false;
            dustedit.store(patch, @enumFromInt(f), @bitCast(v.word));
        },
        .du_rate => dustedit.store(patch, .grain_hz, @bitCast(v.word)),
        .du_name => patch.setName(v.blob),
        .du_clock => |tb| return tb < dustm.TABLES and
            putBytes(std.mem.asBytes(patch.clockOf(@enumFromInt(@as(u2, @intCast(tb))))), v),
        .du_step => |sp| {
            if (sp.tab >= dustm.TABLES) return false;
            dustStepRestore(patch, @enumFromInt(@as(u2, @intCast(sp.tab))), sp.row, v.blob);
        },
        .du_table => |tb| {
            if (tb >= dustm.TABLES) return false;
            dustTableRestore(patch, @enumFromInt(@as(u2, @intCast(tb))), v.blob);
        },
        .du_lfo => |i| return i < dustm.LFOS and putBytes(std.mem.asBytes(&patch.lfos[i]), v),
        .du_env => |i| return i < dustm.MOD_ENVS and putBytes(std.mem.asBytes(&patch.mod_envs[i]), v),
        .du_route => |i| return i < dustm.MOD_ROUTES and putBytes(std.mem.asBytes(&patch.routes[i]), v),
        .du_bind => |i| return i < dustedit.MACRO_ROWS and putBytes(std.mem.asBytes(dustedit.bindOf(patch, i)), v),
        .du_fm => return putBytes(std.mem.asBytes(&patch.fm), v),
        else => return false,
    }
    return true;
}

/// ... and DUSK (XIV), the same shape one bank over: the `du_*` classes are
/// SCOPE-RELATIVE, so a `du_field` ordinal here is a `duskedit.Field`.
fn putDusk(patch: *duskm.Patch, addr: undo.Addr, v: undo.Value) bool {
    switch (addr) {
        .du_field => |f| {
            if (f >= @typeInfo(duskedit.Field).@"enum".fields.len) return false;
            duskedit.store(patch, @enumFromInt(f), @bitCast(v.word));
        },
        .du_name => patch.setName(v.blob),
        // the tag is u2, NOT u1: XIV.c's third table outgrew the narrower
        // cast and a FILTER-table `^Z` would have been illegal behaviour
        .du_clock => |tb| return tb < duskm.TABLES and
            putBytes(std.mem.asBytes(patch.clockOf(@enumFromInt(@as(u2, @intCast(tb))))), v),
        .du_step => |sp| {
            if (sp.tab >= duskm.TABLES) return false;
            duskStepRestore(patch, @enumFromInt(@as(u2, @intCast(sp.tab))), sp.row, v.blob);
        },
        .du_table => |tb| {
            if (tb >= duskm.TABLES) return false;
            duskTableRestore(patch, @enumFromInt(@as(u2, @intCast(tb))), v.blob);
        },
        .du_lfo => |i| return i < duskm.LFOS and putBytes(std.mem.asBytes(&patch.lfos[i]), v),
        .du_env => |i| return i < duskm.MOD_ENVS and putBytes(std.mem.asBytes(&patch.mod_envs[i]), v),
        .du_route => |i| return i < duskm.MOD_ROUTES and putBytes(std.mem.asBytes(&patch.routes[i]), v),
        .du_bind => |i| return i < duskedit.MACRO_ROWS and putBytes(std.mem.asBytes(duskedit.bindOf(patch, i)), v),
        else => return false,
    }
    return true;
}

/// A whole step, in its order. False = a part could not be written (no
/// memory); that thing's line is gone then, and the song counts as unsaved.
pub fn putAll(s: *Song, store: *Store, step: undo.Take) bool {
    var it = step;
    while (it.next()) |x| if (!put(s, x.scope, x.rec, step.dir)) store.doubt(x.scope);
    return store.dropDoubted() == 0;
}

// --------------------------------------------------------------- the grid

/// One typed cell. The first keystroke in a slot PAYS FOR IT (M27: until then
/// it borrows the shared silence), and the cells it got are a part of the
/// step: taken back, the slot is untouched again, and the file does not count
/// one pattern more than it did.
pub fn typeCell(s: *Song, store: *Store, p: usize, row: usize, chan: usize, cell: itf.Cell, run: u64) !void {
    const m = s.module.?;
    const pat = &m.patterns[p];
    const was = pat.*;
    try m.materializePattern(p);
    const scope = undo.Scope{ .it_pattern = @intCast(p) };
    const born = !was.live();
    if (born) {
        store.closeRun();
        store.beginGroup();
        store.push(scope, .pat_len, geoOf(was), geoOf(pat.*), run);
    }
    const before = pat.at(row, chan);
    writeCell(pat, row, chan, cell);
    store.push(scope, .{ .cell = .{ .row = @intCast(row), .chan = @intCast(chan) } }, .{ .cell = before }, .{ .cell = cell }, run);
    if (born) store.endGroup();
}

/// ... and one typed row of a phrase, inside its length.
pub fn typeRow(s: *Song, store: *Store, p: usize, row: usize, r: swmod.Row, run: u64) !void {
    const sm = s.sw_module.?;
    if (!sm.materializePattern(p)) return error.OutOfMemory;
    const pat = &sm.patterns[p];
    const before = pat.rows_data[row];
    writeSwRow(pat, row, r);
    store.push(.{ .swm_pattern = @intCast(p) }, .{ .swrow = @intCast(row) }, .{ .swrow = before }, .{ .swrow = r }, run);
}

fn geoOf(pat: itf.Pattern) undo.Value {
    return .{ .pat_geo = .{ .rows = pat.rows, .cells = pat.cells } };
}

/// A block verb on an IT pattern: `cells` (the module arena's, as many as
/// there are) become the pattern. SAME LENGTH as the block they replace, so
/// the publish is a pointer swap the audio thread cannot read into trouble
/// (the reason no block verb may resize). False = the verb changed nothing,
/// and owes no record.
pub fn blockCells(s: *Song, store: *Store, p: usize, cells: []itf.Cell, op: undo.BlockOp, run: u64) bool {
    const pat = &s.module.?.patterns[p];
    if (std.mem.eql(u8, std.mem.sliceAsBytes(cells), std.mem.sliceAsBytes(pat.cells))) return false;
    const was = pat.*;
    pat.* = .{ .rows = was.rows, .cells = cells };
    store.closeRun(); // its own gesture, both sides
    store.push(.{ .it_pattern = @intCast(p) }, .{ .pat_block = .{ .pat = @intCast(p), .op = op } }, geoOf(was), geoOf(pat.*), run);
    store.closeRun();
    return true;
}

/// ... and on one phrase. The caller holds the gesture open over all of them.
/// The rows go in one at a time through the store every SW edit uses, because
/// the transport may be reading this phrase while we write it.
pub fn blockRows(s: *Song, store: *Store, p: usize, rows: []const swmod.Row, op: undo.BlockOp, run: u64) bool {
    const pat = &s.sw_module.?.patterns[p];
    const n = @min(rows.len, pat.len());
    for (rows[0..n], pat.rows_data[0..n]) |a, b| {
        if (!std.meta.eql(a, b)) break;
    } else return false;
    var bbuf: [swmod.ROWS_CAP * 4]u8 = undefined;
    var abuf: [swmod.ROWS_CAP * 4]u8 = undefined;
    const before = packSwRows(pat.rows_data, &bbuf);
    for (rows[0..n], 0..) |r, i| writeSwRow(pat, i, r);
    const after = packSwRows(pat.rows_data, &abuf);
    store.push(.{ .swm_pattern = @intCast(p) }, .{ .sw_block = .{ .pat = @intCast(p), .op = op } }, .{ .blob = before }, .{ .blob = after }, run);
    return true;
}

/// A pattern's length. Nobody renders. False = it has it already, or no memory.
pub fn lengthCells(s: *Song, store: *Store, p: usize, rows: u16, run: u64) bool {
    const m = s.module.?;
    const was = m.patterns[p];
    m.resizePattern(p, rows) catch return false;
    if (m.patterns[p].rows == was.rows) return false;
    // its own gesture both ways: the popup does not move the
    // cursor, so without the closeRun pair two resizes would fold
    store.closeRun();
    store.push(.{ .it_pattern = @intCast(p) }, .pat_len, geoOf(was), geoOf(m.patterns[p]), run);
    store.closeRun();
    return true;
}

/// A phrase's, live. The record carries the whole row payload, because a
/// shrink drops rows the undo must bring back. False = a foreign size.
pub fn lengthRows(s: *Song, store: *Store, p: usize, rows: usize, run: u64) bool {
    const sm = s.sw_module.?;
    var bbuf: [swmod.ROWS_CAP * 4]u8 = undefined;
    var abuf: [swmod.ROWS_CAP * 4]u8 = undefined;
    const before = packSwRows(sm.patterns[p].rows_data, &bbuf);
    if (!sm.setPatternLen(p, rows)) return false;
    const after = packSwRows(sm.patterns[p].rows_data, &abuf);
    store.closeRun();
    store.push(.{ .swm_pattern = @intCast(p) }, .swm_pat_len, .{ .blob = before }, .{ .blob = after }, run);
    store.closeRun();
    return true;
}

/// DUPLICATE AS NEW (XXXIV.5d): pattern `from`, all 64 channels and its
/// length, into the empty pattern `to`, and a position at `at` that plays it.
/// One gesture: the cells stand before the order list names them, and go back
/// after it has let go, so the song may play all the while (`needsGate`).
/// The slot gets cells of its own even when the original is empty, like a
/// first keystroke. False = no memory, or the list is full, and nothing moved.
pub fn duplicatePattern(s: *Song, store: *Store, from: usize, to: usize, at: usize, run: u64) bool {
    const m = s.module orelse return false;
    if (from >= m.patterns.len or to >= m.patterns.len or from == to or at > m.orders.len or !m.ordersCanGrow()) return false;
    const src = m.patterns[from];
    const was = m.patterns[to];
    const rows: u16 = if (src.rows == 0) 64 else src.rows;
    const cells = m.arena.allocator().alloc(itf.Cell, @as(usize, rows) * itf.MAX_CHANNELS) catch return false;
    @memset(cells, .{});
    const n = @min(cells.len, src.cells.len);
    @memcpy(cells[0..n], src.cells[0..n]);
    const before = s.gpa.dupe(u8, m.orders) catch return false;
    defer s.gpa.free(before);

    store.closeRun();
    store.beginGesture(.dup);
    defer store.closeRun();
    defer store.endGroup();
    m.patterns[to] = .{ .rows = rows, .cells = cells };
    store.push(.{ .it_pattern = @intCast(to) }, .{ .pat_dup = @intCast(from) }, geoOf(was), geoOf(m.patterns[to]), run);
    _ = m.insertOrder(at, @intCast(to));
    store.push(.orders, .orders_all, .{ .blob = before }, .{ .blob = m.orders }, run);
    return true;
}

/// CLEAR ALL (VIII.5): every pattern that holds content and that no order list
/// names, in one gesture. Nobody renders: a cleared IT pattern goes back to
/// THE SHARED SILENCE, which moves the pointer the audio thread walks.
/// Nothing is copied — its cells stay in the arena. Returns how many.
pub fn clearUnplaced(s: *Song, store: *Store, run: u64) usize {
    var n: usize = 0;
    store.closeRun();
    store.beginGesture(.clear_all);
    defer store.closeRun();
    defer store.endGroup();
    if (s.module) |m| for (m.patterns, 0..) |*pat, i| {
        if (!savereport.itUnplaced(m, i)) continue;
        const was = pat.*;
        pat.* = .{ .rows = 64, .cells = itf.emptyCells(64) };
        store.push(.{ .it_pattern = @intCast(i) }, .{ .pat_clear = @intCast(i) }, geoOf(was), geoOf(pat.*), run);
        n += 1;
    };
    if (s.sw_module) |sm| {
        const zero: [swmod.ROWS_CAP]swmod.Row = @splat(.{});
        const len: usize = @max(@as(usize, sm.header.default_pattern_len), 1);
        var bbuf: [swmod.ROWS_CAP * 4]u8 = undefined;
        var abuf: [swmod.ROWS_CAP * 4]u8 = undefined;
        for (0..sm.patterns.len) |i| {
            if (!savereport.swUnplaced(sm, i)) continue;
            const before = packSwRows(sm.patterns[i].rows_data, &bbuf);
            if (!sm.setPatternRows(i, zero[0..len])) continue;
            const after = packSwRows(sm.patterns[i].rows_data, &abuf);
            store.push(.{ .swm_pattern = @intCast(i) }, .{ .sw_pat_clear = @intCast(i) }, .{ .blob = before }, .{ .blob = after }, run);
            n += 1;
        }
    }
    return n;
}

// ------------------------------------------------------------ CLEAR, +NOTES

/// CLEAR, and m64's CLEAR+NOTES: the slot goes blank, and with `with_notes`
/// the WHOLE cell goes — note, volume and effect — wherever the slot was
/// used, and every key of an I## that played this sample lets go of it.
/// One gesture: the slot, then each pattern, then each I##. Nobody renders.
/// Returns how many notes and keys went; null = there is no such slot, or no
/// memory to remember it, and nothing has moved.
pub fn clearSlot(gpa: std.mem.Allocator, s: *Song, store: *Store, kind: Kind, at: usize, with_notes: bool, run: u64) ?usize {
    const was = packSlot(gpa, s, kind, at) catch return null;
    defer gpa.free(was);
    store.closeRun();
    store.beginGesture(.rack);
    defer store.closeRun();
    defer store.endGroup();
    blankSlot(s, kind, at);
    store.push(undo.slotScope(kind, at), .rack_del, .{ .blob = was }, .none, run);
    if (!with_notes) return 0;

    const gone: u8 = @intCast(at + 1);
    if (kind == .swm_inst) return clearRowsOf(s, store, gone, run);
    const m = s.module orelse return 0;
    // an SD column's ins byte says legato and small effects from $3F up
    var n = clearCellsOf(m, store, columnsOf(s, kind), if (kind == .swi) 0x3E else 0xFF, gone, run);
    if (kind != .sample) return n;
    for (m.instruments, 0..) |*ins, i| {
        const map = ins.note_map;
        var keys: usize = 0;
        for (&ins.note_map) |*e| if (e.sample == gone) {
            e.sample = 0;
            keys += 1;
        };
        if (keys == 0) continue;
        n += keys;
        store.push(
            .{ .it_instrument = @intCast(i) },
            .ii_map_all,
            .{ .blob = std.mem.sliceAsBytes(map[0..]) },
            .{ .blob = std.mem.sliceAsBytes(ins.note_map[0..]) },
            run,
        );
    }
    return n;
}

// ---------------------------------------------------------------- MOVE TO

/// MOVE TO (XXXIV.4): two slots change places, and what names one of them
/// inside the song names the other: an I##'s map and a K##'s wavetable for a
/// P##, the patch a synth slot plays for a D## and a K##. The patterns do only
/// `with_patterns`. One gesture: the two slots, what follows them, each
/// pattern. Nobody renders. An error = nothing has moved.
pub fn moveSlot(gpa: std.mem.Allocator, s: *Song, store: *Store, kind: Kind, from: usize, to: usize, with_patterns: bool, run: u64) error{ OutOfMemory, BadSlot }!void {
    if (from == to or @max(from, to) >= lastNumber(kind)) return error.BadSlot;
    const x: u8 = @intCast(from + 1);
    const y: u8 = @intCast(to + 1);

    // ---- ALL THE MEMORY FIRST: from here on nothing can fail
    const here = try packSlot(gpa, s, kind, from);
    defer gpa.free(here);
    const there = try packSlot(gpa, s, kind, to);
    defer gpa.free(there);
    const here_now = try packedAs(gpa, there, from);
    defer gpa.free(here_now);
    const there_now = try packedAs(gpa, here, to);
    defer gpa.free(there_now);
    var cells = std.ArrayList(NewCells){};
    defer cells.deinit(gpa);
    if (with_patterns) if (s.module) |m| {
        try swappedCells(gpa, m, columnsOf(s, kind), x, y, &cells);
    };

    // ---- the two slots
    switch (kind) {
        .sample => std.mem.swap(itf.Sample, &s.module.?.samples[from], &s.module.?.samples[to]),
        .instrument => std.mem.swap(itf.Instrument, &s.module.?.instruments[from], &s.module.?.instruments[to]),
        .swi => {
            std.mem.swap(swinst.SwInstrument, &s.swi_pool.insts[from], &s.swi_pool.insts[to]);
            std.mem.swap([]const u8, &s.swi_pool.names[from], &s.swi_pool.names[to]);
        },
        .swm_inst => std.mem.swap(swinst.SwInstrument, &s.sw_module.?.instruments[from], &s.sw_module.?.instruments[to]),
        .dust => std.mem.swap(dustm.Patch, &s.dust_bank[from], &s.dust_bank[to]),
        .dusk => std.mem.swap(duskm.Patch, &s.dusk_bank[from], &s.dusk_bank[to]),
    }
    store.closeRun();
    store.beginGesture(.move);
    defer store.closeRun();
    defer store.endGroup();
    const what = undo.Addr{ .rack_move = .{ .from = @intCast(from), .to = @intCast(to) } };
    store.push(undo.slotScope(kind, from), what, .{ .blob = here }, .{ .blob = here_now }, run);
    store.push(undo.slotScope(kind, to), what, .{ .blob = there }, .{ .blob = there_now }, run);

    // ---- what names them inside the song
    switch (kind) {
        .sample => {
            for (s.module.?.instruments, 0..) |*ins, i| {
                const map = ins.note_map;
                for (&ins.note_map) |*e| e.sample = swapped(e.sample, x, y);
                if (std.meta.eql(map, ins.note_map)) continue;
                store.push(
                    .{ .it_instrument = @intCast(i) },
                    .ii_map_all,
                    .{ .blob = std.mem.sliceAsBytes(map[0..]) },
                    .{ .blob = std.mem.sliceAsBytes(ins.note_map[0..]) },
                    run,
                );
            }
            for (&s.dusk_bank, 0..) |*p, i| {
                const old = p.sample;
                p.sample = swapped(old, x, y);
                if (p.sample == old) continue;
                store.push(
                    .{ .dusk = @intCast(i) },
                    .{ .du_field = @intFromEnum(duskedit.Field.sample) },
                    .{ .word = old },
                    .{ .word = p.sample },
                    run,
                );
            }
        },
        .dust, .dusk => for (0..@max(sidrig.MAX_DUST, sidrig.MAX_DUSK)) |i| {
            if (!synthOn(s, kind == .dusk, i)) continue; // a parked one is in no file
            const p = synthPatch(s, kind == .dusk, i).?;
            const old = p.*;
            p.* = swapped(old, x - 1, y - 1);
            if (p.* == old) continue;
            store.push(
                .{ .synth = .{ .bank = if (kind == .dusk) .dusk else .dust, .slot = @intCast(i) } },
                .synth_patch,
                .{ .byte = old },
                .{ .byte = p.* },
                run,
            );
        },
        else => {},
    }

    // ---- the patterns
    for (cells.items) |c| _ = blockCells(s, store, c.pat, c.cells, .move, run);
    if (with_patterns and kind == .swm_inst) for (s.sw_module.?.patterns, 0..) |*pat, p| {
        if (!pat.live() or pat.len() > swmod.ROWS_CAP) continue;
        var rows: [swmod.ROWS_CAP]swmod.Row = undefined;
        for (pat.rows_data, rows[0..pat.len()]) |r, *new| {
            new.* = r;
            new.ins = swapped(r.ins, x, y);
        }
        _ = blockRows(s, store, p, rows[0..pat.len()], .move, run);
    };
}

/// How far a list's numbers go in a cell: in a SID one $3F is legato, and
/// from $40 on stand the small effects.
pub fn lastNumber(kind: Kind) usize {
    return if (kind == .swi or kind == .swm_inst) 0x3E else 0xFF;
}

fn swapped(v: u8, a: u8, b: u8) u8 {
    return if (v == a) b else if (v == b) a else v;
}

/// The same package, for another slot.
fn packedAs(gpa: std.mem.Allocator, blob: []const u8, at: usize) ![]u8 {
    var d = undo.RackDel.unpack(blob).?;
    d.at = @intCast(at);
    return d.pack(gpa);
}

const NewCells = struct { pat: usize, cells: []itf.Cell };

/// Every pattern where one of the two numbers stands on these columns, with a
/// copy of its cells that has them swapped. The copies are the module's own: a
/// pattern keeps the one it gets.
fn swappedCells(gpa: std.mem.Allocator, m: *itf.Module, mask: u64, x: u8, y: u8, out: *std.ArrayList(NewCells)) !void {
    for (m.patterns, 0..) |*pat, p| {
        if (!pat.live()) continue;
        for (pat.cells, 0..) |c, i| {
            if ((c.ins == x or c.ins == y) and mask >> @intCast(i % itf.MAX_CHANNELS) & 1 != 0) break;
        } else continue;
        try out.ensureUnusedCapacity(gpa, 1);
        const cells = try m.arena.allocator().dupe(itf.Cell, pat.cells);
        for (cells, 0..) |*c, i| {
            if (mask >> @intCast(i % itf.MAX_CHANNELS) & 1 != 0) c.ins = swapped(c.ins, x, y);
        }
        out.appendAssumeCapacity(.{ .pat = p, .cells = cells });
    }
}

/// How many notes name a slot, and in how many patterns.
pub const Notes = struct { n: usize = 0, patterns: usize = 0 };

pub fn notesOf(s: *const Song, kind: Kind, at: usize) Notes {
    var out = Notes{};
    if (at >= lastNumber(kind)) return out;
    const num: u8 = @intCast(at + 1);
    if (kind == .swm_inst) {
        for ((s.sw_module orelse return out).patterns) |*pat| {
            if (!pat.live()) continue;
            const before = out.n;
            for (pat.rows_data) |r| out.n += @intFromBool(r.ins == num);
            out.patterns += @intFromBool(out.n > before);
        }
        return out;
    }
    const mask = columnsOf(s, kind);
    if (mask == 0) return out;
    for (s.module.?.patterns) |*pat| {
        if (!pat.live()) continue;
        const before = out.n;
        for (pat.cells, 0..) |c, i| out.n += @intFromBool(c.ins == num and mask >> @intCast(i % itf.MAX_CHANNELS) & 1 != 0);
        out.patterns += @intFromBool(out.n > before);
    }
    return out;
}

/// What follows by itself when these two change places.
pub const Follow = struct { ins: usize = 0, dusk: usize = 0, slots: usize = 0 };

pub fn followOf(s: *Song, kind: Kind, a: usize, b: usize) Follow {
    var out = Follow{};
    switch (kind) {
        .sample => {
            for ((s.module orelse return out).instruments) |*ins| for (ins.note_map) |e| {
                if (e.sample != a + 1 and e.sample != b + 1) continue;
                out.ins += 1;
                break;
            };
            for (&s.dusk_bank) |*p| out.dusk += @intFromBool(p.sample == a + 1 or p.sample == b + 1);
        },
        .dust, .dusk => for (0..@max(sidrig.MAX_DUST, sidrig.MAX_DUSK)) |i| {
            if (!synthOn(s, kind == .dusk, i)) continue;
            const p = synthPatch(s, kind == .dusk, i).?.*;
            out.slots += @intFromBool(p == a or p == b);
        },
        else => {},
    }
    return out;
}

/// The patch a DUST or DUSK slot plays, 0-based.
fn synthPatch(s: *Song, dusk: bool, slot: usize) ?*u8 {
    if (dusk) return if (slot < sidrig.MAX_DUSK) &s.rig.dusk[slot].patch else null;
    return if (slot < sidrig.MAX_DUST) &s.rig.dust[slot].patch else null;
}

fn synthOn(s: *const Song, dusk: bool, slot: usize) bool {
    if (dusk) return slot < sidrig.MAX_DUSK and s.rig.dusk[slot].on;
    return slot < sidrig.MAX_DUST and s.rig.dust[slot].on;
}

/// WHOSE NUMBER IS IT? The channels where the ins byte of a cell names a slot
/// of this list. The rig says which columns hold samples (`Rig.notSamples`, the
/// player's own answer); the others are the synths' and the chips', the parked
/// ones' too, which keep their notes for the day they are switched on again.
fn columnsOf(s: *const Song, kind: Kind) u64 {
    const m = s.module orelse return 0;
    const others = s.rig.notSamples();
    var sid: u64 = 0;
    for (s.rig.chips) |c| for (c.chans) |ch| {
        if (ch < itf.MAX_CHANNELS) sid |= chans(ch, 1);
    };
    sid &= others;
    return switch (kind) {
        .sample, .instrument => if (m.flags.instruments == (kind == .instrument)) ~others else 0,
        .swi => sid,
        .dust => chans(sidrig.DUST_BASE, sidrig.MAX_DUST) & others & ~sid,
        .dusk => chans(sidrig.DUSK_BASE, sidrig.MAX_DUSK) & others & ~sid,
        .swm_inst => 0, // the module's own phrases: `clearRowsOf`
    };
}

fn chans(from: usize, n: usize) u64 {
    return ((@as(u64, 1) << @intCast(n)) - 1) << @intCast(from);
}

/// Every cell on these channels that names `gone`, emptied, a record for each
/// pattern that had one. The emptied pattern is a copy, as a block verb's is.
fn clearCellsOf(m: *itf.Module, store: *Store, mask: u64, max_ins: u8, gone: u8, run: u64) usize {
    var total: usize = 0;
    if (gone > max_ins) return 0;
    for (m.patterns, 0..) |*pat, p| {
        if (!pat.live()) continue; // M27: the shared silence names nothing
        const was = pat.*;
        var n: usize = 0;
        for (was.cells, 0..) |c, i| n += @intFromBool(c.ins == gone and mask >> @intCast(i % itf.MAX_CHANNELS) & 1 != 0);
        if (n == 0) continue;
        total += n;
        const scope = undo.Scope{ .it_pattern = @intCast(p) };
        const copy = m.arena.allocator().dupe(itf.Cell, was.cells) catch null;
        const cells = copy orelse was.cells; // no memory: in place, and nothing remembers it
        for (cells, 0..) |*c, i| if (c.ins == gone and mask >> @intCast(i % itf.MAX_CHANNELS) & 1 != 0) {
            c.* = .{};
        };
        if (copy == null) {
            store.unrecorded(scope);
            continue;
        }
        pat.* = .{ .rows = was.rows, .cells = cells };
        store.push(scope, .{ .pat_block = .{ .pat = @intCast(p), .op = .notes } }, geoOf(was), geoOf(pat.*), run);
    }
    return total;
}

/// ... and every row of the module's own phrases. A W## number is $01-$3E;
/// $3F legato and $40+ small-FX only LOOK like references.
fn clearRowsOf(s: *Song, store: *Store, gone: u8, run: u64) usize {
    if (gone > 0x3E) return 0;
    var total: usize = 0;
    for (s.sw_module.?.patterns, 0..) |*pat, p| {
        if (!pat.live() or pat.len() > swmod.ROWS_CAP) continue;
        var rows: [swmod.ROWS_CAP]swmod.Row = undefined;
        for (pat.rows_data, rows[0..pat.len()]) |r, *to| {
            to.* = if (r.ins == gone) .{} else r;
            total += @intFromBool(r.ins == gone);
        }
        _ = blockRows(s, store, p, rows[0..pat.len()], .notes, run);
    }
    return total;
}

// ------------------------------------------------------------------ tests

const t = std.testing;

/// What the random test writes to: every kind of thing, a few of each, so that
/// a gesture often meets a thing that has steps already.
const THINGS = [_]undo.Scope{
    .{ .swm_pattern = 0 },                    .{ .swm_pattern = 1 },                       .{ .swm_pattern = 5 },
    .{ .swm_pattern = 9 },                    .{ .it_pattern = 0 },                        .{ .it_pattern = 1 },
    .{ .it_pattern = 6 },                     .{ .sample = 0 },                            .{ .sample = 1 },
    .{ .sample = 2 },                         .{ .it_instrument = 0 },                     .{ .it_instrument = 1 },
    .{ .swi = .{ .bank = .swm, .idx = 0 } },  .{ .swi = .{ .bank = .swm, .idx = 1 } },     .{ .swi = .{ .bank = .swm, .idx = 2 } },
    .{ .swi = .{ .bank = .pool, .idx = 0 } }, .{ .swi = .{ .bank = .pool, .idx = 1 } },    .{ .dust = 0 },
    .{ .dust = 1 },                           .{ .dusk = 0 },                              .{ .dusk = 1 },
    .swm_chords,                              .{ .synth = .{ .bank = .dust, .slot = 0 } }, .{ .synth = .{ .bank = .dusk, .slot = 7 } },
    .orders,
};
const N = THINGS.len;
/// ... of them the slots.
const SLOTS = THINGS[7..21];

fn thing(scope: undo.Scope) usize {
    for (THINGS, 0..) |x, i| if (std.meta.eql(x, scope)) return i;
    unreachable;
}

/// The slot a scope is, as the verbs name it.
fn slotOf(scope: undo.Scope) ?struct { kind: Kind, at: usize } {
    return switch (scope) {
        .sample => |i| .{ .kind = .sample, .at = i },
        .it_instrument => |i| .{ .kind = .instrument, .at = i },
        .swi => |x| .{ .kind = if (x.bank == .pool) .swi else .swm_inst, .at = x.idx },
        .dust => |i| .{ .kind = .dust, .at = i },
        .dusk => |i| .{ .kind = .dusk, .at = i },
        else => null,
    };
}

/// A value by its content: what a pointer leads to, floats as bits, and no
/// padding.
fn feed(h: *std.hash.Wyhash, v: anytype) void {
    switch (@typeInfo(@TypeOf(v))) {
        .@"struct" => |x| inline for (x.fields) |f| feed(h, @field(v, f.name)),
        .array => |x| if (x.child == u8) h.update(&v) else for (v) |e| feed(h, e),
        .pointer => |x| if (x.child == u8 or x.child == i16) {
            feed(h, v.len);
            h.update(std.mem.sliceAsBytes(v));
        } else for (v) |e| feed(h, e),
        .float => feed(h, @as(u32, @bitCast(v))),
        .optional => if (v) |e| feed(h, e) else h.update("null"),
        .bool => h.update(if (v) "1" else "0"),
        .@"enum" => feed(h, @intFromEnum(v)),
        else => h.update(std.mem.asBytes(&@as(i128, v))),
    }
}

fn contentOf(s: *Song, scope: undo.Scope) u64 {
    var h = std.hash.Wyhash.init(1);
    switch (scope) {
        .it_pattern => |p| {
            const pat = s.module.?.patterns[p];
            feed(&h, pat.rows);
            feed(&h, pat.live()); // the file counts it by that
            h.update(std.mem.sliceAsBytes(pat.cells));
        },
        .swm_pattern => |p| feed(&h, @as([]const swmod.Row, s.sw_module.?.patterns[p].rows_data)),
        .swi => |x| {
            feed(&h, insOf(s, x.bank, x.idx).?.*);
            if (x.bank == .pool) feed(&h, s.swi_pool.names[x.idx]);
        },
        .sample => |i| feed(&h, s.module.?.samples[i]),
        .it_instrument => |i| feed(&h, s.module.?.instruments[i]),
        .dust => |i| feed(&h, s.dust_bank[i]),
        .dusk => |i| feed(&h, s.dusk_bank[i]),
        .swm_chords => feed(&h, swland.chordsOf(s)),
        .orders => feed(&h, s.module.?.orders),
        .synth => |x| feed(&h, synthPatch(s, x.bank == .dusk, x.slot).?.*),
        else => unreachable,
    }
    return h.final();
}

/// Both song files, as a save writes them.
fn files(s: *Song) ![2][]u8 {
    const a = try duet.it.writer.write(t.allocator, s.module.?);
    errdefer t.allocator.free(a);
    return .{ a, try duet.sid.swwriter.write(t.allocator, s.sw_module.?) };
}

fn freeFiles(f: [2][]u8) void {
    for (f) |x| t.allocator.free(x);
}

/// A project with an IT song of two patterns, a SID-Wizard module, an S##
/// pool, both patch banks and three SID columns.
fn bed() !*Song {
    const s = try Song.create(t.allocator);
    errdefer s.destroy();
    const m = try itf.Module.createSeeded(t.allocator, "bed");
    s.module = m;
    try m.materializePattern(1);
    s.sw_module = try swmod.createTemplate(t.allocator, 1);
    var rig = s.rig;
    rig.chips[0] = .{ .model = .mos8580, .chans = .{ 60, 61, 62 } };
    rig.dust[0].on = true;
    rig.dusk[7] = .{ .on = true, .patch = 1 };
    s.setRig(rig);
    return s;
}

/// THE MODEL: every thing as a line of states, each with its content and a
/// number of its own. It learns WHICH things a verb gave a step from the store,
/// and what stands in them from the song; it never looks into a record.
const Model = struct {
    const State = struct { id: usize, content: u64 };
    s: *Song,
    store: Store,
    rnd: std.Random,
    line: [N]std.ArrayList(State) = @splat(.{}),
    at: [N]usize = @splat(0),
    ids: usize = 0,
    forgot: [N]bool = @splat(false),
    run: u64 = 0,
    fresh: u32 = 0,
    dups: usize = 0,

    fn init(rnd: std.Random) !Model {
        var m = Model{ .s = try bed(), .store = Store.init(t.allocator), .rnd = rnd };
        for (THINGS, 0..) |x, i| try m.add(i, contentOf(m.s, x));
        return m;
    }
    fn deinit(m: *Model) void {
        m.store.deinit();
        m.s.destroy();
        for (&m.line) |*l| l.deinit(t.allocator);
    }
    fn add(m: *Model, i: usize, content: u64) !void {
        m.ids += 1;
        try m.line[i].append(t.allocator, .{ .id = m.ids, .content = content });
    }
    fn here(m: *const Model, i: usize) State {
        return m.line[i].items[m.at[i]];
    }
    fn below(m: *Model, n: usize) usize {
        return m.rnd.uintLessThan(usize, n);
    }
    /// A number that was never written before.
    fn new(m: *Model) u32 {
        m.fresh += 1;
        return m.fresh;
    }
    fn top(m: *const Model, i: usize) u32 {
        const v = m.store.view(THINGS[i]);
        return if (v.cursor > 0) v.recs[v.cursor - 1].group else 0;
    }

    /// After a verb: a thing with a new step has a new state, one whose step
    /// took one more keystroke another top, and NO other thing has moved.
    fn learn(m: *Model, was: [N]u32, all: bool) !void {
        for (THINGS, 0..) |x, i| {
            const now = m.top(i);
            const moved = now != was[i];
            if (!moved and !all and m.store.stampOf(x) == 0) continue;
            const c = contentOf(m.s, x);
            const l = &m.line[i];
            if (moved) {
                l.shrinkRetainingCapacity(m.at[i] + 1);
                try m.add(i, c);
                m.at[i] += 1;
                const steps = m.store.steps(x, .undo);
                while (l.items.len - 1 > steps) { // a full line forgot its oldest
                    try t.expect(m.store.view(x).recs.len > undo.CAP_RECORDS - 8);
                    _ = l.orderedRemove(0);
                    m.at[i] -= 1;
                    m.forgot[i] = true;
                }
            } else if (c != m.here(i).content) {
                // only a keystroke that folded into the open step may do this
                try t.expect(m.store.edits != 0 and std.meta.activeTag(x) == .it_pattern or std.meta.activeTag(x) == .swm_pattern);
                try t.expectEqual(m.at[i], l.items.len - 1);
                m.ids += 1;
                l.items[m.at[i]] = .{ .id = m.ids, .content = c };
            }
            try t.expectEqual(l.items.len - 1, m.store.steps(x, .undo) + m.store.steps(x, .redo));
        }
    }

    /// `^Z` or `^Y` on this thing. null = there was nothing to take.
    fn walk(m: *Model, i: usize, dir: undo.Dir) !?bool {
        const step = m.store.take(THINGS[i], dir) orelse {
            try t.expectEqual(if (dir == .undo) 0 else m.line[i].items.len - 1, m.at[i]);
            return null;
        };
        try t.expect(putAll(m.s, &m.store, step));
        var moved: [N]bool = @splat(false);
        var it = step;
        while (it.next()) |x| moved[thing(x.scope)] = true;
        try t.expect(moved[i]);
        for (moved, 0..) |yes, k| {
            if (!yes) continue;
            if (dir == .undo) m.at[k] -= 1 else m.at[k] += 1;
            // what stands there is what stood there then
            try t.expectEqual(m.here(k).content, contentOf(m.s, THINGS[k]));
        }
        return step.what.whole;
    }

    fn cell(m: *Model) itf.Cell {
        const n = m.new();
        return .{ .note = @intCast(1 + n % 119), .ins = @intCast(m.below(4)), .fx = 1, .fxparam = @truncate(n), .volcmd = .vol, .volparam = @intCast(n / 256 % 64) };
    }
    fn row(m: *Model) swmod.Row {
        const n = m.new();
        return .{ .note = @intCast(1 + n % 90), .ins = @intCast(m.below(4)), .fx = @truncate(n), .val = @truncate(n >> 8) };
    }
    fn ins(m: *Model) swinst.SwInstrument {
        var x = swinst.defaultInstrument();
        std.mem.writeInt(u32, x.data[0..4], m.new(), .little);
        _ = std.fmt.bufPrint(&x.name, "i{d:0>7}", .{m.fresh}) catch unreachable;
        return x;
    }
    fn chords(m: *Model, buf: *[8]u8) []const u8 {
        const n = m.new();
        buf.* = .{ @intCast(n % 100), @intCast(n / 100 % 100), @intCast(n / 10000), 0x7E, 0, 4, 7, 0x7F };
        return buf[0..if (m.rnd.boolean()) 4 else 8];
    }

    const PHRASES = [_]usize{ 0, 1, 5, 9 };
    const PATTERNS = [_]usize{ 0, 1, 6 };

    /// One of the things a hand does. False = it came to nothing.
    fn verb(m: *Model) !bool {
        const s = m.s;
        const store = &m.store;
        const mod = s.module.?;
        const sm = s.sw_module.?;
        // the cursor stays for a second keystroke now and then
        const stays = m.below(4) == 0;
        if (!stays) store.closeRun();
        const what = m.below(if (stays) 6 else 33);
        if (!stays) m.run = m.below(1 << 30);
        const run = m.run;
        switch (what) {
            0...2 => { // a typed cell; the run says where
                const p = PATTERNS[run % 3];
                const chan = ([_]usize{ 0, 1, 40, 48, 60 })[run / 3 % 5];
                try typeCell(s, store, p, run / 15 % @min(mod.patterns[p].rows, 9), chan, m.cell(), run);
            },
            3...5 => {
                const p = PHRASES[run % 4];
                try typeRow(s, store, p, run / 4 % @min(sm.patterns[p].len(), 9), m.row(), run);
            },
            6, 7 => { // a block over one to three tracks
                store.beginGesture(.block);
                defer store.endGroup();
                const from = m.below(4);
                for (0..1 + m.below(3)) |k| {
                    const p = PHRASES[(from + k) % 4];
                    if (!sm.materializePattern(p)) return error.OutOfMemory;
                    var rows: [swmod.ROWS_CAP]swmod.Row = undefined;
                    const n = sm.patterns[p].len();
                    @memcpy(rows[0..n], sm.patterns[p].rows_data);
                    for (rows[0..@min(n, 6)]) |*r| if (m.rnd.boolean()) {
                        r.* = m.row();
                    };
                    _ = blockRows(s, store, p, rows[0..n], .transpose, run);
                }
            },
            8 => {
                const p = PATTERNS[m.below(3)];
                const copy = try mod.arena.allocator().dupe(itf.Cell, mod.patterns[p].cells);
                for (0..4) |r| copy[r * itf.MAX_CHANNELS + 1] = if (m.rnd.boolean()) m.cell() else .{};
                return blockCells(s, store, p, copy, .paste, run);
            },
            9 => return lengthCells(s, store, PATTERNS[m.below(3)], ([_]u16{ 16, 32, 64, 128 })[m.below(4)], run),
            10 => return lengthRows(s, store, PHRASES[m.below(4)], ([_]usize{ 8, 16, 32, 64 })[m.below(4)], run),
            11 => return clearUnplaced(s, store, run) > 0,
            12, 13 => { // CLEAR, and with its notes
                const x = slotOf(SLOTS[m.below(SLOTS.len)]).?;
                mod.flags.instruments = m.rnd.boolean(); // whose numbers the cells hold
                defer mod.flags.instruments = false;
                return clearSlot(t.allocator, s, store, x.kind, x.at, m.below(3) > 0, run) != null;
            },
            14 => { // a sample, loaded over whatever is there
                var l = Slots{ .gpa = t.allocator };
                defer l.deinit();
                const at = m.below(3);
                try l.keep(s, .sample, at);
                _ = try mod.appendSampleAt(at, "wav", "x.wav", 8000 + m.new(), 1, &.{ 1, 2, 3, 4 });
                l.record(s, store, .rack_set, run);
            },
            15 => { // an I## that brings a sample
                var l = Slots{ .gpa = t.allocator };
                defer l.deinit();
                const at = m.below(2);
                const smp = m.below(3);
                try l.keep(s, .instrument, at);
                try l.keep(s, .sample, smp);
                _ = try mod.appendSampleAt(smp, "brought", "", 8000 + m.new(), 1, &.{ 5, 6 });
                var x = itf.blankInstrument();
                x.name = try std.fmt.allocPrint(mod.arena.allocator(), "ins{d}", .{m.fresh});
                for (&x.note_map, 0..) |*e, k| e.* = .{ .note = @intCast(k), .sample = @intCast(smp + 1) };
                try mod.setInstrument(at, x);
                l.record(s, store, .rack_paste, run);
            },
            16 => { // a patch copied, or one of both banks at once
                var l = Slots{ .gpa = t.allocator };
                defer l.deinit();
                const at = m.below(2);
                try l.keep(s, .dust, at);
                try l.keep(s, .dusk, at);
                dustedit.store(&s.dust_bank[at], .control_hz, @intCast(20 + m.new() % 900));
                s.dust_bank[at].setName(&std.mem.toBytes(m.fresh | 0x01010101));
                s.dusk_bank[at].setName(&std.mem.toBytes(m.fresh | 0x01010101));
                l.record(s, store, .rack_import, run);
            },
            17, 18 => { // SID instruments, some with a chord
                var l = swland.Landing.init(s.gpa, s);
                defer l.deinit();
                l.kind = if (m.rnd.boolean()) .swi else .swm_inst;
                var buf: [8]u8 = undefined;
                if (m.rnd.boolean()) try t.expect(l.putChords(s, m.chords(&buf)));
                const n: usize = if (l.kind == .swi) 2 else 3;
                const from = m.below(n);
                for (from..n) |at| try l.add(s, at, m.ins(), "from.swi");
                l.commit(s);
                l.record(store, .rack_import, run);
            },
            19 => { // a table and its chord, into a live instrument
                const at = m.below(3);
                const x = m.ins();
                var buf: [8]u8 = undefined;
                swland.putTable(s, store, .{ .swi = .{ .bank = .swm, .idx = @intCast(at) } }, &sm.instruments[at], &x, if (m.rnd.boolean()) m.chords(&buf) else null, run);
            },
            20 => { // the chord table by hand
                var buf: [8]u8 = undefined;
                const now = m.chords(&buf);
                store.push(.swm_chords, .chords_all, .{ .blob = swland.chordsOf(s) }, .{ .blob = now }, run);
                try t.expect(swland.setChords(s, now));
            },
            21 => { // a byte of a SID instrument
                const x = THINGS[12 + m.below(5)];
                const live = insOf(s, x.swi.bank, x.swi.idx).?;
                const b: u8 = @truncate(m.new());
                store.push(x, .{ .ins_byte = 9 }, .{ .byte = live.data[9] }, .{ .byte = b }, run);
                live.data[9] = b;
            },
            22 => { // two fields of a sample as one step
                const at = m.below(3);
                const smp = &mod.samples[at];
                store.beginGroup();
                defer store.endGroup();
                for ([_]smpedit.Field{ .c5speed, .loop_mode }) |f| {
                    const v: u32 = if (f == .c5speed) m.new() else 1 - @min(smpedit.value(smp, f), 1);
                    store.push(.{ .sample = @intCast(at) }, .{ .smp_field = @intFromEnum(f) }, .{ .word = smpedit.value(smp, f) }, .{ .word = v }, run);
                    smpedit.store(smp, f, v);
                }
            },
            23, 24, 25 => { // MOVE TO, the patterns with it or not
                const x = slotOf(SLOTS[m.below(SLOTS.len)]).?;
                const n: usize = if (x.kind == .sample or x.kind == .swm_inst) 3 else 2;
                const to = (x.at + 1 + m.below(n - 1)) % n;
                mod.flags.instruments = m.rnd.boolean();
                defer mod.flags.instruments = false;
                try moveSlot(t.allocator, s, store, x.kind, x.at, to, m.rnd.boolean(), run);
            },
            26 => { // a K## that plays a sample, so that it follows one
                const at = m.below(2);
                const p = &s.dusk_bank[at];
                const v: u8 = if (p.sample == 0) @intCast(1 + m.below(3)) else 0;
                store.push(.{ .dusk = @intCast(at) }, .{ .du_field = @intFromEnum(duskedit.Field.sample) }, .{ .word = p.sample }, .{ .word = v }, run);
                p.sample = v;
            },
            27...30 => { // DUPLICATE AS NEW, into a pattern that is empty and unplaced
                const at = m.below(mod.orders.len);
                const from = mod.orders[at];
                const to = for (PATTERNS) |p| {
                    if (mod.patterns[p].isBlank() and !savereport.itPlaced(mod, p)) break p;
                } else return false;
                if (from >= mod.patterns.len or mod.orders.len > 40) return false;
                m.dups += 1;
                return duplicatePattern(s, store, from, to, at + 1, run);
            },
            31 => { // the order list by hand: a number typed, a position gone or new
                var was: [64]u8 = undefined;
                const n = mod.orders.len;
                @memcpy(was[0..n], mod.orders);
                const at = m.below(n);
                switch (m.below(3)) {
                    0 => {
                        const v: u8 = @intCast(PATTERNS[m.below(3)]);
                        if (v == was[at]) return false;
                        mod.orders[at] = v;
                        store.push(.orders, .{ .order = @intCast(at) }, .{ .byte = was[at] }, .{ .byte = v }, run);
                        return true;
                    },
                    1 => if (!mod.deleteOrder(at)) return false,
                    else => if (n > 40 or !mod.insertOrder(at, @intCast(m.below(3)))) return false,
                }
                store.push(.orders, .orders_all, .{ .blob = was[0..n] }, .{ .blob = mod.orders }, run);
            },
            else => { // a knob of an I##, a D## or a K##
                const at: u16 = @intCast(m.below(2));
                const v: i32 = @intCast(1 + m.new() % 90);
                switch (m.below(3)) {
                    0 => {
                        const x = &mod.instruments[at];
                        store.push(.{ .it_instrument = at }, .{ .ii_field = @intFromEnum(insedit.Field.fadeout) }, .{ .word = @bitCast(insedit.value(x, .fadeout)) }, .{ .word = @bitCast(v) }, run);
                        insedit.store(x, .fadeout, v);
                    },
                    1 => {
                        const x = &s.dust_bank[at];
                        store.push(.{ .dust = at }, .{ .du_field = @intFromEnum(dustedit.Field.control_hz) }, .{ .word = @bitCast(dustedit.value(x, .control_hz)) }, .{ .word = @bitCast(v) }, run);
                        dustedit.store(x, .control_hz, v);
                    },
                    else => {
                        const x = &s.dusk_bank[at];
                        store.push(.{ .dusk = at }, .{ .du_field = @intFromEnum(duskedit.Field.morph) }, .{ .word = @bitCast(duskedit.value(x, .morph)) }, .{ .word = @bitCast(v) }, run);
                        duskedit.store(x, .morph, v);
                    },
                }
            },
        }
        return true;
    }
};

test "XXXIV.2d3: every verb, ^Z, ^Y, travels and saves at random - each step fits, saved is the saved file, all of it goes back" {
    var prng = std.Random.DefaultPrng.init(0x57E9_2D3);
    var total: usize = 0;
    var verbs: usize = 0;
    var whole: usize = 0;
    var part: usize = 0;
    var clean: usize = 0;
    var compared: usize = 0; // files, byte for byte
    var full: usize = 0; // rounds in which a line forgot a step
    var dups: usize = 0;
    for (0..30) |round| {
        var m = try Model.init(prng.random());
        defer m.deinit();
        const first = try files(m.s);
        defer freeFiles(first);
        var saved = first;
        defer if (saved[0].ptr != first[0].ptr) freeFiles(saved);
        var ids: [N]usize = undefined;
        for (0..N) |i| ids[i] = m.here(i).id;
        // some rounds make more than they take back, on a phrase that is full
        const often = round % 5 == 0;
        if (often) for (0..undo.CAP_RECORDS) |k| {
            var was: [N]u32 = undefined;
            for (0..N) |x| was[x] = m.top(x);
            m.store.closeRun();
            try typeRow(m.s, &m.store, 0, k % 9, m.row(), k);
            try m.learn(was, false);
        };

        for (0..500) |k| {
            total += 1;
            var walked = false;
            const i = m.below(N);
            switch (m.below(if (often) 60 else 20)) {
                0 => if (m.below(3) == 0) { // ^S
                    const now = try files(m.s);
                    if (saved[0].ptr != first[0].ptr) freeFiles(saved);
                    saved = now;
                    m.store.markSaved();
                    for (0..N) |x| ids[x] = m.here(x).id;
                },
                1...5 => |n| for (0..n) |_| { // ^Z, handed to the list when there is nothing here
                    const from = if (m.store.depth(THINGS[i], .undo) > 0) i else thing(m.store.lastOf(if (i < 7) .patterns else .rack, .undo) orelse break);
                    const w = (try m.walk(from, .undo)).?;
                    if (w) whole += 1 else part += 1;
                    walked = true;
                },
                6...8 => |n| for (0..n - 4) |_| {
                    const from = if (m.store.depth(THINGS[i], .redo) > 0) i else thing(m.store.lastOf(if (i < 7) .patterns else .rack, .redo) orelse break);
                    const w = (try m.walk(from, .redo)).?;
                    if (w) whole += 1 else part += 1;
                    walked = true;
                },
                9 => { // a travel in ^U: to any place in this line
                    const to = m.below(m.line[i].items.len);
                    while (m.at[i] != to) _ = (try m.walk(i, if (m.at[i] > to) .undo else .redo)).?;
                    walked = true;
                },
                10 => for (0..N) |x| { // home to the save, line by line
                    for (m.line[x].items, 0..) |st, to| if (st.id == ids[x]) {
                        while (m.at[x] != to) _ = (try m.walk(x, if (m.at[x] > to) .undo else .redo)).?;
                        walked = true;
                        break;
                    };
                },
                else => {
                    var was: [N]u32 = undefined;
                    for (0..N) |x| was[x] = m.top(x);
                    verbs += @intFromBool(try m.verb());
                    try m.learn(was, k % 8 == 0);
                },
            }
            // SAVED: every number is new, so the same states are the same song
            const same = for (ids, 0..) |id, x| {
                if (m.here(x).id != id) break false;
            } else true;
            try t.expectEqual(same, m.store.isClean());
            if (!same) continue;
            clean += 1;
            if (!walked or compared >= 400) continue;
            const now = try files(m.s);
            defer freeFiles(now);
            for (now, saved) |a, b| try t.expectEqualSlices(u8, b, a);
            compared += 1;
        }
        dups += m.dups;
        // ALL OF IT UNDONE IS THE SONG IT WAS
        for (0..N) |i| while (try m.walk(i, .undo) != null) {};
        for (m.forgot) |f| {
            if (!f) continue;
            full += 1;
            break;
        } else {
            const now = try files(m.s);
            defer freeFiles(now);
            for (now, first) |a, b| try t.expectEqualSlices(u8, b, a);
        }
        for (THINGS, 0..) |x, i| try t.expectEqual(m.line[i].items[0].content, contentOf(m.s, x));
    }
    // it was where it hurts, and the files were looked at
    try t.expect(total == 15000 and verbs > 7000 and whole > 4000 and part > 600 and clean > 600 and compared > 350 and full > 2 and dups > 100);
}

test "XXXIV.2d3: the first keystroke in an untouched pattern, taken back: the file counts no pattern more" {
    const s = try bed();
    defer s.destroy();
    var store = Store.init(t.allocator);
    defer store.deinit();
    const first = try files(s);
    defer freeFiles(first);
    const at = undo.Scope{ .it_pattern = 90 };
    try typeCell(s, &store, 90, 3, 0, .{ .note = 60 }, 1);
    try typeCell(s, &store, 90, 3, 0, .{ .note = 60, .ins = 4 }, 1); // the same cell, still open
    try t.expectEqual(@as(usize, 91), s.module.?.patternSpan());
    try t.expectEqual(@as(usize, 1), store.steps(at, .undo));
    // a block over it, all of it back, and forward again: the cells are the ones that were typed
    const copy = try s.module.?.arena.allocator().dupe(itf.Cell, s.module.?.patterns[90].cells);
    copy[0].note = 61;
    try t.expect(blockCells(s, &store, 90, copy, .paste, 2));
    for ([_]undo.Dir{ .undo, .undo, .redo, .redo, .undo }) |dir| try t.expect(putAll(s, &store, store.take(at, dir).?));
    try t.expectEqual(@as(u8, 4), s.module.?.patterns[90].at(3, 0).ins);
    try t.expectEqual(@as(u8, 0), s.module.?.patterns[90].at(0, 0).note);
    try t.expect(putAll(s, &store, store.take(at, .undo).?));
    const now = try files(s);
    defer freeFiles(now);
    for (now, first) |a, b| try t.expectEqualSlices(u8, b, a);
}

test "XXXIV.5d: DUPLICATE AS NEW copies all 64 channels and the length, and back is the same file" {
    const s = try bed();
    defer s.destroy();
    const m = s.module.?;
    var store = Store.init(t.allocator);
    defer store.deinit();
    // a short one, a long one, IT's own 64, and one nobody has typed in: each
    // with a note in every section (PCM, DUSK, DUST, SID) of its last row
    try m.resizePattern(0, 32);
    try m.resizePattern(1, 200);
    try m.materializePattern(2);
    for ([_]usize{ 0, 1, 2 }) |p| for (0..itf.MAX_CHANNELS) |ch|
        writeCell(&m.patterns[p], m.patterns[p].rows - 1, ch, .{ .note = @intCast(1 + ch), .ins = 7, .volcmd = .vol, .volparam = 9, .fx = 3, .fxparam = @intCast(ch) });
    writeCell(try paid(m, 4), 0, 0, .{ .note = 60 }); // notes that nothing plays: never the target
    try t.expect(m.setOrders(&.{ 0, 1, 2, 9, 0xFF }));
    const first = try files(s);
    defer freeFiles(first);

    for ([_]u8{ 0, 1, 2, 9 }, 0..) |from, at| {
        const span = m.patternSpan();
        const to = songview.firstEmptyPattern(m).?;
        try t.expectEqual(@as(u8, 3), to); // 4 holds notes, 3 is free again each time
        try t.expect(duplicatePattern(s, &store, from, to, at + 1, 5));
        const a = m.patterns[from];
        const b = m.patterns[to];
        try t.expectEqual(a.rows, b.rows);
        try t.expectEqualSlices(u8, std.mem.sliceAsBytes(a.cells), std.mem.sliceAsBytes(b.cells));
        try t.expect(a.cells.ptr != b.cells.ptr and b.live()); // a pattern of its own, and the song reaches it
        try t.expect(m.patternSpan() > to);
        try t.expectEqual(to, m.orders[at + 1]);
        try t.expectEqual(@as(usize, 6), m.orders.len);
        const one = try files(s);
        defer freeFiles(one);
        // a change of the copy leaves the original alone
        try typeCell(s, &store, to, 0, 0, .{ .note = 77 }, 6);
        try t.expect(m.patterns[from].at(0, 0).note != 77);
        try t.expect(putAll(s, &store, store.take(.{ .it_pattern = to }, .undo).?));
        // back and forth, from the order list and from the pattern
        for ([_]undo.Scope{ .orders, .{ .it_pattern = to } }) |here| {
            const u = store.take(here, .undo).?;
            try t.expect(u.what.whole and u.what.things == 2);
            try t.expectEqualStrings("DUPLICATE", undo.verbOf(u.own()).?);
            try t.expect(putAll(s, &store, u));
            try t.expect(!m.patterns[to].live() and m.patternSpan() == span);
            const back = try files(s);
            defer freeFiles(back);
            for (back, first) |x, y| try t.expectEqualSlices(u8, y, x);
            try t.expect(putAll(s, &store, store.take(here, .redo).?));
            const again = try files(s);
            defer freeFiles(again);
            for (again, one) |x, y| try t.expectEqualSlices(u8, y, x);
        }
        try t.expect(putAll(s, &store, store.take(.orders, .undo).?));
    }
}

/// A slot with cells of its own.
fn paid(m: *itf.Module, p: usize) !*itf.Pattern {
    try m.materializePattern(p);
    return &m.patterns[p];
}

test "XXXIV.5d: DUPLICATE AS NEW: a changed copy stays when its position goes, and the refusals move nothing" {
    const s = try bed();
    defer s.destroy();
    const m = s.module.?;
    var store = Store.init(t.allocator);
    defer store.deinit();
    writeCell(&m.patterns[0], 0, 0, .{ .note = 60 });
    try t.expect(m.setOrders(&.{ 0, 0xFF }));
    const to = songview.firstEmptyPattern(m).?;
    try t.expect(duplicatePattern(s, &store, 0, to, 1, 1));
    try typeCell(s, &store, to, 1, 0, .{ .note = 61 }, 2);
    const u = store.take(.orders, .undo).?;
    try t.expect(!u.what.whole);
    var buf: [64]u8 = undefined;
    var nb: [32]u8 = undefined;
    try t.expectEqualStrings(
        try std.fmt.bufPrint(&nb, "PATTERN {X:0>2} was changed after it", .{to}),
        undo.holdText(u.what.hold.?, .orders, .undo, &buf),
    );
    try t.expect(putAll(s, &store, u));
    try t.expectEqualSlices(u8, &.{ 0, 0xFF }, m.orders);
    try t.expectEqual(@as(u8, 61), m.patterns[to].at(1, 0).note);
    try t.expect(savereport.itUnplaced(m, to)); // the save says that it is there

    // the order list is full: 256 positions
    var full: [itf.ORDERS_CAP]u8 = @splat(0);
    try t.expect(m.setOrders(&full));
    const first = try files(s);
    defer freeFiles(first);
    const edits = store.edits;
    try t.expect(!duplicatePattern(s, &store, 0, songview.firstEmptyPattern(m).?, 1, 1));
    // a source or a target that is none
    try t.expect(m.setOrders(full[0..255]));
    try t.expect(!duplicatePattern(s, &store, 0, 0, 1, 1));
    try t.expect(!duplicatePattern(s, &store, 900, 9, 1, 1) and !duplicatePattern(s, &store, 0, 900, 1, 1));
    try t.expect(m.setOrders(&full));
    try t.expectEqual(edits, store.edits);
    const now = try files(s);
    defer freeFiles(now);
    for (now, first) |a, b| try t.expectEqualSlices(u8, b, a);

    // every number placed, or full of notes: there is no empty one
    try t.expect(m.setOrders(&.{0}));
    for (1..254) |p| writeCell(try paid(m, p), 0, 0, .{ .note = 60 });
    try t.expectEqual(null, songview.firstEmptyPattern(m));
    try t.expectEqual(@as(?u8, 1), songview.firstUnusedPattern(m));
    // a length somebody chose is content, an emptied pattern is empty
    writeCell(&m.patterns[200], 0, 0, .{});
    try t.expectEqual(@as(?u8, 200), songview.firstEmptyPattern(m));
    try m.resizePattern(200, 32);
    try t.expectEqual(null, songview.firstEmptyPattern(m));
}

test "XXXIV.5d: a copy goes in under a playing song, and only another length needs the gate" {
    const geo = struct {
        fn of(rows: u16) undo.Value {
            return .{ .pat_geo = .{ .rows = rows, .cells = itf.emptyCells(rows) } };
        }
    }.of;
    for ([_]struct { u16, u16, bool }{ .{ 64, 64, false }, .{ 64, 32, true }, .{ 64, 200, true } }) |c| {
        const rec = undo.Record{ .addr = .{ .pat_dup = 0 }, .before = geo(c[0]), .after = geo(c[1]) };
        try t.expectEqual(c[2], needsGate(&rec));
    }
    for ([_]undo.Addr{ .orders_all, .{ .order = 3 } }) |a| try t.expect(!needsGate(&.{ .addr = a, .before = .none, .after = .none }));
}

test "XXXIV.2d3: CLEAR+NOTES is the slot, its patterns and the keys it had, one step from each of them" {
    const s = try bed();
    defer s.destroy();
    const m = s.module.?;
    var store = Store.init(t.allocator);
    defer store.deinit();
    _ = try m.appendSampleAt(2, "kick", "", 8000, 1, &.{ 1, 2 });
    m.instruments[1].note_map[40].sample = 3;
    writeCell(&m.patterns[0], 5, 1, .{ .note = 50, .ins = 3, .fx = 2 });
    writeCell(&m.patterns[1], 0, 0, .{ .note = 51, .ins = 3 });
    writeCell(&m.patterns[1], 1, 0, .{ .note = 52, .ins = 2 }); // another sample's
    writeCell(&m.patterns[1], 2, 60, .{ .note = 53, .ins = 3 }); // a SID column's S03
    var was: [N]u64 = undefined;
    for (THINGS, 0..) |x, i| was[i] = contentOf(s, x);

    try t.expectEqual(@as(?usize, 3), clearSlot(t.allocator, s, &store, .sample, 2, true, 0));
    try t.expect(m.samples[2].isBlank() and m.instruments[1].note_map[40].sample == 0);
    try t.expect(m.patterns[0].at(5, 1).isEmpty() and m.patterns[1].at(0, 0).isEmpty());
    try t.expectEqual(@as(u8, 52), m.patterns[1].at(1, 0).note);
    try t.expectEqual(@as(u8, 53), m.patterns[1].at(2, 60).note);
    for ([_]undo.Scope{ .{ .sample = 2 }, .{ .it_pattern = 0 }, .{ .it_pattern = 1 }, .{ .it_instrument = 1 } }) |at| {
        const u = store.take(at, .undo).?;
        try t.expectEqual(@as(usize, 4), u.what.things);
        try t.expect(putAll(s, &store, u));
        for (THINGS, 0..) |x, i| try t.expectEqual(was[i], contentOf(s, x));
        try t.expect(putAll(s, &store, store.take(at, .redo).?));
        try t.expect(m.samples[2].isBlank() and m.patterns[0].at(5, 1).isEmpty());
    }
    // no such slot: nothing moves
    try t.expectEqual(@as(?usize, null), clearSlot(t.allocator, s, &store, .sample, 9999, true, 0));
}

test "XXXIV.2d3: what goes in behind the gate, and what without one" {
    const geo = struct {
        fn of(rows: u16) undo.Value {
            return .{ .pat_geo = .{ .rows = rows, .cells = itf.emptyCells(rows) } };
        }
    }.of;
    const Case = struct { undo.Addr, undo.Value, undo.Value, bool };
    for ([_]Case{
        .{ .pat_len, geo(64), geo(32), true },
        .{ .pat_len, geo(64), geo(64), false }, // its first cells: the length stays
        .{ .{ .pat_block = .{ .pat = 0, .op = .paste } }, geo(64), geo(64), true },
        .{ .{ .pat_clear = 0 }, geo(64), geo(64), true },
        .{ .{ .cell = .{ .row = 0, .chan = 0 } }, .none, .none, false },
        .{ .{ .sw_block = .{ .pat = 0, .op = .paste } }, .none, .none, false },
        .{ .swm_pat_len, .none, .none, false },
        .{ .smp_data, .none, .none, true },
        .{ .{ .smp_field = 9 }, .none, .none, false },
        .{ .rack_del, .none, .none, true },
        .{ .rack_set, .none, .none, true },
        .{ .rack_paste, .none, .none, true },
        .{ .rack_import, .none, .none, true },
        .{ .rack_dup, .none, .none, true },
        .{ .rack_new, .none, .none, true },
        .{ .{ .rack_move = .{ .from = 1, .to = 2 } }, .none, .none, true },
        .{ .synth_patch, .none, .none, true },
        // a K##'s sample: a number in the bank, and its frames follow it
        // (`Engine.staleFrames` asks the bank, not the record)
        .{ .{ .du_field = @intFromEnum(duskedit.Field.sample) }, .none, .none, false },
        .{ .chords_all, .none, .none, false },
    }) |c| try t.expectEqual(c[3], needsGate(&.{ .addr = c[0], .before = c[1], .after = c[2] }));
}

test "XXXIV.2d3: a part that cannot be written ends its line, and the song is unsaved" {
    const s = try bed();
    defer s.destroy();
    var store = Store.init(t.allocator);
    defer store.deinit();
    const gone = undo.Scope{ .sample = 9999 };
    store.beginGesture(.rack);
    store.push(gone, .{ .smp_field = 1 }, .{ .word = 1 }, .{ .word = 2 }, 0);
    store.push(.swm_chords, .chords_all, .{ .blob = "" }, .{ .blob = &.{ 1, 0x7E } }, 0);
    store.endGroup();
    try t.expect(!putAll(s, &store, store.take(.swm_chords, .undo).?));
    try t.expectEqual(@as(usize, 0), store.view(gone).recs.len);
    try t.expectEqual(@as(usize, 1), store.depth(.swm_chords, .redo));
    try t.expect(!store.isClean());
}

test "s185c: CLEAR + NOTES takes the notes of its own list, on every column of it and no other" {
    const s = try Song.create(t.allocator);
    defer s.destroy();
    s.module = try itf.Module.createSeeded(t.allocator, "x");
    const m = s.module.?;
    var store = Store.init(t.allocator);
    defer store.deinit();
    const dust = sidrig.DUST_BASE;
    const dusk = sidrig.DUSK_BASE;
    const sid = [2]usize{ sidrig.homeChans(0)[0], sidrig.homeChans(1)[0] };
    const Case = struct { chips: usize, dust: bool, dusk: bool, kind: Kind, ins_mode: bool = false, wide: u8 = 4, takes: []const usize };
    for ([_]Case{
        // everything on: each list has columns of its own
        .{ .chips = 2, .dust = true, .dusk = true, .kind = .sample, .takes = &.{0} },
        .{ .chips = 2, .dust = true, .dusk = true, .kind = .instrument, .ins_mode = true, .takes = &.{0} },
        .{ .chips = 2, .dust = true, .dusk = true, .kind = .swi, .takes = &.{ sid[0], sid[1] } },
        .{ .chips = 2, .dust = true, .dusk = true, .kind = .dust, .takes = &.{dust} },
        .{ .chips = 2, .dust = true, .dusk = true, .kind = .dusk, .takes = &.{dusk} },
        // SID 2 parked: its column keeps its notes, and they are S## notes still
        .{ .chips = 1, .dust = false, .dusk = false, .kind = .swi, .takes = &.{ sid[0], sid[1] } },
        // no synth on: 41 and 49 are sample channels like any other, where the
        // grid shows them
        .{ .chips = 1, .dust = false, .dusk = false, .kind = .sample, .wide = 52, .takes = &.{ 0, dust, dusk } },
        .{ .chips = 1, .dust = false, .dusk = false, .kind = .sample, .wide = 48, .takes = &.{ 0, dusk } },
        // ... and with no chip on, all 64 are
        .{ .chips = 0, .dust = false, .dusk = false, .kind = .sample, .wide = 64, .takes = &.{ 0, dust, dusk, sid[0], sid[1] } },
        // XXXV.7: everything parked. The columns are the slots' own still, and a
        // P## or an I## that goes takes nothing out of them
        .{ .chips = 1, .dust = false, .dusk = false, .kind = .sample, .takes = &.{0} },
        .{ .chips = 0, .dust = false, .dusk = false, .kind = .sample, .takes = &.{0} },
        .{ .chips = 0, .dust = false, .dusk = false, .kind = .instrument, .ins_mode = true, .takes = &.{0} },
        .{ .chips = 0, .dust = false, .dusk = false, .kind = .swi, .takes = &.{ sid[0], sid[1] } },
        .{ .chips = 0, .dust = false, .dusk = false, .kind = .dust, .takes = &.{dust} },
        .{ .chips = 0, .dust = false, .dusk = false, .kind = .dusk, .takes = &.{dusk} },
        .{ .chips = 0, .dust = true, .dusk = false, .kind = .dusk, .takes = &.{dusk} },
        // the list that is not in use names nothing
        .{ .chips = 0, .dust = false, .dusk = false, .kind = .instrument, .takes = &.{} },
        .{ .chips = 0, .dust = false, .dusk = false, .kind = .sample, .ins_mode = true, .takes = &.{} },
    }) |c| {
        var rig = sidrig.Rig.init();
        for (0..2) |i| {
            rig.chips[i].chans = sidrig.homeChans(i);
            if (i < c.chips) rig.chips[i].model = .mos8580;
        }
        rig.dust[0].on = c.dust;
        rig.dusk[0].on = c.dusk;
        rig.it_channels = c.wide;
        s.setRig(rig);
        m.flags.instruments = c.ins_mode;
        const all = [_]usize{ 0, dust, dusk, sid[0], sid[1] };
        for (all) |ch| try typeCell(s, &store, 0, 0, ch, .{ .note = 60, .ins = 5 }, 1);
        try t.expectEqual(c.takes.len, clearSlot(t.allocator, s, &store, c.kind, 4, true, 1).?);
        for (all) |ch| {
            const gone = std.mem.indexOfScalar(usize, c.takes, ch) != null;
            try t.expectEqual(@as(u8, if (gone) 0 else 5), m.patterns[0].cells[ch].ins);
        }
    }
}

test "XXXV.7: MOVE TO with every slot off: the parked cells are the old bytes, and back is the same song" {
    const s = try Song.create(t.allocator);
    defer s.destroy();
    s.module = try itf.Module.createSeeded(t.allocator, "x");
    const m = s.module.?;
    var store = Store.init(t.allocator);
    defer store.deinit();
    for ([_]bool{ false, true }) |ins_mode| for ([_]u8{ 4, 40, 44, 64 }) |wide| {
        const pcm: Kind = if (ins_mode) .instrument else .sample;
        m.flags.instruments = ins_mode;
        var rig = sidrig.Rig.init();
        rig.it_channels = wide;
        s.setRig(rig);
        for (0..itf.MAX_CHANNELS) |ch| m.patterns[0].cells[ch] = .{ .note = 60, .ins = 2, .fx = 3, .fxparam = 0x20 };
        const was = try t.allocator.dupe(itf.Cell, m.patterns[0].cells);
        defer t.allocator.free(was);
        // the grid's columns, and those below CH41 it hides, are the samples'
        const mine: usize = @max(wide, 40);
        try t.expectEqual(mine, notesOf(s, pcm, 1).n);
        try moveSlot(t.allocator, s, &store, pcm, 1, 4, true, 1);
        for (was, m.patterns[0].cells, 0..) |a, b, i| {
            var want = a;
            if (i < mine) want.ins = 5;
            try t.expectEqual(want, b);
        }
        try moveSlot(t.allocator, s, &store, pcm, 4, 1, true, 2);
        for (was, m.patterns[0].cells) |a, b| try t.expectEqual(a, b);
    };
}

/// A song where every list has something, and every kind of column says every
/// number that matters: 2 and 5 (and 7, which nobody moves), and the three
/// around where a SID number ends.
fn moveBed() !*Song {
    const s = try bed();
    errdefer s.destroy();
    var rig = s.rig;
    rig.chips[1].chans = sidrig.homeChans(1); // parked: its notes stay S## notes
    rig.dust[0].patch = 1;
    rig.dust[2] = .{ .on = true, .patch = 4 };
    rig.dust[3].patch = 1; // parked
    rig.dusk[7].patch = 1;
    s.setRig(rig);
    const m = s.module.?;
    const sm = s.sw_module.?;
    if (!sm.materializePattern(0)) return error.OutOfMemory;
    _ = try m.appendSampleAt(1, "two", "2.wav", 8000, 1, &.{ 1, 2 });
    var ins = itf.blankInstrument();
    ins.name = "ins2";
    for (&ins.note_map, 0..) |*e, k| e.sample = ([_]u8{ 2, 5, 7 })[k % 3];
    try m.setInstrument(1, ins);
    var sw = swinst.defaultInstrument();
    sw.name = "sw-two  ".*;
    sm.instruments[1] = sw;
    try s.swi_pool.set(s.gpa, 1, sw, "two.swi");
    s.dust_bank[1].setName("DTWO");
    s.dusk_bank[1].setName("KTWO");
    s.dusk_bank[3].sample = 2;
    s.dusk_bank[4].sample = 7;
    for ([_]u8{ 2, 5, 7, 0x3E, 0x3F, 0x40, 0 }, 0..) |n, row| {
        for (MOVE_COLS) |c| writeCell(&m.patterns[1], row, c, .{ .note = 60, .ins = n });
        writeSwRow(&sm.patterns[0], row, .{ .note = 40, .ins = n });
    }
    return s;
}

const MOVE_COLS = [_]usize{ 0, sidrig.DUSK_BASE, sidrig.DUST_BASE, sidrig.homeChans(1)[0], 60 };

/// All of it, the bytes of both files and what only a `.zon` holds.
fn wholeOf(s: *Song) !u64 {
    var h = std.hash.Wyhash.init(2);
    const f = try files(s);
    defer freeFiles(f);
    for (f) |x| h.update(x);
    for (s.swi_pool.insts, s.swi_pool.names) |x, n| {
        feed(&h, x);
        feed(&h, n);
    }
    for (s.dust_bank) |x| feed(&h, x);
    for (s.dusk_bank) |x| feed(&h, x);
    for (s.rig.dust) |x| feed(&h, x.patch);
    for (s.rig.dusk) |x| feed(&h, x.patch);
    for (s.module.?.instruments) |x| feed(&h, x);
    return h.final();
}

test "XXXIV.4: MOVE TO on every list: what names the two follows, the patterns only when asked, and back is the same song" {
    const Case = struct { kind: Kind, ins_mode: bool, col: ?usize };
    for ([_]Case{
        .{ .kind = .sample, .ins_mode = false, .col = 0 },
        .{ .kind = .sample, .ins_mode = true, .col = null }, // the notes say I##
        .{ .kind = .instrument, .ins_mode = true, .col = 0 },
        .{ .kind = .swi, .ins_mode = false, .col = 60 },
        .{ .kind = .swm_inst, .ins_mode = false, .col = null },
        .{ .kind = .dust, .ins_mode = false, .col = sidrig.DUST_BASE },
        .{ .kind = .dusk, .ins_mode = false, .col = sidrig.DUSK_BASE },
    }) |c| for ([_]bool{ false, true }) |taken| for ([_]bool{ false, true }) |patterns| {
        const s = try moveBed();
        defer s.destroy();
        const m = s.module.?;
        m.flags.instruments = c.ins_mode;
        const sm = s.sw_module.?;
        var store = Store.init(t.allocator);
        defer store.deinit();
        if (taken) { // 05 holds something, too
            _ = try m.appendSampleAt(4, "five", "5.wav", 9000, 1, &.{ 5, 6, 7 });
            m.instruments[4].name = "ins5";
            sm.instruments[4] = sm.instruments[1];
            sm.instruments[4].data[9] ^= 0x55;
            try s.swi_pool.set(s.gpa, 4, sm.instruments[4], "five.swi");
            s.dust_bank[4].setName("DFIVE");
            s.dusk_bank[4].setName("KFIVE");
        }
        const two = undo.slotScope(c.kind, 1);
        const five = undo.slotScope(c.kind, 4);
        const first = try wholeOf(s);
        const was = [2]u64{ contentOf(s, two), contentOf(s, five) };
        const cells = try t.allocator.dupe(itf.Cell, m.patterns[1].cells);
        defer t.allocator.free(cells);

        const says = notesOf(s, c.kind, 1);
        const named: usize = if (c.col == null and c.kind != .swm_inst) 0 else if (c.kind == .swi) 2 else 1;
        try t.expectEqual(Notes{ .n = named, .patterns = @min(named, 1) }, says);

        try moveSlot(t.allocator, s, &store, c.kind, 1, 4, patterns, 1);
        const moved = try wholeOf(s);
        try t.expect(moved != first);
        // the two changed places, whole
        try t.expectEqual(was[1], contentOf(s, two));
        try t.expectEqual(was[0], contentOf(s, five));
        // the patterns: this list's columns when asked, no other cell, no other byte
        for (cells, m.patterns[1].cells, 0..) |a, b, i| {
            const ch = i % itf.MAX_CHANNELS;
            const own = if (c.col) |col| ch == col or (c.kind == .swi and ch == sidrig.homeChans(1)[0]) else false;
            var want = a;
            if (patterns and own) want.ins = swapped(a.ins, 2, 5);
            try t.expect(std.meta.eql(want, b));
        }
        for ([_]u8{ 2, 5, 7, 0x3E, 0x3F, 0x40, 0 }, 0..) |n, row| {
            const want = if (patterns and c.kind == .swm_inst) swapped(n, 2, 5) else n;
            try t.expectEqual(want, sm.patterns[0].rows_data[row].ins);
        }
        // inside the song, asked or not
        for (m.instruments[if (c.kind == .instrument) 4 else 1].note_map, 0..) |e, k| {
            const n = ([_]u8{ 2, 5, 7 })[k % 3];
            try t.expectEqual(if (c.kind == .sample) swapped(n, 2, 5) else n, e.sample);
        }
        if (c.kind != .dusk) {
            try t.expectEqual(@as(u8, if (c.kind == .sample) 5 else 2), s.dusk_bank[3].sample);
            try t.expectEqual(@as(u8, 7), s.dusk_bank[4].sample);
        }
        const d = c.kind == .dust;
        for ([_]u8{ if (d) 4 else 1, 0, if (d) 1 else 4, 1 }, s.rig.dust) |want, x| try t.expectEqual(want, x.patch); // the last is parked
        try t.expectEqual(@as(u8, if (c.kind == .dusk) 4 else 1), s.rig.dusk[7].patch);
        try t.expectEqual(@as(usize, switch (c.kind) {
            .dust => 2,
            .dusk => 1,
            else => 0,
        }), followOf(s, c.kind, 1, 4).slots);

        // ^Z from either slot, ^Y, and moved back by hand
        for ([_]undo.Scope{ two, five }) |at| {
            const u = store.take(at, .undo).?;
            try t.expect(u.what.whole);
            try t.expectEqualStrings("MOVE", undo.verbOf(u.own()).?);
            try t.expect(putAll(s, &store, u));
            try t.expectEqual(first, try wholeOf(s));
            try t.expect(store.isClean());
            try t.expect(putAll(s, &store, store.take(at, .redo).?));
            try t.expectEqual(moved, try wholeOf(s));
        }
        try moveSlot(t.allocator, s, &store, c.kind, 4, 1, patterns, 2);
        try t.expectEqual(first, try wholeOf(s));
    };
}

test "XXXIV.4: a SID number ends at $3E, a sample's does not; no slot past the end moves" {
    const s = try moveBed();
    defer s.destroy();
    const m = s.module.?;
    var store = Store.init(t.allocator);
    defer store.deinit();
    // a P## may stand on $3F and $40: they are numbers there, and legato on the SID columns
    try moveSlot(t.allocator, s, &store, .sample, 0x3E, 0x3F, true, 1);
    try t.expectEqual(@as(u8, 0x40), m.patterns[1].at(4, 0).ins);
    try t.expectEqual(@as(u8, 0x3F), m.patterns[1].at(5, 0).ins);
    try t.expectEqual(@as(u8, 0x3F), m.patterns[1].at(4, 60).ins);
    try t.expectEqual(@as(u8, 0x3F), s.sw_module.?.patterns[0].rows_data[4].ins);
    const now = try wholeOf(s);
    for ([_]struct { Kind, usize, usize }{
        .{ .swi, 0, 36 },   .{ .swi, 0x3E, 0 }, .{ .swm_inst, 0, 36 }, .{ .swm_inst, 1, 0x3F },
        .{ .dust, 0, 32 },  .{ .dusk, 40, 0 },  .{ .sample, 0, 255 },  .{ .instrument, 255, 0 },
        .{ .sample, 3, 3 },
    }) |c| {
        const n = store.edits;
        try t.expectError(error.BadSlot, moveSlot(t.allocator, s, &store, c[0], c[1], c[2], true, 1));
        try t.expectEqual(n, store.edits);
    }
    try t.expectEqual(now, try wholeOf(s));
}

test "XXXIV.4: a foreign module's bank can be longer than the numbers: no move onto legato" {
    const s = try moveBed();
    defer s.destroy();
    const sm = s.sw_module.?;
    const long = try swmod.allocInstBank(sm.allocator, 1, 70);
    @memcpy(long[0..sm.instruments.len], sm.instruments);
    sm.allocator.free(sm.instruments);
    sm.instruments = long;
    var store = Store.init(t.allocator);
    defer store.deinit();
    const first = try wholeOf(s);
    try t.expectError(error.BadSlot, moveSlot(t.allocator, s, &store, .swm_inst, 1, 0x3E, true, 1)); // W3F
    try t.expectError(error.BadSlot, moveSlot(t.allocator, s, &store, .swm_inst, 0x40, 1, true, 1));
    try t.expectEqual(Notes{}, notesOf(s, .swm_inst, 0x3E)); // a $3F on a row names nobody
    try t.expectEqual(first, try wholeOf(s));
    try moveSlot(t.allocator, s, &store, .swm_inst, 1, 0x3D, true, 1); // W3E is the last one
    for ([_]u8{ 0x3E, 5, 7, 2, 0x3F, 0x40, 0 }, 0..) |want, row|
        try t.expectEqual(want, sm.patterns[0].rows_data[row].ins);
}

test "XXXIV.4: no memory: nothing has moved, and there is no step" {
    for ([_]Kind{ .sample, .instrument, .swi, .swm_inst, .dust, .dusk }) |kind| {
        var done = false;
        for (0..64) |k| {
            const s = try moveBed();
            defer s.destroy();
            s.module.?.flags.instruments = kind == .instrument;
            const first = try wholeOf(s);
            var store = Store.init(t.allocator);
            defer store.deinit();
            // the module's arena fails with it: that is where the new cells come from
            var fail = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = k });
            const arena = &s.module.?.arena;
            const own = arena.child_allocator;
            arena.child_allocator = fail.allocator();
            defer arena.child_allocator = own;
            moveSlot(fail.allocator(), s, &store, kind, 1, 4, true, 1) catch |err| {
                try t.expectEqual(error.OutOfMemory, err);
                try t.expectEqual(first, try wholeOf(s));
                try t.expectEqual(@as(u64, 0), store.edits);
                continue;
            };
            try t.expect(k >= 4); // the four packages, and the cells
            done = true;
            break;
        }
        try t.expect(done);
    }
}

test "XXXIV.4: a P## that goes back alone: its I## stays on the number until its own part is taken" {
    const s = try moveBed();
    defer s.destroy();
    const m = s.module.?;
    m.flags.instruments = true;
    _ = try m.appendSampleAt(4, "five", "5.wav", 9000, 1, &.{ 5, 6, 7 });
    const first = try wholeOf(s);
    var store = Store.init(t.allocator);
    defer store.deinit();
    const p2 = undo.Scope{ .sample = 1 };
    const p5 = undo.Scope{ .sample = 4 };
    const ins2 = undo.Scope{ .it_instrument = 1 };
    const k4 = undo.Scope{ .dusk = 3 };
    try moveSlot(t.allocator, s, &store, .sample, 1, 4, false, 1);
    // P02 gets a newer step
    store.push(p2, .{ .smp_field = @intFromEnum(smpedit.Field.c5speed) }, .{ .word = m.samples[1].c5speed }, .{ .word = 5000 }, 2);
    smpedit.store(&m.samples[1], .c5speed, 5000);
    store.closeRun();

    const u = store.take(p5, .undo).?;
    try t.expect(!u.what.whole);
    try t.expectEqual(undo.Hold{ .scope = p2, .why = .covered }, u.what.hold.?);
    try t.expect(putAll(s, &store, u));
    // "five" stands in both, "two" in neither, and I02 still says 05
    try t.expectEqualStrings("five", m.samples[4].name);
    try t.expectEqualStrings("five", m.samples[1].name);
    try t.expectEqual(@as(u8, 5), m.instruments[1].note_map[0].sample);
    try t.expectEqual(@as(u8, 5), s.dusk_bank[3].sample);
    // P02: its own step, then its part: "two" is back, and I02 does not play it yet
    for (0..2) |_| try t.expect(putAll(s, &store, store.take(p2, .undo).?));
    try t.expectEqualStrings("two", m.samples[1].name);
    try t.expectEqual(@as(u8, 5), m.instruments[1].note_map[0].sample);
    // ... until ^Z on I02 and on K04 take theirs
    for ([_]undo.Scope{ ins2, k4 }) |at| {
        const x = store.take(at, .undo).?;
        try t.expect(!x.what.whole);
        try t.expectEqualStrings("MOVE", undo.verbOf(x.own()).?);
        try t.expect(putAll(s, &store, x));
    }
    try t.expectEqual(first, try wholeOf(s));
}

test "XXXIV.4: two moves one after the other, undone in any order the lines allow: the synth slot is back on its patch" {
    // DUST1 plays D02: D02 > D05, then D05 > D07, and D01 > D09 beside it
    const s = try moveBed();
    defer s.destroy();
    const first = try wholeOf(s);
    var store = Store.init(t.allocator);
    defer store.deinit();
    try moveSlot(t.allocator, s, &store, .dust, 1, 4, false, 1);
    try moveSlot(t.allocator, s, &store, .dust, 4, 6, false, 1);
    try moveSlot(t.allocator, s, &store, .dust, 0, 8, false, 1);
    try t.expectEqual(@as(u8, 6), s.rig.dust[0].patch);
    const slot = undo.Scope{ .synth = .{ .bank = .dust, .slot = 0 } };
    // D02's part first, alone; then whatever each line has
    try t.expect(!store.next(.{ .dust = 1 }, .undo).?.whole);
    for ([_]undo.Scope{ .{ .dust = 1 }, .{ .dust = 6 }, slot, .{ .dust = 4 }, .{ .dust = 8 }, .{ .synth = .{ .bank = .dust, .slot = 2 } } }) |at|
        while (store.take(at, .undo)) |u| try t.expect(putAll(s, &store, u));
    try t.expectEqual(first, try wholeOf(s));
    try t.expect(store.isClean());
}
