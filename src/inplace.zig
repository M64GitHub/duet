//! BIG STRUCTS BUILT IN PLACE (XXIX.B2; the finding is
//! `../duet-pocket/docs/engine.md` § 9). Zig compiles an assignment from
//! a default-value literal — `rack.* = .{}`, a reset doing `self.* =
//! .{}`, an `init` that RETURNS the struct — as a `memcpy` from a
//! CONSTANT IMAGE of the whole struct, and builds a struct returned by
//! value in a STACK TEMPORARY of its size. On the desktop neither shows.
//! On DUET POCKET's Teensy the images are `.rodata`, which PJRC's linker
//! script copies into DTCM (512 KB shared with code and the stack: the
//! FX rack's image alone was 1.2 MB), and the temporaries are stack
//! frames — at `6da4d9d`, `render` → `Player.restart` → `Player.init`
//! reserved 267,792 bytes INSIDE THE AUDIO INTERRUPT (ReleaseFast),
//! against a stack of at most 275,680.
//!
//! The road: every big struct is built THROUGH A POINTER, here. `init(p,
//! args)` writes each field of `p.*` in place — the ones `args` names
//! from `args`, every other one from ITS OWN DECLARED DEFAULT, read off
//! the type at compile time. Nobody restates a default, so a field added
//! later with a non-zero default is built right without anyone
//! remembering it (an opt-in list rots: `Player.restart`'s keep-list,
//! GOTCHAS § Our own architecture, is the standing example — and a
//! hand-written "memset, then the non-zero fields" init is the same list
//! upside down).
//!
//! How a default is written (`set`, recursively):
//! * a field declared `= undefined` — nothing is written (a scratch
//!   buffer is scratch), wherever the walk reaches it as a field of its
//!   own; inside a small aggregate assigned whole it is whatever the
//!   constant holds, which is undefined either way;
//! * a scalar (an int, a float, a bool, an enum, a pointer) — one store;
//! * an aggregate SMALLER THAN `BIG` — a `@memset` when its default is all
//!   zero bytes, else one assignment from a constant of its own size;
//! * an aggregate of `BIG` or more — NEVER from a constant of its size:
//!   a struct field by field (recursing), an array whose default is all
//!   zero bytes by one `@memset`, an array whose default is a splat of
//!   one element ELEMENT BY ELEMENT (recursing into the element). Any
//!   other big default — a union, a packed struct, an array of distinct
//!   values (a real table belongs in a `const`, not a field default) — is
//!   a COMPILE ERROR naming the field, never a silent image.
//!
//! THE THRESHOLD, `BIG` = 4 KB, is the line under which a constant may
//! stand for a value: at most 4 KB of DTCM per distinct (type, value)
//! and never a stack temporary — the aim block XXIX set (no image of
//! 4 KB or more but real tables). Above it the bulk of every struct in
//! the engine is one value repeated (zeroes, or a splat of a default
//! element), so the loop costs a few instructions where the image cost
//! its whole size. Below it a field-by-field store sequence would be
//! code of about the size of the constant it replaces, for nothing:
//! the biggest constants left under the line are about 2 KB — DUSK's
//! strip EQs (2,048 bytes), a DUST patch (1,964) and the room (1,940) —
//! measured on POCKET's ReleaseFast object.
//!
//! How `undefined` and a splat are told apart at compile time: by the
//! IDENTITY of the interned value. Zig interns every comptime value, an
//! `undefined` of a type is one value, and an aggregate whose elements
//! are all equal is stored as one repeated element — so `&v ==
//! &@as(T, undefined)` and `&v == &@as(T, @splat(v[0]))` are exact and
//! O(1) (a 192,000-element delay line is one comparison). Comparing an
//! undefined value any other way is a compile error, so if a future Zig
//! stops interning this way the failure is LOUD (the tests below pin
//! both identities).
//!
//! A struct's own in-place `init(self: *T, …)` is `init(self, .{ …the
//! fields it computes… })`, then whatever it derives. `args` behaves like
//! a struct literal: a field without a default must be named (a compile
//! error otherwise), a name that is not a field is a compile error, and
//! `undefined` as a value means "I build this field myself, next line"
//! (`.sid = undefined`, then `self.sid.init(rate)`). A big field may not
//! be passed BY VALUE — that is the stack temporary this file exists to
//! remove. And `args` IS a temporary itself, of every field it carries
//! by value: `check` bounds its whole size under `BIG` too, so ten
//! small fields cannot add up to the thing one big one is refused for.
//! The widest today is `Song.shadow`'s, 472 bytes on the host (the
//! Engine's is 104; every other caller's 32 or less).
//!
//! THE PIN, one per struct with an in-place `init` (beside it; a struct
//! built only as a field is pinned through its parent's): heap-allocate
//! the struct twice, fill both with different garbage, build one with
//! its in-place `init` and the other with its own default literal (on
//! the host, where a temporary is harmless), and `expectSame` — field by
//! field, skipping what was declared `undefined`. A field the in-place
//! road forgot reads as garbage and fails.
const std = @import("std");

