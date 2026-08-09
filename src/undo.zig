//! THE UNDO STORE — document state, not view state (which is why it
//! lives here beside project.zig and not in src/ui/). movy-free, no
//! atomics: the audio thread never sees this, the UI thread owns it
//! outright. Tested from src/player_tests.zig with the other reducers.
//!
//! THE MODEL (docs/DESIGN.md — DECISION RECORD, the undo model):
//!
//! - **THE SCOPE IS THE TARGET, NOT THE PAGE.** One logical stack per
//!   thing-being-edited — per pattern, per instrument, per sample, the
//!   orderlist, the cockpit. Never one global stack (it would undo
//!   something you cannot see) and never one per screen (same bug, one
//!   level down: shape S01, tweak S02, come back, undo -> you undid
//!   S02). main.zig's `undoScope()` derives the key from the cursor,
//!   the same way `editTarget()` already derives what a keystroke edits.
//! - **A RECORD IS A PATCH** — `{addr, before, after}`. Not an inverse
//!   op (someone always forgets what the op dragged along), not a
//!   document snapshot (a pattern is 64x64 cells). The editors already
//!   return the new value AS A VALUE and the old one is one dereference
//!   away at the apply site, so undo writes `before`, redo writes
//!   `after`, and it is the same code walking two directions.
//! - **ONE GESTURE IS ONE STEP.** A run stays open while the caller's
//!   `run` key is unchanged — it fingerprints the cursor, so any move
//!   closes the run — and `closeRun()` ends it for everything else (any
//!   other verb, the popup, undo itself). So `4` `8` into a hex field
//!   is ONE undo, a note entry is one (it auto-advances), five
//!   Shift+Ups are one. No timers: deterministic, therefore testable.
//! - **NO BRANCHES.** A new edit truncates the redo tail, per scope.
//!
//! Bounded on purpose: CAP_SCOPES stacks, LRU-evicted whole, each
//! holding CAP_RECORDS records (~16 KB a stack, allocated on first
//! use). Losing the oldest history is what every bounded undo does;
//! losing it silently in the MIDDLE is not, which is why an allocation
//! failure clears the whole scope instead of leaving a hole.

const std = @import("std");
const itf = @import("it/format.zig");
const swmod = @import("sid/swmod.zig");

pub const CAP_RECORDS: usize = 256;
pub const CAP_SCOPES: usize = 64;

// ---------------------------------------------------------------- scope

/// Where a SID instrument lives — the loose .swi pool (S##) or the
/// module's own bank (W##). The scope carries it so a stack can name
/// itself without asking the session anything.
pub const Bank = enum { pool, swm };

pub const Scope = union(enum) {
    it_pattern: u16, // SD columns included — they ARE IT cells
    swm_pattern: u16, // .swm pattern (tracks share patterns)
    swi: struct { bank: Bank, idx: u16 },
    sample: u16, // P## slot
    it_instrument: u16, // I## — when the instrument editor lands
    orders, // the .it orderlist
    channels, // the .it per-channel pan/volume/mute table
    /// One .swm track's sequence — per (subtune, track), because a
    /// subtune IS another set of orderlists and undoing across that
    /// border would edit a list you cannot see.
    swm_seq: struct { sub: u8, trk: u8 },
    /// THE RACK as a LIST (II.3) — the delete verbs' home. One stack
    /// for every rack delete, ON PURPOSE: strict LIFO means each
    /// delete package unwinds in exactly the world it was made in
    /// (no package ever needs renumbering by a later delete). The
    /// cursor reaches it from the rack's button row / an empty rack —
    /// and ^Z on a rack slot with no history of its own falls through
    /// to here (main.zig's rule).
    rack,
    project, // the cockpit
    /// THE MIXER (M17) — one scope for the whole console, exactly as
    /// `.channels` is one scope for the whole table: the room is one
    /// target. Room knobs (faders, EQs) and the per-SID-voice mutes
    /// (a `.zon` fact — the `.it`'s bit 7 on SID-bound channels is
    /// the pan-disable interchange convention, NOT a user mute).
    mixer,
    /// The SWM's CHORD TABLE (IV.4) — one table, one target, the
    /// `.orders` precedent: every W## shares it, so per-chord scopes
    /// would split one document across thirty-two histories.
    swm_chords,
};

/// Which unit inside the scope the record names. The scope says WHICH
/// pattern; this says which cell of it.
pub const Addr = union(enum) {
    cell: struct { row: u16, chan: u8 },
    swrow: u16,
    ins_byte: u8, // offset into SwInstrument.data
    ins_whole, // a structural table op republished the instrument
    smp_field: u8, // @intFromEnum(smpedit.Field)
    smp_name,
    order: u16, // one position's byte — a typed pattern number
    /// The WHOLE orderlist, as a blob. Structural ops (insert, delete)
    /// move every byte after the cursor and renumber nothing else, so
    /// there is no patch smaller than the list — and at 256 bytes the
    /// list IS small. Value edits stay `.order` records so the history
    /// popup can still read "ORDER 003  02 > 05".
    orders_all,
    /// How many patterns the module has. The arena never frees, so
    /// creating one and taking it back is a LENGTH — and a redo
    /// re-exposes the same slot with whatever was written into it.
    /// Rides with the `.orders` scope because "another section" is one
    /// gesture on the order list, not two.
    pattern_count: u16,
    /// The WHOLE SWM sequence, as a blob (`.swm_seq` scope). An entry
    /// is one OR two bytes and every structural edit relocates jump
    /// operands, so there is no patch smaller than the list — and at
    /// ≤ 126 bytes the list is smaller than the IT one. `describe`
    /// diffs the two blobs back into a readable line.
    seq_all,
    chan_field: struct { chan: u8, field: u8 }, // @intFromEnum(ordedit.ChanField)
    proj_field: u8,
    // ---- the I## editor (I.2b) --------------------------------------
    ii_field: u8, // @intFromEnum(insedit.Field); .word holds an i32 bitcast
    ii_name,
    /// One note-map row (the played note, 0..119). The value is the
    /// row's two bytes packed as a word: note << 8 | sample.
    ii_map: u8,
    /// The whole 120-entry map as a blob ('a' spreads one row's
    /// relation over every key — no patch is smaller than the map).
    ii_map_all,
    /// One of the instrument's three envelopes (0 vol, 1 pan, 2
    /// pitch), as an `Envelope.pack` blob — a node edit moves a point,
    /// an insert moves the tail AND the band indices, so the whole
    /// value is the honest patch (the `.seq_all` argument, again; at
    /// 81 bytes it is small). `describe` diffs the two blobs back into
    /// one readable line.
    ii_env: u8,
    // ---- the mixer (M17) --------------------------------------------
    /// One SID voice's mute (chip*3+voice, 0..11) — a `.zon` room
    /// fact; the value is a `.byte` 0/1.
    sid_mute: u8,
    /// One room fader (0 = IT-SUM, 1..4 = chip, 5 = MASTER); the
    /// value is a `.fader` — on/off and dB travel as ONE record, so
    /// arming-by-nudge undoes as one gesture.
    mix_fader: u8,
    /// One chip's pan pot (the rig's fact, edited on the console);
    /// the value is a `.word` carrying the i8 as a bitcast i32.
    mix_chip_pan: u8,
    /// A strip EQ (0 = IT-SUM, 1..4 = chip, 5 = MASTER — mix_fader's
    /// own numbering); the value is an `.eq` — on/off and all three
    /// bands travel as ONE record, the fader's arm-by-nudge rule.
    mix_eq: u8,
    /// A channel strip's EQ (the channel index).
    mix_chan_eq: u8,
    /// The master compressor (I.3e — there is exactly one); the value
    /// is a `.comp`, whole-state like the EQ's.
    mix_comp,
    /// The master limiter; the value is a `.lim`.
    mix_lim,
    // ---- the snapshot class (II.2) ----------------------------------
    /// An IT pattern's LENGTH (`.it_pattern` scope names which). The
    /// value is a `.pat_geo` — the arena never frees, so {rows, cells}
    /// restores a resize verbatim: two words, no copy. STRUCTURAL: the
    /// apply runs inside the device-stopped cycle (the audio thread
    /// walks pattern cells, and this record moves the pointer).
    pat_len,
    /// An SWM pattern's LENGTH (`.swm_pattern` scope). The value is a
    /// `.blob` of the whole row payload (4 bytes a row), because a
    /// shrink drops rows the undo must bring back — and patterns are
    /// capacity-backed since II.2, so the apply is LIVE (setSeq's
    /// discipline), no cycle.
    swm_pat_len,
    /// A rack DELETE (II.3, `.rack` scope): `before` is a `.blob`
    /// holding a packed `RackDel` — the object verbatim, its slot, and
    /// the coordinates of every reference the delete emptied — and
    /// `after` is `.none`. STRUCTURAL (the apply tears the graph down).
    rack_del,
    /// The WHOLE packed chord table (IV.4, `.swm_chords` scope), as a
    /// blob both ways — every structural chord edit moves the bases,
    /// so there is no patch smaller than the table, and at ≤ 255
    /// bytes the table is small. LIVE (setChords, no cycle).
    chords_all,
};

/// Which rack list a delete package belongs to. `.swi` is the loose
/// pool (S##); `.swm_inst` the module's own bank (W##, IV.1) — its
/// references are SWM pattern ROWS, not IT cells.
pub const RackKind = enum(u8) { sample, instrument, swi, swm_inst };

