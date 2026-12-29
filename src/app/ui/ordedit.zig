//! SONG SCREEN CORE — the order list and the channel table, as a pure
//! movy-free reducer in the patedit/smpedit mold: the cursor lives with
//! the caller, effects come back as VALUES, and the unit tests run from
//! the player test root with no terminal anywhere near them.
//!
//! THE SHAPE (session 24):
//!
//! - TWO PANELS, ONE CURSOR. The order list is one editable column; the
//!   channel table is three (VOL, PAN, MUTE). LEFT/RIGHT walk the fields
//!   and CROSS THE SEAM between the panels — the SPLIT idiom, so there
//!   is no focus key and no second cursor to keep track of. Each panel
//!   remembers its own row, so coming back lands where you left.
//! - THE CHANNEL TABLE IS AS LONG AS THE SONG IS WIDE. IT needs a 2x32
//!   panning grid because IT has 64 channels; we draw the columns the
//!   GRID draws (`hud.State.colChan`), which is four-to-sixteen rows in
//!   a real duet. The SID columns are on it too, but as one READ-ONLY
//!   row per chip: `chan_pan`/`chan_vol` do nothing for a SID voice, and
//!   the chip's pan belongs to the rig on the cockpit. So the walk here
//!   covers the PCM columns and stops — *you can only edit what you can
//!   see*, and its converse.
//! - SHIFT-ENTRY, the IT way: a digit shifts the value left and inserts
//!   low, and an overflow restarts from that digit. No pending state, no
//!   commit step — which is also what lets undo fold a whole typed
//!   number into ONE step through the cursor fingerprint alone.
//! - IT'S OWN LETTERS where IT has them: `+` and `-` are the skip and
//!   end marks (NOT increment/decrement — that is what Shift+arrows are
//!   for), and L/M/R/S set a channel hard left, middle, right, surround.
//!
//! Structural ops (INSERT/DELETE) are values here too; main.zig applies
//! them through `itf.Module.insertOrder`/`deleteOrder`, which never move
//! the buffer — see format.zig ORDERS_CAP for why that means the
//! transport can keep running underneath.

const std = @import("std");

/// The two marks that are not pattern numbers.
pub const SKIP: u8 = 0xFE; // +++ — this position plays nothing
pub const END: u8 = 0xFF; // --- — the song ends here
/// The highest pattern number an entry can name (the two marks own the
/// top of the byte).
pub const MAX_PATTERN: u8 = 0xFD;

pub const VOL_MAX: u8 = 64;
pub const PAN_MAX: u8 = 64;
pub const PAN_SURROUND: u8 = 100; // IT's own value, and not on the 0..64 line
pub const PAN_MUTE_BIT: u8 = 0x80;

pub const Panel = enum { orders, channels };
pub const ChanField = enum { vol, pan, mute };

/// What the cursor is standing on. Both rows are remembered so crossing
/// the seam and coming back is a no-op, not a jump to row 0.
pub const Cursor = struct {
    panel: Panel = .orders,
    order: usize = 0, // row in the order list
    col: usize = 0, // row in the channel table (a live PCM column)
    field: ChanField = .vol,
    /// THE STRIP'S RULER (s169, m64): UP past ORD 00 lands on the density
    /// strip's channel numbers — only while the strip is cut short — and
    /// LEFT/RIGHT there scroll it; DOWN goes back to the list.
    on_ruler: bool = false,
    /// The first rig column the strip draws (0 = from the first).
    strip_off: usize = 0,
};

/// What the page can offer right now. `n_pcm` is the editable height of
/// the channel table; `has_channels` is false when the terminal is too
/// narrow to draw that panel at all, and then the cursor cannot reach
/// it (the `widgets.Form.hidden` rule, one panel up).
pub const Ctx = struct {
    n_orders: usize = 0,
    n_pcm: usize = 0,
    /// The SID chip rows UNDER the PCM ones (s61). They are part of the
    /// same table and the same cursor walk — a chip's stereo place is
    /// editable right here, where you are looking at the mix, and not
    /// only on the cockpit. What they do NOT have is a volume or a mute:
    /// `chan_vol`/`chan_pan` mean nothing to a SID voice, so a chip row
    /// offers the PAN field alone and the walk skips the other two.
    n_chips: usize = 0,
    has_channels: bool = true,
    /// Room for one more order position (the list is under its cap).
    can_grow: bool = true,
    /// The lowest pattern the order list does not place yet — what
    /// SHIFT+N inserts. IT calls it "insert next pattern"; the caller
    /// works it out because the reducer has no patterns to count.
    /// null = every one of the song's pattern numbers is already placed
    /// (M27: there are 254 of them, so this is a refusal, not a MAKE —
    /// there is nothing left to make).
    next_unused: ?u8 = null,
    /// The key that plays from the order under the cursor, for the hint line.
    from_here: []const u8 = "",
    /// The lowest one that is unplaced AND empty: where DUPLICATE AS NEW puts
    /// its copy. null = every number is placed or holds notes.
    next_empty: ?u8 = null,
    /// The highest pattern number this song HAS (M27: `$FD`, the
    /// orderlist byte's own rail below `+++`/`---`). Typing stops there
    /// because a higher number is not a pattern at all — but every
    /// number up to it exists and is editable, so nothing about typing
    /// one depends on somebody having created it first.
    max_pattern: u8 = MAX_PATTERN,
    /// How far the density strip can scroll: the first column it may
    /// start at so that the LAST one is on screen. 0 = every column fits,
    /// and then there is no ruler stop at all.
    strip_max_off: usize = 0,
    /// ... and how many columns the rig has (the ruler's hint names the
    /// ones on screen: `CH 09-27 of 36`).
    strip_cols: usize = 0,
};

pub const Key = union(enum) {
    up,
    down,
    left,
    right,
    page_up,
    page_down,
    home,
    end,
    enter,
    /// 'n' — another one of THIS position (the repeat-a-section move).
    insert,
    /// 'N' — a position holding the first pattern nothing places yet
    /// (IT's "insert next pattern": start a new section).
    insert_new,
    /// '^D' — DUPLICATE AS NEW: a copy of THIS pattern under a number of its
    /// own, after this position (a variation of what you hear here).
    duplicate,
    delete,
    char: u8,
    /// Shift+arrows: +-1 sideways, +-10 vertically, on whatever number
    /// the cursor is standing on (the form kit's own convention).
    adjust: i16,
};

