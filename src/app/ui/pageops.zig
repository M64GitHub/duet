//! WHAT `^P` LISTS ON SONG, SWM SONG, MIXER AND MIXER FX (XXXIV.2b). The
//! rows are data in `opspick.PLACE_ROWS`, and each one IS a key of its page;
//! this file names what is under the cursor and asks which of its rows would
//! do something there.
//!
//! IT ASKS THE PAGE'S OWN REDUCER. `lands` hands a row's key to the very
//! translation and the very reducer the page runs (`ordKey` + `ordedit.key`
//! and their three siblings) on a copy of the cursor, and looks at the
//! verdict: a refusal, or a value that is there already, is no row. So the
//! list cannot offer END on an END or DELETE on a last entry, and a reducer
//! that learns a new refusal teaches the list with it.
//!
//! Nothing here writes: the picked row's key goes through the page's own
//! handler (main's `placeRun`).

const std = @import("std");
const movy = @import("movy");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const swmod = duet.sid.swmod;
const hud = @import("hud.zig");
const opspick = @import("opspick.zig");
const ordedit = @import("ordedit.zig");
const seqedit = @import("seqedit.zig");
const tempoedit = @import("tempoedit.zig");
const mixedit = @import("mixedit.zig");
const fxedit = @import("fxedit.zig");
const songview = @import("songview.zig");
const swmsongview = @import("swmsongview.zig");
const mixerview = @import("mixerview.zig");
const fxview = @import("fxview.zig");
const seqland = @import("../seqland.zig");
const seqdup = @import("../seqdup.zig");

const Press = opspick.Press;
const Place = opspick.Place;

// ------------------------------------------------- a key, as its page reads it

/// The key a row presses. `ch` holds its letter.
pub fn keyOf(p: Press, ch: *[1]u8) ?movy.input.Key {
    var k = movy.input.Key{ .type = .Char, .sequence = "" };
    switch (p) {
        .enter => k.type = .Enter,
        .shift_enter => {
            k.type = .Enter;
            k.shift = true;
        },
        .insert => k.type = .Insert,
        .delete => k.type = .Delete,
        .row_again => {
            k.type = .Insert;
            k.alt = true;
        },
        .dup_voice => {
            k.type = .AltChar;
            k.sequence = "d";
        },
        .char => |c| {
            ch[0] = c;
            k.sequence = ch;
        },
        .ctrl => |c| {
            ch[0] = c;
            k.type = .CtrlChar;
            k.sequence = ch;
        },
        // the keymap's own verbs: main runs them by name
        .play_here, .mute => return null,
    }
    return k;
}

/// The character a key types into a TEXT: a name, a file, a filter. kitty and the window report
/// the key and a SHIFT flag, so a capital arrives as its small letter with the flag, and a sign as
/// the key's own; a terminal without the protocol sends the character itself. The signs are a US
/// keyboard's, the letters everybody's.
pub fn letter(k: anytype) u8 {
    const ch = k.sequence[0];
    if (!k.shift) return ch;
    const plain = "`1234567890-=[]\\;',./";
    const shifted = "~!@#$%^&*()_+{}|:\"<>?";
    comptime std.debug.assert(plain.len == shifted.len);
    if (std.mem.indexOfScalar(u8, plain, ch)) |i| return shifted[i];
    return std.ascii.toUpper(ch);
}

/// The character a key types. kitty and the window report the key and a SHIFT
/// flag, so the `+` of a US layout arrives as `=` with the flag; a terminal
/// without the protocol, and a layout with a key of its own, send the `+`.
/// A plain `=` stays one.
pub fn typed(k: anytype) u8 {
    const ch = k.sequence[0];
    return if (ch == '=' and k.shift) '+' else ch;
}

/// SONG. The letters `n` and `N` insert on the order list alone.
pub fn ordKey(k: anytype, orders: bool) ?ordedit.Key {
    return switch (k.type) {
        .Up => .up,
        .Down => .down,
        .Left => .left,
        .Right => .right,
        .PageUp => .page_up,
        .PageDown => .page_down,
        .Home => .home,
        .End => .end,
        .Enter => .enter,
        // 'n' another one of these, 'N' the next pattern nothing places
        // — IT's own letters, and the pair this list has always had.
        // **INS and SHIFT+BKSP say the same thing** (s71, m64): they are
        // the insert half of DEL/BKSP everywhere else in DUET, and the
        // hand that just learned them on the grid arrives here with
        // them. `n`'s meaning, because the grid's insert makes a row
        // like the one you stand on. (movy grew a real Insert key in
        // XII.0; before that this list only had the letters.)
        .Insert => .insert,
        .Backspace => if (k.shift) .insert else .delete,
        .Delete => .delete,
        // Shift+arrows NUDGE, the form kit's own convention: +-1
        // sideways, +-10 vertically, on whatever number is under the
        // cursor. (IT keeps '+'/'-' for the two MARKS, so the counting
        // had to go somewhere else — and this is where it already is.)
        .ShiftLeft => .{ .adjust = -1 },
        .ShiftRight => .{ .adjust = 1 },
        .ShiftUp => .{ .adjust = 10 },
        .ShiftDown => .{ .adjust = -10 },
        // DUPLICATE's key in the instrument lists, for the same thing here
        .CtrlChar => if (orders and std.mem.eql(u8, k.sequence, "d")) .duplicate else null,
        .Char => blk: {
            if (k.sequence.len != 1) return null;
            const ch = typed(k);
            // legacy terminals send the capital, kitty the base key plus
            // a shift flag — take both
            if (orders and (ch == 'n' or ch == 'N'))
                break :blk if (ch == 'N' or k.shift) .insert_new else .insert;
            break :blk .{ .char = if (orders) plusKey(ch) else ch };
        },
        else => null,
    };
}

