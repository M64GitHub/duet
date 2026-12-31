//! File-open dialog — the reusable picker behind 'o', the project
//! screen, and every future "load a thing" moment (wav, swi, ...).
//!
//! One rounded popup in the help-overlay style:
//!
//!   ╭ OPEN ─ FILE ────────────────────────────╮
//!   │ DIR ▾ ~/music/songs            [tab favs]│
//!   │ ❯ fuzzy query█                           │
//!   │ ──────────────────────────────────────── │
//!   │ ▸ ../          ▸ subdir/    file.it  12k │
//!   ╰ ↵ open  ⌫ up  1-8 fav  esc ──────────────╯
//!
//! - typing filters the listing FUZZY (subsequence + word-start bonus,
//!   matched chars highlighted); Enter opens the selection. Every letter
//!   typed or deleted puts the light on the first hit, wherever it was
//! - OPEN SHOWS ONE LINE A SONG: an `.it` whose project stands beside it is
//!   left out, and the project's row says `+ .it`. `.it` typed shows them all
//! - plain arrows move (they auto-repeat), PgUp/PgDn page, Backspace
//!   deletes — on an empty query it goes to the parent directory
//! - 1-8 jump to the shared favorite dirs (query empty); Tab opens the
//!   favorites dropdown where 's' stores the current dir in a slot and
//!   'x' clears it (kitty terminals report shifted digits as their base
//!   key, so slot management lives in the dropdown, not on Shift+1-8)
//! - SPACE AUDITIONS the highlighted file without loading it (.wav, .swi
//!   — the caller decides what playing means): every letter and digit is
//!   the fuzzy filter, so the one free typing-safe key is the space bar.
//!   Shift+Up/Down nudge the jam octave the audition plays at, shown as
//!   the OCT chip and in the hint. In SAVE mode the query line IS the
//!   filename, so there SPACE stays a character — and with no audition
//!   there, Shift+Up/Down do nothing either.
//! - A SAVE HAS ITS CURSOR ON THE NAME (XXXV.2): ENTER saves it, whatever
//!   the list shows. DOWN steps into the list, where ENTER opens a folder;
//!   typing, or UP on the first row, is back on the name. A name that DUET
//!   made up is a suggestion, and the first letter replaces it. A held
//!   Backspace stops at the empty name
//! - the picked file's directory is remembered per context in the user
//!   config, so each dialog kind reopens where it left off
//! - THE FILE MODE NARROWS THE LISTING (m64, s46): a dialog does not
//!   offer what this session would refuse — no `.swi` in [IT], no
//!   `.wav` in [SWM], and IMPORT lists only the source kind that has a
//!   home here. The title's extension list is generated from the same
//!   function, so the header always says what is being shown
//!
//! The component owns no session state: handleKey() returns .picked and
//! the caller reads pickedPath() and decides what loading means.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const movy = @import("movy");
const theme = @import("theme.zig");
const hud = @import("hud.zig");
const config = @import("../config.zig");
const place = @import("../place.zig");
const chipfile = @import("../chipfile.zig"); // XXXIV.2e: a module's `.chip` is overwritten with it
const seenm = @import("../seen.zig"); // XXXIV.2h: one file under two names
const widgets = @import("widgets.zig");
const patedit = @import("patedit.zig"); // the piano's note math (audition pitch)
const itf = duet.it.format; // noteText
const TextCanvas = @import("canvas.zig").TextCanvas;

pub const Context = config.Context;

pub const Action = enum { none, closed, picked, audition };

const Entry = struct {
    name: []u8, // gpa-owned
    is_dir: bool,
    size: u64, // files only
    pair: Pair = .none,

    /// OPEN's one line a song: a project, and the `.it` of the same name that
    /// it plays.
    const Pair = enum { none, project, it };
};

const QUERY_MAX = 40;
const NAME_MAX = 255;

/// A terminal without key releases sends a held key as many keys: what comes
/// this many frames after the one before it is still the same press.
const HELD = 8;

/// The name a save dialog opens with (XXXV.2).
pub const Name = union(enum) {
    /// somebody chose it: a file's, an instrument's
    own: []const u8,
    /// DUET made it up: a suggestion, and the first letter replaces it
    made: []const u8,

    pub const UNTITLED: Name = .{ .made = "untitled" };

    /// The name of the file at `path`; a song without one is "untitled".
    pub fn ofFile(path: ?[]const u8) Name {
        return if (path) |p| .{ .own = std.fs.path.stem(p) } else UNTITLED;
    }
};

