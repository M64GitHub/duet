//! DUSK's K## patch faces (block XIV, letters a..b) — the movy-free
//! reducer behind the rack's sixth section, dustedit's mold one bank
//! over: state lives with the caller (hud.State embeds an Editor),
//! stores are pure, and the unit tests run from the player test root.
//!
//! XIV.a shipped the VOICE face; XIV.b makes TABLES real — the MORPH
//! and PITCH tables through XIII.b's scan-engine idiom (same clocks,
//! same directions, same entry gestures), plus the `alias` switch on
//! the VOICE face. The FILTER column stays a card naming XIV.c, and
//! MOD/MACRO keep naming their letters (a card that says which letter
//! builds it, instead of pretending to be an editor):
//!
//!   VOICE   name · SAMPLE/FRAME/MORPH/ALIAS · the amp ADSR (the s92
//!           digit idiom: four one-nibble stops drawn contiguous) · LEVEL
//!   TABLES  MORPH + PITCH live (per-NOTE-INSTANCE scanners); FILTER
//!           arrives with its filter, XIV.c
//!   MOD     XIV.d — 4 LFOs, 4 envelopes, 8 routes
//!   MACRO   XIV.f — velocity + the sixteen SFx slots
//!
//! THE SLOT SELECTOR IS THE JAM (the §6.1 law, one bank over): the
//! strip row wears `K01  DUSK ◀ n/8 ▶`, a cursor stop of its own, and
//! the jam always sounds the selected slot.

const std = @import("std");
const dusk = @import("../sid/dusk.zig");
const dustedit = @import("dustedit.zig"); // convertRate — the unit changes, the speed does not

pub const Patch = dusk.Patch;
pub const Table = dusk.Table;

// ---------------------------------------------------------------- faces

pub const Face = enum {
    voice,
    tables,
    mod,
    macro,

    pub fn label(self: Face) []const u8 {
        return switch (self) {
            .voice => "VOICE",
            .tables => "TABLES",
            .mod => "MOD",
            .macro => "MACRO",
        };
    }

    /// Which letter builds it — what a read-only card says instead of
    /// pretending to be an editor (the XIII.b rule).
    pub fn pending(self: Face) ?[]const u8 {
        return switch (self) {
            .voice, .tables => null,
            .mod => "XIV.d - THE MOD MATRIX",
            .macro => "XIV.f - THE DIALECT",
        };
    }
};

pub const N_FACES: usize = @typeInfo(Face).@"enum".fields.len;

// --------------------------------------------------------- the VOICE face

pub const Field = enum {
    name,
    /// S## the oscillator reads; $00 = the BUILT-IN morph table
    sample,
    frame_len,
    /// the morph position, a PERCENT across the frame axis (a quantity
    /// reads decimal — the s48 rule; the morph TABLE speaks the same
    /// percent, so the knob and the steps agree)
    morph,
    // the amp ADSR — the s92 digit idiom from birth: four one-nibble
    // cursor stops drawn as one contiguous register (`00F6`)
    atk,
    dec,
    sus,
    rel,
    /// LEVEL 0..64 (XIII.e+'s law) — the patch's own ramped gain
    amp,
    /// XIV.b — clean follows the pitch into the mips; raw reads the
    /// unfiltered frames on purpose
    alias,

    /// The envelope nibble a digit field addresses: 0 A .. 3 R.
    pub fn adsrNib(self: Field) ?u2 {
        return switch (self) {
            .atk => 0,
            .dec => 1,
            .sus => 2,
            .rel => 3,
            else => null,
        };
    }
};

/// How a field takes input (dustedit's kinds, the ones these faces
/// need). `.cycle` is a value whose label IS its state: a digit picks,
/// SHIFT+arrows walk it (the s59 form-kit kind).
pub const Kind = enum { text, hex, dec, cycle };

pub const Slot = struct {
    f: Field,
    row: u8,
    col: u8,
    kind: Kind,
    min: i32 = 0,
    max: i32 = 0,
    nibbles: u8 = 2,
    coarse: i32 = 16,
};

/// The VOICE grid, in reading order. COLUMNS COUNT IN EIGHTS (the s92
/// rule) so the ADSR's four digit stops stay nearer their own row's
/// neighbours than the next band's.
pub const FIELDS = [_]Slot{
    .{ .f = .name, .row = 0, .col = 0, .kind = .text },

    // WHAT THE OSCILLATOR READS: the S## address (hex — an address),
    // the frame length and the morph knob (quantities — decimal), and
    // the alias switch (XIV.b).
    .{ .f = .sample, .row = 1, .col = 0, .kind = .hex, .max = 255, .nibbles = 2, .coarse = 4 },
    .{ .f = .frame_len, .row = 1, .col = 8, .kind = .dec, .min = dusk.FRAME_LEN_MIN, .max = dusk.FRAME_LEN_MAX, .coarse = 256 },
    .{ .f = .morph, .row = 1, .col = 16, .kind = .dec, .max = 100, .coarse = 10 },
    .{ .f = .alias, .row = 1, .col = 24, .kind = .cycle, .max = 1, .coarse = 1 },

    // THE AMP ADSR (m64's s93 ruling: DUST's cool ADSR, in software) —
    // four one-nibble stops, drawn contiguous, beside the LEVEL.
    .{ .f = .atk, .row = 2, .col = 0, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .dec, .row = 2, .col = 1, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .sus, .row = 2, .col = 2, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .rel, .row = 2, .col = 3, .kind = .hex, .max = 15, .nibbles = 1, .coarse = 4 },
    .{ .f = .amp, .row = 2, .col = 8, .kind = .dec, .max = dusk.AMP_MAX, .coarse = 8 },
};

pub fn slotOf(idx: usize) Slot {
    return FIELDS[@min(idx, FIELDS.len - 1)];
}

pub fn indexOf(f: Field) usize {
    for (FIELDS, 0..) |s, i| {
        if (s.f == f) return i;
    }
    return 0;
}

/// The field's value, as the editor's own number.
pub fn value(p: *const Patch, f: Field) i32 {
    return switch (f) {
        .name => 0,
        .sample => p.sample,
        .frame_len => p.frame_len,
        .morph => @intFromFloat(@round(std.math.clamp(p.morph, 0.0, 1.0) * 100.0)),
        .atk => p.nibA(),
        .dec => p.nibD(),
        .sus => p.nibS(),
        .rel => p.nibR(),
        .amp => p.amp,
        .alias => @intFromEnum(p.alias),
    };
}

