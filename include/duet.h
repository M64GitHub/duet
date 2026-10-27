/*
 * duet.h — libduet, the DUET engine as a C library (block XXI.e).
 *
 * DUET is an Impulse Tracker–compatible tracker with real SID (reSID)
 * channels and two native SID synths; libduet is its engine — the
 * formats (.it, the SID-Wizard modules .swm/.sws/.swt/.swq, the .zon
 * project), the two players, the chips, the synths, the mixer, the
 * bounce. Bytes in, samples out: the library opens no file, creates no
 * thread, prints nothing.
 *
 * The shape is libopenmpt's where the verbs exist, so a player or a
 * plugin that speaks libopenmpt is a rename away:
 *
 *   duet_song   *song = duet_song_open(bytes, len, "tune.it", NULL, NULL, &err);
 *   duet_engine *eng  = duet_engine_new(song, 48000, NULL);
 *   duet_engine_play(eng);
 *   while ((n = duet_engine_render_f32(eng, buf, 4096)) > 0) ...   // 0 once ended
 *   duet_engine_free(eng); duet_song_free(song);
 *
 * THE THREADING CONTRACT: exactly ONE thread calls the render verbs.
 * ONE other thread may call the VALUE verbs beside it — the transport,
 * the loop, mute/solo, the keyboard, position, the event ring: each is
 * an atomic the render thread takes at its next span head. The
 * STRUCTURAL verbs — duet_engine_new/free/rebuild and the duet_song_*
 * setters — require that no render is running and none starts until
 * they return. The library is otherwise not thread-safe.
 *
 * THE CHUNK LAW: a register write between two calls lands on the exact
 * instant the calls met at — samples, SID chips, DUST and DUSK alike.
 * `duet --render` uses 4096-frame chunks, and a bounce in the same
 * chunks reproduces it byte for byte (examples/cplay.c does). Other
 * buffer sizes render the same bytes for most songs but not all: three
 * known cases (a filtered IT voice falling silent mid-tick, a DUST
 * level ramp, the call a song ends in) depend on where the calls fall —
 * docs/dev/libduet.md § Rendering.
 *
 * License: GPL-2.0-or-later (reSID is vendored).
 */
#ifndef DUET_H
#define DUET_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---------------------------------------------------------- handles */

/** The document: everything loadable, nothing that renders. */
typedef struct duet_song duet_song;
/** The runtime: the graph over a song at a sample rate. */
typedef struct duet_engine duet_engine;

/* ----------------------------------------------------------- errors */

typedef enum duet_error {
    DUET_OK = 0,
    DUET_ERROR_OUT_OF_MEMORY = 1,
    DUET_ERROR_INVALID_ARGUMENT = 2,   /* NULL bytes/name, len 0 */
    DUET_ERROR_UNKNOWN_FORMAT = 3,     /* the name ends in nothing a loader knows */
    DUET_ERROR_BAD_FILE = 4,           /* the loader or the project parser refused */
    DUET_ERROR_MISSING_FILE = 5,       /* the resolver could not provide a song file the .zon names */
    DUET_ERROR_UNSUPPORTED = 6
} duet_error;

/** What duet_song_open says when it says no: the code, and the
 *  library's own words (the version gate's line, the loader's refusal,
 *  the sibling nobody provided). Nothing to free. */
typedef struct duet_open_error {
    int code;               /* duet_error */
    char message[128];      /* NUL-terminated; "" when there is nothing to add */
} duet_open_error;

const char *duet_error_string(int code);
const char *duet_version(void);

/* --------------------------------------------------------- the song */

/** THE RESOLVER: a .zon names its song files by a spelling ("song.it",
 *  "../x.swm" — relative to the project's own directory by convention)
 *  and the library asks the host for their bytes. Return the bytes and
 *  set *len, or return NULL. The bytes stay the host's: valid until
 *  duet_song_open returns, never freed by the library. */
typedef const void *(*duet_resolver_fn)(void *ud, const char *name, size_t *len);

/** A document from a file's BYTES. `name` picks the loader by its
 *  extension (.it, .swm/.sws/.swt/.swq, .zon); `resolver` may be NULL
 *  for anything but a .zon. The bytes are the host's again once this
 *  returns. NULL on failure, with `err` filled in (may be NULL). */
