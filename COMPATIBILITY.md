# Compatibility

How DUET 1.0.0-beta.3.1 plays and saves Impulse Tracker and SID-Wizard files, compared with the programs they come
from. Measured on 2026-12-31. This page is written by a script out of the test results, the differences included.

SID-Maker is the program that comes with SID-Wizard and makes a `.sid` or a `.prg` out of a module.

| | the same | compared with |
|---|---|---|
| **SID-Wizard**, all modules that come with it, made for the normal player | **90 of 91** | the `.sid` that SID-Maker makes: every register of every SID, after every call of the player |
| **SID-Wizard**, files opened and saved | **99 of 100** modules, **324 of 324** instruments | the file, byte for byte |
| **SID-Wizard**, all modules that come with it, exported as a `.sid` | **100 of 100** | the file that SID-Maker makes, byte for byte, but for its header |
| **Impulse Tracker**, OpenMPT's player tests | **124 of 134** | openmpt123 0.8.9: loudness, pitch and length, measured |
| **Impulse Tracker**, files opened and saved | **234 of 234** | the sound before and after, sample for sample |

**Does a module of yours play differently? Please [send it to us](https://github.com/M64GitHub/duet/issues).**

## SID-Wizard

DUET has Hermit's player, the 6502 code of SID-Wizard, rewritten in Zig. It can be checked exactly: the original writes
numbers to the SID, DUET writes numbers to the SID, and they are the same or they are not.

**DUET has the normal player.** SID-Wizard has others as well, smaller and larger ones: medium, light, extra, bare and demo.
A module says which one it was made for. DUET plays every module with the normal one, so a tune made for another can sound
different than it does in SID-Wizard.

### Every module that comes with SID-Wizard

SID-Wizard 1.97 comes with 100 different modules, 91 of them for the normal player. SID-Maker, Hermit's own program, makes a `.sid` of
each, with the normal player in it. The `.sid` runs on an emulated C64, Hermit's as well, and DUET plays the module. After every
single call of the player the registers of all SIDs are compared, for 3 minutes of every subtune.

- **90 of the 91 for the normal player are the same**, from the first call to the last. They are for 1 to 4 SIDs and have 107 subtunes.
- Of the 83 with one SID, 83 are the same write for write, in the same order.
- The 9 made for another player are the same as well, 9 of 9, when SID-Maker gives them the normal one.

| what differs | in how many calls | why |
|---|---|---|
| newwave.swt | 10 of 9,000 | It plays an instrument `3E` that is not in the module. SID-Wizard reads what happens to be in memory there |

| module | SIDs | speed | subtunes | made for | result |
|---|---|---|---|---|---|
| 4sid-example.swq | 4 | 1x | 1 | normal | the same |
| 60minuteman.swm | 1 | 1x | 1 | normal | the same |
| \*\*\* yer cma.swm | 1 | 2x | 1 | normal | the same |
| banditradio.swm | 1 | 1x | 1 | normal | the same |
| bronkosaurus.swm | 1 | 1x | 1 | normal | the same |
| c0z-50shades.swm | 1 | 1x | 1 | normal | the same |
| c0z-bldrdash.swm | 1 | 1x | 1 | normal | the same |
| c0z-lstninja.swm | 1 | 1x | 1 | normal | the same |
| c0z-treasure.swm | 1 | 1x | 1 | normal | the same |
| cabrinigreen.swm | 1 | 1x | 1 | normal | the same |
| chameleon.swm | 1 | 1x | 1 | normal | the same |
| chb-stickman.sws | 2 | 1x | 1 | normal | the same |
| childhood.sws | 2 | 1x | 1 | normal | the same |
| civilization.swm | 1 | 1x | 1 | normal | the same |
| clear-sky.swm | 1 | 1x | 1 | normal | the same |
| consultant.swm | 1 | 1x | 1 | normal | the same |
| crawl-out.swm | 1 | 1x | 1 | normal | the same |
| csillag102.swm | 1 | 1x | 1 | normal | the same |
| deepthought.swm | 1 | 1x | 1 | normal | the same |
| dirge-planet.swm | 1 | 1x | 1 | normal | the same |
| dojo.swm | 1 | 1x | 4 | normal | the same |
| dudelking.swm | 1 | 1x | 1 | normal | the same |
| easyliving.swm | 1 | 1x | 1 | normal | the same |
| echo-test.swm | 1 | 1x | 1 | normal | the same |
| egblues.sws | 2 | 1x | 1 | normal | the same |
| end-ot-world.swm | 1 | 1x | 1 | normal | the same |
| euphoria.swm | 1 | 2x | 1 | normal | the same |
| everlasting.swm | 1 | 1x | 1 | normal | the same |
| everydays.swm | 1 | 1x | 1 | normal | the same |
| fallonitsway.swm | 1 | 1x | 1 | normal | the same |
| fallout-menu.swm | 1 | 1x | 2 | normal | the same |
| fightunknown.swm | 1 | 1x | 3 | normal | the same |
| flashitback.swm | 1 | 1x | 1 | normal | the same |
| friendlyfire.swm | 1 | 1x | 1 | normal | the same |
| funck.swm | 1 | 1x | 1 | normal | the same |
| funktest.swm | 1 | 1x | 1 | normal | the same |
| funktheworld.swm | 1 | 1x | 1 | normal | the same |
| funtempo.swm | 1 | 1x | 1 | normal | the same |
| futuco.swm | 1 | 2x | 1 | normal | the same |
| gardenparty.swm | 1 | 1x | 1 | normal | the same |
| ghosttracker.swm | 1 | 1x | 1 | normal | the same |
| gurza-dream.swm | 1 | 1x | 1 | normal | the same |
| hermitfunk.swm | 1 | 1x | 1 | normal | the same |
| hyperspace.swm | 1 | 1x | 1 | normal | the same |
| idontwant.swm | 1 | 1x | 1 | normal | the same |
| kerekesintro.swm | 1 | 1x | 1 | normal | the same |
| lastsummer.swm | 1 | 1x | 1 | normal | the same |
| lenore.swm | 1 | 4x | 1 | normal | the same |
| lirai-onvall.swm | 1 | 1x | 1 | normal | the same |
| melody-6-8.swm | 1 | 1x | 1 | normal | the same |
| midichlorian.swm | 1 | 1x | 1 | normal | the same |
| monkeystrip.swm | 1 | 1x | 1 | normal | the same |
| mysterious.swm | 1 | 1x | 1 | normal | the same |
| nepzenek.swm | 1 | 1x | 5 | normal | the same |
| newwave.swt | 3 | 1x | 1 | normal | **differs** |
| ninfa.swm | 1 | 1x | 1 | normal | the same |
| np-monologue.swm | 1 | 1x | 1 | normal | the same |
| pantheon.swm | 1 | 1x | 1 | normal | the same |
| pimpmycomm.swm | 1 | 1x | 1 | normal | the same |
| pimpnotersfx.swm | 1 | 1x | 1 | normal | the same |
| polka-2-4.swm | 1 | 1x | 1 | normal | the same |
| profugos.swm | 1 | 1x | 2 | normal | the same |
| quickscore.swm | 1 | 1x | 1 | normal | the same |
| rain8580.swm | 1 | 1x | 1 | normal | the same |
| rakoczi.swm | 1 | 1x | 1 | normal | the same |
| ramos.swt | 3 | 1x | 1 | normal | the same |
| rose.swm | 1 | 1x | 1 | normal | the same |
| samar20-out.swm | 1 | 1x | 1 | normal | the same |
| sanction.swm | 1 | 1x | 1 | normal | the same |
| sidhack.swm | 1 | 1x | 2 | normal | the same |
| sixpack.swm | 1 | 1x | 1 | normal | the same |
| stalker-menu.swm | 1 | 1x | 1 | normal | the same |
| subjumper.swm | 1 | 1x | 3 | normal | the same |
| szippantas.swm | 1 | 1x | 1 | normal | the same |
| techno.swt | 3 | 1x | 1 | normal | the same |
| teddybear.swm | 1 | 1x | 1 | normal | the same |
| tevagyazakit.swm | 1 | 1x | 1 | normal | the same |
| thatstheway.swm | 1 | 1x | 1 | normal | the same |
| thizizda.swt | 3 | 1x | 1 | normal | the same |
| transylvania.swm | 1 | 1x | 1 | normal | the same |
| unleash.swm | 1 | 1x | 1 | normal | the same |
| uraniumfever.swm | 1 | 1x | 1 | normal | the same |
| vigasz.swm | 1 | 1x | 1 | normal | the same |
| villanyleo.swm | 1 | 1x | 1 | normal | the same |
| vn-drdudas.swm | 1 | 1x | 1 | normal | the same |
| vn-pimasz.swm | 1 | 1x | 1 | normal | the same |
| vn-waiting.swm | 1 | 1x | 2 | normal | the same |
| vn-wtfrmx.swm | 1 | 1x | 2 | normal | the same |
| waltz-3-4.swm | 1 | 1x | 1 | normal | the same |
| warissavage.swm | 1 | 1x | 2 | normal | the same |
| wonderfulguy.swm | 1 | 1x | 1 | normal | the same |
| cloudlessr.swm | 1 | 1x | 1 | light | the same |
| congabeat.swm | 1 | 1x | 1 | extra | the same |
| demo-example.swm | 1 | 2x | 1 | demo | the same |
| glacialblues.swm | 1 | 1x | 1 | extra | the same |
| kickslamule.swm | 1 | 1x | 1 | bare | the same |
| np-sw19-emu.swm | 1 | 1x | 1 | demo | the same |
| oakyardmemo.swm | 1 | 1x | 1 | extra | the same |
| rastarok.swm | 1 | 1x | 1 | bare | the same |
| versenyvagym.swm | 1 | 1x | 1 | light | the same |

### Multispeed

A multispeed tune calls the player up to 8 times a picture. 4 of the 91 modules above are such, at 2x and 4x, and all
of them are the same. DUET plays and sets every speed up to 8x, the others are not compared here.

### Files

All 100 modules and 324 instruments that come with SID-Wizard 1.97, opened in DUET and saved again: 99 and 324 are the same,
byte for byte. The other one, `sixpack.swm`, has a pattern that is too long for the format, and DUET says so instead of saving it.

### As a `.sid`

`EXPORT .SID` on the PROJECT page, and `--export-sid`, make a C64 music file. Hermit's SID-Maker itself does it: his program
runs inside DUET, on [zig64](https://github.com/M64GitHub/zig64), a C64's processor in Zig. All 100 modules above were exported, and
100 of 100 files are the one that SID-Maker writes on Hermit's emulated C64, byte for byte, but for three things in the header:

- There are no spaces around the title and the author.
- The line "released" has the year and the author.
- A tune with three SIDs says version 4, because players look for a third SID only from there on. SID-Maker writes 3.

That is at 125 BPM and with SIDs of one kind, which is what SID-Maker knows. In DUET each SID of a tune can be another one, and
then the header says so for each. At another tempo 13 bytes come before the player and set the C64's timer, and in a multispeed
tune two bytes of its timer change. The player and the tune are never changed.

A `.prg` is still made with SID-Maker, out of the `.swm`.

## Impulse Tracker

There is no player of Impulse Tracker one could compare number by number. But the people of
[OpenMPT](https://openmpt.org) have collected 140 small songs, each built so that a wrong player can be heard: many
play the effect on the left and a recording of how it should sound on the right, others cancel out to silence when all is right.
[Their wiki](https://wiki.openmpt.org/Development:_Test_Cases/IT) describes them. Without that work this
page would not exist.

**124 of 134 pass.** 10 do not, and 6 have no result, because they are silent or random by design.

A pass does not mean that every sample is the same: two mixers never do that. It means that a program found, between
DUET and the right answer:

- **both sides**: left and right get louder and quieter together, 1.000 is the best
- **loudness**: DUET and OpenMPT get louder and quieter together, 1.000 is the best
- **silence**: how loud the rest is that should not be there
- **pitch**: how far apart two notes are, 100 cents are a semitone
- **level** and **panning**: how far DUET is from OpenMPT
- **~** in front: the song uses chance, so this number is a little different in each run

And the length has to be the same. For each test there is a number that it has to reach.

### What does not pass

3 of the 10 depend on chance.

| test | what it checks | measured | what is different |
|---|---|---|---|
| CarryCompatGxxPortaWithIns | Envelope carry, compatible `Gxx` and an instrument number at once | loudness: 0.191, 0.95 or more | The pitch of the two sides should stay the same, and moves apart |
| FilterPortaSmpChange-InsMode | The filter, when a portamento changes the sample, in instrument mode | loudness: 0.911, 0.95 or more | Close: a few short passages are too far off |
| GlobalVolume-Macro | MIDI macros that send the global and the channel volume | ~ loudness: 0.573, 0.95 or more | The macro is random, so OpenMPT plays it differently each time, too |
| InstrAfterMultisamplePorta | An instrument number after a portamento from one sample of an instrument to another | silence: -30 dB, -55 or less | It should cancel out to silence, and something is left |
| PatternDelaysRetrig | Both kinds of pattern delay together: every repeat has a first tick | both sides: 0.683, 0.95 or more | OpenMPT's notes change their level a little on the repeats, ours hold it |
| PortaSmpSwap | A portamento that swaps the sample in the middle of the note | both sides: 0.913, 0.95 or more | Close. The cause is not found yet |
| SCx-Reset | A lone instrument number after `SCx` sets the pitch back | silence: -37 dB, -50 or less | It should cancel out to silence, and something quiet is left |
| filter-7F | A cutoff of `7F` still filters | both sides: 0.766, 0.95 or more | The cause is not found yet |
| vibrato | The waveforms of the vibrato | ~ loudness: 0.878, 0.95 or more | Its last part uses the random waveform, which sounds different each time |
| vibrato-oldfx | The waveforms of the vibrato with Old Effects on: backwards, and twice as deep | ~ loudness: 0.924, 0.95 or more | The same: its last part is random |

### All tests

| test | what it checks | measured | result |
|---|---|---|---|
| allvalues | Every field of the file at its highest value | silent, nothing to compare | no result |
| Autovibrato-Reset | A portamento does not start the sample's own vibrato again | pitch: 2 cents off, 10 at most | pass |
| Bidi-Loops | A ping-pong loop is one sample shorter, as in Impulse Tracker's software mixer | loudness: 1.000, 0.95 or more | pass |
| BidiPrecision | The length of a ping-pong loop is exact to the sample | loudness: 1.000, 0.95 or more | pass |
| Carry0Vol | An envelope is carried on from a note at volume 0 | loudness: 1.000, 0.95 or more | pass |
| CarryCompatGxxPortaWithIns | Envelope carry, compatible `Gxx` and an instrument number at once | loudness: 0.191, 0.95 or more | **differs** |
| CarryNNA | Envelope carry together with new note actions | loudness: 1.000, 0.95 or more | pass |
| cut-carry | `SCx` and envelope carry | loudness: 1.000, 0.95 or more | pass |
| dct_smp_note_test | What the duplicate check compares: the instrument, and the note of the pattern | silence: -45 dB, -39 or less | pass |
| DNA-NoInstr | The duplicate note check, on a note without an instrument number | level: 4.0 dB off, 6 at most | pass |
| DoubleSlide | Two slides on one row: which one remembers which value | both sides: 1.000, 0.95 or more | pass |
| DoubleSlideCompatGxx | The same with compatible `Gxx` | both sides: 1.000, 0.95 or more | pass |
| empty_sample_offset | `Oxx` on a note that is mapped to an empty sample | loudness: 0.999, 0.95 or more | pass |
| emptyslot | Notes that are mapped to empty samples do nothing | both sides: 0.999, 0.95 or more | pass |
| env-flt-max | A filter envelope at its highest value switches nothing on or off | both sides: 0.999, 0.95 or more | pass |
| envelope-ticks1 | On which tick an envelope moves | loudness: 0.999, 0.95 or more | pass |
| envelope-ticks2 | The same, a second case | loudness: 0.999, 0.95 or more | pass |
| EnvLoopEscape | A note-off leaves the loop of an envelope | both sides: 0.999, 0.95 or more | pass |
| EnvLoops | Every combination of sustain loop and loop in an envelope | both sides: 0.987, 0.95 or more | pass |
| envoff | An instrument number beside a note-off | loudness: 1.000, 0.95 or more | pass |
| EnvOffLength | An envelope that is switched off does not change how long the note is | silence: -58 dB, -52 or less | pass |
| EnvReset | When a lone instrument number starts the envelopes again | both sides: 0.997, 0.95 or more | pass |
| extreme-filter-test-1 | The filter at its extremes | loudness: 1.000, 0.95 or more | pass |
| extreme-filter-test-2 | The same, a second case | loudness: 0.976, 0.95 or more | pass |
| exx-low | `Exx` at the lowest frequencies | loudness: 0.999, 0.95 or more | pass |
| Fade-Porta | A portamento picks up a note that is fading out | loudness: 1.000, 0.95 or more | pass |
| filter-7F | A cutoff of `7F` still filters | both sides: 0.766, 0.95 or more | **differs** |
| filter-nna | The filter of a note that goes on in the background | both sides: 1.000, 0.95 or more | pass |
| filter-reset | When the filter is set back | loudness: 1.000, 0.95 or more | pass |
| filter-reset-carry | The same with envelope carry | loudness: 0.998, 0.95 or more | pass |
| filter-reset-envelope | The same with a filter envelope | silence: -42 dB, -36 or less | pass |
| FilterEnvReset | The filter envelope starts again with the note | loudness: 0.999, 0.95 or more | pass |
| FilterPortaSmpChange | The filter, when a portamento changes the sample | loudness: 0.966, 0.95 or more | pass |
| FilterPortaSmpChange-InsMode | The filter, when a portamento changes the sample, in instrument mode | loudness: 0.911, 0.95 or more | **differs** |
| FilterResetPatDelay | The filter starts again under a pattern delay | loudness: 1.000, 0.95 or more | pass |
| FineVolColSlide | Fine slides in the volume column run once a row, also under a pattern delay | loudness: 1.000, 0.95 or more | pass |
| flt-env-carry | Carry of a filter envelope | both sides: 0.996, 0.95 or more | pass |
| fltmacro | The MIDI macros for the filter | both sides: 0.998, 0.95 or more | pass |
| freqreset-noins | A new frequency without an instrument number | loudness: 1.000, 0.95 or more | pass |
| glissando | `S1x`: a portamento in semitones | pitch: 10 cents off, 20 at most | pass |
| globalvol-invalid | `V81` to `VFF` change nothing | silence: -999 dB, -993 or less | pass |
| GlobalVolFirstTick | `Vxx` counts from the first tick of its row | loudness: 1.000, 0.95 or more | pass |
| GlobalVolume-Macro | MIDI macros that send the global and the channel volume | ~ loudness: 0.573, 0.95 or more | **differs** |
| gm-trippy01 | A whole song, full of tremor and pattern loops | loudness: 0.996, 0.95 or more | pass |
| gxsmp | A portamento across a change of the sample | both sides: 0.996, 0.95 or more | pass |
| gxsmp2 | The same, a second case | both sides: 0.997, 0.95 or more | pass |
| gxxtest | A portamento and another sample | both sides: 0.998, 0.95 or more | pass |
| gxxtest2temp | The same, a second case | loudness: 0.994, 0.95 or more | pass |
| InitialNoteMemory | What a lone instrument number plays before the first note | silence: -62 dB, -56 or less | pass |
| InitialNoteMemoryInstrMode | The same in instrument mode | silence: -58 dB, -52 or less | pass |
| ins-flt-porta-reset | The filter of an instrument under a portamento | loudness: 0.999, 0.95 or more | pass |
| ins-oc | Instrument numbers and note maps in every combination, 1 of 4 | both sides: 0.994, 0.95 or more | pass |
| ins-ox | 2 of 4 | both sides: 0.994, 0.95 or more | pass |
| ins-xc | 3 of 4 | both sides: 0.995, 0.95 or more | pass |
| ins-xx | 4 of 4 | both sides: 1.000, 0.95 or more | pass |
| InstrAfterMultisamplePorta | An instrument number after a portamento from one sample of an instrument to another | silence: -30 dB, -55 or less | **differs** |
| InstrumentNumberChange | A lone instrument number while a note plays | both sides: 0.996, 0.95 or more | pass |
| JxxTicks | Which tick of an arpeggio plays which note | loudness: 1.000, 0.95 or more | pass |
| last | A whole song, "The Last Morning" | loudness: 1.000, 0.95 or more | pass |
| LinearSlides | Slides move the frequency, not the period, so fine slides meet | both sides: 0.999, 0.95 or more | pass |
| LoopBreak | `Cxx` and `Bxx` on the last row of a pattern loop | both sides: 1.000, 0.95 or more | pass |
| LoopStartAfterPatternEnd | The start of a pattern loop is remembered past the end of the pattern | loudness: 0.999, 0.95 or more | pass |
| LxxWith0Portamento-Amiga | `Lxx` before any `Gxx`, with Amiga slides | loudness: 1.000, 0.95 or more | pass |
| LxxWith0Portamento-Linear | The same with linear slides | loudness: 1.000, 0.95 or more | pass |
| macro-lastnote | The macro letter `n` sends the last note that was played | silence: -57 dB, -51 or less | pass |
| MacroExtendedParam | The macro letter `z` in a fixed MIDI macro | silence: -56 dB, -50 or less | pass |
| midipoop | A tenth of a second of MIDI macros | silent, nothing to compare | no result |
| multisample | An instrument with a sample for each range of notes | loudness: 1.000, 0.95 or more | pass |
| MultiZxx | Several MIDI messages in one macro | silence: -61 dB, -55 or less | pass |
| NoMap | Notes that an instrument maps to no sample | both sides: 0.999, 0.95 or more | pass |
| NoMapEffects | A row with such a note is ignored whole, jumps and tempo included | both sides: 0.999, 0.95 or more | pass |
| NoSlide | A slide without a value and without a memory does nothing | loudness: 0.999, 0.95 or more | pass |
| NoteFade | The note fade in instrument mode | loudness: 1.000, 0.95 or more | pass |
| NoteFade-InsMode | A note fade does not start the envelope again | loudness: 1.000, 0.95 or more | pass |
| NoteFade-SmpMode | In sample mode a note fade does nothing | loudness: 0.995, 0.95 or more | pass |
| noteoff2 | A note-off and an envelope | both sides: 0.999, 0.95 or more | pass |
| noteoff3 | The same, another case | loudness: 1.000, 0.95 or more | pass |
| NoteOffInstr | A note-off beside an instrument number | silence: -63 dB, -46 or less | pass |
| Off-Porta | A portamento picks up a note after its note-off | both sides: 0.998, 0.95 or more | pass |
| Off-Porta-CompatGxx | The same with compatible `Gxx` | both sides: 0.993, 0.95 or more | pass |
| OffsetWithInstr | `Oxx` beside a lone instrument number | silence: -58 dB, -50 or less | pass |
| PanbrelloHold | The panning of a panbrello stays on the rows after it | panning: 0.1 dB off, 3 at most | pass |
| PanReset | Only a note takes the panning back | silence: -68 dB, -62 or less | pass |
| PanResetInstr | The same with the panning of an instrument | silence: -58 dB, -52 or less | pass |
| PatternDelay-NoteDelay | A delayed note under a pattern delay plays again on each repeat, and `SD0` is `SD1` | both sides: 0.990, 0.95 or more | pass |
| PatternDelays | `S6x` adds up, of several `SEx` only the first counts | both sides: 0.994, 0.95 or more | pass |
| PatternDelaysRetrig | Both kinds of pattern delay together: every repeat has a first tick | both sides: 0.683, 0.95 or more | **differs** |
| PitchPanReset | Panning by pitch stays after a note-off and gives way to a panning command | silence: -57 dB, -51 or less | pass |
| porta-offset | A portamento in the volume column beside `Oxx` | both sides: 1.000, 0.95 or more | pass |
| PortaCutCompat | Compatible `Gxx` with no note playing | level: 0.3 dB off, 3 at most | pass |
| PortaInsNum | An instrument number beside a portamento | both sides: 1.000, 0.95 or more | pass |
| PortaInsNumCompat | The same with compatible `Gxx` | both sides: 1.000, 0.95 or more | pass |
| PortaJustStoppedNote | A portamento to a note that has just stopped | loudness: 0.997, 0.95 or more | pass |
| PortaReset | When a portamento forgets its target | loudness: 0.999, 0.95 or more | pass |
| PortaResetAfterRetrigger | The target of a portamento after a retrigger | silence: -61 dB, -55 or less | pass |
| PortaSample | A portamento with the number of another sample changes the sample | pitch: 9 cents off, 20 at most | pass |
| PortaSampleCompat | The same with compatible `Gxx` | pitch: 1 cents off, 20 at most | pass |
| PortaSmpSwap | A portamento that swaps the sample in the middle of the note | both sides: 0.913, 0.95 or more | **differs** |
| RandomPan | Random panning is not lost to the instrument's panning or its envelope | loudness: 1.000, 0.95 or more | pass |
| RandomWaveform | The random waveform of the panbrello holds its value for a while | ~ panning: 0.7 dB off, 3 at most | pass |
| ResetEnvNoteOffOldFx | Envelopes after a note-off, with Old Effects on | both sides: 0.986, 0.95 or more | pass |
| ResetEnvNoteOffOldFx2 | The second half of the same rule | loudness: 1.000, 0.95 or more | pass |
| retrig | `Qxy` and the envelopes of an instrument | both sides: 0.998, 0.95 or more | pass |
| retrig-short | A note that ends before its first retrigger is not played again | loudness: 1.000, 0.95 or more | pass |
| s77 | `S77`, `S79` and `S7B` pause an envelope, they do not switch it off | both sides: 0.999, 0.95 or more | pass |
| S7B_StillAppliesFilter | A filter envelope that `S7B` stops at once still filters | silence: -57 dB, -51 or less | pass |
| s7xinsnum | `S7x` beside an instrument number | both sides: 0.999, 0.95 or more | pass |
| SampleNumberChange | Another sample number while a note plays | both sides: 0.999, 0.95 or more | pass |
| SampleSustainAfterPorta | The sustain loop of a sample after a portamento | both sides: 0.997, 0.95 or more | pass |
| SampleSustainAfterPortaCompatGxx | The same with compatible `Gxx` | both sides: 0.997, 0.95 or more | pass |
| SampleSustainAfterPortaInstrMode | The same in instrument mode | both sides: 0.996, 0.95 or more | pass |
| sbx-priority | `Bxx` and a pattern loop on the same row: the loop wins | both sides: 0.995, 0.95 or more | pass |
| scx | `SCx` beside an instrument number | silence: -50 dB, -41 or less | pass |
| SCx-Reset | A lone instrument number after `SCx` sets the pitch back | silence: -37 dB, -50 or less | **differs** |
| SlideDelay | A slide beside a tick delay | silence: -49 dB, -38 or less | pass |
| smallest | The smallest `.it` that plays | level: 1.2 dB off, 3 at most | pass |
| SmpInsPanSurround | The panning of a sample or an instrument switches surround off | loudness: 1.000, 0.95 or more | pass |
| StoppedInstrSwap | Another instrument on a note that has stopped | silence: -59 dB, -53 or less | pass |
| surround-pan | A surround channel is not moved by random panning, panbrello or envelopes | both sides: 1.000, 0.95 or more | pass |
| SusAfterLoop | A sustain loop that lies behind the sample's own loop | both sides: 1.000, 0.95 or more | pass |
| SwapNNA | Another instrument, and what its new note action does with the old note | silence: -57 dB, -51 or less | pass |
| swaptest | Swapping samples | silence: -46 dB, -40 or less | pass |
| swing1 | Random volume does not make a silent note heard | loudness: 1.000, 0.95 or more | pass |
| swing2 | The same for the whole song | silent in both, as it should be | no result |
| swing3 | What random volume changes | random by design | no result |
| swing4 | The same, a second case | random by design | no result |
| swing5 | The same, a third case | random by design | no result |
| test-notes1c | Schism Tracker's own test of notes, from 2010 | loudness: 1.000, 0.95 or more | pass |
| tickdelay | A note delay and a tick delay | both sides: 0.998, 0.95 or more | pass |
| tremolo | The waveforms of the tremolo | ~ loudness: 0.987, 0.95 or more | pass |
| vibrato | The waveforms of the vibrato | ~ loudness: 0.878, 0.95 or more | **differs** |
| vibrato-oldfx | The waveforms of the vibrato with Old Effects on: backwards, and twice as deep | ~ loudness: 0.924, 0.95 or more | **differs** |
| VibratoDouble | Vibrato in the volume column and in the effect column add up | pitch: 2 cents off, 10 at most | pass |
| VibratoSweep0 | The sample's own vibrato with a sweep of 0 | silence: -57 dB, -51 or less | pass |
| vol-env-carry | Carry of a volume envelope | both sides: 0.997, 0.95 or more | pass |
| VolColMemory | The slides `a` to `d` of the volume column share one memory | silence: -67 dB, -60 or less | pass |
| VolColNoSlideMemoryPropagation | That memory does not reach the other slides | silence: -61 dB, -55 or less | pass |
| Volume-Macro-Letters | The letters for the volume in a MIDI macro | silence: -63 dB, -50 or less | pass |
| weirdloop | A pattern loop with an odd target | loudness: 1.000, 0.95 or more | pass |
| ZxxSecrets | Undocumented corners of the MIDI macros | loudness: 0.996, 0.95 or more | pass |

### Files

234 different `.it` files, OpenMPT's tests among them, opened in DUET and saved again. DUET writes an `.it` in its own order,
so the file is not the same byte for byte. The first 20 seconds of its sound are the same, sample for sample, in 234 of 234.

## Run it yourself

You need [Zig 0.15.2](https://ziglang.org/download/), python3 and openmpt123. This is how it runs on a Mac.

    zig build
    tools/fetch-openmpt-tests.sh                                    # OpenMPT's 140 tests, from their server
    sh tools/it-conform.sh                                          # the table for Impulse Tracker

    sh tools/build-oracle.sh <the folder of SID-Wizard 1.97>        # from https://sourceforge.net/projects/sid-wizard/
    python3 tools/swm-sidmaker.py <the folder of SID-Wizard 1.97>   # the table for SID-Wizard, half a minute

`tools/it-conform.py` says for each test how it is judged and why.

## Thanks

To Hermit for SID-Wizard, SID-Maker and their source, to the musicians whose modules come with it, to Jeffrey
Lim for Impulse Tracker and its documents, and to the people of OpenMPT for their tests and their wiki. The songs belong to
those who made them.
