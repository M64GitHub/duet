#!/usr/bin/env python3
"""Drive DUET's INTERACTIVE UI headlessly and read the screen back.

--dump-screen renders one frame and exits, so it can never verify a
change that only happens when a key is pressed. This opens a pty, runs
the tracker inside it, feeds a key script, then replays the SGR stream
into a character grid and prints the rows asked for. Found the session-17
bug where the cockpit printed "SID 2 ON" while the table and the grid
both kept showing the rig from before the switch.

  tools/ptydrive.py --page proj song.zon -- down down down down down enter
  tools/ptydrive.py --rows 3,4 song.zon -- f4
  tools/ptydrive.py --grep "2:1" song.zon -- cdown
  tools/ptydrive.py --cwd tests/insload --home /tmp/h -- cf4 saw enter
  tools/ptydrive.py --kitty song.swm -- senter        # the KITTY ON path

--cwd runs the tracker somewhere else (the file dialog opens there when
nothing is remembered); --home points $HOME at a directory of your
choosing. WITHOUT --home every run gets a FRESH EMPTY HOME (s177,
XXXIII): a driven session is a LIVE one, and a live session writes
~/.config/duet/config.zon -- the dialog's last folders, and since the
RECENT list every song it opens or saves. A test run must never touch
the user's own (nor read the user's keys.zon, which would make a battery row
depend on whose machine ran it). tools/ins-matrix.py uses both flags.

Key names: up/down/left/right, cup/cdown/cleft/cright (ctrl+arrows =
the screen map, except on the pattern page where they hop channels),
sup/sdown/sleft/sright (shift+arrows), aup/adown/aleft/aright
(alt+arrows = IT CHANNELS and the zone jump), c-/c= (ctrl+'-' and ctrl+'=',
sent as kitty CSI-u), enter, esc, tab, stab
(shift+tab = previous screen), space, bksp, f1..f12, cf1..cf12 /
af1..af12 / sf1..sf12 (ctrl/alt/shift + an F-key: ^F4 loads an
instrument, ALT+F1-F8 mute channels 1-8, SHIFT+F10 exports), ^x for
a ctrl chord (^w ^s ^o ^n ^r ^f), alt+x / alt+shift+x for the block
verbs (alt+b marks, alt+d ladders, alt+c copies), and bksp/sbksp/del/ins
for the row verbs. `rep<key>` is any key HELD (`rep+`, `repdown`,
`repsup` — kitty event type 2, the only way to test auto-repeat
headlessly). Anything else is sent literally, so "abc" types three
characters — which is how a filename reaches the file dialog, and is
announced on stderr so a mistyped key name cannot pass for intent.
"""
import os
import pty
import re
import select
import struct
import sys
import termios
import fcntl
import codecs
import shutil
import tempfile
import time

# m64 works on this Mac: a driven DUET plays into nothing (src/app/device.zig).
# Every tool that presses keys imports this file, and their children inherit it.
os.environ["DUET_SILENT"] = "1"
# ... and is no stranger: a fresh HOME would meet the welcome of the first start
# in every run. The cases that are about it take this away.
os.environ["DUET_NO_WELCOME"] = "1"

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# DUET_BIN drives another build (s176): a check's build goes to a
# --prefix while m64 runs or serves zig-out/ (memory: never swap the
# served artifact), and tools/ins-matrix.py reads this same name
BIN = os.environ.get("DUET_BIN") or os.path.join(ROOT, "zig-out", "bin", "duet")
# a real kitty-class window by default; PTY_ROWS/PTY_COLS narrow it so
# layout that only happens when space runs out can be verified too
ROWS = int(os.environ.get("PTY_ROWS", 40))
COLS = int(os.environ.get("PTY_COLS", 140))