pub const FileDialog = struct {
    gpa: std.mem.Allocator,
    open: bool = false,
    ctx: Context = .any,
    /// THE FILE MODE the session was in when this dialog opened (s46).
    /// It narrows the listing to what this session can actually take —
    /// see `exts()`. Carried on the dialog rather than read per frame
    /// because the FIRST listing happens at open time, before any key.
    mode: hud.FileMode = .zon,
    /// ... and WHICH SYNTH FAMILIES it had an instance of (s107). The
    /// mode alone cannot answer the patch question: every duet saves a
    /// bank, but only an ARMED family has a rack section to land one
    /// in — so a duet with nothing armed is not offered a `.zon` here
    /// at all. Carried beside the mode for the same reason, and taken
    /// at the same moment (a dialog cannot arm a slot).
    arms: hud.Arms = .{},

    dir_buf: [std.fs.max_path_bytes]u8 = undefined,
    dir_len: usize = 0,
    query_buf: [QUERY_MAX]u8 = undefined,
    query_len: usize = 0,

    entries: std.ArrayList(Entry) = .{},
    matches: std.ArrayList(u32) = .{}, // indices into entries, ranked
    /// How many files fit what is typed and are not on the list.
    left_out: usize = 0,
    sel: usize = 0,
    scroll: usize = 0,
    scan_err: bool = false,

    drop_open: bool = false, // favorites dropdown
    drop_sel: usize = 0,

    // SAVE MODE (M9): the query line becomes the FILENAME input —
    // ENTER saves dir/<name>.zon (+ what goes beside it: `files`), an
    // existing one arms a second-ENTER overwrite confirm. Digit
    // favorite-jumps are disabled (names may start with digits);
    // with no name yet, ENTER on a listed file adopts its stem.
    save_mode: bool = false,
    /// The name is a suggestion still (`Name.made`): BKSP or an arrow keeps it
    /// for editing.
    suggested: bool = false,
    /// The cursor was moved into the list, and ENTER opens the folder it is on.
    /// Until then ENTER is the name's, whatever folder the name matches.
    in_list: bool = false,
    /// The frame of the last BKSP.
    bksp_at: ?u64 = null,
    overwrite_armed: bool = false,
    /// What that ENTER will write over, by name.
    warn_buf: [96]u8 = undefined,
    warn_len: usize = 0,
    /// XXXIV.2 IMPORT ALL: the picked tune is taken whole, no picker
    /// after it. It rides the dialog and dies with it — every way of
    /// opening one starts it over.
    whole: bool = false,
    /// Which of the SW family's four names a `.swm`-context save
    /// appends (X.7, s59). `openForSave` sets it; it is never guessed
    /// from the context, because a 4SID module saved as `.swm` is a
    /// file whose NAME lies about what is inside it.
    swm_ext: []const u8 = ".swm",
    /// ... and a project save of a co-play writes that module as well.
    with_module: bool = false,
    /// SAVE AS DUET: a project around a lone file, a module without an `.it`
    /// (XXXIV.2h) or an `.it` without a module (XXXIV.5d); `swm_ext` is its
    /// extension, whichever it is.
    lone: bool = false,
    /// ... and where that module lives now: a save into the song's own file is
    /// no overwrite (one that something else has changed is main.zig's to ask)
    own_module: ?[]const u8 = null,

    picked_buf: [std.fs.max_path_bytes]u8 = undefined,
    picked_len: usize = 0,

    pub fn deinit(self: *FileDialog) void {
        self.clearEntries();
        self.entries.deinit(self.gpa);
        self.matches.deinit(self.gpa);
    }

    fn clearEntries(self: *FileDialog) void {
        for (self.entries.items) |e| self.gpa.free(e.name);
        self.entries.clearRetainingCapacity();
        self.matches.clearRetainingCapacity();
    }

    pub fn dir(self: *const FileDialog) []const u8 {
        return self.dir_buf[0..self.dir_len];
    }
    pub fn query(self: *const FileDialog) []const u8 {
        return self.query_buf[0..self.query_len];
    }
    pub fn pickedPath(self: *const FileDialog) []const u8 {
        return self.picked_buf[0..self.picked_len];
    }

    /// Open the dialog for a context, in the folder `config.dialogDir`
    /// picks: the one that context remembers, if it is there. `mode` is the
    /// session's FILE MODE — it narrows the listing (s46), and it is a
    /// PARAMETER rather than a setter so no future open road can forget
    /// it (the compiler asks).
    pub fn openFor(self: *FileDialog, ctx: Context, mode: hud.FileMode, arms: hud.Arms, cfg: *const config.Config) void {
        var cwd: [std.fs.max_path_bytes]u8 = undefined;
        var home: [std.fs.max_path_bytes]u8 = undefined;
        const at = std.process.getCwd(&cwd) catch null;
        // the very first OPEN of a DUET that the Finder has started: the songs it came with
        if (ctx == .any and config.opens(cfg.lastDir(ctx)) == null and at != null and std.mem.eql(u8, at.?, "/"))
            if (place.songsDir(&home)) |d| return self.openSongs(mode, arms, d);
        self.openAt(ctx, mode, arms, config.dialogDir(cfg.lastDir(ctx), at, config.homeDir(&home)));
    }

    /// OPEN over the songs DUET came with, the cursor on the first project: ENTER opens it.
    pub fn openSongs(self: *FileDialog, mode: hud.FileMode, arms: hud.Arms, dir_path: []const u8) void {
        self.openAt(.any, mode, arms, dir_path);
        for (self.matches.items, 0..) |ei, i| {
            const e = &self.entries.items[ei];
            if (e.is_dir or !std.ascii.endsWithIgnoreCase(e.name, ".zon")) continue;
            self.sel = i;
            return;
        }
    }

    /// Another folder for a dialog that is open; what is typed stays.
    pub fn goTo(self: *FileDialog, dir_path: []const u8) void {
        self.setDir(dir_path);
        self.rescan(null);
    }

    /// IMPORT ALL's: a SID-Wizard tune, whatever else this session could
    /// take parts from.
    pub fn openForWhole(self: *FileDialog, cfg: *const config.Config) void {
        self.openFor(.import, .swm, .{}, cfg);
        self.whole = true;
    }

    /// Open pinned to a directory (dump-screen verification, tests).
    pub fn openAt(self: *FileDialog, ctx: Context, mode: hud.FileMode, arms: hud.Arms, dir_path: []const u8) void {
        self.ctx = ctx;
        self.mode = mode;
        self.arms = arms;
        self.open = true;
        self.drop_open = false;
        self.save_mode = false;
        self.overwrite_armed = false;
        self.whole = false;
        self.lone = false;
        self.own_module = null;
        self.bksp_at = null;
        self.noName();
        self.setDir(dir_path);
        self.rescan(null);
    }

    /// Open in SAVE mode with a pre-filled name (editable; doubles as
    /// the list filter, so an existing same-named file shows up).
    /// `swm_ext` is the SW family's fourth name (X.7, s59): a `.swm`
    /// save means "a SID-Wizard module", and WHICH of the four it is
    /// comes from the module (or from the rig that will export it) —
    /// never from the context enum, which cannot tell a `.sws` from a
    /// `.swm`. A `.project` save passes the module that goes beside the
    /// `.zon`; whoever writes none passes null.
    pub fn openForSave(
        self: *FileDialog,
        ctx: Context,
        mode: hud.FileMode,
        cfg: *const config.Config,
        name: Name,
        swm_ext: ?[]const u8,
    ) void {
        // a SAVE never narrows (`exts()` short-circuits on save_mode),
        // so the arms are nothing this road has to know
        var cwd: [std.fs.max_path_bytes]u8 = undefined;
        var home: [std.fs.max_path_bytes]u8 = undefined;
        self.openAt(ctx, mode, .{}, config.saveDir(cfg.lastDir(ctx), std.process.getCwd(&cwd) catch null, config.homeDir(&home)));
        self.swm_ext = swm_ext orelse ".swm";
        self.with_module = ctx == .project and swm_ext != null;
        self.save_mode = true;
        // openAt listed with save_mode still false, and the mode
        // narrowing (s46) applies only to LOADS — so the listing has to
        // be taken again now that this dialog knows it is a save
        self.rescan(null);
        self.fill(name, "");
    }

    /// `name` and `tail` into the name line, cut where the name does not fit.
    fn fill(self: *FileDialog, name: Name, tail: []const u8) void {
        const text = switch (name) {
            inline else => |t| t,
        };
        const room = QUERY_MAX - tail.len;
        var n = @min(text.len, room);
        // cut between two characters: half of one is no name for a file
        while (n > 0 and n < text.len and text[n] & 0xC0 == 0x80) n -= 1;
        std.mem.copyForwards(u8, self.query_buf[0..n], text[0..n]);
        @memcpy(self.query_buf[n..][0..tail.len], tail);
        self.query_len = n + tail.len;
        self.suggested = name == .made;
        self.refilter();
    }

    /// ANOTHER NAME: the one that stands here, with `tail` behind it, as a
    /// suggestion.
    pub fn offerTail(self: *FileDialog, tail: []const u8) void {
        const q = self.query();
        const ext = self.saveExt();
        const stem = if (std.ascii.endsWithIgnoreCase(q, ext)) q[0 .. q.len - ext.len] else q;
        self.overwrite_armed = false;
        self.fill(.{ .made = stem }, tail);
    }

    fn noName(self: *FileDialog) void {
        self.query_len = 0;
        self.suggested = false;
    }

    /// SAVE AS DUET: the project around a lone module or `.it`, which lives in
    /// `own_module` (null = in no file yet).
    pub fn openForSaveDuet(
        self: *FileDialog,
        mode: hud.FileMode,
        cfg: *const config.Config,
        name: Name,
        swm_ext: []const u8,
        own_module: ?[]const u8,
    ) void {
        self.openForSave(.project, mode, cfg, name, swm_ext);
        self.lone = true;
        self.own_module = own_module;
    }

    /// XXXI THE WAV SHEET's write: SAVE mode pinned to a folder (the one
    /// a sheet was last written to, else the project's — the caller
    /// picks), the name typed in. A `.wav` save lists `.wav`s only.
    pub fn openForSaveIn(
        self: *FileDialog,
        ctx: Context,
        mode: hud.FileMode,
        name: Name,
        dir_path: []const u8,
    ) void {
        self.openAt(ctx, mode, .{}, dir_path);
        self.swm_ext = ".swm";
        self.with_module = false;
        self.save_mode = true;
        self.rescan(null); // openAt listed as a LOAD (see openForSave)
        self.fill(name, "");
    }

    /// The suffix a save in this context appends. Pure, so the rule can
    /// be asked without a filesystem — and ONE place spells it, which is
    /// what keeps the SW family's four names (X.7) from being decided
    /// twice. `.swm` reads the module's own; everything else is fixed.
    pub fn saveExt(self: *const FileDialog) []const u8 {
        return switch (self.ctx) {
            .swm => self.swm_ext, // .swm/.sws/.swt/.swq — the file's own
            .swi => ".swi", // the SWI editor's save (session 15)
            .module => ".it", // [IT] mode's bare save (s42)
            .wav => ".wav", // XXXI THE WAV SHEET
            .sid => ".sid",
            else => ".zon",
        };
    }

    /// Every file a save in this context writes, by extension: a project is
    /// its `.zon`, its `.it` and a co-play's module (or that module alone), and
    /// a module has its chip file (`chip` holds that one's name).
    fn files(self: *const FileDialog, buf: *[4][]const u8, chip: *[16]u8) []const []const u8 {
        const of = std.fmt.bufPrint(chip, "{s}" ++ chipfile.EXT, .{self.swm_ext}) catch unreachable;
        if (self.ctx == .swm) {
            buf[0..2].* = .{ self.swm_ext, of };
            return buf[0..2];
        }
        if (self.lone) {
            buf[0..3].* = .{ self.saveExt(), self.swm_ext, of };
            // an `.it` has no chip file
            return buf[0..if (std.mem.eql(u8, self.swm_ext, ".it")) 2 else 3];
        }
        buf.* = .{ self.saveExt(), ".it", self.swm_ext, of };
        return buf[0..if (self.ctx != .project) 1 else if (self.with_module) 4 else 2];
    }

    /// Those of `files` that a save as `stem` would write over: the song's own
    /// module is not one of them.
    fn taken(self: *const FileDialog, stem: []const u8, buf: *[4][]const u8, chip: *[16]u8) []const []const u8 {
        var n: usize = 0;
        for (self.files(buf, chip)) |x| {
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const path = std.fmt.bufPrint(&pb, "{s}{s}", .{ stem, x }) catch continue;
            std.fs.cwd().access(path, .{}) catch continue;
            if (std.mem.endsWith(u8, x, chipfile.EXT) and !chipfile.lies(path)) continue;
            if (self.own_module) |own| if (std.mem.startsWith(u8, x, self.swm_ext)) {
                var ob: [std.fs.max_path_bytes]u8 = undefined;
                const mine = std.fmt.bufPrint(&ob, "{s}{s}", .{ own, x[self.swm_ext.len..] }) catch continue;
                if (seenm.same(path, mine)) continue;
            };
            buf[n] = x; // (never ahead of the one being read)
            n += 1;
        }
        return buf[0..n];
    }

    pub fn close(self: *FileDialog) void {
        self.open = false;
        self.drop_open = false;
    }

    fn setDir(self: *FileDialog, path: []const u8) void {
        const n = @min(path.len, self.dir_buf.len);
        // (self-copy safe: `path` may be dir_buf's own)
        std.mem.copyForwards(u8, self.dir_buf[0..n], path[0..n]);
        self.dir_len = n;
    }

    /// The extensions this context lists (lowercase, with dot).
    ///
    /// **THE MODE STRIPS WHAT IT WOULD REFUSE** (m64, s46). Every list
    /// below that IMPORTS INTO the session narrows by THE FILE MODE,
    /// because the two facts `insimport.refusal` states hold on every
    /// road in: a SID instrument needs somewhere SID instruments live
    /// ([IT] has none) and a sample needs an `.it` to live in ([SWM]
    /// has none) — and `applyOpen` already refuses both by name. A
    /// file the ENTER key can only say no to is not worth a row.
    ///
    /// What is NEVER stripped: a `.zon`/`.it`/`.swm` in the `.any`
    /// context REPLACES the session rather than landing in it (the
    /// either/or road), and SAVE mode lists for overwrite awareness,
    /// which is not a load at all.
    fn exts(self: *const FileDialog) []const []const u8 {
        const m: hud.FileMode = if (self.save_mode) .zon else self.mode;
        return switch (self.ctx) {
            // all four SW module extensions: .swm/.sws/.swt/.swq are
            // one container, the magic's fourth byte carries the count
            .any => switch (m) {
                .it => &.{ ".zon", ".it", ".swm", ".sws", ".swt", ".swq", ".wav" },
                .swm => &.{ ".zon", ".it", ".swm", ".sws", ".swt", ".swq", ".swi" },
                else => &.{ ".zon", ".it", ".swm", ".sws", ".swt", ".swq", ".swi", ".wav" },
            },
            .project => &.{".zon"},
            .module => &.{".it"},
            .wav => &.{".wav"}, // XXXI: a sheet lands beside other wavs
            .sid => &.{".sid"},
            .swm => &.{ ".swm", ".sws", ".swt", ".swq" },
            .swi => switch (m) { // the instrument-picker context
                .it => &.{".wav"}, // no SID instrument can land here
                .swm => &.{".swi"}, // ... and no sample can
                else => &.{ ".swi", ".wav" },
            },
            // THE IMPORT (s45, V.3): the four SW containers read for
            // their instrument bank, and an .it read for its samples —
            // instead of either being loaded as the song. THE SOURCE
            // FILE PICKS THE KIND, so one context lists both — and the
            // mode leaves only the kind it has a home for.
            .import => switch (m) {
                .it => &.{".it"}, // samples only
                .swm => &.{ ".swm", ".sws", ".swt", ".swq" }, // instruments only
                // s107: a `.zon` is a PATCH source, and it is listed
                // only where a patch can actually land — the [DUET]
                // shape AND an armed DUST/DUSK slot (m64's ruling: no
                // instance, no import). Co-play has no synth banks at
                // all, so its list stands as it was.
                .zon => if (self.arms.any())
                    &.{ ".swm", ".sws", ".swt", ".swq", ".it", ".zon" }
                else
                    &.{ ".swm", ".sws", ".swt", ".swq", ".it" },
                .co => &.{ ".swm", ".sws", ".swt", ".swq", ".it" },
            },
        };
    }

    /// The extension list as the title shows it: `.swm .sws .it`.
    /// GENERATED from `exts()` so the two can never drift — the whole
    /// point of the narrowing is that the header tells you it happened.
    fn extList(self: *const FileDialog, buf: []u8) []const u8 {
        var n: usize = 0;
        for (self.exts()) |e| {
            const need = e.len + @as(usize, if (n == 0) 0 else 1);
            if (n + need > buf.len) break;
            if (n > 0) {
                buf[n] = ' ';
                n += 1;
            }
            @memcpy(buf[n..][0..e.len], e);
            n += e.len;
        }
        return buf[0..n];
    }

    fn wantFile(self: *const FileDialog, name: []const u8) bool {
        for (self.exts()) |e| {
            if (name.len > e.len and
                std.ascii.endsWithIgnoreCase(name, e)) return true;
        }
        return false;
    }

    /// Re-list the current directory: subdirs + matching files, dirs
    /// first, case-insensitive alpha. `reselect` picks that name after
    /// the scan (used to land on the dir we just came out of).
    fn rescan(self: *FileDialog, reselect: ?[]const u8) void {
        var sel_name_buf: [NAME_MAX]u8 = undefined;
        var sel_name: ?[]const u8 = null;
        if (reselect) |r| {
            const n = @min(r.len, sel_name_buf.len);
            @memcpy(sel_name_buf[0..n], r[0..n]);
            sel_name = sel_name_buf[0..n];
        }

        self.clearEntries();
        self.scan_err = false;
        self.sel = 0;
        self.scroll = 0;

        var d = std.fs.cwd().openDir(self.dir(), .{ .iterate = true }) catch {
            self.scan_err = true;
            return;
        };
        defer d.close();

        if (!std.mem.eql(u8, self.dir(), "/")) {
            const up = self.gpa.dupe(u8, "..") catch return;
            self.entries.append(self.gpa, .{ .name = up, .is_dir = true, .size = 0 }) catch return;
        }

        var it = d.iterate();
        while (it.next() catch null) |e| {
            if (e.name.len == 0 or e.name[0] == '.') continue;
            var is_dir = e.kind == .directory;
            var size: u64 = 0;
            if (e.kind == .file or e.kind == .sym_link) {
                const stat = d.statFile(e.name) catch continue;
                is_dir = stat.kind == .directory;
                size = stat.size;
            } else if (!is_dir) continue;
            if (!is_dir and !self.wantFile(e.name)) continue;
            const name = self.gpa.dupe(u8, e.name) catch return;
            self.entries.append(self.gpa, .{
                .name = name,
                .is_dir = is_dir,
                .size = size,
            }) catch {
                self.gpa.free(name);
                return;
            };
        }

        std.mem.sort(Entry, self.entries.items, {}, entryLess);
        if (self.ctx == .any and !self.save_mode) self.findPairs();
        self.refilter();

        if (sel_name) |want| {
            for (self.matches.items, 0..) |ei, mi| {
                if (std.mem.eql(u8, self.entries.items[ei].name, want)) {
                    self.sel = mi;
                    break;
                }
            }
        }
    }

    /// Mark each project whose `.it` stands beside it, and that `.it`. Only a
    /// `.zon` that has one there is read: a folder of modules costs nothing.
    fn findPairs(self: *FileDialog) void {
        const all = self.entries.items;
        for (all, 0..) |*z, i| {
            if (z.is_dir or !std.ascii.endsWithIgnoreCase(z.name, ".zon")) continue;
            const stem = z.name[0 .. z.name.len - "zon".len]; // with its dot
            // behind it stand the files that begin as it does (`nameLess`)
            for (all[i + 1 ..]) |*e| {
                if (!std.ascii.startsWithIgnoreCase(e.name, stem)) break;
                if (!std.ascii.eqlIgnoreCase(e.name[stem.len..], "it")) continue;
                if (!self.plays(z.name, e.name)) continue;
                z.pair = .project;
                e.pair = .it;
            }
        }
    }

    /// Is `it` the song file that the project `zon` names, both in this folder?
    /// A project that DUET cannot read names none.
    fn plays(self: *const FileDialog, zon: []const u8, it: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const path = std.fs.path.join(a, &.{ self.dir(), zon }) catch return false;
        // (a link to a pipe is on the list, and reading one can wait for ever)
        if ((std.fs.cwd().statFile(path) catch return false).kind != .file) return false;
        const bytes = std.fs.cwd().readFileAlloc(a, path, 1 << 20) catch return false;
        const p = duet.project.parse(a, bytes, null) catch return false;
        const ref = p.it orelse return false;
        if (std.mem.eql(u8, ref, it)) return true;
        // `./a.it`, a whole path, a link: the disk knows
        const there = if (std.fs.path.isAbsolute(ref)) ref else std.fs.path.join(a, &.{ self.dir(), ref }) catch return false;
        return seenm.same(there, std.fs.path.join(a, &.{ self.dir(), it }) catch return false);
    }

    /// `.it` anywhere in what is typed: every file is on the list.
    fn showsAll(self: *const FileDialog) bool {
        return std.ascii.indexOfIgnoreCase(self.query(), ".it") != null;
    }

    fn entryLess(_: void, a: Entry, b: Entry) bool {
        if (a.is_dir != b.is_dir) return a.is_dir; // dirs first ('..' sorts up)
        // nothing is less than itself: the sort runs off the list's end if
        // `..` says so when it is compared with its own copy (s183d, a crash)
        if (a.is_dir and std.mem.eql(u8, a.name, "..")) return !std.mem.eql(u8, b.name, "..");
        if (b.is_dir and std.mem.eql(u8, b.name, "..")) return false;
        return nameLess(a, b);
    }

    /// By name, and among files of ONE name the project first (XXXIV.5d): a
    /// `.zon` is the whole song, the `.it` beside it only its patterns. It
    /// sorts as its name without the letters behind the dot, so it stands
    /// before every `name.anything` and all else keeps its place.
    fn nameLess(a: Entry, b: Entry) bool {
        const Key = struct {
            fn of(e: Entry) []const u8 {
                if (e.is_dir or !std.ascii.endsWithIgnoreCase(e.name, ".zon")) return e.name;
                return e.name[0 .. e.name.len - "zon".len];
            }
        };
        return std.ascii.lessThanIgnoreCase(Key.of(a), Key.of(b));
    }

    /// Rebuild matches[] from the query: everything (query empty) or
    /// fuzzy-ranked hits, best first; stable by list order on ties. The light
    /// is on the first: it stood on a row of another list.
    fn refilter(self: *FileDialog) void {
        self.in_list = false; // another list: nobody has moved in it yet
        self.matches.clearRetainingCapacity();
        self.left_out = 0;
        const q = self.query();
        const every = self.showsAll();
        for (self.entries.items, 0..) |e, i| {
            if (e.pair == .it and !every) {
                if (fuzzyScore(e.name, q, null) != null) self.left_out += 1;
                continue;
            }
            if (q.len == 0) {
                self.matches.append(self.gpa, @intCast(i)) catch return;
                continue;
            }
            if (std.mem.eql(u8, e.name, "..")) continue; // typing = searching
            if (fuzzyScore(e.name, q, null) != null)
                self.matches.append(self.gpa, @intCast(i)) catch return;
        }
        if (q.len > 0) {
            const ctx_sort = SortCtx{ .dlg = self };
            std.mem.sort(u32, self.matches.items, ctx_sort, SortCtx.less);
        }
        self.sel = 0;
        self.scroll = 0;
    }

    const SortCtx = struct {
        dlg: *FileDialog,
        fn less(ctx: SortCtx, a: u32, b: u32) bool {
            const ea = ctx.dlg.entries.items[a];
            const eb = ctx.dlg.entries.items[b];
            const sa = fuzzyScore(ea.name, ctx.dlg.query(), null) orelse -1000;
            const sb = fuzzyScore(eb.name, ctx.dlg.query(), null) orelse -1000;
            if (sa != sb) return sa > sb;
            if (ea.is_dir != eb.is_dir) return ea.is_dir;
            // (a query that fits both files of one name scores the same on
            // both: past the dot they share no letter)
            return nameLess(ea, eb);
        }
    };

    fn selected(self: *const FileDialog) ?Entry {
        if (self.sel >= self.matches.items.len) return null;
        return self.entries.items[self.matches.items[self.sel]];
    }

    /// dir/name into picked_buf — what pickedPath() hands the caller for
    /// both verbs (ENTER opens it, SPACE auditions it).
    fn fillPicked(self: *FileDialog, name: []const u8) bool {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const joined = if (std.mem.eql(u8, self.dir(), "/"))
            std.fmt.bufPrint(&buf, "/{s}", .{name}) catch return false
        else
            std.fmt.bufPrint(&buf, "{s}/{s}", .{ self.dir(), name }) catch return false;
        @memcpy(self.picked_buf[0..joined.len], joined);
        self.picked_len = joined.len;
        return true;
    }

    /// The IT note an audition plays: C at the shared jam octave (the
    /// piano's own mapping — 'z' would play exactly this).
    pub fn auditionNote(st: *const hud.State) u8 {
        return patedit.pianoNote(st.jam_octave, 0);
    }

    fn descend(self: *FileDialog, name: []const u8) void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const joined = if (std.mem.eql(u8, self.dir(), "/"))
            std.fmt.bufPrint(&buf, "/{s}", .{name}) catch return
        else
            std.fmt.bufPrint(&buf, "{s}/{s}", .{ self.dir(), name }) catch return;
        self.setDir(joined);
        self.noName();
        self.rescan(null);
    }

    fn parent(self: *FileDialog) void {
        var from_buf: [NAME_MAX]u8 = undefined;
        const base = std.fs.path.basename(self.dir());
        const n = @min(base.len, from_buf.len);
        @memcpy(from_buf[0..n], base[0..n]);
        const up = std.fs.path.dirname(self.dir()) orelse return;
        self.setDir(if (up.len == 0) "/" else up);
        self.noName();
        self.rescan(from_buf[0..n]);
    }

    fn jumpFavorite(self: *FileDialog, slot: usize, cfg: *const config.Config, st: *hud.State) void {
        var buf: [32]u8 = undefined;
        const fav = cfg.favorite(slot) orelse {
            st.setStatus(std.fmt.bufPrint(&buf, "FAV {d}: EMPTY (tab, s sets)", .{slot + 1}) catch "FAV EMPTY");
            return;
        };
        self.setDir(fav);
        self.noName();
        self.rescan(null);
        st.setStatus(std.fmt.bufPrint(&buf, "FAV {d}", .{slot + 1}) catch "FAV");
    }

    /// One key while the dialog is open. Consumes everything; returns
    /// what happened so the caller can react to .picked / .closed.
    pub fn handleKey(
        self: *FileDialog,
        k: anytype,
        cfg: *config.Config,
        st: *hud.State,
    ) Action {
        if (k.event == .Release) return .none;
        // held keys repeat only where repeating is navigation
        if (k.event == .Repeat) switch (k.type) {
            .Up, .Down, .PageUp, .PageDown, .Backspace => {},
            else => return .none,
        };

        if (self.drop_open) return self.handleDropKey(k, cfg, st);

        // the overwrite confirm survives exactly one keypress: the
        // second ENTER (checked below via was_armed)
        const was_armed = self.overwrite_armed;
        self.overwrite_armed = false;

        if (self.save_mode) switch (k.type) {
            .Up, .Down, .PageUp, .PageDown, .Home, .End, .Left, .Right => {
                self.suggested = false; // an arrow keeps the name for editing
                if (self.intoList(k.type)) return .none;
            },
            else => {},
        };

        switch (k.type) {
            .Escape => {
                self.close();
                return .closed;
            },
            .Up => self.sel -|= 1,
            .Down => {
                if (self.sel + 1 < self.matches.items.len) self.sel += 1;
            },
            .PageUp => self.sel -|= self.listRows(),
            .PageDown => self.sel = @min(
                self.sel + self.listRows(),
                self.matches.items.len -| 1,
            ),
            .Home => self.sel = 0,
            .End => self.sel = self.matches.items.len -| 1,
            .Tab => {
                self.drop_open = true;
                self.drop_sel = 0;
            },
            // the audition octave: the jam piano's own, so leaving the
            // dialog keeps the pitch you just picked. A SAVE has no
            // audition (SPACE types, no OCT chip is drawn), so there the
            // pair moved the piano's octave behind the user's back (s157)
            .ShiftUp, .ShiftDown => if (!self.save_mode) {
                st.jam_octave = if (k.type == .ShiftUp)
                    @min(st.jam_octave + 1, 7)
                else
                    st.jam_octave -| 1;
                var nb: [3]u8 = undefined;
                var ob: [24]u8 = undefined;
                st.setStatus(std.fmt.bufPrint(&ob, "OCTAVE {d} ({s})", .{
                    st.jam_octave, itf.noteText(auditionNote(st), &nb),
                }) catch "OCTAVE");
            },
            .Backspace => {
                const held = k.event == .Repeat or (!st.kitty and
                    if (self.bksp_at) |at| st.frame_no -| at <= HELD else false);
                self.bksp_at = st.frame_no;
                self.suggested = false;
                if (self.query_len > 0) {
                    self.query_len -= 1;
                    self.refilter();
                } else if (!(self.save_mode and held)) self.parent();
            },
            .Left => {
                if (self.query_len == 0) self.parent();
            },
            .Right => {
                if (self.query_len == 0 and (self.in_list or !self.save_mode)) {
                    if (self.selected()) |e| {
                        if (e.is_dir and !std.mem.eql(u8, e.name, ".."))
                            self.descend(e.name);
                    }
                }
            },
            .Enter => {
                if (self.save_mode) {
                    if (self.query_len == 0 and !self.in_list) st.setStatus("SAVE: type a name first");
                    return self.saveEnter(cfg, was_armed);
                }
                const e = self.selected() orelse return .none;
                if (e.is_dir) {
                    if (std.mem.eql(u8, e.name, "..")) self.parent() else self.descend(e.name);
                    return .none;
                }
                if (!self.fillPicked(e.name)) return .none;
                cfg.setLastDir(self.ctx, self.dir());
                self.close();
                return .picked;
            },
            .Char => {
                if (k.sequence.len != 1) return .none;
                const ch = k.sequence[0];
                // SPACE = audition the highlighted file (the dialog stays
                // open and keeps no state — the caller plays it)
                if (!self.save_mode and ch == ' ') {
                    const e = self.selected() orelse return .none;
                    if (e.is_dir) return .none;
                    if (!self.fillPicked(e.name)) return .none;
                    return .audition;
                }
                if (!self.save_mode and ch >= '1' and ch <= '8' and self.query_len == 0) {
                    self.jumpFavorite(ch - '1', cfg, st);
                    return .none;
                }
                if (ch >= 32 and ch < 127 and (self.suggested or self.query_len < QUERY_MAX)) {
                    if (self.suggested) self.noName();
                    self.query_buf[self.query_len] = ch;
                    self.query_len += 1;
                    self.refilter();
                }
            },
            else => {},
        }
        self.followScroll();
        return .none;
    }

    /// SAVE: a key that moves the cursor, while it is still on the name. The
    /// first one steps into the list, on its first row (behind a `..`) or on the
    /// folder one has just come out of; UP on the first row steps back to the
    /// name. True = that was all the key did.
    fn intoList(self: *FileDialog, key: anytype) bool {
        if (key == .Left or key == .Right or self.matches.items.len == 0) return false;
        if (self.in_list) {
            if (key != .Up or self.sel > 0 or self.query_len == 0) return false;
            self.in_list = false;
            return true;
        }
        if (key == .Up and self.query_len > 0) return true; // nothing above the name
        self.in_list = true;
        if (key == .Down) {
            if (std.mem.eql(u8, self.selected().?.name, "..") and self.matches.items.len > 1) self.sel += 1;
            return true;
        }
        return key == .Up;
    }

    /// ENTER in save mode: save dir/<name>.<ext> — the extension
    /// follows the context (.zon for projects, .swm for the SID export) —
    /// arming a second-ENTER confirm when a file it would write exists. With
    /// the cursor in the list: open the folder it is on, or adopt a file's stem
    /// as the name when there is none yet.
    fn saveEnter(self: *FileDialog, cfg: *config.Config, was_armed: bool) Action {
        if (if (self.in_list) self.selected() else null) |e| {
            if (e.is_dir) {
                if (std.mem.eql(u8, e.name, "..")) self.parent() else self.descend(e.name);
                return .none;
            }
            if (self.query_len == 0) {
                // adopt the selected file's stem as the name
                self.fill(.{ .own = std.fs.path.stem(e.name) }, "");
                return .none;
            }
        }
        if (self.query_len == 0) return .none;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const name = self.query();
        const want_ext = self.saveExt();
        const ext = if (std.ascii.endsWithIgnoreCase(name, want_ext)) "" else want_ext;
        const joined = std.fmt.bufPrint(&buf, "{s}/{s}{s}", .{
            self.dir(), name, ext,
        }) catch return .none;
        if (!was_armed) {
            const stem = joined[0 .. joined.len - want_ext.len];
            var fbuf: [4][]const u8 = undefined;
            var cbuf: [16]u8 = undefined;
            const there = self.taken(stem, &fbuf, &cbuf);
            if (there.len > 0) {
                self.warn_len = overwrites(&self.warn_buf, std.fs.path.basename(stem), there).len;
                self.overwrite_armed = true;
                return .none;
            }
        }
        @memcpy(self.picked_buf[0..joined.len], joined);
        self.picked_len = joined.len;
        cfg.setLastDir(self.ctx, self.dir());
        self.close();
        return .picked;
    }

    fn handleDropKey(self: *FileDialog, k: anytype, cfg: *config.Config, st: *hud.State) Action {
        var buf: [96]u8 = undefined;
        switch (k.type) {
            .Escape, .Tab => self.drop_open = false,
            .Up => self.drop_sel -|= 1,
            .Down => {
                if (self.drop_sel + 1 < config.N_FAVS) self.drop_sel += 1;
            },
            .Enter => {
                self.drop_open = false;
                self.jumpFavorite(self.drop_sel, cfg, st);
            },
            .Char => {
                if (k.sequence.len != 1) return .none;
                const ch = k.sequence[0];
                switch (ch) {
                    '1'...'8' => {
                        self.drop_open = false;
                        self.jumpFavorite(ch - '1', cfg, st);
                    },
                    's' => {
                        cfg.setFavorite(self.drop_sel, self.dir());
                        st.setStatus(std.fmt.bufPrint(&buf, "FAV {d} = {s}", .{
                            self.drop_sel + 1, shortPath(self.dir(), 48, &buf2),
                        }) catch "FAV SET");
                    },
                    'x' => {
                        if (cfg.favorites[self.drop_sel]) |old| {
                            cfg.gpa.free(old);
                            cfg.favorites[self.drop_sel] = null;
                            cfg.save();
                            st.setStatus("FAV CLEARED");
                        }
                    },
                    else => {},
                }
            },
            else => {},
        }
        return .none;
    }

    // -------------------------------------------------------- geometry

    pub const Rect = struct { x0: usize, y0: usize, w: usize, h: usize };

    /// The popup rectangle in text cells (main.zig shades the pixel
    /// layer behind it with the same box).
    pub fn rect(cw: usize, ch: usize) Rect {
        const w: usize = @min(cw -| 8, 64);
        const h: usize = @min(ch -| 4, 20);
        return .{ .x0 = (cw - w) / 2, .y0 = (ch - h) / 2, .w = w, .h = h };
    }

    fn listRows(self: *const FileDialog) usize {
        _ = self;
        return 20 - 6; // rect() caps h at 20; recomputed per draw anyway
    }

    fn followScroll(self: *FileDialog) void {
        // final clamping happens in draw() where the real height is known
        if (self.sel < self.scroll) self.scroll = self.sel;
    }

    // ------------------------------------------------------------ draw

    var buf2: [96]u8 = undefined; // shortPath scratch for status lines

    pub fn draw(self: *FileDialog, c: *TextCanvas, st: *const hud.State) void {
        if (!self.open) return;
        const r = rect(c.w, c.h);
        if (r.w < 30 or r.h < 9) return;
        const x0 = r.x0;
        const y0 = r.y0;

        var tbuf: [96]u8 = undefined;
        const title = if (self.save_mode)
            // save mode's target follows the context (saveEnter picks
            // the same extension): the SWM verbs write one file, a
            // project writes its .zon + the .it sibling
            (switch (self.ctx) {
                // X.7: the SW row NAMES the file it will write — a 4SID
                // tune says `name.swq`, because that is what lands
                .swm => std.fmt.bufPrint(&tbuf, " SAVE SW MODULE: name{s} ", .{
                    self.saveExt(),
                }) catch " SAVE SW MODULE ",
                .swi => " SAVE INSTRUMENT: name.swi ",
                .module => " SAVE IT: name.it ", // [IT] mode's bare save (s42)
                .wav => " WRITE THE WAV SHEET: name.wav ", // XXXI
                .sid => " EXPORT .SID: name.sid ",
                else => if (self.lone)
                    std.fmt.bufPrint(&tbuf, " SAVE AS DUET: name.zon + name{s} ", .{self.swm_ext}) catch " SAVE AS DUET "
                else if (self.with_module)
                    std.fmt.bufPrint(&tbuf, " SAVE PROJECT: name.zon + name.it + name{s} ", .{self.swm_ext}) catch " SAVE PROJECT "
                else
                    " SAVE PROJECT: name.zon + name.it ",
            })
        else blk: {
            // the noun is the context's; the EXTENSIONS come from the
            // list itself, so a mode that narrowed it (s46) says so in
            // the header instead of leaving you hunting for a file the
            // dialog has quietly stopped showing
            var ebuf: [64]u8 = undefined;
            break :blk std.fmt.bufPrint(&tbuf, " OPEN: {s} ({s}) ", .{
                @as([]const u8, switch (self.ctx) {
                    .any => "FILE",
                    .project => "PROJECT",
                    .module => "IT MODULE",
                    .swm => "SW MODULE",
                    .swi => "INSTRUMENT",
                    // V.3: an .it is here to be read for SAMPLES, which
                    // is why the title says FROM and not the usual noun
                    .import => if (self.whole) "IMPORT ALL FROM" else "IMPORT FROM",
                    .wav => "WAV",
                    .sid => ".SID", // (never: nothing opens one)
                }),
                self.extList(&ebuf),
            }) catch " OPEN ";
        };
        widgets.frame(c, x0, y0, r.w, r.h, title);
        if (self.save_mode and self.overwrite_armed) {
            const warn = self.warn_buf[0..self.warn_len];
            if (warn.len + 4 < r.w)
                c.putStr(x0 + r.w - warn.len - 2, y0 + r.h - 1, warn, theme.cursor_fg, theme.cursor_bg);
        } else {
            var hbuf: [96]u8 = undefined;
            var nb: [3]u8 = undefined;
            const note = itf.noteText(auditionNote(st), &nb);
            const on_dir = self.in_list and if (self.selected()) |e| e.is_dir else false;
            const hint = if (self.save_mode and on_dir)
                " enter opens the folder  up/down  esc "
            else if (self.save_mode and self.suggested)
                " type another name  enter takes this one  bksp edit  esc "
            else if (self.save_mode)
                " type name  enter save  bksp edit  esc "
            else
                std.fmt.bufPrint(&hbuf, " spc play {s}  enter open  bksp up  1-8 fav  esc ", .{note}) catch
                    " enter open  bksp up  1-8 fav  esc ";
            // narrow popups get the short form rather than nothing
            const shown = if (hint.len + 4 < r.w)
                hint
            else if (self.save_mode)
                " enter save  esc "
            else
                " spc play  enter open  esc ";
            if (shown.len + 4 < r.w)
                c.putStr(x0 + r.w - shown.len - 2, y0 + r.h - 1, shown, theme.text_dim, theme.header_bg);
        }
        // second hint line, hanging under the frame: the audition octave
        // (m64 — the dialog should explain itself without the help popup)
        if (!self.save_mode) {
            const oct_hint = " shift+up/dn = audition octave ";
            const oy = y0 + r.h;
            if (oy + 1 < c.h) {
                var x = x0 + r.w - 2; // from the right, one beside the other
                for ([_][]const u8{ oct_hint, if (self.left_out > 0) " type .it for the .it files " else "" }) |hint| {
                    if (hint.len + 2 > x - x0) break;
                    x -= hint.len;
                    c.putStr(x, oy, hint, theme.text_dim, theme.header_bg);
                }
            }
        }

        // DIR row
        var pbuf: [96]u8 = undefined;
        c.putStr(x0 + 2, y0 + 1, "DIR", theme.text_dim, theme.bg);
        c.put(x0 + 6, y0 + 1, '\u{25BE}', theme.text_dim, theme.bg);
        const path_w = r.w -| (if (self.save_mode) @as(usize, 22) else 29);
        c.putStr(x0 + 8, y0 + 1, shortPath(self.dir(), path_w, &pbuf), theme.accent_hot, theme.bg);
        if (!self.save_mode) {
            // the octave the audition plays at — Shift+Up/Down nudge it
            var obuf: [8]u8 = undefined;
            c.putStr(x0 + r.w - 18, y0 + 1, "OCT", theme.text_dim, theme.bg);
            c.putStr(x0 + r.w - 14, y0 + 1, std.fmt.bufPrint(&obuf, "{d}", .{st.jam_octave}) catch "?", theme.accent, theme.bg);
        }
        c.putStr(x0 + r.w - 11, y0 + 1, "[tab favs]", theme.text_dim, theme.bg);

        // query row
        c.put(x0 + 2, y0 + 2, '\u{276F}', theme.accent, theme.bg);
        // (a suggestion looks marked: what is typed takes its place)
        c.putStr(x0 + 4, y0 + 2, self.query(), theme.text_bright, if (self.suggested) theme.mark_bg else theme.bg);
        if (st.blink_on)
            c.put(x0 + 4 + self.query_len, y0 + 2, '\u{2588}', theme.focus_bg, theme.bg);
        c.putRepeat(x0 + 1, y0 + 3, r.w - 2, '─', theme.dots, theme.bg);

        // list
        const list_y = y0 + 4;
        const list_h = r.h - 5 - 1; // rows between separator and bottom border
        const total = self.matches.items.len;
        if (self.sel >= total and total > 0) self.sel = total - 1;
        if (self.sel < self.scroll) self.scroll = self.sel;
        if (total > 0 and self.sel >= self.scroll + list_h)
            self.scroll = self.sel - list_h + 1;

        if (self.scan_err) {
            c.putStr(x0 + 3, list_y + 1, "cannot read this directory", theme.accent_hot, theme.bg);
        } else if (total == 0) {
            const msg = if (self.query_len > 0) "no matches" else "nothing to open here";
            c.putStr(x0 + 3, list_y + 1, msg, theme.text_dim, theme.bg);
        }

        var row: usize = 0;
        while (row < list_h and self.scroll + row < total) : (row += 1) {
            const mi = self.scroll + row;
            const e = self.entries.items[self.matches.items[mi]];
            const y = list_y + row;
            // SAVE: no bar in the list while ENTER is the name's
            const is_sel = mi == self.sel and (self.in_list or !self.save_mode);
            const row_bg = if (is_sel) theme.playhead_bg else theme.bg;
            if (is_sel) c.putRepeat(x0 + 1, y, r.w - 2, ' ', theme.text, row_bg);

            const name_x = x0 + 4;
            const name_w = r.w -| 12;
            if (e.is_dir) {
                c.put(x0 + 2, y, '\u{25B8}', theme.accent, row_bg);
                const shown = e.name[0..@min(e.name.len, name_w)];
                c.putStr(name_x, y, shown, if (is_sel) theme.text_bright else theme.accent, row_bg);
                if (e.name.len < name_w and !std.mem.eql(u8, e.name, ".."))
                    c.put(name_x + e.name.len, y, '/', theme.text_dim, row_bg);
            } else {
                const shown = e.name[0..@min(e.name.len, name_w)];
                c.putStr(name_x, y, shown, if (is_sel) theme.text_bright else theme.text, row_bg);
                // matched chars over the base color
                var pos: [QUERY_MAX]u8 = undefined;
                if (self.query_len > 0) {
                    if (fuzzyScore(e.name, self.query(), &pos)) |_| {
                        for (pos[0..self.query_len]) |p| {
                            if (p < shown.len)
                                c.put(name_x + p, y, shown[p], theme.accent_hot, row_bg);
                        }
                    }
                }
                extBadge(c, name_x, y, shown, row_bg, is_sel);
                var sbuf: [8]u8 = undefined;
                const hs = humanSize(e.size, &sbuf);
                c.putStr(x0 + r.w - 2 - hs.len, y, hs, theme.text_dim, row_bg);
                // ... and the file that is not on the list, where there is room
                const more = " + .it";
                if (e.pair == .project and !self.showsAll() and
                    name_x + e.name.len + more.len + 1 <= x0 + r.w - 2 - hs.len)
                    c.putStr(name_x + e.name.len, y, more, theme.text_dim, row_bg);
            }
        }
        widgets.scrollbar(c, x0 + r.w - 1, list_y, list_h, total, list_h, self.scroll);

        if (self.drop_open) self.drawDropdown(c, x0, y0, r.w);
    }

    /// Favorites dropdown under the DIR row: slot key, path (or empty
    /// hint); 's' stores the current dir, 'x' clears the slot.
    fn drawDropdown(self: *FileDialog, c: *TextCanvas, x0: usize, y0: usize, w: usize) void {
        const dw = w - 6;
        const dx = x0 + 3;
        const dy = y0 + 2;
        widgets.frame(c, dx, dy, dw, config.N_FAVS + 2, " FAVORITES ");
        const hint = " enter go  s set  x clear ";
        if (hint.len + 4 < dw)
            c.putStr(dx + dw - hint.len - 2, dy + config.N_FAVS + 1, hint, theme.text_dim, theme.header_bg);
        // (cfg isn't stored on self — the caller passes it to handleKey;
        // draw reads through the pending pointer set in drawWithCfg)
        var pbuf: [96]u8 = undefined;
        var i: usize = 0;
        while (i < config.N_FAVS) : (i += 1) {
            const y = dy + 1 + i;
            const is_sel = i == self.drop_sel;
            const bg = if (is_sel) theme.playhead_bg else theme.bg;
            if (is_sel) c.putRepeat(dx + 1, y, dw - 2, ' ', theme.text, bg);
            var kbuf: [4]u8 = undefined;
            const key = std.fmt.bufPrint(&kbuf, "{d}", .{i + 1}) catch "?";
            c.putStr(dx + 2, y, key, theme.sid_hdr, bg);
            const fav = if (draw_cfg) |cf| cf.favorite(i) else null;
            if (fav) |path| {
                c.putStr(dx + 5, y, shortPath(path, dw -| 8, &pbuf), if (is_sel) theme.text_bright else theme.text, bg);
            } else {
                c.put(dx + 5, y, '\u{2014}', theme.text_dim, bg);
            }
        }
    }

    /// draw() needs the config for the favorites dropdown; main sets it
    /// once per frame right before drawing (single-threaded UI).
    var draw_cfg: ?*const config.Config = null;
    pub fn setDrawConfig(cfg: *const config.Config) void {
        draw_cfg = cfg;
    }
};

