/* regplay — replay a duetracker --swm-trace register stream through
 * libcRSID's SID chip (no CPU) and render WAV. The same-emulator half of
 * the M6b control experiment: regplay(trace) vs sidrender(.sid) puts
 * cRSID on BOTH sides, so any difference is the transport's, not the
 * SID emulation's.
 *
 * Build (same patched lib as sidrender, see tools/sidrender.c):
 *   cc -O2 -w -DCRSID_PLATFORM_PC -o tools/regplay tools/regplay.c \
 *      -I <scratch>/crsid <scratch>/crsid/libcRSID.c
 *
 * Usage: regplay in.trace out.wav fspeed [seconds] [framecycles] [model]
 * Trace records: u32le player-call number, u8 reg, u8 val.
 *
 * Pacing: player calls are spaced framecycles C64 cycles apart
 * (default 19656/fspeed = the PAL vblank raster frame), converted to
 * samples at cRSID's EFFECTIVE clock — NOT 1/50 s and not even the
 * ideal 985248 Hz: cRSID consumes SampleClockRatio>>4 cycles per
 * sample with SampleClockRatio = (985248<<4)/samplerate truncated to
 * integer (20.5 cycles/sample at 48 kHz), so one 19656-cycle vblank
 * frame renders as 958.83 samples, not 957.55. Pacing regplay with the
 * same integer math keeps the A/B drift-free (verified: measured cRSID
 * call period 958.8247 samples over 1500 calls). sidrender prints the
 * tune's actual framecycles — pass it through for multispeed tunes.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* include the lib as one translation unit: the per-sample SID entry
 * (cRSID_emulateHQresampledSID) is static inside SID.c */
#include "libcRSID.c"

static void wr32 (FILE* f, unsigned int v)   { fputc(v, f); fputc(v >> 8, f); fputc(v >> 16, f); fputc(v >> 24, f); }
static void wr16 (FILE* f, unsigned short v) { fputc(v, f); fputc(v >> 8, f); }

#undef SAMPLERATE
#define SAMPLERATE 48000

/* Cycle-paced rendering, mirroring cRSID_emulateC64's per-sample block
 * with an idle CPU (7-cycle chunks). Register writes are interleaved at
 * ~instruction spacing (see WRITE_GAP_CYCLES) instead of being slammed
 * at the call boundary: SID-Wizard hard restart manipulates the ADSR
 * counters with precisely-timed write sequences, and applying a call's
 * writes at one instant audibly changes envelope attacks (~30 % RMS on
 * HR-heavy tunes like bronkosaurus). */
static FILE*     g_out;
static long long g_written;
static int       g_peak;

static void emit_sample (void) {
 cRSID_Output out;
 int l, r;
 if (cRSID_C64.HighQualitySID) {
  if (cRSID_C64.HighQualityResampler) cRSID_emulateHQresampledSIDs();
  else cRSID_emulateOversampledSIDwaves();
  out = *(cRSID_C64.HighQualityResampler ? cRSID_emulateHQresampledSIDoutputs()
                                        : cRSID_emulateOversampledSIDoutputs());
 } else {
  out = *cRSID_emulateLightSIDs();
 }
 l = (out.L * cRSID.MainVolume) / 256;
 r = (out.R * cRSID.MainVolume) / 256;
 if (l > 32767) l = 32767; if (l < -32768) l = -32768;
 if (r > 32767) r = 32767; if (r < -32768) r = -32768;
 wr16(g_out, (unsigned short)(short)l);
 wr16(g_out, (unsigned short)(short)r);
 if (l > g_peak) g_peak = l; if (-l > g_peak) g_peak = -l;
 g_written++;
}

/* advance the emulation by n C64 cycles, emitting samples as they
 * complete (20.5 cycles/sample at 48 kHz via the integer clock) */
static void run_cycles (long n) {
 while (n > 0) {
  unsigned char ic = (n >= 7) ? 7 : (unsigned char)n;
  n -= ic;
  cRSID_C64.SampleCycleCnt += ic << CRSID_CLOCK_FRACTIONAL_BITS;
  cRSID_emulateADSRs(&cRSID_C64.SID[1], ic);
  if (cRSID_C64.SampleCycleCnt >= cRSID_C64.SampleClockRatio) {
   cRSID_C64.SampleCycleCnt -= cRSID_C64.SampleClockRatio;
   emit_sample();
  }
 }
}

