//! THE IMPORT (M24) — pulling a part out of somebody else's module, as
//! a pure movy-free reducer in the chordedit mold: the cursor lives
//! with the caller (`hud.State.import`), the decision comes back as a
//! VALUE (the instrument as it will land, plus the destination chord
//! table when one travels with it), and the unit tests judge the BYTES
//! the import stores.
//!
//! THREE SOURCE KINDS, ONE PICKER (V.3; the third s107). **The source
//! file picks the kind** — the repo's own "the output extension picks
//! the writer", read backwards. An `.swm/.sws/.swt/.swq` is a
//! SID-Wizard bank and the list is its instruments; an `.it` is an
//! Impulse song and the list is its `P##` samples; a `.zon` is a DUET
//! project and the list is its D##/K## SYNTH PATCHES — every project
//! ever saved doubles as a preset bank, and no new format is invented
//! for it. Same button, same list, same ESC; what differs is what a
//! row IS, and where it may land (see `refusal` — the gate FORKS).
//!
//! WHY THIS IS SMALL. A SID-Wizard instrument's only reference to
//! anything outside itself is byte $08, the default chord number:
//! every other field — ADSR, hard restart, vibrato, octave, arp speed,
//! all three tables and every jump target — is instrument-base-relative
//! and self-contained. That is what makes `.swi` a file at all, and it
//! is why "+CHORDS" is not one nicety among several but THE
//! completeness condition for an import out of a module.
//!
//! WHEN A CHORD ACTUALLY TRAVELS (m64's ruling, s45). Byte $08 is only
//! live when the instrument's WF-arp table CALLS it — an arp column of
//! `$7F`, "run CURCHORD" (internal_docs/RESEARCH-SIDWIZARD.md, credit Hermit).
//! Real modules set the byte on everything: in `clear-sky.swm` all 17
//! instruments read `chord 1` and only FOUR contain a `$7F` row. So the
//! trigger is the call, not the byte, or importing a kick drum would
//! drag a chord nobody plays into the destination table. The trap
//! inside the scan: a `[$FE xx yy]` jump row's second byte is a table
//! POSITION, not an arp — a jump to $7F would false-positive.
//!
//! THE WAVETABLE TRAVELS (m64's ruling, s107). A D## patch references
//! nothing — tables, LFOs, matrix and chord intervals all live inside
//! the struct ("stored now so the patch is self-contained", its own
//! words). A K## patch references exactly ONE thing: `sample`, the P##
//! slot its oscillator reads frames from ($00 = the built-in morph
//! table). Unlike the chord — shared furniture an instrument VISITS —
//! the wavetable is the patch's BODY, so there is no switch: it always
//! comes along. An identical sample already in the destination is
//! REUSED (content equality, the name excluded — a copy is a copy);
//! otherwise it needs a free P## slot, and WITHOUT ONE THE IMPORT
//! REFUSES — a K## landed on the wrong table is not the instrument
//! that was picked, and a patch silently downgraded to the built-in
//! table is not it either.
//!
//! WHERE IT LANDS. An identical chord already in our table is REUSED
//! (m64: dedupe) — the SID-Wizard way, where the table is shared song
//! furniture and two instruments naming one chord is normal. Otherwise
//! the lowest EMPTY number takes it, else the table grows by one. Two
//! ceilings refuse: 32 chord numbers, and the format's own 255-byte
//! packed length. A refusal never costs the instrument — it lands
//! anyway, with its chord byte left naming the source's number and a
//! receipt that says so (m64: "we notify but do not fail the import").

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const swinst = duet.sid.swinst;
const swmod = duet.sid.swmod;
const itf = duet.it.format;
const dustm = duet.sid.dust; // the D## bank's Patch (s107)
const duskm = duet.sid.dusk; // ... and the K## bank's
const screens = @import("screens.zig");
const chordedit = @import("chordedit.zig");

pub const Ins = swinst.SwInstrument;
pub const Smp = itf.Sample;

// -------------------------------------------------------- the source

/// The three source kinds. **The extension decides**, which is the
/// whole of "the source file picks the kind" — and it is decided BEFORE
/// the file is read, so a session that could not take this kind refuses
/// without loading anything (see `refusal`).
pub const Kind = enum {
    swm,
    it,
    zon,

    /// What the list is a list OF. The subtitle, the empty-file
    /// refusal and the receipts all say it in these words.
    pub fn noun(self: Kind) []const u8 {
        return switch (self) {
            .swm => "instruments",
            .it => "samples",
            .zon => "patches",
        };
    }
};

/// A `.zon` is a DUET project read for its D##/K## banks — tested
/// FIRST, because the fallthrough below calls everything else a
/// SID-Wizard container. An `.it` is an Impulse song read for its
/// samples; anything else the IMPORT dialog lists is one of the four
/// SW containers, read for its bank. (A file that is none of these
/// still gets here from the CLI — it fails in the loader, with the
/// loader's own reason.)
pub fn kindOf(path: []const u8) Kind {
    if (std.ascii.endsWithIgnoreCase(path, ".zon")) return .zon;
    return if (std.ascii.endsWithIgnoreCase(path, ".it")) .it else .swm;
}

/// What the picker is READING. Const on purpose: a source module is
/// read for parts and never edited — the only thing that leaves it is
/// a copy.
pub const Src = union(enum) {
    swm: *const swmod.SwModule,
    it: *const itf.Module,
    zon: *const ZonSrc,

    pub fn kind(self: Src) Kind {
        return switch (self) {
            .swm => .swm,
            .it => .it,
            .zon => .zon,
        };
    }

    /// How many rows the picker lists — THE SOURCE'S CONTENT, not its
    /// address space (VIII.3b). Both module loaders preallocate now, so
    /// `.len` would offer 36 W## / 255 P## rows out of a six-instrument
    /// tune; the derived count still SHOWS the empties BELOW the last
    /// filled slot (M25's rule — hiding one would renumber the list
    /// against the file) and simply stops where the file does. The
    /// `.zon` rows are already filtered (`patchRows` — a blank patch IS
    /// the default patch, which is not content).
    pub fn count(self: Src) usize {
        return switch (self) {
            .swm => |m| m.instrumentCount(),
            .it => |m| m.sampleCount(),
            .zon => |z| z.rows_len,
        };
    }
};

/// The picker's OWNING half — the session holds this and the popup's
/// ESC frees it. A second type rather than a mutable `Src`, so the
/// VIEW can stay const and the ownership stays legible.
pub const Owned = union(enum) {
    swm: *swmod.SwModule,
    it: *itf.Module,
    zon: *ZonSrc,

    pub fn view(self: Owned) Src {
        return switch (self) {
            .swm => |m| .{ .swm = m },
            .it => |m| .{ .it = m },
            .zon => |z| .{ .zon = z },
        };
    }

    pub fn deinit(self: Owned) void {
        switch (self) {
            .swm => |m| m.deinit(),
            .it => |m| m.deinit(),
            .zon => |z| z.deinit(),
        }
    }
};

