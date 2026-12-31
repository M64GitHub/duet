//! Configurable key layout — the tracker's command keys as data.
//!
//! Like a color theme, the layout is swappable: a small ZON file binds
//! actions to keys, overlaying the built-in default (Impulse Tracker
//! transport: F5 play, F6 pattern, F7 from-position, F8 stop; F1 help;
//! ;/' select the jam instrument — the editor-era home layout, chosen
//! because IT's commands live on the PIANO GAP KEYS and F-row, leaving
//! the letter rows to the notes). `--keys file.zon` or
//! ~/.config/duet/keys.zon loads one; the reload_keys action
//! (default ^K) re-reads it live. keymaps/ ships examples
//! (sidwizard.zon = SID-Wizard's F-row; it is built in, too: `Layout`).
//!
//! THE F-ROW IS IMPULSE TRACKER'S (s63, m64: *"the closest match to
//! impulse tracker / schismtracker"*). Every F-key that IT defines
//! means in DUET what it means there — F1 help, F2 pattern editor,
//! **F3 the sample list**, **F4 the instrument lists**, F5-F8 transport,
//! F9/F10 load/save, **F11 the order list**, **F12 the song setup** — and
//! the DUET verbs that used to sit on F3/F4/F11/F12 went elsewhere (the
//! grid's pulse to PULSE on the PROJECT page, ^T split, ^K reload,
//! `i`/^F4 load instrument).
//!
//! The modified F-row is IT's too: ALT+F1..F8 mute channels 1-8,
//! ALT+F9/F10 mute/solo the cursor's channel, ^F2 pattern length,
//! ^F3 the sample library, ^F4 the instrument library, ^F5/^F6 the transport twins, and
//! SHIFT+F10 the export. Only kitty/xterm modifier-parameter forms
//! carry those (`CSI 1;5Q` = Ctrl+F2) — a legacy terminal sends the
//! bare key, so every one of them is an ALTERNATIVE to a plain
//! binding, never the only way in.
//!
//! Deliberately movy-free: main.zig converts movy key events into
//! `InKey` at the boundary, so this file tests in the pure roots.
//! Cursor movement (arrows, PgUp/PgDn, Home/End, the ALT+UP/DOWN jump), the
//! jam piano rows and ESC/Ctrl+C quit stay hardcoded — the keymap covers
//! COMMANDS.
//!
//! Kitty caveat (why defaults carry alternatives like "?,/"): while
//! the kitty protocol is active, shifted text keys report their BASE
//! codepoint — '?' arrives as '/', '+' as '='. Bind both.

const std = @import("std");

pub const Action = enum {
    play_start, // transport: from the top (both songs reset)
    play_resume, // continue from the current position, follow on
    play_pattern, // loop the displayed pattern
    play_row, // ... the first time from the cursor's row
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
    /// F3 — GO TO THE SAMPLES, IT's Sample List: the P## list of the
    /// INSTRUMENTS page, from every page and out of a slot's editor. It
    /// lands, it never toggles.
    page_samples,
    /// ... and ^F3, IT's sample library: there, with the dialog that loads
    /// a sample open.
    open_sample,
    /// F4 — GO TO THE INSTRUMENT LISTS, and walk them. IT spends one
    /// key a list (F3 samples, F4 instruments); DUET's lists are
    /// sections of ONE page, so this key ROTATES them: I## -> P##
    /// -> S## -> W## -> I##, skipping whatever this session does not
    /// have. m64's law (s63): *"it shall rotate through what CURRENTLY
    /// TAB is doing, just NOT go back to pattern view"* — so unlike
    /// TAB's cycle this one never walks off the end, and in a session
    /// with a single list it simply goes there.
    page_rack,
    /// F11 — GO TO THE ORDER LIST. IT's own key, and the page it lands
    /// on carries the panning table beside the orders, which is exactly
    /// what IT calls it ("Order List and Panning").
    page_song,
    /// SHIFT+F4 — GO TO THE MIXER, one modifier from the instruments (XXXV.3).
    /// `^UP` / `^DOWN` lead there too, and a Mac keeps those for itself.
    page_mixer,
    /// SHIFT+F3 — GO TO THE VISUALIZER (XXXV.5), for the same Mac.
    page_viz,
    /// F12 — GO TO THE PROJECT PAGE = IT's "Song Variables & Directory
    /// Configuration": the name, the author, speed/tempo, how many IT
    /// channels, which chips are on, and where the files are.
    page_project,
    /// SHIFT+F12 — SID TIMING, EXACT or TIGHT, from any page: what ENTER does
    /// on the PROJECT page's switch, to be heard while the song plays.
    sid_timing,
    grid_cycle, // co-play pattern grid: IT > UNITY > POLY > SWM
    split_toggle, // pin the SD block to the right edge (session 17)
    col_view, // channel width: FULL > NOTE+INS > NOTE (session 19)
    follow_toggle,
    pulse_toggle, // grid pulses: OFF > LINE > CHAR; no key, PULSE on the PROJECT page has it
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
    jam_toggle, // the work pages: EDIT <-> JAM (s102 — one flag, both)
    jam_all_off, // panic: release all jam voices
    reload_keys, // re-read the key layout file
    open_file, // file dialog (.zon/.it/.swm/.swi/.wav)
    open_instrument, // instrument picker (.swi/.wav into the rack)
    project_save, // write <name>.zon + <name>.it (save-as on first save)
    project_new, // fresh untitled duet (asks when something is unsaved)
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
    /// MUTE CHANNEL 1..8 BY NUMBER — IT's ALT+F1..ALT+F8, the row that
    /// completes the ALT+F9/F10 pair we already had. The channel is in
    /// the KEY, so unlike `chan_mute` these need no cursor and work
    /// from any page; they toggle the same saved bit.
    chan_mute_1,
    chan_mute_2,
    chan_mute_3,
    chan_mute_4,
    chan_mute_5,
    chan_mute_6,
    chan_mute_7,
    chan_mute_8,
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
    /// IT CHANNELS ± 1 from the pattern page (IX.3) — the PROJECT page's
    /// field. No key by default since XXXV.8: ALT+UP/DOWN are the jump. A
    /// layout file may give them another one.
    it_chans_more,
    it_chans_less,
    /// THE MARK (XII) — IT's own block keys, on the alt letters DUET
    /// had never spent. A block is a STATE, not a mode: it is visible,
    /// it survives the cursor walking away, and ESC is always the way
    /// out. See internal_docs/DESIGN.md § M37 for the laws.
    mark_begin, // Alt-B: anchor here, the block follows the cursor
    mark_end, // Alt-E: close it at the cursor
    mark_ladder, // Alt-D: beat > bar > rest > channel > side
    mark_column, // Alt-L: the whole channel, again the whole side
    mark_clear, // Alt-U: unmark (ESC does it too)
    /// ... and what runs ON a block (XII phase 2). IT's letters again,
    /// and the same rule as the marks: the whole vocabulary was free.
    block_copy, // Alt-C
    block_cut, // Alt-Z
    block_paste, // Alt-P
    /// XXXIV.3 — the paste's list: every copy still kept of what this view
    /// takes, from any DUET, on the paste's own letter (m64: the two
    /// *"should stay together"*).
    clip_history, // Alt-Shift-P
    block_mix, // Alt-M: only into empty fields
    /// XII.7 — THE FX TRANSLATE. Alt-T: the paste, with the EFFECTS
    /// carried across the seam too. It is the second verb and not a wider
    /// Alt-P on purpose (m64's ruling): a plain paste is still how you
    /// land bare notes under effects you mean to write yourself. It was
    /// Alt-Shift-P until s182: that chord is the clipboard history's,
    /// beside its paste, and this is the "more exotic function" (m64).
    block_translate,
    block_semi_up, // Alt-Q / SHIFT+RIGHT
    block_semi_down, // Alt-A / SHIFT+LEFT
    block_oct_up, // Alt-Shift-Q / SHIFT+UP
    block_oct_down, // Alt-Shift-A / SHIFT+DOWN
    block_set_ins, // Alt-S: re-voice the block to the current instrument
    /// THE OPS PICKER (XII.3) — the menu m64 asked for. It runs on the
    /// block if there is one, and marks the side if there is not, so
    /// the scope is always something you can SEE before you pick.
    pattern_ops,
    osc_toggle,
    /// XXVIII B1 THE ORDER RAIL: fold the pattern page's right-edge rail
    /// (the order list over the OUT meter) away and back
    rail_toggle,
    /// XXI.d THE MARKERS: a sync marker at the cursor's cell (the value
    /// popup — ENTER sets, DEL clears). ALT+G: it sits with the Alt mark
    /// family (Alt+B/E/D/L/U). Was ALT+K until s132 — Option+K is a
    /// macOS dead key (m64's hand pass), so a note never reached it.
    marker_set,
};