/// At or above this size an aggregate default is never written from a
/// constant image of itself (see the file's head for why 4 KB).
pub const BIG: usize = 4096;

/// Build `p.*` (a pointer to a struct) in place: each field `args` names
/// from `args`, every other field from its declared default. See the
/// file's head for the rules `args` follows.
pub fn init(p: anytype, args: anytype) void {
    const T = @typeInfo(@TypeOf(p)).pointer.child;
    const A = @TypeOf(args);
    comptime check(T, A);
    inline for (@typeInfo(T).@"struct".fields) |f| {
        if (f.is_comptime) continue;
        if (@hasField(A, f.name)) {
            if (@FieldType(A, f.name) != @TypeOf(undefined))
                @field(p, f.name) = @field(args, f.name);
        } else {
            put(f.type, &@field(p, f.name), comptime declared(f));
        }
    }
}

/// Write the comptime value `v` into `dst.*` by the rules above — never
/// from a constant of `BIG` bytes or more. For a field that is reset to
/// a default outside of `init` (a bank refilled with its default patch).
pub fn set(dst: anytype, comptime v: @typeInfo(@TypeOf(dst)).pointer.child) void {
    put(@typeInfo(@TypeOf(dst)).pointer.child, dst, v);
}

/// A field's declared default, read through its pointer: an `undefined`
/// default stays the value `isUndef` recognises. `defaultValue()` wraps
/// it in an optional, and for a POINTER field (`ctx: *anyopaque =
/// undefined`) the optional IS the pointer — so an undefined pointer is
/// an undefined optional, and its `.?` is a compile error.
fn declared(comptime f: std.builtin.Type.StructField) f.type {
    return @as(*const f.type, @ptrCast(@alignCast(f.default_value_ptr.?))).*;
}

fn check(comptime T: type, comptime A: type) void {
    if (@typeInfo(T) != .@"struct" or @typeInfo(T).@"struct".layout == .@"packed")
        @compileError("inplace.init: " ++ @typeName(T) ++ " is not a plain struct");
    if (@sizeOf(A) >= BIG)
        @compileError("inplace.init(" ++ @typeName(T) ++ "): the args carry " ++
            std.fmt.comptimePrint("{d}", .{@sizeOf(A)}) ++
            " bytes by value — a stack temporary of that size; pass the biggest as `undefined` and assign them after");
    for (@typeInfo(A).@"struct".fields) |af| {
        if (!@hasField(T, af.name))
            @compileError("inplace.init(" ++ @typeName(T) ++ "): it has no field '" ++ af.name ++ "'");
        const F = @FieldType(T, af.name);
        if (af.type != @TypeOf(undefined) and isAggregate(F) and @sizeOf(F) >= BIG)
            @compileError("inplace.init(" ++ @typeName(T) ++ "): '" ++ af.name ++
                "' is big — a value passed for it is a stack temporary of its size; pass `undefined` and build it in place after");
    }
    for (@typeInfo(T).@"struct".fields) |f| {
        if (f.is_comptime or f.default_value_ptr != null) continue;
        if (!@hasField(A, f.name))
            @compileError("inplace.init(" ++ @typeName(T) ++ "): '" ++ f.name ++
                "' has no default — name it in args (or `undefined`, and build it after)");
    }
}

