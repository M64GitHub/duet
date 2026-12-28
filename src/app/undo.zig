//! THE UNDO STORE — document state, not view state (which is why it
//! lives here beside project.zig and not in src/ui/). movy-free, no
//! atomics: the audio thread never sees this, the UI thread owns it
//! outright. Tested from src/player_tests.zig with the other reducers.
//!
//! THE MODEL (internal_docs/DESIGN.md — DECISION RECORD, the undo model):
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
//! - **EVERY THING HAS ONE LINE OF STEPS (XXXIV.2d3).** A thing is a phrase,
//!   an IT pattern, an instrument slot, the chord table; all that is ever
//!   done to it stands in ITS line, in order, so the last step always fits
//!   what is there. A gesture over several things (a block over two tracks,
//!   CLEAR+NOTES, a paste that brings samples) puts a part into each line,
//!   LINKED: `take` moves the whole of it when it is the last step on all of
//!   them, and else only the part here, and says why (`Hold`).
//!
//! A line holds CAP_RECORDS records and then forgets its oldest STEP.
//! There is no bound on the number of lines: throwing one out for another
//! would leave a thing whose steps are gone while a linked part of them
//! stands elsewhere, and one line costs memory only once it has a step.
//! Losing the oldest step is what every bounded undo does; losing one
//! silently in the MIDDLE is not, which is why an allocation failure clears
//! the whole line instead of leaving a hole.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const itf = duet.it.format;
const swmod = duet.sid.swmod;
const fx = duet.audio.fx; // THE SEND FX (M32) — a unit's knobs
const dustm = duet.sid.dust; // DUST (XIII.c) — a route reads back
const duskm = duet.sid.dusk; // DUSK (XIV.f) — its routes/binds read back in ITS enums

pub const CAP_RECORDS: usize = 256;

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
    /// THE ROW HISTORY of a subtune's orderlists (XXXIV.2b): a whole row
    /// repeated writes several of the lists above in ONE gesture, so its
    /// record stands in none of them. `seqland.pick` says which of the two
    /// histories `^Z` takes a step from.
    swm_rows: u8,
    /// THE RACK as a LIST: the name of the place when no slot is under the
    /// cursor. **IT HOLDS NO RECORDS** (XXXIV.2d3): a clear, a paste, a load
    /// or an import is a step in the line of the slot it wrote, marked
    /// `By.rack`, and `Store.lastOf` finds the last one for a slot that has
    /// no steps of its own.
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
    /// The SWM's TEMPO TABLE + the subtune funktempo pairs (s80) —
    /// the chords argument one table over: sixty-two programs, one
    /// document. The pair records live here too, because "the tune's
    /// tempo" is one target however it is expressed.
    swm_tempo,
    /// THE PATTERN TABLE, as a name: what the save report's CLEAR ALL is
    /// about. It holds no records either (XXXIV.2d3): each pattern the verb
    /// emptied has its part in its own line.
    patterns,
    /// A DUST PATCH (XIII.b) — one scope per D##, the `.swi`/`.sample`
    /// shape: a patch is a slot, and thirty-two of them are thirty-two
    /// documents. The bank lives in the SESSION (not in a module), so
    /// these survive a file open exactly as long as the bank does — the
    /// store is cleared by the same road that clears every other scope.
    dust: u16,
    /// A DUSK PATCH (XIV) — one scope per K##, the D## shape exactly.
    /// The `du_*` addr classes are SCOPE-RELATIVE: under this scope a
    /// `du_field` ordinal is a `duskedit.Field`.
    dusk: u16,
    /// WHICH PATCH A SYNTH SLOT PLAYS (`rig.dust[i].patch`): one line a slot,
    /// under its row on the PROJECT page. Only MOVE TO writes it.
    synth: struct { bank: enum { dust, dusk }, slot: u8 },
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
    /// The WHOLE SWM sequence, as a blob (`.swm_seq` scope). An entry
    /// is one OR two bytes and every structural edit relocates jump
    /// operands, so there is no patch smaller than the list — and at
    /// ≤ 126 bytes the list is smaller than the IT one. `describe`
    /// diffs the two blobs back into a readable line.
    seq_all,
    /// A whole orderlist ROW, repeated or duplicated as new (`.swm_rows`
    /// scope): the row, and a bit for every track it wrote. The values are
    /// those lists, each one whole (`SeqLists`).
    seq_row: struct { row: u8, trks: u16 },
    chan_field: struct { chan: u8, field: u8 }, // @intFromEnum(ordedit.ChanField)
    proj_field: u8,
    // ---- the I## editor (I.2b) --------------------------------------
    ii_field: u8, // @intFromEnum(insedit.Field); .word holds an i32 bitcast
    ii_name,
    /// One note-map row (the played note, 0..119). The value is the
    /// row's two bytes packed as a word: note << 8 | sample.
    ii_map: u8,
    /// The whole 120-entry map as a blob (SHIFT+A spreads one row's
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
    /// One room fader (0 = IT-SUM, 1..4 = chip, 5 = MASTER, 6..9 =
    /// DUST slot + 6, 10..17 = DUSK slot + 10); the value is a
    /// `.fader` — on/off and dB travel as ONE record, so
    /// arming-by-nudge undoes as one gesture.
    mix_fader: u8,
    /// One chip's pan pot (the rig's fact, edited on the console);
    /// the value is a `.word` carrying the i8 as a bitcast i32.
    mix_chip_pan: u8,
    /// ... and one DUST slot's, which is the ROOM's fact (XIII.b+) —
    /// same value shape, different owner and different scope entry.
    mix_syn_pan: u8,
    /// A DUSK slot's BALANCE pot (XIV.b+): the room's fact, the pan
    /// records' value shape, its own class because the pot MEANS a
    /// different thing (§8's strip-chain law) and the history popup
    /// should say so.
    mix_dusk_bal: u8,
    /// A strip EQ (0 = IT-SUM, 1..4 = chip, 5 = MASTER, 6..9 = DUST
    /// slot + 6, 10..17 = DUSK slot + 10 — mix_fader's own numbering);
    /// the value is an `.eq` — on/off and all three bands travel as
    /// ONE record, the fader's arm-by-nudge rule.
    mix_eq: u8,
    /// A channel strip's EQ (the channel index).
    mix_chan_eq: u8,
    /// The master compressor (I.3e — there is exactly one); the value
    /// is a `.comp`, whole-state like the EQ's.
    mix_comp,
    /// The master limiter; the value is a `.lim`.
    mix_lim,
    /// THE SEND FX (M32) — one strip's four SEND amounts, as one
    /// record (the EQ's whole-state rule: a strip is one target). The
    /// value is a `.sends`; the u8 is the strip in the `.zon`'s own
    /// numbering — 0 = IT-SUM, 1..52 = channel, 60..63 = chip+60,
    /// 70..73 = DUST slot+70, 80..87 = DUSK slot+80.
    mix_send: u8,
    /// One FX unit's whole knob set (`.fx_unit` value) — arm-plus-nudge
    /// is one gesture here too, and the units are few enough that the
    /// unit index IS the address.
    mix_fx: u8,
    // ---- the snapshot class (II.2) ----------------------------------
    /// An IT pattern's LENGTH (`.it_pattern` scope names which). The
    /// value is a `.pat_geo` — the arena never frees, so {rows, cells}
    /// restores a resize verbatim: two words, no copy. STRUCTURAL: the
    /// apply runs behind the gate (`stepland.needsGate`: the audio thread
    /// walks pattern cells, and this record moves the pointer).
    pat_len,
    /// An SWM pattern's LENGTH (`.swm_pattern` scope). The value is a
    /// `.blob` of the whole row payload (4 bytes a row), because a
    /// shrink drops rows the undo must bring back — and patterns are
    /// capacity-backed since II.2, so the apply is LIVE (setSeq's
    /// discipline), no cycle.
    swm_pat_len,
    /// A slot CLEARED (II.3, in the slot's own line): `before` is a `.blob`
    /// holding a packed `RackDel` — the object verbatim and its slot — and
    /// `after` is `.none`. STRUCTURAL (the apply tears the graph down).
    /// CLEAR+NOTES links a whole-pattern record in every pattern it emptied
    /// cells in, and an `ii_map_all` in every I## it took keys from.
    rack_del,
    /// A slot OVERWRITTEN (XVII.A1, in its own line): both sides are a
    /// packed `RackDel`, `before` what the slot held and `after` what it
    /// holds now — so LOAD and IMPORT are undoable on a slot that was
    /// already occupied, which is the one gesture in the rack that used
    /// to destroy an instrument with no record at all. (`rack_del` is
    /// the same package with nothing on the far side; this one just has
    /// somewhere to go forwards to.) STRUCTURAL, for `rack_del`'s
    /// reason: the apply writes bytes the audio thread reads.
    rack_set,
    /// XXXII AN INSTRUMENT, PASTED — an ALT+P: `rack_set`'s package
    /// and apply exactly, its own tag only so the history says PASTE and
    /// not LOAD. An I## or K## paste that brings its samples is ONE GROUP
    /// of these: the target slot first, then every P## it filled — so
    /// `^Z`, which walks a group in reverse, ends on the target.
    rack_paste,
    /// XXXIV.2 — an IMPORT and a DUPLICATE of a SID-Wizard instrument:
    /// `rack_set`'s package and apply again, under the names of what they
    /// were. An import that brings chords, and IMPORT ALL with every slot
    /// it fills, is ONE GESTURE led by a `chords_all` in the chord table's
    /// line, and one `^Z` takes all of it.
    rack_import,
    rack_dup,
    /// An I## made from a sample (+I##, and the SOUNDS switch's one per
    /// sample): the same package and apply.
    rack_new,
    /// XXXIV.4 MOVE TO: two slots changed places, both 0-based. One in each
    /// of the two lines, `rack_set`'s package and apply. What else names a
    /// moved slot has a part in its own line (`stepland.moveSlot`), and
    /// `By.move` says of all of them what they are.
    rack_move: struct { from: u16, to: u16 },
    /// ... the patch a DUST or DUSK slot plays, 0-based, as a `.byte`.
    synth_patch,
    /// THE SAMPLE SURGERY's save (M40, `.sample` scope): the whole
    /// `itf.Sample` struct verbatim as a blob BOTH ways — the arena
    /// never frees, so the old PCM pointer inside stays valid and a
    /// restore is a ~120-byte memcpy (`.rack_del`'s argument, on the
    /// edit road). STRUCTURAL: the apply swaps the pointer the audio
    /// thread's voices walk, so it goes behind the gate.
    smp_data,
    /// The WHOLE packed chord table (IV.4, `.swm_chords` scope), as a blob
    /// both ways — every structural chord edit moves the bases,
    /// so there is no patch smaller than the table, and at ≤ 255
    /// bytes the table is small. LIVE (setChords, no cycle).
    chords_all,
    /// The WHOLE packed tempo table (s80, `.swm_tempo` scope) — the
    /// chords argument at ≤ 119 bytes. LIVE (setTempoTable + the
    /// player's re-arm flag, no cycle).
    tempo_all,
    /// One subtune's funktempo pair (s80, same scope); the u8 is the
    /// subtune, the values are 2-byte blobs.
    tempo_pair: u8,
    // ---- THE SAVE REPORT's CLEAR ALL (VIII.5) ------------------------
    /// One IT pattern the verb emptied, and its number. The value is
    /// `pat_len`'s own `.pat_geo` — the arena never frees, so the
    /// cleared cells are still there and "restore" is two words and no
    /// copy. STRUCTURAL, same as `pat_len`.
    pat_clear: u16,
    /// DUPLICATE AS NEW (XXXIV.5d, `.it_pattern` scope): an untouched pattern
    /// became the copy of this one. `pat_len`'s own `.pat_geo`; its other half
    /// is the new position, an `orders_all` in the order list's line. The song
    /// may be playing (`stepland.needsGate`).
    pat_dup: u16,
    /// ... and on SWM SONG (XXXV.6, `.swm_pattern` scope): an empty phrase
    /// became the copy of this one, 0-based. `after` is `swm_pat_len`'s blob;
    /// `before` that too, or, where nobody had typed in it yet, a `.word`: the
    /// length such a phrase has. The other half are the lists that play it.
    sw_pat_dup: u16,
    /// One SWM phrase the verb emptied; the u16 is its 0-based index.
    /// The value is `swm_pat_len`'s blob (4 bytes a row), and the
    /// apply is the same LIVE `setPatternRows`.
    sw_pat_clear: u16,
    // ---- THE MARK's block ops (XII, `.it_pattern` scope) -------------
    /// One block verb, whole. The value is `pat_len`'s own `.pat_geo`
    /// (the SNAPSHOT class): a 500-cell paste is ONE record instead of
    /// 500, so it undoes as the gesture it was and the history stays
    /// readable. The op rides along because "PAT 04 CLEARED" would be a
    /// lie on a paste — a record has to say which verb ran.
    pat_block: struct { pat: u16, op: BlockOp },
    /// ... and the same verb on the SW side (XII.4), one record per
    /// PHRASE it touched. The value is `sw_pat_clear`'s blob (4 bytes a
    /// row) because SW patterns are capacity-backed and a copy is the
    /// only thing that can be put back.
    ///
    /// Each stands in its phrase's own line, and a block over several is
    /// one linked gesture (XXXIV.2d3).
    sw_block: struct { pat: u16, op: BlockOp },
    // ---- DUST (XIII.b) ----------------------------------------------
    /// One VOICE-face scalar (`@intFromEnum(dustedit.Field)`); the value
    /// is a `.word` holding the i32 bitcast, the `ii_field` shape.
    du_field: u8,
    /// XIII.d — the VOICE face's one FLOAT, the grain clock. Its own
    /// class because the word is float BITS: read back as an integer
    /// the popup would print nonsense, and a receipt that lies about
    /// what a press did is worse than no receipt at all.
    du_rate,
    /// The patch's name, as a blob both ways.
    du_name,
    /// One table's CLOCK, whole (`@intFromEnum(dust.Table)`): rate, unit,
    /// length, loop and the three phases travel together, because
    /// arming a table by typing a length and then turning its rate is
    /// one gesture per press and the clock is one target (the EQ rule).
    du_clock: u8,
    /// One STEP of one table — the blob is the step struct verbatim,
    /// which is 2 to 12 bytes depending on the table.
    du_step: struct { tab: u8, row: u8 },
    /// A STRUCTURAL row op: the whole table AND its clock as one blob,
    /// because an insert moves every step after it and relocates the
    /// loop (the `.seq_all` argument, one editor over).
    du_table: u8,
    // ---- DUST's modulation (XIII.c) ---------------------------------
    /// One whole LFO / mod envelope / route, as a blob. The OBJECT is
    /// the target, not the cell: arming an LFO by giving it a shape and
    /// then turning its rate is two presses on one thing, and the popup
    /// line reads better as a diff of the object (the `du_clock` and EQ
    /// argument, one face over).
    du_lfo: u8,
    du_env: u8,
    du_route: u8,
    // ---- DUST's dialect (XIII.e) ------------------------------------
    /// One whole BINDING — row 0 is VELOCITY's, 1..16 the `SFx` macro
    /// slots. Same argument as the three above: a binding is ADDRESSED
    /// and then RANGED, which is three presses on one object.
    du_bind: u8,
    // ---- DUST's FM (XXX.2b) -----------------------------------------
    /// The patch's WHOLE FM section (`dust.FmPatch`) as a blob: an
    /// algorithm is picked and then dialed, and the object is the
    /// section. DUST-only — DUSK has no FM, so the class has no
    /// scope fork to grow.
    du_fm,
};

