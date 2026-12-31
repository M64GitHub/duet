//! THE BOUNCE's popup reducer (M18, I.4b) — the sixth movy-free
//! reducer. Owns the popup's state machine (SETUP → RUNNING →
//! DONE/FAILED), the SETUP form (widgets.Form for focus, the mm:ss
//! microwave entry for LENGTH), and the armed-ESC abort. Everything
//! the render itself needs lives in bounce.Job — main steps it in the
//! frame loop and mirrors progress back in here for the draw.
//!
//! The house rules: keys come in as widgets.FormKey (main translates
//! movy once), effects go out as VALUES the apply site interprets,
//! and no undo push lives in here (nothing here is an edit — export
//! settings are the chan_hop class: saved for comfort in I.4d, never
//! travelled through ^U).

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const widgets = @import("widgets.zig");
const Tail = @import("bounceedit.zig").Tail; // BOUNCE BLOCK's steps and words
const wav = duet.audio.wav;

/// ESC while running ARMS the abort; a second ESC inside this many UI
/// frames fires it. Frame-counted — deterministic, so ptydrive can
/// prove both the arming hint and the abort.
pub const ARM_FRAMES: u32 = 120; // ~2 s at 60 fps

/// The waveform-envelope bar's slot count = the popup's inner width.
pub const ENV_W: usize = 52;

pub const NAME_MAX = widgets.TEXT_MAX; // 26 — the IT name width, plenty

pub const Phase = enum { setup, running, done, failed };
pub const WriteMode = enum { mix, stems, both };

pub const Wid = enum(u8) { file, length, fade, tail, room, format, write, render, close };

pub const FORM_WIDGETS = [_]widgets.FormWidget{
    .{ .id = @intFromEnum(Wid.file), .kind = .text, .row = 0, .col = 0 },
    .{ .id = @intFromEnum(Wid.length), .kind = .num, .row = 1, .col = 0 },
    .{ .id = @intFromEnum(Wid.fade), .kind = .num, .row = 1, .col = 1 },
    .{ .id = @intFromEnum(Wid.tail), .kind = .cycle, .row = 1, .col = 2 },
    // the popup's RINGS (s59), TAIL and these three: `.cycle`, not `.button` — their
    // label IS their value, so SHIFT+arrows step them like the LENGTH
    // and FADE numbers beside them, and ENTER keeps its forward walk
    .{ .id = @intFromEnum(Wid.room), .kind = .cycle, .row = 2, .col = 0 },
    .{ .id = @intFromEnum(Wid.format), .kind = .cycle, .row = 2, .col = 1 },
    .{ .id = @intFromEnum(Wid.write), .kind = .cycle, .row = 3, .col = 0 },
    .{ .id = @intFromEnum(Wid.render), .kind = .button, .row = 4, .col = 0 },
    .{ .id = @intFromEnum(Wid.close), .kind = .button, .row = 4, .col = 1 },
};

/// What the apply site must do. The reducer never touches a Session.
pub const Effect = enum { start, abort, close };

/// One console strip the stems checklist can tick — the mixer's own
/// unit (M18): a pure-PCM channel, a whole chip, (XIII.b+) one of
/// DUST's slots, or (XIV.b+) one of DUSK's — each a whole strip.
pub const StripKind = enum(u2) { chan, chip, syn, dusk };
pub const StripInfo = struct {
    kind: StripKind,
    idx: u8,
    /// saved-muted (chan_pan bit 7 / sid_mute) — starts unticked, says why
    muted: bool = false,
    /// no cells anywhere — starts unticked
    empty: bool = false,
};
/// 52 channels + 4 chips + DUST's 4 + DUSK's 8 as a BUFFER bound. The
/// REACHABLE count stays ≤ 56 (the u64 `stems_sel` is safe): arming
/// any DUSK slot caps the IT side at 40 columns and any DUST slot at
/// 48 (`itCap`), so the kinds can never all be full at once.
pub const MAX_STRIPS = 68;

