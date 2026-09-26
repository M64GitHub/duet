//! VISUALIZER — the eye-candy floor of the screen list (its bottom):
//! full movy neon-glow pixel visualizations of the LIVE mix, LEFT/RIGHT
//! switch modes (VU BARS / SPECTRUM / SCOPE / PLASMA).
//!
//! Audio reaches the UI thread through two safe channels only:
//!   - the master-mix tap (src/audio/tap.zig): what you HEAR — PCM
//!     channels and reSID output are one interleaved stream by then, so
//!     scope/spectrum/VU cover SID sound with zero special cases;
//!   - level atomics: per-channel voice amps from the player and the
//!     chip's REAL per-voice ADSR envelope counters from the engine
//!     (reSID read_state) — the SID bars show the actual envelope.
//! The host (main.zig) copies those into VizState each frame, calls
//! update(), then drawPixels(); --shot feeds a synthesized signal so the
//! whole screen can be verified headless.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const movy = @import("movy");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const vm = @import("vizmath.zig");
const scope = @import("scope.zig"); // XVIII: ONE scope engine, two mounts
const sidrig = duet.sid.rig;
const TextCanvas = @import("canvas.zig").TextCanvas;
const V3 = theme.V3;
const v3 = theme.v3;
const follow = vm.follow;
const peakCap = vm.peakCap;

/// Analysis window in stereo frames (~43 ms at 48 kHz).
pub const WIN: usize = 2048;
pub const FFT_N = vm.FFT_N;
pub const MAX_CHAN: usize = 64;
const N_SPEC: usize = 30;
const MAX_BARS: usize = MAX_CHAN + 12; // the grid's columns + a 4SID module's tracks
const TAU: f32 = std.math.tau;
const RATE: f32 = 48000.0;

// pixel geometry: text rows 0-1 header band, row 2 mode selector; labels
// sit at text row h-2, footer at h-1 (XXVIII A5: no rules). Pixel-space:
// content floor below.
const SEL_ROW: usize = hud.BODY_TOP;
const PX_TOP: i32 = @intCast((SEL_ROW + 1) * 2);
fn pxBase(fh: i32) i32 {
    return fh - 5;
}

