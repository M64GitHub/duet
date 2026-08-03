//! Configurable key layout — the tracker's command keys as data.
//!
//! Like a color theme, the layout is swappable: a small ZON file binds
//! actions to keys, overlaying the built-in default (SID-Wizard
//! transport: F1 play, F2 follow-play, F3 pattern play, F4 stop —
//! m64's home layout). `--keys file.zon` or ~/.config/duetracker/keys.zon
//! loads one; the reload_keys action (default F12) re-reads it live.
//! docs/keymaps/ ships examples (impulse.zon = IT-flavored F5-F8).
//!
//! Deliberately movy-free: main.zig converts movy key events into
//! `InKey` at the boundary, so this file tests in the pure roots.
//! Cursor movement (arrows, PgUp/PgDn, Home/End), the jam piano rows
//! and ESC/Ctrl+C quit stay hardcoded — the keymap covers COMMANDS.
//!
//! Kitty caveat (why defaults carry alternatives like "?,/"): while
//! the kitty protocol is active, shifted text keys report their BASE
//! codepoint — '?' arrives as '/', '+' as '='. Bind both.

const std = @import("std");

pub const Action = enum {
    play_start, // transport: from the top (both songs reset)
    play_resume, // continue from the current position, follow on
    play_pattern, // loop the displayed pattern
    stop, // pause, position kept
    rewind, // stop + rewind to start
    screen_next, // TAB: cycle the screen map's canonical cells
    screen_up, // LSDJ map cursor
    screen_down,
    screen_left,
    screen_right,
    help, // toggle the help popup
    quit,
    grid_cycle, // co-play pattern grid: IT > UNITY > POLY > SWM
    follow_toggle,
    pulse_toggle, // grid pulses: FULL > HALO > CHAR > LINE > PAPER > CLIPPED > OFF
    pattern_next,
    pattern_prev,
    octave_down, // jam base octave
    octave_up,
    jam_all_off, // panic: release all jam voices
    reload_keys, // re-read the key layout file
    open_file, // file dialog (.zon/.it/.swm/.swi/.wav)
    open_instrument, // instrument picker (.swi/.wav into the rack)
    project_save, // write <name>.zon + <name>.it (save-as on first save)
    pattern_length, // the rows popup on the pattern page
};

/// Non-character keys the layout can bind (mirrors the movy KeyTypes
/// main.zig translates; extend both places together).
pub const SpecialKey = enum {
    f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12,
    tab, shift_tab, enter,
    ctrl_up, ctrl_down, ctrl_left, ctrl_right,
};

/// One incoming key, as main.zig hands it over.
pub const InKey = union(enum) {
    char: u8, // printable ASCII (case-sensitive)
    special: SpecialKey,
};

pub const LABEL_MAX = 12;

