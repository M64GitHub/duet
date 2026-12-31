//! The help popup: a frame over the current page, `?` opens and closes it.
//! Eight tabs, GLOBAL and one for each page; it opens on the page's own.
//!
//! THE LINES ARE ONE TABLE (`TABS`, XXXIV.5c): a tab is sections, a section is
//! lines, a line is its key, its text, and the songs it is for (`On`). One walk
//! draws every tab, and it skips what this song does not have, so nobody reads
//! about a module in an `.it`. A key of the keymap is an action here, never
//! typed: another layout documents itself, and an action it leaves without a
//! key has no line. SLOT COMMANDS and BLOCK COMMANDS are `^P`'s own rows.
//!
//! The style is m64's: *"read less like "prose", more like a technical quick
//! reference, easy to digest."*

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c): the rig's sizes
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const kb = @import("keymap.zig");
const opspick = @import("opspick.zig");
const widgets = @import("widgets.zig");
const clipfile = @import("../clipfile.zig");
const configm = @import("../config.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;
const sidrig = duet.sid.rig;
const count = std.fmt.comptimePrint;

/// How wide the popup wants to be: a WANT, `boxOf` still takes `c.w -| 4`, so
/// an 80-column terminal gets 76.
pub const BODY_W: usize = 78;

pub const N_PAGES: u8 = 8;

/// The help page a view jumps to when '?' opens (GLOBAL is one ◀ away).
///
/// XII gave the pattern page a SECOND destination: with a block marked,
/// '?' lands on BLOCK instead. The mark's vocabulary is a page's worth
/// of keys on its own, and the jump is what makes it findable without
/// already knowing it is there — the same trick that put you on
/// PATTERN in the first place.
pub fn pageIndexFor(p: hud.Page) u8 {
    return switch (p) {
        .project => 1,
        .song, .song_swm => 2,
        .pattern => 3,
        .instruments => 5,
        .mixer, .mixer_fx => 6,
        .visualizer => 7,
    };
}

/// ... and the same question with the block state folded in.
pub fn pageIndexForState(st: *const hud.State) u8 {
    if (st.page() == .pattern and st.sel.on) return 4;
    return pageIndexFor(st.page());
}

/// A CLIPPED, MEASURING WINDOW onto the popup's body — and the reason a
/// help page can no longer run off the bottom edge.
///
/// The old rule was "a page has an 18-row budget and nothing enforces
/// it" (GOTCHAS): a column that overran drew straight through the
/// border onto the screen behind. Pages now write through this, with
/// exactly the arithmetic they always had — rows numbered from 0 — and
/// it does two things they never have to know about: it SKIPS anything
/// outside the visible band, and it records how far the page actually
/// reached, so `draw` can size the scrollbar and clamp the scroll.
///
/// One page function therefore serves both passes: a probe (`bot ==
/// top`, so nothing is drawn) measures, then the real one draws.
const Pane = struct {
    c: *TextCanvas,
    top: usize = 0, // first drawable canvas row (inclusive)
    bot: usize = 0, // one past the last (exclusive)
    dy: isize = 0, // logical row -> canvas row (this is the scroll)
    reach: usize = 0, // how many logical rows the page used
    /// Where the RIGHT column starts, so the left one cannot write into
    /// it (0 = this page is one column and owns the whole width).
    split: usize = 0,
    /// One past the last writable column — the scrollbar's own seat.
    /// 0 = unmeasured, and then nothing is bounded.
    edge: usize = 0,
    /// Did anything have to be cut? A page that overruns is a BUG, not
    /// a presentation: the test below asserts this stays false at the
    /// smallest terminal, so the clipping is a net, never a layout.
    overrun: bool = false,

    /// The canvas row for a logical one, or null when it is off-window.
    fn at(self: *Pane, y: usize) ?usize {
        if (y + 1 > self.reach) self.reach = y + 1;
        const cy = @as(isize, @intCast(y)) + self.dy;
        if (cy < @as(isize, @intCast(self.top)) or cy >= @as(isize, @intCast(self.bot)))
            return null;
        return @intCast(cy);
    }

    /// How many columns are left for something starting at `x` — the
    /// column boundary in the two-column pages, the scrollbar's seat
    /// in every page.
    fn room(self: *const Pane, x: usize) usize {
        if (self.edge == 0) return std.math.maxInt(usize);
        const stop = if (self.split != 0 and x < self.split) self.split - 1 else self.edge;
        return stop -| x;
    }

    fn str(self: *Pane, x: usize, y: usize, s: []const u8, fg: theme.Rgb, bg: theme.Rgb) void {
        var n = @min(s.len, self.room(x));
        if (n < s.len) {
            self.overrun = true;
            // putStr is byte-wise: never cut a codepoint in half
            while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
        }
        if (self.at(y)) |cy| self.c.putStr(x, cy, s[0..n], fg, bg);
    }

    fn put(self: *Pane, x: usize, y: usize, ch: u21, fg: theme.Rgb, bg: theme.Rgb) void {
        if (self.room(x) == 0) {
            self.overrun = true;
            return;
        }
        if (self.at(y)) |cy| self.c.put(x, cy, ch, fg, bg);
    }

    fn fill(self: *Pane, x: usize, y: usize, n: usize, ch: u21, fg: theme.Rgb, bg: theme.Rgb) void {
        const w = @min(n, self.room(x));
        if (w < n) self.overrun = true;
        if (self.at(y)) |cy| self.c.putRepeat(x, cy, w, ch, fg, bg);
    }
};

/// WHOM A LINE IS FOR. `word` is what the text dump prints behind it: the
/// badge at the top right of the window, or the instrument list.
const On = enum {
    all,
    it, // there is an IT song
    sw, // there is a module
    swm, // a module and no IT song
    swm_bare, // ... without a project
    swm_zon, // ... in one
    swm_ref, // a module that a project names
    it_only,
    duet,
    co,
    zon_it, // a project with an IT song
    no_swm, // no module: the SIDs are switches
    chips, // an IT song, and some SID is on (its own, or the module's)
    pan, // some SID is on
    sid, // a SID with columns in the IT pattern
    pair, // a module can come in beside the IT song
    no_pair, // ... or could, with the SIDs off
    sections, // more than one group of columns
    sid_half, // a module, or a chip's columns
    no_kitty,
    window, // DUET runs in a window of its own
    window_mac,
    window_pc,
    one_list,
    lists,
    iti,
    smp,
    swi,
    dust,
    dusk,
    patch,

    fn word(self: On) []const u8 {
        return switch (self) {
            .all, .no_kitty => "",
            .it => "[IT] [DUET] [CO]",
            .sw => "[SWM] [CO]",
            .swm => "[SWM]",
            .swm_bare => "[SWM] without a .zon",
            .swm_zon => "[SWM] in a .zon",
            .swm_ref => "[CO], [SWM] in a .zon",
            .it_only => "[IT]",
            .duet => "[DUET]",
            .co => "[CO]",
            .zon_it => "[DUET] [CO]",
            .no_swm => "[IT] [DUET]",
            .chips => "[CO], [DUET] with a SID",
            .pan => "[SWM] [CO], [DUET] with a SID",
            .sid, .no_pair => "[DUET] with a SID",
            .pair => "[IT], [DUET] without a SID",
            .sections => "[DUET] [CO]",
            .sid_half => "[SWM] [CO], [DUET] with a SID",
            .window => "duet-gui",
            .window_mac => "macOS",
            .window_pc => "Linux, Windows",
            .one_list => "one list",
            .lists => "more lists",
            .iti => "I##",
            .smp => "P##",
            .swi => "S## W##",
            .dust => "D##",
            .dusk => "K##",
            .patch => "D## K##",
        };
    }
};

/// THE SONG AS THE HELP SEES IT, off the State once a draw. No shape at all
/// (null) is every one of them: docs/keys.md.
const Shape = struct {
    mode: hud.FileMode,
    zon: bool,
    chips: bool,
    sid: bool,
    pool: bool,
    dust: bool,
    dusk: bool,
    kitty: bool,
    window: @FieldType(hud.State, "window"),
    sec: hud.RackSec,
    n_lists: usize,
    hop: u8,

    fn of(st: *const hud.State) Shape {
        var n: usize = 0;
        for (hud.RACK_SEC_ORDER) |s| n += @intFromBool(st.secShowable(s));
        return .{
            .mode = st.fileMode(),
            .zon = st.project != null,
            .chips = st.rig.activeCount() > 0,
            .sid = st.rig.sdChanCount() > 0 and st.swm == null,
            .pool = st.poolUsed() > 0,
            .dust = st.rig.dustCount() > 0,
            .dusk = st.rig.duskCount() > 0,
            .kitty = st.kitty,
            .window = st.window,
            .sec = st.rackSec(),
            .n_lists = n,
            .hop = st.pat_hop,
        };
    }

    fn has(self: Shape, on: On) bool {
        const it = self.mode != .swm;
        const sw = self.mode == .swm or self.mode == .co;
        return switch (on) {
            .all => true,
            .it => it,
            .sw => sw,
            .swm => !it,
            .swm_bare => !it and !self.zon,
            .swm_zon => !it and self.zon,
            .swm_ref => self.mode == .co or (!it and self.zon),
            .it_only => self.mode == .it,
            .duet => self.mode == .zon,
            .co => self.mode == .co,
            .zon_it => self.mode == .zon or self.mode == .co,
            .no_swm => !sw,
            .chips => it and self.chips,
            .pan => self.chips,
            .sid => self.sid,
            .pair => !sw and !self.chips and !self.pool,
            .no_pair => !sw and self.chips,
            .sections => self.mode == .co or (it and (self.sid or self.dust or self.dusk)),
            .sid_half => sw or self.sid,
            .no_kitty => !self.kitty,
            .window => self.window != .none,
            .window_mac => self.window == .mac,
            .window_pc => self.window == .pc,
            .one_list => self.n_lists < 2,
            .lists => self.n_lists > 1,
            .iti => self.sec == .iti,
            .smp => self.sec == .smp,
            .swi => self.sec == .pool or self.sec == .bank,
            .dust => self.sec == .dust,
            .dusk => self.sec == .dusk,
            .patch => self.sec == .dust or self.sec == .dusk,
        };
    }
};

fn holds(sh: ?Shape, on: On) bool {
    return if (sh) |s| s.has(on) else true;
}

/// A LINE'S KEY, as the layout in use has it.
const Key = union(enum) {
    /// The page's own, no layout can move it (a test holds that no key of the
    /// built-in layout stands here).
    fixed: []const u8,
    /// Every key of an action ...
    act: kb.Action,
    /// ... and one the layout cannot move, beside them: that one stays.
    act_and: struct { kb.Action, []const u8 },
    /// The first keys of two actions on one line, which is about both ...
    two: [2]kb.Action,
    /// ... or about each: the one that has a key.
    either: [2]kb.Action,
    /// The eight mutes by number.
    mutes,

    /// null = the layout has no key for it, so there is no line.
    fn text(self: Key, km: *const kb.Keymap, first: bool, buf: *[64]u8) ?[]const u8 {
        var n: usize = 0;
        switch (self) {
            .fixed => |s| return s,
            .act => |a| add(buf, &n, if (first) km.label(a) else km.labelAll(a)),
            .act_and => |k| {
                add(buf, &n, if (first) km.label(k[0]) else km.labelAll(k[0]));
                add(buf, &n, k[1]);
            },
            .two => |k| for (k) |a| {
                if (km.label(a).len == 0) return null;
                add(buf, &n, km.label(a));
            },
            .either => |k| for (k) |a| add(buf, &n, km.label(a)),
            .mutes => {
                const one = km.label(.chan_mute_1);
                if (one.len == 0) return null;
                add(buf, &n, one);
                glue(buf, &n, if (inRow(km)) "-8" else " ..");
            },
        }
        return if (n == 0) null else buf[0..n];
    }

    /// `ALT+F1-8` is only true while the eight ARE a row.
    fn inRow(km: *const kb.Keymap) bool {
        const one = km.label(.chan_mute_1);
        for (0..8) |i| {
            const l = km.label(@enumFromInt(@intFromEnum(kb.Action.chan_mute_1) + i));
            if (l.len == 0 or l.len != one.len or l[l.len - 1] != '1' + i or
                !std.mem.eql(u8, l[0 .. l.len - 1], one[0 .. one.len - 1])) return false;
        }
        return true;
    }

    fn add(buf: *[64]u8, n: *usize, label: []const u8) void {
        if (label.len == 0) return;
        if (n.* > 0) glue(buf, n, " ");
        glue(buf, n, label);
    }

    /// `SHIFT+` is `SH+` in the help: the longest key is nine characters then,
    /// and the texts line up.
    fn glue(buf: *[64]u8, n: *usize, label: []const u8) void {
        const need = std.mem.replacementSize(u8, label, "SHIFT+", "SH+");
        if (n.* + need > buf.len) return;
        _ = std.mem.replace(u8, label, "SHIFT+", "SH+", buf[n.*..]);
        n.* += need;
    }
};

/// The names of the groups a song's grid or mixer has, left to right. Too many
/// for the column: the first ones go, `.., DUST, DUSK, output`.
fn groupNames(sh: Shape, mixer: bool, buf: *[96]u8) []const u8 {
    const sw = sh.mode == .swm or sh.mode == .co;
    const parts = if (mixer) [_][]const u8{
        if (sh.mode != .swm) "channels" else "",
        if (sh.chips) "SIDs" else "",
        if (sh.dust) "DUST" else "",
        if (sh.dusk) "DUSK" else "",
        "output",
    } else [_][]const u8{
        if (sh.mode != .swm) "IT" else "",
        if (sh.dusk) "DUSK" else "",
        if (sh.dust) "DUST" else "",
        if (sh.sid) "SID" else "",
        if (sw) "SWM" else "",
    };
    var from: usize = 0;
    while (true) : (from += 1) {
        var n: usize = 0;
        if (from > 0) {
            @memcpy(buf[0..2], "..");
            n = 2;
        }
        for (parts[from..]) |p| {
            if (p.len == 0) continue;
            const s = std.fmt.bufPrint(buf[n..], "{s}{s}", .{ if (n > 0) ", " else "", p }) catch unreachable;
            n += s.len;
        }
        if (n <= 24) return buf[0..n];
    }
}

const Line = struct {
    key: Key = .{ .fixed = "" },
    /// `{action}` in it is that action's first key; without one there is no
    /// line, but a `({action})` at the end just goes. `{hop}` is the song's
    /// P-HOP, which a lone module has too and shows nowhere.
    text: []const u8 = "",
    on: On = .all,
    /// The groups of columns or strips THIS song has instead of the text.
    groups: enum { none, grid, mixer } = .none,
    /// The page list: these names instead of a text, and the line stands
    /// whether the layout has a key for them or not.
    pages: []const hud.Page = &.{},
};

const Section = struct {
    title: []const u8,
    lines: []const Line,
    on: On = .all,
    right: bool = false,
    /// `^P`'s rows go under the lines.
    rows: enum { none, block, slot } = .none,
};

const Tab = struct {
    name: []const u8,
    /// Where the texts start behind the keys.
    key_w: usize = 10,
    one_column: bool = false,
    sections: []const Section,
};

fn fix(keys: []const u8, text: []const u8) Line {
    return .{ .key = .{ .fixed = keys }, .text = text };
}
fn groups(comptime where: anytype, text: []const u8) Line {
    return .{ .text = text, .groups = where };
}
fn act(a: kb.Action, text: []const u8) Line {
    return .{ .key = .{ .act = a }, .text = text };
}
fn two(a: kb.Action, b: kb.Action, text: []const u8) Line {
    return .{ .key = .{ .two = .{ a, b } }, .text = text };
}
fn go(k: Key, pages: []const hud.Page) Line {
    return .{ .key = k, .pages = pages };
}
/// ... for these songs only
fn at(on: On, line: Line) Line {
    var l = line;
    l.on = on;
    return l;
}
const ALL_COMMANDS = act(.pattern_ops, "ALL commands, popup");

// ------------------------------------------------------------- THE LINES

pub const TABS = [N_PAGES]Tab{
    .{ .name = "GLOBAL", .sections = &GLOBAL },
    .{ .name = "PROJ", .sections = &PROJ, .key_w = 13, .one_column = true },
    .{ .name = "SONG", .sections = &SONG },
    .{ .name = "PATTERN", .sections = &PATTERN },
    .{ .name = "BLOCK", .sections = &BLOCK },
    .{ .name = "INS", .sections = &INS },
    .{ .name = "MIXER", .sections = &MIXER },
    .{ .name = "VIZ", .sections = &VIZ, .key_w = 13, .one_column = true },
};

const GLOBAL = [_]Section{
    .{ .title = "PLAY", .lines = &.{
        act(.play_start, "play from start"),
        act(.play_resume, "continue; SONG: from row"),
        at(.it, act(.play_pattern, "loop pattern on screen")),
        at(.swm, act(.play_pattern, "loop phrases on screen")),
        act(.play_row, "loop from the cursor row"),
        act(.stop, "stop, silence all notes"),
        act(.rewind, "stop, back to start"),
        at(.chips, act(.sid_timing, "SID TIMING EXACT / TIGHT")),
    } },
    .{ .title = "FILES", .lines = &.{
        act(.open_file, "open a song"),
        at(.it_only, act(.open_instrument, "load sample (.wav)")),
        at(.it, act(.open_sample, "SAMPLES, load a .wav")),
        at(.zon_it, act(.open_instrument, "load .swi or .wav")),
        at(.swm, act(.open_instrument, "load instrument (.swi)")),
        at(.it_only, act(.project_save, "save the .it")),
        at(.duet, act(.project_save, "save .zon + .it")),
        at(.co, act(.project_save, "save .zon + .it + module")),
        at(.swm_bare, act(.project_save, "save the module")),
        at(.swm_zon, act(.project_save, "save .zon + module")),
        act(.project_new, "new empty song"),
        act(.export_audio, "export audio (.wav)"),
    } },
    .{ .title = "PROGRAM", .lines = &.{
        act(.help, "help for this page"),
        ALL_COMMANDS,
        act(.reload_keys, "reload keys.zon"),
        .{ .key = .{ .act_and = .{ .quit, "ESC ^C" } }, .text = "quit, asks first" },
        fix("^C ^C", "quit now, saves nothing"),
    } },
    .{ .title = "KITTY OFF (in the header)", .right = true, .on = .no_kitty, .lines = &.{
        fix("ALT+..", "does not work here"),
        act(.pattern_ops, "has the same commands"),
        fix("ALL keys", "kitty Ghostty WezTerm foot"),
    } },
    .{ .title = "PAGES", .right = true, .lines = &.{
        go(.{ .act = .page_project }, &.{.project}),
        at(.no_swm, go(.{ .act = .page_song }, &.{.song})),
        at(.swm, go(.{ .act = .page_song }, &.{.song_swm})),
        at(.co, go(.{ .act = .page_song }, &.{ .song, .song_swm })),
        go(.{ .either = .{ .page_pattern, .page_rack } }, &.{ .pattern, .instruments }),
        at(.it, act(.page_samples, "SAMPLES, the P## list")),
        go(.{ .act = .page_mixer }, &.{ .mixer, .mixer_fx }),
        go(.{ .act = .page_viz }, &.{.visualizer}),
        two(.screen_up, .screen_down, "page up / down this list"),
        act(.screen_next, "PATTERN, or other half"),
        act(.screen_prev, "INSTRUMENTS, or other half"),
    } },
    .{ .title = "UNDO (thing under cursor)", .right = true, .lines = &.{
        act(.undo, "undo"),
        act(.redo, "redo"),
        act(.undo_list, "history; ENTER goes there"),
    } },
    .{ .title = "VALUES (every page)", .right = true, .lines = &.{
        fix("SH+LT/RT", "value -1 / +1"),
        fix("SH+UP/DN", "big step: 10, $10, octave"),
    } },
    .{ .title = "RESCUE COPY", .right = true, .lines = &.{
        fix("crash", "next start offers the song"),
    } },
    .{ .title = "WINDOW", .right = true, .on = .window, .lines = &.{
        at(.window_mac, fix("CMD + -", "text larger / smaller")),
        at(.window_mac, fix("CMD 0", "text back to its size")),
        at(.window_pc, fix("^SH + -", "text larger / smaller")),
        at(.window_pc, fix("^SH 0", "text back to its size")),
        at(.window, fix("ALT+ENTER", "full screen on / off")),
    } },
};

const PROJ = [_]Section{
    .{ .title = "FIELDS", .lines = &.{
        fix("UP/DN", "next field; the line under the fields explains it"),
        fix("ENTER", "edit, press a button; ESC: old text back"),
        fix("SH+LT/RT", "value -1 / +1, next choice"),
        fix("SH+UP/DN", "value +10 / -10"),
        fix("0-9", "type a number"),
        fix("ALT+UP/DN", "to SONG, SETUP, FILES"),
        act(.pattern_ops, "RECENT files, popup"),
    } },
    .{ .title = "SAVE", .lines = &.{
        at(.it_only, fix("SAVE", "the .it; it cannot hold what SAVE AS DUET keeps")),
        at(.duet, fix("SAVE", "project: .zon + .it")),
        at(.co, fix("SAVE", "project: .zon + .it + module")),
        at(.swm_bare, fix("SAVE", "the module; it cannot hold MIXER, MIXER FX, PAN, QUALITY")),
        at(.swm_zon, fix("SAVE", "project: .zon + module")),
        fix("SAVE AS", "the same under a new name"),
        at(.it_only, fix("SAVE AS DUET", ".zon + .it: keeps MIXER, MIXER FX, IT CHANNELS, AUTHOR,")),
        at(.it_only, fix("", "CH-HOP, P-HOP, QUALITY")),
        at(.swm_bare, fix("SAVE AS DUET", ".zon + module: keeps MIXER, MIXER FX, PAN, QUALITY")),
        at(.swm_ref, fix("SAVE SWM AS", "the module alone, new name")),
    } },
    .{ .title = "OTHER BUTTONS", .lines = &.{
        fix("OPEN", "another song in place of this one; asks if unsaved"),
        fix("RECENT", count("last {d} songs; DEL takes one off the list", .{configm.N_RECENT})),
        fix("NEW", "empty duet: IT channels + SID columns"),
        fix("NEW IT", "empty .it"),
        fix("NEW SWM", "empty module: .swm .sws .swt .swq = 1 2 3 4 SIDs"),
        at(.pair, fix("+ CO-PLAY", "add a SID-Wizard module, both play together")),
        at(.no_pair, fix("+ CO-PLAY", "add a SID-Wizard module; switch all SIDs off first")),
        at(.swm, fix("+ CO-PLAY", "add an .it, both play together")),
        at(.co, fix("DROP", "remove the added half; asks, no undo")),
        fix("EXPORT WAV", "audio file ({export_audio})"),
        at(.sid, fix("EXPORT .SWM", "SID columns as .swm .sws .swt .swq = 1 2 3 4 SIDs")),
        at(.sid_half, fix("EXPORT .SID", "C64 music file of the module or the SID columns")),
    } },
    .{ .title = "SONG", .on = .it, .lines = &.{
        fix("SOUNDS", "INS column plays I## (INSTRUMENTS) or P## (SAMPLES)"),
        fix("CH-HOP", "channels per ^LT/RT in PATTERN"),
        fix("P-HOP", "patterns per {pattern_hop_next} / {pattern_hop_prev} in PATTERN"),
    } },
    .{ .title = "SETUP", .lines = &.{
        at(.no_swm, fix(count("SID 1-{d}", .{sidrig.MAX_SIDS}), "off > 8580 > 6581; on = 3 columns in PATTERN")),
        at(.sw, fix("MODEL", "8580 / 6581, the chip that plays the module")),
        at(.pan, fix("PAN", "SH+LT/RT 5, SH+UP/DN next stop")),
        at(.it_only, fix("DUST, DUSK", "need a project: SAVE AS DUET first")),
        at(.duet, fix(count("DUST 1-{d}", .{sidrig.MAX_DUST}), "off > 8580 > 6581; on = 1 column, D## list")),
        at(.duet, fix(count("DUSK 1-{d}", .{sidrig.MAX_DUSK}), "off / on; on = 1 column, K## list")),
        at(.chips, fix("SID TIMING", "TIGHT: samples and SID hit together; EXACT: SID-Wizard's")),
        fix("QUALITY", "FAST > INTERP > RESAMPLE: cleaner SID, more CPU"),
        fix("CPU %", "header, top right; 100% = dropouts"),
        fix("COLOURS", count("{d} schemes, kept for this machine", .{theme.SCHEMES.len})),
        fix("KEYS", "the key layout: Impulse Tracker's or SID-Wizard's"),
        fix("POPUP", "a page's name in big letters when you get there"),
        fix("PULSE", "OFF > LINE > CHAR: the grid lights up as it plays"),
    } },
};

const SONG = [_]Section{
    .{ .title = "ORDER LIST", .on = .it, .lines = &.{
        ALL_COMMANDS,
        fix("ALT+UP/DN", "8 entries up / down"),
        fix("0-F", "pattern number"),
        fix("SH+ARROWS", "number -/+ 1, +/- 10"),
        fix("+", "+++ skip this entry"),
        fix("-", "--- end of song"),
        fix("n INS", "repeat entry"),
        fix("^D", "duplicate as new pattern"),
        fix("N", "insert unused pattern"),
        fix("", "(it can hold notes)"),
        fix("DEL BKSP", "delete entry"),
        fix("ENTER", "open pattern"),
        act(.play_resume, "play from entry"),
        fix("RT", "to CHANNELS"),
        fix("UP", "row 00: scroll strip"),
    } },
    .{ .title = "PATTERN STRIP", .on = .it, .lines = &.{
        fix("strip", "brighter = more notes"),
        fix("dim PAT", "repeated pattern"),
    } },
    .{ .title = "CHANNELS", .on = .it, .right = true, .lines = &.{
        ALL_COMMANDS,
        fix("ALT+UP/DN", "8 channels up / down"),
        fix("0-9", "VOL, PAN: 0-64"),
        fix("SH+ARROWS", "value -/+ 1, +/- 10"),
        fix("L M R", "pan left, centre, right"),
        fix("S", "pan surround"),
        act(.chan_mute, "mute, any field"),
        fix("ENTER", "mute, on MUTE"),
        act(.it_chans_more, "one IT channel more"),
        act(.it_chans_less, "one IT channel less"),
        at(.chips, fix(count("SID 1-{d}", .{sidrig.MAX_SIDS}), "PAN only; chip: PROJECT")),
    } },
    .{ .title = "SWM SONG", .on = .sw, .lines = &.{
        ALL_COMMANDS,
        fix("ALT+UP/DN", "8 rows up / down"),
        fix("0-F", "phrase, jump row"),
        fix("0-9", "other numbers"),
        fix("SH+ARROWS", "number -/+ 1, +/- 10"),
        fix("n INS", "repeat entry"),
        fix("ALT+INS", "repeat whole row"),
        fix("^D", "duplicate row as new"),
        fix("ALT+D", "duplicate phrase as new"),
        fix("N", "insert unused phrase"),
        fix("DEL BKSP", "delete entry"),
        fix("ENTER", "open phrase, follow jump"),
        fix("SH+ENTER", "open whole row"),
        act(.play_resume, "play from row"),
    } },
    .{ .title = "ENTRY KINDS", .on = .sw, .lines = &.{
        fix("t", "transpose; again: -/+"),
        fix("v", "main volume 0-15"),
        fix("s", "track tempo 0-63"),
        fix("+", "separator"),
        fix("j", "jump to row"),
        fix("u", "jump to subtune"),
        fix("-", "END"),
    } },
    .{ .title = "END OF A TRACK", .on = .sw, .right = true, .lines = &.{
        fix("last row", "always END or a jump"),
        fix("j u -", "work on this row only"),
        fix("the rest", "goes in above it"),
    } },
    .{ .title = "SUBTUNE LINE", .on = .sw, .right = true, .lines = &.{
        fix("UP", "from row 00"),
        fix("SH+LT/RT", "previous / next subtune"),
        fix("N", "new subtune"),
        fix("RT", "+ SUBTUNE, then TEMPO"),
        fix("ENTER", "TEMPO: funktempo on / off"),
        fix("SH+UP/DN", "TEMPO: second value"),
    } },
    .{ .title = "TEMPO PANE", .on = .sw, .right = true, .lines = &.{
        act(.zone_next, "there and back"),
        fix("RT LT", "from last track, and back"),
        fix("UP", "row 00: LT/RT pick program"),
        fix("0-9", "frames per row"),
        fix("ENTER INS", "insert row below / above"),
        fix("DEL BKSP", "delete row"),
        fix("$12 $15", "pattern FX that start one"),
    } },
};

const PATTERN = [_]Section{
    .{ .title = "CURSOR", .lines = &.{
        fix("ARROWS", "field, row"),
        at(.it, fix("^LT/RT", "channel (CH-HOP)")),
        at(.swm, fix("^LT/RT", "track")),
        fix("ALT+UP/DN", "8 rows up / down"),
        fix("PGUP PGDN", "16 rows"),
        fix("HOME END", "first / last row"),
        at(.sections, act(.zone_prev, "previous section")),
        at(.sections, act(.zone_next, "next section")),
        at(.sections, groups(.grid, "IT, DUSK, DUST, SID, SWM")),
    } },
    .{ .title = "PATTERNS", .on = .it, .lines = &.{
        act(.pattern_next, "next"),
        act(.pattern_prev, "previous"),
        act(.pattern_hop_next, "next, by P-HOP"),
        act(.pattern_hop_prev, "previous, by P-HOP"),
        act(.goto_pattern, "go to number"),
        act(.pattern_length, "length, rows in hex"),
        act(.play_pattern, "loop pattern on screen"),
        act(.play_row, "the same from this row"),
    } },
    .{ .title = "PHRASES (SWM tracks)", .on = .sw, .lines = &.{
        two(.pattern_next, .pattern_prev, "next / previous, 1 track"),
        at(.swm, two(.pattern_hop_next, .pattern_hop_prev, "{hop} forward / {hop} back")),
        act(.goto_pattern, "go to number"),
        act(.pattern_length, "length, rows in hex"),
        act(.play_pattern, "loop phrases on screen"),
        act(.play_row, "the same from this row"),
    } },
    .{ .title = "MUTE", .lines = &.{
        act(.chan_mute, "mute column"),
        act(.chan_solo, "solo column"),
        at(.it, .{ .key = .mutes, .text = "mute channel 1-8" }),
        at(.swm, .{ .key = .mutes, .text = "mute track 1-8" }),
    } },
    .{ .title = "VIEW", .lines = &.{
        act(.col_view, "column width"),
        act(.follow_toggle, "follow playback on / off"),
        act(.pulse_toggle, "grid pulse, 3 looks"),
        at(.co, act(.grid_cycle, "grid: IT UNITY POLY SWM")),
        at(.sid, act(.split_toggle, "pin SID columns right")),
        at(.it, act(.rail_toggle, "order rail on / off")),
        at(.it, act(.it_chans_more, "one IT channel more")),
        at(.it, act(.it_chans_less, "one IT channel less")),
    } },
    .{ .title = "MODE", .right = true, .lines = &.{
        act(.jam_toggle, "EDIT / JAM"),
        fix("EDIT", "keys write into the field"),
        fix("JAM", "keys play, nothing written"),
        act(.octave_down, "octave down"),
        act(.octave_up, "octave up"),
        act(.ins_prev, "previous instrument"),
        act(.ins_next, "next instrument"),
        act(.osc_toggle, "oscilloscope, 3 looks, off"),
    } },
    .{ .title = "WRITE (in EDIT)", .right = true, .lines = &.{
        fix("ZSX Q2W", "notes, two octaves"),
        fix("`", "note off ==="),
        at(.it, fix("1", "note cut ^^^")),
        at(.it, fix("~", "note fade ~~~")),
        fix(".", "clear field"),
        at(.it, fix("0-F", "instrument, FX value (hex)")),
        at(.swm, fix("0-F", "instrument, FX (hex)")),
        at(.it, fix("0-9", "volume 0-64")),
        at(.it, fix("A-Z", "FX letter")),
        at(.it, fix("ENTER", "VOL, FX: popup list")),
        at(.swm, fix("ENTER", "note, FX: popup list")),
        fix("ENTER", "on INS: go to instrument"),
        at(.sid_half, fix("ENTER", "on empty INS: INS-FX list")),
    } },
    .{ .title = "CHANGE VALUE (in EDIT)", .right = true, .lines = &.{
        fix("SH+LT/RT", "-/+ 1, note: semitone"),
        fix("SH+UP/DN", "+/- $10, note: octave"),
        at(.it, fix("", "volume: +/- 10")),
    } },
    .{ .title = "ROWS (in EDIT)", .right = true, .lines = &.{
        fix("DEL BKSP", "delete row, this column"),
        fix("INS", "insert row (or SH+BKSP)"),
        fix("ALT+..", "the same, song's whole row"),
    } },
    .{ .title = "BLOCK (more: BLOCK tab)", .right = true, .lines = &.{
        act(.mark_begin, "mark from here"),
        act(.block_copy, "copy"),
        act(.block_paste, "paste"),
        ALL_COMMANDS,
    } },
    .{ .title = "SYNC MARKER", .on = .zon_it, .right = true, .lines = &.{
        act(.marker_set, "set, change, clear"),
    } },
};

const BLOCK = [_]Section{
    .{ .title = "MARK", .lines = &.{
        act(.mark_begin, "from here, ARROWS grow"),
        fix("ENTER", "hold it, cursor is free"),
        act(.mark_end, "end it here"),
        act(.mark_ladder, "grow: beat, bar, channel"),
        act(.mark_column, "whole channel, then side"),
        .{ .key = .{ .act_and = .{ .mark_clear, "ESC" } }, .text = "unmark" },
    } },
    .{ .title = "PASTE", .lines = &.{
        fix("where", "cursor row and channel"),
        fix("fields", "the ones copied"),
        fix("MIX", "into empty fields only"),
        fix("TRANSLATE", "IT <> SID: effects too"),
    } },
    .{ .title = "CLIPBOARD", .lines = &.{
        fix("one", "for all open DUETs"),
        fix("HISTORY", count("last {d} blocks", .{clipfile.KEEP})),
    } },
    .{ .title = "BLOCK COMMANDS", .right = true, .rows = .block, .lines = &.{ALL_COMMANDS} },
    .{ .title = "ALSO", .right = true, .lines = &.{
        fix("SH+ARROWS", "transpose, octave"),
        fix("no block", "{pattern_ops} marks the whole side"),
    } },
};

const INS = [_]Section{
    .{ .title = "LIST", .lines = &.{
        fix("UP/DN", "slot"),
        fix("ALT+UP/DN", "8 slots, 8 table rows"),
        fix("END", "last used slot"),
        at(.lists, act(.screen_next, "next list, then PATTERN")),
        at(.lists, act(.page_rack, "next list, stays here")),
        at(.one_list, act(.screen_next, "to PATTERN")),
        fix("RT ENTER", "edit the slot"),
    } },
    .{ .title = "JAM", .lines = &.{
        act(.jam_toggle, "JAM on / off"),
        fix("ZSX Q2W", "play, two octaves"),
        act(.octave_down, "octave down"),
        act(.octave_up, "octave up"),
        fix("SH+SPACE", "all notes off"),
    } },
    .{ .title = "SLOT COMMANDS", .rows = .slot, .lines = &.{ALL_COMMANDS} },
    .{ .title = "I## EDITOR", .on = .iti, .right = true, .lines = &.{
        fix("UP", "top row: LT/RT pick tab"),
        fix("", "GENERAL MAP VOL PAN PITCH"),
        fix("ENTER", "edit name, next choice"),
        fix("", "VOL-ENV ..: its nodes"),
        fix("SH+ARROWS", "value"),
        fix("SH+A", "MAP: sample on every key"),
    } },
    .{ .title = "ENVELOPE (VOL PAN PITCH)", .on = .iti, .right = true, .lines = &.{
        fix("UP/DN", "node"),
        fix("LT/RT", "tick / value"),
        fix("SH+ARROWS", "move node"),
        fix("ENTER", "insert node"),
        fix("DEL BKSP", "delete node"),
        fix("e", "envelope on / off"),
        fix("s S", "sustain here / to here"),
        fix("l L", "loop here / to here"),
        fix("c", "carry on / off"),
        fix("f", "PITCH: filter on / off"),
    } },
    .{ .title = "P## EDITOR", .on = .smp, .right = true, .lines = &.{
        fix("ARROWS", "field"),
        fix("0-9", "type number"),
        fix("ENTER", "edit name, next choice"),
        fix("SH+LT/RT", "value -1 / +1"),
        fix("SH+UP/DN", "big step, C5: semitone"),
        fix("z", "loop to zero crossing"),
    } },
    .{ .title = "S## / W## EDITOR", .on = .swi, .right = true, .lines = &.{
        fix("ARROWS", "fields, then tables"),
        fix("0-F", "type value (hex)"),
        fix("SH+ARROWS", "value -/+ 1, +/- $10"),
        fix("ENTER", "edit name, switch"),
        fix("", "table: JUMP, END popup"),
        fix("0-7 -", "OCTAVE: number, sign"),
        fix("INS", "insert row (or SH+BKSP)"),
        fix("DEL BKSP", "delete row"),
        fix("g", "gate-off row"),
        act(.block_copy, "copy table or chord"),
        act(.block_paste, "paste over it"),
    } },
    .{ .title = "CHORD (RT from FILTER)", .on = .swi, .right = true, .lines = &.{
        fix("UP", "row 00: LT/RT pick chord"),
        fix("0-F", "semitones (hex)"),
        fix("+ -", "octave up / down"),
        fix("ENTER", "end: RETURN or LOOP"),
        fix("INS DEL", "insert / delete note"),
    } },
    .{ .title = "D## EDITOR", .on = .dust, .right = true, .lines = &.{
        fix("UP", "top row: LT/RT pick tab"),
        fix("", "VOICE TABLES MOD MACRO FM"),
        fix("SH+LT/RT", count("top row: slot 1-{d}", .{sidrig.MAX_DUST})),
        fix("0-9 0-F", "type value"),
        fix("SH+ARROWS", "value, small / big step"),
        fix("ENTER", "MOD, MACRO: popup list"),
        fix("DEL BKSP", "MOD, MACRO, FM: reset"),
    } },
    .{
        .title = "TABLES (D## K##)",
        .on = .patch,
        .right = true,
        .lines = &.{
            fix("ENTER", "insert step below"),
            fix("SH+BKSP", "insert step above"),
            fix("DEL BKSP", "delete step"),
            fix("UP", "row 00: length, clock"),
            // on a hex cell `f` is the digit
            fix("f", "clock row: follow playback"),
        },
    },
    .{ .title = "K## EDITOR", .on = .dusk, .right = true, .lines = &.{
        fix("UP", "top row: LT/RT pick tab"),
        fix("", "VOICE TABLES MOD MACRO"),
        fix("SH+LT/RT", count("top row: slot 1-{d}", .{sidrig.MAX_DUSK})),
        fix("0-9 0-F", "type value"),
        fix("SH+ARROWS", "value, small / big step"),
        fix("ENTER", "MOD, MACRO: popup list"),
        fix("DEL BKSP", "MOD: reset"),
    } },
    .{ .title = "EVERY EDITOR", .right = true, .lines = &.{
        fix("ESC", "back to list"),
        fix("LT", "first field: back to list"),
        act(.project_save, "save the song"),
    } },
};

const MIXER = [_]Section{
    .{ .title = "THE MIXER", .lines = &.{
        ALL_COMMANDS,
        fix("LT/RT", "strip"),
        at(.it, fix("^LT/RT", "strip, by CH-HOP")),
        act(.zone_prev, "previous section"),
        act(.zone_next, "next section"),
        groups(.mixer, "channels, SIDs, synths, output"),
        fix("UP/DN", "row"),
        fix("+ -", "value, small step"),
        fix("SH+UP/DN", "value, big step"),
        at(.it, fix("0", "reset value, not on VOL")),
        at(.swm, fix("0", "reset value")),
        fix("ENTER b", "LVL EQ COMP LIM on / off"),
        fix("", "a change turns it on"),
        fix("m", "mute strip"),
        fix("s", "solo strip"),
    } },
    .{ .title = "WHERE IT IS SAVED", .lines = &.{
        at(.it, fix("VOL PAN", "channels: in the .it")),
        at(.zon_it, fix("the rest", "in the .zon")),
        at(.swm_zon, fix("all", "in the .zon")),
        at(.it_only, fix("the rest", "not in an .it:")),
        at(.swm_bare, fix("all", "not in a module:")),
        at(.it_only, fix("", "use SAVE AS DUET")),
        at(.swm_bare, fix("", "use SAVE AS DUET")),
    } },
    .{ .title = "OUTPUT", .lines = &.{
        fix("MASTER", "EQ > fader > COMP > LIM"),
        fix("EQ", "120 Hz, 1.2 kHz, 8 kHz"),
        fix("BYP", "off, sound unchanged"),
    } },
    .{ .title = "MIXER FX: SENDS ({screen_next})", .right = true, .lines = &.{
        ALL_COMMANDS,
        fix("UP/DN", "DELAY REVERB CHORUS DRIVE"),
        fix("+ -", "amount -/+ 1"),
        fix("SH+UP/DN", "amount +/- 10"),
        fix("ENTER b", "off, and back"),
        fix("0", "amount 0"),
        fix("a", "same amount on ALL strips"),
        fix("m s", "mute, solo strip"),
    } },
    .{ .title = "MIXER FX: UNITS ({screen_next} x2)", .right = true, .lines = &.{
        fix("LT/RT", "RETURN, then the knobs"),
        fix("ENTER b", "knobs: unit on / off"),
        fix("ENTER b", "RETURN bar: IN or OUT"),
        fix("m", "RETURN: mute, unit runs on"),
        fix("s", "RETURN: solo"),
        fix("s", "knobs: all RETURNs alone"),
        fix("0", "reset value"),
    } },
    .{ .title = "GOOD TO KNOW", .right = true, .lines = &.{
        fix("send", "after fader, PAN, EQ"),
        fix("TIME", "DELAY: rows of the song"),
        fix("DUCK", "RETURN dips under the song"),
    } },
};

const VIZ = [_]Section{
    .{ .title = "VISUALIZER", .lines = &.{
        fix("LT/RT", "VU BARS, SPECTRUM, SCOPE, PLASMA"),
        fix("UP/DN", "VU BARS, SPECTRUM: NORMAL, SCANLINES, GAP"),
    } },
};

// -------------------------------------------------------------- THE WALK

/// A text with the keys it names filled in, null when the layout has no key
/// for one of them.
fn fill(text: []const u8, sh: ?Shape, km: *const kb.Keymap, buf: *[96]u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != '{') {
            if (n == buf.len) return null;
            buf[n] = text[i];
            n += 1;
            i += 1;
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, text, i, '}').?;
        var hb: [4]u8 = undefined;
        const lab = if (std.meta.stringToEnum(kb.Action, text[i + 1 .. end])) |a|
            km.label(a)
        else
            std.fmt.bufPrint(&hb, "{d}", .{if (sh) |x| x.hop else (hud.State{}).pat_hop}) catch unreachable;
        if (lab.len == 0) {
            // `audio file (^E)`: the button is there without its key
            if (n > 0 and buf[n - 1] == '(' and text[text.len - 1] == ')') return std.mem.trimRight(u8, buf[0 .. n - 1], " ");
            return null;
        }
        if (n + lab.len > buf.len) return null;
        @memcpy(buf[n..][0..lab.len], lab);
        n += lab.len;
        i = end + 1;
    }
    return buf[0..n];
}

