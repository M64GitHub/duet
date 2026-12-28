/*
 * cplay — libduet's C ABI in one file (include/duet.h).
 *
 *   cplay song.it                  play it through miniaudio; the position
 *                                  and every sync marker as they come
 *   cplay -o out.wav song.zon      bounce it to a 16-bit wav instead — in
 *                                  `duet --render`'s 4096-frame chunks, so
 *                                  the file compares byte for byte with a
 *                                  render of the same song (tools/capi-ab.sh)
 *   -r RATE      the sample rate (48000)
 *   -s SECONDS   the safety cap, --render's own default (600)
 *   -l N         the loop law: -1 forever, 0 once (default), n = n extra passes
 *   -m 6581|8580 force every SID chip's model (--sid-model)
 *   -q fast|interpolate|resample   reSID's sampling (--sid-quality)
 *   -t N         the SID-Wizard subtune (0-based)
 *   -i           print the length first — a FULL DRY RENDER of the song
 *                (duet_engine_duration_seconds's cost: seconds in a fast
 *                build, minutes in Debug; an SWM never ends, so it runs
 *                to the cap)
 *
 * The status line carries a render-load meter — the callback's render
 * time over the audio time it produced, the tracker's own CPU meter.
 * Over 100% the device starves and plays SILENCE while the counters
 * keep moving: a Debug build on a heavy song (two chips at `resample`),
 * not a silent song — build with -Doptimize=ReleaseFast.
 *
 * The library opens no file: this program reads the song, and hands a
 * .zon's song files over through the resolver callback, joined to the
 * project's directory — the convention the container's spellings assume.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <inttypes.h>

#include "duet.h"

#ifdef __APPLE__
#define MA_NO_RUNTIME_LINKING /* link CoreAudio & friends directly */
#endif
#define MA_NO_ENCODING
#define MA_NO_DECODING
#define MA_NO_NULL /* no sound card is an error, not a silent device */
#define MA_IMPLEMENTATION
#include "miniaudio.h"

/* ----------------------------------------------------------- the host */

static void *read_file(const char *path, size_t *len) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return NULL; }
    long sz = ftell(f);
    if (sz < 0) { fclose(f); return NULL; }
    rewind(f);
    unsigned char *b = malloc(sz > 0 ? (size_t)sz : 1);
    if (!b || fread(b, 1, (size_t)sz, f) != (size_t)sz) { free(b); fclose(f); return NULL; }
    fclose(f);
    *len = (size_t)sz;
    return b;
}

/* THE RESOLVER: the .zon names "song.it" / "../x.swm"; join to its
 * directory, read, keep the bytes until duet_song_open returns. */
struct host {
    const char *dir;
    void *bufs[8];
    int n;
};

static const void *resolve(void *ud, const char *name, size_t *len) {
    struct host *h = ud;
    char path[8192];
    if (h->n >= 8) return NULL;
    if (name[0] == '/') snprintf(path, sizeof path, "%s", name);
    else snprintf(path, sizeof path, "%s/%s", h->dir, name);
    void *b = read_file(path, len);
    if (!b) { fprintf(stderr, "cplay: cannot read %s\n", path); return NULL; }
    h->bufs[h->n++] = b;
    return b;
}

/* ---------------------------------------------------------- the bounce */

static void wav_header(unsigned char h[44], uint32_t rate, uint32_t data_bytes) {
    /* the minimal 44-byte RIFF header `duet --render` writes: PCM16 stereo */
    uint32_t byte_rate = rate * 4;
    memcpy(h, "RIFF", 4);
    uint32_t riff = 36 + data_bytes;
    memcpy(h + 4, &riff, 4); /* little-endian hosts only, like the rest of this file */
    memcpy(h + 8, "WAVEfmt ", 8);
    uint32_t fmt_len = 16; memcpy(h + 16, &fmt_len, 4);
    uint16_t tag = 1, ch = 2, align = 4, bits = 16;
    memcpy(h + 20, &tag, 2); memcpy(h + 22, &ch, 2);
    memcpy(h + 24, &rate, 4); memcpy(h + 28, &byte_rate, 4);
    memcpy(h + 32, &align, 2); memcpy(h + 34, &bits, 2);
    memcpy(h + 36, "data", 4);
    memcpy(h + 40, &data_bytes, 4);
}

