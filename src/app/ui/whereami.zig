//! WHERE AM I: the name of the place, always in the same spot of the top line, on a colour of its
//! own, and once in big letters over the page when the place has just changed.
//!
//! The five kinds of instrument have a colour each, the same one in every scheme: what tells DUST
//! from DUSK to a tired eye is the colour, before any letter is read.

const std = @import("std");
const canvas_mod = @import("canvas.zig");
const theme = @import("theme.zig");
const motion = @import("motion.zig");
const hud = @import("hud.zig");

const TextCanvas = canvas_mod.TextCanvas;
const Rgb = canvas_mod.Rgb;

pub const Place = struct {
    page: hud.Page,
    sec: ?hud.RackSec = null,

    pub fn of(st: *const hud.State) Place {
        const p = st.page();
        return .{ .page = p, .sec = if (p == .instruments) st.rackSec() else null };
    }

    pub fn name(self: Place) []const u8 {
        if (self.sec) |s| return switch (s) {
            .iti => "IT INSTRUMENTS",
            .smp => "SAMPLES",
            .pool => "SID",
            .bank => "SID", // W## or S##: one word for one thing
            .dust => "DUST",
            .dusk => "DUSK",
        };
        return switch (self.page) {
            .project => "PROJECT",
            .song => "SONG",
            .song_swm => "SWM SONG",
            .pattern => "PATTERN",
            .instruments => "INSTRUMENTS",
            .mixer => "MIXER",
            .mixer_fx => "MIXER FX",
            .visualizer => "VISUALIZER",
        };
    }

    pub fn colour(self: Place) Rgb {
        if (self.sec) |s| return switch (s) {
            .iti => rgb(112, 232, 140), // green
            .smp => rgb(96, 170, 255), // blue
            .pool, .bank => rgb(255, 190, 70), // the SID's amber
            .dust => rgb(255, 96, 190), // pink
            .dusk => rgb(64, 232, 224), // teal
        };
        return theme.text_bright;
    }
};

fn rgb(r: u8, g: u8, b: u8) Rgb {
    return .{ .r = r, .g = g, .b = b };
}

/// Where the chip stands in the top line: after the wordmark.
pub const CHIP_X = 11;

pub fn chipW(p: Place) usize {
    return p.name().len + 2;
}

/// The chip in the top line. Returns the column after it.
pub fn chip(c: *TextCanvas, x: usize, y: usize, p: Place) usize {
    const s = p.name();
    c.put(x, y, ' ', theme.bg, p.colour());
    c.putStr(x + 1, y, s, theme.bg, p.colour());
    c.put(x + 1 + s.len, y, ' ', theme.bg, p.colour());
    return x + s.len + 2;
}

const IN_MS = 90;
const HOLD_MS = 500;
const OUT_MS = 330;

