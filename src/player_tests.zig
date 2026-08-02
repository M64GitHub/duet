//! Player test root (module path = src/, so player.zig's relative
//! imports resolve). Pitch math + the M7 hybrid scheduling tests,
//! plus the project-file loader.

test {
    _ = @import("player/player.zig");
}
test {
    _ = @import("project.zig");
}
test {
    _ = @import("ui/keymap.zig");
}
