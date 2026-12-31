//! THE OPS PICKER (XII phase 3; XXXIV.2 gave it the instruments page) —
//! m64's *"a special menu that can pop up, where we can with a picker
//! execute an operation on the selection"*, and then *"1 key to
//! memorize"*: `^P` lists what can be done with the thing UNDER THE
//! CURSOR. One popup, in the `fxpick` mold: the lists are DATA, the state
//! is a cursor and a filter, and everything here is movy-free so it tests
//! from the app's root.
//!
//! ONE BODY, THREE LISTS. `State.on` says where the cursor stood when it
//! opened: null = the pattern grid (the BLOCK's verbs), else which of the
//! six instrument lists (the SLOT's). The draw, the filter, the walk and
//! the keys never ask which. Inside a SID instrument's table, or on a chord,
//! `State.part` says which one (XXXIV.3c): COPY and PASTE are that one's
//! there, with their keys, and the whole instrument's stand under them
//! without one, because the keys would take the table.
//!
//! On SONG, SWM SONG, MIXER and MIXER FX (XXXIV.2b) `State.place` says what
//! is under the cursor, and there **a row IS a key of its page**: picking it
//! presses that key (`Press`), so no row can print one key and do another.
//! Which rows a place shows is asked of the page's own reducer when the list
//! opens (`ui/pageops.zig`): a row whose key would only refuse is not there,
//! because a picker row that refuses teaches nothing.
//!
//! THREE RULES CARRY THE WHOLE DESIGN:
//!
//! 1. **It is SCOPE-AWARE, and the title says which scope.** With a
//!    block up it runs on the block; without one, opening the picker
//!    MARKS the side the cursor is on, so the scope is never invisible
//!    — you see exactly what the verb will hit before you pick it. On
//!    the instruments page the title is the slot's number and name.
//! 2. **Every row prints its own key.** The picker is the discovery
//!    road and the keys are the fast road, so the picker has to teach
//!    the keys rather than hide them — a menu whose entries have no
//!    shortcuts trains people to keep using the menu.
//! 3. **Nothing for the whole program** (m64: *"No whole program actions
//!    in the CTRL-P menu please"*). Open, save and export keep their own
//!    keys and the PROJECT page.
//!
//! Ops that need a NUMBER are not here yet (scale volume, humanize):
//! they want the form kit, and the form kit is where m64's LSDJ law
//! still says SHIFT+arrows changes a value.

const std = @import("std");
const kb = @import("keymap.zig");
const undo = @import("../undo.zig");
const seqpick = @import("seqpick.zig");
const seqedit = @import("seqedit.zig");
const Part = @import("tabclip.zig").Part;

/// Which instrument list the cursor stands on — the six the rack has, in
/// the undo store's own words (`InsSlot.kind` in main.zig).
pub const List = undo.RackKind;

/// What the picker can run. The ones with a key beside them are the same
/// verb the key runs — one implementation, two roads.
pub const Op = union(enum) { block: Block, slot: Slot, press: Press };

/// ... on the grid
pub const Block = enum {
    copy,
    cut,
    paste,
    history,
    mix,
    translate,
    clear,
    semi_up,
    semi_down,
    oct_up,
    oct_down,
    set_ins,
    interpolate,
    reverse,
    roll_up,
    roll_down,
    bounce,
    /// the grid's own light, no block's verb
    pulse,

    /// Does it act on the marked block? A paste goes to the CURSOR, so a side
    /// that opening the list has marked says nothing about it, and must not
    /// stay behind for the next DEL (XXXIV.5d).
    pub fn onMark(self: Block) bool {
        return switch (self) {
            .paste, .mix, .translate, .history, .pulse => false,
            else => true,
        };
    }
};

/// ... and on an instrument
pub const Slot = enum {
    /// the table or chord the cursor is in, not the instrument around it
    part_copy,
    part_paste,
    copy,
    paste,
    history,
    new_ins,
    edit,
    import,
    import_all,
    duplicate,
    move,
    load,
    save,
    clear,
    clear_notes,
    sheet,
    osc,
};

/// ... and on the pages whose rows are keys: the key to press there.
pub const Press = union(enum) {
    enter,
    shift_enter,
    insert,
    delete,
    char: u8,
    /// CTRL and a letter
    ctrl: u8,
    /// ALT+INS, SWM SONG's whole row
    row_again,
    /// ALT+D there, one voice as new
    dup_voice,
    /// the keymap's own two: `play_resume` and `chan_mute`
    play_here,
    mute,

    /// The keymap action behind it, where a key layout may move the key ...
    fn act(self: Press) ?kb.Action {
        return switch (self) {
            .play_here => .play_resume,
            .mute => .chan_mute,
            else => null,
        };
    }

    /// ... and the page's own key as a row prints it.
    fn name(comptime self: Press) []const u8 {
        return switch (self) {
            .enter => "ENTER",
            .shift_enter => "SHIFT+ENTER",
            .insert => "INS",
            .delete => "DEL",
            .char => |c| &[1]u8{c},
            .ctrl => |c| &[2]u8{ '^', std.ascii.toUpper(c) },
            .row_again => "ALT+INS",
            .dup_voice => "ALT+D",
            .play_here, .mute => "",
        };
    }
};