/// SWM SONG's matrix, the EDIT keys (its walk is the page's own).
pub fn seqKey(k: anytype) ?seqedit.Key {
    return switch (k.type) {
        .Enter => .enter,
        // the IT face's own pair, one screen over (s71): INS and
        // SHIFT+BKSP are `n` — another one of this entry
        .Insert => .insert,
        .Backspace => if (k.shift) .insert else .delete,
        .Delete => .delete,
        // Shift+arrows NUDGE, the form kit's convention: +-1 sideways,
        // +-10 vertically, on whatever number the entry carries
        .ShiftLeft => .{ .adjust = -1 },
        .ShiftRight => .{ .adjust = 1 },
        .ShiftUp => .{ .adjust = 10 },
        .ShiftDown => .{ .adjust = -10 },
        .Char => blk: {
            if (k.sequence.len != 1) return null;
            const ch = typed(k);
            // legacy terminals send the capital, kitty the base key
            // plus a shift flag — take both (the IT face's own pair)
            if (ch == 'n' or ch == 'N')
                break :blk if (ch == 'N' or k.shift) .insert_new else .insert;
            break :blk .{ .char = plusKey(ch) };
        },
        else => null,
    };
}

/// On an order list the key with `=` and `+` on it is the `+`, with SHIFT or without: a plain `=`
/// is the next pattern's key and walked the PATTERN page, unseen from here.
fn plusKey(ch: u8) u8 {
    return if (ch == '=') '+' else ch;
}

/// ... and is it the whole ROW's key: the grid's own widening, ALT.
pub fn isRowAgain(k: anytype) bool {
    return k.alt and (k.type == .Insert or (k.type == .Backspace and k.shift));
}

/// DUPLICATE AS NEW there: the whole row (`^D`, the order list's own key), or
/// the one voice under the cursor (`ALT+D`).
pub fn dupKey(k: anytype) ?enum { row, voice } {
    if (!std.mem.eql(u8, k.sequence, "d")) return null;
    return switch (k.type) {
        .CtrlChar => .row,
        .AltChar => if (k.shift) null else .voice,
        else => null,
    };
}

/// MIXER.
pub fn mixKey(k: anytype) ?mixedit.Key {
    return switch (k.type) {
        .Left => .left,
        .Right => .right,
        .Up => .up,
        .Down => .down,
        // the CH-HOP, the pattern grid's own stride — a 60-channel
        // console is unreachable one step at a time
        .CtrlLeft => .hop_left,
        .CtrlRight => .hop_right,
        .ShiftUp => .inc_coarse,
        .ShiftDown => .dec_coarse,
        // SH+LEFT/RIGHT = the FINE nudge (m64, s33) — the house
        // adjust gesture (swiedit/smpedit/the song screen all speak
        // it), so hands stay on the arrows: walk plain, dial shifted
        .ShiftRight => .inc,
        .ShiftLeft => .dec,
        .Enter => .enter,
        .Char => if (k.sequence.len == 0) null else switch (k.sequence[0]) {
            '+', '=' => .inc,
            '-', '_' => .dec,
            'b' => .bypass,
            'm' => .mute,
            's' => .solo,
            '0' => .zero,
            else => null,
        },
        else => null,
    };
}

/// MIXER FX, both faces.
pub fn fxKey(k: anytype) ?fxedit.Key {
    return switch (k.type) {
        .Left => .left,
        .Right => .right,
        .Up => .up,
        .Down => .down,
        .CtrlLeft => .hop_left,
        .CtrlRight => .hop_right,
        .ShiftUp => .inc_coarse,
        .ShiftDown => .dec_coarse,
        .ShiftRight => .inc,
        .ShiftLeft => .dec,
        .Enter => .enter,
        .Char => if (k.sequence.len == 0) null else switch (k.sequence[0]) {
            '+', '=' => .inc,
            '-', '_' => .dec,
            'b' => .bypass,
            'm' => .mute,
            's' => .solo,
            'a' => .all,
            '0' => .zero,
            else => null,
        },
        else => null,
    };
}

// ----------------------------------------------------- what is under the cursor

/// The live values the reducers read, and what the State does not hold.
pub const Facts = struct {
    mix: mixedit.Vals,
    fx: fxedit.Vals,
    /// Would F7 start THIS row? An order list that places nothing has no song.
    plays: bool,
    cols: usize,
};

pub const Open = union(enum) {
    list: opspick.State,
    /// Nothing to list here, and what to do instead.
    say: []const u8,
};

pub fn open(st: *const hud.State, f: Facts) Open {
    var o = opspick.State{};
    const here: Here = switch (st.page()) {
        .song => song(st, &o.title_buf),
        .song_swm => swm(st, &o.title_buf),
        .mixer => mixer(st, &o.title_buf),
        .mixer_fx => mixerFx(st, &o.title_buf),
        // the recent files, a popup of its own (main's `opsOpen`)
        .project => .{ .say = NOTHING },
        .visualizer => .{ .say = "CTRL+P: everything VISUALIZER can do is on this page" },
        // the grid and the instruments open their own lists
        .pattern, .instruments => .{ .say = NOTHING },
    };
    switch (here) {
        .say => |s| return .{ .say = s },
        .at => |a| {
            o.place = a.place;
            o.title_len = a.title;
        },
    }
    for (&opspick.PLACE_ROWS, 0..) |*e, i|
        o.live.setValue(i, e.in.contains(o.place.?) and lands(st, f, o.place.?, e.op.press));
    if (o.live.count() > 0) return .{ .list = o };
    return .{ .say = if (o.place == .sw_subtune)
        "CTRL+P: SHIFT+LEFT/RIGHT pick the subtune - this file holds no more of them"
    else
        NOTHING };
}

const NOTHING = "CTRL+P: nothing to list here";

const Here = union(enum) { say: []const u8, at: struct { place: Place, title: usize } };

fn at(place: Place, buf: *[64]u8, comptime fmt: []const u8, args: anytype) Here {
    const s = std.fmt.bufPrint(buf, " " ++ fmt ++ " ", args) catch blk: {
        buf[0..5].* = " ^P  ".*;
        break :blk buf[0..4];
    };
    return .{ .at = .{ .place = place, .title = s.len } };
}