/// II.3's delete package — everything a rack delete owes the history.
/// `pack` writes explicit little-endian bytes; `unpack` returns views
/// INTO the blob (records outlive nothing — the store owns the bytes).
/// The object bytes are the struct VERBATIM (in-process only: arena
/// pointers inside stay valid because the arena never frees, and file
/// operations clear every scope).
pub const RackDel = struct {
    kind: RackKind,
    at: u16, // 0-based slot the object left
    dirty: bool = false, // swi only: the pool's unsaved-edit flag
    /// Did pattern cells participate at DELETE time? Recorded, not
    /// derived: the SOUNDS mode can flip between the delete and its
    /// undo, and the ins column's namespace flips with it — the undo
    /// must mirror the renumbering that HAPPENED, not the one the
    /// current mode would do.
    cells_on: bool = false,
    name: []const u8 = "", // display name at delete time (the popup line)
    obj: []const u8 = "", // raw struct bytes
    path: []const u8 = "", // swi only: the pool path
    file: []const u8 = "", // swi only: the pool's file basename
    cells: []const u8 = "", // n*6: (pat u16, row u16, chan u16) emptied
    maps: []const u8 = "", // n*6: (ins u16, key u16, 0) emptied

    pub const Coord = struct { a: u16, b: u16, c: u16 };

    pub fn nCells(self: *const RackDel) usize {
        return self.cells.len / 6;
    }
    pub fn nMaps(self: *const RackDel) usize {
        return self.maps.len / 6;
    }
    pub fn cellAt(self: *const RackDel, i: usize) Coord {
        return coordAt(self.cells, i);
    }
    pub fn mapAt(self: *const RackDel, i: usize) Coord {
        return coordAt(self.maps, i);
    }
    fn coordAt(bytes: []const u8, i: usize) Coord {
        const o = i * 6;
        return .{
            .a = std.mem.readInt(u16, bytes[o..][0..2], .little),
            .b = std.mem.readInt(u16, bytes[o + 2 ..][0..2], .little),
            .c = std.mem.readInt(u16, bytes[o + 4 ..][0..2], .little),
        };
    }

    /// The slot's rack label at delete time ("P05" / "I03" / "S02") —
    /// hex since VII.2, the number the rack itself shows.
    pub fn slotText(self: *const RackDel, buf: []u8) []const u8 {
        const c: u8 = switch (self.kind) {
            .sample => 'P',
            .instrument => 'I',
            .swi => 'S',
            .swm_inst => 'W',
        };
        return std.fmt.bufPrint(buf, "{c}{X:0>2}", .{ c, self.at + 1 }) catch "?";
    }

    pub fn pack(self: *const RackDel, gpa: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .{};
        errdefer out.deinit(gpa);
        try out.append(gpa, @intFromEnum(self.kind));
        try appendInt(&out, gpa, self.at);
        try out.append(gpa, @intFromBool(self.dirty));
        try out.append(gpa, @intFromBool(self.cells_on));
        try appendInt(&out, gpa, @as(u16, @intCast(self.name.len)));
        try appendInt(&out, gpa, @as(u16, @intCast(self.obj.len)));
        try appendInt(&out, gpa, @as(u16, @intCast(self.path.len)));
        try appendInt(&out, gpa, @as(u16, @intCast(self.file.len)));
        try appendInt(&out, gpa, @as(u32, @intCast(self.cells.len)));
        try appendInt(&out, gpa, @as(u32, @intCast(self.maps.len)));
        try out.appendSlice(gpa, self.name);
        try out.appendSlice(gpa, self.obj);
        try out.appendSlice(gpa, self.path);
        try out.appendSlice(gpa, self.file);
        try out.appendSlice(gpa, self.cells);
        try out.appendSlice(gpa, self.maps);
        return out.toOwnedSlice(gpa);
    }

    fn appendInt(out: *std.ArrayList(u8), gpa: std.mem.Allocator, v: anytype) !void {
        var b: [@sizeOf(@TypeOf(v))]u8 = undefined;
        std.mem.writeInt(@TypeOf(v), &b, v, .little);
        try out.appendSlice(gpa, &b);
    }

    pub fn unpack(bytes: []const u8) ?RackDel {
        if (bytes.len < 21) return null; // the fixed header
        var d = RackDel{
            .kind = std.meta.intToEnum(RackKind, bytes[0]) catch return null,
            .at = std.mem.readInt(u16, bytes[1..3], .little),
            .dirty = bytes[3] != 0,
            .cells_on = bytes[4] != 0,
        };
        const name_len = std.mem.readInt(u16, bytes[5..7], .little);
        const obj_len = std.mem.readInt(u16, bytes[7..9], .little);
        const path_len = std.mem.readInt(u16, bytes[9..11], .little);
        const file_len = std.mem.readInt(u16, bytes[11..13], .little);
        const cells_len = std.mem.readInt(u32, bytes[13..17], .little);
        const maps_len = std.mem.readInt(u32, bytes[17..21], .little);
        var o: usize = 21;
        const total = @as(usize, name_len) + obj_len + path_len + file_len + cells_len + maps_len;
        if (bytes.len < o + total) return null;
        d.name = bytes[o..][0..name_len];
        o += name_len;
        d.obj = bytes[o..][0..obj_len];
        o += obj_len;
        d.path = bytes[o..][0..path_len];
        o += path_len;
        d.file = bytes[o..][0..file_len];
        o += file_len;
        d.cells = bytes[o..][0..cells_len];
        o += cells_len;
        d.maps = bytes[o..][0..maps_len];
        return d;
    }
};

/// The unit's whole value. Anything bigger than a scalar rides a blob
/// the store owns and frees (whole instruments, a scope snapshot).
pub const Value = union(enum) {
    none,
    cell: itf.Cell,
    swrow: swmod.Row,
    byte: u8,
    word: u32,
    blob: []const u8,
    /// a room fader's whole state (M17) — on/off + dB as one value
    fader: struct { on: bool, db: f32 },
    /// a room EQ's whole state (I.3c) — same one-value argument
    eq: struct { on: bool, lo: f32, mid: f32, hi: f32 },
    /// the master compressor's whole state (I.3e) — arm + nudge is
    /// one record, one gesture (the EQ's rule)
    comp: struct { on: bool, thr: f32, ratio: f32, atk: f32, rel: f32, mk: f32 },
    /// the master limiter's whole state
    lim: struct { on: bool, ceil: f32 },
    /// an IT pattern's whole geometry (II.2): a POINTER into the
    /// module arena, which never frees — so this is a snapshot that
    /// costs two words. NOT store-owned (take/release pass it through);
    /// file operations clear every scope before the arena dies.
    pat_geo: struct { rows: u16, cells: []itf.Cell },
};

pub const Record = struct {
    addr: Addr,
    before: Value,
    after: Value,
    /// Records sharing a group undo together (a compound op). Every
    /// plain edit gets its own.
    group: u32 = 0,
};

pub const Dir = enum { undo, redo };

/// Where the history lives when it does not live here (Store.elsewhere).
pub const Elsewhere = struct { scope: Scope, n: usize };

/// One scope's history, oldest first: `recs[0..cursor]` have been DONE
/// (undoable), `recs[cursor..len]` have been UNDONE (redoable).
pub const View = struct {
    recs: []const Record = &.{},
    cursor: usize = 0,
};

const Stack = struct {
    scope: Scope,
    stamp: u64 = 0, // LRU
    recs: [CAP_RECORDS]Record = undefined,
    len: usize = 0,
    cursor: usize = 0,
    open: bool = false, // the top record is still taking keystrokes
    run: u64 = 0, // the caller's cursor fingerprint for that run
};

