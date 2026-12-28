//! SID-Wizard voice runtime — a faithful Zig port of the player's
//! per-frame instrument machinery (NORMAL player semantics).
//!
//! Source of truth: internal_docs/RESEARCH-SIDWIZARD.md + RESEARCH-SIDWIZARD-DEEP.md
//! (6502-exact pseudocode with player.asm line refs). All counters are u8
//! with wrapping arithmetic and bit7 sign tests, mirroring the 6502; the
//! deliberate carry-flag quirks (WRPITCH detune carry, PW kb-track borrow
//! artifacts) are reproduced, not cleaned up.
//!
//! Layering: SwVoice = one SID voice (CURNOT..ARPSPED state block);
//! SwChip = 3 voices + the per-SID filter/volume state + COMMONREGS.
//! Register writes go through a duck-typed sink (`vwrite(voice,reg,val)` /
//! `write(reg,val)`) so the audio engine and tests plug in equally.
//!
//! The transport (swplayer.zig) and the SID columns of an IT song
//! (swhybrid.zig) drive hardRestart/noteStart/gateOff from row ticks;
//! jam mode (swjam.zig) drives them from key events with the same tick
//! spacing.

const std = @import("std");
const tbl = @import("swtables.zig");
const ins = @import("swinst.zig");

// voice register offsets
const R_FREQ_LO = 0;
const R_FREQ_HI = 1;
const R_PW_LO = 2;
const R_PW_HI = 3;
const R_CTRL = 4;
const R_AD = 5;
const R_SR = 6;

/// Default chord table for standalone .swi playback: a single "return"
/// entry, so arp-column chord calls ($7F) step past their row instead of
/// reading garbage. Real chord data arrives with SWM song import.
pub const DEFAULT_CHORDS = [_]u8{0x7E};

/// `base + 3 * val` the way the big-FX table jumps ($09/$0A/$0B) add it:
/// MULTI3C is `sta tmp / asl / adc tmp / rts` and the caller goes straight
/// on with `adc base`, no `clc` anywhere — so from $80 up the bits that
/// fall off the top come back in as +1. `$09 97` lands on $D6, not $D5
/// (A_Crazy_Xmas plays it).
pub fn tableRow(val: u8, base: u8) u8 {
    const dbl = @as(u16, val) << 1; // asl
    const tri = (dbl & 0xFF) + val + (dbl >> 8); // adc tmp
    return @truncate((tri & 0xFF) + base + (tri >> 8)); // adc base
}

