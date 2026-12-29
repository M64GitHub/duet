#!/bin/sh
# Build the M6b oracle tools (sidrender + regplay, and sidmaker) against a patched
# private copy of SID-Wizard's libcRSID (WTF license, Hermit).
#
# Patches applied to the copy (never to the SW tree):
#  - host/audio.c include stubbed out (no SDL; stand-ins live in the tools)
#  - CPU.c write path gains an optional SID register trace
#    (REGTRACE=<file> env var on sidrender)
#  - resources/KERNAL.h generated from host/KERNAL.bin via bin2array
#
# Usage: tools/build-oracle.sh [path-to-SID-Wizard-tree] [build-dir]
set -e
SW="${1:-../SID-Wizard-1.97-sources-examples}"
BUILD="${2:-.oracle-build}"

rm -rf "$BUILD"
mkdir -p "$BUILD"
cp -r "$SW/libcRSID" "$BUILD/crsid"
cp "$SW/SIDwizard.h" "$BUILD/"
mkdir -p "$BUILD/resources"

# KERNAL.h (generated array from the KERNAL binary)
cc -O2 -w -o "$BUILD/bin2array" "$SW/libcRSID/tools/bin2array.c" 2>/dev/null ||
  cc -O2 -w -o "$BUILD/bin2array" "$SW/resources/tools/bin2array.c"
"$BUILD/bin2array" "$SW/host/KERNAL.bin" "$BUILD/resources/KERNAL.h"

# patch 1: no SDL audio in the lib (tools provide sample-pump stand-ins)
sed -i '' 's|#include "host/audio.c"|/* audio.c stubbed for headless render */|' \
  "$BUILD/crsid/libcRSID.c" 2>/dev/null ||
  sed -i 's|#include "host/audio.c"|/* audio.c stubbed for headless render */|' \
    "$BUILD/crsid/libcRSID.c"

# patch 2: SID register write trace hook in the CPU store path
python3 - "$BUILD/crsid/C64/CPU.c" << 'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
hook = '''
/* --- DUET oracle: optional SID register write trace -------------
   Traces ALL of cRSID's SID chips (a 2SID export writes $D400 AND
   $D420), and encodes which chip in bits 5-6 of the register byte —
   the same packing our --swm-trace uses, so 1SID traces are unchanged
   byte for byte and a multi-SID pair still diffs as one stream. */
#include <stdio.h>
FILE* g_regtrace_file = 0;
long long g_regtrace_sample = 0;
static void regtrace (unsigned short address, unsigned char data) {
 int i;
 if (!g_regtrace_file) return;
 for (i = 1; i <= 4; i++) {
  unsigned short base = cRSID_C64.SID[i].BaseAddress;
  if (base && base <= address && address <= base + 0x18) {
   fprintf(g_regtrace_file, "%lld %02X %02X\\n", g_regtrace_sample,
           ((address - base) & 0x1F) | ((i - 1) << 5), data);
   return;
  }
 }
}
/* -------------------------------------------------------------------- */
'''
s = s.replace(
    'static INLINE void wr (FASTVAR unsigned short address, FASTVAR unsigned char data) {\n *cRSID_getMemWritePtr(address)=data;',
    hook + 'static INLINE void wr (FASTVAR unsigned short address, FASTVAR unsigned char data) {\n regtrace(address, data);\n *cRSID_getMemWritePtr(address)=data;')
s = s.replace(
    'static INLINE void wr2 (FASTVAR unsigned short address, FASTVAR unsigned char data) { //PSID-hack specific memory-write\n FASTVAR int Tmp;\n *cRSID_getMemWritePtr(address)=data;',
    'static INLINE void wr2 (FASTVAR unsigned short address, FASTVAR unsigned char data) { //PSID-hack specific memory-write\n FASTVAR int Tmp;\n regtrace(address, data);\n *cRSID_getMemWritePtr(address)=data;')

# patch 3: CPU-state probe (CPROBE=<hex PC> env on sidrender) — dumps the
# registers + two player variables into the REGTRACE file whenever the
# emulated 6502 reaches that PC. This is how the M6c HARDRST carry quirk
# was pinned down: probe the shipped player's WRPITCH adc, bisect the C
# flag along the path. (tools/dis6502.py finds the PCs to probe.)
#
# The two variables are player-table BASES indexed by X (the track), so
# they are per-tune: PROBE1/PROBE2 name them in hex, defaulting to the
# flashitback layout the carry hunt used (FREQLO $1021, DETUNER $1090).
# Session 20 pointed them at PTNGATE to pin the bare-instrument bug:
#   CPROBE=181D PROBE1=1027 PROBE2=1026 REGTRACE=x tools/sidrender ...
# (A is the raw WF-table byte, V1 the PTNGATE mask that eats it.)
probe = '''
 PrevPC = cRSID_C64.CPU.PC;
 { /* DUET oracle: CPU-state probe at a given PC (env CPROBE=hex) */
  static int probe_pc = -2; static int probe_v1, probe_v2;
  if (probe_pc == -2) {
   const char* e = getenv("CPROBE"); probe_pc = e ? (int)strtol(e, 0, 16) : -1;
   e = getenv("PROBE1"); probe_v1 = e ? (int)strtol(e, 0, 16) : 0x1021;
   e = getenv("PROBE2"); probe_v2 = e ? (int)strtol(e, 0, 16) : 0x1090;
  }
  if ((int)cRSID_C64.CPU.PC == probe_pc && g_regtrace_file)
   fprintf(g_regtrace_file, "# probe s=%lld PC=%04X C=%d X=%d A=%02X Y=%02X V1=%02X V2=%02X\\n",
           g_regtrace_sample, cRSID_C64.CPU.PC, cRSID_C64.CPU.ST & 1, cRSID_C64.CPU.X,
           cRSID_C64.CPU.A, cRSID_C64.CPU.Y,
           cRSID_C64.RAMbank[probe_v1 + cRSID_C64.CPU.X], cRSID_C64.RAMbank[probe_v2 + cRSID_C64.CPU.X]);
 }
'''
old = " PrevPC = cRSID_C64.CPU.PC;    //if (cRSID_C64.CPU.PC==cRSID.InitAddress)"
s = s.replace(old, probe + "    //if (cRSID_C64.CPU.PC==cRSID.InitAddress)")
s = s.replace('/* --- DUET oracle: optional SID register write trace ------------- */\n#include <stdio.h>',
              '/* --- DUET oracle: optional SID register write trace ------------- */\n#include <stdio.h>\n#include <stdlib.h>')
open(p, 'w').write(s)
PYEOF

cc -O2 -w -DCRSID_PLATFORM_PC -o tools/sidrender tools/sidrender.c \
   -I "$BUILD/crsid" "$BUILD/crsid/libcRSID.c"
cc -O2 -w -DCRSID_PLATFORM_PC -o tools/regplay tools/regplay.c \
   -I "$BUILD/crsid"
cc -O2 -w -DCRSID_PLATFORM_PC -o "$BUILD/sidmaker" tools/sidmaker.c \
   -I "$BUILD/crsid" -I "$SW/native/sources/tools"
echo "built tools/sidrender + tools/regplay + $BUILD/sidmaker (lib build dir: $BUILD)"
