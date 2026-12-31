//! GuiFrontend — the SDL3 window presenter (M19 THE WINDOW): DUET's own
//! fake terminal, so windows (and anyone without a kitty-class terminal)
//! gets the SAME tracker. One codebase, two presenters.
//!
//!   TextCanvas cells  ──▶ glyph-atlas quads (stb_truetype bakes the
//!                         embedded JetBrains Mono at the current size)
//!   movy.Frame        ──▶ streaming texture (the UNCHANGED software
//!                         pixel/glow core — identical bloom)
//!   SDL key events    ──▶ movy-SHAPED keys with KITTY semantics, so
//!                         every dispatcher behaves identically:
//!                         base codepoint + shift flag on .Char, ctrl
//!                         folded over shift into arrow/home/end TYPES,
//!                         .CtrlChar carrying the lowercase char, flags
//!                         on F-keys and the Del/PgUp/PgDn family,
//!                         .AltChar for alt+printables (XII gave them a
//!                         type — they used to be dropped as .Other),
//!                         true Press/Repeat/Release everywhere.
//!
//! Frontend-OWNED keys (this window IS the terminal emulator, and a
//! terminal emulator owns its chrome keys — the app never sees these):
//!
//!   Ctrl+Shift+'='/'+'   font bigger    (kitty's own zoom chords)
//!   Ctrl+Shift+'-'       font smaller
//!   Ctrl+Shift+'0'       font default
//!   Cmd+'='/'-'/'0'      the same, macOS muscle memory
//!   Alt+Enter            fullscreen toggle
//!
//! A font step or a window resize recomputes the cell grid and feeds the
//! session the SAME resize event a terminal SIGWINCH would — the layout
//! adapts exactly like the TUI does, MIN 80x24 enforced as a minimum
//! window size, leftover pixels letterboxed around a centered grid.
//!
//! Headless harness (the GUI twin of ptydrive, wired via --gui-*):
//! hidden window + software renderer, scripted keys pushed as REAL SDL
//! events through the real translate, a BMP of the full composite —
//! DUET's first text-COLOR oracle (--dump-screen cannot see colors).

const std = @import("std");
const builtin = @import("builtin");
const movy = @import("movy");
const canvas_mod = @import("../ui/canvas.zig");
const uskeys = @import("../ui/uskeys.zig");
const fe = @import("event.zig");

const c = @cImport({
    @cInclude("SDL3/SDL.h");
    @cInclude("stb_truetype.h");
});

const TTF = @embedFile("../gui/assets/JetBrainsMono-Regular.ttf");

const CELL_H_DEFAULT: i32 = 20; // glyph pixel height; width follows the font
const CELL_H_MIN: i32 = 10;
const CELL_H_MAX: i32 = 44;
const CELL_H_STEP: i32 = 2;
const START_COLS: usize = 120; // the dump-screen twin's grid
const START_ROWS: usize = 40;
const OVERLAY_FRAMES: u64 = 90; // the font-size toast, ~1.5 s
const SCRIPT_START: u64 = 5; // first scripted key lands after warmup

pub const Opts = struct {
    shot_frames: u32 = 0, // 0 = live window; N = save at frame N + quit
    shot_path: ?[:0]const u8 = null,
    // THE FRAME STRIP (XXVIII D): `--gui-shot N:STEP:COUNT` saves COUNT
    // frames, STEP apart from N, as <stem>-f<frame>.bmp; 1 = one shot
    shot_step: u32 = 1,
    shot_count: u32 = 1,
    keys_script: ?[]const u8 = null, // ptydrive vocabulary, space-separated
    log_keys: bool = false, // print every translated key (the parity probe)
    cols: usize = START_COLS, // the window's first grid (--gui-size)
    rows: usize = START_ROWS,
};

// ---------------------------------------------------------------------------
// Font atlas: one texture, one slot per codepoint, baked on demand from the
// embedded TTF. ~100 glyphs in the whole UI; 256 slots is roomy. Rebaked
// wholesale on a font-size step (a few ms, once per keypress).