pub const SwVoice = struct {
    inst: ?*const ins.SwInstrument = null,

    // pitch block
    dpitch: u8 = 0, // DPITCH (0..$5F)
    freq_lo: u8 = 0, // FREQLO ghost
    freq_hi: u8 = 0, // FREQHI ghost
    detuner: u8 = 0, // DETUNER — persists across notes (Q-5)

    // waveform/gate
    wf_ghost: u8 = 0, // WFGHOST
    // PTNGATE: $FF gate allowed / $FE masked — and $00 UNTIL THE FIRST
    // NOTE. INITER zeroes the whole variable block and only STRTSND /
    // NGATEON ever write $FF, so a voice that has never started a note
    // has a mask that eats EVERY waveform the table produces. That is
    // what makes a bare instrument select (ins column set, note column
    // empty) on a virgin voice SILENT on the 6502: `and PTNGATE,x` at
    // SEWFARP turns the row's WF byte into $00. Proven on the shipped
    // egblues export with a CPU probe at its SEWFARP ($181D):
    //   A=1A (the instrument's own CTRL byte, read as a WF row) V1=00.
    ptn_gate: u8 = 0,

    // WFTPOS is instrument-relative and INITER zeroes it too — it is NOT
    // WFTABLEPOS until STRTSND sets it. So the same virgin voice walks
    // rows 0/3/6 of the instrument HEADER, not the WF table (the probe's
    // Y=00 then Y=03). The waveforms are masked away by PTNGATE, but the
    // arp and detune columns of those pseudo-rows still reach the pitch.
    wft_pos: u8 = 0, // WFTPOS (instrument-relative)
    arp_scnt: u8 = 0, // ARPSCNT (dec + bit7 test)
    arp_sped: u8 = 0, // ARPSPED (full byte incl. multispeed bits)

    // pulse table
    pw_lo: u8 = 0, // PWLOGHO
    pw_hi: u8 = 0, // PWHIGHO
    pwt_pos: u8 = 0, // PWTPOS
    pweep_cnt: u8 = 0, // PWEEPCNT (counts UP, survives note start)
    pkbd_trk: u8 = 0, // PKBDTRK

    // envelope: what the voice's AD and SR registers hold (SIDG, the ghost
    // registers every player for two and more SIDs has)
    ad: u8 = 0,
    sr: u8 = 0,

    // vibrato / slide / portamento
    slidevib: u8 = 0, // SLIDEVIB ($00/$10/$20/$30 vib, $81/$82 slide, >=$83 porta)
    freqmod_lo: u8 = 0, // FREQMODL
    freqmod_hi: u8 = 0, // FREQMODH
    videl_cnt: u8 = 0, // VIDELCNT (delay counter or amp increment)
    vib_frequ: u8 = 0, // VIBFREQU (= 2 * rate)
    vibra_cnt: u8 = 0, // VIBRACNT

    // chord
    cur_chord: u8 = 0, // CURCHORD
    chord_pos: u8 = 0, // CHORDPOS (absolute index into chip.chords)

    // Q-1: carry state left for WRPITCH's un-normalized `adc DETUNER`
    wr_carry: bool = false,

    /// How many SIDs the player this voice belongs to was built for.
    /// Only the pitch lookup cares: an arp index past FREQTBL's 96 notes
    /// reads the player's own SEQ_FX code, and that code moves with
    /// CHN_AMOUNT (swtables.SEQFX). Set once at init; 1 unless told.
    sid_amount: u8 = 1,

    /// `lda (PLAYERZP),y`: the instrument's own byte, or past its end
    /// whatever the C64 has in memory there (SwChip.read).
    inline fn ib(self: *const SwVoice, chip: *const SwChip, i: u8) u8 {
        return chip.read(self.inst.?, i);
    }

    // ---------------------------------------------------- note lifecycle

    /// HRGTOFF (player.asm 1568-1586): gate off + HR-ADSR taken from the
    /// UPCOMING note's instrument (which may differ from self.inst);
    /// staccato variant parks the oscillator on $18. Returns true when
    /// the chain must be skipped entirely this frame (staccato rts path).
    pub fn hardRestartWith(
        self: *SwVoice,
        upcoming: *const ins.SwInstrument,
        w: anytype,
        voice: u8,
    ) bool {
        self.ptn_gate = 0xFE;
        self.wf_ghost &= 0xFE;
        self.writeSr(w, voice, upcoming.byte(ins.OFF_HR_SR));
        self.writeAd(w, voice, upcoming.byte(ins.OFF_HR_AD));
        if (upcoming.byte(ins.OFF_CTRL) & 4 != 0) { // staccato HR type
            self.wf_ghost = 0x18;
            w.vwrite(voice, R_CTRL, 0x18);
            return true;
        }
        return false;
    }

    /// STRTSND (1820-2054). `note` is the SW note value 1..$5F; the
    /// instrument octave shift and the orderlist transpose are added
    /// here (both 2's-complement byte adds). `ins_selected` = an
    /// instrument number appeared in this row (forces PW/filter table
    /// resets by masking ctrl bits 6/7). Writes FREQ-HI (conditionally),
    /// SR, AD — the caller runs INSPTFX and then writeWaveOnly() (the
    /// 6502 order: STRTSND -> INSPTFX -> WRWFGHO). No table row executes
    /// on the note-start frame.
    pub fn noteStart(
        self: *SwVoice,
        chip: *SwChip,
        w: anytype,
        voice: u8,
        note: u8,
        transpose: u8,
        instrument: *const ins.SwInstrument,
        ins_selected: bool,
    ) void {
        self.inst = instrument;
        self.dpitch = note +% instrument.data[ins.OFF_OCTAVE] +% transpose;
        const mask: u8 = if (ins_selected) 0x3F else 0xFF;
        const ctrl_m = instrument.byte(ins.OFF_CTRL) & mask;
        self.slidevib = ctrl_m & 0x30; // vibrato type; cancels slide

        if (ctrl_m & 8 != 0) { // 1st-frame waveform (test-bit start)
            // `ldy DPITCH,x / lda FREQTBH,y`: the WHOLE byte. A note
            // shifted below C-1 wraps to $80-$FF and reads on past the
            // table (only the arp's index is masked, ABSPTCH)
            w.vwrite(voice, R_FREQ_HI, tbl.freqHi(self.dpitch, self.sid_amount));
            self.wf_ghost = instrument.byte(ins.OFF_FRAME1_WF);
        }
        self.wft_pos = ins.WF_TABLE;
        self.ptn_gate = 0xFF;
        self.arp_scnt = 0xFF; // note-frame-1 marker (multispeed skip)
        self.arp_sped = instrument.byte(ins.OFF_ARP_SPEED);

        // SETVIB0 + SETVIB1 (2890-2894)
        self.videl_cnt = instrument.byte(ins.OFF_VIB_DELAY);
        self.setVibr(instrument.byte(ins.OFF_VIB));

        self.cur_chord = instrument.byte(ins.OFF_DEF_CHORD);
        self.chord_pos = chip.chordBase(self.cur_chord);

        if (ctrl_m & 0x40 == 0) { // PW table reset
            self.pwt_pos = instrument.byte(ins.OFF_PW_PTR);
        }
        if (ctrl_m & 0x80 == 0) { // filter reset / controller arbitration
            chip.filterArbitrate(voice, instrument);
        }
        self.writeSr(w, voice, instrument.byte(ins.OFF_SR));
        self.writeAd(w, voice, instrument.byte(ins.OFF_AD));
    }

    pub fn writeAd(self: *SwVoice, w: anytype, voice: u8, val: u8) void {
        self.ad = val;
        w.vwrite(voice, R_AD, val);
    }
    pub fn writeSr(self: *SwVoice, w: anytype, voice: u8, val: u8) void {
        self.sr = val;
        w.vwrite(voice, R_SR, val);
    }

    /// SMALFX2/3/5/6: one nibble of the envelope. Where the OTHER nibble
    /// comes from depends on the player: on one SID it is the instrument's
    /// (`ldy #3 / jsr SETINBH`), so `$5x` then `$6x` undoes the `$5x`; with
    /// two and more SIDs the ghost registers exist and it is the register's
    /// (`lda SIDG.SR,x / jsr SETNIBH`), so the two add up.
    pub fn envNibble(self: *SwVoice, w: anytype, voice: u8, fx: u8) void {
        const x = fx & 0x0F;
        const ghost = self.sid_amount > 1;
        const inst_ = self.inst orelse if (ghost) &ins.DEAD_RAM else return;
        const ad = if (ghost) self.ad else inst_.byte(ins.OFF_AD);
        const sr = if (ghost) self.sr else inst_.byte(ins.OFF_SR);
        switch (fx >> 4) {
            0x2 => self.writeAd(w, voice, (ad & 0x0F) | (x << 4)), // attack
            0x3 => self.writeAd(w, voice, (ad & 0xF0) | x), // decay
            0x5 => self.writeSr(w, voice, (sr & 0x0F) | (x << 4)), // sustain
            0x6 => self.writeSr(w, voice, (sr & 0xF0) | x), // release
            else => {},
        }
    }

    /// WRWFGHO alone (LEGATOO / end-of-tick-2 paths).
    pub fn writeWaveOnly(self: *const SwVoice, w: anytype, voice: u8) void {
        w.vwrite(voice, R_CTRL, self.wf_ghost);
    }

    /// NGATEOF (3117-3175) — the release path.
    pub fn gateOff(self: *SwVoice, chip: *SwChip, voice: u8) void {
        const inst_ = self.inst orelse {
            self.ptn_gate = 0xFE;
            self.wf_ghost &= 0xFE;
            return;
        };
        const p_wf = inst_.byte(ins.OFF_GATEOFF_WF);
        if (p_wf != 0) {
            // gate NOT cleared — release delegated to the table rows (Q-2)
            self.wft_pos = p_wf;
        } else {
            self.ptn_gate = 0xFE;
            self.wf_ghost &= 0xFE;
        }
        const p_pw = inst_.byte(ins.OFF_GATEOFF_PW);
        if (p_pw != 0) self.pwt_pos = p_pw;
        const p_fl = inst_.byte(ins.OFF_GATEOFF_FLT);
        if (p_fl != 0 and chip.flt_ctrl == voice) chip.flt_posi = p_fl;
    }

    /// NGATEON (3111-3115): re-attack from current envelope level.
    pub fn gateOn(self: *SwVoice) void {
        self.ptn_gate = 0xFF;
        self.wf_ghost |= 1;
    }

    // -------------------------------------------------- vibrato helpers

    /// SETVIBR/SETVAMP/SETFMOD (2893-2941): byte = rate lo-nibble,
    /// amplitude hi-nibble. Phase seed depends on current vibrato type
    /// (slidevib $00/$10 -> rate/2, $20 -> rate, $30 -> 0).
    pub fn setVibr(self: *SwVoice, byte_: u8) void {
        const f: u8 = byte_ & 0x0F;
        self.vib_frequ = f *% 2;
        var seed: u8 = f;
        if (self.slidevib < 0x20) seed = f / 2;
        if (self.slidevib == 0x30) seed = 0;
        self.vibra_cnt = seed;
        self.setFmod((byte_ & 0xF0) >> 1); // amp*8 -> setFmod halves to amp*4
    }

    /// SETFMOD (2915-2941): calculated depth/speed — FREQMOD =
    /// freq16(a/2 + carry + DPITCH − 107) via the EXPTABH overlay.
    pub fn setFmod(self: *SwVoice, a: u8) void {
        if (a == 0) {
            self.freqmod_lo = 0;
            self.freqmod_hi = 0;
            return;
        }
        const c: u8 = a & 1;
        const half = a >> 1;
        const sum = @as(u16, half) + self.dpitch + c; // adc DPITCH (8-bit wrap)
        var idx: u8 = @truncate(sum);
        if (idx > 203) idx = 203; // clamp (2927-2936)
        if (idx < tbl.EXPTRESHOLD) {
            self.freqmod_lo = tbl.exptabH(idx, self.sid_amount);
            self.freqmod_hi = 0;
        } else {
            self.freqmod_lo = tbl.freqLo(idx - tbl.EXPTRESHOLD, self.sid_amount);
            self.freqmod_hi = tbl.freqHi(idx - tbl.EXPTRESHOLD, self.sid_amount);
        }
    }

    inline fn freq16(self: *const SwVoice) u16 {
        return (@as(u16, self.freq_hi) << 8) | self.freq_lo;
    }
    inline fn setFreq16(self: *SwVoice, v: u16) void {
        self.freq_lo = @truncate(v);
        self.freq_hi = @truncate(v >> 8);
    }
    inline fn fmod16(self: *const SwVoice) u16 {
        return (@as(u16, self.freqmod_hi) << 8) | self.freqmod_lo;
    }

    /// VIBSLIDE (2085-2171): vibrato / slides / portamento, mutating the
    /// FREQLO/HI accumulator (a later pitch-yielding WF row overwrites it).
    fn vibSlide(self: *SwVoice) void {
        const sv = self.slidevib;
        if (sv == 0x81) { // slide up — exact FREQMOD per frame
            self.setFreq16(self.freq16() +% self.fmod16());
            return;
        }
        if (sv == 0x82) { // slide down
            self.setFreq16(self.freq16() -% self.fmod16());
            return;
        }
        if (sv >= 0x83) { // portamento toward DPITCH (steps FREQMOD+1)
            const target: u16 =
                (@as(u16, tbl.freqHi(self.dpitch, self.sid_amount)) << 8) |
                tbl.freqLo(self.dpitch, self.sid_amount); // unmasked, as STRTSND's
            const cur = self.freq16();
            const fm: u32 = self.fmod16();
            if (target >= cur) {
                // PORTAUP `sbc FREQMOD / bcc PORTEND`, C=1: a distance
                // EQUAL to the speed borrows nothing, so it still steps,
                // and ADDFREQ's carry makes the step FREQMOD+1 — one PAST
                // the note. The next frame comes back down onto it.
                if (@as(u32, target - cur) < fm) {
                    self.setFreq16(target); // snap on reach/overshoot
                } else {
                    self.setFreq16(cur +% @as(u16, @truncate(fm + 1)));
                }
            } else {
                // PORTADN `adc FREQMOD / bcc SUBFREQ`, C=0: here equal
                // DOES carry — the way down snaps where the way up steps
                if (@as(u32, cur - target) <= fm) {
                    self.setFreq16(target);
                } else {
                    self.setFreq16(cur -% @as(u16, @truncate(fm + 1)));
                }
            }
            return;
        }
        // vibrato types
        if (sv == 0x00) {
            // INCVIBR: amplitude ramps by videl_cnt (= inst byte 6) per frame
            const grown = @as(u16, self.freqmod_lo) + self.videl_cnt;
            self.freqmod_lo = @truncate(grown);
            if (grown > 0xFF) self.freqmod_hi +%= 1; // unbounded (quirk)
        } else {
            // NORMVIB: delay ins[6]+1 frames, then stays negative
            if (self.videl_cnt & 0x80 == 0) {
                self.videl_cnt -%= 1;
                return; // no vibrato during the delay
            }
        }
        // DOVIBRA (2145-2159): triangle straight into the accumulator
        var cnt = self.vibra_cnt;
        if (cnt == 0) cnt = self.vib_frequ;
        cnt -%= 1;
        self.vibra_cnt = cnt;
        if (@as(u16, cnt) * 2 < self.vib_frequ) {
            self.setFreq16(self.freq16() +% self.fmod16());
        } else {
            self.setFreq16(self.freq16() -% self.fmod16());
        }
    }

    // ------------------------------------------------------ pulse table

    /// SETPWID (2332-2394). Runs gate-independent, every chain entry.
    fn pulseProg(self: *SwVoice, chip: *const SwChip, w: anytype, voice: u8) void {
        const b = self.pwt_pos;
        const cmd = self.ib(chip, b);
        if (cmd < 0x80) { // sweep row [dur, delta, kbtrack]
            if (cmd == self.pweep_cnt) {
                self.pwAdvanceFrom(chip, b);
            } else {
                self.pweep_cnt +%= 1;
                const param = self.ib(chip, b +% 1);
                if (param >= 0x80) self.pw_hi -%= 1; // sign extension
                const r = @as(u16, self.pw_lo) + param;
                self.pw_lo = @truncate(r);
                if (r > 0xFF) self.pw_hi +%= 1;
            }
        } else if (cmd == 0xFE) { // jump [FE, target] (instrument-relative)
            const target = self.ib(chip, b +% 1);
            if (target != b) { // self-jump = hold forever
                if (self.ib(chip, target) < 0x80) {
                    self.pwt_pos = target; // sweep target: starts next frame
                    self.pweep_cnt = 0;
                } else if (self.ib(chip, target) != 0xFE and self.ib(chip, target) != 0xFF) {
                    self.pwSetRow(chip, target); // set target executes THIS frame
                } else {
                    // degenerate jump-to-jump/end: 6502 stores it as a set
                    self.pwSetRow(chip, target);
                }
            }
        } else if (cmd != 0xFF) { // set row $80..$FD
            self.pwSetRow(chip, b);
        }
        // else $FF end: hold, output continues

        // output stage (2376-2394) — every entry; PW kb-track applied at
        // the register only, with 6502 borrow semantics (Q-quirks)
        var hi: u8 = self.pw_hi;
        var c_after = false;
        if (self.pkbd_trk != 0) {
            const s = @as(u16, self.pkbd_trk) + self.dpitch;
            const c1: u8 = if (s > 0xFF) 1 else 0;
            const yk: u8 = @truncate(s);
            // `lda EXPTABH,y / sbc EXPTABH-1,y` with a FULL byte index:
            // a pulse row's third column is whatever byte the table walk
            // landed on, so this reaches past the tables into the player's
            // code (ramos.swt holds PKBDTRK $FF on a voice with DPITCH 0).
            const sub = @as(i16, tbl.exptabH(yk, self.sid_amount)) -
                tbl.exptabHPrev(yk, self.sid_amount) - (1 - c1);
            const c2: u8 = if (sub >= 0) 1 else 0;
            const d: u8 = @bitCast(@as(i8, @truncate(sub)));
            const sum = @as(u16, self.pw_hi) + d + c2;
            hi = @truncate(sum);
            c_after = sum > 0xFF;
        }
        w.vwrite(voice, R_PW_HI, hi);
        w.vwrite(voice, R_PW_LO, self.pw_lo);
        self.wr_carry = c_after; // Q-1: skip-tick carry into WRPITCH
    }

    fn pwSetRow(self: *SwVoice, chip: *const SwChip, b: u8) void {
        self.pw_hi = self.ib(chip, b) & 0x7F; // 7 bits, not a nibble
        self.pw_lo = self.ib(chip, b +% 1);
        self.pwAdvanceFrom(chip, b);
    }

    fn pwAdvanceFrom(self: *SwVoice, chip: *const SwChip, b: u8) void {
        self.pkbd_trk = self.ib(chip, b +% 2); // col3 read on row completion only
        self.pwt_pos = b +% 3;
        self.pweep_cnt = 0;
    }

    // ---------------------------------------------------- WF-arp table

    /// WFARPTB (2396-2537). One decrement per chain entry; a table step
    /// only on underflow. Sets wr_carry per the documented paths (Q-1).
    fn wfArp(self: *SwVoice, chip: *SwChip) void {
        self.arp_scnt -%= 1;
        if (self.arp_scnt & 0x80 == 0) return; // hold tick: no table access
        self.arp_scnt = self.arp_sped & 0x3F;

        var guard: u8 = 0;
        rdwfrow: while (guard < 96) : (guard += 1) { // re-entered by chord-return
            var y = self.wft_pos;
            var wf = self.ib(chip, y);
            if (wf == 0xFF) { // table end: park (cmp #$FE left C=1)
                self.wr_carry = true;
                return;
            }
            if (wf == 0xFE) { // jump
                const target = self.ib(chip, y +% 1);
                if (target & 0x80 != 0) { // halt parked on the $FE row
                    self.wr_carry = true;
                    return;
                }
                // target row executes fully in the SAME step; its WF byte
                // is stored blindly (no $FE/$FF/repeat re-dispatch — 2429)
                self.wft_pos = target;
                y = target;
                wf = self.ib(chip, y);
                self.wf_ghost = wf & self.ptn_gate;
            } else if (wf >= 0x10) {
                self.wf_ghost = wf & self.ptn_gate; // SEWFARP
            } else {
                self.arp_scnt = wf; // per-row speed override; WF untouched
            }

            // SETJARP: arp + detune columns
            const arp = self.ib(chip, y +% 1);
            if (arp == 0x7F) { // chord call — row does NOT advance
                self.detuner = self.ib(chip, y +% 2); // unconditional (Q-3)
                var c = chip.chordByte(self.chord_pos);
                if (c == 0x7E) { // return from chord
                    self.chord_pos = chip.chordBase(self.cur_chord);
                    self.wft_pos +%= 3;
                    continue :rdwfrow; // next WF row, same step
                }
                if (c == 0x7F) { // loop chord
                    self.chord_pos = chip.chordBase(self.cur_chord);
                    c = chip.chordByte(self.chord_pos);
                }
                self.chord_pos +%= 1;
                self.pitchRel(c); // chord entries are DPITCH-relative
                return;
            }
            const det = self.ib(chip, y +% 2);
            if (det != 0xFF) self.detuner = det;
            self.wft_pos = y +% 3;

            // NORMARP pitch dispatch
            if (arp == 0x80) { // NOP: pitch untouched (cmp equal -> C=1)
                self.wr_carry = true;
                return;
            }
            if (arp < 0x80 or arp >= 0xE0) {
                self.pitchRel(arp); // relative up / down (2's compl)
            } else {
                self.wr_carry = false; // absolute (bcc -> C=0)
                self.pitchIdx(arp & 0x7F);
            }
            return;
        }
    }

    fn pitchRel(self: *SwVoice, rel: u8) void {
        const sum = @as(u16, rel) + self.dpitch;
        self.wr_carry = sum > 0xFF; // carry-out of the 8-bit adc survives
        self.pitchIdx(@as(u8, @truncate(sum)) & 0x7F);
    }

    fn pitchIdx(self: *SwVoice, idx: u8) void {
        self.freq_lo = tbl.freqLo(idx, self.sid_amount);
        self.freq_hi = tbl.freqHi(idx, self.sid_amount);
    }

    /// WRPITCH + WRWFGHO (2539-2606): the every-entry register tail.
    fn writePitchWave(self: *SwVoice, w: anytype, voice: u8) void {
        // no CLC before adc DETUNER — wr_carry is whatever the path left
        const sum = @as(u16, self.freq_lo) + self.detuner +
            @as(u16, @intFromBool(self.wr_carry));
        const hi = @as(u16, self.freq_hi) + @as(u16, @intFromBool(sum > 0xFF));
        w.vwrite(voice, R_FREQ_LO, @truncate(sum));
        w.vwrite(voice, R_FREQ_HI, @truncate(hi));
        w.vwrite(voice, R_CTRL, self.wf_ghost);
        // C after WRPITCH's `adc #0` on the hi byte — the next multispeed
        // voice in the sub-call chain inherits it (MULCNTP has no C ops).
        self.wr_carry = hi > 0xFF;
    }

    // ----------------------------------------------------- chain entries

    /// Full CNTPLAY chain (ticks >= 3 / no-new-note frames).
    pub fn tickFull(self: *SwVoice, chip: *SwChip, w: anytype, voice: u8) void {
        if (self.inst == null) return;
        self.vibSlide();
        if (chip.flt_ctrl == voice) chip.filterProg(self);
        self.pulseProg(chip, w, voice);
        self.wfArp(chip);
        self.writePitchWave(w, voice);
    }

    /// The instrument the chain runs over for ONE call — the 6502's
    /// PLAYERZP, which every chain entry recomputes from CURINS and no
    /// entry keeps. It only ever differs from `self.inst` on a voice that
    /// has not started a note: HRENDER and MULCNTP index INSPT without
    /// testing CURINS for zero, and INSPT[0] == INSPT[1], so those two
    /// entries run over instrument 1 while `self.inst` is still null.
    /// Scratch on the 6502, so it is put back here too — leaving it would
    /// hand every OTHER path (small-FX, vibrato-amp FX) an instrument the
    /// track never selected.
    inline fn withChain(self: *SwVoice, chain: ?*const ins.SwInstrument) ?*const ins.SwInstrument {
        const prev = self.inst;
        if (chain) |c| self.inst = c;
        return prev;
    }

    /// HR-phase frames with a pending note: only the (old) WF table runs
    /// (HRENDER -> jmp WFARPTB, 1614-1621). `chain` = PLAYERZP; HRENDER
    /// reaches WFARPTB WITHOUT the CNTPLAY guard, so a virgin voice runs
    /// this over instrument 0 (= instrument 1) — see withChain.
    pub fn tickTablesOnly(
        self: *SwVoice,
        chip: *SwChip,
        w: anytype,
        voice: u8,
        chain: ?*const ins.SwInstrument,
    ) void {
        const prev = self.withChain(chain);
        defer self.inst = prev;
        if (self.inst == null) return;
        self.wfArp(chip);
        self.writePitchWave(w, voice);
    }

    /// Multispeed sub-call (MULCNTP 1292-1327): skipped on a note's first
    /// frame; chain entry chosen by the instrument's arp-speed bits
    /// (bit7 filter+pulse+wf, bit6 pulse+wf, else wf only). Unguarded
    /// like HRENDER — `chain` carries CURINS's instrument, zero or not.
    pub fn tickMulti(
        self: *SwVoice,
        chip: *SwChip,
        w: anytype,
        voice: u8,
        chain: ?*const ins.SwInstrument,
    ) void {
        if (self.arp_scnt & 0x80 != 0) return; // note frame-1 marker
        const prev = self.withChain(chain);
        defer self.inst = prev;
        const inst_ = self.inst orelse return;
        const b7 = inst_.byte(ins.OFF_ARP_SPEED);
        if (b7 & 0x80 != 0) {
            if (chip.flt_ctrl == voice) chip.filterProg(self);
            self.pulseProg(chip, w, voice);
        } else if (b7 & 0x40 != 0) {
            self.pulseProg(chip, w, voice);
        }
        self.wfArp(chip);
        self.writePitchWave(w, voice);
    }
};

