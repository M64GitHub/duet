//! Widgets — the shared building blocks of the popup UI. Everything is
//! immediate-mode over TextCanvas, in the house style set by the help
//! overlay: rounded borders, title chip on the top edge, theme colors.
//! Views stay dumb; state lives with the caller.

const std = @import("std");
const theme = @import("theme.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;

/// Rounded popup frame (neovim-float style): cleared interior, ╭─╮
/// border, title chip at the top-left edge. The caller owns everything
/// inside (and any bottom-edge labels).
pub fn frame(
    c: *TextCanvas,
    x0: usize,
    y0: usize,
    w: usize,
    h: usize,
    title: []const u8,
) void {
    if (w < 4 or h < 2) return;
    const bord = theme.accent_hot;
    var dy: usize = 0;
    while (dy < h) : (dy += 1)
        c.putRepeat(x0, y0 + dy, w, ' ', theme.text, theme.bg);
    c.putRepeat(x0 + 1, y0, w - 2, '─', bord, theme.bg);
    c.putRepeat(x0 + 1, y0 + h - 1, w - 2, '─', bord, theme.bg);
    dy = 1;
    while (dy < h - 1) : (dy += 1) {
        c.put(x0, y0 + dy, '│', bord, theme.bg);
        c.put(x0 + w - 1, y0 + dy, '│', bord, theme.bg);
    }
    c.put(x0, y0, '╭', bord, theme.bg);
    c.put(x0 + w - 1, y0, '╮', bord, theme.bg);
    c.put(x0, y0 + h - 1, '╰', bord, theme.bg);
    c.put(x0 + w - 1, y0 + h - 1, '╯', bord, theme.bg);
    if (title.len > 0 and title.len + 6 <= w)
        c.putStr(x0 + 3, y0, title, theme.text_bright, theme.header_bg);
}

/// Right-edge scrollbar for a list: dim track, accent thumb sized and
/// placed proportionally. Draws nothing when everything is visible.
pub fn scrollbar(
    c: *TextCanvas,
    x: usize,
    y0: usize,
    h: usize,
    total: usize,
    visible: usize,
    offset: usize,
) void {
    if (total <= visible or h == 0) return;
    const th = @max((visible * h) / total, 1); // thumb height
    const range = h - th;
    const denom = total - visible;
    const ty = y0 + if (denom == 0) 0 else @min((offset * range + denom / 2) / denom, range);
    var y: usize = y0;
    while (y < y0 + h) : (y += 1)
        c.put(x, y, '│', theme.dots, theme.bg);
    y = ty;
    while (y < ty + th) : (y += 1)
        c.put(x, y, '█', theme.accent, theme.bg);
}
