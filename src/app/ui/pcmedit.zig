//! THE SAMPLE SURGERY's popup reducer (M40) — the PCM ops editor:
//! [EDIT] (or 'a') on a P## opens a popup over a COPY of the slot's
//! PCM, the four ops stack additively (CROP TO LOOP / REVERSE /
//! NORMALIZE / FADE IN/OUT), ^Z pops the newest op off the stack,
//! SPACE auditions the working state, [SAVE] commits it back into the
//! slot, and ESC leaves the slot untouched.
//!
//! The exportedit house rules apply verbatim: keys come in as
//! widgets.FormKey (main translates movy once), effects go out as
//! VALUES the apply site interprets, no Session/undo/allocator in
//! here. The PCM itself stays session-side; this file holds only what
//! the draw needs (the downsampled wave + the numbers + the op list)
//! PLUS the pure op engine itself — `applyOp`/`replay` work on plain
//! slices, so every transform is pinned from the test root without a
//! module in sight.
//!
//! THE EDIT MODEL (m64's spec, s106): the popup owns a PRISTINE copy
//! and a WORKING copy. An op applies to the working state and lands on
//! the op list; NO op grows the buffer (crop shrinks, the rest keep
//! the length), so the working allocation never moves. Undo pops the
//! newest op and REPLAYS the rest from pristine — to turn a 1s fade
//! into a 2s fade you take the 1s one back first. Deterministic by
//! construction: every op is a pure function of the state before it.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const widgets = @import("widgets.zig");
const patedit = @import("patedit.zig");
const itf = duet.it.format;

/// The popup's inner wave width — the bounce popup's own.
pub const ENV_W: usize = 52;
/// The op stack's ceiling. 32 stacked destructive edits without a SAVE
/// is already a story; the refusal names both ways out.
pub const MAX_OPS: usize = 32;
/// One op-list line, formatted at push ("FADE OUT 1.000s COS").
pub const LABEL_MAX: usize = 28;
/// The discard confirm's arming window, UI frames (~2 s at 60 fps —
/// the export abort's own number).
pub const ARM_FRAMES: u32 = 120;
/// The FADE knob's ceiling in ms (5 typed digits).
pub const FADE_MS_MAX: u32 = 99_999;

// ------------------------------------------------------------- the ops

pub const FadeShape = enum(u8) {
    lin,
    cos,

    pub fn label(self: FadeShape) []const u8 {
        return switch (self) {
            .lin => "LIN",
            .cos => "COS",
        };
    }
};

pub const Fade = struct { ms: u32, shape: FadeShape };

pub const Op = union(enum) {
    crop_loop,
    reverse,
    normalize,
    fade_in: Fade,
    fade_out: Fade,
};

/// The scalar half of the working state: everything an op reads or
/// moves besides the PCM itself. `length` is FRAMES (the data slice
/// holds length*channels interleaved samples).
pub const Scalars = struct {
    length: u32 = 0,
    channels: u8 = 1,
    c5speed: u32 = 8363,
    loop: bool = false,
    pingpong: bool = false,
    loop_begin: u32 = 0,
    loop_end: u32 = 0,
    sustain: bool = false,
    pingpong_sus: bool = false,
    sus_begin: u32 = 0,
    sus_end: u32 = 0,

    pub fn fromSample(smp: *const itf.Sample) Scalars {
        return .{
            .length = smp.length,
            .channels = if (smp.channels == 2) 2 else 1,
            .c5speed = smp.c5speed,
            .loop = smp.flags.loop,
            .pingpong = smp.flags.pingpong,
            .loop_begin = smp.loop_begin,
            .loop_end = smp.loop_end,
            .sustain = smp.flags.sustain,
            .pingpong_sus = smp.flags.pingpong_sus,
            .sus_begin = smp.sus_begin,
            .sus_end = smp.sus_end,
        };
    }

    pub fn nch(self: *const Scalars) usize {
        return if (self.channels == 2) 2 else 1;
    }

    /// Live samples (frames * channels) — the slice an op works on.
    pub fn samples(self: *const Scalars) usize {
        return @as(usize, self.length) * self.nch();
    }
};

/// Why an op will not apply HERE — or null when it will. The apply
/// site asks before pushing; the sentences teach (house rule). Replay
/// never asks: an op that applied once applies again from the same
/// state.
pub fn refusal(pcm: []const i16, sc: *const Scalars, op: Op) ?[]const u8 {
    switch (op) {
        .crop_loop => {
            if (!sc.loop)
                return "CROP: no loop armed - LOOP in the sample editor marks the window";
            if (sc.loop_end <= sc.loop_begin or sc.loop_end > sc.length)
                return "CROP: the loop window is empty - put BEGIN below END first";
            // a verb that changed nothing owes no record (the s68 law)
            if (sc.loop_begin == 0 and sc.loop_end == sc.length)
                return "CROP: the loop already IS the whole sample";
        },
        .reverse => if (sc.length < 2)
            return "REVERSE: nothing to turn around",
        .normalize => {
            const p = peakAbs(pcm, sc);
            if (p == 0) return "NORMALIZE: the sample is silence - nothing to raise";
            if (p >= 32767) return "NORMALIZE: already at full scale";
        },
        .fade_in, .fade_out => |f| {
            if (f.ms == 0) return "FADE: 0 ms fades nothing - digits set the time";
            if (fadeFrames(sc, f.ms) == 0)
                return "FADE: shorter than one frame at this C5 rate";
        },
    }
    return null;
}