/// The block verbs a `pat_block` record can carry. The names are the
/// ones the status line and the history print, so they are the user's
/// words and not the code's.
pub const BlockOp = enum {
    cut,
    paste,
    mix,
    translate,
    clear,
    transpose,
    octave,
    set_ins,
    row_del,
    row_ins,
    reverse,
    roll_up,
    roll_down,
    interp,
    /// Not a key on the grid: what CLEAR+NOTES did to this pattern ...
    notes,
    /// ... and a MOVE TO: the numbers of the two slots changed places.
    move,

    /// A verb of the grid acts on a block; these two on the whole pattern.
    pub fn onBlock(self: BlockOp) bool {
        return self != .notes and self != .move;
    }

    pub fn name(self: BlockOp) []const u8 {
        return switch (self) {
            .cut => "CUT",
            .paste => "PASTE",
            .mix => "MIX PASTE",
            .translate => "TRANSLATE",
            .clear => "CLEARED",
            .transpose => "TRANSPOSED",
            .octave => "OCTAVE",
            .set_ins => "SET INSTRUMENT",
            .row_del => "DELETE ROW",
            .row_ins => "INSERT ROW",
            .reverse => "REVERSED",
            .roll_up => "ROLLED UP",
            .roll_down => "ROLLED DOWN",
            .interp => "INTERPOLATED",
            .notes => "CLEAR+NOTES",
            .move => "MOVE",
        };
    }
};

/// Which rack list a delete package belongs to. `.swi` is the loose
/// pool (S##); `.swm_inst` the module's own bank (W##, IV.1) — its
/// references are SWM pattern ROWS, not IT cells.
/// `.dust`/`.dusk` (s123) are the two patch banks: the object is the
/// patch struct verbatim, and a delete puts the DEFAULT patch back —
/// a patch slot is never empty, so "cleared" means "at its default".
pub const RackKind = enum(u8) { sample, instrument, swi, swm_inst, dust, dusk };

/// A SLOT, PACKED: what stood in it, whole — one side of every record that
/// clears or fills one. `pack` writes explicit little-endian bytes; `unpack`
/// returns views INTO the blob (records outlive nothing — the store owns the
/// bytes). The object bytes are the struct VERBATIM (in-process only: arena
/// pointers inside stay valid because the arena never frees, and file
/// operations clear every line).
pub const RackDel = struct {
    kind: RackKind,
    at: u16, // 0-based slot
    name: []const u8 = "", // what it was called then (the popup line)
    obj: []const u8 = "", // raw struct bytes
    /// swi only: the slot's ORIGIN LABEL, so a restore puts back where
    /// the instrument came from as well as what it was. (The `path` and
    /// `dirty` fields that sat beside it went with block XVII — a pool
    /// slot has no file behind it to remember.)
    file: []const u8 = "",

    const HEAD = 9;

    /// The slot's rack label ("P05" / "I03" / "S02") — hex since VII.2, the
    /// number the rack itself shows.
    pub fn slotText(self: *const RackDel, buf: []u8) []const u8 {
        return scopeName(slotScope(self.kind, self.at), buf);
    }

    pub fn pack(self: *const RackDel, gpa: std.mem.Allocator) ![]u8 {
        const out = try gpa.alloc(u8, HEAD + self.name.len + self.obj.len + self.file.len);
        out[0] = @intFromEnum(self.kind);
        std.mem.writeInt(u16, out[1..3], self.at, .little);
        std.mem.writeInt(u16, out[3..5], @intCast(self.name.len), .little);
        std.mem.writeInt(u16, out[5..7], @intCast(self.obj.len), .little);
        std.mem.writeInt(u16, out[7..9], @intCast(self.file.len), .little);
        var o: usize = HEAD;
        for ([_][]const u8{ self.name, self.obj, self.file }) |part| {
            @memcpy(out[o..][0..part.len], part);
            o += part.len;
        }
        return out;
    }

    pub fn unpack(bytes: []const u8) ?RackDel {
        if (bytes.len < HEAD) return null;
        const name_len: usize = std.mem.readInt(u16, bytes[3..5], .little);
        const obj_len: usize = std.mem.readInt(u16, bytes[5..7], .little);
        const file_len: usize = std.mem.readInt(u16, bytes[7..9], .little);
        if (bytes.len < HEAD + name_len + obj_len + file_len) return null;
        return .{
            .kind = std.meta.intToEnum(RackKind, bytes[0]) catch return null,
            .at = std.mem.readInt(u16, bytes[1..3], .little),
            .name = bytes[HEAD..][0..name_len],
            .obj = bytes[HEAD + name_len ..][0..obj_len],
            .file = bytes[HEAD + name_len + obj_len ..][0..file_len],
        };
    }
};

/// SEVERAL ORDER LISTS IN ONE VALUE — a side of a `seq_row`: track, length,
/// bytes, one list after the other.
pub const SeqLists = struct {
    bytes: []const u8,

    /// What every list of a subtune needs.
    pub const MAX = swmod.MAX_TRACKS * (3 + swmod.SEQ_CAP);

    pub fn pack(out: *[MAX]u8, n: *usize, trk: usize, seq: []const u8) void {
        out[n.*] = @intCast(trk);
        std.mem.writeInt(u16, out[n.* + 1 ..][0..2], @intCast(seq.len), .little);
        @memcpy(out[n.* + 3 ..][0..seq.len], seq);
        n.* += 3 + seq.len;
    }

    pub fn next(self: *SeqLists) ?struct { trk: usize, seq: []const u8 } {
        if (self.bytes.len < 3) return null;
        const len = std.mem.readInt(u16, self.bytes[1..3], .little);
        if (self.bytes.len < 3 + @as(usize, len)) return null;
        defer self.bytes = self.bytes[3 + @as(usize, len) ..];
        return .{ .trk = self.bytes[0], .seq = self.bytes[3..][0..len] };
    }
};

/// The line a slot's steps stand in.
pub fn slotScope(kind: RackKind, at: usize) Scope {
    const i: u16 = @intCast(at);
    return switch (kind) {
        .sample => .{ .sample = i },
        .instrument => .{ .it_instrument = i },
        .swi => .{ .swi = .{ .bank = .pool, .idx = i } },
        .swm_inst => .{ .swi = .{ .bank = .swm, .idx = i } },
        .dust => .{ .dust = i },
        .dusk => .{ .dusk = i },
    };
}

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
    /// a strip's four SEND amounts (M32), 0..100 each
    sends: [4]u8,
    /// one FX unit's whole knob set — carried as the room's own struct
    /// so a record cannot describe a unit in a shape the audio side
    /// does not read (the four are one union, tagged by the unit)
    fx_unit: fx.Knobs,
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
    /// THE GESTURE it is a part of: records sharing a group go back
    /// together, over as many lines as they stand in. Every plain edit has
    /// its own. The number rises, so it also says which was made first.
    group: u32 = 0,
    /// Its place in the gesture (what goes in first), how many records the
    /// gesture has over ALL its lines, and how many lines that is. A part
    /// that is gone still counts, so a gesture that lost one is never whole.
    at: u16 = 0,
    of: u16 = 1,
    things: u16 = 1,
    by: By = .hand,
};

/// WHO MADE THE GESTURE.
pub const By = enum {
    hand, // an edit of the thing itself
    rack, // the instrument lists: clear, load, paste, import, duplicate
    move, // ... and MOVE TO, whose parts all go by that name
    block, // a block verb on the SWM grid
    dup, // DUPLICATE AS NEW, on an order list or on SWM SONG
    clear_all, // the save report's button
};

/// A LIST ON SCREEN. A slot or a phrase without steps hands `^Z` to the last
/// gesture its list made (`Store.lastOf`).
pub const List = enum {
    rack,
    patterns,
    clear_all, // the save report: its button and nothing else

    fn made(self: List, by: By) bool {
        return switch (by) {
            // the order list is the only place it is taken back from, beside
            // the new pattern itself
            .hand, .dup => false,
            .rack, .move => self == .rack,
            .block => self == .patterns,
            .clear_all => self != .rack,
        };
    }
};

pub const Dir = enum { undo, redo };

/// WHY ONLY A PART OF A GESTURE GOES: what stands in the way of the rest.
pub const Hold = struct {
    scope: Scope,
    why: Why,
    /// How many more of its things are held.
    others: usize = 0,

    pub const Why = enum {
        /// undo: something newer stands on it there; redo: something older
        /// has to be redone there first
        covered,
        /// it has gone that way there already
        apart,
        /// redo: a new edit there dropped it
        changed,
        /// the line there has forgotten it (256 steps, or dropped)
        gone,
    };
};

/// What `take` would do with the next step of a line.
pub const Next = struct {
    group: u32,
    /// The whole gesture goes. false = only the part in this line.
    whole: bool,
    /// How many things move with it.
    things: usize = 1,
    hold: ?Hold = null,
};

/// A STEP TAKEN: its cursors have moved, and the caller writes what `next`
/// hands it, in that order — an undo walks a gesture backwards, which is the
/// correct inverse of an ordered write. Valid until the next push.
pub const Take = struct {
    store: *const Store,
    dir: Dir,
    /// The line that was asked, and what of the gesture moved.
    scope: Scope,
    what: Next,
    of: usize,
    k: usize = 0,

    pub const Item = struct { scope: Scope, rec: *const Record };

    pub fn next(self: *Take) ?Item {
        while (self.k < self.of) {
            const at = if (self.dir == .redo) self.k else self.of - 1 - self.k;
            self.k += 1;
            for (self.store.stacks.items) |st|
                for (st.recs.items[st.took[0]..st.took[1]]) |*r|
                    if (r.at == at) return .{ .scope = st.scope, .rec = r };
        }
        return null;
    }

    /// The part in the line that was asked, by its LAST store: smpedit lands
    /// a loop window first and the switch that arms it last, and the switch
    /// is what the user thinks they did.
    pub fn own(self: *const Take) *const Record {
        const st = self.store.findConst(self.scope).?;
        return &st.recs.items[st.took[1] - 1];
    }
};

/// Where the history lives when it does not live here (Store.elsewhere).
pub const Elsewhere = struct { scope: Scope, n: usize };

/// One scope's history, oldest first: `recs[0..cursor]` have been DONE
/// (undoable), `recs[cursor..len]` have been UNDONE (redoable).
pub const View = struct {
    recs: []const Record = &.{},
    cursor: usize = 0,
    /// The scope the records came from — the popup needs it because the
    /// `du_*` addr classes are SCOPE-RELATIVE (XIV.b).
    scope: ?Scope = null,
};

const Stack = struct {
    scope: Scope,
    stamp: u64 = 0, // when the hand was last here
    recs: std.ArrayList(Record) = .{},
    cursor: usize = 0,
    /// Where the cursor stood at the last save. A history born after it
    /// stood at its beginning. Says nothing once `Store.lost` is set.
    saved: usize = 0,
    open: bool = false, // the top record is still taking keystrokes
    run: u64 = 0, // the caller's cursor fingerprint for that run
    /// The records the last `take` moved.
    took: [2]usize = .{ 0, 0 },
    /// Its last step could not be written: `dropDoubted` ends the line.
    doubted: bool = false,
    /// Where the cursor was while `stepsOf` counts.
    back: usize = 0,

    /// The step that is next in this direction, as a range.
    fn tip(self: *const Stack, dir: Dir) ?[2]usize {
        const r = self.recs.items;
        switch (dir) {
            .undo => {
                if (self.cursor == 0) return null;
                var i = self.cursor;
                while (i > 0 and r[i - 1].group == r[self.cursor - 1].group) i -= 1;
                return .{ i, self.cursor };
            },
            .redo => {
                if (self.cursor >= r.len) return null;
                var i = self.cursor;
                while (i < r.len and r[i].group == r[self.cursor].group) i += 1;
                return .{ self.cursor, i };
            },
        }
    }

    fn move(self: *Stack, dir: Dir) ?[]const Record {
        const at = self.tip(dir) orelse return null;
        self.cursor = if (dir == .undo) at[0] else at[1];
        self.took = at;
        self.open = false;
        return self.recs.items[at[0]..at[1]];
    }
};

/// A part of a linked gesture that left its line, so that the parts which
/// stay can say where it was.
const Lost = struct { group: u32, scope: Scope, why: Hold.Why };