fn song(st: *const hud.State, buf: *[64]u8) Here {
    const m = st.module orelse return .{ .say = NOTHING };
    const cur = &st.song;
    if (m.orders.len == 0) return .{ .say = NOTHING };
    if (cur.on_ruler)
        return .{ .say = "CTRL+P: DOWN to the order list first - here LEFT/RIGHT scroll the strip" };
    if (cur.panel == .orders) {
        const i = @min(cur.order, m.orders.len - 1);
        var ob: [4]u8 = undefined;
        return at(.order, buf, "ORDER {d:0>3} - {s}{s}", .{
            i,
            if (m.orders[i] < ordedit.SKIP) @as([]const u8, "PATTERN ") else "",
            ordedit.orderText(m.orders[i], &ob),
        });
    }
    if (cur.col >= st.rig.it_channels) {
        const c = chipOf(st, cur.col - st.rig.it_channels) orelse return .{ .say = NOTHING };
        return at(.chip, buf, "SID CHIP {d}", .{c + 1});
    }
    const c = st.rig.colChan(cur.col) orelse return .{ .say = NOTHING };
    return at(.chan, buf, "CHANNEL {d:0>2}", .{c + 1});
}

/// The table's chip rows count LIVE chips (main's `liveChipIndex`).
fn chipOf(st: *const hud.State, nth: usize) ?usize {
    var seen: usize = 0;
    for (st.rig.chips, 0..) |c, i| {
        if (c.model == null) continue;
        if (seen == nth) return i;
        seen += 1;
    }
    return null;
}

fn swm(st: *const hud.State, buf: *[64]u8) Here {
    const sm = st.swm orelse return .{ .say = NOTHING };
    // the pane and the SUBTUNE line first: the matrix cell behind them is
    // not what the cursor is on
    if (st.seq_on_tempo) {
        if (st.tempo_ed.on_sel)
            return .{ .say = "CTRL+P: DOWN to a tempo row first - here LEFT/RIGHT pick the program" };
        return at(.sw_prog, buf, "TEMPO {X:0>2} - ROW {X:0>2}", .{ st.tempo_ed.prog, st.tempo_ed.row });
    }
    const sub = subOf(st, sm);
    if (st.seq_on_subtune)
        return at(if (st.seq_sub_stop == .tempo) .sw_tempo else .sw_subtune, buf, "SUBTUNE {d}", .{sub + 1});

    const seq = swmsongview.seqOf(sm, sub, st.seq_track) orelse return .{ .say = NOTHING };
    const n = swmod.seqLen(seq);
    if (n == 0) return .{ .say = NOTHING };
    var lb: [8]u8 = undefined;
    const label = swmsongview.colLabel(sm, st.seq_track, &lb);
    // BELOW ITS END a track has no row, and its keys mean the one that ends
    // it, while the row verbs still mean the row the cursor is on. The title
    // names both.
    const past = st.seq_pos >= n;
    const row = if (past) n - 1 else st.seq_pos;
    const e = (seqedit.entryAt(seq, row) orelse return .{ .say = NOTHING }).entry;
    const last = past or seqedit.atEnd(seq, row);
    const place: Place = switch (e) {
        .pattern => .sw_phrase,
        .jump => if (last) .sw_end_jump else .sw_jump,
        .end => if (last) .sw_end else .sw_fx,
        else => .sw_fx,
    };
    return if (past)
        // (a foreign list can stop without an END or a JUMP: the keys still
        // add at its end)
        at(if (place == .sw_end_jump) place else .sw_end, buf, "{s} - ROW {X:0>2}, ENDED AT {X:0>2}", .{ label, st.seq_pos, row })
    else
        at(place, buf, "{s} - ROW {X:0>2}", .{ label, row });
}

fn subOf(st: *const hud.State, sm: *const swmod.SwModule) usize {
    return @min(st.sub_view, sm.subtuneCount() -| 1);
}

fn mixer(st: *const hud.State, buf: *[64]u8) Here {
    const ctx = mixerview.ctxOf(st);
    var cur = st.mix_cur;
    mixedit.clamp(&cur, ctx);
    var sb: [mixedit.MAX_STRIPS]mixedit.StripRef = undefined;
    const ref = mixedit.strips(ctx, &sb)[cur.strip];
    const slot = mixedit.slotsOf(ref)[cur.slot];
    const out = ref == .master;
    const place: Place = switch (slot) {
        .vol, .pan => .mx_level,
        .mute, .solo => .mx_sw,
        .fader => if (out) .mx_out_fader else .mx_fader,
        .eq, .eq_lo, .eq_mid, .eq_hi => if (out) .mx_out_eq else .mx_eq,
        .lim, .lim_ceil => .mx_lim,
        .comp, .comp_thr, .comp_rat, .comp_atk, .comp_rel, .comp_mk => .mx_comp,
    };
    return switch (ref) {
        .chan => |c| at(place, buf, "CHANNEL {d:0>2}", .{c + 1}),
        .chip => |c| at(place, buf, "SID {d}", .{c + 1}),
        .syn => |s| at(place, buf, "DUST {d}", .{s + 1}),
        .dusk => |s| at(place, buf, "DUSK {d}", .{s + 1}),
        .it_sum => at(place, buf, "IT SUM", .{}),
        .master => at(place, buf, "MASTER", .{}),
        .dyn => if (place == .mx_lim) at(place, buf, "LIMITER", .{}) else at(place, buf, "COMPRESSOR", .{}),
    };
}

fn mixerFx(st: *const hud.State, buf: *[64]u8) Here {
    const ctx = fxview.ctxOf(st);
    var cur = fxview.cursorOfConst(st);
    var sb: [fxedit.MAX_STRIPS]fxedit.Ref = undefined;
    const list = fxedit.strips(ctx, &sb);
    if (list.len == 0) return .{ .say = NOTHING };
    fxedit.clamp(&cur, ctx);
    const ref = list[cur.strip];
    const slot = fxedit.slotsOf(ref)[cur.slot];
    return switch (ref) {
        .unit => |u| at(.fx_unit, buf, "{s}", .{fxedit.unitName(u)}),
        .ret => |u| at(switch (slot) {
            .ret_meter => .fx_ret_meter,
            .ret_mute, .ret_solo => .fx_ret_sw,
            .ret_lvl => .fx_ret,
            else => .fx_ret_eq,
        }, buf, "{s} - RETURN", .{fxedit.unitName(u)}),
        else => blk: {
            var nb: [12]u8 = undefined;
            break :blk at(.fx_send, buf, "{s} -> {s}", .{
                fxview.stripName(ref, &nb),
                fxedit.unitName(@enumFromInt(fxedit.sendIndex(slot) orelse 0)),
            });
        },
    };
}

// ------------------------------------------------------- would the key do a thing?

