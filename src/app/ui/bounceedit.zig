//! THE BLOCK BOUNCE's popup reducer (M39) — the mark's own render
//! popup: ^B on the pattern page renders the block to a preview
//! buffer, SPACE auditions it, and the two WRITE buttons land it as a
//! .wav beside the song and/or in an IT P## sample slot.
//!
//! The exportedit house rules apply verbatim: keys come in as
//! widgets.FormKey (main translates movy once), effects go out as
//! VALUES the apply site interprets, no Session/undo/allocator in
//! here. The popup AUTO-RENDERS: it opens in `.running`, and a change
//! to a render knob (ROOM/TAIL) re-renders on the spot — there is no
//! RENDER button and no stale preview to explain. The PCM itself
//! stays session-side; this file holds only what the draw needs (the
//! downsampled wave + the numbers).

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const widgets = @import("widgets.zig");
const wav = duet.audio.wav;

/// The popup's inner width = the wave/envelope slot count (export's).
pub const ENV_W: usize = 52;
pub const NAME_MAX = widgets.TEXT_MAX;
/// The overwrite confirm's arming window, UI frames (~2 s at 60 fps).
pub const ARM_FRAMES: u32 = 120;

pub const Phase = enum { running, preview, failed };

/// TAIL — what happens at the block's last row (m64's ruling: CUT is
/// the default; the knob buys the ring-out).
pub const Tail = enum(u8) {
    off,
    half,
    one,
    two,
    five,

    pub fn frames(self: Tail, rate: u32) u64 {
        return switch (self) {
            .off => 0,
            .half => rate / 2,
            .one => rate,
            .two => @as(u64, rate) * 2,
            .five => @as(u64, rate) * 5,
        };
    }
    pub fn label(self: Tail) []const u8 {
        return switch (self) {
            .off => "CUT",
            .half => "+0.5s",
            .one => "+1s",
            .two => "+2s",
            .five => "+5s",
        };
    }
    pub fn step(self: Tail, dir: i8) Tail {
        const n = @intFromEnum(self);
        const last = @intFromEnum(Tail.five);
        return if (dir >= 0)
            @enumFromInt(if (n == last) 0 else n + 1)
        else
            @enumFromInt(if (n == 0) last else n - 1);
    }
};

pub const Chans = enum(u8) {
    stereo,
    mono,
    pub fn label(self: Chans) []const u8 {
        return switch (self) {
            .stereo => "STEREO",
            .mono => "MONO",
        };
    }
};

/// The column family the mark stood in — the scope line names it.
pub const Family = enum(u8) {
    it,
    sd,
    syn,
    dusk,
    mix,
    pub fn label(self: Family) []const u8 {
        return switch (self) {
            .it => "[IT]",
            .sd => "[SID]",
            .syn => "[DUST]",
            .dusk => "[DUSK]",
            .mix => "[ALL]",
        };
    }
};

pub const Wid = enum(u8) { name, room, tail, fmt, chans, loop, slot, wav, pslot, close };

pub const FORM_WIDGETS = [_]widgets.FormWidget{
    .{ .id = @intFromEnum(Wid.name), .kind = .text, .row = 0, .col = 0 },
    .{ .id = @intFromEnum(Wid.room), .kind = .cycle, .row = 1, .col = 0 },
    .{ .id = @intFromEnum(Wid.tail), .kind = .cycle, .row = 1, .col = 1 },
    .{ .id = @intFromEnum(Wid.fmt), .kind = .cycle, .row = 2, .col = 0 },
    .{ .id = @intFromEnum(Wid.chans), .kind = .cycle, .row = 2, .col = 1 },
    .{ .id = @intFromEnum(Wid.loop), .kind = .cycle, .row = 2, .col = 2 },
    .{ .id = @intFromEnum(Wid.slot), .kind = .cycle, .row = 3, .col = 0 },
    .{ .id = @intFromEnum(Wid.wav), .kind = .button, .row = 4, .col = 0 },
    .{ .id = @intFromEnum(Wid.pslot), .kind = .button, .row = 4, .col = 1 },
    .{ .id = @intFromEnum(Wid.close), .kind = .button, .row = 4, .col = 2 },
};

