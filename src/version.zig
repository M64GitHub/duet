//! THE VERSION (s80, the first tag) — one constant, three faces: the
//! git tag and the README carry the whole string, `--help`'s masthead
//! prints it, and the title bar wears the SHORT form — a version is
//! identity, not news, and the bar's columns belong to the page name
//! and the receipts. `build.zig.zon` repeats it (comptime imports
//! cannot cross into the manifest); when one moves, move both.

pub const STRING = "0.1.0-alpha";

/// What the title bar wears beside the wordmark.
pub const BAR = "0.1";
