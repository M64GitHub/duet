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
};

/// What the page can offer right now. `n_pcm` is the editable height of
/// the channel table; `has_channels` is false when the terminal is too
/// narrow to draw that panel at all, and then the cursor cannot reach
/// it (the `widgets.Form.hidden` rule, one panel up).
pub const Ctx = struct {
    n_orders: usize = 0,
    n_pcm: usize = 0,
    has_channels: bool = true,
    /// Room for one more order position (the list is under its cap).
    can_grow: bool = true,
    /// The lowest pattern the order list does not place yet — what
    /// SHIFT+N inserts. IT calls it "insert next pattern"; the caller
    /// works it out because the reducer has no patterns to count.
    /// null = every pattern is placed, so SHIFT+N makes a NEW one.
    next_unused: ?u8 = null,
    /// The highest pattern that exists. Typing stops there: DUET has no
    /// other way to create a pattern, so a number past the end would be
    /// an entry that silently ENDS the song (what the player does with
    /// one), and a number you cannot play is not a number you meant.
    max_pattern: u8 = MAX_PATTERN,
    /// Room for one more pattern in the module's table.
    can_add_pattern: bool = true,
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
    /// Pull the position at `idx` out.
    delete_order: usize,
    /// Write one channel field. `col` is a live PCM COLUMN; pan carries
    /// IT's own encoding (0..64, or PAN_SURROUND), mute is 0 or 1.
    set_chan: struct { col: usize, field: ChanField, val: u8 },
    /// ENTER on the order list: show that position's pattern.
    show_pattern: usize,
    /// SHIFT+N with every pattern already placed: make a fresh empty one
    /// and give it a position here. The only way to grow a song — and
    /// the order list is where IT puts it too ("insert next pattern").
    new_pattern: usize,
};

// ------------------------------------------------------------- the walk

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
    if (idx == 0 or !ctx.has_channels or ctx.n_pcm == 0) {
        cur.panel = .orders;
        return;
    }
    cur.panel = .channels;
    cur.field = @enumFromInt(@min(idx - 1, 2));
}

fn lastFieldIndex(ctx: Ctx) usize {
    return if (ctx.has_channels and ctx.n_pcm > 0) 3 else 0;
}

/// Rows in the panel the cursor is in (its vertical extent).
fn rowsOf(cur: Cursor, ctx: Ctx) usize {
    return switch (cur.panel) {
        .orders => ctx.n_orders,
        .channels => ctx.n_pcm,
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

/// Put the cursor back inside whatever the page currently offers — the
/// list shrank, a chip parked, the window narrowed.
pub fn clamp(cur: *Cursor, ctx: Ctx) void {
    if (cur.panel == .channels and (!ctx.has_channels or ctx.n_pcm == 0))
        cur.panel = .orders;
    if (ctx.n_orders > 0) cur.order = @min(cur.order, ctx.n_orders - 1);
    if (ctx.n_pcm > 0) cur.col = @min(cur.col, ctx.n_pcm - 1) else cur.col = 0;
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
    switch (k) {
        .left, .right => {
            const idx = fieldIndex(cur.*);
            const last = lastFieldIndex(ctx);
            if (k == .left) {
                if (idx > 0) setFieldIndex(cur, idx - 1, ctx);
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
            if (ctx.next_unused) |val| {
                cur.order = at;
                return .{ .insert_order = .{ .idx = at, .val = val } };
            }
            if (!ctx.can_add_pattern) return .moved; // nothing happened: stay
            cur.order = at;
            return .{ .new_pattern = at };
        },
        .delete => {
            if (cur.panel != .orders or ctx.n_orders <= 1) return .moved;
            return .{ .delete_order = cur.order };
        },
        .enter => switch (cur.panel) {
            .orders => return .{ .show_pattern = cur.order },
            .channels => {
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
    if (cur.panel == .orders) {
        // 'N' does one of two things and WHICH ONE depends on the song,
        // so the line names the one it will do right now. "N new" read
        // as a synonym for "n" the first time m64 saw it, and the whole
        // reason to have both is that they are not synonyms.
        const n_does: []const u8 = if (ctx.next_unused) |p|
            (std.fmt.bufPrint(buf[0..24], "N places {d:0>2}", .{p}) catch "N places one")
        else if (ctx.can_add_pattern)
            "N MAKES a pattern"
        else
            "N: table full";
        const rest = buf[24..];
        return if (wide)
            (std.fmt.bufPrint(rest, "ORDER: 0-F set the pattern  -  '+' skip  '-' end  -  " ++
                "'n' repeats this one, {s}, DEL drops it  -  F7 plays from here", .{n_does}) catch
                "ORDER: 0-F set the pattern  -  '+' skip  '-' end")
        else
            (std.fmt.bufPrint(rest, "ORDER: 0-F=pattern  '+' skip  '-' end  " ++
                "n repeat  {s}  DEL drop", .{n_does}) catch
                "ORDER: 0-F=pattern  '+' skip  '-' end");
    }
    return switch (cur.field) {
        .vol => if (wide)
            "CHANNEL VOL: 0-64, the level this column sits at in the mix  -  digits type, Shift+arrows nudge"
        else
            "CHANNEL VOL 0-64: digits type, Shift+arrows nudge",
        .pan => if (wide)
            "CHANNEL PAN: 0-64 across the field  -  L / M / R put it hard left, centre, right  -  S surround"
        else
            "CHANNEL PAN 0-64: L/M/R hard left, centre, right  -  S surround",
        .mute => if (wide)
            "MUTE: ENTER silences this column and gives it back  -  the notes are untouched either way"
        else
            "MUTE: ENTER silences this column and gives it back",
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
    // ... and when every pattern is already placed there is nothing to
    // REUSE, so the same key GROWS THE SONG instead. That is the only
    // way to create a pattern in DUET, and IT puts it here too.
    c.order = 1;
    try t.expectEqual(@as(usize, 2), key(&c, CTX, .insert_new, &ORDERS, &VOLS, &PANS).new_pattern);
    c.order = 1;
    var full_table = CTX;
    full_table.can_add_pattern = false;
    try t.expectEqual(Action.moved, key(&c, full_table, .insert_new, &ORDERS, &VOLS, &PANS));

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
