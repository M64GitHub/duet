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
//! researched player (internal_docs/RESEARCH-SIDWIZARD.md, credit Hermit) — the
//! UI-explains-itself rule made into a surface.
//!
//! THE IT DIALECT (s43) moved in behind the same widget, as the s37
//! header promised — the list is data. m64's question answered on the
//! screen where it is asked: **IT's note column has no effects**, but
//! its VOLUME column carries ten commands of its own, and DUET had no
//! key for nine of them. So the picker is the key there too:
//!   VOL column   -> the ten volume commands (v p a b c d e f g h)
//!   FX column    -> the 26 letters, A..Z
//!   PARAM column -> the S family when the cell is an Sxx, else A..Z
//! and the S row DRILLS instead of committing (the sub-command is the
//! parameter's high nibble, so it is one level down, not one letter
//! across). Descriptions are what THIS engine plays — where DUET
//! ignores an IT effect the line says so rather than implying it.
//!
//! THE INS COLUMN (VII.5, m64's ask) is the fourth home, and the one
//! the refusal opened: VII.3 made ENTER on an ins number JUMP to that
//! instrument, so a `$3F` or a `$40+` there had to say *"not an
//! instrument"* — the same key, the BYTE deciding, and a byte that is
//! not an instrument now PICKS instead of complaining. Its list is
//! `INS_FX`: the four families that fit $40-$7F, taken out of
//! `SMALL_FX` itself, plus the `$3F` tie.

const std = @import("std");
const duet = @import("duet"); // THE LIBRARY (XXI.c) — every engine name comes through the module
const itf = duet.it.format;
const patedit = @import("patedit.zig");
const fxm = duet.audio.fx;
const dustm = duet.sid.dust; // XIII.c — the two mod lists
const duskm = duet.sid.dusk; // XIV.d — DUSK's own two
const swiedit = @import("swiedit.zig"); // s143c — the S## tables' special bytes
const chordedit = @import("chordedit.zig"); // ... and the chord face's two marks

pub const Entry = struct {
    /// The byte the pick enters: the big-FX code, a small-FX family
    /// base ($20..$F0 — the low nibble is the parameter), the SW note
    /// byte, an IT effect index (1..26 = A..Z), an Sxx sub-command in
    /// its HIGH nibble, or an itf.VolCmd's own enum value.
    code: u8,
    name: []const u8,
    /// What the parameter means — the hint line under the list.
    desc: []const u8,
    /// A small-FX family: the nibble RIDES the byte, so typing digits
    /// over the cell afterwards is how the value dials.
    family: bool = false,
    /// How the popup SPELLS the code. Empty = the SW dialect's hex
    /// (`03`, `4x`); the IT lists carry their own spelling, because a
    /// tracker's effects are letters, not numbers.
    label: []const u8 = "",
    /// Picking this row opens ANOTHER list instead of committing (IT's
    /// S family — ENTER walks in, it does not enter a byte).
    drill: ?Kind = null,
    /// A DOOR, not an effect: `code` addresses nothing, so `preselect`
    /// must never land on it (M33's DUET FX row sits in two lists whose
    /// bytes it does not share).
    marker: bool = false,
    /// s143c THE SPECIAL-BYTE PICKER: which byte of a 3-byte table row
    /// this pick lands in (the SWI tables' lists — 0 the command
    /// column, 1 the operand, 2 the third). Every other list is one
    /// cell and leaves it 0.
    col: u8 = 0,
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
    .{ .code = 0x0D, .name = "DETUNE", .desc = "vv = detune, as it is (Dx is times 8)" },
    .{ .code = 0x0E, .name = "SET PULSE WIDTH", .desc = "vv low nibble = PW bits 8-11 (low 8 bits keep)" },
    .{ .code = 0x0F, .name = "SET CUTOFF", .desc = "vv = filter cutoff high byte" },
    .{ .code = 0x10, .name = "MAIN TEMPO", .desc = "vv = frames per row, every track" },
    .{ .code = 0x11, .name = "MAIN FUNKTEMPO", .desc = "vv = tempo nibble PAIR, rows alternate" },
    .{ .code = 0x12, .name = "MAIN TEMPO PROG", .desc = "vv = tempo-program number, every track" },
    .{ .code = 0x13, .name = "TRACK TEMPO", .desc = "vv = frames per row, THIS track" },
    .{ .code = 0x14, .name = "TRACK FUNKTEMPO", .desc = "vv = nibble pair, this track" },
    .{ .code = 0x15, .name = "TRACK TEMPO PROG", .desc = "vv = program number, this track" },
    .{ .code = 0x16, .name = "VIBRATO TYPE", .desc = "vv = 00 rising / 10 delayed / 20 down / 30 up" },
    .{ .code = 0x1C, .name = "CUTOFF SHIFT", .desc = "vv = signed cutoff-hi shift, added every frame" },
    .{ .code = 0x1D, .name = "TRACK DELAY", .desc = "vv = frames - EXTRA driver only, does nothing here" },
    .{ .code = 0x1E, .name = "NOTE DELAY", .desc = "vv = frames - EXTRA driver only, does nothing here" },
    .{ .code = 0x1F, .name = "SET $D417", .desc = "vv = routing low nibble / resonance high" },
};

/// Small-FX families ($2x..$Fx): the parameter is the LOW NIBBLE of
/// the byte itself — pick the family, then dial x with the digits.
pub const SMALL_FX = [_]Entry{
    .{ .code = 0x20, .name = "ATTACK x", .desc = "x = attack nibble, merged with the instrument's AD", .family = true },
    .{ .code = 0x30, .name = "DECAY x", .desc = "x = decay nibble", .family = true },
    .{ .code = 0x40, .name = "WAVEFORM x", .desc = "x = wf hi-nibble: 8 noise / 4 pulse / 2 saw / 1 tri", .family = true },
    .{ .code = 0x50, .name = "SUSTAIN x", .desc = "x = sustain level - a short note never gets there", .family = true },
    .{ .code = 0x60, .name = "RELEASE x", .desc = "x = release nibble", .family = true },
    .{ .code = 0x70, .name = "CHORD x", .desc = "x = chord 01-0F - needs the arp column's $7F call", .family = true },
    .{ .code = 0x80, .name = "VIB AMPLITUDE x", .desc = "x = vibrato amplitude", .family = true },
    .{ .code = 0x90, .name = "VIB RATE x", .desc = "x = vibrato rate - LOWER is faster, 2x frames/cycle", .family = true },
    .{ .code = 0xA0, .name = "MAIN VOLUME x", .desc = "x = $D418 volume, every voice", .family = true },
    .{ .code = 0xB0, .name = "FILTER BAND x", .desc = "x = band bits: 1 low / 2 band / 4 high", .family = true },
    .{ .code = 0xC0, .name = "CHORD SPEED x", .desc = "x = arp speed, instant step", .family = true },
    .{ .code = 0xD0, .name = "DETUNE x", .desc = "x = detune, applied as x * 8", .family = true },
    .{ .code = 0xE0, .name = "CTRL NIBBLE x", .desc = "does nothing - in SID-Wizard's own player as well", .family = true },
    .{ .code = 0xF0, .name = "RESONANCE x", .desc = "x = filter resonance", .family = true },
};

/// THE INS COLUMN'S OWN VOCABULARY (VII.5, m64's ask). The SW ins byte
/// is not only a number: `$3F` is a tie and `$40-$7F` are FOUR small-FX
/// families — a NARROWER range than the fx column's fourteen, because
/// only four fit between $40 and $7F (RESEARCH-SIDWIZARD § pattern row
/// encoding). The four are taken FROM `SMALL_FX` itself, so the two
/// lists cannot drift: same byte, same name, same teaching line.
///
/// `$3F` rides along because it is the other byte in this column that
/// is not an instrument, it has no key of its own (you have to know to
/// type `3F`), and one list for the whole non-instrument half is the
/// point of the door.
pub const LEGATO: u8 = 0x3F;

fn insFamily(comptime code: u8) Entry {
    for (SMALL_FX) |e| {
        if (e.code == code) return e;
    }
    @compileError("no such small-FX family for the ins column");
}

pub const INS_FX = [_]Entry{
    .{ .code = LEGATO, .name = "LEGATO  (L=)", .desc = "a tie: this row's note snaps in, envelope kept" },
    insFamily(0x40),
    insFamily(0x50),
    insFamily(0x60),
    insFamily(0x70),
};

/// The SW note column's own FX bytes. Vibrato keeps the cell's old
/// amplitude when one is already there (the commit rule in main).
pub const NOTE_FX = [_]Entry{
    .{ .code = 0x60, .name = "VIBRATO $6x", .desc = "amplitude $60 none .. $6F max - SH+L/R dials it too", .family = true, .drill = .note_vib },
    .{ .code = 0x78, .name = "PORTAMENTO", .desc = "glides to the next note at the instrument's speed" },
    .{ .code = 0x79, .name = "SYNC ON", .desc = "hard-sync with the previous voice (until a WF row)" },
    .{ .code = 0x7A, .name = "SYNC OFF", .desc = "clears the sync bit" },
    .{ .code = 0x7B, .name = "RING ON", .desc = "ring modulation with the previous voice" },
    .{ .code = 0x7C, .name = "RING OFF", .desc = "clears the ring bit" },
    .{ .code = 0x7D, .name = "GATE ON", .desc = "re-opens the gate without restarting the note" },
    .{ .code = 0x7E, .name = "GATE OFF", .desc = "releases the note (the '`' key's byte)" },
};

