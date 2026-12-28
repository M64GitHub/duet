/*
 * duet.h: libduet, the DUET engine as a C library.
 *
 * It plays Impulse Tracker's .it, SID-Wizard's .swm, .sws, .swt and .swq, and DUET's own
 * projects (.zon), with samples, SID chips (reSID) and DUET's two synths, DUST and DUSK.
 * Bytes go in, samples come out: the library opens no file, starts no thread and prints
 * nothing. If you know libopenmpt, you know most of the verbs.
 *
 *   duet_song   *song = duet_song_open(bytes, len, "tune.it", NULL, NULL, &err);
 *   duet_engine *eng  = duet_engine_new(song, 48000, NULL);
 *   duet_engine_play(eng);
 *   while ((n = duet_engine_render_f32(eng, buf, 4096)) > 0) ...   // 0 once the song has ended
 *   duet_engine_free(eng); duet_song_free(song);
 *
 * Threads. One thread renders, and only one. One other thread may call, while it does,
 * everything that plays, stops, seeks, loops, mutes, plays notes, asks for the position or
 * takes events: the render thread picks it up at its next call. What changes the engine as a
 * whole must have it alone, with no render running until it returns: duet_engine_new, _free
 * and _rebuild, and the functions that set something on a song ("not while rendering" below).
 * For everything else the library is not thread-safe.
 *
 * Buffer sizes. What you do between two render calls happens at the exact sample between
 * them. `duet --render` renders 4096 frames at a time, and with the same calls you get the
 * same file, byte for byte (examples/cplay.c does). Other sizes give the same samples for
 * most songs, but not for all. Three cases are known: a filtered sample that falls silent in
 * the middle of a tick, a DUST voice whose level is on its way, and the last buffer of a song.
 *
 * The documentation, with this library in detail: https://docs.duet.m64.io
 * License: GPL-2.0-or-later (reSID is inside).
 */
#ifndef DUET_H
#define DUET_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---------------------------------------------------------- handles */

/** The document: what is in the file. */
typedef struct duet_song duet_song;
/** What plays a song, at one sample rate. */
typedef struct duet_engine duet_engine;

/* ----------------------------------------------------------- errors */

typedef enum duet_error {
    DUET_OK = 0,
    DUET_ERROR_OUT_OF_MEMORY = 1,
    DUET_ERROR_INVALID_ARGUMENT = 2,   /* bytes or name is NULL, or len is 0 */
    DUET_ERROR_UNKNOWN_FORMAT = 3,     /* the name ends in nothing the library can read */
    DUET_ERROR_BAD_FILE = 4,           /* the file could not be read as what its name says */
    DUET_ERROR_MISSING_FILE = 5,       /* the resolver had no such file, and the .zon names it */
    DUET_ERROR_UNSUPPORTED = 6
} duet_error;

/** Why duet_song_open refused a file: a code, and a sentence of the library's own. Nothing
 *  to free. */
typedef struct duet_open_error {
    int code;               /* duet_error */
    char message[128];      /* NUL-terminated; "" when there is nothing to add */
} duet_open_error;

const char *duet_error_string(int code);
const char *duet_version(void);

/* --------------------------------------------------------- the song */

/** Hands over the files that a .zon names, as it spells them: "song.it" or "../x.swm", from
 *  the project's own folder. Return the bytes and set *len, or return NULL. The bytes stay
 *  yours: keep them until duet_song_open returns, the library never frees them. */
typedef const void *(*duet_resolver_fn)(void *ud, const char *name, size_t *len);

/** A song from the bytes of a file. The end of `name` tells what it is (.it, .swm, .sws,
 *  .swt, .swq, .zon). `resolver` may be NULL, unless it is a .zon. The bytes are yours again
 *  when this returns. NULL = refused, and `err` says why (`err` may be NULL). */
duet_song *duet_song_open(const void *bytes, size_t len, const char *name,
                          duet_resolver_fn resolver, void *ud, duet_open_error *err);
/** Frees the song. Free every engine that plays it first. */
void duet_song_free(duet_song *song);

typedef enum duet_kind {
    DUET_KIND_IT = 0,       /* an Impulse Tracker module */
    DUET_KIND_SWM = 1,      /* a SID-Wizard module, for one to four chips */
    DUET_KIND_ZON = 2       /* a DUET project, whatever is in it */
} duet_kind;

int         duet_song_kind(const duet_song *song);
/** These strings live as long as the song. */
const char *duet_song_title(const duet_song *song);
const char *duet_song_author(const duet_song *song);
const char *duet_song_message(const duet_song *song);

int duet_song_num_channels(const duet_song *song);     /* the columns of an .it, or a SID-Wizard module's tracks */
int duet_song_num_orders(const duet_song *song);
int duet_song_num_patterns(const duet_song *song);
int duet_song_num_samples(const duet_song *song);
int duet_song_num_instruments(const duet_song *song);
int duet_song_num_chips(const duet_song *song);        /* SID chips, 0 for a plain .it */