/// Store a field, clamped onto its own rail. Pure — the caller owns the
/// undo record and the structural question (`structural` below).
pub fn store(p: *Patch, f: Field, raw: i32) void {
    const s = slotOf(indexOf(f));
    const v = std.math.clamp(raw, s.min, s.max);
    switch (f) {
        .name => {},
        .sample => p.sample = @intCast(v),
        .frame_len => p.frame_len = @intCast(v),
        .morph => p.morph = @as(f32, @floatFromInt(v)) / 100.0,
        .atk => p.adsr = (p.adsr & 0x0FFF) | (@as(u16, @intCast(v)) << 12),
        .dec => p.adsr = (p.adsr & 0xF0FF) | (@as(u16, @intCast(v)) << 8),
        .sus => p.adsr = (p.adsr & 0xFF0F) | (@as(u16, @intCast(v)) << 4),
        .rel => p.adsr = (p.adsr & 0xFFF0) | @as(u16, @intCast(v)),
        .amp => p.amp = @intCast(v),
        .alias => p.alias = @enumFromInt(@as(u1, @intCast(v))),
    }
}

/// Does storing this field change WHAT THE FRAME MEMORY HOLDS? The
/// sample reference and the frame length rebuild the sets, which only
/// the device-stopped cycle may do — the caller runs it after the
/// store. Every other knob is live (the DUST law: no patch edit needs
/// a stop unless it owns memory) — `alias` included: the mips are
/// always built, the switch only changes which level the read takes.
pub fn structural(f: Field) bool {
    return f == .sample or f == .frame_len;
}

// -------------------------------------------------------- the TABLES face

/// A table column's own cursor columns: mode beside the number, for
/// both (the pitch column is DUST's own dialect, the morph column its
/// percent twin).
pub fn stepCols(tb: Table) u8 {
    return switch (tb) {
        .morph, .pitch => 2,
    };
}

/// THE TABLE HEADER is a 2x3 grid of stops — XIII.b's 3x3 minus the
/// per-voice phase row (DUSK's scanners are per NOTE INSTANCE, §7):
///
///     RATE   UNIT   DIR
///     LEN    LOOP<  LOOP>
pub const HEAD_ROWS: u8 = 2;
pub const HEAD_COLS: u8 = 3;

pub const Head = enum { rate, unit, dir, len, loop_a, loop_b };

pub fn headAt(row: u8, col: u8) Head {
    const i = @min(row, HEAD_ROWS - 1) * HEAD_COLS + @min(col, HEAD_COLS - 1);
    return @enumFromInt(@min(i, 5));
}

pub fn clampRate(v: f32, mode: dusk.RateMode) f32 {
    return dustedit.clampRate(v, mode);
}

/// The rate with its unit, always — a number must say what it is
/// relative to (m64's rule).
pub fn rateText(c: *const dusk.TableClock, buf: []u8) []const u8 {
    return switch (c.rate_mode) {
        .hz => std.fmt.bufPrint(buf, "{d:.4} Hz", .{c.rate}) catch "? Hz",
        .per_tick => std.fmt.bufPrint(buf, "{d:.4}/tick", .{c.rate}) catch "?/tick",
        .per_row => std.fmt.bufPrint(buf, "{d:.4}/row", .{c.rate}) catch "?/row",
    };
}

// ---------------------------------------------------------------- editor

/// `strip` = the face selector row; `syn` = the SLOT SELECTOR chip one
/// RIGHT past the last face (the s92 stop, one bank over); `head` = a
/// table's clock grid; `fields` = the VOICE grid, and on the TABLES
/// face the STEPS area (dustedit's `.steps`, under this file's older
/// name).
pub const Zone = enum { strip, syn, head, fields };

pub const Editor = struct {
    face: Face = .voice,
    zone: Zone = .fields,
    /// the index into FIELDS; also where the strip's DOWN lands
    cur: usize = 0,
    /// TABLES: which column, and where the cursor stands in it.
    tab: Table = .morph,
    head_row: u8 = 0,
    head_col: u8 = 0,
    row: u8 = 0,
    col: u8 = 0,
    /// PER-TABLE VIEWPORTS (the XIII.b ruling): each table scrolls on
    /// its own, so a long morph table does not drag the pitch one off
    /// the screen.
    scroll: [dusk.TABLES]u8 = @splat(0),
    /// Follow the playhead on the cursor's column ('f'), off by default.
    follow: bool = false,
    /// The typing session (smpedit's rules): the first digit REPLACES.
    typing: bool = false,
    digits: u8 = 0,
    name_len: u8 = 0,
};

pub fn entryEmpty(ed: *const Editor) bool {
    return !ed.typing or ed.digits == 0;
}

/// Re-derive what hangs off where the cursor is — after entering the
/// editor, or after the selection moved to another patch.
pub fn refocus(ed: *Editor, p: *const Patch) void {
    ed.typing = false;
    ed.digits = 0;
    ed.cur = @min(ed.cur, FIELDS.len - 1);
    ed.name_len = @intCast(p.nameTrim().len);
    clamp(ed, p);
}

pub fn clamp(ed: *Editor, p: *const Patch) void {
    ed.head_row = @min(ed.head_row, HEAD_ROWS - 1);
    ed.head_col = @min(ed.head_col, HEAD_COLS - 1);
    ed.col = @min(ed.col, stepCols(ed.tab) - 1);
    ed.row = @min(ed.row, appendRow(p, ed.tab));
    if (ed.face != .tables and ed.zone == .head) ed.zone = .fields;
}

/// The APPEND ROW — one past the last step, where typing GROWS the
/// table (the SWI tables' idiom, and s80's ruling that a nudge on the
/// dots row BIRTHS the row). Never past the table's own capacity.
pub fn appendRow(p: *const Patch, tb: Table) u8 {
    const len = p.clockAt(tb).len;
    return if (len >= dusk.TABLE_LEN) @intCast(dusk.TABLE_LEN - 1) else len;
}

// ------------------------------------------------------------- navigation