/// Non-character keys the layout can bind (mirrors the movy KeyTypes
/// main.zig translates; extend both places together).
pub const SpecialKey = enum {
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    // the Alt row (M17: movy carries alt on F-keys since s29) — kitty
    // and xterm both speak CSI num;mods~, so these are not kitty-only
    alt_f1,
    alt_f2,
    alt_f3,
    alt_f4,
    alt_f5,
    alt_f6,
    alt_f7,
    alt_f8,
    alt_f9,
    alt_f10,
    alt_f11,
    alt_f12,
    // ... and the other two modifier rows (s63, the IT F-row pass).
    // The whole family is here even though the default layout uses
    // five of them: a partial row would be a trap for anyone writing
    // a layout file ("why can I bind ^F2 but not ^F3?"), and the cost
    // is 24 bytes of table.
    ctrl_f1,
    ctrl_f2,
    ctrl_f3,
    ctrl_f4,
    ctrl_f5,
    ctrl_f6,
    ctrl_f7,
    ctrl_f8,
    ctrl_f9,
    ctrl_f10,
    ctrl_f11,
    ctrl_f12,
    shift_f1,
    shift_f2,
    shift_f3,
    shift_f4,
    shift_f5,
    shift_f6,
    shift_f7,
    shift_f8,
    shift_f9,
    shift_f10,
    shift_f11,
    shift_f12,
    tab,
    shift_tab,
    enter,
    ctrl_up,
    ctrl_down,
    ctrl_left,
    ctrl_right,
    // the ALT arrows (IX.2) — movy had been throwing the flag away on
    // this whole family. Two of the four: ALT+UP and ALT+DOWN are the jump,
    // fixed like the arrows themselves (JUMP_KEYS)
    alt_left,
    alt_right,
    // ... and the octave's second pair: every keyboard has these two, where
    // `[` and `]` are a US one's
    alt_pgup,
    alt_pgdn,
};

/// One incoming key, as main.zig hands it over.
pub const InKey = union(enum) {
    char: u8, // printable ASCII (case-sensitive)
    ctrl: u8, // Ctrl+letter, lowercase 'a'..'z'
    // THE ALT LETTERS (XII): IT spends all 26 of them on the pattern
    // grid's block verbs, and DUET had bound none — the whole space was
    // free. They arrive as movy's `.AltChar`, so they never touch the
    // piano or a text field, and `alt_shift` is the second row IT uses
    // for the octave twins of Alt+Q/Alt+A.
    alt: u8, // Alt+printable, lowercase
    alt_shift: u8, // Alt+Shift+printable, lowercase
    special: SpecialKey,
};

