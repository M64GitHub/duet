//! The console that Windows opens beside a double-clicked duet-gui.exe
//! (win_console.c). Everywhere else there is none, and these do nothing.

const windows = @import("builtin").os.tag == .windows;

extern fn sm_console_find() void;
extern fn sm_console_close() void;

/// A window is what this start opens. If it ends before it has one, its message
/// stays readable. Not for `--render` and its like: a script may wait for them.
pub fn find() void {
    if (windows) sm_console_find();
}

/// The window is there.
pub fn close() void {
    if (windows) sm_console_close();
}