fn lands(st: *const hud.State, f: Facts, place: Place, p: Press) bool {
    if (p == .play_here) return f.plays;
    if (p == .mute) return place == .chan;
    var ch: [1]u8 = undefined;
    const k = keyOf(p, &ch) orelse return false;
    return switch (st.page()) {
        .song => songLands(st, f, k),
        .song_swm => swmLands(st, place, k),
        .mixer => mixLands(st, f.mix, k),
        .mixer_fx => fxLands(st, f.fx, k),
        else => false,
    };
}

fn songLands(st: *const hud.State, f: Facts, k: movy.input.Key) bool {
    const m = st.module orelse return false;
    const ctx = songview.ctxFor(st, m, f.cols);
    var cur = st.song;
    ordedit.clamp(&cur, ctx);
    const ek = ordKey(k, cur.panel == .orders) orelse return false;
    return switch (ordedit.key(&cur, ctx, ek, m.orders, &m.chan_vol, &m.chan_pan)) {
        .pass, .moved, .refuse => false,
        .insert_order, .duplicate, .delete_order => true,
        .set_order => |o| m.orders[o.idx] != o.val,
        .show_pattern => |i| m.orders[@min(i, m.orders.len - 1)] < m.patterns.len,
        .set_chan => |w| switch (w.field) {
            .vol => m.chan_vol[w.col] != w.val,
            .pan => m.chan_pan[w.col] & 0x7F != w.val,
            .mute => @intFromBool(m.chan_pan[w.col] & ordedit.PAN_MUTE_BIT != 0) != w.val,
        },
        .set_chip_pan => |w| switch (w.how) {
            .step => true, // a ring of stops
            .set => |v| st.rig.chips[chipOf(st, w.chip) orelse return false].pan != v,
        },
    };
}

fn swmLands(st: *const hud.State, place: Place, k: movy.input.Key) bool {
    const sm = st.swm orelse return false;
    const sub = subOf(st, sm);
    switch (place) {
        // single <-> funktempo always turns; the rest of the line is one verb
        .sw_subtune, .sw_tempo => return k.type == .Enter or sm.subtuneCount() < sm.subtuneCap(),
        .sw_prog => {
            const tk: tempoedit.Key = switch (k.type) {
                .Enter => .enter,
                .Insert => .insert,
                .Delete => .delete,
                else => return false,
            };
            var out: [swmod.TEMPO_CAP]u8 = undefined;
            if (sm.tempo_cap == 0) return false;
            return switch (tempoedit.key(sm.tempo_table, &st.tempo_ed, tk, swmod.tempoBudget(sm.chips()), &out)) {
                .set => |s| !std.mem.eql(u8, s.bytes, sm.tempo_table),
                else => false,
            };
        },
        else => {},
    }
    if (dupKey(k)) |what| {
        var d = seqdup.Dup{};
        seqdup.plan(sm, sub, st.seq_pos, if (what == .row) null else st.seq_track, &d);
        return d.no == null;
    }
    if (isRowAgain(k)) {
        var row = seqland.Row{};
        seqland.planRow(sm, sub, st.seq_pos, &row);
        return row.lands();
    }
    if (k.type == .Enter and k.shift) return swmsongview.rowPhrases(sm, sub, st.seq_pos) > 0;
    const seq = swmsongview.seqOf(sm, sub, st.seq_track) orelse return false;
    const ctx = swmsongview.ctxFor(sm, sub, st.seq_track);
    const act = seqedit.key(seq, st.seq_pos, ctx, seqKey(k) orelse return false);
    return switch (act) {
        .pass, .refuse => false,
        .show_pattern => |p| p >= 1 and p <= sm.patterns.len,
        .goto_row => |r| @min(r, swmsongview.rowCount(sm, sub) - 1) != st.seq_pos,
        .goto_subtune => |s| s != sub,
        .set, .insert, .repeat, .insert_after, .delete => blk: {
            var out: [swmod.SEQ_CAP]u8 = undefined;
            break :blk seqland.decide(seq, st.seq_pos, act, &out) == .edit;
        },
    };
}

fn mixLands(st: *const hud.State, v: mixedit.Vals, k: movy.input.Key) bool {
    var cur = st.mix_cur;
    const ctx = mixerview.ctxOf(st);
    mixedit.clamp(&cur, ctx);
    const room = v.room;
    return switch (mixedit.key(&cur, ctx, v, mixKey(k) orelse return false) orelse return false) {
        .moved => false,
        .chan_solo, .strip_mute, .strip_solo => true,
        .chan_field => |c| switch (c.field) {
            .vol => v.chan_vol[c.chan] != c.val,
            .pan => v.chan_pan[c.chan] & 0x7F != c.val,
            .mute => @intFromBool(v.chan_pan[c.chan] & ordedit.PAN_MUTE_BIT != 0) != c.val,
        },
        .chip_pan => |c| v.chip_pan[c.chip] != c.pan,
        .syn_pan => |c| room.dust_pan[c.slot] != c.pan,
        .dusk_bal => |c| room.dusk_bal[c.slot] != c.bal,
        .sum_fader => |x| !std.meta.eql(room.it_sum.fader, x),
        .master_fader => |x| !std.meta.eql(room.master.fader, x),
        .chip_fader => |x| !std.meta.eql(room.chips[x.chip].fader, x.f),
        .syn_fader => |x| !std.meta.eql(room.dust[x.slot].fader, x.f),
        .dusk_fader => |x| !std.meta.eql(room.dusk[x.slot].fader, x.f),
        .sum_eq => |x| !std.meta.eql(room.it_sum.eq, x),
        .master_eq => |x| !std.meta.eql(room.master.eq, x),
        .chan_eq => |x| !std.meta.eql(room.chan_eq[x.chan], x.eq),
        .chip_eq => |x| !std.meta.eql(room.chips[x.chip].eq, x.eq),
        .syn_eq => |x| !std.meta.eql(room.dust[x.slot].eq, x.eq),
        .dusk_eq => |x| !std.meta.eql(room.dusk[x.slot].eq, x.eq),
        .master_comp => |x| !std.meta.eql(room.comp, x),
        .master_lim => |x| !std.meta.eql(room.lim, x),
    };
}

