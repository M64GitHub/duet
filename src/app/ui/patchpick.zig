//! THE PICKED PATCH (XXXV.3): what a typed note in a DUST or DUSK column says.
//!
//! Picking is the cursor MOVING inside the D## or K## list, for the slot on
//! the strip. Coming into the list, or turning the strip to another slot, picks
//! nothing: a look is no choice. A patch that has just landed (an import, a
//! paste, a duplicate) is picked too. Without a pick a column writes its slot's
//! own patch, `rig.dust[slot].patch`, which nothing here ever touches: the pick
//! is the hand's, it is in no file and is no unsaved work.

const std = @import("std");
const sidrig = @import("duet").sid.rig;

pub const Bank = enum { dust, dusk };

/// Where the rack's cursor stands: the list, the slot on its strip, the patch
/// (1-based, as a cell says it).
pub const Here = struct { bank: Bank, slot: u8, patch: u8 };

pub const Picks = struct {
    dust: [sidrig.MAX_DUST]u8 = @splat(0), // 0 = none
    dusk: [sidrig.MAX_DUSK]u8 = @splat(0),
    /// Where the cursor stood at the last look; null = in neither list.
    seen: ?Here = null,

    pub fn bankOf(self: *Picks, bank: Bank) []u8 {
        return switch (bank) {
            .dust => &self.dust,
            .dusk => &self.dusk,
        };
    }

    /// The slot's pick, null = none.
    pub fn of(self: *const Picks, bank: Bank, slot: usize) ?u8 {
        const all: []const u8 = switch (bank) {
            .dust => &self.dust,
            .dusk => &self.dusk,
        };
        return if (slot < all.len and all[slot] != 0) all[slot] else null;
    }

    /// Asked before every key and once a frame: has it moved in its list?
    pub fn look(self: *Picks, here: ?Here) void {
        const was = self.seen orelse {
            self.seen = here;
            return;
        };
        self.seen = here;
        const h = here orelse return;
        if (h.bank == was.bank and h.slot == was.slot and h.patch != was.patch) self.take(h);
    }

    /// Picked outright: it has just landed there.
    pub fn take(self: *Picks, h: Here) void {
        self.seen = h;
        const all = self.bankOf(h.bank);
        if (h.slot < all.len) all[h.slot] = h.patch;
    }

    /// MOVE TO: two patches have changed places, and a pick goes with its own.
    pub fn swap(self: *Picks, bank: Bank, a: u8, b: u8) void {
        for (self.bankOf(bank)) |*p| {
            if (p.* == a) p.* = b else if (p.* == b) p.* = a;
        }
    }

    /// The patch has gone (CLEAR, or an undo of what brought it).
    pub fn drop(self: *Picks, bank: Bank, patch: u8) void {
        for (self.bankOf(bank)) |*p| {
            if (p.* == patch) p.* = 0;
        }
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

fn at(bank: Bank, slot: u8, patch: u8) Here {
    return .{ .bank = bank, .slot = slot, .patch = patch };
}

test "a pick is the cursor moving in the list, not coming in and not the strip" {
    var p = Picks{};
    p.look(null); // the pattern page
    p.look(at(.dust, 0, 3)); // in: the cursor stands where it was left
    p.look(at(.dust, 0, 3));
    try t.expectEqual(null, p.of(.dust, 0));
    p.look(at(.dust, 0, 4)); // DOWN
    try t.expectEqual(4, p.of(.dust, 0));
    p.look(at(.dust, 1, 1)); // the strip on DUST2, whose patch is D01
    try t.expectEqual(null, p.of(.dust, 1));
    p.look(at(.dust, 1, 2));
    try t.expectEqual(2, p.of(.dust, 1));
    try t.expectEqual(4, p.of(.dust, 0)); // each slot its own
    p.look(at(.dusk, 0, 7)); // F4 to the other list
    p.look(null); // and out
    try t.expectEqual(null, p.of(.dusk, 0));
    p.look(at(.dust, 1, 5)); // back, on another patch (ENTER on a number)
    try t.expectEqual(2, p.of(.dust, 1));
}

test "a landed patch is picked where the cursor already stood" {
    var p = Picks{};
    p.look(at(.dusk, 7, 2));
    p.take(at(.dusk, 7, 2));
    try t.expectEqual(2, p.of(.dusk, 7));
    p.look(at(.dusk, 7, 2));
    try t.expectEqual(2, p.of(.dusk, 7));
}

test "MOVE TO takes a pick along in every slot, CLEAR leaves none behind" {
    var p = Picks{};
    p.take(at(.dust, 0, 3));
    p.take(at(.dust, 1, 5));
    p.take(at(.dust, 2, 9));
    p.take(at(.dusk, 0, 3)); // the other bank's D03 is a K03
    p.swap(.dust, 3, 5);
    try t.expectEqualSlices(u8, &.{ 5, 3, 9, 0 }, &p.dust);
    try t.expectEqual(3, p.of(.dusk, 0));
    p.drop(.dust, 3);
    try t.expectEqualSlices(u8, &.{ 5, 0, 9, 0 }, &p.dust);
    try t.expectEqual(null, p.of(.dust, 1));
}
