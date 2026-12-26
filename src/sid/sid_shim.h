/* sid_shim.h — minimal C ABI over the reSID 0.16 core (vendor/resid).
 *
 * A fresh wrapper, deliberately NOT zigreSID's: single-register writes
 * (no shadow diffing that silently drops same-value writes), reset()
 * exposed, clock frequency + sampling method as parameters, and the
 * residual cycle count returned to the caller (no drift). */
#ifndef SM_SID_SHIM_H
#define SM_SID_SHIM_H

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SmSid SmSid;

SmSid *sm_sid_create(void);
void sm_sid_destroy(SmSid *s);
void sm_sid_reset(SmSid *s);
/* model: 0 = MOS6581, 1 = MOS8580 */
void sm_sid_set_model(SmSid *s, int model);
/* method: 0 fast, 1 interpolate, 2 resample-interpolate, 3 resample-fast.
 * Returns 0 on success. */
int sm_sid_set_sampling(SmSid *s, double clock_hz, int method, int sample_rate);
/* What the chip is CURRENTLY on, in the same spellings the setters take
 * (XV THE LIVE KNOBS). reSID keeps neither as a readable member, so the
 * shim remembers what it was last told — which is exactly the question a
 * test asks: did the knob REACH the chip? */
int sm_sid_get_model(const SmSid *s);
int sm_sid_get_sampling(const SmSid *s);
void sm_sid_write(SmSid *s, unsigned char addr, unsigned char value);
unsigned char sm_sid_read(SmSid *s, unsigned char addr);
/* Clock the chip for up to *cycles_inout cycles, writing at most buflen
 * mono i16 samples into buf. Returns samples written; *cycles_inout gets
 * the cycles that were NOT consumed (buffer filled first). */
int sm_sid_clock(SmSid *s, int *cycles_inout, short *buf, int buflen);
/* Call right AFTER a write that raised voice v's gate. An attack that
 * starts with the envelope counter at 0xff wraps to 0x00 on its first step
 * and freezes there (a real chip does it, too): the note is silent. Full
 * level IS the end of an attack, so the voice goes on to its decay instead.
 * Does nothing in any other state. */
void sm_sid_full(SmSid *s, int v);
/* Per-voice envelope counters (0-255) — the chip's live ADSR levels,
 * via SID::read_state(). Call from the thread that clocks the chip. */
void sm_sid_env(SmSid *s, unsigned char env[3]);

#ifdef __cplusplus
}
#endif

#endif