fn fxLands(st: *const hud.State, v: fxedit.Vals, k: movy.input.Key) bool {
    var cur = fxview.cursorOfConst(st);
    const ctx = fxview.ctxOf(st);
    fxedit.clamp(&cur, ctx);
    const kn = &v.room.fx;
    return switch (fxedit.key(&cur, ctx, v, fxKey(k) orelse return false) orelse return false) {
        .moved => false,
        // switches and glances: each press turns one over
        .chan_field, .chan_solo, .strip_mute, .strip_solo => true,
        .ret_solo_all, .ret_solo, .ret_mute, .ret_meter => true,
        .sends => |s| !std.meta.eql(v.room.sendsOf(s.ref), s.v),
        .sends_all => |a| blk: {
            var sb: [fxedit.MAX_STRIPS]fxedit.Ref = undefined;
            for (fxedit.strips(ctx, &sb)) |ref| {
                const r = fxedit.sendRefOf(ref) orelse continue;
                if (v.room.sendsOf(r)[a.unit] != a.v) break :blk true;
            }
            break :blk false;
        },
        .delay => |x| !std.meta.eql(kn.delay, x),
        .reverb => |x| !std.meta.eql(kn.reverb, x),
        .chorus => |x| !std.meta.eql(kn.chorus, x),
        .drive => |x| !std.meta.eql(kn.drive, x),
    };
}

// ------------------------------------------------------------------ tests

const t = std.testing;
const itf = duet.it.format;
const dsp = duet.audio.dsp;

const NO_CHANS: [64]u8 = @splat(0);

/// A page's list as the popup shows it, against the names it must have. The
/// expected lists are written out on purpose: what a place offers is the
/// brief's, and not whatever `lands` happens to say.
const Bench = struct {
    st: hud.State = .{},
    room: dsp.Room = .{},
    plays: bool = true,

    fn facts(self: *const Bench) Facts {
        const m = self.st.module;
        var pans: [4]i8 = @splat(0);
        for (self.st.rig.chips, 0..) |c, i| pans[i] = c.pan;
        return .{
            .mix = .{
                .chan_vol = if (m) |x| &x.chan_vol else &NO_CHANS,
                .chan_pan = if (m) |x| &x.chan_pan else &NO_CHANS,
                .room = &self.room,
                .chip_pan = pans,
            },
            .fx = .{ .room = &self.room, .chan_pan = if (m) |x| &x.chan_pan else &NO_CHANS },
            .plays = self.plays,
            .cols = 120,
        };
    }

    fn expect(self: *const Bench, title: []const u8, names: []const []const u8) !void {
        const o = switch (open(&self.st, self.facts())) {
            .list => |l| l,
            .say => |s| {
                std.debug.print("said: {s}\n", .{s});
                return error.TestUnexpectedResult;
            },
        };
        try t.expectEqualStrings(title, std.mem.trim(u8, o.title(), " "));
        for (names, 0..) |n, i| try t.expectEqualStrings(n, (o.nth(i) orelse return error.TestUnexpectedResult).name);
        try t.expectEqual(names.len, o.count());
        // the popup at 80x24 shows 15 rows without scrolling, and its frame
        // holds the title
        try t.expect(o.count() <= 24 - 9);
        try t.expect(o.title().len + 4 <= opspick.PLACE_W);
    }

    fn says(self: *const Bench, words: []const u8) !void {
        switch (open(&self.st, self.facts())) {
            .list => return error.TestUnexpectedResult,
            .say => |s| {
                try t.expect(std.mem.indexOf(u8, s, words) != null);
                try t.expect(s.len <= 78);
            },
        }
    }
};

const KINDS = [_][]const u8{ "TRANSPOSE", "MAIN VOLUME", "TRACK TEMPO", "SEPARATOR" };

test "a '+' is a '+' however the keyboard sends it" {
    const K = struct { type: movy.input.KeyType = .Char, sequence: []const u8, shift: bool = false, alt: bool = false };
    const plus = [_]K{ .{ .sequence = "+" }, .{ .sequence = "=", .shift = true }, .{ .sequence = "+", .shift = true } };
    for (plus) |k| {
        try t.expectEqual(@as(u8, '+'), ordKey(k, true).?.char);
        try t.expectEqual(@as(u8, '+'), seqKey(k).?.char);
        try t.expectEqual(@as(u8, '+'), typed(k));
    }
    // the same key without SHIFT, on the two order lists and not on SONG's channels
    try t.expectEqual(@as(u8, '+'), seqKey(K{ .sequence = "=" }).?.char);
    try t.expectEqual(@as(u8, '+'), ordKey(K{ .sequence = "=" }, true).?.char);
    try t.expectEqual(@as(u8, '='), ordKey(K{ .sequence = "=" }, false).?.char);
    // ... and nothing else changes: the '-', another key with SHIFT
    try t.expectEqual(@as(u8, '-'), seqKey(K{ .sequence = "-" }).?.char);
    try t.expectEqual(@as(u8, 'j'), seqKey(K{ .sequence = "j", .shift = true }).?.char);
}

test "a text takes capitals and signs however the keyboard sends them" {
    const K = struct { sequence: []const u8, shift: bool = false };
    for ([_]struct { K, u8 }{
        .{ .{ .sequence = "a" }, 'a' },
        .{ .{ .sequence = "a", .shift = true }, 'A' }, // kitty and the window
        .{ .{ .sequence = "A" }, 'A' }, // a terminal without the protocol
        .{ .{ .sequence = "A", .shift = true }, 'A' },
        .{ .{ .sequence = "1", .shift = true }, '!' },
        .{ .{ .sequence = "/", .shift = true }, '?' },
        .{ .{ .sequence = "-", .shift = true }, '_' },
        .{ .{ .sequence = "-" }, '-' },
        .{ .{ .sequence = " ", .shift = true }, ' ' },
    }) |c| try t.expectEqual(c[1], letter(c[0]));
}

