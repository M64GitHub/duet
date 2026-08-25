//! THE 64-BIT ATOMIC (XXII.a, s136) — the engine's clocks, masks and
//! published words are u64s one thread writes and another reads through
//! `std.atomic.Value`: the output clock, the tap's ring position, the
//! glance mask, the synth racks' published modulation. wasm32 has no
//! 64-bit atomic in Zig's law (32 bits is that arch's cap, and the
//! `atomics` feature does not lift it), and the browser build is
//! SINGLE-THREADED by design — the worklet renders and takes its verbs
//! on one thread — so there the same field is a plain word behind the
//! same three verbs. A 32-bit target WITH threads has no honest twin and
//! is refused at compile time. On every 64-bit target `Value(T)` IS
//! `std.atomic.Value(T)`: nothing native changes, not a byte of codegen.
//!
//! The law for a new field: a u64 the render thread shares with a host
//! thread is declared `atomic64.Value(u64)`, never `std.atomic.Value(u64)`
//! — or the wasm build breaks at that site (GOTCHAS § Zig 0.15).
const std = @import("std");
const builtin = @import("builtin");

pub fn Value(comptime T: type) type {
    if (@bitSizeOf(T) <= @bitSizeOf(usize)) return std.atomic.Value(T);
    if (builtin.single_threaded) return Plain(T);
    @compileError("a " ++ @typeName(T) ++ " atomic on a 32-bit target with threads: build single-threaded (the wasm road) or widen the arch");
}

/// The single-threaded twin: the three verbs the engine uses, on a
/// plain word. `init` and `raw` match `std.atomic.Value`'s.
fn Plain(comptime T: type) type {
    return extern struct {
        raw: T,

        const Self = @This();

        pub fn init(value: T) Self {
            return .{ .raw = value };
        }

        pub inline fn load(self: *const Self, comptime _: std.builtin.AtomicOrder) T {
            return self.raw;
        }

        pub inline fn store(self: *Self, value: T, comptime _: std.builtin.AtomicOrder) void {
            self.raw = value;
        }

        pub inline fn fetchAdd(self: *Self, operand: T, comptime _: std.builtin.AtomicOrder) T {
            const old = self.raw;
            self.raw = old +% operand;
            return old;
        }
    };
}

test "atomic64: a 64-bit target's Value(u64) IS std.atomic.Value(u64) — nothing native changes" {
    if (@bitSizeOf(usize) >= 64) {
        try std.testing.expect(Value(u64) == std.atomic.Value(u64));
    }
    try std.testing.expect(Value(u32) == std.atomic.Value(u32));
}

test "atomic64: the plain twin's three verbs — load, store, fetchAdd wrapping like the atomic" {
    var p = Plain(u64).init(5);
    try std.testing.expectEqual(@as(u64, 5), p.load(.monotonic));
    p.store(std.math.maxInt(u64), .release);
    try std.testing.expectEqual(std.math.maxInt(u64), p.fetchAdd(2, .monotonic));
    try std.testing.expectEqual(@as(u64, 1), p.load(.acquire)); // wrapped, as @atomicRmw .Add does
    try std.testing.expectEqual(@sizeOf(u64), @sizeOf(Plain(u64)));
}