/// ONE TAB, OR ONE COLUMN OF IT, row by row, for a song (null = for every
/// one). `out` gets `title`, `line` and `gap`, so the popup and the text dump
/// can never show two different helps.
fn walk(tab: *const Tab, right: ?bool, sh: ?Shape, km: *const kb.Keymap, out: anytype) !void {
    var begun = false;
    for (tab.sections) |*s| {
        if (right) |r| if (s.right != r) continue;
        if (!holds(sh, s.on)) continue;
        var open = false;
        for (s.lines) |l| {
            if (!holds(sh, l.on)) continue;
            var kbuf: [64]u8 = undefined;
            var sbuf: [64]u8 = undefined;
            var tbuf: [96]u8 = undefined;
            const text = if (l.pages.len > 0)
                ""
            else if (sh != null and l.groups != .none)
                groupNames(sh.?, l.groups == .mixer, &tbuf)
            else
                fill(l.text, sh, km, &tbuf) orelse continue;
            const all = l.key.text(km, false, &kbuf) orelse if (l.pages.len > 0) "" else continue;
            const first = l.key.text(km, true, &sbuf) orelse "";
            try begin(s, sh, km, out, &begun, &open);
            try out.line(all, first, text, l.pages, if (l.on == s.on) "" else l.on.word());
        }
        switch (s.rows) {
            .none => {},
            .block => {
                var star = false;
                for (&opspick.BLOCK_ROWS) |*e| {
                    if (e.it_only and !holds(sh, .it)) continue;
                    try begin(s, sh, km, out, &begun, &open);
                    try command(e, km, out, &star, if (e.it_only) On.it.word() else "");
                }
                if (star) try out.line("*", "*", "ONLY IN POPUP", &.{}, "");
            },
            .slot => {
                var star = false;
                for (&opspick.SLOT_ROWS, 0..) |*e, i| {
                    var lists = slotLists(e, i) orelse continue;
                    if (sh) |shape| if (!lists.contains(listOf(shape.sec))) continue;
                    var wbuf: [32]u8 = undefined;
                    try begin(s, sh, km, out, &begun, &open);
                    try command(e, km, out, &star, listWord(&lists, &wbuf));
                }
                if (star) try out.line("*", "*", "ONLY IN POPUP", &.{}, "");
            },
        }
    }
}

