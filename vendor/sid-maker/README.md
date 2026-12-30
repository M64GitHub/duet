# SID-Maker

Four C64 programs by Hermit (Mihály Horváth), out of SID-Wizard 1.97. They turn a
SID-Wizard module into a `.sid`. DUET runs them on a 6510 of its own when it exports a
`.sid` ([src/sidmaker/](../../src/sidmaker/)), and these files are
Hermit's own, unchanged. In memory DUET mends one thing before it starts them: a lost carry, that
put the pointers of the tempo programs and chords 256 bytes too low when a page ended just before
them (`mend` in `sidmaker.zig`).

| file | for | unpacked from, in SID-Wizard 1.97 |
|---|---|---|
| `SID-Maker.prg` | `.swm`, 1 SID | `resources/SID-Maker.cmp` |
| `SID-Maker-2SID.prg` | `.sws`, 2 SIDs | `resources/SID-Maker-2SID.cmp` |
| `SID-Maker-3SID.prg` | `.swt`, 3 SIDs | `resources/SID-Maker-3SID.cmp` |
| `SID-Maker-4SID.prg` | `.swq`, 4 SIDs | `resources/SID-Maker-4SID.cmp` |

Each is the memory from `$0801` on, behind its two address bytes, as it stands when the
program starts (`SYS 2064`). These are the builds for Hermit's own emulation: they ask the
emulation for the SID's model (`$D41F`) and for the line "released" (`$E009`), where a C64
would measure the first and leave the second empty. Their source is
`native/sources/exporter.asm`.

A `.cmp` file is packed, and Hermit's `native/sources/tools/decompressor.c` unpacks it:

```c
/* cc -w -I <SID-Wizard>/native/sources/tools -o unpack unpack.c
   ./unpack < <SID-Wizard>/resources/SID-Maker.cmp > SID-Maker.prg */
#include <stdio.h>
#include "decompressor.c"
static unsigned char in[65536], work[65537], out[65536];
int main(void) {
    int n = (int)fread(in, 1, sizeof in, stdin);
    Compression_decompressorCopyData(in, n, work);
    fwrite(out, 1, Compression_decompressData(work, n, out), stdout);
    return 0;
}
```

The licence is SID-Wizard's: *2026 Hermit (Mihaly Horvath) with WTF licence. (Do what the
frick you want with this code, but mentioning me if you use it would still be nice.)*
[The whole text](../../examples/webplay/LICENSES/SID-Wizard-WTFPL.txt) is in this repository.
SID-Wizard: <https://sourceforge.net/projects/sid-wizard/>