/* The bounce's law, as duet --render spells it: check ENDED before each
 * chunk, render a whole 4096-frame chunk, write min(4096, cap - total). */
static int bounce(duet_engine *e, const char *path, uint32_t rate, uint64_t cap) {
    FILE *f = fopen(path, "wb");
    if (!f) { fprintf(stderr, "cplay: cannot write %s\n", path); return 1; }
    unsigned char h[44];
    wav_header(h, rate, 0);
    fwrite(h, 1, 44, f);
    static int16_t buf[4096 * 2];
    uint64_t total = 0;
    while (total < cap) {
        size_t n = duet_engine_render_s16(e, buf, 4096);
        if (n == 0) break;
        uint64_t remain = cap - total;
        size_t take = remain < 4096 ? (size_t)remain : 4096;
        fwrite(buf, 4, take, f);
        total += take;
    }
    wav_header(h, rate, (uint32_t)(total * 4));
    fseek(f, 0, SEEK_SET);
    fwrite(h, 1, 44, f);
    fclose(f);
    printf("%s: %" PRIu64 " frames (%.2f s)\n", path, total, (double)total / rate);
    return 0;
}

/* ----------------------------------------------------------- the play */

/* THE LOAD METER: the callback's render time and the frames it made,
 * summed on the audio thread, read on the host thread — 64-bit atomics,
 * no lock, no allocation (the callback law). */
static ma_timer g_timer;
static volatile ma_uint64 g_render_ns, g_render_frames;

static void data_callback(ma_device *dev, void *out, const void *in, ma_uint32 frames) {
    duet_engine *e = dev->pUserData;
    double t0 = ma_timer_get_time_in_seconds(&g_timer);
    size_t n = duet_engine_render_f32(e, out, frames); /* 0 once the song ended */
    if (n < frames) memset((float *)out + n * 2, 0, (frames - n) * 2 * sizeof(float));
    ma_atomic_fetch_add_64(&g_render_ns, (ma_uint64)((ma_timer_get_time_in_seconds(&g_timer) - t0) * 1e9));
    ma_atomic_fetch_add_64(&g_render_frames, (ma_uint64)n);
    (void)in;
}

static int play(duet_engine *e, uint32_t rate) {
    ma_timer_init(&g_timer);
    ma_device_config cfg = ma_device_config_init(ma_device_type_playback);
    cfg.playback.format = ma_format_f32;
    cfg.playback.channels = 2;
    cfg.sampleRate = rate;
    cfg.dataCallback = data_callback;
    cfg.pUserData = e;
    ma_device dev;
    if (ma_device_init(NULL, &cfg, &dev) != MA_SUCCESS) { fprintf(stderr, "cplay: no audio device\n"); return 1; }
    if (ma_device_start(&dev) != MA_SUCCESS) { ma_device_uninit(&dev); fprintf(stderr, "cplay: the device would not start\n"); return 1; }
    duet_position pos;
    duet_event ev;
    int warned = 0;
    for (;;) {
        ma_sleep(50);
        /* the host thread: the position word, and the ring drained —
         * a demo syncs on the rows' frames, a game on the markers */
        while (duet_engine_next_event(e, &ev)) {
            if (ev.kind == DUET_EVENT_MARKER)
                printf("\nmarker %u at frame %" PRIu64 " (order %02X pattern %02X row %02X ch %u)\n",
                       (unsigned)(ev.a | ev.b << 8), ev.frame, ev.order, ev.pattern, ev.row, ev.channel);
        }
        duet_engine_position(e, &pos);
        /* the meter: render seconds over audio seconds, since the start */
        ma_uint64 ns = ma_atomic_load_64(&g_render_ns), fr = ma_atomic_load_64(&g_render_frames);
        double load = fr ? ((double)ns / 1e9) / ((double)fr / rate) : 0;
        printf("\r  order %02X  pattern %02X  row %02X  %6.1f s  (speed %u tempo %u)  render %3.0f%% of real time   ",
               pos.order, pos.pattern, pos.row, (double)pos.frames / rate, pos.speed, pos.tempo, load * 100);
        if (load > 1.0 && fr > rate && !warned) { /* a settled reading: a second of audio in */
            warned = 1;
            printf("\ncplay: rendering this song takes %.1fx real time here — the audio device starves and plays\n"
                   "       silence while the counters keep moving. A Debug build? Build with: zig build -Doptimize=ReleaseFast\n",
                   load);
        }
        fflush(stdout);
        if (pos.ended) break;
    }
    printf("\n");
    ma_device_uninit(&dev);
    return 0;
}

