//! Theme — oldschool sci-fi: ice blue & white on black. One place to retune.
//!
//! Two color spaces: `Rgb` (u8) for text cells, `V3` (linear float) for the
//! pixel/glow layer. movy has no bold/underline — emphasis is done purely
//! with color.

const std = @import("std");
const movy = @import("movy");

pub const Rgb = movy.core.types.Rgb;
pub const V3 = movy.color.V3;
pub const v3 = movy.color.v3;

// ------------------------------------------------------------- text (Rgb)
pub const bg = Rgb{ .r = 0, .g = 0, .b = 0 };
pub const header_bg = Rgb{ .r = 3, .g = 10, .b = 26 };

pub const text = Rgb{ .r = 168, .g = 208, .b = 248 };
pub const text_dim = Rgb{ .r = 88, .g = 126, .b = 180 };
pub const text_bright = Rgb{ .r = 236, .g = 246, .b = 255 };
pub const accent = Rgb{ .r = 86, .g = 168, .b = 255 };
pub const accent_hot = Rgb{ .r = 150, .g = 224, .b = 255 };
pub const accent_pink = Rgb{ .r = 224, .g = 128, .b = 255 }; // special markers (SW legato "L=")
pub const pink_dim = Rgb{ .r = 158, .g = 98, .b = 192 }; // special note values (===/^^^/~~~)
pub const sep = Rgb{ .r = 46, .g = 90, .b = 148 };

// pattern cell classes
pub const note_col = Rgb{ .r = 236, .g = 246, .b = 255 };
pub const ins_col = Rgb{ .r = 120, .g = 200, .b = 255 };
pub const vol_col = Rgb{ .r = 140, .g = 180, .b = 240 };
pub const fx_col = Rgb{ .r = 100, .g = 150, .b = 220 };
pub const dots = Rgb{ .r = 46, .g = 74, .b = 118 };
pub const rownum = Rgb{ .r = 88, .g = 126, .b = 180 };
pub const rownum_beat = Rgb{ .r = 150, .g = 200, .b = 255 };

pub const cursor_bg = Rgb{ .r = 188, .g = 226, .b = 255 };
pub const cursor_bg_blink = Rgb{ .r = 96, .g = 140, .b = 190 };
pub const cursor_fg = Rgb{ .r = 4, .g = 12, .b = 28 };
pub const playhead_bg = Rgb{ .r = 10, .g = 28, .b = 58 };
pub const playhead_sid_bg = Rgb{ .r = 7, .g = 38, .b = 40 }; // SID playhead: teal-green twin
pub const playhead_echo_bg = Rgb{ .r = 10, .g = 22, .b = 44 }; // IT clock crossing SW tracks: dim blue echo
pub const cursor_row_bg = Rgb{ .r = 13, .g = 32, .b = 66 }; // full-row bar under the edit cursor
pub const cursor_row_bg_sid = Rgb{ .r = 17, .g = 23, .b = 36 }; // ...dimmed/grayed over SID channels
pub const row_beat_bg = Rgb{ .r = 9, .g = 15, .b = 28 }; // every 4th row, faint lift
pub const lap_bg = Rgb{ .r = 24, .g = 13, .b = 36 }; // POLY lap start: violet wrap marker
pub const chan_hdr = Rgb{ .r = 70, .g = 110, .b = 170 };
pub const sid_hdr = Rgb{ .r = 255, .g = 196, .b = 96 }; // SID channel badge (warm amber vs the blue PCM scheme)

// ------------------------------------------------------------ pixels (V3)
pub const BG_TOP = v3(0.004, 0.010, 0.030);
pub const BG_BOT = v3(0.010, 0.026, 0.058);
pub const GLOW_STRIP = v3(0.10, 0.35, 0.80);
pub const CURSOR_GLOW = v3(0.12, 0.40, 0.85);
pub const MOTE = v3(0.05, 0.20, 0.42);

// ------------------------------------------------- visualizer pixels (V3)
pub const VIZ_BAR_LO = v3(0.014, 0.065, 0.38); // bar base: deep blue
pub const VIZ_BAR_HI = v3(0.88, 0.42, 1.00); // bar tip: the DUET pink
pub const VIZ_TIP = v3(1.00, 0.68, 1.00); // hot 1px tip highlight
pub const VIZ_PEAK = v3(0.62, 0.86, 1.00); // falling peak caps (ice)
pub const VIZ_SLOT = v3(0.014, 0.030, 0.075); // empty bar slot ghost
pub const VIZ_SCOPE = v3(0.55, 0.95, 1.00); // scope beam core
pub const VIZ_SCOPE_GLOW = v3(0.42, 0.16, 0.85); // beam phosphor (violet)
pub const VIZ_BASELINE = v3(0.06, 0.16, 0.38); // baseline / graticule

