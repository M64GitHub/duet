// sid_shim.cpp — see sid_shim.h. The only C++ translation unit we own;
// everything else C++ is vanilla reSID 0.16 in vendor/resid (GPL-2+).

#include <new>

#include "sid.h"
#include "sid_shim.h"

extern "C" {

struct SmSid {
    SID sid;
    /* XV — what this chip was last TOLD, in the shim's own spellings.
     * reSID stores the model only as rebound table pointers inside its
     * sub-objects and never hands the sampling method back, so a test
     * asking "did the live knob reach chip 3?" has nothing to read.
     * These two mirror the setters; nothing else may write them. */
    int model;
    int sampling;
    /* reSID's own constructor defaults (sid.cc: MOS6581 + SAMPLE_FAST). */
    SmSid() : model(0), sampling(0) {}
};

SmSid *sm_sid_create(void)
{
    return new (std::nothrow) SmSid();
}

void sm_sid_destroy(SmSid *s)
{
    delete s;
}

void sm_sid_reset(SmSid *s)
{
    s->sid.reset();
}

void sm_sid_set_model(SmSid *s, int model)
{
    s->sid.set_chip_model(model == 1 ? MOS8580 : MOS6581);
    s->model = model == 1 ? 1 : 0;
}

int sm_sid_set_sampling(SmSid *s, double clock_hz, int method, int sample_rate)
{
    sampling_method m = method == 0   ? SAMPLE_FAST
                        : method == 2 ? SAMPLE_RESAMPLE_INTERPOLATE
                        : method == 3 ? SAMPLE_RESAMPLE_FAST
                                      : SAMPLE_INTERPOLATE;
    if (!s->sid.set_sampling_parameters(clock_hz, m, (double)sample_rate))
        return -1; /* refused: NOTHING changed, so the mirror must not either */
    s->sampling = method;
    return 0;
}

int sm_sid_get_model(const SmSid *s)
{
    return s->model;
}

int sm_sid_get_sampling(const SmSid *s)
{
    return s->sampling;
}

void sm_sid_write(SmSid *s, unsigned char addr, unsigned char value)
{
    s->sid.write(addr & 0x1f, value);
}

unsigned char sm_sid_read(SmSid *s, unsigned char addr)
{
    return s->sid.read(addr & 0x1f);
}

int sm_sid_clock(SmSid *s, int *cycles_inout, short *buf, int buflen)
{
    cycle_count delta_t = *cycles_inout;
    int n = s->sid.clock(delta_t, buf, buflen);
    *cycles_inout = (int)delta_t; // residual cycles back to the caller
    return n;
}

void sm_sid_full(SmSid *s, int v)
{
    SID::State st = s->sid.read_state();
    /* ATTACK at 0xff is only ever a gate-up over a full counter: an attack
     * that climbs there leaves the state in the same step */
    if (st.envelope_state[v] != EnvelopeGenerator::ATTACK || st.envelope_counter[v] != 0xff)
        return;
    st.envelope_state[v] = EnvelopeGenerator::DECAY_SUSTAIN;
    s->sid.write_state(st);
    /* the decay's own rate: reSID takes it from this register's write */
    s->sid.write(v * 7 + 5, (unsigned char)st.sid_register[v * 7 + 5]);
}

void sm_sid_env(SmSid *s, unsigned char env[3])
{
    SID::State st = s->sid.read_state();
    for (int i = 0; i < 3; i++)
        env[i] = (unsigned char)st.envelope_counter[i];
}

} // extern "C"