pub const Store = struct {
    gpa: std.mem.Allocator,
    /// One line per thing, in the order they got their first step.
    stacks: std.ArrayList(*Stack) = .{},
    lost_parts: std.ArrayList(Lost) = .{},
    clock: u64 = 0,
    group_seq: u32 = 0,
    /// The cursor fingerprint the open gesture belongs to (noteCursor).
    open_run: u64 = 0,
    /// While set, pushes share one group id — a compound edit whose
    /// stores must go back TOGETHER.
    group_hold: bool = false,
    group_by: By = .hand,
    /// Records the held gesture has made, those that could not be kept too.
    group_n: u16 = 0,
    /// Bytes held in record blobs — a budget the snapshot classes will
    /// want; zero while only patches are recorded.
    blob_bytes: usize = 0,
    /// Every push, folded or new (XXVIII D3: the commit flash fires
    /// when this moves — one keystroke that landed is one flash).
    edits: u64 = 0,
    /// THE SAVE POINT (II.4, XXXIV.2c): every history remembers where it
    /// stood at the save (`Stack.saved`), and the document is the saved
    /// one when ALL of them stand there again. Never one number over all
    /// of them: an undo in one would hide an edit in another.
    ///
    /// `lost` = one of them can never stand there again (a new edit below
    /// the place, its redo dropped, its oldest step gone, the history
    /// itself gone while it stood elsewhere), or an edit landed without a
    /// record. Unsaved until the next save, whatever is undone.
    lost: bool = false,

    pub fn init(gpa: std.mem.Allocator) Store {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Store) void {
        for (self.stacks.items) |st| self.destroy(st);
        self.stacks.deinit(self.gpa);
        self.lost_parts.deinit(self.gpa);
        self.stacks = .{};
        self.lost_parts = .{};
    }

    fn destroy(self: *Store, st: *Stack) void {
        self.freeRange(st, 0, st.recs.items.len);
        st.recs.deinit(self.gpa);
        self.gpa.destroy(st);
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
        self.edits +%= 1;
        self.open_run = run; // the gesture noteCursor will watch
        self.record(scope, addr, before, after, run) catch self.unrecorded(scope);
    }

    fn record(self: *Store, scope: Scope, addr: Addr, before: Value, after: Value, run: u64) !void {
        const st = try self.stackFor(scope);
        st.stamp = self.tick();
        const len = st.recs.items.len;

        // fold into the open run?
        if (st.open and st.run == run and len > 0 and st.cursor == len and
            std.meta.eql(st.recs.items[len - 1].addr, addr))
        {
            const top = &st.recs.items[len - 1];
            const taken = try self.take_(after);
            self.release(&top.after);
            top.after = taken;
            return;
        }

        self.closeRun();
        // NO BRANCHES: a new edit drops whatever was undone, here and
        // nowhere else
        self.cutFrom(st, st.cursor);
        try st.recs.ensureUnusedCapacity(self.gpa, 1);
        var b = try self.take_(before);
        const a = self.take_(after) catch |err| {
            self.release(&b);
            return err;
        };
        if (!self.group_hold) {
            self.group_seq +%= 1;
            self.group_n = 0;
        }
        while (st.recs.items.len >= CAP_RECORDS) if (!self.dropOldest(st)) break;
        st.recs.appendAssumeCapacity(.{
            .addr = addr,
            .before = b,
            .after = a,
            .group = self.group_seq,
            .at = self.group_n,
            .by = if (self.group_hold) self.group_by else .hand,
        });
        self.group_n +|= 1;
        st.cursor = st.recs.items.len;
        st.open = true;
        st.run = run;
    }

    /// A full line forgets its oldest STEP, whole: half a step would undo
    /// half an edit. Never the gesture that is being made (false).
    fn dropOldest(self: *Store, st: *Stack) bool {
        const r = st.recs.items;
        const g = r[0].group;
        if (self.group_hold and g == self.group_seq) return false;
        var n: usize = 0;
        while (n < r.len and r[n].group == g) n += 1;
        // the save stood under it: out of reach now
        if (st.saved < n) self.lost = true;
        self.mourn(st, 0, n, .gone);
        st.saved -|= n;
        st.cursor -|= n;
        self.freeRange(st, 0, n);
        st.recs.replaceRangeAssumeCapacity(0, n, &.{});
        return true;
    }

    /// An edit LANDED on this thing and nothing remembers it: its steps no
    /// longer fit what is there, so they go, and no undo leads back to the
    /// save. A gesture it was a part of is never whole again.
    pub fn unrecorded(self: *Store, scope: Scope) void {
        if (self.group_hold) self.group_n +|= 1;
        self.clearScope(scope);
        self.lost = true;
    }

    /// A step of this line was taken and could not be written (no memory):
    /// said while the step is being walked, so the line goes after it.
    pub fn doubt(self: *Store, scope: Scope) void {
        if (self.find(scope)) |st| st.doubted = true;
    }

    pub fn dropDoubted(self: *Store) usize {
        var n: usize = 0;
        var i = self.stacks.items.len;
        while (i > 0) {
            i -= 1;
            if (!self.stacks.items[i].doubted) continue;
            self.forget(i);
            self.lost = true;
            n += 1;
        }
        return n;
    }

    /// Ops that must undo TOGETHER: every push until endGroup is a part of
    /// one gesture, whatever lines they stand in, and `take` hands all of it
    /// back at once. Undo applies it in reverse — which is the correct
    /// inverse of an ordered write (smpedit lands a loop window before the
    /// switch that arms it, so the switch must come off before the window
    /// moves).
    pub fn beginGroup(self: *Store) void {
        self.beginGesture(.hand);
    }

    /// ... and which list makes it.
    pub fn beginGesture(self: *Store, by: By) void {
        if (self.group_hold) return;
        self.group_seq +%= 1;
        self.group_n = 0;
        self.group_by = by;
        self.group_hold = true;
    }

    pub fn endGroup(self: *Store) void {
        if (!self.group_hold) return;
        self.group_hold = false;
        // every part learns how many there are; they are the last records
        // of their lines, nothing else was pushed since
        var things: u16 = 0;
        for (self.stacks.items) |st| things += @intFromBool(self.madeNow(st) > 0);
        for (self.stacks.items) |st| {
            const r = st.recs.items;
            for (r[r.len - self.madeNow(st) ..]) |*x| {
                x.of = self.group_n;
                x.things = things;
            }
        }
    }

    fn madeNow(self: *const Store, st: *const Stack) usize {
        const r = st.recs.items;
        var n: usize = 0;
        while (n < r.len and r[r.len - 1 - n].group == self.group_seq) n += 1;
        return n;
    }

    /// End the open gesture: the next edit starts a new record even on
    /// the same cell. Called for any cursor move, any other verb, the
    /// popup, and undo/redo themselves.
    pub fn closeRun(self: *Store) void {
        for (self.stacks.items) |st| st.open = false;
    }

    /// Forget what the scope could REDO — the cancelled-edit road (s166:
    /// ESC on an open name undoes its typing, and a text you took back
    /// is not a step forward). The same rule a new edit applies: below
    /// the save point the redo path back to it is gone.
    pub fn dropRedo(self: *Store, scope: Scope) void {
        self.dropRedoFrom(scope, 0);
    }

    /// ... or only from record `at` on: what was done after a step in
    /// ANOTHER scope that is gone (XXXIV.2b). Never touches what is done.
    pub fn dropRedoFrom(self: *Store, scope: Scope, at: usize) void {
        const st = self.find(scope) orelse return;
        self.cutFrom(st, @max(at, st.cursor));
    }

    /// Drop every record from `from` on (the cursor is at or below it),
    /// and with them the way back to a save that stood above it.
    fn cutFrom(self: *Store, st: *Stack, from: usize) void {
        if (from >= st.recs.items.len) return;
        if (st.saved > from) self.lost = true;
        self.mourn(st, from, st.recs.items.len, .changed);
        self.freeRange(st, from, st.recs.items.len);
        st.recs.shrinkRetainingCapacity(from);
    }

    /// These parts leave their line. The rest of their gesture knows that one
    /// is missing without this (`Record.of`); with it, it can say which.
    fn mourn(self: *Store, st: *const Stack, from: usize, to: usize, why: Hold.Why) void {
        var last: ?u32 = null;
        for (st.recs.items[from..to]) |r| {
            if (r.things < 2 or last == r.group) continue;
            last = r.group;
            self.lost_parts.append(self.gpa, .{ .group = r.group, .scope = st.scope, .why = why }) catch return;
        }
    }

    // ------------------------------------------------------------ walk

    /// The next step of ONE line, oldest-first as stored. UNDO hands back
    /// the group below the cursor (apply it in REVERSE, writing
    /// `before`); REDO hands back the group at the cursor (apply it
    /// forward, writing `after`). null = nothing to do.
    ///
    /// It knows nothing of the other lines a gesture stands in: `take` is
    /// the road the keys use.
    pub fn step(self: *Store, scope: Scope, dir: Dir) ?[]const Record {
        const st = self.find(scope) orelse return null;
        st.stamp = self.tick();
        return st.move(dir);
    }

    /// WHAT THE NEXT `^Z` (or `^Y`) HERE IS: the whole gesture when it is the
    /// next step on ALL its things, else only the part in this line, with
    /// the reason. null = this line has nothing in that direction.
    pub fn next(self: *const Store, scope: Scope, dir: Dir) ?Next {
        const own = self.findConst(scope) orelse return null;
        const at = own.tip(dir) orelse return null;
        const rec = own.recs.items[at[0]];
        var out = Next{ .group = rec.group, .whole = true };
        if (rec.of == at[1] - at[0]) return out; // all of it stands here

        var found: usize = 0;
        var things: usize = 0;
        for (self.stacks.items) |st| {
            const r = st.recs.items;
            if (st.tip(dir)) |x| if (r[x[0]].group == rec.group) {
                found += x[1] - x[0];
                things += 1;
                continue;
            };
            for (r, 0..) |x, i| if (x.group == rec.group) {
                const waiting = (i < st.cursor) == (dir == .undo);
                hold(&out, st.scope, if (waiting) .covered else .apart);
                break;
            };
        }
        for (self.lost_parts.items) |p| {
            if (p.group == rec.group and !std.meta.eql(p.scope, scope)) hold(&out, p.scope, p.why);
        }
        // the count is the judge, the names are for the message
        out.whole = out.hold == null and found == rec.of;
        if (out.whole) out.things = things;
        return out;
    }

    fn hold(out: *Next, scope: Scope, why: Hold.Why) void {
        if (out.hold) |*h| h.others += 1 else out.hold = .{ .scope = scope, .why = why };
    }

    /// TAKE IT: move the cursor of every line that `next` names. The caller
    /// writes what comes back and nothing else.
    pub fn take(self: *Store, scope: Scope, dir: Dir) ?Take {
        return self.takeAs(scope, dir, self.next(scope, dir) orelse return null);
    }

    /// ... as the caller judged it, who knows more about the lines than the
    /// store does (`seqland.take`). `what` is `next`'s, whole or cut to the part
    /// in this line.
    pub fn takeAs(self: *Store, scope: Scope, dir: Dir, what: Next) Take {
        self.closeRun();
        const own = self.find(scope).?;
        for (self.stacks.items) |st| {
            st.took = .{ 0, 0 };
            if (st == own) continue;
            const x = st.tip(dir) orelse continue;
            if (!what.whole or st.recs.items[x[0]].group != what.group) continue;
            st.stamp = self.tick();
            _ = st.move(dir);
        }
        own.stamp = self.tick(); // the newest of them: the hand is here
        const recs = own.move(dir).?;
        return .{ .store = self, .dir = dir, .scope = scope, .what = what, .of = recs[0].of };
    }

    /// THE LAST GESTURE A LIST MADE that stands (forwards: the first one that
    /// was taken back), as the line of its first slot or pattern. null =
    /// there is none, or it is not the next step on all its things.
    pub fn lastOf(self: *const Store, list: List, dir: Dir) ?Scope {
        var best: ?Record = null;
        var at: Scope = undefined;
        for (self.stacks.items) |st| {
            const r = st.recs.items;
            for (if (dir == .undo) r[0..st.cursor] else r[st.cursor..]) |x| {
                // the chords an import brought are not what the list shows
                if (!list.made(x.by) or x.addr == .chords_all) continue;
                if (best) |b| {
                    if (x.group == b.group) {
                        if (x.at > b.at) continue;
                    } else if ((x.group > b.group) != (dir == .undo)) continue;
                }
                best = x;
                at = st.scope;
            }
        }
        const b = best orelse return null;
        const n = self.next(at, dir) orelse return null;
        return if (n.group == b.group and n.whole) at else null;
    }

    /// How many presses `lastOf` has left, one after the other.
    pub fn stepsOf(self: *Store, list: List, dir: Dir) usize {
        // walk them, and put every cursor back: a `take` moves nothing else
        for (self.stacks.items) |st| st.back = st.cursor;
        defer for (self.stacks.items) |st| {
            st.cursor = st.back;
        };
        var n: usize = 0;
        while (self.lastOf(list, dir)) |scope| : (n += 1) {
            const g = self.next(scope, dir).?.group;
            for (self.stacks.items) |st| {
                const x = st.tip(dir) orelse continue;
                if (st.recs.items[x[0]].group == g) st.cursor = if (dir == .undo) x[0] else x[1];
            }
        }
        return n;
    }

    // ------------------------------------------------ save point (II.4)

    /// A save happened: the document AS IT IS is the reference the `*`
    /// measures against from now on. Ends the open gesture too — a
    /// keystroke folding across a save would move the document without
    /// moving any cursor.
    pub fn markSaved(self: *Store) void {
        for (self.stacks.items) |st| st.saved = st.cursor;
        self.lost = false;
        self.closeRun();
    }

    /// Is the document provably the saved one? The histories cover every
    /// RECORDED edit; anything unrecorded is the session's sticky flag
    /// (imports, structural ops without records), OR'd in by the caller.
    pub fn isClean(self: *const Store) bool {
        if (self.lost) return false;
        for (self.stacks.items) |st| if (st.cursor != st.saved) return false;
        return true;
    }

    /// How many steps each direction — for the status line's signpost
    /// ("nothing to undo in PATTERN 04 (12 steps in PATTERN 03)").
    pub fn depth(self: *const Store, scope: Scope, dir: Dir) usize {
        const st = self.findConst(scope) orelse return 0;
        return switch (dir) {
            .undo => st.cursor,
            .redo => st.recs.items.len - st.cursor,
        };
    }

    /// How many PRESSES each direction — groups count once. `depth`
    /// counts records, which is what the popup lists; this is what
    /// "(3 more)" in the status line means.
    pub fn steps(self: *const Store, scope: Scope, dir: Dir) usize {
        const st = self.findConst(scope) orelse return 0;
        const r = st.recs.items;
        const from: usize = if (dir == .undo) 0 else st.cursor;
        const to: usize = if (dir == .undo) st.cursor else r.len;
        var n: usize = 0;
        var i = from;
        while (i < to) : (i += 1) {
            if (i == from or r[i].group != r[i - 1].group) n += 1;
        }
        return n;
    }

    /// WHEN this scope was last written or walked — the same tick
    /// `elsewhere` ranks by. The open text field asks it whether anything
    /// was typed (s166). 0 = never touched.
    pub fn stampOf(self: *const Store, scope: Scope) u64 {
        const st = self.findConst(scope) orelse return 0;
        return st.stamp;
    }

    /// The scope's history for the popup. Never allocates.
    pub fn view(self: *const Store, scope: Scope) View {
        const st = self.findConst(scope) orelse return .{ .scope = scope };
        return .{ .recs = st.recs.items, .cursor = st.cursor, .scope = scope };
    }

    /// The most recently touched OTHER scope that still has history.
    /// This is the signpost half of per-target undo: pressing ^Z where
    /// there is nothing to undo must say where the history IS, or a
    /// safe no-op reads as a broken key.
    pub fn elsewhere(self: *const Store, not: Scope, dir: Dir) ?Elsewhere {
        var best: ?*const Stack = null;
        for (self.stacks.items) |st| {
            if (std.meta.eql(st.scope, not)) continue;
            if (self.depth(st.scope, dir) == 0) continue;
            if (best == null or st.stamp > best.?.stamp) best = st;
        }
        const b = best orelse return null;
        return .{ .scope = b.scope, .n = self.depth(b.scope, dir) };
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
        for (self.stacks.items, 0..) |st, i| {
            if (!std.meta.eql(st.scope, scope)) continue;
            self.forget(i);
            return;
        }
    }

    /// One history goes, whole. Standing where it stood at the save it
    /// changes nothing; standing elsewhere it was the only way back.
    fn forget(self: *Store, i: usize) void {
        const st = self.stacks.orderedRemove(i);
        if (st.cursor != st.saved) self.lost = true;
        self.mourn(st, 0, st.recs.items.len, .gone);
        self.destroy(st);
    }

    /// Every scope of one kind — what a verb that rewrites a whole namespace
    /// owes the history when it cannot carry it along. How many had steps.
    pub fn clearKind(self: *Store, tag: std.meta.Tag(Scope)) usize {
        var n: usize = 0;
        var i = self.stacks.items.len;
        while (i > 0) {
            i -= 1;
            if (self.stacks.items[i].scope != tag) continue;
            n += @intFromBool(self.stacks.items[i].recs.items.len > 0);
            self.forget(i);
        }
        return n;
    }

    /// A new document: nothing that came before means anything now —
    /// the save point included (a fresh document is clean).
    pub fn clearAll(self: *Store) void {
        self.deinit();
        self.lost = false;
    }

    // THE RENUMBER PASSES ARE GONE (M27). They existed for exactly one
    // reason — a rack DELETE used to shift every slot above the hole,
    // so the records and scope keys had to be dragged through the same
    // renumbering ("a verb that RENUMBERS a namespace renumbers the
    // undo records in it", II.3's rule 3). Under THE SLOT LAW nothing
    // ever shifts: a clear puts the slot back to blank and leaves it
    // exactly where it is. ~200 lines of the most intricate machinery
    // in this file went with the problem it solved.

    fn tick(self: *Store) u64 {
        self.clock += 1;
        return self.clock;
    }

    fn find(self: *Store, scope: Scope) ?*Stack {
        for (self.stacks.items) |st| if (std.meta.eql(st.scope, scope)) return st;
        return null;
    }

    fn findConst(self: *const Store, scope: Scope) ?*const Stack {
        for (self.stacks.items) |st| if (std.meta.eql(st.scope, scope)) return st;
        return null;
    }

    /// The thing's line, created on its first step.
    fn stackFor(self: *Store, scope: Scope) !*Stack {
        if (self.find(scope)) |st| return st;
        try self.stacks.ensureUnusedCapacity(self.gpa, 1);
        const st = try self.gpa.create(Stack);
        st.* = .{ .scope = scope };
        self.stacks.appendAssumeCapacity(st);
        return st;
    }

    /// Blobs belong to the store: a pushed one is copied in, and freed
    /// with the record that held it.
    fn take_(self: *Store, v: Value) !Value {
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
        for (st.recs.items[from..to]) |*r| {
            self.release(&r.before);
            self.release(&r.after);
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
        // DUST's own rack label, hex like the rest (XIII.b)
        .dust => |i| std.fmt.bufPrint(buf, "D{X:0>2}", .{i + 1}) catch "DUST PATCH",
        // ... and DUSK's (XIV)
        .dusk => |i| std.fmt.bufPrint(buf, "K{X:0>2}", .{i + 1}) catch "DUSK PATCH",
        .synth => |s| std.fmt.bufPrint(buf, "{s}{d}", .{
            @as([]const u8, if (s.bank == .dust) "DUST" else "DUSK"), s.slot + 1,
        }) catch "SYNTH SLOT",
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
        .swm_rows => |sub| if (sub == 0)
            "SWM ROWS"
        else
            (std.fmt.bufPrint(buf, "SWM ROWS ST{d}", .{sub + 1}) catch "SWM ROWS"),
        .project => "PROJECT",
        .rack => "INSTRUMENT LIST",
        .mixer => "MIXER",
        .swm_chords => "SW CHORDS",
        .swm_tempo => "SW TEMPO",
        .patterns => "PATTERNS",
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

/// A route's blob, read back as the sentence the matrix draws — the
/// record IS the struct, so the line can say where the route points
/// instead of just naming its row (XIII.c).
/// A route reads back in ITS OWN enums — the `du_*` classes are
/// SCOPE-RELATIVE, and the two synths' route structs are the same
/// SIZE with diverging ordinals, so decoding a DUSK blob as a DUST
/// route prints the wrong words without failing (found by XIV.f's
/// review of these arms: a dusk route at `drive` read back "pw_1").
fn describeRoute(scope: ?Scope, where: []const u8, blob: []const u8, buf: []u8) []const u8 {
    const fallback = std.fmt.bufPrint(buf, "{s}", .{where}) catch where;
    if (scope != null and scope.? == .dusk) {
        if (blob.len != @sizeOf(duskm.ModRoute)) return fallback;
        var rt: duskm.ModRoute = undefined;
        @memcpy(std.mem.asBytes(&rt), blob);
        if (rt.dst == .none) return std.fmt.bufPrint(buf, "{s}  off", .{where}) catch fallback;
        return std.fmt.bufPrint(buf, "{s}  {s} > {s} {d}", .{
            where, rt.src.label(), rt.dst.label(), rt.amount,
        }) catch fallback;
    }
    if (blob.len != @sizeOf(dustm.ModRoute)) return fallback;
    var rt: dustm.ModRoute = undefined;
    @memcpy(std.mem.asBytes(&rt), blob);
    if (rt.dst == .none) return std.fmt.bufPrint(buf, "{s}  off", .{where}) catch fallback;
    return std.fmt.bufPrint(buf, "{s}  {s} > {s} {d}", .{
        where,
        rt.src.label(),
        rt.dst.label(),
        rt.amount,
    }) catch fallback;
}

/// XIII.e — one binding, as the history reads it: what it points at
/// and the range the pattern moves it across. Scope-relative like the
/// route above (XIV.f's binds live under `.dusk`).
fn describeBind(scope: ?Scope, where: []const u8, blob: []const u8, buf: []u8) []const u8 {
    const fallback = std.fmt.bufPrint(buf, "{s}", .{where}) catch where;
    if (scope != null and scope.? == .dusk) {
        if (blob.len != @sizeOf(duskm.Bind)) return fallback;
        var b: duskm.Bind = undefined;
        @memcpy(std.mem.asBytes(&b), blob);
        if (b.dest == .none) return std.fmt.bufPrint(buf, "{s}  off", .{where}) catch fallback;
        return std.fmt.bufPrint(buf, "{s}  {s} {d}..{d}", .{
            where, b.dest.label(), b.min, b.max,
        }) catch fallback;
    }
    if (blob.len != @sizeOf(dustm.Bind)) return fallback;
    var b: dustm.Bind = undefined;
    @memcpy(std.mem.asBytes(&b), blob);
    if (b.dest == .none) return std.fmt.bufPrint(buf, "{s}  off", .{where}) catch fallback;
    return std.fmt.bufPrint(buf, "{s}  {s} {d}..{d}", .{
        where,
        b.dest.label(),
        b.min,
        b.max,
    }) catch fallback;
}

/// XXX.2b — an FM record is the whole section twice over, so the line is
/// the DIFF: the first thing that changed, in the face's own words
/// (`FM  OP1 RATIO 1.000 > 2.760`, `FM  ALGO SID LAST > BEND`).
fn describeFm(scope: ?Scope, where: []const u8, before: []const u8, after: []const u8, buf: []u8) []const u8 {
    const fallback = std.fmt.bufPrint(buf, "{s}", .{where}) catch where;
    if (scope != null and scope.? != .dust) return fallback;
    if (before.len != @sizeOf(dustm.FmPatch) or after.len != @sizeOf(dustm.FmPatch)) return fallback;
    var a: dustm.FmPatch = undefined;
    var b: dustm.FmPatch = undefined;
    @memcpy(std.mem.asBytes(&a), before);
    @memcpy(std.mem.asBytes(&b), after);
    const fmc = duet.sid.fm;
    const onoff = struct {
        fn s(x: bool) []const u8 {
            return if (x) "on" else "off";
        }
    }.s;
    if (a.on != b.on) return std.fmt.bufPrint(buf, "{s}  {s} > {s}", .{ where, onoff(a.on), onoff(b.on) }) catch fallback;
    if (a.retrig != b.retrig) return std.fmt.bufPrint(buf, "{s}  RETRIG {s} > {s}", .{ where, a.retrig.label(), b.retrig.label() }) catch fallback;
    if (a.algo != b.algo) return std.fmt.bufPrint(buf, "{s}  ALGO {s} > {s}", .{
        where, fmc.ALGOS[@min(@intFromEnum(a.algo), 5)].name, fmc.ALGOS[@min(@intFromEnum(b.algo), 5)].name,
    }) catch fallback;
    if (a.carrier != b.carrier) return std.fmt.bufPrint(buf, "{s}  CARRIER {d:.2} > {d:.2}", .{ where, a.carrier, b.carrier }) catch fallback;
    if (a.floor != b.floor) return std.fmt.bufPrint(buf, "{s}  FLOOR {s} > {s}", .{ where, @tagName(a.floor), @tagName(b.floor) }) catch fallback;
    if (a.lock != b.lock) return std.fmt.bufPrint(buf, "{s}  LOCK {s} > {s}", .{ where, onoff(a.lock), onoff(b.lock) }) catch fallback;
    for (a.amt, b.amt, 0..) |x, y, k| {
        if (x == y) continue;
        const edge = fmc.ALGOS[@min(@intFromEnum(b.algo), 5)].edges[k];
        const into_sid = edge != null and edge.?.to == .sid;
        return (if (into_sid)
            std.fmt.bufPrint(buf, "{s}  LINK {d}  {d:.0} > {d:.0} %", .{ where, k + 1, x, y })
        else
            std.fmt.bufPrint(buf, "{s}  LINK {d}  {d:.2} > {d:.2}", .{ where, k + 1, x, y })) catch fallback;
    }
    for (a.ops, b.ops, 0..) |x, y, i| {
        const n = i + 1;
        if (x.wave != y.wave or x.duty != y.duty)
            return std.fmt.bufPrint(buf, "{s}  OP{d} WAVE {s} > {s}", .{ where, n, @tagName(x.wave), @tagName(y.wave) }) catch fallback;
        if (x.ratio != y.ratio) return std.fmt.bufPrint(buf, "{s}  OP{d} RATIO {d:.3} > {d:.3}", .{ where, n, x.ratio, y.ratio }) catch fallback;
        if (x.hz != y.hz) return std.fmt.bufPrint(buf, "{s}  OP{d} FIXED {d:.1} > {d:.1} Hz", .{ where, n, x.hz, y.hz }) catch fallback;
        if (x.detune != y.detune) return std.fmt.bufPrint(buf, "{s}  OP{d} DETUNE {d} > {d}", .{ where, n, x.detune, y.detune }) catch fallback;
        const env_names = [4][]const u8{ "A", "D", "S", "R" };
        for (x.env, y.env, env_names) |ex, ey, en| {
            if (ex != ey) return std.fmt.bufPrint(buf, "{s}  OP{d} {s} {d} > {d}", .{ where, n, en, ex, ey }) catch fallback;
        }
        if (a.fb[i] != b.fb[i]) return std.fmt.bufPrint(buf, "{s}  OP{d} FDBK {d:.2} > {d:.2}", .{ where, n, a.fb[i], b.fb[i] }) catch fallback;
        if (a.out[i] != b.out[i]) return std.fmt.bufPrint(buf, "{s}  OP{d} HEARD {d:.2} > {d:.2}", .{ where, n, a.out[i], b.out[i] }) catch fallback;
    }
    const s = fmc.MAX_OPS;
    if (a.out[s] != b.out[s]) return std.fmt.bufPrint(buf, "{s}  SID HEARD {d:.2} > {d:.2}", .{ where, a.out[s], b.out[s] }) catch fallback;
    // Phase 3 — the SID IN row
    if (a.pw_src != b.pw_src) return std.fmt.bufPrint(buf, "{s}  PW FROM {s} > {s}", .{ where, @tagName(a.pw_src), @tagName(b.pw_src) }) catch fallback;
    if (a.pw_amt != b.pw_amt) return std.fmt.bufPrint(buf, "{s}  PW {d} > {d}", .{ where, a.pw_amt, b.pw_amt }) catch fallback;
    if (a.cut_src != b.cut_src) return std.fmt.bufPrint(buf, "{s}  CUT FROM {s} > {s}", .{ where, @tagName(a.cut_src), @tagName(b.cut_src) }) catch fallback;
    if (a.cut_amt != b.cut_amt) return std.fmt.bufPrint(buf, "{s}  CUT {d} > {d}", .{ where, a.cut_amt, b.cut_amt }) catch fallback;
    if (a.sync_src != b.sync_src) return std.fmt.bufPrint(buf, "{s}  SYNC {s} > {s}", .{ where, @tagName(a.sync_src), @tagName(b.sync_src) }) catch fallback;
    return fallback;
}

/// DUST's four tables, by the names the face draws (XIII.b).
fn dustTableName(tb: u8) []const u8 {
    return switch (tb) {
        0 => "WAVE",
        1 => "PITCH",
        2 => "PULSE",
        else => "FILTER",
    };
}

/// ... and DUSK's (XIV.b) — the `du_*` classes are SCOPE-RELATIVE, so
/// the same table ordinal names a different face under a `.dusk` scope.
fn duskTableName(tb: u8) []const u8 {
    return switch (tb) {
        0 => "MORPH",
        1 => "PITCH",
        else => "FILTER",
    };
}

fn scopeTableName(scope: ?Scope, tb: u8) []const u8 {
    if (scope) |sc| {
        if (sc == .dusk) return duskTableName(tb);
    }
    return dustTableName(tb);
}

/// `addrText` with the SCOPE at hand, for the classes whose meaning is
/// scope-relative (the du-table trio). Callers holding a whole record
/// use this; the scopeless `addrText` keeps reading as DUST's.
pub fn addrTextIn(scope: ?Scope, addr: Addr, buf: []u8) []const u8 {
    switch (addr) {
        .du_clock => |tb| return std.fmt.bufPrint(buf, "{s} CLOCK", .{scopeTableName(scope, tb)}) catch "clock",
        .du_step => |s2| return std.fmt.bufPrint(buf, "{s} {X:0>2}", .{ scopeTableName(scope, s2.tab), s2.row }) catch "step",
        .du_table => |tb| return std.fmt.bufPrint(buf, "{s} TABLE", .{scopeTableName(scope, tb)}) catch "table",
        else => return addrText(addr, buf),
    }
}

/// WHERE an edit landed, compact enough for the status line's receipt.
pub fn addrText(addr: Addr, buf: []u8) []const u8 {
    return switch (addr) {
        .cell => |c| std.fmt.bufPrint(buf, "R{d:0>2} C{d:0>2}", .{ c.row, c.chan + 1 }) catch "cell",
        .swrow => |r| std.fmt.bufPrint(buf, "R{d:0>2}", .{r}) catch "row",
        .ins_byte => |off| std.fmt.bufPrint(buf, "BYTE {X:0>2}", .{off}) catch "byte",
        .ins_whole => "TABLE EDIT",
        .smp_field, .proj_field, .ii_field, .du_field => |f| std.fmt.bufPrint(buf, "FIELD {d}", .{f}) catch "field",
        .smp_name, .ii_name, .du_name => "NAME",
        .smp_data => "PCM EDIT",
        .du_rate => "GRAIN RATE",
        // the four tables by name — a receipt that says "TABLE 2" makes
        // the reader count enum members
        .du_lfo => |i| std.fmt.bufPrint(buf, "LFO {c}", .{@as(u8, 'A') + @min(i, 3)}) catch "lfo",
        .du_env => |i| std.fmt.bufPrint(buf, "ENV {c}", .{@as(u8, 'A') + @min(i, 1)}) catch "env",
        .du_route => |i| std.fmt.bufPrint(buf, "ROUTE {d}", .{@as(usize, i) + 1}) catch "route",
        .du_bind => |i| if (i == 0)
            "VELOCITY"
        else
            std.fmt.bufPrint(buf, "MACRO {X:0>2}", .{@as(usize, i)}) catch "macro",
        .du_fm => "FM",
        .du_clock => |tb| std.fmt.bufPrint(buf, "{s} CLOCK", .{dustTableName(tb)}) catch "clock",
        .du_step => |s2| std.fmt.bufPrint(buf, "{s} {X:0>2}", .{ dustTableName(s2.tab), s2.row }) catch "step",
        .du_table => |tb| std.fmt.bufPrint(buf, "{s} TABLE", .{dustTableName(tb)}) catch "table",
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
        .seq_row => |r| std.fmt.bufPrint(buf, "ROW {X:0>2}", .{r.row}) catch "ROW",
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
            // the strip names wear the s93 rename (DUST1..4 / DUSK1..8)
            6, 7, 8, 9 => std.fmt.bufPrint(buf, "DUST{d} FADER", .{w - 5}) catch "FADER",
            10...17 => std.fmt.bufPrint(buf, "DUSK{d} FADER", .{w - 9}) catch "FADER",
            else => std.fmt.bufPrint(buf, "SID{d} FADER", .{w}) catch "FADER",
        },
        .mix_chip_pan => |c| std.fmt.bufPrint(buf, "SID{d} PAN", .{c + 1}) catch "PAN",
        .mix_syn_pan => |s| std.fmt.bufPrint(buf, "DUST{d} PAN", .{s + 1}) catch "PAN",
        .mix_dusk_bal => |s| std.fmt.bufPrint(buf, "DUSK{d} BAL", .{s + 1}) catch "BAL",
        .mix_eq => |w| switch (w) {
            0 => "IT EQ",
            5 => "MASTER EQ",
            6, 7, 8, 9 => std.fmt.bufPrint(buf, "DUST{d} EQ", .{w - 5}) catch "EQ",
            10...17 => std.fmt.bufPrint(buf, "DUSK{d} EQ", .{w - 9}) catch "EQ",
            else => std.fmt.bufPrint(buf, "SID{d} EQ", .{w}) catch "EQ",
        },
        .mix_chan_eq => |c| std.fmt.bufPrint(buf, "CH{d:0>2} EQ", .{c + 1}) catch "EQ",
        .mix_comp => "MASTER COMP",
        .mix_lim => "MASTER LIM",
        // THE SENDS (M32): the strip in the numbering the `.zon` uses
        .mix_send => |w| switch (w) {
            0 => "IT SUM SENDS",
            else => if (w >= 80)
                std.fmt.bufPrint(buf, "DUSK{d} SENDS", .{w - 79}) catch "SENDS"
            else if (w >= 70)
                std.fmt.bufPrint(buf, "DUST{d} SENDS", .{w - 69}) catch "SENDS"
            else if (w >= 60)
                std.fmt.bufPrint(buf, "SID{d} SENDS", .{w - 59}) catch "SENDS"
            else
                std.fmt.bufPrint(buf, "CH{d:0>2} SENDS", .{w}) catch "SENDS",
        },
        .mix_fx => |u| switch (@as(fx.Unit, @enumFromInt(@min(u, 3)))) {
            .delay => "DELAY",
            .reverb => "REVERB",
            .chorus => "CHORUS",
            .drive => "DRIVE",
        },
        .pat_len, .swm_pat_len => "LENGTH",
        .rack_del => "DELETE",
        .rack_set => "LOAD",
        .rack_paste => "PASTE",
        .rack_import => "IMPORT",
        .rack_dup => "DUPLICATE",
        .rack_new => "NEW",
        .rack_move => "MOVE",
        .synth_patch => "PATCH",
        .chords_all => "CHORDS",
        .tempo_all => "PROGRAMS",
        .tempo_pair => |s| std.fmt.bufPrint(buf, "SUBT {d}", .{s + 1}) catch "SUBTUNE",
        // VIII.5: the scope is the whole table, so the addr says WHICH
        .pat_clear => |p| std.fmt.bufPrint(buf, "PAT {X:0>2}", .{p}) catch "PATTERN",
        .pat_dup, .sw_pat_dup => "DUPLICATE",
        .sw_pat_clear => |p| std.fmt.bufPrint(buf, "PHRASE {X:0>2}", .{p + 1}) catch "PHRASE",
        .pat_block => |b| std.fmt.bufPrint(buf, "PAT {X:0>2}", .{b.pat}) catch "PATTERN",
        .sw_block => |b| std.fmt.bufPrint(buf, "PHRASE {X:0>2}", .{b.pat + 1}) catch "PHRASE",
    };
}

/// WHAT A STEP DID, in one word, where the line is named beside it: the verb
/// of a block, a clear, a paste. null = the address says it better.
pub fn verbOf(rec: *const Record) ?[]const u8 {
    if (rec.by == .move) return "MOVE";
    if (rec.by == .dup) return "DUPLICATE";
    return switch (rec.addr) {
        inline .pat_block, .sw_block => |b| b.op.name(),
        .pat_clear, .sw_pat_clear => "CLEAR ALL",
        .rack_del, .rack_set, .rack_paste, .rack_import, .rack_dup, .rack_new, .rack_move, .chords_all, .ii_map_all => addrText(rec.addr, &.{}),
        else => null,
    };
}

/// A thing's name beside another: only the number when both are phrases, or
/// both patterns ("2A" next to "SW PHRASE 2B").
pub fn besideName(scope: Scope, by: Scope, buf: []u8) []const u8 {
    const name = scopeName(scope, buf);
    const same = std.meta.activeTag(scope) == std.meta.activeTag(by);
    return if (same and (scope == .swm_pattern or scope == .it_pattern)) name[name.len - 2 ..] else name;
}

/// WHY ONLY A PART WENT, by name: "2A was changed after it".
pub fn holdText(h: Hold, beside: Scope, dir: Dir, buf: []u8) []const u8 {
    var nb: [32]u8 = undefined;
    var ob: [24]u8 = undefined;
    const others: []const u8 = if (h.others == 0) "" else std.fmt.bufPrint(&ob, " (and {d} more)", .{h.others}) catch "";
    return std.fmt.bufPrint(buf, "{s}{s} {s}", .{
        besideName(h.scope, beside, &nb), others, switch (h.why) {
            .covered => if (dir == .undo) "was changed after it" else @as([]const u8, "has older steps to redo"),
            .apart => if (dir == .undo) "has undone it already" else "has redone it already",
            .changed => "was changed since",
            .gone => "has forgotten it",
        },
    }) catch "the rest was changed";
}

/// One history line: where, from what, to what. The same text feeds the
/// popup, the status line and the tests — the house habit
/// (swiedit/smpedit describe).
pub fn describe(rec: Record, buf: []u8) []const u8 {
    return describeIn(null, rec, buf);
}

/// `describe` with the record's SCOPE at hand — the du-table classes
/// name a different face under a `.dusk` scope (XIV.b).
pub fn describeIn(scope: ?Scope, rec: Record, buf: []u8) []const u8 {
    var w: [16]u8 = undefined;
    const where = addrTextIn(scope, rec.addr, &w);
    // what followed a moved sample: an I##'s map, a K##'s wavetable
    if (rec.by == .move) switch (rec.addr) {
        .ii_map_all => return "MOVE  SAMPLE MAP",
        .du_field => return std.fmt.bufPrint(buf, "MOVE  P{X:0>2} > P{X:0>2}", .{ wordOf(rec.before), wordOf(rec.after) }) catch "MOVE",
        else => {},
    };
    // ... and what an order list got from DUPLICATE AS NEW: its new number, the
    // first byte that is another one, because no position had it before
    if (rec.by == .dup) switch (rec.addr) {
        .orders_all => {
            const was = valText(rec.before);
            for (valText(rec.after), 0..) |n, i| if (i >= was.len or was[i] != n)
                return std.fmt.bufPrint(buf, "DUPLICATE  ORDER {d:0>3} plays {X:0>2}", .{ i, n }) catch "DUPLICATE";
        },
        .seq_all, .seq_row => return describeSeqDup(rec, buf),
        else => {},
    };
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
        .mix_chip_pan, .mix_syn_pan, .mix_dusk_bal => std.fmt.bufPrint(buf, "{s}  {d} > {d}", .{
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
        // the sends: name the one that moved (the EQ's diff rule)
        .mix_send => blk: {
            const sa = valSends(rec.before);
            const sb = valSends(rec.after);
            const names = [4][]const u8{ "DLY", "REV", "CHO", "DRV" };
            var moved: usize = 4;
            var n: usize = 0;
            for (sa, sb, 0..) |x, y, i| {
                if (x != y) {
                    moved = i;
                    n += 1;
                }
            }
            if (n == 1) break :blk std.fmt.bufPrint(buf, "{s} {s}  {d} > {d}", .{
                where, names[moved], sa[moved], sb[moved],
            }) catch where;
            break :blk std.fmt.bufPrint(buf, "{s}  {d}/{d}/{d}/{d} > {d}/{d}/{d}/{d}", .{
                where, sa[0], sa[1], sa[2], sa[3], sb[0], sb[1], sb[2], sb[3],
            }) catch where;
        },
        // an FX unit: its state, and whether the knobs moved with it
        .mix_fx => |u| blk: {
            const unit: fx.Unit = @enumFromInt(@min(u, 3));
            const ka = valFx(rec.before);
            const kb = valFx(rec.after);
            const on_a = ka.isOn(unit);
            const on_b = kb.isOn(unit);
            if (on_a != on_b) break :blk std.fmt.bufPrint(buf, "{s}  {s} > {s}", .{
                where,
                if (on_a) "ON" else "BYP",
                if (on_b) "ON" else "BYP",
            }) catch where;
            break :blk std.fmt.bufPrint(buf, "{s}  knob moved", .{where}) catch where;
        },
        .smp_field => std.fmt.bufPrint(buf, "{s}  {d} > {d}", .{
            where, wordOf(rec.before), wordOf(rec.after),
        }) catch where,
        // M40: the whole sample went and came back — the frame count
        // is the one number a history line can say (a reshape keeps it)
        .smp_data => blk: {
            const fa = smpBlobFrames(rec.before);
            const fb = smpBlobFrames(rec.after);
            if (fa != fb) break :blk std.fmt.bufPrint(buf, "{s}  {d} > {d} frames", .{
                where, fa, fb,
            }) catch where;
            break :blk std.fmt.bufPrint(buf, "{s}  {d} frames reshaped", .{ where, fa }) catch where;
        },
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
        // DUST (XIII.b): a scalar reads as its two numbers, a name and
        // the whole-value classes as what they are
        .du_field => std.fmt.bufPrint(buf, "{s}  {d} > {d}", .{
            where,
            @as(i32, @bitCast(wordOf(rec.before))),
            @as(i32, @bitCast(wordOf(rec.after))),
        }) catch where,
        .du_rate => std.fmt.bufPrint(buf, "{s}  {d:.1} > {d:.1} Hz", .{
            where,
            @as(f32, @bitCast(wordOf(rec.before))),
            @as(f32, @bitCast(wordOf(rec.after))),
        }) catch where,
        .du_name => std.fmt.bufPrint(buf, "{s}  \"{s}\" > \"{s}\"", .{
            where, valText(rec.before), valText(rec.after),
        }) catch where,
        .du_clock, .du_step, .du_table, .du_lfo, .du_env => std.fmt.bufPrint(buf, "{s}", .{where}) catch where,
        // ... but a ROUTE is small enough to read back as a sentence,
        // and "ROUTE 1  lfo_a -> pw_all" is the line that says what the
        // press actually did
        .du_route => describeRoute(scope, where, valText(rec.after), buf),
        .du_bind => describeBind(scope, where, valText(rec.after), buf),
        .du_fm => describeFm(scope, where, valText(rec.before), valText(rec.after), buf),
        // the record is the whole sequence twice over, so the line can
        // be the DIFF: the one entry that changed, appeared or went —
        // in the matrix's own glyphs, jump operands as row numbers
        .seq_all => describeSeqDiff(valText(rec.before), valText(rec.after), buf) orelse
            std.fmt.bufPrint(buf, "{s}", .{where}) catch where,
        .seq_row => |r| std.fmt.bufPrint(buf, "{s}  repeated on {d} track{s}", .{
            where, @popCount(r.trks), if (@popCount(r.trks) == 1) "" else @as([]const u8, "s"),
        }) catch where,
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
        // ... or the slot's first keystroke, which is what gave it cells
        .pat_len => if (valGeo(rec.before).rows == valGeo(rec.after).rows)
            "NEW PATTERN"
        else
            std.fmt.bufPrint(buf, "{s}  {X} > {X} rows", .{
                where, valGeo(rec.before).rows, valGeo(rec.after).rows,
            }) catch where,
        .swm_pat_len => std.fmt.bufPrint(buf, "{s}  {X} > {X} rows", .{
            where, valText(rec.before).len / 4, valText(rec.after).len / 4,
        }) catch where,
        .pat_dup => |from| std.fmt.bufPrint(buf, "{s} of PATTERN {X:0>2}", .{ where, from }) catch where,
        .sw_pat_dup => |from| std.fmt.bufPrint(buf, "{s} of PHRASE {X:0>2}", .{ where, from + 1 }) catch where,
        // ... and CLEARED says so: a length pair here would read as a
        // resize, which is the one thing this record is not
        .pat_clear => std.fmt.bufPrint(buf, "{s}  CLEARED ({X} rows)", .{
            where, valGeo(rec.before).rows,
        }) catch where,
        .sw_pat_clear => std.fmt.bufPrint(buf, "{s}  CLEARED ({X} rows)", .{
            where, valText(rec.before).len / 4,
        }) catch where,
        // XII: the VERB, because one snapshot record stands for a whole
        // gesture and "which one" is the only thing the geometry cannot
        // say for itself
        inline .pat_block, .sw_block => |pb| std.fmt.bufPrint(buf, "{s}  {s}{s}", .{
            where, if (pb.op.onBlock()) @as([]const u8, "BLOCK ") else "", pb.op.name(),
        }) catch where,
        // a chord edit reads as the table's two sizes — the popup line
        // names the CHORD via the scope column beside it
        .chords_all => std.fmt.bufPrint(buf, "{s}  {d} > {d} bytes", .{
            where, valText(rec.before).len, valText(rec.after).len,
        }) catch where,
        .tempo_all => std.fmt.bufPrint(buf, "{s}  {d} > {d} bytes", .{
            where, valText(rec.before).len, valText(rec.after).len,
        }) catch where,
        // the pair's line is a DIFF in its own dialect: single tempo
        // as one number, funktempo as the alternating two
        .tempo_pair => blk: {
            var b1: [12]u8 = undefined;
            var b2: [12]u8 = undefined;
            break :blk std.fmt.bufPrint(buf, "{s}  {s} > {s}", .{
                where,
                pairDiffText(valText(rec.before), &b1),
                pairDiffText(valText(rec.after), &b2),
            }) catch where;
        },
        // a clear's line names the slot and the sound that stood there
        .rack_del => blk: {
            const d = RackDel.unpack(valText(rec.before)) orelse
                break :blk std.fmt.bufPrint(buf, "{s}", .{where}) catch where;
            var sb: [4]u8 = undefined;
            break :blk std.fmt.bufPrint(buf, "{s} {s} \"{s}\"", .{
                where, d.slotText(&sb), d.name,
            }) catch where;
        },
        // ... and an overwrite's names BOTH sounds, because what makes
        // it worth a record is the one that was standing there
        .rack_set, .rack_paste, .rack_import, .rack_dup, .rack_new => blk: {
            const to = RackDel.unpack(valText(rec.after)) orelse
                break :blk std.fmt.bufPrint(buf, "{s}", .{where}) catch where;
            var sb: [4]u8 = undefined;
            const from = RackDel.unpack(valText(rec.before));
            const had: []const u8 = if (from) |f| f.name else "";
            break :blk (if (had.len > 0)
                std.fmt.bufPrint(buf, "{s} {s} \"{s}\"  (over \"{s}\")", .{
                    where, to.slotText(&sb), to.name, had,
                })
            else
                std.fmt.bufPrint(buf, "{s} {s} \"{s}\"", .{
                    where, to.slotText(&sb), to.name,
                })) catch where;
        },
        .synth_patch => blk: {
            const c: u8 = if (scope != null and scope.? == .synth and scope.?.synth.bank == .dusk) 'K' else 'D';
            break :blk std.fmt.bufPrint(buf, "MOVE  {c}{X:0>2} > {c}{X:0>2}", .{
                c, @as(u16, valByte(rec.before)) + 1, c, @as(u16, valByte(rec.after)) + 1,
            }) catch where;
        },
        // the same sentence in both lines: who went where
        .rack_move => |m| blk: {
            const was = RackDel.unpack(valText(rec.before)) orelse break :blk where;
            const now = RackDel.unpack(valText(rec.after)) orelse break :blk where;
            var fb: [4]u8 = undefined;
            var tb: [4]u8 = undefined;
            break :blk std.fmt.bufPrint(buf, "{s} {s} > {s} \"{s}\"", .{
                where,
                scopeName(slotScope(was.kind, m.from), &fb),
                scopeName(slotScope(was.kind, m.to), &tb),
                if (was.at == m.from) was.name else now.name,
            }) catch where;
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

/// DUPLICATE AS NEW on SWM SONG: the row it made and what plays there. A
/// copy's number is one its list did not have before.
fn describeSeqDup(rec: Record, buf: []u8) []const u8 {
    const lists = rec.addr == .seq_row;
    var was = SeqLists{ .bytes = valText(rec.before) };
    var now = SeqLists{ .bytes = valText(rec.after) };
    var w = std.Io.Writer.fixed(buf);
    var said: u128 = 0;
    while (true) {
        const b = if (lists) (was.next() orelse break).seq else was.bytes;
        const a = if (lists) (now.next() orelse break).seq else now.bytes;
        var had: u128 = 0;
        var it = swmod.SeqIter{ .seq = b };
        while (it.next()) |s| if (s.entry == .pattern) {
            had |= @as(u128, 1) << @intCast(s.entry.pattern & 0x7F);
        };
        it = .{ .seq = a };
        var at: usize = 0;
        while (it.next()) |s| : (at += 1) {
            if (s.entry != .pattern) continue;
            const bit = @as(u128, 1) << @intCast(s.entry.pattern & 0x7F);
            if (had & bit != 0) continue;
            if (said == 0) w.print("DUPLICATE  ROW {X:0>2} plays", .{at}) catch {};
            if (said & bit == 0) w.print(" {X:0>2}", .{s.entry.pattern}) catch {};
            said |= bit;
            break;
        }
        if (!lists) break;
    }
    return if (said == 0) "DUPLICATE" else w.buffered();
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
/// M40: a `.smp_data` blob is the `itf.Sample` struct verbatim — its
/// frame count is what the history line reads out of it.
fn smpBlobFrames(v: Value) u32 {
    const bytes = valText(v);
    if (bytes.len != @sizeOf(itf.Sample)) return 0;
    var s: itf.Sample = undefined;
    @memcpy(std.mem.asBytes(&s), bytes);
    return s.length;
}
/// A funktempo pair blob as its field text: left bit7 SET = a single
/// tempo, CLEAR = the alternating two (the tempoedit.pairText dialect,
/// kept local — undo imports no ui module).
fn pairDiffText(blob: []const u8, buf: []u8) []const u8 {
    if (blob.len < 2) return "?";
    return (if (blob[0] & 0x80 != 0)
        std.fmt.bufPrint(buf, "TEMPO {d}", .{blob[0] & 0x7F})
    else
        std.fmt.bufPrint(buf, "TEMPO {d}/{d}", .{ blob[0] & 0x7F, blob[1] & 0x7F })) catch "?";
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

fn valSends(v: Value) [4]u8 {
    return switch (v) {
        .sends => |s| s,
        else => @splat(0),
    };
}

fn valFx(v: Value) fx.Knobs {
    return switch (v) {
        .fx_unit => |k| k,
        else => .{},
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

// s166 THE OPEN TEXT FIELD's ESC: the typing folds into ONE record, the
// stamp proves it is new, one undo takes it back and dropRedo forgets it
// — the record under it is untouched, and the song is the saved one again.
test "a cancelled text edit: one undo, no redo, the older edit kept" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    s.push(P0, A0, cellV(0, 0), cellV(49, 0), 1); // an older edit
    s.markSaved();
    s.closeRun(); // the field opens
    const stamp = s.stampOf(P0);
    s.push(P0, A0, cellV(49, 0), cellV(49, 1), 2);
    s.push(P0, A0, cellV(49, 1), cellV(49, 2), 2);
    try t.expect(s.stampOf(P0) != stamp);
    try t.expectEqual(@as(usize, 2), s.depth(P0, .undo));
    _ = s.step(P0, .undo).?;
    s.dropRedo(P0);
    try t.expectEqual(@as(usize, 1), s.depth(P0, .undo));
    try t.expectEqual(@as(usize, 0), s.depth(P0, .redo));
    try t.expect(s.isClean());
    s.dropRedo(P0); // nothing to drop is a no-op
    try t.expectEqual(@as(usize, 1), s.depth(P0, .undo));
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

test "XXXIV.2d3: no line is thrown out for another, and one costs nothing until it has a step" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    for (0..300) |i| _ = s.depth(.{ .it_pattern = @intCast(i) }, .undo);
    try t.expectEqual(@as(usize, 0), s.stacks.items.len);
    for (0..300) |i| s.push(.{ .it_pattern = @intCast(i) }, A0, cellV(0, 0), cellV(49, 0), 1);
    for (0..300) |i| try t.expectEqual(@as(usize, 1), s.steps(.{ .it_pattern = @intCast(i) }, .undo));
}

test "groups undo together" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    s.push(P0, A0, cellV(0, 0), cellV(49, 0), 1);
    // two records forced into one group (what a block op will do)
    s.push(P0, .{ .cell = .{ .row = 1, .chan = 0 } }, cellV(0, 0), cellV(50, 0), 2);
    s.push(P0, .{ .cell = .{ .row = 2, .chan = 0 } }, cellV(0, 0), cellV(51, 0), 3);
    const st = s.find(P0).?;
    st.recs.items[2].group = st.recs.items[1].group;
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

// M40: a save's record is the whole Sample struct twice over — the
// blob survives the caller's stack frame, and the history line reads
// the frame counts back out of it.
test "smp_data: the struct blob rides the store, and the line reads frames" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    var before = itf.Sample{ .length = 23450 };
    var after = itf.Sample{ .length = 12340 };
    s.push(
        .{ .sample = 3 },
        .smp_data,
        .{ .blob = std.mem.asBytes(&before) },
        .{ .blob = std.mem.asBytes(&after) },
        1,
    );
    const v = s.view(.{ .sample = 3 });
    try t.expectEqual(@as(usize, 1), v.recs.len);
    var buf: [96]u8 = undefined;
    const line = describeIn(v.scope, v.recs[0], &buf);
    try t.expect(std.mem.indexOf(u8, line, "PCM EDIT") != null);
    try t.expect(std.mem.indexOf(u8, line, "23450 > 12340 frames") != null);
    // a same-length edit (reverse, a fade) still says something true
    after.length = 23450;
    s.push(
        .{ .sample = 3 },
        .smp_data,
        .{ .blob = std.mem.asBytes(&before) },
        .{ .blob = std.mem.asBytes(&after) },
        2,
    );
    const v2 = s.view(.{ .sample = 3 });
    const line2 = describeIn(v2.scope, v2.recs[1], &buf);
    try t.expect(std.mem.indexOf(u8, line2, "23450 frames reshaped") != null);
    // ... and the blob really is the struct verbatim, pointer and all
    var back: itf.Sample = undefined;
    @memcpy(std.mem.asBytes(&back), v2.recs[0].before.blob);
    try t.expectEqual(@as(u32, 23450), back.length);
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
    try t.expectEqual(@as(usize, 2), s.clearKind(.sample));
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
    // a fold moves the document but not the cursor — the save closed
    // the run, so a fresh record counts (the markSaved-closeRun rule)
    s.push(P0, A0, cellV(50, 0), cellV(50, 1), 3);
    s.push(P0, A0, cellV(50, 1), cellV(50, 2), 3); // folds
    try t.expectEqual(@as(usize, 2), s.depth(P0, .undo));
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
    // a group goes back to the save in one press
    s.beginGroup();
    s.push(P0, A0, cellV(60, 0), cellV(61, 0), 5);
    s.push(P0, .{ .cell = .{ .row = 9, .chan = 0 } }, cellV(0, 0), cellV(62, 0), 5);
    s.endGroup();
    try t.expect(!s.isClean());
    _ = s.step(P0, .undo); // one press, the whole group
    try t.expect(s.isClean());
}

test "save point: clearAll resets to clean (a new document)" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    s.push(P0, A0, cellV(0, 0), cellV(49, 0), 1);
    s.clearScope(P0); // unsaved for good ...
    try t.expect(!s.isClean());
    s.clearAll(); // ... but for a new document
    try t.expect(s.isClean());
}

// XXXIV.2c: one number over all histories let an undo in one hide an edit
// in another, and `^N` dropped the song without asking. The first three rows
// were driven on s183's build, the fourth always asked.
test "XXXIV.2c: an undo from before the save never hides an edit made after it" {
    const pairs = [_][2]Scope{
        .{ .{ .it_pattern = 0 }, .{ .it_pattern = 1 } },
        .{ .orders, .channels },
        .{ .{ .swm_seq = .{ .sub = 0, .trk = 0 } }, .{ .swm_seq = .{ .sub = 0, .trk = 1 } } },
    };
    for (pairs) |p| {
        var s = Store.init(t.allocator);
        defer s.deinit();
        s.push(p[0], A0, cellV(0, 0), cellV(49, 0), 1); // the older edit
        s.markSaved();
        s.push(p[1], A0, cellV(0, 0), cellV(61, 0), 2);
        try t.expect(!s.isClean()); // the fourth row: nothing undone, it asks
        _ = s.step(p[0], .undo).?;
        try t.expect(!s.isClean());
        // ... and both ways home, in either order, are the saved song again
        _ = s.step(p[1], .undo).?;
        try t.expect(!s.isClean());
        _ = s.step(p[0], .redo).?;
        try t.expect(s.isClean());
    }
}

const PB = Scope{ .it_pattern = 1 };

/// One plain edit, never folded into the one before it.
fn edit(s: *Store, scope: Scope, n: u8) void {
    s.closeRun();
    s.push(scope, A0, cellV(n, 0), cellV(n + 1, 0), 0);
}

test "XXXIV.2c: two histories go back to the save in either order" {
    for ([_][2]Scope{ .{ P0, PB }, .{ PB, P0 } }) |order| {
        var s = Store.init(t.allocator);
        defer s.deinit();
        edit(&s, P0, 1);
        s.markSaved();
        edit(&s, P0, 2);
        edit(&s, PB, 1); // this history is born after the save
        edit(&s, PB, 2);
        for (order) |scope| {
            try t.expect(!s.isClean());
            while (s.depth(scope, .undo) > @intFromBool(scope.it_pattern == 0))
                _ = s.step(scope, .undo).?;
        }
        try t.expect(s.isClean());
    }
}

test "XXXIV.2c: the save in the middle of a history, and what puts it out of reach" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    for (1..5) |i| edit(&s, P0, @intCast(i));
    _ = s.step(P0, .undo);
    _ = s.step(P0, .undo);
    s.markSaved(); // two done, two undone
    _ = s.step(P0, .redo);
    try t.expect(!s.isClean());
    _ = s.step(P0, .undo);
    try t.expect(s.isClean());

    // the undone ones go, here or above: the save stands
    s.dropRedoFrom(P0, 3);
    try t.expect(s.isClean());
    edit(&s, P0, 10); // a new edit ON the save drops the rest of them
    try t.expectEqual(@as(usize, 0), s.depth(P0, .redo));
    _ = s.step(P0, .undo);
    try t.expect(s.isClean());

    // the way back up to it dropped from below
    _ = s.step(P0, .undo);
    s.dropRedoFrom(P0, 2); // ... not yet: what goes stands above the save
    _ = s.step(P0, .redo);
    try t.expect(s.isClean());
    _ = s.step(P0, .undo);
    s.dropRedo(P0);
    try t.expect(!s.isClean());
    s.markSaved();

    // a new edit BELOW the save, and as many steps as before
    _ = s.step(P0, .undo);
    edit(&s, P0, 20);
    try t.expectEqual(@as(usize, 1), s.depth(P0, .undo)); // where the save stood
    try t.expect(!s.isClean());
    s.markSaved();
    try t.expect(s.isClean());
}

test "XXXIV.2c: the 257th record takes the save with it only if it stood at the very beginning" {
    for ([_]usize{ 0, 1 }) |at| {
        var s = Store.init(t.allocator);
        defer s.deinit();
        for (0..at) |_| edit(&s, P0, 1);
        s.markSaved();
        for (at..CAP_RECORDS) |_| edit(&s, P0, 1);
        while (s.depth(P0, .undo) > at) _ = s.step(P0, .undo);
        try t.expect(s.isClean()); // a full history still reaches it
        while (s.step(P0, .redo) != null) {}
        edit(&s, P0, 1);
        while (s.step(P0, .undo) != null) {}
        try t.expectEqual(at == 1, s.isClean());
    }
}

test "XXXIV.2c: a history cleared at the save changes nothing, away from it the song is unsaved" {
    for ([_]bool{ false, true }) |kind| for ([_]bool{ false, true }) |moved| {
        var s = Store.init(t.allocator);
        defer s.deinit();
        edit(&s, P0, 1);
        s.markSaved();
        if (moved) edit(&s, P0, 2);
        if (kind) _ = s.clearKind(.it_pattern) else s.clearScope(P0);
        try t.expectEqual(!moved, s.isClean());
        // the slot's next history begins where the old one stood
        edit(&s, P0, 5);
        try t.expect(!s.isClean());
        _ = s.step(P0, .undo);
        try t.expectEqual(!moved, s.isClean());
        // nothing is ever cleared into a saved song but by a save, or a new one
        s.clearScope(P0);
        try t.expectEqual(!moved, s.isClean());
        if (kind) s.markSaved() else s.clearAll();
        try t.expect(s.isClean());
    };
}

test "XXXIV.2c: a group is one step to the save and one back" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    edit(&s, P0, 1);
    s.markSaved();
    s.beginGroup();
    for (0..3) |r| s.push(PB, .{ .cell = .{ .row = @intCast(r), .chan = 0 } }, cellV(0, 0), cellV(9, 0), 0);
    s.endGroup();
    _ = s.step(P0, .undo);
    try t.expect(!s.isClean());
    _ = s.step(PB, .undo);
    try t.expect(!s.isClean());
    _ = s.step(P0, .redo);
    try t.expect(s.isClean());
}

test "XXXIV.2c: an edit whose record could not be kept is unsaved until the next save" {
    // the history itself, a new record's bytes, and those of a folded one
    for (0..4) |fail_at| {
        var fa = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = fail_at });
        var s = Store.init(fa.allocator());
        defer s.deinit();
        const b = [_]u8{ 1, 2, 3 };
        // the edit that fails is the last one: nothing after it may be what says so
        while (!fa.has_induced_failure) s.push(P0, .ins_whole, .{ .blob = &b }, .{ .blob = &b }, 7);
        try t.expectEqual(@as(usize, 0), s.view(P0).recs.len);
        try t.expect(!s.isClean());
        s.markSaved();
        try t.expect(s.isClean());
    }
}

/// THE DOCUMENT BESIDE THE STORE, for the random test: every edit writes a
/// number that was never there before, so two documents are equal only if
/// every history stands at the same place in both.
const Beside = struct {
    const CELLS = 4;
    const Doc = [72][CELLS]u32;
    s: Store,
    doc: Doc = @splat(@splat(0)),
    fresh: u32 = 0,

    fn scopeAt(at: usize) Scope {
        return .{ .it_pattern = @intCast(at) };
    }
    /// `n` cells as one step; the same cell twice in a row folds.
    fn write(self: *Beside, at: usize, first: usize, n: usize) void {
        if (n > 1) self.s.beginGroup();
        defer self.s.endGroup();
        for (first..first + n) |c| {
            const cell = &self.doc[at][c % CELLS];
            self.fresh += 1;
            self.s.push(scopeAt(at), .{ .smp_field = @intCast(c % CELLS) }, .{ .word = cell.* }, .{ .word = self.fresh }, c % CELLS);
            cell.* = self.fresh;
        }
    }
    fn walk(self: *Beside, at: usize, dir: Dir) bool {
        const recs = self.s.step(scopeAt(at), dir) orelse return false;
        for (0..recs.len) |k| {
            const r = recs[if (dir == .undo) recs.len - 1 - k else k];
            self.doc[at][r.addr.smp_field] = (if (dir == .undo) r.before else r.after).word;
        }
        return true;
    }
};

test "XXXIV.2c: edits, ^Z, ^Y, saves and lost histories at random - clean means saved" {
    var prng = std.Random.DefaultPrng.init(0x2C_1983);
    const rnd = prng.random();
    var clean: usize = 0; // it said yes ...
    var home: usize = 0; // ... after a walk that ended where the save stood
    var full: usize = 0;

    // few histories that are walked a lot, then many
    for ([_]usize{ 2, 5, 72 }) |n| for (0..4) |round| {
        var b = Beside{ .s = Store.init(t.allocator) };
        defer b.s.deinit();
        var saved = b.doc;
        var dropped = false; // since the save: a step or a history is gone

        for (0..2000) |_| {
            // round 0 is a hand that stays: one history fills up
            const at = if (round == 0) 0 else rnd.uintLessThan(usize, n);
            const v = b.s.view(Beside.scopeAt(at));
            var walked = false;
            const rarely = round > 0 or rnd.uintLessThan(usize, 12) == 0;
            switch (rnd.uintLessThan(usize, 24)) {
                0 => if (rarely) {
                    b.s.markSaved();
                    saved = b.doc;
                    dropped = false;
                },
                1 => if (round > 1) {
                    b.s.clearScope(Beside.scopeAt(at));
                    dropped = dropped or v.recs.len > 0;
                },
                2...5 => walked = b.walk(at, .undo),
                6...9 => walked = b.walk(at, .redo),
                // every history back to where it stood, last one first or not
                10 => if (rarely) for (0..n) |k| {
                    const a = if (round % 2 == 0) k else n - 1 - k;
                    const st = b.s.find(Beside.scopeAt(a)) orelse continue;
                    while (st.cursor > st.saved and b.walk(a, .undo)) walked = true;
                    while (st.cursor < st.saved and b.walk(a, .redo)) walked = true;
                },
                else => |what| {
                    const many: usize = if (what == 11) 3 else 1;
                    if (v.cursor + many > CAP_RECORDS) {
                        dropped = true;
                        full += 1;
                    }
                    dropped = dropped or v.cursor < v.recs.len;
                    b.write(at, rnd.uintLessThan(usize, Beside.CELLS), many);
                },
            }
            const same = std.meta.eql(b.doc, saved);
            if (b.s.isClean()) {
                try t.expect(same);
                clean += 1;
                home += @intFromBool(walked);
            } else try t.expect(!same or dropped);
        }
    };
    // it was where it hurts, not beside it
    try t.expect(clean > 1000);
    try t.expect(home > 300);
    try t.expect(full > 100);
}

// ------------------------------------------ one gesture over several things

/// A slot, two phrases: the gesture CLEAR+NOTES makes.
fn overThree(s: *Store, n: u8) void {
    s.closeRun();
    s.beginGesture(.rack);
    for ([_]Scope{ .{ .dust = 0 }, P0, PB }) |scope| s.push(scope, A0, cellV(n, 0), cellV(n + 1, 0), 0);
    s.endGroup();
}

test "XXXIV.2d3: a gesture over three things is one step from any of them, in order" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    overThree(&s, 1);
    for ([_]Scope{ .{ .dust = 0 }, P0, PB }) |scope| {
        try t.expectEqual(@as(usize, 1), s.steps(scope, .undo));
        var u = s.take(scope, .undo).?;
        try t.expect(u.what.whole and u.what.hold == null);
        try t.expectEqual(@as(usize, 3), u.what.things);
        // back the other way round: what went in last comes out first
        for ([_]Scope{ PB, P0, .{ .dust = 0 } }) |x| try t.expectEqual(x, u.next().?.scope);
        try t.expectEqual(@as(?Take.Item, null), u.next());
        try t.expect(s.isClean());
        try t.expectEqual(@as(?Take, null), s.take(scope, .undo));
        var r = s.take(scope, .redo).?;
        for ([_]Scope{ .{ .dust = 0 }, P0, PB }) |x| try t.expectEqual(x, r.next().?.scope);
        try t.expect(!s.isClean());
    }
}

test "XXXIV.2d3: something newer on one of them, and only the part here goes; the reason has its name" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    var buf: [64]u8 = undefined;
    overThree(&s, 1);
    edit(&s, P0, 9);
    const n = s.next(PB, .undo).?;
    try t.expect(!n.whole);
    try t.expectEqual(Hold{ .scope = P0, .why = .covered }, n.hold.?);
    try t.expectEqualStrings("00 was changed after it", holdText(n.hold.?, PB, .undo, &buf));
    try t.expectEqualStrings("PATTERN 00 was changed after it", holdText(n.hold.?, .{ .dust = 0 }, .undo, &buf));
    var u = s.take(PB, .undo).?;
    try t.expectEqual(PB, u.next().?.scope);
    try t.expectEqual(@as(?Take.Item, null), u.next()); // the part here, and nothing else
    try t.expectEqual(@as(usize, 1), s.depth(.{ .dust = 0 }, .undo));
    // on the slot: pattern 01 has gone back already, 00 is covered still
    const m = s.next(.{ .dust = 0 }, .undo).?.hold.?;
    try t.expectEqual(@as(usize, 1), m.others);
    // forward again from there: it stands in the other two, so only this part
    try t.expectEqual(Hold.Why.apart, s.next(PB, .redo).?.hold.?.why);
    _ = s.take(PB, .redo).?;
    // and with the newer edit undone the gesture is whole once more
    _ = s.take(P0, .undo).?;
    try t.expect(s.take(P0, .undo).?.what.whole);
    try t.expect(s.isClean());
    // forward, a new edit on one of them has dropped its part
    edit(&s, P0, 20);
    try t.expectEqual(Hold{ .scope = P0, .why = .changed }, s.next(PB, .redo).?.hold.?);
    try t.expect(!s.take(PB, .redo).?.what.whole);
}

test "XXXIV.2d3: older steps to redo first hold a gesture forwards" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    edit(&s, P0, 5);
    overThree(&s, 1);
    _ = s.take(PB, .undo).?;
    _ = s.take(P0, .undo).?;
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("00 has older steps to redo", holdText(s.next(PB, .redo).?.hold.?, PB, .redo, &buf));
}