pub const VizState = struct {
    // ---- inputs: the host fills these each frame before update()
    /// Latest master-mix window, interleaved stereo.
    smp: [WIN * 2]f32 = @splat(0),
    /// Per-IT-channel voice amp 0..1 (player vu_levels / 255).
    chan_levels: [MAX_CHAN]f32 = @splat(0),
    /// Per-chip, per-voice envelope 0..1 (engine env_pub / 255). Chip 0
    /// also carries the SWM transport's three tracks when a .swm plays.
    sid_env: [sidrig.MAX_SIDS][3]f32 = @splat(@splat(0)),
    /// Per-slot envelope 0..1 for the two synth racks (their env_pub /
    /// 255: DUST's loudest of the slot's three ADSR counters, DUSK's
    /// loudest live instance) — the same family of number as a SID
    /// voice's, so a DUST/DUSK column's bar breathes like its neighbours
    /// (s119c).
    syn_env: [sidrig.MAX_DUST]f32 = @splat(0),
    dusk_env: [sidrig.MAX_DUSK]f32 = @splat(0),

    // ---- derived each update()
    mono: [WIN]f32 = @splat(0),
    rms: f32 = 0,
    rms_smooth: f32 = 0,
    win_peak: f32 = 0,
    rms_lr: [2]f32 = @splat(0),
    /// Frame-locked animation clock; pumps slightly with the music.
    t: f32 = 0,

    // channel/SID bars (smoothed) + falling peak caps
    bars: [MAX_BARS]f32 = @splat(0),
    bar_peak: [MAX_BARS]f32 = @splat(0),
    bar_vel: [MAX_BARS]f32 = @splat(0),
    bar_hold: [MAX_BARS]f32 = @splat(0),

    // master stereo VU
    vu: [2]f32 = @splat(0),
    vu_peak: [2]f32 = @splat(0),
    vu_vel: [2]f32 = @splat(0),
    vu_hold: [2]f32 = @splat(0),

    // spectrum
    spec: [N_SPEC]f32 = @splat(0),
    spec_peak: [N_SPEC]f32 = @splat(0),
    spec_vel: [N_SPEC]f32 = @splat(0),
    spec_hold: [N_SPEC]f32 = @splat(0),
    fft_re: [FFT_N]f32 = @splat(0),
    fft_im: [FFT_N]f32 = @splat(0),

    // scope auto-gain (pixels per unit amplitude), smoothed
    scope_gain: f32 = 24,

    // duo towers: per-channel peak + inner-trace auto-gain
    peak_lr: [2]f32 = @splat(0),
    duo_gain: [2]f32 = @splat(12),

    // transient detector (copper kick): fires on an onset, decays
    beat_env: f32 = 0,

    pub fn update(self: *VizState, st: *const hud.State) void {
        // fold stereo -> mono + level metrics
        var sq: [2]f32 = @splat(0);
        var pk: [2]f32 = @splat(0);
        for (0..WIN) |i| {
            const l = self.smp[i * 2];
            const r = self.smp[i * 2 + 1];
            self.mono[i] = (l + r) * 0.5;
            sq[0] += l * l;
            sq[1] += r * r;
            if (@abs(l) > pk[0]) pk[0] = @abs(l);
            if (@abs(r) > pk[1]) pk[1] = @abs(r);
        }
        self.rms_lr[0] = @sqrt(sq[0] / @as(f32, WIN));
        self.rms_lr[1] = @sqrt(sq[1] / @as(f32, WIN));
        self.rms = 0.5 * (self.rms_lr[0] + self.rms_lr[1]);
        self.peak_lr = pk;
        self.win_peak = @max(pk[0], pk[1]);
        self.rms_smooth = @max(self.rms, self.rms_smooth * 0.94);
        self.t += (0.55 + @min(self.rms_smooth * 2.0, 1.2)) / 60.0;
        // transient kick (copper tubes): the newest ~5 ms vs the whole
        // window — an onset spikes the short RMS well above the long one
        var s2: f32 = 0;
        for (self.mono[WIN - 256 ..]) |m| s2 += m * m;
        const short_rms = @sqrt(s2 / 256.0);
        if (short_rms > self.rms * 1.5 + 0.02) {
            self.beat_env = 1.0;
        } else {
            self.beat_env *= 0.90;
        }

        // master stereo VU (tamed so it lives in the sweet zone)
        for (0..2) |k| {
            follow(&self.vu[k], vm.tame(self.rms_lr[k]));
            peakCap(&self.vu_peak[k], &self.vu_vel[k], &self.vu_hold[k], self.vu[k]);
        }

        // channel/SID bars — always smoothed (cheap), so switching onto
        // the VU page never pops
        const bc = barCounts(st);
        for (0..@min(bc.total, MAX_BARS)) |i| {
            const tgt = std.math.pow(f32, barTarget(self, st, i, bc.n_it), 0.6);
            follow(&self.bars[i], tgt);
            peakCap(&self.bar_peak[i], &self.bar_vel[i], &self.bar_hold[i], self.bars[i]);
        }

        if (st.viz == .spectrum) self.updateSpectrum();
    }

    fn updateSpectrum(self: *VizState) void {
        // Hann-windowed FFT over the newest FFT_N mono samples
        const off = WIN - FFT_N;
        for (0..FFT_N) |k| {
            const wv = 0.5 - 0.5 *
                @cos(TAU * @as(f32, @floatFromInt(k)) / @as(f32, FFT_N - 1));
            self.fft_re[k] = self.mono[off + k] * wv;
            self.fft_im[k] = 0;
        }
        vm.fft(&self.fft_re, &self.fft_im);

        const bin_hz: f32 = RATE / @as(f32, FFT_N);
        const f_lo: f32 = 48.0;
        const f_hi: f32 = 15600.0;
        for (0..N_SPEC) |b| {
            const g0 = f_lo * std.math.pow(f32, f_hi / f_lo, @as(f32, @floatFromInt(b)) / @as(f32, N_SPEC));
            const g1 = f_lo * std.math.pow(f32, f_hi / f_lo, @as(f32, @floatFromInt(b + 1)) / @as(f32, N_SPEC));
            var bin0: usize = @intFromFloat(g0 / bin_hz);
            bin0 = std.math.clamp(bin0, 1, FFT_N / 2 - 1);
            var bin1: usize = @intFromFloat(g1 / bin_hz);
            bin1 = std.math.clamp(bin1, bin0 + 1, FFT_N / 2);
            var mag: f32 = 0;
            for (bin0..bin1) |k| {
                const m = @sqrt(self.fft_re[k] * self.fft_re[k] +
                    self.fft_im[k] * self.fft_im[k]);
                if (m > mag) mag = m;
            }
            // 2x spectrum fold, 2x Hann coherent gain
            const amp = mag * (4.0 / @as(f32, FFT_N));
            const db = 20.0 * std.math.log10(amp + 1e-8);
            const norm = std.math.clamp((db + 58.0) / 52.0, 0.0, 1.0);
            follow(&self.spec[b], norm);
            peakCap(&self.spec_peak[b], &self.spec_vel[b], &self.spec_hold[b], self.spec[b]);
        }
    }
};

// ----------------------------------------------------------------- bars

pub const BarCounts = struct { n_it: usize, total: usize };

/// How many bars the VU page shows. A bar is a COLUMN of the grid —
/// the same columns the pattern page draws, in the same order — so
/// `n_it` is the grid's own column count (`used_chans`: the live IT
/// channels, then the armed DUSK/DUST slots, then every chip's voices;
/// on the unity grid the SW tracks are already appended inside it).
/// A co-play on the plain IT grid adds the SW module's tracks after
/// them; a standalone SWM is just its tracks; the empty song's
/// channels otherwise (they meter the --shot demo feed headlessly).
pub fn barCounts(st: *const hud.State) BarCounts {
    if (st.module != null) {
        const extra: usize = if (st.unityOn()) 0 else st.swTracks();
        return .{ .n_it = st.used_chans, .total = st.used_chans + extra };
    }
    if (st.swm != null) return .{ .n_it = 0, .total = @max(st.swTracks(), 3) };
    return .{ .n_it = st.used_chans, .total = st.used_chans };
}

