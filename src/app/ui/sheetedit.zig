//! XXXI THE WAV SHEET's dialog reducer (m64's idea at s174, the spec in
//! `plans/XXXI.md`): [SHEET] on an instrument's bottom row renders it
//! as a multisample — 16 or 32 keys a semitone apart, each alone in an
//! equal slice of NOTE + TAIL — SPACE plays the sheet, and [WRITE
//! WAV...] lands it through the file dialog.
//!
//! THE BLOCK BOUNCE's popup is the mold (`bounceedit`), house rules
//! verbatim: keys come in as `widgets.FormKey`, effects go out as
//! VALUES the apply site interprets, no Session/undo/allocator in here.
//! It renders ONCE BY ITSELF, when it opens (`.running`). After that a
//! RENDER knob (NOTES, FROM, NOTE, TAIL, MIXER, RATE) only changes the
//! knob, and `[ RENDER ]` renders when the hand is done (m64, s175: *"when
//! i want to change the note from 1/16 to maybe 1/1, i have to wait each
//! time"* — the block bounce's render-on-every-knob is right for a block
//! that lands in a frame, wrong for a sheet that takes seconds). While
//! the knobs differ from the ones rendered the preview is STALE: it says
//! so, and SPACE and the write refuse to hand over a sheet the knobs no
//! longer describe. NORMALIZE, CHANS and MARKERS shape the FILE, never
//! the render: they apply when SPACE plays it and when it is written.
//! The PCM stays session-side; this file holds what the draw needs.
//!
//! There is no NAME field: [WRITE WAV...] opens the file dialog with the
//! name already typed, and that line IS the file's name (40 columns,
//! editable) — a second name here would only have to agree with it.

const std = @import("std");
const duet = @import("duet");
const widgets = @import("widgets.zig");

const sheet = duet.sheet;
const Value = sheet.Value;

/// The popup's inner width = the wave's column count.
pub const ENV_W: usize = 56;

pub const Phase = enum { running, preview, failed };

pub const Wid = enum(u8) { notes, from, note, tail, mixer, normalize, rate, chans, markers, wav, close, render };

pub const FORM_WIDGETS = [_]widgets.FormWidget{
    .{ .id = @intFromEnum(Wid.notes), .kind = .cycle, .row = 0, .col = 0 },
    .{ .id = @intFromEnum(Wid.from), .kind = .cycle, .row = 0, .col = 1 },
    .{ .id = @intFromEnum(Wid.note), .kind = .cycle, .row = 0, .col = 2 },
    .{ .id = @intFromEnum(Wid.tail), .kind = .cycle, .row = 0, .col = 3 },
    .{ .id = @intFromEnum(Wid.mixer), .kind = .cycle, .row = 1, .col = 0 },
    .{ .id = @intFromEnum(Wid.normalize), .kind = .cycle, .row = 1, .col = 1 },
    .{ .id = @intFromEnum(Wid.rate), .kind = .cycle, .row = 2, .col = 0 },
    .{ .id = @intFromEnum(Wid.chans), .kind = .cycle, .row = 2, .col = 1 },
    .{ .id = @intFromEnum(Wid.markers), .kind = .cycle, .row = 2, .col = 2 },
    .{ .id = @intFromEnum(Wid.wav), .kind = .button, .row = 3, .col = 0 },
    .{ .id = @intFromEnum(Wid.close), .kind = .button, .row = 3, .col = 1 },
    .{ .id = @intFromEnum(Wid.render), .kind = .button, .row = 3, .col = 2 },
};

/// What the apply site must do. `rerender` = [ RENDER ] was pressed.
pub const Effect = enum { rerender, audition, write, close };

