/* ma_shim.c — miniaudio implementation + minimal playback device.
 *
 * Same pattern as movy-effects/demo: miniaudio.h is compiled exactly once,
 * here, as C — Zig only sees the 4 functions in ma_shim.h. The data callback
 * forwards straight into Zig (sm_audio_callback), which must stay lock-free
 * and allocation-free: it runs on miniaudio's realtime audio thread.
 */
#ifdef __APPLE__
#define MA_NO_RUNTIME_LINKING /* link CoreAudio & friends directly (see build.zig) */
#endif
#define MA_NO_ENCODING
/* miniaudio's last resort plays into nothing and never fails: with it a machine
 * without a sound card said AUDIO 48000Hz. No device is no device. */
#define MA_NO_NULL
#define MA_IMPLEMENTATION
#include "miniaudio.h"

#include "ma_shim.h"

/* Implemented in Zig (src/audio/device.zig). */
extern void sm_audio_callback(float *out, uint32_t frame_count, uint32_t channels);

static ma_device g_device;
static int g_running = 0;
static uint32_t g_channels = 2;

static void sm_data_cb(ma_device *dev, void *out, const void *in, ma_uint32 frames)
{
    (void)dev;
    (void)in;
    sm_audio_callback((float *)out, (uint32_t)frames, g_channels);
}

int sm_audio_start(uint32_t sample_rate, uint32_t channels)
{
    ma_device_config cfg;

    if (g_running)
        return 0;

    cfg = ma_device_config_init(ma_device_type_playback);
    cfg.playback.format = ma_format_f32;
    cfg.playback.channels = channels;
    cfg.sampleRate = sample_rate;
    cfg.dataCallback = sm_data_cb;

    g_channels = channels;

    /* DUET_NO_CARD is for our own tests: the same call, and no backend to try */
    if (getenv("DUET_NO_CARD") != NULL) {
        const ma_backend none = ma_backend_null;
        if (ma_device_init_ex(&none, 1, NULL, &cfg, &g_device) != MA_SUCCESS)
            return -1;
    } else if (ma_device_init(NULL, &cfg, &g_device) != MA_SUCCESS)
        return -1;
    if (ma_device_start(&g_device) != MA_SUCCESS) {
        ma_device_uninit(&g_device);
        return -2;
    }
    g_running = 1;
    return 0;
}

void sm_audio_stop(void)
{
    if (!g_running)
        return;
    ma_device_uninit(&g_device);
    g_running = 0;
}

uint32_t sm_audio_sample_rate(void)
{
    return g_running ? g_device.sampleRate : 0;
}

uint32_t sm_audio_channels(void)
{
    return g_channels;
}