E = "\x1b"
KEYS = {
    "up": E + "[A", "down": E + "[B", "right": E + "[C", "left": E + "[D",
    "cup": E + "[1;5A", "cdown": E + "[1;5B",
    "cright": E + "[1;5C", "cleft": E + "[1;5D",
    "sup": E + "[1;2A", "sdown": E + "[1;2B",
    "sright": E + "[1;2C", "sleft": E + "[1;2D",
    # alt+arrows (IX.2): mods 3 = 1 + alt. The arrow keeps its own key
    # type and carries the flag, so these are the same CSI family --
    # the jump by 8 on the vertical axis, THE ZONE JUMP on the horizontal.
    "aup": E + "[1;3A", "adown": E + "[1;3B",
    "aright": E + "[1;3C", "aleft": E + "[1;3D",
    "apgup": E + "[5;3~", "apgdn": E + "[6;3~",  # the octave, on every keyboard
    "enter": "\r", "esc": E, "tab": "\t", "stab": E + "[Z", "space": " ",
    "bksp": "\x7f",
    # THE ROW VERBS (XII): shift+backspace and insert. Both need the
    # kitty CSI-u forms -- 0x7f alone cannot say "shifted", and CSI 2~
    # had no key type at all until movy grew one.
    "sbksp": E + "[127;2u",
    # SHIFT+ENTER (s74): the SWM matrix's "put the whole ROW on the grid".
    # Plain Enter is one byte and cannot carry a modifier, so this is the
    # kitty CSI-u form -- the same grammar sbksp needed.
    "senter": E + "[13;2u",
    "del": E + "[3~", "ins": E + "[2~",
    # ... and IT's ALT pair, which widen the row verbs to the whole
    # pattern row (mods 3 = 1 + alt, the same grammar as the F-row)
    "adel": E + "[3;3~", "ains": E + "[2;3~",
    "home": E + "[H", "end": E + "[F",
    "pgup": E + "[5~", "pgdn": E + "[6~",
    # kitty CSI-u for the ctrl+PUNCTUATION bindings (the pattern hop).
    # A legacy terminal has no encoding for these, which is exactly why
    # they are kitty-only in the tracker too.
    "c-": E + "[45;5u", "c=": E + "[61;5u",
    "f1": E + "OP", "f2": E + "OQ", "f3": E + "OR", "f4": E + "OS",
    "f5": E + "[15~", "f6": E + "[17~", "f7": E + "[18~", "f8": E + "[19~",
    "f9": E + "[20~", "f10": E + "[21~", "f11": E + "[23~", "f12": E + "[24~",
}

# THE MODIFIED F-ROW (s63): af9 = ALT+F9 = mute, cf4 = CTRL+F4 = load an
# instrument, sf10 = SHIFT+F10 = export. A bare F-key has no modifier
# field at all, so these are a different grammar, not a flag on the ones
# above: F1/F2/F4 become CSI 1;<m>{P,Q,S} and everything else CSI <n>;<m>~
# (<m> = 1 + shift1 + alt2 + ctrl4 — the same numbers as the arrows).
_FMOD = {"c": 5, "a": 3, "s": 2}
_FTAIL = {1: "1;{}P", 2: "1;{}Q", 3: "13;{}~", 4: "1;{}S",
          5: "15;{}~", 6: "17;{}~", 7: "18;{}~", 8: "19;{}~",
          9: "20;{}~", 10: "21;{}~", 11: "23;{}~", 12: "24;{}~"}
for _p, _m in _FMOD.items():
    for _n, _t in _FTAIL.items():
        KEYS[f"{_p}f{_n}"] = E + "[" + _t.format(_m)

# one byte each, so a HELD one is spelled the kitty way: CSI code;1:2 u
PLAIN = {"esc": 27, "enter": 13, "tab": 9, "bksp": 127, "space": 32}

def repeatform(seq):
    """The REPEAT spelling of a kitty key sequence: `mods:event` with
    event 2, which is what movy's parseKittyKey reads (input.zig). All
    three shapes take it -- CSI code;mods:2 u, CSI 1;mods:2 {ABCDHF},
    CSI num;mods:2 ~ -- so an arrow can be HELD headlessly, not just
    the two punctuation keys this used to hardcode. Returns None for a
    sequence with no CSI parameter field to put an event type in (the
    SS3 F1-F4 forms, and the bare control bytes)."""
    if not seq.startswith(E + "["):
        return None
    body, final = seq[2:-1], seq[-1]
    if final not in "uABCDHF~" or not all(c.isdigit() or c in ";:" for c in body):
        return None
    fields = body.split(";") if body else []
    if final in "ABCDHF":                 # arrows/home/end: CSI 1;mods F
        fields = fields or ["1"]
    elif not fields:                      # nothing to hang an event off
        return None
    while len(fields) < 2:
        fields.append("1")
    fields[1] = fields[1].split(":")[0] + ":2"
    return E + "[" + ";".join(fields) + final