/// Whether this kind can land in this session, and if not, WHY — in
/// one place, because the answer is the whole difference between the
/// kinds. **THE GATE FORKS**: a SID instrument needs somewhere SID
/// instruments live, so [IT] has no road for it; a sample needs an
/// `.it` to live in, so [SWM] has none; a synth patch needs a rack
/// SECTION to land in, and those exist only where a slot is ARMED
/// (m64's ruling, s107 — `screens.Arms`). The patch gate is therefore
/// two-part: the [DUET] shape (nothing else SAVES a bank, so anywhere
/// else the next ^S drops the patch) AND an instance of at least one
/// family. Per family, `famRefusal` asks the second half again for the
/// row under the cursor.
///
/// It takes the KIND, not a loaded module, so the picker can refuse
/// before it opens: a list you can take nothing from — and, in [SWM],
/// cannot even audition — is a tease, not a browser.
pub fn refusal(kind: Kind, mode: screens.FileMode, arms: screens.Arms) ?[]const u8 {
    return switch (kind) {
        .swm => if (mode == .it)
            "no SID instrument slots in [IT] - add a SID chip on the PROJECT page first"
        else
            null,
        .it => if (mode == .swm)
            "no P## sample slots in [SWM] - samples need an IT song (NEW IT makes one)"
        else
            null,
        .zon => switch (mode) {
            .it => "D##/K## patches need a [DUET] session - arm a DUST or DUSK slot on the PROJECT page",
            .swm => "D##/K## patches need a [DUET] session - an SWM song has no synth banks",
            .co => "D##/K## patches need a [DUET] session - co-play has no synth banks",
            .zon => if (arms.any())
                null
            else
                "no DUST or DUSK slot is armed - arm one on the PROJECT page, then import a patch into it",
        },
    };
}

/// The per-family half of the patch gate, for the row under the
/// cursor. The picker never LISTS a family with no instance (see
/// `patchRows`), so this is the defensive twin — the s41/s42 shape:
/// one rule, checked wherever it can be reached.
pub fn famRefusal(fam: Fam, arms: screens.Arms) ?[]const u8 {
    return switch (fam) {
        .dust => if (arms.dust)
            null
        else
            "no DUST slot is armed - arm one on the PROJECT page to hold a D## patch",
        .dusk => if (arms.dusk)
            null
        else
            "no DUSK slot is armed - arm one on the PROJECT page to hold a K## patch",
    };
}

/// A project whose patches are all for the synth that is off here: which one,
/// how many, and what to do. null = it has none for that one either. The file's
/// name comes last, a narrow window cuts the end.
pub fn offRefusal(z: *const ZonSrc, base: []const u8, buf: []u8) ?[]const u8 {
    var rows: @TypeOf(z.rows) = undefined;
    const n = patchRows(&z.dust, &z.dusk, .{ .dust = !z.arms.dust, .dusk = !z.arms.dusk }, &rows);
    if (n == 0) return null;
    const dust = rows[0].fam == .dust;
    return std.fmt.bufPrint(buf, "{s} is off - arm a slot on the PROJECT page for the {d} {s} patch{s} in {s}", .{
        @as([]const u8, if (dust) "DUST" else "DUSK"), n, @as([]const u8, if (dust) "D##" else "K##"),
        @as([]const u8, if (n == 1) "" else "es"),     base,
    }) catch famRefusal(rows[0].fam, z.arms);
}

/// The picker's cursor and its one switch. The caller owns it; the
/// source module is the session's (see main.zig's import_src).
pub const Picker = struct {
    sel: usize = 0,
    scroll: usize = 0,
    /// m64's ruling: OFF by default — an import is an instrument, and
    /// the chord that rides along is the deliberate half.
    with_chords: bool = false,
};

pub const Dir = enum { up, down, page_up, page_down, home, end };

/// List movement, fxpick's own shape (the scroll follows the cursor;
/// `vis` is what the popup can show).
pub fn move(p: *Picker, n: usize, vis: usize, d: Dir) void {
    if (n == 0) return;
    p.sel = switch (d) {
        .up => p.sel -| 1,
        .down => @min(p.sel + 1, n - 1),
        .page_up => p.sel -| vis,
        .page_down => @min(p.sel + vis, n - 1),
        .home => 0,
        .end => n - 1,
    };
    if (p.sel < p.scroll) p.scroll = p.sel;
    if (p.sel >= p.scroll + vis) p.scroll = p.sel + 1 - vis;
    if (p.scroll + vis > n) p.scroll = n -| vis;
}

// --------------------------------------------------------- the chord fact

/// Does this instrument's WF-arp table CALL a chord ($7F in the arp
/// column of a real row)? Jump rows ($FE) carry a table position in
/// that byte, not an arp; $FF ends the table.
pub fn callsChord(inst: *const Ins) bool {
    const limit = @min(inst.data[swinst.OFF_PW_PTR], @as(u8, swinst.MAX_SIZE));
    var i: usize = swinst.WF_TABLE;
    while (i + 2 < limit) : (i += 3) {
        const wf = inst.data[i];
        if (wf == 0xFF) return false; // table end
        if (wf == 0xFE) continue; // jump row: [FE, pos, -]
        if (inst.data[i + 1] == 0x7F) return true;
    }
    return false;
}

/// The chord number this instrument would RUN, or null when it never
/// calls one. Byte $08 of 0 is chord 1 where the instrument is going to
/// play from a pool (no tempo table behind the chords: SwChip.chordBase;
/// a .swm's own chord 0 starts at the tempo pointers' leftover, which no
/// import could carry), so it reads as 1 here —
/// import has to make that implicit reference explicit, since our
/// chord 1 is not their chord 1.
pub fn chordOf(inst: *const Ins) ?u8 {
    if (!callsChord(inst)) return null;
    const n = inst.data[swinst.OFF_DEF_CHORD];
    if (n == 0) return 1;
    if (n > chordedit.MAX_CHORD) return null; // out of the format's range
    return n;
}

/// One picker line: what the list shows about an instrument, and the
/// cue that makes the +CHORDS switch legible.
pub const Row = struct {
    num: u8, // 1-based, as the rack and the patterns name it
    name: []const u8,
    size: u8,
    /// The chord it runs, when it runs one.
    chord: ?u8 = null,
    /// How many semitone entries that chord holds in the SOURCE table
    /// (0 = empty or absent — nothing to bring).
    chord_len: usize = 0,
};

pub fn row(src: *const swmod.SwModule, idx: usize) Row {
    const inst = &src.instruments[idx];
    var r = Row{
        .num = @intCast(idx + 1),
        .name = inst.nameTrim(),
        .size = inst.size,
    };
    if (chordOf(inst)) |c| {
        r.chord = c;
        r.chord_len = chordedit.view(src.chords, c).entries.len;
    }
    return r;
}

// ------------------------------------------------------ the sample row