/// WHAT IS BEHIND BAR i — the one place the VU page turns a bar into
/// a source, and it walks THE COLUMN MAP (`hud.State.colChan`, s17's
/// rule that everything on the pattern page walks view COLUMNS). The
/// bars used to index channels 0..used_chans directly, which was the
/// same number only while a chip's voices sat on channels 4-6: since
/// the SD block got its fixed home at 52..63 (and DUST/DUSK theirs at
/// 48/40), a duet's SID bars looked up channels that hold nothing and
/// stood empty while the console's meters moved (m64, s119c: *"the
/// VU-Bars do not show anything on the SID channels (the mixer
/// does)"*). `hybrid-demo.zon` binds 4-6 and coincided by luck.
pub const BarSrc = union(enum) {
    /// an IT channel (0-based)
    it: usize,
    /// a SID voice — the chip's own ADSR counter for that voice
    sd: struct { chip: usize, voice: usize },
    /// an armed DUST slot
    syn: usize,
    /// an armed DUSK slot
    dusk: usize,
    /// an SW track of the co-played / standalone module (0-based):
    /// chip trk/3, voice trk%3 of the module's own chips, which are the
    /// engine's slots 0..n-1 (the .sws's track 4 is chip 2)
    sw: usize,
};

pub fn barSrc(st: *const hud.State, i: usize, n_it: usize) BarSrc {
    if (i >= n_it) return .{ .sw = i - n_it };
    if (st.colSwTrack(i)) |trk| return .{ .sw = trk }; // unity's appended columns
    // no column map (no module — the --shot feed): the bar IS the channel
    const ch = st.colChan(i) orelse i;
    if (st.module != null) {
        if (st.sidLocOf(ch)) |l| return .{ .sd = .{ .chip = l.chip, .voice = l.voice } };
        if (st.dustSlotOf(ch)) |sl| return .{ .syn = sl };
        if (st.duskSlotOf(ch)) |sl| return .{ .dusk = sl };
    }
    return .{ .it = ch };
}

fn barTarget(vs: *const VizState, st: *const hud.State, i: usize, n_it: usize) f32 {
    switch (barSrc(st, i, n_it)) {
        .sd => |l| return vs.sid_env[@min(l.chip, sidrig.MAX_SIDS - 1)][@min(l.voice, 2)],
        .sw => |trk| return vs.sid_env[@min(trk / 3, sidrig.MAX_SIDS - 1)][trk % 3],
        .syn => |sl| return vs.syn_env[@min(sl, sidrig.MAX_DUST - 1)],
        .dusk => |sl| return vs.dusk_env[@min(sl, sidrig.MAX_DUSK - 1)],
        .it => |ch| {
            // PCM: player levels go stale when the transport stops — gate them
            if (st.module != null and !st.playing) return 0;
            return vs.chan_levels[@min(ch, MAX_CHAN - 1)];
        },
    }
}

/// The amber badge: a chip's voice, wherever it is driven from (an SD
/// column or an SW track). The synth columns keep the grid's own
/// header colour, as on the pattern page.
pub fn barIsSid(st: *const hud.State, i: usize, n_it: usize) bool {
    return switch (barSrc(st, i, n_it)) {
        .sd, .sw => true,
        .it, .syn, .dusk => false,
    };
}

/// A bar's name, in the widest form the bar has room for. `room` is the
/// bar width in columns.
///
/// A SID voice is CHIP:VOICE everywhere else in the app — the pattern
/// grid, the SWM grid, the cockpit's SIDS table — so it is CHIP:VOICE
/// here too as soon as three columns exist (HISTORY s20: the old
/// two-char form read `21 22 23` for chip 2, which is consistent with
/// nothing). Under three columns there is no room for the colon and the
/// short form comes back: chip 1 keeps the familiar S1/S2/S3, chips 2-4
/// spend the letter's place on their number. The synth columns wear the
/// grid's own DUST1/DUSK1 when five columns exist, else the bank's
/// letter and the slot (D1 / K1); an SW track SW01 (a multi-SID module
/// its CHIP:VOICE face, as the grid's header does), else W1.
pub fn barLabel(st: *const hud.State, i: usize, n_it: usize, room: i32, out: *[5]u8) []const u8 {
    switch (barSrc(st, i, n_it)) {
        .sw => |trk| {
            const chips: usize = if (st.swm) |sm| sm.chips() else 1;
            if (room >= 4 and chips <= 1) {
                return std.fmt.bufPrint(out, "SW{d:0>2}", .{trk + 1}) catch "SW";
            }
            if (room >= 3 and chips > 1) {
                out[0] = '1' + @as(u8, @intCast(@min(trk / 3, 8)));
                out[1] = ':';
                out[2] = '1' + @as(u8, @intCast(trk % 3));
                return out[0..3];
            }
            out[0] = 'W';
            out[1] = if (trk < 9) '1' + @as(u8, @intCast(trk)) else '+';
            return out[0..2];
        },
        .sd => |l| {
            if (room >= 3) {
                out[0] = '1' + @as(u8, @intCast(l.chip));
                out[1] = ':';
                out[2] = '1' + @as(u8, @intCast(l.voice));
                return out[0..3];
            }
            out[0] = if (l.chip == 0) 'S' else '1' + @as(u8, @intCast(l.chip));
            out[1] = '1' + @as(u8, @intCast(l.voice));
            return out[0..2];
        },
        .syn => |sl| {
            if (room >= 5) {
                @memcpy(out[0..4], "DUST");
                out[4] = '1' + @as(u8, @intCast(sl));
                return out[0..5];
            }
            out[0] = 'D';
            out[1] = '1' + @as(u8, @intCast(sl));
            return out[0..2];
        },
        .dusk => |sl| {
            if (room >= 5) {
                @memcpy(out[0..4], "DUSK");
                out[4] = '1' + @as(u8, @intCast(sl));
                return out[0..5];
            }
            out[0] = 'K';
            out[1] = '1' + @as(u8, @intCast(sl));
            return out[0..2];
        },
        .it => |ch| {
            const n = ch + 1;
            out[0] = '0' + @as(u8, @intCast((n / 10) % 10));
            out[1] = '0' + @as(u8, @intCast(n % 10));
            return out[0..2];
        },
    }
}

