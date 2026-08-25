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
/// A VALUE NOBODY IS READING — a knob under a bypassed stage (s67).
/// `text_dim` is the LABEL's blue, so dimming a value to it painted the
/// console's lower half one uniform colour: label and value the same
/// ink, row after row, and nothing to tell an address from a number
/// (m64: *"the lower half of the screen is an all-blueish text block"*).
/// This is GREY and darker than the label, so a dead value recedes
/// behind the word that names it instead of merging with it. A STATE
/// row's own word (`BYP`/`ON`) never wears it — that word IS the news.
pub const value_off = Rgb{ .r = 78, .g = 82, .b = 92 };
/// A TABLE'S HEADER ROW (s92) — the MOD face's `LFO SHAPE RATE ...`
/// lines, the RESOLUTION and MACRO headers, the TABLES titles. One step
/// brighter than `text_dim` so a header reads as a header over its
/// rows, and clearly short of `accent_hot`, which stays the SELECTED
/// thing's colour.
pub const table_hdr = Rgb{ .r = 120, .g = 160, .b = 214 };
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
/// M33 — DUET's own four send commands (`a`-`d`) wherever a cell shows
/// one. ONE colour for all four (m64's ruling): the point is not to
/// tell the units apart — the letter does that — it is to say at a
/// glance that this is not IT's `Axx`. Green: nothing else in a cell
/// is, and it is the room's colour on the console's meters.
pub const fx_duet = Rgb{ .r = 120, .g = 230, .b = 170 };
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
pub const row_beat_bg = Rgb{ .r = 9, .g = 15, .b = 28 }; // the beat lift (the TUNE's grid, XII)
// THE MARK (XII): the block is a WASH over whatever the row context
// already painted, never a replacement — so the playhead and the
// cursor bar stay readable straight through a marked block, and the
// tint says "these fields" on a field-granular one. `mark_bg_live` is
// the block that is still following the cursor: the same hue, further
// up, because a block that is still growing is the thing you are
// looking at.
pub const mark_bg = Rgb{ .r = 46, .g = 96, .b = 120 };
pub const MARK_TINT: f32 = 0.42;
pub const MARK_TINT_LIVE: f32 = 0.58;
/// THE MARKERS (XXI.d): a sync marker is an OVERLAY on its cell — a
/// wash over the row context like the mark's, in the amber of the SID
/// badge, so it reads as "a fact about the song here" and never as a
/// selection.
pub const marker_bg = Rgb{ .r = 150, .g = 100, .b = 24 };
pub const MARKER_TINT: f32 = 0.45;

pub const lap_bg = Rgb{ .r = 24, .g = 13, .b = 36 }; // POLY lap start: violet wrap marker
pub const chan_hdr = Rgb{ .r = 70, .g = 110, .b = 170 };
pub const sid_hdr = Rgb{ .r = 255, .g = 196, .b = 96 }; // SID channel badge (warm amber vs the blue PCM scheme)
pub const mode_badge = Rgb{ .r = 255, .g = 196, .b = 96 }; // the header's file-mode chip [IT]/[SWM]/[DUET]/[CO] (s42)
/// The ":03" phrase caption on an SW column header — WHICH SWM pattern
/// that track is standing in. Bright against the amber label, because
/// the number is the payload and the label is the address (m64, s25).
pub const sw_phrase = text_bright;
/// THE PHRASE AXIS (M26). `phrase_end` inks the boundary rule a column
/// wears on the first row its own pattern does not have — dimmer than
/// the dots, because it marks an ABSENCE and must never compete with a
/// row that has content. `phrase_len` inks the `↕NN` chip in the column
/// header: metadata about the column, so it reads quieter than the
/// phrase number, which is the payload.
pub const phrase_end = Rgb{ .r = 40, .g = 62, .b = 96 };
pub const phrase_len = Rgb{ .r = 74, .g = 104, .b = 150 };

// ------------------------------------------------------------ pixels (V3)
pub const BG_TOP = v3(0.004, 0.010, 0.030);
pub const BG_BOT = v3(0.010, 0.026, 0.058);
pub const GLOW_STRIP = v3(0.10, 0.35, 0.80);
pub const CURSOR_GLOW = v3(0.12, 0.40, 0.85);
pub const MOTE = v3(0.05, 0.20, 0.42);