/// THE VIBRATO AMPLITUDE (s50, m64's second first-test note): the ONE
/// nibble on the whole grid that no keystroke could reach. The note
/// column has no hex entry — the PIANO owns the digits (`0 2 3 5 6 7 9`
/// are all keys in `patedit.pianoSemitone`), which is exactly why it
/// never had any — so `$61`-`$6F` were unwritable and, drawn as a flat
/// `vib`, unreadable too. The `$6x` row DRILLS here (IT's `S` family is
/// the precedent) and every row commits one exact byte; `SH+LEFT/RIGHT`
/// on the placed cell is the same value by the other road.
pub const NOTE_VIB = [_]Entry{
    .{ .code = 0x60, .name = "AMPLITUDE 0", .desc = "no depth - but the phase still re-inits ($60)" },
    .{ .code = 0x61, .name = "AMPLITUDE 1", .desc = "depth 1 - merges with the instrument's rate" },
    .{ .code = 0x62, .name = "AMPLITUDE 2", .desc = "depth 2 - merges with the instrument's rate" },
    .{ .code = 0x63, .name = "AMPLITUDE 3", .desc = "depth 3 - merges with the instrument's rate" },
    .{ .code = 0x64, .name = "AMPLITUDE 4", .desc = "depth 4 - merges with the instrument's rate" },
    .{ .code = 0x65, .name = "AMPLITUDE 5", .desc = "depth 5 - merges with the instrument's rate" },
    .{ .code = 0x66, .name = "AMPLITUDE 6", .desc = "depth 6 - merges with the instrument's rate" },
    .{ .code = 0x67, .name = "AMPLITUDE 7", .desc = "depth 7 - merges with the instrument's rate" },
    .{ .code = 0x68, .name = "AMPLITUDE 8", .desc = "depth 8 - merges with the instrument's rate" },
    .{ .code = 0x69, .name = "AMPLITUDE 9", .desc = "depth 9 - merges with the instrument's rate" },
    .{ .code = 0x6A, .name = "AMPLITUDE A", .desc = "depth A - merges with the instrument's rate" },
    .{ .code = 0x6B, .name = "AMPLITUDE B", .desc = "depth B - merges with the instrument's rate" },
    .{ .code = 0x6C, .name = "AMPLITUDE C", .desc = "depth C - merges with the instrument's rate" },
    .{ .code = 0x6D, .name = "AMPLITUDE D", .desc = "depth D - merges with the instrument's rate" },
    .{ .code = 0x6E, .name = "AMPLITUDE E", .desc = "depth E - merges with the instrument's rate" },
    .{ .code = 0x6F, .name = "AMPLITUDE F", .desc = "the deepest - merges with the instrument's rate" },
};

pub const FX_LIST = BIG_FX ++ SMALL_FX ++ [_]Entry{DUET_ROW_SD};

// ------------------------------------------------------- the IT dialect

/// Sxx's own effect index — the letter the S family hangs off.
pub const IT_S: u8 = 'S' - 'A' + 1;

/// The IT popup is six columns wider than the SW one (whole words fit
/// on the teaching line), and hud draws the description into `w - 6`.
/// Both numbers live here so a description can never quietly outgrow
/// the box that shows it — the unit test holds them to it.
pub const IT_POPUP_W: usize = 64;
pub const SW_POPUP_W: usize = 58;

/// How wide a list's popup is, and the room its teaching line has there.
pub fn popupW(kind: Kind) usize {
    return if (kind.isIt()) IT_POPUP_W else SW_POPUP_W;
}
pub fn descRoom(kind: Kind) usize {
    return popupW(kind) - 6;
}

/// The teaching line as the popup draws it: what is longer than its room
/// goes on in the row under it, from a word's start. Only the synths' source
/// and destination lists have such lines, whose words the patch editors share.
pub fn descRows(desc: []const u8, room: usize) [2][]const u8 {
    if (desc.len <= room) return .{ desc, "" };
    const cut = std.mem.lastIndexOfScalar(u8, desc[0 .. room + 1], ' ') orelse return .{ desc[0..room], desc[room..] };
    return .{ desc[0..cut], desc[cut + 1 ..] };
}

/// The IT effect column: the WHOLE alphabet, in order, because that is
/// what the column is (`code` = the file's own 1..26). Descriptions
/// name what our player does.
pub const IT_FX = [_]Entry{
    .{ .code = 1, .label = "A", .name = "SET SPEED", .desc = "xx = ticks per row; this row already runs at it" },
    .{ .code = 2, .label = "B", .name = "JUMP TO ORDER", .desc = "xx = the order to play next, from its row 0" },
    .{ .code = 3, .label = "C", .name = "PATTERN BREAK", .desc = "xx = the row the NEXT order starts on" },
    .{ .code = 4, .label = "D", .name = "VOLUME SLIDE", .desc = "xy = up x / down y per tick; DxF DFy once, fine" },
    .{ .code = 5, .label = "E", .name = "PITCH SLIDE DOWN", .desc = "xx = speed; $Fx fine, $Ex extra fine (once, tick 0)" },
    .{ .code = 6, .label = "F", .name = "PITCH SLIDE UP", .desc = "xx = speed; $Fx fine, $Ex extra fine (once, tick 0)" },
    .{ .code = 7, .label = "G", .name = "TONE PORTAMENTO", .desc = "xx = the speed of the glide to THIS row's note" },
    .{ .code = 8, .label = "H", .name = "VIBRATO", .desc = "xy = speed x, depth y; a 0 keeps the remembered one" },
    .{ .code = 9, .label = "I", .name = "TREMOR", .desc = "xy = x ticks ON, then y ticks OFF, repeating" },
    .{ .code = 10, .label = "J", .name = "ARPEGGIO", .desc = "xy = the note, +x, +y semitones - one per tick" },
    .{ .code = 11, .label = "K", .name = "VIBRATO + VOL SLIDE", .desc = "xy = the Dxy slide; vibrato keeps its own memory" },
    .{ .code = 12, .label = "L", .name = "TONE PORTA + VOL SLIDE", .desc = "xy = the Dxy slide; the glide keeps Gxx's memory" },
    .{ .code = 13, .label = "M", .name = "SET CHANNEL VOLUME", .desc = "xx = 0-64, the same fader the mixer's CH strip has" },
    .{ .code = 14, .label = "N", .name = "CHANNEL VOL SLIDE", .desc = "xy = up x / down y per tick; NxF NFy once, fine" },
    .{ .code = 15, .label = "O", .name = "SAMPLE OFFSET", .desc = "xx = start xx*256 samples in (SAx adds the highs)" },
    .{ .code = 16, .label = "P", .name = "PAN SLIDE", .desc = "xy = left x / right y per tick; PxF PFy once, fine" },
    .{ .code = 17, .label = "Q", .name = "RETRIGGER", .desc = "xy = retrigger every y ticks, volume change x" },
    .{ .code = 18, .label = "R", .name = "TREMOLO", .desc = "xy = speed x, depth y - the vibrato of the VOLUME" },
    .{ .code = IT_S, .label = "S", .name = "SPECIAL (the S family)", .desc = "the sub-command is x - ENTER opens the S list", .drill = .it_sxx },
    .{ .code = 20, .label = "T", .name = "TEMPO", .desc = "xx >= $20 sets BPM; T0y slides down, T1y up, per tick" },
    .{ .code = 21, .label = "U", .name = "FINE VIBRATO", .desc = "xy = as Hxy at a quarter of its swing, the same memory" },
    .{ .code = 22, .label = "V", .name = "GLOBAL VOLUME", .desc = "xx = 0-128, the whole song at once" },
    .{ .code = 23, .label = "W", .name = "GLOBAL VOL SLIDE", .desc = "xy = up x / down y per tick; WxF WFy once, fine" },
    .{ .code = 24, .label = "X", .name = "SET PAN", .desc = "xx = $00 left .. $80 middle .. $FF right" },
    .{ .code = 25, .label = "Y", .name = "PANBRELLO", .desc = "xy = speed x, depth y - the vibrato of the PAN" },
    .{ .code = 26, .label = "Z", .name = "MIDI MACRO / FILTER", .desc = "xx < $80 = cutoff (under SF0), $80-$8F = resonance" },
    DUET_ROW,
};

// ------------------------------------------------------ M33: the sends
//
// m64's own shape, verbatim: *"an entry DUET FX - and a list pops with
// the DUET effects"*. It sits at the FOOT of both dialects' lists — the
// IT letters and the SW big/small families — because it belongs to
// NEITHER: these are DUET's own four commands, they drive the room's
// send FX, and the byte they store differs per dialect while the letter
// never does (`audio/fx.zig` § the grid's sends).
//
// On a real `.swm` row the door REFUSES with the reason (main.zig): a
// SID-Wizard row has four bytes and every one of them goes to a C64.

