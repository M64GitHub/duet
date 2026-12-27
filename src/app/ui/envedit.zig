//! IT envelope editor core (I.2c) — a graph editor over the 25 nodes of
//! one `itf.Envelope`, as the fourth movy-free reducer (patedit,
//! swiedit/smpedit, insedit are the elders): state lives with the
//! caller, every edit comes back as a VALUE, and the unit tests run
//! from the player root.
//!
//! THE MODEL. Nodes are the rows and a node is a POINT ON A GRAPH:
//! UP/DOWN walk nodes (UP from node 0 hands the cursor to insedit's
//! sub-page strip, the MAP's contract), LEFT/RIGHT pick which of the
//! node's two numbers digits address (TICK | VALUE, LEFT off column 0
//! exits to the rack — the left edge means the same thing everywhere),
//! and SHIFT+ARROWS DRAG THE NODE ITSELF, 2D: the dot moves the way
//! the arrow points. That deliberately differs from the MAP's
//! fine/coarse pair — there the nudge works a scalar, here it works a
//! point you are watching move.
//! ENTER inserts a node after the cursor (midpoint tick, interpolated
//! value; the band indices relocate — "a band keeps wrapping the nodes
//! it wrapped", seqReplace's rule), BKSP drops a digit while a number
//! is being typed and deletes the node otherwise, and the letters are
//! the flag verbs ('e' on/off, 's'/'S' sustain, 'l'/'L' loop, 'c'
//! carry, 'f' filter on the pitch page) — free because the piano never
//! reaches inside an editor.
//!
//! THE INVARIANTS ARE THE LOADER'S OWN (it/loader.zig
//! `sanitizeEnvelope`): node 0 is pinned to tick 0, `nodes` never goes
//! below 2 while the envelope carries data ('e' seeds exactly that
//! floor), ticks are strictly monotonic between neighbours, and a band
//! index never names a node that does not exist. An envelope this
//! editor touched reloads byte-identically because it never writes a
//! shape the loader would fix up.
//!
//! LIVE-EDIT SAFETY: every Action carries the WHOLE new envelope as a
//! value; the apply site publishes it through `storeSafe`, the one
//! ordered store path both the editor and undo use — see its comment
//! for the dance (and internal_docs/GOTCHAS.md § Our own architecture).

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const itf = duet.it.format;

pub const Env = itf.Envelope;

pub const TICK_MAX: i32 = 9999; // IT's own editor ceiling
pub const NODES_MAX: u8 = 25; // the format's array
pub const NODES_MIN: u8 = 2; // the loader's floor (sanitizeEnvelope)

/// Which of the instrument's three envelopes — decides the value range
/// (VOL 0..64, PAN/PITCH -32..+32), where the graph's baseline sits,
/// and whether 'f' (the filter flag) is a legal verb (pitch only).
pub const Kind = enum {
    vol,
    pan,
    pitch,

    pub fn minVal(self: Kind) i32 {
        return if (self == .vol) 0 else -32;
    }
    pub fn maxVal(self: Kind) i32 {
        return if (self == .vol) 64 else 32;
    }
    /// The seed level a fresh envelope's flat line sits on.
    pub fn restVal(self: Kind) i8 {
        return if (self == .vol) 64 else 0;
    }
    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .vol => "VOL-ENV",
            .pan => "PAN-ENV",
            .pitch => "PITCH-ENV",
        };
    }
};

// ------------------------------------------------------------ the cursor

/// The node cursor + this editor's own decimal-entry session (embedded
/// in insedit.Editor; insedit delegates here on the envelope pages).
///
/// `typed` is the session's RAW magnitude. smpedit derives the base
/// from the STORED value, which is right when the low clamp is 0 — a
/// tick's low clamp is its left neighbour, so deriving from the stored
/// (clamped) value would corrupt the session: typing 300 between 24
/// and 998 would go 3 -> 25 -> 250 -> 998. The raw survives here and
/// the clamp applies per keystroke on the way out.
pub const Cursor = struct {
    node: u8 = 0,
    col: u8 = 0, // 0 = TICK, 1 = VALUE
    scroll: u8 = 0,
    typing: bool = false,
    digits: u8 = 0,
    typed: u32 = 0,
    /// A minus typed before the first digit (ui/signed.zig has the rule).
    minus: bool = false,
};

pub fn endSession(cur: *Cursor) void {
    cur.typing = false;
    cur.digits = 0;
    cur.typed = 0;
    cur.minus = false;
}

/// A box BKSP emptied draws blank (the smpedit rule).
pub fn entryEmpty(cur: *const Cursor) bool {
    return cur.typing and cur.digits == 0 and !cur.minus;
}

/// A loaded OFF envelope is never truly empty: the LOADER floors
/// `nodes` at 2, so a file's "no envelope" arrives as two zero nodes
/// spanning zero ticks. Zero span carries no shape — arming or
/// ENTERing one seeds the same fresh line a genuinely empty slot gets.
pub fn degenerate(env: *const Env) bool {
    return env.nodes < NODES_MIN or env.points[env.nodes - 1].tick == 0;
}

/// Re-derive what hangs off where the cursor is (another instrument,
/// an undo landing here). Keeps the node when it still exists.
pub fn clampCursor(cur: *Cursor, env: *const Env) void {
    const n: u8 = @max(env.nodes, 1);
    if (cur.node >= n) cur.node = n - 1;
    if (cur.col > 1) cur.col = 1;
    endSession(cur);
}