test "XXXIV.2d3: a part that left a full line, or was never kept: never whole again" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    overThree(&s, 1);
    for (0..CAP_RECORDS - 1) |_| edit(&s, P0, 9);
    for (0..CAP_RECORDS - 1) |_| _ = s.step(P0, .undo).?;
    try t.expect(s.next(PB, .undo).?.whole); // 256 steps: it is still there
    for (0..CAP_RECORDS) |_| _ = s.step(P0, .redo);
    edit(&s, P0, 9);
    while (s.step(P0, .undo) != null) {}
    try t.expectEqual(Hold{ .scope = P0, .why = .gone }, s.next(PB, .undo).?.hold.?);
    try t.expect(!s.take(PB, .undo).?.what.whole);

    // an edit of the gesture that could not be recorded counts as a part of it
    s.beginGesture(.rack);
    s.push(P0, A0, cellV(1, 0), cellV(2, 0), 0);
    s.unrecorded(.{ .dust = 7 });
    s.endGroup();
    const n = s.next(P0, .undo).?;
    try t.expect(!n.whole and n.hold == null);
    try t.expect(!s.isClean());
}

test "XXXIV.2d3: a full line forgets a whole step, never half of one" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    s.beginGroup();
    for (0..3) |r| s.push(P0, .{ .cell = .{ .row = @intCast(r), .chan = 0 } }, cellV(0, 0), cellV(9, 0), 0);
    s.endGroup();
    for (0..CAP_RECORDS - 3) |_| edit(&s, P0, 1);
    try t.expectEqual(CAP_RECORDS - 2, s.steps(P0, .undo));
    edit(&s, P0, 1);
    try t.expectEqual(CAP_RECORDS - 2, s.depth(P0, .undo)); // all three went for one
    try t.expectEqual(CAP_RECORDS - 2, s.steps(P0, .undo));
}