/// Facts frozen at popup open (the transport stops at RENDER, the
/// popup is modal, so nothing here can change underneath).
pub const OpenCtx = struct {
    /// default file stem (no extension) — the session's own name
    name: []const u8 = "untitled",
    /// the song screen's clock (songview.timelineOf), 0 = unknown
    est_secs: u32 = 0,
    /// where the file goes when that is not beside the song: "in Documents"
    into: []const u8 = "",
    /// pure-SWM session: loops forever, AUTO is not on the menu
    swm_only: bool = false,
    room_armed: bool = false,
    /// What the WAV leaves out (XXXV.5b): a SID's, DUST's, DUSK's or a
    /// return strip's MUTE, and every SOLO. Neither is saved with the song.
    strip_muted: bool = false,
    solo_on: bool = false,
    /// the console's strip list, in its own order (CH.. then SIDs)
    strips: [MAX_STRIPS]StripInfo = undefined,
    strip_count: u8 = 0,
};

/// Progress mirror, filled by main between job steps (same thread).
pub const Run = struct {
    frames: u64 = 0,
    total_frames: u64 = 1,
    /// false = the total is the song clock's ESTIMATE (AUTO): the bar
    /// clamps at 99% and the time column keeps counting honestly.
    exact: bool = true,
    stem_idx: u16 = 0, // 0 = the mix
    stem_count: u16 = 0, // 0 = mix-only bounce
    /// the waveform being born: per-slot peak, 0..255
    env: [ENV_W]u8 = @splat(0),
    /// wall-clock ns at start (main stamps it; the reducer never asks
    /// the clock — determinism is the whole point of the design)
    t0_ns: i128 = 0,
    /// times-realtime, refreshed by main each frame (dumps seed it)
    xrt: f32 = 0,
    /// what this part IS: "MIX" or the stem's own label
    stem_label: [8]u8 = @splat(' '),
    stem_label_len: usize = 0,

    pub fn setStemLabel(self: *Run, s: []const u8) void {
        self.stem_label_len = @min(s.len, self.stem_label.len);
        @memcpy(self.stem_label[0..self.stem_label_len], s[0..self.stem_label_len]);
    }
    pub fn stemLabel(self: *const Run) []const u8 {
        return self.stem_label[0..self.stem_label_len];
    }
};

pub const Receipt = struct {
    ok: bool = false,
    aborted: bool = false,
    frames: u64 = 0,
    peak: f32 = 0,
    clips: u64 = 0,
    gr_comp_db: f32 = 0,
    gr_lim_db: f32 = 0,
    bytes: u64 = 0,
    files: u16 = 1,
    xrt: f32 = 0, // times-realtime the bounce ran at
    /// stems were part of the bounce (the receipt names the dynamics rule)
    stems: bool = false,
    msg: [48]u8 = @splat(' '),
    msg_len: usize = 0,

    pub fn message(self: *const Receipt) []const u8 {
        return self.msg[0..self.msg_len];
    }
    pub fn setMessage(self: *Receipt, s: []const u8) void {
        self.msg_len = @min(s.len, self.msg.len);
        @memcpy(self.msg[0..self.msg_len], s[0..self.msg_len]);
    }
};

