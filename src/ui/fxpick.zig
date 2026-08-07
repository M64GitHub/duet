//! THE FX PICKER (IV.5) — m64's design, verbatim: *pressing ENTER on
//! the FX column opens a popup (scrollable if necessary) list with all
//! effects and a short description of parameters; selecting and ENTER
//! enters the FX. We use the same for note-column effects.*
//!
//! One widget, the pattern page's homes: the SWM grid's FX column and
//! the SD columns' same dialect (big-FX $01-$1F + the small-FX
//! families), and the SW NOTE column's own FX ($6x vibrato, $78
//! portamento, sync/ring, the gates — the "no key yet" shelf item dies
//! here: the picker IS the key). Descriptions come straight from the
//! researched player (docs/RESEARCH-SIDWIZARD.md, credit Hermit) — the
//! UI-explains-itself rule made into a surface.
//!
//! The IT grid's own effect list can move in behind the same widget
//! whenever that polish-shelf item gets pulled (the list is data).

const std = @import("std");

pub const Entry = struct {
    /// The byte the pick enters: the big-FX code, a small-FX family
    /// base ($20..$F0 — the low nibble is the parameter), or the SW
    /// note byte.
    code: u8,
    name: []const u8,
    /// What the parameter means — the hint line under the list.
    desc: []const u8,
    /// A small-FX family: the nibble RIDES the byte, so typing digits
    /// over the cell afterwards is how the value dials.
    family: bool = false,
};

/// Big-FX $01-$1F (one param byte follows in the pattern). $17-$1B are
/// dead aliases of $1C in the real player — and $17 is the SD dialect's
/// own small-FX escape — so they are not offered.
pub const BIG_FX = [_]Entry{
    .{ .code = 0x01, .name = "SLIDE UP", .desc = "vv = speed, added to the pitch every frame" },
    .{ .code = 0x02, .name = "SLIDE DOWN", .desc = "vv = speed, subtracted every frame" },
    .{ .code = 0x03, .name = "TONE PORTAMENTO", .desc = "vv = glide speed toward this row's note" },
    .{ .code = 0x04, .name = "WAVEFORM REG", .desc = "vv = raw waveform/control byte ($FF = legato)" },
    .{ .code = 0x05, .name = "SET AD", .desc = "vv = attack hi / decay lo nibble, raw into the SID" },
    .{ .code = 0x06, .name = "SET SR", .desc = "vv = sustain hi / release lo nibble, raw" },
    .{ .code = 0x07, .name = "SELECT CHORD", .desc = "vv = chord - plays where the arp column calls $7F" },
    .{ .code = 0x08, .name = "VIBRATO", .desc = "vv = amplitude hi / rate lo nibble" },
    .{ .code = 0x09, .name = "WF TABLE JUMP", .desc = "vv = row: waveform table plays from $10 + 3*vv" },
    .{ .code = 0x0A, .name = "PW TABLE JUMP", .desc = "vv = row into the instrument's pulse table" },
    .{ .code = 0x0B, .name = "FLT TABLE JUMP", .desc = "vv = row into the filter table" },
    .{ .code = 0x0C, .name = "CHORD/ARP SPEED", .desc = "vv = arp speed, and the step lands instantly" },
    .{ .code = 0x0D, .name = "DETUNE", .desc = "vv = detune, applied as vv * 8" },
    .{ .code = 0x0E, .name = "SET PULSE WIDTH", .desc = "vv low nibble = PW bits 8-11 (low 8 bits keep)" },
    .{ .code = 0x0F, .name = "SET CUTOFF", .desc = "vv = filter cutoff high byte" },
    .{ .code = 0x10, .name = "MAIN TEMPO", .desc = "vv = frames per row, every track" },
    .{ .code = 0x11, .name = "MAIN FUNKTEMPO", .desc = "vv = tempo nibble PAIR, rows alternate" },
    .{ .code = 0x12, .name = "MAIN TEMPO PROG", .desc = "vv = tempo-program number, every track" },
    .{ .code = 0x13, .name = "TRACK TEMPO", .desc = "vv = frames per row, THIS track" },
    .{ .code = 0x14, .name = "TRACK FUNKTEMPO", .desc = "vv = nibble pair, this track" },
    .{ .code = 0x15, .name = "TRACK TEMPO PROG", .desc = "vv = program number, this track" },
    .{ .code = 0x16, .name = "VIBRATO TYPE", .desc = "vv = 0 rising / 1 delayed / 2 down / 3 up" },
    .{ .code = 0x1C, .name = "CUTOFF SHIFT", .desc = "vv = signed cutoff-hi shift, added every frame" },
    .{ .code = 0x1D, .name = "TRACK DELAY", .desc = "vv = frames (EXTRA driver only - NORMAL ignores)" },
    .{ .code = 0x1E, .name = "NOTE DELAY", .desc = "vv = frames, max tempo-3 (EXTRA driver only)" },
    .{ .code = 0x1F, .name = "SET $D417", .desc = "vv = routing low nibble / resonance high" },
};

