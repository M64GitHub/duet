//! Logo splash — a bare `duet` launch (no song, no instruments,
//! no project) opens on the empty pattern chrome and ignites the
//! hand-drawn DUET logotype for ~3 seconds; any key skips.
//!
//! The logo is assets/duet.png (embedded at build time), used as a
//! mask: white = solid, black = transparent. It is blown up to the
//! terminal with box-filter coverage sampling — fractional scale, so
//! it fills the frame at any size, with soft 1px edges the bloom
//! loves. The intro stages: two neon strike flickers, an ignition
//! front wiping left -> right (torch beam + white-hot sparks, a row
//! shimmer that settles as the metal cools), an ice -> pink gradient
//! hold with a breathing glow pump, one diagonal light sweep, then a
//! fade where the solid core dies first and the halo rings out like
//! phosphor. Glow feeds are budgeted against scale/(1-glow_decay)
//! accumulation so nothing ever clamps flat (the plasma lesson).

const std = @import("std");
const movy = @import("movy");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;
const V3 = theme.V3;
const v3 = theme.v3;

pub const LOGO_FRAMES: u64 = 180; // ~3 s at 60 fps

/// The TECHTECH — the settling per-row shimmer during ignition (each
/// row rides its own sine while the metal cools, the demoscene
/// classic). OFF for now (m64 wants the intro clean for a while);
/// flip to bring it back, nothing else to touch.
const TECHTECH = false;

/// The NEON STRIKE — two 2-frame stutter flashes before ignition. OFF:
/// at 33 ms each they can read as a display error (m64); the ghost now
/// FADES IN calmly instead. Flip to bring the stutter back.
const STRIKE = false;
const GHOST_FADE: f32 = 22.0; // frames the ghost takes to appear
const IGN_START: f32 = 26.0; // ignition begins once the ghost stands

// ------------------------------------------------------ mask (from PNG)
// Decoded once at startup by movy's lodepng into a coverage mask:
// max channel, floored so near-black paper is exactly transparent.
// Redraw the PNG -> rebuild -> new logo; nothing else to touch.
const LOGO_PNG = @embedFile("duet_logo_png");
const MASK_CAP = 128 * 48; // plenty of room for a redrawn, larger logotype

var mask_w: usize = 0;
var mask_h: usize = 0;
var mask_buf: [MASK_CAP]u8 = undefined;

/// THE INK, not the canvas (s63). The artwork carries a transparent
/// border — one pixel all round today, whatever a redraw gives it
/// tomorrow — and a fit computed from the FILE reserves rows for
/// pixels that draw nothing. At watermark size that border was a
/// quarter of the height: the mark needed 4.5 text rows to put 3.5
/// rows of letters on the page, and a cockpit with four spare rows
/// got no signature at all (m64: *"I also feel the logo has the space
/// most likely"*). The splash and the `--help` masthead are unaffected
/// — they draw the whole file, border and all, into a frame that has
/// room to spare.
var ink_x: usize = 0;
var ink_y: usize = 0;
var ink_w: usize = 0;
var ink_h: usize = 0;

pub fn init(allocator: std.mem.Allocator) !void {
    if (mask_w != 0) return;
    const surf = try movy.RenderSurface.createFromPngData(allocator, LOGO_PNG);
    defer surf.deinit(allocator);
    if (surf.w * surf.h > MASK_CAP) return error.LogoMaskTooBig;
    for (surf.color_map[0 .. surf.w * surf.h], 0..) |c, i| {
        const m = @max(c.r, @max(c.g, c.b));
        mask_buf[i] = if (m < 17) 0 else m;
    }
    mask_w = surf.w;
    mask_h = surf.h;

    var x0: usize = mask_w;
    var y0: usize = mask_h;
    var x1: usize = 0;
    var y1: usize = 0;
    for (0..mask_h) |y| {
        for (0..mask_w) |x| {
            if (mask_buf[y * mask_w + x] == 0) continue;
            x0 = @min(x0, x);
            y0 = @min(y0, y);
            x1 = @max(x1, x);
            y1 = @max(y1, y);
        }
    }
    if (x1 < x0 or y1 < y0) { // an all-black PNG: keep the old behaviour
        ink_x = 0;
        ink_y = 0;
        ink_w = mask_w;
        ink_h = mask_h;
        return;
    }
    ink_x = x0;
    ink_y = y0;
    ink_w = x1 - x0 + 1;
    ink_h = y1 - y0 + 1;
}

