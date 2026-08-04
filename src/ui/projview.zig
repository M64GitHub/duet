//! Project page — the DUET COCKPIT (M9): name/author/speed/tempo edit
//! through the form kit, NEW/SAVE/SAVE AS/OPEN buttons, the SID rig +
//! file summary below. The first form-kit consumer; main.zig's projNav
//! drives the form and applies the committed values to the session.

const std = @import("std");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const widgets = @import("widgets.zig");
const swmod = @import("../sid/swmod.zig");
const TextCanvas = @import("canvas.zig").TextCanvas;

const X: usize = 3;
const VAL_X: usize = 13;
const NAME_W: usize = widgets.TEXT_MAX; // 26, the IT song-name width
const NUM_W: usize = 4;

pub const Wid = enum(u8) { name, author, new, save, save_as, open, speed, tempo, export_swm, model };

pub const FORM_WIDGETS = [_]widgets.FormWidget{
    .{ .id = @intFromEnum(Wid.name), .kind = .text, .row = 0, .col = 0 },
    .{ .id = @intFromEnum(Wid.author), .kind = .text, .row = 1, .col = 0 },
    .{ .id = @intFromEnum(Wid.new), .kind = .button, .row = 2, .col = 0 },
    .{ .id = @intFromEnum(Wid.save), .kind = .button, .row = 2, .col = 1 },
    .{ .id = @intFromEnum(Wid.save_as), .kind = .button, .row = 2, .col = 2 },
    .{ .id = @intFromEnum(Wid.open), .kind = .button, .row = 2, .col = 3 },
    .{ .id = @intFromEnum(Wid.export_swm), .kind = .button, .row = 2, .col = 4 },
    .{ .id = @intFromEnum(Wid.speed), .kind = .num, .row = 3, .col = 0 },
    .{ .id = @intFromEnum(Wid.tempo), .kind = .num, .row = 3, .col = 1 },
    .{ .id = @intFromEnum(Wid.model), .kind = .button, .row = 3, .col = 2 },
};

/// SWM-only sessions: no IT fields to edit — the cockpit is its
/// button row + the chip switch (same Wid ids, so projNav's handlers
/// serve both).
pub const FORM_WIDGETS_SWM = [_]widgets.FormWidget{
    .{ .id = @intFromEnum(Wid.new), .kind = .button, .row = 0, .col = 0 },
    .{ .id = @intFromEnum(Wid.save), .kind = .button, .row = 0, .col = 1 },
    .{ .id = @intFromEnum(Wid.save_as), .kind = .button, .row = 0, .col = 2 },
    .{ .id = @intFromEnum(Wid.open), .kind = .button, .row = 0, .col = 3 },
    .{ .id = @intFromEnum(Wid.model), .kind = .button, .row = 0, .col = 4 },
};

/// The SWM button's label follows the session shape (main.zig's
/// swmVerb decides the action; these two must agree): a DUET builds a
/// module out of its SD columns, a CO-PLAY session already has one and
/// only needs it written somewhere.
fn swmButtonLabel(st: *const hud.State) []const u8 {
    var has_rig = false;
    for (st.sid_voice_chan) |ch| {
        if (ch != 255) has_rig = true;
    }
    if (st.module != null and has_rig) return "EXPORT SID -> .SWM";
    if (st.swm != null) return "SAVE SWM AS";
    return "EXPORT SID -> .SWM"; // no SID half: inert, says why on press
}

fn focusedWid(st: *const hud.State) ?Wid {
    if (st.proj_form.widgets.len == 0) return null;
    return @enumFromInt(st.proj_form.focused().id);
}