pub const LABEL_MAX = 12;
pub const LABEL_ALL_MAX = 20;
/// Two labels and the slash between them.
pub const PAIR_MAX = 2 * LABEL_MAX + 1;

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
    /// Alt+PRINTABLE and its shifted row, indexed the same way. Two
    /// tables rather than one with a flag: `action` is a lookup, and a
    /// lookup that has to branch on a modifier is a switch pretending
    /// to be an index.
    alts: [96]?Action = @splat(null),
    alt_shifts: [96]?Action = @splat(null),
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

    /// The first keys of two actions that belong together, in one word:
    /// `ALT+LEFT/RIGHT`. One of them without a key: the other alone.
    pub fn pair(self: *const Keymap, a: Action, b: Action, buf: *[PAIR_MAX]u8) []const u8 {
        const x = self.label(a);
        const y = self.label(b);
        if (x.len == 0 or y.len == 0) return if (x.len > 0) x else y;
        const mod = if (std.mem.lastIndexOfScalar(u8, x, '+')) |i| i + 1 else 0;
        const same = mod < x.len and mod < y.len and std.mem.eql(u8, x[0..mod], y[0..mod]);
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ x, if (same) y[mod..] else y }) catch x;
    }

    pub fn action(self: *const Keymap, k: InKey) ?Action {
        return switch (k) {
            .char => |ch| if (ch < 128) self.chars[ch] else null,
            .ctrl => |ch| if (ch >= 0x20 and ch < 0x7f) self.ctrls[ch - 0x20] else null,
            .alt => |ch| if (ch >= 0x20 and ch < 0x7f) self.alts[ch - 0x20] else null,
            .alt_shift => |ch| if (ch >= 0x20 and ch < 0x7f)
                self.alt_shifts[ch - 0x20]
            else
                null,
            .special => |s| self.specials.get(s),
        };
    }

    fn setName(self: *Keymap, s: []const u8) void {
        const n = @min(s.len, self.name_buf.len);
        @memcpy(self.name_buf[0..n], s[0..n]);
        self.name_len = n;
    }

    /// Rebuild ONE action's labels from the live tables — for whoever
    /// just had a key taken away (see `bind`). The order is the tables'
    /// (chars, ctrl chords, specials) rather than the spec's, which is
    /// the price of not keeping every layout file's text around; it
    /// only ever applies to an action that lost a binding.
    fn relabel(self: *Keymap, a: Action) void {
        var acc = LabelAcc{};
        var tok_buf: [20]u8 = undefined;
        var pretty_buf: [LABEL_MAX]u8 = undefined;
        for (self.chars, 0..) |slot, ch| {
            if (slot != a) continue;
            tok_buf[0] = @intCast(ch);
            acc.add(prettyToken(tok_buf[0..1], .{ .char = @intCast(ch) }, &pretty_buf));
        }
        for (self.ctrls, 0..) |slot, i| {
            if (slot != a) continue;
            const ch: u8 = @intCast(i + 0x20);
            acc.add(prettyToken("", .{ .ctrl = ch }, &pretty_buf));
        }
        for (self.alts, 0..) |slot, i| {
            if (slot != a) continue;
            const ch: u8 = @intCast(i + 0x20);
            @memcpy(tok_buf[0..4], "alt+");
            tok_buf[4] = ch;
            acc.add(prettyToken(tok_buf[0..5], .{ .alt = ch }, &pretty_buf));
        }
        for (self.alt_shifts, 0..) |slot, i| {
            if (slot != a) continue;
            const ch: u8 = @intCast(i + 0x20);
            @memcpy(tok_buf[0..10], "alt+shift+");
            tok_buf[10] = ch;
            acc.add(prettyToken(tok_buf[0..11], .{ .alt_shift = ch }, &pretty_buf));
        }
        var it_s = self.specials.iterator();
        while (it_s.next()) |e| {
            if (e.value.* != a) continue;
            // the tag names ARE the tokens with '_' for '+', which is
            // what makes one pretty-printer serve both roads in
            const tag = @tagName(e.key);
            if (tag.len > tok_buf.len) continue;
            for (tag, 0..) |ch, i| tok_buf[i] = if (ch == '_') '+' else ch;
            const tok = tok_buf[0..tag.len];
            acc.add(prettyToken(tok, .{ .special = e.key }, &pretty_buf));
        }
        self.labels.set(a, acc.first);
        self.labels_all.set(a, acc.all);
    }

    /// Bind an action: comma-separated alternatives ("+,="), "none"
    /// unbinds. The first token becomes the footer label; ALL tokens
    /// build the help label ("ctrl+x" renders as "^X").
    ///
    /// A key can only belong to ONE action, so binding a key another
    /// action already holds TAKES it — and the loser's label is then a
    /// lie the help popup prints in good faith (s63: `sidwizard.zon`
    /// puts the transport on F1-F4, and F2/F4 still read as the pattern
    /// jump and the instrument list). Whoever is robbed gets relabelled
    /// from the live tables, so the screen can only ever name keys that
    /// really reach it.
    fn bind(self: *Keymap, a: Action, spec: []const u8) Error!void {
        // unbind previous keys of this action
        for (&self.chars) |*slot| {
            if (slot.* == a) slot.* = null;
        }
        for (&self.ctrls) |*slot| {
            if (slot.* == a) slot.* = null;
        }
        for (&self.alts) |*slot| {
            if (slot.* == a) slot.* = null;
        }
        for (&self.alt_shifts) |*slot| {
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
        var robbed = std.EnumSet(Action).initEmpty();
        var toks = std.mem.splitScalar(u8, spec, ',');
        while (toks.next()) |tok_raw| {
            const tok = std.mem.trim(u8, tok_raw, " ");
            if (tok.len == 0 or isJump(tok)) continue;
            const key = try parseKey(tok);
            if (self.action(key)) |prev| {
                if (prev != a) robbed.insert(prev);
            }
            switch (key) {
                .char => |ch| self.chars[ch] = a,
                .ctrl => |ch| if (ch >= 0x20 and ch < 0x7f) {
                    self.ctrls[ch - 0x20] = a;
                },
                .alt => |ch| if (ch >= 0x20 and ch < 0x7f) {
                    self.alts[ch - 0x20] = a;
                },
                .alt_shift => |ch| if (ch >= 0x20 and ch < 0x7f) {
                    self.alt_shifts[ch - 0x20] = a;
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
        // ... and whoever lost a key to this one says so on the glass
        var it_r = robbed.iterator();
        while (it_r.next()) |prev| self.relabel(prev);
    }
};

/// Builds the two label strings key by key: the FIRST one for the
/// footer, all of them joined for the help popup. `bind` walks the
/// spec's own order and `relabel` the tables', so the joining rule
/// lives here once instead of in both.
const LabelAcc = struct {
    all: [LABEL_ALL_MAX]u8 = @splat(' '),
    n: usize = 0,
    first: [LABEL_MAX]u8 = @splat(' '),
    got_first: bool = false,

    fn add(self: *LabelAcc, pretty: []const u8) void {
        if (!self.got_first) {
            self.got_first = true;
            const k = @min(pretty.len, LABEL_MAX);
            @memcpy(self.first[0..k], pretty[0..k]);
        }
        if (self.n + pretty.len + @intFromBool(self.n > 0) <= LABEL_ALL_MAX) {
            if (self.n > 0) self.n += 1; // the joining space
            @memcpy(self.all[self.n .. self.n + pretty.len], pretty);
            self.n += pretty.len;
        }
    }
};

/// Display form of one key token: uppercased; "ctrl+x" tightens to "^X".
/// The ctrl F-keys tighten the same way ("ctrl+f4" -> "^F4"), because ^
/// is what this UI has always drawn for Ctrl and the help column pays
/// for every character. ALT+F9 and SHIFT+F10 stay spelled out — there
/// is no established glyph for either, and inventing one would teach a
/// key nobody can type back.
fn prettyToken(tok: []const u8, key: InKey, buf: *[LABEL_MAX]u8) []const u8 {
    if (key == .ctrl) {
        buf[0] = '^';
        buf[1] = std.ascii.toUpper(key.ctrl);
        return buf[0..2];
    }
    if (tok.len > 5 and tok.len <= LABEL_MAX + 4 and
        std.ascii.eqlIgnoreCase(tok[0..5], "ctrl+"))
    {
        buf[0] = '^';
        for (tok[5..], 1..) |ch, i| buf[i] = std.ascii.toUpper(ch);
        return buf[0 .. tok.len - 4];
    }
    const n = @min(tok.len, LABEL_MAX);
    for (tok[0..n], 0..) |ch, i| buf[i] = std.ascii.toUpper(ch);
    return buf[0..n];
}

/// ALT+UP and ALT+DOWN jump everywhere (ui/jump.zig) and are no action's key. A
/// layout file from before XXXV.8 may name them: it loads, and they jump.
const JUMP_KEYS = [_][]const u8{ "alt+up", "alt+down" };

fn isJump(tok: []const u8) bool {
    for (JUMP_KEYS) |k| if (std.ascii.eqlIgnoreCase(k, tok)) return true;
    return false;
}

pub const Error = error{ BadKeyToken, OutOfMemory };

/// "f1".."f12", "tab", "shift+tab", "enter", "space",
/// "ctrl+up/down/left/right", "alt+left/right", "alt+pgup/pgdn",
/// "ctrl+a".."ctrl+z", or a single printable character.
pub fn parseKey(tok: []const u8) Error!InKey {
    if (tok.len == 1) {
        const ch = tok[0];
        if (ch < 0x20 or ch > 0x7e) return error.BadKeyToken;
        return .{ .char = ch };
    }
    var lower_buf: [16]u8 = undefined;
    if (tok.len > lower_buf.len) return error.BadKeyToken;
    const lower = std.ascii.lowerString(&lower_buf, tok);

    const specials = [_]struct { []const u8, SpecialKey }{
        .{ "f1", .f1 },                 .{ "f2", .f2 },
        .{ "f3", .f3 },                 .{ "f4", .f4 },
        .{ "f5", .f5 },                 .{ "f6", .f6 },
        .{ "f7", .f7 },                 .{ "f8", .f8 },
        .{ "f9", .f9 },                 .{ "f10", .f10 },
        .{ "f11", .f11 },               .{ "f12", .f12 },
        .{ "alt+f1", .alt_f1 },         .{ "alt+f2", .alt_f2 },
        .{ "alt+f3", .alt_f3 },         .{ "alt+f4", .alt_f4 },
        .{ "alt+f5", .alt_f5 },         .{ "alt+f6", .alt_f6 },
        .{ "alt+f7", .alt_f7 },         .{ "alt+f8", .alt_f8 },
        .{ "alt+f9", .alt_f9 },         .{ "alt+f10", .alt_f10 },
        .{ "alt+f11", .alt_f11 },       .{ "alt+f12", .alt_f12 },
        .{ "ctrl+f1", .ctrl_f1 },       .{ "ctrl+f2", .ctrl_f2 },
        .{ "ctrl+f3", .ctrl_f3 },       .{ "ctrl+f4", .ctrl_f4 },
        .{ "ctrl+f5", .ctrl_f5 },       .{ "ctrl+f6", .ctrl_f6 },
        .{ "ctrl+f7", .ctrl_f7 },       .{ "ctrl+f8", .ctrl_f8 },
        .{ "ctrl+f9", .ctrl_f9 },       .{ "ctrl+f10", .ctrl_f10 },
        .{ "ctrl+f11", .ctrl_f11 },     .{ "ctrl+f12", .ctrl_f12 },
        .{ "shift+f1", .shift_f1 },     .{ "shift+f2", .shift_f2 },
        .{ "shift+f3", .shift_f3 },     .{ "shift+f4", .shift_f4 },
        .{ "shift+f5", .shift_f5 },     .{ "shift+f6", .shift_f6 },
        .{ "shift+f7", .shift_f7 },     .{ "shift+f8", .shift_f8 },
        .{ "shift+f9", .shift_f9 },     .{ "shift+f10", .shift_f10 },
        .{ "shift+f11", .shift_f11 },   .{ "shift+f12", .shift_f12 },
        .{ "tab", .tab },               .{ "shift+tab", .shift_tab },
        .{ "enter", .enter },           .{ "ctrl+up", .ctrl_up },
        .{ "ctrl+down", .ctrl_down },   .{ "ctrl+left", .ctrl_left },
        .{ "ctrl+right", .ctrl_right }, .{ "alt+left", .alt_left },
        .{ "alt+right", .alt_right },   .{ "alt+pgup", .alt_pgup },
        .{ "alt+pgdn", .alt_pgdn },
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
    // "alt+x" and "alt+shift+x" — the block verbs (XII). The alt F-keys
    // and the alt arrows matched in the table above, so what reaches
    // here is one printable character. Both rows are kitty-only by
    // physics: legacy input spells alt as an ESC prefix, which no
    // parser can tell from Escape followed by typing — the same deal
    // Shift+SPACE and the ctrl punctuation already have. The ORIGINAL
    // byte again, so alt++ stays distinct from alt+=; a letter folds to
    // lowercase because the SHIFT row is a table of its own.
    if (lower.len == 5 and std.mem.startsWith(u8, lower, "alt+")) {
        const ch = tok[4];
        if (ch >= 0x20 and ch < 0x7f) return .{ .alt = std.ascii.toLower(ch) };
    }
    if (lower.len == 11 and std.mem.startsWith(u8, lower, "alt+shift+")) {
        const ch = tok[10];
        if (ch >= 0x20 and ch < 0x7f) return .{ .alt_shift = std.ascii.toLower(ch) };
    }
    return error.BadKeyToken;
}

/// The built-in layout: Impulse Tracker transport + instrument select,
/// our established view keys elsewhere.
const DEFAULT_BINDINGS = [_]struct { Action, []const u8 }{
    // IT: F5 = play song, and its Ctrl+F5 twin means the same thing
    // there ("play song" as opposed to F5's "info page, playing")
    .{ .play_start, "f5,ctrl+f5" },
    .{ .play_pattern, "f6" }, // IT: F6 = play pattern
    // IT: F7 = play from mark/position. On the SONG screen the mark is
    // the selected order, which is what "from here" means while you are
    // arranging — the same verb, read on the screen you are on.
    .{ .play_resume, "f7" },
    // IT's pattern editor: "Ctrl-F6 play pattern from the current row". macOS keeps CTRL+F6 for
    // itself until it is switched off there, so SHIFT+F6 does it as well
    .{ .play_row, "ctrl+f6,shift+f6" },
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
    // IT: F3 = the sample list, ^F3 its library
    .{ .page_samples, "f3" },
    .{ .open_sample, "ctrl+f3" },
    // ... and F4 is IT's instrument list — one key for all of our
    // lists, because they are sections of one page (see the action)
    .{ .page_rack, "f4" },
    // IT: F11 = order list and panning. A Mac's F11 is SHOW DESKTOP, hence
    // the second key
    .{ .page_song, "f11,shift+f2" },
    .{ .page_mixer, "shift+f4" },
    .{ .page_viz, "shift+f3" },
    .{ .page_project, "f12" }, // IT: F12 = song variables & config
    .{ .sid_timing, "shift+f12" }, // ... and its one switch for the ear
    .{ .grid_cycle, "ctrl+v" },
    // SPLIT is a TOGGLE, not a member of the grid cycle: pinning
    // is orthogonal to IT/UNITY/POLY/SWM, so folding it in would
    // multiply four states into eight. It sat on F4 until s63 gave
    // that key back to IT's instrument list, and ^T is where the rest
    // of the "how the grid looks" cluster already lives (^V grid, ^W
    // width, ^F follow) — m64 picked the letter.
    .{ .split_toggle, "ctrl+t" },
    // ^W = WIDTH: how much of each channel is drawn. Its own key
    // because it is orthogonal to the grid cycle and to SPLIT —
    // folding three widths into F2's four grids would make twelve
    // stops on one key (the reasoning that kept SPLIT off it too).
    .{ .col_view, "ctrl+w" },
    .{ .follow_toggle, "ctrl+f" },
    .{ .pulse_toggle, "none" }, // PULSE on the PROJECT page and CTRL+P
    .{ .pattern_next, "+,=" }, // IT: +/- browse patterns
    .{ .pattern_prev, "-,_" },
    // the CTRL twins of the same two keys hop PATTERN HOP at a time —
    // the pattern list's version of Ctrl+Left/Right's channel hop, and
    // the reason `parseKey` takes ctrl+PUNCTUATION and not just letters
    .{ .pattern_hop_next, "ctrl+=,ctrl++" },
    .{ .pattern_hop_prev, "ctrl+-,ctrl+_" },
    .{ .goto_pattern, "ctrl+g" },
    // `[` and `]` are keys of a US keyboard; the second pair is one that every
    // keyboard has, and every terminal reports
    .{ .octave_down, "[,{,alt+pgdn" },
    .{ .octave_up, "],},alt+pgup" },
    // IT's instrument select on the pattern editor — ;/' are the
    // unshifted (kitty-safe) twins of </>, and piano gap keys
    .{ .ins_prev, ";,<" },
    .{ .ins_next, "',>" },
    // the one deliberate IT deviation (m64): SPACE toggles EDIT/JAM
    // on BOTH work pages — pattern and instruments (s102; IT's SPACE
    // = write-mask; our mask spirit lives in SHIFT+arrows' last-note
    // insert)
    .{ .jam_toggle, "space" },
    .{ .jam_all_off, "enter" },
    // ^K for KEYS: the F12 it used to sit on is IT's song-setup page,
    // and re-reading a layout file is a DUET verb IT has no key for
    .{ .reload_keys, "ctrl+k" },
    // 'o' is a piano key while JAM is ON (the piano wins there; with
    // JAM off it opens from every row, s102) — F9 opens everywhere,
    // straight IT tradition
    .{ .open_file, "o,f9,ctrl+o" },
    // same shadow story: 'i' is a piano key while JAM is ON. ^F4 is
    // IT's Instrument Library — the key that loads a sound into the
    // list F4 shows, which is exactly this dialog (it took over from
    // the F11 that now goes to the order list).
    .{ .open_instrument, "i,ctrl+f4" },
    .{ .project_save, "f10,ctrl+s" },
    .{ .project_new, "ctrl+n" },
    .{ .pattern_length, "l,ctrl+f2" }, // IT: ^F2 = set pattern length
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
    // ... and the eight numbered ones below them, IT's own row. They
    // name their channel, so they are the one mute that needs no cursor.
    .{ .chan_mute_1, "alt+f1" },
    .{ .chan_mute_2, "alt+f2" },
    .{ .chan_mute_3, "alt+f3" },
    .{ .chan_mute_4, "alt+f4" },
    .{ .chan_mute_5, "alt+f5" },
    .{ .chan_mute_6, "alt+f6" },
    .{ .chan_mute_7, "alt+f7" },
    .{ .chan_mute_8, "alt+f8" },
    // SHIFT+F10 = schism's "export module (to WAV, AIFF)", which is
    // what THE BOUNCE is
    .{ .export_audio, "ctrl+e,shift+f10" },
    .{ .export_sample, "ctrl+b" },
    // THE ALT ARROWS, sideways (IX.4): which half of the grid you are
    // standing in. Up and down they jump, and IT CHANNELS has no key (XXXV.8).
    .{ .zone_prev, "alt+left" },
    .{ .zone_next, "alt+right" },
    .{ .it_chans_more, "none" },
    .{ .it_chans_less, "none" },
    // THE MARK (XII): Impulse Tracker's own block keys, letter for
    // letter (schism's helptext, "Block Functions"). Nothing had to
    // move to make room — DUET had bound the alt F-row and the alt
    // arrows, and not one alt LETTER.
    .{ .mark_begin, "alt+b" },
    .{ .mark_end, "alt+e" },
    .{ .mark_ladder, "alt+d" },
    .{ .mark_column, "alt+l" },
    .{ .mark_clear, "alt+u" },
    // ... and the ops. Alt-Q/Alt-A are IT's transpose pair and
    // Alt-Shift-Q/A its octave twins; SHIFT+arrows does the same thing
    // on the pattern page, because m64's LSDJ law says a value answers
    // SHIFT+arrows and a marked block is just a bigger value.
    .{ .block_copy, "alt+c" },
    .{ .block_cut, "alt+z" },
    .{ .block_paste, "alt+p" },
    .{ .clip_history, "alt+shift+p" },
    .{ .block_mix, "alt+m" },
    .{ .block_translate, "alt+t" },
    .{ .block_semi_up, "alt+q" },
    .{ .block_semi_down, "alt+a" },
    .{ .block_oct_up, "alt+shift+q" },
    .{ .block_oct_down, "alt+shift+a" },
    .{ .block_set_ins, "alt+s" },
    // ^P is free, and the one letter everybody already reads as
    // "the command list" (m64's own suggestion)
    .{ .pattern_ops, "ctrl+p" },
    // XVIII THE SCOPE. ALT+O: free (the block ops took every other alt
    // letter and stopped there), mnemonic, and ALT is not a piano
    // modifier — so it arms while JAM is on, which is the only time it
    // is any use. ^O is IT's own open-file and the bare letters are
    // the piano.
    .{ .osc_toggle, "alt+o" },
    // XXVIII B1 THE ORDER RAIL — ALT+R: free, mnemonic, and Option+R is
    // not one of the macOS dead keys (memory: E/I/U/N/`/K/V/X are)
    .{ .rail_toggle, "alt+r" },
    // XXI.d THE MARKERS — ALT+G, beside the Alt mark family (s132: was
    // alt+k, a macOS dead key — m64's hand pass)
    .{ .marker_set, "alt+g" },
};

pub fn default() Keymap {
    var km = Keymap{};
    km.setName("impulse");
    for (DEFAULT_BINDINGS) |b| {
        km.bind(b[0], b[1]) catch unreachable; // defaults must parse
    }
    return km;
}

/// One-line description per action: the table in docs/keys.md, which
/// tools/docgen.py reads off this source. The help has its own lines.
pub fn describe(a: Action) []const u8 {
    return switch (a) {
        .play_start => "play from start",
        .play_resume => "resume / SONG, SWM SONG: play from the row",
        .play_pattern => "play pattern (loops)",
        .play_row => "play pattern from the cursor's row (loops)",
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
        .page_samples => "go to the SAMPLES",
        .open_sample => "SAMPLES: load a .wav",
        .page_rack => "INSTRUMENTS: next list",
        .page_song => "go to the ORDER LIST",
        .page_mixer => "go to THE MIXER",
        .page_viz => "go to the VISUALIZER",
        .page_project => "go to the PROJECT page",
        .sid_timing => "SID TIMING: EXACT / TIGHT",
        .grid_cycle => "grid IT>UNITY>POLY>SWM",
        .split_toggle => "SPLIT: pin SID columns",
        .col_view => "channel width (3 looks)",
        .follow_toggle => "follow on/off",
        .pulse_toggle => "grid pulse (3 looks)",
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
        .project_new => "new project (asks first)",
        .pattern_hop_next => "next, PATTERN HOP",
        .pattern_hop_prev => "prev, PATTERN HOP",
        .goto_pattern => "GO TO pattern (type it)",
        .pattern_length => "pattern length (rows)",
        .undo => "undo (this target)",
        .redo => "redo (this target)",
        .undo_list => "undo history popup",
        // the cursor's COLUMN: an IT channel, a SID voice or an SW
        // track (s118) — the receipt says where the mute is kept
        .chan_mute => "MUTE this column",
        .chan_solo => "SOLO this column",
        .chan_mute_1 => "MUTE channel 1",
        .chan_mute_2 => "MUTE channel 2",
        .chan_mute_3 => "MUTE channel 3",
        .chan_mute_4 => "MUTE channel 4",
        .chan_mute_5 => "MUTE channel 5",
        .chan_mute_6 => "MUTE channel 6",
        .chan_mute_7 => "MUTE channel 7",
        .chan_mute_8 => "MUTE channel 8",
        .export_audio => "EXPORT AUDIO (wav)",
        // one action, two targets (M39): the pattern page bounces the
        // BLOCK, every other page the selected P## as a wav
        .export_sample => "bounce block / P## wav",
        .zone_prev => "jump to the PREV zone",
        .zone_next => "jump to the NEXT zone",
        .it_chans_more => "IT CHANNELS +1",
        .it_chans_less => "IT CHANNELS -1",
        .mark_begin => "mark from here",
        .mark_end => "end the block here",
        .mark_ladder => "beat>bar>rest>ch>side",
        .mark_column => "the whole channel",
        .mark_clear => "unmark (ESC too)",
        // XXXII: the same key copies the SLOT on the instruments page
        .block_copy => "copy block/instrument",
        .block_cut => "cut the block",
        .block_paste => "paste at the cursor",
        .clip_history => "paste from history",
        .block_mix => "paste into gaps only",
        .block_semi_up => "block +1 semitone",
        .block_semi_down => "block -1 semitone",
        .block_oct_up => "block +1 octave",
        .block_oct_down => "block -1 octave",
        .block_set_ins => "block: set instrument",
        .block_translate => "TRANSLATE PASTE",
        .pattern_ops => "the command list",
        .osc_toggle => "scope normal/large/hold/off",
        .rail_toggle => "order list + OUT meter",
        .marker_set => "sync marker at the cursor",
    };
}

// ---------------------------------------------------------------- loading

/// Actions DUET no longer has. A layout that names one still loads, with
/// every other key it sets; the retired name binds nothing and takes no key.
const RETIRED = [_][]const u8{
    "sysclip_menu",  "sysclip_copy", "sysclip_cut",
    "sysclip_paste", "sysclip_mix",  "sysclip_translate",
};

fn isRetired(name: []const u8) bool {
    for (RETIRED) |r| if (std.mem.eql(u8, r, name)) return true;
    return false;
}

/// On-disk shape: every field optional, names = action names (and the
/// RETIRED ones, at the end).
const Raw = struct {
    name: ?[]const u8 = null,
    play_start: ?[]const u8 = null,
    play_resume: ?[]const u8 = null,
    play_pattern: ?[]const u8 = null,
    play_row: ?[]const u8 = null,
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
    page_samples: ?[]const u8 = null,
    open_sample: ?[]const u8 = null,
    page_rack: ?[]const u8 = null,
    page_song: ?[]const u8 = null,
    page_mixer: ?[]const u8 = null,
    page_viz: ?[]const u8 = null,
    page_project: ?[]const u8 = null,
    sid_timing: ?[]const u8 = null,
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
    chan_mute_1: ?[]const u8 = null,
    chan_mute_2: ?[]const u8 = null,
    chan_mute_3: ?[]const u8 = null,
    chan_mute_4: ?[]const u8 = null,
    chan_mute_5: ?[]const u8 = null,
    chan_mute_6: ?[]const u8 = null,
    chan_mute_7: ?[]const u8 = null,
    chan_mute_8: ?[]const u8 = null,
    export_audio: ?[]const u8 = null,
    export_sample: ?[]const u8 = null,
    // IX.3/IX.4 shipped without their fields here, so no layout file
    // could reach them — a keymap that cannot rebind an action is a
    // keymap with a hole in it (s63 found it while adding the four
    // above). EVERY action in the enum belongs in this struct.
    zone_prev: ?[]const u8 = null,
    zone_next: ?[]const u8 = null,
    it_chans_more: ?[]const u8 = null,
    it_chans_less: ?[]const u8 = null,
    mark_begin: ?[]const u8 = null,
    mark_end: ?[]const u8 = null,
    mark_ladder: ?[]const u8 = null,
    mark_column: ?[]const u8 = null,
    mark_clear: ?[]const u8 = null,
    block_copy: ?[]const u8 = null,
    block_cut: ?[]const u8 = null,
    block_paste: ?[]const u8 = null,
    clip_history: ?[]const u8 = null,
    block_mix: ?[]const u8 = null,
    block_translate: ?[]const u8 = null,
    block_semi_up: ?[]const u8 = null,
    block_semi_down: ?[]const u8 = null,
    block_oct_up: ?[]const u8 = null,
    block_oct_down: ?[]const u8 = null,
    block_set_ins: ?[]const u8 = null,
    pattern_ops: ?[]const u8 = null,
    osc_toggle: ?[]const u8 = null,
    rail_toggle: ?[]const u8 = null,
    marker_set: ?[]const u8 = null,
    sysclip_menu: ?[]const u8 = null,
    sysclip_copy: ?[]const u8 = null,
    sysclip_cut: ?[]const u8 = null,
    sysclip_paste: ?[]const u8 = null,
    sysclip_mix: ?[]const u8 = null,
    sysclip_translate: ?[]const u8 = null,
};

/// The layouts that need no file, and the user's own.
pub const Layout = enum {
    impulse,
    sidwizard,
    /// `--keys` or ~/.config/duet/keys.zon
    own,

    pub fn label(self: Layout) []const u8 {
        return switch (self) {
            .impulse => "IMPULSE",
            .sidwizard => "SID-WIZARD",
            .own => "KEYS.ZON",
        };
    }

    /// `duet --keys sidwizard`, and the config's word. The user's own is a file and has no name.
    pub fn byName(s: []const u8) ?Layout {
        for ([_]Layout{ .impulse, .sidwizard }) |l| {
            if (std.ascii.eqlIgnoreCase(s, @tagName(l)) or std.ascii.eqlIgnoreCase(s, l.label())) return l;
        }
        return null;
    }

    /// The next one of the ring; the user's own is in it when there is a file.
    pub fn step(self: Layout, dir: i2, has_file: bool) Layout {
        const n: usize = if (has_file) 3 else 2;
        const at = @min(@intFromEnum(self), n - 1);
        return @enumFromInt((at + n + @as(usize, if (dir > 0) 1 else n - 1)) % n);
    }
};

/// One of the two that are inside the program.
pub fn builtin(gpa: std.mem.Allocator, l: Layout) LoadError!Keymap {
    return if (l == .sidwizard) loadSlice(gpa, @embedFile("keymap_sidwizard")) else default();
}

pub const LoadError = error{ KeymapParse, KeymapNotFound, KeymapRead, BadKeyToken, OutOfMemory };

/// Parse a layout from ZON text and overlay it on the built-in default.
pub fn loadSlice(gpa: std.mem.Allocator, src: [:0]const u8) LoadError!Keymap {
    var diag: std.zon.parse.Diagnostics = .{};
    defer diag.deinit(gpa);
    // Raw crossed std.zon's default comptime budget at 23 fields; s63
    // took it to 60 and the parser wanted the room again
    @setEvalBranchQuota(24000);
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
        if (comptime std.mem.eql(u8, field.name, "name") or isRetired(field.name)) continue;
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
    ) catch |err| return switch (err) {
        // a file that is not there is not a parse error (s123: `--keys
        // missing.zon` used to report `error.KeymapParse`)
        error.FileNotFound => error.KeymapNotFound,
        error.OutOfMemory => error.OutOfMemory,
        else => error.KeymapRead,
    };
    defer gpa.free(src);
    return loadSlice(gpa, src);
}

// ------------------------------------------------------------------ tests

test "SID-Wizard's layout is inside the program, the file in keymaps/, and has its whole F-row" {
    const gpa = std.testing.allocator;
    const km = try builtin(gpa, .sidwizard);
    try std.testing.expectEqualDeep(try loadFile(gpa, "keymaps/sidwizard.zon"), km);
    for ([_]struct { SpecialKey, Action }{
        .{ .f1, .play_start },    .{ .f2, .play_resume }, .{ .f3, .play_pattern },
        .{ .f4, .stop },          .{ .f5, .page_pattern }, .{ .f6, .page_song },
        .{ .f7, .page_rack },     .{ .f8, .page_project }, .{ .f9, .page_project },
        .{ .f10, .project_save }, .{ .shift_f4, .page_mixer }, .{ .shift_f3, .page_viz },
    }) |c| try std.testing.expectEqual(c[1], km.action(.{ .special = c[0] }).?);
    // no command the default can reach is out of reach here
    const imp = default();
    for (std.enums.values(Action)) |a| {
        switch (a) {
            // F3 plays the pattern there, as in SID-Wizard: SAMPLES is one of F7's lists
            .page_samples, .open_sample => try std.testing.expectEqualStrings("", km.labelAll(a)),
            else => if (imp.label(a).len > 0) try std.testing.expect(km.label(a).len > 0),
        }
    }
    try std.testing.expectEqualStrings("G ^F3", km.labelAll(.pulse_toggle));
    try std.testing.expectEqualDeep(imp, try builtin(gpa, .impulse));
}

test "the layouts are a ring, with the user's own when there is a file" {
    try std.testing.expectEqual(Layout.sidwizard, Layout.impulse.step(1, false));
    try std.testing.expectEqual(Layout.impulse, Layout.sidwizard.step(1, false));
    try std.testing.expectEqual(Layout.own, Layout.sidwizard.step(1, true));
    try std.testing.expectEqual(Layout.own, Layout.impulse.step(-1, true));
    try std.testing.expectEqual(Layout.impulse, Layout.own.step(1, true));
    try std.testing.expectEqual(Layout.sidwizard, Layout.byName("SID-Wizard").?);
    try std.testing.expectEqual(Layout.sidwizard, Layout.byName("sidwizard").?);
    try std.testing.expectEqual(@as(?Layout, null), Layout.byName("keys.zon"));
}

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
    try std.testing.expectEqual(Action.open_instrument, km.action(.{ .special = .ctrl_f4 }).?);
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

// THE F-ROW IS IMPULSE TRACKER'S (s63). One test per key IT defines,
// because "closest match to IT" is a promise about muscle memory and
// muscle memory is exactly what a silent rebinding breaks.
test "default layout: the F-row means what Impulse Tracker means" {
    const km = default();
    // the page jumps: F2 pattern, F4 the lists, F11 orders, F12 setup
    try std.testing.expectEqual(Action.page_pattern, km.action(.{ .special = .f2 }).?);
    try std.testing.expectEqual(Action.page_rack, km.action(.{ .special = .f4 }).?);
    try std.testing.expectEqual(Action.page_song, km.action(.{ .special = .f11 }).?);
    try std.testing.expectEqual(Action.page_project, km.action(.{ .special = .f12 }).?);
    // ... and the two that a Mac does not keep for itself (XXXV.3)
    try std.testing.expectEqual(Action.page_song, km.action(.{ .special = .shift_f2 }).?);
    try std.testing.expectEqual(Action.page_mixer, km.action(.{ .special = .shift_f4 }).?);
    try std.testing.expectEqualStrings("F11", km.label(.page_song));
    // ... and XXXV.5's two
    try std.testing.expectEqual(Action.page_viz, km.action(.{ .special = .shift_f3 }).?);
    try std.testing.expectEqual(Action.sid_timing, km.action(.{ .special = .shift_f12 }).?);
    // F3 = the sample list, ^F3 its library; the pulse has no key
    try std.testing.expectEqual(Action.page_samples, km.action(.{ .special = .f3 }).?);
    try std.testing.expectEqual(Action.open_sample, km.action(.{ .special = .ctrl_f3 }).?);
    try std.testing.expectEqualStrings("", km.labelAll(.pulse_toggle));
    // ALT+F1..F8 = mute channels 1-8, the row under IT's ALT+F9/F10
    try std.testing.expectEqual(Action.chan_mute_1, km.action(.{ .special = .alt_f1 }).?);
    try std.testing.expectEqual(Action.chan_mute_8, km.action(.{ .special = .alt_f8 }).?);
    try std.testing.expectEqual(Action.chan_mute, km.action(.{ .special = .alt_f9 }).?);
    try std.testing.expectEqual(Action.chan_solo, km.action(.{ .special = .alt_f10 }).?);
    // the modified twins IT puts on the same verbs
    try std.testing.expectEqual(Action.pattern_length, km.action(.{ .special = .ctrl_f2 }).?);
    try std.testing.expectEqual(Action.open_instrument, km.action(.{ .special = .ctrl_f4 }).?);
    try std.testing.expectEqual(Action.play_start, km.action(.{ .special = .ctrl_f5 }).?);
    try std.testing.expectEqual(Action.play_row, km.action(.{ .special = .ctrl_f6 }).?);
    try std.testing.expectEqual(Action.play_row, km.action(.{ .special = .shift_f6 }).?);
    try std.testing.expectEqual(Action.export_audio, km.action(.{ .special = .shift_f10 }).?);
    // ... and the DUET verbs that moved off the F-row to make room
    try std.testing.expectEqual(Action.split_toggle, km.action(.{ .ctrl = 't' }).?);
    try std.testing.expectEqual(Action.reload_keys, km.action(.{ .ctrl = 'k' }).?);
    // the keys they left are IT's now, not silently double-bound
    try std.testing.expectEqual(Action.page_rack, km.action(.{ .special = .f4 }).?);
    try std.testing.expectEqual(Action.page_project, km.action(.{ .special = .f12 }).?);
    // ^ is the Ctrl glyph everywhere, including on an F-key; ALT and
    // SHIFT stay spelled out
    try std.testing.expectEqualStrings("I ^F4", km.labelAll(.open_instrument));
    try std.testing.expectEqualStrings("L ^F2", km.labelAll(.pattern_length));
    try std.testing.expectEqualStrings("^E SHIFT+F10", km.labelAll(.export_audio));
    try std.testing.expectEqualStrings("^M ALT+F9", km.labelAll(.chan_mute));
    try std.testing.expectEqualStrings("F5 ^F5", km.labelAll(.play_start));
    try std.testing.expectEqualStrings("F4", km.label(.page_rack));
    try std.testing.expectEqualStrings("^T", km.label(.split_toggle));
}

// A layout file that cannot reach an action is a hole in the layout
// (IX.3/IX.4 shipped with four). The enum is the contract; `Raw` has to
// spell every one of its names.
test "every action has a field in the on-disk shape" {
    inline for (@typeInfo(Action).@"enum".fields) |f| {
        if (!@hasField(Raw, f.name)) {
            std.debug.print("keymap: Raw has no field for .{s}\n", .{f.name});
            return error.ActionNotBindable;
        }
    }
}

test "modified F-keys parse, rebind and unbind like any other key" {
    const gpa = std.testing.allocator;
    const km = try loadSlice(gpa,
        \\.{
        \\    .zone_next = "shift+f3",
        \\    .page_rack = "ctrl+f12",
        \\    .chan_mute_3 = "none",
        \\}
    );
    try std.testing.expectEqual(Action.zone_next, km.action(.{ .special = .shift_f3 }).?);
    try std.testing.expectEqual(Action.page_rack, km.action(.{ .special = .ctrl_f12 }).?);
    try std.testing.expectEqualStrings("^F12", km.label(.page_rack));
    try std.testing.expectEqualStrings("SHIFT+F3", km.label(.zone_next));
    // the keys they came from are free again
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .special = .f4 }));
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .special = .alt_f3 }));
    // ... and the ALT row's other seven are untouched
    try std.testing.expectEqual(Action.chan_mute_4, km.action(.{ .special = .alt_f4 }).?);
}