pub const Store = struct {
    gpa: std.mem.Allocator,
    stacks: [CAP_SCOPES]?*Stack = @splat(null),
    clock: u64 = 0,
    group_seq: u32 = 0,
    /// The cursor fingerprint the open gesture belongs to (noteCursor).
    open_run: u64 = 0,
    /// While set, pushes share one group id — a compound edit whose
    /// stores must go back TOGETHER (smpedit's ordered multi-store).
    group_hold: bool = false,
    /// Bytes held in record blobs — a budget the snapshot classes will
    /// want; zero while only patches are recorded.
    blob_bytes: usize = 0,
    /// SAVE-POINT TRACKING (II.4): how far the document has walked
    /// from the last save, in RECORDS — +1 for every new or redone
    /// record, −1 for every undone one. 0 = the document IS the saved
    /// one (so the `*` can disappear when you undo back to it).
    /// Negative = BELOW the save point (undone past it).
    unsaved: i64 = 0,
    /// The counter lost its meaning until the next save: an edit
    /// BRANCHED below the save point (its redo path back is gone), or
    /// a record was lost where an edit landed (push's OOM clear).
    tainted: bool = false,

    pub fn init(gpa: std.mem.Allocator) Store {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Store) void {
        for (&self.stacks) |*slot| {
            if (slot.*) |st| {
                self.freeRange(st, 0, st.len);
                self.gpa.destroy(st);
            }
            slot.* = null;
        }
    }

    // ------------------------------------------------------------ push

    /// Record one edit. `run` fingerprints the caller's cursor: while it
    /// is unchanged and the address matches, the keystroke folds into
    /// the open record instead of starting a new one (ONE GESTURE IS ONE
    /// STEP). Best-effort — an allocation failure clears that scope
    /// rather than leaving a hole in its history.
    pub fn push(
        self: *Store,
        scope: Scope,
        addr: Addr,
        before: Value,
        after: Value,
        run: u64,
    ) void {
        const st = self.stackFor(scope) orelse return;
        st.stamp = self.tick();
        self.open_run = run; // the gesture noteCursor will watch

        // fold into the open run?
        if (st.open and st.run == run and st.len > 0 and st.cursor == st.len and
            std.meta.eql(st.recs[st.len - 1].addr, addr))
        {
            const top = &st.recs[st.len - 1];
            const taken = self.take(after) catch {
                // the edit APPLIED but its record is gone: the counter
                // can no longer prove cleanliness (II.4)
                self.tainted = true;
                self.clearScope(scope);
                return;
            };
            self.release(&top.after);
            top.after = taken;
            return;
        }

        self.closeRun();
        const b = self.take(before) catch {
            self.tainted = true;
            self.clearScope(scope);
            return;
        };
        const a = self.take(after) catch {
            var tmp = b;
            self.release(&tmp);
            self.tainted = true;
            self.clearScope(scope);
            return;
        };
        // II.4: a NEW record while below the save point destroys the
        // redo path back to it — dirty until the next save, whatever
        // the counter says from here
        if (self.unsaved < 0) self.tainted = true;
        self.unsaved += 1;

        // NO BRANCHES: a new edit drops whatever was undone
        if (st.cursor < st.len) {
            self.freeRange(st, st.cursor, st.len);
            st.len = st.cursor;
        }
        if (st.len == CAP_RECORDS) {
            self.freeRange(st, 0, 1);
            std.mem.copyForwards(Record, st.recs[0 .. CAP_RECORDS - 1], st.recs[1..CAP_RECORDS]);
            st.len -= 1;
            st.cursor -|= 1;
        }
        if (!self.group_hold) self.group_seq +%= 1;
        st.recs[st.len] = .{ .addr = addr, .before = b, .after = a, .group = self.group_seq };
        st.len += 1;
        st.cursor = st.len;
        st.open = true;
        st.run = run;
    }

    /// Ops that must undo TOGETHER: every push until endGroup shares one
    /// group id, and step() hands the whole run back at once. Undo
    /// applies it in reverse — which is the correct inverse of an
    /// ordered write (smpedit lands a loop window before the switch that
    /// arms it, so the switch must come off before the window moves).
    pub fn beginGroup(self: *Store) void {
        if (self.group_hold) return;
        self.group_seq +%= 1;
        self.group_hold = true;
    }

    pub fn endGroup(self: *Store) void {
        self.group_hold = false;
    }

    /// End the open gesture: the next edit starts a new record even on
    /// the same cell. Called for any cursor move, any other verb, the
    /// popup, and undo/redo themselves.
    pub fn closeRun(self: *Store) void {
        for (self.stacks) |slot| {
            if (slot) |st| st.open = false;
        }
    }

    // ------------------------------------------------------------ walk

    /// The next group to apply, oldest-first as stored. UNDO hands back
    /// the group below the cursor (apply it in REVERSE, writing
    /// `before`); REDO hands back the group at the cursor (apply it
    /// forward, writing `after`). The cursor moves here, so the caller
    /// applies what it is given and nothing else. null = nothing to do.
    ///
    /// The slice points into the stack and stays valid until the next
    /// push — apply it before recording anything new.
    pub fn step(self: *Store, scope: Scope, dir: Dir) ?[]const Record {
        const st = self.find(scope) orelse return null;
        st.stamp = self.tick();
        st.open = false;
        switch (dir) {
            .undo => {
                if (st.cursor == 0) return null;
                const g = st.recs[st.cursor - 1].group;
                var i = st.cursor;
                while (i > 0 and st.recs[i - 1].group == g) i -= 1;
                const out = st.recs[i..st.cursor];
                st.cursor = i;
                self.unsaved -= @intCast(out.len); // II.4: toward the save
                return out;
            },
            .redo => {
                if (st.cursor >= st.len) return null;
                const g = st.recs[st.cursor].group;
                var i = st.cursor;
                while (i < st.len and st.recs[i].group == g) i += 1;
                const out = st.recs[st.cursor..i];
                st.cursor = i;
                self.unsaved += @intCast(out.len);
                return out;
            },
        }
    }

    // ------------------------------------------------ save point (II.4)

    /// A save happened: the document AS IT IS is the reference the `*`
    /// measures against from now on. Ends the open gesture too — a
    /// keystroke folding across a save would move the document without
    /// moving the counter.
    pub fn markSaved(self: *Store) void {
        self.unsaved = 0;
        self.tainted = false;
        self.closeRun();
    }

    /// Is the document provably the saved one? Counting covers every
    /// RECORDED edit; anything unrecorded is the session's sticky flag
    /// (imports, structural ops without records), OR'd in by the caller.
    pub fn isClean(self: *const Store) bool {
        return self.unsaved == 0 and !self.tainted;
    }

    /// How many steps each direction — for the status line's signpost
    /// ("nothing to undo in PATTERN 04 (12 steps in PATTERN 03)").
    pub fn depth(self: *const Store, scope: Scope, dir: Dir) usize {
        const st = self.findConst(scope) orelse return 0;
        return switch (dir) {
            .undo => st.cursor,
            .redo => st.len - st.cursor,
        };
    }

    /// How many PRESSES each direction — groups count once. `depth`
    /// counts records, which is what the popup lists; this is what
    /// "(3 more)" in the status line means.
    pub fn steps(self: *const Store, scope: Scope, dir: Dir) usize {
        const st = self.findConst(scope) orelse return 0;
        const from: usize = if (dir == .undo) 0 else st.cursor;
        const to: usize = if (dir == .undo) st.cursor else st.len;
        var n: usize = 0;
        var i = from;
        while (i < to) : (i += 1) {
            if (i == from or st.recs[i].group != st.recs[i - 1].group) n += 1;
        }
        return n;
    }

    /// The scope's history for the popup. Never allocates.
    pub fn view(self: *const Store, scope: Scope) View {
        const st = self.findConst(scope) orelse return .{};
        return .{ .recs = st.recs[0..st.len], .cursor = st.cursor };
    }

    /// The most recently touched OTHER scope that still has history.
    /// This is the signpost half of per-target undo: pressing ^Z where
    /// there is nothing to undo must say where the history IS, or a
    /// safe no-op reads as a broken key.
    pub fn elsewhere(self: *const Store, not: Scope, dir: Dir) ?Elsewhere {
        var best: ?*const Stack = null;
        for (self.stacks) |slot| {
            const st = slot orelse continue;
            if (std.meta.eql(st.scope, not)) continue;
            const n = switch (dir) {
                .undo => st.cursor,
                .redo => st.len - st.cursor,
            };
            if (n == 0) continue;
            if (best == null or st.stamp > best.?.stamp) best = st;
        }
        const b = best orelse return null;
        return .{
            .scope = b.scope,
            .n = switch (dir) {
                .undo => b.cursor,
                .redo => b.len - b.cursor,
            },
        };
    }

    /// The cursor moved: end any open gesture, so the next keystroke on
    /// the same field starts a new record instead of folding into the
    /// one left behind. Called once a frame with `undoRun(st)` — the
    /// caller's cursor fingerprint.
    pub fn noteCursor(self: *Store, run: u64) void {
        if (run == self.open_run) return;
        self.open_run = run;
        self.closeRun();
    }

    // ----------------------------------------------------------- clear

    pub fn clearScope(self: *Store, scope: Scope) void {
        for (&self.stacks) |*slot| {
            const st = slot.* orelse continue;
            if (!std.meta.eql(st.scope, scope)) continue;
            self.freeRange(st, 0, st.len);
            self.gpa.destroy(st);
            slot.* = null;
            return;
        }
    }

    /// Every scope of one kind — what a verb that RENUMBERS a namespace
    /// owes the history when it cannot carry it along (see the contract
    /// in docs/DESIGN.md).
    pub fn clearKind(self: *Store, tag: std.meta.Tag(Scope)) void {
        for (&self.stacks) |*slot| {
            const st = slot.* orelse continue;
            if (st.scope != tag) continue;
            self.freeRange(st, 0, st.len);
            self.gpa.destroy(st);
            slot.* = null;
        }
    }

    /// A new document: nothing that came before means anything now —
    /// the save-point counter included (a fresh document is clean).
    pub fn clearAll(self: *Store) void {
        self.deinit();
        self.unsaved = 0;
        self.tainted = false;
    }

    // -------------------------------------- the renumber pass (II.3)
    //
    // "A verb that RENUMBERS a namespace renumbers the undo records in
    // the SAME pass" (M14, rule 3) — or a replayed record repoints a
    // note at a different sound. The delete verbs call these with
    // `.redo` when deleting and `.undo` when taking a delete back.
    // Map, delete direction: ==gone -> 0 (emptied, like the document),
    // >gone -> -1. Inverse: >=gone -> +1; the emptied stay 0 — the
    // DOCUMENT's own cells come back via the package's coordinate
    // list, while a record that named the deleted sound decays to
    // "none" (it can never again point at a DIFFERENT sound, which is
    // the rule's whole point).

    fn renumRef(v: u8, gone: u8, dir: Dir) u8 {
        return switch (dir) {
            .redo => if (v == gone) 0 else if (v > gone) v - 1 else v,
            .undo => if (v >= gone) v + 1 else v,
        };
    }

    /// Re-key one scope (a slot's history follows its object when a
    /// delete shifts the list). The caller walks in an order that
    /// keeps targets vacant; a stale survivor at `to` is dropped.
    pub fn renameScope(self: *Store, from: Scope, to: Scope) void {
        const st = self.find(from) orelse return;
        self.clearScope(to);
        st.scope = to;
    }

    /// Every `.cell` record on the channels in `chan_mask` (bit ch =
    /// that channel's ins byte speaks the deleted namespace) with
    /// 0 < ins <= max_ins gets the map. Both values of every record —
    /// before and after alike replay into the renumbered world.
    pub fn renumberCells(self: *Store, chan_mask: u64, max_ins: u8, gone: u8, dir: Dir) void {
        for (self.stacks) |slot| {
            const st = slot orelse continue;
            if (st.scope != .it_pattern) continue;
            for (st.recs[0..st.len]) |*rec| {
                if (rec.addr != .cell) continue;
                const ch = rec.addr.cell.chan;
                if (ch >= 64 or (chan_mask >> @intCast(ch)) & 1 == 0) continue;
                inline for ([2]*Value{ &rec.before, &rec.after }) |vp| {
                    switch (vp.*) {
                        .cell => |*c| if (c.ins != 0 and c.ins <= max_ins) {
                            c.ins = renumRef(c.ins, gone, dir);
                        },
                        else => {},
                    }
                }
            }
        }
    }

    /// Every note-map record's SAMPLE reference (`.ii_map` words and
    /// `.ii_map_all` blobs) gets the map — a P## delete renumbers what
    /// instrument maps point at.
    pub fn renumberMapSamples(self: *Store, gone: u8, dir: Dir) void {
        for (self.stacks) |slot| {
            const st = slot orelse continue;
            if (st.scope != .it_instrument) continue;
            for (st.recs[0..st.len]) |*rec| {
                switch (rec.addr) {
                    .ii_map => {
                        inline for ([2]*Value{ &rec.before, &rec.after }) |vp| {
                            switch (vp.*) {
                                .word => |*w| {
                                    const smp: u8 = @intCast(w.* & 0xFF);
                                    if (smp != 0)
                                        w.* = (w.* & ~@as(u32, 0xFF)) | renumRef(smp, gone, dir);
                                },
                                else => {},
                            }
                        }
                    },
                    .ii_map_all => {
                        inline for ([2]*Value{ &rec.before, &rec.after }) |vp| {
                            switch (vp.*) {
                                // the blob is store-owned heap: mutable
                                .blob => |b| if (b.len % @sizeOf(itf.NoteMapEntry) == 0) {
                                    const entries = std.mem.bytesAsSlice(
                                        itf.NoteMapEntry,
                                        @constCast(b),
                                    );
                                    for (entries) |*e| {
                                        if (e.sample != 0)
                                            e.sample = renumRef(e.sample, gone, dir);
                                    }
                                },
                                else => {},
                            }
                        }
                    },
                    else => {},
                }
            }
        }
    }

    /// Every SWM-pattern record's INSTRUMENT reference gets the map —
    /// the W## delete's own pass (IV.1). Two record shapes carry ins
    /// bytes: `.swrow` values, and `.swm_pat_len` blobs (4 explicit
    /// bytes a row, byte 1 the ins). The namespace caps at $3E — $3F
    /// is legato and $40+ small-FX, bytes that only LOOK like refs.
    pub fn renumberSwmRows(self: *Store, gone: u8, dir: Dir) void {
        const max_ins: u8 = 0x3E;
        for (self.stacks) |slot| {
            const st = slot orelse continue;
            if (st.scope != .swm_pattern) continue;
            for (st.recs[0..st.len]) |*rec| {
                switch (rec.addr) {
                    .swrow => {
                        inline for ([2]*Value{ &rec.before, &rec.after }) |vp| {
                            switch (vp.*) {
                                .swrow => |*r| if (r.ins != 0 and r.ins <= max_ins) {
                                    r.ins = renumRef(r.ins, gone, dir);
                                },
                                else => {},
                            }
                        }
                    },
                    .swm_pat_len => {
                        inline for ([2]*Value{ &rec.before, &rec.after }) |vp| {
                            switch (vp.*) {
                                // the blob is store-owned heap: mutable
                                .blob => |b| {
                                    const rows = @constCast(b);
                                    var i: usize = 1;
                                    while (i < rows.len) : (i += 4) {
                                        if (rows[i] != 0 and rows[i] <= max_ins)
                                            rows[i] = renumRef(rows[i], gone, dir);
                                    }
                                },
                                else => {},
                            }
                        }
                    },
                    else => {},
                }
            }
        }
    }

    // -------------------------------------------------------- internals

    fn tick(self: *Store) u64 {
        self.clock += 1;
        return self.clock;
    }

    fn find(self: *Store, scope: Scope) ?*Stack {
        for (self.stacks) |slot| {
            const st = slot orelse continue;
            if (std.meta.eql(st.scope, scope)) return st;
        }
        return null;
    }

    fn findConst(self: *const Store, scope: Scope) ?*const Stack {
        for (self.stacks) |slot| {
            const st = slot orelse continue;
            if (std.meta.eql(st.scope, scope)) return st;
        }
        return null;
    }

    /// The scope's stack, created on first edit; when all CAP_SCOPES are
    /// live the least recently touched one goes.
    fn stackFor(self: *Store, scope: Scope) ?*Stack {
        if (self.find(scope)) |st| return st;
        var free: ?usize = null;
        var oldest: usize = 0;
        var oldest_stamp: u64 = std.math.maxInt(u64);
        for (self.stacks, 0..) |slot, i| {
            if (slot) |st| {
                if (st.stamp < oldest_stamp) {
                    oldest_stamp = st.stamp;
                    oldest = i;
                }
            } else if (free == null) free = i;
        }
        const idx = free orelse blk: {
            const st = self.stacks[oldest].?;
            self.freeRange(st, 0, st.len);
            self.gpa.destroy(st);
            self.stacks[oldest] = null;
            break :blk oldest;
        };
        const st = self.gpa.create(Stack) catch return null;
        st.* = .{ .scope = scope };
        self.stacks[idx] = st;
        return st;
    }

    /// Blobs belong to the store: a pushed one is copied in, and freed
    /// with the record that held it.
    fn take(self: *Store, v: Value) !Value {
        return switch (v) {
            .blob => |b| blk: {
                const copy = try self.gpa.dupe(u8, b);
                self.blob_bytes += copy.len;
                break :blk .{ .blob = copy };
            },
            else => v,
        };
    }

    fn release(self: *Store, v: *Value) void {
        switch (v.*) {
            .blob => |b| {
                self.blob_bytes -= b.len;
                self.gpa.free(b);
            },
            else => {},
        }
        v.* = .none;
    }

    fn freeRange(self: *Store, st: *Stack, from: usize, to: usize) void {
        var i = from;
        while (i < to) : (i += 1) {
            self.release(&st.recs[i].before);
            self.release(&st.recs[i].after);
        }
    }
};

// ------------------------------------------------------------- describe

