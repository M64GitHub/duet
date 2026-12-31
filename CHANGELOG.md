# Changelog

What changed for somebody who uses DUET, the newest version first. The versions
before 1.0 were steps of the development.

## 1.0.0-beta.3.1 (2027-01-01)

A small version for the first evening with DUET, made after the first voices on beta.3. How a
song sounds and how it is saved has not changed.

- The first start says hello: the few keys one needs, and a button that opens one of the five
  songs that come with DUET. `ENTER`, `ENTER`, `F5`, and it plays. Later it is WELCOME, the last
  row of `Ctrl+P` on the PROJECT page.
- On a Mac the five songs are inside DUET.app now, and the first `Ctrl+O` shows them. Before, it
  showed an empty list. A song from there, or from any folder that cannot be written, keeps
  its name, and SAVE asks for a folder.
- `F3` goes to the samples and `Ctrl+F3` loads one, as in Impulse Tracker. SID-Wizard's layout
  keeps its own `F3`.
- The pattern grid no longer flashes with every note. If you like the light: `PULSE` on the
  PROJECT page, or GRID PULSE in `Ctrl+P` on the grid. DUET remembers it. It had been on `F3`.
- Keyboards that are not American, in the window: the piano goes by the place of the keys, so
  a German or French keyboard plays the right notes. `[` `]` `;` `'` and the keys for note off
  and fade are where they are on a US keyboard, and `?` is the help wherever it is written.
- `ALT+PGUP` and `ALT+PGDN` change the octave on every keyboard, in the terminal as well. In the
  window the numeric keypad's `/` and `*` do it, too, as in Impulse Tracker.
- `--pulse off|line|char` sets the grid's light for one run.
- `EXPORT .SID`: in a few tunes with chords or tempo programs one byte was wrong, and a chord or
  a tempo played as another one. If a `.sid` of yours sounds odd in one place, export it again.

## 1.0.0-beta.3 (2027-01-01)

The first public version. It is still beta: does all it should, thoroughly tested, needs user
testing.

- The source code is public.
- `EXPORT .SID` on the PROJECT page, and `--export-sid`: a SID-Wizard module, or a duet's SID
  columns, as a C64 music file. Hermit's SID-Maker makes it, inside DUET, on zig64's 6510. The
  song's tempo goes along, and a box says what a `.sid` cannot hold. The buttons beside it are
  named after the file as well: `EXPORT .SWM`.
- The top line says in colour where you are: SAMPLES, IT INSTRUMENTS, SID, DUST or DUSK. When
  that changes, the name appears in big letters for a moment. `POPUP` on the PROJECT page
  switches the big letters off.
- `KEYS` on the PROJECT page switches the key layout: Impulse Tracker's, or SID-Wizard's with
  its whole F-row, both built in. A `keys.zon` of your own is the third one.
- `Ctrl+F6`, or `SHIFT+F6`, plays the pattern from the cursor's row and loops it, as in Impulse
  Tracker, the phrases of a SID-Wizard tune as well. `Ctrl+F6` was a second key for `F7`.
- `F7` in a co-play plays both halves from the line under the cursor, on SONG and on SWM
  SONG: the other half comes in where it would be if the song had played from the start.
  Before, the SID-Wizard module always started at its top.
- `Ctrl+P` on the PROJECT page lists the recent files; `Ctrl+P`, `ENTER` goes back and forth
  between two songs. `ALT+UP` and `ALT+DOWN` go from heading to heading there.
- `F5` starts each DUST and DUSK column with its own patch, as an export does. Before, a note
  without a patch number played whatever had sounded last in its column, also when that was you.
- The web player plays m64's songs, and its strip names every note right.
- `page-engine/` builds the programs of the product page.
- On an instrument's first page the cursor stands on `VOL-ENV`, `PAN-ENV` and `PITCH-ENV`:
  `ENTER` opens the envelope, `e` switches it on or off.
- A held arrow key goes on moving the cursor on the PROJECT page, as everywhere else.
- `+` places its mark on both order lists, and goes up an octave in a chord, on keyboards
  where it is `SHIFT` and `=`. Before, it moved to the next pattern instead.
- `OCTAVE` of a SID-Wizard instrument is a sign and one digit, as in SID-Wizard: `-3` is three
  octaves down. Before, it showed and stepped semitones. The files and their sound are the same.
- Names take capitals. Before, a kitty terminal and the window gave small letters only.
- A SID-Wizard instrument with `00` as its first waveform plays it as `09`, as SID-Wizard does.
- In DUST a width typed into a new step of the PULSE table sets it (`=`), as in DUSK's MORPH.
  Before, the step stayed a hold (`-`) and the number was not seen.
