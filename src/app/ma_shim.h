/* ma_shim.h — the only audio surface Zig sees (keeps miniaudio.h out of
 * translate-c). Playback-only, f32 interleaved. */
#ifndef SM_MA_SHIM_H
#define SM_MA_SHIM_H

#include <stdint.h>

/* Starts the playback device. Returns 0 on success, negative on failure.
 * The device calls sm_audio_callback (exported from Zig) on its own thread. */
int sm_audio_start(uint32_t sample_rate, uint32_t channels);
void sm_audio_stop(void);
uint32_t sm_audio_sample_rate(void); /* actual device rate, 0 if not running */
uint32_t sm_audio_channels(void);

#endif