/// Small-FX families ($2x..$Fx): the parameter is the LOW NIBBLE of
/// the byte itself — pick the family, then dial x with the digits.
pub const SMALL_FX = [_]Entry{
    .{ .code = 0x20, .name = "ATTACK x", .desc = "x = attack nibble, merged with the instrument's AD", .family = true },
    .{ .code = 0x30, .name = "DECAY x", .desc = "x = decay nibble", .family = true },
    .{ .code = 0x40, .name = "WAVEFORM x", .desc = "x = wf hi-nibble: 8 noise / 4 pulse / 2 saw / 1 tri", .family = true },
    .{ .code = 0x50, .name = "SUSTAIN x", .desc = "x = sustain = the note's volume", .family = true },
    .{ .code = 0x60, .name = "RELEASE x", .desc = "x = release nibble", .family = true },
    .{ .code = 0x70, .name = "CHORD x", .desc = "x = chord 1-15 - needs the arp column's $7F call", .family = true },
    .{ .code = 0x80, .name = "VIB AMPLITUDE x", .desc = "x = vibrato amplitude", .family = true },
    .{ .code = 0x90, .name = "VIB RATE x", .desc = "x = vibrato rate", .family = true },
    .{ .code = 0xA0, .name = "MAIN VOLUME x", .desc = "x = $D418 volume, every voice", .family = true },
    .{ .code = 0xB0, .name = "FILTER BAND x", .desc = "x = band bits: 1 low / 2 band / 4 high", .family = true },
    .{ .code = 0xC0, .name = "CHORD SPEED x", .desc = "x = arp speed, instant step", .family = true },
    .{ .code = 0xD0, .name = "DETUNE x", .desc = "x = detune, applied as x * 8", .family = true },
    .{ .code = 0xE0, .name = "CTRL NIBBLE x", .desc = "x = test/ring/sync control bits", .family = true },
    .{ .code = 0xF0, .name = "RESONANCE x", .desc = "x = filter resonance", .family = true },
};

/// The SW note column's own FX bytes. Vibrato keeps the cell's old
/// amplitude when one is already there (the commit rule in main).
pub const NOTE_FX = [_]Entry{
    .{ .code = 0x60, .name = "VIBRATO $6x", .desc = "amplitude x rides the byte: $60 none .. $6F max", .family = true },
    .{ .code = 0x78, .name = "PORTAMENTO", .desc = "glides to the next note at the instrument's speed" },
    .{ .code = 0x79, .name = "SYNC ON", .desc = "hard-sync with the previous voice (until a WF row)" },
    .{ .code = 0x7A, .name = "SYNC OFF", .desc = "clears the sync bit" },
    .{ .code = 0x7B, .name = "RING ON", .desc = "ring modulation with the previous voice" },
    .{ .code = 0x7C, .name = "RING OFF", .desc = "clears the ring bit" },
    .{ .code = 0x7D, .name = "GATE ON", .desc = "re-opens the gate without restarting the note" },
    .{ .code = 0x7E, .name = "GATE OFF", .desc = "releases the note (the '`' key's byte)" },
};