pub const DUET_ROW = Entry{
    .code = 0,
    .marker = true,
    .label = "a-d",
    .name = "DUET FX (the SEND FX)",
    .desc = "ENTER opens DUET's own four - the mixer's SEND units",
    .drill = .duet,
};

/// The same door on the SW list, where the four also have a HAND
/// spelling (s123): an SD column types its commands as hex, and the
/// sends are one byte each there — `18 19 1A 1B` + the amount.
pub const DUET_ROW_SD = Entry{
    .code = 0,
    .marker = true,
    .label = "a-d",
    .name = "DUET FX (the SEND FX)",
    .desc = "ENTER opens DUET's four sends; typed: 18-1B vv = a-d",
    .drill = .duet,
};

/// `code` is the UNIT (0-3), not a byte: the commit road turns it into
/// this column's own effect byte, because the two dialects spell the
/// same command differently.
pub const DUET_FX = [_]Entry{
    .{ .code = 0, .label = "a", .name = "SEND A -> DELAY", .desc = "vv = this strip into the DELAY, $00-$64 = 0-100" },
    .{ .code = 1, .label = "b", .name = "SEND B -> REVERB", .desc = "vv = this strip into the REVERB, $00-$64 = 0-100" },
    .{ .code = 2, .label = "c", .name = "SEND C -> CHORUS", .desc = "vv = this strip into the CHORUS, $00-$64 = 0-100" },
    .{ .code = 3, .label = "d", .name = "SEND D -> DRIVE", .desc = "vv = this strip into the DRIVE, $00-$64 = 0-100" },
};

/// The S family: the sub-command is the parameter's HIGH nibble, so a
/// pick keeps the low nibble the value already dialed. Only what this
/// player runs is offered (the $17-$1B precedent); of S9x that is
/// S90/S91 and S9E/S9F, the rest of it does nothing.
pub const IT_SXX = [_]Entry{
    .{ .code = 0x10, .label = "S1x", .family = true, .name = "GLISSANDO", .desc = "x = 0 off, 1 on: a Gxx glide then goes in semitones" },
    .{ .code = 0x30, .label = "S3x", .family = true, .name = "SET VIBRATO WAVEFORM", .desc = "x = 0 sine, 1 ramp down, 2 square, 3 random" },
    .{ .code = 0x40, .label = "S4x", .family = true, .name = "SET TREMOLO WAVEFORM", .desc = "x = 0 sine, 1 ramp down, 2 square, 3 random" },
    .{ .code = 0x50, .label = "S5x", .family = true, .name = "SET PANBRELLO WAVEFORM", .desc = "x = 0 sine, 1 ramp down, 2 square, 3 random - Yxy reads it" },
    .{ .code = 0x60, .label = "S6x", .family = true, .name = "TICK DELAY", .desc = "x = extra ticks added to THIS row" },
    .{ .code = 0x70, .label = "S7x", .family = true, .name = "PAST NOTE / ENVELOPE", .desc = "x = 0 cut 1 off 2 fade, 3-6 NNA, 7-C envelopes" },
    .{ .code = 0x80, .label = "S8x", .family = true, .name = "SET PAN", .desc = "x = 0 left .. F right (the coarse 16-step pan)" },
    .{ .code = 0x90, .label = "S9x", .family = true, .name = "SURROUND / DIRECTION", .desc = "x = 0/1 surround off/on, E/F sample forward/backward" },
    .{ .code = 0xA0, .label = "SAx", .family = true, .name = "HIGH OFFSET", .desc = "x = Oxx's high bits: adds x * 64k samples" },
    .{ .code = 0xB0, .label = "SBx", .family = true, .name = "PATTERN LOOP", .desc = "SB0 marks the row, SBx jumps back to it x times" },
    .{ .code = 0xC0, .label = "SCx", .family = true, .name = "NOTE CUT", .desc = "x = the tick this note's volume drops to zero" },
    .{ .code = 0xD0, .label = "SDx", .family = true, .name = "NOTE DELAY", .desc = "x = the tick the note actually triggers on" },
    .{ .code = 0xE0, .label = "SEx", .family = true, .name = "PATTERN DELAY", .desc = "x = extra times the WHOLE row plays again" },
    .{ .code = 0xF0, .label = "SFx", .family = true, .name = "SELECT MACRO", .desc = "x = the macro Zxx drives; SF0 = the filter cutoff" },
};

/// The VOLUME column's own commands — `code` is the itf.VolCmd value,
/// so the pick IS the stored command. v and p take 00-64; every letter
/// takes a single 0-9 digit (patedit.volMax is the one truth).
pub const IT_VOL = [_]Entry{
    .{ .code = @intFromEnum(itf.VolCmd.vol), .label = "v", .name = "VOLUME", .desc = "00-64 - the note's own volume" },
    .{ .code = @intFromEnum(itf.VolCmd.pan), .label = "p", .name = "PAN", .desc = "00-64 - 32 is the middle" },
    .{ .code = @intFromEnum(itf.VolCmd.fine_vol_up), .label = "a", .name = "FINE VOL UP", .desc = "x = 0-9, added once at tick 0 (a b c d share one)" },
    .{ .code = @intFromEnum(itf.VolCmd.fine_vol_down), .label = "b", .name = "FINE VOL DOWN", .desc = "x = 0-9, taken once at tick 0" },
    .{ .code = @intFromEnum(itf.VolCmd.vol_slide_up), .label = "c", .name = "VOL SLIDE UP", .desc = "x = 0-9, added every tick" },
    .{ .code = @intFromEnum(itf.VolCmd.vol_slide_down), .label = "d", .name = "VOL SLIDE DOWN", .desc = "x = 0-9, taken every tick" },
    .{ .code = @intFromEnum(itf.VolCmd.porta_down), .label = "e", .name = "PITCH SLIDE DOWN", .desc = "x = 0-9 as x*4 per tick - Exx's memory (e01 = E04)" },
    .{ .code = @intFromEnum(itf.VolCmd.porta_up), .label = "f", .name = "PITCH SLIDE UP", .desc = "x = 0-9 as x*4 per tick - Fxx's memory (f01 = F04)" },
    .{ .code = @intFromEnum(itf.VolCmd.tone_porta), .label = "g", .name = "TONE PORTAMENTO", .desc = "x = 0-9, a speed off IT's own table (0 1 4 8 .. FF)" },
    .{ .code = @intFromEnum(itf.VolCmd.vibrato), .label = "h", .name = "VIBRATO DEPTH", .desc = "x = 0-9 as depth x*4, at Hxy's remembered speed" },
};

/// XIII.e — THE SYN COLUMN'S OWN VOCABULARY. Short by design (m64's
/// ruling, s87): the macro pair, THE FOUR GESTURES A ROUTE CANNOT MAKE,
/// and the strip's four sends. Everything else a SID synth can do is a
/// table or a route, and putting a second spelling on it would mean two
/// owners of one sound.
///
/// The letters are IT's own numbering, because a SYN cell IS an IT cell
/// — and `Zxx`/`SFx` are IT's macro pair meaning exactly what they mean
/// over there. On IT channels those two are the filter macro (I.3d,
/// oracle-pinned); here the dialect is ours, so they are free (§5.2).
pub const DUST_FX = [_]Entry{
    .{ .code = 'G' - 'A' + 1, .label = "Gxx", .name = "GLIDE TO NOTE", .desc = "xx = cents per TICK toward the cell's note, no retrigger" },
    .{ .code = 'F' - 'A' + 1, .label = "Fxx", .name = "PITCH SLIDE UP", .desc = "xx = cents per TICK, until this column's next cell" },
    .{ .code = 'E' - 'A' + 1, .label = "Exx", .name = "PITCH SLIDE DOWN", .desc = "xx = cents per TICK, as Fxx - 00 repeats the last one" },
    .{ .code = 'Z' - 'A' + 1, .label = "Zxx", .name = "MACRO VALUE", .desc = "xx = 00-7F into the macro SFx picked; MACRO binds it" },
    .{ .code = 'S' - 'A' + 1, .label = "Sxx", .marker = true, .name = "THE S FAMILY", .desc = "ENTER opens it: SFx picks a macro, SDx delays the note", .drill = .dust_sxx },
    DUET_ROW,
};

/// The `S` family, DUST's half of it: two sub-commands, and no more
/// than two. IT's other nine are PCM voice behaviour a synth slot has
/// no equivalent for — offering them would be a list of refusals.
pub const DUST_SXX = [_]Entry{
    .{ .code = 0xF0, .label = "SFx", .family = true, .name = "SELECT MACRO", .desc = "x picks the macro Zxx sends into - SF0 = M01, SFF = M16" },
    .{ .code = 0xD0, .label = "SDx", .family = true, .name = "NOTE DELAY", .desc = "x = ticks the WHOLE cell waits; the restart follows it" },
};