pub const Keymap = struct {
    name_buf: [24]u8 = @splat(' '),
    name_len: usize = 0,
    chars: [128]?Action = @splat(null),
    specials: std.EnumArray(SpecialKey, ?Action) =
        std.EnumArray(SpecialKey, ?Action).initFill(null),
    /// primary binding text per action, for the help screen
    labels: std.EnumArray(Action, [LABEL_MAX]u8) =
        std.EnumArray(Action, [LABEL_MAX]u8).initFill(@splat(' ')),

    pub fn name(self: *const Keymap) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn label(self: *const Keymap, a: Action) []const u8 {
        const buf = self.labels.getPtrConst(a);
        return std.mem.trimRight(u8, buf, " ");
    }

    pub fn action(self: *const Keymap, k: InKey) ?Action {
        return switch (k) {
            .char => |ch| if (ch < 128) self.chars[ch] else null,
            .special => |s| self.specials.get(s),
        };
    }

    fn setName(self: *Keymap, s: []const u8) void {
        const n = @min(s.len, self.name_buf.len);
        @memcpy(self.name_buf[0..n], s[0..n]);
        self.name_len = n;
    }

    /// Bind an action: comma-separated alternatives ("+,="), "none"
    /// unbinds. The first token becomes the help label.
    fn bind(self: *Keymap, a: Action, spec: []const u8) Error!void {
        // unbind previous keys of this action
        for (&self.chars) |*slot| {
            if (slot.* == a) slot.* = null;
        }
        var it_s = self.specials.iterator();
        while (it_s.next()) |e| {
            if (e.value.* == a) e.value.* = null;
        }
        self.labels.set(a, @splat(' '));
        if (std.mem.eql(u8, spec, "none")) return;

        var first = true;
        var toks = std.mem.splitScalar(u8, spec, ',');
        while (toks.next()) |tok_raw| {
            const tok = std.mem.trim(u8, tok_raw, " ");
            if (tok.len == 0) continue;
            const key = try parseKey(tok);
            switch (key) {
                .char => |ch| self.chars[ch] = a,
                .special => |s| self.specials.set(s, a),
            }
            if (first) {
                first = false;
                var lab: [LABEL_MAX]u8 = @splat(' ');
                const n = @min(tok.len, LABEL_MAX);
                for (tok[0..n], 0..) |ch, i| lab[i] = std.ascii.toUpper(ch);
                self.labels.set(a, lab);
            }
        }
    }
};

pub const Error = error{ BadKeyToken, OutOfMemory };

/// "f1".."f12", "tab", "shift+tab", "enter", "space",
/// "ctrl+up/down/left/right", or a single printable character.
fn parseKey(tok: []const u8) Error!InKey {
    if (tok.len == 1) {
        const ch = tok[0];
        if (ch < 0x20 or ch > 0x7e) return error.BadKeyToken;
        return .{ .char = ch };
    }
    var lower_buf: [16]u8 = undefined;
    if (tok.len > lower_buf.len) return error.BadKeyToken;
    const lower = std.ascii.lowerString(&lower_buf, tok);

    const specials = [_]struct { []const u8, SpecialKey }{
        .{ "f1", .f1 },       .{ "f2", .f2 },
        .{ "f3", .f3 },       .{ "f4", .f4 },
        .{ "f5", .f5 },       .{ "f6", .f6 },
        .{ "f7", .f7 },       .{ "f8", .f8 },
        .{ "f9", .f9 },       .{ "f10", .f10 },
        .{ "f11", .f11 },     .{ "f12", .f12 },
        .{ "tab", .tab },     .{ "shift+tab", .shift_tab },
        .{ "enter", .enter }, .{ "ctrl+up", .ctrl_up },
        .{ "ctrl+down", .ctrl_down }, .{ "ctrl+left", .ctrl_left },
        .{ "ctrl+right", .ctrl_right },
    };
    for (specials) |entry| {
        if (std.mem.eql(u8, lower, entry[0])) return .{ .special = entry[1] };
    }
    if (std.mem.eql(u8, lower, "space")) return .{ .char = ' ' };
    return error.BadKeyToken;
}

/// The built-in layout: SID-Wizard transport, our established view keys.
const DEFAULT_BINDINGS = [_]struct { Action, []const u8 }{
    .{ .play_start, "f1" },
    .{ .play_resume, "f2" },
    .{ .play_pattern, "f3" },
    .{ .stop, "f4" },
    .{ .rewind, "s" },
    .{ .screen_next, "tab" },
    .{ .screen_up, "ctrl+up" },
    .{ .screen_down, "ctrl+down" },
    .{ .screen_left, "ctrl+left" },
    .{ .screen_right, "ctrl+right" },
    .{ .help, "?,/" }, // kitty reports '?' as its base key '/'
    .{ .quit, "q" },
    .{ .grid_cycle, "v" },
    .{ .follow_toggle, "f" },
    .{ .pulse_toggle, "g" },
    .{ .pattern_next, "+,=" },
    .{ .pattern_prev, "-,_" },
    .{ .octave_down, "[,{" },
    .{ .octave_up, "],}" },
    .{ .jam_all_off, "enter" },
    .{ .reload_keys, "f12" },
    // 'o' is a jam piano key on the instruments screen (piano wins
    // there) — F9 opens everywhere, IT tradition approves
    .{ .open_file, "o,f9" },
    // same shadow story: 'i' is jam piano on the instruments screen,
    // F11 works everywhere (F10 = save, IT's muscle memory)
    .{ .open_instrument, "i,f11" },
    .{ .project_save, "f10" },
    .{ .pattern_length, "l" },
};

