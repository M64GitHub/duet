/* sidmaker: SID-Wizard's own SID-Maker, without a screen: a module goes in, a .sid comes out.
 *
 *   sidmaker <folder of SID-Wizard 1.97> <module.swm|.sws|.swt|.swq> <out.sid> [normal] [-v]
 *
 * SID-Maker is a C64 program by Hermit. It comes with SID-Wizard, and it runs here as it is, in his
 * own emulation of a C64 (libcRSID). This file is only what stands around the C64: a disk with one
 * file on it, a keyboard, and somebody who reads the screen and presses RETURN. Nothing in here
 * knows how a module becomes a .sid.
 *
 * What is chosen: the output format SID, and in everything else what SID-Maker offers first: the
 * player type it finds in the module, an 8580, the address $1000. "normal" takes the normal player
 * for every module. -v prints each screen.
 *
 * tools/build-oracle.sh builds it. The protocol of the disk is the one of host/file.c.
 */
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "libcRSID.c" /* whole: the C64 in it is its own */
#include "decompressor.c"

enum { RATE = 44100, STEP = RATE / 200, PATIENCE = 200 * 60 };
enum { OK = 0, OPEN, CLOSE, CHRIN, CHROUT, LOAD, SAVE, CHDIR, NOTFOUND = 0xF1, END = 0xF2, NOINPUT = 0xF4 };
enum { NAME = 0xF6, LEN = 0xF8, STATUS = 0xF9, FROM = 0xFA, TO = 0xFC, DATA = 0xFE };
enum { KEY_NONE = 0, KEY_RETURN = 0x02, KEY_RIGHT = 0x04 }; /* row 0 of the C64's keyboard */

static unsigned char module[65536], result[65536], code[65536], work[65537], list[256];
static int module_size, result_size, code_size, list_size, at, reading, writing, listing, done, key;

#define ram cRSID_C64.RAMbank
static int word_at(int zp) { return ram[zp] | ram[zp + 1] << 8; }
static void stop(const char* why, const char* what) { fprintf(stderr, "sidmaker: %s %s\n", why, what); exit(1); }

static int slurp(const char* path, unsigned char* to, int max) {
    FILE* f = fopen(path, "rb");
    if (!f) stop("cannot open", path);
    int n = (int)fread(to, 1, max, f);
    fclose(f);
    return n;
}

/* the disk ---------------------------------------------------------------- */

static void name_of_file(char* out) {
    int i, n = ram[LEN] < 40 ? ram[LEN] : 40, from = word_at(NAME);
    for (i = 0; i < n; i++) out[i] = (char)tolower(ram[(from + i) & 0xFFFF]);
    out[n] = 0;
}

static void disk(void) {
    char name[41];
    int i, to;
    switch (ram[STATUS]) {
    case OPEN:
        name_of_file(name);
        reading = writing = listing = at = 0;
        if (!strcmp(name, "$")) listing = 1;
        else if (strstr(name, ".sid")) { writing = 1; result_size = 0; }
        else if (strstr(name, ".sw")) reading = 1;
        ram[STATUS] = reading || writing || listing ? OK : NOTFOUND;
        break;
    case LOAD:
        for (i = 2, to = word_at(FROM); i < module_size; i++) ram[to++ & 0xFFFF] = module[i];
        ram[TO] = to & 0xFF;
        ram[TO + 1] = to >> 8;
        ram[STATUS] = OK;
        break;
    case SAVE:
        for (result_size = 0, i = word_at(FROM); i < word_at(TO); i++) result[result_size++] = ram[i];
        done = 1;
        ram[STATUS] = OK;
        break;
    case CLOSE:
        if (writing && result_size) done = 1;
        reading = writing = listing = 0;
        ram[STATUS] = OK;
        break;
    case CHDIR: ram[STATUS] = OK; break;
    }
}

/* one byte at a time; the emulation asks this once for every sample */
void handleCHRIO(void) {
    if (ram[STATUS] == CHRIN) {
        const unsigned char* d = listing ? list : module;
        int n = listing ? list_size : reading ? module_size : 0;
        ram[DATA] = at < n ? d[at] : 0;
        ram[STATUS] = !listing && !reading ? NOINPUT : at < n ? OK : END;
        at++;
    } else if (ram[STATUS] == CHROUT) {
        if (writing && result_size < (int)sizeof result) result[result_size++] = ram[DATA];
        ram[STATUS] = OK;
    }
}

/* the keyboard, and the eyes ----------------------------------------------- */

void EmulateKeyMatrix(void) {
    int row0 = !(cRSID_C64.IObankWR[0xDC00] & 1);
    cRSID_C64.IObankRD[0xDC01] = row0 ? (unsigned char)~key : 0xFF;
}