/// UP/DOWN. Returns false when the move would leave the editor (the
/// caller hands the cursor back to the rack).
pub fn moveVert(ed: *Editor, p: *const Patch, dy: i8) bool {
    ed.typing = false;
    ed.digits = 0;
    if (ed.zone == .strip or ed.zone == .syn) {
        if (dy < 0) return false; // UP off the strip row: back to the rack
        ed.zone = if (ed.face == .tables) .head else .fields;
        return true;
    }
    if (ed.face == .tables) {
        if (ed.zone == .head) {
            if (dy < 0) {
                if (ed.head_row == 0) {
                    ed.zone = .strip;
                } else ed.head_row -= 1;
            } else if (ed.head_row + 1 < HEAD_ROWS) {
                ed.head_row += 1;
            } else {
                ed.zone = .fields;
                ed.col = @min(ed.col, stepCols(ed.tab) - 1);
            }
            return true;
        }
        // the steps
        if (dy < 0) {
            if (ed.row == 0) {
                ed.zone = .head;
                ed.head_row = HEAD_ROWS - 1;
            } else ed.row -= 1;
        } else {
            ed.row = @min(ed.row + 1, appendRow(p, ed.tab));
        }
        return true;
    }
    // the VOICE grid walks by ROW, keeping the column where it can
    const cur = slotOf(ed.cur);
    if (dy < 0 and cur.row == 0) {
        ed.zone = .strip;
        return true;
    }
    const want: i32 = @as(i32, cur.row) + dy;
    if (want < 0) return true;
    var best: ?usize = null;
    for (FIELDS, 0..) |s, i| {
        if (s.row != want) continue;
        if (best == null or
            @abs(@as(i32, s.col) - @as(i32, cur.col)) <
                @abs(@as(i32, slotOf(best.?).col) - @as(i32, cur.col)))
            best = i;
    }
    if (best) |b| ed.cur = b;
    return true;
}

/// LEFT/RIGHT. On the TABLES face, walking off a column's edge steps to
/// the next TABLE — the two are one face, so the cursor crosses them
/// the way it crosses fields. Returns false when LEFT would leave the
/// editor for the rack list (the I## clamp, s92 — no wrap).
pub fn moveHoriz(ed: *Editor, p: *const Patch, dx: i8) bool {
    ed.typing = false;
    ed.digits = 0;
    if (ed.zone == .syn) {
        if (dx < 0) {
            ed.zone = .strip;
            ed.face = @enumFromInt(N_FACES - 1);
        }
        return true;
    }
    if (ed.zone == .strip) {
        // usize, explicitly: @intFromEnum returns the tag's own u2 and
        // `cur + 1` would WRAP at the last face (GOTCHAS § Zig 0.15 —
        // the @min-narrowing family, an enum tag wide)
        const cur: usize = @intFromEnum(ed.face);
        if (dx < 0) {
            if (cur == 0) return false; // LEFT off VOICE: the rack list
            ed.face = @enumFromInt(cur - 1);
        } else {
            if (cur + 1 >= N_FACES) {
                ed.zone = .syn; // one RIGHT past the last face: the chip
            } else ed.face = @enumFromInt(cur + 1);
        }
        clamp(ed, p);
        return true;
    }
    if (ed.face == .tables) {
        const wide = if (ed.zone == .head) HEAD_COLS else stepCols(ed.tab);
        const at: i32 = if (ed.zone == .head) ed.head_col else ed.col;
        const want = at + dx;
        if (want >= 0 and want < wide) {
            if (ed.zone == .head) ed.head_col = @intCast(want) else ed.col = @intCast(want);
            return true;
        }
        // off the edge: the next table over
        const nt: i32 = @intFromEnum(ed.tab) + dx;
        if (nt < 0) return false; // out of the face, back to the rack
        if (nt >= dusk.TABLES) return true; // the last table's right edge holds
        ed.tab = @enumFromInt(@as(u1, @intCast(nt)));
        const nw = if (ed.zone == .head) HEAD_COLS else stepCols(ed.tab);
        if (ed.zone == .head) {
            ed.head_col = if (dx > 0) 0 else nw - 1;
        } else {
            ed.col = if (dx > 0) 0 else nw - 1;
            ed.row = @min(ed.row, appendRow(p, ed.tab));
        }
        return true;
    }
    const cur = slotOf(ed.cur);
    if (dx < 0 and ed.cur == 0) return false; // out to the rack
    var best: ?usize = null;
    for (FIELDS, 0..) |s, i| {
        if (s.row != cur.row) continue;
        if (dx > 0 and s.col <= cur.col) continue;
        if (dx < 0 and s.col >= cur.col) continue;
        if (best == null or
            @abs(@as(i32, s.col) - @as(i32, cur.col)) <
                @abs(@as(i32, slotOf(best.?).col) - @as(i32, cur.col)))
            best = i;
    }
    if (best) |b| ed.cur = b;
    return true;
}

// ---------------------------------------------------------- the reducer

pub const What = union(enum) {
    name,
    field: Field,
    /// One table's CLOCK, whole: rate, unit, dir, len, loop.
    clock: Table,
    /// One step of one table.
    step: struct { tab: Table, row: u8 },
    /// A structural row op: the whole table AND its clock moved.
    table: Table,
};

pub const Action = union(enum) {
    /// not this field's alphabet — the caller's hotkeys get the key
    pass,
    /// the scratch patch now holds the result; `what` names the change
    write: What,
    refuse: []const u8,
};

fn hexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

/// One printable key. `out` starts as a copy of `p` and ends as the
/// patch to store (dustedit's contract, one bank over).
pub fn key(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    out.* = p.*;
    if (ed.zone == .strip or ed.zone == .syn) return .pass;
    if (ed.face == .mod or ed.face == .macro) return .pass; // cards today
    if (ed.face == .tables) {
        if (ed.zone == .head) return headKey(ed, p, out, ch);
        return stepKey(ed, p, out, ch);
    }
    const s = slotOf(ed.cur);
    switch (s.kind) {
        .text => {
            if (ch < 0x20 or ch > 0x7E) return .pass;
            if (ed.name_len >= dusk.NAME_LEN) return .{ .write = .name };
            out.name[ed.name_len] = ch;
            ed.name_len += 1;
            return .{ .write = .name };
        },
        .cycle => {
            const d = hexNibble(ch) orelse return .pass;
            if (d > s.max) return .pass;
            store(out, s.f, d);
            return .{ .write = .{ .field = s.f } };
        },
        .hex => {
            if (ch == '.') {
                store(out, s.f, 0);
                ed.typing = false;
                return .{ .write = .{ .field = s.f } };
            }
            const d = hexNibble(ch) orelse return .pass;
            const old: i32 = if (ed.typing) value(p, s.f) else 0;
            const mask: i32 = (@as(i32, 1) << @intCast(@as(u8, s.nibbles) * 4)) - 1;
            store(out, s.f, ((old << 4) | @as(i32, d)) & mask);
            ed.typing = true;
            ed.digits +|= 1;
            return .{ .write = .{ .field = s.f } };
        },
        .dec => {
            if (ch == '.') {
                store(out, s.f, 0); // clamped onto the rail by store
                ed.typing = false;
                return .{ .write = .{ .field = s.f } };
            }
            if (ch < '0' or ch > '9') return .pass;
            const d: i32 = ch - '0';
            const old: i32 = if (ed.typing) value(p, s.f) else 0;
            const grown = old * 10 + d;
            // the ^G rule: a number that outgrew its rail starts over
            store(out, s.f, if (grown > s.max) d else grown);
            ed.typing = true;
            ed.digits +|= 1;
            return .{ .write = .{ .field = s.f } };
        },
    }
}