// ------------------------------------------------------------- helpers

/// ` tune.zon + .it EXIST - ENTER overwrites `: the files that are there. The
/// name goes when the box (64 cells) has no room for it; it stands in the
/// line above anyway.
fn overwrites(buf: *[96]u8, stem: []const u8, there: []const []const u8) []const u8 {
    var xb: [32]u8 = undefined;
    var n: usize = 0;
    for (there, 0..) |x, i| {
        n += (std.fmt.bufPrint(xb[n..], "{s}{s}", .{ @as([]const u8, if (i > 0) " + " else ""), x }) catch break).len;
    }
    const verb: []const u8 = if (there.len == 1) "EXISTS" else "EXIST";
    const name = if (stem.len + n + verb.len + " - ENTER overwrites  ".len + 1 < 60) stem else "";
    return std.fmt.bufPrint(buf, " {s}{s} {s} - ENTER overwrites ", .{ name, xb[0..n], verb }) catch " EXISTS - ENTER overwrites ";
}

/// $HOME becomes '~'; long paths keep their TAIL ("…/deep/inside").
pub fn shortPath(path: []const u8, max: usize, buf: *[96]u8) []const u8 {
    var p = path;
    var pre: []const u8 = "";
    var hbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (config.homeDir(&hbuf)) |home| {
        if (home.len > 1 and std.mem.startsWith(u8, p, home)) {
            pre = "~";
            p = p[home.len..];
        }
    }
    const need = pre.len + p.len;
    const cap = @min(max, buf.len);
    if (need <= cap) {
        const s = std.fmt.bufPrint(buf, "{s}{s}", .{ pre, p }) catch return path;
        return s;
    }
    if (cap < 5) return "";
    const tail = p[p.len - (cap - 3) ..];
    const s = std.fmt.bufPrint(buf, "...{s}", .{tail}) catch return path;
    return s;
}

