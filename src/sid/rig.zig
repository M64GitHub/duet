//! THE RIG — the project's SID inventory and the pattern grid's column map.
//!
//! A DUET project holds ONE IT module and up to four SID chips. That
//! asymmetry is the whole design (m64, session 17): IT channels are a free
//! abstraction — itf.Module is `cells[row * 64 + chan]` whether you use the
//! columns or not — while SID voices are HARDWARE: three oscillators
//! sharing one filter and one volume register. So the rig is an inventory
//! of chips, not a list of formats, and adding a chip is the only way past
//! the three-voice wall. Up to four, because that is SID-Wizard's own cap
//! (SIDwizard-4SID ships, and CHN_AMOUNT = 3 * SID_AMOUNT).
//!
//! THE FIXED HOME. Chip c voice v always lives at pattern channel
//! SD_BASE + c*3 + v — channels 52..63, never anywhere else. That reads
//! oddly next to "the SID columns sit right after the PCM columns", which
//! is what the grid actually shows; the two are reconciled by making
//! adjacency a VIEW fact (see columns()) rather than a storage fact. The
//! reason is a contradiction that appears the moment both of the other
//! rules are taken seriously:
//!
//!   - PARKING NEVER DESTROYS. Switching a chip off, or shrinking the IT
//!     channel count, keeps every byte those columns held — so the switch
//!     is reversible, and a reversible switch needs no warning dialog.
//!   - THE SD BLOCK IS CONTIGUOUS AND FOLLOWS THE LIVE IT COLUMNS.
//!
//! Store the block right after the live IT columns and shrinking IT from
//! 12 to 8 slides the SD block down onto channels 8..11 — which are
//! holding parked bytes. Collision, and every reversibility guarantee dies
//! there. Pinning the block to the tail of the 64 dissolves it: nothing
//! ever moves, so nothing can ever land on anything, and BOTH switches
//! stay free, instant and reversible. No relocation pass, nothing to do
//! device-stopped, nothing to get wrong under the audio thread.
//!
//! It costs almost nothing because the IT writer only emits channels that
//! have content: empty columns are zero bytes on disk, and chan_pan[64] is
//! written in full regardless. The real price is one constraint (the IT
//! side caps at 52 columns while any chip is live) and one cosmetic wart
//! (a foreign tracker reports ~58 channels for a duet, mostly empty and
//! pan-disabled). Both are stated out loud in the cockpit.
//!
//! Free-form rigs still work: `--sid-channels 4,5,6` and pre-session-17
//! projects point chip 0's voices anywhere, so `chans` is stored rather
//! than derived. The cockpit only ever writes the fixed home.
//!
//! Pure Zig — no C imports, no module dependency, the rule swhybrid
//! follows — so `zig build test` stays reSID-free and the whole thing is
//! unit-testable like the form kit.

const std = @import("std");

/// SID-Wizard's cap: SIDwizard-4SID ships and saves .swq.
pub const MAX_SIDS: usize = 4;
pub const VOICES: usize = 3;
pub const MAX_SD_CHANS: usize = MAX_SIDS * VOICES; // 12

/// itf.MAX_CHANNELS, restated so this module stays dependency-free.
/// rig_matches_it_format in player_tests.zig pins the two together.
pub const MAX_CHANNELS: usize = 64;

/// Channel of chip 0 voice 0 — everything at or above is SID territory.
pub const SD_BASE: usize = MAX_CHANNELS - MAX_SD_CHANS; // 52
/// IT columns available while any chip is live.
pub const IT_CAP: usize = SD_BASE; // 52

/// Chip model. Values match sid/engine.zig's Model (a C-ABI enum this
/// module deliberately does not import); main.zig converts across with
/// @intFromEnum behind a comptime assert.
pub const Model = enum(u8) {
    mos6581 = 0,
    mos8580 = 1,

    pub fn name(self: Model) []const u8 {
        return switch (self) {
            .mos6581 => "6581",
            .mos8580 => "8580",
        };
    }

    /// Parse the CLI/.zon spelling; null for anything else.
    pub fn parse(s: []const u8) ?Model {
        if (std.mem.eql(u8, s, "6581")) return .mos6581;
        if (std.mem.eql(u8, s, "8580")) return .mos8580;
        return null;
    }
};

pub const Error = error{
    /// More live IT columns than the SD home leaves room for.
    ItChannelsOverCap,
    ItChannelsZero,
    ChipIndexOutOfRange,
    /// A free-form binding overlaps the live IT columns or another chip.
    ChannelCollision,
};

