/* sidrender — render a .sid file to WAV via libcRSID (Hermit's own
 * C64+SID emulation, WTF license), bare-emulation build (no SDL).
 *
 * The M6b oracle: SID-Wizard's SID-Maker exports of the example tunes
 * rendered with the same emulation the SW host app uses, A/B'd against
 * our .swm playback (tools/swm_compare.py).
 *
 * Build:
 *   cc -O2 -o tools/sidrender tools/sidrender.c \
 *      -I ../SID-Wizard-1.97-sources-examples/libcRSID \
 *      ../SID-Wizard-1.97-sources-examples/libcRSID/libcRSID.c
 *
 * Usage: sidrender tune.sid out.wav seconds [subtune] [SIDs]
 *
 * SIDs is 1 to 4. The emulation does not read it out of the file, and without it only the writes
 * to the first SID are heard and traced.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "libcRSID.h"
#include "C64/C64.h" /* bare-emulation API: cRSID_createC64 / instance type */

static void wr32 (FILE* f, unsigned int v)   { fputc(v, f); fputc(v >> 8, f); fputc(v >> 16, f); fputc(v >> 24, f); }
static void wr16 (FILE* f, unsigned short v) { fputc(v, f); fputc(v >> 8, f); }

int main (int argc, char** argv) {
 enum { SAMPLERATE = 48000 };
 if (argc < 4) { fprintf(stderr, "usage: sidrender tune.sid out.wav seconds [subtune] [SIDs]\n"); return 1; }
 const char* sidpath = argv[1];
 const char* wavpath = argv[2];
 int seconds = atoi(argv[3]);
 int subtune = (argc > 4) ? atoi(argv[4]) : 1;

 static unsigned char filedata[0x10000 + 0x100];
 FILE* f = fopen(sidpath, "rb");
 if (!f) { fprintf(stderr, "cannot open %s\n", sidpath); return 2; }
 int size = (int)fread(filedata, 1, sizeof filedata, f);
 fclose(f);

 cRSID_C64instance* C64 = cRSID_createC64(SAMPLERATE);
 if (!C64) { fprintf(stderr, "cRSID init failed\n"); return 3; }
 int sids = (argc > 5) ? atoi(argv[5]) : 1;
 if (sids < 1 || sids > 4) { fprintf(stderr, "1 to 4 SIDs\n"); return 1; }
 C64->SIDchipCount = sids;
 cRSID_SIDheader* header = cRSID_processSIDfileData(filedata, size);
 if (!header) { fprintf(stderr, "bad SID file\n"); return 4; }
 cRSID_initSIDtune(header, (char)subtune);
 cRSID.MainVolume = 255; /* we bypass cRSID_init (SDL); set its defaults */
 cRSID.Paused = 0;
 cRSID.PlaybackSpeed = 1;
 { /* the bare-emulation path never applies the header's SID model
    * (cRSID_setSIDmodels lives in the SDL front-end) — do it here;
    * model 0 would render as a 6581/8580 chimera */
  int m = (header->ModelFormatStandard & 0x30) >= 0x20 ? 8580 : 6581;
  cRSID_setSIDmodel(1, (unsigned short)m);
 }
 /* actual player-call period (vblank raster frame or the CIA timer the
  * exported player's init programmed) — feed this to regplay/trace_diff.
  * Also the SID model cRSID chose from the header — regplay must match
  * (nearly all SW exports are 8580; regplay's old default was 6581). */
 fprintf(stderr, "sidrender: framecycles %d (%.4f Hz) model %d\n",
         cRSID.FrameCycles, 985248.0 / cRSID.FrameCycles,
         cRSID_getSIDmodel(1));

 long long total = (long long)seconds * SAMPLERATE;
 FILE* out = fopen(wavpath, "wb");
 if (!out) { fprintf(stderr, "cannot write %s\n", wavpath); return 5; }
 /* WAV header: PCM16 stereo */
 fwrite("RIFF", 1, 4, out); wr32(out, 36 + (unsigned int)(total * 4)); fwrite("WAVE", 1, 4, out);
 fwrite("fmt ", 1, 4, out); wr32(out, 16); wr16(out, 1); wr16(out, 2);
 wr32(out, SAMPLERATE); wr32(out, SAMPLERATE * 4); wr16(out, 4); wr16(out, 16);
 fwrite("data", 1, 4, out); wr32(out, (unsigned int)(total * 4));

 extern FILE* g_regtrace_file;
 extern long long g_regtrace_sample;
 {
  const char* tp = getenv("REGTRACE");
  if (tp) g_regtrace_file = fopen(tp, "w");
 }
 long long i; int peak = 0;
 for (i = 0; i < total; i++) {
  g_regtrace_sample = i;
  cRSID_Output o = cRSID_generateSample();
  int l = o.L, r = o.R;
  if (l > 32767) l = 32767; if (l < -32768) l = -32768;
  if (r > 32767) r = 32767; if (r < -32768) r = -32768;
  wr16(out, (unsigned short)(short)l);
  wr16(out, (unsigned short)(short)r);
  if (l > peak) peak = l; if (-l > peak) peak = -l;
 }
 fclose(out);
 fprintf(stderr, "sidrender: %ds \"%s\" peak %.3f -> %s\n",
         seconds, header->Title, peak / 32768.0, wavpath);
 return 0;
}

/* ---- headless stand-ins for host/audio.c (SDL) ---------------------- */
void* cRSID_initSound  (unsigned short samplerate, unsigned short buflen) { (void)samplerate; (void)buflen; return (void*)1; }
void  cRSID_startSound (void) {}
void  cRSID_stopSound  (void) {}
void  cRSID_closeSound (void) {}

/* sample generation, lifted from host/audio.c cRSID_generateSample()
 * minus the SDL plumbing: emulate one output sample, apply MainVolume,
 * saturate to 16 bits. */
cRSID_Output cRSID_generateSample (void) {
 enum { MIX_SCALING = 256 };
 static cRSID_Output out;
 if (cRSID.Paused) { out.L = out.R = 0; return out; }
 out = *cRSID_emulateC64();
 out.L = (out.L * cRSID.MainVolume) / MIX_SCALING;
 out.R = (out.R * cRSID.MainVolume) / MIX_SCALING;
 if (out.L >= 32767) out.L = 32767; else if (out.L <= -32768) out.L = -32768;
 if (out.R >= 32767) out.R = 32767; else if (out.R <= -32768) out.R = -32768;
 return out;
}

/* link stubs: SW-host editor hooks (unused for headless rendering) */
void EmulateKeyMatrix (void) {}
void handleCHRIO (void) {}
