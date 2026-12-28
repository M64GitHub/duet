//! SID-side test root: SWI loader over m64's instruments and SID-Wizard's,
//! the SW frequency/exponential tables, the voice runtime, and the jam
//! pipeline. Pure Zig — no reSID/miniaudio compiled in. Run via `zig build
//! test` (cwd = project root; the files are `testfiles.zig`'s).

test {
    _ = @import("swinst.zig");
    _ = @import("swtables.zig");
    _ = @import("swvoice.zig");
    _ = @import("swjam.zig");
}
test {
    _ = @import("swmod.zig");
}
test {
    _ = @import("swwriter.zig");
}
test {
    _ = @import("swplayer.zig");
}
test {
    _ = @import("swfiles.zig"); // what those four do with real files
}
test {
    _ = @import("swhybrid.zig");
}