duet_song *duet_song_open(const void *bytes, size_t len, const char *name,
                          duet_resolver_fn resolver, void *ud, duet_open_error *err);
/** Free the document. Every engine over it must be freed FIRST. */
void duet_song_free(duet_song *song);

typedef enum duet_kind {
    DUET_KIND_IT = 0,       /* an Impulse Tracker module */
    DUET_KIND_SWM = 1,      /* a SID-Wizard module (any chip count) */
    DUET_KIND_ZON = 2       /* a DUET project, whatever it holds */
} duet_kind;

int         duet_song_kind(const duet_song *song);
/** The strings live as long as the song handle. */
const char *duet_song_title(const duet_song *song);
const char *duet_song_author(const duet_song *song);
const char *duet_song_message(const duet_song *song);

int duet_song_num_channels(const duet_song *song);     /* IT pattern channels (all dialects), or SWM tracks */
int duet_song_num_orders(const duet_song *song);
int duet_song_num_patterns(const duet_song *song);
int duet_song_num_samples(const duet_song *song);
int duet_song_num_instruments(const duet_song *song);
int duet_song_num_chips(const duet_song *song);        /* SID chips the song's rig arms */

/** Subtunes (a SID-Wizard module's; 1 for everything else). Selecting
 *  is STRUCTURAL: before duet_engine_new, or followed by
 *  duet_engine_rebuild on every engine over the song. -1 = no such subtune. */
int duet_song_num_subtunes(const duet_song *song);
int duet_song_subtune(const duet_song *song);
int duet_song_select_subtune(duet_song *song, int subtune);

typedef enum duet_sid_model { DUET_SID_6581 = 0, DUET_SID_8580 = 1 } duet_sid_model;
typedef enum duet_sid_quality {
    DUET_SID_FAST = 0,          /* reSID's sampling: fast */
    DUET_SID_INTERPOLATE = 1,   /* interpolate (the default) */
    DUET_SID_RESAMPLE = 2       /* resample (the accurate, expensive one) */
} duet_sid_quality;

/** The chip model the song's chips are born as, and the host's override
 *  (every live chip forced — `duet --sid-model`). STRUCTURAL. */
int duet_song_sid_model(const duet_song *song);
int duet_song_set_sid_model(duet_song *song, int model);
/** reSID's sampling, rig-wide. STRUCTURAL. */
int duet_song_sid_quality(const duet_song *song);
int duet_song_set_sid_quality(duet_song *song, int quality);

/** THE MARKERS: a project's sync table — inaudible points with a value,
 *  for demo sync "or purposes we do not know yet". Pattern-addressed: a
 *  reused pattern fires its markers at every occurrence (the event's
 *  `order` tells them apart). The ring emits DUET_EVENT_MARKER at the
 *  row's frame with the value in a | b << 8. */
typedef struct duet_marker {
    uint8_t  pattern;
    uint8_t  chan;      /* 0-based IT column (where the grid draws it) */
    uint16_t row;
    uint16_t value;
} duet_marker;

int duet_song_num_markers(const duet_song *song);
int duet_song_marker(const duet_song *song, int index, duet_marker *out);   /* 0, or -1 past the table */

/* -------------------------------------------------- the pattern data */

/** THE GRID: a pattern cell as its own dialect stores it, never
 *  converted. Reading one is a pure read of the document — no lock, no
 *  atomic, safe beside a running render. */
typedef enum duet_dialect_face {
    DUET_FACE_IT = 0,   /* an Impulse Tracker column: NOTE INS VOL FX+PARAM */
    DUET_FACE_SD = 1,   /* a SID channel of a hybrid: the SID-Wizard face */
    DUET_FACE_SW = 2    /* a SID-Wizard module's own track */
} duet_dialect_face;

typedef struct duet_cell {
    uint8_t dialect;    /* duet_dialect_face */
    uint8_t note;       /* IT/SD: 0 empty, 1-120, 253/254/255 fade/cut/off.
                           SW: 0 empty, 1-0x5F note, 0x60+ a note-FX */
    uint8_t ins;        /* IT: the instrument. SD/SW: 0x3F legato, 0x40+ a small-FX */
    uint8_t volcmd;     /* IT only: the volume column's command, 0 = none */
    uint8_t vol;        /* IT only: its parameter */
    uint8_t effect;     /* IT: 1 = A. SD: the stored byte, escape included. SW: <0x20 big-FX */
    uint8_t param;
    uint8_t pad;
} duet_cell;