pub fn drawText(c: *TextCanvas, st: *const hud.State) void {
    const w = c.w;
    const h = c.h;
    var buf: [160]u8 = undefined;

    hud.drawHeader(c, st);
    c.putRepeat(0, h - 2, w, '─', theme.sep, theme.bg);

    const m = st.module orelse {
        // SWM-only session: no IT fields to edit, but the cockpit's
        // buttons work — NEW starts a fresh duet, SAVE/SAVE AS wrap
        // the SWM into a .zon project, OPEN goes anywhere
        const fw = focusedWid(st);
        c.putStr(X, 3, "PROJECT", theme.chan_hdr, theme.bg);
        if (st.project) |p| {
            c.putStr(VAL_X, 3, if (p.name.len > 0) p.name else "(unnamed)", theme.text_bright, theme.bg);
        } else {
            c.putStr(VAL_X, 3, "(unsaved session)", theme.text_dim, theme.bg);
        }
        widgets.button(c, VAL_X, 5, "NEW", fw == .new);
        widgets.button(c, VAL_X + 9, 5, "SAVE", fw == .save);
        widgets.button(c, VAL_X + 19, 5, "SAVE AS", fw == .save_as);
        widgets.button(c, VAL_X + 32, 5, "OPEN", fw == .open);
        c.putStr(VAL_X + 42, 5, "MODEL", theme.chan_hdr, theme.bg);
        widgets.button(c, VAL_X + 48, 5, st.sid_model_name, fw == .model);
        c.putStr(X, 7, "SWM session - the SID song owns the chip; no IT half to edit.", theme.text, theme.bg);
        c.putStr(X, 8, "SAVE writes the .swm; SAVE AS picks a new file; NEW = fresh duet.", theme.text_dim, theme.bg);
        drawSwmInfo(c, st, &buf, 10);
        footer(c, st);
        return;
    };

    const fw = focusedWid(st);
    const editing = st.proj_form.editing;

    // ---- the form -----------------------------------------------------
    c.putStr(X, 3, "NAME", theme.chan_hdr, theme.bg);
    const name_val = if (editing and fw == .name) st.proj_form.editText() else m.name;
    widgets.valueChip(c, VAL_X, 3, NAME_W, name_val, fw == .name, editing and fw == .name);

    c.putStr(X, 5, "AUTHOR", theme.chan_hdr, theme.bg);
    const author_val = if (editing and fw == .author) st.proj_form.editText() else st.author;
    widgets.valueChip(c, VAL_X, 5, NAME_W, author_val, fw == .author, editing and fw == .author);

    widgets.button(c, VAL_X, 7, "NEW", fw == .new);
    widgets.button(c, VAL_X + 9, 7, "SAVE", fw == .save);
    widgets.button(c, VAL_X + 19, 7, "SAVE AS", fw == .save_as);
    widgets.button(c, VAL_X + 32, 7, "OPEN", fw == .open);
    // the SWM button says what it DOES in this shape: a duet builds a
    // module from its SD columns, a co-play session already has one
    widgets.button(c, VAL_X + 42, 7, swmButtonLabel(st), fw == .export_swm);

    c.putStr(X, 9, "SPEED", theme.chan_hdr, theme.bg);
    numChip(c, VAL_X, 9, st, .speed, m.speed);
    c.putStr(VAL_X + 9, 9, "TEMPO", theme.chan_hdr, theme.bg);
    numChip(c, VAL_X + 17, 9, st, .tempo, m.tempo);
    // the chip switch: ENTER flips 6581 <-> 8580, live (saved in .zon)
    c.putStr(VAL_X + 26, 9, "MODEL", theme.chan_hdr, theme.bg);
    widgets.button(c, VAL_X + 32, 9, st.sid_model_name, fw == .model);

    // ---- the rig ------------------------------------------------------
    c.putStr(X, 11, "SID RIG", theme.sid_hdr, theme.bg);
    var pos: usize = 0;
    var cbuf: [48]u8 = undefined;
    var voices: usize = 0;
    for (st.sid_voice_chan) |ch| {
        if (ch == 255) continue;
        const seg = std.fmt.bufPrint(cbuf[pos..], "{s}SD{d:0>2}", .{
            if (voices == 0) "" else " ", @as(usize, ch) + 1,
        }) catch break;
        pos += seg.len;
        voices += 1;
    }
    if (voices > 0) {
        c.putStr(VAL_X, 11, cbuf[0..pos], theme.text, theme.bg);
        line(c, VAL_X + pos + 2, 11, &buf, "= voices 1-{d}, {s}", .{ voices, st.sid_model_name });
    } else if (st.swm != null) {
        c.putStr(VAL_X, 11, "(SWM owns the chip - co-play)", theme.text_dim, theme.bg);
    } else {
        c.putStr(VAL_X, 11, "(none - plain IT song)", theme.text_dim, theme.bg);
    }

    c.putRepeat(X, 13, w -| X -| 2, '·', theme.dots, theme.bg);

    // ---- the files ----------------------------------------------------
    c.putStr(X, 14, "IT SONG", theme.ins_col, theme.bg);
    if (st.module_path) |p| {
        line(c, VAL_X, 14, &buf, "{s}{s}", .{ base(p), if (st.dirty) " *" else "" });
    } else {
        line(c, VAL_X, 14, &buf, "(unsaved{s} - SAVE writes .zon + .it)", .{if (st.dirty) " *" else ""});
    }
    line(c, VAL_X + 40, 14, &buf, "{d} patterns  {d} samples  {d} instruments", .{
        m.patterns.len, m.samples.len, m.instruments.len,
    });

    c.putStr(X, 15, "SWI POOL", theme.sid_hdr, theme.bg);
    if (st.sid_files.len > 0) {
        pos = 0;
        var fbuf: [96]u8 = undefined;
        for (st.sid_files, 0..) |f, i| {
            const seg = std.fmt.bufPrint(fbuf[pos..], "{s}S{d:0>2} {s}", .{
                if (i == 0) "" else "  ", i + 1, f,
            }) catch break;
            pos += seg.len;
        }
        c.putStr(VAL_X, 15, fbuf[0..pos], theme.text, theme.bg);
    } else {
        line(c, VAL_X, 15, &buf, "(empty - i/F11 loads .swi/.wav)", .{});
    }

    if (st.swm != null) drawSwmInfo(c, st, &buf, 16);

    c.putStr(X, 17, "PROJECT", theme.chan_hdr, theme.bg);
    if (st.project) |p| {
        c.putStr(VAL_X, 17, if (p.name.len > 0) p.name else "(unnamed)", theme.text_bright, theme.bg);
    } else {
        c.putStr(VAL_X, 17, "(unsaved session)", theme.text_dim, theme.bg);
    }

    footer(c, st);
}

