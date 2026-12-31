//! A KEY IS A CHARACTER AND A PLACE. DUET's keys are a US keyboard's: the piano is
//! two rows of keys, and `[ ] ; '` are commands. A German keyboard has its Y where the
//! piano's lowest C belongs, a French one its A where Q is, and neither has a `[` one can
//! press. The window is told both, the character and the place, and this file says which
//! one counts:
//!
//!   where the piano is meant    the place, for the two letter rows and the digits
//!   where a text is typed       the character, always
//!   anywhere else               the character, and the place for a key whose character
//!                               means nothing to DUET: German ü is `[`, ö is `;`, ä is `'`
//!
//! On a US keyboard the two are the same, and nothing here changes a key. A terminal tells
//! no place (`At{}`), and nothing changes there either.
//!
//! A place is written as the character a US keyboard has there. The numbers are those of
//! USB's keyboard page, which SDL's scancodes are.

const std = @import("std");
const kb = @import("keymap.zig");

/// What the window knows about a key beside its character.
pub const At = struct {
    /// the US character of its place, one of the two below, or 0 = not told
    place: u8 = 0,
    /// what SHIFT and this key write on this keyboard, where it is one ASCII sign; 0 = not told
    typed: u8 = 0,
};

/// The numeric keypad's two keys that change the octave in Impulse Tracker.
pub const KEYPAD_DIVIDE = 1;
pub const KEYPAD_MULTIPLY = 2;

/// What a character means where the key goes.
pub const Where = enum { piano, keys, text };

/// The keys of a US keyboard from 4, the A.
const US = "abcdefghijklmnopqrstuvwxyz1234567890" ++ [_]u8{0} ** 4 ++ " -=[]\\\\;'`,./";

pub fn usAt(scancode: u32) u8 {
    return switch (scancode) {
        4...3 + US.len => US[scancode - 4],
        84 => KEYPAD_DIVIDE,
        85 => KEYPAD_MULTIPLY,
        else => 0, // 100 is the key a US keyboard does not have, beside the left SHIFT
    };
}

/// ... and the other way round, for a script that presses a key by its place.
pub fn scancodeOf(us: u8) ?u32 {
    const i = std.mem.indexOfScalar(u8, US, us) orelse return null;
    return @intCast(i + 4);
}

const PLAIN = "`1234567890-=[]\\;',./";
const SHIFTED = "~!@#$%^&*()_+{}|:\"<>?";
comptime {
    std.debug.assert(PLAIN.len == SHIFTED.len);
}

/// What SHIFT makes of a sign or a digit on a US keyboard.
pub fn shifted(ch: u8) ?u8 {
    return SHIFTED[std.mem.indexOfScalar(u8, PLAIN, ch) orelse return null];
}

/// Does this character do anything in DUET? The letters and digits do on every page, these signs
/// on some, and the rest is the key layout's.
fn used(ch: u8, km: *const kb.Keymap) bool {
    return std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, " +-=_`~.", ch) != null or
        (ch < 128 and km.action(.{ .char = ch }) != null);
}

pub const Read = struct { ch: u8, shift: bool };

/// The character the key counts as. Null = the one it has.
pub fn read(own: []const u8, shift: bool, at: At, where: Where, km: *const kb.Keymap) ?Read {
    if (at.place < ' ' or where == .text) return null;
    const ascii: ?u8 = if (own.len == 1 and own[0] >= ' ' and own[0] < 0x7f) own[0] else null;
    const here = Read{ .ch = at.place, .shift = shift };
    if (ascii == at.place) return null;
    if (where == .piano) {
        if (std.ascii.isAlphanumeric(at.place)) return here;
        // a letter in a place that is no piano key: the French M beside the L
        if (ascii) |ch| if (std.ascii.isAlphanumeric(ch)) return here;
    }
    // what SHIFT writes on this key, and not on a US one: German `?` is on the ß
    if (shift and at.typed != 0) if (ascii == null or !std.ascii.isAlphanumeric(ascii.?)) {
        const as_us = if (ascii) |ch| shifted(ch) == at.typed else false;
        if (!as_us and km.action(.{ .char = at.typed }) != null) return .{ .ch = at.typed, .shift = false };
    };
    if (ascii) |ch| if (used(ch, km)) return null;
    return here;
}