/// Which chip and voice a pattern channel drives (both 0-based).
pub const Loc = struct { chip: u8, voice: u8 };

/// A voice with no pattern channel behind it. Only free-form rigs make
/// these — `--sid-channels 4,5` binds two of chip 0's three voices — but
/// once one exists it must be invisible everywhere: not drawn, not
/// masked, not counted, and never a collision.
pub const UNBOUND: u8 = 255;

pub const Chip = struct {
    /// null = PARKED. The three columns keep their bytes and their
    /// pan-disable; they stop being drawn and stop being fed a chip.
    /// Switch it back on and the notes are exactly where they were.
    model: ?Model = null,
    /// -100 hard left .. +100 hard right. A DUET-side monitor setting:
    /// SWM modules carry no stereo pan, so export drops it with a receipt.
    pan: i8 = 0,
    /// Where this chip's three voices live in the 64-channel grid.
    /// Rig.init() fills the fixed home; only free-form rigs differ.
    chans: [VOICES]u8 = .{ 0, 0, 0 },
};

/// Chip c's home channels — the cockpit never writes anything else.
pub fn homeChans(chip: usize) [VOICES]u8 {
    var out: [VOICES]u8 = undefined;
    for (&out, 0..) |*ch, v| ch.* = @intCast(SD_BASE + chip * VOICES + v);
    return out;
}

