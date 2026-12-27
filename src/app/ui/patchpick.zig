//! THE PATCH IN HAND (XXXV.3): what a typed note in a DUST or DUSK column says.
//!
//! It is the D## or K## the rack's cursor stood on last, in EVERY column of its
//! synth, as an S## is for every SID column (m64: *"when i am on an instrument
//! in DUST and go F2, enter notes"*, that is the one he expects). Until its list
//! was up a column writes its slot's own patch, `rig.dust[slot].patch`, which
//! nothing here ever touches: this is the hand's, it is in no file and is no
//! unsaved work.

const std = @import("std");

pub const Bank = enum { dust, dusk };

/// Where the rack's cursor stands: the list and the patch (1-based, as a cell
/// says it).
pub const Here = struct { bank: Bank, patch: u8 };

pub const Picks = struct {
    dust: u8 = 0, // 0 = none
    dusk: u8 = 0,

    fn at(self: *Picks, bank: Bank) *u8 {
        return switch (bank) {
            .dust => &self.dust,
            .dusk => &self.dusk,
        };
    }

    /// The one in hand, null = none.
    pub fn of(self: *const Picks, bank: Bank) ?u8 {
        const p = switch (bank) {
            .dust => self.dust,
            .dusk => self.dusk,
        };
        return if (p == 0) null else p;
    }

    /// Asked before every key and once a frame, null = neither list is up.
    pub fn look(self: *Picks, here: ?Here) void {
        if (here) |h| self.at(h.bank).* = h.patch;
    }

    /// MOVE TO: two patches have changed places, and the hand goes with its own.
    pub fn swap(self: *Picks, bank: Bank, a: u8, b: u8) void {
        const p = self.at(bank);
        if (p.* == a) p.* = b else if (p.* == b) p.* = a;
    }

    /// The patch has gone (CLEAR, or an undo of what brought it).
    pub fn drop(self: *Picks, bank: Bank, patch: u8) void {
        const p = self.at(bank);
        if (p.* == patch) p.* = 0;
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

test "the patch in hand is the one the cursor stood on, moved to or not" {
    var p = Picks{};
    p.look(null); // the pattern page
    try t.expectEqual(null, p.of(.dust));
    p.look(.{ .bank = .dust, .patch = 3 }); // into the list
    try t.expectEqual(3, p.of(.dust));
    p.look(.{ .bank = .dust, .patch = 4 }); // DOWN
    p.look(.{ .bank = .dusk, .patch = 7 }); // F4 to the other list
    p.look(null); // and out
    try t.expectEqual(4, p.of(.dust));
    try t.expectEqual(7, p.of(.dusk));
}

test "MOVE TO takes the hand along, CLEAR leaves it empty" {
    var p = Picks{ .dust = 3, .dusk = 3 };
    p.swap(.dust, 3, 5);
    try t.expectEqual(5, p.of(.dust));
    try t.expectEqual(3, p.of(.dusk)); // the other bank's
    p.swap(.dust, 3, 5);
    try t.expectEqual(3, p.of(.dust));
    p.drop(.dust, 4);
    try t.expectEqual(3, p.of(.dust));
    p.drop(.dust, 3);
    try t.expectEqual(null, p.of(.dust));
}
