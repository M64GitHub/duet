//! The player core — IT tick/row state machine, effects, and the mixer.
//!
//! Runs entirely on the audio thread (or the offline --render loop): no
//! locks, no allocations after init. The UI talks to it through atomics
//! only (`playing`, `reset_request`, `snapshot`).
//!
//! M2 scope: sample-mode playback with the common effect set. Instrument
//! envelopes / NNA / fadeout are M4; instrument note-maps are honored so
//! instrument-mode modules play their right samples (without envelopes).
//! Timing structure mirrors schismtracker's csf_process_tick trio
//! (tick_count / row_count / frame_delay) — see docs/RESEARCH-NOTES.md.

const std = @import("std");
const itf = @import("../it/format.zig");
const tables = @import("tables.zig");

const SENTINEL_ROW: u32 = 0xFFFE; // "advance to next order" (schism PROCESS_NEXT_ORDER)
const MAX_VOL: i32 = 64;

// -------------------------------------------------------------- channel

const Channel = struct {
    // persistent channel config
    chan_vol: i32 = 64, // Mxx, 0-64
    pan: i32 = 32, // 0-64
    muted: bool = false,

    // current voice (sample mode: channel == voice)
    smp: ?*const itf.Sample = null,
    pending_smp: u8 = 0, // 1-based sample number for next trigger
    playing: bool = false,
    keyoff: bool = false,
    pos: u64 = 0, // 32.32 fixed
    reverse: bool = false, // pingpong direction
    freq: i32 = 0, // current Hz (persistent, slides land here)
    out_freq: i32 = 0, // this tick's effective Hz (vib/arp applied)
    target_freq: i32 = 0, // tone portamento goal
    c5speed: u32 = 8363,
    note: u8 = 0, // last real note (internal 1..120)
    vol: i32 = 64, // 0-64
    out_vol: i32 = 64, // this tick's effective vol (tremolo/tremor)
    sample_gvl: i32 = 64,

    // row latch
    cell: itf.Cell = .{},
    note_delay: u8 = 0, // SDx pending (ticks)
    toneporta: bool = false, // this row uses G / vol-col g

    // effect memories (shared families, per IT)
    mem_vol_slide: u8 = 0, // Dxy (+ vol column a-d, K, L)
    mem_porta: u8 = 0, // Exx/Fxx (+ Gxx when not compat_gxx, vol-col e/f)
    mem_g: u8 = 0, // Gxx when compat_gxx
    mem_vib_speed: u8 = 0,
    mem_vib_depth: u8 = 0,
    mem_offset: u8 = 0, // Oxx
    high_offset: u32 = 0, // SAx << 16
    mem_retrig: u8 = 0, // Qxy
    mem_tremor: u8 = 0, // Ixy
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
    tremor_count: u8 = 0,
    tremor_on: bool = true,
    retrig_count: u8 = 0,
    rng: u32 = 0x2F6E2B1, // for the random waveform

    // pattern loop (per channel, like IT)
    patloop_row: u32 = 0,
    patloop_count: u8 = 0,
};

// --------------------------------------------------------------- player

