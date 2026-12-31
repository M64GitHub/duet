DUET @VERSION@ for the Mac

DUET is a music tracker, and two trackers in one: it plays and edits Impulse
Tracker songs (.it) and SID-Wizard tunes (.swm), alone or both together, with
two synths and a mixer of its own.

START     Drag DUET.app into Applications and open it. It says the first keys;
          ENTER opens the five songs that are in it. songs/ has them once more.
          duet is the same program for a terminal. Copy it where you like:
          ./duet songs/clockwork-lullaby.zon
KEYS      Ctrl+O opens a song, F5 plays it (many Macs want fn with it), F8
          stops, ? shows all the keys, Ctrl+C leaves. It is Ctrl, not Cmd.
          keymaps/ has SID-Wizard's keys for F1 to F4.
TERMINAL  duet likes kitty, Ghostty and WezTerm. Some keys want a line in their
          settings, the manual has it. Alacritty speaks the same keyboard
          protocol, nobody has tried it with DUET. Apple's Terminal swallows
          SHIFT+UP and SHIFT+DOWN and drops frames.
MANUAL    https://docs.duet.m64.io
NEEDS     macOS @MACOS@ or later, an Apple or an Intel chip. Tried on macOS 26 with
          an Apple chip; nobody has tried an older macOS or an Intel Mac yet.
SETTINGS  .config/duet and .local/share/duet in your home folder.
REMOVE    Delete DUET.app, duet and those two folders.
LICENCE   Free software, GPL 2 or later (licences/); the songs have their own
          (songs/LICENSE.txt). The source of this version:
          https://github.com/M64GitHub/duet, tag v@VERSION@