/// UP/DOWN walk nodes. Returns false when the move leaves the graph
/// upward — the caller puts the cursor on the sub-page strip.
pub fn moveVert(cur: *Cursor, env: *const Env, dy: i8) bool {
    endSession(cur);
    if (dy < 0 and cur.node == 0) return false;
    const n: i32 = @max(env.nodes, 1);
    cur.node = @intCast(std.math.clamp(@as(i32, cur.node) + dy, 0, n - 1));
    return true;
}

pub fn moveHoriz(cur: *Cursor, dx: i8) void {
    endSession(cur);
    cur.col = @intCast(std.math.clamp(@as(i32, cur.col) + dx, 0, 1));
}

pub fn atLeftEdge(cur: *const Cursor) bool {
    return cur.col == 0;
}

/// Keep the cursor's node on screen (the caller owns the scroll — the
/// rack's contract, same as insedit.scrollFollowMap).
pub fn scrollFollow(cur: *Cursor, vis: usize) void {
    if (vis == 0) return;
    if (cur.node < cur.scroll) cur.scroll = cur.node;
    if (@as(usize, cur.node) >= @as(usize, cur.scroll) + vis)
        cur.scroll = @intCast(@as(usize, cur.node) + 1 - @min(vis, 25));
}

// ------------------------------------------------------------- the edits

pub const Action = union(enum) {
    pass, // not this editor's alphabet
    write: Env, // the WHOLE new envelope, as a value
    refuse: []const u8, // with the reason, always
};

fn write(e: Env) Action {
    return .{ .write = e };
}

fn digit(ch: u8) ?u32 {
    return if (ch >= '0' and ch <= '9') ch - '0' else null;
}

/// A tick's legal window: strictly between its neighbours (node 0 is
/// pinned at 0 and never asks).
fn tickLo(env: *const Env, node: usize) i32 {
    return if (node == 0) 0 else @as(i32, env.points[node - 1].tick) + 1;
}

fn tickHi(env: *const Env, node: usize) i32 {
    return if (node + 1 < env.nodes) @as(i32, env.points[node + 1].tick) - 1 else TICK_MAX;
}

fn withTick(env: *const Env, node: usize, v: i32) Env {
    var e = env.*;
    e.points[node].tick = @intCast(std.math.clamp(v, tickLo(env, node), tickHi(env, node)));
    return e;
}

fn withValue(env: *const Env, node: usize, v: i32, kind: Kind) Env {
    var e = env.*;
    e.points[node].value = @intCast(std.math.clamp(v, kind.minVal(), kind.maxVal()));
    return e;
}

/// One printable key. The letters work with or without nodes ('e'
/// seeds); the numeric alphabet needs a node under the cursor.
pub fn key(cur: *Cursor, env: *const Env, kind: Kind, ch: u8) Action {
    switch (ch) {
        'e', 'E' => return toggleOn(cur, env, kind),
        's' => return dropBand(cur, env, .sustain, false),
        'S' => return dropBand(cur, env, .sustain, true),
        'l' => return dropBand(cur, env, .loop, false),
        'L' => return dropBand(cur, env, .loop, true),
        'c', 'C' => return toggleCarry(cur, env),
        'f', 'F' => return toggleFilter(cur, env, kind),
        else => {},
    }
    const is_digit = digit(ch) != null;
    if (!is_digit and ch != '.' and ch != '-') return .pass; // SPACE stays the test note
    if (env.nodes == 0)
        return .{ .refuse = "empty envelope - 'e' arms it with 2 nodes" };
    if (ch == '-') {
        // `-12` as it is printed, and behind the digits the other sign —
        // vol has none
        if (kind == .vol or cur.col != 1) return .pass;
        if (!cur.typing) endSession(cur);
        cur.minus = !cur.minus;
        cur.typing = true;
        return write(withValue(env, cur.node, -@as(i32, env.points[cur.node].value), kind));
    }
    if (cur.col == 0 and cur.node == 0)
        return .{ .refuse = "node 0 anchors tick 0 - its VALUE edits, its tick is the origin" };
    // SHAPING ARMS a shapeless envelope (m64, s28): 'e' and ENTER
    // already seed on the way in, and typing a value is the same
    // intent — the keystroke lands on the seeded line instead of
    // sculpting an OFF zero-graph the player then ignores (the live
    // dot stayed dark and nothing said why). A REAL off envelope
    // (shaped, then 'e'-disarmed) is deliberate and stays untouched.
    var armed_base: Env = undefined;
    const base: *const Env = if (!env.on and degenerate(env)) blk: {
        armed_base = seededEnv(env, kind);
        break :blk &armed_base;
    } else env;
    if (ch == '.') {
        endSession(cur);
        cur.typing = true;
        if (cur.col == 0)
            return write(withTick(base, cur.node, tickLo(base, cur.node)));
        return write(withValue(base, cur.node, 0, kind));
    }
    const d = digit(ch).?;
    const fresh = !cur.typing or cur.digits == 0;
    // the sign the box shows; on a 0 the minus that was typed
    const now: i32 = base.points[cur.node].value;
    cur.minus = kind != .vol and cur.typing and if (fresh or now == 0) cur.minus else now < 0;
    cur.typed = if (fresh) d else @min(cur.typed * 10 + d, 99999);
    cur.typing = true;
    cur.digits = if (fresh) 1 else cur.digits + 1;
    if (cur.col == 0)
        return write(withTick(base, cur.node, @intCast(cur.typed)));
    const mag: i32 = @intCast(cur.typed);
    return write(withValue(base, cur.node, if (cur.minus) -mag else mag, kind));
}