int main (int argc, char** argv) {
 if (argc < 4) { fprintf(stderr, "usage: regplay in.trace out.wav fspeed [seconds] [framecycles] [model]\n"); return 1; }
 FILE* tf = fopen(argv[1], "rb");
 if (!tf) { fprintf(stderr, "cannot open %s\n", argv[1]); return 2; }
 int fspeed = atoi(argv[3]);
 if (fspeed < 1) fspeed = 1;
 double framecycles = 19656.0 / fspeed; /* PAL vblank raster frame per call */
 if (argc > 5) framecycles = atof(argv[5]);

 cRSID_C64instance* C64 = cRSID_createC64(SAMPLERATE);
 if (!C64) return 3;
 /* SID model must match the .sid export being A/B'd — SID-Wizard
  * tunes are near-universally 8580 (sidrender prints each tune's) */
 cRSID_setSIDmodel(1, (unsigned short)(argc > 6 ? atoi(argv[6]) : 8580));
 cRSID_initSIDchip(&cRSID_C64.SID[1]);
 cRSID.MainVolume = 255;
 cRSID.Paused = 0;

 fseek(tf, 0, SEEK_END); long tsize = ftell(tf); fseek(tf, 0, SEEK_SET);
 unsigned char* trace = malloc(tsize);
 fread(trace, 1, tsize, tf); fclose(tf);
 long nrec = tsize / 6;

 /* total calls = last call number + 1 (or from seconds argument) */
 unsigned int total_calls = 0;
 if (nrec > 0) {
  const unsigned char* last = trace + (nrec - 1) * 6;
  total_calls = (last[0] | (last[1] << 8) | ((unsigned)last[2] << 16) | ((unsigned)last[3] << 24)) + 1;
 }
 /* cRSID's integer sample clock: (cycles<<4)/rate truncated, i.e. 20.5
  * cycles/sample at 48 kHz — mirror it exactly or the A/B drifts */
 long ratio16 = ((long)CRSID_PAL_CPUCLK << 4) / SAMPLERATE;
 double samples_per_call = framecycles * 16.0 / (double)ratio16;
 if (argc > 4) total_calls = (unsigned)(atoi(argv[4]) * SAMPLERATE / samples_per_call);

 g_out = fopen(argv[2], "wb");
 /* the trace numbers calls the way the C64 makes them (call 1 is the
  * first), so call 0 is already the idle period cRSID renders between
  * INIT and the first play call — no extra lead to add here */
 long long total_samples = (long long)(samples_per_call * total_calls);
 fwrite("RIFF", 1, 4, g_out); wr32(g_out, 36 + (unsigned)(total_samples * 4)); fwrite("WAVE", 1, 4, g_out);
 fwrite("fmt ", 1, 4, g_out); wr32(g_out, 16); wr16(g_out, 1); wr16(g_out, 2);
 wr32(g_out, SAMPLERATE); wr32(g_out, SAMPLERATE * 4); wr16(g_out, 4); wr16(g_out, 16);
 fwrite("data", 1, 4, g_out); wr32(g_out, (unsigned)(total_samples * 4));

 enum { WRITE_GAP_CYCLES = 24 }; /* ~store+glue instruction pace */
 long rec = 0;
 double cycacc = 0.0;
 unsigned int call;
 /* cRSID runs the .sid INIT at sample 0 and the first play call ONE CALL
  * PERIOD later (FrameCycleCnt starts at 0 and the play address is only
  * entered once it reaches FrameCycles — probed at 19656 cycles for a 1x
  * tune and 4913 for lenore at 4x, i.e. one period either way). The trace
  * carries that: its first record is call 1, so the loop's empty call 0
  * IS the idle. (An old 0-based trace replays one call early here.) */
 for (call = 0; call < total_calls; call++) {
  long budget, spent = 0;
  cycacc += framecycles;
  budget = (long)cycacc; cycacc -= budget;
  /* interleave this call's writes at instruction-ish spacing */
  while (rec < nrec) {
   const unsigned char* r = trace + rec * 6;
   unsigned int c = r[0] | (r[1] << 8) | ((unsigned)r[2] << 16) | ((unsigned)r[3] << 24);
   if (c != call) break;
   cRSID_C64.IObankWR[0xD400 + r[4]] = r[5];
   rec++;
   if (spent + WRITE_GAP_CYCLES < budget / 2) {
    run_cycles(WRITE_GAP_CYCLES);
    spent += WRITE_GAP_CYCLES;
   }
  }
  run_cycles(budget - spent);
 }
 fclose(g_out);
 fprintf(stderr, "regplay: %u calls, %lld samples, peak %.3f -> %s\n",
         total_calls, g_written, g_peak / 32768.0, argv[2]);
 return 0;
}

/* stand-ins for host/audio.c (SDL) + SW-host editor hooks */
void* cRSID_initSound  (unsigned short samplerate, unsigned short buflen) { (void)samplerate; (void)buflen; return (void*)1; }
void  cRSID_startSound (void) {}
void  cRSID_stopSound  (void) {}
void  cRSID_closeSound (void) {}
void  EmulateKeyMatrix (void) {}
void  handleCHRIO (void) {}