/// What stands under the cursor on those pages.
pub const Place = enum {
    // SONG
    order,
    chan,
    chip,
    // SWM SONG: a phrase, a jump, any other row; the row that ends the
    // track, as an END or as a jump (and every cell below it, where the
    // track's keys mean that row); the SUBTUNE line's two halves; the TEMPO
    // pane
    sw_phrase,
    sw_jump,
    sw_fx,
    sw_end,
    sw_end_jump,
    sw_subtune,
    sw_tempo,
    sw_prog,
    // MIXER: a strip, by what the row is
    mx_level, // a channel's VOL, any PAN
    mx_sw, // MUTE, SOLO
    mx_fader,
    mx_eq,
    mx_out_fader, // MASTER's two: it has no mute
    mx_out_eq,
    mx_comp,
    mx_lim,
    // MIXER FX
    fx_send,
    fx_unit,
    fx_ret, // LEVEL
    fx_ret_meter,
    fx_ret_sw, // MUTE, SOLO
    fx_ret_eq,
};
const Places = std.EnumSet(Place);

pub const Entry = struct {
    op: Op,
    name: []const u8,
    /// The teaching line under the list — what it does, in the user's
    /// words, and what it needs if it needs anything.
    desc: []const u8,
    /// The chord that runs the same verb, printed on the row. `null` =
    /// this one lives only here (which is a reason to give it a key
    /// later, not a reason to hide it).
    act: ?kb.Action = null,
    /// A key its page spells itself, outside the keymap (`insNav`'s ^D,
    /// BKSP, DEL; the sample's A) — so nothing can print it but the row.
    key: []const u8 = "",
    /// The instrument lists that offer it (the grid's rows ignore it).
    on: Lists = ALL,
    /// Where on such a list or in its editor.
    at: At = .any,
    /// The places that may offer it (the pages whose rows are keys).
    in: Places = .{},
    /// It runs on the IT song's columns alone: a SID-Wizard track has no
    /// such verb, there it could only refuse.
    it_only: bool = false,

    /// The key as the row prints it; empty = it has none.
    pub fn keyLabel(self: *const Entry, km: *const kb.Keymap) []const u8 {
        const a = self.act orelse return self.key;
        // MUTE's first key is ENTER on a terminal without the kitty
        // protocol, so its row names the other one too
        return if (a == .chan_mute) km.labelAll(a) else km.label(a);
    }
};

/// A row is offered everywhere, on the slot as a whole, in any of its parts,
/// or in one of them alone.
const At = union(enum) {
    any,
    whole,
    in_part,
    part: Part,

    pub fn holds(self: At, here: ?Part) bool {
        return switch (self) {
            .any => true,
            .whole => here == null,
            .in_part => here != null,
            .part => |p| here == p,
        };
    }
};

const Lists = std.EnumSet(List);
const ALL = Lists.initFull();
const SW = Lists.initMany(&.{ .swi, .swm_inst });
const SYNTH = Lists.initMany(&.{ .dust, .dusk });
const NOT_SYNTH = SYNTH.complement();

/// The popup's width on each — the grid's own, and the one an instrument's
/// longest sentence needs.
pub const BLOCK_W: usize = 62;
pub const SLOT_W: usize = 66;
pub const PLACE_W: usize = 62;

/// THE GRID'S LIST.
pub const BLOCK_ROWS = [_]Entry{
    .{ .op = .{ .block = .copy }, .name = "COPY", .act = .block_copy, .desc = "take the block - to paste here or in another DUET" },
    .{ .op = .{ .block = .cut }, .name = "CUT", .act = .block_cut, .desc = "copy it, then empty it" },
    .{ .op = .{ .block = .paste }, .name = "PASTE", .act = .block_paste, .desc = "the clipboard at the cursor, on the fields it came from" },
    .{ .op = .{ .block = .history }, .name = "PASTE FROM HISTORY...", .act = .clip_history, .desc = "pick one of the last 16 copies, from any DUET" },
    .{ .op = .{ .block = .mix }, .name = "MIX PASTE", .act = .block_mix, .desc = "paste into the GAPS only - what is already playing stays" },
    .{ .op = .{ .block = .translate }, .name = "TRANSLATE PASTE", .act = .block_translate, .desc = "paste across a seam, effects translated, with a report" },
    .{ .op = .{ .block = .clear }, .name = "CLEAR", .key = "DEL", .desc = "empty every field the block covers" },
    .{ .op = .{ .block = .semi_up }, .name = "TRANSPOSE +1", .act = .block_semi_up, .desc = "every note up a semitone" },
    .{ .op = .{ .block = .semi_down }, .name = "TRANSPOSE -1", .act = .block_semi_down, .desc = "every note down a semitone" },
    .{ .op = .{ .block = .oct_up }, .name = "OCTAVE +1", .act = .block_oct_up, .desc = "every note up twelve semitones" },
    .{ .op = .{ .block = .oct_down }, .name = "OCTAVE -1", .act = .block_oct_down, .desc = "every note down twelve semitones" },
    .{ .op = .{ .block = .set_ins }, .name = "SET INSTRUMENT", .act = .block_set_ins, .desc = "re-voice every note to the selected instrument" },
    .{ .op = .{ .block = .interpolate }, .name = "INTERPOLATE", .desc = "ramp each column from its first value to its last" },
    .{ .op = .{ .block = .reverse }, .name = "REVERSE ROWS", .desc = "last row first, first row last" },
    .{ .op = .{ .block = .roll_up }, .name = "ROLL UP", .desc = "rotate the rows up; the top wraps to the bottom" },
    .{ .op = .{ .block = .roll_down }, .name = "ROLL DOWN", .desc = "rotate the rows down; the bottom wraps to the top" },
    .{ .op = .{ .block = .bounce }, .name = "BOUNCE TO AUDIO", .act = .export_sample, .it_only = true, .desc = "render the block: listen, save a wav, or fill a P##" },
    .{ .op = .{ .block = .pulse }, .name = "GRID PULSE", .act = .pulse_toggle, .desc = "the light on the grid as it plays: OFF, LINE, CHAR" },
    // NO DOUBLE/HALVE LENGTH. They shipped in s68 and came straight
    // back out: our "stretch inside the block's own rows" dropped every
    // second note off the block's end, which is a delete wearing a
    // resize's name. IT spends Alt-F/Alt-G on this and we could not
    // verify what schism actually does with them — and the house rule
    // is that IT semantics come from ITTECH.TXT and the corpus, never
    // from a guess. They come back when there is something to check
    // them against. (m64, s68)
};