const Font = struct {
    info: c.stbtt_fontinfo,
    scale: f32 = 0,
    baseline: i32 = 0,
    cell_w: i32 = 0,
    cell_h: i32 = 0,
    atlas: ?*c.SDL_Texture = null,
    map: std.AutoHashMap(u21, usize),
    next_slot: usize = 0,
    staging: []u8 = &.{},
    alloc: std.mem.Allocator,

    const MAX_SLOTS: usize = 256;

    fn init(alloc: std.mem.Allocator, renderer: *c.SDL_Renderer, px: i32) !Font {
        var fi: c.stbtt_fontinfo = undefined;
        const off = c.stbtt_GetFontOffsetForIndex(TTF, 0);
        if (c.stbtt_InitFont(&fi, TTF, off) == 0) return error.FontInitFailed;
        var f = Font{
            .info = fi,
            .map = std.AutoHashMap(u21, usize).init(alloc),
            .alloc = alloc,
        };
        try f.bake(renderer, px);
        return f;
    }

    fn deinit(self: *Font) void {
        if (self.atlas) |a| c.SDL_DestroyTexture(a);
        self.map.deinit();
        if (self.staging.len > 0) self.alloc.free(self.staging);
    }

    /// (Re)build the atlas at a new pixel height. Every glyph slot is
    /// dropped; they re-bake lazily on first use at the new size.
    fn bake(self: *Font, renderer: *c.SDL_Renderer, px: i32) !void {
        const scale = c.stbtt_ScaleForPixelHeight(&self.info, @floatFromInt(px));
        var asc: c_int = 0;
        var desc: c_int = 0;
        var gap: c_int = 0;
        c.stbtt_GetFontVMetrics(&self.info, &asc, &desc, &gap);
        var adv: c_int = 0;
        var lsb: c_int = 0;
        c.stbtt_GetCodepointHMetrics(&self.info, 'M', &adv, &lsb);
        const cw: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(adv)) * scale));
        // The software renderer packs a STATIC texture (RLE) and packs all of it anew whenever the
        // text goes from pure white to a colour or back: half the time of a white scheme's frame.
        const name = c.SDL_GetRendererName(renderer);
        const soft = name != null and std.mem.eql(u8, std.mem.span(name), "software");
        const atlas = c.SDL_CreateTexture(
            renderer,
            c.SDL_PIXELFORMAT_RGBA32,
            if (soft) c.SDL_TEXTUREACCESS_STREAMING else c.SDL_TEXTUREACCESS_STATIC,
            cw * @as(i32, @intCast(MAX_SLOTS)),
            px,
        ) orelse return error.AtlasTexture;
        _ = c.SDL_SetTextureBlendMode(atlas, c.SDL_BLENDMODE_BLEND);
        _ = c.SDL_SetTextureScaleMode(atlas, c.SDL_SCALEMODE_NEAREST);
        const staging = try self.alloc.alloc(u8, @intCast(cw * px * 4));
        // the new plane is up — drop the old one
        if (self.atlas) |a| c.SDL_DestroyTexture(a);
        if (self.staging.len > 0) self.alloc.free(self.staging);
        self.atlas = atlas;
        self.staging = staging;
        self.scale = scale;
        self.baseline = @intFromFloat(@round(@as(f32, @floatFromInt(asc)) * scale));
        self.cell_w = cw;
        self.cell_h = px;
        self.map.clearRetainingCapacity();
        self.next_slot = 0;
    }

    fn slotFor(self: *Font, cp: u21) usize {
        if (self.map.get(cp)) |s| return s;
        if (self.next_slot >= MAX_SLOTS) return 0;
        const slot = self.next_slot;
        self.next_slot += 1;

        // JetBrains Mono covers all 14 non-ASCII glyphs the UI uses; a
        // truly missing codepoint renders as '?' rather than a hole
        var use: u21 = cp;
        if (c.stbtt_FindGlyphIndex(&self.info, @intCast(cp)) == 0) use = '?';
        var gw: c_int = 0;
        var gh: c_int = 0;
        var xo: c_int = 0;
        var yo: c_int = 0;
        const bm = c.stbtt_GetCodepointBitmap(
            &self.info,
            self.scale,
            self.scale,
            @intCast(use),
            &gw,
            &gh,
            &xo,
            &yo,
        );
        defer c.stbtt_FreeBitmap(bm, null);
        @memset(self.staging, 0);
        var gy: c_int = 0;
        while (gy < gh) : (gy += 1) {
            var gx: c_int = 0;
            while (gx < gw) : (gx += 1) {
                const px = xo + gx;
                const py = self.baseline + yo + gy;
                if (px < 0 or py < 0 or px >= self.cell_w or py >= self.cell_h) continue;
                const cov = bm[@intCast(gy * gw + gx)];
                const idx: usize =
                    (@as(usize, @intCast(py)) * @as(usize, @intCast(self.cell_w)) +
                        @as(usize, @intCast(px))) * 4;
                self.staging[idx + 0] = 255;
                self.staging[idx + 1] = 255;
                self.staging[idx + 2] = 255;
                self.staging[idx + 3] = cov;
            }
        }
        const rect = c.SDL_Rect{
            .x = @as(c_int, @intCast(slot)) * self.cell_w,
            .y = 0,
            .w = self.cell_w,
            .h = self.cell_h,
        };
        _ = c.SDL_UpdateTexture(self.atlas.?, &rect, self.staging.ptr, self.cell_w * 4);
        self.map.put(cp, slot) catch {};
        return slot;
    }
};

// ---------------------------------------------------------------------------

/// A key to synthesize for the scripted harness — pushed as a REAL SDL
/// event so it walks the same translate path live fingers do.
const PushSpec = struct {
    scan: c.SDL_Scancode = c.SDL_SCANCODE_UNKNOWN,
    key: u32 = 0, // SDL keycode for printables
    mod: c.SDL_Keymod = 0,
    repeat: bool = false,
    close: bool = false, // no key: the window's close button
};