/// One `P##` line. A SAMPLE REFERENCES NOTHING (m64's reason for
/// taking this kind first): tuning, both loops, the auto-vibrato and
/// the two volumes all live inside the slot, so there is no "+CHORDS"
/// question to ask here — the row's job is not *what will it drag
/// along* but *what am I taking*: how big, how it is tuned, how wide,
/// and whether it loops.
pub const SmpRow = struct {
    num: u8, // 1-based, as the rack and the cells name it
    name: []const u8,
    frames: u32, // per channel, the sample's own length
    rate: u32, // C5 speed
    stereo: bool,
    /// A slot with a name and no PCM. Real songs are full of them —
    /// the sample list is where trackers have written their liner
    /// notes since 1994 — so they are SHOWN (skipping them would
    /// renumber the list against the file) and refused on ENTER.
    empty: bool,
    loop: bool,
    sus: bool,
    /// Auto-vibrato is armed (depth 0 is off — smpedit's own reading).
    vib: bool,
    /// What the PCM costs in this tracker's memory, KiB, both channels
    /// (we hold every sample as i16 whatever the file stored).
    kb: usize,

    /// Seconds at its own C5 speed — the one number that says "this is
    /// a kick" or "this is the whole loop" at a glance.
    pub fn seconds(self: SmpRow) f64 {
        if (self.rate == 0) return 0;
        return @as(f64, @floatFromInt(self.frames)) / @as(f64, @floatFromInt(self.rate));
    }
};

pub fn smpRow(src: *const itf.Module, idx: usize) SmpRow {
    const s = &src.samples[idx];
    return .{
        .num = @intCast(idx + 1),
        .name = s.name,
        .frames = s.length,
        .rate = s.c5speed,
        .stereo = s.channels == 2,
        .empty = s.data.len == 0,
        .loop = s.flags.loop,
        .sus = s.flags.sustain,
        .vib = s.vib_depth > 0,
        .kb = (s.data.len * @sizeOf(i16) + 1023) / 1024,
    };
}

// ---------------------------------------------- the patch rows (s107)

/// Which bank a row comes from. Two banks share one list, so a bare
/// number would not say which rack it lands in — the family letter is
/// part of the address, exactly as the ins page prints it.
pub const Fam = enum {
    dust,
    dusk,

    pub fn letter(self: Fam) u8 {
        return switch (self) {
            .dust => 'D',
            .dusk => 'K',
        };
    }
};

pub const PatchRef = struct {
    fam: Fam,
    /// 0-based bank index; rows print it 1-based hex, as the rack does.
    idx: u8,
};

/// What the picker READS out of a foreign `.zon`: both banks BY VALUE
/// (the source project's arena is freed the moment the copy is made —
/// s45's mortality rule), the sibling `.it` the project references
/// (the sample bank its K## wavetables resolve against; null when the
/// project names none, or naming one that would not load), and the
/// filtered row list.
pub const ZonSrc = struct {
    alloc: std.mem.Allocator,
    dust: [dustm.PATCHES]dustm.Patch,
    dusk: [duskm.PATCHES]duskm.Patch,
    it: ?*itf.Module,
    /// THE SESSION's armed families, taken when the picker opened —
    /// the list shows only what this session can actually receive
    /// (m64's ruling, s107). A dialog cannot change the rig, so this
    /// cannot go stale while the picker stands.
    arms: screens.Arms = .{},
    rows: [dustm.PATCHES + duskm.PATCHES]PatchRef = undefined,
    rows_len: usize = 0,

    pub fn reindex(self: *ZonSrc) void {
        self.rows_len = patchRows(&self.dust, &self.dusk, self.arms, &self.rows);
    }

    pub fn deinit(self: *ZonSrc) void {
        if (self.it) |m| m.deinit();
        const a = self.alloc;
        a.destroy(self);
    }
};

/// The row list: D bank first, then K — the ins page's own section
/// order.
///
/// TWO FILTERS, both m64's (s107). **A family with no INSTANCE is not
/// listed at all**: the rack section exists only where a slot is
/// armed, so a patch of that family has nowhere to land, nothing to
/// open and nothing to play it — and s46's own rule is that what a
/// session cannot take, it declines by NOT OFFERING IT. Arm DUSK
/// alone and the list is K## rows only. **And only NON-BLANK patches
/// are listed**: blank = the default patch field for field, NAME
/// INCLUDED (`isBlank`), so a renamed-but-untouched default still
/// shows — it is somebody's patch now. That second one is a
/// deliberate step off M25's "show the empties" rule: every row
/// carries its true bank number, so hiding a blank renumbers nothing
/// against the file — and a list where 30 of 32 rows say AFTERGLOW
/// says nothing. A patch whose `engine` byte this build does not know
/// is skipped too: it could only come from a newer DUET, and
/// `project.load`'s version gate refuses such files whole before one
/// can reach here — this is the belt to that suspender.
pub fn patchRows(
    dust: []const dustm.Patch,
    dusk: []const duskm.Patch,
    arms: screens.Arms,
    out: []PatchRef,
) usize {
    var n: usize = 0;
    if (arms.dust) for (dust, 0..) |*p, i| {
        if (p.isBlank() or !dustm.enginePlays(p.engine)) continue;
        if (n >= out.len) break;
        out[n] = .{ .fam = .dust, .idx = @intCast(i) };
        n += 1;
    };
    if (arms.dusk) for (dusk, 0..) |*p, i| {
        if (p.isBlank() or p.engine != duskm.ENGINE_DUSK_V1) continue;
        if (n >= out.len) break;
        out[n] = .{ .fam = .dusk, .idx = @intCast(i) };
        n += 1;
    };
    return n;
}

/// One picker line. The K## half answers the import's one question —
/// *what will it drag along* — before ENTER asks it for real
/// (`patchAction`): the wavetable's name and cost when the source can
/// supply it, and MISSING when it cannot.
pub const PatchRow = struct {
    fam: Fam,
    num: u8, // 1-based, as the rack prints it
    name: []const u8,
    /// K## only: the patch's own `sample` byte ($00 = built-in table).
    sample: u8 = 0,
    smp_name: []const u8 = "",
    smp_kb: usize = 0,
    /// The source can hand the wavetable over (meaningless at $00).
    smp_ok: bool = true,
};

pub fn patchRow(zs: *const ZonSrc, i: usize) PatchRow {
    const ref = zs.rows[i];
    switch (ref.fam) {
        .dust => {
            const p = &zs.dust[ref.idx];
            return .{ .fam = .dust, .num = ref.idx + 1, .name = p.nameTrim() };
        },
        .dusk => {
            const p = &zs.dusk[ref.idx];
            var r = PatchRow{
                .fam = .dusk,
                .num = ref.idx + 1,
                .name = p.nameTrim(),
                .sample = p.sample,
            };
            if (p.sample != 0) {
                r.smp_ok = false;
                if (zs.it) |m| {
                    const si: usize = p.sample - 1;
                    if (si < m.samples.len and m.samples[si].data.len > 0) {
                        const s = &m.samples[si];
                        r.smp_ok = true;
                        r.smp_name = s.name;
                        r.smp_kb = (s.data.len * @sizeOf(i16) + 1023) / 1024;
                    }
                }
            }
            return r;
        },
    }
}

/// Two samples hold the SAME CONTENT: every field that plays — PCM,
/// tuning, both loops, the auto-vibrato, the three volumes and the
/// pan — with the NAME (and filename) excluded: a copy is a copy
/// whatever somebody typed over it. Storage facts (8/16-bit on disk,
/// compression) are excluded too — the loader normalized both sides
/// to i16 before either could get here.
pub fn sampleEqlContent(a: *const Smp, b: *const Smp) bool {
    return a.length == b.length and
        a.channels == b.channels and
        a.c5speed == b.c5speed and
        a.global_vol == b.global_vol and
        a.vol == b.vol and
        a.default_pan == b.default_pan and
        a.flags.loop == b.flags.loop and
        a.flags.sustain == b.flags.sustain and
        a.flags.pingpong == b.flags.pingpong and
        a.flags.pingpong_sus == b.flags.pingpong_sus and
        a.loop_begin == b.loop_begin and a.loop_end == b.loop_end and
        a.sus_begin == b.sus_begin and a.sus_end == b.sus_end and
        a.vib_speed == b.vib_speed and a.vib_depth == b.vib_depth and
        a.vib_rate == b.vib_rate and a.vib_type == b.vib_type and
        std.mem.eql(i16, a.data, b.data);
}