/// A scope's name, as the popup titles it and the status line names it.
pub fn scopeName(scope: Scope, buf: []u8) []const u8 {
    return switch (scope) {
        .it_pattern => |p| std.fmt.bufPrint(buf, "PATTERN {X:0>2}", .{p}) catch "PATTERN",
        // 1-BASED, like every SWM-side surface: patterns[0] IS pattern
        // number 1 (the captions, the matrix, ^G all agree — s25)
        .swm_pattern => |p| std.fmt.bufPrint(buf, "SW PHRASE {X:0>2}", .{p + 1}) catch "SW PHRASE",
        // the rack's own labels, hex like the rack (VII.2)
        .swi => |s| std.fmt.bufPrint(buf, "{c}{X:0>2}", .{
            @as(u8, if (s.bank == .pool) 'S' else 'W'),
            s.idx + 1,
        }) catch "SID INSTRUMENT",
        .sample => |i| std.fmt.bufPrint(buf, "P{X:0>2}", .{i + 1}) catch "SAMPLE",
        .it_instrument => |i| std.fmt.bufPrint(buf, "I{X:0>2}", .{i + 1}) catch "INSTRUMENT",
        .orders => "ORDERLIST",
        .channels => "CHANNELS",
        // chip:voice, the matrix's own column headers; the subtune only
        // speaks up when there is more than the first
        .swm_seq => |sq| if (sq.sub == 0)
            (std.fmt.bufPrint(buf, "SWM SEQ {d}:{d}", .{
                sq.trk / swmod.VOICES + 1, sq.trk % swmod.VOICES + 1,
            }) catch "SWM SEQ")
        else
            (std.fmt.bufPrint(buf, "SWM SEQ {d}:{d} ST{d}", .{
                sq.trk / swmod.VOICES + 1, sq.trk % swmod.VOICES + 1, sq.sub + 1,
            }) catch "SWM SEQ"),
        .project => "PROJECT",
        .rack => "THE RACK",
        .mixer => "MIXER",
        .swm_chords => "SW CHORDS",
    };
}

/// An IT cell as the grid draws it: `C-4 01 v32 A08`, dots for empty.
/// `sd` renders the ins column in hex — an SD column's ins byte is a
/// SID-Wizard byte, and 0x3F is legato, not "instrument 63".
pub fn cellText(c: itf.Cell, out: *[14]u8) []const u8 {
    out.* = "... .. ... ...".*;
    if (c.note != 0) _ = itf.noteText(c.note, out[0..3]);
    // BOTH ins columns are hex since VII.2, so the `sd` flag no longer
    // picks a base here — it is kept because the FX halves still differ
    if (c.ins != 0) _ = std.fmt.bufPrint(out[4..6], "{X:0>2}", .{c.ins}) catch {};
    if (c.volcmd != .none) _ = itf.volText(c.volcmd, c.volparam, out[7..10]);
    if (c.fx != 0) _ = itf.fxText(c.fx, c.fxparam, out[11..14]);
    return out;
}

/// An SWM row: the note as a name (SW note space is IT's minus 12),
/// then the three bytes as they are stored.
pub fn rowText(r: swmod.Row, out: *[13]u8) []const u8 {
    out.* = "... .. .. ..".* ++ " ".*;
    switch (r.note) {
        0 => {},
        1...0x5F => _ = itf.noteText(r.note + 12, out[0..3]),
        0x7E => out[0..3].* = "===".*,
        else => _ = std.fmt.bufPrint(out[0..3], "${X:0>2}", .{r.note}) catch {},
    }
    if (r.ins != 0) _ = std.fmt.bufPrint(out[4..6], "{X:0>2}", .{r.ins}) catch {};
    if (r.fx != 0) _ = std.fmt.bufPrint(out[7..9], "{X:0>2}", .{r.fx}) catch {};
    if (r.val != 0) _ = std.fmt.bufPrint(out[10..12], "{X:0>2}", .{r.val}) catch {};
    return out[0..12];
}

/// WHERE an edit landed, compact enough for the status line's receipt.
pub fn addrText(addr: Addr, buf: []u8) []const u8 {
    return switch (addr) {
        .cell => |c| std.fmt.bufPrint(buf, "R{d:0>2} C{d:0>2}", .{ c.row, c.chan + 1 }) catch "cell",
        .swrow => |r| std.fmt.bufPrint(buf, "R{d:0>2}", .{r}) catch "row",
        .ins_byte => |off| std.fmt.bufPrint(buf, "BYTE {X:0>2}", .{off}) catch "byte",
        .ins_whole => "TABLE EDIT",
        .smp_field, .proj_field, .ii_field => |f| std.fmt.bufPrint(buf, "FIELD {d}", .{f}) catch "field",
        .smp_name, .ii_name => "NAME",
        .ii_map => |row| blk: {
            var nb: [3]u8 = undefined;
            _ = itf.noteText(@intCast(@as(u32, row) + 1), &nb);
            break :blk std.fmt.bufPrint(buf, "MAP {s}", .{&nb}) catch "map";
        },
        .ii_map_all => "SAMPLE MAP",
        .ii_env => |w| switch (w) {
            0 => "VOL-ENV",
            1 => "PAN-ENV",
            else => "PITCH-ENV",
        },
        .order => |o| std.fmt.bufPrint(buf, "ORDER {X:0>2}", .{o}) catch "order",
        .orders_all => "STRUCTURE", // insert, delete, a new section
        .seq_all => "SEQUENCE", // describe() diffs the blobs into a row
        .pattern_count => |p| std.fmt.bufPrint(buf, "NEW PATTERN {X:0>2}", .{p}) catch "new pattern",
        // the FIELD name is the editor's vocabulary, not this module's —
        // hud.undoWhere finishes the label (same split as .smp_field)
        .chan_field => |c| std.fmt.bufPrint(buf, "CH{d:0>2}", .{c.chan + 1}) catch "channel",
        // chip:voice, the SD columns' own face
        .sid_mute => |v| std.fmt.bufPrint(buf, "{d}:{d} MUTE", .{
            v / 3 + 1, v % 3 + 1,
        }) catch "SID MUTE",
        .mix_fader => |w| switch (w) {
            0 => "IT FADER",
            5 => "MASTER FADER",
            else => std.fmt.bufPrint(buf, "SID{d} FADER", .{w}) catch "FADER",
        },
        .mix_chip_pan => |c| std.fmt.bufPrint(buf, "SID{d} PAN", .{c + 1}) catch "PAN",
        .mix_eq => |w| switch (w) {
            0 => "IT EQ",
            5 => "MASTER EQ",
            else => std.fmt.bufPrint(buf, "SID{d} EQ", .{w}) catch "EQ",
        },
        .mix_chan_eq => |c| std.fmt.bufPrint(buf, "CH{d:0>2} EQ", .{c + 1}) catch "EQ",
        .mix_comp => "MASTER COMP",
        .mix_lim => "MASTER LIM",
        .pat_len, .swm_pat_len => "LENGTH",
        .rack_del => "DELETE",
        .chords_all => "CHORDS",
    };
}

/// One history line: where, from what, to what. The same text feeds the
/// popup, the status line and the tests — the house habit
/// (swiedit/smpedit describe).
pub fn describe(rec: Record, buf: []u8) []const u8 {
    var w: [16]u8 = undefined;
    const where = addrText(rec.addr, &w);
    var a: [14]u8 = undefined;
    var b: [14]u8 = undefined;
    return switch (rec.addr) {
        .cell => std.fmt.bufPrint(buf, "{s}  {s} > {s}", .{
            where,
            cellText(valCell(rec.before), &a),
            cellText(valCell(rec.after), &b),
        }) catch where,
        .swrow => blk: {
            var ra: [13]u8 = undefined;
            var rb: [13]u8 = undefined;
            break :blk std.fmt.bufPrint(buf, "{s}  {s} > {s}", .{
                where,
                rowText(valRow(rec.before), &ra),
                rowText(valRow(rec.after), &rb),
            }) catch where;
        },
        .ins_byte => std.fmt.bufPrint(buf, "{s}  {X:0>2} > {X:0>2}", .{
            where, valByte(rec.before), valByte(rec.after),
        }) catch where,
        // an order entry reads the way the list draws it: a pattern
        // number, or the mark that is not one
        .order => blk: {
            var oa: [4]u8 = undefined;
            var ob: [4]u8 = undefined;
            break :blk std.fmt.bufPrint(buf, "{s}  {s} > {s}", .{
                where,
                orderText(valByte(rec.before), &oa),
                orderText(valByte(rec.after), &ob),
            }) catch where;
        },
        .chan_field => std.fmt.bufPrint(buf, "{s}  {d} > {d}", .{
            where, wordOf(rec.before), wordOf(rec.after),
        }) catch where,
        .sid_mute => std.fmt.bufPrint(buf, "{s}  {s} > {s}", .{
            where,
            if (wordOf(rec.before) != 0) "ON" else "off",
            if (wordOf(rec.after) != 0) "ON" else "off",
        }) catch where,
        .mix_fader => blk: {
            var fa: [8]u8 = undefined;
            var fb: [8]u8 = undefined;
            break :blk std.fmt.bufPrint(buf, "{s}  {s} > {s}", .{
                where, faderText(rec.before, &fa), faderText(rec.after, &fb),
            }) catch where;
        },
        .mix_chip_pan => std.fmt.bufPrint(buf, "{s}  {d} > {d}", .{
            where,
            @as(i32, @bitCast(wordOf(rec.before))),
            @as(i32, @bitCast(wordOf(rec.after))),
        }) catch where,
        // the line is the DIFF (seq describe's rule): the common
        // gesture moves ONE band, so name it; anything wider — the
        // arm toggle, '0'-flat — prints both whole states
        .mix_eq, .mix_chan_eq => blk: {
            const va = valEq(rec.before);
            const vb = valEq(rec.after);
            const bands = [3][]const u8{ "LO", "MID", "HI" };
            const da = [3]f32{ va.lo, va.mid, va.hi };
            const db = [3]f32{ vb.lo, vb.mid, vb.hi };
            var moved: usize = 3;
            var n: usize = 0;
            for (da, db, 0..) |x, y, i| {
                if (x != y) {
                    moved = i;
                    n += 1;
                }
            }
            if (va.on == vb.on and n == 1) {
                var ba: [8]u8 = undefined;
                var bb: [8]u8 = undefined;
                break :blk std.fmt.bufPrint(buf, "{s} {s}  {s} > {s}", .{
                    where,                  bands[moved],
                    dbText(da[moved], &ba), dbText(db[moved], &bb),
                }) catch where;
            }
            var ea: [16]u8 = undefined;
            var eb: [16]u8 = undefined;
            break :blk std.fmt.bufPrint(buf, "{s}  {s} > {s}", .{
                where, eqText(rec.before, &ea), eqText(rec.after, &eb),
            }) catch where;
        },
        // the dynamics (I.3e), the EQ's rule: the common gesture moves
        // ONE knob with the state unchanged, so name it; anything
        // wider (arm-by-nudge, '0'-defaults) prints both whole states
        .mix_comp => blk: {
            const ca = valComp(rec.before);
            const cb = valComp(rec.after);
            const names = [5][]const u8{ "THR", "RATIO", "ATK", "REL", "MK" };
            const fa = [5]f32{ ca.thr, ca.ratio, ca.atk, ca.rel, ca.mk };
            const fb = [5]f32{ cb.thr, cb.ratio, cb.atk, cb.rel, cb.mk };
            var moved: usize = 5;
            var n: usize = 0;
            for (fa, fb, 0..) |x, y, i| {
                if (x != y) {
                    moved = i;
                    n += 1;
                }
            }
            if (ca.on == cb.on and n == 1) {
                var ka: [8]u8 = undefined;
                var kb: [8]u8 = undefined;
                break :blk std.fmt.bufPrint(buf, "{s} {s}  {s} > {s}", .{
                    where,                               names[moved],
                    compKnobText(moved, fa[moved], &ka), compKnobText(moved, fb[moved], &kb),
                }) catch where;
            }
            var ta: [32]u8 = undefined;
            var tb: [32]u8 = undefined;
            break :blk std.fmt.bufPrint(buf, "{s}  {s} > {s}", .{
                where, compText(rec.before, &ta), compText(rec.after, &tb),
            }) catch where;
        },
        .mix_lim => blk: {
            const la = valLim(rec.before);
            const lb = valLim(rec.after);
            var ka: [8]u8 = undefined;
            var kb: [8]u8 = undefined;
            if (la.on == lb.on and la.ceil != lb.ceil)
                break :blk std.fmt.bufPrint(buf, "{s} CEIL  {s} > {s}", .{
                    where, dbText(la.ceil, &ka), dbText(lb.ceil, &kb),
                }) catch where;
            break :blk std.fmt.bufPrint(buf, "{s}  {s} > {s}", .{
                where, limText(rec.before, &ka), limText(rec.after, &kb),
            }) catch where;
        },
        .smp_field => std.fmt.bufPrint(buf, "{s}  {d} > {d}", .{
            where, wordOf(rec.before), wordOf(rec.after),
        }) catch where,
        // an I## field's word is an i32 in disguise (pitch-pan is
        // signed) — print it as one, or -7 reads as 4294967289
        .ii_field => std.fmt.bufPrint(buf, "{s}  {d} > {d}", .{
            where,
            @as(i32, @bitCast(wordOf(rec.before))),
            @as(i32, @bitCast(wordOf(rec.after))),
        }) catch where,
        // a map row reads the way the list draws it: sample at note
        .ii_map => blk: {
            var na: [3]u8 = undefined;
            var nb: [3]u8 = undefined;
            const wa = wordOf(rec.before);
            const wb = wordOf(rec.after);
            _ = itf.noteText(@intCast((wa >> 8) + 1), &na);
            _ = itf.noteText(@intCast((wb >> 8) + 1), &nb);
            break :blk std.fmt.bufPrint(buf, "{s}  P{X:0>2} {s} > P{X:0>2} {s}", .{
                where, wa & 0xFF, &na, wb & 0xFF, &nb,
            }) catch where;
        },
        .smp_name, .ii_name => std.fmt.bufPrint(buf, "{s}  \"{s}\" > \"{s}\"", .{
            where, valText(rec.before), valText(rec.after),
        }) catch where,
        .ins_whole, .orders_all, .proj_field, .ii_map_all => std.fmt.bufPrint(buf, "{s}", .{where}) catch where,
        .pattern_count => std.fmt.bufPrint(buf, "{s}  {d} > {d} patterns", .{
            where, wordOf(rec.before), wordOf(rec.after),
        }) catch where,
        // the record is the whole sequence twice over, so the line can
        // be the DIFF: the one entry that changed, appeared or went —
        // in the matrix's own glyphs, jump operands as row numbers
        .seq_all => describeSeqDiff(valText(rec.before), valText(rec.after), buf) orelse
            std.fmt.bufPrint(buf, "{s}", .{where}) catch where,
        // an envelope record is the whole envelope twice over: same
        // move — say the one thing that changed
        .ii_env => blk: {
            var d: [48]u8 = undefined;
            break :blk std.fmt.bufPrint(buf, "{s}  {s}", .{
                where,
                describeEnvDiff(valText(rec.before), valText(rec.after), &d) orelse "edit",
            }) catch where;
        },
        // the snapshot class (II.2): the line is the two lengths
        .pat_len => std.fmt.bufPrint(buf, "{s}  {X} > {X} rows", .{
            where, valGeo(rec.before).rows, valGeo(rec.after).rows,
        }) catch where,
        .swm_pat_len => std.fmt.bufPrint(buf, "{s}  {X} > {X} rows", .{
            where, valText(rec.before).len / 4, valText(rec.after).len / 4,
        }) catch where,
        // a chord edit reads as the table's two sizes — the popup line
        // names the CHORD via the scope column beside it
        .chords_all => std.fmt.bufPrint(buf, "{s}  {d} > {d} bytes", .{
            where, valText(rec.before).len, valText(rec.after).len,
        }) catch where,
        // a delete's line names the slot, the sound, and what it took
        // with it — the popup is the receipt's long form
        .rack_del => blk: {
            const d = RackDel.unpack(valText(rec.before)) orelse
                break :blk std.fmt.bufPrint(buf, "{s}", .{where}) catch where;
            var sb: [4]u8 = undefined;
            const refs = d.nCells() + d.nMaps();
            break :blk (if (refs > 0)
                std.fmt.bufPrint(buf, "{s} {s} \"{s}\"  ({d} refs emptied)", .{
                    where, d.slotText(&sb), d.name, refs,
                })
            else
                std.fmt.bufPrint(buf, "{s} {s} \"{s}\"", .{
                    where, d.slotText(&sb), d.name,
                })) catch where;
        },
    };
}