pub const State = struct {
    phase: Phase = .setup,
    form: widgets.Form = .{ .widgets = &FORM_WIDGETS },

    name: [NAME_MAX]u8 = @splat(' '),
    name_len: usize = 0,
    len_auto: bool = true,
    len_secs: u32 = 180,
    fade_secs: u32 = 0,
    /// How long the song rings on after its own end (XXXV.5b). It stays as
    /// set while DUET runs and is not in the project: `open` keeps it.
    tail: Tail = .two,
    with_room: bool = true,
    format: wav.Format = .pcm16,
    write_mode: WriteMode = .mix,

    /// stems checklist: bit per ctx strip index
    stems_sel: u64 = 0,
    stems_cur: u8 = 0,
    in_stems: bool = false,

    ctx: OpenCtx = .{},
    run: Run = .{},
    rc: Receipt = .{},
    /// frame the abort was armed on +1 (0 = not armed)
    abort_armed: u32 = 0,

    pub fn open(st: *State, ctx: OpenCtx) void {
        const tail = st.tail;
        st.* = .{ .ctx = ctx, .tail = tail };
        st.name_len = @min(ctx.name.len, NAME_MAX);
        @memcpy(st.name[0..st.name_len], ctx.name[0..st.name_len]);
        if (st.name_len == 0) {
            const u = "untitled";
            st.name_len = u.len;
            @memcpy(st.name[0..u.len], u);
        }
        // a looping SWM has no natural end: manual length, 3:00 default
        if (ctx.swm_only or ctx.est_secs == 0) st.len_auto = false;
        // stems default: everything that can sound — saved-muted and
        // empty strips start unticked, and the list says why
        for (0..ctx.strip_count) |i| {
            const sp = ctx.strips[i];
            if (!sp.muted and !sp.empty)
                st.stems_sel |= @as(u64, 1) << @intCast(i);
        }
    }

    pub fn selCount(st: *const State) u8 {
        return @popCount(st.stems_sel);
    }

    pub fn nameSlice(st: *const State) []const u8 {
        return st.name[0..st.name_len];
    }

    /// The length the RENDER button would use, in seconds. AUTO backs
    /// itself with the 10:00 safety cap (the CLI's own default).
    pub fn capSecs(st: *const State) u32 {
        return if (st.len_auto) 600 else st.len_secs;
    }

    /// A song that ends by itself has a tail. A typed LENGTH is the whole
    /// file, and a lone SWM has no other: TAIL is grey there.
    pub fn hasTail(st: *const State) bool {
        return st.len_auto;
    }

    /// The tail RENDER would add, in frames.
    pub fn tailFrames(st: *const State, rate: u32) u64 {
        return if (st.hasTail()) st.tail.frames(rate) else 0;
    }

    /// What he hears and the WAV does not: "" = nothing.
    pub fn notInWav(st: *const State) []const u8 {
        const c = &st.ctx;
        if (c.strip_muted and c.solo_on) return "in the WAV a strip's MUTE and a SOLO do not count";
        if (c.strip_muted) return "in the WAV a strip's MUTE does not count";
        if (c.solo_on) return "in the WAV a SOLO does not count";
        return "";
    }

    pub fn key(st: *State, k: widgets.FormKey, frame: u32) ?Effect {
        switch (st.phase) {
            .setup => return st.setupKey(k),
            .running => switch (k) {
                .esc => {
                    if (st.abort_armed != 0 and frame + 1 -% st.abort_armed <= ARM_FRAMES) {
                        st.abort_armed = 0;
                        return .abort;
                    }
                    st.abort_armed = frame + 1;
                    return null;
                },
                else => return null,
            },
            .done, .failed => switch (k) {
                .enter, .esc => return .close,
                else => return null,
            },
        }
    }

    pub fn abortArmed(st: *const State, frame: u32) bool {
        return st.abort_armed != 0 and frame + 1 -% st.abort_armed <= ARM_FRAMES;
    }

    /// FORM_WIDGETS index of RENDER — the checklist exits DOWN onto it
    /// (pinned by a test below).
    const RENDER_INDEX: usize = 7;

    /// THE POPUP'S RINGS, one step. `dir` is which way to walk:
    /// ENTER's forward (+1), or whichever way a SHIFT+arrow points. ROOM
    /// and FORMAT hold two stops each, so a direction cannot change what
    /// they do — WRITE holds three and reads backwards as MIX >
    /// MIX+STEMS > STEMS, which is the point of having the key at all.
    fn stepSwitch(st: *State, id: Wid, dir: i8) void {
        switch (id) {
            .tail => if (st.hasTail()) {
                st.tail = st.tail.step(dir);
            },
            .room => st.with_room = !st.with_room,
            .format => st.format = if (st.format == .pcm16) .float32 else .pcm16,
            .write => st.write_mode = if (dir >= 0) switch (st.write_mode) {
                .mix => .stems,
                .stems => .both,
                .both => .mix,
            } else switch (st.write_mode) {
                .mix => .both,
                .both => .stems,
                .stems => .mix,
            },
            else => {},
        }
    }

    fn setupKey(st: *State, k: widgets.FormKey) ?Effect {
        if (st.in_stems) return st.stemsKey(k);
        const focus: Wid = @enumFromInt(st.form.focused().id);
        // DOWN from WRITE dives into the checklist when stems are on
        if (k == .down and focus == .write and st.write_mode != .mix and
            st.ctx.strip_count > 0)
        {
            st.in_stems = true;
            return null;
        }
        // BACKSPACE on an idle LENGTH = back to AUTO (the '0' commit
        // says the same; both spellings on the hint line)
        if (k == .backspace and focus == .length and st.form.num_len == 0 and
            !st.form.editing and !st.ctx.swm_only and st.ctx.est_secs != 0)
        {
            st.len_auto = true;
            return null;
        }
        switch (st.form.key(k)) {
            .none => if (k == .esc) return .close,
            .moved => {},
            .activated => |id| switch (@as(Wid, @enumFromInt(id))) {
                .render => return .start,
                .close => return .close,
                // ENTER is the FORWARD walk of the same rings the
                // `.cycled` arm below steps in either direction
                .tail, .room, .format, .write => st.stepSwitch(@enumFromInt(id), 1),
                else => {},
            },
            .num_commit => |nc| switch (@as(Wid, @enumFromInt(nc.id))) {
                .length => {
                    if (nc.val == 0) {
                        if (!st.ctx.swm_only and st.ctx.est_secs != 0) st.len_auto = true;
                    } else {
                        st.len_secs = decodeTime(nc.val);
                        st.len_auto = false;
                    }
                },
                .fade => st.fade_secs = @min(nc.val, 30),
                else => {},
            },
            .num_adjust => |na| switch (@as(Wid, @enumFromInt(na.id))) {
                .length => {
                    const base: i64 = if (st.len_auto)
                        @max(1, st.ctx.est_secs)
                    else
                        st.len_secs;
                    st.len_secs = @intCast(std.math.clamp(base + na.delta, 1, 99 * 60 + 59));
                    st.len_auto = false;
                },
                .fade => {
                    const base: i64 = st.fade_secs;
                    st.fade_secs = @intCast(std.math.clamp(base + na.delta, 0, 30));
                },
                else => {},
            },
            // SHIFT+arrows on a ring: the SIGN is the direction. ROOM
            // and FMT have two stops, so either way flips them; WRITE
            // has three and walks both ways round (s59).
            .cycled => |cy| st.stepSwitch(@enumFromInt(cy.id), if (cy.delta >= 0) 1 else -1),
            .edit_begin => st.form.startEdit(st.nameSlice()),
            .text_commit => {
                const s = st.form.editText();
                st.name_len = 0;
                for (s) |ch| {
                    if (ch == '/' or ch == 0) continue; // names, not paths
                    st.name[st.name_len] = ch;
                    st.name_len += 1;
                }
                // an all-spaces or emptied name falls back
                if (std.mem.trim(u8, st.nameSlice(), " ").len == 0) {
                    const u = "untitled";
                    st.name_len = u.len;
                    @memcpy(st.name[0..u.len], u);
                }
            },
            .text_cancel => {},
        }
        return null;
    }

    /// The checklist's own alphabet: SPACE/ENTER tick, A all, N none,
    /// I invert; arrows walk the 8-wide grid, UP off the top returns
    /// to WRITE, DOWN off the bottom lands on RENDER.
    fn stemsKey(st: *State, k: widgets.FormKey) ?Effect {
        const n = st.ctx.strip_count;
        const all_bits: u64 = if (n >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(n)) - 1;
        switch (k) {
            .esc => st.in_stems = false,
            .left => st.stems_cur -|= 1,
            .right => st.stems_cur = @min(st.stems_cur + 1, n -| 1),
            .up => {
                if (st.stems_cur < 8) st.in_stems = false else st.stems_cur -= 8;
            },
            .down => {
                if (@as(usize, st.stems_cur) + 8 >= n) {
                    st.in_stems = false;
                    st.form.focus = RENDER_INDEX;
                } else st.stems_cur += 8;
            },
            .enter => st.stems_sel ^= @as(u64, 1) << @intCast(st.stems_cur),
            .char => |ch| switch (ch) {
                ' ' => st.stems_sel ^= @as(u64, 1) << @intCast(st.stems_cur),
                'a', 'A' => st.stems_sel = all_bits,
                'n', 'N' => st.stems_sel = 0,
                'i', 'I' => st.stems_sel = (~st.stems_sel) & all_bits,
                else => {},
            },
            else => {},
        }
        return null;
    }
};