inline fn maskAt(mx: i32, my: i32) f32 {
    if (mx < 0 or my < 0) return 0;
    const ux: usize = @intCast(mx);
    const uy: usize = @intCast(my);
    if (ux >= mask_w or uy >= mask_h) return 0;
    return @as(f32, @floatFromInt(mask_buf[uy * mask_w + ux])) / 255.0;
}

/// Box-filter coverage of the mask over [ua,ub) x [va,vb) in mask
/// space. The box spans 2x2 mask cells when upscaling and a little
/// more when the watermark takes a rung below 1:1 (s63) — the loop
/// walks whatever it covers, so both are the same area average.
fn coverage(ua: f32, va: f32, ub: f32, vb: f32) f32 {
    var acc: f32 = 0;
    var my: i32 = @intFromFloat(@floor(va));
    while (@as(f32, @floatFromInt(my)) < vb) : (my += 1) {
        const myf: f32 = @floatFromInt(my);
        const oy = @min(vb, myf + 1.0) - @max(va, myf);
        if (oy <= 0) continue;
        var mx: i32 = @intFromFloat(@floor(ua));
        while (@as(f32, @floatFromInt(mx)) < ub) : (mx += 1) {
            const mxf: f32 = @floatFromInt(mx);
            const ox = @min(ub, mxf + 1.0) - @max(ua, mxf);
            if (ox <= 0) continue;
            acc += maskAt(mx, my) * ox * oy;
        }
    }
    return acc / ((ub - ua) * (vb - va));
}

const WHITE = v3(1.0, 1.0, 1.0);

/// The logotype at 1:1 as half-blocks (two mask rows per text line,
/// ice -> pink gradient truecolor) — the --help masthead. Fully empty
/// row pairs collapse, trailing blanks are trimmed; `color = false`
/// emits bare glyphs for pipes / NO_COLOR. Call init() first.
pub fn writeHelpLogo(w: anytype, color: bool, indent: []const u8) !void {
    if (mask_w == 0) return;
    const mh: f32 = @floatFromInt(@max(mask_h - 1, 1));
    var y: usize = 0;
    while (y < mask_h) : (y += 2) {
        var last: usize = 0;
        var any = false;
        for (0..mask_w) |x| {
            if (mask_buf[y * mask_w + x] > 0 or
                (y + 1 < mask_h and mask_buf[(y + 1) * mask_w + x] > 0))
            {
                last = x;
                any = true;
            }
        }
        if (!any) continue;
        try w.writeAll(indent);
        for (0..last + 1) |x| {
            const top = mask_buf[y * mask_w + x] > 0;
            const bot = y + 1 < mask_h and mask_buf[(y + 1) * mask_w + x] > 0;
            if (!top and !bot) {
                try w.writeAll(" ");
            } else if (!color) {
                try w.writeAll(if (top and bot) "█" else if (top) "▀" else "▄");
            } else {
                const tc = theme.LOGO_ICE.lerp(theme.LOGO_PINK, @as(f32, @floatFromInt(y)) / mh).toRgb();
                const bc = theme.LOGO_ICE.lerp(theme.LOGO_PINK, @as(f32, @floatFromInt(y + 1)) / mh).toRgb();
                if (top and bot)
                    try w.print("\x1b[38;2;{d};{d};{d};48;2;{d};{d};{d}m▀\x1b[0m", .{
                        tc.r, tc.g, tc.b, bc.r, bc.g, bc.b,
                    })
                else if (top)
                    try w.print("\x1b[38;2;{d};{d};{d}m▀\x1b[0m", .{ tc.r, tc.g, tc.b })
                else
                    try w.print("\x1b[38;2;{d};{d};{d}m▄\x1b[0m", .{ bc.r, bc.g, bc.b });
            }
        }
        try w.writeAll("\n");
    }
}