/// The table header's own alphabet: hex for the row addresses (len and
/// the loop ARE row numbers), decimal for the rate (a quantity in Hz
/// or in ticks), digits for the two enums.
fn headKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    const h = headAt(ed.head_row, ed.head_col);
    const c = out.clockOf(ed.tab);
    const old = p.clockAt(ed.tab);
    switch (h) {
        .rate => {
            if (ch == '.') {
                c.rate = 0;
                ed.typing = false;
                return .{ .write = .{ .clock = ed.tab } };
            }
            if (ch < '0' or ch > '9') return .pass;
            const d: f32 = @floatFromInt(ch - '0');
            const base: f32 = if (ed.typing) old.rate else 0;
            c.rate = clampRate(base * 10 + d, old.rate_mode);
            ed.typing = true;
            ed.digits +|= 1;
            return .{ .write = .{ .clock = ed.tab } };
        },
        .unit, .dir => {
            const d = hexNibble(ch) orelse return .pass;
            if (h == .unit) {
                if (d > 2) return .pass;
                c.rate_mode = @enumFromInt(@as(u2, @intCast(d)));
                // THE UNIT CHANGES, THE SPEED DOES NOT (XIII.b's law):
                // the number converts rather than being reinterpreted.
                c.rate = dustedit.convertRate(old.rate, old.rate_mode, c.rate_mode);
            } else {
                if (d > 3) return .pass;
                c.dir = @enumFromInt(@as(u2, @intCast(d)));
            }
            return .{ .write = .{ .clock = ed.tab } };
        },
        .len, .loop_a, .loop_b => {
            const d = hexNibble(ch) orelse {
                if (ch != '.') return .pass;
                setHead(c, h, 0);
                ed.typing = false;
                return .{ .write = .{ .clock = ed.tab } };
            };
            const cur: u32 = if (ed.typing) getHead(old, h) else 0;
            const v: u32 = (cur << 4) | @as(u32, d);
            setHead(c, h, @intCast(@min(v & 0xFF, dusk.TABLE_LEN)));
            ed.typing = true;
            ed.digits +|= 1;
            return .{ .write = .{ .clock = ed.tab } };
        },
    }
}

fn getHead(c: *const dusk.TableClock, h: Head) u32 {
    return switch (h) {
        .len => c.len,
        .loop_a => c.loop_start,
        .loop_b => c.loop_end,
        else => 0,
    };
}

fn setHead(c: *dusk.TableClock, h: Head, v: u8) void {
    switch (h) {
        .len => c.len = @min(v, dusk.TABLE_LEN),
        .loop_a => c.loop_start = @min(v, dusk.TABLE_LEN - 1),
        .loop_b => c.loop_end = @min(v, dusk.TABLE_LEN - 1),
        else => {},
    }
}

/// A step's own alphabet. Typing on the APPEND ROW grows the table
/// first — the way an empty table gets its first row without reaching
/// for a second key (swiedit's rule, and s80's for the dots row).
fn stepKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8) Action {
    const grew = ed.row >= p.clockAt(ed.tab).len;
    if (grew) {
        if (ch == '.') return .pass; // nothing to clear in the void
        if (ed.row >= dusk.TABLE_LEN)
            return .{ .refuse = "the table is full (64 steps)" };
        out.clockOf(ed.tab).len = ed.row + 1;
    }
    const applied = switch (ed.tab) {
        .morph => morphKey(ed, p, out, ch, grew),
        .pitch => pitchKey(ed, p, out, ch, grew),
    };
    if (!applied) {
        out.* = p.*; // the growth was speculative; take it back
        return .pass;
    }
    return .{ .write = if (grew)
        .{ .table = ed.tab }
    else
        .{ .step = .{ .tab = ed.tab, .row = ed.row } } };
}

fn morphKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8, grew: bool) bool {
    const s = &out.morph_steps[ed.row];
    if (ed.col == 0) { // the MODE column: hold, absolute, delta
        const d = hexNibble(ch) orelse return false;
        if (d > 2) return false;
        s.mode = @enumFromInt(@as(u2, @intCast(d)));
        return true;
    }
    if (ch == '.') {
        s.value = 0;
        ed.typing = false;
        return true;
    }
    if (ch == '-') {
        s.value = -s.value;
        return true;
    }
    // a morph position is a QUANTITY: decimal percent, the knob's own
    // dialect (typed input follows the display — s48)
    if (ch < '0' or ch > '9') return false;
    const d: i32 = ch - '0';
    const old: i32 = if (ed.typing and !grew) p.morph_steps[ed.row].value else 0;
    const neg = old < 0;
    const mag = @min(@as(i32, @intCast(@abs(old))) * 10 + d, 100);
    s.value = @intCast(if (neg) -mag else mag);
    if (s.mode == .hold) s.mode = .absolute; // a value wants a mode
    ed.typing = true;
    ed.digits +|= 1;
    return true;
}

fn pitchKey(ed: *Editor, p: *const Patch, out: *Patch, ch: u8, grew: bool) bool {
    const s = &out.pitch_steps[ed.row];
    if (ed.col == 0) { // the MODE column
        const d = hexNibble(ch) orelse return false;
        if (d > 3) return false;
        s.mode = @enumFromInt(@as(u2, @intCast(d)));
        return true;
    }
    if (ch == '.') {
        s.value = 0;
        ed.typing = false;
        return true;
    }
    if (ch == '-') {
        s.value = -s.value;
        return true;
    }
    if (ch < '0' or ch > '9') return false;
    const d: i32 = ch - '0';
    const old: i32 = if (ed.typing and !grew) p.pitch_steps[ed.row].value else 0;
    const neg = old < 0;
    const mag = @min(@as(i32, @intCast(@abs(old))) * 10 + d, pitchMax(s.mode));
    s.value = @intCast(if (neg) -mag else mag);
    ed.typing = true;
    ed.digits +|= 1;
    return true;
}

