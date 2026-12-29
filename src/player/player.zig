//! The player core — IT tick/row state machine, effects, envelopes, NNA,
//! and the mixer.
//!
//! Runs entirely on the audio thread (or the offline --render loop): no
//! locks, no allocations after init. The UI talks to it through atomics
//! only (`playing`, `reset_request`, `snapshot`).
//!
//! M4 scope: sample-mode + instrument-mode playback. A channel owns a
//! foreground Voice; NNA moves voices into a background pool where their
//! envelopes/fadeout keep running (IT's 256-voice model: 64 fg + 192 bg).
//! Timing structure mirrors schismtracker's csf_process_tick trio
//! (tick_count / row_count / frame_delay) — see internal_docs/RESEARCH-NOTES.md.

const std = @import("std");
const atomic64 = @import("../atomic.zig"); // THE 64-BIT ATOMIC (XXII.a): a u64 the render thread shares is never std.atomic.Value on wasm32
const inplace = @import("../inplace.zig"); // XXIX.B2: the big structs are built through a pointer
const itf = @import("../it/format.zig");
pub const tables = @import("tables.zig"); // pub: the FX TRANSLATE searches them (duet.player.tables)
const swhy = @import("../sid/swhybrid.zig");
const rig = @import("../sid/rig.zig"); // MAX_SIDS — the chip inventory's cap
const dustm = @import("../sid/dust.zig"); // DUST (XIII) — the synth's pure core
const duskm = @import("../sid/dusk.zig"); // DUSK (XIV) — the wavetable synth's pure core
const sdfx = @import("../sid/sdfx.zig"); // the SW-in-IT dialect decoder (XXI.c: an engine fact)
const dsp = @import("../audio/dsp.zig"); // THE ROOM (M17) — the IT-SUM stage lives here
const fxm = @import("../audio/fx.zig"); // THE SEND FX (M32) — the buses a strip feeds
const tapm = @import("../audio/tap.zig"); // XVIII THE SCOPE — the probe ring
const events = @import("../events.zig"); // XXI.d THE EVENT RING + THE MARKERS
const swpl = @import("../sid/swplayer.zig"); // ... its SW hook's shape

const SENTINEL_ROW: u32 = 0xFFFE; // "advance to next order" (schism PROCESS_NEXT_ORDER)
const MAX_VOL: i32 = 64;

/// THE PCM MASTER — the IT voice chain's fixed scale, the one knob that
/// says how loud the sample side is against the world. It was 0.5
/// ("headroom") from the first mixer, which left the whole IT family
/// 7.6 dB under openmpt on IDENTICAL files and 11-14 dB under the synth
/// buses at their defaults — m64 was hand-compensating with +6/+9 dB
/// IT-SUM faders in every project. s105 measured 1.2 as "openmpt
/// parity" on the level probe (full-scale square, MV 48) by comparing
/// PEAKS — and openmpt123's default 8-tap sinc interpolation RINGS on a
/// square's edges, so that peak was its overshoot, not its level. s117
/// read the PLATEAU (and a real 16-bit kick, which has no edges): openmpt
/// plays a centred full-volume voice at exactly `MV/128 x 0.5`, and so
/// do we at 1.0. TRUE PARITY (XIX.c): the square's plateau is 0.1875 =
/// -14.5 dBFS at MV 48 in both players, the three synth buses dropped
/// the same 1.2 to stay aligned, and MV — the whole song's knob since
/// XIX — is where loudness is dialed, not here. Pearson-based oracles
/// are scale-blind, which is why no A/B ever saw any of it; BATTERY's
/// parity row is the one absolute pin, and it compares RMS now.
const PCM_MASTER: f32 = 1.0;
const BG_VOICES: usize = 192;

/// XIX THE SONG LEVEL (s117, m64's ruling: *"let IT's GV/MV apply to
/// the overall sound, including SIDs and synths"*). IT has two level
/// knobs of its own — GLOBAL VOLUME (live: `Vxx` sets it, `Wxx` slides
/// it) and the header's MIXING VOLUME (the mix's headroom; 48 is IT's
/// and our fresh-duet default = -8.5 dB, 128 is unity) — and until
/// XIX only the PCM voice chain read them (`voiceTick`'s `master`), so
/// raising MV pulled the IT side away from the three synth buses s105
/// had aligned to it at MV 48. Now EVERY family takes them: this is the
/// factor the render hook hands the racks, normalized to the defaults
/// the synth gains were tuned at — EXACTLY 1.0 at GV 128 / MV 48 (the
/// divisions are 1.0 to the bit, so every pre-XIX render is
/// byte-identical), x2.667 (+8.5 dB) at MV 128, which is the same +8.5
/// dB a sample gets from the chain's `MV/128`. A session with no IT
/// player (a pure `.swm`, the self-tests) renders at the defaults.
pub const MV_DEFAULT: u8 = 48;
pub const GV_DEFAULT: u8 = 128;
pub fn songLevelOf(global_vol: i32, mix_vol: u8) f32 {
    return (@as(f32, @floatFromInt(std.math.clamp(global_vol, 0, 128))) / @as(f32, GV_DEFAULT)) *
        (@as(f32, @floatFromInt(mix_vol)) / @as(f32, MV_DEFAULT));
}
/// `gv_want`'s "nothing pending" (a GV is 0..128).
pub const NO_GV_WANT: u8 = 255;
/// `loop_req`'s "nothing pending" (XXI.d) — a request is `mode | times << 8`.
pub const LOOP_NONE: u32 = 0xFFFF_FFFF;

// PCM jam encodings
pub const JAM_OFF_ALL: u8 = 0xFF; // note value: release every jam voice
pub const JAM_CUT_PREVIEW: u8 = 0xFE; // note value: fade the preview voices out
/// note value: KILL every jam voice, whatever it is holding (F8, s83).
/// Not a release — a release leaves a one-shot sample ringing to its
/// end and an instrument fading at its OWN rate, which can be forever
/// (`fadeout` 0 never decrements). This is the stop key's answer: a
/// two-tick fade nothing can outlive, and no click.
pub const JAM_KILL_ALL: u8 = 0xFD;
pub const JAM_RAW_SAMPLE: u8 = 0x80; // ins flag: play sample ins&0x7F directly
/// Raw-sample numbers $7E/$7F address the two PREVIEW SLOTS instead of a
/// module sample — the file dialog's audition (SPACE) plays a .wav that
/// is not loaded. Unreachable as real numbers: IT caps samples at 99.
pub const JAM_PREVIEW_BASE: u8 = 0x7E;
pub const N_PREVIEW: usize = 2;

/// How many replaced samples may be ending at once (`Player.replaced`).
const N_PARTED: usize = 8;
const JAM_HOST: u8 = 254; // host_chan marker for jam voices

// ---------------------------------------------------------------- voice

const EnvState = struct {
    /// openmpt's IT position counter (kITEnvelopePositionHandling —
    /// EnvLoops.it): 0 = "no tick processed yet", and THAT TICK APPLIES
    /// NOTHING (full volume, untouched filter — I.3d+'s moog analysis
    /// found every trigger's first tick playing our envelope where the
    /// oracle plays none). Afterwards the value is evaluated at pos-1
    /// and the counter advances AFTER the apply. `enabled` gates the
    /// ADVANCE only: S7x PAUSES the counter while the value keeps
    /// applying (s77.it / S7B_StillAppliesFilter).
    pos: i32 = 0,
    enabled: bool = false,
};

// ---------------------------------------------------------- the IT trace

/// XXVII.b — THE IT TRACE: the note engine's DECISION stream, the trace
/// the SWM player, DUST and DUSK have had for a long time and the IT
/// player — the most scrutinised engine in the tree — never did. One
/// event per line, in the render's own sample clock: a row entered, a
/// cell dispatched, a voice born or glided, the NNA move of the voice it
/// displaced, a duplicate-check hit and its action, a key-off / fade /
/// cut from the note column, the S7x past-note sweep, and every voice
/// that ENDED with the phase it ended in (`end`: between ticks = the
/// sample ran out, at dispatch = a cell or command cut it, in the tick =
/// its fadeout or envelope reached zero). Everything continuous is a
/// function of these plus the file, and the WAV pin covers it — so a
/// moved wav with an identical trace says "the audio side moved", and a
/// moved trace names the cell. `state` is the one per-tick line, and it
/// is emitted ONLY for the channels in `trace_state_mask` (the CLI's
/// `--it-trace-chan`): a voice's frequency, note volume, fadeout,
/// envelope position, flags and the gain it was mixed at, every tick —
/// the view a defect on ONE channel of a real song needs (blue flame's
/// CH01, the first case). Offline only; nothing live installs it.
pub const TraceKind = enum(u8) {
    /// a row entered: a = order, b = pattern, c = row (chan 255)
    row,
    /// a non-empty cell dispatched on tick 0 of its row: note, ins,
    /// a = the volume command (`itf.VolCmd`), b = its byte, c = the
    /// effect letter index, x = the effect byte
    cell,
    /// a voice born: note (as MAPPED), ins, a = sample, b = note vol,
    /// c = the instrument's NNA, x = frequency
    note,
    /// a tone portamento CONTINUED the voice toward `note` (x = target Hz)
    glide,
    /// the displaced foreground voice went to the background: note/ins
    /// are ITS, a = the action (1 continue, 2 off, 3 fade), b = the bg slot
    nna,
    /// a duplicate check HIT the voice in `slot`: a = the DCT kind
    /// (1 note, 2 sample, 3 instrument), b = the DCA action (0 cut, 1 off, 2 fade)
    dct,
    /// `===` on the foreground voice
    off,
    /// `~~~` on the foreground voice
    fade,
    /// `^^^` on the foreground voice
    cut,
    /// S70/S71/S72 swept this channel's background: a = the action, b = voices hit
    past,
    /// a voice stopped: a = the phase (0 between ticks, 1 at dispatch, 2 in
    /// the tick), note/ins are the voice's
    end,
    /// the per-tick line for a traced channel's voice: a = note vol,
    /// b = fadeout >> 10 (0..64), c = flags (1 keyoff, 2 fading, 4 sustain
    /// released, 8 muted), p = the volume envelope's position, x = the
    /// frequency this tick, y = the mixed gain x 1e6
    state,
};

pub const TraceEv = struct {
    kind: TraceKind,
    /// the channel (0-based), or 255 for the song itself
    chan: u8 = 255,
    /// 0 = the foreground voice, 1 + k = background voice k
    slot: u8 = 0,
    note: u8 = 0,
    ins: u8 = 0,
    a: u8 = 0,
    b: u8 = 0,
    c: u8 = 0,
    p: u16 = 0,
    x: i32 = 0,
    y: i32 = 0,
};

/// The sink (offline only). `t` is the absolute sample of the tick.
pub const TraceFn = *const fn (ctx: *anyopaque, t: u64, ev: TraceEv) void;

/// One playing sound: a channel's foreground voice, or a background (NNA)
/// voice whose envelopes/fade keep running after the channel moved on.
const Voice = struct {
    active: bool = false,
    smp: ?*const itf.Sample = null,
    ins: ?*const itf.Instrument = null,
    ins_idx: u8 = 0, // 1-based, for duplicate checks
    note: u8 = 0, // internal 1..120, the MAPPED note that sounds
    /// The note the PATTERN spelled, before the instrument's note map —
    /// what DCT "note" compares (s159, XXVII.b; dct_smp_note_test.it).
    pat_note: u8 = 0,
    nna: u8 = 0, // action if a new note arrives while this voice plays
    host_chan: u8 = 255,
    muted: bool = false,

    pos: u64 = 0, // 32.32 fixed
    /// THE DIRECTION. A ping-pong loop's own state until s147, and
    /// since then also what `S9F` PLAY BACKWARD sets and `S9E` PLAY
    /// FORWARD clears — one flag for both, the way both references
    /// keep it. A new note resets it (`ch.v = .{}` in `noteOn`), a
    /// released sustain loop clears it (`releaseSustain`), and
    /// nothing else touches it.
    reverse: bool = false,
    keyoff: bool = false,
    /// A TAIL (s160, THE DECLICK): a voice that has ENDED as a note —
    /// cut, retriggered, faded or enveloped to nothing — but whose
    /// SOUND is still ramping to zero over the mixer's fall (952 us).
    /// A foreground voice leaves a copy of itself in the background
    /// pool (`spawnTail`); a background voice turns into one in place
    /// (`endVoice`). Nothing reads it as a note — no NNA, no duplicate
    /// check, no `S7x`, no trace — its targets are 0, its waveform
    /// keeps running, and it frees itself when the ramp lands.
    ramp_out: bool = false,
    /// THE RAMP IN FLIGHT (s160, THE DECLICK): samples left before
    /// `cur_*` reaches `tgt_*`, and the per-sample step. Armed ONCE a
    /// tick (`armRamp`), then walked sample by sample in `mixVoice` —
    /// the voice carries it across render calls, so the ramp does not
    /// care where a buffer ends (THE CHUNK LAW).
    ramp_n: u32 = 0,
    step_l: f32 = 0,
    step_r: f32 = 0,
    /// This tick's gain change came from a command that SETS a level
    /// (volume, channel volume, pan, a note) rather than one that
    /// slides it, so it takes the short ramp, never the tick-long one
    /// (openmpt's and Schism's CHN_FASTVOLRAMP). Consumed by `armRamp`.
    fast_ramp: bool = false,
    /// keyoff as the PREVIOUS tick's envelopes saw it — openmpt reads
    /// dwOldFlags for the sustain check (EnvOffLength.it), so a note-off
    /// releases the sustain loop one tick later than the flag flips.
    keyoff_prev: bool = false,
    /// THE SAMPLE'S SUSTAIN LOOP IS RELEASED, and it does not come back
    /// (s149, XXVI.a/5). `activeLoop` used to read `keyoff` for this,
    /// which was the same thing until OLD EFFECTS gave the key back:
    /// `=== 01` on an old-effects file clears the key-off flag, and
    /// schism's fx_key_off has by then REWRITTEN `loop_start`/
    /// `loop_end` to the sample's normal loop — the flags come back,
    /// the loop does not. Only a new note clears this (`ch.v = .{}`).
    sus_off: bool = false,
    fading: bool = false,
    /// F8's kill (s83): fade at a FIXED brisk rate rather than at the
    /// instrument's own, so a voice with `fadeout` 0 — which never
    /// decrements — still dies when the stop key says so.
    killing: bool = false,
    fadeout_vol: i32 = 65536,
    vol: i32 = 64, // note volume 0-64
    sample_gvl: i32 = 64,
    ins_gbv: i32 = 128,
    chan_vol: i32 = 64, // live for fg (mirrored), frozen for bg
    pan: i32 = 32, // live for fg (mirrored), frozen for bg
    /// IT SURROUND — mirrored from the channel like `pan`, and it
    /// OVERRIDES it: the voice sits dead centre with one side's sign
    /// flipped (see `voiceTick`), so no pan position describes it.
    surround: bool = false,
    /// PANBRELLO's offset (`Yxy`, s147 XXV.f), mirrored from the
    /// channel like `pan` and frozen for a background voice. It is on
    /// IT's OWN 0..256 pan scale, not our 0..64 one, because that is
    /// where its arithmetic is exact — see `voiceTick`.
    pan_brello: i32 = 0,
    freq: i32 = 0, // persistent Hz
    out_freq: i32 = 0, // this tick, after modulation

    env_vol: EnvState = .{},
    env_pan: EnvState = .{},
    env_pitch: EnvState = .{},
    /// I.3d — the pitch envelope in its FILTER role (the instrument's
    /// filter flag picks exactly one role, so the two states never
    /// both advance; same carry, same S7B/S7C gate).
    env_filt: EnvState = .{},

    /// s32 — SAMPLE AUTO-VIBRATO state (ITTECH's AX register: the low
    /// byte is the phase, the high byte the swept-in depth). A fresh
    /// trigger zeroes both (`ch.v = .{}`), a toneporta glide keeps
    /// them, and a background move carries them — openmpt clones its
    /// whole ModChannel for NNA the same way.
    autovib_pos: u8 = 0,
    autovib_depth: i32 = 0,
    /// This tick's computed volume (14-bit: note volume x envelope x
    /// fadeout) and final pan, for the MIDI macro letters `u`/`y`
    /// (s164) — the channel keeps the foreground voice's.
    calc_vol: i32 = 0,
    calc_pan: i32 = 32,

    /// I.3d — the IT per-voice resonant lowpass (schism-verified).
    /// cutoff/resonance are copied from the CHANNEL at trigger (an
    /// NNA tail keeps filtering on its own); coefficients recompute
    /// at tick boundaries only (voiceFilterSetup), never per sample.
    cutoff: u8 = 127,
    resonance: u8 = 0,
    flt_on: bool = false,
    flt_a0: f32 = 0,
    flt_b0: f32 = 0,
    flt_b1: f32 = 0,
    /// [lane][delay] — lane 1 only runs for stereo samples.
    flt_y: [2][2]f32 = .{ .{ 0, 0 }, .{ 0, 0 } },

    /// I.2e — drawn ONCE at trigger, frozen for the note (schism: not
    /// redrawn on porta). `swing_vol` offsets the COMBINED sample x
    /// instrument global-volume term in its own 0..64 units
    /// (floor(d * RV% * iv), IT's shape); `swing_pan` is pitch-pan
    /// separation + random pan on the 0..64 pan scale. Both stay 0 for
    /// instruments that use neither — and the gain path BRANCHES on
    /// that, so a no-swing render is bit-identical to pre-I.2e.
    swing_vol: i32 = 0,
    swing_pan: i32 = 0,
    /// Trigger-order stamp (0 = never stamped): the envelope dot
    /// follows the NEWEST voice of the watched instrument.
    serial: u32 = 0,

    // per-tick computed gains (declick ramp targets)
    /// M39's audition (s104): the preview buffer is an already-MIXED
    /// render — the voice gain chain (vol/env/GV/MV/pan) must not
    /// scale it a second time. Only jamNoteOn ever sets this, and only
    /// for a preview slot the UI marked unity.
    unity: bool = false,
    tgt_l: f32 = 0,
    tgt_r: f32 = 0,
    cur_l: f32 = 0,
    cur_r: f32 = 0,
    /// Loudest |sample| this voice READ since the last VU publish (the
    /// gain product alone says nothing about a decaying one-shot — see
    /// the VU block in updateVoices).
    src_peak: f32 = 0,

    /// STOP THIS VOICE, AND ZERO ITS RAMP (s147, XXV.k — FINDINGS F23).
    /// A voice that stops here stops being mixed at once, so its gains
    /// are zeroed with it: the next voice on the channel must never
    /// ramp from a level nothing is emitting. Since s160 (THE DECLICK)
    /// the roads that end a SOUNDING note — a cut, a retrigger, a DCA
    /// or NNA cut, a fade or an envelope that reached zero — go through
    /// `Player.endVoice`/`cutVoice` first, which leave a TAIL ramping
    /// out behind it; what still stops dead here is a sample that RAN
    /// OUT (the four roads in `advance`), a voice already at zero gain,
    /// and a note that never sounded.
    inline fn silence(v: *Voice) void {
        v.active = false;
        v.cur_l = 0;
        v.cur_r = 0;
        v.ramp_n = 0;
        v.ramp_out = false;
    }

    /// Is anything still coming out of this voice?
    inline fn sounding(v: *const Voice) bool {
        return v.active and (v.cur_l != 0 or v.cur_r != 0);
    }
};

// -------------------------------------------------------------- channel

const Channel = struct {
    // persistent channel config
    chan_vol: i32 = 64, // Mxx, 0-64
    pan: i32 = 32, // 0-64
    /// IT SURROUND (s147): header pan 100 (ITTECH "100 = Surround
    /// sound") or S91 (IT.TXT "Set surround sound!"). It is NOT a pan
    /// position — `pan` stays centred under it and every command that
    /// SETS a pan clears it, which is IT.TXT's own rule for S91:
    /// "issuing either Xxx or S8x will cause the surround sound to be
    /// reset". Both reference players clear it on the volume-column
    /// pan and Pxx as well.
    surround: bool = false,
    /// THE DEFAULT PAN IS THE NOTE'S, NOT THE CHANNEL'S (s147, XXV.i).
    /// A sample's `DfP` (bit 7 SET = use) or an instrument's (bit 7
    /// CLEAR = use) pans THAT NOTE; the channel's own pan — the
    /// header's, or whatever `Xxx`/`S8x`/`S91`/`Pxy`/the volume
    /// column last set — is parked here and comes back on the next
    /// NEW NOTE. ITTECH.TXT says only "Default Pan ... Bit 7 ON to
    /// USE" and is silent on how long it lasts, so this was MEASURED:
    /// openmpt plays block 2 of the XXV.i probe surround again after
    /// a centred default-pan note, and schism carries the same rule
    /// under the quirk it calls IT_DO_NOT_OVERRIDE_CHANNEL_PAN (a
    /// saved pan with a surround bit, restored on a note). Latching
    /// the default pan into the channel instead cost `majestic.it`
    /// its two surround lead channels from 1:08 on.
    saved_pan: ?struct { pan: i32, surround: bool } = null,
    muted: bool = false,

    /// I.3d — the channel's persistent filter state: Zxx edits it,
    /// an instrument NUMBER re-seeds it from IFC/IFR, a bare note
    /// keeps it (schism: no instrument_change, no re-seed), and every
    /// trigger copies it into the voice.
    cutoff: u8 = 127,
    resonance: u8 = 0,
    /// SFx — which parameterized macro Zxx (param < $80) sends; the
    /// strings are the module's (`Module.midiMacro`, s164).
    active_macro: u8 = 0,
    /// THE MACRO LETTER `u` (s164, XXVII.e): the foreground voice's
    /// computed volume on the last tick it SOUNDED — 14-bit (note
    /// volume with tremolo x envelope x fadeout) x global x channel x
    /// instrument volume, all as they stood on that tick, on openmpt's
    /// 2^26 scale — and its final pan (0..64) for `y`. A voice that
    /// ends leaves it where it was: fltmacro.it's `u` right after a
    /// `^^^` reads the cut note's level WITH ITS OLD INSTRUMENT'S
    /// VOLUME (0x40 on the oracle, measured by pinning SF1 to fixed
    /// values; 0x01 or 0x7F would each be 6 dB off it), and a channel
    /// that never played reads 0, which the letter sends as 1.
    calc_u: i64 = 0,
    calc_pan: i32 = 32,
    /// A note TRIGGERED on this channel on this tick — not a glide
    /// (openmpt's `triggerNote`; cleared at every tick's start). A
    /// cutoff of 7F with no resonance set beside it switches the filter
    /// OFF; anywhere else it leaves the running filter alone (s164,
    /// filter-reset.it: "When a Z7F command is found next to a note and
    /// no portamento is applied, it disables the filter, however in
    /// other cases this should not happen").
    trigger_note: bool = false,

    v: Voice = .{}, // foreground voice
    pending_smp: u8 = 0, // 1-based instrument/sample number for next trigger
    target_freq: i32 = 0, // tone portamento goal (fg voice)
    nna_override: u8 = 255, // S73-S76 (255 = none)
    /// An instrument number fell in an empty note-map slot (the guard in
    /// processRowEffects ate its cell): the instrument-less notes after
    /// it play at `ins_vol`, the instrument volume the channel was LAST
    /// given, until an instrument number finds a sample (s159, XXVII.b).
    hole_ins: bool = false,
    /// That volume: the sample's global volume and the instrument's, as
    /// the last note that NAMED an instrument set them. A fresh channel
    /// has none.
    ins_vol_smp: i32 = 0,
    ins_vol_ins: i32 = 0,
    /// The channel's last-note memory is a NOTE (not cut/off/fade). It
    /// starts TRUE with `last_note` at C-0 (s159, XXVII.b): IT seeds the
    /// memory with C-0, so a fresh channel's lone instrument number
    /// plays C-0 (openmpt's InitialNoteMemory.it).
    note_ok: bool = true,
    /// THE CHANNEL'S LAST NOTE, as the PATTERN spelled it (s148,
    /// XXVI.b) — not `v.note`, which is the note-map's translation and
    /// belongs to the voice. It exists for one reader: the empty-map
    /// guard in `processRowEffects`, which asks "and if this cell has
    /// no note of its own, which slot does the instrument number land
    /// in?". A fresh channel remembers **C-0**, not silence, which is
    /// what makes a bare instrument number on row 0 of a song land in
    /// slot 1 (openmpt's `InitialNoteMemory.it` states the rule;
    /// schismtracker seeds a voice `note = new_note = 1`).
    last_note: u8 = 1,

    // channel-level modulation of the fg voice
    mod_vol: i32 = 64, // after tremolo/tremor, before envelopes

    // row latch
    cell: itf.Cell = .{},
    note_delay: u8 = 0, // SDx pending (ticks)
    toneporta: bool = false, // this row uses G / vol-col g

    // effect memories (shared families, per IT)
    mem_vol_slide: u8 = 0, // Dxy, K, L
    mem_vc_vol: u8 = 0, // vol column a/b/c/d — own memory (VolColMemory.it)
    mem_porta: u8 = 0, // Exx/Fxx and vol-col e/f (IT's pitch-slide memory)
    mem_g: u8 = 0, // Gxx / vol-col g / Lxx (the glide's), linked below
    mem_vib_speed: u8 = 0,
    mem_vib_depth: u8 = 0,
    mem_offset: u8 = 0, // Oxx
    high_offset: u32 = 0, // SAx << 16
    mem_retrig: u8 = 0, // Qxy
    mem_tremor: u8 = 0, // Ixy, each nibble the ticks a phase lasts MINUS ONE
    mem_arp: u8 = 0, // Jxy
    mem_s: u8 = 0, // Sxx
    mem_chanvol_slide: u8 = 0, // Nxy
    mem_pan_slide: u8 = 0, // Pxy
    mem_gvol_slide: u8 = 0, // Wxy
    mem_tempo: u8 = 0, // Txx

    // modulation state
    vib_pos: u8 = 0,
    vib_waveform: u8 = 0, // S3x: 0 sine, 1 ramp down, 2 square, 3 random
    trem_pos: u8 = 0,
    trem_waveform: u8 = 0, // S4x
    mem_trem: u8 = 0, // Rxy
    /// PANBRELLO (`Yxy` + `S5x`, s147 XXV.f — IT.TXT's own word, "the
    /// vibrato/tremelo equivalent of panning"). `pan_pos` walks the
    /// 256-entry table by `mem_pan_speed` a tick (a QUARTER of what
    /// vibrato walks: ITTECH's "a table 4 times larger"); `pan_brello`
    /// is the resulting offset on IT's 0..256 pan scale and is HELD
    /// while no `Yxy` is on the row — measured, and cleared only by a
    /// note or by a command that SETS a pan. `pan_rnd_*` serve the
    /// random waveform, whose speed nibble ITTECH calls a DELAY.
    pan_pos: u8 = 0,
    pan_waveform: u8 = 0, // S5x: 0 sine, 1 ramp down, 2 square, 3 random
    mem_pan_speed: u8 = 0, // Yxy's x
    mem_pan_depth: u8 = 0, // Yxy's y
    pan_brello: i32 = 0, // the HELD offset, 0..256 scale
    pan_rnd_val: i32 = 0, // the drawn random value, -64..63
    pan_rnd_count: u8 = 0, // ticks left before the next draw
    // THE TREMOR'S PHASE (s165, XXVII.f): ON or OFF, and the ticks left
    // in it after this one. `tremor_run` is false until the channel's
    // first `I` row, whose tick 0 then opens an ON phase.
    tremor_run: bool = false,
    // S1x GLISSANDO (s165, XXVII.f): `glissando` is the channel's switch;
    // `porta_on` says a tone portamento has run since the last note —
    // openmpt's CHN_PORTAMENTO, which only a new note clears.
    glissando: bool = false,
    porta_on: bool = false,
    tremor_on: bool = false,
    tremor_left: u8 = 0,
    retrig_count: u8 = 0,
    rng: u32 = 0x2F6E2B1, // for the random waveform

    // pattern loop (per channel, like IT). NEVER reset by pattern
    // transitions, breaks or jumps — IT carries both across the whole
    // song (openmpt kITPatternLoopBreak + LoopStartAfterPatternEnd;
    // sbx-priority.it needs the carry to play its five passes). Only
    // restart()/seek clears them.
    patloop_row: u32 = 0,
    patloop_count: u8 = 0,
};

/// Render-mode song-end oracle (I.3d+): openmpt's RowVisitor law. An
/// arrival is (order, row) PLUS the hash of every in-flight per-channel
/// SBx count — a pattern loop legally revisits its rows with a different
/// count each pass, so the count vector is part of "have we been here";
/// a repeat means the song loops, and the render ends there. While a map
/// is wired, list-end and `---` WRAP to order 0 (IT loops; "the end" is
/// only ever a repeated position — sbx-priority.it plays 31.5 s of
/// passes before its counts cycle). Fixed storage, no allocation; wired
/// by the offline render paths only. Live playback and F3 never look.
pub const VisitedMap = struct {
    /// (order,row,counts) triples; FULL = END: a new arrival the table
    /// has no slot for reads as a repeat, so the song ends at the row
    /// where it filled. 16,384 unless the build chooses (`src/options.zig`
    /// `song_end_table_len`, XXIX.B5); the most any of 185 real songs
    /// fills is 2,560. The two bitmaps are the format's own bound (256
    /// orders x 256 rows) and keep their size.
    const TABLE_LEN: usize = @import("../options.zig").song_end_table_len;

    /// bit per (order<<8 | row): the row was reached at least once
    visited: [8192]u8 = @splat(0),
    /// bit per position: count-state entries exist for it in the table
    has_states: [8192]u8 = @splat(0),
    /// open-addressed key set; 0 = empty slot
    table: [TABLE_LEN]u64 = @splat(0),

    /// Empty the map IN PLACE (XXIX.B2): three `@memset`s through the
    /// pointer, never a 147 KB constant copied over it — the restart
    /// that calls this runs inside the render.
    pub fn reset(self: *VisitedMap) void {
        inplace.init(self, .{});
    }

    /// THE AVALANCHE (s154, C5b). The map is a hash SET — an entry is
    /// the 64-bit key and nothing else — so two different arrivals that
    /// share a key are one arrival, and the second one ends the song.
    /// FNV-1a is a BYTE-at-a-time hash; both hashes below absorb a whole
    /// word per step, which is one multiply of diffusion, and multiplying
    /// by an odd constant is a bijection — so `key` reduces to
    /// `((FNV ^ pos)*P ^ sh) * P` and two arrivals collide exactly when
    /// `(FNV ^ pos1)*P ^ sh1 == (FNV ^ pos2)*P ^ sh2`. **`pos` and the
    /// loop count enter through the SAME multiplier**, so a step of +d in
    /// the row and a step of -d in the count move the two sides by ±d*P
    /// and cancel under XOR whenever the carries allow — and a row index
    /// walking UP while a repeat count walks DOWN is *precisely* a pattern
    /// loop. Measured over one order's 256 rows x 65 counts: **3.9 % of
    /// keys collided.** splitmix64's finalizer on each hash takes that to
    /// 0 of 66,560 (and 0 of 55,488 with two counts in flight); a 64-bit
    /// hash that really avalanches collides over a 16,384-entry table with
    /// probability ~7e-12.
    fn avalanche(x: u64) u64 {
        var z = x;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    /// FNV-1a over the nonzero (channel, count) pairs, ascending
    /// channel order, avalanched — openmpt RowVisitor::LoopState. 0 = no
    /// loop in flight, and a real state never lands on it: the finalizer
    /// is a bijection, so only `h == 0` maps to 0, and the FNV steps
    /// reaching exactly 0 is a 2^-64 event.
    fn stateHash(channels: []const Channel) u64 {
        var h: u64 = 0xcbf29ce484222325;
        var any = false;
        for (channels, 0..) |*ch, i| {
            if (ch.patloop_count != 0) {
                h = (h ^ i) *% 0x100000001b3;
                h = (h ^ ch.patloop_count) *% 0x100000001b3;
                any = true;
            }
        }
        return if (any) avalanche(h) else 0;
    }

    fn key(pos: u32, sh: u64) u64 {
        var h: u64 = 0xcbf29ce484222325;
        h = (h ^ pos) *% 0x100000001b3;
        h = (h ^ sh) *% 0x100000001b3;
        h = avalanche(h);
        return if (h == 0) 1 else h;
    }

    const Probe = struct { idx: usize, hit: bool };

    fn find(self: *const VisitedMap, k: u64) Probe {
        var idx: usize = @intCast(k & (TABLE_LEN - 1));
        var probes: usize = 0;
        while (probes < TABLE_LEN) : (probes += 1) {
            const v = self.table[idx];
            if (v == k) return .{ .idx = idx, .hit = true };
            if (v == 0) return .{ .idx = idx, .hit = false };
            idx = (idx + 1) & (TABLE_LEN - 1);
        }
        return .{ .idx = 0, .hit = false }; // full; insert() reports it
    }

    /// false = table full (pathological module; the caller ends the song
    /// — ending beats spinning, openmpt caps complexity the same way)
    fn insert(self: *VisitedMap, k: u64) bool {
        const f = self.find(k);
        if (f.hit) return true;
        if (self.table[f.idx] != 0) return false;
        self.table[f.idx] = k;
        return true;
    }

    /// Pure lookahead twin of visit(): would arriving here end the
    /// song? No inserts, no bit flips — the transport's two-tick SID
    /// lookahead must not announce a row the map is about to kill
    /// (stage-A register writes for a phantom row would land).
    /// It answers for a FULL table too (XXIX.B5, review 1 — the table's
    /// size is a build choice now, so FULL = END is a law): every key
    /// `visit` would insert must find a free slot, or `visit` reads the
    /// arrival as a repeat. A row gaining its first state after a plain
    /// visit inserts TWO keys, `key(pos, 0)` then `key(pos, sh)`, so the
    /// second needs a free slot besides the one the first takes.
    pub fn wouldEnd(self: *const VisitedMap, order: u32, row: u32, channels: []const Channel) bool {
        const pos: u32 = ((order & 255) << 8) | (row & 255);
        const byte = pos >> 3;
        const bit: u3 = @intCast(pos & 7);
        const was_visited = (self.visited[byte] >> bit) & 1 != 0;
        const had_states = (self.has_states[byte] >> bit) & 1 != 0;
        const sh = stateHash(channels);
        // no state now and none recorded: a plain repeat ends, a first
        // plain visit records nothing
        if (!had_states and sh == 0) return was_visited;
        const ks = key(pos, sh);
        const ps = self.find(ks);
        if (had_states and ps.hit) return true;
        if (!had_states and was_visited) {
            const k0 = key(pos, 0);
            const p0 = self.find(k0);
            if (!p0.hit) {
                if (self.table[p0.idx] != 0) return true; // full: key(pos, 0) refused
                // key(pos, 0) takes p0.idx; key(pos, sh) needs another slot
                return !ps.hit and ks != k0 and !self.freeBesides(p0.idx);
            }
        }
        return !ps.hit and self.table[ps.idx] != 0; // full: key(pos, sh) refused
    }

    /// Is there an empty slot other than `skip`? (wouldEnd's two-key
    /// case: a scan that stops at the first one, so it is long only when
    /// the table is nearly full.)
    fn freeBesides(self: *const VisitedMap, skip: usize) bool {
        var idx = (skip + 1) & (TABLE_LEN - 1);
        while (idx != skip) : (idx = (idx + 1) & (TABLE_LEN - 1)) {
            if (self.table[idx] == 0) return true;
        }
        return false;
    }

    /// True = this exact (order, row, loop-state) was reached before:
    /// the song is looping. Mirrors openmpt RowVisitor::Visit — a row
    /// gaining its first state entry also records its earlier plain
    /// visit as the empty state.
    pub fn visit(self: *VisitedMap, order: u32, row: u32, channels: []const Channel) bool {
        const pos: u32 = ((order & 255) << 8) | (row & 255);
        const byte = pos >> 3;
        const bit: u3 = @intCast(pos & 7);
        const was_visited = (self.visited[byte] >> bit) & 1 != 0;
        const had_states = (self.has_states[byte] >> bit) & 1 != 0;
        const sh = stateHash(channels);
        if (!had_states and sh == 0 and was_visited) return true;
        if (had_states and self.find(key(pos, sh)).hit) return true;
        if (had_states or sh != 0) {
            if (!had_states and was_visited) {
                if (!self.insert(key(pos, 0))) return true;
            }
            if (!self.insert(key(pos, sh))) return true;
            self.has_states[byte] |= @as(u8, 1) << bit;
        }
        self.visited[byte] |= @as(u8, 1) << bit;
        return false;
    }
};

// --------------------------------------------------------------- player

/// M39 THE BLOCK BOUNCE: the scoped render's row strip + its end law.
/// `expect` walks first..last; a row entry that is not the expected
/// next row of `pat` (a wrap, a Bxx/Cxx departure — anything) ends the
/// strip at that exact tick and stamps `limit_hit` in the
/// `frames_done` clock. `tail_frames == 0` is CUT: the render ends on
/// the stamp. `> 0` is RING: one `===` sweep across every column
/// family (IT key-off, the hybrid's SW release road, DUST/DUSK
/// noteOff), then the row machine freezes while ticks keep breathing —
/// envelopes release, tables scan, the room rings — for exactly that
/// many frames (`Player.startTail`).
pub const RowLimit = struct {
    pat: u32,
    last: u32,
    expect: u32,
    tail_frames: u64 = 0,
    limit_hit: ?u64 = null,
};

/// "no envelope position" in `env_pos_pub` — see THE ENVELOPE DOT.
pub const ENV_POS_NONE: u32 = 0xFFFF_FFFF;

pub const Player = struct {
    mod: *const itf.Module,
    rate: u32,
    loop_song: bool = true,

    // control plane (UI thread writes, audio thread reads)
    playing: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    reset_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    ended_atomic: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// F6 pattern play (`play_pattern`): `(pattern+1) | row << 16` to
    /// (re)start looping that pattern from `row` (XXI.d packs the row;
    /// the tracker's F6 still asks for 0); consumed at the top of
    /// render. 0 = no request.
    pattern_request: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// PLAY FROM HERE (the song screen's F7, the host's `playFrom`):
    /// `(order+1) | row << 16` to restart the transport at that ORDER
    /// position, landing on `row` (XXI.d — `incrementOrder` lands on
    /// `break_row`, which used to be 0 here). Same shape and the same
    /// consumption point as pattern_request — the difference is that
    /// the order walk stays live, so the song carries on into the next
    /// section instead of looping one pattern.
    order_request: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// What goes with an `order_request` (written before it): the speed, tempo and global volume
    /// the song has there, `Place.pack`. 0 = as the module begins.
    place_state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// THE LOOP LAW, LIVE (XXI.d `Engine.setLoop`): `LOOP_NONE` =
    /// nothing pending, else `mode | times << 8` — mode 0 = forever
    /// (the list end wraps, the map is bypassed: the tracker's law),
    /// 1 = once (the VisitedMap ends the song — a render's law), with
    /// `times` extra passes granted before the map's verdict counts
    /// (libopenmpt's repeat count). Taken at the render head like
    /// `gv_want`; `restart` re-arms the pass count from `loop_times`.
    loop_req: std.atomic.Value(u32) = std.atomic.Value(u32).init(LOOP_NONE),
    /// ... and the configured extra passes (kept across restart) and
    /// the passes still granted this play (audio thread; reset by
    /// restart to `loop_times`).
    loop_times: u32 = 0,
    loops_left: u32 = 0,
    /// The tick inside the row the last render ended on — `position()`'s
    /// `tick` beside the snapshot word (XXI.d; the word had no room).
    tick_pub: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// THE CHANNEL SETUP GENERATION. `chan_pan`/`chan_vol` are read out
    /// of the module ONCE, in init — so without this an edit on the song
    /// screen would be silent until the next restart, and a pan slider
    /// that moves nothing is a lie. The UI bumps this after writing the
    /// module; render re-reads the whole channel setup when it changes.
    /// Live Mxx/Sxx state is deliberately clobbered: "the module's
    /// channel setup changed" is exactly what the user just said.
    chan_setup_gen: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// XIX: the PROJECT page's GLOBAL VOL edit, LIVE. The header byte
    /// it also writes is only read at restart, and a knob that waits
    /// for F5 is a lie (the song-screen pan's own lesson). 0..128 =
    /// take it at the next render head; NO_GV_WANT = nothing pending.
    gv_want: std.atomic.Value(u8) = std.atomic.Value(u8).init(NO_GV_WANT),
    /// PCM jam (UI -> audio SPSC ring): the piano keys play IT
    /// instruments/samples on background voices — while the song runs
    /// (jam along) AND while stopped (the idle path ticks/mixes them).
    jam_ring: [32]u64 = @splat(0),
    jam_head: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    jam_tail: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    jam_tick_left: u32 = 0, // idle-path tick clock (transport untouched)
    /// AUDITION slots (file-dialog preview): two Sample headers the UI
    /// fills with an unloaded .wav, played through the jam path like any
    /// other sample. `preview_busy` is the handshake that makes the
    /// UI-owned PCM safe to free: bit i is set while any voice still
    /// points at slot i, published after every render. The UI writes a
    /// slot only when its bit is clear AND it is not the slot it used
    /// last (a queued note-on has not reached a voice yet).
    preview_smp: [N_PREVIEW]itf.Sample = @splat(.{}),
    /// Play slot i at UNITY (M39's bounce audition): the UI writes it
    /// with the same safety as preview_smp itself — only while the
    /// slot is provably unreferenced. The dialogs leave it false
    /// ("what pressing 'z' would play"); the bounce sets it, because
    /// its buffer is a finished mix.
    preview_unity: [N_PREVIEW]bool = @splat(false),
    /// What stood in a P## when another sound came into it, for the
    /// milliseconds its notes need to end (`replaced`).
    parted: [N_PARTED]itf.Sample = @splat(.{}),
    preview_busy: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// I.2e randomness (RV/RP swings): xorshift32 with a FIXED seed,
    /// audio-thread only, reset by restart() (via init's defaults) — so
    /// the same song renders the same bytes every time, which is what
    /// keeps the corpus pins and the byte-A/B habit meaningful. "Random"
    /// here means uncorrelated between triggers, not between runs.
    rng: u32 = 0xD0E7A11E,
    /// THE ENVELOPE DOT (I.2e stretch). The UI names a 1-based I## to
    /// watch (0 = none); the NEWEST voice of that instrument publishes
    /// its three envelope positions after every tick. ENV_POS_NONE =
    /// no dot (env off, voice dead, or nothing triggered yet). The UI
    /// clears the pubs itself when the watched instrument changes —
    /// the old voice stops publishing (ins gate) but its last value
    /// would otherwise stick.
    watch_ins: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    env_pos_pub: [3]std.atomic.Value(u32) = @splat(std.atomic.Value(u32).init(ENV_POS_NONE)),
    voice_serial: u32 = 0, // audio-thread only: trigger order
    watch_serial: u32 = 0, // newest serial whose ins matched watch_ins
    /// tempo<<56 | speed<<48 | order<<32 | pattern<<16 | row — written
    /// by the audio thread for the UI (speed/tempo are the LIVE clock,
    /// so the header shows Axx/Txx breathing — session 12)
    snapshot: atomic64.Value(u64) = atomic64.Value(u64).init(0),

    /// The generation this player has already loaded (audio thread's).
    chan_setup_seen: u32 = 0,

    /// GLANCE suppression (M17): solo exclusions + strip mutes for the
    /// PCM channels, composed by the UI (publishMixMasks) and OR'd over
    /// the saved mutes at loadChannelSetup — bump `chan_setup_gen`
    /// after storing. Bit i = channel i suppressed. Never saved, never
    /// dirties; SD channels' suppression goes to the ENGINE's gate
    /// mask instead (the register funnel covers every drive source).
    glance_mute: atomic64.Value(u64) = atomic64.Value(u64).init(0),

    /// THE ROOM (M17): the mixer's UI-owned knobs, read by generation
    /// exactly like the channel setup above. null = no mixer wired
    /// (unit tests, standalone paths) = a virgin room = the pre-mixer
    /// code paths, byte for byte. Wire BEFORE the device runs (the
    /// active_player rule) — the audio thread only reads through it.
    room: ?*const dsp.Room = null,
    room_gen: ?*const std.atomic.Value(u32) = null,
    room_seen: u32 = std.math.maxInt(u32),
    /// Audio-side copy of the IT-SUM stage (`loadRoom`). While `sum_on`
    /// the PCM side sums in `sum_buf`, the fader rides it, and the
    /// result adds into the bus; while off, voices add straight into
    /// the bus — the old code, untouched (bypass = the old path).
    sum_on: bool = false,
    sum_tgt: f32 = 1.0,
    sum_ramp: dsp.GainRamp = .{},
    /// The IT-SUM strip's EQ (I.3c) — runs on `sum_buf` BEFORE the
    /// fader (M17's signal path). Either stage active routes the PCM
    /// side through the sum buffer; both off = the old direct adds.
    sum_eq: dsp.Eq3 = .{},
    /// Per-channel EQs (I.3c) + the ANY flag the mix loop checks
    /// first. An EQ'd channel mixes into `eq_scratch` (its own voices
    /// plus its host_chan background voices — the VU's fold), runs its
    /// biquads in place, and adds the scratch at the channel's
    /// position in the walk (M17 § buffers: ONE shared scratch, strips
    /// render sequentially).
    chan_eqs: [64]dsp.Eq3 = @splat(.{}),
    any_chan_eq: bool = false,
    /// The IT-SUM strip's meter: peak |sample| of the last PCM span,
    /// post-fader (the strip you hear), f32 bits. Scanned where the
    /// buffer holds ONLY this span's PCM — exact, pure reads, bytes
    /// never move (M17 § meters). UI decays.
    sum_peak_pub: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    sum_buf: [dsp.SPAN_FRAMES * 2]f32 = undefined,
    eq_scratch: [dsp.SPAN_FRAMES * 2]f32 = undefined,
    /// THE SEND FX (M32): the rack whose buses this player's strips
    /// feed. null = no rack = no taps = the pre-FX code path, byte for
    /// byte. Wired beside the room, before the device runs.
    fx: ?*fxm.FxRack = null,
    /// THE AUTOMATION LAYER (M33): the sends this transport wrote from
    /// the grid, over the room's own amounts. Wired beside the room and
    /// the rack; null = no automation = M32's code exactly. The player
    /// is its only WRITER (row time, audio thread).
    auto: ?*fxm.Auto = null,
    /// XVIII THE SCOPE's probe — the Engine's own instance since XXI.a
    /// (no process globals). Wired beside the room, before the device
    /// runs, and carried across `restart`. null = no scope = nothing
    /// pushes; armed off = one relaxed load per span and nothing more.
    probe: ?*tapm.Probe = null,
    /// XXI.d THE EVENT RING (DESIGN-LIBDUET § 5.3) — the Engine's, one
    /// per graph; null = no host listens (a player built without a
    /// graph). Written at every dispatch this transport makes, stamped
    /// `clock_base + tick_frame` — the tick's own output frame, BEFORE
    /// the tick's slice is mixed (DUSK's `trace_pos` reasoning). On
    /// `restart`'s keep-list, like the probe.
    events: ?*events.Ring = null,
    /// The Engine's output clock at the head of the buffer this render
    /// call was handed (the Engine sets it before each call)...
    clock_base: u64 = 0,
    /// ... and the offset of the tick being processed inside it (the
    /// frame loop sets it before every tick and every SWM sub-call).
    tick_frame: usize = 0,
    /// The last order an `.order` event was emitted for (maxInt = none
    /// yet — a fresh transport's first row emits one).
    ev_order: u32 = std.math.maxInt(u32),
    /// THE MARKERS (§ 5.3): the Song's table, read LIVE through the
    /// count (the chord table's contract); scanned once per row entry.
    markers: ?*const [events.MAX_MARKERS]events.Marker = null,
    n_markers: ?*const std.atomic.Value(u16) = null,
    /// Audio-side copies of the send AMOUNTS as gains, zeroed wherever
    /// the unit is bypassed (`loadRoom`) — so the mix loop asks "does
    /// this channel feed anything" and never "is the delay armed".
    chan_send_g: [64][fxm.N_UNITS]f32 = @splat(@splat(0)),
    sum_send_g: [fxm.N_UNITS]f32 = @splat(0),
    any_chan_send: bool = false,
    any_sum_send: bool = false,

    // song clock
    speed: u32 = 6,
    tempo: u32 = 125,
    tick_count: u32 = 1,
    row_count: i32 = 0, // SEx pattern-delay repeats remaining
    frame_delay: u32 = 0, // S6x extra ticks on this row
    ticks_since_row: u32 = 0,
    samples_until_tick: u32 = 0,
    /// the global volume the last tick's ramps were armed at (s160):
    /// a change arms every voice's short ramp (`armRamps`)
    ramp_gv: i32 = 128,

    // song position
    process_order: i32 = -1,
    process_row: u32 = SENTINEL_ROW,
    break_row: u32 = 0,
    /// F3 pattern mode: the row walk wraps inside cur_pattern (jumps
    /// land on their target row there), the order list never advances.
    /// Cleared by restart() — F1 returns to normal song playback.
    loop_pattern: bool = false,
    /// M39 THE BLOCK BOUNCE: the row strip a scoped offline render may
    /// play. JOB-OWNED PLAYERS ONLY (single thread, set after
    /// startPatternAt — restart() wipes it); the live road never sets
    /// it. Rows are PATTERN rows of `pat`; the channel scope lives in
    /// the four mute masks, not here. Checked in processTick at row
    /// entry, exactly where the VisitedMap checks.
    row_limit: ?RowLimit = null,
    /// XXXV.5b THE EXPORT'S TAIL: how long the song rings on after its own
    /// end (the visited map's), 0 = not at all. Job-owned players only, set
    /// before the first frame, like `row_limit` (restart() wipes both).
    end_tail: u64 = 0,
    /// A tail that runs, whichever of the two asked for it: the frames it
    /// still has, and the frame (of `frames_done`) it began in.
    tail_left: ?u64 = null,
    tail_from: ?u64 = null,
    /// Frames mixed since init/restart (audio-thread/job clock). The
    /// strip's exact cut point `RowLimit.limit_hit` is stamped in it.
    frames_done: u64 = 0,
    cur_order: u32 = 0,
    cur_pattern: u32 = 0,
    row: u32 = 0,
    global_vol: i32 = 128,
    ended: bool = false,
    loops: u32 = 0,

    // this row's FLOW CANDIDATES (I.3d+ — openmpt's HandleNextRow, the
    // IT law): Cxx break row, Bxx jump order, SBx loop target. Channels
    // arm them left to right; ONE arbitration at the end of the row
    // decides. An SBx loop jump CANCELS a Bxx armed left of it; a Bxx
    // right of the SBx survives and beats the loop; Cxx alone loses to
    // a loop jump and is discarded (it fires on the expiry pass, when
    // no jump happens). LoopBreak.it / sbx-priority.it pin all three.
    pending_break: ?u8 = null,
    pending_jump: ?u8 = null,
    pending_loop: ?u32 = null,

    /// Render-mode song end (wired by the offline render paths, null in
    /// live playback): the visited-position map. See VisitedMap.
    visited: ?*VisitedMap = null,

    channels: [64]Channel = @splat(.{}),
    bg: [BG_VOICES]Voice = @splat(.{}),

    /// THE IT TRACE (XXVII.b) — see `TraceKind`. Null in every live
    /// session; a render job's sink sets it between create and run.
    /// `restart` keeps the three (a rewind must not lose the trace).
    trace_fn: ?TraceFn = null,
    trace_ctx: *anyopaque = undefined,
    trace_state_mask: u64 = 0,
    /// the voices that were active at the last look — `end` detection
    trace_live: [64 + BG_VOICES]bool = @splat(false),

    /// Per-channel VU levels for the visualizer (0-255), written each
    /// tick on the audio thread: foreground voice amp with NNA background
    /// voices folded into their host channel, master mix scale removed so
    /// a full-volume note reads 255.
    vu_levels: [itf.MAX_CHANNELS]std.atomic.Value(u8) =
        @splat(std.atomic.Value(u8).init(0)),
    /// Per-channel NOTE TRIGGER counter (wraps freely): bumped whenever a
    /// cell actually (re)starts this channel's voice — tone-portamento
    /// glides don't count, they never retrigger. The UI's note flashes
    /// read it as "a note happened here", which a level jump cannot see
    /// when a long sample is retriggered while still sounding.
    note_trig: [itf.MAX_CHANNELS]std.atomic.Value(u8) =
        @splat(std.atomic.Value(u8).init(0)),

    // ---- M7 hybrid: SID channels driven tick-locked (all null/0 = pure IT).
    // Set up before audio starts, carried across restart().
    //
    // ONE ENTRY PER CHIP (session 17). HybridSid was already a whole-chip
    // object — its own SwChip (voices, filter, main volume), its own
    // CURINS trio, its own write sink — so a rig of up to four chips is
    // an array of them, each writing to its own engine SID. The chips
    // share the instrument pool (as SID-Wizard's own multi-SID builds do)
    // and the row clock; nothing else crosses between them, which is what
    // keeps the per-chip filter and the voice-3->2->1 ring from leaking
    // into a neighbour.
    sids: [rig.MAX_SIDS]?*swhy.HybridSid = @splat(null),
    sid_mask: u64 = 0, // bit per pattern channel designated SID
    /// [chip][voice] -> pattern channel (255 = unbound).
    sid_voice_chan: [rig.MAX_SIDS][3]u8 = @splat(@splat(255)),
    /// THE COLUMNS THAT HOLD NO SAMPLES (XXXV.7, `rig.Rig.notSamples`): the
    /// word is the Engine's, so the UI moves the border while the song plays.
    /// Null = nobody says, and what nothing drives is the samples'.
    no_samples: ?*const atomic64.Value(u64) = null,
    /// ... and those of them nothing drives, taken at each new row: a
    /// switched-off slot's. Their cells are empty cells here.
    silent: u64 = 0,
    /// Renders the SID engine into a span; called inside mixSpan so chip
    /// audio follows the register writes at tick-boundary precision, and
    /// on the idle path so jam lanes / release tails keep sounding. The
    /// `Taps` run parallel to `out` (M32) — the chips' own sends; `level`
    /// is THE SONG LEVEL (XIX, `songLevel`), GV x MV for every family.
    sid_render_fn: ?*const fn (ctx: *anyopaque, out: []f32, taps: fxm.Taps, level: f32) void = null,
    sid_render_ctx: *anyopaque = undefined,
    sid_fetch_armed: bool = false, // stage A done for the upcoming row
    /// TIGHT (XXXV.3b): the project's switch, read once a tick. The word is
    /// the Engine's, so the UI turns it while the song plays; null = EXACT.
    tight: ?*const std.atomic.Value(bool) = null,
    tick_was_new_row: bool = false,
    /// M39: bounceReleaseAll armed an === row for the chips; sidTick
    /// delivers it on its natural call so the boundary gets exactly ONE
    /// hybrid tick (a direct hs.tick here would double-step the tables).
    sweep_sd_off: bool = false,

    // ---- XIII: DUST, the DUET-native SID synth (all null/0 = no DUST).
    //
    // A slot is a WHOLE reSID instance and a whole pattern column, so
    // unlike the hybrid there is no voice map: slot s IS channel
    // `rig.DUST_BASE + s`. The pointers are to PURE `dust.Slot` state
    // (the rack that owns the chips lives on the other side of the
    // render hook, so this file stays reSID-free), and the notes are
    // dispatched from `dustTick` at the row's own tick boundary — the
    // same clock, the same sample, as a PCM note on the row beside it.
    dust: [rig.MAX_DUST]?*dustm.Slot = @splat(null),
    dust_mask: u64 = 0, // bit per pattern channel that is an armed slot
    /// Renders the DUST rack into a span; called wherever the SID
    /// engine's own hook is, so held notes ring while the transport is
    /// stopped and the keyboard's jam is heard at the span head. `Taps`
    /// run parallel to `out` (M32) — a SYN strip's own sends (XIII.b+).
    dust_render_fn: ?*const fn (ctx: *anyopaque, out: []f32, taps: fxm.Taps, level: f32) void = null,
    dust_render_ctx: *anyopaque = undefined,

    // ---- XIV: DUSK, the wavetable synth (all null/0 = no DUSK).
    //
    // DUST's shape one block lower: slot s IS channel `rig.DUSK_BASE + s`,
    // the pointers are to PURE `dusk.Slot` state, the notes are
    // dispatched from `duskTick` at the row's own tick boundary, and the
    // rack that owns the frame memory lives behind the render hook.
    dusk: [rig.MAX_DUSK]?*duskm.Slot = @splat(null),
    dusk_mask: u64 = 0, // bit per pattern channel that is an armed slot
    dusk_render_fn: ?*const fn (ctx: *anyopaque, out: []f32, taps: fxm.Taps, level: f32) void = null,
    dusk_render_ctx: *anyopaque = undefined,

    // ---- M8 co-playback: the SWM transport fired from tracker ticks
    // (fn null = none). The SW player's 50 Hz PAL frame IS the tracker
    // tick here — at 125 BPM x speed 6 that is bit-authentic 50 Hz, and
    // Txx bends both halves together. Multispeed tunes (header fspeed
    // 2..8) get their extra calls at evenly spaced sub-tick sample
    // offsets inside the span loop, never slammed at one boundary —
    // hard-restart envelopes need real time between calls (M6c lesson).
    swm_call_fn: ?*const fn (ctx: *anyopaque) void = null,
    /// A start with a `place_state`, before its first tick: a co-play's tune takes its own half
    /// over, and gives the channels what the rows before the place have left (same ctx).
    place_fn: ?*const fn (ctx: *anyopaque, p: *Player) void = null,
    swm_call_ctx: *anyopaque = undefined,
    swm_fspeed: u32 = 1, // player calls per tracker tick
    swm_tick_len: u32 = 0, // samples in the current tick
    swm_elapsed: u32 = 0, // samples rendered into the current tick
    swm_sub_idx: u32 = 1, // next sub-call (1..fspeed-1; == fspeed: done)

    /// Build the player IN PLACE (XXIX.B2): every field its declared
    /// default through `inplace.init` — never a 135 KB value returned on
    /// the stack, never a constant image of the struct — then what the
    /// module says. `restart` re-inits through here on the render thread.
    pub fn init(self: *Player, mod: *const itf.Module, rate: u32) void {
        inplace.init(self, .{ .mod = mod, .rate = rate });
        self.speed = mod.speed;
        self.tempo = mod.tempo;
        self.global_vol = mod.global_vol;
        self.loadChannelSetup();
    }

    /// Copy the module's per-channel pan/volume/mute into the live
    /// channels. Called at init, at restart, and whenever the UI bumps
    /// `chan_setup_gen` — the one place that decodes IT's packed pan
    /// byte (bit 7 = muted, 100 = surround, else 0..64).
    fn loadChannelSetup(self: *Player) void {
        const glance = self.glance_mute.load(.monotonic);
        for (&self.channels, 0..) |*ch, i| {
            const raw_pan = self.mod.chan_pan[i];
            ch.muted = raw_pan & 128 != 0 or
                (glance >> @intCast(i)) & 1 == 1;
            const pan7 = raw_pan & 127;
            // ITTECH, Chnl Pan: "0 (absolute left) to 64 (absolute
            // right). 32 = central pan, 100 = Surround sound." The
            // surround channel keeps a CENTRED pan and carries the
            // flag; the mix does the rest.
            ch.surround = pan7 == 100;
            ch.pan = if (pan7 == 100) 32 else @min(@as(i32, pan7), 64);
            ch.saved_pan = null; // XXV.i: a hand-set pan is the channel's
            ch.chan_vol = @min(@as(i32, self.mod.chan_vol[i]), 64);
        }
    }

    /// UI thread, BEFORE the device runs (the active_player rule): hand
    /// the player the room. The audio thread only ever reads through it.
    pub fn wireRoom(
        self: *Player,
        room: *const dsp.Room,
        gen: *const std.atomic.Value(u32),
    ) void {
        self.room = room;
        self.room_gen = gen;
        self.room_seen = std.math.maxInt(u32);
    }

    /// UI thread, before the device runs: the FX rack this player's
    /// channel strips send into. Its buses are addressed in the FINAL
    /// bus's own frames, which is why `render` carries the offset down.
    pub fn wireFx(self: *Player, rack: *fxm.FxRack) void {
        self.fx = rack;
        self.room_seen = std.math.maxInt(u32); // re-read the amounts
    }

    /// UI thread, before the device runs: the layer the GRID's sends
    /// land in (M33). The storage outlives restarts — `restart` clears
    /// its contents, never its address, exactly like the visited map.
    pub fn wireAuto(self: *Player, auto: *fxm.Auto) void {
        self.auto = auto;
        auto.clear();
        self.room_seen = std.math.maxInt(u32); // re-read the amounts
    }

    /// UI thread, before the device runs: the SCOPE's probe (XVIII) this
    /// player pushes a channel's or the keyboard's own samples into.
    pub fn wireProbe(self: *Player, probe: *tapm.Probe) void {
        self.probe = probe;
    }

    /// Audio thread: the probe's armed word, read ONCE per render call
    /// (0 = no probe wired, or nothing armed).
    inline fn probeArmed(self: *const Player) u32 {
        return if (self.probe) |pr| pr.armed() else 0;
    }

    /// A send written from the grid, on the strip this COLUMN pours
    /// into: an IT channel is its own strip, an SD column is its CHIP's
    /// (reSID sums three voices into one output — see fx.Auto). The
    /// override lands in the layer, then the gains this player mixes
    /// with are recomputed; the chips' own copies ride `auto.gen`,
    /// which every setter bumps.
    fn writeSend(self: *Player, ci: usize, unit: fxm.Unit, val: u8) void {
        const auto = self.auto orelse return;
        if (self.isSidChan(ci)) {
            const chip = self.chipOfChan(ci) orelse return;
            auto.setChip(chip, unit, val);
        } else if (self.isDustChan(ci)) {
            // XIII.e — a SYN column pours into its SLOT'S strip, which
            // is a strip of the room like any other (XIII.b+). One
            // column, one slot, one instance: unlike a chip, there is
            // nothing here for three columns to share.
            auto.setDust(ci - rig.DUST_BASE, unit, val);
        } else if (self.isDuskChan(ci)) {
            // XIV.f — a DUSK column, the same law one bank over: one
            // column, one slot, one strip.
            auto.setDusk(ci - rig.DUSK_BASE, unit, val);
        } else {
            auto.setChan(ci, unit, val);
            const r = self.room orelse return;
            self.chan_send_g[ci] = fxm.gainsOf(
                fxm.autoChan(self.auto, ci, r.chan_send[ci]),
                &r.fx,
            );
            if (fxm.anyGain(self.chan_send_g[ci])) self.any_chan_send = true;
        }
    }

    /// Where a channel sits in the array, for the handlers that are
    /// handed the channel and need its NUMBER (S7x's past-note actions
    /// were the first; the grid's sends are the second).
    fn chanIndexOf(self: *const Player, ch: *const Channel) usize {
        return (@intFromPtr(ch) - @intFromPtr(&self.channels[0])) / @sizeOf(Channel);
    }

    /// Which chip owns this SD column — the reverse of `sid_voice_chan`,
    /// asked at row time only.
    fn chipOfChan(self: *const Player, ci: usize) ?usize {
        for (self.sid_voice_chan, 0..) |map, chip| {
            if (self.sids[chip] == null) continue;
            for (map) |c| {
                if (c == ci) return chip;
            }
        }
        return null;
    }

    /// The taps parallel to a span that starts `base` frames into the
    /// buffer this player was handed.
    fn tapsAt(self: *Player, base: usize, frames: usize) fxm.Taps {
        const rack = self.fx orelse return .{};
        return rack.taps(base, frames);
    }

    /// Offline render only (the --render family): wire the song-end
    /// oracle. With a map present the transport follows the full IT
    /// law — list-end/`---` wrap to order 0, backward jumps play on —
    /// and the render ends when a (order, row, loop-state) repeats.
    /// Wire BEFORE playback; the storage outlives the player's
    /// restarts (restart() resets its contents, never its address).
    pub fn wireVisited(self: *Player, map: *VisitedMap) void {
        map.reset();
        self.visited = map;
    }

    /// The room changed (a mixer edit): copy the IT-SUM stage and the
    /// EQs. Arming snaps the ramp to its target — the stage was not
    /// audible before, so there is nothing to ramp from (and offline
    /// renders that start armed stay deterministic from sample 0).
    /// The EQ configs land here = at a span boundary; coefficients
    /// recompute only where a knob actually moved (Eq3.config).
    fn loadRoom(self: *Player) void {
        const r = self.room orelse return;
        const was_on = self.sum_on;
        self.sum_on = r.it_sum.fader.on;
        self.sum_tgt = dsp.dbToLin(r.it_sum.fader.db);
        if (!was_on and self.sum_on) self.sum_ramp.snap(self.sum_tgt);
        self.sum_eq.config(self.rate, &r.it_sum.eq);
        var any = false;
        for (&self.chan_eqs, 0..) |*eq, i| {
            eq.config(self.rate, &r.chan_eq[i]);
            any = any or eq.on;
        }
        self.any_chan_eq = any;
        // ... and the sends (M32), as gains. A unit that is bypassed
        // zeroes every send into it here, so the whole question costs
        // one hoisted bool in the mix loop.
        var any_cs = false;
        for (&self.chan_send_g, 0..) |*g, i| {
            g.* = fxm.gainsOf(fxm.autoChan(self.auto, i, r.chan_send[i]), &r.fx);
            any_cs = any_cs or fxm.anyGain(g.*);
        }
        self.any_chan_send = any_cs;
        self.sum_send_g = fxm.gainsOf(r.sum_send, &r.fx);
        self.any_sum_send = fxm.anyGain(self.sum_send_g);
    }

    /// XXIII.c THE MIXER FLUSH — the PCM STRIPS' half: the ring memory
    /// of the channel EQs and of the IT-SUM strip's, which is the only
    /// audio the player's mixer stages HOLD (a fader's `cur` is where
    /// the gain stands, not a tail — zeroing it would make the next
    /// play fade in). Called from the graph's flush at a render span
    /// head, on the audio thread.
    pub fn flushStrips(self: *Player) void {
        self.sum_eq.resetState();
        for (&self.chan_eqs) |*eq| eq.resetState();
    }

    /// THE SONG LEVEL this span renders at (XIX): the live GV (a Vxx
    /// may have moved it) and the module's MV, as `songLevelOf`.
    pub fn songLevel(self: *const Player) f32 {
        return songLevelOf(self.global_vol, self.mod.mix_vol);
    }

    pub fn restart(self: *Player) void {
        const mod = self.mod;
        const rate = self.rate;
        const loop_song = self.loop_song;
        const was_playing = self.playing.load(.acquire);
        const sids = self.sids;
        const sid_mask = self.sid_mask;
        const sid_voice_chan = self.sid_voice_chan;
        const sid_render_fn = self.sid_render_fn;
        const sid_render_ctx = self.sid_render_ctx;
        const tight = self.tight;
        const no_samples = self.no_samples;
        const dust_slots = self.dust;
        const dust_mask = self.dust_mask;
        const dust_render_fn = self.dust_render_fn;
        const dust_render_ctx = self.dust_render_ctx;
        const dusk_slots = self.dusk;
        const dusk_mask = self.dusk_mask;
        const dusk_render_fn = self.dusk_render_fn;
        const dusk_render_ctx = self.dusk_render_ctx;
        const swm_call_fn = self.swm_call_fn;
        const place_fn = self.place_fn;
        const swm_call_ctx = self.swm_call_ctx;
        const swm_fspeed = self.swm_fspeed;
        const room = self.room;
        const room_gen = self.room_gen;
        const fx = self.fx;
        const auto = self.auto;
        const probe = self.probe; // XXI.a: the Engine's pointer joins the list
        const ring = self.events; // XXI.d: the ring and the markers too
        // ... and the clock its stamps are in (XXXV.4): a request is taken
        // inside a render, after the Engine set it for this span
        const clock_base = self.clock_base;
        const markers = self.markers;
        const n_markers = self.n_markers;
        const visited = self.visited;
        const loop_times = self.loop_times; // XXI.d: the loop law's pass count
        // THE IT SIDE'S GLANCE SURVIVES A REWIND (m64's s109 report).
        // `glance_mute` is where the SOLO set and the IT-SUM strip mute
        // land for PCM channels — and it is the ONLY one of the four
        // mute masks that lives on the Player, so it was the only one
        // this wholesale re-init could lose. The SID gate mask is the
        // engine's, DUST's and DUSK's are their racks', and none of
        // those are rebuilt here; that is exactly why m64 saw the IT
        // half misbehave while the synth halves were fine.
        //
        // What it looked like: solo a channel, STOP, F6 — and the grid
        // still drew the others dimmed (the UI reads its own mirror,
        // `st.mix_solo_chans`) while every one of them played. The
        // SAVED mutes never showed it, because they ride the module's
        // `chan_pan` bit 7 and `loadChannelSetup` re-reads them.
        const glance = self.glance_mute.load(.monotonic);
        const trace_fn = self.trace_fn; // XXVII.b: the trace survives a rewind
        const trace_ctx = self.trace_ctx;
        const trace_state_mask = self.trace_state_mask;
        // IN PLACE (XXIX.B2): the captures above are a few words each,
        // and the player itself is never a value on this stack — this
        // runs inside the audio interrupt on DUET POCKET
        self.init(mod, rate);
        self.trace_fn = trace_fn;
        self.trace_ctx = trace_ctx;
        self.trace_state_mask = trace_state_mask;
        // ... before anything reads it: `init` already ran
        // loadChannelSetup with a zero glance, so put the mask back and
        // derive `ch.muted` again from BOTH halves.
        self.glance_mute.store(glance, .monotonic);
        self.loadChannelSetup();
        self.loop_song = loop_song;
        // ... and its granted passes start over with the walk (XXI.d)
        self.loop_times = loop_times;
        self.loops_left = loop_times;
        // a fresh transport is a fresh walk: the map restarts with it
        self.visited = visited;
        if (visited) |vm| vm.reset();
        self.sids = sids;
        self.sid_mask = sid_mask;
        self.sid_voice_chan = sid_voice_chan;
        self.sid_render_fn = sid_render_fn;
        self.sid_render_ctx = sid_render_ctx;
        self.tight = tight;
        self.no_samples = no_samples;
        self.dust = dust_slots;
        self.dust_mask = dust_mask;
        self.dust_render_fn = dust_render_fn;
        self.dust_render_ctx = dust_render_ctx;
        self.dusk = dusk_slots;
        self.dusk_mask = dusk_mask;
        self.dusk_render_fn = dusk_render_fn;
        self.dusk_render_ctx = dusk_render_ctx;
        // room_seen resets to maxInt with init, forcing a fresh loadRoom
        self.room = room;
        self.room_gen = room_gen;
        self.fx = fx;
        self.probe = probe;
        self.events = ring;
        self.clock_base = clock_base;
        self.markers = markers;
        self.n_markers = n_markers;
        // A fresh transport is a fresh performance (M33): the grid's
        // sends start clear, which is what makes an offline render of
        // the same song the same bytes every time.
        self.auto = auto;
        if (auto) |a| a.clear();
        self.swm_call_fn = swm_call_fn;
        self.place_fn = place_fn;
        self.swm_call_ctx = swm_call_ctx;
        self.swm_fspeed = swm_fspeed;
        for (sids) |maybe| {
            if (maybe) |hs| hs.hardReset();
        }
        // ... and every DUST slot: a rewind is silence, and a held note
        // that survived it would ring over the first bar forever. The
        // REQUEST, not the write — `restart` can be called from the UI
        // thread (reset_request's own road), and a register write there
        // would race the rack's render.
        for (dust_slots) |maybe| {
            if (maybe) |sl| sl.reset_request.store(true, .release);
        }
        // ... and every DUSK slot, the same law: a release tail that
        // survived a rewind would sing over the first bar.
        for (dusk_slots) |maybe| {
            if (maybe) |sl| sl.reset_request.store(true, .release);
        }
        self.playing.store(was_playing, .release);
    }

    // ------------------------------------------------------------ PCM jam

    /// UI thread: queue a jam event. on=false with note=JAM_OFF_ALL
    /// releases everything. ins: 1-based instrument/sample number, or
    /// (sample# | JAM_RAW_SAMPLE) to bypass the instrument note map.
    pub fn jamPush(self: *Player, on: bool, note: u8, ins: u8) void {
        const head = self.jam_head.load(.monotonic);
        const tail = self.jam_tail.load(.acquire);
        if (head -% tail >= self.jam_ring.len) return; // full: drop
        const ev: u64 = (@as(u64, @intFromBool(on)) << 16) |
            (@as(u64, ins) << 8) | note;
        self.jam_ring[head % self.jam_ring.len] = ev;
        self.jam_head.store(head +% 1, .release);
    }

    fn drainJam(self: *Player) void {
        const head = self.jam_head.load(.acquire);
        var tail = self.jam_tail.load(.monotonic);
        while (tail != head) : (tail +%= 1) {
            const ev = self.jam_ring[tail % self.jam_ring.len];
            const note: u8 = @truncate(ev);
            const ins: u8 = @truncate(ev >> 8);
            if ((ev >> 16) & 1 != 0) self.jamNoteOn(note, ins) else self.jamNoteOff(note);
        }
        self.jam_tail.store(tail, .release);
    }

    fn jamNoteOn(self: *Player, note: u8, ins_code: u8) void {
        if (note == 0 or note > 120) return;
        var smp_num: u8 = undefined;
        var use_note: u8 = note;
        var inst: ?*const itf.Instrument = null;
        if (ins_code & JAM_RAW_SAMPLE != 0) {
            smp_num = ins_code & 0x7F; // P## entry: the sample, unmapped
        } else {
            const mapped = self.sampleForNote(ins_code, note);
            smp_num = mapped.smp;
            use_note = mapped.note;
            inst = self.instrumentFor(ins_code);
        }
        const smp: *const itf.Sample = if (smp_num >= JAM_PREVIEW_BASE and
            ins_code & JAM_RAW_SAMPLE != 0)
            &self.preview_smp[smp_num - JAM_PREVIEW_BASE] // the audition slot
        else if (smp_num == 0 or smp_num > self.mod.samples.len)
            return
        else
            &self.mod.samples[smp_num - 1];
        if (smp.length == 0) return;

        const v = self.allocBgVoice();
        v.* = .{};
        v.active = true;
        v.smp = smp;
        if (smp_num >= JAM_PREVIEW_BASE and ins_code & JAM_RAW_SAMPLE != 0)
            v.unity = self.preview_unity[smp_num - JAM_PREVIEW_BASE];
        v.ins = inst;
        v.ins_idx = ins_code;
        v.note = use_note;
        v.host_chan = JAM_HOST;
        v.vol = smp.vol;
        v.sample_gvl = smp.global_vol;
        v.chan_vol = 64;
        v.pan = 32;
        v.freq = frequencyFromNote(use_note, smp.c5speed);
        v.out_freq = v.freq;
        if (inst) |ip| {
            v.ins_gbv = ip.global_vol;
            v.env_vol.enabled = ip.vol_env.on;
            v.env_pan.enabled = ip.pan_env.on;
            v.env_pitch.enabled = ip.pitch_env.on and !ip.pitch_env.filter;
            // the jam is "as it will play": swings, pitch-pan and the
            // envelope-dot serial arm here exactly like a pattern
            // trigger (I.2e — the dot's whole point is jam-and-watch)
            self.armVoiceExtras(v, ip, smp, use_note, ins_code);
            // I.3d: a jam voice has no channel to inherit from — it
            // seeds straight from IFC/IFR, a fresh audition of the
            // instrument exactly as a pattern trigger would seed it
            v.resonance = if (ip.filter_resonance & 0x80 != 0)
                ip.filter_resonance & 0x7F
            else
                0;
            v.cutoff = if (ip.filter_cutoff & 0x80 != 0)
                ip.filter_cutoff & 0x7F
            else
                127;
        }
        self.voiceFilterSetup(v, true, true, 256);
    }

    fn jamNoteOff(self: *Player, note: u8) void {
        if (note == JAM_KILL_ALL) {
            // THE STOP KEY MEANS STOP (m64, s83): every jam voice, held
            // or ringing out, previews included — the same two-tick fade
            // the preview cut uses, on a rate the instrument cannot
            // stretch.
            for (&self.bg) |*v| {
                if (!v.active or v.host_chan != JAM_HOST) continue;
                v.keyoff = true;
                releaseSustain(v);
                v.fading = true;
                v.killing = true;
                v.fadeout_vol = @min(v.fadeout_vol, 8192);
            }
            return;
        }
        if (note == JAM_CUT_PREVIEW) {
            // a new audition replaces the old one: brisk fade (2 ticks),
            // never a hard stop — a cut mid-waveform clicks
            for (&self.bg) |*v| {
                if (!v.active or !self.isPreviewVoice(v)) continue;
                v.keyoff = true;
                releaseSustain(v);
                v.fading = true;
                v.fadeout_vol = @min(v.fadeout_vol, 8192);
            }
            return;
        }
        for (&self.bg) |*v| {
            if (!v.active or v.host_chan != JAM_HOST) continue;
            if (note != JAM_OFF_ALL and (v.note != note or v.keyoff)) continue;
            v.keyoff = true;
            releaseSustain(v);
            // instrument mode: voiceTick runs the envelope release/fade.
            // sample mode: keyoff exits sustain loops; endless loops need
            // the brisk fixed-rate fade, one-shots just ring out.
            if (v.ins == null) {
                if (v.smp) |s| {
                    if (s.flags.loop) v.fading = true;
                }
            }
        }
    }

    // ---- an edit under a playing song (XXXV.4), while nobody renders

    /// Another sound came into the slot `smp`, and `was` stood there: what
    /// rings on it ENDS SOFT, as every ended note does (`endVoice`). The tail
    /// plays the old PCM, which stays in the module's memory, so it reads a
    /// copy of the slot as it was.
    pub fn replaced(self: *Player, smp: *const itf.Sample, was: *const itf.Sample) void {
        var old: ?*const itf.Sample = null;
        for (&self.channels) |*ch| if (ch.v.smp == smp) {
            self.part(&ch.v, was, &old);
            ch.v.smp = smp; // it is silent, and the slot is what it was on
        };
        for (&self.bg) |*v| if (v.smp == smp) self.part(v, was, &old);
    }

    fn part(self: *Player, v: *Voice, was: *const itf.Sample, old: *?*const itf.Sample) void {
        if (!v.active) return;
        if (old.* == null and v.sounding()) old.* = for (&self.parted) |*p| {
            if (self.playsOn(p)) continue;
            p.* = was.*;
            break p;
        } else null;
        // nothing to hear, or eight sounds are ending already: a dead stop
        v.smp = old.* orelse return v.silence();
        if (!v.ramp_out) self.endVoice(v);
    }

    fn playsOn(self: *const Player, smp: *const itf.Sample) bool {
        for (&self.channels) |*ch| if (ch.v.active and ch.v.smp == smp) return true;
        for (&self.bg) |*v| if (v.active and v.smp == smp) return true;
        return false;
    }

    pub const ItSlot = enum { sample, instrument };

    /// Two P## or two I## changed places: what sounds goes on with its own.
    /// `cells` = the patterns were renumbered, and the numbers read from them
    /// before that are, too. A column that holds no samples has no such number.
    pub fn renumber(self: *Player, kind: ItSlot, a: u8, b: u8, cells: bool) void {
        const m = self.mod;
        const len = if (kind == .sample) m.samples.len else m.instruments.len;
        if (@max(a, b) >= len) return;
        const named = cells and m.flags.instruments == (kind == .instrument);
        const other = self.drivenMask() | self.silentNow();
        for (&self.channels, 0..) |*ch, i| {
            self.repoint(&ch.v, kind, a, b);
            if (!named or other >> @intCast(i) & 1 != 0) continue;
            ch.pending_smp = rig.renumbered(ch.pending_smp, a + 1, b + 1);
            ch.cell.ins = rig.renumbered(ch.cell.ins, a + 1, b + 1);
        }
        for (&self.bg) |*v| self.repoint(v, kind, a, b);
    }

    fn repoint(self: *Player, v: *Voice, kind: ItSlot, a: u8, b: u8) void {
        const m = self.mod;
        switch (kind) {
            .sample => v.smp = rig.repointed(itf.Sample, v.smp, &m.samples[a], &m.samples[b]),
            .instrument => {
                v.ins = rig.repointed(itf.Instrument, v.ins, &m.instruments[a], &m.instruments[b]);
                v.ins_idx = rig.renumbered(v.ins_idx, a + 1, b + 1);
            },
        }
    }

    fn anyJamVoice(self: *const Player) bool {
        for (&self.bg) |*v| {
            if (v.active and v.host_chan == JAM_HOST) return true;
        }
        return false;
    }

    fn isPreviewVoice(self: *const Player, v: *const Voice) bool {
        const smp = v.smp orelse return false;
        for (&self.preview_smp) |*p| {
            if (smp == p) return true;
        }
        return false;
    }

    /// Bit i set while a voice still reads audition slot i — the UI's
    /// permission to overwrite (and free) that slot's PCM. Published
    /// after every render, so it always reflects drained jam events.
    fn publishPreviewBusy(self: *Player) void {
        var mask: u8 = 0;
        for (&self.bg) |*v| {
            if (!v.active) continue;
            const smp = v.smp orelse continue;
            for (&self.preview_smp, 0..) |*p, i| {
                if (smp == p) mask |= @as(u8, 1) << @intCast(i);
            }
        }
        self.preview_busy.store(mask, .release);
    }

    /// UI thread: which audition slots are free to refill (bit clear).
    pub fn previewBusy(self: *const Player) u8 {
        return self.preview_busy.load(.acquire);
    }

    /// Stopped-transport path: tick and mix ONLY the jam voices on a
    /// local clock — song voices stay frozen, transport state untouched.
    fn renderIdleJam(self: *Player, out: []f32) void {
        const total = out.len / 2;
        // XVIII: the stopped transport's jam IS the PCM probe's source
        // — nothing else on this path makes a sample.
        const probe_jam = tapm.codeIs(self.probeArmed(), .pcm_jam, 0);
        const tick_len = @max(self.rate * 5 / (@as(u32, self.tempo) * 2), 1);
        var frame: usize = 0;
        while (frame < total) {
            if (self.jam_tick_left == 0) {
                for (&self.bg) |*v| {
                    if (!v.active or v.host_chan != JAM_HOST) continue;
                    v.out_freq = v.freq;
                    self.voiceTick(v, v.vol, v.chan_vol, v.pan);
                    self.armRamp(v, tick_len);
                }
                self.jam_tick_left = tick_len;
            }
            const n = @min(total - frame, @as(usize, self.jam_tick_left));
            const span = out[frame * 2 .. (frame + n) * 2];
            const tp = self.tapsAt(frame, n);
            const jam_send = tp.any and self.any_sum_send;
            if (!self.sum_on and !self.sum_eq.on) {
                for (&self.bg) |*v| {
                    if (v.active and v.host_chan == JAM_HOST) self.mixVoice(v, span);
                }
                self.scanSumPeak(span);
                // XVIII THE SCOPE: on this path `span` holds the
                // keyboard's voices and NOTHING else (the callback
                // zeroed the bus, and the chips render after us), so
                // the probe is a straight push — no scratch, no
                // re-ordered addition, nothing the mix can feel.
                if (probe_jam) if (self.probe) |pr| pr.ring.push(span);
                if (jam_send) tp.addStrip(span, self.sum_send_g);
            } else {
                // jam previews ride the IT-SUM strip like everything
                // PCM (M17) — same routing as mixPcmSpan, jam-only
                var off: usize = 0;
                while (off < span.len) {
                    const m: usize = @min(span.len - off, self.sum_buf.len); // usize: @min narrows to the bound (GOTCHAS)
                    const sb = self.sum_buf[0..m];
                    @memset(sb, 0);
                    for (&self.bg) |*v| {
                        if (v.active and v.host_chan == JAM_HOST) self.mixVoice(v, sb);
                    }
                    if (self.sum_eq.on) self.sum_eq.processStereo(sb);
                    if (self.sum_on)
                        self.sum_ramp.apply(sb, self.sum_tgt, self.rate);
                    self.scanSumPeak(sb);
                    if (probe_jam) if (self.probe) |pr| pr.ring.push(sb);
                    if (jam_send) tp.sub(off / 2, m / 2).addStrip(sb, self.sum_send_g);
                    const sl = span[off .. off + m];
                    for (sb, 0..) |s, i| sl[i] += s;
                    off += m;
                }
            }
            const lvl = self.songLevel();
            if (self.sid_render_fn) |f| f(self.sid_render_ctx, span, tp, lvl);
            if (self.dust_render_fn) |f| f(self.dust_render_ctx, span, tp, lvl);
            if (self.dusk_render_fn) |f| f(self.dusk_render_ctx, span, tp, lvl);
            frame += n;
            self.jam_tick_left -= @intCast(n);
        }
    }

    // ---------------------------------------------------------- rendering

    /// out: interleaved stereo f32, ADDED into (caller clears/mixes).
    /// Is a transport request waiting for the next `render` to take it
    /// — a reset, a PLAY FROM HERE, a pattern loop? The Engine's
    /// `ended()` reads it (XXI.d/s134): an ended transport with a
    /// request pending is about to restart, not ended.
    pub fn restartPending(self: *const Player) bool {
        return self.reset_request.load(.acquire) or
            self.order_request.load(.acquire) != 0 or
            self.pattern_request.load(.acquire) != 0;
    }

    // ------------------------------------------------------ the IT trace

    inline fn trace(self: *Player, ev: TraceEv) void {
        if (self.trace_fn) |tf| tf(self.trace_ctx, self.frames_done, ev);
    }

    fn bgSlot(self: *const Player, v: *const Voice) u8 {
        return @intCast(1 + (@intFromPtr(v) - @intFromPtr(&self.bg[0])) / @sizeOf(Voice));
    }

    /// Every voice that was active at the last look and is not now →
    /// one `end` event with the phase; then the look is renewed.
    fn traceEnds(self: *Player, phase: u8) void {
        for (&self.channels, 0..) |*ch, i| {
            if (self.trace_live[i] and !ch.v.active)
                self.trace(.{ .kind = .end, .chan = @intCast(i), .slot = 0, .note = ch.v.note, .ins = ch.v.ins_idx, .a = phase });
            self.trace_live[i] = ch.v.active;
        }
        for (&self.bg, 0..) |*v, k| {
            // a cut's tail (ramp_out) is sound, not a note: never traced
            const live = v.active and !v.ramp_out;
            if (self.trace_live[64 + k] and !live)
                self.trace(.{ .kind = .end, .chan = v.host_chan, .slot = @intCast(1 + k), .note = v.note, .ins = v.ins_idx, .a = phase });
            self.trace_live[64 + k] = live;
        }
    }

    fn traceState(self: *Player, v: *const Voice, slot: u8) void {
        const amp = (@abs(v.tgt_l) + @abs(v.tgt_r)) * 1.0e6;
        var flags: u8 = 0;
        if (v.keyoff) flags |= 1;
        if (v.fading) flags |= 2;
        if (v.sus_off) flags |= 4;
        if (v.muted) flags |= 8;
        self.trace(.{
            .kind = .state,
            .chan = v.host_chan,
            .slot = slot,
            .note = v.note,
            .ins = v.ins_idx,
            .a = @intCast(std.math.clamp(v.vol, 0, 255)),
            .b = @intCast(std.math.clamp(v.fadeout_vol >> 10, 0, 255)),
            .c = flags,
            .p = @intCast(std.math.clamp(v.env_vol.pos, 0, 65535)),
            .x = v.out_freq,
            .y = @intFromFloat(@min(amp, 2.0e9)),
        });
    }

    pub fn render(self: *Player, out: []f32) void {
        // every exit republishes the audition handshake (voices only
        // change in here, so the UI's read is never stale by more than
        // one callback)
        defer self.publishPreviewBusy();
        if (self.reset_request.swap(false, .acq_rel)) {
            self.restart();
            // only from the top: a pattern or a line in the middle keeps what sounded last
            for (self.dust) |maybe| if (maybe) |sl| sl.goHome();
            for (self.dusk) |maybe| if (maybe) |sl| sl.goHome();
        }
        const pat_req = self.pattern_request.swap(0, .acq_rel);
        if (pat_req != 0) {
            // F3: fresh transport, then loop pattern pat_req-1 from the
            // packed row (0 from the tracker's key)
            self.startPatternAt((pat_req & 0xFFFF) - 1, pat_req >> 16);
        }
        const ord_req = self.order_request.swap(0, .acq_rel);
        if (ord_req != 0) {
            // PLAY FROM HERE: a fresh transport parked one position BEFORE
            // the target, so the first tick's incrementOrder walks onto it
            // through the normal path — +++ skips and a --- at the target
            // then behave exactly as they do mid-song, instead of needing
            // their own copy of the walk here. The packed row is where the
            // walk lands (`break_row`, XXI.d — 0 from the tracker's F7).
            const ps = self.place_state.swap(0, .acq_rel); // `restart` forgets it
            self.restart();
            self.process_order = @as(i32, @intCast((ord_req & 0xFFFF) - 1)) - 1;
            self.process_row = SENTINEL_ROW;
            self.break_row = ord_req >> 16;
            if (ps != 0) {
                self.speed = ps & 0xFF;
                self.tempo = ps >> 8 & 0xFF;
                self.global_vol = @intCast(ps >> 16 & 0xFF);
                if (self.place_fn) |f| f(self.swm_call_ctx, self);
            }
        }
        // XXI.d: the loop law, live (the host's `setLoop`)
        const lr = self.loop_req.swap(LOOP_NONE, .acq_rel);
        if (lr != LOOP_NONE) {
            self.loop_song = (lr & 0xFF) == 0;
            self.loop_times = lr >> 8;
            self.loops_left = self.loop_times;
        }
        // XIX: the cockpit's GLOBAL VOL, live — the same road a Vxx takes
        const gvw = self.gv_want.swap(NO_GV_WANT, .acq_rel);
        if (gvw != NO_GV_WANT) self.global_vol = @min(@as(i32, gvw), 128);
        // the module's channel setup changed under us (the song screen's
        // pan/volume/mute): re-read it, live, no device stop
        const gen = self.chan_setup_gen.load(.acquire);
        if (gen != self.chan_setup_seen) {
            self.chan_setup_seen = gen;
            self.loadChannelSetup();
        }
        // ... and the room (the mixer's knobs), same pattern (M17)
        if (self.room_gen) |rg| {
            const rgen = rg.load(.acquire);
            if (rgen != self.room_seen) {
                self.room_seen = rgen;
                self.loadRoom();
            }
        }
        self.drainJam();
        if (self.ended) self.playing.store(false, .release);
        if (!self.playing.load(.acquire) or self.ended) {
            // XXI.d `seek`: a request taken while STOPPED parks the
            // transport, and the playhead must say where — the walk
            // itself still happens on the first tick (so +++/--- behave
            // as mid-song), but the word the UI reads is published now,
            // from a read-only look at where that walk will land.
            if (ord_req != 0 or pat_req != 0) self.publishParked();
            for (self.sids) |maybe| if (maybe) |hs| hs.parked(); // TIGHT
            // stopped: PCM jam voices keep sounding on their own clock;
            // SID renders inside (jam lanes fire, release tails ring)
            if (self.anyJamVoice()) {
                self.renderIdleJam(out);
            } else {
                const tp = self.tapsAt(0, out.len / 2);
                const lvl = self.songLevel(); // stopped or not, the song's level (XIX)
                if (self.sid_render_fn) |f| f(self.sid_render_ctx, out, tp, lvl);
                // DUST rings on through a stop, and the keyboard plays
                // it there: the SLOT SELECTOR IS THE JAM (DESIGN-DUST
                // §6.1), so this path is the jam's whole audio road.
                if (self.dust_render_fn) |f| f(self.dust_render_ctx, out, tp, lvl);
                // ... and DUSK's tails and jam, the same road (XIV).
                if (self.dusk_render_fn) |f| f(self.dusk_render_ctx, out, tp, lvl);
            }
            return;
        }

        const total = out.len / 2;
        var frame: usize = 0;
        while (frame < total) {
            if (self.samples_until_tick == 0) {
                self.tick_frame = frame; // the ring's stamp for this tick (XXI.d)
                if (self.trace_fn != null) self.traceEnds(0); // ended while mixing
                self.processTick();
                if (self.ended) break;
                if (self.trace_fn != null) self.traceEnds(1); // ended at dispatch
                self.updateVoices();
                if (self.trace_fn != null) self.traceEnds(2); // ended in the tick
                self.sidTick();
                self.dustTick();
                self.duskTick();
                self.samples_until_tick = self.nextTickSamples();
                self.armRamps(self.samples_until_tick);
                if (self.swm_call_fn) |f| {
                    // SWM co-playback, call 0: the full player tick rides
                    // the tracker tick boundary (register writes land here,
                    // sample-tight with the IT row like the hybrid's)
                    self.swm_tick_len = self.samples_until_tick;
                    self.swm_elapsed = 0;
                    self.swm_sub_idx = 1;
                    f(self.swm_call_ctx);
                }
            }
            var n = @min(total - frame, self.samples_until_tick);
            if (self.swm_call_fn != null and self.swm_sub_idx < self.swm_fspeed) {
                // stop the span at the next multispeed sub-call offset
                const off = self.swm_tick_len * self.swm_sub_idx / self.swm_fspeed;
                n = @min(n, @as(usize, off - self.swm_elapsed));
            }
            // a tail: never mix past its exact last frame
            if (self.tail_left) |tl| n = @min(n, @as(usize, @intCast(tl)));
            self.mixSpan(out[frame * 2 .. (frame + n) * 2], frame);
            frame += n;
            self.frames_done += n;
            self.samples_until_tick -= @intCast(n);
            if (self.tail_left) |*tl| {
                tl.* -= n;
                if (tl.* == 0) {
                    self.endSong();
                    break;
                }
            }
            if (self.swm_call_fn) |f| {
                self.swm_elapsed += @intCast(n);
                while (self.swm_sub_idx < self.swm_fspeed and
                    self.swm_elapsed >= self.swm_tick_len * self.swm_sub_idx / self.swm_fspeed)
                {
                    self.tick_frame = frame; // a sub-call's own frame (XXI.d)
                    f(self.swm_call_ctx); // fspeed sub-call at its sub-tick offset
                    self.swm_sub_idx += 1;
                }
            }
        }
        self.tick_pub.store(@intCast(@min(self.ticks_since_row, 255)), .monotonic);
        self.snapshot.store(
            (@as(u64, @min(self.tempo, 255)) << 56) |
                (@as(u64, @min(self.speed, 255)) << 48) |
                (@as(u64, self.cur_order) << 32) |
                (@as(u64, self.cur_pattern) << 16) |
                @as(u64, self.row),
            .release,
        );
    }

    /// XXI.d — the playhead of a PARKED transport (a `seek` or a
    /// pattern request taken while stopped): the order and row the
    /// first tick will land on, the pattern that order names (a
    /// read-only walk past `+++` and past an entry outside the pattern
    /// span, which is the same thing — C5a; a list end or `---` leaves
    /// the pattern as it stands). Published so `position()` says where the
    /// song will start, before it does.
    fn publishParked(self: *Player) void {
        var order: u32 = self.cur_order;
        var pattern: u32 = self.cur_pattern;
        var row: u32 = self.break_row;
        if (self.loop_pattern) {
            // a parked pattern request: cur_pattern is the target
            if (row >= self.patternRows()) row = 0;
        } else {
            const span = self.mod.patternSpan();
            var o: i32 = self.process_order + 1;
            while (o >= 0 and o < self.mod.orders.len) : (o += 1) {
                const e = self.mod.orders[@intCast(o)];
                if (e == 0xFE or (e < 0xFE and e >= span)) continue; // +++ (C5a)
                if (e == 0xFF) break;
                order = @intCast(o);
                pattern = e;
                if (row >= self.mod.patterns[e].rows) row = 0;
                break;
            }
        }
        self.tick_pub.store(0, .monotonic);
        self.snapshot.store(
            (@as(u64, @min(self.tempo, 255)) << 56) |
                (@as(u64, @min(self.speed, 255)) << 48) |
                (@as(u64, order) << 32) |
                (@as(u64, pattern) << 16) |
                @as(u64, row),
            .release,
        );
    }

    /// A row of the song, when it begins, and what the rows before it have left.
    pub const Place = struct {
        order: u16,
        row: u16,
        /// ticks since the song's first
        tick: u32,
        speed: u8,
        tempo: u8,
        global_vol: u8,

        pub fn pack(p: Place) u32 {
            return 1 << 31 | @as(u32, p.global_vol) << 16 | @as(u32, p.tempo) << 8 | p.speed;
        }
    };

    /// What the rows before a place have left on a channel, beside its notes.
    pub const Left = struct {
        loop_row: @FieldType(Channel, "patloop_row") = 0,
        loop_count: @FieldType(Channel, "patloop_count") = 0,
        vol: i32 = 64,
        pan: i32 = 32,
        surround: bool = false,
    };
    pub const Lefts = [itf.MAX_CHANNELS]Left;

    fn leave(self: *const Player, out: *Lefts) void {
        for (out, &self.channels) |*l, *c| l.* = .{
            .loop_row = c.patloop_row,
            .loop_count = c.patloop_count,
            .vol = c.chan_vol,
            .pan = c.pan,
            .surround = c.surround,
        };
    }

    /// The other way, on a player that starts there.
    pub fn takeLeft(self: *Player, from: *const Lefts) void {
        for (from, &self.channels) |*l, *c| {
            c.patloop_row = l.loop_row;
            c.patloop_count = l.loop_count;
            c.chan_vol = l.vol;
            c.pan = l.pan;
            c.surround = l.surround;
        }
    }

    fn placeNow(self: *const Player, tick: u32) Place {
        return .{
            .order = 0,
            .row = 0,
            .tick = tick,
            .speed = @intCast(@min(self.speed, 255)),
            .tempo = @intCast(@min(self.tempo, 255)),
            .global_vol = @intCast(std.math.clamp(self.global_vol, 0, 128)),
        };
    }

    /// The first time the song gets to a row, or null when it never does. Row 0 is wherever the
    /// song enters the order: a `Cxx` before it may name another row. It walks the rows from the
    /// top and makes no sound, so it is for a new player of one's own, with a `visited` map and
    /// `loop_song` off.
    pub fn walkTo(self: *Player, order: u32, row: u32, left: *Lefts) ?Place {
        var tick: u32 = 0;
        while (true) : (tick += 1) {
            var was = self.placeNow(tick);
            if (self.tick_count == 1) self.leave(left); // the next tick may begin a row
            self.processTick();
            if (self.ended) return null;
            if (self.tick_was_new_row and self.cur_order == order and (row == 0 or self.row == row)) {
                was.order = @intCast(self.cur_order);
                was.row = @intCast(self.row);
                return was;
            }
        }
    }

    /// The row that plays in this tick, on a player like `walkTo`'s, or with `loop_song` on.
    pub fn walkFor(self: *Player, ticks: u32, left: *Lefts) ?Place {
        var at: ?Place = null;
        var now: Lefts = undefined;
        for (0..ticks + 1) |t| {
            var was = self.placeNow(@intCast(t));
            if (self.tick_count == 1) self.leave(&now);
            self.processTick();
            if (self.ended) return null;
            if (self.tick_was_new_row) {
                left.* = now;
                was.order = @intCast(self.cur_order);
                was.row = @intCast(self.row);
                at = was;
            }
        }
        return at;
    }

    /// F3's body: a fresh transport, then loop `pat` from `row` (the
    /// first row of the walk — jumps land through wrapInPattern, so an
    /// out-of-range row lands on 0). The live road reaches this only
    /// through pattern_request (row 0, audio thread); callers off the
    /// audio thread may use it ONLY on a player they own exclusively —
    /// an offline render job (M39's scoped bounce). restart() wipes
    /// glance_mute and row_limit: a job writes its masks and its
    /// RowLimit AFTER this call.
    pub fn startPatternAt(self: *Player, pat: u32, row: u32) void {
        self.restart();
        self.loop_pattern = true;
        if (pat < self.mod.patterns.len) self.cur_pattern = pat;
        self.process_row = SENTINEL_ROW;
        self.break_row = row;
    }

    /// samples per tick = floor(rate * 2.5 / tempo), the REMAINDER
    /// DISCARDED — THE TICK TRUNCATES (s147, T4; internal_docs/SETTLED.md).
    /// The exact length is real-valued (IT.TXT under `Txx`: "Frames per
    /// second = 0.4*Tempo") and a mixer must hand its buffer a whole
    /// sample count, so every implementation resolves the residue
    /// somehow. We used to CARRY it, which made our average tick exact
    /// and made us the only player that does: openmpt floors per tick
    /// (measured sample-exactly, 0.0 residual over 8 files / 7 BPMs)
    /// and schismtracker's `csf_calculate_tick_length` is an integer
    /// divide with no remainder state. A tick's length is an
    /// INTEROPERABILITY contract, so we floor with them — at BPM 176
    /// the carry ran 0.12% slower than the oracle, which read as a
    /// 60 ms drift over 45 s and put a false ceiling on every
    /// correlation. `nextTickSamples` is now pure: no accumulator, so
    /// nothing here survives a restart() and nothing can drift.
    fn nextTickSamples(self: *const Player) u32 {
        return @max((self.rate * 5) / (self.tempo * 2), 1);
    }

    // ------------------------------------------------------- tick machine

    fn processTick(self: *Player) void {
        self.tick_was_new_row = false;
        if (self.tail_left != null) {
            // M39 RING: the strip (or the song, `end_tail`) is over —
            // ticks keep breathing
            // (updateVoices/sidTick/dustTick/duskTick still run, so
            // releases and tables ring), the row machine never moves
            // again. render()'s frame loop counts the tail down.
            return;
        }
        for (&self.channels) |*c| c.trigger_note = false;
        self.tick_count -= 1;
        if (self.tick_count == 0) {
            // every play of a row (original or SEx repeat) starts from base
            // speed; S6x re-applies per play ("row delay multiplied by
            // pattern delay", per the OpenMPT PatternDelays test)
            self.tick_count = self.speed;
            self.frame_delay = 0;
            self.ticks_since_row = 0;
            self.row_count -= 1;
            if (self.row_count <= 0) {
                self.row_count = 0;
                // -------- new row
                if (self.process_row == SENTINEL_ROW) {
                    if (self.loop_pattern) self.wrapInPattern() else self.incrementOrder();
                } else {
                    self.process_row +%= 1; // pattern loop to row 0 wraps via maxInt
                    if (self.process_row >= self.patternRows()) {
                        if (self.loop_pattern) self.wrapInPattern() else self.incrementOrder();
                    }
                }
                if (self.ended) return;
                self.row = self.process_row;
                // M39: the block bounce's row strip — checked exactly
                // where the VisitedMap checks, at row entry. This IS
                // loop_pattern's end law (the map is bypassed there).
                if (self.row_limit) |*rl| {
                    if (self.cur_pattern != rl.pat or
                        self.process_row != rl.expect or rl.expect > rl.last)
                    {
                        rl.limit_hit = self.frames_done;
                        if (rl.tail_frames == 0) {
                            self.endSong();
                            return;
                        }
                        self.startTail(rl.tail_frames);
                        return;
                    }
                    rl.expect +%= 1;
                }
                // render-mode song end: the visited-map law (I.3d+).
                // Checked at row entry, with the counts as they stand —
                // openmpt Visits before the row's effects run. Live
                // playback (`loop_song`, the forever law — the map is
                // wired on every Engine since XXI.d so `setLoop` can
                // switch live, and BYPASSED here) and F3 loop forever
                // as ever. `.times(n)` (XXI.d): the map's verdict is
                // waived `loops_left` times — the map restarts and the
                // repeated row plays on, libopenmpt's repeat count.
                if (!self.loop_pattern and !self.loop_song) if (self.visited) |vm| {
                    if (vm.visit(self.cur_order, self.row, &self.channels)) {
                        if (self.loops_left == 0) {
                            if (self.end_tail > 0) self.startTail(self.end_tail) else self.endSong();
                            return;
                        }
                        self.loops_left -= 1;
                        vm.reset();
                        _ = vm.visit(self.cur_order, self.row, &self.channels);
                    }
                };
                self.latchRow();
                self.tick_was_new_row = true;
                // THE RING (XXI.d): the order change, the row — the sync
                // workhorse — and the markers standing on it, all at
                // this tick's frame, before the row's cells dispatch
                if (self.cur_order != self.ev_order) {
                    self.ev_order = self.cur_order;
                    self.emit(.order, .it, 0, 0, 0);
                }
                self.emit(.row, .it, 0, 0, 0);
                self.emitMarkers();
                if (self.trace_fn != null) {
                    self.trace(.{ .kind = .row, .a = @intCast(self.cur_order & 0xFF), .b = @intCast(self.cur_pattern & 0xFF), .c = @intCast(self.row & 0xFF) });
                    for (&self.channels, 0..) |*ch, i| {
                        if (ch.cell.isEmpty()) continue;
                        self.trace(.{ .kind = .cell, .chan = @intCast(i), .note = ch.cell.note, .ins = ch.cell.ins, .a = @intFromEnum(ch.cell.volcmd), .b = ch.cell.volparam, .c = ch.cell.fx, .x = ch.cell.fxparam });
                    }
                }
                self.processRowEffects(false);
            } else {
                // -------- SEx pattern-delay repeat: same row again,
                // effects re-run, notes are NOT retriggered
                self.processRowEffects(true);
            }
        } else {
            self.ticks_since_row += 1;
            self.processLaterTick();
        }
    }

    /// The rows are over and `n` frames of ringing follow: a bounced
    /// block's (`RowLimit`), or the song's own (`end_tail`).
    fn startTail(self: *Player, n: u64) void {
        self.tail_from = self.frames_done;
        self.tail_left = n;
        // the sweep: === on every column family, once
        self.bounceReleaseAll();
        // park the stage clocks so sidTick never sees a "row coming"
        // shape again (a fetch/HR in the tail would hard-restart the
        // very release the tail exists to record)
        self.tick_count = std.math.maxInt(u32);
        self.row_count = std.math.maxInt(i32);
    }

    /// M39: the tail's one `===` sweep — every column family releases
    /// through its own road. IT voices take the key-off path (identical
    /// to a `===` cell: envelopes release, no-envelope voices fade/cut
    /// by the same law), DUST/DUSK slots their own noteOff (the racks
    /// render after the tick, so the release lands on this boundary),
    /// and the chips get an === row via sidTick's next call (the SW
    /// instrument's own release road — gate-off incl. release
    /// pointers). Job-owned players only, like row_limit itself.
    fn bounceReleaseAll(self: *Player) void {
        for (&self.channels) |*ch| {
            if (ch.v.active) self.voiceKeyOff(&ch.v);
        }
        for (&self.bg) |*v| {
            if (v.active) self.voiceKeyOff(v);
        }
        for (self.dust) |maybe| {
            if (maybe) |sl| sl.noteOff();
        }
        for (self.dusk) |maybe| {
            if (maybe) |sl| sl.releaseAll();
        }
        self.sweep_sd_off = true;
    }

    fn patternRows(self: *const Player) u32 {
        if (self.cur_pattern >= self.mod.patterns.len) return 64;
        return self.mod.patterns[self.cur_pattern].rows;
    }

    /// F3 pattern mode row wrap: jumps (Bxx/Cxx set break_row) land on
    /// their target row inside cur_pattern; plain overflow goes to 0.
    fn wrapInPattern(self: *Player) void {
        self.process_row = self.break_row;
        self.break_row = 0;
        if (self.process_row >= self.patternRows()) self.process_row = 0;
    }

    // ------------------------------------------- M7: SID channel binding

    inline fn isSidChan(self: *const Player, chan: usize) bool {
        return (self.sid_mask >> @intCast(chan)) & 1 != 0;
    }

    /// XIII: an ARMED DUST slot's column. Its cells are the SYN
    /// dialect — the synth reads them, the IT machine does not touch
    /// them (no trigger, no effects, no voice), exactly as an SD column
    /// belongs to the hybrid driver.
    inline fn isDustChan(self: *const Player, chan: usize) bool {
        return (self.dust_mask >> @intCast(chan)) & 1 != 0;
    }

    /// XIV: an ARMED DUSK slot's column — the fourth dialect. The synth
    /// reads its cells; the IT machine does not touch them.
    inline fn isDuskChan(self: *const Player, chan: usize) bool {
        return (self.dusk_mask >> @intCast(chan)) & 1 != 0;
    }

    /// One tracker tick for the DUSK slots. A note lands ON the row
    /// boundary — the same sample as the PCM note beside it.
    /// Runs right after `processTick`, so the row is latched and every
    /// transport decision is already made. XIV.f: the whole dialect
    /// dispatches now — the send letters peel off to the strip first
    /// (they are strip-level, never the synth's), `tickRow` counts the
    /// one command that counts ticks (`SDx`), and a row with ONLY an
    /// fx or vol cell reaches the slot too (a `Zxx` line and a vol
    /// swell are rows without notes).
    fn duskTick(self: *Player) void {
        // XIV.b — THE SONG'S OWN CLOCK, published every tick (dust's
        // road, one synth over): a table in `per_tick`/`per_row` mode
        // follows an `Axx`/`Txx` with nothing dialed on the patch.
        const tick_samples = @as(f64, @floatFromInt(self.rate)) * 5.0 /
            (@as(f64, @floatFromInt(@max(self.tempo, 1))) * 2.0);
        for (self.dusk) |maybe| {
            const slot = maybe orelse continue;
            slot.setClock(
                @floatFromInt(self.rate),
                tick_samples,
                @floatFromInt(@max(self.speed, 1)),
            );
        }
        // XIV.f — `SDx` counts EVERY tick, including the row's own, and
        // before the new row is handed over: a delay that expires on
        // the tick a new row latches belongs to the row that armed it
        // (dust's rule, one synth over).
        for (self.dusk) |maybe| (maybe orelse continue).tickRow();
        if (!self.tick_was_new_row) return;
        for (self.dusk, 0..) |maybe, s| {
            const slot = maybe orelse continue;
            const ci = @as(usize, rig.DUSK_BASE) + s;
            if (ci >= itf.MAX_CHANNELS) continue;
            var cell = self.channels[ci].cell;
            // XIV.f — the STRIP's own four sends (M33's letters past
            // `Z`): a DUSK slot is a strip (XIV.b+) and the letters are
            // strip-level, so they are read here and never reach the
            // synth's own vocabulary below. ONLY the letter is the
            // strip's — the rest of the cell is still the synth's: a
            // note sharing its row with a send must not die with the
            // letter (s104, m64's DUSK2 — the s99 `continue` ate
            // acid-demo2's delay-sent stabs and the golden froze the
            // loss).
            if (fxm.sendUnitOf(.it, cell.fx, cell.fxparam)) |u| {
                self.writeSend(ci, u, fxm.sendAmount(cell.fxparam));
                cell.fx = 0;
                cell.fxparam = 0;
            }
            if (cell.note == 0 and cell.ins == 0 and
                cell.fx == 0 and cell.volcmd == .none) continue;
            slot.row(duskCell(cell));
        }
    }

    /// An IT cell as DUSK reads it — the conversion lives HERE because
    /// `dusk.zig` is pure (the `synCell` rule, one synth over). THE VOL
    /// COLUMN IS VELOCITY, and only the plain `v` command is one (the
    /// `synCell` doc says why).
    fn duskCell(cell: itf.Cell) duskm.Cell {
        return .{
            .note = cell.note,
            .ins = cell.ins,
            .vel = if (cell.volcmd == .vol) @min(cell.volparam, duskm.VEL_MAX) else null,
            .fx = cell.fx,
            .param = cell.fxparam,
        };
    }

    /// One tracker tick for the DUST slots. A note lands ON the row
    /// boundary — the same sample as the PCM note beside it — and the
    /// only thing that happens ahead of it is XIII.d's HARD RESTART,
    /// which peeks the coming row exactly as `sidTick` does for the
    /// chips and hands each slot its window so the ATTACK, not the
    /// restart, lands on the beat.
    ///
    /// Runs right after `processTick`, so the row is latched and every
    /// transport decision is already made.
    fn dustTick(self: *Player) void {
        // XIII.b — THE SONG'S OWN CLOCK, published every tick: a table in
        // `per_tick`/`per_row` mode is measured against it, so it follows
        // an `Axx`/`Txx` without anything being dialed on the patch. This
        // is the EXACT real-valued tick, not the transport's floored one
        // (s147, THE TICK TRUNCATES): a rate handed to a table engine,
        // never an accumulator, so the up-to-one-sample difference cannot
        // build up inside a note. Aligning the two would move the DUST and
        // DUSK baselines for something inaudible — SETTLED names it a
        // shelf, and duskTick's clock is the same number.
        const tick_samples = @as(f64, @floatFromInt(self.rate)) * 5.0 /
            (@as(f64, @floatFromInt(@max(self.tempo, 1))) * 2.0);
        for (self.dust) |maybe| {
            const slot = maybe orelse continue;
            slot.setClock(
                @floatFromInt(self.rate),
                tick_samples,
                @floatFromInt(@max(self.speed, 1)),
            );
        }
        self.dustRestartPeek(tick_samples);
        // XIII.e — THE ONE COMMAND THAT COUNTS TICKS. `SDx` holds a
        // whole cell back, and this is the tick it counts; every other
        // slot answers instantly and this call does nothing at all.
        // It runs on EVERY tick, including the row's own, and before
        // the new row is handed over — a delay that expires on the tick
        // a new row latches belongs to the row that armed it.
        for (self.dust) |maybe| (maybe orelse continue).tickRow();
        if (!self.tick_was_new_row) return;
        for (self.dust, 0..) |maybe, s| {
            const slot = maybe orelse continue;
            const ci = @as(usize, rig.DUST_BASE) + s;
            if (ci >= itf.MAX_CHANNELS) continue;
            var cell = self.channels[ci].cell;
            // XIII.e — the STRIP's own four sends, on a SYN column at
            // last (M33's letters past `Z`). They are strip-level and
            // dialect-independent, so they are read here and never
            // reach the synth's own vocabulary below. ONLY the letter
            // is the strip's — the rest of the cell still dispatches
            // (s104: the DUSK twin of this `continue` ate every note
            // that shared its row with a send letter).
            if (fxm.sendUnitOf(.it, cell.fx, cell.fxparam)) |u| {
                self.writeSend(ci, u, fxm.sendAmount(cell.fxparam));
                cell.fx = 0;
                cell.fxparam = 0;
            }
            if (cell.note == 0 and cell.ins == 0 and
                cell.fx == 0 and cell.volcmd == .none) continue;
            slot.row(synCell(cell));
        }
    }

    /// An IT cell as the synth reads it (§5.2 — the SYN dialect). The
    /// conversion lives HERE because `dust.zig` is pure: it never learns
    /// what an `itf.Cell` is, exactly as `swvoice` never learns what a
    /// pattern is.
    ///
    /// THE VOL COLUMN IS VELOCITY, 0..64 — and only the plain `v`
    /// command is one. IT's nine other volume commands are pan slides
    /// and volume slides that belong to a PCM voice; a SYN cell has
    /// none, so they read as "no velocity here" rather than as a number
    /// that would mean something else.
    fn synCell(cell: itf.Cell) dustm.SynCell {
        return .{
            .note = cell.note,
            .ins = cell.ins,
            .vel = if (cell.volcmd == .vol) @min(cell.volparam, dustm.VEL_MAX) else null,
            .fx = cell.fx,
            .param = cell.fxparam,
        };
    }

    /// XIII.d — THE HARD RESTART'S LOOKAHEAD. `tick_count` is how many
    /// ticks are left of this row INCLUDING the one just entered, so the
    /// next row is exactly that many tick-lengths away; `peekNextPosition`
    /// says which row that is (the same read-only mirror the chips' own
    /// two-tick spread has used since M6 — all IT control flow is decided
    /// on row tick 0, which is what makes the peek exact). Each armed
    /// slot is told the distance and decides for itself how much of it to
    /// spend, in samples.
    ///
    /// A NOTE, not a marker: `===`/`~~~`/`^^^` end a note, and there is
    /// nothing to hard restart INTO.
    fn dustRestartPeek(self: *Player, tick_samples: f64) void {
        if (self.row_count > 1) return; // an SEx repeat is not a new row
        const until = @as(f64, @floatFromInt(self.tick_count)) * tick_samples;
        // the cheap question first: does ANY armed slot want a window
        // this close? A patch with `hard restart off` never peeks.
        var want = false;
        for (self.dust) |maybe| {
            const slot = maybe orelse continue;
            if (slot.wantsRestart()) {
                want = true;
                break;
            }
        }
        if (!want) return;
        const np = self.peekNextPosition() orelse {
            for (self.dust) |maybe| (maybe orelse continue).cancelRestart();
            return;
        };
        if (np.pattern >= self.mod.patterns.len) return;
        const pat = &self.mod.patterns[np.pattern];
        for (self.dust, 0..) |maybe, s| {
            const slot = maybe orelse continue;
            const ci = @as(usize, rig.DUST_BASE) + s;
            if (ci >= itf.MAX_CHANNELS) continue;
            const cell = pat.at(np.row, ci);
            // XIII.e — A GLIDE IS NOT AN ARRIVAL. `Gxx` names a
            // DESTINATION, not a trigger: nothing retriggers, so there
            // is nothing to restart into, and spending the window would
            // kill the very note the glide is carrying. (Measured: the
            // corpus file's glide went silent until this guard existed.)
            if (cell.note == 0 or cell.note > 120 or cell.fx == dustm.FX_G) {
                slot.cancelRestart();
                continue;
            }
            // XIII.e — A DELAYED NOTE IS STILL A NOTE, just later.
            // `SDx` moves it x ticks off the row, so the window is
            // counted back from where it will actually land: the peek
            // knows the distance in ticks and the tick in samples, and
            // the restart stays exactly as long as it was dialed.
            var until_here = until;
            if (cell.fx == dustm.FX_S and (cell.fxparam >> 4) == dustm.S_DELAY) {
                until_here += @as(f64, @floatFromInt(cell.fxparam & 0xF)) * tick_samples;
            }
            slot.armRestart(until_here);
        }
    }

    /// One tracker tick for the SID channels: SID-Wizard's tick-role
    /// spread (fetch+HR / HR / note start) run against the row grid, two
    /// ticks EARLY so notes land on the row boundary, tight with PCM
    /// (see swhybrid.zig header). Runs right after processTick, so row
    /// latches and all transport decisions are already made.
    /// Every live chip runs the SAME schedule off the SAME row clock —
    /// the stage flags below are the tick's shape, not one chip's state,
    /// so they are decided once and handed to each chip with its own
    /// three cells. That is also what keeps a two-chip rig phase-locked:
    /// chip 2's note start lands on the identical sample boundary as
    /// chip 1's, because there is only one clock in the building.
    ///
    /// TIGHT (XXXV.3b) looks a tick further: from three ticks before the
    /// row on, each voice gets the row's cells and decides for its own note
    /// whether it makes the same calls one tick sooner (swhybrid.zig).
    fn sidTick(self: *Player) void {
        if (self.sweep_sd_off) {
            // M39: the tail's === row rides this tick's one hybrid call
            self.sweep_sd_off = false;
            for (self.sids) |maybe| {
                if (maybe) |hs| {
                    var in = swhy.TickIn{ .new_row = true };
                    in.row = @splat(.{ .note = swhy.NOTE_OFF });
                    hs.tick(&in);
                }
            }
            return;
        }
        // stage scheduling: fetch 2 ticks before the next NEW row (SEx
        // repeat boundaries don't retrigger), HR again 1 tick before.
        // Short rows (speed <= 2) compress the spread into what exists.
        var want_fetch = false;
        var fetch_mask: u8 = 2;
        var hr1 = false;
        const new_row = self.tick_was_new_row;
        if (new_row) self.sid_fetch_armed = false;
        if (self.row_count <= 1) {
            const until = self.tick_count;
            if (until == 2 and !self.sid_fetch_armed) {
                want_fetch = true;
            } else if (until == 1) {
                if (self.sid_fetch_armed) {
                    hr1 = true;
                } else {
                    want_fetch = true;
                    fetch_mask = 3;
                }
            }
        }
        const peek = if (want_fetch) self.peekNextPosition() else null;
        if (want_fetch and peek != null) self.sid_fetch_armed = true;
        const until: u8 = if (self.row_count <= 1) @intCast(@min(self.tick_count, 255)) else 255;
        const tight = if (self.tight) |t| t.load(.monotonic) else false;
        const ahead = if (until <= 3 and (tight or self.sidUnderway())) self.peekAhead() else null;

        for (self.sids, 0..) |maybe, ci| {
            const hs = maybe orelse continue;
            var in = swhy.TickIn{ .hr1 = hr1, .fetch_mask = fetch_mask, .tight = tight, .until = until };
            const map = &self.sid_voice_chan[ci];
            if (new_row) {
                in.new_row = true;
                for (0..3) |v| {
                    const c = map[v];
                    if (c >= itf.MAX_CHANNELS) continue;
                    const ch = &self.channels[c];
                    in.row[v] = sdRowIn(ch.cell, ch.note_delay);
                }
            }
            if (peek) |np| {
                const pat = &self.mod.patterns[np.pattern];
                var cells: [3]swhy.RowIn = @splat(.{});
                for (0..3) |v| {
                    const c = map[v];
                    if (c >= itf.MAX_CHANNELS) continue;
                    cells[v] = sdRowIn(pat.at(np.row, c), 0);
                }
                in.fetch = cells;
            }
            if (ahead) |np| {
                const pat = &self.mod.patterns[np.pattern];
                var cells: [3]swhy.RowIn = @splat(.{});
                for (0..3) |v| {
                    const c = map[v];
                    if (c >= itf.MAX_CHANNELS) continue;
                    const cell = pat.at(np.row, c);
                    // SDx as `processRowEffects` reads it (SD0 is SD1)
                    const sdx = cell.fx == fxIdx('S') and cell.fxparam >> 4 == 0xD;
                    cells[v] = sdRowIn(cell, if (sdx) @max(cell.fxparam & 0xF, 1) else 0);
                }
                in.ahead = cells;
            }
            hs.tick(&in);
        }
    }

    fn sidUnderway(self: *const Player) bool {
        for (self.sids) |maybe| if (maybe) |hs| if (hs.underway()) return true;
        return false;
    }

    /// The coming row for the notes that start BEFORE it (TIGHT): none where
    /// the song ends, and none behind a bounced block. The restart of today's
    /// road runs for the row behind a block all the same, as it always did.
    fn peekAhead(self: *const Player) ?NextPos {
        const np = self.peekNextPosition() orelse return null;
        if (self.row_limit) |rl| {
            if (np.pattern != rl.pat or np.row != rl.expect or rl.expect > rl.last) return null;
        }
        return np;
    }

    /// An SD cell as the hybrid driver's RowIn: note/ins verbatim, the
    /// SW-in-IT dialect fx DECODED (fx=$17 escape -> the small-FX byte;
    /// big-FX -> fx+param verbatim — sdfx.decodeSdFx is the one
    /// decoder display and playback share). The excluded tempo bytes
    /// ($10-$15, $1D/$1E) pass through verbatim too: the hybrid no-ops
    /// their EFFECT but the HR carry compare still reads the byte,
    /// exactly like the real player would.
    fn sdRowIn(cell: itf.Cell, delay: u8) swhy.RowIn {
        var r = swhy.RowIn{ .note = cell.note, .ins = cell.ins, .delay = delay };
        switch (sdfx.decodeSdFx(cell)) {
            // a DUET send is not a SW byte: the room hears it (M33,
            // processRowEffects), the chip never does
            .none, .duet => {},
            .big => |b| {
                r.fx = b.fx;
                r.val = b.val;
            },
            .small => |s| r.fx = s,
        }
        return r;
    }

    pub const NextPos = struct { pattern: u32, row: u32 };

    /// Where will the next row latch? Read-only mirror of the new-row
    /// path in processTick + incrementOrder. null = the song ends there
    /// (or the order walk is corrupt). All IT control flow (Bxx/Cxx/SBx)
    /// is decided on row tick 0, so from any later tick of a row the
    /// answer is exact — that is what makes the two-tick hard-restart
    /// lookahead safe.
    /// null out a peeked position the visited map would refuse — the
    /// lookahead must never announce a row that will not play
    fn peekGuard(self: *const Player, order: u32, pos: NextPos) ?NextPos {
        // the map speaks only under the once/times law (XXI.d: it is
        // wired on every Engine, bypassed while looping forever)
        if (!self.loop_song) if (self.visited) |vm| {
            // ... and a verdict `.times` will waive is not an end
            if (self.loops_left == 0 and vm.wouldEnd(order, pos.row, &self.channels)) return null;
        };
        return pos;
    }

    pub fn peekNextPosition(self: *const Player) ?NextPos {
        var row: u32 = undefined;
        if (self.process_row == SENTINEL_ROW) {
            row = self.break_row;
        } else {
            const nr = self.process_row +% 1; // pattern-loop wrap via maxInt
            if (nr < self.patternRows()) {
                return self.peekGuard(self.cur_order, .{ .pattern = self.cur_pattern, .row = nr });
            }
            row = self.break_row;
        }
        // F3 pattern mode: mirror wrapInPattern — same pattern always
        if (self.loop_pattern) {
            return .{
                .pattern = self.cur_pattern,
                .row = if (row >= self.patternRows()) 0 else row,
            };
        }
        // mirror of incrementOrder's walk, without state changes
        const span = self.mod.patternSpan();
        var order = self.process_order;
        var guard: usize = 0;
        while (true) {
            guard += 1;
            if (guard > self.mod.orders.len + 2) return null;
            order += 1;
            if (order >= self.mod.orders.len) {
                if (!self.loop_song and self.visited == null) return null;
                order = -1;
                continue;
            }
            const o = self.mod.orders[@intCast(order)];
            switch (o) {
                0xFE => continue, // +++
                0xFF => {
                    if (!self.loop_song and self.visited == null) return null;
                    order = -1;
                    continue;
                },
                else => {
                    if (o >= span) continue; // out of range = +++ (C5a)
                    const rows = self.mod.patterns[o].rows;
                    return self.peekGuard(@intCast(order), .{
                        .pattern = o,
                        .row = if (row >= rows) 0 else row,
                    });
                },
            }
        }
    }

    fn endSong(self: *Player) void {
        self.ended = true;
        self.ended_atomic.store(true, .release);
        // an ended song is not playing — said HERE, not at the head of
        // the next render: a host that asks `ended()` before every
        // render (the C ABI) never makes that call, and a `seek` after
        // the end would play from the parked row instead of parking
        // (s134; the head's store below stays, harmless)
        self.playing.store(false, .release);
        self.emit(.song_end, .it, 0, 0, 0);
    }

    // ------------------------------------------------- THE EVENT RING (XXI.d)

    inline fn stamp(self: *const Player) u64 {
        return self.clock_base + self.tick_frame;
    }

    /// One event at the transport's current position and this tick's
    /// frame. A null ring costs one load.
    fn emit(self: *Player, kind: events.Kind, dialect: events.Dialect, chan: u8, a: u8, b: u8) void {
        const r = self.events orelse return;
        r.push(.{
            .frame = self.stamp(),
            .kind = kind,
            .dialect = dialect,
            .channel = chan,
            .tick = @intCast(@min(self.ticks_since_row, 255)),
            .order = @intCast(@min(self.cur_order, 0xFFFF)),
            .pattern = @intCast(@min(self.cur_pattern, 0xFFFF)),
            .row = @intCast(@min(self.row, 0xFFFF)),
            .a = a,
            .b = b,
        });
    }

    /// THE MARKERS standing on the row just entered: the table read
    /// live (the count once), each one a `.marker` event carrying its
    /// column and its value.
    fn emitMarkers(self: *Player) void {
        if (self.events == null) return;
        const table = self.markers orelse return;
        const n = (self.n_markers orelse return).load(.acquire);
        for (table[0..@min(n, events.MAX_MARKERS)]) |m| {
            if (m.pattern == self.cur_pattern and m.row == self.row)
                self.emit(.marker, .it, m.chan, @truncate(m.value), @truncate(m.value >> 8));
        }
    }

    /// THE SD HOOK (swhybrid's `EventFn`): the driver's decision at a
    /// cell, mapped back to its pattern channel through the voice map.
    pub fn sdEvent(ctx: *anyopaque, chip: u8, voice: u8, ev: swhy.Ev) void {
        const self: *Player = @ptrCast(@alignCast(ctx));
        if (chip >= rig.MAX_SIDS or voice >= 3) return;
        const ch = self.sid_voice_chan[chip][voice];
        if (ch >= itf.MAX_CHANNELS) return;
        self.emit(switch (ev.kind) {
            .note_on => .note_on,
            .note_off => .note_off,
            .effect => .effect,
        }, .sd, ch, ev.a, ev.b);
    }

    /// THE DUST HOOK (dust's `EventFn`): slot s IS channel DUST_BASE+s.
    pub fn dustEvent(ctx: *anyopaque, slot: u8, ev: dustm.Ev) void {
        const self: *Player = @ptrCast(@alignCast(ctx));
        self.emit(switch (ev.kind) {
            .note_on => .note_on,
            .note_off => .note_off,
            .effect => .effect,
            .volcol => .volcol,
        }, .dust, @intCast(rig.DUST_BASE + @as(usize, slot)), ev.a, ev.b);
    }

    /// THE DUSK HOOK, one bank over.
    pub fn duskEvent(ctx: *anyopaque, slot: u8, ev: duskm.Ev) void {
        const self: *Player = @ptrCast(@alignCast(ctx));
        self.emit(switch (ev.kind) {
            .note_on => .note_on,
            .note_off => .note_off,
            .effect => .effect,
            .volcol => .volcol,
        }, .dusk, @intCast(rig.DUSK_BASE + @as(usize, slot)), ev.a, ev.b);
    }

    /// THE CO-PLAY SW HOOK (swplayer's `EventFn`): the SWM transport
    /// fires from this player's tick spans, so the stamp is this tick's
    /// (or the sub-call's) — the SW numbers ride in the position fields.
    pub fn swEvent(ctx: *anyopaque, ev: swpl.Ev) void {
        const self: *Player = @ptrCast(@alignCast(ctx));
        const r = self.events orelse return;
        r.push(.{
            .frame = self.stamp(),
            .kind = switch (ev.kind) {
                .row => .row,
                .note_on => .note_on,
                .note_off => .note_off,
                .effect => .effect,
            },
            .dialect = .sw,
            .channel = ev.track,
            .tick = 0,
            .order = ev.seq,
            .pattern = ev.ptn,
            .row = ev.row,
            .a = ev.a,
            .b = ev.b,
        });
    }

    fn incrementOrder(self: *Player) void {
        self.process_row = self.break_row;
        self.break_row = 0;
        const span = self.mod.patternSpan();
        var guard: usize = 0;
        while (true) {
            guard += 1;
            if (guard > self.mod.orders.len + 2) {
                self.endSong();
                return;
            }
            self.process_order += 1;
            if (self.process_order >= self.mod.orders.len) {
                // with a visited map wired, the render WRAPS like IT does
                // and the map decides the end — carried SBx counts make
                // extra passes legal (sbx-priority.it plays five)
                if (!self.loop_song and self.visited == null) {
                    self.endSong();
                    return;
                }
                self.loops += 1;
                self.emit(.song_loop, .it, 0, @intCast(@min(self.loops, 255)), 0);
                self.process_order = -1;
                continue;
            }
            const o = self.mod.orders[@intCast(self.process_order)];
            switch (o) {
                0xFE => continue, // +++
                0xFF => { // --- end marker
                    if (!self.loop_song and self.visited == null) {
                        self.endSong();
                        return;
                    }
                    self.loops += 1;
                    self.emit(.song_loop, .it, 0, @intCast(@min(self.loops, 255)), 0);
                    self.process_order = -1;
                    continue;
                },
                else => {
                    // THE ORDER LIST'S OUT-OF-RANGE ENTRY (C5a): a byte
                    // at or past the song's pattern span names a pattern
                    // that is not in the file, and it is SKIPPED — `+++`
                    // in every way but its spelling. ITTECH says only
                    // "valid values are from 0->199" and stops; the law
                    // is openmpt's, measured (tests/corpus/inst/
                    // order-oor.it), and it does not branch on the
                    // tracker stamp. We used to play such an entry as an
                    // empty 64-row pattern, because THE SLOT LAW makes
                    // every one of the 256 slots exist and this guard
                    // asked `patterns.len` — a test that can never fire.
                    // `green azid.it` ran 30.65 s long on six of them.
                    if (o >= span) continue;
                    self.cur_order = @intCast(self.process_order);
                    self.cur_pattern = o;
                    // NOTE: per-channel patloop state deliberately
                    // CARRIES across patterns and orders (IT law — see
                    // the Channel field comment). Only restart() clears.
                    break;
                },
            }
        }
        if (self.process_row >= self.patternRows()) self.process_row = 0;
    }

    fn latchRow(self: *Player) void {
        self.latchSilent();
        const pat = &self.mod.patterns[self.cur_pattern];
        for (&self.channels, 0..) |*ch, i| {
            // A SWITCHED-OFF SLOT'S COLUMN IS EMPTY, here and so everywhere
            // below: its bytes are another dialect's, and as IT's they would
            // jump, or change the song's speed (XXXV.7)
            ch.cell = if (self.silent >> @intCast(i) & 1 != 0) .{} else pat.at(self.row, i);
            ch.note_delay = 0;
            ch.toneporta = false;
        }
    }

    /// The border counts from this row on. A note that rings in a column that
    /// goes silent ends here, as every ended note does: nothing in the column
    /// would ever end it.
    fn latchSilent(self: *Player) void {
        const now = self.silentNow();
        const gone = now & ~self.silent;
        self.silent = now;
        if (gone == 0) return;
        for (&self.channels, 0..) |*ch, i| {
            if (gone >> @intCast(i) & 1 != 0 and ch.v.active) self.endVoice(&ch.v);
        }
        for (&self.bg) |*v| {
            if (v.active and v.host_chan < itf.MAX_CHANNELS and gone >> @intCast(v.host_chan) & 1 != 0) self.endVoice(v);
        }
    }

    /// The columns that hold no samples and that nothing drives, as the word
    /// says it now.
    fn silentNow(self: *const Player) u64 {
        const w = self.no_samples orelse return 0;
        return w.load(.monotonic) & ~self.drivenMask();
    }

    fn drivenMask(self: *const Player) u64 {
        return self.sid_mask | self.dust_mask | self.dusk_mask;
    }

    // --------------------------------------------------------- row (tick0)

    fn processRowEffects(self: *Player, repeat: bool) void {
        self.pending_break = null;
        self.pending_jump = null;
        self.pending_loop = null;

        for (&self.channels, 0..) |*ch, ci| {
            const cell = ch.cell;
            // XIII: a SYN cell belongs to DUST (dustTick). Its fx
            // column is the synth's own vocabulary (XIII.e), so not one
            // byte of it may reach the IT effect machine — the guard is
            // AHEAD of the SDx latch below, or an `S`-shaped DUST byte
            // would arm a note delay on a channel that has no voice.
            if (self.isDustChan(ci)) continue;
            // XIV: a DUSK cell belongs to DUSK (duskTick), same law.
            if (self.isDuskChan(ci)) continue;

            // AN EMPTY MAP SLOT EATS THE WHOLE CELL (s148, XXVI.b).
            // In INSTRUMENT MODE, a cell that carries an instrument
            // number whose note-map slot holds NO SAMPLE is ignored
            // ENTIRELY — the note, the volume column and the effect
            // column, jumps and tempo changes included. The slot asked
            // for is the cell's own note, or, when the cell has no note
            // of its own, the channel's LAST NOTE, which is why a bare
            // instrument number keeps landing in the same hole row
            // after row.
            //
            // ITTECH.TXT does not carry this: all it says of the
            // Note-Sample/Keyboard Table is "sample ranges from 1-99,
            // 0=no sample" (:159), and IT.TXT is silent too. It is IT's
            // own replay behaviour, and schismtracker — the read-only
            // tiebreaker — implements it with the comment "probably the
            // single biggest WTF replayer bug in Impulse Tracker".
            // openmpt's NoMapEffects.it is built to prove it: its row 0
            // is a bare instrument number pointing at an all-empty map,
            // plus a `B00`. Honouring that jump sent us to order 0, the
            // loop detector saw a repeat and ENDED THE SONG — 0.5 s of
            // the 9.375 s the file plays, and its own message says "The
            // pattern should play all the way through, with no tempo
            // changes".
            if (!self.isSidChan(ci) and self.mod.flags.instruments and
                cell.ins != 0 and cell.ins <= self.mod.instruments.len)
            {
                // The note column WINS whatever is in it: a note-off,
                // a cut or a fade is not a NOTE, so a cell carrying one
                // survives the guard even when the channel's remembered
                // note would have fallen in a hole — NoMapEffects rows
                // 09 (`=== 02`) and 0A (`~~~ 02`) are exactly that pair,
                // and their `JCC` is meant to run.
                const want: u8 = if (cell.note != 0) cell.note else ch.last_note;
                const ins = &self.mod.instruments[cell.ins - 1];
                const mapped_smp = if (want >= 1 and want <= 120)
                    ins.note_map[want - 1].sample
                else
                    1; // not a note: the cell survives
                // AND THE SLOT HAS TO BE ONE SOMEBODY FILLED IN. schism
                // asks `instruments[instr] != NULL`; under DUET's SLOT
                // LAW every slot exists and a born-blank one maps every
                // note to sample 0, so without this an instrument
                // number nobody has written yet would eat the effect
                // column of the row it is typed on — and openmpt's
                // InstrumentNumberChange.it, whose row 2 names slot 99
                // of a three-instrument file, would lose that cell.
                // `isBlank` is the scan, so it is asked LAST and only
                // about a cell the map has already condemned.
                if (mapped_smp == 0 and !ins.isBlank()) {
                    ch.last_note = want; // remembered, per the rule above
                    ch.pending_smp = cell.ins; // and so is the instrument
                    ch.hole_ins = true; // ... with no sample (noteOn)
                    // Later ticks re-read `ch.cell`, so the columns are
                    // cleared here and not merely skipped — otherwise a
                    // multi-tick effect would run from tick 1 on.
                    ch.cell.volcmd = .none;
                    ch.cell.volparam = 0;
                    ch.cell.fx = 0;
                    ch.cell.fxparam = 0;
                    continue;
                }
            }

            // SDx note delay: defer everything about this cell — and on
            // EVERY play of the row, SEx's repetitions included (s158-d,
            // XXVII.d/3). IT.TXT: "Any data - note, sample/instrument or
            // volume in the channel will not be interpreted until x
            // frames into the row", and a repetition is a play of the
            // row, so a delayed note is re-triggered x frames into each
            // one while an undelayed note is not (PatternDelay-NoteDelay).
            if (cell.fx == fxIdx('S') and cell.fxparam >> 4 == 0xD) {
                // SD0 IS SD1 (s158-d, XXVII.d/4): no text says so;
                // openmpt and Schism both start an SD0 note one tick
                // into the row, measured with and without SEx around it
                ch.note_delay = @max(cell.fxparam & 0xF, 1);
                continue;
            }

            // SD columns store the SW-in-IT dialect: the hybrid driver
            // executes those bytes (sidTick), and only the IT TIME family
            // still reads as IT — $13 Sxx (SDx above feeds RowIn.delay;
            // SEx/SBx row flow) and $14 Txx, both excluded from the SW
            // vocabulary on principle (IT owns time). Anything else would
            // collide: dialect $01/$02/$03 are IT Axx/Bxx/Cxx.
            if (self.isSidChan(ci)) {
                // ... and DUET's own four (M33), which are neither: the
                // dialect's bytes for them are the SW player's DEAD
                // aliases, so nothing about them reaches the chip.
                if (fxm.sendUnitOf(.sd, cell.fx, cell.fxparam)) |u|
                    self.writeSend(ci, u, fxm.sendAmount(cell.fxparam));
                if (!sdTimeFx(cell.fx)) continue;
            }

            // tone portamento flags before trigger
            ch.toneporta = (cell.fx == fxIdx('G') or cell.fx == fxIdx('L') or
                cell.volcmd == .tone_porta);

            self.latchRowMemories(ch);
            // SID channels: notes belong to the hybrid driver (sidTick)
            if (!repeat and !self.isSidChan(ci)) self.triggerCell(ch);
            // AN SEx REPETITION IS NOT A NOTE START (s158-d, XXVII.d/2).
            // ITTECH's flow chart sends a repetition — tick counter out,
            // row counter not yet 0 — to "Call update-effects for each
            // channel", the box a non-row tick takes. The volume column
            // is the note start's (its set / pan / FINE slides run at
            // the start, its slides after it), so on a repetition it
            // runs as a later tick: a fine slide once per row, never
            // on SEx's extra "first ticks" (FineVolColSlide.it).
            self.handleVolColAt(ch, true, !repeat);
            self.handleEffect(ch, true);
        }

        // END-OF-ROW ARBITRATION (openmpt HandleNextRow, the IT law).
        // A break/jump wins unless a loop jump was requested this row —
        // and a jump that SURVIVED (it was right of the last SBx, or no
        // SBx jumped) beats the loop too. Cxx alone loses to the loop
        // and is DISCARDED; it fires on the expiry pass, when no jump
        // happens. Pinned by LoopBreak.it / sbx-priority.it / the
        // patloop corpus.
        const do_loop = self.pending_loop != null;
        const do_break = self.pending_break != null;
        const do_jump = self.pending_jump != null;
        if ((do_break or do_jump) and (!do_loop or do_jump)) {
            if (self.pending_jump) |ord| {
                // an out-of-range order wraps to the restart position
                // through incrementOrder's walk; loop counts are KEPT
                // (kITPatternLoopBreak — gm-trippy01.it)
                self.process_order = @as(i32, ord) - 1;
            } // Cxx alone targets the natural next order
            self.break_row = if (self.pending_break) |br| br else 0;
            self.process_row = SENTINEL_ROW;
        } else if (do_loop) {
            const target = self.pending_loop.?;
            self.emit(.pattern_loop, .it, 0, @intCast(@min(target, 255)), 0);
            if (target >= self.patternRows()) {
                // a target carried past this pattern's end means
                // "continue with the next order, row 0"
                // (LoopStartAfterPatternEnd.it)
                self.break_row = 0;
                self.process_row = SENTINEL_ROW;
            } else {
                // next row = target (the +1 in the new-row path wraps)
                self.process_row = target -% 1;
            }
        }
    }

    fn processLaterTick(self: *Player) void {
        for (&self.channels, 0..) |*ch, ci| {
            if (self.isDustChan(ci)) continue; // SYN cells are DUST's
            if (self.isDuskChan(ci)) continue; // DUSK cells are DUSK's
            // pending SDx trigger (SID channels: the hybrid driver runs
            // its own SDx countdown from the row-tick handoff)
            if (ch.note_delay != 0 and ch.note_delay == self.ticks_since_row) {
                ch.note_delay = 0;
                if (!self.isSidChan(ci)) {
                    // the row start's flag, set here because the SDx
                    // latch skipped it: a delayed note beside a Gxx /
                    // vol-col g is a glide target, not a retrigger
                    ch.toneporta = (ch.cell.fx == fxIdx('G') or ch.cell.fx == fxIdx('L') or
                        ch.cell.volcmd == .tone_porta);
                    self.latchRowMemories(ch);
                    self.triggerCell(ch);
                    self.handleVolCol(ch, true); // cell's vol applies at trigger
                }
                continue;
            }
            // ... AND BEFORE THE DELAY TICK THE CELL DOES NOTHING
            // (s158-d, XXVII.d/5). IT.TXT, SDx: "Any data - note,
            // sample/instrument or volume in the channel will not be
            // interpreted until x frames into the row" — so no slide,
            // no porta, no vibrato runs on the ticks before it, and a
            // delay that never arrives (x >= speed) leaves the whole
            // cell unread (SlideDelay.it). SID channels keep their own
            // countdown in the hybrid driver.
            if (ch.note_delay != 0 and !self.isSidChan(ci)) continue;
            // SD cells are dialect, not IT effects (see processRowEffects)
            if (self.isSidChan(ci) and !sdTimeFx(ch.cell.fx)) continue;

            self.handleVolCol(ch, false);
            self.handleEffect(ch, false);
        }
    }

    /// IT initializes effect memories once per row, before effects run.
    /// Porta family in this exact order (DoubleSlide.it):
    /// Gxx -> vol-col g -> vol-col e/f -> Exx/Fxx. Vol-col e/f parameters
    /// are stored as x*4 — that is why e01 ≡ E04 (VolColMemory.it).
    fn latchRowMemories(self: *Player, ch: *Channel) void {
        const cell = ch.cell;
        // TWO MEMORIES, LINKED (s162, XXVII.c — DoubleSlide.it's rows
        // 09-13). The glide's (`mem_g`) and the slides' (`mem_porta`)
        // are separate; without Compatible Gxx each write is COPIED into
        // the other, in this order — except that a volume-column e/f does
        // not rewrite the glide's when the effect column is a G or L on
        // the same row (`f01 G00` glides at G's rate and slides at 4).
        // Schism's source (read), both players on the file. One shared
        // memory had `f01` replace G's rate, 70-230 cents flat there.
        const link = !self.mod.flags.compat_gxx;
        const fx_glide = cell.fx == fxIdx('G') or cell.fx == fxIdx('L');
        if (fx_glide) {
            const p: u8 = if (cell.fx == fxIdx('G')) cell.fxparam else 0;
            if (p != 0) ch.mem_g = p else if (link) ch.mem_g = ch.mem_porta;
            if (link) ch.mem_porta = ch.mem_g;
        }
        if (cell.volcmd == .tone_porta) {
            if (cell.volparam != 0) ch.mem_g = tables.vc_portamento[@min(cell.volparam, 9)];
            if (link) ch.mem_porta = ch.mem_g;
        }
        if ((cell.volcmd == .porta_down or cell.volcmd == .porta_up) and cell.volparam != 0) {
            ch.mem_porta = cell.volparam * 4;
            if (link and !fx_glide) ch.mem_g = ch.mem_porta;
        }
        if ((cell.fx == fxIdx('E') or cell.fx == fxIdx('F')) and cell.fxparam != 0) {
            ch.mem_porta = cell.fxparam;
            if (link) ch.mem_g = ch.mem_porta;
        }
        // vol-col a/b/c/d share one memory, separate from Dxy; it latches
        // even when the slide can't run this row (e.g. speed 1)
        switch (cell.volcmd) {
            .fine_vol_up, .fine_vol_down, .vol_slide_up, .vol_slide_down => {
                if (cell.volparam != 0) ch.mem_vc_vol = cell.volparam;
            },
            else => {},
        }
    }

    // ------------------------------------------------------- note trigger

    /// I.2e — pitch-pan separation + the random swings + the envelope
    /// dot's serial, drawn ONCE at trigger and frozen on the voice.
    /// SHARED by the pattern trigger (noteOn) and the JAM path: a jam
    /// note must sound exactly like the trigger it previews, dot
    /// included — the first live session found the dot dark because
    /// jam voices skipped the stamping. PPS uses the MAPPED note
    /// (schism translates through the map before its PPS block):
    /// delta = (note0 - PPC) * PPS / 2 on the 0..256 scale = /8 on
    /// ours. RV offsets the combined sample x instrument gv term by
    /// floor(d * RV% * iv); RP is d * RP on our 0..64 pan scale
    /// (schism: d * RP * 4 on 0..256). Draw order (vol, then pan) is
    /// FIXED — the seed is deterministic and the sequence is part of
    /// the render.
    /// I.3d — the IT resonant lowpass, schism-verified
    /// (player/filters.c): cutoff 0..127 scaled by the MODIFIER (the
    /// filter envelope's -256..256; 256 is the NO-ENVELOPE neutral,
    /// i.e. the envelope's top equals no envelope and can only CLOSE
    /// from there), resonance through the documented damping curve
    /// 10^(-3r/320). A NEW note with resonance 0 and the cutoff fully
    /// open DISABLES the filter; the same combination MID-note keeps
    /// the last coefficients running (the Z7F-next-to-a-note rule).
    /// Coefficients are f64 math stored f32, recomputed at tick
    /// boundaries only; `reset` zeroes the delay line (trigger, or
    /// the filter engaging from off).
    fn voiceFilterSetup(
        self: *const Player,
        v: *Voice,
        newnote: bool,
        reset: bool,
        modifier: i32,
    ) void {
        const c: i32 = @min(
            @divTrunc(@as(i32, v.cutoff) * (modifier + 256), 256),
            255,
        );
        const res: u8 = v.resonance & 127;
        if (res == 0 and c >= 254) {
            if (newnote) v.flt_on = false;
            return;
        }
        v.flt_on = true;
        const rate: f64 = @floatFromInt(self.rate);
        // 110 Hz * 2^(c/48 + 1/4) — the IT cutoff curve
        var fc = 110.0 * std.math.pow(f64, 2.0, @as(f64, @floatFromInt(c)) / 48.0 + 0.25);
        if (fc > rate / 2.0) fc = rate / 2.0;
        const r = rate / (2.0 * std.math.pi * fc);
        const dmp = std.math.pow(f64, 10.0, -3.0 * @as(f64, @floatFromInt(res)) / 320.0);
        const d = dmp * r + dmp - 1.0;
        const e = r * r;
        const g = 1.0 / (1.0 + d + e);
        v.flt_a0 = @floatCast(g);
        v.flt_b0 = @floatCast((d + e + e) * g);
        v.flt_b1 = @floatCast(-e * g);
        if (reset) v.flt_y = .{ .{ 0, 0 }, .{ 0, 0 } };
    }

    fn armVoiceExtras(
        self: *Player,
        v: *Voice,
        ip: *const itf.Instrument,
        smp: *const itf.Sample,
        mapped_note: u8,
        ins_idx: u8,
    ) void {
        if (ip.rand_vol != 0) {
            const iv = @divTrunc(@as(i32, smp.global_vol) * @as(i32, ip.global_vol), 128);
            v.swing_vol = @intFromFloat(@floor(self.randUnit() *
                @as(f32, @floatFromInt(@min(ip.rand_vol, 100))) / 100.0 *
                @as(f32, @floatFromInt(iv))));
        }
        var pdelta: i32 = 0;
        if (ip.pps != 0)
            pdelta = @divTrunc((@as(i32, mapped_note) - 1 - @as(i32, ip.ppc)) * @as(i32, ip.pps), 8);
        if (ip.rand_pan != 0)
            pdelta += @intFromFloat(@trunc(self.randUnit() *
                @as(f32, @floatFromInt(@min(ip.rand_pan, 64)))));
        v.swing_pan = pdelta;

        // I.3d: the pitch envelope's FILTER role arms in the shared
        // tail (jam previews sweep like pattern triggers — the s28
        // rule); the cutoff/resonance SEEDING stays with the callers,
        // because it is channel state on the pattern path (Zxx edits
        // persist across bare notes) and instrument state on the jam.
        v.env_filt.enabled = ip.pitch_env.on and ip.pitch_env.filter;

        // the envelope dot follows the newest voice of the watched I##
        self.voice_serial +%= 1;
        if (self.voice_serial == 0) self.voice_serial = 1; // 0 = never
        v.serial = self.voice_serial;
        if (ins_idx == self.watch_ins.load(.monotonic))
            self.watch_serial = self.voice_serial;
    }

    /// Uniform in [-1, 1) off the fixed-seed xorshift32 — one draw per
    /// armed swing, at trigger time only (never in the mix loop).
    fn randUnit(self: *Player) f32 {
        var x = self.rng;
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        self.rng = x;
        return @as(f32, @floatFromInt(@as(i32, @bitCast(x)))) / 2147483648.0;
    }

    fn sampleForNote(self: *Player, ins: u8, note: u8) struct { smp: u8, note: u8 } {
        if (!self.mod.flags.instruments)
            return .{ .smp = ins, .note = note };
        if (ins == 0 or ins > self.mod.instruments.len or note == 0 or note > 120)
            return .{ .smp = 0, .note = note };
        const map = self.mod.instruments[ins - 1].note_map[note - 1];
        return .{ .smp = map.sample, .note = if (map.note < 120) map.note + 1 else note };
    }

    fn instrumentFor(self: *Player, ins_idx: u8) ?*const itf.Instrument {
        if (!self.mod.flags.instruments) return null;
        if (ins_idx == 0 or ins_idx > self.mod.instruments.len) return null;
        return &self.mod.instruments[ins_idx - 1];
    }

    fn allocBgVoice(self: *Player) *Voice {
        if (self.freeBgVoice()) |v| return v;
        var quietest: *Voice = &self.bg[0];
        var quietest_gain: f32 = std.math.floatMax(f32);
        for (&self.bg) |*v| {
            // |L| + |R|: a SURROUND voice's targets sum to zero, and
            // the quietest voice is the one that gets stolen
            const g = @abs(v.tgt_l) + @abs(v.tgt_r);
            if (g < quietest_gain) {
                quietest_gain = g;
                quietest = v;
            }
        }
        return quietest; // steal the quietest
    }

    /// An empty background slot, or else a TAIL (a note already over,
    /// at most 952 us from silence) — never a note that is still one.
    fn freeBgVoice(self: *Player) ?*Voice {
        for (&self.bg) |*v| if (!v.active) return v;
        for (&self.bg) |*v| if (v.ramp_out) return v;
        return null;
    }

    fn isBg(self: *const Player, v: *const Voice) bool {
        const a = @intFromPtr(v);
        return a >= @intFromPtr(&self.bg[0]) and a <= @intFromPtr(&self.bg[BG_VOICES - 1]);
    }

    /// Move the channel's foreground voice into the background pool with the
    /// given action (1 = continue, 2 = note off, 3 = fade). The copy keeps
    /// its gains and any ramp in flight: it goes on sounding exactly where
    /// it was, and the note that replaces it rises from zero beside it.
    fn moveToBackground(self: *Player, ch: *Channel, action: u8) ?*Voice {
        if (!ch.v.active) return null;
        const bgv = self.allocBgVoice();
        bgv.* = ch.v;
        switch (action) {
            2 => self.voiceKeyOff(bgv),
            3 => bgv.fading = true,
            else => {},
        }
        return bgv;
    }

    /// THE DECLICK'S TAIL (s160). A note that ENDS while it is sounding
    /// does not stop its sound dead: both reference players keep mixing
    /// it — its waveform still running — while its gain falls to zero
    /// over 952 us (46 samples at 48 kHz), and only then let it go.
    /// Measured with a DC probe and a 8 kHz square on openmpt 0.8.9 and
    /// Schism: `^^^` 6144 -> 0 over 46 / 45 samples, the square still
    /// alternating under the ramp; a retriggered note is the old voice's
    /// tail UNDER the new note's 17-sample rise (the sum peaks at 6940
    /// on a 6144 DC). A foreground voice leaves this copy in the
    /// background pool and is free for the next note at once; when the
    /// pool is full of notes the tail is dropped (a dead stop, the old
    /// law) rather than steal one.
    fn spawnTail(self: *Player, v: *const Voice) void {
        if (!v.sounding()) return;
        const tail = self.freeBgVoice() orelse return;
        tail.* = v.*;
        tail.ramp_out = true;
        tail.tgt_l = 0;
        tail.tgt_r = 0;
        tail.fast_ramp = true;
        tail.ramp_n = 0; // re-armed toward 0 at the next tick head
    }

    /// `^^^`, `SCx`, a DCA or `S70` cut: the note ENDS now (s149 —
    /// everything that asks "is something playing here?" hears no) and
    /// its SOUND ramps out (s160, THE DECLICK — `spawnTail`).
    /// EnvOffLength.it: a voice that stopped dead left a one-sided click
    /// where its phase-inverse twin ramped, -30.5 dBFS over the tick
    /// against -72 on openmpt and Schism.
    fn cutVoice(self: *Player, v: *Voice) void {
        self.endVoice(v);
    }

    /// Every road that ends a sounding note, in the foreground or the
    /// background: a foreground voice leaves a tail and is free at once,
    /// a background one BECOMES its own tail in place.
    fn endVoice(self: *Player, v: *Voice) void {
        if (self.isBg(v)) {
            if (v.sounding() and !v.ramp_out) {
                v.ramp_out = true;
                v.tgt_l = 0;
                v.tgt_r = 0;
                v.fast_ramp = true;
                v.ramp_n = 0;
            } else if (!v.ramp_out) v.silence();
            return;
        }
        self.spawnTail(v);
        v.silence();
    }

    fn voiceKeyOff(self: *Player, v: *Voice) void {
        _ = self;
        v.keyoff = true;
        releaseSustain(v);
        if (!v.env_vol.enabled) v.fading = true;
        // AND A LOOPING VOLUME ENVELOPE FADES TOO (s149, XXVI.a/4):
        // schism's `fx_key_off` ends with
        // `if (penv->fadeout && (penv->flags & ENV_VOLLOOP)) NOTEFADE`
        // — an envelope that loops would never reach an end, so the
        // fadeout is the only thing that can finish the note.
        if (v.ins) |ip| {
            if (ip.fadeout != 0 and ip.vol_env.loop) v.fading = true;
        }
    }

    /// DCT/DCA duplicate check across this channel's voices (fg + bg).
    fn duplicateCheck(
        self: *Player,
        ch: *Channel,
        chan_idx: u8,
        ins: *const itf.Instrument,
        ins_idx: u8,
        note: u8,
        smp_idx: u8,
    ) void {
        if (ins.dct == 0) return;
        // DCT sample matches by the resolved sample
        const target_smp: ?*const itf.Sample =
            if (smp_idx != 0 and smp_idx <= self.mod.samples.len)
                &self.mod.samples[smp_idx - 1]
            else
                null;

        if (ch.v.active and self.dctHit(&ch.v, ins.dct, ins_idx, note, target_smp)) {
            self.trace(.{ .kind = .dct, .chan = chan_idx, .slot = 0, .note = ch.v.note, .ins = ch.v.ins_idx, .a = ins.dct, .b = ins.dca });
            self.applyDca(&ch.v, ins.dca);
        }
        for (&self.bg) |*v| {
            if (!v.active or v.ramp_out or v.host_chan != chan_idx) continue;
            if (self.dctHit(v, ins.dct, ins_idx, note, target_smp)) {
                self.trace(.{ .kind = .dct, .chan = chan_idx, .slot = self.bgSlot(v), .note = v.note, .ins = v.ins_idx, .a = ins.dct, .b = ins.dca });
                self.applyDca(v, ins.dca);
            }
        }
    }

    fn dctHit(self: *Player, v: *const Voice, dct: u8, ins_idx: u8, note: u8, target_smp: ?*const itf.Sample) bool {
        _ = self;
        // EVERY check type is a pair with the INSTRUMENT (s159, XXVII.b).
        // IT.TXT's DCT: "repetitions of the same instrument&note/sample
        // (or just repititions of the same instrument) pair in a
        // particular channel will cause the previous occurence ... to be
        // cut or faded", and on the guitar: "If a previous note of the
        // same instrument has the same sample". The note compared is the
        // PATTERN's, not the note map's (the text's example is all
        // pattern notes; openmpt's dct_smp_note_test.it plays B-4 mapped
        // to C-5 after a C-5 and cuts nothing): `note` here is the
        // caller's `note_in`, `v.pat_note` the voice's own.
        if (v.ins_idx != ins_idx) return false;
        return switch (dct) {
            1 => v.pat_note == note, // note
            2 => target_smp != null and v.smp == target_smp, // sample
            3 => true, // instrument
            else => false,
        };
    }

    fn applyDca(self: *Player, v: *Voice, dca: u8) void {
        switch (dca) {
            0 => self.endVoice(v), // cut — its sound ramps out (s160)
            1 => self.voiceKeyOff(v), // off
            2 => v.fading = true, // fade
            else => {},
        }
    }

    fn triggerCell(self: *Player, ch: *Channel) void {
        const cell = ch.cell;
        const chan_idx: u8 = @intCast((@intFromPtr(ch) - @intFromPtr(&self.channels[0])) / @sizeOf(Channel));

        // AN INSTRUMENT NUMBER THAT NAMES NO INSTRUMENT IS IGNORED — in
        // instrument mode (s159, XXVII.b). openmpt's
        // InstrumentNumberChange.it: "While Impulse Tracker cuts playing
        // samples if it encounters an invalid sample number in sample
        // mode, the same does not happen if we are in instrument mode."
        // The cell's note and instrument both go, and the number stays
        // the channel's, so a note with no instrument number of its own
        // leans on it and goes too (the file's row 4). A control note
        // is not affected. "Names no instrument" is past the end, or a
        // slot nobody filled in (THE SLOT LAW's blank, schism's NULL) —
        // asked only when the map already found no sample, because
        // `isBlank` is a scan.
        if (self.mod.flags.instruments and cell.note <= 120) {
            const chk = if (cell.ins != 0) cell.ins else ch.pending_smp;
            if (chk != 0) {
                const absent = chk > self.mod.instruments.len or blk: {
                    const ip = &self.mod.instruments[chk - 1];
                    const n = if (cell.note != 0) cell.note else ch.last_note;
                    const mapped = if (n >= 1 and n <= 120) ip.note_map[n - 1].sample else 0;
                    break :blk mapped == 0 and ip.isBlank();
                };
                if (absent) {
                    if (cell.ins != 0) ch.pending_smp = cell.ins;
                    return;
                }
            }
        }

        // PANBRELLO's HELD offset ends at the next NOTE (s147, XXV.f —
        // openmpt's own wording, measured). Here and not in noteOn
        // because a TONE PORTAMENTO note clears it too, and noteOn
        // early-returns on a glide; a key-off, a cut and a fade do NOT
        // clear it (probe pair q-off). The POSITION and the WAVEFORM
        // survive a note — only the offset goes.
        if (cell.note >= 1 and cell.note <= 120) ch.pan_brello = 0;

        // The channel remembers the note the PATTERN spelled, mapped or
        // not — the empty-map guard's input (s148, XXVI.b).
        if (cell.note >= 1 and cell.note <= 120) ch.last_note = cell.note;

        // instrument column: remember instrument, reset volume — but
        // ONLY when this cell cannot RETRIGGER: ins alone, or a
        // toneporta glide (whose noteOn early-returns and needs the
        // reset from here). With a real non-porta note coming, the
        // reset belongs to the NEW voice (noteOn's own seed) and must
        // NOT touch the OUTGOING voice the NNA check is about to move
        // — openmpt runs CheckNNA before InstrumentChange's volume
        // reset, so an NNA tail keeps the volume it played at. Ours
        // clobbered it first: the moog's v16 lead snapped to 64
        // (+12 dB) the moment its own v05 grace note retriggered
        // under nna=off, m64 heard "too loud", and the level probe
        // (leadchain section D) read the exact 64/16 ratio. (s32;
        // nna-keepvol.it pins it.)
        if (cell.ins != 0) {
            ch.pending_smp = cell.ins;
            const real_note = cell.note >= 1 and cell.note <= 120;
            if (!real_note or ch.toneporta) {
                const mapped = self.sampleForNote(cell.ins, if (real_note) cell.note else ch.v.note);
                if (mapped.smp != 0 and mapped.smp <= self.mod.samples.len) {
                    const smp = &self.mod.samples[mapped.smp - 1];
                    ch.v.vol = smp.vol;
                    ch.v.fast_ramp = true; // a SET, not a slide (s160)
                }
            }
            // OLD EFFECTS RE-ARMS THE ENVELOPES FROM A NOTE-LESS CELL
            // (s149, XXVI.a/5). An instrument number on a cell whose
            // note column is empty OR carries `===`/`^^^`/`~~~` puts
            // all three envelope positions back to 0 and the fadeout
            // back to full — unconditionally, whatever is playing —
            // when the file has OLD EFFECTS set, or under COMPATIBLE
            // GXX when the row is a tone portamento. schism runs this
            // ahead of everything else the cell does
            // (`csf_process_effects`: `if (INSTRUMENTMODE && instr &&
            // !NOTE_IS_NOTE(note)) ... csf_env_reset(porta, 1)`), which
            // is why it is here and not in `noteOn`. ITTECH.TXT says
            // nothing about it; openmpt's two ResetEnvNoteOffOldFx
            // files are built to show it.
            if (self.mod.flags.instruments and !real_note) {
                const armed = if (ch.toneporta)
                    self.mod.flags.compat_gxx
                else
                    self.mod.flags.old_effects;
                if (armed) {
                    if (ch.v.ins != null) {
                        ch.v.env_vol.pos = 0;
                        ch.v.env_pan.pos = 0;
                        ch.v.env_pitch.pos = 0;
                        ch.v.env_filt.pos = 0;
                    }
                    ch.v.fadeout_vol = 65536;
                }
            }
        }

        switch (cell.note) {
            0 => {
                // A BARE INSTRUMENT NUMBER RETRIGGERS ONLY WHAT IS
                // NOT ALREADY SOUNDING (s149, XXVI.a/3). IT re-plays
                // the channel's last note on an instrument number alone
                // in exactly two cases: the number names a DIFFERENT
                // instrument (in sample mode, a different sample), or
                // there is nothing left playing to keep. On a voice
                // still sounding under the SAME one the cell does no
                // more than reset the volume to the sample's default
                // (done above) — no new sample position, no envelope
                // reset, no NNA.
                //
                // schism's csf_process_effects is the statement:
                // `if (instr && note == NOTE_NONE)` only promotes the
                // cell to a note (`note = chan->new_note`) when
                // `chan->ptr_instrument != csf->instruments[instr]`
                // (sample mode: `chan->ptr_sample != &samples[instr]`)
                // or `!chan->current_sample_data`. ITTECH.TXT does not
                // carry it, so BOTH halves were measured against
                // openmpt on a stepping probe sample whose level says
                // where the sample pointer is (internal_docs/BATTERY.md
                // § THE BARE INSTRUMENT NUMBER): a bare number alone is
                // BIT-IDENTICAL to no cell at all, in sample mode and
                // in instrument mode alike. openmpt's EnvReset.it says
                // the same thing from the other side — one note and
                // four bare `01`s against a baked recording, restarting
                // on the two that land after the note has died and on
                // neither of the two that do not.
                //
                // `Oxx` ON THE SAME ROW RE-PLAYS IT ANYWAY, at the
                // offset, and that is the whole of what
                // OffsetWithInstr.it is named for. Measured on the same
                // probe, all four clauses: any other effect (`D01`) does
                // NOT re-play it, `Oxx` with a zero parameter re-plays
                // it at the command's own memory, an offset past the
                // end still obeys the old-effects rule, and `Oxx`
                // without an instrument number does nothing at all.
                //
                // `note_ok` stays the outer gate: after a `===`, `^^^`
                // or `~~~` schism parks `chan->new_note = NOTE_OFF`
                // ("hax: keep random sample numbers from triggering
                // notes"), so a cell that ended a note leaves nothing
                // for an instrument number to re-play — OffsetWithInstr
                // rows 03, 04 and 0B are exactly that, `Oxx` included.
                //
                // WHAT IS RE-PLAYED IS THE CHANNEL'S LAST-NOTE MEMORY
                // (s159, XXVII.b): the note the PATTERN spelled, C-0 on
                // a fresh channel. It was `ch.v.note` — the note the map
                // had already translated, translated again by noteOn,
                // and 0 on a channel that had never played.
                if (cell.ins != 0 and ch.note_ok and
                    ch.last_note >= 1 and ch.last_note <= 120)
                {
                    const same = ch.v.active and if (self.mod.flags.instruments)
                        self.instrumentFor(cell.ins) == ch.v.ins
                    else blk: {
                        const m = self.sampleForNote(cell.ins, ch.last_note);
                        break :blk m.smp != 0 and m.smp <= self.mod.samples.len and
                            &self.mod.samples[m.smp - 1] == ch.v.smp;
                    };
                    if (!same or cell.fx == fxIdx('O'))
                        self.noteOn(ch, ch.last_note, cell.ins);
                }
            },
            itf.NOTE_OFF => {
                ch.note_ok = false;
                self.emit(.note_off, .it, chan_idx, cell.note, 0);
                self.trace(.{ .kind = .off, .chan = chan_idx, .note = ch.v.note, .ins = ch.v.ins_idx });
                if (self.mod.flags.instruments) {
                    self.voiceKeyOff(&ch.v);
                    // ... AND OLD EFFECTS TAKES IT STRAIGHT BACK
                    // (s149, XXVI.a/5). schism's csf_note_change:
                    // `case NOTE_OFF: fx_key_off(); if (!porta &&
                    // ITOLDEFFECTS && chan->row_instr) chan->flags &=
                    // ~(CHN_NOTEFADE | CHN_KEYOFF);`. So `=== 01` on an
                    // old-effects file is not a key-off at all — with
                    // the envelope re-arm above it RESTARTS the note's
                    // envelopes and keeps the key down. The sustain
                    // loop stays released: the flags come back, the
                    // loop does not.
                    if (!ch.toneporta and cell.ins != 0 and self.mod.flags.old_effects) {
                        ch.v.keyoff = false;
                        ch.v.fading = false;
                    }
                    // ... AND IF THE NUMBER NAMES A DIFFERENT SAMPLE,
                    // THE PLAYING NOTE TAKES THAT SAMPLE'S VOLUME AND
                    // PAN — and nothing else of it. schism's
                    // csf_instrument_change ends a `===` cell with
                    // `if (row_note == NOTE_OFF && ITOLDEFFECTS &&
                    // psmp != oldsmp)` and then RETURNS, so the voice
                    // keeps the OLD sample, the old pitch and the old
                    // instrument volume; only `volume` and `panning`
                    // come from the sample the number named.
                    //
                    // schism ALSO puts the position back to 0 there and
                    // openmpt does NOT: measured on the step probe with
                    // the flag set, `=== 02` over a playing `C-5 01`
                    // renders BIT-IDENTICALLY to no cell at all, while
                    // a sample volume of 16 drops the note by exactly
                    // 12.0 dB and a hard-left default pan takes it hard
                    // left. Taking schism's line put `noteoff3` from
                    // +0.988 to +0.214, which is how the divergence was
                    // noticed. The pan BORROWS, the way every other
                    // default pan has since XXV.i: the probe's next
                    // plain note gets the centre back.
                    // ... AND A DIFFERENT INSTRUMENT HANDS THE NOTE ITS
                    // ENVELOPES (s159, XXVII.b). openmpt's
                    // ResetEnvNoteOffOldFx.it: "If the instrument is
                    // different from the currently playing instrument,
                    // the new instrument's envelope and default sample
                    // settings (default volume, panning, but not global
                    // volume) are loaded, but the old sample waveform
                    // keeps playing." Measured per tick on both players:
                    // I02's volume envelope (64 to tick 9) carries the
                    // note on past I01's drop at tick 4, at the sample's
                    // default volume and at the OLD global volume. The
                    // positions are already back at 0 (the re-arm above).
                    if (!ch.toneporta and cell.ins != 0 and self.mod.flags.old_effects) {
                        if (self.instrumentFor(cell.ins)) |ip| {
                            if (ch.v.ins != ip) {
                                ch.v.ins = ip;
                                ch.v.ins_idx = cell.ins;
                                ch.v.env_vol.enabled = ip.vol_env.on;
                                ch.v.env_pan.enabled = ip.pan_env.on;
                                ch.v.env_pitch.enabled = ip.pitch_env.on and !ip.pitch_env.filter;
                                ch.v.env_filt.enabled = ip.pitch_env.on and ip.pitch_env.filter;
                            }
                        }
                    }
                    if (!ch.toneporta and cell.ins != 0 and self.mod.flags.old_effects) {
                        const m = self.sampleForNote(cell.ins, ch.v.note);
                        if (m.smp != 0 and m.smp <= self.mod.samples.len) {
                            const smp = &self.mod.samples[m.smp - 1];
                            if (ch.v.smp != smp) {
                                if (smp.default_pan & 128 != 0) {
                                    if (ch.saved_pan == null)
                                        ch.saved_pan = .{ .pan = ch.pan, .surround = ch.surround };
                                    ch.pan = @min(@as(i32, smp.default_pan & 127), 64);
                                    ch.surround = false;
                                }
                                ch.v.vol = smp.vol;
                                ch.v.fast_ramp = true;
                            }
                        }
                    }
                } else {
                    // IN SAMPLE MODE A KEY-OFF NEVER STOPS THE SAMPLE
                    // (s149, XXVI.a/4). schism's `fx_key_off` raises
                    // the key-off flag and, if the sample has a sustain
                    // loop, hands the voice back its normal loop (or no
                    // loop at all); with no instrument there is no
                    // fadeout to start and no other road out. The
                    // sample simply plays on — to its end, or around
                    // its loop for ever. That is what `^^^` and `SCx`
                    // are FOR.
                    //
                    // DUET cut every sample that had no sustain loop,
                    // which is ITTECH's silence read the wrong way
                    // round. Measured on the step probe against openmpt
                    // 0.8.9 (internal_docs/BATTERY.md § THE STEP
                    // PROBE): a `===` renders BIT-IDENTICALLY to no
                    // cell at all on a one-shot sample AND on a looping
                    // one, while `^^^` on the same row kills it; on a
                    // sample with a sustain loop the `===` lets the
                    // pointer out of the loop and the sample runs on.
                    ch.v.keyoff = true;
                    releaseSustain(&ch.v);
                    if (ch.v.smp == null) ch.v.silence();
                }
            },
            itf.NOTE_FADE => {
                // THE NOTE FADE IS NOT A KEY-OFF (s149, XXVI.a). `~~~`
                // starts the fadeout and does NOTHING else: it does not
                // set the key-off flag, so a held volume envelope stays
                // on its SUSTAIN point while the fade runs, and it does
                // not release the sample's sustain loop. schism's
                // csf_note_change sets `CHN_NOTEFADE` alone (the
                // `default:` arm — "Impulse Tracker handles all unknown
                // notes as fade internally"); ITTECH.TXT:462 describes
                // only the fade arithmetic and never mentions the key.
                // Keying off instead let the envelope escape its
                // sustain: in NoMapEffects.it the instrument sustains
                // at 64 and its next node is 32, so our render lost
                // exactly 6 dB over the three ticks after the `~~~`
                // while the file's own baked reference held (F82).
                //
                // In SAMPLE MODE it does nothing at all — there is no
                // fadeout without an instrument, and the note must keep
                // playing (NoteFade-SmpMode.it).
                ch.note_ok = false;
                self.emit(.note_off, .it, chan_idx, cell.note, 0);
                self.trace(.{ .kind = .fade, .chan = chan_idx, .note = ch.v.note, .ins = ch.v.ins_idx });
                if (self.mod.flags.instruments) ch.v.fading = true;
            },
            itf.NOTE_CUT => {
                ch.note_ok = false;
                self.emit(.note_off, .it, chan_idx, cell.note, 0);
                self.trace(.{ .kind = .cut, .chan = chan_idx, .note = ch.v.note, .ins = ch.v.ins_idx });
                // THE CUT KEEPS THE VOLUME (s159, XXVII.b). It ends the
                // voice and nothing else: the next note with no
                // instrument number plays at the volume this one had —
                // measured on openmpt and Schism alike, sample mode and
                // instrument mode, `^^^` and `SCx` (a `C-5 01 v32`, a
                // cut, a bare `C-5`: -26.2 dBFS, the v32 level, on both;
                // DUET zeroed it and the note was silent). openmpt's
                // StoppedInstrSwap.it is built on it.
                self.cutVoice(&ch.v);
            },
            else => {
                const ins_idx = if (cell.ins != 0) cell.ins else ch.pending_smp;
                self.noteOn(ch, cell.note, ins_idx);
            },
        }
    }

    fn noteOn(self: *Player, ch: *Channel, note_in: u8, ins_idx: u8) void {
        // A NEW NOTE GIVES THE CHANNEL ITS PAN BACK (s147, XXV.i).
        // Whatever a previous note's default pan borrowed is returned
        // here, BEFORE this trigger's own default pan may borrow it
        // again — and before the tone-porta exit, because both
        // references restore on any note, glide or not.
        if (ch.saved_pan) |saved| {
            ch.pan = saved.pan;
            ch.surround = saved.surround;
            ch.saved_pan = null;
        }
        const cell = ch.cell;
        const chan_idx: u8 = @intCast((@intFromPtr(ch) - @intFromPtr(&self.channels[0])) / @sizeOf(Channel));

        const mapped = self.sampleForNote(ins_idx, note_in);
        // A NOTE IN AN EMPTY MAP SLOT IS IGNORED (s162, XXVII.c). In
        // instrument mode a note whose slot names no sample does nothing
        // to the voice playing — plain or beside a Gxx, measured on
        // openmpt and Schism with an authored probe (the old note plays
        // on at its level); PortaInsNum.it's `E-5 -- G10`. A cell whose
        // instrument number lands there never gets this far (s148's
        // guard eats it whole); sample mode and a missing instrument
        // still cut.
        if (mapped.smp == 0 and self.instrumentFor(ins_idx) != null) return;
        if (mapped.smp == 0 or mapped.smp > self.mod.samples.len) {
            self.cutVoice(&ch.v);
            return;
        }
        const smp = &self.mod.samples[mapped.smp - 1];
        // A SAMPLE WITH NO DATA IS STILL A NOTE (s159, XXVII.b): the
        // voice it displaces gets its NNA first — below — and only then
        // does the channel fall silent (NoMap.it's `D-5 02`: the old
        // note fades out behind it on openmpt and Schism alike).
        const empty = smp.length == 0;
        const inst = self.instrumentFor(ins_idx);
        const freq = frequencyFromNote(mapped.note, smp.c5speed);

        // A GLIDE KEEPS THE PLAYING SAMPLE unless an instrument number
        // swaps it (s162, XXVII.c). With no instrument number on the cell,
        // or under Compatible Gxx whatever the cell says, the note the map
        // chose is only a PITCH: the voice glides there on the sample it
        // is playing, at that sample's C-5 speed (openmpt's
        // PortaInsNumCompat.it: "With compatible Gxx, portamento between
        // different samples should keep playing the old sample"; both
        // files' rows 0A-11 for the bare glide; both players +1.000).
        //
        // ... AND WITHOUT THE FLAG AN INSTRUMENT NUMBER SWAPS THE SAMPLE IN
        // UNDER THE GLIDE (s162, XXVII.c). PortaInsNum.it: "Without
        // compatible Gxx, portamento between different samples should play
        // the new sample"; IT.TXT, the S3M differences (f): "In Impulse
        // Tracker, the sample will be played from it's start." The pitch
        // glides on from where it was, toward the note at the NEW sample's
        // C-5 speed; the key-off and the fade are taken back; the new
        // instrument's envelope switches apply, the positions run on. The
        // new sample's sustain loop is used only in instrument mode on a
        // note that had not been keyed off (SampleSustainAfterPortaInstrMode
        // .it: "The first time, the sustain loop remains disabled, but for
        // the subsequent note, the sustain loop is used again"; in sample
        // mode never — SampleSustainAfterPorta.it). Schism's source, read.
        const glide = ch.toneporta and ch.v.active and (ch.v.smp == smp or cell.ins == 0 or
            self.mod.flags.compat_gxx or !empty);
        if (glide) {
            // what the voice was, before this cell changes it
            const ins_changed = cell.ins != 0 and inst != null and inst != ch.v.ins;
            const faded_out = ch.v.fadeout_vol == 0;
            if (ch.v.smp != smp and cell.ins != 0 and !self.mod.flags.compat_gxx) {
                ch.v.sus_off = !self.mod.flags.instruments or ch.v.keyoff;
                ch.v.smp = smp;
                ch.v.pos = 0;
                ch.v.reverse = false;
                ch.v.keyoff = false;
                ch.v.fading = false;
                // ... and the fade that key-off started is undone, not
                // frozen: both players play the swapped-in sample at full
                // fadeout (SampleSustainAfterPortaInstrMode.it's row 2 —
                // a frozen 45/64 read -3.1 dB under both from 1.0 s).
                ch.v.fadeout_vol = 65536;
                ch.v.autovib_pos = 0;
                ch.v.autovib_depth = 0;
                ch.v.sample_gvl = smp.global_vol;
                if (inst) |ip| {
                    ch.v.ins = ip;
                    ch.v.ins_idx = ins_idx;
                    ch.v.ins_gbv = ip.global_vol;
                    ch.v.env_vol.enabled = ip.vol_env.on;
                    ch.v.env_pan.enabled = ip.pan_env.on;
                    ch.v.env_pitch.enabled = ip.pitch_env.on and !ip.pitch_env.filter;
                    ch.v.env_filt.enabled = ip.pitch_env.on and ip.pitch_env.filter;
                }
                ch.hole_ins = false;
                ch.ins_vol_smp = ch.v.sample_gvl;
                ch.ins_vol_ins = ch.v.ins_gbv;
                // IN SAMPLE MODE THE SWAP IS A NOTE FOR THE FILTER (s164,
                // XXVII.e — FilterPortaSmpChange.it: "Normally Impulse
                // Tracker does not disable the filter on portamento if
                // cutoff was previously at 127 and resonance at 0, but in
                // sample mode that is not the case when the new note plays
                // a different sample"). The channel's filter goes in anew,
                // a 7F with no resonance switches it off, and a Zxx beside
                // it counts as next to a note. Instrument mode keeps the
                // running filter (the -InsMode twin: "the cutoff should
                // never be reset on portamento").
                if (!self.mod.flags.instruments) {
                    ch.trigger_note = true;
                    ch.v.cutoff = ch.cutoff;
                    ch.v.resonance = ch.resonance;
                    self.voiceFilterSetup(&ch.v, true, true, 256);
                }
            } else if (ins_changed) {
                // ... and a DIFFERENT INSTRUMENT on the sample already
                // playing takes the key back the same way
                // (SampleSustainAfterPortaInstrMode.it's row 7: I02 maps
                // D#5 to the S1 that is sounding; both players leave the
                // fade there and play on at full). The voice is that
                // instrument's from here on, so the next glide naming it
                // is not a change.
                const ip = inst.?;
                ch.v.ins = ip;
                ch.v.ins_idx = ins_idx;
                ch.v.ins_gbv = ip.global_vol;
                ch.v.keyoff = false;
                ch.v.fading = false;
                ch.v.fadeout_vol = 65536;
            }
            const cur = ch.v.smp.?;
            ch.target_freq = frequencyFromNote(mapped.note, cur.c5speed); // glide, no retrigger
            ch.v.note = mapped.note;
            ch.v.pat_note = note_in;
            // AN INSTRUMENT SWAPPED IN UNDER THE GLIDE BRINGS ITS OWN
            // NNA (s159, XXVII.b; openmpt's SwapNNA.it: "the NNA action
            // should be reset when doing an instrument swap with
            // portamento"). The glide keeps the voice, but the next
            // note decides its fate by the instrument the row named.
            if (cell.ins != 0) {
                if (inst) |ip| ch.v.nna = ip.nna;
            }
            // UNDER COMPATIBLE GXX A GLIDE WITH AN INSTRUMENT NUMBER IS A
            // NOTE START FOR THE ENVELOPES AND THE KEY (s162, XXVII.c).
            // ITTECH.TXT, the header's Flags bit 5: "Gxx with an
            // instrument present will cause the envelopes to be
            // retriggered"; openmpt's Off-Porta-CompatGxx.it: "the key-off
            // flag should also be removed when continuing a note using a
            // portamento command". The envelopes restart the way a note's
            // do (a carrying one carries, unless the instrument changed or
            // the fade had run out), the fadeout is full again, and the
            // key is down. A glide with no instrument number keeps its
            // key-off (the file's row 4, on both players).
            if (cell.ins != 0 and self.mod.flags.compat_gxx) {
                if (ch.v.ins) |ip| {
                    const always = ins_changed or faded_out;
                    if (always or !ip.vol_env.carry) ch.v.env_vol.pos = 0;
                    if (always or !ip.pan_env.carry) ch.v.env_pan.pos = 0;
                    if (always or !ip.pitch_env.carry) {
                        ch.v.env_pitch.pos = 0;
                        ch.v.env_filt.pos = 0;
                    }
                    if (ins_changed) ch.v.fading = false;
                    ch.v.fadeout_vol = 65536;
                }
                ch.v.keyoff = false;
            }
            // AN OFFSET BESIDE THE GLIDE RUNS TOO (s162, XXVII.c —
            // openmpt's porta-offset.it: "Unlike Fasttracker 2, Impulse
            // Tracker does not ignore offset commands next to portamentos
            // and executes them both"; Schism +1.000).
            if (self.offsetStart(ch, cur)) |start| ch.v.pos = start << 32;
            ch.note_ok = true;
            self.trace(.{ .kind = .glide, .chan = chan_idx, .note = mapped.note, .ins = ins_idx, .x = freq });
            // ... but a NOTE all the same, so the UI's flash counts it
            // (s117 — ONE law on both sides of the seam: the SW L= tie
            // and porta rows count too; s14's "glides don't count" was
            // the gate's view, and m64 asked for the note's)
            if (chan_idx < itf.MAX_CHANNELS) {
                const t = &self.note_trig[chan_idx];
                t.store(t.load(.monotonic) +% 1, .monotonic);
                self.emit(.note_on, .it, chan_idx, mapped.note, ins_idx);
            }
            return;
        }

        // ---- NNA: what happens to the currently playing voice
        var moved_bg = false;
        if (self.mod.flags.instruments and ch.v.active) {
            if (inst) |ip| self.duplicateCheck(ch, chan_idx, ip, ins_idx, note_in, mapped.smp);
            if (ch.v.active) {
                const nna = if (ch.nna_override != 255) ch.nna_override else ch.v.nna;
                if (nna != 0) {
                    const moved = self.moveToBackground(ch, nna);
                    moved_bg = moved != null;
                    if (moved) |bgv| self.trace(.{ .kind = .nna, .chan = chan_idx, .note = ch.v.note, .ins = ch.v.ins_idx, .a = nna, .b = self.bgSlot(bgv) });
                }
            }
        }
        ch.nna_override = 255;
        // ... and a note the new one CUTS (sample mode, NNA cut) goes
        // out as a TAIL under the new note's rise (s160, THE DECLICK):
        // the retrigger is a crossfade on both players, never a switch.
        // `ch.v` itself is read below for the envelope carry, and then
        // overwritten.
        if (!moved_bg) self.spawnTail(&ch.v);
        if (empty) {
            ch.v.silence();
            return;
        }

        // envelope carry: keep positions from the previous voice —
        // but only when it was THE SAME INSTRUMENT (s149, XXVI.a/6).
        const old_ins = ch.v.ins;
        const old_env_vol = ch.v.env_vol;
        const old_env_pan = ch.v.env_pan;
        const old_env_pitch = ch.v.env_pitch;
        const old_env_filt = ch.v.env_filt;
        const was_active = ch.v.active;

        const keep_vol = ch.v.vol; // possibly set by the ins column already
        ch.v = .{};
        ch.v.active = true;
        ch.v.smp = smp;
        ch.v.ins = inst;
        ch.v.ins_idx = ins_idx;
        ch.v.note = mapped.note;
        ch.v.pat_note = note_in;
        ch.v.host_chan = chan_idx;
        ch.v.muted = ch.muted;
        ch.v.vol = if (cell.ins != 0) smp.vol else keep_vol;
        ch.v.sample_gvl = smp.global_vol;
        ch.v.freq = freq;
        // EVERY NOTE RISES FROM ZERO (s160, THE DECLICK): over 363 us,
        // 17 samples at 48 kHz, on openmpt and Schism alike, whatever
        // the channel was playing — the old voice is a background note
        // or a tail by now and ramps on beside it. Until s160 the new
        // voice started from the old one's gain, which under NNA
        // CONTINUE sounded the old level TWICE for 1 ms (12159 on a
        // 6144 DC probe, both players 6508).
        ch.v.fast_ramp = true;
        // A NON-PORTAMENTO NOTE LEAVES NO GLIDE TARGET (s162, XXVII.c —
        // openmpt's PortaReset.it: "Impulse Tracker completely resets
        // the tone portamento target on every new non-portamento note").
        // A later G00 has nowhere to go; doTonePorta clears it on arrival.
        ch.target_freq = 0;
        ch.note_ok = true;
        ch.trigger_note = true;
        if (chan_idx < itf.MAX_CHANNELS) { // the UI's note flash
            const t = &self.note_trig[chan_idx];
            t.store(t.load(.monotonic) +% 1, .monotonic);
            self.emit(.note_on, .it, chan_idx, mapped.note, ins_idx); // ... and the ring's (XXI.d)
        }
        self.trace(.{ .kind = .note, .chan = chan_idx, .note = mapped.note, .ins = ins_idx, .a = mapped.smp, .b = @intCast(std.math.clamp(ch.v.vol, 0, 255)), .c = if (inst) |ip| ip.nna else 0, .x = freq });

        if (inst) |ip| {
            // I.3d: EVERY trigger re-seeds the ENABLED halves of the
            // channel filter from IFC/IFR, and a DISABLED half KEEPS
            // the channel's previous value — openmpt's law
            // (HandleNoteChangeFilter; its own filter-reset.it test
            // family), which schism deviates from. So an instrument
            // with no filter bytes INHERITS the filter of whatever
            // played before it on that channel (1_channel_moog leans
            // on this on its one channel), and Zxx survives until an
            // enabled byte overwrites it.
            if (ip.filter_resonance & 0x80 != 0)
                ch.resonance = ip.filter_resonance & 0x7F;
            if (ip.filter_cutoff & 0x80 != 0)
                ch.cutoff = ip.filter_cutoff & 0x7F;
            ch.v.nna = ip.nna;
            ch.v.ins_gbv = ip.global_vol;
            ch.v.env_vol.enabled = ip.vol_env.on;
            ch.v.env_pan.enabled = ip.pan_env.on;
            ch.v.env_pitch.enabled = ip.pitch_env.on and !ip.pitch_env.filter;
            // THE CARRY IS THE INSTRUMENT'S OWN (s149, XXVI.a/6).
            // "Carry" means this instrument's envelope continues where
            // IT left off, so a new note under a DIFFERENT instrument
            // starts from 0 however the carry flags are set. MEASURED:
            // on a probe whose envelope is a long ramp and whose sample
            // is flat, a second `C-5 01` continues the ramp (the render
            // is identical to no second note at all) and a `C-5 02`
            // with the same envelope and the same carry flag drops back
            // to the bottom and ramps again. schism carries in BOTH
            // cases, because the `inst_changed` half of its `always`
            // only reaches `csf_env_reset` when the channel is silent;
            // openmpt's vol-env-carry.it says otherwise from row 0x10
            // on, and the probe says which.
            if (was_active and old_ins == inst) {
                if (ip.vol_env.carry) ch.v.env_vol.pos = old_env_vol.pos;
                if (ip.pan_env.carry) ch.v.env_pan.pos = old_env_pan.pos;
                if (ip.pitch_env.carry) ch.v.env_pitch.pos = old_env_pitch.pos;
                if (ip.pitch_env.carry) ch.v.env_filt.pos = old_env_filt.pos;
            }
            // instrument default pan (bit7 CLEAR = use). A default pan
            // is a pan POSITION, so it ends surround for this note —
            // but it BORROWS the channel's pan, it does not take it
            // (s147, XXV.i: `saved_pan`, given back at the next note).
            if (ip.default_pan & 0x80 == 0) {
                if (ch.saved_pan == null)
                    ch.saved_pan = .{ .pan = ch.pan, .surround = ch.surround };
                ch.pan = @min(@as(i32, ip.default_pan & 127), 64);
                ch.surround = false;
            }

            self.armVoiceExtras(&ch.v, ip, smp, mapped.note, ins_idx);
        }

        // THE HOLE'S INSTRUMENT VOLUME (s159, XXVII.b). IT sets a
        // channel's instrument volume (sample global volume x the
        // instrument's) when it APPLIES an instrument number, from the
        // sample the channel's remembered note maps to. An instrument
        // number that fell in an empty slot finds no sample there and
        // leaves the volume where it was, so every instrument-less note
        // after it plays at the instrument volume the channel was LAST
        // given — and on a fresh channel that is none: openmpt's
        // InitialNoteMemoryInstrMode.it ("the lowest note of instrument
        // 1 has no sample association, which will also cause subsequent
        // notes without instrument number to not play"), silent on
        // openmpt and Schism alike, while NoMap.it's C-6 after a hole
        // plays on at its predecessor's level.
        if (cell.ins != 0) {
            ch.hole_ins = false;
            ch.ins_vol_smp = ch.v.sample_gvl;
            ch.ins_vol_ins = ch.v.ins_gbv;
        } else if (ch.hole_ins) {
            ch.v.sample_gvl = ch.ins_vol_smp;
            ch.v.ins_gbv = ch.ins_vol_ins;
        }

        // I.3d: the trigger copies the channel filter into the voice
        // (NNA tails keep theirs) and runs the NEW-NOTE setup — reset
        // delay line, modifier 256, which also decides whether the
        // filter engages at all (fully open + no resonance = none).
        // Outside the inst block on purpose: sample-mode Zxx filters.
        ch.v.cutoff = ch.cutoff;
        ch.v.resonance = ch.resonance;
        self.voiceFilterSetup(&ch.v, true, true, 256);

        // A NEW NOTE RESETS THE VIBRATO POSITION AND NOT THE
        // TREMOLO'S (s149, XXVI.a/7 — FINDINGS F73, measured in XXV.k
        // and left). schism's csf_note_change resets `vibrato_position`
        // (with `autovib_depth`/`autovib_position`) on a non-porta,
        // non-retrigger note and never touches `tremolo_position`: the
        // tremolo swing runs on across the notes of a phrase.
        ch.vib_pos = 0;
        ch.retrig_count = 0;
        ch.porta_on = false;

        // start position (Oxx handled here so it applies to the trigger)
        ch.v.pos = (self.offsetStart(ch, smp) orelse 0) << 32;

        // sample default pan (bit7 SET = use) WINS over the instrument's
        // when both are set — oracle-pinned by inst/dpan-priority.it —
        // and BORROWS the channel's pan the same way (s147, XXV.i)
        if (smp.default_pan & 128 != 0) {
            if (ch.saved_pan == null)
                ch.saved_pan = .{ .pan = ch.pan, .surround = ch.surround };
            ch.pan = @min(@as(i32, smp.default_pan & 127), 64);
            ch.surround = false;
        }
    }

    /// The row's `Oxx` start, or null when the cell has none. Shared by
    /// the trigger and the glide exit: IT runs an offset beside a tone
    /// portamento too (s162, porta-offset.it).
    fn offsetStart(self: *Player, ch: *Channel, smp: *const itf.Sample) ?u64 {
        const cell = ch.cell;
        if (cell.fx != fxIdx('O')) return null;
        const p = if (cell.fxparam != 0) cell.fxparam else ch.mem_offset;
        if (cell.fxparam != 0) ch.mem_offset = cell.fxparam;
        const start = (@as(u64, p) << 8) + ch.high_offset;
        if (start < smp.length) return start;
        if (self.mod.flags.old_effects) return if (smp.length > 0) smp.length - 1 else 0;
        // ITTECH.TXT:489: "Oxx past the sample end will be ignored" —
        // the OFFSET, not the note: it plays from its start (s161, XXVII
        // — `tangerine fascination`; measured on openmpt and Schism with
        // inst/offset-past-end.it). An M4 rule silenced the note;
        // OffsetWithInstr.it never reaches this road.
        return 0;
    }

    // ----------------------------------------------------------- effects

    inline fn fxIdx(comptime letter: u8) u8 {
        return letter - 'A' + 1;
    }

    /// The IT time family still runs from SD (dialect) cells: $13 Sxx
    /// (SDx note delay, SEx pattern delay, SBx loop) and $14 Txx — the
    /// same bytes the SW dialect excludes on principle, so the two
    /// vocabularies never fight over a cell.
    inline fn sdTimeFx(fx: u8) bool {
        return fx == fxIdx('S') or fx == fxIdx('T');
    }

    fn handleVolCol(self: *Player, ch: *Channel, tick0: bool) void {
        self.handleVolColAt(ch, tick0, tick0);
    }

    /// The volume column on one tick. TWO questions, not one (s158-d,
    /// XXVII.d/2): `tick0` is "the first tick of a PLAY of this row" —
    /// a row's own tick 0 AND each SEx repetition's — and `start` is
    /// "the NOTE START", the row's own tick 0 or an SDx cell's delay
    /// tick, never a repetition. ITTECH's flow chart sends a repetition
    /// to "update-effects" and not to the row's own road, so what
    /// belongs to the note start (set, pan, the FINE slides) waits for
    /// the next row, while every SLIDE — volume and pitch alike — still
    /// sees a first tick and holds. Both halves measured against
    /// openmpt and Schism: a vol-col `e09` that also slid there put
    /// DoubleSlide.it 26.6 cents off its own recording (both players
    /// ~3), and a vol-col `d09` that did faded PatternDelay-NoteDelay's
    /// row 1 out 20 ms before both players. On every other tick the two
    /// flags are equal, which is `handleVolCol`.
    fn handleVolColAt(self: *Player, ch: *Channel, tick0: bool, start: bool) void {
        const cell = ch.cell;
        if (start and cell.volcmd != .none)
            self.emit(.volcol, .it, @intCast(self.chanIndexOf(ch)), @intFromEnum(cell.volcmd), cell.volparam);
        switch (cell.volcmd) {
            .none => {},
            .vol => if (start) {
                ch.v.vol = @min(@as(i32, cell.volparam), MAX_VOL);
                ch.v.fast_ramp = true; // a SET, not a slide (s160)
            },
            .pan => if (start) {
                ch.v.fast_ramp = true;
                ch.pan = @min(@as(i32, cell.volparam), 64);
                ch.pan_brello = 0;
                ch.surround = false;
                ch.saved_pan = null; // XXV.i: this IS the channel's pan now
            },
            // memories latched at row start (latchRowMemories)
            .fine_vol_up => if (start) {
                ch.v.vol = @min(ch.v.vol + @as(i32, ch.mem_vc_vol), MAX_VOL);
            },
            .fine_vol_down => if (start) {
                ch.v.vol = @max(ch.v.vol - @as(i32, ch.mem_vc_vol), 0);
            },
            .vol_slide_up => if (!tick0) {
                ch.v.vol = @min(ch.v.vol + @as(i32, ch.mem_vc_vol), MAX_VOL);
            },
            .vol_slide_down => if (!tick0) {
                ch.v.vol = @max(ch.v.vol - @as(i32, ch.mem_vc_vol), 0);
            },
            .porta_down => if (!tick0) {
                self.freqSlide(ch, -@as(i32, ch.mem_porta) * 4);
            },
            .porta_up => if (!tick0) {
                self.freqSlide(ch, @as(i32, ch.mem_porta) * 4);
            },
            .tone_porta => if (!tick0) {
                self.doTonePorta(ch, ch.mem_g);
            },
            .vibrato => {
                // THE DEPTH DOUBLES UNDER OLD EFFECTS, FROM EITHER
                // COLUMN (s147, XXV.k). ITTECH.TXT:846 writes the
                // clause inside `Hxy` alone -- `depth = y*4; if
                // (OldEffects) depth <<= 1;` -- and :424 says only that
                // the volume column shares that memory, so the volume
                // column's own half was MEASURED, not read: at depth 8
                // openmpt swings +-50 cents with the flag clear and
                // +-100 with it set, from the volume column exactly as
                // from the effect column (internal_docs/BATTERY.md
                // § THE OLD EFFECTS VIBRATO DEPTH).
                if (cell.volparam != 0) {
                    ch.mem_vib_depth = cell.volparam * 4;
                    if (self.mod.flags.old_effects) ch.mem_vib_depth *= 2;
                }
                self.doVibrato(ch, tick0);
            },
        }
    }

    fn handleEffect(self: *Player, ch: *Channel, tick0: bool) void {
        const cell = ch.cell;
        if (cell.fx == 0) return;
        // the ring hears every effect byte ONCE, at its tick-0 dispatch
        // (a delayed cell's is the delay tick; the send letters too)
        if (tick0) self.emit(.effect, .it, @intCast(self.chanIndexOf(ch)), cell.fx, cell.fxparam);
        // M33 — THE FOUR LETTERS PAST Z. Ahead of the switch because
        // they are not IT's letters at all: `A..Z` spends $01-$1A and
        // these live in the space every loader keeps but no tracker
        // spells. One write per row, at tick 0, like every other
        // set-a-value command.
        if (fxm.sendUnitOf(.it, cell.fx, cell.fxparam)) |u| {
            if (tick0) self.writeSend(self.chanIndexOf(ch), u, fxm.sendAmount(cell.fxparam));
            return;
        }
        const param = cell.fxparam;
        const x: i32 = param >> 4;
        const y: i32 = param & 0xF;

        switch (cell.fx) {
            fxIdx('A') => if (tick0 and param != 0) {
                // immediate: this row already runs at the new speed
                self.tick_count = self.tick_count - self.speed + param;
                self.speed = param;
            },
            fxIdx('B') => if (tick0) {
                // a CANDIDATE only — the end-of-row arbitration decides
                // (an SBx right of this cell cancels it, IT law)
                self.pending_jump = param;
            },
            fxIdx('C') => if (tick0) {
                self.pending_break = param;
            },
            fxIdx('D') => self.volSlide(ch, param, tick0),
            fxIdx('E') => self.portaEffect(ch, tick0, false),
            fxIdx('F') => self.portaEffect(ch, tick0, true),
            fxIdx('G') => if (!tick0) {
                // memory latched in row order by latchPortaMemories
                self.doTonePorta(ch, ch.mem_g);
            },
            fxIdx('H'), fxIdx('U') => {
                if (x != 0) ch.mem_vib_speed = @intCast(x);
                // ONE memory, TWO commands (VibratoDouble.it): the volume
                // column's Hx and the effect column's Hxy/Uxy share
                // ch.mem_vib_depth, and IT evaluates the EFFECT column
                // first and the VOLUME column second — DoubleSlide.it's
                // order, one family over. So a non-zero volume-column
                // parameter WINS on a row that carries both. Skipping the
                // write here is exactly that order, because handleVolCol
                // has already run this tick.
                const vc_wins = cell.volcmd == .vibrato and cell.volparam != 0;
                if (y != 0 and !vc_wins) {
                    ch.mem_vib_depth = @intCast(y * 4);
                    // ITTECH.TXT:846 (Hxy) and :889 (Uxy), verbatim:
                    // "if (OldEffects) depth <<= 1". IT.TXT:1685 says
                    // it in prose -- "Vibrato is two times 'deeper'
                    // with Old Effects on" -- and DUET ran the flag's
                    // other two vibrato clauses (no tick-0 advance, the
                    // inverted swing) for 147 sessions without this
                    // one. Uxy stores y*4 here and divides the delta by
                    // 4 at apply, so ITTECH's `depth = y` for the fine
                    // command is the same number one scale over and
                    // doubles in the same place. All three roads
                    // measured against openmpt at depth 8: H +-50 ->
                    // +-100 cents, U +-12.5 -> +-25, the volume column
                    // +-50 -> +-100.
                    if (self.mod.flags.old_effects) ch.mem_vib_depth *= 2;
                }
                self.doVibrato(ch, tick0);
            },
            fxIdx('I') => { // tremor
                if (tick0 and param != 0) {
                    // ITTECH.TXT:858: "if (x != 0) { ontime = x; if
                    // (oldeffects) ontime++; }", the same for y — the +1
                    // is Old Effects' ALONE (s165, XXVII.f). Stored as
                    // the phase's length minus one, so a zero nibble is
                    // ONE tick under either flag: measured on openmpt
                    // and Schism (both DUMB's machine), where the text
                    // would keep the previous time.
                    var m = param;
                    if (!self.mod.flags.old_effects) {
                        if (m & 0xF0 != 0) m -= 0x10;
                        if (m & 0x0F != 0) m -= 0x01;
                    }
                    ch.mem_tremor = m;
                }
                if (tick0) ch.tremor_run = true;
                self.doTremor(ch);
            },
            fxIdx('J') => { // arpeggio — applied in updateVoices via out_freq
                if (param != 0) ch.mem_arp = param;
            },
            fxIdx('K') => {
                self.doVibrato(ch, tick0);
                self.volSlide(ch, param, tick0);
            },
            fxIdx('L') => {
                if (!tick0) {
                    const rate = ch.mem_g;
                    ch.porta_on = true; // a glide at rate 0 is still a glide
                    if (rate != 0) {
                        self.doTonePorta(ch, rate);
                    } else if (ch.v.active and ch.target_freq != 0) {
                        // Lxx AT A ZERO PORTAMENTO MEMORY ONLY EVER GLIDES
                        // DOWN (s162, XXVII.c — openmpt's LxxWith0Portamento
                        // pair: "it always assume[s] that it's trying to
                        // execute a portamento down. If the current note
                        // is below the note to which the tone portamento
                        // would lead, this causes the note to immediately
                        // jump to the target note", and under linear slides
                        // "the frequency is decremented by 1 Hz on every
                        // tick"). Both players, both files, +1.000. Lxx
                        // only: a G00 at memory 0 does nothing.
                        if (self.mod.flags.linear_slides and ch.v.freq > 1) ch.v.freq -= 1;
                        if (ch.v.freq < ch.target_freq) {
                            ch.v.freq = ch.target_freq;
                            ch.target_freq = 0;
                        }
                    }
                }
                self.volSlide(ch, param, tick0);
            },
            fxIdx('M') => if (tick0) {
                ch.v.fast_ramp = true; // a SET, not a slide (s160)
                ch.chan_vol = @min(@as(i32, param), 64);
            },
            fxIdx('N') => self.chanVolSlide(ch, param, tick0),
            // the start is the trigger's (offsetStart); the MEMORY is
            // the effect's, note or no note — ZxxSecrets.it's `o` macro
            // letter reads an Oxx that stood alone on its row (s164)
            fxIdx('O') => if (tick0 and param != 0) {
                ch.mem_offset = param;
            },
            fxIdx('P') => self.panSlide(ch, param, tick0),
            fxIdx('Q') => self.doRetrig(ch, param, tick0),
            fxIdx('R') => {
                if (x != 0) ch.mem_trem = (ch.mem_trem & 0x0F) | @as(u8, @intCast(x << 4));
                if (y != 0) ch.mem_trem = (ch.mem_trem & 0xF0) | @as(u8, @intCast(y));
                // applied in updateVoices
            },
            fxIdx('S') => self.doSpecial(ch, param, tick0),
            fxIdx('T') => {
                if (param != 0) ch.mem_tempo = param;
                const p = ch.mem_tempo;
                if (p >= 0x20) {
                    if (tick0) self.tempo = p;
                } else if (!tick0) {
                    // T0x slide down / T1x slide up, per tick
                    const amt: i32 = @intCast(p & 0xF);
                    var t: i32 = @intCast(self.tempo);
                    t = if (p & 0x10 != 0) t + amt else t - amt;
                    self.tempo = @intCast(std.math.clamp(t, 32, 255));
                }
            },
            // IT.TXT:1010, Vxx: "Valid ranges are between 0 and 80h ...
            // Values greater than 80h are ignored at playtime" — ignored,
            // not clamped (globalvol-invalid.it, s158-d)
            fxIdx('V') => if (tick0 and param <= 0x80) {
                self.global_vol = param;
            },
            fxIdx('W') => self.globalVolSlide(param, tick0, ch),
            fxIdx('X') => if (tick0) {
                ch.v.fast_ramp = true;
                ch.pan = @as(i32, param) >> 2; // 0-255 -> 0-63
                ch.pan_brello = 0; // a command that SETS a pan ends the hold
                ch.surround = false; // IT.TXT, S91: "issuing either
                // Xxx or S8x will cause the surround sound to be reset"
                ch.saved_pan = null; // XXV.i: this IS the channel's pan now
            },
            fxIdx('Y') => { // panbrello (s147, XXV.f)
                if (x != 0) ch.mem_pan_speed = @intCast(x);
                if (y != 0) ch.mem_pan_depth = @intCast(y);
                self.doPanbrello(ch);
            },
            fxIdx('Z') => if (tick0) {
                // THE MIDI MACRO (s164, XXVII.e; I.3d before it). The
                // string comes from the MODULE's table — its embedded
                // configuration, or ITMIDI.CFG's default (SF0 = cutoff,
                // Z80..Z8F = resonance 00..78, nothing else): param <
                // $80 sends the channel's selected SFx, $80.. the fixed
                // Zxx. No effect memory: Z00 means Z00, not "repeat".
                const kind: itf.MidiMacroKind = if (param < 0x80) .sfx else .zxx;
                const sel: u8 = if (param < 0x80) ch.active_macro else param & 0x7F;
                self.runMacro(ch, self.mod.midiMacro(kind, sel), param);
            },
            else => {},
        }
    }

    /// THE MIDI MACRO (s164, XXVII.e): a macro string evaluated into
    /// bytes and sent as MIDI messages, the way IT's MIDI.TXT spells it
    /// and openmpt's MIDIMacroParser (BSD) reads it. Hex digits are
    /// nibbles, two to a byte; the lowercase letters are variables
    /// (MIDI.TXT's c n v u x y a b z p, and the three IT kept quiet —
    /// ZxxSecrets.it: h the host channel, o the last Oxx, m the loop
    /// direction); anything else is skipped. A letter after a lone
    /// nibble finishes that byte first ("'9n' is exactly the same as
    /// '09 n'"). `z` is the raw parameter, in a fixed macro too
    /// (MacroExtendedParam.it: ZF0 = "zz0060 zz0160" builds two
    /// messages out of its own F0). Every message the string holds is
    /// sent (MultiZxx.it).
    fn runMacro(self: *Player, ch: *Channel, macro: []const u8, param: u8) void {
        var out: [32]u8 = undefined;
        var n: usize = 0;
        var first = true;
        const ip = ch.v.ins;
        for (macro) |c| {
            if (n >= out.len) break;
            var nibble = false;
            const data: u8 = switch (c) {
                '0'...'9' => blk: {
                    nibble = true;
                    break :blk c - '0';
                },
                'A'...'F' => blk: {
                    nibble = true;
                    break :blk c - 'A' + 10;
                },
                'c' => blk: { // the instrument's MIDI channel, 0 without one
                    nibble = true;
                    const mc: u8 = if (ip) |i| i.midi_chan else 0;
                    break :blk if (mc >= 1 and mc <= 16) mc - 1 else 0;
                },
                // the last TRIGGERED note: the pattern note, never a cut
                // or an off (macro-lastnote.it), C-0 before the first
                'n' => if (ch.last_note >= 1 and ch.last_note <= 120) ch.last_note - 1 else 0,
                // velocity: the note volume x global x channel x the
                // instrument volume (sample gvl x instrument gvl), at
                // least 1 (Volume-Macro-Letters.it: "v00 corresponds to
                // Z01") — openmpt's scale, 0..128 halved
                'v' => blk: {
                    const ins_vol: i64 = @divTrunc(@as(i64, ch.v.sample_gvl) * ch.v.ins_gbv, 128);
                    break :blk macroLevel((@as(i64, ch.v.vol) * 4 * @as(i64, self.global_vol) * 2 *
                        std.math.clamp(ch.chan_vol, 0, 64) * ins_vol) >> 20);
                },
                // the computed volume of the last tick the channel
                // sounded (`calc_u`, the same terms, 2^26)
                'u' => macroLevel(ch.calc_u >> 26),
                'x' => @intCast(@min(ch.pan * 2, 127)),
                'y' => @intCast(@min(ch.calc_pan * 2, 127)),
                'a' => if (ip) |i| (if (i.midi_bank < 0x4000) @as(u8, @intCast((i.midi_bank >> 7) & 0x7F)) else 0) else 0,
                'b' => if (ip) |i| (if (i.midi_bank < 0x4000) @as(u8, @intCast(i.midi_bank & 0x7F)) else 0) else 0,
                'p' => if (ip) |i| (if (i.midi_prog < 0x80) i.midi_prog else 0) else 0,
                'z' => param,
                'h' => @intCast(self.chanIndexOf(ch) & 0x7F),
                // the Oxx byte, unclamped and without SAx: O90 makes a
                // byte a MIDI status would be (ZxxSecrets.it)
                'o' => ch.mem_offset,
                // the loop direction, where IT keeps the MIDI note
                'm' => @intFromBool(ch.v.reverse),
                else => continue,
            };
            if (nibble) {
                if (first) out[n] = data else {
                    out[n] = (out[n] << 4) | data;
                    n += 1;
                }
                first = !first;
            } else {
                if (!first) n += 1;
                if (n >= out.len) break;
                out[n] = data;
                n += 1;
                first = true;
            }
        }
        if (!first and n < out.len) n += 1;

        // split into messages (openmpt MIDIMacroParser::NextMessage)
        var pos: usize = 0;
        var running: u8 = 0;
        while (pos < n) {
            const b = out[pos];
            var len: usize = 0;
            if (b == 0xF0) {
                if (n - pos >= 4 and (out[pos + 1] == 0xF0 or out[pos + 1] == 0xF1)) {
                    len = 4; // IT's internal device, always four bytes
                } else {
                    len = n - pos; // a SysEx runs to its F7
                    for (pos + 1..n) |i| if (out[i] == 0xF7) {
                        len = i - pos + 1;
                        break;
                    };
                }
            } else if (b & 0x80 == 0) {
                if (running == 0) {
                    pos += 1; // a data byte with no status to borrow
                    continue;
                }
                len = @min(midiEventLen(running) - 1, n - pos);
            } else len = @min(midiEventLen(b), n - pos);
            if (len == 0) break;
            if (b < 0xF0) running = b;
            self.sendMidi(ch, out[pos..][0..len]);
            pos += len;
        }
    }

    /// `v`/`u`'s level: openmpt's 0..256 scale, halved and held to
    /// 1..127 ("v00 corresponds to Z01").
    fn macroLevel(vol: i64) u8 {
        return @intCast(std.math.clamp(@divTrunc(vol, 2), 1, 127));
    }

    fn midiEventLen(status: u8) usize {
        return switch (status >> 4) {
            0xC, 0xD => 2,
            0xF => switch (status) {
                0xF1, 0xF3 => 2,
                0xF2 => 3,
                else => 1,
            },
            else => 3,
        };
    }

    /// One MIDI message into IT's own driver — FILTERS.TXT: "F0 F0 00
    /// <value> - Set filter cutoff frequency", "F0 F0 01 <value> - Set
    /// Q factor (resonance)", "<value> is between 00 and 7Fh. Values
    /// above 7Fh are ignored"; everything else is MIDI out, which DUET
    /// has none of. Start (FA), Stop (FC) and Reset (FF) put EVERY
    /// channel's cutoff back to 7F and resonance to 0 and leave the
    /// running coefficients alone until something recomputes them
    /// (ZxxSecrets.it; openmpt's SendMIDIData and schism's
    /// csf_midi_send agree).
    fn sendMidi(self: *Player, ch: *Channel, msg: []const u8) void {
        if (msg[0] == 0xFA or msg[0] == 0xFC or msg[0] == 0xFF) {
            for (&self.channels) |*c| {
                c.cutoff = 127;
                c.resonance = 0;
                c.v.cutoff = 127;
                c.v.resonance = 0;
            }
        }
        if (msg.len != 4 or msg[0] != 0xF0 or msg[1] != 0xF0 or msg[3] >= 0x80) return;
        switch (msg[2]) {
            0x00 => {
                ch.cutoff = msg[3];
                ch.v.cutoff = msg[3];
            },
            0x01 => {
                ch.resonance = msg[3];
                ch.v.resonance = msg[3];
            },
            else => return,
        }
        self.voiceFilterSetup(&ch.v, ch.trigger_note, !ch.v.flt_on, 256);
    }

    fn doSpecial(self: *Player, ch: *Channel, raw_param: u8, tick0: bool) void {
        var param = raw_param;
        if (param == 0) param = ch.mem_s else ch.mem_s = param;
        const x = param >> 4;
        const y = param & 0xF;
        switch (x) {
            0x1 => if (tick0) { // S1x glissando (s165, XXVII.f): S10 off, else on
                ch.glissando = y != 0;
            },
            0x3 => if (tick0) { // vibrato waveform
                ch.vib_waveform = y & 3;
            },
            0x4 => if (tick0) { // tremolo waveform
                ch.trem_waveform = y & 3;
            },
            0x5 => if (tick0) { // S5x panbrello waveform (s147, XXV.f)
                // NOT masked: openmpt IGNORES S54-S5F, measured — the
                // waveform keeps whatever it had (S55 does not select
                // the ramp the way `& 3` would make it).
                if (y < 4) ch.pan_waveform = @intCast(y);
                // ... and the waveform starts again from its top (s164,
                // XXVII.e — PanbrelloHold.it's `S50` then `Y66`: both
                // players pick the sine up at position 0; DUET ran on
                // from where the last Y66 left it and the held offset
                // put the square 3284 RMS out of phase with the file's
                // own recording where both read ~570). openmpt's S5x
                // clears nPanbrelloPos, read.
                ch.pan_pos = 0;
            },
            0x6 => if (tick0) { // tick delay: extend this row
                self.frame_delay += y;
                self.tick_count += y;
            },
            0x7 => if (tick0) { // past-note actions & envelope switches
                const chan_idx: u8 = @intCast((@intFromPtr(ch) - @intFromPtr(&self.channels[0])) / @sizeOf(Channel));
                switch (y) {
                    0 => self.pastNote(chan_idx, 0), // cut
                    1 => self.pastNote(chan_idx, 1), // off
                    2 => self.pastNote(chan_idx, 2), // fade
                    3 => ch.nna_override = 0, // NNA cut
                    4 => ch.nna_override = 1, // NNA continue
                    5 => ch.nna_override = 2, // NNA off
                    6 => ch.nna_override = 3, // NNA fade
                    7 => ch.v.env_vol.enabled = false, // S77
                    // S78 / S7A / S7C TURN AN ENVELOPE ON THAT THE
                    // INSTRUMENT LEFT OFF (s158, XXVII.b — blue flame's
                    // CH01). IT.TXT on S78: "Sometimes, you'll decide that
                    // it's better not to use the volume envelope for most
                    // cases, but you may just want to use it a few times -
                    // this is the command that lets you do that!" The
                    // envelope DATA is always in the file (every IT
                    // instrument stores its nodes; an instrument with none
                    // drawn stores a flat 64,64), the instrument's flag
                    // says whether notes use it by default, and S78 is the
                    // per-note override. `blue flame`'s I01 carries a
                    // pluck — 61, 64, 8, 0 over 100 ticks — with the flag
                    // OFF and `S78` beside 26 of its bass notes; gating the
                    // switch on the flag, as this did until s158, made
                    // those notes ring flat and 2-4 dB louder than both
                    // reference players for five seconds of every
                    // pattern (the per-channel A/B found it: CH01 +0.66,
                    // seventeen other channels +0.99). Instrument mode
                    // only (IT.TXT's own note), which `v.ins` states.
                    8 => ch.v.env_vol.enabled = ch.v.ins != null,
                    9 => ch.v.env_pan.enabled = false,
                    0xA => ch.v.env_pan.enabled = ch.v.ins != null,
                    // "the pitch envelope" is ONE IT verb over both
                    // roles — S7B/S7C gate whichever one the flag picks
                    0xB => {
                        ch.v.env_pitch.enabled = false;
                        ch.v.env_filt.enabled = false;
                    },
                    0xC => {
                        ch.v.env_pitch.enabled = if (ch.v.ins) |ip| !ip.pitch_env.filter else false;
                        ch.v.env_filt.enabled = if (ch.v.ins) |ip| ip.pitch_env.filter else false;
                    },
                    else => {},
                }
            },
            0x8 => if (tick0) { // pan 0-15 -> 0-64
                ch.v.fast_ramp = true;
                ch.pan = @divTrunc(@as(i32, y) * 64 + 7, 15);
                ch.pan_brello = 0; // and the panbrello hold with it
                ch.surround = false; // IT.TXT's own reset rule (see Xxx)
                ch.saved_pan = null; // XXV.i: this IS the channel's pan now
            },
            // S90 surround off / S91 surround ON (IT.TXT: "Set surround
            // sound! ... This is a pseudo-panning command"). S91 centres
            // the pan the way both references do — the flag, not the
            // position, is what the mixer reads.
            //
            // S9E PLAY FORWARD / S9F PLAY BACKWARD (s147, T7) are
            // ModPlug's, not IT's: neither ITTECH.TXT nor IT.TXT has
            // them. They are in because BOTH reference players run
            // them — openmpt reverses the sample (measured, the ramp
            // probes in internal_docs/BATTERY.md) and schism's
            // player/effects.c does the same with the ping-pong
            // direction flag — and real modules lean on them; that is
            // exactly the s147 law (internal_docs/SETTLED.md, S9E/S9F
            // PLAY BACKWARD). The REST of the block — S98/S99 reverb,
            // S9A–S9D — is still unimplemented and reads as a no-op.
            0x9 => if (tick0) {
                switch (y) {
                    0 => {
                        ch.v.fast_ramp = true;
                        ch.surround = false;
                        ch.saved_pan = null; // XXV.i
                    },
                    1 => {
                        ch.v.fast_ramp = true;
                        ch.surround = true;
                        ch.pan = 32;
                        ch.saved_pan = null; // XXV.i
                    },
                    0xE => ch.v.reverse = false,
                    0xF => playBackward(ch),
                    else => {},
                }
            },
            0xA => if (tick0) { // high offset
                ch.high_offset = @as(u32, y) << 16;
            },
            0xB => if (tick0) { // pattern loop
                if (y == 0) {
                    ch.patloop_row = self.row;
                } else {
                    if (ch.patloop_count == 0) {
                        ch.patloop_count = y;
                    } else {
                        ch.patloop_count -= 1;
                    }
                    if (ch.patloop_count != 0) {
                        // the jump: request the loop and CANCEL any Bxx
                        // armed left of this cell (a Bxx RIGHT of it
                        // re-arms and wins the row — sbx-priority.it)
                        self.pending_loop = ch.patloop_row;
                        self.pending_jump = null;
                    } else {
                        // expiry: the next SB0-less loop starts after
                        // this row (kITPatternLoopTargetReset). Expiry
                        // requests nothing and cancels nothing — a Bxx
                        // armed left of it SURVIVES the final pass.
                        ch.patloop_row = self.row + 1;
                    }
                }
            },
            // SC0 IS SC1 (s165, XXVII.f): both players cut on tick 1 —
            // beside a note, beside none, recalled by S00, under SEx
            // (tests/corpus/inst/note-cut-sc0.it). `ticks == 0` never
            // matched a tick that is not the row's first.
            0xC => if (!tick0 and self.ticks_since_row == @max(y, 1)) { // note cut
                // `SCx` IS `^^^` (s149, XXVI.a/2). schism runs the very
                // same `fx_note_cut` for the effect and for the note
                // column's cut, and it does not merely zero the volume:
                // it sets the fade flag with the fadeout ALREADY AT
                // ZERO, which ends the channel on the next mix pass
                // (`length = 0`, `current_sample_data = NULL`). DUET
                // zeroed `vol` and left the voice sounding at gain 0,
                // so everything that asks "is something still playing
                // here?" answered yes for the rest of the song — a bare
                // instrument number would not re-play the note
                // (PortaResetAfterRetrigger.it, SCx-Reset.it), and an
                // envelope carry would carry across a cut (cut-carry.it).
                //
                // The one exception is schism's own first line: a cut
                // does not happen on a row whose note is carried by the
                // VOLUME COLUMN's tone portamento.
                if (!(ch.cell.note >= 1 and ch.cell.note <= 120 and ch.cell.volcmd == .tone_porta)) {
                    self.cutVoice(&ch.v); // and the volume survives, as for `^^^` (s159)
                }
            },
            // 0xD note delay is handled in processRowEffects
            0xE => if (tick0) { // pattern delay (first channel wins)
                if (self.row_count == 0) self.row_count = @as(i32, y) + 1;
            },
            0xF => if (tick0) { // SFx: select the parameterized macro
                ch.active_macro = y;
            },
            else => {},
        }
    }

    fn pastNote(self: *Player, chan_idx: u8, action: u8) void {
        var hit: u8 = 0;
        for (&self.bg) |*v| {
            if (!v.active or v.ramp_out or v.host_chan != chan_idx) continue;
            hit +|= 1;
            switch (action) {
                0 => self.endVoice(v),
                1 => self.voiceKeyOff(v),
                2 => v.fading = true,
                else => {},
            }
        }
        self.trace(.{ .kind = .past, .chan = chan_idx, .a = action, .b = hit });
    }

    fn volSlideAmount(mem: *u8, param: u8) struct { fine: bool, delta: i32 } {
        var p = param;
        if (p != 0) mem.* = p else p = mem.*;
        const x: i32 = p >> 4;
        const y: i32 = p & 0xF;
        if ((p & 0x0F) == 0x0F and x != 0) return .{ .fine = true, .delta = x }; // DxF fine up
        if ((p & 0xF0) == 0xF0 and y != 0) return .{ .fine = true, .delta = -y }; // DFy fine down
        if (x != 0) return .{ .fine = false, .delta = x };
        return .{ .fine = false, .delta = -y };
    }

    fn volSlide(self: *Player, ch: *Channel, param: u8, tick0: bool) void {
        _ = self;
        const s = volSlideAmount(&ch.mem_vol_slide, param);
        // ITTECH.TXT:835, "Order of testing: Dx0, D0x, DxF, DFx": a
        // value with both nibbles set and neither F (D35, D53) matches
        // none of the four and does NOTHING — measured on openmpt and
        // Schism, a D00 recalling one included (s161, XXVII). DUET slid
        // it up by x. N, P and W are left alone: N35 is contested
        // (openmpt ignores it, Schism slides it down).
        const m = ch.mem_vol_slide;
        if (m >> 4 != 0 and m & 0xF != 0 and m >> 4 != 0xF and m & 0xF != 0xF) return;
        // ITTECH.TXT:838/841 (s161, XXVII F23): "Dx0 … If x = F, then
        // slide up volume by 15 straight away also (for S3M compat)",
        // and the mirror for D0x. DF0 and D0F are the only normal slides
        // with |delta| 15, so they ALSO run on tick 0. D only (K and L
        // are D here, measured on both players); N, P and W carry no
        // such clause.
        const s3m = !s.fine and (s.delta == 15 or s.delta == -15);
        if (s.fine == tick0 or (tick0 and s3m))
            ch.v.vol = std.math.clamp(ch.v.vol + s.delta, 0, MAX_VOL);
    }

    fn chanVolSlide(self: *Player, ch: *Channel, param: u8, tick0: bool) void {
        _ = self;
        const s = volSlideAmount(&ch.mem_chanvol_slide, param);
        if (s.fine == tick0) ch.chan_vol = std.math.clamp(ch.chan_vol + s.delta, 0, 64);
    }

    fn panSlide(self: *Player, ch: *Channel, param: u8, tick0: bool) void {
        _ = self;
        // Pxy: x slides LEFT (decrease pan), y slides right; PxF/PFy fine
        const s = volSlideAmount(&ch.mem_pan_slide, param);
        if (s.fine == tick0) {
            ch.pan = std.math.clamp(ch.pan - s.delta, 0, 64);
            ch.surround = false; // a slide lands on a pan position
            ch.saved_pan = null; // XXV.i: and the channel keeps it
        }
    }

    fn globalVolSlide(self: *Player, param: u8, tick0: bool, ch: *Channel) void {
        const s = volSlideAmount(&ch.mem_gvol_slide, param);
        if (s.fine == tick0) self.global_vol = std.math.clamp(self.global_vol + s.delta, 0, 128);
    }

    fn portaEffect(self: *Player, ch: *Channel, tick0: bool, up: bool) void {
        // memory latched in row order by latchPortaMemories
        const p = ch.mem_porta;
        const sign: i32 = if (up) 1 else -1;
        switch (p >> 4) {
            0xF => { // fine: x*4 once, on tick0
                if (tick0) self.freqSlide(ch, sign * @as(i32, p & 0xF) * 4);
            },
            0xE => { // extra fine: x*1 once, on tick0
                if (tick0) self.freqSlide(ch, sign * @as(i32, p & 0xF));
            },
            else => {
                if (!tick0) self.freqSlide(ch, sign * @as(i32, p) * 4);
            },
        }
    }

    fn doTonePorta(self: *Player, ch: *Channel, rate: u8) void {
        ch.porta_on = true;
        if (!ch.v.active or ch.target_freq == 0 or rate == 0) return;
        const step: i32 = @as(i32, rate) * 4;
        // A glide lands on its target and never cuts (s161, XXVII —
        // `tangerine fascination`): an Amiga-slides step past the period
        // ladder's top (1712*8363 - f*n <= 0, e.g. GF0 at G#6) is out of
        // range for Fxx, which ends the note, but under Gxx the target is
        // in range and both players go straight there — measured on
        // openmpt and Schism, every GF0 in the song's lead channels.
        const lin = self.mod.flags.linear_slides;
        if (ch.v.freq < ch.target_freq) {
            ch.v.freq = @min(slideFreq(lin, ch.v.freq, step), ch.target_freq);
        } else if (ch.v.freq > ch.target_freq) {
            ch.v.freq = @max(slideFreq(lin, ch.v.freq, -step), ch.target_freq);
        }
        // ... and a glide that ARRIVES leaves no target behind (s162,
        // PortaReset.it's row 5): an Fxx away from the note and a later
        // G00 stay where the Fxx left them, on openmpt and Schism alike.
        if (ch.v.freq == ch.target_freq) ch.target_freq = 0;
    }

    fn doVibrato(self: *Player, ch: *Channel, tick0: bool) void {
        // old-effects mode: position does not advance on the first tick
        if (tick0 and self.mod.flags.old_effects) return;
        ch.vib_pos +%= ch.mem_vib_speed *% 4;
        // temporary delta applied in updateVoices (out_freq)
    }

    /// PANBRELLO, one tick (s147, XXV.f). MEASURED off openmpt 0.8.9
    /// with the DC probe — `internal_docs/BATTERY.md` § Yxy PANBRELLO
    /// carries every clause and the probe that settled it. READ THEN
    /// ADVANCE: the value applied on a tick is the one AT the current
    /// position, so a fresh `Yxy` applies entry 0 on its own first
    /// tick; the step is `speed`, a quarter of vibrato's, which is
    /// ITTECH's "table 4 times larger (hence 4 times slower)". Runs on
    /// EVERY tick, tick 0 included.
    fn doPanbrello(self: *Player, ch: *Channel) void {
        _ = self;
        const depth: i32 = ch.mem_pan_depth;
        const raw: i32 = blk: {
            if (ch.pan_waveform == 3) {
                // RANDOM — ITTECH: "if the waveform is set to random,
                // then the 'speed' part of the command is interpreted
                // as a delay". Measured: one value drawn every `speed`
                // ticks (the first on the very first tick), and every
                // tick at speed 0. The range is -64..63.
                if (ch.pan_rnd_count == 0) {
                    ch.rng = ch.rng *% 1103515245 +% 12345;
                    ch.pan_rnd_val = @as(i32, @intCast((ch.rng >> 16) % 128)) - 64;
                    ch.pan_rnd_count = ch.mem_pan_speed;
                }
                if (ch.pan_rnd_count > 0) ch.pan_rnd_count -= 1;
                break :blk ch.pan_rnd_val;
            }
            const v: i32 = switch (ch.pan_waveform) {
                1 => tables.ramp_down_table[ch.pan_pos],
                2 => tables.square_table[ch.pan_pos],
                else => tables.sine_table[ch.pan_pos],
            };
            ch.pan_pos +%= ch.mem_pan_speed;
            break :blk v;
        };
        // the depth scale, on IT's 0..256 pan scale: (wave*depth+2)/8
        // TRUNCATED TOWARDS ZERO, which is why the negative half of a
        // waveform lands one unit short of the positive one (measured
        // at depth 8: the sine's -64 reads -63).
        ch.pan_brello = @divTrunc(raw * depth + 2, 8);
    }

    /// One tick of the tremor, on EVERY tick of an `I` row, tick 0
    /// included (s165, XXVII.f — a DC probe, tests/corpus/inst/tremor.it:
    /// `I11` on a fresh channel reads on, off, on … from the row's first
    /// tick on openmpt and Schism alike; DUET waited a tick and added one
    /// to both times). A phase that has run out opens the other; the
    /// phase and its count CARRY across a new note (neither player
    /// restarts them) and stand still on a row without an `I`, and on a
    /// channel with nothing sounding.
    fn doTremor(self: *Player, ch: *Channel) void {
        _ = self;
        if (!ch.tremor_run or !ch.v.active) return;
        if (ch.tremor_left > 0) {
            ch.tremor_left -= 1;
        } else {
            ch.tremor_on = !ch.tremor_on;
            ch.tremor_left = if (ch.tremor_on) ch.mem_tremor >> 4 else ch.mem_tremor & 0xF;
        }
    }

    fn doRetrig(self: *Player, ch: *Channel, param: u8, tick0: bool) void {
        var p = param;
        if (p != 0) ch.mem_retrig = p else p = ch.mem_retrig;
        const x = p >> 4;
        // y = 0 RETRIGGERS EVERY TICK (s161, XXVII — `onslaught`'s Q60
        // chops): the count re-arms at y and fires once it is reached,
        // so a 0 fires on every later tick — Q60 at ×2/3 each tick, and
        // a Q00 with no memory restarting the sample each tick, measured
        // on openmpt and Schism alike. DUET returned early and never
        // retriggered.
        const y = p & 0xF;
        // A NOTE ROW LOADS THE COUNTDOWN (s158-d, XXVII.d/6). The row's
        // own first tick is the note, not one of the y: openmpt and
        // Schism restart a Q03 note on ticks 3, 6, 9 after it, and DUET
        // restarted it on 2, 5, 8 (retrig-short.it's looping half,
        // measured). `tick_was_new_row` is false on an SEx repetition,
        // which counts like any later tick. Any note-column entry
        // loads it, `===` and `^^^` included.
        if (tick0 and self.tick_was_new_row and ch.cell.note != 0) {
            ch.retrig_count = 0;
            return;
        }
        ch.retrig_count += 1;
        if (ch.retrig_count >= y) {
            if (!ch.v.active) return;
            ch.retrig_count = 0;
            // THE RETRIGGER CROSSFADES (s160, THE DECLICK): the sound
            // that was playing ramps out as a tail, its waveform still
            // running, while the restarted voice rises from zero —
            // measured on a position ramp, Q03: 4317 falling to 65 over
            // 46 samples on openmpt (45 on Schism) under the new start.
            self.spawnTail(&ch.v);
            ch.v.cur_l = 0;
            ch.v.cur_r = 0;
            ch.v.ramp_n = 0;
            ch.v.fast_ramp = true;
            ch.v.pos = 0;
            ch.v.reverse = false;
            ch.v.vol = switch (x) {
                0, 8 => ch.v.vol,
                1 => ch.v.vol - 1,
                2 => ch.v.vol - 2,
                3 => ch.v.vol - 4,
                4 => ch.v.vol - 8,
                5 => ch.v.vol - 16,
                6 => @divTrunc(ch.v.vol * 2, 3),
                7 => ch.v.vol >> 1,
                9 => ch.v.vol + 1,
                0xA => ch.v.vol + 2,
                0xB => ch.v.vol + 4,
                0xC => ch.v.vol + 8,
                0xD => ch.v.vol + 16,
                0xE => @divTrunc(ch.v.vol * 3, 2),
                0xF => ch.v.vol << 1,
                else => ch.v.vol,
            };
            ch.v.vol = std.math.clamp(ch.v.vol, 0, MAX_VOL);
        }
    }

    /// The vibrato/tremolo waveform at `pos` (s147, XXV.k: IT's own
    /// tables, the same ones `Yxy` panbrello reads and the same shapes
    /// the sample auto-vibrato block has had inline since I.3d). The
    /// SQUARE is the one that moved: unipolar, 64 then 0, never -64.
    fn waveValue(ch: *Channel, waveform: u8, pos: u8) i32 {
        return switch (waveform) {
            1 => tables.ramp_down_table[pos],
            2 => tables.square_table[pos],
            3 => blk: { // random: deterministic per-channel LCG
                ch.rng = ch.rng *% 1103515245 +% 12345;
                break :blk @as(i32, @intCast((ch.rng >> 16) % 129)) - 64;
            },
            else => tables.sine_table[pos],
        };
    }

    // -------------------------------------------------- frequency helpers

    fn freqSlide(self: *Player, ch: *Channel, slide: i32) void {
        const nf = slideFreq(self.mod.flags.linear_slides, ch.v.freq, slide);
        // IT cuts notes whose frequency slides out of range (DoubleSlide.it:
        // "the last few rows should stay silent")
        if (nf >= FREQ_CUT_HI or nf <= FREQ_CUT_LO) {
            self.cutVoice(&ch.v);
            return;
        }
        ch.v.freq = nf;
    }

    const FREQ_CUT_HI: i32 = 1 << 30; // ~1 GHz: far past audio, IT would overflow
    const FREQ_CUT_LO: i32 = 1; // slid down to nothing

    // ---------------------------------------------------------- envelopes

    fn envEval(env: *const itf.Envelope, pos: i32) i32 {
        const last: usize = env.nodes - 1;
        if (pos <= 0) return env.points[0].value;
        if (pos >= env.points[last].tick) return env.points[last].value;
        var i: usize = 0;
        while (i < last and @as(i32, env.points[i + 1].tick) <= pos) : (i += 1) {}
        const t0: i32 = env.points[i].tick;
        const t1: i32 = env.points[i + 1].tick;
        const v0: i32 = env.points[i].value;
        const v1: i32 = env.points[i + 1].value;
        if (t1 <= t0) return v0;
        return v0 + @divTrunc((v1 - v0) * (pos - t0), t1 - t0);
    }

    /// openmpt `InstrumentEnvelope::GetValueFromPosition(pos, 512, 64)`
    /// minus 256, over our RAW signed −32..+32 storage (their internal
    /// is raw + 32). The reference interpolates in a 1/65536
    /// fixed-point domain and rounds ONCE at the end, so ramps resolve
    /// to 1/8 of an envelope unit — this is the domain BOTH the pitch
    /// and the filter role consume (ProcessPitchFilterEnvelope hands
    /// the same ±256 to the slide tables and to SetupChannelFilter).
    fn envEvalScaled(env: *const itf.Envelope, pos: i32) i32 {
        const PREC: i64 = 1 << 16;
        return @intCast(@divTrunc(envFixed(env, pos, 32) * 512 + PREC / 2, PREC) - 256);
    }

    /// THE VOLUME ENVELOPE AT 0..256 (s165, XXVII.f — F22). openmpt's
    /// ProcessVolumeEnvelope reads GetValueFromPosition(envpos, 256): the
    /// same 1/65536 walk as the pitch/filter role over the 0..64 values,
    /// rounded once to 0..256; Schism reads its values << 2. The 0..64
    /// integer walk DUET used moved a ramp under one unit a tick every
    /// OTHER tick — Off-Porta's release rose 380, 380, 384 -> 571 where
    /// both players ramp one step a tick. `envEval` stays the PAN law.
    /// (s149's "do not merge them" was this question; the answer is one
    /// walk, two read-outs.)
    fn envVol256(env: *const itf.Envelope, pos: i32) i32 {
        const PREC: i64 = 1 << 16;
        return @intCast(@divTrunc(envFixed(env, pos, 0) * 256 + PREC / 2, PREC));
    }

    /// The fixed-point walk both read-outs share: the envelope at `pos` as
    /// (value + bias) / 64 in 1/65536 units, clamped to 0..1.
    fn envFixed(env: *const itf.Envelope, pos: i32, bias: i64) i64 {
        const PREC: i64 = 1 << 16;
        const last: usize = env.nodes - 1;
        var pt: usize = last;
        for (0..last) |i| {
            if (pos <= env.points[i].tick) {
                pt = i;
                break;
            }
        }
        const x2: i32 = env.points[pt].tick;
        var value: i64 = 0;
        if (pos >= x2) {
            value = @divTrunc((@as(i64, env.points[pt].value) + bias) * PREC, 64);
        } else {
            var x1: i32 = 0;
            if (pt > 0) {
                value = @divTrunc((@as(i64, env.points[pt - 1].value) + bias) * PREC, 64);
                x1 = env.points[pt - 1].tick;
            }
            if (x2 > x1 and pos > x1) {
                const v2 = @divTrunc((@as(i64, env.points[pt].value) + bias) * PREC, 64);
                value += @divTrunc(@as(i64, pos - x1) * (v2 - value), @as(i64, x2 - x1));
            }
        }
        return std.math.clamp(value, 0, PREC);
    }

    const EnvResult = struct { value: i32, ended: bool, apply: bool };

    /// One envelope tick — openmpt's IT law, mirrored from Sndmix.cpp
    /// under kITEnvelopePositionHandling (EnvLoops.it / EnvOffLength.it
    /// / s77.it): the counter advances FIRST — "update the position
    /// before we actually process", the 1-shifted counter that makes
    /// pausing exact — and only while ENABLED (S7x freezes it, the
    /// value keeps applying). The wrap bounds are the sustain or loop
    /// window with ends +1, the sustain check reads the PREVIOUS
    /// tick's keyoff, and `ended` fires once the counter has walked
    /// past a bound-less last node. Then the value is evaluated at
    /// pos-1; pos 0 (an envelope DISABLED at its own trigger) applies
    /// nothing at all.
    fn envTick(env: *const itf.Envelope, st: *EnvState, keyoff_prev: bool) EnvResult {
        var ended = false;
        if (st.enabled) {
            var position = st.pos;
            const last: i32 = env.points[env.nodes - 1].tick;
            var start: i32 = last;
            var end: i32 = last;
            // a RELEASED sustain point sitting exactly on the loop end
            // stops the loop (the EnvLoops.it wiki law; scored against
            // the oracle's render both ways — with the escape the row
            // reads +0.82, without it +0.81)
            const sus_escape = env.sustain and keyoff_prev and
                env.points[env.sus_end].tick == env.points[env.loop_end].tick;
            if (env.sustain and !keyoff_prev) {
                start = env.points[env.sus_begin].tick;
                end = @as(i32, env.points[env.sus_end].tick) + 1;
            } else if (env.loop and !sus_escape) {
                start = env.points[env.loop_begin].tick;
                end = @as(i32, env.points[env.loop_end].tick) + 1;
            } else if (position > end) {
                ended = true;
            }
            if (position >= end) position = start;
            st.pos = position + 1;
        }
        const apply = st.pos != 0;
        const value = if (apply) envEval(env, st.pos - 1) else 0;
        return .{ .value = value, .ended = ended, .apply = apply };
    }

    /// Per-tick envelope/fade processing + final gain computation for one
    /// voice. `pan`/`chan_vol`/`note_vol` come live from the channel for fg
    /// voices, frozen from the voice itself for bg voices.
    fn voiceTick(self: *Player, v: *Voice, note_vol: i32, chan_vol: i32, pan_in: i32) void {
        if (!v.active) return;
        if (v.ramp_out) { // a cut's tail: nothing but the ramp to zero
            v.tgt_l = 0;
            v.tgt_r = 0;
            return;
        }

        var env_vol: i32 = 256; // THE VOLUME ENVELOPE, 0..256 (s165, F22)
        // the trigger-drawn pan offset (PPS + random pan) rides ON TOP
        // of wherever the channel pan currently is, before the pan
        // envelope — the zero case skips the clamp so no-swing voices
        // take the exact pre-I.2e path
        var pan = if (v.swing_pan != 0)
            std.math.clamp(pan_in + v.swing_pan, 0, 64)
        else
            pan_in;

        if (v.ins) |ip| {
            // apply-vs-advance (I.3d+): an envelope APPLIES while the
            // instrument declares it OR the voice flag is on (S78/S7A/
            // S7C can enable one the file left off), and ADVANCES only
            // on the voice flag — so S77-family pauses freeze the
            // position while the frozen value keeps sounding (s77.it,
            // S7B_StillAppliesFilter — openmpt IsEnvelopeProcessed).
            if (v.env_vol.enabled or ip.vol_env.on) {
                const r = envTick(&ip.vol_env, &v.env_vol, v.keyoff_prev);
                if (r.apply) env_vol = envVol256(&ip.vol_env, v.env_vol.pos - 1);
                if (r.ended) {
                    v.fading = true;
                    // envelope ended at zero -> voice is done, and
                    // its last step ramps out (s160, THE DECLICK)
                    if (env_vol == 0) self.endVoice(v);
                }
            } else if (v.keyoff) {
                v.fading = true;
            }
            if (v.env_pan.enabled or ip.pan_env.on) {
                const r = envTick(&ip.pan_env, &v.env_pan, v.keyoff_prev); // -32..32
                if (r.apply) pan = std.math.clamp(pan + r.value, 0, 64);
            }
            if (v.env_pitch.enabled or (ip.pitch_env.on and !ip.pitch_env.filter)) {
                const r = envTick(&ip.pitch_env, &v.env_pitch, v.keyoff_prev);
                if (r.apply) {
                    // openmpt ProcessPitchFilterEnvelope, MEASURED on
                    // pitch-scale.it (tools/wav_pitch.py, s32): the
                    // ±256 scaled value is HALF A SEMITONE per raw
                    // unit — magnitude capped at 255 (the +32 rung
                    // really reads +1594c, the cap's 6-cent shave),
                    // then the coarse 1/192-octave table scales the
                    // frequency GEOMETRICALLY in linear AND Amiga
                    // mode alike (the reference multiplies the period
                    // by the same table either way). The old
                    // `value * 16` fine units was a QUARTER semitone —
                    // every melodic interval at half height, which is
                    // how moog's staircase lead sounded "too low" to
                    // m64's ear while RMS correlation saw nothing.
                    const ev = envEvalScaled(&ip.pitch_env, v.env_pitch.pos - 1);
                    const l: usize = @min(@abs(ev), 255);
                    const t: i64 = if (ev >= 0) tables.linear_slide_up[l] else tables.linear_slide_down[l];
                    const nf = @divTrunc(@as(i64, v.out_freq) * t, 65536);
                    v.out_freq = @intCast(std.math.clamp(nf, 1, std.math.maxInt(i32)));
                }
            }
            if (v.env_filt.enabled or (ip.pitch_env.on and ip.pitch_env.filter)) {
                // the FILTER role reads the same SIGNED -32..+32
                // nodes as the pitch role (ITTECH — the file domain;
                // schism shifts +32 at load and maps (v-32)*8, we
                // keep the raw byte so the modifier is value*8):
                // +32 -> +256 IS the no-envelope neutral, so the
                // sweep can only close from there; 0 is cutoff x1,
                // -32 shuts it. Recomputed every applying tick — the
                // position-0 trigger tick leaves the IFC seed alone.
                // Since s32 the value comes from envEvalScaled — the
                // same ±256 openmpt hands SetupChannelFilter, so
                // ramps resolve at 1/8 unit instead of snapping to
                // whole nodes' worth of cutoff.
                const r = envTick(&ip.pitch_env, &v.env_filt, v.keyoff_prev);
                if (r.apply) {
                    const m = envEvalScaled(&ip.pitch_env, v.env_filt.pos - 1);
                    self.voiceFilterSetup(v, false, !v.flt_on, m);
                } else {
                    // S7B BEFORE THE ENVELOPE'S FIRST TICK STILL FILTERS
                    // (s164, XXVII.e — S7B_StillAppliesFilter.it: "the
                    // filter should still be applied. In this case, a
                    // filter cutoff equivalent to the midway envelope
                    // value is applied"): an envelope stopped at position
                    // 0 applies modifier 0, cutoff x1 — half the no-
                    // envelope neutral — every tick it stays there
                    // (openmpt's ProcessPitchFilterEnvelope, read).
                    self.voiceFilterSetup(v, false, !v.flt_on, 0);
                }
            }
            if (v.fading) {
                // a KILLED voice fades at the fixed brisk rate: the
                // instrument's own can be slower than the song and
                // `fadeout` 0 would never end (s83)
                v.fadeout_vol -= if (v.killing)
                    4096
                else
                    @as(i32, @intCast(@min(ip.fadeout << 1, 65536)));
                if (v.fadeout_vol <= 0) {
                    v.fadeout_vol = 0;
                    self.endVoice(v); // the last step ramps out (s160)
                }
            }
            // THE ENVELOPE DOT: the newest voice of the watched I##
            // publishes where its envelopes stand this tick. The ins
            // gate (not just the serial) keeps a voice from publishing
            // after the UI moved its watch to another instrument; a
            // dying voice's last publish is NONE, so the dot goes out.
            if (v.serial != 0 and v.serial == self.watch_serial and
                v.ins_idx == self.watch_ins.load(.monotonic))
            {
                // the counter is one past the tick being HEARD (pos-1
                // is what envTick evaluates), so the dot rides pos-1;
                // pos 0 = the apply-nothing trigger tick = no dot yet
                const alive = v.active;
                self.env_pos_pub[0].store(if (alive and v.env_vol.enabled and v.env_vol.pos > 0)
                    @intCast(v.env_vol.pos - 1)
                else
                    ENV_POS_NONE, .monotonic);
                self.env_pos_pub[1].store(if (alive and v.env_pan.enabled and v.env_pan.pos > 0)
                    @intCast(v.env_pan.pos - 1)
                else
                    ENV_POS_NONE, .monotonic);
                // the pitch slot serves BOTH roles: whichever of the
                // two states runs is the one the dot rides (the page
                // draws the same envelope either way)
                self.env_pos_pub[2].store(if (alive and v.env_pitch.enabled and v.env_pitch.pos > 0)
                    @intCast(v.env_pitch.pos - 1)
                else if (alive and v.env_filt.enabled and v.env_filt.pos > 0)
                    @intCast(v.env_filt.pos - 1)
                else
                    ENV_POS_NONE, .monotonic);
            }
        } else if (v.fading) {
            // no instrument (sample mode ~~~): fade at a fixed brisk rate
            v.fadeout_vol -= 4096;
            if (v.fadeout_vol <= 0) {
                v.fadeout_vol = 0;
                self.endVoice(v); // the last step ramps out (s160)
            }
        }

        // s32 — SAMPLE AUTO-VIBRATO, openmpt ProcessSampleAutoVibrato's
        // IT branch (ITTECH's own AX/AH ramp, Schism-identical): the
        // PHASE is read before the speed advance, the sweep (ViR) adds
        // 1/256th-depth units per tick capped at depth*256, the
        // waveform value scales by the swept depth into FINE slide
        // units (depth 32 = ±half a semitone), and the deflection
        // lands as a COARSE + FINE table delta SUM on a x256
        // fixed-point frequency — geometric in linear and Amiga mode
        // alike. It runs for every voice INCLUDING key-off releases
        // and NNA tails, which is why moog's lead fades out "with a
        // vibrato" (m64's ear; ins 02 maps every note to sample 04,
        // ViS 21 / ViD 22 / sweep 80). The file's ViT order is IT's
        // own — 0 sine, 1 ramp down, 2 square (UNIPOLAR 64..0), 3
        // random, 4 ramp up (an MPT extension) — NOT the channel-
        // vibrato waveform order, and its ramps are (pos+1)/2, so
        // the channel tables deliberately stay out of this block.
        if (v.smp) |sp| {
            if (sp.vib_depth & 0x7F != 0 and sp.vib_speed != 0) {
                const vibpos: usize = v.autovib_pos;
                var adepth: i32 = v.autovib_depth + sp.vib_rate;
                adepth = @min(adepth, @as(i32, sp.vib_depth & 0x7F) * 256);
                v.autovib_depth = adepth;
                adepth = @divTrunc(adepth, 256);
                v.autovib_pos +%= sp.vib_speed;
                const wave: i32 = switch (sp.vib_type & 7) {
                    1 => 64 - @divTrunc(@as(i32, @intCast(vibpos)) + 1, 2),
                    2 => if (vibpos < 128) @as(i32, 64) else 0,
                    3 => blk: { // random: the I.2e fixed-seed xorshift,
                        // so renders stay reproducible (openmpt
                        // re-rolls; only the statistic could ever
                        // be compared, like rand-vol)
                        var x = self.rng;
                        x ^= x << 13;
                        x ^= x >> 17;
                        x ^= x << 5;
                        self.rng = x;
                        break :blk @as(i32, @intCast((x >> 16) & 0x7F)) - 0x40;
                    },
                    4 => @divTrunc(@as(i32, @intCast(vibpos)) + 1, 2) - 64,
                    else => tables.sine_table[vibpos],
                };
                const vdelta: i32 = @divTrunc(wave * adepth, 64);
                const l: u32 = @abs(vdelta);
                const f256: i64 = @as(i64, v.out_freq) * 256;
                var d: i64 = undefined;
                if (vdelta < 0) {
                    d = @divTrunc(f256 * tables.linear_slide_down[@min(l / 4, 255)], 65536) - f256;
                    if (l & 3 != 0) d += @divTrunc(f256 * tables.fine_linear_slide_down[l & 3], 65536) - f256;
                } else {
                    d = @divTrunc(f256 * tables.linear_slide_up[@min(l / 4, 255)], 65536) - f256;
                    if (l & 3 != 0) d += @divTrunc(f256 * tables.fine_linear_slide_up[l & 3], 65536) - f256;
                }
                v.out_freq = @intCast(std.math.clamp(@divTrunc(f256 + d, 256), 1, std.math.maxInt(i32)));
            }
        }
        v.keyoff_prev = v.keyoff;
        v.calc_vol = if (v.active) @intCast(@divTrunc(@as(i64, std.math.clamp(note_vol, 0, 64)) * env_vol * v.fadeout_vol, 65536)) else 0;
        v.calc_pan = pan;

        if (!v.active or v.muted or v.ramp_out) {
            v.tgt_l = 0;
            v.tgt_r = 0;
            return;
        }
        if (v.unity) {
            // M39's audition: L is L, R is R, at exactly the level the
            // render put in the buffer — the chain below would apply
            // the whole voice scale (PCM_MASTER x GV x MV x pan) a
            // SECOND time to an already-mixed signal (~-13 dB at MV 48).
            v.tgt_l = 1.0;
            v.tgt_r = 1.0;
            return;
        }

        const master: f32 = PCM_MASTER *
            (@as(f32, @floatFromInt(self.global_vol)) / 128.0) *
            (@as(f32, @floatFromInt(self.mod.mix_vol)) / 128.0);
        var amp: f32 = @as(f32, @floatFromInt(std.math.clamp(note_vol, 0, 64))) / 64.0;
        amp *= @as(f32, @floatFromInt(env_vol)) / 256.0;
        amp *= @as(f32, @floatFromInt(v.fadeout_vol)) / 65536.0;
        if (v.swing_vol == 0) {
            amp *= @as(f32, @floatFromInt(v.sample_gvl)) / 64.0;
            amp *= @as(f32, @floatFromInt(v.ins_gbv)) / 128.0;
        } else {
            // random volume: the swing offsets the COMBINED gv term
            // (0..64) and IT clamps the SUM — a physical cap, not a
            // scale, so RV can push a quiet instrument up to 64 but
            // never past it (schism's CLAMP(iv + swing, 0, 64))
            const iv: f32 = @as(f32, @floatFromInt(v.sample_gvl * v.ins_gbv)) / 128.0;
            amp *= std.math.clamp(iv + @as(f32, @floatFromInt(v.swing_vol)), 0.0, 64.0) / 64.0;
        }
        amp *= @as(f32, @floatFromInt(std.math.clamp(chan_vol, 0, 64))) / 64.0;
        amp *= master;

        // THE MONO-FLAGGED SONG (s153, C7) — the header's Flags bit 0
        // OFF is IT's SONG VARIABLES page reading "Playback: Mono",
        // and IT.TXT says what that does, twice: of the mode itself,
        // "When you select mono playback, all stereo commands are
        // essentially ignored", and of the separation two entries
        // above it, "This value has no significance unless stereo
        // playback is selected". So the branch comes FIRST and takes
        // everything with it — the channel pan, the instrument pan,
        // the pan envelope, S8x/Xxx, the default pan, random pan, the
        // separation, SURROUND and PANBRELLO. schismtracker orders it
        // exactly here, ahead of its own surround branch, under a flag
        // it names "secret code for mono".
        //
        // THE LEVEL IS THE CENTRED ONE and not a fold: L = R = amp/2,
        // bit-identical to what the panned branch below gives at p=32,
        // so a mono-flagged song with no surround and no Yxy renders
        // exactly as it did before this branch existed.
        //
        // openmpt does NOT implement this flag at all — measured, 11
        // stamps including Impulse Tracker 1.01's own, the render
        // byte-identical to the same file with the bit set — so the
        // oracle cannot judge a mono-flagged file and the pin is the
        // unit test below plus tests/corpus/inst/mono-flag.it's own
        // written signature. SETTLED § DUET PLAYS IMPULSE TRACKER'S
        // LAW is why we take IT's side of that.
        if (!self.mod.flags.stereo) {
            const half = amp * 0.5;
            v.tgt_l = half;
            v.tgt_r = half;
            return;
        }

        // IT SURROUND — the Dolby-style phase trick, not a pan
        // position: the voice sits dead centre and one side is
        // INVERTED, so a Pro Logic decoder steers it to the rear and a
        // mono fold-down cancels it to nothing. openmpt keeps L and
        // negates R (measured sample-exact: the same channel forced to
        // pan 32 renders an IDENTICAL left side, 48000/48000 frames);
        // schism negates the other side, which decodes the same. The
        // oracle picks the sign. Separation and the pan envelope do not
        // reach it — both references leave the panned branch entirely.
        if (v.surround) {
            const half = amp * 0.5;
            v.tgt_l = half;
            v.tgt_r = -half;
            return;
        }

        // pan separation (the header's Sep, 0..128): the mono branch
        // above already left, so this line is the stereo song's alone
        const sep: i32 = self.mod.pan_sep;
        const p2 = 32 + @divTrunc((pan - 32) * sep, 128);
        // PANBRELLO (s147, XXV.f) rides IT's own 0..256 pan scale, so
        // the sum is taken there: our 0..64 position times four, plus
        // Yxy's offset, CLAMPED (never wrapped — measured: XFF + a
        // +120 swing parks at hard right, X00 - 120 at hard left).
        // p*4/256 == p/64 exactly in binary, so a song with no Yxy
        // renders bit-identically to before this line existed.
        var p256: i32 = std.math.clamp(p2, 0, 64) * 4;
        if (v.pan_brello != 0) p256 = std.math.clamp(p256 + v.pan_brello, 0, 256);
        const fpan: f32 = @as(f32, @floatFromInt(p256)) / 256.0;
        v.tgt_l = amp * (1.0 - fpan);
        v.tgt_r = amp * fpan;
    }

    // -------------------------------------------------- per-tick voice update

    fn updateVoices(self: *Player) void {
        for (&self.channels) |*ch| {
            const v = &ch.v;
            if (!v.active) {
                v.tgt_l = 0;
                v.tgt_r = 0;
                continue;
            }
            v.muted = ch.muted;
            v.chan_vol = ch.chan_vol;
            v.pan = ch.pan;
            v.surround = ch.surround;
            v.pan_brello = ch.pan_brello;

            var f: i64 = v.freq;

            // S11 GLISSANDO (s165, XXVII.f): while a tone portamento has
            // run since the note, the voice SOUNDS the semitone at or above
            // its running pitch on its sample's own ladder; the glide walks
            // on underneath (F29's arrival reads `v.freq`, never this).
            if (ch.glissando and ch.porta_on) {
                if (v.smp) |smp| f = frequencyFromNote(glissandoNote(v.freq, smp.c5speed), smp.c5speed);
            }

            // arpeggio (Jxy): tick % 3 -> +0 / +x / +y semitones
            if (ch.cell.fx == fxIdx('J') and ch.mem_arp != 0) {
                const step = self.ticks_since_row % 3;
                const semis: u8 = switch (step) {
                    1 => ch.mem_arp >> 4,
                    2 => ch.mem_arp & 0xF,
                    else => 0,
                };
                if (semis != 0) {
                    f = @divTrunc(f * tables.linear_slide_up[@as(usize, semis) * 16], 65536);
                }
            }

            // vibrato: temporary pitch delta
            const fx_vib = ch.cell.fx == fxIdx('H') or ch.cell.fx == fxIdx('U') or
                ch.cell.fx == fxIdx('K');
            // a cell still waiting on its SDx has not been read yet
            // (s158-d, XXVII.d/5): its volume-column vibrato waits too
            const vc_vib = ch.cell.volcmd == .vibrato and ch.note_delay == 0;
            if ((fx_vib or vc_vib) and ch.mem_vib_depth != 0) {
                const raw: i32 = waveValue(ch, ch.vib_waveform, ch.vib_pos); // -64..64
                var delta: i32 = @divTrunc(raw * @as(i32, ch.mem_vib_depth), 64);
                if (ch.cell.fx == fxIdx('U')) delta = @divTrunc(delta, 4); // fine vibrato
                if (self.mod.flags.old_effects) delta = -delta;
                // THEY ADD UP (VibratoDouble.it, measured s147 XXV.j): the
                // two columns are SEPARATE vibrato commands reading one
                // shared depth, so a row carrying both swings TWICE as
                // far. The position already advances twice — doVibrato
                // runs once per command — and the file's own baked
                // reference channel says both halves are right.
                if (fx_vib and vc_vib) delta *= 2;
                f = slideFreq(self.mod.flags.linear_slides, @intCast(f), delta);
            }

            v.out_freq = @intCast(std.math.clamp(f, 1, std.math.maxInt(i32)));

            // tremolo: temporary volume delta
            var nv: i32 = v.vol;
            if (ch.cell.fx == fxIdx('R') and ch.mem_trem != 0) {
                // READ THEN ADVANCE (s149, XXVI.a/7 — F73). schism's
                // fx_tremolo reads `sine_table[trempos]` and only then
                // writes `trempos + 4*speed` back, so a fresh `Rxy`
                // applies entry 0 on its own first tick. DUET stepped
                // first and was one `speed*4` ahead for the whole
                // command: the sine probe read 4 11 17 where the oracle
                // read 0 6 11. This is the same law XXV.f measured for
                // panbrello with the DC probe.
                const raw: i32 = waveValue(ch, ch.trem_waveform, ch.trem_pos);
                ch.trem_pos +%= (ch.mem_trem >> 4) *% 4;
                nv += @divTrunc(raw * @as(i32, ch.mem_trem & 0xF), 32);
            }
            // tremor gate
            if (ch.cell.fx == fxIdx('I') and ch.tremor_run and !ch.tremor_on) nv = 0;
            ch.mod_vol = std.math.clamp(nv, 0, MAX_VOL);

            self.voiceTick(v, ch.mod_vol, ch.chan_vol, ch.pan);
            if (v.active and !v.ramp_out) {
                const ins_vol: i64 = @divTrunc(@as(i64, v.sample_gvl) * v.ins_gbv, 128);
                ch.calc_u = @as(i64, v.calc_vol) * @as(i64, self.global_vol) * 2 *
                    std.math.clamp(ch.chan_vol, 0, 64) * ins_vol;
                ch.calc_pan = v.calc_pan;
            }
            if (self.trace_state_mask != 0 and v.active and v.host_chan < 64 and
                (self.trace_state_mask >> @intCast(v.host_chan)) & 1 != 0)
                self.traceState(v, 0);
        }

        for (&self.bg, 0..) |*v, k| {
            if (!v.active) continue;
            v.out_freq = v.freq;
            self.voiceTick(v, v.vol, v.chan_vol, v.pan);
            if (self.trace_state_mask != 0 and v.active and !v.ramp_out and v.host_chan < 64 and
                (self.trace_state_mask >> @intCast(v.host_chan)) & 1 != 0)
                self.traceState(v, @intCast(1 + k));
        }

        // Per-channel VU for the visualizer. |tgt_l| + |tgt_r| is exactly
        // the voice's amp product (pan splits sum back to 1; a SURROUND
        // voice's halves cancel unless taken absolute), but gain alone
        // is NOT what you hear: a 1.7 s one-shot retriggered every 480 ms
        // holds full gain forever, so the meter pinned at maximum and the
        // note flashes (upward level jumps) died after the first hit —
        // m64's bam1 catch. Multiplying in src_peak, the loudest |sample|
        // the voice actually read since the last tick, makes the meter
        // follow the SOUND: the kick's tail decays, the next hit jumps.
        const master: f32 = PCM_MASTER *
            (@as(f32, @floatFromInt(self.global_vol)) / 128.0) *
            (@as(f32, @floatFromInt(self.mod.mix_vol)) / 128.0);
        if (master > 0.0001) {
            var lv: [itf.MAX_CHANNELS]f32 = @splat(0);
            for (&self.channels, 0..) |*ch, i| {
                if (ch.v.active and !ch.v.muted)
                    lv[i] = (@abs(ch.v.tgt_l) + @abs(ch.v.tgt_r)) * ch.v.src_peak;
            }
            for (&self.bg) |*v| {
                if (v.active and v.host_chan < itf.MAX_CHANNELS) {
                    const a = (@abs(v.tgt_l) + @abs(v.tgt_r)) * v.src_peak;
                    if (a > lv[v.host_chan]) lv[v.host_chan] = a;
                }
            }
            for (&self.vu_levels, 0..) |*slot, i| {
                const u: u8 = @intFromFloat(std.math.clamp(lv[i] / master, 0.0, 1.0) * 255.0);
                slot.store(u, .monotonic);
            }
        }
        // one tick per measurement window (the spans just mixed)
        for (&self.channels) |*ch| ch.v.src_peak = 0;
        for (&self.bg) |*v| v.src_peak = 0;
    }

    // ------------------------------------------------------------- mixing

    fn mixSpan(self: *Player, out: []f32, base: usize) void {
        // ONE Taps for the whole span, handed to both halves: the PCM
        // side writes at its own offsets, the SID side at its lane
        // offsets, and neither has to know where the span sits (M32).
        const tp = self.tapsAt(base, out.len / 2);
        self.mixPcmSpan(out, tp);
        // SID chips render the same span: register writes from this tick
        // boundary land sample-accurately, like the engine's own lanes —
        // at THE SONG LEVEL (XIX), read once per span like the PCM
        // side's own `master`, so a Vxx fades the whole duet
        const lvl = self.songLevel();
        if (self.sid_render_fn) |f| f(self.sid_render_ctx, out, tp, lvl);
        // ... and DUST's own instances, on the same boundary (XIII)
        if (self.dust_render_fn) |f| f(self.dust_render_ctx, out, tp, lvl);
        // ... and DUSK's, one block over (XIV)
        if (self.dusk_render_fn) |f| f(self.dusk_render_ctx, out, tp, lvl);
    }

    /// The PCM half of a span: every channel voice + the background
    /// pool. With the whole room bypassed this is the pre-mixer code,
    /// byte for byte — voices add straight into the bus (M17: bypass =
    /// the old path; byte identity is an order-of-additions fact).
    /// The IT-SUM stage (EQ and/or fader — EQ first, the signal path)
    /// sums the PCM side in `sum_buf` and adds the result into the
    /// bus, sliced at the buffer's capacity; per-channel EQs (I.3c)
    /// swap the plain voice walk for the scratch walk below. Every
    /// path ends with the exact sum meter: `out`/`sum_buf` holds ONLY
    /// this span's PCM at the scan (the bus was zeroed by the callback
    /// and each region is written once).
    fn mixPcmSpan(self: *Player, out: []f32, taps: fxm.Taps) void {
        const sum_stage = self.sum_on or self.sum_eq.on;
        const sending = taps.any and (self.any_chan_send or self.any_sum_send);
        // XVIII THE SCOPE — a probed channel (or the keyboard, while
        // the song runs) needs its own samples alone, which is exactly
        // what the EQ walk's scratch already does for a channel with a
        // band dialed. So the probe is a THIRD reason to take that
        // road, and the walk itself does not change. Note this puts a
        // probed channel's addition in the scratch's order instead of
        // the bus's: a last-bit difference the LIVE mix can have and a
        // RENDER never sees, because no headless road arms a probe.
        const pcode = self.probeArmed();
        const probing = pcode != 0 and
            (tapm.probeIndexOf(pcode, .it_chan) != null or
                tapm.codeIs(pcode, .pcm_jam, 0));
        if (!sum_stage and !self.any_chan_eq and !sending and !probing) {
            for (&self.channels) |*ch| self.mixVoice(&ch.v, out);
            for (&self.bg) |*v| self.mixVoice(v, out);
            self.scanSumPeak(out);
            return;
        }
        var off: usize = 0;
        while (off < out.len) {
            const n: usize = @min(out.len - off, self.sum_buf.len); // usize: @min narrows to the bound (GOTCHAS)
            const span = out[off .. off + n];
            const sub = if (sending) taps.sub(off / 2, n / 2) else fxm.Taps{};
            const dest = if (sum_stage) d: {
                const sb = self.sum_buf[0..n];
                @memset(sb, 0);
                break :d sb;
            } else span;
            if (!self.any_chan_eq and !(sending and self.any_chan_send) and !probing) {
                for (&self.channels) |*ch| self.mixVoice(&ch.v, dest);
                for (&self.bg) |*v| self.mixVoice(v, dest);
            } else {
                self.mixChannelsEq(dest, n, sub, pcode);
            }
            if (sum_stage) {
                if (self.sum_eq.on) self.sum_eq.processStereo(dest);
                if (self.sum_on)
                    self.sum_ramp.apply(dest, self.sum_tgt, self.rate);
                self.scanSumPeak(dest);
                // THE IT-SUM's OWN SEND (M32): one knob puts the whole
                // PCM side into a unit, and it taps POST its fader —
                // `dest` is this span's PCM and nothing else, the same
                // fact the sum meter has always relied on.
                if (sending and self.any_sum_send)
                    sub.addStrip(dest, self.sum_send_g);
                for (dest, 0..) |s, i| span[i] += s;
            } else {
                self.scanSumPeak(span);
                if (sending and self.any_sum_send)
                    sub.addStrip(span, self.sum_send_g);
            }
            off += n;
        }
    }

    /// The per-channel EQ walk: an EQ'd channel claims the ONE shared
    /// scratch — its foreground voice plus its host_chan background
    /// voices (the VU's fold, so an NNA tail keeps its channel's EQ) —
    /// runs its bands in place, and adds the scratch at the channel's
    /// position in the walk. Channels without an EQ mix direct, and
    /// the trailing loop covers background voices whose host has none
    /// (jam previews included: JAM_HOST is no strip — they ride the
    /// IT-SUM like everything PCM).
    fn mixChannelsEq(self: *Player, dest: []f32, n: usize, taps: fxm.Taps, pcode: u32) void {
        for (&self.channels, 0..) |*ch, ci| {
            const eq = &self.chan_eqs[ci];
            const send = if (taps.any) self.chan_send_g[ci] else [_]f32{0} ** fxm.N_UNITS;
            const sends = taps.any and fxm.anyGain(send);
            const probe_this = tapm.codeIs(pcode, .it_chan, ci);
            if (!eq.on and !sends and !probe_this) {
                self.mixVoice(&ch.v, dest);
                continue;
            }
            const sc = self.eq_scratch[0..n];
            @memset(sc, 0);
            self.mixVoice(&ch.v, sc);
            for (&self.bg) |*v| {
                if (v.active and v.host_chan == ci) self.mixVoice(v, sc);
            }
            if (eq.on) eq.processStereo(sc);
            // the scratch IS the channel strip — post its own volume,
            // pan and EQ — so this is a POST-FADER send by construction
            if (sends) taps.addStrip(sc, send);
            // ... and the probe's source law says the same words: the
            // strip, alone, before the room (XVIII)
            if (probe_this) if (self.probe) |pr| pr.ring.push(sc);
            for (sc, 0..) |s, i| dest[i] += s;
        }
        // THE KEYBOARD'S OWN VOICES, while the song runs: JAM_HOST is
        // no strip, so they always fall to the trailing walk — the
        // probe gathers them there, in the same scratch, then hands
        // them to the bus exactly as the walk would have.
        if (tapm.codeIs(pcode, .pcm_jam, 0)) {
            const sc = self.eq_scratch[0..n];
            @memset(sc, 0);
            for (&self.bg) |*v| {
                if (v.active and v.host_chan == JAM_HOST) self.mixVoice(v, sc);
            }
            if (self.probe) |pr| pr.ring.push(sc);
            for (sc, 0..) |s, i| dest[i] += s;
        }
        for (&self.bg) |*v| {
            if (!v.active) continue;
            if (v.host_chan == JAM_HOST and tapm.codeIs(pcode, .pcm_jam, 0))
                continue; // taken by the probe's own pass above
            if (v.host_chan < self.chan_eqs.len and
                (self.chan_eqs[v.host_chan].on or
                    (taps.any and fxm.anyGain(self.chan_send_g[v.host_chan])) or
                    tapm.codeIs(pcode, .it_chan, v.host_chan)))
                continue; // folded above
            self.mixVoice(v, dest);
        }
    }

    fn scanSumPeak(self: *Player, buf: []f32) void {
        var peak: f32 = 0;
        for (buf) |s| peak = @max(peak, @abs(s));
        // max-accumulate; the UI swap(0)s per frame, so the meter is
        // the exact peak since its last read (short tail spans cannot
        // overwrite a loud one)
        const prev: f32 = @bitCast(self.sum_peak_pub.load(.monotonic));
        self.sum_peak_pub.store(@bitCast(@max(peak, prev)), .monotonic);
    }

    /// I.3d — the filter feedback clamp both references share (schism
    /// FlitClip, openmpt ClipFilter): the STORED delay values read
    /// back clamped to twice full scale, so silly resonance saturates
    /// instead of ringing off — part of the authentic IT sound
    /// (1_channel_moog runs resonance 111). Applied at READ, the
    /// stored value stays raw, exactly like both references.
    inline fn flitClip(x: f32) f32 {
        return std.math.clamp(x, -2.0, 2.0);
    }

    /// THE DECLICK'S TWO LENGTHS (s160): a RISING gain slews over
    /// 363 us and a FALLING one over 952 us, rounded to whole samples
    /// at the output rate — 17 and 46 at 48 kHz, 16 and 42 at 44.1 kHz.
    /// openmpt's MixerSettings defaults (VolumeRampUp/DownMicroseconds)
    /// and Schism's VOLUMERAMPUPLEN/DOWNLEN carry the same two numbers,
    /// and a DC probe reads them off both renders sample by sample
    /// (Schism truncates where openmpt rounds: 45 samples down, not 46).
    const RAMP_UP_US: u64 = 363;
    const RAMP_DOWN_US: u64 = 952;
    /// A slide's ramp spans the whole tick, but never more than this
    /// (measured at tempo 32, a 3750-sample tick: both players land at
    /// sample 2048 and hold).
    const RAMP_TICK_MAX: u32 = 2048;

    fn rampSamples(self: *const Player, us: u64) u32 {
        return @intCast(@max((us * self.rate + 500_000) / 1_000_000, 1));
    }

    /// Arm this tick's gain ramp: from wherever the voice's gain IS
    /// (a ramp still in flight included) to the targets `voiceTick`
    /// just set. THE LAW, as both reference players mix it (s160,
    /// measured on openmpt 0.8.9 and Schism with DC probes):
    ///
    /// - a gain that RISES (either side) takes 363 us, one that falls
    ///   952 us — `rampSamples`;
    /// - a change BETWEEN TWO AUDIBLE LEVELS that no command SET — a
    ///   `Dxy`/`Nxy` slide, an envelope node, the fadeout, tremolo, a
    ///   pan slide — spreads over the WHOLE TICK instead, never shorter
    ///   than the direction's own length and never longer than 2048
    ///   samples (`D08` on a 6144 DC: 5752 half a tick in, 5376 at its
    ///   end, on both players);
    /// - a change from or to SILENCE, or one a command set outright
    ///   (`fast_ramp`: a note, a volume, `Mxx`, a pan, a global volume
    ///   change), takes the short length.
    ///
    /// `tick_len` is the tick just starting, in samples; 0 (the
    /// mixer's own fallback) means "not a tick head" and takes the
    /// short length.
    fn armRamp(self: *const Player, v: *Voice, tick_len: u32) void {
        const fast = v.fast_ramp;
        v.fast_ramp = false;
        if (v.cur_l == v.tgt_l and v.cur_r == v.tgt_r) {
            v.ramp_n = 0;
            return;
        }
        // |gain|: a SURROUND voice's right side is negative
        const up = @abs(v.tgt_l) > @abs(v.cur_l) or @abs(v.tgt_r) > @abs(v.cur_r);
        var n = self.rampSamples(if (up) RAMP_UP_US else RAMP_DOWN_US);
        const from_silence = v.cur_l == 0 and v.cur_r == 0;
        const to_silence = v.tgt_l == 0 and v.tgt_r == 0;
        if (!fast and !from_silence and !to_silence and tick_len != 0)
            n = @max(n, @min(tick_len, RAMP_TICK_MAX));
        const nf: f32 = @floatFromInt(n);
        v.ramp_n = n;
        v.step_l = (v.tgt_l - v.cur_l) / nf;
        v.step_r = (v.tgt_r - v.cur_r) / nf;
    }

    /// The tick head's pass over every voice (`render`, after
    /// `updateVoices`). A GLOBAL volume change takes the short ramp on
    /// every voice: openmpt applies it on the mix bus with its own
    /// 17/46-sample ramp (`V40` on a 6144 DC: 46 samples down), and a
    /// per-voice short ramp is that same shape.
    fn armRamps(self: *Player, tick_len: u32) void {
        const gv_moved = self.global_vol != self.ramp_gv;
        self.ramp_gv = self.global_vol;
        for (&self.channels) |*ch| {
            if (!ch.v.active) continue;
            if (gv_moved) ch.v.fast_ramp = true;
            self.armRamp(&ch.v, tick_len);
        }
        for (&self.bg) |*v| {
            if (!v.active) continue;
            if (gv_moved) v.fast_ramp = true;
            self.armRamp(v, tick_len);
        }
    }

    fn mixVoice(self: *Player, v: *Voice, out: []f32) void {
        if (!v.active) return;
        const smp = v.smp orelse return;
        if (smp.data.len == 0) return;
        const frames = out.len / 2;

        // a gain nobody armed (a target set off the tick) still ramps
        if (v.ramp_n == 0 and (v.cur_l != v.tgt_l or v.cur_r != v.tgt_r))
            self.armRamp(v, 0);
        if (v.ramp_n == 0 and @abs(v.cur_l) <= 0.0000001 and @abs(v.cur_r) <= 0.0000001) {
            if (v.ramp_out) {
                v.silence(); // the tail has landed
                return;
            }
            self.advanceOnly(v, frames);
            return;
        }

        const inc: u64 = (@as(u64, @intCast(@max(v.out_freq, 1))) << 32) / self.rate;
        const nch = smp.channels;

        // THE DECLICK (s160): walk the ramp `armRamp` set at the tick
        // head, one step a sample, landing EXACTLY on the target
        var l = v.cur_l;
        var r = v.cur_r;
        var n_left = v.ramp_n;
        const step_l = v.step_l;
        const step_r = v.step_r;
        var peak = v.src_peak; // VU: what the voice actually reads, not its gain
        // I.3d — the IT filter at M17's pinned spot: post-resample,
        // pre-amp/pan, per voice. Hoisted flag: an unfiltered voice's
        // loop is the pre-filter code, byte for byte (the peak then
        // meters the FILTERED sample — resonance shows honestly).
        const flt = v.flt_on;

        var i: usize = 0;
        while (i < frames) : (i += 1) {
            if (n_left != 0) {
                n_left -= 1;
                if (n_left == 0) {
                    l = v.tgt_l;
                    r = v.tgt_r;
                } else {
                    l += step_l;
                    r += step_r;
                }
            }
            const idx: usize = @min(@as(usize, @intCast(v.pos >> 32)), smp.length - 1);
            const frac: f32 = @as(f32, @floatFromInt(@as(u32, @truncate(v.pos)))) /
                4294967296.0;
            const idx2 = nextIndex(v, idx);
            if (nch == 1) {
                const s0: f32 = @floatFromInt(smp.data[idx]);
                const s1: f32 = @floatFromInt(smp.data[idx2]);
                var s = (s0 + (s1 - s0) * frac) / 32768.0;
                if (flt) {
                    const t = s * v.flt_a0 + flitClip(v.flt_y[0][0]) * v.flt_b0 +
                        flitClip(v.flt_y[0][1]) * v.flt_b1;
                    v.flt_y[0][1] = v.flt_y[0][0];
                    v.flt_y[0][0] = t;
                    s = t;
                }
                out[i * 2] += s * l;
                out[i * 2 + 1] += s * r;
                peak = @max(peak, @abs(s));
            } else {
                const l0: f32 = @floatFromInt(smp.data[idx * 2]);
                const l1: f32 = @floatFromInt(smp.data[idx2 * 2]);
                const r0: f32 = @floatFromInt(smp.data[idx * 2 + 1]);
                const r1: f32 = @floatFromInt(smp.data[idx2 * 2 + 1]);
                var sl = (l0 + (l1 - l0) * frac) / 32768.0;
                var sr = (r0 + (r1 - r0) * frac) / 32768.0;
                if (flt) {
                    const tl = sl * v.flt_a0 + flitClip(v.flt_y[0][0]) * v.flt_b0 +
                        flitClip(v.flt_y[0][1]) * v.flt_b1;
                    v.flt_y[0][1] = v.flt_y[0][0];
                    v.flt_y[0][0] = tl;
                    sl = tl;
                    const tr = sr * v.flt_a0 + flitClip(v.flt_y[1][0]) * v.flt_b0 +
                        flitClip(v.flt_y[1][1]) * v.flt_b1;
                    v.flt_y[1][1] = v.flt_y[1][0];
                    v.flt_y[1][0] = tr;
                    sr = tr;
                }
                out[i * 2] += sl * l;
                out[i * 2 + 1] += sr * r;
                peak = @max(peak, @max(@abs(sl), @abs(sr)));
            }
            if (!advance(v, inc)) break;
        }
        v.src_peak = peak;
        if (!v.active) return; // the sample ran out mid-span: silenced, gains zeroed
        v.cur_l = l;
        v.cur_r = r;
        v.ramp_n = n_left;
        if (v.ramp_out and n_left == 0) {
            v.silence(); // the tail has landed
            return;
        }
        if (flt) {
            // span-end denormal flush: a silent stretch's ring-down
            // must not park the delay line in denormal territory
            for (&v.flt_y) |*lane| {
                for (lane) |*z| {
                    if (@abs(z.*) < 1e-20) z.* = 0;
                }
            }
        }
    }

    const LoopInfo = struct { begin: u64, end: u64, pingpong: bool, active: bool };

    /// A loop window the mixer can trust: inside the PCM, and not empty.
    ///
    /// The sample editor writes loop points into the LIVE sample while
    /// the song plays — that IS how you loop by ear — so the pair the
    /// audio thread reads can be mid-edit for a frame. Guarding at the
    /// READ end makes every such pair safe by construction (an
    /// unfinished window is simply not a loop, and the sample plays
    /// through), which is this side's version of SwInstrument.byte()'s
    /// clamp. The loader already sanitizes files the same way, so
    /// nothing that loads today changes behavior.
    fn loopOk(smp: *const itf.Sample, begin: u64, end: u64) bool {
        return end > begin and end <= smp.length;
    }

    fn activeLoop(v: *const Voice) LoopInfo {
        const smp = v.smp.?;
        if (smp.flags.sustain and !v.sus_off and
            loopOk(smp, smp.sus_begin, smp.sus_end))
        {
            return .{
                .begin = smp.sus_begin,
                .end = smp.sus_end,
                .pingpong = smp.flags.pingpong_sus,
                .active = true,
            };
        }
        if (smp.flags.loop and loopOk(smp, smp.loop_begin, smp.loop_end)) {
            return .{
                .begin = smp.loop_begin,
                .end = smp.loop_end,
                .pingpong = smp.flags.pingpong,
                .active = true,
            };
        }
        return .{ .begin = 0, .end = smp.length, .pingpong = false, .active = false };
    }

    /// `S9F` PLAY BACKWARD — turn the voice round, and SEEK first if it
    /// has not moved yet.
    ///
    /// MEASURED against openmpt 0.8.9 with ramp probes (s147, T7 — a
    /// ramp sample decodes the rendered value straight back into a
    /// sample position, so every case reads off one render): a voice
    /// still sitting at position 0 jumps to the END of the window it is
    /// about to run in — the ACTIVE LOOP's end when one is active, be
    /// it normal, ping-pong, sustain or sustain ping-pong, and the last
    /// frame otherwise — so `note` + `S9F` plays the whole sample, or
    /// the whole loop, in reverse. A voice already under way simply
    /// turns round where it stands, which is how a module sweeps a
    /// held note backwards mid-row.
    ///
    /// The `!lp.active` half of the guard is schism's own condition and
    /// it earns its keep: a backward voice that has just reached 0 and
    /// has not been reaped yet gets sent round again instead of dying.
    fn playBackward(ch: *Channel) void {
        const v = &ch.v;
        if (!v.active) return;
        const smp = v.smp orelse return;
        if (smp.length == 0) return;
        const lp = activeLoop(v);
        const note = ch.cell.note >= 1 and ch.cell.note <= 120;
        if (v.pos == 0 and (note or !lp.active)) {
            // the mixer clamps the index, so a loop that ends AT the
            // sample's end needs no special case here
            v.pos = @as(u64, if (lp.active) lp.end else smp.length - 1) << 32;
        }
        v.reverse = true;
    }

    /// A RELEASED sustain loop hands the voice to the normal loop, and
    /// the direction goes with it: both references clear the backward
    /// flag at that hand-off, so an `S9F` run inside a sustain loop
    /// comes out FORWARD. A key-off on a voice with NO sustain loop
    /// leaves the flag alone — the two probes that say so render
    /// byte-identical data chunks (s147, T7).
    fn releaseSustain(v: *Voice) void {
        if (v.smp) |s| {
            if (s.flags.sustain) v.reverse = false;
        }
        v.sus_off = true;
    }

    /// Advance v.pos by inc (respecting loops). Returns false if the voice ended.
    fn advance(v: *Voice, inc: u64) bool {
        const smp = v.smp.?;
        const lp = activeLoop(v);
        const end: u64 = lp.end << 32;
        const begin: u64 = lp.begin << 32;
        const total: u64 = @as(u64, smp.length) << 32;

        if (v.reverse) {
            if (v.pos >= begin + inc) {
                v.pos -= inc;
            } else if (lp.active and lp.pingpong) {
                // THE PING-PONG TURN: reflect off the loop's start.
                v.pos = begin + (begin + inc - v.pos);
                v.reverse = false;
                if (v.pos >= end) v.pos = if (end > 0) end - 1 else 0;
            } else if (lp.active) {
                // A PLAIN LOOP RUN BACKWARDS (S9F) wraps the other way
                // round: off the loop's start, back to its end. The
                // forward branch below is this one mirrored.
                const span = end - begin;
                if (span == 0) {
                    v.silence();
                    return false;
                }
                const under = (begin + inc) - v.pos; // 1..inc past begin
                v.pos = end - 1 - ((under - 1) % span);
            } else {
                // NO LOOP: backward off the sample's start ENDS the
                // voice. openmpt stops it — it does not bounce, and it
                // does not wrap (measured, the ramp probe goes silent
                // and stays silent).
                v.silence();
                return false;
            }
        } else {
            v.pos += inc;
            if (lp.active and v.pos >= end) {
                if (lp.pingpong) {
                    const over = v.pos - end;
                    v.pos = if (end > over + (1 << 32)) end - over - (1 << 32) else begin;
                    v.reverse = true;
                    if (v.pos < begin) v.pos = begin;
                } else {
                    const span = end - begin;
                    if (span == 0) {
                        v.silence();
                        return false;
                    }
                    v.pos = begin + (v.pos - end) % span;
                }
            } else if (v.pos >= total) {
                v.silence();
                return false;
            }
        }
        return true;
    }

    fn advanceOnly(self: *Player, v: *Voice, frames: usize) void {
        if (!v.active or v.out_freq <= 0) return;
        const inc: u64 = (@as(u64, @intCast(v.out_freq)) << 32) / self.rate;
        var i: usize = 0;
        while (i < frames) : (i += 1) {
            if (!advance(v, inc)) return;
        }
    }

    /// index of the "next" sample for interpolation, honoring the active loop
    fn nextIndex(v: *const Voice, idx: usize) usize {
        const smp = v.smp.?;
        const lp = activeLoop(v);
        if (lp.active) {
            if (idx + 1 >= lp.end)
                return if (lp.pingpong) idx else @intCast(lp.begin);
            return idx + 1;
        }
        if (idx + 1 >= smp.length) return idx;
        return idx + 1;
    }
};

// ------------------------------------------------------------ pitch math

/// note: internal 1..120 (1 = C-0). Result in Hz.
pub fn frequencyFromNote(note: u8, c5speed: u32) i32 {
    if (note == 0 or note > 120) return 0;
    const n = note - 1;
    const semi: usize = (n % 12) * 16;
    const oct: u6 = @intCast(n / 12);
    const num: u64 = @as(u64, c5speed) * (@as(u64, tables.linear_slide_up[semi]) << oct);
    const denom: u64 = 65536 << 5; // C-5 (oct 5) is the anchor
    return @intCast(@min(num / denom, std.math.maxInt(i32)));
}

/// THE GLISSANDO'S NOTE (s165, XXVII.f): the lowest note 1..120 whose
/// frequency on this c5speed's ladder is AT OR ABOVE `freq` — a ceiling,
/// not the nearest: measured on openmpt and Schism, a glide up from C-5
/// sounds C#5 from its first step, and one down from E-5 holds E-5 until
/// it has passed D#5. Past the ladder's top, B-9.
pub fn glissandoNote(freq: i32, c5speed: u32) u8 {
    var lo: u8 = 1;
    var hi: u8 = 120;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (frequencyFromNote(mid, c5speed) >= freq) hi = mid else lo = mid + 1;
    }
    return lo;
}

/// slide in "fine linear" units (1/768 octave); n<16 uses the fine table,
/// larger slides use the coarse table (n/4 in 1/192 octave) — schism's
/// csf_fx_do_freq_slide, both linear and Amiga behaviors.
pub fn slideFreq(linear: bool, freq: i32, slide: i32) i32 {
    if (slide == 0 or freq <= 0) return freq;
    var n: u32 = @abs(slide);
    if (linear) {
        if (n > 1020) n = 1020;
        const up = slide > 0;
        var new: i64 = undefined;
        if (n < 16) {
            const t = if (up) tables.fine_linear_slide_up[n] else tables.fine_linear_slide_down[n];
            new = @divTrunc(@as(i64, freq) * t + 32768, 65536); // muldivr (rounded)
        } else {
            const t = if (up) tables.linear_slide_up[@min(n / 4, 255)] else tables.linear_slide_down[@min(n / 4, 255)];
            new = @divTrunc(@as(i64, freq) * t, 65536);
        }
        if (new == freq) new += if (up) 1 else -1; // guarantee movement
        return @intCast(std.math.clamp(new, 1, std.math.maxInt(i32)));
    } else {
        // Amiga: period-domain slide mapped to Hz (schism's algebra)
        const big: i64 = 1712 * 8363;
        const f: i64 = freq;
        const div: i64 = if (slide < 0)
            f * @as(i64, @intCast(n)) + big
        else
            big - f * @as(i64, @intCast(n));
        if (div <= 0) return std.math.maxInt(i32);
        const new = @divTrunc(big * f, div);
        return @intCast(std.math.clamp(new, 1, std.math.maxInt(i32)));
    }
}

/// Drives the tick machine bare over a whole module and checks each stage-A
/// prediction (same condition sidTick uses) against the row that then latches.
/// Answers how many it checked.
fn checkPeek(gpa: std.mem.Allocator, bytes: []const u8) !usize {
    const m = try @import("../it/loader.zig").load(gpa, bytes);
    defer m.deinit();

    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(m, 48000);
    p.loop_song = false;
    p.playing.store(true, .release);

    var predicted: ?Player.NextPos = null;
    var checked: usize = 0;
    var ticks: usize = 0;
    while (!p.ended and ticks < 200000) : (ticks += 1) {
        p.processTick();
        if (p.ended) break;
        if (p.tick_was_new_row) {
            if (predicted) |np| {
                try std.testing.expectEqual(np.pattern, p.cur_pattern);
                try std.testing.expectEqual(np.row, p.row);
                checked += 1;
            }
            predicted = null;
        }
        if (p.tick_count == 2 and p.row_count <= 1)
            predicted = p.peekNextPosition();
    }
    return checked;
}

test "peekNextPosition predicts every row transition (jump/loop/delay corpus)" {
    const gpa = std.testing.allocator;
    // how many each one checks; armcarry never ends here (the end oracle is
    // the Engine's), so it runs into the tick cap
    const Case = struct { path: []const u8, checked: usize };
    for ([_]Case{
        .{ .path = "tests/corpus/patloop/patloop-armcarry.it", .checked = 33333 },
        .{ .path = "tests/corpus/patloop/patloop-breakinflight.it", .checked = 5 },
        .{ .path = "tests/corpus/patloop/patloop-carrytarget.it", .checked = 17 },
        .{ .path = "tests/corpus/patloop/patloop-fullcount.it", .checked = 207 },
        .{ .path = "tests/corpus/patloop/patloop-listend.it", .checked = 3 },
        .{ .path = "tests/corpus/patloop/patloop-pastend.it", .checked = 21 },
        .{ .path = "tests/corpus/patloop/patloop-plain.it", .checked = 11 },
        .{ .path = "tests/corpus/patloop/patloop-rowdelay.it", .checked = 14 }, // SEx, S6x, both, a Cxx on one
        .{ .path = "tests/corpus/inst/order-oor.it", .checked = 159 }, // orders that name no pattern
        .{ .path = "tests/corpus/inst/tick-residue.it", .checked = 767 }, // Txx and Axx on the way
        .{ .path = "tests/corpus/coplay/co3-demo.it", .checked = 48 }, // Cxx and Bxx in a song
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c.path});
        const bytes = try std.fs.cwd().readFileAlloc(gpa, c.path, 256 << 20);
        defer gpa.free(bytes);
        try std.testing.expectEqual(c.checked, try checkPeek(gpa, bytes));
    }
}

fn checkPeekForeign(comptime folder: []const u8, name: []const u8, want: usize) !void {
    const gpa = std.testing.allocator;
    const bytes = try @import("../it/foreign.zig").read(gpa, folder, name);
    defer gpa.free(bytes);
    errdefer std.debug.print("{s}\n", .{name});
    try std.testing.expectEqual(want, try checkPeek(gpa, bytes));
}

test "peekNextPosition over OpenMPT's player tests (skips without local/_corpus/openmpt-tests)" {
    try checkPeekForeign("openmpt-tests", "LoopBreak.it", 33333);
    try checkPeekForeign("openmpt-tests", "sbx-priority.it", 10);
    try checkPeekForeign("openmpt-tests", "PatternDelays.it", 13);
    try checkPeekForeign("openmpt-tests", "PatternDelay-NoteDelay.it", 3);
}

test "peekNextPosition over a scene module (skips without local/_corpus/classics)" {
    try checkPeekForeign("classics", "dk-tune.it", 603);
}

test "M7 oracle: hybrid binding is call-exact vs the SWM transport (speed 6)" {
    // The proof that SID channels inside an IT song behave EXACTLY like
    // the (M6c register-exact) SID-Wizard player: the same three-voice
    // note script is authored twice — as an in-memory .swm played by
    // SwPlayer, and as IT pattern cells on three SID channels played by
    // the hybrid binding at speed 6. SW spreads a row over calls
    // (fetch+HR / HR / start), the hybrid runs the same spread two ticks
    // early, so SW call c must equal hybrid tick c-2, write for write.
    const swplayer = @import("../sid/swplayer.zig");
    const swmod = @import("../sid/swmod.zig");
    const swinst = @import("../sid/swinst.zig");
    const gpa = std.testing.allocator;

    var insts: [3]swinst.SwInstrument = undefined;
    for ([_][]const u8{
        "tests/corpus/sid-wizard/bass-drum.swi", // HR drum (ctrl bit1)
        "tests/corpus/sid-wizard/bass-funkfil.swi", // filter controller
        "tests/corpus/sid-wizard/arp-major.swi", // WF-arp/chord path
    }, 0..) |path, k| {
        const bytes = try std.fs.cwd().readFileAlloc(gpa, path, 4096);
        defer gpa.free(bytes);
        insts[k] = try swinst.parseSwiFile(bytes);
    }

    // ---- the shared three-track note script (SW notes; $7E = gate off)
    const ROWS = 32;
    const OFF: u8 = 0x7E;
    const RowSpec = struct { note: u8 = 0, ins: u8 = 0 };
    var spec: [3][ROWS]RowSpec = @splat(@splat(.{}));
    spec[0][0] = .{ .note = 0x25, .ins = 1 };
    spec[0][4] = .{ .note = 0x25 };
    spec[0][6] = .{ .note = OFF };
    spec[0][8] = .{ .note = 0x25, .ins = 1 };
    spec[0][12] = .{ .note = 0x27 };
    spec[0][16] = .{ .note = 0x25, .ins = 1 };
    spec[0][20] = .{ .note = 0x25 };
    spec[0][22] = .{ .note = OFF };
    spec[0][24] = .{ .note = 0x25, .ins = 1 };
    spec[0][28] = .{ .note = 0x29 };
    spec[1][0] = .{ .note = 0x20, .ins = 2 };
    spec[1][8] = .{ .note = 0x23 };
    spec[1][14] = .{ .note = OFF };
    spec[1][16] = .{ .note = 0x1E, .ins = 2 };
    spec[1][26] = .{ .note = 0x22 };
    spec[2][0] = .{ .note = 0x2C, .ins = 3 };
    spec[2][20] = .{ .note = 0x2E };

    // ---- SWM side: the script as pattern rows, hand-built module
    var prow: [3][ROWS]swmod.Row = @splat(@splat(.{}));
    for (0..3) |t| for (spec[t], 0..) |r, k| {
        prow[t][k] = .{ .note = r.note, .ins = r.ins };
    };
    var seqs_store = [3][2]u8{ .{ 1, 0xFE }, .{ 2, 0xFE }, .{ 3, 0xFE } };
    var seqs = [3][]u8{ &seqs_store[0], &seqs_store[1], &seqs_store[2] };
    var pats = [3]swmod.Pattern{
        .{ .rows_data = &prow[0], .rows = ROWS },
        .{ .rows_data = &prow[1], .rows = ROWS },
        .{ .rows_data = &prow[2], .rows = ROWS },
    };
    var tempos = [1][2]u8{.{ 0x86, 0x06 }}; // single tempo 6 = IT speed 6
    var sm = swmod.SwModule{
        .allocator = undefined, // never deinit'd: all storage is test-local
        .header = .{
            .fspeed = 1,
            .highlight = 4,
            .default_pattern_len = ROWS,
            .driver_type = 2,
            .tuning_type = 0,
            .author = @splat(' '),
        },
        .sequences = &seqs,
        .patterns = &pats,
        .instruments = &insts,
        .chords = &.{},
        .chord_bases = @splat(0),
        .tempo_table = &.{},
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = &tempos,
    };

    const Rec = struct { call: u32, addr: u8, val: u8 };
    const SwCap = struct {
        recs: std.ArrayList(Rec) = .{},
        call: u32 = 0,
        gpa: std.mem.Allocator,
        pub fn write(self: *@This(), sid_idx: usize, addr: u8, value: u8) void {
            _ = sid_idx;
            self.recs.append(self.gpa, .{ .call = self.call, .addr = addr, .val = value }) catch
                @panic("oom");
        }
    };
    var swcap = SwCap{ .gpa = gpa };
    defer swcap.recs.deinit(gpa);
    var swp = swplayer.SwPlayer.init(&sm, 0);
    swp.playing.store(true, .release);
    // rows 0..29 stay clear of pattern-end bookkeeping on both sides
    const SW_CALLS: u32 = 30 * 6;
    var call: u32 = 0;
    while (call < SW_CALLS) : (call += 1) {
        swcap.call = call;
        swp.playerCall(&swcap);
    }

    // ---- IT side: same script as cells on channels 0..2 (+12 note offset)
    var cells: [ROWS * itf.MAX_CHANNELS]itf.Cell = @splat(.{});
    for (0..3) |t| {
        for (spec[t], 0..) |r, row| {
            if (r.note == 0 and r.ins == 0) continue;
            cells[row * itf.MAX_CHANNELS + t] = .{
                .note = if (r.note == OFF) itf.NOTE_OFF else r.note + 12,
                .ins = r.ins,
            };
        }
    }
    var it_pats = [1]itf.Pattern{.{ .rows = ROWS, .cells = &cells }};
    var it_orders = [1]u8{0};
    var it_mod = itf.Module{
        .gpa = undefined, // never deinit'd
        .arena = undefined,
        .orders = &it_orders,
        .patterns = &it_pats,
    };

    const HyCap = struct {
        recs: std.ArrayList(Rec) = .{},
        call: u32 = 0,
        gpa: std.mem.Allocator,
        fn writeFn(ctx: *anyopaque, addr: u8, val: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.recs.append(self.gpa, .{ .call = self.call, .addr = addr, .val = val }) catch
                @panic("oom");
        }
    };
    var hycap = HyCap{ .gpa = gpa };
    defer hycap.recs.deinit(gpa);
    var hs = swhy.HybridSid{
        .pool = &insts,
        .write_fn = HyCap.writeFn,
        .write_ctx = &hycap,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&it_mod, 48000);
    p.loop_song = true;
    p.playing.store(true, .release);
    p.sids[0] = &hs;
    p.sid_mask = 0b111;
    p.sid_voice_chan[0] = .{ 0, 1, 2 };

    var tick: u32 = 0;
    while (tick < SW_CALLS - 2) : (tick += 1) {
        p.processTick();
        try std.testing.expect(!p.ended);
        hycap.call = tick;
        p.sidTick();
    }

    // ---- compare: SW call c (c >= 2) must equal hybrid tick c-2
    var sw_windowed: std.ArrayList(Rec) = .{};
    defer sw_windowed.deinit(gpa);
    for (swcap.recs.items) |r| {
        if (r.call >= 2) try sw_windowed.append(gpa, .{
            .call = r.call - 2,
            .addr = r.addr,
            .val = r.val,
        });
    }
    try std.testing.expect(hycap.recs.items.len > 1000); // nontrivial stream
    const n = @min(sw_windowed.items.len, hycap.recs.items.len);
    for (sw_windowed.items[0..n], hycap.recs.items[0..n], 0..) |a, b, k| {
        if (a.call != b.call or a.addr != b.addr or a.val != b.val) {
            std.debug.print(
                "M7 oracle diverges at write {d}: SW call {d} ${x:0>2}={x:0>2}  " ++
                    "vs hybrid tick {d} ${x:0>2}={x:0>2}\n",
                .{ k, a.call, a.addr, a.val, b.call, b.addr, b.val },
            );
            return error.OracleMismatch;
        }
    }
    try std.testing.expectEqual(sw_windowed.items.len, hycap.recs.items.len);
}

// ---- the SD FX dialect script (shared by the SD FX + EXPORT oracles):
// a three-voice FX workout — HR guards (porta $03 row, legato $3F), the
// HARDRST carry compare chain surviving WF hold ticks (arp speed 3),
// porta/slide freq walks, the vib family (big $08/$16, small $8x/$9x),
// AD/SR raw + nibble overrides, WF/PW/filter table jumps, detune, chord
// selects (inert default table), the dead $17-alias (flshift) and the
// EXTRA-only $1E every player ignores.
const SDFX_ROWS = 32;
const SDFX_OFF: u8 = 0x7E;
const SdfxSpec = struct { note: u8 = 0, ifx: u8 = 0, fx: u8 = 0, val: u8 = 0 };
const SdfxPut = struct { t: u8, row: u8, s: SdfxSpec };

/// The three .swi fixtures the script plays (HR drum / filter
/// controller / WF-arp+chord path).
fn loadSdfxInsts(gpa: std.mem.Allocator) ![3]@import("../sid/swinst.zig").SwInstrument {
    const swinst = @import("../sid/swinst.zig");
    var insts: [3]swinst.SwInstrument = undefined;
    for ([_][]const u8{
        "tests/corpus/sid-wizard/bass-drum.swi",
        "tests/corpus/sid-wizard/bass-funkfil.swi",
        "tests/corpus/sid-wizard/arp-major.swi",
    }, 0..) |path, k| {
        const bytes = try std.fs.cwd().readFileAlloc(gpa, path, 4096);
        defer gpa.free(bytes);
        insts[k] = try swinst.parseSwiFile(bytes);
    }
    return insts;
}

fn sdfxSpecs() [3][SDFX_ROWS]SdfxSpec {
    var spec: [3][SDFX_ROWS]SdfxSpec = @splat(@splat(.{}));
    for (SDFX_SCRIPT) |p| spec[p.t][p.row] = p.s;
    return spec;
}

/// The script as SW-in-IT dialect cells on channels 0..2 (+12 note
/// offset; ins byte verbatim; big-FX in fx/param, small-FX behind the
/// $17 escape — the editor's own encoding).
fn sdfxFillCells(cells: []itf.Cell) void {
    const spec = sdfxSpecs();
    for (0..3) |t| {
        for (spec[t], 0..) |r, row| {
            if (r.note == 0 and r.ifx == 0 and r.fx == 0) continue;
            var cell = itf.Cell{
                .note = if (r.note == SDFX_OFF)
                    itf.NOTE_OFF
                else if (r.note != 0) r.note + 12 else 0,
                .ins = r.ifx,
            };
            if (r.fx != 0) {
                if (r.fx < 0x20) {
                    cell.fx = r.fx;
                    cell.fxparam = r.val;
                } else {
                    cell.fx = sdfx.SMALL_FX_ESCAPE;
                    cell.fxparam = r.fx;
                }
            }
            cells[row * itf.MAX_CHANNELS + t] = cell;
        }
    }
}

const SDFX_SCRIPT = [_]SdfxPut{
    // voice 0 — bass-drum: HR guards + the carry quirk + vib family
    .{ .t = 0, .row = 0, .s = .{ .note = 0x25, .ifx = 1 } },
    .{ .t = 0, .row = 2, .s = .{ .fx = 0x0C, .val = 3 } }, // arp speed: WF holds
    .{ .t = 0, .row = 4, .s = .{ .note = 0x25, .ifx = 0x52 } }, // small sustain: HR carry=1, no select
    .{ .t = 0, .row = 6, .s = .{ .fx = 0x05, .val = 0x77 } }, // AD raw
    .{ .t = 0, .row = 8, .s = .{ .note = 0x2C, .fx = 0x03, .val = 0x08 } }, // porta row: HR skipped
    .{ .t = 0, .row = 10, .s = .{ .fx = 0xE5 } }, // dead $Ex small: both no-op
    .{ .t = 0, .row = 12, .s = .{ .note = 0x25, .ifx = 1 } },
    .{ .t = 0, .row = 14, .s = .{ .fx = 0x16, .val = 0x20 } }, // vibrato type
    .{ .t = 0, .row = 16, .s = .{ .fx = 0x08, .val = 0x47 } }, // vib amp+rate (FORCVIB)
    .{ .t = 0, .row = 18, .s = .{ .note = SDFX_OFF, .fx = 0xA8 } }, // gate off + main vol 8
    .{ .t = 0, .row = 20, .s = .{ .note = 0x25, .ifx = 1 } },
    .{ .t = 0, .row = 22, .s = .{ .fx = 0x9C } }, // vib rate only
    .{ .t = 0, .row = 24, .s = .{ .note = 0x29, .ifx = 0x3F } }, // LEGATO: no retrigger
    .{ .t = 0, .row = 26, .s = .{ .fx = 0x8A } }, // vib amplitude (VIBAMFX)
    .{ .t = 0, .row = 28, .s = .{ .note = SDFX_OFF } },
    // voice 1 — bass-funkfil: filter/common regs + raw overrides
    .{ .t = 1, .row = 0, .s = .{ .note = 0x20, .ifx = 2 } },
    .{ .t = 1, .row = 2, .s = .{ .fx = 0x0E, .val = 7 } }, // PW bits 8-11
    .{ .t = 1, .row = 4, .s = .{ .fx = 0x0B, .val = 1 } }, // filter table jump
    .{ .t = 1, .row = 6, .s = .{ .fx = 0x0F, .val = 0x60 } }, // cutoff hi
    .{ .t = 1, .row = 8, .s = .{ .ifx = 0x48 } }, // ins-column waveform small, no note
    .{ .t = 1, .row = 10, .s = .{ .fx = 0xB5 } }, // filter band
    .{ .t = 1, .row = 12, .s = .{ .fx = 0xF9 } }, // resonance
    .{ .t = 1, .row = 14, .s = .{ .fx = 0x1F, .val = 0x4A } }, // raw $D417
    .{ .t = 1, .row = 16, .s = .{ .fx = 0x17, .val = 0x05 } }, // dead alias -> flshift
    .{ .t = 1, .row = 18, .s = .{ .fx = 0x1E, .val = 3 } }, // EXTRA-only: both no-op
    .{ .t = 1, .row = 20, .s = .{ .note = 0x23, .fx = 0x01, .val = 0x18 } }, // note + slide up
    .{ .t = 1, .row = 22, .s = .{ .fx = 0x2A } }, // attack nibble
    .{ .t = 1, .row = 24, .s = .{ .fx = 0x02, .val = 0x30 } }, // slide down
    .{ .t = 1, .row = 26, .s = .{ .note = 0x20, .ifx = 2 } },
    .{ .t = 1, .row = 28, .s = .{ .fx = 0x34 } }, // decay nibble
    // voice 2 — arp-major: WF-arp table + jumps + detune + chords
    .{ .t = 2, .row = 0, .s = .{ .note = 0x2C, .ifx = 3 } },
    .{ .t = 2, .row = 4, .s = .{ .ifx = 0x71 } }, // chord select small (inert table)
    .{ .t = 2, .row = 6, .s = .{ .fx = 0x0C, .val = 2 } }, // arp speed
    .{ .t = 2, .row = 8, .s = .{ .fx = 0x09, .val = 1 } }, // WF table jump
    .{ .t = 2, .row = 10, .s = .{ .fx = 0x0A, .val = 0 } }, // PW table jump
    .{ .t = 2, .row = 12, .s = .{ .fx = 0x0D, .val = 6 } }, // detune
    .{ .t = 2, .row = 14, .s = .{ .note = 0x2E, .fx = 0x03, .val = 0x20 } }, // porta up
    .{ .t = 2, .row = 16, .s = .{ .fx = 0x07, .val = 2 } }, // chord select big
    .{ .t = 2, .row = 18, .s = .{ .note = 0x2C, .ifx = 0x3F } }, // legato down
    .{ .t = 2, .row = 20, .s = .{ .fx = 0x04, .val = 0x21 } }, // waveform raw
    .{ .t = 2, .row = 22, .s = .{ .fx = 0x06, .val = 0xF0 } }, // SR raw
    .{ .t = 2, .row = 24, .s = .{ .note = 0x30, .ifx = 3 } },
    .{ .t = 2, .row = 26, .s = .{ .fx = 0xD4 } }, // detune small (x*8)
    .{ .t = 2, .row = 28, .s = .{ .fx = 0xC1 } }, // arp speed instant
};

test "SD FX oracle: dialect FX dispatch is call-exact vs the SWM transport" {
    // Session 12's proof: the shared script authored as a hand-built
    // .swm for SwPlayer and as SW-in-IT dialect cells on SID channels
    // for the hybrid binding. SW call c must equal hybrid tick c-2,
    // write for write.
    const swplayer = @import("../sid/swplayer.zig");
    const swmod = @import("../sid/swmod.zig");
    const gpa = std.testing.allocator;
    var insts = try loadSdfxInsts(gpa);
    const spec = sdfxSpecs();
    const ROWS = SDFX_ROWS;

    // ---- SWM side: the script as pattern rows (the file's byte-stream
    // encoding lives in swwriter.zig now, pinned by its corpus round trip)
    var prow: [3][ROWS]swmod.Row = @splat(@splat(.{}));
    for (0..3) |t| for (spec[t], 0..) |r, k| {
        prow[t][k] = .{ .note = r.note, .ins = r.ifx, .fx = r.fx, .val = r.val };
    };
    var seqs_store = [3][2]u8{ .{ 1, 0xFE }, .{ 2, 0xFE }, .{ 3, 0xFE } };
    var seqs = [3][]u8{ &seqs_store[0], &seqs_store[1], &seqs_store[2] };
    var pats = [3]swmod.Pattern{
        .{ .rows_data = &prow[0], .rows = ROWS },
        .{ .rows_data = &prow[1], .rows = ROWS },
        .{ .rows_data = &prow[2], .rows = ROWS },
    };
    var tempos = [1][2]u8{.{ 0x86, 0x06 }}; // single tempo 6 = IT speed 6
    var sm = swmod.SwModule{
        .allocator = undefined, // never deinit'd: all storage is test-local
        .header = .{
            .fspeed = 1,
            .highlight = 4,
            .default_pattern_len = ROWS,
            .driver_type = 2,
            .tuning_type = 0,
            .author = @splat(' '),
        },
        .sequences = &seqs,
        .patterns = &pats,
        .instruments = &insts,
        .chords = &.{}, // beyond-table reads = chord-return, same as the
        .chord_bases = @splat(0), // hybrid's single-return default table
        .tempo_table = &.{},
        .tempo_prog_bases = @splat(0),
        .subtune_tempos = &tempos,
    };

    const Rec = struct { call: u32, addr: u8, val: u8 };
    const SwCap = struct {
        recs: std.ArrayList(Rec) = .{},
        call: u32 = 0,
        gpa: std.mem.Allocator,
        pub fn write(self: *@This(), sid_idx: usize, addr: u8, value: u8) void {
            _ = sid_idx;
            self.recs.append(self.gpa, .{ .call = self.call, .addr = addr, .val = value }) catch
                @panic("oom");
        }
    };
    var swcap = SwCap{ .gpa = gpa };
    defer swcap.recs.deinit(gpa);
    var swp = swplayer.SwPlayer.init(&sm, 0);
    swp.playing.store(true, .release);
    const SW_CALLS: u32 = 30 * 6; // rows 0..29: clear of end bookkeeping
    var call: u32 = 0;
    while (call < SW_CALLS) : (call += 1) {
        swcap.call = call;
        swp.playerCall(&swcap);
    }

    // ---- IT side: the same script as SW-in-IT dialect cells
    var cells: [ROWS * itf.MAX_CHANNELS]itf.Cell = @splat(.{});
    sdfxFillCells(&cells);
    var it_pats = [1]itf.Pattern{.{ .rows = ROWS, .cells = &cells }};
    var it_orders = [1]u8{0};
    var it_mod = itf.Module{
        .gpa = undefined, // never deinit'd
        .arena = undefined,
        .orders = &it_orders,
        .patterns = &it_pats,
    };

    const HyCap = struct {
        recs: std.ArrayList(Rec) = .{},
        call: u32 = 0,
        gpa: std.mem.Allocator,
        fn writeFn(ctx: *anyopaque, addr: u8, val: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.recs.append(self.gpa, .{ .call = self.call, .addr = addr, .val = val }) catch
                @panic("oom");
        }
    };
    var hycap = HyCap{ .gpa = gpa };
    defer hycap.recs.deinit(gpa);
    var hs = swhy.HybridSid{
        .pool = &insts,
        .write_fn = HyCap.writeFn,
        .write_ctx = &hycap,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&it_mod, 48000);
    p.loop_song = true;
    p.playing.store(true, .release);
    p.sids[0] = &hs;
    p.sid_mask = 0b111;
    p.sid_voice_chan[0] = .{ 0, 1, 2 };

    var tick: u32 = 0;
    while (tick < SW_CALLS - 2) : (tick += 1) {
        p.processTick();
        try std.testing.expect(!p.ended);
        hycap.call = tick;
        p.sidTick();
    }

    // ---- compare: SW call c (c >= 2) must equal hybrid tick c-2
    var sw_windowed: std.ArrayList(Rec) = .{};
    defer sw_windowed.deinit(gpa);
    for (swcap.recs.items) |r| {
        if (r.call >= 2) try sw_windowed.append(gpa, .{
            .call = r.call - 2,
            .addr = r.addr,
            .val = r.val,
        });
    }
    try std.testing.expect(hycap.recs.items.len > 1000); // nontrivial stream
    const n = @min(sw_windowed.items.len, hycap.recs.items.len);
    for (sw_windowed.items[0..n], hycap.recs.items[0..n], 0..) |a, b, k| {
        if (a.call != b.call or a.addr != b.addr or a.val != b.val) {
            std.debug.print(
                "SD FX oracle diverges at write {d}: SW call {d} ${x:0>2}={x:0>2}  " ++
                    "vs hybrid tick {d} ${x:0>2}={x:0>2}\n",
                .{ k, a.call, a.addr, a.val, b.call, b.addr, b.val },
            );
            return error.OracleMismatch;
        }
    }
    try std.testing.expectEqual(sw_windowed.items.len, hycap.recs.items.len);
}

test "EXPORT oracle: the exported .swm replays the duet's SD stream" {
    // The export guarantee, end to end: the shared dialect script as
    // IT cells -> swexport.build -> swwriter.write -> swmod.load ->
    // SwPlayer must equal the duet hybrid's register stream, SW call c
    // == hybrid tick c-2, write for write. Every layer of the export
    // pipeline (builder, writer, loader, transport) sits in the loop.
    const swplayer = @import("../sid/swplayer.zig");
    const swmod = @import("../sid/swmod.zig");
    const swexport = @import("../sid/swexport.zig");
    const swwriter = @import("../sid/swwriter.zig");
    const gpa = std.testing.allocator;
    var insts = try loadSdfxInsts(gpa);
    const ROWS = SDFX_ROWS;

    // ---- the duet: dialect cells on channels 0..2
    var cells: [ROWS * itf.MAX_CHANNELS]itf.Cell = @splat(.{});
    sdfxFillCells(&cells);
    var it_pats = [1]itf.Pattern{.{ .rows = ROWS, .cells = &cells }};
    var it_orders = [1]u8{0};
    var it_mod = itf.Module{
        .gpa = undefined, // never deinit'd
        .arena = undefined,
        .orders = &it_orders,
        .patterns = &it_pats,
    };

    // ---- export it: build -> write -> load (the full file pipeline)
    var stats = swexport.Stats{};
    const built = try swexport.build(
        gpa,
        &it_mod,
        &.{ 0, 1, 2 },
        &insts,
        .{ .speed = 6, .author = "EXPORT ORACLE" },
        &stats,
    );
    defer built.deinit();
    // the script's one $1E row is tempo-family: dropped by the export,
    // a no-op in both players — the streams must still be identical
    try std.testing.expectEqual(@as(usize, 1), stats.dropped_tempo_fx);
    const bytes = try swwriter.write(gpa, built);
    defer gpa.free(bytes);
    const loaded = try swmod.load(gpa, bytes);
    defer loaded.deinit();

    const Rec = struct { call: u32, addr: u8, val: u8 };
    const SwCap = struct {
        recs: std.ArrayList(Rec) = .{},
        call: u32 = 0,
        gpa: std.mem.Allocator,
        pub fn write(self: *@This(), sid_idx: usize, addr: u8, value: u8) void {
            _ = sid_idx;
            self.recs.append(self.gpa, .{ .call = self.call, .addr = addr, .val = value }) catch
                @panic("oom");
        }
    };
    var swcap = SwCap{ .gpa = gpa };
    defer swcap.recs.deinit(gpa);
    var swp = swplayer.SwPlayer.init(loaded, 0);
    swp.playing.store(true, .release);
    const SW_CALLS: u32 = 30 * 6; // rows 0..29: clear of end bookkeeping
    var call: u32 = 0;
    while (call < SW_CALLS) : (call += 1) {
        swcap.call = call;
        swp.playerCall(&swcap);
    }

    // ---- the duet hybrid on the same cells
    const HyCap = struct {
        recs: std.ArrayList(Rec) = .{},
        call: u32 = 0,
        gpa: std.mem.Allocator,
        fn writeFn(ctx: *anyopaque, addr: u8, val: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.recs.append(self.gpa, .{ .call = self.call, .addr = addr, .val = val }) catch
                @panic("oom");
        }
    };
    var hycap = HyCap{ .gpa = gpa };
    defer hycap.recs.deinit(gpa);
    var hs = swhy.HybridSid{
        .pool = &insts,
        .write_fn = HyCap.writeFn,
        .write_ctx = &hycap,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&it_mod, 48000);
    p.loop_song = true;
    p.playing.store(true, .release);
    p.sids[0] = &hs;
    p.sid_mask = 0b111;
    p.sid_voice_chan[0] = .{ 0, 1, 2 };

    var tick: u32 = 0;
    while (tick < SW_CALLS - 2) : (tick += 1) {
        p.processTick();
        try std.testing.expect(!p.ended);
        hycap.call = tick;
        p.sidTick();
    }

    // ---- compare: SW call c (c >= 2) must equal hybrid tick c-2
    var sw_windowed: std.ArrayList(Rec) = .{};
    defer sw_windowed.deinit(gpa);
    for (swcap.recs.items) |r| {
        if (r.call >= 2) try sw_windowed.append(gpa, .{
            .call = r.call - 2,
            .addr = r.addr,
            .val = r.val,
        });
    }
    try std.testing.expect(hycap.recs.items.len > 1000); // nontrivial stream
    const n = @min(sw_windowed.items.len, hycap.recs.items.len);
    for (sw_windowed.items[0..n], hycap.recs.items[0..n], 0..) |a, b, k| {
        if (a.call != b.call or a.addr != b.addr or a.val != b.val) {
            std.debug.print(
                "EXPORT oracle diverges at write {d}: SW call {d} ${x:0>2}={x:0>2}  " ++
                    "vs hybrid tick {d} ${x:0>2}={x:0>2}\n",
                .{ k, a.call, a.addr, a.val, b.call, b.addr, b.val },
            );
            return error.OracleMismatch;
        }
    }
    try std.testing.expectEqual(sw_windowed.items.len, hycap.recs.items.len);
}

test "EXPORT oracle: a TWO-CHIP rig exports a .sws that replays both chips" {
    // The multi-SID half of the export guarantee (session 18). Same
    // dialect script, but six SD columns across two chips — and chip 2
    // gets the voices ROTATED, so any confusion between chips or
    // between voices inside a chip shows up as a mismatch instead of
    // cancelling out. The whole pipeline is in the loop again: build ->
    // write (SWMS magic, 6 orderlists) -> load -> the N-track player,
    // versus two HybridSids driven by one row clock.
    const swplayer = @import("../sid/swplayer.zig");
    const swmod = @import("../sid/swmod.zig");
    const swexport = @import("../sid/swexport.zig");
    const swwriter = @import("../sid/swwriter.zig");
    const gpa = std.testing.allocator;
    var insts = try loadSdfxInsts(gpa);
    const ROWS = SDFX_ROWS;

    // ---- the duet: chip 1 on channels 0..2, chip 2 on 3..5 rotated
    var cells: [ROWS * itf.MAX_CHANNELS]itf.Cell = @splat(.{});
    sdfxFillCells(&cells);
    const ROT = [3]usize{ 2, 0, 1 }; // chip 2 voice v plays chip 1's ROT[v]
    for (0..ROWS) |row| {
        for (0..3) |v| {
            const c = &cells[row * itf.MAX_CHANNELS + 3 + v];
            c.* = cells[row * itf.MAX_CHANNELS + ROT[v]];
            // the resonance FX and the filter jump cannot travel from chip
            // 2 (swexport.firstChipFx: SID-Wizard sends them to chip 1), so
            // the script goes without them there; the export's own test
            // holds that they are dropped and counted
            const fx = if (c.fx == sdfx.SMALL_FX_ESCAPE) c.fxparam else c.fx;
            if (swexport.firstChipFx(fx)) {
                c.fx = 0;
                c.fxparam = 0;
            }
        }
    }
    var it_pats = [1]itf.Pattern{.{ .rows = ROWS, .cells = &cells }};
    var it_orders = [1]u8{0};
    var it_mod = itf.Module{
        .gpa = undefined, // never deinit'd
        .arena = undefined,
        .orders = &it_orders,
        .patterns = &it_pats,
    };

    // ---- export: six channels in chip-then-voice order -> 2SID
    var stats2 = swexport.Stats{};
    const built = try swexport.build(
        gpa,
        &it_mod,
        &.{ 0, 1, 2, 3, 4, 5 },
        &insts,
        .{ .speed = 6, .author = "2SID EXPORT ORACLE" },
        &stats2,
    );
    try std.testing.expectEqual(@as(usize, 0), stats2.dropped_chip_fx);
    defer built.deinit();
    try std.testing.expectEqual(@as(usize, 2), built.chips());
    try std.testing.expectEqual(@as(usize, 6), built.sequences.len);
    const bytes = try swwriter.write(gpa, built);
    defer gpa.free(bytes);
    try std.testing.expectEqualSlices(u8, "SWMS", bytes[2..6]);
    const loaded = try swmod.load(gpa, bytes);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 2), loaded.chips());

    // the capture carries the CHIP index — that is the new thing to get
    // wrong, so it is the thing the comparison must see
    const Rec = struct { call: u32, chip: u8, addr: u8, val: u8 };
    const SwCap = struct {
        recs: std.ArrayList(Rec) = .{},
        call: u32 = 0,
        gpa: std.mem.Allocator,
        pub fn write(self: *@This(), sid_idx: usize, addr: u8, value: u8) void {
            self.recs.append(self.gpa, .{
                .call = self.call,
                .chip = @intCast(sid_idx),
                .addr = addr,
                .val = value,
            }) catch @panic("oom");
        }
    };
    var swcap = SwCap{ .gpa = gpa };
    defer swcap.recs.deinit(gpa);
    var swp = swplayer.SwPlayer.init(loaded, 0);
    swp.playing.store(true, .release);
    const SW_CALLS: u32 = 30 * 6;
    var call: u32 = 0;
    while (call < SW_CALLS) : (call += 1) {
        swcap.call = call;
        swp.playerCall(&swcap);
    }

    // ---- the duet: two hybrids, one row clock
    const HyCap = struct {
        recs: std.ArrayList(Rec) = .{},
        call: u32 = 0,
        chip: u8 = 0,
        gpa: std.mem.Allocator,
        fn writeFn(ctx: *anyopaque, addr: u8, val: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.recs.append(self.gpa, .{
                .call = self.call,
                .chip = self.chip,
                .addr = addr,
                .val = val,
            }) catch @panic("oom");
        }
    };
    var hy0 = HyCap{ .gpa = gpa, .chip = 0 };
    defer hy0.recs.deinit(gpa);
    var hy1 = HyCap{ .gpa = gpa, .chip = 1 };
    defer hy1.recs.deinit(gpa);
    // a TWO-chip rig: both halves must read the 2SID pitch-table tail,
    // exactly as the .sws we write will be replayed (swtables.SEQFX)
    var hs0 = swhy.HybridSid{ .pool = &insts, .write_fn = HyCap.writeFn, .write_ctx = &hy0, .sid_amount = 2 };
    var hs1 = swhy.HybridSid{ .pool = &insts, .write_fn = HyCap.writeFn, .write_ctx = &hy1, .sid_amount = 2 };
    for (&hs0.chip.voices) |*v| v.sid_amount = 2;
    for (&hs1.chip.voices) |*v| v.sid_amount = 2;
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&it_mod, 48000);
    p.loop_song = true;
    p.playing.store(true, .release);
    p.sids[0] = &hs0;
    p.sids[1] = &hs1;
    p.sid_mask = 0b111111;
    p.sid_voice_chan[0] = .{ 0, 1, 2 };
    p.sid_voice_chan[1] = .{ 3, 4, 5 };

    var tick: u32 = 0;
    while (tick < SW_CALLS - 2) : (tick += 1) {
        p.processTick();
        try std.testing.expect(!p.ended);
        hy0.call = tick;
        hy1.call = tick;
        p.sidTick();
    }

    // ---- compare per chip: SW call c (c >= 2) == hybrid tick c-2
    for ([_]u8{ 0, 1 }) |ci| {
        const hy = if (ci == 0) &hy0 else &hy1;
        var win: std.ArrayList(Rec) = .{};
        defer win.deinit(gpa);
        for (swcap.recs.items) |r| {
            if (r.call >= 2 and r.chip == ci)
                try win.append(gpa, .{ .call = r.call - 2, .chip = r.chip, .addr = r.addr, .val = r.val });
        }
        try std.testing.expect(hy.recs.items.len > 1000); // nontrivial
        const n = @min(win.items.len, hy.recs.items.len);
        for (win.items[0..n], hy.recs.items[0..n], 0..) |a, b, k| {
            if (a.call != b.call or a.addr != b.addr or a.val != b.val) {
                std.debug.print(
                    "2SID EXPORT oracle diverges on chip {d} at write {d}: " ++
                        "SW call {d} ${x:0>2}={x:0>2} vs hybrid tick {d} ${x:0>2}={x:0>2}\n",
                    .{ ci, k, a.call, a.addr, a.val, b.call, b.addr, b.val },
                );
                return error.OracleMismatch;
            }
        }
        try std.testing.expectEqual(win.items.len, hy.recs.items.len);
    }
    // and the two chips really do differ — the rotation is audible, so a
    // pass cannot be an artefact of both sides playing the same thing
    var same = hy0.recs.items.len == hy1.recs.items.len;
    if (same) {
        for (hy0.recs.items, hy1.recs.items) |a, b| {
            if (a.addr != b.addr or a.val != b.val) {
                same = false;
                break;
            }
        }
    }
    try std.testing.expect(!same);
}

// ---- M8 co-playback test rig ------------------------------------------

/// Register capture that both transports write into: a `write` method for
/// direct SwPlayer.playerCall use, and a Player swm_call_fn hook that
/// forwards to a coupled SwPlayer and records the sub-tick fire offset.
const CoCap = struct {
    const Rec = struct { call: u32, addr: u8, val: u8 };
    recs: std.ArrayList(Rec) = .{},
    offs: std.ArrayList(u32) = .{}, // swm_elapsed at each call (hook side)
    call: u32 = 0,
    gpa: std.mem.Allocator,
    sw: ?*anyopaque = null, // *SwPlayer (anytype-free storage)
    player: ?*Player = null,

    pub fn write(self: *CoCap, sid_idx: usize, addr: u8, value: u8) void {
        _ = sid_idx;
        self.recs.append(self.gpa, .{ .call = self.call, .addr = addr, .val = value }) catch
            @panic("oom");
    }
    fn deinit(self: *CoCap) void {
        self.recs.deinit(self.gpa);
        self.offs.deinit(self.gpa);
    }
};

fn coHookFor(comptime SwPlayerT: type) *const fn (ctx: *anyopaque) void {
    return struct {
        fn call(ctx: *anyopaque) void {
            const cap: *CoCap = @ptrCast(@alignCast(ctx));
            const sw: *SwPlayerT = @ptrCast(@alignCast(cap.sw.?));
            cap.offs.append(cap.gpa, cap.player.?.swm_elapsed) catch @panic("oom");
            sw.playerCall(cap);
            cap.call += 1;
        }
    }.call;
}

test "PCM jam: voices sound while the transport is stopped, release decays" {
    const itl = @import("../it/loader.zig");
    const gpa = std.testing.allocator;
    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/inst/fadeout-rates.it", 16 << 20);
    defer gpa.free(bytes);
    const m = try itl.load(gpa, bytes);
    defer m.deinit();

    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(m, 48000);
    // NOT playing: the idle path must carry the jam

    const Meter = struct {
        fn rms(buf: []const f32) f64 {
            var acc: f64 = 0;
            for (buf) |s| acc += @as(f64, s) * s;
            return @sqrt(acc / @as(f64, @floatFromInt(buf.len)));
        }
    };
    var buf: [4800 * 2]f32 = undefined; // 100 ms chunks

    // silence before any jam event
    @memset(&buf, 0);
    p.render(&buf);
    try std.testing.expectEqual(@as(f64, 0), Meter.rms(&buf));

    // instrument 1, C-5: must sound through the mapped sample
    p.jamPush(true, 61, 1);
    @memset(&buf, 0);
    p.render(&buf);
    const held = Meter.rms(&buf);
    try std.testing.expect(held > 0.001);

    // release: level must fall well below the held level within 2 s
    p.jamPush(false, 61, 0);
    var chunks: usize = 0;
    var last: f64 = held;
    while (chunks < 20) : (chunks += 1) {
        @memset(&buf, 0);
        p.render(&buf);
        last = Meter.rms(&buf);
    }
    try std.testing.expect(last < held * 0.5);

    // raw-sample form (P## entries) sounds too, and all-off silences
    p.jamPush(true, 61, 1 | JAM_RAW_SAMPLE);
    @memset(&buf, 0);
    p.render(&buf);
    try std.testing.expect(Meter.rms(&buf) > 0.001);
    p.jamPush(false, JAM_OFF_ALL, 0);
    chunks = 0;
    while (chunks < 20) : (chunks += 1) {
        @memset(&buf, 0);
        p.render(&buf);
    }
    // transport state untouched by all of this
    try std.testing.expect(!p.playing.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), p.tick_count);
    try std.testing.expectEqual(SENTINEL_ROW, p.process_row);
}

test "F3 pattern loop: rows wrap in-pattern, jumps land inside, peek mirrors" {
    // 8-row pattern with a Cxx (break to row 2) on row 6: pattern mode
    // must latch 0..6 then 2..6,2..6..., never advance the order list,
    // and peekNextPosition must predict every latch (the M7 hybrid
    // lookahead stays exact under F3).
    const gpa = std.testing.allocator;
    var cells: [8 * itf.MAX_CHANNELS]itf.Cell = @splat(.{});
    cells[6 * itf.MAX_CHANNELS] = .{ .fx = 'C' - 'A' + 1, .fxparam = 2 };
    var pats = [2]itf.Pattern{
        .{ .rows = 4, .cells = cells[0 .. 4 * itf.MAX_CHANNELS] }, // decoy pattern 0
        .{ .rows = 8, .cells = &cells },
    };
    var orders = [2]u8{ 0, 1 };
    var it_mod = itf.Module{ .gpa = undefined, .arena = undefined, .orders = &orders, .patterns = &pats };

    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&it_mod, 48000);
    p.loop_song = true;
    p.playing.store(true, .release);
    // enter pattern mode the way render() does for a request
    p.loop_pattern = true;
    p.cur_pattern = 1;
    p.process_row = SENTINEL_ROW;
    p.break_row = 0;

    const expect_rows = [_]u32{ 0, 1, 2, 3, 4, 5, 6, 2, 3, 4, 5, 6, 2, 3 };
    var predicted: ?Player.NextPos = null;
    var got: usize = 0;
    var ticks: usize = 0;
    while (got < expect_rows.len and ticks < 1000) : (ticks += 1) {
        p.processTick();
        try std.testing.expect(!p.ended);
        if (p.tick_was_new_row) {
            try std.testing.expectEqual(@as(u32, 1), p.cur_pattern);
            try std.testing.expectEqual(expect_rows[got], p.row);
            if (predicted) |np| {
                try std.testing.expectEqual(np.pattern, p.cur_pattern);
                try std.testing.expectEqual(np.row, p.row);
            }
            got += 1;
        }
        if (p.tick_count == 2 and p.row_count <= 1)
            predicted = p.peekNextPosition();
    }
    try std.testing.expectEqual(expect_rows.len, got);
}

// ---- I.3d+ THE TRANSPORT LAWS (SBx / Bxx / Cxx / the visited map).
// Each test replays a probe whose position stream was traced against
// libopenmpt (tools + traces: internal_docs/HISTORY.md session 31; the corpus
// twins live in tests/corpus/patloop/). The latch sequences below ARE
// the openmpt traces — if one of these fails, read the law comment at
// processRowEffects' arbitration before "fixing" the player.

const LatchLog = struct {
    seq: [64]struct { pat: u32, row: u32 } = undefined,
    n: usize = 0,

    fn run(p: *Player, cap_ticks: usize) LatchLog {
        var log = LatchLog{};
        var ticks: usize = 0;
        while (!p.ended and ticks < cap_ticks and log.n < log.seq.len) : (ticks += 1) {
            p.processTick();
            if (p.ended) break;
            if (p.tick_was_new_row) {
                log.seq[log.n] = .{ .pat = p.cur_pattern, .row = p.row };
                log.n += 1;
            }
        }
        return log;
    }

    fn expect(self: *const LatchLog, comptime spec: []const [2]u32) !void {
        try std.testing.expectEqual(spec.len, self.n);
        for (spec, 0..) |e, i| {
            try std.testing.expectEqual(e[0], self.seq[i].pat);
            try std.testing.expectEqual(e[1], self.seq[i].row);
        }
    }
};

const FX_B = 'B' - 'A' + 1;
const FX_S = 'S' - 'A' + 1;

fn patloopPlayer(gpa: std.mem.Allocator, mod: *const itf.Module) !struct { p: *Player, vm: *VisitedMap } {
    const p = try gpa.create(Player);
    p.init(mod, 48000);
    const vm = try gpa.create(VisitedMap);
    p.wireVisited(vm);
    p.loop_song = false;
    p.playing.store(true, .release);
    return .{ .p = p, .vm = vm };
}

test "s154 C5b THE VISITED MAP'S KEYS: a pattern loop's arrivals are all DISTINCT" {
    // THE DEFECT, MEASURED, NOT ARGUED. An offline render ends at the
    // first arrival it has seen before, and the map is a hash SET — an
    // entry is the 64-bit key and nothing else — so two arrivals that
    // share a key are ONE arrival and the second one ends the song.
    // Both hashes absorbed a whole word per FNV step, which is one
    // multiply of diffusion, and `pos` and the loop count entered
    // through the SAME multiplier: a row index walking UP against a
    // repeat count walking DOWN cancelled under XOR. That is precisely
    // a pattern loop, and 3.9 % of the (row, count) lattice collided.
    // `forward 2 the 4th dimension.it` lost 46.70 s to it.
    const gpa = std.testing.allocator;
    const vm = try gpa.create(VisitedMap);
    defer gpa.destroy(vm);
    var chans: [64]Channel = @splat(.{});

    // (1) THE ARRIVALS THAT WERE MEASURED, in the order a real loop
    // makes them: rows 9 and 11 of order 1 on the first pass with no
    // count in flight, both again with the count at 3, then row 9 with
    // the count at 1. The old hash gave `(row 11, count 3)` and
    // `(row 9, count 1)` the SAME key (0x38e156c78628c99a), so that
    // last arrival read as a repeat and a 3-repeat loop died two rows
    // into its final pass. The plain visits are not decoration: they
    // are what gives row 9 its state entries, and without them the
    // second clause of `visit` is never reached.
    vm.reset();
    try std.testing.expect(!vm.visit(1, 9, &chans));
    try std.testing.expect(!vm.visit(1, 11, &chans));
    chans[0].patloop_count = 3;
    try std.testing.expect(!vm.visit(1, 9, &chans));
    try std.testing.expect(!vm.visit(1, 11, &chans));
    chans[0].patloop_count = 1;
    try std.testing.expect(!vm.visit(1, 9, &chans));

    // (2) THE WHOLE LATTICE a pattern loop walks: one order, 192 rows,
    // counts 1..32. 6144 arrivals, every one of them new. (The table
    // holds TABLE_LEN, so nothing here is a capacity test as long as
    // TABLE_LEN >= 8192 — the floor this test sets for a build's
    // `song_end_table_len`, src/options.zig; the default is 16384.)
    vm.reset();
    for (1..33) |c| {
        chans[0].patloop_count = @intCast(c);
        for (0..192) |r| {
            if (vm.visit(1, @intCast(r), &chans)) {
                std.debug.print("collision at row {d} count {d}\n", .{ r, c });
                return error.ArrivalsCollided;
            }
        }
    }

    // (3) TWO counts in flight at once — the state is a VECTOR, and
    // two channels looping is what `patloop-breakinflight.it` does.
    vm.reset();
    for (1..9) |a| {
        for (1..9) |b| {
            chans[0].patloop_count = @intCast(a);
            chans[3].patloop_count = @intCast(b);
            for (0..48) |r| {
                if (vm.visit(2, @intCast(r), &chans)) return error.ArrivalsCollided;
            }
        }
    }
    chans[0].patloop_count = 0;
    chans[3].patloop_count = 0;

    // (4) AND IT STILL ENDS A SONG. The map's whole job is to catch a
    // real repeat: the same position with the same state, and the
    // no-loop-in-flight case that carries no state entry at all.
    vm.reset();
    try std.testing.expect(!vm.visit(0, 0, &chans));
    try std.testing.expect(vm.visit(0, 0, &chans));
    chans[0].patloop_count = 7;
    try std.testing.expect(!vm.visit(0, 5, &chans));
    try std.testing.expect(vm.visit(0, 5, &chans));
    chans[0].patloop_count = 6;
    try std.testing.expect(!vm.visit(0, 5, &chans));
}

test "XXIX.B5: a FULL song-end table ends the song where it filled — the rule a smaller table lives by" {
    // The key table's size is a compile-time choice now
    // (`song_end_table_len`, src/options.zig), so what happens PAST it is
    // a law, not an accident: `insert` finds no free slot, `visit` reads
    // the new arrival as a repeat, and a `.once` render ends at that row.
    // Every one of the table's entries is usable first: exactly
    // TABLE_LEN distinct loop-state arrivals are new, the next one ends.
    // And the lookahead says so FIRST (review 1): `wouldEnd` is visit's
    // pure twin, and the transport's peek must never announce a row the
    // map then kills — on a full table it used to answer "plays".
    const gpa = std.testing.allocator;
    const vm = try gpa.create(VisitedMap);
    defer gpa.destroy(vm);
    var chans: [64]Channel = @splat(.{});
    vm.reset();
    // one key per arrival: a fresh position with a count in flight
    // (positions 0..65533 run order-major, never (255, 254) or (255, 255),
    // which phase two keeps for itself; past them the count tells
    // arrivals apart)
    const arrival = struct {
        fn at(i: usize, ch: []Channel) struct { order: u32, row: u32 } {
            const p = i % 65534;
            ch[0].patloop_count = @intCast(1 + i / 65534);
            return .{ .order = @intCast(p / 256), .row = @intCast(p % 256) };
        }
    }.at;
    for (0..VisitedMap.TABLE_LEN) |i| {
        const a = arrival(i, &chans);
        if (vm.wouldEnd(a.order, a.row, &chans) or vm.visit(a.order, a.row, &chans)) {
            std.debug.print("arrival {d} of {d} read as a repeat\n", .{ i, VisitedMap.TABLE_LEN });
            return error.TableFilledEarly;
        }
    }
    var used: usize = 0;
    for (vm.table) |k| used += @intFromBool(k != 0);
    try std.testing.expectEqual(VisitedMap.TABLE_LEN, used);
    // full: the next NEW arrival is the end, and the lookahead knew it
    const next = arrival(VisitedMap.TABLE_LEN, &chans);
    try std.testing.expect(vm.wouldEnd(next.order, next.row, &chans));
    try std.testing.expect(vm.visit(next.order, next.row, &chans));
    // and an arrival already in the table is still a repeat, as ever
    const first = arrival(0, &chans);
    try std.testing.expect(vm.wouldEnd(first.order, first.row, &chans));
    try std.testing.expect(vm.visit(first.order, first.row, &chans));

    // PHASE TWO — ONE SLOT LEFT, AND A ROW THAT NEEDS TWO. A row reached
    // plainly, then again with a loop in flight, records its plain visit
    // as the empty state too: `visit` inserts `key(pos, 0)` (it takes the
    // last slot) and then `key(pos, sh)` (refused), so the arrival ends
    // the song. One slot fits a one-key arrival, and not this one. With
    // room the same two-key arrival PLAYS (review 2): a lookahead that
    // called every two-key arrival an end would kill real rows.
    vm.reset();
    chans[0].patloop_count = 0;
    try std.testing.expect(!vm.visit(255, 255, &chans)); // the plain visits
    try std.testing.expect(!vm.visit(255, 254, &chans));
    chans[0].patloop_count = 1;
    try std.testing.expect(!vm.wouldEnd(255, 254, &chans)); // two keys, room: plays
    try std.testing.expect(!vm.visit(255, 254, &chans)); // ... and takes two slots
    for (0..VisitedMap.TABLE_LEN - 3) |i| {
        const a = arrival(i, &chans);
        if (vm.visit(a.order, a.row, &chans)) return error.TableFilledEarly;
    }
    const one = arrival(VisitedMap.TABLE_LEN - 1, &chans);
    try std.testing.expect(!vm.wouldEnd(one.order, one.row, &chans)); // one key, one slot: plays
    chans[0].patloop_count = 1;
    try std.testing.expect(vm.wouldEnd(255, 255, &chans)); // two keys, one slot: ends
    try std.testing.expect(vm.visit(255, 255, &chans));
    used = 0;
    for (vm.table) |k| used += @intFromBool(k != 0);
    try std.testing.expectEqual(VisitedMap.TABLE_LEN, used); // key(pos, 0) took the last slot
}

test "I.3d+ SBx: a beaten loop still arms, the count carries through B00, the state map ends the song" {
    // probe-a: pat0 r0 = SB0, r1 = SB4 | B01 (right of it, WINS the
    // row); pat1 r1 = B00. The armed count survives every jump and
    // decrements once per pass, so five passes have five distinct
    // states — the sixth arrival at (0,0) repeats the first and ends
    // the song. openmpt: 2.400 s = exactly these 20 rows.
    const gpa = std.testing.allocator;
    var c0: [2 * itf.MAX_CHANNELS]itf.Cell = @splat(.{});
    c0[0] = .{ .fx = FX_S, .fxparam = 0xB0 };
    c0[itf.MAX_CHANNELS] = .{ .fx = FX_S, .fxparam = 0xB4 };
    c0[itf.MAX_CHANNELS + 1] = .{ .fx = FX_B, .fxparam = 1 };
    var c1: [2 * itf.MAX_CHANNELS]itf.Cell = @splat(.{});
    c1[itf.MAX_CHANNELS] = .{ .fx = FX_B, .fxparam = 0 };
    var pats = [2]itf.Pattern{
        .{ .rows = 2, .cells = &c0 },
        .{ .rows = 2, .cells = &c1 },
    };
    var orders = [2]u8{ 0, 1 };
    var it_mod = itf.Module{ .gpa = undefined, .arena = undefined, .orders = &orders, .patterns = &pats };

    const h = try patloopPlayer(gpa, &it_mod);
    defer gpa.destroy(h.p);
    defer gpa.destroy(h.vm);
    const log = LatchLog.run(h.p, 4000);
    try log.expect(&([_][2]u32{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 0 }, .{ 1, 1 } } ** 5));
    try std.testing.expect(h.p.ended);
}

test "I.3d+ SBx: the loop target carries across patterns (expiry bump, no SB0) and a mid-loop state ends it" {
    // probe-d: pat0 loops rows 1-3 twice (SB0@1, SB1@3; the expiry
    // bumps the target to 4); pat1's SB1 has NO SB0 and jumps FORWARD
    // to that carried row 4, skipping its own row 3. The wrap pass dies
    // at (0,2), whose count=1 state was recorded during pass one's
    // loop. The sequence is the libopenmpt trace, row for row.
    const gpa = std.testing.allocator;
    var c0: [8 * itf.MAX_CHANNELS]itf.Cell = @splat(.{});
    c0[1 * itf.MAX_CHANNELS] = .{ .fx = FX_S, .fxparam = 0xB0 };
    c0[3 * itf.MAX_CHANNELS] = .{ .fx = FX_S, .fxparam = 0xB1 };
    var c1: [8 * itf.MAX_CHANNELS]itf.Cell = @splat(.{});
    c1[2 * itf.MAX_CHANNELS] = .{ .fx = FX_S, .fxparam = 0xB1 };
    var pats = [2]itf.Pattern{
        .{ .rows = 8, .cells = &c0 },
        .{ .rows = 8, .cells = &c1 },
    };
    var orders = [2]u8{ 0, 1 };
    var it_mod = itf.Module{ .gpa = undefined, .arena = undefined, .orders = &orders, .patterns = &pats };

    const h = try patloopPlayer(gpa, &it_mod);
    defer gpa.destroy(h.p);
    defer gpa.destroy(h.vm);
    const log = LatchLog.run(h.p, 4000);
    try log.expect(&[_][2]u32{
        .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 0, 3 }, // first walk
        .{ 0, 1 }, .{ 0, 2 }, .{ 0, 3 }, // the one repeat (SB1)
        .{ 0, 4 }, .{ 0, 5 }, .{ 0, 6 }, .{ 0, 7 }, // expiry bumped to 4
        .{ 1, 0 }, .{ 1, 1 }, .{ 1, 2 }, // pat1 up to its SB1...
        .{ 1, 4 }, .{ 1, 5 }, .{ 1, 6 }, .{ 1, 7 }, // ...carried target 4
        // wrap: (0,0) is fresh at count=1, then (0,1) repeats the state
        // pass one's loop return recorded there - the song ends
        .{ 0, 0 },
    });
    try std.testing.expect(h.p.ended);
}

test "I.3d+ SBx: a carried target past the pattern's end continues with the next order" {
    // probe-f (LoopStartAfterPatternEnd.it): pat0's SB1 has no SB0 —
    // it loops to row 0 and its expiry bumps the target to 8. pat1's
    // SB1 inherits target 8 >= its 4 rows, so the "loop" falls through
    // to the next order, row 0. The wrap dies at (0,0), whose count=1
    // state was recorded when pat0's own loop returned.
    const gpa = std.testing.allocator;
    var c0: [8 * itf.MAX_CHANNELS]itf.Cell = @splat(.{});
    c0[7 * itf.MAX_CHANNELS] = .{ .fx = FX_S, .fxparam = 0xB1 };
    var c1: [4 * itf.MAX_CHANNELS]itf.Cell = @splat(.{});
    c1[1 * itf.MAX_CHANNELS] = .{ .fx = FX_S, .fxparam = 0xB1 };
    var c2: [4 * itf.MAX_CHANNELS]itf.Cell = @splat(.{});
    var pats = [3]itf.Pattern{
        .{ .rows = 8, .cells = &c0 },
        .{ .rows = 4, .cells = &c1 },
        .{ .rows = 4, .cells = &c2 },
    };
    var orders = [3]u8{ 0, 1, 2 };
    var it_mod = itf.Module{ .gpa = undefined, .arena = undefined, .orders = &orders, .patterns = &pats };

    const h = try patloopPlayer(gpa, &it_mod);
    defer gpa.destroy(h.p);
    defer gpa.destroy(h.vm);
    const log = LatchLog.run(h.p, 4000);
    try log.expect(&[_][2]u32{
        .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 0, 3 }, .{ 0, 4 }, .{ 0, 5 }, .{ 0, 6 }, .{ 0, 7 },
        .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 0, 3 }, .{ 0, 4 }, .{ 0, 5 }, .{ 0, 6 }, .{ 0, 7 },
        .{ 1, 0 }, .{ 1, 1 }, // SB1 -> carried 8 >= 4 rows -> next order
        .{ 2, 0 }, .{ 2, 1 },
        .{ 2, 2 },
        .{ 2, 3 },
        // wrap: (0,0) with count=1 was seen on pat0's loop return - end
    });
    try std.testing.expect(h.p.ended);
}

// THE ORDER LIST'S OUT-OF-RANGE ENTRY (s152, XXV C5a). ITTECH's four
// lines on the order list name 255 and 254 and say "Valid values are
// from 0->199"; they do not say what a value inside that range does
// when it points at a pattern THE FILE DOES NOT HAVE. openmpt SKIPS it
// — measured on a render and on `--info`, over seven detected tracker
// stamps and over the 200..253 band as well (tests/corpus/inst/
// order-oor.it, whose walk this test is) — and the law does not branch
// on the stamp.
//
// We played it as an empty 64-row pattern for 151 sessions, because
// THE SLOT LAW hands every song all 256 slots and this guard asked
// `>= mod.patterns.len`: a test that can never fire on a byte a `u8`
// can hold. Eight real modules ran 1.6 to 35.5 s long on it.
test "C5a: an order past the pattern span is skipped like +++, a declared empty one plays" {
    const gpa = std.testing.allocator;
    var cells: [4][2 * itf.MAX_CHANNELS]itf.Cell = @splat(@splat(.{}));
    var pats: [4]itf.Pattern = undefined;
    for (&pats, 0..) |*p, i| p.* = .{ .rows = 2, .cells = cells[i][0..] };
    // the corpus file's own order list: a byte just past the count, and
    // one in the band ITTECH calls invalid, with a DECLARED pattern
    // between them that must still cost its rows
    var orders = [_]u8{ 0, 5, 1, 3, 200, 2, 0xFF };
    var it_mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .orders = &orders,
        .patterns = &pats,
        .declared_patterns = 4,
    };
    try std.testing.expectEqual(@as(usize, 4), it_mod.patternSpan());

    const h = try patloopPlayer(gpa, &it_mod);
    defer gpa.destroy(h.p);
    defer gpa.destroy(h.vm);
    const log = LatchLog.run(h.p, 4000);
    try log.expect(&[_][2]u32{
        .{ 0, 0 }, .{ 0, 1 }, // order 0
        // order 1 is `5`, past the span — no rows at all
        .{ 1, 0 }, .{ 1, 1 }, // order 2
        .{ 3, 0 }, .{ 3, 1 }, // order 3: DECLARED, so it plays
        // order 4 is `200`, past the span — no rows at all
        .{ 2, 0 }, .{ 2, 1 }, // order 5
        // order 6 is `---`
    });
    try std.testing.expect(h.p.ended);

    // THE PARKED MIRROR agrees with the walk: peekNextPosition is a
    // second copy of it (the host's `position()` before the first
    // tick), and a split between the two is the class of defect
    // BACKLOG's standing pool D2 exists for. Parked on order 0, the next
    // position is order 2's PATTERN 1 — the `5` is not a position, and
    // before C5a this returned null, i.e. "the song ends here".
    const p2 = try gpa.create(Player);
    defer gpa.destroy(p2);
    p2.init(&it_mod, 48000);
    p2.loop_song = false;
    p2.process_order = 0;
    p2.cur_order = 0;
    p2.cur_pattern = 0;
    p2.process_row = 1; // the last row of pattern 0
    const nxt = p2.peekNextPosition().?;
    try std.testing.expectEqual(@as(u32, 1), nxt.pattern); // not 5, not the end
    try std.testing.expectEqual(@as(u32, 0), nxt.row);
}

// The two controls the SONG SCREEN needs to act on what you HEAR and
// not only on what will be saved: PLAY FROM HERE, and a channel setup
// that is re-read while the transport runs.
test "song screen: order_request starts there (+++ skipped), chan setup is live" {
    const gpa = std.testing.allocator;
    var cells: [4][4 * itf.MAX_CHANNELS]itf.Cell = @splat(@splat(.{}));
    var pats: [4]itf.Pattern = undefined;
    for (&pats, 0..) |*p, i| p.* = .{ .rows = 4, .cells = cells[i][0..] };
    var orders = [_]u8{ 0, 1, 0xFE, 2, 3, 0xFF };
    var it_mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .orders = &orders,
        .patterns = &pats,
    };

    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&it_mod, 48000);
    var out: [960]f32 = @splat(0); // 10 ms stereo — one render, one request

    // F7 on order 3 lands on ITS pattern, and the transport starts
    p.playing.store(true, .release);
    p.order_request.store(3 + 1, .release);
    p.render(out[0..]);
    try std.testing.expectEqual(@as(u32, 3), p.cur_order);
    try std.testing.expectEqual(@as(u32, 2), p.cur_pattern);
    try std.testing.expectEqual(@as(u32, 0), p.row);

    // F7 on the +++ walks through it exactly as mid-song playback does,
    // because the request parks one BEFORE the target and takes the
    // ordinary walk from there rather than a second copy of it
    p.order_request.store(2 + 1, .release);
    p.render(out[0..]);
    try std.testing.expectEqual(@as(u32, 3), p.cur_order);
    try std.testing.expectEqual(@as(u32, 2), p.cur_pattern);

    // ... and the first position is reachable (process_order goes to -1)
    p.order_request.store(0 + 1, .release);
    p.render(out[0..]);
    try std.testing.expectEqual(@as(u32, 0), p.cur_order);
    try std.testing.expectEqual(@as(u32, 0), p.cur_pattern);

    // LIVE CHANNEL SETUP: pan/volume/mute edited under a running
    // transport arrive on the next callback, no device stop, no restart
    try std.testing.expectEqual(@as(i32, 64), p.channels[0].chan_vol);
    try std.testing.expect(!p.channels[0].muted);
    it_mod.chan_vol[0] = 17;
    it_mod.chan_pan[0] = 100 | 128; // surround AND muted
    p.render(out[0..]); // no bump yet: nothing may change
    try std.testing.expectEqual(@as(i32, 64), p.channels[0].chan_vol);
    _ = p.chan_setup_gen.fetchAdd(1, .release);
    p.render(out[0..]);
    try std.testing.expectEqual(@as(i32, 17), p.channels[0].chan_vol);
    try std.testing.expectEqual(@as(i32, 32), p.channels[0].pan); // surround centres
    try std.testing.expect(p.channels[0].muted);
}

// m64's s109 report, reproduced from his own recipe: mute a channel,
// unmute it, SOLO another, then STOP and F6 — and the soloed channel
// played WITH the ones the grid was drawing dimmed.
//
// `restart` re-inits the whole Player and hand-restores what must
// survive; `glance_mute` was not on that list, so every rewind zeroed
// the IT side's SOLO while the UI kept its own mirror of it. It is the
// only one of the four mute masks that lives on the Player — the SID
// gate mask is the engine's and DUST's/DUSK's are their racks' — which
// is why the synth halves never showed this and the IT half did.
test "a rewind keeps the IT side's SOLO glance (m64's s109 report)" {
    const gpa = std.testing.allocator;
    const m = try itf.Module.createSeeded(gpa, "t");
    defer m.deinit();

    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(m, 48000);

    // SOLO channel 2: every other PCM channel gets a glance bit, which
    // is exactly what publishMixMasks composes for a channel solo.
    var glance: u64 = 0;
    for (0..itf.MAX_CHANNELS) |i| {
        if (i != 2) glance |= @as(u64, 1) << @intCast(i);
    }
    p.glance_mute.store(glance, .monotonic);
    _ = p.chan_setup_gen.fetchAdd(1, .release);
    var out: [960]f32 = @splat(0);
    p.playing.store(true, .release);
    p.render(out[0..]);
    try std.testing.expect(!p.channels[2].muted); // the soloed one plays
    try std.testing.expect(p.channels[0].muted); // ... and no other does
    try std.testing.expect(p.channels[3].muted);

    // STOP, then F6: the transport rewinds. The solo must still be here
    // — before the fix, all four channels came back audible while the
    // grid went on drawing three of them dimmed.
    p.playing.store(false, .release);
    p.restart();
    try std.testing.expectEqual(glance, p.glance_mute.load(.monotonic));
    try std.testing.expect(!p.channels[2].muted);
    try std.testing.expect(p.channels[0].muted);
    try std.testing.expect(p.channels[3].muted);

    // ... and it is still live afterwards: rendering does not undo it
    p.playing.store(true, .release);
    p.render(out[0..]);
    try std.testing.expect(p.channels[0].muted);
    try std.testing.expect(!p.channels[2].muted);

    // a SAVED mute composes with it rather than replacing it (the two
    // halves of `ch.muted`), and survives the same rewind
    m.chan_pan[2] |= 128;
    _ = p.chan_setup_gen.fetchAdd(1, .release);
    p.render(out[0..]);
    try std.testing.expect(p.channels[2].muted); // soloed BUT muted
    p.restart();
    try std.testing.expect(p.channels[2].muted);
}

test "M8 oracle: tick-locked SWM transport == absolute 50 Hz lane (fspeed 1)" {
    // The co-playback proof: driving the (M6c register-exact) SWM player
    // from IT tracker ticks at speed 6 / 125 BPM must produce the
    // IDENTICAL call-for-call register stream as the absolute 50 Hz
    // frame lane it replaces. congabeat exercises funktempo, tempo
    // programs and per-track tempos through the coupled transport.
    const swplayer = @import("../sid/swplayer.zig");
    const swmod = @import("../sid/swmod.zig");
    const gpa = std.testing.allocator;

    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/congabeat.swm", 1 << 20);
    defer gpa.free(bytes);
    const sm = try swmod.load(gpa, bytes);
    defer sm.deinit();
    try std.testing.expectEqual(@as(u8, 1), sm.header.fspeed);

    const CALLS: u32 = 50 * 20; // 20 s of transport

    // reference: the absolute 50 Hz lane = a plain playerCall loop
    var ref = CoCap{ .gpa = gpa };
    defer ref.deinit();
    var ref_p = swplayer.SwPlayer.init(sm, 0);
    ref_p.playing.store(true, .release);
    var c: u32 = 0;
    while (c < CALLS) : (c += 1) {
        ref.call = c;
        ref_p.playerCall(&ref);
    }

    // coupled: the same tune fired from IT tracker ticks
    var cap = CoCap{ .gpa = gpa };
    defer cap.deinit();
    var co_p = swplayer.SwPlayer.init(sm, 0);
    co_p.playing.store(true, .release);
    cap.sw = &co_p;

    var cells: [64 * itf.MAX_CHANNELS]itf.Cell = @splat(.{});
    var pats = [1]itf.Pattern{.{ .rows = 64, .cells = &cells }};
    var orders = [1]u8{0};
    var it_mod = itf.Module{ .gpa = undefined, .arena = undefined, .orders = &orders, .patterns = &pats };

    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&it_mod, 48000);
    p.loop_song = true;
    p.playing.store(true, .release);
    p.swm_call_fn = coHookFor(swplayer.SwPlayer);
    p.swm_call_ctx = &cap;
    p.swm_fspeed = 1;
    cap.player = p;

    // 512-frame chunks: tick boundaries (960 samples) straddle buffers
    var buf: [1024]f32 = undefined;
    while (cap.call < CALLS) {
        @memset(&buf, 0);
        p.render(&buf);
    }

    try std.testing.expect(ref.recs.items.len > 5000); // nontrivial stream
    const n = @min(ref.recs.items.len, cap.recs.items.len);
    for (ref.recs.items[0..n], cap.recs.items[0..n], 0..) |a, b, k| {
        if (a.call >= CALLS) break; // the coupled side may overshoot a call
        if (a.call != b.call or a.addr != b.addr or a.val != b.val) {
            std.debug.print(
                "M8 oracle diverges at write {d}: lane call {d} ${x:0>2}={x:0>2}  " ++
                    "vs tick call {d} ${x:0>2}={x:0>2}\n",
                .{ k, a.call, a.addr, a.val, b.call, b.addr, b.val },
            );
            return error.OracleMismatch;
        }
    }
    // every call-0 fire sits exactly on a tick boundary
    for (cap.offs.items) |o| try std.testing.expectEqual(@as(u32, 0), o);
}

test "M8 oracle: multispeed sub-calls land at sub-tick offsets (fspeed 2)" {
    // demo-example is a 2x tune: the tracker tick must carry TWO player
    // calls — call 0 on the boundary, the sub-call exactly half a tick
    // (480 samples) later — and the register stream must still equal the
    // absolute 100 Hz lane call for call.
    const swplayer = @import("../sid/swplayer.zig");
    const swmod = @import("../sid/swmod.zig");
    const gpa = std.testing.allocator;

    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/demo-example.swm", 1 << 20);
    defer gpa.free(bytes);
    const sm = try swmod.load(gpa, bytes);
    defer sm.deinit();
    try std.testing.expectEqual(@as(u8, 2), sm.header.fspeed);

    const CALLS: u32 = 100 * 10; // 10 s at 2 x 50 Hz

    var ref = CoCap{ .gpa = gpa };
    defer ref.deinit();
    var ref_p = swplayer.SwPlayer.init(sm, 0);
    ref_p.playing.store(true, .release);
    var c: u32 = 0;
    while (c < CALLS) : (c += 1) {
        ref.call = c;
        ref_p.playerCall(&ref);
    }

    var cap = CoCap{ .gpa = gpa };
    defer cap.deinit();
    var co_p = swplayer.SwPlayer.init(sm, 0);
    co_p.playing.store(true, .release);
    cap.sw = &co_p;

    var cells: [64 * itf.MAX_CHANNELS]itf.Cell = @splat(.{});
    var pats = [1]itf.Pattern{.{ .rows = 64, .cells = &cells }};
    var orders = [1]u8{0};
    var it_mod = itf.Module{ .gpa = undefined, .arena = undefined, .orders = &orders, .patterns = &pats };

    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&it_mod, 48000);
    p.loop_song = true;
    p.playing.store(true, .release);
    p.swm_call_fn = coHookFor(swplayer.SwPlayer);
    p.swm_call_ctx = &cap;
    p.swm_fspeed = sm.header.fspeed;
    cap.player = p;

    var buf: [1024]f32 = undefined; // odd vs 960: boundaries cross buffers
    while (cap.call < CALLS) {
        @memset(&buf, 0);
        p.render(&buf);
    }

    try std.testing.expect(ref.recs.items.len > 1000);
    const n = @min(ref.recs.items.len, cap.recs.items.len);
    for (ref.recs.items[0..n], cap.recs.items[0..n], 0..) |a, b, k| {
        if (a.call >= CALLS) break;
        if (a.call != b.call or a.addr != b.addr or a.val != b.val) {
            std.debug.print(
                "M8 2x oracle diverges at write {d}: lane call {d} ${x:0>2}={x:0>2}  " ++
                    "vs tick call {d} ${x:0>2}={x:0>2}\n",
                .{ k, a.call, a.addr, a.val, b.call, b.addr, b.val },
            );
            return error.OracleMismatch;
        }
    }
    // fire offsets alternate 0 (tick boundary) / 480 (half of the
    // 960-sample tick at 125 BPM) — the M6c write-spacing lesson upheld
    for (cap.offs.items, 0..) |o, k| {
        const expect: u32 = if (k % 2 == 0) 0 else 480;
        try std.testing.expectEqual(expect, o);
    }
}

test "M8: Txx bends the SWM transport with the tracker clock" {
    // T FA = 250 BPM doubles the tick rate: one rendered second must
    // carry exactly 100 player calls (480-sample ticks) instead of 50.
    const swplayer = @import("../sid/swplayer.zig");
    const swmod = @import("../sid/swmod.zig");
    const gpa = std.testing.allocator;

    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/swm/congabeat.swm", 1 << 20);
    defer gpa.free(bytes);
    const sm = try swmod.load(gpa, bytes);
    defer sm.deinit();

    var cap = CoCap{ .gpa = gpa };
    defer cap.deinit();
    var co_p = swplayer.SwPlayer.init(sm, 0);
    co_p.playing.store(true, .release);
    cap.sw = &co_p;

    var cells: [64 * itf.MAX_CHANNELS]itf.Cell = @splat(.{});
    cells[0] = .{ .fx = 'T' - 'A' + 1, .fxparam = 0xFA }; // tempo 250
    var pats = [1]itf.Pattern{.{ .rows = 64, .cells = &cells }};
    var orders = [1]u8{0};
    var it_mod = itf.Module{ .gpa = undefined, .arena = undefined, .orders = &orders, .patterns = &pats };

    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&it_mod, 48000);
    p.loop_song = true;
    p.playing.store(true, .release);
    p.swm_call_fn = coHookFor(swplayer.SwPlayer);
    p.swm_call_ctx = &cap;
    p.swm_fspeed = 1;
    cap.player = p;

    var rendered: usize = 0;
    var buf: [1024]f32 = undefined;
    while (rendered < 48000) {
        // @min with a comptime bound range-narrows (the CLAUDE.md gotcha)
        const take: usize = @min(buf.len / 2, 48000 - rendered);
        @memset(buf[0 .. take * 2], 0);
        p.render(buf[0 .. take * 2]);
        rendered += take;
    }
    // ticks at 0, 480, ..., 47520 = exactly 100 boundaries in the second
    try std.testing.expectEqual(@as(u32, 100), cap.call);
}

test "hybrid corpus demo drives all three SID voices (loop wrap included)" {
    const itl = @import("../it/loader.zig");
    const swinst = @import("../sid/swinst.zig");
    const gpa = std.testing.allocator;

    const bytes = try std.fs.cwd().readFileAlloc(gpa, "tests/corpus/hybrid/hybrid-demo.it", 1 << 20);
    defer gpa.free(bytes);
    const m = try itl.load(gpa, bytes);
    defer m.deinit();

    var insts: [3]swinst.SwInstrument = undefined;
    for ([_][]const u8{
        "tests/corpus/sid-wizard/bass-funkfil.swi",
        "tests/corpus/sid-wizard/brass-synth.swi",
        "tests/corpus/sid-wizard/bell-glassy.swi",
    }, 0..) |path, k| {
        const b = try std.fs.cwd().readFileAlloc(gpa, path, 4096);
        defer gpa.free(b);
        insts[k] = try swinst.parseSwiFile(b);
    }

    const Cap = struct {
        var writes: [3]usize = @splat(0); // per-voice register writes
        var common: usize = 0;
        fn writeFn(ctx: *anyopaque, addr: u8, val: u8) void {
            _ = ctx;
            _ = val;
            if (addr < 21) writes[addr / 7] += 1 else common += 1;
        }
    };
    Cap.writes = @splat(0);
    Cap.common = 0;

    var hs = swhy.HybridSid{ .pool = &insts, .write_fn = Cap.writeFn };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(m, 48000);
    p.loop_song = true; // wraps after 64 rows -> peek walks the order loop
    p.playing.store(true, .release);
    p.sids[0] = &hs;
    p.sid_mask = 0b111000; // channels 4,5,6 (0-based 3,4,5)
    p.sid_voice_chan[0] = .{ 3, 4, 5 };

    var tick: u32 = 0;
    while (tick < 64 * 6 * 3) : (tick += 1) { // three loops of the pattern
        p.processTick();
        try std.testing.expect(!p.ended);
        p.sidTick();
    }
    for (Cap.writes) |w| try std.testing.expect(w > 500); // every voice plays
    try std.testing.expect(Cap.common > 1000); // COMMONREGS every tick
}

// THE RIG, at the driver level (session 17). Two chips on one row clock,
// six columns, one shared instrument pool. Two things have to be true at
// once and they pull in opposite directions:
//
//   1. the chips are INDEPENDENT — chip 2's registers must never land on
//      chip 1, which is the whole reason each HybridSid carries its own
//      SwChip (filter, main volume, the voice-3->2->1 ring) and its own
//      write sink;
//   2. the chips are SIMULTANEOUS — one row clock, so a note in chip 2's
//      column starts on the same tick as one in chip 1's.
//
// The sharpest statement of (1) is the last assertion: chip 0's register
// stream in a TWO-chip rig is byte-for-byte the stream it produces alone.
// Adding a chip is additive or it is a regression.
test "rig: two chips play independently off one row clock" {
    const itf_ = itf;
    const gpa = std.testing.allocator;

    const m = try itf_.Module.createSeeded(gpa, "rig");
    defer m.deinit();
    var insts = try loadSdfxInsts(gpa);

    // chip 0 -> channels 0,1,2 ; chip 1 -> channels 3,4,5. Chip 0 gets a
    // note on its voice 0 at row 0; chip 1 gets one on ITS voice 0 at the
    // same row, plus a second note later that chip 0 never sees.
    const cells = m.patterns[0].cells;
    const W = itf_.MAX_CHANNELS;
    cells[0 * W + 0] = .{ .note = 61, .ins = 1 };
    cells[0 * W + 3] = .{ .note = 73, .ins = 2 };
    cells[8 * W + 4] = .{ .note = 66, .ins = 3 };

    const Cap = struct {
        var log: [2]std.ArrayListUnmanaged(u16) = @splat(.{});
        var alloc: std.mem.Allocator = undefined;
        fn w0(ctx: *anyopaque, addr: u8, val: u8) void {
            _ = ctx;
            log[0].append(alloc, (@as(u16, addr) << 8) | val) catch {};
        }
        fn w1(ctx: *anyopaque, addr: u8, val: u8) void {
            _ = ctx;
            log[1].append(alloc, (@as(u16, addr) << 8) | val) catch {};
        }
    };
    Cap.alloc = gpa;
    Cap.log = @splat(.{});
    defer for (&Cap.log) |*l| l.deinit(gpa);

    var a = swhy.HybridSid{ .pool = &insts, .write_fn = Cap.w0 };
    var b = swhy.HybridSid{ .pool = &insts, .write_fn = Cap.w1 };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(m, 48000);
    p.playing.store(true, .release);
    p.sids[0] = &a;
    p.sids[1] = &b;
    p.sid_mask = 0b111111;
    p.sid_voice_chan[0] = .{ 0, 1, 2 };
    p.sid_voice_chan[1] = .{ 3, 4, 5 };

    var tick: u32 = 0;
    while (tick < 16 * 6) : (tick += 1) {
        p.processTick();
        p.sidTick();
    }

    // both chips ran, and neither is a copy of the other
    try std.testing.expect(Cap.log[0].items.len > 100);
    try std.testing.expect(Cap.log[1].items.len > 100);
    try std.testing.expect(!std.mem.eql(u16, Cap.log[0].items, Cap.log[1].items));

    // chip 1's extra note at row 8 shows up as gate-on traffic on ITS
    // voice 1 ($07..$0D) — a register range chip 0 never wrote a note to
    var b_v1_gate = false;
    for (Cap.log[1].items) |e| {
        if (@as(u8, @truncate(e >> 8)) == 0x0B and (@as(u8, @truncate(e)) & 1) != 0)
            b_v1_gate = true;
    }
    try std.testing.expect(b_v1_gate);

    // ---- and now the same rig with chip 1 absent: chip 0 must not move
    var solo_log = std.ArrayListUnmanaged(u16){};
    defer solo_log.deinit(gpa);
    const Solo = struct {
        var out: *std.ArrayListUnmanaged(u16) = undefined;
        var alloc: std.mem.Allocator = undefined;
        fn w(ctx: *anyopaque, addr: u8, val: u8) void {
            _ = ctx;
            out.append(alloc, (@as(u16, addr) << 8) | val) catch {};
        }
    };
    Solo.out = &solo_log;
    Solo.alloc = gpa;

    var c = swhy.HybridSid{ .pool = &insts, .write_fn = Solo.w };
    const q = try gpa.create(Player);
    defer gpa.destroy(q);
    q.init(m, 48000);
    q.playing.store(true, .release);
    q.sids[0] = &c;
    q.sid_mask = 0b000111;
    q.sid_voice_chan[0] = .{ 0, 1, 2 };
    tick = 0;
    while (tick < 16 * 6) : (tick += 1) {
        q.processTick();
        q.sidTick();
    }
    try std.testing.expectEqualSlices(u16, solo_log.items, Cap.log[0].items);
}

// I.2e — the trigger-time instrument randoms + pitch-pan. PPS is exact
// arithmetic (schism's formula on our 0..64 pan scale); the swings are
// judged on the three properties that make them safe to ship: bounded,
// DETERMINISTIC per seed (a render is reproducible), and actually
// varying between triggers. A no-swing instrument must leave both
// fields at 0 — that zero is what keeps every pre-I.2e render
// bit-identical (the gain path branches on it).
test "I.2e: PPS pans by mapped-note distance; a plain instrument stays zeroed" {
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 16;
    var samples = [1]itf.Sample{.{ .length = 16, .data = &smp_data }};
    var insts = [2]itf.Instrument{ .{ .pps = 32, .ppc = 60 }, .{} };
    for (&insts) |*ins| {
        for (&ins.note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    }
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);

    // C-5 (61) == PPC -> no shift; +-8 semitones at PPS 32 -> hard +-32
    p.noteOn(&p.channels[0], 61, 1);
    try std.testing.expectEqual(@as(i32, 0), p.channels[0].v.swing_pan);
    p.noteOn(&p.channels[0], 69, 1);
    try std.testing.expectEqual(@as(i32, 32), p.channels[0].v.swing_pan);
    p.noteOn(&p.channels[0], 53, 1);
    try std.testing.expectEqual(@as(i32, -32), p.channels[0].v.swing_pan);
    p.noteOn(&p.channels[0], 63, 1);
    try std.testing.expectEqual(@as(i32, 8), p.channels[0].v.swing_pan);
    // I02 carries no PPS and no randoms: both swings stay 0
    p.noteOn(&p.channels[0], 75, 2);
    try std.testing.expectEqual(@as(i32, 0), p.channels[0].v.swing_pan);
    try std.testing.expectEqual(@as(i32, 0), p.channels[0].v.swing_vol);
}

test "I.2e: RV/RP swings are bounded, deterministic, and vary across triggers" {
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 16;
    var samples = [1]itf.Sample{.{ .length = 16, .data = &smp_data }};
    var insts = [1]itf.Instrument{.{ .rand_vol = 50, .rand_pan = 32 }};
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .instruments = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p1 = try gpa.create(Player);
    defer gpa.destroy(p1);
    const p2 = try gpa.create(Player);
    defer gpa.destroy(p2);
    p1.init(&mod, 48000);
    p2.init(&mod, 48000);

    var vols: [8]i32 = undefined;
    var distinct = false;
    for (0..8) |i| {
        p1.noteOn(&p1.channels[0], 61, 1);
        p2.noteOn(&p2.channels[0], 61, 1);
        const v1 = p1.channels[0].v;
        // same fixed seed -> the same draws, note for note
        try std.testing.expectEqual(v1.swing_vol, p2.channels[0].v.swing_vol);
        try std.testing.expectEqual(v1.swing_pan, p2.channels[0].v.swing_pan);
        // RV 50% of iv 64 -> |swing| <= 32; RP 32 -> |swing| <= 32
        try std.testing.expect(v1.swing_vol >= -32 and v1.swing_vol <= 32);
        try std.testing.expect(v1.swing_pan >= -32 and v1.swing_pan <= 32);
        vols[i] = v1.swing_vol;
        if (i > 0 and vols[i] != vols[0]) distinct = true;
    }
    try std.testing.expect(distinct); // it does actually swing

    // restart() re-seeds (via init's defaults): the sequence starts over,
    // so F5-from-the-top plays the same "random" performance every time
    p1.restart();
    p1.playing.store(false, .monotonic);
    p1.noteOn(&p1.channels[0], 61, 1);
    try std.testing.expectEqual(vols[0], p1.channels[0].v.swing_vol);
}

test "XVIII the probe: a jam-armed ring holds the keyboard's own samples" {
    const gpa = std.testing.allocator;
    // a sample impossible to confuse with silence: full-scale and
    // alternating, so a zero in the ring would be a real hole
    var smp_data: [64]i16 = undefined;
    for (&smp_data, 0..) |*v, i| v.* = if (i % 2 == 0) 12000 else -12000;
    var samples = [1]itf.Sample{.{ .length = 64, .data = &smp_data, .loop_end = 64 }};
    var ins = itf.Instrument{};
    for (&ins.note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    var insts = [1]itf.Instrument{ins};
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .instruments = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);

    var out: [128 * 2]f32 = @splat(0);
    // ARMED, transport stopped: the keyboard is the only thing making
    // a sample, so the ring must BE the mix — the source law, proven
    // on the one road where the two are provably the same buffer.
    var probe = tapm.Probe{}; // XXI.a: the Engine's instance, wired here
    p.wireProbe(&probe);
    const floor = probe.arm(.pcm_jam, 0);
    p.jamPush(true, 61, 1);
    p.render(&out);

    var ring: [128 * 2]f32 = @splat(0);
    probe.ring.copyLatestSince(&ring, floor);
    var loud = false;
    for (out) |v| {
        if (@abs(v) > 0.01) loud = true;
    }
    try std.testing.expect(loud); // the note really sounded
    try std.testing.expectEqualSlices(f32, &out, &ring);

    // DISARMED: the ring stops moving, whatever the keyboard does
    probe.disarm();
    const held = probe.ring.wpos.load(.acquire);
    @memset(&out, 0);
    p.render(&out);
    try std.testing.expectEqual(held, probe.ring.wpos.load(.acquire));
}

test "I.2e: the envelope dot follows the newest watched voice" {
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 16;
    var samples = [1]itf.Sample{.{ .length = 16, .data = &smp_data }};
    var ins = itf.Instrument{};
    ins.vol_env = .{ .on = true, .nodes = 2 };
    ins.vol_env.points[0] = .{ .tick = 0, .value = 64 };
    ins.vol_env.points[1] = .{ .tick = 100, .value = 0 };
    for (&ins.note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    var insts = [1]itf.Instrument{ins};
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .instruments = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);

    // nothing watched: a trigger + ticks publish nothing
    p.noteOn(&p.channels[0], 61, 1);
    p.voiceTick(&p.channels[0].v, 64, 64, 32);
    try std.testing.expectEqual(ENV_POS_NONE, p.env_pos_pub[0].load(.monotonic));

    // watch I01: the NEXT trigger's voice publishes, tick by tick
    p.watch_ins.store(1, .monotonic);
    p.noteOn(&p.channels[0], 61, 1);
    p.voiceTick(&p.channels[0].v, 64, 64, 32);
    try std.testing.expectEqual(@as(u32, 0), p.env_pos_pub[0].load(.monotonic));
    p.voiceTick(&p.channels[0].v, 64, 64, 32);
    p.voiceTick(&p.channels[0].v, 64, 64, 32);
    try std.testing.expectEqual(@as(u32, 2), p.env_pos_pub[0].load(.monotonic));
    // the pan/pitch envelopes are OFF: their pubs stay NONE
    try std.testing.expectEqual(ENV_POS_NONE, p.env_pos_pub[1].load(.monotonic));

    // a NEWER trigger takes the dot over (newest-voice-wins serial)
    p.noteOn(&p.channels[0], 63, 1);
    p.voiceTick(&p.channels[0].v, 64, 64, 32);
    try std.testing.expectEqual(@as(u32, 0), p.env_pos_pub[0].load(.monotonic));

    // the watch moves to an instrument that never triggered: the OLD
    // voice's publishes stop at the ins gate (the UI clears the pubs)
    p.watch_ins.store(2, .monotonic);
    p.voiceTick(&p.channels[0].v, 64, 64, 32);
    try std.testing.expectEqual(@as(u32, 0), p.env_pos_pub[0].load(.monotonic));

    // THE JAM PATH arms the dot too — the first live session found it
    // dark, because jam voices are BACKGROUND voices and skipped the
    // stamping until armVoiceExtras became the shared trigger tail
    p.watch_ins.store(1, .monotonic);
    p.jamNoteOn(61, 1);
    var jam_voice: ?*Voice = null;
    for (&p.bg) |*v| {
        if (v.active and v.host_chan == JAM_HOST) jam_voice = v;
    }
    try std.testing.expect(jam_voice != null);
    p.voiceTick(jam_voice.?, 64, 64, 32);
    p.voiceTick(jam_voice.?, 64, 64, 32);
    try std.testing.expectEqual(@as(u32, 1), p.env_pos_pub[0].load(.monotonic));
}

// m64's fresh-duet flow, end to end at the player level (session 28,
// the second live dot report): bare start (sample mode, no content) ->
// import a sample -> SOUNDS flip -> +I## -> arm a small vol envelope
// LIVE (after the last graph build, like envedit does) -> jam through
// the RING (jamPush + drainJamRing, the real key path) with the
// transport STOPPED — the idle path must tick the jam voice and light
// the dot.
test "I.2e: the dot lights in a fresh duet - live-armed envelope, ring jam, idle tick" {
    const gpa = std.testing.allocator;
    const mod = try itf.Module.createEmpty(gpa, "fresh");
    defer mod.deinit();
    var frames = [_]i16{0} ** 64;
    _ = try mod.appendSample("kick", "kick.wav", 8363, 1, &frames);
    mod.flags.instruments = true; // the SOUNDS flip
    _ = try mod.appendInstrument("untitled", 1); // [+I##]

    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(mod, 48000); // the +I## rebuild built THIS player

    // ... and only now the envelope is armed, live, through the same
    // storeSafe ordering envedit uses (points, count, bands, on LAST)
    const env = &mod.instruments[0].vol_env;
    env.points[0] = .{ .tick = 0, .value = 64 };
    env.points[1] = .{ .tick = 24, .value = 0 };
    env.nodes = 2;
    env.on = true;

    p.watch_ins.store(1, .monotonic);
    p.jamPush(true, 61, 1); // the piano key, through the real ring
    // transport STOPPED: render() takes the idle path, drains the ring
    // and ticks jam voices on the local clock (a tick is 2.5*rate/tempo
    // samples; hand it about two ticks' worth)
    var sink = [_]f32{0} ** 1024;
    var left: usize = 2 * (48000 * 5 / (125 * 2));
    while (left > 0) {
        const take: usize = @min(left, sink.len / 2);
        p.render(sink[0 .. take * 2]);
        left -= take;
    }
    const pos = p.env_pos_pub[0].load(.monotonic);
    try std.testing.expect(pos != ENV_POS_NONE);
    try std.testing.expect(pos <= 24); // on the curve, not past it
}

test "M33: the grid's sends move the strip's gains, and only while playing" {
    const gpa = std.testing.allocator;
    const m = try itf.Module.createSeeded(gpa, "sends");
    defer m.deinit();
    const W = itf.MAX_CHANNELS;
    const cells = m.patterns[0].cells;
    // channel 0: SEND B (reverb) 40 at row 0, then 0 at row 4.
    // channel 1: SEND A (delay) $64 = the full 100 at row 0.
    cells[0 * W + 0] = .{ .fx = fxm.IT_SEND_FX[1], .fxparam = fxm.sendParam(.it, .reverb, 40) };
    cells[4 * W + 0] = .{ .fx = fxm.IT_SEND_FX[1], .fxparam = fxm.sendParam(.it, .reverb, 0) };
    cells[0 * W + 1] = .{ .fx = fxm.IT_SEND_FX[0], .fxparam = fxm.sendParam(.it, .delay, 100) };

    var room = dsp.Room{};
    room.fx.delay.on = true;
    room.fx.reverb.on = true;
    room.chan_send[0] = .{ 0, 10, 0, 0 }; // the console's own reverb send
    var gen = std.atomic.Value(u32).init(1);
    var auto = fxm.Auto{};

    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(m, 48000);
    p.wireRoom(&room, &gen);
    p.wireAuto(&auto);
    p.playing.store(true, .release);
    p.loadRoom();

    // before a row runs, the console's number is the whole truth
    try std.testing.expectApproxEqAbs(@as(f32, 0.10), p.chan_send_g[0][1], 1e-6);

    p.processTick(); // row 0
    try std.testing.expectApproxEqAbs(@as(f32, 0.40), p.chan_send_g[0][1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.00), p.chan_send_g[1][0], 1e-6);
    // the room itself was never touched — a performance, not an edit
    try std.testing.expectEqual(@as(u8, 10), room.chan_send[0][1]);

    // ... and a later row takes it back down to nothing (not back to 10)
    var tick: u32 = 0;
    while (tick < 4 * 6) : (tick += 1) p.processTick();
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), p.chan_send_g[0][1], 1e-6);

    // a fresh transport is a fresh performance: the console rules again
    p.restart();
    p.loadRoom();
    try std.testing.expect(!auto.any);
    try std.testing.expectApproxEqAbs(@as(f32, 0.10), p.chan_send_g[0][1], 1e-6);
}

test "M33: an SD column's send is its CHIP's, and never reaches the chip" {
    const gpa = std.testing.allocator;
    const m = try itf.Module.createSeeded(gpa, "sdsend");
    defer m.deinit();
    var insts = try loadSdfxInsts(gpa);
    const W = itf.MAX_CHANNELS;
    const cells = m.patterns[0].cells;
    // chip 0 owns channels 0-2, chip 1 owns 3-5. The send is written on
    // VOICE 2 of chip 1 — it must land on chip 1's strip, not chip 0's.
    cells[0 * W + 5] = .{ .fx = fxm.SD_SEND_FX[2], .fxparam = fxm.sendParam(.sd, .chorus, 55) };

    const Cap = struct {
        var n: usize = 0;
        fn w(ctx: *anyopaque, addr: u8, val: u8) void {
            _ = ctx;
            _ = addr;
            _ = val;
            n += 1;
        }
    };
    Cap.n = 0;
    var a = swhy.HybridSid{ .pool = &insts, .write_fn = Cap.w };
    var b = swhy.HybridSid{ .pool = &insts, .write_fn = Cap.w };
    var auto = fxm.Auto{};
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(m, 48000);
    p.playing.store(true, .release);
    p.sids[0] = &a;
    p.sids[1] = &b;
    p.sid_mask = 0b111111;
    p.sid_voice_chan[0] = .{ 0, 1, 2 };
    p.sid_voice_chan[1] = .{ 3, 4, 5 };
    p.wireAuto(&auto);

    p.processTick();
    p.sidTick();
    try std.testing.expectEqual(@as(u8, fxm.AUTO_NONE), auto.chip[0][2]);
    try std.testing.expectEqual(@as(u8, 55), auto.chip[1][2]);
    // the SW side never saw a byte: $18-$1B are its DEAD aliases, and
    // the decoder forks them off before the hybrid driver runs
    try std.testing.expectEqual(@as(u8, 0), b.chip.flshift);
}

test "note frequencies" {
    // C-5 (internal 61) at c5speed 8363 must be exactly 8363 Hz
    try std.testing.expectEqual(@as(i32, 8363), frequencyFromNote(61, 8363));
    // one octave up doubles
    try std.testing.expectEqual(@as(i32, 16726), frequencyFromNote(73, 8363));
    // A-5 (internal 70) ~ 14063 Hz for 8363 (IT reference table value 14062-14064)
    const a5 = frequencyFromNote(70, 8363);
    try std.testing.expect(a5 >= 14060 and a5 <= 14066);
}

// s155 (C6) THE NOTE LADDER IS IMPULSE TRACKER'S, NOT PROTRACKER'S, AND
// THE TEST ABOVE NEVER SAID WHICH. Of its three assertions two are
// blind by construction — C-5 is `c5speed` under either law and an
// octave doubles under either — so ONE row carried the whole ladder,
// A-5's ±3 Hz window, and it carried it by accident at one c5speed.
// It does reject a wholesale swap (it fails under the other law), but
// eleven of the twelve semitones had no assertion at all and nothing
// in the tree named the ladder we play or the one we refuse.
//
// THE TWO LAWS. Impulse Tracker's linear mode is a FREQUENCY domain:
// `ITTECH.TXT`'s LinearSlideUpTable is `2^(Val/192)` in 16.16 and the
// note ladder rides it, which is what `frequencyFromNote` computes and
// what schismtracker computes (`player/effects.c`, the same table, the
// same `(note % 12) * 16` index and the same `note / 12` shift).
// ModPlug/OpenMPT files instead carry PROTRACKER PERIODS — the twelve
// Amiga periods `1712 1616 1524 ... 907`, with
// `frequency = c5speed * 1712 / period` — a ladder whose semitones are
// out by up to 4.0 cents (E through A) and by 1.4 at D.
//
// THE ORACLE BRANCHES ON THE STAMP AND WE DO NOT (SETTLED, DUET PLAYS
// IMPULSE TRACKER'S LAW). Measured at s155 by flipping ONLY the two
// stamp bytes of one authored file: `cwtv` 0100 / 0211 / 0214 render
// BIT-FOR-BIT in step with us (0.00 samples of drift over 9 s), and
// `cwtv` 0217 / 0888 drift 38.75 samples a second — 1.397 cents, the
// D row of the ProTracker table to 0.013 cents. So openmpt AGREES with
// this test about what Impulse Tracker does; it plays the other ladder
// only for a file ModPlug or OpenMPT wrote. `local/trance/infinite
// tunnel.it` (OpenMPT 1.17.02.53) is such a file, its sub bass holds
// one D-5 for six minutes, and the accumulated phase is the whole of
// that file's −0.271 worst window (CORRECTIONS C6, F122–F126).
//
// The c5speed is the drone's own 31000, so the numbers below are that
// file's numbers.
test "s155: the note ladder is IT's 2^(n/12), never ProTracker's period table" {
    const c5: u32 = 31000; // local/trance/infinite tunnel.it, sample 29
    // ModPlug's ladder at the same c5speed: c5speed * 1712 / period.
    const pt_period = [12]u32{ 1712, 1616, 1524, 1440, 1356, 1280, 1208, 1140, 1076, 1016, 960, 907 };
    for (0..12) |k| {
        const note: u8 = @intCast(61 + k); // C-5 .. B-5
        const ours = frequencyFromNote(note, c5);
        // IT's law, in f64: within 2 Hz (0.1 cents) — the table is
        // generated by truncation, which costs up to 1.43 Hz here.
        const it_law = @as(f64, @floatFromInt(c5)) *
            std.math.exp2(@as(f64, @floatFromInt(k)) / 12.0);
        try std.testing.expect(@abs(@as(f64, @floatFromInt(ours)) - it_law) <= 2.0);
        // ModPlug's law, and every semitone but the anchor must MISS it.
        const pt: i32 = @intCast(@as(u64, c5) * 1712 / pt_period[k]);
        if (k == 0) {
            try std.testing.expectEqual(pt, ours); // C-5 is c5speed either way
        } else {
            try std.testing.expect(ours != pt);
        }
    }
    // The drone's own note, spelled out: D-5 is 34796 Hz, not 34824.
    try std.testing.expectEqual(@as(i32, 34796), frequencyFromNote(63, c5));
    // and the ladder is a pure shift across octaves
    try std.testing.expectEqual(@as(i32, 15500), frequencyFromNote(49, c5));
    try std.testing.expectEqual(@as(i32, 62000), frequencyFromNote(73, c5));
    try std.testing.expectEqual(@as(i32, 124000), frequencyFromNote(85, c5));
}

// s147 (T4) THE TICK TRUNCATES, AND NOTHING USED TO PIN IT. For 147
// sessions `nextTickSamples` carried the remainder — `num = rate*5 +
// tick_frac`, `tick_frac = num % den` — so our average tick was the
// exact real-valued `2.5*rate/tempo` while openmpt and schismtracker
// both floor per tick. The disagreement is 0.12% at BPM 176, which read
// as a 60 ms drift over 45 s against the oracle and put a false ceiling
// on `1_channel_moog`'s correlation for five sessions. The whole 938
// tests passed with EITHER law (CORRECTIONS F12) — the arithmetic was
// unpinned. This is the pin, and it is the ARITHMETIC's half: the
// corpus's half is tests/corpus/inst/tick-residue.it, authored at a
// tempo whose tick does NOT divide (mkit.py's standard 125 at 48 kHz is
// 960 samples exactly, which is precisely why the synthetic corpus was
// blind to this by construction).
//
// The assertion that a carry cannot pass: the length is the same on
// EVERY tick. A carry returns `floor` on the first call and `floor + 1`
// as soon as the residue crosses the denominator — at BPM 176 that is
// the second call.
test "s147: a tick is floor(2.5*rate/tempo) on every tick, never a carry" {
    const gpa = std.testing.allocator;
    const m = try itf.Module.createSeeded(gpa, "tick");
    defer m.deinit();
    const p = try gpa.create(Player);
    defer gpa.destroy(p);

    // rate, tempo, the expected whole tick — residues above .5, below
    // .5, exactly .5, and exact. 48 kHz is the render rate; 44.1 kHz
    // rides along because the law is the arithmetic's, not the device's.
    const cases = [_]struct { rate: u32, tempo: u32, want: u32 }{
        .{ .rate = 48000, .tempo = 176, .want = 681 }, // .818 — 1_channel_moog
        .{ .rate = 48000, .tempo = 145, .want = 827 }, // .586 — eight leads
        .{ .rate = 48000, .tempo = 135, .want = 888 }, // .889
        .{ .rate = 48000, .tempo = 110, .want = 1090 }, // .909
        .{ .rate = 48000, .tempo = 140, .want = 857 }, // .143 — below half
        .{ .rate = 48000, .tempo = 132, .want = 909 }, // .090 — below half
        .{ .rate = 48000, .tempo = 128, .want = 937 }, // .500 — beyond_the_network's T80
        .{ .rate = 48000, .tempo = 125, .want = 960 }, // exact — mkit's own
        .{ .rate = 44100, .tempo = 176, .want = 626 }, // .420
        .{ .rate = 44100, .tempo = 125, .want = 882 }, // exact
    };
    for (cases) |c| {
        p.init(m, c.rate);
        p.tempo = c.tempo;
        // the floor the two reference players compute, restated here so
        // a changed formula has to disagree with arithmetic, not with
        // itself
        const floored: u32 = @intCast((@as(u64, c.rate) * 5) / (@as(u64, c.tempo) * 2));
        try std.testing.expectEqual(c.want, floored);
        // ... on every tick of a bar and a half, not just the first
        var i: usize = 0;
        while (i < 100) : (i += 1) {
            try std.testing.expectEqual(c.want, p.nextTickSamples());
        }
    }

    // ... and the guard on the same expression: a rate so low the
    // divide underflows still hands the mixer a whole sample, so the
    // render loop can never spin on a zero-length tick. (No device runs
    // at 50 Hz; the branch exists so nothing has to prove it cannot.)
    p.init(m, 50);
    p.tempo = 255;
    try std.testing.expectEqual(@as(u32, 1), p.nextTickSamples());
}

// s147, T5 — IT SURROUND, the pan value that is not a pan POSITION.
// ITTECH's channel-pan byte: "0 (absolute left) to 64 (absolute right).
// 32 = central pan, 100 = Surround sound"; IT.TXT adds the effect (S91,
// "Set surround sound!") and the reset rule ("issuing either Xxx or S8x
// will cause the surround sound to be reset"). It mixes DEAD CENTRE
// with one side inverted, which is why the corpus's own half of this
// pin (tests/corpus/inst/surround.it) is read as a MONO SUM: get the
// flip wrong and the fold-down stops cancelling. This half pins the
// arithmetic and the flag's whole life, which no render can localize.
test "s147: surround is a centred voice with an inverted right, and every pan command ends it" {
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 16;
    var samples = [1]itf.Sample{.{ .length = 16, .data = &smp_data }};
    var insts = [1]itf.Instrument{.{}};
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    mod.chan_pan[0] = 100; // channel 1 is surround from the header
    mod.chan_pan[1] = 32; // channel 2 is the centred control

    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);

    // THE HEADER'S 100 arms the flag and leaves the pan CENTRED: no pan
    // position describes surround, so the position must stay neutral
    // for every command that later reads or slides it.
    try std.testing.expect(p.channels[0].surround);
    try std.testing.expectEqual(@as(i32, 32), p.channels[0].pan);
    try std.testing.expect(!p.channels[1].surround);

    // THE MIX. Both channels play the same note at the same volume; the
    // surround voice must match the centred one in MAGNITUDE on both
    // sides and differ only in the right side's SIGN. openmpt is the
    // oracle for which side flips: it keeps L and negates R (measured
    // sample-exact against the same channel forced to pan 32).
    p.noteOn(&p.channels[0], 61, 1);
    p.noteOn(&p.channels[1], 61, 1);
    p.updateVoices();
    const sur = &p.channels[0].v;
    const mid = &p.channels[1].v;
    try std.testing.expect(mid.tgt_l > 0.0);
    try std.testing.expectEqual(mid.tgt_l, mid.tgt_r); // the control is centred
    try std.testing.expectEqual(mid.tgt_l, sur.tgt_l); // same left, exactly
    try std.testing.expectEqual(-mid.tgt_r, sur.tgt_r); // right inverted
    try std.testing.expectEqual(@as(f32, 0.0), sur.tgt_l + sur.tgt_r); // folds down to silence

    // S91 ARMS IT on a channel the header left alone, and centres the
    // pan the way both reference players do.
    p.channels[1].pan = 10;
    p.doSpecial(&p.channels[1], 0x91, true);
    try std.testing.expect(p.channels[1].surround);
    try std.testing.expectEqual(@as(i32, 32), p.channels[1].pan);
    // ... and S90 disarms it without moving the pan back
    p.doSpecial(&p.channels[1], 0x90, true);
    try std.testing.expect(!p.channels[1].surround);
    try std.testing.expectEqual(@as(i32, 32), p.channels[1].pan);

    // EVERY COMMAND THAT SETS A PAN ENDS IT. Xxx and S8x are IT.TXT's
    // own rule; the volume column's pan and Pxx are the same verb in
    // other spellings and both references clear the flag there too.
    const ch = &p.channels[0];

    ch.surround = true;
    ch.cell = .{ .fx = Player.fxIdx('X'), .fxparam = 0x80 };
    p.handleEffect(ch, true);
    try std.testing.expect(!ch.surround); // Xxx
    try std.testing.expectEqual(@as(i32, 32), ch.pan);

    ch.surround = true;
    p.doSpecial(ch, 0x88, true);
    try std.testing.expect(!ch.surround); // S8x

    ch.surround = true;
    ch.cell = .{ .volcmd = .pan, .volparam = 20 };
    p.handleVolCol(ch, true);
    try std.testing.expect(!ch.surround); // the volume column's pan
    try std.testing.expectEqual(@as(i32, 20), ch.pan);

    ch.surround = true;
    ch.mem_pan_slide = 0;
    p.panSlide(ch, 0x10, false);
    try std.testing.expect(!ch.surround); // Pxx

    // A RELOAD of the channel setup re-reads the byte, so a UI edit that
    // takes a channel out of surround reaches the live transport.
    mod.chan_pan[0] = 32;
    p.loadChannelSetup();
    try std.testing.expect(!p.channels[0].surround);
    mod.chan_pan[0] = 100 | 128; // surround AND muted: both bits land
    p.loadChannelSetup();
    try std.testing.expect(p.channels[0].surround);
    try std.testing.expect(p.channels[0].muted);
    try std.testing.expectEqual(@as(i32, 32), p.channels[0].pan);
}

// s147, XXV.i — THE DEFAULT PAN IS THE NOTE'S, NOT THE CHANNEL'S.
// ITTECH gives the sample's DfP as "Default Pan. Bits 0->6 = Pan
// value, Bit 7 ON to USE (opposite of inst)" and says nothing about
// how long it lasts. MEASURED on openmpt (the XXV.i DC probe,
// internal_docs/BATTERY.md § THE DEFAULT PAN BORROWS): it lasts for
// that NOTE. The channel's own pan — the header's, or whatever Xxx /
// S8x / S91 / Pxy / the volume column last set — is parked and comes
// back at the next new note, SURROUND INCLUDED; schism carries the
// same rule under the quirk it names IT_DO_NOT_OVERRIDE_CHANNEL_PAN.
// The corpus's half of this pin is tests/corpus/inst/dpan-restore.it
// (+1.000 with the restore, +0.594 without); this half pins the
// borrow's whole life, which no render can localize.
test "s147: a default pan borrows the channel's pan and the next note gives it back" {
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 16;
    // 1 = no default pan, 2 = DfP hard RIGHT (bit 7 SET = use)
    var samples = [2]itf.Sample{
        .{ .length = 16, .data = &smp_data },
        .{ .length = 16, .data = &smp_data, .default_pan = 128 | 64 },
    };
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = false, .stereo = true }, // SAMPLE MODE
        .samples = &samples,
        .instruments = &.{},
    };
    mod.chan_pan[0] = 100; // channel 1 is surround from the header
    mod.chan_pan[1] = 48; // channel 2 sits right of centre

    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const sur = &p.channels[0];
    const ch = &p.channels[1];

    // THE SURROUND FACE. A default-panned sample pans ITS note and
    // parks the flag; the next plain note gets the flag back.
    p.noteOn(sur, 61, 2);
    try std.testing.expect(!sur.surround);
    try std.testing.expectEqual(@as(i32, 64), sur.pan);
    try std.testing.expect(sur.saved_pan != null);
    p.noteOn(sur, 61, 1);
    try std.testing.expect(sur.surround);
    try std.testing.expectEqual(@as(i32, 32), sur.pan);
    try std.testing.expect(sur.saved_pan == null);

    // THE PAN FACE, which no mono correlation can see (CORRECTIONS
    // F44). TWO default-panned notes in a row still give back the
    // ORIGINAL pan, not the one the note before borrowed.
    try std.testing.expectEqual(@as(i32, 48), ch.pan);
    p.noteOn(ch, 61, 2);
    try std.testing.expectEqual(@as(i32, 64), ch.pan);
    p.noteOn(ch, 61, 2);
    try std.testing.expectEqual(@as(i32, 64), ch.pan);
    p.noteOn(ch, 61, 1);
    try std.testing.expectEqual(@as(i32, 48), ch.pan);

    // A TONE PORTA IS STILL A NOTE. Both references restore before the
    // glide's own exit, so a borrowed pan comes back there too.
    p.noteOn(ch, 61, 2);
    try std.testing.expectEqual(@as(i32, 64), ch.pan);
    ch.toneporta = true;
    p.noteOn(ch, 63, 2);
    ch.toneporta = false;
    try std.testing.expectEqual(@as(i32, 48), ch.pan);

    // EVERY COMMAND THAT SETS A PAN TAKES IT FOR THE CHANNEL — the
    // borrowed pan is FORGOTTEN, never handed back. Five spellings,
    // the same five that end surround.
    const Case = struct { name: []const u8, want: i32 };
    for ([_]Case{
        .{ .name = "X", .want = 32 },
        .{ .name = "S8", .want = 34 }, // S88 = (8*64+7)/15, not 32
        .{ .name = "vol", .want = 20 },
        .{ .name = "P", .want = 60 },
        .{ .name = "S91", .want = 32 },
    }) |c| {
        ch.pan = 48;
        ch.surround = false;
        ch.saved_pan = null;
        p.noteOn(ch, 61, 2); // borrow: pan 64, saved 48
        try std.testing.expectEqual(@as(i32, 64), ch.pan);
        if (std.mem.eql(u8, c.name, "X")) {
            ch.cell = .{ .fx = Player.fxIdx('X'), .fxparam = 0x80 };
            p.handleEffect(ch, true);
        } else if (std.mem.eql(u8, c.name, "S8")) {
            p.doSpecial(ch, 0x88, true);
        } else if (std.mem.eql(u8, c.name, "vol")) {
            ch.cell = .{ .volcmd = .pan, .volparam = 20 };
            p.handleVolCol(ch, true);
        } else if (std.mem.eql(u8, c.name, "P")) {
            ch.cell = .{};
            ch.mem_pan_slide = 0;
            p.panSlide(ch, 0x40, false); // slide RIGHT from 64 -> clamps
            ch.pan = 60; // the slide's landing place is not the point
        } else {
            p.doSpecial(ch, 0x91, true);
        }
        try std.testing.expect(ch.saved_pan == null);
        ch.cell = .{};
        p.noteOn(ch, 61, 1); // a plain note must NOT bring 48 back
        try std.testing.expectEqual(c.want, ch.pan);
        if (std.mem.eql(u8, c.name, "S91")) try std.testing.expect(ch.surround);
    }

    // THE INSTRUMENT ROAD is the same law with the bit inverted (an
    // instrument's DfP uses bit 7 CLEAR), and it runs BEFORE the
    // sample's, which still wins when both are set (dpan-priority.it).
    var insts = [2]itf.Instrument{ .{ .default_pan = 0x80 }, .{ .default_pan = 0 } };
    for (&insts, 0..) |*ip, k| for (&ip.note_map, 0..) |*e, n| {
        e.* = .{ .note = @intCast(n), .sample = if (k == 0) 1 else 1 };
    };
    mod.flags.instruments = true;
    mod.instruments = &insts;
    p.init(&mod, 48000);
    const isur = &p.channels[0];
    try std.testing.expect(isur.surround);
    p.noteOn(isur, 61, 2); // instrument 2: DfP 0 with bit 7 CLEAR = hard left
    try std.testing.expect(!isur.surround);
    try std.testing.expectEqual(@as(i32, 0), isur.pan);
    p.noteOn(isur, 61, 1); // instrument 1: bit 7 SET = no default pan
    try std.testing.expect(isur.surround);
    try std.testing.expectEqual(@as(i32, 32), isur.pan);
}

// s147, T7 — S9E / S9F PLAY BACKWARD, the sample's DIRECTION.
// ModPlug's two S9x extensions; neither ITTECH.TXT nor IT.TXT has
// them, and DUET ignored both until this session. The corpus's half of
// the pin (tests/corpus/inst/play-backward.it) proves the SOUND
// against openmpt; this half pins the mechanism — the seek target, the
// three loop kinds' backward ends, and the three roads that clear the
// flag — which no correlation can localize.
//
// Every number here was measured on openmpt 0.8.9 with ramp probes: a
// linear-ramp sample decodes each rendered frame straight back into a
// sample position, so one render reads off a whole trajectory.
test "s147: S9F plays backward — the seek, the three loop ends, and what clears it" {
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 4000;
    var samples = [_]itf.Sample{
        .{ .length = 4000, .data = &smp_data }, // 1: no loop
        .{ // 2: a plain forward loop over the middle
            .length = 4000,
            .data = &smp_data,
            .flags = .{ .loop = true },
            .loop_begin = 1000,
            .loop_end = 2000,
        },
        .{ // 3: the same window, ping-pong
            .length = 4000,
            .data = &smp_data,
            .flags = .{ .loop = true, .pingpong = true },
            .loop_begin = 1000,
            .loop_end = 2000,
        },
        .{ // 4: a SUSTAIN loop over a different window, plus a normal one
            .length = 4000,
            .data = &smp_data,
            .flags = .{ .loop = true, .sustain = true },
            .loop_begin = 0,
            .loop_end = 4000,
            .sus_begin = 1000,
            .sus_end = 2000,
        },
    };
    var insts = [4]itf.Instrument{ .{}, .{}, .{}, .{} };
    for (&insts, 1..) |*ins, n| {
        for (&ins.note_map, 0..) |*e, k| e.* = .{ .note = @intCast(k), .sample = @intCast(n) };
    }
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const one: u64 = 1 << 32; // one whole frame in 32.32

    // ---- THE SEEK. A voice still at 0 with a NOTE on the row jumps to
    // the end of the window it is about to run in: the sample's last
    // frame when nothing loops, the ACTIVE LOOP's end when something
    // does — the loop's, never the sample's, which is what separates
    // this from schism's `length - 1` reading of the same rule.
    const ch = &p.channels[0];
    ch.cell = .{ .note = 61, .ins = 1, .fx = Player.fxIdx('S'), .fxparam = 0x9F };
    p.noteOn(ch, 61, 1);
    try std.testing.expectEqual(@as(u64, 0), ch.v.pos);
    p.handleEffect(ch, true);
    try std.testing.expect(ch.v.reverse);
    try std.testing.expectEqual(@as(u64, 3999) << 32, ch.v.pos); // length - 1

    ch.cell.ins = 2;
    p.noteOn(ch, 61, 2);
    p.handleEffect(ch, true);
    try std.testing.expect(ch.v.reverse);
    try std.testing.expectEqual(@as(u64, 2000) << 32, ch.v.pos); // the LOOP's end

    ch.cell.ins = 4;
    p.noteOn(ch, 61, 4);
    p.handleEffect(ch, true);
    try std.testing.expectEqual(@as(u64, 2000) << 32, ch.v.pos); // the SUSTAIN's

    // ---- NO SEEK once it is under way. S9F on a later row (no note in
    // the cell) turns the voice round where it stands, which is how a
    // module sweeps a held note backwards mid-phrase.
    ch.cell = .{ .note = 61, .ins = 1 };
    p.noteOn(ch, 61, 1);
    ch.v.pos = 1234 << 32;
    ch.cell = .{ .fx = Player.fxIdx('S'), .fxparam = 0x9F };
    p.handleEffect(ch, true);
    try std.testing.expect(ch.v.reverse);
    try std.testing.expectEqual(@as(u64, 1234) << 32, ch.v.pos);

    // ---- S9E puts it forward again, also in place.
    ch.cell = .{ .fx = Player.fxIdx('S'), .fxparam = 0x9E };
    p.handleEffect(ch, true);
    try std.testing.expect(!ch.v.reverse);
    try std.testing.expectEqual(@as(u64, 1234) << 32, ch.v.pos);

    // ---- A NEW NOTE resets the direction. (noteOn rebuilds the Voice,
    // so this is structural — the assert is here because the LAW is
    // openmpt's, not the struct's.)
    ch.v.reverse = true;
    ch.cell = .{ .note = 61, .ins = 1 };
    p.noteOn(ch, 61, 1);
    try std.testing.expect(!ch.v.reverse);

    // ---- THE THREE BACKWARD ENDS, straight through `advance`.
    // (a) NO LOOP: off the start is the END of the voice. openmpt goes
    // silent and stays silent — it does not bounce and it does not wrap.
    var v = Voice{ .active = true, .smp = &samples[0], .pos = 2 << 32, .reverse = true };
    try std.testing.expect(Player.advance(&v, one));
    try std.testing.expect(Player.advance(&v, one));
    try std.testing.expectEqual(@as(u64, 0), v.pos);
    try std.testing.expect(!Player.advance(&v, one));
    try std.testing.expect(!v.active);

    // (b) A PLAIN LOOP wraps the other way round: off loop_begin, back
    // to loop_end, still backward. The forward wrap is this mirrored.
    v = Voice{ .active = true, .smp = &samples[1], .pos = 1001 << 32, .reverse = true };
    try std.testing.expect(Player.advance(&v, one));
    try std.testing.expectEqual(@as(u64, 1000) << 32, v.pos);
    try std.testing.expect(Player.advance(&v, one));
    try std.testing.expectEqual(@as(u64, 1999) << 32, v.pos);
    try std.testing.expect(v.reverse); // and it STAYS backward

    // (c) A PING-PONG loop reflects instead — the turn it always had.
    v = Voice{ .active = true, .smp = &samples[2], .pos = 1001 << 32, .reverse = true };
    try std.testing.expect(Player.advance(&v, one));
    try std.testing.expect(Player.advance(&v, one));
    try std.testing.expect(!v.reverse);
    try std.testing.expect(v.pos >= 1000 << 32 and v.pos < 1002 << 32);

    // ---- A RELEASED SUSTAIN LOOP clears the direction, and a key-off
    // with no sustain loop does NOT. The probe pair that says so
    // renders byte-identical on the second case, so the asymmetry is
    // the measurement, not a reading.
    v = Voice{ .active = true, .smp = &samples[3], .reverse = true };
    p.voiceKeyOff(&v);
    try std.testing.expect(!v.reverse);

    v = Voice{ .active = true, .smp = &samples[1], .reverse = true };
    p.voiceKeyOff(&v);
    try std.testing.expect(v.reverse);

    // ---- AND NOTHING ELSE IN S9x MOVED. S98/S99 reverb and S9A-S9D
    // are still unimplemented; they must stay no-ops rather than fall
    // into a neighbour's case.
    ch.v.reverse = false;
    for ([_]u8{ 0x92, 0x93, 0x98, 0x99, 0x9A, 0x9B, 0x9C, 0x9D }) |param| {
        p.doSpecial(ch, param, true);
        try std.testing.expect(!ch.v.reverse);
        try std.testing.expect(!ch.surround);
    }
}

// s148, XXVI.b — AN EMPTY MAP SLOT EATS THE WHOLE CELL.
//
// The severest class of defect the conformance suite can name is a
// LEN-DIFF: not a wrong note but a render whose LENGTH disagrees with
// the oracle's, which means we are not playing the file. openmpt's
// `NoMapEffects.it` was one — 0.5 s against 9.4 s — because its row 0
// is a bare instrument number whose note map holds no sample, beside a
// `B00`. We honoured the jump, went back to order 0, and the loop
// detector ended the song after ONE of the twenty rows.
//
// ITTECH.TXT does not carry the rule. All it says of the
// Note-Sample/Keyboard Table is "sample ranges from 1-99, 0=no sample"
// (:159, :231), and IT.TXT is silent. schismtracker — the read-only
// tiebreaker — implements it beside the comment "probably the single
// biggest WTF replayer bug in Impulse Tracker": in INSTRUMENT MODE, a
// cell with an instrument number whose slot for the cell's note (or,
// with no note in the cell, for the channel's LAST NOTE) is empty is
// dropped ENTIRELY, "including potentially present global effects".
// The note is remembered, so the bare instrument numbers on the rows
// after it keep landing in the same hole.
test "s148 an empty map slot eats the whole cell" {
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 64;
    var samples = [_]itf.Sample{.{ .length = 64, .data = &smp_data }};
    // I01 maps everything; I02 maps NOTHING but is an instrument
    // somebody wrote (a fadeout makes it non-blank, which is DUET's
    // twin of schism's `instruments[instr] != NULL` under THE SLOT
    // LAW); I03 maps C-5 (61) alone, which is what proves the guard
    // asks about ONE slot and not about the instrument as a whole; I04
    // is left BORN BLANK, the slot nobody has filled in yet.
    var insts = [4]itf.Instrument{
        itf.blankInstrument(), itf.blankInstrument(),
        itf.blankInstrument(), itf.blankInstrument(),
    };
    for (&insts[0].note_map, 0..) |*e, k| e.* = .{ .note = @intCast(k), .sample = 1 };
    insts[1].fadeout = 256;
    insts[2].note_map[60] = .{ .note = 60, .sample = 1 };
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const B = Player.fxIdx('B'); // position jump — what NoMapEffects drops

    // ---- THE INITIAL MEMORY IS C-0, NOT SILENCE. A fresh channel
    // remembers note 1, which is why row 0 of a song can fall in the
    // hole at all (openmpt's InitialNoteMemory.it states the rule;
    // schism seeds a voice `note = new_note = 1`).
    try std.testing.expectEqual(@as(u8, 1), p.channels[0].last_note);

    // ---- A BARE INSTRUMENT NUMBER, NO NOTE, AND A JUMP. Instrument 2
    // maps nothing, so the cell dies and the jump never happens. This
    // is NoMapEffects.it row 0, and honouring that jump was the whole
    // of the LEN-DIFF.
    p.channels[0].cell = .{ .ins = 2, .fx = B, .fxparam = 0x00 };
    p.processRowEffects(false);
    try std.testing.expect(p.pending_jump == null);
    try std.testing.expectEqual(@as(u8, 0), p.channels[0].cell.fx); // and the
    try std.testing.expectEqual(@as(u8, 0), p.channels[0].cell.fxparam); // columns die with it
    try std.testing.expectEqual(@as(u8, 2), p.channels[0].pending_smp); // the ins IS kept

    // ---- THE NOTE IS REMEMBERED. A note in the cell is what the guard
    // asks about, and it stays the channel's memory afterwards — the
    // reason the rows after NoMapEffects' first one keep falling in.
    p.channels[0].cell = .{ .note = 72, .ins = 2, .fx = B, .fxparam = 0x05 };
    p.processRowEffects(false);
    try std.testing.expect(p.pending_jump == null);
    try std.testing.expectEqual(@as(u8, 72), p.channels[0].last_note);

    // ---- A CUT, AN OFF OR A FADE IS NOT A NOTE. The note column wins
    // whatever is in it, so these cells survive the guard even though
    // the remembered note would have sunk them (NoMapEffects rows 09
    // and 0A are exactly this pair, and their arpeggio is meant to run).
    for ([_]u8{ itf.NOTE_OFF, itf.NOTE_CUT, itf.NOTE_FADE }) |control| {
        p.channels[0].cell = .{ .note = control, .ins = 2, .fx = B, .fxparam = 0x07 };
        p.processRowEffects(false);
        try std.testing.expectEqual(@as(?u8, 0x07), p.pending_jump);
    }

    // ---- ONE SLOT, NOT THE INSTRUMENT. I03 maps C-5 and nothing else:
    // the cell lives on that note and dies one semitone up.
    p.channels[0].cell = .{ .note = 61, .ins = 3, .fx = B, .fxparam = 0x09 };
    p.processRowEffects(false);
    try std.testing.expectEqual(@as(?u8, 0x09), p.pending_jump);
    try std.testing.expect(p.channels[0].v.active); // and the note played

    p.channels[0].cell = .{ .note = 62, .ins = 3, .fx = B, .fxparam = 0x0A };
    p.processRowEffects(false);
    try std.testing.expect(p.pending_jump == null);

    // ---- A FULLY MAPPED INSTRUMENT IS UNTOUCHED, which is every cell
    // in every module that never met this rule.
    p.channels[0].cell = .{ .note = 62, .ins = 1, .fx = B, .fxparam = 0x0B };
    p.processRowEffects(false);
    try std.testing.expectEqual(@as(?u8, 0x0B), p.pending_jump);

    // ---- A SLOT NOBODY FILLED IN IS NOT AN INSTRUMENT. I04 is born
    // blank, so its map is empty everywhere — and the cell lives, or
    // an instrument number typed ahead of its instrument would eat the
    // effect column of the row it is typed on.
    try std.testing.expect(insts[3].isBlank());
    p.channels[0].cell = .{ .note = 61, .ins = 4, .fx = B, .fxparam = 0x0C };
    p.processRowEffects(false);
    try std.testing.expectEqual(@as(?u8, 0x0C), p.pending_jump);

    // ---- SAMPLE MODE NEVER SEES THE RULE: with no instruments there
    // is no note map to be empty, and the `ins` column addresses a
    // SAMPLE. (schism's guard is inside `if (SONG_INSTRUMENTMODE)`.)
    mod.flags.instruments = false;
    p.channels[0].cell = .{ .ins = 2, .fx = B, .fxparam = 0x0D };
    p.processRowEffects(false);
    try std.testing.expectEqual(@as(?u8, 0x0D), p.pending_jump);
}

// s147, XXV.f — Yxy PANBRELLO and its S5x waveform selector.
// NATIVE IT, not a ModPlug extension: IT.TXT names it ("Panbrello with
// speed x, depth y" — Jeffrey Lim coined the word "late one night after
// a friend suggested that there should be a random pan position
// command") and ITTECH.TXT gives the two implementation facts, "a table
// 4 times larger (hence 4 times slower) than vibrato or tremelo" and
// "if the waveform is set to random, then the 'speed' part of the
// command is interpreted as a delay". Everything BETWEEN those two
// sentences was measured on openmpt 0.8.9 with the DC probe
// (internal_docs/BATTERY.md § THE DC PROBE, § Yxy PANBRELLO), because a
// constant sample makes L and R read the pan gains back directly.
//
// The corpus's half of the pin is tests/corpus/inst/panbrello.it, and
// it is judged by STEREO THIRDS (tools/wav_lr.py): the mono-downmix
// correlation every other row in tools/it-ab.sh uses is very nearly
// blind to where a signal is panned, so a correlation row would pass
// whether or not this code ran. This half pins the arithmetic, the
// hold and the memory, which no render can localize.
test "s147: panbrello oscillates the pan, holds its last value, and keeps its own memory" {
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 64;
    var samples = [1]itf.Sample{.{ .length = 64, .data = &smp_data }};
    var insts = [1]itf.Instrument{.{}};
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];

    const Y = Player.fxIdx('Y');
    const tick = struct {
        fn run(pl: *Player, c: *Channel, param: u8) i32 {
            c.cell = .{ .fx = Y, .fxparam = param };
            pl.handleEffect(c, false);
            return c.pan_brello;
        }
    }.run;

    // ---- THE STEP IS `speed`, A QUARTER OF VIBRATO'S. ITTECH's "table
    // 4 times larger": the same 256-entry tables, walked one `speed`
    // per tick where doVibrato walks `speed * 4`, so Y8y takes 32 ticks
    // for a full cycle where H8y takes 8.
    ch.pan_pos = 0;
    _ = tick(p, ch, 0x8F);
    try std.testing.expectEqual(@as(u8, 8), ch.pan_pos);
    _ = tick(p, ch, 0x8F);
    try std.testing.expectEqual(@as(u8, 16), ch.pan_pos);

    // ---- READ THEN ADVANCE. The value a tick applies is the one AT
    // the position it arrives with, so a fresh Yxy applies entry 0 (the
    // sine's zero) on its own first tick and only then moves on.
    ch.pan_pos = 0;
    ch.pan_waveform = 0;
    try std.testing.expectEqual(@as(i32, 0), tick(p, ch, 0x8F));
    // entry 8 of the sine is 12; (12*15 + 2) / 8 = 22
    try std.testing.expectEqual(@as(i32, 22), tick(p, ch, 0x8F));

    // ---- THE DEPTH SCALE: (wave * depth + 2) / 8 on IT's 0..256 pan
    // scale, TRUNCATED TOWARDS ZERO. That truncation is the reason the
    // negative half of a waveform lands one unit shy of the positive —
    // measured at depth 8, where the scale is otherwise exactly 1 and a
    // render IS the table: the sine's -64 reads back as -63.
    ch.pan_pos = 64; // sine peak, +64
    try std.testing.expectEqual(@as(i32, 64), tick(p, ch, 0x18));
    ch.pan_pos = 192; // sine trough, -64
    try std.testing.expectEqual(@as(i32, -63), tick(p, ch, 0x18));
    ch.pan_pos = 64;
    try std.testing.expectEqual(@as(i32, 120), tick(p, ch, 0x1F)); // (64*15+2)/8
    ch.pan_pos = 192;
    try std.testing.expectEqual(@as(i32, -119), tick(p, ch, 0x1F)); // NOT -120

    // ---- THE WAVEFORMS, S5x. Two of the three are NOT the vibrato
    // tables this file carries: the ramp is one step ahead of theirs
    // from entry 1 on, and the square is UNIPOLAR — 64 then 0, never
    // -64 (tables.zig § THE PANBRELLO TABLES).
    p.doSpecial(ch, 0x51, true); // ramp down
    try std.testing.expectEqual(@as(u8, 1), ch.pan_waveform);
    ch.pan_pos = 0;
    try std.testing.expectEqual(@as(i32, 64), tick(p, ch, 0x18));
    ch.pan_pos = 1;
    try std.testing.expectEqual(@as(i32, 63), tick(p, ch, 0x18)); // 63, not 64
    ch.pan_pos = 255;
    try std.testing.expectEqual(@as(i32, -63), tick(p, ch, 0x18)); // the -64 entry

    p.doSpecial(ch, 0x52, true); // square
    ch.pan_pos = 127;
    try std.testing.expectEqual(@as(i32, 64), tick(p, ch, 0x18));
    ch.pan_pos = 128;
    try std.testing.expectEqual(@as(i32, 0), tick(p, ch, 0x18)); // 0, NOT -64

    // S54-S5F are IGNORED, not masked: openmpt keeps the waveform it
    // had, so S55 does NOT select the ramp the way `& 3` would.
    p.doSpecial(ch, 0x55, true);
    try std.testing.expectEqual(@as(u8, 2), ch.pan_waveform);
    p.doSpecial(ch, 0x5F, true);
    try std.testing.expectEqual(@as(u8, 2), ch.pan_waveform);
    p.doSpecial(ch, 0x50, true);
    try std.testing.expectEqual(@as(u8, 0), ch.pan_waveform);

    // ---- RANDOM IS A DELAY, which is ITTECH's own clause and the one
    // place the speed nibble stops being a speed. A value is drawn on
    // the first tick and every `speed` ticks after it; at speed 0 it is
    // drawn every tick. The value itself is stochastic and is NOT
    // pinned — only its range and the length of the hold are.
    p.doSpecial(ch, 0x53, true);
    ch.pan_rnd_count = 0;
    const first = tick(p, ch, 0x4F);
    try std.testing.expect(first >= -120 and first <= 118); // raw -64..63 at depth 15
    var held: usize = 1;
    while (held < 4) : (held += 1)
        try std.testing.expectEqual(first, tick(p, ch, 0x4F));
    // the fourth tick after the draw is where the next one lands; over
    // a long run the values must actually change (a stuck draw would
    // pass every assertion above)
    var seen_change = false;
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        if (tick(p, ch, 0x4F) != first) seen_change = true;
    }
    try std.testing.expect(seen_change);
    p.doSpecial(ch, 0x50, true); // back to the sine for the rest

    // ---- THE MEMORY is Yxy's OWN, one nibble at a time. ITTECH:486
    // warns that E/F/G share theirs; Y has no such neighbour — a
    // vibrato between two panbrellos changes neither, measured.
    ch.pan_pos = 64;
    _ = tick(p, ch, 0x1F);
    try std.testing.expectEqual(@as(u8, 1), ch.mem_pan_speed);
    try std.testing.expectEqual(@as(u8, 15), ch.mem_pan_depth);
    ch.cell = .{ .fx = Player.fxIdx('H'), .fxparam = 0x86 };
    p.handleEffect(ch, false);
    try std.testing.expectEqual(@as(u8, 1), ch.mem_pan_speed); // untouched
    try std.testing.expectEqual(@as(u8, 15), ch.mem_pan_depth);
    try std.testing.expectEqual(@as(u8, 8), ch.mem_vib_speed); // ... and vice versa
    ch.pan_pos = 64;
    try std.testing.expectEqual(@as(i32, 120), tick(p, ch, 0x00)); // Y00 = both remembered
    ch.pan_pos = 64;
    _ = tick(p, ch, 0x80); // Y80 = new speed, remembered depth
    try std.testing.expectEqual(@as(u8, 8), ch.mem_pan_speed);
    try std.testing.expectEqual(@as(u8, 15), ch.mem_pan_depth);

    // ---- THE HOLD. When Yxy stops appearing the LAST offset stays —
    // the pan is parked off-centre and the position freezes where it
    // stood. This is the clause that makes panbrello audible in files
    // that write it on one row in eight.
    ch.pan_pos = 64;
    _ = tick(p, ch, 0x8F);
    try std.testing.expectEqual(@as(i32, 120), ch.pan_brello);
    const frozen = ch.pan_pos;
    ch.cell = .{}; // a row with nothing on it
    p.handleEffect(ch, true);
    try std.testing.expectEqual(@as(i32, 120), ch.pan_brello);
    try std.testing.expectEqual(frozen, ch.pan_pos);
    // a key-off does not clear it either (measured: the two probes
    // render byte-identical data chunks)
    ch.cell = .{ .note = itf.NOTE_OFF };
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(i32, 120), ch.pan_brello);
    // ... nor does a pan SLIDE, which moves the base UNDER the offset
    ch.mem_pan_slide = 0;
    p.panSlide(ch, 0x10, false);
    try std.testing.expectEqual(@as(i32, 120), ch.pan_brello);

    // ---- WHAT DOES CLEAR IT: a NOTE, and any command that SETS a pan.
    ch.pan_brello = 120;
    ch.cell = .{ .fx = Player.fxIdx('X'), .fxparam = 0x80 };
    p.handleEffect(ch, true);
    try std.testing.expectEqual(@as(i32, 0), ch.pan_brello); // Xxx

    ch.pan_brello = 120;
    p.doSpecial(ch, 0x88, true);
    try std.testing.expectEqual(@as(i32, 0), ch.pan_brello); // S8x

    ch.pan_brello = 120;
    ch.cell = .{ .volcmd = .pan, .volparam = 20 };
    p.handleVolCol(ch, true);
    try std.testing.expectEqual(@as(i32, 0), ch.pan_brello); // the volume column's

    // a NOTE — including a TONE PORTAMENTO note, which never reaches
    // noteOn's re-seed, which is why the clear lives in triggerCell
    ch.pan_brello = 120;
    ch.pan_pos = 77;
    ch.cell = .{ .note = 61, .ins = 1, .fx = Player.fxIdx('G'), .fxparam = 0x08 };
    ch.toneporta = true;
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(i32, 0), ch.pan_brello);
    // ... and the POSITION and WAVEFORM survive that note untouched —
    // the one place panbrello parts company with vibrato and tremolo,
    // whose positions noteOn zeroes
    try std.testing.expectEqual(@as(u8, 77), ch.pan_pos);
    ch.toneporta = false;

    // ---- THE MIX: the offset rides IT's 0..256 scale on top of the
    // channel pan and CLAMPS there, never wraps. A centred voice with
    // +120 lands at 248/256; hard right with +120 parks at 256; hard
    // left with -119 parks at 0.
    ch.cell = .{};
    ch.surround = false;
    ch.pan = 32; // centre on our 0..64 scale = 128 on IT's
    ch.pan_brello = 120;
    p.noteOn(ch, 61, 1);
    p.updateVoices();
    try std.testing.expectEqual(@as(i32, 120), ch.v.pan_brello); // mirrored like pan
    const tot = ch.v.tgt_l + ch.v.tgt_r;
    try std.testing.expect(@abs(ch.v.tgt_r / tot - 248.0 / 256.0) < 1e-6);

    ch.pan = 64; // hard right
    ch.pan_brello = 120;
    p.updateVoices();
    try std.testing.expectEqual(@as(f32, 0.0), ch.v.tgt_l); // clamped at 256
    ch.pan = 0; // hard left
    ch.pan_brello = -119;
    p.updateVoices();
    try std.testing.expectEqual(@as(f32, 0.0), ch.v.tgt_r); // clamped at 0

    // ---- AND ZERO IS THE OLD PATH, EXACTLY. A song with no Yxy must
    // render bit-identically to one built before this code existed:
    // p*4/256 is p/64 in binary, so the two agree to the last bit.
    ch.pan = 20;
    ch.pan_brello = 0;
    p.updateVoices();
    const l0 = ch.v.tgt_l;
    const r0 = ch.v.tgt_r;
    try std.testing.expectEqual(l0 + r0, (l0 + r0)); // (no NaN from a zero total)
    try std.testing.expectEqual(@as(f32, 20.0 / 64.0), r0 / (l0 + r0));

    // ---- SURROUND EATS IT, and that is openmpt's behaviour too: the
    // offset is still COMPUTED (S90 later in the song reveals it
    // intact, measured), but a surround voice ignores pan entirely.
    ch.surround = true;
    ch.pan_brello = 120;
    p.updateVoices();
    try std.testing.expectEqual(-ch.v.tgt_r, ch.v.tgt_l); // still the fold-down
    try std.testing.expectEqual(@as(f32, 0.0), ch.v.tgt_l + ch.v.tgt_r);
}

test "s147: the volume column's vibrato wins the depth, and the two columns add up" {
    // VibratoDouble.it, measured (XXV.j). The module's channel 2 plays
    // a RECORDING of what channel 1 should sound like, so the file is
    // its own oracle: with this law our left channel tracks that baked
    // right channel to a median 2.5 cents (openmpt's own is 1.4),
    // against 60.4 cents without it.
    //
    // ITTECH.TXT gives the effect column's half verbatim --
    //     Hxy  if (x != 0) { speed = 4*x; }
    //          if (y != 0) { depth = y * 4; if (OldEffects) depth <<= 1; }
    // -- and :424 says the volume column's Hx shares that one memory
    // ("Vibrato uses the same 'memory' as Hxx/Uxx"). What it does not
    // say, and what the file measures, is the ORDER and the SUM: IT
    // evaluates the effect column first and the volume column second
    // (DoubleSlide.it's rule for the porta family, the same law one
    // family over), so a non-zero volume-column parameter WINS; and
    // the two are separate commands, so their swings ADD.
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 64;
    var samples = [1]itf.Sample{.{ .length = 64, .data = &smp_data }};
    var insts = [1]itf.Instrument{.{}};
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true, .linear_slides = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];
    const H = Player.fxIdx('H');

    // one TICK of a row, the way processRowEffects orders it: the
    // volume column first, then the effect column.
    const tick = struct {
        fn run(pl: *Player, c: *Channel, cell: itf.Cell) void {
            c.cell = cell;
            pl.handleVolCol(c, false);
            pl.handleEffect(c, false);
        }
    }.run;

    // ---- THE DEPTH. Each column alone latches its own parameter, on
    // ITTECH's scale: y*4 from the effect column, x*4 from the volume
    // column (IT.TXT:571 -- "Hx = vibrato with depth x").
    tick(p, ch, .{ .fx = H, .fxparam = 0x1F });
    try std.testing.expectEqual(@as(u8, 1), ch.mem_vib_speed);
    try std.testing.expectEqual(@as(u8, 60), ch.mem_vib_depth);
    tick(p, ch, .{ .volcmd = .vibrato, .volparam = 9 });
    try std.testing.expectEqual(@as(u8, 36), ch.mem_vib_depth);

    // ---- THE VOLUME COLUMN WINS when both sit on one row. This is
    // the whole of VibratoDouble.it's first four rows: h01 beside H1F
    // plays depth 4, not 60, and DUET played 60 until s147.
    tick(p, ch, .{ .volcmd = .vibrato, .volparam = 1, .fx = H, .fxparam = 0x1F });
    try std.testing.expectEqual(@as(u8, 4), ch.mem_vib_depth);
    try std.testing.expectEqual(@as(u8, 1), ch.mem_vib_speed); // ... but not the speed
    // and a ZERO volume-column parameter yields, because it means
    // "keep the memory", not "set 0" (IT.TXT:616)
    tick(p, ch, .{ .volcmd = .vibrato, .volparam = 0, .fx = H, .fxparam = 0x2A });
    try std.testing.expectEqual(@as(u8, 40), ch.mem_vib_depth);
    try std.testing.expectEqual(@as(u8, 2), ch.mem_vib_speed);

    // ---- THE POSITION ADVANCES TWICE, because doVibrato runs once
    // per command. One column steps speed*4; both step it twice, which
    // is why the oracle's render cycles in 32 ticks where the nominal
    // speed says 64.
    ch.vib_pos = 0;
    tick(p, ch, .{ .fx = H, .fxparam = 0x1F });
    try std.testing.expectEqual(@as(u8, 4), ch.vib_pos);
    ch.vib_pos = 0;
    tick(p, ch, .{ .volcmd = .vibrato, .volparam = 1, .fx = H, .fxparam = 0x1F });
    try std.testing.expectEqual(@as(u8, 8), ch.vib_pos);

    // ---- AND THEY ADD UP. Park the position on the sine's peak
    // (entry 64 = +64) and read the frequency updateVoices hands the
    // mixer: one command slides by depth units, both slide by twice
    // that, and 4 units of a 1/64-semitone vibrato is 12.5 cents --
    // which is what the baked reference channel plays.
    ch.v.active = true;
    ch.v.freq = 100000;
    ch.mem_vib_depth = 4;
    ch.vib_pos = 64;
    ch.cell = .{ .fx = H, .fxparam = 0x00 };
    p.updateVoices();
    const one = ch.v.out_freq;
    ch.v.freq = 100000;
    ch.vib_pos = 64;
    ch.cell = .{ .volcmd = .vibrato, .volparam = 0, .fx = H, .fxparam = 0x00 };
    p.updateVoices();
    const two = ch.v.out_freq;
    try std.testing.expect(one > 100000 and two > one);
    // linear slides are exponential, so twice the delta is the square
    // of the ratio: (one/f)^2 == two/f, to a rounding step
    const r1 = @as(f64, @floatFromInt(one)) / 100000.0;
    const r2 = @as(f64, @floatFromInt(two)) / 100000.0;
    try std.testing.expect(@abs(r1 * r1 - r2) < 1e-4);
    try std.testing.expect(@abs(1200.0 * @log2(r2) - 12.5) < 0.5); // cents

    // ---- ONE COLUMN ALONE IS NEVER DOUBLED: the volume column's own
    // vibrato swings exactly as far as the effect column's would.
    ch.v.freq = 100000;
    ch.vib_pos = 64;
    ch.cell = .{ .volcmd = .vibrato, .volparam = 1 };
    p.updateVoices();
    try std.testing.expectEqual(one, ch.v.out_freq);
}

test "s147/s160: a voice that ENDS zeroes its ramp, and a sounding one leaves a TAIL" {
    // FINDINGS F23, taken in XXV.k: a voice that ends zeroes its own
    // gains, so the next note never ramps out of a level nothing is
    // emitting (a SURROUND channel's right side ramped from a stale
    // positive value through zero, surround.it's blocks 5 and 7).
    //
    // s160 THE DECLICK replaced the other half. Until then a note that
    // displaced a SOUNDING one started from its gain ("ramp from the
    // old gain"); both reference players instead start every note from
    // ZERO and let the old sound ramp out underneath as a tail — a
    // crossfade, measured on a DC probe (the sum peaks at 6940 on a
    // 6144 DC while the old voice falls over 46 samples and the new one
    // rises over 17).
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 64;
    var samples = [1]itf.Sample{.{ .length = 64, .data = &smp_data }};
    var insts = [1]itf.Instrument{.{}};
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];

    // ---- A SOUNDING VOICE LEAVES A TAIL, and the new note rises from 0.
    p.noteOn(ch, 61, 1);
    ch.v.cur_l = 0.25;
    ch.v.cur_r = -0.25; // a surround voice's right side is negative
    p.noteOn(ch, 61, 1);
    try std.testing.expectEqual(@as(f32, 0), ch.v.cur_l);
    try std.testing.expectEqual(@as(f32, 0), ch.v.cur_r);
    try std.testing.expect(p.bg[0].active and p.bg[0].ramp_out);
    try std.testing.expectEqual(@as(f32, 0.25), p.bg[0].cur_l);
    try std.testing.expectEqual(@as(f32, -0.25), p.bg[0].cur_r);
    p.bg[0].silence();

    // ---- A CUT VOICE HANDS ON NOTHING. The cut is what the row
    // `^^^` does (handleNote's NOTE_CUT arm); the gains go with it.
    ch.v.cur_l = 0.25;
    ch.v.cur_r = -0.25;
    ch.cell = .{ .note = itf.NOTE_CUT };
    p.triggerCell(ch);
    try std.testing.expect(!ch.v.active);
    try std.testing.expectEqual(@as(f32, 0), ch.v.cur_l);
    try std.testing.expectEqual(@as(f32, 0), ch.v.cur_r);
    p.noteOn(ch, 61, 1);
    try std.testing.expectEqual(@as(f32, 0), ch.v.cur_l);
    try std.testing.expectEqual(@as(f32, 0), ch.v.cur_r);

    // ---- AND SO DOES A VOICE THAT RAN OFF THE END OF ITS SAMPLE:
    // the other big family of endings, through `advance`.
    ch.v.cur_l = 0.5;
    ch.v.cur_r = 0.5;
    ch.v.pos = @as(u64, 63) << 32;
    try std.testing.expect(!Player.advance(&ch.v, @as(u64, 4) << 32));
    try std.testing.expect(!ch.v.active);
    try std.testing.expectEqual(@as(f32, 0), ch.v.cur_l);
    try std.testing.expectEqual(@as(f32, 0), ch.v.cur_r);
}

test "s147: OLD EFFECTS doubles the vibrato depth, from every road" {
    // ITTECH.TXT:846 (`Hxy`) and :889 (`Uxy`) both end their depth
    // clause with `if (OldEffects) depth <<= 1;`, and IT.TXT:1685 says
    // it in prose: "Vibrato is two times 'deeper' with Old Effects on".
    // DUET ran the flag's OTHER two vibrato clauses -- the position
    // does not advance on tick 0, and the swing is inverted -- and
    // never this one, for 147 sessions.
    //
    // The volume column is not in either document, so it was MEASURED
    // against openmpt 0.8.9 on three probes at depth 8 (a steady tone,
    // pitch-tracked; internal_docs/BATTERY.md § THE OLD EFFECTS
    // VIBRATO DEPTH): the effect column swings ±50 cents with the flag
    // clear and ±100 with it set, the fine command ±12.5 -> ±25, and
    // the VOLUME COLUMN ±50 -> ±100 exactly like the effect column.
    // So the doubling rides the shared memory, whichever column wrote
    // it.
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 64;
    var samples = [1]itf.Sample{.{ .length = 64, .data = &smp_data }};
    var insts = [1]itf.Instrument{.{}};
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    const H = Player.fxIdx('H');
    const U = Player.fxIdx('U');

    const tick = struct {
        fn run(pl: *Player, c: *Channel, cell: itf.Cell) void {
            c.cell = cell;
            pl.handleVolCol(c, false);
            pl.handleEffect(c, false);
        }
    }.run;

    for ([2]bool{ false, true }) |old| {
        var mod = itf.Module{
            .gpa = undefined, // never deinit'd: all storage is test-local
            .arena = undefined,
            .flags = .{
                .instruments = true,
                .stereo = true,
                .linear_slides = true,
                .old_effects = old,
            },
            .samples = &samples,
            .instruments = &insts,
        };
        const p = try gpa.create(Player);
        defer gpa.destroy(p);
        p.init(&mod, 48000);
        const ch = &p.channels[0];
        const want: u8 = if (old) 2 else 1;

        // the effect column, ITTECH's own `depth = y * 4`
        tick(p, ch, .{ .fx = H, .fxparam = 0x1F });
        try std.testing.expectEqual(@as(u8, 60) * want, ch.mem_vib_depth);
        // the FINE command shares the store (the /4 happens at apply)
        tick(p, ch, .{ .fx = U, .fxparam = 0x18 });
        try std.testing.expectEqual(@as(u8, 32) * want, ch.mem_vib_depth);
        // the volume column, measured
        tick(p, ch, .{ .volcmd = .vibrato, .volparam = 9 });
        try std.testing.expectEqual(@as(u8, 36) * want, ch.mem_vib_depth);
        // and a zero parameter still means "keep", doubled or not: the
        // memory must not double twice on the rows that only re-use it
        tick(p, ch, .{ .fx = H, .fxparam = 0x20 });
        try std.testing.expectEqual(@as(u8, 36) * want, ch.mem_vib_depth);

        // THE SWING ITSELF, in cents, at the probes' depth 8. Park the
        // position on the sine's peak and read what updateVoices hands
        // the mixer. Old effects also INVERTS the swing (the flag's
        // second clause, which DUET has always had), so the peak reads
        // DOWN there -- the magnitude is what doubles.
        ch.v.active = true;
        ch.v.freq = 100000;
        tick(p, ch, .{ .fx = H, .fxparam = 0x18 });
        ch.vib_pos = 64;
        ch.cell = .{ .fx = H, .fxparam = 0x00 };
        p.updateVoices();
        const r = @as(f64, @floatFromInt(ch.v.out_freq)) / 100000.0;
        const cents = @abs(1200.0 * @log2(r));
        const expect: f64 = if (old) 100.0 else 50.0;
        try std.testing.expect(@abs(cents - expect) < 1.0);
    }
}

test "s149: a note fade is not a key-off, and in sample mode it is nothing" {
    // XXVI.a/1. ITTECH.TXT gives the fade's ARITHMETIC (:207 "the
    // fadeout Count is 1024", :462 "NFC = NFC - FadeOut") and never
    // says what else `~~~` does; schism's csf_note_change answers it —
    // the `NOTE_FADE`/`default` arm sets `CHN_NOTEFADE` and NOTHING
    // ELSE, under `if (csf->flags & SONG_INSTRUMENTMODE)`, with the
    // comment "Impulse Tracker handles all unknown notes as fade
    // internally". So the key is NOT released: a volume envelope
    // parked on its sustain point stays there while the fade runs, and
    // the SAMPLE's sustain loop keeps looping.
    //
    // DUET keyed off as well, which let the envelope walk on. In
    // openmpt's NoMapEffects.it that instrument sustains at 64 with its
    // next node at 32, so our render lost exactly 6.0 dB over the three
    // ticks after the `~~~` on row 0D while the file's own baked
    // reference held — the whole of what FINDINGS F82 measured and
    // could not explain.
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 64;
    // a sample with BOTH loops: the sustain loop is the half a key-off
    // gives up, and the fade must not give it up.
    var samples = [1]itf.Sample{.{
        .length = 64,
        .data = &smp_data,
        .flags = .{ .loop = true, .sustain = true },
        .loop_begin = 0,
        .loop_end = 64,
        .sus_begin = 8,
        .sus_end = 16,
    }};
    var insts = [1]itf.Instrument{itf.blankInstrument()};
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    insts[0].fadeout = 256;
    // 64 @ 0 -> 32 @ 3, SUSTAINING on node 0: NoMapEffects' own shape,
    // where a released envelope falls 6 dB in three ticks.
    insts[0].vol_env = .{
        .on = true,
        .sustain = true,
        .nodes = 3,
        .sus_begin = 0,
        .sus_end = 0,
        .points = blk: {
            var pts: [25]itf.Envelope.Node = @splat(.{});
            pts[0] = .{ .value = 64, .tick = 0 };
            pts[1] = .{ .value = 32, .tick = 3 };
            pts[2] = .{ .value = 0, .tick = 176 };
            break :blk pts;
        },
    };
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];

    // ---- INSTRUMENT MODE: the fade starts, the key stays down.
    p.noteOn(ch, 61, 1);
    try std.testing.expect(ch.v.active);
    ch.cell = .{ .note = itf.NOTE_FADE };
    p.triggerCell(ch);
    try std.testing.expect(ch.v.active); // still sounding
    try std.testing.expect(ch.v.fading); // ... and fading
    try std.testing.expect(!ch.v.keyoff); // but NOT keyed off
    // ... so the SAMPLE's sustain loop is still the active one
    try std.testing.expectEqual(@as(u32, 8), Player.activeLoop(&ch.v).begin);
    try std.testing.expectEqual(@as(u32, 16), Player.activeLoop(&ch.v).end);

    // ... and the VOLUME envelope stays parked on its sustain point:
    // eight ticks of a released envelope would be at node 1 (32) by
    // now, which is the 6 dB.
    var t: u32 = 0;
    while (t < 8) : (t += 1) p.voiceTick(&ch.v, 64, 64, 32);
    // restated s165 (F22): the vol role reads 0..256 now — full is 256
    try std.testing.expectEqual(@as(i32, 256), Player.envVol256(&insts[0].vol_env, ch.v.env_vol.pos - 1));

    // ---- `===` IS the key-off, and it does release both.
    ch.cell = .{ .note = itf.NOTE_OFF };
    p.triggerCell(ch);
    try std.testing.expect(ch.v.keyoff);
    try std.testing.expectEqual(@as(u32, 0), Player.activeLoop(&ch.v).begin);
    try std.testing.expectEqual(@as(u32, 64), Player.activeLoop(&ch.v).end);

    // ---- SAMPLE MODE: no instrument, no fadeout, nothing happens —
    // the note must keep playing (openmpt's NoteFade-SmpMode.it, whose
    // own message says the sample should sound all the way through).
    mod.flags.instruments = false;
    p.noteOn(ch, 61, 1);
    try std.testing.expect(ch.v.active);
    ch.cell = .{ .note = itf.NOTE_FADE };
    p.triggerCell(ch);
    try std.testing.expect(ch.v.active);
    try std.testing.expect(!ch.v.fading);
    try std.testing.expect(!ch.v.keyoff);
}

test "s149: SCx is ^^^ — it ends the voice, and the volume column's porta stays it" {
    // XXVI.a/2. schism runs ONE function for both spellings —
    // `fx_note_cut` is what `^^^` calls in csf_note_change and what the
    // `SCx` arm calls — and it does not merely zero the volume: it sets
    // the fade flag with the fadeout ALREADY AT ZERO, which the mixer
    // turns into `length = 0` / `current_sample_data = NULL` on its
    // next pass. DUET zeroed `vol` and left the voice sounding at gain
    // 0, so every later question of the form "is something still
    // playing on this channel?" got the wrong answer for the rest of
    // the song.
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 64;
    var samples = [1]itf.Sample{.{ .length = 64, .data = &smp_data }};
    var insts = [1]itf.Instrument{itf.blankInstrument()};
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];
    const S = Player.fxIdx('S');

    // ---- SC2 ENDS THE VOICE at tick 2, exactly as `^^^` would.
    p.noteOn(ch, 61, 1);
    ch.v.vol = 32;
    ch.cell = .{ .fx = S, .fxparam = 0xC2 };
    p.ticks_since_row = 1;
    p.handleEffect(ch, false);
    try std.testing.expect(ch.v.active); // not yet
    p.ticks_since_row = 2;
    p.handleEffect(ch, false);
    try std.testing.expect(!ch.v.active); // ... and now it is over
    // ... and the VOLUME survives the cut (s159, XXVII.b): the next
    // instrument-less note plays at it, on openmpt and Schism alike
    try std.testing.expectEqual(@as(i32, 32), ch.v.vol);
    try std.testing.expectEqual(@as(f32, 0), ch.v.cur_l); // silence() zeroes the ramp

    // ---- A NOTE CARRIED BY THE VOLUME COLUMN'S TONE PORTAMENTO IS
    // NOT CUT. schism's own first line in fx_note_cut, and the only
    // exception in it.
    p.noteOn(ch, 61, 1);
    ch.cell = .{ .note = 61, .volcmd = .tone_porta, .volparam = 1, .fx = S, .fxparam = 0xC2 };
    p.ticks_since_row = 2;
    p.handleEffect(ch, false);
    try std.testing.expect(ch.v.active);

    // ... but the EFFECT column's Gxx is not that exception.
    ch.cell = .{ .note = 61, .fx = S, .fxparam = 0xC2 };
    p.ticks_since_row = 2;
    p.handleEffect(ch, false);
    try std.testing.expect(!ch.v.active);
}

test "s149: a bare instrument number re-plays only what is not sounding, and Oxx overrides that" {
    // XXVI.a/3. ITTECH.TXT does not carry this cell at all, so both
    // halves were MEASURED against openmpt 0.8.9 on a stepping probe
    // sample — eight amplitude steps down its length, so the render's
    // level says where the sample pointer is
    // (internal_docs/BATTERY.md § THE BARE INSTRUMENT NUMBER). A bare
    // number over a still-sounding voice of the SAME instrument is
    // bit-identical to no cell at all, in sample mode and instrument
    // mode alike; with an `Oxx` on the row it re-plays the note at the
    // offset, which is what openmpt's OffsetWithInstr.it is named for.
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 64;
    var samples = [2]itf.Sample{
        .{ .length = 64, .data = &smp_data, .flags = .{ .loop = true }, .loop_end = 64 },
        .{ .length = 64, .data = &smp_data, .flags = .{ .loop = true }, .loop_end = 64 },
    };
    var insts = [2]itf.Instrument{ itf.blankInstrument(), itf.blankInstrument() };
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    for (&insts[1].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 2 };
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];
    const O = Player.fxIdx('O');

    // ---- THE SAME INSTRUMENT OVER A SOUNDING VOICE: nothing moves.
    p.noteOn(ch, 61, 1);
    ch.v.pos = @as(u64, 20) << 32;
    ch.cell = .{ .ins = 1 };
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(u64, 20) << 32, ch.v.pos);

    // ---- ... BUT `Oxx` ON THE ROW RE-PLAYS IT, at the offset.
    ch.cell = .{ .ins = 1, .fx = O, .fxparam = 0x00 }; // memory, still 0
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(u64, 0), ch.v.pos);

    // ---- A DIFFERENT INSTRUMENT RE-PLAYS IT: the voice swaps sample.
    ch.v.pos = @as(u64, 20) << 32;
    ch.cell = .{ .ins = 2 };
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(u64, 0), ch.v.pos);
    try std.testing.expectEqual(&samples[1], ch.v.smp.?);

    // ---- AND SO DOES A CHANNEL WITH NOTHING LEFT PLAYING.
    ch.v.silence();
    ch.cell = .{ .ins = 2 };
    p.triggerCell(ch);
    try std.testing.expect(ch.v.active);

    // ---- SAMPLE MODE ASKS THE SAME QUESTION OF THE SAMPLE. Measured:
    // openmpt renders the probe bit-identically with and without the
    // bare number, exactly as in instrument mode.
    mod.flags.instruments = false;
    p.noteOn(ch, 61, 1);
    ch.v.pos = @as(u64, 20) << 32;
    ch.cell = .{ .ins = 1 };
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(u64, 20) << 32, ch.v.pos);
    ch.cell = .{ .ins = 2 }; // a different SAMPLE re-plays it
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(u64, 0), ch.v.pos);
    try std.testing.expectEqual(&samples[1], ch.v.smp.?);

    // ---- A CELL THAT ENDED A NOTE LEAVES NOTHING TO RE-PLAY, `Oxx`
    // included (OffsetWithInstr rows 03, 04 and 0B).
    ch.cell = .{ .note = itf.NOTE_CUT };
    p.triggerCell(ch);
    try std.testing.expect(!ch.note_ok);
    ch.cell = .{ .ins = 1, .fx = O, .fxparam = 0x10 };
    p.triggerCell(ch);
    try std.testing.expect(!ch.v.active);
}

test "s149: a key-off never stops a sample, and a looping envelope fades" {
    // XXVI.a/4. schism's `fx_key_off` is the whole law and it has no
    // road that ends a voice: it raises the key-off flag, starts the
    // fadeout when the instrument has NO volume envelope, hands a
    // sustain loop back the sample's normal loop (or no loop at all),
    // and ends with `if (penv->fadeout && (penv->flags & ENV_VOLLOOP))
    // NOTEFADE` — a looping envelope never reaches an end, so the
    // fadeout is the only thing left that can finish the note. In
    // SAMPLE MODE there is no instrument and therefore no fadeout, so
    // the sample simply plays on. That is what `^^^` and `SCx` are for.
    //
    // DUET cut every sample-mode voice whose sample had no sustain
    // loop. Measured against openmpt 0.8.9 on the step probe
    // (internal_docs/BATTERY.md § THE STEP PROBE): a `===` renders
    // BIT-IDENTICALLY to no cell at all on a one-shot sample and on a
    // looping one alike, while a `^^^` on the same row kills it.
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 64;
    var samples = [2]itf.Sample{
        .{ .length = 64, .data = &smp_data }, // one-shot, no loops at all
        .{ // a sustain loop over a plain loop: the key-off swaps them
            .length = 64,
            .data = &smp_data,
            .flags = .{ .loop = true, .sustain = true },
            .loop_begin = 0,
            .loop_end = 64,
            .sus_begin = 8,
            .sus_end = 16,
        },
    };
    var insts = [3]itf.Instrument{
        itf.blankInstrument(), itf.blankInstrument(), itf.blankInstrument(),
    };
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    for (&insts[1].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    for (&insts[2].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    // I01: a LOOPING volume envelope + a fadeout -> the key-off fades
    insts[0].fadeout = 256;
    insts[0].vol_env = .{ .on = true, .loop = true, .nodes = 2, .loop_end = 1 };
    insts[0].vol_env.points[0] = .{ .value = 64, .tick = 0 };
    insts[0].vol_env.points[1] = .{ .value = 64, .tick = 8 };
    // I02: the same envelope with NO loop -> the envelope's own end
    // finishes the note, and the key-off starts no fade
    insts[1].fadeout = 256;
    insts[1].vol_env = insts[0].vol_env;
    insts[1].vol_env.loop = false;
    // I03: a looping envelope with fadeout 0 -> nothing to fade with
    insts[2].fadeout = 0;
    insts[2].vol_env = insts[0].vol_env;

    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];

    // ---- INSTRUMENT MODE: a LOOPING volume envelope fades on key-off.
    p.noteOn(ch, 61, 1);
    ch.cell = .{ .note = itf.NOTE_OFF };
    p.triggerCell(ch);
    try std.testing.expect(ch.v.keyoff);
    try std.testing.expect(ch.v.fading);

    // ---- ... a NON-looping one does not: its own end will do it.
    p.noteOn(ch, 61, 2);
    ch.cell = .{ .note = itf.NOTE_OFF };
    p.triggerCell(ch);
    try std.testing.expect(ch.v.keyoff);
    try std.testing.expect(!ch.v.fading);

    // ---- ... and neither does a looping one with no fadeout to use.
    p.noteOn(ch, 61, 3);
    ch.cell = .{ .note = itf.NOTE_OFF };
    p.triggerCell(ch);
    try std.testing.expect(!ch.v.fading);

    // ---- SAMPLE MODE: the key-off stops NOTHING. A one-shot sample
    // plays on to its end.
    mod.flags.instruments = false;
    p.noteOn(ch, 61, 1);
    ch.cell = .{ .note = itf.NOTE_OFF };
    p.triggerCell(ch);
    try std.testing.expect(ch.v.active);
    try std.testing.expect(!ch.v.fading);
    try std.testing.expect(ch.v.keyoff);

    // ---- ... and a sustain loop is handed back the sample's own loop.
    p.noteOn(ch, 61, 2);
    try std.testing.expectEqual(@as(u32, 8), Player.activeLoop(&ch.v).begin);
    ch.cell = .{ .note = itf.NOTE_OFF };
    p.triggerCell(ch);
    try std.testing.expect(ch.v.active);
    try std.testing.expectEqual(@as(u32, 0), Player.activeLoop(&ch.v).begin);
    try std.testing.expectEqual(@as(u32, 64), Player.activeLoop(&ch.v).end);

    // ---- `^^^` IS what ends a sample-mode voice.
    ch.cell = .{ .note = itf.NOTE_CUT };
    p.triggerCell(ch);
    try std.testing.expect(!ch.v.active);
}

test "s158: S78 turns on an envelope the instrument left OFF (and S7A, S7C alike)" {
    // IT.TXT, S78: "Sometimes, you'll decide that it's better not to use
    // the volume envelope for most cases, but you may just want to use
    // it a few times - this is the command that lets you do that!" The
    // nodes are always in the file; the instrument's flag is the
    // default, S78 the per-note override. blue flame's I01 is the case
    // (a pluck drawn, flag off, S78 on 26 bass notes) — this pins the
    // law on a two-node decay: after S78 the envelope ADVANCES and
    // APPLIES; without it the note stays flat.
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{16000} ** 64;
    var samples = [1]itf.Sample{
        .{ .length = 64, .data = &smp_data, .vol = 64, .flags = .{ .loop = true }, .loop_begin = 0, .loop_end = 64 },
    };
    var insts = [1]itf.Instrument{itf.blankInstrument()};
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    insts[0].vol_env = .{ .on = false, .nodes = 2 }; // drawn, switched OFF
    insts[0].vol_env.points[0] = .{ .value = 64, .tick = 0 };
    insts[0].vol_env.points[1] = .{ .value = 0, .tick = 8 };
    insts[0].pan_env = .{ .on = false, .nodes = 2 };
    insts[0].pan_env.points[0] = .{ .value = 0, .tick = 0 };
    insts[0].pan_env.points[1] = .{ .value = 32, .tick = 8 };
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];

    // a plain note: flat — the envelope neither applies nor advances
    p.noteOn(ch, 61, 1);
    try std.testing.expect(!ch.v.env_vol.enabled);
    for (0..6) |_| p.updateVoices();
    const flat = @abs(ch.v.tgt_l) + @abs(ch.v.tgt_r);
    try std.testing.expectEqual(@as(i32, 0), ch.v.env_vol.pos);

    // S78 beside the next note: the switch lands AFTER the trigger (the
    // row's order: cell, volume column, effect), turns the voice's flag
    // on, and the decay runs — the gain falls below the flat note's
    p.noteOn(ch, 61, 1);
    ch.cell = .{ .note = 61, .ins = 1, .fx = Player.fxIdx('S'), .fxparam = 0x78 };
    p.handleEffect(ch, true);
    try std.testing.expect(ch.v.env_vol.enabled);
    for (0..6) |_| p.updateVoices();
    try std.testing.expect(ch.v.env_vol.pos > 0);
    const plucked = @abs(ch.v.tgt_l) + @abs(ch.v.tgt_r);
    try std.testing.expect(plucked < flat * 0.6);

    // S7A the same for the pan envelope; S77 takes the volume one back off
    ch.cell = .{ .fx = Player.fxIdx('S'), .fxparam = 0x7A };
    p.handleEffect(ch, true);
    try std.testing.expect(ch.v.env_pan.enabled);
    ch.cell = .{ .fx = Player.fxIdx('S'), .fxparam = 0x77 };
    p.handleEffect(ch, true);
    try std.testing.expect(!ch.v.env_vol.enabled);

    // ... and the NEXT plain note is flat again: the instrument's flag
    // is the default, the override was the note's
    p.noteOn(ch, 61, 1);
    try std.testing.expect(!ch.v.env_vol.enabled);
    try std.testing.expect(!ch.v.env_pan.enabled);

    // in SAMPLE mode S78 does nothing (IT.TXT: instrument mode only)
    mod.flags.instruments = false;
    p.noteOn(ch, 61, 1);
    ch.cell = .{ .fx = Player.fxIdx('S'), .fxparam = 0x78 };
    p.handleEffect(ch, true);
    try std.testing.expect(!ch.v.env_vol.enabled);
}

test "XXVII.b: the duplicate check pairs the INSTRUMENT with the sample, and compares the PATTERN note" {
    // IT.TXT's DCT: "repetitions of the same instrument&note/sample ...
    // pair in a particular channel". openmpt's dct_smp_note_test.it.
    var smp_data = [_]i16{0} ** 64;
    var samples = [1]itf.Sample{
        .{ .length = 64, .data = &smp_data, .vol = 64, .flags = .{ .loop = true }, .loop_begin = 0, .loop_end = 64 },
    };
    var insts = [3]itf.Instrument{ itf.blankInstrument(), itf.blankInstrument(), itf.blankInstrument() };
    for (&insts) |*ip| {
        for (&ip.note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
        ip.nna = 1; // continue
        ip.dca = 0; // cut
    }
    insts[0].dct = 2; // SAMPLE
    insts[1].dct = 2;
    insts[2].dct = 1; // NOTE, and B-4 plays C-5
    insts[2].note_map[59].note = 60;
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try std.testing.allocator.create(Player);
    defer std.testing.allocator.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];

    // the same sample under ANOTHER instrument is no duplicate: I01's
    // voice goes on (NNA continue) beside I02's
    p.noteOn(ch, 61, 1);
    p.noteOn(ch, 61, 2);
    try std.testing.expect(p.bg[0].active and p.bg[0].ins_idx == 1);
    // ... and under the SAME instrument it is
    p.noteOn(ch, 61, 2);
    try std.testing.expect(p.bg[0].active);
    try std.testing.expect(!p.bg[1].active);

    // DCT note: C-5 then B-4, both playing C-5 through the map — the
    // pattern notes differ, so nothing is cut
    for (&p.bg) |*v| v.silence();
    ch.v.silence();
    p.noteOn(ch, 61, 3);
    p.noteOn(ch, 60, 3);
    try std.testing.expect(p.bg[0].active and p.bg[0].ins_idx == 3);
    // ... and B-4 again is a duplicate of the playing B-4
    p.noteOn(ch, 60, 3);
    try std.testing.expect(!p.bg[1].active);
}

test "XXVII.b: an instrument swapped in under a tone portamento brings its own NNA" {
    // openmpt's SwapNNA.it: C-5 01 (NNA fade), C-5 02 g09 (I02, NNA
    // cut, the same sample: a glide), C-6 02 — the old voice is CUT.
    var smp_data = [_]i16{0} ** 64;
    var samples = [1]itf.Sample{
        .{ .length = 64, .data = &smp_data, .vol = 64, .flags = .{ .loop = true }, .loop_begin = 0, .loop_end = 64 },
    };
    var insts = [2]itf.Instrument{ itf.blankInstrument(), itf.blankInstrument() };
    for (&insts) |*ip| {
        for (&ip.note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    }
    insts[0].nna = 3; // fade
    insts[0].fadeout = 256;
    insts[1].nna = 0; // cut
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try std.testing.allocator.create(Player);
    defer std.testing.allocator.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];

    p.noteOn(ch, 61, 1);
    ch.cell = .{ .note = 61, .ins = 2 };
    ch.toneporta = true;
    p.noteOn(ch, 61, 2); // the glide
    ch.toneporta = false;
    try std.testing.expectEqual(@as(u8, 0), ch.v.nna);
    ch.cell = .{ .note = 73, .ins = 2 };
    p.noteOn(ch, 73, 2);
    for (&p.bg) |*v| try std.testing.expect(!v.active);
}

test "XXVII.b: a ^^^ ends the voice and keeps its volume for the next instrument-less note" {
    // openmpt's StoppedInstrSwap.it; measured on both players, sample
    // mode and instrument mode: C-5 01 v32 · ^^^ · C-5 plays at 32.
    var smp_data = [_]i16{0} ** 64;
    var samples = [1]itf.Sample{.{ .length = 64, .data = &smp_data, .vol = 64 }};
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .stereo = true },
        .samples = &samples,
    };
    const p = try std.testing.allocator.create(Player);
    defer std.testing.allocator.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];
    ch.cell = .{ .note = 61, .ins = 1 };
    p.triggerCell(ch);
    ch.v.vol = 32;
    ch.cell = .{ .note = itf.NOTE_CUT };
    p.triggerCell(ch);
    try std.testing.expect(!ch.v.active);
    ch.cell = .{ .note = 61 };
    p.triggerCell(ch);
    try std.testing.expect(ch.v.active);
    try std.testing.expectEqual(@as(i32, 32), ch.v.vol);
    // ... and `^^^ 01` puts the sample's default back for it
    ch.cell = .{ .note = itf.NOTE_CUT, .ins = 1 };
    p.triggerCell(ch);
    ch.cell = .{ .note = 61 };
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(i32, 64), ch.v.vol);
}

test "XXVII.b: a fresh channel's lone instrument number plays C-0, and the re-play is the PATTERN note" {
    // openmpt's InitialNoteMemory.it: "The initial last note memory of
    // each channel in Impulse Tracker is initialized to C-0. So the
    // first lone instrument number without any note next to it will
    // play a C-0 of that instrument."
    var smp_data = [_]i16{0} ** 64;
    var samples = [2]itf.Sample{
        .{ .length = 64, .data = &smp_data, .vol = 64 },
        .{ .length = 64, .data = &smp_data, .vol = 64 },
    };
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .stereo = true },
        .samples = &samples,
    };
    const p = try std.testing.allocator.create(Player);
    defer std.testing.allocator.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];
    ch.cell = .{ .ins = 1 };
    p.triggerCell(ch);
    try std.testing.expect(ch.v.active);
    try std.testing.expectEqual(@as(u8, 1), ch.v.note); // C-0

    // instrument mode, a map that transposes: the re-play is the note the
    // PATTERN spelled, mapped once — not the mapped note mapped again
    var insts = [2]itf.Instrument{ itf.blankInstrument(), itf.blankInstrument() };
    for (&insts) |*ip| {
        for (&ip.note_map, 0..) |*e, n| e.* = .{ .note = @intCast(@min(n + 12, 119)), .sample = 1 };
    }
    insts[1].note_map[60].sample = 2;
    mod.flags.instruments = true;
    mod.instruments = &insts;
    p.init(&mod, 48000);
    ch.cell = .{ .note = 61, .ins = 1 };
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(u8, 73), ch.v.note); // C-6 sounds
    ch.cell = .{ .ins = 2 }; // a different instrument re-plays C-5
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(u8, 73), ch.v.note);
    try std.testing.expectEqual(&samples[1], ch.v.smp.?);
}

test "XXVII.b: an instrument number that fell in a map hole leaves the instrument-less notes after it silent" {
    // openmpt's InitialNoteMemoryInstrMode.it: "The lowest note of
    // instrument 1 has no sample association, which will also cause
    // subsequent notes without instrument number to not play." Measured
    // on both players; IT sets the channel's instrument volume when the
    // instrument number is applied, from the REMEMBERED note's sample —
    // none — and a note with no instrument number does not set it again.
    var smp_data = [_]i16{0} ** 64;
    var samples = [1]itf.Sample{.{ .length = 64, .data = &smp_data, .vol = 64 }};
    var insts = [1]itf.Instrument{itf.blankInstrument()};
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    insts[0].note_map[0].sample = 0; // C-0: the hole
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try std.testing.allocator.create(Player);
    defer std.testing.allocator.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];
    ch.cell = .{ .ins = 1 }; // lands on C-0, the channel's first memory
    p.processRowEffects(false);
    try std.testing.expect(!ch.v.active);
    ch.cell = .{ .note = 61 };
    p.processRowEffects(false);
    try std.testing.expect(ch.v.active);
    try std.testing.expectEqual(@as(i32, 0), ch.v.sample_gvl); // silent
    ch.cell = .{ .note = 63 };
    p.processRowEffects(false);
    try std.testing.expectEqual(@as(i32, 0), ch.v.sample_gvl); // and stays so
    ch.cell = .{ .note = 61, .ins = 1 }; // an instrument number with a sample
    p.processRowEffects(false);
    try std.testing.expectEqual(@as(i32, 64), ch.v.sample_gvl);
    ch.cell = .{ .note = 63 };
    p.processRowEffects(false);
    try std.testing.expectEqual(@as(i32, 64), ch.v.sample_gvl);
    // ... and on a channel that HAS an instrument volume, a hole leaves it
    // where it was — it is not a zero (NoMap.it's C-6 plays on)
    ch.cell = .{ .note = 1, .ins = 1 };
    p.processRowEffects(false);
    try std.testing.expect(ch.hole_ins);
    ch.cell = .{ .note = 65 };
    p.processRowEffects(false);
    try std.testing.expectEqual(@as(i32, 64), ch.v.sample_gvl);
}

test "XXVII.b: in instrument mode an instrument number that names no instrument is ignored, and so are the notes that lean on it" {
    // openmpt's InstrumentNumberChange.it: "While Impulse Tracker cuts
    // playing samples if it encounters an invalid sample number in
    // sample mode, the same does not happen if we are in instrument
    // mode."
    var smp_data = [_]i16{0} ** 64;
    var samples = [1]itf.Sample{.{ .length = 64, .data = &smp_data, .vol = 64, .flags = .{ .loop = true }, .loop_begin = 0, .loop_end = 64 }};
    var insts = [2]itf.Instrument{ itf.blankInstrument(), itf.blankInstrument() };
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try std.testing.allocator.create(Player);
    defer std.testing.allocator.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];
    ch.cell = .{ .note = 61, .ins = 1 };
    p.triggerCell(ch);
    const pos = ch.v.pos;
    for ([_]itf.Cell{
        .{ .ins = 99 }, // out of range
        .{ .note = 61 }, // leans on it
        .{ .note = 61, .ins = 99 },
        .{ .note = 61, .ins = 2 }, // a slot nobody filled in
        .{ .ins = 2 },
    }) |c| {
        ch.cell = c;
        p.triggerCell(ch);
        try std.testing.expect(ch.v.active);
        try std.testing.expectEqual(pos, ch.v.pos); // not re-triggered
        try std.testing.expectEqual(@as(u8, 1), ch.v.ins_idx);
    }
    // in SAMPLE mode the same number cuts the sample
    mod.flags.instruments = false;
    ch.cell = .{ .note = 61, .ins = 1 };
    p.triggerCell(ch);
    ch.cell = .{ .note = 61, .ins = 99 };
    p.triggerCell(ch);
    try std.testing.expect(!ch.v.active);
}

test "XXVII.b: a note on an EMPTY sample still gives the old voice its NNA" {
    // openmpt's NoMap.it row 0x18: `D-5 02` maps to a sample with no
    // data; the C-5 playing under I02 (NNA fade) fades out behind it on
    // both players.
    var smp_data = [_]i16{0} ** 64;
    var samples = [2]itf.Sample{
        .{ .length = 64, .data = &smp_data, .vol = 64, .flags = .{ .loop = true }, .loop_begin = 0, .loop_end = 64 },
        .{},
    };
    var insts = [1]itf.Instrument{itf.blankInstrument()};
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    insts[0].note_map[62].sample = 2; // D-5: the empty one
    insts[0].nna = 3; // fade
    insts[0].fadeout = 256;
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try std.testing.allocator.create(Player);
    defer std.testing.allocator.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];
    p.noteOn(ch, 61, 1);
    p.noteOn(ch, 63, 1);
    try std.testing.expect(!ch.v.active);
    try std.testing.expect(p.bg[0].active and p.bg[0].fading);
}

test "XXVII.b: under Old Effects, `=== nn` naming another instrument hands the playing note THAT instrument's envelopes" {
    // openmpt's ResetEnvNoteOffOldFx.it: "If the instrument is different
    // from the currently playing instrument, the new instrument's
    // envelope and default sample settings (default volume, panning,
    // but not global volume) are loaded, but the old sample waveform
    // keeps playing."
    var smp_data = [_]i16{0} ** 64;
    var samples = [2]itf.Sample{
        .{ .length = 64, .data = &smp_data, .vol = 64, .flags = .{ .loop = true }, .loop_begin = 0, .loop_end = 64 },
        .{ .length = 64, .data = &smp_data, .vol = 32, .global_vol = 3, .flags = .{ .loop = true }, .loop_begin = 0, .loop_end = 64 },
    };
    var insts = [2]itf.Instrument{ itf.blankInstrument(), itf.blankInstrument() };
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    for (&insts[1].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 2 };
    insts[0].vol_env.on = true;
    insts[1].vol_env.on = true;
    insts[1].pitch_env.on = true;
    insts[1].global_vol = 10;
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true, .old_effects = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try std.testing.allocator.create(Player);
    defer std.testing.allocator.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];
    ch.cell = .{ .note = 61, .ins = 1 };
    p.triggerCell(ch);
    ch.v.env_vol.pos = 5;
    ch.cell = .{ .note = itf.NOTE_OFF, .ins = 2 };
    p.triggerCell(ch);
    try std.testing.expectEqual(&insts[1], ch.v.ins.?); // its envelopes
    try std.testing.expect(ch.v.env_pitch.enabled);
    try std.testing.expectEqual(@as(i32, 0), ch.v.env_vol.pos);
    try std.testing.expectEqual(&samples[0], ch.v.smp.?); // the old waveform
    try std.testing.expectEqual(@as(i32, 32), ch.v.vol); // its default volume
    try std.testing.expectEqual(@as(i32, 64), ch.v.sample_gvl); // not its global volume
    try std.testing.expectEqual(@as(i32, 128), ch.v.ins_gbv); // nor the instrument's
}

test "s160 THE DECLICK: a rise takes 363 us, a fall 952 us, a slide the whole tick, a SET the short one" {
    // Both reference players (openmpt's MixerSettings, Schism's
    // VOLUMERAMPUPLEN/DOWNLEN), read off DC probes sample by sample:
    // 17 up / 46 down at 48 kHz, 16 / 42 at 44.1 kHz; a change between
    // two audible levels that no command SET spreads over the tick
    // (D08: halfway at sample 480 of 960), never past 2048 samples
    // (tempo 32: landed at 2048 of a 3750-sample tick).
    var smp_data = [_]i16{0} ** 64;
    var samples = [1]itf.Sample{.{ .length = 64, .data = &smp_data }};
    var mod = itf.Module{ .gpa = undefined, .arena = undefined, .samples = &samples };
    const p = try std.testing.allocator.create(Player);
    defer std.testing.allocator.destroy(p);
    for ([_][3]u32{ .{ 48000, 17, 46 }, .{ 44100, 16, 42 } }) |c| {
        p.init(&mod, c[0]);
        var v = Voice{ .active = true };
        v.tgt_l = 0.5; // from silence: up
        p.armRamp(&v, 960);
        try std.testing.expectEqual(c[1], v.ramp_n);
        v.cur_l = 0.5; // to silence: down, never the tick
        v.tgt_l = 0;
        p.armRamp(&v, 960);
        try std.testing.expectEqual(c[2], v.ramp_n);
    }
    var v = Voice{ .active = true, .cur_l = 0.5, .cur_r = 0.5, .tgt_l = 0.25, .tgt_r = 0.25 };
    p.armRamp(&v, 960); // a slide: the tick
    try std.testing.expectEqual(@as(u32, 960), v.ramp_n);
    try std.testing.expectEqual(@as(f32, -0.25 / 960.0), v.step_l);
    p.armRamp(&v, 3750); // ... capped
    try std.testing.expectEqual(@as(u32, 2048), v.ramp_n);
    p.armRamp(&v, 20); // ... never shorter than the direction's own
    try std.testing.expectEqual(@as(u32, 42), v.ramp_n);
    v.fast_ramp = true; // a SET (volume, Mxx, a pan, a note)
    p.armRamp(&v, 960);
    try std.testing.expectEqual(@as(u32, 42), v.ramp_n);
    try std.testing.expect(!v.fast_ramp); // consumed
    v.tgt_l = 0.75; // EITHER side rising is a rise (openmpt's rampUp)
    v.fast_ramp = true;
    p.armRamp(&v, 960);
    try std.testing.expectEqual(@as(u32, 16), v.ramp_n);
    v.cur_l = -0.5; // |gain|: a surround side falling toward zero falls
    v.tgt_l = -0.25;
    v.tgt_r = 0.5;
    v.fast_ramp = true;
    p.armRamp(&v, 960);
    try std.testing.expectEqual(@as(u32, 42), v.ramp_n);
    // and the mixer walks it to the target EXACTLY, across calls
    p.init(&mod, 48000);
    var dc = [_]i16{16384} ** 64;
    var dsmp = [1]itf.Sample{.{ .length = 64, .data = &dc, .flags = .{ .loop = true }, .loop_begin = 0, .loop_end = 64 }};
    var w = Voice{ .active = true, .smp = &dsmp[0], .out_freq = 8363, .cur_l = 0.5, .tgt_l = 0.25 };
    p.armRamp(&w, 960);
    var buf = [_]f32{0} ** (2 * 100);
    for (0..10) |_| {
        @memset(&buf, 0);
        p.mixVoice(&w, &buf);
    }
    try std.testing.expectEqual(@as(u32, 0), w.ramp_n); // 1000 samples > 960: landed
    try std.testing.expectEqual(@as(f32, 0.25), w.cur_l);
}

test "s160 THE DECLICK: under NNA CONTINUE the new note rises from zero beside the old one" {
    // Both players: the old voice keeps its level (6144) and the new
    // v32 note climbs 6144 -> 9216 over 17 samples. DUET started the new
    // voice at the OLD one's gain, so the channel sounded its level
    // twice for a millisecond (12159).
    var smp_data = [_]i16{0} ** 64;
    var samples = [1]itf.Sample{.{ .length = 64, .data = &smp_data, .vol = 64, .flags = .{ .loop = true }, .loop_begin = 0, .loop_end = 64 }};
    var insts = [1]itf.Instrument{itf.blankInstrument()};
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    insts[0].nna = 1; // continue
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try std.testing.allocator.create(Player);
    defer std.testing.allocator.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];
    ch.cell = .{ .note = 61, .ins = 1 };
    p.triggerCell(ch);
    ch.v.cur_l = 0.3;
    ch.v.cur_r = 0.3;
    ch.cell = .{ .note = 63, .ins = 1 };
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(f32, 0), ch.v.cur_l); // the new note: from zero
    const old = &p.bg[0];
    try std.testing.expect(old.active and !old.ramp_out); // a NOTE, not a tail
    try std.testing.expectEqual(@as(f32, 0.3), old.cur_l);
    // ... and a `Qxy` retrigger is a crossfade: the tail, then the rise
    p.bg[0].silence();
    ch.v.cur_l = 0.3;
    ch.cell = .{ .fx = Player.fxIdx('Q'), .fxparam = 0x01 };
    p.ticks_since_row = 1;
    p.handleEffect(ch, false);
    try std.testing.expectEqual(@as(f32, 0), ch.v.cur_l);
    try std.testing.expect(p.bg[0].active and p.bg[0].ramp_out);
    try std.testing.expectEqual(@as(f32, 0.3), p.bg[0].cur_l);
}

test "XXVII.b: a cut RAMPS the sound out, though the voice ends at once" {
    // openmpt's EnvOffLength.it tick 14: channel 1's envelope reaches 0
    // (a gain change, ramped over the mixer's ~1 ms) on the tick
    // channel 2's `^^^` lands; the two are phase-inverse and cancel to
    // -72 dBFS on openmpt and Schism, while a cut that stopped dead
    // left -30.5 dBFS of one-sided ramp.
    var smp_data = [_]i16{16384} ** 64;
    var samples = [1]itf.Sample{.{ .length = 64, .data = &smp_data, .vol = 64, .flags = .{ .loop = true }, .loop_begin = 0, .loop_end = 64 }};
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .stereo = true },
        .samples = &samples,
    };
    const p = try std.testing.allocator.create(Player);
    defer std.testing.allocator.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];
    ch.cell = .{ .note = 61, .ins = 1 };
    p.triggerCell(ch);
    ch.v.cur_l = 0.5;
    ch.v.cur_r = 0.5;
    ch.cell = .{ .note = itf.NOTE_CUT };
    p.triggerCell(ch);
    try std.testing.expect(!ch.v.active); // the voice is over
    const tail = &p.bg[0];
    try std.testing.expect(tail.active and tail.ramp_out);
    try std.testing.expectEqual(@as(f32, 0.5), tail.cur_l);
    p.updateVoices();
    try std.testing.expectEqual(@as(f32, 0), tail.tgt_l);
    var buf = [_]f32{0} ** 256;
    p.mixVoice(tail, &buf);
    try std.testing.expect(buf[0] > 0); // it sounds while it ramps
    try std.testing.expect(!tail.active); // ... and is gone when it is done
    // SCx the same
    ch.cell = .{ .note = 61, .ins = 1 };
    p.triggerCell(ch);
    ch.v.cur_l = 0.5;
    ch.cell = .{ .fx = Player.fxIdx('S'), .fxparam = 0xC1 };
    p.ticks_since_row = 1;
    p.handleEffect(ch, false);
    try std.testing.expect(!ch.v.active);
    try std.testing.expect(p.bg[0].active and p.bg[0].ramp_out);
}

test "XXVII.b: THE IT TRACE names a birth, the NNA move it causes, a duplicate-check hit, and survives a rewind" {
    // The trace is a decision stream over the note engine (TraceKind):
    // this pins the three events every NNA story is made of, on a
    // two-instrument module — I01 fades on NNA and cuts a duplicate NOTE,
    // I02 has no NNA — and that `restart` (the rewind, which re-inits
    // the whole Player) keeps the hook installed (Player.restart is an
    // opt-in keep-list; a field left off it is wiped silently).
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 64;
    var samples = [1]itf.Sample{
        .{ .length = 64, .data = &smp_data, .vol = 64, .flags = .{ .loop = true }, .loop_begin = 0, .loop_end = 64 },
    };
    var insts = [2]itf.Instrument{ itf.blankInstrument(), itf.blankInstrument() };
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    for (&insts[1].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    insts[0].nna = 3; // fade
    insts[0].dct = 1; // duplicate check: NOTE
    insts[0].dca = 0; // ... action: cut
    insts[0].fadeout = 256;
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);

    const Log = struct {
        evs: std.ArrayList(TraceEv) = .{},
        gpa: std.mem.Allocator,
        fn hook(ctx: *anyopaque, t: u64, ev: TraceEv) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = t;
            self.evs.append(self.gpa, ev) catch unreachable;
        }
    };
    var log = Log{ .gpa = gpa };
    defer log.evs.deinit(gpa);
    p.trace_fn = Log.hook;
    p.trace_ctx = &log;
    const ch = &p.channels[0];

    // (1) a birth
    p.noteOn(ch, 61, 1);
    try std.testing.expectEqual(@as(usize, 1), log.evs.items.len);
    try std.testing.expectEqual(TraceKind.note, log.evs.items[0].kind);
    try std.testing.expectEqual(@as(u8, 61), log.evs.items[0].note);
    try std.testing.expectEqual(@as(u8, 1), log.evs.items[0].ins);
    try std.testing.expectEqual(@as(u8, 3), log.evs.items[0].c); // the instrument's NNA
    try std.testing.expect(log.evs.items[0].x > 0); // a frequency

    // (2) a second, DIFFERENT note on the same instrument: the first
    //     voice goes to the background with the instrument's NNA (fade,
    //     3) into bg slot 0 (spelled 1 + k), then the new voice is born
    p.noteOn(ch, 63, 1);
    try std.testing.expectEqual(@as(usize, 3), log.evs.items.len);
    try std.testing.expectEqual(TraceKind.nna, log.evs.items[1].kind);
    try std.testing.expectEqual(@as(u8, 61), log.evs.items[1].note);
    try std.testing.expectEqual(@as(u8, 3), log.evs.items[1].a);
    try std.testing.expectEqual(@as(u8, 1), log.evs.items[1].b);
    try std.testing.expectEqual(TraceKind.note, log.evs.items[2].kind);
    try std.testing.expect(p.bg[0].active and p.bg[0].fading);

    // (3) the SAME note again: the duplicate check (by note) hits the
    //     foreground voice (slot 0) and cuts it (dca 0) — no NNA move
    //     follows, because the voice is gone — then the birth
    p.noteOn(ch, 63, 1);
    try std.testing.expectEqual(@as(usize, 5), log.evs.items.len);
    try std.testing.expectEqual(TraceKind.dct, log.evs.items[3].kind);
    try std.testing.expectEqual(@as(u8, 0), log.evs.items[3].slot);
    try std.testing.expectEqual(@as(u8, 1), log.evs.items[3].a); // DCT note
    try std.testing.expectEqual(@as(u8, 0), log.evs.items[3].b); // DCA cut
    try std.testing.expectEqual(TraceKind.note, log.evs.items[4].kind);
    // ... and the background voice from (2) was NOT a duplicate (note 61)
    try std.testing.expect(p.bg[0].active);

    // (4) a note on I02 displaces I01's voice (nna fade: one more `nna`),
    //     then a second I02 note replaces the first with NO `nna` event —
    //     I02's NNA is cut, and a cut voice is simply overwritten
    p.noteOn(ch, 65, 2);
    p.noteOn(ch, 67, 2);
    try std.testing.expectEqual(@as(usize, 8), log.evs.items.len);
    try std.testing.expectEqual(TraceKind.nna, log.evs.items[5].kind);
    try std.testing.expectEqual(@as(u8, 63), log.evs.items[5].note);
    try std.testing.expectEqual(TraceKind.note, log.evs.items[6].kind);
    try std.testing.expectEqual(TraceKind.note, log.evs.items[7].kind);
    try std.testing.expectEqual(@as(u8, 0), log.evs.items[7].c); // I02: nna cut

    // (5) the rewind keeps the trace
    p.trace_state_mask = 0b10;
    p.restart();
    try std.testing.expect(p.trace_fn != null);
    try std.testing.expectEqual(@as(u64, 0b10), p.trace_state_mask);
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&log)), p.trace_ctx);
}

test "s149: OLD EFFECTS re-arms the envelopes from a note-less cell and takes the key-off back" {
    // XXVI.a/5, three clauses schism carries and ITTECH.TXT does not.
    //   (1) csf_process_effects, before anything else the cell does:
    //       `if (INSTRUMENTMODE && instr && !NOTE_IS_NOTE(note)) { if
    //       ((porta && COMPATGXX) || (!porta && ITOLDEFFECTS))
    //       csf_env_reset(porta, 1); }` — all three envelope positions
    //       to 0 and the fadeout back to full, whatever is playing.
    //   (2) csf_note_change's NOTE_OFF arm: `fx_key_off(); if (!porta
    //       && ITOLDEFFECTS && chan->row_instr) chan->flags &=
    //       ~(CHN_NOTEFADE | CHN_KEYOFF);` — so `=== 01` on an
    //       old-effects file is not a key-off at all. The SAMPLE's
    //       sustain loop stays released all the same, which is why
    //       `sus_off` had to stop being an alias for `keyoff`.
    //   (3) csf_instrument_change's last block: a `===` whose
    //       instrument number names a DIFFERENT sample takes that
    //       sample's volume and pan and keeps everything else. schism
    //       also zeroes the position there and openmpt does not —
    //       measured, and the board agrees (taking that line cost
    //       noteoff3 +0.988 -> +0.214).
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 64;
    var samples = [2]itf.Sample{
        .{
            .length = 64,
            .data = &smp_data,
            .vol = 64,
            .flags = .{ .loop = true, .sustain = true },
            .loop_begin = 0,
            .loop_end = 64,
            .sus_begin = 8,
            .sus_end = 16,
        },
        .{ .length = 64, .data = &smp_data, .vol = 16, .default_pan = 128 }, // hard left
    };
    var insts = [2]itf.Instrument{ itf.blankInstrument(), itf.blankInstrument() };
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    for (&insts[1].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 2 };
    insts[0].fadeout = 256;
    insts[0].vol_env = .{ .on = true, .nodes = 2 };
    insts[0].vol_env.points[0] = .{ .value = 64, .tick = 0 };
    insts[0].vol_env.points[1] = .{ .value = 0, .tick = 64 };
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true, .old_effects = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];

    // ---- (1) A BARE INSTRUMENT NUMBER RE-ARMS THE ENVELOPES.
    p.noteOn(ch, 61, 1);
    ch.v.env_vol.pos = 30;
    ch.v.env_pan.pos = 30;
    ch.v.fadeout_vol = 1000;
    ch.cell = .{ .ins = 1 };
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(i32, 0), ch.v.env_vol.pos);
    try std.testing.expectEqual(@as(i32, 0), ch.v.env_pan.pos);
    try std.testing.expectEqual(@as(i32, 65536), ch.v.fadeout_vol);

    // ---- ... and so does one beside a `^^^`, which is a note-less
    // cell too. (The cut still happens; the re-arm is ahead of it.)
    ch.v.env_vol.pos = 30;
    ch.v.fadeout_vol = 1000;
    ch.cell = .{ .note = itf.NOTE_CUT, .ins = 1 };
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(i32, 0), ch.v.env_vol.pos);
    try std.testing.expectEqual(@as(i32, 65536), ch.v.fadeout_vol);

    // ---- WITHOUT THE FLAG, NOTHING. Not on a bare number, and not
    // under a tone portamento either until COMPATIBLE GXX is set.
    mod.flags.old_effects = false;
    p.noteOn(ch, 61, 1);
    ch.v.env_vol.pos = 30;
    ch.v.fadeout_vol = 1000;
    ch.cell = .{ .ins = 1 };
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(i32, 30), ch.v.env_vol.pos);
    try std.testing.expectEqual(@as(i32, 1000), ch.v.fadeout_vol);
    ch.toneporta = true;
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(i32, 30), ch.v.env_vol.pos);
    mod.flags.compat_gxx = true;
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(i32, 0), ch.v.env_vol.pos);
    ch.toneporta = false;
    mod.flags.compat_gxx = false;
    mod.flags.old_effects = true;

    // ---- (2) `=== 01` IS NOT A KEY-OFF, but the sustain loop still
    // goes: the flags come back, the loop does not.
    p.noteOn(ch, 61, 1);
    try std.testing.expectEqual(@as(u32, 8), Player.activeLoop(&ch.v).begin);
    ch.cell = .{ .note = itf.NOTE_OFF, .ins = 1 };
    p.triggerCell(ch);
    try std.testing.expect(!ch.v.keyoff);
    try std.testing.expect(!ch.v.fading);
    try std.testing.expectEqual(@as(u32, 0), Player.activeLoop(&ch.v).begin);

    // ---- ... and a `===` with NO instrument number is still a
    // key-off, flag and all.
    p.noteOn(ch, 61, 1);
    ch.cell = .{ .note = itf.NOTE_OFF };
    p.triggerCell(ch);
    try std.testing.expect(ch.v.keyoff);

    // ---- (3) `=== 02` TAKES THE OTHER SAMPLE'S VOLUME AND PAN and
    // keeps its own sample, pitch and position.
    p.noteOn(ch, 61, 1);
    ch.v.pos = @as(u64, 20) << 32;
    ch.pan = 32;
    ch.cell = .{ .note = itf.NOTE_OFF, .ins = 2 };
    p.triggerCell(ch);
    try std.testing.expectEqual(&samples[0], ch.v.smp.?); // the OLD sample
    try std.testing.expectEqual(@as(u64, 20) << 32, ch.v.pos); // and its position
    try std.testing.expectEqual(@as(i32, 16), ch.v.vol); // the NEW volume
    try std.testing.expectEqual(@as(i32, 0), ch.pan); // and the NEW pan, borrowed
    p.noteOn(ch, 61, 1); // ... which the next note takes back (XXV.i)
    try std.testing.expectEqual(@as(i32, 32), ch.pan);
}

test "s149: the envelope carry is the instrument's own" {
    // XXVI.a/6. "Carry" means THIS instrument's envelope continues
    // where IT left off: a new note under a DIFFERENT instrument starts
    // from 0 however the carry flags are set. MEASURED on a probe whose
    // volume envelope is a long ramp and whose sample is flat, so the
    // render's level IS the envelope: a second `C-5 01` continues the
    // ramp (bit-identical to no second note at all) and a `C-5 02` with
    // the same envelope and the same carry flag drops back to the
    // bottom and ramps again.
    //
    // schism carries in BOTH cases — the `inst_changed` half of its
    // `always` only reaches csf_env_reset when the channel is silent —
    // and openmpt's vol-env-carry.it says otherwise from row 0x10 on,
    // where it switches instrument 01 for 03. The probe says which.
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 64;
    var samples = [1]itf.Sample{.{ .length = 64, .data = &smp_data }};
    var insts = [2]itf.Instrument{ itf.blankInstrument(), itf.blankInstrument() };
    for (&insts, 0..) |*ins, k| {
        for (&ins.note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
        ins.fadeout = 256;
        ins.vol_env = .{ .on = true, .carry = true, .nodes = 2 };
        ins.vol_env.points[0] = .{ .value = 0, .tick = 0 };
        ins.vol_env.points[1] = .{ .value = 64, .tick = 96 };
        _ = k;
    }
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];

    // ---- THE SAME INSTRUMENT CARRIES.
    p.noteOn(ch, 61, 1);
    ch.v.env_vol.pos = 40;
    p.noteOn(ch, 61, 1);
    try std.testing.expectEqual(@as(i32, 40), ch.v.env_vol.pos);

    // ---- A DIFFERENT ONE DOES NOT, carry flag or no carry flag.
    ch.v.env_vol.pos = 40;
    p.noteOn(ch, 61, 2);
    try std.testing.expectEqual(@as(i32, 0), ch.v.env_vol.pos);

    // ---- AND NEITHER DOES A CHANNEL WITH NOTHING PLAYING, which is
    // the rule that was already there.
    ch.v.env_vol.pos = 40;
    ch.v.silence();
    p.noteOn(ch, 61, 2);
    try std.testing.expectEqual(@as(i32, 0), ch.v.env_vol.pos);
}

test "s149: the tremolo reads before it steps, and a new note does not rewind it" {
    // XXVI.a/7, the two defects FINDINGS F73 named in XXV.k and left
    // deliberately. schism's fx_tremolo reads `sine_table[trempos]` and
    // only THEN writes `trempos + 4*speed` back, so a fresh `Rxy`
    // applies entry 0 on its own first tick — the same read-then-advance
    // law XXV.f measured for panbrello with the DC probe. DUET stepped
    // first and was one `speed*4` ahead for the whole command (the sine
    // probe read 4 11 17 where the oracle read 0 6 11). And
    // csf_note_change resets `vibrato_position` on a new note and never
    // touches `tremolo_position`, so the tremolo swing runs on across
    // the notes of a phrase; DUET rewound it at every trigger.
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 64;
    var samples = [1]itf.Sample{.{ .length = 64, .data = &smp_data }};
    var insts = [1]itf.Instrument{itf.blankInstrument()};
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];
    const R = Player.fxIdx('R');

    // ---- THE FIRST TICK OF A FRESH `Rxy` APPLIES ENTRY 0, which is
    // zero swing on the sine: the volume comes out untouched.
    p.noteOn(ch, 61, 1);
    ch.v.vol = 32;
    ch.cell = .{ .fx = R, .fxparam = 0x18 };
    p.handleEffect(ch, true);
    p.updateVoices();
    try std.testing.expectEqual(@as(i32, 32), ch.mod_vol);
    try std.testing.expectEqual(@as(u8, 4), ch.trem_pos); // ... and THEN it steps

    // ---- AND A NEW NOTE LEAVES IT WHERE IT IS.
    ch.trem_pos = 100;
    p.noteOn(ch, 61, 1);
    try std.testing.expectEqual(@as(u8, 100), ch.trem_pos);
    try std.testing.expectEqual(@as(u8, 0), ch.vib_pos); // the VIBRATO does rewind
}

// s153, XXV C7 — THE MONO-FLAGGED SONG PLAYS DEAD CENTRE.
// `ITTECH.TXT`:49 gives the bit and no more: "Flags: Bit 0: On =
// Stereo, Off = Mono". `IT.TXT` says what it DOES, on the SONG
// VARIABLES screen that every other Flags bit comes off — "Playback -
// Mono: When you select mono playback, all stereo commands are
// essentially ignored", and two entries above it, of the separation,
// "This value has no significance unless stereo playback is selected".
// schismtracker orders the branch exactly here, ahead of its own
// surround branch, under a flag it names "secret code for mono".
//
// openmpt implements NONE of it — measured over eleven tracker stamps
// including Impulse Tracker 1.01's own, its render of a mono-flagged
// file byte-identical to its render of the same file with the bit set
// — so THIS TEST AND THE FIXTURE'S OWN SIGNATURE ARE THE WHOLE PIN.
// The corpus's half is the pair tests/corpus/inst/mono-flag.it and
// mono-flag-stereo.it, which differ in that one byte and nothing else.
test "s153: a mono-flagged song centres every pan, surround and panbrello included" {
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 16;
    var samples = [1]itf.Sample{.{ .length = 16, .data = &smp_data }};
    var insts = [1]itf.Instrument{.{}};
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = false }, // PLAYBACK: MONO
        .samples = &samples,
        .instruments = &insts,
    };
    mod.chan_pan[0] = 0; // hard left
    mod.chan_pan[1] = 30; // firestorm.it's own value: 1.09 dB left
    mod.chan_pan[2] = 32; // the centred control
    mod.chan_pan[3] = 100; // SURROUND

    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);

    for (0..4) |i| p.noteOn(&p.channels[i], 61, 1);
    p.updateVoices();
    const centre = p.channels[2].v.tgt_l;
    try std.testing.expect(centre > 0.0);
    for (0..4) |i| {
        const v = &p.channels[i].v;
        // EVERY channel is the centred one, to the bit — including the
        // surround channel, whose right side is NOT inverted here: a
        // mono mix has no other side to invert it into, which is why
        // schism's mono branch comes before its surround branch.
        try std.testing.expectEqual(centre, v.tgt_l);
        try std.testing.expectEqual(centre, v.tgt_r);
    }
    // ... and the flag is still ARMED on channel 4 — the mono law
    // silences surround at the MIX, it does not disarm it, so a save
    // keeps the header's 100 and flipping the song back to stereo
    // brings the effect back.
    try std.testing.expect(p.channels[3].surround);

    // PANBRELLO does not reach it either. Before s153 the override
    // forced the pan POSITION to 32 and then added Yxy's offset to it
    // two lines later, so a "mono" song still swung.
    p.channels[2].pan_brello = 120;
    p.updateVoices();
    try std.testing.expectEqual(centre, p.channels[2].v.tgt_l);
    try std.testing.expectEqual(centre, p.channels[2].v.tgt_r);

    // NOR DOES THE SEPARATION: IT.TXT's own sentence, and the header
    // field it names is read only on the stereo road.
    mod.pan_sep = 64;
    p.updateVoices();
    try std.testing.expectEqual(centre, p.channels[0].v.tgt_l);
    try std.testing.expectEqual(centre, p.channels[0].v.tgt_r);

    // ---- THE SAME MODULE WITH THE BIT SET is the control, and it is
    // the only thing that changes: the centred channel's gain must not
    // move (the mono level IS the centred level, so a song with no
    // surround and no Yxy renders identically either way), while the
    // three panned ones take their positions back.
    mod.pan_sep = 128;
    mod.flags.stereo = true;
    p.channels[2].pan_brello = 0;
    p.updateVoices();
    try std.testing.expectEqual(centre, p.channels[2].v.tgt_l);
    try std.testing.expectEqual(centre, p.channels[2].v.tgt_r);
    try std.testing.expectEqual(@as(f32, 0.0), p.channels[0].v.tgt_r); // hard left
    try std.testing.expect(p.channels[1].v.tgt_l > p.channels[1].v.tgt_r); // pan 30
    try std.testing.expectEqual(-p.channels[3].v.tgt_l, p.channels[3].v.tgt_r); // surround
    // THE 1.09 dB ITSELF: left goes as 64-30, right as 30, and
    // 20*log10(30/34) is the number local/jewels/firestorm.it reads
    // off the standing board in every window of the song.
    const l30 = p.channels[1].v.tgt_l;
    const r30 = p.channels[1].v.tgt_r;
    try std.testing.expectApproxEqAbs(@as(f32, 34.0 / 30.0), l30 / r30, 1e-5);
}

// s158-d, XXVII.d — Vxx PAST 80h IS IGNORED. IT.TXT:1008-1012, the
// command's own entry: "Vxx Set Global volume — Valid ranges are
// between 0 and 80h. All notes playing are affected by this change.
// Values greater than 80h are ignored at playtime." DUET clamped them
// to 128 instead, so openmpt's globalvol-invalid.it — header GV 0,
// then V81 / V82 / VFF, "should remain silent" — played at full
// volume (-15.0 dBFS where the oracle renders digital zero).
test "s158-d: Vxx above 80h leaves the global volume alone" {
    const gpa = std.testing.allocator;
    var smp_data = [_]i16{0} ** 16;
    var samples = [1]itf.Sample{.{ .length = 16, .data = &smp_data }};
    var mod = itf.Module{
        .gpa = undefined, // never deinit'd: all storage is test-local
        .arena = undefined,
        .samples = &samples,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];
    const V = Player.fxIdx('V');

    p.global_vol = 0;
    for ([_]u8{ 0x81, 0x82, 0xC0, 0xFF }) |bad| {
        ch.cell = .{ .fx = V, .fxparam = bad };
        p.handleEffect(ch, true);
        try std.testing.expectEqual(@as(i32, 0), p.global_vol);
    }
    // the top of the valid range is 80h itself, inclusive
    ch.cell = .{ .fx = V, .fxparam = 0x80 };
    p.handleEffect(ch, true);
    try std.testing.expectEqual(@as(i32, 128), p.global_vol);
    ch.cell = .{ .fx = V, .fxparam = 0x40 };
    p.handleEffect(ch, true);
    try std.testing.expectEqual(@as(i32, 64), p.global_vol);
    ch.cell = .{ .fx = V, .fxparam = 0xFF };
    p.handleEffect(ch, true);
    try std.testing.expectEqual(@as(i32, 64), p.global_vol);
}

// ---- s158-d, XXVII.d — THE DELAY ROAD. A one-channel, sample-mode
// rig: one looping sample, one pattern the test writes, stepped a tick
// at a time with the real `processTick` so the row counter, SEx's
// repetitions and SDx's countdown are the engine's own.
const DelayRig = struct {
    smp_data: [64]i16 = @splat(1000),
    samples: [1]itf.Sample = undefined,
    cells: [8 * itf.MAX_CHANNELS]itf.Cell = @splat(.{}),
    pats: [1]itf.Pattern = undefined,
    orders: [1]u8 = .{0},
    mod: itf.Module = undefined,
    p: Player = undefined,

    fn cell(self: *DelayRig, row: usize) *itf.Cell {
        return &self.cells[row * itf.MAX_CHANNELS];
    }

    /// Channel 2's cell: SEx is a ROW's, whichever channel carries it,
    /// so the probes put it beside the cell under test.
    fn cell2(self: *DelayRig, row: usize) *itf.Cell {
        return &self.cells[row * itf.MAX_CHANNELS + 1];
    }

    fn trigs(self: *DelayRig) u8 {
        return self.p.note_trig[0].load(.monotonic);
    }

    /// Wire and start. The rig is heap-allocated by the caller so the
    /// module's slices stay put.
    fn start(self: *DelayRig, speed: u8) void {
        self.samples = .{.{ .length = 64, .data = &self.smp_data, .loop_begin = 0, .loop_end = 64, .flags = .{ .loop = true } }};
        self.pats = .{.{ .rows = 8, .cells = &self.cells }};
        self.mod = .{
            .gpa = undefined, // never deinit'd: all storage is the rig's
            .arena = undefined,
            .orders = &self.orders,
            .patterns = &self.pats,
            .samples = &self.samples,
            .speed = speed,
        };
        self.p.init(&self.mod, 48000);
        self.p.playing.store(true, .release);
    }

    /// Run until the row counter has entered `row` and every tick of
    /// the row before it (repetitions included) has run.
    fn untilRow(self: *DelayRig, row: u32) void {
        var guard: usize = 0;
        while (guard < 4096) : (guard += 1) {
            self.p.processTick();
            if (self.p.tick_was_new_row and self.p.row == row) return;
        }
        unreachable;
    }
};

test "s161: an Amiga-slides glide past the period ladder's top lands on its target, never cuts" {
    // `tangerine fascination` (IT 2.03, Amiga slides): G#6 then `A-6
    // GF0`. One step of 960 at f = 26,550 puts 1712*8363 - f*n below
    // zero — out of range for Fxx, which ends the note — and DUET's
    // glide went through that same road and cut the voice on the first
    // later tick, five channels of lead line silent for a row or more
    // at every GF0. openmpt and Schism both go straight to the target
    // (measured: tests/corpus/inst/amiga-porta-top.it, +0.553 ->
    // +1.000, the pitch after each glide matching on both players).
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    const G = Player.fxIdx('G');
    r.cell(0).* = .{ .note = 80, .ins = 1 }; // G#6
    r.cell(1).* = .{ .note = 81, .ins = 1, .fx = G, .fxparam = 0xF0 }; // A-6
    r.start(4);
    r.mod.flags.linear_slides = false;
    r.untilRow(1);
    const target = r.p.channels[0].target_freq;
    try std.testing.expect(target > r.p.channels[0].v.freq);
    r.p.processTick();
    try std.testing.expect(r.p.channels[0].v.active);
    try std.testing.expectEqual(target, r.p.channels[0].v.freq);
}

test "s161: a Dxy with both nibbles set and neither F does nothing" {
    // ITTECH.TXT:835: "Order of testing: Dx0, D0x, DxF, DFx" — D35 is
    // none of them. Measured on openmpt and Schism (a DC probe, v32):
    // D35, D53 and a D00 recalling D53 all hold 32.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    const D = Player.fxIdx('D');
    r.cell(0).* = .{ .note = 60, .ins = 1, .volcmd = .vol, .volparam = 32 };
    r.cell(1).* = .{ .fx = D, .fxparam = 0x35 };
    r.cell(2).* = .{ .fx = D, .fxparam = 0x00 };
    r.cell(3).* = .{ .fx = D, .fxparam = 0x3F }; // DxF still fine-slides
    r.start(3);
    r.untilRow(2);
    try std.testing.expectEqual(@as(i32, 32), r.p.channels[0].v.vol);
    r.untilRow(3);
    try std.testing.expectEqual(@as(i32, 35), r.p.channels[0].v.vol);
}

test "s161: Qxy with y = 0 retriggers on every later tick" {
    // Measured on openmpt and Schism with a position-ramp sample: `C-5
    // v60 Q60` restarts the sample on ticks 1, 2, 3 … at ×2/3 each time
    // (IT.TXT's Qxy table, x = 6); a Q00 with no memory restarts it on
    // every tick at the same volume. DUET never retriggered a y = 0.
    // tests/corpus/inst/retrig-y0.it is the audible half.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    const Q = Player.fxIdx('Q');
    r.cell(0).* = .{ .note = 60, .ins = 1, .volcmd = .vol, .volparam = 60, .fx = Q, .fxparam = 0x60 };
    r.start(3);
    r.untilRow(0);
    try std.testing.expectEqual(@as(i32, 60), r.p.channels[0].v.vol); // the note, untouched
    r.p.processTick();
    try std.testing.expectEqual(@as(i32, 40), r.p.channels[0].v.vol);
    r.p.processTick();
    try std.testing.expectEqual(@as(i32, 26), r.p.channels[0].v.vol);
}

/// Six ticks of the tremor gate from the row just entered: '1' sounding,
/// '0' gated (the row's tick 0 has run; five more are stepped here).
fn tremorRow(r: *DelayRig) [6]u8 {
    var out: [6]u8 = undefined;
    for (&out, 0..) |*c, k| {
        if (k > 0) r.p.processTick();
        r.p.updateVoices(); // the render's half: the gate lands in mod_vol
        c.* = if (r.p.channels[0].mod_vol > 0) '1' else '0';
    }
    return out;
}

test "s165: Ixy tremor — x on, y off, the +1 Old Effects' alone, tick 0 counts, the count carries" {
    // ITTECH.TXT:858: "if (x != 0) { ontime = x; if (oldeffects)
    // ontime++; }", the same for y. Measured on openmpt and Schism with
    // a DC probe (tests/corpus/inst/tremor.it), tick for tick, both
    // players identical: I32 gates 3 on / 2 off under IT effects and 4 /
    // 3 under Old Effects; the machine runs on the row's tick 0 (a fresh
    // channel starts ON); a new note does NOT restart it; a row without
    // an I freezes it; and a zero nibble is ONE tick (IT effects) — both
    // players, where ITTECH's pseudo-code keeps the previous value.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    const I = Player.fxIdx('I');
    r.cell(0).* = .{ .note = 60, .ins = 1, .volcmd = .vol, .volparam = 64, .fx = I, .fxparam = 0x32 };
    r.cell(1).* = .{ .note = 60, .ins = 1, .fx = I, .fxparam = 0x32 }; // the count carries
    r.cell(2).* = .{ .fx = I, .fxparam = 0x01 }; // x = 0 is one tick, not "keep 3"
    r.cell(3).* = .{}; // no I: full volume, the count frozen
    r.cell(4).* = .{ .fx = I, .fxparam = 0x00 }; // recalls 01
    r.start(6);
    r.untilRow(0);
    try std.testing.expectEqualStrings("111001", &tremorRow(r));
    r.untilRow(1);
    try std.testing.expectEqualStrings("110011", &tremorRow(r));
    r.untilRow(2);
    try std.testing.expectEqualStrings("101010", &tremorRow(r));
    r.untilRow(3);
    try std.testing.expectEqualStrings("111111", &tremorRow(r));
    r.untilRow(4);
    try std.testing.expectEqualStrings("101010", &tremorRow(r));

    // Old Effects: every time is one tick longer, a zero nibble included
    const o = try gpa.create(DelayRig);
    defer gpa.destroy(o);
    o.* = .{};
    o.cell(0).* = .{ .note = 60, .ins = 1, .volcmd = .vol, .volparam = 64, .fx = I, .fxparam = 0x11 };
    o.cell(1).* = .{ .fx = I, .fxparam = 0x11 };
    o.cell(2).* = .{ .fx = I, .fxparam = 0x10 };
    o.start(6);
    o.mod.flags.old_effects = true;
    o.untilRow(0);
    try std.testing.expectEqualStrings("110011", &tremorRow(o));
    o.untilRow(1);
    try std.testing.expectEqualStrings("001100", &tremorRow(o));
    o.untilRow(2);
    try std.testing.expectEqualStrings("110110", &tremorRow(o));
}

test "s165: the volume envelope is read at 0..256, one step a tick" {
    // F22 (s160, noticed; taken s165): openmpt's ProcessVolumeEnvelope
    // reads GetValueFromPosition(envpos, 256) — a 1/65536 walk rounded
    // once — and Schism its values << 2, both at 0..256. DUET walked the
    // 0..64 values in whole units, so a ramp under one unit a tick
    // moved every OTHER tick. Measured with a DC probe (a v64 note
    // under 64 -> 0 over 200 ticks): both players fall ~1.3/256 EVERY
    // tick; DUET held 64/64 for four ticks and dropped 4/256.
    var env = itf.Envelope{ .on = true, .nodes = 2 };
    env.points[0] = .{ .value = 64, .tick = 0 };
    env.points[1] = .{ .value = 0, .tick = 200 };
    try std.testing.expectEqual(@as(i32, 256), Player.envVol256(&env, 0));
    try std.testing.expectEqual(@as(i32, 255), Player.envVol256(&env, 1));
    try std.testing.expectEqual(@as(i32, 253), Player.envVol256(&env, 2));
    try std.testing.expectEqual(@as(i32, 128), Player.envVol256(&env, 100));
    try std.testing.expectEqual(@as(i32, 0), Player.envVol256(&env, 200));
    try std.testing.expectEqual(@as(i32, 0), Player.envVol256(&env, 900));
    // the 0..64 walk the vol role used: 64 for the first four ticks
    try std.testing.expectEqual(@as(i32, 64), Player.envEval(&env, 3));
}

test "s165: SC0 cuts on tick 1, as SC1 does" {
    // IT.TXT: "SCx Note cut after x frames" (ITTECH has no entry).
    // Measured on openmpt and Schism with a DC probe
    // (tests/corpus/inst/note-cut-sc0.it): SC0 beside a note, beside
    // none, recalled by an S00, and under SE1 all cut on tick 1 — and at
    // speed 1, like SC1, never. DUET's arm asked `ticks == 0` on a tick
    // that is never 0, so SC0 did nothing.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    const S = Player.fxIdx('S');
    r.cell(0).* = .{ .note = 60, .ins = 1, .fx = S, .fxparam = 0xC0 };
    r.cell(1).* = .{ .note = 60, .ins = 1 };
    r.cell(2).* = .{ .fx = S, .fxparam = 0x00 }; // recalls SC0, no note
    r.start(6);
    r.untilRow(0);
    try std.testing.expect(r.p.channels[0].v.active);
    r.p.processTick();
    try std.testing.expect(!r.p.channels[0].v.active);
    r.untilRow(2);
    try std.testing.expect(r.p.channels[0].v.active);
    r.p.processTick();
    try std.testing.expect(!r.p.channels[0].v.active);
}

test "s165: S11 snaps a tone portamento UP to the sample's next semitone, until the next note" {
    // No IT text names S1x (an S3M inheritance). Measured on openmpt and
    // Schism, linear and Amiga slides (tests/corpus/inst/glissando-snap.it):
    // under S11 a gliding voice sounds the semitone AT OR ABOVE its
    // running pitch on the SAMPLE's own ladder (c5speed x 2^(n/12)), up
    // and down alike; E/F slides on a fresh note are never snapped; S10
    // lets go at once. The glide itself walks on untouched. After the
    // G rows stop, openmpt keeps the snap until the next note (its
    // CHN_PORTAMENTO) and Schism lets go — DUET takes the oracle's.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    const S = Player.fxIdx('S');
    const G = Player.fxIdx('G');
    r.cell(0).* = .{ .note = 61, .ins = 1, .fx = S, .fxparam = 0x11 };
    r.cell(1).* = .{ .note = 66, .fx = G, .fxparam = 0x02 };
    r.cell(2).* = .{}; // the glide stalls: the snap holds
    r.cell(3).* = .{ .fx = S, .fxparam = 0x10 }; // lets go
    r.cell(4).* = .{ .fx = S, .fxparam = 0x11 }; // on again, no glide since no note
    r.cell(5).* = .{ .note = 61, .ins = 1 }; // a new note: nothing to snap
    r.start(6);
    const c5 = r.samples[0].c5speed;
    r.untilRow(1);
    for (0..3) |_| r.p.processTick();
    r.p.updateVoices();
    const v = &r.p.channels[0].v;
    const walk = v.freq;
    try std.testing.expect(walk > frequencyFromNote(61, c5) and walk < frequencyFromNote(62, c5));
    try std.testing.expectEqual(frequencyFromNote(62, c5), v.out_freq); // up, not nearest
    r.untilRow(2);
    r.p.updateVoices();
    try std.testing.expect(v.freq < frequencyFromNote(66, c5));
    try std.testing.expect(v.out_freq != v.freq);
    try std.testing.expectEqual(frequencyFromNote(glissandoNote(v.freq, c5), c5), v.out_freq);
    r.untilRow(3);
    r.p.updateVoices();
    try std.testing.expectEqual(v.freq, v.out_freq);
    r.untilRow(4);
    r.p.updateVoices();
    try std.testing.expect(v.out_freq != v.freq); // the flag outlives S10
    r.untilRow(5);
    r.p.updateVoices();
    try std.testing.expectEqual(frequencyFromNote(61, c5), v.out_freq);
}

test "s161: an Oxx past the sample's end is ignored — the note plays from its start" {
    // ITTECH.TXT:489: "Oxx past the sample end will be ignored, unless
    // 'Old Effects' is ON, in which case the Oxx will play from the end
    // of the sample". Measured on openmpt and Schism
    // (tests/corpus/inst/offset-past-end.it): the note sounds, whole.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    const O = Player.fxIdx('O');
    r.cell(0).* = .{ .note = 60, .ins = 1, .fx = O, .fxparam = 0x01 }; // 256 > 64
    r.cell(1).* = .{ .note = 60, .ins = 1, .fx = O, .fxparam = 0x01 };
    r.start(3);
    r.untilRow(0);
    try std.testing.expect(r.p.channels[0].v.active);
    try std.testing.expectEqual(@as(u64, 0), r.p.channels[0].v.pos);
    // Old Effects: from the end (the last frame), as before
    r.mod.flags.old_effects = true;
    r.untilRow(1);
    try std.testing.expectEqual(@as(u64, 63) << 32, r.p.channels[0].v.pos);
}

test "s161: D0F and DF0 slide on the row's first tick too — D only, and every SEx repetition's" {
    // ITTECH.TXT:838/841: "Dx0 … If x = F, then slide up volume by 15
    // straight away also (for S3M compat)", and "D0x … If x = F, then
    // slide down volume by 15 straight away also". Measured on openmpt
    // and Schism with a DC probe at speed 3: v64 D0F reads 64 -> 49 on
    // tick 0, then 34, 19; K0F and LF0 do the same, N0F does not.
    // tests/corpus/inst/d0f-first-tick.it is the audible half.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    const D = Player.fxIdx('D');
    r.cell(0).* = .{ .note = 61, .ins = 1, .volcmd = .vol, .volparam = 64 };
    r.cell(1).* = .{ .fx = D, .fxparam = 0x0F };
    r.cell(2).* = .{ .volcmd = .vol, .volparam = 20, .fx = D, .fxparam = 0xF0 };
    r.cell(3).* = .{ .volcmd = .vol, .volparam = 10, .fx = D, .fxparam = 0x00 }; // recalls F0
    r.cell(4).* = .{ .volcmd = .vol, .volparam = 64, .fx = D, .fxparam = 0x0E };
    r.cell(5).* = .{ .volcmd = .vol, .volparam = 64, .fx = Player.fxIdx('N'), .fxparam = 0x0F };
    r.cell(6).* = .{ .volcmd = .vol, .volparam = 64, .fx = D, .fxparam = 0x0F };
    r.cell2(6).* = .{ .fx = Player.fxIdx('S'), .fxparam = 0xE1 };
    r.start(3);
    r.untilRow(1);
    try std.testing.expectEqual(@as(i32, 49), r.p.channels[0].v.vol); // tick 0 of D0F
    r.untilRow(2);
    try std.testing.expectEqual(@as(i32, 35), r.p.channels[0].v.vol); // 19, then v20 + 15
    r.untilRow(3);
    try std.testing.expectEqual(@as(i32, 25), r.p.channels[0].v.vol); // 64 clipped; v10 + 15
    r.untilRow(4);
    try std.testing.expectEqual(@as(i32, 64), r.p.channels[0].v.vol); // D0E: tick 0 is flat
    r.untilRow(5);
    try std.testing.expectEqual(@as(i32, 64), r.p.channels[0].v.vol); // N0F: the channel's, later
    try std.testing.expectEqual(@as(i32, 64), r.p.channels[0].chan_vol);
    r.untilRow(6);
    try std.testing.expectEqual(@as(i32, 49), r.p.channels[0].v.vol);
    r.p.processTick();
    r.p.processTick();
    try std.testing.expectEqual(@as(i32, 19), r.p.channels[0].v.vol);
    // D0F under SE1: the repetition's tick 0 slides too (both players)
    r.p.processTick();
    try std.testing.expectEqual(@as(i32, 4), r.p.channels[0].v.vol);
}

test "s158-d: a row delay's repetition is not a note start — the volume column's fine slide runs ONCE" {
    // ITTECH.TXT's flow chart (the "Effect Info" section): when the
    // tick counter runs out and the ROW counter is not yet 0 — an SEx
    // repetition — the road is "Call update-effects for each channel",
    // the same box a non-row tick takes, and not the row's own
    // "Update Pattern Variables". So the volume column, whose fine
    // slides belong to the row start, runs them once per ROW, never on
    // SEx's extra "first ticks". openmpt's FineVolColSlide.it: channel
    // 1 `b04` under channel 2's `SEF` must fall 4 per row, not 64.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    const S = Player.fxIdx('S');
    r.cell(0).* = .{ .note = 61, .ins = 1, .volcmd = .fine_vol_down, .volparam = 4, .fx = S, .fxparam = 0xE3 };
    r.cell(2).* = .{ .volcmd = .fine_vol_up, .volparam = 2, .fx = S, .fxparam = 0xE3 };
    r.cell(4).* = .{ .volcmd = .vol_slide_down, .volparam = 2, .fx = S, .fxparam = 0xE1 };
    r.start(3);
    // (untilRow returns with the new row's own tick 0 already run, so
    // every probe row is followed by an empty one)
    r.untilRow(1);
    try std.testing.expectEqual(@as(i32, 60), r.p.channels[0].v.vol); // 64 - 4, once
    r.untilRow(3);
    try std.testing.expectEqual(@as(i32, 62), r.p.channels[0].v.vol); // + 2, once
    // ... and a SLIDE holds on the repetition's first tick like on the
    // row's own: two plays of speed 3 = 2 + 2 slides of 2, not 2 + 3
    // (measured: sliding there faded PatternDelay-NoteDelay's row 1
    // out 20 ms before openmpt and Schism)
    r.untilRow(5);
    try std.testing.expectEqual(@as(i32, 54), r.p.channels[0].v.vol);
}

test "s158-d: under SEx a note WITH SDx is re-triggered on every repetition, a note without it is not" {
    // IT.TXT, SDx: "this command works like 'interpretation' delay for
    // x frames. Any data - note, sample/instrument or volume in the
    // channel will not be interpreted until x frames into the row" —
    // and a repetition is a play of the row (ITTECH's chart), so the
    // delayed cell is interpreted again x frames into each one. A cell
    // with no delay is interpreted at the row's start and never again.
    // openmpt's PatternDelay-NoteDelay.it, whose wiki text is exactly
    // this pair of sentences.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    const S = Player.fxIdx('S');
    r.cell(0).* = .{ .note = 61, .ins = 1, .fx = S, .fxparam = 0xD1 };
    r.cell2(0).* = .{ .fx = S, .fxparam = 0xE3 };
    r.cell(2).* = .{ .note = 61, .ins = 1 };
    r.cell2(2).* = .{ .fx = S, .fxparam = 0xE3 };
    r.start(3);
    r.untilRow(1);
    try std.testing.expectEqual(@as(u8, 4), r.trigs()); // once per play
    r.untilRow(3);
    try std.testing.expectEqual(@as(u8, 5), r.trigs()); // once per row
}

test "s158-d: SD0 is SD1 — a note under SDx never plays on the row's first tick" {
    // Neither text says what SD0 does: IT.TXT gives SDx as "Note delay
    // for x frames" and no more. Measured on a probe (a note alone, then
    // SD0, SD1, SD2, SD0 again, each cut two rows later; speed 12):
    // openmpt123 AND Schism Tracker both start the SD0 notes ONE TICK
    // into the row, exactly like the SD1 note, with and without a row
    // delay around them, where DUET started them on tick 0.
    // PatternDelay-NoteDelay.it's row 3 is an SD0 under SE3.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    r.cell(0).* = .{ .note = 61, .ins = 1, .fx = Player.fxIdx('S'), .fxparam = 0xD0 };
    r.start(3);
    r.p.processTick(); // row 0, tick 0
    try std.testing.expect(r.p.tick_was_new_row);
    try std.testing.expectEqual(@as(u8, 0), r.trigs());
    r.p.processTick(); // tick 1
    try std.testing.expectEqual(@as(u8, 1), r.trigs());
}

test "s158-d: nothing beside SDx runs before the delay — slides, fine slides and a porta note wait" {
    // IT.TXT, SDx: "Any data - note, sample/instrument or volume in the
    // channel will not be interpreted until x frames into the row." The
    // wiki on openmpt's SlideDelay.it: "slide and vibrato commands in
    // the volume column next to it should not start before the delay
    // has finished. So if there's a fine volume slide next to a SD5
    // effect should start on the 6th (one-based) tick. If this was a
    // normal volume or pitch slide and the speed was 6 ticks per row,
    // it would never execute, as the first non-zero tick would be the
    // seventh tick." DUET ran the volume column on every tick BEFORE
    // the delay tick as if the cell were already live.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    const S = Player.fxIdx('S');
    r.cell(0).* = .{ .note = 61, .ins = 1 };
    r.cell(1).* = .{ .volcmd = .vol_slide_down, .volparam = 4, .fx = S, .fxparam = 0xD2 };
    r.cell(2).* = .{ .volcmd = .fine_vol_down, .volparam = 4, .fx = S, .fxparam = 0xD2 };
    r.cell(3).* = .{ .volcmd = .vol_slide_down, .volparam = 4, .fx = S, .fxparam = 0xD3 };
    r.cell(4).* = .{ .note = 63, .ins = 1, .volcmd = .tone_porta, .volparam = 9, .fx = S, .fxparam = 0xD3 };
    r.start(4);
    const ch = &r.p.channels[0];

    // row 1, speed 4: ticks 0 1 hold, tick 2 is the start (a slide does
    // not run there), tick 3 slides once
    r.untilRow(1);
    r.p.processTick(); // tick 1
    try std.testing.expectEqual(@as(i32, 64), ch.v.vol);
    r.p.processTick(); // tick 2, the delay tick
    try std.testing.expectEqual(@as(i32, 64), ch.v.vol);
    r.p.processTick(); // tick 3
    try std.testing.expectEqual(@as(i32, 60), ch.v.vol);

    // row 2: the FINE slide lands on the delay tick itself, once
    r.p.processTick(); // row 2, tick 0
    r.p.processTick(); // tick 1
    try std.testing.expectEqual(@as(i32, 60), ch.v.vol);
    r.p.processTick(); // tick 2
    try std.testing.expectEqual(@as(i32, 56), ch.v.vol);

    // row 3, SD3 at speed 4: the delay tick is the LAST tick, so a
    // plain slide never runs at all
    r.untilRow(4);
    try std.testing.expectEqual(@as(i32, 56), ch.v.vol);

    // row 4: a delayed note beside a volume-column portamento is a
    // GLIDE target, never a retrigger — and with the delay on the last
    // tick the glide never moves
    const freq = ch.v.freq;
    const trig = r.trigs();
    r.untilRow(5);
    try std.testing.expectEqual(freq, ch.v.freq); // no retrigger, no slide
    try std.testing.expect(ch.target_freq > freq); // D#5 is the goal
    try std.testing.expectEqual(trig +% 1, r.trigs()); // a glide still counts
}

test "s158-d: Qxy's first retrigger comes y ticks after the note, not y-1" {
    // IT.TXT, Qxy: "This will cause a sample to be replayed from it's
    // beginning after every y frames." MEASURED on openmpt's
    // retrig-short.it (a looping sample under Q03 at speed 6): openmpt
    // and Schism restart it on ticks 3, 6, 9 ... after the note, DUET on
    // ticks 2, 5, 8 — the note row's own first tick counted as one of
    // the y. A row that carries a note LOADS the countdown on its first
    // tick; every tick after it (the rows without a note included) counts.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    const Q = Player.fxIdx('Q');
    r.cell(0).* = .{ .note = 61, .ins = 1, .fx = Q, .fxparam = 0x03 };
    r.cell(1).* = .{ .fx = Q, .fxparam = 0x03 };
    r.start(6);
    const v = &r.p.channels[0].v;
    const mark: u64 = 40 << 32;
    var fired: [12]bool = undefined;
    for (&fired) |*f| {
        v.pos = mark;
        r.p.processTick();
        f.* = v.pos == 0;
    }
    // row 0 = ticks 0..5 (tick 0 is the note itself), row 1 = 6..11
    const want = [12]bool{ true, false, false, true, false, false, true, false, false, true, false, false };
    try std.testing.expectEqualSlices(bool, &want, &fired);
}

test "s158-d: Qxy never revives a voice that has already stopped" {
    // Schism's source names the rule — "in Impulse Tracker, retrig only
    // works if a sample is currently playing in the channel" — and
    // openmpt's retrig-short.it proves it: a 645-frame one-shot (40 ms)
    // under Q03 at speed 6 ends before its first retrigger on tick 3,
    // and both players leave it silent for the rest of the row while
    // DUET re-armed it every 3 ticks (`active = smp != null`). The rig
    // does not mix, so the one-shot's end is what `advance` does when
    // it runs off a sample: the voice goes inactive.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    r.cell(0).* = .{ .note = 61, .ins = 1, .fx = Player.fxIdx('Q'), .fxparam = 0x03 };
    r.start(6);
    const v = &r.p.channels[0].v;
    r.p.processTick(); // tick 0: the note
    try std.testing.expect(v.active);
    v.active = false; // the one-shot ran out on tick 1
    const at: u64 = 645 << 32;
    v.pos = at;
    for (0..5) |_| {
        r.p.processTick(); // ticks 1..5, the retrigger due on tick 3
        try std.testing.expect(!v.active);
        try std.testing.expectEqual(at, v.pos);
    }
}

fn setMacro(cfg: []u8, kind: itf.MidiMacroKind, x: u8, s: []const u8) void {
    const slot: usize = switch (kind) {
        .sfx => 9 + @as(usize, x),
        .zxx => 25 + @as(usize, x),
    };
    @memset(cfg[slot * 32 ..][0..32], 0);
    @memcpy(cfg[slot * 32 ..][0..s.len], s);
}

test "s164: Zxx sends the MODULE's macro — its letters, every message it holds, and IT's three resets" {
    // XXVII.e THE MIDI MACRO. Until s164 the player ran IT's default
    // table hard-coded (SF0 = cutoff, Z80..Z8F = resonance) for every
    // file; the eight real modules that carry their own table, and the
    // four openmpt tests built on one (MultiZxx, MacroExtendedParam,
    // macro-lastnote, ZxxSecrets), played something else.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    var cfg: [itf.MIDI_CFG_LEN]u8 = @splat(0);
    setMacro(&cfg, .sfx, 0, "F0F000z");
    setMacro(&cfg, .sfx, 1, "F0F000n"); // the last TRIGGERED note
    setMacro(&cfg, .sfx, 2, "F0F000o"); // the last Oxx, note or no note
    setMacro(&cfg, .zxx, 0x00, "F0F0007F F0F00108"); // two messages (MultiZxx)
    setMacro(&cfg, .zxx, 0x70, "zz0060 zz0160"); // ZF0: z builds its own F0s
    setMacro(&cfg, .zxx, 0x7F, "FF"); // MIDI reset: every channel 7F / 0
    const S = Player.fxIdx('S');
    const O = Player.fxIdx('O');
    const Z = Player.fxIdx('Z');
    r.cell(0).* = .{ .note = 60, .ins = 1, .fx = Z, .fxparam = 0x20 };
    r.cell(1).* = .{ .fx = Z, .fxparam = 0x80 };
    r.cell(2).* = .{ .fx = Z, .fxparam = 0xF0 };
    r.cell(3).* = .{ .note = 62, .fx = S, .fxparam = 0xF1 };
    r.cell(4).* = .{ .note = itf.NOTE_CUT, .fx = Z, .fxparam = 0x00 };
    r.cell(5).* = .{ .fx = O, .fxparam = 0x08 };
    r.cell(6).* = .{ .fx = S, .fxparam = 0xF2 };
    r.cell2(6).* = .{ .fx = Z, .fxparam = 0xFF }; // on the OTHER channel
    r.cell(7).* = .{ .fx = Z, .fxparam = 0x00 };
    r.start(2);
    r.mod.midi_cfg = &cfg;
    const ch = &r.p.channels[0];
    r.untilRow(0);
    try std.testing.expectEqual(@as(u8, 0x20), ch.cutoff);
    try std.testing.expect(ch.v.flt_on);
    r.untilRow(1);
    try std.testing.expectEqual(@as(u8, 0x7F), ch.cutoff);
    try std.testing.expectEqual(@as(u8, 0x08), ch.resonance);
    r.untilRow(2);
    try std.testing.expectEqual(@as(u8, 0x60), ch.cutoff);
    try std.testing.expectEqual(@as(u8, 0x60), ch.resonance);
    r.untilRow(4); // `n` beside a cut reads the D-5 before it, not the cut
    try std.testing.expectEqual(@as(u8, 62 - 1), ch.cutoff);
    r.untilRow(6); // another channel's FF resets this one too
    try std.testing.expectEqual(@as(u8, 0x7F), ch.cutoff);
    try std.testing.expectEqual(@as(u8, 0x00), ch.resonance);
    r.untilRow(7); // `o` reads the O08 that stood alone on row 5
    try std.testing.expectEqual(@as(u8, 0x08), ch.cutoff);
}

test "s164: the letter `u` reads the last tick the channel SOUNDED — a cut leaves it standing" {
    // fltmacro.it: `C-5 01` rings, `^^^`, then `C-5 02 Z00` under SF1 =
    // `F0F000u`; the oracle's cutoff there is the CUT note's level (0x40
    // with instrument 01's volume) — pinning SF1 to 01 or 7F puts the
    // row 6 dB off it either way. A channel that never sounded sends 1.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    var cfg: [itf.MIDI_CFG_LEN]u8 = @splat(0);
    setMacro(&cfg, .sfx, 0, "F0F000u");
    const Z = Player.fxIdx('Z');
    r.cell(0).* = .{ .note = 60, .ins = 1, .volcmd = .vol, .volparam = 32, .fx = Z, .fxparam = 0 };
    r.cell(2).* = .{ .note = itf.NOTE_CUT };
    r.cell(3).* = .{ .note = 60, .ins = 1, .fx = Z, .fxparam = 0 };
    r.start(2);
    r.mod.midi_cfg = &cfg;
    const ch = &r.p.channels[0];
    // the render's own order: dispatch the tick, then update the voices
    // (`u` is written there — untilRow alone never mixes)
    var guard: usize = 0;
    while (guard < 4096) : (guard += 1) {
        r.p.processTick();
        if (r.p.tick_was_new_row and r.p.row == 0)
            try std.testing.expectEqual(@as(u8, 1), ch.cutoff);
        if (r.p.tick_was_new_row and r.p.row == 3) break;
        r.p.updateVoices();
    }
    // v32: 32 x 4 << 6 = 8192, x global 256 x channel 64 x instrument
    // volume 64, / 2^26 = 128, halved — the CUT note's, not the new one's
    try std.testing.expectEqual(@as(u8, 0x40), ch.cutoff);
}

test "s164: a Z7F next to a note switches the filter off; anywhere else the running filter stays" {
    // filter-reset.it: "When a Z7F command is found next to a note and
    // no portamento is applied, it disables the filter, however in other
    // cases this should not happen." DUET's Zxx never knew it stood
    // beside a note: the note engaged the old cutoff and the Z7F after
    // it kept those coefficients running.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    const Z = Player.fxIdx('Z');
    r.cell(0).* = .{ .note = 60, .ins = 1, .fx = Z, .fxparam = 0x20 };
    r.cell(1).* = .{ .note = 60, .fx = Z, .fxparam = 0x7F };
    r.cell(2).* = .{ .fx = Z, .fxparam = 0x20 };
    r.cell(3).* = .{ .fx = Z, .fxparam = 0x7F };
    r.start(2);
    const ch = &r.p.channels[0];
    r.untilRow(0);
    try std.testing.expect(ch.v.flt_on);
    r.untilRow(1);
    try std.testing.expect(!ch.v.flt_on); // beside a note: off
    r.untilRow(2);
    try std.testing.expect(ch.v.flt_on);
    const a0 = ch.v.flt_a0;
    r.untilRow(3);
    try std.testing.expect(ch.v.flt_on); // alone: the 20h filter runs on
    try std.testing.expectEqual(a0, ch.v.flt_a0);
}

test "s164: a filter envelope stopped before its first tick filters at the midway" {
    // S7B_StillAppliesFilter.it: "Even when the filter envelope is turned
    // off before its first tick is even processed through command S7B,
    // the filter should still be applied. In this case, a filter cutoff
    // equivalent to the midway envelope value is applied." A cutoff of
    // 7F with no resonance is NO filter at the envelope's top (+32, the
    // neutral) and a real one at its midway (modifier 0, cutoff x1).
    const gpa = std.testing.allocator;
    const r = try gpa.create(PortaMapRig);
    defer gpa.destroy(r);
    r.* = .{};
    r.start(false);
    for (&r.insts) |*ip| {
        ip.pitch_env.on = true;
        ip.pitch_env.filter = true;
        ip.pitch_env.points[0] = .{ .value = 32, .tick = 0 };
        ip.pitch_env.points[1] = .{ .value = 32, .tick = 10 };
    }
    const ch = &r.p.channels[0];
    r.play(.{ .note = 60, .ins = 1 }, false);
    r.p.updateVoices();
    try std.testing.expect(!ch.v.flt_on); // running: the top, no filter
    r.play(.{ .note = 60, .ins = 1 }, false);
    ch.v.env_filt.enabled = false; // S7B on the note's own row
    r.p.updateVoices();
    try std.testing.expect(ch.v.flt_on); // stopped at 0: the midway
    try std.testing.expectEqual(@as(i32, 0), ch.v.env_filt.pos);
}

test "s164: in sample mode a glide that changes the sample puts the channel's filter in anew" {
    // FilterPortaSmpChange.it: "Normally Impulse Tracker does not disable
    // the filter on portamento if cutoff was previously at 127 and
    // resonance at 0, but in sample mode that is not the case when the
    // new note plays a different sample" — and the -InsMode twin: "Here
    // the cutoff should never be reset on portamento."
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |ins_mode| {
        for ([_]u8{ 2, 1 }) |to| {
            const r = try gpa.create(PortaMapRig);
            defer gpa.destroy(r);
            r.* = .{};
            r.start(false);
            r.mod.flags.instruments = ins_mode;
            const ch = &r.p.channels[0];
            r.play(.{ .note = 60, .ins = 1 }, false);
            ch.cutoff = 0x20; // Z20 ...
            ch.v.cutoff = 0x20;
            r.p.voiceFilterSetup(&ch.v, false, true, 256);
            ch.cutoff = 0x7F; // ... then Z7F on its own: the 20h runs on
            try std.testing.expect(ch.v.flt_on);
            r.play(.{ .note = 60, .ins = to, .fx = Player.fxIdx('G'), .fxparam = 9 }, true);
            const swapped = !ins_mode and to == 2;
            try std.testing.expectEqual(!swapped, ch.v.flt_on);
        }
    }
}

test "s164: S5x starts the panbrello waveform again from its top" {
    // PanbrelloHold.it's `S50` then `Y66`: both players take the sine up
    // at position 0 (openmpt's S5x clears nPanbrelloPos); DUET ran on
    // from where the last Y66 left it.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    r.cell(0).* = .{ .note = 60, .ins = 1, .fx = Player.fxIdx('Y'), .fxparam = 0x66 };
    r.cell(1).* = .{ .fx = Player.fxIdx('S'), .fxparam = 0x50 };
    r.start(4);
    r.untilRow(1);
    try std.testing.expectEqual(@as(u8, 0), r.p.channels[0].pan_pos);
}

test "s162: a non-portamento note resets the glide target, and a glide that arrives clears it" {
    // openmpt's PortaReset.it: "Impulse Tracker completely resets the
    // tone portamento target on every new non-portamento note, i.e. a
    // follow-up Gxx effect should not slide back to the previously
    // triggered note." Its row 5 is the other half: a glide that has
    // reached its note leaves no target behind, so an `Fxx` away from
    // it and a later `G00` stay where the `Fxx` left them. Both players
    // pass the file (Schism +0.999); DUET slid back both times.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    const G = Player.fxIdx('G');
    const F = Player.fxIdx('F');
    r.cell(0).* = .{ .note = 60, .ins = 1 };
    r.cell(1).* = .{ .fx = F, .fxparam = 0x18 };
    r.cell(2).* = .{ .fx = G, .fxparam = 0x00 }; // no target: nothing
    r.cell(3).* = .{ .note = 72, .ins = 1, .fx = G, .fxparam = 0x7F }; // arrives
    r.cell(4).* = .{ .fx = F, .fxparam = 0x08 };
    r.cell(5).* = .{ .fx = G, .fxparam = 0x00 }; // arrived: nothing
    r.start(4);
    r.untilRow(2);
    const slid = r.p.channels[0].v.freq;
    r.untilRow(3);
    try std.testing.expectEqual(slid, r.p.channels[0].v.freq);
    r.untilRow(5);
    const away = r.p.channels[0].v.freq;
    r.untilRow(6);
    try std.testing.expectEqual(away, r.p.channels[0].v.freq);
}

test "s162: Lxx with a zero portamento memory glides DOWN only — a jump up, 1 Hz a tick down under linear slides" {
    // openmpt's LxxWith0Portamento-{Amiga,Linear}.it: "The tone
    // portamento command is not initialized properly in this case,
    // causing it always to assume that it's trying to execute a
    // portamento down. If the current note is below the note to which
    // the tone portamento would lead, this causes the note to
    // immediately jump to the target note. If the current note is above
    // the target note, nothing happens" — and under linear slides "the
    // frequency is decremented by 1 Hz on every tick". Both players pass
    // both files (+1.000). A G00 at memory 0 still does nothing.
    const gpa = std.testing.allocator;
    const L = Player.fxIdx('L');
    const G = Player.fxIdx('G');
    for ([_]bool{ true, false }) |linear| {
        const r = try gpa.create(DelayRig);
        defer gpa.destroy(r);
        r.* = .{};
        r.cell(0).* = .{ .note = 60, .ins = 1 };
        r.cell(1).* = .{ .note = 72, .ins = 1, .fx = L, .fxparam = 0x01 }; // below: jump
        r.cell(2).* = .{ .note = 72, .ins = 1 };
        r.cell(3).* = .{ .note = 60, .ins = 1, .fx = L, .fxparam = 0x01 }; // above
        r.cell(4).* = .{ .note = 60, .ins = 1 };
        r.cell(5).* = .{ .note = 72, .ins = 1, .fx = G, .fxparam = 0x00 }; // G00: nothing
        r.start(4);
        r.mod.flags.linear_slides = linear;
        r.untilRow(1);
        const c5 = r.p.channels[0].v.freq;
        r.p.processTick(); // row 1, tick 1
        const c6 = r.p.channels[0].target_freq;
        try std.testing.expect(r.p.channels[0].v.freq > c5);
        try std.testing.expectEqual(@as(i32, 0), c6); // arrived: cleared
        r.untilRow(3);
        const hi = r.p.channels[0].v.freq;
        for (0..3) |_| r.p.processTick(); // row 3's three later ticks
        const down: i32 = if (linear) 3 else 0;
        try std.testing.expectEqual(hi - down, r.p.channels[0].v.freq);
        r.untilRow(5);
        const lo = r.p.channels[0].v.freq;
        r.untilRow(6);
        try std.testing.expectEqual(lo, r.p.channels[0].v.freq);
    }
}

test "s162: under Compatible Gxx a glide with an instrument number re-arms the envelopes and takes the key-off back" {
    // ITTECH.TXT's header, Flags bit 5: "Link Effect G's memory with
    // Effect E/F. Also Gxx with an instrument present will cause the
    // envelopes to be retriggered." openmpt's Off-Porta-CompatGxx.it:
    // "When "Compatible Gxx" is enabled, the key-off flag should also be
    // removed when continuing a note using a portamento command" — and
    // its row 4 (`C-4 .. g05`, no instrument number) is the control:
    // Schism keeps the key-off there and passes the file (+0.992).
    const gpa = std.testing.allocator;
    var smp_data: [64]i16 = @splat(1000);
    var samples = [1]itf.Sample{.{ .length = 64, .data = &smp_data, .vol = 64, .flags = .{ .loop = true }, .loop_begin = 0, .loop_end = 64 }};
    var insts = [1]itf.Instrument{itf.blankInstrument()};
    for (&insts[0].note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
    insts[0].fadeout = 256;
    insts[0].vol_env = .{ .on = true, .nodes = 2, .sustain = true };
    insts[0].vol_env.points[0] = .{ .value = 64, .tick = 0 };
    insts[0].vol_env.points[1] = .{ .value = 0, .tick = 64 };
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .instruments = true, .stereo = true, .compat_gxx = true },
        .samples = &samples,
        .instruments = &insts,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];
    for ([_]bool{ true, false }) |compat| {
        for ([_]u8{ 1, 0 }) |ins| {
            mod.flags.compat_gxx = compat;
            ch.toneporta = false;
            ch.cell = .{ .note = 61, .ins = 1 };
            p.triggerCell(ch);
            ch.cell = .{ .note = itf.NOTE_OFF };
            p.triggerCell(ch);
            ch.v.env_vol.pos = 30;
            ch.v.fadeout_vol = 1000;
            ch.cell = .{ .note = 49, .ins = ins, .volcmd = .tone_porta, .volparam = 5 };
            ch.toneporta = true;
            p.triggerCell(ch);
            ch.toneporta = false;
            const armed = compat and ins != 0;
            try std.testing.expect(ch.v.active);
            try std.testing.expectEqual(!armed, ch.v.keyoff);
            try std.testing.expectEqual(@as(i32, if (armed) 0 else 30), ch.v.env_vol.pos);
            try std.testing.expectEqual(@as(i32, if (armed) 65536 else 1000), ch.v.fadeout_vol);
        }
    }
}

test "s162: an Oxx beside a tone-portamento glide moves the gliding voice's sample position" {
    // openmpt's porta-offset.it: "Unlike Fasttracker 2, Impulse Tracker
    // does not ignore offset commands next to portamentos and executes
    // them both." Both players pass it (Schism +1.000); DUET's glide exit
    // returned before the offset road, so `C-1 .. g04 O3C` only glided.
    const gpa = std.testing.allocator;
    var smp_data: [1024]i16 = @splat(1000);
    var samples = [1]itf.Sample{.{ .length = 1024, .data = &smp_data, .vol = 64 }};
    var mod = itf.Module{
        .gpa = undefined,
        .arena = undefined,
        .flags = .{ .stereo = true, .linear_slides = true },
        .samples = &samples,
    };
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(&mod, 48000);
    const ch = &p.channels[0];
    ch.cell = .{ .note = 61, .ins = 1 };
    p.triggerCell(ch);
    const freq = ch.v.freq;
    ch.v.pos = @as(u64, 100) << 32;
    ch.cell = .{ .note = 13, .volcmd = .tone_porta, .volparam = 4, .fx = Player.fxIdx('O'), .fxparam = 0x02 };
    ch.toneporta = true;
    p.triggerCell(ch);
    try std.testing.expectEqual(freq, ch.v.freq); // still a glide
    try std.testing.expect(ch.target_freq != 0);
    try std.testing.expectEqual(@as(u64, 0x200) << 32, ch.v.pos);
    // ... and past the end it is ignored: the position goes to 0, as a
    // note's does (ITTECH.TXT:489, s161).
    ch.cell.fxparam = 0x08;
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(u64, 0), ch.v.pos);
    // a glide with no offset leaves the position alone
    ch.v.pos = @as(u64, 100) << 32;
    ch.cell.fx = 0;
    p.triggerCell(ch);
    try std.testing.expectEqual(@as(u64, 100) << 32, ch.v.pos);
}

/// Two samples, two instruments whose maps send C-5 to S1 and C#5 to S2
/// (openmpt's PortaInsNum "funny sample maps"), and E-5 nowhere.
const PortaMapRig = struct {
    smp_data: [256]i16 = @splat(1000),
    samples: [2]itf.Sample = undefined,
    insts: [2]itf.Instrument = undefined,
    mod: itf.Module = undefined,
    p: Player = undefined,

    fn start(self: *PortaMapRig, compat: bool) void {
        self.samples = .{
            .{ .length = 256, .data = &self.smp_data, .vol = 64, .c5speed = 8363, .flags = .{ .loop = true }, .loop_begin = 0, .loop_end = 256 },
            .{ .length = 256, .data = &self.smp_data, .vol = 48, .c5speed = 11025, .flags = .{ .loop = true }, .loop_begin = 0, .loop_end = 256 },
        };
        self.insts = .{ itf.blankInstrument(), itf.blankInstrument() };
        for (&self.insts) |*ip| {
            for (&ip.note_map, 0..) |*e, n| e.* = .{ .note = @intCast(n), .sample = 1 };
            ip.note_map[61].sample = 2; // C#5
            ip.note_map[64].sample = 0; // E-5: nothing
        }
        self.mod = .{
            .gpa = undefined,
            .arena = undefined,
            .flags = .{ .instruments = true, .stereo = true, .linear_slides = true, .compat_gxx = compat },
            .samples = &self.samples,
            .instruments = &self.insts,
        };
        self.p.init(&self.mod, 48000);
    }

    fn play(self: *PortaMapRig, cell: itf.Cell, porta: bool) void {
        const ch = &self.p.channels[0];
        ch.cell = cell;
        ch.toneporta = porta;
        self.p.triggerCell(ch);
        ch.toneporta = false;
    }
};

test "s162: a glide with no instrument number, or under Compatible Gxx, keeps the playing sample" {
    // openmpt's PortaInsNumCompat.it: "With compatible Gxx, portamento
    // between different samples should keep playing the old sample" —
    // and in both files a glide with NO instrument number keeps it too
    // (rows 0A-11). The target is the new note at the OLD sample's C-5
    // speed. Both players pass both files (+1.000); DUET retriggered on
    // the new sample, at the new pitch, whenever the map changed sample.
    const gpa = std.testing.allocator;
    for ([_]bool{ true, false }) |compat| {
        for ([_]u8{ 1, 0 }) |ins| {
            if (!compat and ins != 0) continue; // the swap: the next law
            const r = try gpa.create(PortaMapRig);
            defer gpa.destroy(r);
            r.* = .{};
            r.start(compat);
            const ch = &r.p.channels[0];
            r.play(.{ .note = 61, .ins = 1 }, false); // C-5 -> S1
            const s1 = ch.v.smp;
            const f0 = ch.v.freq;
            ch.v.pos = @as(u64, 100) << 32;
            r.play(.{ .note = 62, .ins = ins, .fx = Player.fxIdx('G'), .fxparam = 2 }, true); // C#5 -> S2
            try std.testing.expect(ch.v.smp == s1);
            try std.testing.expectEqual(f0, ch.v.freq);
            try std.testing.expectEqual(@as(u64, 100) << 32, ch.v.pos);
            try std.testing.expectEqual(frequencyFromNote(62, 8363), ch.target_freq);
        }
    }
}

test "s162: a note with no instrument number that lands in an empty map slot is ignored, not a cut" {
    // Measured on openmpt and Schism (an authored probe, instrument
    // mode, E-5 mapped to no sample): a C-5 playing, then a bare `E-5`
    // — plain, beside a Gxx, and after an `E-5 01` the s148 guard eats —
    // and the C-5 plays on at its level through every one. PortaInsNum's
    // rows 0C and 11 (`E-5 -- G10`, `E-5 -- GFF`) are the same cell.
    // DUET's noteOn cut the voice for want of a sample.
    const gpa = std.testing.allocator;
    const r = try gpa.create(PortaMapRig);
    defer gpa.destroy(r);
    r.* = .{};
    r.start(false);
    const ch = &r.p.channels[0];
    r.play(.{ .note = 61, .ins = 1 }, false);
    const f0 = ch.v.freq;
    r.play(.{ .note = 65 }, false); // E-5, no instrument number
    try std.testing.expect(ch.v.active);
    try std.testing.expectEqual(f0, ch.v.freq);
    r.play(.{ .note = 65, .fx = Player.fxIdx('G'), .fxparam = 0x10 }, true);
    try std.testing.expect(ch.v.active);
    try std.testing.expectEqual(f0, ch.v.freq);
}

test "s162: without Compatible Gxx an instrument number swaps the sample in under the glide" {
    // openmpt's PortaInsNum.it: "Without compatible Gxx, portamento
    // between different samples should play the new sample." IT.TXT, the
    // S3M differences (f): "If you use the portamento to command (Gxx) to
    // a different sample in ST3, the sample offset is undetermined. In
    // Impulse Tracker, the sample will be played from it's start." The
    // pitch keeps gliding from where it was; the target is the note at
    // the NEW sample's C-5 speed. SampleSustainAfterPortaInstrMode.it:
    // after a note-off "the first time, the sustain loop remains
    // disabled, but for the subsequent note, the sustain loop is used
    // again" — the swap takes the key-off back. DUET retriggered.
    const gpa = std.testing.allocator;
    const r = try gpa.create(PortaMapRig);
    defer gpa.destroy(r);
    r.* = .{};
    r.start(false);
    r.samples[1].flags.sustain = true;
    r.samples[1].sus_begin = 8;
    r.samples[1].sus_end = 16;
    const ch = &r.p.channels[0];
    const G = Player.fxIdx('G');
    r.play(.{ .note = 61, .ins = 1 }, false); // C-5 -> S1
    const f0 = ch.v.freq;
    ch.v.pos = @as(u64, 100) << 32;
    r.play(.{ .note = itf.NOTE_OFF }, false);
    try std.testing.expect(ch.v.keyoff);
    ch.v.fadeout_vol = 45 * 1024; // the fade has been running
    r.play(.{ .note = 62, .ins = 1, .fx = G, .fxparam = 2 }, true); // C#5 -> S2
    try std.testing.expect(ch.v.active);
    try std.testing.expect(ch.v.smp == &r.samples[1]);
    try std.testing.expectEqual(f0, ch.v.freq);
    try std.testing.expectEqual(@as(u64, 0), ch.v.pos);
    try std.testing.expectEqual(frequencyFromNote(62, 11025), ch.target_freq);
    try std.testing.expectEqual(@as(i32, 48), ch.v.vol);
    try std.testing.expect(!ch.v.keyoff);
    try std.testing.expectEqual(@as(i32, 65536), ch.v.fadeout_vol);
    try std.testing.expect(ch.v.sus_off); // keyed off before: stays released
    // the second switch after the note-off: the key is down, so the
    // next sample's sustain loop is used again
    r.play(.{ .note = 61, .ins = 1, .fx = G, .fxparam = 2 }, true); // back to S1
    r.play(.{ .note = 62, .ins = 1, .fx = G, .fxparam = 2 }, true); // S2 again
    try std.testing.expect(!ch.v.sus_off);
    // A DIFFERENT INSTRUMENT ON THE SAME SAMPLE takes the key back too
    // (the file's row 7: I02 maps D#5 to the S1 already playing).
    r.play(.{ .note = 61, .ins = 1 }, false);
    r.play(.{ .note = itf.NOTE_OFF }, false);
    ch.v.fadeout_vol = 45 * 1024;
    r.play(.{ .note = 61, .ins = 2, .fx = G, .fxparam = 2 }, true);
    try std.testing.expect(ch.v.smp == &r.samples[0]);
    try std.testing.expect(!ch.v.keyoff and !ch.v.fading);
    try std.testing.expectEqual(@as(i32, 65536), ch.v.fadeout_vol);
    // ... and the SAME instrument does not
    r.play(.{ .note = itf.NOTE_OFF }, false);
    ch.v.fadeout_vol = 45 * 1024;
    r.play(.{ .note = 61, .ins = 2, .fx = G, .fxparam = 2 }, true);
    try std.testing.expect(ch.v.keyoff);
    try std.testing.expectEqual(@as(i32, 45 * 1024), ch.v.fadeout_vol);
}

test "s162: a volume-column e/f beside an effect-column G or L does not rewrite the glide's memory" {
    // openmpt's DoubleSlide.it, rows 09-13 (`f01 G00`, `f01 G01`, `f01
    // G04`, `f01 LF1`): the glide and the slides keep TWO memories that
    // copy into each other without Compatible Gxx — except that the
    // volume column's e/f leaves the glide's alone when the effect column
    // is a tone portamento. Both players hold those rows' pitch (Schism
    // 0 windows off openmpt); DUET's one shared memory let `f01` (4)
    // replace G's rate (1), and the rows sat 70-230 cents flat.
    const gpa = std.testing.allocator;
    const r = try gpa.create(DelayRig);
    defer gpa.destroy(r);
    r.* = .{};
    const G = Player.fxIdx('G');
    r.cell(0).* = .{ .note = 61, .ins = 1 };
    r.cell(1).* = .{ .note = 13, .ins = 1, .fx = G, .fxparam = 0x01 }; // glide far down, rate 1
    r.cell(2).* = .{ .volcmd = .porta_up, .volparam = 1, .fx = G, .fxparam = 0x00 };
    r.start(4);
    r.mod.flags.linear_slides = true;
    r.untilRow(2);
    const f0 = r.p.channels[0].v.freq;
    for (0..3) |_| r.p.processTick();
    // up 16 a tick from f01 (4*4), down 4 from G at rate 1: net up
    const f1 = r.p.channels[0].v.freq;
    try std.testing.expectEqual(slideFreq(true, slideFreq(true, slideFreq(true, slideFreq(true, slideFreq(true, slideFreq(true, f0, 16), -4), 16), -4), 16), -4), f1);
}

test "XXIX.B2: the player built in place is its own default literal, field by field" {
    // THE PIN (src/inplace.zig): both copies start as different garbage,
    // one is built through the pointer, the other by the struct's own
    // literal plus what `init` derives from the module — the way `init`
    // returned it BY VALUE until XXIX.B2. A field the in-place road
    // forgets reads as garbage here; a field declared `= undefined` is
    // skipped.
    const gpa = std.testing.allocator;
    const m = try itf.Module.createSeeded(gpa, "t");
    defer m.deinit();
    m.speed = 3;
    m.tempo = 150;
    m.global_vol = 100;
    m.chan_pan[1] = 100; // surround
    m.chan_pan[2] = 128 | 16; // a saved mute
    m.chan_vol[3] = 20;
    const a = try gpa.create(Player);
    defer gpa.destroy(a);
    const b = try gpa.create(Player);
    defer gpa.destroy(b);
    @memset(std.mem.asBytes(a), 0x5A);
    @memset(std.mem.asBytes(b), 0xA5);
    a.init(m, 44100);
    b.* = .{ .mod = m, .rate = 44100 };
    b.speed = m.speed;
    b.tempo = m.tempo;
    b.global_vol = m.global_vol;
    b.loadChannelSetup();
    try inplace.expectSame(Player, a, b);

    const va = try gpa.create(VisitedMap);
    defer gpa.destroy(va);
    @memset(std.mem.asBytes(va), 0x5A);
    va.reset();
    const vb = try gpa.create(VisitedMap);
    defer gpa.destroy(vb);
    vb.* = .{};
    try inplace.expectSame(VisitedMap, va, vb);
}

test "XXIX.B2: restart re-inits in place and its keep-list survives, field for field" {
    // `restart` is an OPT-IN KEEP-LIST (GOTCHAS § Our own architecture):
    // it captures these, re-inits the player, and puts them back. Every
    // kept field gets a value `init` would never give it; a rewind must
    // hand each one back, and must still reset what it does not keep.
    const gpa = std.testing.allocator;
    const m = try itf.Module.createSeeded(gpa, "t");
    defer m.deinit();
    const p = try gpa.create(Player);
    defer gpa.destroy(p);
    p.init(m, 48000);

    var room: dsp.Room = .{};
    var room_gen = std.atomic.Value(u32).init(1);
    var auto: fxm.Auto = .{};
    auto.setChan(4, .delay, 0x20);
    const vm = try gpa.create(VisitedMap);
    defer gpa.destroy(vm);
    vm.reset();
    vm.visited[7] = 0xFF;
    var ring: events.Ring = .{};
    var probe: tapm.Probe = .{};
    var markers: [events.MAX_MARKERS]events.Marker = undefined;
    var n_markers = std.atomic.Value(u16).init(0);
    var dbank: [dustm.PATCHES]dustm.Patch = @splat(dustm.defaultPatch());
    var dslot = dustm.Slot{ .bank = &dbank };
    const Ctx = struct {
        fn render(_: *anyopaque, _: []f32, _: fxm.Taps, _: f32) void {}
        fn call(_: *anyopaque) void {}
        fn trace(_: *anyopaque, _: u64, _: TraceEv) void {}
    };
    var ctx_word: u32 = 0;
    const ctx: *anyopaque = &ctx_word;
    const fake_fx: *fxm.FxRack = @ptrFromInt(0x10000); // stored, never read by a rewind
    // a chip of the hybrid and a DUSK slot, on the heap: a rewind keeps
    // both pointers, HARD-RESETS the chip and asks the slot to go silent
    const hs = try gpa.create(swhy.HybridSid);
    defer gpa.destroy(hs);
    hs.* = .{};
    hs.cur_ins = .{ 1, 2, 3 };
    const ks = try gpa.create(duskm.Slot);
    defer gpa.destroy(ks);
    inplace.init(ks, .{});

    p.loop_song = false;
    p.playing.store(true, .release);
    p.sid_mask = 0b111 << 20;
    p.sid_voice_chan[1] = .{ 20, 21, 22 };
    p.sid_render_fn = Ctx.render;
    p.sid_render_ctx = ctx;
    p.sids[1] = hs;
    p.dust[2] = &dslot;
    p.dusk[5] = ks;
    p.dust_mask = 1 << 50;
    p.dust_render_fn = Ctx.render;
    p.dust_render_ctx = ctx;
    p.dusk_mask = 1 << 41;
    var no_samples = atomic64.Value(u64).init(3 << 60);
    p.no_samples = &no_samples;
    p.silent = 3 << 60;
    p.dusk_render_fn = Ctx.render;
    p.dusk_render_ctx = ctx;
    p.swm_call_fn = Ctx.call;
    p.swm_call_ctx = ctx;
    p.swm_fspeed = 3;
    p.wireRoom(&room, &room_gen);
    p.fx = fake_fx;
    p.auto = &auto;
    p.probe = &probe;
    p.events = &ring;
    p.markers = &markers;
    p.n_markers = &n_markers;
    p.visited = vm;
    p.loop_times = 2;
    p.loops_left = 0;
    p.glance_mute.store(0b1010, .monotonic);
    p.trace_fn = Ctx.trace;
    p.trace_ctx = ctx;
    p.trace_state_mask = 0b11;
    // ... and a few things a rewind must NOT keep
    p.row = 17;
    p.global_vol = 3;
    p.frames_done = 12345;

    p.restart();

    try std.testing.expect(p.mod == m);
    try std.testing.expectEqual(@as(u32, 48000), p.rate);
    try std.testing.expect(!p.loop_song);
    try std.testing.expect(p.playing.load(.acquire));
    try std.testing.expect(p.sids[1] == hs and p.sids[0] == null);
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, hs.cur_ins); // ... hard-reset
    try std.testing.expectEqual(@as(u64, 0b111 << 20), p.sid_mask);
    try std.testing.expectEqual([3]u8{ 20, 21, 22 }, p.sid_voice_chan[1]);
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, p.sid_voice_chan[0]);
    try std.testing.expect(p.sid_render_fn == Ctx.render and p.sid_render_ctx == ctx);
    try std.testing.expect(p.dust[2] == &dslot and p.dust[0] == null);
    try std.testing.expect(dslot.reset_request.load(.acquire)); // ... and asked to go silent
    try std.testing.expectEqual(@as(u64, 1 << 50), p.dust_mask);
    try std.testing.expect(p.dust_render_fn == Ctx.render and p.dust_render_ctx == ctx);
    try std.testing.expect(p.dusk[5] == ks and p.dusk[0] == null);
    try std.testing.expect(ks.reset_request.load(.acquire)); // ... and asked to go silent
    try std.testing.expectEqual(@as(u64, 1 << 41), p.dusk_mask);
    try std.testing.expect(p.no_samples == &no_samples);
    try std.testing.expectEqual(@as(u64, 0), p.silent); // ... read again at the first row
    try std.testing.expect(p.dusk_render_fn == Ctx.render and p.dusk_render_ctx == ctx);
    try std.testing.expect(p.swm_call_fn == Ctx.call and p.swm_call_ctx == ctx);
    try std.testing.expectEqual(@as(u32, 3), p.swm_fspeed);
    try std.testing.expect(p.room == &room and p.room_gen == &room_gen);
    try std.testing.expectEqual(std.math.maxInt(u32), p.room_seen); // re-read at the next render
    try std.testing.expect(p.fx == fake_fx);
    try std.testing.expect(p.auto == &auto);
    try std.testing.expectEqual(fxm.AUTO_NONE, auto.chan[4][0]); // ... cleared, not dropped
    try std.testing.expect(p.probe == &probe);
    try std.testing.expect(p.events == &ring);
    try std.testing.expect(p.markers == &markers and p.n_markers == &n_markers);
    try std.testing.expect(p.visited == vm);
    try std.testing.expectEqual(@as(u8, 0), vm.visited[7]); // ... emptied, not dropped
    try std.testing.expectEqual(@as(u32, 2), p.loop_times);
    try std.testing.expectEqual(@as(u32, 2), p.loops_left); // re-armed from loop_times
    try std.testing.expectEqual(@as(u64, 0b1010), p.glance_mute.load(.monotonic));
    try std.testing.expect(p.channels[1].muted and !p.channels[0].muted);
    try std.testing.expect(p.trace_fn == Ctx.trace and p.trace_ctx == ctx);
    try std.testing.expectEqual(@as(u64, 0b11), p.trace_state_mask);
    try std.testing.expectEqual(@as(u32, 0), p.row);
    try std.testing.expectEqual(@as(i32, m.global_vol), p.global_vol);
    try std.testing.expectEqual(@as(u64, 0), p.frames_done);
}