/// Widget-INDEX bits of everything that only exists with an IT module
/// to hold samples: CHANS, LOOP, SLOT and [WRITE P##].
pub const NO_MODULE_HIDDEN: u32 = (1 << 4) | (1 << 5) | (1 << 6) | (1 << 8);

/// What the apply site must do. `rerender` = a render knob moved and
/// the preview re-renders on the spot (the no-stale rule).
pub const Effect = enum { rerender, audition, write_wav, write_slot, close };

/// Facts frozen at popup open (the transport stops, the popup is
/// modal — nothing underneath moves until a WRITE runs).
pub const OpenCtx = struct {
    /// where the wav goes when that is not beside the song: "in Documents"
    into: []const u8 = "",
    /// default wav/sample stem — "<song>-p<pat>"
    name: []const u8 = "untitled",
    pattern: u16 = 0,
    row0: u16 = 0,
    row1: u16 = 0,
    /// 0-based grid channels of the mark's run
    ch_lo: u8 = 0,
    ch_hi: u8 = 0,
    fam: Family = .it,
    /// an IT module is in session: P## widgets exist
    has_module: bool = false,
    /// first blank P## (1-based; 0 = the bank is full)
    first_blank: u8 = 0,
    /// occupied P## slots, bit (n-1) of word (n-1)/64
    occ: [4]u64 = @splat(0),
    /// the row math's frame estimate (progress denominator)
    est_frames: u64 = 1,
};

/// Progress mirror, filled by main between job steps (same thread).
pub const Run = struct {
    frames: u64 = 0,
    env: [ENV_W]u8 = @splat(0),
    xrt: f32 = 0,
};