fn pitchMax(m: dusk.PitchMode) i32 {
    return switch (m) {
        .rel_semitone, .glide_to => 96,
        .abs_note => 120,
        .detune_cents => 9600,
    };
}

// -------------------------------------------------------------- the nudge

/// LSDJ nudge (the s59 law): SHIFT+LEFT/RIGHT fine, SHIFT+UP/DOWN
/// coarse — anything holding a value answers, the enums cycle, and the
/// append row births the step first (s80's rule).
pub fn nudge(ed: *Editor, p: *const Patch, out: *Patch, dir: i8, coarse: bool) Action {
    out.* = p.*;
    if (ed.zone == .strip or ed.zone == .syn) return .pass;
    if (ed.face == .mod or ed.face == .macro) return .pass;
    ed.typing = false;
    ed.digits = 0;
    const delta: i32 = dir;
    if (ed.face == .tables) {
        if (ed.zone == .head) return headNudge(ed, p, out, delta, coarse);
        return stepNudge(ed, p, out, delta, coarse);
    }
    const s = slotOf(ed.cur);
    if (s.kind == .text) return .pass;
    const step: i32 = if (coarse) s.coarse else 1;
    const v = value(p, s.f) + step * delta;
    const wrapped = if (s.kind == .cycle)
        @mod(v, s.max + 1)
    else
        std.math.clamp(v, s.min, s.max);
    store(out, s.f, wrapped);
    return .{ .write = .{ .field = s.f } };
}

fn headNudge(ed: *Editor, p: *const Patch, out: *Patch, delta: i32, coarse: bool) Action {
    const h = headAt(ed.head_row, ed.head_col);
    const c = out.clockOf(ed.tab);
    const old = p.clockAt(ed.tab);
    switch (h) {
        .rate => {
            // a rate is MULTIPLICATIVE to the ear (XIII.b's rule):
            // coarse doubles and halves, fine walks by one of the unit
            if (coarse) {
                const f: f32 = if (delta > 0) 2.0 else 0.5;
                c.rate = clampRate(old.rate * f, old.rate_mode);
            } else {
                const stepv: f32 = if (old.rate_mode == .hz) 1.0 else 0.25;
                c.rate = clampRate(old.rate + @as(f32, @floatFromInt(delta)) * stepv, old.rate_mode);
            }
            return .{ .write = .{ .clock = ed.tab } };
        },
        .unit => {
            const i = @mod(@as(i32, @intFromEnum(old.rate_mode)) + delta, 3);
            c.rate_mode = @enumFromInt(@as(u2, @intCast(i)));
            c.rate = dustedit.convertRate(old.rate, old.rate_mode, c.rate_mode);
            return .{ .write = .{ .clock = ed.tab } };
        },
        .dir => {
            const i = @mod(@as(i32, @intFromEnum(old.dir)) + delta, 4);
            c.dir = @enumFromInt(@as(u2, @intCast(i)));
            return .{ .write = .{ .clock = ed.tab } };
        },
        else => {
            const step: i32 = if (coarse) 16 else 1;
            const v = @as(i32, @intCast(getHead(old, h))) + delta * step;
            setHead(c, h, @intCast(std.math.clamp(v, 0, @as(i32, @intCast(dusk.TABLE_LEN)))));
            return .{ .write = .{ .clock = ed.tab } };
        },
    }
}

fn stepNudge(ed: *Editor, p: *const Patch, out: *Patch, delta: i32, coarse: bool) Action {
    const grew = ed.row >= p.clockAt(ed.tab).len;
    if (grew) {
        // THE DOTS ROW BIRTHS THE ROW (s80): a nudge on the append slot
        // makes the step and moves it in one gesture
        if (ed.row >= dusk.TABLE_LEN) return .{ .refuse = "the table is full (64 steps)" };
        out.clockOf(ed.tab).len = ed.row + 1;
    }
    switch (ed.tab) {
        .morph => {
            const s = &out.morph_steps[ed.row];
            if (ed.col == 0) {
                const i = @mod(@as(i32, @intFromEnum(s.mode)) + delta, 3);
                s.mode = @enumFromInt(@as(u2, @intCast(i)));
            } else {
                const d: i32 = if (coarse) 10 else 1;
                s.value = @intCast(std.math.clamp(@as(i32, s.value) + delta * d, -100, 100));
                if (s.mode == .hold) s.mode = .absolute; // a value wants a mode
            }
        },
        .pitch => {
            const s = &out.pitch_steps[ed.row];
            if (ed.col == 0) {
                const i = @mod(@as(i32, @intFromEnum(s.mode)) + delta, 4);
                s.mode = @enumFromInt(@as(u2, @intCast(i)));
            } else {
                const big: i32 = if (s.mode == .detune_cents) 100 else 12;
                const d: i32 = if (coarse) big else 1;
                s.value = @intCast(std.math.clamp(
                    @as(i32, s.value) + delta * d,
                    -pitchMax(s.mode),
                    pitchMax(s.mode),
                ));
            }
        },
    }
    return .{ .write = if (grew)
        .{ .table = ed.tab }
    else
        .{ .step = .{ .tab = ed.tab, .row = ed.row } } };
}

// ------------------------------------------------------------ the commands

/// ONE SENTENCE FOR EVERY TABLE IN DUET (s80's ruling, carried here):
/// **ENTER inserts below, SHIFT+BACKSPACE above, BACKSPACE deletes**,
/// and a nudge on the dots row makes the row.
pub const Cmd = enum { insert_below, insert_above, delete, backspace, clear, toggle_follow };