static void read_screen(char* out) {
    int i, c;
    for (i = 0; i < 1000; i++) {
        c = ram[0x0400 + i] & 0x7F;
        out[i] = c == 0 ? '@' : c < 27 ? 'A' + c - 1 : c < 64 && c >= 32 ? c : c > 64 && c < 91 ? c : '.';
    }
    out[1000] = 0;
}

static void show(const char* s, int key) {
    int r, n;
    printf("--- key %d\n", key);
    for (r = 0; r < 25; r++) {
        for (n = 40; n && (s[r * 40 + n - 1] == ' ' || s[r * 40 + n - 1] == '.'); n--) {}
        if (n) printf("%2d %.*s\n", r, n, s + r * 40);
    }
}

static void run(int ticks) {
    while (ticks-- && !done) {
        int i;
        for (i = 0; i < STEP; i++) cRSID_emulateC64();
        disk();
    }
}

int main(int argc, char** argv) {
    static const char* const kind[4] = {"", "-2SID", "-3SID", "-4SID"};
    char path[1024], now[1001], *kinds;
    int sids, i, turns, verbose = 0, normal = 0, rights = 0;
    if (argc < 4) stop("usage:", "sidmaker <SID-Wizard folder> <module> <out.sid> [normal] [-v]");
    for (i = 4; i < argc; i++) {
        if (!strcmp(argv[i], "-v")) verbose = 1;
        else if (!strcmp(argv[i], "normal")) normal = 1;
        else stop("what is", argv[i]);
    }

    module_size = slurp(argv[2], module, sizeof module);
    if (module_size < 70 || memcmp(module + 2, "SWM", 3)) stop("no SID-Wizard module:", argv[2]);
    kinds = strchr("1STQ", module[5]);
    if (!kinds || !*kinds) stop("unknown kind of module:", argv[2]);
    sids = module[5] == '1' ? 1 : module[5] == 'S' ? 2 : module[5] == 'T' ? 3 : 4;

    /* a disk with one file: its header, the name, the end */
    list[list_size++] = 1;
    list_size += 6;
    list[list_size++] = 'D';
    list[list_size++] = 0;
    list_size += 4;
    i = sprintf((char*)list + list_size, "\"TUNE.SW%c\"", sids == 1 ? 'M' : "STQ"[sids - 2]);
    list_size += i + 1;
    list_size += 4;
    list[list_size++] = 13;

    cRSID_C64instance* c64 = cRSID_createC64(RATE);
    if (!c64) stop("no C64", "");
    snprintf(path, sizeof path, "%s/resources/SID-Maker%s.cmp", argv[1], kind[sids - 1]);
    code_size = slurp(path, code, sizeof code);
    cRSID_C64.SIDchipCount = sids;
    cRSID_setC64(c64);
    cRSID_initC64(c64);
    Compression_decompressorCopyData(code, code_size, work);
    Compression_decompressData(work, code_size, &ram[0x0801 - 2]);
    ram[1] = 0x34;
    cRSID_initCPU(0x0810);
    c64->Finished = c64->Returned = 0;
    cRSID.RealSIDmode = 1;
    cRSID_C64.RealSIDmode = 1;
    cRSID.SelectedSIDmodel = 8580;
    memset(&cRSID_C64.ROMbanks[0xE009], 0, 32); /* the host's clock, for the header's date: none */

    run(200);
    for (turns = 0; turns < 60 && !done; turns++) {
        read_screen(now);
        /* the choices that are not SID-Maker's first: the format, SID is the last of four, and the player */
        int press = KEY_RETURN;
        if (strstr(now, "OUTPUT FORMAT") && !strstr(now, "PLAYER-TYPE VIA") && rights < 3) press = KEY_RIGHT, rights++;
        if (normal && strstr(now, "PLAYER-TYPE VIA") && !strstr(now, "RELOCATION") && !strstr(now, "RIGHT:NORMAL")) press = KEY_RIGHT;
        if (verbose) show(now, press);
        if (strstr(now, "PRESS SPACE")) stop("SID-Maker refuses", argv[2]);
        key = press;
        run(14);
        key = KEY_NONE;
        run(60);
    }
    if (!done || result_size < 0x7C || (memcmp(result, "PSID", 4) && memcmp(result, "RSID", 4)))
        stop("SID-Maker wrote no .sid for", argv[2]);
    FILE* f = fopen(argv[3], "wb");
    if (!f || (int)fwrite(result, 1, result_size, f) != result_size || fclose(f)) stop("cannot write", argv[3]);
    printf("%s: %d bytes, %d SID%s\n", argv[3], result_size, sids, sids > 1 ? "s" : "");
    return 0;
}

/* the sound card that nobody needs */
void* cRSID_initSound(unsigned short rate, unsigned short length) { (void)rate; (void)length; return (void*)1; }
void cRSID_startSound(void) {}
void cRSID_stopSound(void) {}
void cRSID_closeSound(void) {}
