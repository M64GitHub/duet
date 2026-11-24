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
    notes: u8 = 16,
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

/// Progress mirror, filled by main between slices (same thread).
pub const Run = struct {
    done: u32 = 0,
    env: [ENV_W]u8 = @splat(0),
};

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
                .render => return .rerender,
                else => |w| st.stepKnob(w, 1),
            },
            .cycled => |cy| st.stepKnob(@enumFromInt(cy.id), if (cy.delta >= 0) 1 else -1),
            else => {},
        }
        return null;
    }

    /// One knob, one step — and nothing else: a RENDER knob makes the
    /// preview stale until `[ RENDER ]`, the file's knobs (NORMALIZE,
    /// CHANS, MARKERS) apply at the next SPACE or write.
    fn stepKnob(st: *State, id: Wid, dir: i8) void {
        st.msg_len = 0; // a receipt or a refusal is about the knobs before
        switch (id) {
            .notes => st.k.notes = if (st.k.notes == 16) 32 else 16,
            .from => st.k.oct = if (dir > 0)
                (if (st.k.oct >= OCT_MAX) 0 else st.k.oct + 1)
            else
                (if (st.k.oct == 0) OCT_MAX else st.k.oct - 1),
            .note => st.k.len = stepValue(st.k.len, dir, false),
            .tail => st.k.tail = stepValue(st.k.tail, dir, true),
            .mixer => st.k.mixer = !st.k.mixer,
            .rate => st.k.rate = if (st.k.rate == 44100) 48000 else 44100,
            .normalize => st.k.normalize = !st.k.normalize,
            .chans => st.k.mono = !st.k.mono,
            .markers => st.k.markers = !st.k.markers,
            .wav, .close, .render => {},
        }
    }
};

/// NOTE walks 1/16..1/1, TAIL --,1/16..1/1; both wrap.
pub fn stepValue(v: Value, dir: i8, with_none: bool) Value {
    const lo: u8 = if (with_none) @intFromEnum(Value.none) else @intFromEnum(Value.sixteenth);
    const hi: u8 = @intFromEnum(Value.whole);
    const n: u8 = @intFromEnum(v);
    const next: u8 = if (dir >= 0)
        (if (n >= hi) lo else n + 1)
    else
        (if (n <= lo) hi else n - 1);
    return @enumFromInt(next);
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
    st.open(st.ctx, .{ .notes = 32, .oct = 6, .normalize = false, .markers = true }, 1);
    try t.expectEqual(@as(u8, 32), st.k.notes);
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
    // NOTES toggles 16 <-> 32 - and renders NOTHING (m64, s175)
    try t.expectEqual(@as(?Effect, null), st.key(.enter));
    try t.expectEqual(@as(u8, 32), st.k.notes);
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
    // NOTE never offers "--"; TAIL does
    _ = st.key(.right);
    st.k.len = .sixteenth;
    _ = st.key(.{ .adjust = -1 });
    try t.expectEqual(Value.whole, st.k.len);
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
    try t.expectEqual(Value.sixteenth, stepValue(.none, 1, true));
    try t.expectEqual(Value.sixteenth, stepValue(.whole, 1, false));
}