pub fn command(ed: *Editor, p: *const Patch, out: *Patch, cmd: Cmd) Action {
    out.* = p.*;
    if (ed.zone == .strip or ed.zone == .syn) return .pass;
    if (ed.face == .mod or ed.face == .macro) return .pass;
    if (cmd == .toggle_follow) {
        if (ed.face != .tables) return .pass;
        ed.follow = !ed.follow;
        return .pass; // a glance, nothing to record
    }
    if (ed.face == .voice) {
        const s = slotOf(ed.cur);
        if (cmd == .backspace and s.kind == .text) {
            if (ed.name_len == 0) return .pass;
            ed.name_len -= 1;
            out.name[ed.name_len] = ' ';
            return .{ .write = .name };
        }
        if (cmd == .clear or cmd == .delete) {
            if (s.kind == .text) return .pass;
            store(out, s.f, 0);
            return .{ .write = .{ .field = s.f } };
        }
        return .pass;
    }
    if (ed.zone == .head) return .pass;
    const c = p.clockAt(ed.tab);
    switch (cmd) {
        .insert_below, .insert_above => {
            if (c.len >= dusk.TABLE_LEN)
                return .{ .refuse = "the table is full (64 steps)" };
            const at: u8 = if (cmd == .insert_below) @min(ed.row + 1, c.len) else ed.row;
            insertStep(out, ed.tab, at);
            ed.row = at;
            return .{ .write = .{ .table = ed.tab } };
        },
        .delete, .backspace => {
            if (c.len == 0) return .pass;
            if (ed.row >= c.len) return .pass; // the append row holds nothing
            deleteStep(out, ed.tab, ed.row);
            ed.row = @min(ed.row, appendRow(out, ed.tab));
            return .{ .write = .{ .table = ed.tab } };
        },
        .clear => {
            if (ed.row >= c.len) return .pass;
            clearStep(out, ed.tab, ed.row);
            return .{ .write = .{ .step = .{ .tab = ed.tab, .row = ed.row } } };
        },
        else => return .pass,
    }
}

/// Make room at `at` and grow the table. The loop points follow the
/// insertion — a loop that pointed at a step still points at it.
pub fn insertStep(p: *Patch, tb: Table, at: u8) void {
    const c = p.clockOf(tb);
    if (c.len >= dusk.TABLE_LEN) return;
    const n = @min(at, c.len);
    switch (tb) {
        .morph => shiftUp(dusk.MorphStep, &p.morph_steps, n, c.len),
        .pitch => shiftUp(dusk.PitchStep, &p.pitch_steps, n, c.len),
    }
    c.len += 1;
    if (c.loop_start >= n) c.loop_start +|= 1;
    if (c.loop_end >= n and c.loop_end != 0) c.loop_end +|= 1;
}

pub fn deleteStep(p: *Patch, tb: Table, at: u8) void {
    const c = p.clockOf(tb);
    if (c.len == 0 or at >= c.len) return;
    switch (tb) {
        .morph => shiftDown(dusk.MorphStep, &p.morph_steps, at, c.len),
        .pitch => shiftDown(dusk.PitchStep, &p.pitch_steps, at, c.len),
    }
    c.len -= 1;
    if (c.loop_start > at) c.loop_start -= 1;
    if (c.loop_end > at and c.loop_end != 0) c.loop_end -= 1;
    c.loop_start = @min(c.loop_start, @max(c.len, 1) - 1);
}

pub fn clearStep(p: *Patch, tb: Table, at: u8) void {
    if (at >= dusk.TABLE_LEN) return;
    switch (tb) {
        .morph => p.morph_steps[at] = .{},
        .pitch => p.pitch_steps[at] = .{},
    }
}

fn shiftUp(comptime T: type, arr: *[dusk.TABLE_LEN]T, at: u8, len: u8) void {
    var i: usize = @min(len, dusk.TABLE_LEN - 1);
    while (i > at) : (i -= 1) arr[i] = arr[i - 1];
    arr[at] = T{};
}

fn shiftDown(comptime T: type, arr: *[dusk.TABLE_LEN]T, at: u8, len: u8) void {
    var i: usize = at;
    while (i + 1 < len) : (i += 1) arr[i] = arr[i + 1];
    if (len > 0) arr[len - 1] = T{};
}

// ------------------------------------------------------------- the hint

/// What the cursor is standing on, as a sentence (the DUST rule: the
/// hint line reads every stop back — a number must say what it is
/// relative to, and a mode must say what it costs).
pub fn describe(p: *const Patch, ed: *const Editor, buf: []u8) []const u8 {
    if (ed.zone == .strip) {
        return if (ed.face.pending()) |letter|
            std.fmt.bufPrint(buf, "{s} arrives with {s} - VOICE and TABLES are whole today", .{
                ed.face.label(), letter,
            }) catch "a later letter's face"
        else switch (ed.face) {
            .voice => "VOICE - the patch: what it reads, how it opens and ends, how loud",
            .tables => "TABLES - MORPH and PITCH scanned per NOTE: every note reads them from the top",
            else => "the face selector",
        };
    }
    if (ed.zone == .syn) {
        return "THE SLOT SELECTOR - SHIFT+LEFT/RIGHT pick the armed slot the keys play; a digit 1-8 picks directly";
    }
    if (ed.face == .tables) {
        if (ed.zone == .head) return describeHead(p, ed, buf);
        return describeStep(p, ed, buf);
    }
    return switch (slotOf(ed.cur).f) {
        .name => "NAME - type to rename the patch; the rack lists it",
        .sample => if (p.sample == 0)
            "SAMPLE $00 = the BUILT-IN morph table (saw>pulse>sine) - type an S## to play the bank"
        else
            std.fmt.bufPrint(buf, "SAMPLE S{X:0>2} - the frames come from this sample slot; $00 = the built-in table", .{p.sample}) catch "SAMPLE",
        .frame_len => std.fmt.bufPrint(buf, "FRAME LEN {d} samples per cycle - frames = sample len / this; 2048 is the Polyend standard", .{p.frame_len}) catch "FRAME LEN",
        .morph => std.fmt.bufPrint(buf, "MORPH {d}%% across the frames - a blend of the two nearest, never a jump", .{value(p, .morph)}) catch "MORPH",
        .atk => "ATTACK nibble - the 6581's own times: 0 = 2 ms .. F = 8 s",
        .dec => "DECAY nibble - falls to SUSTAIN on the chip's curve: 0 = 6 ms .. F = 24 s",
        .sus => "SUSTAIN nibble - the level the note holds: F = full",
        .rel => "RELEASE nibble - the tail after the note lets go: 0 = 6 ms .. 6 = ~204 ms .. F = 24 s",
        .amp => std.fmt.bufPrint(buf, "LEVEL {d} of 64 - the patch's own gain, ramped; 64 is unity and costs nothing", .{p.amp}) catch "LEVEL",
        .alias => if (p.alias == .clean)
            "CLEAN: high notes read band-limited copies (mips) - no fizz two octaves up"
        else
            "RAW: every note reads the unfiltered frames - the aliasing IS the sound, on purpose",
    };
}