def keybytes(k, kitty=False):
    """A key name, a ^letter ctrl chord, an alt+x chord, or literal text.

    `kitty`: this session said it speaks the protocol. There ESC is `CSI 27 u`,
    and a bare 0x1b is half a sequence that movy waits half a second for (s187)."""
    if kitty and k == "esc":
        return b"\x1b[27u"
    if k in KEYS:
        return KEYS[k].encode()
    if len(k) == 2 and k[0] == "^" and k[1].isalpha():
        return bytes([ord(k[1].lower()) - 96])  # ^W -> 0x17, the legacy C0
    # A HELD KEY, for ANY key (s114): kitty reports repeats as event
    # type 2, and a legacy terminal just sends the key again, which is
    # a different code path in the tracker (main.zig's cursor_repeat /
    # nudge_repeat / browse_repeat). `rep=` and `rep-` used to be two
    # hardcoded table entries, so `rep+` -- the spelling the auto-repeat
    # shelf was written in -- fell through to the literal branch below
    # and typed r, e, p, '+': three piano notes and a browse, which grew
    # the song and read as a tracker bug for two sessions (s114 found
    # it). The base must be PUNCTUATION or a key NAME, never a letter,
    # so a filename beginning "rep" still types itself.
    if k.startswith("rep") and len(k) > 3:
        base = k[3:]
        if len(base) == 1 and not base.isalnum():
            return f"{E}[{ord(base)};1:2u".encode()
        if base in PLAIN:
            return f"{E}[{PLAIN[base]};1:2u".encode()
        if base in KEYS:
            rep = repeatform(KEYS[base])
            if rep is None:
                raise SystemExit(f"ptydrive: '{base}' has no repeat form "
                                 f"(no CSI parameter field to carry one)")
            return rep.encode()
    # THE ALT LETTERS (XII), spelled as the keymap spells them. mods
    # 3 = 1 + alt, 4 = 1 + shift + alt; the codepoint is the BASE
    # character, which is what the protocol reports while it is on.
    if k.startswith("alt+shift+") and len(k) == 11:
        return f"{E}[{ord(k[10].lower())};4u".encode()
    # a capital as kitty sends it: the small letter and SHIFT, mods 2 = 1 + shift
    if k.startswith("shift+") and len(k) == 7:
        return f"{E}[{ord(k[6])};2u".encode()
    if k.startswith("alt+") and len(k) == 5:
        return f"{E}[{ord(k[4].lower())};3u".encode()
    # ... and everything else TYPES ITSELF, which is a feature (filenames
    # go into the file dialog this way) and was also the trap: a typo in
    # a key name is silently indistinguishable from intent. Say so, so
    # the next one is caught by reading the run instead of the tracker.
    if len(k) > 1:
        print(f"ptydrive: '{k}' is not a key name - typing {len(k)} characters",
              file=sys.stderr)
    return k.encode()


CUP = re.compile(r"\x1b\[(\d*);?(\d*)H")
OTHER = re.compile(r"\x1b\[[0-9;?]*[a-zA-Z]|\x1b\][^\x07]*\x07|\x1b[()][B0]")
# the first frame: a cell painted in a colour of its own (the start's own
# escapes position nothing and colour nothing)
FRAME = re.compile(r"\x1b\[\d+;\d+H(?:\x1b\[[0-9;]*m)+[^\x1b]")
# an escape the capture CUT OFF: the stream ends inside it, because the
# last read landed while the tracker was mid-frame (s156)
TORN = re.compile(r"\x1b(?:\[[0-9;?]*|\][^\x07]*|[()])?\Z")