/// One character as a text that stays.
pub fn text(ch: u8) []const u8 {
    const all = comptime blk: {
        var out: [128]u8 = undefined;
        for (&out, 0..) |*b, i| b.* = i;
        break :blk out;
    };
    return (&struct {
        const bytes = all;
    }.bytes)[ch..][0..1];
}

// ---------------------------------------------------------------- tests

const t = std.testing;

/// The signs a keyboard has in the places of ` - = [ ] \ ; ' / of a US one, bare and with SHIFT;
/// "" = no single ASCII sign (a dead key gives its accent).
const Board = struct {
    name: []const u8,
    bare: [9][]const u8,
    shift: [9][]const u8,
};
const PLACES = "`-=[]\\;'/";
const BOARDS = [_]Board{
    .{ .name = "German", .bare = .{ "^", "ß", "´", "ü", "+", "#", "ö", "ä", "-" }, .shift = .{ "°", "?", "`", "Ü", "*", "'", "Ö", "Ä", "_" } },
    .{ .name = "French", .bare = .{ "²", ")", "=", "^", "$", "*", "m", "ù", "!" }, .shift = .{ "", "°", "+", "¨", "£", "µ", "M", "%", "§" } },
    .{ .name = "Italian", .bare = .{ "\\", "'", "ì", "è", "+", "ù", "ò", "à", "-" }, .shift = .{ "|", "?", "^", "é", "*", "§", "ç", "°", "_" } },
    .{ .name = "Spanish", .bare = .{ "º", "'", "¡", "`", "+", "ç", "ñ", "´", "-" }, .shift = .{ "ª", "?", "¿", "^", "*", "Ç", "Ñ", "¨", "_" } },
    .{ .name = "Swedish", .bare = .{ "§", "+", "´", "å", "¨", "'", "ö", "ä", "-" }, .shift = .{ "½", "?", "`", "Å", "^", "*", "Ö", "Ä", "_" } },
    .{ .name = "British", .bare = .{ "`", "-", "=", "[", "]", "#", ";", "'", "/" }, .shift = .{ "¬", "_", "+", "{", "}", "~", ":", "@", "?" } },
};

/// A made-up event of the window: the key at `us`, which writes `own`.
fn press(own: []const u8, us: u8, typed: []const u8, shift: bool, where: Where, km: *const kb.Keymap) Read {
    const at = At{ .place = usAt(scancodeOf(us).?), .typed = if (shift and typed.len == 1) typed[0] else 0 };
    return read(own, shift, at, where, km) orelse .{ .ch = if (own.len == 1) own[0] else 0, .shift = shift };
}

fn act(r: Read, km: *const kb.Keymap) ?kb.Action {
    return km.action(.{ .char = r.ch });
}

test "a US keyboard: every key is what it is, everywhere, with SHIFT and without" {
    const km = kb.default();
    for (US) |us| {
        if (us == 0) continue;
        for (std.enums.values(Where)) |where| for ([_]bool{ false, true }) |shift| {
            const typed = shifted(us) orelse std.ascii.toUpper(us);
            try t.expectEqual(@as(?Read, null), read(&.{us}, shift, .{ .place = us, .typed = if (shift) typed else 0 }, where, &km));
        };
    }
    // a terminal tells no place: nothing changes, whatever the character is
    for ([_][]const u8{ "z", "y", "ü", "[", "#" }) |own| for (std.enums.values(Where)) |where|
        try t.expectEqual(@as(?Read, null), read(own, false, .{}, where, &km));
    try t.expectEqual(@as(u8, 'z'), usAt(29));
    try t.expectEqual(@as(u8, '1'), usAt(30));
    try t.expectEqual(@as(u8, '0'), usAt(39));
    try t.expectEqual(@as(u8, '-'), usAt(45));
    try t.expectEqual(@as(u8, ';'), usAt(51));
    try t.expectEqual(@as(u8, '/'), usAt(56));
    for ([_]u32{ 0, 3, 40, 41, 42, 43, 57, 100, 200, 0x40000000 }) |none| try t.expectEqual(@as(u8, 0), usAt(none));
}