/// The knobs, session-remembered between opens (FROM excepted: it
/// opens at the jam octave, ruling 2). NORMALIZE starts ON (ruling 8).
pub const Knobs = struct {
    /// how many keys: 12 24 36 48 60 (m64, s175 — whole octaves)
    notes: u8 = 24,
    /// FROM: the jam octave whose C is the first key (0..7)
    oct: u8 = 3,
    len: Value = .eighth,
    tail: Value = .eighth,
    mixer: bool = true,
    normalize: bool = true,
    rate: u32 = 44100,
    mono: bool = false,
    markers: bool = false,
};

/// The top of FROM's ring: the piano's octaves.
pub const OCT_MAX: u8 = 7;

/// Facts frozen at open (the transport stops; the popup is modal).
pub const OpenCtx = struct {
    /// the rack's address, `D03`
    addr: [3]u8 = "P01".*,
    name: [25]u8 = @splat(' '),
    name_len: u8 = 0,
    /// a ROW in frames at each rate, at the song's own tempo (wavsheet's
    /// arithmetic — the reducer cannot reach the song)
    row_44k: u64 = 5292,
    row_48k: u64 = 5760,
    /// the tempo the row is from, for the slice line: IT's speed/tempo,
    /// or an SWM-only song's (`swm`)
    speed: u8 = 6,
    tempo: u8 = 125,
    swm: bool = false,
    /// SPACE can play the sheet: the preview rides the IT player's
    /// audition voices, which an SWM-only session does not have
    can_play: bool = true,

    pub fn nameSlice(self: *const OpenCtx) []const u8 {
        return self.name[0..self.name_len];
    }
    pub fn setName(self: *OpenCtx, s: []const u8) void {
        const tr = std.mem.trim(u8, s, " ");
        self.name_len = @intCast(@min(tr.len, self.name.len));
        @memcpy(self.name[0..self.name_len], tr[0..self.name_len]);
    }
};

/// Progress mirror, filled by main between steps (same thread): the keys
/// finished, and how far into the next one (a 64/1 key takes a while).
pub const Run = struct {
    done: u32 = 0,
    frac: f32 = 0,
    env: [ENV_W]u8 = @splat(0),
};

/// NOTES' ring: whole octaves (s175, m64: *"selectable 12, 24, 36, 48, 60"*).
pub const NOTE_COUNTS = [_]u8{ 12, 24, 36, 48, 60 };