pub const barLayout = vm.barLayout;

// ------------------------------------------------------------------ text

pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    hud.drawHeader(c, st);
    drawSelector(c, st);
    switch (st.viz) {
        .vu => drawVuLabels(c, st),
        .duo => drawDuoLabels(c),
        else => {},
    }

    c.fillRow(c.h - 1, theme.text, theme.header_bg);
    c.putStr(1, c.h - 1, st.keyHint(), theme.text, theme.header_bg);
    const tag: []const u8 = switch (st.viz) {
        .vu, .spectrum => switch (st.bar_style) {
            .clean => "<- -> mode   ^ v bars: NORMAL",
            .scan => "<- -> mode   ^ v bars: SCANLINES",
            .gap => "<- -> mode   ^ v bars: GAP",
        },
        else => "<- -> switch visualization",
    };
    const tw = hud.drawTimeChip(c, st);
    _ = hud.drawFooterTag(c, tag, 1 + st.keyHint().len, tw);
}

fn drawDuoLabels(c: *TextCanvas) void {
    const lay = duoLayout(@intCast(c.w));
    const ly = c.h - 2;
    c.putStr(@intCast(lay.xl + @divTrunc(lay.bw, 2)), ly, "L", theme.text, theme.bg);
    c.putStr(@intCast(lay.xr + @divTrunc(lay.bw, 2)), ly, "R", theme.text, theme.bg);
}

/// Row 3: "◀  VU BARS · SPECTRUM · SCOPE · PLASMA  ▶", active in pink.
/// Only the enabled modes appear; a parked mode reached via --viz
/// renders with no name highlighted.
fn drawSelector(c: *TextCanvas, st: *const hud.State) void {
    const vals = &hud.VIZ_ENABLED;
    var total: usize = 6; // arrows + their padding
    for (vals) |vz| total += vz.title().len;
    total += (vals.len - 1) * 3;
    if (total >= c.w) { // tiny terminal: just the active name
        const tt = st.viz.title();
        c.putStr((c.w - tt.len) / 2, SEL_ROW, tt, theme.accent_pink, theme.bg);
        return;
    }
    var x = (c.w - total) / 2;
    c.put(x, SEL_ROW, '◀', theme.accent_hot, theme.bg);
    x += 3;
    for (vals, 0..) |vz, i| {
        const active = vz == st.viz;
        c.putStr(x, SEL_ROW, vz.title(), if (active) theme.accent_pink else theme.text_dim, theme.bg);
        x += vz.title().len;
        if (i + 1 < vals.len) {
            c.put(x + 1, SEL_ROW, '·', theme.dots, theme.bg);
            x += 3;
        }
    }
    c.put(x + 2, SEL_ROW, '▶', theme.accent_hot, theme.bg);
}

fn drawVuLabels(c: *TextCanvas, st: *const hud.State) void {
    const bc = barCounts(st);
    const lay = barLayout(c.w, bc.total, true);
    const ly = c.h - 2;
    for (0..lay.n) |i| {
        var lb: [5]u8 = undefined;
        const txt = barLabel(st, i, bc.n_it, lay.bw, &lb);
        const bx = lay.x0 + @as(i32, @intCast(i)) * (lay.bw + lay.gap);
        const cx: usize = @intCast(bx + @divTrunc(@max(lay.bw - @as(i32, @intCast(txt.len)), 0), 2));
        c.putStr(cx, ly, txt, if (barIsSid(st, i, bc.n_it)) theme.sid_hdr else theme.chan_hdr, theme.bg);
    }
    const mx: usize = @intCast(lay.mx);
    const mw: usize = @intCast(lay.mw);
    c.putStr(mx + 2, ly, "L", theme.text, theme.bg);
    c.putStr(mx + mw + 4, ly, "R", theme.text, theme.bg);
}

// ---------------------------------------------------------------- pixels

/// movy's default glow persistence (Frame.glow_decay); the scope raises
/// it for long phosphor memory, everyone else must put it back.
pub const GLOW_DECAY_DEFAULT: f32 = 0.82;
pub const GLOW_DECAY_SCOPE: f32 = 0.92;

pub fn drawPixels(f: *movy.Frame, st: *const hud.State, vs: *VizState) void {
    // per-mode phosphor: the scope's trail IS glow history, so it keeps
    // ~3x the memory (applies from next beginFrame; harmless lag)
    f.glow_decay = if (st.viz == .scope) GLOW_DECAY_SCOPE else GLOW_DECAY_DEFAULT;
    background(f, st, vs);
    switch (st.viz) {
        .vu => drawVu(f, st, vs),
        .spectrum => drawSpectrum(f, st, vs),
        .duo => drawDuo(f, vs),
        .scope => drawScope(f, vs),
        .copper => drawCopper(f, vs),
        .plasma => drawPlasma(f, vs),
    }
}

