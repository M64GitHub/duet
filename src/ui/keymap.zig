//! Configurable key layout — the tracker's command keys as data.
//!
//! Like a color theme, the layout is swappable: a small ZON file binds
//! actions to keys, overlaying the built-in default (Impulse Tracker
//! transport: F5 play, F6 pattern, F7 from-position, F8 stop; F1 help;
//! ;/' select the jam instrument — the editor-era home layout, chosen
//! because IT's commands live on the PIANO GAP KEYS and F-row, leaving
//! the letter rows to the notes). `--keys file.zon` or
//! ~/.config/duet/keys.zon loads one; the reload_keys action
//! (default F12) re-reads it live. docs/keymaps/ ships examples
//! (sidwizard.zon = F1-F4 transport, m64's old home).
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
    screen_next, // TAB: to the PATTERN (standing on it: flip to INS)
    screen_prev, // SHIFT+TAB: to the INSTRUMENTS (standing on it: flip)
    screen_up, // the screen LIST, walked vertically
    screen_down,
    screen_left, // unbound by default (session 20: nothing moves
    screen_right, // sideways) — bound, they mean up/down
    help, // toggle the help popup
    quit,
    /// F2 — GO TO THE PATTERN EDITOR, Impulse Tracker's own key (m64,
    /// s62: *"I want to be more IT muscle memory compliant"*). It is a
    /// JUMP, not a toggle: standing on the pattern page it stays there,
    /// where TAB would flip you to the instruments.
    page_pattern,
    grid_cycle, // co-play pattern grid: IT > UNITY > POLY > SWM
    split_toggle, // pin the SD block to the right edge (session 17)
    col_view, // channel width: FULL > NOTE+INS > NOTE (session 19)
    follow_toggle,
    pulse_toggle, // grid pulses: FULL > HALO > CHAR > LINE > PAPER > CLIPPED > OFF
    pattern_next,
    pattern_prev,
    /// ... the same walk, PATTERN HOP patterns at a time (the CH-HOP's
    /// twin, and saved with the project for the same reason).
    pattern_hop_next,
    pattern_hop_prev,
    /// GO TO PATTERN: type a number, land on it. What a hundred-pattern
    /// song needs and a browse key cannot give it.
    goto_pattern,
    octave_down, // jam base octave
    octave_up,
    ins_prev, // select previous jam/entry instrument (IT: ; or <)
    ins_next, // select next jam/entry instrument (IT: ' or >)
    jam_toggle, // pattern page: EDIT <-> JAM (the SW-flavored deviation)
    jam_all_off, // panic: release all jam voices
    reload_keys, // re-read the key layout file
    open_file, // file dialog (.zon/.it/.swm/.swi/.wav)
    open_instrument, // instrument picker (.swi/.wav into the rack)
    project_save, // write <name>.zon + <name>.it (save-as on first save)
    project_new, // fresh untitled duet (press-twice confirm when dirty)
    pattern_length, // the rows popup on the pattern page
    undo, // step back in THIS target's history (session 23)
    redo, // ... and forward again
    undo_list, // the history popup for the target under the cursor
    /// MUTE the cursor's channel (M17): the SAVED fact — chan_pan bit 7,
    /// all 64 channels, so an SD channel is that chip:voice. IT's own
    /// Alt+F9; ^M is the kitty-only twin (legacy Ctrl+M IS Enter).
    chan_mute,
    /// SOLO the cursor's channel: a GLANCE — a performance mask over
    /// the mutes, never saved, never dirties. IT's own Alt+F10.
    chan_solo,
    /// THE BOUNCE (M18): the export popup, from any page. ^E is on
    /// GOTCHAS' free cross-terminal list — it works on legacy too.
    export_audio,
    /// Bounce the SELECTED P## sample as a .wav at its own c5speed
    /// (I.4d, the editor-road rider). ^B — the other free chord.
    export_sample,
    /// THE ZONE JUMP (IX.4, m64): the cursor teleports between the
    /// halves of the grid — IT columns / SID columns, and on the mixer
    /// the third one, the output section. Alt+Left/Right, and it WRAPS
    /// (his ruling; TAB's rack cycle is the precedent). SPLIT keeps the
    /// far side VISIBLE; this is what makes it REACHABLE.
    zone_prev,
    zone_next,
    /// IT CHANNELS ± 1 from the pattern page (IX.3) — the same knob the
    /// project screen carries, on the screen where you notice you want
    /// it. Alt+Up/Down, matching the zone jump's axis-for-axis logic.
    it_chans_more,
    it_chans_less,
};

