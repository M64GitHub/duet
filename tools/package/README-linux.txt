DUET @VERSION@ for Linux

DUET is a music tracker, and two trackers in one: it plays and edits Impulse
Tracker songs (.it) and SID-Wizard tunes (.swm), alone or both together, with
two synths and a mixer of its own.

START     In this folder, for a terminal and for a window of its own:
          ./duet songs/clockwork-lullaby.zon
          ./duet-gui songs/clockwork-lullaby.zon
          Without a song DUET says the first keys; ENTER opens the songs.
KEYS      Ctrl+O opens a song, F5 plays it, F8 stops, ? shows all the keys,
          Ctrl+C leaves. keymaps/ has SID-Wizard's keys for F1 to F4.
TERMINAL  duet likes kitty, Ghostty, WezTerm and foot. WezTerm wants a line in
          its settings, the manual has it. Alacritty speaks the same keyboard
          protocol, nobody has tried it with DUET.
MANUAL    https://docs.duet.m64.io
NEEDS     A 64-bit PC (x86), glibc @GLIBC@ or newer ("ldd --version" says yours),
          ALSA or PulseAudio for the sound. Tried on Ubuntu 24.04.
SETTINGS  ~/.config/duet and ~/.local/share/duet
REMOVE    Delete this folder and those two.
LICENCE   Free software, GPL 2 or later (licences/); the songs have their own
          (songs/LICENSE.txt). The source of this version:
          https://github.com/M64GitHub/duet, tag v@VERSION@
