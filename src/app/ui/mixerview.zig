//! THE MIXER (M17, I.3b) — the console screen. One page: `CH01..CHnn`
//! then the live chips SCROLL on the left, and the OUTPUT SECTION —
//! IT-SUM · MASTER · DYN — is PINNED at the right edge in signal
//! order (SPLIT's rule: pinning, not panes; the one cursor walks
//! straight across the seam).
//!
//! Two layers, the house convention: the TEXT face carries every value
//! and state (names, dB, IT units, BYP/ON, M/S, the saved voice mutes)
//! so `--dump-screen --page mixer` sees the whole console; the PIXEL
//! face is the meters — one glowing bar per strip, PCM ice / SID amber
//! (the density strip's own palette), the chip's three ADSR minis, the
//! MASTER's L/R pair with the honest CLIP red, and the DYN tower's
//! GR bars HANGING from the top (I.3e). The meter zone's text cells
//! stay TRANSPARENT (ch == 0) — a space would punch a hole in the
//! pixels (GOTCHAS § movy).
//!
//! The reducer behind the keys is `mixedit.zig`; main.zig applies its
//! values through the same paths as every other editor. The EQ section
//! (I.3c) is four rows per strip — the ON/BYP state row over LO/MID/HI
//! — uniform across every MIXING strip (the M17 rule); the DYN tower
//! is a processor UNIT, self-labeled, its 8 rows the comp section
//! over the limiter's — because 8 more gutter rows would have starved
//! the meter zone at the 80x24 floor (the I.3e layout amendment).

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const movy = @import("movy");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const kb_mod = @import("keymap.zig");
const dsp = duet.audio.dsp;
const mixedit = @import("mixedit.zig");
const ordedit = @import("ordedit.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;

pub const STRIP_W: usize = 9; // columns per strip
pub const GUTTER: usize = 4; // the slot-name gutter on the left
const TITLE_ROW: usize = hud.BODY_TOP; // XXVIII A5: no rule under the header band
const ZONE_TOP: usize = TITLE_ROW + 2; // first meter row; zone ends at slotRow0-1
const SLOT_ROWS: usize = 8; // LVL · PAN · MUT · SOL · EQ · LO · MID · HI

fn slotRow0(h: usize) usize {
    return h - (SLOT_ROWS + 1); // the slot rows, the footer
}

/// The console's strip context, derived from the session state the
/// same way everywhere (draw, keys, dumps).
pub fn ctxOf(st: *const hud.State) mixedit.Ctx {
    var chips: [4]bool = @splat(false);
    var any = false;
    for (st.rig.chips, 0..) |c, i| {
        chips[i] = c.model != null;
        any = any or chips[i];
    }
    // an SWM session's chips live in the module, not the rig (the
    // either/or rule) — their strips still mix: the engine's fader
    // stages cover every drive source
    if (!any) {
        if (st.swm) |sm| {
            const n = @min(sm.tracks() / 3, 4);
            for (0..n) |i| chips[i] = true;
        }
    }
    var syn: [4]bool = @splat(false);
    for (st.rig.dust, 0..) |d, i| syn[i] = d.on;
    var dusk: [8]bool = @splat(false);
    for (st.rig.dusk, 0..) |d, i| dusk[i] = d.on;
    return .{
        .it_channels = if (st.module != null) st.rig.it_channels else 0,
        .chips = chips,
        .syn = syn, // XIII.b+: one strip per ARMED DUST slot
        .dusk = dusk, // XIV.b+: ... and per armed DUSK slot
        .has_module = st.module != null,
        .hop = st.chan_hop, // the pattern grid's own CH-HOP stride
    };
}

/// How many scroll-region strips fit beside the pin.
pub fn visibleStrips(st: *const hud.State, w: usize) usize {
    const pin = mixedit.pinnedCount(ctxOf(st));
    const pin_w = pin * STRIP_W + 1;
    if (w <= GUTTER + pin_w + STRIP_W) return 1;
    return (w - GUTTER - pin_w) / STRIP_W;
}

/// CURSOR-FOLLOW for the console's horizontal scroll — `hud.clampChanScroll`
/// one page over, and it exists for the reason that one does: **the
/// derivation the screen depends on has to belong to a road every cursor
/// move takes, not to one key handler.**
///
/// It used to live inline in `mixerNav`'s `.moved` branch, which covered
/// the walk and nothing else — so IX.4's zone jump moved the cursor onto
/// a chip strip sixteen faders off-screen and the cursor simply vanished
/// (m64: *"the cursor gets invisible, cause the SID columns are not
/// visible"*). Called once a frame now, and by the dump path, so every
/// road that can move `mix_cur` is covered by construction.
///
/// The PIN never scrolls: the output section is always on screen, which
/// is what makes crossing the seam free. A cursor inside it only has to
/// leave the scroll region alone.
pub fn clampMixScroll(st: *hud.State, w: usize) void {
    const ctx = ctxOf(st);
    var buf: [mixedit.MAX_STRIPS]mixedit.StripRef = undefined;
    const n_scroll = mixedit.strips(ctx, &buf).len - mixedit.pinnedCount(ctx);
    const vis = @min(visibleStrips(st, w), n_scroll);
    if (st.mix_cur.strip < n_scroll) {
        if (st.mix_cur.strip < st.mix_scroll) st.mix_scroll = st.mix_cur.strip;
        if (st.mix_cur.strip >= st.mix_scroll + vis)
            st.mix_scroll = st.mix_cur.strip + 1 - vis;
    }
    // ... and never leave the region scrolled past its own end (the
    // strip count shrinks under it when IT CHANNELS drops or a chip
    // parks — the rack's own s53 lesson)
    if (st.mix_scroll + vis > n_scroll) st.mix_scroll = n_scroll -| vis;
}

fn stripName(st: *const hud.State, ref: mixedit.StripRef, buf: *[10]u8) []const u8 {
    return switch (ref) {
        .chan => |c| std.fmt.bufPrint(buf, "CH{d:0>2}", .{c + 1}) catch "CH",
        .chip => |c| blk: {
            buf[0] = 'S';
            buf[1] = 'I';
            buf[2] = 'D';
            buf[3] = '1' + c;
            buf[4] = ' ';
            // the three SAVED voice mutes (the .zon's bits) as dots
            for (0..3) |v| {
                const bit = @as(u16, 1) << @intCast(c * 3 + v);
                buf[5 + v] = if (st.mix_sid_mute & bit != 0) 'x' else '.';
            }
            break :blk buf[0..8];
        },
        // XIII.b+ — the slot AND the patch it is pointed at, because
        // balancing two synths starts with knowing which is which. The
        // slot half wears the s93 rename (DUST1..4 / DUSK1..8), which
        // spent the bank letter's column: the patch rides as the BARE
        // hex byte, the grid's own ins-column idiom — the word already
        // names the bank a strip of that kind can point at.
        .syn => |s| std.fmt.bufPrint(buf, "DUST{d} {X:0>2}", .{
            s + 1,
            @as(u16, st.rig.dust[s].patch) + 1,
        }) catch "DUST",
        .dusk => |s| std.fmt.bufPrint(buf, "DUSK{d} {X:0>2}", .{
            s + 1,
            @as(u16, st.rig.dusk[s].patch) + 1,
        }) catch "DUSK",
        .it_sum => "IT SUM",
        .master => "MASTER",
        .dyn => "DYN",
    };
}

fn panText9(pan: i8, buf: *[9]u8) []const u8 {
    if (pan == 0) return "MID";
    if (pan < 0)
        return std.fmt.bufPrint(buf, "L{d}", .{@as(i16, -pan)}) catch "L";
    return std.fmt.bufPrint(buf, "R{d}", .{@as(i16, pan)}) catch "R";
}

/// A strip's EQ knobs, wherever its room slot lives.
fn eqKnobs(st: *const hud.State, ref: mixedit.StripRef) dsp.Eq {
    return switch (ref) {
        .chan => |c| st.mix_room.chan_eq[c],
        .chip => |c| st.mix_room.chips[c].eq,
        .syn => |s| st.mix_room.dust[s].eq,
        .dusk => |s| st.mix_room.dusk[s].eq,
        .it_sum => st.mix_room.it_sum.eq,
        .master => st.mix_room.master.eq,
        .dyn => .{}, // the tower has no EQ; its sections dim themselves
    };
}

/// The DYN tower's 3-char row labels — the tower is SELF-LABELED: the
/// left gutter names the COMMON strip shape, which these rows are not.
fn dynLabel(slot: mixedit.Slot) []const u8 {
    return switch (slot) {
        .comp => "CMP",
        .comp_thr => "THR",
        .comp_rat => "RAT",
        .comp_atk => "ATK",
        .comp_rel => "REL",
        .comp_mk => "MK",
        .lim => "LIM",
        .lim_ceil => "CEI",
        else => "",
    };
}

/// The slot's value text for one strip (the dump face's truth).
fn slotText(
    st: *const hud.State,
    ref: mixedit.StripRef,
    slot: mixedit.Slot,
    buf: *[9]u8,
) []const u8 {
    const m = st.module;
    switch (slot) {
        .vol => switch (ref) {
            .chan => |c| return std.fmt.bufPrint(buf, "{d}", .{
                if (m) |mm| mm.chan_vol[c] else 0,
            }) catch "?",
            else => return "",
        },
        .fader => {
            const f = switch (ref) {
                .it_sum => st.mix_room.it_sum.fader,
                .master => st.mix_room.master.fader,
                .chip => |c| st.mix_room.chips[c].fader,
                .syn => |s| st.mix_room.dust[s].fader,
                .dusk => |s| st.mix_room.dusk[s].fader,
                .chan, .dyn => return "",
            };
            var fb: [6]u8 = undefined;
            const t = mixedit.faderText(f, &fb);
            @memcpy(buf[0..t.len], t);
            return buf[0..t.len];
        },
        .pan => switch (ref) {
            .chan => |c| {
                const raw = (if (m) |mm| mm.chan_pan[c] else 32) & 0x7f;
                if (raw == ordedit.PAN_SURROUND) return "SUR";
                return std.fmt.bufPrint(buf, "{d}", .{raw}) catch "?";
            },
            .chip => |c| return panText9(st.mix_chip_pan[c], buf),
            // the ROOM's pot (XIII.b+), drawn in the chip pot's dialect
            .syn => |s| return panText9(st.mix_room.dust_pan[s], buf),
            // ... and DUSK's BALANCE (XIV.b+) wears the same face: the
            // number's meaning differs (the hint says so), not its text
            .dusk => |s| return panText9(st.mix_room.dusk_bal[s], buf),
            else => return "",
        },
        .mute => switch (ref) {
            .chan => |c| return if (m != null and
                m.?.chan_pan[c] & ordedit.PAN_MUTE_BIT != 0) "MUTE" else "off",
            .chip => |c| return if (st.mix_strip_mute[1 + c]) "MUTE" else "off",
            .syn => |s| return if (st.mix_strip_mute[mixedit.synStripIndex(s)])
                "MUTE"
            else
                "off",
            .dusk => |s| return if (st.mix_strip_mute[mixedit.duskStripIndex(s)])
                "MUTE"
            else
                "off",
            .it_sum => return if (st.mix_strip_mute[0]) "MUTE" else "off",
            .master, .dyn => return "",
        },
        .solo => switch (ref) {
            .chan => |c| return if (st.mix_solo_chans >> @intCast(c) & 1 == 1)
                "SOLO"
            else
                "-",
            .chip => |c| {
                if (st.mix_solo_strips >> @intCast(1 + c) & 1 == 1) return "SOLO";
                // a VOICE solo (s118) — an SW track's own bit, or a
                // bound SD column's channel solo: the three voices as
                // dots, 's' where the solo is, the NAME row's idiom
                var any = false;
                for (0..3) |v| {
                    const on = st.voiceSoloed(c, v);
                    buf[v] = if (on) 's' else '.';
                    any = any or on;
                }
                return if (any) buf[0..3] else "-";
            },
            .syn => |s| return if (st.mix_solo_strips >>
                @intCast(mixedit.synStripIndex(s)) & 1 == 1)
                "SOLO"
            else
                "-",
            .dusk => |s| return if (st.mix_solo_strips >>
                @intCast(mixedit.duskStripIndex(s)) & 1 == 1)
                "SOLO"
            else
                "-",
            .it_sum => return if (st.mix_solo_strips & 1 == 1) "SOLO" else "-",
            .master, .dyn => return "",
        },
        // the EQ section (I.3c): the state as TEXT (the s27 rule) over
        // the three bands in signed whole dB
        .eq => return if (eqKnobs(st, ref).on) "ON" else "BYP",
        .eq_lo, .eq_mid, .eq_hi => {
            const e = eqKnobs(st, ref);
            const db = switch (slot) {
                .eq_lo => e.lo_db,
                .eq_mid => e.mid_db,
                else => e.hi_db,
            };
            var bb: [6]u8 = undefined;
            const t = mixedit.bandText(db, &bb);
            @memcpy(buf[0..t.len], t);
            return buf[0..t.len];
        },
        // the DYN tower (I.3e): state rows carry the LIVE gain
        // reduction as text (the GR meter's twin — a number can only
        // mean ON), knob rows their value in the knob's own dialect
        .comp => {
            var sb: [6]u8 = undefined;
            const t = mixedit.dynStateText(st.mix_room.comp.on, st.mix_gr_comp, &sb);
            @memcpy(buf[0..t.len], t);
            return buf[0..t.len];
        },
        .lim => {
            var sb: [6]u8 = undefined;
            const t = mixedit.dynStateText(st.mix_room.lim.on, st.mix_gr_lim, &sb);
            @memcpy(buf[0..t.len], t);
            return buf[0..t.len];
        },
        .comp_thr, .comp_rat, .comp_atk, .comp_rel, .comp_mk, .lim_ceil => {
            const c = st.mix_room.comp;
            const v: f32 = switch (slot) {
                .comp_thr => c.thr_db,
                .comp_rat => c.ratio,
                .comp_atk => c.atk_ms,
                .comp_rel => c.rel_ms,
                .comp_mk => c.mk_db,
                else => st.mix_room.lim.ceil_db,
            };
            var vb: [6]u8 = undefined;
            const t = mixedit.dynValText(slot, v, &vb);
            @memcpy(buf[0..t.len], t);
            return buf[0..t.len];
        },
    }
}

/// Which slot of the walk a display row shows for this strip kind
/// (row 0 = LVL, 1 = PAN, 2 = MUT, 3 = SOL, 4..7 = the EQ section —
/// the gutter's order). The DYN tower is its own 8 rows, 1:1 with its
/// walk — self-labeled, so the gutter does not apply there.
fn slotAtRow(ref: mixedit.StripRef, row: usize) ?mixedit.Slot {
    if (ref == .dyn) {
        const sl = mixedit.slotsOf(ref);
        return if (row < sl.len) sl[row] else null;
    }
    switch (row) {
        // the EQ section is UNIFORM (M17: every strip, one shape)
        4 => return .eq,
        5 => return .eq_lo,
        6 => return .eq_mid,
        7 => return .eq_hi,
        else => {},
    }
    const sl = mixedit.slotsOf(ref);
    return switch (ref) {
        .chan => if (row < 4) sl[row] else null, // vol,pan,mute,solo
        .chip, .syn, .dusk => if (row < 4) sl[row] else null, // fader,pan,mute,solo
        .it_sum => switch (row) {
            0 => .fader,
            2 => .mute,
            3 => .solo,
            else => null, // no pan pot on the sum (I.3f: width, maybe)
        },
        .master => if (row == 0) .fader else null,
        .dyn => unreachable,
    };
}

/// The walk index of a display row's slot (for cursor comparison).
fn walkIndexOf(ref: mixedit.StripRef, slot: mixedit.Slot) usize {
    for (mixedit.slotsOf(ref), 0..) |s, i| {
        if (s == slot) return i;
    }
    return 0;
}

pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    const h = c.h;
    hud.drawHeader(c, st);

    const ctx = ctxOf(st);
    var sbuf: [mixedit.MAX_STRIPS]mixedit.StripRef = undefined;
    const list = mixedit.strips(ctx, &sbuf);
    const pin = mixedit.pinnedCount(ctx);
    const n_scroll = list.len - pin;
    const vis = @min(visibleStrips(st, c.w), n_scroll);
    const first = @min(st.mix_scroll, n_scroll -| vis);
    const pin_x = c.w - pin * STRIP_W;

    // the slot-name gutter (LVL covers both the song's VOL and the
    // room's dB fader — the cell's text says which it is)
    const r0 = slotRow0(h);
    c.putStr(0, r0, "LVL ", theme.text_dim, theme.bg);
    c.putStr(0, r0 + 1, "PAN ", theme.text_dim, theme.bg);
    c.putStr(0, r0 + 2, "MUT ", theme.text_dim, theme.bg);
    c.putStr(0, r0 + 3, "SOL ", theme.text_dim, theme.bg);
    c.putStr(0, r0 + 4, "EQ  ", theme.text_dim, theme.bg);
    c.putStr(0, r0 + 5, "LO  ", theme.text_dim, theme.bg);
    c.putStr(0, r0 + 6, "MID ", theme.text_dim, theme.bg);
    c.putStr(0, r0 + 7, "HI  ", theme.text_dim, theme.bg);

    // the LEFT arrow when the region holds more than it shows; the
    // right one waits for the seam (below) — it lives in the same cell
    if (first > 0) c.put(GUTTER - 1, TITLE_ROW, '<', theme.accent, theme.bg);

    var slot_i: usize = 0;
    while (slot_i < vis + pin) : (slot_i += 1) {
        const li = if (slot_i < vis) first + slot_i else n_scroll + (slot_i - vis);
        const x = if (slot_i < vis)
            GUTTER + slot_i * STRIP_W
        else
            pin_x + (slot_i - vis) * STRIP_W;
        drawStrip(c, st, list[li], li, x);
    }
    // the seam: one dim rule between the scroll region and the pin
    var y: usize = TITLE_ROW;
    while (y < h - 1) : (y += 1) c.put(pin_x - 1, y, '│', theme.sep, theme.bg);
    // ... and THEN the right arrow, into the seam's top cell. It was
    // drawn before the rule for two sessions, which painted over it
    // every frame: the left arrow stood alone in its own gutter and
    // looked like the only one there was (m64, s71).
    if (first + vis < n_scroll)
        c.put(pin_x - 1, TITLE_ROW, '>', theme.accent, theme.bg);

    footer(c, st, list, ctx);
}