// --------------------------------- sample-editor waveform (V3, pixels)
// The wave itself is the page's ice; the LOOP wears the DUET pink it
// wears everywhere else (markers, ruler, the '═' span) and SUSTAIN the
// plain accent blue, so which window a marker belongs to is a color,
// not a label to read.
pub const WAVE_SLOT = v3(0.010, 0.022, 0.055); // the box behind the wave
pub const WAVE_LO = v3(0.03, 0.09, 0.52); // quiet: deep blue
pub const WAVE_HI = v3(1.00, 0.60, 0.98); // crest: light pink
pub const WAVE_BASE = v3(0.05, 0.13, 0.30); // zero line
pub const WAVE_LOOP_BG = v3(0.075, 0.020, 0.095); // loop span wash
pub const WAVE_SUS_BG = v3(0.020, 0.045, 0.090); // sustain span wash
pub const WAVE_MARK = v3(0.88, 0.42, 1.00); // loop markers
pub const WAVE_MARK_SUS = v3(0.34, 0.72, 1.00); // sustain markers
pub const WAVE_SEAM = v3(1.00, 0.82, 1.00); // the focused marker / splice seam

/// The waveform's amplitude ramp, WAVE_LO -> WAVE_HI. Per-channel power
/// curves rather than a straight lerp: between a deep blue and a light
/// pink a straight RGB line crosses a muddy grey middle, which is the
/// lesson the visualizer bars learned first (vizview.barRamp). Red
/// climbs late so quiet passages stay blue, blue climbs early so the
/// whole ramp stays saturated. Retune these three exponents.
pub const wave_gamma_r: f32 = 2.0;
pub const wave_gamma_g: f32 = 2.6;
pub const wave_gamma_b: f32 = 0.70;

pub fn waveRamp(q: f32) V3 {
    const t = std.math.clamp(q, 0.0, 1.0);
    return .{
        .r = WAVE_LO.r + (WAVE_HI.r - WAVE_LO.r) * std.math.pow(f32, t, wave_gamma_r),
        .g = WAVE_LO.g + (WAVE_HI.g - WAVE_LO.g) * std.math.pow(f32, t, wave_gamma_g),
        .b = WAVE_LO.b + (WAVE_HI.b - WAVE_LO.b) * std.math.pow(f32, t, wave_gamma_b),
    };
}

// ----------------------------- pattern-grid pulses ('g' cycles, V3)
pub const PULSE_BEAT = v3(0.55, 0.20, 0.75); // beat thump: pink wash
pub const PULSE_NOTE = v3(0.16, 0.45, 0.95); // PCM note flash: ice
pub const PULSE_NOTE_SID = v3(0.85, 0.50, 0.12); // SID/SW note flash: amber

// ------------------------ pattern-grid pulse PAPER mode (text cells, Rgb)
// The pixel pulses live UNDER the glyph grid, so they only shine through
// the gaps between cells. PAPER mode inks them into the text background
// itself (ZX slang: ink = glyph, paper = the cell behind it). These are
// the envelope-peak targets the playhead bars lerp toward — dark enough
// that the ink stays readable at full slam.
pub const paper_beat = Rgb{ .r = 92, .g = 28, .b = 104 }; // thump peak: deep magenta
pub const paper_note = Rgb{ .r = 22, .g = 74, .b = 142 }; // PCM flash peak: ice
pub const paper_note_sid = Rgb{ .r = 138, .g = 82, .b = 20 }; // SID/SW flash peak: amber

// ---------------------------------------- HALO rasterbar (text layer)
// HALO mode makes the pulse band read as ONE continuous background
// across pixel gaps and glyph cells: the text boxes reconstruct the
// pixel pulses' light from the SAME V3 colors and live envelopes, in
// movy's own color space (V3.toRgb is clamp*255 — no gamma anywhere).
// The weights fold in the glow buffer's steady-state gain (decay 0.72
// re-seeded every frame ≈ x2 at the line after blur). Retune here.
pub const halo_thump_up: f32 = 0.45; // line above the playhead
pub const halo_thump_down: f32 = 0.60; // line below (the pixel halo is bottom-heavy)
pub const halo_flash_center: f32 = 1.40; // a column's own transport row
pub const halo_flash_side: f32 = 0.55; // the lines flanking it

/// base + light, clamped and quantized exactly like Frame.composite —
/// the text layer's version of what the pixel path does with glow.
pub fn addLight(base: Rgb, light: V3) Rgb {
    return V3.fromRgb(base).add(light).toRgb();
}

/// Text-cell lerp (u8 space) — the pixel layer has V3.lerp; this is the
/// same move for ink/paper colors. t clamps to [0,1].
pub fn mix(a: Rgb, b: Rgb, t: f32) Rgb {
    const tc = std.math.clamp(t, 0.0, 1.0);
    return .{
        .r = mixByte(a.r, b.r, tc),
        .g = mixByte(a.g, b.g, tc),
        .b = mixByte(a.b, b.b, tc),
    };
}

fn mixByte(a: u8, b: u8, t: f32) u8 {
    const af: f32 = @floatFromInt(a);
    const bf: f32 = @floatFromInt(b);
    return @intFromFloat(af + (bf - af) * t + 0.5);
}
