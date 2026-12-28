# Impulse Tracker (.it) Test Corpus

Corpus for tracker-player testing. All files verified to start with the `IMPM` magic;
embedded song names are read from the 26-byte field at offset 4 (CP437).
Fetched 2026-08-01.

**Everything in `tests/corpus/` may be passed on**: files `tools/mkit.py`
writes, DUET's own songs, and the examples that come with SID-Wizard (WTF
licence). Three sets described below are other people's music and are NOT
here: `openmpt-tests/`, `classics/` and `fx/` live in `local/_corpus/`, and
a clone comes without that folder.
`tools/fetch-openmpt-tests.sh` gets the first one from OpenMPT's server.
Without a folder the unit tests that walk it are skipped
(`src/it/foreign.zig`), a row of `tools/it-ab.sh` says NOT RUN,
`tools/it-conform.sh` has no board and `tools/lib-ab.sh` ends NOT
COMPLETE. The other tests and tools stand on `tests/corpus/` and
`gallery/`.

Two more folders are there: `sid-wizard/`, all of SID-Wizard's instruments
(`swi/`, 324) and example tunes (`swm/`, 70, and beside the two folders
`banditradio.swm` as DUET has saved it), and `old-demos/` with `test1`, a
project of m64's with 58 channels and two chips. SID-Wizard's files may be
passed on; here are the few of them that a test or a tool names. The tests
over all of them are skipped without that folder (`src/sid/testfiles.zig`),
and `tools/move-to.py` says what it did not run.

## local/_corpus/openmpt-tests/ (140 files, 8,921,690 bytes)