fn drawStrip(
    c: *TextCanvas,
    st: *const hud.State,
    ref: mixedit.StripRef,
    list_idx: usize,
    x: usize,
) void {
    const h = c.h;
    const selected = st.mix_cur.strip == list_idx;
    var nbuf: [10]u8 = undefined;
    const name = stripName(st, ref, &nbuf);
    const nx = x + (STRIP_W -| name.len) / 2;
    c.putStr(
        nx,
        TITLE_ROW,
        name,
        if (selected) theme.accent_hot else theme.text,
        theme.bg,
    );
    if (ref == .chip) {
        // the saved voice mutes wear the traffic red ('x' = muted)
        for (0..3) |v| {
            const ch: u8 = name[5 + v];
            if (ch == 'x') c.put(
                nx + 5 + v,
                TITLE_ROW,
                'x',
                theme.mute_red,
                theme.bg,
            );
        }
    }
    c.putRepeat(x, TITLE_ROW + 1, STRIP_W - 1, '─', theme.sep, theme.bg);

    // the meter zone stays untouched (transparent for the pixels)

    const r0 = slotRow0(h);
    const eq_on = eqKnobs(st, ref).on;
    var row: usize = 0;
    while (row < SLOT_ROWS) : (row += 1) {
        const slot = slotAtRow(ref, row) orelse {
            var dash: [STRIP_W]u8 = @splat(' ');
            dash[3] = '-';
            c.putStr(x, r0 + row, &dash, theme.text_dim, theme.bg);
            continue;
        };
        var vbuf: [9]u8 = undefined;
        const txt = slotText(st, ref, slot, &vbuf);
        const on_cursor = selected and
            st.mix_cur.slot == walkIndexOfPub(ref, slot);
        if (ref == .dyn) {
            // the tower is SELF-LABELED: "THR  -18" — label dim, value
            // bright, the whole row dims with its section's bypass
            // (the words still carry the state, the s27 rule)
            const label = dynLabel(slot);
            const sec_on = if (mixedit.isCompSlot(slot))
                st.mix_room.comp.on
            else
                st.mix_room.lim.on;
            // A STATE ROW'S OWN WORD IS NEVER DIM (s67, m64: *"this BYP
            // should be visible, and always in the brighter color like
            // on the mixer channels"*). `BYP` is the news on a bypassed
            // section — the fader rows have always drawn it bright, and
            // the sections drew theirs in the label's own blue.
            const is_state = slot == .comp or slot == .lim;
            var cell: [STRIP_W]u8 = @splat(' ');
            @memcpy(cell[1 .. 1 + label.len], label);
            // usize, spelled out: @min against the comptime bound 4
            // NARROWS the result to u3, and `5 + n` then overflows a
            // u3 at n = 3 (GOTCHAS § Zig 0.15 — the old generic cell
            // path survives the same pattern only because 1 + 6 lands
            // exactly on u3's ceiling)
            const n: usize = @min(txt.len, cell.len - 5);
            @memcpy(cell[5 .. 5 + n], txt[0..n]);
            if (on_cursor) {
                c.putStr(x, r0 + row, &cell, theme.focus_fg, theme.focus_bg);
            } else {
                c.putStr(x, r0 + row, cell[0..5], theme.text_dim, theme.bg);
                c.putStr(
                    x + 5,
                    r0 + row,
                    cell[5..],
                    if (sec_on or is_state) theme.text else theme.value_off,
                    theme.bg,
                );
            }
            continue;
        }
        // the traffic colours: MUTED red, SOLO green (m64)
        const state_col: ?theme.Rgb = switch (slot) {
            .mute => if (std.mem.eql(u8, txt, "MUTE")) theme.mute_red else null,
            .solo => if (std.mem.eql(u8, txt, "SOLO")) theme.solo_green else null,
            else => null,
        };
        // a bypassed EQ's rows go dim — but the WORDS carry the state
        // ("BYP"), colour is never the only channel (the s27 rule)
        // ... and the same rule on a strip: `.eq` is the section's own
        // word, so it stays bright; the three BANDS under it recede.
        const dimmed = switch (slot) {
            .eq_lo, .eq_mid, .eq_hi => !eq_on,
            else => false,
        };
        const base: theme.Rgb = if (dimmed) theme.value_off else theme.text;
        const fg = if (on_cursor) theme.focus_fg else (state_col orelse base);
        const bg = if (on_cursor) theme.focus_bg else theme.bg;
        // pad the cell so the cursor reads as a block, not a word
        var cell: [STRIP_W]u8 = @splat(' ');
        const n = @min(txt.len, cell.len - 3);
        @memcpy(cell[1 .. 1 + n], txt[0..n]);
        c.putStr(x, r0 + row, &cell, fg, bg);
    }
}