// ------------------------------------------------------ THE LOGO PALETTE
// The two colors the D U E T logo is lerped between (logoview draws the
// mask as ICE at the top fading to PINK at the bottom). They are the
// program's identity, so anything that wants "our colors" takes them
// from here rather than inventing a near-miss: the visualizer bars end
// on the pink, the sample editor's waveform runs the whole ramp.
pub const LOGO_ICE = v3(0.55, 0.85, 1.00);
pub const LOGO_PINK = v3(0.88, 0.42, 1.00);

/// THE WATERMARK (s60, `logoview.drawMark`): how far the logotype is
/// lerped from the page's backdrop toward its own colours where a page
/// has empty room to spare — the cockpit's band under FILES. Two knobs
/// because they do different jobs: the SOLID is the mark's presence,
/// and the GLOW is whether it belongs to the room's light at all. Keep
/// the glow tiny — a filled shape feeding the blur from its interior
/// drifts white (the M11 rule), and a watermark that blooms stops being
/// one. Raise `logo_mark` to make it read from further away.
pub const logo_mark: f32 = 0.13;
pub const logo_mark_glow: f32 = 0.012;
/// ... and how much of the page's WIDTH the mark may span. The band it
/// stands in grows with the terminal, and the logotype would grow with
/// it until a signature had become a poster behind the page — this is
/// the line between the two. Toward 1.0 is the poster.
pub const logo_mark_width: f32 = 0.45;
/// ... and the hard ceiling on pixels-per-mask-pixel, which is the knob
/// that actually decides the mark's CHARACTER. The logotype is an
/// OUTLINE, so its strokes thicken with the scale: at `s = 1` (the
/// `--help` masthead's 1:1) they are hairlines, at 2 they are still a
/// drawn mark, and from 3 up they are slabs — a shape rather than a
/// signature, and the page reads as if it had a background. **m64's
/// eye, s60: cap it at 2** ("I find it can get smaller in such
/// situations by capping s max 2, this looks nice"). Zooming the font
/// out no longer grows the mark past this; it just leaves more air
/// around it.
pub const logo_mark_max_s: f32 = 2.0;
/// ... and the FLOOR, in output pixels of the logotype's ink (s63,
/// m64: *"when it does not fit in the calculated size - let it try the
/// lower sizes, it might fit then"*). Above `s = 1` the mark scales in
/// whole mask pixels; below it, in whole OUTPUT pixels — 7 is the ink's
/// own height, so 6 is one rung down and the last one where the four
/// letters still read as letters rather than a bar of light. A page
/// with less room than this keeps its empty rows: *a page with nothing
/// to spare spares nothing.*
pub const logo_mark_min_px: i32 = 6;

// ------------------------------------------------- visualizer pixels (V3)
pub const VIZ_BAR_LO = v3(0.014, 0.065, 0.38); // bar base: deep blue
pub const VIZ_BAR_HI = LOGO_PINK; // bar tip: the DUET pink
pub const VIZ_TIP = v3(1.00, 0.68, 1.00); // hot 1px tip highlight
pub const VIZ_PEAK = v3(0.62, 0.86, 1.00); // falling peak caps (ice)
pub const VIZ_SLOT = v3(0.014, 0.030, 0.075); // empty bar slot ghost
pub const VIZ_SCOPE = v3(0.55, 0.95, 1.00); // scope beam core
pub const VIZ_SCOPE_GLOW = v3(0.42, 0.16, 0.85); // beam phosphor (violet)
pub const VIZ_BASELINE = v3(0.06, 0.16, 0.38); // baseline / graticule

// --------------------------------- sample-editor waveform (V3, pixels)
// THE WAVE IS THE LOGO (m64's call): its amplitude ramp runs the same
// two colors the logotype is lerped between, ordered by brightness —
// DEEP PINK where the sample is quiet, ICE CYAN at the crests. So a
// waveform reads as loudness at a glance and wears the program's own
// face while doing it.
//
// The markers keep their jobs: LOOP wears the pink at full strength
// (against a darkened wave it still shouts), SUSTAIN the accent blue,
// and the focused one goes near-white — which is the one hue the ramp
// never reaches.
pub const WAVE_SLOT = v3(0.010, 0.022, 0.055); // the box behind the wave
pub const WAVE_BASE = v3(0.05, 0.13, 0.30); // zero line

