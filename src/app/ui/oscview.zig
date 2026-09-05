//! THE SCOPE PANEL (XVIII) — one probed source, drawn where you are
//! already looking.
//!
//! A BAND, NOT A POPUP. It takes no key but ESC: the cursor stays in
//! the editor, SHIFT+arrows keeps dialing, and the beam runs while you
//! work. That is the whole point of arming it with a key of its own —
//! m64's own reason for the OSC button. It docks to the BOTTOM of the
//! working pane (the editor's on the instruments page, the grid's on
//! the pattern page) so it never covers the field the cursor is on.
//!
//! TWO LAYERS, like every graph in this tracker: the frame, the labels
//! and the readout are TEXT; the beam is PIXELS, drawn through the
//! cells the text pass deliberately leaves transparent (canvas.zig —
//! `ch == 0` shows the pixel layer). The sample editor's waveform and
//! the envelope graph are the same trick on the same page.
//!
//! The engine is `scope.zig` and it is shared with the visualizer; the
//! samples come from the probe ring (`audio/tap.zig`), which only ever
//! moves while this panel is up.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const movy = @import("movy");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const scope = @import("scope.zig");
const widgets = @import("widgets.zig");
const itf = duet.it.format;
const dust = duet.sid.dust; // XVIII.d: the mod strip's packing
const TextCanvas = @import("canvas.zig").TextCanvas;

pub const Box = struct { x: usize, y: usize, w: usize, h: usize };

/// The device rate the timebase reasons in. Every DUET render road is
/// 48 kHz (internal_docs/GOTCHAS.md — never measure a wav assuming 44100).
const RATE: u32 = 48000;

/// THE FLOOR: below this a window is residue, not signal (-64 dBFS).
/// The auto-gain has 24x of climb in it for quiet material, which is
/// what makes a scope readable — and what turns a dead note's last
/// bit into a full-height smear if nothing says stop.
pub const SILENCE: f32 = 0.0006;

/// THE HELD SCALE'S COLD START (s142): the level HOLD takes when no
/// note has sounded since the probe woke — the level law's reference
/// plateau, -14.5 dBFS, where a full song and a full chip land
/// (internal_docs/SETTLED.md § THE LEVEL LAW). The readout says it.
pub const HOLD_DEFAULT: f32 = 0.1875;

/// WHERE THE BAND SITS. Null = this screen has no room for it (the
/// caller says so on the status line rather than drawing a sliver).
pub fn band(st: *const hud.State, cw: usize, ch: usize) ?Box {
    const h = st.oscBandRows(cw, ch);
    if (h == 0) return null;
    // THE BAND OWNS THE BOTTOM, full width. Its last row IS the footer
    // bar while it is up — the readout ends the screen the way the
    // transport hints do, so nothing above it has to move twice and no
    // strip of empty rows appears under it. It reaches under the rack
    // list too (m64, s115): by the time the band starts, the list has
    // already ended — the pane is SHORTER — so a narrower band would
    // only leave a hole where a wider beam fits.
    if (cw <= 10) return null;
    return .{ .x = 1, .y = ch - h, .w = cw - 2, .h = h };
}

/// THE HEIGHT THE FACE MAY USE — `hud.State.oscPaneH`, re-exported
/// here because this is where a reader looks for it. The row
/// arithmetic lives on the State so the PIXEL passes can ask it too.
pub fn paneH(st: *const hud.State, cw: usize, ch: usize) usize {
    return st.oscPaneH(cw, ch);
}

/// Does this band actually carry the strip? (It is dropped when the
/// screen could not spare the rows — see `band`.)
fn hasStrip(st: *const hud.State, b: Box) bool {
    return st.osc_mod_on and b.h >= hud.OSC_BAND_SHORT + hud.OSC_MOD_ROWS;
}

/// The beam's own box inside the band (text cells).
fn beamBox(st: *const hud.State, b: Box) Box {
    const taken: usize = 2 + (if (hasStrip(st, b)) hud.OSC_MOD_ROWS else 0);
    return .{ .x = b.x + 1, .y = b.y + 1, .w = b.w -| 2, .h = b.h -| taken };
}