test "XXXIV.2b: SWM SONG, every kind of row and only what it can do" {
    const sm = try swmod.createTemplate(t.allocator, 1);
    defer sm.deinit();
    // 01 +02 V05 S06 -- 02 J05 / 03 END / 04 05 U01
    try t.expect(sm.setSeq(0, &.{ 1, 0x92, 0xA5, 0xB6, 0xF0, 2, 0xFF, 5 }));
    try t.expect(sm.setSeq(1, &.{ 3, 0xFE }));
    try t.expect(sm.setSeq(2, &.{ 4, 5, 0xFF, 0x80 }));
    var b = Bench{};
    b.st.swm = sm;
    b.st.syncFaces();
    b.st.setPage(.song_swm);
    b.st.seq_on_subtune = false;

    try b.expect("SW01 - ROW 00", &([_][]const u8{ "OPEN PHRASE", "OPEN WHOLE ROW", "PLAY FROM HERE", "DUPLICATE ROW AS NEW", "DUPLICATE PHRASE AS NEW", "REPEAT", "REPEAT WHOLE ROW", "INSERT UNUSED PHRASE", "DELETE" } ++ KINDS));
    // a transpose: nothing to open, and `t` turns its sign
    b.st.seq_pos = 1;
    try b.expect("SW01 - ROW 01", &([_][]const u8{ "OPEN WHOLE ROW", "PLAY FROM HERE", "DUPLICATE ROW AS NEW", "REPEAT", "REPEAT WHOLE ROW", "INSERT UNUSED PHRASE", "DELETE" } ++ KINDS));
    // ... a transpose of 0 has no sign to turn
    try t.expect(sm.setSeq(0, &.{ 1, 0x90, 0xA5, 0xB6, 0xF0, 2, 0xFF, 5 }));
    try b.expect("SW01 - ROW 01", &([_][]const u8{ "OPEN WHOLE ROW", "PLAY FROM HERE", "DUPLICATE ROW AS NEW", "REPEAT", "REPEAT WHOLE ROW", "INSERT UNUSED PHRASE", "DELETE" } ++ KINDS[1..].*));
    // VOLUME, TEMPO, SEPARATOR: not again; and no phrase on these rows
    const body = [_][]const u8{ "PLAY FROM HERE", "REPEAT", "REPEAT WHOLE ROW", "INSERT UNUSED PHRASE", "DELETE" };
    b.st.seq_pos = 2;
    try b.expect("SW01 - ROW 02", &(body ++ [_][]const u8{ "TRANSPOSE", "TRACK TEMPO", "SEPARATOR" }));
    b.st.seq_pos = 3;
    try b.expect("SW01 - ROW 03", &(body ++ [_][]const u8{ "TRANSPOSE", "MAIN VOLUME", "SEPARATOR" }));
    b.st.seq_pos = 4;
    try b.expect("SW01 - ROW 04", &(body ++ [_][]const u8{ "TRANSPOSE", "MAIN VOLUME", "TRACK TEMPO" }));

    // THE ROW THAT ENDS THE TRACK. A loop: follow it, or end instead; every
    // track has ended here, so there is no whole row to repeat
    b.st.seq_pos = 6;
    const above = [_][]const u8{ "INSERT PHRASE 01", "INSERT UNUSED PHRASE" } ++ KINDS;
    try b.expect("SW01 - ROW 06", &([_][]const u8{ "FOLLOW JUMP", "PLAY FROM HERE" } ++ above ++ [_][]const u8{ "SUBTUNE JUMP", "END" }));
    // an END: no END again, and track 1 and 3 still play this row
    b.st.seq_track = 1;
    b.st.seq_pos = 1;
    try b.expect("SW02 - ROW 01", &([_][]const u8{ "OPEN WHOLE ROW", "PLAY FROM HERE", "DUPLICATE ROW AS NEW", "INSERT PHRASE 01", "REPEAT WHOLE ROW", "INSERT UNUSED PHRASE" } ++ KINDS ++ [_][]const u8{ "JUMP", "SUBTUNE JUMP" }));
    // ... BELOW it the row verbs mean this row and the track's keys its end
    b.st.seq_pos = 5;
    try b.expect("SW02 - ROW 05, ENDED AT 01", &([_][]const u8{ "OPEN WHOLE ROW", "PLAY FROM HERE", "DUPLICATE ROW AS NEW", "REPEAT WHOLE ROW", "INSERT UNUSED PHRASE" } ++ KINDS ++ [_][]const u8{ "JUMP", "SUBTUNE JUMP" }));
    try t.expectEqual(@as(usize, 5), b.st.seq_pos); // the cursor did not move
    // a subtune jump to where you are leads nowhere
    b.st.seq_track = 2;
    b.st.seq_pos = 2;
    try b.expect("SW03 - ROW 02", &([_][]const u8{ "PLAY FROM HERE", "INSERT PHRASE 01", "REPEAT WHOLE ROW", "INSERT UNUSED PHRASE" } ++ KINDS ++ [_][]const u8{ "JUMP", "END" }));

    // where F7 cannot start the row, it is not in the list
    b.plays = false;
    b.st.seq_track = 0;
    b.st.seq_pos = 0;
    try b.expect("SW01 - ROW 00", &([_][]const u8{ "OPEN PHRASE", "OPEN WHOLE ROW", "DUPLICATE ROW AS NEW", "DUPLICATE PHRASE AS NEW", "REPEAT", "REPEAT WHOLE ROW", "INSERT UNUSED PHRASE", "DELETE" } ++ KINDS));
}