// NOT `inline`: in Debug an inline call keeps each big `comptime v` as an
// unreferenced constant in the object. Measured on POCKET's `-Dengine`
// Debug object built from this tree with `put` inline: 3,661,496 bytes
// of `.rodata` sections, while the link placed only 161,295 bytes of the
// object's `.rodata` and `.data` in DTCM (its gc drops the rest); with
// `put` a plain fn, 183,438 in the object. A generic fn
// takes `v` at compile time only. The release modes inline it anyway.
fn put(comptime T: type, dst: *T, comptime v: T) void {
    if (comptime isUndef(T, v)) return; // declared `= undefined`: scratch stays scratch
    if (comptime !isAggregate(T)) {
        dst.* = v;
    } else if (comptime @sizeOf(T) < BIG) {
        if (comptime isZero(T, v)) @memset(std.mem.asBytes(dst), 0) else dst.* = v;
    } else switch (@typeInfo(T)) {
        .array => |a| {
            if (comptime isZero(T, v)) {
                @memset(std.mem.asBytes(dst), 0);
            } else if (comptime isSplat(T, v)) {
                for (dst) |*e| put(a.child, e, v[0]);
            } else @compileError("inplace: a big " ++ @typeName(T) ++
                " whose default is neither zero nor one element repeated — a table belongs in a const, or build it by hand");
        },
        .@"struct" => |s| {
            if (s.layout == .@"packed") @compileError("inplace: a big packed " ++ @typeName(T));
            inline for (s.fields) |f| {
                if (f.is_comptime) continue;
                put(f.type, &@field(dst, f.name), @field(v, f.name));
            }
        },
        else => @compileError("inplace: a big " ++ @typeName(T) ++ " cannot be built in place; build it by hand"),
    }
}

fn isAggregate(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .array, .@"struct", .@"union", .vector => true,
        .optional => |o| !isPtrLike(o.child),
        else => false,
    };
}

/// `?P` for a non-slice pointer P is the pointer, null = address 0. The
/// one exception, `?*allowzero T`, carries a separate flag (address 0
/// is a value there), but its all-zero representation still decodes as
/// null — so the `@memset` road is right for it too.
fn isPtrLike(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| p.size != .slice,
        else => false,
    };
}

/// `v` is the one interned `undefined` of its type (see the file's head).
fn isUndef(comptime T: type, comptime v: T) bool {
    return &v == &@as(T, undefined);
}

/// `v` is one element repeated (an array; the interned splat).
fn isSplat(comptime T: type, comptime v: T) bool {
    if (@typeInfo(T).array.len == 0) return true;
    return &v == &@as(T, @splat(v[0]));
}