pub const State = struct {
    phase: Phase = .running,
    form: widgets.Form = .{ .widgets = &FORM_WIDGETS },
    k: Knobs = .{},
    /// the knobs the preview was rendered with (the apply site stamps
    /// them as a render starts) — `stale` compares against these
    rendered: Knobs = .{},
    ctx: OpenCtx = .{},
    run: Run = .{},

    // ---- the preview (main fills it when the render lands) ----
    /// the sheet per popup column, min/max of its frames, -128..127 of
    /// the sheet's own peak (display-normalized, like the bounce's)
    wave_lo: [ENV_W]i8 = @splat(0),
    wave_hi: [ENV_W]i8 = @splat(0),
    slices: u32 = 0,
    slice_frames: u64 = 0,
    /// the rendered peak, BEFORE normalize (the file's own is NORM_DB)
    peak: f32 = 0,
    /// keys past the piano's top note (held at it)
    capped: u32 = 0,

    /// the inline receipt — the popup stays open after a write
    msg: [96]u8 = @splat(' '),
    msg_len: usize = 0,
    /// the message is a refusal, not a receipt (it draws red)
    msg_warn: bool = false,

    pub fn open(st: *State, ctx: OpenCtx, keep: Knobs, jam_octave: u8) void {
        st.* = .{ .ctx = ctx, .k = keep };
        st.k.oct = @min(jam_octave, OCT_MAX);
    }

    pub fn message(st: *const State) []const u8 {
        return st.msg[0..st.msg_len];
    }
    pub fn setMessage(st: *State, s: []const u8) void {
        st.msg_len = @min(s.len, st.msg.len);
        @memcpy(st.msg[0..st.msg_len], s[0..st.msg_len]);
        st.msg_warn = false;
    }

    /// the first key as an SW note (the piano's `jamNoteVal`, the
    /// octave's C) — `wavsheet.firstSw`'s twin
    pub fn firstSw(st: *const State) u8 {
        return @intCast(@min(@as(u16, st.k.oct) * 12 + 1, sheet.SW_TOP));
    }

    /// The key `k` of the sheet as the grid spells it (`C-4` at octave 3).
    pub fn keyName(st: *const State, k: u32, out: *[3]u8) []const u8 {
        const sw: u32 = @min(@as(u32, st.firstSw()) + k, sheet.SW_TOP);
        return duet.it.format.noteText(@intCast(@min(sw + 12, 120)), out);
    }

    /// The knobs no longer describe the sheet on screen: one of the six
    /// that shape the RENDER differs from the ones it was made with. A
    /// knob walked away and back is not stale.
    pub fn stale(st: *const State) bool {
        const a = st.k;
        const b = st.rendered;
        return a.notes != b.notes or a.oct != b.oct or a.len != b.len or
            a.tail != b.tail or a.mixer != b.mixer or a.rate != b.rate;
    }

    /// SPACE and the write, refused while stale — with the way out.
    fn refuseStale(st: *State) bool {
        if (!st.stale()) return false;
        st.setMessage("the settings changed - RENDER first");
        st.msg_warn = true;
        return true;
    }

    pub fn rowFrames(st: *const State) u64 {
        return if (st.k.rate == 48000) st.ctx.row_48k else st.ctx.row_44k;
    }

    /// One slice in frames at the chosen rate: NOTE + TAIL rows.
    pub fn sliceFrames(st: *const State) u64 {
        return st.rowFrames() * (st.k.len.rows() + st.k.tail.rows());
    }

    pub fn sliceMs(st: *const State) u64 {
        return st.sliceFrames() * 1000 / @max(st.k.rate, 1);
    }

    /// The whole sheet the knobs describe, in ms.
    pub fn totalMs(st: *const State) u64 {
        return @as(u64, st.k.notes) * st.sliceFrames() * 1000 / @max(st.k.rate, 1);
    }

    /// More than a sheet may hold (`sheet.MAX_SECONDS`, an hour).
    pub fn tooLong(st: *const State) bool {
        return sheet.tooLong(st.k.notes, st.sliceFrames(), st.k.rate);
    }

    /// RENDER refused past the hour — the length and the rail, said.
    fn refuseTooLong(st: *State) bool {
        if (!st.tooLong()) return false;
        var b0: [16]u8 = undefined;
        var buf: [96]u8 = undefined;
        st.setMessage(std.fmt.bufPrint(&buf, "{s} is too long - a sheet holds 1:00:00", .{
            durText(&b0, st.totalMs()),
        }) catch "too long - a sheet holds an hour");
        st.msg_warn = true;
        return true;
    }

    pub fn key(st: *State, k: widgets.FormKey) ?Effect {
        switch (st.phase) {
            // the render is the popup's own doing: ESC just leaves (the
            // apply site drops the job with it)
            .running => return if (k == .esc) .close else null,
            .failed => return switch (k) {
                .enter, .esc => .close,
                else => null,
            },
            .preview => return st.previewKey(k),
        }
    }

    fn previewKey(st: *State, k: widgets.FormKey) ?Effect {
        switch (k) {
            .char => |ch| if (ch == ' ') return if (st.refuseStale()) null else .audition,
            else => {},
        }
        switch (st.form.key(k)) {
            .none => if (k == .esc) return .close,
            .activated => |id| switch (@as(Wid, @enumFromInt(id))) {
                .wav => return if (st.refuseStale()) null else .write,
                .close => return .close,
                .render => return if (st.refuseTooLong()) null else .rerender,
                else => |w| st.stepKnob(w, 1, false),
            },
            .cycled => |cy| st.stepKnob(
                @enumFromInt(cy.id),
                if (cy.delta >= 0) 1 else -1,
                cy.delta >= 10 or cy.delta <= -10, // SHIFT+UP/DOWN: the coarse hand
            ),
            else => {},
        }
        return null;
    }

    /// One knob, one step — and nothing else: a RENDER knob makes the
    /// preview stale until `[ RENDER ]`, the file's knobs (NORMALIZE,
    /// CHANS, MARKERS) apply at the next SPACE or write.
    fn stepKnob(st: *State, id: Wid, dir: i8, coarse: bool) void {
        st.msg_len = 0; // a receipt or a refusal is about the knobs before
        switch (id) {
            .notes => st.k.notes = stepCount(st.k.notes, dir),
            .from => st.k.oct = if (dir > 0)
                (if (st.k.oct >= OCT_MAX) 0 else st.k.oct + 1)
            else
                (if (st.k.oct == 0) OCT_MAX else st.k.oct - 1),
            // NOTE and TAIL walk 1/16 .. 1/1 .. 64/1 a value a step, and
            // the coarse hand doubles or halves; both railed (s175)
            .note => st.k.len = if (coarse) st.k.len.stepCoarse(dir, false) else st.k.len.step(dir, false),
            .tail => st.k.tail = if (coarse) st.k.tail.stepCoarse(dir, true) else st.k.tail.step(dir, true),
            .mixer => st.k.mixer = !st.k.mixer,
            .rate => st.k.rate = if (st.k.rate == 44100) 48000 else 44100,
            .normalize => st.k.normalize = !st.k.normalize,
            .chans => st.k.mono = !st.k.mono,
            .markers => st.k.markers = !st.k.markers,
            .wav, .close, .render => {},
        }
    }
};