// ------------------------------------------------------------------ chip

pub const SwChip = struct {
    voices: [3]SwVoice = @splat(.{}),

    // per-SID filter/volume state (self-mod vars in the 6502)
    flt_ctrl: u8 = NO_CONTROLLER, // controller voice 0..2, or sentinel
    flt_posi: u8 = 0, // FLTPOSI (offset into the controller's instrument)
    cwep_cnt: u8 = 0, // CWEPCNT (survives take-over — quirk)
    ckbd_trk: u8 = 0, // CKBDTRK
    ctf_hi: u8 = 0, // CTFHGHO
    ctf_lo: u8 = 0, // CTFLGHO (low 3 bits of 11-bit cutoff)
    reso_nib: u8 = 0, // RESONIB (resonance << 4)
    flt_band: u8 = 0, // FLTBAND ($D418 hi-nibble band bits)
    fswitch: u8 = 0, // FSWITCH ($D417 low nibble routing)
    flshift: u8 = 0, // FLSHIFT (BigFX $1C)
    main_vol: u8 = 0x0F,

    // chord data (song-level; default = single "return" for bare .swi)
    chords: []const u8 = &DEFAULT_CHORDS,
    chord_bases: []const u8 = &.{}, // chord number -> index into chords

    /// WHAT STANDS BEHIND AN INSTRUMENT (s180). A table position is a byte
    /// offset from the instrument's base and nothing on the 6502 checks it
    /// against the instrument's size: select a SHORTER instrument on a row
    /// without a note and the running tables keep the longer one's offsets,
    /// so the player reads on into whatever SID-Maker laid down next. That
    /// is defined memory, and tunes play it: the instruments follow each
    /// other (data + the restored $FF, the names dropped), then the chord
    /// table, then TEMPOTBL — the live tempo pairs and the programs. These
    /// slices are that chain; the transport sets them, `read` walks it.
    ///
    /// Two banks because the jam plays two (the S## pool, the module's
    /// W##); each is its own chain. An instrument in neither (an audition
    /// slot) has nothing behind it.
    banks: [2][]const ins.SwInstrument = .{ &.{}, &.{} },
    tempo: []const u8 = &.{},

    pub const NO_CONTROLLER: u8 = 0x0F;

    /// NOBODY RENDERS (XXXV.4): two slots changed places, and a voice goes on
    /// reading the instrument it reads.
    pub fn repoint(self: *SwChip, a: *const ins.SwInstrument, b: *const ins.SwInstrument) void {
        for (&self.voices) |*v| v.inst = ins.repointed(ins.SwInstrument, v.inst, a, b);
    }

    /// inst[i] as the player reads it, `i` a full byte.
    pub inline fn read(self: *const SwChip, inst: *const ins.SwInstrument, i: u8) u8 {
        if (i <= inst.size) return inst.byte(i);
        return self.readPast(inst, i);
    }

    /// The walk down the chain. Past TEMPOTBL come the subtunes' orderlist
    /// POINTERS, whose values depend on the address the tune was exported
    /// to: a module cannot answer that, so the table ends there ($FF). No
    /// tune of the 145 in ultimon's kit reads that far.
    fn readPast(self: *const SwChip, inst: *const ins.SwInstrument, i: u8) u8 {
        if (inst == &ins.DEAD_RAM) return 0;
        const at = @intFromPtr(inst);
        for (self.banks) |bank| {
            const base = @intFromPtr(bank.ptr);
            if (at < base or at >= base + bank.len * @sizeOf(ins.SwInstrument)) continue;
            var k = (at - base) / @sizeOf(ins.SwInstrument);
            // the file ends at its last filled slot (THE SLOT LAW): the
            // blank rest of the bank is DUET's, not the tune's memory
            var n = bank.len;
            while (n > k + 1 and bank[n - 1].isBlank()) n -= 1;
            var off: usize = i;
            while (k < n) : (k += 1) {
                if (off <= bank[k].size) return bank[k].byte(@intCast(off));
                off -= @as(usize, bank[k].size) + 1;
            }
            if (off < self.chords.len) return self.chords[off];
            off -= self.chords.len;
            if (off < self.tempo.len) return self.tempo[off];
            break;
        }
        return 0xFF;
    }

    /// CHDPTRLO[chord]. **Chord 0 is a real pointer, and not chord 1's.**
    /// SID-Maker lays the chord pointers straight behind the tempo
    /// programs' (packdepack.inc: "pointer 0 & 1 not be set"), so entry 0
    /// is the byte the tempo table left there: where the program AFTER the
    /// last one would start, the pairs' workspace included — 8 on one SID
    /// with no programs. An instrument whose default chord is 0, or a
    /// `$70`, plays the chord table from THAT entry. No tempo table (the
    /// hybrid, the jam: IT owns their time) = the table's start, as chord 1.
    pub fn chordBase(self: *const SwChip, chord: u8) u8 {
        if (chord == 0) {
            const pairs = 2 + 6 * @as(usize, self.voices[0].sid_amount);
            var n = self.tempo.len;
            while (n > pairs and self.tempo[n - 1] < 0x80) n -= 1;
            return @truncate(n);
        }
        if (chord < self.chord_bases.len) return self.chord_bases[chord];
        // SID-Wizard 1.1-1.7 allowed more chords than 1.9's 32, and the
        // exported table has a pointer for each
        var n: usize = 1;
        for (self.chords, 0..) |b, k| {
            if (b != 0x7E and b != 0x7F) continue;
            n += 1;
            if (n == chord) return @truncate(k + 1);
        }
        return 0;
    }
    /// CHORDS[pos]: past the table the tempo table follows (see `banks`),
    /// and its bytes are chord entries like any other.
    pub fn chordByte(self: *const SwChip, pos: u8) u8 {
        if (pos < self.chords.len) return self.chords[pos];
        const off = pos - self.chords.len;
        if (off < self.tempo.len) return self.tempo[off];
        return 0x7E; // beyond both: behave as chord-return
    }

    /// Filter arbitration at note start (1931-2009): decided by the FIRST
    /// byte of the instrument's filter table.
    pub fn filterArbitrate(self: *SwChip, voice: u8, instrument: *const ins.SwInstrument) void {
        const y = instrument.byte(ins.OFF_FLT_PTR);
        const first = self.read(instrument, y);
        const bit = @as(u8, 1) << @intCast(voice);
        if (first == 0x00) { // passive: routed, doesn't control
            self.fswitch |= bit;
        } else if (first == 0xFF) { // unfiltered instrument
            if (self.flt_ctrl == voice) self.flt_posi = y; // park on the $FF
            self.fswitch &= ~bit;
        } else { // take over filter control
            self.flt_ctrl = voice;
            self.flt_posi = y;
            self.fswitch |= bit;
        }
    }

    /// flprog (2218-2303) — runs inside the CONTROLLER voice's chain.
    fn filterProg(self: *SwChip, v: *SwVoice) void {
        const b = self.flt_posi;
        const cmd = v.ib(self, b);
        if (cmd < 0x80) { // sweep [dur, delta, col3] — 11-bit cutoff math
            if (cmd == self.cwep_cnt) {
                self.fltAdvanceFrom(v, b);
            } else {
                self.cwep_cnt +%= 1;
                const param = v.ib(self, b +% 1);
                var carry: u8 = 0;
                if (param >= 0x80) {
                    const t = @as(u16, self.ctf_lo) + (param | 0xF8);
                    carry = if (t > 0xFF) 1 else 0;
                    self.ctf_lo = @as(u8, @truncate(t)) & 7;
                } else {
                    const t = self.ctf_lo + (param & 7);
                    carry = if (t >= 8) 1 else 0;
                    self.ctf_lo = t & 7;
                }
                const hiadd: u8 = @bitCast(@as(i8, @bitCast(param)) >> 3); // asr 3
                self.ctf_hi = self.ctf_hi +% hiadd +% carry;
            }
        } else if (cmd == 0xFE) { // jump
            const target = v.ib(self, b +% 1);
            if (target != b) { // self-jump = rest
                if (v.ib(self, target) < 0x80) {
                    self.flt_posi = target;
                    self.cwep_cnt = 0;
                } else {
                    self.fltSetRow(v, target); // set target executes now
                }
            }
        } else if (cmd != 0xFF) { // set row $80..$FD
            self.fltSetRow(v, b);
        }
    }

    fn fltSetRow(self: *SwChip, v: *SwVoice, b: u8) void {
        const cmd = v.ib(self, b);
        self.flt_band = cmd & 0x70; // band bits -> $D418 hi-nibble
        self.reso_nib = cmd << 4; // resonance -> $D417 hi-nibble
        self.ctf_hi = v.ib(self, b +% 1);
        self.ctf_lo = 0;
        self.fltAdvanceFrom(v, b);
    }

    fn fltAdvanceFrom(self: *SwChip, v: *SwVoice, b: u8) void {
        const c3 = v.ib(self, b +% 2);
        if (c3 >= 0x80 and c3 < 0x90) {
            self.fswitch = c3 & 0x0F; // absolute override (whole nibble)
            self.ckbd_trk = 0;
        } else {
            self.ckbd_trk = c3;
        }
        self.flt_posi = b +% 3;
        self.cwep_cnt = 0;
    }

    /// COMMONREGS (1085-1141): the common-register write-out. Call once
    /// per player call, after all voices.
    pub fn writeCommon(self: *SwChip, w: anytype) void {
        w.write(0x17, self.fswitch | self.reso_nib);
        w.write(0x18, self.main_vol | self.flt_band);
        var a: u8 = 0;
        var carry: u8 = 0;
        if (self.ckbd_trk != 0 and self.flt_ctrl < 3) {
            const ctrl = &self.voices[self.flt_ctrl];
            const s = @as(u16, self.ckbd_trk) + ctrl.dpitch;
            carry = if (s > 0xFF) 1 else 0; // index-add carry chains onward
            // full-byte index again (FLTKBTRK is a filter row's column),
            // so which image it lands in depends on the chip count
            a = tbl.exptabH(@truncate(s), ctrl.sid_amount);
        }
        const s2 = @as(u16, a) + self.ctf_hi + carry;
        const s3 = @as(u16, @as(u8, @truncate(s2))) + self.flshift +
            @as(u16, if (s2 > 0xFF) 1 else 0);
        w.write(0x16, @truncate(s3));
        w.write(0x15, self.ctf_lo);
    }
};