/// XIV.f — THE DUSK COLUMN'S OWN VOCABULARY: the same short list one
/// bank over (the macro pair, THE FOUR GESTURES A ROUTE CANNOT MAKE,
/// the strip's sends — everything else a wavetable synth can do is a
/// table or a route). The glide row carries §8's ruling: THE GLIDE IS
/// MONO-ONLY, so the open road DIMS it on a poly patch
/// (`State.dim_code` — the honest answer, said where the cell is
/// typed; a typed one retriggers as a plain chord).
pub const DUSK_FX = [_]Entry{
    .{ .code = 'G' - 'A' + 1, .label = "Gxx", .name = "GLIDE TO NOTE", .desc = "xx = cents per TICK toward the cell's note, no retrigger" },
    .{ .code = 'F' - 'A' + 1, .label = "Fxx", .name = "PITCH SLIDE UP", .desc = "xx = cents per TICK, until this column's next cell" },
    .{ .code = 'E' - 'A' + 1, .label = "Exx", .name = "PITCH SLIDE DOWN", .desc = "xx = cents per TICK, as Fxx - 00 repeats the last one" },
    .{ .code = 'Z' - 'A' + 1, .label = "Zxx", .name = "MACRO VALUE", .desc = "xx = 00-7F into the macro SFx picked; MACRO binds it" },
    .{ .code = 'S' - 'A' + 1, .label = "Sxx", .marker = true, .name = "THE S FAMILY", .desc = "ENTER opens it: SFx picks a macro, SDx delays the note", .drill = .dusk_sxx },
    DUET_ROW,
};

/// ... and its `S` family: the same two sub-commands (a DUSK slot has
/// no hard restart, so `SDx` is the plain wait).
pub const DUSK_SXX = [_]Entry{
    .{ .code = 0xF0, .label = "SFx", .family = true, .name = "SELECT MACRO", .desc = "x picks the macro Zxx sends into - SF0 = M01, SFF = M16" },
    .{ .code = 0xD0, .label = "SDx", .family = true, .name = "NOTE DELAY", .desc = "x = ticks the WHOLE cell waits before it lands" },
};

/// DUST's two vocabularies (XIII.c). These do not land in a pattern
/// cell at all — the `code` is the ENUM ORDINAL a route field holds, and
/// the commit road is `dustedit.applyPick`. They live here because the
/// picker is one widget and its lists are DATA, which is the whole
/// argument the IT dialect (s43) already made.
pub const DUST_SRC = blk: {
    var out: [@typeInfo(dustm.ModSource).@"enum".fields.len]Entry = undefined;
    for (std.enums.values(dustm.ModSource), 0..) |s, i| {
        // no `label`: the popup draws these WITHOUT a code column,
        // because the code is an enum ordinal and means nothing to a
        // reader (unlike an effect letter, which is the key you press)
        out[i] = .{ .code = @intFromEnum(s), .name = s.label(), .desc = s.desc() };
    }
    break :blk out;
};

pub const DUST_DST = blk: {
    var out: [@typeInfo(dustm.ModDest).@"enum".fields.len]Entry = undefined;
    for (std.enums.values(dustm.ModDest), 0..) |d, i| {
        out[i] = .{ .code = @intFromEnum(d), .name = d.label(), .desc = d.desc() };
    }
    break :blk out;
};

/// DUSK's two (XIV.d) — its OWN enums (two types, no overlap: ruling
/// 2), the same no-code-column drawing, committed through
/// `duskedit.applyPick`.
pub const DUSK_SRC = blk: {
    var out: [@typeInfo(duskm.ModSource).@"enum".fields.len]Entry = undefined;
    for (std.enums.values(duskm.ModSource), 0..) |s, i| {
        out[i] = .{ .code = @intFromEnum(s), .name = s.label(), .desc = s.desc() };
    }
    break :blk out;
};

pub const DUSK_DST = blk: {
    var out: [@typeInfo(duskm.ModDest).@"enum".fields.len]Entry = undefined;
    for (std.enums.values(duskm.ModDest), 0..) |d, i| {
        out[i] = .{ .code = @intFromEnum(d), .name = d.label(), .desc = d.desc() };
    }
    break :blk out;
};

/// THE SPECIAL-BYTE PICKER (s143c, m64: *"such special values should
/// be pickable"*): ENTER in an S## table opens the table's own list —
/// the bytes that are not a value (SW's manual § 1, the researched
/// player): JUMP and END in every command column, the chord call and
/// the NOP in the ARP column, the detune NOP, FILTER's switch
/// override. The picker is one per TABLE, so a row names its COLUMN
/// and `col` says where the byte lands — the cursor need not stand on
/// the right byte. Committed through `swiedit.pickSpecial`.
pub const SW_WF = [_]Entry{
    .{ .code = swiedit.JUMP, .col = 0, .name = "WF   JUMP to a row", .desc = "the ARP column names the row - cursor lands there" },
    .{ .code = 0xFF, .col = 0, .name = "WF   END - the table parks", .desc = "waveform, pitch and detune hold from here on" },
    .{ .code = 0x7F, .col = 1, .name = "ARP  RUN THE CHORD", .desc = "the default chord, or the one FX $7x / 07 picked" },
    .{ .code = 0x80, .col = 1, .name = "ARP  NOP - keep the pitch", .desc = "the previous pitch stays; slide and vibrato go on" },
    .{ .code = 0xFF, .col = 2, .name = "DET  NOP - keep the detune", .desc = "the previous detune stays (a chord row stores +255)" },
};
pub const SW_PW = [_]Entry{
    .{ .code = swiedit.JUMP, .col = 0, .name = "JUMP to a row", .desc = "the next column names the row - cursor lands there" },
    .{ .code = 0xFF, .col = 0, .name = "END - the table parks", .desc = "the pulse width holds from here on" },
};
pub const SW_FLT = [_]Entry{
    .{ .code = swiedit.JUMP, .col = 0, .name = "JUMP to a row", .desc = "the next column names the row - cursor lands there" },
    .{ .code = 0xFF, .col = 0, .name = "END - the table parks", .desc = "cutoff and resonance hold from here on" },
    .{ .code = 0x81, .col = 2, .name = "3rd  FILTER SWITCH: voice 1", .desc = "override: only voice 1 through the filter" },
    .{ .code = 0x82, .col = 2, .name = "3rd  FILTER SWITCH: voice 2", .desc = "override: only voice 2 through the filter" },
    .{ .code = 0x84, .col = 2, .name = "3rd  FILTER SWITCH: voice 3", .desc = "override: only voice 3 through the filter" },
    .{ .code = 0x87, .col = 2, .name = "3rd  FILTER SWITCH: all three", .desc = "override: all three through the filter (8x = a mask)" },
};

/// THE MARK PICKER (s143c): the chord face's two END MARKS as a list,
/// the same widget — committed through `chordedit.Key.mark`, which is
/// the typed `7F`/`7E` road without the birth detour.
pub const CHORD_MARK = [_]Entry{
    .{ .code = chordedit.RETURN, .name = "RETURN - back to the WF-arp table", .desc = "the chord ends; the WF-arp table plays on from here" },
    .{ .code = chordedit.LOOP, .name = "LOOP - repeat forever", .desc = "the chord repeats from its first note as it sounds" },
};

/// Which list the popup shows — decided by the FIELD the cursor stood
/// on when ENTER opened it (and, one level down, by the S row).
pub const Kind = enum {
    fx, // the SWM/SD big + small FX dialect
    note, // the SW note column's own FX bytes
    note_vib, // ... and the vibrato amplitude behind $6x
    ins_fx, // the SW ins column's four families + the tie
    it_fx, // IT's 26 letters
    it_sxx, // ... and the S family behind them
    it_vol, // IT's volume column
    duet, // M33: DUET's own four sends, off either dialect's list
    dust_src, // XIII.c: DUST's modulation SOURCES
    dust_dst, // ... and its destinations
    dust_fx, // XIII.e: the SYN column's own vocabulary
    dust_sxx, // ... and the S family behind it
    dusk_src, // XIV.d: DUSK's modulation SOURCES (its own enum)
    dusk_dst, // ... and its destinations (drive included — the accent)
    dusk_fx, // XIV.f: the DUSK column's own vocabulary
    dusk_sxx, // ... and the S family behind it
    sw_wf, // s143c: the WF-ARP-DETUNE table's special bytes (ENTER in the table)
    sw_pw, // ... the PULSE table's
    sw_flt, // ... the FILTER table's
    chord_mark, // ... and the chord face's two END MARKS
    /// The IT lists spell their codes and want the wider popup.
    pub fn isIt(self: Kind) bool {
        return switch (self) {
            .fx, .note, .note_vib, .ins_fx => false,
            // s143c: the tables' bytes are hex, like the SW dialect's
            .sw_wf, .sw_pw, .sw_flt, .chord_mark => false,
            // the sends spell their codes as LETTERS and want the wide
            // popup, whichever dialect's list opened them — and the
            // synths' four spell theirs as WORDS, which want it more
            .it_fx, .it_sxx, .it_vol, .duet, .dust_src, .dust_dst, .dust_fx, .dust_sxx, .dusk_src, .dusk_dst, .dusk_fx, .dusk_sxx => true,
        };
    }

    /// This list's byte lands in the NOTE column (the walk in and the
    /// commit both need to know, and a drill must not change columns).
    pub fn isNote(self: Kind) bool {
        return self == .note or self == .note_vib;
    }

    /// This list's pick lands in the INS byte, not the fx one — the
    /// commit road forks on exactly this question.
    pub fn isIns(self: Kind) bool {
        return self == .ins_fx;
    }
};