fn humanSize(n: u64, buf: *[8]u8) []const u8 {
    if (n < 10_000)
        return std.fmt.bufPrint(buf, "{d}", .{n}) catch "?";
    if (n < 10_000_000)
        return std.fmt.bufPrint(buf, "{d}k", .{n / 1000}) catch "?";
    return std.fmt.bufPrint(buf, "{d}M", .{n / 1_000_000}) catch "?";
}

/// Color the ".ext" tail with the file type's identity color.
fn extBadge(c: *TextCanvas, x: usize, y: usize, shown: []const u8, bg: theme.Rgb, is_sel: bool) void {
    const dot = std.mem.lastIndexOfScalar(u8, shown, '.') orelse return;
    const ext = shown[dot..];
    const col = if (std.ascii.eqlIgnoreCase(ext, ".zon"))
        theme.accent_pink
    else if (std.ascii.eqlIgnoreCase(ext, ".it"))
        theme.ins_col
    else if (std.ascii.eqlIgnoreCase(ext, ".swm") or std.ascii.eqlIgnoreCase(ext, ".sws") or
        std.ascii.eqlIgnoreCase(ext, ".swt") or std.ascii.eqlIgnoreCase(ext, ".swq") or
        std.ascii.eqlIgnoreCase(ext, ".sid"))
        theme.sid_hdr
    else if (std.ascii.eqlIgnoreCase(ext, ".swi"))
        theme.accent_hot
    else if (std.ascii.eqlIgnoreCase(ext, ".wav"))
        theme.vol_col
    else
        return;
    _ = is_sel;
    c.putStr(x + dot, y, ext, col, bg);
}