/// Non-character keys the layout can bind (mirrors the movy KeyTypes
/// main.zig translates; extend both places together).
pub const SpecialKey = enum {
    f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12,
    // the Alt row (M17: movy carries alt on F-keys since s29) — kitty
    // and xterm both speak CSI num;mods~, so these are not kitty-only
    alt_f1, alt_f2, alt_f3, alt_f4, alt_f5, alt_f6,
    alt_f7, alt_f8, alt_f9, alt_f10, alt_f11, alt_f12,
    tab, shift_tab, enter,
    ctrl_up, ctrl_down, ctrl_left, ctrl_right,
    // the ALT arrows (IX.2) — movy had been throwing the flag away on
    // this whole family, so Alt+Up used to arrive as a bare Up
    alt_up, alt_down, alt_left, alt_right,
};

/// One incoming key, as main.zig hands it over.
pub const InKey = union(enum) {
    char: u8, // printable ASCII (case-sensitive)
    ctrl: u8, // Ctrl+letter, lowercase 'a'..'z'
    special: SpecialKey,
};

pub const LABEL_MAX = 12;
pub const LABEL_ALL_MAX = 20;

pub const Keymap = struct {
    name_buf: [24]u8 = @splat(' '),
    name_len: usize = 0,
    chars: [128]?Action = @splat(null),
    /// Ctrl+PRINTABLE, indexed by `ch - 0x20`. Letters were the whole
    /// space until session 24 wanted Ctrl+'-' and Ctrl+'=' for the
    /// pattern hop — the ctrl twins of the two keys that already browse
    /// patterns, which is the only pair that reads as "the same walk,
    /// bigger stride". Widening the table costs 70 bytes and opens the
    /// punctuation space for every future binding.
    ctrls: [96]?Action = @splat(null),
    specials: std.EnumArray(SpecialKey, ?Action) =
        std.EnumArray(SpecialKey, ?Action).initFill(null),
    /// primary binding text per action (footer hints: the FIRST key)
    labels: std.EnumArray(Action, [LABEL_MAX]u8) =
        std.EnumArray(Action, [LABEL_MAX]u8).initFill(@splat(' ')),
    /// EVERY binding per action, "F10 ^S" style (the help popup —
    /// m64's catch: the alternatives were invisible)
    labels_all: std.EnumArray(Action, [LABEL_ALL_MAX]u8) =
        std.EnumArray(Action, [LABEL_ALL_MAX]u8).initFill(@splat(' ')),

    pub fn name(self: *const Keymap) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn label(self: *const Keymap, a: Action) []const u8 {
        const buf = self.labels.getPtrConst(a);
        return std.mem.trimRight(u8, buf, " ");
    }

    pub fn labelAll(self: *const Keymap, a: Action) []const u8 {
        const buf = self.labels_all.getPtrConst(a);
        return std.mem.trimRight(u8, buf, " ");
    }

    pub fn action(self: *const Keymap, k: InKey) ?Action {
        return switch (k) {
            .char => |ch| if (ch < 128) self.chars[ch] else null,
            .ctrl => |ch| if (ch >= 0x20 and ch < 0x7f) self.ctrls[ch - 0x20] else null,
            .special => |s| self.specials.get(s),
        };
    }

    fn setName(self: *Keymap, s: []const u8) void {
        const n = @min(s.len, self.name_buf.len);
        @memcpy(self.name_buf[0..n], s[0..n]);
        self.name_len = n;
    }

    /// Bind an action: comma-separated alternatives ("+,="), "none"
    /// unbinds. The first token becomes the footer label; ALL tokens
    /// build the help label ("ctrl+x" renders as "^X").
    fn bind(self: *Keymap, a: Action, spec: []const u8) Error!void {
        // unbind previous keys of this action
        for (&self.chars) |*slot| {
            if (slot.* == a) slot.* = null;
        }
        for (&self.ctrls) |*slot| {
            if (slot.* == a) slot.* = null;
        }
        var it_s = self.specials.iterator();
        while (it_s.next()) |e| {
            if (e.value.* == a) e.value.* = null;
        }
        self.labels.set(a, @splat(' '));
        self.labels_all.set(a, @splat(' '));
        if (std.mem.eql(u8, spec, "none")) return;

        var first = true;
        var all: [LABEL_ALL_MAX]u8 = @splat(' ');
        var all_n: usize = 0;
        var toks = std.mem.splitScalar(u8, spec, ',');
        while (toks.next()) |tok_raw| {
            const tok = std.mem.trim(u8, tok_raw, " ");
            if (tok.len == 0) continue;
            const key = try parseKey(tok);
            switch (key) {
                .char => |ch| self.chars[ch] = a,
                .ctrl => |ch| if (ch >= 0x20 and ch < 0x7f) {
                    self.ctrls[ch - 0x20] = a;
                },
                .special => |s| self.specials.set(s, a),
            }
            var pretty_buf: [LABEL_MAX]u8 = undefined;
            const pretty = prettyToken(tok, key, &pretty_buf);
            if (first) {
                first = false;
                var lab: [LABEL_MAX]u8 = @splat(' ');
                const n = @min(pretty.len, LABEL_MAX);
                @memcpy(lab[0..n], pretty[0..n]);
                self.labels.set(a, lab);
            }
            if (all_n + pretty.len + @intFromBool(all_n > 0) <= LABEL_ALL_MAX) {
                if (all_n > 0) all_n += 1; // the joining space
                @memcpy(all[all_n .. all_n + pretty.len], pretty);
                all_n += pretty.len;
            }
        }
        self.labels_all.set(a, all);
    }
};