/** A SID-Wizard module can hold several tunes; everything else has one. Select one not while
 *  rendering: before duet_engine_new, or with a duet_engine_rebuild after it for every engine
 *  that plays the song. -1 = there is no such tune. */
int duet_song_num_subtunes(const duet_song *song);
int duet_song_subtune(const duet_song *song);
int duet_song_select_subtune(duet_song *song, int subtune);

typedef enum duet_sid_model { DUET_SID_6581 = 0, DUET_SID_8580 = 1 } duet_sid_model;
typedef enum duet_sid_quality {
    DUET_SID_FAST = 0,
    DUET_SID_INTERPOLATE = 1,   /* the default */
    DUET_SID_RESAMPLE = 2       /* the most exact, and the slowest */
} duet_sid_quality;

/** Which SID the song's chips are. Setting it changes all of them. Not while rendering, and
 *  duet_engine_rebuild after it. */
int duet_song_sid_model(const duet_song *song);
int duet_song_set_sid_model(duet_song *song, int model);
/** How reSID samples its chips, for all of them. Set it the same way. */
int duet_song_sid_quality(const duet_song *song);
int duet_song_set_sid_quality(duet_song *song, int quality);

/** Markers: points in a project that make no sound and carry a number, for a demo or a game
 *  to do something there. A marker belongs to a row of a pattern, so it comes each time the
 *  pattern plays, and the event's `order` tells which time it is. It comes as a
 *  DUET_EVENT_MARKER with its number in a | b << 8. */
typedef struct duet_marker {
    uint8_t  pattern;
    uint8_t  chan;      /* the column it is drawn in, counted from 0 */
    uint16_t row;
    uint16_t value;
} duet_marker;

int duet_song_num_markers(const duet_song *song);
int duet_song_marker(const duet_song *song, int index, duet_marker *out);   /* 0, or -1 = there is none */

/* -------------------------------------------------- the pattern data */

/** What is in a cell depends on the kind of its column, and comes as it is stored. Reading the
 *  patterns only reads the song: any thread may, also while it plays. */
typedef enum duet_dialect_face {
    DUET_FACE_IT = 0,   /* a column of an .it: note, instrument, volume, effect */
    DUET_FACE_SD = 1,   /* a SID voice's column in an .it: note, instrument, effect, as in SID-Wizard */
    DUET_FACE_SW = 2    /* a track of a SID-Wizard module */
} duet_dialect_face;

typedef struct duet_cell {
    uint8_t dialect;    /* duet_dialect_face */
    uint8_t note;       /* IT/SD: 0 empty, 1-120 (C-0 = 1), 253/254/255 = ~~~ ^^^ ===.
                           SW: 0 empty, 1-0x5F a note (C-1 = 1), 0x60 and up an effect */
    uint8_t ins;        /* IT: the instrument. SD/SW: the same, 0x3F legato, 0x40 and up an effect */
    uint8_t volcmd;     /* IT only: the command in the volume column, 0 = none */
    uint8_t vol;        /* IT only: its parameter */
    uint8_t effect;     /* IT: 1 = A. SW: below 0x20 an effect with a parameter, else one without.
                           SD: as SW, but one without a parameter is 0x17 and stands in `param` */
    uint8_t param;
    uint8_t pad;
} duet_cell;

/** Pattern numbers. An .it's patterns count from 0, as in the file. A SID-Wizard module's
 *  patterns count from 1 and stand above this number, because a project can hold both: its
 *  pattern 3 is DUET_SW_PATTERN + 3. On an event of DUET_DIALECT_SW, `pattern` is the 3. */
#define DUET_SW_PATTERN 256
/** The most that duet_song_format_cell writes, with the NUL. */
#define DUET_CELL_TEXT_MAX 40

/** Which pattern plays at place `index` of an order list. List 0 is the .it's. A SID-Wizard
 *  module has a list for each track: list 1 is track 0 of the selected tune, and its numbers
 *  come with DUET_SW_PATTERN added. 254 = nothing plays here (`+++`, or a SID-Wizard entry
 *  that is no pattern), 255 = the end (`---`, or a jump), -1 = past the end, or no such list. */
int duet_song_order_pattern(const duet_song *song, int list, int index);
/** How many rows a pattern has, -1 = there is no such pattern. A SID-Wizard pattern belongs to
 *  one track, so its only channel is 0. */