// ------------------------------------------------------------------ tests

const CaptureSink = struct {
    regs: [32]u8 = @splat(0),
    writes: usize = 0,
    pub fn vwrite(self: *CaptureSink, voice: u8, reg: u8, val: u8) void {
        self.regs[voice * 7 + reg] = val;
        self.writes += 1;
    }
    pub fn write(self: *CaptureSink, reg: u8, val: u8) void {
        self.regs[reg] = val;
        self.writes += 1;
    }
};

const testfiles = @import("testfiles.zig");

test "note start writes ADSR + frame-1 waveform, tables start next frame" {
    const inst_ = try testfiles.instrument(std.testing.allocator, "bass-drum");
    var chip = SwChip{};
    var sink = CaptureSink{};

    const note: u8 = 0x30 + 12; // something mid-range; octave shift lands it low
    chip.voices[0].noteStart(&chip, &sink, 0, note, 0, &inst_, true);
    chip.voices[0].writeWaveOnly(&sink, 0);
    // frame1 waveform (ctrl bit3 set on bass-drum) written to CTRL
    try std.testing.expectEqual(inst_.byte(ins.OFF_FRAME1_WF), sink.regs[R_CTRL]);
    try std.testing.expectEqual(inst_.byte(ins.OFF_AD), sink.regs[R_AD]);
    try std.testing.expectEqual(inst_.byte(ins.OFF_SR), sink.regs[R_SR]);
    // dpitch = note + octave shift (-36)
    try std.testing.expectEqual(note -% 36, chip.voices[0].dpitch);
    // WF table parked at row 0, first-frame marker set
    try std.testing.expectEqual(@as(u8, ins.WF_TABLE), chip.voices[0].wft_pos);
    try std.testing.expectEqual(@as(u8, 0xFF), chip.voices[0].arp_scnt);

    // next frame: full chain — WF row 0 must land waveform + real pitch
    chip.voices[0].tickFull(&chip, &sink, 0);
    chip.writeCommon(&sink);
    const wf0 = inst_.wfTable()[0];
    try std.testing.expectEqual(wf0[0], sink.regs[R_CTRL]); // $81 noise+gate
    try std.testing.expect(sink.regs[R_FREQ_HI] != 0 or sink.regs[R_FREQ_LO] != 0);
}