/// AN INSTRUMENT'S LIST. A verb two families spell differently is two rows
/// with the same op, each on its own lists — no list ever shows both.
pub const SLOT_ROWS = [_]Entry{
    .{ .op = .{ .slot = .copy }, .at = .whole, .name = "COPY", .act = .block_copy, .desc = "take it - for another slot, another song or another DUET" },
    .{ .op = .{ .slot = .paste }, .at = .whole, .name = "PASTE OVER", .act = .block_paste, .desc = "put the copied one in this slot, over what it holds" },
    .{ .op = .{ .slot = .part_copy }, .at = .{ .part = .wf }, .name = "COPY WF/ARP TABLE", .act = .block_copy, .desc = "only this table, its release row and the chord it calls" },
    .{ .op = .{ .slot = .part_paste }, .at = .{ .part = .wf }, .name = "PASTE OVER WF/ARP TABLE", .act = .block_paste, .desc = "the copied WF/ARP table in place of this one, all of it" },
    .{ .op = .{ .slot = .part_copy }, .at = .{ .part = .pulse }, .name = "COPY PULSE TABLE", .act = .block_copy, .desc = "only this table, and its release row" },
    .{ .op = .{ .slot = .part_paste }, .at = .{ .part = .pulse }, .name = "PASTE OVER PULSE TABLE", .act = .block_paste, .desc = "the copied pulse table in place of this one, all of it" },
    .{ .op = .{ .slot = .part_copy }, .at = .{ .part = .filter }, .name = "COPY FILTER TABLE", .act = .block_copy, .desc = "only this table, and its release row" },
    .{ .op = .{ .slot = .part_paste }, .at = .{ .part = .filter }, .name = "PASTE OVER FILTER TABLE", .act = .block_paste, .desc = "the copied filter table in place of this one, all of it" },
    .{ .op = .{ .slot = .part_copy }, .at = .{ .part = .chord }, .name = "COPY CHORD", .act = .block_copy, .desc = "only this chord, its notes and its end mark" },
    .{ .op = .{ .slot = .part_paste }, .at = .{ .part = .chord }, .name = "PASTE OVER CHORD", .act = .block_paste, .desc = "the copied chord here, for every instrument that calls it" },
    .{ .op = .{ .slot = .history }, .name = "PASTE FROM HISTORY...", .act = .clip_history, .desc = "pick one of the last 16 copies, from any DUET" },
    .{ .op = .{ .slot = .copy }, .at = .in_part, .name = "COPY INSTRUMENT", .desc = "all of it - for another slot, another song or another DUET" },
    .{ .op = .{ .slot = .paste }, .at = .in_part, .name = "PASTE OVER INSTRUMENT", .desc = "the copied instrument in this slot, over what it holds" },
    .{ .op = .{ .slot = .new_ins }, .on = Lists.initOne(.instrument), .name = "NEW FROM A SAMPLE...", .desc = "a new I## in the first empty slot - you pick its sample" },
    .{ .op = .{ .slot = .edit }, .on = Lists.initOne(.sample), .name = "EDIT THE SAMPLE...", .key = "A", .desc = "crop, reverse, normalize, fade - hear it before you keep it" },
    .{ .op = .{ .slot = .import }, .on = NOT_SYNTH, .name = "IMPORT...", .desc = "pick parts out of another file, one at a time" },
    .{ .op = .{ .slot = .import }, .on = SYNTH, .name = "IMPORT PATCH...", .act = .open_instrument, .desc = "pick patches out of another project, one at a time" },
    .{ .op = .{ .slot = .import_all }, .on = SW, .name = "IMPORT ALL...", .desc = "every instrument of another tune, on its own number if free" },
    .{ .op = .{ .slot = .duplicate }, .name = "DUPLICATE", .key = "^D", .desc = "a second one of it in an empty slot" },
    .{ .op = .{ .slot = .move }, .name = "MOVE TO...", .desc = "another number for it - it swaps places with what is there" },
    .{ .op = .{ .slot = .load }, .on = Lists.initOne(.sample), .name = "LOAD .WAV...", .desc = "a sound file into THIS slot" },
    .{ .op = .{ .slot = .load }, .on = SW, .name = "LOAD .SWI...", .desc = "an instrument file into THIS slot" },
    .{ .op = .{ .slot = .save }, .on = Lists.initOne(.sample), .name = "SAVE AS .WAV", .act = .export_sample, .desc = "this sample as a file, beside the song" },
    .{ .op = .{ .slot = .save }, .on = SW, .name = "SAVE AS .SWI...", .desc = "this instrument as a file of its own" },
    .{ .op = .{ .slot = .clear }, .on = NOT_SYNTH, .name = "CLEAR", .key = "BKSP", .desc = "empty this slot - no other number moves" },
    .{ .op = .{ .slot = .clear }, .on = SYNTH, .name = "CLEAR", .key = "BKSP", .desc = "the default patch back - no other number moves" },
    .{ .op = .{ .slot = .clear_notes }, .on = NOT_SYNTH, .name = "CLEAR + NOTES", .key = "DEL", .desc = "empty it, and wipe every note that plays it" },
    .{ .op = .{ .slot = .clear_notes }, .on = SYNTH, .name = "CLEAR + NOTES", .key = "DEL", .desc = "the default patch back, and wipe every note that plays it" },
    .{ .op = .{ .slot = .sheet }, .name = "WAV SHEET...", .desc = "16 or 32 notes of it in one .wav, for a sampler" },
    .{ .op = .{ .slot = .osc }, .name = "OSCILLOSCOPE", .act = .osc_toggle, .desc = "look at the sound while you play it" },
};