/// SHIFT+ARROWS: drag the node the way the arrow points — dtick along
/// the time axis, dval up and down the graph. ±1 per press; kitty
/// Repeat events pass inside the editors, so holding one drags.
pub fn nudge(cur: *Cursor, env: *const Env, kind: Kind, dtick: i8, dval: i8) Action {
    endSession(cur);
    if (env.nodes == 0)
        return .{ .refuse = "empty envelope - 'e' arms it with 2 nodes" };
    // shaping ARMS a shapeless envelope — the drag lands on the seeded
    // line (see `key` for the whole story; m64, s28)
    var armed_base: Env = undefined;
    const base: *const Env = if (!env.on and degenerate(env)) blk: {
        armed_base = seededEnv(env, kind);
        break :blk &armed_base;
    } else env;
    if (dtick != 0) {
        if (cur.node == 0)
            return .{ .refuse = "node 0 anchors tick 0 - it does not slide" };
        const tk: i32 = base.points[cur.node].tick;
        const nv = std.math.clamp(tk + dtick, tickLo(base, cur.node), tickHi(base, cur.node));
        if (nv == tk) return .pass; // parked against a neighbour
        return write(withTick(base, cur.node, nv));
    }
    const v: i32 = base.points[cur.node].value;
    const nv = std.math.clamp(v + dval, kind.minVal(), kind.maxVal());
    if (nv == v) return .pass;
    return write(withValue(base, cur.node, nv, kind));
}

/// The envelope's value at an arbitrary tick — the stroke's own
/// piecewise-linear read. The LIVE DOT (I.2e) uses it to sit ON the
/// drawn curve; pixel-resolution honesty, not the player's envEval.
pub fn valueAt(env: *const Env, tick: i32) i32 {
    if (env.nodes == 0) return 0;
    if (tick <= env.points[0].tick) return env.points[0].value;
    var k: usize = 0;
    while (k + 1 < env.nodes) : (k += 1) {
        const t0: i32 = env.points[k].tick;
        const t1: i32 = env.points[k + 1].tick;
        if (tick <= t1) {
            if (t1 <= t0) return env.points[k + 1].value;
            return @as(i32, env.points[k].value) +
                @divTrunc((@as(i32, env.points[k + 1].value) - @as(i32, env.points[k].value)) * (tick - t0), t1 - t0);
        }
    }
    return env.points[env.nodes - 1].value;
}

/// ENTER: a new node after the cursor — midpoint tick, interpolated
/// value; past the last node it steps 24 ticks on at the same level.
/// The cursor moves ONTO what it made (only after the caller applies
/// the write — decide, then move).
pub fn insert(cur: *Cursor, env: *const Env, kind: Kind) Action {
    endSession(cur);
    if (degenerate(env)) return seed(env, kind); // ENTER is the other road in
    if (env.nodes >= NODES_MAX)
        return .{ .refuse = "IT holds 25 nodes - BKSP one first" };
    var e = env.*;
    const k: usize = cur.node;
    const t0: i32 = e.points[k].tick;
    var nt: i32 = undefined;
    var nv: i32 = undefined;
    if (k + 1 < e.nodes) {
        const t1: i32 = e.points[k + 1].tick;
        if (t1 - t0 < 2)
            return .{ .refuse = "no room: the next node is 1 tick away" };
        nt = t0 + @divTrunc(t1 - t0, 2);
        nv = @divTrunc(@as(i32, e.points[k].value) + @as(i32, e.points[k + 1].value), 2);
    } else {
        if (t0 >= TICK_MAX)
            return .{ .refuse = "tick 9999 is the end of the graph" };
        const step: i32 = @min(@as(i32, 24), TICK_MAX - t0);
        nt = t0 + step;
        nv = e.points[k].value;
    }
    var i: usize = e.nodes;
    while (i > k + 1) : (i -= 1) e.points[i] = e.points[i - 1];
    e.points[k + 1] = .{ .tick = @intCast(nt), .value = @intCast(nv) };
    e.nodes += 1;
    // a band keeps wrapping the nodes it wrapped: edges past the seam
    // slide up, an edge ON the cursor stays (the new node lands inside
    // a band that spanned the gap, outside one that ended here)
    if (e.loop_begin > k) e.loop_begin += 1;
    if (e.loop_end > k) e.loop_end += 1;
    if (e.sus_begin > k) e.sus_begin += 1;
    if (e.sus_end > k) e.sus_end += 1;
    cur.node = @intCast(k + 1);
    return write(e);
}

