//! THE 64-BIT ATOMIC (XXII.a, s136; the third road XXIX.B1) — the
//! engine's clocks, masks and published words are u64s one side writes
//! and another reads through `std.atomic.Value`: the output clock, the
//! tap's ring position, the player's snapshot, the glance mask, the synth
//! racks' published modulation. A 32-bit target has no 64-bit atomic in
//! Zig's law, so `Value(T)` picks one of THREE roads at comptime
//! (`road`, below — a pure function over the target, pinned by a test):
//!
//! 1. NATIVE — T fits a `usize` (a u64 on every 64-bit target, a u32 on
//!    a 32-bit one): `Value(T)` IS `std.atomic.Value(T)`. Nothing native
//!    changes, not a byte of codegen.
//! 2. PLAIN — wasm, single-threaded. wasm32 caps atomics at 32 bits (the
//!    `atomics` feature does not lift it), and the browser build is
//!    single-threaded BY DESIGN: the worklet renders and takes its verbs
//!    on one thread, so nobody else ever runs between two halves of a
//!    word, and the field is a plain word behind the same three verbs.
//! 3. MASKED — an M-profile ARM core (the `mclass` feature: Cortex-M),
//!    single-threaded: DUET POCKET's Teensy 4.1. There `single_threaded`
//!    is true and yet the audio update runs in an INTERRUPT that preempts
//!    the main loop — THE ISR IS NOT A THREAD, and the plain road's
//!    premise is false. ARMv7-M has 32-bit LDREX/STREX and no 64-bit
//!    exclusive, so a u64 is two accesses and an interrupt between them
//!    TEARS it. Each verb runs inside a PRIMASK critical section that
//!    SAVES the mask and RESTORES it (`mrs primask; cpsid i; … ; msr
//!    primask`), never a bare `cpsie i`: it nests. Exception entry does
//!    NOT set PRIMASK (an ISR runs unmasked; NVIC priority keeps its
//!    equals out), so the caller that arrives masked is one that masked
//!    itself — the host's own `cpsid i` section (Arduino's
//!    `noInterrupts()`), or an ISR that chose to mask — and the verb
//!    leaves the mask as it found it, where a bare `cpsie i` would reopen
//!    the audio ISR inside the host's section. The section is a handful
//!    of instructions, so the latency it adds to an interrupt is a few
//!    cycles.
//!
//! Anything else is REFUSED at compile time: a 32-bit target with
//! threads, or a single-threaded 32-bit target that is neither wasm nor a
//! Cortex-M (an A-profile ARM, an x86, …), has no honest twin written
//! here — and that refusal is the point: before the third road, such a
//! target silently got the plain word, the trap this file closes.
//!
//! WHY NOT A SEQLOCK on the M-profile: the two sides are not symmetric.
//! If the ISR READS a word the main loop is halfway through WRITING, a
//! seqlock reader in the ISR sees an odd sequence and spins — and the
//! writer cannot finish until the ISR returns, so it spins forever. A
//! seqlock is a THREAD's tool (the writer keeps running on another
//! core); against an interrupt only masking is honest.
//!
//! WHY NO DMB in the section: one core. An exception is taken on the
//! same processor and observes that processor's own program order, so
//! the words written before `msr primask` are what the ISR reads after
//! it; a barrier orders accesses for ANOTHER observer (a second core, a
//! DMA master), and none of these words has one. The `memory` clobber on
//! both halves is what keeps the COMPILER from moving the access out of
//! the section. CPSID takes effect at once (no ISB needed to mask); an
//! unmask that lands an instruction late only delays the ISR.
//!
//! THE PREMISE of the masked road is bare metal on ONE core, as POCKET
//! is: PRIMASK masks only the core that sets it, and it needs PRIVILEGED
//! execution (a bare-metal Teensy runs privileged throughout). A
//! multi-core Cortex-M part, or an RTOS whose tasks run unprivileged,
//! needs a road of its own — a build with threads is refused, which
//! catches the honest spelling of either.
//!
//! The law for a new field: a u64 the render side shares with a host
//! side is declared `atomic64.Value(u64)`, never `std.atomic.Value(u64)`
//! — the std type is a compile error on wasm32 AND on POCKET's thumb,
//! and a plain `zig build` compiles neither (GOTCHAS § Zig 0.15).
const std = @import("std");
const builtin = @import("builtin");