/// The big name. It starts when the place changes and takes no key; a key that goes nowhere
/// sends it away.
pub const Sign = struct {
    place: ?Place = null,
    at: u64 = 0,
    up: bool = false,
    gone_at: ?u64 = null,

    /// Once a frame, before drawing. `pressed`: a key came in since the last frame.
    pub fn step(self: *Sign, now: Place, frame: u64, pressed: bool) void {
        const was = self.place orelse {
            self.place = now; // the first picture announces nothing
            return;
        };
        if (!std.meta.eql(was, now)) {
            const showing = self.level(frame);
            self.place = now;
            self.up = true;
            self.gone_at = null;
            // one place after the other in quick steps: it stays up, only the name changes
            self.at = if (showing > 0.5) frame -| motion.frames(IN_MS) else frame;
        } else if (pressed and self.up and self.gone_at == null and self.level(frame) > 0) {
            self.gone_at = frame;
        }
    }

    /// 0 = not there, 1 = there.
    pub fn level(self: *const Sign, frame: u64) f32 {
        if (motion.settled or !self.up) return 0;
        const e = frame -| self.at;
        const in = motion.frames(IN_MS);
        const hold = in + motion.frames(HOLD_MS);
        const out = motion.frames(OUT_MS);
        var k: f32 = if (e < in) @as(f32, @floatFromInt(e + 1)) / @as(f32, @floatFromInt(in)) else if (e < hold) 1 else if (e < hold + out) 1 - @as(f32, @floatFromInt(e - hold)) / @as(f32, @floatFromInt(out)) else 0;
        if (self.gone_at) |g| {
            const quick = motion.frames(120);
            const d = frame -| g;
            k = @min(k, if (d >= quick) 0 else 1 - @as(f32, @floatFromInt(d)) / @as(f32, @floatFromInt(quick)));
        }
        return k;
    }

    pub const Box = struct { x0: usize, y0: usize, w: usize, h: usize, fits: bool, shade: f32 };

    /// Where it stands now, null = nowhere. `shade`: how dark the picture below has to be, the
    /// glow and the waveforms are no text cells and fade by themselves.
    pub fn box(self: *const Sign, cols: usize, rows: usize, frame: u64) ?Box {
        const k = self.level(frame);
        if (k <= 0) return null;
        const s = (self.place orelse return null).name();
        const big = wordW(s);
        const fits = big + 8 <= cols;
        const w = if (fits) big + 8 else s.len * 2 + 7;
        const h: usize = if (fits) 7 else 5;
        if (w > cols or h + 4 > rows) return null;
        return .{
            .x0 = (cols - w) / 2,
            .y0 = (rows - h) / 2,
            .w = w,
            .h = h,
            .fits = fits,
            .shade = 1 - @min(1, k * 2) * 0.92,
        };
    }

    pub fn draw(self: *const Sign, c: *TextCanvas, frame: u64) void {
        const b_ = self.box(c.w, c.h, frame) orelse return;
        const k = self.level(frame);
        const p = self.place.?;
        const s = p.name();
        const fits = b_.fits;
        const w = b_.w;
        const h = b_.h;
        const x0 = b_.x0;
        const y0 = b_.y0;
        const ink = p.colour();
        const ground = theme.mix(theme.bg, ink, 0.12);
        for (0..h) |y| for (0..w) |x| {
            const edge_y = y == 0 or y == h - 1;
            const edge_x = x == 0 or x == w - 1;
            const ch: u21 = if (edge_y and edge_x)
                (if (y == 0) (if (x == 0) @as(u21, 0x250F) else 0x2513) else (if (x == 0) @as(u21, 0x2517) else 0x251B))
            else if (edge_y) 0x2501 else if (edge_x) 0x2503 else ' ';
            over(c, x0 + x, y0 + y, ch, ink, ground, k);
        };
        if (fits) {
            var x = x0 + 4;
            for (s) |b| {
                const g = glyph(b);
                for (0..3) |row| for (0..g.w) |col| {
                    const bit = @as(u8, 1) << @intCast(g.w - 1 - col);
                    const top = g.rows[row * 2] & bit != 0;
                    const low = row * 2 + 1 < 5 and g.rows[row * 2 + 1] & bit != 0;
                    const ch: u21 = if (top and low) 0x2588 else if (top) 0x2580 else if (low) 0x2584 else ' ';
                    if (ch != ' ') over(c, x + col, y0 + 2 + row, ch, ink, ground, k);
                };
                x += g.w + 1;
            }
        } else for (s, 0..) |b, i| over(c, x0 + 3 + i * 2, y0 + 2, b, ink, ground, k);
    }
};

/// One cell over what is there: the ground comes first, the letters change over halfway.
fn over(c: *TextCanvas, x: usize, y: usize, ch: u21, ink: Rgb, ground: Rgb, k: f32) void {
    if (x >= c.w or y >= c.h) return;
    const cell = &c.cells[y * c.w + x];
    const under = if (cell.ch == 0) theme.bg else cell.bg;
    const bg = theme.mix(under, ground, k);
    if (k >= 0.5) {
        cell.* = .{ .ch = ch, .fg = theme.mix(bg, ink, k * 2 - 1), .bg = bg };
    } else if (cell.ch != 0) cell.* = .{ .ch = cell.ch, .fg = theme.mix(cell.fg, bg, k * 2), .bg = bg };
}

const Glyph = struct { w: u4, rows: [5]u8 };

fn wordW(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| n += glyph(b).w + 1;
    return n -| 1;
}

