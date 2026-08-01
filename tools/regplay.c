/* regplay — replay a sid-movy --swm-trace register stream through
 * libcRSID's SID chip (no CPU) and render WAV. The same-emulator half of
 * the M6b control experiment: regplay(trace) vs sidrender(.sid) puts
 * cRSID on BOTH sides, so any difference is the transport's, not the
 * SID emulation's.
 *
 * Build (same patched lib as sidrender, see tools/sidrender.c):
 *   cc -O2 -w -DCRSID_PLATFORM_PC -o tools/regplay tools/regplay.c \
 *      -I <scratch>/crsid <scratch>/crsid/libcRSID.c
 *
 * Usage: regplay in.trace out.wav fspeed [seconds]
 * Trace records: u32le player-call number, u8 reg, u8 val.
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

/* one output sample, mirroring cRSID_emulateC64's per-sample block but
 * with an idle CPU (7-cycle pace) — registers change only between
 * player calls, exactly like IRQ-driven playback */
static cRSID_Output render_sample (void) {
 unsigned char ic;
 cRSID_Output out;
 while (cRSID_C64.SampleCycleCnt < cRSID_C64.SampleClockRatio) {
  ic = 7;
  cRSID_C64.SampleCycleCnt += ic << CRSID_CLOCK_FRACTIONAL_BITS;
  cRSID_emulateADSRs(&cRSID_C64.SID[1], ic);
 }
 cRSID_C64.SampleCycleCnt -= cRSID_C64.SampleClockRatio;
 if (cRSID_C64.HighQualitySID) {
  if (cRSID_C64.HighQualityResampler) cRSID_emulateHQresampledSIDs();
  else cRSID_emulateOversampledSIDwaves();
  out = *(cRSID_C64.HighQualityResampler ? cRSID_emulateHQresampledSIDoutputs()
                                        : cRSID_emulateOversampledSIDoutputs());
 } else {
  out = *cRSID_emulateLightSIDs();
 }
 return out;
}

int main (int argc, char** argv) {
 if (argc < 4) { fprintf(stderr, "usage: regplay in.trace out.wav fspeed [seconds]\n"); return 1; }
 FILE* tf = fopen(argv[1], "rb");
 if (!tf) { fprintf(stderr, "cannot open %s\n", argv[1]); return 2; }
 int fspeed = atoi(argv[3]);
 if (fspeed < 1) fspeed = 1;

 cRSID_C64instance* C64 = cRSID_createC64(SAMPLERATE);
 if (!C64) return 3;
 cRSID_setSIDmodel(1, 6581);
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
 if (argc > 4) total_calls = (unsigned)(atoi(argv[4]) * 50 * fspeed);

 double samples_per_call = (double)SAMPLERATE / (50.0 * fspeed);

 FILE* out = fopen(argv[2], "wb");
 long long total_samples = (long long)(samples_per_call * total_calls);
 fwrite("RIFF", 1, 4, out); wr32(out, 36 + (unsigned)(total_samples * 4)); fwrite("WAVE", 1, 4, out);
 fwrite("fmt ", 1, 4, out); wr32(out, 16); wr16(out, 1); wr16(out, 2);
 wr32(out, SAMPLERATE); wr32(out, SAMPLERATE * 4); wr16(out, 4); wr16(out, 16);
 fwrite("data", 1, 4, out); wr32(out, (unsigned)(total_samples * 4));

 long rec = 0;
 double sample_acc = 0.0;
 long long written = 0;
 int peak = 0;
 unsigned int call;
 for (call = 0; call < total_calls; call++) {
  /* apply this call's register writes (land at the call boundary) */
  while (rec < nrec) {
   const unsigned char* r = trace + rec * 6;
   unsigned int c = r[0] | (r[1] << 8) | ((unsigned)r[2] << 16) | ((unsigned)r[3] << 24);
   if (c != call) break;
   cRSID_C64.IObankWR[0xD400 + r[4]] = r[5];
   rec++;
  }
  /* render this call's worth of samples through the bare SID */
  sample_acc += samples_per_call;
  while (sample_acc >= 1.0) {
   sample_acc -= 1.0;
   cRSID_Output smp = render_sample();
   int l = (smp.L * cRSID.MainVolume) / 256;
   int r2 = (smp.R * cRSID.MainVolume) / 256;
   if (l > 32767) l = 32767; if (l < -32768) l = -32768;
   if (r2 > 32767) r2 = 32767; if (r2 < -32768) r2 = -32768;
   wr16(out, (unsigned short)(short)l);
   wr16(out, (unsigned short)(short)r2);
   if (l > peak) peak = l; if (-l > peak) peak = -l;
   written++;
  }
 }
 fclose(out);
 fprintf(stderr, "regplay: %u calls, %lld samples, peak %.3f -> %s\n",
         total_calls, written, peak / 32768.0, argv[2]);
 return 0;
}

/* stand-ins for host/audio.c (SDL) + SW-host editor hooks */
void* cRSID_initSound  (unsigned short samplerate, unsigned short buflen) { (void)samplerate; (void)buflen; return (void*)1; }
void  cRSID_startSound (void) {}
void  cRSID_stopSound  (void) {}
void  cRSID_closeSound (void) {}
void  EmulateKeyMatrix (void) {}
void  handleCHRIO (void) {}