/// HOW THE WAVE GLOWS — and why it is the EDGE that does it.
///
/// Frame.composite clamps solid+glow PER CHANNEL, so a bright color
/// loses its hue from the top down: ice is (0.55, 0.85, 1.00), and once
/// the glow at a pixel passes ~0.15 both G and B sit at 1.0 together
/// and the crest reads WHITE, not cyan. A filled waveform feeds the
/// blur from every interior pixel at once, and the glow buffer's decay
/// re-seeds each frame (~3.6x in steady state), so the wash gets worse
/// the WIDER the terminal — which is why a small --shot looked right
/// while m64's real window did not.
///
/// So the body barely feeds the buffer and the ENVELOPE EDGE carries
/// the light. That is also how neon works: the tube's edge is the
/// source, the inside is just bright glass.
pub const wave_glow_body: f32 = 0.020; // per interior pixel (keep small)
pub const wave_glow_rim: f32 = 0.045; // per edge pixel, at silence
pub const wave_glow_rim_amp: f32 = 0.110; // ... plus this much at a crest
pub const WAVE_LOOP_BG = v3(0.075, 0.020, 0.095); // loop span wash
pub const WAVE_SUS_BG = v3(0.020, 0.045, 0.090); // sustain span wash
pub const WAVE_MARK = LOGO_PINK; // loop markers
pub const WAVE_MARK_SUS = v3(0.34, 0.72, 1.00); // sustain markers
pub const WAVE_SEAM = v3(1.00, 0.90, 1.00); // the focused marker / splice seam

/// The waveform's amplitude ramp, in TWO independent parts — which is
/// what makes "pink is the darkest, cyan the brightest" literally true
/// instead of approximately:
///
///   HUE walks the logotype's own path, LOGO_PINK -> LOGO_ICE. The
///   straight lerp between them IS the logo's gradient (all three
///   gammas at 1.0); green climbing latest holds the middle on the
///   pink -> lavender -> periwinkle side of it and saves the cyan for
///   crests that earned it.
///
///   BRIGHTNESS rides amplitude on top: WAVE_QUIET of full at silence,
///   full at a crest. This is the contrast knob — lower it and quiet
///   passages sink further into the dark pink.
pub const wave_gamma_r: f32 = 1.0;
pub const wave_gamma_g: f32 = 1.6;
pub const wave_gamma_b: f32 = 0.9;
pub const wave_gamma_v: f32 = 1.0; // the brightness curve
pub const WAVE_QUIET: f32 = 0.22; // how dark silence sits

pub fn waveRamp(q: f32) V3 {
    const t = std.math.clamp(q, 0.0, 1.0);
    const hue = V3{
        .r = LOGO_PINK.r + (LOGO_ICE.r - LOGO_PINK.r) * std.math.pow(f32, t, wave_gamma_r),
        .g = LOGO_PINK.g + (LOGO_ICE.g - LOGO_PINK.g) * std.math.pow(f32, t, wave_gamma_g),
        .b = LOGO_PINK.b + (LOGO_ICE.b - LOGO_PINK.b) * std.math.pow(f32, t, wave_gamma_b),
    };
    return hue.scale(WAVE_QUIET + (1.0 - WAVE_QUIET) * std.math.pow(f32, t, wave_gamma_v));
}

// ------------------------- the I## envelope graph (V3, pixels; I.2c)
// The stroke runs waveRamp by |value| — the same logo ramp the wave
// wears, so a full-level node crests into ice and a quiet one sits in
// the dark pink. The glow rides THE STROKE, never a fill (§ movy).
pub const ENV_NODE = v3(0.62, 0.88, 1.00); // a node's tick mark
pub const env_glow_stroke: f32 = 0.10; // per stroke pixel
pub const env_glow_node: f32 = 0.30; // ... the cursor's node
pub const env_dim: f32 = 0.45; // how far an OFF envelope recedes
pub const ENV_DOT = v3(1.00, 0.96, 0.62); // the LIVE position dot (I.2e)
pub const env_dot_txt = Rgb{ .r = 255, .g = 244, .b = 158 }; // ... its ruler twin ◆
pub const env_glow_dot: f32 = 0.45; // the dot outglows the cursor node

// ---------------- the GENERAL card's envelope SPARKLINES (text; s40)
// A 12-cell `▁▂▄▆█` glance of each envelope's shape, right on the
// card — the graph pages hold the truth, this is the trailer. An OFF
// envelope keeps its shape as a GHOST (the mixer's ghost-bar rule:
// silence still shows the shape, in the furniture colour).
pub const env_spark = accent;
pub const env_spark_ghost = dots;