// walkIndexOf, callable from drawStrip (kept fn-local above for tests)
fn walkIndexOfPub(ref: mixedit.StripRef, slot: mixedit.Slot) usize {
    return walkIndexOf(ref, slot);
}

fn footer(
    c: *TextCanvas,
    st: *const hud.State,
    list: []const mixedit.StripRef,
    ctx: mixedit.Ctx,
) void {
    _ = ctx;
    c.fillRow(c.h - 1, theme.text, theme.header_bg);
    // the hint teaches the cursor's slot (the UI must explain itself)
    const hint: []const u8 = blk: {
        if (st.mix_cur.strip >= list.len) break :blk "";
        const ref = list[st.mix_cur.strip];
        const sl = mixedit.slotsOf(ref);
        const slot = sl[@min(st.mix_cur.slot, sl.len - 1)];
        break :blk switch (slot) {
            .vol => "VOL 0-64: the channel's own volume  +/- 1  SH+UP/DN 8  m/s mute/solo",
            .pan => switch (ref) {
                .chan => "PAN 0-64: the channel's own pan  +/- nudge  SH+UP/DN coarse  0 centres",
                .syn => "this synth's PAN L100..R100  +/- 5  SH+UP/DN 20  0 centres",
                .dusk => "stereo BALANCE L100..R100: far side turns down  +/-5  SH+UP/DN 20  0 centres",
                else => "chip PAN L100..R100  +/- 5  SH+UP/DN 20  0 centres  (also on the SONG page)",
            },
            .fader => "mixer fader dB  +/- 0.5  SH+UP/DN 3.0  ENTER bypass  0 = 0dB  (nudge ARMS)",
            .mute => "ENTER/m toggle MUTE",
            .solo => "ENTER/s toggle SOLO (never saved)",
            .eq => "3-band EQ (the mixer's)  ENTER/b bypass  0 flat  nudge ARMS",
            .eq_lo => "LOW shelf 120 Hz  +/-1 dB  SH+UP/DN 3  0 flat  ENTER byp",
            .eq_mid => "MID peak 1.2 kHz  +/-1 dB  SH+UP/DN 3  0 flat  ENTER byp",
            .eq_hi => "HIGH shelf 8 kHz  +/-1 dB  SH+UP/DN 3  0 flat  ENTER byp",
            .comp => "master COMP (after the fader)  ENTER/b bypass  0 defaults  the bar shows the squeeze",
            .comp_thr => "COMP threshold dB: where reduction starts  +/-1  SH+UP/DN 6  0 = -18",
            .comp_rat => "COMP ratio: dB in per dB out above THR  +/- walk 1.5..20  (6 dB soft knee)",
            .comp_atk => "COMP attack ms  +/- walk 0.1..30 - slower lets transients punch through",
            .comp_rel => "COMP release ms  +/- walk 50..1600 - how fast the gain comes back",
            .comp_mk => "COMP makeup dB after reduction  +/-0.5  SH+UP/DN 3  0 = none",
            .lim => "master LIMITER: silent until the ceiling, then a brickwall  ENTER/b bypass",
            .lim_ceil => "LIM ceiling dB - output NEVER passes this  +/-0.1  SH+UP/DN 1  0 = -0.3",
        };
    };
    c.putStr(1, c.h - 1, hint, theme.text, theme.header_bg);
    const tw = hud.drawTimeChip(c, st);
    var pb: [kb_mod.PAIR_MAX]u8 = undefined;
    var tb: [64]u8 = undefined;
    const zones: []const u8 = if (st.km) |km| km.pair(.zone_prev, .zone_next, &pb) else "";
    const tag: []const u8 = if (zones.len > 0) std.fmt.bufPrint(&tb, "{s} jumps sections", .{zones}) catch "" else "";
    // the mixer's left text is the SLOT hint, not the key hint
    hud.drawCommandsTag(c, tag, 1 + hint.len, tw);
}