fn expectGateOffRedirects(inst: *const ins.SwInstrument) !void {
    var chip = SwChip{};
    var sink = CaptureSink{};
    chip.voices[0].noteStart(&chip, &sink, 0, 0x20, 0, inst, true);
    chip.voices[0].tickFull(&chip, &sink, 0);
    chip.voices[0].gateOff(&chip, 0);
    try std.testing.expectEqual(inst.byte(ins.OFF_GATEOFF_WF), chip.voices[0].wft_pos);
    try std.testing.expectEqual(@as(u8, 0xFF), chip.voices[0].ptn_gate); // gate NOT masked
}

test "gate off with gate-off pointers redirects tables, keeps gate (Q-2)" {
    const bell = try testfiles.instrument(std.testing.allocator, "bell-glassy");
    try std.testing.expect(bell.byte(ins.OFF_GATEOFF_WF) != 0); // SID-Wizard saved it so
    try expectGateOffRedirects(&bell);
    var inst = try testfiles.instrument(std.testing.allocator, "bass-drum");
    for (1..inst.wfTable().len + 1) |row| { // the end mark is a target, too
        inst.data[ins.OFF_GATEOFF_WF] = @intCast(ins.WF_TABLE + 3 * row);
        try expectGateOffRedirects(&inst);
    }
}