- On a computer without a graphics chip the window draws VOLTAGE and OBSIDIAN as fast as the
  other colour schemes.
- `SID TIMING` stands below `QUALITY`. `--seconds` takes `8.7`. A plain `=` on SONG and SWM SONG
  is the `+` of the same key.
- `DEL` on the row that ends a SID-Wizard track says which key changes it: `-` makes a jump
  an END, `j` an END a jump.

## 0.16.2 (2026-12-28)

- A song opened inside the Mac's DMG, or on any disk that is read-only, says so when you
  save it or export a `.wav`, and names SAVE AS. Before, it said "Unexpected".

## 0.16.1 (2026-12-28)

- Packages to download: `DUET.app` and `duet` for the Mac, `duet-gui.exe` for Windows,
  `duet` and `duet-gui` for Linux, each with five songs.
- DUET has an icon.
- A dialog whose last folder is gone opens where DUET was started, or in your home
  folder. Before, it said "cannot read this directory" each time.
- Started from the Finder, DUET opens its dialogs in your home folder, and a song without
  a file writes its `.wav` there.

## 0.16.0 (2026-12-28)

- OPEN shows one line for each song: `song.zon + .it`. Type `.it` to see those files, too.
- In every file list, each letter you type puts the light on the best hit.
- Without a sound card the header says `AUDIO OFF`, and `F5` says why nothing plays.
- On Windows no black window opens beside DUET any more.
- The help of `duet-gui` names the keys for the size of the text and for full screen.
- IMPORT says when the patches in a file are for a synth that is switched off.

## 0.15.0 (2026-12-28)

- `ALT+UP` and `ALT+DOWN` jump: 8 rows in the pattern, 8 entries in every list and
  every table.
- They used to change the number of IT channels. That number has no key any more, it
  is set on the PROJECT page.

## 0.14.0 (2026-12-28)

- In the order list of a SID-Wizard tune, `Ctrl+D` puts the whole row below once
  more, as new: every phrase in it is a copy with its own number, ready to change.
- `ALT+D` does the same for the one voice under the cursor.
- One `Ctrl+Z` takes the row and its copies back.
- The window version has run on Windows 11 for the first time.

## 0.13.0 (2026-12-28)

- A SID, a DUST or a DUSK that is switched off is silent. Before, the notes in its
  hidden columns could play as samples, and their effects could make a song shorter.
- You can change the number of IT channels while the song plays.
- An `.it` with 64 channels opens with all of them. Before, it was cut at 52.

## 0.12.0 (2026-12-27)

- EXPORT AUDIO has a TAIL: how long the song may ring on after its last row, up to 5
  seconds. `CUT` ends on the song's last frame, for a loop.
- The export window says when a mute or a solo does not count in the file.
- In another tracker, a project's `.it` no longer plays the notes of DUST and DUSK
  with samples.

## 0.11.0 (2026-12-27)

- The effect list says what each effect does in the column you are in. What does
  nothing there is grey, and its line says why.
- `SHIFT+F3` opens the VISUALIZER, `SHIFT+F12` switches SID TIMING. An instrument's
  MAP is typed in hex.
- `duet --help` fits on one screen, `duet --help all` lists every option, and
  `duet --version` prints the version.

## 0.10.0 (2026-12-27)

- The song plays on while you work on it: loading a sound, importing, pasting,
  clearing, undo. Before, these stopped it.
- A sound you replace while it rings ends without a click.
- With an `.it` and an `.swm` side by side, a phrase opens in its own column and the
  pattern beside it stays.

## 0.9.0 (2026-12-27)

The first version number since the alpha, with four months of work in it.

- SID TIMING: on `TIGHT`, samples and SID hit together. `EXACT` keeps SID-Wizard's
  own timing.
- Two synths: DUST, a SID synth with tables, grains, modulation and FM, and DUSK, a
  wavetable synth that plays the samples of your song.
- One clipboard for all running DUETs, with a history: pattern blocks, instruments,
  single tables. `Ctrl+P` lists what you can do with the thing under the cursor.
- DUET asks before unsaved work goes away, and after a crash it offers a rescue copy.
- An oscilloscope, colour schemes, a list of recent songs, and a marked block as a
  WAV or as a new sample.
- The engine as a library for C and Zig, `libduet`, and a player for the browser.
- Impulse Tracker and SID-Wizard files play closer to the originals, measured with
  OpenMPT's test files and with SID-Wizard's own player.

## 0.1.0-alpha (2026-08-13)

- The first version with a number: an Impulse Tracker engine and a SID-Wizard player
  for one to four SIDs, on one grid and one clock, each saving its own files.
- Undo for every edit.
- A mixer with four send effects and a mastering chain.
- The same program in a terminal and in a window.