test "XXXIV.2d3: the last gesture of a list, for a thing without steps" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    const D0 = Scope{ .dust = 0 };
    try t.expectEqual(@as(?Scope, null), s.lastOf(.rack, .undo));
    overThree(&s, 1);
    s.beginGesture(.rack);
    s.push(.swm_chords, .chords_all, .{ .blob = "a" }, .{ .blob = "b" }, 0);
    s.push(.{ .dust = 3 }, A0, cellV(0, 0), cellV(1, 0), 0);
    s.endGroup();
    edit(&s, .{ .dust = 9 }, 1); // the hand's own edits are no gesture of the list
    try t.expectEqual(@as(?Scope, null), s.lastOf(.patterns, .undo));
    // the newest, by the line of its slot and not of the chords it brought
    try t.expectEqual(Scope{ .dust = 3 }, s.lastOf(.rack, .undo).?);
    try t.expectEqual(@as(usize, 2), s.stepsOf(.rack, .undo));
    try t.expectEqual(@as(usize, 1), s.depth(D0, .undo)); // counting moved nothing
    _ = s.take(s.lastOf(.rack, .undo).?, .undo).?;
    try t.expectEqual(D0, s.lastOf(.rack, .undo).?);
    // something newer on one of its things: it is not offered
    edit(&s, PB, 7);
    try t.expectEqual(@as(?Scope, null), s.lastOf(.rack, .undo));
    try t.expectEqual(@as(usize, 0), s.stepsOf(.rack, .undo));
    _ = s.take(PB, .undo).?;
    _ = s.take(s.lastOf(.rack, .undo).?, .undo).?;
    // forwards the one that was made first comes first
    try t.expectEqual(D0, s.lastOf(.rack, .redo).?);
    try t.expectEqual(@as(usize, 2), s.stepsOf(.rack, .redo));
}