test "XXXIV.2b: SWM SONG at its limits - a lone end, a full list, every phrase placed" {
    const sm = try swmod.createTemplate(t.allocator, 1);
    defer sm.deinit();
    var b = Bench{ .plays = false };
    b.st.swm = sm;
    b.st.syncFaces();
    b.st.setPage(.song_swm);

    // an orderlist cannot BEGIN with a jump, and its only entry stays
    try t.expect(sm.setSeq(0, &.{0xFE}));
    try b.expect("SW01 - ROW 00", &([_][]const u8{ "OPEN WHOLE ROW", "DUPLICATE ROW AS NEW", "INSERT PHRASE 01", "REPEAT WHOLE ROW", "INSERT UNUSED PHRASE" } ++ KINDS));

    // 126 bytes: nothing goes in any more, on this track or as a row
    var long: [swmod.SEQ_MAX]u8 = @splat(1);
    long[long.len - 1] = 0xFE;
    try t.expect(sm.setSeq(0, &long));
    try b.expect("SW01 - ROW 00", &([_][]const u8{ "OPEN PHRASE", "OPEN WHOLE ROW", "DELETE" } ++ KINDS));
    b.st.seq_pos = long.len - 1;
    // (a JUMP is a byte longer than an END, so it has no room either)
    try b.says("nothing to list");

    // phrases 01-7F all placed: there is no unused one
    for (&long, 0..) |*x, i| x.* = @intCast(i + 1);
    try t.expect(sm.setSeq(0, long[0..100]));
    var rest: [30]u8 = undefined;
    for (&rest, 0..) |*x, i| x.* = if (i < 27) @intCast(i + 101) else 0xFE;
    try t.expect(sm.setSeq(1, rest[0..28]));
    b.st.seq_pos = 0;
    try b.expect("SW01 - ROW 00", &([_][]const u8{ "OPEN PHRASE", "OPEN WHOLE ROW", "REPEAT", "REPEAT WHOLE ROW", "DELETE" } ++ KINDS));

    // two SIDs: the matrix's own names
    const two = try swmod.createTemplate(t.allocator, 2);
    defer two.deinit();
    b.st.swm = two;
    b.st.seq_track = 4;
    try b.expect("2:2 - ROW 00", &([_][]const u8{ "OPEN PHRASE", "OPEN WHOLE ROW", "DUPLICATE ROW AS NEW", "DUPLICATE PHRASE AS NEW", "REPEAT", "REPEAT WHOLE ROW", "INSERT UNUSED PHRASE", "DELETE" } ++ KINDS));
}

test "XXXIV.2b: SWM SONG, the SUBTUNE line and the TEMPO pane, not the cell behind them" {
    const sm = try swmod.createTemplate(t.allocator, 1);
    defer sm.deinit();
    var b = Bench{};
    b.st.swm = sm;
    b.st.syncFaces();
    b.st.setPage(.song_swm);
    b.st.seq_on_subtune = true;
    for ([_]@TypeOf(b.st.seq_sub_stop){ .pick, .btn }) |s| {
        b.st.seq_sub_stop = s;
        try b.expect("SUBTUNE 1", &.{"NEW SUBTUNE"});
    }
    b.st.seq_sub_stop = .tempo;
    try b.expect("SUBTUNE 1", &.{ "FUNKTEMPO ON / OFF", "NEW SUBTUNE" });
    while (sm.addSubtune()) |_| {}
    try b.expect("SUBTUNE 1", &.{"FUNKTEMPO ON / OFF"});
    b.st.seq_sub_stop = .pick;
    try b.says("SHIFT+LEFT/RIGHT pick the subtune");

    b.st.seq_on_subtune = false;
    b.st.seq_on_tempo = true;
    try b.expect("TEMPO 01 - ROW 00", &.{"INSERT ROW ABOVE"}); // no program yet
    try t.expect(sm.setTempoTable(&.{ 6, 0x83 }));
    try b.expect("TEMPO 01 - ROW 00", &.{ "INSERT ROW BELOW", "INSERT ROW ABOVE", "DELETE ROW" });
    b.st.tempo_ed.row = 2; // the slot after the last one
    try b.expect("TEMPO 01 - ROW 02", &.{"INSERT ROW ABOVE"});
    b.st.tempo_ed.on_sel = true;
    try b.says("DOWN to a tempo row first");
}

test "XXXIV.2b: SONG, the order list and the CHANNELS" {
    const m = try itf.Module.createEmpty(t.allocator, "a");
    defer m.deinit();
    try t.expect(m.setOrders(&.{ 0, ordedit.SKIP, 1, ordedit.END }));
    var b = Bench{};
    b.st.module = m;
    b.st.syncFaces();
    b.st.setPage(.song);
    b.st.rig.it_channels = 4;
    b.st.rig.chips[0].model = .mos6581;

    const insert = [_][]const u8{ "PLAY FROM HERE", "REPEAT", "INSERT UNUSED PATTERN", "DELETE" };
    const on_pattern = [_][]const u8{ "OPEN PATTERN", "PLAY FROM HERE", "REPEAT" };
    const rest = [_][]const u8{ "INSERT UNUSED PATTERN", "DELETE", "SKIP MARK  +++", "END MARK  ---" };
    try b.expect("ORDER 000 - PATTERN 00", &(on_pattern ++ [_][]const u8{"DUPLICATE AS NEW"} ++ rest));
    // every unplaced pattern holds notes: 'N' has one, a copy has no room
    for (2..254) |p| {
        try m.materializePattern(p);
        m.patterns[p].cells[0].note = 60;
    }
    try b.expect("ORDER 000 - PATTERN 00", &(on_pattern ++ rest));
    m.patterns[77].cells[0].note = 0;
    try b.expect("ORDER 000 - PATTERN 00", &(on_pattern ++ [_][]const u8{"DUPLICATE AS NEW"} ++ rest));
    b.st.song.order = 1; // a mark opens nothing and is not itself again
    try b.expect("ORDER 001 - +++", &(insert ++ [_][]const u8{"END MARK  ---"}));
    b.st.song.order = 3;
    try b.expect("ORDER 003 - ---", &(insert ++ [_][]const u8{"SKIP MARK  +++"}));
    // one position left, and nothing to play
    try t.expect(m.setOrders(&.{ordedit.END}));
    b.st.song.order = 0;
    b.plays = false;
    try b.expect("ORDER 000 - ---", &.{ "REPEAT", "INSERT UNUSED PATTERN", "SKIP MARK  +++" });
    // the strip's ruler is not a position
    b.st.song.on_ruler = true;
    try b.says("DOWN to the order list first");
    b.st.song.on_ruler = false;

    b.st.song.panel = .channels;
    b.st.song.col = 1;
    for ([_]struct { u8, []const []const u8 }{
        .{ 32, &.{ "MUTE / UNMUTE", "PAN LEFT", "PAN RIGHT", "SURROUND" } },
        .{ 0, &.{ "MUTE / UNMUTE", "PAN CENTER", "PAN RIGHT", "SURROUND" } },
        .{ 0x80 | 100, &.{ "MUTE / UNMUTE", "PAN LEFT", "PAN CENTER", "PAN RIGHT" } },
    }) |c| {
        m.chan_pan[1] = c[0];
        for ([_]ordedit.ChanField{ .vol, .pan, .mute }) |f| {
            b.st.song.field = f; // the same list from any field of the row
            try b.expect("CHANNEL 02", c[1]);
        }
    }
    b.st.song.col = 4;
    b.st.song.field = .pan;
    try b.expect("SID CHIP 1", &.{ "PAN LEFT", "PAN RIGHT", "NEXT PAN STOP" });
    b.st.rig.chips[0].pan = 100;
    try b.expect("SID CHIP 1", &.{ "PAN LEFT", "PAN CENTER", "NEXT PAN STOP" });
}