fn begin(s: *const Section, sh: ?Shape, km: *const kb.Keymap, out: anytype, begun: *bool, open: *bool) !void {
    if (open.*) return;
    if (begun.*) try out.gap();
    begun.* = true;
    open.* = true;
    var buf: [96]u8 = undefined;
    // a heading without its key is still that section's
    const title = fill(s.title, sh, km, &buf) orelse std.mem.trimRight(u8, s.title[0..std.mem.indexOfScalar(u8, s.title, '(').?], " ");
    try out.title(title, s.on.word());
}

/// A row of `^P`: its key, or `*` when it has none.
fn command(e: *const opspick.Entry, km: *const kb.Keymap, out: anytype, star: *bool, word: []const u8) !void {
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    Key.add(&buf, &n, e.keyLabel(km));
    if (n == 0) star.* = true;
    const key: []const u8 = if (n == 0) "*" else buf[0..n];
    try out.line(key, key, e.name, &.{}, word);
}

/// The lists that offer a row on the slot as a whole: all rows of its name
/// together (two families spell one verb's sentence apart). null = it is one
/// of a table's, or an earlier row of the name has said it.
fn slotLists(e: *const opspick.Entry, i: usize) ?std.EnumSet(opspick.List) {
    if (!e.at.holds(null)) return null;
    var lists = std.EnumSet(opspick.List).initEmpty();
    for (&opspick.SLOT_ROWS, 0..) |*o, k| {
        if (!o.at.holds(null) or !std.mem.eql(u8, o.name, e.name)) continue;
        if (k < i) return null;
        lists.setUnion(o.on);
    }
    return lists;
}