/// Same gradient/strips as the other screens, floor darkened so the
/// neon reads hotter.
fn background(f: *movy.Frame, st: *const hud.State, vs: *VizState) void {
    const fw = f.w;
    const fh = f.h;
    var y: i32 = 0;
    while (y < fh) : (y += 1) {
        const ny = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(@max(fh - 1, 1)));
        f.hline(0, y, fw, theme.BG_TOP.lerp(theme.BG_BOT, ny));
    }
    f.shadeRect(0, PX_TOP, fw, fh - PX_TOP - 3, 0.45);

    const base: f32 = if (st.playing) 0.07 else 0.045;
    const breathe = base + 0.02 * @sin(vs.t * if (st.playing) @as(f32, 4.0) else 1.6);
    f.ghline(0, @intCast(hud.BODY_TOP * 2), fw, theme.GLOW_STRIP.scale(breathe));
    f.ghline(0, fh - 3, fw, theme.GLOW_STRIP.scale(0.03));
}

/// The bars' vertical color ramp: deep blue -> electric violet -> DUET
/// pink as smooth per-channel power curves — saturated the whole way
/// (a straight RGB lerp crossed a muddy desaturated middle; power
/// curves ride the hue ridge, the plasma lesson applied to the bars).
fn barRamp(q: f32) V3 {
    return v3(
        0.90 * std.math.pow(f32, q, 1.9),
        0.05 + 0.38 * std.math.pow(f32, q, 3.5),
        0.30 + 0.70 * std.math.pow(f32, q, 0.75),
    );
}

/// One gradient bar: dark slot ghost, ramped fill with soft edges, hot
/// pink tip with glow (the buffer's decay smears motion), a glow-only
/// floor reflection, and the falling peak cap. Styles: .clean exempts
/// the slot from the CRT stripes (slrect) for a smooth gradient, .scan
/// lets the stripes ride the fill, .gap cuts LED segments (2 lit rows,
/// 1 dark) while staying stripe-exempt.
fn drawBarColumn(
    f: *movy.Frame,
    x: i32,
    bw: i32,
    base: i32,
    hmax: i32,
    level: f32,
    peak: f32,
    style: hud.BarStyle,
) void {
    const hf: f32 = @floatFromInt(hmax);
    f.rect(x, base - hmax, bw, hmax, theme.VIZ_SLOT);
    if (style != .scan) f.slrect(x, base - hmax, bw, hmax + 4); // + reflection zone

    const hpx: i32 = @intFromFloat(std.math.clamp(level, 0.0, 1.0) * hf);
    if (hpx > 0) {
        var i: i32 = 0;
        while (i < hpx) : (i += 1) {
            if (style == .gap and @mod(i, 3) == 2) continue;
            const col = barRamp(@as(f32, @floatFromInt(i)) / hf);
            f.hline(x, base - 1 - i, bw, col);
            if (bw >= 4) { // soft rounded edges instead of hard slabs
                f.px(x, base - 1 - i, col.scale(0.70));
                f.px(x + bw - 1, base - 1 - i, col.scale(0.70));
            }
        }
        f.hline(x, base - hpx, bw, theme.VIZ_TIP);
        f.grect(x, base - hpx, bw, 1, theme.VIZ_BAR_HI.scale(0.08 + 0.30 * level));
        // floor reflection, glow only
        var r: i32 = 0;
        while (r < 3 and r < hpx) : (r += 1) {
            const g = (0.020 - 0.006 * @as(f32, @floatFromInt(r))) * level;
            f.grect(x, base + 1 + r, bw, 1, theme.VIZ_BAR_HI.scale(g));
        }
    }

    const ppx: i32 = @intFromFloat(std.math.clamp(peak, 0.0, 1.0) * hf);
    if (ppx > 1) {
        f.hline(x, base - 1 - ppx, bw, theme.VIZ_PEAK);
        f.grect(x, base - 1 - ppx, bw, 1, theme.VIZ_PEAK.scale(0.035));
    }
}

fn drawBaseline(f: *movy.Frame, base: i32, pulse: f32) void {
    f.hline(2, base, f.w - 4, theme.VIZ_BASELINE);
    f.ghline(2, base, f.w - 4, theme.GLOW_STRIP.scale(0.03 + pulse * 0.12));
}

fn drawVu(f: *movy.Frame, st: *const hud.State, vs: *VizState) void {
    const fh = f.h;
    const base = pxBase(fh);
    const hmax = base - PX_TOP - 2;
    const bc = barCounts(st);
    const lay = barLayout(@intCast(f.w), bc.total, true);

    // faint quarter grid behind the bars (visible in the gaps)
    var q: i32 = 1;
    while (q <= 3) : (q += 1) {
        const gy = base - @divTrunc(hmax * q, 4);
        f.hline(lay.x0, gy, f.w - lay.x0 - 4, theme.VIZ_SLOT.scale(1.6));
    }

    for (0..lay.n) |i| {
        const x = lay.x0 + @as(i32, @intCast(i)) * (lay.bw + lay.gap);
        drawBarColumn(f, x, lay.bw, base, hmax, vs.bars[i], vs.bar_peak[i], st.bar_style);
    }

    // master stereo pair, right block
    for (0..2) |k| {
        const x = lay.mx + @as(i32, @intCast(k)) * (lay.mw + 2);
        drawBarColumn(f, x, lay.mw, base, hmax, vs.vu[k], vs.vu_peak[k], st.bar_style);
    }
}