/// Display form of one key token: uppercased; "ctrl+x" tightens to "^X".
fn prettyToken(tok: []const u8, key: InKey, buf: *[LABEL_MAX]u8) []const u8 {
    if (key == .ctrl) {
        buf[0] = '^';
        buf[1] = std.ascii.toUpper(key.ctrl);
        return buf[0..2];
    }
    const n = @min(tok.len, LABEL_MAX);
    for (tok[0..n], 0..) |ch, i| buf[i] = std.ascii.toUpper(ch);
    return buf[0..n];
}

pub const Error = error{ BadKeyToken, OutOfMemory };

/// "f1".."f12", "tab", "shift+tab", "enter", "space",
/// "ctrl+up/down/left/right", "ctrl+a".."ctrl+z", or a single
/// printable character.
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
        .{ "alt+f1", .alt_f1 },   .{ "alt+f2", .alt_f2 },
        .{ "alt+f3", .alt_f3 },   .{ "alt+f4", .alt_f4 },
        .{ "alt+f5", .alt_f5 },   .{ "alt+f6", .alt_f6 },
        .{ "alt+f7", .alt_f7 },   .{ "alt+f8", .alt_f8 },
        .{ "alt+f9", .alt_f9 },   .{ "alt+f10", .alt_f10 },
        .{ "alt+f11", .alt_f11 }, .{ "alt+f12", .alt_f12 },
        .{ "tab", .tab },     .{ "shift+tab", .shift_tab },
        .{ "enter", .enter }, .{ "ctrl+up", .ctrl_up },
        .{ "ctrl+down", .ctrl_down }, .{ "ctrl+left", .ctrl_left },
        .{ "ctrl+right", .ctrl_right },
        .{ "alt+up", .alt_up },       .{ "alt+down", .alt_down },
        .{ "alt+left", .alt_left },   .{ "alt+right", .alt_right },
    };
    for (specials) |entry| {
        if (std.mem.eql(u8, lower, entry[0])) return .{ .special = entry[1] };
    }
    if (std.mem.eql(u8, lower, "space")) return .{ .char = ' ' };
    // "ctrl+x" for one PRINTABLE character (the arrow forms matched
    // above). ^c/^h/^i/^j arrive as their legacy keys, so they cannot
    // bind here. ^m CAN bind since M17 (the mute key, IT's own) but is
    // kitty-only by physics: legacy Ctrl+M IS the Enter byte 0x0D, so
    // on a legacy terminal the binding simply never fires and Enter
    // stays Enter — which is why the default pairs it with alt+f9.
    // Punctuation only reaches us from a kitty-protocol terminal —
    // legacy input has no encoding for most of it — which is the same
    // deal Shift+SPACE already has.
    if (lower.len == 6 and std.mem.startsWith(u8, lower, "ctrl+")) {
        // the token was lowercased, so take the ORIGINAL byte: ctrl++
        // and ctrl+_ must stay distinct from ctrl+= and ctrl+-
        const ch = tok[5];
        if (ch >= 0x20 and ch < 0x7f and
            ch != 'c' and ch != 'h' and ch != 'i' and ch != 'j' and
            ch != 'C' and ch != 'H' and ch != 'I' and ch != 'J')
        {
            return .{ .ctrl = std.ascii.toLower(ch) };
        }
    }
    return error.BadKeyToken;
}