fn describeHead(p: *const Patch, ed: *const Editor, buf: []u8) []const u8 {
    const c = p.clockAt(ed.tab);
    return switch (headAt(ed.head_row, ed.head_col)) {
        .rate => std.fmt.bufPrint(buf, "THE CLOCK: {s} - this table's own speed, per sounding note", .{
            rateText(c, buf[64..]),
        }) catch "this table's own clock",
        .unit => "what the rate NUMBER means: Hz (free-running), ticks per step, or rows per step",
        .dir => "which way the scan walks: forward, reverse, ping-pong, or random inside the loop",
        .len => std.fmt.bufPrint(buf, "how many steps this table has ({d}) - 0 disables it entirely", .{
            c.len,
        }) catch "the table's length",
        .loop_a => "where the loop starts - put it on the LAST step for a one-shot",
        .loop_b => "where the loop ends; 00 means the last step of the table",
    };
}

fn describeStep(p: *const Patch, ed: *const Editor, buf: []u8) []const u8 {
    const c = p.clockAt(ed.tab);
    if (ed.row >= c.len)
        return "the APPEND row: type a value or nudge it and the step is born";
    switch (ed.tab) {
        .morph => {
            const s = p.morph_steps[ed.row];
            if (ed.col == 0) return "hold, set the morph, or add to it every step (a sweep)";
            return switch (s.mode) {
                .hold => "a HOLD: the morph stays where the table left it (the knob seeded it at note-on)",
                .absolute => std.fmt.bufPrint(buf, "set the morph to {d}%% of the frame axis", .{s.value}) catch "a position",
                .delta => std.fmt.bufPrint(buf, "add {d}%% to the morph every step - the sweep IT cannot make", .{s.value}) catch "a sweep",
            };
        },
        .pitch => {
            const s = p.pitch_steps[ed.row];
            if (ed.col == 0) return "how this step reads: semitones, an absolute note, cents, or a glide to";
            return switch (s.mode) {
                .rel_semitone => std.fmt.bufPrint(buf, "{d} semitones off the played note", .{s.value}) catch "semitones",
                .abs_note => std.fmt.bufPrint(buf, "play IT note {d} instead of the one in the pattern", .{s.value}) catch "an absolute note",
                .detune_cents => std.fmt.bufPrint(buf, "{d} cents off the played note", .{s.value}) catch "cents",
                .glide_to => std.fmt.bufPrint(buf, "slide to {d} semitones across THIS step's own duration", .{s.value}) catch "a glide",
            };
        },
    }
}

// ------------------------------------------------------------------ tests

const t = std.testing;

test "duskedit: the fields round-trip through value/store on their rails" {
    var p = dusk.defaultPatch();
    store(&p, .sample, 7);
    try t.expectEqual(@as(i32, 7), value(&p, .sample));
    store(&p, .frame_len, 99999); // clamped onto the rail
    try t.expectEqual(@as(i32, dusk.FRAME_LEN_MAX), value(&p, .frame_len));
    store(&p, .morph, 50);
    try t.expectApproxEqAbs(@as(f32, 0.5), p.morph, 1e-6);
    try t.expectEqual(@as(i32, 50), value(&p, .morph));
    store(&p, .amp, 200);
    try t.expectEqual(@as(i32, dusk.AMP_MAX), value(&p, .amp));
    store(&p, .alias, 1);
    try t.expectEqual(dusk.Alias.raw, p.alias);
    try t.expectEqual(@as(i32, 1), value(&p, .alias));
}

test "duskedit: the ADSR digits write ONE nibble each, drawn contiguous" {
    var p = dusk.defaultPatch();
    try t.expectEqual(@as(u16, 0x00F6), p.adsr);
    store(&p, .atk, 0x2);
    store(&p, .dec, 0x8);
    store(&p, .sus, 0xC);
    store(&p, .rel, 0x9);
    try t.expectEqual(@as(u16, 0x28C9), p.adsr);
    try t.expectEqual(@as(i32, 0x2), value(&p, .atk));
    try t.expectEqual(@as(i32, 0x9), value(&p, .rel));
}

test "duskedit: sample and frame_len are STRUCTURAL, the knobs are live" {
    try t.expect(structural(.sample));
    try t.expect(structural(.frame_len));
    try t.expect(!structural(.morph));
    try t.expect(!structural(.atk));
    try t.expect(!structural(.amp));
    try t.expect(!structural(.alias)); // the mips are always built; raw is a read switch
}

test "duskedit: the strip clamps at VOICE and the selector sits past MACRO" {
    var p = dusk.defaultPatch();
    var ed = Editor{ .zone = .strip, .face = .voice };
    try t.expect(!moveHoriz(&ed, &p, -1)); // LEFT off VOICE leaves for the rack
    try t.expect(moveHoriz(&ed, &p, 1));
    try t.expectEqual(Face.tables, ed.face);
    ed.face = .macro;
    try t.expect(moveHoriz(&ed, &p, 1)); // one RIGHT past the last face...
    try t.expectEqual(Zone.syn, ed.zone); // ... is the SLOT SELECTOR
    try t.expect(moveHoriz(&ed, &p, -1));
    try t.expectEqual(Zone.strip, ed.zone);
    try t.expectEqual(Face.macro, ed.face);
}

test "duskedit: the grid walks by row and the ADSR digits stay in their band" {
    var p = dusk.defaultPatch();
    var ed = Editor{};
    ed.cur = indexOf(.sample);
    try t.expect(moveVert(&ed, &p, 1));
    try t.expectEqual(Field.atk, slotOf(ed.cur).f); // col 0 keeps col 0
    try t.expect(moveHoriz(&ed, &p, 1));
    try t.expectEqual(Field.dec, slotOf(ed.cur).f);
    try t.expect(moveVert(&ed, &p, -1));
    try t.expectEqual(Field.sample, slotOf(ed.cur).f); // nearest col wins
    ed.cur = indexOf(.name);
    try t.expect(moveVert(&ed, &p, -1));
    try t.expectEqual(Zone.strip, ed.zone); // UP off row 0: the strip
}