/// The strip's tracks, under the beam and over the readout.
fn stripBox(st: *const hud.State, b: Box) ?Box {
    if (!hasStrip(st, b)) return null;
    // ... the label row sits above these two
    return .{ .x = b.x + 1, .y = b.y + b.h - 3, .w = b.w -| 2, .h = 2 };
}

/// One LFO lane's width in cells — four lanes share the strip, with
/// the ENV bars taking the tail.
fn laneCells(sb: Box) usize {
    const room = sb.w -| (5 + ENV_CELLS);
    return @max(room / dust.MOD_STRIP_LFOS, 6);
}
const ENV_CELLS: usize = 14;

/// How many mod envelopes this family HAS — DUST carries two, DUSK
/// four (and DUSK's are the newest note's, not the slot's). A track
/// that could never light is not drawn at all.
fn envCount(st: *const hud.State) usize {
    return switch (st.osc.kind) {
        .dust_slot => 2,
        .dusk_slot => dust.MOD_STRIP_ENVS,
        else => 0,
    };
}
fn envX(sb: Box) usize {
    return sb.x + sb.w -| ENV_CELLS;
}

// ------------------------------------------------------------- the text

pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    if (!st.osc_open) return;
    const b = band(st, c.w, c.h) orelse return;

    // the band is a LAYER: paint its own rows so the face underneath
    // does not bleed through the labels, then punch the beam's rows
    // back out to transparent for the pixel pass.
    var y: usize = b.y;
    while (y + 1 < b.y + b.h) : (y += 1) {
        c.putRepeat(b.x, y, b.w, ' ', theme.text_dim, theme.bg);
    }

    // ---- the rule that names the source
    var nb: [64]u8 = undefined;
    const title = std.fmt.bufPrint(&nb, " OSC  {s} ", .{st.osc.name()}) catch " OSC ";
    widgets.sectionRule(c, b.x, b.y, b.w, title);

    // ---- the beam's rows: transparent, so the pixels show through
    const beam = beamBox(st, b);
    var by: usize = beam.y;
    while (by < beam.y + beam.h) : (by += 1) {
        var bx: usize = beam.x;
        while (bx < beam.x + beam.w) : (bx += 1) c.put(bx, by, 0, theme.bg, theme.bg);
    }

    // ---- XVIII.d THE MOD STRIP's label row: which track is which,
    // and what it reads right now. The TRACKS themselves are pixels.
    if (stripBox(st, b)) |sb| {
        const ly = sb.y - 1;
        c.putRepeat(b.x, ly, b.w, ' ', theme.text_dim, theme.bg);
        c.putStr(b.x + 1, ly, "LFO", theme.chan_hdr, theme.bg);
        const cells = laneCells(sb);
        for (0..dust.MOD_STRIP_LFOS) |i| {
            const lx = sb.x + 5 + i * cells;
            const live = st.osc_mod_live & (@as(u16, 1) << @intCast(i)) != 0;
            var vb: [16]u8 = undefined;
            const lv = dust.stripLfo(st.osc_mod, i);
            const vs: []const u8 = if (live)
                std.fmt.bufPrint(&vb, "{c} {c}{d:.2}", .{
                    @as(u8, 'A' + @as(u8, @intCast(i))),
                    @as(u8, if (lv < 0) '-' else '+'),
                    @abs(lv),
                }) catch "?"
            else
                std.fmt.bufPrint(&vb, "{c}  --", .{@as(u8, 'A' + @as(u8, @intCast(i)))}) catch "?";
            c.putStr(lx, ly, vs, if (live) theme.text else theme.text_dim, theme.bg);
        }
        const ex = envX(sb);
        if (ex < sb.x + sb.w) {
            c.putStr(ex, ly, "ENV", theme.chan_hdr, theme.bg);
            for (0..envCount(st)) |i| {
                const live = st.osc_mod_live &
                    (@as(u16, 1) << @intCast(dust.MOD_STRIP_LFOS + i)) != 0;
                const lx = ex + 4 + i * 2;
                if (lx >= sb.x + sb.w) break;
                c.put(lx, ly, 'A' + @as(u21, @intCast(i)), if (live)
                    theme.text
                else
                    theme.text_dim, theme.bg);
            }
        }
        // the tracks' own rows: transparent, the pixels draw them
        var sy: usize = sb.y;
        while (sy < sb.y + sb.h) : (sy += 1) {
            var sx: usize = sb.x;
            while (sx < sb.x + sb.w) : (sx += 1) c.put(sx, sy, 0, theme.bg, theme.bg);
        }
    }

    // ---- the readout, one line, left to right in the order you ask:
    // where it plays, what note, how much of it you are seeing, how
    // loud it is, and how to put it away. It is the BOTTOM row, so it
    // wears the footer's own bar: while the scope is up this IS the
    // footer, and the screen still ends the way it always ends.
    const ry = b.y + b.h - 1;
    c.fillRow(ry, theme.text, theme.header_bg);
    var x = b.x + 1;
    if (st.osc.where().len > 0) {
        c.putStr(x, ry, st.osc.where(), theme.text, theme.header_bg);
        x += st.osc.where().len + 2;
    }
    var note_buf: [3]u8 = undefined;
    const note_s: []const u8 = if (st.osc_note >= 1 and st.osc_note <= 120)
        itf.noteText(st.osc_note, &note_buf)
    else
        "---";
    c.putStr(x, ry, note_s, if (st.osc_note > 0) theme.note_col else theme.text, theme.header_bg);
    x += 5;

    // THE TIMEBASE says what the width MEANS. "2 cycles" is the period
    // lock holding; "free" is the fallback with no note to lock to.
    var tb: [24]u8 = undefined;
    const tb_s: []const u8 = if (st.osc_cycles > 0)
        std.fmt.bufPrint(&tb, "{d} cycles", .{st.osc_cycles}) catch "cycles"
    else
        "free run";
    c.putStr(x, ry, tb_s, theme.text, theme.header_bg);
    x += tb_s.len + 2;

    // the level, and what it is relative to (m64's rule: a number says
    // its reference) — full scale, the same zero as every meter here
    var lv: [24]u8 = undefined;
    const lv_s: []const u8 = if (st.osc_still)
        "silent"
    else if (st.osc_peak <= 0.0001)
        "PEAK  -oo dBFS"
    else
        std.fmt.bufPrint(&lv, "PEAK {d: >4.1} dBFS", .{
            20.0 * std.math.log10(@max(st.osc_peak, 0.0001)),
        }) catch "PEAK";
    c.putStr(x, ry, lv_s, theme.text, theme.header_bg);
    x += lv_s.len + 2;

    // XVIII.j THE HELD SCALE says what the box IS while the scale is
    // held: the peak it was taken from, in the same dBFS — the number
    // says its reference (m64's rule), and a talk's audience can read
    // that a smaller wave IS quieter
    if (st.osc_hold and st.osc_hold_peak > 0) {
        var hb: [24]u8 = undefined;
        const hs: []const u8 = std.fmt.bufPrint(&hb, "HOLD {d: >4.1} dBFS", .{
            20.0 * std.math.log10(st.osc_hold_peak),
        }) catch "HOLD";
        c.putStr(x, ry, hs, theme.text, theme.header_bg);
    }

    // ... and the way out — with the way UP while there is one (XVIII.i),
    // and the HOLD while there is that (XVIII.j)
    const hint: []const u8 = if (st.osc_hold)
        "ALT+O or ESC closes"
    else if (st.osc_large)
        "ALT+O hold scale  ESC closes"
    else
        "ALT+O large  ESC closes";
    if (b.w > hint.len + 14)
        c.putStr(b.x + b.w - hint.len - 1, ry, hint, theme.text, theme.header_bg);
}