/// ms of fade at the sample's own rate, clamped to the whole sample.
pub fn fadeFrames(sc: *const Scalars, ms: u32) u32 {
    const n = (@as(u64, ms) * sc.c5speed) / 1000;
    return @intCast(@min(n, sc.length));
}

/// The exact peak |sample| over the live data (0..32768 — a full-scale
/// negative reads 32768). Exact, not sampled: NORMALIZE's refusal and
/// its gain figure both hang off this number.
pub fn peakAbs(pcm: []const i16, sc: *const Scalars) u32 {
    var hi: u32 = 0;
    for (pcm[0..@min(sc.samples(), pcm.len)]) |v| {
        const a: u32 = @abs(@as(i32, v));
        if (a > hi) hi = a;
    }
    return hi;
}

/// Gain 0..1 at fade progress q (0 = untouched, 1 = fully faded).
/// LIN is the tracker classic; COS is the export tail's cos² law —
/// the same energy curve `--fade` renders.
pub fn shapeGain(shape: FadeShape, q: f32) f32 {
    return switch (shape) {
        .lin => 1.0 - q,
        .cos => blk: {
            const c = @cos(q * std.math.pi / 2.0);
            break :blk c * c;
        },
    };
}

/// Apply ONE op to the working state, in place. The caller has already
/// asked `refusal` (or is replaying ops that once passed it). No op
/// grows the data: `pcm` stays the same allocation for the popup's
/// whole life, only `sc.length` moves.
pub fn applyOp(pcm: []i16, sc: *Scalars, op: Op) void {
    const nch = sc.nch();
    switch (op) {
        .crop_loop => {
            const b = sc.loop_begin;
            const e = @min(sc.loop_end, sc.length);
            if (e <= b) return;
            const n = e - b;
            std.mem.copyForwards(i16, pcm[0 .. n * nch], pcm[b * nch .. e * nch]);
            sc.length = n;
            sc.loop_begin = 0;
            sc.loop_end = n;
            // the sustain window rides if any of it survives the cut
            if (sc.sustain) {
                const sb = @max(sc.sus_begin, b);
                const se = @min(sc.sus_end, e);
                if (se > sb) {
                    sc.sus_begin = sb - b;
                    sc.sus_end = se - b;
                } else {
                    sc.sustain = false;
                    sc.pingpong_sus = false;
                    sc.sus_begin = 0;
                    sc.sus_end = 0;
                }
            } else {
                // stored-but-off points stay inside the new PCM
                sc.sus_begin = @min(sc.sus_begin, n);
                sc.sus_end = @min(sc.sus_end, n);
            }
        },
        .reverse => {
            const len: usize = sc.length;
            var i: usize = 0;
            while (i < len / 2) : (i += 1) {
                const j = len - 1 - i;
                var c: usize = 0;
                while (c < nch) : (c += 1)
                    std.mem.swap(i16, &pcm[i * nch + c], &pcm[j * nch + c]);
            }
            // a window is a place in the audio: it mirrors with it
            if (sc.loop_end > sc.loop_begin and sc.loop_end <= sc.length) {
                const b = sc.length - sc.loop_end;
                const e = sc.length - sc.loop_begin;
                sc.loop_begin = b;
                sc.loop_end = e;
            }
            if (sc.sus_end > sc.sus_begin and sc.sus_end <= sc.length) {
                const b = sc.length - sc.sus_end;
                const e = sc.length - sc.sus_begin;
                sc.sus_begin = b;
                sc.sus_end = e;
            }
        },
        .normalize => {
            const p = peakAbs(pcm, sc);
            if (p == 0 or p >= 32767) return;
            const scale = 32767.0 / @as(f64, @floatFromInt(p));
            for (pcm[0..sc.samples()]) |*v| {
                const r = @round(@as(f64, @floatFromInt(v.*)) * scale);
                v.* = @intFromFloat(r);
            }
        },
        .fade_in => |f| {
            const n = fadeFrames(sc, f.ms);
            if (n == 0) return;
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                // q = how much is faded away: frame 0 is SILENT exactly
                const q = 1.0 - @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n));
                scaleFrame(pcm, nch, k, shapeGain(f.shape, q));
            }
        },
        .fade_out => |f| {
            const n = fadeFrames(sc, f.ms);
            if (n == 0) return;
            const first = sc.length - n;
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                // the LAST frame lands on exact silence — a tail that
                // ends anywhere else is the click this op exists to kill
                const q = @as(f32, @floatFromInt(k + 1)) / @as(f32, @floatFromInt(n));
                scaleFrame(pcm, nch, first + k, shapeGain(f.shape, q));
            }
        },
    }
}

fn scaleFrame(pcm: []i16, nch: usize, frame: u32, g: f32) void {
    var c: usize = 0;
    while (c < nch) : (c += 1) {
        const v = &pcm[@as(usize, frame) * nch + c];
        v.* = @intFromFloat(@round(@as(f64, @floatFromInt(v.*)) * g));
    }
}

