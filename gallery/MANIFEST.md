# THE GALLERY — what ships with the web player, and where it came from

`gallery/` is a **product**, not a fixture. `tests/corpus/` holds files
that exist to be measured; this folder holds music that exists to be
*heard* — the songs `zig build wasm` installs into `zig-out/web/songs/`
and the page lists under [FILES].

**The rule for everything here: a song ships only if its licence allows
redistribution, and only with its author, its licence and its source
written down.** `songs.json` is that list in machine-readable form — the
page reads it, and the file list shows every song's licence. This
file is the same thing in prose. `songs.json` is written by
`node tools/gallery-manifest.mjs`, which reads each file's own header
(a project's `.name`, a module's `AUTHOR:TITLE`, an `.it`'s title) and
adds what the file cannot say from the tables in that script; `--check`
says whether it is current, and `--verify` opens and plays every song
here through `zig-out/web/duet.wasm`.

25 songs, 24 MB: 18 by m64, 7 Impulse Tracker modules by other musicians.

---

## `songs/` — m64's songs (18, 22 MB)

(C) 2026 m64, and free to use, change and pass on: the licence is the
WTFPL, in `songs/LICENSE.txt`.

**The sounds.** The kicks are made by hand, in code. The drums are modelled with a
small tool after the 606, the 707 and other classics. The wavetables are
computed.

A project (`.zon`) and its song files (`.it`, `.swm`) stand side by side and are
one song, so only the project is listed. What a project says about itself:

| file | title | what it says |
|---|---|---|
| `acid/aqua-regia.zon` | AQUA REGIA | Acid trance: a 6581 plays the 303, a wavetable answers, and both dissolve a tune in F# phrygian. |
| `acid/curare.zon` | CURARE | STRYCHNINE's evil twin: the same riff and tune, forwards and backwards, and in the second half over another floor. |
| `acid/litmus-jack.zon` | LITMUS JACK | Acid house: one silver box, one bar, and what a hand on the knobs makes of it. |
| `acid/monkshood.zon` | MONKSHOOD | HEMLOCK's evil twin, a SID special: four chips are four monks, and they learn to sing together. |
| `acid/oleum.zon` | OLEUM | SID VITRIOL's evil twin: its riff and tune in a mirror, with samples, DUST, DUSK and nine SID voices. |
| `acid/ph-zero.zon` | PH ZERO | Acid techno: two silver boxes in one conversation, until the filter goes over the edge and sings alone. |
| `chiptune/beyond-the-border.zon` | BEYOND THE BORDER | Two SIDs, six voices, no samples, no synths, no effects: everything you hear is typed in the grid. |
| `chiptune/phosphor-skyline.zon` | PHOSPHOR SKYLINE | A C64 alone on a big stage: then the drums, a DUST bass, a DUSK pad and three SIDs light it up. |
| `chiptune/space-bar-jig.zon` | SPACE BAR JIG | A keygen walks into a pub in space. Same tune, other glass: 3+3+2 in 4/4, then a 6/8 jig that speeds up. |
| `trance/aurora-2000-club.zon` | AURORA 2000 CLUB | The club version: Impulse Tracker drums, DUST, DUSK and nine real SID voices share one tune. |
| `trance/aurora-2000.zon` | AURORA 2000 | Classic year-2000 trance: rolling DUST bass, a supersaw of seven DUSK voices, a real SID on the arp. |
| `trance/clockwork-lullaby.zon` | CLOCKWORK LULLABY | Dream trance with a story: a music box teaches a SID its lullaby, and the SID plays the last note. |
| `trance/last-train-first-light.zon` | LAST TRAIN, FIRST LIGHT | Deep trance, C# minor: the pluck whispers the tune for forty seconds before the lead says it. |
| `trance/two-suns-one-sky-banger.zon` | TWO SUNS, ONE SKY BANGER | One melody torn in two: an Impulse Tracker song and a SID-Wizard module, each complete, and one tune together. |
| `one-sid/belladonna.swm` | BELLADONNA | A SID-Wizard module: one chip, three voices. |
| `one-sid/hemlock.swm` | HEMLOCK | A SID-Wizard module: one chip, three voices. |
| `one-sid/slapstick-in-port-two.swm` | SLAPSTICK IN PORT TWO | A SID-Wizard module: one chip, three voices. |
| `one-sid/strychnine.swm` | STRYCHNINE | A SID-Wizard module: one chip, three voices. |

`two-suns-one-sky-banger` is a co-play: an Impulse Tracker song and a
SID-Wizard module on one clock.

## `it/` — Impulse Tracker modules by other musicians (7, 1.6 MB)

Found on **The Mod Archive** in August 2026, filtered to the modules
that carry a licence deed allowing redistribution (the site's own
licence browser: Public Domain, CC0, Attribution). Each is
redistributed **unmodified**, with author, licence and source page. The
Mod Archive's licensing FAQ is the ground: the composer keeps the
copyright *unless* a deed is attributed — which is why no demoscene
classic is here.

Every one was auditioned against `openmpt123` before it was taken
(`duet --render` vs the oracle, 60 s, RMS-envelope correlation per
quarter) — a gallery song has to be one DUET plays *right*.

| file | title | by | licence | source | correlation |
|---|---|---|---|---|---|
| `tix0.it` | TIXO | NEPTUNIUM237 | Public Domain | [208927](https://modarchive.org/index.php?request=view_by_moduleid&query=208927) | 0.997 · 0.997 · 0.997 · 0.997 |
| `neptunium237_-_stars.it` | stars | NEPTUNIUM237 | Public Domain | [213283](https://modarchive.org/index.php?request=view_by_moduleid&query=213283) | 1.000 · 1.000 · 1.000 · 1.000 |
| `breakingthrough.it` | BreakingThrough…Finally | Beyond | Public Domain | [172073](https://modarchive.org/index.php?request=view_by_moduleid&query=172073) | 0.997 · 0.994 · 0.991 · 0.994 |
| `ekorren_-_littledanyjel.it` | Little Danyjel | Beyond | Public Domain | [176209](https://modarchive.org/index.php?request=view_by_moduleid&query=176209) | 0.998 · 0.994 · 0.991 · 0.994 |
| `pxf_squarevox.it` | Squarevox | elPatrixF | CC BY 4.0 | [175472](https://modarchive.org/index.php?request=view_by_moduleid&query=175472) | 0.993 · 1.000 · 0.999 · 0.999 |
| `djfl_-_unafraid.it` | Unafraid | Djego Flochs (djfl) | CC BY 4.0 | [210671](https://modarchive.org/index.php?request=view_by_moduleid&query=210671) | 0.997 · 0.973 · 0.979 · 0.987 |
| `k_jose_-_a_light_waltz.it` | A Light Waltz | K. Jose | CC0 1.0 | [209322](https://modarchive.org/index.php?request=view_by_moduleid&query=209322) | 0.996 · 1.000 · 0.996 · 0.998 |

Seven songs, seven shapes: 6-channel chiptune (`tix0`), 8-channel
(`stars`), 17-channel house (`squarevox`), 15-channel easy listening
(`breakingthrough`), 32 channels (`littledanyjel` — the widest thing in
the seven, and what the note strip's column packing gets tested on),
9-channel chiptune (`unafraid`), and an 18-channel orchestral piece with
sampled strings (`a light waltz`). Four artists; two CC BY songs whose
attribution the page carries in its file list, its `songs.json` and here.

**If you wrote one of these and want it gone, say so — it goes, no
argument, no delay.** (`LICENSES/README.txt` in the web directory says
the same thing to whoever is reading the served page.)

## What is deliberately NOT here

- **Old scene modules by other people**, music with no licence deed. Age
  is not a licence: a 1996 `.it` is still under copyright.
- **The famous scene modules.** Checked in s137: no free-release
  statement exists for the big names (Skaven's modules carry
  "(C) Peter Hajba"; Jogeir Liljedahl licenses through a royalty-free
  library today). They stay out until an artist says otherwise.
- **`beyond_-_spacerace.it`**, rated 10/10 and public domain: its own
  sample names say it needs a DirectX plugin, and without it our render
  drifts to 0.77 against the oracle. A gallery is not the place for a
  song we play wrong.