pub const State = struct {
    phase: Phase = .running,
    form: widgets.Form = .{ .widgets = &FORM_WIDGETS },

    name: [NAME_MAX]u8 = @splat(' '),
    name_len: usize = 0,
    with_room: bool = true,
    tail: Tail = .off,
    format: wav.Format = .pcm16,
    chans: Chans = .stereo,
    loop: bool = false,
    /// target P## (1-based). 0 only when the bank is FULL at open.
    slot: u8 = 0,

    ctx: OpenCtx = .{},
    run: Run = .{},

    // ---- the preview (main fills all of this at render-done) ----
    /// downsampled wave, per popup column: min/max of the frame span,
    /// -128..127 of full scale
    wave_lo: [ENV_W]i8 = @splat(0),
    wave_hi: [ENV_W]i8 = @splat(0),
    frames: u64 = 0,
    peak: f32 = 0,
    clips: u64 = 0,

    /// the current SLOT's occupant name (main mirrors it on any slot
    /// change — one fact, the module's)
    slot_name: [NAME_MAX]u8 = @splat(' '),
    slot_name_len: usize = 0,

    /// the inline receipt ("WROTE ..." / "P0A <- ...") — the popup
    /// stays open after a write, so it lands here, not on the HUD
    msg: [64]u8 = @splat(' '),
    msg_len: usize = 0,

    /// overwrite confirm: frame armed +1 (0 = not armed)
    confirm_armed: u32 = 0,

    pub fn open(st: *State, ctx: OpenCtx, keep: struct {
        with_room: bool = true,
        tail: Tail = .off,
        format: wav.Format = .pcm16,
        chans: Chans = .stereo,
        loop: bool = false,
    }) void {
        st.* = .{ .ctx = ctx };
        st.with_room = keep.with_room;
        st.tail = keep.tail;
        st.format = keep.format;
        st.chans = keep.chans;
        st.loop = keep.loop;
        st.slot = ctx.first_blank;
        st.name_len = @min(ctx.name.len, NAME_MAX);
        @memcpy(st.name[0..st.name_len], ctx.name[0..st.name_len]);
        if (st.name_len == 0) {
            const u = "bounce";
            st.name_len = u.len;
            @memcpy(st.name[0..u.len], u);
        }
        if (!ctx.has_module) st.form.setHidden(NO_MODULE_HIDDEN);
    }

    pub fn nameSlice(st: *const State) []const u8 {
        return st.name[0..st.name_len];
    }
    pub fn slotName(st: *const State) []const u8 {
        return st.slot_name[0..st.slot_name_len];
    }
    pub fn setSlotName(st: *State, s: []const u8) void {
        st.slot_name_len = @min(s.len, st.slot_name.len);
        @memcpy(st.slot_name[0..st.slot_name_len], s[0..st.slot_name_len]);
    }
    pub fn message(st: *const State) []const u8 {
        return st.msg[0..st.msg_len];
    }
    pub fn setMessage(st: *State, s: []const u8) void {
        st.msg_len = @min(s.len, st.msg.len);
        @memcpy(st.msg[0..st.msg_len], s[0..st.msg_len]);
    }

    pub fn slotOccupied(st: *const State, slot: u8) bool {
        if (slot == 0) return false;
        const n: usize = slot - 1;
        return (st.ctx.occ[n / 64] >> @intCast(n % 64)) & 1 != 0;
    }

    pub fn confirmArmed(st: *const State, frame: u32) bool {
        return st.confirm_armed != 0 and
            frame + 1 -% st.confirm_armed <= ARM_FRAMES;
    }

    /// number of rows the block spans (inclusive)
    pub fn rowCount(st: *const State) u32 {
        return @as(u32, st.ctx.row1) - st.ctx.row0 + 1;
    }

    pub fn key(st: *State, k: widgets.FormKey, frame: u32) ?Effect {
        switch (st.phase) {
            // the render is the popup's own doing (auto): ESC just
            // leaves — the apply site aborts the job with it
            .running => return if (k == .esc) .close else null,
            .failed => return switch (k) {
                .enter, .esc => .close,
                else => null,
            },
            .preview => return st.previewKey(k, frame),
        }
    }

    fn previewKey(st: *State, k: widgets.FormKey, frame: u32) ?Effect {
        // SPACE auditions — everywhere except inside the name edit,
        // where the alphabet stays the field's (the M38 text rule)
        if (!st.form.editing) {
            switch (k) {
                .char => |ch| if (ch == ' ') return .audition,
                else => {},
            }
        }
        switch (st.form.key(k)) {
            .none => if (k == .esc) return .close,
            .moved => {},
            .activated => |id| switch (@as(Wid, @enumFromInt(id))) {
                .wav => return .write_wav,
                .pslot => return st.armWriteSlot(frame),
                .close => return .close,
                .room, .tail, .fmt, .chans, .loop, .slot => return st.stepKnob(@enumFromInt(id), 1),
                else => {},
            },
            .cycled => |cy| return st.stepKnob(
                @enumFromInt(cy.id),
                if (cy.delta >= 0) @as(i8, 1) else -1,
            ) orelse blk: {
                // SLOT answers the LSDJ hand at full coarseness
                if (@as(Wid, @enumFromInt(cy.id)) == .slot and
                    (cy.delta >= 10 or cy.delta <= -10))
                {
                    st.walkSlot(if (cy.delta > 0) 9 else -9);
                }
                break :blk null;
            },
            .edit_begin => st.form.startEdit(st.nameSlice()),
            .text_commit => {
                const s = st.form.editText();
                st.name_len = 0;
                for (s) |ch| {
                    if (ch == '/' or ch == 0) continue; // names, not paths
                    st.name[st.name_len] = ch;
                    st.name_len += 1;
                }
                if (std.mem.trim(u8, st.nameSlice(), " ").len == 0) {
                    const u = "bounce";
                    st.name_len = u.len;
                    @memcpy(st.name[0..u.len], u);
                }
                st.confirm_armed = 0;
            },
            .text_cancel => {},
            .num_commit, .num_adjust => {},
        }
        return null;
    }

    /// [WRITE P##]: a blank slot writes on the first ENTER; an
    /// occupied one arms, and the second ENTER inside the window
    /// overwrites — the file dialog's own second-ENTER rule.
    fn armWriteSlot(st: *State, frame: u32) ?Effect {
        if (st.slot == 0) return null; // bank full — the hint says it
        if (!st.slotOccupied(st.slot) or st.confirmArmed(frame)) {
            st.confirm_armed = 0;
            return .write_slot;
        }
        st.confirm_armed = frame + 1;
        return null;
    }

    /// One knob, one step. Render knobs (ROOM/TAIL) return `.rerender`
    /// — the preview follows the knobs, never the other way round.
    fn stepKnob(st: *State, id: Wid, dir: i8) ?Effect {
        switch (id) {
            .room => {
                st.with_room = !st.with_room;
                return .rerender;
            },
            .tail => {
                st.tail = st.tail.step(dir);
                return .rerender;
            },
            .fmt => st.format = if (st.format == .pcm16) .float32 else .pcm16,
            .chans => st.chans = if (st.chans == .stereo) .mono else .stereo,
            .loop => st.loop = !st.loop,
            .slot => st.walkSlot(dir),
            else => {},
        }
        return null;
    }

    /// SLOT walks 1..FF and wraps; 0 (bank full at open) never moves —
    /// there is nowhere to move it to.
    fn walkSlot(st: *State, d: i16) void {
        if (st.slot == 0) return;
        var n: i16 = st.slot;
        n += d;
        while (n < 1) n += 255;
        while (n > 255) n -= 255;
        st.slot = @intCast(n);
        st.confirm_armed = 0;
    }
};

