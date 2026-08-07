/* omptrace — the TRANSPORT ORACLE (I.3d+, session 31): print every
 * (order, pattern, row) transition of a module as libopenmpt plays it,
 * with timestamps. For row-walk semantics a WAV correlation is a blunt
 * instrument; this latch stream is the reference's exact walk — the
 * sbx-priority five-pass carry was undeniable in one trace after hours
 * of code-reading ambiguity. Two traps (GOTCHAS § The oracle): the
 * FINAL line is the drain tail reporting the post-jump position, NOT a
 * played row (count rows against `openmpt123 --info`'s duration); and
 * this links the INSTALLED oracle (brew libopenmpt), so what it prints
 * is what it-ab.sh scores against.
 *
 *   cc $(pkg-config --cflags libopenmpt) -o /tmp/omptrace \
 *      tools/omptrace.c $(pkg-config --libs libopenmpt)
 *   /tmp/omptrace file.it [subsong]     (subsong -1 = play-all, default 0)
 */
#include <libopenmpt/libopenmpt.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: omptrace file.it [subsong]\n"); return 1; }
    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror("open"); return 1; }
    fseek(f, 0, SEEK_END); long sz = ftell(f); fseek(f, 0, SEEK_SET);
    void *buf = malloc((size_t)sz);
    if (fread(buf, 1, (size_t)sz, f) != (size_t)sz) { perror("read"); return 1; }
    fclose(f);

    openmpt_module *m = openmpt_module_create_from_memory2(
        buf, (size_t)sz, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
    if (!m) { fprintf(stderr, "not a module\n"); return 1; }

    int subsong = (argc > 2) ? atoi(argv[2]) : 0;
    openmpt_module_select_subsong(m, subsong);
    openmpt_module_set_repeat_count(m, 0); /* play once */

    float out[64 * 2]; /* 64-frame chunks: 1.3 ms position resolution */
    long frames = 0;
    int last_ord = -1, last_row = -1;
    for (;;) {
        size_t n = openmpt_module_read_interleaved_float_stereo(m, 48000, 64, out);
        if (n == 0) break;
        int ord = openmpt_module_get_current_order(m);
        int row = openmpt_module_get_current_row(m);
        int pat = openmpt_module_get_current_pattern(m);
        if (ord != last_ord || row != last_row) {
            printf("%9.3f  ord %3d  pat %3d  row %3d\n",
                   (double)frames / 48000.0, ord, pat, row);
            last_ord = ord; last_row = row;
        }
        frames += (long)n;
    }
    printf("END %.3f s\n", (double)frames / 48000.0);
    openmpt_module_destroy(m);
    return 0;
}
