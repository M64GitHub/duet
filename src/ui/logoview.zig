//! Logo splash — a bare `duetracker` launch (no song, no instruments,
//! no project) opens on the empty pattern chrome and ignites D U E T
//! in the pixel/glow layer for ~3 seconds; any key skips. The letters
//! are 5x7 glyphs scaled to the terminal, ice -> pink vertical
//! gradient, staggered fade-in, one light sweep, smooth fade-out.
//! Glow feeds are budgeted against scale/(1-glow_decay) accumulation
//! so nothing ever clamps flat (the plasma lesson).

const std = @import("std");
const movy = @import("movy");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;
const V3 = theme.V3;
const v3 = theme.v3;

pub const LOGO_FRAMES: u64 = 180; // ~3 s at 60 fps

// 5x7 glyphs, MSB = leftmost column
const GLYPHS = [4][7]u8{
    .{ 0b11110, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b11110 }, // D
    .{ 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b10001, 0b01110 }, // U
    .{ 0b11111, 0b10000, 0b10000, 0b11110, 0b10000, 0b10000, 0b11111 }, // E
    .{ 0b11111, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100, 0b00100 }, // T
};
// letter cell = 5 cols + 2 gap -> step 7, total 4*7 - 2 = 26 units
const LOGO_UNITS: i32 = 26;

const ICE = v3(0.55, 0.85, 1.0);
const PINK = theme.VIZ_BAR_HI;
const WHITE = v3(1.0, 1.0, 1.0);

fn ss(x: f32) f32 {
    const t = std.math.clamp(x, 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

pub const Geom = struct { s: i32, x0: i32, y0: i32 };

/// Letter scale + top-left, shared by pixels and the text tagline.
pub fn geom(fw: i32, fh: i32) Geom {
    var s: i32 = @min(@divTrunc(fw - 10, LOGO_UNITS), @divTrunc(fh - 24, 7));
    s = std.math.clamp(s, 2, 6);
    return .{
        .s = s,
        .x0 = @divTrunc(fw - LOGO_UNITS * s, 2),
        .y0 = @divTrunc(fh - 7 * s, 2) - 2,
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
    const tr: usize = @intCast(@divTrunc(g.y0 + 7 * g.s, 2) + 2);
    if (tr < c.h - 3 and line.len < c.w)
        c.putStr((c.w - line.len) / 2, tr, line, theme.text_dim, theme.bg);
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

    const g = geom(fw, fh);
    const sf: f32 = @floatFromInt(g.s);
    const fade_out = 1.0 - ss((fr - 150.0) / 28.0);
    if (fade_out <= 0.001) return;

    // light sweep: one diagonal band crossing after the letters are lit
    const sweep_on = fr >= 80.0 and fr <= 140.0;
    const band = @as(f32, @floatFromInt(g.x0 - 12)) +
        (fr - 80.0) / 60.0 * (@as(f32, LOGO_UNITS) * sf + 24.0);

    for (GLYPHS, 0..) |glyph, li| {
        // staggered ignition: D, then U, E, T
        const alpha = ss((fr - @as(f32, @floatFromInt(li)) * 18.0) / 25.0) * fade_out;
        if (alpha <= 0.001) continue;
        const lx = g.x0 + @as(i32, @intCast(li)) * 7 * g.s;
        for (glyph, 0..) |bits, row| {
            const ry = g.y0 + @as(i32, @intCast(row)) * g.s;
            const base = ICE.lerp(PINK, @as(f32, @floatFromInt(row)) / 6.0);
            var cbit: u3 = 0;
            while (cbit < 5) : (cbit += 1) {
                if ((bits >> (4 - cbit)) & 1 == 0) continue;
                const cx = lx + @as(i32, cbit) * g.s;
                var sweep: f32 = 0;
                if (sweep_on) {
                    const d = @abs(@as(f32, @floatFromInt(cx)) + sf * 0.5 +
                        @as(f32, @floatFromInt(row)) * sf * 0.5 - band);
                    sweep = ss(1.0 - d / (2.2 * sf)) * 0.85;
                }
                const col = base.lerp(WHITE, sweep).scale(alpha);
                f.rect(cx, ry, g.s, g.s, col);
                // bloom: steady feed stays small (accumulates ~5-6x)
                f.grect(cx, ry, g.s, g.s, base.scale((0.028 + sweep * 0.10) * alpha));
            }
        }
    }
}