/// Case-insensitive subsequence match with ranking: consecutive runs
/// and word starts (after . _ - / or position 0) score up, scattered
/// matches score down. Returns null when `q` is not a subsequence.
/// `positions` (len >= q.len) receives the matched byte indices.
pub fn fuzzyScore(name: []const u8, q: []const u8, positions: ?*[QUERY_MAX]u8) ?i32 {
    if (q.len == 0 or q.len > QUERY_MAX) return 0;
    // what stands there in one piece comes before letters picked out of a
    // name: `dust` is dust-bass.zon, and not dusk-trance.zon
    if (std.ascii.indexOfIgnoreCase(name, q)) |at| {
        if (positions) |p| for (0..q.len) |i| {
            p[i] = @intCast(@min(at + i, 254));
        };
        const at_word = at == 0 or std.mem.indexOfScalar(u8, "._- /", name[at - 1]) != null;
        return 1000 + @as(i32, if (at_word) 100 else 0) - @as(i32, @intCast(@min(at, 99)));
    }
    var score: i32 = 0;
    var ni: usize = 0;
    var last_hit: isize = -2;
    for (q, 0..) |qc, qi| {
        const ql = std.ascii.toLower(qc);
        var found = false;
        while (ni < name.len) : (ni += 1) {
            if (std.ascii.toLower(name[ni]) != ql) continue;
            found = true;
            if (positions) |p| p[qi] = @intCast(@min(ni, 254));
            const at_start = ni == 0 or switch (name[ni - 1]) {
                '.', '_', '-', ' ', '/' => true,
                else => false,
            };
            if (at_start) score += 8;
            if (@as(isize, @intCast(ni)) == last_hit + 1) score += 5; // run
            score -= @intCast(@min(ni / 4, 8)); // late matches cost a bit
            last_hit = @intCast(ni);
            ni += 1;
            break;
        }
        if (!found) return null;
    }
    return score;
}

