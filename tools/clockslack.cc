// THE CHIP CLOCK SLACK — the measurement harness (s135). Three budget
// formulas around the REAL reSID, each on two roads: a REFERENCE chip
// rendered in tick-aligned 960-sample calls and a HOST chip rendered in
// 100-frame buffers cut at the ticks (9 x 100 + 60 = 960, the way the
// rack cuts a span at a buffer edge). A register write (voice 1's
// frequency, alternating) lands between the calls at every tick.
//
//   zig c++ -O2 -DVERSION='"0.16"' -I vendor/resid tools/clockslack.cc \
//       vendor/resid/*.cc -o /tmp/clockslack && /tmp/clockslack 25
//
// Reported per formula: reSID's exit-1 events on the host road ("budget
// exhausted" — the chip clocked AHEAD of the last sample), calls that
// came back short, the first minute a sample differs between the two
// roads, the largest difference and the diff/signal RMS. What it
// measured (25 minutes, interpolate, 48 kHz — BATTERY § THE CHIP CLOCK
// SLACK carries the numbers): the old `need x cps + 8` budget exhausts
// at the FIRST TWO calls only (the +8 then stacks forever) and the two
// late writes leave a permanent phase offset, RMS 0.055; s131's
// `int(acc) + 64` over an f64 accumulator is chunk-invariant (RMS 0)
// but drifts against reSID's fixed-point cycles_per_sample and takes
// the exit-1 road at every call after minute 15; the s135 form — no
// accumulator, (need + 2) samples' cycles as the ceiling — never does.
#include "sid.h"
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <vector>

static const double CLOCK = 985248.0;
static const int RATE = 48000;
static const double CPS = CLOCK / RATE;

struct Road {
    SID sid;
    double acc = 0;
    long exit1 = 0;   // budget exhausted before/at the buffer's end
    long short_calls = 0; // m < need
    Road(int method) {
        sid.set_chip_model(MOS8580);
        sid.set_sampling_parameters(CLOCK, (sampling_method)method, RATE);
        sid.reset();
        sid.write(24, 0x0F);
        sid.write(0, 0x00); sid.write(1, 0x1C);
        sid.write(5, 0x22); sid.write(6, 0x8C);
        sid.write(4, 0x21);
    }
    // formula 0 = today (+8 slack, accumulator); 1 = s131 (acc + 64 margin);
    // 2 = no accumulator, (need+2) samples' cycles as the ceiling
    void render(int formula, short* buf, int n) {
        int written = 0;
        while (written < n) {
            int need = n - written;
            cycle_count cyc;
            if (formula == 0) { acc += need * CPS + 8.0; cyc = (cycle_count)acc; }
            else if (formula == 1) { acc += need * CPS; cyc = (cycle_count)acc + 64; }
            else { cyc = (cycle_count)ceil((need + 2) * CPS); }
            cycle_count before = cyc;
            int m = sid.clock(cyc, buf + written, need);
            if (formula != 2) acc -= (double)(before - cyc);
            if (m < need) short_calls++;
            if (cyc == 0) exit1++;
            written += m;
            if (m == 0 && cyc == before) { fprintf(stderr, "no progress\n"); exit(1); }
        }
    }
};

int main(int argc, char** argv) {
    int minutes = argc > 1 ? atoi(argv[1]) : 25;
    int method = argc > 2 ? atoi(argv[2]) : 1; // 1 = SAMPLE_INTERPOLATE
    const int TICK = 960, HOST = 100;
    long total = (long)minutes * 60 * RATE;
    long ticks = total / TICK;
    // reSID's fixed-point cps vs the f64 one — the drift per sample
    double cps_fixed = (double)(cycle_count)(CPS * 65536 + 0.5) / 65536.0;
    printf("cps f64 %.9f  fixed %.9f  drift %.3e cycles/sample -> 64 cycles at %.1f min\n",
        CPS, cps_fixed, cps_fixed - CPS, 64.0 / ((cps_fixed - CPS) * RATE) / 60.0);
    for (int f = 0; f < 3; f++) {
        Road ref(method), host(method);
        std::vector<short> a(TICK), b(TICK);
        double e2 = 0, s2 = 0; long first_diff = -1; long maxabs = 0;
        for (long t = 0; t < ticks; t++) {
            unsigned char hi = (t & 1) ? 0x1C : 0x2A; // the write between calls: alternate the pitch
            ref.sid.write(1, hi); host.sid.write(1, hi);
            ref.render(f, a.data(), TICK);
            int off = 0;
            while (off < TICK) { int n = TICK - off < HOST ? TICK - off : HOST; host.render(f, b.data() + off, n); off += n; }
            for (int i = 0; i < TICK; i++) {
                double d = (double)a[i] - b[i];
                if (d != 0 && first_diff < 0) first_diff = t * TICK + i;
                if (labs(a[i] - b[i]) > maxabs) maxabs = labs(a[i] - b[i]);
                e2 += d * d; s2 += (double)a[i] * a[i];
            }
        }
        const char* name[] = { "today  (+8 slack, accumulator)", "s131   (acc, +64 margin)      ", "no acc ((need+2) samples)     " };
        printf("%s  exit1 %ld  short-calls %ld  first diff %s  max|diff| %ld  diff/signal RMS %.4g\n",
            name[f], host.exit1, host.short_calls,
            first_diff < 0 ? "NONE" : ({ static char s[32]; snprintf(s, 32, "at %.2f min", first_diff / (double)RATE / 60.0); s; }),
            maxabs, s2 > 0 ? sqrt(e2 / s2) : 0.0);
    }
    return 0;
}
