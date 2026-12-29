//! CTRL+P ON THE PROJECT PAGE: the recent files as a list to pick from. What the page can do
//! stands on it as buttons; what one needs again and again is the way back into another song.
//!
//! The list itself is the page's own (`hud.State.recent`, the config's strings). Here are only a
//! cursor and a filter.

const std = @import("std");

pub const VIS = 12; // as many as the list keeps

pub const State = struct {
    sel: usize = 0,
    buf: [24]u8 = undefined,
    n: usize = 0,

    pub fn filter(self: *const State) []const u8 {
        return self.buf[0..self.n];
    }

    pub fn move(self: *State, list: []const []const u8, d: isize) void {
        const last = @as(isize, @intCast(count(list, self.filter()))) - 1;
        self.sel = @intCast(std.math.clamp(@as(isize, @intCast(self.sel)) + d, 0, @max(last, 0)));
    }

    pub fn type_(self: *State, ch: u8) void {
        if (ch < 0x20 or ch >= 0x7f or self.n == self.buf.len) return;
        self.buf[self.n] = ch;
        self.n += 1;
        self.sel = 0;
    }

    pub fn backspace(self: *State) void {
        self.n -|= 1;
        self.sel = 0;
    }

    /// Which entry of the page's list ENTER opens.
    pub fn selected(self: *const State, list: []const []const u8) ?usize {
        return nth(list, self.filter(), self.sel);
    }
};

/// The letters anywhere in the file's name, large or small.
fn matches(path: []const u8, filter: []const u8) bool {
    return filter.len == 0 or std.ascii.indexOfIgnoreCase(std.fs.path.basename(path), filter) != null;
}

pub fn count(list: []const []const u8, filter: []const u8) usize {
    var n: usize = 0;
    for (list) |p| n += @intFromBool(matches(p, filter));
    return n;
}

pub fn nth(list: []const []const u8, filter: []const u8, i: usize) ?usize {
    var n: usize = 0;
    for (list, 0..) |p, at| {
        if (!matches(p, filter)) continue;
        if (n == i) return at;
        n += 1;
    }
    return null;
}

const t = std.testing;

test "the recent files: typing filters by the name, ENTER gets the entry of the page's own list" {
    const list = [_][]const u8{ "/a/aurora-2000.zon", "/a/curare.zon", "/aurora/hemlock.swm", "/b/AURORA-CLUB.it" };
    var s = State{};
    try t.expectEqual(@as(?usize, 0), s.selected(&list));
    s.move(&list, 8);
    try t.expectEqual(@as(?usize, 3), s.selected(&list)); // stops at the end
    for ("aur") |ch| s.type_(ch);
    try t.expectEqual(@as(usize, 2), count(&list, s.filter())); // a folder's name counts for nothing
    try t.expectEqual(@as(?usize, 0), s.selected(&list));
    s.move(&list, 1);
    try t.expectEqual(@as(?usize, 3), s.selected(&list));
    s.type_('x');
    try t.expectEqual(@as(?usize, null), s.selected(&list));
    s.move(&list, 1);
    try t.expectEqual(@as(usize, 0), s.sel);
    for (0..9) |_| s.backspace();
    try t.expectEqual(@as(usize, 4), count(&list, s.filter()));
    try t.expectEqual(@as(?usize, null), (State{}).selected(&.{}));
}