// -------------------------- labeled SECTION RULES (text; s40, s60)
// `── SETUP ──────` — a page's inner chapters. The rule glyphs are
// furniture (the dots colour, one step below `sep` so the page's own
// frame still outranks them), and since s60 they FADE OUT toward the
// right edge: a hairline that ends in the dark reads as structure
// without drawing a box around anything.
//
// The WORD is ONE colour in every section (s60, m64: *"the coloring
// seems arbitrary ... maybe we can just make the separator colors
// uniform"*). It used to wear the section's own identity — amber for
// SETUP, label blue for FILES — and that is exactly the rule to drop:
// DUET's two identity colours (ICE for the IT half, EMBER for the SID
// half) belong to the ROWS that carry those facts, and a heading
// borrowing one makes a page look coloured by accident instead of by
// law. The hierarchy that remains reads top to bottom: rule glyphs
// (dimmest) < field labels (`chan_hdr`) < section headings (this) <
// the values themselves.
pub const section_rule = dots;
pub const section_hdr = text;

// ------------------------------- THE CPU METER's two thresholds (s64)
//
// The title bar's `CPU nn%` is the audio callback's share of its own
// budget, so the numbers are not taste: **100 % is the dropout line.**
// It turns EMBER at half the budget — where a spare chip or a heavier
// sampling method is still an easy yes — and PINK at three quarters,
// which is the last place a warning is any use.
pub const CPU_WARN_PCT: u16 = 50;
pub const CPU_HOT_PCT: u16 = 75;
/// Where along a rule the fade begins, as a fraction of its length
/// (0 = fading from the label itself, 1 = no fade). The left end stays
/// solid so the word always sits on a real line.
pub const section_fade: f32 = 0.45;

// ------------------- the song screen's DENSITY STRIP (V3, pixels)
//
// The order list's map of what plays where. It began as ANSI shading
// (`·░▒▓`) and moved to the PIXEL layer in session 24 (m64), because
// four glyphs are four steps and a gradient is as many as the eye can
// take — and because a colour can say PCM-or-SID at the same time as
// it says how much, which a shade cannot.
//
// Drawn as the LOWER half of each cell: the strip reads as a lane of
// small blocks, one per order position, rather than as a solid column
// you have to count rows down. The upper half keeps the empty-lane
// colour so the track is visible where nothing plays.
pub const STRIP_SLOT = v3(0.011, 0.022, 0.050); // the lane, unplayed
pub const STRIP_PCM_LO = v3(0.05, 0.17, 0.45); // one note in the pattern
pub const STRIP_PCM_HI = LOGO_ICE; // wall to wall
pub const STRIP_SID_LO = v3(0.26, 0.11, 0.010); // ... and the SID half,
pub const STRIP_SID_HI = v3(1.00, 0.74, 0.28); //     amber like its columns
/// DUST's own third identity (XIII.b+). Its slots are whole SID chips,
/// but on a console that shows SID1..4 and SYN1..4 side by side the two
/// have to be told apart at a glance — so the synth gets a hue of its
/// own rather than a second amber.
pub const STRIP_SYN_LO = v3(0.17, 0.06, 0.32);
pub const STRIP_SYN_HI = v3(0.80, 0.56, 1.00);
/// ... and DUSK's fourth (XIV.b+): the console can show four families
/// side by side now — PCM ice, chip amber, DUST violet — so the
/// wavetable synth wears the hour it is named for, a sunset rose that
/// reads warm beside the violet without drifting into the amber.
pub const STRIP_DUSK_LO = v3(0.26, 0.07, 0.15);
pub const STRIP_DUSK_HI = v3(1.00, 0.52, 0.62);
/// Below 1.0 the low end of the ramp opens up, which is where a sparse
/// pattern lives — the difference between "two notes" and "nothing" is
/// the one this strip most needs to show.
pub const strip_gamma: f32 = 0.55;
pub const strip_glow: f32 = 0.075; // busy sections bloom, quiet ones do not
/// HOW MUCH OF THE DENSITY COLOUR THE UPPER PIXEL GETS — the one knob
/// worth keeping switchable, because it is the whole character of the
/// strip:
///
///   0.0  a HALF BLOCK. The upper pixel keeps the empty-lane colour, so
///        every order position reads as a separate cell you can count.
///   1.0  a FULL BLOCK: one continuous ribbon. The gradient has twice
///        the area to work in and the song's SHAPE reads at a glance —
///        at the cost of not seeing where one position ends.
///   in between: both. Body and a gradient, with a faint seam still
///        marking the rows.
///
/// 0.80 is m64's, dialled in against the three renders: nearly the full
/// ribbon, with just enough darkening at the top of each cell to keep
/// the order positions countable. A list you NAVIGATE has to stay a
/// list, and a map you READ wants the area — this is where both hold.
pub const strip_top: f32 = 0.80;