fn listOf(sec: hud.RackSec) opspick.List {
    return switch (sec) {
        .iti => .instrument,
        .smp => .sample,
        .pool => .swi,
        .bank => .swm_inst,
        .dust => .dust,
        .dusk => .dusk,
    };
}

fn listWord(lists: *const std.EnumSet(opspick.List), buf: *[32]u8) []const u8 {
    if (lists.count() == hud.RACK_SECS) return "";
    var n: usize = 0;
    for (hud.RACK_SEC_ORDER) |sec| if (lists.contains(listOf(sec))) {
        if (n > 0) n += 1;
        buf[n -| 1] = ' ';
        @memcpy(buf[n..][0..3], hud.secTag(sec));
        n += 3;
    };
    return buf[0..n];
}

// ------------------------------------------------------------- THE POPUP

/// The walk's drawing half: one column of the popup.
const Column = struct {
    p: *Pane,
    x: usize,
    key_w: usize,
    /// The page under the popup, inverted in the page list.
    page: hud.Page,
    y: usize = 0,

    fn gap(self: *Column) !void {
        self.y += 1;
    }
    fn title(self: *Column, s: []const u8, _: []const u8) !void {
        self.p.str(self.x, self.y, s, theme.chan_hdr, theme.bg);
        self.y += 1;
    }
    /// The text is PUSHED by a longer key, never written over; when that would
    /// cut it, the line names the action's first key alone.
    fn line(self: *Column, all: []const u8, first: []const u8, text: []const u8, pages: []const hud.Page, _: []const u8) !void {
        const fits = self.x + @max(self.key_w, all.len + 1) + text.len;
        const key = if (fits > self.x + self.p.room(self.x)) first else all;
        self.p.str(self.x, self.y, key, theme.accent_hot, theme.bg);
        var x = self.x + @max(self.key_w, key.len + 1);
        if (pages.len == 0) self.p.str(x, self.y, text, theme.text, theme.bg);
        for (pages, 0..) |pg, i| {
            if (i > 0) {
                self.p.put(x, self.y, 0x2502, theme.sep, theme.bg); // │
                x += 2;
            }
            const cur = pg == self.page;
            const name = hud.pageTitle(pg);
            self.p.str(x, self.y, name, if (cur) theme.focus_fg else theme.text, if (cur) theme.focus_bg else theme.bg);
            x += name.len + 1;
        }
        self.y += 1;
    }
};