fn drawSpectrum(f: *movy.Frame, st: *const hud.State, vs: *VizState) void {
    const fh = f.h;
    const base = pxBase(fh);
    const hmax = base - PX_TOP - 2;
    const lay = barLayout(@intCast(f.w), N_SPEC, false);

    for (0..@min(lay.n, N_SPEC)) |i| {
        const x = lay.x0 + @as(i32, @intCast(i)) * (lay.bw + lay.gap);
        drawBarColumn(f, x, lay.bw, base, hmax, vs.spec[i], vs.spec_peak[i], st.bar_style);
    }
}

// ------------------------------------------------------------ duo towers

/// Two thick master towers hugging the center — L and R, the duet.
pub const DuoLayout = struct { bw: i32, xl: i32, xr: i32 };

pub fn duoLayout(w: i32) DuoLayout {
    const bw = @max(@min(42, @divTrunc(w - 22, 2)), 10);
    return .{ .bw = bw, .xl = @divTrunc(w, 2) - 5 - bw, .xr = @divTrunc(w, 2) + 5 };
}

/// DUO: the stereo master as two wide gradient towers, each with its
/// own channel's waveform flowing down the inside as a near-white vein
/// (time runs top -> bottom, newest at the floor; auto-gained).
fn drawDuo(f: *movy.Frame, vs: *VizState) void {
    const fh = f.h;
    const base = pxBase(fh);
    const hmax = base - PX_TOP - 2;
    const lay = duoLayout(f.w);
    const xs = [2]i32{ lay.xl, lay.xr };
    const vein = v3(0.93, 0.97, 1.0);

    for (0..2) |k| {
        const x = xs[k];
        drawBarColumn(f, x, lay.bw, base, hmax, vs.vu[k], vs.vu_peak[k], .clean);

        const half: i32 = @divTrunc(lay.bw, 2) - 3;
        const halff: f32 = @floatFromInt(half);
        const target = halff * 0.9 / @max(vs.peak_lr[k], 0.04);
        vs.duo_gain[k] += (target - vs.duo_gain[k]) * 0.08;
        const cx: f32 = @floatFromInt(x + @divTrunc(lay.bw, 2));

        const step: usize = 8; // samples per pixel row (~10 ms per tower)
        var prev_x: i32 = @intFromFloat(cx);
        var yy: i32 = 0;
        while (yy < hmax) : (yy += 1) {
            const back = @as(usize, @intCast(hmax - 1 - yy)) * step;
            const idx = WIN - 1 - @min(back, WIN - 1);
            const s = vs.smp[idx * 2 + k];
            const dx = std.math.clamp(s * vs.duo_gain[k], -halff, halff);
            const px_x: i32 = @intFromFloat(cx + dx);
            const y = base - hmax + yy;
            var x0 = @min(prev_x, px_x);
            const x1 = @max(prev_x, px_x);
            while (x0 <= x1) : (x0 += 1) f.px(x0, y, vein.scale(0.55));
            f.px(px_x, y, vein.scale(0.95));
            f.gpx(px_x, y, vein.scale(0.05));
            prev_x = px_x;
        }
    }
}

// ----------------------------------------------------------- copper bars

/// COPPER: nine weaving raster tubes in the tracker's triad (pink, ice,
/// amber), C64 copper-list heritage — CRT stripes deliberately ON.
/// Tubes are always fully lit (copper never dims); the onset kick
/// throws their reach wide and flashes the white core hotter.
fn drawCopper(f: *movy.Frame, vs: *VizState) void {
    const fw = f.w;
    const fh = f.h;
    const topf: f32 = @floatFromInt(PX_TOP + 6);
    const botf: f32 = @floatFromInt(fh - 9);
    const mid = (topf + botf) * 0.5;
    const range = (botf - topf) * 0.5;
    const t = vs.t;

    var i: usize = 0;
    while (i < 9) : (i += 1) {
        const fi: f32 = @floatFromInt(i);
        const col = switch (i % 3) {
            0 => v3(0.95, 0.30, 0.85), // pink
            1 => v3(0.25, 0.60, 1.00), // ice
            else => v3(1.00, 0.62, 0.18), // amber
        };
        // each tube swings around its own anchor lane; different speeds
        // make them cross and weave, the kick stretches the swing
        const anchor = mid + (fi - 4.0) * range * 0.20;
        const amp = range * (0.35 + 0.30 * @sin(t * 0.23 + fi * 0.7)) *
            (0.72 + 0.28 * vs.beat_env);
        const yc: i32 = @intFromFloat(anchor + amp * @sin(t * (0.9 + 0.13 * fi) + fi * 1.9));
        drawTube(f, fw, yc, col, 0.55 + 0.45 * vs.beat_env);
    }
}