pub const Rig = struct {
    chips: [MAX_SIDS]Chip = @splat(.{}),
    /// Live PCM columns — the leftmost `it_channels` of the grid. Purely
    /// a view/play number: the module is 64 wide either way, so lowering
    /// this PARKS columns rather than deleting them.
    it_channels: u8 = 4,

    pub fn init() Rig {
        var r = Rig{};
        for (&r.chips, 0..) |*c, i| c.chans = homeChans(i);
        return r;
    }

    // ---- inventory -------------------------------------------------

    pub fn active(self: *const Rig, chip: usize) bool {
        return chip < MAX_SIDS and self.chips[chip].model != null;
    }

    pub fn activeCount(self: *const Rig) usize {
        var n: usize = 0;
        for (&self.chips) |c| {
            if (c.model != null) n += 1;
        }
        return n;
    }

    /// Live SID columns — three per active chip, less any unbound voice.
    pub fn sdChanCount(self: *const Rig) usize {
        var n: usize = 0;
        for (&self.chips) |c| {
            if (c.model == null) continue;
            for (c.chans) |ch| {
                if (ch < MAX_CHANNELS) n += 1;
            }
        }
        return n;
    }

    /// Bit per pattern channel bound to a live SID voice — what
    /// patedit.kindOf reads to decide a cell's dialect. Parked chips are
    /// NOT in it: their columns are hidden, so nothing can interpret
    /// their bytes as anything at all.
    pub fn sdMask(self: *const Rig) u64 {
        var mask: u64 = 0;
        for (&self.chips) |c| {
            if (c.model == null) continue;
            for (c.chans) |ch| {
                if (ch < MAX_CHANNELS) mask |= @as(u64, 1) << @intCast(ch);
            }
        }
        return mask;
    }

    /// How many IT columns this rig may show. The 52 cap is the price of
    /// the fixed home — with no chip live there is nothing to protect and
    /// the whole 64 is available.
    pub fn itCap(self: *const Rig) usize {
        return if (self.activeCount() > 0) IT_CAP else MAX_CHANNELS;
    }

    // ---- the view column map ---------------------------------------

    /// Columns the grid draws: the live IT channels, then every active
    /// chip's three voices in chip order. This is where "contiguous and
    /// appended" is true — storage stays at the fixed home so that
    /// nothing has to move when either count changes.
    pub fn colCount(self: *const Rig) usize {
        return @as(usize, self.it_channels) + self.sdChanCount();
    }

    /// View column where the SD block begins — the seam SPLIT pins to the
    /// right edge, and the boundary LEFT/RIGHT crosses without a key.
    pub fn sdColStart(self: *const Rig) usize {
        return self.it_channels;
    }

    /// Pattern channel drawn at a view column, or null past the end.
    pub fn colChan(self: *const Rig, col: usize) ?u8 {
        if (col < self.it_channels) return @intCast(col);
        var rest = col - self.it_channels;
        for (&self.chips) |c| {
            if (c.model == null) continue;
            for (c.chans) |ch| {
                if (ch >= MAX_CHANNELS) continue; // unbound: no column
                if (rest == 0) return ch;
                rest -= 1;
            }
        }
        return null;
    }

    /// The inverse — where a channel is drawn, or null when it is parked
    /// (a chip that is off, or an IT column past it_channels).
    pub fn colOf(self: *const Rig, chan: u8) ?usize {
        if (chan >= MAX_CHANNELS) return null;
        if (chan < self.it_channels and self.sdMask() >> @intCast(chan) & 1 == 0)
            return chan;
        var col: usize = self.it_channels;
        for (&self.chips) |c| {
            if (c.model == null) continue;
            for (c.chans) |ch| {
                if (ch >= MAX_CHANNELS) continue;
                if (ch == chan) return col;
                col += 1;
            }
        }
        return null;
    }

    /// Fill `out` with the drawn columns' channels; returns the used head.
    pub fn columns(self: *const Rig, out: *[MAX_CHANNELS]u8) []const u8 {
        const n = @min(self.colCount(), MAX_CHANNELS);
        var i: usize = 0;
        while (i < n) : (i += 1) out[i] = self.colChan(i) orelse 0;
        return out[0..n];
    }

    /// Which chip and voice a channel drives — parked chips included, so
    /// the cockpit can name a parked chip's columns.
    pub fn locOf(self: *const Rig, chan: u8) ?Loc {
        if (chan >= MAX_CHANNELS) return null;
        for (&self.chips, 0..) |c, ci| {
            for (c.chans, 0..) |ch, v| {
                if (ch == chan) return .{ .chip = @intCast(ci), .voice = @intCast(v) };
            }
        }
        return null;
    }

    /// The column header: "CH01".."CH64" for PCM, "1:1".."4:3" for a SID
    /// voice. Chip:voice was always the interesting fact about an SD
    /// column — with the fixed home the channel number is an
    /// implementation detail, and with four chips the chip number is what
    /// you actually need to read.
    pub fn label(self: *const Rig, chan: u8, buf: *[4]u8) []const u8 {
        if (self.locOf(chan)) |l| {
            buf[0] = '1' + l.chip;
            buf[1] = ':';
            buf[2] = '1' + l.voice;
            return buf[0..3];
        }
        buf[0] = 'C';
        buf[1] = 'H';
        buf[2] = '0' + @as(u8, @intCast((@as(usize, chan) + 1) / 10));
        buf[3] = '0' + @as(u8, @intCast((@as(usize, chan) + 1) % 10));
        return buf[0..4];
    }

    // ---- mutation (validating) -------------------------------------

    pub fn setItChannels(self: *Rig, n: u8) Error!void {
        if (n == 0) return Error.ItChannelsZero;
        if (n > self.itCap()) return Error.ItChannelsOverCap;
        const save = self.it_channels;
        self.it_channels = n;
        self.validate() catch |e| {
            self.it_channels = save;
            return e;
        };
    }

    /// Activate a chip (model) or PARK it (null). Parking always works —
    /// nothing is lost, so nothing can refuse. Activating can refuse when
    /// the IT side is already using the channels the chip needs.
    pub fn setModel(self: *Rig, chip: usize, m: ?Model) Error!void {
        if (chip >= MAX_SIDS) return Error.ChipIndexOutOfRange;
        const save = self.chips[chip].model;
        self.chips[chip].model = m;
        if (m == null) return; // parking cannot break anything
        if (self.it_channels > self.itCap()) {
            self.chips[chip].model = save;
            return Error.ItChannelsOverCap;
        }
        self.validate() catch |e| {
            self.chips[chip].model = save;
            return e;
        };
    }

    /// The free-form binding (`--sid-channels`, legacy projects).
    pub fn setChans(self: *Rig, chip: usize, chans: [VOICES]u8) Error!void {
        if (chip >= MAX_SIDS) return Error.ChipIndexOutOfRange;
        const save = self.chips[chip].chans;
        self.chips[chip].chans = chans;
        self.validate() catch |e| {
            self.chips[chip].chans = save;
            return e;
        };
    }

    pub fn setPan(self: *Rig, chip: usize, pan: i8) Error!void {
        if (chip >= MAX_SIDS) return Error.ChipIndexOutOfRange;
        self.chips[chip].pan = @max(@as(i8, -100), @min(@as(i8, 100), pan));
    }

    /// No live SID voice may sit on a live IT column or on another live
    /// chip's voice. Only reachable through free-form bindings — the
    /// fixed home tiles 52..63 exactly and can never collide.
    pub fn validate(self: *const Rig) Error!void {
        if (self.it_channels == 0) return Error.ItChannelsZero;
        if (self.it_channels > self.itCap()) return Error.ItChannelsOverCap;
        var seen: u64 = 0;
        for (&self.chips) |c| {
            if (c.model == null) continue;
            for (c.chans) |ch| {
                if (ch >= MAX_CHANNELS) continue; // UNBOUND: nothing to clash with
                const bit = @as(u64, 1) << @intCast(ch);
                if (seen & bit != 0) return Error.ChannelCollision;
                if (ch < self.it_channels) return Error.ChannelCollision;
                seen |= bit;
            }
        }
    }
};