/// THE WATERMARK (s60) — the logotype standing quietly in a page's own
/// empty space, at a fraction of the splash's light. The cockpit is the
/// FIRST SCREEN now, and the room under its last chapter read as a page
/// that stopped rather than a page that ends.
///
/// Same mask, same box-filter coverage, same theme.LOGO_ICE -> theme.LOGO_PINK ramp as the
/// splash: this is the program's face, not a near-miss of it. What
/// differs is the LIGHT. The solid is lerped `alpha` of the way from
/// the page's own backdrop (recomputed here, exactly as the splash and
/// `hud.drawPixels` do, so the mark sits IN the gradient rather than on
/// top of a guess), and the glow feed is a twentieth of the splash's
/// steady one — a filled shape feeding the blur from its interior
/// drifts white (the M11 rule), and a watermark that blooms is not a
/// watermark. It is also perfectly STATIC: identical bytes every frame,
/// so the dirty-row encoder never re-sends those rows.
///
/// The box is a PIXEL rect; the mark is fitted inside it with its
/// aspect kept, then seated bottom-right — the classic watermark seat,
/// and the one that balances a page whose every row is left-aligned.
/// Too small a box draws NOTHING rather than a smear.
/// Which sizes the mark may use. `.crisp` is the whole-pixels-per-mask-
/// pixel look the wordmark shipped with; `.reduced` opens the rungs
/// below it, for a page whose spare room is a row short of 1:1.
pub const MarkFit = enum { crisp, reduced };

/// The scale the box affords, or null when even the smallest rung is
/// too big for it. Split out of `drawMark` so the caller can ask for
/// the CRISP answer everywhere it might fit before settling for a
/// smaller one (`projview.drawPixels` walks its band ladder twice).
fn markScale(bw: i32, bh: i32, fit: MarkFit) ?f32 {
    const iwf: f32 = @floatFromInt(ink_w);
    const ihf: f32 = @floatFromInt(ink_h);
    // WHOLE PIXELS PER MASK PIXEL. The splash scales fractionally
    // because at its size the soft box-filtered edge is what the bloom
    // eats; the logotype is an OUTLINE mark, though, and at watermark
    // size a fractional scale spreads its 1px strokes over two pixels
    // each until the letterforms close up and it reads as a lit BLOCK.
    // Floored, s = 1 is exactly the `--help` masthead's 1:1 (one mask
    // pixel per half-block), and every step up stays crisp.
    //
    // ... and CAPPED (m64's eye, s60): the box grows with the window,
    // and an outline mark grows its STROKES with the scale, so past
    // `theme.logo_mark_max_s` the signature turns into a slab-lettered
    // shape behind the page. Zooming the font out gives the mark more
    // air now, not more size.
    const s = @min(@floor(@min(
        @as(f32, @floatFromInt(bw)) / iwf,
        @as(f32, @floatFromInt(bh)) / ihf,
    )), theme.logo_mark_max_s);
    if (s >= 1.0) return s;
    if (fit == .crisp) return null;

    // THE LOWER RUNGS (s63, m64: *"when it does not fit in the
    // calculated size - let it try the lower sizes, it might fit
    // then"*). Below 1:1 the only honest ladder is whole OUTPUT
    // pixels: each rung is one pixel shorter, the aspect follows, and
    // the box filter AVERAGES the mask down rather than smearing it up
    // — the failure the floor above guards against is an upscale, and
    // this is not one. `theme.logo_mark_min_px` is where the letters
    // stop being letters; under that we still draw nothing.
    const iw: i32 = @intCast(ink_w);
    const ih: i32 = @intCast(ink_h);
    var hp: i32 = @min(bh, ih - 1);
    while (hp >= theme.logo_mark_min_px) : (hp -= 1) {
        const wp = @divTrunc(iw * hp + @divTrunc(ih, 2), ih); // aspect, rounded
        if (wp <= bw) return @as(f32, @floatFromInt(hp)) / ihf;
    }
    return null;
}