/// NOTES walks its five and wraps (a ring a hand cycles); a count the
/// ring does not hold (a remembered 16) lands on the nearest step.
pub fn stepCount(n: u8, dir: i8) u8 {
    var i: usize = 0;
    while (i + 1 < NOTE_COUNTS.len and NOTE_COUNTS[i] < n) i += 1;
    const at_step = NOTE_COUNTS[i] == n;
    if (dir > 0) return if (!at_step) NOTE_COUNTS[i] else NOTE_COUNTS[(i + 1) % NOTE_COUNTS.len];
    return if (i == 0) NOTE_COUNTS[NOTE_COUNTS.len - 1] else NOTE_COUNTS[i - 1];
}

/// A length the way the popup says it: `480 ms`, `34.56 s`, `4:05`,
/// `1:00:00`.
pub fn durText(buf: []u8, ms: u64) []const u8 {
    if (ms < 1000) return std.fmt.bufPrint(buf, "{d} ms", .{ms}) catch "?";
    if (ms < 60_000) return std.fmt.bufPrint(buf, "{d}.{d:0>2} s", .{ ms / 1000, (ms % 1000) / 10 }) catch "?";
    const s = ms / 1000;
    if (s < 3600) return std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ s / 60, s % 60 }) catch "?";
    return std.fmt.bufPrint(buf, "{d}:{d:0>2}:{d:0>2}", .{ s / 3600, (s / 60) % 60, s % 60 }) catch "?";
}

// ------------------------------------------------------------- tests

const t = std.testing;

fn openTest(st: *State) void {
    var ctx = OpenCtx{ .addr = "D03".*, .row_44k = 5292, .row_48k = 5760 };
    ctx.setName("INSANE BASS ");
    st.open(ctx, .{}, 3);
}

test "sheet dialog: opens rendering at the jam octave, NORMALIZE on, knobs kept" {
    var st = State{};
    openTest(&st);
    try t.expectEqual(Phase.running, st.phase);
    try t.expect(st.k.normalize); // ruling 8
    try t.expectEqualStrings("INSANE BASS", st.ctx.nameSlice());
    var nb: [3]u8 = undefined;
    try t.expectEqualStrings("C-4", st.keyName(0, &nb)); // the piano's C at octave 3
    try t.expectEqualStrings("D#5", st.keyName(15, &nb));
    // the remembered knobs come back; FROM follows the jam octave, not them
    st.open(st.ctx, .{ .notes = 48, .oct = 6, .normalize = false, .markers = true }, 1);
    try t.expectEqual(@as(u8, 48), st.k.notes);
    try t.expectEqual(@as(u8, 1), st.k.oct);
    try t.expect(!st.k.normalize and st.k.markers);
}