const Box = struct { x0: usize, y0: usize, w: usize, h: usize };

/// The popup's frame, null on a window too small for it. As tall as this
/// song's TALLEST tab, at most the window: then most tabs show whole, and the
/// box does not jump from one to the next.
fn boxOf(c: *const TextCanvas, st: *const hud.State, km: *const kb.Keymap) ?Box {
    const w: usize = @min(c.w -| 4, BODY_W);
    var rows: usize = 0;
    for (0..N_PAGES) |page| rows = @max(rows, rowsOf(c, st, km, page, w));
    const h: usize = @min(c.h -| 2, @max(rows + FRAME_ROWS, 12));
    if (w < 40 or h < 12) return null;
    return .{ .x0 = (c.w - w) / 2, .y0 = (c.h - h) / 2, .w = w, .h = h };
}

/// The top edge, the tabs, a gap, the bottom edge.
const FRAME_ROWS: usize = 4;

fn rowsOf(c: *const TextCanvas, st: *const hud.State, km: *const kb.Keymap, page: usize, w: usize) usize {
    var probe = Pane{ .c = @constCast(c) }; // bot == top: it draws nothing
    drawTab(&probe, st, km, page, w, 0);
    return probe.reach;
}

/// How far a tab can be scrolled: 0 means it fits. main.zig asks, so the keys
/// and the drawing agree.
pub fn maxScroll(c: *const TextCanvas, st: *const hud.State, km: *const kb.Keymap) usize {
    const b = boxOf(c, st, km) orelse return 0;
    return rowsOf(c, st, km, @min(st.help_page, N_PAGES - 1), b.w) -| (b.h - FRAME_ROWS);
}

pub fn draw(c: *TextCanvas, st: *const hud.State, km: *const kb.Keymap) void {
    const b = boxOf(c, st, km) orelse return;
    var buf: [80]u8 = undefined;
    const title = std.fmt.bufPrint(&buf, " KEYS: {s} ", .{km.name()}) catch " KEYS ";
    widgets.frame(c, b.x0, b.y0, b.w, b.h, title);
    const close_lab = std.fmt.bufPrint(&buf, " {s} or ESC closes ", .{km.label(.help)}) catch "";
    if (close_lab.len + 4 < b.w)
        c.putStr(b.x0 + b.w - close_lab.len - 3, b.y0 + b.h - 1, close_lab, theme.text_dim, theme.header_bg);

    // ---- the tabs (the viz idiom)
    const page = @min(st.help_page, N_PAGES - 1);
    var strip_w: usize = 4 + (N_PAGES - 1) * 3; // arrows + margins, " · "
    for (TABS) |t| strip_w += t.name.len;
    var x = b.x0 + (b.w -| strip_w) / 2;
    const sy = b.y0 + 1;
    c.put(x, sy, 0x25C0, theme.accent, theme.bg); // ◀
    x += 2;
    for (TABS, 0..) |t, i| {
        if (i > 0) {
            c.put(x + 1, sy, 0xB7, theme.dots, theme.bg); // ·
            x += 3;
        }
        const cur = i == page;
        if (cur) c.putRepeat(x -| 1, sy, t.name.len + 2, ' ', theme.focus_fg, theme.header_bg);
        c.putStr(x, sy, t.name, if (cur) theme.text_bright else theme.text_dim, if (cur) theme.header_bg else theme.bg);
        x += t.name.len;
    }
    c.put(x + 1, sy, 0x25B6, theme.accent, theme.bg); // ▶

    // ---- the lines: measured, clamped, drawn
    const body_top = b.y0 + 3;
    const body_h = b.h - FRAME_ROWS;
    const content = rowsOf(c, st, km, page, b.w);
    const max_scroll = content -| body_h;
    const scroll = @min(st.help_scroll, max_scroll);
    var pane = Pane{
        .c = c,
        .top = body_top,
        .bot = body_top + body_h,
        .dy = @as(isize, @intCast(body_top)) - @as(isize, @intCast(scroll)),
    };
    drawTab(&pane, st, km, page, b.w, b.x0);

    // taller than the window: say so, and say which way
    if (max_scroll > 0) {
        widgets.scrollbar(c, b.x0 + b.w - 2, body_top, body_h, content, body_h, scroll);
        c.putStr(b.x0 + 3, b.y0 + b.h - 1, " LT/RT page  UP/DN scroll ", theme.text_dim, theme.header_bg);
    } else {
        c.putStr(b.x0 + 3, b.y0 + b.h - 1, " LT/RT page ", theme.text_dim, theme.header_bg);
    }
}