/// BKSP: drop a digit while a number is being typed; delete the node
/// otherwise. Node 0 and the 2-node floor refuse — with the way out.
pub fn backspace(cur: *Cursor, env: *const Env, kind: Kind) Action {
    if (cur.typing) {
        if (cur.digits == 0) { // already empty, or only the minus was there
            if (cur.minus) endSession(cur);
            return .pass;
        }
        if (cur.digits == 1) cur.minus = false; // it goes with the last digit
        cur.digits -= 1;
        cur.typed /= 10;
        if (cur.col == 0) {
            if (cur.node == 0) return .pass;
            return write(withTick(env, cur.node, @intCast(cur.typed)));
        }
        const neg = env.points[cur.node].value < 0;
        const mag: i32 = @intCast(cur.typed);
        return write(withValue(env, cur.node, if (neg) -mag else mag, kind));
    }
    if (env.nodes == 0)
        return .{ .refuse = "empty envelope - 'e' arms it with 2 nodes" };
    if (cur.node == 0)
        return .{ .refuse = "node 0 anchors tick 0 - it stays" };
    if (env.nodes <= NODES_MIN)
        return .{ .refuse = "an IT envelope keeps 2 nodes - 'e' turns it off instead" };
    var e = env.*;
    const k: usize = cur.node;
    var i: usize = k;
    while (i + 1 < e.nodes) : (i += 1) e.points[i] = e.points[i + 1];
    e.nodes -= 1;
    // band edges walk down past the gap; an edge ON the deleted node
    // lands on the one before it (k >= 1 always: node 0 never deletes)
    e.loop_begin -|= @intFromBool(e.loop_begin >= k);
    e.loop_end -|= @intFromBool(e.loop_end >= k);
    e.sus_begin -|= @intFromBool(e.sus_begin >= k);
    e.sus_end -|= @intFromBool(e.sus_end >= k);
    if (cur.node >= e.nodes) cur.node = e.nodes - 1;
    return write(e);
}

/// 'e': arm or disarm. Arming an envelope that carries NO SHAPE (a
/// fresh instrument's empty slot, or a loaded file's two zero nodes —
/// see `degenerate`) seeds the floor: two nodes, a flat line at the
/// kind's resting level, 24 ticks apart — so what turns on is
/// something you can already hear and drag. A real OFF envelope keeps
/// its nodes and just flips.
fn toggleOn(cur: *Cursor, env: *const Env, kind: Kind) Action {
    endSession(cur);
    if (!env.on and degenerate(env)) return seed(env, kind);
    var e = env.*;
    e.on = !e.on;
    return write(e);
}

fn seed(env: *const Env, kind: Kind) Action {
    return write(seededEnv(env, kind));
}

/// The seeded shape as a value — `seed`'s body, reused by the
/// ARM-BY-SHAPING rule (see `key`/`nudge`): a value edit on a
/// shapeless envelope lands on this line instead of the zero graph.
fn seededEnv(env: *const Env, kind: Kind) Env {
    var e = env.*;
    e.nodes = NODES_MIN;
    e.points[0] = .{ .tick = 0, .value = kind.restVal() };
    e.points[1] = .{ .tick = 24, .value = kind.restVal() };
    e.loop_begin = 0;
    e.loop_end = 0;
    e.sus_begin = 0;
    e.sus_end = 0;
    e.on = true;
    return e;
}

const Band = enum { sustain, loop };

/// 's'/'l' drop the band ON the cursor's node (a one-node band; on its
/// own node again it comes OFF). 'S'/'L' extend the live band's nearer
/// edge to the cursor.
fn dropBand(cur: *Cursor, env: *const Env, band: Band, extend: bool) Action {
    endSession(cur);
    if (env.nodes == 0)
        return .{ .refuse = "empty envelope - 'e' arms it with 2 nodes" };
    var e = env.*;
    const k: u8 = cur.node;
    const on = if (band == .sustain) &e.sustain else &e.loop;
    const begin = if (band == .sustain) &e.sus_begin else &e.loop_begin;
    const end = if (band == .sustain) &e.sus_end else &e.loop_end;
    if (extend and on.*) {
        if (k >= begin.*) end.* = k else begin.* = k;
    } else if (on.* and begin.* == k and end.* == k) {
        on.* = false;
    } else {
        on.* = true;
        begin.* = k;
        end.* = k;
    }
    return write(e);
}

fn toggleCarry(cur: *Cursor, env: *const Env) Action {
    endSession(cur);
    var e = env.*;
    e.carry = !e.carry;
    return write(e);
}

fn toggleFilter(cur: *Cursor, env: *const Env, kind: Kind) Action {
    if (kind != .pitch)
        return .{ .refuse = "the filter flag lives on the PITCH page" };
    endSession(cur);
    var e = env.*;
    e.filter = !e.filter;
    return write(e);
}

// ------------------------------------------------- the live publish path