/** A SID-Wizard module's patterns live above this in the pattern
 *  numbering — a co-play carries an .it AND a module, and one number
 *  has to say which it means. An .it's patterns are 0-based as the file
 *  numbers them; SW keeps its OWN 1-based numbering above the offset,
 *  which is the number duet_event.pattern carries on a DIALECT_SW row,
 *  so a ring event addresses a pattern with no arithmetic. */
#define DUET_SW_PATTERN 256
/** The bytes duet_song_format_cell can write, NUL included. */
#define DUET_CELL_TEXT_MAX 40

/** What the order list plays at `index`. LIST 0 is an .it's order list;
 *  a SID-Wizard module's TRACKS are its lists (list 1 = track 0, of the
 *  selected subtune) and answer with DUET_SW_PATTERN + n. 254 = a skip
 *  (IT's `+++`, and an SW entry that is not a pattern — a transpose, a
 *  volume, a tempo, a separator), 255 = the end (IT's `---`, an SW end
 *  or jump), -1 = past the end or no such list. */
int duet_song_order_pattern(const duet_song *song, int list, int index);
/** The pattern's rows, -1 for no such pattern. A SID-Wizard pattern is
 *  ONE track's phrase, so channel 0 is its only channel. */
int duet_song_pattern_rows(const duet_song *song, int pattern);
/** The cell's bytes. 0, or -1 for no such pattern, row or channel. */
int duet_song_cell(const duet_song *song, int pattern, int row, int channel, duet_cell *out);
/** ... and that cell as THE GRID DRAWS IT: UTF-8, the pieces in their
 *  places, `·` (U+00B7) where a piece is empty, single spaces between
 *  the groups. Returns the bytes written (NUL not counted) or -1; `n`
 *  must be at least DUET_CELL_TEXT_MAX. The CHARACTER layout is fixed
 *  per face, so a host can slice the fields back out of it:
 *    DUET_FACE_IT   3 note · 1 space · 2 ins · 1 space · 3 vol · 1 space · 1 fx · 2 param   = 14
 *    DUET_FACE_SD   3 note · 1 space · 2 ins · 1 space · 2 fx · 2 param                     = 11
 *    DUET_FACE_SW   the same 11 (its fx run is the byte and its parameter) */
int duet_song_format_cell(const duet_song *song, int pattern, int row, int channel,
                          char *buf, size_t n);

/* ------------------------------------------------------- the engine */

typedef struct duet_engine_opts {
    /** -1 = loop forever (a tracker's law), 0 = once (the default: the
     *  song-end verdict ends it, libopenmpt's), n = n extra passes. */
    int loop;
    /** 1 = THE KEYBOARD: a SID chip built and kept whether or not the
     *  song names one, so duet_engine_note_on's SID-Wizard family has a
     *  chip to play through (a game's instruments-as-SFX road). 0 = the
     *  engine builds nothing the song does not use (a player's choice). */
    int jam;
} duet_engine_opts;

/** The graph over `song` at `sample_rate` (48000 is the tracker's; the
 *  engine is rate-generic). `opts` may be NULL for the defaults. The
 *  song must outlive the engine. NULL = out of memory or rate 0. */
duet_engine *duet_engine_new(duet_song *song, uint32_t sample_rate, const duet_engine_opts *opts);
void         duet_engine_free(duet_engine *eng);
/** STRUCTURAL: tear the graph down and build it again over the song as
 *  it stands (after a subtune/model/quality change). -1 = the build
 *  failed; the engine then plays nothing until a rebuild succeeds. */
int          duet_engine_rebuild(duet_engine *eng);
uint32_t     duet_engine_sample_rate(const duet_engine *eng);

/* ------------------------------------------------------- the render */