/// What ENTER on a patch row must do about the wavetable, decided
/// before anything moves (the `plan` shape, one kind over).
pub const PatchAction = union(enum) {
    /// Self-contained: a D##, or a K## on the built-in table.
    none,
    /// An identical sample is already in the destination — the patch's
    /// byte is rewritten to this 1-based P## and nothing is copied.
    reuse: u8,
    /// The wavetable must land in a free P## slot. The caller asks
    /// `firstBlankSample` and refuses without one (m64's rule, s107:
    /// a free sample slot is the PRECONDITION, not a nicety).
    bring,
    /// The source cannot supply it (no sibling `.it`, or the slot the
    /// patch names is empty/absent there) — the import refuses.
    missing,
};

pub fn patchAction(zs: *const ZonSrc, i: usize, ours: []const Smp) PatchAction {
    const ref = zs.rows[i];
    if (ref.fam == .dust) return .none;
    const p = &zs.dusk[ref.idx];
    if (p.sample == 0) return .none;
    const m = zs.it orelse return .missing;
    const si: usize = p.sample - 1;
    if (si >= m.samples.len or m.samples[si].data.len == 0) return .missing;
    const from = &m.samples[si];
    for (ours, 0..) |*s, oi| {
        if (sampleEqlContent(s, from)) return .{ .reuse = @intCast(oi + 1) };
    }
    return .bring;
}

// ------------------------------------------------------------- the plan

pub const Full = enum {
    /// 32 chord numbers, all taken.
    numbers,
    /// The packed table's own 255-byte length byte.
    bytes,

    pub fn why(self: Full) []const u8 {
        return switch (self) {
            .numbers => "32 chords, all taken",
            .bytes => "the chord table's 255 bytes are full",
        };
    }
};

/// What an import WILL do, decided before anything moves.
pub const Plan = struct {
    /// The instrument as it will land — byte $08 rewritten when the
    /// chord found a home here.
    inst: Ins,
    /// The number it names in the SOURCE module (null = no chord call).
    chord_src: ?u8 = null,
    /// ... and the number it will name HERE.
    chord_dst: ?u8 = null,
    /// The destination table as it becomes; null = it does not change
    /// (no chord travelled, or an identical one was already there).
    chords: ?[]const u8 = null,
    /// The chord was already here under `chord_dst` — nothing copied.
    reused: bool = false,
    /// The chord could not travel; the instrument still lands.
    full: ?Full = null,
};

/// WHERE A SID INSTRUMENT LANDS (m64, s181): on its SOURCE number when
/// that slot is empty here, so a pattern pasted from the same tune names
/// the right one, else in the first empty slot. `num` is 0-based; null =
/// no empty slot at all. A number past this bank (a `.sws` has fewer
/// slots) is simply not free.
pub fn slotFor(bank: []const Ins, num: usize) ?usize {
    if (num < bank.len and bank[num].isBlank()) return num;
    return firstBlank(bank);
}

/// ... and where everything else lands: a copy, a loaded file.
pub fn firstBlank(bank: []const Ins) ?usize {
    for (bank, 0..) |*ins, i| {
        if (ins.isBlank()) return i;
    }
    return null;
}

/// IMPORT ALL's landing (m64, s181b): first every instrument whose own
/// slot is empty, then the rest into the free ones in order, so one
/// number that is taken does not shift all the others. `out[i]` is where
/// source slot `i` lands (null = it is blank, or there was no room).
pub const AllPlan = struct { landed: usize = 0, moved: usize = 0, left: usize = 0 };

pub fn planAll(bank: []const Ins, src: []const Ins, out: []?usize) AllPlan {
    var r: AllPlan = .{};
    var taken: [256]bool = @splat(true);
    const nb = @min(bank.len, taken.len);
    for (bank[0..nb], taken[0..nb]) |*b, *k| k.* = !b.isBlank();
    @memset(out, null);
    const n = @min(src.len, out.len);
    for (src[0..n], 0..) |*s, i| {
        if (s.isBlank() or i >= nb or taken[i]) continue;
        taken[i] = true;
        out[i] = i;
        r.landed += 1;
    }
    var next: usize = 0;
    for (src[0..n], 0..) |*s, i| {
        if (s.isBlank() or out[i] != null) continue;
        while (next < nb and taken[next]) next += 1;
        if (next >= nb) {
            r.left += 1;
            continue;
        }
        taken[next] = true;
        out[i] = next;
        r.landed += 1;
        r.moved += 1;
    }
    return r;
}

/// The one decision. `out` receives the rebuilt destination table when
/// the plan grows it (chordedit's caller-buffer idiom — no allocator in
/// a reducer).
pub fn plan(
    src_inst: *const Ins,
    src_chords: []const u8,
    dst_chords: []const u8,
    with_chords: bool,
    out: *[swmod.CHORDS_CAP]u8,
) Plan {
    var p = Plan{ .inst = src_inst.* };
    if (!with_chords) return p;

    const num = chordOf(src_inst) orelse return p;
    const v = chordedit.view(src_chords, num);
    // m64's rule: an EMPTY chord is not worth a slot. A $7F row over an
    // empty chord steps straight back to the arp table either way.
    if (!v.exists or v.entries.len == 0) return p;
    p.chord_src = num;

    // 1. dedupe — an identical chord already here is the same chord
    if (findChord(dst_chords, v.entries, v.term)) |k| {
        p.chord_dst = k;
        p.reused = true;
        p.inst.data[swinst.OFF_DEF_CHORD] = k;
        return p;
    }

    // 2. the lowest EMPTY number, else one past the end
    const have = chordedit.count(dst_chords);
    var dst: usize = have + 1;
    var k: usize = 1;
    while (k <= have) : (k += 1) {
        if (chordedit.view(dst_chords, @intCast(k)).entries.len == 0) {
            dst = k;
            break;
        }
    }
    if (dst > chordedit.MAX_CHORD) {
        p.full = .numbers;
        return p;
    }
    const rebuilt = chordedit.rebuild(dst_chords, @intCast(dst), v.entries, v.term, out) orelse {
        p.full = .bytes;
        return p;
    };
    p.chord_dst = @intCast(dst);
    p.chords = rebuilt;
    p.inst.data[swinst.OFF_DEF_CHORD] = @intCast(dst);
    return p;
}

/// The number of a chord already holding exactly these entries and this
/// terminator, or null. Empty chords never match — they are slots, not
/// content.
fn findChord(chords: []const u8, entries: []const u8, term: u8) ?u8 {
    if (entries.len == 0) return null;
    const n = chordedit.count(chords);
    var k: usize = 1;
    while (k <= n and k <= chordedit.MAX_CHORD) : (k += 1) {
        const v = chordedit.view(chords, @intCast(k));
        if (v.entries.len == entries.len and v.term == term and
            std.mem.eql(u8, v.entries, entries)) return @intCast(k);
    }
    return null;
}

