//! TermFrontend — the kitty-class terminal presenter, extracted from the
//! old runTerminal (M19 THE WINDOW) so the session loop in main.zig can
//! drive either this or the SDL window through the same four calls.
//!
//! Owns: raw mode + alternate screen + kitty keyboard protocol, the
//! mouse-report suppression, movy's Screen + threaded DiffOutput, the
//! ~2.5 s resize poll (one ioctl — m64's "nothing slowed down
//! unnecessarily"), and the panic-restore hook. The shared TextCanvas
//! and pixel Frame stay in the session loop — this file only puts them
//! on the glass.

const std = @import("std");
const movy = @import("movy");
const canvas_mod = @import("../ui/canvas.zig");
const fe = @import("event.zig");

/// zig `defer`s don't run on @panic — without this a crash strands the
/// user in a raw-mode alt-screen with a hidden cursor and kitty flags
/// pushed. main.zig's panic override calls panicCleanup(); the GUI exe
/// keeps the default handler (nothing to restore).
pub var active = false;

pub fn panicCleanup() void {
    if (active) {
        active = false;
        movy.input.disableKittyKeyboard();
        movy.terminal.endAlternateScreen();
        movy.terminal.endRawMode();
        movy.terminal.cursorOn();
    }
}

pub const TermFrontend = struct {
    screen: movy.Screen,
    dout: *movy.DiffOutput,
    kitty: bool,
    cols: usize,
    rows: usize,
    term_w: usize, // last seen terminal width (centering)
    pending_resize: ?fe.Size = null,

    pub fn init(allocator: std.mem.Allocator) !TermFrontend {
        const term = try movy.terminal.getSize();
        if (term.width < fe.MIN_COLS or term.height < fe.MIN_ROWS) {
            std.debug.print(
                "duetracker needs at least {d}x{d} cells (yours is {d}x{d}).\n",
                .{ fe.MIN_COLS, fe.MIN_ROWS, term.width, term.height },
            );
            return error.TermTooSmall;
        }
        const cols: usize = @min(term.width, fe.MAX_COLS);
        const rows: usize = term.height;

        try movy.terminal.beginRawMode();
        errdefer movy.terminal.endRawMode();
        try movy.terminal.beginAlternateScreen();
        errdefer movy.terminal.endAlternateScreen();
        active = true;
        errdefer active = false;

        // movy's raw mode enables all-motion mouse reporting; we don't want the flood
        _ = std.posix.write(std.posix.STDOUT_FILENO, "\x1b[?1003l\x1b[?1006l\x1b[?1000l") catch 0;

        // kitty keyboard protocol (real press/repeat/release) — inside alt screen
        const kitty = movy.input.detectKittyKeyboard(200);
        if (kitty) movy.input.enableKittyKeyboard();
        errdefer if (kitty) movy.input.disableKittyKeyboard();

        var screen = try movy.Screen.init(allocator, cols, rows);
        errdefer screen.deinit(allocator);
        screen.setScreenMode(movy.Screen.Mode.bgcolor);
        screen.bg_color = .{ .r = 0, .g = 0, .b = 0 };
        screen.setXY(@intCast((term.width - cols) / 2), 0);

        // NOTE: DiffOutput does not retain the screen pointer past init —
        // the old resize path already moved the Screen under a live
        // DiffOutput, so moving both into the returned struct is safe.
        const dout = try movy.DiffOutput.init(allocator, &screen, .threaded);

        return .{
            .screen = screen,
            .dout = dout,
            .kitty = kitty,
            .cols = cols,
            .rows = rows,
            .term_w = term.width,
        };
    }

    pub fn deinit(self: *TermFrontend, allocator: std.mem.Allocator) void {
        self.dout.deinit(); // joins the writer thread first
        self.screen.deinit(allocator);
        if (self.kitty) movy.input.disableKittyKeyboard();
        active = false;
        movy.terminal.endAlternateScreen();
        movy.terminal.endRawMode();
    }

    /// True kitty terminals report key releases; the session's jam
    /// gate-offs and hold fallbacks key off this.
    pub fn hasReleases(self: *const TermFrontend) bool {
        return self.kitty;
    }

    /// Terminal resize is POLLED every ~2.5 s (one ioctl), no SIGWINCH
    /// plumbing. A change (including a width-only change beyond the
    /// column cap — the centering offset moves) queues a resize event.
    pub fn pump(self: *TermFrontend, frame_no: u64) void {
        if (frame_no % 150 != 0) return;
        const tsz = movy.terminal.getSize() catch return; // probe failed: keep the current stack
        const ncols: usize = @min(tsz.width, fe.MAX_COLS);
        const nrows: usize = tsz.height;
        if ((ncols != self.cols or nrows != self.rows or tsz.width != self.term_w) and
            tsz.width >= fe.MIN_COLS and tsz.height >= fe.MIN_ROWS)
        {
            self.term_w = tsz.width;
            self.pending_resize = .{ .cols = ncols, .rows = nrows };
        }
    }

    pub fn next(self: *TermFrontend) !?fe.FeEvent {
        if (self.pending_resize) |sz| {
            self.pending_resize = null;
            return .{ .resize = sz };
        }
        while (try movy.input.get()) |ev| switch (ev) {
            .key => |k| return .{ .key = k },
            .mouse => {},
        };
        return null;
    }

    /// Rebuild Screen + DiffOutput at the new grid. Build-new-first: an
    /// error propagates out with the old stack intact and alive for the
    /// session's defers.
    pub fn applyResize(self: *TermFrontend, allocator: std.mem.Allocator, cols: usize, rows: usize) !void {
        var nscreen = try movy.Screen.init(allocator, cols, rows);
        errdefer nscreen.deinit(allocator);
        nscreen.setScreenMode(movy.Screen.Mode.bgcolor);
        nscreen.bg_color = .{ .r = 0, .g = 0, .b = 0 };
        nscreen.setXY(@intCast((self.term_w - cols) / 2), 0);
        const ndout = try movy.DiffOutput.init(allocator, &nscreen, .threaded);
        self.dout.deinit(); // joins the old writer thread first
        self.screen.deinit(allocator);
        self.screen = nscreen;
        self.dout = ndout;
        self.cols = cols;
        self.rows = rows;
        // stale glyphs can sit outside the new paint area (the centering
        // offset moved) — hard-clear once
        _ = std.posix.write(std.posix.STDOUT_FILENO, "\x1b[2J\x1b[H") catch 0;
    }

    /// Pixel surface into the half-block cells, glyph cells on top,
    /// dirty rows to the writer thread (drops frames instead of
    /// blocking).
    pub fn present(
        self: *TermFrontend,
        allocator: std.mem.Allocator,
        canvas: *canvas_mod.TextCanvas,
        frame: *movy.Frame,
        st: anytype,
    ) !void {
        _ = st;
        try self.screen.renderInit();
        try self.screen.addRenderSurface(allocator, frame.surface);
        self.screen.render();
        canvas.blitTo(self.screen.output_surface);
        try self.dout.output(&self.screen);
    }
};