/// One tab's lines, numbered from row 0: the Pane owns where row 0 lands on
/// the canvas and whether it lands at all, and it cuts a line that outgrows
/// its column instead of writing into the neighbour.
fn drawTab(p: *Pane, st: *const hud.State, km: *const kb.Keymap, page: usize, w: usize, x0: usize) void {
    const tab = &TABS[page];
    const sh = Shape.of(st);
    const lx = x0 + 3;
    const rx = x0 + 38;
    p.edge = x0 + w - 2; // the scrollbar's seat
    p.split = if (tab.one_column) 0 else rx;
    for ([_]bool{ false, true }) |right| {
        var col = Column{ .p = p, .x = if (right) rx else lx, .key_w = tab.key_w, .page = st.page() };
        walk(tab, right, sh, km, &col) catch unreachable;
    }
}

// --------------------------------------------------------------- THE TEXT

/// The walk's printing half: one section under the other, and at the end of a
/// heading or a line the songs or lists it is for.
const Text = struct {
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    key_w: usize,
    /// Where those words start; 0 = none, a song's own help needs none.
    tag_at: usize,

    fn gap(self: *Text) !void {
        try self.out.append(self.gpa, '\n');
    }
    fn title(self: *Text, s: []const u8, word: []const u8) !void {
        const from = self.out.items.len;
        try self.out.appendSlice(self.gpa, s);
        // `S## / W## EDITOR` has said it itself
        var said = true;
        var toks = std.mem.tokenizeScalar(u8, word, ' ');
        while (toks.next()) |w| said = said and std.mem.indexOf(u8, s, w) != null;
        try self.end(from, if (said) "" else word);
    }
    fn line(self: *Text, all: []const u8, _: []const u8, text: []const u8, pages: []const hud.Page, word: []const u8) !void {
        const from = self.out.items.len;
        const w = self.out.writer(self.gpa);
        try w.print("  {s}", .{all});
        try w.writeByteNTimes(' ', @max(self.key_w, all.len + 1) - all.len);
        try w.writeAll(text);
        for (pages, 0..) |pg, i| try w.print("{s}{s}", .{ if (i > 0) " │ " else "", hud.pageTitle(pg) });
        try self.end(from, word);
    }
    fn end(self: *Text, from: usize, word: []const u8) !void {
        if (word.len > 0 and self.tag_at > 0) {
            const cols = std.unicode.utf8CountCodepoints(self.out.items[from..]) catch 0;
            try self.out.appendNTimes(self.gpa, ' ', @max(self.tag_at -| cols, 2));
            try self.out.appendSlice(self.gpa, word);
        }
        while (self.out.items.len > from and self.out.items[self.out.items.len - 1] == ' ') _ = self.out.pop();
        try self.out.append(self.gpa, '\n');
    }
};

/// `--dump-help`: every tab as text, in one column under a `## NAME` line.
/// Without a song it is every line there is, each with the word whom it is
/// for: `docs/keys.md` is made of it. With one it is what that song's help
/// shows, and INS once for each list the song has.
pub fn dumpPages(gpa: std.mem.Allocator, song: ?*const hud.State, km: *const kb.Keymap) ![]u8 {
    var out: std.ArrayList(u8) = .{};
    errdefer out.deinit(gpa);
    for (&TABS) |*tab| {
        const st = song orelse {
            try dumpTab(gpa, &out, tab, tab.name, null, km);
            continue;
        };
        var sh = Shape.of(st);
        // a file has no terminal around it: KITTY OFF is not the song's
        sh.kitty = true;
        if (tab.sections.ptr != &INS) {
            try dumpTab(gpa, &out, tab, tab.name, sh, km);
            continue;
        }
        for (hud.RACK_SEC_ORDER) |sec| {
            if (!st.secShowable(sec)) continue;
            sh.sec = sec;
            var nb: [16]u8 = undefined;
            const name = try std.fmt.bufPrint(&nb, "{s} {s}", .{ tab.name, hud.secTag(sec) });
            try dumpTab(gpa, &out, tab, name, sh, km);
        }
    }
    return out.toOwnedSlice(gpa);
}

fn dumpTab(gpa: std.mem.Allocator, out: *std.ArrayList(u8), tab: *const Tab, name: []const u8, sh: ?Shape, km: *const kb.Keymap) !void {
    try out.writer(gpa).print("## {s}\n", .{name});
    var text = Text{ .out = out, .gpa = gpa, .key_w = tab.key_w, .tag_at = if (sh != null) 0 else if (tab.one_column) 74 else 42 };
    try walk(tab, null, sh, km, &text);
    try out.append(gpa, '\n');
}

// ------------------------------------------------------------------ tests

const tt = std.testing;

// THE PANE is the whole scrolling mechanism, so it is what gets tested:
// it must draw only inside its window, and it must report how far the
// page reached whether or not any of it was visible.
test "help pane: clips to the window, and measures the whole page" {
    var c = try TextCanvas.init(tt.allocator, 20, 8);
    defer c.deinit();
    // logical rows 0..2 land on canvas rows 1..3
    var p = Pane{ .c = &c, .top = 1, .bot = 4, .dy = 1 };
    p.str(0, 0, "AAA", theme.text, theme.bg);
    p.str(0, 2, "CCC", theme.text, theme.bg);
    p.str(0, 3, "DDD", theme.text, theme.bg); // one past the window
    p.str(0, 9, "JJJ", theme.text, theme.bg); // far past it
    try tt.expectEqual(@as(u21, 'A'), c.cells[1 * 20].ch);
    try tt.expectEqual(@as(u21, 'C'), c.cells[3 * 20].ch);
    try tt.expectEqual(@as(u21, 0), c.cells[4 * 20].ch); // not drawn...
    try tt.expectEqual(@as(usize, 10), p.reach); // ... but counted

    // a MEASURING pane (bot == top) draws nothing at all and still counts
    var probe = Pane{ .c = &c };
    probe.str(0, 0, "XXX", theme.text, theme.bg);
    probe.put(0, 5, 'Z', theme.text, theme.bg);
    try tt.expectEqual(@as(usize, 6), probe.reach);
    try tt.expectEqual(@as(u21, 'A'), c.cells[1 * 20].ch); // untouched

    // SCROLLED: two rows up, so logical 2 is the first visible one
    c.clear();
    var s = Pane{ .c = &c, .top = 1, .bot = 4, .dy = 1 - 2 };
    s.str(0, 0, "AAA", theme.text, theme.bg); // scrolled off the top
    s.str(0, 2, "CCC", theme.text, theme.bg);
    try tt.expectEqual(@as(u21, 'C'), c.cells[1 * 20].ch);
    try tt.expectEqual(@as(u21, 0), c.cells[3 * 20].ch);
}

/// ONE SONG OF EVERY KIND, as the State sees it. The rack's lists come with it,
/// and the help is asked with the cursor on each.
const Songs = struct {
    it: *duet.it.format.Module,
    parked: *duet.it.format.Module, // SOUNDS on SAMPLES: no I## list
    sw: *duet.sid.swmod.SwModule,
    all: [KINDS.len]hud.State = undefined,

    const KINDS = [_][]const u8{ "it", "it-smp", "zon", "sid", "dust", "dusk", "synth", "co", "swm", "swm-zon" };

    fn init(self: *Songs) !void {
        self.it = try duet.it.format.Module.createEmpty(tt.allocator, "a");
        self.it.flags.instruments = true;
        self.parked = try duet.it.format.Module.createEmpty(tt.allocator, "b");
        self.parked.flags.instruments = false;
        self.sw = try duet.sid.swmod.createTemplate(tt.allocator, 1);
        for (&self.all, KINDS) |*st, kind| {
            const Is = struct {
                fn any(k: []const u8, names: []const []const u8) bool {
                    for (names) |n| if (std.mem.eql(u8, k, n)) return true;
                    return false;
                }
            };
            st.* = .{ .kitty = true };
            if (!Is.any(kind, &.{ "swm", "swm-zon" })) st.module = if (Is.any(kind, &.{"it-smp"})) self.parked else self.it;
            if (Is.any(kind, &.{ "co", "swm", "swm-zon" })) st.swm = self.sw;
            if (Is.any(kind, &.{ "zon", "sid", "dust", "dusk", "synth", "swm-zon" })) st.project = "a";
            if (Is.any(kind, &.{ "sid", "synth" })) {
                st.rig.chips[0].model = .mos8580;
                st.rig.chips[0].chans = sidrig.homeChans(0);
            }
            // ... a module's own chip has no column in the IT pattern
            if (st.swm != null) st.rig.chips[0].model = .mos8580;
            if (Is.any(kind, &.{ "dust", "synth" })) st.rig.dust[0].on = true;
            if (Is.any(kind, &.{ "dusk", "synth" })) st.rig.dusk[0].on = true;
            st.sid_mask = st.rig.sdMask();
            st.syncFaces();
        }
    }
    fn deinit(self: *Songs) void {
        self.it.deinit();
        self.parked.deinit();
        self.sw.deinit();
    }

    fn get(self: *Songs, kind: []const u8) *hud.State {
        for (KINDS, 0..) |k, i| if (std.mem.eql(u8, k, kind)) return &self.all[i];
        unreachable;
    }
};

/// The built-in layout and the two we ship.
fn layouts() ![3]kb.Keymap {
    return .{
        kb.default(),
        try kb.loadFile(tt.allocator, "keymaps/impulse.zon"),
        try kb.loadFile(tt.allocator, "keymaps/sidwizard.zon"),
    };
}

/// The popup's body rows, as text.
fn bodyLines(c: *const TextCanvas, b: Box, out: *[64][80]u8) usize {
    const h = b.h - FRAME_ROWS;
    for (0..h) |i| {
        for (0..@min(c.w, 80)) |x| {
            const ch = c.cells[(b.y0 + 3 + i) * c.w + x].ch;
            out[i][x] = if (ch == 0 or ch > 127) ' ' else @intCast(ch);
        }
    }
    return h;
}