/// Rebuild the working state from pristine: memcpy, then every op in
/// order. This IS the in-editor undo — pop one, replay the rest.
pub fn replay(
    pristine: []const i16,
    pristine_sc: *const Scalars,
    work: []i16,
    work_sc: *Scalars,
    ops: []const Op,
) void {
    @memcpy(work[0..pristine.len], pristine);
    work_sc.* = pristine_sc.*;
    for (ops) |op| applyOp(work, work_sc, op);
}

// ------------------------------------------------------------ the form

pub const Wid = enum(u8) { crop, reverse, normalize, fade_ms, fade_shape, fade_in, fade_out, save, close, jam };

pub const FORM_WIDGETS = [_]widgets.FormWidget{
    .{ .id = @intFromEnum(Wid.crop), .kind = .button, .row = 0, .col = 0 },
    .{ .id = @intFromEnum(Wid.reverse), .kind = .button, .row = 0, .col = 1 },
    .{ .id = @intFromEnum(Wid.normalize), .kind = .button, .row = 0, .col = 2 },
    .{ .id = @intFromEnum(Wid.fade_ms), .kind = .num, .row = 1, .col = 0 },
    .{ .id = @intFromEnum(Wid.fade_shape), .kind = .cycle, .row = 1, .col = 1 },
    .{ .id = @intFromEnum(Wid.fade_in), .kind = .button, .row = 1, .col = 2 },
    .{ .id = @intFromEnum(Wid.fade_out), .kind = .button, .row = 1, .col = 3 },
    .{ .id = @intFromEnum(Wid.save), .kind = .button, .row = 2, .col = 0 },
    .{ .id = @intFromEnum(Wid.close), .kind = .button, .row = 2, .col = 1 },
    .{ .id = @intFromEnum(Wid.jam), .kind = .cycle, .row = 2, .col = 2 },
};

/// What the apply site must do. `apply_op` carries the op VALUE — the
/// site checks `refusal`, runs the engine on the working buffer,
/// pushes the op + its label, recomputes the mirror.
pub const Effect = union(enum) {
    apply_op: Op,
    undo_op, // ^Z routed by the apply site — pop + replay
    /// a piano key while JAM is on: play the WORKING copy at this
    /// SEMITONE of the session's jam octave (the site owns the octave)
    jam_note: u8,
    /// JAM toggled OFF: cut the ringing preview (brisk fade, never a
    /// hard stop)
    jam_cut,
    /// '['/']' while jamming: move the session's jam octave
    octave: i8,
    save,
    close,
};

pub const OpenCtx = struct {
    /// 1-based P## number — the title names it
    slot: u8 = 1,
    name: []const u8 = "",
};

pub const NAME_MAX: usize = 26;