/// The microwave rule: "312" is 3:12, "90" is 90 seconds, seconds
/// clamp to :59. One entry grammar for both spellings.
fn decodeTime(val: u32) u32 {
    if (val < 100) return @max(1, val);
    const mm = val / 100;
    const ss = @min(val % 100, 59);
    return @min(mm * 60 + ss, 99 * 60 + 59);
}

/// "3:24" — the one time face (buf needs 5+).
pub fn timeText(buf: []u8, secs: u64) []const u8 {
    const m = secs / 60;
    const s = secs % 60;
    return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ m, s }) catch buf[0..0];
}

// ------------------------------------------------------------- tests

const t = std.testing;

test "export: open fills the name and picks AUTO only when it can" {
    var st = State{};
    st.open(.{ .name = "moog", .est_secs = 204 });
    try t.expectEqualStrings("moog", st.nameSlice());
    try t.expect(st.len_auto);
    try t.expectEqual(@as(u32, 600), st.capSecs());

    st.open(.{ .name = "conga", .est_secs = 0, .swm_only = true });
    try t.expect(!st.len_auto);
    try t.expectEqual(@as(u32, 180), st.capSecs()); // the 3:00 default
}

test "export: the microwave length grammar, and 0/backspace mean AUTO" {
    var st = State{};
    st.open(.{ .name = "x", .est_secs = 100 });
    // walk DOWN to LENGTH, type 312 ENTER -> 3:12
    _ = st.key(.down, 0);
    try t.expectEqual(Wid.length, @as(Wid, @enumFromInt(st.form.focused().id)));
    _ = st.key(.{ .char = '3' }, 0);
    _ = st.key(.{ .char = '1' }, 0);
    _ = st.key(.{ .char = '2' }, 0);
    _ = st.key(.enter, 0);
    try t.expect(!st.len_auto);
    try t.expectEqual(@as(u32, 192), st.len_secs);
    // "90" is plain seconds
    _ = st.key(.{ .char = '9' }, 0);
    _ = st.key(.{ .char = '0' }, 0);
    _ = st.key(.enter, 0);
    try t.expectEqual(@as(u32, 90), st.len_secs);
    // "0" -> AUTO again; BACKSPACE idle does the same
    _ = st.key(.{ .char = '0' }, 0);
    _ = st.key(.enter, 0);
    try t.expect(st.len_auto);
    _ = st.key(.{ .char = '4' }, 0);
    _ = st.key(.enter, 0);
    try t.expect(!st.len_auto);
    _ = st.key(.backspace, 0);
    try t.expect(st.len_auto);
    // nudges leave AUTO for the estimate's neighbourhood
    _ = st.key(.{ .adjust = 10 }, 0);
    try t.expect(!st.len_auto);
    try t.expectEqual(@as(u32, 110), st.len_secs);
}