pub const FX_LIST = BIG_FX ++ SMALL_FX;

/// Which list the popup shows — decided by the FIELD the cursor stood
/// on when ENTER opened it.
pub const Kind = enum { fx, note };

pub fn list(kind: Kind) []const Entry {
    return switch (kind) {
        .fx => &FX_LIST,
        .note => &NOTE_FX,
    };
}

pub const State = struct {
    kind: Kind = .fx,
    sel: usize = 0,
    scroll: usize = 0,
};

/// Land the selection on the entry matching an EXISTING cell byte, so
/// reopening the picker on a placed FX starts where the cell is.
pub fn preselect(st: *State, cur: u8) void {
    const es = list(st.kind);
    for (es, 0..) |e, i| {
        const match = if (e.family) e.code == (cur & 0xF0) else e.code == cur;
        if (match) {
            st.sel = i;
            return;
        }
    }
    st.sel = 0;
}

pub const Key = enum { up, down, page_up, page_down, home, end };

/// Move the selection; `vis` rows are on screen and the scroll follows.
pub fn move(st: *State, vis: usize, k: Key) void {
    const n = list(st.kind).len;
    st.sel = switch (k) {
        .up => st.sel -| 1,
        .down => @min(st.sel + 1, n - 1),
        .page_up => st.sel -| vis,
        .page_down => @min(st.sel + vis, n - 1),
        .home => 0,
        .end => n - 1,
    };
    if (st.sel < st.scroll) st.scroll = st.sel;
    if (vis > 0 and st.sel >= st.scroll + vis) st.scroll = st.sel - vis + 1;
}

pub fn selected(st: *const State) Entry {
    const es = list(st.kind);
    return es[@min(st.sel, es.len - 1)];
}

// ------------------------------------------------------------------ tests

const t = std.testing;

test "the lists carry the researched vocabulary, aliases excluded" {
    // $17-$1B (dead aliases / the SD escape) must never be offered
    for (FX_LIST) |e| {
        try t.expect(!(e.code >= 0x17 and e.code <= 0x1B));
        if (e.family) try t.expectEqual(@as(u8, 0), e.code & 0x0F);
    }
    try t.expectEqual(@as(usize, 26), BIG_FX.len);
    try t.expectEqual(@as(usize, 14), SMALL_FX.len);
    try t.expectEqual(@as(usize, 8), NOTE_FX.len);
}

test "preselect lands on the cell's own effect, families by high nibble" {
    var st = State{ .kind = .fx };
    preselect(&st, 0x03); // tone portamento
    try t.expectEqual(@as(u8, 0x03), selected(&st).code);
    preselect(&st, 0x47); // WAVEFORM family, x=7
    try t.expectEqual(@as(u8, 0x40), selected(&st).code);
    preselect(&st, 0x00); // nothing there: the top of the list
    try t.expectEqual(@as(usize, 0), st.sel);
    st = .{ .kind = .note };
    preselect(&st, 0x6A); // vibrato amplitude A
    try t.expectEqual(@as(u8, 0x60), selected(&st).code);
}

test "move clamps and the scroll follows the selection" {
    var st = State{ .kind = .fx };
    move(&st, 10, .end);
    try t.expectEqual(FX_LIST.len - 1, st.sel);
    try t.expectEqual(FX_LIST.len - 10, st.scroll);
    move(&st, 10, .down); // clamped at the end
    try t.expectEqual(FX_LIST.len - 1, st.sel);
    move(&st, 10, .home);
    try t.expectEqual(@as(usize, 0), st.sel);
    try t.expectEqual(@as(usize, 0), st.scroll);
    move(&st, 10, .page_down);
    try t.expectEqual(@as(usize, 10), st.sel);
}