/// The built-in layout: Impulse Tracker transport + instrument select,
/// our established view keys elsewhere.
const DEFAULT_BINDINGS = [_]struct { Action, []const u8 }{
    .{ .play_start, "f5" }, // IT: F5 = play song
    .{ .play_pattern, "f6" }, // IT: F6 = play pattern
    // IT: F7 = play from mark/position. On the SONG screen the mark is
    // the selected order, which is what "from here" means while you are
    // arranging — the same verb, read on the screen you are on.
    .{ .play_resume, "f7" },
    .{ .stop, "f8" }, // IT: F8 = stop
    .{ .rewind, "ctrl+r" },
    // THE PAIR (m64, session 20): TAB goes to the NOTES, SHIFT+TAB to
    // the SOUNDS, and from either one they flip. Everything else is
    // the vertical list on Ctrl+Up/Down — nothing moves sideways, so
    // Ctrl+Left/Right belong to the pattern grid's channel hop on the
    // one page that has columns, and to nothing at all elsewhere.
    .{ .screen_next, "tab" },
    .{ .screen_prev, "shift+tab" },
    .{ .screen_up, "ctrl+up" },
    .{ .screen_down, "ctrl+down" },
    .{ .screen_left, "none" },
    .{ .screen_right, "none" },
    // kitty reports '?' as its base key '/'; F1 = IT's help key,
    // freed by the transport's move to F5-F8
    .{ .help, "?,/,f1" },
    .{ .quit, "q" },
    // f/v/g/s belong to the PIANO and the hex fields (m64, session
    // 12): the letter rows type, commands live on F-keys and ctrl
    // chords. sidwizard.zon restores the old letter home.
    // IT: F2 = the pattern editor. It took F2 back from the grid cycle
    // in s62, which moved to ^V — "V for VIEW", and a ctrl chord is
    // where the other view switches already live (^W width, ^F follow).
    .{ .page_pattern, "f2" },
    .{ .grid_cycle, "ctrl+v" },
    // SPLIT is a TOGGLE, not a member of the grid cycle: pinning
    // is orthogonal to IT/UNITY/POLY/SWM, so folding it in would
    // multiply four states into eight. F4 sits beside F3's pulses —
    // the "how the grid looks" cluster, which lost F2 to the editor.
    .{ .split_toggle, "f4" },
    // ^W = WIDTH: how much of each channel is drawn. Its own key
    // because it is orthogonal to the grid cycle and to SPLIT —
    // folding three widths into F2's four grids would make twelve
    // stops on one key (the reasoning that kept SPLIT off it too).
    .{ .col_view, "ctrl+w" },
    .{ .follow_toggle, "ctrl+f" },
    .{ .pulse_toggle, "f3" },
    .{ .pattern_next, "+,=" }, // IT: +/- browse patterns
    .{ .pattern_prev, "-,_" },
    // the CTRL twins of the same two keys hop PATTERN HOP at a time —
    // the pattern list's version of Ctrl+Left/Right's channel hop, and
    // the reason `parseKey` takes ctrl+PUNCTUATION and not just letters
    .{ .pattern_hop_next, "ctrl+=,ctrl++" },
    .{ .pattern_hop_prev, "ctrl+-,ctrl+_" },
    .{ .goto_pattern, "ctrl+g" },
    .{ .octave_down, "[,{" },
    .{ .octave_up, "],}" },
    // IT's instrument select on the pattern editor — ;/' are the
    // unshifted (kitty-safe) twins of </>, and piano gap keys
    .{ .ins_prev, ";,<" },
    .{ .ins_next, "',>" },
    // the one deliberate IT deviation (m64): SPACE toggles EDIT/JAM
    // on the pattern page (IT's SPACE = write-mask; our mask spirit
    // lives in SHIFT+arrows' last-note insert)
    .{ .jam_toggle, "space" },
    .{ .jam_all_off, "enter" },
    .{ .reload_keys, "f12" },
    // 'o' is a jam piano key on the instruments screen (piano wins
    // there) — F9 opens everywhere, straight IT tradition
    .{ .open_file, "o,f9,ctrl+o" },
    // same shadow story: 'i' is jam piano on the instruments screen,
    // F11 works everywhere (F10 = save, IT's muscle memory)
    .{ .open_instrument, "i,f11" },
    .{ .project_save, "f10,ctrl+s" },
    .{ .project_new, "ctrl+n" },
    .{ .pattern_length, "l" },
    // UNDO (session 23). ^Z/^Y are the layout everyone already has in
    // their hands, and both are free here; movy disables ISIG, so ^Z
    // arrives as a key and not as a suspend. ^U opens the history —
    // 'u' itself is a piano gap key on the instruments page.
    .{ .undo, "ctrl+z" },
    .{ .redo, "ctrl+y" },
    .{ .undo_list, "ctrl+u" },
    // MUTE/SOLO (M17): IT's own Alt+F9/F10. ^M is the kitty-only twin
    // (legacy Ctrl+M IS Enter — the binding never fires there).
    .{ .chan_mute, "ctrl+m,alt+f9" },
    .{ .chan_solo, "alt+f10" },
    .{ .export_audio, "ctrl+e" },
    .{ .export_sample, "ctrl+b" },
    // THE ALT ARROWS (IX.3/IX.4). One axis each and both about the same
    // thing — how much of the grid you are looking at, and which half of
    // it you are standing in.
    .{ .zone_prev, "alt+left" },
    .{ .zone_next, "alt+right" },
    .{ .it_chans_more, "alt+up" },
    .{ .it_chans_less, "alt+down" },
};