// -------------------------------------------------------------- pixels

fn barColumn(
    f: *movy.Frame,
    x: i32,
    w: i32,
    top_px: i32,
    bot_px: i32,
    level: f32,
    lo: theme.V3,
    hi: theme.V3,
) void {
    const zone: f32 = @floatFromInt(bot_px - top_px);
    // the GHOST: the full-height bar at theme.mix_ghost — silence
    // shows the meter's shape, not an empty lane (m64)
    var gy: i32 = top_px;
    while (gy < bot_px) : (gy += 1) {
        const gfrac = @as(f32, @floatFromInt(bot_px - gy)) / zone;
        const gcol = theme.mixV3(lo, hi, gfrac).scale(theme.mix_ghost);
        var gx: i32 = x;
        while (gx < x + w) : (gx += 1) f.px(gx, gy, gcol);
    }
    const lv = std.math.pow(f32, std.math.clamp(level, 0, 1), theme.mix_gamma);
    const bar: i32 = @intFromFloat(lv * zone);
    if (bar <= 0) return;
    var yy: i32 = bot_px - bar;
    while (yy < bot_px) : (yy += 1) {
        const frac = @as(f32, @floatFromInt(bot_px - yy)) / zone;
        const col = theme.mixV3(lo, hi, frac);
        var xx: i32 = x;
        while (xx < x + w) : (xx += 1) f.px(xx, yy, col);
    }
    // glow the TOP EDGE, never the area (theme.mix_glow_top)
    const tip = theme.mixV3(lo, hi, lv).scale(theme.mix_glow_top);
    var xx: i32 = x;
    while (xx < x + w) : (xx += 1) f.gpx(xx, bot_px - bar, tip);
}