pub const Player = struct {
    mod: *const itf.Module,
    rate: u32,
    loop_song: bool = true,

    // control plane (UI thread writes, audio thread reads)
    playing: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    reset_request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    ended_atomic: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// order<<32 | pattern<<16 | row — written by audio thread for the UI
    snapshot: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    // song clock
    speed: u32 = 6,
    tempo: u32 = 125,
    tick_count: u32 = 1,
    row_count: i32 = 0, // SEx pattern-delay repeats remaining
    frame_delay: u32 = 0, // S6x extra ticks on this row
    ticks_since_row: u32 = 0,
    samples_until_tick: u32 = 0,
    tick_frac: u32 = 0, // remainder accumulator (units of tempo*2)

    // song position
    process_order: i32 = -1,
    process_row: u32 = SENTINEL_ROW,
    break_row: u32 = 0,
    cur_order: u32 = 0,
    cur_pattern: u32 = 0,
    row: u32 = 0,
    global_vol: i32 = 128,
    ended: bool = false,
    loops: u32 = 0,

    // this row's deferred pattern break (two-pass Cxx, suppressed by SBx)
    pending_break: ?u8 = null,
    patloop_this_row: bool = false,

    channels: [64]Channel = @splat(.{}),

    pub fn init(mod: *const itf.Module, rate: u32) Player {
        var p = Player{ .mod = mod, .rate = rate };
        p.speed = mod.speed;
        p.tempo = mod.tempo;
        p.global_vol = mod.global_vol;
        for (&p.channels, 0..) |*ch, i| {
            const raw_pan = mod.chan_pan[i];
            ch.muted = raw_pan & 128 != 0;
            const pan7 = raw_pan & 127;
            ch.pan = if (pan7 == 100) 32 else @min(@as(i32, pan7), 64);
            ch.chan_vol = @min(@as(i32, mod.chan_vol[i]), 64);
        }
        return p;
    }

    pub fn restart(self: *Player) void {
        const mod = self.mod;
        const rate = self.rate;
        const loop_song = self.loop_song;
        const was_playing = self.playing.load(.acquire);
        self.* = Player.init(mod, rate);
        self.loop_song = loop_song;
        self.playing.store(was_playing, .release);
    }

    // ---------------------------------------------------------- rendering

    /// out: interleaved stereo f32, ADDED into (caller clears/mixes).
    pub fn render(self: *Player, out: []f32) void {
        if (self.reset_request.swap(false, .acq_rel)) self.restart();
        if (self.ended) self.playing.store(false, .release);
        if (!self.playing.load(.acquire) or self.ended) return;

        const total = out.len / 2;
        var frame: usize = 0;
        while (frame < total) {
            if (self.samples_until_tick == 0) {
                self.processTick();
                if (self.ended) break;
                self.updateVoices();
                self.samples_until_tick = self.nextTickSamples();
            }
            const n = @min(total - frame, self.samples_until_tick);
            self.mixSpan(out[frame * 2 .. (frame + n) * 2]);
            frame += n;
            self.samples_until_tick -= n;
        }
        self.snapshot.store(
            (@as(u64, self.cur_order) << 32) |
                (@as(u64, self.cur_pattern) << 16) |
                @as(u64, self.row),
            .release,
        );
    }

    /// samples per tick = rate * 2.5 / tempo, exact via remainder carry
    fn nextTickSamples(self: *Player) u32 {
        const num = self.rate * 5 + self.tick_frac;
        const den = self.tempo * 2;
        self.tick_frac = num % den;
        return @max(num / den, 1);
    }

    // ------------------------------------------------------- tick machine

    fn processTick(self: *Player) void {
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
                    self.incrementOrder();
                } else {
                    self.process_row +%= 1; // pattern loop to row 0 wraps via maxInt
                    if (self.process_row >= self.patternRows()) self.incrementOrder();
                }
                if (self.ended) return;
                self.row = self.process_row;
                self.latchRow();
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

    fn patternRows(self: *const Player) u32 {
        if (self.cur_pattern >= self.mod.patterns.len) return 64;
        return self.mod.patterns[self.cur_pattern].rows;
    }

    fn endSong(self: *Player) void {
        self.ended = true;
        self.ended_atomic.store(true, .release);
    }

    fn incrementOrder(self: *Player) void {
        self.process_row = self.break_row;
        self.break_row = 0;
        var guard: usize = 0;
        while (true) {
            guard += 1;
            if (guard > self.mod.orders.len + 2) {
                self.endSong();
                return;
            }
            self.process_order += 1;
            if (self.process_order >= self.mod.orders.len) {
                if (!self.loop_song) {
                    self.endSong();
                    return;
                }
                self.loops += 1;
                self.process_order = -1;
                continue;
            }
            const o = self.mod.orders[@intCast(self.process_order)];
            switch (o) {
                0xFE => continue, // +++
                0xFF => { // --- end marker
                    if (!self.loop_song) {
                        self.endSong();
                        return;
                    }
                    self.loops += 1;
                    self.process_order = -1;
                    continue;
                },
                else => {
                    if (o >= self.mod.patterns.len) {
                        self.endSong(); // corrupt order entry
                        return;
                    }
                    self.cur_order = @intCast(self.process_order);
                    self.cur_pattern = o;
                    // pattern-loop markers are per pattern
                    for (&self.channels) |*ch| {
                        ch.patloop_row = 0;
                        ch.patloop_count = 0;
                    }
                    break;
                },
            }
        }
        if (self.process_row >= self.patternRows()) self.process_row = 0;
    }

    fn latchRow(self: *Player) void {
        const pat = &self.mod.patterns[self.cur_pattern];
        for (&self.channels, 0..) |*ch, i| {
            ch.cell = pat.at(self.row, i);
            ch.note_delay = 0;
            ch.toneporta = false;
        }
    }

    // --------------------------------------------------------- row (tick0)

    fn processRowEffects(self: *Player, repeat: bool) void {
        self.pending_break = null;
        self.patloop_this_row = false;

        for (&self.channels) |*ch| {
            const cell = ch.cell;

            // SDx note delay: defer everything about this cell
            if (cell.fx == fxIdx('S') and cell.fxparam >> 4 == 0xD and !repeat) {
                const d = cell.fxparam & 0xF;
                if (d != 0) {
                    ch.note_delay = d;
                    continue;
                }
            }

            // tone portamento flags before trigger
            ch.toneporta = (cell.fx == fxIdx('G') or cell.fx == fxIdx('L') or
                cell.volcmd == .tone_porta);

            if (!repeat) self.triggerCell(ch);
            self.handleVolCol(ch, true);
            self.handleEffect(ch, true);
        }

        // deferred Cxx: pattern loop on any channel this row suppresses it
        // (it applies on the loop's final pass, when no jump happens)
        if (self.pending_break) |brk| {
            if (!self.patloop_this_row) {
                self.break_row = brk;
                self.process_row = SENTINEL_ROW;
            }
        }

        // offline render: if the row ends up jumping to this or an earlier
        // order (after SBx had its chance to override — LoopBreak.it /
        // sbx-priority.it), the song is looping -> end. Cxx always targets
        // the NEXT order, so only Bxx can trip this.
        if (!self.loop_song and self.process_row == SENTINEL_ROW) {
            const target = self.process_order + 1;
            if (target <= self.cur_order) self.endSong();
        }
    }

    fn processLaterTick(self: *Player) void {
        for (&self.channels) |*ch| {
            // pending SDx trigger
            if (ch.note_delay != 0 and ch.note_delay == self.ticks_since_row) {
                ch.note_delay = 0;
                self.triggerCell(ch);
                self.handleVolCol(ch, true); // cell's vol applies at trigger
                continue;
            }
            self.handleVolCol(ch, false);
            self.handleEffect(ch, false);
        }
    }

    // ------------------------------------------------------- note trigger

    fn sampleForNote(self: *Player, ins: u8, note: u8) struct { smp: u8, note: u8 } {
        if (!self.mod.flags.instruments)
            return .{ .smp = ins, .note = note };
        if (ins == 0 or ins > self.mod.instruments.len or note == 0 or note > 120)
            return .{ .smp = 0, .note = note };
        const map = self.mod.instruments[ins - 1].note_map[note - 1];
        return .{ .smp = map.sample, .note = if (map.note < 120) map.note + 1 else note };
    }

    fn triggerCell(self: *Player, ch: *Channel) void {
        const cell = ch.cell;

        // instrument column: remember sample, reset volume
        if (cell.ins != 0) {
            ch.pending_smp = cell.ins;
            const mapped = self.sampleForNote(cell.ins, if (cell.note >= 1 and cell.note <= 120) cell.note else ch.note);
            if (mapped.smp != 0 and mapped.smp <= self.mod.samples.len) {
                const smp = &self.mod.samples[mapped.smp - 1];
                ch.vol = smp.vol;
                ch.sample_gvl = smp.global_vol;
            }
        }

        switch (cell.note) {
            0 => {},
            itf.NOTE_OFF, itf.NOTE_FADE => {
                // M2 sample mode: release sustain; no sustain -> stop
                ch.keyoff = true;
                if (ch.smp) |s| {
                    if (!s.flags.sustain) ch.playing = false;
                } else ch.playing = false;
                return;
            },
            itf.NOTE_CUT => {
                ch.playing = false;
                ch.vol = 0;
                return;
            },
            else => {
                const ins = if (cell.ins != 0) cell.ins else ch.pending_smp;
                const mapped = self.sampleForNote(ins, cell.note);
                if (mapped.smp == 0 or mapped.smp > self.mod.samples.len) {
                    ch.playing = false;
                    return;
                }
                const smp = &self.mod.samples[mapped.smp - 1];
                if (smp.length == 0) {
                    ch.playing = false;
                    return;
                }
                ch.note = mapped.note;
                const freq = frequencyFromNote(mapped.note, smp.c5speed);

                if (ch.toneporta and ch.playing and ch.smp == smp) {
                    ch.target_freq = freq; // glide, no retrigger
                    return;
                }

                ch.smp = smp;
                ch.c5speed = smp.c5speed;
                ch.sample_gvl = smp.global_vol;
                ch.freq = freq;
                ch.target_freq = freq;
                ch.playing = true;
                ch.keyoff = false;
                ch.reverse = false;
                ch.vib_pos = 0;
                ch.trem_pos = 0;
                ch.tremor_count = 0;
                ch.tremor_on = true;
                ch.retrig_count = 0;

                // start position (Oxx handled here so it applies to the trigger)
                var start: u64 = 0;
                if (cell.fx == fxIdx('O')) {
                    const p = if (cell.fxparam != 0) cell.fxparam else ch.mem_offset;
                    if (cell.fxparam != 0) ch.mem_offset = cell.fxparam;
                    start = (@as(u64, p) << 8) + ch.high_offset;
                    if (start >= smp.length) start = 0; // VERIFY: oldfx clamp variant
                }
                ch.pos = start << 32;

                if (smp.default_pan & 128 != 0) ch.pan = @min(@as(i32, smp.default_pan & 127), 64);
                if (cell.ins != 0) ch.vol = smp.vol;
            },
        }
    }

    // ----------------------------------------------------------- effects

    inline fn fxIdx(comptime letter: u8) u8 {
        return letter - 'A' + 1;
    }

    fn handleVolCol(self: *Player, ch: *Channel, tick0: bool) void {
        const cell = ch.cell;
        switch (cell.volcmd) {
            .none => {},
            .vol => if (tick0) {
                ch.vol = @min(@as(i32, cell.volparam), MAX_VOL);
            },
            .pan => if (tick0) {
                ch.pan = @min(@as(i32, cell.volparam), 64);
            },
            .fine_vol_up => if (tick0) {
                const p = self.volParamShared(ch, cell.volparam);
                ch.vol = @min(ch.vol + p, MAX_VOL);
            },
            .fine_vol_down => if (tick0) {
                const p = self.volParamShared(ch, cell.volparam);
                ch.vol = @max(ch.vol - p, 0);
            },
            .vol_slide_up => if (!tick0) {
                const p = self.volParamShared(ch, cell.volparam);
                ch.vol = @min(ch.vol + p, MAX_VOL);
            },
            .vol_slide_down => if (!tick0) {
                const p = self.volParamShared(ch, cell.volparam);
                ch.vol = @max(ch.vol - p, 0);
            },
            .porta_down => if (!tick0) {
                const p: i32 = @as(i32, self.portaParam(ch, cell.volparam)) * 4;
                self.freqSlide(ch, -p, false);
            },
            .porta_up => if (!tick0) {
                const p: i32 = @as(i32, self.portaParam(ch, cell.volparam)) * 4;
                self.freqSlide(ch, p, false);
            },
            .tone_porta => if (!tick0) {
                const rate = tables.vc_portamento[@min(cell.volparam, 9)];
                self.doTonePorta(ch, self.gParam(ch, rate));
            },
            .vibrato => {
                if (cell.volparam != 0) ch.mem_vib_depth = cell.volparam * 4;
                self.doVibrato(ch, tick0);
            },
        }
    }

    fn volParamShared(self: *Player, ch: *Channel, p: u8) i32 {
        _ = self;
        if (p != 0) ch.mem_vol_slide = p;
        return ch.mem_vol_slide;
    }

    fn portaParam(self: *Player, ch: *Channel, p: u8) u8 {
        _ = self;
        if (p != 0) ch.mem_porta = p;
        return ch.mem_porta;
    }

    fn gParam(self: *Player, ch: *Channel, p: u8) u8 {
        if (self.mod.flags.compat_gxx) {
            if (p != 0) ch.mem_g = p;
            return ch.mem_g;
        }
        if (p != 0) ch.mem_porta = p;
        return ch.mem_porta;
    }

    fn handleEffect(self: *Player, ch: *Channel, tick0: bool) void {
        const cell = ch.cell;
        if (cell.fx == 0) return;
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
                self.process_order = @as(i32, param) - 1;
                self.process_row = SENTINEL_ROW;
            },
            fxIdx('C') => if (tick0) {
                self.pending_break = param;
            },
            fxIdx('D') => self.volSlide(ch, param, tick0),
            fxIdx('E') => self.portaEffect(ch, param, tick0, false),
            fxIdx('F') => self.portaEffect(ch, param, tick0, true),
            fxIdx('G') => if (!tick0) {
                self.doTonePorta(ch, self.gParam(ch, param));
            } else {
                _ = self.gParam(ch, param); // latch memory on tick0
            },
            fxIdx('H'), fxIdx('U') => {
                if (x != 0) ch.mem_vib_speed = @intCast(x);
                if (y != 0) ch.mem_vib_depth = @intCast(y * 4);
                self.doVibrato(ch, tick0);
            },
            fxIdx('I') => { // tremor
                if (param != 0) ch.mem_tremor = param;
                if (!tick0) self.doTremor(ch);
            },
            fxIdx('J') => { // arpeggio — applied in updateVoices via out_freq
                if (param != 0) ch.mem_arp = param;
            },
            fxIdx('K') => {
                self.doVibrato(ch, tick0);
                self.volSlide(ch, param, tick0);
            },
            fxIdx('L') => {
                if (!tick0) self.doTonePorta(ch, self.gParam(ch, 0));
                self.volSlide(ch, param, tick0);
            },
            fxIdx('M') => if (tick0) {
                ch.chan_vol = @min(@as(i32, param), 64);
            },
            fxIdx('N') => self.chanVolSlide(ch, param, tick0),
            fxIdx('O') => {}, // handled at trigger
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
            fxIdx('V') => if (tick0) {
                self.global_vol = @min(@as(i32, param), 128);
            },
            fxIdx('W') => self.globalVolSlide(param, tick0, ch),
            fxIdx('X') => if (tick0) {
                ch.pan = @as(i32, param) >> 2; // 0-255 -> 0-63
            },
            fxIdx('Y') => {}, // panbrello: TODO (rare)
            fxIdx('Z') => {}, // MIDI macros: not applicable
            else => {},
        }
    }

    fn doSpecial(self: *Player, ch: *Channel, raw_param: u8, tick0: bool) void {
        var param = raw_param;
        if (param == 0) param = ch.mem_s else ch.mem_s = param;
        const x = param >> 4;
        const y = param & 0xF;
        switch (x) {
            0x3 => if (tick0) { // vibrato waveform
                ch.vib_waveform = y & 3;
            },
            0x4 => if (tick0) { // tremolo waveform
                ch.trem_waveform = y & 3;
            },
            0x6 => if (tick0) { // tick delay: extend this row
                self.frame_delay += y;
                self.tick_count += y;
            },
            0x8 => if (tick0) { // pan 0-15 -> 0-64
                ch.pan = @divTrunc(@as(i32, y) * 64 + 7, 15);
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
                        self.patloop_this_row = true;
                        // next row = patloop_row (the +1 in the new-row path wraps)
                        self.process_row = ch.patloop_row -% 1;
                    } else {
                        ch.patloop_row = self.row + 1; // anti-infinite-loop bump
                    }
                }
            },
            0xC => if (!tick0 and self.ticks_since_row == y) { // note cut
                ch.vol = 0;
            },
            // 0xD note delay is handled in processRowEffects
            0xE => if (tick0) { // pattern delay (first channel wins)
                if (self.row_count == 0) self.row_count = @as(i32, y) + 1;
            },
            else => {},
        }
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
        if (s.fine == tick0) ch.vol = std.math.clamp(ch.vol + s.delta, 0, MAX_VOL);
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
        if (s.fine == tick0) ch.pan = std.math.clamp(ch.pan - s.delta, 0, 64);
    }

    fn globalVolSlide(self: *Player, param: u8, tick0: bool, ch: *Channel) void {
        const s = volSlideAmount(&ch.mem_gvol_slide, param);
        if (s.fine == tick0) self.global_vol = std.math.clamp(self.global_vol + s.delta, 0, 128);
    }

    fn portaEffect(self: *Player, ch: *Channel, param: u8, tick0: bool, up: bool) void {
        const p = self.portaParam(ch, param);
        const sign: i32 = if (up) 1 else -1;
        switch (p >> 4) {
            0xF => { // fine: x*4 once, on tick0
                if (tick0) self.freqSlide(ch, sign * @as(i32, p & 0xF) * 4, true);
            },
            0xE => { // extra fine: x*1 once, on tick0
                if (tick0) self.freqSlide(ch, sign * @as(i32, p & 0xF), true);
            },
            else => {
                if (!tick0) self.freqSlide(ch, sign * @as(i32, p) * 4, false);
            },
        }
    }

    fn doTonePorta(self: *Player, ch: *Channel, rate: u8) void {
        if (!ch.playing or ch.target_freq == 0 or rate == 0) return;
        const step: i32 = @as(i32, rate) * 4;
        if (ch.freq < ch.target_freq) {
            self.freqSlide(ch, step, false);
            if (ch.freq > ch.target_freq) ch.freq = ch.target_freq;
        } else if (ch.freq > ch.target_freq) {
            self.freqSlide(ch, -step, false);
            if (ch.freq < ch.target_freq) ch.freq = ch.target_freq;
        }
    }

    fn doVibrato(self: *Player, ch: *Channel, tick0: bool) void {
        // old-effects mode: position does not advance on the first tick
        if (tick0 and self.mod.flags.old_effects) return;
        ch.vib_pos +%= ch.mem_vib_speed *% 4;
        // temporary delta applied in updateVoices (out_freq)
    }

    fn doTremor(self: *Player, ch: *Channel) void {
        _ = self;
        const x = (ch.mem_tremor >> 4) + 1;
        const y = (ch.mem_tremor & 0xF) + 1;
        ch.tremor_count += 1;
        if (ch.tremor_on) {
            if (ch.tremor_count >= x) {
                ch.tremor_on = false;
                ch.tremor_count = 0;
            }
        } else {
            if (ch.tremor_count >= y) {
                ch.tremor_on = true;
                ch.tremor_count = 0;
            }
        }
    }

    fn doRetrig(self: *Player, ch: *Channel, param: u8, tick0: bool) void {
        _ = self;
        _ = tick0;
        var p = param;
        if (p != 0) ch.mem_retrig = p else p = ch.mem_retrig;
        const x = p >> 4;
        const y = p & 0xF;
        if (y == 0) return;
        ch.retrig_count += 1;
        if (ch.retrig_count >= y) {
            ch.retrig_count = 0;
            ch.pos = 0;
            ch.reverse = false;
            ch.playing = ch.smp != null;
            ch.vol = switch (x) {
                0, 8 => ch.vol,
                1 => ch.vol - 1,
                2 => ch.vol - 2,
                3 => ch.vol - 4,
                4 => ch.vol - 8,
                5 => ch.vol - 16,
                6 => @divTrunc(ch.vol * 2, 3),
                7 => ch.vol >> 1,
                9 => ch.vol + 1,
                0xA => ch.vol + 2,
                0xB => ch.vol + 4,
                0xC => ch.vol + 8,
                0xD => ch.vol + 16,
                0xE => @divTrunc(ch.vol * 3, 2),
                0xF => ch.vol << 1,
                else => ch.vol,
            };
            ch.vol = std.math.clamp(ch.vol, 0, MAX_VOL);
        }
    }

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

    fn freqSlide(self: *Player, ch: *Channel, slide: i32, fine: bool) void {
        _ = fine;
        ch.freq = slideFreq(self.mod.flags.linear_slides, ch.freq, slide);
    }

    // -------------------------------------------------- per-tick voice update

    fn updateVoices(self: *Player) void {
        for (&self.channels) |*ch| {
            if (!ch.playing) continue;

            var f: i64 = ch.freq;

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
            const uses_vib = ch.cell.fx == fxIdx('H') or ch.cell.fx == fxIdx('U') or
                ch.cell.fx == fxIdx('K') or ch.cell.volcmd == .vibrato;
            if (uses_vib and ch.mem_vib_depth != 0) {
                const raw: i32 = waveValue(ch, ch.vib_waveform, ch.vib_pos); // -64..64
                var delta: i32 = @divTrunc(raw * @as(i32, ch.mem_vib_depth), 64);
                if (ch.cell.fx == fxIdx('U')) delta = @divTrunc(delta, 4); // fine vibrato
                if (self.mod.flags.old_effects) delta = -delta;
                f = slideFreq(self.mod.flags.linear_slides, @intCast(f), delta);
            }

            ch.out_freq = @intCast(std.math.clamp(f, 1, std.math.maxInt(i32)));

            // tremolo: temporary volume delta
            var v: i32 = ch.vol;
            if (ch.cell.fx == fxIdx('R') and ch.mem_trem != 0) {
                ch.trem_pos +%= (ch.mem_trem >> 4) *% 4;
                const raw: i32 = waveValue(ch, ch.trem_waveform, ch.trem_pos);
                v += @divTrunc(raw * @as(i32, ch.mem_trem & 0xF), 32);
            }
            // tremor gate
            if (ch.cell.fx == fxIdx('I') and !ch.tremor_on) v = 0;
            ch.out_vol = std.math.clamp(v, 0, MAX_VOL);
        }
    }

    // ------------------------------------------------------------- mixing

    fn mixSpan(self: *Player, out: []f32) void {
        const frames = out.len / 2;
        const master: f32 = 0.5 *
            (@as(f32, @floatFromInt(self.global_vol)) / 128.0) *
            (@as(f32, @floatFromInt(self.mod.mix_vol)) / 128.0);

        for (&self.channels) |*ch| {
            if (!ch.playing or ch.muted) continue;
            const smp = ch.smp orelse continue;
            if (smp.data.len == 0) continue;

            const vol: f32 = @as(f32, @floatFromInt(ch.out_vol)) / 64.0 *
                @as(f32, @floatFromInt(ch.sample_gvl)) / 64.0 *
                @as(f32, @floatFromInt(ch.chan_vol)) / 64.0 * master;
            if (vol <= 0.0) {
                // still need to advance position
                self.advanceOnly(ch, frames);
                continue;
            }
            // pan separation
            var pan = ch.pan;
            const sep: i32 = self.mod.pan_sep;
            pan = 32 + @divTrunc((pan - 32) * sep, 128);
            const fpan: f32 = @as(f32, @floatFromInt(std.math.clamp(pan, 0, 64))) / 64.0;
            const lvol = vol * (1.0 - fpan);
            const rvol = vol * fpan;

            const inc: u64 = (@as(u64, @intCast(ch.out_freq)) << 32) / self.rate;
            const nch = smp.channels;

            var i: usize = 0;
            while (i < frames) : (i += 1) {
                const idx: usize = @min(@as(usize, @intCast(ch.pos >> 32)), smp.length - 1);
                const frac: f32 = @as(f32, @floatFromInt(@as(u32, @truncate(ch.pos)))) /
                    4294967296.0;
                const idx2 = self.nextIndex(ch, idx);
                if (nch == 1) {
                    const s0: f32 = @floatFromInt(smp.data[idx]);
                    const s1: f32 = @floatFromInt(smp.data[idx2]);
                    const s = (s0 + (s1 - s0) * frac) / 32768.0;
                    out[i * 2] += s * lvol;
                    out[i * 2 + 1] += s * rvol;
                } else {
                    const l0: f32 = @floatFromInt(smp.data[idx * 2]);
                    const l1: f32 = @floatFromInt(smp.data[idx2 * 2]);
                    const r0: f32 = @floatFromInt(smp.data[idx * 2 + 1]);
                    const r1: f32 = @floatFromInt(smp.data[idx2 * 2 + 1]);
                    out[i * 2] += (l0 + (l1 - l0) * frac) / 32768.0 * lvol;
                    out[i * 2 + 1] += (r0 + (r1 - r0) * frac) / 32768.0 * rvol;
                }
                if (!self.advance(ch, inc)) break;
            }
        }
    }

    const LoopInfo = struct { begin: u64, end: u64, pingpong: bool, active: bool };

    fn activeLoop(ch: *const Channel) LoopInfo {
        const smp = ch.smp.?;
        if (smp.flags.sustain and !ch.keyoff) {
            return .{
                .begin = smp.sus_begin,
                .end = smp.sus_end,
                .pingpong = smp.flags.pingpong_sus,
                .active = true,
            };
        }
        if (smp.flags.loop) {
            return .{
                .begin = smp.loop_begin,
                .end = smp.loop_end,
                .pingpong = smp.flags.pingpong,
                .active = true,
            };
        }
        return .{ .begin = 0, .end = smp.length, .pingpong = false, .active = false };
    }

    /// Advance ch.pos by inc (respecting loops). Returns false if the voice ended.
    fn advance(self: *Player, ch: *Channel, inc: u64) bool {
        _ = self;
        const smp = ch.smp.?;
        const lp = activeLoop(ch);
        const end: u64 = lp.end << 32;
        const begin: u64 = lp.begin << 32;
        const total: u64 = @as(u64, smp.length) << 32;

        if (ch.reverse) {
            if (ch.pos >= begin + inc) {
                ch.pos -= inc;
            } else {
                ch.pos = begin + (begin + inc - ch.pos);
                ch.reverse = false;
                if (ch.pos >= end) ch.pos = if (end > 0) end - 1 else 0;
            }
        } else {
            ch.pos += inc;
            if (lp.active and ch.pos >= end) {
                if (lp.pingpong) {
                    const over = ch.pos - end;
                    ch.pos = if (end > over + (1 << 32)) end - over - (1 << 32) else begin;
                    ch.reverse = true;
                    if (ch.pos < begin) ch.pos = begin;
                } else {
                    const span = end - begin;
                    if (span == 0) {
                        ch.playing = false;
                        return false;
                    }
                    ch.pos = begin + (ch.pos - end) % span;
                }
            } else if (ch.pos >= total) {
                ch.playing = false;
                return false;
            }
        }
        return true;
    }

    fn advanceOnly(self: *Player, ch: *Channel, frames: usize) void {
        if (!ch.playing or ch.out_freq <= 0) return;
        const inc: u64 = (@as(u64, @intCast(ch.out_freq)) << 32) / self.rate;
        var i: usize = 0;
        while (i < frames) : (i += 1) {
            if (!self.advance(ch, inc)) return;
        }
    }

    /// index of the "next" sample for interpolation, honoring the active loop
    fn nextIndex(self: *Player, ch: *const Channel, idx: usize) usize {
        _ = self;
        const smp = ch.smp.?;
        const lp = activeLoop(ch);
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

test "note frequencies" {
    // C-5 (internal 61) at c5speed 8363 must be exactly 8363 Hz
    try std.testing.expectEqual(@as(i32, 8363), frequencyFromNote(61, 8363));
    // one octave up doubles
    try std.testing.expectEqual(@as(i32, 16726), frequencyFromNote(73, 8363));
    // A-5 (internal 70) ~ 14063 Hz for 8363 (IT reference table value 14062-14064)
    const a5 = frequencyFromNote(70, 8363);
    try std.testing.expect(a5 >= 14060 and a5 <= 14066);
}