fn set(comptime l: []const Place) Places {
    return Places.initMany(l);
}
const SW_BODY = set(&.{ .sw_phrase, .sw_jump, .sw_fx });
const SW_LAST = set(&.{ .sw_end, .sw_end_jump });
const SW_ROW = SW_BODY.unionWith(SW_LAST);
const MX_MUTE = set(&.{ .mx_level, .mx_sw, .mx_fader, .mx_eq });
const FX_RET = set(&.{ .fx_ret, .fx_ret_meter, .fx_ret_sw, .fx_ret_eq });

fn row(comptime in: Places, comptime p: Press, name: []const u8, desc: []const u8) Entry {
    return .{ .op = .{ .press = p }, .in = in, .name = name, .act = p.act(), .key = comptime p.name(), .desc = desc };
}

/// THE PAGES' LIST (XXXIV.2b), m64's trial: the row itself first, then what
/// it may become. The keys are printed by `row`, never typed here.
pub const PLACE_ROWS = [_]Entry{
    // ---- SONG, the order list
    row(set(&.{.order}), .enter, "OPEN PATTERN", "edit the pattern this position plays"),
    row(set(&.{.order}), .play_here, "PLAY FROM HERE", "start the song at this position"),
    row(set(&.{.order}), .{ .char = 'n' }, "REPEAT", "insert the same pattern once more"),
    row(set(&.{.order}), .{ .ctrl = 'd' }, "DUPLICATE AS NEW", "a copy with its own number after this one, to change"),
    row(set(&.{.order}), .{ .char = 'N' }, "INSERT UNUSED PATTERN", "the first one no position plays, after this one"),
    row(set(&.{.order}), .delete, "DELETE", "remove this position, the rest moves up"),
    row(set(&.{.order}), .{ .char = '+' }, "SKIP MARK  +++", "this position plays nothing, the song goes on"),
    row(set(&.{.order}), .{ .char = '-' }, "END MARK  ---", "the song ends here"),
    // ---- SONG, CHANNELS
    row(set(&.{.chan}), .mute, "MUTE / UNMUTE", "saved in the song (ENTER on the MUTE field)"),
    row(set(&.{ .chan, .chip }), .{ .char = 'l' }, "PAN LEFT", "hard left"),
    row(set(&.{ .chan, .chip }), .{ .char = 'm' }, "PAN CENTER", "the middle"),
    row(set(&.{ .chan, .chip }), .{ .char = 'r' }, "PAN RIGHT", "hard right"),
    row(set(&.{.chan}), .{ .char = 's' }, "SURROUND", "IT's surround: the right side inverted"),
    row(set(&.{.chip}), .enter, "NEXT PAN STOP", "step through the chip's stereo places"),
    // ---- SWM SONG
    row(set(&.{.sw_phrase}), .enter, "OPEN PHRASE", "edit the phrase under the cursor"),
    row(set(&.{ .sw_jump, .sw_end_jump }), .enter, "FOLLOW JUMP", "go to the row or subtune it names"),
    row(SW_ROW, .shift_enter, "OPEN WHOLE ROW", "every track's phrase of this row, on the grid"),
    row(SW_ROW, .play_here, "PLAY FROM HERE", "start all tracks at this row"),
    row(SW_ROW, .{ .ctrl = 'd' }, "DUPLICATE ROW AS NEW", "this row below, every phrase as a copy to change"),
    row(set(&.{.sw_phrase}), .dup_voice, "DUPLICATE PHRASE AS NEW", "a copy to change under it, on this track alone"),
    row(SW_BODY, .{ .char = 'n' }, "REPEAT", "this entry once more, under it"),
    row(SW_LAST, .{ .char = 'n' }, "INSERT PHRASE 01", "above the track's last row"),
    row(SW_ROW, .row_again, "REPEAT WHOLE ROW", "every track's entry of this row once more, under it"),
    row(SW_BODY, .{ .char = 'N' }, "INSERT UNUSED PHRASE", "the first one this subtune does not play"),
    row(SW_LAST, .{ .char = 'N' }, "INSERT UNUSED PHRASE", "above the end: the first one this subtune does not play"),
    row(SW_BODY, .delete, "DELETE", "remove this entry, the rest moves up"),
} ++ KIND_ROWS ++ [_]Entry{
    row(set(&.{.sw_tempo}), .enter, "FUNKTEMPO ON / OFF", "two tempos that alternate, row by row"),
    row(set(&.{ .sw_subtune, .sw_tempo }), .{ .char = 'n' }, "NEW SUBTUNE", "one more set of order lists"),
    row(set(&.{.sw_prog}), .enter, "INSERT ROW BELOW", "one more tempo after this one"),
    row(set(&.{.sw_prog}), .insert, "INSERT ROW ABOVE", "one more tempo before this one"),
    row(set(&.{.sw_prog}), .delete, "DELETE ROW", "remove this tempo, the rest moves up"),
    // ---- MIXER
    row(set(&.{ .mx_fader, .mx_out_fader }), .{ .char = 'b' }, "FADER ON / OFF", "off: the strip passes at 0 dB"),
    row(set(&.{ .mx_eq, .mx_out_eq }), .{ .char = 'b' }, "EQ ON / OFF", "all three bands of this strip"),
    row(set(&.{.mx_comp}), .{ .char = 'b' }, "COMPRESSOR ON / OFF", "on the whole mix"),
    row(set(&.{.mx_lim}), .{ .char = 'b' }, "LIMITER ON / OFF", "on the whole mix"),
    row(MX_MUTE, .{ .char = 'm' }, "MUTE / UNMUTE", "this strip"),
    row(MX_MUTE, .{ .char = 's' }, "SOLO ON / OFF", "this strip alone (more than one can be on)"),
    row(set(&.{ .mx_level, .mx_fader, .mx_eq, .mx_out_fader, .mx_out_eq, .mx_comp, .mx_lim }), .{ .char = '0' }, "RESET VALUE", "this row back to its neutral value"),
    // ---- MIXER FX
    row(set(&.{.fx_send}), .enter, "SEND ON / OFF", "0, and back to the amount it had"),
    row(set(&.{.fx_send}), .{ .char = 'a' }, "SAME AMOUNT ON ALL STRIPS", "copy this send's amount to every strip"),
    row(set(&.{ .fx_unit, .fx_ret }), .{ .char = 'b' }, "UNIT ON / OFF", "off: the effect stops and costs nothing"),
    row(set(&.{.fx_ret_meter}), .enter, "METER IN / OUT", "what goes into the unit, or what comes back"),
    row(set(&.{.fx_ret_eq}), .{ .char = 'b' }, "EQ ON / OFF", "all three bands of this return"),
    row(set(&.{.fx_send}).unionWith(FX_RET), .{ .char = 'm' }, "MUTE / UNMUTE", "this strip"),
    row(set(&.{.fx_send}).unionWith(FX_RET), .{ .char = 's' }, "SOLO ON / OFF", "this strip alone (more than one can be on)"),
    row(set(&.{.fx_unit}), .{ .char = 's' }, "ALL RETURNS ALONE", "only what the four units give back"),
    row(set(&.{ .fx_unit, .fx_ret, .fx_ret_eq }), .{ .char = '0' }, "RESET VALUE", "this row back to its default"),
};