/// What the linked random test knows beside the store: every gesture as the
/// numbers it wrote, and per line the gestures in the order they were made.
const Linked = struct {
    const LINES = 6;
    const Doc = [LINES]u32;
    const Part = struct { was: u32, now: u32 };
    const Step = struct { parts: [LINES]?Part, whole: bool = true };
    s: Store,
    doc: Doc = @splat(0),
    fresh: u32 = 0,
    log: std.ArrayList(Step) = .{},
    line: [LINES]std.ArrayList(usize) = @splat(.{}),
    at: [LINES]usize = @splat(0),
    forgot: [LINES]bool = @splat(false), // its oldest step is gone

    fn deinit(self: *Linked) void {
        self.s.deinit();
        self.log.deinit(t.allocator);
        for (&self.line) |*l| l.deinit(t.allocator);
    }
    fn scopeAt(i: usize) Scope {
        return .{ .it_pattern = @intCast(i) };
    }
    /// A gesture over the lines set in `mask`.
    fn make(self: *Linked, mask: u8) !void {
        var step = Step{ .parts = @splat(null) };
        self.s.closeRun();
        self.s.beginGesture(.rack);
        for (0..LINES) |i| {
            if (mask >> @intCast(i) & 1 == 0) continue;
            self.fresh += 1;
            step.parts[i] = .{ .was = self.doc[i], .now = self.fresh };
            self.s.push(scopeAt(i), A0, .{ .word = self.doc[i] }, .{ .word = self.fresh }, 0);
            self.doc[i] = self.fresh;
            const l = &self.line[i];
            for (l.items[self.at[i]..]) |g| self.log.items[g].whole = false; // its undone part here is gone
            l.shrinkRetainingCapacity(self.at[i]);
            if (l.items.len == CAP_RECORDS) {
                self.log.items[l.orderedRemove(0)].whole = false;
                self.at[i] -= 1;
                self.forgot[i] = true;
            }
            try l.append(t.allocator, self.log.items.len);
            self.at[i] += 1;
        }
        self.s.endGroup();
        try self.log.append(t.allocator, step);
    }
    fn tipOf(self: *const Linked, i: usize, dir: Dir) ?usize {
        const l = self.line[i].items;
        if (dir == .undo) return if (self.at[i] > 0) l[self.at[i] - 1] else null;
        return if (self.at[i] < l.len) l[self.at[i]] else null;
    }
    /// Does the whole gesture stand next on every line it has?
    fn ready(self: *const Linked, g: usize, dir: Dir) bool {
        const st = &self.log.items[g];
        for (st.parts, 0..) |p, i| if (p != null and self.tipOf(i, dir) != g) return false;
        return st.whole;
    }
    fn walk(self: *Linked, i: usize, dir: Dir) !?bool {
        const g = self.tipOf(i, dir) orelse {
            try t.expectEqual(@as(?Take, null), self.s.take(scopeAt(i), dir));
            return null;
        };
        const whole = self.ready(g, dir);
        var u = self.s.take(scopeAt(i), dir).?;
        try t.expectEqual(whole, u.what.whole);
        try t.expectEqual(whole, u.what.hold == null);
        var n: usize = 0;
        while (u.next()) |x| : (n += 1) {
            const at = x.scope.it_pattern;
            const p = self.log.items[g].parts[at].?;
            // it fits what is there, and it is the step that was made
            try t.expectEqual(if (dir == .undo) p.now else p.was, self.doc[at]);
            try t.expectEqual((if (dir == .undo) x.rec.before else x.rec.after).word, if (dir == .undo) p.was else p.now);
            self.doc[at] = if (dir == .undo) p.was else p.now;
            if (dir == .undo) self.at[at] -= 1 else self.at[at] += 1;
        }
        try t.expectEqual(n, u.what.things);
        return whole;
    }
};