/// A HANGING bar — gain reduction grows DOWN from the top, the
/// console GR needle upside down on purpose. Same ghost, same
/// tip-only glow; the scale is dB linear (GR is already log domain).
fn grLane(
    f: *movy.Frame,
    x: i32,
    w: i32,
    top_px: i32,
    bot_px: i32,
    gr_db: f32,
    lo: theme.V3,
    hi: theme.V3,
) void {
    const zone: f32 = @floatFromInt(bot_px - top_px);
    var gy: i32 = top_px;
    while (gy < bot_px) : (gy += 1) {
        const gfrac = @as(f32, @floatFromInt(gy - top_px)) / zone;
        const gcol = theme.mixV3(lo, hi, gfrac).scale(theme.mix_ghost);
        var gx: i32 = x;
        while (gx < x + w) : (gx += 1) f.px(gx, gy, gcol);
    }
    const lv = std.math.clamp(gr_db / theme.mix_gr_range_db, 0, 1);
    const bar: i32 = @intFromFloat(lv * zone);
    if (bar <= 0) return;
    var yy: i32 = top_px;
    while (yy < top_px + bar) : (yy += 1) {
        const frac = @as(f32, @floatFromInt(yy - top_px)) / zone;
        const col = theme.mixV3(lo, hi, frac);
        var xx: i32 = x;
        while (xx < x + w) : (xx += 1) f.px(xx, yy, col);
    }
    const tip = theme.mixV3(lo, hi, lv).scale(theme.mix_glow_gr);
    var xx: i32 = x;
    while (xx < x + w) : (xx += 1) f.gpx(xx, top_px + bar - 1, tip);
}