pub fn Value(comptime T: type) type {
    return switch (road(@bitSizeOf(T), builtin.target, builtin.single_threaded)) {
        .native => std.atomic.Value(T),
        .plain => Plain(T),
        .masked => Masked(T, Primask),
        .refused => @compileError("atomic64: a " ++ @typeName(T) ++ " shared word on " ++
            @tagName(builtin.cpu.arch) ++ (if (builtin.single_threaded) " (single-threaded)" else " (with threads)") ++
            " has no road. The three: T fits a usize (std.atomic.Value); single-threaded wasm" ++
            " (a plain word); a single-threaded M-profile ARM core (a PRIMASK critical section)." ++
            " Build for one of them, or write this target's road in src/atomic.zig"),
    };
}

/// The road a `bits`-wide shared word takes on `target`.
pub const Road = enum { native, plain, masked, refused };

/// THE ROAD LAW, pure over the target so a test can ask it about targets
/// the host cannot run. `single_threaded` is a compilation option, not
/// part of `std.Target`, so it comes in beside it.
pub fn road(bits: u16, target: std.Target, single_threaded: bool) Road {
    // The POINTER width stands in for "the widest native atomic" — right
    // on every target DUET builds; an ILP32 ABI over a 64-bit arch
    // (x86_64-gnux32, aarch64-ilp32) has 64-bit atomics and is refused
    // below all the same, which is a road not yet needed, not a wrong one.
    if (bits <= target.ptrBitWidth()) return .native;
    if (!single_threaded) return .refused;
    if (target.cpu.arch.isWasm()) return .plain;
    // `isArm` includes thumb; the feature set is only an ARM one once
    // the arch says so, hence the order.
    if (target.cpu.arch.isArm() and std.Target.arm.featureSetHas(target.cpu.features, .mclass)) return .masked;
    return .refused;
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

/// The one-core-plus-interrupts twin: the plain twin's three verbs, each
/// inside `Guard`'s critical section — `Guard.enter()` returns the state
/// it found, `Guard.leave(state)` puts that state back. The guard is a
/// parameter so the verbs can run on the HOST under a counting stand-in
/// (the tests below); `Primask` is the only piece the host never runs.
fn Masked(comptime T: type, comptime Guard: type) type {
    return extern struct {
        raw: T,

        const Self = @This();

        pub fn init(value: T) Self {
            return .{ .raw = value };
        }

        pub inline fn load(self: *const Self, comptime _: std.builtin.AtomicOrder) T {
            const saved = Guard.enter();
            defer Guard.leave(saved);
            return self.raw;
        }

        pub inline fn store(self: *Self, value: T, comptime _: std.builtin.AtomicOrder) void {
            const saved = Guard.enter();
            defer Guard.leave(saved);
            self.raw = value;
        }

        pub inline fn fetchAdd(self: *Self, operand: T, comptime _: std.builtin.AtomicOrder) T {
            const saved = Guard.enter();
            defer Guard.leave(saved);
            const old = self.raw;
            self.raw = old +% operand;
            return old;
        }
    };
}

/// THE REAL GUARD: PRIMASK, the M-profile's one-bit "take no
/// configurable-priority exception" mask — CMSIS's __get_PRIMASK,
/// __disable_irq and __set_PRIMASK, the same three instructions. Both
/// halves are `volatile` with a `memory` clobber: the compiler may move
/// no access across either.
const Primask = struct {
    pub inline fn enter() u32 {
        return asm volatile (
            \\mrs %[saved], primask
            \\cpsid i
            : [saved] "=r" (-> u32),
            :
            : .{ .memory = true });
    }

    pub inline fn leave(saved: u32) void {
        asm volatile ("msr primask, %[saved]"
            :
            : [saved] "r" (saved),
            : .{ .memory = true });
    }
};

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

/// A target the host cannot run, built the way a `Target.Query` resolves
/// one: the model's features, the added ones, their dependencies.
fn synthTarget(arch: std.Target.Cpu.Arch, model: *const std.Target.Cpu.Model, add: std.Target.Cpu.Feature.Set, os: std.Target.Os.Tag, abi: std.Target.Abi) std.Target {
    var cpu = model.toCpu(arch);
    cpu.features.addFeatureSet(add);
    cpu.features.populateDependencies(arch.allFeaturesList());
    return .{ .cpu = cpu, .os = os.defaultVersionRange(arch, abi), .abi = abi, .ofmt = .default(os, arch) };
}

test "atomic64: THE ROAD LAW — native on 64-bit, plain on single-threaded wasm, masked on a single-threaded Cortex-M, refused elsewhere" {
    const none = std.Target.Cpu.Feature.Set.empty;
    const macos_x86 = synthTarget(.x86_64, &std.Target.x86.cpu.x86_64, none, .macos, .none);
    const macos_arm = synthTarget(.aarch64, &std.Target.aarch64.cpu.apple_m1, none, .macos, .none);
    const wasi = synthTarget(.wasm32, &std.Target.wasm.cpu.generic, none, .wasi, .musl);
    // DUET POCKET's target, as its build.zig writes it (cortex_m7 + fp_armv8d16, eabihf).
    const pocket = synthTarget(.thumb, &std.Target.arm.cpu.cortex_m7, std.Target.arm.featureSet(&.{.fp_armv8d16}), .freestanding, .eabihf);
    const m0 = synthTarget(.thumb, &std.Target.arm.cpu.cortex_m0plus, none, .freestanding, .eabi);
    const a7 = synthTarget(.arm, &std.Target.arm.cpu.cortex_a7, none, .linux, .gnueabihf);
    const x86_32 = synthTarget(.x86, &std.Target.x86.cpu.pentium4, none, .linux, .gnu);

    // 1. NATIVE: a 64-bit target, threads or not; and a u32 anywhere.
    for ([_]bool{ false, true }) |st| {
        try std.testing.expectEqual(Road.native, road(64, macos_x86, st));
        try std.testing.expectEqual(Road.native, road(64, macos_arm, st));
        try std.testing.expectEqual(Road.native, road(32, wasi, st));
        try std.testing.expectEqual(Road.native, road(32, pocket, st)); // LDREX/STREX: an interrupt cannot tear it
        try std.testing.expectEqual(Road.native, road(32, a7, st));
    }
    // 2. PLAIN: single-threaded wasm, and only that.
    try std.testing.expectEqual(Road.plain, road(64, wasi, true));
    // 3. MASKED: a single-threaded M-profile core — POCKET's M7, and the
    //    ARMv6-M M0+ (PRIMASK and CPSID exist on every M-profile).
    try std.testing.expect(std.Target.arm.featureSetHas(pocket.cpu.features, .mclass));
    try std.testing.expectEqual(Road.masked, road(64, pocket, true));
    try std.testing.expectEqual(Road.masked, road(64, m0, true));
    // REFUSED: threads on a 32-bit target (wasm or Cortex-M — a second
    // core is not masked by PRIMASK), and a single-threaded 32-bit target
    // that is neither: the trap that used to get the plain word.
    try std.testing.expectEqual(Road.refused, road(64, wasi, false));
    try std.testing.expectEqual(Road.refused, road(64, pocket, false));
    try std.testing.expectEqual(Road.refused, road(64, a7, true));
    try std.testing.expectEqual(Road.refused, road(64, a7, false));
    try std.testing.expectEqual(Road.refused, road(64, x86_32, true));
    // The host's own answer is the one Value(u64) took: NATIVE exactly
    // when Value(u64) IS std.atomic.Value(u64), whatever the host's width.
    const host = road(64, builtin.target, builtin.single_threaded);
    try std.testing.expectEqual(host == .native, Value(u64) == std.atomic.Value(u64));
}

/// THE HOST'S STAND-IN FOR PRIMASK: the mask bit, a depth, a count of
/// each half, and two simulated INTERRUPTS on a watched word — one that
/// lands the instant before `enter` masks, one waiting to land the
/// instant `leave` unmasks. A verb that touched the word outside its
/// section would read or leave the wrong value; a `leave` that unmasked
/// instead of restoring would leave a caller that had masked itself (the
/// host's own `cpsid i` section) unmasked.
const TestGuard = struct {
    var masked: bool = false;
    var depth: u32 = 0;
    var deepest: u32 = 0;
    var enters: u32 = 0;
    var leaves: u32 = 0;
    var watch: ?*u64 = null;
    var isr_before: u64 = 0; // what the interrupt that got in first wrote
    var isr_after: u64 = 0; // what the interrupt waiting on the mask writes
    var seen_at_leave: u64 = 0; // the word as the section closed

    fn reset(w: ?*u64) void {
        masked = false;
        depth = 0;
        deepest = 0;
        enters = 0;
        leaves = 0;
        watch = w;
    }

    pub fn enter() bool {
        if (!masked) {
            if (watch) |w| w.* = isr_before;
        }
        const was = masked;
        masked = true;
        depth += 1;
        deepest = @max(deepest, depth);
        enters += 1;
        return was;
    }

    pub fn leave(was: bool) void {
        std.debug.assert(masked and depth > 0);
        if (watch) |w| seen_at_leave = w.*;
        depth -= 1;
        leaves += 1;
        masked = was;
        if (!masked) {
            if (watch) |w| w.* = isr_after;
        }
    }

    fn balanced() !void {
        try std.testing.expectEqual(enters, leaves);
        try std.testing.expectEqual(@as(u32, 0), depth);
        try std.testing.expect(!masked);
    }
};

test "atomic64: the masked twin's verbs touch the word INSIDE their section, one balanced section each" {
    const M = Masked(u64, TestGuard);
    var m = M.init(5);
    TestGuard.reset(&m.raw);

    TestGuard.isr_before = 0x1111_2222_3333_4444;
    TestGuard.isr_after = 0xdead;
    try std.testing.expectEqual(@as(u64, 0x1111_2222_3333_4444), m.load(.acquire)); // after enter, before leave
    try TestGuard.balanced();
    try std.testing.expectEqual(@as(u32, 1), TestGuard.enters);

    m.store(0x5555_6666_7777_8888, .release);
    try std.testing.expectEqual(@as(u64, 0x5555_6666_7777_8888), TestGuard.seen_at_leave); // not overwritten by the first interrupt
    try TestGuard.balanced();

    TestGuard.isr_before = std.math.maxInt(u64);
    try std.testing.expectEqual(std.math.maxInt(u64), m.fetchAdd(2, .monotonic));
    try std.testing.expectEqual(@as(u64, 1), TestGuard.seen_at_leave); // read, add, write in one section, wrapping
    try TestGuard.balanced();
    try std.testing.expectEqual(@as(u32, 3), TestGuard.enters);
    try std.testing.expectEqual(@as(u32, 1), TestGuard.deepest);

    // The layout is std.atomic.Value's: one word, nothing beside it.
    try std.testing.expectEqual(@sizeOf(u64), @sizeOf(Masked(u64, Primask)));
    try std.testing.expectEqual(@alignOf(u64), @alignOf(Masked(u64, Primask)));
}

test "atomic64: the masked twin NESTS — called inside a caller's own masked section, it leaves the mask as it found it" {
    const M = Masked(u64, TestGuard);
    var m = M.init(7);
    TestGuard.reset(null);

    const outer = TestGuard.enter(); // the host's own `cpsid i` section (or an ISR that chose to mask)
    try std.testing.expect(!outer);
    try std.testing.expectEqual(@as(u64, 7), m.load(.monotonic));
    try std.testing.expect(TestGuard.masked);
    m.store(40, .monotonic);
    try std.testing.expect(TestGuard.masked);
    try std.testing.expectEqual(@as(u64, 40), m.fetchAdd(2, .monotonic));
    try std.testing.expect(TestGuard.masked); // a bare `cpsie i` would have reopened the audio ISR here
    try std.testing.expectEqual(@as(u32, 1), TestGuard.depth);
    try std.testing.expectEqual(@as(u32, 2), TestGuard.deepest);
    TestGuard.leave(outer);

    try TestGuard.balanced();
    try std.testing.expectEqual(@as(u64, 42), m.raw);
}