test "XXXV.5: both layouts have the two new keys, and a file that uses one keeps it" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "keymaps/impulse.zon", "keymaps/sidwizard.zon" }) |path| {
        const km = try loadFile(gpa, path);
        try std.testing.expectEqual(Action.page_viz, km.action(.{ .special = .shift_f3 }).?);
        try std.testing.expectEqual(Action.sid_timing, km.action(.{ .special = .shift_f12 }).?);
        try std.testing.expectEqualStrings("SHIFT+F3", km.labelAll(.page_viz));
        try std.testing.expectEqualStrings("SHIFT+F12", km.labelAll(.sid_timing));
    }
    const km = try loadSlice(gpa,
        \\.{ .stop = "f8,shift+f3", .rewind = "shift+f12" }
    );
    try std.testing.expectEqual(Action.stop, km.action(.{ .special = .shift_f3 }).?);
    try std.testing.expectEqual(Action.rewind, km.action(.{ .special = .shift_f12 }).?);
    try std.testing.expectEqualStrings("", km.label(.page_viz));
    try std.testing.expectEqualStrings("", km.label(.sid_timing));
    // ... and says where the new ones shall be
    const moved = try loadSlice(gpa,
        \\.{ .stop = "shift+f3", .page_viz = "shift+f5", .sid_timing = "none" }
    );
    try std.testing.expectEqual(Action.page_viz, moved.action(.{ .special = .shift_f5 }).?);
    try std.testing.expectEqual(@as(?Action, null), moved.action(.{ .special = .shift_f12 }));
}