// ------------------------------------------------------------- tests

const t = std.testing;

fn openTest(st: *State, has_module: bool) void {
    var ctx = OpenCtx{
        .name = "kikk-p04",
        .pattern = 4,
        .row0 = 0,
        .row1 = 15,
        .ch_lo = 4,
        .ch_hi = 7,
        .fam = .it,
        .has_module = has_module,
        .first_blank = 3,
        .est_frames = 92160,
    };
    ctx.occ[0] = 0b011; // P01, P02 occupied
    st.open(ctx, .{});
}

test "bounce: opens rendering, knobs remembered, slot seeds first blank" {
    var st = State{};
    openTest(&st, true);
    try t.expectEqual(Phase.running, st.phase);
    try t.expectEqualStrings("kikk-p04", st.nameSlice());
    try t.expectEqual(@as(u8, 3), st.slot);
    try t.expect(!st.slotOccupied(3));
    try t.expect(st.slotOccupied(1));
    st.open(st.ctx, .{ .with_room = false, .tail = .two, .loop = true });
    try t.expect(!st.with_room);
    try t.expectEqual(Tail.two, st.tail);
    try t.expect(st.loop);
}

test "bounce: no module hides the P## widgets" {
    var st = State{};
    openTest(&st, false);
    try t.expect(st.form.isHidden(4)); // chans
    try t.expect(st.form.isHidden(6)); // slot
    try t.expect(st.form.isHidden(8)); // [WRITE P##]
    openTest(&st, true);
    try t.expect(!st.form.isHidden(6));
}

test "bounce: ROOM and TAIL re-render, the others don't" {
    var st = State{};
    openTest(&st, true);
    st.phase = .preview;
    _ = st.key(.down, 0); // NAME -> ROOM
    try t.expectEqual(Wid.room, @as(Wid, @enumFromInt(st.form.focused().id)));
    try t.expectEqual(@as(?Effect, .rerender), st.key(.enter, 0));
    try t.expect(!st.with_room);
    _ = st.key(.right, 0); // TAIL
    try t.expectEqual(@as(?Effect, .rerender), st.key(.{ .adjust = 1 }, 0));
    try t.expectEqual(Tail.half, st.tail);
    try t.expectEqual(@as(?Effect, .rerender), st.key(.{ .adjust = -1 }, 0));
    try t.expectEqual(Tail.off, st.tail);
    _ = st.key(.left, 0); // back to ROOM
    _ = st.key(.down, 0); // FMT (row 2, col 0)
    try t.expectEqual(Wid.fmt, @as(Wid, @enumFromInt(st.form.focused().id)));
    try t.expectEqual(@as(?Effect, null), st.key(.enter, 0));
    try t.expectEqual(wav.Format.float32, st.format);
}