// ----------------------------------------------------------- the pixels

/// The UI-side window + the smoothing that must survive between frames.
/// The host owns one of these, exactly like the visualizer's VizState:
/// it fills `smp` from the probe ring, calls `update()`, then draws.
pub const OscState = struct {
    /// the probe's latest window, interleaved
    smp: [scope.WIN * 2]f32 = @splat(0),
    /// ... folded for the beam
    mono: [scope.WIN]f32 = @splat(0),
    gain: f32 = 24,
    peak: f32 = 0,
    /// the geometry this frame's beam is drawn with
    sweep: scope.Sweep = .{},
    /// the ring's write head last frame — an unmoved head means the
    /// source rendered nothing at all, which is a FLAT LINE and not a
    /// frozen waveform (the difference between "silent" and "stuck")
    seen: u64 = 0,
    /// where the probe was armed: everything older belongs to whatever
    /// source was armed before this one
    floor: u64 = 0,
    /// has this source been SEEN yet? The first window it makes sets
    /// the gain outright — the panel opens on a note that may only
    /// last a moment, and a scope that spends a second growing into
    /// its box has missed it. Cleared when the probe is re-pointed.
    primed: bool = false,
    /// XVIII.j THE HELD SCALE's reference (s142): the loudest window of
    /// the most recent note — reset at each onset (the first sounding
    /// window after a still, or after the probe was re-pointed), a
    /// running max while it sounds, KEPT through the silence after it.
    /// HOLD takes this, never the gain of the moment: after a release
    /// the auto-gain has followed the tail up toward the ceiling, and
    /// holding that would clip every note that follows.
    ref_peak: f32 = 0,
    /// the scale HOLD is keeping, as the PEAK THAT FILLS THE BAND — a
    /// level, not a gain, because the band's height moves under it (a
    /// resize, an S## table growing) and the picture must not. 0 =
    /// the scale is automatic.
    hold_peak: f32 = 0,

    /// UI thread, once a frame while the panel is up. `wpos` is the
    /// probe ring's write head, read by the host at the same moment it
    /// copied the window.
    pub fn update(self: *OscState, st: *hud.State, cw: usize, ch: usize, wpos: u64) void {
        const moved = wpos != self.seen;
        self.seen = wpos;
        var pk: f32 = 0;
        if (moved) {
            for (0..scope.WIN) |i| {
                const l = self.smp[i * 2];
                const r = self.smp[i * 2 + 1];
                self.mono[i] = (l + r) * 0.5;
                pk = @max(pk, @max(@abs(l), @abs(r)));
            }
        }
        // NOTHING TO LOOK AT has two causes and one picture. The source
        // did not render at all (a stopped transport, an unarmed slot,
        // no device) — or it rendered something below THE FLOOR, which
        // is not sound but numerical residue. Both are the flat line:
        // the auto-gain climbs while a window is quiet, so without the
        // floor a dead note's last bit gets blown up to full height and
        // drawn as a smear that looks exactly like signal. m64 would
        // have seen a fat bar and believed it.
        // XVIII.j THE HELD SCALE (s142): the flag is the page's (ALT+O's
        // third press), the reference is ours. The transition takes the
        // last note's peak — and the level law's reference when no note
        // has sounded since the probe woke — so a hold pressed in the
        // silence after a release, or before anything played, still
        // holds a scale a note can be seen at.
        if (st.osc_hold) {
            if (self.hold_peak == 0)
                self.hold_peak = if (self.ref_peak >= SILENCE) self.ref_peak else HOLD_DEFAULT;
        } else self.hold_peak = 0;
        st.osc_hold_peak = self.hold_peak;

        st.osc_still = !moved or pk < SILENCE;
        if (st.osc_still) {
            // let the trace fall away rather than hold a stale shape
            for (&self.mono) |*v| v.* *= 0.5;
            self.peak = 0;
            st.osc_peak = 0;
            st.osc_cycles = 0;
            // s142: THE NEXT NOTE SIZES ITSELF. The first sounding window
            // after a still snaps the scale — the same snap a fresh
            // source gets — instead of easing down from wherever the
            // last tail left it. Without this the gain a release had
            // ratcheted up stayed through the silence, and m64's
            // sawtooth was drawn clipped for ~300 ms after every key.
            self.primed = false;
            return;
        }
        self.peak = pk;
        st.osc_peak = pk;
        // the reference HOLD would take: this note's loudest window
        self.ref_peak = if (self.primed) @max(self.ref_peak, pk) else pk;

        const b = band(st, cw, ch) orelse {
            st.osc_cycles = 0;
            return;
        };
        const beam = beamBox(st, b);
        // one text cell is one pixel across (the frame is cols x rows*2)
        const cols = beam.w;
        const half: f32 = @floatFromInt(@max(beam.h, 1));
        // the panel's ceiling is its own silence floor's gain: it may
        // climb until the quietest thing it will DRAW fills the box
        const ceil = 0.85 / SILENCE;
        if (self.hold_peak > 0) {
            // held: the same box for every note — a quieter one is
            // drawn smaller, a louder one clips at the edges
            self.gain = scope.gainTarget(self.hold_peak, half, ceil);
        } else if (self.primed) {
            self.gain = scope.autoGain(self.gain, pk, half, ceil);
        } else {
            self.gain = scope.gainTarget(pk, half, ceil);
        }
        self.primed = true;
        // THE PERIOD LOCK: the note picks the window, a real crossing
        // picks the phase — so a patch that detunes away from the
        // written note drifts honestly instead of being nailed down.
        const period = scope.periodSamples(st.osc_note, RATE);
        const nominal = scope.timebase(period, cols, scope.WIN);
        const back: usize = if (period) |p| @intFromFloat(p) else 512;
        self.sweep = .{
            .start = scope.triggerStart(&self.mono, nominal, scope.meanOf(&self.mono), back),
            .span = nominal.span,
            .cycles = nominal.cycles,
        };
        st.osc_cycles = nominal.cycles;
    }
};