test "a layout file that uses F3 or CTRL+F3 keeps them, whatever they are in the default" {
    const gpa = std.testing.allocator;
    const km = try loadSlice(gpa,
        \\.{ .pulse_toggle = "f3", .stop = "f8,ctrl+f3" }
    );
    try std.testing.expectEqual(Action.pulse_toggle, km.action(.{ .special = .f3 }).?);
    try std.testing.expectEqual(Action.stop, km.action(.{ .special = .ctrl_f3 }).?);
    try std.testing.expectEqualStrings("F3", km.label(.pulse_toggle));
    try std.testing.expectEqualStrings("", km.labelAll(.page_samples));
    try std.testing.expectEqualStrings("", km.labelAll(.open_sample));
    // ... and says where the samples shall be
    const moved = try loadSlice(gpa,
        \\.{ .play_pattern = "f3", .page_samples = "ctrl+f7" }
    );
    try std.testing.expectEqual(Action.page_samples, moved.action(.{ .special = .ctrl_f7 }).?);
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

// THE SCREEN CANNOT NAME A KEY THAT DOES NOT REACH IT (s63). Before
// this, a layout that took F2 for the transport left the help popup
// printing "F2  go to the PATTERN editor" beside "F2  resume" — both
// in good faith, one of them false.
test "a stolen key stops being printed by the action that lost it" {
    const gpa = std.testing.allocator;
    const km = try loadSlice(gpa,
        \\.{ .play_resume = "f2", .stop = "f4" }
    );
    try std.testing.expectEqual(Action.play_resume, km.action(.{ .special = .f2 }).?);
    try std.testing.expectEqual(Action.stop, km.action(.{ .special = .f4 }).?);
    // the two jumps that lost their keys now read as unbound, which is
    // exactly what they are — the help prints "(unbound)" for them
    try std.testing.expectEqualStrings("", km.label(.page_pattern));
    try std.testing.expectEqualStrings("", km.labelAll(.page_rack));

    // ... and an action that keeps its OTHER keys keeps naming those
    const km2 = try loadSlice(gpa,
        \\.{ .grid_cycle = "f9" }
    );
    try std.testing.expectEqual(Action.grid_cycle, km2.action(.{ .special = .f9 }).?);
    try std.testing.expectEqual(Action.open_file, km2.action(.{ .char = 'o' }).?);
    try std.testing.expectEqualStrings("O ^O", km2.labelAll(.open_file));
    try std.testing.expectEqualStrings("O", km2.label(.open_file));
}

test "two keys that belong together read as one word, off the layout" {
    const gpa = std.testing.allocator;
    var buf: [PAIR_MAX]u8 = undefined;
    const km = default();
    try std.testing.expectEqualStrings("ALT+LEFT/RIGHT", km.pair(.zone_prev, .zone_next, &buf));
    try std.testing.expectEqualStrings("F2/F4", km.pair(.page_pattern, .page_rack, &buf));
    try std.testing.expectEqualStrings("+/-", km.pair(.pattern_next, .pattern_prev, &buf));
    const other = try loadSlice(gpa,
        \\.{ .zone_prev = "ctrl+left", .zone_next = "alt+right" }
    );
    try std.testing.expectEqualStrings("^LEFT/ALT+RIGHT", other.pair(.zone_prev, .zone_next, &buf));
    const one = try loadSlice(gpa,
        \\.{ .zone_prev = "none" }
    );
    try std.testing.expectEqualStrings("ALT+RIGHT", one.pair(.zone_prev, .zone_next, &buf));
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

test "a layout with retired actions keeps every other key, and they take none" {
    const gpa = std.testing.allocator;
    const km = try loadSlice(gpa,
        \\.{
        \\    .name = "old",
        \\    .stop = "f4",
        \\    .sysclip_menu = "alt+shift+x,alt+x",
        \\    .sysclip_copy = "alt+c",
        \\    .sysclip_cut = "alt+shift+z",
        \\    .sysclip_paste = "alt+shift+p",
        \\    .sysclip_mix = "none",
        \\    .sysclip_translate = "hyper+q",
        \\    .block_mix = "alt+shift+m",
        \\}
    );
    // the user's own two
    try std.testing.expectEqualStrings("old", km.name());
    try std.testing.expectEqual(Action.stop, km.action(.{ .special = .f4 }).?);
    try std.testing.expectEqual(Action.block_mix, km.action(.{ .alt_shift = 'm' }).?);
    // the retired ones: no key of theirs does anything, and one they share
    // with a living action is still that action's
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .alt_shift = 'x' }));
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .alt = 'x' }));
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .alt_shift = 'z' }));
    try std.testing.expectEqual(Action.block_copy, km.action(.{ .alt = 'c' }).?);
    try std.testing.expectEqual(Action.clip_history, km.action(.{ .alt_shift = 'p' }).?);
    // ... and no retired name is an action again
    for (RETIRED) |name| try std.testing.expect(std.meta.stringToEnum(Action, name) == null);
}

