//! The frontend contract (M19 THE WINDOW): what a presenter — the kitty
//! terminal (frontend/term.zig) or the SDL3 window (frontend/sdl.zig) —
//! owes the shared session loop in main.zig, and the event alphabet it
//! feeds back.
//!
//! A frontend is four calls, driven once per 60fps frame:
//!
//!   pump(frame_no)                poll whatever needs polling (terminal
//!                                 size ioctl, scripted harness keys)
//!   next() !?FeEvent              drain pending events, one at a time
//!   applyResize(alloc, cols,rows) rebuild the presenter's own stack at
//!                                 the new grid (Screen+DiffOutput, or
//!                                 pixel texture + letterbox)
//!   present(alloc, canvas, frame, st)
//!                                 put the finished TextCanvas + pixel
//!                                 Frame on the glass
//!
//! plus init/deinit/hasReleases() and OWN_WINDOW. Everything here is plain data: a
//! frontend never reaches into the session, and the session's key
//! cascade consumes movy-SHAPED keys no matter who synthesized them.

const movy = @import("movy");
const uskeys = @import("../ui/uskeys.zig");

// The cell-grid bounds every layout decision is made against — shared
// policy, not a terminal detail: the SDL window enforces the same 80x24
// minimum (as a minimum window size) and the same 300-column cap
// (200 until s156 — m64's ruling: a wide window gets the width).
pub const MIN_COLS: usize = 80;
pub const MIN_ROWS: usize = 24;
pub const MAX_COLS: usize = 300;

pub const Size = struct { cols: usize, rows: usize };

/// A key, and where on the keyboard it is: only the window knows that.
pub const Keyed = struct { key: movy.input.Key, at: uskeys.At = .{} };

pub const FeEvent = union(enum) {
    /// A key in movy's shape. The GUI synthesizes these with KITTY
    /// semantics — base codepoint + shift flag on .Char, ctrl folded
    /// into the arrow/home/end TYPES (ctrl wins over shift), .CtrlChar
    /// carrying the lowercase character, real Press/Repeat/Release —
    /// so every dispatcher behaves identically under both frontends.
    key: Keyed,
    /// The cell grid changed (terminal resized, window resized, font
    /// size stepped, fullscreen toggled). The loop rebuilds the shared
    /// canvas+frame, then calls the frontend's applyResize.
    resize: Size,
    /// Somebody wants to leave (the window's close button, Cmd+Q). The loop
    /// asks first (XXXIV.2d2).
    quit,
    /// The session ends, unasked: a scripted run has its picture.
    end,
};