// ---- tests ---------------------------------------------------------

const t = std.testing;

test "fixed home: the four chips tile channels 52..63 exactly" {
    try t.expectEqual(@as(usize, 52), SD_BASE);
    var seen: u64 = 0;
    for (0..MAX_SIDS) |c| {
        for (homeChans(c), 0..) |ch, v| {
            try t.expectEqual(@as(u8, @intCast(SD_BASE + c * VOICES + v)), ch);
            seen |= @as(u64, 1) << @intCast(ch);
        }
    }
    // 12 distinct channels, the top of the 64, nothing below SD_BASE
    try t.expectEqual(@as(usize, MAX_SD_CHANS), @popCount(seen));
    try t.expectEqual(@as(u64, 0), seen & ((@as(u64, 1) << SD_BASE) - 1));
}

test "a chipless rig is a plain IT song with the whole 64 available" {
    const r = Rig.init();
    try t.expectEqual(@as(usize, 0), r.activeCount());
    try t.expectEqual(@as(usize, 4), r.colCount());
    try t.expectEqual(@as(u64, 0), r.sdMask());
    try t.expectEqual(@as(usize, 64), r.itCap());
}

test "one chip: three columns appended after the live IT columns" {
    var r = Rig.init();
    try r.setModel(0, .mos8580);
    try t.expectEqual(@as(usize, 7), r.colCount());
    try t.expectEqual(@as(usize, 4), r.sdColStart());

    var buf: [MAX_CHANNELS]u8 = undefined;
    try t.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 52, 53, 54 }, r.columns(&buf));

    // the mask names the STORED channels, not the drawn columns
    try t.expectEqual(@as(u64, 0b111) << 52, r.sdMask());
    try t.expectEqual(@as(usize, 52), r.itCap()); // a chip is live now
}

test "a gap in the rack closes in the view: chips 1 and 3 draw adjacent" {
    var r = Rig.init();
    try r.setModel(0, .mos8580);
    try r.setModel(2, .mos6581); // chip 2 (index) live, chip 1 parked
    var buf: [MAX_CHANNELS]u8 = undefined;
    try t.expectEqualSlices(
        u8,
        &.{ 0, 1, 2, 3, 52, 53, 54, 58, 59, 60 },
        r.columns(&buf),
    );
    // chip 3's first voice is stored at 58 but DRAWN right after 54
    try t.expectEqual(@as(?usize, 7), r.colOf(58));
    try t.expectEqual(@as(?u8, 58), r.colChan(7));
    // the parked chip's columns are nowhere in the view
    try t.expectEqual(@as(?usize, null), r.colOf(55));
}

// The contradiction the fixed home exists to dissolve. With the SD block
// stored right after the live IT columns, shrinking IT from 12 to 8 would
// slide the block onto channels 8..11 — which are holding parked bytes.
test "shrinking the IT side never moves a SID voice (parked bytes survive)" {
    var r = Rig.init();
    try r.setItChannels(12);
    try r.setModel(0, .mos8580);
    const before = r.chips[0].chans;

    try r.setItChannels(8); // park IT columns 8..11
    try t.expectEqualSlices(u8, &before, &r.chips[0].chans);
    try t.expectEqual(@as(u64, 0b111) << 52, r.sdMask());

    try r.setItChannels(12); // ... and unpark them again
    try t.expectEqualSlices(u8, &before, &r.chips[0].chans);
    // round trip is exact: same columns, same order, same channels
    var buf: [MAX_CHANNELS]u8 = undefined;
    try t.expectEqualSlices(
        u8,
        &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 52, 53, 54 },
        r.columns(&buf),
    );
}