pub fn default() Keymap {
    var km = Keymap{};
    km.setName("sidwizard");
    for (DEFAULT_BINDINGS) |b| {
        km.bind(b[0], b[1]) catch unreachable; // defaults must parse
    }
    return km;
}

/// One-line description per action (help screen).
pub fn describe(a: Action) []const u8 {
    return switch (a) {
        .play_start => "play from start",
        .play_resume => "play from current pos",
        .play_pattern => "play pattern (loops)",
        .stop => "stop (position kept)",
        .rewind => "stop + rewind",
        .screen_next => "next screen",
        .screen_up => "screen map up",
        .screen_down => "screen map down",
        .screen_left => "screen map left",
        .screen_right => "screen map right",
        .help => "this help",
        .quit => "quit",
        .grid_cycle => "grid IT>UNITY>POLY>SWM",
        .follow_toggle => "follow on/off",
        .pulse_toggle => "FUL>HAL>CHR>LIN>PAP>CLP>OFF",
        .pattern_next => "next pattern",
        .pattern_prev => "prev pattern",
        .octave_down => "octave down",
        .octave_up => "octave up",
        .jam_all_off => "all notes off",
        .reload_keys => "reload key file",
        .open_file => "open file dialog",
        .open_instrument => "load instrument",
        .project_save => "save project (.zon+.it)",
        .pattern_length => "pattern length (rows)",
    };
}

// ---------------------------------------------------------------- loading

/// On-disk shape: every field optional, names = action names.
const Raw = struct {
    name: ?[]const u8 = null,
    play_start: ?[]const u8 = null,
    play_resume: ?[]const u8 = null,
    play_pattern: ?[]const u8 = null,
    stop: ?[]const u8 = null,
    rewind: ?[]const u8 = null,
    screen_next: ?[]const u8 = null,
    screen_up: ?[]const u8 = null,
    screen_down: ?[]const u8 = null,
    screen_left: ?[]const u8 = null,
    screen_right: ?[]const u8 = null,
    help: ?[]const u8 = null,
    quit: ?[]const u8 = null,
    grid_cycle: ?[]const u8 = null,
    follow_toggle: ?[]const u8 = null,
    pulse_toggle: ?[]const u8 = null,
    pattern_next: ?[]const u8 = null,
    pattern_prev: ?[]const u8 = null,
    octave_down: ?[]const u8 = null,
    octave_up: ?[]const u8 = null,
    jam_all_off: ?[]const u8 = null,
    reload_keys: ?[]const u8 = null,
    open_file: ?[]const u8 = null,
    open_instrument: ?[]const u8 = null,
    project_save: ?[]const u8 = null,
    pattern_length: ?[]const u8 = null,
};

pub const LoadError = error{ KeymapParse, BadKeyToken, OutOfMemory };

/// Parse a layout from ZON text and overlay it on the built-in default.
pub fn loadSlice(gpa: std.mem.Allocator, src: [:0]const u8) LoadError!Keymap {
    var diag: std.zon.parse.Diagnostics = .{};
    defer diag.deinit(gpa);
    // Raw crossed std.zon's default comptime budget at 23 fields
    @setEvalBranchQuota(5000);
    const raw = std.zon.parse.fromSlice(Raw, gpa, src, &diag, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => {
                std.debug.print("keymap: {f}\n", .{diag});
                return error.KeymapParse;
            },
        };
    defer std.zon.parse.free(gpa, raw);

    var km = default();
    if (raw.name) |n| km.setName(n);
    inline for (@typeInfo(Raw).@"struct".fields) |field| {
        if (comptime std.mem.eql(u8, field.name, "name")) continue;
        if (@field(raw, field.name)) |spec| {
            const a = @field(Action, field.name);
            km.bind(a, spec) catch |err| {
                std.debug.print("keymap: bad key for .{s}: \"{s}\"\n", .{ field.name, spec });
                return err;
            };
        }
    }
    return km;
}