pub fn drawPixels(f: *movy.Frame, st: *const hud.State, os: *const OscState) void {
    if (!st.osc_open) return;
    const cw: usize = @intCast(f.w);
    const ch: usize = @intCast(@divTrunc(f.h, 2));
    const b = band(st, cw, ch) orelse return;
    const beam = beamBox(st, b);
    const px: i32 = @intCast(beam.x);
    const py: i32 = @intCast(beam.y * 2);
    const pw: i32 = @intCast(beam.w);
    const ph: i32 = @intCast(beam.h * 2);
    if (pw < 8 or ph < 4) return;

    // the band is a layer above the page: push whatever the face was
    // drawing here down into the dark first (the file dialog's trick)
    f.shadeRect(px - 1, py - 1, pw + 2, ph + 2, 0.30);

    const cy = py + @divTrunc(ph, 2);
    const half: i32 = @max(@divTrunc(ph, 2) - 1, 1);
    const cyf: f32 = @floatFromInt(cy);

    // graticule: the zero line, and a tick at each end of the sweep
    f.hline(px, cy, pw, theme.WAVE_BASE);
    var gx: i32 = px;
    while (gx < px + pw) : (gx += 12) {
        f.px(gx, cy - half, theme.VIZ_SLOT.scale(2.2));
        f.px(gx, cy + half, theme.VIZ_SLOT.scale(2.2));
    }
    drawStrip(f, st, b);
    if (st.osc_still or os.sweep.span == 0) return; // silence IS the flat line

    // THE BEAM. Every column is a min..max stroke, which is what a real
    // beam draws and what keeps a bass note's twenty-samples-per-pixel
    // from aliasing into confetti.
    const cols: usize = @intCast(pw);
    var x: i32 = 0;
    while (x < pw) : (x += 1) {
        const col = scope.column(&os.mono, os.sweep, cols, @intCast(x));
        var yhi: i32 = @intFromFloat(cyf - col.hi * os.gain);
        var ylo: i32 = @intFromFloat(cyf - col.lo * os.gain);
        yhi = std.math.clamp(yhi, py, py + ph - 1);
        ylo = std.math.clamp(ylo, py, py + ph - 1);
        var y = yhi;
        while (y <= ylo) : (y += 1) {
            f.px(px + x, y, theme.VIZ_SCOPE.scale(0.8));
            f.gpx(px + x, y, theme.VIZ_SCOPE_GLOW.scale(0.09));
        }
        f.px(px + x, yhi, theme.VIZ_SCOPE);
        f.gpx(px + x, yhi, theme.VIZ_SCOPE_GLOW.scale(0.30));
    }
}

