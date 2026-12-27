//! THE VERSION (s80, the first tag; s189, semantic) — one constant, and
//! everything else follows it: the git tag `v0.9.0`, `--help`'s masthead,
//! `duet_version()`, the web dist's name, and the SHORT form in the title
//! bar. m64, 2026-12-27: *"we can start semantic versioning on our repo with
//! tags"*, *"every new build, we should increase a minor version or so"*:
//! a step he has accepted raises the MINOR number, a repair of one the PATCH.
//!
//! `python3 tools/version.py 0.10.0` writes it here, into `build.zig.zon`
//! (comptime imports cannot cross into the manifest) and into the pages that
//! print it; without a number it checks that they agree.

const std = @import("std");

pub const STRING = "0.10.0";

/// What the title bar wears beside the wordmark: `0.9`. A version is
/// identity, not news, and the bar's columns belong to the page name and
/// the receipts. Four characters are its room (hud.zig's `drawHeader`).
pub const BAR = blk: {
    const minor = std.mem.indexOfScalar(u8, STRING, '.').? + 1;
    const end = std.mem.indexOfScalarPos(u8, STRING, minor, '.').?;
    if (end > 4) @compileError("the title bar has room for four characters of version");
    break :blk STRING[0..end];
};