/// Publish a whole envelope into the LIVE one — the ONE store path the
/// editor and undo share (writeCell's rule: undo must not restore
/// state less carefully than the edit that made it).
///
/// THE DANCE. `envTick` runs on the audio thread and indexes
/// `points[nodes - 1]` and `points[sus_end]`/`points[loop_*]` with no
/// lock, so two invariants must hold at EVERY instant, not just before
/// and after: `nodes >= 2` whenever a voice can be reading (the
/// loader's floor; the reducer never writes less), and every band
/// index `< nodes`. Growing therefore lands the points payload first,
/// the count second and the indices last (old indices stay valid under
/// the new count); shrinking is the exact reverse (new indices are
/// valid under the old count). Flags land after the geometry they
/// describe, `on` last of all. What this does NOT protect — and does
/// not need to — is value coherence: a reader can see half-copied
/// points or a begin/end pair mid-swap for one tick. The indices stay
/// bounded, so the worst case is one tick of the wrong SHAPE, the same
/// accepted class as smpedit's mid-update loop window.
pub fn storeSafe(dst: *Env, src: Env) void {
    if (src.nodes >= dst.nodes) {
        dst.points = src.points;
        dst.nodes = src.nodes;
        dst.loop_begin = src.loop_begin;
        dst.loop_end = src.loop_end;
        dst.sus_begin = src.sus_begin;
        dst.sus_end = src.sus_end;
    } else {
        dst.loop_begin = src.loop_begin;
        dst.loop_end = src.loop_end;
        dst.sus_begin = src.sus_begin;
        dst.sus_end = src.sus_end;
        dst.nodes = src.nodes;
        dst.points = src.points;
    }
    dst.sustain = src.sustain;
    dst.loop = src.loop;
    dst.carry = src.carry;
    dst.filter = src.filter;
    dst.on = src.on;
}

// -------------------------------------------------------- what it MEANS

/// The hint line — the teaching half. For an envelope that is what the
/// bands DO to a held and a released note, which is the part of IT
/// nobody remembers right.
pub fn describe(cur: *const Cursor, env: *const Env, kind: Kind, buf: []u8) []const u8 {
    if (entryEmpty(cur))
        return "empty - type the new number (the old one is gone)";
    if (degenerate(env))
        return fmt(buf, "{s} carries no shape - 'e' or ENTER seeds a 2-node line", .{kind.label()});
    const p = env.points[@min(cur.node, env.nodes - 1)];
    if (cur.col == 0) {
        if (cur.node == 0)
            return fmt(buf, "NODE 0 sits at tick 0, {s} - the envelope starts here", .{
                valText(kind, p.value, buf[120..]),
            });
        return fmt(buf, "NODE {d} at tick {d} ({d} rows at speed 6){s} - SH+arrows drag it", .{
            cur.node, p.tick, @divTrunc(@as(u32, p.tick), 6), bandTag(env, cur.node),
        });
    }
    return switch (kind) {
        .vol => if (env.sustain and cur.node >= env.sus_begin and cur.node <= env.sus_end)
            fmt(buf, "level {d}/64 IN THE SUSTAIN - held notes cycle here, release runs on", .{p.value})
        else if (env.loop and cur.node >= env.loop_begin and cur.node <= env.loop_end)
            fmt(buf, "level {d}/64 IN THE LOOP - it cycles until the note fades out", .{p.value})
        else
            fmt(buf, "NODE {d} level {d}/64 - 's' sustain  'l' loop  'c' carry, on this node", .{
                cur.node, p.value,
            }),
        .pan => fmt(buf, "NODE {d} pan {s} - added to the channel's pan, +right -left", .{
            cur.node, valText(kind, p.value, buf[120..]),
        }),
        .pitch => if (env.filter)
            fmt(buf, "NODE {d} = {d}: filter sweep - +32 wide open (= no envelope), 0 half, -32 shut", .{
                cur.node, p.value,
            })
        else
            fmt(buf, "NODE {d} bend {s} semitone{s} - 'f' makes this the FILTER envelope", .{
                cur.node,
                semiText(p.value, buf[120..]),
                if (p.value == 4 or p.value == -4) "" else "s",
            }),
    };
}

fn bandTag(env: *const Env, node: u8) []const u8 {
    const in_sus = env.sustain and node >= env.sus_begin and node <= env.sus_end;
    const in_loop = env.loop and node >= env.loop_begin and node <= env.loop_end;
    if (in_sus and in_loop) return " [sus+loop]";
    if (in_sus) return " [sustain]";
    if (in_loop) return " [loop]";
    return "";
}

fn valText(kind: Kind, v: i8, buf: []u8) []const u8 {
    if (kind == .vol) return std.fmt.bufPrint(buf, "level {d}", .{v}) catch "?";
    if (v == 0) return "centre 0";
    return std.fmt.bufPrint(buf, "{s}{d}", .{
        @as([]const u8, if (v > 0) "+" else ""), v,
    }) catch "?";
}

/// A pitch node's value in semitones: the player slides freq by
/// value*16 per tick and 64 linear-slide units are one semitone.
fn semiText(v: i8, buf: []u8) []const u8 {
    const quarters = @as(i32, v); // v*16/64 semitones = v/4
    return std.fmt.bufPrint(buf, "{s}{d}.{d:0>2}", .{
        @as([]const u8, if (quarters < 0) "-" else "+"),
        @divTrunc(@abs(quarters), 4),
        @rem(@abs(quarters), 4) * 25,
    }) catch "?";
}

fn fmt(buf: []u8, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf[0..@min(buf.len, 120)], f, args) catch "";
}

// ---------------------------------------------------------------- tests

const t = std.testing;

fn testEnv() Env {
    var e = Env{ .on = true, .nodes = 4 };
    e.points[0] = .{ .tick = 0, .value = 64 };
    e.points[1] = .{ .tick = 24, .value = 32 };
    e.points[2] = .{ .tick = 60, .value = 48 };
    e.points[3] = .{ .tick = 100, .value = 0 };
    return e;
}

fn applied(a: Action) !Env {
    return switch (a) {
        .write => |e| e,
        else => error.NotWritten,
    };
}