/** Interleaved stereo at the engine's rate, ANY length. Returns the
 *  frames written: `frames`, or 0 once the song has ENDED (the once /
 *  n-times verdict; a SID-Wizard module whose tracks all halted). A
 *  stopped or paused engine renders silence and still returns `frames`;
 *  a fresh one plays nothing until duet_engine_play. The 16-bit road
 *  converts by the law `duet --render` writes with (clamp, x 32767,
 *  truncate toward zero) and renders the same samples as the float one. */
size_t duet_engine_render_f32(duet_engine *eng, float *interleaved, size_t frames);
size_t duet_engine_render_s16(duet_engine *eng, int16_t *interleaved, size_t frames);

/* ---------------------------------------------------- the transport */

void duet_engine_play(duet_engine *eng);       /* from the top (every transport reset) */
void duet_engine_resume(duet_engine *eng);     /* carry on where it stands; an ended one starts over */
void duet_engine_stop(duet_engine *eng);       /* silence, position kept; every voice killed AND the mixer emptied */
void duet_engine_rewind(duet_engine *eng);     /* stop AND back to the top */
void duet_engine_pause(duet_engine *eng);      /* THE FREEZE: silence, nothing advances, envelopes resume mid-flight */
void duet_engine_unpause(duet_engine *eng);

/** A fresh IT transport onto (order, row) — a `+++` there skips, a
 *  `---` ends the song as it would mid-song. -1 = no IT side, or past
 *  the order list. `play_pattern` loops ONE pattern from `row`; `seek`
 *  parks the transport without playing (a playing one jumps). */
int  duet_engine_play_from(duet_engine *eng, int order, int row);
int  duet_engine_play_pattern(duet_engine *eng, int pattern, int row);
int  duet_engine_seek(duet_engine *eng, int order, int row);
/** The loop law, live: -1 forever, 0 once, n = n extra passes. */
void duet_engine_set_loop(duet_engine *eng, int times);

/** Where the transport stands: the IT player's words (an SWM's track 0),
 *  plus THE OUTPUT CLOCK — frames rendered since duet_engine_new,
 *  stopped, paused or playing, never reset by a transport verb. Every
 *  field is one atomic read; sub-buffer precision is the event ring's. */
typedef struct duet_position {
    uint64_t frames;
    uint16_t order;
    uint16_t pattern;
    uint16_t row;
    uint8_t  tick;
    uint8_t  speed;
    uint8_t  tempo;
    uint8_t  playing;
    uint8_t  paused;
    uint8_t  ended;
} duet_position;

void duet_engine_position(const duet_engine *eng, duet_position *out);

/* --------------------------------------------------- the event ring */

/** THE EVENT RING — sync for demos and games. The render thread writes
 *  an event at every dispatch it makes, stamped with the output clock
 *  at the tick's own boundary (a row can start anywhere inside a
 *  buffer: the stamp says where); ONE host thread drains it. 4096
 *  events deep by default (a compile-time size of the library build);
 *  when nobody drains it the newest are DROPPED and counted. */
typedef enum duet_event_kind {
    DUET_EVENT_ROW = 0,            /* a row entered — THE SYNC WORKHORSE (order/pattern/row) */
    DUET_EVENT_ORDER = 1,          /* the order walk moved */
    DUET_EVENT_PATTERN_LOOP = 2,   /* an SBx loop jumped back (a = the target row) */
    DUET_EVENT_SONG_LOOP = 3,      /* the order list wrapped (a = the loop count so far) */
    DUET_EVENT_SONG_END = 4,       /* the song ended */
    DUET_EVENT_NOTE_ON = 5,        /* a = note, b = instrument/patch */
    DUET_EVENT_NOTE_OFF = 6,       /* a = the cell's note byte (=== / ^^^ / ~~~) */
    DUET_EVENT_EFFECT = 7,         /* a = the effect as its dialect spells it, b = parameter, tick = an SDx delay */
    DUET_EVENT_VOLCOL = 8,         /* a = the volume-column command, b = value */
    DUET_EVENT_MARKER = 9          /* value = a | b << 8; channel = the marker's column */
} duet_event_kind;

typedef enum duet_dialect {
    DUET_DIALECT_IT = 0,     /* an IT column (a PCM channel) */
    DUET_DIALECT_SD = 1,     /* an SD column (a SID-Wizard voice inside the IT pattern) */
    DUET_DIALECT_DUST = 2,   /* a SYN column (the DUST synth) */
    DUET_DIALECT_DUSK = 3,   /* a DUSK column (the wavetable synth) */
    DUET_DIALECT_SW = 4      /* a SID-Wizard track: channel = the track, pattern 1-based, order = its own list */
} duet_dialect;