test "the list's order: `..` first, folders, then files, and nothing before itself" {
    const list = [_]Entry{
        .{ .name = @constCast(".."), .is_dir = true, .size = 0 },
        .{ .name = @constCast("a"), .is_dir = true, .size = 0 },
        .{ .name = @constCast("B"), .is_dir = true, .size = 0 },
        .{ .name = @constCast("..."), .is_dir = false, .size = 0 },
        .{ .name = @constCast("a.it"), .is_dir = false, .size = 0 },
    };
    for (list, 0..) |x, i| for (list, 0..) |y, k|
        try std.testing.expectEqual(i < k, FileDialog.entryLess({}, x, y));
}

test "XXXIV.5d: among files of one name the project stands first, with and without typing" {
    var d = FileDialog{ .gpa = std.testing.allocator };
    defer d.deinit();
    // (in no order, as a folder gives them; `a-b` sorts before `a.` as it did)
    for ([_][]const u8{ "a.zon", "a.swm", "dust-lead.zon", "A.it", "a.mix.it", "dust-bass.it", "a-b.it", "dust-bass.zon", "dust-lead.it", "B.IT", "b.ZON" }) |n|
        try d.entries.append(d.gpa, .{ .name = try d.gpa.dupe(u8, n), .is_dir = false, .size = 0 });
    try d.entries.append(d.gpa, .{ .name = try d.gpa.dupe(u8, "zz.zon"), .is_dir = true, .size = 0 });
    std.mem.sort(Entry, d.entries.items, {}, FileDialog.entryLess);
    const Want = struct { []const u8, []const []const u8 };
    for ([_]Want{
        .{ "", &.{ "zz.zon", "a-b.it", "a.zon", "A.it", "a.mix.it", "a.swm", "b.ZON", "B.IT", "dust-bass.zon", "dust-bass.it", "dust-lead.zon", "dust-lead.it" } },
        .{ "dust-", &.{ "dust-bass.zon", "dust-bass.it", "dust-lead.zon", "dust-lead.it" } },
        .{ "dust-l", &.{ "dust-lead.zon", "dust-lead.it" } },
        .{ "dust-lead.", &.{ "dust-lead.zon", "dust-lead.it" } },
        .{ "dust-lead.it", &.{"dust-lead.it"} }, // typed out, it is the `.it`
    }) |w| {
        @memcpy(d.query_buf[0..w[0].len], w[0]);
        d.query_len = w[0].len;
        d.refilter();
        try std.testing.expectEqual(w[1].len, d.matches.items.len);
        for (w[1], d.matches.items) |want, i| try std.testing.expectEqualStrings(want, d.entries.items[i].name);
    }
    // an order at all: nothing before itself, and no two before each other
    for (d.entries.items) |x| for (d.entries.items) |y|
        try std.testing.expect(!(FileDialog.entryLess({}, x, y) and FileDialog.entryLess({}, y, x)));
}

test "OPEN shows one line a song: an .it its project plays is left out, and `.it` typed shows it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &rb);
    var whole: [std.fs.max_path_bytes + 32]u8 = undefined;
    for ([_][2][]const u8{
        .{ "a.zon", ".{ .it = \"a.it\" }" },
        .{ "a.mix.zon", ".{ .it = \"a.it\" }" }, // no name of its own: a.it is a's
        .{ "b.ZON", ".{ .it = \"./b.it\", .swm = \"b.swm\" }" },
        .{ "c.zon", ".{ .it = \"a.it\" }" }, // it names another file
        .{ "d.zon", ".{ .it = \"d.it\", " }, // it cannot be read
        .{ "e.zon", ".{ .version = 9999, .it = \"e.it\" }" }, // a newer DUET's
        .{ "f.zon", ".{ .swm = \"f.swm\" }" },
        .{ "g.zon", ".{ .it = \"g.it\" }" }, // its .it is gone
        .{ "h.zon", ".{ .it = \"sub/h.it\" }" }, // another folder's, of the same name
        .{ "i.zon", try std.fmt.bufPrint(&whole, ".{{ .it = \"{s}/i.it\" }}", .{root}) },
    }) |f| try tmp.dir.writeFile(.{ .sub_path = f[0], .data = f[1] });
    try tmp.dir.makeDir("sub");
    for ([_][]const u8{ "a.it", "b.it", "b.swm", "c.it", "d.it", "e.it", "f.it", "f.swm", "h.it", "sub/h.it", "i.it", "lone.it" }) |f|
        try tmp.dir.writeFile(.{ .sub_path = f, .data = "x" });

    var d = FileDialog{ .gpa = std.testing.allocator };
    defer d.deinit();
    const Say = struct {
        fn list(dlg: *FileDialog, typed: []const u8, left_out: usize, want: []const []const u8) !void {
            @memcpy(dlg.query_buf[0..typed.len], typed);
            dlg.query_len = typed.len;
            dlg.refilter();
            try std.testing.expectEqual(left_out, dlg.left_out);
            try std.testing.expectEqual(want.len, dlg.matches.items.len);
            for (want, dlg.matches.items) |w, i| try std.testing.expectEqualStrings(w, dlg.entries.items[i].name);
        }
        fn row(dlg: *FileDialog, name: []const u8) !Entry.Pair {
            for (dlg.entries.items) |e| if (std.mem.eql(u8, e.name, name)) return e.pair;
            return error.NoSuchRow;
        }
    };
    d.openAt(.any, .zon, .{}, root);
    try Say.list(&d, "", 3, &.{
        "..",    "sub",   "a.zon", "a.mix.zon", "b.ZON", "b.swm", "c.zon", "c.it", "d.zon",
        "d.it",  "e.zon", "e.it",  "f.zon",     "f.it",  "f.swm", "g.zon", "h.zon", "h.it",
        "i.zon", "lone.it",
    });
    for ([_][]const u8{ "a.zon", "b.ZON", "i.zon" }) |z| try std.testing.expectEqual(.project, try Say.row(&d, z));
    for ([_][]const u8{ "a.mix.zon", "c.zon", "d.zon", "e.zon", "f.zon", "g.zon", "h.zon", "lone.it" }) |f|
        try std.testing.expectEqual(.none, try Say.row(&d, f));
    try Say.list(&d, "b", 1, &.{ "b.ZON", "b.swm", "sub" });
    try Say.list(&d, "b.", 1, &.{ "b.ZON", "b.swm" });
    try Say.list(&d, "b.IT", 0, &.{"b.it"});
    try Say.list(&d, "c", 0, &.{ "c.zon", "c.it" });
    try Say.list(&d, ".it", 0, &.{ "a.it", "b.it", "c.it", "d.it", "e.it", "f.it", "h.it", "i.it", "lone.it" });

    // every other dialog lists what it did
    d.openAt(.module, .zon, .{}, root);
    try Say.list(&d, "a", 0, &.{"a.it"});
    d.openAt(.import, .zon, .{ .dust = true }, root);
    try Say.list(&d, "a.", 0, &.{ "a.zon", "a.it", "a.mix.zon" });
    d.openForSaveIn(.any, .zon, .{ .own = "a." }, root);
    try Say.list(&d, "a.", 0, &.{ "a.zon", "a.it", "a.mix.zon" });
}