pub fn drawMark(f: *movy.Frame, bx: i32, by: i32, bw: i32, bh: i32, alpha: f32, fit: MarkFit) bool {
    if (mask_w == 0 or ink_w == 0 or bw <= 0 or bh <= 0) return false;
    const iwf: f32 = @floatFromInt(ink_w);
    const ihf: f32 = @floatFromInt(ink_h);
    const s = markScale(bw, bh, fit) orelse return false;
    const w: i32 = @intFromFloat(@round(iwf * s));
    const h: i32 = @intFromFloat(@round(ihf * s));
    const x0 = bx + bw - w;
    const y0 = by + bh - h;
    const x0f: f32 = @floatFromInt(x0);
    const y0f: f32 = @floatFromInt(y0);
    // the mask is sampled from the INK's corner, so the artwork's
    // transparent border costs the page nothing
    const inkxf: f32 = @floatFromInt(ink_x);
    const inkyf: f32 = @floatFromInt(ink_y);
    const inv_s = 1.0 / s;
    const fh = f.h;

    var dy: i32 = @max(y0, 0);
    while (dy < @min(y0 + h, fh)) : (dy += 1) {
        const dyf: f32 = @floatFromInt(dy);
        const ny = dyf / @as(f32, @floatFromInt(@max(fh - 1, 1)));
        const bgc = theme.BG_TOP.lerp(theme.BG_BOT, ny);
        const va = (dyf - y0f) * inv_s;
        var dx: i32 = @max(x0, 0);
        while (dx < @min(x0 + w, f.w)) : (dx += 1) {
            const ua = (@as(f32, @floatFromInt(dx)) - x0f) * inv_s;
            const cov = coverage(inkxf + ua, inkyf + va, inkxf + ua + inv_s, inkyf + va + inv_s);
            if (cov <= 0.004) continue;
            const base = theme.LOGO_ICE.lerp(theme.LOGO_PINK, std.math.clamp(
                (va + 0.5 * inv_s) / ihf * 1.2 - 0.1,
                0.0,
                1.0,
            ));
            f.px(dx, dy, bgc.lerp(base, alpha * cov));
            f.gpx(dx, dy, base.scale(theme.logo_mark_glow * cov));
        }
    }
    return true;
}