test "XXXIV.2d3: linked gestures, ^Z, ^Y and saves at random - a step always fits, clean is the saved song" {
    var prng = std.Random.DefaultPrng.init(0x2D3_1983);
    const rnd = prng.random();
    var total: usize = 0;
    var whole: usize = 0; // linked, and all of it went
    var part: usize = 0;
    var clean: usize = 0;
    var full: usize = 0;
    for (0..24) |round| {
        var b = Linked{ .s = Store.init(t.allocator) };
        defer b.deinit();
        var saved = b.doc;
        for (0..1500) |_| {
            total += 1;
            // every third round is a hand that stays, so that a line fills up
            const stays = round % 3 == 0;
            const i = if (stays and rnd.uintLessThan(u8, 5) > 0) 0 else rnd.uintLessThan(usize, Linked.LINES);
            const walks = !stays or rnd.uintLessThan(u8, 12) == 0;
            switch (rnd.uintLessThan(u8, 20)) {
                0 => if (rnd.uintLessThan(u8, 4) == 0) {
                    b.s.markSaved();
                    saved = b.doc;
                },
                1...6 => |k| if (walks) for (0..k) |_| if (try b.walk(i, .undo)) |w| {
                    if (w) whole += 1 else part += 1;
                },
                15...18 => |k| for (0..k - 13) |_| if (try b.walk(i, .redo)) |w| {
                    if (w) whole += 1 else part += 1;
                },
                19 => if (walks) for (&b.at, 0..) |*at, k| { // towards the save, line by line
                    const st = b.s.find(Linked.scopeAt(k)) orelse continue;
                    while (at.* > st.saved) _ = try b.walk(k, .undo);
                    while (at.* < st.saved) _ = (try b.walk(k, .redo)) orelse break;
                },
                else => {
                    full += @intFromBool(b.line[i].items.len == CAP_RECORDS and b.at[i] == CAP_RECORDS);
                    try b.make(@as(u8, 1) << @intCast(i) | if (rnd.boolean()) rnd.uintLessThan(u8, 1 << Linked.LINES) else 0);
                },
            }
            // every number is new, so equal numbers are the same place
            const same = std.meta.eql(b.doc, saved);
            try t.expectEqual(same, b.s.isClean());
            clean += @intFromBool(same);
        }
        // all of it back is where the lines begin
        for (0..Linked.LINES) |k| while (try b.walk(k, .undo) != null) {};
        for (b.doc, b.forgot) |v, f| if (!f) try t.expectEqual(@as(u32, 0), v);
    }
    // it was where it hurts
    try t.expect(total == 36000 and whole > 3000 and part > 3000 and clean > 1000 and full > 300);
}