/// What an orderlist row may become, out of `seqpick`'s one table: a kind
/// that ends a track on the row that does, any other kind on every row, with
/// its other sentence where it lands above the end.
const KIND_ROWS = blk: {
    var out: [2 * seqpick.ENTRIES.len]Entry = undefined;
    var n: usize = 0;
    for (seqpick.ENTRIES) |e| {
        const o = e.ops orelse continue;
        const p = Press{ .char = e.key[0] };
        if (!seqedit.kindIsTerminal(e.kind)) {
            out[n] = row(SW_BODY, p, o.name, o.desc);
            n += 1;
        }
        out[n] = row(SW_LAST, p, o.name, if (seqedit.kindIsTerminal(e.kind)) o.desc else o.above);
        n += 1;
    }
    const done = out[0..n].*;
    break :blk done;
};

/// Which of `PLACE_ROWS` a place shows right now.
pub const Live = std.StaticBitSet(PLACE_ROWS.len);

/// Does this entry match what has been typed? Case-insensitive
/// substring on the NAME, because that is what people type at a filter
/// box, and an empty filter matches everything.
pub fn matches(e: Entry, filter: []const u8) bool {
    if (filter.len == 0) return true;
    if (filter.len > e.name.len) return false;
    var i: usize = 0;
    while (i + filter.len <= e.name.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(e.name[i .. i + filter.len], filter)) return true;
    }
    return false;
}

