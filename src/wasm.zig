//! THE WASM ROOT (XXII.b, s136) — libduet for the browser: the C ABI's
//! 57 exports ride along unchanged (`src/capi.zig` is imported, not
//! redesigned — SETTLED § THE C ABI SURFACE IS A CONTRACT), plus the
//! six host verbs a page needs that a C host gets from libc and a
//! function pointer:
//!
//!   duet_wasm_alloc / duet_wasm_free   memory in the module for the host's bytes
//!   duet_wasm_put / duet_wasm_clear    THE FILE TABLE: every file the host has,
//!                                      under the spelling a .zon uses for it
//!   duet_wasm_open                     duet_song_open over the table — the
//!                                      resolver is the table's lookup, so JS
//!                                      never hands the library a C callback
//!   duet_wasm_error                    the last open's duet_open_error
//!   duet_wasm_mode                     the build mode ("ReleaseSmall"; a "Debug" module cannot keep up)
//!
//! The build is wasm32-wasi as a REACTOR (no _start; `_initialize` runs
//! libc's constructors) and SINGLE-THREADED: an AudioWorklet renders and
//! takes its verbs on one thread, so `src/atomic.zig`'s plain twins are
//! the truth there. Four WASI imports come out (fd_write/close/seek/
//! filestat_get — libc's stdio, never called on the render road); the
//! page's stub answers them with ENOSYS. `tools/wasm-ab.sh` is the pin.
const std = @import("std");
const builtin = @import("builtin");

comptime {
    _ = @import("capi.zig"); // the 57 duet_* exports
}

/// The module's build mode, for the page's header: a "Debug" module
/// cannot keep up with a heavy song, and a browser may keep serving one
/// it cached (s136d) — the page says which one it runs.
export fn duet_wasm_mode() [*:0]const u8 {
    return @tagName(builtin.mode).ptr;
}

/// The library's own allocator on this target (capi.zig's release choice).
const gpa = std.heap.wasm_allocator;

// The C ABI as a C client sees it — resolved against capi.zig's exports
// at link time, the way examples/cplay.c reaches them.
const OpenError = extern struct { code: c_int, message: [128]u8 };
const ResolverFn = *const fn (ud: ?*anyopaque, name: [*:0]const u8, len: *usize) callconv(.c) ?[*]const u8;
extern fn duet_song_open(bytes: ?[*]const u8, len: usize, name: ?[*:0]const u8, resolver: ?ResolverFn, ud: ?*anyopaque, err: ?*OpenError) ?*anyopaque;

// ------------------------------------------------ memory for the host

/// `len` bytes the host may fill (a file, a render buffer, a name).
/// NULL when the module cannot grow.
export fn duet_wasm_alloc(len: usize) ?[*]u8 {
    const s = gpa.alloc(u8, len) catch return null;
    return s.ptr;
}

export fn duet_wasm_free(ptr: ?[*]u8, len: usize) void {
    const p = ptr orelse return;
    gpa.free(p[0..len]);
}

// ------------------------------------------------------ the file table

const Entry = struct { name: []u8, bytes: []u8 };
const MAX_FILES = 64;
var files: [MAX_FILES]Entry = undefined;
var n_files: usize = 0;
var last_err: OpenError = .{ .code = 0, .message = [_]u8{0} ** 128 };

/// Register a file under the spelling a `.zon` uses for it ("song.it",
/// "../x.swm" — or a bare basename: a browser drop knows no folders,
/// and the lookup falls back to the basename). `bytes` came from
/// duet_wasm_alloc and is the table's from here on; the name is copied.
/// 0 = ok, -1 = the table is full (64) or out of memory.
export fn duet_wasm_put(name: [*]const u8, name_len: usize, bytes: [*]u8, len: usize) c_int {
    if (n_files >= MAX_FILES) return -1;
    const nm = gpa.dupe(u8, name[0..name_len]) catch return -1;
    files[n_files] = .{ .name = nm, .bytes = bytes[0..len] };
    n_files += 1;
    return 0;
}

/// Free every registered file. A song opened over the table is
/// independent of it (duet_song_open copies what it keeps), so the
/// host clears right after a successful open.
export fn duet_wasm_clear() void {
    for (files[0..n_files]) |f| {
        gpa.free(f.name);
        gpa.free(f.bytes);
    }
    n_files = 0;
}

fn lookup(name: []const u8) ?[]const u8 {
    for (files[0..n_files]) |f| if (std.mem.eql(u8, f.name, name)) return f.bytes;
    const base = std.fs.path.basenamePosix(name);
    for (files[0..n_files]) |f| if (std.mem.eql(u8, std.fs.path.basenamePosix(f.name), base)) return f.bytes;
    return null;
}

fn resolve(_: ?*anyopaque, name: [*:0]const u8, len: *usize) callconv(.c) ?[*]const u8 {
    const b = lookup(std.mem.span(name)) orelse return null;
    len.* = b.len;
    return b.ptr;
}

/// Open the file registered under `name` (its extension picks the
/// loader); a `.zon`'s song files come out of the same table. NULL on
/// failure — duet_wasm_error() says why, in the library's own words.
export fn duet_wasm_open(name: [*]const u8, name_len: usize) ?*anyopaque {
    const nm = name[0..name_len];
    var zbuf: [1024]u8 = undefined;
    last_err = .{ .code = 0, .message = [_]u8{0} ** 128 };
    if (nm.len >= zbuf.len) {
        last_err.code = 2; // invalid argument
        return null;
    }
    @memcpy(zbuf[0..nm.len], nm);
    zbuf[nm.len] = 0;
    const bytes = lookup(nm) orelse {
        last_err.code = 5; // missing file: nothing under that name
        const msg = "no file registered under that name";
        @memcpy(last_err.message[0..msg.len], msg);
        return null;
    };
    return duet_song_open(bytes.ptr, bytes.len, zbuf[0..nm.len :0], resolve, null, &last_err);
}

/// The last duet_wasm_open's error: `code` (a duet_error) at offset 0,
/// the NUL-terminated message at offset 4 (128 bytes).
export fn duet_wasm_error() *OpenError {
    return &last_err;
}