test "XXXV.5b export: TAIL steps, stays as set, and is grey beside a typed LENGTH" {
    var st = State{};
    st.open(.{ .name = "x", .est_secs = 100 });
    try t.expectEqual(Tail.two, st.tail);
    try t.expectEqual(@as(u64, 96000), st.tailFrames(48000));
    _ = st.key(.down, 0); // LENGTH
    _ = st.key(.right, 0); // FADE
    _ = st.key(.right, 0); // TAIL
    try t.expectEqual(Wid.tail, @as(Wid, @enumFromInt(st.form.focused().id)));
    _ = st.key(.{ .adjust = -1 }, 0);
    _ = st.key(.{ .adjust = -1 }, 0);
    _ = st.key(.{ .adjust = -1 }, 0);
    try t.expectEqual(Tail.off, st.tail);
    try t.expectEqual(@as(u64, 0), st.tailFrames(48000));
    _ = st.key(.enter, 0);
    try t.expectEqual(Tail.half, st.tail);
    // another song, another window: as it was set
    st.open(.{ .name = "y", .est_secs = 5 });
    try t.expectEqual(Tail.half, st.tail);
    // a typed LENGTH is the length of the file: no tail, and no key moves it
    st.len_auto = false;
    try t.expectEqual(@as(u64, 0), st.tailFrames(48000));
    st.stepSwitch(.tail, 1);
    try t.expectEqual(Tail.half, st.tail);
    st.open(.{ .name = "z", .est_secs = 0, .swm_only = true });
    try t.expect(!st.hasTail());
}