test "duskedit: the TABLES face walks head, steps, and across tables" {
    var p = dusk.defaultPatch();
    var ed = Editor{ .zone = .strip, .face = .tables };
    // DOWN from the strip lands on the HEAD grid (XIII.b's shape)
    try t.expect(moveVert(&ed, &p, 1));
    try t.expectEqual(Zone.head, ed.zone);
    try t.expectEqual(@as(u8, 0), ed.head_row);
    // through the 2-row head onto the steps
    try t.expect(moveVert(&ed, &p, 1));
    try t.expect(moveVert(&ed, &p, 1));
    try t.expectEqual(Zone.fields, ed.zone); // the steps area
    try t.expectEqual(@as(u8, 0), ed.row);
    // UP from step 0 climbs back into the head's last row
    try t.expect(moveVert(&ed, &p, -1));
    try t.expectEqual(Zone.head, ed.zone);
    try t.expectEqual(HEAD_ROWS - 1, ed.head_row);
    // RIGHT off the head's edge crosses to the PITCH table
    ed.head_col = HEAD_COLS - 1;
    try t.expect(moveHoriz(&ed, &p, 1));
    try t.expectEqual(Table.pitch, ed.tab);
    try t.expectEqual(@as(u8, 0), ed.head_col);
    // the last table's right edge HOLDS; LEFT walks back
    ed.head_col = HEAD_COLS - 1;
    try t.expect(moveHoriz(&ed, &p, 1));
    try t.expectEqual(Table.pitch, ed.tab);
    ed.head_col = 0;
    try t.expect(moveHoriz(&ed, &p, -1));
    try t.expectEqual(Table.morph, ed.tab);
    // LEFT off MORPH's edge leaves for the rack
    ed.head_col = 0;
    try t.expect(!moveHoriz(&ed, &p, -1));
}

test "duskedit: typing on the append row BIRTHS the step (s80's rule)" {
    var p = dusk.defaultPatch();
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .tables, .zone = .fields, .tab = .morph, .row = 0, .col = 1 };
    // the table is empty: row 0 IS the append row; typing '5' grows it
    const act = key(&ed, &p, &out, '5');
    try t.expect(act == .write);
    try t.expectEqual(@as(u8, 1), out.morph_clock.len);
    try t.expectEqual(dusk.MorphMode.absolute, out.morph_steps[0].mode); // a value wants a mode
    try t.expectEqual(@as(i8, 5), out.morph_steps[0].value);
    // an unusable key on the append row takes the growth back
    p = out;
    ed.row = 1;
    const dead = key(&ed, &p, &out, 'x');
    try t.expect(dead == .pass);
    try t.expectEqual(@as(u8, 1), out.morph_clock.len);
}

test "duskedit: the pitch column speaks DUST's dialect and rails" {
    var p = dusk.defaultPatch();
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .tables, .zone = .fields, .tab = .pitch, .row = 0, .col = 0 };
    // mode digit 3 = glide_to
    _ = key(&ed, &p, &out, '3');
    try t.expectEqual(dusk.PitchMode.glide_to, out.pitch_steps[0].mode);
    p = out;
    ed.col = 1;
    _ = key(&ed, &p, &out, '9');
    p = out;
    _ = key(&ed, &p, &out, '9'); // 99 > the semitone rail: clamped to 96
    try t.expectEqual(@as(i16, 96), out.pitch_steps[0].value);
    // '-' flips the sign in place
    p = out;
    _ = key(&ed, &p, &out, '-');
    try t.expectEqual(@as(i16, -96), out.pitch_steps[0].value);
}

test "duskedit: the head edits clocks - and the unit converts, not reinterprets" {
    var p = dusk.defaultPatch();
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .tables, .zone = .head, .tab = .morph, .head_row = 0, .head_col = 1 };
    p.morph_clock.rate = 50.0; // 50 Hz
    _ = key(&ed, &p, &out, '1'); // unit -> per_tick
    try t.expectEqual(dusk.RateMode.per_tick, out.morph_clock.rate_mode);
    // 50 Hz at the nominal 50 Hz tick = 1 tick per step: the SPEED held
    try t.expectApproxEqAbs(@as(f32, 1.0), out.morph_clock.rate, 1e-5);
    // len types hex and clamps to the table's capacity
    ed.head_row = 1;
    ed.head_col = 0;
    _ = key(&ed, &p, &out, 'f');
    try t.expectEqual(@as(u8, 0xF), out.morph_clock.len);
}

test "duskedit: insert keeps the loop pointing at its step, delete pulls back" {
    var p = dusk.defaultPatch();
    p.morph_clock = .{ .len = 3, .loop_start = 1, .loop_end = 2 };
    p.morph_steps[0] = .{ .mode = .absolute, .value = 10 };
    p.morph_steps[1] = .{ .mode = .absolute, .value = 20 };
    p.morph_steps[2] = .{ .mode = .absolute, .value = 30 };
    insertStep(&p, .morph, 1);
    try t.expectEqual(@as(u8, 4), p.morph_clock.len);
    try t.expectEqual(@as(i8, 10), p.morph_steps[0].value);
    try t.expectEqual(dusk.MorphMode.hold, p.morph_steps[1].mode); // the newborn
    try t.expectEqual(@as(i8, 20), p.morph_steps[2].value);
    try t.expectEqual(@as(u8, 2), p.morph_clock.loop_start); // followed its step
    try t.expectEqual(@as(u8, 3), p.morph_clock.loop_end);
    deleteStep(&p, .morph, 1);
    try t.expectEqual(@as(u8, 3), p.morph_clock.len);
    try t.expectEqual(@as(i8, 20), p.morph_steps[1].value);
    try t.expectEqual(@as(u8, 1), p.morph_clock.loop_start);
}

test "duskedit: nudge births on the dots row and cycles the mode column" {
    var p = dusk.defaultPatch();
    var out = dusk.defaultPatch();
    var ed = Editor{ .face = .tables, .zone = .fields, .tab = .morph, .row = 0, .col = 1 };
    const act = nudge(&ed, &p, &out, 1, false);
    try t.expect(act == .write);
    try t.expectEqual(@as(u8, 1), out.morph_clock.len); // born
    try t.expectEqual(@as(i8, 1), out.morph_steps[0].value);
    try t.expectEqual(dusk.MorphMode.absolute, out.morph_steps[0].mode);
    p = out;
    ed.col = 0;
    _ = nudge(&ed, &p, &out, 1, false); // absolute -> delta
    try t.expectEqual(dusk.MorphMode.delta, out.morph_steps[0].mode);
}