int duet_song_pattern_rows(const duet_song *song, int pattern);
/** A cell as it is stored. 0, or -1 = there is no such pattern, row or channel. */
int duet_song_cell(const duet_song *song, int pattern, int row, int channel, duet_cell *out);
/** The same cell as DUET draws it, in UTF-8: a `·` (U+00B7) where a part is empty, one space
 *  between the parts. Returns the bytes written, without the NUL, or -1. `n` must be at least
 *  DUET_CELL_TEXT_MAX. Each part always has the same place, counted in characters:
 *    DUET_FACE_IT          3 note, space, 2 instrument, space, 3 volume, space, 3 effect    = 14
 *    DUET_FACE_SD and _SW  3 note, space, 2 instrument, space, 4 effect                     = 11 */
int duet_song_format_cell(const duet_song *song, int pattern, int row, int channel,
                          char *buf, size_t n);

/* ------------------------------------------------------- the engine */

typedef struct duet_engine_opts {
    /** -1 = play forever, 0 = play once (the default), n = n times more. */
    int loop;
    /** 1 = there is always a SID chip, also when the song has none, so that you can play
     *  SID-Wizard's instruments with duet_engine_note_on. 0 = only what the song needs. */
    int jam;
} duet_engine_opts;

/** An engine for a song, at any sample rate; DUET itself uses 48000. `opts` may be NULL. The
 *  song has to live longer than the engine. NULL = out of memory, or a rate that is 0 or that
 *  reSID refuses. */
duet_engine *duet_engine_new(duet_song *song, uint32_t sample_rate, const duet_engine_opts *opts);
void         duet_engine_free(duet_engine *eng);
/** Builds the engine again, after a change of tune, model or sampling. Not while rendering.
 *  -1 = that failed, and nothing plays until a rebuild succeeds. */
int          duet_engine_rebuild(duet_engine *eng);
uint32_t     duet_engine_sample_rate(const duet_engine *eng);

/* ------------------------------------------------------- the render */

/** Interleaved stereo, any number of frames. Returns `frames`, or 0 once the song has ended. A
 *  new engine is silent until duet_engine_play. A stopped or paused one renders silence, too,
 *  and still returns `frames`. The 16-bit one renders the same and converts as `duet --render`
 *  does: clamp, times 32767, cut toward zero. */
size_t duet_engine_render_f32(duet_engine *eng, float *interleaved, size_t frames);
size_t duet_engine_render_s16(duet_engine *eng, int16_t *interleaved, size_t frames);

/* ---------------------------------------------------- the transport */

void duet_engine_play(duet_engine *eng);       /* from the top */
void duet_engine_resume(duet_engine *eng);     /* from where it stands; after the end, from the top */
void duet_engine_stop(duet_engine *eng);       /* silence, echoes and reverb included; it stays where it is */
void duet_engine_rewind(duet_engine *eng);     /* the same, and back to the top */
void duet_engine_pause(duet_engine *eng);      /* everything stands still, and goes on where it was */
void duet_engine_unpause(duet_engine *eng);

/** Plays the .it from a place in its order list, and a row in there. A `+++` at that place is
 *  skipped, a `---` ends the song. play_pattern plays one pattern over and over, seek only goes
 *  there (when it plays, it plays on from there). -1 = there is no .it, or no such place. */
int  duet_engine_play_from(duet_engine *eng, int order, int row);
int  duet_engine_play_pattern(duet_engine *eng, int pattern, int row);
int  duet_engine_seek(duet_engine *eng, int order, int row);
/** While it plays: -1 = forever, 0 = once, n = n times more. */
void duet_engine_set_loop(duet_engine *eng, int times);

/** Where the song stands: the .it, or track 0 of a SID-Wizard module that plays alone. `frames`
 *  counts what this engine has rendered, stopped and paused too, and nothing sets it back. For
 *  the exact frame at which something happens, take the events. */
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

/** Events, for demos and games that move with the music. The render thread writes one for
 *  everything it does, with the frame it happens at (a row can begin anywhere in a buffer), and
 *  one other thread takes them. There is room for 4096, unless the library was built with
 *  another size. When nobody takes them, new ones are dropped and counted. */
typedef enum duet_event_kind {
    DUET_EVENT_ROW = 0,            /* a row begins: the one to synchronize with */
    DUET_EVENT_ORDER = 1,          /* the song moved to another place in its order list */
    DUET_EVENT_PATTERN_LOOP = 2,   /* a pattern loop (SBx) jumped back, a = to this row */
    DUET_EVENT_SONG_LOOP = 3,      /* the song started over, a = how often it has by now */
    DUET_EVENT_SONG_END = 4,
    DUET_EVENT_NOTE_ON = 5,        /* a = the note, numbered as in duet_cell; b = the instrument or patch */
    DUET_EVENT_NOTE_OFF = 6,       /* a = what ends it, the byte in the note column */
    DUET_EVENT_EFFECT = 7,         /* a = the effect (IT: 1 = A; SD and SW: SID-Wizard's number), b = its parameter,
                                      tick = the delay an SDx gave it */
    DUET_EVENT_VOLCOL = 8,         /* the volume column: a = the command, b = its value; DUST, DUSK: a = the volume */
    DUET_EVENT_MARKER = 9          /* a | b << 8 = the marker's number, channel = its column */
} duet_event_kind;