test "gate off: every one of SID-Wizard's instruments with a WF gate-off pointer" {
    const gpa = std.testing.allocator;
    var walk = try testfiles.ALL_INS.open(gpa);
    defer walk.close();
    var found: usize = 0;
    while (try walk.next()) |f| {
        defer gpa.free(f.bytes);
        const inst = try ins.parseSwiFile(f.bytes);
        if (inst.byte(ins.OFF_GATEOFF_WF) == 0) continue;
        found += 1;
        try expectGateOffRedirects(&inst);
    }
    try std.testing.expect(found > 0);
}

// The vibrato rate nibble is a PERIOD, not a speed: SETVIBR loads
// VIBFREQU = 2*rate and DOVIBRA counts it down, so a BIGGER rate is a
// LONGER cycle — a SLOWER vibrato, the opposite of every other "rate" on
// the header. m64 caught the SWI editor's hint line claiming the reverse;
// this is the arithmetic that hint now reports, driven straight through
// VIBSLIDE with no tables in the way.
test "vibrato rate is a PERIOD: 2*rate frames a cycle, so LOWER is faster" {
    var rate: u8 = 1;
    while (rate <= 15) : (rate += 1) {
        var v = SwVoice{};
        v.slidevib = 0x10; // vibrato type 1 (normal/delayed)...
        v.videl_cnt = 0xFF; // ...with the delay already served
        v.setVibr(rate); // amplitude nibble 0: FREQMOD set by hand below
        v.freqmod_lo = 0x10; // small enough that 15 frames cannot wrap
        v.setFreq16(0x8000);

        // which way the pitch went, frame by frame
        var dir: [64]bool = undefined;
        var prev = v.freq16();
        for (&dir) |*d| {
            v.vibSlide();
            const now = v.freq16();
            d.* = now > prev;
            prev = now;
        }
        // skip the partial run the phase seed lands us in, then measure a
        // WHOLE one: that is the half-period, and it is `rate` frames
        var i: usize = 1;
        while (i < dir.len and dir[i] == dir[0]) : (i += 1) {}
        try std.testing.expect(i < dir.len); // it does turn around
        var run: usize = 1;
        while (i + run < dir.len and dir[i + run] == dir[i]) : (run += 1) {}
        try std.testing.expectEqual(@as(usize, rate), run);
    }

    // ... and rate 0 is not "infinitely fast": VIBFREQU 0 never reloads
    // the counter, so DOVIBRA takes the subtract branch every frame and
    // the pitch only walks down. No swing at all.
    var v = SwVoice{};
    v.slidevib = 0x10;
    v.videl_cnt = 0xFF;
    v.setVibr(0x00);
    v.freqmod_lo = 0x10;
    v.setFreq16(0x8000);
    var prev = v.freq16();
    var frame: usize = 0;
    while (frame < 256) : (frame += 1) {
        v.vibSlide();
        const now = v.freq16();
        try std.testing.expect(now < prev);
        prev = now;
    }
}