pub const Action = union(enum) {
    /// Not ours — let the keymap see it.
    pass,
    /// Cursor moved, or nothing to report.
    moved,
    /// Write one order position.
    set_order: struct { idx: usize, val: u8 },
    /// Push a position in at `idx`, sliding the tail down.
    insert_order: struct { idx: usize, val: u8 },
    /// Pattern `from` once more as pattern `to`, and a position at `idx`
    /// that plays it.
    duplicate: struct { idx: usize, from: u8, to: u8 },
    /// Nothing changes, and why.
    refuse: []const u8,
    /// Pull the position at `idx` out.
    delete_order: usize,
    /// Write one channel field. `col` is a live PCM COLUMN; pan carries
    /// IT's own encoding (0..64, or PAN_SURROUND), mute is 0 or 1.
    set_chan: struct { col: usize, field: ChanField, val: u8 },
    /// ENTER on the order list: show that position's pattern.
    show_pattern: usize,
    /// A CHIP's stereo place (s61). `chip` is the row's own index into
    /// the LIVE chips, in rig order. Two shapes, because the ring the
    /// cockpit's switch walks lives with the rig and not in here: a STEP
    /// asks the caller to walk it (the same `stepChipPan` the cockpit
    /// calls, so there is one implementation of what a "stop" is), and a
    /// SET names the place outright, which is what L/M/R mean.
    set_chip_pan: struct { chip: usize, how: ChipPan },
};

pub const ChipPan = union(enum) {
    step: struct { dir: i8, coarse: bool },
    set: i8,
};

// ------------------------------------------------------------- the walk

/// Every row of the channel table: the PCM columns, then the chips.
pub fn chanRows(ctx: Ctx) usize {
    return ctx.n_pcm + ctx.n_chips;
}

/// Is the cursor standing on a chip row? Its `col` runs past the PCM
/// columns into the SID footer, and a chip has ONE editable field.
pub fn onChip(cur: Cursor, ctx: Ctx) bool {
    return cur.panel == .channels and cur.col >= ctx.n_pcm and cur.col < chanRows(ctx);
}

/// The fields LEFT/RIGHT walk, in order: the order list's single column,
/// then the channel table's three. The seam is just the boundary between
/// index 0 and index 1 — which is the whole trick, and why crossing it
/// needs no key of its own.
fn fieldIndex(cur: Cursor) usize {
    return switch (cur.panel) {
        .orders => 0,
        .channels => 1 + @intFromEnum(cur.field),
    };
}

fn setFieldIndex(cur: *Cursor, idx: usize, ctx: Ctx) void {
    if (idx == 0 or !ctx.has_channels or chanRows(ctx) == 0) {
        cur.panel = .orders;
        return;
    }
    cur.panel = .channels;
    cur.field = @enumFromInt(@min(idx - 1, 2));
    if (onChip(cur.*, ctx)) cur.field = .pan; // a chip has no other
}

fn lastFieldIndex(cur: Cursor, ctx: Ctx) usize {
    if (!ctx.has_channels or chanRows(ctx) == 0) return 0;
    return if (onChip(cur, ctx)) 2 else 3; // 2 = pan, the chip's only one
}

/// Rows in the panel the cursor is in (its vertical extent).
fn rowsOf(cur: Cursor, ctx: Ctx) usize {
    return switch (cur.panel) {
        .orders => ctx.n_orders,
        .channels => chanRows(ctx),
    };
}

fn rowOf(cur: Cursor) usize {
    return switch (cur.panel) {
        .orders => cur.order,
        .channels => cur.col,
    };
}

fn setRow(cur: *Cursor, row: usize) void {
    switch (cur.panel) {
        .orders => cur.order = row,
        .channels => cur.col = row,
    }
}

/// The ruler's keys: LEFT/RIGHT scroll the strip a column, HOME/END to
/// either end, DOWN back to ORD 00. Nothing here edits, so the order
/// list's letters and digits are swallowed rather than landing on a
/// position the cursor is not on; other characters (? and friends) pass.
fn rulerKey(cur: *Cursor, ctx: Ctx, k: Key) Action {
    switch (k) {
        .left => cur.strip_off -|= 1,
        .right => cur.strip_off = @min(cur.strip_off + 1, ctx.strip_max_off),
        .home => cur.strip_off = 0,
        .end => cur.strip_off = ctx.strip_max_off,
        .down, .page_down => cur.on_ruler = false,
        .char => |ch| if (hexDigit(ch) == null and ch != '+' and ch != '-') return .pass,
        else => {},
    }
    return .moved;
}

/// Put the cursor back inside whatever the page currently offers — the
/// list shrank, a chip parked, the window narrowed.
pub fn clamp(cur: *Cursor, ctx: Ctx) void {
    // the window widened until every column fits: nothing to scroll
    cur.strip_off = @min(cur.strip_off, ctx.strip_max_off);
    if (ctx.strip_max_off == 0 or cur.panel != .orders) cur.on_ruler = false;
    const rows = chanRows(ctx);
    if (cur.panel == .channels and (!ctx.has_channels or rows == 0))
        cur.panel = .orders;
    if (ctx.n_orders > 0) cur.order = @min(cur.order, ctx.n_orders - 1);
    if (rows > 0) cur.col = @min(cur.col, rows - 1) else cur.col = 0;
    // a chip parked (or a module dropped) under a cursor that was on a
    // chip row leaves it on a PCM one — and the field has to be legal
    // for whichever kind of row it landed on
    if (onChip(cur.*, ctx)) cur.field = .pan;
}

// ------------------------------------------------------------ shift-entry

/// One digit into a DECIMAL field, the IT way: shift left, insert low,
/// and restart from this digit when that would overflow the field's
/// ceiling. `cur` values that are not on the numeric line (an order
/// mark) start fresh, because 254 has no digits to shift.
///
/// This one is for QUANTITIES — channel volume, a transpose in
/// semitones. Addresses (pattern numbers, positions) type through
/// `typeHexDigit` since s48, because that is the base they are SHOWN
/// in and a field you cannot type back what you read is a bug.
pub fn typeDigit(cur: u8, d: u8, max: u8) u8 {
    return typeInBase(cur, d, max, 10);
}