fn drawTube(f: *movy.Frame, fw: i32, yc: i32, col: V3, core: f32) void {
    var dy: i32 = -4;
    while (dy <= 4) : (dy += 1) {
        const d = @abs(@as(f32, @floatFromInt(dy))) / 4.7;
        const sh = 1.0 - std.math.pow(f32, d, 1.5);
        f.hline(0, yc + dy, fw, col.scale(sh));
    }
    f.hline(0, yc, fw, col.lerp(v3(1, 1, 1), core));
    f.ghline(0, yc, fw, col.scale(0.05 + 0.05 * core));
}

fn drawScope(f: *movy.Frame, vs: *VizState) void {
    const fw = f.w;
    const fh = f.h;
    const base = pxBase(fh);
    const cy = @divTrunc(PX_TOP + base, 2);
    const half: i32 = @divTrunc(base - PX_TOP, 2) - 1;
    const cyf: f32 = @floatFromInt(cy);

    // graticule: center axis + quiet ticks
    f.hline(4, cy, fw - 8, theme.VIZ_SLOT.scale(1.8));
    var gx: i32 = 4;
    while (gx < fw - 4) : (gx += 12) {
        f.px(gx, cy - half, theme.VIZ_SLOT.scale(2.2));
        f.px(gx, cy + half, theme.VIZ_SLOT.scale(2.2));
    }

    // XVIII — the volts, the span and the phase all come from the one
    // scope engine now (src/ui/scope.zig): the master mix has no note
    // to lock to, so it free-runs and triggers on a rising crossing,
    // which is what this page always did.
    vs.scope_gain = scope.autoGain(vs.scope_gain, vs.win_peak, @floatFromInt(half), scope.GAIN_CEIL_MIX);
    const cols: usize = @intCast(@max(fw - 8, 8));
    const sweep = scope.timebase(null, cols, WIN);
    const start = scope.triggerStart(vs.mono[0..WIN], sweep, 0, 512);
    const swept = scope.Sweep{ .start = start, .span = sweep.span, .cycles = 0 };

    // the beam: ice core + violet phosphor written along the whole
    // stroke; with the raised glow_decay, yesterday's waveforms linger
    // as fading ghosts — the trail comes from the buffer's memory
    var prev_y: i32 = cy;
    var x: i32 = 4;
    while (x < fw - 4) : (x += 1) {
        const col = scope.column(vs.mono[0..WIN], swept, cols, @intCast(x - 4));
        const yhi: i32 = @intFromFloat(cyf - col.hi * vs.scope_gain);
        const ylo: i32 = @intFromFloat(cyf - col.lo * vs.scope_gain);
        const yy = std.math.clamp(yhi, PX_TOP + 1, base - 1);
        const yb = std.math.clamp(ylo, PX_TOP + 1, base - 1);
        var y0 = @min(prev_y, yy);
        const y1 = @max(prev_y, yb);
        while (y0 <= y1) : (y0 += 1) {
            f.px(x, y0, theme.VIZ_SCOPE.scale(0.8));
            f.gpx(x, y0, theme.VIZ_SCOPE_GLOW.scale(0.09));
        }
        f.px(x, yy, theme.VIZ_SCOPE);
        f.gpx(x, yy, theme.VIZ_SCOPE_GLOW.scale(0.30));
        prev_y = yb;
    }
    drawBaseline(f, base, vs.rms_smooth);
}

/// Palette: deep blue -> violet -> DUET pink -> white-hot, as three
/// smooth per-channel power curves. The old piecewise RGB lerp had two
/// problems around hotspots: derivative kinks at the color stops (the
/// eye contours them — Mach bands) and a straight-line path to white
/// that cut through a desaturated gray/"brown" valley. Power curves are
/// kink-free and hold the saturated hue until the last ~5% (green only
/// arrives at q^12), so a hotspot blooms pink and tips white with no
/// dirty border ring.
fn plasmaPal(p: f32) V3 {
    const q = std.math.clamp(p, 0.0, 1.0);
    return v3(
        0.95 * std.math.pow(f32, q, 2.2),
        0.76 * std.math.pow(f32, q, 12.0),
        0.06 + 0.94 * std.math.pow(f32, q, 1.4),
    );
}

fn drawPlasma(f: *movy.Frame, vs: *VizState) void {
    const fw = f.w;
    const fh = f.h;
    const bot = fh - 3;
    const t = vs.t;
    const drive = 0.26 + @min(vs.rms_smooth * 2.2, 0.58);
    const cx = (@as(f32, @floatFromInt(fw)) / 24.0) * (0.5 + 0.42 * @sin(t * 0.31));
    const cyc = (@as(f32, @floatFromInt(bot - PX_TOP)) / 24.0) * (0.5 + 0.42 * @cos(t * 0.23));

    var y: i32 = PX_TOP;
    while (y < bot) : (y += 1) {
        const ny = @as(f32, @floatFromInt(y - PX_TOP)) / 24.0;
        var x: i32 = 0;
        while (x < fw) : (x += 1) {
            const nx = @as(f32, @floatFromInt(x)) / 24.0;
            var v = @sin(nx * 1.9 + t * 1.1);
            v += @sin(ny * 2.6 - t * 0.75);
            v += @sin((nx + ny) * 1.6 + t * 0.5);
            const dx = nx - cx;
            const dy = ny - cyc;
            v += @sin(@sqrt(dx * dx + dy * dy) * 3.4 - t * 1.6);
            // the palette's own curves shape the floor/hotspot balance
            const p = (v + 4.0) / 8.0;
            f.px(x, y, plasmaPal(p).scale(drive));
            // whisper of glow at the utmost peaks only. Glow steadies at
            // scale/(1-glow_decay) — anything generous piles into a blob
            // that CLAMPS the composite: a flat pink plateau stamped over
            // the smooth field (the artifact m64 caught). Keep the total
            // under the clamp: 0.012/(1-0.82) ~ 0.07 of headroom used.
            if (p > 0.985) f.gpx(x, y, theme.VIZ_BAR_HI.scale(0.012));
        }
    }
}

