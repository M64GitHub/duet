//! DUET's version. The title bar, `--version`, `duet_version()` in the C library and the names
//! of the packages all come from here.
//!
//! `python3 tools/version.py 0.17.0` writes a new one here and in every other file that has it,
//! build.zig.zon among them. Without a number it checks that they agree.

const std = @import("std");

pub const STRING = "1.0.0-beta.3.1";

/// The short form for the title bar, `0.16`: there is room for four characters.
pub const BAR = blk: {
    const minor = std.mem.indexOfScalar(u8, STRING, '.').? + 1;
    const end = std.mem.indexOfScalarPos(u8, STRING, minor, '.').?;
    if (end > 4) @compileError("the title bar has room for four characters of version");
    break :blk STRING[0..end];
};

/// What `-v` and `--version` print.
pub const LINE = "duet " ++ STRING ++ "\n";

test "the version line is the word, a space and the number, and nothing else" {
    const t = std.testing;
    var parts = std.mem.splitScalar(u8, LINE, ' ');
    try t.expectEqualStrings("duet", parts.next().?);
    try t.expectEqualStrings(STRING, std.mem.trimRight(u8, parts.next().?, "\n"));
    try t.expect(parts.next() == null);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, LINE, "\n"));
    try t.expect(std.mem.startsWith(u8, STRING, BAR));
}