test "XXXIV.2b: MIXER, every strip and every row of it" {
    const m = try itf.Module.createEmpty(t.allocator, "a");
    defer m.deinit();
    m.chan_pan[0] = 32;
    var b = Bench{};
    b.st.module = m;
    b.st.syncFaces();
    b.st.setPage(.mixer);
    b.st.rig.it_channels = 1;
    b.st.rig.chips[0].model = .mos6581;
    b.st.rig.dust[0].on = true;
    b.st.rig.dusk[0].on = true;
    // CH01, SID 1, DUST 1, DUSK 1, IT SUM, MASTER, DYN
    const go = struct {
        fn f(x: *Bench, strip: usize, slot: usize) void {
            x.st.mix_cur = .{ .strip = strip, .slot = slot };
        }
    }.f;
    const ms = [_][]const u8{ "MUTE / UNMUTE", "SOLO ON / OFF" };
    go(&b, 0, 0); // VOL has no neutral, and a centred PAN is at its own
    try b.expect("CHANNEL 01", &ms);
    go(&b, 0, 1);
    try b.expect("CHANNEL 01", &ms);
    m.chan_pan[0] = 10;
    try b.expect("CHANNEL 01", &(ms ++ [_][]const u8{"RESET VALUE"}));
    go(&b, 0, 2);
    try b.expect("CHANNEL 01", &ms);
    for ([_][]const u8{ "SID 1", "DUST 1", "DUSK 1", "IT SUM" }, 1..) |name, strip| {
        go(&b, strip, 0);
        try b.expect(name, &([_][]const u8{"FADER ON / OFF"} ++ ms)); // bypassed: a dead knob stays
    }
    b.room.chips[0].fader = .{ .on = true, .db = 3 };
    go(&b, 1, 0);
    try b.expect("SID 1", &([_][]const u8{"FADER ON / OFF"} ++ ms ++ [_][]const u8{"RESET VALUE"}));
    b.room.chips[0].fader.db = 0;
    try b.expect("SID 1", &([_][]const u8{"FADER ON / OFF"} ++ ms));
    go(&b, 1, 5);
    try b.expect("SID 1", &([_][]const u8{"EQ ON / OFF"} ++ ms));
    b.room.chips[0].eq = .{ .on = true, .lo_db = 3 };
    try b.expect("SID 1", &([_][]const u8{"EQ ON / OFF"} ++ ms ++ [_][]const u8{"RESET VALUE"}));
    // the output end is the mix itself: no mute, no solo
    go(&b, 5, 0);
    try b.expect("MASTER", &.{"FADER ON / OFF"});
    b.room.master.fader = .{ .on = true, .db = -2 };
    try b.expect("MASTER", &.{ "FADER ON / OFF", "RESET VALUE" });
    go(&b, 5, 1);
    try b.expect("MASTER", &.{"EQ ON / OFF"});
    go(&b, 6, 1);
    try b.expect("COMPRESSOR", &.{"COMPRESSOR ON / OFF"});
    b.room.comp = .{ .on = true, .thr_db = -40 };
    try b.expect("COMPRESSOR", &.{ "COMPRESSOR ON / OFF", "RESET VALUE" });
    go(&b, 6, 7);
    try b.expect("LIMITER", &.{"LIMITER ON / OFF"});
}

test "XXXIV.2b: MIXER FX, the sends, the units and their returns" {
    const m = try itf.Module.createEmpty(t.allocator, "a");
    defer m.deinit();
    var b = Bench{};
    b.st.module = m;
    b.st.syncFaces();
    b.st.setPage(.mixer_fx);
    b.st.rig.it_channels = 2;
    b.st.fx_face = 0;
    b.st.fx_cur = .{ .strip = 1, .slot = 1 };
    const ms = [_][]const u8{ "MUTE / UNMUTE", "SOLO ON / OFF" };
    // all strips send the same: nothing to copy
    try b.expect("CH02 -> REVERB", &([_][]const u8{"SEND ON / OFF"} ++ ms));
    b.room.setSends(.{ .chan = 1 }, .{ 0, 40, 0, 0 });
    try b.expect("CH02 -> REVERB", &([_][]const u8{ "SEND ON / OFF", "SAME AMOUNT ON ALL STRIPS" } ++ ms));
    b.st.fx_cur = .{ .strip = 2, .slot = 0 };
    try b.expect("IT SUM -> DELAY", &([_][]const u8{"SEND ON / OFF"} ++ ms));

    b.st.fx_face = 1;
    const all = "ALL RETURNS ALONE";
    b.room.fx.delay = .{ .on = false };
    b.st.fxset_cur = .{ .strip = 1, .slot = 1 };
    try b.expect("DELAY", &.{ "UNIT ON / OFF", all });
    b.room.fx.delay = .{ .on = true, .rows2 = 1 };
    try b.expect("DELAY", &.{ "UNIT ON / OFF", all, "RESET VALUE" });
    b.st.fxset_cur = .{ .strip = 0, .slot = 0 };
    try b.expect("DELAY - RETURN", &([_][]const u8{"METER IN / OUT"} ++ ms));
    b.st.fxset_cur.slot = 1;
    b.room.fx.delay.ret_db = -6;
    try b.expect("DELAY - RETURN", &([_][]const u8{"UNIT ON / OFF"} ++ ms ++ [_][]const u8{"RESET VALUE"}));
    b.st.fxset_cur.slot = 2;
    try b.expect("DELAY - RETURN", &ms);
    b.st.fxset_cur.slot = 5;
    try b.expect("DELAY - RETURN", &([_][]const u8{"EQ ON / OFF"} ++ ms));
}

test "XXXIV.2b: VISUALIZER says why it has no list" {
    var b = Bench{};
    b.st.setPage(.visualizer);
    try b.says("everything VISUALIZER can do is on this page");
}