pub fn default() Keymap {
    var km = Keymap{};
    km.setName("impulse");
    for (DEFAULT_BINDINGS) |b| {
        km.bind(b[0], b[1]) catch unreachable; // defaults must parse
    }
    return km;
}

/// One-line description per action (help screen).
pub fn describe(a: Action) []const u8 {
    return switch (a) {
        .play_start => "play from start",
        .play_resume => "resume / SONG: play from the selected order",
        .play_pattern => "play pattern (loops)",
        .stop => "stop (position kept)",
        .rewind => "stop + rewind",
        .screen_next => "PATTERN / flip",
        .screen_prev => "INSTRUMENTS/flip",
        .screen_up => "screen list up",
        .screen_down => "screen list down",
        .screen_left => "screen list up (alias)",
        .screen_right => "screen list down (alias)",
        .help => "this help",
        .quit => "quit",
        .page_pattern => "go to the PATTERN editor",
        .grid_cycle => "grid IT>UNITY>POLY>SWM",
        .split_toggle => "SPLIT: pin SID columns",
        .col_view => "channel width (3 looks)",
        .follow_toggle => "follow on/off",
        .pulse_toggle => "grid pulse (7 looks)",
        .pattern_next => "next pattern",
        .pattern_prev => "prev pattern",
        .octave_down => "octave down",
        .octave_up => "octave up",
        .ins_prev => "prev instrument",
        .ins_next => "next instrument",
        .jam_toggle => "EDIT <-> JAM",
        .jam_all_off => "all notes off",
        .reload_keys => "reload key file",
        .open_file => "open file dialog",
        .open_instrument => "load instrument",
        .project_save => "save project (.zon+.it)",
        .project_new => "new project (asks twice)",
        .pattern_hop_next => "next, PATTERN HOP",
        .pattern_hop_prev => "prev, PATTERN HOP",
        .goto_pattern => "GO TO pattern (type it)",
        .pattern_length => "pattern length (rows)",
        .undo => "undo (this target)",
        .redo => "redo (this target)",
        .undo_list => "undo history popup",
        .chan_mute => "MUTE channel (saved)",
        .chan_solo => "SOLO channel (glance)",
        .export_audio => "EXPORT AUDIO (bounce)",
        .export_sample => "export P## as WAV",
        // the ZONES are named by the PAGE (the grid's two halves, the
        // console's three sections), so the describe stays neutral and
        // each help page adds the nouns on the line below it
        .zone_prev => "jump to the PREV zone",
        .zone_next => "jump to the NEXT zone",
        .it_chans_more => "IT CHANNELS +1",
        .it_chans_less => "IT CHANNELS -1",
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
    screen_prev: ?[]const u8 = null,
    screen_up: ?[]const u8 = null,
    screen_down: ?[]const u8 = null,
    screen_left: ?[]const u8 = null,
    screen_right: ?[]const u8 = null,
    help: ?[]const u8 = null,
    quit: ?[]const u8 = null,
    page_pattern: ?[]const u8 = null,
    grid_cycle: ?[]const u8 = null,
    split_toggle: ?[]const u8 = null,
    col_view: ?[]const u8 = null,
    follow_toggle: ?[]const u8 = null,
    pulse_toggle: ?[]const u8 = null,
    pattern_next: ?[]const u8 = null,
    pattern_prev: ?[]const u8 = null,
    octave_down: ?[]const u8 = null,
    octave_up: ?[]const u8 = null,
    ins_prev: ?[]const u8 = null,
    ins_next: ?[]const u8 = null,
    jam_toggle: ?[]const u8 = null,
    jam_all_off: ?[]const u8 = null,
    reload_keys: ?[]const u8 = null,
    open_file: ?[]const u8 = null,
    open_instrument: ?[]const u8 = null,
    project_save: ?[]const u8 = null,
    project_new: ?[]const u8 = null,
    pattern_length: ?[]const u8 = null,
    pattern_hop_next: ?[]const u8 = null,
    pattern_hop_prev: ?[]const u8 = null,
    goto_pattern: ?[]const u8 = null,
    undo: ?[]const u8 = null,
    redo: ?[]const u8 = null,
    undo_list: ?[]const u8 = null,
    chan_mute: ?[]const u8 = null,
    chan_solo: ?[]const u8 = null,
    export_audio: ?[]const u8 = null,
    export_sample: ?[]const u8 = null,
};

pub const LoadError = error{ KeymapParse, BadKeyToken, OutOfMemory };

/// Parse a layout from ZON text and overlay it on the built-in default.
pub fn loadSlice(gpa: std.mem.Allocator, src: [:0]const u8) LoadError!Keymap {
    var diag: std.zon.parse.Diagnostics = .{};
    defer diag.deinit(gpa);
    // Raw crossed std.zon's default comptime budget at 23 fields
    @setEvalBranchQuota(8000);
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

test "default layout: Impulse Tracker transport on F5-F8" {
    const km = default();
    try std.testing.expectEqual(Action.play_start, km.action(.{ .special = .f5 }).?);
    try std.testing.expectEqual(Action.play_pattern, km.action(.{ .special = .f6 }).?);
    try std.testing.expectEqual(Action.play_resume, km.action(.{ .special = .f7 }).?);
    try std.testing.expectEqual(Action.stop, km.action(.{ .special = .f8 }).?);
    try std.testing.expectEqual(Action.screen_up, km.action(.{ .special = .ctrl_up }).?);
    // the screen list is walked VERTICALLY and only vertically
    // (session 20): ctrl+left/right belong to the pattern grid's
    // channel hop, so the default layout leaves them free
    try std.testing.expectEqual(Action.screen_down, km.action(.{ .special = .ctrl_down }).?);
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .special = .ctrl_left }));
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .special = .ctrl_right }));
    // TAB/SHIFT+TAB are the two shortcuts into the work rung
    try std.testing.expectEqual(Action.screen_next, km.action(.{ .special = .tab }).?);
    try std.testing.expectEqual(Action.screen_prev, km.action(.{ .special = .shift_tab }).?);
    // F1 = IT's help key, plus the ?// pair (kitty base-key story)
    try std.testing.expectEqual(Action.help, km.action(.{ .special = .f1 }).?);
    try std.testing.expectEqual(Action.help, km.action(.{ .char = '?' }).?);
    try std.testing.expectEqual(Action.help, km.action(.{ .char = '/' }).?);
    try std.testing.expectEqual(Action.pattern_next, km.action(.{ .char = '=' }).?);
    // IT instrument select: ;/' with their shifted twins </>
    try std.testing.expectEqual(Action.ins_prev, km.action(.{ .char = ';' }).?);
    try std.testing.expectEqual(Action.ins_prev, km.action(.{ .char = '<' }).?);
    try std.testing.expectEqual(Action.ins_next, km.action(.{ .char = '\'' }).?);
    try std.testing.expectEqual(Action.ins_next, km.action(.{ .char = '>' }).?);
    // SPACE = the editor's EDIT/JAM toggle (the reserved key, claimed)
    try std.testing.expectEqual(Action.jam_toggle, km.action(.{ .char = ' ' }).?);
    try std.testing.expectEqualStrings("SPACE", km.label(.jam_toggle));
    try std.testing.expectEqual(Action.open_instrument, km.action(.{ .char = 'i' }).?);
    try std.testing.expectEqual(Action.open_instrument, km.action(.{ .special = .f11 }).?);
    // F9/F10 = load/save, the IT muscle memory — plus the ctrl chords
    try std.testing.expectEqual(Action.open_file, km.action(.{ .special = .f9 }).?);
    try std.testing.expectEqual(Action.project_save, km.action(.{ .special = .f10 }).?);
    try std.testing.expectEqual(Action.project_save, km.action(.{ .ctrl = 's' }).?);
    try std.testing.expectEqual(Action.open_file, km.action(.{ .ctrl = 'o' }).?);
    try std.testing.expectEqual(Action.project_new, km.action(.{ .ctrl = 'n' }).?);
    try std.testing.expectEqual(Action.follow_toggle, km.action(.{ .ctrl = 'f' }).?);
    try std.testing.expectEqual(Action.rewind, km.action(.{ .ctrl = 'r' }).?);
    // UNDO on the layout everyone already has in their hands
    try std.testing.expectEqual(Action.undo, km.action(.{ .ctrl = 'z' }).?);
    try std.testing.expectEqual(Action.redo, km.action(.{ .ctrl = 'y' }).?);
    try std.testing.expectEqual(Action.undo_list, km.action(.{ .ctrl = 'u' }).?);
    try std.testing.expectEqualStrings("^Z", km.label(.undo));
    // f/v/g/s are the piano's and the hex fields' (m64, session 12)
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .char = 'f' }));
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .char = 'v' }));
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .char = 'g' }));
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .char = 's' }));
    // labels: footer keeps the first key, help shows them ALL
    try std.testing.expectEqualStrings("F5", km.label(.play_start));
    try std.testing.expectEqualStrings("F10", km.label(.project_save));
    try std.testing.expectEqualStrings("F10 ^S", km.labelAll(.project_save));
    try std.testing.expectEqualStrings("O F9 ^O", km.labelAll(.open_file));
    try std.testing.expectEqualStrings("^N", km.labelAll(.project_new));
    try std.testing.expectEqualStrings("impulse", km.name());
}