test "sheet dialog: a knob only moves the knob - [ RENDER ] renders, STALE refuses SPACE and the write" {
    var st = State{};
    openTest(&st);
    try t.expectEqual(@as(?Effect, null), st.key(.enter)); // running: only ESC
    st.phase = .preview;
    st.rendered = st.k; // the apply site's stamp at render start
    try t.expect(!st.stale());
    // NOTES steps 24 -> 36 - and renders NOTHING (m64, s175)
    try t.expectEqual(@as(?Effect, null), st.key(.enter));
    try t.expectEqual(@as(u8, 36), st.k.notes);
    try t.expect(st.stale());
    // stale: SPACE and the write refuse, saying the way out
    try t.expectEqual(@as(?Effect, null), st.key(.{ .char = ' ' }));
    try t.expectEqualStrings("the settings changed - RENDER first", st.message());
    // walked back to what was rendered: not stale, SPACE plays
    try t.expectEqual(@as(?Effect, null), st.key(.{ .adjust = -1 }));
    try t.expect(!st.stale());
    try t.expectEqual(@as(usize, 0), st.msg_len); // the refusal went with the knob
    try t.expectEqual(@as(?Effect, .audition), st.key(.{ .char = ' ' }));
    // the file's knobs never make it stale
    st.k.normalize = false;
    st.k.mono = true;
    st.k.markers = true;
    try t.expect(!st.stale());
    st.k = st.rendered;
    // FROM walks the octaves both ways and wraps (LSDJ: SHIFT+arrows)
    _ = st.key(.right);
    try t.expectEqual(@as(?Effect, null), st.key(.{ .adjust = 1 }));
    try t.expectEqual(@as(u8, 4), st.k.oct);
    st.k.oct = 0;
    _ = st.key(.{ .adjust = -10 });
    try t.expectEqual(OCT_MAX, st.k.oct);
    // NOTE never offers "--" and rails at 1/16; past 1/1 a whole note a
    // step, the coarse hand doubles (s175); TAIL offers "--"
    _ = st.key(.right);
    st.k.len = .sixteenth;
    _ = st.key(.{ .adjust = -1 });
    try t.expectEqual(Value.sixteenth, st.k.len);
    st.k.len = .whole;
    _ = st.key(.{ .adjust = 1 });
    try t.expectEqualStrings("2/1", st.k.len.label());
    _ = st.key(.{ .adjust = 10 });
    try t.expectEqualStrings("4/1", st.k.len.label());
    _ = st.key(.right);
    st.k.tail = .sixteenth;
    try t.expectEqual(@as(?Effect, null), st.key(.{ .adjust = -1 }));
    try t.expectEqual(Value.none, st.k.tail);
    // down: NORMALIZE (the nearest column) - the file's knob, no render
    _ = st.key(.down);
    try t.expectEqual(Wid.normalize, @as(Wid, @enumFromInt(st.form.focused().id)));
    try t.expectEqual(@as(?Effect, null), st.key(.enter));
    try t.expect(!st.k.normalize);
    _ = st.key(.left); // MIXER
    try t.expectEqual(@as(?Effect, null), st.key(.enter));
    try t.expect(!st.k.mixer);
    _ = st.key(.down); // RATE
    try t.expectEqual(@as(?Effect, null), st.key(.enter));
    try t.expectEqual(@as(u32, 48000), st.k.rate);
    _ = st.key(.right); // CHANS, MARKERS
    try t.expectEqual(@as(?Effect, null), st.key(.enter));
    try t.expect(st.k.mono);
    _ = st.key(.right);
    try t.expectEqual(@as(?Effect, null), st.key(.enter));
    try t.expect(st.k.markers);
    // the button row: MARKERS' column is RENDER's - it renders
    _ = st.key(.down);
    try t.expectEqual(Wid.render, @as(Wid, @enumFromInt(st.form.focused().id)));
    try t.expect(st.stale());
    try t.expectEqual(@as(?Effect, .rerender), st.key(.enter));
    _ = st.key(.left); // CLOSE
    try t.expectEqual(@as(?Effect, .close), st.key(.enter));
    _ = st.key(.left); // [ WRITE WAV... ]: refused while stale ...
    try t.expectEqual(@as(?Effect, null), st.key(.enter));
    st.rendered = st.k; // ... and written once the render landed
    try t.expectEqual(@as(?Effect, .write), st.key(.enter));
}