// ------------------------------------------------------------------ tests

const t = std.testing;

/// An instrument with one WF-arp row, PW table right after it.
fn mkIns(arp_rows: []const [3]u8, chord: u8) Ins {
    var inst = Ins{ .data = @splat(0xFF), .size = 0, .name = @splat(' ') };
    @memset(inst.data[0..swinst.WF_TABLE], 0);
    inst.data[swinst.OFF_DEF_CHORD] = chord;
    var i: usize = swinst.WF_TABLE;
    for (arp_rows) |r| {
        @memcpy(inst.data[i..][0..3], &r);
        i += 3;
    }
    inst.data[i] = 0xFF;
    inst.data[swinst.OFF_PW_PTR] = @intCast(i + 1);
    inst.size = @intCast(i + 1);
    return inst;
}

test "an import keeps its source number when that slot is empty (m64, s181)" {
    var bank = [_]Ins{swinst.blankInstrument()} ** 5;
    // the empty bank: every number is its own
    for (0..bank.len) |i| try t.expectEqual(@as(?usize, i), slotFor(&bank, i));
    // 03 taken: a second 03 goes to the first empty slot, the others stay
    bank[2] = swinst.defaultInstrument();
    try t.expectEqual(@as(?usize, 0), slotFor(&bank, 2));
    try t.expectEqual(@as(?usize, 3), slotFor(&bank, 3));
    // a number this bank does not have
    try t.expectEqual(@as(?usize, 0), slotFor(&bank, 30));
    // ... and a full one
    for (&bank) |*b| b.* = swinst.defaultInstrument();
    try t.expectEqual(@as(?usize, null), slotFor(&bank, 2));
    try t.expectEqual(@as(?usize, null), slotFor(&.{}, 0));
}

test "IMPORT ALL: own numbers first, the rest into the free slots, then it stops" {
    const b = swinst.blankInstrument();
    const x = swinst.defaultInstrument();
    var out: [6]?usize = undefined;
    // an empty bank: the source as it is, its gap included
    try t.expectEqual(AllPlan{ .landed = 3 }, planAll(&.{ b, b, b, b, b }, &.{ x, b, x, x }, out[0..4]));
    try t.expectEqualSlices(?usize, &.{ 0, null, 2, 3 }, out[0..4]);
    // m64's example: W01 taken, 01-05 come in - only 01 moves, to W06
    try t.expectEqual(AllPlan{ .landed = 5, .moved = 1 }, planAll(&.{ x, b, b, b, b, b }, &.{ x, x, x, x, x }, out[0..5]));
    try t.expectEqualSlices(?usize, &.{ 5, 1, 2, 3, 4 }, out[0..5]);
    // no room: it stops, and says how many stayed behind
    try t.expectEqual(AllPlan{ .landed = 2, .moved = 1, .left = 2 }, planAll(&.{ x, b, b }, &.{ x, x, b, x, x }, out[0..5]));
    try t.expectEqualSlices(?usize, &.{ 2, 1, null, null, null }, out[0..5]);
    // a source longer than this bank (a .swm into a .sws): past its end is
    // simply not free, and the last ones take what is left
    try t.expectEqual(AllPlan{ .landed = 2, .moved = 1, .left = 1 }, planAll(&.{ b, b }, &.{ b, x, x, x }, out[0..4]));
    try t.expectEqualSlices(?usize, &.{ null, 1, 0, null }, out[0..4]);
}

test "the chord call is a $7F ARP, not the byte" {
    // the shape real modules are full of: a chord byte nothing runs
    const plain = mkIns(&.{ .{ 0x81, 0xDF, 0x00 }, .{ 0x41, 0xA0, 0x00 } }, 1);
    try t.expect(!callsChord(&plain));
    try t.expectEqual(@as(?u8, null), chordOf(&plain));

    const arps = mkIns(&.{ .{ 0x81, 0xC8, 0x00 }, .{ 0x51, 0x7F, 0x00 } }, 5);
    try t.expect(callsChord(&arps));
    try t.expectEqual(@as(?u8, 5), chordOf(&arps));

    // a JUMP row's second byte is a table position, not an arp
    const jump = mkIns(&.{ .{ 0x81, 0xC8, 0x00 }, .{ 0xFE, 0x7F, 0x00 } }, 3);
    try t.expect(!callsChord(&jump));

    // $FF ends the table: a $7F past it is not reachable
    var ended = mkIns(&.{ .{ 0x81, 0xC8, 0x00 }, .{ 0x51, 0x7F, 0x00 } }, 2);
    ended.data[swinst.WF_TABLE + 3] = 0xFF;
    try t.expect(!callsChord(&ended));

    // byte $08 of 0 is chord 1 in the player, so it reads as 1 here
    const zero = mkIns(&.{.{ 0x51, 0x7F, 0x00 }}, 0);
    try t.expectEqual(@as(?u8, 1), chordOf(&zero));
}

test "no chord travels without the switch, the call, or content" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    const src = [_]u8{ 0x00, 0x04, 0x07, 0x7F }; // chord 1
    const arps = mkIns(&.{.{ 0x51, 0x7F, 0x00 }}, 1);

    // the switch is off: the byte is left exactly as authored
    var p = plan(&arps, &src, &.{}, false, &out);
    try t.expectEqual(@as(?u8, null), p.chord_dst);
    try t.expectEqual(@as(?[]const u8, null), p.chords);
    try t.expectEqual(@as(u8, 1), p.inst.data[swinst.OFF_DEF_CHORD]);

    // the instrument never calls one
    const plain = mkIns(&.{.{ 0x41, 0xA0, 0x00 }}, 1);
    p = plan(&plain, &src, &.{}, true, &out);
    try t.expectEqual(@as(?u8, null), p.chord_src);
    try t.expectEqual(@as(?[]const u8, null), p.chords);

    // the chord it calls is EMPTY at the source
    const empty = [_]u8{ 0x7E, 0x00, 0x04, 0x7F }; // chord 1 empty, 2 has notes
    p = plan(&arps, &empty, &.{}, true, &out);
    try t.expectEqual(@as(?u8, null), p.chord_src);
    try t.expectEqual(@as(?[]const u8, null), p.chords);
}

test "an identical chord is REUSED, not copied" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    const src = [_]u8{ 0x00, 0x04, 0x07, 0x7F }; // their chord 1
    const arps = mkIns(&.{.{ 0x51, 0x7F, 0x00 }}, 1);
    // ours: chord 1 something else, chord 2 the same notes AND terminator
    const dst = [_]u8{ 0x00, 0x03, 0x7E, 0x00, 0x04, 0x07, 0x7F };

    const p = plan(&arps, &src, &dst, true, &out);
    try t.expect(p.reused);
    try t.expectEqual(@as(?u8, 2), p.chord_dst);
    try t.expectEqual(@as(?[]const u8, null), p.chords); // the table stands
    try t.expectEqual(@as(u8, 2), p.inst.data[swinst.OFF_DEF_CHORD]);

    // the same notes under the OTHER terminator are a different chord
    const dst_loop = [_]u8{ 0x00, 0x04, 0x07, 0x7E };
    const p2 = plan(&arps, &src, &dst_loop, true, &out);
    try t.expect(!p2.reused);
    try t.expectEqual(@as(?u8, 2), p2.chord_dst);
}