test "zon overlay rebinds, unbinds, and renames (sidwizard)" {
    const gpa = std.testing.allocator;
    const km = try loadSlice(gpa,
        \\.{
        \\    .name = "sidwizard",
        \\    .play_start = "f1",
        \\    .play_resume = "f2",
        \\    .play_pattern = "f3",
        \\    .stop = "f4",
        \\    .help = "?,/",
        \\    .rewind = "none",
        \\}
    );
    try std.testing.expectEqualStrings("sidwizard", km.name());
    try std.testing.expectEqual(Action.play_start, km.action(.{ .special = .f1 }).?);
    try std.testing.expectEqual(Action.stop, km.action(.{ .special = .f4 }).?);
    // the old F5 binding is gone (rebind removes previous keys)
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .special = .f5 }));
    // help gave F1 back to the transport
    try std.testing.expectEqual(Action.play_start, km.action(.{ .special = .f1 }).?);
    // unbound action
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .char = 's' }));
    try std.testing.expectEqualStrings("", km.label(.rewind));
    // untouched defaults survive the overlay
    try std.testing.expectEqual(Action.help, km.action(.{ .char = '?' }).?);
    try std.testing.expectEqual(Action.ins_next, km.action(.{ .char = '\'' }).?);
    try std.testing.expectEqualStrings("F1", km.label(.play_start));
}