pub const State = struct {
    form: widgets.Form = .{ .widgets = &FORM_WIDGETS },

    slot: u8 = 1,
    name: [NAME_MAX]u8 = @splat(' '),
    name_len: usize = 0,

    /// THE JAM SWITCH, the popup's own (s102's law walked in): while
    /// ON, every printable is the piano's and the keys play the
    /// WORKING copy at pitch. Starts OFF — the keys are the form's
    /// own until asked, both halves absolute.
    jam: bool = false,

    // ---- the knobs (session-remembered across opens) ----
    fade_ms: u32 = 1000,
    fade_shape: FadeShape = .lin,

    // ---- the op stack ----
    ops: [MAX_OPS]Op = undefined,
    ops_len: usize = 0,
    labels: [MAX_OPS][LABEL_MAX]u8 = undefined,
    label_lens: [MAX_OPS]u8 = @splat(0),

    // ---- the display mirror (the apply site rebuilds it after every
    // op — the view never touches PCM) ----
    sc: Scalars = .{},
    wave_lo: [ENV_W]i8 = @splat(0),
    wave_hi: [ENV_W]i8 = @splat(0),
    /// exact peak as 0..1 of full scale (the dB number's source)
    peak: f32 = 0,

    /// the inline receipt / refusal line
    msg: [64]u8 = @splat(' '),
    msg_len: usize = 0,

    /// discard confirm: frame armed +1 (0 = not armed)
    esc_armed: u32 = 0,

    pub fn open(st: *State, ctx: OpenCtx, keep: struct {
        fade_ms: u32 = 1000,
        fade_shape: FadeShape = .lin,
    }) void {
        st.* = .{};
        st.slot = ctx.slot;
        st.fade_ms = std.math.clamp(keep.fade_ms, 0, FADE_MS_MAX);
        st.fade_shape = keep.fade_shape;
        st.name_len = @min(ctx.name.len, NAME_MAX);
        @memcpy(st.name[0..st.name_len], ctx.name[0..st.name_len]);
    }

    pub fn nameSlice(st: *const State) []const u8 {
        return st.name[0..st.name_len];
    }
    pub fn message(st: *const State) []const u8 {
        return st.msg[0..st.msg_len];
    }
    pub fn setMessage(st: *State, s: []const u8) void {
        st.msg_len = @min(s.len, st.msg.len);
        @memcpy(st.msg[0..st.msg_len], s[0..st.msg_len]);
    }

    pub fn opsFull(st: *const State) bool {
        return st.ops_len >= MAX_OPS;
    }

    /// Push an applied op + its formatted line. False when the stack
    /// is full (the apply site refused before running the engine).
    pub fn pushOp(st: *State, op: Op, label: []const u8) bool {
        if (st.opsFull()) return false;
        st.ops[st.ops_len] = op;
        const n = @min(label.len, LABEL_MAX);
        @memcpy(st.labels[st.ops_len][0..n], label[0..n]);
        st.label_lens[st.ops_len] = @intCast(n);
        st.ops_len += 1;
        return true;
    }

    /// ^Z: take the newest op back. The apply site replays the rest.
    pub fn popOp(st: *State) ?Op {
        if (st.ops_len == 0) return null;
        st.ops_len -= 1;
        return st.ops[st.ops_len];
    }

    pub fn opLabel(st: *const State, i: usize) []const u8 {
        return st.labels[i][0..st.label_lens[i]];
    }

    pub fn escArmed(st: *const State, frame: u32) bool {
        return st.esc_armed != 0 and
            frame + 1 -% st.esc_armed <= ARM_FRAMES;
    }

    pub fn key(st: *State, k: widgets.FormKey, frame: u32) ?Effect {
        // any hand but the discard's own (ESC anywhere, ENTER on
        // [CLOSE]) stands the confirm down — a second press of either
        // must still find it armed
        const on_close = st.form.focused().id == @intFromEnum(Wid.close);
        if (!(k == .esc or (k == .enter and on_close))) st.esc_armed = 0;
        // THE JAM SWITCH (m64's ask, the s102 law walked in): SPACE
        // toggles — this form has no text field, so SPACE is never
        // typing — and while JAM is ON every printable is the
        // piano's: the keys play the WORKING copy at pitch, '['/']'
        // move the octave, the rest stay quiet. The one-shot C-5
        // audition retired into this, exactly the way the pages' test
        // notes did. Arrows/ENTER stay the form's, so ops apply
        // MID-JAM — the instant A/B the popup exists for.
        switch (k) {
            .char => |ch| {
                if (ch == ' ') return st.toggleJam();
                if (st.jam) {
                    if (ch == '[') return .{ .octave = -1 };
                    if (ch == ']') return .{ .octave = 1 };
                    if (patedit.pianoSemitone(std.ascii.toLower(ch))) |semi|
                        return .{ .jam_note = semi };
                    return null; // JAM owns the printables, both halves absolute
                }
            },
            else => {},
        }
        switch (st.form.key(k)) {
            .none => if (k == .esc) return st.escape(frame),
            .moved => {},
            .activated => |id| switch (@as(Wid, @enumFromInt(id))) {
                .crop => return .{ .apply_op = .crop_loop },
                .reverse => return .{ .apply_op = .reverse },
                .normalize => return .{ .apply_op = .normalize },
                .fade_in => return .{ .apply_op = .{ .fade_in = st.fade() } },
                .fade_out => return .{ .apply_op = .{ .fade_out = st.fade() } },
                .fade_shape => st.flipShape(),
                .save => return .save,
                // [CLOSE] is ESC wearing a button: same discard arm
                .close => return st.escape(frame),
                .jam => return st.toggleJam(),
                .fade_ms => {},
            },
            .cycled => |cy| switch (@as(Wid, @enumFromInt(cy.id))) {
                .fade_shape => st.flipShape(),
                .jam => return st.toggleJam(),
                else => {},
            },
            .num_commit => |nc| if (@as(Wid, @enumFromInt(nc.id)) == .fade_ms) {
                st.fade_ms = @min(nc.val, FADE_MS_MAX);
            },
            .num_adjust => |na| if (@as(Wid, @enumFromInt(na.id)) == .fade_ms) {
                // the LSDJ hand in ms: fine ±10, coarse ±100
                const step: i64 = if (na.delta > 1 or na.delta < -1)
                    (if (na.delta > 0) @as(i64, 100) else -100)
                else if (na.delta > 0) @as(i64, 10) else -10;
                st.fade_ms = @intCast(std.math.clamp(
                    @as(i64, st.fade_ms) + step,
                    0,
                    @as(i64, FADE_MS_MAX),
                ));
            },
            .edit_begin, .text_commit, .text_cancel => {},
        }
        return null;
    }

    fn fade(st: *const State) Fade {
        return .{ .ms = st.fade_ms, .shape = st.fade_shape };
    }

    fn flipShape(st: *State) void {
        st.fade_shape = if (st.fade_shape == .lin) .cos else .lin;
    }

    /// SPACE / the [JAM] switch: ON is silent (the next piano key
    /// speaks), OFF cuts whatever is still ringing.
    fn toggleJam(st: *State) ?Effect {
        st.jam = !st.jam;
        return if (st.jam) null else .jam_cut;
    }

    /// ESC (and [CLOSE]): free to leave when nothing is stacked; with
    /// edits pending the first press arms and the second inside the
    /// window discards — the export abort's own two-step.
    fn escape(st: *State, frame: u32) ?Effect {
        if (st.ops_len == 0 or st.escArmed(frame)) {
            st.esc_armed = 0;
            return .close;
        }
        st.esc_armed = frame + 1;
        return null;
    }
};

