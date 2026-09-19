/* omptick — THE ORACLE'S TICK LAW (s147, T2): omptrace's sibling, one
 * question narrower. It prints the SAMPLE-EXACT frame index of every
 * (order, pattern, row) transition libopenmpt makes, by reading the
 * stream ONE FRAME AT A TIME — omptrace's 64-frame chunks quantize a
 * row start to 1.3 ms and its %9.3f seconds to 1 ms (48 samples), and
 * the question here is whether the oracle's samples-per-tick is
 * floor(2.5*rate/BPM) or the exact rational: at BPM 176 those differ by
 * 0.818 samples per tick, far below either quantum. One frame per call
 * removes the quantum entirely and the answer falls out of a fit over
 * the whole file (tools/omptick.py). Same traps as omptrace (GOTCHAS
 * § The oracle): the FINAL line is the drain tail's post-jump position,
 * NOT a played row; and this links the INSTALLED oracle, so what it
 * prints is what it-ab.sh scores against.
 *
 *   cc $(pkg-config --cflags libopenmpt) -O2 -o /tmp/omptick \
 *      tools/omptick.c $(pkg-config --libs libopenmpt)
 *   /tmp/omptick file.it [rate] [subsong]    (rate 48000, subsong 0)
 *
 * Output: "<frames> <ord> <pat> <row>" per transition, then "END <frames>".
 */
#include <libopenmpt/libopenmpt.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: omptick file.it [rate] [subsong]\n"); return 1; }
    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror("open"); return 1; }
    fseek(f, 0, SEEK_END); long sz = ftell(f); fseek(f, 0, SEEK_SET);
    void *buf = malloc((size_t)sz);
    if (fread(buf, 1, (size_t)sz, f) != (size_t)sz) { perror("read"); return 1; }
    fclose(f);

    openmpt_module *m = openmpt_module_create_from_memory2(
        buf, (size_t)sz, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
    if (!m) { fprintf(stderr, "not a module\n"); return 1; }

    int rate = (argc > 2) ? atoi(argv[2]) : 48000;
    int subsong = (argc > 3) ? atoi(argv[3]) : 0;
    openmpt_module_select_subsong(m, subsong);
    openmpt_module_set_repeat_count(m, 0); /* play once */

    float out[2];
    long frames = 0;
    int last_ord = -1, last_row = -1;
    for (;;) {
        size_t n = openmpt_module_read_interleaved_float_stereo(m, rate, 1, out);
        if (n == 0) break;
        int ord = openmpt_module_get_current_order(m);
        int row = openmpt_module_get_current_row(m);
        int pat = openmpt_module_get_current_pattern(m);
        if (ord != last_ord || row != last_row) {
            /* the frame just consumed is the FIRST of the new row */
            printf("%ld %d %d %d\n", frames, ord, pat, row);
            last_ord = ord; last_row = row;
        }
        frames += (long)n;
    }
    printf("END %ld\n", frames);
    openmpt_module_destroy(m);
    return 0;
}