test "the 52 cap is real, refuses in both directions, and lifts with no chips" {
    var r = Rig.init();
    try r.setItChannels(60); // fine — no chip to protect
    try t.expectError(Error.ItChannelsOverCap, r.setModel(0, .mos8580));
    try t.expectEqual(@as(usize, 0), r.activeCount()); // refusal left no trace

    try r.setItChannels(52);
    try r.setModel(0, .mos8580);
    try t.expectError(Error.ItChannelsOverCap, r.setItChannels(53));
    try t.expectEqual(@as(u8, 52), r.it_channels);
    try t.expectError(Error.ItChannelsZero, r.setItChannels(0));

    // parking the chip hands the whole 64 back
    try r.setModel(0, null);
    try r.setItChannels(64);
}

test "labels: PCM by channel number, SID by chip:voice" {
    var r = Rig.init();
    try r.setModel(0, .mos8580);
    try r.setModel(3, .mos6581);
    var b: [4]u8 = undefined;
    try t.expectEqualStrings("CH01", r.label(0, &b));
    try t.expectEqualStrings("CH52", r.label(51, &b));
    try t.expectEqualStrings("1:1", r.label(52, &b));
    try t.expectEqualStrings("1:3", r.label(54, &b));
    try t.expectEqualStrings("4:1", r.label(61, &b));
    try t.expectEqualStrings("4:3", r.label(63, &b));
}

test "free-form rigs (--sid-channels 4,5,6) still bind, and still collide" {
    var r = Rig.init();
    try r.setItChannels(3); // channels 0..2 are PCM
    try r.setChans(0, .{ 3, 4, 5 });
    try r.setModel(0, .mos8580);

    var buf: [MAX_CHANNELS]u8 = undefined;
    try t.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4, 5 }, r.columns(&buf));
    var b: [4]u8 = undefined;
    try t.expectEqualStrings("1:1", r.label(3, &b)); // still a chip, still 1:1

    // growing the IT side over a live voice refuses instead of silently
    // reinterpreting a SID column as a PCM one
    try t.expectError(Error.ItChannelsOverCap, r.setItChannels(60));
    try t.expectError(Error.ChannelCollision, r.setItChannels(4));
    try t.expectEqual(@as(u8, 3), r.it_channels);
    // and two chips may not share a voice
    try r.setChans(1, .{ 5, 6, 7 });
    try t.expectError(Error.ChannelCollision, r.setModel(1, .mos6581));
}

// `--sid-channels 4,5` binds two of chip 0's three voices. The third is
// UNBOUND, and it has to be invisible in every direction at once: no
// column, no mask bit, no collision — otherwise the free-form M7 rigs
// that predate the cockpit start drawing a phantom column at 255.
test "an unbound voice takes no column, no mask bit and no offence" {
    var r = Rig.init();
    try r.setItChannels(3);
    try r.setChans(0, .{ 3, 4, UNBOUND });
    try r.setModel(0, .mos8580);

    try t.expectEqual(@as(usize, 2), r.sdChanCount());
    try t.expectEqual(@as(usize, 5), r.colCount());
    var buf: [MAX_CHANNELS]u8 = undefined;
    try t.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4 }, r.columns(&buf));
    try t.expectEqual(@as(u64, 0b11000), r.sdMask());
    try t.expectEqual(@as(?usize, null), r.colOf(UNBOUND));

    // and a second chip with its own unbound voice still packs adjacent
    try r.setChans(1, .{ 5, UNBOUND, 6 });
    try r.setModel(1, .mos6581);
    try t.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4, 5, 6 }, r.columns(&buf));
    try t.expectEqual(@as(?usize, 6), r.colOf(6));
}

test "colChan and colOf round-trip over every drawn column" {
    var r = Rig.init();
    try r.setItChannels(8);
    for (0..MAX_SIDS) |c| try r.setModel(c, .mos8580);
    try t.expectEqual(@as(usize, 8 + 12), r.colCount());
    for (0..r.colCount()) |col| {
        const ch = r.colChan(col).?;
        try t.expectEqual(@as(?usize, col), r.colOf(ch));
    }
    try t.expectEqual(@as(?u8, null), r.colChan(r.colCount()));
}

test "model names round-trip the .zon spelling" {
    try t.expectEqualStrings("6581", Model.mos6581.name());
    try t.expectEqualStrings("8580", Model.mos8580.name());
    try t.expectEqual(@as(?Model, .mos6581), Model.parse("6581"));
    try t.expectEqual(@as(?Model, .mos8580), Model.parse("8580"));
    try t.expectEqual(@as(?Model, null), Model.parse("6582"));
}