pub fn drawPixels(f: *movy.Frame, st: *const hud.State) void {
    if (st.page() != .mixer) return;
    const w: usize = @intCast(f.w);
    const rows: usize = @intCast(@divTrunc(f.h, 2));
    if (rows < 20) return;

    const ctx = ctxOf(st);
    var sbuf: [mixedit.MAX_STRIPS]mixedit.StripRef = undefined;
    const list = mixedit.strips(ctx, &sbuf);
    const pin = mixedit.pinnedCount(ctx);
    const n_scroll = list.len - pin;
    const vis = @min(visibleStrips(st, w), n_scroll);
    const first = @min(st.mix_scroll, n_scroll -| vis);
    const pin_x = w - pin * STRIP_W;

    const top_px: i32 = @intCast(ZONE_TOP * 2);
    const bot_px: i32 = @intCast((slotRow0(rows) - 1) * 2);

    var slot_i: usize = 0;
    while (slot_i < vis + pin) : (slot_i += 1) {
        const li = if (slot_i < vis) first + slot_i else n_scroll + (slot_i - vis);
        const x: i32 = @intCast(if (slot_i < vis)
            GUTTER + slot_i * STRIP_W
        else
            pin_x + (slot_i - vis) * STRIP_W);

        switch (list[li]) {
            .chan => |ch| barColumn(
                f,
                x + 2,
                5,
                top_px,
                bot_px,
                st.mix_ch_level[ch],
                theme.STRIP_PCM_LO,
                theme.STRIP_PCM_HI,
            ),
            .chip => |ci| {
                barColumn(f, x + 1, 3, top_px, bot_px, st.mix_chip_level[ci], theme.STRIP_SID_LO, theme.STRIP_SID_HI);
                // the three ADSR minis — real envelope counters
                for (0..3) |v| {
                    barColumn(
                        f,
                        x + 5 + @as(i32, @intCast(v)),
                        1,
                        top_px,
                        bot_px,
                        st.mix_chip_env[ci][v],
                        theme.STRIP_SID_LO,
                        theme.MIX_ADSR,
                    );
                }
            },
            // XIII.b+ — the chip strip's shape with ONE envelope beside
            // the level: a DUST slot is a whole chip, and what its three
            // voices are doing together is what the rack publishes
            .syn => |sl| {
                barColumn(f, x + 1, 3, top_px, bot_px, st.mix_syn_level[sl], theme.STRIP_SYN_LO, theme.STRIP_SYN_HI);
                barColumn(f, x + 5, 3, top_px, bot_px, st.mix_syn_env[sl], theme.STRIP_SYN_LO, theme.MIX_SYN_ADSR);
            },
            // XIV.b+ — DUSK's twin pair in its own rose: the strip's
            // level beside the software ladder's loudest instance
            .dusk => |sl| {
                barColumn(f, x + 1, 3, top_px, bot_px, st.mix_dusk_level[sl], theme.STRIP_DUSK_LO, theme.STRIP_DUSK_HI);
                barColumn(f, x + 5, 3, top_px, bot_px, st.mix_dusk_env[sl], theme.STRIP_DUSK_LO, theme.MIX_DUSK_ADSR);
            },
            .it_sum => barColumn(
                f,
                x + 2,
                5,
                top_px,
                bot_px,
                st.mix_sum_level,
                theme.STRIP_PCM_LO,
                theme.STRIP_PCM_HI,
            ),
            .master => {
                barColumn(f, x + 1, 3, top_px, bot_px, st.mix_master_l, theme.MIX_MASTER_LO, theme.MIX_MASTER_HI);
                barColumn(f, x + 5, 3, top_px, bot_px, st.mix_master_r, theme.MIX_MASTER_LO, theme.MIX_MASTER_HI);
                if (st.mix_clip) {
                    var xx: i32 = x + 1;
                    while (xx < x + 8) : (xx += 1) {
                        f.px(xx, top_px, theme.MIX_CLIP);
                        f.gpx(xx, top_px, theme.MIX_CLIP.scale(theme.mix_glow_clip));
                    }
                }
            },
            // the DYN tower: the GR meters HANG from the top — the
            // comp's wide orange lane, the limiter's narrow red one
            .dyn => {
                grLane(f, x + 1, 4, top_px, bot_px, st.mix_gr_comp, theme.MIX_GR_LO, theme.MIX_GR_HI);
                grLane(f, x + 6, 2, top_px, bot_px, st.mix_gr_lim, theme.MIX_GRL_LO, theme.MIX_GRL_HI);
            },
        }
    }
}