pub const State = struct {
    /// Where it stands: null = the grid, else that instrument list ...
    on: ?List = null,
    /// ... and the table or chord of a SID instrument it was opened in.
    part: ?Part = null,
    /// A page whose rows are keys: what the cursor stood on, the rows that
    /// would do something there, and the title that names it.
    place: ?Place = null,
    live: Live = Live.initEmpty(),
    title_buf: [64]u8 = undefined,
    title_len: usize = 0,
    sel: usize = 0,
    scroll: usize = 0,
    filter_buf: [16]u8 = @splat(0),
    filter_len: usize = 0,
    /// Did OPENING the picker make the mark? Then cancelling takes it
    /// away again — a menu that leaves a selection behind after you
    /// backed out of it is a menu that edited your screen. So does a row that
    /// has no use for it (`Block.onMark`).
    marked: bool = false,
    /// The grid: does the block stand on the IT song's columns?
    it_block: bool = true,

    pub fn filter(self: *const State) []const u8 {
        return self.filter_buf[0..self.filter_len];
    }

    pub fn title(self: *const State) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    fn rows(self: *const State) []const Entry {
        if (self.place != null) return &PLACE_ROWS;
        return if (self.on == null) &BLOCK_ROWS else &SLOT_ROWS;
    }

    fn shows(self: *const State, e: *const Entry, i: usize) bool {
        if (self.place != null and !self.live.isSet(i)) return false;
        if (e.it_only and !self.it_block) return false;
        if (self.on) |l| if (!e.on.contains(l) or !e.at.holds(self.part)) return false;
        return matches(e.*, self.filter());
    }

    pub fn count(self: *const State) usize {
        var n: usize = 0;
        for (self.rows(), 0..) |*e, i| n += @intFromBool(self.shows(e, i));
        return n;
    }

    /// The `i`th row that is offered here and survives the filter — the
    /// ONE place the list and the cursor agree on what "row 3" means.
    pub fn nth(self: *const State, i: usize) ?Entry {
        var n: usize = 0;
        for (self.rows(), 0..) |*e, k| {
            if (!self.shows(e, k)) continue;
            if (n == i) return e.*;
            n += 1;
        }
        return null;
    }

    pub fn selected(self: *const State) ?Entry {
        return self.nth(self.sel);
    }

    /// Typing narrows the list, so the cursor has to come back inside
    /// it — landing on the first row, because that is the one the next
    /// letter is most likely aiming at.
    pub fn type_(self: *State, ch: u8) void {
        if (self.filter_len >= self.filter_buf.len) return;
        if (ch < 0x20 or ch >= 0x7f) return;
        self.filter_buf[self.filter_len] = ch;
        self.filter_len += 1;
        self.sel = 0;
        self.scroll = 0;
    }

    pub fn backspace(self: *State) void {
        self.filter_len -|= 1;
        self.sel = 0;
        self.scroll = 0;
    }

    pub fn move(self: *State, vis: usize, delta: isize) void {
        const n = self.count();
        if (n == 0) return;
        const cur: isize = @intCast(self.sel);
        const last: isize = @intCast(n - 1);
        self.sel = @intCast(std.math.clamp(cur + delta, 0, last));
        if (self.sel < self.scroll) self.scroll = self.sel;
        if (vis > 0 and self.sel >= self.scroll + vis) self.scroll = self.sel + 1 - vis;
    }
};

// ------------------------------------------------------------------ tests

const t = std.testing;

test "XII: every op the picker lists is reachable and described" {
    for ([_][]const Entry{ &BLOCK_ROWS, &SLOT_ROWS, &PLACE_ROWS }) |rows| {
        for (rows) |e| {
            try t.expect(e.name.len > 0);
            // the UI-explains-itself rule, as a test: a row with no
            // description teaches nothing, which is the whole point of
            // having a picker rather than a key
            try t.expect(e.desc.len > 8);
        }
    }
    // ... and every grid op has exactly one row (a missing one would be
    // an op with no discovery road at all)
    for (std.enums.values(Block)) |op| {
        var seen: usize = 0;
        for (BLOCK_ROWS) |e| seen += @intFromBool(e.op.block == op);
        try t.expectEqual(@as(usize, 1), seen);
    }
}

test "XXXV.5: every sentence of the grid's list fits its box, and so does its key" {
    const km = kb.default();
    for (&BLOCK_ROWS) |*e| {
        errdefer std.debug.print("{s}: {d} of {d}\n", .{ e.name, e.desc.len, BLOCK_W - 6 });
        try t.expect(e.desc.len <= BLOCK_W - 6);
        try t.expect(e.name.len + e.keyLabel(&km).len + 8 <= BLOCK_W);
    }
}

