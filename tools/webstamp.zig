//! webstamp — THE BUILD STAMP (XXIII.e). `zig build wasm` runs this over the
//! page: it hashes the engine's files (duet.wasm and the three scripts),
//! writes index.html out with every `__DUET_STAMP__` replaced by the first
//! twelve hex digits of the SHA-256, and the page puts that stamp on the
//! URLs of its scripts and the module (`?v=…`). So a file that changed
//! gets a new URL and a file that did not stays cached — on a public host
//! with long cache lifetimes as much as on the dev server — and a browser
//! can never pair a new index.html with an old duet-player.js (GOTCHAS §
//! THE WEB PLAYER: it did, twice). A build step, never a program of its
//! own: build.zig's wasm step is the only caller.
//!
//!   webstamp <index.html in> <index.html out> <file to hash>...

const std = @import("std");

const PLACEHOLDER = "__DUET_STAMP__";

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args = try std.process.argsAlloc(a);
    if (args.len < 4) {
        std.debug.print("usage: webstamp <index.html in> <index.html out> <file to hash>...\n", .{});
        std.process.exit(2);
    }
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (args[3..]) |path| {
        const bytes = try std.fs.cwd().readFileAlloc(a, path, 1 << 28);
        h.update(bytes);
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    const hex = std.fmt.bytesToHex(digest[0..6], .lower);
    const src = try std.fs.cwd().readFileAlloc(a, args[1], 1 << 24);
    if (std.mem.count(u8, src, PLACEHOLDER) == 0) {
        std.debug.print("webstamp: {s} has no {s} placeholder — the page lost its stamp\n", .{ args[1], PLACEHOLDER });
        std.process.exit(1);
    }
    const out = try std.mem.replaceOwned(u8, a, src, PLACEHOLDER, &hex);
    try std.fs.cwd().writeFile(.{ .sub_path = args[2], .data = out });
}