/// XVIII.d THE MOD STRIP's tracks. Four LFO lanes, each a dim rail with
/// a bright dot at the output's place on it — centre is zero, the ends
/// are ±1 — and the mod envelopes as two little climbing bars at the
/// right. This is the picture of what the MOD face states in numbers:
/// the editor says a route's amount, the strip says where the source
/// IS, which is the one thing a table of numbers cannot show.
fn drawStrip(f: *movy.Frame, st: *const hud.State, b: Box) void {
    const sb = stripBox(st, b) orelse return;
    const py: i32 = @intCast(sb.y * 2);
    const ph: i32 = @intCast(sb.h * 2);
    const rail = py + @divTrunc(ph, 2) - 1;
    const cells = laneCells(sb);
    for (0..dust.MOD_STRIP_LFOS) |i| {
        const x0: i32 = @intCast(sb.x + 5 + i * cells);
        const wid: i32 = @intCast(cells -| 2);
        if (wid < 4) break;
        const live = st.osc_mod_live & (@as(u16, 1) << @intCast(i)) != 0;
        f.hline(x0, rail, wid, if (live) theme.VIZ_SLOT.scale(3.0) else theme.VIZ_SLOT);
        if (!live) continue;
        // the centre tick, so ZERO is a place and not an assumption
        f.px(x0 + @divTrunc(wid, 2), rail + 1, theme.VIZ_SLOT.scale(4.0));
        const v = std.math.clamp(dust.stripLfo(st.osc_mod, i), -1.0, 1.0);
        const dx: i32 = @intFromFloat((v * 0.5 + 0.5) *
            @as(f32, @floatFromInt(wid - 1)));
        f.px(x0 + dx, rail, theme.VIZ_SCOPE);
        f.px(x0 + dx, rail + 1, theme.VIZ_SCOPE.scale(0.7));
        f.gpx(x0 + dx, rail, theme.VIZ_SCOPE_GLOW.scale(0.30));
    }
    // the envelopes: two bars that fill upward, dim while unshaped
    const ex: i32 = @intCast(envX(sb) + 4);
    for (0..envCount(st)) |i| {
        const x: i32 = ex + @as(i32, @intCast(i * 2));
        if (x >= @as(i32, @intCast(sb.x + sb.w))) break;
        const live = st.osc_mod_live &
            (@as(u16, 1) << @intCast(dust.MOD_STRIP_LFOS + i)) != 0;
        f.px(x, py + ph - 1, theme.VIZ_SLOT.scale(3.0));
        if (!live) continue;
        const v = std.math.clamp(dust.stripEnv(st.osc_mod, i), 0.0, 1.0);
        const fill: i32 = @intFromFloat(v * @as(f32, @floatFromInt(ph)));
        var y: i32 = 0;
        while (y < fill) : (y += 1) {
            f.px(x, py + ph - 1 - y, theme.VIZ_SCOPE.scale(0.85));
        }
        if (fill > 0) f.gpx(x, py + ph - fill, theme.VIZ_SCOPE_GLOW.scale(0.20));
    }
}