/* ----------------------------------------------------------------- main */

static void usage(void) {
    fprintf(stderr, "usage: cplay [-o out.wav] [-r rate] [-s seconds] [-l loops] [-m 6581|8580] [-q fast|interpolate|resample] [-t subtune] [-i] song.(it|swm|sws|swt|swq|zon)\n");
}

int main(int argc, char **argv) {
    const char *out = NULL, *song_path = NULL;
    uint32_t rate = 48000;
    double seconds = 600;
    duet_engine_opts opts = { 0, 0 };
    int model = -1, quality = -1, subtune = -1, info = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-o") && i + 1 < argc) out = argv[++i];
        else if (!strcmp(argv[i], "-r") && i + 1 < argc) rate = (uint32_t)atoi(argv[++i]);
        else if (!strcmp(argv[i], "-s") && i + 1 < argc) seconds = atof(argv[++i]);
        else if (!strcmp(argv[i], "-l") && i + 1 < argc) opts.loop = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-m") && i + 1 < argc) model = !strcmp(argv[++i], "6581") ? DUET_SID_6581 : DUET_SID_8580;
        else if (!strcmp(argv[i], "-q") && i + 1 < argc) {
            const char *q = argv[++i];
            quality = !strcmp(q, "fast") ? DUET_SID_FAST : !strcmp(q, "resample") ? DUET_SID_RESAMPLE : DUET_SID_INTERPOLATE;
        } else if (!strcmp(argv[i], "-t") && i + 1 < argc) subtune = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-i")) info = 1;
        else if (argv[i][0] == '-') { usage(); return 2; }
        else song_path = argv[i];
    }
    if (!song_path || rate == 0) { usage(); return 2; }

    size_t len = 0;
    void *bytes = read_file(song_path, &len);
    if (!bytes) { fprintf(stderr, "cplay: cannot read %s\n", song_path); return 1; }
    char dirbuf[8192];
    snprintf(dirbuf, sizeof dirbuf, "%s", song_path);
    char *slash = strrchr(dirbuf, '/');
    if (slash) *slash = 0; else strcpy(dirbuf, ".");
    const char *name = slash ? slash + 1 : song_path;
    struct host host = { dirbuf, { 0 }, 0 };

    duet_open_error err;
    duet_song *song = duet_song_open(bytes, len, name, resolve, &host, &err);
    free(bytes);
    for (int i = 0; i < host.n; i++) free(host.bufs[i]); /* the host's bytes, the host's to free */
    if (!song) {
        fprintf(stderr, "cplay: %s: %s%s%s\n", song_path, duet_error_string(err.code), err.message[0] ? " - " : "", err.message);
        return 1;
    }
    if (model >= 0) duet_song_set_sid_model(song, model);
    if (quality >= 0) duet_song_set_sid_quality(song, quality);
    if (subtune >= 0 && duet_song_select_subtune(song, subtune) != 0)
        fprintf(stderr, "cplay: no subtune %d (the module has %d)\n", subtune, duet_song_num_subtunes(song));

    duet_engine *eng = duet_engine_new(song, rate, &opts);
    if (!eng) { fprintf(stderr, "cplay: could not build the engine\n"); duet_song_free(song); return 1; }
    printf("%s  (%s)\n", duet_song_title(song), duet_song_author(song));
    printf("  libduet %s  ·  %d channels  %d orders  %d patterns  %d chips  %d marker(s)\n",
           duet_version(), duet_song_num_channels(song), duet_song_num_orders(song),
           duet_song_num_patterns(song), duet_song_num_chips(song), duet_song_num_markers(song));
    if (info) { /* the dry run: the whole song rendered once, before the first sound */
        printf("  measuring the length: a dry render of the whole song first (up to the cap) ...\n");
        fflush(stdout);
        printf("  length %.2f s (cap %.0f s)\n", duet_engine_duration_seconds(eng, seconds), seconds);
    }

    duet_engine_play(eng);
    int rc = out ? bounce(eng, out, rate, (uint64_t)(seconds * rate)) : play(eng, rate);
    duet_engine_free(eng);
    duet_song_free(song);
    return rc;
}
