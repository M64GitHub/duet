DUET @VERSION@ for Windows

DUET is a music tracker, and two trackers in one: it plays and edits Impulse
Tracker songs (.it) and SID-Wizard tunes (.swm), alone or both together, with
two synths and a mixer of its own.

START     Unpack the whole zip, then double-click duet-gui.exe. Nothing gets
          installed. Windows may say "Windows protected your PC", because the
          program is not signed: click "More info", then "Run anyway".
          DUET says the first keys itself; ENTER opens the songs in songs\.
          A song from songs\ dropped onto duet-gui.exe opens as well.
KEYS      Ctrl+O opens a song, F5 plays it (some laptops want Fn with it), F8
          stops, ? shows all the keys, Ctrl+C leaves.
          keymaps\ has SID-Wizard's keys for F1 to F4.
MANUAL    https://docs.duet.m64.io
NEEDS     A 64-bit PC (x86). Tried on Windows 11, nobody has tried an older
          Windows yet.
SETTINGS  C:\Users\<you>\.config\duet and C:\Users\<you>\.local\share\duet
REMOVE    Delete this folder and those two.
LICENCE   Free software, GPL 2 or later (licences\); the songs have their own
          (songs\LICENSE.txt). The source of this version:
          https://github.com/M64GitHub/duet, tag v@VERSION@