// ------------------------------------------------------------- the tests

const t = std.testing;

/// a square, both channels, ~100 samples a cycle
fn fillSquare(os: *OscState, amp: f32) void {
    for (0..scope.WIN) |i| {
        const v: f32 = if ((i / 50) % 2 == 0) amp else -amp;
        os.smp[i * 2] = v;
        os.smp[i * 2 + 1] = v;
    }
}

/// one UI frame: the ring moved by a frame's worth
fn step(os: *OscState, st: *hud.State, wpos: *u64) void {
    wpos.* += 512;
    os.update(st, 120, 40, wpos.*);
}

test "s142: a note after silence SIZES ITSELF - the tail's gain is not eased down from" {
    const st = try t.allocator.create(hud.State);
    defer t.allocator.destroy(st);
    st.* = .{};
    st.osc_open = true;
    st.osc_large = true;
    const os = try t.allocator.create(OscState);
    defer t.allocator.destroy(os);
    os.* = .{};
    var wpos: u64 = 0;
    // a loud note: the fresh source snaps to its own scale
    fillSquare(os, 0.4);
    step(os, st, &wpos);
    try t.expect(!st.osc_still);
    const loud = os.gain;
    // its release: the auto-gain follows the tail up
    fillSquare(os, 0.04);
    for (0..60) |_| step(os, st, &wpos);
    try t.expect(os.gain > loud * 4);
    // silence: the flat line, and the scale is forgotten with it
    fillSquare(os, 0);
    for (0..5) |_| step(os, st, &wpos);
    try t.expect(st.osc_still);
    // the same note again: ITS scale on ITS first frame (the old walk
    // left the beam ~10x too tall here and clipped it for ~300 ms)
    fillSquare(os, 0.4);
    step(os, st, &wpos);
    try t.expectApproxEqAbs(loud, os.gain, 1e-4);
}