test "XXXV.8: ALT+UP and ALT+DOWN are no action's, and IT CHANNELS takes any other key" {
    const gpa = std.testing.allocator;
    const none = [_]Action{ .it_chans_more, .it_chans_less };
    var kms = [_]Keymap{
        default(),
        try loadFile(gpa, "keymaps/impulse.zon"),
        try loadFile(gpa, "keymaps/sidwizard.zon"),
        // a copy of the old impulse.zon, and one that spells them its own way
        try loadSlice(gpa,
            \\.{ .it_chans_more = "alt+up", .it_chans_less = "alt+down", .stop = "f4" }
        ),
        try loadSlice(gpa,
            \\.{ .it_chans_more = "ALT+Up", .rewind = "Alt+Down", .stop = "f4" }
        ),
    };
    for (&kms) |*km| for (none) |a| {
        try std.testing.expectEqualStrings("", km.label(a));
        try std.testing.expectEqualStrings("", km.labelAll(a));
    };
    for (kms[3..]) |*km| try std.testing.expectEqual(Action.stop, km.action(.{ .special = .f4 }).?);
    try std.testing.expectEqualStrings("", kms[4].label(.rewind));
    // beside another key the other one is the action's, and its label
    const km = try loadSlice(gpa,
        \\.{ .it_chans_more = "alt+up,ctrl+f7", .it_chans_less = "alt+left" }
    );
    try std.testing.expectEqual(Action.it_chans_more, km.action(.{ .special = .ctrl_f7 }).?);
    try std.testing.expectEqualStrings("^F7", km.labelAll(.it_chans_more));
    try std.testing.expectEqual(Action.it_chans_less, km.action(.{ .special = .alt_left }).?);
    try std.testing.expectEqualStrings("", km.label(.zone_prev));
}