test "bad key tokens are rejected loudly" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.BadKeyToken, loadSlice(gpa,
        \\.{ .stop = "hyper+q" }
    ));
    try std.testing.expectError(error.KeymapParse, loadSlice(gpa,
        \\.{ .not_an_action = "f1" }
    ));
    // ^c/^h/^i/^j/^m arrive as their legacy keys — refuse the binding
    try std.testing.expectError(error.BadKeyToken, loadSlice(gpa,
        \\.{ .stop = "ctrl+c" }
    ));
}

test "ctrl chords rebind through the overlay" {
    const gpa = std.testing.allocator;
    const km = try loadSlice(gpa,
        \\.{ .pulse_toggle = "ctrl+g", .rewind = "none" }
    );
    try std.testing.expectEqual(Action.pulse_toggle, km.action(.{ .ctrl = 'g' }).?);
    // the F3 default was replaced by the rebind
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .special = .f3 }));
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .ctrl = 'r' }));
    try std.testing.expectEqualStrings("^G", km.label(.pulse_toggle));
}

// Ctrl+PUNCTUATION (session 24). The pattern hop wanted the ctrl twins
// of the two keys that already browse patterns, which meant the ctrl
// space had to stop being 26 letters wide — in the parser, in the table,
// and in movy, where punctuation used to arrive as an unbindable
// `.Other`.
test "ctrl chords cover punctuation, not just letters" {
    const km = default();
    try std.testing.expectEqual(Action.pattern_hop_next, km.action(.{ .ctrl = '=' }).?);
    try std.testing.expectEqual(Action.pattern_hop_next, km.action(.{ .ctrl = '+' }).?);
    try std.testing.expectEqual(Action.pattern_hop_prev, km.action(.{ .ctrl = '-' }).?);
    try std.testing.expectEqual(Action.pattern_hop_prev, km.action(.{ .ctrl = '_' }).?);
    try std.testing.expectEqual(Action.goto_pattern, km.action(.{ .ctrl = 'g' }).?);
    // the ctrl space and the plain one stay separate: bare '=' still
    // browses one pattern, and the ctrl twin hops
    try std.testing.expectEqual(Action.pattern_next, km.action(.{ .char = '=' }).?);
    try std.testing.expectEqual(Action.pattern_prev, km.action(.{ .char = '-' }).?);

    // ... and a layout file can bind them too, case preserved through
    // the lowercased token (ctrl++ is not ctrl+=)
    const gpa = std.testing.allocator;
    const over = try loadSlice(gpa,
        \\.{ .grid_cycle = "ctrl+[", .follow_toggle = "ctrl+/" }
    );
    try std.testing.expectEqual(Action.grid_cycle, over.action(.{ .ctrl = '[' }).?);
    try std.testing.expectEqual(Action.follow_toggle, over.action(.{ .ctrl = '/' }).?);
}

test "space token and alternatives parse" {
    var km = default();
    try km.bind(.play_resume, "space");
    try std.testing.expectEqual(Action.play_resume, km.action(.{ .char = ' ' }).?);
    try km.bind(.help, "h,H");
    try std.testing.expectEqual(Action.help, km.action(.{ .char = 'H' }).?);
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .char = '?' }));
}