test "XXXV.5b export: the window names what the WAV leaves out, and only that" {
    var st = State{};
    st.open(.{ .name = "x", .est_secs = 10 });
    try t.expectEqualStrings("", st.notInWav());
    st.ctx.strip_muted = true;
    try t.expect(std.mem.indexOf(u8, st.notInWav(), "MUTE") != null);
    try t.expect(std.mem.indexOf(u8, st.notInWav(), "SOLO") == null);
    st.ctx.solo_on = true;
    try t.expect(std.mem.indexOf(u8, st.notInWav(), "MUTE") != null);
    try t.expect(std.mem.indexOf(u8, st.notInWav(), "SOLO") != null);
    try t.expect(st.notInWav().len <= ENV_W); // the box's inner width
    st.ctx.strip_muted = false;
    try t.expect(std.mem.indexOf(u8, st.notInWav(), "MUTE") == null);
}

test "export: cycles — room, format, write" {
    var st = State{};
    st.open(.{ .name = "x", .est_secs = 10 });
    // ROOM sits on row 2 col 0
    _ = st.key(.down, 0);
    _ = st.key(.down, 0);
    try t.expectEqual(Wid.room, @as(Wid, @enumFromInt(st.form.focused().id)));
    try t.expect(st.with_room);
    _ = st.key(.enter, 0);
    try t.expect(!st.with_room);
    _ = st.key(.right, 0);
    _ = st.key(.enter, 0);
    try t.expectEqual(wav.Format.float32, st.format);
    _ = st.key(.down, 0);
    try t.expectEqual(Wid.write, @as(Wid, @enumFromInt(st.form.focused().id)));
    _ = st.key(.enter, 0);
    try t.expectEqual(WriteMode.stems, st.write_mode);
    _ = st.key(.enter, 0);
    try t.expectEqual(WriteMode.both, st.write_mode);
    _ = st.key(.enter, 0);
    try t.expectEqual(WriteMode.mix, st.write_mode);
}

// s59: the same three rings under SHIFT+arrows, which is the hand the
// LENGTH and FADE numbers beside them already answer to. The DOWN key
// still dives into the stems checklist — a nudge is not a move.
test "export: shift-arrows step the rings, and backwards" {
    var st = State{};
    st.open(.{ .name = "x", .est_secs = 10 });
    _ = st.key(.down, 0);
    _ = st.key(.down, 0); // ROOM
    _ = st.key(.{ .adjust = 1 }, 0);
    try t.expect(!st.with_room);
    _ = st.key(.{ .adjust = -1 }, 0); // two stops: either way flips
    try t.expect(st.with_room);
    _ = st.key(.right, 0); // FMT
    _ = st.key(.{ .adjust = -1 }, 0);
    try t.expectEqual(wav.Format.float32, st.format);
    _ = st.key(.down, 0); // WRITE — the three-stop ring
    try t.expectEqual(Wid.write, @as(Wid, @enumFromInt(st.form.focused().id)));
    _ = st.key(.{ .adjust = -1 }, 0);
    try t.expectEqual(WriteMode.both, st.write_mode);
    _ = st.key(.{ .adjust = -10 }, 0);
    try t.expectEqual(WriteMode.stems, st.write_mode);
    _ = st.key(.{ .adjust = 10 }, 0);
    try t.expectEqual(WriteMode.both, st.write_mode);
    // and the nudge did NOT dive into the checklist the way DOWN does
    try t.expect(!st.in_stems);
}

test "export: RENDER starts, ESC closes setup, armed ESC aborts running" {
    var st = State{};
    st.open(.{ .name = "x", .est_secs = 10 });
    try t.expectEqual(@as(?Effect, .close), st.key(.esc, 0));
    // walk to RENDER (bottom row, col 0)
    var i: usize = 0;
    while (i < 4) : (i += 1) _ = st.key(.down, 0);
    try t.expectEqual(Wid.render, @as(Wid, @enumFromInt(st.form.focused().id)));
    try t.expectEqual(@as(?Effect, .start), st.key(.enter, 0));

    st.phase = .running;
    // first ESC arms, second inside the window aborts
    try t.expectEqual(@as(?Effect, null), st.key(.esc, 100));
    try t.expect(st.abortArmed(150));
    try t.expectEqual(@as(?Effect, .abort), st.key(.esc, 150));
    // an ESC after the window only re-arms
    st.phase = .running;
    try t.expectEqual(@as(?Effect, null), st.key(.esc, 100));
    try t.expect(!st.abortArmed(100 + ARM_FRAMES + 1));
    try t.expectEqual(@as(?Effect, null), st.key(.esc, 100 + ARM_FRAMES + 1));
    try t.expectEqual(@as(?Effect, .abort), st.key(.esc, 100 + ARM_FRAMES + 2));

    st.phase = .done;
    try t.expectEqual(@as(?Effect, .close), st.key(.enter, 0));
}

