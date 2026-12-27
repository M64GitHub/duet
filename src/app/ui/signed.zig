//! A NUMBER WITH A SIGN, a key at a time (XXXV.3): the synth faces' and the
//! I## editor's signed fields. `-12` is typed as it is printed, the minus
//! first; behind the digits the minus turns the sign, as it always has.

const std = @import("std");

/// The typing session's part in it, beside an editor's `typing` and `digits`:
/// a minus that stands where no number shows it, on a 0. It means something
/// while `typing` is on and nothing else.
pub const Sign = struct { minus: bool = false };

/// `ch` typed into a signed number that shows `now`: what it shows then, null =
/// not a key of it. `ed` is any editor with `typing`, `digits` and `sign`: the
/// first digit replaces, the rest shift in. The caller has the rails.
pub fn key(ed: anytype, ch: u8, now: i32, base: u8) ?i32 {
    if (ch == '-') {
        // before the first digit it waits for it; a second one takes it back
        ed.sign.minus = !(ed.typing and ed.sign.minus);
        if (!ed.typing) ed.digits = 0;
        ed.typing = true;
        return -now;
    }
    const d: i32 = std.fmt.charToDigit(ch, base) catch return null;
    const fresh = !ed.typing or ed.digits == 0;
    ed.sign.minus = ed.typing and if (fresh or now == 0) ed.sign.minus else now < 0;
    ed.digits = if (fresh) 1 else ed.digits +| 1;
    ed.typing = true;
    const old: i32 = if (fresh) 0 else @intCast(@abs(now));
    const mag = old *| base +| d;
    return if (ed.sign.minus) -mag else mag;
}

// ------------------------------------------------------------------ tests

const t = std.testing;
const Ed = struct { typing: bool = false, digits: u8 = 0, sign: Sign = .{} };

fn typed(ed: *Ed, from: i32, keys: []const u8) i32 {
    var v = from;
    for (keys) |ch| v = key(ed, ch, v, 10) orelse v;
    return v;
}

test "-12 as it is printed, on a 0 and on a number that stands" {
    for ([_]i32{ 0, 5, -5, 100 }) |from| {
        var ed = Ed{};
        try t.expectEqual(-12, typed(&ed, from, "-12"));
        ed = .{};
        try t.expectEqual(12, typed(&ed, from, "12"));
        ed = .{};
        try t.expectEqual(-12, typed(&ed, from, "12-")); // behind it
        ed = .{};
        try t.expectEqual(12, typed(&ed, from, "-12-"));
        ed = .{};
        try t.expectEqual(-125, typed(&ed, from, "12-5"));
        ed = .{};
        try t.expectEqual(12, typed(&ed, from, "--12"));
        ed = .{};
        try t.expectEqual(-5, typed(&ed, from, "-05"));
        ed = .{};
        try t.expectEqual(-from, typed(&ed, from, "-")); // alone it turns the sign
    }
}

test "a minus that waited is forgotten with the field it was typed in" {
    var ed = Ed{};
    _ = typed(&ed, 0, "-");
    ed.typing = false; // the cursor moved
    ed.digits = 0;
    try t.expectEqual(7, typed(&ed, 0, "7"));
    // ... and an editor that calls a cleared number `typing, no digit yet`
    // clears the minus itself (`insedit`, `envedit`)
    ed = .{ .typing = true };
    try t.expectEqual(7, typed(&ed, 0, "7"));
}

test "hex shifts in the same way, and other keys are not taken" {
    var ed = Ed{};
    var v: i32 = 0;
    for ("-1F") |ch| v = key(&ed, ch, v, 16).?;
    try t.expectEqual(-0x1F, v);
    try t.expectEqual(null, key(&ed, 'x', v, 16));
    try t.expectEqual(null, key(&ed, 'a', v, 10));
}