test "XII: the filter narrows, and the cursor stays inside the list" {
    var st = State{};
    try t.expectEqual(BLOCK_ROWS.len, st.count());

    // typing narrows and resets the cursor to the top
    st.sel = 5;
    st.type_('r');
    st.type_('o');
    st.type_('l');
    try t.expectEqualStrings("rol", st.filter());
    try t.expectEqual(@as(usize, 2), st.count()); // ROLL UP / ROLL DOWN
    try t.expectEqual(@as(usize, 0), st.sel);
    try t.expectEqual(Block.roll_up, st.selected().?.op.block);

    // ... and the cursor cannot walk off the narrowed list
    st.move(8, 5);
    try t.expectEqual(Block.roll_down, st.selected().?.op.block);
    st.move(8, -5);
    try t.expectEqual(Block.roll_up, st.selected().?.op.block);

    // case does not matter, and the match is a SUBSTRING. Since XII.7
    // there are THREE `tra` rows — TRANSLATE PASTE joined the two
    // TRANSPOSEs — and the list order decides which one is under the
    // cursor, which is the whole reason `nth` exists.
    var up = State{};
    up.type_('T');
    up.type_('r');
    up.type_('A');
    try t.expectEqual(@as(usize, 3), up.count());
    try t.expectEqual(Block.translate, up.selected().?.op.block);
    // ... and one more letter still isolates the pair
    up.type_('n');
    up.type_('s');
    up.type_('p');
    try t.expectEqual(@as(usize, 2), up.count());
    try t.expectEqual(Block.semi_up, up.selected().?.op.block);

    // backspace widens it again
    for (0..6) |_| up.backspace();
    try t.expectEqual(BLOCK_ROWS.len, up.count());

    // a filter nothing matches leaves the picker with no selection —
    // and no way to run a verb, which is the correct answer
    var none = State{};
    for ("zzz") |ch| none.type_(ch);
    try t.expectEqual(@as(usize, 0), none.count());
    try t.expectEqual(@as(?Entry, null), none.selected());
}

test "XXXIV.5d: a paste and the grid's light do not act on the mark, every other row of the grid does" {
    for (&BLOCK_ROWS) |*e| {
        const else_where = std.mem.indexOf(u8, e.name, "PASTE") != null or e.op.block == .pulse;
        try t.expectEqual(!else_where, e.op.block.onMark());
    }
}

test "XII: the picker teaches the keys it duplicates" {
    // every op that HAS a chord prints it, and the chord is a real
    // binding in the default layout — a row naming a key that does not
    // exist would be worse than a row naming none
    const km = kb.default();
    var with_keys: usize = 0;
    for ([_][]const Entry{ &BLOCK_ROWS, &SLOT_ROWS }) |rows| {
        for (rows) |*e| {
            if (e.act == null or e.act == .pulse_toggle) continue; // that one has no key of its own
            with_keys += 1;
            try t.expect(e.keyLabel(&km).len > 0);
        }
    }
    try t.expect(with_keys >= 13);
}

/// The rows a list offers, in order.
fn offered(on: List, part: ?Part, out: *[SLOT_ROWS.len]Slot) []const Slot {
    const st = State{ .on = on, .part = part };
    for (0..st.count()) |i| out[i] = st.nth(i).?.op.slot;
    return out[0..st.count()];
}

test "XXXIV.2: which rows each instrument list offers, in the trial's order" {
    var b: [SLOT_ROWS.len]Slot = undefined;
    const sw = [_]Slot{ .copy, .paste, .history, .import, .import_all, .duplicate, .move, .load, .save, .clear, .clear_notes, .sheet, .osc };
    try t.expectEqualSlices(Slot, &sw, offered(.swi, null, &b));
    try t.expectEqualSlices(Slot, &sw, offered(.swm_inst, null, &b));
    try t.expectEqualSlices(Slot, &.{ .copy, .paste, .history, .edit, .import, .duplicate, .move, .load, .save, .clear, .clear_notes, .sheet, .osc }, offered(.sample, null, &b));
    try t.expectEqualSlices(Slot, &.{ .copy, .paste, .history, .new_ins, .import, .duplicate, .move, .clear, .clear_notes, .sheet, .osc }, offered(.instrument, null, &b));
    const synth = [_]Slot{ .copy, .paste, .history, .import, .duplicate, .move, .clear, .clear_notes, .sheet, .osc };
    try t.expectEqualSlices(Slot, &synth, offered(.dust, null, &b));
    try t.expectEqualSlices(Slot, &synth, offered(.dusk, null, &b));

    for (std.enums.values(List)) |l| {
        const st = State{ .on = l };
        // no list offers one verb twice (the split rows are disjoint) ...
        for (0..st.count()) |i| {
            for (i + 1..st.count()) |j|
                try t.expect(st.nth(i).?.op.slot != st.nth(j).?.op.slot);
            // ... and every sentence fits the popup whole
            try t.expect(st.nth(i).?.desc.len <= SLOT_W - 6);
        }
        // the whole list stands in an 80x24 window without scrolling
        try t.expect(st.count() + 5 <= 22);
    }
}

test "XXXIV.3c: in a table its own COPY and PASTE stand first, with the keys" {
    const km = kb.default();
    var b: [SLOT_ROWS.len]Slot = undefined;
    for ([_]List{ .swi, .swm_inst }) |l| for (std.enums.values(Part)) |p| {
        try t.expectEqualSlices(Slot, &.{
            .part_copy, .part_paste, .history, .copy,  .paste,       .import, .import_all, .duplicate,
            .move,      .load,       .save,    .clear, .clear_notes, .sheet,  .osc,
        }, offered(l, p, &b));
        const st = State{ .on = l, .part = p };
        try t.expect(st.count() + 5 <= 22); // whole in an 80x24 window
        for (0..st.count()) |i| try t.expect(st.nth(i).?.desc.len <= SLOT_W - 6);
        // the row says which table, and the key prints beside that one alone
        const word = if (p == .chord) "CHORD" else p.word();
        try t.expect(std.mem.endsWith(u8, st.nth(0).?.name, if (p == .chord) "CHORD" else "TABLE"));
        for (0..2) |i| try t.expect(std.mem.indexOf(u8, st.nth(i).?.name, word) != null);
        try t.expectEqualStrings(km.label(.block_copy), st.nth(0).?.keyLabel(&km));
        try t.expectEqualStrings(km.label(.block_paste), st.nth(1).?.keyLabel(&km));
        for (3..5) |i| {
            try t.expect(std.mem.indexOf(u8, st.nth(i).?.name, "INSTRUMENT") != null);
            try t.expectEqualStrings("", st.nth(i).?.keyLabel(&km));
        }
        // `copy` and `paste` + ENTER stay what the keys do
        var f = st;
        for ("copy") |ch| f.type_(ch);
        try t.expectEqual(Slot.part_copy, f.selected().?.op.slot);
        f = st;
        for ("paste") |ch| f.type_(ch);
        try t.expectEqual(Slot.part_paste, f.selected().?.op.slot);
    };
}