test "'e' seeds an envelope that carries no shape" {
    var cur = Cursor{};
    const empty = Env{};
    const e = try applied(key(&cur, &empty, .vol, 'e'));
    try t.expect(e.on);
    try t.expectEqual(NODES_MIN, e.nodes);
    try t.expectEqual(@as(u16, 0), e.points[0].tick);
    try t.expectEqual(@as(i8, 64), e.points[0].value);
    try t.expectEqual(@as(u16, 24), e.points[1].tick);
    // a pan seed rests at centre
    const p = try applied(key(&cur, &empty, .pan, 'e'));
    try t.expectEqual(@as(i8, 0), p.points[0].value);
    // A LOADED file's "no envelope" is NOT nodes == 0: the loader
    // floors nodes at 2, so it arrives as two zero nodes spanning
    // zero ticks — arming that must seed too, or the first 'e' a user
    // ever presses turns on a graph with nothing in it (the bug the
    // first live run of this editor actually hit).
    const loaded_off = Env{ .nodes = 2 }; // both points tick 0, val 0
    try t.expect(degenerate(&loaded_off));
    const s = try applied(key(&cur, &loaded_off, .vol, 'e'));
    try t.expect(s.on);
    try t.expectEqual(@as(u16, 24), s.points[1].tick);
    try t.expectEqual(@as(i8, 64), s.points[1].value);
    // ENTER on the same shape takes the same road
    const s2 = try applied(insert(&cur, &loaded_off, .vol));
    try t.expectEqual(@as(u16, 24), s2.points[1].tick);
    // ... and 'e' on a REAL off envelope keeps its nodes, just flips
    var full = testEnv();
    full.on = false;
    try t.expect(!degenerate(&full));
    const on = try applied(key(&cur, &full, .vol, 'e'));
    try t.expect(on.on);
    try t.expectEqual(@as(u8, 4), on.nodes);
    const full_on = testEnv();
    const off = try applied(key(&cur, &full_on, .vol, 'e'));
    try t.expect(!off.on);
    try t.expectEqual(@as(u8, 4), off.nodes);
}

test "tick typing: the raw session survives the neighbour clamp" {
    var cur = Cursor{ .node = 2, .col = 0 };
    var env = testEnv(); // node 2 sits between 24 and 100
    env = try applied(key(&cur, &env, .vol, '3')); // 3 clamps up to 25
    try t.expectEqual(@as(u16, 25), env.points[2].tick);
    env = try applied(key(&cur, &env, .vol, '0')); // raw 30, in range
    try t.expectEqual(@as(u16, 30), env.points[2].tick);
    env = try applied(key(&cur, &env, .vol, '0')); // raw 300 clamps to 99
    try t.expectEqual(@as(u16, 99), env.points[2].tick);
    // BKSP mid-session drops a digit of the RAW number
    env = try applied(backspace(&cur, &env, .vol));
    try t.expectEqual(@as(u16, 30), env.points[2].tick);
    // any move ends the session; BKSP then DELETES the node
    _ = moveVert(&cur, &env, 0);
    const del = try applied(backspace(&cur, &env, .vol));
    try t.expectEqual(@as(u8, 3), del.nodes);
}

test "node 0 anchors tick 0: tick edits refuse, its value still types" {
    var cur = Cursor{ .node = 0, .col = 0 };
    const env = testEnv();
    try t.expect(key(&cur, &env, .vol, '5') == .refuse);
    try t.expect(nudge(&cur, &env, .vol, 1, 0) == .refuse);
    try t.expect(backspace(&cur, &env, .vol) == .refuse);
    cur.col = 1;
    const e = try applied(key(&cur, &env, .vol, '5'));
    try t.expectEqual(@as(i8, 5), e.points[0].value);
}

test "the 2D nudge: ticks stay strictly monotonic, values clamp to kind" {
    var cur = Cursor{ .node = 1 };
    var env = testEnv();
    var guard: usize = 0;
    while (guard < 40) : (guard += 1) {
        switch (nudge(&cur, &env, .vol, -1, 0)) {
            .write => |e| env = e,
            else => break,
        }
    }
    try t.expectEqual(@as(u16, 1), env.points[1].tick); // parked next to 0
    guard = 0;
    while (guard < 80) : (guard += 1) {
        switch (nudge(&cur, &env, .vol, 0, 1)) {
            .write => |e| env = e,
            else => break,
        }
    }
    try t.expectEqual(@as(i8, 64), env.points[1].value); // the VOL ceiling
    // pan goes signed: down through zero to -32
    cur.node = 0;
    var pan = Env{ .on = true, .nodes = 2 };
    pan.points[1].tick = 24;
    guard = 0;
    while (guard < 80) : (guard += 1) {
        switch (nudge(&cur, &pan, .pan, 0, -1)) {
            .write => |e| pan = e,
            else => break,
        }
    }
    try t.expectEqual(@as(i8, -32), pan.points[0].value);
}

test "'-' flips a signed value and vol refuses the sign" {
    var cur = Cursor{ .node = 1, .col = 1 };
    var pan = testEnv();
    pan.points[1].value = 12;
    const e = try applied(key(&cur, &pan, .pan, '-'));
    try t.expectEqual(@as(i8, -12), e.points[1].value);
    try t.expect(key(&cur, &pan, .vol, '-') == .pass);
}

