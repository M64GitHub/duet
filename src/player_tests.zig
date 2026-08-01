//! Player test root (module path = src/, so player.zig's relative
//! imports resolve). Pitch math + the M7 hybrid scheduling tests.

test {
    _ = @import("player/player.zig");
}