pub fn loadFile(gpa: std.mem.Allocator, path: []const u8) LoadError!Keymap {
    const src = std.fs.cwd().readFileAllocOptions(
        gpa,
        path,
        1 << 16,
        null,
        .of(u8),
        0,
    ) catch return error.KeymapParse;
    defer gpa.free(src);
    return loadSlice(gpa, src);
}

// ------------------------------------------------------------------ tests

test "default layout: SID-Wizard transport on F1-F4" {
    const km = default();
    try std.testing.expectEqual(Action.play_start, km.action(.{ .special = .f1 }).?);
    try std.testing.expectEqual(Action.play_resume, km.action(.{ .special = .f2 }).?);
    try std.testing.expectEqual(Action.play_pattern, km.action(.{ .special = .f3 }).?);
    try std.testing.expectEqual(Action.stop, km.action(.{ .special = .f4 }).?);
    try std.testing.expectEqual(Action.screen_up, km.action(.{ .special = .ctrl_up }).?);
    try std.testing.expectEqual(Action.help, km.action(.{ .char = '?' }).?);
    try std.testing.expectEqual(Action.help, km.action(.{ .char = '/' }).?);
    try std.testing.expectEqual(Action.pattern_next, km.action(.{ .char = '=' }).?);
    // SPACE is deliberately unmapped (m64: freed for the editor)
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .char = ' ' }));
    try std.testing.expectEqual(Action.open_instrument, km.action(.{ .char = 'i' }).?);
    try std.testing.expectEqual(Action.open_instrument, km.action(.{ .special = .f11 }).?);
    // F10 = save, the IT muscle memory (decided with the save path)
    try std.testing.expectEqual(Action.project_save, km.action(.{ .special = .f10 }).?);
    try std.testing.expectEqualStrings("F1", km.label(.play_start));
    try std.testing.expectEqualStrings("sidwizard", km.name());
}

test "zon overlay rebinds, unbinds, and renames" {
    const gpa = std.testing.allocator;
    const km = try loadSlice(gpa,
        \\.{
        \\    .name = "impulse",
        \\    .play_start = "f5",
        \\    .play_pattern = "f6",
        \\    .play_resume = "f7",
        \\    .stop = "f8",
        \\    .rewind = "none",
        \\}
    );
    try std.testing.expectEqualStrings("impulse", km.name());
    try std.testing.expectEqual(Action.play_start, km.action(.{ .special = .f5 }).?);
    try std.testing.expectEqual(Action.stop, km.action(.{ .special = .f8 }).?);
    // the old F1 binding is gone (rebind removes previous keys)
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .special = .f1 }));
    // unbound action
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .char = 's' }));
    try std.testing.expectEqualStrings("", km.label(.rewind));
    // untouched defaults survive the overlay
    try std.testing.expectEqual(Action.help, km.action(.{ .char = '?' }).?);
    try std.testing.expectEqualStrings("F5", km.label(.play_start));
}

test "bad key tokens are rejected loudly" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.BadKeyToken, loadSlice(gpa,
        \\.{ .stop = "hyper+q" }
    ));
    try std.testing.expectError(error.KeymapParse, loadSlice(gpa,
        \\.{ .not_an_action = "f1" }
    ));
}

test "space token and alternatives parse" {
    var km = default();
    try km.bind(.play_resume, "space");
    try std.testing.expectEqual(Action.play_resume, km.action(.{ .char = ' ' }).?);
    try km.bind(.help, "h,H");
    try std.testing.expectEqual(Action.help, km.action(.{ .char = 'H' }).?);
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .char = '?' }));
}