fn ss(x: f32) f32 {
    const t = std.math.clamp(x, 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

pub const Geom = struct { s: f32, x0: i32, y0: i32, w: i32, h: i32 };

/// Mask scale + top-left + blown-up size, shared by pixels and the
/// text tagline. Fractional scale: the logo grows with the terminal.
pub fn geom(fw: i32, fh: i32) Geom {
    const mw: f32 = @floatFromInt(@max(mask_w, 1));
    const mh: f32 = @floatFromInt(@max(mask_h, 1));
    const fwf: f32 = @floatFromInt(fw);
    const fhf: f32 = @floatFromInt(fh);
    const s = std.math.clamp(
        @min((fwf - 6.0) / mw, (fhf - 22.0) / mh),
        1.0,
        10.0,
    );
    const w: i32 = @intFromFloat(@round(mw * s));
    const h: i32 = @intFromFloat(@round(mh * s));
    return .{
        .s = s,
        .x0 = @divTrunc(fw - w, 2),
        .y0 = @divTrunc(fh - h, 2) - 2,
        .w = w,
        .h = h,
    };
}

/// Header + footer chrome (the "empty pattern screen") + the tagline.
pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    hud.drawHeader(c, st);
    c.putRepeat(0, c.h - 2, c.w, '─', theme.sep, theme.bg);
    c.fillRow(c.h - 1, theme.text, theme.header_bg);
    c.putStr(1, c.h - 1, st.keyHint(), theme.text, theme.header_bg);
    const tag = "[any key skips]";
    if (tag.len + 1 < c.w)
        c.putStr(c.w - tag.len - 1, c.h - 1, tag, theme.text_dim, theme.header_bg);

    const g = geom(@intCast(c.w), @intCast(c.h * 2));
    const line = "IMPULSE // SID TERMINAL TRACKER";
    if (g.y0 + g.h > 0) {
        const tr: usize = @intCast(@divTrunc(g.y0 + g.h, 2) + 2);
        if (tr < c.h - 3 and line.len < c.w)
            c.putStr((c.w - line.len) / 2, tr, line, theme.text_dim, theme.bg);
    }
}

pub fn drawPixels(f: *movy.Frame, frame_no: u64) void {
    const fw = f.w;
    const fh = f.h;
    const fr: f32 = @floatFromInt(frame_no);

    // the standard backdrop: gradient, breathing strips, motes
    var y: i32 = 0;
    while (y < fh) : (y += 1) {
        const ny = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(@max(fh - 1, 1)));
        f.hline(0, y, fw, theme.BG_TOP.lerp(theme.BG_BOT, ny));
    }
    f.ghline(0, 5, fw, theme.GLOW_STRIP.scale(0.045 + 0.02 * @sin(fr / 60.0 * 1.6)));
    f.ghline(0, fh - 4, fw, theme.GLOW_STRIP.scale(0.03));
    var i: i32 = 0;
    while (i < 40) : (i += 1) {
        const mx = @mod(i * 37, fw);
        const my = 8 + @mod(i * 53, @max(fh - 14, 1));
        f.gpx(mx, my, theme.MOTE.scale(0.05));
    }

    if (mask_w == 0) return; // init() never ran — backdrop only

    const g = geom(fw, fh);
    const x0f: f32 = @floatFromInt(g.x0);
    const y0f: f32 = @floatFromInt(g.y0);
    const inv_s = 1.0 / g.s;
    const mwf: f32 = @floatFromInt(mask_w);
    const mhf: f32 = @floatFromInt(mask_h);

    // ---- timeline ----
    // fade: the solid core dies first, the glow feed shortly after,
    // then the persistent buffer rings out on its own (phosphor)
    const fade_solid = 1.0 - ss((fr - 146.0) / 22.0); // gone by 168
    const fade_glow = 1.0 - ss((fr - 150.0) / 22.0); // gone by 172
    if (fade_glow <= 0.001) return;

    // the intro head (m64's re-cut): the ghost fades in first — a calm
    // apparition — then ignition runs; the strike stutter sleeps above
    const flick: f32 = if (STRIKE)
        (if (fr >= 3 and fr < 5) 0.22 else if (fr >= 7 and fr < 9) 0.34 else 0.0)
    else
        0.0;
    const ghost = (0.055 + flick) * ss(fr / GHOST_FADE);

    // ignition front, eased across the mask (mask-u units)
    const ign_t = ss((fr - IGN_START) / 56.0); // 0..1 over 56 frames
    const front = -2.5 + ign_t * (mwf + 6.0);
    const ign_a = ss((fr - (IGN_START - 2.0)) / 6.0) *
        (1.0 - ss((fr - (IGN_START + 50.0)) / 8.0));

    // settling row shimmer: +-2.5 px early, dead once fully ignited
    const shim_amp: f32 = if (TECHTECH) 2.5 * (1.0 - ign_t) * (1.0 - ign_t) else 0.0;

    // glow pump: the halo breathes once the logo is lit
    const pump = (0.5 + 0.5 * @sin(fr * 0.11)) * ign_t;

    // diagonal specular sweep after the letters are lit (dest space);
    // the band runs the logo's full d = x + y/2 extent, edge to edge
    const sweep_on = fr >= 98.0 and fr <= 138.0;
    const band_w = 0.09 * @as(f32, @floatFromInt(g.w));
    const d_lo = @as(f32, @floatFromInt(g.x0)) +
        @as(f32, @floatFromInt(g.y0)) * 0.5 - band_w;
    const d_hi = @as(f32, @floatFromInt(g.x0 + g.w)) +
        @as(f32, @floatFromInt(g.y0 + g.h)) * 0.5 + band_w;
    const band = d_lo + (fr - 98.0) / 40.0 * (d_hi - d_lo);

    // gradient phase drifts slowly so the hold never reads static
    const drift = 0.06 * @sin(fr * 0.021);

    var dy: i32 = g.y0;
    while (dy < g.y0 + g.h) : (dy += 1) {
        const dyf: f32 = @floatFromInt(dy);
        const off = shim_amp * @sin(dyf * 0.33 + fr * 0.31);
        const ny = dyf / @as(f32, @floatFromInt(@max(fh - 1, 1)));
        const bgc = theme.BG_TOP.lerp(theme.BG_BOT, ny);
        var dx: i32 = g.x0 - 3;
        while (dx < g.x0 + g.w + 3) : (dx += 1) {
            const dxf: f32 = @floatFromInt(dx);
            const ua = (dxf - x0f - off) * inv_s;
            const va = (dyf - y0f) * inv_s;
            const cov = coverage(ua, va, ua + inv_s, va + inv_s);
            if (cov <= 0.004) continue;

            const uc = ua + 0.5 * inv_s;
            const vc = va + 0.5 * inv_s;

            const lit = ss((front - uc) * 0.66); // ~1.5-cell ignition edge
            const spark = ss(1.0 - @abs(uc - front) / 2.2) * ign_a;
            var swp: f32 = 0;
            if (sweep_on) {
                const d = @abs(dxf + dyf * 0.5 - band);
                swp = ss(1.0 - d / band_w) * 0.9;
            }

            // fresh pixels flash white-hot, then settle to the gradient
            const a = @min(lit + (1.0 - lit) * ghost + spark * 0.85, 1.0) * fade_solid;
            const base = theme.LOGO_ICE.lerp(
                theme.LOGO_PINK,
                std.math.clamp(vc / mhf * 1.2 - 0.1 + drift, 0.0, 1.0),
            );
            const hot = @max(spark, swp);
            if (a > 0.003)
                f.px(dx, dy, bgc.lerp(base.lerp(WHITE, hot), a * cov));

            // bloom: the steady feed stays small (accumulates ~5-6x);
            // spark/sweep/strike are moving transients and may spend more
            const feed = (0.022 + 0.020 * pump) * lit * fade_solid +
                spark * 0.11 + swp * 0.09 * fade_solid + flick * 0.05;
            f.gpx(dx, dy, base.lerp(WHITE, hot).scale(feed * cov * fade_glow));
        }
    }

    // the torch: a glow-only beam standing on the ignition front
    if (ign_a > 0.003) {
        const bx: i32 = @intFromFloat(@round(x0f + front * g.s));
        f.gvline(bx, g.y0 - 2, g.h + 4, theme.LOGO_ICE.lerp(WHITE, 0.5).scale(0.10 * ign_a));
        f.gvline(bx - 1, g.y0 - 1, g.h + 2, theme.LOGO_ICE.scale(0.05 * ign_a));
        f.gvline(bx + 1, g.y0 - 1, g.h + 2, theme.LOGO_PINK.scale(0.04 * ign_a));
    }
}
