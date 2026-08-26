//! THE SYSTEM CLIPBOARD's ROAD for the terminal build (block XXIV,
//! s139): a terminal has no clipboard of its own, so the operating
//! system's tools are run as a child process on the keypress that
//! asked — `pbpaste`/`pbcopy` on macOS; `wl-paste`/`wl-copy`, then
//! `xclip`, then `xsel` on Linux, whichever is installed. The window
//! build asks SDL instead (`frontend/sdl.zig`), and `--clipboard-file`
//! (main.zig) stands in for both when a test drives the keys.
//!
//! THE APP'S I/O, never the library's (XXI.e), and never the audio
//! thread's: a paste is a UI keypress, and a few milliseconds of
//! waiting for `pbpaste` is what that thread is for.
//!
//! Why not the terminal's own escape sequences? OSC 52 READS make kitty
//! put up a permission prompt every time (its `clipboard_control`
//! default), which would leave the WRITE half the only half that works
//! — and bracketed paste (Cmd+V straight into the grid) needs movy's
//! input parser to learn a new sequence. Both are BACKLOG shelves; the
//! tools everybody has are the road that works today.

const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{
    /// None of the tools this platform is asked for could be started.
    NoClipboardTool,
    /// A tool started and did not take the text.
    ToolFailed,
    OutOfMemory,
};

const Tool = struct {
    read: []const []const u8,
    write: []const []const u8,
};

/// In the order they are tried; the first that STARTS is the one used.
const TOOLS: []const Tool = switch (builtin.os.tag) {
    .macos => &.{
        .{ .read = &.{"pbpaste"}, .write = &.{"pbcopy"} },
    },
    .linux, .freebsd, .openbsd, .netbsd, .dragonfly => &.{
        .{ .read = &.{ "wl-paste", "--no-newline" }, .write = &.{"wl-copy"} },
        .{ .read = &.{ "xclip", "-selection", "clipboard", "-o" }, .write = &.{ "xclip", "-selection", "clipboard" } },
        .{ .read = &.{ "xsel", "--clipboard", "--output" }, .write = &.{ "xsel", "--clipboard", "--input" } },
    },
    else => &.{},
};

/// The most text a read will take — a pattern block is kilobytes; this
/// is only so a clipboard holding a file cannot ask for its size in RAM.
pub const MAX_BYTES: usize = 8 << 20;

/// The refusal when no tool starts — it names what to install.
pub const NO_TOOL_MSG: []const u8 = switch (builtin.os.tag) {
    .macos => "no clipboard tool - pbpaste and pbcopy are missing from this Mac",
    .linux, .freebsd, .openbsd, .netbsd, .dragonfly => "no clipboard tool - install wl-clipboard, xclip or xsel",
    else => "no clipboard tool on this platform",
};

/// The clipboard's text, or null when it holds none. The caller frees.
pub fn read(alloc: std.mem.Allocator) Error!?[]u8 {
    for (TOOLS) |tool| {
        const res = std.process.Child.run(.{
            .allocator = alloc,
            .argv = tool.read,
            .max_output_bytes = MAX_BYTES,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // not installed: the next tool. Anything else that went
            // wrong with a tool that exists reads as an empty clipboard
            error.FileNotFound => continue,
            else => return null,
        };
        alloc.free(res.stderr);
        // a tool that ran and said no (wl-paste exits 1 on an empty
        // clipboard) is a tool with nothing to give, not a missing one
        const ok = switch (res.term) {
            .Exited => |code| code == 0,
            else => false,
        };
        if (!ok or res.stdout.len == 0) {
            alloc.free(res.stdout);
            return null;
        }
        return res.stdout;
    }
    return error.NoClipboardTool;
}

/// Put `text` on the clipboard.
pub fn write(alloc: std.mem.Allocator, text: []const u8) Error!void {
    for (TOOLS) |tool| {
        var child = std.process.Child.init(tool.write, alloc);
        child.stdin_behavior = .Pipe;
        child.stdout_behavior = .Ignore;
        child.stderr_behavior = .Ignore;
        child.spawn() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => continue,
            else => return error.ToolFailed,
        };
        // the whole text, then EOF — the tool takes the clipboard at EOF
        if (child.stdin) |stdin| {
            stdin.writeAll(text) catch {};
            stdin.close();
            child.stdin = null;
        }
        const term = child.wait() catch return error.ToolFailed;
        const ok = switch (term) {
            .Exited => |code| code == 0,
            else => false,
        };
        return if (ok) {} else error.ToolFailed;
    }
    return error.NoClipboardTool;
}