test "pulse sweep row: N adds over N+1 frames, then col3 loads" {
    // synthetic instrument: set-row then a 3-tick sweep, empty filter table
    var body: [64]u8 = @splat(0);
    body[ins.OFF_PW_PTR] = 0x14; // pw table start
    body[ins.OFF_FLT_PTR] = 0x1B; // filter table start (empty: sits on term)
    // WF table at $10: one row then end
    body[0x10] = 0x41;
    body[0x11] = 0x00;
    body[0x12] = 0x00;
    body[0x13] = 0xFF; // wf terminator (= pw_ptr - 1)
    // PW: set $800, then sweep 3 x +$10, then end
    body[0x14] = 0x88;
    body[0x15] = 0x00;
    body[0x16] = 0x00;
    body[0x17] = 0x03;
    body[0x18] = 0x10;
    body[0x19] = 0x07; // col3 kb-track (loaded after sweep completes)
    body[0x1A] = 0xFF; // pw terminator (= flt_ptr - 1)
    const size: u8 = 0x1B; // filter table = just the size byte (-> $FF restored)
    body[size] = size;
    const inst_ = try ins.parseBody(body[0 .. @as(usize, size) + 1], "SYNTH   ");

    var chip = SwChip{};
    var sink = CaptureSink{};
    var v = &chip.voices[0];
    v.noteStart(&chip, &sink, 0, 0x20, 0, &inst_, true);
    v.tickFull(&chip, &sink, 0); // frame 1: set row -> PW $800, advance
    try std.testing.expectEqual(@as(u8, 0x08), v.pw_hi);
    try std.testing.expectEqual(@as(u8, 0x00), v.pw_lo);
    v.tickFull(&chip, &sink, 0); // sweep add 1
    v.tickFull(&chip, &sink, 0); // sweep add 2
    v.tickFull(&chip, &sink, 0); // sweep add 3
    try std.testing.expectEqual(@as(u8, 0x30), v.pw_lo); // 3 * $10
    try std.testing.expectEqual(@as(u8, 0x00), v.pkbd_trk); // col3 not yet
    v.tickFull(&chip, &sink, 0); // counter==dur -> advance, col3 loads
    try std.testing.expectEqual(@as(u8, 0x30), v.pw_lo); // no 4th add
    try std.testing.expectEqual(@as(u8, 0x07), v.pkbd_trk);
}

test "portamento: a distance equal to the speed steps past the note going up, snaps going down" {
    // PORTAUP's `sbc FREQMOD / bcc PORTEND` borrows only when the note is
    // CLOSER than the speed; ADDFREQ then adds FREQMOD plus its carry.
    // PORTADN's `adc` carries on equality, so the two directions differ.
    var v = SwVoice{};
    v.slidevib = 0x83;
    v.dpitch = 58; // A-440
    const target: u16 = (@as(u16, tbl.freqHi(58, 1)) << 8) | tbl.freqLo(58, 1);
    v.freqmod_lo = 0x40;

    v.setFreq16(target - 0x41); // one more than the speed: lands exactly
    v.vibSlide();
    try std.testing.expectEqual(target, v.freq16());

    v.setFreq16(target - 0x40); // EQUAL: one past it ...
    v.vibSlide();
    try std.testing.expectEqual(target + 1, v.freq16());
    v.vibSlide(); // ... and back down on the next frame
    try std.testing.expectEqual(target, v.freq16());

    v.setFreq16(target - 0x3F); // closer than the speed: snaps
    v.vibSlide();
    try std.testing.expectEqual(target, v.freq16());

    v.setFreq16(target + 0x40); // the way down snaps on equality
    v.vibSlide();
    try std.testing.expectEqual(target, v.freq16());
    v.setFreq16(target + 0x41);
    v.vibSlide();
    try std.testing.expectEqual(target, v.freq16());
}

/// A minimal instrument for the memory tests: `size` bytes of `fill`
/// behind a header whose tables all start at $10.
fn memInst(size: u8, fill: u8, name: *const [ins.NAME_LEN]u8) ins.SwInstrument {
    var i = ins.SwInstrument{ .data = @splat(0xFF), .size = size, .name = name.* };
    @memset(i.data[0..size], fill);
    return i;
}

test "a read past an instrument's end walks on: the next ones, the chords, the tempo table" {
    var bank = [_]ins.SwInstrument{
        memInst(0x14, 0x11, "ONE     "),
        memInst(0x13, 0x22, "TWO     "),
        ins.blankInstrument(), // an empty slot IN the file: its bytes count
        memInst(0x15, 0x44, "FOUR    "),
        ins.blankInstrument(), // ... and past the last filled one: not there
        ins.blankInstrument(),
    };
    bank[1].data[0] = 0x2A; // a landmark at TWO's first byte
    var chip = SwChip{ .banks = .{ &bank, &.{} }, .chords = &.{ 0x00, 0x07, 0x7F }, .tempo = &.{ 0x86, 0x83 } };
    const one = &bank[0];

    try std.testing.expectEqual(@as(u8, 0x11), chip.read(one, 0x13)); // its own last byte
    try std.testing.expectEqual(@as(u8, 0xFF), chip.read(one, 0x14)); // its terminator
    try std.testing.expectEqual(@as(u8, 0x2A), chip.read(one, 0x15)); // TWO, right behind it
    try std.testing.expectEqual(@as(u8, 0xFF), chip.read(one, 0x15 + 0x13)); // TWO's terminator
    try std.testing.expectEqual(bank[2].data[0], chip.read(one, 0x15 + 0x14)); // the blank in the file

    // from the LAST instrument: the chords, then the tempo table, then nothing
    const four = &bank[3];
    try std.testing.expectEqual(@as(u8, 0x00), chip.read(four, 0x16));
    try std.testing.expectEqual(@as(u8, 0x7F), chip.read(four, 0x18));
    try std.testing.expectEqual(@as(u8, 0x86), chip.read(four, 0x19));
    try std.testing.expectEqual(@as(u8, 0x83), chip.read(four, 0x1A));
    try std.testing.expectEqual(@as(u8, 0xFF), chip.read(four, 0x1B));

    // an instrument in no bank (an audition slot) has nothing behind it
    const lone = memInst(0x14, 0x11, "LONE    ");
    try std.testing.expectEqual(@as(u8, 0xFF), chip.read(&lone, 0x15));
}