test "XXXV.3: a node's value typed as -12, the minus first" {
    for ([_]i8{ 0, 7, -7 }) |from| {
        var cur = Cursor{ .node = 1, .col = 1 };
        var env = testEnv();
        env.points[1].value = from;
        for ("-12") |ch| env = try applied(key(&cur, &env, .pan, ch));
        try t.expectEqual(@as(i8, -12), env.points[1].value);
        env = try applied(key(&cur, &env, .pan, '-')); // behind it, the other sign
        try t.expectEqual(@as(i8, 12), env.points[1].value);
        endSession(&cur);
        for ("12") |ch| env = try applied(key(&cur, &env, .pan, ch));
        try t.expectEqual(@as(i8, 12), env.points[1].value);
        // a minus alone, taken back: no node goes with it
        endSession(&cur);
        env = try applied(key(&cur, &env, .pan, '-'));
        try t.expect(!entryEmpty(&cur));
        try t.expect(backspace(&cur, &env, .pan) == .pass);
        env = try applied(key(&cur, &env, .pan, '3'));
        try t.expectEqual(@as(i8, 3), env.points[1].value);
    }
}

test "insert: midpoint node, bands keep wrapping what they wrapped" {
    var cur = Cursor{ .node = 1 };
    var env = testEnv();
    env.sustain = true;
    env.sus_begin = 2;
    env.sus_end = 3;
    env.loop = true;
    env.loop_begin = 0;
    env.loop_end = 1;
    const e = try applied(insert(&cur, &env, .vol));
    try t.expectEqual(@as(u8, 5), e.nodes);
    try t.expectEqual(@as(u16, 42), e.points[2].tick); // (24+60)/2
    try t.expectEqual(@as(i8, 40), e.points[2].value); // (32+48)/2
    try t.expectEqual(@as(u8, 2), cur.node); // standing on what it made
    // the sustain sat PAST the seam: both edges slid up
    try t.expectEqual(@as(u8, 3), e.sus_begin);
    try t.expectEqual(@as(u8, 4), e.sus_end);
    // the loop ended ON the cursor: it did not grow
    try t.expectEqual(@as(u8, 0), e.loop_begin);
    try t.expectEqual(@as(u8, 1), e.loop_end);
    // past the last node: a step on at the same level
    var cur2 = Cursor{ .node = 4 };
    const e2 = try applied(insert(&cur2, &e, .vol));
    try t.expectEqual(@as(u16, 124), e2.points[5].tick);
    try t.expectEqual(@as(i8, 0), e2.points[5].value);
    // adjacent ticks leave no room
    var tight = testEnv();
    tight.points[2].tick = 25;
    var cur3 = Cursor{ .node = 1 };
    try t.expect(insert(&cur3, &tight, .vol) == .refuse);
}

test "the 25-node cap and the 2-node floor both refuse with a reason" {
    var cur = Cursor{};
    var env = testEnv();
    env.nodes = 25;
    for (&env.points, 0..) |*p, i| p.* = .{ .tick = @intCast(i * 10), .value = 0 };
    try t.expect(insert(&cur, &env, .vol) == .refuse);
    var two = Env{ .on = true, .nodes = 2 };
    two.points[1].tick = 24;
    cur.node = 1;
    try t.expect(backspace(&cur, &two, .vol) == .refuse);
}

test "delete: band edges walk down; an edge on the node lands before it" {
    var cur = Cursor{ .node = 2 };
    var env = testEnv();
    env.sustain = true;
    env.sus_begin = 2;
    env.sus_end = 2; // the band IS the deleted node
    env.loop = true;
    env.loop_begin = 1;
    env.loop_end = 3;
    const e = try applied(backspace(&cur, &env, .vol));
    try t.expectEqual(@as(u8, 3), e.nodes);
    try t.expectEqual(@as(u16, 100), e.points[2].tick); // the old node 3
    try t.expectEqual(@as(u8, 1), e.sus_begin);
    try t.expectEqual(@as(u8, 1), e.sus_end);
    try t.expectEqual(@as(u8, 1), e.loop_begin);
    try t.expectEqual(@as(u8, 2), e.loop_end);
    // every index still names a live node
    try t.expect(e.sus_end < e.nodes and e.loop_end < e.nodes);
}

test "'s' drops, moves, and takes away the sustain; 'S' extends it" {
    var cur = Cursor{ .node = 1 };
    var env = testEnv();
    env = try applied(key(&cur, &env, .vol, 's'));
    try t.expect(env.sustain);
    try t.expectEqual(@as(u8, 1), env.sus_begin);
    try t.expectEqual(@as(u8, 1), env.sus_end);
    cur.node = 3;
    env = try applied(key(&cur, &env, .vol, 'S')); // extend down to 3
    try t.expectEqual(@as(u8, 1), env.sus_begin);
    try t.expectEqual(@as(u8, 3), env.sus_end);
    cur.node = 2;
    env = try applied(key(&cur, &env, .vol, 's')); // drop it HERE instead
    try t.expectEqual(@as(u8, 2), env.sus_begin);
    try t.expectEqual(@as(u8, 2), env.sus_end);
    env = try applied(key(&cur, &env, .vol, 's')); // its own node: off
    try t.expect(!env.sustain);
    // the loop pair is the same verb one letter over
    env = try applied(key(&cur, &env, .vol, 'l'));
    try t.expect(env.loop);
    try t.expectEqual(@as(u8, 2), env.loop_begin);
}