typedef struct duet_event {
    uint64_t frame;      /* the output clock at the tick this event belongs to */
    uint8_t  kind;       /* duet_event_kind */
    uint8_t  dialect;    /* duet_dialect */
    uint8_t  channel;    /* the pattern channel (0-based), or the SW track */
    uint8_t  tick;       /* the tick inside the row (0 = the row's own) */
    uint16_t order;
    uint16_t pattern;
    uint16_t row;
    uint8_t  a, b, c, pad;
} duet_event;

int      duet_engine_next_event(duet_engine *eng, duet_event *out);   /* 1 = got one (oldest first), 0 = none */
uint32_t duet_engine_events_pending(const duet_engine *eng);
uint32_t duet_engine_events_dropped(duet_engine *eng);                /* dropped since the last call; zeroed */
void     duet_engine_events_clear(duet_engine *eng);                  /* after a seek: the old rows are nobody's business */

/* ------------------------------------------------------ the glances */

typedef enum duet_target {
    DUET_TARGET_CHANNEL = 0,   /* a pattern channel (0-based) */
    DUET_TARGET_IT_SUM = 1,    /* the whole PCM side */
    DUET_TARGET_CHIP = 2,      /* a SID chip strip (0..3) */
    DUET_TARGET_DUST = 3,      /* a DUST slot strip (0..3) */
    DUET_TARGET_DUSK = 4,      /* a DUSK slot strip (0..7) */
    DUET_TARGET_VOICE = 5,     /* one chip voice: chip * 3 + voice (0..11) */
    DUET_TARGET_FX = 6         /* a send unit's return strip: 0 delay, 1 reverb, 2 chorus, 3 drive */
} duet_target;

/** A performance mute / solo by target; any solo silences everything
 *  not soloed. Never saved. -1 = no such target. */
int  duet_engine_set_mute(duet_engine *eng, int target, int index, int on);
int  duet_engine_set_solo(duet_engine *eng, int target, int index, int on);
/** The song's GLOBAL VOL, live (0..128). */
void duet_engine_set_global_volume(duet_engine *eng, int volume);

/* ----------------------------------------------------- the keyboard */

typedef enum duet_family {
    DUET_FAMILY_PCM = 0,    /* the IT jam: an IT note (C-5 = 60), ins = a 1-based instrument (or 0x80 | sample) */
    DUET_FAMILY_SW = 1,     /* the SID-Wizard jam lane (needs opts.jam): an SW note (C-1 = 1), ins = a 0-based S## slot */
    DUET_FAMILY_DUST = 2,   /* a DUST slot: an IT note, ins = a 1-based patch or 0 for the slot's own */
    DUET_FAMILY_DUSK = 3    /* a DUSK slot: the same */
} duet_family;

/** A note through the keyboard's road of its family — a game's
 *  instruments-as-SFX. 1 = queued, 0 = the family has no rack or player
 *  in this graph. `slot` is read by the DUST/DUSK families only. */
int  duet_engine_note_on(duet_engine *eng, int family, int slot, int note, int ins);
void duet_engine_note_off(duet_engine *eng, int family, int slot, int note);
void duet_engine_all_notes_off(duet_engine *eng);
/** Arm the keyboard (the SW lane warm; a chipless song's chip enabled). */
void duet_engine_set_jam_armed(duet_engine *eng, int on);

/* ------------------------------------------------------- the length */

/** THE LENGTH, libopenmpt's own way: a dry run of a private engine over
 *  the same song until the song-end verdict or the cap. STRUCTURAL-
 *  class — it builds a graph, so never from the render thread — and it
 *  costs the song's render time at the machine's speed: cache it. A
 *  song that never ends reads the cap. 0 = the dry run could not be built. */
uint64_t duet_engine_duration_frames(const duet_engine *eng, uint64_t cap_frames);
double   duet_engine_duration_seconds(const duet_engine *eng, double cap_seconds);

#ifdef __cplusplus
}
#endif

#endif /* DUET_H */