test "s142: HOLD keeps the last note's peak - a quieter note draws smaller, a louder one clips" {
    const st = try t.allocator.create(hud.State);
    defer t.allocator.destroy(st);
    st.* = .{};
    st.osc_open = true;
    st.osc_large = true;
    const os = try t.allocator.create(OscState);
    defer t.allocator.destroy(os);
    os.* = .{};
    var wpos: u64 = 0;
    const b = band(st, 120, 40).?;
    const half: f32 = @floatFromInt(beamBox(st, b).h);
    const ceil = 0.85 / SILENCE;
    // a note that grows while it sounds: the reference is its LOUDEST window
    fillSquare(os, 0.3);
    step(os, st, &wpos);
    fillSquare(os, 0.5);
    step(os, st, &wpos);
    fillSquare(os, 0.3);
    step(os, st, &wpos);
    try t.expectEqual(@as(f32, 0.5), os.ref_peak);
    // ... released, and held in the silence after it: the note's peak,
    // NOT the ceiling the tail drove the gain to
    fillSquare(os, 0);
    for (0..5) |_| step(os, st, &wpos);
    try t.expect(st.osc_still);
    st.osc_hold = true;
    step(os, st, &wpos);
    try t.expectEqual(@as(f32, 0.5), os.hold_peak);
    try t.expectEqual(@as(f32, 0.5), st.osc_hold_peak);
    // a quieter note: the SAME gain, so it is drawn smaller
    fillSquare(os, 0.1);
    step(os, st, &wpos);
    const held = scope.gainTarget(0.5, half, ceil);
    try t.expectEqual(held, os.gain);
    for (0..30) |_| step(os, st, &wpos);
    try t.expectEqual(held, os.gain);
    // a louder one: the same gain still (it clips at the edges)
    fillSquare(os, 0.9);
    step(os, st, &wpos);
    try t.expectEqual(held, os.gain);
    // let go: automatic again, and at the sounding note's own scale
    st.osc_hold = false;
    step(os, st, &wpos);
    try t.expectEqual(@as(f32, 0), st.osc_hold_peak);
    try t.expectApproxEqAbs(scope.gainTarget(0.9, half, ceil), os.gain, 1e-3);
}

test "s142: HOLD before any note takes the level law's reference, and says so" {
    const st = try t.allocator.create(hud.State);
    defer t.allocator.destroy(st);
    st.* = .{};
    st.osc_open = true;
    st.osc_large = true;
    st.osc_hold = true;
    const os = try t.allocator.create(OscState);
    defer t.allocator.destroy(os);
    os.* = .{};
    var wpos: u64 = 0;
    fillSquare(os, 0);
    step(os, st, &wpos);
    try t.expectEqual(HOLD_DEFAULT, st.osc_hold_peak);
    // and a note under it is drawn to THAT scale: a full-plateau
    // signal fills the box, a -28 dBFS voice is a fifth of it
    const b = band(st, 120, 40).?;
    const half: f32 = @floatFromInt(beamBox(st, b).h);
    fillSquare(os, 0.038);
    step(os, st, &wpos);
    try t.expectApproxEqAbs(half * 0.85 / HOLD_DEFAULT, os.gain, 1e-3);
    try t.expect(os.gain * 0.038 < half * 0.25);
}