test "an empty slot takes the chord before the table grows" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    const src = [_]u8{ 0x00, 0x04, 0x07, 0x7F };
    const arps = mkIns(&.{.{ 0x51, 0x7F, 0x00 }}, 1);

    // chord 1 is a bare RETURN — a slot, so it takes the import
    const holed = [_]u8{ 0x7E, 0x00, 0x03, 0x7E };
    const p = plan(&arps, &src, &holed, true, &out);
    try t.expectEqual(@as(?u8, 1), p.chord_dst);
    try t.expectEqualSlices(u8, &.{ 0x00, 0x04, 0x07, 0x7F, 0x00, 0x03, 0x7E }, p.chords.?);
    try t.expectEqual(@as(u8, 1), p.inst.data[swinst.OFF_DEF_CHORD]);

    // no hole: it appends as the next number
    const packed_two = [_]u8{ 0x00, 0x03, 0x7E, 0x00, 0x05, 0x7E };
    const p2 = plan(&arps, &src, &packed_two, true, &out);
    try t.expectEqual(@as(?u8, 3), p2.chord_dst);
    try t.expectEqualSlices(
        u8,
        &.{ 0x00, 0x03, 0x7E, 0x00, 0x05, 0x7E, 0x00, 0x04, 0x07, 0x7F },
        p2.chords.?,
    );
    try t.expectEqual(@as(u8, 3), p2.inst.data[swinst.OFF_DEF_CHORD]);

    // an empty destination: the chord becomes number 1
    const p3 = plan(&arps, &src, &.{}, true, &out);
    try t.expectEqual(@as(?u8, 1), p3.chord_dst);
    try t.expectEqualSlices(u8, &.{ 0x00, 0x04, 0x07, 0x7F }, p3.chords.?);
}

test "both ceilings refuse the chord and keep the instrument" {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    const src = [_]u8{ 0x00, 0x04, 0x07, 0x7F };
    const arps = mkIns(&.{.{ 0x51, 0x7F, 0x00 }}, 1);

    // 32 chords, none of them empty and none of them ours
    var full_nums: [64]u8 = undefined;
    for (0..32) |i| {
        full_nums[i * 2] = @intCast(i + 1); // a semitone, so the slot is taken
        full_nums[i * 2 + 1] = 0x7E;
    }
    const p = plan(&arps, &src, &full_nums, true, &out);
    try t.expectEqual(@as(?Full, .numbers), p.full);
    try t.expectEqual(@as(?u8, null), p.chord_dst);
    try t.expectEqual(@as(?[]const u8, null), p.chords);
    // THE INSTRUMENT STILL LANDS, its byte naming the source's number
    try t.expectEqual(@as(u8, 1), p.inst.data[swinst.OFF_DEF_CHORD]);
    try t.expectEqual(@as(?u8, 1), p.chord_src); // ... and the receipt can say so

    // the 255-byte rail: 31 chords filling 252 bytes, so the number is
    // still free (32) and only the LENGTH byte refuses
    var full_bytes: [252]u8 = undefined;
    for (0..30) |i| { // 30 x (7 entries + terminator) = 240
        for (0..7) |j| full_bytes[i * 8 + j] = @intCast(j + 1);
        full_bytes[i * 8 + 7] = 0x7E;
    }
    for (0..11) |j| full_bytes[240 + j] = @intCast(j + 1); // ... + one of 12
    full_bytes[251] = 0x7E;
    const p2 = plan(&arps, &src, &full_bytes, true, &out);
    try t.expectEqual(@as(?Full, .bytes), p2.full);
    try t.expectEqual(@as(u8, 1), p2.inst.data[swinst.OFF_DEF_CHORD]);
}

test "clear-sky's own bytes: ORGANGLI brings chord 5" {
    // the real 93-byte table (tests/corpus/swm/clear-sky.swm), whose
    // chord 5 is the 14-entry rising run ins 10 arps over
    const src = [_]u8{
        0xFB, 0x00, 0x03, 0x00, 0x07, 0x7F, // 1
        0x00, 0x04, 0x07, 0x09, 0x7F, // 2
        0x00, 0x03, 0x07, 0x0C, 0x03, 0x7F, // 3
        0x00, 0x03, 0x07, 0x0A, 0x7F, // 4
        0x00, 0x00, 0x02, 0x02, 0x05, 0x05, 0x07, 0x09,
        0x0C, 0x0E, 0x12, 0x14, 0x16, 0x18, 0x7E, // 5
        0x00, 0x02, 0x05, 0x07, 0x09, 0x0C, 0x7E, // 6
    };
    // ORGANGLI: WF rows [81 C8 00] [61 7F 00], default chord 5
    const organgli = mkIns(&.{ .{ 0x81, 0xC8, 0x00 }, .{ 0x61, 0x7F, 0x00 } }, 5);
    try t.expectEqual(@as(?u8, 5), chordOf(&organgli));

    var out: [swmod.CHORDS_CAP]u8 = undefined;
    // into a session that already has two chords of its own
    const dst = [_]u8{ 0x00, 0x03, 0x07, 0x7E, 0x00, 0x04, 0x7F };
    const p = plan(&organgli, &src, &dst, true, &out);
    try t.expectEqual(@as(?u8, 5), p.chord_src);
    try t.expectEqual(@as(?u8, 3), p.chord_dst);
    try t.expectEqual(@as(u8, 3), p.inst.data[swinst.OFF_DEF_CHORD]);
    try t.expectEqualSlices(u8, &.{
        0x00, 0x03, 0x07, 0x7E, 0x00, 0x04, 0x7F,
        0x00, 0x00, 0x02, 0x02, 0x05, 0x05, 0x07, 0x09,
        0x0C, 0x0E, 0x12, 0x14, 0x16, 0x18, 0x7E,
    }, p.chords.?);
    // ... and the rest of the instrument is untouched: an import is a
    // copy, not a translation
    try t.expectEqualSlices(u8, organgli.data[0..swinst.OFF_DEF_CHORD], p.inst.data[0..swinst.OFF_DEF_CHORD]);
    try t.expectEqualSlices(
        u8,
        organgli.data[swinst.OFF_DEF_CHORD + 1 ..],
        p.inst.data[swinst.OFF_DEF_CHORD + 1 ..],
    );
}