fn says(c: *const TextCanvas, want: []const u8) !bool {
    const text = try c.dumpAlloc(std.testing.allocator);
    defer std.testing.allocator.free(text);
    return std.mem.indexOf(u8, text, want) != null;
}

test "the project's row says `+ .it` where it has room, and the line under the box how to see them" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &rb);
    // the box holds 60 columns: the name stands at 4, the size ends at 62
    const fits, const tight = .{ "f" ** 45, "t" ** 46 };
    inline for (.{ fits, tight }) |n| {
        try tmp.dir.writeFile(.{ .sub_path = n ++ ".zon", .data = ".{ .it = \"" ++ n ++ ".it\" }" });
        try tmp.dir.writeFile(.{ .sub_path = n ++ ".it", .data = "x" });
    }
    var d = FileDialog{ .gpa = std.testing.allocator };
    defer d.deinit();
    d.openAt(.any, .zon, .{}, root);
    var c = try TextCanvas.init(std.testing.allocator, 80, 24);
    defer c.deinit();
    const st = hud.State{};
    const hint = "type .it for the .it files  shift+up/dn = audition octave";
    d.draw(&c, &st);
    try std.testing.expect(try says(&c, fits ++ ".zon + .it 61"));
    try std.testing.expect(try says(&c, tight ++ ".zon      62"));
    try std.testing.expect(try says(&c, hint));
    c.clear();
    @memcpy(d.query_buf[0..3], ".it");
    d.query_len = 3;
    d.refilter();
    d.draw(&c, &st);
    try std.testing.expect(try says(&c, tight ++ ".it"));
    try std.testing.expect(!try says(&c, "+ .it") and !try says(&c, "type .it") and try says(&c, "shift+up/dn"));
}

test "fuzzy: letters in one piece come before letters picked out of a name" {
    var pos: [QUERY_MAX]u8 = undefined;
    const Score = struct {
        fn of(name: []const u8, q: []const u8) i32 {
            return fuzzyScore(name, q, null).?;
        }
    };
    try std.testing.expect(Score.of("dust-bass.zon", "dust") > Score.of("dusk-trance.zon", "dust"));
    try std.testing.expect(Score.of("my-dust.zon", "dust") > Score.of("dusk-trance.zon", "dust"));
    // at the front, then at the start of a word, then inside one
    try std.testing.expect(Score.of("dust.zon", "DUST") > Score.of("my-dust.zon", "DUST"));
    try std.testing.expect(Score.of("my-dust.zon", "dust") > Score.of("adust.zon", "dust"));
    // and the letters that are lit are those
    _ = fuzzyScore("d-dust.zon", "dust", &pos);
    try std.testing.expectEqualSlices(u8, &.{ 2, 3, 4, 5 }, pos[0..4]);
    // a name longer than the highlight can count is still found
    try std.testing.expect(fuzzyScore("x" ** 300 ++ "dust", "dust", &pos) != null);
}

test "fuzzy: subsequence + ranking basics" {
    // matches and misses
    try std.testing.expect(fuzzyScore("congabeat.it", "cbt", null) != null);
    try std.testing.expect(fuzzyScore("congabeat.it", "xq", null) == null);
    // word starts beat scattered hits
    const a = fuzzyScore("bass-funkfil.swi", "bf", null).?;
    const b = fuzzyScore("aabaaafaaa.swi", "bf", null).?;
    try std.testing.expect(a > b);
    // empty query matches everything
    try std.testing.expect(fuzzyScore("anything", "", null) != null);
}

test "THE MODE STRIPS WHAT IT WOULD REFUSE from the listing (s46)" {
    // the dialog is drawn/scanned state, but exts() is pure over
    // (ctx, mode, save_mode) — which is exactly what this pins
    var d = FileDialog{ .gpa = std.testing.allocator };
    const H = struct {
        fn lists(dlg: *const FileDialog, e: []const u8) bool {
            for (dlg.exts()) |x| if (std.mem.eql(u8, x, e)) return true;
            return false;
        }
    };

    // IMPORT: the source picks the kind, the mode picks which kinds
    d.ctx = .import;
    d.mode = .zon;
    try std.testing.expect(H.lists(&d, ".it") and H.lists(&d, ".swm"));
    d.mode = .co;
    try std.testing.expect(H.lists(&d, ".it") and H.lists(&d, ".swm"));
    d.mode = .it; // no SID instrument can land: samples only
    try std.testing.expect(H.lists(&d, ".it") and !H.lists(&d, ".swm") and !H.lists(&d, ".swq"));
    d.mode = .swm; // no .it to hold samples: instruments only
    try std.testing.expect(!H.lists(&d, ".it") and H.lists(&d, ".swm") and H.lists(&d, ".swq"));

    // the instrument LOAD context follows the same two facts
    d.ctx = .swi;
    d.mode = .it;
    try std.testing.expect(H.lists(&d, ".wav") and !H.lists(&d, ".swi"));
    d.mode = .swm;
    try std.testing.expect(!H.lists(&d, ".wav") and H.lists(&d, ".swi"));
    d.mode = .zon;
    try std.testing.expect(H.lists(&d, ".wav") and H.lists(&d, ".swi"));

    // 'o' OPEN: the SONG formats always list — they REPLACE the
    // session rather than landing in it (the either/or road)
    d.ctx = .any;
    d.mode = .it;
    try std.testing.expect(H.lists(&d, ".it") and H.lists(&d, ".swm") and H.lists(&d, ".zon"));
    try std.testing.expect(H.lists(&d, ".wav") and !H.lists(&d, ".swi"));
    d.mode = .swm;
    try std.testing.expect(H.lists(&d, ".it") and H.lists(&d, ".zon"));
    try std.testing.expect(!H.lists(&d, ".wav") and H.lists(&d, ".swi"));

    // ... and a SAVE is not a load: nothing is stripped there
    d.ctx = .swi;
    d.mode = .it;
    d.save_mode = true;
    try std.testing.expect(H.lists(&d, ".swi") and H.lists(&d, ".wav"));

    // the title's extension list is GENERATED from exts(), so it can
    // never claim something the listing no longer shows
    var buf: [64]u8 = undefined;
    d.save_mode = false;
    d.ctx = .import;
    d.mode = .it;
    try std.testing.expectEqualStrings(".it", d.extList(&buf));
    d.mode = .swm;
    try std.testing.expectEqualStrings(".swm .sws .swt .swq", d.extList(&buf));
    // a buffer too small stops at a whole extension, never mid-word
    var tiny: [8]u8 = undefined;
    try std.testing.expectEqualStrings(".swm", d.extList(&tiny));
}

// s157 — THE OCTAVE IS THE AUDITION'S. A load dialog's Shift+Up/Down
// nudge the octave SPACE auditions at; a save dialog has no audition,
// and the pair used to move the piano's octave there unseen.
test "save: Shift+Up/Down leave the jam octave alone" {
    var d = FileDialog{ .gpa = std.testing.allocator };
    defer d.deinit();
    var cfg = config.Config{ .gpa = std.testing.allocator };
    defer cfg.deinit();
    var st = hud.State{};
    const down = movy.input.Key{ .type = .ShiftDown, .sequence = "" };
    const up = movy.input.Key{ .type = .ShiftUp, .sequence = "" };

    d.save_mode = true;
    _ = d.handleKey(down, &cfg, &st);
    try std.testing.expectEqual(@as(u8, 3), st.jam_octave);
    _ = d.handleKey(up, &cfg, &st);
    try std.testing.expectEqual(@as(u8, 3), st.jam_octave);

    // ... and a load dialog still owns the pair
    d.save_mode = false;
    _ = d.handleKey(down, &cfg, &st);
    try std.testing.expectEqual(@as(u8, 2), st.jam_octave);
}

// X.7 (s59) — THE SW FAMILY'S FOUR NAMES. A `.swm` SAVE means "a
// SID-Wizard module"; which of the four it is comes from the file (or
// the rig that will export it), and the context enum cannot tell them
// apart. Before the format picker existed this was invisible — nobody
// had a 4SID session to save — and it would have written `.swq` bytes
// under a `.swm` name.
test "XXXIV.2h: SAVE AS DUET writes no .it, and the song's own module is no overwrite" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &rb);
    for ([_][]const u8{ "a.sws", "a.sws.chip", "a.it", "b.sws", "b.zon", "c.sws.chip" }) |f| try tmp.dir.writeFile(.{ .sub_path = f, .data = "x" });
    var pb: [3][std.fs.max_path_bytes]u8 = undefined;
    const own = try std.fmt.bufPrint(&pb[0], "{s}/./a.sws", .{root}); // another spelling of it
    const gone = try std.fmt.bufPrint(&pb[1], "{s}/c.sws", .{root}); // (its chip file is still there)
    const Say = struct { bool, ?[]const u8, []const u8, []const []const u8 };
    for ([_]Say{
        .{ true, own, "a", &.{} },
        .{ true, null, "a", &.{ ".sws", ".sws.chip" } },
        .{ true, own, "b", &.{ ".zon", ".sws" } },
        .{ true, gone, "c", &.{} },
        .{ true, own, "c", &.{".sws.chip"} },
        .{ true, own, "d", &.{} },
        // a co-play's project names all of them, its .it too
        .{ false, null, "a", &.{ ".it", ".sws", ".sws.chip" } },
    }) |say| {
        const d = FileDialog{ .gpa = std.testing.allocator, .ctx = .project, .save_mode = true, .swm_ext = ".sws", .with_module = true, .lone = say[0], .own_module = say[1] };
        const stem = try std.fmt.bufPrint(&pb[2], "{s}/{s}", .{ root, say[2] });
        var fbuf: [4][]const u8 = undefined;
        var cbuf: [16]u8 = undefined;
        const got = d.taken(stem, &fbuf, &cbuf);
        try std.testing.expectEqual(say[3].len, got.len);
        for (say[3], got) |want, x| try std.testing.expectEqualStrings(want, x);
    }
}