test "sheet dialog: SPACE plays, ESC closes, a failure closes on ENTER" {
    var st = State{};
    openTest(&st);
    try t.expectEqual(@as(?Effect, .close), st.key(.esc));
    st.phase = .preview;
    try t.expectEqual(@as(?Effect, .audition), st.key(.{ .char = ' ' }));
    try t.expectEqual(@as(?Effect, .close), st.key(.esc));
    st.phase = .failed;
    try t.expectEqual(@as(?Effect, .close), st.key(.enter));
}

test "sheet dialog: NOTES walks the octaves' five; a sheet past the hour refuses RENDER" {
    try t.expectEqual(@as(u8, 36), stepCount(24, 1));
    try t.expectEqual(@as(u8, 12), stepCount(60, 1)); // a ring
    try t.expectEqual(@as(u8, 60), stepCount(12, -1));
    try t.expectEqual(@as(u8, 24), stepCount(16, 1)); // an old 16 lands on a step
    try t.expectEqual(@as(u8, 12), stepCount(16, -1));
    var st = State{};
    openTest(&st);
    st.phase = .preview;
    st.rendered = st.k;
    // 60 keys of 64/1 + 64/1 at 6/125: days, not an hour
    st.k.notes = 60;
    st.k.len = Value.wholes(64);
    st.k.tail = Value.wholes(64);
    try t.expect(st.tooLong());
    st.form.focus = 11; // [ RENDER ]
    try t.expectEqual(Wid.render, @as(Wid, @enumFromInt(st.form.focused().id)));
    try t.expectEqual(@as(?Effect, null), st.key(.enter));
    try t.expect(st.msg_warn);
    try t.expectEqualStrings("4:05:45 is too long - a sheet holds 1:00:00", st.message());
    // 12 keys of 8/1 + 4/1: twelve times 23.04 s fits
    st.k.notes = 12;
    st.k.len = Value.wholes(8);
    st.k.tail = Value.wholes(4);
    try t.expect(!st.tooLong());
    try t.expectEqual(@as(?Effect, .rerender), st.key(.enter));
    var b: [16]u8 = undefined;
    try t.expectEqualStrings("480 ms", durText(&b, 480));
    try t.expectEqualStrings("34.56 s", durText(&b, 34_560));
    try t.expectEqualStrings("4:05", durText(&b, 245_760));
    try t.expectEqualStrings("1:00:00", durText(&b, 3_600_000));
}

test "sheet dialog: the slice is NOTE + TAIL rows at the chosen rate" {
    var st = State{};
    openTest(&st);
    // 1/8 + 1/8 = four rows of 5292 frames at 44.1k: 480 ms
    try t.expectEqual(@as(u64, 4 * 5292), st.sliceFrames());
    try t.expectEqual(@as(u64, 480), st.sliceMs());
    st.k.rate = 48000;
    try t.expectEqual(@as(u64, 4 * 5760), st.sliceFrames());
    st.k.tail = .none;
    try t.expectEqual(@as(u64, 240), st.sliceMs());
    try t.expectEqual(Value.sixteenth, Value.none.step(1, true));
}