// ------------------- THE MIXER (M17/I.3b, pixels + text)
//
// The console's meters: one vertical bar per strip in the meter zone,
// PCM ice / SID amber (the density strip's own palette, so the two
// screens speak one colour language), MASTER in the logo's white-ice.
// Glow rides the TOP EDGE of a bar, never its area (the M11 rule —
// a filled shape feeding the blur from its interior drifts white).
pub const MIX_MASTER_LO = v3(0.10, 0.14, 0.28); // master bar, quiet
pub const MIX_MASTER_HI = v3(0.88, 0.95, 1.00); // ... full scale
pub const MIX_CLIP = v3(1.00, 0.16, 0.10); // the honest red
pub const MIX_ADSR = v3(0.62, 0.38, 0.10); // a chip's three envelope minis
/// ... and a SYN strip's one (XIII.b+). It is the SLOT's envelope, so it
/// stays in DUST's own hue — an amber tip on a violet strip would read
/// as a chip, which is the one thing the two colours exist to prevent.
pub const MIX_SYN_ADSR = v3(0.95, 0.66, 1.00);
/// ... and a DUSK strip's (XIV.b+): the software ladder's level, the
/// loudest live instance — in the rose family for the same reason the
/// SYN mini stays violet.
pub const MIX_DUSK_ADSR = v3(1.00, 0.72, 0.78);
pub const mix_glow_top: f32 = 0.32; // the bar's top-edge bloom
pub const mix_glow_clip: f32 = 0.55; // clipping SHOUTS
/// UI meter ballistics: fall per frame (the peaks the audio thread
/// max-accumulates are swap(0)-read, then decay at this rate — fast
/// enough to dance, slow enough to read).
pub const mix_meter_fall: f32 = 0.90;
pub const mix_gamma: f32 = 0.60; // like strip_gamma: open the low end
/// How far a MUTED column's ink recedes toward its paper in the
/// pattern grid (0 = no dim, 1 = invisible). The cursor cell is exempt.
pub const mute_dim: f32 = 0.62;
/// The state words, in the traffic colours every console uses: MUTED
/// is red, SOLO is green (m64) — on the mixer strips, the song
/// screen's table, and the chip titles' saved voice dots.
pub const mute_red = Rgb{ .r = 235, .g = 84, .b = 74 };
pub const solo_green = Rgb{ .r = 92, .g = 224, .b = 128 };

// ------------------- THE BOUNCE (M18/I.4b, the export popup)
//
// The progress bar IS the waveform being born: per-chunk peaks fill
// left to right as mini-columns in the popup's pixel zone. Played
// slots run the tape's violet into the DUET pink; the road ahead is
// the mixer's ghost idea one screen over. Glow rides the column TIPS
// and the sweep head, never the area (the M11 rule).
pub const EXPORT_BAR_LO = v3(0.34, 0.16, 0.60); // the tape, quiet
pub const EXPORT_BAR_HI = v3(1.00, 0.36, 0.86); // ... at full peak
pub const EXPORT_HEAD = v3(0.90, 0.96, 1.00); // the sweep head (logo ice)
pub const export_ghost: f32 = 0.16; // unplayed lane: the shape ahead
pub const export_glow_tip: f32 = 0.55; // envelope tip bloom
pub const export_glow_head: f32 = 0.70; // the head SWEEPS, so it shines
pub const export_gamma: f32 = 0.55; // open quiet passages, meter-style
/// The ghosted full-height bar behind every mixer meter: silence shows
/// the bar's SHAPE, not empty lane. A scale on the bar's own gradient,
/// so the ghost is the meter it will become.
pub const mix_ghost: f32 = 0.13;
/// THE GR METERS (I.3e, the DYN tower): gain reduction HANGS from the
/// top — the classic console needle, upside down on purpose. The comp
/// lane runs orange into the ADSR amber family; the limiter lane runs
/// toward the clip red, because the ceiling is the last word before
/// the honest red itself.
pub const MIX_GR_LO = v3(0.30, 0.14, 0.02); // comp lane, first dB
pub const MIX_GR_HI = v3(1.00, 0.52, 0.10); // ... deep reduction
pub const MIX_GRL_LO = v3(0.28, 0.06, 0.04); // limiter lane, first dB
pub const MIX_GRL_HI = v3(1.00, 0.24, 0.14); // ... leaning on the wall
/// Full-scale of the hanging GR bars, in dB of reduction.
pub const mix_gr_range_db: f32 = 18.0;
/// The hanging bar's bottom-tip bloom (mix_glow_top's twin).
pub const mix_glow_gr: f32 = 0.30;