pub const GuiFrontend = struct {
    /// It keeps a few keys for itself (`ownKey`), and the help says which.
    pub const OWN_WINDOW = true;

    opts: Opts,
    window: *c.SDL_Window,
    renderer: *c.SDL_Renderer,
    font: Font,
    pixel_tex: *c.SDL_Texture,
    pix_staging: []u8,
    cols: usize,
    rows: usize,
    off_x: i32 = 0, // letterbox: the grid is centered like the TUI centers
    off_y: i32 = 0,
    fullscreen: bool = false,
    seq_buf: [8]u8 = undefined, // .Char/.CtrlChar sequences point in here
    // internal event queue (font-step resizes, the harness's end)
    q: [4]fe.FeEvent = undefined,
    q_len: usize = 0,
    // scripted harness state
    script_rest: []const u8 = &.{}, // unconsumed token tail
    lit_rest: []const u8 = &.{}, // chars left of a literal token
    pending_up: ?PushSpec = null,
    shot_done: bool = false,
    shots_taken: u32 = 0,
    frame_no: u64 = 0, // mirrored from pump; the overlay + script clock
    // the font-size toast
    overlay_buf: [64]u8 = undefined,
    overlay_len: usize = 0,
    overlay_until: u64 = 0,
    // window title follows the loaded song
    title_buf: [256]u8 = undefined,
    title_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator, opts: Opts) !GuiFrontend {
        const headless = opts.shot_frames > 0;
        // SDL turns SIGINT and SIGTERM into the close button's own event, and
        // that one asks since XXXIV.2d2: `kill` has to end DUET, as it does in
        // a terminal
        _ = c.SDL_SetHint(c.SDL_HINT_NO_SIGNAL_HANDLERS, "1");
        if (!c.SDL_Init(c.SDL_INIT_VIDEO)) {
            std.debug.print("gui: SDL_Init failed: {s}\n", .{c.SDL_GetError()});
            return error.SdlInit;
        }
        errdefer c.SDL_Quit();

        // probe cell metrics at the default size (needs no renderer)
        var fi: c.stbtt_fontinfo = undefined;
        _ = c.stbtt_InitFont(&fi, TTF, c.stbtt_GetFontOffsetForIndex(TTF, 0));
        const probe_scale = c.stbtt_ScaleForPixelHeight(&fi, @floatFromInt(CELL_H_DEFAULT));
        var adv: c_int = 0;
        var lsb: c_int = 0;
        c.stbtt_GetCodepointHMetrics(&fi, 'M', &adv, &lsb);
        const cw: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(adv)) * probe_scale));

        var win_flags: c.SDL_WindowFlags = c.SDL_WINDOW_RESIZABLE;
        if (headless) win_flags |= c.SDL_WINDOW_HIDDEN;
        const window = c.SDL_CreateWindow(
            "DUET",
            cw * @as(c_int, @intCast(opts.cols)),
            CELL_H_DEFAULT * @as(c_int, @intCast(opts.rows)),
            win_flags,
        ) orelse {
            std.debug.print("gui: SDL_CreateWindow failed: {s}\n", .{c.SDL_GetError()});
            return error.SdlWindow;
        };
        errdefer c.SDL_DestroyWindow(window);
        if (builtin.os.tag == .linux) setIcon(window);
        _ = c.SDL_SetWindowMinimumSize(
            window,
            cw * @as(c_int, @intCast(fe.MIN_COLS)),
            CELL_H_DEFAULT * @as(c_int, @intCast(fe.MIN_ROWS)),
        );

        // the software renderer is the deterministic headless path (the
        // offscreen driver demands EGL for window creation on macOS);
        // NO vsync anywhere — the session's deadline pacing IS the clock
        // (st.frame_no drives blink/logo/holds; a 120 Hz vsync would
        // double them)
        const renderer = c.SDL_CreateRenderer(window, if (headless) "software" else null) orelse {
            std.debug.print("gui: SDL_CreateRenderer failed: {s}\n", .{c.SDL_GetError()});
            return error.SdlRenderer;
        };
        errdefer c.SDL_DestroyRenderer(renderer);

        var font = try Font.init(allocator, renderer, CELL_H_DEFAULT);
        errdefer font.deinit();

        const pixel_tex = try makePixelTex(renderer, opts.cols, opts.rows);
        errdefer c.SDL_DestroyTexture(pixel_tex);
        const pix_staging = try allocator.alloc(u8, opts.cols * opts.rows * 2 * 4);
        errdefer allocator.free(pix_staging);

        var self = GuiFrontend{
            .opts = opts,
            .window = window,
            .renderer = renderer,
            .font = font,
            .pixel_tex = pixel_tex,
            .pix_staging = pix_staging,
            .cols = opts.cols,
            .rows = opts.rows,
            .script_rest = opts.keys_script orelse &.{},
        };
        _ = self.recomputeGrid(); // letterbox offsets for the start size
        return self;
    }

    /// The window's icon on Linux, the large picture of duet.ico (the only PNG in
    /// it). A Mac takes it from DUET.app, and on Windows SDL takes it from
    /// duet-gui.exe. A desktop that wants none from a program shows its own.
    fn setIcon(window: *c.SDL_Window) void {
        const ico = @embedFile("duet_icon_ico");
        const png = ico[std.mem.indexOf(u8, ico, "\x89PNG") orelse return ..];
        const picture = c.SDL_LoadPNG_IO(c.SDL_IOFromConstMem(png.ptr, png.len), true) orelse return;
        defer c.SDL_DestroySurface(picture);
        _ = c.SDL_SetWindowIcon(window, picture);
    }

    pub fn deinit(self: *GuiFrontend, allocator: std.mem.Allocator) void {
        allocator.free(self.pix_staging);
        c.SDL_DestroyTexture(self.pixel_tex);
        self.font.deinit();
        c.SDL_DestroyRenderer(self.renderer);
        c.SDL_DestroyWindow(self.window);
        c.SDL_Quit();
    }

    /// SDL delivers true key releases on every OS — the GUI is always
    /// kitty-grade, the legacy jam-hold fallback stays dead.
    pub fn hasReleases(self: *const GuiFrontend) bool {
        _ = self;
        return true;
    }

    fn makePixelTex(renderer: *c.SDL_Renderer, cols: usize, rows: usize) !*c.SDL_Texture {
        const t = c.SDL_CreateTexture(
            renderer,
            c.SDL_PIXELFORMAT_RGBA32,
            c.SDL_TEXTUREACCESS_STREAMING,
            @intCast(cols),
            @intCast(rows * 2), // Frame runs 2 pixels per text row
        ) orelse return error.PixelTexture;
        _ = c.SDL_SetTextureScaleMode(t, c.SDL_SCALEMODE_NEAREST);
        return t;
    }

    // -- events -------------------------------------------------------------

    fn queue(self: *GuiFrontend, ev: fe.FeEvent) void {
        if (self.q_len < self.q.len) {
            self.q[self.q_len] = ev;
            self.q_len += 1;
        }
    }

    fn unqueue(self: *GuiFrontend) fe.FeEvent {
        const ev = self.q[0];
        std.mem.copyForwards(fe.FeEvent, self.q[0 .. self.q_len - 1], self.q[1..self.q_len]);
        self.q_len -= 1;
        return ev;
    }

    /// Scripted-harness injection: one key per two frames (press, then
    /// its release next frame — jam gate-offs stay honest), pushed as
    /// real SDL events so they walk the true translate path.
    pub fn pump(self: *GuiFrontend, frame_no: u64) void {
        self.frame_no = frame_no;
        if (frame_no < SCRIPT_START) return;
        if (self.pending_up) |pu| {
            pushKey(pu, false);
            self.pending_up = null;
            return;
        }
        if (self.nextPush()) |ps| {
            pushKey(ps, true);
            if (!ps.repeat) self.pending_up = ps;
        }
    }

    pub fn next(self: *GuiFrontend) !?fe.FeEvent {
        if (self.q_len > 0) return self.unqueue();
        var ev: c.SDL_Event = undefined;
        while (c.SDL_PollEvent(&ev)) {
            switch (ev.type) {
                c.SDL_EVENT_QUIT => return .quit,
                c.SDL_EVENT_WINDOW_RESIZED, c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED => {
                    if (self.recomputeGrid()) |sz| return .{ .resize = sz };
                },
                c.SDL_EVENT_KEY_DOWN, c.SDL_EVENT_KEY_UP => {
                    switch (self.ownKey(ev.key)) {
                        .consumed => {},
                        .resized => |sz| return .{ .resize = sz },
                        .not_owned => if (self.translate(ev.key)) |k| {
                            const at: uskeys.At = if (k.type == .Char) placeOf(ev.key) else .{};
                            if (self.opts.log_keys) {
                                std.debug.print(
                                    "gui: key frame={d} type={s} event={s} seq=\"{s}\" shift={} alt={} ctrl={}",
                                    .{ self.frame_no, @tagName(k.type), @tagName(k.event), k.sequence, k.shift, k.alt, k.ctrl },
                                );
                                if (at.place >= ' ') std.debug.print(" place=\"{c}\"", .{at.place});
                                std.debug.print("\n", .{});
                            }
                            return .{ .key = .{ .key = k, .at = at } };
                        },
                    }
                },
                else => {},
            }
        }
        return null;
    }

    /// The frontend rebuilds only its own end at a new grid: the pixel
    /// texture + staging. (The glyph atlas depends on font size, not
    /// grid size.)
    pub fn applyResize(self: *GuiFrontend, allocator: std.mem.Allocator, cols: usize, rows: usize) !void {
        const ntex = try makePixelTex(self.renderer, cols, rows);
        const nstaging = try allocator.alloc(u8, cols * rows * 2 * 4);
        c.SDL_DestroyTexture(self.pixel_tex);
        allocator.free(self.pix_staging);
        self.pixel_tex = ntex;
        self.pix_staging = nstaging;
        self.cols = cols;
        self.rows = rows;
        _ = self.recomputeGrid(); // letterbox offsets for the final grid
    }

    // -- frontend-owned keys ------------------------------------------------

    const Owned = union(enum) { not_owned, consumed, resized: fe.Size };

    fn ownKey(self: *GuiFrontend, kev: anytype) Owned {
        const ctrl = (kev.mod & c.SDL_KMOD_CTRL) != 0;
        const alt = (kev.mod & c.SDL_KMOD_ALT) != 0;
        const shift = (kev.mod & c.SDL_KMOD_SHIFT) != 0;
        const gui = (kev.mod & c.SDL_KMOD_GUI) != 0;
        // Cmd+key is chrome on macOS only — on windows the OS owns Win+key
        const zoom_mods = (ctrl and shift) or (builtin.os.tag == .macos and gui);

        if (kev.scancode == c.SDL_SCANCODE_RETURN and alt) {
            // Alt+Enter: fullscreen. Down toggles; the matching up is
            // swallowed so the app never sees half a chord.
            if (kev.down and !kev.repeat) {
                self.fullscreen = !self.fullscreen;
                _ = c.SDL_SetWindowFullscreen(self.window, self.fullscreen);
                // the resize event arrives via SDL_EVENT_WINDOW_RESIZED
            }
            return .consumed;
        }
        if (zoom_mods) {
            const kc = kev.key;
            const step: i32 = switch (kc) {
                '=', '+' => CELL_H_STEP,
                '-' => -CELL_H_STEP,
                '0' => 0,
                else => return .not_owned,
            };
            if (!kev.down) return .consumed; // swallow the chord's release
            const want: i32 = if (kc == '0')
                CELL_H_DEFAULT
            else
                std.math.clamp(self.font.cell_h + step, CELL_H_MIN, CELL_H_MAX);
            if (want == self.font.cell_h) return .consumed;
            self.setFontPx(want) catch return .consumed;
            if (self.recomputeGrid()) |sz| return .{ .resized = sz };
            return .consumed;
        }
        return .not_owned;
    }

    fn setFontPx(self: *GuiFrontend, px: i32) !void {
        try self.font.bake(self.renderer, px);
        _ = c.SDL_SetWindowMinimumSize(
            self.window,
            self.font.cell_w * @as(c_int, @intCast(fe.MIN_COLS)),
            self.font.cell_h * @as(c_int, @intCast(fe.MIN_ROWS)),
        );
        // the toast explains itself: size + the grid it buys
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetWindowSize(self.window, &w, &h);
        const ncols = gridCols(w, self.font.cell_w);
        const nrows = gridRows(h, self.font.cell_h);
        const s = std.fmt.bufPrint(
            &self.overlay_buf,
            " FONT {d}px \xc2\xb7 {d}x{d} ",
            .{ px, ncols, nrows },
        ) catch return;
        self.overlay_len = s.len;
        self.overlay_until = self.frame_no + OVERLAY_FRAMES;
    }

    fn gridCols(win_w: c_int, cell_w: i32) usize {
        const raw: usize = @intCast(@max(0, @divTrunc(win_w, cell_w)));
        return @min(@max(raw, fe.MIN_COLS), fe.MAX_COLS);
    }

    fn gridRows(win_h: c_int, cell_h: i32) usize {
        const raw: usize = @intCast(@max(0, @divTrunc(win_h, cell_h)));
        return @max(raw, fe.MIN_ROWS);
    }

    /// Window pixels -> cell grid + letterbox offsets. Returns the new
    /// size when the GRID changed (the session then rebuilds + calls
    /// applyResize); offsets are refreshed either way.
    fn recomputeGrid(self: *GuiFrontend) ?fe.Size {
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetWindowSize(self.window, &w, &h);
        const ncols = gridCols(w, self.font.cell_w);
        const nrows = gridRows(h, self.font.cell_h);
        self.off_x = @intCast(@max(0, @divTrunc(w - self.font.cell_w * @as(c_int, @intCast(ncols)), 2)));
        self.off_y = @intCast(@max(0, @divTrunc(h - self.font.cell_h * @as(c_int, @intCast(nrows)), 2)));
        if (ncols != self.cols or nrows != self.rows)
            return .{ .cols = ncols, .rows = nrows };
        return null;
    }

    // -- key translation (kitty parity — see movy/src/input/input.zig) ------

    fn translate(self: *GuiFrontend, kev: anytype) ?movy.input.Key {
        const T = movy.input.KeyType;
        const ctrl = (kev.mod & c.SDL_KMOD_CTRL) != 0;
        const alt = (kev.mod & c.SDL_KMOD_ALT) != 0;
        const shift = (kev.mod & c.SDL_KMOD_SHIFT) != 0;
        const event: movy.input.KeyEvent =
            if (!kev.down) .Release else if (kev.repeat) .Repeat else .Press;

        // arrows/home/end fold ctrl OVER shift into the TYPE; the '~'
        // family and F-keys keep mods as flags — exactly movy's kitty
        // decode. ALT is a FLAG on the arrows too (IX.2): it has no
        // KeyType of its own, so `flagged` is what carries it here.
        switch (kev.scancode) {
            c.SDL_SCANCODE_UP => return flagged(if (ctrl) T.CtrlUp else if (shift) T.ShiftUp else T.Up, event, shift, alt, ctrl),
            c.SDL_SCANCODE_DOWN => return flagged(if (ctrl) T.CtrlDown else if (shift) T.ShiftDown else T.Down, event, shift, alt, ctrl),
            c.SDL_SCANCODE_LEFT => return flagged(if (ctrl) T.CtrlLeft else if (shift) T.ShiftLeft else T.Left, event, shift, alt, ctrl),
            c.SDL_SCANCODE_RIGHT => return flagged(if (ctrl) T.CtrlRight else if (shift) T.ShiftRight else T.Right, event, shift, alt, ctrl),
            c.SDL_SCANCODE_HOME => return flagged(if (ctrl) T.CtrlHome else if (shift) T.ShiftHome else T.Home, event, shift, alt, ctrl),
            c.SDL_SCANCODE_END => return flagged(if (ctrl) T.CtrlEnd else if (shift) T.ShiftEnd else T.End, event, shift, alt, ctrl),
            c.SDL_SCANCODE_PAGEUP => return flagged(T.PageUp, event, shift, alt, ctrl),
            c.SDL_SCANCODE_PAGEDOWN => return flagged(T.PageDown, event, shift, alt, ctrl),
            c.SDL_SCANCODE_DELETE => return flagged(T.Delete, event, shift, alt, ctrl),
            c.SDL_SCANCODE_INSERT => return flagged(T.Insert, event, shift, alt, ctrl),
            // flagged since s75, for Backspace's reason one line down:
            // the SWM matrix reads SHIFT off ENTER (the whole row onto
            // the grid), and kitty spells that `CSI 13;2u`. `bare` threw
            // the modifier away here, so the window ran PLAIN enter and
            // the feature was invisible in `duet-gui`.
            c.SDL_SCANCODE_RETURN, c.SDL_SCANCODE_KP_ENTER => return flagged(T.Enter, event, shift, alt, ctrl),
            c.SDL_SCANCODE_ESCAPE => return bare(T.Escape, event),
            c.SDL_SCANCODE_TAB => return bare(if (shift) T.ShiftTab else T.Tab, event),
            // flagged since XII: the row verbs read SHIFT off Backspace,
            // and the kitty side carries it now
            c.SDL_SCANCODE_BACKSPACE => return flagged(T.Backspace, event, shift, alt, ctrl),
            c.SDL_SCANCODE_F1...c.SDL_SCANCODE_F12 => return flagged(
                @enumFromInt(@intFromEnum(T.F1) + (kev.scancode - c.SDL_SCANCODE_F1)),
                event,
                shift,
                alt,
                ctrl,
            ),
            else => {},
        }

        // printables ride the LAYOUT keycode. SDL3 keycodes are the
        // UNSHIFTED base symbol — kitty's base-codepoint rule for free;
        // the app's bridges fold shift where they mean to (GOTCHAS §movy)
        var kc: u32 = kev.key;
        kc = switch (kev.scancode) {
            // numpad folds to the plain symbols
            c.SDL_SCANCODE_KP_1...c.SDL_SCANCODE_KP_9 => '1' + (kev.scancode - c.SDL_SCANCODE_KP_1),
            c.SDL_SCANCODE_KP_0 => '0',
            c.SDL_SCANCODE_KP_PLUS => '+',
            c.SDL_SCANCODE_KP_MINUS => '-',
            c.SDL_SCANCODE_KP_MULTIPLY => '*',
            c.SDL_SCANCODE_KP_DIVIDE => '/',
            c.SDL_SCANCODE_KP_PERIOD => '.',
            else => kc,
        };
        // a key without a character: a functional one, or a dead one, which has
        // its place all the same
        if (kc < 0x20 or kc > std.math.maxInt(u21)) {
            if (ctrl or alt or uskeys.usAt(kev.scancode) < ' ') return null;
            return .{ .type = .Char, .sequence = &.{}, .event = event, .shift = shift };
        }
        if (kc >= 'A' and kc <= 'Z') kc += 32; // belt+braces: base is lowercase
        if (ctrl and kc == 'c')
            return .{ .type = .CtrlC, .sequence = &.{}, .event = event };
        if (ctrl and !alt and kc < 0x7f) {
            // Ctrl+printable: its own type, sequence = the lowercase char
            self.seq_buf[0] = std.ascii.toLower(@intCast(kc));
            return .{ .type = .CtrlChar, .sequence = self.seq_buf[0..1], .event = event };
        }
        if (alt and !ctrl and kc < 0x7f) {
            // ... and Alt+printable the same, since XII: the block
            // verbs are IT's alt letters, and the window has to spell
            // them exactly as kitty does (CSI 98;3u = Alt+B). SHIFT
            // rides along because the character is lowercased here too.
            self.seq_buf[0] = std.ascii.toLower(@intCast(kc));
            return .{
                .type = .AltChar,
                .sequence = self.seq_buf[0..1],
                .event = event,
                .shift = shift,
            };
        }
        if (ctrl or alt) return null; // ctrl+alt: kitty maps it .Other, so do we
        const n = std.unicode.utf8Encode(@intCast(kc), &self.seq_buf) catch return null;
        return .{
            .type = .Char,
            .sequence = self.seq_buf[0..n],
            .event = event,
            .shift = shift,
        };
    }

    /// Where the key is, and what SHIFT writes on it.
    fn placeOf(kev: anytype) uskeys.At {
        var at = uskeys.At{ .place = uskeys.usAt(kev.scancode) };
        if ((kev.mod & c.SDL_KMOD_SHIFT) != 0) {
            const typed = c.SDL_GetKeyFromScancode(kev.scancode, c.SDL_KMOD_SHIFT, false);
            if (typed > ' ' and typed < 0x7f) at.typed = @intCast(typed);
        }
        return at;
    }

    fn bare(t: movy.input.KeyType, event: movy.input.KeyEvent) movy.input.Key {
        return .{ .type = t, .sequence = &.{}, .event = event };
    }

    fn flagged(
        t: movy.input.KeyType,
        event: movy.input.KeyEvent,
        shift: bool,
        alt: bool,
        ctrl: bool,
    ) movy.input.Key {
        return .{ .type = t, .sequence = &.{}, .event = event, .shift = shift, .alt = alt, .ctrl = ctrl };
    }

    // -- present ------------------------------------------------------------

    /// Pixel layer under transparent cells, opaque cell backgrounds,
    /// glyphs tinted per cell — the same compositing rules DiffOutput
    /// applies, on the GPU (or the software renderer, headless).
    pub fn present(
        self: *GuiFrontend,
        allocator: std.mem.Allocator,
        canvas: *canvas_mod.TextCanvas,
        frame: *movy.Frame,
        st: anytype,
    ) !void {
        _ = allocator;
        self.syncTitle(st);

        // frame.surface -> streaming texture (sizes track applyResize)
        for (frame.surface.color_map, 0..) |p, i| {
            self.pix_staging[i * 4 + 0] = p.r;
            self.pix_staging[i * 4 + 1] = p.g;
            self.pix_staging[i * 4 + 2] = p.b;
            self.pix_staging[i * 4 + 3] = 255;
        }
        _ = c.SDL_UpdateTexture(
            self.pixel_tex,
            null,
            self.pix_staging.ptr,
            @as(c_int, @intCast(frame.w)) * 4,
        );

        const r = self.renderer;
        _ = c.SDL_SetRenderDrawColor(r, 0, 0, 0, 255); // letterbox = the TUI's black
        _ = c.SDL_RenderClear(r);

        const cw: f32 = @floatFromInt(self.font.cell_w);
        const ch: f32 = @floatFromInt(self.font.cell_h);
        const ox: f32 = @floatFromInt(self.off_x);
        const oy: f32 = @floatFromInt(self.off_y);

        // pixel/glow layer: each Frame pixel is one half-cell, stretched
        // to the live cell metrics (chunky on purpose — the terminal look)
        const grid_dst = c.SDL_FRect{
            .x = ox,
            .y = oy,
            .w = cw * @as(f32, @floatFromInt(self.cols)),
            .h = ch * @as(f32, @floatFromInt(self.rows)),
        };
        _ = c.SDL_RenderTexture(r, self.pixel_tex, null, &grid_dst);

        // pass 1: opaque cell backgrounds (ch == 0 stays transparent:
        // pixels show through — same law as the terminal composite)
        for (0..canvas.h) |y| {
            for (0..canvas.w) |x| {
                const cell = canvas.cells[y * canvas.w + x];
                if (cell.ch == 0) continue;
                _ = c.SDL_SetRenderDrawColor(r, cell.bg.r, cell.bg.g, cell.bg.b, 255);
                const dst = c.SDL_FRect{
                    .x = ox + @as(f32, @floatFromInt(x)) * cw,
                    .y = oy + @as(f32, @floatFromInt(y)) * ch,
                    .w = cw,
                    .h = ch,
                };
                _ = c.SDL_RenderFillRect(r, &dst);
            }
        }
        // pass 2: glyphs, tinted per cell
        for (0..canvas.h) |y| {
            for (0..canvas.w) |x| {
                const cell = canvas.cells[y * canvas.w + x];
                if (cell.ch == 0 or cell.ch == ' ') continue;
                self.drawGlyph(cell.ch, cell.fg.r, cell.fg.g, cell.fg.b, ox + @as(f32, @floatFromInt(x)) * cw, oy + @as(f32, @floatFromInt(y)) * ch);
            }
        }

        // the frontend's own toast (font size) — chrome, not app UI.
        // NOTE the CODEPOINT walk: drawGlyph wants u21s, and byte-wise
        // drawing of UTF-8 is exactly the mojibake GOTCHAS §movy warns
        // about (it bit here too — the toast's '·' rendered as 'Â·')
        if (st.frame_no < self.overlay_until and self.overlay_len > 0) {
            const msg = self.overlay_buf[0..self.overlay_len];
            const n_cp = std.unicode.utf8CountCodepoints(msg) catch msg.len;
            const tx0 = ox + cw * @as(f32, @floatFromInt(self.cols -| (n_cp + 2)));
            _ = c.SDL_SetRenderDrawColor(r, 0x20, 0x20, 0x20, 255);
            const box = c.SDL_FRect{
                .x = tx0,
                .y = oy + ch,
                .w = cw * @as(f32, @floatFromInt(n_cp)),
                .h = ch,
            };
            _ = c.SDL_RenderFillRect(r, &box);
            var it = std.unicode.Utf8Iterator{ .bytes = msg, .i = 0 };
            var i: usize = 0;
            while (it.nextCodepoint()) |cp| : (i += 1) {
                self.drawGlyph(cp, 0xFF, 0xFF, 0xFF, tx0 + cw * @as(f32, @floatFromInt(i)), oy + ch);
            }
        }

        // the harness shot reads the backbuffer BEFORE present
        if (self.opts.shot_frames > 0 and !self.shot_done and
            st.frame_no >= self.opts.shot_frames + @as(u64, self.shots_taken) * self.opts.shot_step)
        {
            self.saveShot(st.frame_no);
            self.shots_taken += 1;
            if (self.shots_taken >= self.opts.shot_count) {
                self.shot_done = true;
                self.queue(.end);
            }
        }

        _ = c.SDL_RenderPresent(r);
    }

    fn drawGlyph(self: *GuiFrontend, cp: u21, fr: u8, fg: u8, fb: u8, x: f32, y: f32) void {
        const cw: f32 = @floatFromInt(self.font.cell_w);
        const ch: f32 = @floatFromInt(self.font.cell_h);
        const slot = self.font.slotFor(cp);
        _ = c.SDL_SetTextureColorMod(self.font.atlas.?, fr, fg, fb);
        const src = c.SDL_FRect{ .x = @as(f32, @floatFromInt(slot)) * cw, .y = 0, .w = cw, .h = ch };
        const dst = c.SDL_FRect{ .x = x, .y = y, .w = cw, .h = ch };
        _ = c.SDL_RenderTexture(self.renderer, self.font.atlas.?, &src, &dst);
    }

    fn syncTitle(self: *GuiFrontend, st: anytype) void {
        const path: []const u8 = st.module_path orelse "";
        const name = std.fs.path.basename(path);
        const want = if (name.len == 0) "DUET" else name;
        if (self.title_len == want.len + 7 and
            std.mem.eql(u8, self.title_buf[7..self.title_len], want)) return;
        const s = std.fmt.bufPrintZ(&self.title_buf, "DUET \xe2\x80\x94 {s}", .{want}) catch return;
        self.title_len = s.len;
        _ = c.SDL_SetWindowTitle(self.window, s.ptr);
    }

    fn saveShot(self: *GuiFrontend, frame_no: u64) void {
        const base = self.opts.shot_path orelse return;
        // a strip names each frame: out.bmp -> out-f0063.bmp
        var pbuf: [1024]u8 = undefined;
        const path: [:0]const u8 = if (self.opts.shot_count <= 1) base else blk: {
            const stem = if (std.mem.endsWith(u8, base, ".bmp")) base[0 .. base.len - 4] else base;
            break :blk std.fmt.bufPrintZ(&pbuf, "{s}-f{d:0>4}.bmp", .{ stem, frame_no }) catch return;
        };
        const surf = c.SDL_RenderReadPixels(self.renderer, null) orelse {
            std.debug.print("gui: SDL_RenderReadPixels failed: {s}\n", .{c.SDL_GetError()});
            return;
        };
        defer c.SDL_DestroySurface(surf);
        if (!c.SDL_SaveBMP(surf, path.ptr)) {
            std.debug.print("gui: SDL_SaveBMP failed: {s}\n", .{c.SDL_GetError()});
            return;
        }
        std.debug.print("gui: shot {d}x{d} -> {s}\n", .{ surf.*.w, surf.*.h, path });
    }

    // -- the scripted harness (ptydrive's vocabulary) -----------------------

    fn pushKey(ps: PushSpec, down: bool) void {
        var ev = std.mem.zeroes(c.SDL_Event);
        if (ps.close) {
            ev.type = c.SDL_EVENT_QUIT;
            if (down) _ = c.SDL_PushEvent(&ev);
            return;
        }
        ev.type = if (down) c.SDL_EVENT_KEY_DOWN else c.SDL_EVENT_KEY_UP;
        ev.key.scancode = ps.scan;
        ev.key.key = ps.key;
        ev.key.mod = ps.mod;
        ev.key.down = down;
        ev.key.repeat = down and ps.repeat;
        _ = c.SDL_PushEvent(&ev);
    }

    /// The next scripted key. Tokens are ptydrive's names; an unknown
    /// token types its characters one per frame.
    fn nextPush(self: *GuiFrontend) ?PushSpec {
        if (self.lit_rest.len > 0) {
            const ch8 = self.lit_rest[0];
            self.lit_rest = self.lit_rest[1..];
            return charPush(ch8);
        }
        // pull the next whitespace-separated token
        var rest = self.script_rest;
        while (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
        if (rest.len == 0) {
            self.script_rest = rest;
            return null;
        }
        const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
        const tok = rest[0..end];
        self.script_rest = rest[end..];

        const named = .{
            .{ "up", PushSpec{ .scan = c.SDL_SCANCODE_UP } },
            .{ "down", PushSpec{ .scan = c.SDL_SCANCODE_DOWN } },
            .{ "left", PushSpec{ .scan = c.SDL_SCANCODE_LEFT } },
            .{ "right", PushSpec{ .scan = c.SDL_SCANCODE_RIGHT } },
            .{ "cup", PushSpec{ .scan = c.SDL_SCANCODE_UP, .mod = c.SDL_KMOD_LCTRL } },
            .{ "cdown", PushSpec{ .scan = c.SDL_SCANCODE_DOWN, .mod = c.SDL_KMOD_LCTRL } },
            .{ "cleft", PushSpec{ .scan = c.SDL_SCANCODE_LEFT, .mod = c.SDL_KMOD_LCTRL } },
            .{ "cright", PushSpec{ .scan = c.SDL_SCANCODE_RIGHT, .mod = c.SDL_KMOD_LCTRL } },
            .{ "sup", PushSpec{ .scan = c.SDL_SCANCODE_UP, .mod = c.SDL_KMOD_LSHIFT } },
            .{ "sdown", PushSpec{ .scan = c.SDL_SCANCODE_DOWN, .mod = c.SDL_KMOD_LSHIFT } },
            .{ "sleft", PushSpec{ .scan = c.SDL_SCANCODE_LEFT, .mod = c.SDL_KMOD_LSHIFT } },
            .{ "sright", PushSpec{ .scan = c.SDL_SCANCODE_RIGHT, .mod = c.SDL_KMOD_LSHIFT } },
            // the ALT arrows (IX.2) — ptydrive's own token names, so one
            // key script reads the same for both harnesses
            .{ "aup", PushSpec{ .scan = c.SDL_SCANCODE_UP, .mod = c.SDL_KMOD_LALT } },
            .{ "adown", PushSpec{ .scan = c.SDL_SCANCODE_DOWN, .mod = c.SDL_KMOD_LALT } },
            .{ "aleft", PushSpec{ .scan = c.SDL_SCANCODE_LEFT, .mod = c.SDL_KMOD_LALT } },
            .{ "aright", PushSpec{ .scan = c.SDL_SCANCODE_RIGHT, .mod = c.SDL_KMOD_LALT } },
            .{ "enter", PushSpec{ .scan = c.SDL_SCANCODE_RETURN } },
            .{ "senter", PushSpec{ .scan = c.SDL_SCANCODE_RETURN, .mod = c.SDL_KMOD_LSHIFT } },
            .{ "esc", PushSpec{ .scan = c.SDL_SCANCODE_ESCAPE } },
            .{ "tab", PushSpec{ .scan = c.SDL_SCANCODE_TAB } },
            .{ "stab", PushSpec{ .scan = c.SDL_SCANCODE_TAB, .mod = c.SDL_KMOD_LSHIFT } },
            .{ "space", PushSpec{ .key = ' ' } },
            .{ "bksp", PushSpec{ .scan = c.SDL_SCANCODE_BACKSPACE } },
            .{ "sbksp", PushSpec{ .scan = c.SDL_SCANCODE_BACKSPACE, .mod = c.SDL_KMOD_LSHIFT } },
            .{ "del", PushSpec{ .scan = c.SDL_SCANCODE_DELETE } },
            .{ "ins", PushSpec{ .scan = c.SDL_SCANCODE_INSERT } },
            .{ "adel", PushSpec{ .scan = c.SDL_SCANCODE_DELETE, .mod = c.SDL_KMOD_LALT } },
            .{ "ains", PushSpec{ .scan = c.SDL_SCANCODE_INSERT, .mod = c.SDL_KMOD_LALT } },
            .{ "pgup", PushSpec{ .scan = c.SDL_SCANCODE_PAGEUP } },
            .{ "pgdn", PushSpec{ .scan = c.SDL_SCANCODE_PAGEDOWN } },
            .{ "apgup", PushSpec{ .scan = c.SDL_SCANCODE_PAGEUP, .mod = c.SDL_KMOD_LALT } },
            .{ "apgdn", PushSpec{ .scan = c.SDL_SCANCODE_PAGEDOWN, .mod = c.SDL_KMOD_LALT } },
            .{ "home", PushSpec{ .scan = c.SDL_SCANCODE_HOME } },
            .{ "end", PushSpec{ .scan = c.SDL_SCANCODE_END } },
            .{ "c-", PushSpec{ .key = '-', .mod = c.SDL_KMOD_LCTRL } },
            .{ "c=", PushSpec{ .key = '=', .mod = c.SDL_KMOD_LCTRL } },
            // the '+' of a US layout
            .{ "s=", PushSpec{ .key = '=', .mod = c.SDL_KMOD_LSHIFT } },
            // the frontend's own zoom chords, scriptable for the harness
            .{ "zin", PushSpec{ .key = '=', .mod = c.SDL_KMOD_LCTRL | c.SDL_KMOD_LSHIFT } },
            .{ "zout", PushSpec{ .key = '-', .mod = c.SDL_KMOD_LCTRL | c.SDL_KMOD_LSHIFT } },
            .{ "zdef", PushSpec{ .key = '0', .mod = c.SDL_KMOD_LCTRL | c.SDL_KMOD_LSHIFT } },
            // ... and the window's close button, which asks (XXXIV.2d2)
            .{ "close", PushSpec{ .close = true } },
        };
        inline for (named) |entry| {
            if (std.mem.eql(u8, tok, entry[0])) return entry[1];
        }
        // A HELD KEY, for ANY key (s114): `rep<key>`, the same
        // generalization ptydrive got in the same sitting, so one key
        // script still reads the same in both harnesses. It was two
        // hardcoded entries — `rep-` and `rep=` — which is why `rep+`
        // fell through to the literal branch at the bottom and TYPED
        // r, e, p, '+' instead: three piano notes that grew the song,
        // and a phantom "auto-repeat grows the song" defect that sat on
        // the backlog for two sessions. The base must be PUNCTUATION or
        // a token NAME, never a letter, so a literal beginning "rep"
        // still types itself.
        if (tok.len > 3 and std.mem.startsWith(u8, tok, "rep")) {
            const base = tok[3..];
            if (base.len == 1 and !std.ascii.isAlphanumeric(base[0]))
                return .{ .key = base[0], .repeat = true };
            inline for (named) |entry| {
                if (std.mem.eql(u8, base, entry[0])) {
                    var spec = entry[1];
                    spec.repeat = true;
                    return spec;
                }
            }
        }
        // `aty=z`: the key where a US keyboard has its Y, and it writes z (any
        // character), so that a script can sit at a German keyboard. `saty=z`: with SHIFT
        const at = if (std.mem.startsWith(u8, tok, "sat")) tok[1..] else tok;
        if (at.len >= 5 and std.mem.startsWith(u8, at, "at") and at[3] == '=') {
            if (uskeys.scancodeOf(at[2])) |scan| if (std.unicode.utf8Decode(at[4..])) |cp| return .{
                .scan = scan,
                .key = cp,
                .mod = if (at.ptr != tok.ptr) c.SDL_KMOD_LSHIFT else 0,
            } else |_| {};
        }
        if (std.mem.eql(u8, tok, "kp/")) return .{ .scan = c.SDL_SCANCODE_KP_DIVIDE, .key = c.SDLK_KP_DIVIDE };
        if (std.mem.eql(u8, tok, "kp*")) return .{ .scan = c.SDL_SCANCODE_KP_MULTIPLY, .key = c.SDLK_KP_MULTIPLY };
        if (tok.len == 2 and tok[0] == '^') // ^x = ctrl chord
            return .{ .key = std.ascii.toLower(tok[1]), .mod = c.SDL_KMOD_LCTRL };
        // the XII alt letters, spelled the way the KEYMAP spells them —
        // a key script then reads like the binding it is exercising
        if (tok.len == 5 and std.mem.startsWith(u8, tok, "alt+"))
            return .{ .key = std.ascii.toLower(tok[4]), .mod = c.SDL_KMOD_LALT };
        if (tok.len == 11 and std.mem.startsWith(u8, tok, "alt+shift+"))
            return .{
                .key = std.ascii.toLower(tok[10]),
                .mod = c.SDL_KMOD_LALT | c.SDL_KMOD_LSHIFT,
            };
        // f1..f12, and the s63 modifier rows: cf4 / af9 / sf10 read the
        // same in a --gui-keys script as in a ptydrive one
        if (tok.len >= 2 and (tok[0] == 'f' or
            (tok.len >= 3 and tok[1] == 'f' and
                (tok[0] == 'c' or tok[0] == 'a' or tok[0] == 's'))))
        {
            const digits = if (tok[0] == 'f') tok[1..] else tok[2..];
            const mod: c.SDL_Keymod = switch (tok[0]) {
                'c' => c.SDL_KMOD_LCTRL,
                'a' => c.SDL_KMOD_LALT,
                's' => c.SDL_KMOD_LSHIFT,
                else => 0,
            };
            if (std.fmt.parseInt(u8, digits, 10)) |n| {
                if (n >= 1 and n <= 12) return .{
                    .scan = @intCast(c.SDL_SCANCODE_F1 + @as(c_int, n) - 1),
                    .mod = mod,
                };
            } else |_| {}
        }
        // literal: type it out, one char per frame. A FEATURE (this is
        // how a filename reaches the file dialog) and also the trap —
        // a mistyped key name is silently indistinguishable from intent
        // — so say it out loud, the way ptydrive does.
        if (tok.len > 1) {
            std.debug.print(
                "gui: '{s}' is not a key name - typing {d} characters\n",
                .{ tok, tok.len },
            );
            self.lit_rest = tok[1..];
            return charPush(tok[0]);
        }
        return charPush(tok[0]);
    }

    fn charPush(ch8: u8) PushSpec {
        if (ch8 >= 'A' and ch8 <= 'Z')
            return .{ .key = std.ascii.toLower(ch8), .mod = c.SDL_KMOD_LSHIFT };
        return .{ .key = ch8 };
    }
};