// M27 KILLED THE RENUMBER PASSES, and with them their three tests
// (`renumberCells`, `renumberSwmRows`, `renameScope`). They existed to
// mirror a DELETE's slot-shifting onto the records and scope keys —
// II.3's rule 3, "a verb that RENUMBERS a namespace renumbers the undo
// records in it". Under THE SLOT LAW a clear blanks the slot in place
// and nothing shifts, so there is no renumbering to mirror. The
// invariant that replaces all three is one line: **a record's scope key
// and every ins byte in it mean the same thing for the life of the
// session.**

test "RackDel: pack/unpack round trip, views into the blob" {
    const d = RackDel{ .kind = .sample, .at = 4, .name = "kick", .obj = "OBJBYTES", .file = "kick.wav" };
    const bytes = try d.pack(t.allocator);
    defer t.allocator.free(bytes);
    const u = RackDel.unpack(bytes).?;
    try t.expectEqual(RackKind.sample, u.kind);
    try t.expectEqual(@as(u16, 4), u.at);
    try t.expectEqualStrings("kick", u.name);
    try t.expectEqualStrings("OBJBYTES", u.obj);
    try t.expectEqualStrings("kick.wav", u.file);
    try t.expectEqual(@as(?RackDel, null), RackDel.unpack(bytes[0 .. bytes.len - 1]));
    var buf: [96]u8 = undefined;
    const rec = Record{ .addr = .rack_del, .before = .{ .blob = bytes }, .after = .none };
    try t.expectEqualStrings("DELETE P05 \"kick\"", describe(rec, &buf));
}

test "XII.4: an SW block op is one gesture, naming each phrase and the verb" {
    var s = Store.init(t.allocator);
    defer s.deinit();
    const rows = [_]u8{0} ** (16 * 4);
    // one gesture, two phrases — the shape a block over two SWM tracks makes
    s.beginGesture(.block);
    for ([_]u16{ 4, 9 }) |p|
        s.push(.{ .swm_pattern = p }, .{ .sw_block = .{ .pat = p, .op = .transpose } }, .{ .blob = &rows }, .{ .blob = &rows }, 1);
    s.endGroup();
    var u = s.take(.{ .swm_pattern = 9 }, .redo) orelse s.take(.{ .swm_pattern = 9 }, .undo).?;
    try t.expectEqual(@as(usize, 2), u.what.things);
    try t.expectEqualStrings("TRANSPOSED", verbOf(u.own()).?);
    var buf: [80]u8 = undefined;
    // 1-BASED, the phrase convention — and the VERB, because a snapshot
    // record stands for a whole gesture
    try t.expectEqualStrings("PHRASE 0A  BLOCK TRANSPOSED", describe(u.next().?.rec.*, &buf));
    try t.expectEqualStrings("PHRASE 05  BLOCK TRANSPOSED", describe(u.next().?.rec.*, &buf));
}

test "XXXIV.4: every part of a MOVE says so, and both slots say who went where" {
    const gpa = t.allocator;
    var blobs: [4][]u8 = undefined;
    for (&blobs, [_]RackDel{
        .{ .kind = .swm_inst, .at = 2, .name = "pad" },
        .{ .kind = .swm_inst, .at = 2, .name = "kick" },
        .{ .kind = .swm_inst, .at = 4, .name = "kick" },
        .{ .kind = .swm_inst, .at = 4, .name = "pad" },
    }) |*b, d| b.* = try d.pack(gpa);
    defer for (blobs) |b| gpa.free(b);
    const what = Addr{ .rack_move = .{ .from = 2, .to = 4 } };
    const dusk = Scope{ .synth = .{ .bank = .dusk, .slot = 2 } };
    const rows = [_]u8{0} ** 8;
    for ([_]struct { ?Scope, Addr, Value, Value, []const u8 }{
        .{ null, what, .{ .blob = blobs[0] }, .{ .blob = blobs[1] }, "MOVE W03 > W05 \"pad\"" },
        .{ null, what, .{ .blob = blobs[2] }, .{ .blob = blobs[3] }, "MOVE W03 > W05 \"pad\"" },
        .{ dusk, .synth_patch, .{ .byte = 0 }, .{ .byte = 31 }, "MOVE  K01 > K20" },
        .{ .{ .synth = .{ .bank = .dust, .slot = 0 } }, .synth_patch, .{ .byte = 0 }, .{ .byte = 8 }, "MOVE  D01 > D09" },
        .{ .{ .dusk = 0 }, .{ .du_field = 1 }, .{ .word = 1 }, .{ .word = 0x1F }, "MOVE  P01 > P1F" },
        .{ .{ .it_instrument = 0 }, .ii_map_all, .{ .blob = &rows }, .{ .blob = &rows }, "MOVE  SAMPLE MAP" },
        .{ .{ .swm_pattern = 4 }, .{ .sw_block = .{ .pat = 4, .op = .move } }, .{ .blob = &rows }, .{ .blob = &rows }, "PHRASE 05  MOVE" },
    }) |c| {
        const rec = Record{ .addr = c[1], .before = c[2], .after = c[3], .by = .move };
        var buf: [96]u8 = undefined;
        try t.expectEqualStrings(c[4], describeIn(c[0], rec, &buf));
        try t.expectEqualStrings("MOVE", verbOf(&rec).?);
    }
    var nb: [16]u8 = undefined;
    try t.expectEqualStrings("DUSK3", scopeName(dusk, &nb));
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

test "XXX.2b: an FM record reads back as the one thing that changed" {
    // the record is the whole section twice over (`du_fm`), so the line
    // is a DIFF in the face's own words — and an ALGO pick, which moves
    // the amounts and the mix with it, reads as the pick
    var a: dustm.FmPatch = .{ .on = true };
    var b = a;
    b.ops[1].ratio = 2.5;
    var buf: [128]u8 = undefined;
    const sc: Scope = .{ .dust = 0 };
    try t.expectEqualStrings("FM  OP2 RATIO 1.000 > 2.500", describeFm(sc, "FM", std.mem.asBytes(&a), std.mem.asBytes(&b), &buf));
    b = a;
    b.setAlgo(.bend);
    try t.expectEqualStrings("FM  ALGO SID LAST > BEND", describeFm(sc, "FM", std.mem.asBytes(&a), std.mem.asBytes(&b), &buf));
    b = a;
    b.retrig = .note;
    try t.expectEqualStrings("FM  RETRIG GATE > NOTE", describeFm(sc, "FM", std.mem.asBytes(&a), std.mem.asBytes(&b), &buf));
    b = a;
    b.amt[2] = 80; // SID LAST's op1>sid: a % of the note
    try t.expectEqualStrings("FM  LINK 3  100 > 80 %", describeFm(sc, "FM", std.mem.asBytes(&a), std.mem.asBytes(&b), &buf));
    b = a;
    b.out[4] = 0.5;
    try t.expectEqualStrings("FM  SID HEARD 1.00 > 0.50", describeFm(sc, "FM", std.mem.asBytes(&a), std.mem.asBytes(&b), &buf));
    // Phase 3's row reads back in its own words
    b = a;
    b.pw_src = .op2;
    try t.expectEqualStrings("FM  PW FROM none > op2", describeFm(sc, "FM", std.mem.asBytes(&a), std.mem.asBytes(&b), &buf));
    b = a;
    b.cut_amt = -400;
    try t.expectEqualStrings("FM  CUT 0 > -400", describeFm(sc, "FM", std.mem.asBytes(&a), std.mem.asBytes(&b), &buf));
    b = a;
    b.sync_src = .op4;
    try t.expectEqualStrings("FM  SYNC none > op4", describeFm(sc, "FM", std.mem.asBytes(&a), std.mem.asBytes(&b), &buf));
    // a blob of another size is not decoded: the line is the address
    try t.expectEqualStrings("FM", describeFm(sc, "FM", "xx", "yy", &buf));
    // ... and the class names itself
    try t.expectEqualStrings("FM", addrText(.du_fm, &buf));
}

test "XXXIV.5d: DUPLICATE AS NEW by its name, in both lines and in the history" {
    var buf: [96]u8 = undefined;
    var cells: [0]itf.Cell = .{};
    const geo = Value{ .pat_geo = .{ .rows = 64, .cells = &cells } };
    const pat = Record{ .addr = .{ .pat_dup = 0x0A }, .before = geo, .after = geo, .by = .dup };
    const Say = struct { []const u8, []const u8, []const u8 };
    try t.expectEqualStrings("DUPLICATE", verbOf(&pat).?);
    try t.expectEqualStrings("DUPLICATE of PATTERN 0A", describeIn(.{ .it_pattern = 0x20 }, pat, &buf));
    for ([_]Say{
        .{ &.{ 5, 0xFF }, &.{ 5, 0x20, 0xFF }, "DUPLICATE  ORDER 001 plays 20" },
        .{ &.{5}, &.{ 5, 0x20 }, "DUPLICATE  ORDER 001 plays 20" }, // at the very end
        .{ &.{ 5, 5, 5 }, &.{ 5, 5, 0x20, 5 }, "DUPLICATE  ORDER 002 plays 20" },
    }) |say| {
        const r = Record{ .addr = .orders_all, .before = .{ .blob = say[0] }, .after = .{ .blob = say[1] }, .by = .dup };
        try t.expectEqualStrings("DUPLICATE", verbOf(&r).?);
        try t.expectEqualStrings(say[2], describeIn(.orders, r, &buf));
    }
    // ... and on SWM SONG: one track's list, or all that a row wrote. Tracks
    // that share a phrase share its copy, and a seq-FX is no copy
    const sw = Record{ .addr = .{ .sw_pat_dup = 0x11 }, .before = .{ .word = 64 }, .after = .{ .blob = &.{ 1, 2, 3, 4 } }, .by = .dup };
    try t.expectEqualStrings("DUPLICATE", verbOf(&sw).?);
    try t.expectEqualStrings("DUPLICATE of PHRASE 12", describeIn(.{ .swm_pattern = 0x2C }, sw, &buf));
    const one = Record{ .addr = .seq_all, .before = .{ .blob = &.{ 2, 0x12, 0x22, 0xFF, 2 } }, .after = .{ .blob = &.{ 2, 0x12, 0x2D, 0x22, 0xFF, 3 } }, .by = .dup };
    try t.expectEqualStrings("DUPLICATE  ROW 02 plays 2D", describeIn(.{ .swm_seq = .{ .sub = 0, .trk = 1 } }, one, &buf));
    var sides: [2][SeqLists.MAX]u8 = undefined;
    var n: [2]usize = .{ 0, 0 };
    for ([_][2][]const u8{
        .{ &.{ 0x11, 0xFE }, &.{ 0x11, 0x2D, 0xFE } },
        .{ &.{ 0x92, 0x11, 0xFE }, &.{ 0x92, 0x92, 0x11, 0xFE } },
        .{ &.{ 0x11, 0xFE }, &.{ 0x11, 0x2D, 0xFE } },
        .{ &.{ 0x23, 0xFE }, &.{ 0x23, 0x2E, 0xFE } },
    }, 0..) |l, trk| for (l, 0..) |x, i| SeqLists.pack(&sides[i], &n[i], trk, x);
    const all = Record{ .addr = .{ .seq_row = .{ .row = 0, .trks = 0b1111 } }, .before = .{ .blob = sides[0][0..n[0]] }, .after = .{ .blob = sides[1][0..n[1]] }, .by = .dup };
    try t.expectEqualStrings("DUPLICATE  ROW 01 plays 2D 2E", describeIn(.{ .swm_rows = 0 }, all, &buf));
    var again = all;
    again.by = .hand;
    try t.expectEqualStrings("ROW 00  repeated on 4 tracks", describeIn(.{ .swm_rows = 0 }, again, &buf));
    // no list hands it out: a pattern or a slot without steps does not take
    // back a copy made on the order list
    for ([_]List{ .rack, .patterns, .clear_all }) |l| try t.expect(!l.made(.dup));
}