test "help: a tab taller than the window scrolls, and stops at its end" {
    var c = try TextCanvas.init(tt.allocator, 80, 16); // body = 10 rows
    defer c.deinit();
    const km = kb.default();
    var st = hud.State{ .help_open = true, .help_page = 4 };
    const b = boxOf(&c, &st, &km).?;
    const max = maxScroll(&c, &st, &km);
    try tt.expect(max > 0);

    var top: [64][80]u8 = undefined;
    var mid: [64][80]u8 = undefined;
    var end: [64][80]u8 = undefined;
    var past: [64][80]u8 = undefined;
    draw(&c, &st, &km);
    const h = bodyLines(&c, b, &top);
    for ([_]struct { usize, *[64][80]u8 }{ .{ 3, &mid }, .{ max, &end }, .{ 9999, &past } }) |at_| {
        st.help_scroll = at_[0];
        c.clear();
        draw(&c, &st, &km);
        _ = bodyLines(&c, b, at_[1]);
    }
    // scrolling by 3 puts the old row 3 where row 0 was
    try tt.expectEqualSlices(u8, &top[3], &mid[0]);
    // ... and past the end it CLAMPS rather than emptying the tab
    try tt.expectEqualSlices(u8, &end[0], &past[0]);
    try tt.expect(std.mem.trim(u8, &past[h - 1], " ").len > 0);
}

test "help: over every kind of song, layout and window nothing leaves the frame and no line is cut" {
    var songs: Songs = undefined;
    try songs.init();
    defer songs.deinit();
    const kms = try layouts();
    for ([_][2]usize{ .{ 80, 24 }, .{ 82, 30 }, .{ 120, 40 }, .{ 186, 53 } }) |size| {
        var c = try TextCanvas.init(tt.allocator, size[0], size[1]);
        defer c.deinit();
        for (&songs.all, Songs.KINDS) |*st, kind| for (&kms) |*km| {
            st.kitty = false; // the one with more lines
            st.window = .pc; // (no window has both)
            var first = true;
            for (hud.RACK_SEC_ORDER) |sec| {
                if (!st.secShowable(sec)) continue;
                st.rack_sec = sec;
                const b = boxOf(&c, st, km).?;
                for (0..N_PAGES) |page| {
                    if (!first and &TABS[page].sections[0] != &INS[0]) continue; // only INS asks for the list
                    st.help_page = @intCast(page);
                    for ([_]usize{ 0, 1, 99 }) |scroll| {
                        st.help_scroll = scroll;
                        c.clear();
                        draw(&c, st, km);
                        for (0..c.h) |y| for (0..c.w) |x| {
                            if (c.cells[y * c.w + x].ch == 0) continue;
                            if (x >= b.x0 and x < b.x0 + b.w and y >= b.y0 and y < b.y0 + b.h) continue;
                            std.debug.print("help {s} on {s}: glyph at ({d},{d}) outside the frame\n", .{ TABS[page].name, kind, x, y });
                            return error.DrewOutsideFrame;
                        };
                    }
                    var probe = Pane{ .c = &c };
                    drawTab(&probe, st, km, page, b.w, b.x0);
                    if (probe.overrun) {
                        std.debug.print("help {s} on {s}, {s} keys: a line outgrew its column\n", .{ TABS[page].name, kind, km.name() });
                        return error.ColumnOverrun;
                    }
                }
                first = false;
            }
        };
    }
}

test "XXXIV.5c: the box is as tall as the song's tallest tab, at most the window" {
    var songs: Songs = undefined;
    try songs.init();
    defer songs.deinit();
    const km = kb.default();
    var big = try TextCanvas.init(tt.allocator, 186, 53);
    defer big.deinit();
    var small = try TextCanvas.init(tt.allocator, 80, 24);
    defer small.deinit();
    for (&songs.all) |*st| {
        const b = boxOf(&big, st, &km).?;
        var tallest: usize = 0;
        for (0..N_PAGES) |page| {
            st.help_page = @intCast(page);
            try tt.expectEqual(@as(usize, 0), maxScroll(&big, st, &km)); // whole on 53 rows
            try tt.expectEqual(b, boxOf(&big, st, &km).?); // and no tab moves it
            tallest = @max(tallest, rowsOf(&big, st, &km, page, b.w));
        }
        try tt.expectEqual(tallest + FRAME_ROWS, b.h);
        // the smallest window keeps the box it always had
        try tt.expectEqual(Box{ .x0 = 2, .y0 = 1, .w = 76, .h = 22 }, boxOf(&small, st, &km).?);
    }
}

/// One tab of one song's help as text.
fn tabText(st: *const hud.State, km: *const kb.Keymap, page: usize) ![]u8 {
    var out: std.ArrayList(u8) = .{};
    errdefer out.deinit(tt.allocator);
    try dumpTab(tt.allocator, &out, &TABS[page], TABS[page].name, Shape.of(st), km);
    return out.toOwnedSlice(tt.allocator);
}

fn has(text: []const u8, what: []const u8) bool {
    return std.mem.indexOf(u8, text, what) != null;
}

test "XXXIV.5c: no song's help names what the song does not have" {
    var songs: Songs = undefined;
    try songs.init();
    defer songs.deinit();
    const km = kb.default();
    // reports/xxxiv-5b.md, part 3: the tab, the words, the songs they are for
    const Row = struct { u8, []const u8, []const u8 };
    const IT = " it it-smp zon sid dust dusk synth co ";
    const SWM = " swm swm-zon ";
    const SW = " co swm swm-zon ";
    const DUETS = " zon sid dust dusk synth ";
    const rows = [_]Row{
        .{ 0, "loop pattern on screen", IT },                              .{ 0, "loop phrases on screen", SWM },
        .{ 0, "F11 SH+F2 SONG\n", " it it-smp zon sid dust dusk synth " }, .{ 0, "F11 SH+F2 SWM SONG\n", SWM },
        .{ 0, "SH+F4     THE MIXER", IT ++ SWM },
        .{ 0, "SONG │ SWM SONG", " co " },                               .{ 0, "save the .it\n", " it it-smp " },
        .{ 0, "save .zon + .it\n", DUETS },                                .{ 0, "save .zon + .it + module", " co " },
        .{ 0, "save the module", " swm " },                                .{ 0, "save .zon + module", " swm-zon " },
        .{ 0, "BOUNCE", "" },                                              .{ 1, "the .it; it cannot hold", " it it-smp " },
        .{ 1, "project: .zon + .it\n", DUETS },                            .{ 1, "project: .zon + .it + module", " co " },
        .{ 1, "the module; it cannot hold", " swm " },                     .{ 1, "project: .zon + module", " swm-zon " },
        .{ 1, "SAVE AS DUET .zon", " it it-smp swm " },                    .{ 1, "SAVE SWM AS", " co swm-zon " },
        .{ 1, "EXPORT .SID", " sid synth co swm swm-zon " },
        .{ 1, "EXPORT .SWM", " sid synth " },                              .{ 1, "both play together", " it it-smp zon dust dusk swm swm-zon " },
        .{ 1, "switch all SIDs off first", " sid synth " },                .{ 1, "DROP  ", " co " },
        .{ 1, "CH-HOP       ", IT },                                       .{ 1, "P-HOP        ", IT },
        .{ 1, "SID 1-4", " it it-smp zon sid dust dusk synth " },          .{ 1, "MODEL", SW },
        .{ 1, "PAN          ", " sid synth co swm swm-zon " },             .{ 1, "D## list", DUETS },
        .{ 1, "need a project: SAVE AS DUET", " it it-smp " },             .{ 2, "ORDER LIST", IT },
        .{ 2, "CHANNELS\n", IT },                                          .{ 2, "PATTERN STRIP", IT },
        .{ 2, "duplicate as new pattern", IT },                            .{ 2, "SID 1-4", " sid synth co " },
        .{ 2, "SWM SONG", SW },                                            .{ 2, "TEMPO PANE", SW },
        .{ 2, "play from row", SW },                                      .{ 2, "play from entry", IT },
        .{ 3, "next section", " sid dust dusk synth co " },                .{ 3, "\n            IT, SID\n", " sid " },
        .{ 3, "IT, DUST\n", " dust " },                                    .{ 3, "IT, DUSK, DUST, SID", " synth " },
        .{ 3, "IT, SWM", " co " },                                         .{ 3, "one IT channel more", "" },
        .{ 3, "by P-HOP", IT },                                            .{ 3, "4 forward / 4 back", SWM },
        .{ 3, "grid: IT UNITY POLY SWM", " co " },                         .{ 3, "pin SID columns right", " sid synth " },
        .{ 3, "order rail", IT },                                          .{ 3, "note cut", IT },
        .{ 3, "note fade", IT },                                           .{ 3, "FX letter", IT },
        .{ 3, "INS-FX list", " sid synth co swm swm-zon " },               .{ 3, "volume", IT },
        .{ 3, "PHRASES (SWM tracks)", SW },                                .{ 3, "SYNC MARKER", " zon sid dust dusk synth co " },
        .{ 4, "BOUNCE TO AUDIO", IT },                                     .{ 5, "  to PATTERN\n", " it-smp swm swm-zon " },
        .{ 5, "stays here", " it zon sid dust dusk synth co " },           .{ 6, "by CH-HOP", IT },
        .{ 6, "channels, output", " it it-smp zon " },                     .{ 6, "channels, SIDs, output", " sid co " },
        .{ 6, ".., DUST, DUSK, output", " synth " },                       .{ 6, " SIDs, output", " sid co swm swm-zon " },
        .{ 6, "channels: in the .it", IT },                                .{ 6, "use SAVE AS DUET", " it it-smp swm " },
        .{ 6, "in the .zon", " zon sid dust dusk synth co swm-zon " },
    };
    for (rows) |r| for (&songs.all, Songs.KINDS) |*st, kind| {
        const text = try tabText(st, &km, r[0]);
        defer tt.allocator.free(text);
        var kbuf: [16]u8 = undefined;
        const want = has(r[2], try std.fmt.bufPrint(&kbuf, " {s} ", .{kind}));
        if (has(text, r[1]) != want) {
            std.debug.print("help {s} on {s}: \"{s}\" wanted {}\n{s}\n", .{ TABS[r[0]].name, kind, r[1], want, text });
            return error.WrongSong;
        }
    };
}

test "XXXIV.5c: KITTY OFF stands only where ALT is dead" {
    var songs: Songs = undefined;
    try songs.init();
    defer songs.deinit();
    const km = kb.default();
    for (&songs.all) |*st| for ([_]bool{ true, false }) |kitty| {
        st.kitty = kitty;
        const text = try tabText(st, &km, 0);
        defer tt.allocator.free(text);
        try tt.expectEqual(!kitty, has(text, "KITTY OFF"));
    };
}

