//! THE SD COLUMN'S DIALECT — the bytes an IT cell stores when a channel
//! wears the SID-Wizard face, and the ONE decoder every reader shares.
//!
//! Moved down from ui/patedit.zig in XXI.c (THE MODULE BOUNDARY): the
//! grid WRITES these bytes, but the player (`sdRowIn`) and the SWM
//! export READ them — a dialect is an engine fact, not an editor's, and
//! the library may not import the app. patedit re-exports the three
//! names so the editor still spells `patedit.decodeSdFx`.
//!
//!   fx+param  SW big-FX $01-$1F + value VERBATIM — the IT format's
//!             fx & 0x1f window fits the big-FX space exactly.
//!   fx=$17    THE SMALL-FX ESCAPE: carries an fx-column small-FX byte
//!             ($20-$FF) in fxparam. $17-$1B are dead aliases of $1C in
//!             the real SW player, so real vocabulary is never shadowed;
//!             display and playback decode through decodeSdFx — the
//!             escape is invisible everywhere but the stored bytes.
//!   $18-$1B   M33: DUET's own four sends ride the same dead aliases.
//!             Not a SW byte: nothing about it reaches the chip, so the
//!             decoder is where it forks off (fx.zig § the grid's sends).

const std = @import("std");
const itf = @import("../it/format.zig");
const fxm = @import("../audio/fx.zig");

/// fx=$17 carries an fx-column small-FX byte in fxparam (see header).
pub const SMALL_FX_ESCAPE: u8 = 0x17;

pub const SdFx = union(enum) {
    none,
    big: struct { fx: u8, val: u8 }, // $01-$1F + parameter
    small: u8, // $20-$FF
    /// M33: one of DUET's own four sends ($18-$1B here — the SW
    /// player's dead aliases). It is NOT a SW byte: nothing about it
    /// reaches the chip, so the decoder is where it forks off.
    duet: struct { unit: fxm.Unit, val: u8 },
};

pub fn decodeSdFx(cell: itf.Cell) SdFx {
    if (cell.fx == 0) return .none;
    if (fxm.sendUnitOf(.sd, cell.fx, cell.fxparam)) |u|
        return .{ .duet = .{ .unit = u, .val = fxm.sendAmount(cell.fxparam) } };
    if (cell.fx == SMALL_FX_ESCAPE and cell.fxparam >= 0x20)
        return .{ .small = cell.fxparam };
    return .{ .big = .{ .fx = cell.fx, .val = cell.fxparam } };
}

test "decodeSdFx: none, big verbatim, small through the $17 escape, a send forks off" {
    const t = std.testing;
    try t.expectEqual(SdFx.none, decodeSdFx(.{}));
    try t.expectEqual(SdFx{ .big = .{ .fx = 3, .val = 0x48 } }, decodeSdFx(.{ .fx = 3, .fxparam = 0x48 }));
    try t.expectEqual(SdFx{ .small = 0x9F }, decodeSdFx(.{ .fx = SMALL_FX_ESCAPE, .fxparam = 0x9F }));
    // $17 with a parameter under $20 is not an escape: big-FX $17,
    // verbatim (a dead alias the real player no-ops — the bytes are
    // the user's, the decoder never invents a small-FX out of them)
    try t.expectEqual(SdFx{ .big = .{ .fx = SMALL_FX_ESCAPE, .val = 0x10 } }, decodeSdFx(.{ .fx = SMALL_FX_ESCAPE, .fxparam = 0x10 }));
    // $18-$1B: DUET's sends — the unit by the byte, the amount by the parameter
    for (fxm.SD_SEND_FX, 0..) |b, i| {
        const d = decodeSdFx(.{ .fx = b, .fxparam = 0x40 });
        try t.expectEqual(@as(fxm.Unit, @enumFromInt(i)), d.duet.unit);
        try t.expectEqual(fxm.sendAmount(0x40), d.duet.val);
    }
}