**THE WHOLE PUBLISHED SET** since s147 (XXV.j THE CONFORMANCE SUITE;
it was 15 files from 2026-08-01 until then). Per-feature IT compatibility
test modules from the OpenMPT wiki
([Development: Test Cases/IT](https://wiki.openmpt.org/Development:_Test_Cases/IT)),
fetched whole from `https://resources.openmpt.org/player_tests/it/` on
2026-09-20 — every `.it` the directory lists, byte-identical to upstream
(the 15 we already held were re-fetched and `cmp`'d to prove it). Each
description below is the expected-behaviour paragraph from the wiki, or
*(not on the wiki)* for the sixteen files the server publishes and the
page does not document.

**The descriptions are quoted from that wiki page**, by the OpenMPT
project's contributors, under
[CC BY-SA 3.0](https://creativecommons.org/licenses/by-sa/3.0/); they stay
under that licence here. The page says nothing about the modules
themselves, so those are not passed on: `tools/fetch-openmpt-tests.sh`
downloads them, each against its SHA-256 sum in
`tools/openmpt-tests.sha256`.

**These are not fixtures, they are an ORACLE SUITE.** Each module is
built so that a wrong engine is AUDIBLE, and most of them carry their own
pass criterion: channel 1 is panned hard LEFT and plays the effect under
test, channel 2 is panned hard RIGHT and plays a RECORDING of what the
left should sound like, baked into the module as a sample — so "the left
and right channel should sound identical" is an assertion the FILE makes,
needing no second player. A dozen more are built to CANCEL: the same
music twice through different spellings, one phase-inverted, and the song
name says "Should remain silent".

`sh tools/it-conform.sh` scores every one of them, with the judge each
file's construction calls for (`tools/it-conform.py`'s TABLE says which,
and why). The board: **124 PASS, 10 GAP, 6 not scored** — 123/11 at s164b, 118/16 at s164, 112/22 at s162, 101/33 at s160, 99/35 at s159, 90/44 at s158, 83/51 at s155, 61/73 at s147's
pinning, 65/69 after s148's XXVI.b, 83/51 after s149's XXVI.a. A GAP is a
known, named, measured defect — that count is the honest statement of
DUET's IT conformance, and nothing in this tree could state it before.
The `judge` and `verdict` columns below are the board's, copied here so
the corpus explains itself; the tool is the authority and the place a
moved number gets re-pinned, and `python3 tools/battery-check.py` fails
when this paragraph and the board disagree (s150, D4).

Five of these files also have `corr` rows in `tools/it-ab.sh` (`EnvLoops`,
`s77`, `dct_smp_note_test`, `LoopBreak`, `sbx-priority`) from M4 and I.3d+.
Those rows STAY: they are the M4 board's own history and are cited across
`internal_docs/`. Three of them now have a second, sharper row in the
conformance suite — and in two cases the sharper row says something the
correlation could not: `dct_smp_note_test` was 35 dB louder than a correct
render behind a pinned +0.883 for twelve sessions; s159's XXVII.b paid it
off (−45.3 dBFS here, +0.999 on it-ab).
`EnvLoops` was the other one, failing its own L/R assertion at +0.723
behind a pinned +0.825; s149's XXVI.a paid it off and both rows agree
now (+0.988 here, +0.994 on it-ab).

All 140 load (`src/it/tests.zig`, "entire corpus loads") and all 140
survive `write(load(f))` byte-identically (`src/it/writer.zig`) — 140
modules written by other people's trackers, which makes this the loader
and writer's widest third-party gate.

| File | Bytes | Embedded song name | judge | verdict | Expected behavior (from wiki) |
|---|---:|---|---|---|---|
| allvalues.it | 2,069 | *(empty)* | `none` | n/a LEN-RULED | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| Autovibrato-Reset.it | 75,700 | Autovibrato Reset | `pitch` | PASS | The autovibrato sweep is not reset when using portamento. |
| Bidi-Loops.it | 476 | Chans should be in tune | `corr` | PASS | In Impulse Tracker’s software mixer, ping-pong loops are shortened by one sample. This does not happen with the GUS hardware driver, but I assume that the software drivers were more popular due to the limitations of the GUS, so OpenMPT emulates its behaviour. |
| BidiPrecision.it | 525 | Shouldn't phase! | `corr` | PASS | An extension to Bidi-Loops.it, this test verifies that the loop length of ping-pong loops is precise. The test is not required to stay absolutely silent, but the two channels may not phase, i.e. the sound should be a static buzz. |
| Carry0Vol.it | 14,193 | Carry 0-Volume Env | `corr` | PASS | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| CarryCompatGxxPortaWithIns.it | 167,249 | *(empty)* | `corr` | GAP | This is probably one of the nastiest bugs in the Impulse Tracker replayer, involving global state. In Compatible Gxx mode, Envelope Carry has a really terrible quirk where, if a note has both an instrument number and tone portamento, it does not resume envelopes where the previously playing note left off: Internally, Impulse Tracker keeps track of the last allocated NNA channel in a global variable, which is then used to get the old envelope information from. However in this particular case (portamento + instrument number), the last NNA channel memory is not updated. Due to this, the 'last' channel may actually be some earlier, already stopped note from the same channel, or it might be a completely different pattern channel altogether. Precise emulation of when Impulse Tracker deallocates voices after a fade-out and effectively silent NNA channels is required for this to work. When played correctly, the pitch of the left and right channel should match at all times. |
| CarryNNA.it | 51,782 | Instrument Carry vs NNA | `corr` | PASS | This is a very interesting test case, because it actually sounds different when using Impulse Tracker’s WAV writer and Sound Blaster (and probably other drivers) output (the Sound Blaster 16 MMX driver also follows the behaviour of the WAV writer, to make things even more confusing). The main difference is that the Sound Blaster driver will only consider the envelope carry flag if the New Note Action is not “Note Cut”. The WAV writer does not check for the NNA and will always apply the carry flag if it’s set. OpenMPT goes after the WAV writer, while e.g. XMPlay used the Sound Blaster behaviour for the volume and panning envelope, but the WAV writer’s behaviour for the filter envelope (because of a bug report some years ago) up until 2016. Obviously it is hard to consider which of the two behaviours is correct, so I would just say that both are. :) However, the WAV writer behaviour definitely is more useful (not being able to use Envelope Carry despite it being enabled is quite misleading), I strongly encourage everyone to implement this behaviour. The reason for the difference is most likely that the non-MMX Sound Blaster driver does not volume-ramp cut notes, while the MMX driver and WAV writer do. The volume ramping requires a NNA channel to be set up, which is a precondition for the envelope carry code to work. |
| cut-carry.it | 1,540 | SCx vs. Env Carry | `corr` | PASS | Envelopes that have the carry flag set cannot be “picked up” / continued after the note has been cut. |
| dct_smp_note_test.it | 2,877 | Should remain silent | `silent` | PASS | Instrument Duplicate Check Type “Sample” should only be carried out if the old and new instrument match (like all other check types). Instrument Duplicate Check Type “Note” should compare the old and new pattern note, not translated notes according to the instrument’s mapping. |
| DNA-NoInstr.it | 5,253 | Should remain silent | `level` | PASS | OpenMPT previously did not properly check for the correct sample slot or sample map entry in DNA and NNA checks if no instrument number was provided. This testcase should remain silent when played correctly, i.e. both the first and second note on channel 1 should sound until the end of the pattern. |
| DoubleSlide.it | 198,062 | *(empty)* | `sides` | PASS | Impulse Tracker generally initializes effect parameters, effect working memory and similar stuff once per row, before the effects actually run. When using (tone) portamento commands simultaneously in the effect column and volume column, this can lead to surprising results, and in order to emulate them correctly, it is crucial to implement the effect memory initialization in the exact same order as Impulse Tracker does: Evaluate effect column Gxx parameter Evaluate volume column gx parameter Evaluate volume column ex / fx parameter Evaluate effect column Exx / Fxx parameter If played correctly, The left and right channel of this module should sound identical. The last few rows should stay silent. |
| DoubleSlideCompatGxx.it | 227,503 | *(empty)* | `sides` | PASS | A variation of of DoubleSlide.it with the Compatible Gxx flag turned on. The same rules as above apply, but since portamento up / down and tone portamento memory is not linked, there are some natural differences in handling. |
| empty_sample_offset.it | 13,798 | Left Chn = Right Chn | `corr` | PASS | In instrument mode, if an offset effect is found next to a note that maps to an invalid sample slot, the offset and illegal note should be ignored completely. Note that this behaviour is different from sample mode, where a previously playing sample will be stopped. |
| emptyslot.it | 26,519 | Empty Note Map Entries | `sides` | PASS | I think, Impulse Tracker treats instruments like an additional layer of abstraction and first replaces the note and instrument in the pattern by the sample and note assignments from the sample map table before further evaluating the pattern. That would explain why for example the empty sample map slots do nothing in this module. |
| env-flt-max.it | 174,987 | untitled | `sides` | PASS | If resonance is not applied, the filter envelope’s maximum value does not enable any filtering. However, it also does not disable any filtering when returning from a non-maximum point. This pretty much works like Zxx commands. |
| envelope-ticks1.it | 20,741 | synced | `corr` | PASS | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| envelope-ticks2.it | 20,749 | synced | `corr` | PASS | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| EnvLoopEscape.it | 53,822 | Envelope Loops | `sides` | PASS | I created EnvOffLength.it without realizing that it is essentially the same bug as this one. |
| EnvLoops.it | 62,888 | Envelope Loop Tests | `sides` | PASS | In this test, all possible combinations of the envelope sustain point and envelope loops are tested, and you can see their behaviour on note-off. If the sustain point is at the loop end and the sustain loop has been released, don't loop anymore. Probably the most important thing for this test is that in Impulse Tracker (and Fasttracker 2), envelope position is incremented before the point is evaluated, not afterwards, so when no ticks have been processed yet, the envelope position should be invalid. |
| envoff.it | 2,272 | inst. number + note off | `corr` | PASS | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| EnvOffLength.it | 1,630 | Envelope Off Length | `silent` | PASS | If an envelope sustain loop happens to end on exactly the same tick as a note-off event occurs, the envelope is not yet released. It will be released whenever the loop end is being hit again. |
| EnvReset.it | 24,520 | Envelope Reset | `sides` | PASS | Impulse Tracker resets envelopes under some more or less weird conditions. This tests some of them. |
| extreme-filter-test-1.it | 2,358 | extreme filter test | `corr` | PASS | If resonant filters are rendered with integer arithmetic, they may produce scratching noises in some edge cases. You should not hear any scratches or other weird noises when playing this example. |
| extreme-filter-test-2.it | 24,490 | 02.09.2010 | `corr` | PASS | Same as the above test case. xmp breaks this module’s output even more than older versions of OpenMPT. |
| exx-low.it | 8,745 | untitled | `corr` | PASS | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| Fade-Porta.it | 1,091 | Fade-Porta Pickup | `corr` | PASS | After a note has been stopped in some way (for example through fade-out or note cut), tone portamento effects on the following note are ignored, i.e. there is no portamento from the stopped note to the new note. |
| filter-7F.it | 23,515 | filter reset test | `sides` | GAP | A small test case that demonstrates that full cutoff should not enable the filter if no resonance is applied. Resonance is only ever applied if the cutoff is not full or the resonance is not zero. |
| filter-nna.it | 32,007 | *(empty)* | `sides` | PASS | This test is just there to be sure that the filter-reset.it and filter-reset-carry.it test cases do not break NNA background channels. |
| filter-reset-carry.it | 24,775 | filter reset + env carry | `corr` | PASS | I think this is also just an extension to the previous test case, to make sure that it does not break anything else. |
| filter-reset-envelope.it | 62,344 | Should stay silent | `silent` | PASS | This test checks that the filter is reset correctly for delayed filtered notes, and also acts as a regression test for filter-reset.it, because the first implementation for this test broke the other test. The output should stay silent (small pops are okay). |
| filter-reset.it | 74,925 | Filter Reset Test | `corr` | PASS | As mentioned already, filtering is only ever done in IT if either cutoff is not full or if resonance is set. When a Z7F command is found next to a note and no portamento is applied, it disables the filter, however in other cases this should not happen. |
| FilterEnvReset.it | 22,257 | filter reset | `corr` | PASS | A cutoff value of 0 should not be reset to full cutoff when triggering a note just because the filter envelope is enabled. This bug is probably very specific to OpenMPT, because it gets rid of some unnecessary code. |
| FilterPortaSmpChange-InsMode.it | 114,260 | Should stay silent | `corr` | GAP | Complementary test for FilterPortaSmpChange.it in instrument mode. Here the cutoff should never be reset on portamento. |
| FilterPortaSmpChange.it | 17,292 | Should stay silent | `corr` | PASS | Normally Impulse Tracker does not disable the filter on portamento if cutoff was previously at 127 and resonance at 0, but in sample mode that is not the case when the new note plays a different sample. |
| FilterResetPatDelay.it | 69,111 | Should stay silent | `corr` | GAP | An extension of filter-reset-envelope.it, this verifies the filter reset behaviour on rows with a Pattern Delay. The filter reset logic should only be applied on rows that are actually retriggering the note: If there is no note delay, the note is retriggered only on the first tick. If there is a note delay, the note is retriggered on every repetition of that row (see PatternDelay-NoteDelay.it). |
| FineVolColSlide.it | 383 | *(empty)* | `sides` | GAP | Unlike fine volume slides in the effect column, fine volume slides in the volume column are only ever executed on the first tick — not on multiples of the first tick if there is a pattern delay. Thus, the left and right channel of this example should always have the same volume. |
| flt-env-carry.it | 19,753 | filter env carry | `sides` | PASS | Envelope carry on the filter envelope. I think this is just a general test on how envelope carry is applied. It is possible that Impulse Tracker’s MMX drivers will play this in a different way from the WAV writer. |
| fltmacro.it | 34,936 | filter macros | `sides` | PASS | This test uses a custom macro configuration that uses the instrument volume to control the filter cutoff. A correctly implemented MIDI Macro system should pass this test. |
| freqreset-noins.it | 1,214 | Sample frequency change | `corr` | PASS | When using multisample instruments, even notes with no instrument number next to them can change the sample (based on the active instrument’s sample map). When switching between samples, you must not forget to update the C-5 frequency of the playing sample as well. |
| glissando.it | 6,132 | untitled | `pitchvs` | PASS | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| globalvol-invalid.it | 368 | should remain silent | `silent` | GAP | Out-of-range global volume commands (V81...VFF) should not change the current global volume. This test module should remain completely silent. |
| GlobalVolFirstTick.it | 1,377 | Global vol on first tick | `corr` | PASS | Set Global Volume (Vxx) should be applied on the first tick (and multiples in case of pattern delays). If played correctly, the first and second row of this module should sound more or less identical, i.e. each row should play 16 fading notes. |
| GlobalVolume-Macro.it | 111,713 | Global / Channel Volume | `corr~` | GAP | Global volume, channel volume and various other parameters are taken into account when interpreting the 'u' and 'v' letters in MIDI macros. However, this feature seems to be quirky, and I have decided not to support these quirks in OpenMPT, as I do not think that anyone used this feature in Impulse Tracker very much and I would want it to work in a sane way when using it to control instrument plugins in OpenMPT. The quirks are: * Channel and global volume seem to be applied one row after they have been set. This does not seem to be the whole truth, though, as looking at pattern 0, row 9, you should hear that IT applies the M40 channel volume change on row 10. * Instrument / sample volume also seems to be applied one row late when using the 'u' macro, but not the 'v' macro (compare first and second pattern, row 15 - 22 each). There are also some problems with volume swing which might be fixed later. |
| gm-trippy01.it | 993,199 | SIxxTY minutes | `corr` | PASS | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| gxsmp.it | 45,045 | *(empty)* | `sides` | PASS | Another test case with an empty sample map slot which is simply ignored by Impulse Tracker. |
| gxsmp2.it | 68,166 | *(empty)* | `sides` | PASS | Going one step further by also changing the sample next to that portamento. |
| gxxtest.it | 91,613 | porta + sample change | `sides` | PASS | And another similar test. |
| gxxtest2temp.it | 220,575 | porta + sample change | `corr` | PASS | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| InitialNoteMemory.it | 438 | Should stay silent | `silent` | PASS | The initial "last note" memory of each channel in Impulse Tracker is initialized to C-0. So the first lone instrument number without any note next to it will play a C-0 of that instrument. |
| InitialNoteMemoryInstrMode.it | 2,788 | Should stay silent | `silent` | PASS | A variation of InitialNoteMemory.it, but in instrument mode. The lowest note of instrument 1 has no sample association, which will also cause subsequent notes without instrument number to not play. |
| ins-flt-porta-reset.it | 28,145 | instrument filter reset | `corr` | PASS | Instrument filter settings should not be applied if there is a portamento effect. |
| ins-oc.it | 297,533 | *(empty)* | `sides` | PASS | Instrument number resets envelope behaviour test with Old Effects enabled, Compatible Gxx enabled: Always reset envelopes. Note: Some output drivers play the instruments with Envelope Carry enabled differently in Impulse Tracker (see CarryNNA.it for an explanation why this happens). A previous version of this test reflected the behaviour of those drivers, but technically for the wrong reason (they relied on a bug / misunderstanding of the Carry feature in OpenMPT). As this OpenMPT bug was fixed, the test case was adjusted to follow the WAV writer / SB16 MMX driver behaviour. |
| ins-ox.it | 243,832 | *(empty)* | `sides` | PASS | Instrument number resets envelope behaviour test with Old Effects enabled, Compatible Gxx disabled: Reset envelopes if there is no tone portamento. Note: Some output drivers play the instruments with Envelope Carry enabled differently in Impulse Tracker (see CarryNNA.it for an explanation why this happens). A previous version of this test reflected the behaviour of those drivers, but technically for the wrong reason (they relied on a bug / misunderstanding of the Carry feature in OpenMPT). As this OpenMPT bug was fixed, the test case was adjusted to follow the WAV writer / SB16 MMX driver behaviour. |
| ins-xc.it | 264,931 | *(empty)* | `sides` | PASS | Instrument number resets envelope behaviour test with Old Effects disabled, Compatible Gxx enabled: Reset envelopes if there is a tone portamento. Note: Some output drivers play the instruments with Envelope Carry enabled differently in Impulse Tracker (see CarryNNA.it for an explanation why this happens). A previous version of this test reflected the behaviour of those drivers, but technically for the wrong reason (they relied on a bug / misunderstanding of the Carry feature in OpenMPT). As this OpenMPT bug was fixed, the test case was adjusted to follow the WAV writer / SB16 MMX driver behaviour. |
| ins-xx.it | 209,417 | *(empty)* | `sides` | PASS | Instrument number resets envelope behaviour test with Old Effects disabled, Compatible Gxx disabled: Never reset envelopes. |
| InstrAfterMultisamplePorta.it | 1,174 | Should remain silent | `silent` | GAP | A lone instrument number should only reset sample properties to those of the corresponding sample in instrument mode. Example: C#5 01 ... <-- sample 1 C-5 .. g02 <-- sample 2 ... 01 ... <-- still sample 1, but with properties of sample 2 In the above example, no sample change happens on the second row. In the third row, sample 1 keeps playing but with the volume and panning properties of sample 2. |
| InstrumentNumberChange.it | 14,233 | Instrument Number Change | `sides` | PASS | While Impulse Tracker cuts playing samples if it encounters an invalid sample number in sample mode, the same does not happen if we are in instrument mode. |
| JxxTicks.it | 83,483 | Left = Right | `corr` | PASS | Impulse Tracker’s arpeggio logic is pretty sane compared to some other trackers, but one detail should be kept in mind: Pattern Delays reset the tick counter, but it keeps incrementing with Fine Pattern Delays. The arpeggio sequence thus resets every (ticks per row + fine pattern delay) ticks. |
| last.it | 23,345 | The Last Morning | `corr` | PASS | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| LinearSlides.it | 17,856 | *(empty)* | `sides` | PASS | Impulse Tracker internally uses actual frequency values, while Fasttracker 2 still uses exponentially scaled fine Amiga periods. When doing fine slides, errors from using periods instead of frequency can add up very quickly, and thus the two channel's frequency in this test will converge noticeably. |
| LoopBreak.it | 15,136 | *(empty)* | `sides` | PASS | A pattern break (Cxx) on the same row as the end of a pattern loop (SBx) repeats the pattern loop x times and then jumps to the desired row. However, a position jump (Bxx) on the same row as the end of a pattern loop prevents the loop from being executed if it is right of the SBx effect. In this test, the left and right channel of the module should produce the same click patterns. |
| LoopStartAfterPatternEnd.it | 14,987 | Out-of-range loop restart | `corr` | PASS | Since the start row of a pattern loop is not reset on pattern transitions, it is possible to use a loop start past the end of the current pattern when using a pattern loop without explicit start command (SB0). In this case, playback should continue in the next pattern. In the example, this happens because the loop start is set to one row after the loop end after properly terminating the loop in pattern 0. |
| LxxWith0Portamento-Amiga.it | 91,208 | *(empty)* | `corr` | PASS | A strange edge case when using Lxx (Volume Slide + Tone Portamento) while the tone portamento effect memory is 0: The tone portamento command is not initialized properly in this case, causing it always to assume that it's trying to execute a portamento down. If the current note is below the note to which the tone portamento would lead, this causes the note to immediately jump to the target note. If the current note is above the target note, nothing happens. |
| LxxWith0Portamento-Linear.it | 93,068 | *(empty)* | `corr` | PASS | Same as LxxWith0Portamento-Amiga.it, but with linear slides. The difference is that when the current note is above the target note, the frequency is decremented by 1 Hz on every tick (linear slides always slide by at least 1 Hz). |
| macro-lastnote.it | 7,545 | Filter Notes | `silent` | PASS | A test of the MIDI macro letter “n”. This letter will always send the MIDI note value of the last triggered note, note cuts and similar “notes” are not considered. This module should remain silent as both channels should receive exactly the same cutoff values. |
| MacroExtendedParam.it | 6,554 | Should stay silent | `silent` | PASS | Even fixed macros (Z80-ZFF) can contain the letter “z”, which inserts the raw command parameter into the macro (i.e. a value in [80, FF[). In this file, macro ZF0 is used to insert byte F0 into the string. This way, two MIDI messages to set both the filter cutoff and resonance to 60h are created, which are the same filter settings as used in instrument 2, so the module should stay silent. |
| midipoop.it | 35,958 | *(empty)* | `none` | n/a | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| multisample.it | 1,135 | left chn == right chn | `corr` | PASS | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| MultiZxx.it | 21,898 | Should stay silent | `silent` | PASS | A MIDI macro can contain more than one MIDI message. In this case, the Z90 macro sets both the filter cutoff frequency and resonance, so if only the first MIDI message is considered in this macro, the module will no longer stay silent at row 8. |
| NoMap.it | 31,251 | Sample Map | `sides` | PASS | Yet another sample map test case. Why are there so many of them? They are all fixed by the same code... |
| NoMapEffects.it | 58,584 | Left Chn = Right Chn | `sides` | PASS | Empty instrument note map slots are truly one of the most mysterious parts of Impulse Tracker’s reply routines. This particular test started out to verify that a currently playing instrument’s envelopes are not reset by sample-less note map slots, but it quickly evolved into a complete nightmare. In this test you see many global effects, and not a single one of them does anything. They do not jump around in the pattern, they do not modify the tempo. Anything in a cell where a sample-less note map slot is hit is ignored completely. This also affects the first row of the module due to InitialNoteMemory.it - this mechanism also takes previously triggered notes into account. Only on row 3 it does not apply, because Note Off / Note Cut / Note Fade invalidate the previously triggered note. All in all, this absolutely crazy test case should play identically on the left and right channel. |
| NoSlide.it | 6,889 | No Sliding! | `corr` | PASS | This seems to be just a fancy test of portamento from a stopped note, but in this case an empty sample slot assigned to the same instrument was played before. |
| NoteFade-InsMode.it | 1,562 | Note Fades Out | `corr` | PASS | A “note fade” note (any invalid note) should fade out the instrument using its fadeout value. |
| NoteFade-SmpMode.it | 362 | No Fade in Sample Mode | `corr` | PASS | A “note fade” note (any invalid note) should not do anything in sample mode. The sample should not be stopped. |
| NoteFade.it | 7,726 | untitled | `corr` | PASS | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| noteoff2.it | 31,978 | *(empty)* | `sides` | PASS | The sample changes on rows 4 and 20, but not on rows 8 and 24. However, the new sample′s default volume is loaded. |
| noteoff3.it | 31,929 | *(empty)* | `corr` | PASS | This is the same as noteoff2.it, but with old effects enabled. In this case, the sample should never fade out. |
| NoteOffInstr.it | 1,101 | Should Remain Silent | `silent` | PASS | Any kind of Note Cut (SCx or ^^^) should stop the sample and not set its volume to 0. A subsequent volume command cannot continue the sample, but a note, even without an instrument number can do so. When played back correctly, the module should stay silent. |
| Off-Porta-CompatGxx.it | 11,306 | Note-Off + Porta (Co-Gxx) | `sides` | PASS | When "Compatible Gxx" is enabled, the key-off flag should also be removed when continuing a note using a portamento command (row 2, 4, 6). This test case was written to discover a code regression when fixing Off-Porta.it). |
| Off-Porta.it | 11,081 | Note-Off + Porta | `sides` | PASS | When "Compatible Gxx" is disabled, the key-off flag should only be removed when triggering new notes, but not when continuing a note using a portamento command. |
| OffsetWithInstr.it | 7,647 | Should remain silent | `silent` | PASS | An offset effect can be triggered if only an instrument number and no note is next to it, if the last triggered note was not a note cut, note off or note fade. |
| PanbrelloHold.it | 95,041 | Panbrello on empty rows | `side` | PASS | The panbrello offset should not only be added on the same row as the panbrello effect appears on, but also on all follow-up rows, until a panning command or a new note is encountered. This test case should remain mostly silent. |
| PanReset.it | 564 | Only notes reset panning! | `silent` | PASS | Contrary to XM, the default instrument and sample panning should only be reset when a note is encountered, not when an instrument number (without note) is encountered. The two channels of this module should be panned identically. |
| PanResetInstr.it | 1,745 | Should remain silent | `silent` | PASS | Instruments and samples with a defined panning should not override the channel panning for following notes. That is, if a different instrument with no panning set follows an instrument that has panning set, the first instrument’s panning should not be applied to the second instrument, but rather the channel panning as it was set before playing the first instrument (or if the channel panning was changed while that instrument was playing, the new channel panning applies as well). If played correctly, this test case should remain silent. |
| PatternDelay-NoteDelay.it | 8,544 | PatternDelay vs NoteDelay | `sides` | GAP | Delayed notes (using SDx) that are on the same row as a Row Delay effect are retriggered on every repetition. Notes without a note delay are not retriggered. |
| PatternDelays.it | 38,262 | Pattern Delays | `sides` | PASS | Tick delays (S6x) are added up, but when there are multiple row delays (SEx), only the first one is considered. The tricky part here is that Impulse Tracker even ignores all row delays next to a SE0 row delay. I suggest to do the following: * Initialize a <tt>row delay</tt> variable with <tt>0</tt>. * Go through all channels. If there is a row delay on the current row and <tt>row delay</tt> is 0, set <tt>row delay = parameter + 1</tt>. * Calculate the complete row length: <tt>row length = (speed + tick delay) * max(1, row delay)</tt> |
| PatternDelaysRetrig.it | 28,509 | Pattern Delays | `sides` | GAP | Rows on which a row delay (SEx) effect is placed have multiple “first ticks”, i.e. you should set your “first tick flag” on every tick that is a multiple of <tt>speed + tick delay</tt>. In this test module, the note pitch is changed multiple times per row, depending on the row and tick delay values. Note: This test case broke in r3520 and was fixed again in r4895. |
| PitchPanReset.it | 1,616 | Should stay silent | `silent` | PASS | Pitch/Pan Separation can be overridden by panning commands, and should not be affected by Note Off or Note Fade notes. |
| porta-offset.it | 14,665 | gx + Oxx | `sides` | PASS | Unlike Fasttracker 2, Impulse Tracker does not ignore offset commands next to portamentos and executes them both. Even ModPlug Tracker 1.16 gets this test right. |
| PortaCutCompat.it | 492 | *(empty)* | `level` | PASS | A follow-up test to PortaSampleCompat.it and PortaInsNumCompat.it to verify that the behaviour described in these tests is not used when currently no note is playing. Both channels should sound identical. |
| PortaInsNum.it | 73,817 | Instruments + Portamento | `sides` | PASS | Portamento with funny sample maps. Without compatible Gxx, portamento between different samples should play the new sample. |
| PortaInsNumCompat.it | 67,615 | Instruments + Portamento | `sides` | PASS | Portamento with funny sample maps, in compatible Gxx mode. With compatible Gxx, portamento between different samples should keep playing the old sample. |
| PortaJustStoppedNote.it | 17,949 | Porta After Stopped Note | `corr` | PASS | Fade-Porta.it already tests the general case of portamento picking up a stopped note (portamento should just be ignored in this case), but there is an edge case when the note just stopped on the previous tick. In this case, OpenMPT did previously behave differently and still execute the portamento effect. |
| PortaReset.it | 438 | *(empty)* | `corr` | PASS | Impulse Tracker completely resets the tone portamento target on every new non-portamento note, i.e. a follow-up Gxx effect should not slide back to the previously triggered note. |
| PortaResetAfterRetrigger.it | 1,156 | Should remain silent | `silent` | PASS | After a note has stopped playing, a lone instrument number can restart the note. In this case, portamento and other properties should be reset. |
| PortaSample.it | 5,580 | Portamento + Samples | `pitch90` | PASS | Impulse Tracker executes the portamento when switching to instrument two on the second row when compatible Gxx is disabled. |
| PortaSampleCompat.it | 7,096 | Portamento + Samples | `pitch90` | PASS | Impulse Tracker executes the portamento and doesn't switch to the new sample on the second row when compatible Gxx is enabled. |
| PortaSmpSwap.it | 7,948 | Porta Glitch | `sides` | GAP | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| RandomPan.it | 2,236 | Everything must be random | `corr` | PASS | Pan swing should not be overridden by effects such as instrument panning or panning envelopes. Previously, pan swing was overridden in OpenMPT if the instrument also had a panning envelope. In this file, pan swing should be applied to every note. |
| RandomWaveform.it | 531 | *(empty)* | `side` | PASS | When selecting the random waveform for panbrello, the “speed” nibble indicates for how many ticks the random value will be held. This behaviour is not used for vibrato / tremolo. |
| ResetEnvNoteOffOldFx.it | 8,562 | Left = Right Chn | `sides` | PASS | In Old Effects mode, an instrument number next to a note-off does not just recall the default volume and panning, but also resets the envelopes. If the instrument is different from the currently playing instrument, the new instrument's envelope and default sample settings (default volume, panning, but not global volume) are loaded, but the old sample waveform keeps playing. When played correctly, the left and right audio channel should sound identical. On the last note, the tracker channels swap their stereo position. |
| ResetEnvNoteOffOldFx2.it | 50,873 | *(empty)* | `corr` | PASS | An extension of ResetEnvNoteOffOldFx.it which also tests instrument note-off and sample sustain loop behaviour: While the sample sustain loop should be released, the instrument should not be faded out. |
| retrig-short.it | 1,393 | first note doesn't retrig | `corr` | GAP | Impulse Tracker does not retrigger notes that are shorter than the duration of a tick. One might argue that this is a bug in Impulse Tracker, but OpenMPT emulates it anyway. |
| retrig.it | 116,177 | *(empty)* | `sides` | GAP | A combination of the retrigger effect and instrument envelopes. Not sure how this works. |
| s77.it | 104,458 | Envelope pausing | `sides` | PASS | The S77 / S79 / S7B commands pause the instrument envelopes, they do not turn them off. S78 / S7A / S7C should resume the envelope at exactly the position where it was paused. In this test, it is again very important that the envelope position is incremented before the point is evaluated, not afterwards (see EnvLoops.it). |
| S7B_StillAppliesFilter.it | 1,612 | Should remain silent | `silent` | PASS | Even when the filter envelope is turned off before its first tick is even processed through command S7B, the filter should still be applied. In this case, a filter cutoff equivalent to the midway envelope value is applied. |
| s7xinsnum.it | 109,424 | *(empty)* | `sides` | PASS | Changing the NNA action through the S7x command only affects the current note - The NNA action is reset on every note change, and not on every instrument change. |
| SampleNumberChange.it | 3,327 | Sample Number Change | `sides` | PASS | Contrary to InstrumentNumberChange.it, even ModPlug Tracker 1.16 passes it. |
| SampleSustainAfterPorta.it | 118,943 | SampleSustainAfterPorta | `sides` | PASS | When a sample’s sustain loop was released, and a new note from a different sample is played with tone portamento applied, the second sample’s sustain loop also stays released. |
| SampleSustainAfterPortaCompatGxx.it | 124,135 | SampleSustainAfterPorta | `sides` | PASS | Same as SampleSustainAfterPorta.it, but with Compatible Gxx turned on. |
| SampleSustainAfterPortaInstrMode.it | 82,183 | SampleSustainAfterPortaIN | `sides` | PASS | Same as SampleSustainAfterPorta.it, but in instrument mode. Here a difference in the behaviour can be observed when doing a second switch after the initial note-off: The first time, the sustain loop remains disabled, but for the subsequent note, the sustain loop is used again. This does not happen in sample mode. |
| sbx-priority.it | 8,244 | 1x high, 4x low | `sides` | PASS | This is an extension of LoopBreak.it. A position jump (Bxx) on the same row as the end of a pattern loop prevents the loop from being executed if it is right of the SBx effect, but if the position jump is left of the SBx effect, the loop should be prioritized. In this test, the left and right channel of the module should produce the same beep patterns. |
| SCx-Reset.it | 1,127 | Should remain silent | `silent` | GAP | When a lone instrument number after a SCx command picks up the previous note, it resets its pitch to the original note, undoing any portamento effects - the same as if there was a note next to the instrument number. If there is a note and a tone portamento next to an SCx command, the Note Cut is not executed - unless there is also a row delay effect and we are on the second repetition of the row. When played correctly, this test should remain silent. |
| scx.it | 149,809 | scx + instr | `silent` | PASS | The SCx command cuts notes just like a normal note cut (^^^), it does not simply mute them. However, there is a difference when placing a lone instrument number after a note that was cut with SCx and one cut with ^^^, as it can be seen in this test case. |
| SlideDelay.it | 16,463 | Slides + Tick Delay | `silent` | GAP | If there's a note delay, slide and vibrato commands in the volume column next to it should not start before the delay has finished. So if there's a fine volume slide next to a SD5 effect should start on the 6th (one-based) tick. If this was a normal volume or pitch slide and the speed was 6 ticks per row, it would never execute, as the first non-zero tick would be the seventh tick. |
| smallest.it | 201 | smallest playing .IT | `level` | PASS | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| SmpInsPanSurround.it | 2,295 | Smp/Instr Pan vs Surround | `corr` | PASS | Sample and instrument panning override the channel surround status, i.e. surround is turned off by samples or instruments with panning enabled. |
| StoppedInstrSwap.it | 512 | Should Remain Silent | `silent` | PASS | An instrument number with no note or next to a ^^^ should always be remembered for the next instrument-less note, even if sample playback is stopped. |
| surround-pan.it | 2,171 | surround + pan | `sides` | PASS | Pan swing, panbrello, panning envelopes, etc. should have no effect on surround channels. |
| SusAfterLoop.it | 193,710 | Sustain after Loop | `sides` | PASS | When a sample sustain loop, which is placed partly or completely behind a “normal” sample loop is exited (through a note-off event), and the current sample playback position is past the normal loop’s end, it is adjusted to <tt>loop start + ((current position - loop start) % loop length)</tt>. |
| SwapNNA.it | 1,644 | Instrument Swap NNA | `silent` | PASS | Related to s7xinsnum.it, the NNA action should be reset when doing an instrument swap with portamento. |
| swaptest.it | 361,654 | Sample swapping | `silent` | PASS | A test focussing on finding the correct sample playback position when switching samples “on the fly” (using instrument numbers without notes next to them). The module should remain silent when being played. |
| swing1.it | 961 | v00 == Silence | `corr` | PASS | Probably a very MPT-specific bug, as OpenMPT was adding the volume swing to the current volume, so even after setting the volume to 0, it was possible that you could hear the sample playing. |
| swing2.it | 2,129 | Both patterns == Silence | `none` | n/a | This module should remain completely silent, as the random variation is multiplied with the sample volume. |
| swing3.it | 2,121 | Check volume levels in IT | `swing` | n/a | Of course you are not supposed to produce the same sequence of random number to fulfil this test case. I think this was just a test to explore which volume variables are actually affected by volume swing, and how it is applied. |
| swing4.it | 2,133 | Check volume levels in IT | `swing` | n/a | Same as above. |
| swing5.it | 2,130 | Check volume levels in IT | `swing` | n/a | Same as above. |
| test-notes1c.it | 1,346,705 | schism 2010 tests | `corr` | PASS | *(not on the wiki: the server publishes this file, the test-cases page does not document it)* |
| tickdelay.it | 2,298 | Note Delay vs Tick Delay | `sides` | PASS | This test detects whether out-of-range note delays are handled properly. If the SDx parameter is greater than the row length (including tick delay, but excluding row delay), any note and volume effects next to it are supposed to ignored (interestingly, the instrument number is saved, but not instantly used). The first two rows test tick delay behaviour (OpenMPT passes this test since revision 1306), the third row tests row delay behaviour. |
| tremolo.it | 135,250 | Tremolo Waveforms | `corr~` | PASS | A test for checking if tremolo tables are implemented correctly. |
| vibrato-oldfx.it | 134,517 | Vibrato Waveforms Old FX | `corr~` | GAP | A test for checking if vibrato tables are implemented correctly when old FX are enabled. Vibrato is played backwards in this mode! |
| vibrato.it | 135,197 | Vibrato Waveforms | `corr~` | GAP | A test for checking if vibrato tables are implemented correctly when old FX are disabled. |
| VibratoDouble.it | 22,242 | *(empty)* | `pitch` | PASS | Vibrato in the volume column should be applied separately from vibrato in the effect column. The two commands will add up when occuring at the same time. However, since there is only one vibrato effect memory for both commands, the volume column’s vibrato parameter has precedence if it is not 0. |
| VibratoSweep0.it | 737 | Should remain silent | `silent` | PASS | Auto-vibrato should not be processed at all if the rate (speed) is 0. This is relevant for vibrato waveforms that do not start at zero, i.e. all except sine. |
| vol-env-carry.it | 21,156 | volume env carry | `sides` | PASS | Similar to flt-env-carry.it. This test case temporarily broke in revision 1481 and was fixed in revision 1781. |
| VolColMemory.it | 712 | Volume Column Memory | `silent` | PASS | Volume column commands a, b, c and d (volume slide) share one effect memory, but it should not be shared with Dxy in the effect column. Furthermore, there is no unified effect memory across different kinds of volume column effects (that's how OpenMPT used to handle it up to revision 1544). |
| VolColNoSlideMemoryPropagation.it | 596 | Should remain silent | `silent` | PASS | An extension of VolColMemory.it. While that test case verifies that regular Dxy volume slides do not propagate their effect memory to the volume column, it fails to verify the other way around. This test case rectifies that, also checking that volume column commands a, b, c and d do not update the Dxy effect memory. |
| Volume-Macro-Letters.it | 5,702 | Volume Macro Letters | `silent` | PASS | This test demonstrates how Zxx macros are parsed in Impulse Tracker: * Macros are evaluated only on the first tick. * They appear to be parsed after note / instrument information has been read from the pattern, but before any other effects (excluding "Set Volume"). * 'u' and 'v' macros seem to emit at least a value of 1, not 0 - v00 corresponds to Z01. I am not quite sure why the first row with notes on it emits a filter value of 1, and I am not even completely sure why OpenMPT gets this right. If interpreted correctly, the module should stay silent (minus slight filter artefacts, of course - but they should be nearly inaudible). |
| weirdloop.it | 14,973 | pattern loop test | `corr` | PASS | A nice broken pattern loop. The voice should say “1 4 2 1 4 2” and then repeat forever “3 4 2”. Theoretically, this would even work in ModPlug Tracker 1.16, if it did not reset the Cxx target on song loop. |
| ZxxSecrets.it | 362,531 | *(empty)* | `corr` | PASS | Impulse Tracker supports three MIDI macro characters which are not documented in MIDI.TXT: * <tt>h</tt>: Host channel, i.e. the pattern channel in which the Zxx command is encountered (0-based). * <tt>o</tt>: The last used sample offset value. The high offset (SAx) is not taken into account. Note that offsets above 80h are not clamped, i.e. they generate MIDI command bytes (e.g. O90 would cause a note-on command to be emitted). * <tt>m</tt>: This command sends the current MIDI note if the channel is a MIDI channel, but on sample channels the current loop direction (forward = 0, backward = 1) of the sample is stored in the same memory location, so the macro evaluates to that instead of a note number. In addition, the MIDI messages FA (start song), FC (stop song) and FF (reset) reset the resonant filter parameters (cutoff = 127, resonance = 0) for all channels, but do not immediately update the filter coefficients. Test Cases/IT Test Cases |

Source URLs are `https://resources.openmpt.org/player_tests/it/<File>`.

## local/_corpus/classics/ (7 files, 9,754,267 bytes)

Not ours to pass on, and nothing fetches them: `sh tools/it-ab.sh` scores
four of them (five rows), and the unit tests load and write back all seven.

Real-world scene modules from [The Mod Archive](https://modarchive.org/). Module pages:
`https://modarchive.org/index.php?request=view_by_moduleid&query=<id>`.

| File | Bytes | Embedded song name | Source URL | Why chosen |
|---|---:|---|---|---|
| razorbck.it | 940,416 | Razorback | https://api.modarchive.org/downloads.php?moduleid=65350 | Skaven (Future Crew) - Razorback; canonical IT-era track, appeared in Unreal |
| beyond_the_network.it | 4,516,958 | Beyond the Network | https://api.modarchive.org/downloads.php?moduleid=156184 | Skaven - Beyond the Network; classic late-90s IT scene track |
| drmgreen.it | 780,622 | dreaming in green | https://api.modarchive.org/downloads.php?moduleid=40698 | Necros (Five Musicians) - Dreaming in Green; canonical 1996 IT classic |
| amber.it | 843,274 | amber poison | https://api.modarchive.org/downloads.php?moduleid=33413 | Necros - Amber Poison; well-known Necros IT track |
| 1_channel_moog.it | 5,624 | 1 channel !!! | https://api.modarchive.org/downloads.php?moduleid=158975 | single-channel minimal module; simplest possible playback test |
| dk-tune.it | 4,085 | EstEps tune | https://api.modarchive.org/downloads.php?moduleid=195148 | 4mat - EstEps tune; small chiptune by legendary chip musician 4mat |
| drozerix_-_perfect_pale.it | 2,663,288 | Perfect Pale | https://api.modarchive.org/downloads.php?moduleid=209624 | Drozerix - Perfect Pale; simple public-domain IT chiptune (simple patterns, but 16-bit samples make the file 2.6 MB) |

## Not obtained / substitutions

- **Tempo/speed (Txx/Axx)**: the OpenMPT IT test-case page has no dedicated tempo/speed test module; timing semantics are instead covered here via PatternDelays.it / PatternDelaysRetrig.it (row length = `(speed + tick delay) * row delay`).
- **PatLoop-Break.it, VibratoReset.it**: these exist only on the XM test-case page, not the IT page. IT-side analogues chosen instead: LoopBreak.it + sbx-priority.it (pattern loop), vibrato.it + VibratoDouble.it (vibrato).
- **Skaven — "2ND PM"**: on The Mod Archive this is `2nd_pm.s3m` (module 212083), an S3M, not an IT file — skipped.
- **Karsten Koch**: guessed-artist search on The Mod Archive returned no .it modules (he tracked mostly XM) — substituted second tracks by Skaven and Necros.
- **Purple Motion**: his classics are S3M-format; the only .it found (`drop_mania_mobile.it`) is a later mobile-game track, not a canonical scene release — skipped.
- `drozerix_-_perfect_pale.it` is musically a simple chiptune but 2.6 MB on disk (16-bit samples); the genuinely tiny simple files are `1_channel_moog.it` (5.6 KB) and `dk-tune.it` (4.1 KB).

## inst/ (39 files, ~627 KB) — the instrument corpus (I.2a + I.2e + I.3d + I.3d++ + s147 + s152 + s153 + s158 + s161 + s165 + 0.15.0)

Authored by `python3 tools/mkit.py inst-corpus tests/corpus/inst`
(session 26; the swing pair s28, the filter four s30, the pitch ladder,
autovib and nna-keepvol s32, tick-residue + surround s147, order-oor s152,
the mono-flag PAIR s153 —
deterministic, regenerate and `cmp` at will). mkit is a
deliberate SECOND implementation of ITTECH's instrument block (the Zig
loader/writer being the first), which is what makes `semantics.it` a
real cross-check: Python authored it, Zig asserts it field-by-field
(`src/it/tests.zig`), and a shared misreading cannot hide the way it
can inside a `write(load(f))` round trip.

One behavior per file. All run speed 6 / tempo 125 (tick = 20 ms,
row = 120 ms) on a looped sine (`tone()`, ~261 Hz at C-5), so nothing
but the feature under test shapes the amplitude. `sh tools/it-ab.sh`
scores every audible file against `openmpt123 --render` (RMS-envelope
correlation, pinned 2026-08-06); the two pan files are judged by
STEREO THIRDS (`tools/wav_lr.py`) instead, because a mono mix cannot
see a pan bug.

| File | Bytes | Expected behavior | Oracle |
|---|---:|---|---|
| env-decay.it | 9,236 | One held note; the volume envelope ramps 64→0 over 150 ticks (3.0 s), then silence to the pattern's end. The RMS envelope IS the volume envelope. | +1.000 |
| env-sustain.it | 9,239 | Attack to a SUSTAIN-LOOP plateau (nodes 1–2); note off at row 32 (3.84 s) releases it down the 30→80-tick ramp (1.0 s). | +1.000 |
| env-loop.it | 9,236 | A LOOPING envelope (64→16→64, 24 ticks) tremolos a held note forever — the key is never released; the loop cycles regardless. | +0.992 |
| s78-env-on.it | 9,252 | **THE ENVELOPE SWITCHED ON PER NOTE (s158, XXVII.b — blue flame's CH01).** One instrument carrying a pluck — 64 for 3 ticks, 8 by tick 10, 0 at tick 100 — with its envelope flag OFF, on the looped sine. Four bars of `C-5 01`: plain, with `S78`, plain, with `S78`. A plain note plays FLAT (the flag is the instrument's default); `S78` beside a note turns the envelope on for THAT note (IT.TXT: *"you may just want to use it a few times - this is the command that lets you do that!"*), so bars 2 and 4 pluck to −45 dB where bars 1 and 3 hold −20; the next plain note is flat again. Until s158 DUET's S78 could only re-enable an envelope the instrument already had on, so all four bars read flat: **+0.134** against openmpt (a −1000 ms lag search finding nothing), **+1.000** with the law — and Schism reads +1.000 against the same oracle. `S7A` and `S7C` follow the same law (the player test pins all three). | +1.000 |
| d0f-first-tick.it | 8,881 | **`D0F` AND `DF0` ALSO SLIDE ON TICK 0 (s161, XXVII F23 — `aciddreams`' chopper).** ITTECH.TXT:838/841: *"Dx0 … If x = F, then slide up volume by 15 straight away also (for S3M compat)"*, and the mirror for `D0x` — so the two are a normal slide PLUS a fine one. One sequence on the looped sine at speed 3, then again at speed 6 (`A06`): `D0F` from v64, `DF0` up into the clip, `D0F` down to the floor on tick 0 itself, `DF0` from v08, `D00` recalling `D0F`, `K0F` and `LF0` (both are `D` here — measured on openmpt and Schism with a DC probe), and two controls, `D0E` (tick 0 flat) and `DFF` (fine up, tick 0 only); a `^^^` at row 48 so the tail judges no end-of-song rounding. `N0F` carries no such clause and does not slide on tick 0 on either player. Until s161 DUET ran `D0F` one tick late all row: **+0.980** (first quarter +0.898), **+1.000** with the law; Schism +1.000. | +1.000 |
| amiga-porta-top.it | 8,731 | **A GLIDE PAST THE PERIOD LADDER'S TOP LANDS ON ITS TARGET (s161, XXVII — `tangerine fascination`).** The one file here with AMIGA slides (header flag 3 off). A `Gxx` step is period-domain there: f' = 1712·8363·f / (1712·8363 − f·n), and at G#6 (c5 8232) a `GF0` step (n = 960) drives the divisor below zero. For `Fxx` that is out of range and ends the note; under `Gxx` the target is in range and openmpt and Schism both go straight to it. Pairs on the looped sine at speed 4: G#6 → `A-6 GF0`, G#6 → `E-7 GF0`, C-5 → `C-3 GF0` (down never leaves the ladder — a control), G#6 → `A-6 G20` (a step in range — a control), G#6 → `A-6 GF0` + `G00` (the memory), `^^^` at row 48. Until s161 DUET's glide took the Fxx road and cut the voice on its first later tick — `tangerine fascination`'s lead channels went silent at every `GF0`: **+0.553** against openmpt, **+1.000** with the law (the pitch after each glide equal on all three players by zero crossings); Schism +1.000. | +1.000 |
| offset-past-end.it | 40,721 | **AN `Oxx` PAST THE SAMPLE'S END IS IGNORED — THE NOTE PLAYS FROM ITS START (s161, XXVII — `tangerine fascination`).** ITTECH.TXT:489: *"Oxx past the sample end will be ignored, unless 'Old Effects' is ON, in which case the Oxx will play from the end of the sample"* (IT.TXT:1688 the same). Instrument mode, two unlooped tones (A 28,800 samples, B 1,920 at v40): a note on the other instrument past its end (`C-5 02 O50`), the same instrument past its end (`C-5 01 O90`), an offset in range (`C-5 02 O05` — a control), and past the end on a note that had already ended; `^^^` at row 48. openmpt and Schism play all three past-end notes whole, from the start. Until s161 DUET silenced them — an M4 rule whose comment named `OffsetWithInstr.it`, whose `O10` never leaves its sample: **+0.671** against openmpt, **+1.000** with the law; Schism +1.000. | +1.000 |
| retrig-y0.it | 8,732 | **`Qxy` WITH y = 0 RETRIGGERS ON EVERY LATER TICK (s161, XXVII — `onslaught`).** No text says what y = 0 does; measured on openmpt and Schism with a position-ramp probe: `C-5 v60 Q60` restarts the note on ticks 1, 2, 3 … at ×2/3 each time, and a `Q00` with no memory restarts it on every tick. On the looped sine a restart alone is inaudible, so the volume ladders carry the file: `Q60` (×2/3), `Q70` (½), `QA0` (+2 up from v32), each on its note row and the next, then `Q03` and a `Q00` recalling it as controls; `^^^` at row 40. Until s161 DUET returned early on y = 0 and every ladder read flat: **+0.523** against openmpt, **+1.000** with the law; Schism +1.000. | +1.000 |
| dxy-both.it | 8,760 | **A `Dxy` WITH BOTH NIBBLES SET AND NEITHER F DOES NOTHING (s161, XXVII).** ITTECH.TXT:835: *"Order of testing: Dx0, D0x, DxF, DFx"* — `D35` is none of them. On the looped sine from v32: `D35`, `D53` and a `D00` recalling `D53` (three rows each), then `D30` and `D05` from v48 as controls, and `D35` again. openmpt and Schism hold the volume through every both-nibbles row (a DC probe, per tick). `N35` is NOT in the file: the players disagree on it (openmpt ignores it, Schism slides down). Until s161 DUET slid a both-nibbles value up by x: **+0.916** against openmpt, **+1.000** with the law; Schism +1.000. | +1.000 |
| tremor.it | 8,848 | **`Ixy` GATES x TICKS ON AND y OFF — THE +1 IS OLD EFFECTS' ALONE (s165, XXVII.f).** ITTECH.TXT:858: *"if (x != 0) { ontime = x; if (oldeffects) ontime++; }"*, the same for y. On the looped sine, eight blocks, each a fresh `C-5 v64`, four rows of tremor, a `^^^` and a rest: `I11`, `I21`, `I12`, `I21` → `I10`, `I21` → `I01`, `I32` → `I00`, `I11` with a row without an `I` between, `I43`. Measured tick for tick with a DC probe on openmpt and Schism, identical (both DUMB's machine): the gate runs from the row's tick 0, a fresh channel starts ON, the phase CARRIES across a new note and stands still on a row with no `I`, and a zero nibble is ONE tick — where the text would keep the previous time. Until s165 DUET waited out tick 0 and added one to both times, so `I11` gated 2 / 2 (+0.807). | +1.000 |
| tremor-oldfx.it | 8,848 | **THE SAME UNDER OLD EFFECTS (s165, XXVII.f).** `tremor.it` byte for byte but header flag 4 (Old Effects) ON: every phase is one tick longer, a zero nibble included (`I11` = 2 / 2, `I10` = 2 / 1). DUET's old arithmetic happened to be this for non-zero nibbles, but not its tick-0 start or its carry (+0.781). | +1.000 |
| note-cut-sc0.it | 8,746 | **`SC0` CUTS ON TICK 1, AS `SC1` DOES (s165, XXVII.f).** IT.TXT: *"SCx Note cut after x frames"*; ITTECH has no entry. On the looped sine at speed 6: `SC0` beside a note, `SC2`, an `S00` recalling it (tick 2), `SC0`, an `S00` recalling THAT (tick 1), `SC0` on a row with no note, `SC1`, `SC0`, and `SC0` under `SE1`. Every `SC0` cuts on tick 1 on openmpt and Schism alike (at speed 1 neither player ever reaches it). Until s165 DUET's arm asked for tick 0 on a tick that is never the row's first, so every `SC0` rang on (+0.328). The residue to +1.000 is the cut's shape (openmpt's click filter, F20). | +0.996 |
| glissando-snap.it | 17,383 | **`S11` SNAPS A TONE PORTAMENTO UP TO THE SAMPLE'S NEXT SEMITONE (s165, XXVII.f).** No IT text names `S1x` (an S3M inheritance); measured with a pitch tracker on openmpt and Schism. On the looped sine: A, `C-5` → `E-5 G02` under `S11` — C#5, D-5, D#5, E-5, the semitone AT OR ABOVE the running pitch from the glide's first step, never the nearest; B, `E-5` → `C-5` with `S10` mid-glide (the true pitch at once); C, `C-5` → `C-6` whose `G` rows stop after three — openmpt holds the snapped D-5 until the next note, Schism lets go (the oracle's is taken, 12 c off the witness there); D, `E02` slides on a fresh note — never snapped; E, a sample at c5speed 10000 — ITS ladder, 309.5 c above the first. A constant-level tone: its `corr` reads +1.000 and the `pitch` median 0.5 c with the command MISSING, so it-ab judges it by `pitch90` (the unsnapped render 61.3 c). Until s165 DUET ignored `S1x`. | p90 2.4 c |
| env-carry.it | 9,828 | The same 4 s decay envelope retriggered every 6 rows. Rows 0–24: carry OFF — every note restarts the decay (a loudness saw). Rows 32–56: carry ON — the envelope falls straight through the retriggers. | +1.000 |
| env-pan.it | 9,236 | A looping pan envelope sweeps hard L → hard R → L over 100 ticks (2.0 s). Judged by stereo thirds; mono RMS is blind here. | sides match |
| env-pitch.it | 9,236 | A looping ±2-semitone pitch-envelope wobble (1.0 s period). RMS is NEARLY BLIND to pitch — the correlation row only catches catastrophe. Since I.3d++ its real judge exists: the `pitch` row in it-ab.sh (`tools/wav_pitch.py`) diffs the two renders in CENTS (median measured 0.6c, bar 10c) — pre-fix, the wobble played at HALF depth and this row's correlation never blinked. | +0.986, pitch ≤10c |
| autovib.it | 9,268 | **Sample AUTO-VIBRATO (s32).** One held C-5 on a sample wearing 1_channel_moog's own vibrato bytes — ViS 21 (~4.1 Hz at 20 ms ticks), ViD 22 (±22 FINE slide units = ±34 cents), sweep 80 (full depth in ~1.4 s), sine. The law is openmpt's IT branch (= ITTECH's AX/AH ramp): phase read BEFORE the speed advance, sweep in 1/256th-depth units capped at depth×256, deflection as a coarse+fine slide-table delta sum — running through key-off releases and NNA tails, which is why moog's lead "fades out with a vibrato". The ViT byte is IT's own order (0 sine, 1 ramp down, 2 square — UNIPOLAR 64..0, 3 random) with (pos+1)/2 ramps: NOT the channel-vibrato waveform tables. Judged in CENTS (median 0.2c at pinning — both engines walk the identical deterministic curve); the correlation row would read +0.976 with the feature missing entirely. | corr +0.976, pitch ≤10c |
| nna-keepvol.it | 9,972 | **The NNA VOLUME LAW (s32) — an outgoing voice keeps the volume it played at.** Four sections: (A) anchor C-5 on the house sine (the in-file gain convention — this section pins the engines' global ~−6 dB offset); (B) a bright one-period 96-sample loop at c5 25048/gvl 48 — 1_channel_moog's lead regime — bare; (C) the same under **v16**; (D) v16 again, nna=OFF, with a v05 SD1 grace retrigger: the outgoing v16 voice must move to the background STILL AT 16. Ours ran the ins-column volume reset BEFORE the NNA move (openmpt runs CheckNNA first), snapping the voice to the sample default: **+12.04 dB = 64/16 exactly**, heard by m64 as "the lead is too loud" while the correlation row reads +1.000 either way. Judged by `tools/wav_level.py` (section D residual flat, median 0.02 dB at pinning); the one-line fix moved moog +0.750 → +0.899 and razorbck → +0.999. | corr +1.000, level ≤1.5 dB |
| pitch-scale.it | 9,268 | **The pitch-envelope UNIT-SCALE LADDER (I.3d++).** Plateaus of known envelope values, 1.0 s each: 0 +4 +8 +16 +24 +32 0 −8 −24. The openmpt-MEASURED law is HALF A SEMITONE per unit — the raw value ×8 into the coarse 1/192-octave slide table, magnitude capped at 255 — so the rungs must read +200/+400/+800/+1200/**+1594** (the cap shaves +32's last 6 cents), then −400/−1200. Judged in CENTS (`tools/wav_pitch.py`, median ≤ 10c; measured 0.2c) because the RMS row pins +0.981 with or without the scale halved — the very bug this file exists to catch scored 0.98 while playing every melodic interval at half height (moog's "too low" lead, m64's ear, s32). | corr +0.981, pitch ≤10c |
| nna-modes.it | 10,998 | Four 16-row sections, one NNA each, notes every 4 rows on ONE channel: CUT is monophonic; CONTINUE piles four held voices up; OFF releases each old note down the sustain envelope's 0.3 s tail; FADE overlaps 1.28 s fadeouts. S70 + ^^^ sweep the stack between sections (S70 coverage for free). | +0.995 |
| fadeout-rates.it | 9,804 | No envelope, so note-off starts the fade immediately. fadeout 16 → a 1.28 s tail; fadeout 128 → 0.16 s. The 8:1 tail ratio pins the `<<5` fadeout scale — a `<<6` misread halves it and the correlation collapses. | +1.000 |
| dpan-priority.it | 18,757 | **The pan-precedence verdict.** Three 16-row sections: (1) sample pan hard LEFT + instrument pan hard RIGHT — both set; (2) instrument pan alone → must be RIGHT; (3) sample pan alone → must be LEFT. openmpt123 renders section 1 **hard LEFT: the SAMPLE's pan wins when both are set.** Our player (instrument pan applied first, sample pan last) was correct all along; a schism reading had suggested the opposite. Pinned so nobody "fixes" it. | 1:L 2:R 3:L |
| notemap-split.it | 17,692 | Notes below C-5 play the sine as written; C-5 and up play the TRIANGLE transposed an octave down (note map, not pitch). The two samples carry different volumes (64 vs 32) so a wrong map is a wrong loudness — visible to RMS, not just ears. | +0.999 |
| pps-pan.it | 9,237 | **Pitch-pan separation (I.2e).** PPS 32 / PPC C-5, three 16-row sections: C-4 (12 below center) must land hard LEFT, C-6 hard RIGHT, C-5 dead centre. Judged by stereo thirds, and the side signature must MATCH openmpt's — `1:L 2:R 3:=`, pinned s28. The formula is `(note − PPC) × PPS / 2` on the 0..256 pan scale, applied ONCE at trigger to the MAPPED note (schism-verified). | thirds L/R/= |
| rand-vol.it | 9,344 | **Random volume variation (I.2e).** RV 50 on a HALF-volume gv term (gbv 64 → iv 32), so the ±50 % swing breathes both ways clear of IT's 0..64 clamp; the same C-5 retriggers every other row = 32 independent draws. **Correlation cannot judge randomness** — a no-swing build correlates with openmpt *better* than a differently-swung one (0.90 vs 0.85, measured s28), because the on/off structure dominates Pearson. The judge is `tools/wav_swing.py`: the CV of the 32 per-note RMS levels must land in [0.15, 0.35] on BOTH engines (measured: ours 0.223 fixed-seed, openmpt 0.22–0.26 re-rolling, a swingless build 0.000). Only the statistic must agree, never the sequence. | CV 0.15–0.35 |
| semantics.it | 17,592 | **The parse probe — not an audio row.** Every instrument field carries a distinct asymmetric value (NNA off / DCT note / DCA fade, fadeout 37, pps −7, gvol 99, random 13/27, filter bytes 0xBC/0x89, MIDI 5/17/0x0203, a 60–71→octave-down-sample-2 map, three envelopes with different flag sets, the pitch one FILTER-flagged). `src/it/tests.zig` asserts all of it. Change file and test together or not at all. | parse test |
| midi-macros.it | 5,152 | **The second parse probe: AN EMBEDDED MIDI CONFIGURATION (0.15.0).** ITTECH's Flags bit 7 and Special bit 3: 153 strings of 32 bytes in ITMIDI.CFG's layout, here behind an EDIT HISTORY of two entries (Special bit 1) that are not zero, so a loader that does not step over it reads garbage. SF0 = `F0F000h` (the host channel), SF1 = `F0F000o` (the last `Oxx`), SF2 empty, Z80–Z8F as IT ships them, and three macros that are one MIDI status byte each (`ZFA`, `ZFC`, `ZFF`). `src/it/tests.zig` reads it on either header bit, and the writer has to put the same 4,896 bytes back. OpenMPT's `ZxxSecrets.it` asked these questions first and still does where `local/_corpus/openmpt-tests/` is. One empty pattern, no sample. | parse test |
| flt-static.it | 47,979 | **The IT filter, static cutoffs (I.3d).** A looped SAW (harmonics all the way up — a sine can't show a lowpass) through five 12-row notes: no filter, then IFC 30/60/90/127 at resonance 0. Brightness must step with `fc = 110·2^(c/48 + ¼)`, `c = cutoff·(mod+256)/256` (schism/openmpt's shared curve, mod 256 = no envelope), and **IFC 127 + res 0 is the DISABLE rule** — that note must equal the unfiltered one. Scored +1.000 against openmpt at pinning. | corr +1.000 |
| flt-res.it | 47,414 | **The resonance ladder (I.3d).** IFC 50 held, IFR 0/40/80/120 — the damping is `10^(−3·res/320)` and the resonant peak grows through 1_channel_moog's own register (it runs res 111). The filter feedback reads back clamped at ±2× full scale (schism FlitClip = openmpt ClipFilter), so silly resonance saturates instead of ringing off. Scored +1.000 at pinning. | corr +1.000 |
| flt-env.it | 45,716 | **The filter envelope (I.3d).** The pitch envelope in its FILTER role (flag bit 7), node values SIGNED −32..+32 exactly like the pitch role (ITTECH; schism shifts +32 at load — the modifier is `value×8`, so +32 IS the no-envelope neutral and the sweep can only close from there). IFC 127 / res 40, envelope open → shut over 2 s → half-open. The first draft of this file was mis-authored 0..64 and openmpt's clamp quietly hid the player's mapping bug — the signed domain is the whole lesson. | corr +0.966 |
| flt-zxx.it | 45,744 | **Zxx macros (I.3d).** A no-filter instrument driven entirely from the pattern: Z60/Z40/Z20/Z10 stepping the cutoff down through IT's default SF0 macro, Z30 back up, then Z88/Z8F — the fixed macros, resonance 64 then 120 (`(param−0x80)×8`; Z90+ produce bytes ≥ 0x80 that IT's own handler refuses). Zxx has NO effect memory: Z00 means cutoff 0. Zxx survives bare-note triggers; an ENABLED IFC/IFR half re-seeds at every trigger and a DISABLED half keeps the channel value (openmpt's law, probe-verified — schism deviates here). | corr +0.977 |
| tick-residue.it | 14,509 | **THE TICK'S RESIDUE (s147, T4).** The one file here whose tick does NOT divide. Every other file in this directory runs at tempo 125, where a tick at 48 kHz is 960 samples EXACTLY — so for 147 sessions the corpus was blind BY CONSTRUCTION to how the engine resolves a fractional tick, and the engine resolved it differently from every other player (a remainder carry, average-exact, against openmpt's and schismtracker's per-tick `floor`). Four clocks, all fractional: **176/spd 6** (681.818 samples per tick, residue .818 — `1_channel_moog`'s own tempo), **110/spd 6** (1090.909, .909), **241/spd 12** (497.925, .925 — the fattest residue under BPM 255) and 176/6 again, reached through `Txx`+`Axx` on a cell that also plays. The tempo CHANGES are half the law: a tick is floored at the tempo standing when it starts, so an engine that rounded, or that carried a remainder across a `Txx`, drifts differently again. Drum hits on every beat with silence between them is what lets an RMS envelope correlation see it: over the twelve orders the two laws end ~105 ms apart, which no global lag search aligns away. **Measured at authoring: the truncation scores +1.000 (lag 0 ms, 82.8 s vs 82.8 s), the carry +0.704 (lag −50 ms, quarters .544/.915/.839/.498)** — ten times `it-ab`'s 0.03 DRIFT bar, which is the point of the file. | corr +1.000 |
| surround.it | 9,312 | **IT SURROUND (s147, T5).** The pan value that is not a pan POSITION. ITTECH's channel-pan byte: *"0 (absolute left) to 64 (absolute right). 32 = central pan, 100 = Surround sound"*, and `IT.TXT` gives it an effect as well — `S91`, *"Set surround sound!... This is a pseudo-panning command"* — plus its own reset rule: *"issuing either Xxx or S8x will cause the surround sound to be reset"*. It mixes **dead centre with one side's sign INVERTED**, the Dolby-style trick a Pro Logic decoder steers to the rear, so a MONO FOLD-DOWN CANCELS IT TO NOTHING. DUET centred it and flipped nothing for 147 sessions; no corpus file asked, while **40 of the 71 leads in `local/_leads/` use one road or the other** (`techno/majestic.it` is where it was named: seven surround channels, worst quarter **−0.395** — anti-correlated, not merely wrong). Eight 8-row blocks alternate LOUD / SILENT in the mono sum by construction: ch1 centre, ch2 header pan 100, ch3 armed by `S91` then disarmed by `S90`, then ch2 reset by `X80`, re-armed, reset by `S88`, re-armed. Every pan command sits **one row AHEAD of its note**, so what is pinned is a flag that SURVIVES a row and no same-row ordering question can muddy it. **Measured at authoring: with surround +1.000, without it +0.478** — an engine that skips the flip plays a FLAT envelope, so the correlation collapses instead of drifting. The mono sum is the right judge and `wav_lr` is NOT: surround reads `=` on stereo thirds exactly like a centre pan, only the sign differs. Blocks 5 and 7 carry one 10 ms declick window each (~1.3 % of the block) where the fold-down does not cancel — the retrigger ramping from the stale gains of the note before (`player.zig:2679`), not the surround law. | corr +1.000 |
| play-backward.it | 23,558 | **S9E / S9F PLAY BACKWARD (s147, T7).** The sample's DIRECTION. Neither command is in ITTECH.TXT or `IT.TXT` — they are ModPlug's S9x extensions — and DUET ignored both for 147 sessions, while **7 of the 30 leads in `local/_leads/` still scoring under 0.90 carry `S9F` against 0 of the 41 that came back OK**, and `tests/corpus/` had no file with any `S9x` past `S91`. They are in under the s147 law: BOTH reference players run them (openmpt reverses the sample, measured with ramp probes; schism's `player/effects.c` does the same with its ping-pong direction flag) and real modules lean on them. **THE SIGNAL IS THE SAMPLE'S ENVELOPE, not its waveform**: three equal 1200-frame bursts at falling levels (110 / 48 / 14, a 17 dB range) with 200-frame gaps, so forward reads LOUD-MID-QUIET and reversed reads QUIET-MID-LOUD. A ramp would have been blind — reversing a sawtooth leaves its RMS envelope flat. Eight 8-row blocks: (0) plain note, forward, the control; (1) note + `S9F`, the whole sample backwards — the SEEK TO THE END; (2) note, then `S9F` two rows on, which turns it round WHERE IT STANDS and then runs off the start, and a sample with no loop STOPS there; (3) note + `S9E`, a no-op on a voice already going forward; (4) note + `S9F` then `S9E` two rows on, the turn back; (5) a FORWARD LOOP + `S9F` — the seek lands on the LOOP'S END, not the sample's, and the wrap runs loop-start back to loop-end; (6) a PING-PONG loop + `S9F`, which starts backward and then bounces as usual; (7) a SUSTAIN loop + `S9F` with `===` at row 59 — releasing the sustain loop CLEARS the direction, so the note comes out forward (a key-off with no sustain loop does not, which is the one asymmetry here); and (8) a SUSTAIN PING-PONG loop + `S9F` with `===` at row 67, the fourth loop kind, which bounces inside the sustain window until the release. **Measured at authoring: with the commands +1.000 at lag 0, without them +0.375 at lag 250 ms** (quarters +0.329 +0.037 +0.435 +0.737) — blocks 0 and 3 are the only two an S9x-blind engine gets right. It is also the corpus's FIRST file with a ping-pong loop or a sustain loop of either kind: `mkit.py` could not write those flags until this session, so `activeLoop`'s sustain and ping-pong branches had never been exercised by a corpus render at all. 72 rows, not 64. | corr +1.000 |
| panbrello.it | 10,161 | **Yxy PANBRELLO + S5x (s147, XXV.f).** The pan's own vibrato, and it is **native IT**, not a ModPlug extension: `IT.TXT` names it (*"Panbrello with speed x, depth y"*, and Jeffrey Lim's note that he coined the word *"late one night after a friend suggested that there should be a random pan position command"*) and `ITTECH.TXT` gives the two implementation facts — *"This uses a table 4 times larger (hence 4 times slower) than vibrato or tremelo"* and *"If the waveform is set to random, then the 'speed' part of the command is interpreted as a delay"*. DUET ran neither `Yxy` nor `S5x` for 147 sessions, while **11 of m64's hundred talk songs and 9 of the 71 leads** use it and `tests/corpus/` had not one file that asked. Everything between ITTECH's two sentences was MEASURED on openmpt 0.8.9 with the DC probe (`internal_docs/BATTERY.md` § THE DC PROBE). **THIS ROW IS A `pan` ROW, AND THAT IS THE POINT**: measured at authoring, the mono-downmix correlation of this very file is **+0.999 WITH the feature and +0.999 WITHOUT it** — summing L+R is very nearly invariant to where a signal is panned, so a `corr` row would have passed whether or not the code ran. It is judged by `tools/wav_lr.py` over **seven sections, one per block**, and the pin is the SIDE SIGNATURE: **ours and openmpt `R L = R R = =`, an engine with no panbrello `= = = = = L =`**. Each block lives on its own channel so its position starts at zero: (0) ch1 sine `Y1F`, the whole positive half — RIGHT; (1) ch2 **THE HOLD**, three rows of `YFF` park the pan at 35/256 and the effect column then goes empty for twenty-seven rows — LEFT, and an engine that drops the offset with the command plays it dead centre; (2) ch3 the same park **cleared by `X80`** — CENTRE; (3) ch4 the **UNIPOLAR SQUARE**, 64 then 0 and never −64, which averages +64 of pan over two cycles — RIGHT where a bipolar square reads centre; (4) ch5 the **RAMP DOWN**, one slow fall from hard right to the middle — RIGHT; (5) ch6 **THE BASE**, `X00` hard left plus a +120 swing — CENTRE, the one block that reads the other way round, because `Yxy` rides the pan the channel already has; (6) ch7 **RANDOM** (`S53`, depth 8) — CENTRE, and STOCHASTIC in both engines (ours draws from the channel LCG, openmpt from its own), so only its `=` is claimed and its numbers are never pinned. **Speed 4, not the corpus's usual 6**: a block has to be a whole number of rows AND of the waveform's half-cycles, and 128 ticks is 32 rows only at speed 4. Seven patterns of 32 rows. | pan `R L = R R = =` |
| dpan-restore.it | 25,542 | **THE DEFAULT PAN IS THE NOTE'S, NOT THE CHANNEL'S (s147, XXV.i).** ITTECH's sample header gives `DfP` as *"Default Pan. Bits 0->6 = Pan value, Bit 7 ON to USE (opposite of inst)"* and says **nothing about how long it lasts**. DUET read it as an assignment and wrote it into the channel, so ONE default-panned note took that channel's pan — and its SURROUND flag — for the rest of the song. **Measured on openmpt** (the XXV.i DC probe, `internal_docs/BATTERY.md` § THE DEFAULT PAN BORROWS): the default pan lasts for THAT NOTE, the channel's own pan is parked, and the next NEW NOTE gets it back — pan AND surround. schism carries the same rule under the quirk it names `IT_DO_NOT_OVERRIDE_CHANNEL_PAN`. Found on `techno/majestic.it`, which is stamped `cwtv 0214 / cmwt 0214` — **genuine Impulse Tracker 2.14, so the oracle cannot be playing a different law** (CORRECTIONS F45/F53) — and whose two doubled surround lead channels lost the flag at 1:08 to a centred default-pan sample and never got it back: its worst 30 s window was **+0.577 at 2:30 with 5 of 9 windows under 0.90**. **SAMPLE MODE on purpose** — this directory is otherwise all instrument mode, and the file that found it is not. Eight 8-row blocks, and BOTH judges are needed because the defect has a mono face and a stereo face: (0) ch1 plain — SURROUND, mono SILENT; (1) ch1 a centred `DfP` — LOUD; (2) ch1 plain — **SURROUND BACK**, SILENT; (3) ch1 a hard-right `DfP` — LOUD, side R; (4) ch1 plain — **SURROUND BACK** after a non-centre pan, SILENT; (5) ch2 `X00` the row before, plain — side L; (6) ch2 a hard-right `DfP` — side R; (7) ch2 plain — **THE Xxx PAN BACK**, side L. An engine that latches plays blocks 2 and 4 LOUD and block 7 on the right. **Measured at authoring: with the restore +1.000, without it +0.594** (quarters +1.000 +0.279 +0.315 +1.000), side signature **`= = = R = L R L`** against a latching engine's `= = = R R L R R`. The pan command sits one row AHEAD of its note, as `surround.it`'s does. | corr +1.000 · pan `= = = R = L R L` |
| order-oor.it | 9,285 | **THE ORDER LIST'S OUT-OF-RANGE ENTRY (s152, XXV C5a).** ITTECH's whole paragraph on the order list is four lines — *"This is the order in which the patterns are played. Valid values are from 0->199. 255 = '---', End of song marker. 254 = '+++', Skip to next order"* — and `IT.TXT`'s § 2.3 adds only that `---` ends and `+++` *"is simply a marker which is skipped (for ST3 support)"*. **Neither says what an entry that is valid by that sentence and still names a pattern THE FILE DOES NOT HAVE does**, and real modules are full of them: eight of the 178 on s151's standing board reach one, and all eight were LEN rows — the severest thing a board can say (XXVI.b: not *slightly wrong* but **not playing the file**). `local/techno/green azid.it` ends `... 048 049 049 194 149 194 149 ---` against PatNum 49 and ran **+30.65 s** long, which is its six unreachable entries at 64 rows each to within 0.07 s. **Measured on openmpt** — `--info` and a render agreeing, over seven DETECTED tracker stamps (IT 2.00, 2.03, 2.05, 2.11, 2.14, 2.14p1-2, OpenMPT compat, plus Unknown) and over the 200..253 band ITTECH excludes as well as the ordinary one — **such an entry is SKIPPED, exactly like `+++`**, and the law does not branch on the stamp; it is the first rule in this pass measured across the stamp axis and found NOT to. **THE SLOT LAW is why it survived to s151**: every one of the 256 pattern slots exists (M27), so the transport's guard asked `>= patterns.len` and could never fire, and every out-of-range entry played as an empty 64-row pattern. **THE FILE CARRIES BOTH CLAUSES**, because the second is what makes the first hard: four patterns are declared and **the fourth is declared and EMPTY**, which openmpt plays as its full 64 rows (measured both ways — stored empty, and with its parapointer zeroed). So an entry past the count costs NOTHING while a declared empty one costs 7.68 s, and an engine that cannot tell them apart is wrong twice — which is not hypothetical: `local/trance/deep in space.it` declares 90 patterns whose 90th is empty and an order names it, so a fix that counted CONTENT would have broken a module that plays correctly today. Orders `0 · 5 · 1 · 3 · 200 · 2` over patterns of 32/32/32/64 rows: 3.84 s of ladder, a skip, 3.84 s, 7.68 s of declared silence, a skip, 3.84 s = **19.2 s**, against 34.56 s if the two skips cost a pattern each. The gaps sit in the MIDDLE of the list on purpose, so everything after the first one is displaced in time and the correlation COLLAPSES instead of merely truncating, and the last row of every ladder is a `^^^` so the declared-empty pattern is digital silence. **Measured at authoring: skipping +1.000 at lag 0 (19.2 s vs 19.2 s), playing them +0.108 at lag 950 ms (34.6 s vs 19.2 s).** | corr +1.000 |
| mono-flag.it · mono-flag-stereo.it | 17,351 each | **THE MONO-FLAGGED SONG'S PAN (s153, XXV C7).** A PAIR that differs in exactly ONE BYTE — the header's Flags at 0x2C, bit 0 — and in nothing else. `ITTECH.TXT`:49 gives the bit and stops: *"Flags: Bit 0: On = Stereo, Off = Mono"*. **`IT.TXT` says what it DOES**, on the SONG VARIABLES screen that every other Flags bit comes off (Old Effects is bit 4, Control is bit 2, Pitch Slides is bit 3, and Playback is the only candidate left for bit 0): *"Playback - Mono: When you select mono playback, all stereo commands are essentially ignored. If you are using a SBPro, selecting Mono provides a higher quality output than selecting Stereo and using a central pan"* — and two entries above it, of the separation, *"This value has no significance unless stereo playback is selected"*. That second sentence is what settles the reading: the flag is a per-song MIXING choice on a stereo-capable machine, not a sound card's capability, because the manual compares it to *using a central pan* on an SBPro, which is a stereo card. schismtracker carries it under a flag it names *"secret code for mono"* and branches on it FIRST, ahead of its own surround branch. **openmpt implements none of it** — measured over ELEVEN tracker stamps (`mkit`'s own Unknown, IT 1.01, 2.00, 2.03, 2.05, 2.11, 2.14 with the 0x3C hash, 2.14p1-2, ModPlug 1.09-1.16, an OpenMPT compatibility export, and an undetected 0214/0214), its render of `mono-flag.it` BYTE-IDENTICAL to its render of the twin. It ignores the header's SEPARATION too, at 0, 64 and 128 alike, where DUET honours it. **So the oracle cannot judge the mono file and the twin is what it judges.** Eight blocks, one road to a pan each, one channel each so nothing carries in: header pan 0, header pan 64, header pan 100 (SURROUND), `X00`, `S8F`, the sample's `DfP`, `Y8F` over an `S52` square, and a centred control. Speed 6, 16 rows a block = 96 ticks, exactly three cycles of the panbrello square at speed 8, so block 6 averages the square's own offset and not a phase accident. **Measured at authoring:** the twin `corr +1.000` and side signature `L R = L R L R =` cell for cell with openmpt; the mono file `= = = = = = = =` (**before s153: `= = = = = = R =`** — the pan POSITION was forced to centre and panbrello was added to it two lines later) and `corr +0.510` against openmpt, the whole of which is block 2, where openmpt cancels a surround voice in the mono sum and IT plays it at full in both channels because a mono mix has no other side to invert it into (**before s153: +1.000**, DUET cancelling it too). | the twin corr +1.000 + pan; the mono panruled + corr +0.510 |

## patloop/ (8 files, ~70 KB) — the transport laws (I.3d+)

Authored by `mkit.py patloop-corpus` (session 31). One pattern-loop LAW
per file; **every position stream was traced against libopenmpt**
(a 30-line tracer over `openmpt_module_read` + `get_current_order/row`)
before the correlation was pinned, so the rows below are openmpt's own
walk, not our reading of the docs. The flow cells sit on channels 0–1 —
their LEFT/RIGHT arrangement IS the semantics — and channel 2 plays a
note EVERY ROW down a per-row volume ladder, so the row walk itself is
the RMS envelope. (The first draft held one sustained note; a flat
envelope gives Pearson nothing to grip, and the score was meaningless
at either verdict.)

The three laws, named by the openmpt play-behaviour flags:
**state carry** — `patloop_row`/`patloop_count` are never reset by
pattern transitions, breaks, or jumps (kITPatternLoopBreak; only
restart/seek clears); **row arbitration** — an SBx loop jump cancels a
Bxx to its LEFT, a surviving Bxx (right of the SBx) beats the loop, a
Cxx alone loses to a loop jump and is discarded, an expired loop
cancels nothing (kITPatternLoopWithJumps); **termination** — a render
ends when an (order, row, loop-count-vector) triple repeats, and
list-end/`---` wrap to order 0 first (openmpt RowVisitor; that wrap is
what lets carried counts play their extra passes). **s154 added the
seventh file to that third law**: a triple is only as good as the KEY
that records it, and two hashes without avalanche made two triples one.

| File | Rows played | The law it pins |
|---|---|---|
| patloop-armcarry.it | 20 (2.40 s) | SB4 beside a B01 RIGHT of it: the jump wins the row, but the count ARMS anyway, survives pat1's `B00` restart, and decrements once per pass — five distinct states before (0,0) repeats. Pre-I.3d+ we played 0.43 s of it. |
| patloop-listend.it | 20 (2.40 s) | The same carry, but (0,0) is reached by walking off the ORDER LIST — the wrap is part of the law, not a special case. |
| patloop-plain.it | 12 (1.44 s) | Control: SB0/SB4 with no jumps plays the body x+1 = 5 times. This one was always right. |
| patloop-carrytarget.it | 19 (2.28 s) | The expiry bump (kITPatternLoopTargetReset) becomes pat1's target: its SB1 has NO SB0 and jumps FORWARD to carried row 4, skipping its own row 3. The wrap dies at (0,2), whose count=1 state was recorded mid-loop in pass one. |
| patloop-breakinflight.it | 30 (3.60 s) | A Cxx fires while a FOREIGN channel's count is in flight — only a loop jump on the same row suppresses a break. schismtracker suppresses here (any in-flight count); the oracle says fire, and the oracle wins. |
| patloop-pastend.it | 22 (2.64 s) | LoopStartAfterPatternEnd: pat1's SB1 inherits target 8 ≥ its 4 rows, so the loop falls through to the NEXT ORDER, row 0. |
| patloop-fullcount.it | 208 (24.96 s) | **THE LOOP THAT MUST RUN ITS WHOLE COUNT** (s154, XXV C5b). Rows 24–47 of a 48-row pattern play SEVEN times (`SB0` on 24, `SB6` on 47), then an eighth order follows. Not a transport law but the END ORACLE's: an arrival is (order, row, the in-flight counts) and the map that records them is a hash SET, so two arrivals sharing a key are ONE arrival and the second ends the song. Both hashes absorbed a whole word per FNV step — one multiply of diffusion — with `pos` and the count entering through the SAME multiplier, so a row walking UP cancelled against a count walking DOWN: **3.9 % of the (row, count) lattice collided**, and four real modules ended up to 46.70 s early. This file collided on pass four and ended at **14.59 s**, 42 % short, its last order never reached. **THE ASSERTION IS THE LENGTH** and it has to be — the RMS correlation reads +0.992 on that broken render against +0.998 on a right one, which is why `it-ab.sh` grew a `dur` judge for this row. |
| patloop-rowdelay.it | 15 (2.82 s) | **THE ROW THAT STANDS LONGER (0.15.0).** `SEx` plays a row x+1 times, `S6x` adds x ticks to each time round: `SE2`; `SE1` beside `SE3` (the first one counts, they do not add up); `S62` beside `S63` (these do); `SE1` beside `S62`; a `C02` on an `SE1` row, taken after its second time round; and an `SE1` row inside a loop. No other file of ours has a delayed row, and `peekNextPosition` (`src/player/player.zig`) has to say where each of them leads; until 0.15.0 only OpenMPT's `PatternDelays.it` and `PatternDelay-NoteDelay.it` asked. Row for row and to the millisecond libopenmpt's walk. `SBx` ON a delayed row is left out: both players count it once per time round and end the song there. |

## sends.it + sends.zon — the grid's own SEND FX (M33)

Authored by `mkit.py send-demo` (session 66). **One song, two channels
holding the SAME steady tone**, so the pair is its own control: channel
1 is dry, channel 2 opens `b64` (SEND B -> REVERB, 100) at row 0 and
shuts it with `b00` at row $20. `sends.zon` is the other half — it arms
the REVERB and dials NOTHING from the console, so every drop of wet in
a render came from the grid.

**The A/B is the file against itself.** Render `sends.zon`, then the
same file with `.on = false`, and subtract: the difference IS the wet.

```
 t  dry   wet(on-off)        row $20 lands at 3.84 s
 0  3200     4253            the send is open ...
 3  3201     4013
 4  3199     2414            ... and the grid shut it: the tail rings out
 6  3199      192
```

**It is also the compat pin.** The two send cells hold effect byte
`$1B` — one of the three past `Z` that MEASUREMENT (not the spec) says
OpenMPT ignores. Render this file and a copy with the cells removed
through `openmpt123 --render --no-float --dither 0` and the two WAVs
are **byte-identical**: our command is invisible over there. The same
test on `$1D` is why that byte is not ours — OpenMPT silences the
channel at parameter `$64`.

## dust/ — DUST, the DUET-native SID synth (XIII.a, XIII.b, XIII.b+, XIII.c, XIII.d, XIII.d+)

`dust-demo.it` + `dust-demo.zon`, authored session 82. **The smallest
file that makes a DUST slot sound**, and the first corpus member whose
notes are played by nothing else in the tracker: the `.it` holds four
notes and a release on channel 49 — SYN1's fixed home, `DUST_BASE + 0`
— and every other column is empty, so the render is DUST's alone. The
`.zon` arms slot 1 at patch D01, which is a blank patch, which is THE
DEFAULT PATCH: three sawtooth voices nine cents apart on one reSID.

```
 t     midi   what
 0.00   48    C-4, the arpeggio's root
 0.96   52    E-4
 1.92   55    G-4
 2.88   60    C-5 — then `===` releases it through the chip's ADSR
```

`dust-tables.zon` (XIII.b, session 83) plays **the same `.it`** — the
same four notes, byte for byte — through a patch whose four tables each
run on their own clock: the WAVE table at 50 Hz (pulse/saw/pulse/
triangle, the PAL frame rate a real player would be locked to), the
PITCH table at 25 Hz (0/+3/+7 semitones — an arpeggio at HALF the wave
table's speed, which is the thing no raster-locked driver can do), a
PULSE sweep at 200 Hz (set, then `+$18` every step, looping on the
delta) and a FILTER table at 8 Hz that moves only the cutoff and leaves
resonance, mode and routing HOLDING. **The pair is the letter's own A/B**:
same notes, same instrument slot, and the only difference in the render
is the engine. `--render --seconds 5` gives 3.93 s peak 0.536 against
dust-demo's 0.373, and a `--resave` of it renders byte-identically.

`dust-strips.it` + `dust-strips.zon` (XIII.b+, session 84) are the
first corpus member with **TWO armed slots**, which is the moment the
console's SYN strips exist for — with one synth there is nothing to
balance. The `.it` (`python3 tools/mkit.py dust-strips`) puts SYN1's
low line on the beat (channel 49) and SYN2's answer an octave up
between the beats (channel 50), so the two never share a row and which
strip is which is audible before a knob moves. The `.zon` is the MIX,
and every number in it is a `.mixer` fact: SYN1 at −3 dB with a low
shelf, placed L70; SYN2 at 0 dB with a high shelf, placed R70 and
pouring 30 into the delay. `--render --seconds 5` gives 3.93 s peak
0.738; the first 0.40 s (SYN1 alone) reads **4298/1032** L/R and from
0.50 s (SYN2 answering) it swings to **2220/3042** — which is the pan
made measurable rather than asserted. `--stems` writes ten wavs whose
sum is the mix within **1 LSB**, SYN1 peaking 0.296 and SYN2 0.735.

`dust-mod.zon` (XIII.c, session 85) plays **the same `.it` again** — a
third reading of dust-demo's four notes, this time through a patch with
**no table at all**, so everything that moves in it is MODULATION. It is
§4.3's own headline case made into a file: *a disabled table plus an LFO
is classic PWM*. Dialed: LFO A, a 3 Hz triangle into `pw_all` at +1600
(the pulse width breathing around the patch's own $800, on a patch whose
pulse table is empty); LFO B, a 5.5 Hz sine into `detune_all` at +25
cents with a 400 ms FADE (a vibrato that arrives after the attack, which
no C64 player table holds); and ENV A, a DAHDSR — 250 ms attack, 700 ms
decay, 20 % sustain, exp — into `cutoff` at +1400, a filter sweep from an
envelope that is *not* the chip's ADSR (the SID has one per voice and it
is spent on the note). `--render --seconds 5` gives 3.93 s peak 0.523
against dust-demo's 0.373, and a `--resave` of it renders byte-identically.
Open it on the INSTRUMENTS page's MOD face with the transport running and
the RESOLUTION panel reads the whole of §4.3 back at you, live:

```
RESOLUTION V  BASE  HELD  MOD   FINAL  FROM
 PW       1-3 800   800   +640  E40    lfo_a
 CUTOFF   -   12C   12C   +33D  469    env_a
 PITCH ct 1-3 0     0     +18   18     lfo_b
```

Rendered: `--render out.wav --seconds 5 tests/corpus/dust/dust-demo.zon`
= 3.93 s, peak 0.373. The pitches above are what an autocorrelation of
that render reads, and they are the whole oracle DUST can have: it has
no external reference implementation, so **we are our own** (the
determinism law — a render is a pure function of the file, and the
golden pins come with XIII.f).

**Park the slot and this file goes silent** — that is the born-unarmed
law made audible, and the reason the `.zon` is a separate half.

`dust-topos.it` + `dust-topos.zon` (XIII.d, session 86) are the first
corpus member with **THREE armed slots**, one TOPOLOGY each, so the
whole letter is audible in one listen. The `.it`
(`python3 tools/mkit.py dust-topos`) plays four chord ROOTS on SYN1
(channel 49), two long held notes on SYN2 (channel 50) and a bass on
every other row on SYN3 (channel 51) — 190 ms apart, so each bass note
starts while the last one is still ringing. The `.zon` gives each slot
the topology that reads it:

- **D01 STRUM CHORD** — `voice_mode = .chord` with intervals
  `{0, +4, +7}` and `strum_ms = 45`, so a single root becomes a triad
  whose three gates rise 45 ms apart and the chord ROLLS. (Intervals in
  TIME are a PITCH TABLE, which is why there is no `sequential` mode:
  amendment A23.) Measurable: with a flat ADSR and a 150 ms strum the
  render's RMS climbs in three steps — one voice 0.055, two 0.092,
  three 0.120.
- **D02 GRAIN CLOUD** — `gate_source = .grain` at 64 Hz through a
  window of the chip's own making (`grain_adsr = 0000`: 2 ms up, 6 ms
  down to nothing). All three voices fire TOGETHER (m64's ruling, s86);
  what differs is what they HOLD — three pulse widths, three detunes.
  The render's 2 ms-window RMS reads a clean 64 Hz train (peaks every
  ~16 ms, 0.113 to 0.007 between them). Its note-off writes the note's
  own release BEFORE dropping the gate (§4.4), so the tail is the
  patch's and not the window's.
- **D03 HR BASS** — `hard_restart = .full`, 12 ms. THE RESTART IS
  SPENT BEFORE THE NOTE: the player peeks the coming row and hands the
  slot its window, so the tail of the previous note is driven to zero
  and the attack lands ON the row boundary. The A/B against the same
  file with `.off` is the clearest picture the letter has — 2 ms RMS
  windows around the note at 0.240 s:

```
  off   ... 0.05 0.01 0.03 0.04 0.06 0.08 0.10 0.11 0.12 0.12 | 0.20 0.16 ...
  full  ... 0.05 0.01 0.03 0.04 0.03 0.02 0.01 0.00 0.00      | 0.18 0.33 ...
                                                        note ^
```

**THE FILE IS THE A/B**: every topology field in it is additive, so a
pre-XIII.d build loads the same file, ignores all of them and renders it
flat — the way `dust-tables` was the scan engine's A/B and `dust-mod`
the resolver's. `--render --seconds 7` gives peak 0.642 (the pre-XIII.d
binary: 0.654, and a different sound from sample 0). One caveat worth
knowing: that trick works because unknown ZON *fields* are ignored,
while an unknown *enum literal* is a hard parse error — which is why
this file's LFO goes to `cutoff` and not to the new `grain_rate`.

`dust-wobble.zon` + `dust-cloud.zon` (XIII.d+, session 86) are the
grain engine's own A/B, on the same held notes (`dust-topos.it`, SYN2).
Both put a 6-step WAVE table at 12 Hz and read it at phases 0/2/4 under
the grain gate — the engine takes bit 0 and nothing else, so every table
keeps scanning and each voice holds a different waveform at each window.
The difference is the CLOUD:

- **`dust-wobble`** — spread 0, 50 Hz: all three windows on one edge, so
  one ~8 ms burst per 20 ms. A chopper with a moving timbre. **41 of 60**
  2 ms RMS windows over 0.30-0.42 s are near-silent.
- **`dust-cloud`** — spread 33 at 45 Hz, so a grain starts every 7.4 ms
  and the 26 ms window makes them OVERLAP; plus the SCATTER: two
  sample-and-hold LFOs retriggered **on grain** (`detune_all` ±90 c so
  every grain has its own pitch, `scan_jmp_wav` ±5 so every grain reads
  a different step of the table) and a slow triangle on `grain_spread`
  so the density itself breathes. **6 of 60** near-silent.

Peaks: 0.479 (wobble) and 0.429 (cloud) at `--seconds 6`.

`dust-dialect.it` + `dust-dialect.zon` (XIII.e, session 87) are **the
SYN COLUMN's own demo** — everything the pattern can say to a patch, on
three armed slots, one half of the letter each
(`python3 tools/mkit.py dust-dialect`):

- **SYN1 — VELOCITY.** One note four times with `64 / 40 / 20 / 8` in
  the vol column, into a patch that leaves the VELOCITY BINDING exactly
  as a fresh patch carries it (the patch's own level, −64..0). Full
  velocity is arithmetically INERT, so the first note renders as though
  the binding were not there, and the four step down. **Rows 25-28 are
  the SWELL** — vol cells with NO note, walking the level back up under
  the last one — which is the gesture that decided XIII.e+: driving
  `$D418`'s four-bit nibble it was four hard DAC steps you could hear
  as clicks (m64, s88), and driving the patch's own ramped `amp` it is
  a crescendo that writes not one register.
- **SYN2 — THE MACROS.** Two bindings with ranges of their own (M01
  walks the cutoff 0..1600, M02 the pulse width −1600..1750 through an
  `exp` curve), and the pattern only says how far between them it is:
  `SF0` picks M01 and a column of `Zxx` sweeps it under ONE held note,
  then `SF1` switches to M02 and sweeps that. Not one route is dialed —
  a macro IS a route the pattern turns.
- **SYN3 — THE FOUR GESTURES A ROUTE CANNOT MAKE.** `G20` glides C-3 →
  G-3 without retriggering (measured: 65.3 → 96.0 Hz across rows 4-7,
  arriving and stopping), `F28` slides up over four rows and `E28`
  walks back down, and `SD3` lands the last note three ticks off its
  own row — with the hard restart's window following it there.

**The file is the A/B**: a build from before XIII.e loads the same
`.it`, takes the notes and the ins column and ignores the vol and fx
columns entirely, so it renders FLAT. Peak 0.568 at `--seconds 6`
(3.93 s of song); the three stems are 0.401 / 0.460 / 0.581.

`dust-ampenv.it` + `dust-ampenv.zon` (XIII.e++, session 89) are **THE
AMP ENVELOPE's own demo** — the three things `SRC env` can say that
nothing before §8j could, one armed slot each
(`python3 tools/mkit.py dust-ampenv`; 40 rows so the last tail fits
inside the song):

- **SYN1 — THE SOFTWARE RELEASE.** Three pad notes, each cut with `===`
  into a gap, on a patch whose own chip pair carries **release 0**
  (`$08C0`) while ENV A owns the level with a 900 ms release. The gate
  is HELD past every note-off (A36) and the tail sings where nothing
  plays.
- **SYN2 — RETRIG KEEP.** A fast four-note line with no note-offs into
  a 150 ms attack: each retrigger attacks from where the envelope
  stands, so the line melts together, and not one chip gate cycles
  under it.
- **SYN3 — RETRIG ZERO.** The same line one patch over: every note
  snaps to silence first, a clean articulation each — and neither
  setting can click, because the chip is a constant-amplitude
  oscillator throughout.

**The file is the A/B, measured**: a pre-XIII.e++ build loads this same
`.zon` (`ignore_unknown_fields`), drops the three `amp_src`/`amp_trig`
lines, and renders the chip's own ADSR. At `--seconds 6` (4.86 s of
song): peak 0.407 vs the old build's 0.527; the final gap (3.70–4.40 s,
after the last `===`) reads **RMS 1037 vs 18** — the release vs dead
silence; and the 40 ms after each lead retrigger reads **3148 (keep) vs
718 (zero)** on this build where the old one renders both lines at
**exactly 3463** — the checkbox is invisible to it, which is the pin.

`dust-fm.zon` (XXX, session 173) is **DUST's FM, one patch per
algorithm** on `dust-topos.it`: D01 BEND METAL, D02 SID LAST and D03
DIGITAL play in the song's three SYN columns; D04 SID FIRST, D05 SID
MIDDLE and D06 FEEDBACK are there to jam on. Every patch is `.engine =
2` with an `.fm` block (`.version = 13`). **The file is the A/B,
measured**: the same project with every `.fm.on` false renders 4.9 dB
apart (mean |dB| over third-octave bands, 7 s, 1 s windows). NOT pinned
in `tools/dust-ab.sh` yet — DUST's FM is still moving; it joins the pins
when FM freezes, the way the nine did.

`dust-fm-macro.it` + `dust-fm-macro.zon` (XXX.2c, session 174) are **FM
moved from the grid** (`python3 tools/mkit.py dust-fm-macro`): m64's own
DIGITAL bass — the first patch he dialed on the FM face, *"this sounds
INSANE!!"* — on SYN1, a bass line played twice. Rows 0-31: M01 DEPTH is
bound to `fm_link_1` (OP2>OP1) over −750..0 and each note's `Zxx` climbs
`Z00`..`Z7F`, index 0 -> the dialed 7.50. Row 33 `SF1`, then M02 ROLL,
`fm_ratio_2` over 0..+500, walks OP2 from 1.001 to 1.501. `.version =
14` (the FM destinations are new vocabulary). **The A/B, measured**
(the same notes with both bindings unbound; per note, third-octave
bands, 0.4 s held): the depth half 3.5–7.9 dB apart, the roll half
3.3–5.8 dB, and the two notes that ARE the dialed patch — `Z7F`, and
the roll's first at 1.001 — 0.0 dB, which is the offset landing
exactly. The first cut aimed DEPTH at OP3>SID and measured 0.4–2.5 dB:
OP1's saw at index 7.5 masks it, so the demo moved to the link that
shapes this bass. NOT pinned (FM is still moving).

`dust-fm-sidin.it` + `dust-fm-sidin.zon` (XXX Phase 3, session 174) are
**FM onto the chip's own registers** — the FM face's SID IN row, one
target per SYN column, one after the other (`python3 tools/mkit.py
dust-fm-sidin`): D01 PW FM (pulse voices, OP1 at ratio 0.500 swinging the
width by 1500), D02 CUT FM (a resonant low-pass on saws, OP1 at the note
swinging the cutoff by 500), D03 SYNC (saws at CARRIER 2.50 hard-synced to
OP1 at the note). `.version = 15`. **Measured** against the same patches
with the targets unset: PW 7.7–9.4 dB, CUT 3.4–12.0 dB, SYNC 7.5–8.3 dB a
note. PW's first cut had OP1 AT the note and measured 0.1–0.9 dB: a sine
at the pulse's own rate, starting with it, crosses zero where the pulse
already switches, so every cycle stays a square. NOT pinned.

`dust-fm-sweep.it` + `dust-fm-sweep.zon` (XXX Phase 3+, session 174) are
**the CARRIER and a SID IN depth turned by the pattern** (`python3
tools/mkit.py dust-fm-sweep`): D01 SYNC SWEEP — saws hard-synced to OP1 at
the note, M01 bound to `fm_carrier` 0..+600, `Z00..Z7F` two rows a step
walking CARRIER 1.00 -> 7.00 under a held C-2 and back under G-1, the
classic sync sweep; D02 PW DEPTH — pulse voices, OP1 at half the note into
the width, M01 bound to `fm_pw_amt` 0..+3000. `.version = 16`.
**Measured** against the same file with both bindings unbound, per 4-row
window: SYNC 4.0–10.8 dB (the first window, mostly the dialed 1.00, 2.5),
PW depth 5.8–9.8 dB. NOT pinned.

### The golden pins (XIII.f, session 90) — these nine files are FROZEN

Every `.zon` above is a **pinned artifact** now, not just a demo:
`sh tools/dust-ab.sh` renders each at the seconds its paragraph names
and checks the wav's sha256 **and** the byte-exact `--dust-trace`
stream against `tests/golden/dust/` (PINS + gzipped traces; blessed
s90 from the s89 binary's own bytes — the letter that froze them moved
no sample, which the bless proved). **The bar: 9/9 renders, 9/9
traces.** DUST has no external reference implementation, so this
battery IS the oracle — a moved pin is a regression unless the session
ruled the change, and a ruled change re-blesses EXPLICITLY
(`bless` prints the diff it is blessing away; quote it in a note here
or in `internal_docs/DESIGN-DUST.md`, and if an existing v1 patch now SOUNDS
different, that is the engine-version conversation: v2 + explicit
migration, never a quiet new truth). The trace's attribution makes a
miss auditable at a glance: the diff names the register, the sample
and the SOURCE (`wave_tab`, `mod_route`, `grain`, ...) that moved.

**Re-blessed session 135 — THE CHIP CLOCK SLACK.** Three wav pins moved
(`dust-topos`, `dust-wobble`, `dust-dialect`: diff/signal RMS 0.0016 /
0.0013 / 0.0016, correlation 1.00000, at most 84 LSB, the first diff at
the second table step — `tools/wav_diff.py` against the previous
binary), all nine traces byte-identical, six wavs untouched. What moved
is UNDER every reSID in the tree, not in DUST: `Sid.render` used to
hand reSID a budget it exhausted at the first two calls after a reset,
clocking the chip 8 and then 16 cycles past the sample instant, so the
register writes at those two boundaries landed late (a late frequency
write is a permanent oscillator phase). The chip stands on the sample
instant now, every call, every buffer size. The register stream — what
the engine byte versions — did not move a byte, so this is NOT
ENGINE_DUST_V2 (`internal_docs/DESIGN-DUST.md` § 9 A43): a v1 patch means
exactly what it meant; the chip under it got exact.

## dusk/ — DUSK, the wavetable synth (block XIV)

**THE GOLDEN PINS (XIV.g, session 100):** every `.zon` below is
pinned by `tools/dusk-ab.sh` against `tests/golden/dusk/` — wav
sha256 + a byte-exact `--dusk-trace` golden (the note engine's
decision stream, source-attributed), rendered at the song's own
natural end (no `--seconds`). **The bar: 9/9 renders + 9/9 traces**;
run it after touching `dusk.zig`/`duskrack.zig`, and after any IT
engine change (the s171 re-bless below says why). A moved pin is a
regression or an EXPLICIT `bless` + a note here quoting the diff
(+ the engine-version conversation if a v1 K## now sounds
different). Blessed s100 from bytes the census proved identical to
the s99 binary's own.

`dusk-first.it` + `dusk-first.zon` (XIV.a, session 93) are **THE SLOT +
THE VOICE's own demo** — two slots on the BUILT-IN morph table, so the
letter is audible with an empty sample bank (`python3 tools/mkit.py
dusk-first` writes the `.it`):

- **DUSK1 — THE POOL.** A walking line on K01 (AFTERGLOW: morph 0 =
  the saw end of the built-in table, ADSR `00F6`): every ~204 ms
  release tail SINGS UNDER the next note — the note-instance pool is
  the audible fact — then a `===` lets one ring into a gap and a `^^^`
  proves the cut beats a tail.
- **DUSK2 — THE KNOBS.** Two long pad notes on K02 (`HALF LIGHT`, the
  `.zon`'s own patch: morph 65% — into the pulse→sine half of the
  table — ADSR `A9C6`, a 500 ms swell whose 204 ms tail completes
  inside the render, LEVEL 48). Every letter-a knob on the wire at
  once.

**The A/B is the VERSION GATE** (A40, and this is the first corpus
file to lean on it): the `.zon` is `.version = 4`, so a pre-XIV build
REFUSES it whole — `written by a newer DUET (file v4, this build
reads v3)` — instead of silently stripping the synth. Measured on
this build: **peak 0.559** over 3.93 s, the row-25 gap carries the
released tail at RMS ~2276, and the last 0.15 s reads **RMS 0** — the
saw-solo law's second half, the note ENDS. `--dusk-test` renders the
default patch alone (built-in table, a morph sweep over the arpeggio):
**peak 0.345** (0.346 before XIV.b — mips shave what folded).
The formal golden pins landed with XIV.g (the section head above).

**XIV.b moved this file's RENDER BYTES on purpose** (s94): `alias:
clean` is the default, so the built-in table's high notes now read
band-limited mips. Same music — waveform correlation 0.9995 against
the s93 build, printed peak still 0.559 — with the fold-back gone.
The a-build's exact bytes remain reachable per patch via `alias = raw`.

`dusk-tables.it` + `dusk-tables.zon` (XIV.b, session 94) are **THE
MORPH TABLE + MIPS' own demo** — four slots, one new fact each
(`python3 tools/mkit.py dusk-tables` writes the `.it`):

- **DUSK1 — THE MORPH TABLE.** Two long pads on K01 (`TIDES`): an
  absolute 0/35/70/100 sweep at 2 rows/step, PINGPONG — and because
  the scanners run PER NOTE INSTANCE, the second pad restarts the
  sweep from the top while the first one's tail finishes its own
  (brightness arc measured: saw→sine→saw, min at the 100% turnaround).
- **DUSK2 — THE PITCH TABLE.** Quarter notes on K02 (`ARPWAVE`)
  through a 0/+3/+7 table at 25 Hz — the C64 arp idiom on a wavetable
  (cycle period measured: exactly 120 ms).
- **DUSK3 — GLIDE_TO.** A bass on K03 (`RISER`) whose one-step table
  is `glide_to +12` PARKED on itself (`loop_start 0`): every note is a
  500 ms portamento that LANDS (pitch-tracked: +0.0 cents at the
  octave — the continue-guard, not a Zeno restart; a re-applied glide
  to the target already in flight continues instead of restarting).
- **DUSK4 — ALIAS RAW.** A high line on K04 (`GRIT`, `alias = raw`):
  the unfiltered level-0 read folding on purpose — measured at 2× the
  HF energy of the same line under `clean`.

**The A/B is the VERSION GATE again**: `.version = 5`, so the s93
build refuses it — `written by a newer DUET (file v5, this build
reads v4)`. Measured: **peak 0.690** over 3.93 s, ending in true
RMS-0 silence.

`dusk-strips.it` + `dusk-strips.zon` (XIV.b+, session 95) are **THE
STRIPS' own demo** — dust-strips' shape one bank over, two armed DUSK
slots whose lines never share a row (`python3 tools/mkit.py
dusk-strips` writes the `.it`): DUSK1 low on the beat, BALANCED left
(−70) with its fader at −3 dB and a low shelf; DUSK2 (K02 `OFFBEAT`,
morph 65%) an octave up between the beats, balanced right (+70) and
sending 30 into the DELAY. Every number is a `.mixer` fact and the pot
is a **BALANCE, not a pan** (§8's strip-chain law): the far side turns
down, nothing boosts — measured thirds 4305/2760 L-leaning where
dust-strips' constant-power pan reads 4298/1032, and `--bare` renders
the same file EXACTLY centred (5179/5179). Peak **0.384** (bare
0.488), ends in true silence. The A/B is the version gate a third
time: `.version = 6`, refused by the s94 build in words.

`dusk-filter.it` + `dusk-filter.zon` (XIV.c, session 96; re-cut the
same session for B14 — the resonance byte, the regeneration zone and
the DRIVE) are **THE FILTER's own demo** — five slots, one filter
fact each (`python3 tools/mkit.py dusk-filter` writes the `.it`):
**K01 ACID** (bass, rows 0/4/..) runs a one-shot FILTER-TABLE cutoff
sweep, 8 steps rising 400→1548 at 2 steps/row, res $C8 (Q ~18) with
drive 96 leaning into the bite — and because the scanners run PER
NOTE INSTANCE, every note restarts its own sweep from the bottom.
**K02 VOWEL** (two long BP pads, res $A0) pingpongs its cutoff
slowly; the first pad's release tail keeps walking ITS OWN sweep
under the second — the overlap fact, filter edition. **K03 AIRLINE**
is the BASE-ONLY road: HP at register 1426 (~2.5 kHz) from the
VOICE-face knobs, no table — the fundamental measures dead while the
2.6 kHz harmonic rings through. **K04 HOLLOW** sums LP+HP at a mid
cutoff (the chip family's notch trick, one synth over). **K05
WHISTLE** is B14's own fact: res $FF — PAST the $F0 zero-damping
edge, the loop REGENERATES — at drive 16 (a starved throat sings ON
the cutoff; full drive drags it flat), BP over ONE held A-1 sine,
and the FILTER TABLE plays the melody at 2 rows/step: A4/C#5/E5/A5 =
h8/h10/h12/h16 of the 27.5 Hz driver, ON the injection-locking grid,
measured **12/12 steps on pitch** (~−20 cents of constant analog
pull — measure at 48 kHz, the render rate). Peak **0.541**, the last
80 ms exact-zero; `--stems` writes 9 wavs summing to the mix within
4 LSB. The A/B is the version gate a FOURTH time: `.version = 7`,
refused by the s95 build in words.

`acid-demo.it` + `acid-demo.zon` (s96, B14's victory lap — m64's
ask: *"not just filter demo zon, but really ACID demo… a real 303
style ACID pattern"*) are **THE ACID DEMO**: a 22-second 303-style
track — DUSK1's line over a four-on-the-floor kit (mkit's
kick/snare/hat + an open hat, the `hat(decay=)` knob) on the IT side,
the duet in one file (`python3 tools/mkit.py acid-demo` writes the
`.it`). The whole 303 idiom said in DUET's own words: **the ins
column is the modifier lane** — K01 `AC1D` the workhorse, K02
`ACCENT` (louder, brighter, drive 128, a 1.5×-wider sweep), K03
`SLIDE` (a pitch table entering −300 cents and gliding in — B10's
continue-guard parks it landed), K04 `OPEN` (morph 0.45, the
square-ish lift), K05 `SCREAM` (res $E8, drive 140, the widest
sweep); **the per-note FILTER TABLE is the envelope mod** (a
one-shot cutoff decay parked on its last step, restarted by every
note — measured: the 400–1600 Hz harmonic band falls ~4 dB across
each note, the squelch); the DELAY send is the dotted-8th dub echo
(`rows2 = 3`, fdbk 35, DUSK1 sending 22); the console balances the
room (`it_sum` +9 dB, DUSK1 −4 dB — kick 0.221 / acid 0.274 stem
peaks). Four patterns at 140 BPM (a row is a 16th), orders
0,1,1,2,2,3: INTRO (the kit, then the root pumping eighths), THE
LINE ×2, THE OPEN ×2 (open hats breathing), THE PEAK (bar one
screams, then the floor drops and the tails + delay die). Peak
**0.478**, ends exact-zero. `.version = 7` — the s95 build refuses
it in words.

`dusk-mod.it` + `dusk-mod.zon` (XIV.d, session 97) are **THE MOD
MATRIX's demo**: four slots, one matrix fact each (`python3
tools/mkit.py dusk-mod` writes the `.it`) — and nothing here moves
through a table the resolver could hide behind; everything that
breathes is a ROUTE. **K01 BREATHE** is the layering law's headline
(a DISABLED morph table + lfo_a sine 0.35 Hz on `morph` ±30 % IS the
classic slow wavetable sweep) under §9's amp road: `amp_src =
env_a` (attack 350 ms / sustain 70 / release 700 ms), so the pad
SWELLS on the DAHDSR while its timbre breathes, the second pad
starting while the first tail swells down its OWN envelope — and the
nibble row is dim on the face because it cannot apply. **K02
SQUELCH** is the acid squelch as a route — env_b (decay 160 ms to
0) into `cutoff` +1350 over a dark base ($17C, res $C8, LP), NO
filter table anywhere — plus m64's s96 ask made columnar:
`velocity → drive` +200 exp, so the VOL COLUMN is the 303's accent
lane (the v64 rows measure ~+22 % HF over the v20 rows; exp keeps
the soft rows near unity drive). **K03 VIBWL** is B14's payoff:
res $FF self-oscillation (BP, drive 16, one held quiet A-1) with
lfo_b sine 5.5 Hz on `cutoff` ±12 through a 400 ms fade — VIBRATO ON
THE WHISTLE, the filter being the oscillator and the matrix bending
its pitch; the whistle measures ~500 Hz where the register maths
says 499 (cutoff 950 — parked OFF the driver's harmonic grid so it
sings free instead of injection-locking; measure at 48 kHz, the
render rate). **K04 KEYTRAK** routes `note → cutoff` +700: the
three-octave arp stays uniformly bright where a fixed cutoff would
darken its top. Peak **0.444**, ends exact-zero; `--stems` writes 8
wavs summing to the mix within 3 LSB. The A/B is the version gate a
FIFTH time: `.version = 8`, refused by the s96 build in words.

`dusk-poly.it` + `dusk-poly.zon` (XIV.e, session 98) are **THE
POLYPHONY's demo**: four slots, one VOICE-GRID fact each (`python3
tools/mkit.py dusk-poly` writes the `.it`) — and nothing else is
dialed: no tables, no routes; every sound here is the grid's. **K01
SUPERSAW** is the poster: 7 voices on the default DETUNE LADDER
(DUST's `.{0,-9,9}` grown outward), width 64, spread phase — one
cell is the whole pad, and the file's L/R genuinely differ where
every pre-e corpus render measures side-energy EXACTLY ZERO
(side/mid here ≈ 2.8 %). **K02 CHORD** is a real chord from ONE
CELL — voices 4, intervals 0/3/7/10 (a minor 7th), width 24: stabs.
**K03 STRUM** is the rake — 6 voices voiced 0/7/12/16/19/24 like an
open guitar shape, strum 35 ms (each string lands 35 ms after the
one before, left to right across width 48). **K04 PUNCH** is
`phase = aligned` at width 0 — five tight saws starting coherent
(the attack `spread` deliberately avoids, kept reachable on
purpose), and width 0 stays EXACT dual-mono: the file's own proof of
the balance law's centre. Peak **0.528**, ends exact-zero (the last
`===` leaves its release room to die — the tail lesson); `--stems`
writes 8 wavs summing to the mix within 3 LSB. The A/B is the
version gate a SIXTH time: `.version = 9`, refused by the s97 build
in words ("written by a newer DUET (file v9, this build reads v8)").

`dusk-dialect.it` + `dusk-dialect.zon` (XIV.f, session 99) are **THE
DIALECT's demo**: four slots, one dialect fact each (`python3
tools/mkit.py dusk-dialect` writes the `.it`) — and THE PATTERN IS
THE INSTRUMENT: everything here is typed in a cell, not dialed on a
face. **K01 SLIDE303** is the GLIDE: `Gxx` bends the sounding note
with no retrigger (`wav_pitch` on the stem: the G20 glide lands G-2
at −0.1c, holds, and the row-18 `Gxx` onto the RELEASED tail
re-gates it — B21's `keep` — and lands C-3 at +0.0c). **K02 MACRO**
is `SF0`+`Zxx` sweeping M01 (bound 0..1400 at `cutoff` on the MACRO
face): HF energy 9.8 → 35.4 → 72.2 across the staircase, and the
value PERSISTS over the next note (a macro is channel state). **K03
VELO** is the DEFAULT velocity binding, ABSENT from the file on
purpose: the vol ladder 12/28/44/empty measures 0.15/0.41/0.68/1.0
of full (empty IS full velocity, arithmetically inert — and LEVEL
stays 64 on purpose: a lowered base clips the quiet rungs to
silence). **K04 SPACE** is `SDx` + the send letters: the `SD3` stab
lands EXACTLY 3 ticks (60 ms) late, `Exx`/`Fxx` slide the held
tails, and echoes exist ONLY after row 16's typed `a40` — the strip
send from the grid, M33's letters on a DUSK column at last. Peak
**0.355**, tail under −56 dB (the delay's own ring-out — quieter
than dusk-strips'). The A/B is the version gate a SEVENTH time:
`.version = 10`, refused by the s98 build in words — met organically
this session, when a stale s98 `zig-out` refused the fresh file.

`acid-demo2.it` + `acid-demo2.zon` (s99, XIV.f's victory lap —
commissioned by m64 the moment the dialect passed his ear) are **THE
ACID DEMO II**: the s96 jam's own riff RE-SAID. Where `acid-demo`
needed FIVE patches as its modifier lane (the pattern could not
speak), this file plays ONE workhorse patch and TYPES everything
else: `Gxx` is the slide (legato glide chains, the re-gate onto
released tails), the VOL COLUMN is the accent THREE WAYS off one
number (a RANGED velocity binding into amp −26..0 — §5.4's point —
plus `velocity→drive` exp and `velocity→cutoff` exp), `Zxx` is the
CUTOFF KNOB (M01, 0..1500 — the acid build is a typed staircase:
the line's HF energy measures 54 → 118 → 140 → 160 across
INTRO/LINE/BUILD/PEAK, dips for the whistle, walks down in the
drop), M02 SCREAM pushes the res byte toward the $F0 edge for the
peak, `SDx` is the ghost shuffle, and the squelch is `env_b→cutoff`
— no filter table anywhere. Plus the letters since s96: **K02 STAB**
is a real Am7 from ONE CELL (XIV.e — voices 4, width 44, spread)
throwing ITSELF into the delay with typed `a` letters (`a3C` wet,
`a00` dry — the dub alternation), and **K03 WSTL** is B14's
self-oscillating filter as the LEAD, its melody TYPED AS `Zxx`: the
cutoff register is exponential (~205 steps/octave), so a macro at
cutoff is a pitch lane at ~1.8 cents per Z unit — `wav_pitch` reads
the hook A→C→A→E→G→A→C→E→C→A→G→E, every note within the −20-cent
analog pull B14 documents. Six patterns at 140 BPM (INTRO → LINE ×2
→ BUILD → PEAK → WHISTLE → DROP, one last dub throw on the dying
tail); 25.77 s, peak **0.544**, ends TRUE ZERO (the drop leaves 24
empty rows — the s89 rule — and the delay's ring-out measures
0.032 → 0.006 → 0.000 RMS across the outro). `.version = 10`, the
same seventh gate. **The jam file** — like `acid-demo`, this is a
PLAY file first: `duet tests/corpus/dusk/acid-demo2.zon --play`.
**AND IT LOOPS DIFFERENT ON PURPOSE** (m64's s99 ruling, SETTLED:
the loop is a continuation, not a re-start): the drop's final `a50`
dub throw and the macros' last values RIDE THROUGH the wrap, so
pass 2's line enters brighter and swimming in the delay — pass 1 is
the virgin pass, passes 2+ are identical to each other (the
patterns re-type their values; the state converges). A render
always starts from a fresh transport, so the pinned numbers above
are pass-1 numbers. Hearing pass 2 differ is the file working, not
a bug.

## import/ — THE PATCH IMPORT's fixture pair (s107, M41)

| file | bytes | what it pins |
|---|---|---|
| patches.zon | ~1 KB | The import picker's `.zon` source: **one patch per wavetable case**. D01 IMPBASS (pw + adsr moved) is the self-contained DUST row; K01 IMPGLASS (morph 0.4) rides the built-in table (`sample $00` — imports into any duet, sample bank or none); K02 IMPWAVE (`.sample = 1, .frame_len = 64`) reads P01 of the sibling `.it`, so importing it must BRING the sample — first import lands it in a free P## slot, the second REUSES it (content dedupe), and a copy of this `.zon` without its sibling shows `wavetable 01 MISSING` and refuses on ENTER. Nothing is armed on purpose: the file is a preset shelf, not a song. Hand-written (v10); `--resave` round-trips it. |
| patches.it | 569 | The sibling sample bank, `tools/mkit.py patch-import`: ONE sample "impwave", 4 frames x 64 samples morphing saw -> square — a real wavetable small enough that byte-equality dedupe is tested in a blink — plus a token C-5 pattern so the file is a playable song, not a bare container. Both halves travel together everywhere (the matrix copies the PAIR into its pick dir), because the `.zon` resolves the `.it` relative to itself. |
| target.zon | ~1 KB | **The TARGET session**, and the reason it exists: m64's gate says a patch may only be imported where an INSTANCE is running, and **no other corpus `.zon` arms both families** (the dust/ files arm DUST, the dusk/ files arm DUSK). This one arms DUST1 + DUSK1 over a bank of defaults, so the first blank slot is D01/K01 and the matrix's receipts read the same numbers every run. It is the `synth-duet` shape in `tools/ins-matrix.py` — the only shape whose rack HAS the D##/K## sections, which is also what makes its dialog row the one that pins `.zon` as OFFERED while every other row pins it absent. |
| target.it | 276 | Its song, `tools/mkit.py patch-target`: **NO samples** — deliberately, so a K## import must find a free P01 to bring its wavetable into and the matrix pins the BRING path rather than the dedupe. It DOES carry notes, on both armed slots (DUSK1 = channel 41, DUST1 = channel 49): open it, press F5 and the DEFAULT patches play; import over K01/D01 and press F5 again for the same phrase in the imported sound. That A/B is the hand test. |
| wavetables.zon | ~3.8 KB | **The sample-backed DUSK shelf** — and the corpus's first DUSK patches that read a REAL `P##` table (every file in `dusk/` rides the built-in morph table, so the whole `sample != 0` road had no musical fixture). Three patches over two tables: **K01 PPG SWEEP** (harmonix, a MORPH TABLE walking sine→saw and back at 2 rows/step — the sound wavetable synthesis is named for), **K02 GLASS BASS** (the same table parked at morph 0.22 and plucked, which also makes it the import's DEDUPE case: two patches, one table, ONE copy landing), **K03 VOX PAD** (vowels, a vowel per row). Nothing armed — a shelf, not a song. |
| wavetables.it | 12,686 | Its tables, `tools/mkit.py wavetables`, **16-bit** (s107 taught `mkit.add_sample` a `bits=16` mode for exactly this: 8-bit quantization on a wavetable is not hiss at -48 dB, it repeats every cycle and the ear hears a fixed buzz riding the note). 256 samples per frame, which mips cleanly to 16. P01 "harmonix" = 16 frames summing harmonics 1..k+1 at 1/n, the PPG ladder; P02 "vowels" = 8 frames of a-e-i-o-u formant triples over a quiet fundamental. |

## hybrid/ — the M7 hybrid's fixtures

`hybrid-demo.it/.zon` and `twosid-demo.zon` are M7/M29-era demos
(PCM drums + free-form SID channels; the ins-matrix's [DUET] loaded
shape). From s104:

- **bounce-voices.it + .zon** — M39's bounce fixture
  (`python3 tools/mkit.py bounce-voices <out.it>`; the `.zon` is
  three lines of rig by hand). One home-channel chip on the std-plain
  `bass-31nofil` patch, voices a listener cannot confuse: SD 1:1
  plays LOW C-4s (~92 Hz out), 1:2 HIGH C-7s on the off-beats
  (~697 Hz), **1:3 is EMPTY on purpose** — its solo bounce is the
  BORN-GATED silence pin (RMS 0.0; before s104's gate-latch prime
  the other two voices sang a whole render chunk + release tails
  into it). A kick walks CH01 for the IT-mask contrast. 16 rows at
  6/125, so a full-pattern bounce is exactly 92160 frames — the same
  row math the render.zig unit pins carry. BATTERY § s104 holds the
  expected numbers per voice.

From s112:

- **bam1.it + .zon** — **THE ORDERLIST RUNG'S FIXTURE**, and the only
  reason it is in the corpus at all. Its shape is the whole point:
  **one pattern (00) and one order entry**, which is the state every
  `internal_docs/BATTERY.md` § orderlist row measures against — `n` vs `N` are
  not synonyms and each says which it was, `+` at the end of the song
  ARMS before it grows (intent, not safety), a HELD `+` must not grow
  a song once a frame, and the "unused" counter has to follow all of
  it. A real tune cannot test any of that, because none of them is
  the last pattern. Otherwise an ordinary M7-shaped hybrid: 4 IT
  channels, one 8580 on channels 5-7, four `.swi` carried in the project.
  **Provenance:** one of m64's own hand saves, and it lived in
  `tests/save-files/` from s34 until that folder was cleared in s112 —
  at which point it turned out `BATTERY` had been naming it eight
  times, so it was restored and moved here, where a file the battery
  depends on belongs. Its absolute `.swi` paths (the wart s56's rename
  left standing on purpose) became `../swi/` relative on the way in,
  matching `hybrid-demo.zon`. Still `.version = 2`, deliberately — it
  is the oldest project form in the tree and exercises the load path
  for it.

From s119:

- **sending-demo.zon** — **THE SENDING CHIP**, hybrid-demo's rig
  (same `.it`, same three `.swi`) with the room's REVERB live and chip
  1 sent to it at 30. That one knob is the whole reason it exists: the
  SID engine renders a chip down one of FOUR roads — bypass, fader,
  EQ, and M32's SENDING path through `stmp` when the chip feeds a live
  unit — and no other corpus `.zon` dials a chip send, so the fourth
  road had no fixture at all. XVIII's probe skipped it from the day it
  was born (s115a put the push at the loop's foot; the sending block
  `continue`s before it), and every BATTERY scope row was green on the
  other three. m64's own `.zon`, sending both chips to the reverb, was
  the first file to walk it with the scope up: *"oscilloscope on SD
  channels does NOT work on pattern playback … also … when jamming."*
  `internal_docs/BATTERY.md` § THE SCOPE holds its two rows (the SD column
  mid-song, the S02 jam — S01 BASSGUIT at C-4 is sub-audio and reads
  "silent" on any build). Its `--render` is byte-identical to
  hybrid-demo's plus the reverb; the probe is pre-send and a render
  never arms one. **Keep the send.**

### The s104 re-bless (one pin moved, ruled by m64's own report)

`acid-demo2`'s golden render + trace were re-frozen in s104: XIV.f's
send-letter dispatch (`duskTick`) took the letter for the strip and
`continue`d past the REST of the cell, so every DUSK note sharing its
row with a send letter died — acid-demo2's delay-sent DUSK2 stabs
among them, eaten since the tune was re-said in the dialect (s99) and
frozen into the golden the same sitting. m64's hand pass caught it
("I can not hear DUSK2 anymore"); the fix dispatches the rest of the
cell (the letter still never reaches the synth's vocabulary), the
same for DUST's twin (`dustTick`), and the new golden carries the
resurrected stabs. The other eight DUSK pins and all nine DUST pins
did not move (no other corpus tune pairs a send letter with a note
row). The law is unit-pinned in player_tests ("s104: a synth note
sharing its row with a SEND letter still fires").

### The s105 re-bless (all 18 render pins, ruled by m64's ear)

Every DUSK and DUST golden RENDER was re-frozen in s105 for THE
LEVEL LAW, in two ruled steps. First THE PCM MASTER: the IT voice
chain's fixed scale moved 0.5 → 1.2 (`player.zig PCM_MASTER`,
openmpt parity, +7.6 dB) after m64 heard the IT family "extremely
silent" against the synths — that step moved only the two acid tunes
(the ones with IT drums; bless quoted acid-demo peak 0.478 → 0.947,
acid-demo2 0.544 → 0.659). Then THE FAMILY ALIGNMENT, m64's ruling
("align all IT, SID, DUST, DUSK"): the three synth bus gains came
down to meet the IT reference at ZERO faders — duskrack GAIN
0.30 → 0.196, dustrack 0.55 → 0.33, SidEngine 0.55 → 0.27 — landing
all four family probes at −13.0 dBFS (−13.0/−12.9/−13.0/−13.0),
which re-froze all nine pins in both racks. **All eighteen traces
are byte-identical throughout** — the note engines and the DSP
voices make the same sound at a different arrival level, so this is
MIXER law, NOT an ENGINE_DUSK_V2/ENGINE_DUST_V2 event. Both acid
pins also absorb m64's s105 re-saves of the pairs (writer-canonical
.zon, faders explicitly at 0 dB — acid-demo carried it_sum +9/DUSK1
−4 from s96 and acid-demo2 it_sum +9/DUSK −4/−2/−4 from s99, the
by-hand compensation this law retires; the .its' samples now stored
16-bit). The anchor is BATTERY's parity-probe row (ours −13.0 dBFS
peak vs openmpt's −13.0 on the identical file) and the three
self-test peaks beside it.

### The s117 re-bless (all 18 render pins, XIX.c TRUE PARITY)

Every DUSK and DUST golden RENDER was re-frozen in s117 for XIX.c,
the correction of s105's anchor. s105 had measured `PCM_MASTER` 1.2
as "openmpt parity" by comparing PEAKS of the full-scale square
probe — and openmpt123's default 8-tap sinc interpolation RINGS on a
square's edges, so the peak it matched was overshoot (its plateau
sits at 0.187 = 48/128 x 0.5, ours sat at 0.225). A real 16-bit kick,
which has no edges, read DUET +1.6 dB over openmpt on every number
(`internal_docs/GOTCHAS.md` § the probe's peak lies). So the 1.2 came off
every family at once, m64's XIX ruling standing (the four families
stay aligned, and IT's GV/MV now level all of them): `PCM_MASTER`
1.2 -> 1.0, duskrack GAIN 0.196 -> 0.1633, dustrack 0.33 -> 0.275,
SidEngine 0.27 -> 0.225 — the four probes land at 0.188/0.186/0.186/
0.188 = -14.5 dBFS, and the kick reads DUET = openmpt to 0.01 dB at
centre, hard-left, MV 48 and MV 128. Every pin moved by that one flat
x0.833 (bless quoted dust-wobble 0.287 -> 0.239, dust-dialect
0.341 -> 0.284, dusk-poly 0.345 -> 0.287, acid-demo 0.448 -> 0.374,
acid-demo2 0.512 -> 0.427). **All eighteen traces are byte-identical
throughout** — MIXER law again, NOT an ENGINE_DUSK_V2/ENGINE_DUST_V2
event. The anchor is BATTERY's parity-probe row, which compares
PLATEAU and RMS now, never a peak.

### The s147 re-bless (two DUSK pins, the IT clock moved under them)

`acid-demo` and `acid-demo2` are the only two golden `.zon`s whose IT
side runs at a tempo whose tick is not a whole number of samples
(tempo 140 at 48 kHz = 857.14). s147 ruled THE TICK TRUNCATES —
`nextTickSamples` floors and discards the remainder, the way OpenMPT
and Schism Tracker do, instead of carrying it
(`internal_docs/SETTLED.md`) — so every row boundary in those two
tunes arrives 0.0167 % earlier, 13 samples by the first note of
`acid-demo`. **Both DECISION STREAMS are byte-identical with the
sample stamps stripped**: same notes, same order, same sources, same
`sfx`/`zxx`/`rel` lines — only the clock they are stamped in moved.
Renders re-frozen with them (peak 0.374 -> 0.373 and 0.427 -> 0.419,
which is where a percussive transient lands inside a sample, not a
level change). The other seven DUSK pins and all nine DUST pins are
untouched: their `.zon`s run at tempo 125, whose tick is exactly 960
samples. NOT an `ENGINE_DUSK_V2` event — no patch, table, envelope or
filter law moved; the SONG's clock did, and DUSK's own clock (the
exact real-valued tick it hands its tables) did not move at all.

### The s171 re-bless (two DUSK pins, s160 THE DECLICK moved their IT side)

The same two files, moved by the IT mixer this time, and found eleven
sessions late. s160's THE DECLICK (M62, the mixer's ramp law) changed
how the IT side starts and ends a note, and the kit under both acid
demos is IT. Nobody ran dusk-ab after it, because its rule said to run
it after touching DUSK. XXIX.B2 ran it and read `7/9 renders, 9/9
traces`. m64 ruled the re-bless. `bless` quoted:
`acid-demo` `fd07063c… -> ccb60f36…` and `acid-demo2`
`ae5f404d… -> f73f6496…`. Peaks (0.373, 0.419) and lengths (22.36 s,
25.77 s) did not move. **The attribution, by build:** the tag
`nna-cluster` (s159) renders both files to the old pins byte for byte,
and the tag `declick` (s160), `6da4d9d` and `ec4b24c` render them to
the new ones, so s160 moved them and nothing has moved them since.
**DUSK did not move.** Both `--dusk-trace` decision streams are
byte-identical across those four builds and to their goldens, and the
bless rewrote the nine trace goldens unchanged. Rendered with `--stems`,
every DUSK strip (DUSK1, and DUSK1–3 in `acid-demo2`) is byte-identical
between `nna-cluster` and today. Only the kit's three sounding channels,
CH01–CH03, moved (wav_diff corr 0.991–0.9998). In the mix, the change is
ratio 0.0177 / 0.0169 and corr 0.99984 / 0.99986. NOT an `ENGINE_DUSK_V2`
event. The other seven DUSK pins and all nine DUST pins did not move:
their IT channels sound nothing. The lesson is in GOTCHAS § Our own
architecture, beside DUST v1 IS FROZEN: every song in both batteries is
an IT song, so an IT engine change can move a pin in either.

## local/_corpus/fx/ — the FX TRANSLATE's reference tune (opened s110)

m64 chose `class05.it` at the s110 wrap as the reference for the next
block: *"It does a lot of effects. I wonder if we can translate
corresponding FX IT<->SID - with a special paste operation?"* XII.6
crosses the seam with the NOTE; this is the file the second field will
be argued over. Copied here out of `tests/save-files/` because it had
become load-bearing for a session while still untracked.

**What it is.** `class05` by **maktone** (`maktone@chipmusic.nu`) — a
demo soundtrack, its credits carried in the sample names in the old
scene way (`class & superstars`, `code: atm`, `gfx: antibody`, `for
class "snickers"`). IT 2.00, `cwtv=0214`, stereo, sample mode, Amiga
slides. **4 channels**, 13 patterns, 14 orders, 31 samples, 0
instruments. 1:39.9, GV 128 / MV 64 / SPD 6 / BPM 125. The samples are
CHIP waveforms — 8287 Hz, lengths of 40 to 470 bytes, most of them
looping over a dozen frames.

**Why a chiptune is the right reference, and not an accident.** With
40-byte samples there is nothing in the sample to express with, so
every bit of the music's motion lives in the EFFECT COLUMN — which is
exactly the constraint SID music composes under. The whole file is
five effects and one volume command:

**THE COUNTS WERE RECOUNTED IN s111, and they roughly DOUBLED.** The
first pass read the STORED effect bytes; IT's per-channel effect memory
means a repeated command is not stored at all, so that count says what
the FILE holds and not what the SONG plays. These are from our own
loader (`--dump-pat` over all 13 patterns = 3328 cells), which is the
number the translate actually sees:

| effect | cells | what the translate answered (M42) |
|---|---:|---|
| `Jxy` arpeggio | 912 | `$07 nn` + a chord — and only **9 distinct** shapes in the whole tune, against a table that holds 32 |
| `SCx` note cut | 732 | **nothing**, on a row that carries a note: a SID note's length is the instrument's. All 732 carry one |
| `Hxx` vibrato | 590 | `$08 vv` — but **553 are `H00`**, which reads the effect MEMORY the translate keeps per column |
| `Kxy` vib+volsl | 343 | its vibrato half; a SID has no per-voice volume ramp |
| `Gxx` porta-to | 72 | `$03 vv`, exact — same column, same meaning, converted speed (`G0F` → `$03 71`) |
| `Qxy` / `Bxx` | 9 | nothing — retrigger is a sample gesture, a jump is the orderlist's |
| vol col `vNN` | 288 | the `$5x` SUSTAIN family — Hermit's own *"sustain = the note's volume"*. **Never co-occurs with an fx here**, so the fx column is free on every one of those rows |

Every `Sxx` in the file is an `SCx`; there is no other S sub-command in
it. The shape that matters: **a handful of commands carry everything,
and the ones with a SID answer carry most of it.** Verify every
correspondence against `internal_docs/RESEARCH-SIDWIZARD.md` before writing
one; SW semantics are never guessed here.

**Oracle (s110, before any of that work).** `openmpt123 --info` says
01:39.840, we render 99.93 s. RMS-envelope correlation vs
`openmpt123 --render` is **+0.993** (lag 0 ms, per-quarter +0.996
/+0.994/+0.988/+0.989) — so we already play this tune's effects
correctly, which is the precondition for translating them. Not yet a
`tools/it-ab.sh` row; make it one if the FX work wants a pin.

**Provenance.** Came out of m64's own `tests/save-files/`, so the
download source is not recorded. If a URL turns up, add it here.

## swi/ — m64's SID instruments (98)

(C) 2026 m64, WTFPL (`swi/LICENSE.txt`): chiptune, acid and trance, for
DUET's SID columns and for SID-Wizard. The parser, the writer's round trip,
the walks over the tables and the hint line go over every one of them. He
goes on making them, so the tests count the files and pin nothing else.

## sid-wizard/ — five of SID-Wizard's own instruments

Out of SID-Wizard 1.97's `examples/instruments/`, byte for byte. The tests
that measure an instrument need one that stays as it is, and one that
SID-Wizard itself has saved.

| File | Bytes | Name | Why chosen |
|---|---:|---|---|
| bass-drum.swi | 65 | DRUMBASS | Rows in all three tables, a hard restart and an octave shift: decoded byte by byte in `swinst.zig`, the note start in `swvoice.zig`, the jam lane's tests; and the plain instrument that the key tools load. |
| arp-major.swi | 50 | PIANOAR2 | Its WF table ends in a jump to row 0: the editor's row view of a `$FE`, and the arpeggio in the hybrid-against-transport oracle. |
| bass-funkfil.swi | 41 | BASSGUIT | A filter table: the oracle's filter controller, and voice 1 of `hybrid/hybrid-demo.it`. |
| brass-synth.swi | 50 | SYNBRASS | Hard restart of one frame, where the others have two (`src/tight_tests.zig`); voice 2 of the hybrid demo. |
| bell-glassy.swi | 44 | GLASBELL | A gate-off pointer in its WF table; voice 3 of the hybrid demo. |

## swm/ — SID-Wizard modules, all four formats

Twelve of the example tunes that come with SID-Wizard 1.97 (WTF-licensed,
Hermit / Mihaly Horvath), byte for byte: each stands here because a test or
a tool opens it by name, and the table says why. Two more are DUET-authored:
`chord-demo.swm` (s38, the chord-table demo) and `phrase-lens.swm` (s48, the
mixed-length grid). What SID-Wizard itself saved is the better witness for
the loader, the writer and the player, so these fixed files are named and
measured; m64's own tunes are walked by the same tests where the web player
has them, in `gallery/songs/`, and only counted.

`.swm/.sws/.swt/.swq` are ONE container — the chip count is the magic's
fourth byte (1/S/T/Q) and it moves the header's field offsets around a
mute/solo block that is one byte per channel. All four layouts are in
internal_docs/RESEARCH-SIDWIZARD.md, verified field-by-field against all 143 SW
1.97 module files in the tree.

| File | Bytes | Format | Why chosen |
|---|---:|---|---|
| childhood.sws | 5,162 | 2SID, 6 tracks, 73 ptn, 11 ins | G. Chiummo, "A Childhood Dream" — the 2SID reference. Register-stream oracle vs its shipped `childhood-2SID.sid` export scores **0** (byte-exact). Its highlight byte lives at $15, the offset that MOVED — reading it at the 1SID home returns a mute/solo $FF, so this file is also the layout's own regression test. |
| chb-stickman.sws | 2,218 | 2SID, 6 tracks, 32 ptn, 9 ins | Chabee, "Stickman" — a second, much smaller 2SID tune (and a 2025 save, so the newest file in the corpus). Oracle score **0**. |
| thizizda.swt | 3,375 | 3SID, 9 tracks, 55 ptn, 12 ins | Hermit, "Thiz Iz Da Gizda 3SID" — the re-packed 65-byte header (counts at 6..$A, author at $19, 9-byte mute block at $10). Oracle score **0**. |
| 4sid-example.swq | 1,263 | 4SID, 12 tracks, 17 ptn, 11 ins | Hermit's 4SID example — the widest rig SID-Wizard ships, 69-byte header, and the smallest multi-SID file. Oracle score **0**. |
| chord-demo.swm | 129 | 1SID, 3 tracks, 1 ptn, 1 ins | **The one DUET-authored member** (session 38, m64's ask): the smallest module that PLAYS THE CHORD TABLE. W01 is SW's own default saw-solo with ONE changed byte — WF row `21 7F 00`, the arp column's `$7F` chord-caller — chord 01 is `00 03 07 0C` + `$7F` LOOP, and the single pattern row is `C-5 W01 0701` (big-FX 07 SELECT CHORD). Authored entirely through the editor via ptydrive (NEW SWM → arp `7F` → chord face → FX picker → SAVE AS), so it also pins that road. The register trace cycles C5→D#5→G5→C6 exactly one step per call; without the `$7F` the same file plays a bare saw — the audible difference IS the chord-caller lesson (FX `07xx` only SELECTS; the instrument's arp column PLAYS). |

| phrase-lens.swm | 447 | 1SID, 3 tracks, 3 ptn, 6 ins | **The second DUET-authored member** (session 48, M26): `demo-example.swm` with its three phrases resized to **16 / 64 / 32 rows** — the smallest file that makes THE PHRASE AXIS visible. A SID-Wizard pattern is a phrase bound to a channel, so the three columns are three different lengths on one shared row axis: the grid runs to the longest (64), SW01 wears its `───── 16 ─────` rule at row `10` and SW03 its `───── 32 ─────` at row `20`, and the headers read `↕16 ↕64 ↕32`. Authored through the editor via ptydrive (`l 16 ENTER` on SW01, `l 64 ENTER` on SW02, `^S`), so it pins that road too. Before M26 this file rendered as a 16-row grid with 48 rows of phrase 02 unreachable — which is why it exists. |
| 60minuteman.swm | 3,933 | 1SID, 3 tracks, 50 ptn, 11 ins | Hermit, "Sixty Minute Man Cover": the tune the key tools work on (`clip-two`, `no-loss`, `rescue`, `ops-twin`, `move-to`, `undo-lines`). It has a tempo program, and free slots behind its eleven instruments. |
| clear-sky.swm | 2,447 | 1SID, 3 tracks, 44 ptn, 17 ins | Hermit, "Stalker Clear Sky Base Radio": a 93-byte chord table, which an imported or pasted instrument has to bring along (`ins-matrix`, `clip-two`, `no-loss`). |
| congabeat.swm | 4,098 | 1SID, 3 tracks, 54 ptn, 21 ins | Hermit, "Feel The Conga Beat Cover": the SID half of `coplay/co-demo.zon`, the transport's reference (a tempo program of nine steps), and over 50 rows a track for `first-evening`. |
| demo-example.swm | 467 | 1SID, 3 tracks, 3 ptn, 6 ins | Hermit's smallest example, with TWO player calls a frame: the double-speed half of the co-play's clock tests. |
| cloudlessr.swm | 5,291 | 1SID, 3 tracks, 81 ptn, 40 ins | Triton, "Cloudless Rain": 40 instruments, and W14 has a jump to `$00`, the instrument's own first byte, which a copied table has to keep (`src/app/ui/tabclip.zig`). It names the light driver. |
| euphoria.swm | 3,212 | 1SID, 3 tracks, 69 ptn, 18 ins | Toggle, "Euphoria": W08 CUTE MEL has its gate-off on the end mark of its WF table, so the note rings on, and it calls a chord (`src/app/ui/swiedit.zig`, `clip-two`). |
| futuco.swm | 5,461 | 1SID, 3 tracks, 88 ptn, 24 ins | Triton, "Future Comets": the pulse table of W04 has 29 rows, one byte too many for an instrument of `clear-sky`, and a block of it goes into `cloudlessr` (`clip-two`). |
| samar20-out.swm | 2,716 | 1SID, 3 tracks, 54 ptn, 13 ins | Hermit, "Samar is 20 - Outro": W09 WIND has a filter table with a release row (`tabclip.zig`, `clip-two`). |

Byte-identical `write(load(f))` is pinned in `swwriter.zig` for all of them, for
m64's tunes and for SID-Wizard's 70, and over all 143 files in the SW tree by
`--resave` (the one refusal is `sng-imports/sixpack.swm`, whose pattern
stream is 252 bytes — over SWM-spec's own 249 cap, so real SID-Wizard
could not hold it either).

**Every NORMAL tune in the SW tree with an export is byte-exact against it
since session 180.** `egblues.sws` was left out of the corpus for its 470,
entirely `FAULTY-FILES.md` §2 (its TAMBURIN jumps 184 bytes past the
instrument's own end); it scores 0 now. `ramos.swt` was the other one — 1319 in session 19, 146 after
session 20's bare-instrument fix, **0 since session 21** (the PW keyboard
track reads 45 bytes past FREQTBL, `internal_docs/DESIGN.md` M13d) — so it is now
a candidate for the corpus like any other exact tune.