pub fn list(kind: Kind) []const Entry {
    return switch (kind) {
        .fx => &FX_LIST,
        .note => &NOTE_FX,
        .note_vib => &NOTE_VIB,
        .ins_fx => &INS_FX,
        .it_fx => &IT_FX,
        .it_sxx => &IT_SXX,
        .it_vol => &IT_VOL,
        .duet => &DUET_FX,
        .dust_src => &DUST_SRC,
        .dust_dst => &DUST_DST,
        .dust_fx => &DUST_FX,
        .dust_sxx => &DUST_SXX,
        .dusk_src => &DUSK_SRC,
        .dusk_dst => &DUSK_DST,
        .dusk_fx => &DUSK_FX,
        .dusk_sxx => &DUSK_SXX,
        .sw_wf => &SW_WF,
        .sw_pw => &SW_PW,
        .sw_flt => &SW_FLT,
        .chord_mark => &CHORD_MARK,
    };
}

/// DUST's lists address an enum, not a pattern byte: nothing about a
/// cell, a family or a nibble applies to them.
pub fn isDust(kind: Kind) bool {
    return kind == .dust_src or kind == .dust_dst;
}

/// XIV.d — DUSK's twins: the same enum-list drawing (no code column),
/// their own commit road (`duskedit.applyPick`).
pub fn isDusk(kind: Kind) bool {
    return kind == .dusk_src or kind == .dusk_dst;
}

/// Any enum-addressed list (the drawing's own question: these never
/// print a code column, because an ordinal teaches nothing).
pub fn isEnumList(kind: Kind) bool {
    return isDust(kind) or isDusk(kind);
}

/// s143c — the S## tables' lists: the pick lands in a TABLE ROW's byte
/// (`Entry.col`), committed through `swiedit.pickSpecial`.
pub fn isSwTable(kind: Kind) bool {
    return kind == .sw_wf or kind == .sw_pw or kind == .sw_flt;
}

/// Which list ENTER opens in a table pane (the header opens nothing).
pub fn swTableKind(pane: swiedit.Pane) ?Kind {
    return switch (pane) {
        .header => null,
        .wf => .sw_wf,
        .pw => .sw_pw,
        .flt => .sw_flt,
    };
}

/// Land on the row that IS the cell — the same column AND the same
/// byte — or, failing that, on the cursor's column's first row, so
/// ENTER on the ARP column opens at the chord call and not at a WF
/// byte (`preselect` alone would take the first $FF it meets).
pub fn preselectCol(st: *State, col: u8, cur: u8) void {
    const es = list(st.kind);
    for (es, 0..) |e, i| {
        if (e.col == col and e.code == cur) {
            st.sel = i;
            return;
        }
    }
    for (es, 0..) |e, i| {
        if (e.col == col) {
            st.sel = i;
            return;
        }
    }
    st.sel = 0;
}

/// ... and which ones DO land in a pattern cell, in a SYNTH dialect
/// (the SYN column's since XIII.e, the DUSK column's since XIV.f).
pub fn isSynFx(kind: Kind) bool {
    return kind == .dust_fx or kind == .dust_sxx or
        kind == .dusk_fx or kind == .dusk_sxx;
}

/// THE INS COLUMN'S DOOR (VII.5): which list an ins field opens, by the
/// dialect its column speaks — or null where the ins byte is a plain
/// number and there is nothing to pick. It is the `insimport.refusal`
/// shape: the truth table is the function, so the refusal is pinned
/// rather than written twice.
///
/// The SWM grid and the SD columns share it — `patedit`'s own header
/// says an SD cell stores the SW ins byte VERBATIM, so the byte that
/// means WAVEFORM in a `.swm` means WAVEFORM in a hybrid channel too.
pub fn insKind(col: patedit.ColKind) ?Kind {
    return switch (col) {
        .sd => .ins_fx,
        .it => null, // IT's ins column is a number, and only a number
        // XIII: a SYN ins is a PATCH ADDRESS, which is a number and
        // only a number — the patch it addresses is where its
        // vocabulary lives (the D## editor's four faces)
        .syn => null,
        // XIV: a DUSK ins is a K## address, the same answer
        .dusk => null,
    };
}

/// Which IT list a pattern field opens — null where there is nothing
/// to pick. The param column is field-sensitive: on an Sxx cell it
/// opens the family straight away (the drill, without the walk).
pub fn itKind(field: patedit.Field, cell: itf.Cell) ?Kind {
    return switch (field) {
        .vol => .it_vol,
        .fx => .it_fx,
        .param => if (cell.fx == IT_S) .it_sxx else .it_fx,
        .note, .ins => null,
    };
}

/// XIII.e — the SYN column's own door. Same shape, its own lists, and
/// the VOL column has nothing to pick because it holds ONE number: a
/// SYN cell's volume is velocity, and velocity has no commands.
pub fn dustKind(field: patedit.Field, cell: itf.Cell) ?Kind {
    return switch (field) {
        .fx => .dust_fx,
        .param => if (cell.fx == IT_S) .dust_sxx else .dust_fx,
        .note, .ins, .vol => null,
    };
}

/// XIV.f — the DUSK column's, the same door one bank over.
pub fn duskKind(field: patedit.Field, cell: itf.Cell) ?Kind {
    return switch (field) {
        .fx => .dusk_fx,
        .param => if (cell.fx == IT_S) .dusk_sxx else .dusk_fx,
        .note, .ins, .vol => null,
    };
}

/// The cell byte a list preselects against, so reopening the picker on
/// a placed effect starts where the cell already is.
pub fn itCur(kind: Kind, cell: itf.Cell) u8 {
    return switch (kind) {
        .it_vol => @intFromEnum(cell.volcmd),
        .it_sxx, .dust_sxx, .dusk_sxx => cell.fxparam,
        // M33: the sends are addressed by UNIT, and $FF matches no row,
        // so a cell holding something else opens on SEND A
        .duet => itf.duetSendIndex(cell.fx, cell.fxparam) orelse 0xFF,
        else => cell.fx,
    };
}

/// THE IT PICK, applied: the one place the dialect's bytes are written,
/// so the unit tests judge exactly what the editor stores. The FX pick
/// keeps the parameter (the SW picker's rule — "big keeps its val"),
/// the S pick replaces only the sub-command nibble, and a volume
/// command clamps the parameter it inherits into its own range.
pub fn applyIt(kind: Kind, cell: itf.Cell, e: Entry) itf.Cell {
    var c = cell;
    switch (kind) {
        .it_vol => {
            c.volcmd = @enumFromInt(e.code);
            c.volparam = @min(c.volparam, patedit.volMax(c.volcmd));
        },
        .it_sxx, .dust_sxx, .dusk_sxx => {
            c.fx = IT_S;
            c.fxparam = (e.code & 0xF0) | (c.fxparam & 0x0F);
        },
        else => c.fx = e.code,
    }
    return c;
}

/// THE PICK APPLIED, SW dialect — the byte a pick writes over the one
/// the cell already holds. Serves all three SW-dialect lists (the
/// SWM/SD fx column, the SW note column, the ins column); the IT lists
/// have `applyIt`, whose cells carry their parameter in a second byte.
///
/// **A FAMILY PICK THAT LANDS ON THE FAMILY THE CELL IS ALREADY IN
/// KEEPS THE DIALED BYTE** (m64, s50): `preselect` invites you to open
/// the picker ON a placed effect to see what it is, and that look must
/// not cost the value you had dialed — `$58` + a pick of `5x` stays
/// `$58`. Picking `6x` writes `$60`, because that is a DIFFERENT
/// effect and the old low nibble was the old effect's parameter, not
/// this one's.
///
/// It is the rule the picker already had in one place: IV.5 hand-rolled
/// it for the note column's vibrato ("keeps an amplitude that is
/// already dialed"), and IT's S drill keeps its low nibble too. Now
/// there is ONE of it, and `preselect`'s match is the same test — a
/// family the picker LANDS on is a family it will not overwrite.
pub fn applySw(cur: u8, e: Entry) u8 {
    if (e.family and (cur & 0xF0) == e.code) return cur;
    return e.code;
}

/// Where the SID list was opened. One list serves a duet's SID column and
/// a `.swm`'s track, and some of its rows do nothing in one or in both.
pub const Home = enum { other, sid_col, track };

/// Does this row of the SID list do nothing there? Then its line says why.
/// The hybrid player is the judge of a column and the SID-Wizard player of a
/// track: a test below runs both over every row.
fn deadIn(home: Home, e: Entry) ?[]const u8 {
    if (home == .other) return null;
    if (e.marker) return if (home == .track) "nothing here: a .swm row has no byte for a send" else null;
    if (e.code == 0x1D or e.code == 0x1E or e.code == 0xE0) return e.desc;
    if (home == .sid_col and e.code >= 0x10 and e.code <= 0x15)
        return "nothing here: the tempo is the IT song's (Axx, Txx)";
    return null;
}