test "the built-in layout leaves the freed chords free" {
    const km = default();
    for ("cmtvxz") |ch| try std.testing.expectEqual(@as(?Action, null), km.action(.{ .alt_shift = ch }));
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .alt = 'x' }));
}

test "ctrl chords rebind through the overlay" {
    const gpa = std.testing.allocator;
    const km = try loadSlice(gpa,
        \\.{ .pulse_toggle = "ctrl+g", .rewind = "none" }
    );
    try std.testing.expectEqual(Action.pulse_toggle, km.action(.{ .ctrl = 'g' }).?);
    // it has no key of its own to lose: F3 stays the samples'
    try std.testing.expectEqual(Action.page_samples, km.action(.{ .special = .f3 }).?);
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

test "XII: the alt letters are their own row, and THE MARK lives there" {
    var km = default();
    // THE FINDING THAT SHAPED XII: DUET bound the alt F-keys and the
    // alt arrows, and not one alt LETTER — so IT's block vocabulary
    // (which spends all 26) could land whole, with nothing moved out of
    // its way. These five are IT's own, letter for letter.
    try std.testing.expectEqual(Action.mark_begin, km.action(.{ .alt = 'b' }).?);
    try std.testing.expectEqual(Action.mark_end, km.action(.{ .alt = 'e' }).?);
    try std.testing.expectEqual(Action.mark_ladder, km.action(.{ .alt = 'd' }).?);
    try std.testing.expectEqual(Action.mark_column, km.action(.{ .alt = 'l' }).?);
    try std.testing.expectEqual(Action.mark_clear, km.action(.{ .alt = 'u' }).?);
    try std.testing.expectEqualStrings("ALT+D", km.label(.mark_ladder));
    // the SHIFTED row holds exactly IT's octave pair — Alt-Q/Alt-A move
    // a semitone, their shifted twins an octave, and the two rows are
    // different keys rather than one key with a flag
    try std.testing.expectEqual(Action.block_semi_up, km.action(.{ .alt = 'q' }).?);
    try std.testing.expectEqual(Action.block_oct_up, km.action(.{ .alt_shift = 'q' }).?);
    try std.testing.expectEqual(Action.block_semi_down, km.action(.{ .alt = 'a' }).?);
    try std.testing.expectEqual(Action.block_oct_down, km.action(.{ .alt_shift = 'a' }).?);
    try std.testing.expectEqualStrings("ALT+SHIFT+Q", km.label(.block_oct_up));
    // ... and the bare letters are all still the piano's
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .char = 'd' }));

    const bare_b = km.action(.{ .char = 'b' });
    try km.bind(.help, "alt+b,alt+shift+q");
    try std.testing.expectEqual(Action.help, km.action(.{ .alt = 'b' }).?);
    try std.testing.expectEqual(Action.help, km.action(.{ .alt_shift = 'q' }).?);
    // two ROWS, not one row with a flag: taking alt+shift+q for `help`
    // left alt+q exactly where it was (IT's semitone), and taking alt+b
    // left alt+shift+b unbound
    try std.testing.expectEqual(Action.block_semi_up, km.action(.{ .alt = 'q' }).?);
    try std.testing.expectEqual(@as(?Action, null), km.action(.{ .alt_shift = 'b' }));
    // ... and the bare letter is untouched — it still belongs to the
    // piano and the FX alphabet, which is the whole reason alt got its
    // own KeyType instead of a flag on .Char
    try std.testing.expectEqual(bare_b, km.action(.{ .char = 'b' }));
    try std.testing.expectEqualStrings("ALT+B", km.label(.help));

    // the alt F-row and the alt arrows still parse as their specials —
    // "alt+f9" is six characters, the letter row is five
    try std.testing.expectEqual(Action.chan_mute, km.action(.{ .special = .alt_f9 }).?);
    try std.testing.expectEqual(Action.zone_next, km.action(.{ .special = .alt_right }).?);

    // taking a key relabels whoever lost it, through the new tables too
    try km.bind(.stop, "alt+b");
    try std.testing.expectEqual(Action.stop, km.action(.{ .alt = 'b' }).?);
    try std.testing.expectEqualStrings("ALT+SHIFT+Q", km.label(.help));

    // and a layout file can spell both rows
    const gpa = std.testing.allocator;
    const over = try loadSlice(gpa,
        \\.{ .undo = "alt+u", .redo = "alt+shift+u" }
    );
    try std.testing.expectEqual(Action.undo, over.action(.{ .alt = 'u' }).?);
    try std.testing.expectEqual(Action.redo, over.action(.{ .alt_shift = 'u' }).?);
}
