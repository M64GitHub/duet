//! duetracker-gui — the SDL3 window build (M19 THE WINDOW).
//!
//! Everything lives in the shared appMain: the full CLI (all headless
//! modes work in this exe too — `duetracker-gui --render out.wav song.it`
//! renders on windows), the session boot, the cascade. This root only
//! selects the GUI frontend — and by NOT re-exporting main.zig's panic
//! override it keeps the default handler: there is no terminal to
//! restore, and no termios on windows.

const app = @import("main.zig");

pub fn main() !void {
    return app.appMain(.gui);
}