test "a pulse sweep left standing runs on into the next instrument's bytes" {
    // Perpetual_Motion's case: the running position is past the newly
    // selected instrument's end, and the row it finds there is the NEXT
    // instrument's. Parking on $FF held the pulse for the whole note.
    var bank = [_]ins.SwInstrument{ memInst(0x14, 0x00, "SHORT   "), memInst(0x20, 0x00, "NEXT    ") };
    bank[1].data[3] = 0x88; // set the pulse to $8 40
    bank[1].data[4] = 0x40;
    var chip = SwChip{ .banks = .{ &bank, &.{} } };
    var sink = CaptureSink{};
    const v = &chip.voices[0];
    v.inst = &bank[0];
    v.pwt_pos = 0x15 + 3;
    v.pulseProg(&chip, &sink, 0);
    try std.testing.expectEqual(@as(u8, 0x08), sink.regs[R_PW_HI]);
    try std.testing.expectEqual(@as(u8, 0x40), sink.regs[R_PW_LO]);
    try std.testing.expectEqual(@as(u8, 0x15 + 6), v.pwt_pos);
}

test "chord 0 starts where the tempo pointers left off, and chords run on into TEMPOTBL" {
    const mod = @import("swmod.zig");
    const chords = [_]u8{ 0x00, 0x04, 0x07, 0x7F, 0x00, 0x05, 0x7E, 0x00, 0x03, 0x0C, 0x7F };
    var bases: [mod.MAX_CHORDS]u8 = undefined;
    mod.computeChordBases(&chords, &bases);
    var tempo: [8 + 4]u8 = @splat(0x86);
    @memcpy(tempo[8..], &[_]u8{ 0x06, 0x85, 0x04, 0x83 });
    var chip = SwChip{ .chords = &chords, .chord_bases = &bases, .tempo = tempo[0..8] };

    try std.testing.expectEqual(@as(u8, 0), chip.chordBase(1));
    try std.testing.expectEqual(@as(u8, 4), chip.chordBase(2));
    try std.testing.expectEqual(@as(u8, 7), chip.chordBase(3));
    try std.testing.expectEqual(@as(u8, chords.len), chip.chordBase(4)); // behind the last one
    try std.testing.expectEqual(@as(u8, 0x86), chip.chordByte(chords.len)); // = TEMPOTBL
    try std.testing.expectEqual(@as(u8, 0x7E), chip.chordByte(chords.len + 8));

    try std.testing.expectEqual(@as(u8, 8), chip.chordBase(0)); // no programs: the pairs' 8
    chip.tempo = &tempo;
    try std.testing.expectEqual(@as(u8, 12), chip.chordBase(0)); // behind two programs
    tempo[11] = 0x03; // an unterminated tail starts no program
    try std.testing.expectEqual(@as(u8, 10), chip.chordBase(0));

    // no tempo table behind it (the hybrid, the jam): chord 1's start
    chip.tempo = &.{};
    try std.testing.expectEqual(@as(u8, 0), chip.chordBase(0));
    try std.testing.expectEqual(@as(u8, 0x7E), chip.chordByte(chords.len));
}

test "a table jump's times three keeps the 6502's carries" {
    try std.testing.expectEqual(@as(u8, 0x10), tableRow(0, 0x10));
    try std.testing.expectEqual(@as(u8, 0x1F), tableRow(5, 0x10));
    try std.testing.expectEqual(@as(u8, 0x10 + 0x7E * 3 - 0x100 + 1), tableRow(0x7E, 0x10)); // the sum carries
    try std.testing.expectEqual(@as(u8, 0xD6), tableRow(0x97, 0x10)); // the asl carries
    // $FF: asl -> $FE C=1; + $FF + 1 -> $FE C=1; + $10 + 1 -> $0F
    try std.testing.expectEqual(@as(u8, 0x0F), tableRow(0xFF, 0x10));
}

test "a pitch below the table reads on past it, on the first frame and as a portamento target" {
    var inst = ins.defaultInstrument();
    inst.data[ins.OFF_OCTAVE] = 0xE8; // two octaves down
    var chip = SwChip{};
    var sink = CaptureSink{};
    const v = &chip.voices[0];
    v.noteStart(&chip, &sink, 0, 0x0D, 0, &inst, true); // C-2 - 24 = $F5
    try std.testing.expectEqual(@as(u8, 0xF5), v.dpitch);
    try std.testing.expectEqual(tbl.freqHi(0xF5, 1), sink.regs[R_FREQ_HI]);
    try std.testing.expect(tbl.freqHi(0xF5, 1) != tbl.freqHi(0x75, 1)); // what a mask would read

    v.slidevib = 0x83;
    v.freqmod_hi = 0x7F; // legato's speed: there in one step or two
    v.vibSlide();
    v.vibSlide();
    try std.testing.expectEqual(tbl.freqLo(0xF5, 1), v.freq_lo);
    try std.testing.expectEqual(tbl.freqHi(0xF5, 1), v.freq_hi);
}

test "a chord number past SID-Wizard 1.9's 32 finds its chord" {
    const mod = @import("swmod.zig");
    var chords: [80]u8 = undefined; // forty chords of two bytes
    for (&chords, 0..) |*b, k| b.* = if (k & 1 == 0) @intCast(k / 2) else 0x7F;
    var bases: [mod.MAX_CHORDS]u8 = undefined;
    mod.computeChordBases(&chords, &bases);
    const chip = SwChip{ .chords = &chords, .chord_bases = &bases };
    try std.testing.expectEqual(@as(u8, 62), chip.chordBase(32));
    try std.testing.expectEqual(@as(u8, 64), chip.chordBase(33));
    try std.testing.expectEqual(@as(u8, 78), chip.chordBase(40));
    try std.testing.expectEqual(@as(u8, 80), chip.chordBase(41)); // behind the last
    try std.testing.expectEqual(@as(u8, 0), chip.chordBase(42));
}

test "an envelope small FX keeps the instrument's other nibble on one SID, the register's on two" {
    const inst = memInst(0x14, 0x77, "SEVENS  ");
    var sink = CaptureSink{};
    for ([_]u8{ 1, 2 }) |sids| {
        var v = SwVoice{ .inst = &inst, .sid_amount = sids };
        v.writeAd(&sink, 0, 0x77);
        v.writeSr(&sink, 0, 0x77);
        v.envNibble(&sink, 0, 0x5A); // sustain A ...
        try std.testing.expectEqual(@as(u8, 0xA7), sink.regs[R_SR]);
        v.envNibble(&sink, 0, 0x62); // ... then release 2
        try std.testing.expectEqual(@as(u8, if (sids == 1) 0x72 else 0xA2), sink.regs[R_SR]);
        v.envNibble(&sink, 0, 0x21);
        v.envNibble(&sink, 0, 0x3B);
        try std.testing.expectEqual(@as(u8, if (sids == 1) 0x7B else 0x1B), sink.regs[R_AD]);
    }
}