test "'f' is the pitch page's verb and refuses elsewhere" {
    var cur = Cursor{};
    const env = testEnv();
    try t.expect(key(&cur, &env, .vol, 'f') == .refuse);
    const e = try applied(key(&cur, &env, .pitch, 'f'));
    try t.expect(e.filter);
}

// ARM-BY-SHAPING (m64, s28): every road into a shapeless envelope arms
// it — 'e' and ENTER seeded already; a drag or a typed digit now lands
// on the seeded line too. The live report: fresh +I##, drag a small
// vol envelope, jam — silence-shaped-nothing and a dark dot, because
// the sculpted graph was OFF and only a "--" two panes up said so.
test "shaping a shapeless envelope ARMS it; a disarmed REAL one stays off" {
    var cur = Cursor{ .node = 1, .col = 1 };
    // a loaded "no envelope": two zero nodes, zero span, off
    const off = Env{ .nodes = 2 };
    // dragging a VALUE on it: the edit rides the seeded line, armed
    const dragged = nudge(&cur, &off, .vol, 0, -5).write;
    try std.testing.expect(dragged.on);
    try std.testing.expectEqual(@as(u8, 2), dragged.nodes);
    try std.testing.expectEqual(@as(u16, 24), dragged.points[1].tick); // the seed span
    try std.testing.expectEqual(@as(i8, 64 - 5), dragged.points[1].value); // rest, nudged
    // typing a value arms the same way
    var cur2 = Cursor{ .node = 1, .col = 1 };
    const typed = key(&cur2, &off, .vol, '3').write;
    try std.testing.expect(typed.on);
    try std.testing.expectEqual(@as(i8, 3), typed.points[1].value);
    // a REAL envelope the user 'e'-disarmed keeps its shape AND its off
    var real = Env{ .nodes = 3, .on = false };
    real.points[0] = .{ .tick = 0, .value = 10 };
    real.points[1] = .{ .tick = 30, .value = 60 };
    real.points[2] = .{ .tick = 90, .value = 0 };
    var cur3 = Cursor{ .node = 1, .col = 1 };
    const edited = nudge(&cur3, &real, .vol, 0, 1).write;
    try std.testing.expect(!edited.on); // deliberate off stays off
    try std.testing.expectEqual(@as(i8, 61), edited.points[1].value);
    try std.testing.expectEqual(@as(u8, 3), edited.nodes); // shape kept
}

test "storeSafe lands the whole value, growing and shrinking" {
    var live = Env{};
    // the seed gesture end to end: 'e' on an empty envelope, applied
    var cur = Cursor{};
    switch (key(&cur, &live, .pan, 'e')) {
        .write => |e| storeSafe(&live, e),
        else => return error.NotWritten,
    }
    try t.expectEqual(@as(u16, 24), live.points[1].tick);
    try t.expect(live.on);
    const grown = testEnv();
    storeSafe(&live, grown);
    try t.expectEqual(grown, live);
    var shrunk = grown;
    shrunk.nodes = 2;
    shrunk.sustain = true;
    shrunk.sus_begin = 1;
    shrunk.sus_end = 1;
    storeSafe(&live, shrunk);
    try t.expectEqual(shrunk, live);
    // the ORDERING is the point and cannot be raced in a unit test:
    // grow = points, count, indices; shrink = the reverse — so a
    // concurrent envTick never sees an index >= nodes (see the doc
    // comment; the GOTCHAS entry names the invariant).
}

test "navigation: UP from node 0 leaves for the strip, LEFT edge is col 0" {
    var cur = Cursor{ .node = 2, .col = 1 };
    const env = testEnv();
    try t.expect(moveVert(&cur, &env, -1));
    try t.expect(moveVert(&cur, &env, -1));
    try t.expect(!moveVert(&cur, &env, -1)); // the strip's turn
    try t.expect(!atLeftEdge(&cur));
    moveHoriz(&cur, -1);
    try t.expect(atLeftEdge(&cur));
    var i: usize = 0;
    while (i < 10) : (i += 1) _ = moveVert(&cur, &env, 1);
    try t.expectEqual(@as(u8, 3), cur.node); // clamped at the last node
    clampCursor(&cur, &Env{ .nodes = 2 });
    try t.expectEqual(@as(u8, 1), cur.node);
}

test "every state describes itself" {
    var buf: [200]u8 = undefined;
    var cur = Cursor{};
    const empty = Env{};
    try t.expect(describe(&cur, &empty, .vol, &buf).len > 0);
    var env = testEnv();
    env.sustain = true;
    env.sus_begin = 1;
    env.sus_end = 2;
    env.loop = true;
    env.loop_begin = 2;
    env.loop_end = 3;
    for ([_]Kind{ .vol, .pan, .pitch }) |k| {
        var node: u8 = 0;
        while (node < 4) : (node += 1) {
            cur.node = node;
            cur.col = 0;
            try t.expect(describe(&cur, &env, k, &buf).len > 0);
            cur.col = 1;
            try t.expect(describe(&cur, &env, k, &buf).len > 0);
        }
    }
    env.filter = true;
    try t.expect(describe(&cur, &env, .pitch, &buf).len > 0);
}