test "the list rows carry the chord cue" {
    // a hand-built module is what the picker reads; chord 2 has notes
    var mod = swmod.SwModule{
        .allocator = t.allocator,
        .header = .{
            .fspeed = 1,
            .highlight = 4,
            .default_pattern_len = 64,
            .driver_type = 0,
            .tuning_type = 0,
            .author = @splat(' '),
        },
        .sequences = &.{},
        .patterns = &.{},
        .instruments = undefined,
        .chords = @constCast(&[_]u8{ 0x7E, 0x00, 0x04, 0x07, 0x7F }),
        .chord_bases = @splat(0),
        .tempo_table = &.{},
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = &.{},
    };
    var insts = [_]Ins{
        mkIns(&.{.{ 0x41, 0xA0, 0x00 }}, 1), // no call
        mkIns(&.{.{ 0x51, 0x7F, 0x00 }}, 2), // calls chord 2
        mkIns(&.{.{ 0x51, 0x7F, 0x00 }}, 1), // calls chord 1 - empty
    };
    mod.instruments = &insts;

    try t.expectEqual(@as(?u8, null), row(&mod, 0).chord);
    const r1 = row(&mod, 1);
    try t.expectEqual(@as(?u8, 2), r1.chord);
    try t.expectEqual(@as(usize, 3), r1.chord_len);
    const r2 = row(&mod, 2);
    try t.expectEqual(@as(?u8, 1), r2.chord);
    try t.expectEqual(@as(usize, 0), r2.chord_len); // nothing to bring
}

test "a sample row says what it IS, empties included" {
    // one arena-free module by hand: the picker only ever READS
    var mod = itf.Module{ .gpa = t.allocator, .arena = std.heap.ArenaAllocator.init(t.allocator) };
    defer mod.arena.deinit();
    var pcm = [_]i16{ 0, 1, 2, 3, 4, 5, 6, 7 };
    var smps = [_]Smp{
        // a looping, auto-vibrato'd mono sample
        .{
            .name = "wobbletone",
            .length = 8,
            .c5speed = 8363,
            .channels = 1,
            .flags = .{ .has_data = true, .bits16 = true, .loop = true },
            .vib_depth = 22,
            .vib_speed = 21,
            .data = &pcm,
        },
        // the liner-note slot: a name, no PCM
        .{ .name = "    (C) somebody 1998", .length = 0 },
        // stereo with a SUSTAIN loop and no main loop
        .{
            .name = "pad",
            .length = 4,
            .c5speed = 44100,
            .channels = 2,
            .flags = .{ .has_data = true, .bits16 = true, .stereo = true, .sustain = true },
            .data = &pcm,
        },
    };
    mod.samples = &smps;

    const r0 = smpRow(&mod, 0);
    try t.expectEqual(@as(u8, 1), r0.num);
    try t.expectEqualStrings("wobbletone", r0.name);
    try t.expect(!r0.empty and r0.loop and r0.vib and !r0.sus and !r0.stereo);
    try t.expectEqual(@as(usize, 1), r0.kb); // 8 i16 rounds UP to one KiB
    try t.expectApproxEqAbs(@as(f64, 8.0 / 8363.0), r0.seconds(), 1e-9);

    // an empty slot is SHOWN (skipping would renumber the list against
    // the file) and carries the flag that refuses it
    const r1 = smpRow(&mod, 1);
    try t.expect(r1.empty);
    try t.expectEqual(@as(u8, 2), r1.num);

    const r2 = smpRow(&mod, 2);
    try t.expect(r2.stereo and r2.sus and !r2.loop and !r2.vib);
    try t.expectEqual(@as(u32, 44100), r2.rate);

    // ... and the source knows what it is a list of
    const src = Src{ .it = &mod };
    try t.expectEqual(@as(usize, 3), src.count());
    try t.expectEqual(Kind.it, src.kind());
    try t.expectEqualStrings("samples", src.kind().noun());
}

test "THE SOURCE FILE PICKS THE KIND, and the mode gate INVERTS" {
    // the extension is the whole decision, case included
    try t.expectEqual(Kind.it, kindOf("somebody/else.it"));
    try t.expectEqual(Kind.it, kindOf("SHOUTY.IT"));
    try t.expectEqual(Kind.swm, kindOf("clear-sky.swm"));
    try t.expectEqual(Kind.swm, kindOf("4sid-example.swq"));
    try t.expectEqual(Kind.swm, kindOf("childhood.sws"));

    // an instrument needs somewhere SID instruments live: [IT] has none
    const none = screens.Arms{};
    try t.expect(refusal(.swm, .it, none) != null);
    try t.expectEqual(@as(?[]const u8, null), refusal(.swm, .swm, none));
    try t.expectEqual(@as(?[]const u8, null), refusal(.swm, .zon, none));
    try t.expectEqual(@as(?[]const u8, null), refusal(.swm, .co, none));

    // a sample needs an .it to live in: [SWM] is the one without one
    try t.expect(refusal(.it, .swm, none) != null);
    try t.expectEqual(@as(?[]const u8, null), refusal(.it, .it, none));
    try t.expectEqual(@as(?[]const u8, null), refusal(.it, .zon, none));
    try t.expectEqual(@as(?[]const u8, null), refusal(.it, .co, none));
}

test "the picker's list movement" {
    var p = Picker{};
    move(&p, 17, 8, .down);
    try t.expectEqual(@as(usize, 1), p.sel);
    move(&p, 17, 8, .end);
    try t.expectEqual(@as(usize, 16), p.sel);
    try t.expectEqual(@as(usize, 9), p.scroll); // the tail fills the window
    move(&p, 17, 8, .page_up);
    try t.expectEqual(@as(usize, 8), p.sel);
    move(&p, 17, 8, .home);
    try t.expectEqual(@as(usize, 0), p.sel);
    try t.expectEqual(@as(usize, 0), p.scroll);
    // a one-entry module never scrolls
    var q = Picker{};
    move(&q, 1, 8, .down);
    try t.expectEqual(@as(usize, 0), q.sel);
    try t.expectEqual(@as(usize, 0), q.scroll);
}

// -------------------------------------------------- the third kind (s107)

test "THE ARMED INSTANCE IS THE PATCH GATE (m64, s107)" {
    // the [DUET] shape is only half of it: with nothing armed there is
    // no rack section to land in, so the picker never opens
    const both = screens.Arms{ .dust = true, .dusk = true };
    try t.expect(refusal(.zon, .zon, .{}) != null);
    try t.expectEqual(@as(?[]const u8, null), refusal(.zon, .zon, both));
    try t.expectEqual(@as(?[]const u8, null), refusal(.zon, .zon, .{ .dusk = true }));
    // ... and no arm rescues a session whose file mode cannot save one
    try t.expect(refusal(.zon, .it, both) != null);
    try t.expect(refusal(.zon, .swm, both) != null);
    try t.expect(refusal(.zon, .co, both) != null);

    // per family, for the row under the cursor
    try t.expect(famRefusal(.dust, .{ .dusk = true }) != null);
    try t.expectEqual(@as(?[]const u8, null), famRefusal(.dusk, .{ .dusk = true }));
    try t.expect(famRefusal(.dusk, .{ .dust = true }) != null);
    try t.expectEqual(@as(?[]const u8, null), famRefusal(.dust, .{ .dust = true }));

    // THE LIST SHOWS ONLY WHAT CAN LAND (s46's narrowing, one road on)
    var dust: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    var dusk: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch());
    dust[0].pw = .{ 1, 2048, 2048 };
    dusk[0].morph = 0.5;
    var out: [dustm.PATCHES + duskm.PATCHES]PatchRef = undefined;
    try t.expectEqual(@as(usize, 2), patchRows(&dust, &dusk, both, &out));
    try t.expectEqual(@as(usize, 0), patchRows(&dust, &dusk, .{}, &out));
    // ... and a file that has patches for the other one says so
    var z = ZonSrc{ .alloc = t.allocator, .dust = @splat(dustm.defaultPatch()), .dusk = dusk, .it = null, .arms = .{ .dust = true } };
    var buf: [160]u8 = undefined;
    z.reindex();
    try t.expectEqual(0, z.rows_len);
    try t.expectEqualStrings("DUSK is off - arm a slot on the PROJECT page for the 1 K## patch in a.zon", offRefusal(&z, "a.zon", &buf).?);
    z.dusk[0] = duskm.defaultPatch();
    try t.expectEqual(null, offRefusal(&z, "a.zon", &buf)); // it has none at all
    z.dust = dust;
    z.dust[4].pw = .{ 1, 2, 3 };
    z.arms = .{ .dusk = true };
    try t.expectEqualStrings("DUST is off - arm a slot on the PROJECT page for the 2 D## patches in a.zon", offRefusal(&z, "a.zon", &buf).?);
    try t.expect(offRefusal(&z, "a" ** 200, &buf) != null);
    // DUSK armed alone: the K row only, and it is row 0
    try t.expectEqual(@as(usize, 1), patchRows(&dust, &dusk, .{ .dusk = true }, &out));
    try t.expectEqual(Fam.dusk, out[0].fam);
    try t.expectEqual(@as(usize, 1), patchRows(&dust, &dusk, .{ .dust = true }, &out));
    try t.expectEqual(Fam.dust, out[0].fam);
}