test "XXXIV.5d: SAVE AS DUET of a lone .it: the .zon and the .it, no chip file, its own .it is no overwrite" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &rb);
    for ([_][]const u8{ "a.it", "a.it.chip", "b.it", "c.zon" }) |f| try tmp.dir.writeFile(.{ .sub_path = f, .data = "x" });
    var pb: [2][std.fs.max_path_bytes]u8 = undefined;
    const own = try std.fmt.bufPrint(&pb[0], "{s}/a.it", .{root});
    var cfg = config.Config{ .gpa = std.testing.allocator };
    defer cfg.deinit();
    var d = FileDialog{ .gpa = std.testing.allocator };
    defer d.deinit();
    d.openForSaveDuet(.it, &cfg, .{ .own = "a" }, ".it", own);
    const Say = struct { ?[]const u8, []const u8, []const []const u8 };
    for ([_]Say{
        .{ own, "a", &.{} },
        .{ null, "a", &.{".it"} }, // a new song: that file is somebody's
        .{ own, "b", &.{".it"} },
        .{ own, "c", &.{".zon"} },
        .{ own, "d", &.{} },
    }) |say| {
        d.own_module = say[0];
        const stem = try std.fmt.bufPrint(&pb[1], "{s}/{s}", .{ root, say[1] });
        var fbuf: [4][]const u8 = undefined;
        var cbuf: [16]u8 = undefined;
        try std.testing.expectEqual(2, d.files(&fbuf, &cbuf).len);
        const got = d.taken(stem, &fbuf, &cbuf);
        try std.testing.expectEqual(say[2].len, got.len);
        for (say[2], got) |want, x| try std.testing.expectEqualStrings(want, x);
    }
}

test "XXXIV.2h: a save dialog's name is cut between characters, and no dialog inherits SAVE AS DUET" {
    var d = FileDialog{ .gpa = std.testing.allocator };
    defer d.deinit();
    var cfg = config.Config{ .gpa = std.testing.allocator };
    defer cfg.deinit();
    d.openForSaveDuet(.swm, &cfg, .{ .own = "x" ++ "\u{fc}" ** 30 }, ".sws", "a.sws");
    try std.testing.expectEqualStrings("x" ++ "\u{fc}" ** 19, d.query());
    try std.testing.expect(d.lone and d.own_module != null);
    d.openForSave(.project, .co, &cfg, .{ .own = "\u{fc}" ** 20 }, ".sws"); // it fits, whole
    try std.testing.expectEqualStrings("\u{fc}" ** 20, d.query());
    try std.testing.expect(!d.lone and d.own_module == null);
    d.openForSaveDuet(.swm, &cfg, .{ .own = "a" }, ".sws", "a.sws");
    d.openForSaveIn(.wav, .swm, .{ .own = "a" }, ".");
    try std.testing.expect(!d.lone and d.own_module == null);
}

test "save: the SW family's four names ride on the dialog, not the context" {
    var d = FileDialog{ .gpa = std.testing.allocator };
    defer d.deinit();
    d.ctx = .swm;
    try std.testing.expectEqualStrings(".swm", d.saveExt()); // the default
    for ([_][]const u8{ ".swm", ".sws", ".swt", ".swq" }) |e| {
        d.swm_ext = e;
        try std.testing.expectEqualStrings(e, d.saveExt());
    }
    // every other context owns its suffix outright — the SW knob cannot
    // leak into a project or an instrument save
    d.swm_ext = ".swq";
    d.ctx = .project;
    try std.testing.expectEqualStrings(".zon", d.saveExt());
    d.ctx = .module;
    try std.testing.expectEqualStrings(".it", d.saveExt());
    d.ctx = .swi;
    try std.testing.expectEqualStrings(".swi", d.saveExt());
    d.ctx = .sid;
    try std.testing.expectEqualStrings(".sid", d.saveExt());
}

/// A save dialog over the folder `root`, and keys for it. ENTER on a name goes
/// no further than the overwrite warning here: a pick writes the config.
const Drive = struct {
    d: FileDialog = .{ .gpa = std.testing.allocator },
    cfg: config.Config = .{ .gpa = std.testing.allocator },
    st: hud.State = .{ .kitty = true },

    fn key(self: *Drive, k: @FieldType(movy.input.Key, "type")) !void {
        try self.event(k, "", .Press);
    }

    fn event(self: *Drive, k: @FieldType(movy.input.Key, "type"), seq: []const u8, e: @FieldType(movy.input.Key, "event")) !void {
        const got = self.d.handleKey(movy.input.Key{ .type = k, .sequence = seq, .event = e }, &self.cfg, &self.st);
        try std.testing.expectEqual(Action.none, got);
    }

    fn text(self: *Drive, s: []const u8) !void {
        for (0..s.len) |i| try self.event(.Char, s[i..][0..1], .Press);
    }

    fn is(self: *Drive, name: []const u8, suggested: bool) !void {
        try std.testing.expectEqualStrings(name, self.d.query());
        try std.testing.expectEqual(suggested, self.d.suggested);
    }

    /// The row the cursor is on; null = it is on the name.
    fn on(self: *Drive, row: ?[]const u8) !void {
        const d = &self.d;
        try std.testing.expectEqual(row != null, d.in_list);
        if (row) |r| try std.testing.expectEqualStrings(r, d.selected().?.name);
    }

    fn in(self: *Drive, folder: []const u8) !void {
        try std.testing.expectEqualStrings(folder, std.fs.path.basename(self.d.dir()));
    }
};

test "a remembered folder that is gone: every dialog opens in the working folder, and it stays remembered" {
    var v = Drive{};
    defer v.cfg.deinit();
    defer v.d.deinit();
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = try std.process.getCwd(&cb);
    const gone = "/no/such/folder";
    for (std.enums.values(config.Context)) |ctx| {
        v.cfg.last.set(ctx, try std.testing.allocator.dupe(u8, gone));
        for ([_]bool{ false, true }) |save| {
            if (save) v.d.openForSave(ctx, .zon, &v.cfg, .UNTITLED, null) else v.d.openFor(ctx, .zon, .{}, &v.cfg);
            try std.testing.expectEqualStrings(cwd, v.d.dir());
            try std.testing.expect(!v.d.scan_err);
            try v.key(.Down);
            try std.testing.expectEqual(Action.closed, v.d.handleKey(.{ .type = .Escape, .sequence = "", .event = .Press }, &v.cfg, &v.st));
            try std.testing.expectEqualStrings(gone, v.cfg.lastDir(ctx).?);
        }
    }
}

test "XXXV.2: a name nobody chose is a suggestion, and a name somebody chose is not" {
    var v = Drive{};
    defer v.cfg.deinit();
    defer v.d.deinit();
    const d = &v.d;

    d.openForSave(.project, .zon, &v.cfg, .UNTITLED, null);
    try v.is("untitled", true);
    try v.text("my song");
    try v.is("my song", false);

    // BKSP and every arrow keep it: what is typed goes behind it
    for ([_]@FieldType(movy.input.Key, "type"){ .Up, .Down, .Left, .Right, .Home, .End }) |k| {
        d.openForSave(.project, .zon, &v.cfg, .UNTITLED, null);
        try v.key(k);
        try v.is("untitled", false);
        try v.text("2");
        try v.is("untitled2", false);
    }
    d.openForSave(.project, .zon, &v.cfg, .UNTITLED, null);
    try v.key(.Backspace);
    try v.is("untitle", false);

    // a file's own name, and the next dialog after a suggestion
    d.openForSave(.project, .zon, &v.cfg, .UNTITLED, null);
    d.openForSave(.project, .zon, &v.cfg, .ofFile("/a/tune.zon"), null);
    try v.is("tune", false);
    try v.text("2");
    try v.is("tune2", false);
    d.openForSaveIn(.wav, .zon, .{ .made = "kick-C5" }, ".");
    try v.is("kick-C5", true);

    // ANOTHER NAME: whatever stands there and `-duet`, and it still fits
    const Say = struct { []const u8, []const u8 };
    for ([_]Say{
        .{ "tune", "tune-duet" },
        .{ "tune.zon", "tune-duet" },
        .{ "a" ** 40, "a" ** 35 ++ "-duet" },
        .{ "\u{fc}" ** 20, "\u{fc}" ** 17 ++ "-duet" },
    }) |say| {
        d.openForSaveDuet(.it, &v.cfg, .{ .own = say[0] }, ".it", null);
        d.offerTail("-duet");
        try v.is(say[1], true);
    }
    try v.text("b"); // (also where the suggestion filled the whole line)
    try v.is("b", false);
}

test "XXXV.2: ENTER saves the name that is typed; a folder opens when the cursor is on it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "home/songs/in", "home/songs2" }) |f| try tmp.dir.makePath(f);
    for ([_][]const u8{ "home/song.zon", "home/zz.zon" }) |f| try tmp.dir.writeFile(.{ .sub_path = f, .data = "x" });
    const home = try tmp.dir.realpath("home", &rb);
    var v = Drive{};
    defer v.cfg.deinit();
    defer v.d.deinit();
    const d = &v.d;
    d.openForSaveIn(.project, .zon, .UNTITLED, home);

    // `song` fits both folders, and song.zon is there: ENTER asks about that
    try v.text("song");
    try v.on(null);
    try v.key(.Enter);
    try std.testing.expect(d.overwrite_armed);
    try v.in("home");
    // into the list and back
    try v.key(.Down);
    try v.on("songs");
    try std.testing.expect(!d.overwrite_armed);
    try v.key(.Down);
    try v.on("songs2");
    try v.key(.Up);
    try v.key(.Up);
    try v.on(null);
    try v.is("song", false);
    try v.key(.Down);
    try v.text("s"); // typing is the name's again
    try v.on(null);
    try v.key(.Down);
    try v.key(.Enter);
    try v.in("songs");
    try v.is("", false);

    // no name: ENTER opens nothing by itself, DOWN steps over the `..`
    try v.key(.Enter);
    try v.in("songs");
    try v.key(.Down);
    try v.on("in");
    try v.key(.Up);
    try v.on("..");
    try v.key(.Enter);
    try v.in("home");
    try v.on(null);
    try v.key(.Down); // ... on the folder it came out of
    try v.on("songs");
    try v.key(.End);
    try v.on("zz.zon");
    try v.key(.Enter); // a file gives its name
    try v.is("zz", false);
    try v.on(null);
}

test "XXXV.2: a held BKSP stops at the empty name, the next press goes up" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    try tmp.dir.makePath("up/here");
    const here = try tmp.dir.realpath("up/here", &rb);
    for ([_]bool{ true, false }) |kitty| {
        var v = Drive{};
        defer v.cfg.deinit();
        defer v.d.deinit();
        v.st.kitty = kitty;
        v.d.openForSaveIn(.project, .zon, .{ .own = "abc" }, here);
        for (0..20) |i| {
            // one key a few frames after the other, where nothing says "held"
            v.st.frame_no += if (i == 0) 100 else 5;
            try v.event(.Backspace, "", if (kitty and i > 0) .Repeat else .Press);
        }
        try v.is("", false);
        try v.in("here");
        v.st.frame_no += 30;
        try v.key(.Backspace);
        try v.in("up");
        // a terminal that says what is held needs no pause
        v.d.openForSaveIn(.project, .zon, .{ .own = "a" }, here);
        try v.key(.Backspace);
        try v.key(.Backspace);
        try v.in(if (kitty) "up" else "here");
    }
}
