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
test {
    _ = @import("ui/vizmath.zig"); // visualizer FFT/ballistics/geometry
}
test {
    _ = @import("audio/tap.zig"); // the master-mix ring
}
test {
    _ = @import("audio/wav.zig"); // the sample-import reader
}
test {
    _ = @import("ui/widgets.zig"); // the form kit reducer
    _ = @import("ui/patedit.zig"); // the pattern editor reducer
}
test {
    _ = @import("sid/swexport.zig"); // EXPORT SID -> .SWM (crosses it/ui/sid)
}

// The M9 authoring loop, engine-level: a from-scratch module with an
// imported sample and one authored note must be audible.
test "createEmpty + appendSample + a note = audible PCM" {
    const std = @import("std");
    const itf = @import("it/format.zig");
    const pl = @import("player/player.zig");
    const gpa = std.testing.allocator;
    const m = try itf.Module.createEmpty(gpa, "t");
    defer m.deinit();
    var sq: [2000]i16 = undefined;
    for (&sq, 0..) |*s, i| s.* = if ((i / 40) % 2 == 0) 20000 else -20000;
    _ = try m.appendSample("beep", "beep.wav", 8363, 1, &sq);
    m.patterns[0].cells[0] = .{ .note = 61, .ins = 1 }; // row 0 ch 1: C-5 P01
    const p = try gpa.create(pl.Player);
    defer gpa.destroy(p);
    p.* = pl.Player.init(m, 48000);
    p.playing.store(true, .release);
    var out: [9600]f32 = undefined; // ~100 ms stereo
    p.render(out[0..]);
    var peak: f32 = 0;
    for (out) |s| peak = @max(peak, @abs(s));
    try std.testing.expect(peak > 0.05);
}