/// THE SEND FX (M32) — ONE COLOUR PER UNIT, and it is the same colour
/// wherever that unit appears: the thin feed bar beside a strip's
/// meter, the tower's own name, its IN/RETURN meters. Four hues that
/// stay apart at a glance and stay out of the two IDENTITY colours
/// (ice = IT, amber = SID): the echo is cyan, the room green, the
/// chorus violet, the drive the ember-red of something overdriven.
pub const FX_LO = [4]V3{
    v3(0.02, 0.18, 0.22), // DELAY
    v3(0.04, 0.20, 0.10), // REVERB
    v3(0.14, 0.06, 0.26), // CHORUS
    v3(0.26, 0.07, 0.03), // DRIVE
};
pub const FX_HI = [4]V3{
    v3(0.30, 0.95, 1.00),
    v3(0.35, 1.00, 0.55),
    v3(0.72, 0.45, 1.00),
    v3(1.00, 0.45, 0.18),
};
/// The same four as TEXT ink, for the send row values and the tower
/// headings (a colour is never the only channel — the words say it too).
pub const FX_INK = [4]Rgb{
    .{ .r = 90, .g = 220, .b = 235 },
    .{ .r = 105, .g = 225, .b = 140 },
    .{ .r = 180, .g = 130, .b = 240 },
    .{ .r = 240, .g = 130, .b = 80 },
};
/// THE FOUR BLOCKS' WASH (XI.2). Each unit's value band sits on a few
/// percent of its own colour, which is what tells four blocks apart
/// where a separator RULE would have been furniture on a page that
/// already speaks in colour (m64's call, s67 — he asked for the line
/// first and then replaced it with this). Low enough that the text
/// contrast is untouched; high enough that the eye finds the edges.
/// **THE KNOB TO TASTE**, and the one m64 dials: 0.11 read too strong
/// beside the seam above it, so the wash sits here and the rule in the
/// meter zone carries the separation where there is no text to tint.
pub const fx_wash: f32 = 0.07;

pub fn fxBg(u: usize) Rgb {
    return mix(bg, FX_INK[@min(u, FX_INK.len - 1)], fx_wash);
}

/// A send's feed bar is THIN beside the strip's own meter — the same
/// idiom as a chip's three ADSR minis, one lane per unit.
pub const fx_feed_w: i32 = 1;

/// Pixel-space lerp — the V3 twin of `mix` (which works in u8 text
/// colours). t clamps to [0,1].
pub fn mixV3(a: V3, b: V3, t: f32) V3 {
    const s = std.math.clamp(t, 0.0, 1.0);
    return .{
        .r = a.r + (b.r - a.r) * s,
        .g = a.g + (b.g - a.g) * s,
        .b = a.b + (b.b - a.b) * s,
    };
}

/// The strip's colour for a density in 0..1. `q == 0` is the empty lane.
pub fn stripRamp(q: f32, sid: bool) V3 {
    if (q <= 0) return STRIP_SLOT;
    const t = std.math.pow(f32, std.math.clamp(q, 0.0, 1.0), strip_gamma);
    const lo = if (sid) STRIP_SID_LO else STRIP_PCM_LO;
    const hi = if (sid) STRIP_SID_HI else STRIP_PCM_HI;
    return .{
        .r = lo.r + (hi.r - lo.r) * t,
        .g = lo.g + (hi.g - lo.g) * t,
        .b = lo.b + (hi.b - lo.b) * t,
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