/// The one thing that changed between two envelope blobs, as the
/// history line's payload. null when nothing readable can be said.
fn describeEnvDiff(before: []const u8, after: []const u8, buf: []u8) ?[]const u8 {
    const eb = itf.Envelope.unpack(before) orelse return null;
    const ea = itf.Envelope.unpack(after) orelse return null;
    if (eb.on != ea.on)
        return if (ea.on) "off > ON" else "ON > off";
    if (ea.nodes == eb.nodes + 1 or eb.nodes == ea.nodes + 1) {
        // one node appeared or went: the first index where they differ
        const grow = ea.nodes > eb.nodes;
        const small = if (grow) &eb else &ea;
        const big = if (grow) &ea else &eb;
        var k: usize = 0;
        while (k < small.nodes and std.meta.eql(small.points[k], big.points[k])) k += 1;
        const p = big.points[k];
        return std.fmt.bufPrint(buf, "{c} N{d}  {d},{d}", .{
            @as(u8, if (grow) '+' else '-'), k, p.tick, p.value,
        }) catch null;
    }
    if (ea.nodes == eb.nodes) {
        var k: usize = 0;
        while (k < ea.nodes) : (k += 1) {
            if (std.meta.eql(eb.points[k], ea.points[k])) continue;
            return std.fmt.bufPrint(buf, "N{d}  {d},{d} > {d},{d}", .{
                k,                 eb.points[k].tick,  eb.points[k].value,
                ea.points[k].tick, ea.points[k].value,
            }) catch null;
        }
    }
    if (eb.sustain != ea.sustain or eb.sus_begin != ea.sus_begin or eb.sus_end != ea.sus_end)
        return bandDiff(buf, "sus", eb.sustain, eb.sus_begin, eb.sus_end, ea.sustain, ea.sus_begin, ea.sus_end);
    if (eb.loop != ea.loop or eb.loop_begin != ea.loop_begin or eb.loop_end != ea.loop_end)
        return bandDiff(buf, "loop", eb.loop, eb.loop_begin, eb.loop_end, ea.loop, ea.loop_begin, ea.loop_end);
    if (eb.carry != ea.carry)
        return if (ea.carry) "carry ON" else "carry off";
    if (eb.filter != ea.filter)
        return if (ea.filter) "FILTER env" else "pitch env";
    return null;
}

fn bandDiff(buf: []u8, name: []const u8, b_on: bool, b0: u8, b1: u8, a_on: bool, a0: u8, a1: u8) ?[]const u8 {
    var sb: [12]u8 = undefined;
    var sa: [12]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s} {s} > {s}", .{
        name, bandText(b_on, b0, b1, &sb), bandText(a_on, a0, a1, &sa),
    }) catch null;
}

fn bandText(on: bool, b0: u8, b1: u8, buf: *[12]u8) []const u8 {
    if (!on) return "--";
    return std.fmt.bufPrint(buf, "{d}..{d}", .{ b0, b1 }) catch "?";
}

/// The first entry where two sequence blobs disagree, as one history
/// line. null when nothing readable can be said (identical, or more
/// than a single-gesture edit apart).
fn describeSeqDiff(before: []const u8, after: []const u8, buf: []u8) ?[]const u8 {
    const nb = swmod.seqLen(before);
    const na = swmod.seqLen(after);
    var ib = swmod.SeqIter{ .seq = before };
    var ia = swmod.SeqIter{ .seq = after };
    var row: usize = 0;
    while (true) : (row += 1) {
        const sb = ib.next();
        const sa = ia.next();
        if (sb == null and sa == null) return null; // identical
        var ta: [4]u8 = undefined;
        var tb: [4]u8 = undefined;
        if (na == nb) {
            // a value or kind edit in place
            if (sb == null or sa == null) return null;
            if (std.meta.eql(sb.?.entry, sa.?.entry)) continue;
            return std.fmt.bufPrint(buf, "ROW {X:0>2}  {s} > {s}", .{
                row,
                swmod.entryText(swmod.displayEntry(before, sb.?.entry), &tb),
                swmod.entryText(swmod.displayEntry(after, sa.?.entry), &ta),
            }) catch null;
        }
        if (na == nb + 1) {
            // one entry appeared: the first place they diverge is it
            if (sa == null) return null;
            if (sb != null and std.meta.eql(sb.?.entry, sa.?.entry)) continue;
            return std.fmt.bufPrint(buf, "ROW {X:0>2}  + {s}", .{
                row, swmod.entryText(swmod.displayEntry(after, sa.?.entry), &ta),
            }) catch null;
        }
        if (nb == na + 1) {
            if (sb == null) return null;
            if (sa != null and std.meta.eql(sb.?.entry, sa.?.entry)) continue;
            return std.fmt.bufPrint(buf, "ROW {X:0>2}  - {s}", .{
                row, swmod.entryText(swmod.displayEntry(before, sb.?.entry), &tb),
            }) catch null;
        }
        return null; // further apart than one gesture: the plain label
    }
}

/// An order-list entry as the song screen prints it: a pattern number,
/// or one of the two marks that is not one. HEX, because a pattern
/// number is an address (VII.1) and this popup and the list it
/// describes must say the same thing — they are twins of
/// `ordedit.orderText`, which lives on the movy-free UI side.
pub fn orderText(v: u8, out: *[4]u8) []const u8 {
    return switch (v) {
        0xFE => "+++",
        0xFF => "---",
        else => std.fmt.bufPrint(out, "{X:0>2}", .{v}) catch "??",
    };
}

fn valCell(v: Value) itf.Cell {
    return switch (v) {
        .cell => |c| c,
        else => .{},
    };
}
const GeoVal = @FieldType(Value, "pat_geo");
fn valGeo(v: Value) GeoVal {
    return switch (v) {
        .pat_geo => |g| g,
        else => .{ .rows = 0, .cells = &.{} },
    };
}
fn valRow(v: Value) swmod.Row {
    return switch (v) {
        .swrow => |r| r,
        else => .{},
    };
}
fn valByte(v: Value) u8 {
    return switch (v) {
        .byte => |b| b,
        else => 0,
    };
}
fn valText(v: Value) []const u8 {
    return switch (v) {
        .blob => |b| b,
        else => "",
    };
}
/// The scalar in a record, for callers composing their own line (the
/// popup names sample fields with the editor's own labels).
fn faderText(v: Value, buf: *[8]u8) []const u8 {
    return switch (v) {
        .fader => |f| if (!f.on) "BYP" else (if (f.db >= 0)
            std.fmt.bufPrint(buf, "+{d:.1}", .{f.db}) catch "?"
        else
            std.fmt.bufPrint(buf, "{d:.1}", .{f.db}) catch "?"),
        else => "?",
    };
}

pub fn wordOf(v: Value) u32 {
    return switch (v) {
        .word => |w| w,
        .byte => |b| b,
        else => 0,
    };
}

const EqVal = @FieldType(Value, "eq");

fn valEq(v: Value) EqVal {
    return switch (v) {
        .eq => |e| e,
        else => .{ .on = false, .lo = 0, .mid = 0, .hi = 0 },
    };
}

/// A band's dB, signed, the fader's dialect ("+2.0" / "-4.0" / "0.0").
fn dbText(db: f32, buf: *[8]u8) []const u8 {
    if (db >= 0) return std.fmt.bufPrint(buf, "+{d:.1}", .{db}) catch "?";
    return std.fmt.bufPrint(buf, "{d:.1}", .{db}) catch "?";
}

/// A band's dB as a signed integer (the console's steps are whole dB).
fn dbInt(db: f32, buf: *[5]u8) []const u8 {
    const i: i32 = @intFromFloat(@round(db));
    if (i >= 0) return std.fmt.bufPrint(buf, "+{d}", .{i}) catch "?";
    return std.fmt.bufPrint(buf, "{d}", .{i}) catch "?";
}