test "the window's own keys stand in the window's help, for the system it runs on" {
    var songs: Songs = undefined;
    try songs.init();
    defer songs.deinit();
    const kms = try layouts();
    for (&kms) |*km| for (&songs.all) |*st| {
        for ([_]@FieldType(hud.State, "window"){ .none, .mac, .pc }) |w| {
            st.window = w;
            const text = try tabText(st, km, 0);
            defer tt.allocator.free(text);
            try tt.expectEqual(w != .none, has(text, "WINDOW\n") and has(text, "  ALT+ENTER full screen on / off\n"));
            try tt.expectEqual(w == .mac, has(text, "  CMD + -   text larger / smaller\n") and has(text, "  CMD 0     "));
            try tt.expectEqual(w == .pc, has(text, "  ^SH + -   text larger / smaller\n") and has(text, "  ^SH 0     "));
            try tt.expectEqual(w != .none, has(text, "text back to its size") and has(text, "full screen"));
        }
    };
}

// A layout file may move every key of the keymap, so such a key typed into the
// table is a lie for its user: `F7` stood here for years, and in sidwizard.zon,
// which we ship, F7 does nothing.
test "XXXIV.5c: no key of the built-in layout is typed into the table" {
    const km = kb.default();
    for (&TABS) |*tab| for (tab.sections) |*s| {
        try expectNoneTyped(&km, s.title, true);
        for (s.lines) |l| {
            try expectNoneTyped(&km, l.text, true);
            switch (l.key) {
                // (SWM SONG takes ALT+D itself, before the layout is asked)
                .fixed => |k| if (!std.mem.eql(u8, s.title, "SWM SONG") or !std.mem.eql(u8, k, "ALT+D"))
                    try expectNoneTyped(&km, k, false),
                .act_and => |k| try expectNoneTyped(&km, k[1], false),
                else => {},
            }
        }
    };
    // ... and the check sees one
    for ([_][]const u8{ "F7", "^P", "TAB", "SH+TAB", "ALT+C", "ALT+SH+P", "SPACE", "ESC [" }) |k|
        try tt.expect(typedKey(&km, k, false) != null);
    for ([_][]const u8{ "audio file (^E)", "TAB x2", "use F7, or" }) |k| try tt.expect(typedKey(&km, k, true) != null);
}

fn expectNoneTyped(km: *const kb.Keymap, words: []const u8, is_text: bool) !void {
    const a = typedKey(km, words, is_text) orelse return;
    std.debug.print("help: \"{s}\" has a key typed that is the layout's {s}\n", .{ words, @tagName(a) });
    return error.TypedKey;
}

/// The first word that is a key of the layout, but for the four a page takes
/// before the layout is asked.
fn typedKey(km: *const kb.Keymap, words: []const u8, is_text: bool) ?kb.Action {
    var toks = std.mem.tokenizeAny(u8, words, if (is_text) " ();:,." else " ");
    next: while (toks.next()) |tok| {
        for ([_][]const u8{ "ENTER", "+", "-", "l" }) |own| if (std.mem.eql(u8, own, tok)) continue :next;
        // in a text one letter is a word, and so is `tab`
        if (is_text and (tok.len == 1 or std.ascii.isLower(tok[tok.len - 1]))) continue;
        // back from the help's spelling to a layout file's
        var a: [40]u8 = undefined;
        var b: [40]u8 = undefined;
        if (tok.len > 16) continue;
        const bare = if (tok.len > 1 and tok[0] == '^') std.fmt.bufPrint(&a, "ctrl+{s}", .{tok[1..]}) catch unreachable else tok;
        const n = std.mem.replacementSize(u8, bare, "SH+", "SHIFT+");
        _ = std.mem.replace(u8, bare, "SH+", "SHIFT+", &b);
        const key = kb.parseKey(b[0..n]) catch continue;
        if (km.action(key)) |owner| return owner;
    }
    return null;
}

test "XXXIV.5c: every command of the layout stands in the help, and one without a key does not" {
    var km = kb.default();
    const all = try dumpPages(tt.allocator, null, &km);
    defer tt.allocator.free(all);
    var seen = std.EnumSet(kb.Action).initEmpty();
    for (&TABS) |*tab| for (tab.sections) |*s| {
        for (s.lines) |l| switch (l.key) {
            .fixed => {},
            .act => |a| seen.insert(a),
            .act_and => |k| seen.insert(k[0]),
            .two, .either => |k| for (k) |a| seen.insert(a),
            .mutes => for (0..8) |i| seen.insert(@enumFromInt(@intFromEnum(kb.Action.chan_mute_1) + i)),
        };
        if (s.rows == .block) for (&opspick.BLOCK_ROWS) |*e| if (e.act) |a| seen.insert(a);
        if (s.rows == .slot) for (&opspick.SLOT_ROWS) |*e| if (e.act) |a| seen.insert(a);
    };
    for (std.enums.values(kb.Action)) |a| switch (a) {
        // two have no key of their own, and ENTER is nearly every page's own
        .screen_left, .screen_right, .jam_all_off => try tt.expect(!seen.contains(a)),
        else => if (!seen.contains(a)) {
            std.debug.print("help: no line names {s}\n", .{@tagName(a)});
            return error.NoLine;
        },
    };

    // SID-Wizard's layout: its whole row, and not one of ours left over
    const sw = try kb.builtin(tt.allocator, .sidwizard);
    const other = try dumpPages(tt.allocator, null, &sw);
    defer tt.allocator.free(other);
    for ([_][]const u8{ "F1        play from start", "F2        continue; SONG: from row", "F3        loop pattern on screen", "F4        stop, silence all notes" }) |l|
        try tt.expect(has(other, l) and !has(all, l));
    try tt.expect(has(all, "F4        next list, stays here") and has(other, "F7        next list, stays here"));
    try tt.expect(!has(all, "F7        next list") and !has(other, "F4        next list"));

    // IT CHANNELS has no key of ours: the two lines stand where a file gives it one
    const wide = try kb.loadSlice(tt.allocator,
        \\.{ .it_chans_more = "alt+up,ctrl+f7", .it_chans_less = "ctrl+f8" }
    );
    const more = try dumpPages(tt.allocator, null, &wide);
    defer tt.allocator.free(more);
    for ([_][]const u8{ "  ^F7       one IT channel more", "  ^F8       one IT channel less" }) |l| {
        try tt.expectEqual(@as(usize, 2), std.mem.count(u8, more, l)); // PATTERN and SONG
        try tt.expect(!has(all, l[12..]));
    }
    // ... and the jump is no layout's key: it stands in every one
    for ([_][]const u8{ all, other, more }) |text| try tt.expectEqual(@as(usize, 5), std.mem.count(u8, text, "  ALT+UP/DN 8 "));

    // what the page itself still answers keeps its line
    const bare = try kb.loadSlice(tt.allocator,
        \\.{ .quit = "none", .mark_clear = "none", .page_pattern = "none", .export_audio = "none", .screen_next = "none", .pattern_next = "none" }
    );
    const left = try dumpPages(tt.allocator, null, &bare);
    defer tt.allocator.free(left);
    for ([_][]const u8{ "  ESC ^C    quit, asks first\n", "  ESC       unmark\n", "  F4        PATTERN │ INSTRUMENTS\n", "  EXPORT WAV   audio file\n", "MIXER FX: SENDS\n" }) |l|
        try tt.expect(has(left, l));
    for ([_][]const u8{ "export audio", "next / previous, 1 track", "other half\n  TAB", "()" }) |l| try tt.expect(!has(left, l));
}

test "XXXIV.5c: `^P` and the help offer the same commands" {
    const kms = try layouts();
    var songs: Songs = undefined;
    try songs.init();
    defer songs.deinit();
    for (&kms) |*km| for (&songs.all) |*st| {
        for (hud.RACK_SEC_ORDER) |sec| {
            if (!st.secShowable(sec)) continue;
            st.rack_sec = sec;
            const text = try tabText(st, km, 5);
            defer tt.allocator.free(text);
            const ops = opspick.State{ .on = listOf(sec) };
            for (0..ops.count()) |i| try expectCommand(text, ops.nth(i).?, km);
        }
        const text = try tabText(st, km, 4);
        defer tt.allocator.free(text);
        const ops = opspick.State{ .it_block = st.module != null };
        for (0..ops.count()) |i| try expectCommand(text, ops.nth(i).?, km);
        try tt.expectEqual(st.module != null, has(text, "BOUNCE TO AUDIO"));
    };
}

fn expectCommand(text: []const u8, e: opspick.Entry, km: *const kb.Keymap) !void {
    var kbuf: [64]u8 = undefined;
    var n: usize = 0;
    Key.add(&kbuf, &n, e.keyLabel(km));
    const key = if (n == 0) "*" else kbuf[0..n];
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        const t = std.mem.trimLeft(u8, l, " ");
        if (std.mem.startsWith(u8, t, key) and std.mem.eql(u8, std.mem.trimLeft(u8, t[key.len..], " "), e.name)) return;
    }
    std.debug.print("help: no line \"{s}  {s}\" in\n{s}\n", .{ key, e.name, text });
    return error.CommandMissing;
}

test "XXXIV.5c: the text of every line says whom it is for, a song's own says nothing" {
    const km = kb.default();
    const all = try dumpPages(tt.allocator, null, &km);
    defer tt.allocator.free(all);
    // the BATTERY's row: two lines, the heading and its key
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, all, '\n');
    while (lines.next()) |l| {
        n += @intFromBool(has(l, "SYNC MARKER") or has(l, "ALT+G"));
        try tt.expect(!std.mem.endsWith(u8, l, " "));
    }
    try tt.expectEqual(@as(usize, 2), n);
    for ([_][]const u8{
        "  F10 ^S    save the module               [SWM] without a .zon\n",
        "SWM SONG                                  [SWM] [CO]\n",
        "  F7        play from row\n",
        "  *         IMPORT ALL...                 S## W##\n",
        "  A         EDIT THE SAMPLE...            P##\n",
        "  *         ONLY IN POPUP\n",
        "I## EDITOR\n",
        "  F2 F4     PATTERN │ INSTRUMENTS\n",
        "MIXER FX: UNITS (TAB x2)\n",
    }) |l| if (!has(all, l)) {
        std.debug.print("help: no line \"{s}\" in\n{s}\n", .{ l, all });
        return error.NoLine;
    };
    var songs: Songs = undefined;
    try songs.init();
    defer songs.deinit();
    for (&songs.all) |*st| {
        const own = try dumpPages(tt.allocator, st, &km);
        defer tt.allocator.free(own);
        try tt.expect(!has(own, "[SWM]") and !has(own, "[IT]") and !has(own, "[DUET]") and !has(own, "[CO]"));
        try tt.expect(!has(own, "KITTY OFF"));
        // INS once for each list the song has
        for (hud.RACK_SEC_ORDER) |sec| {
            var nb: [16]u8 = undefined;
            try tt.expectEqual(st.secShowable(sec), has(own, try std.fmt.bufPrint(&nb, "## INS {s}\n", .{hud.secTag(sec)})));
        }
    }
}