// ----------------------------------------------------------- the mirror

/// Rebuild everything the view reads from the working state: one pass
/// over the PCM into ENV_W min/max columns + the exact peak, plus the
/// scalar snapshot. Runs on the UI thread once per op — a full scan of
/// even a long stereo take is well under a millisecond.
pub fn recomputeMirror(pcm: []const i16, sc: *const Scalars, st: *State) void {
    st.sc = sc.*;
    st.wave_lo = @splat(0);
    st.wave_hi = @splat(0);
    st.peak = 0;
    const len: usize = sc.length;
    if (len == 0) return;
    const nch = sc.nch();
    var lo: [ENV_W]i16 = @splat(32767);
    var hi: [ENV_W]i16 = @splat(-32768);
    var touched: [ENV_W]bool = @splat(false);
    var peak: u32 = 0;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const col = @min(i * ENV_W / len, ENV_W - 1);
        touched[col] = true;
        var c: usize = 0;
        while (c < nch) : (c += 1) {
            const v = pcm[i * nch + c];
            if (v < lo[col]) lo[col] = v;
            if (v > hi[col]) hi[col] = v;
            const a: u32 = @abs(@as(i32, v));
            if (a > peak) peak = a;
        }
    }
    for (0..ENV_W) |k| {
        if (!touched[k]) continue; // a short sample is sparse: gaps stay flat
        st.wave_lo[k] = @intCast(lo[k] >> 8);
        st.wave_hi[k] = @intCast(hi[k] >> 8);
    }
    st.peak = @as(f32, @floatFromInt(peak)) / 32768.0;
}

/// frame -> wave column (marker/wash geometry, the view's one mapping)
pub fn frameCol(sc: *const Scalars, frame: u32) usize {
    if (sc.length == 0) return 0;
    return @min(@as(usize, frame) * ENV_W / sc.length, ENV_W - 1);
}

// ---------------------------------------------------------------- tests

const t = std.testing;

fn flatScalars(len: u32) Scalars {
    return .{ .length = len, .channels = 1, .c5speed = 8000 };
}

test "crop to loop keeps the window and remaps both loops" {
    var pcm = [_]i16{ 0, 100, 200, 300, 400, 500, 600, 700 };
    var sc = flatScalars(8);
    sc.loop = true;
    sc.loop_begin = 2;
    sc.loop_end = 6;
    sc.sustain = true;
    sc.sus_begin = 3;
    sc.sus_end = 7; // clips to the crop
    try t.expectEqual(@as(?[]const u8, null), refusal(&pcm, &sc, .crop_loop));
    applyOp(&pcm, &sc, .crop_loop);
    try t.expectEqual(@as(u32, 4), sc.length);
    try t.expectEqualSlices(i16, &.{ 200, 300, 400, 500 }, pcm[0..4]);
    try t.expect(sc.loop);
    try t.expectEqual(@as(u32, 0), sc.loop_begin);
    try t.expectEqual(@as(u32, 4), sc.loop_end);
    try t.expect(sc.sustain);
    try t.expectEqual(@as(u32, 1), sc.sus_begin);
    try t.expectEqual(@as(u32, 4), sc.sus_end);
}

test "crop drops a sustain window that falls off the cut" {
    var pcm = [_]i16{ 0, 100, 200, 300, 400, 500, 600, 700 };
    var sc = flatScalars(8);
    sc.loop = true;
    sc.loop_begin = 4;
    sc.loop_end = 8;
    sc.sustain = true;
    sc.pingpong_sus = true;
    sc.sus_begin = 0;
    sc.sus_end = 3;
    applyOp(&pcm, &sc, .crop_loop);
    try t.expect(!sc.sustain);
    try t.expect(!sc.pingpong_sus);
    try t.expectEqual(@as(u32, 0), sc.sus_end);
}

test "crop refuses without an armed, real window" {
    var pcm = [_]i16{ 1, 2, 3, 4 };
    var sc = flatScalars(4);
    try t.expect(refusal(&pcm, &sc, .crop_loop) != null); // no loop
    sc.loop = true;
    sc.loop_begin = 3;
    sc.loop_end = 3;
    try t.expect(refusal(&pcm, &sc, .crop_loop) != null); // empty window
    sc.loop_end = 9; // past the data
    try t.expect(refusal(&pcm, &sc, .crop_loop) != null);
    sc.loop_begin = 0;
    sc.loop_end = 4;
    // ... and a whole-sample loop has nothing to cut away
    try t.expect(refusal(&pcm, &sc, .crop_loop) != null);
    sc.loop_begin = 1;
    try t.expectEqual(@as(?[]const u8, null), refusal(&pcm, &sc, .crop_loop));
}