test "a .zon is patches, and only the [DUET] shape takes them" {
    // the extension decides, case included — and BEFORE the swm
    // fallthrough, which calls everything else a SID-Wizard container
    try t.expectEqual(Kind.zon, kindOf("somebody/set.zon"));
    try t.expectEqual(Kind.zon, kindOf("SHOUTY.ZON"));
    try t.expectEqual(Kind.it, kindOf("song.it"));
    try t.expectEqual(Kind.swm, kindOf("tune.swm"));
    try t.expectEqualStrings("patches", Kind.zon.noun());

    // the banks only persist in a .zon: everywhere else the next ^S
    // would drop the patch on the floor, so the gate refuses up front
    // (the ARMED half of the same gate is the test above)
    const both = screens.Arms{ .dust = true, .dusk = true };
    try t.expectEqual(@as(?[]const u8, null), refusal(.zon, .zon, both));
    try t.expect(refusal(.zon, .it, both) != null);
    try t.expect(refusal(.zon, .swm, both) != null);
    try t.expect(refusal(.zon, .co, both) != null);
}

test "patch rows: blank = default INCLUDING the name, and D leads K" {
    var dust: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    var dusk: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch());
    var out: [dustm.PATCHES + duskm.PATCHES]PatchRef = undefined;
    const both = screens.Arms{ .dust = true, .dusk = true };
    // a fresh bank pair lists NOTHING — 64 defaults are 64 empty slots
    try t.expectEqual(@as(usize, 0), patchRows(&dust, &dusk, both, &out));

    dust[2].pw = .{ 1000, 2048, 2048 }; // a hand moved a knob
    dusk[0].morph = 0.5;
    dusk[4].setName("MINE"); // an untouched default RENAMED is content
    const n = patchRows(&dust, &dusk, both, &out);
    try t.expectEqual(@as(usize, 3), n);
    try t.expectEqual(Fam.dust, out[0].fam);
    try t.expectEqual(@as(u8, 2), out[0].idx);
    try t.expectEqual(Fam.dusk, out[1].fam);
    try t.expectEqual(@as(u8, 0), out[1].idx);
    try t.expectEqual(@as(u8, 4), out[2].idx);

    // an engine byte from a later DUET is skipped (the version gate's
    // belt — load() refuses such files whole before one can get here)
    dusk[4].engine = duskm.ENGINE_DUSK_V1 + 1;
    try t.expectEqual(@as(usize, 2), patchRows(&dust, &dusk, both, &out));
}

test "sample content equality: the name is not content" {
    var pcm = [_]i16{ 0, 100, -100, 50 };
    const a = Smp{
        .name = "one",
        .length = 4,
        .c5speed = 8363,
        .channels = 1,
        .flags = .{ .has_data = true, .bits16 = true },
        .data = &pcm,
    };
    var b = a;
    b.name = "two";
    b.filename = "other.wav";
    try t.expect(sampleEqlContent(&a, &b)); // a copy is a copy
    b.flags.loop = true;
    try t.expect(!sampleEqlContent(&a, &b)); // ... but a loop plays
    b = a;
    var pcm2 = [_]i16{ 0, 100, -100, 51 };
    b.data = &pcm2;
    try t.expect(!sampleEqlContent(&a, &b)); // one sample point off
    b = a;
    b.c5speed = 44100;
    try t.expect(!sampleEqlContent(&a, &b)); // tuning plays too
}

test "the wavetable plan: none / missing / bring / reuse" {
    var zs = ZonSrc{
        .alloc = t.allocator, // never deinit'd: this one lives on the stack
        .dust = @splat(dustm.defaultPatch()),
        .dusk = @splat(duskm.defaultPatch()),
        .it = null,
        .arms = .{ .dust = true, .dusk = true },
    };
    zs.dust[0].pw = .{ 1, 2048, 2048 };
    zs.dusk[0].morph = 0.25; // stays on the built-in table
    zs.dusk[1].adsr = 0x1234;
    zs.dusk[1].sample = 1; // reads the sibling's P01
    zs.reindex();
    try t.expectEqual(@as(usize, 3), zs.rows_len);

    // a D## and a built-in K## are self-contained
    try t.expect(patchAction(&zs, 0, &.{}) == .none);
    try t.expect(patchAction(&zs, 1, &.{}) == .none);
    // no sibling .it: the wavetable cannot travel, and the row says so
    try t.expect(patchAction(&zs, 2, &.{}) == .missing);
    try t.expect(!patchRow(&zs, 2).smp_ok);

    var pcm = [_]i16{ 10, 20, 30, 40 };
    var mod = itf.Module{ .gpa = t.allocator, .arena = std.heap.ArenaAllocator.init(t.allocator) };
    defer mod.arena.deinit();
    var smps = [_]Smp{
        .{
            .name = "wavetable",
            .length = 4,
            .c5speed = 8363,
            .flags = .{ .has_data = true, .bits16 = true },
            .data = &pcm,
        },
    };
    mod.samples = &smps;
    zs.it = &mod;

    // nothing identical in the destination: it must be brought
    try t.expect(patchAction(&zs, 2, &.{}) == .bring);
    // ... and the row carries the cue ENTER will act on
    const r = patchRow(&zs, 2);
    try t.expectEqual(Fam.dusk, r.fam);
    try t.expect(r.smp_ok);
    try t.expectEqualStrings("wavetable", r.smp_name);

    // an identical sample under ANOTHER NAME is reused, 1-based
    var mine = smps[0];
    mine.name = "already-here";
    const act = patchAction(&zs, 2, &.{ .{}, .{}, mine });
    try t.expect(act == .reuse);
    try t.expectEqual(@as(u8, 3), act.reuse);

    // a K## naming a slot the source does not have refuses
    zs.dusk[1].sample = 9;
    try t.expect(patchAction(&zs, 2, &.{}) == .missing);
}
