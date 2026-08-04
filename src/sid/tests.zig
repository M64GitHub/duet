//! SID-side test root: SWI loader over the 324-file corpus, the SW
//! frequency/exponential tables, the voice runtime, and the jam pipeline.
//! Pure Zig — no reSID/miniaudio compiled in. Run via `zig build test`
//! (cwd = project root; corpus at tests/corpus/swi/).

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
    _ = @import("swhybrid.zig");
}