test "reverse mirrors frames, windows and keeps stereo pairs" {
    var pcm = [_]i16{ 10, -10, 20, -20, 30, -30, 40, -40 }; // 4 stereo frames
    var sc = Scalars{ .length = 4, .channels = 2, .c5speed = 8000 };
    sc.loop = true;
    sc.pingpong = true;
    sc.loop_begin = 1;
    sc.loop_end = 3;
    applyOp(&pcm, &sc, .reverse);
    // frames reversed, L/R inside each frame untouched
    try t.expectEqualSlices(i16, &.{ 40, -40, 30, -30, 20, -20, 10, -10 }, &pcm);
    // window 1..3 of 4 mirrors onto 1..3 (symmetric here)
    try t.expectEqual(@as(u32, 1), sc.loop_begin);
    try t.expectEqual(@as(u32, 3), sc.loop_end);
    try t.expect(sc.pingpong); // the flag rides
    // an asymmetric window really moves
    var pcm2 = [_]i16{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    var sc2 = flatScalars(10);
    sc2.loop = true;
    sc2.loop_begin = 0;
    sc2.loop_end = 4;
    applyOp(&pcm2, &sc2, .reverse);
    try t.expectEqual(@as(u32, 6), sc2.loop_begin);
    try t.expectEqual(@as(u32, 10), sc2.loop_end);
    // one lonely frame refuses
    var sc3 = flatScalars(1);
    try t.expect(refusal(&pcm2, &sc3, .reverse) != null);
}

test "normalize scales to full scale with one joint factor" {
    var pcm = [_]i16{ 8192, -4096, 0, 2048 };
    var sc = flatScalars(4);
    try t.expectEqual(@as(u32, 8192), peakAbs(&pcm, &sc));
    try t.expectEqual(@as(?[]const u8, null), refusal(&pcm, &sc, .normalize));
    applyOp(&pcm, &sc, .normalize);
    try t.expectEqual(@as(i16, 32767), pcm[0]);
    try t.expectEqual(@as(i16, -16384), pcm[1]); // -4096 * 32767/8192, rounded
    try t.expectEqual(@as(i16, 0), pcm[2]);
    try t.expectEqual(@as(i16, 8192), pcm[3]);
    // and now it refuses: already at full scale
    try t.expect(refusal(&pcm, &sc, .normalize) != null);
    // silence refuses too
    var quiet = [_]i16{ 0, 0 };
    var qsc = flatScalars(2);
    try t.expect(refusal(&quiet, &qsc, .normalize) != null);
}

test "fades pin their endpoints and clamp to the whole sample" {
    // fade OUT, LIN, over exactly the whole 8 frames (1000ms at 8Hz... use c5 8000, 1ms = 8 frames)
    var pcm = [_]i16{ 16000, 16000, 16000, 16000, 16000, 16000, 16000, 16000 };
    var sc = flatScalars(8);
    sc.c5speed = 8000;
    try t.expectEqual(@as(u32, 8), fadeFrames(&sc, 1)); // 1ms at 8kHz
    try t.expectEqual(@as(u32, 8), fadeFrames(&sc, 5000)); // clamps to length
    applyOp(&pcm, &sc, .{ .fade_out = .{ .ms = 1, .shape = .lin } });
    try t.expectEqual(@as(i16, 0), pcm[7]); // the tail IS silence
    try t.expectEqual(@as(i16, 14000), pcm[0]); // 1 - 1/8
    var k: usize = 1;
    while (k < 8) : (k += 1) try t.expect(pcm[k] < pcm[k - 1]); // monotonic
    // fade IN starts at exact silence
    var pcm2 = [_]i16{ 16000, 16000, 16000, 16000 };
    var sc2 = flatScalars(4);
    sc2.c5speed = 8000;
    applyOp(&pcm2, &sc2, .{ .fade_in = .{ .ms = 1, .shape = .lin } });
    try t.expectEqual(@as(i16, 0), pcm2[0]);
    try t.expectEqual(@as(i16, 12000), pcm2[3]); // 3/4 of the way up
    // COS: the midpoint carries half the energy, not half the level
    var pcm3 = [_]i16{ 16000, 16000, 16000, 16000 };
    var sc3 = flatScalars(4);
    sc3.c5speed = 8000;
    applyOp(&pcm3, &sc3, .{ .fade_out = .{ .ms = 1, .shape = .cos } });
    try t.expectEqual(@as(i16, 0), pcm3[3]);
    // t=2/4 -> cos²(π/4) = 0.5 exactly
    try t.expectEqual(@as(i16, 8000), pcm3[1]);
    // refusals: 0 ms, and sub-frame times
    try t.expect(refusal(&pcm3, &sc3, .{ .fade_out = .{ .ms = 0, .shape = .lin } }) != null);
    var slow = flatScalars(100);
    slow.c5speed = 100; // 1ms = 0.1 frames
    try t.expect(refusal(&pcm3, &slow, .{ .fade_in = .{ .ms = 1, .shape = .lin } }) != null);
}

test "ops stack additively and replay is their exact twin" {
    // pristine: 8 frames, loop 2..6
    const pristine = [_]i16{ 0, 100, 200, 300, 400, 500, 600, 700 };
    var psc = flatScalars(8);
    psc.c5speed = 8000;
    psc.loop = true;
    psc.loop_begin = 2;
    psc.loop_end = 6;
    // hand-applied: crop, then fade the CROPPED tail
    var hand: [8]i16 = pristine;
    var hsc = psc;
    applyOp(&hand, &hsc, .crop_loop);
    applyOp(&hand, &hsc, .{ .fade_out = .{ .ms = 1, .shape = .lin } });
    try t.expectEqual(@as(i16, 0), hand[3]); // the crop's tail, faded
    // replayed from pristine through the op list
    var work: [8]i16 = undefined;
    var wsc = Scalars{};
    const ops = [_]Op{ .crop_loop, .{ .fade_out = .{ .ms = 1, .shape = .lin } } };
    replay(&pristine, &psc, &work, &wsc, &ops);
    try t.expectEqual(hsc.length, wsc.length);
    try t.expectEqualSlices(i16, hand[0..hsc.length], work[0..wsc.length]);
    // pop one and replay: the crop-only state comes back exactly
    var crop_only: [8]i16 = pristine;
    var csc = psc;
    applyOp(&crop_only, &csc, .crop_loop);
    replay(&pristine, &psc, &work, &wsc, ops[0..1]);
    try t.expectEqualSlices(i16, crop_only[0..csc.length], work[0..wsc.length]);
    try t.expectEqual(csc.loop_end, wsc.loop_end);
}

test "the op stack pushes, pops and refuses past the cap" {
    var st = State{};
    st.open(.{ .slot = 4, .name = "kick" }, .{});
    try t.expectEqual(@as(usize, 0), st.ops_len);
    try t.expect(st.pushOp(.reverse, "REVERSE"));
    try t.expect(st.pushOp(.{ .fade_out = .{ .ms = 1000, .shape = .lin } }, "FADE OUT 1.000s"));
    try t.expectEqualStrings("FADE OUT 1.000s", st.opLabel(1));
    const popped = st.popOp() orelse return error.NothingPopped;
    try t.expect(popped == .fade_out);
    try t.expectEqual(@as(usize, 1), st.ops_len);
    while (!st.opsFull()) _ = st.pushOp(.reverse, "REVERSE");
    try t.expect(!st.pushOp(.reverse, "REVERSE"));
    try t.expectEqual(@as(usize, MAX_OPS), st.ops_len);
    while (st.popOp()) |_| {}
    try t.expectEqual(@as(?Op, null), st.popOp());
}

test "the form: buttons carry their ops from any focus" {
    var st = State{};
    st.open(.{ .slot = 1, .name = "x" }, .{ .fade_ms = 500, .fade_shape = .cos });
    // CROP is the landing focus
    try t.expectEqual(Wid.crop, @as(Wid, @enumFromInt(st.form.focused().id)));
    const eff = st.key(.enter, 0) orelse return error.NoEffect;
    try t.expect(eff.apply_op == .crop_loop);
    _ = st.key(.right, 0);
    try t.expect((st.key(.enter, 0) orelse return error.NoEffect).apply_op == .reverse);
    // the fades carry the knobs of the moment
    _ = st.key(.down, 0); // REVERSE (col 1) -> SHAPE (col 1)
    _ = st.key(.right, 0); // FADE IN
    const fi = (st.key(.enter, 0) orelse return error.NoEffect).apply_op;
    try t.expectEqual(@as(u32, 500), fi.fade_in.ms);
    try t.expectEqual(FadeShape.cos, fi.fade_in.shape);
}

// m64's ask on the hand pass ("a toggle button jam in the preview,
// instead of SPACE"): s102's law inside the popup — SPACE toggles,
// the piano plays the EDIT, the one-shot audition is retired.
test "the JAM switch: SPACE toggles, the piano owns the printables" {
    var st = State{};
    st.open(.{ .slot = 1, .name = "x" }, .{});
    try t.expect(!st.jam);
    // OFF: a digit is the num field's (walk to FADE ms first)
    _ = st.key(.down, 0);
    _ = st.key(.{ .char = '5' }, 0);
    _ = st.key(.enter, 0);
    try t.expectEqual(@as(u32, 5), st.fade_ms);
    // SPACE arms — silently (the next piano key speaks)
    try t.expectEqual(@as(?Effect, null), st.key(.{ .char = ' ' }, 0));
    try t.expect(st.jam);
    // a piano key plays the edit at its semitone ('q' = the upper C)
    const q = st.key(.{ .char = 'q' }, 0) orelse return error.NoEffect;
    try t.expectEqual(patedit.pianoSemitone('q').?, q.jam_note);
    // a piano DIGIT is the piano's too — the num field never sees it
    const d5 = st.key(.{ .char = '5' }, 0) orelse return error.NoEffect;
    try t.expectEqual(patedit.pianoSemitone('5').?, d5.jam_note);
    try t.expectEqual(@as(u32, 5), st.fade_ms); // unmoved
    // a printable that is no piano key stays quiet (both halves absolute)
    try t.expectEqual(@as(?Effect, null), st.key(.{ .char = '1' }, 0));
    // '[' / ']' move the octave (the session owns the number)
    try t.expectEqual(@as(i8, -1), (st.key(.{ .char = '[' }, 0) orelse return error.NoEffect).octave);
    try t.expectEqual(@as(i8, 1), (st.key(.{ .char = ']' }, 0) orelse return error.NoEffect).octave);
    // the form still answers the non-printables: ENTER applies MID-JAM
    _ = st.key(.up, 0); // back to row 0
    _ = st.key(.left, 0);
    _ = st.key(.right, 0); // REVERSE
    try t.expect((st.key(.enter, 0) orelse return error.NoEffect).apply_op == .reverse);
    // SPACE off CUTS the ringing note
    try t.expectEqual(@as(?Effect, Effect.jam_cut), st.key(.{ .char = ' ' }, 0));
    try t.expect(!st.jam);
    // ... and the [JAM] switch is the same toggle wearing a chip
    st.form.focus = 9; // jam
    try t.expectEqual(@as(?Effect, null), st.key(.enter, 0));
    try t.expect(st.jam);
    try t.expectEqual(@as(?Effect, Effect.jam_cut), st.key(.{ .adjust = 1 }, 0));
    try t.expect(!st.jam);
}

test "the FADE knob: digits commit, the LSDJ hand steps 10/100" {
    var st = State{};
    st.open(.{ .slot = 1, .name = "x" }, .{});
    _ = st.key(.down, 0); // fade_ms
    try t.expectEqual(Wid.fade_ms, @as(Wid, @enumFromInt(st.form.focused().id)));
    _ = st.key(.{ .char = '2' }, 0);
    _ = st.key(.{ .char = '5' }, 0);
    _ = st.key(.enter, 0);
    try t.expectEqual(@as(u32, 25), st.fade_ms);
    _ = st.key(.{ .adjust = 1 }, 0);
    try t.expectEqual(@as(u32, 35), st.fade_ms);
    _ = st.key(.{ .adjust = 10 }, 0);
    try t.expectEqual(@as(u32, 135), st.fade_ms);
    _ = st.key(.{ .adjust = -1 }, 0);
    _ = st.key(.{ .adjust = -10 }, 0);
    try t.expectEqual(@as(u32, 25), st.fade_ms);
    // the SHAPE switch answers both hands
    _ = st.key(.right, 0);
    try t.expectEqual(FadeShape.lin, st.fade_shape);
    _ = st.key(.enter, 0);
    try t.expectEqual(FadeShape.cos, st.fade_shape);
    _ = st.key(.{ .adjust = -1 }, 0);
    try t.expectEqual(FadeShape.lin, st.fade_shape);
}

test "ESC walks free when clean, arms over pending edits" {
    var st = State{};
    st.open(.{ .slot = 1, .name = "x" }, .{});
    // clean: one ESC closes
    try t.expectEqual(@as(?Effect, Effect.close), st.key(.esc, 0));
    // dirty: first arms, second inside the window closes
    _ = st.pushOp(.reverse, "REVERSE");
    try t.expectEqual(@as(?Effect, null), st.key(.esc, 10));
    try t.expect(st.escArmed(20));
    try t.expectEqual(@as(?Effect, Effect.close), st.key(.esc, 20));
    // an expired arm re-arms instead of closing
    _ = st.pushOp(.reverse, "REVERSE");
    try t.expectEqual(@as(?Effect, null), st.key(.esc, 100));
    try t.expectEqual(@as(?Effect, null), st.key(.esc, 100 + ARM_FRAMES + 2));
    // any other key stands the confirm down
    _ = st.key(.right, 300);
    try t.expect(!st.escArmed(301));
    // [CLOSE] is ESC wearing a button: ENTER-ENTER discards too, and
    // the two hands mix (ESC finishes what ENTER armed)
    st.form.focus = 8; // close
    try t.expectEqual(@as(?Effect, null), st.key(.enter, 400));
    try t.expectEqual(@as(?Effect, Effect.close), st.key(.enter, 410));
    _ = st.pushOp(.reverse, "REVERSE");
    try t.expectEqual(@as(?Effect, null), st.key(.enter, 500));
    try t.expectEqual(@as(?Effect, Effect.close), st.key(.esc, 510));
}

test "the mirror: columns, markers and the exact peak" {
    // 52 frames, one per column: a ramp up
    var pcm: [52]i16 = undefined;
    for (&pcm, 0..) |*v, i| v.* = @intCast(@as(i32, @intCast(i)) * 512 - 12800);
    var sc = flatScalars(52);
    sc.loop = true;
    sc.loop_begin = 13;
    sc.loop_end = 39;
    var st = State{};
    st.open(.{ .slot = 1, .name = "ramp" }, .{});
    recomputeMirror(&pcm, &sc, &st);
    try t.expectEqual(@as(i8, -50), st.wave_lo[0]); // -12800 >> 8
    try t.expect(st.wave_hi[51] > 50);
    try t.expectApproxEqAbs(@as(f32, 13312.0 / 32768.0), st.peak, 0.001);
    try t.expectEqual(@as(usize, 13), frameCol(&st.sc, 13));
    try t.expectEqual(@as(usize, 39), frameCol(&st.sc, 39));
    try t.expectEqual(@as(usize, ENV_W - 1), frameCol(&st.sc, 52));
    // the scalar snapshot rode along
    try t.expect(st.sc.loop);
    try t.expectEqual(@as(u32, 39), st.sc.loop_end);
}