/// The same shift-entry in BASE 16 (s48): `1` then `f` is `1F`. Digits
/// are 0-9 and a-f, so a caller must widen its own alphabet to match —
/// see `hexDigit`.
pub fn typeHexDigit(cur: u8, d: u8, max: u8) u8 {
    return typeInBase(cur, d, max, 16);
}

fn typeInBase(cur: u8, d: u8, max: u8, base: u32) u8 {
    const from: u32 = if (cur > max) 0 else cur;
    const v = from * base + d;
    return if (v > max) @min(d, max) else @intCast(v);
}

/// A typed character as a hex digit, or null when it is not one. The
/// one place the a-f alphabet is decided, so every hex field agrees.
pub fn hexDigit(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

/// Shift+arrow on a number: clamped, never wrapping.
pub fn nudge(cur: u8, delta: i16, max: u8) u8 {
    const v = @as(i32, cur) + delta;
    return @intCast(std.math.clamp(v, 0, @as(i32, max)));
}

// ------------------------------------------------------------------ key

/// The one router. `orders` and the two channel arrays are read-only
/// here — the reducer needs the CURRENT value to shift a digit into it,
/// and hands back the new one as a value for the caller to store and
/// record.
pub fn key(
    cur: *Cursor,
    ctx: Ctx,
    k: Key,
    orders: []const u8,
    chan_vol: []const u8,
    chan_pan: []const u8,
) Action {
    if (cur.on_ruler) return rulerKey(cur, ctx, k);
    // UP past the first order steps onto the strip's ruler — when there
    // is anything to scroll to
    if (k == .up and cur.panel == .orders and cur.order == 0 and ctx.strip_max_off > 0) {
        cur.on_ruler = true;
        return .moved;
    }
    switch (k) {
        .left, .right => {
            const idx = fieldIndex(cur.*);
            const last = lastFieldIndex(cur.*, ctx);
            if (k == .left) {
                // a chip row has one field, so LEFT off it crosses the
                // seam rather than walking to a VOL that is not there
                if (onChip(cur.*, ctx)) {
                    setFieldIndex(cur, 0, ctx);
                } else if (idx > 0) setFieldIndex(cur, idx - 1, ctx);
            } else {
                if (idx < last) setFieldIndex(cur, idx + 1, ctx);
            }
            return .moved;
        },
        .up, .down, .page_up, .page_down, .home, .end => {
            const n = rowsOf(cur.*, ctx);
            if (n == 0) return .moved;
            const row = rowOf(cur.*);
            const next: usize = switch (k) {
                .up => row -| 1,
                .down => @min(row + 1, n - 1),
                .page_up => row -| 16,
                .page_down => @min(row + 16, n - 1),
                .home => 0,
                else => n - 1,
            };
            setRow(cur, next);
            // crossing into the SID footer with the cursor on VOL or
            // MUTE lands it on the one field a chip has
            if (onChip(cur.*, ctx)) cur.field = .pan;
            return .moved;
        },
        .insert, .insert_new => {
            if (cur.panel != .orders or !ctx.can_grow) return .moved;
            if (k == .insert) {
                // "another one of these": the copy lands ON the cursor
                // and pushes the original down, so pressing 'n' twice on
                // a chorus gives you three of it without moving
                const val: u8 = if (cur.order < orders.len) orders[cur.order] else SKIP;
                return .{ .insert_order = .{ .idx = cur.order, .val = val } };
            }
            // "a new section" goes AFTER and takes the cursor with it —
            // you are extending the arrangement, so three presses build
            // 00 01 02 03 and not 03 02 01 00.
            //
            // ... EXCEPT on the END mark, where "after" is past the end
            // of the song and the new section would never play. There
            // it lands ON the mark and pushes it down, which is what
            // "add a section here" means when you are standing on the
            // line that says the song stops.
            const on_end = cur.order < orders.len and orders[cur.order] == END;
            const at = if (on_end) cur.order else @min(cur.order + 1, ctx.n_orders);
            // M27: `N` places the lowest pattern number nothing places
            // yet. It never CREATES — the number was always there — and
            // with all 254 placed there is simply nothing left to add.
            const val = ctx.next_unused orelse return .moved;
            cur.order = at;
            return .{ .insert_order = .{ .idx = at, .val = val } };
        },
        .duplicate => {
            if (cur.panel != .orders) return .pass;
            const from: u8 = if (cur.order < orders.len) orders[cur.order] else END;
            if (from == SKIP) return .{ .refuse = "+++ plays nothing - DUPLICATE AS NEW needs a pattern" };
            if (from == END) return .{ .refuse = "--- is the end of the song - DUPLICATE AS NEW needs a pattern" };
            if (from > ctx.max_pattern) return .{ .refuse = "that pattern does not exist - nothing to duplicate" };
            if (!ctx.can_grow) return .{ .refuse = "the order list is full (256 positions) - nothing was duplicated" };
            const to = ctx.next_empty orelse
                return .{ .refuse = "no empty pattern left - nothing was duplicated" };
            cur.order += 1; // it goes with the new one, as 'N' does
            return .{ .duplicate = .{ .idx = cur.order, .from = from, .to = to } };
        },
        .delete => {
            if (cur.panel != .orders or ctx.n_orders <= 1) return .moved;
            return .{ .delete_order = cur.order };
        },
        .enter => switch (cur.panel) {
            .orders => return .{ .show_pattern = cur.order },
            .channels => {
                // ENTER on a chip walks its stereo ring forward — the
                // cockpit switch's own gesture, on the cockpit's own
                // stops
                if (onChip(cur.*, ctx)) return .{ .set_chip_pan = .{
                    .chip = cur.col - ctx.n_pcm,
                    .how = .{ .step = .{ .dir = 1, .coarse = true } },
                } };
                if (cur.field != .mute) return .pass; // F7 and friends
                const chan = cur.col;
                const now: u8 = if (chan < chan_pan.len) chan_pan[chan] else 0;
                return .{ .set_chan = .{
                    .col = chan,
                    .field = .mute,
                    .val = if (now & PAN_MUTE_BIT != 0) 0 else 1,
                } };
            },
        },
        .adjust => |d| return adjustAt(cur.*, ctx, d, orders, chan_vol, chan_pan),
        .char => |ch| return charAt(cur.*, ctx, ch, orders, chan_vol, chan_pan),
    }
}

fn adjustAt(
    cur: Cursor,
    ctx: Ctx,
    delta: i16,
    orders: []const u8,
    chan_vol: []const u8,
    chan_pan: []const u8,
) Action {
    switch (cur.panel) {
        .orders => {
            if (cur.order >= ctx.n_orders or cur.order >= orders.len) return .moved;
            const now = orders[cur.order];
            // the marks are not on the number line: a nudge off one
            // starts at pattern 00 rather than at 253
            const base: u8 = if (now > ctx.max_pattern) 0 else now;
            return .{ .set_order = .{
                .idx = cur.order,
                .val = nudge(base, delta, ctx.max_pattern),
            } };
        },
        .channels => {
            // a chip: FINE is +-5 of stereo width, COARSE a whole stop —
            // the cockpit's split, in the units a stereo field is read in
            if (onChip(cur, ctx)) return .{ .set_chip_pan = .{
                .chip = cur.col - ctx.n_pcm,
                .how = .{ .step = .{
                    .dir = if (delta >= 0) 1 else -1,
                    .coarse = @abs(delta) >= 10,
                } },
            } };
            if (cur.col >= ctx.n_pcm) return .moved;
            const chan = cur.col;
            switch (cur.field) {
                .vol => {
                    const now: u8 = if (chan < chan_vol.len) chan_vol[chan] else 0;
                    return .{ .set_chan = .{
                        .col = chan,
                        .field = .vol,
                        .val = nudge(@min(now, VOL_MAX), delta, VOL_MAX),
                    } };
                },
                .pan => {
                    const raw: u8 = if (chan < chan_pan.len) chan_pan[chan] else 0;
                    const now = raw & 0x7F;
                    // nudging off SURROUND rejoins the line at centre,
                    // which is where surround sounds like it already is
                    const base: u8 = if (now > PAN_MAX) PAN_MAX / 2 else now;
                    return .{ .set_chan = .{
                        .col = chan,
                        .field = .pan,
                        .val = nudge(base, delta, PAN_MAX),
                    } };
                },
                .mute => {
                    const raw: u8 = if (chan < chan_pan.len) chan_pan[chan] else 0;
                    const on = raw & PAN_MUTE_BIT != 0;
                    return .{ .set_chan = .{
                        .col = chan,
                        .field = .mute,
                        .val = if (delta > 0) 1 else if (delta < 0) 0 else @intFromBool(on),
                    } };
                },
            }
        },
    }
}

fn charAt(
    cur: Cursor,
    ctx: Ctx,
    ch: u8,
    orders: []const u8,
    chan_vol: []const u8,
    chan_pan: []const u8,
) Action {
    const digit: ?u8 = if (ch >= '0' and ch <= '9') ch - '0' else null;
    switch (cur.panel) {
        .orders => {
            if (cur.order >= ctx.n_orders or cur.order >= orders.len) return .pass;
            const now = orders[cur.order];
            // IT's own two: '+' is the SKIP mark and '-' is the END
            // mark. They are marks and not arithmetic — Shift+arrows do
            // the counting, which is why these can keep IT's meaning.
            if (ch == '+') return .{ .set_order = .{ .idx = cur.order, .val = SKIP } };
            if (ch == '-') return .{ .set_order = .{ .idx = cur.order, .val = END } };
            // a PATTERN NUMBER is an address, and addresses are hex on
            // this screen (s48) — so a-f are digits here. The panel
            // spends no letters of its own ('+' and '-' are the marks),
            // and the channel panel's L/M/R/S live on the other side of
            // this switch, so the two alphabets never meet.
            const d = hexDigit(ch) orelse return .pass;
            return .{ .set_order = .{
                .idx = cur.order,
                .val = typeHexDigit(now, d, ctx.max_pattern),
            } };
        },
        .channels => {
            // L/M/R put a CHIP somewhere too — the same three letters,
            // on the rig's own -100..100 line. There is no surround for
            // a SID: two chips in a room is the whole stereo field it
            // has, and 'S' would name a place it cannot stand in.
            if (onChip(cur, ctx)) {
                const at: ?i8 = switch (std.ascii.toLower(ch)) {
                    'l' => -100,
                    'm' => 0,
                    'r' => 100,
                    else => null,
                };
                if (at) |v| return .{ .set_chip_pan = .{
                    .chip = cur.col - ctx.n_pcm,
                    .how = .{ .set = v },
                } };
                return .pass;
            }
            if (cur.col >= ctx.n_pcm) return .pass;
            const chan = cur.col;
            const raw: u8 = if (chan < chan_pan.len) chan_pan[chan] else 0;
            // L/M/R/S reach the PAN column from anywhere in the table:
            // they are the gesture "put this channel THERE", and having
            // to walk to the right field first would be one step of
            // ceremony per channel across a whole mix (IT's own keys)
            const hard: ?u8 = switch (std.ascii.toLower(ch)) {
                'l' => 0,
                'm' => PAN_MAX / 2,
                'r' => PAN_MAX,
                's' => PAN_SURROUND,
                else => null,
            };
            if (hard) |v|
                return .{ .set_chan = .{ .col = chan, .field = .pan, .val = v } };

            const d = digit orelse return .pass;
            switch (cur.field) {
                .vol => {
                    const now: u8 = if (chan < chan_vol.len) chan_vol[chan] else 0;
                    return .{ .set_chan = .{
                        .col = chan,
                        .field = .vol,
                        .val = typeDigit(now, d, VOL_MAX),
                    } };
                },
                .pan => return .{ .set_chan = .{
                    .col = chan,
                    .field = .pan,
                    .val = typeDigit(raw & 0x7F, d, PAN_MAX),
                } },
                .mute => return .{ .set_chan = .{
                    .col = chan,
                    .field = .mute,
                    .val = @intFromBool(d != 0),
                } },
            }
        },
    }
}

// --------------------------------------------------------------- display

/// One order entry as the list prints it.
pub fn orderText(v: u8, out: *[4]u8) []const u8 {
    return switch (v) {
        SKIP => "+++",
        END => "---",
        else => std.fmt.bufPrint(out, "{X:0>2}", .{v}) catch "??",
    };
}

/// A pan byte as the table prints it: "L 32", "  C ", "R 48", "SRND".
/// Four columns wide, because the number IS the label — the same move
/// the cockpit's chip pan makes.
pub fn panText(raw: u8, out: *[5]u8) []const u8 {
    const v = raw & 0x7F;
    if (v == PAN_SURROUND) return "SRND";
    const c = PAN_MAX / 2;
    if (v == c) return "  C ";
    if (v > PAN_MAX) return " ?? ";
    return std.fmt.bufPrint(out, "{c}{d: >3}", .{
        @as(u8, if (v < c) 'L' else 'R'),
        if (v < c) c - v else v - c,
    }) catch " ?? ";
}

pub fn fieldLabel(f: ChanField) []const u8 {
    return switch (f) {
        .vol => "VOL",
        .pan => "PAN",
        .mute => "MUTE",
    };
}

/// What the field under the cursor does, in one line that FITS. The song
/// screen is where a first-time user meets "+++" and "---", and three
/// glyphs cannot carry either of them — but a line that runs off the
/// right edge explains nothing either, so each one has a short twin for
/// an 80-column window.
pub fn hint(cur: Cursor, ctx: Ctx, w: usize, buf: []u8) []const u8 {
    const wide = w >= 100;
    if (cur.on_ruler) {
        // the columns on screen: the rig's width less how far it scrolls
        const shown = ctx.strip_cols -| ctx.strip_max_off;
        const a = cur.strip_off + 1;
        const b = @min(cur.strip_off + shown, ctx.strip_cols);
        return if (wide)
            (std.fmt.bufPrint(buf, "CH {d:0>2}-{d:0>2} of {d}: LEFT/RIGHT scroll the map \x01 " ++
                "HOME/END to either end \x01 DOWN back to the orders", .{ a, b, ctx.strip_cols }) catch "CHANNELS")
        else
            (std.fmt.bufPrint(buf, "CH {d:0>2}-{d:0>2} of {d}: LEFT/RIGHT scroll \x01 DOWN back", .{ a, b, ctx.strip_cols }) catch "CHANNELS");
    }
    if (cur.panel == .orders) {
        // 'N' does one of two things and WHICH ONE depends on the song,
        // so the line names the one it will do right now. "N new" read
        // as a synonym for "n" the first time m64 saw it, and the whole
        // reason to have both is that they are not synonyms.
        const n_does: []const u8 = if (ctx.next_unused) |p|
            (std.fmt.bufPrint(buf[0..24], "N places {X:0>2}", .{p}) catch "N places one")
        else
            "N: all placed";
        const rest = buf[24..];
        // s61: the joins are `\x01` middots (the view swaps the glyph in)
        // and the line was RE-CUT to fit — at 120 columns the old one ran
        // three characters off the right edge and lost "…from here"
        return if (wide)
            (std.fmt.bufPrint(rest, "0-F pattern \x01 '+' skip \x01 '-' end \x01 n repeat \x01 {s} \x01 " ++
                "DEL delete \x01 {s} from here \x01 ^P ALL", .{ n_does, ctx.from_here }) catch
                "0-F pattern \x01 ^P ALL")
        else
            (std.fmt.bufPrint(rest, "0-F pattern  '+' skip  '-' end  n repeat  {s}  DEL  ^P ALL", .{n_does}) catch
                "0-F pattern  ^P ALL");
    }
    // a CHIP row has one field and its own units — say the gesture, and
    // say the one thing this row still cannot do, in plain words
    if (onChip(cur, ctx))
        return if (wide)
            "SID CHIP PAN: SHIFT+arrows 5 / a step \x01 L M R left centre right \x01 ENTER next stop \x01 ^P ALL"
        else
            "SID CHIP PAN: SHIFT+arrows \x01 L M R \x01 ENTER next stop \x01 ^P ALL";
    return switch (cur.field) {
        .vol => if (wide)
            "CHANNEL VOL 0-64: the song's own level \x01 digits, SHIFT+arrows \x01 ^M mute \x01 ^P ALL"
        else
            "CHANNEL VOL 0-64: digits, SHIFT+arrows \x01 ^M mute \x01 ^P ALL",
        .pan => if (wide)
            "CHANNEL PAN 0-64: digits, SHIFT+arrows \x01 L M R left centre right \x01 S surround \x01 ^M mute \x01 ^P ALL"
        else
            "CHANNEL PAN 0-64: L M R left centre right \x01 S surround \x01 ^P ALL",
        .mute => if (wide)
            "CHANNEL MUTE: ENTER, or ^M from any field \x01 the notes stay as they are \x01 ^P ALL"
        else
            "CHANNEL MUTE: ENTER, or ^M from any field \x01 ^P ALL",
    };
}

// ------------------------------------------------------------------ tests

const t = std.testing;

const ORDERS = [_]u8{ 0, 2, 2, SKIP, 5, END };
var VOLS = [_]u8{ 64, 64, 48, 64 };
var PANS = [_]u8{ 32, 0, 64, 32 | PAN_MUTE_BIT };
const CTX = Ctx{ .n_orders = ORDERS.len, .n_pcm = 4 };

fn press(cur: *Cursor, k: Key) Action {
    return key(cur, CTX, k, &ORDERS, &VOLS, &PANS);
}

// THE SEAM: one cursor, two panels, and LEFT/RIGHT is the only crossing
// — the SPLIT idiom. Each panel keeps its own row.
test "song cursor: LEFT/RIGHT cross the seam, each panel keeps its row" {
    var c = Cursor{};
    _ = press(&c, .down);
    _ = press(&c, .down); // order 2
    try t.expectEqual(@as(usize, 2), c.order);
    _ = press(&c, .left); // nothing to the left of the list
    try t.expectEqual(Panel.orders, c.panel);

    _ = press(&c, .right); // ... and RIGHT is the crossing
    try t.expectEqual(Panel.channels, c.panel);
    try t.expectEqual(ChanField.vol, c.field);
    _ = press(&c, .down); // channel row 1
    _ = press(&c, .right);
    try t.expectEqual(ChanField.pan, c.field);
    _ = press(&c, .right);
    try t.expectEqual(ChanField.mute, c.field);
    _ = press(&c, .right); // the last field is the last field
    try t.expectEqual(ChanField.mute, c.field);

    _ = press(&c, .left);
    _ = press(&c, .left);
    _ = press(&c, .left); // back over the seam
    try t.expectEqual(Panel.orders, c.panel);
    try t.expectEqual(@as(usize, 2), c.order); // ... where we left it
    _ = press(&c, .right);
    try t.expectEqual(@as(usize, 1), c.col); // ... and so is the other
}

// A panel that is not DRAWN is not there: the cursor cannot cross into
// the channel table on a terminal too narrow to show it.
test "song cursor: no crossing into a panel that is not on screen" {
    var c = Cursor{};
    const narrow = Ctx{ .n_orders = ORDERS.len, .n_pcm = 4, .has_channels = false };
    _ = key(&c, narrow, .right, &ORDERS, &VOLS, &PANS);
    try t.expectEqual(Panel.orders, c.panel);
    // and a cursor already over there is pulled back
    c.panel = .channels;
    clamp(&c, narrow);
    try t.expectEqual(Panel.orders, c.panel);
}

// SHIFT-ENTRY, the IT way — and the marks are MARKS, not arithmetic.
test "order list: digits shift in, '+' skips, '-' ends" {
    var c = Cursor{};
    _ = press(&c, .down); // order 1, holding pattern 02
    // A PATTERN NUMBER IS AN ADDRESS, and addresses type in HEX (s48) —
    // the base the PAT column shows them in
    const a = press(&c, .{ .char = '5' });
    try t.expectEqual(@as(u8, 0x25), a.set_order.val); // 02 -> 25 hex
    try t.expectEqual(@as(usize, 1), a.set_order.idx);
    const b = press(&c, .{ .char = '+' });
    try t.expectEqual(SKIP, b.set_order.val);
    const d = press(&c, .{ .char = '-' });
    try t.expectEqual(END, d.set_order.val);
    // a letter is not ours: it falls through to the hotkeys
    try t.expectEqual(Action.pass, press(&c, .{ .char = 'q' }));

    // typing onto a MARK starts fresh — 254 has no digits to shift
    _ = press(&c, .down);
    _ = press(&c, .down); // order 3 = +++
    const e = press(&c, .{ .char = '7' });
    try t.expectEqual(@as(u8, 7), e.set_order.val);
    // ... and a-f are digits here now, either case. (The reducer is
    // PURE — the caller stores — so each press reads the same order
    // byte back; these are three fresh types onto the mark, not a
    // shift chain. The chain is exercised on typeHexDigit below.)
    const f1 = press(&c, .{ .char = 'f' });
    try t.expectEqual(@as(u8, 0x0F), f1.set_order.val);
    const f2 = press(&c, .{ .char = 'A' });
    try t.expectEqual(@as(u8, 0x0A), f2.set_order.val);
    // the two bases, side by side: same keys, different fields
    try t.expectEqual(@as(u8, 0x1F), typeHexDigit(1, 0xF, MAX_PATTERN));
    try t.expectEqual(@as(u8, 25), typeDigit(2, 5, MAX_PATTERN));
    // ... and an overflow restarts from the digit in either base
    try t.expectEqual(@as(u8, 9), typeDigit(200, 9, MAX_PATTERN));
    try t.expectEqual(@as(u8, 0xF), typeHexDigit(200, 0xF, MAX_PATTERN));
    // the alphabet itself, one place
    try t.expectEqual(@as(?u8, 0), hexDigit('0'));
    try t.expectEqual(@as(?u8, 15), hexDigit('f'));
    try t.expectEqual(@as(?u8, 15), hexDigit('F'));
    try t.expectEqual(@as(?u8, null), hexDigit('g'));
}

test "order list: Shift+arrows count, and they rejoin the number line" {
    var c = Cursor{};
    _ = press(&c, .down); // pattern 02
    try t.expectEqual(@as(u8, 3), press(&c, .{ .adjust = 1 }).set_order.val);
    try t.expectEqual(@as(u8, 12), press(&c, .{ .adjust = 10 }).set_order.val);
    try t.expectEqual(@as(u8, 1), press(&c, .{ .adjust = -1 }).set_order.val);
    try t.expectEqual(@as(u8, 0), press(&c, .{ .adjust = -10 }).set_order.val); // clamps
    _ = press(&c, .down);
    _ = press(&c, .down); // order 3 = +++, not a number at all
    try t.expectEqual(@as(u8, 1), press(&c, .{ .adjust = 1 }).set_order.val);
}

// 'n' is "another one of these" — the commonest arranging gesture, and
// the reason it copies rather than inserting a blank. 'N' is IT's own
// "insert next pattern": start a new section instead of repeating one.
test "order list: 'n' copies the entry, 'N' takes the next unused, DEL drops" {
    var c = Cursor{};
    _ = press(&c, .down); // order 1 = pattern 02
    const ins = press(&c, .insert);
    try t.expectEqual(@as(usize, 1), ins.insert_order.idx);
    try t.expectEqual(@as(u8, 2), ins.insert_order.val);

    // 'N' goes AFTER and takes the cursor with it: three presses extend
    // the arrangement instead of building it backwards
    var withnew = CTX;
    withnew.next_unused = 9;
    const nu = key(&c, withnew, .insert_new, &ORDERS, &VOLS, &PANS);
    try t.expectEqual(@as(u8, 9), nu.insert_order.val);
    try t.expectEqual(@as(usize, 2), nu.insert_order.idx);
    try t.expectEqual(@as(usize, 2), c.order); // ... and the cursor followed
    // ... and when every one of the song's 254 numbers is already
    // placed there is nothing left to add, so the key refuses in place
    // (M27: it never CREATED anything — the numbers were always there).
    c.order = 1;
    try t.expectEqual(Action.moved, key(&c, CTX, .insert_new, &ORDERS, &VOLS, &PANS));

    // ON THE END MARK, "after" is past the end of the song — a section
    // there would never play. It lands ON the mark and pushes it down.
    c.order = ORDERS.len - 1; // the '---'
    const at_end = key(&c, withnew, .insert_new, &ORDERS, &VOLS, &PANS);
    try t.expectEqual(ORDERS.len - 1, at_end.insert_order.idx);
    try t.expectEqual(ORDERS.len - 1, c.order);
    // 'n' is untouched: it copies whatever is under the cursor, marks
    // included, because "another one of these" has no exceptions
    c.order = ORDERS.len - 1;
    const dup_end = press(&c, .insert);
    try t.expectEqual(END, dup_end.insert_order.val);

    c.order = 1;
    try t.expectEqual(@as(usize, 1), press(&c, .delete).delete_order);

    // a full list refuses to grow rather than silently doing nothing else
    var full = CTX;
    full.can_grow = false;
    try t.expectEqual(Action.moved, key(&c, full, .insert, &ORDERS, &VOLS, &PANS));
    // and the last position never goes: an empty order list is not a song
    var one = CTX;
    one.n_orders = 1;
    c.order = 0;
    try t.expectEqual(Action.moved, key(&c, one, .delete, &ORDERS, &VOLS, &PANS));
    // INSERT/DELETE are the order list's, not the channel table's
    c.panel = .channels;
    try t.expectEqual(Action.moved, press(&c, .insert));
}

// XXXIV.5d: '^D' — a variation starts as a copy under its own number.
test "order list: '^D' takes the lowest EMPTY number, goes after, and says why it cannot" {
    var ctx = CTX;
    ctx.next_unused = 3;
    ctx.next_empty = 9; // 3 holds notes nothing plays: 'N' takes it, a copy never
    var c = Cursor{ .order = 1 };
    const d = key(&c, ctx, .duplicate, &ORDERS, &VOLS, &PANS).duplicate;
    try t.expectEqual(@as(usize, 2), d.idx);
    try t.expectEqual(@as(u8, 2), d.from);
    try t.expectEqual(@as(u8, 9), d.to);
    try t.expectEqual(@as(usize, 2), c.order); // the cursor goes with it
    // refused: the cursor stays, and the line says why
    const Say = struct { usize, bool, ?u8, []const u8 };
    for ([_]Say{
        .{ 3, true, 9, "+++ plays nothing" },
        .{ 5, true, 9, "--- is the end" },
        .{ 1, false, 9, "full" },
        .{ 1, true, null, "no empty pattern left" },
    }) |say| {
        ctx.can_grow = say[1];
        ctx.next_empty = say[2];
        c.order = say[0];
        const r = key(&c, ctx, .duplicate, &ORDERS, &VOLS, &PANS);
        try t.expect(std.mem.indexOf(u8, r.refuse, say[3]) != null);
        try t.expect(r.refuse.len <= 72);
        try t.expectEqual(say[0], c.order);
    }
    // it is the order list's key: the channel table lets it pass
    c.panel = .channels;
    try t.expectEqual(Action.pass, key(&c, ctx, .duplicate, &ORDERS, &VOLS, &PANS));
}

test "channels: digits, L/M/R/S, and the mute toggle" {
    var c = Cursor{ .panel = .channels, .field = .vol, .col = 2 }; // vol 48
    const v = press(&c, .{ .char = '6' });
    try t.expectEqual(ChanField.vol, v.set_chan.field);
    try t.expectEqual(@as(u8, 6), v.set_chan.val); // 48*10+6 overflows -> 6
    try t.expectEqual(@as(usize, 2), v.set_chan.col);

    // L/M/R/S reach PAN from any field in the row
    try t.expectEqual(@as(u8, 0), press(&c, .{ .char = 'l' }).set_chan.val);
    try t.expectEqual(@as(u8, 32), press(&c, .{ .char = 'M' }).set_chan.val);
    try t.expectEqual(@as(u8, 64), press(&c, .{ .char = 'r' }).set_chan.val);
    const s = press(&c, .{ .char = 's' });
    try t.expectEqual(PAN_SURROUND, s.set_chan.val);
    try t.expectEqual(ChanField.pan, s.set_chan.field);

    // ENTER on MUTE flips it, both directions
    c.field = .mute;
    c.col = 0; // not muted
    try t.expectEqual(@as(u8, 1), press(&c, .enter).set_chan.val);
    c.col = 3; // muted (bit 7 set in PANS)
    try t.expectEqual(@as(u8, 0), press(&c, .enter).set_chan.val);
    // ENTER anywhere else in the table is not ours (F7 etc. still work)
    c.field = .pan;
    try t.expectEqual(Action.pass, press(&c, .enter));
}

test "channels: pan nudges rejoin the line from SURROUND, mute is a switch" {
    var c = Cursor{ .panel = .channels, .field = .pan, .col = 1 }; // pan 0
    try t.expectEqual(@as(u8, 1), press(&c, .{ .adjust = 1 }).set_chan.val);
    try t.expectEqual(@as(u8, 10), press(&c, .{ .adjust = 10 }).set_chan.val);
    c.col = 3; // 32 | muted — the mute bit must not leak into the number
    try t.expectEqual(@as(u8, 33), press(&c, .{ .adjust = 1 }).set_chan.val);
    c.field = .mute;
    try t.expectEqual(@as(u8, 1), press(&c, .{ .adjust = 1 }).set_chan.val);
    try t.expectEqual(@as(u8, 0), press(&c, .{ .adjust = -1 }).set_chan.val);
}

test "song display: the marks, the pan labels" {
    var b: [4]u8 = undefined;
    try t.expectEqualStrings("+++", orderText(SKIP, &b));
    try t.expectEqualStrings("---", orderText(END, &b));
    try t.expectEqualStrings("05", orderText(5, &b));
    var p: [5]u8 = undefined;
    try t.expectEqualStrings("  C ", panText(32, &p));
    try t.expectEqualStrings("L 32", panText(0, &p));
    try t.expectEqualStrings("R 32", panText(64, &p));
    try t.expectEqualStrings("L 16", panText(16, &p));
    try t.expectEqualStrings("SRND", panText(PAN_SURROUND, &p));
    try t.expectEqualStrings("  C ", panText(32 | PAN_MUTE_BIT, &p)); // the bit is not the value
}

test "song cursor: vertical moves stay inside their own panel" {
    var c = Cursor{};
    _ = press(&c, .end);
    try t.expectEqual(ORDERS.len - 1, c.order);
    _ = press(&c, .page_up);
    try t.expectEqual(@as(usize, 0), c.order);
    _ = press(&c, .page_down);
    try t.expectEqual(ORDERS.len - 1, c.order); // clamps, never wraps
    _ = press(&c, .right); // over to the channels
    _ = press(&c, .end);
    try t.expectEqual(@as(usize, 3), c.col);
    _ = press(&c, .down);
    try t.expectEqual(@as(usize, 3), c.col);
    try t.expectEqual(ORDERS.len - 1, c.order); // the other panel is untouched

    // the list shrank under the cursor
    var small = CTX;
    small.n_orders = 2;
    small.n_pcm = 1;
    clamp(&c, small);
    try t.expectEqual(@as(usize, 1), c.order);
    try t.expectEqual(@as(usize, 0), c.col);
}

// THE SID ROWS ARE PART OF THE TABLE (s61, m64: *"why not make just a
// control there to adjust the panning ALSO on the song page for
// SIDs?"*). A chip has ONE editable fact — where it stands — so the
// walk must reach it, snap the field to PAN whichever field it came in
// on, and refuse the two columns a SID voice does not have.
const CHIP_CTX = Ctx{ .n_orders = ORDERS.len, .n_pcm = 4, .n_chips = 2 };

fn pressChip(cur: *Cursor, k: Key) Action {
    return key(cur, CHIP_CTX, k, &ORDERS, &VOLS, &PANS);
}

test "song cursor: the SID rows join the table, with PAN as their only field" {
    var c = Cursor{ .panel = .channels, .col = 3, .field = .vol };
    _ = pressChip(&c, .down); // off the last PCM row, into the chips
    try t.expectEqual(@as(usize, 4), c.col);
    try t.expect(onChip(c, CHIP_CTX));
    try t.expectEqual(ChanField.pan, c.field); // VOL is not a chip's

    _ = pressChip(&c, .down);
    try t.expectEqual(@as(usize, 5), c.col);
    _ = pressChip(&c, .down); // the table ends with the last chip
    try t.expectEqual(@as(usize, 5), c.col);

    // one field: RIGHT stays put, LEFT crosses the seam rather than
    // walking to a VOL cell that is not drawn
    _ = pressChip(&c, .right);
    try t.expectEqual(ChanField.pan, c.field);
    try t.expectEqual(Panel.channels, c.panel);
    _ = pressChip(&c, .left);
    try t.expectEqual(Panel.orders, c.panel);
    _ = pressChip(&c, .right); // back, and still on the chip's own field
    try t.expectEqual(ChanField.pan, c.field);

    // a chip parked under the cursor leaves it on a real row
    var gone = CHIP_CTX;
    gone.n_chips = 0;
    clamp(&c, gone);
    try t.expectEqual(@as(usize, 3), c.col);
}

test "song cursor: a chip's place steps, jumps and can be named outright" {
    var c = Cursor{ .panel = .channels, .col = 4, .field = .pan };
    const fine = pressChip(&c, .{ .adjust = 1 });
    try t.expectEqual(@as(usize, 0), fine.set_chip_pan.chip); // the FIRST live chip
    try t.expectEqual(@as(i8, 1), fine.set_chip_pan.how.step.dir);
    try t.expect(!fine.set_chip_pan.how.step.coarse);

    const coarse = pressChip(&c, .{ .adjust = -10 });
    try t.expectEqual(@as(i8, -1), coarse.set_chip_pan.how.step.dir);
    try t.expect(coarse.set_chip_pan.how.step.coarse);

    // ENTER walks the ring forward — the cockpit switch's own gesture
    const walk = pressChip(&c, .enter);
    try t.expectEqual(@as(i8, 1), walk.set_chip_pan.how.step.dir);
    try t.expect(walk.set_chip_pan.how.step.coarse);

    // L / M / R name the place; the second chip's row reports chip 1
    c.col = 5;
    try t.expectEqual(@as(i8, -100), pressChip(&c, .{ .char = 'l' }).set_chip_pan.how.set);
    try t.expectEqual(@as(i8, 0), pressChip(&c, .{ .char = 'm' }).set_chip_pan.how.set);
    const right = pressChip(&c, .{ .char = 'R' });
    try t.expectEqual(@as(i8, 100), right.set_chip_pan.how.set);
    try t.expectEqual(@as(usize, 1), right.set_chip_pan.chip);
    // 'S' is IT's surround and a SID cannot stand there
    try t.expectEqual(Action.pass, pressChip(&c, .{ .char = 's' }));
}

test "s169: UP past ORD 00 lands on the strip's ruler, which scrolls and gives the cursor back" {
    var c = Cursor{};
    // everything fits: UP at the top is still a no-op
    _ = press(&c, .up);
    try t.expect(!c.on_ruler);
    const wide = Ctx{ .n_orders = ORDERS.len, .n_pcm = 4, .strip_max_off = 3 };
    _ = key(&c, wide, .up, &ORDERS, &VOLS, &PANS);
    try t.expect(c.on_ruler);
    _ = key(&c, wide, .left, &ORDERS, &VOLS, &PANS); // clamps at 0
    try t.expectEqual(@as(usize, 0), c.strip_off);
    for (0..5) |_| _ = key(&c, wide, .right, &ORDERS, &VOLS, &PANS);
    try t.expectEqual(@as(usize, 3), c.strip_off); // ... and at the end
    // a digit does not type into an order the cursor is not on
    try t.expectEqual(Action.moved, key(&c, wide, .{ .char = '4' }, &ORDERS, &VOLS, &PANS));
    try t.expectEqual(Action.pass, key(&c, wide, .{ .char = '?' }, &ORDERS, &VOLS, &PANS));
    _ = key(&c, wide, .down, &ORDERS, &VOLS, &PANS);
    try t.expect(!c.on_ruler);
    try t.expectEqual(@as(usize, 0), c.order);
    try t.expectEqual(@as(usize, 3), c.strip_off); // the scroll stays
    // the window widens until it all fits: the offset and the stop go
    c.on_ruler = true;
    clamp(&c, CTX);
    try t.expect(!c.on_ruler);
    try t.expectEqual(@as(usize, 0), c.strip_off);
}

test "XXXIV.2b: every hint of the page names ^P and fits the row it is drawn on" {
    var buf: [192]u8 = undefined;
    for ([_]usize{ 80, 100, 120 }) |w| {
        // the page hands over the room it has: the window less 4
        for ([_]?u8{ 0x03, null }) |nu| {
            const ctx = Ctx{ .n_orders = 6, .n_pcm = 4, .n_chips = 1, .next_unused = nu };
            var c = Cursor{};
            const o = hint(c, ctx, w - 4, &buf);
            try t.expect(o.len <= w - 4 and std.mem.endsWith(u8, o, "^P ALL"));
            c.panel = .channels;
            for ([_]ChanField{ .vol, .pan, .mute }) |f| {
                c.field = f;
                const h = hint(c, ctx, w - 4, &buf);
                try t.expect(h.len <= w - 4 and std.mem.endsWith(u8, h, "^P ALL"));
            }
            c.col = 4; // the chip
            const h = hint(c, ctx, w - 4, &buf);
            try t.expect(h.len <= w - 4 and std.mem.endsWith(u8, h, "^P ALL"));
        }
    }
}