test "bounce: SPACE auditions except inside the name edit" {
    var st = State{};
    openTest(&st, true);
    st.phase = .preview;
    try t.expectEqual(@as(?Effect, .audition), st.key(.{ .char = ' ' }, 0));
    _ = st.key(.enter, 0); // NAME -> edit_begin -> startEdit
    try t.expect(st.form.editing);
    try t.expectEqual(@as(?Effect, null), st.key(.{ .char = ' ' }, 0));
    _ = st.key(.enter, 0); // commit
    try t.expect(!st.form.editing);
}

test "bounce: the slot walk wraps 1..FF and answers both hands" {
    var st = State{};
    openTest(&st, true);
    st.phase = .preview;
    st.form.focus = 6; // SLOT
    _ = st.key(.{ .adjust = -1 }, 0);
    try t.expectEqual(@as(u8, 2), st.slot);
    _ = st.key(.{ .adjust = -1 }, 0);
    _ = st.key(.{ .adjust = -1 }, 0);
    try t.expectEqual(@as(u8, 255), st.slot); // 1 wraps to FF
    _ = st.key(.{ .adjust = 1 }, 0);
    try t.expectEqual(@as(u8, 1), st.slot);
    _ = st.key(.{ .adjust = 10 }, 0); // the coarse hand: +10
    try t.expectEqual(@as(u8, 11), st.slot);
    _ = st.key(.enter, 0); // ENTER walks forward too
    try t.expectEqual(@as(u8, 12), st.slot);
}

test "bounce: overwrite arms on an occupied slot, writes on a blank" {
    var st = State{};
    openTest(&st, true);
    st.phase = .preview;
    st.form.focus = 8; // [WRITE P##]
    // blank slot 3: first ENTER writes
    try t.expectEqual(@as(?Effect, .write_slot), st.key(.enter, 10));
    // occupied slot 1: first ENTER arms, second fires
    st.slot = 1;
    try t.expectEqual(@as(?Effect, null), st.key(.enter, 20));
    try t.expect(st.confirmArmed(30));
    try t.expectEqual(@as(?Effect, .write_slot), st.key(.enter, 30));
    // an ENTER after the window re-arms instead
    st.slot = 1;
    try t.expectEqual(@as(?Effect, null), st.key(.enter, 40));
    try t.expectEqual(@as(?Effect, null), st.key(.enter, 40 + ARM_FRAMES + 2));
    // moving the slot disarms
    try t.expectEqual(@as(?Effect, null), st.key(.enter, 50));
    st.form.focus = 6;
    _ = st.key(.{ .adjust = 1 }, 0);
    st.form.focus = 8;
    try t.expectEqual(@as(?Effect, null), st.key(.enter, 51));
}

test "bounce: running ESC closes, failed ENTER closes" {
    var st = State{};
    openTest(&st, true);
    try t.expectEqual(@as(?Effect, .close), st.key(.esc, 0));
    try t.expectEqual(@as(?Effect, null), st.key(.enter, 0));
    st.phase = .failed;
    try t.expectEqual(@as(?Effect, .close), st.key(.enter, 0));
}

test "bounce: tail frames are the knob's own arithmetic" {
    try t.expectEqual(@as(u64, 0), Tail.off.frames(48000));
    try t.expectEqual(@as(u64, 24000), Tail.half.frames(48000));
    try t.expectEqual(@as(u64, 240000), Tail.five.frames(48000));
}
