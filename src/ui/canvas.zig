//! TextCanvas — the tracker's text layer, decoupled from movy.
//!
//! All UI text is drawn into this cell grid, then either blitted onto the
//! movy output surface (interactive) or dumped as plain text (--dump-screen,
//! and later: UI regression tests). Cells with ch == 0 are transparent: the
//! pixel/glow layer shows through them.

const std = @import("std");
const movy = @import("movy");

pub const Rgb = movy.core.types.Rgb;

pub const Cell = struct {
    ch: u21 = 0, // 0 = transparent (pixels show through)
    fg: Rgb = .{},
    bg: Rgb = .{},
};

pub const TextCanvas = struct {
    w: usize,
    h: usize,
    cells: []Cell,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, w: usize, h: usize) !TextCanvas {
        const cells = try allocator.alloc(Cell, w * h);
        @memset(cells, Cell{});
        return .{ .w = w, .h = h, .cells = cells, .allocator = allocator };
    }

    pub fn deinit(self: *TextCanvas) void {
        self.allocator.free(self.cells);
    }

    /// A SHORTER VIEW of the same cells — same buffer, same rows, a
    /// smaller `h`. XVIII THE SCOPE's band docks to the bottom of the
    /// working pane, and m64's layout rule is SCROLL BEFORE SACRIFICE
    /// (s92): rather than teach every face where the band is, the face
    /// is handed a screen that really IS that much shorter, so its
    /// bottom-anchored rows (the sample editor's parameter block, every
    /// page's hint line) move up instead of being covered.
    ///
    /// The view BORROWS the cells: never deinit one.
    pub fn viewH(self: *const TextCanvas, h: usize) TextCanvas {
        return .{
            .w = self.w,
            .h = @min(h, self.h),
            .cells = self.cells,
            .allocator = self.allocator,
        };
    }

    pub fn clear(self: *TextCanvas) void {
        @memset(self.cells, Cell{});
    }

    pub fn put(self: *TextCanvas, x: usize, y: usize, ch: u21, fg: Rgb, bg: Rgb) void {
        if (x >= self.w or y >= self.h) return;
        self.cells[y * self.w + x] = .{ .ch = ch, .fg = fg, .bg = bg };
    }

    /// ASCII ONLY — byte-wise, like movy's putStrXY. That is the right
    /// default (names from .it/.swi files are arbitrary DOS-charset
    /// bytes, not UTF-8), so the rule for OUR strings is: keep them
    /// ASCII. A '—' or '·' in a literal here renders as several
    /// garbage cells; use put()/putRepeat() with a u21 codepoint when
    /// a real glyph is wanted.
    pub fn putStr(self: *TextCanvas, x: usize, y: usize, s: []const u8, fg: Rgb, bg: Rgb) void {
        for (s, 0..) |b, i| self.put(x + i, y, b, fg, bg);
    }

    pub fn putRepeat(self: *TextCanvas, x: usize, y: usize, n: usize, ch: u21, fg: Rgb, bg: Rgb) void {
        var i: usize = 0;
        while (i < n) : (i += 1) self.put(x + i, y, ch, fg, bg);
    }

    /// Paint a full row of spaces (opaque background bar).
    pub fn fillRow(self: *TextCanvas, y: usize, fg: Rgb, bg: Rgb) void {
        self.putRepeat(0, y, self.w, ' ', fg, bg);
    }

    pub fn blitTo(self: *const TextCanvas, surface: anytype) void {
        var y: usize = 0;
        while (y < self.h) : (y += 1) {
            var x: usize = 0;
            while (x < self.w) : (x += 1) {
                const cell = self.cells[y * self.w + x];
                if (cell.ch == 0) continue;
                surface.putUtf8XY(cell.ch, x, y, cell.fg, cell.bg);
            }
        }
    }

    /// Plain-text render (colors dropped) — for --dump-screen and tests.
    pub fn dumpAlloc(self: *const TextCanvas, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .{};
        errdefer out.deinit(allocator);
        var buf: [4]u8 = undefined;
        var y: usize = 0;
        while (y < self.h) : (y += 1) {
            var x: usize = 0;
            while (x < self.w) : (x += 1) {
                const ch = self.cells[y * self.w + x].ch;
                if (ch == 0) {
                    try out.append(allocator, ' ');
                } else {
                    const len = std.unicode.utf8Encode(ch, &buf) catch blk: {
                        buf[0] = '?';
                        break :blk 1;
                    };
                    try out.appendSlice(allocator, buf[0..len]);
                }
            }
            try out.append(allocator, '\n');
        }
        return out.toOwnedSlice(allocator);
    }
};