test "export: the name edit strips path separators and never empties" {
    var st = State{};
    st.open(.{ .name = "moog", .est_secs = 10 });
    try t.expectEqual(Wid.file, @as(Wid, @enumFromInt(st.form.focused().id)));
    _ = st.key(.enter, 0); // edit_begin -> startEdit ran inside
    try t.expect(st.form.editing);
    _ = st.key(.{ .char = '/' }, 0);
    _ = st.key(.{ .char = '2' }, 0);
    _ = st.key(.enter, 0); // text_commit
    try t.expectEqualStrings("moog2", st.nameSlice());
    // empty it -> falls back to untitled
    _ = st.key(.enter, 0);
    var i: usize = 0;
    while (i < NAME_MAX) : (i += 1) _ = st.key(.backspace, 0);
    _ = st.key(.enter, 0);
    try t.expectEqualStrings("untitled", st.nameSlice());
}

test "export: the stems checklist — dive, tick, verbs, exits" {
    var st = State{};
    var ctx = OpenCtx{ .name = "x", .est_secs = 10 };
    ctx.strip_count = 10;
    for (0..10) |i| ctx.strips[i] = .{ .kind = .chan, .idx = @intCast(i) };
    ctx.strips[3].muted = true; // starts unticked
    ctx.strips[7].empty = true; // starts unticked
    st.open(ctx);
    try t.expectEqual(@as(u8, 8), st.selCount());
    try t.expect(st.stems_sel & (1 << 3) == 0);

    // DOWN from WRITE only dives when stems are on
    var i: usize = 0;
    while (i < 3) : (i += 1) _ = st.key(.down, 0);
    try t.expectEqual(Wid.write, @as(Wid, @enumFromInt(st.form.focused().id)));
    _ = st.key(.down, 0);
    try t.expect(!st.in_stems); // write_mode is .mix
    st.form.focus = 0;
    _ = st.key(.down, 0); // back down to write's row? walk again
    st.write_mode = .stems;
    // stand on WRITE again
    while (@as(Wid, @enumFromInt(st.form.focused().id)) != .write) _ = st.key(.down, 0);
    _ = st.key(.down, 0);
    try t.expect(st.in_stems);

    // SPACE ticks the muted one back on; A/N/I verbs
    st.stems_cur = 3;
    _ = st.key(.{ .char = ' ' }, 0);
    try t.expect(st.stems_sel & (1 << 3) != 0);
    _ = st.key(.{ .char = 'n' }, 0);
    try t.expectEqual(@as(u8, 0), st.selCount());
    _ = st.key(.{ .char = 'a' }, 0);
    try t.expectEqual(@as(u8, 10), st.selCount());
    _ = st.key(.{ .char = 'i' }, 0);
    try t.expectEqual(@as(u8, 0), st.selCount());

    // UP off the top row returns to the form; DOWN off the bottom
    // lands on RENDER (the index pin)
    st.stems_cur = 2;
    _ = st.key(.up, 0);
    try t.expect(!st.in_stems);
    st.in_stems = true;
    st.stems_cur = 9;
    _ = st.key(.down, 0);
    try t.expect(!st.in_stems);
    try t.expectEqual(Wid.render, @as(Wid, @enumFromInt(st.form.focused().id)));
    try t.expectEqual(
        @intFromEnum(Wid.render),
        FORM_WIDGETS[State.RENDER_INDEX].id,
    );
}

test "export: timeText and decodeTime" {
    var buf: [8]u8 = undefined;
    try t.expectEqualStrings("3:24", timeText(&buf, 204));
    try t.expectEqualStrings("0:05", timeText(&buf, 5));
    try t.expectEqualStrings("10:00", timeText(&buf, 600));
    try t.expectEqual(@as(u32, 192), decodeTime(312));
    try t.expectEqual(@as(u32, 90), decodeTime(90));
    try t.expectEqual(@as(u32, 3 * 60 + 59), decodeTime(399)); // :99 clamps
}
