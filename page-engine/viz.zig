//! DUET's visualizer (src/app/ui/vizview.zig, drawn by movy) as a WebAssembly file for the product page, and a small
//! demo part in the same picture. The page fills in the sound and the levels, calls `frame`, and reads back the pixels
//! and the letters. Built by build.sh. GPL-2.0-or-later.
const std = @import("std");
const app = @import("app");
const movy = @import("movy");
const duet = @import("duet");
const theme = app.theme;
const hud = app.hud;
const V3 = theme.V3;
const v3 = theme.v3;
const gpa = std.heap.wasm_allocator;

var st: hud.State = .{};
var vs: app.vizview.VizState = .{};
var frame_: ?*movy.Frame = null;
var canvas: app.TextCanvas = undefined;
export var pixels: [1 << 18]u8 = @splat(0); // RGBA, up to 65536 pixels
export var cells: [65536]u32 = @splat(0); // two words a cell: character | fg, bg
var strip: []u8 = &.{};
var strip_w: i32 = 0;
var strip_h: i32 = 1;
var strip_adv: i32 = 1; // the width of a letter: each one rides the wave as a whole
var scroll: f32 = 0;
var loop_no: u32 = 0;

export fn alloc(n: usize) ?[*]u8 {
    return (gpa.alloc(u8, n) catch return null).ptr;
}
/// The co-play whose columns the VU page names: an .it and an .swm.
export fn songs(it: [*]const u8, it_len: usize, sw: [*]const u8, sw_len: usize, channels: usize) c_int {
    st.module = duet.it.loader.load(gpa, it[0..it_len]) catch return -1;
    st.swm = duet.sid.swmod.load(gpa, sw[0..sw_len]) catch return -2;
    st.used_chans = channels;
    return 0;
}
/// The page in text cells: movy draws two pixels per cell, one above the other.
export fn size(cols: usize, rows: usize) c_int {
    if (cols * rows * 2 * 4 > pixels.len or cols * rows * 2 > cells.len) return -1;
    if (frame_) |f| {
        f.deinit();
        canvas.deinit();
    }
    frame_ = movy.Frame.init(gpa, @intCast(cols), @intCast(rows * 2)) catch return -2;
    canvas = app.TextCanvas.init(gpa, cols, rows) catch return -3;
    app.logoview.init(gpa) catch {};
    return 0;
}
export fn samples() [*]f32 {
    return &vs.smp;
}
export fn channel(i: usize, v: f32) void {
    if (i < vs.chan_levels.len) vs.chan_levels[i] = v;
}
export fn voice(i: usize, v: f32) void {
    if (i < 3) vs.sid_env[0][i] = v;
}
export fn mode(m: u8, bars: u8) void {
    st.viz = std.meta.intToEnum(hud.Viz, m) catch .vu;
    st.bar_style = std.meta.intToEnum(hud.BarStyle, bars) catch .clean;
}
export fn playing(on: c_int) void {
    st.playing = on != 0;
}
export fn scheme(i: usize, walk: c_int) void {
    if (walk != 0) theme.fadeTo(i, st.frame_no) else theme.apply(i);
}
fn present(text: bool) void {
    const f = frame_.?;
    f.composite();
    for (f.surface.color_map[0..f.n], 0..) |c, i| pixels[i * 4 ..][0..4].* = .{ c.r, c.g, c.b, 255 };
    if (!text) return;
    canvas.clear();
    app.vizview.drawText(&canvas, &st);
    for (canvas.cells, 0..) |c, i| {
        cells[i * 2] = @as(u32, c.ch) | 0;
        cells[i * 2] = (@as(u32, @min(c.ch, 0xffff)) << 16) | rgb565(c.fg);
        cells[i * 2 + 1] = rgb24(c.bg);
    }
}
fn rgb24(c: theme.Rgb) u32 {
    return (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b;
}
fn rgb565(c: theme.Rgb) u32 {
    return (@as(u32, c.r >> 3) << 11) | (@as(u32, c.g >> 2) << 5) | (c.b >> 3);
}
/// One frame of the tracker's visualizer page, as its own frame loop draws it.
export fn frame() void {
    const f = frame_ orelse return;
    st.frame_no += 1;
    theme.tick(st.frame_no);
    vs.update(&st);
    f.beginFrame();
    app.vizview.drawPixels(f, &st, &vs);
    present(true);
}

// ------------------------------------------------------------ the greetings
/// The scroller as one long strip of `w` x `h` bytes, drawn by the host: 0 = nothing, else how deep the pixel lies
/// in its letter, 1 = the rim .. 255 = the heart of the tube.
export fn greetings(w: usize, h: usize, adv: usize) ?[*]u8 {
    strip_adv = @intCast(@max(1, adv));
    strip = gpa.alloc(u8, w * h) catch return null;
    strip_w = @intCast(w);
    strip_h = @intCast(h);
    scroll = 0;
    loop_no = 0;
    return strip.ptr;
}
fn sin(x: f32) f32 {
    return @sin(x);
}
/// A demo part: stars, copper bars, the logo, a sine scroller and its mirror in the water. `dt` in frames of
/// 1/60 s, `level` and `beat` 0..1 from the song. Answers how often the text has gone round.
export fn party(dt: f32, level: f32, beat: f32, speed: f32) u32 {
    const f = frame_ orelse return 0;
    st.frame_no += 1;
    theme.tick(st.frame_no);
    f.glow_decay = 0.80;
    f.beginFrame();
    const w = f.w;
    const h = f.h;
    const fw: f32 = @floatFromInt(w);
    const fh: f32 = @floatFromInt(h);
    vs.t += dt * (1.0 / 60.0);
    const t = vs.t;
    const horizon: i32 = @intFromFloat(fh * 0.78);
    var y: i32 = 0;
    while (y < h) : (y += 1) f.hline(0, y, w, theme.BG_TOP.lerp(theme.BG_BOT, @as(f32, @floatFromInt(y)) / fh));

    // three layers of stars, the near ones fast
    var i: i32 = 0;
    var seed: u32 = 0x64;
    while (i < 110) : (i += 1) {
        const layer: f32 = @floatFromInt(@mod(i, 3) + 1);
        seed = seed *% 1664525 +% 1013904223;
        const sx: f32 = @as(f32, @floatFromInt(seed >> 16)) / 65536.0;
        seed = seed *% 1664525 +% 1013904223;
        const x = @mod(sx * fw - t * 9.0 * layer, fw);
        const sy: i32 = @intFromFloat(@as(f32, @floatFromInt(seed >> 16)) / 65536.0 * @as(f32, @floatFromInt(horizon)));
        f.gpx(@intFromFloat(x), sy, theme.LOGO_ICE.scale(0.05 * layer + 0.05 * beat));
        if (layer == 3) f.px(@intFromFloat(x), sy, theme.LOGO_ICE.scale(0.35));
    }

    // copper bars, behind everything
    const hues = [_]V3{ theme.LOGO_PINK, theme.STRIP_SID_HI, theme.LOGO_ICE, theme.VIZ_SCOPE_GLOW };
    for (hues, 0..) |c, k| {
        const kf: f32 = @floatFromInt(k);
        const cy = fh * 0.40 + sin(t * 1.15 + kf * 0.72) * fh * 0.27;
        var d: i32 = -4;
        while (d <= 4) : (d += 1) {
            const q = 1.0 - @abs(@as(f32, @floatFromInt(d))) / 5.0;
            const yy: i32 = @as(i32, @intFromFloat(cy)) + d;
            if (yy < 0 or yy >= horizon) continue;
            f.hline(0, yy, w, c.scale(q * q * (0.34 + 0.22 * beat)));
            f.ghline(0, yy, w, c.scale(q * 0.014));
        }
    }

    // the text rides a sine; every column of a letter has its own height
    scroll += dt * speed;
    const total: f32 = @as(f32, @floatFromInt(strip_w)) + fw;
    if (scroll > total) {
        scroll -= total;
        loop_no += 1;
    }
    const mid = fh * 0.45 - @as(f32, @floatFromInt(strip_h)) * 0.5;
    const amp = fh * (0.115 + 0.045 * level);
    const deep = @as(f32, @floatFromInt(h - horizon));
    var x: i32 = 0;
    while (x < w) : (x += 1) {
        const tx = @as(i32, @intFromFloat(scroll)) + x - w;
        if (tx < 0 or tx >= strip_w) continue;
        const xf: f32 = @as(f32, @floatFromInt(@divTrunc(tx, strip_adv) * strip_adv + @divTrunc(strip_adv, 2) + w)) - scroll;
        const top: i32 = @intFromFloat(mid + sin(xf * 0.027 + t * 2.1) * amp + sin(xf * 0.010 - t * 1.3) * amp * 0.45);
        var r: i32 = 0;
        while (r < strip_h) : (r += 1) {
            const m = strip[@intCast(r * strip_w + tx)];
            if (m == 0) continue;
            const c = theme.LOGO_ICE.lerp(theme.LOGO_PINK, @as(f32, @floatFromInt(r)) / @as(f32, @floatFromInt(strip_h - 1)));
            const core = @as(f32, @floatFromInt(m)) / 255.0; // white-hot inside, the scheme's colour at the rim
            const yy = top + r;
            if (yy >= 0 and yy < horizon) {
                f.px(x, yy, c.scale(0.80 + 0.20 * core).lerp(v3(1, 1, 1), @min(1.0, core * (0.55 + 0.35 * beat))));
                f.gpx(x, yy, c.scale(0.045 + 0.05 * beat));
            }
            // ... and in the water: upside down, thinner, broken by the waves
            if (@mod(yy, 3) != 0) continue;
            const my = horizon + @divTrunc(horizon - yy, 3);
            if (my <= horizon or my >= h) continue;
            const wob: i32 = @intFromFloat(sin(@as(f32, @floatFromInt(my)) * 0.9 + t * 5.0) * 1.8);
            f.gpx(x + wob, my, c.scale(0.11 - 0.07 * @as(f32, @floatFromInt(my - horizon)) / deep));
        }
    }
    f.hline(0, horizon, w, theme.LOGO_ICE.scale(0.10 + 0.25 * beat));
    f.ghline(0, horizon, w, theme.LOGO_ICE.scale(0.02 + 0.05 * beat));
    present(false);
    return loop_no;
}
