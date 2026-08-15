//! DUET (`duet`) — the Impulse Tracker × SID duo terminal tracker.
//!
//! Usage:
//!   duet song.it              interactive (kitty-class terminal)
//!   duet --sid-channels 4,5,6 song.it a.swi b.swi c.swi
//!                           M7 hybrid: those pattern channels play
//!                           SID voices; ins column = .swi pool 1-based
//!   duet song.swm             SID-Wizard song playback
//!   duet --render out.wav …   headless render (any of the above)
//!   duet --dump song.it       module info -> stdout
//!   duet --dump-pat N song.it pattern N as text -> stdout
//!   duet --dump-screen [song.it]   headless: text layer -> stdout
//!   duet --shot N out.png     headless: pixel/glow layer -> PNG
//!   duet --viz plasma …       start on the VISUALIZER screen
//!                           (vu|spectrum|scope|plasma; with --shot
//!                           a synthesized demo mix drives it)
//!   duet --audio-test         init audio device, report callback stats
//!
//! Full mode list + oracle workflow: CLAUDE.md / docs/DESIGN.md.

const std = @import("std");
const movy = @import("movy");
const audio = @import("audio/device.zig");
const hud = @import("ui/hud.zig");
const theme = @import("ui/theme.zig");
const insview = @import("ui/insview.zig");
const canvas_mod = @import("ui/canvas.zig");
const itl = @import("it/loader.zig");
const itf = @import("it/format.zig");
const itd = @import("it/dump.zig");
const itw = @import("it/writer.zig");
const pl = @import("player/player.zig");
const wav = @import("audio/wav.zig");
const sid_eng = @import("sid/engine.zig");
const sid_test = @import("sid/testplayer.zig");
const swinst = @import("sid/swinst.zig");
const swmod = @import("sid/swmod.zig");
const sww = @import("sid/swwriter.zig");
const swiw = @import("sid/swiwriter.zig");
const swexport = @import("sid/swexport.zig");
const swplayer = @import("sid/swplayer.zig");
const swrig = @import("sid/swrig.zig");
const swhy = @import("sid/swhybrid.zig");
// THE RIG — chips, the fixed home, the view column map. Imported as
// `sidrig` because `rig` is already the swrig.Rig local in the terminal
// loop (the jam/song engine's rig, a different thing entirely).
const sidrig = @import("sid/rig.zig");
// DUST (XIII) — the DUET-native SID synth: `dustm` is the pure core
// (patches, the note engine, the write funnel), `dustrack` the reSID
// side (one instance per armed slot). `docs/DESIGN-DUST.md` is the
// authority for both.
const dustm = @import("sid/dust.zig");
const dustrack = @import("sid/dustrack.zig");
const dustedit = @import("ui/dustedit.zig"); // ... and the patch faces (XIII.b)
const duskm = @import("sid/dusk.zig"); // DUSK (XIV) — the wavetable synth
const duskrack = @import("sid/duskrack.zig");
const duskedit = @import("ui/duskedit.zig"); // ... and the K## faces (XIV.a)
const dsp = @import("audio/dsp.zig");
// THE BOUNCE (M18) — the stepping RenderJob; the wiring glue (LiveRig,
// CoPlay, wireHybrid, addSwmSids) moved there with it, so the live
// graph keeps reading its old names through these aliases.
const render = @import("render.zig");
const CoPlay = render.CoPlay;
const LiveRig = render.LiveRig;
const wireCoPlay = render.wireCoPlay;
const wireHybrid = render.wireHybrid;
const addSwmSids = render.addSwmSids;
const exportedit = @import("ui/exportedit.zig");
const exportview = @import("ui/exportview.zig");
const bounceedit = @import("ui/bounceedit.zig");
const bounceview = @import("ui/bounceview.zig");
const pcmedit = @import("ui/pcmedit.zig");
const pcmview = @import("ui/pcmview.zig");

comptime {
    // rig.zig stays reSID-free, so it carries its own Model enum. The two
    // are converted with @intFromEnum in wireHybrid and below — pin the
    // pairing here rather than discovering a 6581 rig playing back as an
    // 8580 one.
    std.debug.assert(@intFromEnum(sidrig.Model.mos6581) ==
        @intFromEnum(sid_eng.Model.mos6581));
    std.debug.assert(@intFromEnum(sidrig.Model.mos8580) ==
        @intFromEnum(sid_eng.Model.mos8580));
    // ... and the same pairing for THE SAMPLING KNOB (s64): the rig's
    // three stops are reSID's first three methods, in reSID's order.
    std.debug.assert(@intFromEnum(sidrig.Quality.fast) ==
        @intFromEnum(sid_eng.Sampling.fast));
    std.debug.assert(@intFromEnum(sidrig.Quality.interpolate) ==
        @intFromEnum(sid_eng.Sampling.interpolate));
    std.debug.assert(@intFromEnum(sidrig.Quality.resample) ==
        @intFromEnum(sid_eng.Sampling.resample));
}

/// THE DUET TEMPLATE'S RIG: four PCM columns and one chip AT ITS FIXED
/// HOME. Deliberately not free-form any more (session 17) — a new song
/// should never be born in the legacy mid-grid layout, because that is
/// the one thing that blocks widening the IT side (a voice sitting at
/// channel 5 collides with PCM column 5). Old projects still arrive
/// free-form and migrate on demand; new ones never have to.
fn templateRig(model: sid_eng.Model) sidrig.Rig {
    var r = sidrig.Rig.init(); // chans are already the fixed home
    r.it_channels = sidrig.DEFAULT_IT_CHANNELS;
    r.chips[0].model = @enumFromInt(@intFromEnum(model));
    return r;
}

/// X.2 — THE FILE'S CHIPS, ADOPTED INTO THE RIG (s58, m64's ruling).
///
/// **A session HAS chips; who decides how many depends on the shape.**
/// In a duet the USER decides, and arming a chip binds its three SD
/// columns. An SW module NAMES its own count — `sm.chips()`, the number
/// the mixer's strips and the bounce's stem list have derived from since
/// M18 — and DUET still chooses what each chip SOUNDS like. So the rig
/// carries them either way: a model and a pan per chip and NO channels,
/// which `Rig.validate` has always tolerated (an UNBOUND voice has
/// nothing to collide with) and which `project.save`/`buildRig` already
/// round-trip, so the per-chip model and pan of a `.sws` ride the `.zon`
/// with no format change at all.
///
/// Everything DERIVED stays honest by construction: `sdMask`,
/// `sdChanCount` and `colCount` all skip unbound voices, so a file-owned
/// chip draws no column, wires no hybrid (`sid_chan_count` is 0) and
/// hides the SD-only buttons exactly as before.
///
/// A model a `.zon` already declared WINS — the file's will over the
/// default — and every chip above the module's count parks.
fn adoptSwmChips(sess: *Session) void {
    const sm = sess.sw_module orelse return;
    sess.setRig(sess.rig.adoptFileChips(
        sm.chips(),
        @enumFromInt(@intFromEnum(sess.sid_model)),
    ));
}

/// A MODULE'S PCM WIDTH, and the one place the two answers live
/// (IX.1, m64's ruling): a song **with** content opens at the columns
/// it uses, a song **without** any opens at the fresh default. `cap` is
/// what the live rig leaves free — `IT_CAP` while a chip is on, the
/// whole grid otherwise.
fn itColsOf(m: *const itf.Module, cap: usize) u8 {
    const want: usize = if (m.contentChannels()) |n|
        @max(n, itf.MIN_CHANNELS)
    else
        sidrig.DEFAULT_IT_CHANNELS;
    return @intCast(@max(@as(usize, 1), @min(want, cap)));
}

/// The legacy single-chip rig: `--sid-channels 4,5,6` and every
/// pre-session-17 project file. Chip 0 is bound free-form wherever the
/// flag pointed it; chips 1-3 stay parked. `it_channels` is what the
/// module actually uses, clamped under the SD home.
fn legacyRig(chans: [3]u8, count: usize, model: sid_eng.Model, it_chans: usize) sidrig.Rig {
    var r = sidrig.Rig.init();
    var limit = @min(it_chans, sidrig.IT_CAP);
    if (count > 0) {
        // The PCM columns are the ones BELOW the SD block. A free-form
        // rig puts its voices mid-grid (the template's own SD05-07 sit at
        // 0-based 4,5,6 under four PCM columns), so the IT count is the
        // first bound SID channel — not the module's used-channel count,
        // which counts the SID columns too. An IT channel that somehow
        // lives ABOVE the block parks: honest, and no rig has one.
        var cs: [3]u8 = @splat(sidrig.UNBOUND);
        for (0..@min(count, 3)) |v| {
            cs[v] = chans[v];
            limit = @min(limit, @as(usize, chans[v]));
        }
        r.chips[0].chans = cs;
        r.chips[0].model = @enumFromInt(@intFromEnum(model));
    }
    r.it_channels = @intCast(@max(@as(usize, 1), limit));
    return r;
}
const project = @import("project.zig");
const undo = @import("undo.zig");
const projview = @import("ui/projview.zig");
const songview = @import("ui/songview.zig");
const swmsongview = @import("ui/swmsongview.zig");
const ordedit = @import("ui/ordedit.zig");
const seqedit = @import("ui/seqedit.zig");
const chordedit = @import("ui/chordedit.zig");
const tempoedit = @import("ui/tempoedit.zig");
const version = @import("version.zig");
const fxpick = @import("ui/fxpick.zig");
const insimport = @import("ui/insimport.zig");
const savereport = @import("ui/savereport.zig");
const mixerview = @import("ui/mixerview.zig");
const mixedit = @import("ui/mixedit.zig");
const fxview = @import("ui/fxview.zig"); // THE SEND FX page (M32)
const fxedit = @import("ui/fxedit.zig");
const fx = @import("audio/fx.zig");
const helpview = @import("ui/helpview.zig");
const vizview = @import("ui/vizview.zig");
const logoview = @import("ui/logoview.zig");
const keymap = @import("ui/keymap.zig");
const configm = @import("config.zig");
const filedialog = @import("ui/filedialog.zig");
const screens = @import("ui/screens.zig");
const widgets = @import("ui/widgets.zig");
const patedit = @import("ui/patedit.zig");
const patsel = @import("ui/patsel.zig"); // THE MARK (XII)
const opspick = @import("ui/opspick.zig"); // ... and its ops picker (XII.3)
const swiedit = @import("ui/swiedit.zig");
const smpedit = @import("ui/smpedit.zig");
const insedit = @import("ui/insedit.zig");
const envedit = @import("ui/envedit.zig");
const fe_event = @import("frontend/event.zig");
const term_fe = @import("frontend/term.zig");
const gui_fe = @import("frontend/sdl.zig");

// the cell-grid bounds live in the frontend contract now (both
// presenters enforce them); aliased for the sites that predate M19
const MIN_COLS: usize = fe_event.MIN_COLS;
const MIN_ROWS: usize = fe_event.MIN_ROWS;
const MAX_COLS: usize = fe_event.MAX_COLS;
const FRAME_NS: i128 = 16_666_667; // ~60 fps
const SAMPLE_RATE: u32 = 48_000;

/// zig `defer`s don't run on @panic — without this a crash strands the user
/// in a raw-mode alt-screen with a hidden cursor and kitty flags pushed.
/// The terminal state itself lives in frontend/term.zig now; this
/// override belongs to the TUI root alone — gui_main.zig keeps the
/// default handler (no terminal to restore, no termios on windows).
pub const panic = std.debug.FullPanic(panicRestore);

fn panicRestore(msg: []const u8, first_trace_addr: ?usize) noreturn {
    term_fe.panicCleanup();
    std.debug.defaultPanic(msg, first_trace_addr);
}

const Mode = union(enum) {
    run,
    shot: struct { frames: u32, path: [:0]const u8 },
    dump_screen,
    audio_test,
    bench,
    dump,
    dump_pat: usize,
    render,
    sid_test: ?[]const u8, // optional wav path; null = live playback
    dust_test: ?[]const u8, // XIII: DUST through the runtime (wav or live)
    dusk_test: ?[]const u8, // XIV: DUSK's default patch through a real slot
    swi_test: ?[]const u8, // optional wav path; null = live playback
    swi_dump,
    swm_trace: []const u8, // register-trace output path
    dust_trace, // XIII.f: DUST's attributed write stream (path rides dust_trace_path)
    dusk_trace, // XIV.g: DUSK's attributed event stream (path rides dusk_trace_path)
    resave: []const u8, // load the .it, write it back out (M8b save path)
    save_proj: []const u8, // write <out>.zon + <out>.it from the session (M9)
    export_swm: []const u8, // the duet's SD columns as a real .swm
};

/// THE S## POOL — and since M27/VIII.3b it is an ADDRESS SPACE, not a
/// list: all `CAP` slots exist from the first frame, the ones nobody
/// filled holding `swinst.blankInstrument()`. Shared read-only between
/// the UI, the audio-thread jam and the hybrid.
const SwiPool = struct {
    /// THE S## ADDRESS SPACE (m64's ruling, VIII.3b). 36 =
    /// `instCap(1)` = `MAX_SW_INSTRUMENTS`, and it does NOT move with
    /// the rig. An S## number is a name the user typed into an SD
    /// column, so the array must not shrink under a running session
    /// when a chip is switched on — and the array is what the audio
    /// thread holds a slice of. The EXPORT cap (36/29/26/22 by chip
    /// count) stays exactly what it always was: a refusal at the door,
    /// drawn per-slot in the rack and said again at export.
    ///
    /// It also fits comfortably inside what an SD column can NAME: the
    /// SW dialect rails the ins byte at `$3E` (`$3F` legato, `$40+`
    /// small-FX), so `$01-$24` is a pool the grid can always reach.
    pub const CAP: usize = swexport.MAX_SW_INSTRUMENTS;

    insts: []swinst.SwInstrument = &.{},
    names: [][]const u8 = &.{}, // heap-duped basenames, parallel to insts
    paths: [][]const u8 = &.{}, // heap-duped full paths (project save)
    /// Unsaved editor changes, per slot (the SWI editor, session 15).
    /// An instrument BORN in the session has no file yet and starts
    /// dirty, so ^S offers to write it.
    dirty: []bool = &.{},

    /// THE SLOT LAW's derivation, the pool's half: how many slots hold
    /// something = the highest non-blank + 1. `insts.len` is the
    /// ADDRESS SPACE and answers "what can a cell name"; this answers
    /// "what does this session have" — the export cap, the file mode,
    /// the receipts and every count on screen read THIS one.
    fn count(self: *const SwiPool) usize {
        var n = self.insts.len;
        while (n > 0 and self.insts[n - 1].isBlank()) n -= 1;
        return n;
    }

    /// Where an add LANDS (the `firstBlankSample` rule, s51): clearing
    /// S01 and adding puts the newcomer back in S01 and leaves S02
    /// alone. Null = every slot holds something.
    fn firstBlank(self: *const SwiPool) ?usize {
        for (self.insts, 0..) |*i, k| {
            if (i.isBlank()) return k;
        }
        return null;
    }

    fn deinit(self: *SwiPool, allocator: std.mem.Allocator) void {
        for (self.names) |n| allocator.free(n);
        if (self.names.len > 0) allocator.free(self.names);
        for (self.paths) |p| allocator.free(p);
        if (self.paths.len > 0) allocator.free(self.paths);
        if (self.insts.len > 0) allocator.free(self.insts);
        if (self.dirty.len > 0) allocator.free(self.dirty);
    }

    fn anyDirty(self: *const SwiPool) bool {
        for (self.dirty) |d| {
            if (d) return true;
        }
        return false;
    }
};

/// Build the pool's address space: `CAP` slots, blank, with `src`
/// copied into the head (the loader hands them over packed, in the
/// order the CLI named them). Every construction path goes through
/// here, so "all 36 slots exist" is true by construction rather than by
/// everyone remembering — `Module.initSamples`' rule, one file over.
fn initSwiPool(
    allocator: std.mem.Allocator,
    insts: []const swinst.SwInstrument,
    names: []const []const u8, // ownership MOVES
    paths: []const []const u8, // ownership MOVES
) !SwiPool {
    const cap = @max(SwiPool.CAP, insts.len);
    const list = try allocator.alloc(swinst.SwInstrument, cap);
    errdefer allocator.free(list);
    const nm = try allocator.alloc([]const u8, cap);
    errdefer allocator.free(nm);
    const ph = try allocator.alloc([]const u8, cap);
    errdefer allocator.free(ph);
    const fl = try allocator.alloc(bool, cap);
    @memcpy(list[0..insts.len], insts);
    @memset(list[insts.len..], swinst.blankInstrument());
    @memcpy(nm[0..names.len], names);
    @memset(nm[names.len..], "");
    @memcpy(ph[0..paths.len], paths);
    @memset(ph[paths.len..], "");
    @memset(fl, false); // straight off disk: nothing to save yet
    return .{ .insts = list, .names = nm, .paths = ph, .dirty = fl };
}

/// THE ADDRESS SPACE BELONGS TO THE SESSION, NOT TO THE DOCUMENT
/// (s58, m64's report: *"when I say NEW in the project screen and jump
/// to the SID instruments screen: empty list, and I can not import or
/// edit any of them"*).
///
/// `deinitContent` frees the pool along with the song, because a `.zon`
/// open brings its own; every OTHER road in builds the next one through
/// `initSwiPool`, so "all 36 slots exist" held everywhere except the
/// three NEW verbs, which have no file to load and so left the session
/// holding a ZERO-slot pool. The rack then drew the S## section with
/// nothing in it — no slot to select, so no slot to edit or import
/// into. A fresh session gets exactly what a launch with no `.swi`
/// arguments hands over: `CAP` blank slots.
fn freshSwiPool(allocator: std.mem.Allocator, sess: *Session) void {
    sess.swi_pool.deinit(allocator);
    sess.swi_pool = initSwiPool(allocator, &.{}, &.{}, &.{}) catch .{};
}

/// Load .swi files (explicit paths + optional directory), sorted by name
/// within the directory. A file that cannot be read or parsed — and an
/// EMPTY entry, which is how a `.zon` spells a slot the user cleared —
/// leaves a BLANK slot rather than nothing, so every S## below it keeps
/// its number (THE SLOT LAW at load time; before M27 a bad file
/// renumbered the whole pool under the song's typed ins bytes).
fn loadSwiPool(
    allocator: std.mem.Allocator,
    files: []const []const u8,
    dir_path: ?[]const u8,
) !SwiPool {
    var insts: std.ArrayList(swinst.SwInstrument) = .{};
    errdefer insts.deinit(allocator);
    var names: std.ArrayList([]const u8) = .{};
    errdefer names.deinit(allocator);
    var paths: std.ArrayList([]const u8) = .{};
    errdefer paths.deinit(allocator);

    for (files) |p| try loadSwiFile(allocator, &insts, &names, &paths, std.fs.cwd(), p, p);

    if (dir_path) |dp| {
        var dir = std.fs.cwd().openDir(dp, .{ .iterate = true }) catch |err| {
            std.debug.print("cannot open --swi-dir {s}: {}\n", .{ dp, err });
            std.process.exit(1);
        };
        defer dir.close();
        var entries: std.ArrayList([]const u8) = .{};
        defer {
            for (entries.items) |e| allocator.free(e);
            entries.deinit(allocator);
        }
        var iter = dir.iterate();
        while (try iter.next()) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".swi")) continue;
            try entries.append(allocator, try allocator.dupe(u8, e.name));
        }
        std.mem.sort([]const u8, entries.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        for (entries.items) |name| {
            var jbuf: [std.fs.max_path_bytes]u8 = undefined;
            const full = std.fmt.bufPrint(&jbuf, "{s}/{s}", .{ dp, name }) catch name;
            try loadSwiFile(allocator, &insts, &names, &paths, dir, name, full);
        }
    }

    // the parsed instruments move into the ADDRESS SPACE (M27): packed
    // at the head in the order they were named, blanks above them
    const owned = try insts.toOwnedSlice(allocator);
    defer allocator.free(owned);
    const nm = try names.toOwnedSlice(allocator);
    defer allocator.free(nm);
    const ph = try paths.toOwnedSlice(allocator);
    defer allocator.free(ph);
    return initSwiPool(allocator, owned, nm, ph);
}

/// Put an instrument in the FIRST BLANK SLOT, taking ownership of
/// `name`/`path` (heap-duped by the caller). Returns the slot.
///
/// Since M27 nothing grows: the address space was allocated once, so
/// this is a store, not a realloc — which is also why the whole
/// "run it inside the device-stopped window" dance no longer has an
/// array to protect. The caller still does, for the graph.
/// `error.PoolFull` is the address space's own ceiling ($24).
fn poolAdd(
    pool: *SwiPool,
    allocator: std.mem.Allocator,
    inst: swinst.SwInstrument,
    name: []u8,
    path: []u8,
    dirty: bool,
) !usize {
    const idx = pool.firstBlank() orelse return error.PoolFull;
    pool.insts[idx] = inst;
    allocator.free(pool.names[idx]);
    allocator.free(pool.paths[idx]);
    pool.names[idx] = name;
    pool.paths[idx] = path;
    pool.dirty[idx] = dirty;
    return idx;
}

fn loadSwiFile(
    allocator: std.mem.Allocator,
    insts: *std.ArrayList(swinst.SwInstrument),
    names: *std.ArrayList([]const u8),
    paths: *std.ArrayList([]const u8),
    dir: std.fs.Dir,
    path: []const u8,
    full_path: []const u8, // as the project save should reference it
) !void {
    // the SLOT is taken either way — see loadSwiPool: a hole keeps its
    // address, it does not close it
    const blank = struct {
        fn push(
            a: std.mem.Allocator,
            i: *std.ArrayList(swinst.SwInstrument),
            n: *std.ArrayList([]const u8),
            p: *std.ArrayList([]const u8),
        ) !void {
            try i.append(a, swinst.blankInstrument());
            try n.append(a, try a.dupe(u8, ""));
            try p.append(a, try a.dupe(u8, ""));
        }
    }.push;
    if (path.len == 0) return blank(allocator, insts, names, paths);
    const bytes = dir.readFileAlloc(allocator, path, 4096) catch |err| {
        std.debug.print("swi: cannot read {s}: {} (slot left empty)\n", .{ path, err });
        return blank(allocator, insts, names, paths);
    };
    defer allocator.free(bytes);
    const inst = swinst.parseSwiFile(bytes) catch |err| {
        std.debug.print("swi: cannot parse {s}: {} (slot left empty)\n", .{ path, err });
        return blank(allocator, insts, names, paths);
    };
    try insts.append(allocator, inst);
    try names.append(allocator, try allocator.dupe(u8, std.fs.path.basename(path)));
    try paths.append(allocator, try allocator.dupe(u8, full_path));
}

pub fn main() !void {
    return appMain(.terminal);
}

/// Which presenter fronts the interactive session. COMPTIME, so each exe
/// only ever analyzes its own frontend: the windows GUI build never
/// touches termios, the terminal build never touches SDL. Everything
/// else — the CLI, every headless mode, the session loop, the whole key
/// cascade — is the same code in both binaries.
pub const FrontendTag = enum { terminal, gui };

pub fn appMain(comptime frontend: FrontendTag) !void {
    var gpa: std.heap.GeneralPurposeAllocator(.{}) = .{};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    var mode: Mode = .run;
    var subtune: u8 = 0; // --subtune N (SWM playback, 0-based)
    // --sid-model override; per-mode defaults otherwise (SW content =
    // 8580, SID-Wizard's home chip; --sid-test stays 6581 = the M5
    // regression numbers).
    var sid_model: ?sid_eng.Model = null;
    // s64: the reSID sampling method, when the COMMAND LINE names one.
    // Null = whatever the project (or the default) says.
    var sid_quality: ?sidrig.Quality = null;
    var module_path: ?[]const u8 = null;
    var swm_path: ?[]const u8 = null;
    var project_path: ?[]const u8 = null;
    var render_path: ?[]const u8 = null;
    var render_seconds: u32 = 600;
    var render_fade: u32 = 0; // --fade N: cos^2 tail over the last N s
    var render_bare = false; // --bare: the honesty switch, headless
    var render_stems = false; // --stems: one wav per console strip
    var bounce_block_arg: ?[]const u8 = null; // M39: --bounce-block spec
    var bounce_tail_secs: f32 = 0; // M39: --tail ring-out seconds
    // --dust-trace (XIII.f): the write funnel's stream on disk, with its
    // attribution. A MODIFIER on --render (one job, both artifacts) and a
    // mode of its own without it (same job, the PCM into memory).
    var dust_trace_path: ?[]const u8 = null;
    // --dusk-trace (XIV.g): the note engine's event stream, attributed —
    // the same two roads (render modifier / mode of its own).
    var dusk_trace_path: ?[]const u8 = null;
    var swi_dir: ?[]const u8 = null;
    var start_page: hud.Page = .pattern;
    // Did a FLAG name the first screen? A bare launch lands on the
    // cockpit instead of the grid (s60), and that default must never
    // win over something the command line asked for.
    var page_set = false;
    var start_help = false; // --page help: open the '?' popup
    var start_viz: hud.Viz = .vu; // --viz: visualizer mode to start on
    var start_bars: hud.BarStyle = .clean; // --bars: VU/SPECTRUM style
    var start_logo = false; // --page logo: force the D U E T splash
    var start_play = false; // --play: autostart playback (player behavior)
    var start_open = false; // --page open: boot with the file dialog up
    var start_len = false; // --page ptnlen: the pattern-length popup up
    var start_newsw = false; // --page newsw: the NEW SWM... format picker
    var start_undo = false; // --page undo: the history popup up
    var start_export = false; // --page export: THE BOUNCE popup up
    var start_fx_face: u8 = 0; // --page mixfx2: the FX + returns face
    var start_savereport = false; // --page savereport: VIII.5's popup up
    var export_state: exportedit.Phase = .setup; // --export-state twin
    var start_bounce = false; // --page bounce: M39's popup twin
    var bounce_state: bounceedit.Phase = .preview; // --bounce-state
    // --page fx / --fx-list: THE FX PICKER up over the grid. A popup a
    // key can reach needs a headless twin or it cannot be verified at
    // all (the --chan-view rule) — and s37's picker never had one.
    var start_fx: ?fxpick.Kind = null;
    // SPLIT IS THE DEFAULT (IX.5, m64: *"I also think we have to display
    // the patterns in SPLIT view by default"*) — with a wide IT side the
    // SD block would otherwise start off-screen, which is exactly the
    // problem the pin was built for. It is inert without live chips
    // (splitLayout falls back to plain), so a pure IT song is unmoved.
    var start_split = true; // --no-split boots unpinned; F4 toggles
    // --chan-view: ^W's boot twin, so --dump-screen can see the narrow
    // channel faces (the only way to verify them headlessly)
    var start_col_view: hud.ColView = .full;
    var start_swi = false; // --page swi: the instruments page, EDITOR focused
    var start_smp = false; // --page smp: ... with the SAMPLE editor focused
    var start_pcm = false; // --page pcm: M40's SAMPLE SURGERY popup over the first P##
    var pcm_edited = false; // --pcm-state edited: two real ops pre-applied
    var start_chords = false; // --page chords: ... the CHORD FACE (IV.4)
    var start_tempo = false; // --page tempo: the song face, TEMPO PANE focused (s80)
    var start_seed = false; // --page seed: ... +I##'s SAMPLE PICKER over it
    // --page import + --import-src: THE IMPORT's picker, headless. Same
    // rule as --fx-list above: a popup a key can reach needs a boot twin
    // or it cannot be verified at all.
    var start_import: ?[]const u8 = null;
    // --ins-page: the I## editor's boot twin, one per SUB-PAGE — any
    // sub-view a key can reach needs one, or it cannot be verified
    // headlessly at all (the --chan-view rule)
    var start_ins_page: ?insedit.SubPage = null;
    // --dust-face: the D## editor's boot twin, one per FACE (the
    // --ins-page precedent, DESIGN-DUST §6.3)
    var start_dust_face: ?dustedit.Face = null;
    // ... and DUSK's (XIV), the same twin one bank over
    var start_dusk_face: ?duskedit.Face = null;
    var grid: hud.Grid = .it; // --view: which pattern grid to start on
    var view_set = false; // explicit --view wins over the co-play default
    var keys_path_arg: ?[]const u8 = null; // --keys <layout.zon>
    // --gui-shot/--gui-keys/--gui-log land here; void in the TUI build
    var gui_opts: if (frontend == .gui) gui_fe.Opts else void =
        if (frontend == .gui) .{} else {};
    var swi_files: std.ArrayList([]const u8) = .{};
    defer swi_files.deinit(allocator);
    var wav_files: std.ArrayList([]const u8) = .{};
    defer wav_files.deinit(allocator);
    // --sid-channels: M7 hybrid — pattern channels bound to SID voices
    // (order given = voice 1..3), 0-based internally
    var sid_channels: [3]u8 = @splat(255);
    var sid_chan_count: usize = 0;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            return printHelp(allocator);
        } else if (std.mem.eql(u8, a, "--play")) {
            start_play = true;
        } else if (frontend == .gui and std.mem.eql(u8, a, "--gui-shot")) {
            // the GUI twin of --shot: the REAL session runs headless
            // (hidden window + software renderer), frame N is saved as a
            // BMP of the full composite — text COLORS included, which
            // --dump-screen structurally cannot see — then it quits
            if (i + 2 >= args.len) return usageError("--gui-shot <frames> <out.bmp>");
            gui_opts.shot_frames = try std.fmt.parseInt(u32, args[i + 1], 10);
            gui_opts.shot_path = args[i + 2];
            i += 2;
        } else if (frontend == .gui and std.mem.eql(u8, a, "--gui-keys")) {
            // ptydrive's key vocabulary, pushed as real SDL events
            // through the real translate into the live loop
            if (i + 1 >= args.len) return usageError("--gui-keys \"<tokens>\"");
            gui_opts.keys_script = args[i + 1];
            i += 1;
        } else if (frontend == .gui and std.mem.eql(u8, a, "--gui-log")) {
            gui_opts.log_keys = true; // print every translated key
        } else if (std.mem.eql(u8, a, "--render")) {
            if (i + 1 >= args.len) return usageError("--render <out.wav>");
            render_path = args[i + 1];
            mode = .render;
            i += 1;
        } else if (std.mem.eql(u8, a, "--subtune")) {
            if (i + 1 >= args.len) return usageError("--subtune <n> (0-based)");
            subtune = try std.fmt.parseInt(u8, args[i + 1], 10);
            i += 1;
        } else if (std.mem.eql(u8, a, "--sid-model")) {
            if (i + 1 >= args.len) return usageError("--sid-model <6581|8580>");
            const m = args[i + 1];
            sid_model = if (std.mem.eql(u8, m, "6581"))
                .mos6581
            else if (std.mem.eql(u8, m, "8580"))
                .mos8580
            else
                return usageError("--sid-model <6581|8580>");
            i += 1;
        } else if (std.mem.eql(u8, a, "--sid-quality")) {
            // s64 — the rig-wide reSID sampling method. The FILE's own
            // choice wins unless this says otherwise, same rule as
            // --sid-model, so an A/B is one flag and never an edit.
            if (i + 1 >= args.len)
                return usageError("--sid-quality <fast|interpolate|resample>");
            sid_quality = sidrig.Quality.parse(args[i + 1]) orelse
                return usageError("--sid-quality <fast|interpolate|resample>");
            i += 1;
        } else if (std.mem.eql(u8, a, "--seconds")) {
            if (i + 1 >= args.len) return usageError("--seconds <n|mm:ss>");
            render_seconds = try parseSeconds(args[i + 1]);
            i += 1;
        } else if (std.mem.eql(u8, a, "--fade")) {
            if (i + 1 >= args.len) return usageError("--fade <seconds>");
            render_fade = try std.fmt.parseInt(u32, args[i + 1], 10);
            i += 1;
        } else if (std.mem.eql(u8, a, "--bare")) {
            render_bare = true;
        } else if (std.mem.eql(u8, a, "--stems")) {
            render_stems = true;
        } else if (std.mem.eql(u8, a, "--bounce-block")) {
            // M39: scope --render to a block — the CLI twin of the ^B
            // popup. Validated against the module in the .render arm.
            if (i + 1 >= args.len)
                return usageError("--bounce-block <P:R0-R1[:C0-C1]>");
            bounce_block_arg = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, a, "--tail")) {
            if (i + 1 >= args.len) return usageError("--tail <seconds>");
            bounce_tail_secs = std.fmt.parseFloat(f32, args[i + 1]) catch
                return usageError("--tail <seconds>");
            i += 1;
        } else if (std.mem.eql(u8, a, "--dust-trace")) {
            if (i + 1 >= args.len) return usageError("--dust-trace <out.trace>");
            dust_trace_path = args[i + 1];
            // --render given (before OR after) wins the mode; the path
            // then rides along as its modifier
            if (mode == .run) mode = .dust_trace;
            i += 1;
        } else if (std.mem.eql(u8, a, "--dusk-trace")) {
            if (i + 1 >= args.len) return usageError("--dusk-trace <out.trace>");
            dusk_trace_path = args[i + 1];
            // same law as --dust-trace; both may ride one render
            if (mode == .run) mode = .dusk_trace;
            i += 1;
        } else if (std.mem.eql(u8, a, "--export-state")) {
            // the popup twin's phase, for --page export dumps/shots
            if (i + 1 >= args.len) return usageError("--export-state <setup|running|done>");
            const es = args[i + 1];
            export_state = if (std.mem.eql(u8, es, "running"))
                .running
            else if (std.mem.eql(u8, es, "done"))
                .done
            else if (std.mem.eql(u8, es, "setup"))
                .setup
            else
                return usageError("--export-state <setup|running|done>");
            i += 1;
        } else if (std.mem.eql(u8, a, "--bounce-state")) {
            // M39's popup twin phase, for --page bounce dumps/shots
            if (i + 1 >= args.len) return usageError("--bounce-state <running|preview|failed>");
            const bsn = args[i + 1];
            bounce_state = if (std.mem.eql(u8, bsn, "running"))
                .running
            else if (std.mem.eql(u8, bsn, "preview"))
                .preview
            else if (std.mem.eql(u8, bsn, "failed"))
                .failed
            else
                return usageError("--bounce-state <running|preview|failed>");
            i += 1;
        } else if (std.mem.eql(u8, a, "--pcm-state")) {
            // M40's popup twin state, for --page pcm dumps: `edited`
            // runs two real ops (REVERSE + FADE OUT) over the loaded
            // file's first P## so the op list has lines to read
            if (i + 1 >= args.len) return usageError("--pcm-state <fresh|edited>");
            const pn = args[i + 1];
            if (std.mem.eql(u8, pn, "edited"))
                pcm_edited = true
            else if (!std.mem.eql(u8, pn, "fresh"))
                return usageError("--pcm-state <fresh|edited>");
            i += 1;
        } else if (std.mem.eql(u8, a, "--shot")) {
            if (i + 2 >= args.len) return usageError("--shot <frames> <out.png>");
            mode = .{ .shot = .{
                .frames = try std.fmt.parseInt(u32, args[i + 1], 10),
                .path = args[i + 2],
            } };
            i += 2;
        } else if (std.mem.eql(u8, a, "--dump-pat")) {
            if (i + 1 >= args.len) return usageError("--dump-pat <pattern#> <song.it>");
            mode = .{ .dump_pat = try std.fmt.parseInt(usize, args[i + 1], 10) };
            i += 1;
        } else if (std.mem.eql(u8, a, "--dump")) {
            mode = .dump;
        } else if (std.mem.eql(u8, a, "--dump-screen")) {
            mode = .dump_screen;
        } else if (std.mem.eql(u8, a, "--audio-test")) {
            mode = .audio_test;
        } else if (std.mem.eql(u8, a, "--bench")) {
            mode = .bench;
        } else if (std.mem.eql(u8, a, "--sid-test")) {
            // optional out.wav follows
            if (i + 1 < args.len and args[i + 1].len > 0 and args[i + 1][0] != '-') {
                mode = .{ .sid_test = args[i + 1] };
                i += 1;
            } else {
                mode = .{ .sid_test = null };
            }
        } else if (std.mem.eql(u8, a, "--dust-test")) {
            // the --sid-test twin, one synth over: optional out.wav
            if (i + 1 < args.len and args[i + 1].len > 0 and args[i + 1][0] != '-') {
                mode = .{ .dust_test = args[i + 1] };
                i += 1;
            } else {
                mode = .{ .dust_test = null };
            }
        } else if (std.mem.eql(u8, a, "--dusk-test")) {
            // XIV: the wavetable synth's own smoke test
            if (i + 1 < args.len and args[i + 1].len > 0 and args[i + 1][0] != '-') {
                mode = .{ .dusk_test = args[i + 1] };
                i += 1;
            } else {
                mode = .{ .dusk_test = null };
            }
        } else if (std.mem.eql(u8, a, "--swi-test")) {
            if (i + 1 < args.len and args[i + 1].len > 0 and args[i + 1][0] != '-' and
                !std.mem.endsWith(u8, args[i + 1], ".swi"))
            {
                mode = .{ .swi_test = args[i + 1] };
                i += 1;
            } else {
                mode = .{ .swi_test = null };
            }
        } else if (std.mem.eql(u8, a, "--swm-trace")) {
            if (i + 1 >= args.len) return usageError("--swm-trace <out.trace>");
            mode = .{ .swm_trace = args[i + 1] };
            i += 1;
        } else if (std.mem.eql(u8, a, "--resave")) {
            if (i + 1 >= args.len) return usageError("--resave <out.it|out.swm>");
            mode = .{ .resave = args[i + 1] };
            i += 1;
        } else if (std.mem.eql(u8, a, "--export-swm")) {
            if (i + 1 >= args.len) return usageError("--export-swm <out.swm>");
            mode = .{ .export_swm = args[i + 1] };
            i += 1;
        } else if (std.mem.eql(u8, a, "--save-project")) {
            if (i + 1 >= args.len) return usageError("--save-project <out.zon>");
            mode = .{ .save_proj = args[i + 1] };
            i += 1;
        } else if (std.mem.eql(u8, a, "--swi-dump")) {
            mode = .swi_dump;
        } else if (std.mem.eql(u8, a, "--swi-dir")) {
            if (i + 1 >= args.len) return usageError("--swi-dir <path>");
            swi_dir = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, a, "--sid-channels")) {
            if (i + 1 >= args.len)
                return usageError("--sid-channels <c1[,c2[,c3]]> (1-based pattern channels)");
            var it = std.mem.splitScalar(u8, args[i + 1], ',');
            while (it.next()) |tok| {
                if (tok.len == 0) continue;
                if (sid_chan_count >= 3)
                    return usageError("--sid-channels: at most 3 (one SID)");
                const n = std.fmt.parseInt(u8, tok, 10) catch
                    return usageError("--sid-channels: bad channel number");
                if (n < 1 or n > 64)
                    return usageError("--sid-channels: channels are 1..64");
                for (sid_channels[0..sid_chan_count]) |prev| {
                    if (prev == n - 1)
                        return usageError("--sid-channels: duplicate channel");
                }
                sid_channels[sid_chan_count] = n - 1;
                sid_chan_count += 1;
            }
            i += 1;
        } else if (std.mem.eql(u8, a, "--view")) {
            if (i + 1 >= args.len) return usageError("--view <it|unity|poly|swm>");
            grid = if (std.mem.eql(u8, args[i + 1], "unity"))
                .unity
            else if (std.mem.eql(u8, args[i + 1], "poly"))
                .poly
            else if (std.mem.eql(u8, args[i + 1], "swm"))
                .swm
            else
                .it;
            view_set = true;
            i += 1;
        } else if (std.mem.eql(u8, a, "--split")) {
            start_split = true; // F4's boot twin, so --dump-screen sees it
        } else if (std.mem.eql(u8, a, "--no-split")) {
            start_split = false; // ... and its other half, since IX.5
        } else if (std.mem.eql(u8, a, "--chan-view")) {
            if (i + 1 >= args.len) return usageError("--chan-view <full|ins|note>");
            const cv = args[i + 1];
            start_col_view = if (std.mem.eql(u8, cv, "note"))
                .note
            else if (std.mem.eql(u8, cv, "ins") or std.mem.eql(u8, cv, "note+ins"))
                .note_ins
            else if (std.mem.eql(u8, cv, "full"))
                .full
            else
                return usageError("--chan-view <full|ins|note>");
            i += 1;
        } else if (std.mem.eql(u8, a, "--dust-face")) {
            if (i + 1 >= args.len) return usageError("--dust-face <voice|tables|mod|macro>");
            const df = args[i + 1];
            start_dust_face = if (std.mem.eql(u8, df, "voice"))
                .voice
            else if (std.mem.eql(u8, df, "tables"))
                .tables
            else if (std.mem.eql(u8, df, "mod"))
                .mod
            else if (std.mem.eql(u8, df, "macro"))
                .macro
            else
                return usageError("--dust-face <voice|tables|mod|macro>");
            i += 1;
        } else if (std.mem.eql(u8, a, "--dusk-face")) {
            // XIV: the K## editor's boot twin
            if (i + 1 >= args.len) return usageError("--dusk-face <voice|tables|mod|macro>");
            const df = args[i + 1];
            start_dusk_face = if (std.mem.eql(u8, df, "voice"))
                duskedit.Face.voice
            else if (std.mem.eql(u8, df, "tables"))
                .tables
            else if (std.mem.eql(u8, df, "mod"))
                .mod
            else if (std.mem.eql(u8, df, "macro"))
                .macro
            else
                return usageError("--dusk-face <voice|tables|mod|macro>");
            i += 1;
        } else if (std.mem.eql(u8, a, "--ins-page")) {
            if (i + 1 >= args.len) return usageError("--ins-page <gen|map|vol|pan|pit>");
            const ip = args[i + 1];
            start_ins_page = if (std.mem.eql(u8, ip, "gen"))
                .general
            else if (std.mem.eql(u8, ip, "map"))
                .map
            else if (std.mem.eql(u8, ip, "vol"))
                .vol
            else if (std.mem.eql(u8, ip, "pan"))
                .pan
            else if (std.mem.eql(u8, ip, "pit"))
                .pitch
            else
                return usageError("--ins-page <gen|map|vol|pan|pit>");
            start_page = .instruments; // the flag names a sub-page OF ins
            page_set = true;
            i += 1;
        } else if (std.mem.eql(u8, a, "--fx-list")) {
            if (i + 1 >= args.len) return usageError("--fx-list <letters|s|vol|duet|sw|swnote|swins|swvib|modsrc|moddst|dust|dusts|dusksrc|duskdst|dusk|dusks>");
            const fl = args[i + 1];
            start_fx = if (std.mem.eql(u8, fl, "letters"))
                .it_fx
            else if (std.mem.eql(u8, fl, "s"))
                .it_sxx
            else if (std.mem.eql(u8, fl, "vol"))
                .it_vol
            else if (std.mem.eql(u8, fl, "sw"))
                .fx
            else if (std.mem.eql(u8, fl, "swnote"))
                .note
            else if (std.mem.eql(u8, fl, "swins"))
                .ins_fx
            else if (std.mem.eql(u8, fl, "swvib"))
                .note_vib
            else if (std.mem.eql(u8, fl, "duet"))
                .duet // M33: DUET's own four, off either dialect's list
            // XIII.c — DUST's two mod vocabularies. They open on the D##
            // editor, not the grid, so the twin lands on the INSTRUMENTS
            // page (the list is what the twin is for; the page under it
            // is where the key actually lives).
            else if (std.mem.eql(u8, fl, "modsrc"))
                .dust_src
            else if (std.mem.eql(u8, fl, "moddst"))
                .dust_dst
            // XIII.e — the SYN COLUMN's own vocabulary, which does land
            // in a pattern cell: it opens over the grid like every
            // other cell list.
            else if (std.mem.eql(u8, fl, "dust"))
                .dust_fx
            else if (std.mem.eql(u8, fl, "dusts"))
                .dust_sxx
            // XIV.d — DUSK's twins, over the K## editor's MOD face.
            else if (std.mem.eql(u8, fl, "dusksrc"))
                .dusk_src
            else if (std.mem.eql(u8, fl, "duskdst"))
                .dusk_dst
            // XIV.f — the DUSK column's own vocabulary, over the grid
            // like every other cell list.
            else if (std.mem.eql(u8, fl, "dusk"))
                .dusk_fx
            else if (std.mem.eql(u8, fl, "dusks"))
                .dusk_sxx
            else
                return usageError("--fx-list <letters|s|vol|duet|sw|swnote|swins|swvib|modsrc|moddst|dust|dusts|dusksrc|duskdst|dusk|dusks>");
            start_page = if (fxpick.isEnumList(start_fx.?))
                .instruments // the synths' lists open over the patch editors
            else
                .pattern; // every other list lives over the grid
            page_set = true;
            i += 1;
        } else if (std.mem.eql(u8, a, "--import-src")) {
            if (i + 1 >= args.len) return usageError("--import-src <module.swm|song.it>");
            start_import = args[i + 1];
            start_page = .instruments; // the picker lives over the rack
            page_set = true;
            i += 1;
        } else if (std.mem.eql(u8, a, "--swm-view")) {
            grid = .swm; // alias for --view swm
            view_set = true;
        } else if (std.mem.eql(u8, a, "--page")) {
            if (i + 1 >= args.len) return usageError("--page <pattern|ins|swi|smp|pcm|chords|tempo|seed|import|proj|song|swmsong|mixer|mixfx|viz|help|savereport>");
            const pg = args[i + 1];
            page_set = true;
            start_page = if (std.mem.eql(u8, pg, "ins"))
                .instruments
            else if (std.mem.eql(u8, pg, "proj"))
                .project
            else if (std.mem.eql(u8, pg, "song"))
                .song
            else if (std.mem.eql(u8, pg, "swmsong"))
                .song_swm
            else if (std.mem.eql(u8, pg, "mixer") or
                std.mem.eql(u8, pg, "volfx")) // the old name still lands
                .mixer
            else if (std.mem.eql(u8, pg, "mixfx"))
                .mixer_fx
            else if (std.mem.eql(u8, pg, "mixfx2")) blk: {
                start_fx_face = 1; // the FX + returns face
                break :blk .mixer_fx;
            }
            else if (std.mem.eql(u8, pg, "viz"))
                .visualizer
            else if (std.mem.eql(u8, pg, "help")) blk: {
                start_help = true;
                break :blk .pattern;
            } else if (std.mem.eql(u8, pg, "logo")) blk: {
                start_logo = true;
                break :blk .pattern;
            } else if (std.mem.eql(u8, pg, "open")) blk: {
                start_open = true; // file dialog over the pattern page
                break :blk .pattern;
            } else if (std.mem.eql(u8, pg, "ptnlen")) blk: {
                start_len = true; // the 'l' popup over the pattern grid
                break :blk .pattern;
            } else if (std.mem.eql(u8, pg, "newsw")) blk: {
                start_newsw = true; // X.7's picker over the cockpit
                break :blk .project;
            } else if (std.mem.eql(u8, pg, "undo")) blk: {
                start_undo = true; // the ^U history over the pattern grid
                break :blk .pattern;
            } else if (std.mem.eql(u8, pg, "export")) blk: {
                start_export = true; // THE BOUNCE popup over the pattern grid
                break :blk .pattern;
            } else if (std.mem.eql(u8, pg, "bounce")) blk: {
                start_bounce = true; // M39's popup over the pattern grid
                break :blk .pattern;
            } else if (std.mem.eql(u8, pg, "savereport")) blk: {
                // VIII.5's boot twin, and it needs NO synthesis: the
                // report is a function of the loaded file, so this is
                // exactly what a save of it would have put up
                start_savereport = true;
                break :blk .pattern;
            } else if (std.mem.eql(u8, pg, "fx")) blk: {
                // THE FX PICKER over the grid; --fx-list picks WHICH
                if (start_fx == null) start_fx = .it_fx;
                break :blk .pattern;
            } else if (std.mem.eql(u8, pg, "swi")) blk: {
                start_swi = true; // the instruments page with the EDITOR focused
                break :blk .instruments;
            } else if (std.mem.eql(u8, pg, "smp")) blk: {
                start_smp = true; // ... the SAMPLE editor's half of it
                break :blk .instruments;
            } else if (std.mem.eql(u8, pg, "pcm")) blk: {
                start_pcm = true; // M40: THE SAMPLE SURGERY over the first P##
                break :blk .instruments;
            } else if (std.mem.eql(u8, pg, "chords")) blk: {
                start_chords = true; // ... the module's CHORD FACE (IV.4)
                break :blk .instruments;
            } else if (std.mem.eql(u8, pg, "tempo")) blk: {
                start_tempo = true; // the song face, TEMPO PANE focused (s80)
                break :blk .song_swm;
            } else if (std.mem.eql(u8, pg, "seed")) blk: {
                // ... and +I##'s picker over it: OUR samples, so unlike
                // `--page import` it needs no second file to show
                start_seed = true;
                break :blk .instruments;
            } else if (std.mem.eql(u8, pg, "import")) blk: {
                // ... and THE IMPORT's picker over it (--import-src
                // names the module it reads; without one the page is
                // just the rack)
                break :blk .instruments;
            } else .pattern;
            i += 1;
        } else if (std.mem.eql(u8, a, "--viz")) {
            // pick the visualization AND land on the visualizer screen
            if (i + 1 >= args.len) return usageError("--viz <vu|spectrum|duo|scope|copper|plasma>");
            const vz = args[i + 1];
            start_viz = if (std.mem.eql(u8, vz, "spectrum"))
                .spectrum
            else if (std.mem.eql(u8, vz, "duo"))
                .duo
            else if (std.mem.eql(u8, vz, "scope"))
                .scope
            else if (std.mem.eql(u8, vz, "copper"))
                .copper
            else if (std.mem.eql(u8, vz, "plasma"))
                .plasma
            else if (std.mem.eql(u8, vz, "vu"))
                .vu
            else
                return usageError("--viz <vu|spectrum|duo|scope|copper|plasma>");
            start_page = .visualizer;
            page_set = true;
            i += 1;
        } else if (std.mem.eql(u8, a, "--bars")) {
            // VU/SPECTRUM bar style (UP/DOWN cycles it in-app)
            if (i + 1 >= args.len) return usageError("--bars <normal|scanlines|gap>");
            const bs = args[i + 1];
            start_bars = if (std.mem.eql(u8, bs, "scanlines") or std.mem.eql(u8, bs, "scan"))
                .scan
            else if (std.mem.eql(u8, bs, "gap"))
                .gap
            else if (std.mem.eql(u8, bs, "normal"))
                .clean
            else
                return usageError("--bars <normal|scanlines|gap>");
            i += 1;
        } else if (std.mem.eql(u8, a, "--keys")) {
            if (i + 1 >= args.len) return usageError("--keys <layout.zon>");
            keys_path_arg = args[i + 1];
            i += 1;
        } else if (a.len > 0 and a[0] == '-') {
            return usageError(a);
        } else if (std.mem.endsWith(u8, a, ".swi")) {
            try swi_files.append(allocator, a);
        } else if (swmod.isModuleName(a)) {
            // .swm/.sws/.swt/.swq — own slot: .it + a SW module co-load
            swm_path = a;
        } else if (std.mem.endsWith(u8, a, ".zon")) {
            project_path = a; // project file (src/project.zig)
        } else if (std.mem.endsWith(u8, a, ".wav")) {
            try wav_files.append(allocator, a); // sample imports (M9)
        } else {
            module_path = a;
        }
    }

    // where the CLI's own .swi args end — everything the PROJECT
    // references appends after this mark, and the two halves obey
    // different file-mode rules at an SWM boot (s42, below)
    const n_cli_swi = swi_files.items.len;

    // project file: fills every slot the CLI didn't set explicitly.
    // cli_rig carries the FULL inventory to the non-interactive paths
    // (--render, --dump-screen), which otherwise only ever saw one chip.
    var cli_rig: ?sidrig.Rig = null;
    // the project's saved room + per-voice SID mutes (the .zon .mixer
    // block — M17); virgin until a project carries one
    var boot_sid_mute: u16 = 0;
    var boot_room: ?dsp.Room = null;
    var boot_chords: [swmod.CHORDS_CAP]u8 = @splat(0);
    var boot_chords_len: usize = 0;
    // XIII.b — the project's DUST patches, for the OFFLINE roads. The
    // I.4a lesson by name: a wiring gap on the offline path is a render
    // that plays something other than the session does.
    var boot_dust_bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    var boot_dusk_bank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch());
    var proj: ?project.Project = null;
    defer if (proj) |*p| p.deinit();
    if (project_path) |pp| {
        proj = project.load(allocator, pp) catch |err| {
            std.debug.print("project: failed to load {s}: {}\n", .{ pp, err });
            // the reason in words, when load() had one (XIII.f) — the
            // version gate's line, or the parse diagnostic's first
            if (project.loadNote().len > 0)
                std.debug.print("project: {s}\n", .{project.loadNote()});
            std.process.exit(1);
        };
        const p = &proj.?;
        if (module_path == null) module_path = p.it;
        if (swm_path == null) swm_path = p.swm;
        for (p.swi) |f| try swi_files.append(allocator, f);
        // The rig comes from p.rig, whichever version wrote the file —
        // reading p.sid_channels here would see nothing in a v2 project,
        // which is exactly how the first v2 save came back as a plain
        // IT song. The CLI's own --sid-channels still wins.
        if (sid_chan_count == 0) {
            cli_rig = p.rig;
            boot_sid_mute = p.sid_mute; // the room rides the .zon (M17)
            boot_room = p.room;
            @memcpy(boot_chords[0..p.chords_len], p.chords[0..p.chords_len]);
            boot_chords_len = p.chords_len;
            for (p.dust_bank, 0..) |dp, di| {
                if (di >= dustm.PATCHES) break;
                boot_dust_bank[di] = dp;
            }
            for (p.dusk_bank, 0..) |dp, di| {
                if (di >= duskm.PATCHES) break;
                boot_dusk_bank[di] = dp;
            }
            for (p.rig.chips) |c| {
                if (c.model == null) continue;
                for (c.chans) |ch| {
                    if (ch >= itf.MAX_CHANNELS) continue;
                    sid_channels[sid_chan_count] = ch;
                    sid_chan_count += 1;
                }
                break; // the legacy [3]u8 view holds the first live chip
            }
        }
        if (sid_model == null) {
            for (p.rig.chips) |c| {
                if (c.model) |m| {
                    sid_model = @enumFromInt(@intFromEnum(m));
                    break;
                }
            }
        }
    }

    // either/or (m64, session 5): SID notes live EITHER in IT patterns
    // (--sid-channels + .swi, M7 hybrid) OR in SWM patterns (M8
    // co-playback) — never both at once. Projects validate this too;
    // this catches CLI mixes.
    if (sid_chan_count > 0 and swm_path != null)
        return usageError("--sid-channels cannot combine with a .swm (SID notes are either-in-IT or in-SWM)");

    var swi_pool = try loadSwiPool(allocator, swi_files.items, swi_dir);
    defer swi_pool.deinit(allocator);
    // The FLAG needs instruments; a PROJECT does not. A duet reserves
    // its chip's columns before any instrument arrives (that is what the
    // template is), and since session 17 the reservation reaches this
    // point through p.rig — so refusing here would make every fresh duet
    // project unloadable on the CLI paths.
    if (sid_chan_count > 0 and swi_pool.count() == 0 and cli_rig == null)
        return usageError("--sid-channels needs SWI instruments (.swi args or --swi-dir)");

    // s64 — THE SAMPLING KNOB IS A RIG FACT, so the CLI's override lands
    // on the rig itself, once, before any mode reads it: the bounce, the
    // save, the dump and the session all take it from there. (Each mode
    // that BUILDS a fallback rig instead of finding one re-applies it —
    // the interactive road on `sess.rig`, `--save-project` below.)
    if (sid_quality) |q| {
        if (cli_rig) |*r| r.quality = q;
    }

    // load the referenced modules before any terminal state exists;
    // an IT song and a SWM song can both be present (project / CLI) —
    // they co-play (M8): the IT player is the timing master and the SWM
    // transport's player calls ride the tracker ticks (Txx bends both)
    var module: ?*itf.Module = null;
    defer if (module) |m| m.deinit();
    var sw_module: ?*swmod.SwModule = null;
    defer if (sw_module) |m| m.deinit();
    if (module_path) |p| {
        const bytes = std.fs.cwd().readFileAlloc(allocator, p, 256 << 20) catch |err| {
            std.debug.print("cannot read {s}: {}\n", .{ p, err });
            std.process.exit(1);
        };
        defer allocator.free(bytes);
        module = itl.load(allocator, bytes) catch |err| {
            std.debug.print("failed to load {s}: {}\n", .{ p, err });
            std.process.exit(1);
        };
    }
    if (swm_path) |p| {
        const bytes = std.fs.cwd().readFileAlloc(allocator, p, 256 << 20) catch |err| {
            std.debug.print("cannot read {s}: {}\n", .{ p, err });
            std.process.exit(1);
        };
        defer allocator.free(bytes);
        sw_module = swmod.load(allocator, bytes) catch |err| {
            std.debug.print("failed to load {s}: {}\n", .{ p, err });
            std.process.exit(1);
        };
    }
    // saved hybrid songs carry their SID columns pan-disabled — re-enable
    if (module) |m| clearSidPanMute(m, sid_channels[0..sid_chan_count]);

    // THE FILE MODE AT BOOT (s42, m64's ruling): loose .swi beside an
    // SWM AUTO-IMPORT into the module's own bank — an SWM pattern's
    // ins byte can reach nothing else, so a pool here would only ever
    // jam. CLI args and --swi-dir import (they are this launch's ask);
    // .swi a PROJECT references stay pool, so an existing .zon keeps
    // loading exactly as written. Import failure is FATAL ("if
    // possible, else fail and exit"): half an import is worse than
    // none. Every mode passes here, so --render/--resave/--dump see
    // the same bank the session would.
    var boot_swm_dirty = false;
    if (sw_module) |sm| {
        const n_named = swi_files.items.len; // cli + proj files; --swi-dir's follow
        const cap = swexport.instCap(sm.chips());
        // each import lands in the bank's FIRST BLANK slot — existing
        // W## keep their numbers (the no-renumbering rule, at boot too)
        var k: usize = 0;
        var imported: usize = 0;
        while (k < swi_pool.count()) : (k += 1) {
            if (k >= n_cli_swi and k < n_named) continue; // project-referenced
            if (swi_pool.insts[k].isBlank()) continue; // a hole keeps its number
            if (sm.addInstrument(swi_pool.insts[k]) == null) {
                std.debug.print(
                    "swi import: bank full - a {d}SID SID-Wizard holds {d} instruments and {s} is there\n",
                    .{ sm.chips(), cap, std.fs.path.basename(swm_path.?) },
                );
                std.process.exit(1);
            }
            imported += 1;
        }
        if (imported > 0) {
            boot_swm_dirty = true;
            var d: usize = swi_pool.count();
            while (d > 0) {
                d -= 1;
                if (d >= n_cli_swi and d < n_named) continue;
                poolClear(&swi_pool, allocator, d);
            }
        }
    }

    // co-play sessions greet you as ONE grid (m64): unity by default,
    // an explicit --view still wins
    if (!view_set and module != null and sw_module != null) grid = .unity;

    // .wav args import into the IT song at launch. With a loaded module
    // they land now (every mode sees them); a songless .run or
    // --dump-screen imports into its own fresh template instead.
    const wavs_pending = wav_files.items.len > 0 and module == null;
    if (wav_files.items.len > 0) {
        if (module) |m| {
            importWavs(allocator, m, wav_files.items) catch |err| {
                std.debug.print("wav import failed: {}\n", .{err});
                std.process.exit(1);
            };
        } else if (mode != .run and mode != .dump_screen and mode != .save_proj) {
            return usageError(".wav import needs an IT song (or an interactive launch)");
        }
    }

    const proj_ptr: ?*const project.Project = if (proj) |*p| p else null;

    // key layout: --keys wins; else ~/.config/duet/keys.zon; else the
    // built-in SID-Wizard layout. A broken file falls back loudly, but the
    // path is kept so reload_keys (F12) can pick up the fix live.
    var keys_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var keys_path: ?[]const u8 = keys_path_arg;
    if (keys_path == null) default_cfg: {
        var hbuf: [std.fs.max_path_bytes]u8 = undefined;
        const home = configm.homeDir(&hbuf) orelse break :default_cfg;
        const p = std.fmt.bufPrint(&keys_path_buf, "{s}/.config/duet/keys.zon", .{home}) catch
            break :default_cfg;
        std.fs.cwd().access(p, .{}) catch break :default_cfg;
        keys_path = p;
    }
    const km = if (keys_path) |kp|
        keymap.loadFile(allocator, kp) catch |err| blk: {
            std.debug.print("keys: {s}: {} — using the built-in layout\n", .{ kp, err });
            break :blk keymap.default();
        }
    else
        keymap.default();

    switch (mode) {
        .shot => |s| try runShot(allocator, s.frames, s.path, start_page, start_viz, start_bars, start_logo, start_col_view, start_ins_page, if (start_export) export_state else null, if (start_bounce) bounce_state else null, start_pcm),
        .audio_test => try runAudioTest(),
        .bench => try runBench(allocator),
        .dump => {
            // IT first when both are loaded (IT is the timing master)
            if (module) |m| {
                const text = try itd.infoText(allocator, m);
                defer allocator.free(text);
                try std.fs.File.stdout().writeAll(text);
            } else if (sw_module) |sm| {
                try dumpSwm(sm);
            } else return usageError("--dump needs a module file");
        },
        .dump_pat => |idx| {
            if (module) |m| {
                const text = try itd.patternText(allocator, m, idx);
                defer allocator.free(text);
                try std.fs.File.stdout().writeAll(text);
            } else if (sw_module) |sm| {
                try dumpSwmPattern(sm, idx);
            } else return usageError("--dump-pat needs a module file");
        },
        .swm_trace => |path| {
            const sm = sw_module orelse return usageError("--swm-trace needs a .swm file");
            try runSwmTrace(allocator, sm, path, render_seconds, subtune);
        },
        .resave => |out_path| {
            // A SW module out = the SWM writer path (load + write, the
            // round trip the corpus test pins — byte-identical for SW
            // saves). The extension must match the module's OWN chip
            // count: writing a 2SID module to `.swm` would name it a
            // 1SID file that no SID-Wizard build can open.
            if (swmod.isModuleName(out_path)) {
                const sm = sw_module orelse
                    return usageError("--resave <out.swm|.sws|.swt|.swq> needs a SW module");
                if (!std.ascii.endsWithIgnoreCase(out_path, sm.layout.ext)) {
                    std.debug.print(
                        "resave: {s} is a {d}SID module, so it must be written as {s} (not {s})\n",
                        .{ swm_path orelse "(swm)", sm.chips(), sm.layout.ext, out_path },
                    );
                    std.process.exit(1);
                }
                const bytes = sww.write(allocator, sm) catch |err| {
                    std.debug.print("resave: swm write failed: {}\n", .{err});
                    std.process.exit(1);
                };
                defer allocator.free(bytes);
                try std.fs.cwd().writeFile(.{ .sub_path = out_path, .data = bytes });
                std.debug.print("resaved {s} ({d} bytes, {d}SID) -> {s}\n", .{
                    swm_path orelse "(swm)", bytes.len, sm.chips(), out_path,
                });
                return;
            }
            // .zon out = the PROJECT round trip (session 17): load +
            // write, which is also the v1 -> v2 MIGRATION, since load()
            // resolves either shape into a Rig and save() only writes
            // v2. Lossless on purpose — the leading `//` block and the
            // .comment field both travel, so a hand-authored corpus
            // demo keeps the paragraph that explains it.
            if (std.ascii.endsWithIgnoreCase(out_path, ".zon")) {
                const pp = project_path orelse
                    return usageError("--resave <out.zon> needs a project .zon");
                const p = &(proj orelse return usageError("--resave: project not loaded"));
                const src = std.fs.cwd().readFileAlloc(allocator, pp, 1 << 20) catch
                    return usageError("--resave: cannot re-read the project");
                defer allocator.free(src);
                const was = p.version_in;
                // paths go back EXACTLY as they came in — a migration
                // changes the format, never the song's references
                project.save(allocator, out_path, .{
                    .name = p.name,
                    .author = p.author,
                    .comment = p.comment,
                    .it = p.raw_it,
                    .swm = p.raw_swm,
                    .swi = p.raw_swi,
                    .rig = p.rig,
                    // a migration changes the FORMAT, not what the file
                    // chose to say — so the field rides back exactly as
                    // it came in (IX.1)
                    .declare_it_channels = p.it_channels_declared,
                    .chan_hop = p.chan_hop,
                    .pat_hop = p.pat_hop,
                    .room = p.room,
                    .sid_mute = p.sid_mute,
                    .bounce = p.bounce,
                    .chords = p.chords[0..p.chords_len],
                    .dust_bank = p.dust_bank,
                    .dusk_bank = p.dusk_bank,
                    .header = project.leadingComment(src),
                }) catch |err| {
                    std.debug.print("resave: project write failed: {}\n", .{err});
                    std.process.exit(1);
                };
                std.debug.print("resaved {s} (v{d} -> v{d}) -> {s}  [{d} chip(s), {d} IT cols]\n", .{
                    pp, was, project.VERSION, out_path, p.rig.activeCount(), p.rig.it_channels,
                });
                return;
            }
            // .swi out = the instrument writer (session 15): the same
            // round trip, one instrument wide — 324/324 byte-identical
            if (std.ascii.endsWithIgnoreCase(out_path, ".swi")) {
                if (swi_pool.count() == 0)
                    return usageError("--resave <out.swi> needs a .swi file");
                const bytes = swiw.write(allocator, &swi_pool.insts[0]) catch |err| {
                    std.debug.print("resave: swi write failed: {}\n", .{err});
                    std.process.exit(1);
                };
                defer allocator.free(bytes);
                try std.fs.cwd().writeFile(.{ .sub_path = out_path, .data = bytes });
                std.debug.print("resaved {s} ({d} bytes) -> {s}\n", .{
                    swi_pool.names[0], bytes.len, out_path,
                });
                return;
            }
            // ANY OTHER EXTENSION IS A MISTAKE, not an IT module. The
            // IT writer used to be the fallback for everything, so
            // `--resave song.zon.tmp song.zon` cheerfully wrote a
            // 23 KB .it over what the caller plainly meant as a project
            // — the same silent-wrong-format class the SWM export got
            // told off for. Name the format or say nothing.
            if (!std.ascii.endsWithIgnoreCase(out_path, ".it"))
                return usageError("--resave <out>: the extension picks the writer " ++
                    "(.it | .swm | .swi | .zon)");
            // no module = write a fresh duet-template song — the
            // headless check that a from-scratch "untitled" is IT-kosher
            const m = module orelse try itf.Module.createEmpty(allocator, "untitled");
            defer if (module == null) m.deinit();
            const bytes = itw.write(allocator, m) catch |err| {
                std.debug.print("resave: write failed: {}\n", .{err});
                std.process.exit(1);
            };
            defer allocator.free(bytes);
            try std.fs.cwd().writeFile(.{ .sub_path = out_path, .data = bytes });
            std.debug.print("resaved {s} ({d} bytes) -> {s}\n", .{
                module_path orelse "(fresh template)", bytes.len, out_path,
            });
        },
        .save_proj => |out| {
            // songless launch = the duet template; wav/swi args land
            // inside first — one-command project creation:
            //   duet --save-project jam.zon kick.wav bass.swi
            if (module == null and sw_module == null and proj == null) {
                module = try itf.Module.createEmpty(allocator, "untitled");
                if (sid_chan_count == 0) {
                    cli_rig = templateRig(sid_model orelse .mos8580);
                    for (sidrig.homeChans(0), 0..) |ch, v| sid_channels[v] = ch;
                    sid_chan_count = 3;
                }
                if (wavs_pending) importWavs(allocator, module.?, wav_files.items) catch |err| {
                    std.debug.print("wav import failed: {}\n", .{err});
                    std.process.exit(1);
                };
            }
            const m = module orelse
                return usageError("--save-project needs an IT song (or a songless template launch)");
            var zbuf: [std.fs.max_path_bytes]u8 = undefined;
            const zon_path = if (std.ascii.endsWithIgnoreCase(out, ".zon"))
                out
            else
                try std.fmt.bufPrint(&zbuf, "{s}.zon", .{out});
            var ibuf: [std.fs.max_path_bytes]u8 = undefined;
            const it_path = try std.fmt.bufPrint(&ibuf, "{s}.it", .{zon_path[0 .. zon_path.len - 4]});
            const author = if (proj) |*p| p.author else "";
            var save_rig = cli_rig orelse
                legacyRig(sid_channels, sid_chan_count, sid_model orelse .mos8580, m.usedChannels());
            if (sid_quality) |q| save_rig.quality = q; // s64, the built-here rig too
            saveProjectFiles(allocator, m, author, swi_pool.paths[0..swi_pool.count()], save_rig, if (proj) |*p| p.chan_hop else project.DEFAULT_CHAN_HOP, if (proj) |*p| p.pat_hop else 4, if (proj) |*p| p.comment else "", if (proj) |*p| p.room else .{}, if (proj) |*p| p.sid_mute else 0, if (proj) |*p| p.bounce else .{}, if (proj) |*p| p.chords[0..p.chords_len] else &.{}, if (proj) |*p| p.dust_bank else &.{}, if (proj) |*p| p.dusk_bank else &.{}, zon_path, it_path) catch |err| {
                std.debug.print("save-project failed: {}\n", .{err});
                std.process.exit(1);
            };
            std.debug.print("saved {s} + {s}  ({d} samples, {d} swi, sid-chans {d})\n", .{
                zon_path, it_path, m.sampleCount(), swi_pool.count(), sid_chan_count,
            });
        },
        .export_swm => |out| {
            // songless launch = the duet template (bare .swi args land
            // in the pool first) — export an empty-but-valid rig
            if (module == null and proj == null and sw_module == null) {
                module = try itf.Module.createEmpty(allocator, "untitled");
                if (sid_chan_count == 0) {
                    cli_rig = templateRig(sid_model orelse .mos8580);
                    for (sidrig.homeChans(0), 0..) |ch, v| sid_channels[v] = ch;
                    sid_chan_count = 3;
                }
            }
            const m = module orelse
                return usageError("--export-swm exports SD columns from an IT song (a loaded .swm resaves via --resave)");
            if (sid_chan_count == 0)
                return usageError("--export-swm needs SID chips (--sid-channels N,N,N or a project with them)");
            // The RIG picks the format: one chip writes .swm, two .sws,
            // three .swt, four .swq — same container, the magic's fourth
            // byte carries the count. The output extension follows the
            // rig rather than the command line, so a two-chip duet can
            // never be handed out under a name that says 1SID.
            var cbuf: [swmod.MAX_TRACKS]u8 = undefined;
            const chans: []const u8 = if (cli_rig) |r|
                rigExportChannels(r, &cbuf)
            else
                sid_channels[0..sid_chan_count];
            const chips = exportChipCount(cli_rig);
            const ext = swmod.extForChips(chips);
            var obuf: [std.fs.max_path_bytes]u8 = undefined;
            const out_path = if (std.ascii.endsWithIgnoreCase(out, ext))
                out
            else
                try std.fmt.bufPrint(&obuf, "{s}{s}", .{ stripSwExt(out), ext });
            var ibuf: [40]u8 = undefined;
            const info = exportInfoLine(&ibuf, m, if (proj) |*p| p.author else "");
            var stats = swexport.Stats{};
            exportSwmFiles(allocator, m, chans, swi_pool.insts, info, if (proj) |*pp| pp.chords[0..pp.chords_len] else &.{}, out_path, &stats) catch |err| {
                printExportError(err, m.speed, swi_pool.count(), chips);
                std.process.exit(1);
            };
            std.debug.print("exported {s}  ({d}SID, {d} patterns, {d} instruments, tempo {d}, {d} notes)\n", .{
                out_path, chips, stats.patterns, swi_pool.count(), m.speed, stats.notes,
            });
            printExportNotes(&stats, m.tempo, cli_rig);
        },
        .swi_dump => {
            if (swi_pool.count() == 0)
                return usageError("--swi-dump needs .swi files (args or --swi-dir)");
            for (swi_pool.insts[0..swi_pool.count()], 0..) |*inst, idx| {
                const fname = if (idx < swi_pool.names.len) swi_pool.names[idx] else "";
                try dumpSwi(inst, fname);
            }
        },
        .dump_screen => try runDumpScreen(allocator, module, sw_module, module_path, swm_path, proj_ptr, &swi_pool, if (wavs_pending) wav_files.items else &.{}, start_page, start_viz, start_bars, sid_channels, sid_chan_count, sid_model orelse .mos8580, cli_rig, grid, start_help, start_open, start_len, start_newsw, start_undo, start_export, start_savereport, export_state, start_bounce, bounce_state, start_fx, start_swi, start_smp, start_pcm, pcm_edited, start_chords, start_tempo, start_seed, start_import, start_ins_page, start_dust_face, start_dusk_face, start_split, start_col_view, start_fx_face, &km),
        .sid_test => |maybe_wav| try runSidTest(allocator, maybe_wav, sid_model orelse .mos6581, sid_quality orelse .interpolate),
        .dust_test => |maybe_wav| try runDustTest(allocator, maybe_wav, sid_quality orelse .interpolate),
        .dusk_test => |maybe_wav| try runDuskTest(allocator, maybe_wav),
        .swi_test => |maybe_wav| try runSwiTest(allocator, maybe_wav, &swi_pool, sid_model orelse .mos8580, sid_quality orelse .interpolate),
        .render, .dust_trace, .dusk_trace => {
            // both loaded = M8 co-playback (IT is the timing master).
            // --bare is the honesty switch: the song files only, no
            // room, no saved SID mutes — exactly what a bare .it render
            // has always been (the oracle-pinned path).
            if (module == null and sw_module == null)
                return usageError("--render needs a module file");
            var spec = render.Spec{
                .sample_rate = SAMPLE_RATE,
                .max_frames = @as(u64, render_seconds) * SAMPLE_RATE,
                .fade_frames = @as(u64, render_fade) * SAMPLE_RATE,
                .subtune = subtune,
                .model = sid_model orelse .mos8580,
                .sid_mute = if (render_bare) 0 else boot_sid_mute,
                .room = if (render_bare) dsp.Room{} else (boot_room orelse dsp.Room{}),
                // chords are SONG data, not room: bare renders keep them
                .chords = boot_chords[0..boot_chords_len],
                // ... and so is DUST (--bare keeps it: the synth is the
                // song, not the room)
                .dust_bank = boot_dust_bank,
                // ... and DUSK (XIV), by the same I.4a law
                .dusk_bank = boot_dusk_bank,
            };
            if (module) |m| {
                spec.module = m;
                spec.swm = sw_module;
                if (sid_chan_count > 0) {
                    spec.rig = cli_rig orelse
                        legacyRig(sid_channels, sid_chan_count, sid_model orelse .mos8580, m.usedChannels());
                    spec.pool = swi_pool.insts;
                } else if (cli_rig) |r| {
                    // XIII: a project can carry a rig with no CHIP in it
                    // and still have something to play — DUST's slots are
                    // inventory too, and `sid_chan_count` only ever
                    // counted SID voices. Everything the job derives
                    // from the rig skips an inactive chip already, so a
                    // chipless rig changes no other road (the pool stays
                    // out: with no chip there is no hybrid to feed).
                    // XIV: DUSK slots are inventory by the same sentence.
                    if (r.dustCount() > 0 or r.duskCount() > 0) spec.rig = r;
                }
            } else spec.swm = sw_module;
            // X.2: a SW module's chips (model + pan, no channels) come
            // from the project when it named them, defaults otherwise —
            // so an offline bounce hears the same two chips the session
            // does. The either/or law keeps this off the hybrid road.
            if (sw_module) |sm| spec.rig = (cli_rig orelse sidrig.Rig.init())
                .adoptFileChips(sm.chips(), @enumFromInt(@intFromEnum(sid_model orelse sid_eng.Model.mos8580)));
            // THE SAMPLING KNOB reaches the bounce too (s64): the rig
            // carries the project's choice, and --sid-quality overrides
            // it — so an A/B of the three methods is two renders and a
            // flag, with no file edited in between. A render with no rig
            // has no chip to sample, so there is nothing to override.
            if (sid_quality) |q| {
                if (spec.rig) |*r| r.quality = q;
            }
            // M39: --bounce-block scopes this render to a row strip +
            // channel range. Masks are composed against the FINAL rig
            // (after adoptFileChips/quality), so a chip the file armed
            // is gated exactly like the popup would gate it.
            if (bounce_block_arg) |barg| {
                const m = module orelse return usageError(
                    "--bounce-block needs an IT-side module (.it/.zon) - the IT transport is the clock");
                const bb = parseBounceBlock(barg, m) catch return usageError(
                    "--bounce-block <P:R0-R1[:C0-C1]> - pattern+rows hex, channels decimal 1-based");
                var sc = render.bounceMasks(spec.rig, bb.lo, bb.hi);
                sc.pattern = bb.pat;
                sc.row0 = bb.r0;
                sc.row1 = bb.r1;
                sc.tail_frames = @intFromFloat(@max(0.0, bounce_tail_secs) *
                    @as(f32, @floatFromInt(SAMPLE_RATE)));
                spec.scope = sc;
            }
            if (mode == .dust_trace or mode == .dusk_trace) {
                // trace only: the same job renders the same samples —
                // they go to memory, and the trace(s) are the artifact
                spec.sink = .mem;
                try runTraceCli(allocator, spec, dust_trace_path, dusk_trace_path);
            } else try runRenderCli(
                allocator,
                spec,
                render_path.?,
                sid_chan_count,
                render_stems,
                dust_trace_path,
                dusk_trace_path,
            );
        },
        .run => {
            // the session OWNS the content from here on (the file
            // dialog can swap every piece); main's defers are disarmed
            // by nulling the locals after the move
            var sess = Session{
                .proj = proj,
                .module = module,
                .sw_module = sw_module,
                .swi_pool = swi_pool,
                .sid_channels = sid_channels,
                .sid_chan_count = sid_chan_count,
                .subtune = subtune,
                .undo = undo.Store.init(allocator),
            };
            proj = null;
            module = null;
            sw_module = null;
            swi_pool = .{};
            // the session chord slice points into its OWN buffer from
            // the first frame (the audio-side re-read's contract)
            sess.chords = sess.chords_buf[0..0];
            if (boot_swm_dirty) {
                // the boot import mutated the module against its file:
                // the star shows, quit warns, ^S persists the W## the
                // launch asked for
                sess.swm_dirty = true;
                sess.dirty = true;
            }
            if (module_path) |p| sess.module_path = try allocator.dupe(u8, p);
            if (swm_path) |p| sess.swm_path = try allocator.dupe(u8, p);
            if (project_path) |p| sess.proj_path = try allocator.dupe(u8, p);
            if (sess.proj) |*p| sess.setAuthor(p.author);
            // THE RIG: the project's inventory if a .zon was opened
            // (v1 files arrive already migrated into chip 0), otherwise
            // whatever --sid-channels bound. An EXPLICIT --sid-model
            // then overrides every live chip — the CLI has always won
            // over the file, and it stays one flag for the whole rig.
            if (sess.proj) |*p| {
                sess.setRig(p.rig);
                // a file that did not spell the width out gets it
                // MEASURED instead of inferred (IX.1)
                if (!p.it_channels_declared) sess.adoptItChannels();
                sess.chan_hop = p.chan_hop;
                sess.pat_hop = p.pat_hop;
                sess.room = p.room; // THE ROOM rides the .zon (M17)
                sess.sid_mute = p.sid_mute;
                sess.export_cfg = p.bounce; // ... and the bounce knobs (I.4d)
                // ... and the session chord table (s37)
                @memcpy(sess.chords_buf[0..p.chords_len], p.chords[0..p.chords_len]);
                sess.chords = sess.chords_buf[0..p.chords_len];
                swmod.computeChordBases(sess.chords, &sess.chord_bases);
                // ... and DUST's patch bank (XIII.b). An absent bank is
                // 32 default patches, which is what the session is born
                // with, so nothing to do in that case.
                adoptDustBank(&sess, p.dust_bank);
                adoptDuskBank(&sess, p.dusk_bank); // XIV — same contract
            } else sess.setRig(legacyRig(
                sess.sid_channels,
                sess.sid_chan_count,
                sid_model orelse .mos8580,
                if (sess.module) |m| m.usedChannels() else 4,
            ));
            // X.2: a SW module names its own chips — before the CLI's
            // model override runs, so `--sid-model 6581 tune.sws` reaches
            // both of them the same way it reaches a duet's rig
            if (sess.sw_module != null) adoptSwmChips(&sess);
            if (sid_model) |m| {
                for (&sess.rig.chips) |*c| {
                    if (c.model != null) c.model = @enumFromInt(@intFromEnum(m));
                }
                sess.sid_model = m;
            }
            // ... and --sid-quality wins over the .zon the same way, for
            // the same reason: the CLI is where an A/B is run from (s64)
            if (sid_quality) |q| sess.rig.quality = q;
            defer sess.deinitContent(allocator);
            // the clipboard outlives every document in the session, so
            // it is freed with the SESSION and not with the content
            defer if (sess.clip_buf.len > 0) allocator.free(sess.clip_buf);
            // a launch with no song gets the DUET TEMPLATE: an untitled
            // module with channels 05-07 reserved as SID voices 1-3 —
            // every new song is born a duet. Loose .swi args land in
            // the pool of that fresh song (hybrid wires up immediately).
            const fully_bare = sess.module == null and sess.sw_module == null and
                sess.proj == null and sess.swi_pool.count() == 0;
            // THE FIRST SCREEN (s60, m64): a launch that names NO file
            // lands on the COCKPIT, not the grid. A fresh untitled
            // duet's pattern page is an empty grid with nothing to say;
            // the project page is the one screen that answers "what am
            // I in, and what do I do next" — OPEN, the three NEW verbs,
            // the rig, the files — and the first thing most launches
            // want is to open something. Naming a file still lands you
            // on the grid, and `--page` always wins.
            if (fully_bare and !page_set) start_page = .project;
            if (sess.module == null and sess.sw_module == null and sess.proj == null) {
                sess.module = try itf.Module.createEmpty(allocator, "untitled");
                if (sess.sid_chan_count == 0) {
                    sess.setRig(templateRig(sess.sid_model));
                    sess.template_rig = true;
                }
                if (wavs_pending) {
                    importWavs(allocator, sess.module.?, wav_files.items) catch |err| {
                        std.debug.print("wav import failed: {}\n", .{err});
                        std.process.exit(1);
                    };
                    sess.dirty = true;
                }
            } else if (wavs_pending) {
                // .wav args with an SWM-only launch have nowhere to live
                return usageError(".wav import needs an IT song (SWM-only launch)");
            }
            // imports into a CLI-loaded module happened before the mode
            // switch — the in-memory song differs from its file now
            if (wav_files.items.len > 0 and !wavs_pending) sess.dirty = true;
            // the ONLY comptime fork between the two exes: which
            // presenter carries the identical session
            if (comptime frontend == .gui) {
                var fe = gui_fe.GuiFrontend.init(allocator, gui_opts) catch |err| {
                    std.debug.print("gui: frontend init failed: {}\n", .{err});
                    std.process.exit(1);
                };
                defer fe.deinit(allocator);
                try runSession(gui_fe.GuiFrontend, &fe, allocator, &sess, start_page, start_viz, start_bars, sid_model orelse .mos8580, grid, km, keys_path, start_help, start_logo or fully_bare, start_play, start_open, start_len, start_newsw, start_undo, start_export, start_savereport, export_state, start_bounce, bounce_state, start_fx, start_swi, start_smp, start_pcm, pcm_edited, start_chords, start_tempo, start_seed, start_import, start_ins_page, start_dust_face, start_dusk_face, start_split, start_col_view, start_fx_face);
            } else {
                var fe = term_fe.TermFrontend.init(allocator) catch |err| switch (err) {
                    error.TermTooSmall => return, // the message already printed
                    else => return err,
                };
                defer fe.deinit(allocator);
                try runSession(term_fe.TermFrontend, &fe, allocator, &sess, start_page, start_viz, start_bars, sid_model orelse .mos8580, grid, km, keys_path, start_help, start_logo or fully_bare, start_play, start_open, start_len, start_newsw, start_undo, start_export, start_savereport, export_state, start_bounce, bounce_state, start_fx, start_swi, start_smp, start_pcm, pcm_edited, start_chords, start_tempo, start_seed, start_import, start_ins_page, start_dust_face, start_dusk_face, start_split, start_col_view, start_fx_face);
            }
        },
    }
}

// --------------------------------------------------------- key dispatch

/// movy key event -> form-kit key (null = not a form key).
fn movyToFormKey(k: anytype) ?widgets.FormKey {
    return switch (k.type) {
        .Up => .up,
        .Down => .down,
        .Left => .left,
        .Right => .right,
        // LSDJ-style nudges on num fields (m64): ±1 / ±10
        .ShiftLeft => .{ .adjust = -1 },
        .ShiftRight => .{ .adjust = 1 },
        .ShiftUp => .{ .adjust = 10 },
        .ShiftDown => .{ .adjust = -10 },
        .Enter => .enter,
        .Escape => .esc,
        .Backspace => .backspace,
        .Char => if (k.sequence.len > 0 and k.sequence[0] >= 0x20 and k.sequence[0] < 0x7f)
            .{ .char = k.sequence[0] }
        else
            null,
        else => null,
    };
}

/// Which of one F-key's four bindings a keypress means. Only a
/// kitty/xterm modifier-parameter form (`CSI 1;5Q`, `CSI 21;2~`) ever
/// sets a flag — a legacy terminal sends the bare key and lands on the
/// last argument, which is why every modified F-key in the default
/// layout is an alternative to something typeable without one.
fn fkey(
    k: anytype,
    with_ctrl: keymap.SpecialKey,
    with_alt: keymap.SpecialKey,
    with_shift: keymap.SpecialKey,
    bare: keymap.SpecialKey,
) keymap.SpecialKey {
    if (k.ctrl) return with_ctrl;
    if (k.alt) return with_alt;
    if (k.shift) return with_shift;
    return bare;
}

/// movy key event -> keymap key (null = not bindable).
fn movyToInKey(k: anytype) ?keymap.InKey {
    return switch (k.type) {
        .Char => if (k.sequence.len > 0 and k.sequence[0] >= 0x20 and k.sequence[0] < 0x7f)
            .{ .char = k.sequence[0] }
        else
            null,
        // movy hands over the CHARACTER (kitty synth + legacy C0 both
        // normalized); guard the raw-byte form anyway. Punctuation is
        // in the space since session 24 — Ctrl+'-' / Ctrl+'=' are the
        // pattern hop — and only a kitty-protocol terminal can deliver
        // it, which is the same deal Shift+SPACE already has.
        .CtrlChar => if (k.sequence.len > 0) blk: {
            const b = k.sequence[0];
            const ch: u8 = if (b >= 1 and b <= 26) 'a' + b - 1 else b;
            break :blk if (ch >= 0x20 and ch < 0x7f) .{ .ctrl = ch } else null;
        } else null,
        // THE ALT LETTERS (XII). movy hands them over as their own
        // type, the way it always has for Ctrl+printable — so an alt
        // chord cannot be mistaken for typing on its way through the
        // cascade, and an UNBOUND one lands on nothing instead of on
        // the piano. Kitty-protocol terminals only; the SDL window
        // synthesizes the same key.
        .AltChar => if (k.sequence.len > 0 and
            k.sequence[0] >= 0x20 and k.sequence[0] < 0x7f)
            (if (k.shift)
                keymap.InKey{ .alt_shift = k.sequence[0] }
            else
                keymap.InKey{ .alt = k.sequence[0] })
        else
            null,
        // movy carries alt on F-keys since s29 (CSI 20;3~ = Alt+F9 —
        // kitty and xterm alike); legacy bare sequences leave it false.
        // s63 took the other two modifier rows for the IT F-row (^F2
        // pattern length, ^F4 the instrument library, SHIFT+F10 the
        // export): one PRECEDENCE for all twelve keys, ctrl before alt
        // before shift, so a chord with two modifiers lands on exactly
        // one binding instead of on whichever arm was written first.
        .F1 => .{ .special = fkey(k, .ctrl_f1, .alt_f1, .shift_f1, .f1) },
        .F2 => .{ .special = fkey(k, .ctrl_f2, .alt_f2, .shift_f2, .f2) },
        .F3 => .{ .special = fkey(k, .ctrl_f3, .alt_f3, .shift_f3, .f3) },
        .F4 => .{ .special = fkey(k, .ctrl_f4, .alt_f4, .shift_f4, .f4) },
        .F5 => .{ .special = fkey(k, .ctrl_f5, .alt_f5, .shift_f5, .f5) },
        .F6 => .{ .special = fkey(k, .ctrl_f6, .alt_f6, .shift_f6, .f6) },
        .F7 => .{ .special = fkey(k, .ctrl_f7, .alt_f7, .shift_f7, .f7) },
        .F8 => .{ .special = fkey(k, .ctrl_f8, .alt_f8, .shift_f8, .f8) },
        .F9 => .{ .special = fkey(k, .ctrl_f9, .alt_f9, .shift_f9, .f9) },
        .F10 => .{ .special = fkey(k, .ctrl_f10, .alt_f10, .shift_f10, .f10) },
        .F11 => .{ .special = fkey(k, .ctrl_f11, .alt_f11, .shift_f11, .f11) },
        .F12 => .{ .special = fkey(k, .ctrl_f12, .alt_f12, .shift_f12, .f12) },
        .Tab => .{ .special = .tab },
        .ShiftTab => .{ .special = .shift_tab },
        .Enter => .{ .special = .enter },
        .CtrlUp => .{ .special = .ctrl_up },
        .CtrlDown => .{ .special = .ctrl_down },
        .CtrlLeft => .{ .special = .ctrl_left },
        .CtrlRight => .{ .special = .ctrl_right },
        // ALT ON THE ARROWS (IX.2). The arrow keeps its own type and
        // carries the flag — same shape as the F-key row above, and the
        // reason there is no `.AltUp`: Ctrl and Shift already spend four
        // types each, and a third dimension would need eight more.
        .Up => if (k.alt) .{ .special = .alt_up } else null,
        .Down => if (k.alt) .{ .special = .alt_down } else null,
        .Left => if (k.alt) .{ .special = .alt_left } else null,
        .Right => if (k.alt) .{ .special = .alt_right } else null,
        else => null,
    };
}

/// Footer hint from the LIVE layout, so a reload keeps it truthful.
fn buildKeyHint(st: *hud.State, km: *const keymap.Keymap) void {
    var buf: [112]u8 = undefined;
    const s = std.fmt.bufPrint(
        &buf,
        "{s} play  {s} cont  {s} pattern  {s} stop  {s} help  {s} pat/ins  ^UP/DN",
        .{
            km.label(.play_start),   km.label(.play_resume),
            km.label(.play_pattern), km.label(.stop),
            km.label(.help),         km.label(.screen_next),
        },
    ) catch return;
    st.setKeyHint(s);
}

// ------------------------------------------------------------ transport

fn transportStart(it: ?*pl.Player, sw: ?*swplayer.SwPlayer) void {
    if (it) |p| {
        p.reset_request.store(true, .release);
        p.playing.store(true, .release);
    }
    if (sw) |p| {
        p.reset_request.store(true, .release);
        p.playing.store(true, .release);
    }
}

fn transportResume(it: ?*pl.Player, sw: ?*swplayer.SwPlayer) void {
    if (it) |p| {
        if (p.ended_atomic.load(.acquire)) p.reset_request.store(true, .release);
        p.playing.store(true, .release);
    }
    if (sw) |p| {
        if (p.ended()) p.reset_request.store(true, .release);
        p.playing.store(true, .release);
    }
}

fn transportStop(
    rig: *swrig.SidRig,
    it: ?*pl.Player,
    sw: ?*swplayer.SwPlayer,
    dust: ?*dustrack.DustRack,
    dusk: ?*duskrack.DuskRack,
) void {
    // M33: the grid's sends live exactly as long as the transport does.
    // Stopping hands the room back to the console — which is the whole
    // ownership rule in one line, and it is why the page can show an
    // automated number without ever saving one.
    if (it) |p| if (p.auto) |a| a.clear();
    if (it) |p| p.playing.store(false, .release);
    if (sw) |p| p.playing.store(false, .release);
    // the players stop calling the chip, but its last written state keeps
    // sounding — a held gate sustains forever (m64's stuck oscillator).
    // Kill it: jam voices through their own all-off (keeps the SW voice
    // state honest), the raw registers via the rig's span-aligned silence.
    rig.jam.pushAllOff();
    rig.requestSilence();
    // THE STOP KEY KILLS EVERYTHING THAT IS SOUNDING (m64, s83). Two
    // roads were still ringing after F8: a PCM jam voice holding a long
    // sample (a release lets a one-shot run to its END — you had to wait
    // it out), and every armed DUST slot (its own chip, its own release
    // tail, and a wave table that keeps scanning). Both are asked here,
    // both take it at their next span head.
    if (it) |p| p.jamPush(false, pl.JAM_KILL_ALL, 0);
    if (dust) |d| d.requestReset();
    // XIV: ... and every DUSK pool — a release tail must not outlive
    // the stop key (the silence list, DESIGN-DUSK §9).
    if (dusk) |d| d.requestReset();
}

fn transportRewind(
    rig: *swrig.SidRig,
    it: ?*pl.Player,
    sw: ?*swplayer.SwPlayer,
    dust: ?*dustrack.DustRack,
    dusk: ?*duskrack.DuskRack,
) void {
    if (it) |p| {
        p.playing.store(false, .release);
        p.reset_request.store(true, .release);
    }
    if (sw) |p| {
        p.playing.store(false, .release);
        p.reset_request.store(true, .release);
    }
    // same chip-silence as stop (the SWM reset drain silences too, but
    // hybrid SID voices and jam tails need the rig's kill as well)
    rig.jam.pushAllOff();
    rig.requestSilence();
    if (it) |p| p.jamPush(false, pl.JAM_KILL_ALL, 0);
    if (dust) |d| d.requestReset();
    if (dusk) |d| d.requestReset();
}

// -------------------------------------------------------------- renderer
// THE BOUNCE (M18): the render body lives in src/render.zig as the
// stepping RenderJob — the CLI here is one of its three callers (the
// export popup and the stems loop are the others). The wiring glue
// (LiveRig, CoPlay, wireHybrid, addSwmSids) moved there with it; the
// aliases by the imports keep the live graph reading its old names.

const ExportRun = struct {
    job: *render.Job,
    path_buf: [1024]u8 = undefined,
    path_len: usize = 0,
    /// the bar's denominator (the clock estimate under AUTO)
    total_est: u64,
    exact: bool,
    t0: i128,
    /// the parts, in order: null = the MIX, else one stem (I.4c). A
    /// mix-only bounce is a one-entry queue.
    queue: [exportedit.MAX_STRIPS + 1]?render.Solo = @splat(null),
    queue_len: u8 = 1,
    cur: u8 = 0,
    /// the base spec every part patches (path/solo/room-dynamics)
    base_spec: render.Spec = undefined,
    /// stems land here: <mix-path minus .wav>-stems/, uniquified once
    dir_buf: [1024]u8 = undefined,
    dir_len: usize = 0,
    stem_path: [1200]u8 = undefined,
    // the aggregate receipt
    files: u16 = 0,
    bytes: u64 = 0,
    peak: f32 = 0,
    clips: u64 = 0,
    gr_comp: f32 = 0,
    gr_lim: f32 = 0,
};

/// One finished render line, in the exact historical spellings — the
/// re-verify battery greps these.
fn printRenderLine(
    spec: *const render.Spec,
    st: render.Stats,
    sid_chan_count: usize,
    path: []const u8,
) void {
    const secs = @as(f64, @floatFromInt(st.frames)) /
        @as(f64, @floatFromInt(spec.sample_rate));
    if (spec.module == null) {
        const sm = spec.swm.?;
        std.debug.print("swm: rendered {d:.2}s  peak {d:.3}  fspeed {d}x  \"{s}\"  -> {s}\n", .{
            secs, st.peak, sm.header.fspeed, swmod.authorTrim(&sm.header), path,
        });
    } else if (spec.swm) |sm| {
        std.debug.print("rendered {d:.2}s  peak {d:.3}  +swm \"{s}\" {d}x  -> {s}\n", .{
            secs, st.peak, swmod.authorTrim(&sm.header), sm.header.fspeed, path,
        });
    } else if (sid_chan_count > 0) {
        std.debug.print("rendered {d:.2}s  peak {d:.3}  sid-chans {d}  -> {s}\n", .{
            secs, st.peak, sid_chan_count, path,
        });
    } else {
        std.debug.print("rendered {d:.2}s  peak {d:.3}  -> {s}\n", .{ secs, st.peak, path });
    }
    if (st.clips > 0)
        std.debug.print("  {d} clipped samples — the limiter is the honest fix\n", .{st.clips});
}

/// The CLI bounce: the mix, then (--stems) one fresh job per console
/// strip into an auto-numbered <out>-stems/ dir.
fn runRenderCli(
    allocator: std.mem.Allocator,
    spec_in: render.Spec,
    path: []const u8,
    sid_chan_count: usize,
    stems: bool,
    dust_trace_path: ?[]const u8,
    dusk_trace_path: ?[]const u8,
) !void {
    var spec = spec_in;
    spec.path = path;
    {
        const job = try render.Job.create(allocator, spec);
        defer job.destroy();
        var sink = DustTraceSink{ .allocator = allocator };
        defer sink.deinit();
        if (dust_trace_path != null) try sink.install(job);
        var ksink = DuskTraceSink{ .allocator = allocator };
        defer ksink.deinit();
        if (dusk_trace_path != null) try ksink.install(job);
        const st = try job.runToEnd();
        printRenderLine(&spec, st, sid_chan_count, path);
        // the MIX carries the trace; --stems' per-strip jobs re-render
        // and would tell the same story once per file
        if (dust_trace_path) |tp| try sink.finish(&spec, st, tp);
        if (dusk_trace_path) |tp| try ksink.finish(&spec, st, tp);
    }
    if (!stems) return;

    // the stems dir: <out>-stems/, auto-numbered, never overwriting
    var dbuf: [1024]u8 = undefined;
    var dbuf2: [1024]u8 = undefined;
    const ext = std.fs.path.extension(path);
    const d0 = try std.fmt.bufPrint(&dbuf, "{s}-stems", .{path[0 .. path.len - ext.len]});
    const dir = try render.uniquePath(&dbuf2, d0);
    try std.fs.cwd().makePath(dir);

    // the strip list in the console's own order — CH01..CHnn, then the
    // chips (mixerview.ctxOf's derivation, without the UI)
    const it_ch: u8 = if (spec.module) |m|
        (if (spec.rig) |r| r.it_channels else @intCast(@min(m.usedChannels(), 52)))
    else
        0;
    var chips: [4]bool = @splat(false);
    if (spec.rig) |r| {
        for (r.chips, 0..) |c, ci| chips[ci] = c.model != null;
    } else if (spec.swm) |sm| {
        for (0..@min(sm.chips(), 4)) |ci| chips[ci] = true;
    }

    // stems skip the master dynamics (m64's ruling: linear stages
    // superpose back to the mix, nonlinear ones lie about it)
    var stem_spec = spec;
    stem_spec.room.comp.on = false;
    stem_spec.room.lim.on = false;

    var idx: u32 = 1;
    var pbuf: [1200]u8 = undefined;
    var lbuf: [8]u8 = undefined;
    var c: u8 = 0;
    while (c < it_ch) : (c += 1) {
        const label = try std.fmt.bufPrint(&lbuf, "CH{d:0>2}", .{c + 1});
        try runStemJob(allocator, &stem_spec, dir, idx, label, .{ .chan = c }, &pbuf);
        idx += 1;
    }
    for (chips, 0..) |on, k| {
        if (!on) continue;
        const label = try std.fmt.bufPrint(&lbuf, "SID{d}", .{k + 1});
        try runStemJob(allocator, &stem_spec, dir, idx, label, .{ .chip = @intCast(k) }, &pbuf);
        idx += 1;
    }
    // ... and DUST's armed slots (XIII.b+): a slot is a whole reSID and
    // a whole strip, so it is a stem of its own — without this row the
    // synth would ride along inside every OTHER stem and the set would
    // no longer sum to the mix.
    if (spec.rig) |r| {
        if (spec.swm == null) for (r.dust, 0..) |d, k| {
            if (!d.on) continue;
            const label = try std.fmt.bufPrint(&lbuf, "DUST{d}", .{k + 1});
            try runStemJob(allocator, &stem_spec, dir, idx, label, .{ .syn = @intCast(k) }, &pbuf);
            idx += 1;
        };
        // XIV.b+ — DUSK's armed slots, the same law: a stereo stem out
        // of the strip's balance.
        if (spec.swm == null) for (r.dusk, 0..) |d, k| {
            if (!d.on) continue;
            const label = try std.fmt.bufPrint(&lbuf, "DUSK{d}", .{k + 1});
            try runStemJob(allocator, &stem_spec, dir, idx, label, .{ .dusk = @intCast(k) }, &pbuf);
            idx += 1;
        };
    }
    std.debug.print("stems: {d} wavs -> {s}/ (master comp/limiter skipped)\n", .{ idx - 1, dir });
}

fn runStemJob(
    allocator: std.mem.Allocator,
    base: *const render.Spec,
    dir: []const u8,
    idx: u32,
    label: []const u8,
    solo: render.Solo,
    pbuf: []u8,
) !void {
    var spec = base.*;
    spec.solo = solo;
    spec.path = try std.fmt.bufPrint(pbuf, "{s}/{d:0>2}-{s}.wav", .{ dir, idx, label });
    const job = try render.Job.create(allocator, spec);
    defer job.destroy();
    const st = try job.runToEnd();
    const secs = @as(f64, @floatFromInt(st.frames)) /
        @as(f64, @floatFromInt(spec.sample_rate));
    std.debug.print("  stem {d:0>2} {s}  {d:.2}s  peak {d:.3}\n", .{ idx, label, secs, st.peak });
}

/// XIII.f — THE DUST TRACE. The write funnel has carried WHO-WROTE-THAT
/// since XIII.a (`dust.Src`, per write); this is the consumer: every
/// REAL chip write (the shadow compare already ate the no-ops) as one
/// text line — absolute sample, register, value, source — plus the
/// TABLES face's write budget as a footer, dumpable at last. One block
/// per armed slot, each in its own time order: the render walks slots
/// serially, so a merged stream would interleave by span geometry
/// instead of by music — and a per-slot block diffs clean when only one
/// patch changed.
const DustTraceSink = struct {
    allocator: std.mem.Allocator,
    bufs: [dustrack.MAX]std.ArrayList(u8) = @splat(.{}),
    counts: [dustrack.MAX][SRC_COUNT]u64 = @splat(@splat(0)),
    oom: bool = false,

    const SRC_COUNT = @typeInfo(dustm.Src).@"enum".fields.len;
    const legend = blk: {
        var s: []const u8 = "# sources:";
        for (@typeInfo(dustm.Src).@"enum".fields) |f| s = s ++ " " ++ f.name;
        break :blk s ++ "\n";
    };

    fn hook(ctx: *anyopaque, t: u64, slot: u8, reg: u8, val: u8, src: dustm.Src) void {
        const self: *DustTraceSink = @ptrCast(@alignCast(ctx));
        if (slot >= dustrack.MAX) return;
        var line: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&line, "{d:>9}  ${X:0>4}=${X:0>2}  {s}\n", .{
            t, 0xD400 + @as(u32, reg), val, @tagName(src),
        }) catch return;
        self.bufs[slot].appendSlice(self.allocator, s) catch {
            self.oom = true;
            return;
        };
        self.counts[slot][@intFromEnum(src)] += 1;
    }

    /// Between Job.create and the stepping — the only moment a trace
    /// may attach (offline only; nothing live ever calls this).
    fn install(self: *DustTraceSink, job: *render.Job) !void {
        const d = job.dust orelse {
            std.debug.print(
                "dust-trace: the file arms no SYN slot — nothing DUST would write\n",
                .{},
            );
            std.process.exit(1);
        };
        d.trace_fn = DustTraceSink.hook;
        d.trace_ctx = self;
    }

    fn slotTotal(self: *const DustTraceSink, s: usize) u64 {
        var n: u64 = 0;
        for (self.counts[s]) |c| n += c;
        return n;
    }

    fn finish(
        self: *DustTraceSink,
        spec: *const render.Spec,
        st: render.Stats,
        path: []const u8,
    ) !void {
        if (self.oom) {
            std.debug.print("dust-trace: out of memory, trace incomplete — not written\n", .{});
            std.process.exit(1);
        }
        const a = self.allocator;
        const secs = @as(f64, @floatFromInt(st.frames)) /
            @as(f64, @floatFromInt(spec.sample_rate));
        var out: std.ArrayList(u8) = .{};
        defer out.deinit(a);
        var buf: [160]u8 = undefined;
        try out.appendSlice(a, "# duet --dust-trace v1\n");
        try out.appendSlice(a, try std.fmt.bufPrint(
            &buf,
            "# rendered {d:.2} s ({d} samples at {d} Hz); a line is: <sample>  <register>=<value>  <source>\n",
            .{ secs, st.frames, spec.sample_rate },
        ));
        try out.appendSlice(a, legend);
        var slots: u32 = 0;
        var total: u64 = 0;
        for (0..dustrack.MAX) |s| {
            const armed = if (spec.rig) |r| r.dust[s].on else false;
            if (!armed) continue;
            slots += 1;
            const pi: usize = if (spec.rig) |r| @min(r.dust[s].patch, dustm.PATCHES - 1) else 0;
            const p = &spec.dust_bank[pi];
            try out.appendSlice(a, try std.fmt.bufPrint(
                &buf,
                "#\n# SYN{d}  D{X:0>2} \"{s}\"\n",
                .{ s + 1, pi + 1, p.nameTrim() },
            ));
            try out.appendSlice(a, self.bufs[s].items);
            const n = self.slotTotal(s);
            total += n;
            try out.appendSlice(a, try std.fmt.bufPrint(
                &buf,
                "# SYN{d} budget: {d} writes over {d:.2} s ({d:.0}/s)\n",
                .{ s + 1, n, secs, if (secs > 0) @as(f64, @floatFromInt(n)) / secs else 0 },
            ));
            // the attribution, summed — the one-glance diff when a
            // golden pin moves
            try out.appendSlice(a, "#  ");
            inline for (@typeInfo(dustm.Src).@"enum".fields, 0..) |f, si| {
                if (self.counts[s][si] > 0) try out.appendSlice(a, try std.fmt.bufPrint(
                    &buf,
                    "  {s} {d}",
                    .{ f.name, self.counts[s][si] },
                ));
            }
            try out.appendSlice(a, "\n");
        }
        try out.appendSlice(a, try std.fmt.bufPrint(
            &buf,
            "#\n# total: {d} writes, {d} slot(s)\n",
            .{ total, slots },
        ));
        try std.fs.cwd().writeFile(.{ .sub_path = path, .data = out.items });
        std.debug.print("dust-trace: {d} writes, {d} slot(s), {d:.2}s -> {s}\n", .{
            total, slots, secs, path,
        });
    }

    fn deinit(self: *DustTraceSink) void {
        for (&self.bufs) |*b| b.deinit(self.allocator);
    }
};

/// XIV.g — THE DUSK TRACE. DUSK has no chip, so there is no register
/// stream; what the trace records instead is the NOTE ENGINE'S DECISION
/// STREAM — every discrete event that crosses the player→core seam or
/// that the engine decides on its own — as one text line: absolute
/// sample, the event in the dialect's own spelling, the road it came in
/// on (`dusk.TraceSrc`). Everything continuous (scanners, LFOs,
/// envelopes, the SVF) is a pure function of these events plus the
/// patch, and the WAV pin covers it — so a moved wav with an identical
/// trace says "the DSP side moved", and a moved trace names the event,
/// the sample and the source. Same framing as DUST's: one block per
/// armed slot, each in its own time order, budgets in the footer.
const DuskTraceSink = struct {
    allocator: std.mem.Allocator,
    bufs: [duskrack.MAX]std.ArrayList(u8) = @splat(.{}),
    counts: [duskrack.MAX][KIND_COUNT]u64 = @splat(@splat(0)),
    oom: bool = false,

    const KIND_COUNT = @typeInfo(duskm.TraceKind).@"enum".fields.len;
    const legend = blk: {
        var s: []const u8 = "# events:";
        for (@typeInfo(duskm.TraceKind).@"enum".fields) |f| s = s ++ " " ++ f.name;
        s = s ++ "\n# sources:";
        for (@typeInfo(duskm.TraceSrc).@"enum".fields) |f| s = s ++ " " ++ f.name;
        break :blk s ++ "\n";
    };

    fn hook(ctx: *anyopaque, t: u64, slot: u8, ev: duskm.TraceEv) void {
        const self: *DuskTraceSink = @ptrCast(@alignCast(ctx));
        if (slot >= duskrack.MAX) return;
        var nb: [3]u8 = undefined;
        var eb: [40]u8 = undefined;
        // the dialect's own spellings: notes as the grid writes them,
        // K##/M#/rates in hex (typed input follows the display, s48)
        const etext = switch (ev.kind) {
            .reset => std.fmt.bufPrint(&eb, "reset", .{}),
            .note => std.fmt.bufPrint(&eb, "note {s} K{X:0>2} v{d} x{d}", .{
                itf.noteText(ev.note, &nb), @as(u32, ev.a) + 1, ev.b, ev.c,
            }),
            .mute => std.fmt.bufPrint(&eb, "mute {s} K{X:0>2}", .{
                itf.noteText(ev.note, &nb), @as(u32, ev.a) + 1,
            }),
            .rel => std.fmt.bufPrint(&eb, "rel  {s}", .{itf.noteText(ev.note, &nb)}),
            .cut => std.fmt.bufPrint(&eb, "cut  {s}", .{itf.noteText(ev.note, &nb)}),
            .steal => std.fmt.bufPrint(&eb, "steal {s} x{d}", .{
                itf.noteText(ev.note, &nb), ev.c,
            }),
            .glide => std.fmt.bufPrint(&eb, "glide {s} ${X:0>2}", .{
                itf.noteText(ev.note, &nb), ev.a,
            }),
            .gate => std.fmt.bufPrint(&eb, "gate {s}", .{
                if (ev.a == 0) @as([]const u8, "keep") else "zero",
            }),
            .slide_dn => std.fmt.bufPrint(&eb, "slide dn ${X:0>2}", .{ev.a}),
            .slide_up => std.fmt.bufPrint(&eb, "slide up ${X:0>2}", .{ev.a}),
            .sfx => std.fmt.bufPrint(&eb, "sfx  M{X}", .{ev.a}),
            .zxx => std.fmt.bufPrint(&eb, "zxx  M{X}=${X:0>2}", .{ ev.a, ev.b }),
            .vel => std.fmt.bufPrint(&eb, "vel  {d}", .{ev.a}),
            .patch => std.fmt.bufPrint(&eb, "patch K{X:0>2}", .{@as(u32, ev.a) + 1}),
            .wait => std.fmt.bufPrint(&eb, "wait {d}t", .{ev.a}),
        } catch return;
        var line: [80]u8 = undefined;
        const s = std.fmt.bufPrint(&line, "{d:>9}  {s:<20}  {s}\n", .{
            t, etext, @tagName(ev.src),
        }) catch return;
        self.bufs[slot].appendSlice(self.allocator, s) catch {
            self.oom = true;
            return;
        };
        self.counts[slot][@intFromEnum(ev.kind)] += 1;
    }

    /// Between Job.create and the stepping — the only moment a trace
    /// may attach (offline only; nothing live ever calls this).
    fn install(self: *DuskTraceSink, job: *render.Job) !void {
        const d = job.dusk orelse {
            std.debug.print(
                "dusk-trace: the file arms no DUSK slot — nothing to trace\n",
                .{},
            );
            std.process.exit(1);
        };
        for (0..duskrack.MAX) |s| {
            if (!d.on[s]) continue;
            d.slots[s].trace_fn = DuskTraceSink.hook;
            d.slots[s].trace_ctx = self;
            d.slots[s].trace_slot = @intCast(s);
        }
    }

    fn slotTotal(self: *const DuskTraceSink, s: usize) u64 {
        var n: u64 = 0;
        for (self.counts[s]) |c| n += c;
        return n;
    }

    fn finish(
        self: *DuskTraceSink,
        spec: *const render.Spec,
        st: render.Stats,
        path: []const u8,
    ) !void {
        if (self.oom) {
            std.debug.print("dusk-trace: out of memory, trace incomplete — not written\n", .{});
            std.process.exit(1);
        }
        const a = self.allocator;
        const secs = @as(f64, @floatFromInt(st.frames)) /
            @as(f64, @floatFromInt(spec.sample_rate));
        var out: std.ArrayList(u8) = .{};
        defer out.deinit(a);
        var buf: [160]u8 = undefined;
        try out.appendSlice(a, "# duet --dusk-trace v1\n");
        try out.appendSlice(a, try std.fmt.bufPrint(
            &buf,
            "# rendered {d:.2} s ({d} samples at {d} Hz); a line is: <sample>  <event>  <source>\n",
            .{ secs, st.frames, spec.sample_rate },
        ));
        try out.appendSlice(a, legend);
        var slots: u32 = 0;
        var total: u64 = 0;
        for (0..duskrack.MAX) |s| {
            const armed = if (spec.rig) |r| r.dusk[s].on else false;
            if (!armed) continue;
            slots += 1;
            const pi: usize = if (spec.rig) |r| @min(r.dusk[s].patch, duskm.PATCHES - 1) else 0;
            const p = &spec.dusk_bank[pi];
            try out.appendSlice(a, try std.fmt.bufPrint(
                &buf,
                "#\n# DUSK{d}  K{X:0>2} \"{s}\"\n",
                .{ s + 1, pi + 1, p.nameTrim() },
            ));
            try out.appendSlice(a, self.bufs[s].items);
            const n = self.slotTotal(s);
            total += n;
            try out.appendSlice(a, try std.fmt.bufPrint(
                &buf,
                "# DUSK{d} budget: {d} events over {d:.2} s ({d:.0}/s)\n",
                .{ s + 1, n, secs, if (secs > 0) @as(f64, @floatFromInt(n)) / secs else 0 },
            ));
            // the attribution, summed by EVENT — the one-glance diff
            // when a golden pin moves
            try out.appendSlice(a, "#  ");
            inline for (@typeInfo(duskm.TraceKind).@"enum".fields, 0..) |f, ki| {
                if (self.counts[s][ki] > 0) try out.appendSlice(a, try std.fmt.bufPrint(
                    &buf,
                    "  {s} {d}",
                    .{ f.name, self.counts[s][ki] },
                ));
            }
            try out.appendSlice(a, "\n");
        }
        try out.appendSlice(a, try std.fmt.bufPrint(
            &buf,
            "#\n# total: {d} events, {d} slot(s)\n",
            .{ total, slots },
        ));
        try std.fs.cwd().writeFile(.{ .sub_path = path, .data = out.items });
        std.debug.print("dusk-trace: {d} events, {d} slot(s), {d:.2}s -> {s}\n", .{
            total, slots, secs, path,
        });
    }

    fn deinit(self: *DuskTraceSink) void {
        for (&self.bufs) |*b| b.deinit(self.allocator);
    }
};

/// --dust-trace / --dusk-trace without --render: the SAME job renders
/// the same samples (into memory — a trace must be what a render does,
/// not a second engine), and the trace(s) are the artifact.
fn runTraceCli(
    allocator: std.mem.Allocator,
    spec: render.Spec,
    dust_path: ?[]const u8,
    dusk_path: ?[]const u8,
) !void {
    const job = try render.Job.create(allocator, spec);
    defer job.destroy();
    var sink = DustTraceSink{ .allocator = allocator };
    defer sink.deinit();
    if (dust_path != null) try sink.install(job);
    var ksink = DuskTraceSink{ .allocator = allocator };
    defer ksink.deinit();
    if (dusk_path != null) try ksink.install(job);
    const st = try job.runToEnd();
    if (dust_path) |tp| try sink.finish(&job.spec, st, tp);
    if (dusk_path) |tp| try ksink.finish(&job.spec, st, tp);
}

/// M39: the --bounce-block spec, parsed against the loaded module.
/// Pattern + rows are HEX (the grid's own addresses, s48's law);
/// channels are DECIMAL 1-based (the console's numbering); channels
/// omitted = all 64. Rows are inclusive and clamp to the pattern's
/// end; a backwards range is an error, never a silent swap.
const BounceBlockArg = struct { pat: u16, r0: u16, r1: u16, lo: usize, hi: usize };

fn parseBounceBlock(arg: []const u8, m: *const itf.Module) !BounceBlockArg {
    var it = std.mem.splitScalar(u8, arg, ':');
    const p_s = it.next() orelse return error.BadSpec;
    const r_s = it.next() orelse return error.BadSpec;
    const c_s = it.next();
    if (it.next() != null) return error.BadSpec;
    const pat = std.fmt.parseUnsigned(u16, p_s, 16) catch return error.BadSpec;
    if (pat >= m.patterns.len) return error.BadSpec;
    var rit = std.mem.splitScalar(u8, r_s, '-');
    const r0s = rit.next() orelse return error.BadSpec;
    const r1s = rit.next() orelse return error.BadSpec;
    if (rit.next() != null) return error.BadSpec;
    const r0 = std.fmt.parseUnsigned(u16, r0s, 16) catch return error.BadSpec;
    var r1 = std.fmt.parseUnsigned(u16, r1s, 16) catch return error.BadSpec;
    if (r1 < r0) return error.BadSpec;
    const rows: u16 = @intCast(m.patterns[pat].rows);
    if (r0 >= rows) return error.BadSpec;
    if (r1 >= rows) r1 = rows - 1;
    var lo: usize = 0;
    var hi: usize = sidrig.MAX_CHANNELS - 1;
    if (c_s) |cs| {
        var cit = std.mem.splitScalar(u8, cs, '-');
        const c0s = cit.next() orelse return error.BadSpec;
        const c1s = cit.next() orelse return error.BadSpec;
        if (cit.next() != null) return error.BadSpec;
        const c0 = std.fmt.parseUnsigned(u8, c0s, 10) catch return error.BadSpec;
        const c1 = std.fmt.parseUnsigned(u8, c1s, 10) catch return error.BadSpec;
        if (c0 == 0 or c1 < c0 or c1 > sidrig.MAX_CHANNELS) return error.BadSpec;
        lo = c0 - 1;
        hi = c1 - 1;
    }
    return .{ .pat = pat, .r0 = r0, .r1 = r1, .lo = lo, .hi = hi };
}

/// "185" or "3:05" — the LENGTH flag's two spellings (M18).
fn parseSeconds(s: []const u8) !u32 {
    if (std.mem.indexOfScalar(u8, s, ':')) |k| {
        const mm = try std.fmt.parseInt(u32, s[0..k], 10);
        const ss = try std.fmt.parseInt(u32, s[k + 1 ..], 10);
        if (ss >= 60) return error.InvalidCharacter;
        return mm * 60 + ss;
    }
    return std.fmt.parseInt(u32, s, 10);
}

/// ^E / the cockpit button: freeze the facts the popup teaches from
/// (the transport stops at RENDER, the popup is modal — nothing can
/// change underneath) and open SETUP.
fn channelHasCells(m: *const itf.Module, chan: usize) bool {
    return m.channelHasCells(chan); // the walk lives on the module (IX.3)
}

fn openExportPopup(sess: *Session, st: *hud.State) void {
    var est: u32 = 0;
    if (sess.module) |m| {
        const tl = songview.timelineOf(m, sess.rig.sdMask());
        est = @intFromFloat(@max(0, tl.total));
    }
    var any_strip = false;
    for (sess.strip_mute) |b| any_strip = any_strip or b;
    const name_src: []const u8 = if (sess.proj_path) |p|
        std.fs.path.stem(p)
    else if (sess.module_path) |p|
        std.fs.path.stem(p)
    else if (sess.swm_path) |p|
        std.fs.path.stem(p)
    else
        "untitled";
    var ctx = exportedit.OpenCtx{
        .name = name_src,
        .est_secs = est,
        .swm_only = sess.module == null,
        .room_armed = !sess.room.virgin(),
        .glances_live = sess.solo_chans != 0 or sess.solo_strips != 0 or any_strip,
    };
    // the console's strip list, the checklist's rows (mixerview.ctxOf's
    // derivation): CH strips, then the chips
    if (sess.module) |m| {
        const itch: usize = @min(sess.rig.it_channels, 52);
        for (0..itch) |c| {
            ctx.strips[ctx.strip_count] = .{
                .kind = .chan,
                .idx = @intCast(c),
                .muted = m.chan_pan[c] & 128 != 0,
                .empty = !channelHasCells(m, c),
            };
            ctx.strip_count += 1;
        }
        if (sess.sw_module == null) {
            for (sess.rig.chips, 0..) |ch, k| {
                if (ch.model == null) continue;
                ctx.strips[ctx.strip_count] = .{ .kind = .chip, .idx = @intCast(k) };
                ctx.strip_count += 1;
            }
            // XIII.b+ — an armed DUST slot is a strip, so it is a stem
            // row: a whole reSID cannot ride along inside somebody
            // else's file. Its column decides `empty` the way a PCM
            // channel's does, and its MUTE is the console's glance.
            for (sess.rig.dust, 0..) |d, k| {
                if (!d.on) continue;
                const ch: usize = sidrig.DUST_BASE + k;
                ctx.strips[ctx.strip_count] = .{
                    .kind = .syn,
                    .idx = @intCast(k),
                    .muted = sess.strip_mute[mixedit.synStripIndex(@intCast(k))],
                    .empty = !channelHasCells(m, ch),
                };
                ctx.strip_count += 1;
            }
            // XIV.b+ — and DUSK's armed slots, the same law (B8's
            // birth-mask gets its rows at last).
            for (sess.rig.dusk, 0..) |d, k| {
                if (!d.on) continue;
                const ch: usize = sidrig.DUSK_BASE + k;
                ctx.strips[ctx.strip_count] = .{
                    .kind = .dusk,
                    .idx = @intCast(k),
                    .muted = sess.strip_mute[mixedit.duskStripIndex(@intCast(k))],
                    .empty = !channelHasCells(m, ch),
                };
                ctx.strip_count += 1;
            }
        } else if (sess.sw_module) |sm| {
            for (0..@min(sm.chips(), 4)) |k| {
                ctx.strips[ctx.strip_count] = .{ .kind = .chip, .idx = @intCast(k) };
                ctx.strip_count += 1;
            }
        }
    } else if (sess.sw_module) |sm| {
        for (0..@min(sm.chips(), 4)) |k| {
            ctx.strips[ctx.strip_count] = .{ .kind = .chip, .idx = @intCast(k) };
            ctx.strip_count += 1;
        }
    }
    st.exp.open(ctx);
    // the resting knobs (I.4d): the .zon remembers the last bounce
    const cfg = &sess.export_cfg;
    if (cfg.seconds != 0) {
        st.exp.len_secs = @min(cfg.seconds, 99 * 60 + 59);
        st.exp.len_auto = false;
    }
    st.exp.fade_secs = @min(cfg.fade, 30);
    st.exp.with_room = !cfg.bare;
    st.exp.format = if (cfg.float32) .float32 else .pcm16;
    st.exp.write_mode = @enumFromInt(@min(cfg.write, 2));
    if (cfg.stems_len > 0) {
        var sel: u64 = 0;
        for (cfg.stems[0..cfg.stems_len]) |sp| {
            if (sp == 0 or sp > st.exp.ctx.strip_count) continue;
            sel |= @as(u64, 1) << @intCast(sp - 1);
        }
        if (sel != 0) st.exp.stems_sel = sel;
    }
    st.export_popup = true;
}

/// The synthesized RUNNING/DONE faces for --dump-screen/--shot (the
/// env-dot precedent: a twin the headless eye can see).
fn exportTwinPhase(st: *hud.State, phase: exportedit.Phase) void {
    const est: u64 = @max(1, st.exp.ctx.est_secs);
    switch (phase) {
        .setup => {},
        .running => {
            st.exp.phase = .running;
            const total: u64 = est * SAMPLE_RATE;
            st.exp.run = .{
                .total_frames = total,
                .exact = false,
                .frames = total * 38 / 100,
                .xrt = 22.4,
                .stem_idx = 4,
                .stem_count = 9,
            };
            st.exp.run.setStemLabel("CH04");
            for (0..exportedit.ENV_W) |i| {
                const ph = @as(f32, @floatFromInt(i)) / 6.0;
                st.exp.run.env[i] = @intFromFloat((0.28 + 0.55 * @abs(@sin(ph))) * 255.0);
            }
        },
        .done => {
            st.exp.phase = .done;
            st.exp.rc = .{
                .ok = true,
                .frames = est * SAMPLE_RATE,
                .peak = 0.89,
                .clips = 0,
                .gr_comp_db = 3.1,
                .gr_lim_db = 0.4,
                .files = 1,
                .xrt = 22.4,
            };
            st.exp.rc.bytes = 44 + st.exp.rc.frames * 4;
        },
        .failed => {
            st.exp.phase = .failed;
            st.exp.rc.setMessage("AccessDenied");
        },
    }
}

fn failExport(st: *hud.State, e: anyerror) void {
    st.exp.phase = .failed;
    st.exp.rc = .{};
    st.exp.rc.setMessage(@errorName(e));
}

fn partLabel(er: *const ExportRun, buf: *[8]u8) []const u8 {
    if (er.queue[er.cur]) |solo| {
        return switch (solo) {
            .chan => |c| std.fmt.bufPrint(buf, "CH{d:0>2}", .{c + 1}) catch "CH??",
            .chip => |k| std.fmt.bufPrint(buf, "SID{d}", .{k + 1}) catch "SID?",
            // the stem files wear the s93 names too
            .syn => |k| std.fmt.bufPrint(buf, "DUST{d}", .{k + 1}) catch "DUST",
            .dusk => |k| std.fmt.bufPrint(buf, "DUSK{d}", .{k + 1}) catch "DUSK",
        };
    }
    return "MIX";
}

/// Build the job for the queue's current part: the MIX takes the base
/// spec whole; a stem takes a solo mask, the master dynamics OFF
/// (m64's ruling - linear stages superpose, nonlinear ones lie), and
/// its numbered file inside the stems dir.
fn startPartJob(allocator: std.mem.Allocator, er: *ExportRun) !*render.Job {
    var spec = er.base_spec;
    if (er.queue[er.cur]) |solo| {
        spec.solo = solo;
        spec.room.comp.on = false;
        spec.room.lim.on = false;
        var lb: [8]u8 = undefined;
        const lab = partLabel(er, &lb);
        const stem_no: u8 = er.cur + 1 - @as(u8, if (er.queue[0] == null) 1 else 0);
        spec.path = try std.fmt.bufPrint(&er.stem_path, "{s}/{d:0>2}-{s}.wav", .{
            er.dir_buf[0..er.dir_len], stem_no, lab,
        });
    }
    return render.Job.create(allocator, spec);
}

/// RENDER pressed: resolve the never-overwrite path beside the song,
/// snapshot the honesty choice into a Spec, create the job. The
/// popup's virgin-room bounce and --render are the same RenderJob —
/// that identity IS the honesty pin.
fn startExport(allocator: std.mem.Allocator, sess: *Session, st: *hud.State) void {
    const ex = &st.exp;
    const anchor: ?[]const u8 = sess.proj_path orelse sess.module_path orelse sess.swm_path;
    const dir: []const u8 = if (anchor) |a| (std.fs.path.dirname(a) orelse ".") else ".";
    const er = allocator.create(ExportRun) catch |e| return failExport(st, e);
    er.* = .{ .job = undefined, .total_est = 0, .exact = true, .t0 = std.time.nanoTimestamp() };
    var nbuf: [1024]u8 = undefined;
    const want = std.fmt.bufPrint(&nbuf, "{s}/{s}.wav", .{
        dir, std.mem.trim(u8, ex.nameSlice(), " "),
    }) catch {
        allocator.destroy(er);
        return failExport(st, error.NameTooLong);
    };
    const uniq = render.uniquePath(&er.path_buf, want) catch |e| {
        allocator.destroy(er);
        return failExport(st, e);
    };
    if (uniq.ptr != &er.path_buf) @memcpy(er.path_buf[0..uniq.len], uniq);
    er.path_len = uniq.len;

    const cap: u64 = @as(u64, ex.capSecs()) * SAMPLE_RATE;
    const spec = render.Spec{
        .sample_rate = SAMPLE_RATE,
        .path = er.path_buf[0..er.path_len],
        .format = ex.format,
        .max_frames = cap,
        .fade_frames = @as(u64, ex.fade_secs) * SAMPLE_RATE,
        .module = sess.module,
        .swm = sess.sw_module,
        .subtune = sess.subtune,
        .pool = sess.swi_pool.insts,
        // X.2: the rig is the session's chip INVENTORY in every shape,
        // so it always rides — the job reads it as the hybrid's binding
        // when there is no module, and as the module's models+pans when
        // there is (the either/or law, restated in render.Job)
        .rig = sess.rig,
        .model = sess.sid_model,
        .sid_mute = if (ex.with_room) sess.sid_mute else 0,
        .room = if (ex.with_room) sess.room else .{},
        .chords = sess.chords, // song data: the honesty switch keeps them
        // XIII: DUST is the SONG, not the room — `--bare` keeps it, and
        // the bank rides by value so a bounce is a pure function of it.
        // BOTH banks, always as a pair (the s93 dustCount/duskCount
        // lesson): this line missing was XIV.a's own I.4a — the popup
        // bounce rendered every K## as the DEFAULT patch while the CLI
        // road carried the real bank.
        .dust_bank = sess.dust_bank,
        .dusk_bank = sess.dusk_bank,
    };
    er.exact = !ex.len_auto;
    er.total_est = if (ex.len_auto and ex.ctx.est_secs > 0)
        @as(u64, ex.ctx.est_secs) * SAMPLE_RATE
    else
        cap;
    er.base_spec = spec;

    // the queue (I.4c): MIX unless stems-only, then every ticked strip
    er.queue_len = 0;
    if (ex.write_mode != .stems) {
        er.queue[er.queue_len] = null;
        er.queue_len += 1;
    }
    if (ex.write_mode != .mix) {
        if (ex.selCount() == 0) {
            allocator.destroy(er);
            return failExport(st, error.NoStemsTicked);
        }
        for (0..ex.ctx.strip_count) |i| {
            if (ex.stems_sel >> @intCast(i) & 1 == 0) continue;
            const sp = ex.ctx.strips[i];
            er.queue[er.queue_len] = switch (sp.kind) {
                .chan => .{ .chan = sp.idx },
                .chip => .{ .chip = sp.idx },
                .syn => .{ .syn = sp.idx },
                .dusk => .{ .dusk = sp.idx },
            };
            er.queue_len += 1;
        }
        // the stems dir: <mix name>-stems/, numbered, made now
        var dbuf: [1024]u8 = undefined;
        const d0 = std.fmt.bufPrint(&dbuf, "{s}-stems", .{
            er.path_buf[0 .. er.path_len - 4],
        }) catch {
            allocator.destroy(er);
            return failExport(st, error.NameTooLong);
        };
        const du = render.uniquePath(&er.dir_buf, d0) catch |e| {
            allocator.destroy(er);
            return failExport(st, e);
        };
        if (du.ptr != &er.dir_buf) @memcpy(er.dir_buf[0..du.len], du);
        er.dir_len = du.len;
        std.fs.cwd().makePath(er.dir_buf[0..er.dir_len]) catch |e| {
            allocator.destroy(er);
            return failExport(st, e);
        };
    }

    er.job = startPartJob(allocator, er) catch |e| {
        allocator.destroy(er);
        return failExport(st, e);
    };
    // remember the knobs (I.4d): the settings that BOUNCE are the ones
    // worth keeping; the stems ticks save only when they differ from
    // the derived default, so the file stays clean
    var ncfg = project.ExportCfg{
        .seconds = if (ex.len_auto) 0 else ex.len_secs,
        .fade = ex.fade_secs,
        .bare = !ex.with_room,
        .float32 = ex.format == .float32,
        .write = @intFromEnum(ex.write_mode),
    };
    if (ex.write_mode != .mix) {
        var def: u64 = 0;
        for (0..ex.ctx.strip_count) |i| {
            const sp = ex.ctx.strips[i];
            if (!sp.muted and !sp.empty) def |= @as(u64, 1) << @intCast(i);
        }
        if (ex.stems_sel != def) {
            for (0..ex.ctx.strip_count) |i| {
                if (ex.stems_sel >> @intCast(i) & 1 == 0) continue;
                ncfg.stems[ncfg.stems_len] = @intCast(i + 1);
                ncfg.stems_len += 1;
            }
        }
    }
    if (!std.meta.eql(ncfg, sess.export_cfg)) {
        sess.export_cfg = ncfg;
        sess.dirty = true;
        st.dirty = true;
    }

    sess.export_run = er;
    ex.phase = .running;
    ex.run = .{ .total_frames = er.total_est, .exact = er.exact, .t0_ns = er.t0 };
    if (er.queue_len > 1) {
        ex.run.stem_count = er.queue_len;
        ex.run.stem_idx = 1;
        var lb: [8]u8 = undefined;
        ex.run.setStemLabel(partLabel(er, &lb));
    }
}

/// ^B — bounce the SELECTED P## as a .wav beside the song (I.4d, the
/// editor-road rider): raw PCM at its own c5speed, BYTE-EXACT
/// (appendRaw16 — no f32 detour), never overwrites. The receipt is
/// the status line.
fn exportSampleWav(sess: *Session, st: *hud.State) void {
    var buf: [200]u8 = undefined;
    const smp = smpTarget(sess, st) orelse {
        // an SWM-only session has no P## to select AT ALL, so "select
        // one first" pointed at a list that is not in this session
        st.setStatus(if (sess.module == null)
            "EXPORT SAMPLE: no IT song here - PCM samples live in an .it"
        else
            "EXPORT SAMPLE: select a P## on the instruments page first");
        return;
    };
    if (!smp.flags.has_data or smp.length == 0 or smp.data.len == 0) {
        st.setStatus("EXPORT SAMPLE: this P## has no data");
        return;
    }
    // the name: the sample's own, path-safe, or its slot number
    var snbuf: [32]u8 = undefined;
    var snlen: usize = 0;
    for (smp.name) |ch| {
        if (ch == '/' or ch == 0) continue;
        if (snlen >= snbuf.len) break;
        snbuf[snlen] = ch;
        snlen += 1;
    }
    const clean = std.mem.trim(u8, snbuf[0..snlen], " ");
    const anchor: ?[]const u8 = sess.proj_path orelse sess.module_path orelse sess.swm_path;
    const dir: []const u8 = if (anchor) |a| (std.fs.path.dirname(a) orelse ".") else ".";
    var nbuf: [1024]u8 = undefined;
    const want = (if (clean.len > 0)
        std.fmt.bufPrint(&nbuf, "{s}/{s}.wav", .{ dir, clean })
    else
        std.fmt.bufPrint(&nbuf, "{s}/p{d:0>2}.wav", .{
            dir, (st.smpSelIdx() orelse 0) + 1,
        })) catch {
        st.setStatus("EXPORT SAMPLE: the path is too long");
        return;
    };
    var ubuf: [1024]u8 = undefined;
    const path = render.uniquePath(&ubuf, want) catch |e| {
        st.setStatus(std.fmt.bufPrint(&buf, "EXPORT SAMPLE failed: {}", .{e}) catch "EXPORT SAMPLE failed");
        return;
    };
    var w = wav.streamBegin(path, smp.c5speed, .pcm16, smp.channels) catch |e| {
        st.setStatus(std.fmt.bufPrint(&buf, "EXPORT SAMPLE failed: {}", .{e}) catch "EXPORT SAMPLE failed");
        return;
    };
    const write_ok = blk: {
        w.appendRaw16(smp.data) catch break :blk false;
        w.finish() catch break :blk false;
        break :blk true;
    };
    if (!write_ok) {
        w.discard();
        std.fs.cwd().deleteFile(path) catch {};
        st.setStatus("EXPORT SAMPLE failed: write error - nothing was written");
        return;
    }
    const secs = @as(f64, @floatFromInt(smp.length)) /
        @as(f64, @floatFromInt(@max(1, smp.c5speed)));
    st.setStatus(std.fmt.bufPrint(&buf, "bounced {s}  ({d:.2}s  {d} Hz  {s})", .{
        std.fs.path.basename(path),
        secs,
        smp.c5speed,
        @as([]const u8, if (smp.channels == 2) "stereo" else "mono"),
    }) catch "bounced the sample");
}

/// Armed-ESC fired: the partial file dies, completed work stays, the
/// receipt says so. Nothing half-written survives (M18).
fn abortExport(allocator: std.mem.Allocator, sess: *Session, st: *hud.State) void {
    if (sess.export_run) |er| {
        er.job.abortDelete();
        er.job.destroy();
        allocator.destroy(er);
        sess.export_run = null;
    }
    st.exp.rc = .{ .aborted = true };
    st.exp.rc.setMessage("aborted - nothing written");
    st.exp.phase = .done;
}

// ---------------------------------------------- M39 THE BLOCK BOUNCE
// ^B on the pattern page: render the mark to a preview buffer, SPACE
// auditions it, [WRITE WAV] lands it beside the song, [WRITE P##] in
// an IT sample slot. The render is export's own machinery scoped by
// render.BlockScope; the popup auto-renders (open and every render
// knob change), so there is never a stale preview to explain.

const BounceRun = struct {
    job: *render.Job,
    est_frames: u64,
    t0: i128,
};

/// The resting knobs — session-remembered (a .zon block is a rider).
const BounceCfg = struct {
    with_room: bool = true,
    tail: bounceedit.Tail = .off,
    format: wav.Format = .pcm16,
    chans: bounceedit.Chans = .stereo,
    loop: bool = false,
};

/// ^B with the pattern page up. Needs the IT-side transport (it is
/// the block's clock); an SWM-only session bounces whole with ^E.
/// No mark = the cursor's side, auto-marked (the ^P picker's rule).
fn bounceOpen(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    rig: *swrig.SidRig,
) void {
    const m = sess.module orelse {
        st.setStatus("BOUNCE: no IT-side transport here - an SWM-only session bounces whole with ^E");
        return;
    };
    st.bounce_marked = false;
    if (!st.sel.on) {
        st.sel.markColumn(st.selGrid(), st.selCursor());
        st.sel.markColumn(st.selGrid(), st.selCursor());
        st.sel.pat = st.pattern_idx;
        st.bounce_marked = true;
    }
    const g = st.selGrid();
    const r = st.sel.rect(g) orelse {
        st.setStatus("BOUNCE: no block - ALT+B marks one, ALT+D ladders one");
        return;
    };
    // THE COLUMN MAP: the mark lives in view COLUMNS; the masks live
    // in pattern CHANNELS (chanLo/chanHi are still columns — colChan
    // is the one lawful crossing). An SW-track column has no channel:
    // that block belongs to the SWM transport, which the IT clock
    // cannot bounce.
    const c_lo = st.colChan(r.chanLo()) orelse {
        st.setStatus("BOUNCE: that block is the SWM side's - it bounces whole with ^E");
        return;
    };
    const c_hi = st.colChan(r.chanHi()) orelse {
        st.setStatus("BOUNCE: that block is the SWM side's - it bounces whole with ^E");
        return;
    };
    const pat: u16 = @intCast(@min(st.sel.pat, m.patterns.len - 1));
    const rows: u16 = @intCast(m.patterns[pat].rows);
    const row0: u16 = @intCast(@min(r.row0, rows - 1));
    const row1: u16 = @intCast(@min(r.row1, rows - 1));

    // the default name: "<song>-p<pat>", the export anchor's stem
    const name_src: []const u8 = if (sess.proj_path) |p|
        std.fs.path.stem(p)
    else if (sess.module_path) |p|
        std.fs.path.stem(p)
    else
        "bounce";
    var nbuf: [40]u8 = undefined;
    const name = std.fmt.bufPrint(&nbuf, "{s}-p{x:0>2}", .{ name_src, pat }) catch "bounce";

    var ctx = bounceedit.OpenCtx{
        .name = name,
        .pattern = pat,
        .row0 = row0,
        .row1 = row1,
        .ch_lo = @intCast(c_lo),
        .ch_hi = @intCast(c_hi),
        // the mark's own dialect names the family — the wall law
        // guarantees one kind per run, and a free-form rig can bind
        // SD to ANY channel, so channel-number heuristics would lie
        .fam = switch (g.kindOf(r.chanLo())) {
            .it => .it,
            .sd => .sd,
            .syn => .syn,
            .dusk => .dusk,
        },
        .has_module = true,
        .first_blank = if (m.firstBlankSample()) |i| @intCast(i + 1) else 0,
        .est_frames = @max(1, @as(u64, row1 - row0 + 1) * m.speed *
            (@as(u64, SAMPLE_RATE) * 5) / (@as(u64, @max(m.tempo, 1)) * 2)),
    };
    for (m.samples, 0..) |*smp, i| {
        if (i >= 255) break;
        if (!smp.isBlank()) ctx.occ[i / 64] |= @as(u64, 1) << @intCast(i % 64);
    }
    st.bnc.open(ctx, .{
        .with_room = sess.bounce_cfg.with_room,
        .tail = sess.bounce_cfg.tail,
        .format = sess.bounce_cfg.format,
        .chans = sess.bounce_cfg.chans,
        .loop = sess.bounce_cfg.loop,
    });
    bounceSyncSlotName(sess, st);
    st.bounce_popup = true;
    // the popup is a listening room: the band stops at the door
    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    startBounceJob(allocator, sess, st);
}

/// Build and launch the scoped job — at open and at every render-knob
/// change (ROOM/TAIL). The masks are the mark's; the saved sid_mute
/// stays out entirely: a SELECTED channel always sounds (the mark is
/// an explicit gesture), a non-selected one never does.
fn startBounceJob(allocator: std.mem.Allocator, sess: *Session, st: *hud.State) void {
    const bs = &st.bnc;
    bounceFreeRun(allocator, sess);
    var sc = render.bounceMasks(sess.rig, bs.ctx.ch_lo, bs.ctx.ch_hi);
    sc.pattern = bs.ctx.pattern;
    sc.row0 = bs.ctx.row0;
    sc.row1 = bs.ctx.row1;
    sc.tail_frames = bs.tail.frames(SAMPLE_RATE);
    const est = bs.ctx.est_frames;
    // the belt behind the row law: 4x the row math + the tail, capped
    // at the 10:00 safety cap every render carries
    const cap: u64 = @min(
        @max(est * 4, SAMPLE_RATE) + sc.tail_frames + SAMPLE_RATE,
        @as(u64, 600) * SAMPLE_RATE + sc.tail_frames,
    );
    const spec = render.Spec{
        .sample_rate = SAMPLE_RATE,
        .sink = .mem,
        .max_frames = cap,
        .module = sess.module,
        .swm = sess.sw_module,
        .subtune = sess.subtune,
        .pool = sess.swi_pool.insts,
        .rig = sess.rig,
        .model = sess.sid_model,
        .sid_mute = 0, // the mark IS the mute law here
        .room = if (bs.with_room) sess.room else .{},
        .chords = sess.chords,
        .dust_bank = sess.dust_bank,
        .dusk_bank = sess.dusk_bank,
        .scope = sc,
    };
    const br = allocator.create(BounceRun) catch {
        bs.phase = .failed;
        bs.setMessage("out of memory");
        return;
    };
    br.* = .{ .job = undefined, .est_frames = est, .t0 = std.time.nanoTimestamp() };
    br.job = render.Job.create(allocator, spec) catch |e| {
        allocator.destroy(br);
        bs.phase = .failed;
        var ebuf: [48]u8 = undefined;
        bs.setMessage(std.fmt.bufPrint(&ebuf, "{}", .{e}) catch "render failed");
        return;
    };
    sess.bounce_run = br;
    bs.phase = .running;
    bs.run = .{};
}

fn bounceFreeRun(allocator: std.mem.Allocator, sess: *Session) void {
    if (sess.bounce_run) |br| {
        br.job.destroy();
        allocator.destroy(br);
        sess.bounce_run = null;
    }
}

fn bounceFreeBufs(allocator: std.mem.Allocator, sess: *Session) void {
    if (sess.bounce_pcm.len > 0) allocator.free(sess.bounce_pcm);
    sess.bounce_pcm = &.{};
    if (sess.bounce_f32.len > 0) allocator.free(sess.bounce_f32);
    sess.bounce_f32 = &.{};
}

/// The job finished: keep the PCM both-faced (f32 verbatim, i16 by
/// the wav writer's own conversion — so the popup's wav, the P##
/// commit and a --bounce-block render of the same block are the same
/// samples), downsample the wave for the popup, land in PREVIEW.
fn bounceFinish(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    stats: render.Stats,
) void {
    const bs = &st.bnc;
    const br = sess.bounce_run orelse return;
    const mem = br.job.mem.items;
    bounceFreeBufs(allocator, sess);
    const f32buf = allocator.dupe(f32, mem) catch {
        bounceFreeRun(allocator, sess);
        bs.phase = .failed;
        bs.setMessage("out of memory");
        return;
    };
    const pcm = allocator.alloc(i16, mem.len) catch {
        allocator.free(f32buf);
        bounceFreeRun(allocator, sess);
        bs.phase = .failed;
        bs.setMessage("out of memory");
        return;
    };
    for (mem, 0..) |s, i| {
        const cl = std.math.clamp(s, -1.0, 1.0);
        pcm[i] = @intFromFloat(cl * 32767.0);
    }
    sess.bounce_f32 = f32buf;
    sess.bounce_pcm = pcm;
    bounceFreeRun(allocator, sess);

    bs.frames = stats.frames;
    bs.peak = stats.peak;
    bs.clips = stats.clips;
    bs.wave_lo = @splat(0);
    bs.wave_hi = @splat(0);
    const frames = pcm.len / 2;
    if (frames > 0) {
        var raw_lo: [bounceedit.ENV_W]i32 = @splat(0);
        var raw_hi: [bounceedit.ENV_W]i32 = @splat(0);
        var mx: i32 = 0;
        for (0..bounceedit.ENV_W) |i| {
            const a = i * frames / bounceedit.ENV_W;
            const b = @max((i + 1) * frames / bounceedit.ENV_W, a + 1);
            var lo: i32 = 0;
            var hi: i32 = 0;
            var f = a;
            while (f < @min(b, frames)) : (f += 1) {
                const mono = (@as(i32, pcm[f * 2]) + pcm[f * 2 + 1]) >> 1;
                if (mono < lo) lo = mono;
                if (mono > hi) hi = mono;
            }
            raw_lo[i] = lo;
            raw_hi[i] = hi;
            mx = @max(mx, @max(hi, -lo));
        }
        // the drawn wave is DISPLAY-normalized to its own peak — a
        // quiet block still draws a shape in six pixels of height; the
        // PEAK dB number beside it keeps the truth
        if (mx > 0) {
            for (0..bounceedit.ENV_W) |i| {
                bs.wave_lo[i] = @intCast(@divTrunc(raw_lo[i] * 127, mx));
                bs.wave_hi[i] = @intCast(@divTrunc(raw_hi[i] * 127, mx));
            }
        }
    }
    bs.phase = .preview;
}

/// ESC / CLOSE: the buffers die, the knobs are remembered, an
/// auto-mark is taken away again (the ^P picker's rule).
fn bounceClose(allocator: std.mem.Allocator, sess: *Session, st: *hud.State) void {
    bounceFreeRun(allocator, sess);
    bounceFreeBufs(allocator, sess);
    sess.bounce_cfg = .{
        .with_room = st.bnc.with_room,
        .tail = st.bnc.tail,
        .format = st.bnc.format,
        .chans = st.bnc.chans,
        .loop = st.bnc.loop,
    };
    if (st.bounce_marked) {
        st.sel.clear();
        st.bounce_marked = false;
    }
    st.bounce_popup = false;
}

/// The SLOT chip's one mirror: the occupant's name (the module's own
/// fact, refreshed at the verb — the s103 mirror rule).
fn bounceSyncSlotName(sess: *Session, st: *hud.State) void {
    const bs = &st.bnc;
    bs.slot_name_len = 0;
    const m = sess.module orelse return;
    if (bs.slot == 0 or bs.slot > m.samples.len) return;
    const smp = &m.samples[bs.slot - 1];
    const nm = std.mem.trim(u8, smp.name, " ");
    bs.setSlotName(if (nm.len > 0) nm else "(unnamed)");
}

/// SPACE: the preview through the player's own audition road — a COPY
/// (the buffer dies with the popup; a copy is right when the source
/// is mortal), played at C-5 so 48 k PCM runs at true speed.
fn bounceAudition(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    aud: *Audition,
    jam_hold: *[96]u64,
) void {
    if (sess.bounce_pcm.len == 0) return;
    const p = sess.player_inst orelse {
        st.setStatus("AUDITION: no IT player in this session");
        return;
    };
    const slot = auditionPcmSlot(p, aud) orelse {
        st.setStatus("AUDITION: preview voices busy - try again");
        return;
    };
    const cap = @as(usize, SAMPLE_RATE) * AUDITION_MAX_SECS * 2;
    const src = if (sess.bounce_pcm.len > cap) sess.bounce_pcm[0..cap] else sess.bounce_pcm;
    const data = allocator.dupe(i16, src) catch {
        st.setStatus("AUDITION: out of memory");
        return;
    };
    // C-5, the c5speed identity, BY VALUE: IT notes are 1-based
    // ((v-1)/12 is the printed octave), so "C-5" is 61 — spelled as a
    // number because pianoNote's own octave offset already turned this
    // into a C-6 double-speed preview once (m64's ear, s104)
    const c5: u8 = 61;
    auditionPcmPlay(allocator, st, aud, jam_hold, p, slot, data, SAMPLE_RATE, 2, "the bounce", c5, true, null);
}

/// [WRITE WAV]: beside the song, never overwrites (the export
/// recipe); PCM16 from the i16 face, FLOAT32 from the f32 twin.
fn bounceWriteWav(sess: *Session, st: *hud.State) void {
    const bs = &st.bnc;
    if (sess.bounce_pcm.len == 0) return;
    var buf: [96]u8 = undefined;
    const anchor: ?[]const u8 = sess.proj_path orelse sess.module_path orelse sess.swm_path;
    const dir: []const u8 = if (anchor) |a| (std.fs.path.dirname(a) orelse ".") else ".";
    var nbuf: [1024]u8 = undefined;
    const want = std.fmt.bufPrint(&nbuf, "{s}/{s}.wav", .{
        dir, std.mem.trim(u8, bs.nameSlice(), " "),
    }) catch {
        bs.setMessage("the path is too long");
        return;
    };
    var ubuf: [1024]u8 = undefined;
    const path = render.uniquePath(&ubuf, want) catch {
        bs.setMessage("could not name the file");
        return;
    };
    var w = wav.streamBegin(path, SAMPLE_RATE, bs.format, 2) catch {
        bs.setMessage("could not open the file");
        return;
    };
    const ok = blk: {
        switch (bs.format) {
            .pcm16 => w.appendRaw16(sess.bounce_pcm) catch break :blk false,
            .float32 => w.append(sess.bounce_f32) catch break :blk false,
        }
        w.finish() catch break :blk false;
        break :blk true;
    };
    if (!ok) {
        w.discard();
        std.fs.cwd().deleteFile(path) catch {};
        bs.setMessage("write error - nothing was written");
        return;
    }
    const secs = @as(f64, @floatFromInt(bs.frames)) / @as(f64, @floatFromInt(SAMPLE_RATE));
    const line = std.fmt.bufPrint(&buf, "WROTE {s}  ({d:.2}s {s})", .{
        std.fs.path.basename(path),
        secs,
        switch (bs.format) {
            .pcm16 => @as([]const u8, "PCM16"),
            .float32 => "FLOAT32",
        },
    }) catch "WROTE the wav";
    bs.setMessage(line);
    st.setStatus(line);
}

/// [WRITE P##]: the device-stopped liturgy, then an appendSampleAt
/// BIRTH — c5speed 48000, 16-bit, stereo or the MONO fold, the LOOP
/// knob's whole-length loop. The confirm dance already happened in
/// the reducer; stale per-slot undo dies with the occupant.
fn bounceWriteSlot(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
) void {
    const bs = &st.bnc;
    const m = sess.module orelse return;
    if (bs.slot == 0 or sess.bounce_pcm.len == 0) return;
    var buf: [128]u8 = undefined;

    var frames: []const i16 = sess.bounce_pcm;
    var channels: u8 = 2;
    var mono: []i16 = &.{};
    defer if (mono.len > 0) allocator.free(mono);
    if (bs.chans == .mono) {
        mono = allocator.alloc(i16, sess.bounce_pcm.len / 2) catch {
            bs.setMessage("out of memory");
            return;
        };
        for (mono, 0..) |*s, i| {
            const v = (@as(i32, sess.bounce_pcm[i * 2]) + sess.bounce_pcm[i * 2 + 1]) >> 1;
            s.* = @intCast(v);
        }
        frames = mono;
        channels = 1;
    }
    const nm = std.mem.trim(u8, bs.nameSlice(), " ");
    var fnbuf: [32]u8 = undefined;
    const fname = std.fmt.bufPrint(&fnbuf, "{s}.wav", .{nm[0..@min(nm.len, 27)]}) catch "bounce.wav";

    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    const n = m.appendSampleAt(bs.slot - 1, nm, fname, SAMPLE_RATE, channels, frames) catch 0;
    if (n != 0 and bs.loop) {
        m.samples[n - 1].flags.loop = true;
        m.samples[n - 1].loop_begin = 0;
        m.samples[n - 1].loop_end = m.samples[n - 1].length;
    }
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;
    if (n == 0) {
        bs.setMessage("the write failed - the slot is unchanged");
        return;
    }
    // the displaced occupant's per-slot undo is history now
    sess.undo.clearScope(.{ .sample = @intCast(n - 1) });
    sess.dirty = true;
    st.dirty = true;
    const ni: usize = n - 1;
    bs.ctx.occ[ni / 64] |= @as(u64, 1) << @intCast(ni % 64);
    bounceSyncSlotName(sess, st);
    const secs = @as(f64, @floatFromInt(bs.frames)) / @as(f64, @floatFromInt(SAMPLE_RATE));
    const line = std.fmt.bufPrint(&buf, "P{X:0>2} <- BOUNCE p{x:0>2} r{x:0>2}-{x:0>2}  ({d:.2}s {s}{s}){s}", .{
        n,
        bs.ctx.pattern,
        bs.ctx.row0,
        bs.ctx.row1,
        secs,
        @as([]const u8, if (channels == 2) "stereo" else "mono"),
        @as([]const u8, if (bs.loop) ", looped" else ""),
        @as([]const u8, if (m.flags.instruments) " - +I## wires an instrument" else ""),
    }) catch "P## <- BOUNCE";
    bs.setMessage(line);
    st.setStatus(line);
}

/// The synthesized faces for --dump-screen/--shot (the exportTwinPhase
/// precedent): deterministic numbers, a shaped wave.
fn bounceTwinPhase(st: *hud.State, phase: bounceedit.Phase) void {
    const bs = &st.bnc;
    switch (phase) {
        .running => {
            bs.phase = .running;
            bs.run.frames = bs.ctx.est_frames * 38 / 100;
            bs.run.xrt = 41.5;
            for (0..bounceedit.ENV_W) |i| {
                if (i * 100 < 38 * bounceedit.ENV_W)
                    bs.run.env[i] = @intCast(40 + (i * 53) % 180);
            }
        },
        .preview => {
            bs.phase = .preview;
            bs.frames = bs.ctx.est_frames;
            bs.peak = 0.63;
            bs.clips = 0;
            for (0..bounceedit.ENV_W) |i| {
                const ph = @as(f32, @floatFromInt(i)) / bounceedit.ENV_W;
                const a = @sin(ph * 6.28318) * (0.9 - 0.5 * ph);
                bs.wave_hi[i] = @intFromFloat(@max(a, 0.08) * 110.0);
                bs.wave_lo[i] = @intFromFloat(@min(-a, -0.08) * 110.0);
            }
        },
        .failed => {
            bs.phase = .failed;
            bs.setMessage("OutOfMemory");
        },
    }
}

/// The twins' OPEN: a synthesized block (pattern 0, rows 0-F, the
/// first four channels) over whatever module is loaded — no job runs.
fn bounceTwinOpen(st: *hud.State, m: ?*const itf.Module) void {
    var ctx = bounceedit.OpenCtx{
        .name = "bounce-p00",
        .pattern = 0,
        .row0 = 0,
        .row1 = 15,
        .ch_lo = 0,
        .ch_hi = 3,
        .fam = .it,
        .has_module = m != null,
        .first_blank = 0,
        .est_frames = 92_160,
    };
    if (m) |mm| {
        ctx.first_blank = if (mm.firstBlankSample()) |i| @intCast(i + 1) else 0;
        for (mm.samples, 0..) |*smp, i| {
            if (i >= 255) break;
            if (!smp.isBlank()) ctx.occ[i / 64] |= @as(u64, 1) << @intCast(i % 64);
        }
    }
    st.bnc.open(ctx, .{});
    st.bounce_popup = true;
}

// ------------------------------------------- M40 THE SAMPLE SURGERY
// [EDIT] (or 'a') on a P##: the popup edits a COPY of the slot's PCM
// through pcmedit's op engine — crop to loop, reverse, normalize, the
// two fades — SPACE auditions the working state through the preview
// slots, ^Z pops the newest op, [SAVE] commits through the
// device-stopped liturgy and pushes ONE whole-struct undo record, ESC
// leaves the slot exactly as it was. The transport is NOT stopped at
// the door: the popup competes with nothing (the audition rides the
// preview slots the way the file dialog's does), and editing against
// the playing song is a feature.

/// The surgery's working memory: PRISTINE (the slot's PCM as the popup
/// found it) and WORK (the ops' target), both full-capacity slices the
/// popup's whole life — no op grows the data, so only `work_sc.length`
/// moves. UI-owned MORTAL memory (session allocator, never arena
/// pointers): freed by pcmClose and the session-end defer.
const PcmBufs = struct {
    /// 0-based P## index the popup stands in
    slot: usize,
    pristine: []i16,
    pristine_sc: pcmedit.Scalars,
    work: []i16,
    work_sc: pcmedit.Scalars,
};

/// The surgery's resting knobs — session-remembered (RAM only, the
/// bounce_cfg class).
const PcmCfg = struct {
    fade_ms: u32 = 1000,
    fade_shape: pcmedit.FadeShape = .lin,
};

/// The door: [EDIT] in the sample editor's button row, or 'a' anywhere
/// on the instruments page with a P## selected. A blank slot refuses
/// with the road in.
fn pcmOpen(allocator: std.mem.Allocator, sess: *Session, st: *hud.State) void {
    const i = st.smpSelIdx() orelse return;
    const smp = smpTarget(sess, st) orelse return;
    var buf: [96]u8 = undefined;
    const nframes = smpedit.frames(smp);
    if (nframes == 0) {
        st.setStatusImportant(std.fmt.bufPrint(&buf, "EDIT: P{X:0>2} is blank - LOAD a .wav or bounce something into it first", .{i + 1}) catch "EDIT: the slot is blank");
        return;
    }
    var sc = pcmedit.Scalars.fromSample(smp);
    sc.length = nframes; // the header may claim more than the data carries
    const live = smp.data[0 .. @as(usize, nframes) * sc.nch()];
    const pristine = allocator.dupe(i16, live) catch {
        st.setStatus("EDIT: out of memory");
        return;
    };
    const work = allocator.dupe(i16, live) catch {
        allocator.free(pristine);
        st.setStatus("EDIT: out of memory");
        return;
    };
    const pb = allocator.create(PcmBufs) catch {
        allocator.free(pristine);
        allocator.free(work);
        st.setStatus("EDIT: out of memory");
        return;
    };
    pb.* = .{
        .slot = i,
        .pristine = pristine,
        .pristine_sc = sc,
        .work = work,
        .work_sc = sc,
    };
    pcmFreeBufs(allocator, sess); // a popup can only be one deep, but belts
    sess.pcm_bufs = pb;
    st.pcm.open(.{
        .slot = @intCast(@min(i + 1, 255)),
        .name = std.mem.trim(u8, smp.name, " "),
    }, .{
        .fade_ms = sess.pcm_cfg.fade_ms,
        .fade_shape = sess.pcm_cfg.fade_shape,
    });
    pcmedit.recomputeMirror(pb.work, &pb.work_sc, &st.pcm);
    st.pcm_popup = true;
}

fn pcmFreeBufs(allocator: std.mem.Allocator, sess: *Session) void {
    if (sess.pcm_bufs) |pb| {
        allocator.free(pb.pristine);
        allocator.free(pb.work);
        allocator.destroy(pb);
        sess.pcm_bufs = null;
    }
}

/// The op-list line an applied op leaves behind — the op's own numbers
/// (NORMALIZE measures its gain before the engine runs). Takes the
/// PRE-op working state, so the dump twin can use it too.
fn pcmOpLabel(buf: []u8, pcm: []const i16, sc: *const pcmedit.Scalars, op: pcmedit.Op) []const u8 {
    return switch (op) {
        .crop_loop => std.fmt.bufPrint(buf, "CROP TO LOOP {d}>{d}", .{
            sc.loop_begin, sc.loop_end,
        }) catch "CROP TO LOOP",
        .reverse => "REVERSE",
        .normalize => blk: {
            const p = pcmedit.peakAbs(pcm, sc);
            if (p == 0) break :blk "NORMALIZE";
            const db = 20.0 * std.math.log10(32767.0 / @as(f64, @floatFromInt(p)));
            break :blk std.fmt.bufPrint(buf, "NORMALIZE +{d:.1} dB", .{db}) catch "NORMALIZE";
        },
        .fade_in => |f| std.fmt.bufPrint(buf, "FADE IN {d:.3}s {s}", .{
            @as(f64, @floatFromInt(f.ms)) / 1000.0, f.shape.label(),
        }) catch "FADE IN",
        .fade_out => |f| std.fmt.bufPrint(buf, "FADE OUT {d:.3}s {s}", .{
            @as(f64, @floatFromInt(f.ms)) / 1000.0, f.shape.label(),
        }) catch "FADE OUT",
    };
}

/// One op onto the working state: refusals teach, an apply lands on
/// the op list and redraws the mirror. The slot itself is untouched.
fn pcmApplyOp(sess: *Session, st: *hud.State, op: pcmedit.Op) void {
    const pb = sess.pcm_bufs orelse return;
    const ps = &st.pcm;
    if (ps.opsFull()) {
        ps.setMessage("32 edits stacked - SAVE keeps them, ^Z takes them back");
        return;
    }
    if (pcmedit.refusal(pb.work, &pb.work_sc, op)) |why| {
        ps.setMessage(why);
        return;
    }
    var lbuf: [pcmedit.LABEL_MAX]u8 = undefined;
    const label = pcmOpLabel(&lbuf, pb.work, &pb.work_sc, op);
    pcmedit.applyOp(pb.work, &pb.work_sc, op);
    _ = ps.pushOp(op, label);
    pcmedit.recomputeMirror(pb.work, &pb.work_sc, ps);
    ps.setMessage("");
}

/// ^Z inside the popup: pop the newest op and REPLAY the rest from
/// pristine — the in-editor undo (to turn a 1s fade into a 2s fade,
/// take the 1s one back first).
fn pcmUndoOp(sess: *Session, st: *hud.State) void {
    const pb = sess.pcm_bufs orelse return;
    const ps = &st.pcm;
    if (ps.ops_len == 0) {
        ps.setMessage("nothing to take back - the ops above edit the copy");
        return;
    }
    var lbuf: [48]u8 = undefined;
    const line = std.fmt.bufPrint(&lbuf, "took back {s}", .{ps.opLabel(ps.ops_len - 1)}) catch "took back the last op";
    _ = ps.popOp();
    pcmedit.replay(pb.pristine, &pb.pristine_sc, pb.work, &pb.work_sc, ps.ops[0..ps.ops_len]);
    pcmedit.recomputeMirror(pb.work, &pb.work_sc, ps);
    ps.setMessage(line);
}

/// A JAM key: the working state through the preview slots — a COPY
/// (the popup's buffers are mortal), at the pressed key's own pitch
/// (C-5 is the c5speed identity), on the VOICE gain chain (this is
/// raw sample data, not a mix — s104's rule), with the WORKING loop
/// windows riding along so a cropped loop actually cycles under the
/// ear. Mono, last note wins: each press cuts the one before.
fn pcmAudition(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    aud: *Audition,
    jam_hold: *[96]u64,
    it_note: u8,
) void {
    const pb = sess.pcm_bufs orelse return;
    const p = sess.player_inst orelse {
        st.setStatus("AUDITION: no IT player in this session");
        return;
    };
    const slot = auditionPcmSlot(p, aud) orelse {
        st.setStatus("AUDITION: preview voices busy - try again");
        return;
    };
    const sc = &pb.work_sc;
    const nch = sc.nch();
    const cap = @as(usize, sc.c5speed) * AUDITION_MAX_SECS * nch;
    const live = pb.work[0..sc.samples()];
    const src = if (live.len > cap) live[0..cap] else live;
    const data = allocator.dupe(i16, src) catch {
        st.setStatus("AUDITION: out of memory");
        return;
    };
    const frames: u32 = @intCast(data.len / nch);
    auditionPcmPlay(allocator, st, aud, jam_hold, p, slot, data, sc.c5speed, sc.channels, "the edit", it_note, false, .{
        .loop = sc.loop,
        .pingpong = sc.pingpong,
        .begin = @min(sc.loop_begin, frames),
        .end = @min(sc.loop_end, frames),
        .sustain = sc.sustain,
        .pingpong_sus = sc.pingpong_sus,
        .sus_begin = @min(sc.sus_begin, frames),
        .sus_end = @min(sc.sus_end, frames),
    });
}

/// [SAVE]: the device-stopped liturgy, then DIRECT field stores into
/// the live slot (never appendSampleAt — that births a default struct
/// and would wipe vol/pan/vib/name), and ONE whole-struct undo record.
/// The push moves the save-point counter itself, so no sess.dirty and
/// no clearScope here (II.4 — bounceWriteSlot does both only because
/// it records nothing). The popup STAYS OPEN on the saved state.
fn pcmSave(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
) void {
    const pb = sess.pcm_bufs orelse return;
    const ps = &st.pcm;
    const m = sess.module orelse return;
    if (pb.slot >= m.samples.len) return;
    if (ps.ops_len == 0) {
        ps.setMessage("nothing changed yet - the ops above edit the copy first");
        return;
    }
    const smp = &m.samples[pb.slot];
    const before = smp.*; // the struct verbatim; its arena pointers never die
    const sc = &pb.work_sc;
    const live = pb.work[0..sc.samples()];
    // the new PCM exists before the graph goes down — an arena failure
    // costs nothing but the message
    const data = m.arena.allocator().dupe(i16, live) catch {
        ps.setMessage("out of memory - the slot is unchanged");
        return;
    };

    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    smp.data = data;
    smp.length = sc.length;
    smp.loop_begin = sc.loop_begin;
    smp.loop_end = sc.loop_end;
    smp.sus_begin = sc.sus_begin;
    smp.sus_end = sc.sus_end;
    smp.flags.loop = sc.loop;
    smp.flags.pingpong = sc.pingpong;
    smp.flags.sustain = sc.sustain;
    smp.flags.pingpong_sus = sc.pingpong_sus;
    smp.flags.has_data = true;
    smp.flags.bits16 = true; // the surgery's output is 16-bit whatever came in
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;

    // ONE record for the whole gesture (the applyPatternLength belt
    // around it): both blobs are the struct verbatim, cheap because
    // the arena never frees the PCM they point into
    const after = smp.*;
    sess.undo.closeRun();
    sess.undo.push(
        .{ .sample = @intCast(pb.slot) },
        .smp_data,
        .{ .blob = std.mem.asBytes(&before) },
        .{ .blob = std.mem.asBytes(&after) },
        undoRun(st),
    );
    sess.undo.closeRun();
    st.dirty = true;
    smpedit.refocus(&st.smp_ed, smp);

    // the popup stays open ON the saved state: what was work is the
    // new pristine, the op list clears, the receipt lands inline
    @memcpy(pb.pristine, pb.work);
    pb.pristine_sc = pb.work_sc;
    const n_ops = ps.ops_len;
    ps.ops_len = 0;
    var buf: [96]u8 = undefined;
    const secs = if (sc.c5speed > 0)
        @as(f64, @floatFromInt(sc.length)) / @as(f64, @floatFromInt(sc.c5speed))
    else
        0;
    const line = std.fmt.bufPrint(&buf, "P{X:0>2} <- EDIT  {d} op{s}  ({d} frames {d:.3}s) - ^Z brings the old one back", .{
        pb.slot + 1,
        n_ops,
        @as([]const u8, if (n_ops == 1) "" else "s"),
        sc.length,
        secs,
    }) catch "P## <- EDIT";
    ps.setMessage(line);
    st.setStatus(line);
}

/// ESC / [CLOSE]: the buffers die, the knobs are remembered, the slot
/// was never touched (only SAVE writes).
fn pcmClose(allocator: std.mem.Allocator, sess: *Session, st: *hud.State) void {
    pcmFreeBufs(allocator, sess);
    sess.pcm_cfg = .{
        .fade_ms = st.pcm.fade_ms,
        .fade_shape = st.pcm.fade_shape,
    };
    st.pcm_popup = false;
}

/// The dump twin (--page pcm): the popup over the loaded file's first
/// P## carrying data, SESSION-LESS — the ops run on a throwaway dupe
/// whose display mirror is all a one-frame dump needs, then the dupe
/// dies. `edited` runs two real ops (REVERSE + FADE OUT — neither
/// needs a loop) so the op list has lines to read.
fn pcmTwinOpen(allocator: std.mem.Allocator, m: ?*const itf.Module, st: *hud.State, edited: bool) void {
    const mm = m orelse return;
    for (mm.samples, 0..) |*smp, i| {
        const nframes = smpedit.frames(smp);
        if (nframes == 0) continue;
        var sc = pcmedit.Scalars.fromSample(smp);
        sc.length = nframes;
        const work = allocator.dupe(i16, smp.data[0 .. @as(usize, nframes) * sc.nch()]) catch return;
        defer allocator.free(work);
        st.pcm.open(.{
            .slot = @intCast(@min(i + 1, 255)),
            .name = std.mem.trim(u8, smp.name, " "),
        }, .{});
        if (edited) {
            const ops = [_]pcmedit.Op{
                .reverse,
                .{ .fade_out = .{ .ms = 500, .shape = .lin } },
            };
            for (ops) |op| {
                if (pcmedit.refusal(work, &sc, op) != null) continue;
                var lbuf: [pcmedit.LABEL_MAX]u8 = undefined;
                const label = pcmOpLabel(&lbuf, work, &sc, op);
                pcmedit.applyOp(work, &sc, op);
                _ = st.pcm.pushOp(op, label);
            }
        }
        pcmedit.recomputeMirror(work, &sc, &st.pcm);
        st.pcm_popup = true;
        return;
    }
}

/// Dump the transport's raw register writes (6-byte records:
/// u32le player-call number, u8 reg, u8 val) for oracle replay through
/// cRSID's SID (tools/regplay.c) — same-emulator A/B isolation.
///
/// CALLS ARE NUMBERED THE WAY THE C64 MAKES THEM: call 1 is the first
/// one, because there is a call period of silence before it. cRSID starts
/// FrameCycleCnt at 0 and only enters the play address once it reaches
/// FrameCycles, so the reference's k-th call lands in trace_diff's bucket
/// k (probed: PC=$1003 first reached at sample 958 = one PAL frame in,
/// and at 4x lenore's $0FCF at sample 239 = one CIA period in). Numbering
/// from 0 put a constant +1 in every scoreboard row and hid the real
/// question of whether the two streams were in the same PHASE.
fn runSwmTrace(
    allocator: std.mem.Allocator,
    sm: *swmod.SwModule,
    path: []const u8,
    seconds: u32,
    subtune: u8,
) !void {
    const TraceEngine = struct {
        out: std.ArrayList(u8) = .{},
        allocator: std.mem.Allocator,
        call: u32 = 0,
        pub fn write(self: *@This(), sid_idx: usize, addr: u8, value: u8) void {
            var rec: [6]u8 = undefined;
            std.mem.writeInt(u32, rec[0..4], self.call, .little);
            // A SID register address is 5 bits, so the chip index rides
            // in bits 5-6: a 1SID trace is byte-identical to what the
            // oracle tooling always read, and a multi-SID one stays
            // one stream instead of merging two chips' $D404 together.
            rec[4] = addr | (@as(u8, @intCast(sid_idx & 3)) << 5);
            rec[5] = value;
            self.out.appendSlice(self.allocator, &rec) catch {};
        }
    };
    var te = TraceEngine{ .allocator = allocator };
    defer te.out.deinit(allocator);

    const player = try allocator.create(swplayer.SwPlayer);
    defer allocator.destroy(player);
    player.* = swplayer.SwPlayer.init(sm, subtune);
    player.playing.store(true, .release);

    const calls: u32 = seconds * 50 * sm.header.fspeed;
    // SWM_ROWLOG=1: log row/orderlist transitions (call number + per-track
    // seqpos/pattern/row) to stderr — maps trace_diff call numbers to
    // musical events when hunting transport divergences.
    const rowlog = std.process.hasNonEmptyEnvVar(allocator, "SWM_ROWLOG") catch false;
    var prev_state: [swmod.MAX_TRACKS][3]u8 = @splat(@splat(0xAA));
    // SWDBG=chip:voice:from:to — one line per call for ONE voice, our
    // side of the CPU probe (CPROBE prints the 6502's; this prints ours,
    // in the same call numbers, so the two dumps sit side by side). It is
    // how ramos' PW residue was pinned to the byte after the tables:
    //   SWDBG=0:1:355:375 duet --swm-trace /tmp/t.trace ramos.swt
    // vs CPROBE=<SETPWID> PROBE1=<PWEEPCNT> PROBE2=<PWTPOS> sidrender ...
    const dbg: ?[4]u32 = blk: {
        const s = std.process.getEnvVarOwned(allocator, "SWDBG") catch break :blk null;
        defer allocator.free(s);
        var it = std.mem.splitScalar(u8, s, ':');
        var f: [4]u32 = .{ 0, 0, 0, std.math.maxInt(u32) };
        for (&f) |*x| {
            const part = it.next() orelse break;
            x.* = std.fmt.parseInt(u32, part, 10) catch 0;
        }
        break :blk .{
            @min(f[0], swmod.MAX_CHIPS - 1),
            @min(f[1], swmod.VOICES - 1),
            f[2],
            f[3],
        };
    };

    var i: u32 = 1; // the C64's call numbering (see above)
    while (i <= calls) : (i += 1) {
        te.call = i;
        player.playerCall(&te);
        if (dbg) |d| {
            if (i >= d[2] and i <= d[3]) {
                const v = &player.chips[d[0]].voices[d[1]];
                const t = &player.tracks[d[0] * swmod.VOICES + d[1]];
                std.debug.print("dbg call={d} spd={d} ins={X:0>2} not={X:0>2} ifx={X:0>2} fx={X:0>2} | pwt={X:0>2} pw={X:0>2}{X:0>2} pweep={X:0>2} kbd={X:0>2} | wft={X:0>2} arpc={X:0>2} wfg={X:0>2} ptng={X:0>2} dp={X:0>2}\n", .{
                    i,          t.spd_cnt, t.cur_ins,  t.cur_not,  t.cur_ifx,
                    t.cur_fx2,  v.pwt_pos, v.pw_hi,    v.pw_lo,    v.pweep_cnt,
                    v.pkbd_trk, v.wft_pos, v.arp_scnt, v.wf_ghost, v.ptn_gate,
                    v.dpitch,
                });
            }
        }
        if (rowlog) {
            var state: [swmod.MAX_TRACKS][3]u8 = @splat(@splat(0));
            for (player.tracks[0..player.n_tracks], 0..) |*t, ti|
                state[ti] = .{ t.seq_pos, t.cur_ptn, t.row };
            if (!std.mem.eql(u8, @as([]const u8, @ptrCast(&state)), @as([]const u8, @ptrCast(&prev_state)))) {
                const v0 = &player.chips[0].voices[0];
                const t0 = &player.tracks[0];
                std.debug.print("rowlog call={d}", .{i});
                for (state[0..player.n_tracks]) |s|
                    std.debug.print("  s{d} p{X:0>2} r{d}", .{ s[0], s[1], s[2] });
                std.debug.print("  | t0 not={X:0>2} ifx={X:0>2} ins={X:0>2} spd={d}  v0 pwt={X:0>2} pw={X:0>2}{X:0>2}\n", .{
                    t0.cur_not, t0.cur_ifx, t0.cur_ins, t0.spd_cnt, v0.pwt_pos, v0.pw_hi, v0.pw_lo,
                });
                prev_state = state;
            }
        }
    }
    try std.fs.cwd().writeFile(.{ .sub_path = path, .data = te.out.items });
    std.debug.print("swm-trace: {d} calls ({d}s, fspeed {d}x), {d} writes -> {s}\n", .{
        calls, seconds, sm.header.fspeed, te.out.items.len / 6, path,
    });
}

fn usageError(what: []const u8) void {
    std.debug.print(
        "duet: bad/missing argument: {s}\n" ++
            "usage: duet [song.it] [tune.swm] [inst.swi ...] [project.zon] [options]\n" ++
            "       `duet --help` lists all options\n",
        .{what},
    );
}

/// --help / -h: the logo masthead (1:1 half-blocks) + the option list.
fn printHelp(allocator: std.mem.Allocator) !void {
    var bw = std.fs.File.stdout().writer(&.{});
    const w = &bw.interface;
    const color = std.fs.File.stdout().isTty() and
        !std.process.hasNonEmptyEnvVarConstant("NO_COLOR");
    logoview.init(allocator) catch {}; // help still prints without the logo
    try w.writeAll("\n");
    try logoview.writeHelpLogo(w, color, "  ");
    try w.print("\n  IMPULSE // SID TERMINAL TRACKER  ·  v{s}\n", .{version.STRING});
    try w.writeAll(
        \\
        \\usage: duet [files...] [options]
        \\
        \\files, by extension, in any order:
        \\  song.it              Impulse Tracker module (IT is the only format)
        \\  tune.swm             SID-Wizard module — alone or co-playing with an .it
        \\  inst.swi             SID-Wizard instrument (repeatable: the duet's jam/
        \\                       hybrid pool - beside an .swm they IMPORT into its bank)
        \\  project.zon          project file tying songs + instruments together
        \\
        \\  bare `duet` (no files) plays the DUET splash into an empty song.
        \\
        \\interactive:
        \\  --play               start playback on launch (a tracker loads stopped)
        \\  --page <p>           start screen: pattern|ins|swi|smp|pcm|chords|tempo|seed|import|
        \\                       proj|song|swmsong|mixer|mixfx|viz|help|logo
        \\                       (mixfx = the SENDS face; mixfx2 = the FX units
        \\                       and their return strips)
        \\  --view <g>           co-play pattern grid: it|unity|poly|swm ('v' cycles)
        \\  --chan-view <c>      channel width: full|ins|note (^W cycles) - the
        \\                       narrow faces drop the vol/fx pieces and fit more song
        \\  --ins-page <p>       boot inside the I## editor's sub-page:
        \\                       gen|map|vol|pan|pit (implies --page ins)
        \\  --dust-face <f>      boot inside a DUST patch's face (XIII):
        \\                       voice|tables|mod|macro (needs an armed slot)
        \\  --fx-list <l>        boot with THE FX PICKER up (implies --page fx):
        \\                       letters|s|vol (IT) - sw|swnote|swins|swvib (SW)
        \\                       duet (DUET's own four sends, a-d)
        \\                       dust|dusts (the SYN column's own vocabulary)
        \\                       dusk|dusks (the DUSK column's - XIV.f)
        \\                       modsrc|moddst (DUST's mod matrix, over the D##)
        \\                       dusksrc|duskdst (DUSK's, over the K##)
        \\  --import-src <m>     boot with THE IMPORT's picker up over that
        \\                       .swm/.sws/.swt/.swq's bank - or an .it's
        \\                       samples (implies --page ins)
        \\  --no-split           boot with the SID block UNpinned - it is pinned by
        \\                       default since the IT side got wide (F4 toggles)
        \\  --viz <m>            visualizer mode, implies --page viz:
        \\                       vu|spectrum|duo|scope|copper|plasma
        \\  --bars <s>           VU/SPECTRUM bar style: normal|scanlines|gap
        \\  --keys <file.zon>    keymap overlay (default: the Impulse layout; also
        \\                       auto-loads ~/.config/duet/keys.zon; ^K reloads)
        \\  --sid-channels <a[,b[,c]]>
        \\                       hybrid mode: bind 1-based pattern channels to SID
        \\                       voices; the ins column there picks a .swi (1-based)
        \\  --swi-dir <path>     load every .swi in a directory (name-sorted)
        \\  --sid-model <m>      force the chip: 6581|8580 (default: content-driven)
        \\  --sid-quality <q>    reSID sampling: fast|interpolate|resample
        \\                         (default interpolate; the .zon may name one)
        \\  --subtune <n>        SWM subtune to play, 0-based
        \\
        \\headless:
        \\  --render <out.wav>   offline render of .it / .swm / .zon (no audio device)
        \\  --seconds <n|mm:ss>  length cap for --render and traces (default 600)
        \\  --fade <n>           cos^2 fade over the render's last n seconds
        \\  --bare               the honesty switch: no room, no saved SID mutes
        \\  --stems              also bounce every console strip -> <out>-stems/
        \\  --bounce-block <P:R0-R1[:C0-C1]>  scope --render to a block (M39):
        \\                       pattern+rows HEX (the grid's addresses), channels
        \\                       DECIMAL 1-based (the console's), all when omitted.
        \\                       Unselected channels are silent by the mute law.
        \\  --tail <secs>        with --bounce-block: === sweep at the strip's edge,
        \\                       then this much release/room ring-out (0 = exact cut)
        \\  --swm-trace <out>    dump the SWM SID-register stream
        \\  --dust-trace <out>   DUST's register stream, source-attributed
        \\  --dusk-trace <out>   DUSK's note-engine event stream, source-attributed
        \\                       (alone or beside --render; same job either way)
        \\  --resave <out.it>    load the .it, write it back (save-path round-trip)
        \\  --resave <out.swm>   same for a .swm (byte-identical for SW saves)
        \\  --resave <out.swi>   same for a .swi instrument (324/324 identical)
        \\  --export-swm <out.swm>  the duet's SD columns as a real SID-Wizard
        \\                       module (SW ins/FX bytes travel verbatim)
        \\  --save-project <out.zon>  write the session as <out>.zon + <out>.it
        \\                       (bare/wav/swi args = one-command project creation)
        \\  --shot <n> <o.png>   render pixel/glow frame n to PNG
        \\  --dump-screen        print the full UI text layer
        \\  --bounce-state <s>   with --page bounce: running|preview|failed
        \\  --pcm-state <s>      with --page pcm: fresh|edited
        \\  --dump               print .it header / samples / instruments
        \\  --dump-pat <n>       print pattern n as text
        \\  --swi-dump           print parsed .swi headers + tables
        \\  --sid-test [o.wav]   SID engine check (1x/2x/4x lanes)
        \\  --dust-test [o.wav]  DUST: the default patch through a real slot
        \\  --swi-test [o.wav]   SW instruments through the runtime
        \\  --audio-test         audio device + callback stats
        \\  -h, --help           this help
        \\
    );
}

// ------------------------------------------------------------- headless

fn runShot(
    allocator: std.mem.Allocator,
    frames: u32,
    path: [:0]const u8,
    page: hud.Page,
    viz: hud.Viz,
    bars: hud.BarStyle,
    logo: bool,
    col_view: hud.ColView,
    iti_page: ?insedit.SubPage,
    export_phase: ?exportedit.Phase,
    bounce_phase: ?bounceedit.Phase,
    /// --page pcm: M40's popup wave over the synthesized shot sample
    pcm_shot: bool,
) !void {
    const frame = try movy.Frame.init(allocator, 120, 80);
    defer frame.deinit();

    var st = hud.State{};
    st.used_chans = 8;
    if (export_phase) |ph| {
        // the shot twin: a synthesized bounce mid-flight (the env dot
        // parks at tick 45; the bar parks at 38%)
        st.exp.open(.{ .name = "moog", .est_secs = 204 });
        st.export_popup = true;
        exportTwinPhase(&st, ph);
    }
    if (bounce_phase) |ph| {
        // M39's shot twin: the wave face over a synthesized block
        bounceTwinOpen(&st, null);
        bounceTwinPhase(&st, ph);
    }
    st.col_view = col_view; // the pattern glow spans the columns' width
    st.setPage(page);
    st.viz = viz;
    st.bar_style = bars;
    // the cockpit's WORDMARK needs the mask whether or not the splash
    // ran (s60) — the shot twin of the session's own unconditional init
    logoview.init(allocator) catch {};

    if (logo) {
        // the DUET logo splash at frame N (glow accumulates like live)
        try logoview.init(allocator);
        var i: u32 = 0;
        while (i < frames) : (i += 1) {
            frame.beginFrame();
            logoview.drawPixels(frame, i);
            frame.composite();
        }
    } else if (export_phase != null) {
        // THE BOUNCE's shot twin: the waveform-being-born bar over the
        // pattern page, parked at 38% (the env dot parks at tick 45)
        var i: u32 = 0;
        while (i < frames) : (i += 1) {
            st.frame_no = i;
            frame.beginFrame();
            hud.drawPixels(frame, &st);
            exportview.drawPixels(frame, &st);
            bounceview.drawPixels(frame, &st);
            frame.composite();
        }
    } else if (page == .visualizer) {
        // headless eye-candy verification: a deterministic synthesized
        // mix + beat-pulsed channel levels stand in for the live tap
        const vs = try allocator.create(vizview.VizState);
        defer allocator.destroy(vs);
        vs.* = .{};
        st.playing = true;
        var i: u32 = 0;
        while (i < frames) : (i += 1) {
            st.frame_no = i;
            synthVizDemo(vs, i);
            vs.update(&st);
            frame.beginFrame();
            vizview.drawPixels(frame, &st, vs);
            frame.composite();
        }
    } else if (page == .song) {
        // headless DENSITY STRIP verification. The strip lives in the
        // pixel layer, so `--dump-screen` cannot see it at all — this is
        // its equivalent, the same deal the waveform and the visualizers
        // already have. A synthesized arrangement: eight patterns whose
        // channels ramp from silent to wall-to-wall, so the gradient's
        // whole range is in one picture.
        const mod = try itf.Module.createEmpty(allocator, "shot");
        defer mod.deinit();
        st.rig = templateRig(.mos8580); // 4 PCM columns + one chip's three
        const n_cols = st.rig.colCount();
        const n_pat: usize = 12;
        for (0..n_pat) |p| try mod.materializePattern(p);
        // a deliberate RAMP: every (pattern, column) pair one step
        // denser than the last, so the gradient's whole range — and the
        // PCM/SID hue split — is legible in a single picture
        const steps = n_pat * n_cols;
        for (mod.patterns[0..n_pat], 0..) |*pat, pi| {
            for (0..n_cols) |col| {
                const chan = st.rig.colChan(col) orelse continue;
                const step = pi * n_cols + col;
                // 0 .. 16 notes over 64 rows: 16 is DENSITY_FULL
                const notes = (step * 17) / steps;
                if (notes == 0) continue;
                const every = @max(pat.rows / notes, 1);
                var row: usize = 0;
                while (row < pat.rows) : (row += every) {
                    pat.cells[row * itf.MAX_CHANNELS + chan] = .{ .note = 61, .ins = 1 };
                }
            }
        }
        var ords: [14]u8 = undefined;
        for (0..n_pat) |i| ords[i] = @intCast(i);
        ords[n_pat] = 0xFE;
        ords[n_pat + 1] = 0xFF;
        try mod.initOrders(ords[0 .. n_pat + 2]);
        st.module = mod;
        st.sid_mask = st.rig.sdMask();
        st.n_patterns = mod.patterns.len;
        st.syncFaces();
        st.setPage(.song);
        var i: u32 = 0;
        while (i < frames) : (i += 1) {
            st.frame_no = i;
            frame.beginFrame();
            hud.drawPixels(frame, &st);
            songview.drawPixels(frame, &st);
            frame.composite();
        }
    } else if (page == .instruments and iti_page != null and iti_page.?.kind() != null) {
        // headless ENVELOPE GRAPH verification (I.2c): a synthesized
        // instrument whose envelope uses every visible feature — an
        // attack-decay-sustain-release shape, a sustain band, a loop
        // band, the cursor on a mid node — so one PNG shows the
        // stroke, both washes, both marker textures and the hot node.
        const mod = try itf.Module.createEmpty(allocator, "shot");
        defer mod.deinit();
        mod.flags.instruments = true;
        _ = try mod.appendInstrument("env shot", 0);
        const ins = &mod.instruments[0];
        const env: *itf.Envelope = switch (iti_page.?) {
            .pan => &ins.pan_env,
            .pitch => &ins.pitch_env,
            else => &ins.vol_env,
        };
        const signed = iti_page.? != .vol;
        env.on = true;
        env.nodes = 7;
        env.points[0] = .{ .tick = 0, .value = 0 };
        env.points[1] = .{ .tick = 12, .value = if (signed) 32 else 64 };
        env.points[2] = .{ .tick = 30, .value = if (signed) 12 else 40 };
        env.points[3] = .{ .tick = 60, .value = if (signed) 18 else 48 };
        env.points[4] = .{ .tick = 90, .value = if (signed) -20 else 44 };
        env.points[5] = .{ .tick = 130, .value = if (signed) 8 else 20 };
        env.points[6] = .{ .tick = 180, .value = 0 };
        env.sustain = true;
        env.sus_begin = 2;
        env.sus_end = 3;
        env.loop = true;
        env.loop_begin = 4;
        env.loop_end = 5;
        st.module = mod;
        selectFirstInstrument(&st, iti_page.?);
        st.iti_ed.env.node = 3;
        // the LIVE DOT's synthesized twin: parked mid-slope between
        // nodes 2 and 3, where interpolation is visible (I.2e)
        st.env_dot = @splat(45);
        var i: u32 = 0;
        while (i < frames) : (i += 1) {
            st.frame_no = i;
            frame.beginFrame();
            hud.drawPixels(frame, &st);
            insview.drawPixels(frame, &st);
            frame.composite();
        }
    } else if (screens.isConsole(page)) {
        // THE CONSOLE's synthesized twin (M17): a template duet's
        // strips with the meters PARKED at staged levels — the console
        // lit the way a running mix would light it, PNG-checkable
        // headless (the env-dot tick-45 precedent; the text half rides
        // --dump-screen). BOTH faces (M32): the FX page's feed lanes
        // and its IN/RETURN pairs are meters too, and a twin that only
        // knew one of them would leave the other unverifiable.
        const mod = try itf.Module.createEmpty(allocator, "shot");
        defer mod.deinit();
        st.module = mod;
        st.rig = templateRig(.mos8580);
        st.sid_mask = st.rig.sdMask();
        st.syncFaces();
        st.setPage(page);
        st.mix_room.it_sum.fader = .{ .on = true, .db = -2.0 };
        st.mix_room.chips[0].fader = .{ .on = true, .db = 1.5 };
        // a dialed EQ on CH02 and the chip (I.3c) — the shot shows a
        // working section beside a bypassed one
        st.mix_room.chan_eq[1] = .{ .on = true, .lo_db = 2, .hi_db = -3 };
        st.mix_room.chips[0].eq = .{ .on = true, .mid_db = -2 };
        st.mix_sid_mute = 0b010; // one saved voice mute on the title
        // the DYN tower lit (I.3e): a working comp and an armed
        // limiter, the GR bars parked mid-hang like the env dot
        st.mix_room.comp = .{ .on = true, .thr_db = -20, .ratio = 4 };
        st.mix_room.lim = .{ .on = true };
        st.mix_gr_comp = 4.2;
        st.mix_gr_lim = 0.8;
        st.mix_ch_level = @splat(0);
        st.mix_ch_level[0] = 0.85;
        st.mix_ch_level[1] = 0.45;
        st.mix_ch_level[2] = 0.62;
        st.mix_ch_level[3] = 0; // silent: the GHOST bar shows the meter's shape
        st.mix_chip_level[0] = 0.70;
        st.mix_chip_env[0] = .{ 0.9, 0.55, 0.25 };
        st.mix_sum_level = 0.75;
        st.mix_master_l = 0.66;
        st.mix_master_r = 0.58;
        // ... and the SEND FX face's own facts (M32): three strips
        // feeding three different units, the two pinned towers lit at
        // what they were fed and what they gave back
        st.mix_room.chan_send[0] = .{ 60, 25, 0, 0 };
        st.mix_room.chan_send[1] = .{ 0, 80, 0, 0 };
        st.mix_room.chan_send[2] = .{ 0, 0, 45, 30 };
        st.mix_room.chip_send[0] = .{ 35, 70, 0, 0 };
        st.mix_room.sum_send = .{ 0, 20, 0, 0 };
        st.mix_room.fx.delay = .{ .on = true, .fdbk = 55, .to_rev = 30 };
        st.mix_room.fx.reverb = .{ .on = true, .space = .hall, .decay = 72 };
        st.mix_room.fx.chorus = .{ .on = true, .voices = 4 };
        st.mix_room.fx.drive = .{ .on = true, .shape = .crush, .bits = 6 };
        st.fx_in_level = .{ 0.52, 0.78, 0.34, 0.21 };
        st.fx_ret_level = .{ 0.61, 0.83, 0.40, 0.28 };
        st.fx_time_ms = 360;
        var i: u32 = 0;
        while (i < frames) : (i += 1) {
            st.frame_no = i;
            frame.beginFrame();
            hud.drawPixels(frame, &st);
            mixerview.drawPixels(frame, &st);
            fxview.drawPixels(frame, &st);
            exportview.drawPixels(frame, &st);
            bounceview.drawPixels(frame, &st);
            frame.composite();
        }
    } else if (page == .instruments) {
        // headless WAVEFORM verification: a synthesized sample with a
        // real loop and sustain window, the cursor parked on LOOP END so
        // the splice inset is up. The neon half of the sample editor is
        // PNG-checkable the way the visualizers are (its text half rides
        // --dump-screen --page smp).
        const mod = try itf.Module.createEmpty(allocator, "shot");
        defer mod.deinit();
        const pcm = try allocator.alloc(i16, 24000);
        defer allocator.free(pcm);
        synthShotSample(pcm);
        _ = try mod.appendSample("waveform", "shot.wav", 16000, 1, pcm);
        const smp = &mod.samples[0];
        smp.flags.loop = true;
        smp.loop_begin = 9000;
        smp.loop_end = 17000;
        smp.flags.sustain = true;
        smp.sus_begin = 2500;
        smp.sus_end = 6000;
        st.module = mod;
        selectFirstSample(&st);
        st.smp_ed.cur.idx = smpedit.indexOf(.loop_end);
        if (pcm_shot) {
            // M40's shot twin: THE SAMPLE SURGERY's wave (washes,
            // markers, ramp ink) over the same synthesized sample
            var psc = pcmedit.Scalars.fromSample(smp);
            st.pcm.open(.{ .slot = 1, .name = "waveform" }, .{});
            pcmedit.recomputeMirror(smp.data, &psc, &st.pcm);
            st.pcm_popup = true;
        }
        var i: u32 = 0;
        while (i < frames) : (i += 1) {
            st.frame_no = i;
            frame.beginFrame();
            hud.drawPixels(frame, &st);
            // the song screen's density strip is PIXELS: the text pass
            // leaves those cells transparent for exactly this
            songview.drawPixels(frame, &st);
            insview.drawPixels(frame, &st);
            pcmview.drawPixels(frame, &st);
            frame.composite();
        }
    } else {
        // scripted playback: cursor trail + beat thumps + note flashes,
        // so the 'g' pulse layer is PNG-verifiable headless too
        st.playing = true;
        var i: u32 = 0;
        while (i < frames) : (i += 1) {
            st.frame_no = i;
            st.cursor_row = (i / 8) % st.n_rows;
            st.play_row = (i / 8) % st.n_rows;
            if (st.play_row % 4 == 0 and i % 8 == 0) st.pulse_beat = 0.9;
            st.pulse_beat *= 0.86;
            if (i % 16 == 0) st.chan_flash[(i / 16) % 8] = hud.FLASH_PEAK;
            for (&st.chan_flash) |*fl| fl.* *= hud.FLASH_DECAY;
            frame.beginFrame();
            hud.drawPixels(frame, &st);
            // ... and the cockpit's wordmark, when THIS is the page
            // (`--shot N out.png --page proj`); it self-gates
            projview.drawPixels(frame, &st);
            frame.composite();
        }
    }
    try frame.savePng(allocator, path.ptr, 6);
    std.debug.print("saved {s}\n", .{path});
}

/// A sample worth drawing: a struck tone that blooms and decays into a
/// steady tail, so the peak envelope has shape at both ends of the
/// waveform box. Deterministic — the PNG is an anchor.
fn synthShotSample(out: []i16) void {
    const n: f32 = @floatFromInt(out.len);
    for (out, 0..) |*s, i| {
        const fi: f32 = @floatFromInt(i);
        const t = fi / n;
        const env = if (t < 0.10) t / 0.10 else 0.30 + 0.70 * @exp(-(t - 0.10) * 5.0);
        const ph = fi * 0.06;
        const v = env * (@sin(ph) * 0.70 + @sin(ph * 2.01) * 0.30);
        s.* = @intFromFloat(std.math.clamp(v, -1.0, 1.0) * 30000.0);
    }
}

/// Deterministic demo feed for --shot on the visualizer page: bass with
/// a 120 BPM beat envelope, a chord stack, hash-noise hats, plus pulsing
/// channel/SID levels — continuous across frames so scope/FFT/glow
/// trails render exactly like live playback.
fn synthVizDemo(vs: *vizview.VizState, frame_i: u32) void {
    const spf: u64 = SAMPLE_RATE / 60; // samples per UI frame
    const end: u64 = (@as(u64, frame_i) + 1) * spf;
    const beat_len: u64 = SAMPLE_RATE / 2; // 120 BPM
    const rate_f: f32 = @floatFromInt(SAMPLE_RATE);
    for (0..vizview.WIN) |k| {
        const n = end -| (vizview.WIN - k); // absolute sample index
        const t = @as(f32, @floatFromInt(n)) / rate_f;
        const bt = @as(f32, @floatFromInt(n % beat_len)) / rate_f;
        const benv = @exp(-bt * 8.0);
        const bass = 0.5 * benv * @sin(std.math.tau * 55.0 * t + 2.5 * benv);
        const duck = 1.0 - 0.6 * benv; // sidechain pump
        const chord = 0.11 * duck * (@sin(std.math.tau * 220.0 * t) +
            @sin(std.math.tau * 277.2 * t + 0.4) +
            @sin(std.math.tau * 329.6 * t + 0.9));
        // hats on the offbeat from integer hash noise
        const half = n % (beat_len / 2);
        const henv = if (n % beat_len >= beat_len / 2)
            @exp(-@as(f32, @floatFromInt(half)) / 1400.0)
        else
            0.0;
        const h = (n *% 0x9E3779B97F4A7C15) >> 40;
        const noise = (@as(f32, @floatFromInt(h & 0xFFFF)) / 32768.0) - 1.0;
        const hat = 0.10 * henv * noise;
        const pan = 0.5 + 0.35 * @sin(std.math.tau * 0.31 * t);
        const s = bass + chord + hat;
        vs.smp[k * 2] = s * (1.0 - pan * 0.5);
        vs.smp[k * 2 + 1] = s * (0.5 + pan * 0.5);
    }
    // channel levels: kick / hat / chord voices / arps on beat offsets
    const beat_f = @as(f32, @floatFromInt(end % beat_len)) /
        @as(f32, @floatFromInt(beat_len));
    const beat_no = end / beat_len;
    for (0..8) |ch| {
        const phase = @mod(beat_f + @as(f32, @floatFromInt(ch)) * 0.125, 1.0);
        const on = (beat_no + ch) % @as(u64, if (ch < 2) 1 else 4) == 0;
        vs.chan_levels[ch] = if (on) 0.9 * @exp(-phase * 5.0) else 0.15 * @exp(-phase * 2.0);
    }
    for (8..vizview.MAX_CHAN) |ch| vs.chan_levels[ch] = 0;
    for (0..3) |v| {
        const phase = @mod(beat_f + @as(f32, @floatFromInt(v)) * 0.33, 1.0);
        vs.sid_env[0][v] = 0.8 * @exp(-phase * 3.0);
    }
}

fn runDumpScreen(
    allocator: std.mem.Allocator,
    module: ?*itf.Module,
    sw_module: ?*swmod.SwModule,
    module_path: ?[]const u8,
    swm_path: ?[]const u8,
    proj: ?*const project.Project,
    swi_pool: *const SwiPool,
    wav_paths: []const []const u8,
    page: hud.Page,
    viz: hud.Viz,
    bars: hud.BarStyle,
    sid_channels: [3]u8,
    sid_chan_count: usize,
    sid_model: sid_eng.Model,
    rig_in: ?sidrig.Rig,
    grid: hud.Grid,
    help_open: bool,
    open_dlg: bool,
    len_popup: bool,
    newsw_popup: bool,
    undo_popup: bool,
    export_popup: bool,
    save_popup: bool,
    export_phase: exportedit.Phase,
    bounce_popup: bool,
    bounce_phase: bounceedit.Phase,
    fx_list: ?fxpick.Kind,
    swi_edit: bool,
    smp_edit: bool,
    /// --page pcm: M40's popup twin over the first P## carrying data
    pcm_twin: bool,
    /// --pcm-state edited: two real ops pre-applied for the dump
    pcm_edited: bool,
    chords_face: bool,
    tempo_pane: bool,
    seed_pick: bool,
    /// --import-src: the module THE IMPORT's picker reads (s45).
    import_src: ?[]const u8,
    iti_page: ?insedit.SubPage,
    dust_face: ?dustedit.Face,
    dusk_face: ?duskedit.Face,
    split: bool,
    col_view: hud.ColView,
    /// --page mixfx2: which of the console's two FX faces to open
    /// on — the sends, or the FX + returns settings (XI.2)
    fx_face: u8,
    km: *const keymap.Keymap,
) !void {
    var canvas = try canvas_mod.TextCanvas.init(allocator, 120, 40);
    defer canvas.deinit();

    // a contentless dump mirrors the interactive bare launch: the duet
    // template (untitled song, channels 05-07 = SID voices 1-3) — so
    // --dump-screen pins show what the user actually sees
    const template: ?*itf.Module = if (module == null and sw_module == null and proj == null)
        try itf.Module.createEmpty(allocator, "untitled")
    else
        null;
    defer if (template) |t| t.deinit();
    const mod = if (template) |t| t else module;
    if (template) |t| {
        if (wav_paths.len > 0) try importWavs(allocator, t, wav_paths);
    }
    var chans = sid_channels;
    var chan_count = sid_chan_count;
    var tmpl_rig: ?sidrig.Rig = rig_in;
    if (template != null and chan_count == 0) {
        for (sidrig.homeChans(0), 0..) |ch, v| chans[v] = ch;
        chan_count = 3;
        if (tmpl_rig == null) tmpl_rig = templateRig(sid_model);
    }

    var st = hud.State{
        .module = mod,
        .swm = sw_module,
        .module_path = module_path,
        .swm_path = swm_path,
        .project = proj,
        .grid = grid,
        .help_open = help_open,
        .viz = viz,
        .bar_style = bars,
    };
    st.syncFaces();
    st.setPage(page);
    if (help_open) st.help_page = helpview.pageIndexFor(page);
    st.newsw_popup = newsw_popup;
    st.len_popup = len_popup;
    // the live key's rule, twinned: the cursor on an SW column makes
    // the popup the PHRASE face (a pure .swm grid boots on one)
    if (len_popup) {
        if (swTrackOfCursor(&st)) |trk| {
            if (trk < swmod.MAX_TRACKS) st.len_sw = @intCast(trk);
        }
    }
    st.undo_popup = undo_popup;
    if (export_popup) {
        var est: u32 = 0;
        if (module) |m| {
            const tl = songview.timelineOf(m, if (rig_in) |r| r.sdMask() else 0);
            est = @intFromFloat(@max(0, tl.total));
        }
        const nm: []const u8 = if (module_path) |p| std.fs.path.stem(p) else "untitled";
        st.exp.open(.{ .name = nm, .est_secs = est, .swm_only = module == null });
        st.export_popup = true;
        exportTwinPhase(&st, export_phase);
    }
    // M39's boot twin: a synthesized block over the loaded module —
    // no job runs, bounceTwinPhase fabricates the face
    if (bounce_popup) {
        bounceTwinOpen(&st, module);
        bounceTwinPhase(&st, bounce_phase);
    }
    // VIII.5's boot twin — and the one popup that needs NO synthesis:
    // the report is a pure function of what is loaded, so this is
    // literally what a save of this file would have put up. `--page
    // savereport` on a song with nothing unplaced draws nothing, which
    // is the honest answer and also the test for the quiet case.
    if (save_popup) {
        const nm: []const u8 = if (module_path) |p|
            std.fs.path.basename(p)
        else if (swm_path) |p| std.fs.path.basename(p) else "untitled";
        openSaveReportDump(allocator, &st, mod, sw_module, nm);
    }
    // --page fx / --fx-list: the picker's list, headless (see runSession)
    if (fx_list) |k| {
        st.fxpick = .{ .kind = k };
        st.fx_popup = true;
    }
    if (undo_popup) {
        // the dump owns no session, so it has no history to show — but
        // the scope is a function of the cursor alone, so the popup can
        // still name what it would be showing. A one-frame dump can
        // never see a keypress anyway (GOTCHAS): tools/ptydrive.py is
        // what reads a real stack back.
        var nbuf: [24]u8 = undefined;
        if (undoScope(&st)) |sc| hud.setUndoName(&st, undo.scopeName(sc, &nbuf));
    }
    st.split = split;
    st.col_view = col_view;
    st.fx_face = @min(fx_face, fxedit.N_FACES - 1);
    st.proj_form.widgets = if (mod == null and sw_module != null)
        &projview.FORM_WIDGETS_SWM
    else
        &projview.FORM_WIDGETS;
    st.sid_model_name = modelName(sid_model);
    if (proj) |p| st.chan_hop = p.chan_hop; // the cockpit dump shows it too
    if (proj) |p| st.pat_hop = p.pat_hop;
    if (proj) |pp| { // THE MIXER's dump face reads the .zon's room
        st.mix_room = pp.room;
        st.mix_sid_mute = pp.sid_mute;
    }
    st.rig = tmpl_rig orelse
        legacyRig(chans, chan_count, sid_model, if (mod) |m| m.usedChannels() else 4);
    // X.2's twin (s53's rule: the dump takes the same road): a SW module
    // names its own chips here too, or the headless project page would
    // show four parked chips for a session that has two live ones
    if (sw_module) |sm|
        st.rig = st.rig.adoptFileChips(sm.chips(), @enumFromInt(@intFromEnum(sid_model)));
    for (st.rig.chips, 0..) |c, ci| st.sid_voice_chan[ci] = c.chans;
    buildKeyHint(&st, km);
    st.sid_mask = st.rig.sdMask();
    if (st.swmView()) |sm| initSwmView(&st, sm) else if (st.swm) |sm| initSwmPtns(&st, sm);
    st.used_chans = if (mod != null)
        st.rig.colCount()
    else if (st.swmView()) |sm| sm.tracks() else 8;
    st.cursor_row = 4;
    st.cursor_chan = 1;
    st.sid_pool = swi_pool.insts;
    st.sid_files = swi_pool.names;
    st.swi_dirty = swi_pool.dirty;
    // land on the first SID instrument, IF this session HAS one. It
    // asks for CONTENT, not for the section: since VIII.3b a duet
    // template has 36 empty S## slots and a rig, so `secExists(.pool)`
    // is true from the first frame and would open the rack on an empty
    // SID page instead of the song's own samples. And it picks the
    // SECTION: an .swm session's instruments are its BANK, which no
    // longer starts where the pool ends being empty.
    if (st.poolUsed() > 0)
        st.selectSlot(st.sidBase())
    else if (st.swm != null)
        st.selectSlot(st.secBase(.bank));
    if (swi_edit and st.swiSel() != null) {
        st.ins_focus = .editor; // --page swi: the cursor starts INSIDE
        swiedit.refocus(&st.swi_ed, st.swiSel().?);
    }
    if (smp_edit) selectFirstSample(&st); // --page smp: ... the sample's
    if (pcm_twin) { // --page pcm: M40's popup over the first P## with data
        selectFirstSample(&st);
        pcmTwinOpen(allocator, mod, &st, pcm_edited);
    }
    if (iti_page) |sub| selectFirstInstrument(&st, sub); // --ins-page: I##'s
    // XIII.b — the dump's own DUST mirror (the live road syncs it once a
    // frame; this path never runs a frame)
    if (proj) |dp| {
        if (dp.dust_bank.len >= dustm.PATCHES) st.dust_bank = dp.dust_bank[0..dustm.PATCHES];
        // XIV — and DUSK's (the headless-dump gotcha: set in all three
        // state builders or the dump quietly shows a default)
        if (dp.dusk_bank.len >= duskm.PATCHES) st.dusk_bank = dp.dusk_bank[0..duskm.PATCHES];
    }
    if (dust_face) |face| selectFirstDust(&st, face); // --dust-face: D##'s
    if (dusk_face) |face| selectFirstDusk(&st, face); // --dusk-face: K##'s (XIV)
    // the dump's own mirror — the module's table, else the project's
    // session chords (the live road mirrors activeChords per frame)
    if (st.swm) |sm|
        st.chords_view = sm.chords
    else if (proj) |p|
        st.chords_view = p.chords[0..p.chords_len];
    if (chords_face) {
        // --page chords: the first SID instrument, THE CHORD FACE focused
        // (the POOL when it holds something, else the module's bank —
        // `sidBase()` alone would land in a 36-slot empty S## section)
        if (st.poolUsed() > 0 or st.swm != null) {
            st.selectSlot(if (st.poolUsed() > 0) st.sidBase() else st.secBase(.bank));
            st.ins_focus = .chords;
        }
    }
    // the tempo pane's dump mirrors (s80) — the module's table and the
    // shown subtune's pair, exactly what the live road syncs per frame
    if (st.swm) |sm2| {
        st.tempo_view = sm2.tempo_table;
        if (sm2.subtune_tempos.len > 0)
            st.tempo_pair_view = sm2.subtune_tempos[@min(st.sub_view, sm2.subtune_tempos.len - 1)];
    }
    // --page tempo: the song face with THE TEMPO PANE focused
    if (tempo_pane and st.swm != null) st.seq_on_tempo = true;
    // --page seed: +I##'s picker, which needs NO synthesis and no second
    // file — the rows are this song's own samples, and the target the
    // title names is the first empty I##
    if (seed_pick) {
        st.seed_popup = true;
        st.seed = .{};
    }
    // --import-src: THE IMPORT's picker over the rack (s45; V.3's second
    // kind included — the extension picks it here exactly as it does
    // live). The dump owns this module for exactly one frame — nothing
    // here can import, so no session ever sees it.
    var imp_mod: ?insimport.Owned = null;
    defer if (imp_mod) |m| m.deinit();
    if (import_src) |ipath| {
        imp_mod = switch (insimport.kindOf(ipath)) {
            .it => blk: {
                const m = loadItFile(allocator, ipath) catch break :blk null;
                break :blk insimport.Owned{ .it = m };
            },
            .swm => blk: {
                const m = loadSwmFile(allocator, ipath) catch break :blk null;
                break :blk insimport.Owned{ .swm = m };
            },
        };
        if (imp_mod) |m| {
            st.import_src = m.view();
            st.import_name = std.fs.path.basename(ipath);
            st.import_popup = true;
        }
    }
    st.seedChordSel(); // the column shows what $7F runs (the live twin)
    st.noteInsSelection(); // seed the LAST chip for headless dumps
    // the rack's scroll is the SESSION's, once a frame — the dump has to
    // run it too or `--page ins` is not a twin of the screen (s53: the
    // page that drew nothing at all was invisible to every dump test,
    // because the dump left `ins_scroll` at 0 and got lucky)
    st.clampRackScroll(insview.listHeight(canvas.h, &st));
    // XIII: the cockpit's DUST rows degrade with the height, and the
    // key path resolves the same rung the draw path does
    st.proj_h = canvas.h;
    mixerview.clampMixScroll(&st, canvas.w); // ... and the console's (IX.7)
    fxview.clampScroll(&st, canvas.w); // ... and its FX face's (M32)
    // the tempo pane's FIT is a frame fact too (s80/IX.7's lesson)
    st.tempo_pane_fits = if (st.swm) |tsm| swmsongview.paneFits(tsm, canvas.w) else false;
    syncPattern(&st);

    drawPage(&canvas, &st, km);
    if (open_dlg) {
        // --page open: the file dialog over the pattern chrome, pinned
        // to tests/corpus (falls back to cwd) with a BLANK config so
        // the dump never depends on the user's favorites
        var cfg = configm.Config{ .gpa = allocator };
        defer cfg.deinit();
        var dlg = filedialog.FileDialog{ .gpa = allocator };
        defer dlg.deinit();
        const pin = "tests/corpus";
        const dir_ok = if (std.fs.cwd().access(pin, .{})) true else |_| false;
        if (dir_ok) dlg.openAt(.any, st.fileMode(), pin) else dlg.openFor(.any, st.fileMode(), &cfg);
        filedialog.FileDialog.setDrawConfig(&cfg);
        dlg.draw(&canvas, &st);
    }
    const text = try canvas.dumpAlloc(allocator);
    defer allocator.free(text);
    try std.fs.File.stdout().writeAll(text);
}

/// The one page-draw dispatcher (terminal + dump share it); the help
/// popup overlays whatever screen is active.
fn drawPage(canvas: *canvas_mod.TextCanvas, st: *hud.State, km: *const keymap.Keymap) void {
    switch (st.page()) {
        .pattern => hud.drawText(canvas, st),
        .instruments => insview.drawText(canvas, st),
        .project => projview.drawText(canvas, st),
        .song => songview.drawText(canvas, st),
        .song_swm => swmsongview.drawText(canvas, st),
        .mixer => mixerview.drawText(canvas, st),
        .mixer_fx => fxview.drawText(canvas, st),
        .visualizer => vizview.drawText(canvas, st),
    }
    if (st.len_popup) hud.drawLenPopup(canvas, st);
    if (st.newsw_popup) hud.drawNewSwPopup(canvas, st);
    if (st.goto_popup) hud.drawGotoPopup(canvas, st);
    if (st.undo_popup) hud.drawUndoPopup(canvas, st);
    if (st.fx_popup) hud.drawFxPopup(canvas, st);
    if (st.ops_popup) hud.drawOpsPopup(canvas, st, km);
    if (st.seq_popup) hud.drawSeqPopup(canvas, st);
    if (st.import_popup) insview.drawImportPopup(canvas, st);
    if (st.seed_popup) insview.drawSeedPopup(canvas, st);
    if (st.help_open) helpview.draw(canvas, st, km);
    if (st.export_popup) exportview.draw(canvas, st);
    if (st.bounce_popup) bounceview.draw(canvas, st);
    if (st.pcm_popup) pcmview.draw(canvas, st);
    // VIII.5: last, because it arrives AFTER a save — whatever was on
    // screen when ^S landed is what it should sit on top of
    if (st.save_popup) hud.drawSaveReportPopup(canvas, st);
}

/// SWM module info dump (headless verification vs SID-Wizard's editor).
fn dumpSwm(sm: *const swmod.SwModule) !void {
    var bw = std.fs.File.stdout().writer(&.{});
    const w = &bw.interface;
    const h = &sm.header;
    try w.print(
        "SWM \"{s}\"  fspeed {d}x  driver {d}  tuning {d}  hilite {d}\n",
        .{ swmod.authorTrim(h), h.fspeed, h.driver_type, h.tuning_type, h.highlight },
    );
    // M27: the DUMP describes a FILE, so it prints the SAVED counts —
    // the address space (127 phrases, always) is a fact about the
    // editor, not about the module on disk.
    try w.print("subtunes {d}  patterns {d}  instruments {d}  chords {d}B  tempoprogs {d}B\n", .{
        sm.subtuneCount(),    sm.patternCount(),  sm.instrumentCount(),
        sm.chordsSavedLen(),  sm.tempo_table.len,
    });
    for (sm.subtune_tempos, 0..) |pair, st| {
        try w.print("subtune {d} tempo pair {X:0>2} {X:0>2}\n", .{ st, pair[0], pair[1] });
    }
    for (sm.sequences, 0..) |seq, i| {
        try w.print("seq {d} (subtune {d} trk {d}):", .{ i, i / 3, i % 3 });
        for (seq) |b| try w.print(" {X:0>2}", .{b});
        try w.print("\n", .{});
    }
    try w.flush();
    // ... and the same rule one line further (VIII.6): the BANK is the
    // address space now, so walking `instruments` printed 36 default
    // bodies for a six-instrument file. The dump describes a FILE.
    for (sm.instruments[0..sm.instrumentCount()], 0..) |*inst, i| {
        var nbuf: [16]u8 = undefined;
        const tag = std.fmt.bufPrint(&nbuf, "ins {d:0>2}", .{i + 1}) catch "ins ??";
        try dumpSwi(inst, tag);
    }
    if (sm.chords.len > 0) {
        try w.print("chords:", .{});
        for (sm.chords) |b| try w.print(" {X:0>2}", .{b});
        try w.print("\n", .{});
    }
    if (sm.tempo_table.len > 0) {
        try w.print("tempotable:", .{});
        for (sm.tempo_table) |b| try w.print(" {X:0>2}", .{b});
        try w.print("\n", .{});
    }
    try w.flush();
}

/// SWM pattern dump (1-based pattern number like the orderlist).
fn dumpSwmPattern(sm: *const swmod.SwModule, num: usize) !void {
    var bw = std.fs.File.stdout().writer(&.{});
    const w = &bw.interface;
    if (num == 0 or num > sm.patterns.len) return usageError("pattern number out of range");
    const p = &sm.patterns[num - 1];
    try w.print("pattern {d}: {d} rows\n", .{ num, p.rows });
    var nb: [3]u8 = undefined;
    for (p.rows_data, 0..) |row, r| {
        const note = swmod.noteText(row.note, &nb);
        try w.print("{X:0>2}| {s: <3} ", .{ r, note });
        if (row.ins != 0) {
            try w.print("{X:0>2} ", .{row.ins});
        } else {
            try w.print(".. ", .{});
        }
        if (row.fx != 0) {
            if (row.fx < 0x20) {
                try w.print("{X:0>2}{X:0>2}\n", .{ row.fx, row.val });
            } else {
                try w.print("{X:0>2}..\n", .{row.fx});
            }
        } else {
            try w.print("....\n", .{});
        }
    }
    try w.flush();
}

/// Text dump of a parsed SID-Wizard instrument (headless verification —
/// compare against SID-Wizard's own instrument editor display).
fn dumpSwi(inst: *const swinst.SwInstrument, fname: []const u8) !void {
    var bw = std.fs.File.stdout().writer(&.{});
    const w = &bw.interface;
    const ct = inst.ctrl();
    try w.print("=== {s}  ({s}, {d} bytes)\n", .{ inst.nameTrim(), fname, inst.size });
    try w.print(
        "ADSR {X:0>2}/{X:0>2}  HR {X:0>2}/{X:0>2} timer {d}{s}  vib amp {d} rate {d} delay ${X:0>2} type {d}\n",
        .{
            inst.byte(swinst.OFF_AD),        inst.byte(swinst.OFF_SR),
            inst.byte(swinst.OFF_HR_AD),     inst.byte(swinst.OFF_HR_SR),
            ct.hr_timer,                     if (ct.staccato == 1) " STACCATO" else "",
            inst.vibAmplitude(),             inst.vibRate(),
            inst.byte(swinst.OFF_VIB_DELAY), ct.vib_type,
        },
    );
    try w.print(
        "arpspeed {d} (pw-multi {} flt-multi {})  chord {d}  octave {d}  frame1-wf ${X:0>2} ({s})  " ++
            "reset pw {} flt {}  gateoff wf ${X:0>2} pw ${X:0>2} flt ${X:0>2}\n",
        .{
            inst.arpSpeed(),                        inst.pwMultispeed(),
            inst.fltMultispeed(),                   inst.byte(swinst.OFF_DEF_CHORD),
            inst.octaveShift(),                     inst.byte(swinst.OFF_FRAME1_WF),
            if (ct.frame1_wf == 1) "on" else "off", ct.pw_no_reset == 0,
            ct.flt_no_reset == 0,                   inst.byte(swinst.OFF_GATEOFF_WF),
            inst.byte(swinst.OFF_GATEOFF_PW),       inst.byte(swinst.OFF_GATEOFF_FLT),
        },
    );
    const tables = [3]struct { name: []const u8, rows: []const swinst.SwInstrument.Row }{
        .{ .name = "WF-ARP-DET", .rows = inst.wfTable() },
        .{ .name = "PULSE", .rows = inst.pwTable() },
        .{ .name = "FILTER", .rows = inst.fltTable() },
    };
    for (tables) |t| {
        try w.print("{s}:", .{t.name});
        for (t.rows, 0..) |r, i| {
            try w.print("  {X:0>2}:[{X:0>2} {X:0>2} {X:0>2}]", .{ i, r[0], r[1], r[2] });
        }
        try w.print("\n", .{});
    }
    try w.print("\n", .{});
    try w.flush();
}

/// M6a verification: play SID-Wizard instruments through the SW voice
/// runtime + reSID. Two notes per instrument (script in swrig.zig).
/// With a wav path: headless render + per-instrument peak report.
fn runSwiTest(
    allocator: std.mem.Allocator,
    maybe_wav: ?[]const u8,
    swi_pool: *const SwiPool,
    model: sid_eng.Model,
    quality: sidrig.Quality,
) !void {
    const n_used = swi_pool.count();
    if (n_used == 0)
        return usageError("--swi-test needs .swi files (args or --swi-dir)");
    // the LOADED head of the address space, never all 36 slots (VIII.3b)
    const used_insts = swi_pool.insts[0..n_used];

    const engine = try allocator.create(sid_eng.SidEngine);
    defer allocator.destroy(engine);
    engine.* = sid_eng.SidEngine.init(SAMPLE_RATE);
    defer engine.deinit();
    _ = try engine.addSid(model, @enumFromInt(@intFromEnum(quality)));
    engine.setLane(0, 50.0);

    const sp = try allocator.create(swrig.ScriptPlayer);
    defer allocator.destroy(sp);
    sp.* = .{ .jam = .{ .pool = used_insts } };
    engine.frame_ctx = sp;
    engine.frame_fn = swrig.ScriptPlayer.frameFn;
    engine.enabled.store(true, .release);

    const total_frames: u64 =
        @as(u64, sp.totalFrames()) * SAMPLE_RATE / 50;

    if (maybe_wav) |path| {
        var out: std.ArrayList(f32) = .{};
        defer out.deinit(allocator);
        var buf: [4096 * 2]f32 = undefined;
        const spi: u64 = @as(u64, sp.frames_per_inst) * SAMPLE_RATE / 50; // samples/inst
        var peaks = try allocator.alloc(f32, n_used);
        defer allocator.free(peaks);
        @memset(peaks, 0);
        var total: u64 = 0;
        while (total < total_frames) {
            // explicit usize: @min with a comptime bound range-narrows the
            // result type and n*2 would wrap (the CLAUDE.md wav.zig gotcha)
            const n: usize = @intCast(@min(buf.len / 2, total_frames - total));
            @memset(buf[0 .. n * 2], 0);
            engine.render(buf[0 .. n * 2], .{});
            try out.appendSlice(allocator, buf[0 .. n * 2]);
            for (buf[0 .. n * 2], 0..) |s, si| {
                const idx = @min((total + si / 2) / spi, peaks.len - 1);
                peaks[idx] = @max(peaks[idx], @abs(s));
            }
            total += n;
        }
        try wav.writeStereo16(path, SAMPLE_RATE, out.items);
        var global_peak: f32 = 0;
        for (used_insts, peaks, 0..) |*inst, p, idx| {
            const fname = if (idx < swi_pool.names.len) swi_pool.names[idx] else "";
            std.debug.print("  S{d:0>2} {s: <8} peak {d:.3}  {s}{s}\n", .{
                idx + 1,                             inst.nameTrim(),
                p,                                   fname,
                if (p < 0.01) "  (SILENT?)" else "",
            });
            global_peak = @max(global_peak, p);
        }
        const secs = @as(f64, @floatFromInt(total)) / @as(f64, SAMPLE_RATE);
        std.debug.print("swi-test: rendered {d:.1}s, {d} instruments -> {s}\n", .{
            secs, n_used, path,
        });
        if (global_peak < 0.01) return error.SwiSilent;
    } else {
        audio.active_sid = engine;
        defer audio.active_sid = null;
        try audio.start(SAMPLE_RATE);
        defer audio.stop();
        const secs = sp.totalFrames() / 50;
        std.debug.print("swi-test: playing {d} instruments (~{d}s)...\n", .{
            n_used, secs,
        });
        std.Thread.sleep(@as(u64, secs + 1) * std.time.ns_per_s);
    }
}

/// XIII.a — `--dust-test`: the DEFAULT PATCH through a REAL slot, on a
/// real reSID instance, with no song, no project and no device in the
/// way. The `--sid-test` twin: with a wav path it renders headless and
/// refuses to claim success on silence; without one it plays the same
/// script out loud.
///
/// The script is an arpeggio with a HELD tail — four note-ons, one
/// note-off — because that is the whole of XIII.a's engine: dispatch,
/// retrigger (gate down, gate up, inside one span) and release through
/// the chip's own envelope.
fn runDustTest(
    allocator: std.mem.Allocator,
    maybe_wav: ?[]const u8,
    quality: sidrig.Quality,
) !void {
    var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    const rack = try allocator.create(dustrack.DustRack);
    defer allocator.destroy(rack);
    rack.* = dustrack.DustRack.init(SAMPLE_RATE);
    defer rack.deinit();
    try rack.arm(0, &bank, 0, quality);
    rack.enabled.store(true, .release);

    // C-4 E-4 G-4 C-5, then let the last one ring out
    const script = [_]u8{ 49, 53, 56, 61 };
    const step_frames: usize = SAMPLE_RATE / 2; // half a second each
    const total: usize = step_frames * (script.len + 2);

    if (maybe_wav) |path| {
        var out: std.ArrayList(f32) = .{};
        defer out.deinit(allocator);
        var buf: [2048 * 2]f32 = undefined;
        var done: usize = 0;
        var peak: f32 = 0;
        var next: usize = 0;
        while (done < total) {
            if (next < script.len and done >= next * step_frames) {
                rack.slots[0].pushNoteOn(script[next], 1);
                next += 1;
            } else if (next == script.len and done >= (script.len + 1) * step_frames) {
                rack.slots[0].pushNoteOff(script[script.len - 1]);
                next += 1;
            }
            // @as(usize, ...): @min with a comptime bound NARROWS the
            // result type, and `n * 2` then wraps to zero at a full
            // span — the wav writer's own comment, and the sixth time
            // this has bitten (GOTCHAS § Zig 0.15)
            const n: usize = @min(@as(usize, buf.len / 2), total - done);
            @memset(buf[0 .. n * 2], 0);
            rack.render(buf[0 .. n * 2], .{});
            try out.appendSlice(allocator, buf[0 .. n * 2]);
            for (buf[0 .. n * 2]) |v| peak = @max(peak, @abs(v));
            done += n;
        }
        try wav.writeStereo16(path, SAMPLE_RATE, out.items);
        const p = &bank[0];
        std.debug.print(
            "dust-test: SYN1 = D01 \"{s}\" ({s}, {d} voices, detune {d}/{d}/{d} c)\n" ++
                "dust-test: rendered {d:.1}s  peak {d:.3}  -> {s}\n",
            .{
                p.nameTrim(),         p.model.name(),        @as(usize, 3),
                p.detune_cents[0],    p.detune_cents[1],     p.detune_cents[2],
                @as(f32, @floatFromInt(total)) / @as(f32, @floatFromInt(SAMPLE_RATE)),
                peak,                 path,
            },
        );
        if (peak < 0.01) return error.DustSilent;
    } else {
        // the live road: a player-less session, so the rack renders
        // from the callback itself
        audio.active_dust = rack;
        defer audio.active_dust = null;
        try audio.start(SAMPLE_RATE);
        defer audio.stop();
        std.debug.print("dust-test: playing the default patch — C-4 E-4 G-4 C-5...\n", .{});
        for (script) |n| {
            rack.slots[0].pushNoteOn(n, 1);
            std.Thread.sleep(500 * std.time.ns_per_ms);
        }
        std.Thread.sleep(500 * std.time.ns_per_ms);
        rack.slots[0].pushNoteOff(script[script.len - 1]);
        std.Thread.sleep(700 * std.time.ns_per_ms);
        std.debug.print("dust-test: done\n", .{});
    }
}

/// XIV — DUSK's own smoke test, `--dust-test`'s twin: the DEFAULT PATCH
/// (AFTERGLOW — the built-in morph table at morph 0, a saw) through a
/// real slot with no song, no project and no device in the way. The
/// script is the same arpeggio with a held tail, plus a morph sweep on
/// the last note so the one gesture IT cannot make is in the render.
fn runDuskTest(allocator: std.mem.Allocator, maybe_wav: ?[]const u8) !void {
    var bank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch());
    const rack = try allocator.create(duskrack.DuskRack);
    defer allocator.destroy(rack);
    rack.* = duskrack.DuskRack.init(SAMPLE_RATE, allocator);
    defer rack.deinit();
    rack.buildSets(&bank, &.{}); // no song: every K## is the built-in
    try rack.arm(0, &bank, 0);
    rack.enabled.store(true, .release);

    // C-4 E-4 G-4 C-5, then let the last one ring; the tail MORPHS
    const script = [_]u8{ 49, 53, 56, 61 };
    const step_frames: usize = SAMPLE_RATE / 2; // half a second each
    const total: usize = step_frames * (script.len + 2);

    if (maybe_wav) |path| {
        var out: std.ArrayList(f32) = .{};
        defer out.deinit(allocator);
        var buf: [2048 * 2]f32 = undefined;
        var done: usize = 0;
        var peak: f32 = 0;
        var next: usize = 0;
        while (done < total) {
            if (next < script.len and done >= next * step_frames) {
                rack.slots[0].pushNoteOn(script[next], 1);
                next += 1;
            } else if (next == script.len and done >= (script.len + 1) * step_frames) {
                rack.slots[0].pushNoteOff(script[script.len - 1]);
                next += 1;
            }
            // THE MORPH KNOB IS LIVE: sweep it over the whole script so
            // the render carries the synth's own gesture (saw > pulse >
            // sine on the built-in table)
            bank[0].morph = @as(f32, @floatFromInt(done)) / @as(f32, @floatFromInt(total));
            // usize, explicitly: @min with a comptime bound narrows and
            // n*2 wraps to an empty slice (GOTCHAS § Zig 0.15, seventh)
            const n: usize = @min(@as(usize, buf.len / 2), total - done);
            @memset(buf[0 .. n * 2], 0);
            rack.render(buf[0 .. n * 2], .{});
            try out.appendSlice(allocator, buf[0 .. n * 2]);
            for (buf[0 .. n * 2]) |v| peak = @max(peak, @abs(v));
            done += n;
        }
        try wav.writeStereo16(path, SAMPLE_RATE, out.items);
        const p = &bank[0];
        std.debug.print(
            "dusk-test: DUSK1 = K01 \"{s}\" (built-in table, {d} frames x {d}, ADSR {X:0>4})\n" ++
                "dusk-test: rendered {d:.1}s  peak {d:.3}  -> {s}\n",
            .{
                p.nameTrim(),
                duskm.BUILTIN_FRAMES,
                duskm.BUILTIN_FLEN,
                p.adsr,
                @as(f32, @floatFromInt(total)) / @as(f32, @floatFromInt(SAMPLE_RATE)),
                peak,
                path,
            },
        );
        if (peak < 0.01) return error.DuskSilent;
    } else {
        audio.active_dusk = rack;
        defer audio.active_dusk = null;
        try audio.start(SAMPLE_RATE);
        defer audio.stop();
        std.debug.print("dusk-test: playing the default patch — C-4 E-4 G-4 C-5...\n", .{});
        for (script) |n| {
            rack.slots[0].pushNoteOn(n, 1);
            std.Thread.sleep(500 * std.time.ns_per_ms);
        }
        std.Thread.sleep(500 * std.time.ns_per_ms);
        rack.slots[0].pushNoteOff(script[script.len - 1]);
        std.Thread.sleep(700 * std.time.ns_per_ms);
        std.debug.print("dusk-test: done\n", .{});
    }
}

/// M5 smoke test: reSID + the multispeed frame lanes (50/100/200 Hz),
/// driven by the hardcoded register test player. With a wav path it runs
/// headless; without, it plays 6 seconds on the audio device.
fn runSidTest(
    allocator: std.mem.Allocator,
    maybe_wav: ?[]const u8,
    model: sid_eng.Model,
    quality: sidrig.Quality,
) !void {
    const engine = try allocator.create(sid_eng.SidEngine);
    defer allocator.destroy(engine);
    engine.* = sid_eng.SidEngine.init(SAMPLE_RATE);
    defer engine.deinit();
    // s64: the diagnostics honour --sid-quality too, so the three
    // sampling methods can be A/B'd from the one path that plays a
    // known script through a known chip.
    _ = try engine.addSid(model, @enumFromInt(@intFromEnum(quality)));
    engine.setLane(0, 50.0);
    engine.setLane(1, 100.0);
    engine.setLane(2, 200.0);

    const tp = try allocator.create(sid_test.TestPlayer);
    defer allocator.destroy(tp);
    tp.* = .{};
    engine.frame_ctx = tp;
    engine.frame_fn = sid_test.TestPlayer.frameFn;
    engine.enabled.store(true, .release);

    if (maybe_wav) |path| {
        const seconds = 6;
        var out: std.ArrayList(f32) = .{};
        defer out.deinit(allocator);
        var buf: [4096 * 2]f32 = undefined;
        var total: u64 = 0;
        var peak: f32 = 0;
        while (total < seconds * SAMPLE_RATE) {
            @memset(buf[0..], 0);
            engine.render(buf[0..], .{});
            try out.appendSlice(allocator, buf[0..]);
            for (buf) |s| peak = @max(peak, @abs(s));
            total += 4096;
        }
        try wav.writeStereo16(path, SAMPLE_RATE, out.items);
        std.debug.print(
            "sid-test: rendered {d}s  peak {d:.3}  frames 1x={d} 2x={d} 4x={d}  -> {s}\n",
            .{ seconds, peak, tp.f50, tp.f100, tp.f200, path },
        );
        if (peak < 0.01) return error.SidSilent;
    } else {
        audio.active_sid = engine;
        defer audio.active_sid = null;
        try audio.start(SAMPLE_RATE);
        defer audio.stop();
        std.debug.print("sid-test: playing 6s — bass @50Hz, pw+hats @100Hz, arp @200Hz...\n", .{});
        std.Thread.sleep(6 * std.time.ns_per_s);
        std.debug.print("sid-test: done ({d}/{d}/{d} lane frames)\n", .{ tp.f50, tp.f100, tp.f200 });
    }
}

/// `--bench` (M17): the CPU answer stays MEASURED. Offline,
/// deterministic, no device — synthetic worst cases through the REAL
/// mix paths, virgin vs armed, ×-realtime per stage. The session-28
/// numbers (1 chip 72×, 4 chips 17×, the dream under 10% of a core)
/// become something the tree re-prints instead of a claim. Grows a
/// stage per rung: I.3c adds the EQs, I.3e the dynamics.
fn runBench(allocator: std.mem.Allocator) !void {
    const SECS = 4;
    const frames_total: usize = SECS * SAMPLE_RATE;
    var buf: [4096 * 2]f32 = undefined;

    std.debug.print("bench: {d}s of audio per stage at {d} Hz (one core)\n\n", .{ SECS, SAMPLE_RATE });

    // ---- PCM: a 52-voice worst case (every live column retriggers a
    // looped sample — the mixer never gets an idle voice)
    const m = try itf.Module.createSeeded(allocator, "bench");
    defer m.deinit();
    const pcm = try allocator.alloc(i16, 8000);
    defer allocator.free(pcm);
    for (pcm, 0..) |*s, i| {
        const ph = @as(f32, @floatFromInt(i)) * 0.05;
        s.* = @intFromFloat(@sin(ph) * 24000.0);
    }
    const si = try m.appendSample("tone", "tone.wav", 8363, 1, pcm);
    m.samples[si - 1].flags.loop = true;
    m.samples[si - 1].loop_begin = 0;
    m.samples[si - 1].loop_end = 8000;
    var ch: usize = 0;
    while (ch < 52) : (ch += 1) {
        m.patterns[0].cells[ch] = .{ .note = @intCast(40 + ch % 24), .ins = 1 };
    }

    var room: dsp.Room = .{};
    var room_gen = std.atomic.Value(u32).init(1);
    const p = try allocator.create(pl.Player);
    defer allocator.destroy(p);

    const Stage = struct {
        fn run(pp: *pl.Player, total: usize, b: []f32) u64 {
            var warm: usize = 0; // 200 ms untimed: caches, branch state
            while (warm < SAMPLE_RATE / 5) {
                const n = @min(b.len / 2, SAMPLE_RATE / 5 - warm);
                @memset(b[0 .. n * 2], 0);
                pp.render(b[0 .. n * 2]);
                warm += n;
            }
            var t = std.time.Timer.start() catch unreachable;
            var done: usize = 0;
            while (done < total) {
                const n = @min(b.len / 2, total - done);
                @memset(b[0 .. n * 2], 0);
                pp.render(b[0 .. n * 2]);
                done += n;
            }
            return t.read();
        }
        fn line(name: []const u8, ns: u64, total: usize) void {
            const secs = @as(f64, @floatFromInt(ns)) / 1e9;
            const audio_secs = @as(f64, @floatFromInt(total)) / SAMPLE_RATE;
            std.debug.print("  {s:<26} {d:>7.1}x realtime  ({d:>5.1} ms/s of audio)\n", .{
                name, audio_secs / secs, secs / audio_secs * 1000.0,
            });
        }
    };

    // a 2 s untimed spin first: the M-series scheduler boosts the core
    // under sustained load, and the first stage must not pay for the
    // ramp (measured: the same code read 66x cold and 108x warm)
    p.* = pl.Player.init(m, SAMPLE_RATE);
    p.playing.store(true, .release);
    _ = Stage.run(p, SAMPLE_RATE * 2, &buf);

    p.* = pl.Player.init(m, SAMPLE_RATE);
    p.playing.store(true, .release);
    Stage.line("PCM 52 voices, virgin", Stage.run(p, frames_total, &buf), frames_total);

    p.* = pl.Player.init(m, SAMPLE_RATE);
    p.wireRoom(&room, &room_gen);
    room.it_sum.fader = .{ .on = true, .db = -3.0 };
    p.playing.store(true, .release);
    Stage.line("PCM 52 voices, SUM armed", Stage.run(p, frames_total, &buf), frames_total);

    // ---- the EQs (I.3c): the worst case is one 3-band per live
    // column — 52 strips through the shared scratch, plus sum + master
    room.it_sum.eq = .{ .on = true, .lo_db = 2, .mid_db = -1, .hi_db = 1 };
    for (0..52) |ci| room.chan_eq[ci] = .{ .on = true, .lo_db = 3, .hi_db = -2 };
    _ = room_gen.fetchAdd(1, .release);
    p.* = pl.Player.init(m, SAMPLE_RATE);
    p.wireRoom(&room, &room_gen);
    p.playing.store(true, .release);
    Stage.line("PCM 52 voices, 52 CH EQs+SUM EQ", Stage.run(p, frames_total, &buf), frames_total);
    for (0..52) |ci| room.chan_eq[ci] = .{};
    room.it_sum.eq = .{};
    _ = room_gen.fetchAdd(1, .release);

    // ---- the MASTER chain alone (in place over a full buffer)
    {
        var mc: dsp.MasterChain = .{};
        room.master.fader = .{ .on = true, .db = -3.0 };
        _ = room_gen.fetchAdd(1, .release);
        mc.wire(&room, &room_gen, SAMPLE_RATE);
        var t = std.time.Timer.start() catch unreachable;
        var done: usize = 0;
        while (done < frames_total) {
            const n = @min(buf.len / 2, frames_total - done);
            mc.process(buf[0 .. n * 2]);
            done += n;
        }
        Stage.line("MASTER chain armed", t.read(), frames_total);
        room.master.eq = .{ .on = true, .lo_db = 2, .mid_db = -1, .hi_db = 1 };
        _ = room_gen.fetchAdd(1, .release);
        var t2 = std.time.Timer.start() catch unreachable;
        var done2: usize = 0;
        while (done2 < frames_total) {
            const n = @min(buf.len / 2, frames_total - done2);
            mc.process(buf[0 .. n * 2]);
            done2 += n;
        }
        Stage.line("MASTER chain, fader+EQ", t2.read(), frames_total);
        // the dynamics (I.3e): comp + limiter WORKING, not idling —
        // the buffer refills hot enough to cross both thresholds
        room.comp = .{ .on = true, .thr_db = -18, .ratio = 4 };
        room.lim = .{ .on = true, .ceil_db = -1.0 };
        _ = room_gen.fetchAdd(1, .release);
        var t3 = std.time.Timer.start() catch unreachable;
        var done3: usize = 0;
        while (done3 < frames_total) {
            const n = @min(buf.len / 2, frames_total - done3);
            for (buf[0 .. n * 2], 0..) |*s, bi| s.* = 0.9 *
                @sin(@as(f32, @floatFromInt(done3 * 2 + bi)) * 0.01);
            mc.process(buf[0 .. n * 2]);
            done3 += n;
        }
        Stage.line("MASTER chain, EQ+comp+limiter", t3.read(), frames_total);
        room.comp = .{};
        room.lim = .{};
        room.master = .{};
        _ = room_gen.fetchAdd(1, .release);
    }

    // ---- THE SEND FX (M32): each unit over a full bus, then all four
    // at once — what an armed rack costs the callback it runs in
    {
        const rack = try allocator.create(fx.FxRack);
        defer allocator.destroy(rack);
        rack.* = .{};
        rack.wire(&room, &room_gen, SAMPLE_RATE);
        const Fx = struct {
            fn run(r: *fx.FxRack, total: usize, b: []f32) u64 {
                var t = std.time.Timer.start() catch unreachable;
                var done: usize = 0;
                while (done < total) {
                    const n = @min(b.len / 2, total - done);
                    _ = r.begin(n);
                    const tp = r.taps(0, n);
                    for (b[0 .. n * 2], 0..) |*s, bi| s.* = 0.4 *
                        @sin(@as(f32, @floatFromInt(done * 2 + bi)) * 0.02);
                    tp.addStrip(b[0 .. n * 2], @splat(0.5));
                    r.process(b[0 .. n * 2]);
                    done += n;
                }
                return t.read();
            }
        };
        const names = [_][]const u8{ "DELAY", "REVERB", "CHORUS", "DRIVE" };
        for (names, 0..) |nm, ui| {
            room.fx = .{};
            switch (@as(fx.Unit, @enumFromInt(ui))) {
                .delay => room.fx.delay = .{ .on = true, .fdbk = 60 },
                .reverb => room.fx.reverb = .{ .on = true, .space = .hall },
                .chorus => room.fx.chorus = .{ .on = true, .voices = 4 },
                .drive => room.fx.drive = .{ .on = true, .drive = 70 },
            }
            _ = room_gen.fetchAdd(1, .release);
            var lbuf: [40]u8 = undefined;
            Stage.line(
                std.fmt.bufPrint(&lbuf, "SEND FX: {s} alone", .{nm}) catch nm,
                Fx.run(rack, frames_total, &buf),
                frames_total,
            );
        }
        room.fx = .{
            .delay = .{ .on = true, .fdbk = 60, .to_rev = 40 },
            .reverb = .{ .on = true, .space = .hall },
            .chorus = .{ .on = true, .voices = 4 },
            .drive = .{ .on = true, .drive = 70 },
        };
        _ = room_gen.fetchAdd(1, .release);
        Stage.line("SEND FX: all four armed", Fx.run(rack, frames_total, &buf), frames_total);
        room.fx = .{};
        _ = room_gen.fetchAdd(1, .release);
    }

    // ---- reSID: four chips, gated saw on every voice, faders on/off
    const engine = try allocator.create(sid_eng.SidEngine);
    defer allocator.destroy(engine);
    engine.* = sid_eng.SidEngine.init(SAMPLE_RATE);
    defer engine.deinit();
    for (0..4) |ci| try engine.setSid(ci, .mos8580, .interpolate);
    for (0..4) |ci| {
        for (0..3) |v| {
            const base: u8 = @intCast(v * 7);
            engine.write(ci, base + 0, 0x00);
            engine.write(ci, base + 1, @as(u8, 0x1C) >> @intCast(v)); // spread pitches
            engine.write(ci, base + 5, 0x22);
            engine.write(ci, base + 6, 0x8C);
            engine.write(ci, base + 4, 0x21); // saw, gate on
        }
        engine.write(ci, 24, 0x0F); // full volume
    }
    engine.enabled.store(true, .release);
    const Chips = struct {
        fn run(e: *sid_eng.SidEngine, total: usize, b: []f32) u64 {
            var warm: usize = 0;
            while (warm < SAMPLE_RATE / 5) {
                const n = @min(b.len / 2, SAMPLE_RATE / 5 - warm);
                @memset(b[0 .. n * 2], 0);
                e.render(b[0 .. n * 2], .{});
                warm += n;
            }
            var t = std.time.Timer.start() catch unreachable;
            var done: usize = 0;
            while (done < total) {
                const n = @min(b.len / 2, total - done);
                @memset(b[0 .. n * 2], 0);
                e.render(b[0 .. n * 2], .{});
                done += n;
            }
            return t.read();
        }
    };
    Stage.line("4 reSID chips, virgin", Chips.run(engine, frames_total, &buf), frames_total);
    engine.wireRoom(&room, &room_gen);
    for (0..4) |ci| room.chips[ci].fader = .{ .on = true, .db = -2.0 };
    _ = room_gen.fetchAdd(1, .release);
    Stage.line("4 reSID chips, faders armed", Chips.run(engine, frames_total, &buf), frames_total);
    for (0..4) |ci| room.chips[ci].eq = .{ .on = true, .lo_db = 2, .hi_db = -3 };
    _ = room_gen.fetchAdd(1, .release);
    Stage.line("4 reSID chips, faders+EQs", Chips.run(engine, frames_total, &buf), frames_total);

    // ---- DUST (XIII): four armed slots, each a WHOLE reSID with three
    // voices held down, through the strip the session renders them in
    // (DC blocker and meters included). The number to read it against
    // is the four-chip row above: a DUST slot costs what a chip costs,
    // because it IS one — what it buys is a synth the raster never
    // allowed on top.
    {
        var bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
        const drack = try allocator.create(dustrack.DustRack);
        defer allocator.destroy(drack);
        drack.* = dustrack.DustRack.init(SAMPLE_RATE);
        defer drack.deinit();
        const Dust = struct {
            fn run(d: *dustrack.DustRack, total: usize, b: []f32) u64 {
                var warm: usize = 0;
                while (warm < SAMPLE_RATE / 5) {
                    const n: usize = @min(@as(usize, b.len / 2), SAMPLE_RATE / 5 - warm);
                    @memset(b[0 .. n * 2], 0);
                    d.render(b[0 .. n * 2], .{});
                    warm += n;
                }
                var t = std.time.Timer.start() catch unreachable;
                var done: usize = 0;
                while (done < total) {
                    const n: usize = @min(@as(usize, b.len / 2), total - done);
                    @memset(b[0 .. n * 2], 0);
                    d.render(b[0 .. n * 2], .{});
                    done += n;
                }
                return t.read();
            }
        };
        try drack.arm(0, &bank, 0, .interpolate);
        drack.enabled.store(true, .release);
        drack.slots[0].pushNoteOn(61, 1);
        Stage.line("DUST: 1 slot (3 voices)", Dust.run(drack, frames_total, &buf), frames_total);
        // XIII.c — THE RESOLVER, WORKING: the same slot with every LFO
        // running and all eight routes live, at the control clock's
        // default 1 kHz. The number to read it against is the row above:
        // what the modulation costs is the difference, and it is small
        // because reSID dwarfs the control maths (§4.1).
        {
            for (&bank[0].lfos, 0..) |*l, i| l.* = .{
                .shape = @enumFromInt(@as(u4, @intCast(1 + i))),
                .rate = 3.0 + @as(f32, @floatFromInt(i)),
            };
            const dsts = [_]dustm.ModDest{
                .pw_all,   .cutoff,        .detune_all,    .resonance,
                .adsr_r,   .master_vol,    .scan_rate_wave, .freq_1,
            };
            for (&bank[0].routes, 0..) |*rt, i| rt.* = .{
                .src = @enumFromInt(@as(u5, @intCast(i % 6))),
                .dst = dsts[i],
                .amount = dsts[i].defaultAmount(),
            };
            drack.slots[0].pushNoteOn(61, 1);
            Stage.line("DUST: 1 slot + 8 live routes", Dust.run(drack, frames_total, &buf), frames_total);
            bank[0] = dustm.defaultPatch();
        }
        // XIII.e — THE DIALECT AT FULL LOAD: all sixteen macro slots
        // bound AND sent, plus velocity, so every control tick sums
        // seventeen bindings on top of whatever the matrix is doing.
        // Read it against the first row: what the COLUMN costs is the
        // difference, and it is a handful of multiply-adds per tick.
        {
            const dsts = [_]dustm.ModDest{
                .pw_all,      .cutoff,     .detune_all,     .resonance,
                .adsr_r,      .master_vol, .scan_rate_wave, .freq_1,
                .freq_2,      .freq_3,     .pw_1,           .pw_2,
                .adsr_a,      .adsr_d,     .adsr_s,         .grain_rate,
            };
            for (&bank[0].macros, 0..) |*b, i| b.* = .{
                .dest = dsts[i],
                .min = 0,
                .max = dsts[i].defaultAmount(),
            };
            drack.slots[0].pushNoteOn(61, 1);
            // every slot SENT, or an unsent macro would cost nothing at
            // all and the row would measure the wrong thing
            for (0..dustm.MACROS) |i| {
                drack.slots[0].row(.{ .fx = dustm.FX_S, .param = 0xF0 | @as(u8, @intCast(i)) });
                drack.slots[0].row(.{ .fx = dustm.FX_Z, .param = 0x60 });
            }
            Stage.line("DUST: 1 slot + 16 macros + velocity", Dust.run(drack, frames_total, &buf), frames_total);
            bank[0] = dustm.defaultPatch();
        }
        // XIII.d — THE GRAIN GATE, working: a window at 96 Hz is six
        // forced control writes per edge, which is the busiest thing a
        // topology can ask for. Read it against the first row.
        {
            bank[0].gate_source = .grain;
            bank[0].grain_hz = 96;
            drack.slots[0].pushNoteOn(61, 1);
            Stage.line("DUST: 1 slot + a 96 Hz grain gate", Dust.run(drack, frames_total, &buf), frames_total);
            bank[0] = dustm.defaultPatch();
        }
        for (1..sidrig.MAX_DUST) |i| {
            try drack.arm(i, &bank, 0, .interpolate);
            drack.slots[i].pushNoteOn(@intCast(49 + i * 4), 1);
        }
        Stage.line("DUST: 4 slots (12 voices)", Dust.run(drack, frames_total, &buf), frames_total);
    }

    // ---- DUSK (XIV): the wavetable synth at full spread — all EIGHT
    // slots armed, each holding notes so release tails stack instances.
    // The number to read it against is the DUST rows above: this is the
    // whole point of eight slots being affordable — an oscillator and
    // an envelope are arithmetic, a reSID is a chip.
    {
        var kbank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch());
        const krack = try allocator.create(duskrack.DuskRack);
        defer allocator.destroy(krack);
        krack.* = duskrack.DuskRack.init(SAMPLE_RATE, allocator);
        defer krack.deinit();
        kbank[0].adsr = 0x00FF; // 24 s tails: the instances pile up
        krack.buildSets(&kbank, &.{});
        const Dusk = struct {
            fn run(d: *duskrack.DuskRack, total: usize, b: []f32) u64 {
                var t = std.time.Timer.start() catch unreachable;
                var done: usize = 0;
                while (done < total) {
                    const n: usize = @min(@as(usize, b.len / 2), total - done);
                    @memset(b[0 .. n * 2], 0);
                    d.render(b[0 .. n * 2], .{});
                    done += n;
                }
                return t.read();
            }
        };
        for (0..sidrig.MAX_DUSK) |i| {
            try krack.arm(i, &kbank, 0);
            // four overlapping notes per slot: 32 live instances total
            for (0..4) |k| krack.slots[i].noteOn(@intCast(40 + i * 3 + k * 5), 1);
        }
        krack.enabled.store(true, .release);
        Stage.line("DUSK: 8 slots, 32 instances", Dusk.run(krack, frames_total, &buf), frames_total);
    }

    std.debug.print("\nbench: every armed stage is the REAL code path the mixer runs.\n", .{});
}

fn runAudioTest() !void {
    std.debug.print("audio: starting device ({d} Hz, 2ch, f32)...\n", .{SAMPLE_RATE});
    try audio.start(SAMPLE_RATE);
    std.Thread.sleep(400 * std.time.ns_per_ms);
    const cbs = audio.state.callbacks.load(.monotonic);
    const frames = audio.state.frames.load(.monotonic);
    const rate = audio.actualRate();
    // THE CPU METER, headlessly (s64): the same counters the title bar
    // reads, printed as the session average and the worst single
    // callback. With no player wired this is the FLOOR — what the empty
    // callback, the memset and the tap cost on this machine.
    var meter: audio.load_mod.Meter = .{};
    meter.sample(&audio.load);
    const life = audio.load.lifetime();
    audio.stop();
    std.debug.print("audio: {d} callbacks, {d} frames @ {d} Hz (~{d} ms of audio)\n", .{
        cbs,
        frames,
        rate,
        if (rate > 0) frames * 1000 / rate else 0,
    });
    std.debug.print("audio: callback load {d:.2}% of realtime (worst single callback {d}%)\n", .{
        life * 100.0,
        meter.peakPercent(),
    });
    if (cbs == 0) return error.NoAudioCallbacks;
    std.debug.print("audio: OK\n", .{});
}

// ------------------------------------------------------------ interactive

/// Seed swm_ptns: each track shows its orderlist's first pattern (the
/// live snapshot mirror takes over once the transport runs).
fn initSwmPtns(st: *hud.State, sm: *const swmod.SwModule) void {
    st.swm_ptns = @splat(0);
    st.swm_rows = @splat(0);
    for (0..sm.tracks()) |t| {
        st.swm_ptns[t] = 0;
        if (t < sm.sequences.len) {
            for (sm.sequences[t]) |v| {
                if (v >= 1 and v < 0x80) {
                    st.swm_ptns[t] = v - 1;
                    break;
                }
            }
        }
    }
    // the transport primes to the same first patterns, so shown ==
    // playing until someone browses (swTrackLive's starting truth)
    st.swm_play_ptns = st.swm_ptns;
}

/// Keep rows/pattern-count in sync with the loaded module; clamp the cursor.
fn initSwmView(st: *hud.State, sm: *const swmod.SwModule) void {
    initSwmPtns(st, sm);
    st.pattern_idx = st.swm_ptns[0];
    syncPattern(st);
}

fn syncPattern(st: *hud.State) void {
    // THE MARK belongs to the pattern it was made in (XII): browsing
    // away drops it rather than leaving a block hanging over content it
    // never covered. Every road that changes `pattern_idx` ends here,
    // which is why the check lives here and not on the browse keys.
    if (st.sel.on and st.sel.pat != st.pattern_idx) st.sel.clear();
    if (st.unityOn()) {
        // unity grid: the IT geometry rules the row axis; the three SW
        // tracks are appended as extra columns. POLY extends the axis to
        // the LONGEST block — shorter blocks wrap in the draw layer.
        const m = st.module.?;
        st.used_chans = st.rig.colCount() + st.swTracks();
        st.n_patterns = @max(m.patterns.len, 1);
        st.pat_used = m.patternCount();
        if (st.pattern_idx >= st.n_patterns) st.pattern_idx = 0;
        var rows: usize = if (m.patterns.len > 0) m.patterns[st.pattern_idx].rows else 64;
        // THE PHRASE AXIS (M26): UNITY and POLY both run to the LONGEST
        // block on screen. They differ in what happens PAST a block's
        // own end — UNITY ends it, POLY wraps it — not in how far the
        // axis reaches, which is why the union is unconditional here
        // and the two laws live in drawCell.
        if (st.swm) |sm| rows = @max(rows, swmod.combinationRows(sm, st.shownPtns()));
        st.n_rows = rows;
        if (st.cursor_row >= st.n_rows) st.cursor_row = st.n_rows - 1;
        return;
    }
    if (st.swmView()) |sm| {
        // the SWM grid is the module's SID voice tracks: 3 per chip
        st.used_chans = sm.tracks();
        st.n_patterns = @max(sm.patterns.len, 1);
        st.pat_used = sm.patternCount();
        if (st.pattern_idx >= st.n_patterns) st.pattern_idx = 0;
        // THE PHRASE AXIS (M26): the axis is the UNION of the phrases on
        // screen, not track 0's. Before this, the grid was as tall as
        // whatever phrase column one happened to show — which BOTH
        // trimmed the view when SW01 shrank and hid every row a longer
        // column had (clear-sky.swm hides 42 rows of phrase 23 that way
        // with no edit at all). Each column ends at its own length; the
        // ending is drawn, not clamped (drawCell).
        st.n_rows = swmod.combinationRows(sm, st.shownPtns());
        if (st.cursor_row >= st.n_rows) st.cursor_row = st.n_rows - 1;
        return;
    }
    if (st.module) |m| {
        // COLUMNS, not channels: the live IT columns then every active
        // chip's voices. Reserved SID columns show even before any
        // instrument arrives (the duet template advertises its rig), and
        // the fixed home keeps them off the IT side's numbering.
        st.used_chans = st.rig.colCount();
        st.n_patterns = @max(m.patterns.len, 1);
        st.pat_used = m.patternCount();
        if (st.pattern_idx >= st.n_patterns) st.pattern_idx = 0;
        st.n_rows = if (m.patterns.len > 0) m.patterns[st.pattern_idx].rows else 64;
    }
    if (st.cursor_row >= st.n_rows) st.cursor_row = st.n_rows - 1;
}

/// The row count a NEW IT pattern is born at: the length of the one you
/// are looking at. Both creation verbs read `st.n_rows` for this until
/// M26, which was the same number right up until the unity grid took
/// the UNION axis — after which a new IT pattern would have been seeded
/// at the longest SW PHRASE's length instead of the IT song's own.
fn itSeedRows(st: *const hud.State, m: *const itf.Module) u16 {
    const r: usize = if (st.pattern_idx < m.patterns.len) m.patterns[st.pattern_idx].rows else 0;
    return @intCast(std.math.clamp(if (r == 0) @as(usize, 64) else r, 1, 256));
}

/// Move the pattern cursor sideways: `hop` = null walks FIELDS, a number
/// hops that many whole COLUMNS. Both speak columns and store a channel
/// (hud.State.colChan is the one conversion — see the walker's comment).
fn patternStep(st: *hud.State, dir: i2, hop: ?usize) void {
    const from = patedit.FieldPos{ .chan = st.cursorCol(), .idx = st.cursor_field };
    const mask = st.colFieldMask();
    const cap = st.col_view.fieldCap(); // ^W: walk only what is drawn
    const p = if (hop) |n|
        patedit.hopColumn(from, dir, n, st.used_chans, mask, cap)
    else
        patedit.stepField(from, dir, st.used_chans, mask, cap);
    st.cursor_chan = st.colChan(p.chan) orelse p.chan;
    st.cursor_field = p.idx;
}

// ------------------------------------------------ THE MARK's block ops

// Every block verb takes the same road (XII phase 2): take a PRIVATE
// copy of the cells, mutate the copy, publish it in one go, and record
// ONE snapshot. That is II.2's snapshot class — a 500-cell paste undoes
// as the gesture it was instead of as 500 records, and the history line
// says which verb ran. It costs a pattern-sized copy per op out of the
// module arena (which never frees); the alternative was per-cell
// records, and CAP_RECORDS is 256, so a whole-side op would have
// evicted the history it belongs to.
//
// XII.4 gave the road its second DOCUMENT rather than a second set of
// verbs: the copy can be an IT pattern's cells or a SID-Wizard module's
// phrases, and only `blockBegin`, `blockCommit` and `blockCell` know
// which.

/// WHICH DOCUMENT a grid column belongs to (XII.4). The pattern page
/// draws two of them: the IT song's cells — the M7 hybrid's SD columns
/// included, because those ARE IT cells — and the SID-Wizard module's
/// PHRASES, which are another file entirely, with its own row shape, its
/// own note space and its own instrument numbers. Every block verb asks
/// this first: the two are stored, recorded and written back by
/// different roads, and `colSwTrack` is the ONE derivation of which is
/// which (undoScope and the phrase browse read the same one).
const BlockDoc = enum { it, sw };

fn blockDoc(st: *const hud.State, col: usize) BlockDoc {
    return if (st.colSwTrack(col) != null) .sw else .it;
}

/// The run of columns belonging to the same document as `col` — what
/// "the whole row" means when two songs share a grid. `runBounds` is the
/// same idea one law over (it splits by field SHAPE, which is what the
/// mark's seam needs); this splits by whose file the bytes are in.
fn docSpan(st: *const hud.State, col: usize) struct { lo: usize, hi: usize } {
    const n = @max(st.used_chans, 1);
    const c = @min(col, n - 1);
    const doc = blockDoc(st, c);
    var lo = c;
    while (lo > 0 and blockDoc(st, lo - 1) == doc) lo -= 1;
    var hi = c;
    while (hi + 1 < n and blockDoc(st, hi + 1) == doc) hi += 1;
    return .{ .lo = lo, .hi = hi };
}

/// The working copy itself. **IT**: the pattern's cells, out of the
/// module arena. **SW**: one copy of every PHRASE the block's columns
/// show, held as `itf.Cell`s in the SD dialect — which is what lets
/// every transform below be the same code for both sides. Two columns
/// showing the SAME phrase share one buffer (`home`), because a phrase
/// is a phrase and not a column (M15c): without that, transposing a
/// two-column block over one phrase would move it two semitones.
const BlockBuf = struct {
    doc: BlockDoc = .it,
    /// .it — the pattern's cells, `rows * MAX_CHANNELS` of them
    cells: []itf.Cell = &.{},
    /// .sw — the first grid column held, and how many
    col0: usize = 0,
    ncols: usize = 0,
    pidx: [swmod.MAX_TRACKS]usize = @splat(NONE),
    /// which held column owns this one's buffer (itself, or the first
    /// column showing the same phrase)
    home: [swmod.MAX_TRACKS]usize = @splat(0),
    /// each column's OWN row count — a phrase's length, never the grid's
    /// union axis
    len: [swmod.MAX_TRACKS]usize = @splat(0),
    rows: [swmod.MAX_TRACKS][swmod.ROWS_CAP]itf.Cell = undefined,

    const NONE = std.math.maxInt(usize);
};

/// Open a block op on the grid columns `col0..col1`. False = there is
/// nothing to work on, and the caller has already been told why.
fn blockBegin(
    sess: *Session,
    st: *hud.State,
    buf: *BlockBuf,
    col0: usize,
    col1: usize,
) bool {
    buf.* = .{ .doc = blockDoc(st, col0), .col0 = col0 };
    if (buf.doc == .sw) {
        const sm = sess.sw_module orelse return false;
        var col = col0;
        while (col <= col1 and buf.ncols < swmod.MAX_TRACKS) : (col += 1) {
            const i = buf.ncols;
            buf.ncols += 1;
            buf.home[i] = i;
            // a column of the OTHER document is held and left empty, so
            // the accessor skips it: a block that somehow reached across
            // the seam can still only edit the side it was anchored on
            const trk = st.colSwTrack(col) orelse continue;
            if (trk >= swmod.MAX_TRACKS or trk >= sm.tracks()) continue;
            const p = st.swm_ptns[trk];
            if (p >= sm.patterns.len) continue;
            if (!sm.materializePattern(p)) {
                st.setStatus("out of memory - the phrase could not be created");
                return false;
            }
            buf.pidx[i] = p;
            var j: usize = 0;
            while (j < i and buf.pidx[j] != p) j += 1;
            if (j < i) { // the same phrase, one column over
                buf.home[i] = buf.home[j];
                buf.len[i] = buf.len[j];
                continue;
            }
            const pat = &sm.patterns[p];
            const n = @min(pat.len(), swmod.ROWS_CAP);
            buf.len[i] = n;
            for (0..n) |r| buf.rows[i][r] = patsel.swCell(pat.rows_data[r]);
        }
        return buf.ncols > 0;
    }
    const m = sess.module orelse return false;
    if (st.pattern_idx >= m.patterns.len) return false;
    m.materializePattern(st.pattern_idx) catch {
        st.setStatus("out of memory - the pattern could not be created");
        return false;
    };
    const pat = &m.patterns[st.pattern_idx];
    const copy = m.arena.allocator().alloc(itf.Cell, pat.cells.len) catch {
        st.setStatus("out of memory - the block op did not run");
        return false;
    };
    @memcpy(copy, pat.cells);
    buf.cells = copy;
    return true;
}

/// Publish the copy and record the gesture. False = the verb changed
/// nothing.
fn blockCommit(sess: *Session, st: *hud.State, buf: *BlockBuf, op: undo.BlockOp) bool {
    // ONE RECORD PER PHRASE, ONE GROUP PER GESTURE, in the `.patterns`
    // scope: a block on the SWM grid spans phrases the way a block on
    // the IT grid spans channels, so the target IS the table — VIII.5's
    // own argument, and the reason that scope exists. The rows go back
    // one at a time through the store function every SW edit uses
    // (support bytes first, note LAST), because the transport is reading
    // this phrase while we write it.
    if (buf.doc == .sw) {
        const sm = sess.sw_module orelse return false;
        var bbuf: [swmod.ROWS_CAP * 4]u8 = undefined;
        var abuf: [swmod.ROWS_CAP * 4]u8 = undefined;
        var changed: usize = 0;
        sess.undo.closeRun();
        sess.undo.beginGroup();
        for (0..buf.ncols) |i| {
            if (buf.home[i] != i or buf.len[i] == 0) continue;
            const p = buf.pidx[i];
            if (p >= sm.patterns.len) continue;
            const pat = &sm.patterns[p];
            const n = @min(buf.len[i], pat.len());
            var any = false;
            for (0..n) |r| {
                if (!std.meta.eql(pat.rows_data[r], patsel.swRow(buf.rows[i][r]))) {
                    any = true;
                    break;
                }
            }
            if (!any) continue;
            const before = packSwRows(pat.rows_data, &bbuf);
            for (0..n) |r| writeSwRow(pat, r, patsel.swRow(buf.rows[i][r]));
            const after = packSwRows(pat.rows_data, &abuf);
            sess.undo.push(
                .patterns,
                .{ .sw_block = .{ .pat = @intCast(p), .op = op } },
                .{ .blob = before },
                .{ .blob = after },
                undoRun(st),
            );
            changed += 1;
        }
        sess.undo.endGroup();
        sess.undo.closeRun();
        if (changed == 0) return false;
        sess.swm_dirty = true;
        st.dirty = true;
        return true;
    }
    const m = sess.module orelse return false;
    const pat = &m.patterns[st.pattern_idx];
    const cells = buf.cells;
    // A VERB THAT CHANGED NOTHING OWES NO RECORD. Transposing a block
    // with no notes in it, reversing an empty one, pasting a clip that
    // lands entirely past the end — all of them used to leave an undo
    // step that undid nothing, which is the same lie as counting a roll
    // sixty-three times. The copy is already made and the arena cannot
    // take it back; a wasted 24 KB is the cheaper mistake.
    if (std.mem.eql(u8, std.mem.sliceAsBytes(cells), std.mem.sliceAsBytes(pat.cells)))
        return false;
    const before = pat.*;
    // SAME LENGTH as the block it replaces, so the publish is a pointer
    // swap the audio thread cannot read into trouble (materialize's own
    // rule, and the reason no op here may resize).
    pat.* = .{ .rows = before.rows, .cells = cells };
    sess.undo.closeRun(); // its own gesture, both sides
    sess.undo.push(
        .{ .it_pattern = @intCast(st.pattern_idx) },
        .{ .pat_block = .{ .pat = @intCast(st.pattern_idx), .op = op } },
        .{ .pat_geo = .{ .rows = before.rows, .cells = before.cells } },
        .{ .pat_geo = .{ .rows = pat.rows, .cells = pat.cells } },
        undoRun(st),
    );
    sess.undo.closeRun();
    st.dirty = true;
    return true;
}

/// The block's cell at (row, column), inside the working copy. Columns
/// are the GRID's, and each document does its own conversion: `colChan`
/// on the IT side (an SD block's columns are nowhere near their channel
/// numbers), the held-column window on the SW side — where a row past
/// THIS phrase's own end is not a cell at all.
fn blockCell(st: *const hud.State, buf: *BlockBuf, row: usize, col: usize) ?*itf.Cell {
    if (buf.doc == .sw) {
        if (col < buf.col0) return null;
        const c = col - buf.col0;
        if (c >= buf.ncols or row >= buf.len[c]) return null;
        return &buf.rows[buf.home[c]][row];
    }
    const chan = st.colChan(col) orelse return null;
    if (chan >= itf.MAX_CHANNELS) return null;
    const i = row * itf.MAX_CHANNELS + chan;
    return if (i < buf.cells.len) &buf.cells[i] else null;
}

/// How many rows this COLUMN actually has — the IT pattern's own length,
/// or this phrase's. Never `st.n_rows`: on the unity and poly grids that
/// is the UNION of every block on screen (M26), and a row verb that
/// trusted it walked an IT pattern off the end of its own cells.
fn blockColRows(buf: *const BlockBuf, col: usize) usize {
    if (buf.doc == .sw) {
        if (col < buf.col0 or col - buf.col0 >= buf.ncols) return 0;
        return buf.len[col - buf.col0];
    }
    return buf.cells.len / itf.MAX_CHANNELS;
}

/// One cell of the LIVE document — what COPY reads. The same column
/// arithmetic as `blockCell`, with no working copy in the way.
fn blockCellRead(st: *const hud.State, sess: *const Session, row: usize, col: usize) itf.Cell {
    if (st.colSwTrack(col)) |trk| {
        const sm = sess.sw_module orelse return .{};
        if (trk >= swmod.MAX_TRACKS or trk >= sm.tracks()) return .{};
        const p = st.swm_ptns[trk];
        if (p >= sm.patterns.len) return .{};
        const pat = &sm.patterns[p];
        return if (row < pat.len()) patsel.swCell(pat.rows_data[row]) else .{};
    }
    const m = sess.module orelse return .{};
    if (st.pattern_idx >= m.patterns.len) return .{};
    const chan = st.colChan(col) orelse return .{};
    if (chan >= itf.MAX_CHANNELS) return .{};
    const pat = &m.patterns[st.pattern_idx];
    return if (row < pat.rows) pat.at(row, chan) else .{};
}

/// COPY (Alt-C) — and the first half of CUT. Fills the session
/// clipboard from the marked block; the buffer is allocated once and
/// kept, so a copy never fails for want of memory after the first.
fn blockCopy(sess: *Session, st: *hud.State, allocator: std.mem.Allocator) bool {
    const g = st.selGrid();
    const r = st.sel.rect(g) orelse return false;

    const c0 = r.col0 / r.nf;
    const c1 = r.col1 / r.nf;
    const chans = c1 - c0 + 1;
    const need = r.rows() * chans;
    if (sess.clip_buf.len < need) {
        const grown = allocator.alloc(itf.Cell, need) catch {
            st.setStatus("out of memory - nothing was copied");
            return false;
        };
        if (sess.clip_buf.len > 0) allocator.free(sess.clip_buf);
        sess.clip_buf = grown;
    }
    var i: usize = 0;
    var row = r.row0;
    while (row <= r.row1) : (row += 1) {
        var c = c0;
        while (c <= c1) : (c += 1) {
            sess.clip_buf[i] = blockCellRead(st, sess, row, r.lo + c);
            i += 1;
        }
    }
    sess.clip = .{
        .rows = r.rows(),
        .chans = chans,
        // rebased to the clip's own first channel
        .col0 = r.col0 - c0 * r.nf,
        .col1 = r.col1 - c0 * r.nf,
        .nf = r.nf,
        .kind = g.kindOf(r.lo),
        .sw = blockDoc(st, r.lo) == .sw,
    };
    st.clip = sess.clip; // the header chip's copy (cells stay session-side)
    return true;
}

/// PASTE (Alt-P) and MIX PASTE (Alt-M). The clip lands with its
/// top-left at the CURSOR, on the fields it was cut from — the cursor
/// supplies the row and the column, never the field, which is what
/// keeps a volume column out of an effect column.
fn blockPaste(sess: *Session, st: *hud.State, mix: bool) bool {
    if (st.page() != .pattern) return false;
    const clip = sess.clip;
    if (clip.empty()) {
        st.setStatus("nothing on the clipboard - ALT+C copies a block");
        return true;
    }
    const g = st.selGrid();
    const at_col = st.cursorCol();
    if (g.kindOf(at_col) != clip.kind) {
        // FIVE dialects meet on this grid since the synths (XII.5), and
        // the refusal names both sides in the channel header's own
        // words — a DUST clip on a DUSK column is the same wall as an
        // IT clip on a SID one: the bytes would copy, the meaning
        // would not.
        var kb: [96]u8 = undefined;
        st.setStatus(std.fmt.bufPrint(&kb, "the clipboard holds {s} columns - the cursor is on {s} one", .{
            patedit.kindWord(clip.kind),
            kindPhrase(g.kindOf(at_col)),
        }) catch "the clipboard holds another dialect - it cannot land here");
        return true;
    }
    // ... and the same question one level down: an SD cell and a phrase
    // row have the same four fields but spell them differently (an IT
    // note and a pool number here, an SW note byte and a W## number
    // there), so a clip only ever lands back in the document it came
    // from. Converting between them is a named op the plan calls
    // CROSS-SEAM TRANSLATE, and it is not this key.
    const doc = blockDoc(st, at_col);
    if ((doc == .sw) != clip.sw) {
        st.setStatus(if (clip.sw)
            "the clipboard holds SID-Wizard phrase rows - paste it on an SW track"
        else
            "the clipboard holds IT song cells - paste it on an IT channel");
        return true;
    }
    var bb: BlockBuf = undefined;
    const run = patsel.runBounds(g, at_col);
    // exactly the columns the clip can reach: its own width, stopped at
    // the run's edge (so the receipt's phrase count is about what was
    // pasted and not about the tracks beside it)
    if (!blockBegin(sess, st, &bb, at_col, @min(at_col + clip.chans - 1, run.hi)))
        return true;
    var clipped = false;
    var r: usize = 0;
    while (r < clip.rows) : (r += 1) {
        const row = st.cursor_row + r;
        if (row >= st.n_rows) {
            clipped = true;
            break;
        }
        var c: usize = 0;
        while (c < clip.chans) : (c += 1) {
            const col = at_col + c;
            // the seam again: a paste stops at the run's edge for the
            // same reason a block never spans it
            if (col > run.hi) {
                clipped = true;
                break;
            }
            // ... and at a column's OWN end: on the SWM grid every
            // phrase has its own length, so a clip can land whole in one
            // track and be cut short in the next
            const dst = blockCell(st, &bb, row, col) orelse {
                if (row >= blockColRows(&bb, col)) clipped = true;
                continue;
            };
            const src = sess.clip_buf[r * clip.chans + c];
            var f: usize = 0;
            while (f < clip.nf) : (f += 1) {
                if (!clip.holds(c, f)) continue;
                const fld = patedit.fieldAt(clip.kind, f);
                // MIX fills the gaps and leaves what is playing alone
                if (mix and !patsel.fieldEmpty(dst.*, fld)) continue;
                dst.* = patsel.copyField(dst.*, src, fld);
            }
        }
    }
    if (!blockCommit(sess, st, &bb, if (mix) .mix else .paste)) {
        // ... and WHY it changed nothing, since there are two reasons and
        // only one of them is a mistake: the clip fell off the end, or
        // the cells already held exactly this (paste a block back over
        // itself and nothing moved — which is not an error at all).
        st.setStatus(if (mix)
            "MIX PASTE: every field it would fill is already taken"
        else if (clipped)
            "PASTE: nothing landed - the cursor is past the end"
        else
            "PASTE: those cells already hold this");
        return true;
    }
    var buf: [96]u8 = undefined;
    var pnb: [32]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&buf, "{s} {d} ROWS x {d} CH{s}{s}", .{
        if (mix) "MIXED" else "PASTED",
        @min(clip.rows, st.n_rows - @min(st.cursor_row, st.n_rows - 1)),
        clip.chans,
        blockPhraseNote(&bb, clip.chans, &pnb),
        if (clipped) @as([]const u8, " - clipped at the end") else "",
    }) catch "PASTED");
    return true;
}

/// The kind with its own article — for the refusals that put a dialect
/// in the middle of a sentence.
fn kindPhrase(kind: patedit.ColKind) []const u8 {
    return switch (kind) {
        .it => "an IT",
        .sd => "a SID",
        .syn => "a DUST",
        .dusk => "a DUSK",
    };
}

/// WHICH INSTRUMENT NUMBER "the current one" is (ALT+S, and the
/// picker's SET INSTRUMENT) — asked of the BLOCK's own column, never
/// the cursor's, because a LOCKED block can be far from where the
/// cursor stands. Five namespaces meet on this grid — I##/P## on an IT
/// channel, S## in the SID pool on a hybrid one, W## in the module's
/// own bank on an SW track, and since the synths D##/K##, where "the
/// current one" is that COLUMN's slot's own patch (`stampForChan`, the
/// same number a typed note would stamp there). The rack's per-kind
/// last selection keeps the first three answers column-independent;
/// the synth answer is the reason the question is per column.
fn blockStampAt(st: *const hud.State, col: usize) u8 {
    if (blockDoc(st, col) == .sw) return st.stampForSw();
    const chan = st.colChan(col) orelse return 0;
    return st.stampForChan(chan);
}

/// The in-place verbs: everything that rewrites the marked cells and
/// needs no clipboard. One loop, because they differ only in what they
/// do to a field.
fn blockRun(sess: *Session, st: *hud.State, op: undo.BlockOp, arg: i16) bool {
    if (st.page() != .pattern) return false;
    const g = st.selGrid();
    const r = st.sel.rect(g) orelse {
        st.setStatus("no block - ALT+B marks one, ALT+D ladders one");
        return true;
    };
    const kind = g.kindOf(r.lo);
    var bb: BlockBuf = undefined;
    if (!blockBegin(sess, st, &bb, r.lo, r.hi)) return true;
    var touched: usize = 0;
    var row = r.row0;
    while (row <= r.row1) : (row += 1) {
        var col = r.lo;
        while (col <= r.hi) : (col += 1) {
            const dst = blockCell(st, &bb, row, col) orelse continue;
            var f: usize = 0;
            while (f < r.nf) : (f += 1) {
                if (!st.sel.contains(g, col, f, row)) continue;
                const fld = patedit.fieldAt(kind, f);
                switch (op) {
                    .clear, .cut => {
                        if (!patsel.fieldEmpty(dst.*, fld)) touched += 1;
                        dst.* = patsel.clearField(dst.*, fld);
                    },
                    // the pitch verbs only ever touch a NOTE, whatever
                    // else the block covers — an instrument number is
                    // not a semitone away from anything
                    .transpose, .octave => {
                        if (fld != .note) continue;
                        if (blockNote(dst.*, bb.doc, arg)) |n| {
                            dst.* = n;
                            touched += 1;
                        }
                    },
                    .set_ins => {
                        if (fld != .ins) continue;
                        // per COLUMN, not the verb's arg: on a synth
                        // run each column stamps its OWN slot's patch
                        const v = blockStampAt(st, col);
                        if (v == 0 or dst.note == 0) continue; // a number needs a note
                        dst.ins = v;
                        touched += 1;
                    },
                    else => {},
                }
            }
        }
    }
    var buf: [96]u8 = undefined;
    if (!blockCommit(sess, st, &bb, op)) {
        st.setStatus(std.fmt.bufPrint(&buf, "{s}: nothing in the block to change", .{
            op.name(),
        }) catch "nothing to change");
        return true;
    }
    var pnb: [32]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&buf, "BLOCK {s}: {d} ROWS x {d} CH{s}", .{
        op.name(), r.rows(), r.chans(), blockPhraseNote(&bb, r.chans(), &pnb),
    }) catch "BLOCK");
    return true;
}

/// "- 2 PHRASES" when the block's columns collapse onto fewer phrases
/// than they have columns. This is the SWM grid's own surprise, and it
/// belongs on screen: a phrase two tracks show is ONE document (M15c),
/// so the verb runs on it once — otherwise a two-column transpose would
/// move it two semitones.
fn blockPhraseNote(bb: *const BlockBuf, chans: usize, buf: []u8) []const u8 {
    if (bb.doc != .sw) return "";
    var n: usize = 0;
    for (0..bb.ncols) |i| {
        if (bb.home[i] == i and bb.len[i] != 0) n += 1;
    }
    if (n == 0 or n >= chans) return "";
    return std.fmt.bufPrint(buf, " - {d} PHRASE{s}", .{
        n, @as([]const u8, if (n == 1) "" else "S"),
    }) catch "";
}

/// THE SHAPE OPS (XII.3) — the verbs that reorder a block's ROWS
/// rather than rewrite its cells one at a time. They all read a
/// column's block rows into one buffer, transform that, and write back
/// only the FIELDS the block covers, so "reverse just the volume
/// column" means exactly what it says.
fn blockShapeOp(sess: *Session, st: *hud.State, op: undo.BlockOp) bool {
    if (st.page() != .pattern) return false;
    const g = st.selGrid();
    const r = st.sel.rect(g) orelse {
        st.setStatus("no block - ALT+B marks one, ALT+D ladders one");
        return true;
    };
    const n = r.rows();
    if (n < 2) {
        st.setStatus("a one-row block has no shape to change");
        return true;
    }
    const kind = g.kindOf(r.lo);
    var bb: BlockBuf = undefined;
    if (!blockBegin(sess, st, &bb, r.lo, r.hi)) return true;
    var src: [itf.ROWS_MAX]itf.Cell = undefined;
    var out: [itf.ROWS_MAX]itf.Cell = undefined;
    var col = r.lo;
    while (col <= r.hi) : (col += 1) {
        // EACH COLUMN REORDERS WHAT IT HAS. On the SWM grid the row axis
        // is the union of the phrases on screen (M26), so a 16-row block
        // over an 8-row phrase reaches eight rows that column does not
        // have — and reversing a column against rows that do not exist
        // would flush its notes out of the end.
        const rows = blockColRows(&bb, col);
        const cn = if (r.row0 >= rows) 0 else @min(n, rows - r.row0);
        if (cn < 2) continue;
        var i: usize = 0;
        while (i < cn) : (i += 1) {
            src[i] = if (blockCell(st, &bb, r.row0 + i, col)) |p| p.* else .{};
        }
        @memset(out[0..cn], .{});
        switch (op) {
            .reverse => for (0..cn) |k| {
                out[k] = src[cn - 1 - k];
            },
            // ONE transform per direction. Rolling down used to be
            // "roll up n-1 times", which was clever and wrong: every
            // call commits, so a 64-row block cost 63 undo records and
            // 63 pattern-sized copies (m64 hit it immediately).
            .roll_up => for (0..cn) |k| {
                out[k] = src[(k + 1) % cn]; // the top wraps to the bottom
            },
            .roll_down => for (0..cn) |k| {
                out[k] = src[(k + cn - 1) % cn]; // ... and back the other way
            },
            .interp => {
                for (0..cn) |k| out[k] = src[k];
                interpColumn(out[0..cn], src[0..cn], kind, bb.doc);
            },
            else => {},
        }
        // ... and back, but only where the block actually reaches
        i = 0;
        while (i < cn) : (i += 1) {
            const dst = blockCell(st, &bb, r.row0 + i, col) orelse continue;
            var f: usize = 0;
            while (f < r.nf) : (f += 1) {
                if (!st.sel.contains(g, col, f, r.row0 + i)) continue;
                dst.* = patsel.copyField(dst.*, out[i], patedit.fieldAt(kind, f));
            }
        }
    }
    var buf: [96]u8 = undefined;
    if (!blockCommit(sess, st, &bb, op)) {
        st.setStatus(std.fmt.bufPrint(&buf, "{s}: nothing in the block to change", .{
            op.name(),
        }) catch "nothing to change");
        return true;
    }
    var pnb: [32]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&buf, "BLOCK {s}: {d} ROWS x {d} CH{s}", .{
        op.name(), n, r.chans(), blockPhraseNote(&bb, r.chans(), &pnb),
    }) catch "BLOCK");
    return true;
}

/// INTERPOLATE one column: a straight line from the block's first
/// value to its last, per field. The rule that makes it safe is
/// "BOTH ENDS OR NOTHING" — a ramp needs two numbers, and inventing
/// one of them would write notes nobody played.
fn interpColumn(
    out: []itf.Cell,
    src: []const itf.Cell,
    kind: patedit.ColKind,
    doc: BlockDoc,
) void {
    const n = src.len;
    if (n < 3) return; // the ends ARE the block: nothing between them
    const a = src[0];
    const b = src[n - 1];
    const top = noteTop(doc);
    var f: usize = 0;
    while (f < patedit.fields(kind).len) : (f += 1) {
        const fld = patedit.fieldAt(kind, f);
        const pair: ?struct { lo: i32, hi: i32 } = switch (fld) {
            .note => if (a.note >= 1 and a.note <= top and b.note >= 1 and b.note <= top)
                .{ .lo = a.note, .hi = b.note }
            else
                null,
            .ins => if (a.ins != 0 and b.ins != 0) .{ .lo = a.ins, .hi = b.ins } else null,
            .vol => if (a.volcmd != .none and b.volcmd != .none)
                .{ .lo = a.volparam, .hi = b.volparam }
            else
                null,
            .param => if (a.fx != 0 and b.fx != 0) .{ .lo = a.fxparam, .hi = b.fxparam } else null,
            // an effect LETTER is not a number: there is nothing
            // between A and G to land on
            .fx => null,
        };
        const p = pair orelse continue;
        var k: usize = 1;
        while (k + 1 < n) : (k += 1) {
            const num = (p.hi - p.lo) * @as(i32, @intCast(k));
            const den: i32 = @intCast(n - 1);
            // round to nearest, so a ramp does not lean one way
            const step = @divTrunc(num * 2 + (if (num < 0) -den else den), den * 2);
            const v: u8 = @intCast(std.math.clamp(p.lo + step, 0, 255));
            switch (fld) {
                .note => out[k].note = v,
                .ins => out[k].ins = v,
                .vol => {
                    out[k].volcmd = a.volcmd;
                    out[k].volparam = v;
                },
                .param => {
                    if (out[k].fx == 0) out[k].fx = a.fx;
                    out[k].fxparam = v;
                },
                .fx => {},
            }
        }
    }
}

/// The highest byte that is a PITCH in this document, and the rail a
/// transpose stops at. The two keep their own note spaces — an IT cell
/// holds 1..120 (its SD columns included: the M7 hybrid stores an IT
/// note and maps it at playback), an SW phrase row holds SW's own
/// 1..$5F, with `$6x` vibrato and `$7E` gate-off above it. Reading the
/// COLUMN's kind instead of the DOCUMENT was the bug this replaces: on
/// a hybrid grid ALT+Q refused every SD note above B-7 and clamped the
/// rest there, while SHIFT+UP on the same cell moved it happily.
fn noteTop(doc: BlockDoc) u8 {
    return switch (doc) {
        .it => 120,
        .sw => 0x5F,
    };
}

fn blockNote(c: itf.Cell, doc: BlockDoc, delta: i16) ?itf.Cell {
    return patsel.transposeNote(c, noteTop(doc), delta);
}

// ------------------------------------------------ THE OPS PICKER (XII.3)

/// Open it. **With no block, opening MARKS the side the cursor is on**
/// — so the scope is never invisible: you see exactly what the verb
/// will hit before you pick one. Backing out with ESC takes that mark
/// away again (a menu that leaves a selection behind has edited your
/// screen), while running something keeps it, because the next verb
/// almost always means the same block.
fn opsOpen(st: *hud.State) void {
    if (st.page() != .pattern) return;
    st.ops = .{};
    if (!st.sel.on) {
        st.sel.markColumn(st.selGrid(), st.selCursor()); // the channel...
        st.sel.markColumn(st.selGrid(), st.selCursor()); // ... then the side
        st.sel.pat = st.pattern_idx;
        st.ops.marked = true;
    }
    st.ops_popup = true;
}

fn opsClose(st: *hud.State, cancelled: bool) void {
    st.ops_popup = false;
    if (cancelled and st.ops.marked) st.sel.clear();
    st.ops.marked = false;
}

/// Run one picked op. Every entry lands on a verb that already exists —
/// the picker is a second road to the same implementation, never a
/// second implementation.
fn opsRun(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    rig: *swrig.SidRig,
    op: opspick.Op,
) void {
    switch (op) {
        .copy => {
            if (blockCopy(sess, st, allocator)) {
                var cb: [72]u8 = undefined;
                st.setStatus(std.fmt.bufPrint(&cb, "COPIED {d} ROWS x {d} CH", .{
                    sess.clip.rows, sess.clip.chans,
                }) catch "COPIED");
            }
        },
        .cut => {
            if (blockCopy(sess, st, allocator)) _ = blockRun(sess, st, .cut, 0);
        },
        .paste => _ = blockPaste(sess, st, false),
        .mix => _ = blockPaste(sess, st, true),
        .clear => _ = blockRun(sess, st, .clear, 0),
        .semi_up => _ = blockRun(sess, st, .transpose, 1),
        .semi_down => _ = blockRun(sess, st, .transpose, -1),
        .oct_up => _ = blockRun(sess, st, .octave, 12),
        .oct_down => _ = blockRun(sess, st, .octave, -12),
        .set_ins => _ = blockRun(sess, st, .set_ins, 0),
        .interpolate => _ = blockShapeOp(sess, st, .interp),
        .reverse => _ = blockShapeOp(sess, st, .reverse),
        .roll_up => _ = blockShapeOp(sess, st, .roll_up),
        .roll_down => _ = blockShapeOp(sess, st, .roll_down),
        .bounce => bounceOpen(allocator, sess, st, rig),
    }
}

/// The picker's own keys, while it is up. It owns the keyboard: a menu
/// that let the grid keep typing underneath would be a mode nobody
/// could see the edge of.
fn opsKey(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    rig: *swrig.SidRig,
    k: anytype,
) bool {
    if (!st.ops_popup) return false;
    if (k.event != .Press and k.event != .Repeat) return true;
    switch (k.type) {
        .Escape => opsClose(st, true),
        .Up => st.ops.move(12, -1),
        .Down => st.ops.move(12, 1),
        .PageUp => st.ops.move(12, -12),
        .PageDown => st.ops.move(12, 12),
        .Home => st.ops.move(12, -999),
        .End => st.ops.move(12, 999),
        .Backspace => st.ops.backspace(),
        .Enter => {
            const sel = st.ops.selected() orelse return true;
            opsClose(st, false);
            opsRun(allocator, sess, st, rig, sel.op);
        },
        .Char => if (k.sequence.len == 1) st.ops.type_(k.sequence[0]),
        else => {},
    }
    return true;
}

/// THE ROW VERBS (XII, m64's ask) — IT's `Ins`/`Del` pair, scoped to
/// the CHANNEL, because a note that leaves its instrument and effect
/// behind is not a phrase. BACKSPACE and SHIFT+BACKSPACE are the same
/// two on m64's reflex; ALT+INS/DEL widen them to the whole pattern
/// row, exactly as IT spells it.
///
/// And the one context rule: **with a block up, DEL clears the block.**
/// Two meanings for one key, told apart by the most visible thing on
/// the screen — which is the kind of context you can look at rather
/// than remember.
fn patternRowVerbs(sess: *Session, st: *hud.State, k: anytype) bool {
    if (k.event != .Press and k.event != .Repeat) return false;
    if (st.page() != .pattern) return false;
    if (st.module == null and st.swm == null) return false;
    const insert = switch (k.type) {
        .Insert => true,
        .Backspace => k.shift,
        .Delete => false,
        else => return false,
    };
    // BOTH delete keys, not just DEL: an exception carved into one of a
    // pair that means the same thing everywhere else is a rule nobody
    // would ever find.
    if (!insert and st.sel.on) return blockRun(sess, st, .clear, 0);
    if (!st.edit_mode) return false;
    // ALT widens the verb to the whole row — of THIS DOCUMENT, which on
    // a plain IT song is every column it has (the SD ones included: the
    // hybrid's SID voices are cells of the same pattern) and on the
    // combined grids stops at the seam, because the IT song's row and
    // the phrases' row are not the same row.
    const whole_row = k.alt;
    const cur = st.cursorCol();
    const span = docSpan(st, cur);
    const c0 = if (whole_row) span.lo else cur;
    const c1 = if (whole_row) span.hi else cur;
    var bb: BlockBuf = undefined;
    if (!blockBegin(sess, st, &bb, c0, c1)) return true;
    var col = c0;
    while (col <= c1) : (col += 1) {
        // THIS COLUMN'S OWN ROWS, never the grid's axis. On the unity and
        // poly grids `st.n_rows` is the UNION of the IT pattern and every
        // phrase on screen (M26) — so trusting it here walked a 32-row
        // pattern up to row 39 of a 40-row phrase and off the end of its
        // own cells: a panic in a Debug build and a heap overwrite in a
        // shipped one, from one press of DEL.
        const rows = blockColRows(&bb, col);
        if (rows == 0) continue;
        const last = rows - 1;
        if (st.cursor_row > last) continue; // past this column's end
        const from = st.cursor_row;
        if (insert) {
            // push down; the last row falls off the end (IT's own)
            var r = last;
            while (r > from) : (r -= 1) {
                const src = blockCell(st, &bb, r - 1, col) orelse continue;
                const dst = blockCell(st, &bb, r, col) orelse continue;
                dst.* = src.*;
            }
        } else {
            var r = from;
            while (r < last) : (r += 1) {
                const src = blockCell(st, &bb, r + 1, col) orelse continue;
                const dst = blockCell(st, &bb, r, col) orelse continue;
                dst.* = src.*;
            }
        }
        if (blockCell(st, &bb, if (insert) from else last, col)) |p| p.* = .{};
    }
    if (!blockCommit(sess, st, &bb, if (insert) .row_ins else .row_del)) {
        st.setStatus("the rows here are already empty");
        return true;
    }
    var buf: [80]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&buf, "{s} ROW {X:0>2} - {s}", .{
        if (insert) "INSERTED" else "DELETED",
        st.cursor_row,
        if (!whole_row)
            (if (bb.doc == .sw) "this track" else "this channel")
        else if (bb.doc == .sw)
            "every track on this side"
        else
            "the whole pattern row",
    }) catch "ROW");
    return true;
}

/// THE MARK's five verbs (XII). Each is one call into the reducer plus
/// the receipt it owes the glass — the block itself is pure state, so
/// there is nothing here but routing.
fn markVerb(st: *hud.State, act: keymap.Action, km: *const keymap.Keymap) bool {
    if (st.page() != .pattern) return false;
    const g = st.selGrid();
    const cur = st.selCursor();
    var buf: [96]u8 = undefined;
    switch (act) {
        .mark_begin => {
            st.sel.begin(g, cur);
            st.sel.pat = st.pattern_idx; // the block belongs to THIS pattern
            st.setStatus("MARK from here - arrows span it, ENTER holds it");
            return true;
        },
        .mark_clear => {
            const had = st.sel.on;
            st.sel.clear();
            st.setStatus(if (had) "unmarked" else "no block to unmark");
            return true;
        },
        .mark_end => st.sel.markEnd(g, cur),
        .mark_ladder => st.sel.ladder(g, cur),
        .mark_column => st.sel.markColumn(g, cur),
        else => return false,
    }
    st.sel.pat = st.pattern_idx;
    const r = st.sel.rect(g) orelse return true;
    // the LADDER announces its own next rung — the whole reason a
    // progressive gesture is discoverable instead of magic. The key
    // comes off the LIVE map, so a re-bound layout still tells the
    // truth (the s63 rule).
    st.setStatus(if (st.sel.rung.next()) |nxt|
        std.fmt.bufPrint(&buf, "MARK {d} ROWS x {d} CH - {s} again -> {s}", .{
            r.rows(), r.chans(), km.label(.mark_ladder), nxt.name(),
        }) catch "MARK"
    else
        std.fmt.bufPrint(&buf, "MARK {d} ROWS x {d} CH - the whole side, the ladder's top", .{
            r.rows(), r.chans(),
        }) catch "MARK");
    return true;
}

/// Pattern-screen cursor keys. Returns true when the key was consumed.
fn patternNav(st: *hud.State, k: anytype) bool {
    defer if (st.sel.following) st.sel.follow(st.selGrid(), st.selCursor());
    switch (k.type) {
        .Up => st.cursor_row = if (st.cursor_row > 0) st.cursor_row - 1 else 0,
        .Down => {
            if (st.cursor_row + 1 < st.n_rows) st.cursor_row += 1;
        },
        // every grid walks FIELDS (note > ins > vol > fx > param; the
        // SD/SW columns their 4-field list), crossing channel
        // boundaries — fieldMask() shapes the walk per grid
        // The walker steps COLUMNS (st.used_chans is the column count):
        // walking channels would send the cursor through the forty-odd
        // parked columns between the last PCM one and the SD block's
        // fixed home. Crossing into the SID half stays one keypress —
        // which is also why SPLIT needs no key of its own.
        //
        // ... except in JAM mode, where the fields are not even drawn as
        // stops (nothing types into them): there the arrows move by
        // whole CHANNEL, so getting across a duet is four presses and
        // not twenty. Same walker, bigger stride.
        .Left => patternStep(st, -1, if (st.edit_mode) null else 1),
        .Right => patternStep(st, 1, if (st.edit_mode) null else 1),
        // Ctrl+Left/Right HOP CHANNELS here — the stride is the
        // project's CH-HOP (FOUR by default since IX.6: at 1 this was an
        // exact twin of the bare arrows, which is a key you cannot see
        // work; 2 or 3 step a duet's pairs or a whole chip at a time).
        // Since session 20 the screen list is
        // strictly vertical, so these two keys are not taken from
        // anything: sideways is what a GRID means, and this is the one
        // page that has one.
        .CtrlLeft => patternStep(st, -1, st.chan_hop),
        .CtrlRight => patternStep(st, 1, st.chan_hop),
        .PageUp => st.cursor_row = if (st.cursor_row >= 16) st.cursor_row - 16 else 0,
        .PageDown => st.cursor_row = @min(st.cursor_row + 16, st.n_rows - 1),
        .Home => st.cursor_row = 0,
        .End => st.cursor_row = st.n_rows - 1,
        else => return false,
    }
    return true;
}

/// Where the pattern browse landed — a clamped key owes a receipt, or
/// walking into its end reads as a broken key (session 24).
fn reportPattern(st: *hud.State) void {
    var buf: [64]u8 = undefined;
    // M27: past the song's own content you are standing on a number
    // that exists and is empty — which is a different sentence from
    // "3 of 10", and the one worth saying, because it is the whole
    // point of being able to walk out here.
    if (st.pattern_idx < st.pat_used) {
        st.setStatus(std.fmt.bufPrint(&buf, "PATTERN {X:0>2} of {X:0>2}", .{
            st.pattern_idx, st.pat_used,
        }) catch "");
    } else {
        st.setStatus(std.fmt.bufPrint(&buf, "PATTERN {X:0>2} - empty, the song has {X:0>2}", .{
            st.pattern_idx, st.pat_used,
        }) catch "");
    }
}

/// `+`/`-` (and the P-HOP) with the cursor on an SW column: in
/// SID-Wizard the COLUMN is the pattern, so the browse turns THAT
/// track's phrase — the caption spins, the rows follow, and what the
/// grid then shows is a combination that need not exist anywhere in
/// the song (F6 loops it). Browse WRAPS at both ends since M27 — every
/// one of SID-Wizard's 127 phrase numbers exists, so there is no edge
/// to arm a gate at any more; the hop CLAMPS, like its IT twin.
/// Returns false when the cursor is not on an SW column — the caller
/// falls through to the IT behavior.
fn swPatternBrowse(st: *hud.State, delta: i32, hop: bool) bool {
    if (st.page() != .pattern) return false;
    const trk = swTrackOfCursor(st) orelse return false;
    const sm = st.swm orelse return false;
    if (trk >= swmod.MAX_TRACKS) return false;

    var lbl: [8]u8 = undefined;
    const label = swColLabel(sm, trk, &lbl);

    var buf: [80]u8 = undefined;
    const n: i32 = @intCast(@max(sm.patterns.len, 1));
    const cur: i32 = @intCast(@min(st.swm_ptns[trk], sm.patterns.len -| 1));
    if (n <= 1) {
        st.setStatus(std.fmt.bufPrint(&buf, "{s}: pattern 01 is the only one in this module", .{label}) catch "");
        return true;
    }
    const next: i32 = if (hop)
        std.math.clamp(cur + delta, 0, n - 1)
    else
        @mod(cur + delta, n);
    if (next == cur) {
        st.setStatus(std.fmt.bufPrint(&buf, "{s}: pattern {X:0>2} - the {s}", .{
            label,                                               @as(usize, @intCast(cur + 1)),
            @as([]const u8, if (delta > 0) "last" else "first"),
        }) catch "");
        return true;
    }
    st.swm_ptns[trk] = @intCast(next);
    st.follow = false; // browsing = the screen is yours, not the transport's
    syncPattern(st);
    // 1-based, the SWM SONG matrix's own numbers (and the caption's) —
    // as usize: a 0-padded SIGNED int prints a '+' (Zig 0.15)
    st.setStatus(std.fmt.bufPrint(&buf, "{s}: pattern {X:0>2} of {X:0>2}", .{
        label, @as(usize, @intCast(next + 1)), @as(usize, @intCast(n)),
    }) catch "");
    return true;
}

/// The column's own name for a receipt: "SW02" on a 1SID module,
/// CHIP:VOICE past that — the same rule the headers wear.
fn swColLabel(sm: *const swmod.SwModule, trk: usize, buf: []u8) []const u8 {
    if (sm.chips() <= 1)
        return std.fmt.bufPrint(buf, "SW{d:0>2}", .{trk + 1}) catch "SW??";
    return std.fmt.bufPrint(buf, "{d}:{d}", .{
        trk / swmod.VOICES + 1, trk % swmod.VOICES + 1,
    }) catch "?:?";
}

/// "F6: looping 01 05 03" — the combination, in the matrix's numbers.
fn swComboText(st: *const hud.State, prefix: []const u8, buf: []u8) []const u8 {
    const sm = st.swm orelse return prefix;
    var n: usize = 0;
    n = (std.fmt.bufPrint(buf, "{s}", .{prefix}) catch return prefix).len;
    for (0..@min(sm.tracks(), swmod.MAX_TRACKS)) |t| {
        const s = std.fmt.bufPrint(buf[n..], " {X:0>2}", .{
            @min(st.swm_ptns[t], sm.patterns.len -| 1) + 1,
        }) catch break;
        n += s.len;
    }
    return buf[0..n];
}

/// F6 with a .swm in the session: loop THE COMBINATION ON SCREEN — each
/// SW column plays its viewed phrase, wrapping at its own length
/// (polymetric, like the tracks themselves). The request is the
/// one-flag-plus-payload shape: write the patterns, then release-store;
/// the player's drain acquire-swaps before it reads.
fn swPatternLoopRequest(st: *const hud.State, sp: *swplayer.SwPlayer) void {
    const sm = st.swm orelse {
        sp.reset_request.store(true, .release); // no view to loop: the song
        sp.playing.store(true, .release);
        return;
    };
    for (0..sp.n_tracks) |t| {
        const pidx = @min(st.swm_ptns[@min(t, swmod.MAX_TRACKS - 1)], sm.patterns.len -| 1);
        sp.pattern_req[t] = @intCast(@min(pidx + 1, 0x7F));
    }
    sp.pattern_request.store(true, .release);
    sp.playing.store(true, .release);
}


/// SONG SCREEN keys. The reducer (ordedit.zig) owns the walk and hands
/// back effects as values; this applies them, records them, and tells
/// the transport when a write changed something it is already playing.
fn songNav(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    player_inst: ?*pl.Player,
    sw_player: ?*swplayer.SwPlayer,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    k: anytype,
    cols: usize,
) bool {
    const m = sess.module orelse return false;
    if (m.orders.len == 0) return false;
    const ctx = songview.ctxFor(st, m, cols);
    ordedit.clamp(&st.song, ctx);

    const ek: ordedit.Key = switch (k.type) {
        .Up => .up,
        .Down => .down,
        .Left => .left,
        .Right => .right,
        .PageUp => .page_up,
        .PageDown => .page_down,
        .Home => .home,
        .End => .end,
        .Enter => .enter,
        // 'n' another one of these, 'N' the next pattern nothing places
        // — IT's own letters, and the pair this list has always had.
        // **INS and SHIFT+BKSP say the same thing** (s71, m64): they are
        // the insert half of DEL/BKSP everywhere else in DUET, and the
        // hand that just learned them on the grid arrives here with
        // them. `n`'s meaning, because the grid's insert makes a row
        // like the one you stand on. (movy grew a real Insert key in
        // XII.0; before that this list only had the letters.)
        .Insert => .insert,
        .Backspace => if (k.shift) .insert else .delete,
        .Delete => .delete,
        // Shift+arrows NUDGE, the form kit's own convention: +-1
        // sideways, +-10 vertically, on whatever number is under the
        // cursor. (IT keeps '+'/'-' for the two MARKS, so the counting
        // had to go somewhere else — and this is where it already is.)
        .ShiftLeft => .{ .adjust = -1 },
        .ShiftRight => .{ .adjust = 1 },
        .ShiftUp => .{ .adjust = 10 },
        .ShiftDown => .{ .adjust = -10 },
        .Char => blk: {
            if (k.sequence.len != 1) return false;
            const ch = k.sequence[0];
            // legacy terminals send the capital, kitty the base key plus
            // a shift flag — take both
            if (st.song.panel == .orders and (ch == 'n' or ch == 'N'))
                break :blk if (ch == 'N' or k.shift) .insert_new else .insert;
            break :blk .{ .char = ch };
        },
        else => return false,
    };

    const act = ordedit.key(&st.song, ctx, ek, m.orders, &m.chan_vol, &m.chan_pan);
    switch (act) {
        .pass => return false,
        .moved => {},
        .set_order => |o| applyOrderWrite(sess, st, player_inst, o.idx, o.val),
        // BOTH insert verbs report what they did. 'n' and 'N' are not
        // synonyms, and the fastest way to teach that is to say which
        // one just happened (m64 pressed 'n' on a one-pattern song, got
        // another 00, and concluded nothing could make a second).
        .insert_order => |o| {
            const before_n = m.orders.len;
            applyOrderStructural(sess, st, player_inst, .{
                .insert = .{ .idx = o.idx, .val = o.val },
            });
            if (m.orders.len > before_n) {
                var buf: [72]u8 = undefined;
                var ob: [4]u8 = undefined;
                st.setStatus(std.fmt.bufPrint(&buf, "order {d:0>3}: {s}{s}", .{
                    o.idx,
                    ordedit.orderText(o.val, &ob),
                    @as([]const u8, if (ek == .insert_new)
                        " placed (it was unused)"
                    else
                        " again"),
                }) catch "");
            }
        },
        .delete_order => |idx| applyOrderStructural(sess, st, player_inst, .{ .delete = idx }),
        .set_chan => |w| applyChanWrite(sess, st, player_inst, w.col, w.field, w.val),
        // s61 — A CHIP'S PLACE, EDITED WHERE YOU SEE THE MIX. The row
        // index counts LIVE chips, so it maps to the rig through the
        // same walk the table draws; both roads then land in the
        // cockpit's own functions, which is what keeps one meaning for
        // "a stop" and one place that rebuilds the graph.
        .set_chip_pan => |w| if (liveChipIndex(sess, w.chip)) |ci| switch (w.how) {
            .step => |sp| stepChipPan(
                allocator, sess, st, engine, rig, sid_ok, audio_ok, ci, sp.dir, sp.coarse,
            ),
            .set => |v| applyChipPan(
                allocator, sess, st, engine, rig, sid_ok, audio_ok, ci, v,
            ),
        },
        .show_pattern => |idx| {
            const o = m.orders[@min(idx, m.orders.len - 1)];
            if (o < m.patterns.len) {
                st.pattern_idx = o;
                st.follow = false;
                st.cursor_row = 0;
                syncPattern(st);
                st.setPage(.pattern); // land in the editor, top of pattern
            } else {
                st.setStatus(if (o == ordedit.END)
                    "--- is the end of the song, not a pattern"
                else if (o == ordedit.SKIP)
                    "+++ plays nothing - type a pattern number here"
                else
                    "that pattern does not exist - the song ENDS here");
            }
        },
    }
    _ = sw_player;
    return true;
}

/// Write one order position. A single byte the audio thread re-reads
/// once per pattern, so this needs no device stop at all — see
/// format.zig ORDERS_CAP for the whole argument.
fn applyOrderWrite(
    sess: *Session,
    st: *hud.State,
    player_inst: ?*pl.Player,
    idx: usize,
    val: u8,
) void {
    const m = sess.module orelse return;
    if (idx >= m.orders.len) return;
    const before = m.orders[idx];
    if (before == val) return;
    m.orders[idx] = val;
    sess.undo.push(
        .orders,
        .{ .order = @intCast(idx) },
        .{ .byte = before },
        .{ .byte = val },
        undoRun(st),
    );
    _ = player_inst;
    st.dirty = true;
}

const OrderOp = union(enum) {
    insert: struct { idx: usize, val: u8 },
    delete: usize,
    /// undo's side: put the whole list back exactly as it was
    restore: []const u8,
};

/// INSERT / DELETE — the structural half. The record is the WHOLE list
/// (256 bytes at most): an insert moves every byte after the cursor, so
/// there is no patch smaller than the list, and a blob keeps insert and
/// delete from each needing an inverse of their own.
fn applyOrderStructural(
    sess: *Session,
    st: *hud.State,
    player_inst: ?*pl.Player,
    op: OrderOp,
) void {
    const m = sess.module orelse return;
    var before_buf: [itf.ORDERS_CAP + 8]u8 = undefined;
    const n = @min(m.orders.len, before_buf.len);
    @memcpy(before_buf[0..n], m.orders[0..n]);
    const before = before_buf[0..n];

    const ok = switch (op) {
        .insert => |o| m.insertOrder(o.idx, o.val),
        .delete => |idx| m.deleteOrder(idx),
        .restore => |src| m.setOrders(src),
    };
    if (!ok) {
        st.setStatus(switch (op) {
            .insert => "the order list is full (256 positions)",
            .delete => "the last position stays - an empty order list is not a song",
            .restore => "could not restore the order list",
        });
        return;
    }
    if (op != .restore) {
        sess.undo.push(
            .orders,
            .orders_all,
            .{ .blob = before },
            .{ .blob = m.orders },
            undoRun(st),
        );
        st.dirty = true;
    }
    // the cursor follows the gesture: DELETE leaves you on what moved
    // up into the slot, INSERT on the copy it just made
    if (op == .delete and st.song.order >= m.orders.len)
        st.song.order = m.orders.len - 1;
    _ = player_inst;
}


/// Channel volume / pan / mute. These are read out of the module ONCE
/// by the player, so the write is only half the job: bumping
/// One room fader lands: the undo record (scope .mixer — on/off and
/// dB as ONE value, so arming-by-nudge undoes as one gesture), the
/// generation bump the audio side watches, dirty. The mirrors follow
/// on the next frame's sync.
fn applyRoomFader(
    sess: *Session,
    st: *hud.State,
    which: u8,
    slot: *dsp.Fader,
    new: dsp.Fader,
) void {
    const before = slot.*;
    if (before.on == new.on and before.db == new.db) return;
    slot.* = new;
    sess.undo.push(
        .mixer,
        .{ .mix_fader = which },
        .{ .fader = .{ .on = before.on, .db = before.db } },
        .{ .fader = .{ .on = new.on, .db = new.db } },
        undoRun(st),
    );
    _ = sess.room_gen.fetchAdd(1, .release);
    st.dirty = true;
}

/// One room EQ lands, the fader's shape: on/off and all three bands
/// as ONE record (arm-by-nudge undoes as one gesture), the generation
/// bump — the audio side recomputes coefficients at the next span
/// boundary, only for the knob that moved (Eq3.config).
fn applyRoomEq(
    sess: *Session,
    st: *hud.State,
    addr: undo.Addr,
    slot: *dsp.Eq,
    new: dsp.Eq,
) void {
    const before = slot.*;
    if (std.meta.eql(before, new)) return;
    slot.* = new;
    sess.undo.push(
        .mixer,
        addr,
        .{ .eq = .{
            .on = before.on,
            .lo = before.lo_db,
            .mid = before.mid_db,
            .hi = before.hi_db,
        } },
        .{ .eq = .{
            .on = new.on,
            .lo = new.lo_db,
            .mid = new.mid_db,
            .hi = new.hi_db,
        } },
        undoRun(st),
    );
    _ = sess.room_gen.fetchAdd(1, .release);
    st.dirty = true;
}

/// The master dynamics land (I.3e), the EQ's shape: the WHOLE new
/// state is one record (arm-by-nudge undoes as one gesture), then the
/// generation bump — the chain reconfigures at the next span boundary.
fn applyRoomComp(sess: *Session, st: *hud.State, new: dsp.Comp) void {
    const before = sess.room.comp;
    if (std.meta.eql(before, new)) return;
    sess.room.comp = new;
    sess.undo.push(
        .mixer,
        .mix_comp,
        .{ .comp = .{
            .on = before.on,
            .thr = before.thr_db,
            .ratio = before.ratio,
            .atk = before.atk_ms,
            .rel = before.rel_ms,
            .mk = before.mk_db,
        } },
        .{ .comp = .{
            .on = new.on,
            .thr = new.thr_db,
            .ratio = new.ratio,
            .atk = new.atk_ms,
            .rel = new.rel_ms,
            .mk = new.mk_db,
        } },
        undoRun(st),
    );
    _ = sess.room_gen.fetchAdd(1, .release);
    st.dirty = true;
}

fn applyRoomLim(sess: *Session, st: *hud.State, new: dsp.Lim) void {
    const before = sess.room.lim;
    if (std.meta.eql(before, new)) return;
    sess.room.lim = new;
    sess.undo.push(
        .mixer,
        .mix_lim,
        .{ .lim = .{ .on = before.on, .ceil = before.ceil_db } },
        .{ .lim = .{ .on = new.on, .ceil = new.ceil_db } },
        undoRun(st),
    );
    _ = sess.room_gen.fetchAdd(1, .release);
    st.dirty = true;
}

/// THE GLANCE VERBS (M17), factored out of `mixerNav` in M32 so the
/// console's SECOND face reaches exactly the same facts by exactly the
/// same road — one strip's mute means one thing on all three pages.
fn stripName5(i: u8) []const u8 {
    if (i == 0) return "IT SUM";
    if (i >= 9) // XIV.b+ — DUSK's eight, one bank past DUST's
        return ([_][]const u8{
            "DUSK1", "DUSK2", "DUSK3", "DUSK4",
            "DUSK5", "DUSK6", "DUSK7", "DUSK8",
        })[@min(i - 9, 7)];
    if (i >= 5) // XIII.b+ — DUST's four sit past the chips (s93 names)
        return ([_][]const u8{ "DUST1", "DUST2", "DUST3", "DUST4" })[@min(i - 5, 3)];
    return ([_][]const u8{ "SID1", "SID2", "SID3", "SID4" })[@min(i - 1, 3)];
}

fn soloCount(sess: *const Session) usize {
    return @popCount(sess.solo_chans) + @popCount(sess.solo_strips);
}

/// The mute/solo GLANCE MIRRORS, synced NOW (s103). `chanSilent` dims
/// the grid by the `st.mix_*` copies, and those used to refresh only
/// at the console's own dispatch tails and on a graph rebuild — so a
/// verb fired from the PATTERN page flipped the fact and left the
/// glass a frame (or a page visit) behind. Every road that mutates a
/// glance calls this before it returns: the value you just flipped is
/// the value the grid dims by.
fn syncGlanceMirrors(sess: *const Session, st: *hud.State) void {
    st.mix_sid_mute = sess.sid_mute;
    st.mix_strip_mute = sess.strip_mute;
    st.mix_solo_chans = sess.solo_chans;
    st.mix_solo_strips = sess.solo_strips;
}

fn glanceChanSolo(sess: *Session, st: *hud.State, ch: u8) void {
    sess.solo_chans ^= @as(u64, 1) << @intCast(ch);
    publishMixMasks(sess);
    var lb: [5]u8 = undefined;
    var msg: [72]u8 = undefined;
    const n = soloCount(sess);
    st.setStatus(std.fmt.bufPrint(&msg, "SOLO {s} {s} ({d} soloed{s})", .{
        st.rig.label(ch, &lb),
        if (sess.solo_chans >> @intCast(ch) & 1 == 1) "on" else "off",
        n,
        if (n == 0) " - all play" else "",
    }) catch "");
}

fn glanceStripMute(sess: *Session, st: *hud.State, i: u8) void {
    if (i >= sess.strip_mute.len) return;
    sess.strip_mute[i] = !sess.strip_mute[i];
    publishMixMasks(sess);
    var msg: [72]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&msg, "{s} {s} (a glance - never saved)", .{
        stripName5(i),
        if (sess.strip_mute[i]) "MUTED" else "unmuted",
    }) catch "");
}

fn glanceStripSolo(sess: *Session, st: *hud.State, i: u8) void {
    if (i >= sess.strip_mute.len) return;
    sess.solo_strips ^= @as(u32, 1) << @intCast(i);
    publishMixMasks(sess);
    var msg: [72]u8 = undefined;
    const n = soloCount(sess);
    st.setStatus(std.fmt.bufPrint(&msg, "SOLO {s} {s} ({d} soloed{s})", .{
        stripName5(i),
        if (sess.solo_strips >> @intCast(i) & 1 == 1) "on" else "off",
        n,
        if (n == 0) " - all play" else "",
    }) catch "");
}

/// THE CONSOLE'S OWN MUTE/SOLO, from the KEYMAP's actions (`^M`,
/// ALT+F9, ALT+F10). m64 pressed `^M` on the mixer and got *"MUTE: the
/// pattern page (cursor's channel) - or the MIXER"* — a message naming
/// the road he was already standing on, which is the s62 law twice
/// over: a key belongs to ONE action, and a hint has to know what its
/// own button will do. On any console face these now mute or solo THE
/// CURSOR'S STRIP, exactly as the bare `m`/`s` do. Returns false when
/// the page is not a console (the caller keeps its own answer).
fn consoleMuteSolo(
    sess: *Session,
    st: *hud.State,
    player_inst: ?*pl.Player,
    solo: bool,
) bool {
    switch (st.page()) {
        .mixer => {
            const ctx = mixerview.ctxOf(st);
            var buf: [mixedit.MAX_STRIPS]mixedit.StripRef = undefined;
            const list = mixedit.strips(ctx, &buf);
            switch (list[@min(st.mix_cur.strip, list.len - 1)]) {
                .chan => |c| if (solo) glanceChanSolo(sess, st, c) else muteChanStrip(sess, st, player_inst, c),
                .chip => |c| if (solo) glanceStripSolo(sess, st, c + 1) else glanceStripMute(sess, st, c + 1),
                .syn => |sl| {
                    const i = mixedit.synStripIndex(sl);
                    if (solo) glanceStripSolo(sess, st, i) else glanceStripMute(sess, st, i);
                },
                .dusk => |sl| {
                    const i = mixedit.duskStripIndex(sl);
                    if (solo) glanceStripSolo(sess, st, i) else glanceStripMute(sess, st, i);
                },
                .it_sum => if (solo) glanceStripSolo(sess, st, 0) else glanceStripMute(sess, st, 0),
                .master, .dyn => st.setStatus("the output end has no mute - it is the room itself"),
            }
        },
        .mixer_fx => {
            const ctx = fxview.ctxOf(st);
            var buf: [fxedit.MAX_STRIPS]fxedit.Ref = undefined;
            const list = fxedit.strips(ctx, &buf);
            const cur = fxview.cursorOfConst(st);
            switch (list[@min(cur.strip, list.len - 1)]) {
                .chan => |c| if (solo) glanceChanSolo(sess, st, c) else muteChanStrip(sess, st, player_inst, c),
                .chip => |c| if (solo) glanceStripSolo(sess, st, c + 1) else glanceStripMute(sess, st, c + 1),
                .syn => |sl| {
                    const i = mixedit.synStripIndex(sl);
                    if (solo) glanceStripSolo(sess, st, i) else glanceStripMute(sess, st, i);
                },
                .dusk => |sl| {
                    const i = mixedit.duskStripIndex(sl);
                    if (solo) glanceStripSolo(sess, st, i) else glanceStripMute(sess, st, i);
                },
                .it_sum => if (solo) glanceStripSolo(sess, st, 0) else glanceStripMute(sess, st, 0),
                // a return and a unit answer 'm'/'s' their own way
                .ret, .unit => return false,
            }
        },
        else => return false,
    }
    syncGlanceMirrors(sess, st);
    return true;
}

/// One CH strip's mute — the SONG's own bit (pan bit 7), through the
/// same `.channels` road the song page and the console share.
fn muteChanStrip(
    sess: *Session,
    st: *hud.State,
    player_inst: ?*pl.Player,
    chan: u8,
) void {
    const m = sess.module orelse return;
    const on = m.chan_pan[chan] & ordedit.PAN_MUTE_BIT == 0;
    applyChanFieldByChan(sess, st, player_inst, chan, .mute, @intFromBool(on));
    var lb: [5]u8 = undefined;
    var msg: [72]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&msg, "{s} {s} (the .it's own bit)", .{
        st.rig.label(chan, &lb),
        if (on) "MUTED" else "unmuted",
    }) catch "");
}

/// The `.zon`'s own strip numbering for a send record's address: 0 is
/// the IT-SUM, 1..52 a channel (1-based), 60..63 a chip. One function
/// both ways, so an undo can never land a channel's sends on a chip.
fn sendIndexOfRef(ref: dsp.SendRef) u8 {
    return switch (ref) {
        .it_sum => 0,
        .chan => |c| c + 1,
        .chip => |c| 60 + c,
        .dust => |s| 70 + s, // XIII.b+ — DUST's four, past the chips
        .dusk => |s| 80 + s, // XIV.b+ — DUSK's eight, one decade over
    };
}

/// THE CONSOLE'S MIRROR (M17 + M33): the room the UI draws from, and
/// the automation layer over it. One function so the two can never
/// drift a frame apart — a send drawn from a stale layer would say a
/// number nothing is playing.
fn mixMirror(st: *hud.State, sess: *const Session) void {
    st.mix_room = sess.room;
    st.mix_auto.chan = sess.auto.chan;
    st.mix_auto.chip = sess.auto.chip;
    st.mix_auto.any = sess.auto.any;
}

fn sendRefOfIndex(i: u8) ?dsp.SendRef {
    if (i == 0) return .it_sum;
    if (i >= 80) {
        if (i - 80 >= sidrig.MAX_DUSK) return null;
        return .{ .dusk = i - 80 };
    }
    if (i >= 70) {
        if (i - 70 >= sidrig.MAX_DUST) return null;
        return .{ .dust = i - 70 };
    }
    if (i >= 60) {
        if (i - 60 >= sidrig.MAX_SIDS) return null;
        return .{ .chip = i - 60 };
    }
    if (i - 1 >= itf.MAX_CHANNELS) return null;
    return .{ .chan = i - 1 };
}

/// One strip's four SEND amounts land (M32): the whole set as ONE
/// record — a strip is one target, the EQ's rule — then the generation
/// bump the taps read at the next span boundary.
fn applySends(
    sess: *Session,
    st: *hud.State,
    ref: dsp.SendRef,
    new: [fx.N_UNITS]u8,
) void {
    const before = sess.room.sendsOf(ref);
    if (std.meta.eql(before, new)) return;
    sess.room.setSends(ref, new);
    sess.undo.push(
        .mixer,
        .{ .mix_send = sendIndexOfRef(ref) },
        .{ .sends = before },
        .{ .sends = new },
        undoRun(st),
    );
    _ = sess.room_gen.fetchAdd(1, .release);
    st.dirty = true;
}

/// One FX unit's whole knob set lands, the dynamics' shape.
fn applyFxUnit(sess: *Session, st: *hud.State, u: fx.Unit, new: fx.Knobs) void {
    const before = sess.room.fx;
    if (std.meta.eql(before, new)) return;
    sess.room.fx = new;
    sess.undo.push(
        .mixer,
        .{ .mix_fx = @intFromEnum(u) },
        .{ .fx_unit = before },
        .{ .fx_unit = new },
        undoRun(st),
    );
    _ = sess.room_gen.fetchAdd(1, .release);
    st.dirty = true;
}

/// TAB ON THE CONSOLE RUNG (M32) — the rack's cycle, one page over:
/// the strips, then each pinned PAIR of FX towers, then out to the
/// strips again. Returns true when it consumed the key; false leaves
/// the plain work-rung flip to its owner.
///
/// The cursor and the scroll come along: walking into the FX page
/// lands on the strip you were standing on, so a channel's fader and
/// its four sends are one keypress apart.
fn mixTabStep(st: *hud.State, fwd: bool) bool {
    if (st.page() == .mixer) {
        if (!fwd) return false; // SHIFT+TAB out of the console: unchanged
        st.fx_face = 0;
        st.fx_cur.strip = st.mix_cur.strip;
        st.fx_scroll = st.mix_scroll;
        st.setPage(.mixer_fx);
        st.setStatus("THE SENDS - what each strip pours into the four units");
        return true;
    }
    if (st.page() != .mixer_fx) return false;
    if (fwd) {
        if (fxedit.tabNext(st.fx_face)) |g| {
            st.fx_face = g;
            st.fx_zone_home = @splat(0); // the faces number different things
            fxedit.clamp(&st.fxset_cur, fxview.ctxOf(st));
            st.setStatus("THE FOUR UNITS and their RETURNS  (TAB: back to the mixer)");
            return true;
        }
        st.mix_cur.strip = st.fx_cur.strip;
        st.mix_scroll = st.fx_scroll;
        st.setPage(.mixer);
        st.setStatus("THE MIXER - the strips themselves");
        return true;
    }
    // backwards: the same ring, the other way
    if (st.fx_face > 0) {
        st.fx_face -= 1;
        st.fx_zone_home = @splat(0);
        fxedit.clamp(&st.fx_cur, fxview.ctxOf(st));
        st.setStatus("THE SENDS - what each strip pours into the four units");
        return true;
    }
    st.mix_cur.strip = st.fx_cur.strip;
    st.mix_scroll = st.fx_scroll;
    st.setPage(.mixer);
    st.setStatus("THE MIXER - the strips themselves");
    return true;
}

/// THE SEND FX page's keys (M32): movy -> fxedit.Key, then the values
/// through the same `.mixer` scope every console knob uses. Returns
/// true when consumed.
fn fxNav(sess: *Session, st: *hud.State, player_inst: ?*pl.Player, k: anytype) bool {
    const ek: fxedit.Key = switch (k.type) {
        .Left => .left,
        .Right => .right,
        .Up => .up,
        .Down => .down,
        .CtrlLeft => .hop_left,
        .CtrlRight => .hop_right,
        .ShiftUp => .inc_coarse,
        .ShiftDown => .dec_coarse,
        .ShiftRight => .inc,
        .ShiftLeft => .dec,
        .Enter => .enter,
        .Char => blk: {
            if (k.sequence.len == 0) return false;
            break :blk switch (k.sequence[0]) {
                '+', '=' => .inc,
                '-', '_' => .dec,
                'b' => .bypass,
                'm' => .mute,
                's' => .solo,
                'a' => .all,
                '0' => .zero,
                else => return false,
            };
        },
        else => return false,
    };
    const zero64: [64]u8 = @splat(0);
    const ctx = fxview.ctxOf(st);
    const vals = fxedit.Vals{
        .room = &sess.room,
        .chan_pan = if (sess.module) |m| &m.chan_pan else &zero64,
    };
    const cur = fxview.cursorOf(st);
    const act = fxedit.key(cur, ctx, vals, ek) orelse return false;
    var msg: [96]u8 = undefined;
    var lb: [5]u8 = undefined;
    switch (act) {
        .moved => {},
        .sends => |sv| {
            applySends(sess, st, sv.ref, sv.v);
            const sl = fxedit.slotsOf(fxRefAt(st, ctx));
            const si = fxedit.sendIndex(sl[@min(cur.slot, sl.len - 1)]) orelse 0;
            st.setStatus(std.fmt.bufPrint(&msg, "{s} -> {s} {d}", .{
                sendStripName(st, sv.ref, &lb),
                fxedit.unitName(@enumFromInt(si)),
                sv.v[si],
            }) catch "");
        },
        .sends_all => |sa| {
            // ONE amount onto every send-capable strip — a 16-channel
            // song is not a place to dial the same number sixteen times
            var n: usize = 0;
            var buf: [fxedit.MAX_STRIPS]fxedit.Ref = undefined;
            for (fxedit.strips(ctx, &buf)) |ref| {
                const sref = fxedit.sendRefOf(ref) orelse continue;
                var v = sess.room.sendsOf(sref);
                if (v[sa.unit] == sa.v) continue;
                v[sa.unit] = sa.v;
                applySends(sess, st, sref, v);
                n += 1;
            }
            st.setStatus(std.fmt.bufPrint(&msg, "{s} SEND {d} on {d} strip(s)", .{
                fxedit.unitName(@enumFromInt(sa.unit)),
                sa.v,
                n,
            }) catch "");
        },
        .delay => |d| {
            var kn = sess.room.fx;
            kn.delay = d;
            applyFxUnit(sess, st, .delay, kn);
        },
        .reverb => |r| {
            var kn = sess.room.fx;
            kn.reverb = r;
            applyFxUnit(sess, st, .reverb, kn);
        },
        .chorus => |c| {
            var kn = sess.room.fx;
            kn.chorus = c;
            applyFxUnit(sess, st, .chorus, kn);
        },
        .drive => |d| {
            var kn = sess.room.fx;
            kn.drive = d;
            applyFxUnit(sess, st, .drive, kn);
        },
        // THE RETURN STRIPS' three glances (XI.2). Solo is ONE mask:
        // the group gesture sets all four bits, a return's own SOL row
        // one — so the two can never disagree about what is audible.
        .ret_solo_all => {
            sess.fx_solo = if (sess.fx_solo == 0) 0b1111 else 0;
            publishFxGlances(sess, st);
            st.setStatus(if (sess.fx_solo != 0)
                "the RETURNS alone - press s again for the whole mix"
            else
                "the whole mix again");
        },
        .ret_solo => |u| {
            const bit = unitBit(u);
            sess.fx_solo ^= bit;
            publishFxGlances(sess, st);
            st.setStatus(if (sess.fx_solo & bit != 0)
                "this return alone - the dry drops, the sends keep feeding"
            else if (sess.fx_solo != 0)
                "the other returns are still soloed - s again for the whole mix"
            else
                "the whole mix again");
        },
        .ret_mute => |u| {
            const bit = unitBit(u);
            sess.fx_ret_mute ^= bit;
            publishFxGlances(sess, st);
            const name = fxedit.unitName(u);
            st.setStatus(if (sess.fx_ret_mute & bit != 0)
                std.fmt.bufPrint(
                    &msg,
                    "the {s}'s return MUTED - the effect keeps running under it",
                    .{name},
                ) catch ""
            else
                std.fmt.bufPrint(&msg, "the {s}'s return is back", .{name}) catch "");
        },
        .ret_meter => |u| {
            const i = @intFromEnum(u);
            sess.fx_meter_out[i] = !sess.fx_meter_out[i];
            st.fx_meter_out = sess.fx_meter_out;
            const name = fxedit.unitName(u);
            st.setStatus(if (sess.fx_meter_out[i])
                std.fmt.bufPrint(
                    &msg,
                    "the {s}'s bar shows what comes BACK out of it",
                    .{name},
                ) catch ""
            else
                std.fmt.bufPrint(
                    &msg,
                    "the {s}'s bar shows what the sends pour IN",
                    .{name},
                ) catch "");
        },
        // the console's own facts, by the console's own roads
        .chan_field => |cf| muteChanStrip(sess, st, player_inst, cf.chan),
        .chan_solo => |ch| glanceChanSolo(sess, st, ch),
        .strip_mute => |i| glanceStripMute(sess, st, i),
        .strip_solo => |i| glanceStripSolo(sess, st, i),
    }
    mixMirror(st, sess);
    syncGlanceMirrors(sess, st);
    return true;
}

/// The strip the cursor stands on (for a receipt's name).
fn fxRefAt(st: *const hud.State, ctx: fxedit.Ctx) fxedit.Ref {
    var buf: [fxedit.MAX_STRIPS]fxedit.Ref = undefined;
    const list = fxedit.strips(ctx, &buf);
    return list[@min(fxview.cursorOfConst(st).strip, list.len - 1)];
}

/// One unit's bit in the two return masks.
fn unitBit(u: fx.Unit) u4 {
    return @as(u4, 1) << @intCast(@intFromEnum(u));
}

/// THE RETURN GLANCES' one choke point (the console's `publishMixMasks`
/// twin): every solo flip and mute lands here, so the rack's two masks
/// and the page's own copies can never drift from the session's.
fn publishFxGlances(sess: *Session, st: *hud.State) void {
    if (sess.fx) |rack| {
        rack.solo.store(sess.fx_solo, .monotonic);
        rack.mute.store(sess.fx_ret_mute, .monotonic);
        rack.mute.store(sess.fx_ret_mute, .monotonic);
    }
    for (0..fx.N_UNITS) |i| {
        const bit = unitBit(@enumFromInt(i));
        st.fx_solo[i] = sess.fx_solo & bit != 0;
        st.fx_ret_mute[i] = sess.fx_ret_mute & bit != 0;
    }
    st.fx_meter_out = sess.fx_meter_out;
}

fn sendStripName(st: *const hud.State, ref: dsp.SendRef, buf: *[5]u8) []const u8 {
    return switch (ref) {
        .chan => |c| st.rig.label(c, buf),
        .chip => |c| std.fmt.bufPrint(buf, "SID{d}", .{c + 1}) catch "SID",
        // the s93 rename: the tracks wear the synth's own name
        .dust => |s| std.fmt.bufPrint(buf, "DUST{d}", .{s + 1}) catch "DUST",
        .dusk => |s| std.fmt.bufPrint(buf, "DUSK{d}", .{s + 1}) catch "DUSK",
        .it_sum => "IT SUM",
    };
}

/// THE MIXER's keys (M17/I.3b): movy -> mixedit.Key, then the returned
/// values through the house paths — the song facts via
/// applyChanFieldByChan (undo .channels + gen + masks), the room's
/// knobs via applyRoomFader (.mixer + room_gen), glances via
/// publishMixMasks. Returns true when consumed.
fn mixerNav(
    sess: *Session,
    st: *hud.State,
    player_inst: ?*pl.Player,
    k: anytype,
) bool {
    const zero64: [64]u8 = @splat(0);
    const ek: mixedit.Key = switch (k.type) {
        .Left => .left,
        .Right => .right,
        .Up => .up,
        .Down => .down,
        // the CH-HOP, the pattern grid's own stride — a 60-channel
        // console is unreachable one step at a time
        .CtrlLeft => .hop_left,
        .CtrlRight => .hop_right,
        .ShiftUp => .inc_coarse,
        .ShiftDown => .dec_coarse,
        // SH+LEFT/RIGHT = the FINE nudge (m64, s33) — the house
        // adjust gesture (swiedit/smpedit/the song screen all speak
        // it), so hands stay on the arrows: walk plain, dial shifted
        .ShiftRight => .inc,
        .ShiftLeft => .dec,
        .Enter => .enter,
        .Char => blk: {
            if (k.sequence.len == 0) return false;
            break :blk switch (k.sequence[0]) {
                '+', '=' => .inc,
                '-', '_' => .dec,
                'b' => .bypass,
                'm' => .mute,
                's' => .solo,
                '0' => .zero,
                else => return false,
            };
        },
        else => return false,
    };
    const ctx = mixerview.ctxOf(st);
    var pans: [4]i8 = @splat(0);
    for (0..sidrig.MAX_SIDS) |ci| pans[ci] = sess.rig.chips[ci].pan;
    const vals = mixedit.Vals{
        .chan_vol = if (sess.module) |m| &m.chan_vol else &zero64,
        .chan_pan = if (sess.module) |m| &m.chan_pan else &zero64,
        .room = &sess.room,
        .chip_pan = pans,
    };
    const act = mixedit.key(&st.mix_cur, ctx, vals, ek) orelse return false;
    var lb: [5]u8 = undefined;
    var msg: [72]u8 = undefined;
    switch (act) {
        // the scroll-follow moved to `mixerview.clampMixScroll` and runs
        // once a FRAME (IX.7): living here it covered the walk and
        // nothing else, so the zone jump could park the cursor
        // off-screen
        .moved => {},
        .chan_field => |cf| {
            applyChanFieldByChan(sess, st, player_inst, cf.chan, cf.field, cf.val);
            st.setStatus(std.fmt.bufPrint(&msg, "{s} {s} {d}{s}", .{
                st.rig.label(cf.chan, &lb),
                ordedit.fieldLabel(cf.field),
                cf.val,
                if (cf.field == .mute) " (the .it's own bit)" else "",
            }) catch "");
        },
        .chan_solo => |ch| glanceChanSolo(sess, st, ch),
        .sum_fader => |f| applyRoomFader(sess, st, 0, &sess.room.it_sum.fader, f),
        .chip_fader => |cf| applyRoomFader(
            sess,
            st,
            1 + cf.chip,
            &sess.room.chips[cf.chip].fader,
            cf.f,
        ),
        .master_fader => |f| applyRoomFader(sess, st, 5, &sess.room.master.fader, f),
        .syn_fader => |sf| applyRoomFader(
            sess,
            st,
            6 + sf.slot,
            &sess.room.dust[sf.slot].fader,
            sf.f,
        ),
        // XIV.b+ — DUSK's eight take the next decade of the fader/EQ
        // numbering (10..17), one bank past DUST's 6..9
        .dusk_fader => |df| applyRoomFader(
            sess,
            st,
            10 + df.slot,
            &sess.room.dusk[df.slot].fader,
            df.f,
        ),
        .chan_eq => |ce| applyRoomEq(
            sess,
            st,
            .{ .mix_chan_eq = ce.chan },
            &sess.room.chan_eq[ce.chan],
            ce.eq,
        ),
        .sum_eq => |e| applyRoomEq(sess, st, .{ .mix_eq = 0 }, &sess.room.it_sum.eq, e),
        .chip_eq => |ce| applyRoomEq(
            sess,
            st,
            .{ .mix_eq = 1 + ce.chip },
            &sess.room.chips[ce.chip].eq,
            ce.eq,
        ),
        .syn_eq => |se| applyRoomEq(
            sess,
            st,
            .{ .mix_eq = 6 + se.slot },
            &sess.room.dust[se.slot].eq,
            se.eq,
        ),
        .dusk_eq => |de| applyRoomEq(
            sess,
            st,
            .{ .mix_eq = 10 + de.slot },
            &sess.room.dusk[de.slot].eq,
            de.eq,
        ),
        .master_eq => |e| applyRoomEq(sess, st, .{ .mix_eq = 5 }, &sess.room.master.eq, e),
        .master_comp => |cv| applyRoomComp(sess, st, cv),
        .master_lim => |lv| applyRoomLim(sess, st, lv),
        .chip_pan => |cp| {
            const before = sess.rig.chips[cp.chip].pan;
            if (before != cp.pan) {
                sess.rig.chips[cp.chip].pan = cp.pan;
                if (sess.engine_inst) |e| e.pan[cp.chip].store(cp.pan, .monotonic);
                sess.undo.push(
                    .mixer,
                    .{ .mix_chip_pan = cp.chip },
                    .{ .word = @bitCast(@as(i32, before)) },
                    .{ .word = @bitCast(@as(i32, cp.pan)) },
                    undoRun(st),
                );
                syncRigToState(st, sess);
                st.dirty = true;
            }
        },
        // DUST's pan is the ROOM's (XIII.b+, m64's ruling) — so it
        // travels the `.mixer` road every other console knob takes,
        // and the audio side hears it at the next span boundary
        .syn_pan => |sp| {
            const before = sess.room.dust_pan[sp.slot];
            if (before != sp.pan) {
                sess.room.dust_pan[sp.slot] = sp.pan;
                sess.undo.push(
                    .mixer,
                    .{ .mix_syn_pan = sp.slot },
                    .{ .word = @bitCast(@as(i32, before)) },
                    .{ .word = @bitCast(@as(i32, sp.pan)) },
                    undoRun(st),
                );
                _ = sess.room_gen.fetchAdd(1, .release);
                st.dirty = true;
            }
        },
        // ... and DUSK's BALANCE (XIV.b+), the same road with its own
        // address — the record class keeps the pot's meaning readable
        // in the history popup
        .dusk_bal => |db| {
            const before = sess.room.dusk_bal[db.slot];
            if (before != db.bal) {
                sess.room.dusk_bal[db.slot] = db.bal;
                sess.undo.push(
                    .mixer,
                    .{ .mix_dusk_bal = db.slot },
                    .{ .word = @bitCast(@as(i32, before)) },
                    .{ .word = @bitCast(@as(i32, db.bal)) },
                    undoRun(st),
                );
                _ = sess.room_gen.fetchAdd(1, .release);
                st.dirty = true;
            }
        },
        .strip_mute => |i| glanceStripMute(sess, st, i),
        .strip_solo => |i| glanceStripSolo(sess, st, i),
    }
    // the console's mirrors must not wait a frame for the sync pass —
    // the value you just dialed is the value you see
    mixMirror(st, sess);
    syncGlanceMirrors(sess, st);
    for (0..sidrig.MAX_SIDS) |ci| st.mix_chip_pan[ci] = sess.rig.chips[ci].pan;
    return true;
}

/// M17: compose the saved mutes + the strip glances + the SOLO set
/// into the two audio-side masks — the player's PCM glance suppression
/// (loadChannelSetup ORs it over the saved bits) and the engine's
/// per-chip×voice gate mask (the register funnel). ONE choke point:
/// every mute edit, solo flip, undo replay and graph rebuild lands
/// here, so the masks can never drift from the facts they derive from.
fn publishMixMasks(sess: *Session) void {
    const solo_any = sess.solo_chans != 0 or sess.solo_strips != 0;
    // PCM channels = everything the rig does NOT bind to a chip (the
    // sdMask) — free-form rigs put voices below SD_BASE, so the mask
    // is the truth, never the home arithmetic
    const sd = sess.rig.sdMask();
    var glance: u64 = 0;
    var chan: usize = 0;
    while (chan < itf.MAX_CHANNELS) : (chan += 1) {
        if ((sd >> @intCast(chan)) & 1 == 1) continue; // engine's job
        var sup = sess.strip_mute[0];
        if (solo_any and (sess.solo_chans >> @intCast(chan)) & 1 == 0 and
            sess.solo_strips & 1 == 0) sup = true;
        if (sup) glance |= @as(u64, 1) << @intCast(chan);
    }
    var gate: u16 = 0;
    for (0..sidrig.MAX_SIDS) |c| {
        for (0..sidrig.VOICES) |v| {
            // the saved fact is the .zon's per-voice bit (the .it's
            // bit 7 on SID-bound channels is the pan-disable
            // interchange convention, stripped at load — see
            // clearSidPanMute); solo still speaks CHANNELS, and the
            // chip:voice -> channel truth is the RIG's binding
            var sup = sess.strip_mute[1 + c] or
                (sess.sid_mute >> @intCast(c * 3 + v)) & 1 == 1;
            const ch: usize = sess.rig.chips[c].chans[v];
            if (solo_any) {
                const chan_solo = ch < itf.MAX_CHANNELS and
                    (sess.solo_chans >> @intCast(ch)) & 1 == 1;
                const strip_solo =
                    (sess.solo_strips >> @intCast(1 + c)) & 1 == 1;
                if (!chan_solo and !strip_solo) sup = true;
            }
            if (sup) gate |= @as(u16, 1) << @intCast(c * 3 + v);
        }
    }
    // XIII.b+ — DUST's four strips: a whole reSID each, so the mute is
    // the STRIP's, not a voice gate. A muted slot still renders and
    // still advances; only its arrival in the bus is dropped.
    var dmask: u8 = 0;
    for (0..sidrig.MAX_DUST) |s| {
        const i = mixedit.synStripIndex(@intCast(s));
        var sup = sess.strip_mute[i];
        if (solo_any) {
            // the chip branch's own rule: a slot survives a solo if its
            // STRIP is soloed or its COLUMN is (the fixed home says
            // which channel that is)
            const ch = sidrig.DUST_BASE + s;
            const chan_solo = (sess.solo_chans >> @intCast(ch)) & 1 == 1;
            const strip_solo = (sess.solo_strips >> @intCast(i)) & 1 == 1;
            if (!chan_solo and !strip_solo) sup = true;
        }
        if (sup) dmask |= @as(u8, 1) << @intCast(s);
    }
    // XIV.b+ — DUSK's eight, the same composition one bank over (its
    // mask predates its rows: letter a's stem sets already used it).
    var kmask: u8 = 0;
    for (0..sidrig.MAX_DUSK) |s| {
        const i = mixedit.duskStripIndex(@intCast(s));
        var sup = sess.strip_mute[i];
        if (solo_any) {
            const ch = sidrig.DUSK_BASE + s;
            const chan_solo = (sess.solo_chans >> @intCast(ch)) & 1 == 1;
            const strip_solo = (sess.solo_strips >> @intCast(i)) & 1 == 1;
            if (!chan_solo and !strip_solo) sup = true;
        }
        if (sup) kmask |= @as(u8, 1) << @intCast(s);
    }
    if (sess.player_inst) |p| {
        p.glance_mute.store(glance, .monotonic);
        _ = p.chan_setup_gen.fetchAdd(1, .release);
    }
    if (sess.engine_inst) |e| e.gate_mask.store(gate, .release);
    if (sess.dust) |d| d.mute.store(dmask, .release);
    if (sess.dusk) |d| d.mute.store(kmask, .release);
}

/// `chan_setup_gen` is what makes the slider you just dragged move the
/// sound you are hearing.
fn applyChanWrite(
    sess: *Session,
    st: *hud.State,
    player_inst: ?*pl.Player,
    col: usize,
    field: ordedit.ChanField,
    val: u8,
) void {
    const chan = st.rig.colChan(col) orelse return;
    applyChanFieldByChan(sess, st, player_inst, chan, field, val);
}

/// The by-CHANNEL core (the pattern page's ^M/Alt+F9 and the mixer's
/// strips land here directly — no column in sight).
fn applyChanFieldByChan(
    sess: *Session,
    st: *hud.State,
    player_inst: ?*pl.Player,
    chan: usize,
    field: ordedit.ChanField,
    val: u8,
) void {
    const m = sess.module orelse return;
    if (chan >= itf.MAX_CHANNELS) return;
    // an SD channel's MUTE is the ROOM's saved fact (M17 amendment:
    // the .it's bit 7 on SID-bound channels is the pan-disable
    // interchange convention — the writer sets it for foreign
    // trackers, the loader strips it — so the user's mute rides the
    // .zon per voice, undo scope .mixer, and the register funnel)
    if (field == .mute) {
        if (sess.rig.locOf(@intCast(chan))) |loc| {
            const idx: u4 =
                @intCast(@as(usize, loc.chip) * 3 + loc.voice);
            const bit = @as(u16, 1) << idx;
            const was: u8 = @intFromBool(sess.sid_mute & bit != 0);
            const now: u8 = @intFromBool(val != 0);
            if (was == now) return;
            sess.sid_mute ^= bit;
            sess.undo.push(
                .mixer,
                .{ .sid_mute = idx },
                .{ .byte = was },
                .{ .byte = now },
                undoRun(st),
            );
            publishMixMasks(sess);
            st.dirty = true;
            return;
        }
    }
    const before: u8 = switch (field) {
        .vol => m.chan_vol[chan],
        .pan, .mute => m.chan_pan[chan],
    };
    const after: u8 = switch (field) {
        .vol => val,
        // the mute bit and the position share one byte: each write
        // keeps the other half of it
        .pan => (before & ordedit.PAN_MUTE_BIT) | (val & 0x7F),
        .mute => if (val != 0)
            before | ordedit.PAN_MUTE_BIT
        else
            before & ~ordedit.PAN_MUTE_BIT,
    };
    if (before == after) return;
    switch (field) {
        .vol => m.chan_vol[chan] = after,
        .pan, .mute => m.chan_pan[chan] = after,
    }
    sess.undo.push(
        .channels,
        .{ .chan_field = .{ .chan = @intCast(chan), .field = @intFromEnum(field) } },
        .{ .byte = before },
        .{ .byte = after },
        undoRun(st),
    );
    if (player_inst) |p| _ = p.chan_setup_gen.fetchAdd(1, .release);
    // an SD channel's mute bit feeds the engine's gate mask (M17)
    publishMixMasks(sess);
    st.dirty = true;
}

/// FLIP ONE CHANNEL'S MUTE, and say what happened. The bit lives in
/// two different places depending on what the channel IS — the room's
/// per-voice word for an SD channel, the .it's `chan_pan` bit 7 for a
/// PCM one — so reading the current state is the whole job here and
/// `applyChanFieldByChan` does the writing (s63: the cursor's ^M/Alt+F9
/// and IT's numbered ALT+F1..F8 row are the same verb aimed two ways).
fn toggleChanMute(
    sess: *Session,
    st: *hud.State,
    player_inst: ?*pl.Player,
    chan: usize,
) void {
    const m = sess.module orelse return;
    if (chan >= itf.MAX_CHANNELS) return;
    // s103 — A SYNTH COLUMN'S MUTE IS ITS CONSOLE STRIP'S (M31, one
    // fact per widget): a DUST/DUSK slot never rides the .it's
    // chan_pan byte, so the old fallback below flipped a bit nothing
    // on the synth bus reads — the song went dirty, no sound changed,
    // and the receipt said "saved in the song" about it.
    // glanceStripMute is the same verb the mixer's own [M] fires, so
    // the pattern's ^M and the console cannot disagree; chanSilent
    // has dimmed by the strip glance since XIII.b+/XIV.b+ — only the
    // VERB had never learned the synths.
    if (st.duskSlotOf(chan)) |sl| {
        glanceStripMute(sess, st, mixedit.duskStripIndex(@intCast(sl)));
        syncGlanceMirrors(sess, st);
        return;
    }
    if (st.dustSlotOf(chan)) |sl| {
        glanceStripMute(sess, st, mixedit.synStripIndex(@intCast(sl)));
        syncGlanceMirrors(sess, st);
        return;
    }
    const was = if (sess.rig.locOf(@intCast(chan))) |loc|
        sess.sid_mute >> @intCast(@as(usize, loc.chip) * 3 + loc.voice) & 1 == 1
    else
        m.chan_pan[chan] & 128 != 0;
    applyChanFieldByChan(sess, st, player_inst, chan, .mute, if (was) 0 else 1);
    syncGlanceMirrors(sess, st); // the SD arm's sid_mute mirror must
    // not wait for a console visit — the grid dims NOW
    const sd = sess.rig.locOf(@intCast(chan)) != null;
    var lb: [5]u8 = undefined;
    var msg: [72]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&msg, "{s} {s} ({s})", .{
        st.rig.label(@intCast(chan), &lb),
        if (was) "unmuted" else "MUTED",
        if (sd) "saved in the project" else "saved in the song",
    }) catch "");
}

/// SWM song-screen cursor + keys. The matrix is (track x position); the
/// SUBTUNE picker is one UP from its top row rather than a key of its
/// own, so LEFT/RIGHT mean "pick a subtune" up there and "walk tracks"
/// down here — the same one-cursor-walks-everything move that keeps
/// SPLIT from needing a crossing key. The EDIT keys route through the
/// reducer (seqedit owns the key model) and land in applySeqEdit — the
/// surgery, the record, the receipt.
fn swmSongNav(sess: *Session, st: *hud.State, k: anytype) bool {
    const sm = st.swm orelse return false;
    const subs = sm.subtuneCount();
    if (st.sub_view >= subs) st.sub_view = subs -| 1;
    const rows = swmsongview.rowCount(sm, st.sub_view);
    // THE TEMPO PANE (s80) is the page's second zone; while the cursor
    // is inside it, the keys are its
    if (st.seq_on_tempo) return swmTempoNav(sess, st, k);
    // THE SELECTOR LINE is its own little row of STOPS — the subtune
    // picker, the [+ SUBTUNE] button, then (s80) the TEMPO field — and
    // the LSDJ rule decides which arrows do what (m64, s59 and again
    // s78): **plain arrows WALK, SHIFT+arrows change the VALUE**. It is
    // the same split every other field in DUET speaks, and it is what
    // makes the stops reachable in one press instead of eight.
    if (st.seq_on_subtune) switch (k.type) {
        .Left => {
            st.seq_sub_stop = switch (st.seq_sub_stop) {
                .pick, .btn => .pick,
                .tempo => .btn,
            };
            return true;
        },
        .Right => {
            st.seq_sub_stop = switch (st.seq_sub_stop) {
                .pick => .btn,
                .btn, .tempo => .tempo,
            };
            return true;
        },
        .ShiftLeft => {
            if (st.seq_sub_stop == .tempo)
                tempoPairApply(sess, st, tempoedit.pairNudge(pairOf(sess, st), 0, -1))
            else if (st.sub_view > 0) swmSelectSubtune(sess, st, st.sub_view - 1);
            return true;
        },
        .ShiftRight => {
            if (st.seq_sub_stop == .tempo)
                tempoPairApply(sess, st, tempoedit.pairNudge(pairOf(sess, st), 0, 1))
            else if (st.sub_view + 1 < subs) swmSelectSubtune(sess, st, st.sub_view + 1);
            return true;
        },
        // the pair's SECOND tempo — only real in funktempo mode, and
        // the refusal teaches the key that makes it real
        .ShiftUp, .ShiftDown => {
            if (st.seq_sub_stop != .tempo) return false;
            const pair = pairOf(sess, st);
            if (!tempoedit.pairIsFunk(pair)) {
                st.setStatus("a single tempo has no 2nd value - ENTER makes it a FUNKTEMPO");
                return true;
            }
            tempoPairApply(sess, st, tempoedit.pairNudge(pair, 1, if (k.type == .ShiftUp) 1 else -1));
            return true;
        },
        .Down => {
            st.seq_on_subtune = false;
            st.seq_sub_stop = .pick;
            return true;
        },
        .Up => return true, // the top is the top
        .Enter => {
            if (k.event != .Press) return true;
            switch (st.seq_sub_stop) {
                .btn => swmAddSubtune(sess, st),
                // single ↔ funktempo — SID-Wizard's own C=+T, an EOR
                // on the left byte (the right byte's terminator bit is
                // repaired on the way, never on load)
                .tempo => tempoPairApply(sess, st, tempoedit.pairToggle(pairOf(sess, st))),
                .pick => {},
            }
            return true;
        },
        .Char => {
            if (k.sequence.len != 1) return false;
            const ch = k.sequence[0];
            // digits TYPE the tempo field (decimal — a tempo is a
            // QUANTITY, the orderlist's own `t` dialect)
            if (st.seq_sub_stop == .tempo) {
                if (std.fmt.charToDigit(ch, 10) catch null) |d| {
                    tempoPairApply(sess, st, tempoedit.pairType(pairOf(sess, st), d));
                    return true;
                }
            }
            // 'N' is the button's letter twin — the same verb without the
            // walk, from anywhere on this line (the picker/letters rule).
            // Both cases: legacy terminals send the capital, kitty the base
            // key plus a shift flag.
            if (ch != 'n' and ch != 'N') return false;
            if (k.event == .Press) swmAddSubtune(sess, st);
            return true;
        },
        // no edits from up here — the matrix cell the keys would land
        // in is not what the cursor is standing on
        else => return false,
    };
    switch (k.type) {
        .Up => {
            if (st.seq_pos == 0) {
                st.seq_on_subtune = true;
                st.seq_sub_stop = .pick; // arriving from below is arriving at the PICKER
            } else st.seq_pos -= 1;
            return true;
        },
        .Down => {
            if (st.seq_pos + 1 < rows) st.seq_pos += 1;
            return true;
        },
        .Left => {
            st.seq_track -|= 1;
            return true;
        },
        .Right => {
            if (st.seq_track + 1 < sm.tracks()) {
                st.seq_track += 1;
            } else if (st.tempo_pane_fits) {
                // RIGHT off the last track walks into THE TEMPO PANE
                // (the chord face's own move, one page over)
                enterTempoPane(sess, st);
            } else {
                st.setStatus("the TEMPO pane needs a wider window for this track count");
            }
            return true;
        },
        .PageUp => {
            st.seq_pos -|= 16;
            return true;
        },
        .PageDown => {
            st.seq_pos = @min(st.seq_pos + 16, rows - 1);
            return true;
        },
        .Home => {
            st.seq_pos = 0;
            return true;
        },
        .End => {
            st.seq_pos = rows - 1;
            return true;
        },
        else => {},
    }

    // SHIFT+ENTER PUTS THE WHOLE ROW ON THE GRID (m64, s74) — and it is
    // SID-Wizard's own key, plural and all: *"ENTER (+Sh.) Go to
    // pattern(s) in pos"*. Plain ENTER opens the one under the cursor;
    // this one opens what the ROW plays, which is the combination the
    // tune actually sounds at that position.
    if (k.type == .Enter and k.shift and (k.event == .Press or k.event == .Repeat))
        return seqShowRow(st, sm);

    // ---- the edit keys -------------------------------------------------
    const ek: seqedit.Key = switch (k.type) {
        .Enter => .enter,
        // the IT face's own pair, one screen over (s71): INS and
        // SHIFT+BKSP are `n` — another one of this entry
        .Insert => .insert,
        .Backspace => if (k.shift) .insert else .delete,
        .Delete => .delete,
        // Shift+arrows NUDGE, the form kit's convention: +-1 sideways,
        // +-10 vertically, on whatever number the entry carries
        .ShiftLeft => .{ .adjust = -1 },
        .ShiftRight => .{ .adjust = 1 },
        .ShiftUp => .{ .adjust = 10 },
        .ShiftDown => .{ .adjust = -10 },
        .Char => blk: {
            if (k.sequence.len != 1) return false;
            const ch = k.sequence[0];
            // legacy terminals send the capital, kitty the base key
            // plus a shift flag — take both (the IT face's own pair)
            if (ch == 'n' or ch == 'N')
                break :blk if (ch == 'N' or k.shift) .insert_new else .insert;
            break :blk .{ .char = ch };
        },
        else => return false,
    };

    const sub = @min(st.sub_view, subs -| 1);
    const seq = swmsongview.seqOf(sm, sub, st.seq_track) orelse return false;
    const ctx = swmsongview.ctxFor(sm, sub, st.seq_track);

    // ENTER KEEPS ITS VERB WHERE THE CELL NAMES SOMETHING — a phrase to
    // show on the grid, a jump to follow — and opens THE KIND PICKER
    // where it named nothing (m64's ruling, s72). It is the pattern
    // grid's own law: ENTER opens what the cell names, and the list of
    // what it could be where it names none.
    if (ek == .enter and seqPickerWanted(seq, st.seq_pos)) {
        seqPickOpen(st, seq);
        return true;
    }

    return seqRun(sess, st, sm, rows, seqedit.key(seq, st.seq_pos, ctx, ek), ek);
}

/// Apply one reducer verdict on the SWM song face. Shared by the keys
/// and by the picker, so a picked kind and its letter are one road.
fn seqRun(
    sess: *Session,
    st: *hud.State,
    sm: *const swmod.SwModule,
    rows: usize,
    act: seqedit.Action,
    ek: seqedit.Key,
) bool {
    switch (act) {
        .pass => return false,
        // a refused verb says WHY — a key that silently does nothing
        // reads as "the tracker cannot do this"
        .refuse => |msg| st.setStatus(msg),
        .show_pattern => |p| {
            const idx: usize = p - 1; // the reducer maps $00 to 1
            if (idx < sm.patterns.len and st.seq_track < swmod.MAX_TRACKS) {
                st.swm_ptns[st.seq_track] = idx;
                st.follow = false;
                st.cursor_row = 0;
                st.pattern_idx = idx;
                syncPattern(st);
                st.setPage(.pattern);
            }
        },
        .goto_row => |r| st.seq_pos = @min(r, rows -| 1),
        // ENTER on a `U##`: follow it, exactly as the transport does —
        // and through the one road, so what F5 would start moves with
        // the face (s77).
        .goto_subtune => |s2| swmSelectSubtune(sess, st, s2),
        .set, .insert, .insert_after, .delete => applySeqEdit(sess, st, act, ek),
    }
    return true;
}

/// **[+ SUBTUNE]** — the SWM song face's create verb (ENTER on the
/// button, `N` anywhere on the selector line). A subtune IS a set of
/// orderlists, so this is the one thing the SW order editor could not
/// do: SID-Wizard never needs the verb (all `maxsubtuneamount` of its
/// subtunes exist from load and `selsubt` only selects), and DUET sized
/// its tables the same way — so the whole gesture is `addSubtune`
/// moving a LENGTH. No allocation, no pointer move, **no device stop**:
/// the orderlists and the funktempo pair are written before the count
/// that reaches them, exactly as `setSeq` publishes an edited list.
///
/// Not undoable, and deliberately: DUET's other structural table verbs
/// (`+I##`, the rack's COPY) are not either, and an empty subtune costs
/// a file nothing but its `$FE`s.
/// The shown subtune's funktempo pair — the TEMPO field's read half.
fn pairOf(sess: *const Session, st: *const hud.State) [2]u8 {
    const sm = sess.sw_module orelse return swmod.DEF_SUBTEMPO;
    if (sm.subtune_tempos.len == 0) return swmod.DEF_SUBTEMPO;
    return sm.subtune_tempos[@min(st.sub_view, sm.subtune_tempos.len - 1)];
}

/// Step the cursor into THE TEMPO PANE (s80) — RIGHT off the last
/// track, or the zone jump. The caller checked `tempo_pane_fits`.
fn enterTempoPane(sess: *Session, st: *hud.State) void {
    const sm = sess.sw_module orelse return;
    st.seq_on_tempo = true;
    st.seq_on_subtune = false;
    st.seq_sub_stop = .pick;
    st.tempo_ed.on_sel = false;
    const v = tempoedit.view(sm.tempo_table, st.tempo_ed.prog);
    st.tempo_ed.row = @min(st.tempo_ed.row, v.rows.len);
}

fn leaveTempoPane(st: *hud.State) void {
    st.seq_on_tempo = false;
    st.tempo_ed.on_sel = false;
}

/// THE TEMPO PANE's keys (s80): rows + a selector line, the chord
/// face's model one page over — UP from row 0 climbs onto
/// `TEMPO ◀ nn ▶`, LEFT walks back to the matrix (the pane is one
/// column wide), the edit keys route through tempoedit (the reducer
/// owns the key model) and land in tempoApply — the surgery, the
/// record, the receipt, the player's re-arm.
fn swmTempoNav(sess: *Session, st: *hud.State, k: anytype) bool {
    const sm = sess.sw_module orelse return false;
    const v = tempoedit.view(sm.tempo_table, st.tempo_ed.prog);
    const n = v.rows.len;
    if (st.tempo_ed.on_sel) switch (k.type) {
        // the selector PICKS with plain arrows (the chord selector's
        // own move — up here LEFT cannot mean "leave", picking needs
        // it) and with SHIFT for the s46 muscle-memory pair
        .Left, .ShiftLeft => return tempoApply(sess, st, .{ .select = -1 }),
        .Right, .ShiftRight => return tempoApply(sess, st, .{ .select = 1 }),
        .Down => {
            st.tempo_ed.on_sel = false;
            return true;
        },
        .Up => return true, // the top is the top
        .Escape => {
            leaveTempoPane(st);
            return true;
        },
        else => return false,
    };
    switch (k.type) {
        .Up => {
            if (st.tempo_ed.row == 0)
                st.tempo_ed.on_sel = true
            else
                st.tempo_ed.row -= 1;
            return true;
        },
        .Down => {
            if (st.tempo_ed.row < n) st.tempo_ed.row += 1; // n = the append slot
            return true;
        },
        .Left, .Escape => {
            leaveTempoPane(st);
            return true;
        },
        .Right => return true, // the rail
        .PageUp => {
            st.tempo_ed.row -|= 8;
            return true;
        },
        .PageDown => {
            st.tempo_ed.row = @min(st.tempo_ed.row + 8, n);
            return true;
        },
        .Home => {
            st.tempo_ed.row = 0;
            return true;
        },
        .End => {
            st.tempo_ed.row = n;
            return true;
        },
        .ShiftLeft => return tempoApply(sess, st, .{ .adjust = -1 }),
        .ShiftRight => return tempoApply(sess, st, .{ .adjust = 1 }),
        .ShiftUp => return tempoApply(sess, st, .{ .adjust = 10 }),
        .ShiftDown => return tempoApply(sess, st, .{ .adjust = -10 }),
        .Enter => {
            if (k.event == .Press or k.event == .Repeat)
                return tempoApply(sess, st, .enter);
            return true;
        },
        // INS / SH+BKSP push a default-1 row in ABOVE (m64's third
        // notes — the pair every other table answers); plain BKSP and
        // DEL drop the row
        .Insert => return tempoApply(sess, st, .insert),
        .Backspace => return tempoApply(sess, st, if (k.shift) .insert else .delete),
        .Delete => return tempoApply(sess, st, .delete),
        .Char => {
            if (k.sequence.len != 1) return false;
            return tempoApply(sess, st, .{ .char = k.sequence[0] });
        },
        else => return false,
    }
}

/// Apply one tempoedit verdict — chordApply's exact shape: the whole
/// packed table both ways in the `.swm_tempo` scope, published through
/// the capacity contract, and the PLAYER told to re-arm its snapshot
/// (the chords road never needed that half: the chips re-read their
/// slice per call, the tempo table is copied at setSubtune).
fn tempoApply(sess: *Session, st: *hud.State, k: tempoedit.Key) bool {
    const sm = sess.sw_module orelse return false;
    var out: [swmod.TEMPO_CAP]u8 = undefined;
    const table = sm.tempo_table;
    switch (tempoedit.key(table, &st.tempo_ed, k, swmod.tempoBudget(sm.chips()), &out)) {
        .pass => return false,
        .refuse => |why| st.setStatusImportant(why),
        .selected => |p| {
            st.tempo_ed.prog = p;
            const tv = tempoedit.view(table, p);
            st.tempo_ed.row = @min(st.tempo_ed.row, tv.rows.len);
            var buf: [96]u8 = undefined;
            // hex program numbers both sides — the same number the
            // $12/$15 operands type
            st.setStatus((if (tv.exists)
                std.fmt.bufPrint(&buf, "TEMPO PROG {X:0>2}/{X:0>2}: {d} row(s) - FX $12/$15 launch it", .{
                    p, tempoedit.MAX_PROG, tv.rows.len,
                })
            else
                std.fmt.bufPrint(&buf, "TEMPO PROG {X:0>2}/{X:0>2}: empty - typing makes it real", .{
                    p, tempoedit.MAX_PROG,
                })) catch "TEMPO PROG");
        },
        .set => |s| {
            // AN EDIT THAT MOVED NO BYTES RECORDS NOTHING (the s50
            // keep rule): DEL on an embedded empty program rebuilds
            // the same table — its $80 placeholder holds the
            // numbering — so the receipt teaches instead
            if (std.mem.eql(u8, s.bytes, table)) {
                st.setStatus("an empty program holds the numbering for the ones after it - DEL the last program first");
                st.tempo_ed.row = s.row;
                return true;
            }
            // 256, not TEMPO_CAP: a foreign table can be longer, and
            // its `before` must ride the record whole
            var before_buf: [256]u8 = undefined;
            @memcpy(before_buf[0..table.len], table);
            const before = before_buf[0..table.len];
            if (!sm.setTempoTable(s.bytes)) {
                st.setStatusImportant("TEMPO: this module's table is read-only (foreign shape)");
                return true;
            }
            sess.swm_dirty = true;
            if (sess.sw_player) |p| p.tempo_progs_dirty.store(true, .release);
            sess.undo.push(
                .swm_tempo,
                .tempo_all,
                .{ .blob = before },
                .{ .blob = s.bytes },
                undoRun(st),
            );
            st.dirty = true;
            st.tempo_ed.row = s.row;
        },
    }
    return true;
}

/// Write the shown subtune's funktempo pair — the TEMPO field's edit
/// half. A nudge that moved nothing records nothing (the s50 keep
/// rule's other face), and the player re-arms the PAIR half only.
fn tempoPairApply(sess: *Session, st: *hud.State, pair: [2]u8) void {
    const sm = sess.sw_module orelse return;
    if (sm.subtune_tempos.len == 0) return;
    const sub = @min(st.sub_view, sm.subtune_tempos.len - 1);
    const before = sm.subtune_tempos[sub];
    if (before[0] == pair[0] and before[1] == pair[1]) return;
    if (!sm.setSubtuneTempo(sub, pair)) return;
    sess.swm_dirty = true;
    if (sess.sw_player) |p| p.tempo_pair_dirty.store(true, .release);
    sess.undo.push(
        .swm_tempo,
        .{ .tempo_pair = @intCast(sub) },
        .{ .blob = &before },
        .{ .blob = &pair },
        undoRun(st),
    );
    st.dirty = true;
    var buf: [64]u8 = undefined;
    var pb: [16]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&buf, "SUBTUNE {d} {s}{s}", .{
        sub + 1,
        tempoedit.pairText(pair, &pb),
        if (tempoedit.pairIsFunk(pair)) " - rows alternate the two" else "",
    }) catch "TEMPO");
}

fn swmAddSubtune(sess: *Session, st: *hud.State) void {
    var buf: [120]u8 = undefined;
    const sm = sess.sw_module orelse return;
    const made = sm.addSubtune() orelse {
        // THE REFUSAL NAMES THE CAP AND WHOSE IT IS — a 3SID tune with
        // two subtunes is a file SID-Wizard could not open.
        st.setStatus(if (sm.subtuneCap() <= 1)
            std.fmt.bufPrint(&buf, "a {s} holds ONE subtune - SID-Wizard's own cap for {d} SIDs", .{
                sm.layout.ext, sm.chips(),
            }) catch "this format holds one subtune"
        else
            std.fmt.bufPrint(&buf, "{d} subtunes is all a {s} holds - SID-Wizard's own cap", .{
                sm.subtuneCap(), sm.layout.ext,
            }) catch "this format holds no more subtunes");
        return;
    };

    // ... and land ON it: the selector now reads the number this made,
    // the matrix under it is the new set of orderlists, and F5 starts
    // there (the pick is the transport's source of truth since s77).
    st.seq_pos = 0;
    st.seq_track = @min(st.seq_track, sm.tracks() -| 1);
    swmSelectSubtune(sess, st, made);
    sess.swm_dirty = true;
    st.dirty = true;

    // WHICH PHRASES IT OPENED ON, because that is the one fact the
    // screen does not yet show (the cursor is still up on the button)
    // — and on a module whose whole table is spoken for, why there are
    // none.
    var pb: [64]u8 = undefined;
    var n: usize = 0;
    for (0..sm.tracks()) |t| {
        const seq = swmsongview.seqOf(sm, made, t) orelse continue;
        if (seq.len == 0 or seq[0] == 0 or seq[0] > 0x7F) continue;
        n += (std.fmt.bufPrint(pb[n..], "{s}{X:0>2}", .{
            @as([]const u8, if (n == 0) "" else " "),
            seq[0],
        }) catch "").len;
    }
    st.setStatus(if (n == 0)
        std.fmt.bufPrint(&buf, "SUBTUNE {d} of {d} created - every phrase is taken: each track opens on its END", .{
            made + 1, sm.subtuneCap(),
        }) catch "subtune created"
    else
        std.fmt.bufPrint(&buf, "SUBTUNE {d} of {d} created - phrases {s}, one per track", .{
            made + 1, sm.subtuneCap(), pb[0..n],
        }) catch "subtune created");
}

/// SHIFT+ENTER on the SWM matrix: show **every phrase this row plays**,
/// one per track, and land in the grid. A track whose row holds a seq-FX,
/// a section mark or a terminator keeps the phrase it was showing —
/// those name no phrase, and blanking a column because its neighbour
/// moved would lose work you can see.
fn seqShowRow(st: *hud.State, sm: *const swmod.SwModule) bool {
    const sub = @min(st.sub_view, sm.subtuneCount() -| 1);
    const moved = seqRowToPtns(st, sm, sub, st.seq_pos);
    if (moved == 0) {
        st.setStatus("no phrase on this row - ENTER opens the one under the cursor");
        return true;
    }
    if (st.seq_track < swmod.MAX_TRACKS) st.pattern_idx = st.swm_ptns[st.seq_track];
    st.follow = false; // browsing: the screen is yours, not the transport's
    st.cursor_row = 0;
    syncPattern(st);
    st.setPage(.pattern);
    var buf: [80]u8 = undefined;
    st.setStatus(swComboText(st, "on the grid:", &buf));
    return true;
}

/// **One orderlist ROW onto the columns** — one phrase per track,
/// whatever that row names. Returns how many columns moved; a track
/// whose row holds a seq-FX, a section mark or a terminator keeps the
/// phrase it was showing, because those name no phrase and blanking a
/// column because its neighbour moved would lose work you can see.
///
/// Two callers, and the reason they are one function: SHIFT+ENTER
/// (a row you pointed at) and a SUBTUNE CHANGE (row 00 of the one you
/// just picked, s77) mean the same thing to the grid.
fn seqRowToPtns(st: *hud.State, sm: *const swmod.SwModule, sub: usize, pos: usize) usize {
    var moved: usize = 0;
    for (0..@min(sm.tracks(), swmod.MAX_TRACKS)) |t| {
        const seq = swmsongview.seqOf(sm, sub, t) orelse continue;
        const s = seqedit.entryAt(seq, pos) orelse continue;
        const p = switch (s.entry) {
            .pattern => |v| v,
            else => continue,
        };
        const idx: usize = @as(usize, @max(p, 1)) - 1;
        if (idx >= sm.patterns.len) continue;
        st.swm_ptns[t] = idx;
        moved += 1;
    }
    return moved;
}

/// **PICK A SUBTUNE** — the one road, because since s77 the selector is
/// not a view knob but the SOURCE OF TRUTH for playback (m64: *"F5
/// always considers the CURRENT subtune"*). Three things move together
/// and none of them may drift from the others:
///
///   1. `st.sub_view` — the matrix on screen, and the cursor with it.
///   2. `sess.subtune` + the live `SwPlayer.subtune` — where the NEXT
///      reset starts. The player reads that field only inside
///      `setSubtune`, which runs on the reset drain, and every
///      `reset_request` is a release-store — so writing it here is
///      published by whatever start comes next (the `pattern_req`
///      idiom, one field wide). Nothing restarts a RUNNING transport:
///      picking is still browsing, F5 is still the verb.
///   3. THE GRID — the columns show row 00 of the subtune you picked,
///      so the pattern view follows the arrangement you are looking at.
fn swmSelectSubtune(sess: *Session, st: *hud.State, sub: usize) void {
    const sm = sess.sw_module orelse return;
    const n = @min(sub, sm.subtuneCount() -| 1);
    st.sub_view = n;
    sess.subtune = @intCast(@min(n, 0xFF));
    if (sess.sw_player) |p| p.subtune = @intCast(@min(n, 0x7F));
    st.seq_pos = @min(st.seq_pos, swmsongview.rowCount(sm, n) -| 1);
    // ... and the grid follows the pick. Only while the transport is
    // NOT driving the columns itself — under ^F a running song owns
    // them, and writing here would be overwritten a frame later anyway.
    if (!(st.playing and st.follow)) {
        if (seqRowToPtns(st, sm, n, 0) > 0) {
            if (st.seq_track < swmod.MAX_TRACKS) st.pattern_idx = st.swm_ptns[st.seq_track];
            st.cursor_row = 0;
            syncPattern(st);
        }
    }
}

/// Does ENTER have nothing else to do on this cell? A phrase names a
/// phrase and a jump names a row or a subtune; everything else — the
/// seq-FX, the rule, the END, and a cell past the track's end — named
/// nothing, so ENTER lists what the row could be instead.
fn seqPickerWanted(seq: []const u8, pos: usize) bool {
    const s = seqedit.entryAt(seq, pos) orelse return true;
    return switch (s.entry) {
        .pattern, .jump => false,
        else => true,
    };
}

/// Open the picker on the cursor's cell, with the scope the terminator
/// law leaves it: the row that ENDS a track may only be an END or a
/// JUMP, so that is all the list offers there.
fn seqPickOpen(st: *hud.State, seq: []const u8) void {
    // ... and past the track's end the pick lands on the END row, so
    // the title names THAT row rather than the one the cursor is on
    const n = swmod.seqLen(seq);
    const past = st.seq_pos >= n and n > 0;
    st.seq_pick = .{
        // past the end the pick ADDS a row at the track's end, so the
        // list is the body's — the terminators belong to the row that
        // already is one
        .scope = if (seqedit.atEnd(seq, st.seq_pos)) .terminal else .body,
        .row = if (past) n - 1 else st.seq_pos,
        .past = past,
    };
    st.seq_popup = true;
}

/// `^P` on the SWM song face — the picker from ANY cell, including the
/// phrases and jumps where ENTER keeps its own verb. Snaps a cursor
/// standing past this track's end onto the end first, exactly as an
/// edit key does, so the list it opens is a list about a real row.
fn seqPickHere(st: *hud.State) void {
    if (st.seq_on_subtune) {
        st.setStatus("the SUBTUNE selector - DOWN into the matrix, then ^P lists the row's kinds");
        return;
    }
    const sm = st.swm orelse return;
    const sub = @min(st.sub_view, sm.subtuneCount() -| 1);
    const seq = swmsongview.seqOf(sm, sub, st.seq_track) orelse return;
    const n = swmod.seqLen(seq);
    if (n == 0) return;
    if (st.seq_pos >= n) st.seq_pos = n - 1;
    seqPickOpen(st, seq);
}

/// The picker's own keys while it is up. Modal, like every picker in
/// DUET: it takes the whole keyboard, which is what lets it spend bare
/// letters on a filter while the matrix underneath keeps its own.
fn seqPickKey(sess: *Session, st: *hud.State, k: anytype) bool {
    if (!st.seq_popup) return false;
    if (k.event != .Press and k.event != .Repeat) return true;
    switch (k.type) {
        .Escape => st.seq_popup = false,
        .Up => st.seq_pick.move(8, -1),
        .Down => st.seq_pick.move(8, 1),
        .PageUp => st.seq_pick.move(8, -8),
        .PageDown => st.seq_pick.move(8, 8),
        .Home => st.seq_pick.move(8, -999),
        .End => st.seq_pick.move(8, 999),
        .Backspace => st.seq_pick.backspace(),
        .Enter => {
            const sel = st.seq_pick.selected() orelse return true;
            st.seq_popup = false;
            seqPlaceKind(sess, st, sel.kind);
        },
        .Char => if (k.sequence.len == 1) st.seq_pick.type_(k.sequence[0]),
        else => {},
    }
    return true;
}

/// Run one picked kind — through the reducer, exactly as its letter
/// does. The picker is a second road to the same verb, never a second
/// implementation.
fn seqPlaceKind(sess: *Session, st: *hud.State, kd: seqedit.Kind) void {
    const sm = st.swm orelse return;
    const sub = @min(st.sub_view, sm.subtuneCount() -| 1);
    const seq = swmsongview.seqOf(sm, sub, st.seq_track) orelse return;
    const ctx = swmsongview.ctxFor(sm, sub, st.seq_track);
    const key: seqedit.Key = .{ .kind = kd };
    _ = seqRun(
        sess,
        st,
        sm,
        swmsongview.rowCount(sm, sub),
        seqedit.key(seq, st.seq_pos, ctx, key),
        key,
    );
}

/// Every column's shown phrase clamped to the table — after an undone
/// CREATE (IV.2) a column may stand on a phrase that no longer exists.
fn clampSwmPtns(st: *hud.State, sm: *const swmod.SwModule) void {
    for (&st.swm_ptns) |*p| {
        if (p.* >= sm.patterns.len) p.* = sm.patterns.len -| 1;
    }
}

/// Land one sequence edit: encode the entry, run the surgery (ONE op —
/// insert is "replace nothing", delete is "replace with nothing"),
/// publish through setSeq, and record the WHOLE list both ways in the
/// `.swm_seq{sub,trk}` scope. The blob is the patch because an entry is
/// one OR two bytes and every structural edit relocates jump operands —
/// there is no smaller record that could restore what an insert moved.
/// No device stop anywhere: the sequence buffer never moves, and the
/// transport re-reads and bounds-checks every byte it walks.
fn applySeqEdit(sess: *Session, st: *hud.State, act: seqedit.Action, ek: seqedit.Key) void {
    const sm = sess.sw_module orelse return;
    const sub = @min(st.sub_view, sm.subtuneCount() -| 1);
    const seq_idx = sub * sm.tracks() + st.seq_track;
    if (seq_idx >= sm.sequences.len) return;
    const seq = sm.sequences[seq_idx];

    // WHICH ROW THE EDIT LANDS ON. Normally the cursor's — but past
    // this track's end the cursor stands on nothing (the matrix is
    // ragged), and the reducer has already decided the verb belongs to
    // the row that ENDS the track. Resolve there and take the cursor
    // with it: an edit you cannot see is an edit you cannot trust.
    const n_entries = swmod.seqLen(seq);
    // ... and whether that row is the one that ENDS the track, captured
    // BEFORE the edit because the receipt has to say which of the three
    // inserts this was
    var row = st.seq_pos;
    var cursor_to: ?usize = null;
    if (row >= n_entries and n_entries > 0) {
        row = n_entries - 1;
        cursor_to = row;
    }
    const was_end = seqedit.atEnd(seq, row);

    var enc: [2]u8 = undefined;
    var at: usize = undefined;
    var old_len: usize = 0;
    var new_bytes: []const u8 = &.{};
    switch (act) {
        .set => |e| {
            const s = seqedit.entryAt(seq, row) orelse return;
            at = s.at;
            old_len = s.len;
            new_bytes = swmod.encodeEntry(e, &enc);
        },
        .insert => |e| {
            const s = seqedit.entryAt(seq, row) orelse return;
            at = s.at;
            new_bytes = swmod.encodeEntry(e, &enc);
        },
        .insert_after => |e| {
            const s = seqedit.entryAt(seq, row) orelse return;
            at = s.at + @min(s.len, seq.len - s.at);
            new_bytes = swmod.encodeEntry(e, &enc);
            cursor_to = row + 1;
        },
        .delete => {
            const s = seqedit.entryAt(seq, row) orelse return;
            at = s.at;
            old_len = s.len;
        },
        else => return,
    }
    // a write that changes nothing records nothing (the IT face's rule)
    if (old_len == new_bytes.len and at + old_len <= seq.len and
        std.mem.eql(u8, seq[at..][0..old_len], new_bytes)) return;

    var before_buf: [swmod.SEQ_CAP]u8 = undefined;
    @memcpy(before_buf[0..seq.len], seq);
    const before = before_buf[0..seq.len];

    var out: [swmod.SEQ_CAP]u8 = undefined;
    const edited = swmod.seqReplace(seq, at, old_len, new_bytes, &out) orelse {
        st.setStatus("sequence full (126 bytes - SID-Wizard's own limit)");
        return;
    };
    if (!sm.setSeq(seq_idx, edited)) return;

    sess.undo.push(
        .{ .swm_seq = .{ .sub = @intCast(sub), .trk = @intCast(st.seq_track) } },
        .seq_all,
        .{ .blob = before },
        .{ .blob = edited },
        undoRun(st),
    );
    sess.swm_dirty = true;
    st.dirty = true;
    if (cursor_to) |p| st.seq_pos = p;

    // EVERY INSERT REPORTS WHAT IT DID, and they are three different
    // things: 'n' repeats this entry, 'N' places the phrase nothing
    // uses, and a kind placed on the row that ENDS the track goes ABOVE
    // it (the terminator law, s72) — which is the one a receipt has to
    // say out loud, because the row the cursor stands on is not the row
    // that changed meaning.
    switch (act) {
        .insert, .insert_after => |e| {
            var g: [4]u8 = undefined;
            var buf: [80]u8 = undefined;
            const why: []const u8 = switch (ek) {
                .insert => if (was_end) " added above the track's end" else " again",
                .insert_new => " placed (it was unused)",
                else => " added above the track's end",
            };
            // the row is an ADDRESS and the matrix draws it in HEX
            // (s48) — this receipt had been answering in decimal, so
            // "row 060" named the row the screen calls 3C
            st.setStatus(std.fmt.bufPrint(&buf, "row {X:0>2}: {s}{s}", .{
                st.seq_pos,
                swmod.entryText(swmod.displayEntry(edited, e), &g),
                why,
            }) catch "");
        },
        else => {},
    }
}

/// Instrument-screen list cursor (jam keys are handled before dispatch —
/// but only while the rack has entries; an empty rack lets every key
/// through, so 'i'/'o' work and ENTER hits the LOAD button here).
fn insNav(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    k: anytype,
    dlg: *filedialog.FileDialog,
    cfg: *configm.Config,
) bool {
    // the rack has a VIRTUAL LAST SLOT (index == total): the button
    // row — LEFT/RIGHT pick LOAD or NEW, ENTER fires it, and the jam
    // piano yields all keys there so 'i'/'o' work too
    // M27: "the end" is the END OF THE SECTION on screen, not of the
    // whole concatenated index space.
    const total = st.rackEnd();
    if (st.ins_sel >= total) {
        switch (k.type) {
            .Left => {
                st.rack_btn -|= 1;
                return true;
            },
            .Right => {
                st.rack_btn = @min(st.rack_btn + 1, @as(u8, @intCast(st.rackBtnCount() - 1)));
                return true;
            },
            .Enter => {
                // the SAME list the draw uses (s42): which buttons
                // exist is the file mode's business, and an index
                // switch here would drift the moment it changes
                var bbuf: [hud.State.MAX_RACK_BTNS]hud.State.RackBtn = undefined;
                const btns = st.rackButtons(&bbuf);
                switch (btns[@min(st.rack_btn, btns.len - 1)]) {
                    .import => dlg.openFor(.import, st.fileMode(), cfg),
                    .iti => itiSeedOpen(st),
                    .expand => rackExpandVerb(st),
                    .shrink => rackShrinkVerb(st),
                }
                return true;
            },
            else => {},
        }
    }
    // COPY and DELETE act on the HIGHLIGHTED instrument (m64: walking
    // down to a button row could only ever copy the LAST one) — two
    // keys the rack's piano does not want
    if (k.type == .CtrlChar and k.sequence.len == 1 and k.sequence[0] == 'd') {
        if (st.itiSelIdx() != null)
            itiDuplicate(allocator, sess, st, engine, rig, sid_ok, audio_ok)
        else if (st.smpSelIdx() != null)
            smpDuplicate(allocator, sess, st, engine, rig, sid_ok, audio_ok)
        else
            swiAddInstrument(allocator, sess, st, engine, rig, sid_ok, audio_ok, .{ .clone = st.ins_sel });
        return true;
    }
    if (k.type == .Backspace or k.type == .Delete) {
        if (st.ins_sel >= total) return true; // the button row owns no instrument
        // M27, m64's two verbs. **BKSP = CLEAR**: the slot goes back to
        // blank and stays exactly where it is, so no other number moves
        // and nothing in the song is touched. **DEL = CLEAR+NOTES**,
        // which also wipes every cell that used it — note, volume and
        // effect together ("makes our tracker more powerful than
        // others"). Two adjacent keys for the mild and the thorough
        // reading of one gesture; the buttons in the detail pane are
        // VIII.3b's half. Both carry the same undo record, so the II.3
        // press-twice gate stays gone.
        rackClearVerb(allocator, sess, st, engine, rig, sid_ok, audio_ok, k.type == .Delete);
        return true;
    }
    // ... and every editable entry opens ITS editor to the right
    // (session 15 for S##/W##, session 16 for P##, I.2b for I##). No
    // mode: the cursor moves there, the piano stays behind on the rack.
    if (k.type == .Right or k.type == .Enter) {
        if (st.swiSel()) |inst| {
            st.ins_focus = .editor;
            st.swi_ed.cur = .{};
            st.swi_ed.scroll = 0;
            swiedit.refocus(&st.swi_ed, inst);
            return true;
        }
        if (st.smpSel()) |smp| {
            st.ins_focus = .editor;
            st.smp_ed.cur = .{};
            smpedit.refocus(&st.smp_ed, smp);
            return true;
        }
        if (st.itiSel()) |inst| {
            // the sub-page is STICKY on purpose: which page you were on
            // is the thing worth remembering across instruments
            st.ins_focus = .editor;
            insedit.refocus(&st.iti_ed, inst);
            return true;
        }
        // XIII.b — a D## opens its faces the same way, and the FACE is
        // sticky for the same reason the I##'s sub-page is
        if (dustTarget(sess, st)) |patch| {
            st.ins_focus = .editor;
            dustedit.refocus(&st.dust_ed, patch);
            return true;
        }
        // XIV — a K## opens DUSK's faces (the same chain: a new editor
        // that is not in it is handed back to the list forever — s83)
        if (duskTarget(sess, st)) |patch| {
            st.ins_focus = .editor;
            duskedit.refocus(&st.dusk_ed, patch);
            return true;
        }
    }
    // M27: every walk is INSIDE the section on screen — its first slot
    // to its virtual button row.
    const start = st.rackStart();
    switch (k.type) {
        .Up => st.ins_sel = if (st.ins_sel > start) st.ins_sel - 1 else start,
        .Down => {
            if (st.ins_sel < total) st.ins_sel += 1; // total = the button
        },
        .PageUp => st.ins_sel = if (st.ins_sel >= start + 16) st.ins_sel - 16 else start,
        .PageDown => st.ins_sel = @min(st.ins_sel + 16, total),
        .Home => st.ins_sel = start,
        .End => st.ins_sel = total,
        else => return false,
    }
    return true;
}

/// M27's [EXPAND]/[SHRINK], as the VIII refinements left them (m64):
/// *"usually one starts with 0 instruments and then adds a few ... the
/// only button below the list is an EXPAND +20 button. It will grow the
/// visible list by 32 at a time. So we never show 255 entries and have a
/// HUGE list."*
///
/// The step ROUNDS UP to the next multiple of `RACK_EXTENT_STEP` rather
/// than adding one to wherever the content had pushed the extent, so the
/// list always ends on a round address — after a SHRINK to `0B`, one
/// press gives `1F` and not `2B`, and the hex column reads like a ruler.
fn rackExpandVerb(st: *hud.State) void {
    const sec = st.rackSec();
    const slots = st.secSlots(sec);
    var buf: [120]u8 = undefined;
    if (!st.canExpand(sec)) {
        // a chip at its rail still answers, with the number that says
        // why there is nothing left to do
        st.setStatus(std.fmt.bufPrint(&buf, "EXPAND: {s} already shows all {X:0>2} slots it has", .{
            hud.secTag(sec), slots,
        }) catch "");
        return;
    }
    // WAS the cursor on the button? Asked BEFORE the extent moves: the
    // list is about to grow past where it is standing, and afterwards
    // the same test would answer no (s53's lesson in miniature — an
    // offset measured against a base that just moved)
    const on_button = st.ins_sel >= st.rackEnd();
    st.rack_extent[@intFromEnum(sec)] = st.expandedExtent(sec);
    rackExtentReceipt(st, sec, "EXPANDED", on_button);
}

/// ... and back to the size of the song. SHRINK cannot hide anything —
/// `secShown` floors the extent at the content plus one ready slot — so
/// the verb is safe by construction and the receipt names both numbers.
fn rackShrinkVerb(st: *hud.State) void {
    const sec = st.rackSec();
    if (!st.canShrink(sec)) {
        var buf: [120]u8 = undefined;
        st.setStatus(std.fmt.bufPrint(&buf, "SHRINK: {s} is already the size of the song - {X:0>2} in use plus one ready slot", .{
            hud.secTag(sec), st.secUsed(sec),
        }) catch "");
        return;
    }
    const on_button = st.ins_sel >= st.rackEnd();
    st.rack_extent[@intFromEnum(sec)] = 0; // the floor does the rest
    rackExtentReceipt(st, sec, "SHRUNK", on_button);
}

/// Both verbs say the same three numbers, and both leave the cursor ON
/// the button: the list growing out from under you would swallow the
/// next press, and pressing this one twice is the whole point. A SHRINK
/// that pulled the list out from under a cursor standing past the new
/// end brings it back to the button too.
fn rackExtentReceipt(st: *hud.State, sec: hud.RackSec, verb: []const u8, on_button: bool) void {
    if (on_button or st.ins_sel > st.rackEnd()) st.ins_sel = st.rackEnd();
    var buf: [120]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&buf, "{s}: {s} shows {X:0>2} of {X:0>2} slots ({X:0>2} in use)", .{
        verb, hud.secTag(sec), st.secShown(sec), st.secSlots(sec), st.secUsed(sec),
    }) catch "");
}


/// WHICH PAGE THE RACK JUST TURNED TO, and how full it is. Every arrival
/// says it — the cycle's steps and the way back IN from the pattern grid
/// alike (s53), because the status line outlives the keypress and a
/// receipt for the section you LEFT reads as the page having not moved.
fn rackSecReceipt(st: *hud.State, sec: hud.RackSec) void {
    var buf: [64]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&buf, "{s} - {X:0>2} of {X:0>2} slots in use", .{
        switch (sec) {
            .iti => "I## IT INSTRUMENTS",
            .smp => "P## IT SAMPLES",
            .pool => "S## SID POOL",
            .bank => "W## SWM BANK",
            .dust => "D## DUST PATCHES",
            .dusk => "K## DUSK PATCHES",
        },
        st.secUsed(sec),
        st.secShown(sec),
    }) catch "");
}

/// M27: TAB on the rack CYCLES THE SECTIONS — I## / P## / S## / W## —
/// and walks off the last one back to the pattern grid, so the key is
/// one continuous loop and VII.3's *"TAB will just go right there"*
/// still holds from the end. SHIFT+TAB runs it backwards, which makes
/// the pattern grid one press away from the FIRST section too. In a
/// session with one section (an `.swm`: only W##) both behave exactly
/// as they did before this block.
fn rackSectionStep(st: *hud.State, dir: i8) bool {
    const cur = st.rackSec();
    st.sec_sel[@intFromEnum(cur)] = @intCast(@min(st.ins_sel -| st.rackStart(), 0xFFFF));
    var i: i32 = @intCast(@intFromEnum(cur));
    var steps: usize = 0;
    while (steps < hud.RACK_SECS) : (steps += 1) {
        i += dir;
        if (i < 0 or i >= @as(i32, hud.RACK_SECS)) return false; // off the end: the pattern grid
        const nxt = hud.RACK_SEC_ORDER[@intCast(i)];
        // SHOWABLE, not merely existing (s53): a section the view would
        // correct away is not a stop — stepping onto it looked like a
        // dead key that still printed a receipt for somewhere else
        if (!st.secShowable(nxt)) continue;
        st.rack_sec = nxt;
        st.ins_focus = .rack;
        st.ins_scroll = 0;
        st.ins_sel = @min(st.secBase(nxt) + st.sec_sel[@intCast(i)], st.rackEnd());
        rackSecReceipt(st, nxt);
        return true;
    }
    return false;
}

/// F4 = IT's instrument list, and DUET's four lists are four sections
/// of one page — so the key ROTATES them (m64, s63: *"it shall rotate
/// through what CURRENTLY TAB is doing, just NOT go back to pattern
/// view"*). That is the ONE difference from the TAB cycle above: where
/// TAB walks off the end into the grid, F4 comes back round to the
/// first section, and a session with a single list (a pure `.swm`: only
/// W##) simply lands on it and stays.
///
/// Coming from ANOTHER page it enters at the cycle's start rather than
/// where the rack was left, for the same reason TAB does (s53's bug 3):
/// a rotate key that resumes mid-cycle can never reach the sections
/// before its resume point.
fn rackRotate(st: *hud.State) void {
    if (rackSectionStep(st, 1)) return;
    // off the end: WRAP. `rackSectionStep` has already parked the
    // cursor's row in `sec_sel`, so re-entering restores each list
    // where its own cursor was.
    const before = st.rackSec();
    st.enterRack(true);
    if (st.rackSec() == before) {
        var buf: [72]u8 = undefined;
        st.setStatus(std.fmt.bufPrint(&buf, "{s} - the only list this session has", .{
            hud.secTag(before),
        }) catch "");
    } else rackSecReceipt(st, st.rackSec());
}

// ---------------------------------------------- THE SWI EDITOR (M10)
//
// The rack names an instrument; the cursor steps INTO it. Everything
// below is the bridge between swiedit's pure reducer and the LIVE
// instrument the audio thread is reading — see swiedit.zig's header
// for why writing into it while the song plays is safe (and authentic:
// SID-Wizard edits under its own IRQ player exactly this way).

/// The mutable instrument the rack cursor names: a pool slot (S##) or
/// an entry in the SWM's own bank (W##).
fn swiTarget(sess: *Session, st: *const hud.State) ?*swinst.SwInstrument {
    const base = st.sidBase();
    if (st.ins_sel < base or st.ins_sel >= st.insCount()) return null;
    const i = st.ins_sel - base;
    if (i < sess.swi_pool.insts.len) return &sess.swi_pool.insts[i];
    const sm = sess.sw_module orelse return null;
    const wi = i - sess.swi_pool.insts.len;
    if (wi >= sm.instruments.len) return null;
    return &sm.instruments[wi];
}

/// Note the edit in the home the instrument belongs to: a pool slot
/// carries its own unsaved flag (^S writes the .swi), a bank entry
/// rides the module's, so the project save rewrites the .swm.
fn swiMarkDirty(sess: *Session, st: *hud.State) void {
    const i = st.ins_sel - st.sidBase();
    if (i < sess.swi_pool.dirty.len) {
        sess.swi_pool.dirty[i] = true;
        return;
    }
    sess.swm_dirty = true;
    st.dirty = true;
}

/// Publish one editor write into the live instrument. A single-byte
/// edit is one store — the audio thread can only ever read the old
/// value or the new one — and only the structural ops republish the
/// whole instrument, where the worst case is one frame of a shifted
/// table (20 ms, and the same thing a C64 does).
fn swiApply(sess: *Session, st: *hud.State, w: swiedit.Write) void {
    const slot = swiTarget(sess, st) orelse return;
    const before = slot.*;
    switch (w.patch) {
        .byte => |b| slot.data[b.off] = b.val,
        .name => slot.name = w.inst.name,
        .whole => slot.* = w.inst,
    }
    // a single byte is a byte; everything else — the name, and the
    // structural table ops whose $FE jump targets and gate-off pointers
    // all moved — rides the whole 137-byte value swiedit already built
    if (undoScope(st)) |scope| {
        if (w.patch == .byte) {
            sess.undo.push(
                scope,
                .{ .ins_byte = w.patch.byte.off },
                .{ .byte = before.data[w.patch.byte.off] },
                .{ .byte = w.patch.byte.val },
                undoRun(st),
            );
        } else {
            sess.undo.push(
                scope,
                .ins_whole,
                .{ .blob = std.mem.asBytes(&before) },
                .{ .blob = std.mem.asBytes(slot) },
                undoRun(st),
            );
        }
    }
    swiMarkDirty(sess, st);
    if (w.restructured) swiedit.refocus(&st.swi_ed, slot);
}

fn swiAct(sess: *Session, st: *hud.State, act: swiedit.Action) bool {
    switch (act) {
        .write => |w| {
            swiApply(sess, st, w);
            return true;
        },
        // the SLOT BUTTONS need the whole session (a graph cycle, a
        // dialog) and OPEN CHORDS the session's chord table —
        // swiEditNav intercepts both before this router; anything that
        // slips through is a no-op
        .slot, .open_chords => return true,
        .refuse => |why| {
            st.setStatusImportant(why);
            return true;
        },
        .pass => return false,
    }
}

/// Shift+SPACE: silence, now. Cuts anything the piano left ringing —
/// an instrument that never gates off has no other way to stop (m64).
/// Terminals speaking the kitty protocol report Shift+SPACE as its own
/// key; a legacy one physically cannot (both are a single 0x20 byte),
/// which is why a legacy terminal's piano notes also gate off on their
/// own timer.
///
/// It kills BOTH engines: the same key over a sample has to stop a
/// looping PCM note, which rings just as forever as a table that never
/// gates off (session 16 — the SID half alone was only half a kill).
fn insKillNotes(
    sess: *Session,
    st: *hud.State,
    rig: *swrig.SidRig,
    player_inst: ?*pl.Player,
    jam_hold: *[96]u64,
) void {
    rig.jam.pushAllOff();
    if (player_inst) |p| p.jamPush(false, pl.JAM_OFF_ALL, 0);
    // ... and every DUST slot (XIII.b): SH+SPACE is this page's "all
    // notes off", and once the rack can JAM a D## the synth is one of
    // the things holding a note
    if (sess.dust) |d| {
        for (&d.slots) |*sl| sl.pushAllOff();
    }
    // ... and every DUSK slot (XIV), the same list
    if (sess.dusk) |d| {
        for (&d.slots) |*sl| sl.pushAllOff();
    }
    @memset(jam_hold, 0);
    st.setStatus("notes off");
}

/// [ NEW ] / [ COPY ]: grow the session's SID instruments by one and
/// drop the cursor on the newcomer. `clone_of` is a RACK index (the
/// last selected SID entry) or null for a blank.
///
/// WHERE it grows is the session's FILE MODE (s41's bank rule, s42's
/// four modes): any session carrying an SWM — [SWM] or [CO] — appends
/// to the module's OWN BANK, the next W##, at the END, so every ins
/// byte already typed keeps meaning what it meant. An SWM pattern's
/// $01-$3E can reach nothing else, and the either/or rule keeps a
/// [CO] session's IT free of SD columns, so an S## there would jam
/// from the rack but never play from any song. Only [DUET] — the duet,
/// whose SD columns index the pool — grows S##; [IT] refuses (an .it
/// cannot hold a SID instrument; the cockpit's SID switches are the
/// road to a duet).
///
/// Both slices are shared with the audio thread and cannot move under
/// it, so both roads run the same device-stopped cycle every load
/// uses — the one place adding a sound costs a moment of silence.
/// WHERE THE NEW INSTRUMENT COMES FROM (s45). The verb changes, the
/// LANDING does not: one file-mode decision, one cap refusal, one
/// device-stopped cycle, one receipt. THE IMPORT joined by adding a
/// case here rather than by growing a second road beside this one —
/// which is what "the same logic as if we had loaded it from disk"
/// has to mean if it is to stay true after the next change.
/// Where an added SID instrument COMES FROM. There used to be a third
/// source — `blank`, SID-Wizard's own default, behind the rack's [NEW]
/// button — and the VIII refinements retired both: under THE SLOT LAW
/// every S##/W## slot already HOLDS that default (`swinst.blankInstrument`
/// is it, with the name blanked), so "add a blank one" was a verb for a
/// thing that had already happened.
const AddSrc = union(enum) {
    /// The rack index to copy (^D).
    clone: usize,
    /// Somebody else's module, read for parts (the IMPORT picker).
    /// `from` is the source file's basename — the S## road shows it as
    /// the instrument's origin, the way a loaded .swi shows its file.
    import: struct { inst: swinst.SwInstrument, from: []const u8 },

    fn verb(self: AddSrc) []const u8 {
        return switch (self) {
            .clone => "COPY",
            .import => "IMPORTED",
        };
    }
};

fn swiAddInstrument(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    src: AddSrc,
) void {
    var buf: [96]u8 = undefined;
    var inst = swiedit.blank();
    switch (src) {
        .import => |im| inst = im.inst,
        .clone => |idx| {
            const base = st.sidBase();
            if (idx < base or idx >= st.insCount()) {
                st.setStatus("COPY: select a SID instrument first");
                return;
            }
            const i = idx - base;
            inst = if (i < sess.swi_pool.insts.len)
                sess.swi_pool.insts[i]
            else
                (sess.sw_module orelse return).instruments[i - sess.swi_pool.insts.len];
        },
    }
    if (sessFileMode(sess) == .it) {
        // defensive: the rack hides NEW in [IT] mode, but the rule
        // holds on every road in
        st.setStatus("no SID instruments in [IT] - a SID chip on the PROJECT page makes this a duet (.zon)");
        return;
    }
    const to_bank = sess.sw_module != null;
    if (to_bank) {
        // decide, then move (GOTCHAS): the cap is SID-Wizard's own
        // per-chip instrument memory, and since VIII.3b it IS the
        // address space — "no blank slot left" is the same sentence
        const sm = sess.sw_module.?;
        if (sm.firstBlankInstrument() == null) {
            st.setStatus(std.fmt.bufPrint(&buf, "bank full: {d} of {d} - a {d}SID SID-Wizard holds no more", .{
                sm.instrumentCount(), sm.instruments.len, sm.chips(),
            }) catch "bank full");
            return;
        }
    } else if (sess.swi_pool.firstBlank() == null) {
        st.setStatus(std.fmt.bufPrint(&buf, "SID pool full: all {d} S## slots hold an instrument", .{
            sess.swi_pool.insts.len,
        }) catch "SID pool full");
        return;
    }
    var name: []u8 = &.{};
    var path: []u8 = &.{};
    if (!to_bank) {
        // the pool's "source" string: copied here = blank, imported =
        // the module it came out of (the detail pane and the cockpit's
        // SWI POOL row both read it). The PATH stays empty either way —
        // there is no .swi behind it yet, so the project save adopts one
        // beside the .zon, as it does for anything born in a session.
        name = allocator.dupe(u8, switch (src) {
            .import => |im| im.from,
            else => "",
        }) catch return;
        path = allocator.dupe(u8, "") catch {
            allocator.free(name);
            return;
        };
    }

    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    // WHERE IT LANDED — the FIRST BLANK slot in either home (VIII.3b),
    // so clearing S02 and adding puts the newcomer back in S02
    var landed: ?usize = null;
    if (to_bank) {
        landed = sess.sw_module.?.addInstrument(inst);
    } else {
        // born unsaved: it exists only in this session until ^S writes it
        landed = poolAdd(&sess.swi_pool, allocator, inst, name, path, true) catch blk: {
            allocator.free(name);
            allocator.free(path);
            break :blk null;
        };
    }
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;
    st.sid_pool = sess.swi_pool.insts;
    st.sid_files = sess.swi_pool.names;
    st.swi_dirty = sess.swi_pool.dirty;
    // THE MIXER's mirrors (M17) — the meters ride the frame loop
    mixMirror(st, sess);
    st.mix_sid_mute = sess.sid_mute;
    st.mix_strip_mute = sess.strip_mute;
    st.mix_solo_chans = sess.solo_chans;
    st.mix_solo_strips = sess.solo_strips;
    publishFxGlances(sess, st); // the return strips' glances (XI.2)
    for (0..sidrig.MAX_SIDS) |mci| st.mix_chip_pan[mci] = sess.rig.chips[mci].pan;
    st.jam_ready = sid_ok and rig.jam.count() > 0;

    const at = landed orelse {
        st.setStatus("NEW: out of memory");
        return;
    };
    if (to_bank) {
        const sm = sess.sw_module.?;
        sess.swm_dirty = true;
        sess.dirty = true; // creates are STICKY (the II.4 list)
        st.dirty = true;
        st.selectSlot(st.sidBase() + sess.swi_pool.insts.len + at);
        st.noteInsSelection(); // the next typed note stamps the newcomer
        st.ins_focus = .editor;
        st.swi_ed = .{};
        swiedit.refocus(&st.swi_ed, &sm.instruments[at]);
        st.setStatus(std.fmt.bufPrint(&buf, "W{X:0>2} {s} - this tune's own bank, saved with the .swm", .{
            at + 1, src.verb(),
        }) catch "new instrument");
        return;
    }
    st.selectSlot(st.sidBase() + at);
    st.noteInsSelection();
    st.ins_focus = .editor;
    st.swi_ed = .{};
    swiedit.refocus(&st.swi_ed, &sess.swi_pool.insts[at]);
    st.setStatus(std.fmt.bufPrint(&buf, "S{X:0>2} {s} - name it, then ^S saves the .swi", .{
        at + 1, src.verb(),
    }) catch "new instrument");
}

/// THE SLOT LAW's pool clear (M27): the slot goes back to a blank SW
/// instrument and STAYS WHERE IT IS. No array surgery, so no S## below
/// it changes number and every SD column's typed byte still means what
/// it meant — which is the whole reason m64 asked for the block.
///
/// The FILE IDENTITY goes with the body (VIII.3b): a cleared slot that
/// kept its `.swi` name would advertise a file it no longer holds, and
/// the project save would then write that stale path back into the
/// `.zon` — where the next load would parse the instrument the user
/// just cleared straight back into the slot.
fn poolClear(pool: *SwiPool, allocator: std.mem.Allocator, idx: usize) void {
    if (idx >= pool.insts.len) return;
    pool.insts[idx] = swinst.blankInstrument();
    allocator.free(pool.names[idx]);
    allocator.free(pool.paths[idx]);
    pool.names[idx] = "";
    pool.paths[idx] = "";
    pool.dirty[idx] = false;
}

/// ... and its inverse: the object verbatim back at its own slot.
fn poolSet(
    allocator: std.mem.Allocator,
    pool: *SwiPool,
    idx: usize,
    inst: swinst.SwInstrument,
    name: []const u8,
    path: []const u8,
    dirty: bool,
) !void {
    if (idx >= pool.insts.len) return error.BadSlot;
    const name_d = try allocator.dupe(u8, name);
    errdefer allocator.free(name_d);
    const path_d = try allocator.dupe(u8, path);
    pool.insts[idx] = inst;
    allocator.free(pool.names[idx]);
    allocator.free(pool.paths[idx]);
    pool.names[idx] = name_d;
    pool.paths[idx] = path_d;
    pool.dirty[idx] = dirty;
}

/// (Both `poolRemove` and `poolInsert` are GONE with VIII.3b — 143
/// lines whose only job was to close and re-open a hole in the array.
/// Under THE SLOT LAW a hole is a legal state of the pool, so the boot
/// auto-import clears in place and the undo road sets in place.)

/// ^S with the editor focused: write THIS instrument. A pool entry
/// goes back to its own .swi (the save dialog picks one the first
/// time); a bank instrument belongs to the .swm, so it falls through
/// to the session's own save.
fn swiSaveAction(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    dlg: *filedialog.FileDialog,
    cfg: *configm.Config,
) bool {
    const base = st.sidBase();
    if (st.ins_sel < base or st.ins_sel >= st.insCount()) return false;
    const i = st.ins_sel - base;
    if (i >= sess.swi_pool.insts.len) return false; // a W##: the .swm's job
    if (sess.swi_pool.paths[i].len == 0) {
        openSwiSaveDialog(sess, st, dlg, cfg, i);
        return true;
    }
    writeSwiSlot(allocator, sess, st, i, sess.swi_pool.paths[i]);
    return true;
}

/// Open the .swi save dialog TARGETING SID slot `i` (offset past
/// sidBase — pool or bank), name prefilled with the instrument's own.
/// The target rides `st.swi_save_idx`: the SAVE button lives on the
/// rack's button row, where ins_sel cannot carry it (s37).
fn openSwiSaveDialog(
    sess: *Session,
    st: *hud.State,
    dlg: *filedialog.FileDialog,
    cfg: *configm.Config,
    i: usize,
) void {
    const inst: *const swinst.SwInstrument = if (i < sess.swi_pool.insts.len)
        &sess.swi_pool.insts[i]
    else blk: {
        const sm = sess.sw_module orelse return;
        const wi = i - sess.swi_pool.insts.len;
        if (wi >= sm.instruments.len) return;
        break :blk &sm.instruments[wi];
    };
    var stem: [16]u8 = undefined;
    const nm = inst.nameTrim();
    const n = @min(nm.len, stem.len);
    for (nm[0..n], 0..) |ch, j| stem[j] = std.ascii.toLower(ch);
    st.swi_save_idx = @intCast(i);
    dlg.openForSave(.swi, sessFileMode(sess), cfg, if (n > 0) stem[0..n] else "instrument", null);
}

/// Write one pool instrument to `path` and adopt it as the slot's file.
fn writeSwiSlot(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    i: usize,
    path: []const u8,
) void {
    var buf: [96]u8 = undefined;
    swiw.writeFile(allocator, &sess.swi_pool.insts[i], path) catch |err| {
        st.setStatusImportant(std.fmt.bufPrint(&buf, "SWI SAVE FAILED: {}", .{err}) catch "SWI SAVE FAILED");
        return;
    };
    const base = std.fs.path.basename(path);
    if (!std.mem.eql(u8, sess.swi_pool.paths[i], path)) {
        const np = allocator.dupe(u8, path) catch return;
        const nn = allocator.dupe(u8, base) catch {
            allocator.free(np);
            return;
        };
        allocator.free(sess.swi_pool.paths[i]);
        allocator.free(sess.swi_pool.names[i]);
        sess.swi_pool.paths[i] = np;
        sess.swi_pool.names[i] = nn;
        // a project that lists this pool now names a different file
        if (sess.proj_path != null) {
            sess.dirty = true;
            st.dirty = true;
        }
    }
    sess.swi_pool.dirty[i] = false;
    st.setStatus(std.fmt.bufPrint(&buf, "SAVED {s}", .{base}) catch "SAVED");
}

/// The save dialog picked a .swi target for the selected instrument.
fn applySwiSaveAs(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    path: []const u8,
) void {
    // the dialog's target (the SAVE button / a pathless ^S) — falls
    // back to the cursor for any older road
    const base = st.sidBase();
    const i: usize = if (st.swi_save_idx) |x|
        x
    else if (st.ins_sel >= base and st.ins_sel < st.insCount())
        st.ins_sel - base
    else {
        st.setStatus("SAVE: no instrument selected");
        return;
    };
    st.swi_save_idx = null;
    if (i < sess.swi_pool.insts.len) {
        writeSwiSlot(allocator, sess, st, i, path);
        return;
    }
    // a W##: the instrument lives in the .swm — the .swi is a COPY
    // (the module keeps its own; nothing is adopted into the pool)
    const sm = sess.sw_module orelse return;
    const wi = i - sess.swi_pool.insts.len;
    if (wi >= sm.instruments.len) return;
    var buf: [96]u8 = undefined;
    swiw.writeFile(allocator, &sm.instruments[wi], path) catch |err| {
        st.setStatusImportant(std.fmt.bufPrint(&buf, "SWI SAVE FAILED: {}", .{err}) catch "SWI SAVE FAILED");
        return;
    };
    st.setStatus(std.fmt.bufPrint(&buf, "SAVED {s} - a copy (W{X:0>2} keeps living in the .swm)", .{
        std.fs.path.basename(path), wi + 1,
    }) catch "SAVED");
}

/// One printable key inside the editor. The field takes its own
/// alphabet first (patedit's rule), then the editor's own letters.
fn swiEditChar(sess: *Session, st: *hud.State, ch: u8) bool {
    const slot = swiTarget(sess, st) orelse return false;
    if (swiAct(sess, st, swiedit.key(&st.swi_ed, slot, ch))) return true;
    // 'g' is not a hex digit, so the gate-off marker gets a letter of
    // its own (SID-Wizard spells it Shift+SPACE). In JAM mode 'g' is a
    // piano key and this chain never runs — marking gates is EDIT work.
    if (ch == 'g' or ch == 'G')
        return swiAct(sess, st, swiedit.command(&st.swi_ed, slot, .gate_off));
    return false;
}

/// The ACTIVE chord table (s37): the module's when an .swm is present
/// (its file is the truth), else the SESSION's own — the duet table
/// m64's "NEW instrument shows no chord editor" catch commissioned.
fn activeChords(sess: *const Session) []const u8 {
    if (sess.sw_module) |sm| return sm.chords;
    return sess.chords;
}

/// Publish an edited chord table into the active home. The module goes
/// through setChords (the capacity contract); the session's inline
/// buffer speaks the same publish discipline — the jam/hybrid chips
/// re-read the slice every frame, so both are LIVE.
fn setActiveChords(sess: *Session, bytes: []const u8) bool {
    if (sess.sw_module) |sm| {
        if (!sm.setChords(bytes)) return false;
        sess.swm_dirty = true;
        return true;
    }
    if (bytes.len > swmod.CHORDS_CAP) return false;
    if (bytes.len >= sess.chords.len) {
        @memcpy(sess.chords_buf[0..bytes.len], bytes);
        sess.chords = sess.chords_buf[0..bytes.len];
    } else {
        sess.chords = sess.chords_buf[0..bytes.len];
        @memcpy(sess.chords_buf[0..bytes.len], bytes);
    }
    swmod.computeChordBases(sess.chords, &sess.chord_bases);
    return true;
}

/// Does the CHORD FACE exist here? Since s37 every SID instrument
/// stands in front of a chord table — the module's, or the session's.
fn chordFaceAvail(sess: *const Session, st: *const hud.State) bool {
    _ = sess;
    const base = st.sidBase();
    return st.ins_sel >= base and st.ins_sel < st.insCount();
}

/// Step the cursor into the chord zone (s39): wide windows keep the
/// tables and light THE CHORD COLUMN, narrow ones flip the zone to
/// the chord FACE — one focus, two presentations (insview picks by
/// width). `seed` lands on the chord it names when it names one
/// ($01-$20; 0 = stay on the last pick).
fn enterChordZone(sess: *Session, st: *hud.State, seed: u8) void {
    if (!chordFaceAvail(sess, st)) return;
    if (seed >= 1 and seed <= chordedit.MAX_CHORD) st.chord_ed.chord = seed;
    st.ins_focus = .chords;
    const cv = chordedit.view(activeChords(sess), st.chord_ed.chord);
    st.chord_ed.row = @min(st.chord_ed.row, cv.entries.len);
}

/// The editor's non-printable keys. ESC (and LEFT off the first field)
/// hand focus back to the rack.
fn swiEditNav(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    dlg: *filedialog.FileDialog,
    cfg: *configm.Config,
    k: anytype,
) bool {
    // not ours: the sample editor gets its turn, and the per-frame clamp
    // hands the rack back if NEITHER owns the selection
    const slot = swiTarget(sess, st) orelse return false;
    switch (k.type) {
        .Escape => st.ins_focus = .rack,
        .Left => {
            if (swiedit.atLeftEdge(&st.swi_ed))
                st.ins_focus = .rack
            else
                swiedit.moveHoriz(&st.swi_ed, slot, -1);
        },
        .Right => {
            // walking RIGHT off the FILTER table's last column reaches
            // the chord zone (IV.4) — the fifth stop of the walk; the
            // table is the module's, or the session's own (s37)
            if (st.swi_ed.cur.pane == .flt and st.swi_ed.cur.col == 2 and
                chordFaceAvail(sess, st))
            {
                enterChordZone(sess, st, 0); // keep the pick: a walk, not a jump
                return true;
            }
            swiedit.moveHoriz(&st.swi_ed, slot, 1);
        },
        .Up => swiedit.moveVert(&st.swi_ed, slot, -1),
        .Down => swiedit.moveVert(&st.swi_ed, slot, 1),
        .ShiftLeft => return swiAct(sess, st, swiedit.nudge(&st.swi_ed, slot, -1)),
        .ShiftRight => return swiAct(sess, st, swiedit.nudge(&st.swi_ed, slot, 1)),
        .ShiftUp => return swiAct(sess, st, swiedit.nudge(&st.swi_ed, slot, 16)),
        .ShiftDown => return swiAct(sess, st, swiedit.nudge(&st.swi_ed, slot, -16)),
        .Enter => {
            const act = swiedit.command(&st.swi_ed, slot, .activate);
            if (act == .slot) {
                // the pane's own verbs (m64, s37 + VIII.3b): THIS
                // instrument, no ambiguity about which
                slotVerb(allocator, sess, st, engine, rig, sid_ok, audio_ok, dlg, cfg, act.slot);
                return true;
            }
            if (act == .open_chords) {
                // ENTER on the field that NAMES the chord (s39): jump
                // into the table, landed on the chord the field says
                enterChordZone(sess, st, slot.data[swinst.OFF_DEF_CHORD]);
                return true;
            }
            return swiAct(sess, st, act);
        },
        // ... and INS / SHIFT+BKSP insert ABOVE the cursor (s71 m64:
        // *"SHIFT+BACKSPACE (intuitive for insert)"*; s80 his catch:
        // both had shipped wired to ENTER's insert-BELOW — the
        // `.insert_row` verb existed, tested, and NOTHING called it).
        // ENTER stays the "one more row below" key; this pair is the
        // push-down. In the HEADER they mean nothing: no row to make.
        .Insert => {
            if (st.swi_ed.cur.pane == .header) return true;
            return swiAct(sess, st, swiedit.command(&st.swi_ed, slot, .insert_row));
        },
        // BKSP deletes a character in the name and a ROW in the tables
        // (macOS keyboards reach the real Delete only through fn)
        .Backspace, .Delete => {
            if (k.shift and k.type == .Backspace) {
                if (st.swi_ed.cur.pane == .header) return true;
                return swiAct(sess, st, swiedit.command(&st.swi_ed, slot, .insert_row));
            }
            return swiAct(sess, st, swiedit.command(
                &st.swi_ed,
                slot,
                if (st.swi_ed.cur.pane == .header) .backspace else .delete_row,
            ));
        },
        .Home => st.swi_ed.cur = .{},
        else => return false,
    }
    return true;
}

/// THE CHORD FACE's non-printable keys. chordedit owns the model; the
/// `CHORD ◀ nn/20 ▶` SELECTOR line sits above the rows (the subtune
/// selector's shape, m64's ask): UP from row 0 climbs onto it,
/// LEFT/RIGHT there pick the chord, DOWN drops back. On the rows the
/// house nudges hold: SH+LEFT/RIGHT ±1 semitone, SH+UP/DOWN ±12.
fn chordNav(sess: *Session, st: *hud.State, k: anytype) bool {
    if (!chordFaceAvail(sess, st)) {
        st.ins_focus = .rack; // the per-frame clamp's local twin
        return false;
    }
    const v = chordedit.view(activeChords(sess), st.chord_ed.chord);
    const n = v.entries.len;
    const ed = &st.chord_ed;
    switch (k.type) {
        .Escape => st.ins_focus = .rack,
        .Left => {
            if (ed.on_sel) return chordApply(sess, st, .{ .select = -1 });
            st.ins_focus = .editor; // back onto the FILTER table
        },
        .Right => {
            if (ed.on_sel) return chordApply(sess, st, .{ .select = 1 });
        },
        .Up => {
            if (!ed.on_sel and ed.row == 0)
                ed.on_sel = true
            else
                ed.row -|= 1;
        },
        .Down => {
            // rows run 0..n+1: entries, THE APPEND SLOT, the end mark
            if (ed.on_sel) ed.on_sel = false else ed.row = @min(ed.row + 1, n + 1);
        },
        .PageUp => ed.row -|= 8,
        .PageDown => ed.row = @min(ed.row + 8, n + 1),
        .Home => {
            ed.row = 0;
            ed.on_sel = false;
        },
        .End => {
            ed.row = n + 1;
            ed.on_sel = false;
        },
        .ShiftLeft => return chordApply(sess, st, if (ed.on_sel)
            .{ .select = -1 }
        else
            .{ .adjust = -1 }),
        .ShiftRight => return chordApply(sess, st, if (ed.on_sel)
            .{ .select = 1 }
        else
            .{ .adjust = 1 }),
        .ShiftUp => {
            if (ed.on_sel) return true;
            return chordApply(sess, st, .{ .adjust = 12 });
        },
        .ShiftDown => {
            if (ed.on_sel) return true;
            return chordApply(sess, st, .{ .adjust = -12 });
        },
        .Enter => {
            if (ed.on_sel) {
                ed.on_sel = false; // the selector's ENTER = go edit it
                return true;
            }
            return chordApply(sess, st, .enter);
        },
        // INS / SH+BKSP push a `+0 st` note in ABOVE (s80, the pair
        // the SWI tables and the tempo pane answer); plain BKSP and
        // DEL drop the row
        .Insert => {
            if (ed.on_sel) return true;
            return chordApply(sess, st, .insert);
        },
        .Backspace, .Delete => {
            if (ed.on_sel) return true;
            return chordApply(sess, st, if (k.shift and k.type == .Backspace) .insert else .delete);
        },
        else => return false,
    }
    return true;
}

/// ... and its alphabet: hex types semitones ('+'/'-' jump octaves
/// too). SPACE passes through — it is the JAM switch (s102), and the
/// piano is the audition now: JAM ON, hit a key, hear it against the
/// selected SID instrument, whose default chord may be the very one
/// on screen.
fn chordChar(
    sess: *Session,
    st: *hud.State,
    ch: u8,
) bool {
    if (!chordFaceAvail(sess, st)) return false;
    if (ch == ' ') return false; // the JAM switch — the keymap takes it
    if (st.chord_ed.on_sel) return true; // the selector has no alphabet
    if (ch == '+') return chordApply(sess, st, .{ .adjust = 12 });
    if (ch == '-') return chordApply(sess, st, .{ .adjust = -12 });
    return chordApply(sess, st, .{ .char = ch });
}

/// Land one chord edit: publish into the ACTIVE table (module or
/// session — both LIVE, the chips re-read every frame), record the
/// whole table in `.swm_chords`, receipt on the selector.
fn chordApply(sess: *Session, st: *hud.State, k: chordedit.Key) bool {
    var out: [swmod.CHORDS_CAP]u8 = undefined;
    const table = activeChords(sess);
    switch (chordedit.key(table, &st.chord_ed, k, &out)) {
        .pass => return false,
        .refuse => |why| st.setStatusImportant(why),
        .selected => |c| {
            st.chord_ed.chord = c;
            const v = chordedit.view(table, c);
            st.chord_ed.row = @min(st.chord_ed.row, v.entries.len);
            var buf: [96]u8 = undefined;
            // hex both sides (s50) — the receipt says the same number
            // the selector, the header field and the `07xx` FX say
            st.setStatus((if (v.exists)
                std.fmt.bufPrint(&buf, "CHORD {X:0>2}/{X:0>2}: {d} note(s)", .{
                    c, chordedit.MAX_CHORD, v.entries.len,
                })
            else
                std.fmt.bufPrint(&buf, "CHORD {X:0>2}/{X:0>2}: empty - typing makes it real", .{
                    c, chordedit.MAX_CHORD,
                })) catch "CHORD");
        },
        .set => |s| {
            var before_buf: [swmod.CHORDS_CAP]u8 = undefined;
            @memcpy(before_buf[0..table.len], table);
            const before = before_buf[0..table.len];
            if (!setActiveChords(sess, s.bytes)) {
                st.setStatusImportant("CHORDS: this module's table is read-only (foreign shape)");
                return true;
            }
            sess.undo.push(
                .swm_chords,
                .chords_all,
                .{ .blob = before },
                .{ .blob = s.bytes },
                undoRun(st),
            );
            st.dirty = true;
            st.chord_ed.row = s.row;
        },
    }
    return true;
}

/// `--page smp`: put the rack cursor on the first PCM sample and step
/// into it, the way `--page swi` lands inside an instrument — so the
/// sample editor has a headless dump of its own.
fn selectFirstSample(st: *hud.State) void {
    if (st.itSmpCount() == 0) return;
    st.selectSlot(st.itInsCount());
    st.ins_focus = .editor;
    st.smp_ed = .{};
    smpedit.refocus(&st.smp_ed, st.smpSel().?);
    st.noteInsSelection();
}

/// `--ins-page <sub>`: put the rack cursor on the first I## and step
/// into the named sub-page, so every page of the I## editor has a
/// headless dump of its own (the boot-twin rule: any sub-view a key
/// can reach needs one).
/// --dust-face's twin of selectFirstInstrument: the first D##, inside
/// the named face. It answers nothing when no slot is armed, which is
/// the truth the section itself tells (§6.1).
fn selectFirstDust(st: *hud.State, face: dustedit.Face) void {
    if (!st.secExists(.dust)) return;
    st.selectSlot(st.secBase(.dust));
    st.ins_focus = .editor;
    st.dust_ed = .{ .face = face, .zone = if (face == .tables) .steps else .steps };
    if (st.dust_bank.len > 0) dustedit.refocus(&st.dust_ed, &st.dust_bank[0]);
    st.noteInsSelection();
}

/// XIV — the --dusk-face twin's landing.
fn selectFirstDusk(st: *hud.State, face: duskedit.Face) void {
    if (!st.secExists(.dusk)) return;
    st.selectSlot(st.secBase(.dusk));
    st.ins_focus = .editor;
    st.dusk_ed = .{ .face = face, .zone = .fields };
    if (st.dusk_bank.len > 0) duskedit.refocus(&st.dusk_ed, &st.dusk_bank[0]);
    st.noteInsSelection();
}

fn selectFirstInstrument(st: *hud.State, sub: insedit.SubPage) void {
    if (st.itInsCount() == 0) return;
    st.ins_sel = 0;
    st.ins_focus = .editor;
    st.iti_ed = .{ .sub = sub };
    insedit.refocus(&st.iti_ed, st.itiSel().?);
    // the one-shot dump never runs the per-frame scroll-follow, so
    // follow HERE at the minimum terminal's height — the map cursor
    // (C-5) must be on screen or the dump shows a cursorless list
    insedit.scrollFollowMap(&st.iti_ed, insview.itiMapRowsVisible(MIN_ROWS));
    st.noteInsSelection();
}

// --------------------------------------------- THE SAMPLE EDITOR (M11)
//
// The SWI bridge's twin, over PCM. The rack names a sample; the cursor
// steps INTO it with the same key, wears the same pink block and reads
// the same kind of sentence underneath. Only the payload differs: an
// .swi is a byte array that points at itself, a sample is a struct of
// scalars beside a block of PCM this editor never touches.
//
// LIVE EDITING IS SAFE BY CONSTRUCTION HERE TOO, and for the same shape
// of reason: every write is ONE aligned scalar store (smpedit.store), so
// the audio thread reads the old value or the new one; and the only pair
// that has to agree — a loop's two ends — is checked at the READ end, in
// Player.loopOk, which refuses any window that is not inside the PCM. So
// a loop can be dragged while the note playing it is still ringing,
// which is the entire reason to edit a loop by ear.

/// The mutable sample the rack cursor names (P##).
fn smpTarget(sess: *Session, st: *const hud.State) ?*itf.Sample {
    const i = st.smpSelIdx() orelse return null;
    const m = sess.module orelse return null;
    if (i >= m.samples.len) return null;
    return &m.samples[i];
}

/// Publish one editor write into the live sample. A sample's home is the
/// .it module, so every edit here dirties the SESSION — there is no
/// per-sample file to save and no per-sample flag to carry (m64's call:
/// ^S keeps meaning "save the project").
fn smpApply(sess: *Session, st: *hud.State, patch: smpedit.Patch) void {
    const smp = smpTarget(sess, st) orelse return;
    const scope = undoScope(st);
    switch (patch) {
        .set => |s| {
            // the stores travel in a deliberate ORDER (the window lands
            // before the switch that arms it), so they are ONE GROUP:
            // undo replays it in reverse, which takes the switch off
            // before the window moves under it
            if (scope != null and s.n > 1) sess.undo.beginGroup();
            for (s.items[0..s.n]) |it| {
                if (scope) |sc| sess.undo.push(
                    sc,
                    .{ .smp_field = @intFromEnum(it.f) },
                    .{ .word = smpedit.value(smp, it.f) },
                    .{ .word = it.v },
                    undoRun(st),
                );
                smpedit.store(smp, it.f, it.v);
            }
            sess.undo.endGroup();
        },
        .name => |n| {
            // the name is a slice into the module's own arena, so a
            // longer one needs new bytes. The arena outlives every
            // reader and is freed with the module; 25 bytes a keystroke
            // is nothing, and nothing in the mixer reads a name.
            const m = sess.module orelse return;
            const buf = m.arena.allocator().dupe(u8, n.buf[0..n.len]) catch return;
            if (scope) |sc| sess.undo.push(
                sc,
                .smp_name,
                .{ .blob = smp.name },
                .{ .blob = buf },
                undoRun(st),
            );
            smp.name = buf;
        },
    }
    st.dirty = true;
}

fn smpAct(sess: *Session, st: *hud.State, act: smpedit.Action) bool {
    switch (act) {
        .write => |p| {
            smpApply(sess, st, p);
            return true;
        },
        .slot => return true, // smpEditNav ran it before this router
        .refuse => |why| {
            st.setStatusImportant(why);
            return true;
        },
        .pass => return false,
    }
}

/// One printable key inside the sample editor.
fn smpEditChar(sess: *Session, st: *hud.State, ch: u8) bool {
    const smp = smpTarget(sess, st) orelse return false;
    return smpAct(sess, st, smpedit.key(&st.smp_ed, smp, ch));
}

/// The sample editor's non-printable keys — the SWI editor's list, with
/// BKSP dropping a DIGIT instead of a table row.
fn smpEditNav(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    dlg: *filedialog.FileDialog,
    cfg: *configm.Config,
    k: anytype,
) bool {
    const smp = smpTarget(sess, st) orelse return false;
    switch (k.type) {
        .Escape => st.ins_focus = .rack,
        .Left => {
            if (smpedit.atLeftEdge(&st.smp_ed))
                st.ins_focus = .rack
            else
                smpedit.moveHoriz(&st.smp_ed, smp, -1);
        },
        .Right => smpedit.moveHoriz(&st.smp_ed, smp, 1),
        .Up => smpedit.moveVert(&st.smp_ed, smp, -1),
        .Down => smpedit.moveVert(&st.smp_ed, smp, 1),
        .ShiftLeft => return smpAct(sess, st, smpedit.nudge(&st.smp_ed, smp, -1)),
        .ShiftRight => return smpAct(sess, st, smpedit.nudge(&st.smp_ed, smp, 1)),
        .ShiftUp => return smpAct(sess, st, smpedit.nudge(&st.smp_ed, smp, 16)),
        .ShiftDown => return smpAct(sess, st, smpedit.nudge(&st.smp_ed, smp, -16)),
        .Enter => {
            const act = smpedit.command(&st.smp_ed, smp, .activate);
            if (act == .slot) {
                slotVerb(allocator, sess, st, engine, rig, sid_ok, audio_ok, dlg, cfg, act.slot);
                return true;
            }
            return smpAct(sess, st, act);
        },
        .Backspace, .Delete => return smpAct(sess, st, smpedit.command(&st.smp_ed, smp, .backspace)),
        .Home => {
            st.smp_ed.cur = .{};
            smpedit.refocus(&st.smp_ed, smp);
        },
        else => return false,
    }
    return true;
}

// --------------------------------------------- THE I## EDITOR (I.2b)
//
// The third editor behind the rack's one cursor. GENERAL fields are
// single scalar stores into the live instrument (the audio thread reads
// the old value or the new one); a MAP row is a {note, sample} pair
// whose one-frame tear is the accepted smpedit-loop-window class — see
// insedit.zig's header. Undo scope: `.it_instrument`, field records
// like smpedit's, map spreads as whole-map blobs.

/// The mutable IT instrument the rack cursor names (I##).
fn itiTarget(sess: *Session, st: *const hud.State) ?*itf.Instrument {
    const i = st.itiSelIdx() orelse return null;
    const m = sess.module orelse return null;
    if (i >= m.instruments.len) return null;
    return &m.instruments[i];
}

/// What the map may point at — assembled HERE and nowhere else
/// (ordedit's one-Ctx rule).
fn itiCtx(sess: *Session) insedit.Ctx {
    const m = sess.module orelse return .{};
    // the map may point at any slot that EXISTS, and under THE SLOT LAW
    // they all do — the old `@min(.., 99)` was IT's editor ceiling and
    // it stranded every sample above P63 the moment VIII.3 made $FF of
    // them (the `.len` triage again: the length is right here, the
    // clamp was the stale half)
    return .{ .samples = @intCast(@min(m.samples.len, 0xFF)) };
}

/// Publish one editor write into the live instrument, and record it.
fn itiApply(sess: *Session, st: *hud.State, patch: insedit.Patch) void {
    const ins = itiTarget(sess, st) orelse return;
    const scope = undoScope(st);
    switch (patch) {
        .set => |s| {
            if (scope) |sc| sess.undo.push(
                sc,
                .{ .ii_field = @intFromEnum(s.f) },
                .{ .word = @bitCast(insedit.value(ins, s.f)) },
                .{ .word = @bitCast(s.v) },
                undoRun(st),
            );
            insedit.store(ins, s.f, s.v);
        },
        .name => |n| {
            // same arena story as the sample's name (smpApply)
            const m = sess.module orelse return;
            const buf = m.arena.allocator().dupe(u8, n.buf[0..n.len]) catch return;
            if (scope) |sc| sess.undo.push(
                sc,
                .ii_name,
                .{ .blob = ins.name },
                .{ .blob = buf },
                undoRun(st),
            );
            ins.name = buf;
        },
        .map => |mp| {
            const before = ins.note_map[mp.row];
            if (scope) |sc| sess.undo.push(
                sc,
                .{ .ii_map = mp.row },
                .{ .word = @as(u32, before.note) << 8 | before.sample },
                .{ .word = @as(u32, mp.note) << 8 | mp.sample },
                undoRun(st),
            );
            ins.note_map[mp.row] = .{ .note = mp.note, .sample = mp.sample };
        },
        .map_all => |mm| {
            // 'a' rewrites all 120 entries — no patch is smaller than
            // the map, and at 240 bytes the map is small (.seq_all's
            // argument, again)
            if (scope) |sc| sess.undo.push(
                sc,
                .ii_map_all,
                .{ .blob = std.mem.sliceAsBytes(ins.note_map[0..]) },
                .{ .blob = std.mem.sliceAsBytes(mm[0..]) },
                undoRun(st),
            );
            ins.note_map = mm;
        },
        .env => |e| {
            // THE ENVELOPE (I.2c): the whole value both ways — a node
            // edit moves a point, an insert moves the tail and the
            // band indices, so the blob IS the patch. Published
            // through storeSafe, the ONE ordered store path a racing
            // envTick is safe under (undo restores through the same
            // one — writeCell's rule).
            const which: u8 = switch (st.iti_ed.sub) {
                .vol => 0,
                .pan => 1,
                .pitch => 2,
                else => return,
            };
            const dst: *itf.Envelope = switch (which) {
                0 => &ins.vol_env,
                1 => &ins.pan_env,
                else => &ins.pitch_env,
            };
            if (scope) |sc| {
                const before_img = dst.pack();
                const after_img = e.pack();
                sess.undo.push(
                    sc,
                    .{ .ii_env = which },
                    .{ .blob = &before_img },
                    .{ .blob = &after_img },
                    undoRun(st),
                );
            }
            envedit.storeSafe(dst, e);
        },
    }
    st.dirty = true;
}

fn itiAct(sess: *Session, st: *hud.State, act: insedit.Action) bool {
    switch (act) {
        .write => |p| {
            itiApply(sess, st, p);
            return true;
        },
        .slot => return true, // itiEditNav ran it before this router
        .refuse => |why| {
            st.setStatusImportant(why);
            return true;
        },
        .pass => return false,
    }
}

/// One printable key inside the I## editor.
fn itiEditChar(sess: *Session, st: *hud.State, ch: u8, shift: bool) bool {
    const ins = itiTarget(sess, st) orelse return false;
    // kitty reports shift+letter as the BASE letter + a flag (movy
    // synthesizes the sequence from the unshifted code); a legacy
    // terminal sends the capital byte. Fold both spellings into the
    // capital — the song screen's `ch == 'N' or k.shift` rule over a
    // whole alphabet — so the envelope pages' 'S'/'L' EXTEND verbs
    // fire on kitty too, and a NAME can take capital letters.
    const c = if (shift and ch >= 'a' and ch <= 'z') ch - 32 else ch;
    return itiAct(sess, st, insedit.key(&st.iti_ed, ins, itiCtx(sess), c));
}

/// The I## editor's non-printable keys — smpEditNav's list plus the
/// strip stop and the map's page stride.
fn itiEditNav(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    dlg: *filedialog.FileDialog,
    cfg: *configm.Config,
    k: anytype,
) bool {
    const ins = itiTarget(sess, st) orelse return false;
    const ctx = itiCtx(sess);
    switch (k.type) {
        .Escape => st.ins_focus = .rack,
        .Left => {
            if (insedit.atLeftEdge(&st.iti_ed))
                st.ins_focus = .rack
            else
                insedit.moveHoriz(&st.iti_ed, ins, -1);
        },
        .Right => insedit.moveHoriz(&st.iti_ed, ins, 1),
        .Up => insedit.moveVert(&st.iti_ed, ins, -1),
        .Down => insedit.moveVert(&st.iti_ed, ins, 1),
        .PageUp => insedit.movePage(&st.iti_ed, ins, -1),
        .PageDown => insedit.movePage(&st.iti_ed, ins, 1),
        .ShiftLeft => return itiAct(sess, st, insedit.nudge(&st.iti_ed, ins, ctx, -1)),
        .ShiftRight => return itiAct(sess, st, insedit.nudge(&st.iti_ed, ins, ctx, 1)),
        .ShiftUp => return itiAct(sess, st, insedit.nudge(&st.iti_ed, ins, ctx, 16)),
        .ShiftDown => return itiAct(sess, st, insedit.nudge(&st.iti_ed, ins, ctx, -16)),
        .Enter => {
            if (st.iti_ed.on_strip) {
                // ENTER on the strip = DOWN: step into the page
                insedit.moveVert(&st.iti_ed, ins, 1);
                return true;
            }
            const act = insedit.command(&st.iti_ed, ins, .activate);
            if (act == .slot) {
                slotVerb(allocator, sess, st, engine, rig, sid_ok, audio_ok, dlg, cfg, act.slot);
                return true;
            }
            return itiAct(sess, st, act);
        },
        .Backspace, .Delete => return itiAct(sess, st, insedit.command(&st.iti_ed, ins, .backspace)),
        .Home => {
            if (st.iti_ed.sub == .map) st.iti_ed.map_row = 0 else st.iti_ed.cur = .{};
            insedit.refocus(&st.iti_ed, ins);
        },
        else => return false,
    }
    return true;
}

// --------------------------------------------------------- THE D## EDITOR
//
// XIII.b. The fourth editor behind the rack's one cursor, on the same
// model as the other three: what the cursor NAMES decides which one the
// keys reach, the reducer (`dustedit`) owns every rule, and the patch it
// writes is the LIVE one the audio thread is reading — no snapshot, no
// rebuild, no device stop (THE STALE JAM's lesson, and §5.3's promise
// that every DUST knob is live like the mixer's).

/// The patch the D## cursor names, in the session's own bank.
fn dustTarget(sess: *Session, st: *const hud.State) ?*dustm.Patch {
    const di = st.dustSelIdx() orelse return null;
    if (di >= dustm.PATCHES) return null;
    return &sess.dust_bank[di];
}

/// XIV — the K## the rack cursor names, or null off the section.
fn duskTarget(sess: *Session, st: *const hud.State) ?*duskm.Patch {
    const ki = st.duskSelIdx() orelse return null;
    if (ki >= duskm.PATCHES) return null;
    return &sess.dusk_bank[ki];
}

/// XIV.b — a DUSK table's whole image (clock + steps) and one step's
/// bytes, for the structural undo records (dust's convention, one bank
/// over; in-process only).
fn duskTableImage(p: *const duskm.Patch, tb: duskm.Table, buf: []u8) []const u8 {
    const clock = std.mem.asBytes(p.clockAt(tb));
    const steps: []const u8 = switch (tb) {
        .morph => std.mem.sliceAsBytes(p.morph_steps[0..]),
        .pitch => std.mem.sliceAsBytes(p.pitch_steps[0..]),
        .filter => std.mem.sliceAsBytes(p.filter_steps[0..]),
    };
    if (clock.len + steps.len > buf.len) return "";
    @memcpy(buf[0..clock.len], clock);
    @memcpy(buf[clock.len..][0..steps.len], steps);
    return buf[0 .. clock.len + steps.len];
}

fn duskTableRestore(p: *duskm.Patch, tb: duskm.Table, img: []const u8) void {
    const clock = std.mem.asBytes(p.clockOf(tb));
    const steps: []u8 = switch (tb) {
        .morph => std.mem.sliceAsBytes(p.morph_steps[0..]),
        .pitch => std.mem.sliceAsBytes(p.pitch_steps[0..]),
        .filter => std.mem.sliceAsBytes(p.filter_steps[0..]),
    };
    if (img.len != clock.len + steps.len) return;
    @memcpy(clock, img[0..clock.len]);
    @memcpy(steps, img[clock.len..]);
}

fn duskStepImage(p: *const duskm.Patch, tb: duskm.Table, row: u8) []const u8 {
    if (row >= duskm.TABLE_LEN) return "";
    return switch (tb) {
        .morph => std.mem.asBytes(&p.morph_steps[row]),
        .pitch => std.mem.asBytes(&p.pitch_steps[row]),
        .filter => std.mem.asBytes(&p.filter_steps[row]),
    };
}

fn duskStepRestore(p: *duskm.Patch, tb: duskm.Table, row: u8, img: []const u8) void {
    if (row >= duskm.TABLE_LEN) return;
    const dst: []u8 = switch (tb) {
        .morph => std.mem.asBytes(&p.morph_steps[row]),
        .pitch => std.mem.asBytes(&p.pitch_steps[row]),
        .filter => std.mem.asBytes(&p.filter_steps[row]),
    };
    if (img.len != dst.len) return;
    @memcpy(dst, img);
}

/// A table's whole image — the clock followed by its steps — for the
/// structural records. The bytes are the structs verbatim (in-process
/// only, the `RackDel.obj` convention).
fn dustTableImage(p: *const dustm.Patch, tb: dustm.Table, buf: []u8) []const u8 {
    const clock = std.mem.asBytes(p.clockAt(tb));
    const steps: []const u8 = switch (tb) {
        .wave => std.mem.sliceAsBytes(p.wave[0..]),
        .pitch => std.mem.sliceAsBytes(p.pitch[0..]),
        .pulse => std.mem.sliceAsBytes(p.pulse[0..]),
        .filter => std.mem.sliceAsBytes(p.filter[0..]),
    };
    if (clock.len + steps.len > buf.len) return "";
    @memcpy(buf[0..clock.len], clock);
    @memcpy(buf[clock.len..][0..steps.len], steps);
    return buf[0 .. clock.len + steps.len];
}

fn dustTableRestore(p: *dustm.Patch, tb: dustm.Table, img: []const u8) void {
    const clock = std.mem.asBytes(p.clockOf(tb));
    const steps: []u8 = switch (tb) {
        .wave => std.mem.sliceAsBytes(p.wave[0..]),
        .pitch => std.mem.sliceAsBytes(p.pitch[0..]),
        .pulse => std.mem.sliceAsBytes(p.pulse[0..]),
        .filter => std.mem.sliceAsBytes(p.filter[0..]),
    };
    if (img.len != clock.len + steps.len) return;
    @memcpy(clock, img[0..clock.len]);
    @memcpy(steps, img[clock.len..]);
}

/// One step's own bytes, for the step records.
fn dustStepImage(p: *const dustm.Patch, tb: dustm.Table, row: u8) []const u8 {
    if (row >= dustm.TABLE_LEN) return "";
    return switch (tb) {
        .wave => std.mem.asBytes(&p.wave[row]),
        .pitch => std.mem.asBytes(&p.pitch[row]),
        .pulse => std.mem.asBytes(&p.pulse[row]),
        .filter => std.mem.asBytes(&p.filter[row]),
    };
}

fn dustStepRestore(p: *dustm.Patch, tb: dustm.Table, row: u8, img: []const u8) void {
    if (row >= dustm.TABLE_LEN) return;
    const dst: []u8 = switch (tb) {
        .wave => std.mem.asBytes(&p.wave[row]),
        .pitch => std.mem.asBytes(&p.pitch[row]),
        .pulse => std.mem.asBytes(&p.pulse[row]),
        .filter => std.mem.asBytes(&p.filter[row]),
    };
    if (img.len != dst.len) return;
    @memcpy(dst, img);
}

/// Publish one edit into the live patch, and record it. The write is a
/// plain store into a fixed-size struct the audio thread reads field by
/// field: it hears the old value or the new one, never a torn shape,
/// which is the same contract every mixer knob has.
fn dustApply(sess: *Session, st: *hud.State, out: *const dustm.Patch, what: dustedit.What) void {
    const di = st.dustSelIdx() orelse return;
    const live = dustTarget(sess, st) orelse return;
    // XIII.f — THE ENGINE GATE. A patch riding an engine byte this
    // build does not know is LEFT ALONE (§4.2): it already never
    // PLAYS (Slot.patch() returns null), and it must not be EDITED
    // either — a v1 store into it would mangle fields a newer DUST
    // means differently, then save the mangling. One gate on the one
    // apply road covers every face; the refusal says why.
    if (live.engine != dustm.ENGINE_DUST_V1) {
        var ebuf: [96]u8 = undefined;
        st.setStatus(std.fmt.bufPrint(
            &ebuf,
            "D{X:0>2} RIDES ENGINE v{d} - THIS DUET PLAYS v1: PATCH KEPT AS-IS, NOT EDITED",
            .{ di + 1, live.engine },
        ) catch "UNKNOWN ENGINE - PATCH KEPT AS-IS, NOT EDITED");
        return;
    }
    const scope: ?undo.Scope = .{ .dust = @intCast(di) };
    var before_buf: [1024]u8 = undefined;
    var after_buf: [1024]u8 = undefined;
    switch (what) {
        .name => {
            if (scope) |sc| sess.undo.push(
                sc,
                .du_name,
                .{ .blob = live.nameTrim() },
                .{ .blob = out.nameTrim() },
                undoRun(st),
            );
            live.name = out.name;
        },
        .field => |f| {
            // the grain clock is the one FLOAT on the face, so its
            // record says so — the word is the same bitcast either way,
            // and only the popup line reads it differently
            const addr: undo.Addr = if (dustedit.slotOf(dustedit.indexOf(f)).kind == .rate)
                .du_rate
            else
                .{ .du_field = @intFromEnum(f) };
            if (scope) |sc| sess.undo.push(
                sc,
                addr,
                .{ .word = @bitCast(dustedit.value(live, f)) },
                .{ .word = @bitCast(dustedit.value(out, f)) },
                undoRun(st),
            );
            dustedit.store(live, f, dustedit.value(out, f));
        },
        .clock => |tb| {
            const b = std.mem.asBytes(live.clockAt(tb));
            @memcpy(before_buf[0..b.len], b);
            const a = std.mem.asBytes(out.clockAt(tb));
            @memcpy(after_buf[0..a.len], a);
            if (scope) |sc| sess.undo.push(
                sc,
                .{ .du_clock = @intFromEnum(tb) },
                .{ .blob = before_buf[0..b.len] },
                .{ .blob = after_buf[0..a.len] },
                undoRun(st),
            );
            live.clockOf(tb).* = out.clockAt(tb).*;
        },
        .step => |sp| {
            const b = dustStepImage(live, sp.tab, sp.row);
            @memcpy(before_buf[0..b.len], b);
            const a = dustStepImage(out, sp.tab, sp.row);
            @memcpy(after_buf[0..a.len], a);
            if (scope) |sc| sess.undo.push(
                sc,
                .{ .du_step = .{ .tab = @intFromEnum(sp.tab), .row = sp.row } },
                .{ .blob = before_buf[0..b.len] },
                .{ .blob = after_buf[0..a.len] },
                undoRun(st),
            );
            dustStepRestore(live, sp.tab, sp.row, a);
        },
        .table => |tb| {
            const b = dustTableImage(live, tb, &before_buf);
            const a = dustTableImage(out, tb, &after_buf);
            if (scope) |sc| sess.undo.push(
                sc,
                .{ .du_table = @intFromEnum(tb) },
                .{ .blob = b },
                .{ .blob = a },
                undoRun(st),
            );
            dustTableRestore(live, tb, a);
        },
        // XIII.c — one whole modulator per record. Each of the three is
        // a small fixed struct the audio thread reads field by field, so
        // the store is a plain assignment and the blob is the object.
        .lfo => |i| {
            if (i >= dustm.LFOS) return;
            const b = std.mem.asBytes(&live.lfos[i]);
            @memcpy(before_buf[0..b.len], b);
            const a = std.mem.asBytes(&out.lfos[i]);
            @memcpy(after_buf[0..a.len], a);
            if (scope) |sc| sess.undo.push(
                sc,
                .{ .du_lfo = i },
                .{ .blob = before_buf[0..b.len] },
                .{ .blob = after_buf[0..a.len] },
                undoRun(st),
            );
            live.lfos[i] = out.lfos[i];
        },
        .env => |i| {
            if (i >= dustm.MOD_ENVS) return;
            const b = std.mem.asBytes(&live.mod_envs[i]);
            @memcpy(before_buf[0..b.len], b);
            const a = std.mem.asBytes(&out.mod_envs[i]);
            @memcpy(after_buf[0..a.len], a);
            if (scope) |sc| sess.undo.push(
                sc,
                .{ .du_env = i },
                .{ .blob = before_buf[0..b.len] },
                .{ .blob = after_buf[0..a.len] },
                undoRun(st),
            );
            live.mod_envs[i] = out.mod_envs[i];
        },
        .route => |i| {
            if (i >= dustm.MOD_ROUTES) return;
            const b = std.mem.asBytes(&live.routes[i]);
            @memcpy(before_buf[0..b.len], b);
            const a = std.mem.asBytes(&out.routes[i]);
            @memcpy(after_buf[0..a.len], a);
            if (scope) |sc| sess.undo.push(
                sc,
                .{ .du_route = i },
                .{ .blob = before_buf[0..b.len] },
                .{ .blob = after_buf[0..a.len] },
                undoRun(st),
            );
            live.routes[i] = out.routes[i];
        },
        // XIII.e — one whole BINDING, the same shape: velocity's is row
        // 0 and the sixteen macro slots follow it.
        .bind => |i| {
            if (i >= dustedit.MACRO_ROWS) return;
            const lb = dustedit.bindOf(live, i);
            const ob = dustedit.bindAt(out, i);
            const b = std.mem.asBytes(lb);
            @memcpy(before_buf[0..b.len], b);
            const a = std.mem.asBytes(ob);
            @memcpy(after_buf[0..a.len], a);
            if (scope) |sc| sess.undo.push(
                sc,
                .{ .du_bind = i },
                .{ .blob = before_buf[0..b.len] },
                .{ .blob = after_buf[0..a.len] },
                undoRun(st),
            );
            lb.* = ob.*;
        },
    }
    st.dirty = true;
}

fn dustAct(sess: *Session, st: *hud.State, out: *const dustm.Patch, act: dustedit.Action) bool {
    switch (act) {
        .write => |what| {
            dustApply(sess, st, out, what);
            return true;
        },
        .refuse => |why| {
            st.setStatusImportant(why);
            return true;
        },
        .pass => return false,
    }
}

/// One printable key inside the D## editor.
fn dustEditChar(sess: *Session, st: *hud.State, ch: u8, shift: bool) bool {
    const patch = dustTarget(sess, st) orelse return false;
    // THE CHIP TAKES ITS NUMBER TYPED (s92 — typed input follows the
    // display, and the chip reads decimal 1..4): a digit picks that
    // slot if it is armed; one that names nothing is CONSUMED with the
    // reason, because a digit that returns false lands in the jam.
    if (st.dust_ed.zone == .syn and ch >= '0' and ch <= '9') {
        var sbuf: [96]u8 = undefined;
        const n: usize = ch - '0';
        if (n >= 1 and n <= sidrig.MAX_DUST) {
            if (st.rig.dustOn(n - 1)) {
                dustSlotSet(sess, st, n - 1);
            } else st.setStatus(std.fmt.bufPrint(&sbuf, "DUST{d} is parked - " ++
                "SETUP on the project page arms it", .{n}) catch "parked");
        } else st.setStatus("the DUST slots are 1-4");
        return true;
    }
    const c = if (shift and ch >= 'a' and ch <= 'z') ch - 32 else ch;
    // THE REDUCER FIRST: a cell's own alphabet outranks the glance.
    // The filter table's hex cells accept 'f' as a DIGIT, and the
    // follow toggle used to eat it — $7FF was untypeable on this face
    // from XIII.b until DUSK's own filter column exposed it (s96).
    if (dustAct(sess, st, &dust_scratch, dustedit.key(&st.dust_ed, patch, &dust_scratch, c)))
        return true;
    // 'f' follows the playhead on the cursor's column (§6.2), and it is
    // a GLANCE — nothing saves it and nothing records it
    if ((ch == 'f' or ch == 'F') and st.dust_ed.face == .tables and
        st.dust_ed.zone != .strip and st.dust_ed.zone != .syn)
    {
        _ = dustedit.command(&st.dust_ed, patch, &dust_scratch, .toggle_follow);
        st.setStatus(if (st.dust_ed.follow)
            "FOLLOW on - the table scrolls with its own playhead"
        else
            "FOLLOW off");
        return true;
    }
    return false;
}

/// The D## editor's non-printable keys — the house list, with the
/// table's own row verbs on ENTER / SHIFT+BACKSPACE / BACKSPACE.
fn dustEditNav(sess: *Session, st: *hud.State, k: anytype) bool {
    const patch = dustTarget(sess, st) orelse return false;
    switch (k.type) {
        .Escape => st.ins_focus = .rack,
        .Left => if (!dustedit.moveHoriz(&st.dust_ed, patch, -1)) {
            st.ins_focus = .rack;
        },
        .Right => _ = dustedit.moveHoriz(&st.dust_ed, patch, 1),
        .Up => if (!dustedit.moveVert(&st.dust_ed, patch, -1)) {
            st.ins_focus = .rack;
        },
        .Down => _ = dustedit.moveVert(&st.dust_ed, patch, 1),
        // LSDJ EVERYWHERE (m64): fine on LEFT/RIGHT, coarse on UP/DOWN
        // — except on the STRIP ROW, where the value under
        // SHIFT+LEFT/RIGHT is THE SLOT SELECTOR itself (s92, §6.1's
        // chip; `.syn` is the chip stood on, `.strip` the speed road)
        .ShiftLeft => {
            if (st.dust_ed.zone == .strip or st.dust_ed.zone == .syn)
                return dustSlotStep(sess, st, -1);
            return dustAct(sess, st, &dust_scratch, dustedit.nudge(&st.dust_ed, patch, &dust_scratch, -1, false));
        },
        .ShiftRight => {
            if (st.dust_ed.zone == .strip or st.dust_ed.zone == .syn)
                return dustSlotStep(sess, st, 1);
            return dustAct(sess, st, &dust_scratch, dustedit.nudge(&st.dust_ed, patch, &dust_scratch, 1, false));
        },
        .ShiftUp => return dustAct(sess, st, &dust_scratch, dustedit.nudge(&st.dust_ed, patch, &dust_scratch, 1, true)),
        .ShiftDown => return dustAct(sess, st, &dust_scratch, dustedit.nudge(&st.dust_ed, patch, &dust_scratch, -1, true)),
        .Enter => {
            if (st.dust_ed.zone == .strip or st.dust_ed.zone == .syn) {
                _ = dustedit.moveVert(&st.dust_ed, patch, 1); // step into the face
                return true;
            }
            // XIII.c — THE PICKER IS THE TEACHER (§6.1): ten sources and
            // twenty-two destinations are a vocabulary, so ENTER opens
            // the list with a line per entry. SHIFT+arrows still cycle
            // them in place, which is the speed road.
            if (dustedit.pickAt(&st.dust_ed)) |what| {
                fxPickShow(st, if (what == .src) .dust_src else .dust_dst, dustedit.pickCur(patch, &st.dust_ed));
                return true;
            }
            return dustAct(sess, st, &dust_scratch, dustedit.command(&st.dust_ed, patch, &dust_scratch, .insert_below));
        },
        // s80's sentence, one editor over: ENTER inserts BELOW,
        // SHIFT+BACKSPACE ABOVE, BACKSPACE deletes. (There is no
        // ShiftBackspace KeyType — the flag rides the plain one.)
        .Backspace, .Delete => return dustAct(sess, st, &dust_scratch, dustedit.command(
            &st.dust_ed,
            patch,
            &dust_scratch,
            if (k.shift and k.type == .Backspace) .insert_above else .backspace,
        )),
        .Home => {
            st.dust_ed.row = 0;
            st.dust_ed.cur = 0;
            st.dust_ed.mod_row = 0;
            st.dust_ed.mod_col = 0;
            dustedit.refocus(&st.dust_ed, patch);
        },
        else => return false,
    }
    return true;
}

/// THE SLOT SELECTOR's own key (s92, §6.1): SHIFT+LEFT/RIGHT on the
/// strip walks the ARMED slots — parked ones are not stops, the ends
/// hold (the subtune picker's clamp) — and the faces follow to the
/// patch the slot PLAYS, so picking a slot answers "what does SYN2
/// sound like" in one gesture. `syncDustToState` never fights this:
/// it only repairs a slot that stops being armed.
fn dustSlotStep(sess: *Session, st: *hud.State, dir: i32) bool {
    var sbuf: [96]u8 = undefined;
    const cap: i32 = @intCast(sidrig.MAX_DUST);
    var next: i32 = @as(i32, st.dust_slot) + dir;
    while (next >= 0 and next < cap) : (next += dir) {
        if (st.rig.dustOn(@intCast(next))) break;
    } else {
        if (st.rig.dustCount() <= 1)
            st.setStatus(std.fmt.bufPrint(&sbuf, "DUST{d} is the only armed slot - " ++
                "SETUP on the project page arms more", .{
                @as(usize, st.dust_slot) + 1,
            }) catch "one armed slot")
        else
            st.setStatus(std.fmt.bufPrint(&sbuf, "DUST{d} - no armed slot further " ++
                "{s}", .{
                @as(usize, st.dust_slot) + 1,
                @as([]const u8, if (dir < 0) "left" else "right"),
            }) catch "the end of the armed slots");
        return true;
    }
    dustSlotSet(sess, st, @intCast(next));
    return true;
}

/// Land the selector on an ARMED slot: the faces follow to the patch
/// it plays, the receipt names both. Shared by the SHIFT+arrows walk
/// and the chip's own typed digit (s92).
fn dustSlotSet(sess: *Session, st: *hud.State, slot: usize) void {
    var sbuf: [96]u8 = undefined;
    st.dust_slot = @intCast(slot);
    const pi: usize = @min(st.rig.dust[slot].patch, dustm.PATCHES - 1);
    if (st.secExists(.dust)) st.selectSlot(st.secBase(.dust) + pi);
    st.ins_focus = .editor; // the faces stay under the cursor
    const nm = sess.dust_bank[pi].nameTrim();
    st.setStatus(std.fmt.bufPrint(&sbuf, "DUST{d} - the faces show D{X:0>2}{s}{s}, the piano plays this slot (SPACE = JAM)", .{
        @as(usize, st.dust_slot) + 1,
        pi + 1,
        @as([]const u8, if (nm.len > 0) " " else ""),
        nm,
    }) catch "the DUST slot");
}

/// The scratch patch every reducer call writes into (1.4 KB — too big
/// for a return value, and only ever touched from the UI thread).
var dust_scratch: dustm.Patch = .{};

// ------------------------------------------------------------ DUSK (XIV)

var dusk_scratch: duskm.Patch = .{};

/// Publish one K## edit into the live patch and record it — dustApply's
/// contract one bank over, plus the one thing DUST never needed: a
/// STRUCTURAL edit (`sample`/`frame_len`) owns frame MEMORY, so the
/// store returns true and the caller runs the device-stopped cycle
/// (`wireDusk` rebuilds the sets inside `buildGraph`).
fn duskApply(sess: *Session, st: *hud.State, out: *const duskm.Patch, what: duskedit.What) bool {
    const ki = st.duskSelIdx() orelse return false;
    const live = duskTarget(sess, st) orelse return false;
    // THE ENGINE GATE (A39's law, one bank over): LEFT ALONE means not
    // edited either — a v1 store would mangle fields a newer DUSK means
    // differently, then save the mangling.
    if (live.engine != duskm.ENGINE_DUSK_V1) {
        var ebuf: [96]u8 = undefined;
        st.setStatus(std.fmt.bufPrint(
            &ebuf,
            "K{X:0>2} RIDES ENGINE v{d} - THIS DUET PLAYS v1: PATCH KEPT AS-IS, NOT EDITED",
            .{ ki + 1, live.engine },
        ) catch "UNKNOWN ENGINE - PATCH KEPT AS-IS, NOT EDITED");
        return false;
    }
    const sc = undo.Scope{ .dusk = @intCast(ki) };
    var before_buf: [1024]u8 = undefined;
    var after_buf: [1024]u8 = undefined;
    switch (what) {
        .name => {
            sess.undo.push(
                sc,
                .du_name,
                .{ .blob = live.nameTrim() },
                .{ .blob = out.nameTrim() },
                undoRun(st),
            );
            live.name = out.name;
            return false;
        },
        .field => |f| {
            sess.undo.push(
                sc,
                .{ .du_field = @intFromEnum(f) },
                .{ .word = @bitCast(duskedit.value(live, f)) },
                .{ .word = @bitCast(duskedit.value(out, f)) },
                undoRun(st),
            );
            duskedit.store(live, f, duskedit.value(out, f));
            sess.dirty = true;
            st.dirty = true;
            return duskedit.structural(f);
        },
        // XIV.b — the tables, dust's three record shapes one bank over.
        // All LIVE: the per-instance scanners read the bank every span,
        // so no rebuild follows a table edit.
        .clock => |tb| {
            const b = std.mem.asBytes(live.clockAt(tb));
            @memcpy(before_buf[0..b.len], b);
            const a = std.mem.asBytes(out.clockAt(tb));
            @memcpy(after_buf[0..a.len], a);
            sess.undo.push(
                sc,
                .{ .du_clock = @intFromEnum(tb) },
                .{ .blob = before_buf[0..b.len] },
                .{ .blob = after_buf[0..a.len] },
                undoRun(st),
            );
            live.clockOf(tb).* = out.clockAt(tb).*;
            sess.dirty = true;
            st.dirty = true;
            return false;
        },
        .step => |sp| {
            const b = duskStepImage(live, sp.tab, sp.row);
            @memcpy(before_buf[0..b.len], b);
            const a = duskStepImage(out, sp.tab, sp.row);
            @memcpy(after_buf[0..a.len], a);
            sess.undo.push(
                sc,
                .{ .du_step = .{ .tab = @intFromEnum(sp.tab), .row = sp.row } },
                .{ .blob = before_buf[0..b.len] },
                .{ .blob = after_buf[0..a.len] },
                undoRun(st),
            );
            duskStepRestore(live, sp.tab, sp.row, a);
            sess.dirty = true;
            st.dirty = true;
            return false;
        },
        .table => |tb| {
            const b = duskTableImage(live, tb, &before_buf);
            const a = duskTableImage(out, tb, &after_buf);
            sess.undo.push(
                sc,
                .{ .du_table = @intFromEnum(tb) },
                .{ .blob = b },
                .{ .blob = a },
                undoRun(st),
            );
            duskTableRestore(live, tb, a);
            sess.dirty = true;
            st.dirty = true;
            return false;
        },
        // XIV.d — one whole modulator per record (XIII.c's rule, the
        // scope-relative du_* classes reused under `.dusk{K##}`). All
        // LIVE: the resolver reads the bank at span heads, so a route
        // typed under a held note starts moving with no rebuild.
        .lfo => |i| {
            if (i >= duskm.LFOS) return false;
            const b = std.mem.asBytes(&live.lfos[i]);
            @memcpy(before_buf[0..b.len], b);
            const a = std.mem.asBytes(&out.lfos[i]);
            @memcpy(after_buf[0..a.len], a);
            sess.undo.push(
                sc,
                .{ .du_lfo = i },
                .{ .blob = before_buf[0..b.len] },
                .{ .blob = after_buf[0..a.len] },
                undoRun(st),
            );
            live.lfos[i] = out.lfos[i];
            sess.dirty = true;
            st.dirty = true;
            return false;
        },
        .env => |i| {
            if (i >= duskm.MOD_ENVS) return false;
            const b = std.mem.asBytes(&live.mod_envs[i]);
            @memcpy(before_buf[0..b.len], b);
            const a = std.mem.asBytes(&out.mod_envs[i]);
            @memcpy(after_buf[0..a.len], a);
            sess.undo.push(
                sc,
                .{ .du_env = i },
                .{ .blob = before_buf[0..b.len] },
                .{ .blob = after_buf[0..a.len] },
                undoRun(st),
            );
            live.mod_envs[i] = out.mod_envs[i];
            sess.dirty = true;
            st.dirty = true;
            return false;
        },
        .route => |i| {
            if (i >= duskm.MOD_ROUTES) return false;
            const b = std.mem.asBytes(&live.routes[i]);
            @memcpy(before_buf[0..b.len], b);
            const a = std.mem.asBytes(&out.routes[i]);
            @memcpy(after_buf[0..a.len], a);
            sess.undo.push(
                sc,
                .{ .du_route = i },
                .{ .blob = before_buf[0..b.len] },
                .{ .blob = after_buf[0..a.len] },
                undoRun(st),
            );
            live.routes[i] = out.routes[i];
            sess.dirty = true;
            st.dirty = true;
            return false;
        },
        // XIV.f — one whole BINDING, dust's shape: velocity's is row 0
        // and the sixteen macro slots follow it. LIVE: the resolver
        // reads the bank at span heads.
        .bind => |i| {
            if (i >= duskedit.MACRO_ROWS) return false;
            const lb = duskedit.bindOf(live, i);
            const ob = duskedit.bindAt(out, i);
            const b = std.mem.asBytes(lb);
            @memcpy(before_buf[0..b.len], b);
            const a = std.mem.asBytes(ob);
            @memcpy(after_buf[0..a.len], a);
            sess.undo.push(
                sc,
                .{ .du_bind = i },
                .{ .blob = before_buf[0..b.len] },
                .{ .blob = after_buf[0..a.len] },
                undoRun(st),
            );
            lb.* = ob.*;
            sess.dirty = true;
            st.dirty = true;
            return false;
        },
    }
}

/// Run a reducer Action: apply + record, and when the store moved the
/// frame memory's inputs, the device-stopped cycle right behind it —
/// so the next note plays the sample the field now names.
fn duskAct(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    out: *const duskm.Patch,
    act: duskedit.Action,
) bool {
    switch (act) {
        .write => |what| {
            if (duskApply(sess, st, out, what)) {
                if (audio_ok.*) audio.stop();
                teardownGraph(allocator, sess, engine, rig, sid_ok);
                buildGraph(allocator, sess, engine, rig, sid_ok) catch {
                    teardownGraph(allocator, sess, engine, rig, sid_ok);
                };
                if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
                    audio_ok.* = false;
                };
            }
            return true;
        },
        .refuse => |why| {
            st.setStatusImportant(why);
            return true;
        },
        .pass => return false,
    }
}

/// One printable key inside the K## editor.
fn duskEditChar(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    ch: u8,
) bool {
    const patch = duskTarget(sess, st) orelse return false;
    // THE CHIP TAKES ITS NUMBER TYPED (the DUST rule): a digit picks
    // the armed slot; one that names nothing is CONSUMED with the
    // reason.
    if (st.dusk_ed.zone == .syn and ch >= '0' and ch <= '9') {
        var sbuf: [96]u8 = undefined;
        const n: usize = ch - '0';
        if (n >= 1 and n <= sidrig.MAX_DUSK) {
            if (st.rig.duskOn(n - 1)) {
                duskSlotSet(sess, st, n - 1);
            } else st.setStatus(std.fmt.bufPrint(&sbuf, "DUSK{d} is parked - " ++
                "SETUP on the project page arms it", .{n}) catch "parked");
        } else st.setStatus("the DUSK slots are 1-8");
        return true;
    }
    // THE REDUCER FIRST: a cell's own alphabet outranks the glance —
    // XIV.c's FILTER column is the face's first HEX alphabet, and a
    // follow toggle that eats 'f' would make $7FF untypeable (s96;
    // the same reorder landed on DUST's twin).
    if (duskAct(allocator, sess, st, engine, rig, sid_ok, audio_ok, &dusk_scratch, duskedit.key(&st.dusk_ed, patch, &dusk_scratch, ch)))
        return true;
    // 'f' follows the playhead on the cursor's column (the XIII.b
    // glance, one bank over) — nothing saves it, nothing records it
    if ((ch == 'f' or ch == 'F') and st.dusk_ed.face == .tables and
        st.dusk_ed.zone != .strip and st.dusk_ed.zone != .syn)
    {
        _ = duskedit.command(&st.dusk_ed, patch, &dusk_scratch, .toggle_follow);
        st.setStatus(if (st.dusk_ed.follow)
            "FOLLOW on - the table scrolls with the newest note's own playhead"
        else
            "FOLLOW off");
        return true;
    }
    return false;
}

/// The K## editor's navigation and value keys.
fn duskEditNav(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    k: anytype,
) bool {
    const patch = duskTarget(sess, st) orelse return false;
    switch (k.type) {
        .Escape => st.ins_focus = .rack,
        .Left => if (!duskedit.moveHoriz(&st.dusk_ed, patch, -1)) {
            st.ins_focus = .rack;
        },
        .Right => _ = duskedit.moveHoriz(&st.dusk_ed, patch, 1),
        .Up => if (!duskedit.moveVert(&st.dusk_ed, patch, -1)) {
            st.ins_focus = .rack;
        },
        .Down => _ = duskedit.moveVert(&st.dusk_ed, patch, 1),
        // LSDJ everywhere; on the strip SHIFT+LEFT/RIGHT is THE SLOT
        // SELECTOR itself (the DUST rule, one bank over)
        .ShiftLeft => {
            if (st.dusk_ed.zone == .strip or st.dusk_ed.zone == .syn)
                return duskSlotStep(sess, st, -1);
            return duskAct(allocator, sess, st, engine, rig, sid_ok, audio_ok, &dusk_scratch, duskedit.nudge(&st.dusk_ed, patch, &dusk_scratch, -1, false));
        },
        .ShiftRight => {
            if (st.dusk_ed.zone == .strip or st.dusk_ed.zone == .syn)
                return duskSlotStep(sess, st, 1);
            return duskAct(allocator, sess, st, engine, rig, sid_ok, audio_ok, &dusk_scratch, duskedit.nudge(&st.dusk_ed, patch, &dusk_scratch, 1, false));
        },
        .ShiftUp => return duskAct(allocator, sess, st, engine, rig, sid_ok, audio_ok, &dusk_scratch, duskedit.nudge(&st.dusk_ed, patch, &dusk_scratch, 1, true)),
        .ShiftDown => return duskAct(allocator, sess, st, engine, rig, sid_ok, audio_ok, &dusk_scratch, duskedit.nudge(&st.dusk_ed, patch, &dusk_scratch, -1, true)),
        .Enter => {
            if (st.dusk_ed.zone == .strip or st.dusk_ed.zone == .syn) {
                _ = duskedit.moveVert(&st.dusk_ed, patch, 1); // step into the face
                return true;
            }
            // XIV.d — THE PICKER IS THE TEACHER (the XIII.c ruling, one
            // bank over): twelve sources and seven destinations are a
            // vocabulary, so ENTER opens the list with a line per entry.
            if (duskedit.pickAt(&st.dusk_ed)) |what| {
                fxPickShow(st, if (what == .src) .dusk_src else .dusk_dst, duskedit.pickCur(patch, &st.dusk_ed));
                return true;
            }
            // s80's sentence, one editor over: ENTER inserts BELOW
            return duskAct(allocator, sess, st, engine, rig, sid_ok, audio_ok, &dusk_scratch, duskedit.command(&st.dusk_ed, patch, &dusk_scratch, .insert_below));
        },
        // ... SHIFT+BACKSPACE inserts ABOVE, BACKSPACE deletes. (There
        // is no ShiftBackspace KeyType — the flag rides the plain one.)
        .Backspace, .Delete => return duskAct(allocator, sess, st, engine, rig, sid_ok, audio_ok, &dusk_scratch, duskedit.command(
            &st.dusk_ed,
            patch,
            &dusk_scratch,
            if (k.shift and k.type == .Backspace) .insert_above else .backspace,
        )),
        .Home => {
            st.dusk_ed.cur = 0;
            st.dusk_ed.row = 0;
            st.dusk_ed.mod_row = 0;
            st.dusk_ed.mod_col = 0;
            duskedit.refocus(&st.dusk_ed, patch);
        },
        else => return false,
    }
    return true;
}

/// The DUSK slot selector's SHIFT+arrows walk (the DUST law).
fn duskSlotStep(sess: *Session, st: *hud.State, dir: i32) bool {
    var sbuf: [96]u8 = undefined;
    const cap: i32 = @intCast(sidrig.MAX_DUSK);
    var next: i32 = @as(i32, st.dusk_slot) + dir;
    while (next >= 0 and next < cap) : (next += dir) {
        if (st.rig.duskOn(@intCast(next))) break;
    } else {
        if (st.rig.duskCount() <= 1)
            st.setStatus(std.fmt.bufPrint(&sbuf, "DUSK{d} is the only armed slot - " ++
                "SETUP on the project page arms more", .{
                @as(usize, st.dusk_slot) + 1,
            }) catch "one armed slot")
        else
            st.setStatus(std.fmt.bufPrint(&sbuf, "DUSK{d} - no armed slot further " ++
                "{s}", .{
                @as(usize, st.dusk_slot) + 1,
                @as([]const u8, if (dir < 0) "left" else "right"),
            }) catch "the end of the armed slots");
        return true;
    }
    duskSlotSet(sess, st, @intCast(next));
    return true;
}

/// Land the DUSK selector on an ARMED slot; the faces follow.
fn duskSlotSet(sess: *Session, st: *hud.State, slot: usize) void {
    var sbuf: [96]u8 = undefined;
    st.dusk_slot = @intCast(slot);
    const pi: usize = @min(st.rig.dusk[slot].patch, duskm.PATCHES - 1);
    if (st.secExists(.dusk)) st.selectSlot(st.secBase(.dusk) + pi);
    st.ins_focus = .editor; // the faces stay under the cursor
    const nm = sess.dusk_bank[pi].nameTrim();
    st.setStatus(std.fmt.bufPrint(&sbuf, "DUSK{d} - the faces show K{X:0>2}{s}{s}, the piano plays this slot (SPACE = JAM)", .{
        @as(usize, st.dusk_slot) + 1,
        pi + 1,
        @as([]const u8, if (nm.len > 0) " " else ""),
        nm,
    }) catch "the DUSK slot");
}

/// The rack's `[+I##]` button, first half: OPEN THE PICKER (m64, the
/// VIII refinements). *"It shall pick the FIRST EMPTY instrument. And
/// when the button is pressed, a picker for all loaded samples is
/// presented ... when there is NO empty instrument, or there is NO
/// sample, then the button can be deactivated."*
///
/// The button IS drawn dim in both those cases; this is the other half
/// of that rule — a dim chip still answers ENTER, with the reason. The
/// alternative (a chip that does nothing at all) is the shape VIII.6
/// found in the status bar: silence reads as a broken key.
fn itiSeedOpen(st: *hud.State) void {
    const m = st.module orelse {
        st.setStatus("+I##: no IT module in this session");
        return;
    };
    if (!m.flags.instruments) {
        st.setStatus("+I##: needs INSTRUMENT mode - the PROJECT page's SOUNDS switch turns it on");
        return;
    }
    if (m.firstBlankInstrument() == null) {
        var buf: [120]u8 = undefined;
        st.setStatus(std.fmt.bufPrint(&buf, "+I##: every one of the {X:0>2} I## slots holds an instrument - BKSP clears one", .{
            m.instruments.len,
        }) catch "+I##: no empty I## slot");
        return;
    }
    if (st.pcmSlotCount() == 0) {
        // the sentence names the road, not the refusal (s46's rule):
        // an instrument IS a map over samples, so the samples come first
        st.setStatus("+I##: no samples yet - an instrument maps them, so LOAD or IMPORT one first");
        return;
    }
    st.seed_popup = true;
    st.seed = .{};
}

/// ... and the second half: the sample is picked, so the instrument can
/// be born. Every key maps to it and the slot takes ITS NAME — the I.2d
/// SEED OFFER's rule (one I## named after its sample), which is the same
/// sentence one gesture down.
///
/// Module surgery, so it runs the device-stopped cycle every load uses.
fn itiSeedCommit(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    smp: u8, // 1-based P##, already known to hold PCM
) void {
    var buf: [96]u8 = undefined;
    const m = sess.module orelse {
        st.setStatus("+I##: no IT module in this session");
        return;
    };
    // the sample's own name, at IT's 25-character instrument width; a
    // nameless sample leaves the field empty rather than inventing one
    const sname = blk: {
        if (smp == 0 or smp > m.samples.len) break :blk "";
        const raw = m.samples[smp - 1].name;
        const cut = raw[0..@min(raw.len, 25)];
        break :blk if (itf.nameIsBlank(cut)) "" else cut;
    };
    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    const n = m.appendInstrument(sname, smp) catch |err| blk: {
        st.setStatusImportant(if (err == error.TooManyInstruments)
            "+I##: every I## slot holds an instrument"
        else
            "+I##: out of memory");
        break :blk 0;
    };
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;
    if (n == 0) return;
    sess.dirty = true;
    st.dirty = true;
    st.selectSlot(n - 1);
    st.noteInsSelection();
    st.ins_focus = .editor;
    st.iti_ed = .{};
    insedit.refocus(&st.iti_ed, &m.instruments[n - 1]);
    // the cursor lands on the NAME field, and the receipt asks for the
    // one thing the pick could not supply
    st.setStatus(std.fmt.bufPrint(&buf, "I{X:0>2} created - every key plays P{X:0>2}{s}", .{
        n, smp,
        @as([]const u8, if (sname.len == 0) " - name it" else ""),
    }) catch "instrument created");
}

/// The SOUNDS switch's 1:1 SEED (I.2d): one I## per P##, each named
/// after its sample and mapping every key onto it — the shape a song
/// that grew up in sample mode already plays, now with instruments in
/// front to put envelopes on. Runs only off the offer's second ENTER
/// (an intent gate: flipping a mode must not create data by itself).
/// Module surgery, so the device-stopped cycle every load uses.
fn seedInstruments(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
) void {
    var buf: [96]u8 = undefined;
    const m = sess.module orelse return;
    if (m.sampleCount() == 0 or m.instrumentCount() != 0) return;
    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    var made: usize = 0;
    for (m.samples[0..m.sampleCount()], 0..) |*s, i| {
        _ = m.appendInstrument(s.name, @intCast(i + 1)) catch break;
        made += 1;
    }
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;
    if (made == 0) return;
    sess.dirty = true;
    st.dirty = true;
    // the rack grew `made` I## rows ABOVE the cursor: keep it naming
    // the same thing it named before the seed
    st.ins_sel += made;
    st.setStatus(std.fmt.bufPrint(&buf, "seeded I01-I{X:0>2}, one per sample - each plays its own P## on every key", .{
        made,
    }) catch "seeded I## 1:1 from the samples");
}

/// ^D on an I## entry: the rack's COPY, instrument flavour — settings,
/// map and envelopes all come along; the two slots share nothing after.
fn itiDuplicate(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
) void {
    var buf: [96]u8 = undefined;
    const idx = st.itiSelIdx() orelse return;
    const m = sess.module orelse return;
    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    const n = m.duplicateInstrument(idx) catch |err| blk: {
        st.setStatusImportant(if (err == error.TooManyInstruments)
            "COPY: 99 instruments is the IT format's limit"
        else
            "COPY: out of memory");
        break :blk 0;
    };
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;
    if (n == 0) return;
    sess.dirty = true;
    st.dirty = true;
    st.selectSlot(n - 1);
    st.noteInsSelection();
    st.ins_focus = .editor;
    insedit.refocus(&st.iti_ed, &m.instruments[n - 1]);
    st.setStatus(std.fmt.bufPrint(&buf, "I{X:0>2} COPY of {s} - name it", .{
        n, m.instruments[idx].name,
    }) catch "instrument copied");
}

/// ^D on a P## entry: another slot with the same PCM and the same
/// settings — the sample side of the rack's COPY. Loop points, tuning
/// and volumes all come along; the two slots share nothing afterwards,
/// so the copy is somewhere to try a different loop.
///
/// The sample list is a slice the audio thread's voices point INTO, so
/// growing it runs the same device-stopped cycle every load uses.
fn smpDuplicate(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
) void {
    var buf: [96]u8 = undefined;
    const idx = st.smpSelIdx() orelse {
        st.setStatus("COPY: select a sample (P##) or a SID instrument (S##)");
        return;
    };
    const m = sess.module orelse return;
    if (m.samples[idx].data.len == 0) {
        st.setStatus("COPY: this slot carries no PCM");
        return;
    }

    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    const n = m.duplicateSample(idx) catch |err| blk: {
        st.setStatusImportant(if (err == error.TooManySamples)
            "COPY: every P## slot holds a sample - BKSP clears one"
        else
            "COPY: out of memory");
        break :blk 0;
    };
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;
    if (n == 0) return;
    sess.dirty = true;
    st.dirty = true;
    st.selectSlot(st.itInsCount() + n - 1);
    st.noteInsSelection();
    st.ins_focus = .editor;
    st.smp_ed = .{};
    smpedit.refocus(&st.smp_ed, &m.samples[n - 1]);
    st.setStatus(std.fmt.bufPrint(&buf, "P{X:0>2} COPY of {s} - name it", .{
        n, m.samples[idx].name,
    }) catch "sample copied");
}

// ===================================================== THE RACK DELETE
// (II.3). One mutation body serves the live BKSP, redo, and — inverted
// — undo, so the history can never drift from the verb (M14's "undo
// does not get its own store path", applied to the cross-scope class).
//
// THE RENUMBERING IS THE POINT: the 1-based slot number IS what
// references store — PCM cells' ins bytes (sample mode), instrument-
// mode cells (I##), SD cells (S##), every note map's sample field. The
// package records the object VERBATIM (arena pointers stay valid — the
// arena never frees), the slot, and the COORDINATES of every reference
// the delete emptied, because a restored 0 is ambiguous. The same pass
// renumbers the undo RECORDS (M14 rule 3) and renames the per-slot
// scope KEYS, so a slot's history follows its object.

/// Bit ch set = that pattern channel is bound to a SID voice (its ins
/// byte speaks the .swi pool, not the sample/instrument list).
fn sidChanMask(sess: *const Session) u64 {
    var mask: u64 = 0;
    for (sess.sid_channels[0..sess.sid_chan_count]) |c| {
        if (c < 64) mask |= @as(u64, 1) << @intCast(c);
    }
    return mask;
}

/// Snapshot everything a delete owes the history, BEFORE any mutation.
/// Returns the packed blob (caller frees; the store dupes it).
fn collectRackDel(
    allocator: std.mem.Allocator,
    sess: *Session,
    kind: undo.RackKind,
    idx: usize,
    with_notes: bool,
) ?[]u8 {
    var cells: std.ArrayList(u8) = .{};
    defer cells.deinit(allocator);
    var maps: std.ArrayList(u8) = .{};
    defer maps.deinit(allocator);
    const gone: u8 = @intCast(idx + 1);

    // M27: plain CLEAR touches NOTHING but the slot, so it collects no
    // coordinates at all — the package is the object and its number.
    // CLEAR+NOTES is the verb that reaches into the song.
    var d = undo.RackDel{ .kind = kind, .at = @intCast(idx), .with_notes = with_notes };
    var obj_buf: [1024]u8 = undefined;
    comptime std.debug.assert(@sizeOf(itf.Sample) <= 1024);
    comptime std.debug.assert(@sizeOf(itf.Instrument) <= 1024);
    comptime std.debug.assert(@sizeOf(swinst.SwInstrument) <= 1024);
    switch (kind) {
        .sample => {
            const m = sess.module orelse return null;
            if (idx >= m.samples.len) return null;
            d.cells_on = !m.flags.instruments;
            d.name = m.samples[idx].name;
            const bytes = std.mem.asBytes(&m.samples[idx]);
            @memcpy(obj_buf[0..bytes.len], bytes);
            d.obj = obj_buf[0..bytes.len];
            if (with_notes) {
                if (d.cells_on)
                    collectCellRefs(allocator, m, ~sidChanMask(sess), 0xFF, gone, &cells) catch return null;
                for (m.instruments, 0..) |*ins, ii| {
                    for (&ins.note_map, 0..) |*e, key| {
                        if (e.sample != gone) continue;
                        appendCoord(allocator, &maps, @intCast(ii), @intCast(key)) catch return null;
                    }
                }
            }
        },
        .instrument => {
            const m = sess.module orelse return null;
            if (idx >= m.instruments.len) return null;
            d.cells_on = m.flags.instruments;
            d.name = m.instruments[idx].name;
            const bytes = std.mem.asBytes(&m.instruments[idx]);
            if (bytes.len > obj_buf.len) return null;
            @memcpy(obj_buf[0..bytes.len], bytes);
            d.obj = obj_buf[0..bytes.len];
            if (with_notes and d.cells_on)
                collectCellRefs(allocator, m, ~sidChanMask(sess), 0xFF, gone, &cells) catch return null;
        },
        .swi => {
            if (idx >= sess.swi_pool.insts.len) return null;
            d.cells_on = true;
            // the name the RACK shows (the instrument's own), not the
            // pool's file basename — receipts speak the list's language;
            // the basename rides along for the pool-slot restore
            d.name = sess.swi_pool.insts[idx].nameTrim();
            d.file = sess.swi_pool.names[idx];
            d.path = sess.swi_pool.paths[idx];
            d.dirty = sess.swi_pool.dirty[idx];
            const bytes = std.mem.asBytes(&sess.swi_pool.insts[idx]);
            if (bytes.len > obj_buf.len) return null;
            @memcpy(obj_buf[0..bytes.len], bytes);
            d.obj = obj_buf[0..bytes.len];
            if (with_notes) {
                if (sess.module) |m|
                    collectCellRefs(allocator, m, sidChanMask(sess), 0x3E, gone, &cells) catch return null;
            }
        },
        // W## (IV.1): the references are the SWM's OWN pattern rows —
        // the coordinate triple is (pattern, row, 0), not an IT cell
        .swm_inst => {
            const sm = sess.sw_module orelse return null;
            if (idx >= sm.instruments.len) return null;
            d.cells_on = true;
            d.name = sm.instruments[idx].nameTrim();
            const bytes = std.mem.asBytes(&sm.instruments[idx]);
            if (bytes.len > obj_buf.len) return null;
            @memcpy(obj_buf[0..bytes.len], bytes);
            d.obj = obj_buf[0..bytes.len];
            if (with_notes) collectSwmRowRefs(allocator, sm, gone, &cells) catch return null;
        },
    }
    d.cells = cells.items;
    d.maps = maps.items;
    return d.pack(allocator) catch null;
}

fn appendCoord(allocator: std.mem.Allocator, out: *std.ArrayList(u8), a: u16, b: u16) !void {
    var buf: [6]u8 = undefined;
    std.mem.writeInt(u16, buf[0..2], a, .little);
    std.mem.writeInt(u16, buf[2..4], b, .little);
    std.mem.writeInt(u16, buf[4..6], 0, .little);
    try out.appendSlice(allocator, &buf);
}

/// Every SWM pattern row whose ins byte == gone, as (pattern, row, 0)
/// coordinates. The namespace rule is built in: a W## number is
/// $01-$3E — $3F legato and $40+ small-FX only LOOK like references.
/// Coordinates only; nothing mutates here.
fn collectSwmRowRefs(
    allocator: std.mem.Allocator,
    sm: *const swmod.SwModule,
    gone: u8,
    out: *std.ArrayList(u8),
) !void {
    if (gone == 0 or gone > 0x3E) return;
    for (sm.patterns, 0..) |*pat, pi| {
        if (!pat.live()) continue; // M27: the shared silence names nothing
        for (pat.rows_data, 0..) |r, ri| {
            if (r.ins != gone) continue;
            // M27: the ROW's own bytes ride along — CLEAR+NOTES wipes
            // the whole row and only these can bring it back
            var buf: [undo.RackDel.CELL_ENT]u8 = @splat(0);
            std.mem.writeInt(u16, buf[0..2], @intCast(pi), .little);
            std.mem.writeInt(u16, buf[2..4], @intCast(ri), .little);
            buf[6] = r.note;
            buf[7] = r.ins;
            buf[10] = r.fx;
            buf[11] = r.val;
            try out.appendSlice(allocator, &buf);
        }
    }
}

/// Every cell on a masked channel whose ins byte == gone (and inside
/// the namespace's byte range — SD columns cap at $3E, legato/FX
/// beyond). Coordinates only; nothing mutates here.
fn collectCellRefs(
    allocator: std.mem.Allocator,
    m: *const itf.Module,
    chan_mask: u64,
    max_ins: u8,
    gone: u8,
    out: *std.ArrayList(u8),
) !void {
    for (m.patterns, 0..) |*pat, pi| {
        if (!pat.live()) continue; // M27: the shared silence names nothing
        var r: usize = 0;
        while (r < pat.rows) : (r += 1) {
            var ch: usize = 0;
            while (ch < itf.MAX_CHANNELS) : (ch += 1) {
                if ((chan_mask >> @intCast(ch)) & 1 == 0) continue;
                const cell = pat.at(r, ch);
                if (cell.ins != gone or cell.ins > max_ins) continue;
                // M27: the CELL's own bytes ride along — CLEAR+NOTES
                // wipes note, volume and effect too, and only these can
                // bring them back
                var buf: [undo.RackDel.CELL_ENT]u8 = undefined;
                std.mem.writeInt(u16, buf[0..2], @intCast(pi), .little);
                std.mem.writeInt(u16, buf[2..4], @intCast(r), .little);
                std.mem.writeInt(u16, buf[4..6], @intCast(ch), .little);
                buf[6] = cell.note;
                buf[7] = cell.ins;
                buf[8] = @intFromEnum(cell.volcmd);
                buf[9] = cell.volparam;
                buf[10] = cell.fx;
                buf[11] = cell.fxparam;
                try out.appendSlice(allocator, &buf);
            }
        }
    }
}

/// THE CLEAR DIRECTION (the live verb and every redo) — M27.
///
/// This function used to be the hardest one in the file: remove the
/// object, SHIFT every reference above the hole, and drag the undo
/// records and scope keys through the same renumbering. Under THE SLOT
/// LAW none of that exists. The slot goes back to blank and stays where
/// it is, so every typed number in the song still means what it meant —
/// which is the whole reason m64 asked for the block:
///
///   "Users work weeks on a song. They memorize which instrument is
///    which. When we DELETE an instrument we renumber - BAD UX."
///
/// CLEAR+NOTES (m64's second verb) is the only part that touches
/// anything else: it wipes the WHOLE cell — note, volume and effect —
/// wherever the slot was used, which is strictly more than the old
/// DELETE ever did (that only zeroed the `ins` byte). Runs with the
/// graph torn down: the audio thread reads sample PCM and instrument
/// bytes straight out of these slots.
fn rackDelApply(allocator: std.mem.Allocator, sess: *Session, st: *hud.State, d: *const undo.RackDel) usize {
    switch (d.kind) {
        .sample => {
            const m = sess.module orelse return 0;
            if (d.with_notes) {
                clearCoordCells(m, d);
                var i: usize = 0;
                while (i < d.nMaps()) : (i += 1) {
                    const c = d.mapAt(i);
                    if (c.a < m.instruments.len and c.b < 120)
                        m.instruments[c.a].note_map[c.b].sample = 0;
                }
            }
            m.clearSample(d.at) catch {};
            sess.undo.clearScope(.{ .sample = d.at });
        },
        .instrument => {
            const m = sess.module orelse return 0;
            if (d.with_notes) clearCoordCells(m, d);
            m.clearInstrument(d.at) catch {};
            sess.undo.clearScope(.{ .it_instrument = d.at });
        },
        .swi => {
            if (sess.module) |m| {
                if (d.with_notes) clearCoordCells(m, d);
            }
            poolClear(&sess.swi_pool, allocator, d.at);
            sess.undo.clearScope(.{ .swi = .{ .bank = .pool, .idx = d.at } });
        },
        .swm_inst => {
            const sm = sess.sw_module orelse return 0;
            if (d.with_notes) clearSwmCoordRows(sm, d);
            if (d.at < sm.instruments.len)
                sm.instruments[d.at] = swinst.blankInstrument();
            sess.undo.clearScope(.{ .swi = .{ .bank = .swm, .idx = d.at } });
            sess.swm_dirty = true;
        },
    }
    st.dirty = true;
    st.ins_focus = .rack;
    st.last_pcm_sel = null;
    st.last_sid_sel = null;
    return d.nCells();
}

/// The UNDO direction: put the object back at its slot — verbatim, and
/// nowhere else, because nothing moved — and restore the cells
/// CLEAR+NOTES took. Runs with the graph torn down. The restored
/// object's own edit history died with the clear (documented: the
/// record lives in THE RACK, the slot starts fresh).
fn rackDelRevert(allocator: std.mem.Allocator, sess: *Session, st: *hud.State, d: *const undo.RackDel) void {
    const slot: u8 = @intCast(d.at + 1);
    switch (d.kind) {
        .sample => {
            const m = sess.module orelse return;
            if (d.obj.len != @sizeOf(itf.Sample)) return;
            m.setSample(d.at, std.mem.bytesToValue(itf.Sample, d.obj[0..@sizeOf(itf.Sample)])) catch return;
            restoreCoordCells(m, d);
            var i: usize = 0;
            while (i < d.nMaps()) : (i += 1) {
                const c = d.mapAt(i);
                if (c.a < m.instruments.len and c.b < 120)
                    m.instruments[c.a].note_map[c.b].sample = slot;
            }
            st.selectSlot(st.itInsCount() + d.at);
        },
        .instrument => {
            const m = sess.module orelse return;
            if (d.obj.len != @sizeOf(itf.Instrument)) return;
            m.setInstrument(d.at, std.mem.bytesToValue(itf.Instrument, d.obj[0..@sizeOf(itf.Instrument)])) catch return;
            restoreCoordCells(m, d);
            st.selectSlot(d.at);
        },
        .swi => {
            if (d.obj.len != @sizeOf(swinst.SwInstrument)) return;
            const inst = std.mem.bytesToValue(swinst.SwInstrument, d.obj[0..@sizeOf(swinst.SwInstrument)]);
            poolSet(allocator, &sess.swi_pool, d.at, inst, d.file, d.path, d.dirty) catch return;
            if (sess.module) |m| restoreCoordCells(m, d);
            st.selectSlot(st.sidBase() + d.at);
        },
        .swm_inst => {
            const sm = sess.sw_module orelse return;
            if (d.obj.len != @sizeOf(swinst.SwInstrument)) return;
            if (d.at >= sm.instruments.len) return;
            sm.instruments[d.at] = std.mem.bytesToValue(swinst.SwInstrument, d.obj[0..@sizeOf(swinst.SwInstrument)]);
            restoreSwmCoordRows(sm, d);
            sess.swm_dirty = true;
            st.selectSlot(st.sidBase() + sess.swi_pool.insts.len + d.at);
        },
    }
    st.dirty = true;
    st.ins_focus = .rack;
    st.last_pcm_sel = null;
    st.last_sid_sel = null;
}

/// CLEAR+NOTES: wipe the WHOLE cell at every recorded coordinate —
/// note, instrument, volume and effect. m64's verb, and strictly more
/// than the old DELETE, which only ever zeroed the `ins` byte.
fn clearCoordCells(m: *itf.Module, d: *const undo.RackDel) void {
    var i: usize = 0;
    while (i < d.nCells()) : (i += 1) {
        const c = d.cellAt(i);
        if (c.a >= m.patterns.len) continue;
        const pat = &m.patterns[c.a];
        if (!pat.live() or c.b >= pat.rows or c.c >= itf.MAX_CHANNELS) continue;
        pat.cells[@as(usize, c.b) * itf.MAX_CHANNELS + c.c] = .{};
    }
}

/// ... and put every one of them back from the bytes the record kept.
fn restoreCoordCells(m: *itf.Module, d: *const undo.RackDel) void {
    var i: usize = 0;
    while (i < d.nCells()) : (i += 1) {
        const c = d.cellAt(i);
        if (c.a >= m.patterns.len) continue;
        m.materializePattern(c.a) catch continue;
        const pat = &m.patterns[c.a];
        if (c.b >= pat.rows or c.c >= itf.MAX_CHANNELS) continue;
        const b = d.cellBytesAt(i);
        writeCell(pat, c.b, c.c, .{
            .note = b[0],
            .ins = b[1],
            .volcmd = std.meta.intToEnum(itf.VolCmd, b[2]) catch .none,
            .volparam = b[3],
            .fx = b[4],
            .fxparam = b[5],
        });
    }
}

/// Write ins = 0 at every recorded SWM row coordinate (IV.1). Runs
/// with the graph torn down — plain stores, no live-publish dance.
fn clearSwmCoordRows(sm: *swmod.SwModule, d: *const undo.RackDel) void {
    var i: usize = 0;
    while (i < d.nCells()) : (i += 1) {
        const c = d.cellAt(i);
        if (c.a >= sm.patterns.len) continue;
        if (!sm.materializePattern(c.a)) continue;
        const pat = &sm.patterns[c.a];
        if (c.b >= pat.len()) continue;
        pat.rows_data[c.b] = .{};
    }
}

/// ... and put every one of them back from the bytes the record kept
/// (the CLEAR+NOTES payload: note, ins, fx, val).
fn restoreSwmCoordRows(sm: *swmod.SwModule, d: *const undo.RackDel) void {
    var i: usize = 0;
    while (i < d.nCells()) : (i += 1) {
        const c = d.cellAt(i);
        if (c.a >= sm.patterns.len) continue;
        if (!sm.materializePattern(c.a)) continue;
        const pat = &sm.patterns[c.a];
        if (c.b >= pat.len()) continue;
        const b = d.cellBytesAt(i);
        writeSwRow(pat, c.b, .{ .note = b[0], .ins = b[1], .fx = b[4], .val = b[5] });
    }
}



/// CLEAR (and m64's CLEAR+NOTES) on whatever slot the rack cursor
/// names — the one road BKSP/DEL and the detail pane's own buttons
/// both take (VIII.3b). What it resolves is exactly the rack's four
/// kinds; the guards are the ones each kind already had.
fn rackClearVerb(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    with_notes: bool,
) void {
    if (st.ins_sel >= st.insCount()) return; // the button row owns no slot
    if (st.itiSelIdx()) |i| {
        rackDeleteVerb(allocator, sess, st, engine, rig, sid_ok, audio_ok, .instrument, i, with_notes);
        return;
    }
    if (st.smpSelIdx()) |i| {
        rackDeleteVerb(allocator, sess, st, engine, rig, sid_ok, audio_ok, .sample, i, with_notes);
        return;
    }
    const base = st.sidBase();
    if (st.ins_sel < base) return;
    const i = st.ins_sel - base;
    if (i >= sess.swi_pool.insts.len) {
        // a W##: the .swm's own bank (IV.1). One guard: SW's own files
        // always carry an instrument, so the LAST one stays — a bank
        // the format can't write refuses with the reason, not a crash
        // three saves later
        const sm = sess.sw_module orelse return;
        const wi = i - sess.swi_pool.insts.len;
        if (wi >= sm.instruments.len) return;
        if (sm.instrumentCount() <= 1 and wi == 0) {
            st.setStatusImportant("CLEAR: the bank keeps W01 - a .swm wants at least one instrument");
            return;
        }
        rackDeleteVerb(allocator, sess, st, engine, rig, sid_ok, audio_ok, .swm_inst, wi, with_notes);
        return;
    }
    rackDeleteVerb(allocator, sess, st, engine, rig, sid_ok, audio_ok, .swi, i, with_notes);
}

/// Where a per-slot [LOAD] must land, IF the open it is answering came
/// from one (VIII.3b). `sess.load_into` is a global rack index; this
/// turns it into a section-local one, and answers null whenever the
/// index does not belong to the section asking — so a `.wav` opened
/// while the cursor stood on a W## falls back to the first-blank rule
/// instead of landing somewhere absurd.
///
/// It CONSUMES nothing: `applyOpen` clears the rider once, after both
/// branches have had their turn.
fn slotDest(sess: *const Session, st: *const hud.State, sec: hud.RackSec) ?usize {
    const idx = sess.load_into orelse return null;
    const base = st.secBase(sec);
    if (idx < base) return null;
    const off = idx - base;
    return if (off < st.secSlots(sec)) off else null;
}

/// THE SLOT'S VERBS, fired from the detail pane's own button row
/// (VIII.3b, m64: *"the user chooses a sample by number and THERE can
/// do: CLEAR, LOAD SAMPLE, SAVE"*). ONE road for all four slot kinds,
/// because the verbs belong to the SLOT and not to the editor drawing
/// it — the three panes only differ in which of them they offer.
///
/// LOAD lands IN this slot rather than in the first blank one, which is
/// the whole point of a per-slot button: clear `15`, load a new sample
/// into `15`, and the part it played comes straight back.
fn slotVerb(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    dlg: *filedialog.FileDialog,
    cfg: *configm.Config,
    verb: screens.SlotBtn,
) void {
    switch (verb) {
        .clear => rackClearVerb(allocator, sess, st, engine, rig, sid_ok, audio_ok, false),
        .clear_notes => rackClearVerb(allocator, sess, st, engine, rig, sid_ok, audio_ok, true),
        .load => {
            // the INSTRUMENT dialog, narrowed by the file mode exactly
            // as the rack's own LOAD button narrows it (s46) — only the
            // DESTINATION differs, and it rides `load_into`
            sess.load_into = st.ins_sel;
            dlg.openFor(.swi, st.fileMode(), cfg);
        },
        .save => {
            if (st.smpSelIdx() != null) {
                exportSampleWav(sess, st); // the ^B road: a .wav beside the song
                return;
            }
            const base = st.sidBase();
            if (st.ins_sel >= base and st.ins_sel < st.insCount())
                openSwiSaveDialog(sess, st, dlg, cfg, st.ins_sel - base);
        },
        // M40: only a P## carries this button, but the gate stays —
        // the verb road is shared and a stray fire must do nothing
        .edit => if (st.smpSelIdx() != null)
            pcmOpen(allocator, sess, st),
    }
}

/// The LIVE verb: BKSP on a rack entry. No confirm gate any more —
/// the record IS the safety (M14's criterion: a verb may drop its
/// gate the day it carries an undo record).
fn rackDeleteVerb(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    kind: undo.RackKind,
    idx: usize,
    with_notes: bool,
) void {
    var buf: [128]u8 = undefined;
    const pkg = collectRackDel(allocator, sess, kind, idx, with_notes) orelse {
        st.setStatus("CLEAR: nothing to clear here");
        return;
    };
    defer allocator.free(pkg);
    const d = undo.RackDel.unpack(pkg) orelse return;

    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    const shifted = rackDelApply(allocator, sess, st, &d);
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;
    syncRackMirrors(sess, st, rig, sid_ok);

    sess.undo.closeRun();
    sess.undo.push(.rack, .rack_del, .{ .blob = pkg }, .none, undoRun(st));
    sess.undo.closeRun();

    _ = shifted;
    var sb: [4]u8 = undefined;
    // M27's receipt says the thing that changed about this verb: the
    // slot is EMPTY, not gone, and no other number moved.
    const refs = d.nCells() + d.nMaps();
    st.setStatus((if (with_notes)
        std.fmt.bufPrint(&buf, "CLEARED {s} \"{s}\" + {d} note(s) - no other slot moved - ^Z takes it back", .{
            d.slotText(&sb), d.name, refs,
        })
    else
        std.fmt.bufPrint(&buf, "CLEARED {s} \"{s}\" - the slot stays, no other number moved - ^Z takes it back", .{
            d.slotText(&sb), d.name,
        })) catch "CLEARED - ^Z takes it back");
}

/// The rack's live-view mirrors, shared by the delete verb and the
/// undo road (the pool slices move; the meters and jam must follow).
fn syncRackMirrors(sess: *Session, st: *hud.State, rig: *swrig.SidRig, sid_ok: bool) void {
    st.sid_pool = sess.swi_pool.insts;
    st.sid_files = sess.swi_pool.names;
    st.swi_dirty = sess.swi_pool.dirty;
    mixMirror(st, sess);
    st.mix_sid_mute = sess.sid_mute;
    st.mix_strip_mute = sess.strip_mute;
    st.mix_solo_chans = sess.solo_chans;
    st.mix_solo_strips = sess.solo_strips;
    publishFxGlances(sess, st); // the return strips' glances (XI.2)
    for (0..sidrig.MAX_SIDS) |mci| st.mix_chip_pan[mci] = sess.rig.chips[mci].pan;
    st.jam_ready = sid_ok and rig.jam.count() > 0;
    // M27: the rack's cursor belongs to the section on screen, and
    // which section that IS depends on what just got mirrored (a
    // sample-mode song opens on P##, an .swm on W##).
    st.syncRackSel();
}

/// Is this pattern channel bound to a SID voice? (Its ins column speaks
/// the .swi pool, not the sample list.)
fn isSidChannel(sess: *const Session, ch: usize) bool {
    for (sess.sid_channels[0..sess.sid_chan_count]) |c| {
        if (c == ch) return true;
    }
    return false;
}

/// One chip's voice envelope (engine atomic) as 0..1 — pulse/flash
/// source. Chip 0 for the SWM transport, which owns SID 0 alone.
fn envLevel(engine: *sid_eng.SidEngine, chip: usize, v: usize) f32 {
    const e = engine.env_pub[@min(chip, sidrig.MAX_SIDS - 1)][@min(v, 2)];
    return @as(f32, @floatFromInt(e.load(.monotonic))) / 255.0;
}

/// Visualizer screen: LEFT/RIGHT cycle the ENABLED visualizations
/// (parked ones stay reachable via --viz only), UP/DOWN the bar style
/// (VU/SPECTRUM only — the other modes own their look).
fn vizNav(st: *hud.State, k: anytype) bool {
    const n = hud.VIZ_ENABLED.len;
    var cur: usize = 0; // a parked mode re-enters the cycle at the front
    for (hud.VIZ_ENABLED, 0..) |e, idx| {
        if (e == st.viz) cur = idx;
    }
    switch (k.type) {
        .Left => st.viz = hud.VIZ_ENABLED[(cur + n - 1) % n],
        .Right => st.viz = hud.VIZ_ENABLED[(cur + 1) % n],
        .Up, .Down => {
            if (st.viz != .vu and st.viz != .spectrum) return false;
            const m = @typeInfo(hud.BarStyle).@"enum".fields.len;
            const cs: usize = @intFromEnum(st.bar_style);
            st.bar_style = @enumFromInt(if (k.type == .Up) (cs + 1) % m else (cs + m - 1) % m);
            st.setStatus(switch (st.bar_style) {
                .clean => "BARS: NORMAL",
                .scan => "BARS: SCANLINES",
                .gap => "BARS: GAP",
            });
        },
        else => return false,
    }
    return true;
}

/// Screen-transition side effects (jam mode enters/leaves with the
/// instruments screen); call AFTER the map cursor / page moved.
fn pageTransitions(
    st: *hud.State,
    rig: *swrig.SidRig,
    engine: *sid_eng.SidEngine,
    sid_ok: bool,
    old: hud.Page,
) void {
    const new = st.page();
    if (old == new or !sid_ok) return;
    // the jam lane lives on BOTH the instruments page and the pattern
    // page (JAM mode + the editor's note previews)
    const was_jam = old == .instruments or old == .pattern;
    const is_jam = new == .instruments or new == .pattern;
    if (was_jam and !is_jam) {
        rig.jam.pushAllOff();
        if (rig.song == null and rig.getMode() != .hybrid) {
            rig.setMode(.off);
            engine.enabled.store(false, .release);
        }
    }
    if (is_jam and !was_jam) {
        rig.jam.reset_request.store(true, .release);
        if (rig.song == null and rig.getMode() != .hybrid) rig.setMode(.jam);
        engine.enabled.store(true, .release);
    }
}

/// Tracker-piano mapping — patedit owns the one table (the editor's
/// note field and the jam paths must agree key for key).
const jamSemitone = patedit.pianoSemitone;

/// SW note value (1 = C-1) for a jam key at the given base octave.
fn jamNoteVal(octave: u8, semi: u8) u8 {
    const n: u16 = @as(u16, octave) * 12 + semi + 1;
    return @intCast(@min(n, 0x5F));
}

/// IT internal note for the same jam key (sw = it - 12, same pitch).
fn itJamNote(sw_note: u8) u8 {
    return @min(sw_note + 12, 120);
}

/// Flash the selected rack entry in the status line ("INS P02 kick")
/// — the feedback for ;/' instrument select away from the ins page.
fn flashInsSelection(st: *hud.State) void {
    if (st.ins_sel >= st.insCount()) return;
    var buf: [96]u8 = undefined;
    var nb: [24]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&buf, "INS {s} {s}", .{
        insSlotLabel(st, st.ins_sel, &nb), insSlotName(st, st.ins_sel),
    }) catch return);
}

/// A rack entry as a PCM jam code: I## = instrument number, P## =
/// sample number with the raw flag. null = a SID entry.
fn itJamInsAt(st: *const hud.State, idx: usize) ?u8 {
    if (idx >= st.sidBase()) return null;
    const it_ins = st.itInsCount();
    if (idx < it_ins) return @intCast(idx + 1);
    const smp = idx - it_ins + 1;
    return @as(u8, @intCast(@min(smp, 0x7F))) | pl.JAM_RAW_SAMPLE;
}

/// The selected TAB entry as a PCM jam code.
fn itJamIns(st: *const hud.State) ?u8 {
    return itJamInsAt(st, st.ins_sel);
}

/// s102 — THE TEXT EXCEPTION: is the instruments page's cursor parked
/// on a text field (a name, a macro label)? Text keeps its whole
/// alphabet in BOTH modes — the one place JAM's piano yields. WHICH
/// editor answers is decided by what the rack names, exactly like the
/// editor chain itself.
fn insTextFocus(sess: *Session, st: *hud.State) bool {
    if (st.ins_focus != .editor) return false;
    if (swiTarget(sess, st) != null) return swiedit.onTextField(&st.swi_ed);
    if (smpTarget(sess, st) != null) return smpedit.onTextField(&st.smp_ed);
    if (itiTarget(sess, st) != null) return insedit.onTextField(&st.iti_ed);
    if (dustTarget(sess, st)) |patch| return dustedit.onTextField(&st.dust_ed, patch);
    if (duskTarget(sess, st)) |patch| return duskedit.onTextField(&st.dusk_ed, patch);
    return false;
}

/// One piano key into the jam engines, playing the SELECTED rack entry
/// (PCM through the player's lock-free ring, SID through the 50 Hz jam
/// lane). Shared by the instruments page and the pattern page's JAM
/// mode; non-kitty terminals get the timed auto-off.
fn jamPianoOn(
    sess: *Session,
    st: *hud.State,
    rig: *swrig.SidRig,
    player_inst: ?*pl.Player,
    jam_hold: *[96]u64,
    kitty: bool,
    semi: u8,
) void {
    const swn = jamNoteVal(st.jam_octave, semi);
    // XIII — THE SLOT SELECTOR IS THE JAM (DESIGN-DUST §6.1), and it
    // answers on BOTH pages because both name an instance:
    //
    //   the GRID: the cursor's COLUMN is the slot. JAM mode over a SYN
    //   column plays THAT one and not the rack's selection.
    //   the RACK: the D## under the cursor is the PATCH, and the SLOT
    //   SELECTOR names the instance it plays on — so the piano sounds
    //   the real thing: that slot, that patch, its strip, its place in
    //   the room. Passing the patch as the ins byte is the ins column's
    //   own gesture, so picking a D## and playing it also POINTS the
    //   slot at it, which is what the selector promises (§6.1).
    //
    // The column outranks the selection, but it does not REPLACE it
    // (s102): JAM mode over a plain IT column with a D##/K## selected
    // falls through the column checks and plays the selection on its
    // dialed slot — the else-chain that used to skip these branches on
    // the pattern page would have fallen to the SW tail with a rack
    // index past the pool.
    if (st.page() == .pattern) {
        if (st.dustSlotOf(st.cursor_chan)) |slot| {
            if (sess.dust) |rack| {
                rack.slots[slot].pushNoteOn(itJamNote(swn), 0);
                if (!kitty) jam_hold[swn] = st.frame_no + 20;
                return;
            }
        }
        // XIV: a DUSK column's jam plays ITS slot, the same law
        if (st.duskSlotOf(st.cursor_chan)) |slot| {
            if (sess.dusk) |rack| {
                rack.slots[slot].pushNoteOn(itJamNote(swn), 0);
                if (!kitty) jam_hold[swn] = st.frame_no + 20;
                return;
            }
        }
    }
    if (st.dustSelIdx()) |di| {
        if (sess.dust) |rack| {
            const slot = st.dust_slot;
            if (slot < sidrig.MAX_DUST and rack.on[slot]) {
                rack.slots[slot].pushNoteOn(itJamNote(swn), @intCast(di + 1));
                if (!kitty) jam_hold[swn] = st.frame_no + 20;
                return;
            }
        }
        // a D## with no armed slot behind it: say so rather than
        // swallowing the key (the receipt names the road that works)
        st.setStatus("no DUST slot armed - the PROJECT page's SETUP table arms one");
        return;
    }
    if (st.duskSelIdx()) |ki| {
        // XIV: a K## row is playable the same way, on the DUSK selector
        if (sess.dusk) |rack| {
            const slot = st.dusk_slot;
            if (slot < sidrig.MAX_DUSK and rack.on[slot]) {
                rack.slots[slot].pushNoteOn(itJamNote(swn), @intCast(ki + 1));
                if (!kitty) jam_hold[swn] = st.frame_no + 20;
                return;
            }
        }
        st.setStatus("no DUSK slot armed - the PROJECT page's SETUP table arms one");
        return;
    }
    if (itJamIns(st)) |ins_code| {
        if (player_inst) |p| {
            p.jamPush(true, itJamNote(swn), ins_code);
            if (!kitty) jam_hold[swn] = st.frame_no + 20;
        }
    } else if (st.jam_ready) {
        rig.jam.pushNoteOn(swn, st.ins_sel - st.sidBase());
        if (!kitty) jam_hold[swn] = st.frame_no + 20;
    }
}

/// The editor's audible preview: a written note through the jam path
/// of the channel's KIND, playing the per-kind LAST instrument (what
/// the entry just stamped). `hold` = auto-off deadline in frames
/// (null: the kitty release fan-out gates it off).
fn previewEntry(
    sess: *Session,
    st: *hud.State,
    rig: *swrig.SidRig,
    player_inst: ?*pl.Player,
    jam_hold: *[96]u64,
    chan: usize,
    kind: patedit.ColKind,
    it_note: u8,
    hold: ?u64,
) void {
    const swn = swhy.mapNote(it_note); // jam_hold speaks SW note numbers
    switch (kind) {
        // XIII — THE SLOT SELECTOR IS THE JAM (DESIGN-DUST §6.1): on
        // the grid the CURSOR'S COLUMN names the instance, so a typed
        // note is heard on the very slot that will play it, through its
        // own strip, in its own place in the room. There is no jam
        // instance anywhere in DUST, and this is why there needs to be
        // none.
        .syn => {
            const rack = sess.dust orelse return;
            const slot = st.dustSlotOf(chan) orelse return;
            rack.slots[slot].pushNoteOn(it_note, 0); // 0 = the slot's own patch
            if (hold) |hf| jam_hold[swn] = st.frame_no + hf;
        },
        // XIV — the same law, one bank over: the cursor's DUSK column
        // names the slot, and the jam sounds it (release tails ring
        // through their own amp ADSR, so a held key is real).
        .dusk => {
            const rack = sess.dusk orelse return;
            const slot = st.duskSlotOf(chan) orelse return;
            rack.slots[slot].pushNoteOn(it_note, 0); // 0 = the slot's own patch
            if (hold) |hf| jam_hold[swn] = st.frame_no + hf;
        },
        .sd => {
            const stamp = st.stampFor(.sd);
            if (stamp == 0) {
                // A SID column with no instrument SELECTED can only be
                // silent — there is nothing to play. Silence with no
                // reason is the one thing the screen may not do (m64's
                // rule), so it says which key fills the pool.
                st.setStatus("no SID instrument selected - 'i' or ^F4 loads a " ++
                    ".swi into the S## pool, then type its number in the ins column");
                return;
            }
            if (!st.jam_ready) return;
            rig.jam.pushNoteOn(swn, @as(usize, stamp) - 1);
            if (hold) |hf| jam_hold[swn] = st.frame_no + hf;
        },
        .it => {
            const idx = st.last_pcm_sel orelse return;
            const code = itJamInsAt(st, idx) orelse return;
            const p = player_inst orelse return;
            p.jamPush(true, it_note, code);
            if (hold) |hf| jam_hold[swn] = st.frame_no + hf;
        },
    }
}

/// Where does the edit cursor point, grid-aware? The unity/poly IT
/// block is the SAME editable pattern (poly wraps: every lap IS the
/// one pattern, so the cell row is cursor_row % rows); SW cells (the
/// appended columns on unity/poly, the whole SWM grid, a standalone
/// SWM) resolve to the SHOWN pattern's live rows — the .swm editor:
/// transport-followed while playing, the orderlist starts stopped.
const EditTarget = union(enum) {
    none, // nothing editable here — keys pass to the hotkeys
    cell: struct { row: usize, kind: patedit.ColKind },
    sw_cell: struct { track: usize, row: usize },
};

fn editTarget(st: *const hud.State, sess: *const Session) EditTarget {
    const m = sess.module orelse {
        if (sess.sw_module != null) return swTarget(st, sess, st.cursor_chan);
        return .none;
    };
    if (st.swmView() != null) return swTarget(st, sess, st.cursor_chan);
    if (st.unityOn() and st.cursor_chan >= st.unityItChans())
        return swTarget(st, sess, st.cursor_chan - st.unityItChans());
    if (st.pattern_idx >= m.patterns.len) return .none;
    const pat = &m.patterns[st.pattern_idx];
    if (st.cursor_chan >= itf.MAX_CHANNELS or pat.rows == 0) return .none;
    const row = if (st.polyOn()) st.cursor_row % pat.rows else st.cursor_row;
    if (row >= pat.rows) return .none;
    return .{ .cell = .{
        .row = row,
        .kind = st.colKindOf(st.cursor_chan),
    } };
}

/// Resolve an SW cell on the shown pattern; poly laps wrap onto the
/// one pattern (session 8's rule, same as the IT block), rows past
/// the pattern end are not cells.
fn swTarget(st: *const hud.State, sess: *const Session, track: usize) EditTarget {
    const sm = sess.sw_module orelse return .none;
    // the module's OWN track count, not three (M26). This read `>= 3`
    // from the M7/M8 era, when a .swm was the only shape there was, and
    // it made columns 4 and up of every .sws/.swt/.swq silently
    // read-only — while the cell store, the browse, `l` and the undo
    // scopes around it all already spoke MAX_TRACKS.
    if (track >= sm.tracks() or track >= swmod.MAX_TRACKS) return .none;
    const pidx = st.swm_ptns[track];
    if (pidx >= sm.patterns.len) return .none;
    const plen = sm.patterns[pidx].len();
    if (plen == 0) return .none;
    const row = if (st.polyOn()) st.cursor_row % plen else st.cursor_row;
    if (row >= plen) return .none;
    return .{ .sw_cell = .{ .track = track, .row = row } };
}

/// THE ONE PLACE A PATTERN CELL IS STORED. Support bytes land FIRST
/// and the note byte LAST: the audio thread reads pattern memory live
/// (no locks by design), so a torn cell can only ever be the OLD note
/// with new support bytes — never a new note missing them.
///
/// It is a function so that UNDO restores through it too (session 23).
/// An undo that writes state less carefully than the edit that made it
/// is a new class of bug; one function is how that stays impossible.
fn writeCell(pat: *itf.Pattern, row: usize, chan: usize, c: itf.Cell) void {
    const cp = &pat.cells[row * itf.MAX_CHANNELS + chan];
    cp.ins = c.ins;
    cp.volcmd = c.volcmd;
    cp.volparam = c.volparam;
    cp.fx = c.fx;
    cp.fxparam = c.fxparam;
    cp.note = c.note;
}

/// The same discipline for an SWM row (fixed 4-byte structs the audio
/// thread reads live): support bytes first, note byte LAST.
fn writeSwRow(pat: *swmod.Pattern, row: usize, r: swmod.Row) void {
    const cp = &pat.rows_data[row];
    cp.ins = r.ins;
    cp.fx = r.fx;
    cp.val = r.val;
    cp.note = r.note;
}

/// THE SCOPE IS THE TARGET, NOT THE PAGE (docs/DESIGN.md — the undo
/// model). Sibling of editTarget(): the same cursor, one question
/// later. editTarget asks WHAT a keystroke would edit; this asks whose
/// HISTORY that edit belongs to. Deliberately more forgiving than
/// editTarget — a cursor parked past the pattern end still stands in
/// the pattern, and ^Z there should name it rather than shrug.
/// The SW track column the pattern-page cursor stands on, if any: the
/// pure .swm grid's channels ARE tracks, and unity/poly append them
/// after the IT columns. One derivation, shared by undoScope, the
/// per-column phrase browse and F6 — a mapping computed in two places
/// drifts (GOTCHAS, s24).
fn swTrackOfCursor(st: *const hud.State) ?usize {
    if (st.swm == null) return null;
    if (st.swmView() != null) return st.cursor_chan;
    if (st.unityOn() and st.cursor_chan >= st.unityItChans())
        return st.cursor_chan - st.unityItChans();
    return null;
}

fn undoScope(st: *const hud.State) ?undo.Scope {
    // VIII.5: standing IN the save report, `^Z` means the button you
    // just pressed — the popup floats over whatever page ^S was hit
    // from, and that page's scope is not what the hand meant.
    if (st.save_popup) return .patterns;
    switch (st.page()) {
        .pattern => {
            // an SW track under the cursor: the pure .swm grid, or the
            // unity/poly grids' appended SW columns
            if (swTrackOfCursor(st)) |trk| {
                const sm = st.swm orelse return null;
                if (trk >= swmod.MAX_TRACKS) return null;
                const pidx = st.swm_ptns[trk];
                if (pidx >= sm.patterns.len) return null;
                return .{ .swm_pattern = @intCast(pidx) };
            }
            if (st.module == null) return null;
            return .{ .it_pattern = @intCast(st.pattern_idx) };
        },
        .instruments => {
            // THE CHORD FACE is its own target (IV.4): one table, one
            // scope, however the cursor got there
            if (st.ins_focus == .chords) return .swm_chords;
            // XIII.b — a DUST PATCH is its own target, and it has to be
            // asked BEFORE the button-row rule below: the D## section
            // lives ABOVE `insCount()` in the rack's index space, so
            // every one of its slots would otherwise read as the rack's
            // own virtual button row.
            if (st.dustSelIdx()) |i| return .{ .dust = @intCast(i) };
            // XIV — a DUSK patch, the same rule one bank over
            if (st.duskSelIdx()) |i| return .{ .dusk = @intCast(i) };
            // what the rack cursor NAMES decides, exactly as it decides
            // which of the three editors the keys reach. The BUTTON ROW
            // (and an empty rack) is the LIST's own stop, so it names
            // THE RACK — the delete history's home (II.3).
            if (st.ins_sel >= st.insCount()) return .rack;
            if (st.itiSelIdx()) |i| return .{ .it_instrument = @intCast(i) };
            if (st.smpSelIdx()) |i| return .{ .sample = @intCast(i) };
            const base = st.sidBase();
            if (st.ins_sel < base) return null;
            const i = st.ins_sel - base;
            const n_pool = st.sid_pool.len;
            return if (i < n_pool)
                .{ .swi = .{ .bank = .pool, .idx = @intCast(i) } }
            else
                .{ .swi = .{ .bank = .swm, .idx = @intCast(i - n_pool) } };
        },
        // the song screen carries TWO targets, and which one the cursor
        // is on is exactly which panel it is in — so ^Z on the order
        // list never takes back a pan, and the other way round
        .song => {
            if (st.module == null) return null;
            return switch (st.song.panel) {
                .orders => .orders,
                .channels => .channels,
            };
        },
        // the SWM face: one scope per (subtune, track) — the matrix has
        // up to twelve independent lists on screen, and ^Z takes back
        // only the one the cursor stands in. THE TEMPO PANE and the
        // selector line's TEMPO field are the page's OTHER target
        // (s80): ^Z there takes back a tempo, never an orderlist byte.
        .song_swm => {
            const sm = st.swm orelse return null;
            if (st.seq_on_tempo or (st.seq_on_subtune and st.seq_sub_stop == .tempo))
                return .swm_tempo;
            if (st.seq_track >= sm.tracks()) return null;
            const sub = @min(st.sub_view, sm.subtuneCount() -| 1);
            return .{ .swm_seq = .{
                .sub = @intCast(sub),
                .trk = @intCast(st.seq_track),
            } };
        },
        // the console is ONE target (the .channels-table precedent);
        // the song facts its CH strips edit keep their own .channels
        // scope — ^Z here takes back the ROOM's knobs. Its FX face is
        // the SAME target: sends and units are room knobs, and a
        // second scope would split one console across two histories.
        .mixer, .mixer_fx => return .mixer,
        else => return null,
    }
}

/// II.3's one refinement over `undoScope`: on the RACK, a slot with no
/// history of its own yields to THE RACK's (the delete history) — so
/// ^Z right after a delete takes it back from exactly where the delete
/// left you, while a slot that HAS history keeps the per-target rule
/// (the settled "edit S01, edit S02, come back" headline). `dir` picks
/// which side must be non-empty; the popup passes null and asks about
/// the whole stack.
fn undoScopeFor(sess: *const Session, st: *const hud.State, dir: ?undo.Dir) ?undo.Scope {
    const scope = undoScope(st) orelse return null;
    if (scope == .rack or scope == .patterns) return scope;
    // VIII.5, the rack fallthrough's twin one namespace over: CLEAR ALL
    // empties patterns from a popup, so its record lives in the TABLE's
    // scope. A pattern with no history of its own hands `^Z` down to it
    // — otherwise the one gesture the user is most likely to regret is
    // the one key that cannot reach it.
    if (st.page() == .pattern) {
        const here = if (dir) |d|
            sess.undo.depth(scope, d)
        else
            sess.undo.view(scope).recs.len;
        const table = if (dir) |d|
            sess.undo.depth(.patterns, d)
        else
            sess.undo.view(.patterns).recs.len;
        if (table == 0) return scope;
        // ... and XII.4 widened it: a BLOCK OP on the SW side is a table
        // gesture too (it edits phrases, which are the table's), so the
        // table is no longer only reachable from a pattern with no
        // history of its own — it wins whenever it is the NEWER of the
        // two. ^Z takes back what the hand did last, which is the only
        // thing anyone means by it.
        if (here == 0) return .patterns;
        return if (sess.undo.stampOf(.patterns) > sess.undo.stampOf(scope))
            .patterns
        else
            scope;
    }
    if (st.page() != .instruments or st.ins_focus != .rack) return scope;
    const here_empty = if (dir) |d|
        sess.undo.depth(scope, d) == 0
    else
        sess.undo.view(scope).recs.len == 0;
    if (!here_empty) return scope;
    const rack_has = if (dir) |d|
        sess.undo.depth(.rack, d) > 0
    else
        sess.undo.view(.rack).recs.len > 0;
    return if (rack_has) .rack else scope;
}

/// The cursor fingerprint an undo gesture rides on: while it is
/// unchanged, keystrokes fold into one record (ONE GESTURE IS ONE
/// STEP). Everything a cursor can be is in here, so a move of any kind
/// — grid, field, rack, either editor — ends the run by itself.
fn undoRun(st: *const hud.State) u64 {
    var h: u64 = @intFromEnum(st.page());
    h = h *% 31 +% st.cursor_row;
    h = h *% 31 +% st.cursor_chan;
    h = h *% 31 +% st.cursor_field;
    h = h *% 31 +% st.pattern_idx;
    h = h *% 31 +% st.ins_sel;
    h = h *% 31 +% @intFromEnum(st.ins_focus);
    // ... and DUST's (XIII.b): the face, the zone, the table, the row
    h = h *% 31 +% @intFromEnum(st.dust_ed.face);
    h = h *% 31 +% @intFromEnum(st.dust_ed.zone);
    h = h *% 31 +% @intFromEnum(st.dust_ed.tab);
    h = h *% 31 +% st.dust_ed.row;
    h = h *% 31 +% st.dust_ed.col;
    h = h *% 31 +% st.dust_ed.cur;
    h = h *% 31 +% st.dust_ed.head_row * 4 + st.dust_ed.head_col;
    h = h *% 31 +% @intFromEnum(st.swi_ed.cur.pane);
    h = h *% 31 +% st.swi_ed.cur.idx;
    h = h *% 31 +% st.swi_ed.cur.col;
    // ... the chord face's cursor (IV.4): a typed semitone folds into
    // one step, moving row or SELECTOR starts a new one
    h = h *% 31 +% st.chord_ed.chord;
    h = h *% 31 +% st.chord_ed.row;
    // ... and the tempo pane's (s80), the same rule one table over
    h = h *% 31 +% st.tempo_ed.prog;
    h = h *% 31 +% st.tempo_ed.row;
    h = h *% 31 +% @intFromBool(st.seq_on_tempo);
    h = h *% 31 +% @intFromEnum(st.seq_sub_stop);
    h = h *% 31 +% st.smp_ed.cur.idx;
    h = h *% 31 +% st.mix_cur.strip; // the console: 5 nudges = 1 gesture,
    h = h *% 31 +% st.mix_cur.slot; //  any strip/slot move starts a new one
    // ... and the I## editor's whole cursor: page, strip stop, field,
    // map row + column, the envelope pages' node and column — a typed
    // number folds into one step and any move of any of these starts a
    // new one
    h = h *% 31 +% @intFromEnum(st.iti_ed.sub);
    h = h *% 31 +% @intFromBool(st.iti_ed.on_strip);
    h = h *% 31 +% st.iti_ed.cur.idx;
    h = h *% 31 +% st.iti_ed.map_row;
    h = h *% 31 +% st.iti_ed.map_col;
    h = h *% 31 +% st.iti_ed.env.node;
    h = h *% 31 +% st.iti_ed.env.col;
    // the SONG screen's two panels: an order row, a channel row, and
    // which field of it — so a typed pattern number folds into one step
    // and stepping to the next position starts a new one
    h = h *% 31 +% @intFromEnum(st.song.panel);
    h = h *% 31 +% st.song.order;
    h = h *% 31 +% st.song.col;
    h = h *% 31 +% @intFromEnum(st.song.field);
    // ... and the SWM face's matrix cell (plus which subtune it is a
    // cell OF — the same coordinates undoScope reads)
    h = h *% 31 +% st.seq_pos;
    h = h *% 31 +% st.seq_track;
    h = h *% 31 +% st.sub_view;
    h = h *% 31 +% @intFromBool(st.seq_on_subtune);
    return h;
}

/// Store a reducer Write into the live pattern, and record it.
fn applyCellWrite(
    sess: *Session,
    st: *hud.State,
    rig: *swrig.SidRig,
    player_inst: ?*pl.Player,
    jam_hold: *[96]u64,
    row: usize,
    kind: patedit.ColKind,
    w: patedit.Write,
    hold: ?u64,
) void {
    const m = sess.module orelse return;
    // M27: the first keystroke in a slot PAYS FOR IT. Until then the
    // pattern borrows the shared silence, which is read-only, so this
    // is not an optimization — it is the road off .rodata.
    m.materializePattern(st.pattern_idx) catch {
        st.setStatus("out of memory - the pattern could not be created");
        return;
    };
    const pat = &m.patterns[st.pattern_idx];
    const before = pat.at(row, st.cursor_chan);
    writeCell(pat, row, st.cursor_chan, w.cell);
    // RECORD IN THE APPLY FUNCTION, NEVER IN THE REDUCER: the routers
    // run patedit.key a second time as a DRY PROBE (patternCharCaptured)
    // to ask whether a field would consume a key, and a push in there
    // would log edits nobody typed.
    sess.undo.push(
        .{ .it_pattern = @intCast(st.pattern_idx) },
        .{ .cell = .{ .row = @intCast(row), .chan = @intCast(st.cursor_chan) } },
        .{ .cell = before },
        .{ .cell = w.cell },
        undoRun(st),
    );
    st.dirty = true;
    if (w.advance > 0) {
        // POLY: the cursor advances on the GRID's row axis, because
        // later laps edit the same cells. Everywhere else it stops at
        // THIS block's own last row (M26) — since UNITY's axis is the
        // union now, walking past the IT pattern's end would park the
        // cursor on rows this block does not have.
        const last: usize = if (st.polyOn())
            st.n_rows -| 1
        else
            @max(pat.rows, 1) - 1;
        st.cursor_row = @min(st.cursor_row + w.advance, last);
    }
    armSendUnit(sess, st, kind, w.cell);
    if (w.preview) |n|
        previewEntry(sess, st, rig, player_inst, jam_hold, st.cursor_chan, kind, n, hold);
}

/// M33 — WRITING A SEND ARMS ITS UNIT. The console's own rule (dialing
/// a bypassed knob IS the intent to hear it, `fxedit.zig`), moved to
/// the grid: a cell that says "40% into the DELAY" against a bypassed
/// delay would be silent, and silence is the one thing an effect must
/// never be by accident.
///
/// It is the EDIT that arms, not the transport — so the fact lands in
/// the `.zon` where a saved fact belongs, `^Z` on the MIXER scope takes
/// it back, and the playing transport is left doing what M17 says it
/// does: reading the room, never writing it.
fn armSendUnit(sess: *Session, st: *hud.State, kind: patedit.ColKind, cell: itf.Cell) void {
    const d = patedit.duetSend(kind, cell) orelse return;
    if (sess.room.fx.isOn(d.unit)) return;
    var k = sess.room.fx;
    switch (d.unit) {
        .delay => k.delay.on = true,
        .reverb => k.reverb.on = true,
        .chorus => k.chorus.on = true,
        .drive => k.drive.on = true,
    }
    applyFxUnit(sess, st, d.unit, k);
    var buf: [96]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(
        &buf,
        "SEND {c} armed the {s} - it was bypassed, so this cell would have been silent",
        .{ std.ascii.toUpper(fx.sendLetterOf(d.unit)), fx.unitName(d.unit) },
    ) catch "send unit armed");
}

/// Store an SWM-cell Write into the live SwModule rows — the same
/// torn-read discipline as IT cells (rows are fixed 4-byte structs the
/// audio thread reads live): support bytes first, note byte LAST.
fn applySwCellWrite(
    sess: *Session,
    st: *hud.State,
    rig: *swrig.SidRig,
    jam_hold: *[96]u64,
    track: usize,
    row: usize,
    w: patedit.SwWrite,
    hold: ?u64,
) void {
    const sm = sess.sw_module orelse return;
    const pidx = st.swm_ptns[@min(track, swmod.MAX_TRACKS - 1)];
    if (pidx >= sm.patterns.len) return;
    if (!sm.materializePattern(pidx)) {
        st.setStatus("out of memory - the phrase could not be created");
        return;
    }
    const pat = &sm.patterns[pidx];
    if (row >= pat.len()) return;
    const before = pat.rows_data[row];
    writeSwRow(pat, row, w.row);
    sess.undo.push(
        .{ .swm_pattern = @intCast(pidx) },
        .{ .swrow = @intCast(row) },
        .{ .swrow = before },
        .{ .swrow = w.row },
        undoRun(st),
    );
    sess.swm_dirty = true;
    st.dirty = true;
    if (w.advance > 0) {
        // this COLUMN's own last row (M26) — the axis belongs to the
        // longest phrase on screen, and typing down a 6-row phrase must
        // stop at its end rather than walk out into somebody else's
        // rows. POLY keeps the lap walk: there, later laps ARE cells.
        const last: usize = if (st.polyOn()) st.n_rows -| 1 else pat.len() - 1;
        st.cursor_row = @min(st.cursor_row + w.advance, last);
    }
    if (w.preview) |swn| previewSwEntry(st, rig, jam_hold, swn, hold);
}

/// Put one record back — `before` going backwards, `after` going
/// forwards. It writes through the SAME store helpers the editor uses,
/// which is the whole reason they are functions, and it moves the
/// cursor to the address it touched: an undo you cannot see is an undo
/// you cannot trust.
fn applyUndoRecord(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    scope: undo.Scope,
    rec: undo.Record,
    dir: undo.Dir,
) void {
    const v = if (dir == .undo) rec.before else rec.after;
    switch (scope) {
        // THE RACK (II.3): a delete goes back — or comes back — through
        // the SAME body the live verb used. The CALLER holds the graph
        // torn down (groupNeedsCycle) and refreshes the rack mirrors.
        .rack => {
            if (rec.addr != .rack_del) return;
            const bytes = switch (rec.before) {
                .blob => |b| b,
                else => return,
            };
            const d = undo.RackDel.unpack(bytes) orelse return;
            if (dir == .undo)
                rackDelRevert(allocator, sess, st, &d)
            else
                _ = rackDelApply(allocator, sess, st, &d);
        },
        .it_pattern => |p| {
            const m = sess.module orelse return;
            if (p >= m.patterns.len) return;
            // M27: a REDO can be the first thing to write here (the edit
            // it replays may have been undone past a reload), so the
            // restore road pays for the slot exactly like the edit did.
            m.materializePattern(p) catch return;
            const pat = &m.patterns[p];
            switch (rec.addr) {
                .cell => |c| {
                    const cell = switch (v) {
                        .cell => |cv| cv,
                        else => return,
                    };
                    if (c.row >= pat.rows or c.chan >= itf.MAX_CHANNELS) return;
                    writeCell(pat, c.row, c.chan, cell);
                    st.cursor_row = @min(c.row, if (st.n_rows > 0) st.n_rows - 1 else 0);
                    st.cursor_chan = c.chan;
                    st.cursor_field = patedit.clampIdx(
                        st.cursor_field,
                        st.colKindOf(c.chan),
                        st.col_view.fieldCap(),
                    );
                },
                // the snapshot class (II.2): restore the OLD geometry
                // verbatim — the arena still holds the cells. The
                // CALLER runs this inside the device-stopped cycle
                // (undoApplyGroup); a bare store here would move the
                // pointer under the audio thread's feet.
                .pat_len => {
                    const g = switch (v) {
                        .pat_geo => |g| g,
                        else => return,
                    };
                    if (g.rows == 0 or g.cells.len < @as(usize, g.rows) * itf.MAX_CHANNELS) return;
                    pat.* = .{ .rows = g.rows, .cells = g.cells };
                    syncPattern(st);
                },
                // THE MARK's ops (XII) ride the same snapshot road —
                // one record for the whole block, restored by the same
                // pointer swap. Nothing here had to learn a new way to
                // write a pattern, which is why the op is in the ADDR
                // and not in a second mechanism.
                .pat_block => {
                    const g = switch (v) {
                        .pat_geo => |g| g,
                        else => return,
                    };
                    if (g.rows == 0 or g.cells.len < @as(usize, g.rows) * itf.MAX_CHANNELS) return;
                    pat.* = .{ .rows = g.rows, .cells = g.cells };
                    syncPattern(st);
                },
                else => return,
            }
        },
        .swm_pattern => |p| {
            const sm = sess.sw_module orelse return;
            if (p >= sm.patterns.len) return;
            if (!sm.materializePattern(p)) return; // M27, the restore road
            const pat = &sm.patterns[p];
            switch (rec.addr) {
                .swrow => |row| {
                    const val = switch (v) {
                        .swrow => |rv| rv,
                        else => return,
                    };
                    if (row >= pat.len()) return;
                    writeSwRow(pat, row, val);
                    st.cursor_row = @min(row, if (st.n_rows > 0) st.n_rows - 1 else 0);
                },
                // II.2: whole content + length, LIVE — setPatternRows
                // holds the setSeq publish discipline, and a shrink's
                // dropped rows ride the blob back in
                .swm_pat_len => {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    var rows_buf: [swmod.ROWS_CAP]swmod.Row = undefined;
                    const rows = unpackSwRows(bytes, &rows_buf) orelse return;
                    if (!sm.setPatternRows(p, rows)) return;
                    syncPattern(st);
                },
                else => return,
            }
            sess.swm_dirty = true;
        },
        .swi => {
            const slot = swiTarget(sess, st) orelse return;
            switch (rec.addr) {
                // one byte is one store — the audio thread can only read
                // the old value or the new one
                .ins_byte => |off| {
                    if (off >= swinst.MAX_SIZE) return;
                    slot.data[off] = switch (v) {
                        .byte => |b| b,
                        else => return,
                    };
                },
                // the whole value, the way a structural edit publishes
                // it: worst case one frame of a shifted table, which is
                // what SID-Wizard's own editor does under its IRQ player
                .ins_whole => {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (bytes.len != @sizeOf(swinst.SwInstrument)) return;
                    @memcpy(std.mem.asBytes(slot), bytes);
                    swiedit.refocus(&st.swi_ed, slot);
                },
                else => return,
            }
            swiMarkDirty(sess, st);
        },
        .sample => |i| {
            const m = sess.module orelse return;
            if (i >= m.samples.len) return;
            const smp = &m.samples[i];
            switch (rec.addr) {
                .smp_field => |fi| {
                    const n_fields = @typeInfo(smpedit.Field).@"enum".fields.len;
                    if (fi >= n_fields) return;
                    const f: smpedit.Field = @enumFromInt(fi);
                    smpedit.store(smp, f, switch (v) {
                        .word => |w| w,
                        else => return,
                    });
                },
                .smp_name => {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    // a restored name needs bytes that outlive the record
                    smp.name = m.arena.allocator().dupe(u8, bytes) catch return;
                    smpedit.refocus(&st.smp_ed, smp);
                },
                // M40: the whole struct back, verbatim — the blob's
                // name/PCM pointers aim into the arena, which never
                // frees. The CALLER holds the graph torn down
                // (groupNeedsCycle): this memcpy moves the PCM pointer
                // the voices walk.
                .smp_data => {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (bytes.len != @sizeOf(itf.Sample)) return;
                    @memcpy(std.mem.asBytes(smp), bytes);
                    smpedit.refocus(&st.smp_ed, smp);
                },
                else => return,
            }
        },
        // THE MIXER (M17): the room's knobs and the per-voice mutes.
        .mixer => {
            switch (rec.addr) {
                .sid_mute => |idx| {
                    const b = switch (v) {
                        .byte => |x| x,
                        else => return,
                    };
                    if (idx >= 12) return;
                    const bit = @as(u16, 1) << @intCast(idx);
                    if (b != 0) sess.sid_mute |= bit else sess.sid_mute &= ~bit;
                    publishMixMasks(sess);
                },
                .mix_fader => |which| {
                    const f = switch (v) {
                        .fader => |x| x,
                        else => return,
                    };
                    const slot: *dsp.Fader = switch (which) {
                        0 => &sess.room.it_sum.fader,
                        5 => &sess.room.master.fader,
                        1, 2, 3, 4 => &sess.room.chips[which - 1].fader,
                        6, 7, 8, 9 => &sess.room.dust[which - 6].fader,
                        10...17 => &sess.room.dusk[which - 10].fader,
                        else => return,
                    };
                    slot.* = .{ .on = f.on, .db = f.db };
                    _ = sess.room_gen.fetchAdd(1, .release);
                },
                .mix_chip_pan => |chip| {
                    const w = switch (v) {
                        .word => |x| x,
                        else => return,
                    };
                    if (chip >= sidrig.MAX_SIDS) return;
                    const pan: i8 = @intCast(std.math.clamp(
                        @as(i32, @bitCast(w)),
                        -100,
                        100,
                    ));
                    sess.rig.chips[chip].pan = pan;
                    if (sess.engine_inst) |e| e.pan[chip].store(pan, .monotonic);
                    syncRigToState(st, sess);
                },
                // ... and DUST's own pot, which is a ROOM knob: the
                // generation bump is all the audio side needs (XIII.b+)
                .mix_syn_pan => |slot| {
                    const w = switch (v) {
                        .word => |x| x,
                        else => return,
                    };
                    if (slot >= sidrig.MAX_DUST) return;
                    sess.room.dust_pan[slot] = @intCast(std.math.clamp(
                        @as(i32, @bitCast(w)),
                        -100,
                        100,
                    ));
                    _ = sess.room_gen.fetchAdd(1, .release);
                },
                // ... and DUSK's balance (XIV.b+), the same room road
                .mix_dusk_bal => |slot| {
                    const w = switch (v) {
                        .word => |x| x,
                        else => return,
                    };
                    if (slot >= sidrig.MAX_DUSK) return;
                    sess.room.dusk_bal[slot] = @intCast(std.math.clamp(
                        @as(i32, @bitCast(w)),
                        -100,
                        100,
                    ));
                    _ = sess.room_gen.fetchAdd(1, .release);
                },
                .mix_eq => |which| {
                    const e = switch (v) {
                        .eq => |x| x,
                        else => return,
                    };
                    const slot: *dsp.Eq = switch (which) {
                        0 => &sess.room.it_sum.eq,
                        5 => &sess.room.master.eq,
                        1, 2, 3, 4 => &sess.room.chips[which - 1].eq,
                        6, 7, 8, 9 => &sess.room.dust[which - 6].eq,
                        10...17 => &sess.room.dusk[which - 10].eq,
                        else => return,
                    };
                    slot.* = .{ .on = e.on, .lo_db = e.lo, .mid_db = e.mid, .hi_db = e.hi };
                    _ = sess.room_gen.fetchAdd(1, .release);
                },
                .mix_chan_eq => |chan| {
                    const e = switch (v) {
                        .eq => |x| x,
                        else => return,
                    };
                    if (chan >= itf.MAX_CHANNELS) return;
                    sess.room.chan_eq[chan] =
                        .{ .on = e.on, .lo_db = e.lo, .mid_db = e.mid, .hi_db = e.hi };
                    _ = sess.room_gen.fetchAdd(1, .release);
                },
                .mix_comp => {
                    const cv = switch (v) {
                        .comp => |x| x,
                        else => return,
                    };
                    sess.room.comp = .{
                        .on = cv.on,
                        .thr_db = cv.thr,
                        .ratio = cv.ratio,
                        .atk_ms = cv.atk,
                        .rel_ms = cv.rel,
                        .mk_db = cv.mk,
                    };
                    _ = sess.room_gen.fetchAdd(1, .release);
                },
                .mix_lim => {
                    const lv = switch (v) {
                        .lim => |x| x,
                        else => return,
                    };
                    sess.room.lim = .{ .on = lv.on, .ceil_db = lv.ceil };
                    _ = sess.room_gen.fetchAdd(1, .release);
                },
                // THE SENDS (M32): the address is the strip in the
                // `.zon`'s own numbering — 0 the IT-SUM, 1..52 a
                // channel, 60+ a chip
                .mix_send => |which| {
                    const sv = switch (v) {
                        .sends => |x| x,
                        else => return,
                    };
                    const ref = sendRefOfIndex(which) orelse return;
                    sess.room.setSends(ref, sv);
                    _ = sess.room_gen.fetchAdd(1, .release);
                },
                .mix_fx => |u| {
                    const kv = switch (v) {
                        .fx_unit => |x| x,
                        else => return,
                    };
                    if (u > 3) return;
                    switch (@as(fx.Unit, @enumFromInt(u))) {
                        .delay => sess.room.fx.delay = kv.delay,
                        .reverb => sess.room.fx.reverb = kv.reverb,
                        .chorus => sess.room.fx.chorus = kv.chorus,
                        .drive => sess.room.fx.drive = kv.drive,
                    }
                    _ = sess.room_gen.fetchAdd(1, .release);
                },
                else => return,
            }
        },
        // THE ORDER LIST. A value edit is one byte; a structural op is
        // the whole list, because an insert moves every byte after the
        // cursor and there is no patch smaller than that. Both write
        // through the module's own helpers, so the buffer never moves
        // and the transport can be mid-song throughout.
        .orders => {
            const m = sess.module orelse return;
            switch (rec.addr) {
                .order => |idx| {
                    if (idx >= m.orders.len) return;
                    m.orders[idx] = switch (v) {
                        .byte => |b| b,
                        else => return,
                    };
                    st.song.order = idx;
                },
                .orders_all => {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (!m.setOrders(bytes)) return;
                    st.song.order = @min(st.song.order, m.orders.len - 1);
                },
                else => return,
            }
            st.song.panel = .orders;
        },
        // THE CHANNEL TABLE. Same two-part write as the editor's, and
        // the same generation bump — an undo you cannot HEAR is as bad
        // as one you cannot see.
        .channels => {
            const m = sess.module orelse return;
            const a = switch (rec.addr) {
                .chan_field => |c| c,
                else => return,
            };
            const b = switch (v) {
                .byte => |x| x,
                else => return,
            };
            if (a.chan >= itf.MAX_CHANNELS) return;
            const f: ordedit.ChanField = @enumFromInt(@min(a.field, 2));
            switch (f) {
                .vol => m.chan_vol[a.chan] = b,
                .pan, .mute => m.chan_pan[a.chan] = b,
            }
            if (sess.player_inst) |p| _ = p.chan_setup_gen.fetchAdd(1, .release);
            // a replayed SD mute bit feeds the gate mask too (M17)
            publishMixMasks(sess);
            if (st.rig.colOf(a.chan)) |col| {
                st.song.panel = .channels;
                st.song.col = col;
                st.song.field = f;
            }
        },
        // AN SWM SEQUENCE — the whole list both ways, published through
        // the same setSeq the editor uses (grow payload-first, shrink
        // length-first), so an undo mid-playback is as safe as the edit
        // it takes back. The cursor follows to the list it touched.
        .swm_seq => |sq| {
            const sm = sess.sw_module orelse return;
            if (rec.addr != .seq_all) return;
            const bytes = switch (v) {
                .blob => |b| b,
                else => return,
            };
            const idx = @as(usize, sq.sub) * sm.tracks() + sq.trk;
            if (!sm.setSeq(idx, bytes)) return;
            st.sub_view = sq.sub;
            st.seq_track = sq.trk;
            st.seq_pos = @min(st.seq_pos, swmod.seqLen(sm.sequences[idx]) -| 1);
            sess.swm_dirty = true;
        },
        // THE I## EDITOR (I.2b): scalars through insedit.store — the
        // same single stores the editor makes — the name through the
        // arena, the map row-wise or whole. The map records walk the
        // cursor to what they touched, so ^Z is visible.
        .it_instrument => |i| {
            const m = sess.module orelse return;
            if (i >= m.instruments.len) return;
            const ins = &m.instruments[i];
            switch (rec.addr) {
                .ii_field => |fi| {
                    const n_fields = @typeInfo(insedit.Field).@"enum".fields.len;
                    if (fi >= n_fields) return;
                    const f: insedit.Field = @enumFromInt(fi);
                    insedit.store(ins, f, @bitCast(switch (v) {
                        .word => |w| w,
                        else => return,
                    }));
                },
                .ii_name => {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    ins.name = m.arena.allocator().dupe(u8, bytes) catch return;
                    insedit.refocus(&st.iti_ed, ins);
                },
                .ii_map => |row| {
                    const w = switch (v) {
                        .word => |x| x,
                        else => return,
                    };
                    if (row >= 120) return;
                    ins.note_map[row] = .{
                        .note = @intCast(@min(w >> 8, 119)),
                        .sample = @intCast(w & 0xFF),
                    };
                    st.iti_ed.sub = .map;
                    st.iti_ed.map_row = row;
                },
                .ii_map_all => {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (bytes.len != @sizeOf(@TypeOf(ins.note_map))) return;
                    @memcpy(std.mem.sliceAsBytes(ins.note_map[0..]), bytes);
                    st.iti_ed.sub = .map;
                },
                .ii_env => |which| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    const env = itf.Envelope.unpack(bytes) orelse return;
                    const dst: *itf.Envelope = switch (which) {
                        0 => &ins.vol_env,
                        1 => &ins.pan_env,
                        2 => &ins.pitch_env,
                        else => return,
                    };
                    // the same ordered live-store path the edit used
                    envedit.storeSafe(dst, env);
                    st.iti_ed.sub = switch (which) {
                        0 => .vol,
                        1 => .pan,
                        else => .pitch,
                    };
                    envedit.clampCursor(&st.iti_ed.env, dst);
                },
                else => return,
            }
        },
        // DUST (XIII.b): every class goes back through the SAME store
        // the edit used, into the LIVE patch the audio thread reads —
        // and the cursor follows what moved, so `^Z` is visible.
        .dust => |di| {
            if (di >= dustm.PATCHES) return;
            const patch = &sess.dust_bank[di];
            // walk the rack to the patch this record belongs to
            if (st.secExists(.dust)) st.selectSlot(st.secBase(.dust) + di);
            switch (rec.addr) {
                .du_field => |fi| {
                    const n_fields = @typeInfo(dustedit.Field).@"enum".fields.len;
                    if (fi >= n_fields) return;
                    const f: dustedit.Field = @enumFromInt(fi);
                    dustedit.store(patch, f, @bitCast(switch (v) {
                        .word => |w| w,
                        else => return,
                    }));
                    st.dust_ed.face = .voice;
                    st.dust_ed.cur = dustedit.indexOf(f);
                },
                .du_rate => {
                    dustedit.store(patch, .grain_hz, @bitCast(switch (v) {
                        .word => |w| w,
                        else => return,
                    }));
                    st.dust_ed.face = .voice;
                    st.dust_ed.cur = dustedit.indexOf(.grain_hz);
                },
                .du_name => {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    patch.setName(bytes);
                    st.dust_ed.name_len = @intCast(patch.nameTrim().len);
                },
                .du_clock => |tbi| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (tbi >= dustm.TABLES) return;
                    const tb: dustm.Table = @enumFromInt(@as(u2, @intCast(tbi)));
                    const dst = std.mem.asBytes(patch.clockOf(tb));
                    if (bytes.len != dst.len) return;
                    @memcpy(dst, bytes);
                    st.dust_ed.face = .tables;
                    st.dust_ed.tab = tb;
                    st.dust_ed.zone = .head;
                },
                .du_step => |sp| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (sp.tab >= dustm.TABLES) return;
                    const tb: dustm.Table = @enumFromInt(@as(u2, @intCast(sp.tab)));
                    dustStepRestore(patch, tb, sp.row, bytes);
                    st.dust_ed.face = .tables;
                    st.dust_ed.tab = tb;
                    st.dust_ed.zone = .steps;
                    st.dust_ed.row = sp.row;
                },
                .du_table => |tbi| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (tbi >= dustm.TABLES) return;
                    const tb: dustm.Table = @enumFromInt(@as(u2, @intCast(tbi)));
                    dustTableRestore(patch, tb, bytes);
                    st.dust_ed.face = .tables;
                    st.dust_ed.tab = tb;
                    st.dust_ed.zone = .steps;
                    st.dust_ed.row = @min(st.dust_ed.row, dustedit.appendRow(patch, tb));
                },
                // XIII.c: the three modulators, each restored whole into
                // the LIVE patch — and the cursor walks to what moved,
                // so `^Z` is something you can SEE as well as hear.
                .du_lfo => |i| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (i >= dustm.LFOS) return;
                    const dst = std.mem.asBytes(&patch.lfos[i]);
                    if (bytes.len != dst.len) return;
                    @memcpy(dst, bytes);
                    st.dust_ed.face = .mod;
                    st.dust_ed.zone = .steps;
                    st.dust_ed.mod_row = dustedit.modRowOf(.lfo, i);
                },
                .du_env => |i| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (i >= dustm.MOD_ENVS) return;
                    const dst = std.mem.asBytes(&patch.mod_envs[i]);
                    if (bytes.len != dst.len) return;
                    @memcpy(dst, bytes);
                    st.dust_ed.face = .mod;
                    st.dust_ed.zone = .steps;
                    st.dust_ed.mod_row = dustedit.modRowOf(.env, i);
                },
                .du_route => |i| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (i >= dustm.MOD_ROUTES) return;
                    const dst = std.mem.asBytes(&patch.routes[i]);
                    if (bytes.len != dst.len) return;
                    @memcpy(dst, bytes);
                    st.dust_ed.face = .mod;
                    st.dust_ed.zone = .steps;
                    st.dust_ed.mod_row = dustedit.modRowOf(.route, i);
                },
                // XIII.e — a binding, restored whole, with the cursor
                // walking to the row that moved (the same rule: `^Z` is
                // something you can SEE as well as hear).
                .du_bind => |i| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (i >= dustedit.MACRO_ROWS) return;
                    const dst = std.mem.asBytes(dustedit.bindOf(patch, i));
                    if (bytes.len != dst.len) return;
                    @memcpy(dst, bytes);
                    st.dust_ed.face = .macro;
                    st.dust_ed.zone = .steps;
                    st.dust_ed.mac_row = i;
                },
                else => return,
            }
            st.dirty = true;
        },
        // DUSK (XIV): the D## shape one bank over — the `du_*` classes
        // are SCOPE-RELATIVE, so a `du_field` ordinal here is a
        // `duskedit.Field`. A structural field's frame rebuild is the
        // CALLER's (duskGroupNeedsCycle holds the graph torn down).
        .dusk => |ki| {
            if (ki >= duskm.PATCHES) return;
            const patch = &sess.dusk_bank[ki];
            if (st.secExists(.dusk)) st.selectSlot(st.secBase(.dusk) + ki);
            switch (rec.addr) {
                .du_field => |fi| {
                    const n_fields = @typeInfo(duskedit.Field).@"enum".fields.len;
                    if (fi >= n_fields) return;
                    const f: duskedit.Field = @enumFromInt(fi);
                    duskedit.store(patch, f, @bitCast(switch (v) {
                        .word => |w| w,
                        else => return,
                    }));
                    st.dusk_ed.face = .voice;
                    st.dusk_ed.zone = .fields;
                    st.dusk_ed.cur = duskedit.indexOf(f);
                },
                .du_name => {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    patch.setName(bytes);
                    st.dusk_ed.name_len = @intCast(patch.nameTrim().len);
                },
                // XIV.b — the tables, restored whole into the LIVE bank
                // (the per-instance scanners re-read it every span, so
                // no cycle follows); the cursor walks to what moved.
                // the tag is u2, NOT u1: XIV.c's third table outgrew the
                // narrower cast and a FILTER-table `^Z` would have been
                // safety-checked illegal behaviour (found in XIV.d's
                // review of these arms; the cast now matches the enum)
                .du_clock => |tbi| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (tbi >= duskm.TABLES) return;
                    const tb: duskm.Table = @enumFromInt(@as(u2, @intCast(tbi)));
                    const dst = std.mem.asBytes(patch.clockOf(tb));
                    if (bytes.len != dst.len) return;
                    @memcpy(dst, bytes);
                    st.dusk_ed.face = .tables;
                    st.dusk_ed.tab = tb;
                    st.dusk_ed.zone = .head;
                },
                .du_step => |sp| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (sp.tab >= duskm.TABLES) return;
                    const tb: duskm.Table = @enumFromInt(@as(u2, @intCast(sp.tab)));
                    duskStepRestore(patch, tb, sp.row, bytes);
                    st.dusk_ed.face = .tables;
                    st.dusk_ed.tab = tb;
                    st.dusk_ed.zone = .fields;
                    st.dusk_ed.row = sp.row;
                },
                .du_table => |tbi| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (tbi >= duskm.TABLES) return;
                    const tb: duskm.Table = @enumFromInt(@as(u2, @intCast(tbi)));
                    duskTableRestore(patch, tb, bytes);
                    st.dusk_ed.face = .tables;
                    st.dusk_ed.tab = tb;
                    st.dusk_ed.zone = .fields;
                    st.dusk_ed.row = @min(st.dusk_ed.row, duskedit.appendRow(patch, tb));
                },
                // XIV.d — the three modulators, each restored whole into
                // the LIVE bank, the cursor walking to what moved (`^Z`
                // is something you can SEE as well as hear — XIII.c).
                .du_lfo => |i| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (i >= duskm.LFOS) return;
                    const dst = std.mem.asBytes(&patch.lfos[i]);
                    if (bytes.len != dst.len) return;
                    @memcpy(dst, bytes);
                    st.dusk_ed.face = .mod;
                    st.dusk_ed.zone = .fields;
                    st.dusk_ed.mod_row = duskedit.modRowOf(.lfo, i);
                },
                .du_env => |i| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (i >= duskm.MOD_ENVS) return;
                    const dst = std.mem.asBytes(&patch.mod_envs[i]);
                    if (bytes.len != dst.len) return;
                    @memcpy(dst, bytes);
                    st.dusk_ed.face = .mod;
                    st.dusk_ed.zone = .fields;
                    st.dusk_ed.mod_row = duskedit.modRowOf(.env, i);
                },
                .du_route => |i| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (i >= duskm.MOD_ROUTES) return;
                    const dst = std.mem.asBytes(&patch.routes[i]);
                    if (bytes.len != dst.len) return;
                    @memcpy(dst, bytes);
                    st.dusk_ed.face = .mod;
                    st.dusk_ed.zone = .fields;
                    st.dusk_ed.mod_row = duskedit.modRowOf(.route, i);
                },
                // XIV.f — a binding, restored whole, the cursor walking
                // to the row that moved (dust's arm one bank over).
                .du_bind => |i| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (i >= duskedit.MACRO_ROWS) return;
                    const dst = std.mem.asBytes(duskedit.bindOf(patch, i));
                    if (bytes.len != dst.len) return;
                    @memcpy(dst, bytes);
                    st.dusk_ed.face = .macro;
                    st.dusk_ed.zone = .fields;
                    st.dusk_ed.mac_row = i;
                },
                else => return,
            }
            st.dirty = true;
        },
        // THE CHORD TABLE (IV.4): the whole packed table both ways,
        // published into the ACTIVE home (module or session, s37) —
        // LIVE, the chips re-read the buffer every frame. The cursor
        // follows: clamp the chord row into the restored table.
        .swm_chords => {
            if (rec.addr != .chords_all) return;
            const bytes = switch (v) {
                .blob => |b| b,
                else => return,
            };
            if (!setActiveChords(sess, bytes)) return;
            const cv = chordedit.view(activeChords(sess), st.chord_ed.chord);
            st.chord_ed.row = @min(st.chord_ed.row, cv.entries.len);
        },
        // THE TEMPO TABLE (s80): the chords' shape one table over —
        // whole blobs for the programs, the 2-byte pair per subtune —
        // both LIVE through setTempoTable/setSubtuneTempo plus the
        // player's re-arm flags. The cursor follows: clamp the pane
        // row into the restored program.
        .swm_tempo => {
            const sm = sess.sw_module orelse return;
            switch (rec.addr) {
                .tempo_all => {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (!sm.setTempoTable(bytes)) return;
                    if (sess.sw_player) |p| p.tempo_progs_dirty.store(true, .release);
                    const tv = tempoedit.view(sm.tempo_table, st.tempo_ed.prog);
                    st.tempo_ed.row = @min(st.tempo_ed.row, tv.rows.len);
                },
                .tempo_pair => |sub| {
                    const bytes = switch (v) {
                        .blob => |b| b,
                        else => return,
                    };
                    if (bytes.len < 2) return;
                    if (!sm.setSubtuneTempo(sub, .{ bytes[0], bytes[1] })) return;
                    if (sess.sw_player) |p| p.tempo_pair_dirty.store(true, .release);
                },
                else => return,
            }
        },
        // THE SAVE REPORT's CLEAR ALL (VIII.5): the scope is the whole
        // TABLE, so the addr names the pattern and one group carries
        // every one the button emptied. Both halves reuse the LENGTH
        // records' own apply — a clear IS a geometry swap, which is why
        // nothing here had to learn a new way to write a pattern.
        .patterns => switch (rec.addr) {
            .pat_clear => |idx| {
                const m = sess.module orelse return;
                if (idx >= m.patterns.len) return;
                const g = switch (v) {
                    .pat_geo => |g| g,
                    else => return,
                };
                if (g.rows == 0 or g.cells.len < @as(usize, g.rows) * itf.MAX_CHANNELS) return;
                m.patterns[idx] = .{ .rows = g.rows, .cells = g.cells };
                syncPattern(st);
            },
            .sw_pat_clear => |idx| {
                const sm = sess.sw_module orelse return;
                if (idx >= sm.patterns.len) return;
                const bytes = switch (v) {
                    .blob => |b| b,
                    else => return,
                };
                var rows_buf: [swmod.ROWS_CAP]swmod.Row = undefined;
                const rows = unpackSwRows(bytes, &rows_buf) orelse return;
                if (!sm.setPatternRows(idx, rows)) return;
                sess.swm_dirty = true;
                syncPattern(st);
            },
            // XII.4 — a block verb on the SW side, one record per phrase
            // it touched. No op here ever RESIZES a phrase, so the rows
            // go back one at a time through the store function every SW
            // edit uses (support bytes first, note LAST): the transport
            // may be playing this phrase while the undo lands.
            .sw_block => |idx| {
                const sm = sess.sw_module orelse return;
                if (idx.pat >= sm.patterns.len) return;
                const bytes = switch (v) {
                    .blob => |b| b,
                    else => return,
                };
                var rows_buf: [swmod.ROWS_CAP]swmod.Row = undefined;
                const rows = unpackSwRows(bytes, &rows_buf) orelse return;
                if (!sm.materializePattern(idx.pat)) return;
                const pat = &sm.patterns[idx.pat];
                if (rows.len == pat.len()) {
                    for (rows, 0..) |r, i| writeSwRow(pat, i, r);
                } else if (!sm.setPatternRows(idx.pat, rows)) return;
                sess.swm_dirty = true;
                syncPattern(st);
            },
            else => return,
        },
        // the rest record nothing yet (step 7) — an empty stack can
        // never hand us one of their records
        else => {},
    }
}

/// ^Z / ^Y. Undo acts on THE SCOPE UNDER THE CURSOR and on nothing
/// else, so an empty one is a safe no-op — which only works if it says
/// where the history actually is. Carries the graph context because a
/// structural record (II.2) applies inside the device-stopped cycle;
/// callers refresh their player mirrors after.
fn undoStep(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    dir: undo.Dir,
) void {
    var nbuf: [32]u8 = undefined;
    var buf: [96]u8 = undefined;
    const verb = if (dir == .undo) "undo" else "redo";
    const scope = undoScopeFor(sess, st, dir) orelse {
        st.setStatus(std.fmt.bufPrint(&buf, "nothing to {s} here", .{verb}) catch "nothing to undo");
        return;
    };
    sess.undo.closeRun(); // undo is itself "another verb"
    const recs = sess.undo.step(scope, dir) orelse {
        var ebuf: [32]u8 = undefined;
        const here = undo.scopeName(scope, &nbuf);
        st.setStatus(if (sess.undo.elsewhere(scope, dir)) |e|
            std.fmt.bufPrint(&buf, "nothing to {s} in {s} - {d} in {s}", .{
                verb, here, e.n, undo.scopeName(e.scope, &ebuf),
            }) catch "nothing to undo"
        else
            std.fmt.bufPrint(&buf, "nothing to {s} in {s}", .{ verb, here }) catch "nothing to undo");
        return;
    };
    // no dirty flags here (II.4): the step itself moved the save-point
    // counter, and setting the sticky would keep the `*` lit on the
    // very undo that walks back to the save
    applyUndoGroupCycled(allocator, sess, st, engine, rig, sid_ok, audio_ok, scope, recs, dir);
    var abuf: [24]u8 = undefined;
    const left = sess.undo.steps(scope, dir); // PRESSES left, not records
    st.setStatus(std.fmt.bufPrint(&buf, "{s} {s} {s}  ({d} more)", .{
        verb,
        undo.scopeName(scope, &nbuf),
        // a GROUP is named by its LAST store — smpedit lands the loop
        // window first and the switch that arms it last, and the switch
        // is what the user thinks they did
        hud.undoWhereIn(scope, recs[recs.len - 1].addr, &abuf),
        left,
    }) catch verb);
}

/// One GROUP through applyUndoRecord — a group goes back the way it
/// came, so undo walks it in reverse (the smpedit loop-switch order).
/// undoStep applies one; the popup's ENTER-to-travel applies a run.
fn applyUndoGroup(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    scope: undo.Scope,
    recs: []const undo.Record,
    dir: undo.Dir,
) void {
    if (dir == .undo) {
        var i = recs.len;
        while (i > 0) {
            i -= 1;
            applyUndoRecord(allocator, sess, st, scope, recs[i], dir);
        }
    } else {
        for (recs) |r| applyUndoRecord(allocator, sess, st, scope, r, dir);
    }
}

/// Does this group hold a STRUCTURAL record — one whose apply moves a
/// pointer the audio thread walks? (The snapshot class, II.2/II.3.
/// The SWM length record is NOT here: capacity-backing made its apply
/// live.)
fn groupNeedsCycle(recs: []const undo.Record) bool {
    for (recs) |r| {
        if (r.addr == .pat_len or r.addr == .rack_del) return true;
        if (r.addr == .pat_clear) return true; // VIII.5, the same swap
        if (r.addr == .pat_block) return true; // XII, the same swap again
        if (r.addr == .smp_data) return true; // M40, the PCM pointer swap
    }
    return false;
}

/// XIV — does this DUSK-scoped group move the FRAME MEMORY's inputs?
/// A restored `sample`/`frame_len` needs the sets rebuilt, which only
/// the device-stopped cycle may do (the same reason the edit itself
/// cycled).
fn duskGroupNeedsCycle(recs: []const undo.Record) bool {
    for (recs) |r| {
        switch (r.addr) {
            .du_field => |fi| {
                const n = @typeInfo(duskedit.Field).@"enum".fields.len;
                if (fi < n and duskedit.structural(@enumFromInt(fi))) return true;
            },
            else => {},
        }
    }
    return false;
}

/// applyUndoGroup, wrapped in the device-stopped cycle when the group
/// needs one — the same stop → teardown → store → rebuild shape the
/// edit itself used (applyPatternLength). Callers must refresh their
/// player_inst/sw_player loop mirrors after this returns.
fn applyUndoGroupCycled(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    scope: undo.Scope,
    recs: []const undo.Record,
    dir: undo.Dir,
) void {
    const dusk_cycle = scope == .dusk and duskGroupNeedsCycle(recs);
    if (!groupNeedsCycle(recs) and !dusk_cycle) {
        applyUndoGroup(allocator, sess, st, scope, recs, dir);
        return;
    }
    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    applyUndoGroup(allocator, sess, st, scope, recs, dir);
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;
    // a rack delete moved the pool slices — the live view follows
    syncRackMirrors(sess, st, rig, sid_ok);
}

/// ENTER in the ^U popup (II.1): travel the HEAD to the selected entry.
/// Pointing at a DONE entry undoes it (and everything newer); pointing
/// at an UNDONE one redoes it (and everything older) — "I undid three
/// too far" is three lines up, one ENTER. Groups stay atomic: the walk
/// uses the same step() the keys use, so it can overshoot a mid-group
/// target to the group's own boundary and never split one.
fn undoTravel(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    rec_idx: usize,
) void {
    // the same resolution the popup shows (dir null: whole-stack)
    const scope = undoScopeFor(sess, st, null) orelse return;
    sess.undo.closeRun();
    const v0 = sess.undo.view(scope);
    if (v0.recs.len == 0) return;
    const idx = @min(rec_idx, v0.recs.len - 1);
    const dir: undo.Dir = if (idx < v0.cursor) .undo else .redo;
    var moved: usize = 0; // records travelled (the popup counts records)
    var steps: usize = 0; // presses it would have been
    while (true) {
        const cursor = sess.undo.view(scope).cursor;
        const done = switch (dir) {
            .undo => cursor <= idx, // the target fell off the DONE side
            .redo => cursor > idx, // the target joined it
        };
        if (done) break;
        const recs = sess.undo.step(scope, dir) orelse break;
        applyUndoGroupCycled(allocator, sess, st, engine, rig, sid_ok, audio_ok, scope, recs, dir);
        moved += recs.len;
        steps += 1;
    }
    var buf: [96]u8 = undefined;
    var nbuf: [32]u8 = undefined;
    st.setStatus((if (moved == 0)
        std.fmt.bufPrint(&buf, "already there", .{})
    else
        std.fmt.bufPrint(&buf, "travel: {s} {d} step(s) in {s}", .{
            if (dir == .undo) "undid" else "redid",
            steps,
            undo.scopeName(scope, &nbuf),
        })) catch "travelled");
}

/// Is the session's document different from the last save? The store's
/// save-point counter covers every RECORDED edit (so undoing back to
/// the save clears it — II.4); `sess.dirty` is the STICKY half, set
/// only by mutations no record carries (imports, structural creates,
/// cockpit facts) and cleared by saves alone.
/// The session-side twin of `hud.State.fileMode()` — the SAME pure
/// formula (`screens.deriveFileMode`), fed the session's own facts, so
/// the badge and the gates can never disagree (a context built in two
/// places drifts; GOTCHAS).
fn sessFileMode(sess: *const Session) hud.FileMode {
    return hud.deriveFileMode(
        sess.module != null,
        sess.sw_module != null,
        sess.proj != null,
        sess.rig.activeCount() > 0,
        sess.swi_pool.count(),
        // XIII/XIV: an armed synth slot IS a duet, either engine
        sess.rig.dustCount() > 0 or sess.rig.duskCount() > 0,
    );
}

/// X.7 — WHICH OF THE FOUR NAMES THIS SESSION'S SID HALF WEARS (s59).
/// A module names its own chips; a duet's rig names them for the
/// exporter. Both roads end in the same sentence — *the chip count
/// picks the extension, never the CLI and never a context enum* — and
/// this is the one place that says it, so the save dialog's suffix and
/// the EXPORT button's label cannot drift apart. Before the picker made
/// 2-4 chip sessions easy to CREATE, a `.sws` saved itself as `.swm`:
/// a file whose name lied about the magic inside it.
fn sessSwmExt(sess: *const Session) []const u8 {
    if (sess.sw_module) |sm| return swmod.extForChips(sm.chips());
    return swmod.extForChips(exportChipCount(sess.rig));
}

fn sessionDirty(sess: *const Session) bool {
    // swm_dirty is NOT in here: every SWM mutation carries a record
    // (the counter sees it), and that flag only decides whether the
    // next save rewrites the .swm file
    return sess.dirty or !sess.undo.isClean();
}

/// Once a frame: end the gesture if the cursor has left it, and show
/// the popup the history of the scope the cursor is on NOW. The view is
/// a slice into the store, refreshed every frame — nothing caches it.
fn syncUndoView(sess: *Session, st: *hud.State) void {
    sess.undo.noteCursor(undoRun(st));
    // the `*` is DERIVED, once a frame — this is what lets it turn
    // OFF when an undo walks the document back to the save point
    st.dirty = sessionDirty(sess);
    // ... and the chord face's table mirror rides the same once-a-frame
    // sync (the dump path seeds its own)
    st.chords_view = activeChords(sess);
    // ... and the tempo pane's two mirrors (s80), same reason
    if (sess.sw_module) |sm| {
        st.tempo_view = sm.tempo_table;
        if (sm.subtune_tempos.len > 0)
            st.tempo_pair_view = sm.subtune_tempos[@min(st.sub_view, sm.subtune_tempos.len - 1)];
    } else {
        st.tempo_view = &.{};
        st.tempo_pair_view = swmod.DEF_SUBTEMPO;
    }
    // ... and DUST's (XIII.b): the bank the faces draw from, the slot
    // the jam sounds, the four playheads and the write budget. All of it
    // is READ from the live objects once a frame, the `chords_view`
    // rule — the faces and their dumps then draw from State alone.
    syncDustToState(st, sess);
    syncDuskToState(st, sess); // XIV: ... and DUSK's, the same rule
    st.syncRackSel(); // M27: the cursor belongs to the section on screen
    // the chord column follows the instrument (s39): a fresh selection
    // whose default-chord byte names a chord shows THAT chord — the
    // one its arp $7F actually runs; a manual ◀ ▶ pick survives until
    // the selection moves again
    if (st.ins_sel != st.chord_seed_sel) {
        st.chord_seed_sel = st.ins_sel;
        st.seedChordSel();
    }
    // the popup shows what ^Z would act on — the same fall-through
    const scope = undoScopeFor(sess, st, null) orelse {
        st.undo_view = .{};
        st.undo_name_len = 0;
        return;
    };
    st.undo_view = sess.undo.view(scope);
    var nbuf: [24]u8 = undefined;
    hud.setUndoName(st, undo.scopeName(scope, &nbuf));
    if (st.undo_scroll > st.undo_view.recs.len -| 1) st.undo_scroll = st.undo_view.recs.len -| 1;
    if (st.undo_sel > st.undo_view.recs.len -| 1) st.undo_sel = st.undo_view.recs.len -| 1;
}

/// Audition an SWM-cell entry through the SID jam lane with the W##
/// stamp instrument (the concatenated jam pool: S## first, then W##).
fn previewSwEntry(st: *hud.State, rig: *swrig.SidRig, jam_hold: *[96]u64, swn: u8, hold: ?u64) void {
    const stamp = st.stampForSw();
    if (stamp == 0 or !st.jam_ready) return;
    rig.jam.pushNoteOn(swn, st.sid_pool.len + @as(usize, stamp) - 1);
    if (hold) |hf| jam_hold[swn] = st.frame_no + hf;
}

/// ENTER ON AN INS NUMBER JUMPS TO THAT INSTRUMENT (VII.3, m64's own
/// ask). The key was free — the FX picker claims `.fx`, `.param` and
/// the SW `.note` field only, so `.ins` fell through to nothing.
///
/// THE WAY BACK IS TAB (m64's ruling): nothing is remembered and ESC
/// does not retrace. The pattern cursor never moved — it is still on
/// the cell you left — so TAB, which already means "the notes", lands
/// exactly there. A breadcrumb would buy one keystroke and cost a
/// second navigation model.
///
/// It lands on the RACK, not inside the editor: the rack keeps the jam
/// piano under your fingers (hear the thing you just jumped to), and
/// RIGHT is one key into the editor — the same landing `;`/`'` + TAB
/// has always given.
///
/// Returns false whenever the byte is NOT an instrument number, and
/// `openFxPicker` takes the key from there (VII.5): an EMPTY field —
/// m64's VII.3 do-nothing case, which he re-ruled in s50 — and the two
/// bytes this used to refuse by name, `$3F` and `$40+`. The refusal
/// BECAME the door: same key, the byte deciding, an instrument number
/// JUMPS and everything else PICKS.
fn insJump(sess: *Session, st: *hud.State) bool {
    const tgt = editTarget(st, sess);
    const space: hud.State.InsSpace = switch (tgt) {
        .none => return false,
        .sw_cell => .sw,
        .cell => |t| switch (t.kind) {
            .it => .it,
            .sd => .sd,
            // XIII: a SYN ins is a PATCH ADDRESS into DUST's own bank —
            // and since s92 ENTER JUMPS there like every other column's
            // (VII.3): through `selectSlot` (the rack turns the page),
            // with the column's own slot becoming the selected instance
            // (§6.1: on the grid, the cursor's column names it). An
            // empty cell falls to the picker (VII.5); a byte past the
            // bank refuses BY NAME and is CONSUMED — falling through
            // would land ENTER in the wrong namespace (the s82 lesson).
            .syn => {
                if (patedit.fieldAt(.syn, st.cursor_field) != .ins) return false;
                var sb: [96]u8 = undefined;
                const slot = st.dustSlotOf(st.cursor_chan) orelse return false;
                const byte: u8 = itCellAt(sess, st, t.row).ins;
                if (byte == 0) return false; // empty: the picker's key
                if (byte > dustm.PATCHES) {
                    st.setStatus(std.fmt.bufPrint(&sb, "D{X:0>2}: the DUST bank ends at " ++
                        "D{X:0>2} - every patch lives in the .zon's own 32", .{
                        byte, dustm.PATCHES,
                    }) catch "past the DUST bank");
                    return true;
                }
                if (!st.secExists(.dust)) return false;
                st.dust_slot = @intCast(slot);
                st.selectSlot(st.secBase(.dust) + byte - 1);
                st.ins_focus = .rack;
                st.rack_btn = 0;
                st.toggleWork(.instruments);
                const nm = sess.dust_bank[byte - 1].nameTrim();
                st.setStatus(std.fmt.bufPrint(&sb, "D{X:0>2}{s}{s} on DUST{d} - TAB back to the pattern", .{
                    byte,
                    @as([]const u8, if (nm.len > 0) " " else ""),
                    nm,
                    slot + 1,
                }) catch "jumped to the DUST patch");
                return true;
            },
            // XIV: a DUSK ins is a K## address — the same jump, one
            // bank over (VII.3 closes over DUSK from birth).
            .dusk => {
                if (patedit.fieldAt(.dusk, st.cursor_field) != .ins) return false;
                var sb: [96]u8 = undefined;
                const slot = st.duskSlotOf(st.cursor_chan) orelse return false;
                const byte: u8 = itCellAt(sess, st, t.row).ins;
                if (byte == 0) return false; // empty: the picker's key
                if (byte > duskm.PATCHES) {
                    st.setStatus(std.fmt.bufPrint(&sb, "K{X:0>2}: the DUSK bank ends at " ++
                        "K{X:0>2} - every patch lives in the .zon's own 32", .{
                        byte, duskm.PATCHES,
                    }) catch "past the DUSK bank");
                    return true;
                }
                if (!st.secExists(.dusk)) return false;
                st.dusk_slot = @intCast(slot);
                st.selectSlot(st.secBase(.dusk) + byte - 1);
                st.ins_focus = .rack;
                st.rack_btn = 0;
                st.toggleWork(.instruments);
                const nm = sess.dusk_bank[byte - 1].nameTrim();
                st.setStatus(std.fmt.bufPrint(&sb, "K{X:0>2}{s}{s} on DUSK{d} - TAB back to the pattern", .{
                    byte,
                    @as([]const u8, if (nm.len > 0) " " else ""),
                    nm,
                    slot + 1,
                }) catch "jumped to the DUSK patch");
                return true;
            },
        },
    };
    // the INS field only — every other stop on the walk is somebody
    // else's key (the picker's three, the note column's piano)
    const col_kind: patedit.ColKind = if (space == .it) .it else .sd;
    if (patedit.fieldAt(col_kind, st.cursor_field) != .ins) return false;
    const byte: u8 = switch (tgt) {
        .none => 0,
        .cell => |t| itCellAt(sess, st, t.row).ins,
        .sw_cell => |t| blk: {
            const sm = sess.sw_module orelse break :blk 0;
            const pidx = st.swm_ptns[@min(t.track, swmod.MAX_TRACKS - 1)];
            break :blk sm.patterns[pidx].rowAt(t.row).ins;
        },
    };
    var buf: [96]u8 = undefined;
    switch (st.insSlotOf(space, byte)) {
        // both fall through to THE INS-COLUMN PICKER, which is the
        // whole of VII.5: `insSlotOf` still says WHY they are not
        // instruments, and the picker is now the better answer than
        // saying it out loud
        .empty, .not_an_instrument => return false,
        .over_cap => |m| {
            // NOT "load one and it will be there" (VIII.3b): every slot
            // the address space has exists already, so this number is
            // past the END of it and always will be. The refusal names
            // the last address that CAN exist, in the same hex the cell
            // is written in — a bare count beside a hex label reads as
            // one more hex number (VII.2's own trap).
            const where: []const u8 = if (m.label == 'S')
                "the S## pool"
            else
                "this tune's bank";
            st.setStatus(std.fmt.bufPrint(&buf, "{c}{X:0>2}: {s} ends at {c}{X:0>2} - SID-Wizard's own instrument memory", .{
                m.label, m.num, where, m.label, m.cap,
            }) catch "past the instrument address space");
            return true;
        },
        .slot => |idx| {
            // THROUGH `selectSlot`, NEVER by hand (M27). Setting
            // `ins_sel` alone points the cursor at a row the list is
            // NOT DRAWING: the rack shows one SECTION at a time, and
            // `syncRackSel` drags the selection back into whichever one
            // that is on the very next frame. m64's road found it —
            // fresh session (the rack has never left P##), ENTER on an
            // SD column's `01`, receipt says `S01`, page shows the
            // SAMPLE bank, selection back on P01. `selectSlot`'s own
            // doc names this jump as a caller; it just never was one.
            st.selectSlot(idx);
            st.ins_focus = .rack; // the piano, not the field grid
            st.rack_btn = 0;
            st.toggleWork(.instruments);
            // the receipt says WHERE you are and how to get back — the
            // jump is one-way by design, so the way back is on screen
            var nb: [24]u8 = undefined;
            const nm = insSlotName(st, idx);
            st.setStatus(std.fmt.bufPrint(&buf, "{s}{s}{s} - TAB back to the pattern", .{
                insSlotLabel(st, idx, &nb),
                @as([]const u8, if (nm.len > 0) " " else ""),
                nm,
            }) catch "jumped to the instrument");
            return true;
        },
    }
}

/// The rack's own label for a unified index (`I0F` / `P02` / `S01` /
/// `W03`) — hex since VII.2, and derived from the SAME boundaries
/// `insSlotOf` inverts.
fn insSlotLabel(st: *const hud.State, idx: usize, buf: *[24]u8) []const u8 {
    const it_ins = st.itInsCount();
    const it_smp = st.itSmpCount();
    const p: struct { u8, usize } = if (idx < it_ins)
        .{ 'I', idx + 1 }
    else if (idx < it_ins + it_smp)
        .{ 'P', idx - it_ins + 1 }
    else if (idx < it_ins + it_smp + st.sid_pool.len)
        .{ 'S', idx - it_ins - it_smp + 1 }
    else
        .{ 'W', idx - it_ins - it_smp - st.sid_pool.len + 1 };
    return std.fmt.bufPrint(buf, "{c}{X:0>2}", .{ p[0], p[1] }) catch "??";
}

/// ... and its name, in whichever list the index falls in.
fn insSlotName(st: *const hud.State, idx: usize) []const u8 {
    const it_ins = st.itInsCount();
    const it_smp = st.itSmpCount();
    if (idx < it_ins) return st.module.?.instruments[idx].name;
    if (idx < it_ins + it_smp) return st.module.?.samples[idx - it_ins].name;
    if (idx < it_ins + it_smp + st.sid_pool.len)
        return st.sid_pool[idx - it_ins - it_smp].nameTrim();
    return st.swm.?.instruments[idx - it_ins - it_smp - st.sid_pool.len].nameTrim();
}

/// ENTER on the pattern grid (IV.5): open THE FX PICKER when the
/// cursor stands on a field with a pickable vocabulary — the SWM/SD
/// FX column, or the SW note column (its FX never had keys; the
/// picker IS the key). s43: the IT columns too — the letters off the
/// FX column, the S family off the param column, and the VOLUME
/// column's own ten commands, nine of which had no key either.
///
/// VII.5 adds the INS column, arriving here only when `insJump` has
/// declined the byte — so the same ENTER reads as *an instrument
/// number takes you to the instrument, anything else offers you the
/// vocabulary*. IT's ins column has no such vocabulary and says so.
fn openFxPicker(sess: *Session, st: *hud.State) bool {
    const tgt = editTarget(st, sess);
    if (tgt == .none) return false;
    const on_sw = tgt == .sw_cell;
    const col_kind: patedit.ColKind = if (on_sw) .sd else tgt.cell.kind;
    const field = patedit.fieldAt(col_kind, st.cursor_field);
    if (!on_sw and col_kind == .it) {
        const cell = itCellAt(sess, st, tgt.cell.row);
        const kind = fxpick.itKind(field, cell) orelse {
            // the two IT fields with nothing to pick, each answered
            // where the question is asked (m64's own s43 question, and
            // its VII.5 twin — an ENTER that lands on nothing has to
            // say why it landed on nothing)
            st.setStatus(if (field == .ins)
                "IT's ins column is a plain instrument number - SID/SWM columns carry ins-FX"
            else
                "the IT note column has no effects - the VOL and FX columns do");
            return true;
        };
        fxPickShow(st, kind, fxpick.itCur(kind, cell));
        return true;
    }
    // XIII.e — THE SYN COLUMN'S OWN DOOR. Its dialect is IT-letter
    // shaped, so it walks the IT road (`applyIt`, the S drill, the
    // param column's field-sensitivity) with its own short lists.
    if (col_kind == .syn) {
        const cell = itCellAt(sess, st, tgt.cell.row);
        const kind = fxpick.dustKind(field, cell) orelse {
            st.setStatus(if (field == .vol)
                "a SYN cell's volume IS velocity, 0-64 - it has no commands, only the number"
            else if (field == .ins)
                "a SYN ins is a PATCH ADDRESS (D01-D20) - the patch is where its knobs live"
                            else
                "the SYN note column plays notes - the FX column carries DUST's own vocabulary");
            return true;
        };
        fxPickShow(st, kind, fxpick.itCur(kind, cell));
        return true;
    }
    // XIV.f — THE DUSK COLUMN'S OWN DOOR (it consumed with a promise
    // since letter e; the dialect letter keeps it). IT-letter shaped,
    // so it walks the IT road with its own short lists — and the open
    // road is the one place that knows the slot's patch, so §8's
    // ruling lands HERE: the glide row DIMS on a poly patch.
    if (col_kind == .dusk) {
        const cell = itCellAt(sess, st, tgt.cell.row);
        const kind = fxpick.duskKind(field, cell) orelse {
            st.setStatus(switch (field) {
                .vol => "a DUSK cell's volume IS velocity, 0-64 - the VEL binding on the MACRO face ranges it",
                .ins => "a DUSK ins is a PATCH ADDRESS (K01-K20) - the patch is where its knobs live",
                else => "the DUSK note column plays notes - one cell is a whole CHORD when the patch's VOICES say so",
            });
            return true;
        };
        fxPickShow(st, kind, fxpick.itCur(kind, cell));
        // the patch the CELL would play: its own ins byte, else the
        // slot's current — the honest read for the dim
        const slot = @as(usize, st.cursor_chan) -| sidrig.DUSK_BASE;
        const ki: usize = if (cell.ins != 0 and cell.ins <= duskm.PATCHES)
            cell.ins - 1
        else if (slot < sidrig.MAX_DUSK)
            @min(sess.rig.dusk[slot].patch, duskm.PATCHES - 1)
        else
            0;
        if (sess.dusk_bank[ki].voices > 1) {
            st.fxpick.dim_code = duskm.FX_G;
            st.fxpick.dim_reason = "the glide is MONO-ONLY - this K## is a CHORD: Gxx retrigs";
        }
        return true;
    }
    const pick: fxpick.Kind = switch (field) {
        .fx, .param => .fx,
        .ins => fxpick.insKind(col_kind) orelse return false,
        .note => if (on_sw) .note else {
            st.setStatus("SID columns in an IT song carry no note-FX - only a real .swm has them");
            return true;
        },
        else => return false,
    };
    // reopening on a placed effect starts where the cell is
    fxPickShow(st, pick, fxPickCur(sess, st, tgt, pick));
    return true;
}

/// THE BYTE THE PICKER IS LOOKING AT, for one target and one SW-dialect
/// list: what `preselect` lands on, and what `fxpick.applySw` must not
/// destroy. ONE function, because the open and the commit disagreeing
/// about which byte a cell "already holds" is precisely how a look
/// would cost a value (s50). The IT lists do not come here — their
/// parameter lives in a second byte and `fxpick.applyIt` owns it.
fn fxPickCur(sess: *const Session, st: *const hud.State, tgt: EditTarget, kind: fxpick.Kind) u8 {
    return switch (tgt) {
        .none => 0,
        .sw_cell => |t| blk: {
            const sm = sess.sw_module orelse break :blk 0;
            const row = sm.patterns[st.swm_ptns[@min(t.track, swmod.MAX_TRACKS - 1)]].rowAt(t.row);
            break :blk switch (kind) {
                .note, .note_vib => row.note,
                .ins_fx => row.ins,
                else => row.fx,
            };
        },
        // an SD cell keeps the ins byte verbatim and the fx byte behind
        // the $17 escape — sdFxByte is the decode both speak
        .cell => |t| blk: {
            const cell = itCellAt(sess, st, t.row);
            break :blk if (kind.isIns()) cell.ins else patedit.sdFxByte(cell);
        },
    };
}

/// The cell under the cursor on the shown IT pattern (the caller has
/// already resolved the row through editTarget).
fn itCellAt(sess: *const Session, st: *const hud.State, row: usize) itf.Cell {
    const m = sess.module orelse return .{};
    return m.patterns[st.pattern_idx].at(row, st.cursor_chan);
}

/// Raise the picker on a list, landed on what the cell already holds.
/// One road in, so the DRILL (the S family, one level down) opens
/// exactly the way the first ENTER did.
fn fxPickShow(st: *hud.State, kind: fxpick.Kind, cur: u8) void {
    st.fxpick.kind = kind;
    st.fxpick.back = null; // a fresh open has nowhere to go back to
    // XIV.f: the dim is the OPEN road's fact — it re-decides per open
    // (the drill saves and restores it around this call)
    st.fxpick.dim_code = null;
    st.fxpick.dim_reason = "";
    fxpick.preselect(&st.fxpick, cur);
    st.fxpick.scroll = st.fxpick.sel -| (FX_VIS / 2);
    st.fx_popup = true;
}

/// ENTER on a DRILL row (IT's S family, and s50's `$6x` vibrato): down
/// one level, landed on the byte the cell already carries, remembering
/// the way back. The sub-list preselects against the SAME byte its
/// parent was looking at — it is the same field, one level in.
fn fxPickDrill(sess: *Session, st: *hud.State, sub: fxpick.Kind) void {
    const from = st.fxpick.kind;
    const from_sel = st.fxpick.sel;
    const tgt = editTarget(st, sess);
    // M33 — THE DOOR THAT REFUSES. The DUET FX row sits in the SW
    // dialect's list, which the SWM grid shares with the SD columns —
    // but a `.swm` row is four bytes that all go to a C64, so there is
    // nowhere to put a send there. Say that, rather than open a list
    // whose every pick would have to fail.
    if (sub == .duet and tgt == .sw_cell) {
        st.setStatus("DUET FX are the mixer's own - a .swm row has no byte for them (a SID has no reverb). SID columns in a duet do.");
        return;
    }
    const cur: u8 = if (sub.isIt()) blk: {
        const cell = switch (tgt) {
            .cell => |t| itCellAt(sess, st, t.row),
            else => itf.Cell{},
        };
        break :blk fxpick.itCur(sub, cell);
    } else fxPickCur(sess, st, tgt, sub);
    // the dim survives the walk down and back (it belongs to the open,
    // and the sub-lists' codes cannot collide with it)
    const dim_code = st.fxpick.dim_code;
    const dim_reason = st.fxpick.dim_reason;
    fxPickShow(st, sub, cur);
    st.fxpick.dim_code = dim_code;
    st.fxpick.dim_reason = dim_reason;
    st.fxpick.back = from;
    st.fxpick.back_sel = from_sel;
}

/// ESC one level down: back up, landed on the row ENTER left from.
/// The cell cannot say where that was — nothing was committed on the
/// way in, which is exactly what makes the walk free.
fn fxPickBack(st: *hud.State, to: fxpick.Kind) void {
    st.fxpick.kind = to;
    st.fxpick.back = null;
    st.fxpick.sel = @min(st.fxpick.back_sel, fxpick.list(to).len - 1);
    st.fxpick.scroll = st.fxpick.sel -| (FX_VIS / 2);
}

/// The picker's list height at the 80x24 floor — move() follows with
/// this number and the draw clamps its own, so the selection is on
/// screen at every terminal size.
const FX_VIS: usize = 16;

/// The pick lands (IV.5): the effect byte into the cell under the
/// cursor, through the SAME apply roads every typed byte takes — one
/// record, LIVE store, the receipt is the effect's own description.
fn fxPickCommit(
    sess: *Session,
    st: *hud.State,
    rig: *swrig.SidRig,
    player_inst: ?*pl.Player,
    jam_hold: *[96]u64,
    e: fxpick.Entry,
) void {
    var buf: [96]u8 = undefined;
    // XIV.d — DUSK's two lists, the same fork one bank over: the pick
    // commits through `duskedit.applyPick` (the store a typed digit
    // uses), and a mod edit is never structural, so no rebuild follows.
    if (fxpick.isDusk(st.fxpick.kind)) {
        const patch = duskTarget(sess, st) orelse return;
        const act = duskedit.applyPick(&st.dusk_ed, patch, &dusk_scratch, e.code);
        switch (act) {
            .write => |what| _ = duskApply(sess, st, &dusk_scratch, what),
            else => {},
        }
        const tail: []const u8 = if (st.fxpick.kind != .dusk_dst)
            ""
        else blk: {
            const rt = &patch.routes[@min(
                duskedit.modAt(st.dusk_ed.mod_row, 0).idx,
                duskm.MOD_ROUTES - 1,
            )];
            break :blk if (rt.dst == .none) "" else std.fmt.bufPrint(
                buf[64..],
                " ({d} {s})",
                .{ rt.amount, rt.dst.unit() },
            ) catch "";
        };
        st.setStatus(std.fmt.bufPrint(&buf, "{s}: {s}{s}", .{ e.name, e.desc, tail }) catch e.name);
        return;
    }
    // XIII.c — DUST'S TWO LISTS address an ENUM, not a pattern cell, so
    // they fork before the target is even asked for. The commit goes
    // through `dustedit.applyPick`, which is the same store a typed
    // digit uses: one record, one receipt, one seeded amount.
    if (fxpick.isDust(st.fxpick.kind)) {
        const patch = dustTarget(sess, st) orelse return;
        const act = dustedit.applyPick(&st.dust_ed, patch, &dust_scratch, e.code);
        _ = dustAct(sess, st, &dust_scratch, act);
        // the receipt says what the pick SEEDED, in the destination's
        // own units — a route says its amount, a binding its range
        const tail: []const u8 = if (st.fxpick.kind != .dust_dst)
            ""
        else if (st.dust_ed.face == .macro) blk: {
            const b = dustedit.bindAt(patch, st.dust_ed.mac_row);
            break :blk if (b.dest == .none) "" else std.fmt.bufPrint(
                buf[64..],
                " ({d}..{d} {s})",
                .{ b.min, b.max, b.dest.unit() },
            ) catch "";
        } else blk: {
            const rt = &patch.routes[@min(
                dustedit.modAt(st.dust_ed.mod_row, 0).idx,
                dustm.MOD_ROUTES - 1,
            )];
            break :blk if (rt.dst == .none) "" else std.fmt.bufPrint(
                buf[64..],
                " ({d} {s})",
                .{ rt.amount, rt.dst.unit() },
            ) catch "";
        };
        st.setStatus(std.fmt.bufPrint(&buf, "{s}: {s}{s}", .{ e.name, e.desc, tail }) catch e.name);
        return;
    }
    const tgt = editTarget(st, sess);
    // M33: which units were bypassed BEFORE this pick, so the receipt
    // can say that placing the cell armed one (`armSendUnit` sets its
    // own status, and this road's receipt lands after it)
    const fx_before = sess.room.fx;
    // THE KEEP RULE (m64, s50): when the pick resolves to the byte the
    // cell ALREADY holds, nothing is stored and nothing is recorded —
    // a no-op record would make the next ^Z look broken. `kept` carries
    // the dialed byte to the receipt, so a look that changed nothing
    // still says what it was looking at.
    var kept: ?u8 = null;
    switch (tgt) {
        .none => return,
        .sw_cell => |t| {
            const sm = sess.sw_module.?;
            const before = sm.patterns[st.swm_ptns[@min(t.track, swmod.MAX_TRACKS - 1)]].rowAt(t.row);
            var row = before;
            const byte = fxpick.applySw(fxPickCur(sess, st, tgt, st.fxpick.kind), e);
            switch (st.fxpick.kind) {
                .note, .note_vib => row.note = byte,
                // VII.5: the byte goes in the INSTRUMENT column — the
                // list is the only difference, the road is the same one
                .ins_fx => row.ins = byte,
                else => row.fx = byte, // big keeps its val; small ignores it
            }
            if (std.meta.eql(row, before))
                kept = if (byte != e.code) byte else null
            else
                applySwCellWrite(sess, st, rig, jam_hold, t.track, t.row, .{ .row = row }, null);
        },
        .cell => |t| {
            const before = itCellAt(sess, st, t.row);
            var cell = before;
            // the IT lists never keep a byte this way (their parameter
            // is a SECOND byte, which applyIt carries on its own), so
            // `byte` stays the entry's own code down that road
            var byte: u8 = e.code;
            if (st.fxpick.kind == .duet) {
                // M33: the list addresses a UNIT and the column picks
                // the byte — the one place the two dialects' spellings
                // are resolved. A cell that was not a send yet and has
                // no parameter starts at the console's own default,
                // because `a00` is a command that does nothing.
                const unit: fx.Unit = @enumFromInt(e.code);
                // the amount the cell already carries — its own if it
                // was a send, whatever the old effect's parameter was
                // otherwise (the picker's "big keeps its val" rule),
                // and the console's default where there is nothing.
                const amt: u8 = if (patedit.duetSend(t.kind, cell)) |d|
                    d.val
                else if (cell.fxparam != 0)
                    @min(cell.fxparam, fx.SEND_MAX)
                else
                    fxedit.SEND_DEFAULT;
                cell.fx = fx.sendFxByte(if (t.kind == .sd) .sd else .it, unit);
                cell.fxparam = fx.sendParam(unit, amt);
            } else if ((t.kind == .it or t.kind == .syn or t.kind == .dusk) and !st.fxpick.kind.isIns()) {
                // THE IT DIALECT — the reducer owns the byte rules, and
                // XIII.e's SYN lists are the same shape (IT letters, a
                // parameter in its own byte), so they take this road too
                // — XIV.f: and DUSK's, the fourth speaker of it
                cell = fxpick.applyIt(st.fxpick.kind, cell, e);
            } else {
                byte = fxpick.applySw(fxPickCur(sess, st, tgt, st.fxpick.kind), e);
                if (st.fxpick.kind.isIns()) {
                    // an SD column stores the SW ins byte VERBATIM, so
                    // the ins pick needs no escape — unlike the fx one
                    cell.ins = byte;
                } else if (byte < 0x20) {
                    cell.fx = byte;
                } else {
                    // the SD dialect's small-FX escape ($17 + the byte)
                    cell.fx = patedit.SMALL_FX_ESCAPE;
                    cell.fxparam = byte;
                }
            }
            if (std.meta.eql(cell, before))
                kept = if (byte != e.code) byte else null
            else
                applyCellWrite(sess, st, rig, player_inst, jam_hold, t.row, t.kind, .{ .cell = cell }, null);
        },
    }
    // the receipt teaches: the effect's own spelling, name and parameter
    var kbuf: [24]u8 = undefined;
    var tail: []const u8 = if (kept) |k|
        std.fmt.bufPrint(&kbuf, " - {X:0>2} kept", .{k}) catch ""
    else
        "";
    if (st.fxpick.kind == .duet) {
        const u: fx.Unit = @enumFromInt(e.code);
        if (!fx_before.isOn(u) and sess.room.fx.isOn(u))
            tail = std.fmt.bufPrint(&kbuf, " - {s} ARMED", .{fx.unitName(u)}) catch "";
    }
    st.setStatus(if (e.label.len != 0)
        std.fmt.bufPrint(&buf, "{s} {s}: {s}{s}", .{ e.label, e.name, e.desc, tail }) catch e.name
    else
        std.fmt.bufPrint(&buf, "{s}: {s}{s}", .{ e.name, e.desc, tail }) catch e.name);
}

/// EDIT mode: one printable char through the field router. True when
/// the field consumed it (alphabet capture); false falls through to
/// the hotkeys.
fn patternEditChar(
    st: *hud.State,
    sess: *Session,
    rig: *swrig.SidRig,
    player_inst: ?*pl.Player,
    jam_hold: *[96]u64,
    kitty: bool,
    ch: u8,
) bool {
    switch (editTarget(st, sess)) {
        .none => {
            // THE END FACE has a keyboard half (M26): the shared axis
            // lets the cursor stand on a row a column does not have, and
            // a keystroke there did nothing at all — silently. Say why.
            swEndRefusal(st, sess, ch);
            return false;
        },
        .sw_cell => |t| {
            const sm = sess.sw_module.?;
            const row = sm.patterns[st.swm_ptns[@min(t.track, swmod.MAX_TRACKS - 1)]].rowAt(t.row);
            const field = patedit.fieldAt(.sd, st.cursor_field);
            switch (patedit.swmKey(&st.ed, field, row, ch, st.jam_octave, st.stampForSw())) {
                .pass => return false,
                .write => |w| {
                    applySwCellWrite(sess, st, rig, jam_hold, t.track, t.row, w, if (kitty) null else 20);
                    return true;
                },
            }
        },
        .cell => |t| {
            const m = sess.module.?;
            const pat = &m.patterns[st.pattern_idx];
            const field = patedit.fieldAt(t.kind, st.cursor_field);
            const cell = pat.at(t.row, st.cursor_chan);
            // XIII: `stampForChan`, not `stampFor` — a SYN column's
            // stamp is THAT SLOT's current patch, which the kind alone
            // cannot know. Typing a note there wrote no ins byte at all
            // until this (m64's first report: "C-5 ··").
            const stamp = st.stampForChan(st.cursor_chan);
            switch (patedit.key(&st.ed, t.kind, field, cell, ch, st.jam_octave, stamp)) {
                .pass => return false,
                .write => |w| {
                    applyCellWrite(sess, st, rig, player_inst, jam_hold, t.row, t.kind, w, if (kitty) null else 20);
                    return true;
                },
            }
        },
    }
}

/// The receipt for typing past a column's own phrase end (M26). Two
/// gates keep it quiet: the cursor must really be past THIS column's
/// last row, and `ch` must be a key the field under it would really
/// have taken — so every letter that is also a hotkey still falls
/// through without an explanation nobody asked for.
fn swEndRefusal(st: *hud.State, sess: *const Session, ch: u8) void {
    const trk = swTrackOfCursor(st) orelse return;
    const sm = sess.sw_module orelse return;
    if (trk >= sm.tracks() or trk >= swmod.MAX_TRACKS) return;
    const pidx = st.swm_ptns[trk];
    if (pidx >= sm.patterns.len) return;
    const plen = sm.patterns[pidx].len();
    if (plen == 0 or st.cursor_row < plen) return;
    var ed = st.ed; // a dry probe must never move the editor's state
    const field = patedit.fieldAt(.sd, st.cursor_field);
    switch (patedit.swmKey(&ed, field, .{}, ch, st.jam_octave, 0)) {
        .pass => return,
        .write => {},
    }
    var lb: [8]u8 = undefined;
    var buf: [96]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&buf, "{s}: phrase {X:0>2} ends at row {X:0>2} - 'l' grows it", .{
        swColLabel(sm, trk, &lb), pidx + 1, plen - 1,
    }) catch "");
}

/// Would this char type into the field under the cursor? (Dry probe
/// for key-repeat swallowing — must not move editor state.)
fn patternCharCaptured(st: *const hud.State, sess: *const Session, ch: u8) bool {
    var ed = st.ed; // scratch: probing must not touch last_note
    switch (editTarget(st, sess)) {
        .none => return false,
        .sw_cell => {
            const field = patedit.fieldAt(.sd, st.cursor_field);
            return switch (patedit.swmKey(&ed, field, .{}, ch, st.jam_octave, 0)) {
                .pass => false,
                .write => true,
            };
        },
        .cell => |t| {
            const m = sess.module.?;
            const pat = &m.patterns[st.pattern_idx];
            const field = patedit.fieldAt(t.kind, st.cursor_field);
            return switch (patedit.key(&ed, t.kind, field, pat.at(t.row, st.cursor_chan), ch, st.jam_octave, 0)) {
                .pass => false,
                .write => true,
            };
        },
    }
}

/// Shift+arrows on the pattern page: LSDJ transpose (EDIT mode, IT
/// grid) — LT/RT ±1 semitone, UP/DN ±12 octave; an empty cell gets
/// the last entered note first (m64's rule). Consumes the key.
fn patternShiftEdit(
    st: *hud.State,
    sess: *Session,
    rig: *swrig.SidRig,
    player_inst: ?*pl.Player,
    jam_hold: *[96]u64,
    k: anytype,
) bool {
    const delta: i8 = switch (k.type) {
        .ShiftLeft => -1,
        .ShiftRight => 1,
        .ShiftUp => 12,
        .ShiftDown => -12,
        else => return false,
    };
    if (!st.edit_mode) return false;
    // A MARKED BLOCK IS JUST A BIGGER VALUE (XII): m64's LSDJ law says
    // SHIFT+arrows changes the value under the cursor, and when a block
    // is up, "under the cursor" is the block. Same law, same keys, one
    // undo record — and it is IT's Alt-Q/Alt-A pair by another road.
    if (st.sel.on) return blockRun(
        sess,
        st,
        if (delta == 1 or delta == -1) .transpose else .octave,
        delta,
    );
    switch (editTarget(st, sess)) {
        .none => return false,
        .sw_cell => |t| {
            const sm = sess.sw_module.?;
            const row = sm.patterns[st.swm_ptns[@min(t.track, swmod.MAX_TRACKS - 1)]].rowAt(t.row);
            if (patedit.swmTranspose(&st.ed, row, delta, st.stampForSw())) |w|
                applySwCellWrite(sess, st, rig, jam_hold, t.track, t.row, w, 15);
            return true;
        },
        .cell => |t| {
            const m = sess.module.?;
            const pat = &m.patterns[st.pattern_idx];
            const cell = pat.at(t.row, st.cursor_chan);
            if (patedit.transpose(&st.ed, cell, delta, st.stampForChan(st.cursor_chan))) |w|
                applyCellWrite(sess, st, rig, player_inst, jam_hold, t.row, t.kind, w, 15);
            return true;
        },
    }
}

// ------------------------------------------------------------- session

/// Everything a live terminal session OWNS: the loaded content and the
/// audio graph built on it. Boot adopts main()'s CLI-loaded content;
/// the file dialog swaps pieces at runtime — always through the same
/// teardownGraph -> mutate content -> buildGraph cycle, with the audio
/// DEVICE STOPPED around it (the callback walks this graph).
const Session = struct {
    proj: ?project.Project = null,
    module: ?*itf.Module = null,
    /// THE MARK's clipboard (XII). The shape lives in `clip`, the cells
    /// in a buffer allocated on the FIRST copy and kept for the session
    /// — a whole side of a 256-row pattern is 16k cells, which belongs
    /// on the heap and not in the UI state. It outlives documents on
    /// purpose: copying a phrase out of one tune and into another is
    /// the point of having a clipboard at all.
    clip: patsel.Clip = .{},
    clip_buf: []itf.Cell = &.{},
    sw_module: ?*swmod.SwModule = null,
    swi_pool: SwiPool = .{},
    /// THE PER-SLOT LOAD's destination (VIII.3b): the global rack index
    /// the next `.swi`/`.wav` open must land IN, rather than in the
    /// first blank slot. Set by the detail pane's [LOAD] button and
    /// consumed by `applyOpen` — the `swi_save_idx` rider's twin, one
    /// direction over.
    load_into: ?usize = null,
    /// X.4 — THE PAIRING RIDER. `+ CO-PLAY` sets it before the dialog
    /// opens; `applyOpen` reads it once and clears it. Without it every
    /// open REPLACES, which is the whole point of the block: one
    /// gesture, one meaning, and pairing is a verb you can see.
    add_coplay: bool = false,
    /// ... and WHICH half the pairing brought in, so the inverse verb
    /// can name itself (`DROP SWM` / `DROP IT`). Null in a co-play
    /// session that arrived whole from a `.zon` — there the SID half is
    /// the guest by convention, because the IT player is the clock.
    coplay_guest: ?enum { it, swm } = null,
    module_path: ?[]u8 = null, // owned dupes — dialog paths are transient
    swm_path: ?[]u8 = null,
    proj_path: ?[]u8 = null, // the .zon this session saves to (F10)
    sid_channels: [3]u8 = @splat(255),
    sid_chan_count: usize = 0,
    /// The session's chip — the cockpit MODEL switch edits it, saves
    /// persist it in the .zon. Boot resolves CLI > .zon > 8580.
    sid_model: sid_eng.Model = .mos8580,
    subtune: u8 = 0,
    /// sid_channels came from the duet template (bare launch), not the
    /// user — released when real content replaces the untitled song
    template_rig: bool = false,
    /// unsaved mutations (imports, field edits); the save path clears it
    dirty: bool = false,
    /// unsaved SWM-row edits — the save paths rewrite the .swm file
    swm_dirty: bool = false,
    /// THE SESSION CHORD TABLE (s37 follow-up, m64's catch): the
    /// duet/hybrid's own chords — what a session WITHOUT an .swm
    /// edits, jams, plays through the hybrid, saves in the .zon and
    /// hands the SWM export. With an .swm present the MODULE's table
    /// is the truth and this one is shadowed. The buffer is inline
    /// (the Session is heap-stable for the program's life), so the
    /// jam/hybrid chips' per-frame slice re-read is torn-safe: the
    /// pointer never moves, a torn read is one of two valid lengths
    /// (the swplayer argument). `chords` MUST point into chords_buf
    /// from init on (appMain seeds it; deinitContent re-seeds).
    chords_buf: [swmod.CHORDS_CAP]u8 = @splat(0),
    chords: []u8 = &.{},
    chord_bases: [swmod.MAX_CHORDS]u8 = @splat(0),
    /// THE IMPORT's source module (s45; two kinds since V.3) — somebody
    /// else's `.swm` or `.it`, held open only while the picker stands,
    /// then freed. NOT content: it is never played, never saved, and no
    /// pointer into it ever reaches the audio thread (the audition
    /// copies the instrument and its chord table BY VALUE — swjam's
    /// preview pair — and a sample's PCM into the UI's own preview
    /// slot, which is why the ESC below can free the module outright).
    import_src: ?insimport.Owned = null,
    import_name_buf: [64]u8 = undefined,
    import_name_len: usize = 0,
    /// project author (cockpit-editable; saved into the .zon)
    author_buf: [26]u8 = undefined,
    author_len: usize = 0,
    // the audio graph (visible to the callback via audio.active_*)
    player_inst: ?*pl.Player = null,
    sw_player: ?*swplayer.SwPlayer = null,
    coplay: ?*CoPlay = null,
    /// THE BOUNCE in flight (M18): stepped a few spans per UI frame —
    /// no thread, the frame loop is the engine room. Heap-pinned:
    /// job.spec.path aliases path_buf.
    export_run: ?*ExportRun = null,
    /// THE BOUNCE's resting knobs (I.4d) — ride the .zon, seed the
    /// popup, written back when a bounce STARTS (the settings that
    /// rendered are the ones worth keeping). The chan_hop class:
    /// saved, dirties, no undo scope.
    export_cfg: project.ExportCfg = .{},
    /// M39 THE BLOCK BOUNCE in flight: the scoped job, stepped in the
    /// same frame-loop engine room as export_run (never both — the
    /// popups are mutually modal).
    bounce_run: ?*BounceRun = null,
    /// The block bounce's preview: interleaved-stereo PCM at 48 k —
    /// the i16 face auditions and commits, the f32 twin writes
    /// FLOAT32 wavs. Freed when the popup closes.
    bounce_pcm: []i16 = &.{},
    bounce_f32: []f32 = &.{},
    /// The block bounce's resting knobs — session-remembered (RAM
    /// only; a .zon block is a rider).
    bounce_cfg: BounceCfg = .{},
    /// M40 THE SAMPLE SURGERY's working memory: the pristine + work
    /// copies the popup edits. Mortal (session allocator); freed by
    /// pcmClose and the session-end defer.
    pcm_bufs: ?*PcmBufs = null,
    /// ... and its resting knobs (the bounce_cfg class).
    pcm_cfg: PcmCfg = .{},
    /// THE LIVE RIG: one driver + write sink per active chip (session 17;
    /// was a single ?*HybridSid). Empty = pure IT or an SWM session.
    live: LiveRig = .{},
    /// The project's chip inventory + channel map — the truth the cockpit
    /// edits and buildGraph binds. Saved into the .zon.
    rig: sidrig.Rig = sidrig.Rig.init(),
    /// The pattern editor's channel hop (Ctrl+Left/Right), saved too:
    /// the stride that fits a grid is a fact about that song's layout.
    chan_hop: u8 = project.DEFAULT_CHAN_HOP,
    pat_hop: u8 = 4,
    /// M17 GLANCES: strip mutes over {IT, SID1..4} and the SOLO set
    /// (channels by bit; strips bit 0 = IT, 1..4 = chips). Performance
    /// state — never saved, never dirties, reset when a graph rebuild
    /// replaces the content. publishMixMasks composes them (plus the
    /// saved mutes) into the player's glance mask and the engine's
    /// gate mask. Indices are mixedit's glance numbering: 0 IT-SUM,
    /// 1..4 chips, 5..8 DUST, 9..16 DUSK — index 16 is why the solo
    /// mask is u32.
    strip_mute: [mixedit.N_STRIP_GLANCES]bool = @splat(false),
    solo_chans: u64 = 0,
    solo_strips: u32 = 0,
    /// Per-SID-voice MUTE (bit chip*3+voice) — a SAVED room fact that
    /// rides the `.zon` (M17 amendment, found in I.3b: the `.it`'s
    /// bit 7 on SID-BOUND channels is the pan-disable interchange
    /// convention — the writer sets it for foreign trackers, the
    /// loader strips it — so it cannot double as the user's mute).
    /// Undo scope `.mixer`; dirties like any saved fact.
    sid_mute: u16 = 0,
    /// THE ROOM (M17): the mixer's UI-owned knobs — loaded from the
    /// `.zon`, edited by the mixer, saved back omit-when-virgin. The
    /// audio side (player IT-SUM, engine chips, the master chain)
    /// reads it through `room_gen`, the chan_setup_gen pattern.
    /// The Session must not MOVE once wired (it does not — one local
    /// in main's .run branch, always passed by pointer).
    room: dsp.Room = .{},
    room_gen: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    /// THE AUTOMATION LAYER (M33): the sends the GRID wrote, over the
    /// room's own amounts. The transport is its only writer and it is
    /// never saved — a performance, not a document (see `fx.Auto`).
    auto: fx.Auto = .{},
    master_chain: dsp.MasterChain = .{},
    /// THE SEND FX RACK (M32) — about a megabyte of delay lines and
    /// tank buffers, so it lives on the HEAP and the Session holds the
    /// pointer. Built once with the session (before the device runs —
    /// the active_player rule) and wired to the room like every other
    /// stage; arming a unit only flips a bool the rack reads.
    fx: ?*fx.FxRack = null,
    /// THE RETURN STRIPS' three glances (XI.2), none of them saved
    /// (the strip mutes' rule): which returns are soloed — one bit per
    /// unit, and the group audition is simply all four — which are
    /// muted, and which signal each unit's bar is showing.
    fx_solo: u4 = 0,
    fx_ret_mute: u4 = 0,
    fx_meter_out: [fx.N_UNITS]bool = @splat(true),
    /// the persistent engine (chips outlive content reloads) — the
    /// gate mask lives on it, so the mask composer needs the pointer
    engine_inst: ?*sid_eng.SidEngine = null,
    /// DUST (XIII) — THE PATCH BANK. Thirty-two slots, all of them
    /// existing from the first frame (the slot law), every blank one
    /// the DEFAULT PATCH. The audio thread reads it LIVE through a
    /// pointer, never a copy (THE STALE JAM, s44), which is why it
    /// lives here and not inside the rack.
    dust_bank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch()),
    /// ... and the reSID side: four instances' worth of buffers, so it
    /// lives on the HEAP like the FX rack, and it is only ever built
    /// when a slot is actually armed. BORN UNARMED means born
    /// UNALLOCATED too.
    dust: ?*dustrack.DustRack = null,
    /// XIV — DUSK's K## bank, the same live-read contract as DUST's
    /// bank one field up (THE STALE JAM: the audio thread reads THIS
    /// array through a pointer, never a copy).
    dusk_bank: [duskm.PATCHES]duskm.Patch = @splat(duskm.defaultPatch()),
    /// ... and the frame-memory side, heap-allocated on first arm like
    /// the DUST rack. BORN UNARMED means born UNALLOCATED.
    dusk: ?*duskrack.DuskRack = null,
    /// THE UNDO HISTORY (session 23), one logical stack per TARGET. It
    /// belongs to the session and not to hud.State because it is about
    /// the DOCUMENT, not the view — and because a headless dump builds
    /// its own State. UI-thread only: the audio thread never sees it.
    undo: undo.Store,

    fn hybridOn(self: *const Session) bool {
        return self.live.chips.len > 0;
    }

    /// THE RIG IS THE TRUTH (session 17). sid_channels/sid_chan_count
    /// survive as a read-only VIEW of chip 0 for the things that still
    /// only understand one chip — the SWM export's channel list and the
    /// .it pan-disable — and are refreshed from here so no mutation site
    /// has to keep two representations in step.
    fn setRig(self: *Session, r: sidrig.Rig) void {
        self.rig = r;
        self.sid_channels = @splat(sidrig.UNBOUND);
        self.sid_chan_count = 0;
        for (r.chips) |c| {
            if (c.model == null) continue;
            for (c.chans) |ch| {
                if (ch >= itf.MAX_CHANNELS) continue;
                self.sid_channels[self.sid_chan_count] = ch;
                self.sid_chan_count += 1;
            }
            break; // chip 0 (the first LIVE one) is all this view holds
        }
        if (r.chips[0].model) |m| self.sid_model = @enumFromInt(@intFromEnum(m));
    }

    /// Drop every chip: an .swm open, or an .it that brought its own
    /// channel count. Parked columns keep their bytes as always.
    fn clearRig(self: *Session) void {
        var r = sidrig.Rig.init(); // no chips left, so the cap is the whole grid
        r.it_channels = if (self.module) |m|
            itColsOf(m, r.itCap())
        else
            sidrig.DEFAULT_IT_CHANNELS;
        self.setRig(r);
    }

    /// THE NEW SONG'S OWN WIDTH (IX.0, m64's report: *"it does not
    /// update to what is in the IT, when I open different IT files
    /// after each other"*). The column count is a property of the
    /// FILE, so it has to be re-derived on EVERY `.it` open — it used
    /// to happen only while `template_rig` was still true, which is
    /// the FIRST open of a session and no other. The CHIPS are a
    /// different fact and stay exactly where they are: this only
    /// re-sizes the PCM side, under whatever the live rig leaves free.
    fn adoptItChannels(self: *Session) void {
        const m = self.module orelse return;
        // the PCM columns are the ones BELOW the lowest bound voice —
        // legacyRig's own rule, because a free-form rig sits mid-grid
        var limit: usize = itColsOf(m, self.rig.itCap());
        for (self.rig.chips) |c| {
            if (c.model == null) continue;
            for (c.chans) |ch| {
                if (ch < sidrig.MAX_CHANNELS) limit = @min(limit, @as(usize, ch));
            }
        }
        var r = self.rig;
        r.setItChannels(@intCast(@max(@as(usize, 1), limit))) catch return;
        self.setRig(r);
    }

    fn setAuthor(self: *Session, s: []const u8) void {
        self.author_len = @min(s.len, self.author_buf.len);
        @memcpy(self.author_buf[0..self.author_len], s[0..self.author_len]);
    }

    fn deinitContent(self: *Session, allocator: std.mem.Allocator) void {
        // A file operation does not EDIT the document, it replaces it —
        // so every scope goes with it. (The store stays usable: the
        // next document starts a fresh history.)
        self.undo.clearAll();
        // the session chord table starts over (and keeps pointing at
        // its own buffer — the audio-side re-read depends on it)
        self.chords = self.chords_buf[0..0];
        self.chord_bases = @splat(0);
        if (self.module) |m| m.deinit();
        self.module = null;
        if (self.sw_module) |m| m.deinit();
        self.sw_module = null;
        self.swi_pool.deinit(allocator);
        self.swi_pool = .{};
        if (self.proj) |*p| p.deinit();
        self.proj = null;
        if (self.module_path) |p| allocator.free(p);
        self.module_path = null;
        if (self.swm_path) |p| allocator.free(p);
        self.swm_path = null;
        if (self.proj_path) |p| allocator.free(p);
        self.proj_path = null;
        // the picker cannot be open across a content swap (it is modal),
        // but a borrowed module must never outlive the session either
        if (self.import_src) |m| m.deinit();
        self.import_src = null;
        self.import_name_len = 0;
    }

    fn importName(self: *const Session) []const u8 {
        return self.import_name_buf[0..self.import_name_len];
    }
};

fn loadItFile(allocator: std.mem.Allocator, path: []const u8) !*itf.Module {
    const bytes = try std.fs.cwd().readFileAlloc(allocator, path, 256 << 20);
    defer allocator.free(bytes);
    return try itl.load(allocator, bytes);
}

fn loadSwmFile(allocator: std.mem.Allocator, path: []const u8) !*swmod.SwModule {
    const bytes = try std.fs.cwd().readFileAlloc(allocator, path, 256 << 20);
    defer allocator.free(bytes);
    return try swmod.load(allocator, bytes);
}

/// A hybrid .it on disk carries its SID columns pan-DISABLED (bit 7)
/// so foreign trackers play silence there instead of garbage. Our own
/// player honors that bit as a mute — clear it for the bound channels
/// whenever a project declares them. Call BEFORE Player.init.
fn clearSidPanMute(mod: *itf.Module, chans: []const u8) void {
    for (chans) |ch| {
        if (ch < itf.MAX_CHANNELS) mod.chan_pan[ch] &= 0x7f;
    }
}

/// Import .wav files as new sample slots (P##) — launch-time module
/// surgery, so call before the audio graph exists.
fn importWavs(allocator: std.mem.Allocator, mod: *itf.Module, paths: []const []const u8) !void {
    for (paths) |p| {
        const bytes = try std.fs.cwd().readFileAlloc(allocator, p, 256 << 20);
        defer allocator.free(bytes);
        var pcm = try wav.read(allocator, bytes);
        defer pcm.deinit(allocator);
        const base = std.fs.path.basename(p);
        const stem = base[0 .. base.len - 4];
        _ = try mod.appendSample(stem, base, pcm.rate, pcm.channels, pcm.frames);
    }
}

/// Build the audio graph from the session content — the one recipe boot
/// and every dialog open share: IT player, SWM player, co-play/hybrid
/// wiring, jam pool, rig mode + engine lanes, audio.active_* hookup.
fn buildGraph(
    allocator: std.mem.Allocator,
    sess: *Session,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
) !void {
    if (sess.module) |m| {
        const p = try allocator.create(pl.Player);
        p.* = pl.Player.init(m, SAMPLE_RATE);
        p.loop_song = true;
        p.wireRoom(&sess.room, &sess.room_gen); // M17: before the device
        p.wireAuto(&sess.auto); // M33: ... and where the grid's sends land
        sess.player_inst = p;
        audio.active_player = p;
    }
    // THE JAM READS THE LIVE ARRAYS, both of them (s44): the loose pool
    // (S##) and the module's own bank (W##), in the rack's order. They
    // used to arrive concatenated into one allocation copied here, and
    // that copy is exactly how far behind the jam fell — an edit to a
    // W## was audible from the song on its next note and never from the
    // keyboard, in every session shape that carries an .swm.
    rig.jam.pool = sess.swi_pool.insts;
    rig.jam.bank = if (sess.sw_module) |sm| sm.instruments else &.{};
    // the jam auditions the ACTIVE chord table (s37): the module's when
    // an .swm is present, else the session's own — so "nudge a chord,
    // hit a key, HEAR it" works in every session shape
    if (sess.sw_module) |sm| {
        rig.jam.chords_src = &sm.chords;
        rig.jam.chord_bases_src = &sm.chord_bases;
    } else {
        rig.jam.chords_src = &sess.chords;
        rig.jam.chord_bases_src = &sess.chord_bases;
    }
    if (sess.sw_module) |sm| {
        const p = try allocator.create(swplayer.SwPlayer);
        p.* = swplayer.SwPlayer.init(sm, sess.subtune);
        sess.sw_player = p;
        if (sess.module == null) rig.song = p; // lane-driven .song mode
        // a .sws/.swt/.swq needs its OTHER chips: boot only ever made
        // one, and chip 2's writes would land on a null slot in silence
        if (sid_ok and sm.chips() > 1)
            addSwmSids(engine, sm, sess.sid_model, &sess.rig) catch {};
    }
    // M7 hybrid: the IT player clocks the SID from its tick spans.
    //
    // THE ARMED CHIP IS THE WHOLE TEST (s58). It used to want a
    // NON-EMPTY POOL as well, and that was a leftover from before the
    // slot law: the pool is an ADDRESS SPACE now (36 slots from the
    // first frame), and an instrument appears in it by an in-place
    // EDIT that no graph rebuild follows. So a fresh duet — chip armed,
    // every slot blank — wired no SID at all, and the S## the user then
    // authored in S01 was audible from the JAM (which reads the live
    // array) and silent from the GRID forever after, because nothing
    // ever went back and wired it. `wireHybrid` takes the whole address
    // space, so wiring it EMPTY costs nothing and every slot filled
    // later is live the moment it is filled.
    if (sess.module != null and sess.sid_chan_count > 0 and sid_ok) {
        try wireHybrid(
            allocator,
            sess.player_inst.?,
            &sess.live,
            engine,
            sess.swi_pool.insts,
            &sess.rig,
            sess.sid_mute,
            &sess.chords,
            &sess.chord_bases,
        );
        rig.it_playing = &sess.player_inst.?.playing;
        rig.setMode(.hybrid);
        engine.enabled.store(true, .release);
    }
    if (sid_ok) {
        engine.setLane(0, 50.0); // jam lane
        if (sess.sw_player) |sp| {
            if (sess.module != null) {
                // M8 co-playback: NO song lane — the IT player fires the
                // SWM calls from its tick spans and renders the engine
                const cp = try allocator.create(CoPlay);
                cp.* = .{ .sw = sp, .engine = engine };
                sess.coplay = cp;
                wireCoPlay(sess.player_inst.?, cp, sess.sw_module.?.header.fspeed);
                rig.it_playing = &sess.player_inst.?.playing;
                rig.setMode(.hybrid);
            } else {
                engine.setLane(
                    swrig.LANE_SONG,
                    50.0 * @as(f64, @floatFromInt(sess.sw_module.?.header.fspeed)),
                );
                rig.setMode(.song);
            }
            engine.enabled.store(true, .release);
        }
        // the boot page is the pattern editor, and JAM mode lives there
        // too — a loose-pool session gets its jam lane warm right away
        // (pageTransitions keeps it in sync on later page moves)
        if (rig.getMode() == .off and rig.jam.count() > 0) {
            rig.setMode(.jam);
            engine.enabled.store(true, .release);
        }
        engine.frame_ctx = rig;
        engine.frame_fn = swrig.SidRig.frameFn;
        // hybrid/co-play: the player renders the engine inside its spans
        audio.active_sid = if (sess.hybridOn() or sess.coplay != null) null else engine;
    }
    // XIII — DUST: one reSID instance per ARMED slot, built HERE (the
    // device is stopped through this cycle; reSID's FIR setup
    // allocates). Nothing is created for a session that arms nothing,
    // which is the born-unarmed law made structural rather than
    // promised.
    try wireDust(allocator, sess);
    // XIV — DUSK: the wavetable synth's slots, the same cycle. The
    // frame memory (mips-to-be) is rebuilt here too, because this is
    // the one place the audio thread is guaranteed not to be reading.
    try wireDusk(allocator, sess);
    // M17: the whole audio graph joins the room — the engine's chip
    // faders and the MASTER chain read the same Room the player does,
    // and the callback runs the chain after both renderers.
    engine.wireRoom(&sess.room, &sess.room_gen);
    engine.wireAuto(&sess.auto);
    sess.master_chain.wire(&sess.room, &sess.room_gen, SAMPLE_RATE);
    audio.active_master = &sess.master_chain;
    // M32: ... and the SEND FX rack, between the two. It is built ONCE
    // per session (a megabyte of delay lines is not worth rebuilding
    // for a file open) and re-wired here, because the PLAYER changes
    // with the graph and the delay counts its rows off that player's
    // clock. Out of memory is not fatal: no rack means no sends, and
    // the room's units simply never sound.
    if (sess.fx == null) {
        if (allocator.create(fx.FxRack)) |rack| {
            rack.* = .{};
            sess.fx = rack;
        } else |_| {}
    }
    if (sess.fx) |rack| {
        rack.wire(&sess.room, &sess.room_gen, SAMPLE_RATE);
        rack.clock = if (sess.player_inst) |p| &p.snapshot else null;
        rack.solo.store(sess.fx_solo, .monotonic);
        rack.mute.store(sess.fx_ret_mute, .monotonic);
        if (sess.player_inst) |p| p.wireFx(rack);
        audio.active_fx = rack;
    }
    // THE GLANCES SURVIVE A REBUILD (s105). Most rebuilds are
    // device-stopped cycles over the SAME content — a pattern length,
    // a .swi load, a sample import, a bounce commit, an undo replay —
    // and this tail used to zero the user's live solo on every one of
    // them (s104's synth-solo hole: SOLO still on the glass, the IT
    // kick back in the room). Only the roads that REPLACE the content
    // clear them, via clearGlances, because a glance aims at THIS
    // song's channels. publishMixMasks below is what re-arms the
    // fresh player/engine/racks — a newborn Player reads glance_mute
    // as 0 until it lands.
    sess.engine_inst = engine;
    publishMixMasks(sess);
}

/// The content-replacing roads' own step (open / new session / guest
/// drop): a glance — solo or strip mute — aims at THIS song's
/// channels, so replacing the song clears it. Editing roads never
/// call this; their device-stopped rebuilds keep the live solo (s105,
/// the synth-solo hole). Callers sync the mirrors in their own tails.
fn clearGlances(sess: *Session) void {
    sess.strip_mute = @splat(false);
    sess.solo_chans = 0;
    sess.solo_strips = 0;
}

/// XIII — ARM THE DUST SLOTS the rig asks for, and park the rest. Runs
/// inside the device-stopped cycle (buildGraph's own), which is the one
/// place a reSID instance may be constructed or destroyed.
///
/// The rack is allocated on FIRST ARM and kept for the session (the
/// FxRack's rule: a megabyte of chip state is not worth rebuilding for
/// a file open), so a session that never arms a slot never allocates
/// one. Out of memory is not fatal: no rack means no DUST, and the SYN
/// columns simply stay silent.
/// XIII.b — TAKE A PROJECT'S PATCH BANK. An absent bank (`&.{}`, which
/// is every file written before the tables existed and every one whose
/// patches were all left blank) means 32 DEFAULT patches — exactly what
/// a fresh session is born with, so absence is honoured by copying
/// nothing over and NOT by clearing what is there... except that a file
/// open replaces the session, so the reset is explicit here rather than
/// implied. Never a pointer: the audio thread reads `sess.dust_bank`
/// live, and a project's arena dies with the project (THE STALE JAM).
fn adoptDustBank(sess: *Session, bank: []const dustm.Patch) void {
    sess.dust_bank = @splat(dustm.defaultPatch());
    for (bank, 0..) |p, i| {
        if (i >= dustm.PATCHES) break;
        sess.dust_bank[i] = p;
    }
}

/// XIV — TAKE A PROJECT'S K## BANK (adoptDustBank's contract, one bank
/// over: absence = 32 default patches, never a pointer into the arena).
fn adoptDuskBank(sess: *Session, bank: []const duskm.Patch) void {
    sess.dusk_bank = @splat(duskm.defaultPatch());
    for (bank, 0..) |p, i| {
        if (i >= duskm.PATCHES) break;
        sess.dusk_bank[i] = p;
    }
}

/// XIV — ARM THE DUSK SLOTS the rig asks for, park the rest, and
/// REBUILD THE FRAME MEMORY. Runs inside the device-stopped cycle —
/// `buildSets` allocates and swaps the descriptors sounding notes read,
/// neither of which the audio thread may witness. The rack is allocated
/// on first arm and kept for the session (the DUST rack's rule).
fn wireDusk(allocator: std.mem.Allocator, sess: *Session) !void {
    const want = sess.rig.duskCount() > 0;
    if (want and sess.dusk == null) {
        const r = allocator.create(duskrack.DuskRack) catch return;
        r.* = duskrack.DuskRack.init(SAMPLE_RATE, allocator);
        sess.dusk = r;
    }
    const rack = sess.dusk orelse return;
    // XIV.b+ — the console: its knobs travel by generation, wired once
    // and never again (wireDust's contract, one bank over); the mask
    // composer publishes the strip glances over it.
    rack.wireRoom(&sess.room, &sess.room_gen);
    rack.wireAuto(&sess.auto); // XIV.f: ... and the grid's own sends
    // the frames: every K## resolved against the LIVE sample bank, on
    // the one road where the swap is safe. A session with no module
    // still gets the built-in table (sample $00 needs no bank).
    rack.buildSets(
        &sess.dusk_bank,
        if (sess.module) |m| m.samples else &.{},
    );
    for (0..sidrig.MAX_DUSK) |s| {
        if (sess.rig.dusk[s].on) {
            rack.arm(s, &sess.dusk_bank, sess.rig.dusk[s].patch) catch rack.park(s);
        } else rack.park(s);
    }
    rack.enabled.store(rack.anyOn(), .release);
    // the player points at the pure slots and renders the rack inside
    // its own spans (dust's contract, one synth over)
    if (sess.player_inst) |p| {
        for (0..sidrig.MAX_DUSK) |s|
            p.dusk[s] = if (rack.on[s]) &rack.slots[s] else null;
        p.dusk_mask = sess.rig.duskMask();
        if (rack.anyOn()) {
            p.dusk_render_fn = duskrack.DuskRack.renderFn;
            p.dusk_render_ctx = rack;
        } else {
            p.dusk_render_fn = null;
        }
    }
}

fn wireDust(allocator: std.mem.Allocator, sess: *Session) !void {
    const want = sess.rig.dustCount() > 0;
    if (want and sess.dust == null) {
        const r = allocator.create(dustrack.DustRack) catch return;
        r.* = dustrack.DustRack.init(SAMPLE_RATE);
        sess.dust = r;
    }
    const rack = sess.dust orelse return;
    // XIII.b+ — the console: its knobs travel by generation, so this is
    // wired once and never again (the SidEngine's own contract), and the
    // mask composer publishes the strip glances over it.
    rack.wireRoom(&sess.room, &sess.room_gen);
    rack.wireAuto(&sess.auto); // XIII.e: ... and the grid's own sends
    for (0..sidrig.MAX_DUST) |s| {
        if (sess.rig.dust[s].on) {
            rack.arm(
                s,
                &sess.dust_bank,
                sess.rig.dust[s].patch,
                sess.rig.quality,
            ) catch rack.park(s);
        } else rack.park(s);
    }
    rack.enabled.store(rack.anyOn(), .release);
    // the PLAYER points at the pure slots (it never learns what reSID
    // is) and renders the rack inside its own spans
    if (sess.player_inst) |p| {
        for (0..sidrig.MAX_DUST) |s|
            p.dust[s] = if (rack.on[s]) &rack.slots[s] else null;
        p.dust_mask = sess.rig.dustMask();
        if (rack.anyOn()) {
            p.dust_render_fn = dustrack.DustRack.renderFn;
            p.dust_render_ctx = rack;
        } else {
            p.dust_render_fn = null;
        }
    }
}

/// Undo buildGraph: unhook the callback, silence the SID, free the
/// players. Call ONLY with the audio device stopped. Content stays.
fn teardownGraph(
    allocator: std.mem.Allocator,
    sess: *Session,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
) void {
    audio.active_player = null;
    audio.active_sid = null;
    audio.active_master = null;
    audio.active_fx = null;
    // the rack's CLOCK points into the player that is about to be
    // freed — the tail can keep ringing, the pointer may not dangle
    if (sess.fx) |rack| rack.clock = null;
    rig.jam.pushAllOff();
    // THE JAM SURVIVES THE CYCLE — it is the one runtime the rebuild
    // does not destroy, and its VOICES hold `*const SwInstrument`
    // captured at note-on. The pool array is about to be freed or
    // realloc'd (delete, NEW, ^D, load), so a ringing voice would
    // render its tail through freed memory on the audio thread (the
    // s36 segfault: SwJam.frame under SidEngine.render). The hard
    // reset runs FIRST thing in the next frame, before any voice
    // renders — the same request the jam-mode exit uses.
    rig.jam.reset_request.store(true, .release);
    rig.song = null;
    rig.it_playing = null;
    rig.jam.pool = &.{};
    rig.jam.bank = &.{}; // the module may die with this cycle too
    // the chord srcs may point into a module about to die — the device
    // is stopped through the cycle, but a nulled pointer cannot dangle
    rig.jam.chords_src = null;
    rig.jam.chord_bases_src = null;
    rig.setMode(.off); // the boot default; build/pageTransitions re-raise
    // XIII: the DUST slots go silent with everything else. The rack
    // SURVIVES the cycle (it is the session's, like the FX rack) but
    // its instances are re-armed by the next `wireDust`, and nothing
    // may render between the two.
    if (sess.dust) |d| {
        d.enabled.store(false, .release);
        d.resetAll();
    }
    // XIV: DUSK's pools go silent the same way; the rack survives, the
    // next wireDusk re-arms and rebuilds the frames.
    if (sess.dusk) |d| {
        d.enabled.store(false, .release);
        d.resetAll();
    }
    if (sid_ok) engine.resetAll(); // no held gates survive into the next song
    engine.enabled.store(false, .release);
    if (sess.coplay) |cp| allocator.destroy(cp);
    sess.coplay = null;
    sess.live.deinit(allocator);
    // Chips 2-4 exist only while a rig asks for them — drop them so a
    // one-chip song doesn't keep paying reSID for three silent ones.
    // SID 0 is the engine's permanent chip (the jam lane plays through
    // it before any graph exists), so it stays.
    if (sid_ok) for (1..sidrig.MAX_SIDS) |i| engine.clearSid(i);
    if (sess.sw_player) |p| allocator.destroy(p);
    sess.sw_player = null;
    if (sess.player_inst) |p| allocator.destroy(p);
    sess.player_inst = null;
}

/// Point hud.State at the (re)loaded session content and reset the
/// per-song UI state. Boot and every dialog open go through here.
fn modelName(m: sid_eng.Model) []const u8 {
    return if (m == .mos6581) "6581" else "8580";
}

fn syncStateContent(
    st: *hud.State,
    sess: *Session,
    rig: *const swrig.SidRig,
    sid_ok: bool,
) void {
    st.module = sess.module;
    st.swm = sess.sw_module;
    st.module_path = sess.module_path;
    st.swm_path = sess.swm_path;
    st.project = if (sess.proj) |*p| p else null;
    st.sid_pool = sess.swi_pool.insts;
    st.sid_files = sess.swi_pool.names;
    st.swi_dirty = sess.swi_pool.dirty;
    // THE MIXER's mirrors (M17) — the meters ride the frame loop
    mixMirror(st, sess);
    st.mix_sid_mute = sess.sid_mute;
    st.mix_strip_mute = sess.strip_mute;
    st.mix_solo_chans = sess.solo_chans;
    st.mix_solo_strips = sess.solo_strips;
    publishFxGlances(sess, st); // the return strips' glances (XI.2)
    for (0..sidrig.MAX_SIDS) |mci| st.mix_chip_pan[mci] = sess.rig.chips[mci].pan;
    // reserved SID columns show even before instruments arrive (the
    // duet template) — the grid advertises the rig, hybrid wires up
    // when the pool is non-empty
    syncRigToState(st, sess);
    // co-play sessions land on the UNITY grid (m64: a duet greets you
    // as ONE grid); anything else collapses to IT. 'v'/F2 still cycle.
    st.grid = if (sess.sw_module != null and sess.module != null) .unity else .it;
    // the cockpit's form follows the session kind: SWM-only sessions
    // get the buttons-only table (no IT fields to edit)
    st.proj_form = .{ .widgets = if (sess.module == null and sess.sw_module != null)
        &projview.FORM_WIDGETS_SWM
    else
        &projview.FORM_WIDGETS };
    st.pattern_idx = 0;
    st.cursor_row = 0;
    st.cursor_chan = 0;
    st.cursor_field = 0;
    st.edit_mode = true; // EDIT-first (m64)
    st.ed = .{};
    st.last_pcm_sel = null; // rack indices die with the old rack
    st.last_sid_sel = null;
    st.last_swm_sel = null;
    st.chan_scroll = 0;
    st.song = .{};
    // THE SELECTOR IS WHERE PLAYBACK STARTS (s77), so it opens on the
    // subtune the session will play — `--subtune 2` used to start the
    // transport on 2 while the matrix drew 1. Every load road resets
    // `sess.subtune` to 0 first, so a fresh file still opens on its own.
    st.sub_view = sess.subtune;
    st.swm_subtune = sess.subtune;
    st.swm_sub_pub = 0; // the fresh player has published nothing yet
    st.seq_pos = 0;
    st.seq_track = 0;
    st.seq_scroll = 0;
    st.seq_on_subtune = false;
    st.seq_sub_stop = .pick;
    st.seq_on_tempo = false;
    st.swm_ptns = @splat(0);
    st.swm_rows = @splat(0);
    if (st.swmView()) |sm| initSwmView(st, sm) else if (sess.sw_module) |sm| initSwmPtns(st, sm);
    st.jam_ready = sid_ok and rig.jam.count() > 0;
    st.sid_model_name = modelName(sess.sid_model);
    st.chords_view = activeChords(sess);
    st.chord_ed = .{};
    st.tempo_ed = .{};
    st.tempo_view = if (sess.sw_module) |sm| sm.tempo_table else &.{};
    st.tempo_pair_view = pairOf(sess, st);
    st.chan_hop = sess.chan_hop; // the project's own pattern-grid stride
    st.pat_hop = sess.pat_hop;
    st.author = sess.author_buf[0..sess.author_len];
    st.dirty = sessionDirty(sess);
    st.proj_form.editing = false;
    st.confirm_new_until = 0;
    st.confirm_quit_until = 0;
    st.ins_focus = .rack; // a content swap always hands the rack back
    st.swi_ed = .{};
    st.ins_sel = st.sidBase();
    if (st.ins_sel >= st.insCount()) st.ins_sel = 0;
    st.ins_scroll = 0;
    st.noteInsSelection(); // seed the per-kind LAST memory (dumps too)
    syncPattern(st);
}

// ------------------------------------------------------------ audition

/// SPACE in the file dialog: HEAR the highlighted file without loading
/// it. Both kinds ride the jam engines that already exist — a .wav goes
/// through the player's preview sample slots, a .swi through the jam
/// lane's preview instrument — so an audition is a normal jam note on a
/// fixed slot the UI fills. Nothing is allocated, resized or freed
/// underneath the audio thread; the note releases itself (jam_hold),
/// and the pitch is C at the shared jam octave: exactly what pressing
/// 'z' would play with that file selected.
const AUDITION_HOLD: u64 = 60; // frames the gate stays down (~1 s)
const AUDITION_MAX_SECS: usize = 30; // preview head of a long .wav
const AUDITION_WAIT: u32 = 30; // frames spent waiting for a free slot

const Audition = struct {
    /// UI-owned PCM behind Player.preview_smp[i], freed only while the
    /// player reports slot i unreferenced
    bufs: [pl.N_PREVIEW]?[]i16 = @splat(null),
    slot: usize = 0, // the slot the last .wav audition took
    sw_note: u8 = 0, // sounding audition note (released on close)
    // a .wav that found every slot busy: retried for a few frames while
    // the cut fades the previous audition out
    pending: bool = false,
    waited: u32 = 0,
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    /// the audition raised the SID jam lane on a page that does not own
    /// one (viz, project, song): frame deadline to hand it back, so the
    /// release tail rings out first. 0 = nothing to hand back.
    lane_off_at: u64 = 0,

    fn path(self: *const Audition) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    fn deinit(self: *Audition, allocator: std.mem.Allocator) void {
        for (&self.bufs) |*b| {
            if (b.*) |data| allocator.free(data);
            b.* = null;
        }
    }
};

/// Would a SID jam note be heard right now? In song/hybrid sessions the
/// transport owns the three voices while it plays (swrig discards jam
/// events there) — say so instead of playing nothing.
fn sidJamMuted(rig: *const swrig.SidRig) bool {
    return switch (rig.getMode()) {
        .song => if (rig.song) |p| p.playing.load(.acquire) else false,
        .hybrid => if (rig.it_playing) |a| a.load(.acquire) else false,
        else => false,
    };
}

/// A new audition target: remember it, then try to play it now.
fn auditionRequest(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    aud: *Audition,
    jam_hold: *[96]u64,
    path: []const u8,
) void {
    aud.path_len = @min(path.len, aud.path_buf.len);
    @memcpy(aud.path_buf[0..aud.path_len], path[0..aud.path_len]);
    aud.pending = false;
    aud.waited = 0;
    auditionTry(allocator, sess, st, engine, rig, sid_ok, aud, jam_hold);
}

/// Play a SID instrument through the JAM lane's preview slot. The file
/// dialog's SPACE (a `.swi` lying on disk) and THE IMPORT picker's
/// (an instrument inside somebody else's module) are the same gesture
/// with two sources, so they are one function — and the preview slot
/// is BY VALUE either way, which is why the picker can free its module
/// the moment ESC closes it.
fn auditionSwPreview(
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    aud: *Audition,
    jam_hold: *[96]u64,
    inst: *const swinst.SwInstrument,
    label: []const u8,
) void {
    var buf: [128]u8 = undefined;
    const it_note = patedit.pianoNote(st.jam_octave, 0); // C at the jam octave
    const swn = swhy.mapNote(it_note);
    var nb: [3]u8 = undefined;
    const note_name = itf.noteText(it_note, &nb);
    // a silent session has no jam lane running yet — raise it exactly
    // like a page move into the instruments screen does (the dialog
    // opens over ANY page, and pageTransitions turned the lane off
    // when the user left the pattern/instruments pages)
    if (rig.getMode() == .off) {
        rig.jam.reset_request.store(true, .release);
        rig.setMode(.jam);
        engine.enabled.store(true, .release);
    }
    aud.lane_off_at = 0; // whatever we owe, this audition renews it
    // fill BEFORE queueing: the ring's release/acquire pair publishes
    // the instrument bytes along with the note
    rig.jam.preview = inst.*;
    rig.jam.pushPreviewOn(swn);
    aud.sw_note = swn;
    jam_hold[swn] = st.frame_no + AUDITION_HOLD;
    st.setStatus(std.fmt.bufPrint(&buf, "PLAY {s}  {s}", .{ label, note_name }) catch "PLAY");
}

fn auditionTry(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    aud: *Audition,
    jam_hold: *[96]u64,
) void {
    var buf: [128]u8 = undefined;
    const path = aud.path();
    const base = std.fs.path.basename(path);

    if (std.ascii.endsWithIgnoreCase(path, ".swi")) {
        if (!sid_ok) {
            st.setStatus("AUDITION: no SID engine");
            return;
        }
        if (sidJamMuted(rig)) {
            st.setStatus("AUDITION: stop playback first - the song is using every SID voice");
            return;
        }
        const bytes = std.fs.cwd().readFileAlloc(allocator, path, 4096) catch |err| {
            st.setStatus(std.fmt.bufPrint(&buf, "AUDITION FAILED: {s} ({})", .{ base, err }) catch "AUDITION FAILED");
            return;
        };
        defer allocator.free(bytes);
        const inst = swinst.parseSwiFile(bytes) catch |err| {
            st.setStatus(std.fmt.bufPrint(&buf, "AUDITION FAILED: {s} ({})", .{ base, err }) catch "AUDITION FAILED");
            return;
        };
        auditionSwPreview(st, engine, rig, aud, jam_hold, &inst, base);
        return;
    }

    if (!std.ascii.endsWithIgnoreCase(path, ".wav")) {
        st.setStatus("SPACE auditions .wav and .swi (ENTER opens)");
        return;
    }

    const p = sess.player_inst orelse {
        st.setStatus("AUDITION: no IT song to play samples (SWM-only session)");
        return;
    };
    const slot = auditionPcmSlot(p, aud) orelse {
        if (aud.waited >= AUDITION_WAIT) {
            aud.pending = false;
            st.setStatus("AUDITION: preview voices busy");
            return;
        }
        aud.pending = true; // the cut frees it within a couple of ticks
        aud.waited += 1;
        return;
    };
    aud.pending = false;

    const bytes = std.fs.cwd().readFileAlloc(allocator, path, 256 << 20) catch |err| {
        st.setStatus(std.fmt.bufPrint(&buf, "AUDITION FAILED: {s} ({})", .{ base, err }) catch "AUDITION FAILED");
        return;
    };
    defer allocator.free(bytes);
    const pcm = wav.read(allocator, bytes) catch |err| {
        st.setStatus(std.fmt.bufPrint(&buf, "AUDITION FAILED: {s} ({})", .{ base, err }) catch "AUDITION FAILED");
        return;
    };
    // long files audition their head — the slot stays bounded
    var data = pcm.frames;
    const cap = @as(usize, pcm.rate) * AUDITION_MAX_SECS * pcm.channels;
    if (data.len > cap) data = allocator.realloc(data, cap) catch data[0..cap];

    auditionPcmPlay(allocator, st, aud, jam_hold, p, slot, data, pcm.rate, pcm.channels, base, patedit.pianoNote(st.jam_octave, 0), false, null);
}

/// The preview slot handshake every PCM audition shares: stop whatever
/// is sounding (brisk fade, never a hard cut), then take a slot the
/// audio thread is provably done with — never the one we used last,
/// whose note-on may still be in the ring. Null = they are all busy;
/// the cut frees one within a couple of ticks, and what the caller does
/// with that is its own business (the dialog retries from its path, the
/// picker just says so — its SPACE is one keypress away).
fn auditionPcmSlot(p: *pl.Player, aud: *Audition) ?usize {
    p.jamPush(false, pl.JAM_CUT_PREVIEW, 0);
    const slot = (aud.slot + 1) % pl.N_PREVIEW;
    if (p.previewBusy() & (@as(u8, 1) << @intCast(slot)) != 0) return null;
    return slot;
}

/// The loop half of a preview Sample — auditionPcmPlay's optional
/// rider (M40: the surgery passes its WORKING windows so a cropped
/// loop cycles under SPACE; the dialogs pass null and stay one-shots).
const AuditionLoop = struct {
    loop: bool = false,
    pingpong: bool = false,
    begin: u32 = 0,
    end: u32 = 0,
    sustain: bool = false,
    pingpong_sus: bool = false,
    sus_begin: u32 = 0,
    sus_end: u32 = 0,
};

/// Arm a preview slot with UI-OWNED PCM and play it at the jam octave's
/// C. `data` is TRANSFERRED to the Audition: it is freed with the slot
/// it replaces, and only ever while the player reports that slot
/// unreferenced — which is what lets THE IMPORT's picker free its whole
/// source module the moment ESC closes it.
fn auditionPcmPlay(
    allocator: std.mem.Allocator,
    st: *hud.State,
    aud: *Audition,
    jam_hold: *[96]u64,
    p: *pl.Player,
    slot: usize,
    data: []i16,
    rate: u32,
    channels: u8,
    label: []const u8,
    /// the note the preview plays at: the dialogs pass the jam
    /// octave's C ("what pressing z would play"); the block bounce
    /// passes C-5, the c5speed identity, so the preview runs 1:1
    it_note: u8,
    /// unity gain (s104): true ONLY for the bounce — its buffer is an
    /// already-mixed render, and the voice chain scaling it a second
    /// time made the preview ~-20 dB quieter than F5 at MV 48. The
    /// dialogs stay false: a FILE auditions as an instrument would.
    unity: bool,
    /// loop windows for the preview Sample (M40). They must ride THIS
    /// struct write — the jam ring's release/acquire fence is what
    /// makes the audio thread see a whole Sample, so a post-call poke
    /// of the loop fields would race it.
    loop: ?AuditionLoop,
) void {
    var buf: [128]u8 = undefined;
    const swn = swhy.mapNote(it_note);
    var nb: [3]u8 = undefined;
    const note_name = itf.noteText(it_note, &nb);

    if (aud.bufs[slot]) |old| allocator.free(old); // unreferenced: busy said so
    aud.bufs[slot] = data;
    p.preview_unity[slot] = unity; // same safety window as the header below
    const lp = loop orelse AuditionLoop{};
    p.preview_smp[slot] = .{
        .name = "",
        .filename = "",
        .flags = .{
            .has_data = true,
            .bits16 = true,
            .stereo = channels == 2,
            .loop = lp.loop,
            .pingpong = lp.pingpong,
            .sustain = lp.sustain,
            .pingpong_sus = lp.pingpong_sus,
        },
        .length = @intCast(data.len / channels),
        .c5speed = rate,
        .channels = channels,
        .data = data,
        .loop_begin = lp.begin,
        .loop_end = lp.end,
        .sus_begin = lp.sus_begin,
        .sus_end = lp.sus_end,
    };
    p.jamPush(true, it_note, pl.JAM_RAW_SAMPLE | (pl.JAM_PREVIEW_BASE + @as(u8, @intCast(slot))));
    aud.slot = slot;
    aud.sw_note = swn;
    jam_hold[swn] = st.frame_no + AUDITION_HOLD;
    st.setStatus(std.fmt.bufPrint(&buf, "PLAY {s}  {s}", .{ label, note_name }) catch "PLAY");
}

/// SPACE on a sample inside THE IMPORT's picker (V.3). The PCM is
/// COPIED into the preview slot rather than pointed at: the module it
/// lives in is freed by ESC, and the audio thread must not be reading
/// it then (GOTCHAS — a copy is right when the SOURCE is mortal).
fn auditionPcmPreview(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    aud: *Audition,
    jam_hold: *[96]u64,
    smp: *const itf.Sample,
    label: []const u8,
) void {
    const p = sess.player_inst orelse {
        st.setStatus("AUDITION: no IT song to play samples (SWM-only session)");
        return;
    };
    const slot = auditionPcmSlot(p, aud) orelse {
        st.setStatus("AUDITION: preview voices busy - try again");
        return;
    };
    // a long sample auditions its head, exactly like a long .wav
    const cap = @as(usize, smp.c5speed) * AUDITION_MAX_SECS * smp.channels;
    const src = if (smp.data.len > cap) smp.data[0..cap] else smp.data;
    const data = allocator.dupe(i16, src) catch {
        st.setStatus("AUDITION: out of memory");
        return;
    };
    auditionPcmPlay(allocator, st, aud, jam_hold, p, slot, data, smp.c5speed, smp.channels, label, patedit.pianoNote(st.jam_octave, 0), false, null);
}

/// Leaving the dialog releases the audition's gate — a SID pad would
/// otherwise sustain forever; PCM one-shots ring out as they are.
fn auditionRelease(sess: *Session, st: *const hud.State, rig: *swrig.SidRig, aud: *Audition, jam_hold: *[96]u64) void {
    aud.pending = false;
    if (aud.sw_note == 0) return;
    rig.jam.pushNoteOff(aud.sw_note);
    if (sess.player_inst) |p| p.jamPush(false, itJamNote(aud.sw_note), 0);
    jam_hold[aud.sw_note] = 0;
    aud.sw_note = 0;
    // hand the jam lane back after the release tail (see lane_off_at);
    // pages that own a lane keep theirs
    if (rig.getMode() == .jam) aud.lane_off_at = st.frame_no + 120;
}

/// The deferred half of the above: the lane goes quiet once the tail is
/// gone — unless a jam page has since claimed it, or a song owns it.
fn auditionLanePump(st: *const hud.State, engine: *sid_eng.SidEngine, rig: *swrig.SidRig, aud: *Audition) void {
    if (aud.lane_off_at == 0 or st.frame_no < aud.lane_off_at) return;
    aud.lane_off_at = 0;
    if (st.page() == .pattern or st.page() == .instruments) return; // the page owns it
    if (rig.getMode() != .jam) return; // a song took over
    rig.jam.pushAllOff();
    rig.setMode(.off);
    engine.enabled.store(false, .release);
}

// ------------------------------------------------------------ THE IMPORT

/// Open somebody else's module as a list of parts (s45; two kinds since
/// V.3). The module is READ FOR PARTS: it never becomes the session, it
/// is never played by the transport, and the only thing that leaves it
/// is a copy of what you pick — an instrument (plus, when +CHORDS is
/// on, the chord it arps over), or a sample.
///
/// THE SOURCE FILE PICKS THE KIND, exactly the way the output extension
/// picks the writer: an `.swm/.sws/.swt/.swq` is a SID-Wizard bank, an
/// `.it` is an Impulse song's samples. One button, one dialog, one
/// picker — the alternative was two buttons that would have to explain
/// themselves in a rack row with no room to.
///
/// Validate-first, like every other road in: a bad file costs the old
/// picker nothing, because the new module is loaded before the old one
/// is let go.
fn openImportPicker(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    rig: *swrig.SidRig,
    sid_ok: bool,
    path: []const u8,
) void {
    var buf: [128]u8 = undefined;
    const base = std.fs.path.basename(path);
    // THE GATE FIRST, off the extension alone: this session may have no
    // home for what that file holds, and a list you can take nothing
    // from is a tease. Nothing has been read yet, so it costs nothing.
    const kind = insimport.kindOf(path);
    if (insimport.refusal(kind, sessFileMode(sess))) |why| {
        st.setStatusImportant(why);
        return;
    }
    const owned: insimport.Owned = switch (kind) {
        .it => blk: {
            const m = loadItFile(allocator, path) catch |err| {
                st.setStatusImportant(std.fmt.bufPrint(&buf, "IMPORT FAILED: {s} ({})", .{ base, err }) catch "IMPORT FAILED");
                return;
            };
            break :blk .{ .it = m };
        },
        .swm => blk: {
            const m = loadSwmFile(allocator, path) catch |err| {
                st.setStatusImportant(std.fmt.bufPrint(&buf, "IMPORT FAILED: {s} ({})", .{ base, err }) catch "IMPORT FAILED");
                return;
            };
            break :blk .{ .swm = m };
        },
    };
    const view = owned.view();
    if (view.count() == 0) {
        owned.deinit();
        st.setStatus(std.fmt.bufPrint(&buf, "IMPORT: {s} has no {s}", .{ base, kind.noun() }) catch "IMPORT: nothing to take");
        return;
    }
    if (sess.import_src) |old| old.deinit();
    sess.import_src = owned;
    sess.import_name_len = @min(base.len, sess.import_name_buf.len);
    @memcpy(sess.import_name_buf[0..sess.import_name_len], base[0..sess.import_name_len]);
    st.import_src = view;
    st.import_name = sess.importName();
    st.import = .{}; // +CHORDS starts OFF every time (m64)
    st.import_popup = true;
    // THE AUDITION'S CHORDS ARE THEIRS while the picker stands: a $7F
    // arp in a foreign instrument names the SOURCE table's number, and
    // playing it against ours is exactly the wrong answer to the
    // question the picker exists to ask. By value — see SwJam. (An .it
    // source lends nothing: a sample references nothing.)
    if (sid_ok) switch (owned) {
        .swm => |m| rig.jam.setPreviewChords(m.chords),
        .it => {},
    };
}

/// ESC: the borrowed module goes back, and with it the borrowed chords.
/// The sounding audition is released first — the preview slot is a
/// copy, so the tail may ring on, but nothing must still be POINTING
/// at the module when it is freed.
fn closeImportPicker(
    sess: *Session,
    st: *hud.State,
    rig: *swrig.SidRig,
    aud: *Audition,
    jam_hold: *[96]u64,
) void {
    auditionRelease(sess, st, rig, aud, jam_hold);
    rig.jam.clearPreviewChords();
    st.import_popup = false;
    st.import_src = null;
    st.import_name = "";
    if (sess.import_src) |m| m.deinit();
    sess.import_src = null;
    sess.import_name_len = 0;
}

/// `[` / `]` — and Shift+Up/Down — in the picker: the octave the
/// audition plays at (m64, s46). It IS the jam piano's octave, the same
/// one the pattern page's brackets move and the file dialog's
/// Shift+Up/Down nudge, so the pitch you settle on in the picker is the
/// one you keep afterwards. BOTH key roads live here on purpose: the
/// brackets are what a tracker's hands know, Shift+arrows are what the
/// file dialog taught (it has no brackets to spare — every letter and
/// digit there is the fuzzy filter). The receipt names the note, in the
/// dialog's own words.
fn auditionOctave(st: *hud.State, delta: i8) void {
    st.jam_octave = if (delta > 0)
        @min(st.jam_octave + 1, 7)
    else
        st.jam_octave -| 1;
    var nb: [3]u8 = undefined;
    var ob: [24]u8 = undefined;
    const note = patedit.pianoNote(st.jam_octave, 0);
    st.setStatus(std.fmt.bufPrint(&ob, "OCTAVE {d} ({s})", .{
        st.jam_octave, itf.noteText(note, &nb),
    }) catch "OCTAVE");
}

/// SPACE in the picker: play the highlighted part where it lies.
fn importAudition(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    aud: *Audition,
    jam_hold: *[96]u64,
) void {
    const owned = sess.import_src orelse return;
    if (st.import.sel >= owned.view().count()) return;
    switch (owned) {
        .swm => |src| {
            if (!sid_ok) {
                st.setStatus("AUDITION: no SID engine");
                return;
            }
            if (sidJamMuted(rig)) {
                st.setStatus("AUDITION: stop playback first - the song is using every SID voice");
                return;
            }
            var buf: [16]u8 = undefined;
            const inst = &src.instruments[st.import.sel];
            const nm = inst.nameTrim();
            const label = if (nm.len > 0)
                nm
            else
                (std.fmt.bufPrint(&buf, "{X:0>2}", .{st.import.sel + 1}) catch "??");
            auditionSwPreview(st, engine, rig, aud, jam_hold, inst, label);
        },
        .it => |src| {
            var buf: [16]u8 = undefined;
            const smp = &src.samples[st.import.sel];
            if (smp.data.len == 0) {
                st.setStatus("AUDITION: this slot carries no PCM");
                return;
            }
            const nm = smp.name;
            const label = if (nm.len > 0)
                nm
            else
                (std.fmt.bufPrint(&buf, "P{X:0>2}", .{st.import.sel + 1}) catch "??");
            auditionPcmPreview(allocator, sess, st, aud, jam_hold, smp, label);
        },
    }
}

/// ENTER in the picker: the instrument lands here, and the chord it
/// arps over comes with it when +CHORDS says so.
///
/// ORDER MATTERS. The chord is published FIRST — it is a live publish
/// (setActiveChords, no device cycle), and the instrument's rewritten
/// byte $08 must have something to name by the time it can be played.
/// Which is also why the BANK's ceiling is checked before either
/// moves: a refused instrument that had already grown the chord table
/// would leave a chord nothing plays behind.
fn applyImport(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
) void {
    var buf: [160]u8 = undefined;
    const owned = sess.import_src orelse return;
    if (st.import.sel >= owned.view().count()) return;
    // the gate again, defensively: openImportPicker refuses this kind
    // before it ever opens, but the rule holds on every road in (the
    // s41/s42 shape — one rule, checked wherever it can be reached)
    if (insimport.refusal(owned.view().kind(), sessFileMode(sess))) |why| {
        st.setStatusImportant(why);
        return;
    }
    const src = switch (owned) {
        .it => |m| {
            applyImportSample(allocator, sess, st, engine, rig, sid_ok, audio_ok, m);
            return;
        },
        .swm => |m| m,
    };
    const from = &src.instruments[st.import.sel];
    if (sess.sw_module) |sm| { // the bank's own ceiling, before anything moves
        // THE `.len` TRIAGE, EIGHTH INSTANCE: this asked
        // `instruments.len >= instCap(chips)` — and since VIII.3b the
        // bank IS the address space, so the two numbers are the SAME
        // number and the guard was true on an empty module. Every
        // import into an SWM was refused with "bank full (36 of 36)"
        // over a bank holding one instrument. The question is "is
        // there a blank slot", which is the one `addInstrument` asks
        // underneath — a capacity guard duplicated above the writer is
        // a second copy of a rule, and the second copy is the one that
        // rots (s55's lesson, unlearned twice).
        if (sm.firstBlankInstrument() == null) {
            st.setStatusImportant(std.fmt.bufPrint(&buf, "IMPORT REFUSED: all {d} W## slots hold an instrument - BKSP clears one", .{
                sm.instruments.len,
            }) catch "IMPORT REFUSED: every W## slot holds an instrument");
            return;
        }
    }

    var cbuf: [swmod.CHORDS_CAP]u8 = @splat(0);
    const plan = insimport.plan(from, src.chords, activeChords(sess), st.import.with_chords, &cbuf);

    // the chord clause of the receipt, decided with the bytes
    var nbuf: [96]u8 = undefined;
    var note: []const u8 = "";
    var loud = false;
    if (plan.chords) |bytes| {
        if (setActiveChords(sess, bytes)) {
            sess.dirty = true;
            st.chords_view = activeChords(sess);
            note = std.fmt.bufPrint(&nbuf, " + chord {X:0>2} -> {X:0>2}", .{
                plan.chord_src.?, plan.chord_dst.?,
            }) catch "";
        } else {
            // a foreign table the capacity contract cannot vouch for
            note = std.fmt.bufPrint(&nbuf, " - chord {X:0>2} STAYED BEHIND (this table is read-only)", .{
                plan.chord_src.?,
            }) catch "";
            loud = true;
        }
    } else if (plan.reused) {
        note = std.fmt.bufPrint(&nbuf, " + chord {X:0>2} = the {X:0>2} you already have", .{
            plan.chord_src.?, plan.chord_dst.?,
        }) catch "";
    } else if (plan.full) |f| {
        // m64's rule: notify, do not fail. The byte still names the
        // source's number, which is the only honest thing left to say.
        note = std.fmt.bufPrint(&nbuf, " - chord {X:0>2} STAYED BEHIND ({s})", .{
            plan.chord_src.?, f.why(),
        }) catch "";
        loud = true;
    } else if (!st.import.with_chords) {
        // the nudge that stops a silent "why does my arp sound wrong":
        // this one WANTED a chord and the switch was off
        if (insimport.chordOf(from)) |c| {
            if (chordedit.view(src.chords, c).entries.len > 0) {
                note = std.fmt.bufPrint(&nbuf, " - it arps chord {X:0>2}: +CHORDS brings it", .{c}) catch "";
                loud = true;
            }
        }
    }

    // WHERE IT WILL LAND, asked before the add — the same `.len` rot
    // one floor down: this read the two arrays' LENGTHS either side of
    // the call and named the newcomer by the length afterwards, which
    // was the append law. Neither array has grown since VIII.3b, so the
    // tag was never built and the chord clause below it never reached
    // the screen. The destination is the FIRST BLANK slot, which is
    // exactly what `addInstrument`/`poolAdd` pick.
    const bank_dest = if (sess.sw_module) |sm| sm.firstBlankInstrument() else null;
    const pool_dest = sess.swi_pool.firstBlank();
    swiAddInstrument(allocator, sess, st, engine, rig, sid_ok, audio_ok, .{
        .import = .{ .inst = plan.inst, .from = sess.importName() },
    });
    if (note.len == 0) return; // swiAddInstrument's own receipt stands

    // it landed (or it did not — then the failure receipt stands too,
    // which is why the slot is READ BACK instead of assumed)
    var tag: []const u8 = "";
    var tbuf: [8]u8 = undefined;
    if (sess.sw_module) |sm| {
        if (bank_dest) |d| {
            if (!sm.instruments[d].isBlank())
                tag = std.fmt.bufPrint(&tbuf, "W{X:0>2}", .{d + 1}) catch "";
        }
    } else if (pool_dest) |d| {
        if (!sess.swi_pool.insts[d].isBlank())
            tag = std.fmt.bufPrint(&tbuf, "S{X:0>2}", .{d + 1}) catch "";
    }
    if (tag.len == 0) return;
    const line = std.fmt.bufPrint(&buf, "{s} IMPORTED {s}{s}", .{
        tag, from.nameTrim(), note,
    }) catch "IMPORTED";
    if (loud) st.setStatusImportant(line) else st.setStatus(line);
}

/// ENTER on a SAMPLE in the picker (V.3): the PCM lands in this song's
/// own `P##` list, whole.
///
/// THE COPY IS THE WHOLE OF IT. A sample references nothing — tuning,
/// both loops, the auto-vibrato and the two volumes are all inside the
/// slot — so there is no chord-shaped question to answer here and no
/// plan to make: `importSample` re-dupes the name, the filename and the
/// PCM into OUR arena (the source's dies with the picker's ESC) and
/// carries every other field by value. The one refusal is IT's own
/// ceiling: 99 `P##`, and unlike the chord table's rails this one costs
/// the sample, because there is no slot to land in.
///
/// The graph comes down for it, like every other module surgery — the
/// audio thread's voices point INTO the sample slice, and appending
/// moves that slice.
fn applyImportSample(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    src: *const itf.Module,
) void {
    var buf: [160]u8 = undefined;
    const m = sess.module orelse return; // the gate already said why
    if (st.import.sel >= src.samples.len) return;
    const from = &src.samples[st.import.sel];
    if (from.data.len == 0) {
        st.setStatus("IMPORT: this slot carries no PCM - it is a name, not a sample");
        return;
    }
    // decide, then move (GOTCHAS): the ceiling is refused before the
    // device stops, so a full song never pays for the answer.
    //
    // THE `.len` TRIAGE, SEVENTH INSTANCE and the worst of them: this
    // read `m.samples.len >= 99`, and since VIII.3 that length IS the
    // address space — 255 in every session — so the import of a SAMPLE
    // has been refused on every song since s51, with a sentence about a
    // ceiling nobody was near. The ceiling under the law is "no blank
    // slot left", which is the same question `appendSampleAt` asks.
    if (m.firstBlankSample() == null) {
        st.setStatusImportant(std.fmt.bufPrint(&buf, "IMPORT REFUSED: all {d} P## slots hold a sample - BKSP clears one", .{
            m.samples.len,
        }) catch "IMPORT REFUSED: every P## slot holds a sample");
        return;
    }

    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    const n = m.importSample(from) catch |err| blk: {
        st.setStatusImportant(if (err == error.TooManySamples)
            "IMPORT REFUSED: every P## slot holds a sample"
        else
            "IMPORT: out of memory");
        break :blk 0;
    };
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;
    if (n == 0) return;

    sess.dirty = true; // imports are STICKY (the II.4 list)
    st.dirty = true;
    st.selectSlot(st.itInsCount() + n - 1);
    st.noteInsSelection(); // the next typed note stamps the newcomer
    st.ins_focus = .editor;
    st.smp_ed = .{};
    smpedit.refocus(&st.smp_ed, &m.samples[n - 1]);
    // the receipt names what came with it — the reason there is no
    // switch on this kind's popup is exactly that ALL of it comes
    const nm = if (from.name.len > 0) from.name else "(unnamed)";
    const kb = (from.data.len * @sizeOf(i16) + 1023) / 1024;
    const wide: []const u8 = if (from.channels == 2) " stereo" else "";
    const looped: []const u8 = if (from.flags.loop) ", loop and all" else "";
    const line = std.fmt.bufPrint(&buf, "P{X:0>2} IMPORTED {s} - {d} KB, {d} Hz{s}{s}", .{
        n, nm, kb, from.c5speed, wide, looped,
    }) catch "IMPORTED";
    st.setStatus(line);
}

/// A file picked in the dialog becomes session content. Validate-first:
/// the new piece is loaded while the old session still stands, so a bad
/// file costs nothing. Then stop the device, tear the graph down, swap
/// the content, rebuild, restart. Loads land STOPPED (tracker rules).
/// X.4/X.5 — RELEASE THE SID HALF. The module goes, its path goes, and
/// the chips it owned go with it (they were the FILE's — see
/// `adoptFileChips`), leaving a plain IT session whose rig is free to be
/// armed again. Call inside the device-stopped window, graph down.
fn dropSwmHalf(allocator: std.mem.Allocator, sess: *Session) void {
    if (sess.sw_module) |m| m.deinit();
    sess.sw_module = null;
    if (sess.swm_path) |p| allocator.free(p);
    sess.swm_path = null;
    sess.swm_dirty = false;
    sess.subtune = 0;
    sess.coplay_guest = null;
    var r = sess.rig;
    for (&r.chips) |*c| {
        c.model = null;
        c.chans = @splat(sidrig.UNBOUND);
    }
    sess.setRig(r);
    if (sess.module != null) sess.adoptItChannels(); // the cap just lifted
}

/// ... and its twin: release the PCM half. The song, its path and the
/// samples/instruments in it go; the module keeps its chips, because
/// those were never the IT side's.
fn dropItHalf(allocator: std.mem.Allocator, sess: *Session) void {
    if (sess.module) |m| m.deinit();
    sess.module = null;
    if (sess.module_path) |p| allocator.free(p);
    sess.module_path = null;
    sess.template_rig = false;
    sess.coplay_guest = null;
}

/// X.5 — UNPAIR: release the half the pairing brought in, through the
/// same stop -> teardown -> swap -> rebuild cycle every content change
/// takes. Which half is the button's own label, so the receipt only has
/// to say what is left.
fn dropCoplayGuest(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
) void {
    if (sess.module == null or sess.sw_module == null) return;
    const drop_it = sess.coplay_guest == .it;
    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    clearGlances(sess); // half the channel map changes meaning
    if (drop_it) dropItHalf(allocator, sess) else dropSwmHalf(allocator, sess);
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;
    syncStateContent(st, sess, rig, sid_ok);
    sess.dirty = true;
    st.dirty = true;
    st.setStatus(if (drop_it)
        "DROPPED the IT half - the module plays alone again"
    else
        "DROPPED the SID module - a plain IT song again (its chips went with it)");
}

fn applyOpen(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    path: []const u8,
) void {
    var buf: [96]u8 = undefined;
    // THE PER-SLOT LOAD's destination is spent by THIS open, whatever
    // it turns out to be (VIII.3b) — a rider that outlived its dialog
    // would land the next unrelated open in a slot nobody named.
    defer sess.load_into = null;
    const base = std.fs.path.basename(path);
    const Kind = enum { it, swm, swi, zon, wav };
    // X.1a — ALL FOUR SW EXTENSIONS, through the predicate the CLI, the
    // dialog's own title and the writer already share. This list was
    // hand-written and never learned `.sws/.swt/.swq`, so the picker
    // OFFERED a multi-SID tune and the open then refused it as an
    // unknown type — m64's *"there is currently NO WAY to open multi
    // SID tunes"*, in one stale `else if`.
    const kind: Kind = if (std.ascii.endsWithIgnoreCase(path, ".it"))
        .it
    else if (swmod.isModuleName(path))
        .swm
    else if (std.ascii.endsWithIgnoreCase(path, ".swi"))
        .swi
    else if (std.ascii.endsWithIgnoreCase(path, ".zon"))
        .zon
    else if (std.ascii.endsWithIgnoreCase(path, ".wav"))
        .wav
    else {
        st.setStatus("OPEN: unknown file type");
        return;
    };

    if (kind == .wav and sess.module == null) {
        st.setStatus("IMPORT: no IT song to hold samples (SWM-only session)");
        return;
    }

    // X.4 — OPEN REPLACES (s58, m64's ruling). One gesture, one
    // meaning: the file you pick becomes the session. Before this, an
    // `.it` onto an SWM session (or a module onto an IT one) silently
    // KEPT both and changed the session type to co-play — the only road
    // into `[CO]`, invisible until you were in it, and asymmetric,
    // because a module onto a duet WITH chips was refused outright
    // instead. Pairing is a verb now (`+ CO-PLAY`), and it sets
    // `add_coplay` to say so; everything else replaces.
    const adding = sess.add_coplay;
    defer sess.add_coplay = false; // spent by THIS open, like load_into
    if (adding and kind == .swm and sess.rig.activeCount() > 0 and
        sess.sw_module == null)
    {
        // the duet's own SID half is its SD columns — either/or, said
        // before anything is read
        st.setStatus("CO-PLAY: switch this project's own SID chips off first - " ++
            "a module brings its own");
        return;
    }

    // ---- validate first (old session untouched on failure)
    var new_mod: ?*itf.Module = null;
    var new_swm: ?*swmod.SwModule = null;
    var new_proj: ?project.Project = null;
    var new_pool: SwiPool = .{};
    var new_swi: ?swinst.SwInstrument = null;
    var new_swi_name: ?[]u8 = null;
    var new_wav: ?wav.WavPcm = null;
    switch (kind) {
        .it => new_mod = loadItFile(allocator, path) catch |err| {
            st.setStatus(std.fmt.bufPrint(&buf, "OPEN FAILED: {s} ({})", .{ base, err }) catch "OPEN FAILED");
            return;
        },
        .swm => new_swm = loadSwmFile(allocator, path) catch |err| {
            st.setStatus(std.fmt.bufPrint(&buf, "OPEN FAILED: {s} ({})", .{ base, err }) catch "OPEN FAILED");
            return;
        },
        .swi => {
            const bytes = std.fs.cwd().readFileAlloc(allocator, path, 4096) catch |err| {
                st.setStatus(std.fmt.bufPrint(&buf, "OPEN FAILED: {s} ({})", .{ base, err }) catch "OPEN FAILED");
                return;
            };
            defer allocator.free(bytes);
            new_swi = swinst.parseSwiFile(bytes) catch |err| {
                st.setStatus(std.fmt.bufPrint(&buf, "OPEN FAILED: {s} ({})", .{ base, err }) catch "OPEN FAILED");
                return;
            };
            // THE FILE MODE decides where a .swi lands (s41/s42): [IT]
            // refuses — an .it cannot hold a SID instrument; [SWM] and
            // [CO] import into the module's own bank — the next W##,
            // the only thing an SWM pattern's ins byte can reach; only
            // [DUET] grows the pool. Cap check up front (the old session
            // stays untouched on refusal); only the pool road wants a
            // display name (the bank entry carries its own).
            if (sessFileMode(sess) == .it) {
                st.setStatus("OPEN REFUSED: no SID instruments in [IT] - a SID chip on the PROJECT page makes this a duet (.zon)");
                return;
            }
            if (sess.sw_module) |sm| {
                // THE `.len` TRIAGE, NINTH INSTANCE — the IMPORT road's
                // twin, broken the same way and reached by the button
                // people actually press: `instruments.len >= instCap`
                // compares the address space against itself, so LOAD on
                // a fresh NEW SWM refused with "bank full (36 of 36)".
                // The question is `firstBlankInstrument`, and a per-slot
                // [LOAD] does not even ask it — it named its own
                // destination, and a named slot is always there.
                if (slotDest(sess, st, .bank) == null and
                    sm.firstBlankInstrument() == null)
                {
                    st.setStatus(std.fmt.bufPrint(&buf, "OPEN REFUSED: all {d} W## slots hold an instrument - BKSP clears one", .{
                        sm.instruments.len,
                    }) catch "OPEN REFUSED: every W## slot holds an instrument");
                    return;
                }
            } else {
                new_swi_name = allocator.dupe(u8, base) catch return;
            }
        },
        .wav => {
            const bytes = std.fs.cwd().readFileAlloc(allocator, path, 256 << 20) catch |err| {
                st.setStatus(std.fmt.bufPrint(&buf, "OPEN FAILED: {s} ({})", .{ base, err }) catch "OPEN FAILED");
                return;
            };
            defer allocator.free(bytes);
            new_wav = wav.read(allocator, bytes) catch |err| {
                st.setStatus(std.fmt.bufPrint(&buf, "IMPORT FAILED: {s} ({})", .{ base, err }) catch "IMPORT FAILED");
                return;
            };
        },
        .zon => {
            new_proj = project.load(allocator, path) catch {
                // XIII.f — the refusal SPEAKS. The reason is the version
                // words ("written by a newer DUET ...") or the parse
                // diagnostic's first line — which is the one that NAMES
                // an unknown enum literal, i.e. a newer build's
                // vocabulary (GOTCHAS) — never a bare shrug.
                const note = project.loadNote();
                var nbuf: [192]u8 = undefined;
                st.setStatus(if (note.len > 0)
                    std.fmt.bufPrint(&nbuf, "OPEN FAILED: {s} - {s}", .{ base, note }) catch "OPEN FAILED"
                else
                    std.fmt.bufPrint(&buf, "OPEN FAILED: {s} (project)", .{base}) catch "OPEN FAILED");
                return;
            };
            const p = &new_proj.?;
            var failed: ?anyerror = null;
            if (p.it) |ip| {
                new_mod = loadItFile(allocator, ip) catch |err| blk: {
                    failed = err;
                    break :blk null;
                };
            }
            if (failed == null) {
                if (p.swm) |sp| {
                    new_swm = loadSwmFile(allocator, sp) catch |err| blk: {
                        failed = err;
                        break :blk null;
                    };
                }
            }
            if (failed == null) {
                new_pool = loadSwiPool(allocator, p.swi, null) catch |err| blk: {
                    failed = err;
                    break :blk .{};
                };
            }
            if (failed) |err| {
                if (new_mod) |m| m.deinit();
                if (new_swm) |m| m.deinit();
                new_pool.deinit(allocator);
                new_proj.?.deinit();
                st.setStatus(std.fmt.bufPrint(&buf, "OPEN FAILED: {s} ({})", .{ base, err }) catch "OPEN FAILED");
                return;
            }
        },
    }

    // ---- the swap: device off, graph down, content in, graph up
    var imported: u8 = 0; // .wav: the new P## number (0 = table full)
    var imported_w: u8 = 0; // .swi into an SWM session: the new W## (s41)
    var imported_s: ?usize = null; // ... or the S## slot it fell into
    var released: ?[]const u8 = null; // X.4: the half this open let go
    var imp_rate: u32 = 0;
    var imp_stereo = false;
    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    clearGlances(sess); // a new song's channels, a clean slate

    switch (kind) {
        .it => {
            // X.4: unless this open was asked to PAIR, the other half
            // goes — an `.it` alone is an `.it` session
            if (!adding and sess.sw_module != null) {
                dropSwmHalf(allocator, sess);
                released = "SID module";
            }
            if (sess.module) |m| m.deinit();
            sess.module = new_mod;
            if (sess.module_path) |p| allocator.free(p);
            sess.module_path = allocator.dupe(u8, path) catch null;
            if (adding) sess.coplay_guest = .it;
            if (sess.template_rig) {
                // the reserved duet columns belong to the template song;
                // a loaded .it plays as authored (bind via --sid-channels
                // or the project rig)
                sess.clearRig();
                sess.template_rig = false;
            } else {
                // ... and EVERY other open takes the new song's width
                // too (IX.0). This used to be the template branch's job
                // alone, so only the first `.it` of a session was ever
                // measured and every one after it wore the previous
                // song's column count.
                sess.adoptItChannels();
            }
        },
        .swm => {
            // X.4: the same law from the other side. A pristine bare
            // launch used to be the ONE case that released its untitled
            // song here; every open does now, and the receipt says so.
            if (!adding and sess.module != null) {
                dropItHalf(allocator, sess);
                released = "IT song";
            }
            if (adding) sess.coplay_guest = .swm;
            if (sess.sw_module) |m| m.deinit();
            sess.sw_module = new_swm;
            sess.swm_dirty = false; // fresh rows from disk
            if (sess.swm_path) |p| allocator.free(p);
            sess.swm_path = allocator.dupe(u8, path) catch null;
            sess.subtune = 0;
            adoptSwmChips(sess); // X.2: the module names its chips
        },
        .swi => append: {
            if (sess.sw_module != null) {
                // THE BANK RULE (s41; [CO] included since s42): into
                // the FIRST BLANK slot, so no ins byte already typed
                // moves — m64's no-renumbering rule. The per-slot LOAD
                // names its own destination (VIII.3b).
                const sm = sess.sw_module.?;
                const at = if (slotDest(sess, st, .bank)) |d| blk: {
                    if (d >= sm.instruments.len) break :append;
                    sm.instruments[d] = new_swi.?;
                    break :blk d;
                } else sm.addInstrument(new_swi.?) orelse break :append;
                imported_w = @intCast(at + 1);
                sess.swm_dirty = true;
                sess.dirty = true; // creates are STICKY (the II.4 list)
                break :append;
            }
            const new_path = allocator.dupe(u8, path) catch {
                allocator.free(new_swi_name.?);
                break :append;
            };
            if (slotDest(sess, st, .pool)) |d| {
                poolSet(allocator, &sess.swi_pool, d, new_swi.?, new_swi_name.?, new_path, false) catch {
                    allocator.free(new_swi_name.?);
                    allocator.free(new_path);
                    break :append;
                };
                allocator.free(new_swi_name.?);
                allocator.free(new_path);
                imported_s = d;
                break :append;
            }
            imported_s = poolAdd(&sess.swi_pool, allocator, new_swi.?, new_swi_name.?, new_path, false) catch {
                allocator.free(new_swi_name.?);
                allocator.free(new_path);
                break :append;
            };
        },
        .wav => {
            var pcm = new_wav.?;
            defer pcm.deinit(allocator);
            const stem = base[0 .. base.len - 4]; // ".wav" matched above
            // THE PER-SLOT LOAD (VIII.3b): into the slot the button
            // was pressed on, else the first blank one
            imported = sess.module.?.appendSampleAt(
                slotDest(sess, st, .smp),
                stem,
                base,
                pcm.rate,
                pcm.channels,
                pcm.frames,
            ) catch 0;
            if (imported > 0) sess.dirty = true;
            imp_rate = pcm.rate;
            imp_stereo = pcm.channels == 2;
        },
        .zon => {
            sess.deinitContent(allocator);
            sess.proj = new_proj;
            if (new_proj) |*np| {
                sess.room = np.room; // the room rides the .zon (M17)
                sess.sid_mute = np.sid_mute;
                sess.export_cfg = np.bounce;
                @memcpy(sess.chords_buf[0..np.chords_len], np.chords[0..np.chords_len]);
                sess.chords = sess.chords_buf[0..np.chords_len];
                swmod.computeChordBases(sess.chords, &sess.chord_bases);
                adoptDustBank(sess, np.dust_bank); // XIII.b
                adoptDuskBank(sess, np.dusk_bank); // XIV
            } else {
                sess.room = .{};
                sess.sid_mute = 0;
                sess.export_cfg = .{};
                sess.dust_bank = @splat(dustm.defaultPatch());
                sess.dusk_bank = @splat(duskm.defaultPatch());
            }
            _ = sess.room_gen.fetchAdd(1, .release);
            sess.module = new_mod;
            sess.sw_module = new_swm;
            sess.swi_pool = new_pool;
            const p = &sess.proj.?;
            if (p.it) |ip| sess.module_path = allocator.dupe(u8, ip) catch null;
            if (p.swm) |sp| sess.swm_path = allocator.dupe(u8, sp) catch null;
            // THE PROJECT'S RIG, whichever version wrote the file: a v1
            // project's sid_channels + sid_model arrived as chip 0 in
            // project.buildRig, so nothing here has to know.
            sess.setRig(p.rig);
            if (!p.it_channels_declared) sess.adoptItChannels(); // IX.1
            // X.2: ... and a module in the project names its own chips,
            // keeping whatever models/pans the `.zon` declared for them
            if (sess.sw_module != null) adoptSwmChips(sess);
            sess.chan_hop = p.chan_hop;
            sess.subtune = 0;
            sess.template_rig = false;
            sess.dirty = false;
            sess.swm_dirty = false;
            sess.setAuthor(p.author);
            // the project's chip, or the content default when it
            // doesn't say (a mid-session open = the project's will;
            // the CLI override was a boot-time thing)
            sess.sid_model = if (p.sid_model) |mn|
                (if (std.mem.eql(u8, mn, "6581")) sid_eng.Model.mos6581 else .mos8580)
            else
                .mos8580;
            sess.proj_path = allocator.dupe(u8, path) catch null;
            if (sess.module) |m|
                clearSidPanMute(m, sess.sid_channels[0..sess.sid_chan_count]);
        },
    }

    // the chip follows the session (idempotent for non-.zon opens);
    // we are inside the device-stopped window — the one place a
    // model swap may touch the live SIDs
    engine.setModelAll(sess.sid_model);
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        // OOM mid-build: drop the half-built graph, run silent
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;
    syncStateContent(st, sess, rig, sid_ok);
    if (kind == .wav) {
        st.setStatus(if (imported > 0)
            std.fmt.bufPrint(&buf, "IMPORTED {s} -> P{X:0>2} ({d} Hz {s})", .{
                base, imported, imp_rate, if (imp_stereo) "stereo" else "mono",
            }) catch "IMPORTED"
        else
            "IMPORT FAILED: every P## slot holds a sample");
    } else if (kind == .swi and imported_w > 0) {
        // THE BANK RULE's receipt: land ON the newcomer — the next
        // typed note stamps it, and the rack shows where it went
        st.selectSlot(st.sidBase() + sess.swi_pool.insts.len + imported_w - 1);
        st.noteInsSelection();
        st.setStatus(std.fmt.bufPrint(&buf, "OPENED {s} -> W{X:0>2} (this tune's own bank)", .{
            base, imported_w,
        }) catch "OPENED");
    } else if (kind == .swi and sess.sw_module != null) {
        // the bank road with nothing landed: every slot holds something
        st.setStatus("OPEN FAILED: this tune's instrument bank is full");
    } else if (kind == .swi and imported_s != null) {
        // ... and the pool's own: the slot it fell into, which since
        // VIII.3b is the first BLANK one and not necessarily the end
        st.selectSlot(st.sidBase() + imported_s.?);
        st.noteInsSelection();
        if (poolOverCap(sess)) {
            const chips = exportChipCount(sess.rig);
            st.setStatusImportant(std.fmt.bufPrint(
                &buf,
                "OPENED {s} -> S{X:0>2} - pool is {d}, over a {d}SID SID-Wizard's cap of {d}: EXPORT WILL REFUSE",
                .{ base, imported_s.? + 1, sess.swi_pool.count(), chips, swexport.instCap(chips) },
            ) catch "OPENED (pool over the export cap)");
        } else {
            st.setStatus(std.fmt.bufPrint(&buf, "OPENED {s} -> S{X:0>2}", .{
                base, imported_s.? + 1,
            }) catch "OPENED");
        }
    } else if (kind == .swi and poolOverCap(sess)) {
        // THE CAP IS A LOAD-TIME FACT, not an export-time surprise: a
        // second chip silently drops SID-Wizard's instrument cap 36->29,
        // so the 30th .swi in a two-chip rig loads fine and then refuses
        // to export. Say it where the instrument arrives (HISTORY
        // s20); the rack's title carries the same count while it stands.
        const chips = exportChipCount(sess.rig);
        st.setStatusImportant(std.fmt.bufPrint(
            &buf,
            "OPENED {s} - pool is {d}, over a {d}SID SID-Wizard's cap of {d}: EXPORT WILL REFUSE",
            .{ base, sess.swi_pool.count(), chips, swexport.instCap(chips) },
        ) catch "OPENED (pool over the export cap)");
    } else if (released) |half| {
        // X.4's receipt TEACHES the law at the one moment it applies:
        // the other half is gone, and the verb that would have kept it
        // is on the cockpit
        st.setStatus(std.fmt.bufPrint(&buf, "OPENED {s} - the {s} half was released " ++
            "(OPEN replaces; + CO-PLAY pairs)", .{ base, half }) catch "OPENED");
    } else if (adding) {
        st.setStatus(std.fmt.bufPrint(&buf, "CO-PLAY: {s} added - " ++
            "the IT song sets the tempo, DROP unpairs them", .{base}) catch "CO-PLAY");
    } else {
        st.setStatus(std.fmt.bufPrint(&buf, "OPENED {s}", .{base}) catch "OPENED");
    }
}

/// VIII.6 — what arming a chip COSTS. SID-Wizard's instrument cap
/// shrinks as chips are added (36/29/26/22: the C64 runs out of memory,
/// not out of numbering), while the S## pool is a FIXED 36 that does not
/// move with the rig (VIII.3b's ruling — the audio thread holds a slice
/// of it). So this cannot be a REFUSAL the way M27's trap list first
/// wrote it: the slots keep existing and keep PLAYING, they just can no
/// longer leave in a `.swm`. The rack has drawn them pink since s20;
/// this says the same thing at the moment it becomes true, which is the
/// only moment the user could have chosen otherwise.
///
/// Returns true when it owned the receipt.
fn strandedByCap(sess: *const Session, st: *hud.State, ci: usize) bool {
    if (!poolOverCap(sess)) return false;
    const cap = swexport.instCap(exportChipCount(sess.rig));
    var buf: [72]u8 = undefined;
    const over = sess.swi_pool.count() - cap;
    st.setStatusImportant(std.fmt.bufPrint(&buf, "SID {d} ON - cap {d}: {d} pool slot{s} can no longer EXPORT", .{
        ci + 1, cap, over, @as([]const u8, if (over == 1) "" else "s"),
    }) catch "SID ON - the pool is over the export cap");
    return true;
}

/// Is the SID instrument pool already bigger than what THIS rig could
/// export? One call, so the rack title, the load receipt and the export
/// gate cannot drift apart.
fn poolOverCap(sess: *const Session) bool {
    return sess.swi_pool.count() > swexport.instCap(exportChipCount(sess.rig));
}

/// The SAVE core: write <stem>.it + <stem>.zon side by side. The
/// WRITTEN .it carries its SID columns pan-disabled (bit 7) so foreign
/// trackers play silence there instead of pool-index garbage (decided
/// with the save path — docs/HISTORY.md's HANDOFF archive, item 5)
/// — the live module is never
/// touched; loads clear the bit again (clearSidPanMute). swi
/// references become basenames when they sit in the .zon's directory,
/// absolute paths otherwise.
fn saveProjectFiles(
    allocator: std.mem.Allocator,
    m: *const itf.Module,
    author: []const u8,
    swi_paths: []const []const u8,
    r: sidrig.Rig,
    chan_hop: u8,
    pat_hop: u8,
    comment: []const u8,
    room: dsp.Room,
    sid_mute: u16,
    bounce: project.ExportCfg,
    chords: []const u8,
    /// XIII.b — DUST's patch bank. Only non-blank patches reach the
    /// file; an empty slice writes nothing at all.
    dust_bank: []const dustm.Patch,
    /// XIV — DUSK's K## bank, the same contract.
    dusk_bank: []const duskm.Patch,
    zon_path: []const u8,
    it_path: []const u8,
) !void {
    var wmod = m.*; // shallow copy: chan_pan is an array (by value)
    // every chip's columns go out pan-disabled — PARKED ones too, so a
    // chip switched off still reads as silence in a foreign tracker
    // instead of as whatever its dialect bytes happen to mean there
    for (r.chips) |c| {
        for (c.chans) |ch| {
            if (ch < itf.MAX_CHANNELS) wmod.chan_pan[ch] |= 128;
        }
    }
    const bytes = try itw.write(allocator, &wmod);
    defer allocator.free(bytes);
    try std.fs.cwd().writeFile(.{ .sub_path = it_path, .data = bytes });

    const zdir = std.fs.path.dirname(zon_path) orelse ".";
    var zreal_buf: [std.fs.max_path_bytes]u8 = undefined;
    const zreal = std.fs.cwd().realpath(zdir, &zreal_buf) catch zdir;
    const refs = try allocator.alloc([]const u8, swi_paths.len);
    var nrefs: usize = 0;
    defer {
        for (refs[0..nrefs]) |ref| allocator.free(ref);
        allocator.free(refs);
    }
    for (swi_paths) |p| {
        if (p.len == 0) {
            // A HOLE KEEPS ITS ADDRESS (VIII.3b). This used to `continue`
            // — which closed the gap and renumbered every S## above it
            // on the next load, the exact thing the block exists to
            // prevent: clear S02 and `bell-glassy` came back as S02.
            // An empty entry is a slot that exists and holds nothing,
            // and `loadSwiPool` reads it back as one.
            refs[nrefs] = try allocator.dupe(u8, "");
            nrefs += 1;
            continue;
        }
        var rbuf: [std.fs.max_path_bytes]u8 = undefined;
        const abs = std.fs.cwd().realpath(p, &rbuf) catch p;
        const dir_of = std.fs.path.dirname(abs) orelse ".";
        refs[nrefs] = if (std.mem.eql(u8, dir_of, zreal))
            try allocator.dupe(u8, std.fs.path.basename(abs))
        else
            try allocator.dupe(u8, abs);
        nrefs += 1;
    }
    // A hand-authored project explains itself in a leading `//` block —
    // every corpus demo does — and std.zon.stringify cannot emit
    // comments. --resave carried it across; F10 did not, so saving over
    // a commented project quietly ate the paragraph. Carry the TARGET
    // file's own header (a save-as to a fresh name starts blank, which
    // is right: the paragraph belongs to the file it describes).
    const old = std.fs.cwd().readFileAlloc(allocator, zon_path, 1 << 20) catch null;
    defer if (old) |o| allocator.free(o);
    try project.save(allocator, zon_path, .{
        .name = m.name,
        .author = author,
        .it = std.fs.path.basename(it_path),
        .swi = refs[0..nrefs],
        .rig = r,
        // the width goes in the file only when the user moved it off
        // what the song itself would answer (IX.1)
        .declare_it_channels = r.it_channels != itColsOf(m, r.itCap()),
        .chan_hop = chan_hop,
        .pat_hop = pat_hop,
        .comment = comment,
        .room = room,
        .sid_mute = sid_mute,
        .bounce = bounce,
        .chords = chords,
        .dust_bank = dust_bank,
        .dusk_bank = dusk_bank,
        .header = if (old) |o| project.leadingComment(o) else "",
    });
}

/// SAVE from the cockpit / F10: write both files, then ADOPT the
/// result — the freshly written .zon is loaded back as the session's
/// project (the reader validates the writer immediately), paths and
/// author sync, dirty clears. UI positions stay (a save is not a load).
/// SWM-only project save: a .zon referencing the SWM (it = null),
/// basename when the SWM sits next to the .zon, absolute path
/// otherwise (the swi-refs rule).
fn saveSwmProject(
    allocator: std.mem.Allocator,
    author: []const u8,
    swm_src: []const u8,
    bounce: project.ExportCfg,
    zon_path: []const u8,
) !void {
    const zdir = std.fs.path.dirname(zon_path) orelse ".";
    var zreal_buf: [std.fs.max_path_bytes]u8 = undefined;
    const zreal = std.fs.cwd().realpath(zdir, &zreal_buf) catch zdir;
    var rbuf: [std.fs.max_path_bytes]u8 = undefined;
    const abs = std.fs.cwd().realpath(swm_src, &rbuf) catch swm_src;
    const dir_of = std.fs.path.dirname(abs) orelse ".";
    const ref = if (std.mem.eql(u8, dir_of, zreal)) std.fs.path.basename(abs) else abs;
    try project.save(allocator, zon_path, .{
        .name = std.fs.path.stem(zon_path),
        .author = author,
        .it = null,
        .swm = ref,
        .swi = &.{},
        .bounce = bounce,
    });
}

/// EXPORT SID -> .SWM: build a standalone SwModule from the SD columns
/// and write the file. Callers own the voice (CLI receipt vs cockpit
/// status); constraint failures come back as swexport/swwriter errors.
fn exportSwmFiles(
    allocator: std.mem.Allocator,
    m: *const itf.Module,
    channels: []const u8,
    pool: []const swinst.SwInstrument,
    info: []const u8,
    chords: []const u8,
    out_path: []const u8,
    stats: *swexport.Stats,
) !void {
    const sm = try swexport.build(allocator, m, channels, pool, .{
        .speed = m.speed,
        .author = info,
        .chords = chords,
    }, stats);
    defer sm.deinit();
    try sww.writeFile(allocator, sm, out_path);
}

/// The exported header's 40-char info line, SW convention:
/// "AUTHOR:TITLE" when the project has an author, else the title.
fn exportInfoLine(buf: *[40]u8, m: *const itf.Module, proj_author: []const u8) []const u8 {
    var n: usize = 0;
    if (proj_author.len > 0) {
        for (proj_author) |c| {
            if (n >= buf.len) break;
            buf[n] = std.ascii.toUpper(c);
            n += 1;
        }
        if (n < buf.len) {
            buf[n] = ':';
            n += 1;
        }
    }
    const title = if (m.name.len > 0) m.name else "UNTITLED";
    for (title) |c| {
        if (n >= buf.len) break;
        buf[n] = std.ascii.toUpper(c);
        n += 1;
    }
    return buf[0..n];
}

/// The cockpit's EXPORT SID -> .SWM verb: build + write with the
/// status voice (the CLI twin prints the fuller receipt).
fn applyExportSwm(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    out_path: []const u8,
) void {
    const m = sess.module orelse return;
    var ibuf: [40]u8 = undefined;
    const info = exportInfoLine(&ibuf, m, sess.author_buf[0..sess.author_len]);
    var stats = swexport.Stats{};
    var sbuf: [64]u8 = undefined;
    // the whole rig, and the extension the rig implies — the dialog
    // offers a name, the chip count decides what it really is
    var cbuf: [swmod.MAX_TRACKS]u8 = undefined;
    const chans = rigExportChannels(sess.rig, &cbuf);
    const ext = swmod.extForChips(exportChipCount(sess.rig));
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const real_path = if (std.ascii.endsWithIgnoreCase(out_path, ext))
        out_path
    else
        std.fmt.bufPrint(&pbuf, "{s}{s}", .{ stripSwExt(out_path), ext }) catch out_path;
    exportSwmFiles(
        allocator,
        m,
        chans,
        sess.swi_pool.insts,
        info,
        sess.chords,
        real_path,
        &stats,
    ) catch |err| {
        const msg = std.fmt.bufPrint(&sbuf, "EXPORT failed: {s}", .{exportReason(err)}) catch
            "EXPORT failed";
        st.setStatusImportant(msg);
        return;
    };
    const bent = stats.dropped_tempo_fx + stats.wrapped_notes + stats.dangling_ins +
        stats.dropped_duet_fx;
    const msg = (if (bent > 0)
        std.fmt.bufPrint(&sbuf, "exported {s} - {d} ptn, {d} bent (--export-swm details)", .{
            std.fs.path.basename(real_path), stats.patterns, bent,
        })
    else
        std.fmt.bufPrint(&sbuf, "exported {s} - {d} patterns, {d} notes", .{
            std.fs.path.basename(real_path), stats.patterns, stats.notes,
        })) catch "exported";
    st.setStatus(msg);
}

/// Short status-line reasons (the 64-byte flash budget).
fn exportReason(err: anyerror) []const u8 {
    return switch (err) {
        error.SpeedOutOfRange => "speed outside SW's 3..127",
        error.TooManyInstruments => "pool over the chip count's instrument cap",
        error.TooManyPatterns => "> 127 patterns",
        error.PatternTooLong => "a pattern > 248 rows",
        error.PatternTooBig => "a pattern too dense (> 249 bytes)",
        error.NoSidChannels => "no SID channels",
        else => "write error",
    };
}

/// The honest reasons an export refuses (the format-decision rule:
/// gate on the check AND show why).
fn printExportError(err: anyerror, speed: u8, pool_len: usize, chips: usize) void {
    switch (err) {
        error.SpeedOutOfRange => std.debug.print(
            "export-swm: IT speed {d} is outside SW's tempo range (the NORMAL player needs 3..127)\n",
            .{speed},
        ),
        error.TooManyInstruments => std.debug.print(
            "export-swm: {d} pool instruments — a {d}SID SID-Wizard selects only {d} " ++
                "(the C64 runs out of memory, not out of numbers: 36/29/26/22 for 1-4 chips)\n",
            .{ pool_len, chips, swexport.instCap(chips) },
        ),
        error.TooManyChips => std.debug.print(
            "export-swm: SID-Wizard tops out at four chips (.swq)\n",
            .{},
        ),
        error.TooManyPatterns => std.debug.print(
            "export-swm: needs more than the orderlist's 127 pattern numbers\n",
            .{},
        ),
        error.PatternTooLong => std.debug.print(
            "export-swm: an IT pattern exceeds SWM's 248 rows\n",
            .{},
        ),
        error.PatternTooBig => std.debug.print(
            "export-swm: a pattern's stream exceeds SWM's 249 bytes (too dense)\n",
            .{},
        ),
        error.NoSidChannels => std.debug.print(
            "export-swm: the session has no SID channels\n",
            .{},
        ),
        else => std.debug.print("export-swm failed: {}\n", .{err}),
    }
}

/// The receipt's honesty lines — what the conversion dropped or bent.
fn printExportNotes(stats: *const swexport.Stats, tempo: u8, r: ?sidrig.Rig) void {
    // PAN is a DUET-side monitor setting: SW modules carry no stereo
    // field at all, so a panned rig exports centred and the receipt has
    // to say so — it is the one thing the export silently loses.
    if (r) |rr| {
        var panned: usize = 0;
        for (0..sidrig.MAX_SIDS) |c| {
            if (rr.active(c) and rr.chips[c].pan != 0) panned += 1;
        }
        if (panned > 0) std.debug.print(
            "  note: {d} chip(s) panned off centre — SWM carries no pan, so the export is centred\n",
            .{panned},
        );
    }
    if (stats.dropped_tempo_fx > 0) std.debug.print(
        "  note: {d} time-family FX dropped (time belongs to the IT clock — SDx/Txx and the $10-$15 family don't travel)\n",
        .{stats.dropped_tempo_fx},
    );
    if (stats.dropped_duet_fx > 0) std.debug.print(
        "  note: {d} DUET send FX dropped (a/b/c/d drive DUET's own room — a SID has no reverb to send to)\n",
        .{stats.dropped_duet_fx},
    );
    if (stats.wrapped_notes > 0) std.debug.print(
        "  note: {d} notes octave-wrapped into SW's C-1..A#8\n",
        .{stats.wrapped_notes},
    );
    if (stats.dangling_ins > 0) std.debug.print(
        "  note: {d} ins refs beyond the pool (silent on both sides)\n",
        .{stats.dangling_ins},
    );
    if (tempo != 125) {
        const hz10 = @as(u32, tempo) * 20 / 5; // tick rate in tenths of Hz
        std.debug.print(
            "  note: IT tempo {d} != 125 — the duet ticks at {d}.{d} Hz, a real SWM plays PAL 50 Hz\n",
            .{ tempo, hz10 / 10, hz10 % 10 },
        );
    }
}

fn applySave(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    target: []const u8,
) void {
    var buf: [160]u8 = undefined;
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    const zon_path = if (std.ascii.endsWithIgnoreCase(target, ".zon"))
        target
    else
        std.fmt.bufPrint(&zbuf, "{s}.zon", .{target}) catch {
            st.setStatus("SAVE: path too long");
            return;
        };
    // an edited SWM persists to its own file FIRST — the .zon written
    // below references it (co-play saves carry both halves)
    if (sess.swm_dirty and !writeSessionSwm(allocator, sess, st)) return;
    const m = sess.module orelse {
        // SWM-only session: the .zon wraps the SWM (it = null is a
        // valid project form) — no .it sibling is written
        const swm_src = sess.swm_path orelse {
            st.setStatus("SAVE: nothing to save in this session");
            return;
        };
        saveSwmProject(allocator, st.author, swm_src, sess.export_cfg, zon_path) catch |err| {
            st.setStatus(std.fmt.bufPrint(&buf, "SAVE FAILED: {}", .{err}) catch "SAVE FAILED");
            return;
        };
        const new_proj = project.load(allocator, zon_path) catch {
            st.setStatus("SAVED, but reloading the .zon failed");
            return;
        };
        if (sess.proj) |*p| p.deinit();
        sess.proj = new_proj;
        if (sess.proj_path) |p| allocator.free(p);
        sess.proj_path = allocator.dupe(u8, zon_path) catch null;
        sess.dirty = false;
        sess.undo.markSaved(); // II.4: this document is the reference now
        st.project = if (sess.proj) |*p| p else null;
        st.dirty = false;
        // the format keeps SWM instruments in the bank — loose .swi
        // can't ride an swm project (either/or, m64's rule)
        st.setStatus(std.fmt.bufPrint(&buf, "SAVED {s} (SWM project{s})", .{
            std.fs.path.basename(zon_path),
            if (sess.swi_pool.count() > 0) "; loose .swi not referenced" else "",
        }) catch "SAVED");
        openSaveReport(allocator, sess, st, std.fs.path.basename(zon_path));
        return;
    };
    var ibuf: [std.fs.max_path_bytes]u8 = undefined;
    const it_path = std.fmt.bufPrint(&ibuf, "{s}.it", .{zon_path[0 .. zon_path.len - 4]}) catch {
        st.setStatus("SAVE: path too long");
        return;
    };
    // edited instruments go back to their own files first — the same
    // rule a dirty .swm follows. Ones BORN here have no file yet and
    // GET one now, beside the .zon under their own name — a saved
    // project must reopen COMPLETE (the old receipt-only road lost
    // m64's chord-test instrument, and the chord face with it: no
    // S## on reopen means no face to show the table on).
    var born: usize = 0;
    var born_name: []const u8 = "";
    var homeless: usize = 0;
    // ONLY the slots that hold something (M27's third trap): with the
    // pool preallocated, "no path yet" is the resting state of 30-odd
    // EMPTY slots, and adopting each of them would spray blank `.swi`
    // files beside every project ever saved.
    const n_pool = sess.swi_pool.count();
    for (sess.swi_pool.paths[0..n_pool], 0..) |p, i| {
        if (sess.swi_pool.insts[i].isBlank()) continue;
        if (p.len == 0) {
            if (adoptSwiBesideZon(allocator, sess, st, i, zon_path)) {
                born += 1;
                born_name = sess.swi_pool.names[i];
            } else homeless += 1;
        } else if (sess.swi_pool.dirty[i]) {
            writeSwiSlot(allocator, sess, st, i, p);
        }
    }
    saveProjectFiles(
        allocator,
        m,
        st.author,
        // the list is SPARSE (VIII.3b): a cleared slot writes `""` and
        // reads back as an empty slot, so S## numbers survive the round
        // trip. Collapsing the holes would renumber the pool under the
        // song's own typed ins bytes — the block's whole subject.
        sess.swi_pool.paths[0..n_pool],
        sess.rig,
        sess.chan_hop,
        sess.pat_hop,
        if (sess.proj) |*p| p.comment else "",
        sess.room,
        sess.sid_mute,
        sess.export_cfg,
        sess.chords,
        &sess.dust_bank, // XIII.b — the patches, non-blank ones only
        &sess.dusk_bank, // XIV — the K## bank, same contract
        zon_path,
        it_path,
    ) catch |err| {
        st.setStatus(std.fmt.bufPrint(&buf, "SAVE FAILED: {}", .{err}) catch "SAVE FAILED");
        return;
    };
    const new_proj = project.load(allocator, zon_path) catch {
        st.setStatus("SAVED, but reloading the .zon failed");
        return;
    };
    if (sess.proj) |*p| p.deinit();
    sess.proj = new_proj;
    if (sess.proj_path) |p| allocator.free(p);
    sess.proj_path = allocator.dupe(u8, zon_path) catch null;
    if (sess.module_path) |p| allocator.free(p);
    sess.module_path = allocator.dupe(u8, it_path) catch null;
    sess.dirty = false;
    sess.undo.markSaved(); // II.4
    sess.template_rig = false; // the rig is project-declared now
    sess.setAuthor(sess.proj.?.author);
    st.project = if (sess.proj) |*p| p else null;
    st.module_path = sess.module_path;
    st.author = sess.author_buf[0..sess.author_len];
    st.dirty = false;
    st.setStatus((if (homeless > 0)
        std.fmt.bufPrint(&buf, "SAVED {s} + {s} - {d} instrument(s) could not write a .swi", .{
            std.fs.path.basename(zon_path), std.fs.path.basename(it_path), homeless,
        })
    else if (born == 1)
        std.fmt.bufPrint(&buf, "SAVED {s} + {s} + {s}", .{
            std.fs.path.basename(zon_path), std.fs.path.basename(it_path), born_name,
        })
    else if (born > 1)
        std.fmt.bufPrint(&buf, "SAVED {s} + {s} + {d} new .swi", .{
            std.fs.path.basename(zon_path), std.fs.path.basename(it_path), born,
        })
    else
        std.fmt.bufPrint(&buf, "SAVED {s} + {s}", .{
            std.fs.path.basename(zon_path), std.fs.path.basename(it_path),
        })) catch "SAVED");
    openSaveReport(allocator, sess, st, std.fs.path.basename(it_path));
}

/// A project save must not lose sounds: an instrument born in this
/// session (no `.swi` behind it) is written beside the `.zon` under
/// its own name, uniquified against what already sits there, and
/// adopted into the pool — so the `.zon` references it like any
/// loaded one. Returns true when the slot ends up owning a file.
fn adoptSwiBesideZon(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    i: usize,
    zon_path: []const u8,
) bool {
    const dir = std.fs.path.dirname(zon_path) orelse ".";
    var stem: [16]u8 = undefined;
    const nm = sess.swi_pool.insts[i].nameTrim();
    var n: usize = 0;
    for (nm) |c| {
        if (n >= stem.len) break;
        const lc = std.ascii.toLower(c);
        stem[n] = if (std.ascii.isAlphanumeric(lc)) lc else '-';
        n += 1;
    }
    var nbuf: [8]u8 = undefined;
    const name: []const u8 = if (n > 0)
        stem[0..n]
    else
        std.fmt.bufPrint(&nbuf, "s{d:0>2}", .{i + 1}) catch "inst";
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    var ubuf: [std.fs.max_path_bytes]u8 = undefined;
    const want = std.fmt.bufPrint(&pbuf, "{s}{c}{s}.swi", .{
        dir, std.fs.path.sep, name,
    }) catch return false;
    const path = render.uniquePath(&ubuf, want) catch return false;
    writeSwiSlot(allocator, sess, st, i, path);
    return sess.swi_pool.paths[i].len != 0;
}

/// Mirror the session's rig into the VIEW state.
///
/// st.rig is a COPY — the pattern grid's column map, the cockpit's SIDS
/// table, the field walker and the SD-dialect mask all read it, and none
/// of them can see sess.rig. So every runtime rig change has to push it
/// here, or the cockpit prints a receipt for something the screen never
/// shows: m64 flipped SID 2 on, read "SID 2 ON (8580) - 6 voices", and
/// the table and the grid both stayed exactly as they were.
fn syncRigToState(st: *hud.State, sess: *const Session) void {
    // X.2: the rig is the session's chip inventory in EVERY shape now —
    // an SWM-only session used to be handed a blank one here, which is
    // why its chips had no model and no pan to set. The derived numbers
    // do the hiding on their own: a file-owned chip has UNBOUND voices,
    // so `sdMask`/`sdChanCount`/`colCount` skip it and the grid is
    // exactly as it was.
    st.rig = sess.rig;
    st.sid_mask = st.rig.sdMask();
    st.syn_mask = st.rig.dustMask(); // XIII: the armed DUST slots' columns
    st.dusk_mask = st.rig.duskMask(); // XIV: ... and the armed DUSK slots'
    st.sid_voice_chan = @splat(@splat(sidrig.UNBOUND));
    if (sess.module != null) {
        for (st.rig.chips, 0..) |c, ci| st.sid_voice_chan[ci] = c.chans;
    }
    st.sid_model_name = modelName(sess.sid_model);
    st.coplay_guest_it = sess.coplay_guest == .it; // X.5: the button's face
    // used_chans is the COLUMN count and follows straight from the rig
    syncPattern(st);
}

/// XIII.b — DUST into the VIEW state, once a frame.
///
/// THE SLOT SELECTOR IS THE JAM (§6.1): `dust_slot` is the armed slot
/// the editor looks through, so it must always BE armed — a parked one
/// would name an instance that does not exist, and the jam would go
/// nowhere with no way to see why.
fn syncDustToState(st: *hud.State, sess: *const Session) void {
    st.dust_bank = &sess.dust_bank;
    if (!st.rig.dustOn(st.dust_slot)) {
        st.dust_slot = 0;
        for (0..sidrig.MAX_DUST) |i| {
            if (st.rig.dustOn(i)) {
                st.dust_slot = @intCast(i);
                break;
            }
        }
    }
    st.dust_scan = @splat(null);
    st.dust_writes = 0;
    st.dust_steps = 0;
    st.dust_peak_writes = 0;
    st.dust_res = @splat(@splat(.{}));
    st.dust_res_live = false;
    st.dust_vel = dustm.VEL_MAX;
    st.dust_macro_sel = 0;
    st.dust_macro = @splat(null);
    const rack = sess.dust orelse return;
    const slot = st.dust_slot;
    if (slot >= sidrig.MAX_DUST or !rack.on[slot]) return;
    for (0..dustm.TABLES) |i| {
        const tb: dustm.Table = @enumFromInt(@as(u2, @intCast(i)));
        st.dust_scan[i] = rack.slots[slot].scanPos(tb);
    }
    st.dust_writes = rack.writes_pub[slot].load(.monotonic);
    st.dust_steps = rack.steps_pub[slot].load(.monotonic);
    st.dust_peak_writes = rack.peak_writes_pub[slot].load(.monotonic);
    // THE RESOLUTION PANEL (XIII.c, §6.2): the three layers and what came
    // out, read off the audio thread's own publication once a FRAME —
    // display decimation is a UI fact, not a control-rate one.
    for (0..dustm.N_RES) |i| {
        const rr: dustm.ResRow = @enumFromInt(@as(u8, @intCast(i)));
        for (0..3) |v| st.dust_res[i][v] = rack.slots[slot].resRow(rr, v);
    }
    st.dust_res_live = rack.slots[slot].resLive();
    // XIII.e — and what the COLUMN is holding, for the MACRO face
    st.dust_vel = rack.slots[slot].dialVel();
    st.dust_macro_sel = rack.slots[slot].dialSel();
    for (0..dustm.MACROS) |i| st.dust_macro[i] = rack.slots[slot].dialMacro(i);
    // FOLLOW (§6.2, off by default): the cursor's own column rides its
    // playhead, which is how you watch a long table run
    if (st.dust_ed.follow and st.dust_ed.face == .tables) {
        const i = @intFromEnum(st.dust_ed.tab);
        if (st.dust_scan[i]) |pos| st.dust_ed.row = pos;
    }
}

/// XIV — DUSK into the VIEW state, once a frame (syncDustToState's
/// shape, one bank over): the K## bank, the slot selector's clamp
/// (a parked slot would name an instance that does not exist), and
/// the pool readout off the audio thread.
fn syncDuskToState(st: *hud.State, sess: *const Session) void {
    st.dusk_bank = &sess.dusk_bank;
    if (!st.rig.duskOn(st.dusk_slot)) {
        st.dusk_slot = 0;
        for (0..sidrig.MAX_DUSK) |i| {
            if (st.rig.duskOn(i)) {
                st.dusk_slot = @intCast(i);
                break;
            }
        }
    }
    st.dusk_live = 0;
    st.dusk_voices = 0;
    st.dusk_scan = @splat(null);
    st.dusk_res = @splat(.{});
    st.dusk_res_live = false;
    st.dusk_vel = duskm.VEL_MAX;
    st.dusk_macro_sel = 0;
    st.dusk_macro = @splat(null);
    const rack = sess.dusk orelse return;
    const slot = st.dusk_slot;
    if (slot >= sidrig.MAX_DUSK or !rack.on[slot]) return;
    st.dusk_live = rack.slots[slot].live_pub.load(.monotonic);
    st.dusk_voices = rack.slots[slot].voices_pub.load(.monotonic);
    // XIV.b — the TABLES face's playheads: where the NEWEST live note's
    // scanners stand (the Resolution-panel law, one bank over)
    for (0..duskm.TABLES) |i| {
        const tb: duskm.Table = @enumFromInt(i);
        st.dusk_scan[i] = rack.slots[slot].scanPos(tb);
    }
    // XIV.d — THE RESOLUTION PANEL: the layers off the audio thread's
    // own publication, once a frame (display decimation is a UI fact)
    for (0..duskm.N_RES) |i| {
        const rr: duskm.ResRow = @enumFromInt(@as(u8, @intCast(i)));
        st.dusk_res[i] = rack.slots[slot].resRow(rr);
    }
    st.dusk_res_live = rack.slots[slot].resLive();
    // XIV.f — and what the COLUMN is holding, for the MACRO face's NOW
    // column (dust's poll one bank over)
    st.dusk_vel = rack.slots[slot].dialVel();
    st.dusk_macro_sel = rack.slots[slot].dialSel();
    for (0..duskm.MACROS) |i| st.dusk_macro[i] = rack.slots[slot].dialMacro(i);
    // FOLLOW (off by default): the cursor's own column rides the
    // newest note's playhead
    if (st.dusk_ed.follow and st.dusk_ed.face == .tables) {
        const i = @intFromEnum(st.dusk_ed.tab);
        if (st.dusk_scan[i]) |pos| st.dusk_ed.row = pos;
    }
}

/// THE EXPORT'S CHANNEL LIST: every LIVE chip's three voices in
/// chip-then-voice order — the order SID-Wizard itself stores orderlists
/// in (SWMconvert.c GenerateSWS: subtune-major, track-minor). The length
/// picks the format, three channels per chip: .swm, .sws, .swt, .swq.
///
/// A PARKED chip contributes nothing and its neighbours close up behind
/// it: parking means silent, so writing those columns into the export
/// would hand back exactly what the switch turned off. An UNBOUND voice
/// (a free-form `--sid-channels 4,5`) keeps its slot and exports an
/// empty track instead, because voice position inside a chip is
/// hardware — voice 3's filter routing is not voice 2's.
fn rigExportChannels(r: sidrig.Rig, out: *[swmod.MAX_TRACKS]u8) []const u8 {
    var n: usize = 0;
    for (0..sidrig.MAX_SIDS) |c| {
        if (!r.active(c)) continue;
        for (r.chips[c].chans) |ch| {
            if (n >= out.len) break;
            out[n] = ch;
            n += 1;
        }
    }
    return out[0..n];
}

/// Live chips in the rig — the number that decides the export target.
fn exportChipCount(r: ?sidrig.Rig) usize {
    const rr = r orelse return 1;
    return @max(rr.activeCount(), 1);
}

/// Drop a SW module extension so the rig's own can replace it —
/// `--export-swm out.swm` on a two-chip rig writes `out.sws`, not
/// `out.swm.sws`.
fn stripSwExt(path: []const u8) []const u8 {
    for (&swmod.LAYOUTS) |*l| {
        if (std.ascii.endsWithIgnoreCase(path, l.ext))
            return path[0 .. path.len - l.ext.len];
    }
    return path;
}

/// Move a chip's voices to their FIXED HOME, carrying their pattern
/// cells. The only place channel data ever relocates, and it exists for
/// exactly one reason: a free-form binding (`--sid-channels`, or any
/// project written before session 17) sits in the MIDDLE of the grid, so
/// widening the IT side runs straight into it. Refusing forever would
/// freeze every pre-rig duet at whatever column count it was saved with.
///
/// Nothing is destroyed — the columns keep their bytes, they just change
/// address, and the grid draws them in the same place either way (the
/// SD block is always right of the PCM columns). Callers own the
/// device-stopped window. Returns cells moved, or null if the home is
/// occupied (impossible for a free-form rig, checked anyway).
fn migrateChipHome(m: *itf.Module, r: *sidrig.Rig, chip: usize) ?usize {
    const home = sidrig.homeChans(chip);
    const from = r.chips[chip].chans;
    if (std.mem.eql(u8, &from, &home)) return 0;
    for (m.patterns) |*pat| {
        if (!pat.live()) continue; // M27
        for (home) |ch| {
            var row: usize = 0;
            while (row < pat.rows) : (row += 1) {
                if (!pat.at(row, ch).isEmpty()) return null;
            }
        }
    }
    var moved: usize = 0;
    for (m.patterns) |*pat| {
        if (!pat.live()) continue; // M27
        for (from, home) |src, dst| {
            if (src >= itf.MAX_CHANNELS) continue;
            var row: usize = 0;
            while (row < pat.rows) : (row += 1) {
                const cell = pat.at(row, src);
                if (cell.isEmpty()) continue;
                pat.cells[row * itf.MAX_CHANNELS + dst] = cell;
                pat.cells[row * itf.MAX_CHANNELS + src] = .{};
                moved += 1;
            }
        }
    }
    r.chips[chip].chans = home;
    return moved;
}

/// IT CHANNELS: how many PCM columns the grid shows and the player feeds.
/// Nothing is allocated or freed — the module is 64 wide either way — so
/// lowering this PARKS columns and raising it hands them back with their
/// bytes intact.
///
/// Raising it over a FREE-FORM chip is the one case that needs work
/// rather than a refusal: the chip moves to its fixed home first,
/// carrying its cells. m64 hit this immediately — every project that
/// exists today is free-form, so IT CHANNELS looked frozen everywhere.
fn setItCols(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    want: u8,
) void {
    var new = sess.rig;
    const before = new.it_channels;
    var buf: [128]u8 = undefined;
    var moved: usize = 0;
    var homed: usize = 0;

    if (new.setItChannels(want)) |_| {} else |err| switch (err) {
        error.ItChannelsZero => {
            st.setStatus("IT CHANNELS: a song needs at least one PCM column");
            return;
        },
        error.ItChannelsOverCap => {
            st.setStatus(std.fmt.bufPrint(&buf, "IT CHANNELS 1-{d} while a chip is " ++
                "live - the SD block's home is CH53-CH64", .{new.itCap()}) catch "refused");
            return;
        },
        // free-form voices in the way: move them home and try again
        error.ChannelCollision => {
            const m = sess.module orelse return;
            if (audio_ok.*) audio.stop(); // the cells are about to move
            for (new.chips, 0..) |c, ci| {
                if (c.model == null) continue;
                var hit = false;
                for (c.chans) |ch| {
                    if (ch < want and ch < itf.MAX_CHANNELS) hit = true;
                }
                if (!hit) continue;
                if (migrateChipHome(m, &new, ci)) |n| {
                    moved += n;
                    homed += 1;
                } else {
                    st.setStatus("IT CHANNELS: cannot move SID columns home - " ++
                        "CH53-CH64 already hold pattern data");
                    return;
                }
            }
            new.setItChannels(want) catch {
                st.setStatus(std.fmt.bufPrint(&buf, "IT CHANNELS refused: 1-{d} " ++
                    "with a chip live", .{new.itCap()}) catch "refused");
                return;
            };
        },
        else => return,
    }
    if (new.it_channels == before and homed == 0) return;
    applyRig(allocator, sess, st, engine, rig, sid_ok, audio_ok, new);
    if (homed > 0) {
        st.setStatus(std.fmt.bufPrint(&buf, "IT CHANNELS {d} - {d} SID chip{s} moved to " ++
            "CH53+ ({d} cells), same place on screen", .{
            new.it_channels, homed, @as([]const u8, if (homed == 1) "" else "s"), moved,
        }) catch "moved home");
    } else if (new.it_channels < before) {
        // ... and how many of the parked ones STILL SOUND. The count is
        // a display cap, not a mute — the player has never read it — so
        // narrowing can hide a channel that is still in the mix, which
        // is M26's shape one axis over (content hidden by the view).
        // Nothing else on screen would say so, so the receipt does.
        const still = parkedButPlaying(sess, new.it_channels, before);
        var rbuf: [16]u8 = undefined;
        const range = if (new.it_channels + 1 == before)
            std.fmt.bufPrint(&rbuf, "CH{d:0>2}", .{before}) catch "one"
        else
            std.fmt.bufPrint(&rbuf, "CH{d:0>2}-CH{d:0>2}", .{ new.it_channels + 1, before }) catch "some";
        st.setStatus(if (still > 0)
            std.fmt.bufPrint(&buf, "IT CHANNELS {d} - {s} parked, " ++
                "{d} still PLAY (raise it to see them again)", .{
                new.it_channels, range, still,
            }) catch "parked"
        else
            std.fmt.bufPrint(&buf, "IT CHANNELS {d} - {s} parked, " ++
                "all empty (raise it to get them back)", .{
                new.it_channels, range,
            }) catch "parked");
    } else {
        st.setStatus(std.fmt.bufPrint(&buf, "IT CHANNELS {d}", .{new.it_channels}) catch "");
    }
}

/// How many channels between `from` and `to` (exclusive) hold notes the
/// transport will still play while the grid no longer draws them (IX.3).
fn parkedButPlaying(sess: *Session, from: u8, to: u8) usize {
    const m = sess.module orelse return 0;
    return m.channelsWithCells(from, to);
}

/// THE ALT ARROWS (IX.3/IX.4, m64's two asks in one gesture family).
/// Both axes are about the same thing — *how much of the grid am I
/// looking at, and which half of it am I standing in* — so they share a
/// modifier and a dispatcher.
///
/// - **ALT+UP/DOWN** move IT CHANNELS, through the SAME `setItCols`
///   road the project screen's chip uses. One owner means the receipt,
///   the rig validation and the free-form-chip migration cannot drift
///   between the two ways in (the s46 precedent: two roads to a value,
///   one implementation).
/// - **ALT+LEFT/RIGHT** jump the cursor between the grid's zones, and
///   the console's. It WRAPS (m64's ruling).
///
/// Returns true when the key was spent — including on a REFUSAL, which
/// is the point: a key that names why it did nothing is not a dead key.
/// WHY THIS SESSION HAS ONLY ONE HALF — the one place every refusal
/// about the missing half asks, because **the answer is different in
/// each shape and three of them used to guess the same wrong one.**
///
/// The trap is the EITHER/OR law: a duet's armed chips ARE its SID half,
/// so `+ CO-PLAY` REFUSES there — and "press + CO-PLAY" is exactly what
/// the grid cycle and the cockpit hint both said. m64, s62: *"I press F2
/// on the grid. I am in DUET mode … But obviously I can not add an SWM,
/// as I am not in IT mode."* **A refusal that names a road this same
/// session would refuse is worse than one that names no road at all.**
///
/// `lead` is the caller's own subject, so each key keeps its voice.
fn oneHalfWhy(sess: *const Session, comptime lead: []const u8) []const u8 {
    if (sess.module == null and sess.sw_module == null)
        return lead ++ "nothing is loaded - OPEN a song, or NEW IT / NEW SW TUNE";
    if (sess.sw_module != null) // [SWM]: a module, no IT song beside it
        return lead ++ "no IT song here - '+ CO-PLAY' on the PROJECT page adds one";
    if (sess.rig.activeCount() > 0) // [DUET]: the SD columns ARE the SID half
        return lead ++ "a duet is ONE grid - its SID columns sit beside the PCM ones";
    return lead ++ "one song here - '+ CO-PLAY' on the PROJECT page adds a module";
}

fn altArrow(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    act: keymap.Action,
    km: *const keymap.Keymap,
) bool {
    switch (act) {
        .it_chans_more, .it_chans_less => {
            // m64: *"on song screen, in mixer, and pattern view - where
            // channels are displayed"* — so the key lives on exactly
            // those three pages and stays out of the way everywhere else
            switch (st.page()) {
                .pattern, .song => {},
                // ... and the console, both faces: they draw a strip
                // per channel, which is what this key changes
                else => if (!screens.isConsole(st.page())) return false,
            }
            if (sess.module == null) {
                st.setStatus("IT CHANNELS: this session has no IT song");
                return true;
            }
            const d: i32 = if (act == .it_chans_more) 1 else -1;
            setItCols(allocator, sess, st, engine, rig, sid_ok, audio_ok, @intCast(
                std.math.clamp(@as(i32, sess.rig.it_channels) + d, 1, 64),
            ));
            return true;
        },
        .zone_prev, .zone_next => {
            const dir: i2 = if (act == .zone_next) 1 else -1;
            switch (st.page()) {
                .pattern => return zoneJumpGrid(st, dir, km),
                .mixer => return zoneJumpMixer(st, dir),
                .mixer_fx => return zoneJumpFx(st, dir),
                // the SWM song face's two zones (s80): the orderlist
                // matrix and the tempo pane. Two zones wrap, so next
                // and prev are the same hop; with the pane absent the
                // refusal NAMES the reason (IX.4's rule).
                .song_swm => {
                    if (st.swm == null) return false;
                    if (st.seq_on_tempo) {
                        leaveTempoPane(st);
                        return true;
                    }
                    if (!st.tempo_pane_fits) {
                        st.setStatus("one zone here: the TEMPO pane needs a wider window for this track count");
                        return true;
                    }
                    enterTempoPane(sess, st);
                    return true;
                },
                else => return false,
            }
        },
        else => return false,
    }
}

/// The grid half of the zone jump. The cursor stores a CHANNEL and the
/// zones are COLUMNS, so the landing goes back through `colChan` — the
/// same two lines `patternStep` ends on, for the same reason.
fn zoneJumpGrid(st: *hud.State, dir: i2, km: *const keymap.Keymap) bool {
    var zbuf: [screens.MAX_ZONES]usize = undefined;
    const starts = st.zoneStarts(&zbuf);
    const cur = st.cursorCol();
    const hop = screens.zoneJump(cur, dir, st.used_chans, starts, &st.zone_home) orelse {
        // the grid key is KEYMAP-BOUND and overlays move it (the
        // sidwizard.zon layout reclaims F2 for transport), so the label
        // comes off the LIVE map — this line named 'v', which stopped
        // being a binding when the grid's alphabet capture took it back
        var kb: [80]u8 = undefined;
        st.setStatus(if (st.swmView() != null)
            "ALT+L/R crosses the blocks - this grid is SID columns only"
        else if (st.swm != null)
            (std.fmt.bufPrint(&kb, "ALT+L/R crosses IT <-> SW - {s} picks the UNITY grid", .{
                km.labelAll(.grid_cycle),
            }) catch "ALT+L/R crosses IT <-> SW")
        else
            "ALT+L/R crosses IT <-> SYN <-> SID - nothing is armed (see PROJECT)");
        return true;
    };
    st.zone_home[screens.zoneOf(cur, starts)] = cur;
    st.cursor_chan = st.colChan(hop.idx) orelse hop.idx;
    st.cursor_field = 0; // land on the note, whatever field you left

    // WHICH BLOCK is the landed COLUMN's dialect (s92 — three blocks
    // now that SYN columns are a zone of their own): `colKindOf` names
    // it, and the count is the zone's own width off `starts` — the
    // first cut hard-coded two halves and called the SID one "the IT
    // half"; the second forgot the synths entirely.
    var buf: [96]u8 = undefined;
    var lbuf: [5]u8 = undefined;
    var nbuf: [8]u8 = undefined;
    const on_sw = st.colSwTrack(hop.idx) != null;
    const name: []const u8 = if (st.colSwTrack(hop.idx)) |trk|
        std.fmt.bufPrint(&nbuf, "SW{d:0>2}", .{trk + 1}) catch "SW"
    else if (st.colChan(hop.idx)) |ch|
        st.rig.label(@intCast(ch), &lbuf)
    else
        "";
    const zend = if (hop.zone + 1 < starts.len) starts[hop.zone + 1] else st.used_chans;
    const n = zend -| starts[hop.zone];
    const kind: patedit.ColKind = if (on_sw) .it else st.colKindOf(st.cursor_chan);
    // the one vocabulary (patedit.kindWord) — the refusals and the CLIP
    // chip say the same words this receipt does
    const word: []const u8 = if (on_sw) "SW" else patedit.kindWord(kind);
    const noun: []const u8 = if (on_sw) "track" else switch (kind) {
        .it => "channel",
        .sd => "voice",
        .syn, .dusk => "synth",
    };
    st.setStatus(std.fmt.bufPrint(&buf, "{s} - the {s} block ({d} {s}{s})", .{
        name,
        word,
        n,
        noun,
        @as([]const u8, if (n == 1) "" else "s"),
    }) catch "");
    return true;
}

/// ... and the console half. The zones are the strip list's own runs
/// (m64's split, grown with the rig: IT channels, SID chips, DUST,
/// DUSK, the output section).
fn zoneJumpMixer(st: *hud.State, dir: i2) bool {
    const ctx = mixerview.ctxOf(st);
    var sbuf: [mixedit.MAX_STRIPS]mixedit.StripRef = undefined;
    const list = mixedit.strips(ctx, &sbuf);
    var zbuf: [screens.MAX_ZONES]usize = undefined;
    const starts = mixedit.zoneStarts(ctx, &zbuf);
    const cur = st.mix_cur.strip;
    const hop = screens.zoneJump(cur, dir, list.len, starts, &st.mix_zone_home) orelse {
        st.setStatus("ALT+L/R walks CHANNELS / CHIPS / DUST / DUSK / OUTPUT - this console has one section");
        return true;
    };
    st.mix_zone_home[screens.zoneOf(cur, starts)] = cur;
    st.mix_cur.strip = hop.idx;
    mixedit.clamp(&st.mix_cur, ctx); // the slot lists differ per strip kind
    st.setStatus(switch (list[hop.idx]) {
        .chan => "THE IT CHANNELS - faders, pans and mutes belong to the song",
        .chip => "THE SID CHIPS - one strip per live chip",
        .syn => "THE DUST SYNTHS - one strip per armed slot",
        .dusk => "THE DUSK SYNTHS - one STEREO strip per armed slot",
        else => "THE OUTPUT SECTION - IT-SUM, MASTER, DYN",
    });
    return true;
}

/// The FX page's zone jump (M32) — the console's own three runs, one
/// page over: the CH strips, the chips, then the pinned towers. It
/// keeps its own homes, because it is a different cursor over a
/// different list (the `mix_zone_home` lesson, IX.4).
fn zoneJumpFx(st: *hud.State, dir: i2) bool {
    const ctx = fxview.ctxOf(st);
    var sbuf: [fxedit.MAX_STRIPS]fxedit.Ref = undefined;
    const list = fxedit.strips(ctx, &sbuf);
    var zbuf: [screens.MAX_ZONES]usize = undefined;
    const starts = fxedit.zoneStarts(ctx, &zbuf);
    const fcur = fxview.cursorOf(st);
    const cur = fcur.strip;
    const hop = screens.zoneJump(cur, dir, list.len, starts, &st.fx_zone_home) orelse {
        st.setStatus(if (ctx.face == .sends)
            "ALT+L/R walks CHANNELS / CHIPS / DUST / DUSK / THE IT SUM - this page has one section"
        else
            "ALT+L/R walks the four units - this page has one");
        return true;
    };
    st.fx_zone_home[screens.zoneOf(cur, starts)] = cur;
    fcur.strip = hop.idx;
    fxedit.clamp(fcur, ctx);
    var zmsg: [64]u8 = undefined;
    st.setStatus(switch (list[hop.idx]) {
        .chan => "THE IT CHANNELS - four sends each",
        .chip => "THE SID CHIPS - four sends each",
        .syn => "THE DUST SYNTHS - four sends each",
        .dusk => "THE DUSK SYNTHS - four sends each",
        .it_sum => "THE IT SUM - one send for the whole PCM side",
        .ret, .unit => |u| std.fmt.bufPrint(
            &zmsg,
            "THE {s} - its return, then its knobs",
            .{fxedit.unitName(u)},
        ) catch "",
    });
    return true;
}

/// THE HOME VERB (cockpit button, HISTORY s20). Same move
/// `setItCols` makes when a raised column count runs into a free-form
/// chip — but asked for, instead of arrived at. A v1 project that never
/// widens its IT side would otherwise stay free-form forever, which is
/// legal but leaves the file one rule behind the format.
///
/// Nothing is destroyed: the cells travel with their columns and the
/// grid draws the SD block right of the PCM columns either way, so the
/// screen does not move. It refuses, with the reason, if the home
/// columns already hold pattern data.
fn moveRigHome(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
) void {
    var buf: [128]u8 = undefined;
    if (!projview.rigIsAway(&sess.rig)) {
        st.setStatus("MOVE SIDS HOME: every chip is already on CH53+");
        return;
    }
    const m = sess.module orelse {
        st.setStatus("MOVE SIDS HOME: no song to move cells in");
        return;
    };
    var new = sess.rig;
    var moved: usize = 0;
    var homed: usize = 0;
    if (audio_ok.*) audio.stop(); // the cells are about to move
    for (new.chips, 0..) |c, ci| {
        if (c.model == null) continue;
        if (std.mem.eql(u8, &c.chans, &sidrig.homeChans(ci))) continue;
        if (migrateChipHome(m, &new, ci)) |n| {
            moved += n;
            homed += 1;
        } else {
            st.setStatus("MOVE SIDS HOME: refused - CH53-CH64 already hold pattern data");
            if (audio_ok.*) audio.start(SAMPLE_RATE) catch {};
            return;
        }
    }
    applyRig(allocator, sess, st, engine, rig, sid_ok, audio_ok, new);
    sess.dirty = true;
    st.dirty = true;
    st.setStatus(std.fmt.bufPrint(&buf, "MOVE SIDS HOME: {d} chip{s} now on CH53+ " ++
        "({d} cells travelled), same place on screen", .{
        homed, @as([]const u8, if (homed == 1) "" else "s"), moved,
    }) catch "moved home");
}

/// Apply an edited rig — the cockpit's chip switches and IT-column
/// count. Which chips are LIVE decides how much has to move: a change
/// there re-allocates drivers and reSID instances, so it goes through
/// the full device-stopped graph cycle; a model, pan or column-count
/// change on an unchanged set of chips only touches the engine and the
/// view. Parked columns keep their bytes either way — which is what
/// makes these switches safe to flick while the song plays.
fn applyRig(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    new: sidrig.Rig,
) void {
    var structural = false;
    for (new.chips, 0..) |c, i| {
        if ((c.model != null) != (sess.rig.chips[i].model != null)) structural = true;
    }
    // XIII — A DUST SLOT IS STRUCTURAL TOO. Arming one builds a reSID
    // instance and hands the PLAYER a pointer to the slot state, both of
    // which may only happen inside the device-stopped cycle — so the
    // switch has to reach it. It did not in s82's first cut: the rig,
    // the mask and the SYN column all appeared (they are view facts,
    // published by `setRig`/`syncRigToState`) while `wireDust` was never
    // called at all, so the column drew, took notes, and made no sound.
    // A `.zon` that arrived with a slot armed played, because boot goes
    // through `buildGraph` — which is exactly why no headless test saw
    // it. m64 found it in one press.
    for (new.dust, 0..) |d, i| {
        if (d.on != sess.rig.dust[i].on) structural = true;
    }
    // XIV — A DUSK SLOT IS STRUCTURAL TOO, by the same s82 lesson: the
    // frame memory is built and the player handed pointers only inside
    // the device-stopped cycle. Any new rig fact that owns hardware (or
    // heap the audio thread reads) must join this comparison.
    for (new.dusk, 0..) |d, i| {
        if (d.on != sess.rig.dusk[i].on) structural = true;
    }
    // X.1b — EITHER/OR ON THE RIG ROAD TOO (s58). The law that SID notes
    // live either in IT patterns or in SWM ones was enforced at the OPEN
    // door and nowhere else, so arming a chip during co-play built the
    // one session it forbids: `wireCoPlay` and `wireHybrid` both driving
    // reSID chip 0. Adding or parking a chip is the MODULE's business
    // whenever there is one — the panel stopped offering the switch in
    // X.3, and this is the road it used to come in by.
    if (structural and sess.sw_module != null) {
        st.setStatus("a SID module is loaded and brings its own chips - " ++
            "no SID columns in the IT grid");
        return;
    }
    if (audio_ok.*) audio.stop();
    sess.setRig(new);
    if (structural) {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
        buildGraph(allocator, sess, engine, rig, sid_ok) catch {
            teardownGraph(allocator, sess, engine, rig, sid_ok);
        };
    } else if (sid_ok) {
        for (new.chips, 0..) |c, i| {
            if (c.model) |m| engine.setModelAt(i, @enumFromInt(@intFromEnum(m)));
        }
    }
    if (sid_ok) for (new.chips, 0..) |c, i| {
        engine.pan[i].store(c.pan, .monotonic);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    sess.dirty = true;
    st.dirty = true;
    // and the SCREEN — st.rig is a copy, so without this the table and
    // the grid keep showing the rig from before the switch
    syncRigToState(st, sess);
}

/// Resize the displayed pattern through the full device-stopped cycle
/// (the audio thread walks pattern cells). UI positions survive — an
/// edit is not a load. Undoable since II.2: the record is the OLD
/// {rows, cells} pair — the arena never frees, so the snapshot is two
/// words and undo restores the resize verbatim, dropped cells included.
fn applyPatternLength(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    rows: u16,
) void {
    var buf: [64]u8 = undefined;
    const m = sess.module orelse {
        st.setStatus("PATTERN LENGTH: no IT song");
        return;
    };
    if (st.pattern_idx >= m.patterns.len) {
        st.setStatus("PATTERN LENGTH: pattern not materialized yet");
        return;
    }
    const before = m.patterns[st.pattern_idx]; // {rows, cells} by value
    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    m.resizePattern(st.pattern_idx, rows) catch {};
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    const after = m.patterns[st.pattern_idx];
    if (after.rows != before.rows) {
        // its own gesture both ways: the popup does not move the
        // cursor, so without the closeRun pair two resizes would fold
        sess.undo.closeRun();
        sess.undo.push(
            .{ .it_pattern = @intCast(st.pattern_idx) },
            .pat_len,
            .{ .pat_geo = .{ .rows = before.rows, .cells = before.cells } },
            .{ .pat_geo = .{ .rows = after.rows, .cells = after.cells } },
            undoRun(st),
        );
        sess.undo.closeRun();
    }
    st.dirty = true;
    syncPattern(st);
    st.setStatus(std.fmt.bufPrint(&buf, "PAT {X:0>2} = {X} rows", .{
        st.pattern_idx, rows,
    }) catch "LENGTH SET");
}

/// The SW face of the `l` popup (II.2, m64's ask): a COLUMN IS a
/// pattern, so the length applies to the phrase the cursor's column
/// shows — live, no device cycle (patterns are capacity-backed, the
/// player bounds-checks every rowAt). The undo record carries the
/// whole row payload, because a shrink drops rows the undo must
/// bring back.
fn applySwPatternLength(sess: *Session, st: *hud.State, trk: usize, new_rows: u16) void {
    var buf: [96]u8 = undefined;
    const sm = sess.sw_module orelse {
        st.setStatus("PHRASE LENGTH: no SWM in this session");
        return;
    };
    if (trk >= swmod.MAX_TRACKS or trk >= sm.tracks()) return;
    const pidx = st.swm_ptns[trk];
    if (pidx >= sm.patterns.len) return;
    const p = &sm.patterns[pidx];
    var lb: [8]u8 = undefined;
    const label = swColLabel(sm, trk, &lb);
    if (p.len() == new_rows) {
        st.setStatus(std.fmt.bufPrint(&buf, "{s}: phrase {X:0>2} is {X} rows already", .{
            label, pidx + 1, new_rows,
        }) catch "");
        return;
    }
    // the writer's honesty check FIRST — an edit that cannot save is
    // refused, not taken (growth adds empty rows: one stream byte each)
    if (new_rows > p.len()) {
        const need = swmod.patternStreamLen(p.rows_data) + (new_rows - p.len());
        if (need > sww.MAX_PATTERN_BYTES) {
            st.setStatusImportant(std.fmt.bufPrint(&buf, "{s}: {X} rows won't fit the file ({d}/{d} stream bytes)", .{
                label, new_rows, need, sww.MAX_PATTERN_BYTES,
            }) catch "PHRASE LENGTH: over the format's stream budget");
            return;
        }
    }
    var bbuf: [swmod.ROWS_CAP * 4]u8 = undefined;
    var abuf: [swmod.ROWS_CAP * 4]u8 = undefined;
    const before = packSwRows(p.rows_data, &bbuf);
    if (!sm.setPatternLen(pidx, new_rows)) {
        st.setStatus(std.fmt.bufPrint(&buf, "{s}: phrase {X:0>2} is read-only (foreign size)", .{
            label, pidx + 1,
        }) catch "PHRASE LENGTH: read-only");
        return;
    }
    const after = packSwRows(p.rows_data, &abuf);
    sess.undo.closeRun();
    sess.undo.push(
        .{ .swm_pattern = @intCast(pidx) },
        .swm_pat_len,
        .{ .blob = before },
        .{ .blob = after },
        undoRun(st),
    );
    sess.undo.closeRun();
    sess.swm_dirty = true;
    st.dirty = true;
    syncPattern(st);
    // A PHRASE IS A PHRASE, not a column (M15c) — so a column showing
    // the same one just changed length too, and watching it happen with
    // no explanation is the one genuinely surprising consequence of the
    // model being right. Name the siblings in the receipt.
    var sib: [40]u8 = undefined;
    var sn: usize = 0;
    for (st.shownPtns(), 0..) |other, t| {
        if (t == trk or other != pidx) continue;
        var ob: [8]u8 = undefined;
        const on = swColLabel(sm, t, &ob);
        const w = std.fmt.bufPrint(sib[sn..], "{s}{s}", .{
            if (sn == 0) "" else " ", on,
        }) catch break;
        sn += w.len;
    }
    st.setStatus(if (sn > 0)
        std.fmt.bufPrint(&buf, "{s}: phrase {X:0>2} = {X} rows (also on {s})", .{
            label, pidx + 1, new_rows, sib[0..sn],
        }) catch "LENGTH SET"
    else
        std.fmt.bufPrint(&buf, "{s}: phrase {X:0>2} = {X} rows", .{
            label, pidx + 1, new_rows,
        }) catch "LENGTH SET");
}

/// An SWM pattern's rows as an undo blob: 4 explicit bytes a row (an
/// auto struct's layout is not a serialization format).
fn packSwRows(rows: []const swmod.Row, buf: *[swmod.ROWS_CAP * 4]u8) []const u8 {
    const n = @min(rows.len, swmod.ROWS_CAP);
    for (rows[0..n], 0..) |r, i| {
        buf[i * 4 + 0] = r.note;
        buf[i * 4 + 1] = r.ins;
        buf[i * 4 + 2] = r.fx;
        buf[i * 4 + 3] = r.val;
    }
    return buf[0 .. n * 4];
}

fn unpackSwRows(bytes: []const u8, out: *[swmod.ROWS_CAP]swmod.Row) ?[]const swmod.Row {
    if (bytes.len % 4 != 0) return null;
    const n = bytes.len / 4;
    if (n == 0 or n > swmod.ROWS_CAP) return null;
    for (0..n) |i| out[i] = .{
        .note = bytes[i * 4 + 0],
        .ins = bytes[i * 4 + 1],
        .fx = bytes[i * 4 + 2],
        .val = bytes[i * 4 + 3],
    };
    return out[0..n];
}

/// F10 / the SAVE button: save to the session's project path, or open
/// the save dialog on a first save (name defaults to the .it's stem).
fn saveAction(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    dlg: *filedialog.FileDialog,
    cfg: *configm.Config,
) void {
    // inside the SWI editor, SAVE means THIS instrument (session 15) —
    // a local rule with a local cursor to justify it; W## entries fall
    // through, because they belong to the .swm the session already saves
    if (st.page() == .instruments and st.ins_focus == .editor and
        swiSaveAction(allocator, sess, st, dlg, cfg)) return;
    if (sess.proj_path) |pp| {
        applySave(allocator, sess, st, pp);
        return;
    }
    // a bare SWM session saves the .swm ITSELF — the .swm editor's
    // save (the session-11 .zon-wrapper stopgap retired with the
    // writer; a wrapping project still saves via its .zon above)
    if (sess.module == null and sess.sw_module != null) {
        if (sess.swm_path == null) {
            // a session-born module (NEW SWM, IV.3): the first save
            // picks the file — the bare-.it precedent, ^S is SAVE-AS
            dlg.openForSave(.swm, sessFileMode(sess), cfg, "untitled", sessSwmExt(sess));
            return;
        }
        if (writeSessionSwm(allocator, sess, st)) {
            var buf: [96]u8 = undefined;
            sess.dirty = false;
            sess.undo.markSaved(); // II.4: a bare-SWM save IS the save
            st.dirty = false;
            st.setStatus(std.fmt.bufPrint(&buf, "SAVED {s}", .{
                std.fs.path.basename(sess.swm_path.?),
            }) catch "SAVED");
            openSaveReport(allocator, sess, st, std.fs.path.basename(sess.swm_path.?));
        }
        return;
    }
    if (sess.module == null) {
        st.setStatus("SAVE: nothing to save in this session");
        return;
    }
    // [IT] mode (s42, m64's ruling): the compatibility save — the .it
    // ONLY, no .zon pair. An untitled one (NEW IT) picks its file
    // first, which closes s37's noted half-step.
    if (sessFileMode(sess) == .it) {
        const mp = sess.module_path orelse {
            dlg.openForSave(.module, sessFileMode(sess), cfg, "untitled", null);
            return;
        };
        _ = writeSessionIt(allocator, sess, st, mp);
        return;
    }
    const def = if (sess.module_path) |mp|
        std.fs.path.stem(mp)
    else
        "untitled";
    dlg.openForSave(.project, sessFileMode(sess), cfg, def, null);
}

/// What the cockpit's SWM button MEANS in this session shape. One
/// intent — "get the SID half out as a .swm" — reached two ways,
/// because the either/or rule says SID notes live in exactly one home:
/// a duet BUILDS the module from its SD columns, while a co-play or
/// SWM-only session already HAS one and just needs it written.
const SwmVerb = enum { export_sd, save_swm, none };

fn swmVerb(sess: *const Session) SwmVerb {
    if (sess.module != null and sess.sid_chan_count > 0) return .export_sd;
    if (sess.sw_module != null) return .save_swm;
    return .none;
}

/// SAVE AS for a session whose SID half is a real module: write the
/// .swm to the picked path and adopt it as the session's file.
fn applySwmSaveAs(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    typed_path: []const u8,
) void {
    const sm = sess.sw_module orelse return;
    var buf: [96]u8 = undefined;
    // the module's OWN extension wins over whatever was typed: a 2SID
    // tune written as `.swm` would be a file whose name lies about its
    // magic, and no SID-Wizard build would open it
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = if (std.ascii.endsWithIgnoreCase(typed_path, sm.layout.ext))
        typed_path
    else
        std.fmt.bufPrint(&pbuf, "{s}{s}", .{ stripSwExt(typed_path), sm.layout.ext }) catch typed_path;
    sww.writeFile(allocator, sm, path) catch |err| {
        st.setStatusImportant(std.fmt.bufPrint(&buf, "SWM SAVE FAILED: {s}", .{
            exportReason(err),
        }) catch "SWM SAVE FAILED");
        return;
    };
    if (sess.swm_path) |p| allocator.free(p);
    sess.swm_path = allocator.dupe(u8, path) catch null;
    st.swm_path = sess.swm_path;
    sess.swm_dirty = false;
    // A project session's .zon still NAMES the old file while the
    // session now follows the new one — leave it dirty and say so,
    // rather than let the two disagree silently.
    const in_project = sess.module != null or sess.proj_path != null;
    sess.dirty = in_project;
    if (!in_project) sess.undo.markSaved(); // II.4: bare SWM, fully saved
    st.dirty = in_project;
    st.setStatus((if (in_project)
        std.fmt.bufPrint(&buf, "SAVED {s} - project points here now (save it too)", .{
            std.fs.path.basename(path),
        })
    else
        std.fmt.bufPrint(&buf, "SAVED {s}", .{
            std.fs.path.basename(path),
        })) catch "SAVED");
    openSaveReport(allocator, sess, st, std.fs.path.basename(path));
}

/// Persist the session's (edited) SWM back to its .swm file.
/// [IT] mode's save core (s42, m64's ruling): an [IT] session saves
/// the .it ONLY — the compatibility promise, symmetric with the bare
/// SWM save. No .zon pair appears. What a bare .it cannot carry (the
/// ROOM, per-voice SID mutes) is SAID when it would be lost, not
/// silently dropped.
fn writeSessionIt(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    path: []const u8,
) bool {
    const m = sess.module orelse return false;
    var buf: [128]u8 = undefined;
    const bytes = itw.write(allocator, m) catch {
        st.setStatusImportant("IT SAVE FAILED: out of memory");
        return false;
    };
    defer allocator.free(bytes);
    std.fs.cwd().writeFile(.{ .sub_path = path, .data = bytes }) catch |err| {
        st.setStatusImportant(std.fmt.bufPrint(&buf, "IT SAVE FAILED: {}", .{err}) catch "IT SAVE FAILED");
        return false;
    };
    sess.dirty = false;
    sess.undo.markSaved(); // II.4: this document is the reference now
    st.dirty = false;
    if (!sess.room.virgin() or sess.sid_mute != 0)
        st.setStatusImportant(std.fmt.bufPrint(&buf, "SAVED {s} - MIXER and FX settings are .zon-only, NOT written (a SID chip on the PROJECT page makes a project)", .{
            std.fs.path.basename(path),
        }) catch "SAVED (mixer settings not written)")
    else
        st.setStatus(std.fmt.bufPrint(&buf, "SAVED {s}", .{
            std.fs.path.basename(path),
        }) catch "SAVED");
    openSaveReport(allocator, sess, st, std.fs.path.basename(path));
    return true;
}

/// The [IT] save dialog picked a target: write the bare .it and adopt
/// the path as the session's file (applySwmSaveAs's precedent).
fn applyItSaveAs(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    typed_path: []const u8,
) void {
    if (!writeSessionIt(allocator, sess, st, typed_path)) return;
    if (sess.module_path) |p| allocator.free(p);
    sess.module_path = allocator.dupe(u8, typed_path) catch null;
    st.module_path = sess.module_path;
}

fn writeSessionSwm(allocator: std.mem.Allocator, sess: *Session, st: *hud.State) bool {
    const sm = sess.sw_module orelse return false;
    const path = sess.swm_path orelse {
        st.setStatus("SAVE: the SWM has no file path");
        return false;
    };
    sww.writeFile(allocator, sm, path) catch |err| {
        var buf: [64]u8 = undefined;
        st.setStatusImportant(std.fmt.bufPrint(&buf, "SWM SAVE FAILED: {s}", .{
            exportReason(err),
        }) catch "SWM SAVE FAILED");
        return false;
    };
    sess.swm_dirty = false;
    return true;
}

/// The NEW button: reset the session to the fresh duet template —
/// the same stop -> teardown -> swap -> rebuild cycle as every load.
fn newProject(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    model: sid_eng.Model,
) void {
    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    clearGlances(sess); // a new song's channels, a clean slate
    sess.deinitContent(allocator);
    sess.module = itf.Module.createEmpty(allocator, "untitled") catch null;
    freshSwiPool(allocator, sess); // the S## slots are a SESSION fact
    sess.setRig(templateRig(sess.sid_model));
    sess.template_rig = true;
    sess.dirty = false;
    sess.swm_dirty = false;
    sess.subtune = 0;
    sess.chan_hop = project.DEFAULT_CHAN_HOP; // IX.6: four, like the P-HOP
    sess.pat_hop = 4;
    sess.room = .{}; // a fresh duet gets a virgin room (M17)
    sess.sid_mute = 0;
    sess.export_cfg = .{};
    _ = sess.room_gen.fetchAdd(1, .release);
    sess.author_len = 0;
    // a fresh duet returns to the boot-resolved chip (CLI override
    // respected, else the template's 8580) — inside the stopped window
    sess.sid_model = model;
    engine.setModelAll(model);
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;
    syncStateContent(st, sess, rig, sid_ok);
    st.setStatus("NEW SONG: untitled duet, CH01-04 + SD05-07 - ORDERLIST EMPTY");
}

/// VIII.4: does the IT half place ANY pattern? A fresh song's orderlist
/// is one `---` (the way Impulse Tracker opens), and F5/F7 on one would
/// start a transport that ends on its first tick — a dead key with no
/// receipt, which is the one thing a refusal must never be. F6 still
/// plays the pattern under the cursor, so the receipt names it.
///
/// General on purpose: a LOADED song whose orderlist places nothing is
/// the same fact and deserves the same sentence.
const EMPTY_ORDERS_MSG = "ORDERLIST EMPTY: F6 plays this pattern - N on SONG places it";

fn itPlacesNothing(sess: *const Session) bool {
    const m = sess.module orelse return false;
    for (m.orders) |o| if (o <= ordedit.MAX_PATTERN) return false;
    return true;
}

/// NEW IT (IV.3): a fresh BARE Impulse Tracker song — pure PCM, no
/// chips armed, no project wrapper; `^S` is SAVE-AS and writes the
/// .it. The drop-in-IT half of m64's three-NEW row: newProject's own
/// cycle with the rig cleared instead of templated.
///
/// VIII.4 — **it opens the way IT opens**: every pattern number free
/// and the ORDERLIST EMPTY (`createEmpty`), so the first arranging
/// gesture is `N` on the song screen, exactly as it is over there.
fn newItSession(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    model: sid_eng.Model,
) void {
    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    clearGlances(sess); // a new song's channels, a clean slate
    sess.deinitContent(allocator);
    sess.module = itf.Module.createEmpty(allocator, "untitled") catch null;
    // ... in a pure-IT session too: the rack HIDES the S## section
    // while no chip is armed, and arming one on the cockpit turns this
    // into a duet — which must find its slots waiting
    freshSwiPool(allocator, sess);
    sess.clearRig();
    sess.template_rig = false;
    sess.dirty = false;
    sess.swm_dirty = false;
    sess.subtune = 0;
    sess.chan_hop = project.DEFAULT_CHAN_HOP;
    sess.pat_hop = 4;
    sess.room = .{};
    sess.sid_mute = 0;
    sess.export_cfg = .{};
    _ = sess.room_gen.fetchAdd(1, .release);
    sess.author_len = 0;
    sess.sid_model = model;
    engine.setModelAll(model);
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;
    syncStateContent(st, sess, rig, sid_ok);
    st.setStatus("NEW IT SONG: untitled, pure PCM - ORDERLIST EMPTY (N on SONG)");
}

/// NEW SWM… (IV.3, the star of the drop-in-SID-Wizard push; the picker
/// is s59): a fresh tune from scratch — the session becomes SWM-only
/// authoring, exactly the shape `duet song.swm` boots into, except the
/// module was born here (swmod.createTemplate — VIII.4: **the way
/// SID-Wizard opens**, the one-row orderlist `01 02 03` over three
/// empty 64-row phrases, SW's own saw-solo as W01). `^S` opens the
/// save dialog and writes the file.
///
/// `chips` picks the FORMAT, and nothing else in here changes: the
/// module names its own chip count, `adoptSwmChips` hands the rig
/// exactly that many, and the save dialog gets the extension from the
/// same layout (`.swm/.sws/.swt/.swq`). A 4SID tune opens with twelve
/// tracks on twelve phrases and an instrument cap of 22 — which the
/// receipt says, because it is the number that will bite first.
fn newSwmSession(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    model: sid_eng.Model,
    chips: usize,
) void {
    const sm = swmod.createTemplate(allocator, chips) catch {
        st.setStatus("NEW SWM: out of memory");
        return;
    };
    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);
    clearGlances(sess); // a new song's channels, a clean slate
    sess.deinitContent(allocator);
    sess.sw_module = sm;
    freshSwiPool(allocator, sess); // ... and exactly as `duet song.swm` boots
    sess.clearRig();
    adoptSwmChips(sess); // X.2: a fresh 1SID tune owns one chip
    sess.template_rig = false;
    sess.dirty = false;
    sess.swm_dirty = false;
    sess.subtune = 0;
    sess.chan_hop = project.DEFAULT_CHAN_HOP;
    sess.pat_hop = 4;
    sess.room = .{};
    sess.sid_mute = 0;
    sess.export_cfg = .{};
    _ = sess.room_gen.fetchAdd(1, .release);
    sess.author_len = 0;
    sess.sid_model = model;
    engine.setModelAll(model);
    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;
    syncStateContent(st, sess, rig, sid_ok);
    // the receipt names the three numbers this choice just fixed: what
    // it will save as, how many voices came with it, and the cap that
    // shrinks under a bigger rig (36 > 29 > 26 > 22)
    var sbuf: [112]u8 = undefined;
    const n = sm.chips();
    st.setStatus(std.fmt.bufPrint(&sbuf, "NEW {s}: untitled {d}SID - {d} tracks on phrases 01-{X:0>2}, " ++
        "W01 saw-solo, ins cap {d}", .{
        swExtUpperBuf(n, sbuf[96..]), n, sm.tracks(), sm.tracks(), projview.swInstCap(n),
    }) catch "NEW SWM: untitled - orderlist 01 02 03, W01 saw-solo");
}

/// ".SWS" — the extension as a receipt spells it (projview's own
/// `swExtUpper` is private to the view; this is the status line's).
fn swExtUpperBuf(chips: usize, buf: []u8) []const u8 {
    const e = projview.swExt(chips);
    const n = @min(e.len, buf.len);
    for (buf[0..n], e[0..n]) |*o, c| o.* = std.ascii.toUpper(c);
    return buf[0..n];
}

/// VIII.5 — THE SAVE REPORT, taken right after a save WROTE a song
/// file. m64's ruling: every save, both formats, whenever the file kept
/// a pattern nothing plays. The report is a SNAPSHOT (savereport.build)
/// so it cannot move under the reader; no content means no popup, which
/// is what keeps a normal save silent.
fn openSaveReport(
    allocator: std.mem.Allocator,
    sess: *const Session,
    st: *hud.State,
    name: []const u8,
) void {
    st.save_report = savereport.build(allocator, sess.module, sess.sw_module);
    st.save_scroll = 0;
    st.save_cleared = 0;
    st.save_bytes = 0;
    st.save_confirm_until = 0;
    if (!st.save_report.any()) {
        st.save_popup = false;
        return;
    }
    const n = @min(name.len, st.save_name_buf.len);
    @memcpy(st.save_name_buf[0..n], name[0..n]);
    st.save_name_len = n;
    st.save_popup = true;
}

/// The dump road's half of `openSaveReport`: same derivation, without a
/// Session to ask (`--dump-screen --page savereport`). One function
/// would need a Session the dump does not build — so both call the SAME
/// `savereport.build`, which is where the rule actually lives.
fn openSaveReportDump(
    allocator: std.mem.Allocator,
    st: *hud.State,
    m: ?*const itf.Module,
    sm: ?*const swmod.SwModule,
    name: []const u8,
) void {
    st.save_report = savereport.build(allocator, m, sm);
    if (!st.save_report.any()) return;
    const n = @min(name.len, st.save_name_buf.len);
    @memcpy(st.save_name_buf[0..n], name[0..n]);
    st.save_name_len = n;
    st.save_popup = true;
}

/// CLEAR ALL (VIII.5, m64's ruling — the report's ONE button): empty
/// every pattern the report lists, in one gesture and therefore in ONE
/// undo step. Per-pattern clearing is a later spec of his; this is the
/// verb the report exists to offer.
///
/// The whole run rides the DEVICE-STOPPED CYCLE, because the IT half is
/// structural: a cleared pattern goes back to THE SHARED SILENCE
/// (`emptyCells`), which moves the pointer the audio thread walks — the
/// `pat_len` rule, applied to a dozen patterns at once. The SW half
/// would be live on its own (capacity-backed rows), and rides along so
/// there is one path and one group.
///
/// Nothing is copied: an IT pattern's cells stay in the arena, so the
/// record is `pat_len`'s two words, and CLEARED is exactly a pointer
/// swap in each direction.
fn clearAllUnplaced(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
) void {
    const r = st.save_report;
    if (!r.any()) return;
    const bytes = r.bytes;
    var cleared: usize = 0;

    transportStop(rig, sess.player_inst, sess.sw_player, sess.dust, sess.dusk);
    if (audio_ok.*) audio.stop();
    teardownGraph(allocator, sess, engine, rig, sid_ok);

    sess.undo.closeRun();
    sess.undo.beginGroup();
    if (sess.module) |m| {
        for (m.patterns, 0..) |*pat, i| {
            if (!savereport.itUnplaced(m, i)) continue;
            const before = pat.*; // {rows, cells}, the arena keeps them
            pat.* = .{ .rows = 64, .cells = itf.emptyCells(64) };
            sess.undo.push(
                .patterns,
                .{ .pat_clear = @intCast(i) },
                .{ .pat_geo = .{ .rows = before.rows, .cells = before.cells } },
                .{ .pat_geo = .{ .rows = pat.rows, .cells = pat.cells } },
                undoRun(st),
            );
            cleared += 1;
        }
    }
    if (sess.sw_module) |sm| {
        var zero: [swmod.ROWS_CAP]swmod.Row = @splat(.{});
        const dpl: usize = @max(@as(usize, sm.header.default_pattern_len), 1);
        var bbuf: [swmod.ROWS_CAP * 4]u8 = undefined;
        var abuf: [swmod.ROWS_CAP * 4]u8 = undefined;
        for (0..sm.patterns.len) |i| {
            if (!savereport.swUnplaced(sm, i)) continue;
            const before = packSwRows(sm.patterns[i].rows_data, &bbuf);
            if (!sm.setPatternRows(i, zero[0..dpl])) continue;
            const after = packSwRows(sm.patterns[i].rows_data, &abuf);
            sess.undo.push(
                .patterns,
                .{ .sw_pat_clear = @intCast(i) },
                .{ .blob = before },
                .{ .blob = after },
                undoRun(st),
            );
            cleared += 1;
        }
        sess.swm_dirty = true;
    }
    sess.undo.endGroup();
    sess.undo.closeRun();

    buildGraph(allocator, sess, engine, rig, sid_ok) catch {
        teardownGraph(allocator, sess, engine, rig, sid_ok);
    };
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    st.audio_rate = if (audio_ok.*) audio.actualRate() else 0;
    syncStateContent(st, sess, rig, sid_ok);

    st.dirty = true;
    // the popup keeps standing, wearing its receipt: the report it was
    // showing is now the thing that was done
    st.save_report = savereport.build(allocator, sess.module, sess.sw_module);
    st.save_cleared = cleared;
    st.save_bytes = bytes;
    st.save_scroll = 0;
    var buf: [80]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&buf, "CLEARED {d} unplaced - {d} bytes off the next save (^Z)", .{
        cleared, bytes,
    }) catch "CLEARED");
}

/// THE CH-HOP: how many channels Ctrl+Left/Right jumps on the pattern
/// page. Session-owned (it is saved in the .zon), mirrored into the view
/// state that patternNav reads, and clamped to a real stride — 0 would
/// be a key that does nothing.
fn setChanHop(sess: *Session, st: *hud.State, n: u8) void {
    const hop = project.clampHop(n);
    if (hop != sess.chan_hop) {
        sess.chan_hop = hop;
        sess.dirty = true;
        st.dirty = true;
    }
    st.chan_hop = hop;
    var buf: [80]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&buf, "CH-HOP {d}: Ctrl+Left/Right jumps {d} channel{s}", .{
        hop, hop, @as([]const u8, if (hop == 1) "" else "s"),
    }) catch "CH-HOP");
}

/// THE PATTERN HOP: how far Ctrl+'+' / Ctrl+'-' walk the pattern list.
/// The CH-HOP's twin, one axis over — same ownership, same clamp, and
/// saved for the same reason (the stride that suits a song is a fact
/// about that song's shape, not a glance).
fn setPatHop(sess: *Session, st: *hud.State, n: u8) void {
    const hop = project.clampHop(n);
    if (hop != sess.pat_hop) {
        sess.pat_hop = hop;
        sess.dirty = true;
        st.dirty = true;
    }
    st.pat_hop = hop;
    var buf: [80]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&buf, "P-HOP {d}: Ctrl+'+'/Ctrl+'-' jumps {d} pattern{s}", .{
        hop, hop, @as([]const u8, if (hop == 1) "" else "s"),
    }) catch "P-HOP");
}

/// The NEW-family two-press gate (IV.3): armed PER BUTTON, so the
/// confirm one NEW earned never discards on another's behalf. Session
/// dirtiness is the II.4 derivation (sticky OR unsaved records) — the
/// same truth the `^N` key gate reads.
fn newGateOk(
    sess: *const Session,
    st: *hud.State,
    was_confirm: bool,
    wid: projview.Wid,
    msg: []const u8,
) bool {
    if (sessionDirty(sess) and
        !(was_confirm and st.confirm_new_wid == @intFromEnum(wid)))
    {
        st.confirm_new_until = st.frame_no + hud.CONFIRM_FRAMES;
        st.confirm_new_wid = @intFromEnum(wid);
        st.setStatusImportant(msg);
        return false;
    }
    return true;
}

/// THE MODEL SWITCH, one step. `dir` says which way the ring walks:
/// ENTER's forward (+1), or whichever way a SHIFT+arrow points (X.6,
/// s59) — the same hand that nudges every other value on the page. Every
/// stop is reversible (a parked chip keeps its columns' bytes), so no
/// step needs a confirm gate, only a receipt.
fn cycleChipModel(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    ci: usize,
    dir: i8,
) void {
    var sbuf: [96]u8 = undefined;
    var new = sess.rig;
    // X.3 — A FILE-OWNED CHIP CANNOT BE PARKED: the module needs exactly
    // its own count, so the switch is a MODEL flip and never an on/off.
    // (The rows past the count are hidden, so this is the belt.) A
    // two-stop ring reads the same walked either way, so `dir` is moot.
    if (sess.sw_module) |sm| {
        if (ci >= sm.chips()) {
            st.setStatus(std.fmt.bufPrint(&sbuf, "this tune has {d} SID{s} - " ++
                "the module names the count", .{
                sm.chips(), @as([]const u8, if (sm.chips() == 1) "" else "s"),
            }) catch "");
            return;
        }
        const flip: sidrig.Model =
            if (new.chips[ci].model == .mos8580) .mos6581 else .mos8580;
        new.chips[ci].model = flip;
        applyRig(allocator, sess, st, engine, rig, sid_ok, audio_ok, new);
        st.setStatus(std.fmt.bufPrint(&sbuf, "SID {d}: MOS {s} - " ++
            "DUET's choice, the .swm carries no chip type", .{
            ci + 1, flip.name(),
        }) catch "model");
        return;
    }
    // the duet's own ring: off > 8580 > 6581 > off, and backwards too
    const was = sess.rig.chips[ci].model;
    const next: ?sidrig.Model = blk: {
        const m = was orelse break :blk if (dir >= 0) .mos8580 else .mos6581;
        break :blk switch (m) {
            .mos8580 => if (dir >= 0) .mos6581 else null,
            .mos6581 => if (dir >= 0) null else .mos8580,
        };
    };
    new.setModel(ci, next) catch {
        st.setStatus(std.fmt.bufPrint(&sbuf, "SID {d}: needs " ++
            "IT CHANNELS <= {d} (the SD block lives at 53-64)", .{
            ci + 1, sidrig.IT_CAP,
        }) catch "refused");
        return;
    };
    applyRig(allocator, sess, st, engine, rig, sid_ok, audio_ok, new);
    const mm = next orelse {
        st.setStatus(std.fmt.bufPrint(&sbuf, "SID {d} OFF - its columns " ++
            "are parked, not deleted (switch on to get them back)", .{
            ci + 1,
        }) catch "chip off");
        return;
    };
    if (was != null) {
        // (no strandedByCap here: cycling the MODEL of a chip that is
        // already on moves no cap at all)
        st.setStatus(std.fmt.bufPrint(&sbuf, "SID {d}: MOS {s}", .{
            ci + 1, mm.name(),
        }) catch "model");
    } else if (!strandedByCap(sess, st, ci)) {
        st.setStatus(std.fmt.bufPrint(&sbuf, "SID {d} ON ({s}) - " ++
            "{d} voices, exports {s}, instrument cap {d}", .{
            ci + 1,
            mm.name(),
            new.sdChanCount(),
            projview.swExt(new.activeCount()),
            projview.swInstCap(new.activeCount()),
        }) catch "chip on");
    }
}

/// XIII — ARM OR PARK A DUST SLOT. The chips' own switch, one kind of
/// inventory over: reversible in both directions (a parked slot's
/// column keeps every byte), so it needs a receipt and never a gate.
///
/// STRICT DUET, BOTH DOORS (DESIGN-DUST ruling 4). Every refusal names
/// the shape that works, because a switch that says nothing is a bug
/// report waiting to be filed:
///
///   [SWM] / [CO] — the module owns the chips and the tracks; DUST is
///                  the duet's own instrument and there is nowhere in
///                  a `.swm` to put a patch bank.
///   [IT]         — a bare Impulse song has nowhere to SAVE the bank
///                  either. SAVE AS a project and the slots are there.
///   IT CHANNELS  — the fixed home is CH49-CH52, so the IT side caps at
///                  48 while any slot is armed (the chips' own law,
///                  four columns lower).
fn cycleDustSlot(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    slot: usize,
) void {
    var sbuf: [128]u8 = undefined;
    if (slot >= sidrig.MAX_DUST) return;
    const on = sess.rig.dust[slot].on;
    if (!on) {
        // the two shape refusals, in the order a session can hit them
        if (sess.sw_module != null) {
            st.setStatus("DUST is the duet's own synth - a SID-Wizard module " ++
                "brings its own chips and has nowhere to keep a patch");
            return;
        }
        if (sess.module == null) {
            st.setStatus("DUST needs a song to put its notes in - NEW makes a duet");
            return;
        }
        if (sessFileMode(sess) == .it) {
            st.setStatus("[IT] is a bare Impulse song - DUST's patches live in " ++
                "the .zon, so SAVE AS a project (or NEW) first");
            return;
        }
    }
    var new = sess.rig;
    new.setDust(slot, !on) catch |e| {
        st.setStatus(switch (e) {
            error.ItChannelsOverCap => std.fmt.bufPrint(&sbuf, "DUST{d}: needs " ++
                "IT CHANNELS <= {d} (DUST1-4 live on CH49-CH52)", .{
                slot + 1, sidrig.IT_CAP_DUST,
            }) catch "refused",
            else => std.fmt.bufPrint(&sbuf, "DUST{d}: a SID voice is bound to " ++
                "CH{d} - MOVE SIDS HOME first", .{ slot + 1, sidrig.DUST_BASE + slot + 1 }) catch "refused",
        });
        return;
    };
    applyRig(allocator, sess, st, engine, rig, sid_ok, audio_ok, new);
    if (!on) {
        // THE RECEIPT SAYS WHAT HAPPENED, NOT WHAT WAS ASKED. A slot is
        // armed by the RIG and made audible by the RACK, and s82's first
        // cut moved only the first of those — the switch said ON, the
        // column appeared, and nothing made a sound. The rack's own
        // `on[]` is the fact worth reporting, so this road can never
        // lie again (and an out-of-memory rack, which is real, says so).
        const wired = if (sess.dust) |d| d.on[slot] else false;
        if (!wired) {
            st.setStatus(std.fmt.bufPrint(&sbuf, "DUST{d}: the slot is armed but " ++
                "no chip could be built for it - the column will be silent", .{
                slot + 1,
            }) catch "DUST: no chip");
            return;
        }
        st.setStatus(std.fmt.bufPrint(&sbuf, "DUST{d} ON - a whole SID for one " ++
            "voice, on CH{d}" ++ widgets.DOT ++ "patch D{X:0>2}" ++ widgets.DOT ++ "IT cap {d}", .{
            slot + 1,
            sidrig.DUST_BASE + slot + 1,
            @as(usize, sess.rig.dust[slot].patch) + 1,
            sess.rig.itCap(),
        }) catch "DUST on");
    } else {
        st.setStatus(std.fmt.bufPrint(&sbuf, "DUST{d} OFF - its column is parked, " ++
            "not deleted (switch on to get it back)", .{slot + 1}) catch "DUST off");
    }
}

/// XIV — ARM/PARK A DUSK SLOT: cycleDustSlot's law one synth over,
/// with the same strict-duet doors and the same honest receipt (the
/// rack's own `on[]` is what gets reported, never the ask).
fn cycleDuskSlot(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    slot: usize,
) void {
    var sbuf: [128]u8 = undefined;
    if (slot >= sidrig.MAX_DUSK) return;
    const on = sess.rig.dusk[slot].on;
    if (!on) {
        if (sess.sw_module != null) {
            st.setStatus("DUSK is the duet's own synth - a SID-Wizard module " ++
                "brings its own chips and has nowhere to keep a patch");
            return;
        }
        if (sess.module == null) {
            st.setStatus("DUSK needs a song to put its notes in - NEW makes a duet");
            return;
        }
        if (sessFileMode(sess) == .it) {
            st.setStatus("[IT] is a bare Impulse song - DUSK's patches live in " ++
                "the .zon, so SAVE AS a project (or NEW) first");
            return;
        }
    }
    var new = sess.rig;
    new.setDusk(slot, !on) catch |e| {
        st.setStatus(switch (e) {
            error.ItChannelsOverCap => std.fmt.bufPrint(&sbuf, "DUSK{d}: needs " ++
                "IT CHANNELS <= {d} (DUSK1-8 live on CH41-CH48)", .{
                slot + 1, sidrig.IT_CAP_DUSK,
            }) catch "refused",
            else => std.fmt.bufPrint(&sbuf, "DUSK{d}: a SID voice is bound to " ++
                "CH{d} - MOVE SIDS HOME first", .{ slot + 1, sidrig.DUSK_BASE + slot + 1 }) catch "refused",
        });
        return;
    };
    applyRig(allocator, sess, st, engine, rig, sid_ok, audio_ok, new);
    if (!on) {
        const wired = if (sess.dusk) |d| d.on[slot] else false;
        if (!wired) {
            st.setStatus(std.fmt.bufPrint(&sbuf, "DUSK{d}: the slot is armed but " ++
                "no rack could be built for it - the column will be silent", .{
                slot + 1,
            }) catch "DUSK: no rack");
            return;
        }
        st.setStatus(std.fmt.bufPrint(&sbuf, "DUSK{d} ON - a morphing wavetable " ++
            "voice, on CH{d}" ++ widgets.DOT ++ "patch K{X:0>2}" ++ widgets.DOT ++ "IT cap {d}", .{
            slot + 1,
            sidrig.DUSK_BASE + slot + 1,
            @as(usize, sess.rig.dusk[slot].patch) + 1,
            sess.rig.itCap(),
        }) catch "DUSK on");
    } else {
        st.setStatus(std.fmt.bufPrint(&sbuf, "DUSK{d} OFF - its column is parked, " ++
            "not deleted (switch on to get it back)", .{slot + 1}) catch "DUSK off");
    }
}

/// THE SAMPLING KNOB, one step (s64, m64's ask). Rig-wide, and the
/// cheapest switch on the page to apply: reSID keeps every register,
/// envelope and oscillator across `set_sampling_parameters` — only its
/// resampling tables are rebuilt — so this can be walked mid-note and
/// the note carries on in the new voice. It still rides the
/// device-stopped cycle, because that rebuild ALLOCATES and the audio
/// thread may never see a chip mid-swap.
///
/// No graph teardown: the chips, the drivers and the columns are all
/// exactly as they were. Only the way their MHz becomes the device's
/// kHz changed.
fn stepQuality(
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    sid_ok: bool,
    audio_ok: *bool,
    dir: i8,
) void {
    var sbuf: [112]u8 = undefined;
    const want = sess.rig.quality.step(dir);
    if (audio_ok.*) audio.stop();
    var applied = true;
    if (sid_ok) applied = engine.setSamplingAll(@enumFromInt(@intFromEnum(want)));
    if (!applied) {
        // reSID validates the clock/rate ratio and can refuse. Put the
        // rig back the way it sounded rather than leave a switch saying
        // one thing and four chips doing another.
        _ = engine.setSamplingAll(@enumFromInt(@intFromEnum(sess.rig.quality)));
        if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
            audio_ok.* = false;
        };
        st.setStatus(std.fmt.bufPrint(&sbuf, "SID QUALITY: reSID refused " ++
            "{s} at {d} Hz - staying on {s}", .{
            want.name(), SAMPLE_RATE, sess.rig.quality.name(),
        }) catch "SID QUALITY: reSID refused that method");
        return;
    }
    var new = sess.rig;
    new.quality = want;
    sess.setRig(new);
    if (audio_ok.*) audio.start(SAMPLE_RATE) catch {
        audio_ok.* = false;
    };
    sess.dirty = true;
    st.dirty = true;
    syncRigToState(st, sess);
    // the receipt names the other half of the trade, and where to watch
    // it land — the header's CPU number is the same session's answer
    st.setStatus(std.fmt.bufPrint(&sbuf, "SID QUALITY: {s} - {s} " ++
        "(the CPU % on the top row says what it costs)", .{
        want.word(), want.blurb(),
    }) catch "SID QUALITY changed");
}

/// The k-th LIVE chip's index in the rig — the channel table's SID rows
/// are the live ones in rig order, so a row number has to walk past the
/// parked ones to name a chip. null when the table and the rig have
/// disagreed for a frame (a chip parked under the cursor).
fn liveChipIndex(sess: *const Session, nth: usize) ?usize {
    var seen: usize = 0;
    for (sess.rig.chips, 0..) |chip, i| {
        if (chip.model == null) continue;
        if (seen == nth) return i;
        seen += 1;
    }
    return null;
}

/// THE PAN SWITCH, one step. ENTER walks the five stops forward; a
/// SHIFT+arrow steps it whichever way it points, FINE (±5, left/right)
/// or COARSE (a whole stop, up/down) — the LSDJ ±1/±10 split, spelled in
/// the units a stereo field is read in. A .swm carries no stereo field,
/// so this is DUET's number in every session shape and rides the .zon.
fn stepChipPan(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    ci: usize,
    dir: i8,
    coarse: bool,
) void {
    // a parked chip draws no PAN switch at all (hiddenMask), so this is
    // the belt — reachable only from the [SWM] form, where nothing parks
    if (sess.rig.chips[ci].model == null) {
        st.setStatus("that chip is off - switch its MODEL on first");
        return;
    }
    const cur = sess.rig.chips[ci].pan;
    const want: i32 = if (coarse)
        (if (dir >= 0) projview.nextPan(cur) else projview.prevPan(cur))
    else
        @as(i32, cur) + @as(i32, dir) * 5;
    applyChipPan(allocator, sess, st, engine, rig, sid_ok, audio_ok, ci, want);
}

/// ... and the place itself, once the caller has decided on one. The
/// song screen's L/M/R name it outright; the switch walks to it.
fn applyChipPan(
    allocator: std.mem.Allocator,
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    ci: usize,
    want: i32,
) void {
    if (sess.rig.chips[ci].model == null) {
        st.setStatus("that chip is off - switch its MODEL on first");
        return;
    }
    var new = sess.rig;
    new.setPan(ci, @intCast(std.math.clamp(want, -100, 100))) catch return;
    applyRig(allocator, sess, st, engine, rig, sid_ok, audio_ok, new);
    var sbuf: [96]u8 = undefined;
    var pbuf: [5]u8 = undefined;
    // the receipt says the PLACE; the parenthetical only exists for the
    // sessions where somebody might expect the FILE to remember it, and
    // says so without the house slang (m64, s61)
    st.setStatus(std.fmt.bufPrint(&sbuf, "SID {d} pan {s}{s}", .{
        ci + 1,
        std.mem.trim(u8, projview.panLabel(new.chips[ci].pan, &pbuf), " "),
        @as([]const u8, if (sess.sw_module != null)
            " - a SID-Wizard file has no stereo field, so DUET keeps this one"
        else
            ""),
    }) catch "pan");
}

/// Project-page keys: drive the cockpit form and apply what it commits.
/// Returns true when the key was consumed.
/// The three header bytes the cockpit's `[SWM]` shape lets you dial.
const SwHeaderNum = enum { fspeed, highlight, ptnlen };

/// One of them, set + published + reported. Each has a REAL effect and
/// each says what it is, because a knob that changes nothing you can
/// hear or see is furniture:
///
///   - `fspeed` is player calls per PAL frame, so the SONG LANE moves
///     with it — no graph rebuild, the lane is a float the engine reads
///     (`buildGraph` sets the same one). Range is SID-Wizard's own 1..8.
///   - `highlight` is the grid's beat step (`hud.beatRows` since s79).
///   - `default_pattern_len` is the length a phrase HAS until somebody
///     resizes it — the shared silence is handed out at this length, so
///     it only reaches phrases nobody has typed in.
fn setSwHeaderNum(
    sess: *Session,
    st: *hud.State,
    engine: *sid_eng.SidEngine,
    which: SwHeaderNum,
    raw: i32,
) void {
    const sm = sess.sw_module orelse return;
    var buf: [110]u8 = undefined;
    switch (which) {
        .fspeed => {
            const v: u8 = @intCast(std.math.clamp(raw, 1, 8));
            sm.header.fspeed = v;
            // the song lane, live — the one place a multispeed number
            // is ACTED on outside a rebuild
            if (sess.coplay == null)
                engine.setLane(swrig.LANE_SONG, 50.0 * @as(f64, @floatFromInt(v)));
            st.setStatus(std.fmt.bufPrint(&buf, "MULTISPEED {d}x - {d} player calls per PAL frame (SID-Wizard's cap is 8)", .{
                v, v,
            }) catch "");
        },
        .highlight => {
            const v: u8 = @intCast(std.math.clamp(raw, 1, 64));
            sm.header.highlight = v;
            st.setStatus(std.fmt.bufPrint(&buf, "HIGHLIGHT {d} - the grid lifts every {d}th row, and a bar is four of them", .{
                v, v,
            }) catch "");
        },
        .ptnlen => {
            const v: u8 = @intCast(std.math.clamp(raw, 1, @as(i32, @intCast(swmod.ROWS_CAP))));
            sm.header.default_pattern_len = v;
            st.setStatus(std.fmt.bufPrint(&buf, "PHRASE LEN {d} - the length a phrase has until 'l' resizes it", .{
                v,
            }) catch "");
        },
    }
    sess.swm_dirty = true;
    st.dirty = true;
}

/// A typed [SWM] text field landed: mark the module dirty and say which
/// half of SID-Wizard's one 40-character field just moved.
fn swmDirtyReceipt(sess: *Session, st: *hud.State, field: []const u8) void {
    const sm = sess.sw_module orelse return;
    sess.swm_dirty = true;
    st.dirty = true;
    var buf: [110]u8 = undefined;
    st.setStatus(std.fmt.bufPrint(&buf, "{s} set - the {s} carries ONE 40-char line, and it now reads \"{s}\"", .{
        field, projview.sessSwExt(st), swmod.authorTrim(&sm.header),
    }) catch "");
}

fn projNav(
    allocator: std.mem.Allocator,
    st: *hud.State,
    sess: *Session,
    dlg: *filedialog.FileDialog,
    cfg: *configm.Config,
    engine: *sid_eng.SidEngine,
    rig: *swrig.SidRig,
    sid_ok: bool,
    audio_ok: *bool,
    model: sid_eng.Model,
    k: anytype,
) bool {
    // SWM-only sessions drive the buttons-only form (same Wid ids);
    // the module-field events below can never fire from it
    const fk = movyToFormKey(k) orelse return false;
    // a parked chip has no PAN switch on screen: refresh the reachable
    // set before the key moves anything, so the cursor can neither walk
    // onto an invisible field nor be left standing on one after a chip
    // was switched off (it re-homes to that chip's own MODEL switch)
    st.proj_form.setHidden(projview.hiddenMask(st));
    const ev = st.proj_form.key(fk);
    // any consumed key other than the second NEW press disarms the confirm
    const prev_until = st.confirm_new_until;
    const was_confirm = st.frame_no < prev_until;
    st.confirm_new_until = 0;
    // ... and the same discipline for the SOUNDS switch's 1:1 seed offer
    const prev_seed = st.confirm_seed_until;
    const was_seed = st.frame_no < prev_seed;
    st.confirm_seed_until = 0;
    switch (ev) {
        .none => {
            st.confirm_new_until = prev_until;
            st.confirm_seed_until = prev_seed;
            return false;
        },
        .moved, .text_cancel => {},
        .activated => |id| switch (@as(projview.Wid, @enumFromInt(id))) {
            // THE NEW ROW (IV.3): three fresh starts, one gate each —
            // arming NEW then pressing NEW SWM warns again instead of
            // discarding on the other button's confirm
            .new => if (newGateOk(sess, st, was_confirm, .new, "NEW: unsaved changes - ENTER again discards them"))
                newProject(allocator, sess, st, engine, rig, sid_ok, audio_ok, model),
            .new_it => if (newGateOk(sess, st, was_confirm, .new_it, "NEW IT: unsaved changes - ENTER again discards them"))
                newItSession(allocator, sess, st, engine, rig, sid_ok, audio_ok, model),
            // ... except NEW SWM…, whose gate moved INTO the picker
            // (X.7): opening a chooser destroys nothing, and the ENTER
            // that names a format is the one that discards the session
            .new_swm => {
                st.newsw_popup = true;
                st.newsw_sel = 0;
                st.setStatus("NEW SW TUNE: pick the format - the chip count is the tune's, and final");
            },
            // CO-PLAY's own save road: the SID half already IS a
            // module — write it somewhere new (the save row's
            // conditional button)
            .save_swm_as => {
                const def = if (sess.swm_path) |sp| std.fs.path.stem(sp) else "untitled";
                dlg.openForSave(.swm, sessFileMode(sess), cfg, def, sessSwmExt(sess));
            },
            .save => saveAction(allocator, sess, st, dlg, cfg),
            .save_as => {
                if (sess.module == null and sess.sw_module != null) {
                    // the .swm editor's SAVE AS — a new .swm file
                    const def = if (sess.swm_path) |sp| std.fs.path.stem(sp) else "untitled";
                    dlg.openForSave(.swm, sessFileMode(sess), cfg, def, sessSwmExt(sess));
                } else if (sessFileMode(sess) == .it) {
                    // [IT] saves .it ONLY (s42, m64's ruling) — SAVE AS
                    // included; the cockpit's SID switches are the road
                    // to a project when one is wanted
                    const def = if (sess.module_path) |mp| std.fs.path.stem(mp) else "untitled";
                    dlg.openForSave(.module, sessFileMode(sess), cfg, def, null);
                } else {
                    const def = if (sess.module_path) |mp|
                        std.fs.path.stem(mp)
                    else if (sess.swm_path) |sp|
                        std.fs.path.stem(sp)
                    else
                        "untitled";
                    dlg.openForSave(.project, sessFileMode(sess), cfg, def, null);
                }
            },
            // THE SOUNDS SWITCH (I.2d): IT's instrument/sample mode.
            // The flag itself is one bool the player re-reads per note
            // trigger, so the flip needs no device cycle — and neither
            // direction needs a confirm gate, because flipping to
            // SAMPLES only PARKS the I## list (the writer keeps parked
            // instruments in the file). What it does need is receipts,
            // and one INTENT gate: landing on INSTRUMENTS with nothing
            // to name offers the 1:1 seed on a second ENTER.
            .ins_mode => if (sess.module) |m| {
                var sbuf: [120]u8 = undefined;
                if (was_seed and m.flags.instruments and m.instrumentCount() == 0 and
                    m.sampleCount() > 0)
                {
                    // the offer's second ENTER: one I## per P##
                    seedInstruments(allocator, sess, st, engine, rig, sid_ok, audio_ok);
                } else if (!m.flags.instruments) {
                    m.flags.instruments = true;
                    sess.dirty = true;
                    st.dirty = true;
                    if (m.instrumentCount() == 0 and m.sampleCount() > 0) {
                        st.confirm_seed_until = st.frame_no + hud.CONFIRM_FRAMES;
                        st.setStatusImportant(std.fmt.bufPrint(&sbuf, "INSTRUMENT MODE, no I## yet - ENTER again seeds I01-I{X:0>2}, one per sample", .{m.sampleCount()}) catch "INSTRUMENT MODE - ENTER again seeds I## 1:1");
                    } else if (m.instrumentCount() == 0) {
                        st.setStatus("INSTRUMENT MODE - no I## yet: [+I##] on the instruments page makes one");
                    } else {
                        st.setStatus(std.fmt.bufPrint(&sbuf, "INSTRUMENT MODE - the ins column names I## ({d} back in play)", .{m.instrumentCount()}) catch "INSTRUMENT MODE");
                    }
                } else {
                    m.flags.instruments = false;
                    sess.dirty = true;
                    st.dirty = true;
                    // the rack's button row just lost [+I##]: a focus may
                    // be standing on the slot that stopped being drawn
                    if (st.rack_btn >= st.rackBtnCount())
                        st.rack_btn = @intCast(st.rackBtnCount() - 1);
                    if (m.instrumentCount() > 0) {
                        st.setStatus(std.fmt.bufPrint(&sbuf, "SAMPLE MODE - {d} I## parked, not deleted (saved with the file; switch back anytime)", .{m.instrumentCount()}) catch "SAMPLE MODE - I## parked, not deleted");
                    } else {
                        st.setStatus("SAMPLE MODE - the ins column plays P## raw");
                    }
                }
            },
            // THE SIDS TABLE. The MODEL switch cycles off > 8580 > 6581
            // > off; the PAN switch walks its five stops. Both are
            // reversible — a parked chip keeps its columns' bytes — so
            // neither needs a confirm gate, only a receipt. ENTER is the
            // FORWARD walk; the `.cycled` arm below is the same two
            // moves with a direction (X.6, s59).
            .chip0, .chip1, .chip2, .chip3 => cycleChipModel(
                allocator,
                sess,
                st,
                engine,
                rig,
                sid_ok,
                audio_ok,
                projview.widChip(id).?,
                1,
            ),
            .pan0, .pan1, .pan2, .pan3 => stepChipPan(
                allocator,
                sess,
                st,
                engine,
                rig,
                sid_ok,
                audio_ok,
                projview.widChip(id).?,
                1,
                true, // ENTER walks whole stops, as it always has
            ),
            .syn0, .syn1, .syn2, .syn3 => cycleDustSlot(
                allocator,
                sess,
                st,
                engine,
                rig,
                sid_ok,
                audio_ok,
                projview.widSyn(id).?,
            ),
            .dusk0, .dusk1, .dusk2, .dusk3, .dusk4, .dusk5, .dusk6, .dusk7 => cycleDuskSlot(
                allocator,
                sess,
                st,
                engine,
                rig,
                sid_ok,
                audio_ok,
                projview.widDusk(id).?,
            ),
            .quality => stepQuality(sess, st, engine, sid_ok, audio_ok, 1),
            .export_wav => openExportPopup(sess, st),
            .export_swm => switch (swmVerb(sess)) {
                // no SID half at all — say what would make one
                .none => st.setStatus("no SID half here: switch a SID chip on, or load a .swm"),
                // DUET: the SD columns become a module (the gate that
                // can still fail, with its reason)
                .export_sd => {
                    const chips = exportChipCount(sess.rig);
                    if (sess.swi_pool.count() > swexport.instCap(chips)) {
                        var eb: [112]u8 = undefined;
                        st.setStatus(std.fmt.bufPrint(&eb, "EXPORT: pool is {d} " ++
                            "instruments - a {d}SID SID-Wizard caps at {d}", .{
                            sess.swi_pool.count(), chips, swexport.instCap(chips),
                        }) catch "EXPORT: pool over SID-Wizard's cap");
                    } else {
                        const def = if (sess.proj_path) |pp|
                            std.fs.path.stem(pp)
                        else if (sess.module_path) |mp|
                            std.fs.path.stem(mp)
                        else
                            "untitled";
                        dlg.openForSave(.swm, sessFileMode(sess), cfg, def, sessSwmExt(sess));
                    }
                },
                // CO-PLAY: the SID half already IS a module — the same
                // intent is reached by writing it somewhere new (which
                // is also how you stop editing a file you opened from
                // a shared/vendored directory)
                .save_swm => {
                    const def = if (sess.swm_path) |sp| std.fs.path.stem(sp) else "untitled";
                    dlg.openForSave(.swm, sessFileMode(sess), cfg, def, sessSwmExt(sess));
                },
            },
            // the 'o' key's twin (m64, s39): the button opens ANY
            // supported file, not just .zon — one OPEN, one meaning
            .open => dlg.openFor(.any, sessFileMode(sess), cfg),
            // X.5 — THE PAIRING VERB, and its inverse in the same cell.
            // OPEN replaces since X.4, so this is the only road into
            // co-play: the dialog opens narrowed to the half this
            // session lacks, and `add_coplay` tells `applyOpen` to KEEP
            // what is already loaded.
            .coplay => {
                if (sess.module != null and sess.sw_module != null) {
                    dropCoplayGuest(allocator, sess, st, engine, rig, sid_ok, audio_ok);
                } else if (sess.sw_module != null) {
                    sess.add_coplay = true;
                    dlg.openFor(.module, sessFileMode(sess), cfg);
                    st.setStatus("CO-PLAY: pick the IT song - it will set the tempo for both");
                } else if (sess.rig.activeCount() > 0) {
                    // either/or, said where the gesture is, not after
                    // the dialog has been navigated
                    st.setStatus("CO-PLAY: switch this project's own SID chips off first - " ++
                        "the SIDS table on the PROJECT page does it");
                } else if (sess.module == null) {
                    st.setStatus("CO-PLAY needs a song first - NEW IT, or OPEN one");
                } else {
                    sess.add_coplay = true;
                    dlg.openFor(.swm, sessFileMode(sess), cfg);
                    st.setStatus("CO-PLAY: pick the SID module - .swm .sws .swt .swq");
                }
            },
            .home_rig => moveRigHome(allocator, sess, st, engine, rig, sid_ok, audio_ok),
            else => {},
        },
        .edit_begin => |id| switch (@as(projview.Wid, @enumFromInt(id))) {
            .name => st.proj_form.startEdit(sess.module.?.name),
            .author => st.proj_form.startEdit(st.author),
            // the [SWM] session's own pair — the 40-char info field's
            // two halves (s79); they only exist where `sess.module` is
            // null, which is why they are not the two above
            .sw_name => if (sess.sw_module) |sm|
                st.proj_form.startEdit(swmod.infoTitle(&sm.header)),
            .sw_author => if (sess.sw_module) |sm|
                st.proj_form.startEdit(swmod.infoAuthor(&sm.header)),
            else => {},
        },
        .text_commit => |id| switch (@as(projview.Wid, @enumFromInt(id))) {
            .name => {
                const m = sess.module.?;
                m.name = m.arena.allocator().dupe(u8, st.proj_form.editText()) catch m.name;
                sess.dirty = true;
                st.dirty = true;
            },
            .author => {
                sess.setAuthor(st.proj_form.editText());
                st.author = sess.author_buf[0..sess.author_len];
                sess.dirty = true;
                st.dirty = true;
            },
            // THE MODULE'S OWN 40 CHARACTERS. Both halves write the one
            // field, `AUTHOR:TITLE` — and ONLY a typed key ever reaches
            // here, which is what keeps every file nobody edited
            // byte-identical (a field that is merely SPLIT for display
            // cannot change its own padding).
            .sw_name => if (sess.sw_module) |sm| {
                var ab: [40]u8 = undefined;
                const a = swmod.infoAuthor(&sm.header);
                const n = @min(a.len, ab.len);
                @memcpy(ab[0..n], a[0..n]);
                swmod.setInfo(&sm.header, ab[0..n], st.proj_form.editText());
                swmDirtyReceipt(sess, st, "NAME");
            },
            .sw_author => if (sess.sw_module) |sm| {
                var tb: [40]u8 = undefined;
                const t = swmod.infoTitle(&sm.header);
                const n = @min(t.len, tb.len);
                @memcpy(tb[0..n], t[0..n]);
                swmod.setInfo(&sm.header, st.proj_form.editText(), tb[0..n]);
                swmDirtyReceipt(sess, st, "AUTHOR");
            },
            else => {},
        },
        .num_commit => |nc| switch (@as(projview.Wid, @enumFromInt(nc.id))) {
            // u8 stores; the player re-reads them on the next play-start
            .speed => {
                sess.module.?.speed = @intCast(std.math.clamp(nc.val, 1, 255));
                sess.dirty = true;
                st.dirty = true;
            },
            .tempo => {
                sess.module.?.tempo = @intCast(std.math.clamp(nc.val, 31, 255));
                sess.dirty = true;
                st.dirty = true;
            },
            .it_chans => setItCols(allocator, sess, st, engine, rig, sid_ok, audio_ok, @intCast(@min(nc.val, 255))),
            .chan_hop => setChanHop(sess, st, @intCast(@min(nc.val, 255))),
            .pat_hop => setPatHop(sess, st, @intCast(@min(nc.val, 255))),
            .sw_speed => setSwHeaderNum(sess, st, engine, .fspeed, @intCast(@min(nc.val, 255))),
            .sw_hilite => setSwHeaderNum(sess, st, engine, .highlight, @intCast(@min(nc.val, 255))),
            .sw_ptnlen => setSwHeaderNum(sess, st, engine, .ptnlen, @intCast(@min(nc.val, 255))),
            else => {},
        },
        .num_adjust => |na| switch (@as(projview.Wid, @enumFromInt(na.id))) {
            .speed => {
                const m = sess.module.?;
                m.speed = @intCast(std.math.clamp(@as(i32, m.speed) + na.delta, 1, 255));
                sess.dirty = true;
                st.dirty = true;
            },
            .tempo => {
                const m = sess.module.?;
                m.tempo = @intCast(std.math.clamp(@as(i32, m.tempo) + na.delta, 31, 255));
                sess.dirty = true;
                st.dirty = true;
            },
            .it_chans => setItCols(
                allocator,
                sess,
                st,
                engine,
                rig,
                sid_ok,
                audio_ok,
                @intCast(std.math.clamp(@as(i32, sess.rig.it_channels) + na.delta, 1, 64)),
            ),
            .chan_hop => setChanHop(sess, st, @intCast(std.math.clamp(
                @as(i32, sess.chan_hop) + na.delta,
                1,
                project.MAX_HOP,
            ))),
            .pat_hop => setPatHop(sess, st, @intCast(std.math.clamp(
                @as(i32, sess.pat_hop) + na.delta,
                1,
                project.MAX_HOP,
            ))),
            // the SHIFT+arrow half of the module's three header numbers
            // (the LSDJ rule — every value on this page answers them)
            .sw_speed, .sw_hilite, .sw_ptnlen => |_| if (sess.sw_module) |sm| {
                const which: SwHeaderNum = switch (@as(projview.Wid, @enumFromInt(na.id))) {
                    .sw_speed => .fspeed,
                    .sw_hilite => .highlight,
                    else => .ptnlen,
                };
                const cur: i32 = switch (which) {
                    .fspeed => sm.header.fspeed,
                    .highlight => sm.header.highlight,
                    .ptnlen => sm.header.default_pattern_len,
                };
                setSwHeaderNum(sess, st, engine, which, cur + na.delta);
            },
            else => {},
        },
        // X.6 — THE SWITCHES ARE VALUES TOO (s59, m64). A MODEL or a PAN
        // is a number you dial, not a verb you fire, and every other
        // number on this page already answers to SHIFT+arrows: the sign
        // says which way the ring walks, the magnitude how coarsely
        // (left/right fine, up/down a whole stop). ENTER keeps its
        // forward walk — same two functions, `dir` = +1.
        .cycled => |cy| switch (@as(projview.Wid, @enumFromInt(cy.id))) {
            .chip0, .chip1, .chip2, .chip3 => cycleChipModel(
                allocator,
                sess,
                st,
                engine,
                rig,
                sid_ok,
                audio_ok,
                projview.widChip(cy.id).?,
                if (cy.delta >= 0) 1 else -1,
            ),
            .pan0, .pan1, .pan2, .pan3 => stepChipPan(
                allocator,
                sess,
                st,
                engine,
                rig,
                sid_ok,
                audio_ok,
                projview.widChip(cy.id).?,
                if (cy.delta >= 0) 1 else -1,
                @abs(cy.delta) >= 10,
            ),
            .quality => stepQuality(
                sess,
                st,
                engine,
                sid_ok,
                audio_ok,
                if (cy.delta >= 0) 1 else -1,
            ),
            // XIII: an ARM switch has two stops, so either direction is
            // the same flip — the LSDJ rule (s59) says it must answer
            // SHIFT+arrows all the same, and it does.
            .syn0, .syn1, .syn2, .syn3 => cycleDustSlot(
                allocator,
                sess,
                st,
                engine,
                rig,
                sid_ok,
                audio_ok,
                projview.widSyn(cy.id).?,
            ),
            .dusk0, .dusk1, .dusk2, .dusk3, .dusk4, .dusk5, .dusk6, .dusk7 => cycleDuskSlot(
                allocator,
                sess,
                st,
                engine,
                rig,
                sid_ok,
                audio_ok,
                projview.widDusk(cy.id).?,
            ),
            else => {},
        },
    }
    // the press may have parked a chip (its PAN just left the screen) or
    // woken one (its PAN is back): what the next frame DRAWS as focused
    // has to be reachable too, not only what the next key sees
    st.proj_form.setHidden(projview.hiddenMask(st));
    return true;
}

fn runSession(
    comptime FE: type,
    fe: *FE,
    allocator: std.mem.Allocator,
    sess: *Session,
    start_page: hud.Page,
    start_viz: hud.Viz,
    start_bars: hud.BarStyle,
    model: sid_eng.Model,
    grid: hud.Grid,
    km_in: keymap.Keymap,
    keys_path: ?[]const u8,
    start_help: bool,
    start_logo: bool,
    start_play: bool,
    start_open: bool,
    start_len: bool,
    start_newsw: bool,
    start_undo: bool,
    start_export: bool,
    start_savereport: bool,
    export_state: exportedit.Phase,
    start_bounce: bool,
    bounce_state: bounceedit.Phase,
    start_fx: ?fxpick.Kind,
    start_swi: bool,
    start_smp: bool,
    start_pcm: bool,
    pcm_edited: bool,
    start_chords: bool,
    start_tempo: bool,
    start_seed: bool,
    start_import: ?[]const u8,
    start_ins_page: ?insedit.SubPage,
    start_dust_face: ?dustedit.Face,
    start_dusk_face: ?duskedit.Face,
    start_split: bool,
    start_col_view: hud.ColView,
    /// --page mixfx2: which pair of FX towers the page opens on (M32)
    start_fx_face: u8,
) !void {
    var km = km_in; // mutable: reload_keys re-reads the layout live
    // the frontend (terminal raw-mode stack / SDL window) is already up;
    // the session owns only the SHARED render pair at the frontend's grid
    var cols: usize = fe.cols;
    var rows: usize = fe.rows;

    var frame = try movy.Frame.init(allocator, @intCast(cols), @intCast(rows * 2));
    defer frame.deinit();

    var canvas = try canvas_mod.TextCanvas.init(allocator, cols, rows);
    defer canvas.deinit();

    // SID rig: one SID (8580 default for SW content, --sid-model
    // overrides) + the frame lanes. Engine + rig OUTLIVE content
    // reloads — the file dialog swap only rebuilds the players around
    // the persistent chip.
    const engine = try allocator.create(sid_eng.SidEngine);
    defer allocator.destroy(engine);
    engine.* = sid_eng.SidEngine.init(SAMPLE_RATE);
    defer engine.deinit();
    var sid_ok = true;
    sess.sid_model = model; // boot-resolved (CLI > .zon > 8580)
    // ... and the SAMPLING KNOB the same way (s64): the rig arrives
    // carrying the project's choice, or the default, or what
    // --sid-quality said. Every chip this session ever builds is built
    // with it — buildGraph reads the same field.
    _ = engine.addSid(model, @enumFromInt(@intFromEnum(sess.rig.quality))) catch {
        sid_ok = false;
    };
    const rig = try allocator.create(swrig.SidRig);
    defer allocator.destroy(rig);
    rig.* = .{};

    // the players live on the audio thread once the device starts; they
    // must exist (and be registered) before audio.start(), and every
    // reload stops the device before touching them (applyOpen)
    try buildGraph(allocator, sess, engine, rig, sid_ok);
    defer teardownGraph(allocator, sess, engine, rig, sid_ok);
    // the DUST rack outlives every content swap (the FX rack's rule),
    // so it is freed with the SESSION and not with the graph
    defer if (sess.dust) |d| {
        d.deinit();
        allocator.destroy(d);
        sess.dust = null;
    };
    // loop-local mirrors of the graph — refreshed after every applyOpen
    var player_inst: ?*pl.Player = sess.player_inst;
    var sw_player: ?*swplayer.SwPlayer = sess.sw_player;

    // audio: keep running for the whole session; UI talks to it via atomics only
    var audio_ok = true;
    audio.start(SAMPLE_RATE) catch {
        audio_ok = false;
    };
    defer if (audio_ok) audio.stop();

    var st = hud.State{
        .kitty = fe.hasReleases(),
        .audio_rate = if (audio_ok) audio.actualRate() else 0,
        .grid = grid,
    };
    st.viz = start_viz;
    st.bar_style = start_bars;
    st.proj_form.widgets = &projview.FORM_WIDGETS;
    syncStateContent(&st, sess, rig, sid_ok);
    // ... and when the cockpit is the FIRST screen (a launch that named
    // no file — main's `page_set` rule), the cursor starts on OPEN
    // rather than on the untitled song's NAME: the ▸ hint under it is
    // the one sentence a fresh session needs, and the first ENTER is
    // the file dialog. AFTER syncStateContent, which installs the form
    // for the session's shape and resets its focus with it.
    if (start_page == .project and sess.module_path == null and
        sess.swm_path == null and sess.proj_path == null and !sess.dirty)
        st.proj_form.focus = projview.focusOf(st.proj_form.widgets, .open);
    // syncStateContent picked the content default (co-play -> unity);
    // the CLI's resolved choice (--view, or that same default) wins
    // at boot — but never a grid the content can't show
    st.grid = if (sess.sw_module == null) .it else grid;
    syncPattern(&st);

    // visualizer scratch state (peaks, FFT, smoothing) — heap, it's chunky
    const vstate = try allocator.create(vizview.VizState);
    defer allocator.destroy(vstate);
    vstate.* = .{};
    st.help_open = start_help;
    if (start_help) st.help_page = helpview.pageIndexFor(st.page());
    st.newsw_popup = start_newsw;
    st.len_popup = start_len;
    // the twin follows the live key's rule exactly: the cursor on an
    // SW column means the popup is the PHRASE face (the column IS the
    // pattern) — a pure .swm grid boots with the cursor on one
    if (start_len) {
        if (swTrackOfCursor(&st)) |trk| {
            if (trk < swmod.MAX_TRACKS) st.len_sw = @intCast(trk);
        }
    }
    st.undo_popup = start_undo;
    if (start_export) {
        openExportPopup(sess, &st);
        exportTwinPhase(&st, export_state);
    }
    // M39's twin (--page bounce): the synthesized face — ptydrive
    // drives the REAL popup with real keys (alt+b, ^b) instead
    if (start_bounce) {
        bounceTwinOpen(&st, sess.module);
        bounceTwinPhase(&st, bounce_state);
    }
    // VIII.5: the report a save of THIS file would have put up — the
    // interactive twin of `--dump-screen --page savereport`, so ptydrive
    // can drive CLEAR ALL without saving anything first
    if (start_savereport) {
        const nm: []const u8 = if (sess.module_path) |p|
            std.fs.path.basename(p)
        else if (sess.swm_path) |p| std.fs.path.basename(p) else "untitled";
        openSaveReport(allocator, sess, &st, nm);
    }
    // --page fx: the picker's own twin. It shows the LIST (the cell
    // under a fresh boot's cursor is empty, so the live ENTER lands on
    // the same top row); the keypress road itself is ptydrive's job.
    if (start_fx) |k| {
        st.fxpick = .{ .kind = k };
        st.fx_popup = true;
    }
    // --import-src: THE IMPORT's picker, opened exactly the way the
    // button opens it — same loader, same borrow, same ESC frees it
    if (start_import) |ipath|
        openImportPicker(allocator, sess, &st, rig, sid_ok, ipath);
    // --page seed: +I##'s own picker, live (ptydrive drives ENTER)
    if (start_seed) itiSeedOpen(&st);
    st.split = start_split;
    st.col_view = start_col_view;
    st.fx_face = @min(start_fx_face, fxedit.N_FACES - 1);
    if (start_swi and st.swiSel() != null) {
        st.ins_focus = .editor; // --page swi: land inside the instrument
        swiedit.refocus(&st.swi_ed, st.swiSel().?);
    }
    if (start_smp) selectFirstSample(&st); // --page smp: inside the sample
    if (start_pcm) { // --page pcm: M40's popup, REAL — ptydrive drives it
        selectFirstSample(&st);
        pcmOpen(allocator, sess, &st);
        if (pcm_edited and st.pcm_popup) {
            pcmApplyOp(sess, &st, .reverse);
            pcmApplyOp(sess, &st, .{ .fade_out = .{ .ms = 500, .shape = .lin } });
        }
    }
    if (start_ins_page) |sub| selectFirstInstrument(&st, sub); // --ins-page
    if (start_dust_face) |face| { // --dust-face (XIII.b)
        syncDustToState(&st, sess);
        selectFirstDust(&st, face);
    }
    if (start_dusk_face) |face| { // --dusk-face (XIV)
        syncDuskToState(&st, sess);
        selectFirstDusk(&st, face);
    }
    if (start_chords and st.swm != null) {
        // --page chords: first W## selected, THE CHORD FACE focused
        const wbase = st.sidBase() + st.sid_pool.len;
        if (wbase < st.insCount()) {
            st.ins_sel = wbase;
            st.ins_focus = .chords;
        }
    }
    // --page tempo (s80): the song face with THE TEMPO PANE focused —
    // the mirrors ride the ordinary per-frame sync before the first draw
    if (start_tempo and st.swm != null) st.seq_on_tempo = true;
    buildKeyHint(&st, &km);

    // the file dialog + its config (shared favorites, last dirs)
    var cfg = configm.load(allocator);
    defer cfg.deinit();
    var dlg = filedialog.FileDialog{ .gpa = allocator };
    defer dlg.deinit();
    // SPACE in the dialog plays the highlighted file (the preview PCM
    // outlives every graph rebuild — it belongs to the UI, not a player)
    var aud = Audition{};
    defer aud.deinit(allocator);
    // M39: a bounce in flight or a preview held at quit dies with the
    // session (the run first — its job owns the bigger graph)
    defer bounceFreeBufs(allocator, sess);
    defer bounceFreeRun(allocator, sess);
    // M40: the surgery's copies die with the session too — .quit and
    // Ctrl+C end the loop without any close handler running
    defer pcmFreeBufs(allocator, sess);
    if (start_open) dlg.openFor(.any, sessFileMode(sess), &cfg);

    // a tracker loads stopped; --play restores the player behavior
    // (autostart on launch) — F1/F2 are always one key away
    if (start_play) {
        if (player_inst) |p| p.playing.store(true, .release);
        if (sw_player) |p| p.playing.store(true, .release);
    }

    // start on the requested screen (jam mode follows the transition)
    st.syncFaces();
    if (start_page != st.page()) {
        const old = st.page();
        st.setPage(start_page);
        pageTransitions(&st, rig, engine, sid_ok, old);
    }

    // non-kitty terminals never send key releases: auto gate-off deadlines
    // per SW note value (frame numbers; 0 = inactive, ~1/3 s hold)
    var jam_hold: [96]u64 = @splat(0);

    // beat-row glow pulse state ('g' toggles the effect; envelopes are
    // computed every frame so toggling on lands mid-song without a pop)
    var pulse_buf: [1024]f32 = undefined; // ~11 ms RMS window off the tap
    var prev_lvl: [67]f32 = @splat(0);
    var prev_trig: [67]u8 = @splat(0); // player note-trigger counters
    var prev_play_row: usize = std.math.maxInt(usize);

    // the pink footer clock: anchored on the device's free-running frame
    // counter at transport edges (UI-side bookkeeping only — the audio
    // thread is untouched). F5/F6/rewind zero it, F7 resumes carry.
    var play_t_carry: u64 = 0; // frames accumulated across pause/resume
    var play_t_anchor: u64 = 0; // device frames when playing last began
    var prev_playing = false;

    // bare launch = the D U E T splash over the fresh template's
    // chrome, ~3 s; any key skips. The caller decides (the template
    // means content is never null here); --page logo forces it.
    var logo_until: u64 = if (start_logo) logoview.LOGO_FRAMES else 0;
    // decode the mask once, splash or not: since s60 the cockpit wears
    // the same logotype as a WATERMARK, and a session that skipped the
    // splash must not be the one session without it (`catch {}` — a
    // tracker that cannot decode its own PNG still runs, it just has no
    // logo, exactly as `--help` treats it)
    logoview.init(allocator) catch {};

    var next_deadline: i128 = std.time.nanoTimestamp();
    // THE CPU METER's UI half (s64) — the audio thread publishes raw
    // counters, this keeps the ballistics and lives exactly as long as
    // the session does.
    var load_meter: audio.load_mod.Meter = .{};
    var quit = false;
    while (!quit) {
        next_deadline += FRAME_NS;

        // ---- frontend upkeep: the terminal's ~2.5 s resize poll (one
        // ioctl — m64's "nothing slowed down unnecessarily"), or the
        // GUI's scripted-harness key injection (frontend/*.zig)
        fe.pump(st.frame_no);

        // ---- input: drain everything pending (non-blocking)
        while (try fe.next()) |fev| {
            switch (fev) {
                .quit => quit = true,
                .resize => |sz| {
                    // grid change (terminal resize / window resize / font
                    // step): build the new SHARED pair first — an error
                    // exits with the old stack intact and alive for the
                    // defers — then the frontend rebuilds its own end
                    // (Screen+DiffOutput, or pixel texture + letterbox);
                    // the next frame repaints every cell either way
                    const nframe = try movy.Frame.init(allocator, @intCast(sz.cols), @intCast(sz.rows * 2));
                    errdefer nframe.deinit();
                    var ncanvas = try canvas_mod.TextCanvas.init(allocator, sz.cols, sz.rows);
                    errdefer ncanvas.deinit();
                    try fe.applyResize(allocator, sz.cols, sz.rows);
                    frame.deinit();
                    canvas.deinit();
                    frame = nframe;
                    canvas = ncanvas;
                    cols = sz.cols;
                    rows = sz.rows;
                },
                .key => |k| {
                    if (k.event == .Release) {
                        // jam gate-off on key release (kitty protocol) —
                        // fan out to both engines (no-op on the idle one);
                        // the pattern page jams too (JAM mode + edit previews)
                        if ((st.page() == .instruments or st.page() == .pattern) and
                            k.type == .Char and k.sequence.len > 0)
                        {
                            if (jamSemitone(std.ascii.toLower(k.sequence[0]))) |semi| {
                                const swn = jamNoteVal(st.jam_octave, semi);
                                rig.jam.pushNoteOff(swn);
                                if (player_inst) |p| p.jamPush(false, itJamNote(swn), 0);
                                // ... and DUST (XIII), which this fan-out
                                // had never included: under the kitty
                                // protocol the RELEASE is the only thing
                                // that ends a jammed note (the timeout
                                // road is the legacy terminal's), so a
                                // SYN note held its gate until the next
                                // note or F8. Each slot's ring compares
                                // the note against the one it holds, so a
                                // release meant for another key is free.
                                if (sess.dust) |d| {
                                    for (&d.slots) |*sl| sl.pushNoteOff(itJamNote(swn));
                                }
                                // ... and DUSK (XIV), the same fan-out:
                                // a release ends the newest held
                                // instance and its ADSR carries the tail
                                if (sess.dusk) |d| {
                                    for (&d.slots) |*sl| sl.pushNoteOff(itJamNote(swn));
                                }
                            }
                        }
                        continue;
                    }
                    // the file dialog swallows everything while open;
                    // Ctrl+C stays the emergency exit
                    if (dlg.open) {
                        if (k.type == .CtrlC) {
                            quit = true;
                            continue;
                        }
                        const dlg_act = dlg.handleKey(k, &cfg, &st);
                        // SPACE: play the highlighted file where it lies
                        if (dlg_act == .audition)
                            auditionRequest(allocator, sess, &st, engine, rig, sid_ok, &aud, &jam_hold, dlg.pickedPath());
                        if (dlg_act == .closed) {
                            auditionRelease(sess, &st, rig, &aud, &jam_hold);
                            sess.load_into = null; // ESC spends the per-slot LOAD too
                        }
                        if (dlg_act == .picked) {
                            auditionRelease(sess, &st, rig, &aud, &jam_hold);
                            if (dlg.save_mode) {
                                if (dlg.ctx == .swm) {
                                    // .swm save mode serves both SWM verbs
                                    // (see swmVerb): a duet BUILDS, a
                                    // co-play/SWM session WRITES its module
                                    switch (swmVerb(sess)) {
                                        .export_sd => applyExportSwm(allocator, sess, &st, dlg.pickedPath()),
                                        .save_swm => applySwmSaveAs(allocator, sess, &st, dlg.pickedPath()),
                                        .none => {},
                                    }
                                } else if (dlg.ctx == .swi) {
                                    // the SWI editor's first save picks a file
                                    applySwiSaveAs(allocator, sess, &st, dlg.pickedPath());
                                } else if (dlg.ctx == .module) {
                                    // [IT] SAVE AS (s42): the bare .it,
                                    // adopted as the session's file
                                    applyItSaveAs(allocator, sess, &st, dlg.pickedPath());
                                } else {
                                    // SAVE picked a target — no graph rebuild
                                    applySave(allocator, sess, &st, dlg.pickedPath());
                                }
                            } else if (dlg.ctx == .import) {
                                // THE IMPORT (s45): this file is read for
                                // parts, not opened — nothing about the
                                // session changes until ENTER in the picker
                                openImportPicker(allocator, sess, &st, rig, sid_ok, dlg.pickedPath());
                            } else {
                                applyOpen(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, dlg.pickedPath());
                                player_inst = sess.player_inst;
                                sw_player = sess.sw_player;
                                // a load while ON the instruments page must
                                // re-enter jam mode (rig was rebuilt .off)
                                if (st.page() == .instruments)
                                    pageTransitions(&st, rig, engine, sid_ok, .pattern);
                            }
                        }
                        continue;
                    }
                    // THE SAVE REPORT (VIII.5): modal, and FIRST — it
                    // arrives on top of whatever the save was pressed
                    // from, so the keys under it must stay covered.
                    if (st.save_popup) {
                        if (k.event == .Release) continue;
                        const was_armed = st.frame_no < st.save_confirm_until;
                        st.save_confirm_until = 0; // any other key disarms
                        // ^Z/^Y reach THROUGH the modal, because the
                        // receipt face promises them by name — and
                        // `undoScope` hands them the `.patterns` stack
                        // while this popup stands, so they take back the
                        // button and nothing else. The report refreshes
                        // after, or it would describe a world that just
                        // changed under it.
                        if (movyToInKey(k)) |ik| {
                            if (km.action(ik)) |act| switch (act) {
                                .undo, .redo => {
                                    undoStep(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, if (act == .undo) .undo else .redo);
                                    player_inst = sess.player_inst;
                                    sw_player = sess.sw_player;
                                    st.save_report = savereport.build(allocator, sess.module, sess.sw_module);
                                    st.save_cleared = 0;
                                    st.save_scroll = 0;
                                    continue;
                                },
                                else => {},
                            };
                        }
                        switch (k.type) {
                            .Escape, .CtrlC => st.save_popup = false,
                            .Up => st.save_scroll -|= 1,
                            .Down => st.save_scroll = @min(
                                st.save_scroll + 1,
                                st.save_report.n_listed -| 1,
                            ),
                            .PageUp => st.save_scroll -|= 8,
                            .PageDown => st.save_scroll = @min(
                                st.save_scroll + 8,
                                st.save_report.n_listed -| 1,
                            ),
                            .Home => st.save_scroll = 0,
                            .End => st.save_scroll = st.save_report.n_listed -| 1,
                            .Enter => {
                                // the popup opens under the hand that
                                // just pressed ^S, and ENTER is a very
                                // close key — so CLEAR ALL arms first
                                // (the NEW-family gate; ^Z is still the
                                // safety net behind it)
                                if (!st.save_report.any()) {
                                    st.save_popup = false;
                                } else if (was_armed) {
                                    clearAllUnplaced(allocator, sess, &st, engine, rig, sid_ok, &audio_ok);
                                    player_inst = sess.player_inst;
                                    sw_player = sess.sw_player;
                                } else {
                                    st.save_confirm_until = st.frame_no + hud.CONFIRM_FRAMES;
                                    st.setStatusImportant("CLEAR ALL: ENTER again empties them (^Z takes it back)");
                                }
                            },
                            else => {},
                        }
                        continue;
                    }
                    // X.7 — THE SW FORMAT PICKER (s59): modal, four
                    // rows, and the ROW is the answer. The NEW-family
                    // gate lives HERE and not on the button, because
                    // opening a chooser destroys nothing — the ENTER
                    // that picks a format is the press that discards
                    // the session, so that is the one that must ask.
                    // Moving the cursor disarms it (the same discipline
                    // projNav keeps): the confirm belongs to the row it
                    // was given for.
                    if (st.newsw_popup) {
                        if (k.event != .Press) continue;
                        const was_confirm = st.frame_no < st.confirm_new_until;
                        st.confirm_new_until = 0;
                        switch (k.type) {
                            .Escape, .CtrlC => st.newsw_popup = false,
                            .Up => st.newsw_sel -|= 1,
                            .Down => st.newsw_sel = @min(
                                st.newsw_sel + 1,
                                swmod.MAX_CHIPS - 1,
                            ),
                            .Enter => {
                                const chips: usize = @as(usize, st.newsw_sel) + 1;
                                var mb: [96]u8 = undefined;
                                var eb: [8]u8 = undefined;
                                const msg = std.fmt.bufPrint(&mb, "NEW {s}: unsaved changes - " ++
                                    "ENTER again discards them", .{
                                    swExtUpperBuf(chips, &eb),
                                }) catch "NEW SW TUNE: unsaved changes - ENTER again discards them";
                                if (newGateOk(sess, &st, was_confirm, .new_swm, msg)) {
                                    st.newsw_popup = false;
                                    newSwmSession(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, model, chips);
                                    // NEW rebuilds the whole graph: the
                                    // loop's mirrors must never outlive
                                    // it (the co-play NEW segfault)
                                    player_inst = sess.player_inst;
                                    sw_player = sess.sw_player;
                                }
                            },
                            else => {},
                        }
                        continue;
                    }
                    // THE BOUNCE popup (M18): fully modal, first among
                    // the popups. Repeats flow through (held SH+arrows
                    // sweep the length); releases do not.
                    if (st.export_popup) {
                        if (k.event == .Release) continue;
                        // ... but a repeat only sweeps a NUMBER. Held on
                        // one of the three RINGS (s59) it would spin
                        // ROOM/FMT/WRITE many times a second and stop
                        // wherever the finger came off — a switch is a
                        // decision, not a drag. The checklist keeps its
                        // repeats: walking 24 strips is a cursor move.
                        if (k.event != .Press and !st.exp.in_stems and
                            st.exp.form.focused().kind == .cycle) continue;
                        if (movyToFormKey(k)) |fk| {
                            const fr: u32 = @truncate(st.frame_no);
                            if (st.exp.key(fk, fr)) |eff| switch (eff) {
                                .close => st.export_popup = false,
                                .start => {
                                    // the moment of truth stops the band
                                    transportStop(rig, player_inst, sw_player, sess.dust, sess.dusk);
                                    startExport(allocator, sess, &st);
                                },
                                .abort => abortExport(allocator, sess, &st),
                            };
                        }
                        continue;
                    }
                    // THE BLOCK BOUNCE popup (M39): the same modal law.
                    // Repeats flow only into SLOT (walking 255 slots is
                    // a cursor move); the small rings are decisions.
                    if (st.bounce_popup) {
                        if (k.event == .Release) continue;
                        if (k.event != .Press and st.bnc.phase == .preview and
                            st.bnc.form.focused().kind == .cycle and
                            @as(bounceedit.Wid, @enumFromInt(st.bnc.form.focused().id)) != .slot)
                            continue;
                        if (movyToFormKey(k)) |fk| {
                            const fr: u32 = @truncate(st.frame_no);
                            if (st.bnc.key(fk, fr)) |eff| switch (eff) {
                                .close => bounceClose(allocator, sess, &st),
                                .rerender => startBounceJob(allocator, sess, &st),
                                .audition => bounceAudition(allocator, sess, &st, &aud, &jam_hold),
                                .write_wav => bounceWriteWav(sess, &st),
                                .write_slot => {
                                    bounceWriteSlot(allocator, sess, &st, engine, rig, sid_ok, &audio_ok);
                                    player_inst = sess.player_inst;
                                    sw_player = sess.sw_player;
                                },
                            };
                            bounceSyncSlotName(sess, &st);
                        }
                        continue;
                    }
                    // M40 THE SAMPLE SURGERY's popup — fully modal.
                    // ^Z is ROUTED INSIDE (GOTCHAS s54: any key a popup
                    // advertises has to be) and means the popup's own
                    // undo: pop the newest op, replay the rest.
                    if (st.pcm_popup) {
                        if (k.event == .Release) {
                            // JAM's true holds (kitty): releasing the
                            // key that started the RINGING note lets it
                            // go — an older key's late release must not
                            // kill the newer note (mono, last wins)
                            if (st.pcm.jam and k.type == .Char and k.sequence.len == 1) {
                                if (jamSemitone(std.ascii.toLower(k.sequence[0]))) |semi| {
                                    const note = patedit.pianoNote(st.jam_octave, semi);
                                    if (aud.sw_note != 0 and swhy.mapNote(note) == aud.sw_note)
                                        auditionRelease(sess, &st, rig, &aud, &jam_hold);
                                }
                            }
                            continue;
                        }
                        // repeats sweep the ms number; in JAM a held
                        // key is a held note, not a retrigger drum roll
                        if (k.event != .Press and
                            (st.pcm.jam or st.pcm.form.focused().kind != .num))
                            continue;
                        if (k.type == .CtrlChar and k.sequence.len == 1 and k.sequence[0] == 'z') {
                            pcmUndoOp(sess, &st);
                            continue;
                        }
                        if (movyToFormKey(k)) |fk| {
                            const fr: u32 = @truncate(st.frame_no);
                            if (st.pcm.key(fk, fr)) |eff| switch (eff) {
                                .close => pcmClose(allocator, sess, &st),
                                .apply_op => |op| pcmApplyOp(sess, &st, op),
                                .undo_op => pcmUndoOp(sess, &st),
                                .jam_note => |semi| pcmAudition(allocator, sess, &st, &aud, &jam_hold, patedit.pianoNote(st.jam_octave, semi)),
                                .jam_cut => if (sess.player_inst) |p|
                                    p.jamPush(false, pl.JAM_CUT_PREVIEW, 0),
                                .octave => |d| st.jam_octave = if (d < 0)
                                    (if (st.jam_octave > 0) st.jam_octave - 1 else 0)
                                else
                                    @min(st.jam_octave + 1, 7),
                                .save => {
                                    pcmSave(allocator, sess, &st, engine, rig, sid_ok, &audio_ok);
                                    player_inst = sess.player_inst;
                                    sw_player = sess.sw_player;
                                },
                            };
                        }
                        continue;
                    }
                    // the help popup swallows input; help key / ESC close
                    if (st.help_open) {
                        if (k.type == .Escape or k.type == .CtrlC) {
                            st.help_open = false;
                        } else if (k.type == .Left) {
                            st.help_page = if (st.help_page == 0)
                                helpview.N_PAGES - 1
                            else
                                st.help_page - 1;
                            st.help_scroll = 0; // a new page starts at its top
                        } else if (k.type == .Right) {
                            st.help_page = (st.help_page + 1) % helpview.N_PAGES;
                            st.help_scroll = 0;
                        } else if (k.type == .Up or k.type == .Down or
                            k.type == .PageUp or k.type == .PageDown or
                            k.type == .Home or k.type == .End)
                        {
                            // a page taller than the window SCROLLS rather
                            // than drawing through its own border (the
                            // 18-row budget nothing used to enforce)
                            const max = helpview.maxScroll(&canvas, &st, &km);
                            st.help_scroll = switch (k.type) {
                                .Up => st.help_scroll -| 1,
                                .Down => @min(st.help_scroll + 1, max),
                                .PageUp => st.help_scroll -| 8,
                                .PageDown => @min(st.help_scroll + 8, max),
                                .Home => 0,
                                else => max,
                            };
                        } else if (movyToInKey(k)) |ik| {
                            if (km.action(ik)) |act| {
                                if (act == .help) st.help_open = false;
                            }
                        }
                        continue;
                    }
                    // the undo history (modal, but ^Z/^Y keep working
                    // through it — watching the HEAD move IS the point)
                    if (st.undo_popup) {
                        const rows_shown: usize = 14;
                        const n = st.undo_view.recs.len;
                        switch (k.type) {
                            .Escape, .CtrlC => st.undo_popup = false,
                            // UP/DN walk the SELECTION; the scroll follows
                            // it (the HEAD line can share the window, so
                            // the follow margin is one row generous)
                            .Up => {
                                st.undo_sel -|= 1;
                                if (st.undo_sel < st.undo_scroll) st.undo_scroll = st.undo_sel;
                            },
                            .Down => {
                                st.undo_sel = @min(st.undo_sel + 1, n -| 1);
                                if (st.undo_sel - st.undo_scroll >= rows_shown - 1)
                                    st.undo_scroll = st.undo_sel - (rows_shown - 2);
                            },
                            // ENTER travels the HEAD to the line (II.1);
                            // the popup STAYS — watching it move is the point
                            .Enter => if (n > 0) {
                                undoTravel(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, n - 1 - st.undo_sel);
                                player_inst = sess.player_inst;
                                sw_player = sess.sw_player;
                            },
                            else => if (movyToInKey(k)) |ik| {
                                if (km.action(ik)) |act| switch (act) {
                                    .undo, .redo => {
                                        undoStep(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, if (act == .undo) .undo else .redo);
                                        player_inst = sess.player_inst;
                                        sw_player = sess.sw_player;
                                    },
                                    .undo_list, .help => st.undo_popup = false,
                                    else => {},
                                };
                            },
                        }
                        continue;
                    }
                    // GO TO PATTERN (modal): type a number, ENTER lands
                    // on it. Nothing is edited, so there is no cycle and
                    // no gate — it is navigation with a keypad.
                    if (st.goto_popup) {
                        switch (k.type) {
                            .Escape => st.goto_popup = false,
                            .Enter => {
                                if (st.goto_entry_n > 0) {
                                    // HEX, like the number it is about to
                                    // match on screen (s48)
                                    const v = std.fmt.parseInt(u32, st.goto_entry[0..st.goto_entry_n], 16) catch 0;
                                    if (st.goto_sw) |trk8| {
                                        // the SW flavour: 1-based, into
                                        // ONE column's phrase
                                        const trk: usize = trk8;
                                        if (st.swm) |sm| {
                                            var gb: [64]u8 = undefined;
                                            var lb: [8]u8 = undefined;
                                            if (v >= 1 and v <= sm.patterns.len) {
                                                st.swm_ptns[trk] = v - 1;
                                                st.follow = false;
                                                st.cursor_row = 0;
                                                syncPattern(&st);
                                                st.setStatus(std.fmt.bufPrint(&gb, "{s}: pattern {X:0>2} of {X:0>2}", .{
                                                    swColLabel(sm, trk, &lb), v, sm.patterns.len,
                                                }) catch "");
                                            } else {
                                                st.setStatus(std.fmt.bufPrint(&gb, "no phrase {X} - the module has 01-{X:0>2}", .{
                                                    v, sm.patterns.len,
                                                }) catch "no such phrase");
                                            }
                                        }
                                    } else if (v < st.n_patterns) {
                                        st.pattern_idx = v;
                                        st.goto_last = @intCast(v); // ^G ENTER comes back here
                                        st.follow = false;
                                        st.cursor_row = 0;
                                        syncPattern(&st);
                                        reportPattern(&st);
                                    } else {
                                        var gb: [56]u8 = undefined;
                                        st.setStatus(std.fmt.bufPrint(&gb, "no pattern {X} - the song has {X}", .{
                                            v, st.n_patterns,
                                        }) catch "no such pattern");
                                    }
                                }
                                st.goto_popup = false;
                            },
                            .Backspace => {
                                st.goto_fresh = false; // editing it, not replacing it
                                st.goto_entry_n -|= 1;
                            },
                            .Char => {
                                // a-f are digits here too (s48) — the field
                                // types in the base the screen reads in
                                if (k.sequence.len == 1 and
                                    ordedit.hexDigit(k.sequence[0]) != null)
                                {
                                    // the FIRST digit replaces what was
                                    // remembered; the rest append
                                    if (st.goto_fresh) {
                                        st.goto_fresh = false;
                                        st.goto_entry_n = 0;
                                    }
                                    if (st.goto_entry_n < 3) {
                                        st.goto_entry[st.goto_entry_n] = k.sequence[0];
                                        st.goto_entry_n += 1;
                                    }
                                }
                            },
                            // LSDJ nudges on the pending value, exactly as
                            // the length popup does it — the same gesture
                            // deserves the same fingers
                            .ShiftLeft, .ShiftRight, .ShiftUp, .ShiftDown => {
                                st.goto_fresh = false;
                                // the COARSE nudge is one hex digit since
                                // s48 ($10, not 10): in a field that reads
                                // hex, a decimal ten steps 40 -> 4A, which
                                // is a step nobody aimed for
                                const delta: i32 = switch (k.type) {
                                    .ShiftLeft => -1,
                                    .ShiftRight => 1,
                                    .ShiftUp => 0x10,
                                    else => -0x10,
                                };
                                // the SW flavour counts 1..N (phrases),
                                // the IT one 0..N-1 (patterns)
                                const sw_n: ?i32 = if (st.goto_sw != null)
                                    (if (st.swm) |sm| @intCast(sm.patterns.len) else null)
                                else
                                    null;
                                const fallback: i32 = if (st.goto_sw) |trk|
                                    @intCast(@min(st.swm_ptns[@min(trk, swmod.MAX_TRACKS - 1)] + 1, 127))
                                else
                                    @intCast(st.pattern_idx);
                                const cur: i32 = if (st.goto_entry_n > 0)
                                    std.fmt.parseInt(i32, st.goto_entry[0..st.goto_entry_n], 16) catch fallback
                                else
                                    fallback;
                                const lo: i32 = if (sw_n != null) 1 else 0;
                                const hi: i32 = if (sw_n) |n| n else @intCast(st.n_patterns -| 1);
                                const nv: u16 = @intCast(std.math.clamp(cur + delta, lo, hi));
                                const s = std.fmt.bufPrint(&st.goto_entry, "{X}", .{nv}) catch unreachable;
                                st.goto_entry_n = s.len;
                            },
                            else => {},
                        }
                        continue;
                    }
                    // THE OPS PICKER (XII.3): modal like its siblings —
                    // it takes the WHOLE keyboard, which is what lets it
                    // spend bare letters on a filter while the grid
                    // underneath keeps every letter it owns
                    if (opsKey(allocator, sess, &st, rig, k)) continue;
                    // ... and its twin on the SWM song face (s72)
                    if (seqPickKey(sess, &st, k)) continue;
                    // pattern-length popup (modal): digit entry, ENTER
                    // applies through the device-stopped cycle
                    // THE FX PICKER (IV.5): fully modal, the popup order
                    if (st.fx_popup) {
                        if (k.event == .Release) continue;
                        switch (k.type) {
                            // ESC out of a DRILLED list climbs back to the
                            // one it came from; from the top it closes
                            .Escape => if (st.fxpick.back) |b|
                                fxPickBack(&st, b)
                            else {
                                st.fx_popup = false;
                            },
                            .Up => fxpick.move(&st.fxpick, FX_VIS, .up),
                            .Down => fxpick.move(&st.fxpick, FX_VIS, .down),
                            .PageUp => fxpick.move(&st.fxpick, FX_VIS, .page_up),
                            .PageDown => fxpick.move(&st.fxpick, FX_VIS, .page_down),
                            .Home => fxpick.move(&st.fxpick, FX_VIS, .home),
                            .End => fxpick.move(&st.fxpick, FX_VIS, .end),
                            .Enter => {
                                const sel = fxpick.selected(&st.fxpick);
                                if (sel.drill) |sub| {
                                    // a family row: ENTER walks IN, ESC out
                                    fxPickDrill(sess, &st, sub);
                                } else {
                                    st.fx_popup = false;
                                    fxPickCommit(sess, &st, rig, player_inst, &jam_hold, sel);
                                }
                            },
                            else => {},
                        }
                        continue;
                    }
                    // THE IMPORT's picker (s45): modal like the FX one.
                    // ENTER does NOT close it — one module usually has
                    // more than one instrument worth taking (m64), and
                    // the receipt names each landing as it happens.
                    if (st.import_popup) {
                        if (k.event == .Release) continue;
                        const n_ins = if (sess.import_src) |m| m.view().count() else 0;
                        const vis = insview.importVisible(rows);
                        switch (k.type) {
                            .Escape, .CtrlC => closeImportPicker(sess, &st, rig, &aud, &jam_hold),
                            .Up => insimport.move(&st.import, n_ins, vis, .up),
                            .Down => insimport.move(&st.import, n_ins, vis, .down),
                            .PageUp => insimport.move(&st.import, n_ins, vis, .page_up),
                            .PageDown => insimport.move(&st.import, n_ins, vis, .page_down),
                            .Home => insimport.move(&st.import, n_ins, vis, .home),
                            .End => insimport.move(&st.import, n_ins, vis, .end),
                            // the audition octave has BOTH roads (m64,
                            // s46): the tracker's own brackets, and the
                            // file dialog's Shift+arrows — this popup
                            // and that one are the same gesture with two
                            // sources, so the hands that learned one
                            // already know the other
                            .ShiftUp => auditionOctave(&st, 1),
                            .ShiftDown => auditionOctave(&st, -1),
                            .Enter => {
                                applyImport(allocator, sess, &st, engine, rig, sid_ok, &audio_ok);
                                player_inst = sess.player_inst;
                                sw_player = sess.sw_player;
                            },
                            .Char => if (k.sequence.len == 1) switch (k.sequence[0]) {
                                // SPACE plays it where it lies (the file
                                // dialog's own rule — every letter here
                                // could have been a filter, and this list
                                // has none, so the space bar stays free)
                                ' ' => importAudition(allocator, sess, &st, engine, rig, sid_ok, &aud, &jam_hold),
                                // ... and the tracker's own octave keys
                                // pick the pitch it plays at (m64, s46):
                                // the list has no text entry, so the
                                // brackets mean here what they mean
                                // everywhere else
                                '[' => auditionOctave(&st, -1),
                                ']' => auditionOctave(&st, 1),
                                // the switch belongs to the SW kind: a
                                // sample has nothing to bring but itself
                                'c', 'C' => if (sess.import_src) |m| switch (m) {
                                    .swm => st.import.with_chords = !st.import.with_chords,
                                    .it => {},
                                },
                                else => {},
                            },
                            else => {},
                        }
                        continue;
                    }
                    // +I##'s SEED PICKER (the VIII refinements): the same
                    // list keys as THE IMPORT one above, over OUR OWN
                    // samples. ENTER does close it — one press of the
                    // button makes one instrument, and the slot it fills
                    // is the one the title named.
                    if (st.seed_popup) {
                        if (k.event == .Release) continue;
                        const n_smp = st.pcmSlotCount();
                        const vis = insview.importVisible(rows);
                        switch (k.type) {
                            .Escape, .CtrlC => {
                                auditionRelease(sess, &st, rig, &aud, &jam_hold);
                                st.seed_popup = false;
                                st.setStatus("+I##: cancelled - nothing was created");
                            },
                            .Up => insimport.move(&st.seed, n_smp, vis, .up),
                            .Down => insimport.move(&st.seed, n_smp, vis, .down),
                            .PageUp => insimport.move(&st.seed, n_smp, vis, .page_up),
                            .PageDown => insimport.move(&st.seed, n_smp, vis, .page_down),
                            .Home => insimport.move(&st.seed, n_smp, vis, .home),
                            .End => insimport.move(&st.seed, n_smp, vis, .end),
                            .ShiftUp => auditionOctave(&st, 1),
                            .ShiftDown => auditionOctave(&st, -1),
                            .Enter => {
                                if (st.seedSel()) |si| {
                                    auditionRelease(sess, &st, rig, &aud, &jam_hold);
                                    st.seed_popup = false;
                                    itiSeedCommit(
                                        allocator,
                                        sess,
                                        &st,
                                        engine,
                                        rig,
                                        sid_ok,
                                        &audio_ok,
                                        @intCast(si + 1),
                                    );
                                    // the commit cycles the graph, so the
                                    // loop's own handles have to be reread
                                    player_inst = sess.player_inst;
                                    sw_player = sess.sw_player;
                                }
                            },
                            .Char => if (k.sequence.len == 1) switch (k.sequence[0]) {
                                ' ' => if (st.seedSel()) |si| {
                                    const m = sess.module.?;
                                    var lb: [16]u8 = undefined;
                                    const nm = m.samples[si].name;
                                    auditionPcmPreview(
                                        allocator,
                                        sess,
                                        &st,
                                        &aud,
                                        &jam_hold,
                                        &m.samples[si],
                                        if (itf.nameIsBlank(nm))
                                            (std.fmt.bufPrint(&lb, "P{X:0>2}", .{si + 1}) catch "P??")
                                        else
                                            nm,
                                    );
                                },
                                '[' => auditionOctave(&st, -1),
                                ']' => auditionOctave(&st, 1),
                                else => {},
                            },
                            else => {},
                        }
                        continue;
                    }
                    if (st.len_popup) {
                        // the SW face targets the CURSOR COLUMN's phrase;
                        // its rails are the FORMAT's (248), not the IT
                        // grid's 200 — and its "current" is that phrase
                        const sw_len_max: i32 = if (st.len_sw != null) @intCast(swmod.ROWS_CAP) else 200;
                        const cur_rows: i32 = if (st.len_sw) |trk| blk: {
                            const sm = sess.sw_module orelse break :blk @intCast(st.n_rows);
                            const pidx = st.swm_ptns[@min(trk, swmod.MAX_TRACKS - 1)];
                            if (pidx >= sm.patterns.len) break :blk @intCast(st.n_rows);
                            break :blk @intCast(sm.patterns[pidx].len());
                        } else @intCast(st.n_rows);
                        switch (k.type) {
                            .Escape => st.len_popup = false,
                            .Enter => {
                                if (st.len_entry_n > 0) {
                                    const v = std.fmt.parseInt(u16, st.len_entry[0..st.len_entry_n], 16) catch 0;
                                    const new_rows: u16 = @intCast(std.math.clamp(@as(i32, v), 1, sw_len_max));
                                    if (st.len_sw) |trk| {
                                        applySwPatternLength(sess, &st, trk, new_rows);
                                    } else {
                                        applyPatternLength(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, new_rows);
                                        player_inst = sess.player_inst;
                                        sw_player = sess.sw_player;
                                    }
                                }
                                st.len_popup = false;
                            },
                            .Backspace => st.len_entry_n -|= 1,
                            .Char => {
                                if (k.sequence.len == 1 and st.len_entry_n < 3 and
                                    ordedit.hexDigit(k.sequence[0]) != null)
                                {
                                    st.len_entry[st.len_entry_n] = k.sequence[0];
                                    st.len_entry_n += 1;
                                }
                            },
                            // LSDJ nudges on the pending value; ENTER applies
                            .ShiftLeft, .ShiftRight, .ShiftUp, .ShiftDown => {
                                const delta: i32 = switch (k.type) {
                                    .ShiftLeft => -1,
                                    .ShiftRight => 1,
                                    .ShiftUp => 0x10, // one hex digit (s48)
                                    .ShiftDown => -0x10,
                                    else => unreachable,
                                };
                                const cur: i32 = if (st.len_entry_n > 0)
                                    std.fmt.parseInt(i32, st.len_entry[0..st.len_entry_n], 16) catch cur_rows
                                else
                                    cur_rows;
                                const nv: u16 = @intCast(std.math.clamp(cur + delta, 1, sw_len_max));
                                const s = std.fmt.bufPrint(&st.len_entry, "{X}", .{nv}) catch unreachable;
                                st.len_entry_n = s.len;
                            },
                            else => {},
                        }
                        continue;
                    }
                    // cockpit text editing claims ESC (revert) before the
                    // global quit — Ctrl+C always quits
                    if (k.type == .Escape and st.page() == .project and
                        st.proj_form.editing)
                    {
                        _ = st.proj_form.key(.esc);
                        continue;
                    }
                    // ... and so does the SWI editor (the chord face
                    // included): ESC is its way back to the rack, not
                    // a step toward quitting
                    if (k.type == .Escape and st.page() == .instruments and
                        st.ins_focus != .rack)
                    {
                        st.ins_focus = .rack;
                        continue;
                    }
                    // quit is a TWO-PRESS gate (m64): ESC or the quit key
                    // arms, the second press exits, any other key disarms.
                    // Ctrl+C stays the immediate emergency exit.
                    if (k.type == .CtrlC) {
                        quit = true;
                        continue;
                    }
                    const quit_armed = st.frame_no < st.confirm_quit_until;
                    if (k.event == .Press) st.confirm_quit_until = 0;
                    // any key that is not '+' disarms the MAKE-A-PATTERN
                    // gate — what you SEE is what the next press does
                    // (the ESC-ambush rule from session 10). '=' is '+'
                    // unshifted, so both spellings of the key hold it.
                    if (k.event == .Press and st.confirm_pat_until != 0 and
                        !(k.type == .Char and k.sequence.len == 1 and
                            (k.sequence[0] == '+' or k.sequence[0] == '=')))
                        st.confirm_pat_until = 0;
                    if (k.type == .Escape) {
                        if (k.event != .Press) continue; // a held ESC never quits
                        // THE MARK (XII): ESC is always the way out of a
                        // block, and it takes precedence over the quit
                        // gate — the ESC-ambush rule says what you SEE
                        // is what the key does, and a marked block is
                        // the most visible thing on the screen.
                        if (st.page() == .pattern and st.sel.on) {
                            st.sel.clear();
                            st.setStatus("unmarked");
                            continue;
                        }
                        if (quit_armed) {
                            quit = true;
                        } else {
                            st.confirm_quit_until = st.frame_no + hud.CONFIRM_FRAMES;
                            st.setStatusImportant("press again to quit");
                        }
                        continue;
                    }
                    // splash: any other key dismisses it (and is consumed)
                    if (st.frame_no < logo_until and k.event == .Press) {
                        logo_until = 0;
                        continue;
                    }
                    // instruments screen: Shift+SPACE is SILENCE, from
                    // either half (m64 — a test note on an instrument
                    // whose table never gates off had no way to stop).
                    // Only a kitty-protocol terminal can report it: a
                    // legacy one sends the same single 0x20 byte, which
                    // is why the test note also expires on its own.
                    if (st.page() == .instruments and k.type == .Char and
                        k.event == .Press and k.sequence.len == 1 and
                        k.sequence[0] == ' ' and k.shift)
                    {
                        insKillNotes(sess, &st, rig, player_inst, &jam_hold);
                        continue;
                    }
                    // editor focus: in EDIT the FIELD takes its alphabet
                    // (hex or digits, the name's text, 'g'/'z') — WHICH
                    // editor is decided by what the rack names. In JAM
                    // (s102) the chain runs ONLY while the cursor is on
                    // a TEXT field — m64's exception: a name or a macro
                    // label keeps its whole alphabet in both modes,
                    // SPACE included. Everywhere else JAM's piano takes
                    // the printables, one block down.
                    if (st.page() == .instruments and st.ins_focus == .editor and
                        k.type == .Char and k.sequence.len == 1 and
                        (st.edit_mode or insTextFocus(sess, &st)))
                    {
                        if (k.event != .Press) {
                            // held keys: swallow what would type
                            if (swiTarget(sess, &st) != null or
                                smpTarget(sess, &st) != null or
                                itiTarget(sess, &st) != null or
                                dustTarget(sess, &st) != null or
                                duskTarget(sess, &st) != null) continue;
                        } else if (swiEditChar(sess, &st, k.sequence[0]) or
                            smpEditChar(sess, &st, k.sequence[0]) or
                            itiEditChar(sess, &st, k.sequence[0], k.shift) or
                            dustEditChar(sess, &st, k.sequence[0], k.shift) or
                            duskEditChar(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, k.sequence[0]))
                        {
                            continue;
                        }
                    }
                    // ... and THE CHORD FACE's own alphabet (IV.4) —
                    // EDIT only: in JAM the hex keys are piano keys
                    if (st.page() == .instruments and st.ins_focus == .chords and
                        k.type == .Char and k.sequence.len == 1 and st.edit_mode)
                    {
                        if (k.event != .Press) continue; // no held typing
                        if (chordChar(sess, &st, k.sequence[0])) continue;
                    }
                    // THE JAM SWITCH (s102, m64's strict ruling): SPACE
                    // arms and disarms the piano on the WORK pages, and
                    // while JAM is ON every printable key on this page
                    // is the piano's — any focus, any face, any zone
                    // (the one exception was consumed above: a TEXT
                    // field under the cursor keeps its whole alphabet
                    // in both modes, SPACE included). JAM OFF is just
                    // as absolute: the keys are the page's own — the
                    // fields their hex, the keymap its verbs, so
                    // 'i'/'o' reach the dialogs from EVERY row, because
                    // the piano no longer shadows them. The old
                    // always-on rack piano and the strip/syn jam
                    // islands (s28, XIII.b) died into this one law; the
                    // LOAD button row and the empty rack still let
                    // every key through, exactly as before
                    // (`jamSelPlayable` keeps them out). A printable
                    // that is no piano key falls through to the keymap
                    // — SPACE toggles back, ;/' walk the rack, [ ]
                    // move the octave.
                    if (st.page() == .instruments and !st.edit_mode and
                        k.type == .Char and
                        st.jamSelPlayable() and
                        k.sequence.len > 0 and
                        jamSemitone(std.ascii.toLower(k.sequence[0])) != null)
                    {
                        if (k.event != .Press) continue; // Repeat = held note
                        const semi = jamSemitone(std.ascii.toLower(k.sequence[0])).?;
                        jamPianoOn(sess, &st, rig, player_inst, &jam_hold, st.kitty, semi);
                        continue;
                    }
                    // M40 THE SAMPLE SURGERY's direct key: 'a' with a
                    // P## selected opens the PCM ops popup from ANY
                    // focus — 'a' is no piano key, so it lands here in
                    // JAM mode too, and in EDIT mode the editor chain
                    // above only keeps it from us inside the NAME
                    // field, where typing wins. [EDIT] in the button
                    // row is the same door wearing a label.
                    if (st.page() == .instruments and
                        k.event == .Press and k.type == .Char and
                        k.sequence.len == 1 and
                        (k.sequence[0] == 'a' or k.sequence[0] == 'A') and
                        st.smpSelIdx() != null)
                    {
                        pcmOpen(allocator, sess, &st);
                        continue;
                    }
                    // pattern page (the editor, m64's session-11 model):
                    // EDIT routes printable chars through the field
                    // router — each field consumes exactly its own input
                    // alphabet and everything else stays a hotkey; JAM
                    // mode jams the piano rows like the instruments
                    // page. SPACE toggles (keymap: jam_toggle).
                    if (st.page() == .pattern and k.type == .Char and
                        k.sequence.len == 1)
                    {
                        // NOTE FADE's key is '~' — and kitty reports
                        // shift+'`' as the BASE '`' plus the flag
                        // (GOTCHAS § movy), which would type NOTE OFF.
                        // Fold the pair at the bridge (itiEditChar's
                        // rule) so both spellings reach the router as
                        // '~'; a legacy terminal sends the byte itself.
                        const ch: u8 = if (k.shift and k.sequence[0] == '`')
                            '~'
                        else
                            k.sequence[0];
                        if (st.edit_mode) {
                            if (k.event != .Press) {
                                // held keys repeat: swallow what would
                                // type, let the rest fall through (the
                                // command path blocks repeats itself)
                                if (patternCharCaptured(&st, sess, ch)) continue;
                            } else if (patternEditChar(&st, sess, rig, player_inst, &jam_hold, st.kitty, ch)) {
                                continue;
                            }
                        } else if (st.jamSelPlayable()) {
                            // (s102: the raw `< insCount()` here was the
                            // ins-page guard's stale twin — JAM mode went
                            // mute whenever the rack selection was a D##
                            // or K##, even over that synth's own column)
                            if (jamSemitone(std.ascii.toLower(ch))) |semi| {
                                if (k.event != .Press) continue; // held note
                                jamPianoOn(sess, &st, rig, player_inst, &jam_hold, st.kitty, semi);
                                continue;
                            }
                        }
                    }
                    // plain cursor keys auto-repeat where they move a
                    // cursor: kitty-protocol terminals report held keys
                    // as Repeat events (legacy input arrives as repeated
                    // Press and needs no help). Ctrl/Shift+arrows are
                    // their own KeyTypes so they stay press-only — as do
                    // all commands and the viz arrows (a mode cycle, not
                    // a cursor).
                    const cursor_repeat = switch (k.type) {
                        .Up, .Down, .Left, .Right => switch (st.page()) {
                            .pattern, .song, .song_swm, .instruments => true,
                            // BOTH console faces, by the one predicate:
                            // naming `.mixer` here left the FX pages
                            // press-only the day they existed (s65)
                            else => screens.isConsole(st.page()),
                        },
                        // the CHANNEL HOP is a cursor move too, so it
                        // repeats where it is one — and ONLY there
                        // (the pattern grid and the console's strip
                        // walk): everywhere else ^arrows change
                        // SCREEN, which must never fire twice off one
                        // press
                        .CtrlLeft, .CtrlRight => st.page() == .pattern or
                            screens.isConsole(st.page()),
                        else => false,
                    };
                    // ... and so does a HELD NUDGE inside an editor
                    // (m64: dragging a loop marker by 256 frames a press
                    // is a lot of presses). Only there: Shift+arrows on
                    // the pattern page TRANSPOSE, which is not a thing
                    // to hold down.
                    const nudge_repeat = switch (k.type) {
                        .ShiftUp, .ShiftDown, .ShiftLeft, .ShiftRight => (st.page() == .instruments and
                            st.ins_focus == .editor) or
                            // ... and on the song screen, where dragging
                            // a pan across the field is the same gesture
                            (st.page() == .song and st.song.panel == .channels) or
                            // ... and on the cockpit's PAN switch, which
                            // is that same drag wearing the SIDS table's
                            // chrome (s59). ONLY there: the MODEL switch
                            // beside it rebuilds the audio graph per
                            // step and the numbers above it jump by tens
                            // — neither is a thing to hold down.
                            (st.page() == .project and
                                projview.widIsPan(st.proj_form.focused().id)) or
                            // ... and on the console — either face —
                            // where a held coarse nudge SWEEPS a fader,
                            // a band or a send
                            screens.isConsole(st.page()),
                        // holding '+' or '-' on a console knob is the
                        // same sweep in fine steps (the mixer page has
                        // no typing, so a repeating Char is never a
                        // typed run here)
                        .Char => screens.isConsole(st.page()) and k.sequence.len > 0 and
                            switch (k.sequence[0]) {
                                '+', '=', '-', '_' => true,
                                else => false,
                            },
                        else => false,
                    };
                    // ... and so does BROWSING PATTERNS. '+'/'-' walk a
                    // list that can be two hundred long, so holding one
                    // has to work the way holding an arrow does. It is
                    // the only COMMAND that repeats, so the test is on
                    // the resolved action rather than the key type — and
                    // the pattern-MAKING gate below stays press-only, or
                    // a held '+' at the end of the song would grow it
                    // once a frame.
                    const browse_repeat = k.event != .Press and
                        st.page() == .pattern and !st.help_open and
                        !st.len_popup and !st.goto_popup and !st.undo_popup and
                        if (movyToInKey(k)) |ik| blk: {
                            const a = km.action(ik) orelse break :blk false;
                            break :blk a == .pattern_next or a == .pattern_prev or
                                a == .pattern_hop_next or a == .pattern_hop_prev;
                        } else false;
                    if (k.event != .Press and
                        !(cursor_repeat or nudge_repeat or browse_repeat)) continue;
                    // ENTER on a pickable pattern field = THE FX PICKER
                    // (IV.5) — before the nav switch, so no page hotkey
                    // can shadow the one key m64's design names
                    // ... and on an INS number it JUMPS to that
                    // instrument (VII.3) — the same key, a different
                    // field, tried first because the picker declines
                    // .ins anyway and this reads in plan order
                    // ... but a block that is still FOLLOWING claims the
                    // key first (XII): ENTER holds the mark where it
                    // stands, and the cursor goes back to being free.
                    // It is the one gesture that has to outrank the
                    // picker, because it is the way OUT of a state the
                    // whole grid is currently wearing.
                    if (k.type == .Enter and k.event == .Press and
                        st.page() == .pattern and st.sel.following)
                    {
                        st.sel.lock();
                        var mb: [72]u8 = undefined;
                        const g = st.selGrid();
                        st.setStatus(if (st.sel.rect(g)) |r|
                            std.fmt.bufPrint(&mb, "MARK held: {d} ROWS x {d} CH", .{
                                r.rows(), r.chans(),
                            }) catch "MARK held"
                        else
                            "MARK held");
                        continue;
                    }
                    if (k.type == .Enter and k.event == .Press and
                        st.page() == .pattern and
                        (insJump(sess, &st) or openFxPicker(sess, &st))) continue;
                    // THE ALT ARROWS (IX.3/IX.4) — resolved through the
                    // KEYMAP like every other command, but dispatched
                    // HERE, ahead of the nav switch, for the reason the
                    // picker above jumps the queue: alt rides as a FLAG
                    // on an ordinary arrow and every page's nav handler
                    // switches on the key TYPE alone, so `patternNav`
                    // would eat an Alt+Up as a plain cursor move and the
                    // command road would never see it.
                    if (k.alt and k.event == .Press) {
                        if (movyToInKey(k)) |ik| {
                            if (km.action(ik)) |act| {
                                if (altArrow(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, act, &km))
                                    continue;
                            }
                        }
                    }
                    // screen-local structural keys, then configurable actions
                    const consumed = switch (st.page()) {
                        .pattern => patternShiftEdit(&st, sess, rig, player_inst, &jam_hold, k) or
                            patternRowVerbs(sess, &st, k) or
                            patternNav(&st, k),
                        .song => songNav(allocator, sess, &st, player_inst, sw_player, engine, rig, sid_ok, &audio_ok, k, cols),
                        .song_swm => swmSongNav(sess, &st, k),
                        .instruments => (st.ins_focus == .editor and
                            (swiEditNav(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, &dlg, &cfg, k) or
                                smpEditNav(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, &dlg, &cfg, k) or
                                itiEditNav(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, &dlg, &cfg, k) or
                                dustEditNav(sess, &st, k) or
                                duskEditNav(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, k))) or
                            (st.ins_focus == .chords and chordNav(sess, &st, k)) or
                            (st.ins_focus == .rack and
                                insNav(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, k, &dlg, &cfg)),
                        .visualizer => vizNav(&st, k),
                        .project => projNav(allocator, &st, sess, &dlg, &cfg, engine, rig, sid_ok, &audio_ok, model, k),
                        .mixer => mixerNav(sess, &st, player_inst, k),
                        .mixer_fx => fxNav(sess, &st, player_inst, k),
                    };
                    if (consumed) {
                        // projNav's NEW rebuilds the whole graph — the
                        // loop mirrors must never outlive it (the co-play
                        // NEW segfault: freed Player/SwPlayer snapshots
                        // read one frame later). Refresh on every consumed
                        // nav key; two pointer copies is free.
                        player_inst = sess.player_inst;
                        sw_player = sess.sw_player;
                        continue;
                    }
                    // Repeats never reach COMMANDS — with one exception,
                    // and it needs saying twice because the gate above
                    // is not the only one: everything before this point
                    // is screen-local nav (which is why the cursor and
                    // nudge repeats never came this far), and browsing
                    // patterns is the one repeatable thing that lives in
                    // the KEYMAP instead. Letting it past the first gate
                    // and not this one is exactly the shape of the bug
                    // m64 hit: held '+' did nothing at all.
                    if (k.event != .Press and !browse_repeat) continue;
                    if (movyToInKey(k)) |ik| {
                        // the strict law's receipt (s102): a piano key
                        // pressed with JAM off, owning no keymap verb,
                        // would otherwise die in silence — the one
                        // thing the screen may not do. Keys the keymap
                        // owns ('i'/'o'/';'/'\'') keep their verbs,
                        // receipt-free.
                        if (km.action(ik) == null and st.page() == .instruments and
                            st.edit_mode and k.type == .Char and k.sequence.len > 0 and
                            jamSemitone(std.ascii.toLower(k.sequence[0])) != null and
                            st.jamSelPlayable())
                        {
                            st.setStatus("the piano is off - SPACE turns JAM on");
                            continue;
                        }
                        if (km.action(ik)) |act| switch (act) {
                            .play_start => {
                                // VIII.4: an empty orderlist has no song
                                // to start. Say so — the SW half of a
                                // co-play has its own lists and still
                                // runs, so only a lone IT side refuses.
                                if (sw_player == null and itPlacesNothing(sess)) {
                                    st.setStatusImportant(EMPTY_ORDERS_MSG);
                                    continue;
                                }
                                st.follow = true;
                                // clock to 0:00 even when already playing
                                play_t_carry = 0;
                                play_t_anchor = audio.state.frames.load(.monotonic);
                                transportStart(player_inst, sw_player);
                            },
                            // IT's F7 = play from mark. On the SONG
                            // screen the mark is the selected order —
                            // the arranging gesture, since what you
                            // want to hear is the transition INTO the
                            // section you are looking at. Everywhere
                            // else it keeps meaning "carry on".
                            .play_resume => {
                                if (sw_player == null and itPlacesNothing(sess)) {
                                    st.setStatusImportant(EMPTY_ORDERS_MSG);
                                    continue;
                                }
                                st.follow = true;
                                if (st.page() == .song and player_inst != null) {
                                    play_t_carry = 0;
                                    play_t_anchor = audio.state.frames.load(.monotonic);
                                    const p = player_inst.?;
                                    p.order_request.store(@intCast(st.song.order + 1), .release);
                                    p.playing.store(true, .release);
                                    if (sw_player) |sp| { // co-play stays deterministic
                                        sp.reset_request.store(true, .release);
                                        sp.playing.store(true, .release);
                                    }
                                } else transportResume(player_inst, sw_player);
                            },
                            .play_pattern => {
                                st.follow = true;
                                play_t_carry = 0;
                                play_t_anchor = audio.state.frames.load(.monotonic);
                                if (player_inst) |p| {
                                    p.pattern_request.store(@intCast(st.pattern_idx + 1), .release);
                                    p.playing.store(true, .release);
                                    // co-play: the SWM side loops ITS half
                                    // of the view too — F6 means "play
                                    // what I am looking at", both engines
                                    // (and it is exactly as deterministic
                                    // as the old restart-from-the-top)
                                    if (sw_player) |sp| swPatternLoopRequest(&st, sp);
                                } else if (sw_player) |sp| {
                                    // pure SWM: loop the on-screen
                                    // combination — SID-Wizard's columns
                                    // ARE the patterns, so F6's unit is
                                    // the set of phrases you see
                                    swPatternLoopRequest(&st, sp);
                                    var fb: [64]u8 = undefined;
                                    st.setStatus(swComboText(&st, "F6: looping", &fb));
                                } else transportStart(null, sw_player);
                            },
                            .stop => {
                                // F8 IS THE PANIC KEY (m64, s83): it
                                // stops the transport AND kills every
                                // sounding thing — the PCM jam (a long
                                // one-shot used to ring on to its end),
                                // the SID jam, the chips' registers and
                                // every armed DUST slot. The UI's own
                                // note-hold bookkeeping goes with them,
                                // or a key released afterwards would
                                // send a note-off to a voice that is
                                // already gone.
                                transportStop(rig, player_inst, sw_player, sess.dust, sess.dusk);
                                @memset(&jam_hold, 0);
                                st.setStatus("STOPPED - all sound off");
                            },
                            .rewind => {
                                play_t_carry = 0;
                                play_t_anchor = audio.state.frames.load(.monotonic);
                                transportRewind(rig, player_inst, sw_player, sess.dust, sess.dusk);
                            },
                            // TAB = the NOTES, SHIFT+TAB = the SOUNDS —
                            // and standing on either one, both flip to
                            // the other. Two keys for the one pair of
                            // screens you live in; the list is for
                            // going somewhere else.
                            .screen_next, .screen_prev => {
                                // M27: on the RACK, TAB cycles the
                                // sections (I##/P##/S##/W##) and only
                                // walks off the end back to the pattern
                                // grid — one continuous loop, so VII.3's
                                // "TAB will just go right there" still
                                // holds from the last section and
                                // SHIFT+TAB reaches it from the first.
                                // With one section it behaves exactly as
                                // it always did.
                                const old = st.page();
                                const fwd = act == .screen_next;
                                if (st.page() == .instruments and st.ins_focus == .rack and
                                    rackSectionStep(&st, if (fwd) 1 else -1))
                                {
                                    // the rack turned its own page
                                } else if (mixTabStep(&st, fwd)) {
                                    // ... and the console turned its own
                                    // (M32): the strips, FX 1/2, FX 2/2,
                                    // and out — the rack's cycle exactly
                                } else {
                                    st.toggleWork(if (fwd) .pattern else .instruments);
                                    // ... and coming BACK IN re-enters the
                                    // cycle at its end — forward on the
                                    // first section, backward on the last.
                                    // Without this the rack hands back the
                                    // section it was left on, and since the
                                    // walk always leaves from the LAST one
                                    // every section before it becomes
                                    // unreachable (m64's bug 3, s53).
                                    if (old != .instruments and st.page() == .instruments) {
                                        st.enterRack(fwd);
                                        rackSecReceipt(&st, st.rackSec());
                                    }
                                }
                                pageTransitions(&st, rig, engine, sid_ok, old);
                            },
                            // the screen LIST, walked vertically and only
                            // vertically (session 20). screen_left/right
                            // are unbound by default now — nothing moves
                            // sideways — but a keymap may still bind them,
                            // and then they mean the same as up/down.
                            .screen_up, .screen_down, .screen_left, .screen_right => {
                                const old = st.page();
                                _ = st.moveScreen(switch (act) {
                                    .screen_up, .screen_left => -1,
                                    else => 1,
                                });
                                pageTransitions(&st, rig, engine, sid_ok, old);
                            },
                            // F2, IT's own pattern-editor key (s62). A JUMP,
                            // not a toggle: TAB flips pattern<->instruments,
                            // and this one always LANDS on the pattern — which
                            // is the whole point of a muscle-memory key.
                            .page_pattern => {
                                const old = st.page();
                                st.setPage(.pattern);
                                pageTransitions(&st, rig, engine, sid_ok, old);
                            },
                            // F4/F11/F12 — the other three IT jumps
                            // (s63). Same shape as F2: they LAND, they
                            // never toggle, so the muscle memory holds
                            // wherever you were. F4 alone has somewhere
                            // further to go, and rotates its four lists.
                            .page_rack => {
                                const old = st.page();
                                if (old != .instruments) {
                                    // in from another screen: the cycle
                                    // STARTS, exactly as TAB's does, or
                                    // the sections before the resume
                                    // point are unreachable (s53's bug 3)
                                    st.setPage(.instruments);
                                    st.enterRack(true);
                                    rackSecReceipt(&st, st.rackSec());
                                } else if (st.ins_focus != .rack) {
                                    // standing INSIDE a slot's editor:
                                    // the list is what F4 names, so come
                                    // back out to it — on THIS section,
                                    // not the cycle's first (ESC's move)
                                    st.ins_focus = .rack;
                                    rackSecReceipt(&st, st.rackSec());
                                } else rackRotate(&st);
                                pageTransitions(&st, rig, engine, sid_ok, old);
                            },
                            .page_song => {
                                const old = st.page();
                                // ALWAYS the IT order list, F2's law
                                // exactly: a muscle-memory key that
                                // lands somewhere else depending on
                                // where you were is not one. TAB still
                                // flips the rung to the SWM orders, and
                                // a session with no IT song lands there
                                // by itself (the face correction).
                                st.setPage(.song);
                                pageTransitions(&st, rig, engine, sid_ok, old);
                            },
                            .page_project => {
                                const old = st.page();
                                st.setPage(.project);
                                pageTransitions(&st, rig, engine, sid_ok, old);
                            },
                            .help => {
                                st.help_open = true;
                                // jump to the current view's page (m64);
                                // GLOBAL sits one LEFT away
                                st.help_page = helpview.pageIndexForState(&st);
                            },
                            .open_file => dlg.openFor(.any, sessFileMode(sess), &cfg),
                            .open_instrument => dlg.openFor(.swi, sessFileMode(sess), &cfg),
                            .project_save => saveAction(allocator, sess, &st, &dlg, &cfg),
                            .project_new => {
                                // the cockpit NEW's press-twice gate, global
                                // (shared arm + hud.CONFIRM_FRAMES window:
                                // what you see is what the next press does)
                                if (sessionDirty(sess) and st.frame_no >= st.confirm_new_until) {
                                    st.confirm_new_until = st.frame_no + hud.CONFIRM_FRAMES;
                                    st.setStatusImportant("NEW: unsaved changes - ^N again discards them");
                                } else {
                                    st.confirm_new_until = 0;
                                    newProject(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, model);
                                    // NEW rebuilds the graph: the loop
                                    // mirrors must never outlive it
                                    player_inst = sess.player_inst;
                                    sw_player = sess.sw_player;
                                }
                            },
                            .pattern_length => blk: {
                                if (st.page() == .pattern) {
                                    // an SW column first: the column IS a
                                    // pattern, so 'l' sizes ITS phrase
                                    // (II.2 — the SW face)
                                    if (swTrackOfCursor(&st)) |trk| {
                                        if (sess.sw_module != null and trk < swmod.MAX_TRACKS) {
                                            st.len_popup = true;
                                            st.len_sw = @intCast(trk);
                                            st.len_entry_n = 0;
                                            break :blk;
                                        }
                                    }
                                    if (sess.module != null and st.grid == .it) {
                                        st.len_popup = true;
                                        st.len_sw = null;
                                        st.len_entry_n = 0;
                                        break :blk;
                                    }
                                }
                                st.setStatus("PATTERN LENGTH: the IT grid, or the cursor on an SW column");
                            },
                            .undo, .redo => {
                                undoStep(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, if (act == .undo) .undo else .redo);
                                player_inst = sess.player_inst;
                                sw_player = sess.sw_player;
                            },
                            .export_audio => openExportPopup(sess, &st),
                            // ^B is one action, two targets (the ^P
                            // precedent): the pattern page bounces the
                            // BLOCK (M39), every other page the
                            // selected P## as a wav
                            .export_sample => if (st.page() == .pattern)
                                bounceOpen(allocator, sess, &st, rig)
                            else
                                exportSampleWav(sess, &st),
                            // the four ALT-arrow actions are dispatched
                            // ahead of the nav switch (the flag would
                            // otherwise be eaten as a plain arrow), but
                            // they are BINDINGS like any other and can
                            // be moved to keys that reach this far —
                            // so the one implementation answers here too
                            .zone_prev, .zone_next, .it_chans_more, .it_chans_less => _ =
                                altArrow(allocator, sess, &st, engine, rig, sid_ok, &audio_ok, act, &km),
                            // THE MARK (XII) — pattern page only; every
                            // other screen lets the chord fall through
                            // to nothing, which is what an unbound alt
                            // letter has always done
                            .mark_begin, .mark_end, .mark_ladder, .mark_column, .mark_clear => _ =
                                markVerb(&st, act, &km),
                            // ... and what runs ON the block. COPY is
                            // the only one that writes nothing, so it
                            // is the only one outside blockRun.
                            .block_copy => {
                                if (st.page() != .pattern) continue;
                                if (!st.sel.on) {
                                    st.setStatus("no block - ALT+B marks one, ALT+D ladders one");
                                } else if (blockCopy(sess, &st, allocator)) {
                                    var cb: [72]u8 = undefined;
                                    st.setStatus(std.fmt.bufPrint(&cb, "COPIED {d} ROWS x {d} CH", .{
                                        sess.clip.rows, sess.clip.chans,
                                    }) catch "COPIED");
                                }
                            },
                            .block_cut => {
                                if (st.page() != .pattern) continue;
                                if (st.sel.on and !blockCopy(sess, &st, allocator)) continue;
                                _ = blockRun(sess, &st, .cut, 0);
                            },
                            // ONE ACTION, THE PAGE PICKS THE TARGET (the
                            // s65 rule `chan_mute` already follows): on
                            // the grid it is the BLOCK's ops, on the SWM
                            // song face the list of what a sequence row
                            // may be. Both are "the command list for
                            // what is under the cursor".
                            .pattern_ops => if (st.page() == .song_swm)
                                seqPickHere(&st)
                            else
                                opsOpen(&st),
                            .block_paste => _ = blockPaste(sess, &st, false),
                            .block_mix => _ = blockPaste(sess, &st, true),
                            .block_semi_up => _ = blockRun(sess, &st, .transpose, 1),
                            .block_semi_down => _ = blockRun(sess, &st, .transpose, -1),
                            .block_oct_up => _ = blockRun(sess, &st, .octave, 12),
                            .block_oct_down => _ = blockRun(sess, &st, .octave, -12),
                            .block_set_ins => _ = blockRun(sess, &st, .set_ins, 0),
                            .undo_list => {
                                st.undo_popup = !st.undo_popup;
                                st.undo_scroll = 0;
                                st.undo_sel = 0;
                                sess.undo.closeRun();
                                if (st.undo_popup and undoScope(&st) == null)
                                    st.setStatus("UNDO: nothing here keeps a history");
                            },
                            // M17 MUTE/SOLO — IT's own Alt+F9/F10 (+^M
                            // on kitty), on the cursor's channel. MUTE
                            // is the SAVED bit (chan_pan bit 7 — an SD
                            // channel is that chip:voice, the engine's
                            // gate mask derives from it); SOLO is a
                            // glance mask, never saved, never dirties.
                            .chan_mute => if (st.page() == .pattern and sess.module != null) {
                                toggleChanMute(sess, &st, player_inst, st.cursor_chan);
                            } else if (!consoleMuteSolo(sess, &st, player_inst, false))
                                st.setStatus("MUTE: the cursor's channel on the pattern page, or a console strip"),
                            // ... and IT's numbered row (s63). The KEY
                            // names the channel, so there is no cursor
                            // to be on the right page for: these work
                            // wherever you are, exactly as IT's do.
                            .chan_mute_1,
                            .chan_mute_2,
                            .chan_mute_3,
                            .chan_mute_4,
                            .chan_mute_5,
                            .chan_mute_6,
                            .chan_mute_7,
                            .chan_mute_8,
                            => {
                                const n: usize = @intFromEnum(act) - @intFromEnum(keymap.Action.chan_mute_1);
                                if (sess.module == null) {
                                    st.setStatus("MUTE: this session has no IT song");
                                } else if (n >= sess.rig.it_channels) {
                                    var msg: [72]u8 = undefined;
                                    st.setStatus(std.fmt.bufPrint(
                                        &msg,
                                        "MUTE CH{d:0>2}: this song is {d} channels wide",
                                        .{ n + 1, sess.rig.it_channels },
                                    ) catch "");
                                } else toggleChanMute(sess, &st, player_inst, n);
                            },
                            .chan_solo => if (st.page() == .pattern and sess.module != null) {
                                const chan = st.cursor_chan;
                                if (chan < itf.MAX_CHANNELS) {
                                    sess.solo_chans ^= @as(u64, 1) << @intCast(chan);
                                    publishMixMasks(sess);
                                    syncGlanceMirrors(sess, &st);
                                    const n = @popCount(sess.solo_chans) + @popCount(sess.solo_strips);
                                    var lb: [5]u8 = undefined;
                                    var msg: [64]u8 = undefined;
                                    st.setStatus(std.fmt.bufPrint(&msg, "SOLO {s} {s} ({d} soloed{s})", .{
                                        st.rig.label(@intCast(chan), &lb),
                                        if (sess.solo_chans >> @intCast(chan) & 1 == 1) "on" else "off",
                                        n,
                                        if (n == 0) " - all play" else "",
                                    }) catch "");
                                }
                            } else if (!consoleMuteSolo(sess, &st, player_inst, true))
                                st.setStatus("SOLO: the cursor's channel on the pattern page, or a console strip"),
                            .quit => {
                                if (quit_armed) {
                                    quit = true;
                                } else {
                                    st.confirm_quit_until = st.frame_no + hud.CONFIRM_FRAMES;
                                    st.setStatusImportant("press again to quit");
                                }
                            },
                            // s62: the footer chip is four short words, so
                            // the SWITCH is where they are taught — the
                            // pulse_toggle precedent, one stop down this
                            // same switch. Before this the key changed the
                            // whole grid and said nothing at all.
                            .grid_cycle => {
                                if (st.module != null and st.swm != null) {
                                    st.grid = switch (st.grid) {
                                        .it => .unity,
                                        .unity => .poly,
                                        .poly => .swm,
                                        .swm => .it,
                                    };
                                    st.cursor_chan = 0;
                                    syncPattern(&st);
                                    st.setStatus(switch (st.grid) {
                                        .it => "GRID IT - the Impulse song's channels alone",
                                        .unity => "GRID UNITY - both halves on one axis, cut at the IT pattern's length",
                                        .poly => "GRID POLY - both halves, each block wrapping at its own length",
                                        .swm => "GRID SWM - the SID module's tracks alone",
                                    });
                                } else st.setStatus(oneHalfWhy(sess, "GRID: "));
                            },
                            .split_toggle => {
                                st.split = !st.split;
                                // the pin's own scroll is only meaningful
                                // while the pin exists; leaving it set made
                                // the block come back mid-scroll for one
                                // frame, until the next cursor move
                                // re-clamped it (HISTORY s20)
                                st.pin_scroll = 0;
                                if (st.rig.sdChanCount() == 0) {
                                    // ... and the same trap one key over: in
                                    // [CO]/[SWM] there is nothing to pin AND
                                    // no chip may be armed, so "add one on
                                    // the project page" was a closed road
                                    st.setStatus(if (sess.sw_module != null)
                                        "SPLIT: nothing to pin - a SID module owns its chips, not the IT grid"
                                    else
                                        "SPLIT: no SID chip to pin - the PROJECT page's SIDS table arms one");
                                } else {
                                    var sb: [72]u8 = undefined;
                                    st.setStatus(std.fmt.bufPrint(
                                        &sb,
                                        "SPLIT {s} - {d} SID column{s} pinned right, " ++
                                            "IT columns scroll under",
                                        .{
                                            @as([]const u8, if (st.split) "ON" else "OFF"),
                                            st.rig.sdChanCount(),
                                            @as([]const u8, if (st.rig.sdChanCount() == 1) "" else "s"),
                                        },
                                    ) catch "SPLIT");
                                }
                            },
                            // ^W: FULL > NOTE+INS > NOTE. Narrower
                            // columns fit more of the song on screen,
                            // and the cursor follows the drawing — the
                            // fields that stopped being visible stop
                            // being stops (patedit.fieldsCap).
                            .col_view => {
                                st.col_view = st.col_view.next();
                                var vb: [80]u8 = undefined;
                                st.setStatus(std.fmt.bufPrint(
                                    &vb,
                                    "CHANNELS {s} - {d} columns fit ({d} wide)",
                                    .{
                                        st.col_view.label(),
                                        hud.channelsThatFit(&st, cols),
                                        st.col_view.width(),
                                    },
                                ) catch "CHANNELS");
                            },
                            .follow_toggle => {
                                st.follow = !st.follow;
                                st.setStatus(if (st.follow)
                                    "FOLLOW ON - the cursor moves with the playing row"
                                else
                                    "FOLLOW OFF - the cursor stays where you put it");
                            },
                            .pulse_toggle => {
                                st.pulse = switch (st.pulse) {
                                    .full => .halo,
                                    .halo => .char,
                                    .char => .line,
                                    .line => .paper,
                                    .paper => .clipped,
                                    .clipped => .off,
                                    .off => .full,
                                };
                                st.setStatus(switch (st.pulse) {
                                    .full => "GRID PULSE FULL",
                                    .halo => "GRID PULSE HALO",
                                    .char => "GRID PULSE CHAR",
                                    .line => "GRID PULSE LINE",
                                    .paper => "GRID PULSE PAPER",
                                    .clipped => "GRID PULSE CLIPPED",
                                    .off => "GRID PULSE OFF",
                                });
                            },
                            // BROWSING PAST THE END GROWS THE SONG (m64,
                            // session 24). '+' walks the patterns and
                            // stops at the last one — where it arms an
                            // INTENT gate instead of a wrap, so pressing
                            // it again makes another section and leaves
                            // you standing in it. The whole point is not
                            // having to leave the page you are writing
                            // in; the gate is there because '+' is a
                            // NAVIGATION key and one must not grow a
                            // song as a side effect of walking off the
                            // end of it. Neither key wraps: a wrap that
                            // only works in one direction reads worse
                            // than none, and the song screen's ENTER is
                            // the way back to the top.
                            // THE SLOT LAW (M27): `+` WALKS. There is
                            // no MAKE gate any more, because there is
                            // nothing to make — every pattern number in
                            // the space already exists, empty, exactly
                            // as it does in IT and SID-Wizard. The old
                            // second press also PLACED the new pattern
                            // in the orderlist, which this code's own
                            // comment worried about out loud ("a
                            // navigation key that quietly edited the
                            // arrangement would be worse than one that
                            // did nothing"); placing is the song
                            // screen's job and it stayed there.
                            .pattern_next => {
                                if (swPatternBrowse(&st, 1, false)) {
                                    // an SW column turned ITS OWN phrase
                                } else if (st.pattern_idx + 1 < st.n_patterns) {
                                    st.pattern_idx += 1;
                                    st.follow = false;
                                    syncPattern(&st);
                                    reportPattern(&st);
                                } else if (k.event == .Press) {
                                    var buf: [80]u8 = undefined;
                                    st.setStatus(std.fmt.bufPrint(
                                        &buf,
                                        "PATTERN {X:0>2} is the last number this song has",
                                        .{st.pattern_idx},
                                    ) catch "");
                                }
                            },
                            .pattern_prev => {
                                if (swPatternBrowse(&st, -1, false)) {
                                    // an SW column turned ITS OWN phrase
                                } else if (st.pattern_idx > 0) {
                                    st.pattern_idx -= 1;
                                    st.follow = false;
                                    syncPattern(&st);
                                    reportPattern(&st);
                                } else st.setStatus("PATTERN 00 is the first");
                            },
                            // THE PATTERN HOP — Ctrl+'+' / Ctrl+'-', the
                            // ctrl twins of the two keys that already
                            // browse. Clamps at both ends rather than
                            // arming the make-a-pattern gate: a hop is
                            // for covering ground, not for growing the
                            // song at its edge.
                            .pattern_hop_next, .pattern_hop_prev => {
                                const step: usize = @max(st.pat_hop, 1);
                                if (swPatternBrowse(&st, if (act == .pattern_hop_next)
                                    @as(i32, @intCast(step))
                                else
                                    -@as(i32, @intCast(step)), true))
                                {
                                    // an SW column hopped its own phrase
                                } else {
                                    const last = st.n_patterns -| 1;
                                    const at = if (act == .pattern_hop_next)
                                        @min(st.pattern_idx + step, last)
                                    else
                                        st.pattern_idx -| step;
                                    if (at == st.pattern_idx) {
                                        var hb: [56]u8 = undefined;
                                        st.setStatus(std.fmt.bufPrint(&hb, "PATTERN {X:0>2} of {X:0>2} - " ++
                                            "the {s}", .{
                                            st.pattern_idx,                                                     st.n_patterns,
                                            @as([]const u8, if (act == .pattern_hop_next) "last" else "first"),
                                        }) catch "");
                                    } else {
                                        st.pattern_idx = at;
                                        st.follow = false;
                                        syncPattern(&st);
                                        reportPattern(&st);
                                    }
                                }
                            },
                            .goto_pattern => {
                                // an SW column's ^G picks THAT column's
                                // phrase (the +/- rule, with a keypad) —
                                // 1-based, like the caption it will spin
                                if (st.page() == .pattern and st.swm != null and
                                    swTrackOfCursor(&st) != null)
                                {
                                    const trk = @min(swTrackOfCursor(&st).?, swmod.MAX_TRACKS - 1);
                                    const sm = st.swm.?;
                                    st.goto_popup = true;
                                    st.goto_sw = @intCast(trk);
                                    // open ON the phrase the column shows;
                                    // the first digit typed replaces it
                                    const cur = @min(st.swm_ptns[trk], sm.patterns.len -| 1) + 1;
                                    const s = std.fmt.bufPrint(&st.goto_entry, "{X}", .{cur}) catch "1";
                                    st.goto_entry_n = s.len;
                                    st.goto_fresh = true;
                                } else if (st.module == null) {
                                    st.setStatus("no IT song loaded");
                                } else {
                                    st.goto_popup = true;
                                    st.goto_sw = null;
                                    // open ON the last one it went to, so
                                    // ^G ENTER is "back there"; the first
                                    // digit typed replaces it
                                    const back = @min(st.goto_last, st.n_patterns -| 1);
                                    const s = std.fmt.bufPrint(&st.goto_entry, "{X}", .{back}) catch "0";
                                    st.goto_entry_n = s.len;
                                    st.goto_fresh = true;
                                }
                            },
                            .jam_toggle => {
                                // ONE flag, BOTH work pages (s102): the
                                // mode survives the TAB between them,
                                // so "I am jamming" carries from the
                                // rack to the grid and back.
                                if (st.page() == .pattern or st.page() == .instruments) {
                                    st.edit_mode = !st.edit_mode;
                                    if (st.edit_mode) {
                                        st.setStatus("EDIT MODE");
                                    } else {
                                        rig.jam.reset_request.store(true, .release);
                                        st.setStatus("JAM MODE - piano plays, SPACE returns");
                                    }
                                } else st.setStatus("EDIT/JAM lives on the pattern and instrument pages");
                            },
                            .octave_down => st.jam_octave = if (st.jam_octave > 0) st.jam_octave - 1 else 0,
                            .octave_up => st.jam_octave = @min(st.jam_octave + 1, 7),
                            // IT's ;/' — move the jam/entry instrument
                            // without leaving the page (clamped to the
                            // real rack, never the LOAD button slot)
                            .ins_prev, .ins_next => {
                                const total = st.insCount();
                                if (total > 0) {
                                    if (act == .ins_next) {
                                        if (st.ins_sel + 1 < total) st.ins_sel += 1;
                                    } else if (st.ins_sel > 0) {
                                        st.ins_sel -= 1;
                                    }
                                    if (st.ins_sel >= total) st.ins_sel = total - 1;
                                    flashInsSelection(&st);
                                }
                            },
                            .jam_all_off => {
                                rig.jam.pushAllOff();
                                if (player_inst) |p| p.jamPush(false, pl.JAM_OFF_ALL, 0);
                                @memset(&jam_hold, 0);
                            },
                            .reload_keys => {
                                if (keys_path) |kp| {
                                    if (keymap.loadFile(allocator, kp)) |new_km| {
                                        km = new_km;
                                        buildKeyHint(&st, &km);
                                        st.setStatus("KEYS RELOADED");
                                    } else |_| st.setStatus("KEYS: PARSE ERROR (kept old)");
                                } else st.setStatus("NO KEYS FILE (built-in layout)");
                            },
                        };
                    }
                },
            }
        }

        // an audition that found every preview slot busy retries while
        // the cut fades the previous one out (a couple of ticks)
        if (aud.pending)
            auditionTry(allocator, sess, &st, engine, rig, sid_ok, &aud, &jam_hold);
        auditionLanePump(&st, engine, rig, &aud);

        // expire held jam notes, both engines (non-kitty holds + the
        // editor's transpose/entry previews — deadlines only exist
        // when something set them)
        for (&jam_hold, 0..) |*dl, note| {
            if (dl.* != 0 and st.frame_no >= dl.*) {
                rig.jam.pushNoteOff(@intCast(note));
                if (player_inst) |p| p.jamPush(false, itJamNote(@intCast(note)), 0);
                // ... and every DUST slot (XIII): the ring compares the
                // note against the one it is holding, so a release for
                // somebody else's key is free and harmless
                if (sess.dust) |d| {
                    for (&d.slots) |*sl| sl.pushNoteOff(itJamNote(@intCast(note)));
                }
                dl.* = 0;
            }
        }

        // THE BOUNCE in flight (M18): step the job a few spans inside
        // this frame's budget — no thread, abort exact, progress exact,
        // and ptydrive can drive a whole export deterministically.
        if (sess.export_run) |er| {
            var timer: ?std.time.Timer = std.time.Timer.start() catch null;
            var finished: ?render.Stats = null;
            var failed: ?anyerror = null;
            while (true) {
                const r = er.job.step(1) catch |e| {
                    failed = e;
                    break;
                };
                const pk = er.job.ui_peak;
                er.job.ui_peak = 0;
                const slot: usize = @intCast(@min(
                    @as(u64, exportedit.ENV_W - 1),
                    er.job.total * exportedit.ENV_W / @max(1, er.total_est),
                ));
                const v: u8 = @intFromFloat(std.math.clamp(pk, 0.0, 1.0) * 255.0);
                if (v > st.exp.run.env[slot]) st.exp.run.env[slot] = v;
                switch (r) {
                    .running => {},
                    .done => |sr| {
                        finished = sr;
                        break;
                    },
                }
                if (timer) |*tm| {
                    if (tm.read() > 8_000_000) break;
                } else break;
            }
            st.exp.run.frames = er.job.total;
            const el_ns = std.time.nanoTimestamp() - er.t0;
            if (el_ns > 0) {
                const el_s = @as(f32, @floatFromInt(@as(i64, @intCast(el_ns)))) / 1e9;
                st.exp.run.xrt = (@as(f32, @floatFromInt(st.exp.run.frames)) /
                    @as(f32, @floatFromInt(SAMPLE_RATE))) / @max(el_s, 1e-6);
            }
            if (failed) |e| {
                er.job.abortDelete();
                er.job.destroy();
                allocator.destroy(er);
                sess.export_run = null;
                failExport(&st, e);
            } else if (finished) |sr| {
                // this part is on disk: fold it into the aggregate slip
                const bps: u64 = if (st.exp.format == .pcm16) 2 else 4;
                er.files += 1;
                er.bytes += 44 + sr.frames * 2 * bps;
                er.peak = @max(er.peak, sr.peak);
                er.clips += sr.clips;
                er.gr_comp = @max(er.gr_comp, sr.gr_comp_db);
                er.gr_lim = @max(er.gr_lim, sr.gr_lim_db);
                er.job.destroy();
                er.cur += 1;
                if (er.cur < er.queue_len) {
                    // the next part: fresh instances (determinism),
                    // fresh envelope, the TOTAL bar carries the count
                    if (startPartJob(allocator, er)) |job2| {
                        er.job = job2;
                        st.exp.run.frames = 0;
                        st.exp.run.env = @splat(0);
                        st.exp.run.stem_idx = er.cur + 1;
                        st.exp.run.stem_count = er.queue_len;
                        var lb: [8]u8 = undefined;
                        st.exp.run.setStemLabel(partLabel(er, &lb));
                    } else |e| {
                        allocator.destroy(er);
                        sess.export_run = null;
                        failExport(&st, e);
                    }
                } else {
                    var rc = exportedit.Receipt{
                        .ok = true,
                        .frames = sr.frames,
                        .peak = er.peak,
                        .clips = er.clips,
                        .gr_comp_db = er.gr_comp,
                        .gr_lim_db = er.gr_lim,
                        .files = er.files,
                        .xrt = st.exp.run.xrt,
                        .stems = er.queue_len > 1 or er.queue[0] != null,
                    };
                    rc.bytes = er.bytes;
                    if (er.dir_len > 0)
                        rc.setMessage(std.fs.path.basename(er.dir_buf[0..er.dir_len]));
                    st.exp.rc = rc;
                    st.exp.phase = .done;
                    st.exp.run.frames = sr.frames;
                    st.exp.run.total_frames = @max(1, sr.frames);
                    st.exp.run.exact = true;
                    allocator.destroy(er);
                    sess.export_run = null;
                }
            }
        }

        // THE BLOCK BOUNCE in flight (M39): the same engine room, the
        // same 8 ms budget — blocks usually land inside a frame or two.
        if (sess.bounce_run) |br| {
            var timer: ?std.time.Timer = std.time.Timer.start() catch null;
            var finished: ?render.Stats = null;
            var failed: ?anyerror = null;
            while (true) {
                const r = br.job.step(1) catch |e| {
                    failed = e;
                    break;
                };
                const pk = br.job.ui_peak;
                br.job.ui_peak = 0;
                const slot: usize = @intCast(@min(
                    @as(u64, bounceedit.ENV_W - 1),
                    br.job.total * bounceedit.ENV_W / @max(1, br.est_frames),
                ));
                const v: u8 = @intFromFloat(std.math.clamp(pk, 0.0, 1.0) * 255.0);
                if (v > st.bnc.run.env[slot]) st.bnc.run.env[slot] = v;
                switch (r) {
                    .running => {},
                    .done => |sr| {
                        finished = sr;
                        break;
                    },
                }
                if (timer) |*tm| {
                    if (tm.read() > 8_000_000) break;
                } else break;
            }
            st.bnc.run.frames = br.job.total;
            const el_ns = std.time.nanoTimestamp() - br.t0;
            if (el_ns > 0) {
                const el_s = @as(f32, @floatFromInt(@as(i64, @intCast(el_ns)))) / 1e9;
                st.bnc.run.xrt = (@as(f32, @floatFromInt(st.bnc.run.frames)) /
                    @as(f32, @floatFromInt(SAMPLE_RATE))) / @max(el_s, 1e-6);
            }
            if (failed) |e| {
                bounceFreeRun(allocator, sess);
                st.bnc.phase = .failed;
                var ebuf: [48]u8 = undefined;
                st.bnc.setMessage(std.fmt.bufPrint(&ebuf, "{}", .{e}) catch "render failed");
            } else if (finished) |sr| {
                bounceFinish(allocator, sess, &st, sr);
            }
        }

        // mirror the players' positions for the playhead display; in
        // co-playback, whichever grid is on screen drives the playhead
        const swm_on_screen = st.swmView() != null;
        if (player_inst) |p| {
            st.playing = p.playing.load(.acquire);
            const snap = p.snapshot.load(.acquire);
            st.live_speed = @intCast((snap >> 48) & 0xFF); // the RUNNING clock
            st.live_tempo = @intCast(snap >> 56); // (header shows it playing)
            // THE ENVELOPE DOT (I.2e): watch the selected I## and
            // mirror its live positions. A watch CHANGE clears the
            // pubs — the old voice stops publishing (its ins gate
            // fails) but its last value would otherwise stick to the
            // new instrument's graph.
            const watch: u8 = if (st.itiSelIdx()) |i| @intCast(@min(i + 1, 255)) else 0;
            p.watch_ins.store(watch, .monotonic);
            if (watch != st.env_dot_watch) {
                st.env_dot_watch = watch;
                for (&p.env_pos_pub) |*a| a.store(pl.ENV_POS_NONE, .monotonic);
            }
            for (0..3) |k| st.env_dot[k] = p.env_pos_pub[k].load(.monotonic);
            if (!swm_on_screen) {
                st.play_order = @intCast((snap >> 32) & 0xFFFF);
                st.play_pattern = @intCast((snap >> 16) & 0xFFFF);
                st.play_row = @intCast(snap & 0xFFFF);
                if (st.playing and st.follow and st.play_pattern < st.n_patterns and
                    st.pattern_idx != st.play_pattern)
                {
                    st.pattern_idx = st.play_pattern;
                    syncPattern(&st);
                }
            }
        }
        if (sw_player) |p| {
            const sub_pub = p.subtune_pub.load(.acquire);
            const sw_running = p.playing.load(.acquire);
            // **A SUBTUNE JUMP TAKES THE ORDER FACE WITH IT** (s77, m64:
            // *"on subtune jumps we switch the orderlist to that
            // subtune"*). A `U##` moves track 0 into another set of
            // orderlists, and the matrix has no other way to show it —
            // the playhead only paints where `sub == swm_subtune`, so a
            // face that stayed behind would simply go dead. Only on a
            // CHANGE, and only while the transport runs: a parked pub
            // from the last stop must never yank a browsing cursor.
            // DO THE TRACKS AGREE? A `$FF $8x` moves ONE track's
            // orderlist (SID-Wizard's `SETSEQA`: *"SET SEQUENCE ON ONE
            // TRACK"*), so "the playing subtune" is only a fact while
            // every track is in the same one. Split, the matrix cannot
            // draw the truth at all — it holds one subtune's lists —
            // so it stays put and the line says SUBTUNES SPLIT.
            st.swm_split = false;
            if (sw_running) {
                for (1..p.n_tracks) |t| {
                    if (p.trackPub(t).sub != sub_pub) {
                        st.swm_split = true;
                        break;
                    }
                }
            }
            if (sw_running and !st.swm_split and sub_pub != st.swm_sub_pub) {
                if (sess.sw_module) |sm| if (sub_pub < sm.subtuneCount()) {
                    st.sub_view = sub_pub;
                    st.seq_pos = @min(st.seq_pos, swmsongview.rowCount(sm, sub_pub) -| 1);
                };
            }
            st.swm_sub_pub = sub_pub;
            // ... AND THE JUMP IS ONLY BORROWED (s78, m64: *"only on
            // PLAYBACK you display the subtune jump, and on playback
            // stopped you go back"*). `sess.subtune` is what the SELECTOR
            // picked and the two are equal by construction — only the
            // follow above can part them — so this is the whole rule.
            if (!sw_running and st.sub_view != sess.subtune)
                swmSelectSubtune(sess, &st, sess.subtune);
            // the chip names what plays, or — stopped — what WOULD
            st.swm_subtune = if (sw_running) sub_pub else st.sub_view;
            if (swm_on_screen and player_inst == null) st.playing = sw_running;
            // THE TRANSPORT OWNS THE PER-TRACK POSITIONS ONLY WHILE IT
            // RUNS. Stopped, swm_ptns is BROWSE state — the seed, the
            // matrix's ENTER, the phrase captions. This copy used to be
            // unconditional, so ENTER's retarget was clobbered one
            // frame later by the transport's parked (primed) positions
            // — invisible for a whole session because the seed EQUALS
            // the primed transport, until the captions read swm_ptns
            // back off the header (s25: the number-two-ways free test).
            if (sw_running) {
                // one playhead per SW track (the unity/SWM grids merge
                // them into one line while the tracks run in lockstep).
                // swm_play_ptns is the TRANSPORT's truth and always
                // flows; swm_ptns is what the columns SHOW and belongs
                // to the transport only under ^F — with follow off you
                // browse phrases against a running song, and a playhead
                // paints only the columns where the two agree (s25).
                var shown_moved = false;
                for (0..p.n_tracks) |t| {
                    const tp = p.trackPub(t);
                    st.swm_play_ptns[t] = if (tp.ptn > 0) @as(usize, tp.ptn) - 1 else 0;
                    if (st.follow and st.swm_ptns[t] != st.swm_play_ptns[t]) {
                        st.swm_ptns[t] = st.swm_play_ptns[t];
                        shown_moved = true;
                    }
                    st.swm_rows[t] = tp.row;
                    st.swm_seqs[t] = tp.seq; // BYTE offset — the SWM song face converts
                }
                // FOLLOW walks the columns onto new phrases one at a
                // time, and since M26 a phrase carries the axis with it:
                // a track stepping onto a longer one has to widen the
                // grid THIS frame or its rows are unreachable until some
                // other verb happens to re-sync. Only when one moved —
                // this runs every frame the transport does.
                if (shown_moved) syncPattern(&st);
                if (swm_on_screen) {
                    st.play_order = p.trackPub(0).seq; // track-0 orderlist pos
                    st.play_pattern = st.swm_ptns[0];
                    st.play_row = p.trackPub(0).row;
                    // the same FOLLOW gate the IT half honors — ^F off
                    // (or ENTER from the matrix, which clears it) means
                    // "stay where I am looking"
                    if (st.follow and st.pattern_idx != st.swm_ptns[0]) {
                        st.pattern_idx = st.swm_ptns[0];
                        syncPattern(&st);
                    }
                }
            }
        }

        // ---- the pink footer clock: device-frame deltas anchored at
        // transport edges (self-stops fold via the edge; resets happen
        // at the action sites — see the locals above the loop)
        {
            const fnow = audio.state.frames.load(.monotonic);
            if (st.playing and !prev_playing) play_t_anchor = fnow;
            if (!st.playing and prev_playing)
                play_t_carry +|= fnow -| play_t_anchor;
            prev_playing = st.playing;
            const total = play_t_carry +|
                (if (st.playing) fnow -| play_t_anchor else 0);
            st.play_secs = @intCast(total / @max(audio.actualRate(), 1));
        }

        // ---- beat-row glow pulses: decaying envelopes for hud.drawPixels
        {
            audio.tap.master.copyLatest(&pulse_buf);
            var sqsum: f32 = 0;
            for (pulse_buf) |smp| sqsum += smp * smp;
            st.pulse_rms = @sqrt(sqsum / @as(f32, @floatFromInt(pulse_buf.len)));
            // the thump: every 4th row crossing, scaled by what you HEAR
            if (st.playing and st.play_row != prev_play_row) {
                prev_play_row = st.play_row;
                if (st.play_row % 4 == 0)
                    st.pulse_beat = @min(0.45 + st.pulse_rms * 3.0, 1.0);
            }
            st.pulse_beat *= 0.86;
            // per-column note flashes: PCM columns flash on the player's
            // NOTE TRIGGER counter (an upward level jump misses a long
            // sample retriggered while it still sounds — m64's bam1),
            // SID/SW columns on their envelope's jump
            const unity_it = if (st.unityOn()) st.unityItChans() else st.used_chans;
            for (0..@min(st.used_chans, st.chan_flash.len)) |c| {
                var lvl: f32 = 0;
                var trig = false;
                var exact = false; // this column has a real trigger signal
                if (st.playing) {
                    if (st.swmView() != null) {
                        // a SW track is chip t/3 voice t%3 — the module's
                        // own chips, so a .sws flashes its second SID's
                        // envelopes and not its first one's, twice
                        const t = @min(c, swmod.MAX_TRACKS - 1);
                        lvl = envLevel(engine, t / swmod.VOICES, @intCast(t % swmod.VOICES));
                        if (sw_player) |sp| {
                            if (t < sp.n_tracks) {
                                const n = sp.note_trig[t].load(.monotonic);
                                trig = n != prev_trig[c];
                                prev_trig[c] = n;
                                exact = true;
                            }
                        }
                    } else if (c >= unity_it) {
                        const t = c - unity_it;
                        if (t < swmod.MAX_TRACKS)
                            lvl = envLevel(engine, t / swmod.VOICES, @intCast(t % swmod.VOICES));
                        if (sw_player) |sp| {
                            if (t < sp.n_tracks) {
                                const n = sp.note_trig[t].load(.monotonic);
                                trig = n != prev_trig[c];
                                prev_trig[c] = n;
                                exact = true;
                            }
                        }
                    } else if (st.dustSlotOf(st.colChan(c) orelse c)) |sl| {
                        // XIII: a SYN column's level is its own chip's
                        // ADSR counter (the rack publishes the loudest
                        // of the three voices) and its trigger is the
                        // slot's own note counter — the SD column's two
                        // signals, one synth over
                        if (sess.dust) |d| {
                            lvl = @as(f32, @floatFromInt(
                                d.env_pub[sl].load(.monotonic),
                            )) / 255.0;
                            const t = d.slots[sl].note_trig.load(.monotonic);
                            trig = t != prev_trig[c];
                            prev_trig[c] = t;
                            exact = true;
                        }
                    } else if (st.duskSlotOf(st.colChan(c) orelse c)) |sl| {
                        // XIV: a DUSK column's level is the rack's own
                        // peak (there is no chip envelope to read) and
                        // its trigger the slot's note counter
                        if (sess.dusk) |d| {
                            // SWAP, not load: the peak is a max-hold and
                            // this VU is its only consumer until the
                            // strips land (XIV.b+) — a plain load would
                            // pin the bar at the loudest note forever
                            const dp: f32 = @bitCast(d.peak_pub[sl].swap(0, .monotonic));
                            lvl = @min(dp * 2.0, 1.0);
                            const t = d.slots[sl].note_trig.load(.monotonic);
                            trig = t != prev_trig[c];
                            prev_trig[c] = t;
                            exact = true;
                        }
                    } else if (st.sidLocOf(st.colChan(c) orelse c)) |l| {
                        lvl = envLevel(engine, l.chip, l.voice);
                        if (player_inst) |p| {
                            if (p.sids[l.chip]) |h| {
                                const t = h.note_trig[l.voice].load(.monotonic);
                                trig = t != prev_trig[c];
                                prev_trig[c] = t;
                                exact = true;
                            }
                        }
                    } else if (player_inst) |p| {
                        // PCM: the column's own channel, which is the
                        // column number on the IT side but goes through
                        // the map anyway so nothing here assumes it
                        const ch = st.colChan(c) orelse c;
                        lvl = @as(f32, @floatFromInt(p.vu_levels[ch].load(.monotonic))) / 255.0;
                        const t = p.note_trig[ch].load(.monotonic);
                        trig = t != prev_trig[c];
                        prev_trig[c] = t;
                        exact = true;
                    }
                }
                const lit = if (exact)
                    // one flash per note, nothing in between: the level
                    // wobbles as a waveform decays and would re-light the
                    // column at whatever row the playhead has reached
                    trig
                else
                    // SID/SW columns with no trigger signal: their real
                    // envelope jumping up IS the note start
                    lvl > prev_lvl[c] + 0.10;
                if (lit) {
                    // full brightness on the row it fired on, held there
                    // for FLASH_HOLD_FRAMES before the decay starts
                    st.chan_flash[c] = hud.FLASH_PEAK;
                    st.chan_flash_hold[c] = hud.FLASH_HOLD_FRAMES;
                    st.chan_flash_row[c] = @intCast(@min(hud.liveFlashRow(&st, c), 0xFFFE));
                }
                prev_lvl[c] = lvl;
                if (st.chan_flash_hold[c] > 0) {
                    st.chan_flash_hold[c] -= 1;
                } else {
                    st.chan_flash[c] *= hud.FLASH_DECAY;
                    if (st.chan_flash[c] < hud.FLASH_MIN) { // nothing drawn below this
                        st.chan_flash[c] = 0;
                        st.chan_flash_row[c] = hud.NO_FLASH_ROW;
                    }
                }
            }
        }

        // keep the cursor's COLUMN inside the scrolled window — the
        // cursor stores a channel and the scroll counts columns, and
        // those stopped being the same number when the SD block took its
        // fixed home (hud.clampChanScroll owns that seam)
        if (st.colChan(st.used_chans -| 1) == null and st.used_chans > 0) {
            // grids whose tail is SW tracks still index the cursor by
            // column there — clamp against the column count either way
            if (st.cursor_chan >= st.used_chans) st.cursor_chan = st.used_chans - 1;
        } else if (st.rig.colOf(@intCast(@min(st.cursor_chan, 63))) == null) {
            // the cursor's channel just left the view (a chip parked, or
            // the IT count shrank): put it on the last live column
            st.cursor_chan = st.colChan(st.used_chans -| 1) orelse 0;
        }
        hud.clampChanScroll(&st, cols);
        // XIII: the cockpit's DUST rows degrade with the HEIGHT, and
        // the key path must resolve the same rung the draw path did
        st.proj_h = rows;
        // ... and the console's own, for the same reason one page over
        mixerview.clampMixScroll(&st, cols);
        fxview.clampScroll(&st, cols);
        // the tempo pane's FIT (s80): derived once a frame, and a
        // cursor inside a pane a RESIZE just removed steps back out —
        // a focus with nothing on screen is the s52 bug class
        st.tempo_pane_fits = if (st.swm) |tsm| swmsongview.paneFits(tsm, cols) else false;
        if (!st.tempo_pane_fits and st.seq_on_tempo) leaveTempoPane(&st);

        // WHICH FACES THE ARRANGE RUNG HAS. The IT one exists while
        // there is an IT song, the SWM one while there is a .swm — so
        // TAB only ever flips between two screens that both have
        // something behind them, and an SWM-only session lands on the
        // SID face without anyone routing around the IT one.
        st.syncFaces();
        if (st.page() == .song_swm) {
            if (sess.sw_module) |sm| {
                const n_vis = swmsongview.visibleTracks(sm, cols);
                st.seq_track = @min(st.seq_track, sm.tracks() -| 1);
                if (st.seq_track < st.seq_scroll) st.seq_scroll = st.seq_track;
                if (st.seq_track >= st.seq_scroll + n_vis)
                    st.seq_scroll = st.seq_track + 1 - n_vis;
                st.seq_scroll = @min(st.seq_scroll, sm.tracks() -| n_vis);
                st.seq_pos = @min(st.seq_pos, swmsongview.rowCount(sm, st.sub_view) - 1);
                // ... AND NEVER BELOW **THIS TRACK'S** END (s73). It is
                // SID-Wizard's own `sseqend`: *"set position to end of
                // orderlist, if there is $00 under cursor (when moving
                // cursor to shorter sequence)"* — the rows under a short
                // track belong to the long ones beside it, and parking
                // there is standing on somebody else's list. m64:
                // *"you can not go below an END or JMP marker or Uxx
                // with the cursor."* One clamp, once a frame, so it
                // holds after a move, a track switch, a subtune change
                // and an edit that shortened the list.
                const sub_now = @min(st.sub_view, sm.subtuneCount() -| 1);
                if (swmsongview.seqOf(sm, sub_now, st.seq_track)) |sq| {
                    const n = swmod.seqLen(sq);
                    if (n > 0 and st.seq_pos >= n) st.seq_pos = n - 1;
                }
            }
        }

        // editor: the field index must fit the channel's kind (grid-
        // aware — SW columns walk the 4-field list too), and the
        // per-kind LAST instrument memory follows the rack selection
        st.cursor_field = patedit.clampIdx(
            st.cursor_field,
            patedit.kindOf(st.cursor_chan, st.fieldMask(), 0, 0),
            st.col_view.fieldCap(), // ^W narrowed the face under the cursor
        );
        st.noteInsSelection();

        // keep the instrument selection inside its scrolled window —
        // the SECTION's window (s53: the arithmetic moved into
        // `clampRackScroll`, which counts in the rows the list actually
        // draws; the dump path runs the same call)
        {
            // ins_sel may sit ONE past the SECTION: its button row.
            // THE RACK'S END, not the instrument space's (XIII.b): D##
            // lives above `insCount()`, so clamping to that number
            // dragged every DUST selection onto the button slot on the
            // very next frame — the cursor moved, the pane fell back to
            // a card, and the key that had just worked read as broken.
            const rack_total = st.rackEnd();
            if (st.ins_sel > rack_total) st.ins_sel = rack_total;
            st.clampRackScroll(insview.listHeight(rows, &st));
            // the editors: the selection can move under them (;/' pick
            // instruments from anywhere), so re-derive the cursor's
            // limits every frame, keep the SWI table row on screen, and
            // hand the rack back when the selection is no longer
            // something either editor can hold
            if (st.ins_focus == .editor) {
                if (st.swiSel()) |inst| {
                    swiedit.clamp(&st.swi_ed, inst);
                    insview.scrollFollow(&st.swi_ed, rows);
                } else if (st.smpSel() != null) {
                    // the sample grid is fixed, so only the index needs
                    // holding — there is nothing under it that can shrink
                    st.smp_ed.cur.idx = @min(st.smp_ed.cur.idx, smpedit.FIELDS.len - 1);
                } else if (st.itiSel()) |inst| {
                    st.iti_ed.cur.idx = @min(st.iti_ed.cur.idx, insedit.FIELDS.len - 1);
                    st.iti_ed.map_row = @min(st.iti_ed.map_row, 119);
                    insedit.scrollFollowMap(&st.iti_ed, insview.itiMapRowsVisible(rows));
                    // ... and the envelope pages' node list (I.2c): the
                    // node count can shrink under the cursor via ^Z
                    if (st.iti_ed.sub.env(inst)) |env| {
                        const n: u8 = @max(env.nodes, 1);
                        if (st.iti_ed.env.node >= n) st.iti_ed.env.node = n - 1;
                        envedit.scrollFollow(&st.iti_ed.env, insview.envListVisible(rows));
                    }
                } else if (dustTarget(sess, &st)) |patch| {
                    // XIII.b: the same re-derivation for the D## faces —
                    // a table can shrink under the cursor via ^Z, and
                    // each of the four viewports follows its own row
                    dustedit.clamp(&st.dust_ed, patch);
                    insview.dustScrollFollow(&st.dust_ed, patch, &st, rows);
                } else if (duskTarget(sess, &st)) |patch| {
                    // XIV.b: the K## faces joined the chain the day
                    // their tables could shrink under ^Z — and joining
                    // it is also what lets the editor HOLD focus (the
                    // s83 twin: the chain's else hands every editor it
                    // does not know back to the list, forever)
                    duskedit.clamp(&st.dusk_ed, patch);
                    insview.duskScrollFollow(&st.dusk_ed, patch, &st, rows);
                } else st.ins_focus = .rack;
            }
        }

        st.frame_no += 1;
        st.blink_on = (st.frame_no / 30) % 2 == 0;

        // ---- THE CPU METER (s64): one read of the callback's published
        // counters per drawn frame — the delta since the last frame IS
        // the load over that frame, smoothed in load.zig's ballistics.
        // The device may be off (a graph cycle, no sound card): the
        // header draws nothing then, and the meter holds rather than
        // diving, so a rig switch does not read as a load collapse.
        load_meter.sample(&audio.load);
        st.cpu_pct = load_meter.percent();

        // ---- visualizer: pull the audio tap + level atomics (UI side)
        if (st.page() == .visualizer) {
            audio.tap.master.copyLatest(&vstate.smp);
            if (player_inst) |p| {
                for (0..vizview.MAX_CHAN) |ci| {
                    vstate.chan_levels[ci] =
                        @as(f32, @floatFromInt(p.vu_levels[ci].load(.monotonic))) / 255.0;
                }
            } else {
                vstate.chan_levels = @splat(0);
            }
            for (0..sidrig.MAX_SIDS) |ci| {
                for (0..3) |v| {
                    vstate.sid_env[ci][v] = @as(f32, @floatFromInt(
                        engine.env_pub[ci][v].load(.monotonic),
                    )) / 255.0;
                }
            }
            vstate.update(&st);
        }

        // ---- THE MIXER's per-frame sync (M17): the mirrors follow
        // EVERY path that edits the room (undo replay included) on
        // EVERY page — the pattern grid dims silenced columns off
        // them; the meters swap-read the audio-side peaks, decayed
        // UI-side, on THE CONSOLE — which since M32 is TWO pages.
        //
        // The FX face draws the same strip levels (its feed lanes are
        // level x send) and its own IN/RETURN pairs, so gating this on
        // `.mixer` alone left every bar on that page FROZEN at whatever
        // the mixer page last computed — and the peaks it does not
        // swap-read keep max-accumulating, so the first frame back
        // would have shown a spike that was minutes old.
        mixMirror(&st, sess);
        st.mix_sid_mute = sess.sid_mute;
        st.mix_strip_mute = sess.strip_mute;
        st.mix_solo_chans = sess.solo_chans;
        st.mix_solo_strips = sess.solo_strips;
        for (0..sidrig.MAX_SIDS) |mci| st.mix_chip_pan[mci] = sess.rig.chips[mci].pan;
        if (st.page() == .mixer or st.page() == .mixer_fx) {
            const fall = theme.mix_meter_fall;
            if (player_inst) |p| {
                const sp: f32 = @bitCast(p.sum_peak_pub.swap(0, .monotonic));
                st.mix_sum_level = @max(sp, st.mix_sum_level * fall);
                for (0..itf.MAX_CHANNELS) |i| {
                    const lv: f32 = @as(f32, @floatFromInt(p.vu_levels[i].load(.monotonic))) / 255.0;
                    st.mix_ch_level[i] = @max(lv, st.mix_ch_level[i] * fall);
                }
            }
            if (sess.engine_inst) |e| {
                for (0..sid_eng.MAX_SIDS) |ci| {
                    const cp: f32 = @bitCast(e.chip_peak_pub[ci].swap(0, .monotonic));
                    st.mix_chip_level[ci] = @max(cp, st.mix_chip_level[ci] * fall);
                    for (0..3) |v| {
                        const ev: f32 = @as(f32, @floatFromInt(e.env_pub[ci][v].load(.monotonic))) / 255.0;
                        st.mix_chip_env[ci][v] = @max(ev, st.mix_chip_env[ci][v] * fall);
                    }
                }
            }
            // XIII.b+ — the SYN strips read the rack's own two publishes
            // (peak post-fader pre-pan, and the loudest of the slot's
            // three ADSR counters), same swap-read + decay ballistics
            if (sess.dust) |d| {
                for (0..sidrig.MAX_DUST) |sl| {
                    const dp: f32 = @bitCast(d.peak_pub[sl].swap(0, .monotonic));
                    st.mix_syn_level[sl] = @max(dp, st.mix_syn_level[sl] * fall);
                    const de: f32 = @as(f32, @floatFromInt(
                        d.env_pub[sl].load(.monotonic),
                    )) / 255.0;
                    st.mix_syn_env[sl] = @max(de, st.mix_syn_env[sl] * fall);
                }
            } else {
                st.mix_syn_level = @splat(0);
                st.mix_syn_env = @splat(0);
            }
            // XIV.b+ — the DUSK strips' pair, the same ballistics: the
            // rack's peak (post-fader pre-balance) and the software
            // ladder's loudest live instance
            if (sess.dusk) |d| {
                for (0..sidrig.MAX_DUSK) |sl| {
                    const dp: f32 = @bitCast(d.peak_pub[sl].swap(0, .monotonic));
                    st.mix_dusk_level[sl] = @max(dp, st.mix_dusk_level[sl] * fall);
                    const de: f32 = @as(f32, @floatFromInt(
                        d.env_pub[sl].load(.monotonic),
                    )) / 255.0;
                    st.mix_dusk_env[sl] = @max(de, st.mix_dusk_env[sl] * fall);
                }
            } else {
                st.mix_dusk_level = @splat(0);
                st.mix_dusk_env = @splat(0);
            }
            // MASTER: the tap is post-master by placement — the meter
            // hears exactly what leaves the room
            var tapbuf: [1600 * 2]f32 = undefined;
            audio.tap.master.copyLatest(&tapbuf);
            var pl_: f32 = 0;
            var pr_: f32 = 0;
            var ti: usize = 0;
            while (ti < 1600) : (ti += 1) {
                pl_ = @max(pl_, @abs(tapbuf[ti * 2]));
                pr_ = @max(pr_, @abs(tapbuf[ti * 2 + 1]));
            }
            st.mix_master_l = @max(pl_, st.mix_master_l * fall);
            st.mix_master_r = @max(pr_, st.mix_master_r * fall);
            // the honest red latches ~2 s so a one-buffer over is seen
            if (@max(pl_, pr_) > 0.985) {
                st.mix_clip = true;
                st.mix_clip_until = st.frame_no + 120;
            } else if (st.frame_no >= st.mix_clip_until) st.mix_clip = false;
            // the DYN tower's GR meters: swap-read the chain's span
            // maxima, decay UI-side (the peaks' own ballistics)
            const gc: f32 = @bitCast(sess.master_chain.gr_pub[0].swap(0, .monotonic));
            st.mix_gr_comp = @max(gc, st.mix_gr_comp * fall);
            const gl: f32 = @bitCast(sess.master_chain.gr_pub[1].swap(0, .monotonic));
            st.mix_gr_lim = @max(gl, st.mix_gr_lim * fall);
            // THE SEND FX (M32): what each unit was fed, what it gave
            // back, and the echo's time resolved against the LIVE
            // tempo — the same swap-read + decay ballistics
            if (sess.fx) |rack| {
                for (0..fx.N_UNITS) |u| {
                    const iv: f32 = @bitCast(rack.in_pub[u].swap(0, .monotonic));
                    st.fx_in_level[u] = @max(iv, st.fx_in_level[u] * fall);
                    const rv: f32 = @bitCast(rack.ret_pub[u].swap(0, .monotonic));
                    st.fx_ret_level[u] = @max(rv, st.fx_ret_level[u] * fall);
                }
                st.fx_time_ms = rack.time_pub.load(.monotonic) * 1000 / SAMPLE_RATE;
            }
        }

        // ---- pixels: gradient + glow accents (the viz page takes over,
        // the splash before everything)
        frame.beginFrame();
        if (st.frame_no < logo_until) {
            frame.glow_decay = vizview.GLOW_DECAY_DEFAULT;
            logoview.drawPixels(frame, st.frame_no);
        } else if (st.page() == .visualizer) {
            vizview.drawPixels(frame, &st, vstate);
        } else {
            // the scope viz raises the phosphor memory — put it back
            frame.glow_decay = vizview.GLOW_DECAY_DEFAULT;
            hud.drawPixels(frame, &st);
            // the song screen's density strip is PIXELS: the text pass
            // leaves those cells transparent for exactly this
            songview.drawPixels(frame, &st);
            // ... and the sample editor paints its waveform over the
            // page backdrop (the instruments screen's own pixel layer)
            insview.drawPixels(frame, &st);
            // ... and THE MIXER's meters (M17), and the FX page's (M32)
            mixerview.drawPixels(frame, &st);
            fxview.drawPixels(frame, &st);
            exportview.drawPixels(frame, &st);
            bounceview.drawPixels(frame, &st);
            pcmview.drawPixels(frame, &st);
            // ... and the cockpit's WORDMARK in whatever room its
            // chapters left over (s60 — the first screen signs itself)
            projview.drawPixels(frame, &st);
        }
        if (dlg.open) {
            // dim a soft margin around the popup: the glow bleeding
            // through the glyph gaps recedes and the box reads as a
            // layer above the page
            const r = filedialog.FileDialog.rect(cols, rows);
            frame.shadeRect(
                @as(i32, @intCast(r.x0)) - 2,
                @as(i32, @intCast(r.y0 * 2)) - 2,
                @intCast(r.w + 4),
                @intCast(r.h * 2 + 6), // +1 text row: the hanging octave hint
                0.45,
            );
        }
        frame.composite();

        // ---- undo: the gesture ends when the cursor leaves (ONE
        // GESTURE IS ONE STEP), and the popup sees this frame's scope
        syncUndoView(sess, &st);

        // ---- text on top (glyph cells override their two pixels)
        canvas.clear();
        if (st.frame_no < logo_until)
            logoview.drawText(&canvas, &st)
        else
            drawPage(&canvas, &st, &km);
        if (dlg.open) {
            filedialog.FileDialog.setDrawConfig(&cfg);
            dlg.draw(&canvas, &st);
        }

        // ---- on the glass (frontend/*.zig): pixel surface under the
        // cells, glyphs on top — terminal: half-block composite + the
        // dirty-row writer thread; GUI: streaming texture + glyph atlas
        try fe.present(allocator, &canvas, frame, &st);

        // ---- drift-compensating deadline pacing
        const now = std.time.nanoTimestamp();
        if (now < next_deadline) {
            std.Thread.sleep(@intCast(next_deadline - now));
        } else {
            next_deadline = now;
        }
    }
}