test "XXXIV.2: the filter on each instrument list" {
    for (std.enums.values(List)) |l| {
        const sw = l == .swi or l == .swm_inst;
        // `import` + ENTER is IMPORT... everywhere, IMPORT ALL under it on
        // the SID-Wizard lists alone; `all` names that one directly
        var imp = State{ .on = l };
        for ("import") |ch| imp.type_(ch);
        try t.expectEqual(@as(usize, if (sw) 2 else 1), imp.count());
        try t.expectEqual(Slot.import, imp.selected().?.op.slot);
        var all = State{ .on = l };
        for ("all") |ch| all.type_(ch);
        try t.expectEqual(@as(usize, if (sw) 1 else 0), all.count());
        if (sw) try t.expectEqual(Slot.import_all, all.selected().?.op.slot);
        // CLEAR first, CLEAR + NOTES one DOWN — never the other way round
        var clr = State{ .on = l };
        for ("clear") |ch| clr.type_(ch);
        try t.expectEqual(@as(usize, 2), clr.count());
        try t.expectEqual(Slot.clear, clr.selected().?.op.slot);
        clr.move(12, 1);
        try t.expectEqual(Slot.clear_notes, clr.selected().?.op.slot);
        // XXXIV.3b: `paste` + ENTER stays the paste, `hist` is the list
        var pst = State{ .on = l };
        for ("paste") |ch| pst.type_(ch);
        try t.expectEqual(Slot.paste, pst.selected().?.op.slot);
        var his = State{ .on = l };
        for ("hist") |ch| his.type_(ch);
        try t.expectEqual(@as(usize, 1), his.count());
        try t.expectEqual(Slot.history, his.selected().?.op.slot);
        // nothing of the grid's leaks in, and nothing for the program
        for ([_][]const u8{ "transpose", "bounce", "project", "export" }) |word| {
            var no = State{ .on = l };
            for (word) |ch| no.type_(ch);
            try t.expectEqual(@as(usize, 0), no.count());
        }
    }
}

test "XXXIV.2b: every row of a page prints the key it presses, and its sentence fits" {
    const km = kb.default();
    for (&PLACE_ROWS) |*e| {
        try t.expect(e.in.count() > 0);
        try t.expect(e.desc.len <= PLACE_W - 6);
        const lab = e.keyLabel(&km);
        try t.expect(e.name.len + lab.len + 8 <= PLACE_W);
        switch (e.op.press) {
            .char => |c| try t.expectEqualStrings(&.{c}, lab),
            .play_here => try t.expectEqualStrings(km.label(.play_resume), lab),
            .mute => try t.expectEqualStrings("^M ALT+F9", lab),
            .ctrl => try t.expectEqualStrings("^D", lab),
            .row_again => try t.expectEqualStrings("ALT+INS", lab),
            .dup_voice => try t.expectEqualStrings("ALT+D", lab),
            else => try t.expect(lab.len >= 3),
        }
    }
    // no place offers one key twice, or two rows of one name
    for (std.enums.values(Place)) |p| {
        var any = false;
        for (&PLACE_ROWS, 0..) |*a, i| {
            if (!a.in.contains(p)) continue;
            any = true;
            for (PLACE_ROWS[i + 1 ..]) |b| {
                if (!b.in.contains(p)) continue;
                try t.expect(!std.meta.eql(a.op.press, b.op.press));
                try t.expect(!std.mem.eql(u8, a.name, b.name));
            }
        }
        try t.expect(any);
    }
}

test "XXXIV.2b: the kinds stand in one table, and say so where they land above the end" {
    for (seqpick.ENTRIES) |e| {
        const ends = seqedit.kindIsTerminal(e.kind);
        var body: usize = 0;
        var last: usize = 0;
        for (&PLACE_ROWS) |r| {
            if (r.op.press != .char or r.op.press.char != e.key[0]) continue;
            if (r.in.contains(.sw_phrase)) body += 1;
            if (r.in.contains(.sw_end)) {
                last += 1;
                try t.expectEqual(!ends, std.mem.startsWith(u8, r.desc, "above the end: "));
            }
        }
        // a phrase is typed, so it has no row; an END, a JUMP and a SUBTUNE
        // JUMP only ever go on the row that ends the track
        try t.expectEqual(@as(usize, @intFromBool(e.kind != .pattern and !ends)), body);
        try t.expectEqual(@as(usize, @intFromBool(e.kind != .pattern)), last);
    }
}