typedef enum duet_dialect {
    DUET_DIALECT_IT = 0,     /* a column of samples */
    DUET_DIALECT_SD = 1,     /* a SID voice's column in an .it */
    DUET_DIALECT_DUST = 2,   /* the DUST synth's */
    DUET_DIALECT_DUSK = 3,   /* the DUSK synth's */
    DUET_DIALECT_SW = 4      /* a SID-Wizard track (`channel`); pattern counts from 1, order is the track's own */
} duet_dialect;

typedef struct duet_event {
    uint64_t frame;      /* the first frame of the tick it happens in, counted like duet_position.frames */
    uint8_t  kind;       /* duet_event_kind */
    uint8_t  dialect;    /* duet_dialect */
    uint8_t  channel;    /* the column, or the SID-Wizard track, counted from 0 */
    uint8_t  tick;       /* 0 = the first tick of the row */
    uint16_t order;
    uint16_t pattern;
    uint16_t row;
    uint8_t  a, b, c, pad;
} duet_event;

int      duet_engine_next_event(duet_engine *eng, duet_event *out);   /* 1 = here is the oldest, 0 = there is none */
uint32_t duet_engine_events_pending(const duet_engine *eng);
uint32_t duet_engine_events_dropped(duet_engine *eng);                /* how many since the last call */
void     duet_engine_events_clear(duet_engine *eng);                  /* forget those that wait, after a seek */

/* --------------------------------------------------- mute and solo */

typedef enum duet_target {
    DUET_TARGET_CHANNEL = 0,   /* a column, counted from 0 */
    DUET_TARGET_IT_SUM = 1,    /* all samples */
    DUET_TARGET_CHIP = 2,      /* a SID chip, 0..3 */
    DUET_TARGET_DUST = 3,      /* a DUST column, 0..3 */
    DUET_TARGET_DUSK = 4,      /* a DUSK column, 0..7 */
    DUET_TARGET_VOICE = 5,     /* one voice of a chip: chip * 3 + voice, 0..11 */
    DUET_TARGET_FX = 6         /* what comes back from a send effect: 0 delay, 1 reverb, 2 chorus, 3 drive */
} duet_target;

/** With any solo on, only what is on solo is heard. Neither is saved with the song.
 *  -1 = there is no such target. */
int  duet_engine_set_mute(duet_engine *eng, int target, int index, int on);
int  duet_engine_set_solo(duet_engine *eng, int target, int index, int on);
/** The song's global volume, 0..128, from now on. */
void duet_engine_set_global_volume(duet_engine *eng, int volume);

/* ----------------------------------------------------- the keyboard */

typedef enum duet_family {
    DUET_FAMILY_PCM = 0,    /* note: C-5 = 61. ins: an .it's instrument from 1, or 0x80 | a sample from 1 */
    DUET_FAMILY_SW = 1,     /* note: C-1 = 1. ins: a SID instrument from 0. Needs opts.jam */
    DUET_FAMILY_DUST = 2,   /* note: C-5 = 61. ins: a patch from 1, 0 = the one its column has */
    DUET_FAMILY_DUSK = 3    /* the same */
} duet_family;

/** Plays a note as the keyboard in DUET does, also while the song stands still: a game can use
 *  the instruments as sound effects. (Not SID-Wizard's while a song plays that has SID chips of
 *  its own: such a note is dropped.) `slot` is the column of DUST (0..3) or DUSK (0..7), the
 *  others ignore it. 1 = it is on its way, 0 = this engine has nothing to play it with. */
int  duet_engine_note_on(duet_engine *eng, int family, int slot, int note, int ins);
void duet_engine_note_off(duet_engine *eng, int family, int slot, int note);
void duet_engine_all_notes_off(duet_engine *eng);
/** 0 lets the SID chip rest that only the keyboard needs (opts.jam), 1 wakes it. It begins awake. */
void duet_engine_set_jam_armed(duet_engine *eng, int on);

/* ------------------------------------------------------- the length */

/** How long the song is: it is played once, silently and as fast as possible, until it ends or
 *  the cap is reached. A song that never ends has the length of the cap. It takes as long as
 *  rendering the song, so keep the answer. Not on the render thread. 0 = it could not be done. */
uint64_t duet_engine_duration_frames(const duet_engine *eng, uint64_t cap_frames);
double   duet_engine_duration_seconds(const duet_engine *eng, double cap_seconds);

#ifdef __cplusplus
}
#endif

#endif /* DUET_H */