/// A whole EQ state, compact: "BYP" off, else "L+2 M+0 H-4".
fn eqText(v: Value, buf: *[16]u8) []const u8 {
    const e = valEq(v);
    if (!e.on) return "BYP";
    var a: [5]u8 = undefined;
    var b: [5]u8 = undefined;
    var c: [5]u8 = undefined;
    return std.fmt.bufPrint(buf, "L{s} M{s} H{s}", .{
        dbInt(e.lo, &a), dbInt(e.mid, &b), dbInt(e.hi, &c),
    }) catch "?";
}

const CompVal = @FieldType(Value, "comp");
const LimVal = @FieldType(Value, "lim");

fn valComp(v: Value) CompVal {
    return switch (v) {
        .comp => |c| c,
        else => .{ .on = false, .thr = 0, .ratio = 1, .atk = 0, .rel = 0, .mk = 0 },
    };
}

fn valLim(v: Value) LimVal {
    return switch (v) {
        .lim => |l| l,
        else => .{ .on = false, .ceil = 0 },
    };
}

/// One compressor knob, in its own dialect: THR whole dB, RATIO and
/// ATK/REL plain numbers ("{d}" prints 1.5 and 10 alike), MK signed.
fn compKnobText(knob: usize, v: f32, buf: *[8]u8) []const u8 {
    return switch (knob) {
        0 => dbIntW(v, buf),
        4 => dbText(v, buf),
        else => std.fmt.bufPrint(buf, "{d}", .{v}) catch "?",
    };
}

/// dbInt over the wider buffer the knob line carries.
fn dbIntW(db: f32, buf: *[8]u8) []const u8 {
    const i: i32 = @intFromFloat(@round(db));
    if (i >= 0) return std.fmt.bufPrint(buf, "+{d}", .{i}) catch "?";
    return std.fmt.bufPrint(buf, "{d}", .{i}) catch "?";
}

/// A whole compressor state, compact: "BYP" off, else the five knobs
/// labeled ("T-20 R4 A3 RL400 M+2.5").
fn compText(v: Value, buf: *[32]u8) []const u8 {
    const c = valComp(v);
    if (!c.on) return "BYP";
    var a: [8]u8 = undefined;
    var e: [8]u8 = undefined;
    return std.fmt.bufPrint(buf, "T{s} R{d} A{d} RL{d} M{s}", .{
        dbIntW(c.thr, &a), c.ratio, c.atk, c.rel, dbText(c.mk, &e),
    }) catch "?";
}

/// A whole limiter state: "BYP" off, else its ceiling ("-0.3").
fn limText(v: Value, buf: *[8]u8) []const u8 {
    const l = valLim(v);
    if (!l.on) return "BYP";
    return dbText(l.ceil, buf);
}

// ------------------------------------------------------------------ tests

const t = std.testing;

fn cellV(note: u8, ins: u8) Value {
    return .{ .cell = .{ .note = note, .ins = ins } };
}
const A0 = Addr{ .cell = .{ .row = 0, .chan = 0 } };
const P0 = Scope{ .it_pattern = 0 };

test "push/undo/redo: before goes back, after comes forward" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    s.push(P0, A0, cellV(0, 0), cellV(49, 1), 1);
    try t.expectEqual(@as(usize, 1), s.depth(P0, .undo));
    try t.expectEqual(@as(usize, 0), s.depth(P0, .redo));

    const u = s.step(P0, .undo).?;
    try t.expectEqual(@as(usize, 1), u.len);
    try t.expectEqual(@as(u8, 0), valCell(u[0].before).note);
    try t.expectEqual(@as(u8, 49), valCell(u[0].after).note);
    try t.expectEqual(@as(usize, 0), s.depth(P0, .undo));
    try t.expectEqual(@as(usize, 1), s.depth(P0, .redo));
    try t.expectEqual(@as(?[]const Record, null), s.step(P0, .undo));

    const r = s.step(P0, .redo).?;
    try t.expectEqual(@as(u8, 49), valCell(r[0].after).note);
    try t.expectEqual(@as(?[]const Record, null), s.step(P0, .redo));
}

// ONE GESTURE IS ONE STEP: typing 4 then 8 into a hex field is one
// record whose `before` is what was there when the run opened.
test "coalescing: the run folds while the cursor key holds" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    s.push(P0, A0, cellV(0, 0), cellV(0, 4), 7);
    s.push(P0, A0, cellV(0, 4), cellV(0, 0x48), 7);
    try t.expectEqual(@as(usize, 1), s.depth(P0, .undo));
    const u = s.step(P0, .undo).?;
    try t.expectEqual(@as(u8, 0), valCell(u[0].before).ins);
    try t.expectEqual(@as(u8, 0x48), valCell(u[0].after).ins);

    // a different cursor fingerprint starts a new record...
    _ = s.step(P0, .redo);
    s.push(P0, A0, cellV(0, 0x48), cellV(0, 0x4A), 8);
    try t.expectEqual(@as(usize, 2), s.depth(P0, .undo));
    // ... and so does closeRun on the same one
    s.push(P0, A0, cellV(0, 0x4A), cellV(0, 0x4B), 8);
    try t.expectEqual(@as(usize, 2), s.depth(P0, .undo));
    s.closeRun();
    s.push(P0, A0, cellV(0, 0x4B), cellV(0, 0x4C), 8);
    try t.expectEqual(@as(usize, 3), s.depth(P0, .undo));
    // a different ADDRESS never folds, however still the run is
    s.push(P0, .{ .cell = .{ .row = 1, .chan = 0 } }, cellV(0, 0), cellV(49, 1), 8);
    try t.expectEqual(@as(usize, 4), s.depth(P0, .undo));
}

// NO BRANCHES: an edit made after undoing drops the redo tail.
test "a new edit truncates the redo tail, per scope" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    s.push(P0, A0, cellV(0, 0), cellV(49, 0), 1);
    s.push(P0, A0, cellV(49, 0), cellV(50, 0), 2);
    _ = s.step(P0, .undo);
    _ = s.step(P0, .undo);
    try t.expectEqual(@as(usize, 2), s.depth(P0, .redo));
    s.push(P0, A0, cellV(0, 0), cellV(61, 0), 3);
    try t.expectEqual(@as(usize, 1), s.depth(P0, .undo));
    try t.expectEqual(@as(usize, 0), s.depth(P0, .redo));
}

// THE SCOPE IS THE TARGET: two patterns keep two histories, and an
// undo in one cannot reach into the other.
test "scopes are independent, and unknown ones are empty" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    const P1 = Scope{ .it_pattern = 1 };
    const W = Scope{ .swi = .{ .bank = .pool, .idx = 0 } };
    s.push(P0, A0, cellV(0, 0), cellV(49, 0), 1);
    s.push(P1, A0, cellV(0, 0), cellV(61, 0), 1);
    s.push(W, .{ .ins_byte = 3 }, .{ .byte = 0 }, .{ .byte = 0x21 }, 1);
    try t.expectEqual(@as(usize, 1), s.depth(P0, .undo));
    try t.expectEqual(@as(usize, 1), s.depth(P1, .undo));
    try t.expectEqual(@as(usize, 1), s.depth(W, .undo));
    _ = s.step(P0, .undo);
    try t.expectEqual(@as(usize, 0), s.depth(P0, .undo));
    try t.expectEqual(@as(usize, 1), s.depth(P1, .undo)); // untouched
    // a scope nobody edited has no history and no stack
    try t.expectEqual(@as(usize, 0), s.depth(.{ .it_pattern = 9 }, .undo));
    try t.expectEqual(@as(?[]const Record, null), s.step(.{ .it_pattern = 9 }, .undo));
}

test "the ring drops the OLDEST record, never the newest" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    var i: usize = 0;
    while (i < CAP_RECORDS + 10) : (i += 1) {
        const n: u8 = @intCast(1 + i % 100);
        s.push(P0, A0, cellV(n, 0), cellV(n + 1, 0), @intCast(i));
    }
    try t.expectEqual(CAP_RECORDS, s.depth(P0, .undo));
    const u = s.step(P0, .undo).?;
    // the newest push survived: its `after` is the last one written
    const last: u8 = @intCast(1 + (CAP_RECORDS + 9) % 100);
    try t.expectEqual(last + 1, valCell(u[0].after).note);
}

test "LRU: the 65th scope evicts the least recently touched" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    var i: u16 = 0;
    while (i < CAP_SCOPES) : (i += 1)
        s.push(.{ .it_pattern = i }, A0, cellV(0, 0), cellV(49, 0), 1);
    // touch scope 0 so it is no longer the oldest
    _ = s.depth(.{ .it_pattern = 0 }, .undo);
    s.push(.{ .it_pattern = 0 }, A0, cellV(49, 0), cellV(50, 0), 2);
    s.push(.{ .it_pattern = 999 }, A0, cellV(0, 0), cellV(49, 0), 1);
    try t.expectEqual(@as(usize, 0), s.depth(.{ .it_pattern = 1 }, .undo)); // evicted
    try t.expectEqual(@as(usize, 2), s.depth(.{ .it_pattern = 0 }, .undo)); // kept
    try t.expectEqual(@as(usize, 1), s.depth(.{ .it_pattern = 999 }, .undo));
}

test "groups undo together" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    s.push(P0, A0, cellV(0, 0), cellV(49, 0), 1);
    // two records forced into one group (what a block op will do)
    s.push(P0, .{ .cell = .{ .row = 1, .chan = 0 } }, cellV(0, 0), cellV(50, 0), 2);
    s.push(P0, .{ .cell = .{ .row = 2, .chan = 0 } }, cellV(0, 0), cellV(51, 0), 3);
    const st = s.find(P0).?;
    st.recs[2].group = st.recs[1].group;
    const u = s.step(P0, .undo).?;
    try t.expectEqual(@as(usize, 2), u.len);
    try t.expectEqual(@as(usize, 1), s.depth(P0, .undo));
    const r = s.step(P0, .redo).?;
    try t.expectEqual(@as(usize, 2), r.len);
}

// The ordered multi-store (smpedit lands a loop window, then the switch
// that arms it): one group, and undo replays it in REVERSE so the
// switch comes off before the window moves under it.
test "beginGroup: an ordered compound edit goes back as one step" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    const P = Scope{ .sample = 0 };
    s.beginGroup();
    s.push(P, .{ .smp_field = 8 }, .{ .word = 0 }, .{ .word = 4200 }, 1); // loop end
    s.push(P, .{ .smp_field = 6 }, .{ .word = 0 }, .{ .word = 1 }, 1); // loop on
    s.endGroup();
    try t.expectEqual(@as(usize, 1), s.steps(P, .undo)); // ONE press...
    try t.expectEqual(@as(usize, 2), s.depth(P, .undo)); // ... two records
    const u = s.step(P, .undo).?;
    try t.expectEqual(@as(usize, 2), u.len);
    try t.expectEqual(u[0].group, u[1].group);
    try t.expectEqual(@as(usize, 0), s.depth(P, .undo));
    try t.expectEqual(@as(usize, 1), s.steps(P, .redo));
    // the next edit is its own group again
    _ = s.step(P, .redo);
    s.push(P, .{ .smp_field = 1 }, .{ .word = 0 }, .{ .word = 9 }, 2);
    try t.expectEqual(@as(usize, 2), s.steps(P, .undo));
    try t.expectEqual(@as(usize, 1), s.step(P, .undo).?.len);
}

test "blobs are owned, copied in and freed with the record" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    var src = [_]u8{ 1, 2, 3, 4 };
    s.push(P0, .ins_whole, .{ .blob = &src }, .{ .blob = &src }, 1);
    try t.expectEqual(@as(usize, 8), s.blob_bytes);
    const v = s.view(P0);
    try t.expect(v.recs[0].before.blob.ptr != &src); // a copy, not the caller's
    s.clearScope(P0);
    try t.expectEqual(@as(usize, 0), s.blob_bytes);
    try t.expectEqual(@as(usize, 0), s.depth(P0, .undo));
}