pub const State = struct {
    kind: Kind = .fx,
    sel: usize = 0,
    scroll: usize = 0,
    /// Set by the OPEN road, like `dim_code`: which player hears the pick.
    home: Home = .other,
    /// The list ESC returns to — set when a DRILL walked us one level
    /// down, so the walk is reversible (null = ESC closes the popup).
    back: ?Kind = null,
    /// ... landed on the row ENTER left from, not on the cell's byte:
    /// nothing was committed on the way down, so the cell cannot say.
    back_sel: usize = 0,
    /// XIV.f — a DIMMED row (§8's Gxx ruling): the entry with this
    /// `code` draws grey and its teaching line is `dim_reason`. Set by
    /// the OPEN road (only it knows the slot's patch), cleared on every
    /// fresh open; a dimmed row still commits — the cell is data, and
    /// the patch it plays through can change after the cell is typed.
    dim_code: ?u8 = null,
    dim_reason: []const u8 = "",

    /// Null = the row does what it says. Else it is drawn GREY, and this
    /// is its line: why it does nothing in the column one stands in.
    pub fn dimmed(self: *const State, e: Entry) ?[]const u8 {
        if (self.dim_code) |c| if (!e.marker and e.code == c) return self.dim_reason;
        return if (self.kind == .fx) deadIn(self.home, e) else null;
    }
};