/// Every byte of `v`'s representation may be zero: a `@memset` writes
/// it. `undefined` parts count (any bytes are a valid undefined).
/// Conservative: a type whose zero representation is not certain
/// (a non-pointer optional, a slice, a union) answers false and is
/// written by value instead.
fn isZero(comptime T: type, comptime v: T) bool {
    @setEvalBranchQuota(100_000);
    if (isUndef(T, v)) return true;
    return switch (@typeInfo(T)) {
        .int => v == 0,
        .float => @as(std.meta.Int(.unsigned, @bitSizeOf(T)), @bitCast(v)) == 0, // -0.0 is not zero
        .bool => !v,
        .@"enum" => @intFromEnum(v) == 0,
        .optional => |o| isPtrLike(o.child) and v == null,
        .void => true,
        .array => |a| blk: {
            if (a.len == 0) break :blk true;
            if (isSplat(T, v)) break :blk isZero(a.child, v[0]);
            if (a.len > 256) break :blk false;
            for (v) |e| if (!isZero(a.child, e)) break :blk false;
            break :blk true;
        },
        .@"struct" => |s| blk: {
            if (s.layout == .@"packed") break :blk @as(s.backing_integer.?, @bitCast(v)) == 0;
            for (s.fields) |f| {
                if (!f.is_comptime and !isZero(f.type, @field(v, f.name))) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

// ------------------------------------------------------------ the pin

/// THE PIN's comparison: `got` and `want` equal field by field, every
/// leaf by its bits (a float by its bit pattern, a slice by pointer and
/// length), SKIPPING what was declared `= undefined` at any depth.
/// Prints the path of the first difference.
pub fn expectSame(comptime T: type, got: *const T, want: *const T) !void {
    try same(T, got, want, false, undefined, @typeName(T), true);
}

/// `has_d`/`d`: the value declared for this place, when there is one (a
/// required field has none) — what tells a declared `undefined` apart.
// The skip rule's one blind corner: a sub-field declared `= undefined`
// that a parent's NON-splat default gives a value is skipped here too.
// `put` cannot get that shape wrong (it copies such a parent whole when
// it is small and refuses it when it is big), so the corner is named,
// not closed.
fn same(
    comptime T: type,
    got: *const T,
    want: *const T,
    comptime has_d: bool,
    comptime d: T,
    comptime path: []const u8,
    loud: bool,
) !void {
    if (has_d and comptime isUndef(T, d)) return;
    switch (@typeInfo(T)) {
        .@"struct" => |s| if (s.layout != .@"packed") {
            inline for (s.fields) |f| {
                if (f.is_comptime) continue;
                const sub_has = has_d or f.default_value_ptr != null;
                const sub: f.type = comptime if (has_d) @field(d, f.name) else if (sub_has) declared(f) else undefined;
                try same(f.type, &@field(got, f.name), &@field(want, f.name), sub_has, sub, path ++ "." ++ f.name, loud);
            }
        } else if (!leafEq(T, got.*, want.*)) return differs(path, loud),
        .array => |a| {
            const sub_has = has_d and a.len > 0 and comptime isSplat(T, d);
            const sub: a.child = comptime if (sub_has) d[0] else undefined;
            for (got, want, 0..) |*g, *w, i| {
                same(a.child, g, w, sub_has, sub, path ++ "[]", loud) catch |err| {
                    if (loud) std.debug.print("inplace:   ... at index {d}\n", .{i});
                    return err;
                };
            }
        },
        .optional => |o| if (comptime isAggregate(T)) {
            if ((got.* == null) != (want.* == null)) return differs(path, loud);
            if (got.*) |*g| try same(o.child, g, &want.*.?, false, undefined, path ++ ".?", loud);
        } else if (!leafEq(T, got.*, want.*)) return differs(path, loud),
        else => if (!leafEq(T, got.*, want.*)) return differs(path, loud),
    }
}

fn differs(comptime path: []const u8, loud: bool) error{TestExpectedEqual} {
    if (loud) std.debug.print("inplace: {s} differs\n", .{path});
    return error.TestExpectedEqual;
}

/// A leaf by its bits: a float by its pattern, a slice by pointer and
/// length, a packed struct by its backing integer.
fn leafEq(comptime T: type, a: T, b: T) bool {
    return switch (@typeInfo(T)) {
        .float => @as(std.meta.Int(.unsigned, @bitSizeOf(T)), @bitCast(a)) ==
            @as(std.meta.Int(.unsigned, @bitSizeOf(T)), @bitCast(b)),
        .pointer => |p| if (p.size == .slice) a.ptr == b.ptr and a.len == b.len else a == b,
        .optional => |o| if (a) |x| (if (b) |y| leafEq(o.child, x, y) else false) else b == null,
        .@"struct" => |s| if (s.backing_integer) |I| @as(I, @bitCast(a)) == @as(I, @bitCast(b)) else std.meta.eql(a, b),
        .@"union", .vector, .error_union => std.meta.eql(a, b),
        .void => true,
        else => a == b,
    };
}

// ----------------------------------------------------------- the tests

const t = std.testing;

const Small = struct { a: u32 = 1, b: [3]f32 = .{ 1, 2, 3 }, scratch: u8 = undefined };
const Inner = struct {
    zeros: [BIG]u8 = @splat(0),
    scratch: [BIG]u32 = undefined,
    gain: f32 = 0.5,
};
const Fixture = struct {
    gpa: *const u8, // no default: args must name it
    rate: u32,
    lines: [2][3000]f32 = @splat(@splat(0)), // big, zero: one @memset
    voices: [400]Small = @splat(.{}), // big, a splat of a non-zero element
    inner: Inner = .{}, // a big struct: field by field
    later: [2000]u32 = @splat(7), // big — built by hand after (args: undefined)
    seen: u32 = std.math.maxInt(u32),
    clock: ?*const u8 = null,
    mode: enum { a, b } = .b,
};

test "inplace: undefined and a splat are told apart by the interned value's identity" {
    // the two identities the whole file stands on — a future Zig that
    // stops interning this way fails HERE, not silently in a struct
    const d: Fixture = .{ .gpa = undefined, .rate = 0 };
    try t.expect(comptime isUndef([BIG]u32, d.inner.scratch));
    try t.expect(comptime isUndef(u8, d.voices[3].scratch));
    try t.expect(comptime isUndef([4]u8, @splat(undefined)));
    try t.expect(!comptime isUndef(u32, d.seen));
    try t.expect(!comptime isUndef([3]f32, d.voices[0].b));
    try t.expect(comptime isSplat([2][3000]f32, d.lines));
    try t.expect(comptime isSplat([400]Small, d.voices));
    try t.expect(comptime isSplat([4]u8, .{ 7, 7, 7, 7 })); // written out, still one element
    try t.expect(!comptime isSplat([3]f32, d.voices[0].b));
    try t.expect(comptime isZero([2][3000]f32, d.lines));
    const ZeroAndScratch = struct { z: [8]u8 = @splat(0), s: u32 = undefined };
    try t.expect(comptime isZero(ZeroAndScratch, .{})); // the undefined part counts as zero
    try t.expect(!comptime isZero(Inner, .{}));
    try t.expect(!comptime isZero(f32, -0.0));
    try t.expect(!comptime isZero(Small, .{}));
}

test "inplace: init writes every default in place and leaves `undefined` alone" {
    const gpa = t.allocator;
    const a = try gpa.create(Fixture);
    defer gpa.destroy(a);
    const b = try gpa.create(Fixture);
    defer gpa.destroy(b);
    @memset(std.mem.asBytes(a), 0x5A);
    @memset(std.mem.asBytes(b), 0xA5);
    const one: u8 = 1;
    init(a, .{ .gpa = &one, .rate = 48000, .later = undefined, .mode = .a });
    for (&a.later, 0..) |*x, i| x.* = @intCast(i);
    b.* = .{ .gpa = &one, .rate = 48000, .mode = .a };
    for (&b.later, 0..) |*x, i| x.* = @intCast(i);
    try expectSame(Fixture, a, b);
    // ... and what was declared undefined was not touched at all
    try t.expectEqual(@as(u32, 0x5A5A5A5A), a.inner.scratch[BIG - 1]);
}

test "inplace: the pin sees a field the in-place road left unwritten" {
    const gpa = t.allocator;
    const a = try gpa.create(Fixture);
    defer gpa.destroy(a);
    const b = try gpa.create(Fixture);
    defer gpa.destroy(b);
    const one: u8 = 1;
    init(a, .{ .gpa = &one, .rate = 48000 });
    b.* = .{ .gpa = &one, .rate = 48000 };
    try expectSame(Fixture, a, b);
    a.voices[123].b[2] = 4; // one float in one element of a splat
    try t.expectError(error.TestExpectedEqual, same(Fixture, a, b, false, undefined, "", false));
    a.voices[123].b[2] = 3;
    a.inner.scratch[0] +%= 1; // ... but scratch is nobody's business
    try expectSame(Fixture, a, b);
}

test "inplace: set refills a field from a default value, element by element" {
    const gpa = t.allocator;
    const a = try gpa.create([400]Small);
    defer gpa.destroy(a);
    @memset(std.mem.asBytes(a), 0x5A);
    set(a, @splat(.{ .a = 9 }));
    for (a) |s| {
        try t.expectEqual(@as(u32, 9), s.a);
        try t.expectEqual(@as(f32, 3), s.b[2]);
    }
}