// s119c — THE VU PAGE WALKS THE COLUMN MAP. m64: "the VU-Bars do not show
// anything on the SID channels (the mixer does)". The bars indexed
// channels 0..used_chans directly, a number the grid's columns stopped
// being when the SD block got its fixed home (s17); on a duet saved from
// a fresh session every SID bar looked up an empty channel. This pins
// the mapping on test1.zon's shape: 4 IT columns, a DUSK slot, two chips.
test "s119c: a VU bar is a grid COLUMN — the column map names its source" {
    const std2 = @import("std");
    const itf = duet.it.format;
    const t = std2.testing;
    var m = itf.Module{
        .gpa = t.allocator,
        .arena = std2.heap.ArenaAllocator.init(t.allocator),
    };
    defer m.arena.deinit();
    const st = try t.allocator.create(hud.State);
    defer t.allocator.destroy(st);
    st.* = .{};
    st.module = &m;
    st.rig = sidrig.Rig.init(); // it_channels = 4, chip 0 home 52..54
    try st.rig.setModel(0, .mos8580);
    try st.rig.setModel(1, .mos8580); // chip 1 home 55..57
    try st.rig.setDusk(0, true); // DUSK1 at channel 40
    st.sid_mask = st.rig.sdMask();
    st.dusk_mask = st.rig.duskMask();
    st.syn_mask = st.rig.dustMask();
    for (st.rig.chips, 0..) |c, ci| st.sid_voice_chan[ci] = c.chans;
    st.used_chans = st.rig.colCount();
    try t.expectEqual(@as(usize, 11), st.used_chans); // 4 + 1 + 6

    const bc = barCounts(st);
    try t.expectEqual(@as(usize, 11), bc.n_it);
    try t.expectEqual(@as(usize, 11), bc.total);

    // the grid's order: CH01-04, DUSK1, 1:1 1:2 1:3, 2:1 2:2 2:3
    try t.expectEqual(BarSrc{ .it = 0 }, barSrc(st, 0, bc.n_it));
    try t.expectEqual(BarSrc{ .it = 3 }, barSrc(st, 3, bc.n_it));
    try t.expectEqual(BarSrc{ .dusk = 0 }, barSrc(st, 4, bc.n_it));
    try t.expectEqual(BarSrc{ .sd = .{ .chip = 0, .voice = 0 } }, barSrc(st, 5, bc.n_it));
    try t.expectEqual(BarSrc{ .sd = .{ .chip = 0, .voice = 2 } }, barSrc(st, 7, bc.n_it));
    try t.expectEqual(BarSrc{ .sd = .{ .chip = 1, .voice = 0 } }, barSrc(st, 8, bc.n_it));
    try t.expectEqual(BarSrc{ .sd = .{ .chip = 1, .voice = 2 } }, barSrc(st, 10, bc.n_it));

    // ... and the levels follow: chip 1 voice 3's envelope lands on bar 10,
    // the DUSK slot's on bar 4, nothing on the IT bars while stopped
    var vs = VizState{};
    vs.sid_env[1][2] = 0.75;
    vs.dusk_env[0] = 0.5;
    vs.chan_levels[0] = 0.9; // stale while the transport is stopped
    try t.expectEqual(@as(f32, 0.75), barTarget(&vs, st, 10, bc.n_it));
    try t.expectEqual(@as(f32, 0.5), barTarget(&vs, st, 4, bc.n_it));
    try t.expectEqual(@as(f32, 0), barTarget(&vs, st, 0, bc.n_it));
    st.playing = true;
    try t.expectEqual(@as(f32, 0.9), barTarget(&vs, st, 0, bc.n_it));

    // the badge and the names: the grid's own vocabulary
    try t.expect(!barIsSid(st, 4, bc.n_it));
    try t.expect(barIsSid(st, 8, bc.n_it));
    var lb: [5]u8 = undefined;
    try t.expectEqualStrings("01", barLabel(st, 0, bc.n_it, 5, &lb));
    try t.expectEqualStrings("DUSK1", barLabel(st, 4, bc.n_it, 5, &lb));
    try t.expectEqualStrings("K1", barLabel(st, 4, bc.n_it, 3, &lb));
    try t.expectEqualStrings("2:3", barLabel(st, 10, bc.n_it, 3, &lb));
    try t.expectEqualStrings("23", barLabel(st, 10, bc.n_it, 2, &lb));

    // no module (the --shot feed): the bar IS the channel, as before
    st.module = null;
    st.swm = null;
    st.used_chans = 8;
    const bc0 = barCounts(st);
    try t.expectEqual(@as(usize, 8), bc0.total);
    try t.expectEqual(BarSrc{ .it = 5 }, barSrc(st, 5, bc0.n_it));
}