test "clearKind drops one namespace, clearAll drops everything" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    s.push(P0, A0, cellV(0, 0), cellV(49, 0), 1);
    s.push(.{ .sample = 0 }, .{ .smp_field = 1 }, .{ .word = 0 }, .{ .word = 9 }, 1);
    s.push(.{ .sample = 1 }, .{ .smp_field = 1 }, .{ .word = 0 }, .{ .word = 9 }, 1);
    s.clearKind(.sample);
    try t.expectEqual(@as(usize, 0), s.depth(.{ .sample = 0 }, .undo));
    try t.expectEqual(@as(usize, 0), s.depth(.{ .sample = 1 }, .undo));
    try t.expectEqual(@as(usize, 1), s.depth(P0, .undo));
    s.clearAll();
    try t.expectEqual(@as(usize, 0), s.depth(P0, .undo));
    s.push(P0, A0, cellV(0, 0), cellV(49, 0), 1); // still usable after
    try t.expectEqual(@as(usize, 1), s.depth(P0, .undo));
}

test "view: done below the cursor, undone above it" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    s.push(P0, A0, cellV(0, 0), cellV(49, 0), 1);
    s.push(P0, A0, cellV(49, 0), cellV(50, 0), 2);
    s.push(P0, A0, cellV(50, 0), cellV(51, 0), 3);
    _ = s.step(P0, .undo);
    const v = s.view(P0);
    try t.expectEqual(@as(usize, 3), v.recs.len);
    try t.expectEqual(@as(usize, 2), v.cursor);
    try t.expectEqual(@as(u8, 51), valCell(v.recs[2].after).note); // the undone one
}

// VII.2 took the last disagreement out of this line: the ins column is
// hex on BOTH sides now, so the popup no longer needs to be told which
// kind of column it is looking at (the `sd` flag that carried it, and
// the State field that fed it, went with the difference).
test "describe: a cell line reads like the grid, ins in hex on both sides" {
    var buf: [80]u8 = undefined;
    const rec = Record{
        .addr = .{ .cell = .{ .row = 12, .chan = 2 } },
        .before = .{ .cell = .{} },
        .after = .{ .cell = .{ .note = 49, .ins = 63, .fx = 1, .fxparam = 8 } },
    };
    try t.expectEqualStrings(
        "R12 C03  ... .. ... ... > C-4 3F ... A08",
        describe(rec, &buf),
    );
    var nb: [24]u8 = undefined;
    try t.expectEqualStrings("PATTERN 03", scopeName(.{ .it_pattern = 3 }, &nb));
    try t.expectEqualStrings("S01", scopeName(.{ .swi = .{ .bank = .pool, .idx = 0 } }, &nb));
    try t.expectEqualStrings("W02", scopeName(.{ .swi = .{ .bank = .swm, .idx = 1 } }, &nb));
    // ... and the rack labels past nine read hex too (the 10th sample
    // is P0A on the rack, so it is P0A here)
    try t.expectEqualStrings("P0A", scopeName(.{ .sample = 9 }, &nb));
    try t.expectEqualStrings("I10", scopeName(.{ .it_instrument = 15 }, &nb));
    try t.expectEqualStrings("ORDERLIST", scopeName(.orders, &nb));
}

test "describe: an EQ record names the band that moved, or the toggle" {
    var buf: [80]u8 = undefined;
    // one band nudged: the diff line
    const nudge = Record{
        .addr = .{ .mix_chan_eq = 2 },
        .before = .{ .eq = .{ .on = true, .lo = 0, .mid = 0, .hi = 0 } },
        .after = .{ .eq = .{ .on = true, .lo = 0, .mid = 0, .hi = -3.0 } },
    };
    try t.expectEqualStrings("CH03 EQ HI  +0.0 > -3.0", describe(nudge, &buf));
    // arm-by-nudge flips ON and moves a band: whole states, both sides
    const arm = Record{
        .addr = .{ .mix_eq = 2 },
        .before = .{ .eq = .{ .on = false, .lo = 0, .mid = 0, .hi = 0 } },
        .after = .{ .eq = .{ .on = true, .lo = 1.0, .mid = 0, .hi = 0 } },
    };
    try t.expectEqualStrings("SID2 EQ  BYP > L+1 M+0 H+0", describe(arm, &buf));
    // the plain bypass toggle (values riding along unchanged)
    const byp = Record{
        .addr = .{ .mix_eq = 5 },
        .before = .{ .eq = .{ .on = true, .lo = 2.0, .mid = 0, .hi = -4.0 } },
        .after = .{ .eq = .{ .on = false, .lo = 2.0, .mid = 0, .hi = -4.0 } },
    };
    try t.expectEqualStrings("MASTER EQ  L+2 M+0 H-4 > BYP", describe(byp, &buf));
}

test "describe: a dynamics record names the knob that moved, or the states" {
    var buf: [80]u8 = undefined;
    // one knob nudged while on: the diff line, in the knob's dialect
    const nudge = Record{
        .addr = .mix_comp,
        .before = .{ .comp = .{ .on = true, .thr = -18, .ratio = 2, .atk = 10, .rel = 200, .mk = 0 } },
        .after = .{ .comp = .{ .on = true, .thr = -20, .ratio = 2, .atk = 10, .rel = 200, .mk = 0 } },
    };
    try t.expectEqualStrings("MASTER COMP THR  -18 > -20", describe(nudge, &buf));
    const rat = Record{
        .addr = .mix_comp,
        .before = .{ .comp = .{ .on = true, .thr = -18, .ratio = 1.5, .atk = 10, .rel = 200, .mk = 0 } },
        .after = .{ .comp = .{ .on = true, .thr = -18, .ratio = 3, .atk = 10, .rel = 200, .mk = 0 } },
    };
    try t.expectEqualStrings("MASTER COMP RATIO  1.5 > 3", describe(rat, &buf));
    // arm-by-nudge: whole states, BYP on the silent side (the EQ's rule)
    const arm = Record{
        .addr = .mix_comp,
        .before = .{ .comp = .{ .on = false, .thr = -18, .ratio = 2, .atk = 10, .rel = 200, .mk = 0 } },
        .after = .{ .comp = .{ .on = true, .thr = -18, .ratio = 2, .atk = 10, .rel = 200, .mk = 2.5 } },
    };
    try t.expectEqualStrings(
        "MASTER COMP  BYP > T-18 R2 A10 RL200 M+2.5",
        describe(arm, &buf),
    );
    // the limiter: a ceiling move names CEIL, a toggle prints states
    const ceil = Record{
        .addr = .mix_lim,
        .before = .{ .lim = .{ .on = true, .ceil = -0.3 } },
        .after = .{ .lim = .{ .on = true, .ceil = -1.3 } },
    };
    try t.expectEqualStrings("MASTER LIM CEIL  -0.3 > -1.3", describe(ceil, &buf));
    const byp = Record{
        .addr = .mix_lim,
        .before = .{ .lim = .{ .on = true, .ceil = -0.3 } },
        .after = .{ .lim = .{ .on = false, .ceil = -0.3 } },
    };
    try t.expectEqualStrings("MASTER LIM  -0.3 > BYP", describe(byp, &buf));
}

// The signpost that makes a safe no-op readable: ^Z on a pattern with
// no history says where the history actually is.
test "elsewhere: the most recently touched OTHER scope with history" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    const P3 = Scope{ .it_pattern = 3 };
    const P4 = Scope{ .it_pattern = 4 };
    try t.expectEqual(@as(?Elsewhere, null), s.elsewhere(P4, .undo));
    s.push(P3, A0, cellV(0, 0), cellV(49, 0), 1);
    s.push(P3, A0, cellV(49, 0), cellV(50, 0), 2);
    const e = s.elsewhere(P4, .undo).?;
    try t.expectEqual(P3, e.scope);
    try t.expectEqual(@as(usize, 2), e.n);
    // its own scope never counts as elsewhere
    try t.expectEqual(@as(?Elsewhere, null), s.elsewhere(P3, .undo));
    // fully undone history is not somewhere to send anyone
    _ = s.step(P3, .undo);
    _ = s.step(P3, .undo);
    try t.expectEqual(@as(?Elsewhere, null), s.elsewhere(P4, .undo));
    try t.expectEqual(P3, s.elsewhere(P4, .redo).?.scope);
}

// noteCursor is what makes "the run closes when the cursor leaves" true
// even for a cursor that wanders away and comes back.
test "noteCursor closes the gesture when the cursor leaves and returns" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    s.push(P0, A0, cellV(0, 0), cellV(0, 4), 7);
    s.noteCursor(7); // still standing there — the run survives
    s.push(P0, A0, cellV(0, 4), cellV(0, 0x48), 7);
    try t.expectEqual(@as(usize, 1), s.depth(P0, .undo));
    s.noteCursor(9); // moved away
    s.noteCursor(7); // ... and back: that is a new gesture
    s.push(P0, A0, cellV(0, 0x48), cellV(0, 0x4A), 7);
    try t.expectEqual(@as(usize, 2), s.depth(P0, .undo));
}

test "describe: a sequence blob pair reads as the one row that moved" {
    var buf: [80]u8 = undefined;
    // P01 V05 P02 J(->byte 2 = row 2): the value edit, in place
    const base = [_]u8{ 0x01, 0xA5, 0x02, 0xFF, 0x02 };
    const val = Record{
        .addr = .seq_all,
        .before = .{ .blob = &base },
        .after = .{ .blob = &[_]u8{ 0x01, 0xA5, 0x07, 0xFF, 0x02 } },
    };
    // the row is a POSITION and the entries are pattern numbers: hex
    // both, like the matrix they came off (s48)
    try t.expectEqualStrings("ROW 02  02 > 07", describe(val, &buf));
    // a kind change reads the same way
    const kind = Record{
        .addr = .seq_all,
        .before = .{ .blob = &base },
        .after = .{ .blob = &[_]u8{ 0x01, 0x8E, 0x02, 0xFF, 0x02 } },
    };
    try t.expectEqualStrings("ROW 01  V05 > -02", describe(kind, &buf));
    // an insert names the row that appeared; jump operands stay ROWS
    const ins = Record{
        .addr = .seq_all,
        .before = .{ .blob = &base },
        .after = .{ .blob = &[_]u8{ 0x01, 0x03, 0xA5, 0x02, 0xFF, 0x03 } },
    };
    try t.expectEqualStrings("ROW 01  + 03", describe(ins, &buf));
    // a delete names what went
    const del = Record{
        .addr = .seq_all,
        .before = .{ .blob = &base },
        .after = .{ .blob = &[_]u8{ 0x01, 0x02, 0xFF, 0x01 } },
    };
    try t.expectEqualStrings("ROW 01  - V05", describe(del, &buf));
    // scope names come from the matrix's own column headers
    var nb: [24]u8 = undefined;
    try t.expectEqualStrings(
        "SWM SEQ 2:1",
        scopeName(.{ .swm_seq = .{ .sub = 0, .trk = 3 } }, &nb),
    );
    try t.expectEqualStrings(
        "SWM SEQ 1:2 ST3",
        scopeName(.{ .swm_seq = .{ .sub = 2, .trk = 1 } }, &nb),
    );
}