fn glyph(b: u8) Glyph {
    return switch (b) {
        'A' => .{ .w = 4, .rows = .{ 0b0110, 0b1001, 0b1111, 0b1001, 0b1001 } },
        'C' => .{ .w = 4, .rows = .{ 0b0111, 0b1000, 0b1000, 0b1000, 0b0111 } },
        'D' => .{ .w = 4, .rows = .{ 0b1110, 0b1001, 0b1001, 0b1001, 0b1110 } },
        'E' => .{ .w = 4, .rows = .{ 0b1111, 0b1000, 0b1110, 0b1000, 0b1111 } },
        'F' => .{ .w = 4, .rows = .{ 0b1111, 0b1000, 0b1110, 0b1000, 0b1000 } },
        'G' => .{ .w = 4, .rows = .{ 0b0111, 0b1000, 0b1011, 0b1001, 0b0111 } },
        'I' => .{ .w = 1, .rows = .{ 1, 1, 1, 1, 1 } },
        'J' => .{ .w = 4, .rows = .{ 0b0011, 0b0001, 0b0001, 0b1001, 0b0110 } },
        'K' => .{ .w = 4, .rows = .{ 0b1001, 0b1010, 0b1100, 0b1010, 0b1001 } },
        'L' => .{ .w = 4, .rows = .{ 0b1000, 0b1000, 0b1000, 0b1000, 0b1111 } },
        'M' => .{ .w = 5, .rows = .{ 0b10001, 0b11011, 0b10101, 0b10001, 0b10001 } },
        'N' => .{ .w = 5, .rows = .{ 0b10001, 0b11001, 0b10101, 0b10011, 0b10001 } },
        'O' => .{ .w = 4, .rows = .{ 0b0110, 0b1001, 0b1001, 0b1001, 0b0110 } },
        'P' => .{ .w = 4, .rows = .{ 0b1110, 0b1001, 0b1110, 0b1000, 0b1000 } },
        'R' => .{ .w = 4, .rows = .{ 0b1110, 0b1001, 0b1110, 0b1010, 0b1001 } },
        'S' => .{ .w = 4, .rows = .{ 0b0111, 0b1000, 0b0110, 0b0001, 0b1110 } },
        'T' => .{ .w = 5, .rows = .{ 0b11111, 0b00100, 0b00100, 0b00100, 0b00100 } },
        'U' => .{ .w = 4, .rows = .{ 0b1001, 0b1001, 0b1001, 0b1001, 0b0110 } },
        'V' => .{ .w = 5, .rows = .{ 0b10001, 0b10001, 0b10001, 0b01010, 0b00100 } },
        'W' => .{ .w = 5, .rows = .{ 0b10001, 0b10001, 0b10101, 0b11011, 0b10001 } },
        'X' => .{ .w = 5, .rows = .{ 0b10001, 0b01010, 0b00100, 0b01010, 0b10001 } },
        'Z' => .{ .w = 4, .rows = .{ 0b1111, 0b0001, 0b0110, 0b1000, 0b1111 } },
        else => .{ .w = 2, .rows = .{ 0, 0, 0, 0, 0 } },
    };
}

// ------------------------------------------------------------------ tests

const t = std.testing;

const PLACES = blk: {
    var all: [std.enums.values(hud.Page).len - 1 + hud.RACK_SECS]Place = undefined;
    var n = 0;
    for (std.enums.values(hud.Page)) |p| if (p != .instruments) {
        all[n] = .{ .page = p };
        n += 1;
    };
    for (hud.RACK_SEC_ORDER) |s| {
        all[n] = .{ .page = .instruments, .sec = s };
        n += 1;
    }
    break :blk all;
};

test "every place has a name the big letters can write, and it fits the smallest window" {
    for (PLACES) |p| {
        for (p.name()) |b| if (b != ' ') {
            var ink: u8 = 0;
            for (glyph(b).rows) |r| ink |= r;
            try t.expect(ink != 0); // a letter the font has
        };
        try t.expect(wordW(p.name()) + 8 <= 80);
        try t.expect(CHIP_X + chipW(p) <= 40);
    }
}

test "the kinds of instrument are told apart by their colour alone" {
    const far = struct {
        fn far(a: Rgb, b: Rgb) bool {
            var d: u32 = 0;
            inline for (.{ "r", "g", "b" }) |f| d += @abs(@as(i32, @field(a, f)) - @as(i32, @field(b, f)));
            return d > 120;
        }
    }.far;
    for (PLACES, 0..) |a, i| for (PLACES[i + 1 ..]) |b| {
        if (a.sec == null or b.sec == null) continue;
        // S## and W## are both SID
        const same = std.mem.eql(u8, a.name(), b.name());
        try t.expect(same != far(a.colour(), b.colour()));
    };
}

test "the big name: not at the start, up when the place changes, gone within a second, sooner by a key" {
    const was = motion.settled;
    defer motion.settled = was;
    motion.settled = false;
    const pat = Place{ .page = .pattern };
    const smp = Place{ .page = .instruments, .sec = .smp };
    var s = Sign{};
    s.step(pat, 1, true);
    try t.expectEqual(@as(f32, 0), s.level(1));
    s.step(smp, 10, true);
    try t.expect(s.level(10) > 0 and s.level(10) < 1); // it comes
    try t.expectEqual(@as(f32, 1), s.level(20));
    try t.expect(s.box(80, 24, 20) != null);
    try t.expectEqual(@as(f32, 0), s.level(10 + motion.FPS)); // a second later
    // a key that goes nowhere sends it away, one that goes on keeps it up
    s.step(pat, 200, true);
    s.step(pat, 210, false);
    try t.expectEqual(@as(f32, 1), s.level(210));
    s.step(smp, 211, true);
    try t.expectEqual(@as(f32, 1), s.level(211));
    s.step(smp, 215, true);
    try t.expectEqual(@as(f32, 0), s.level(225));
    // a picture without motion never has it
    motion.settled = true;
    s.step(pat, 300, true);
    try t.expectEqual(@as(?Sign.Box, null), s.box(120, 40, 305));
}