/// Land the selection on the entry matching an EXISTING cell byte, so
/// reopening the picker on a placed FX starts where the cell is.
pub fn preselect(st: *State, cur: u8) void {
    const es = list(st.kind);
    for (es, 0..) |e, i| {
        if (e.marker) continue; // a door addresses no byte
        const match = if (e.family) e.code == (cur & 0xF0) else e.code == cur;
        if (match) {
            st.sel = i;
            return;
        }
    }
    // A SEND is spelled behind the DUET FX door — the two IT-shaped fx
    // codes past Z, or the SW dialect's $18/$19 — so a cell holding one
    // lands ON the door: ENTER then walks into the sub-list (which
    // preselects the unit from the cell) instead of committing entry 0
    // over it. Until s122 a `b64` reopened on `A SET SPEED`, and ENTER
    // ENTER wrote `AE4`.
    const is_send = switch (st.kind) {
        .it_fx, .dust_fx, .dusk_fx => itf.duetSendIndex(cur, 0) != null,
        .fx => fxm.sendUnitOf(.sd, cur, 0) != null,
        else => false,
    };
    if (is_send) {
        for (es, 0..) |e, i| {
            if (e.marker) if (e.drill) |d| if (d == .duet) {
                st.sel = i;
                return;
            };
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

// VII.5: the ins column carries a NARROWER vocabulary than the fx one —
// only four families fit between $40 and $7F — and they are the same
// four bytes, so they must be the same four ROWS.
test "the ins list is the tie plus the four families $40-$7F, shared with SMALL_FX" {
    try t.expectEqual(@as(usize, 5), INS_FX.len);
    try t.expectEqual(LEGATO, INS_FX[0].code);
    try t.expect(!INS_FX[0].family); // a tie is one byte, not a nibble family
    for (INS_FX[1..]) |e| {
        try t.expect(e.family);
        try t.expect(e.code >= 0x40 and e.code <= 0x70);
        try t.expectEqual(@as(u8, 0), e.code & 0x0F);
        // ... and it IS the fx column's row: same name, same teaching
        var found = false;
        for (SMALL_FX) |s| {
            if (s.code != e.code) continue;
            found = true;
            try t.expectEqualStrings(s.name, e.name);
            try t.expectEqualStrings(s.desc, e.desc);
        }
        try t.expect(found);
    }
    // the ins byte's own split: nothing here can be mistaken for an
    // instrument number ($01-$3E) or run past the file's bit-7 flag
    for (INS_FX) |e| try t.expect(e.code >= 0x3F and e.code <= 0x7F);
    // preselect finds them the way the cell writes them
    var st = State{ .kind = .ins_fx };
    preselect(&st, 0x53); // sustain 3
    try t.expectEqual(@as(u8, 0x50), selected(&st).code);
    preselect(&st, LEGATO);
    try t.expectEqualStrings("LEGATO  (L=)", selected(&st).name);
    preselect(&st, 0); // an EMPTY ins field opens at the top (m64)
    try t.expectEqual(@as(usize, 0), st.sel);
}

// s50, m64's second first-test note: `$6x` promised "amplitude $60
// none .. $6F max" and the note column could reach exactly ONE of the
// sixteen, because the piano owns the digits there. The drill is the
// road; this pins that it covers the whole range and lands on the byte.
test "the vibrato drill reaches all sixteen amplitudes" {
    try t.expectEqual(@as(usize, 16), NOTE_VIB.len);
    for (NOTE_VIB, 0..) |e, i| {
        try t.expectEqual(@as(u8, 0x60 + @as(u8, @intCast(i))), e.code);
        try t.expect(!e.family); // each row IS one byte, whole
        try t.expect(e.drill == null); // ... and the walk stops here
        try t.expectEqual(@as(usize, 0), e.label.len); // spelled as hex
    }
    // the $6x row is the DOOR, and it stays a family so that reopening
    // the picker on a placed $6A still lands on it
    try t.expectEqual(Kind.note_vib, NOTE_FX[0].drill.?);
    try t.expect(NOTE_FX[0].family);
    for (NOTE_FX[1..]) |e| try t.expect(e.drill == null);
    // one level down, the cell's own byte is what the sub-list lands on
    var st = State{ .kind = .note_vib };
    preselect(&st, 0x6A);
    try t.expectEqual(@as(u8, 0x6A), selected(&st).code);
    try t.expectEqualStrings("AMPLITUDE A", selected(&st).name);
    preselect(&st, 0x60);
    try t.expectEqual(@as(u8, 0x60), selected(&st).code);
    // a fresh cell (or a NOTE in it) opens at the top, amplitude 0
    preselect(&st, 0);
    try t.expectEqual(@as(usize, 0), st.sel);
    try t.expect(!Kind.note_vib.isIt());
    try t.expect(Kind.note_vib.isNote() and Kind.note.isNote());
    try t.expect(!Kind.fx.isNote() and !Kind.ins_fx.isNote());
}

test "insKind: the SW dialect picks, IT's plain number does not" {
    try t.expectEqual(Kind.ins_fx, insKind(.sd).?); // the SWM grid AND the SD columns
    try t.expect(insKind(.it) == null);
    try t.expect(Kind.ins_fx.isIns());
    for ([_]Kind{ .fx, .note, .it_fx, .it_sxx, .it_vol }) |k| try t.expect(!k.isIns());
    try t.expect(!Kind.ins_fx.isIt()); // the narrow popup, the hex spelling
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

test "M33: the DUET FX door stands in both dialects and addresses no byte" {
    // the door is the LAST row of both lists, and it only ever drills
    try t.expectEqual(Kind.duet, IT_FX[IT_FX.len - 1].drill.?);
    try t.expectEqual(Kind.duet, FX_LIST[FX_LIST.len - 1].drill.?);
    try t.expect(IT_FX[IT_FX.len - 1].marker);
    try t.expect(FX_LIST[FX_LIST.len - 1].marker);
    // ... and nothing else in either list is a marker
    for (IT_FX[0 .. IT_FX.len - 1]) |e| try t.expect(!e.marker);
    for (FX_LIST[0 .. FX_LIST.len - 1]) |e| try t.expect(!e.marker);

    // behind it: four rows, addressed by UNIT (not by byte — the two
    // dialects spell them differently and the commit road resolves it)
    try t.expectEqual(@as(usize, 4), DUET_FX.len);
    for (DUET_FX, 0..) |e, i| {
        try t.expectEqual(@as(u8, @intCast(i)), e.code);
        try t.expectEqual(fxm.SEND_LETTERS[i], e.label[0]);
        try t.expect(!e.family and e.drill == null and !e.marker);
    }

    // A DOOR IS NOT AN EFFECT: preselect must never land on one — the
    // SW list's own $FF (resonance F) used to be the byte that could
    var st = State{ .kind = .fx };
    preselect(&st, 0xFF);
    try t.expect(FX_LIST[st.sel].code == 0xF0 or !FX_LIST[st.sel].marker);
    try t.expect(!FX_LIST[st.sel].marker);

    // reopening ON a placed send lands on its own row
    st = .{ .kind = .duet };
    preselect(&st, itCur(.duet, .{ .fx = fxm.IT_SEND_FX[2], .fxparam = fxm.sendParam(.it, .chorus, 40) }));
    try t.expectEqual(@as(usize, 2), st.sel); // SEND C
    // ... and on anything else, on the first
    preselect(&st, itCur(.duet, .{ .fx = 7, .fxparam = 40 }));
    try t.expectEqual(@as(usize, 0), st.sel);

    // s122: the LETTERS list itself, reopened on a placed send, lands
    // ON the door so ENTER walks in — it used to fall to A, and ENTER
    // ENTER wrote `AE4` over a `b64`. Both dialects' lists.
    st = .{ .kind = .it_fx };
    preselect(&st, fxm.IT_SEND_FX[1]);
    try t.expect(IT_FX[st.sel].marker);
    st = .{ .kind = .fx };
    preselect(&st, 0x19);
    try t.expect(FX_LIST[st.sel].marker);
    // ... all four SD bytes since s123 (`1A`/`1B` are c/d by hand)
    for (fxm.SD_SEND_FX) |b| {
        st = .{ .kind = .fx };
        preselect(&st, b);
        try t.expect(FX_LIST[st.sel].marker);
    }
    // ... while a plain letter still lands on its own row
    st = .{ .kind = .it_fx };
    preselect(&st, 2); // B
    try t.expectEqual(@as(usize, 1), st.sel);
    try t.expectEqual(@as(u8, 'B'), IT_FX[st.sel].label[0]);
}

test "the IT letters are the WHOLE alphabet, in the file's own order" {
    // 26 letters + M33's DUET FX door at the foot (the letters keep
    // their indices, so the door can only ever be last)
    try t.expectEqual(@as(usize, 27), IT_FX.len);
    const letters = IT_FX[0..26];
    for (letters, 0..) |e, i| {
        try t.expectEqual(@as(u8, @intCast(i + 1)), e.code); // A..Z = 1..26
        try t.expectEqual(@as(usize, 1), e.label.len);
        try t.expectEqual(@as(u8, 'A' + @as(u8, @intCast(i))), e.label[0]);
        try t.expect(!e.family); // the letters are not nibble families
        try t.expect(!e.marker);
    }
    try t.expect(IT_FX[26].marker);
    try t.expectEqual(Kind.duet, IT_FX[26].drill.?);
    // only S walks in, and it walks into the S family
    for (letters) |e| {
        if (e.code == IT_S) try t.expectEqual(Kind.it_sxx, e.drill.?) else try t.expect(e.drill == null);
    }
    // the S rows are HIGH nibbles (the low one stays the dialed value)
    for (IT_SXX) |e| {
        try t.expect(e.family);
        try t.expectEqual(@as(u8, 0), e.code & 0x0F);
        try t.expectEqual(@as(u8, 'S'), e.label[0]);
    }
    // the volume rows ARE the stored commands, all ten of them
    try t.expectEqual(@as(usize, 10), IT_VOL.len);
    for (IT_VOL) |e| {
        const vc: itf.VolCmd = @enumFromInt(e.code);
        try t.expect(vc != .none);
        var buf: [3]u8 = undefined;
        // the label is the letter the pattern grid draws for it
        try t.expectEqual(itf.volText(vc, 0, &buf)[0], e.label[0]);
    }
}

test "itKind: the field decides the list, the param column reads the cell" {
    var cell = itf.Cell{};
    try t.expectEqual(Kind.it_vol, itKind(.vol, cell).?);
    try t.expectEqual(Kind.it_fx, itKind(.fx, cell).?);
    try t.expectEqual(Kind.it_fx, itKind(.param, cell).?); // no fx there yet
    cell.fx = IT_S;
    try t.expectEqual(Kind.it_sxx, itKind(.param, cell).?); // an S cell drills
    try t.expectEqual(Kind.it_fx, itKind(.fx, cell).?); // ... but the FX column stays letters
    // IT's note column has no effects, and the ins column is a number
    try t.expect(itKind(.note, cell) == null);
    try t.expect(itKind(.ins, cell) == null);
}

test "preselect lands on the IT cell's own effect, S by high nibble" {
    var st = State{ .kind = .it_fx };
    const cell = itf.Cell{ .fx = 7, .fxparam = 0xB3, .volcmd = .porta_up, .volparam = 4 };
    preselect(&st, itCur(.it_fx, cell));
    try t.expectEqual(@as(u8, 'G'), selected(&st).label[0]);
    st.kind = .it_sxx;
    preselect(&st, itCur(.it_sxx, cell));
    try t.expectEqualStrings("SBx", selected(&st).label); // $B3 = pattern loop
    st.kind = .it_vol;
    preselect(&st, itCur(.it_vol, cell));
    try t.expectEqual(@as(u8, 'f'), selected(&st).label[0]);
}

test "applyIt writes the dialect: fx keeps the param, S keeps the value, vol clamps" {
    // an FX pick keeps the parameter the cell already carried
    var cell = itf.Cell{ .fx = 1, .fxparam = 0x24 };
    var out = applyIt(.it_fx, cell, IT_FX[6]); // G
    try t.expectEqual(@as(u8, 7), out.fx);
    try t.expectEqual(@as(u8, 0x24), out.fxparam);
    // the S pick replaces ONLY the sub-command nibble. Found by LABEL,
    // not by index: s147's S5x row shifted every index below it and
    // broke this line, which is the second time a list grew under it.
    const scx = blk: {
        for (&IT_SXX) |*e| if (std.mem.eql(u8, e.label, "SCx")) break :blk e.*;
        unreachable;
    };
    out = applyIt(.it_sxx, out, scx); // SCx note cut
    try t.expectEqual(IT_S, out.fx);
    try t.expectEqual(@as(u8, 0xC4), out.fxparam); // the dialed 4 survives
    // a volume command inherits the parameter, clamped into its range
    cell = itf.Cell{ .volcmd = .vol, .volparam = 64 };
    out = applyIt(.it_vol, cell, IT_VOL[2]); // a = fine vol up, 0-9
    try t.expectEqual(itf.VolCmd.fine_vol_up, out.volcmd);
    try t.expectEqual(@as(u8, 9), out.volparam);
    // ... and v/p keep the whole 0-64 range
    out = applyIt(.it_vol, .{ .volcmd = .vol, .volparam = 48 }, IT_VOL[1]);
    try t.expectEqual(itf.VolCmd.pan, out.volcmd);
    try t.expectEqual(@as(u8, 48), out.volparam);
    // the volume pick never touches the effect columns, and vice versa
    try t.expectEqual(@as(u8, 0), out.fx);
    try t.expectEqual(itf.VolCmd.none, applyIt(.it_fx, .{}, IT_FX[0]).volcmd);
}

// m64's s50 report, from the pattern grid: open the picker on a `58`,
// it lands on `5x` (preselect), press ENTER and the 8 was gone. The
// LOOK must not cost the value — and the two halves are one test,
// because the family preselect LANDS on is the family applySw keeps.
test "applySw: the family you are already in keeps its dialed byte" {
    // the ins column, m64's own case
    const sustain = INS_FX[2];
    const release = INS_FX[3];
    try t.expectEqual(@as(u8, 0x50), sustain.code);
    try t.expectEqual(@as(u8, 0x58), applySw(0x58, sustain)); // kept
    try t.expectEqual(@as(u8, 0x60), applySw(0x58, release)); // a different effect
    try t.expectEqual(@as(u8, 0x50), applySw(0x50, sustain)); // already bare: no move
    try t.expectEqual(@as(u8, 0x50), applySw(0x00, sustain)); // empty cell: the base
    try t.expectEqual(@as(u8, 0x50), applySw(0x07, sustain)); // an instrument number
    // $3F LEGATO is not a family — it is one byte, and it always writes
    try t.expectEqual(@as(u8, LEGATO), applySw(0x3E, INS_FX[0]));
    try t.expectEqual(@as(u8, LEGATO), applySw(LEGATO, INS_FX[0]));
    // the fx column's fourteen behave the same way ($9x vib rate)
    var st = State{ .kind = .fx };
    preselect(&st, 0x9C);
    try t.expectEqual(@as(u8, 0x9C), applySw(0x9C, selected(&st)));
    // ... and a BIG-FX never keeps anything: its parameter is a
    // separate byte, which the commit leaves alone on its own
    preselect(&st, 0x03);
    try t.expectEqual(@as(u8, 0x03), applySw(0x03, selected(&st)));
    try t.expectEqual(@as(u8, 0x03), applySw(0x0C, BIG_FX[2]));
    // the note column's vibrato — the rule IV.5 hand-rolled, now shared
    st = .{ .kind = .note };
    preselect(&st, 0x6A);
    try t.expectEqual(@as(u8, 0x6A), applySw(0x6A, selected(&st)));
    try t.expectEqual(@as(u8, 0x60), applySw(0x25, NOTE_FX[0])); // over a NOTE
    try t.expectEqual(@as(u8, 0x78), applySw(0x6A, NOTE_FX[1])); // porta: not a family
    // THE INVARIANT: whatever preselect lands on, applySw keeps. If
    // these two ever disagree, opening the picker to LOOK destroys a
    // byte — which is the bug this test exists for.
    for ([_]Kind{ .fx, .note, .note_vib, .ins_fx }) |k| {
        var s = State{ .kind = k };
        for (0..256) |i| {
            const cur: u8 = @intCast(i);
            s.sel = 0;
            preselect(&s, cur);
            const e = selected(&s);
            const landed = if (e.family) e.code == (cur & 0xF0) else e.code == cur;
            if (landed) try t.expectEqual(cur, applySw(cur, e));
        }
    }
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

test "s143c: the special-byte lists - columns and bytes" {
    for ([_][]const Entry{ &SW_WF, &SW_PW, &SW_FLT, &CHORD_MARK }) |es| {
        for (es) |e| {
            try t.expect(!e.family and e.drill == null and !e.marker);
            try t.expect(e.col <= 2);
        }
    }
    // every command column offers JUMP and END; the ARP column the chord
    // call and the NOP; the detune its NOP; FILTER's third its override
    try t.expectEqual(swiedit.JUMP, SW_WF[0].code);
    try t.expectEqual(@as(u8, 0xFF), SW_WF[1].code);
    try t.expectEqual(@as(u8, 0x7F), SW_WF[2].code);
    try t.expectEqual(@as(u8, 1), SW_WF[2].col);
    try t.expectEqual(@as(u8, 0x80), SW_WF[3].code);
    try t.expectEqual(@as(u8, 2), SW_WF[4].col);
    for ([_][]const Entry{ &SW_PW, &SW_FLT }) |es| {
        try t.expectEqual(swiedit.JUMP, es[0].code);
        try t.expectEqual(@as(u8, 0), es[0].col);
        try t.expectEqual(@as(u8, 0xFF), es[1].code);
    }
    for (SW_FLT[2..]) |e| try t.expect(e.col == 2 and (e.code & 0xF0) == 0x80);
    try t.expectEqual(chordedit.RETURN, CHORD_MARK[0].code);
    try t.expectEqual(chordedit.LOOP, CHORD_MARK[1].code);
    // preselectCol: the cell's own row, else the column's first row
    var st = State{ .kind = .sw_wf };
    preselectCol(&st, 2, 0xFF); // a detune NOP, not the WF END
    try t.expectEqual(@as(usize, 4), st.sel);
    preselectCol(&st, 1, 0x0C); // an arp value: the column's first row
    try t.expectEqual(@as(usize, 2), st.sel);
    preselectCol(&st, 0, 0x21); // a waveform: the WF column's first
    try t.expectEqual(@as(usize, 0), st.sel);
    st = .{ .kind = .chord_mark };
    preselect(&st, chordedit.LOOP);
    try t.expectEqual(@as(usize, 1), st.sel);
    try t.expectEqual(Kind.sw_pw, swTableKind(.pw).?);
    try t.expect(swTableKind(.header) == null);
    try t.expect(isSwTable(.sw_flt) and !isSwTable(.chord_mark) and !isSwTable(.fx));
    try t.expect(!Kind.sw_wf.isIt() and !Kind.chord_mark.isIt());
}

test "every list's lines fit its own popup, the grey rows' too" {
    for (std.enums.values(Kind)) |k| for (list(k)) |e| {
        errdefer std.debug.print("{s} {s}: {d} of {d}\n", .{ @tagName(k), e.name, e.desc.len, descRoom(k) });
        // one row, and the enum lists two (`descRows`)
        const rows = descRows(e.desc, descRoom(k));
        try t.expect(rows[0].len > 0 and rows[0].len <= descRoom(k) and rows[1].len <= descRoom(k));
        if (!isEnumList(k)) try t.expectEqual(@as(usize, 0), rows[1].len);
        for (std.enums.values(Home)) |h| {
            const why = (State{ .kind = k, .home = h }).dimmed(e) orelse continue;
            try t.expect(why.len > 0 and why.len <= descRoom(k));
        }
    };
}

/// Every write a player makes, with the call it was made in.
const Tape = struct {
    recs: std.ArrayList(u32) = .{},
    call: u32 = 0,
    pub fn write(self: *Tape, sid: usize, addr: u8, val: u8) void {
        std.debug.assert(sid == 0);
        self.recs.append(t.allocator, self.call << 16 | @as(u32, addr) << 8 | val) catch @panic("oom");
    }
    fn hybrid(ctx: *anyopaque, addr: u8, val: u8) void {
        write(@ptrCast(@alignCast(ctx)), 0, addr, val);
    }
};

/// The bytes a row of the list can store: a family rides its nibble, a big
/// effect has a value of its own.
const TRY_VALS = [_]u8{ 0x04, 0x13, 0x25, 0x36, 0x47, 0x9A };
fn tryCell(e: Entry, k: usize) struct { fx: u8, val: u8 } {
    const v = TRY_VALS[k];
    return if (e.family) .{ .fx = e.code | (v & 0x0F), .val = 0 } else .{ .fx = e.code, .val = v };
}

test "a SID column's grey rows are exactly what its player ignores" {
    const swhy = duet.sid.swhybrid;
    const mod = try duet.sid.swmod.createTemplate(t.allocator, 1);
    defer mod.deinit();
    const run = struct {
        fn f(pool: []duet.sid.swinst.SwInstrument, cell: swhy.RowIn, tape: *Tape) @FieldType(swhy.HybridSid, "chip") {
            var h = swhy.HybridSid{ .pool = pool, .write_fn = Tape.hybrid, .write_ctx = tape };
            for (0..16) |i| {
                var in = swhy.TickIn{ .new_row = i % 4 == 0 };
                if (i == 0) in.row[0] = .{ .note = 61, .ins = 1 };
                if (i == 4) in.row[0] = cell; // no note: a hard restart reads the byte
                h.tick(&in);
                tape.call += 1;
            }
            return h.chip;
        }
    }.f;
    var plain = Tape{};
    defer plain.recs.deinit(t.allocator);
    const rest = run(mod.instruments, .{}, &plain);
    try t.expect(plain.recs.items.len > 20);
    var grey: usize = 0;
    for (FX_LIST) |e| {
        if (e.marker) continue; // the sends are the mixer's, and real here
        var ignored = true;
        for (0..TRY_VALS.len) |k| {
            const c = tryCell(e, k);
            var tape = Tape{};
            defer tape.recs.deinit(t.allocator);
            const chip = run(mod.instruments, .{ .fx = c.fx, .val = c.val }, &tape);
            if (!std.meta.eql(rest, chip) or !std.mem.eql(u32, plain.recs.items, tape.recs.items)) ignored = false;
        }
        errdefer std.debug.print("{X:0>2} {s}: ignored {}\n", .{ e.code, e.name, ignored });
        try t.expectEqual(ignored, (State{ .home = .sid_col }).dimmed(e) != null);
        // ... and what the time belongs to does not leave in an export
        const time = ignored and !e.family;
        try t.expectEqual(time, !e.family and duet.sid.swexport.tempoFamilyBigFx(e.code));
        grey += @intFromBool(ignored);
    }
    try t.expect(grey > 0 and grey < FX_LIST.len / 2);
    try t.expect((State{ .home = .sid_col }).dimmed(DUET_ROW_SD) == null);
}

test "a .swm track's grey rows are exactly what SID-Wizard's player ignores" {
    const swmod = duet.sid.swmod;
    const SwPlayer = duet.sid.swplayer.SwPlayer;
    const mod = try swmod.createTemplate(t.allocator, 1);
    defer mod.deinit();
    try t.expect(mod.setTempoTable(&[_]u8{ 0x04, 0x85 }));
    const Heard = struct {
        chip: @TypeOf(@as(SwPlayer, undefined).chips[0]),
        tempo: @FieldType(SwPlayer, "tempo_tbl"),
        base: [3]u8,
    };
    const run = struct {
        fn f(m: *swmod.SwModule, row: swmod.Row, tape: *Tape) !Heard {
            var rows: [8]swmod.Row = @splat(.{});
            rows[0] = .{ .note = 0x30, .ins = 1 };
            rows[1] = row;
            try t.expect(m.setPatternRows(0, &rows));
            var p = SwPlayer.init(m, 0);
            for (0..32) |_| {
                p.callUngated(tape);
                tape.call += 1;
            }
            return .{ .chip = p.chips[0], .tempo = p.tempo_tbl, .base = .{ p.tracks[0].tmp_base, p.tracks[1].tmp_base, p.tracks[2].tmp_base } };
        }
    }.f;
    var plain = Tape{};
    defer plain.recs.deinit(t.allocator);
    const rest = try run(mod, .{}, &plain);
    try t.expect(plain.recs.items.len > 20);
    for (FX_LIST) |e| {
        const grey = (State{ .home = .track }).dimmed(e) != null;
        if (e.marker) {
            try t.expect(grey); // a send has no byte there
            continue;
        }
        var ignored = true;
        for (0..TRY_VALS.len) |k| {
            const c = tryCell(e, k);
            var tape = Tape{};
            defer tape.recs.deinit(t.allocator);
            const heard = try run(mod, .{ .fx = c.fx, .val = c.val }, &tape);
            if (!std.meta.eql(rest, heard) or !std.mem.eql(u32, plain.recs.items, tape.recs.items)) ignored = false;
        }
        errdefer std.debug.print("{X:0>2} {s}: ignored {}\n", .{ e.code, e.name, ignored });
        try t.expectEqual(ignored, grey);
    }
}

test "S9x stands in the S list between its neighbours and keeps the digit" {
    var st = State{ .kind = .it_sxx };
    for ([_]u8{ 0x90, 0x91, 0x9E, 0x9F }) |b| {
        preselect(&st, b);
        try t.expectEqualStrings("S9x", selected(&st).label);
        try t.expectEqual(b, applyIt(.it_sxx, .{ .fx = IT_S, .fxparam = b }, selected(&st)).fxparam);
    }
    // ... and S1x, which plays since s165, is the first of them
    preselect(&st, 0x11);
    try t.expectEqualStrings("GLISSANDO", selected(&st).name);
    for (IT_SXX[1..], IT_SXX[0 .. IT_SXX.len - 1]) |b, a| try t.expect(a.code < b.code);
}