test "describe: an envelope blob pair reads as the one thing that moved" {
    var buf: [80]u8 = undefined;
    var base = itf.Envelope{ .on = true, .nodes = 3 };
    base.points[0] = .{ .tick = 0, .value = 64 };
    base.points[1] = .{ .tick = 24, .value = 32 };
    base.points[2] = .{ .tick = 60, .value = 0 };
    const bi = base.pack();

    // a node moved: N1's pair, before > after
    var moved = base;
    moved.points[1] = .{ .tick = 30, .value = 40 };
    const mi = moved.pack();
    const rec = Record{ .addr = .{ .ii_env = 0 }, .before = .{ .blob = &bi }, .after = .{ .blob = &mi } };
    try t.expectEqualStrings("VOL-ENV  N1  24,32 > 30,40", describe(rec, &buf));

    // a node appeared
    var grown = base;
    grown.nodes = 4;
    grown.points[3] = .{ .tick = 90, .value = 10 };
    const gi = grown.pack();
    const rec2 = Record{ .addr = .{ .ii_env = 2 }, .before = .{ .blob = &bi }, .after = .{ .blob = &gi } };
    try t.expectEqualStrings("PITCH-ENV  + N3  90,10", describe(rec2, &buf));

    // the sustain band moved; the on-flip is the headline when both change
    var sus = base;
    sus.sustain = true;
    sus.sus_begin = 1;
    sus.sus_end = 2;
    const si = sus.pack();
    const rec3 = Record{ .addr = .{ .ii_env = 1 }, .before = .{ .blob = &bi }, .after = .{ .blob = &si } };
    try t.expectEqualStrings("PAN-ENV  sus -- > 1..2", describe(rec3, &buf));
    var off = base;
    off.on = false;
    const oi = off.pack();
    const rec4 = Record{ .addr = .{ .ii_env = 0 }, .before = .{ .blob = &bi }, .after = .{ .blob = &oi } };
    try t.expectEqualStrings("VOL-ENV  ON > off", describe(rec4, &buf));
}

test "describe: an SWM row shows the note by name and the bytes raw" {
    var buf: [80]u8 = undefined;
    const rec = Record{
        .addr = .{ .swrow = 4 },
        .before = .{ .swrow = .{} },
        .after = .{ .swrow = .{ .note = 0x25, .ins = 2, .fx = 3, .val = 0x48 } },
    };
    try t.expectEqualStrings(
        "R04  ... .. .. .. > C-4 02 03 48",
        describe(rec, &buf),
    );
}

// THE SNAPSHOT CLASS (II.2): a pat_geo value is a POINTER into the
// module arena — the store must pass it through untouched (no copy, no
// free; the arena outlives every record) and hand it back verbatim.
test "pat_len: the geometry snapshot survives the store by reference" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    var cells = [_]itf.Cell{.{ .note = 49 }} ** 4;
    s.push(
        P0,
        .pat_len,
        .{ .pat_geo = .{ .rows = 64, .cells = &cells } },
        .{ .pat_geo = .{ .rows = 8, .cells = &cells } },
        1,
    );
    try t.expectEqual(@as(usize, 0), s.blob_bytes); // no copy was made
    const u = s.step(P0, .undo).?;
    try t.expectEqual(@as(u16, 64), u[0].before.pat_geo.rows);
    // the SAME pointer, not a copy — restoring it restores the cells
    try t.expectEqual(@as([*]itf.Cell, &cells), u[0].before.pat_geo.cells.ptr);
    var buf: [80]u8 = undefined;
    // 64 rows -> 8, and a LENGTH reads hex on screen now (s48)
    try t.expectEqualStrings("LENGTH  40 > 8 rows", describe(u[0], &buf));
}

// SAVE-POINT TRACKING (II.4): the `*` disappears when you undo back
// to the last save — and can never lie about it.
test "save point: undo back to the save is clean, branching taints" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    try t.expect(s.isClean()); // a fresh store is at its save point
    s.push(P0, A0, cellV(0, 0), cellV(49, 0), 1);
    s.closeRun();
    try t.expect(!s.isClean());
    s.markSaved();
    try t.expect(s.isClean());
    // edit, undo: back at the save — clean again
    s.push(P0, A0, cellV(49, 0), cellV(50, 0), 2);
    s.closeRun();
    try t.expect(!s.isClean());
    _ = s.step(P0, .undo);
    try t.expect(s.isClean());
    // redo walks away again, undo returns
    _ = s.step(P0, .redo);
    try t.expect(!s.isClean());
    _ = s.step(P0, .undo);
    try t.expect(s.isClean());
    // undo BELOW the save point: dirty (the doc is older than the save)
    _ = s.step(P0, .undo);
    try t.expect(!s.isClean());
    _ = s.step(P0, .redo);
    try t.expect(s.isClean());
    // a fold moves the document but not the counter — the save closed
    // the run, so a fresh record counts (the markSaved-closeRun rule)
    s.push(P0, A0, cellV(50, 0), cellV(50, 1), 3);
    s.push(P0, A0, cellV(50, 1), cellV(50, 2), 3); // folds
    try t.expectEqual(@as(i64, 1), s.unsaved);
    _ = s.step(P0, .undo);
    try t.expect(s.isClean());
    // BRANCH below the save point: a new edit there taints until save
    _ = s.step(P0, .undo);
    s.push(P0, A0, cellV(0, 0), cellV(60, 0), 4);
    try t.expect(!s.isClean());
    _ = s.step(P0, .undo); // even "back" cannot prove cleanliness now
    try t.expect(!s.isClean());
    s.markSaved();
    try t.expect(s.isClean());
    // groups count record-wise both ways
    s.beginGroup();
    s.push(P0, A0, cellV(60, 0), cellV(61, 0), 5);
    s.push(P0, .{ .cell = .{ .row = 9, .chan = 0 } }, cellV(0, 0), cellV(62, 0), 5);
    s.endGroup();
    try t.expectEqual(@as(i64, 2), s.unsaved);
    _ = s.step(P0, .undo); // one press, the whole group
    try t.expect(s.isClean());
}

test "save point: clearAll resets to clean (a new document)" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    s.push(P0, A0, cellV(0, 0), cellV(49, 0), 1);
    s.clearAll();
    try t.expect(s.isClean());
}

// THE RENUMBER PASS (II.3): records mirror a delete's renumbering in
// the same pass — and mirror it BACK on undo, except the emptied refs,
// which decay to none (they may never point at a different sound).
test "renumberCells: masked channels, the gone/shift map, both values" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    s.push(P0, A0, cellV(49, 4), cellV(49, 5), 1); // ch 0: in the mask
    s.closeRun();
    s.push(P0, .{ .cell = .{ .row = 1, .chan = 2 } }, cellV(49, 5), cellV(49, 9), 2); // ch 2: NOT
    s.renumberCells(0b001, 99, 5, .redo); // delete sample 5
    const v = s.view(P0);
    try t.expectEqual(@as(u8, 4), v.recs[0].before.cell.ins); // < gone: kept
    try t.expectEqual(@as(u8, 0), v.recs[0].after.cell.ins); // == gone: emptied
    try t.expectEqual(@as(u8, 5), v.recs[1].before.cell.ins); // masked out: untouched
    s.renumberCells(0b001, 99, 5, .undo); // the delete comes back
    try t.expectEqual(@as(u8, 4), s.view(P0).recs[0].before.cell.ins);
    try t.expectEqual(@as(u8, 0), s.view(P0).recs[0].after.cell.ins); // decayed, documented
    // shift: a ref ABOVE the hole moves down and back up
    s.push(P0, .{ .cell = .{ .row = 2, .chan = 0 } }, cellV(49, 9), cellV(49, 9), 3);
    s.renumberCells(0b001, 99, 5, .redo);
    try t.expectEqual(@as(u8, 8), s.view(P0).recs[2].after.cell.ins);
    s.renumberCells(0b001, 99, 5, .undo);
    try t.expectEqual(@as(u8, 9), s.view(P0).recs[2].after.cell.ins);
}

test "renumberSwmRows: swrow values and swm_pat_len blobs, the $3E cap" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    const SW0 = Scope{ .swm_pattern = 0 };
    const rowV = struct {
        fn f(ins: u8) Value {
            return .{ .swrow = .{ .note = 0x20, .ins = ins, .fx = 0, .val = 0 } };
        }
    }.f;
    s.push(SW0, .{ .swrow = 0 }, rowV(4), rowV(5), 1); // < gone / == gone
    s.closeRun();
    s.push(SW0, .{ .swrow = 1 }, rowV(9), rowV(0x3F), 2); // > gone / LEGATO: not a ref
    s.closeRun();
    // a length record whose blob rows carry ins 5, 9, $40 (small-FX)
    const rows = [_]u8{ 0x20, 5, 0, 0, 0x20, 9, 0, 0, 0x20, 0x40, 0, 0 };
    s.push(SW0, .swm_pat_len, .{ .blob = &rows }, .{ .blob = &rows }, 3);
    s.renumberSwmRows(5, .redo); // delete W05
    const v = s.view(SW0);
    try t.expectEqual(@as(u8, 4), v.recs[0].before.swrow.ins); // < gone: kept
    try t.expectEqual(@as(u8, 0), v.recs[0].after.swrow.ins); // == gone: emptied
    try t.expectEqual(@as(u8, 8), v.recs[1].before.swrow.ins); // > gone: shifted
    try t.expectEqual(@as(u8, 0x3F), v.recs[1].after.swrow.ins); // legato: untouched
    try t.expectEqual(@as(u8, 0), v.recs[2].before.blob[1]); // blob: == gone emptied
    try t.expectEqual(@as(u8, 8), v.recs[2].before.blob[5]); // 9 -> 8
    try t.expectEqual(@as(u8, 0x40), v.recs[2].before.blob[9]); // small-FX: untouched
    s.renumberSwmRows(5, .undo); // the delete comes back
    try t.expectEqual(@as(u8, 4), s.view(SW0).recs[0].before.swrow.ins);
    try t.expectEqual(@as(u8, 0), s.view(SW0).recs[0].after.swrow.ins); // decayed, documented
    try t.expectEqual(@as(u8, 9), s.view(SW0).recs[1].before.swrow.ins);
    try t.expectEqual(@as(u8, 9), s.view(SW0).recs[2].before.blob[5]);
}

test "renameScope: a slot's history follows its object" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    const S5 = Scope{ .sample = 5 };
    const S4 = Scope{ .sample = 4 };
    s.push(S5, .{ .smp_field = 1 }, .{ .word = 10 }, .{ .word = 20 }, 1);
    s.renameScope(S5, S4);
    try t.expectEqual(@as(usize, 1), s.depth(S4, .undo));
    try t.expectEqual(@as(usize, 0), s.depth(S5, .undo));
}

test "RackDel: pack/unpack round trip, views into the blob" {
    const cells = [_]u8{ 1, 0, 2, 0, 3, 0, 9, 0, 8, 0, 7, 0 }; // 2 coords
    const d = RackDel{
        .kind = .sample,
        .at = 4,
        .name = "kick",
        .obj = "OBJBYTES",
        .cells = &cells,
    };
    const bytes = try d.pack(t.allocator);
    defer t.allocator.free(bytes);
    const u = RackDel.unpack(bytes).?;
    try t.expectEqual(RackKind.sample, u.kind);
    try t.expectEqual(@as(u16, 4), u.at);
    try t.expectEqualStrings("kick", u.name);
    try t.expectEqualStrings("OBJBYTES", u.obj);
    try t.expectEqual(@as(usize, 2), u.nCells());
    try t.expectEqual(RackDel.Coord{ .a = 9, .b = 8, .c = 7 }, u.cellAt(1));
    try t.expectEqual(@as(usize, 0), u.nMaps());
    var buf: [96]u8 = undefined;
    const rec = Record{ .addr = .rack_del, .before = .{ .blob = bytes }, .after = .none };
    try t.expectEqualStrings("DELETE P05 \"kick\"  (2 refs emptied)", describe(rec, &buf));
}

test "describe: an swm_pat_len blob pair reads as the two lengths" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    const before = [_]u8{0} ** (40 * 4); // 40 packed rows
    const after = [_]u8{0} ** (8 * 4); // 8
    s.push(.{ .swm_pattern = 0 }, .swm_pat_len, .{ .blob = &before }, .{ .blob = &after }, 1);
    const u = s.step(.{ .swm_pattern = 0 }, .undo).?;
    var buf: [80]u8 = undefined;
    try t.expectEqualStrings("LENGTH  28 > 8 rows", describe(u[0], &buf)); // 40 rows, hex
    var nbuf: [32]u8 = undefined;
    // 1-BASED, the phrase convention (patterns[0] IS pattern number 1)
    try t.expectEqualStrings("SW PHRASE 01", scopeName(.{ .swm_pattern = 0 }, &nbuf));
}