fn numChip(c: *TextCanvas, x: usize, y: usize, st: *const hud.State, which: Wid, val: u8) void {
    const fw = focusedWid(st);
    var nbuf: [8]u8 = undefined;
    const entry = st.proj_form.numEntry();
    const is_focused = fw == which;
    const s = if (is_focused and entry.len > 0)
        entry
    else
        std.fmt.bufPrint(&nbuf, "{d}", .{val}) catch "?";
    widgets.valueChip(c, x, y, NUM_W, s, is_focused, is_focused and entry.len > 0);
}

fn drawSwmInfo(c: *TextCanvas, st: *const hud.State, buf: []u8, y: usize) void {
    const sm = st.swm orelse return;
    c.putStr(X, y, "SWM", theme.sid_hdr, theme.bg);
    const s = std.fmt.bufPrint(buf, "\"{s}\"  {d}x multispeed  {d} patterns  {d} instruments (W##)", .{
        swmod.authorTrim(&sm.header), sm.header.fspeed, sm.patterns.len, sm.instruments.len,
    }) catch return;
    c.putStr(VAL_X, y, s, theme.text, theme.bg);
}

fn footer(c: *TextCanvas, st: *const hud.State) void {
    c.fillRow(c.h - 1, theme.text, theme.header_bg);
    c.putStr(1, c.h - 1, st.keyHint(), theme.text, theme.header_bg);
    const tw = hud.drawTimeChip(c, st);
    const tag = "[project: UP/DN focus  ENTER edit/run  digits type]";
    if (tag.len + 1 + tw < c.w)
        c.putStr(c.w - tag.len - 1 - tw, c.h - 1, tag, theme.text_dim, theme.header_bg);
}

fn base(path: []const u8) []const u8 {
    return std.fs.path.basename(path);
}

fn line(
    c: *TextCanvas,
    x: usize,
    y: usize,
    buf: []u8,
    comptime fmt: []const u8,
    args: anytype,
) void {
    const s = std.fmt.bufPrint(buf, fmt, args) catch return;
    c.putStr(x, y, s, theme.text, theme.bg);
}
