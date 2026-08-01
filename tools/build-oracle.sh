#!/bin/sh
# Build the M6b oracle tools (sidrender + regplay) against a patched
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
/* --- sid-movy oracle: optional SID register write trace ------------- */
#include <stdio.h>
FILE* g_regtrace_file = 0;
long long g_regtrace_sample = 0;
static void regtrace (unsigned short address, unsigned char data) {
 if (g_regtrace_file && 0xD400 <= address && address <= 0xD418)
  fprintf(g_regtrace_file, "%lld %02X %02X\\n", g_regtrace_sample, address & 0x1F, data);
}
/* -------------------------------------------------------------------- */
'''
s = s.replace(
    'static INLINE void wr (FASTVAR unsigned short address, FASTVAR unsigned char data) {\n *cRSID_getMemWritePtr(address)=data;',
    hook + 'static INLINE void wr (FASTVAR unsigned short address, FASTVAR unsigned char data) {\n regtrace(address, data);\n *cRSID_getMemWritePtr(address)=data;')
s = s.replace(
    'static INLINE void wr2 (FASTVAR unsigned short address, FASTVAR unsigned char data) { //PSID-hack specific memory-write\n FASTVAR int Tmp;\n *cRSID_getMemWritePtr(address)=data;',
    'static INLINE void wr2 (FASTVAR unsigned short address, FASTVAR unsigned char data) { //PSID-hack specific memory-write\n FASTVAR int Tmp;\n regtrace(address, data);\n *cRSID_getMemWritePtr(address)=data;')
open(p, 'w').write(s)
PYEOF

cc -O2 -w -DCRSID_PLATFORM_PC -o tools/sidrender tools/sidrender.c \
   -I "$BUILD/crsid" "$BUILD/crsid/libcRSID.c"
cc -O2 -w -DCRSID_PLATFORM_PC -o tools/regplay tools/regplay.c \
   -I "$BUILD/crsid"
echo "built tools/sidrender + tools/regplay (lib build dir: $BUILD)"