def run(args, keys, settle=1.5, per=0.35, cwd=None, env=None, kitty=False):
    """Drive one session. `cwd` is where the tracker RUNS, which is the
    directory its file dialog opens in when nothing is remembered; `env`
    overrides the child's environment on top of the inherited one --
    HOME above all, because ~/.config/duet/config.zon is where the
    dialog's last-used directory LIVES and where picking a file WRITES
    one. A battery that does not move HOME is neither repeatable (it
    opens wherever the human last browsed) nor polite (it edits that
    memory) -- which is why `main` hands every run a scratch HOME unless
    --home names one (s177).

    `kitty` ANSWERS THE HANDSHAKE (s75). A pty is not a terminal: it
    never replies to `CSI ? u`, so detectKittyKeyboard times out and
    every run before this one drove the LEGACY input path -- while a
    real session on m64's kitty drives the other one, where keys carry
    modifier flags and report press/repeat/release. That is a blind spot
    of exactly the shape the bug it was written for had. With this on we
    play the terminal: `CSI ? 11 u` (flags supported) then `CSI ? 62 c`
    (the DA reply that ends detection), and the header reads KITTY ON."""
    pid, fd = pty.fork()
    if pid == 0:
        os.environ.update(TERM="xterm-256color", LINES=str(ROWS), COLUMNS=str(COLS))
        if env:
            os.environ.update(env)
        # the size BEFORE the start: a parent that sets it can come late (s187, 0x0)
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))
        os.chdir(cwd or ROOT)
        os.execv(BIN, [BIN] + args)
        os._exit(1)
    buf = []
    # ONE decoder for the whole stream: a glyph (the grid's `·`, the
    # pixel layer's `▄`) whose bytes straddle two reads decodes whole,
    # where decoding each read alone turned both halves into U+FFFD
    utf8 = codecs.getincrementaldecoder("utf-8")("replace")

    answered = [not kitty]

    def pump(t):
        end = time.time() + t
        while time.time() < end:
            r, _, _ = select.select([fd], [], [], 0.05)
            if r:
                try:
                    chunk = utf8.decode(os.read(fd, 1 << 20))
                except OSError:
                    return
                buf.append(chunk)
                # the flags query goes out in raw mode before the first
                # frame and waits 200ms for an answer -- one reply, then
                # the app pushes its own flags and we are in kitty mode
                if not answered[0] and "\x1b[?u" in chunk:
                    answered[0] = True
                    os.write(fd, b"\x1b[?11u\x1b[?62;c")

    pump(settle)
    # A key sent before DUET listens is LOST (its start reads the terminal's
    # answers and drops the rest), and on a bare launch the logo then eats the
    # next one (s182). So the first key waits for the first frame, which only a
    # slow start notices.
    late = time.time() + 10
    while time.time() < late and not FRAME.search("".join(buf)):
        pump(0.05)
    for k in keys:
        os.write(fd, keybytes(k, kitty))
        pump(per)
    pump(0.4)
    data = "".join(buf)
    try:  # DUET asks before it quits (XXXIV.2d2): what ends it is the closed pty
        os.write(fd, b"q"); time.sleep(0.15)
        os.write(fd, b"q"); time.sleep(0.3)
        os.close(fd)
    except OSError:
        pass
    try:
        os.waitpid(pid, 0)
    except ChildProcessError:
        pass
    return data


def screen(data):
    """Replay the stream into a grid — movy positions with CUP and never
    emits newlines, so stripping escapes alone concatenates every row."""
    grid = [[" "] * COLS for _ in range(ROWS)]
    r = c = i = 0
    while i < len(data):
        m = CUP.match(data, i)
        if m:
            r = max(0, int(m.group(1) or 1) - 1)
            c = max(0, int(m.group(2) or 1) - 1)
            i = m.end()
            continue
        m = OTHER.match(data, i)
        if m:
            i = m.end()
            continue
        if TORN.match(data, i):
            # the rest never arrived; its parameters are not text (they
            # printed as a literal `[38;2;` over whatever cell came last)
            break
        ch = data[i]
        i += 1
        if ch == "\n":
            r += 1
            c = 0
        elif ch == "\r":
            c = 0
        elif ch == "\x1b":
            pass
        else:
            if 0 <= r < ROWS and 0 <= c < COLS:
                grid[r][c] = ch
            c += 1
    return ["".join(row).rstrip() for row in grid]


def main(argv):
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__.rstrip())
        return 0
    if "--" in argv:
        cut = argv.index("--")
        args, keys = argv[:cut], argv[cut + 1:]
    else:
        args, keys = argv, []
    rows = grep = cwd = home = None
    kitty = False
    out = []
    # OUR flags are taken from ANYWHERE before `--` (s176): the old loop
    # stopped at the first foreign one, so `--page ins --cwd X` handed
    # `--cwd X` to DUET, which printed its usage and exited — and the
    # first key died on a closed pty as a bare `OSError: [Errno 5]`.
    # DUET has no flag of these five names.
    rest = []
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--kitty":  # a flag, not a pair
            kitty = True
            i += 1
            continue
        if a in ("--rows", "--grep", "--cwd", "--home") and i + 1 < len(args):
            v = args[i + 1]
            if a == "--rows":
                rows = [int(x) for x in v.split(",")]
            elif a == "--grep":
                grep = v
            elif a == "--cwd":
                cwd = v
            else:
                home = v
            i += 2
            continue
        rest.append(a)
        i += 1
    args = rest
    # no --home: a throwaway one (see the docstring) — never the user's
    scratch = None
    if home is None:
        scratch = tempfile.mkdtemp(prefix="ptydrive-home-")
        home = scratch
    try:
        lines = screen(run(args, keys, cwd=cwd, env={"HOME": home}, kitty=kitty))
    finally:
        if scratch:
            shutil.rmtree(scratch, ignore_errors=True)
    for i, line in enumerate(lines):
        if not line.strip():
            continue
        if rows is not None and i not in rows:
            continue
        if grep is not None and grep not in line:
            continue
        out.append(f"{i:2d}| {line}")
    print("\n".join(out))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