test "the piano goes by the place: German, French and Dvorak hands play the same notes" {
    const km = kb.default();
    // what is written on the keys of a US piano, from the lowest note up
    const us = "zsxdcvgbhnjmq2w3er5t6y7ui9o0p";
    const boards = [_][]const u8{
        "ysxdcvgbhnjmq2w3er5t6z7ui9o0p", // German: Y and Z
        "wsxdcvgbhnj,a2z3er5t6y7ui9o0p", // French: A Q Z W, and M is beside the L
        ";oqejkixdbhm'2,3.p5y6f7gc9r0l", // Dvorak
    };
    for (boards) |b| for (us, b) |place, own|
        try t.expectEqual(place, press(&.{own}, place, "", false, .piano, &km).ch);
    // a letter outside the rows is no note: the French M is the key beside the L, and so is its Q the A
    try t.expectEqual(kb.Action.ins_prev, act(press("m", ';', "", false, .piano, &km), &km).?);
    try t.expectEqual(@as(u8, 'a'), press("q", 'a', "", false, .piano, &km).ch);
    // everywhere else the letter counts, and in a text every character
    for ("yzaqwm", "zyqazw") |own, place| for ([_]Where{ .keys, .text }) |where|
        try t.expectEqual(own, press(&.{own}, place, "", false, where, &km).ch);
    for ([_][]const u8{ "ü", "ß", "#" }) |own| try t.expectEqual(@as(?Read, null), read(own, false, .{ .place = '[' }, .text, &km));
}

test "a key whose character means nothing is the US key of its place, on six keyboards" {
    const km = kb.default();
    const want = [_][9]u8{
        // `    -    =    [    ]    \    ;    '    /
        .{ '`', '-', '=', '[', '+', '\\', ';', '\'', '-' }, // German
        .{ '`', '-', '=', '[', ']', '\\', 'm', '\'', '/' }, // French
        .{ '`', '\'', '=', '[', '+', '\\', ';', '\'', '-' }, // Italian
        .{ '`', '\'', '=', '`', '+', '\\', ';', '\'', '-' }, // Spanish
        .{ '`', '+', '=', '[', ']', '\'', ';', '\'', '-' }, // Swedish
        .{ '`', '-', '=', '[', ']', '\\', ';', '\'', '/' }, // British
    };
    for (BOARDS, want) |b, row| for (PLACES, b.bare, row) |place, own, ch| {
        errdefer std.debug.print("{s}: {s} in the place of {c}\n", .{ b.name, own, place });
        try t.expectEqual(ch, press(own, place, "", false, .keys, &km).ch);
    };
    // `?` is help on each of them, wherever it is
    for (BOARDS) |b| for (PLACES, b.bare, b.shift) |place, own, typed| {
        if (!std.mem.eql(u8, typed, "?")) continue;
        errdefer std.debug.print("{s}: SHIFT+{s}\n", .{ b.name, own });
        try t.expectEqual(kb.Action.help, act(press(own, place, typed, true, .keys, &km), &km).?);
    };
    try t.expectEqual(kb.Action.help, act(press(",", 'm', "?", true, .keys, &km), &km).?); // French
    // SHIFT and a digit stay the digit: the dialogs' favourites, whatever is printed above it
    try t.expectEqual(@as(u8, '7'), press("7", '7', "/", true, .keys, &km).ch);
    // a dead key that comes without any character has its place
    try t.expectEqual(@as(u8, '`'), press("", '`', "", false, .keys, &km).ch);
    // a layout of one's own that has `#` keeps it
    const own = try kb.loadSlice(t.allocator, ".{ .rewind = \"#\" }");
    try t.expectEqual(kb.Action.rewind, act(press("#", '\\', "", false, .keys, &own), &own).?);
}

test "the octave has a second pair of keys that every keyboard has, in both layouts" {
    for ([_]kb.Layout{ .impulse, .sidwizard }) |l| {
        const km = try kb.builtin(t.allocator, l);
        try t.expectEqual(kb.Action.octave_up, km.action(.{ .special = .alt_pgup }).?);
        try t.expectEqual(kb.Action.octave_down, km.action(.{ .special = .alt_pgdn }).?);
        try t.expectEqualStrings("[ { ALT+PGDN", km.labelAll(.octave_down));
        try t.expectEqualStrings("] } ALT+PGUP", km.labelAll(.octave_up));
    }
}
