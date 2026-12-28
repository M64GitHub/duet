#!/usr/bin/env python3
"""A TERMINAL THAT FALLS BEHIND (s182): does a list that opens in that moment
arrive whole?

  python3 tools/term-stall.py          # exit 0 = every line arrived, ~12 s

movy sends only the rows that changed. When the terminal has not taken the last
frame yet, the next one replaces it, and the replaced one's rows count as sent:
they stayed missing until something changed them again. movy v0.4.1 sends them
again with the frame that replaces it. This stops reading the pty for a second while
`^P` opens over a moving background, reads on, and counts the list's lines.
DUET_BIN drives another build."""
import codecs
import concurrent.futures as cf
import fcntl
import os
import pty
import select
import shutil
import struct
import sys
import tempfile
import termios
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ptydrive as pd  # noqa: E402

ROWS, COLS, RUNS = 40, 150, 4
WANT = ["COPY", "PASTE OVER", "IMPORT ALL", "DUPLICATE", "CLEAR + NOTES", "ENTER runs"]


def once(_):
    home = tempfile.mkdtemp(prefix="term-stall-")
    pid, fd = pty.fork()
    if pid == 0:
        os.environ.update(TERM="xterm-256color", LINES=str(ROWS), COLUMNS=str(COLS), HOME=home)
        # the size BEFORE the start: a parent that sets it can come late (s187, 0x0)
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))
        os.chdir(pd.ROOT)
        os.execv(pd.BIN, [pd.BIN, "--page", "ins", "tests/corpus/swm/clear-sky.swm"])
    seen = ""
    dec, buf = codecs.getincrementaldecoder("utf-8")("replace"), []

    def read(t):
        end = time.time() + t
        while time.time() < end:
            if select.select([fd], [], [], 0.02)[0]:
                buf.append(dec.decode(os.read(fd, 1 << 20)))

    try:
        read(1.5)
        time.sleep(0.4)  # behind already ...
        os.write(fd, pd.keybytes("^p"))
        time.sleep(0.6)  # ... when the list opens
        read(1.2)
        seen = "".join(buf)  # before ESC: the list closes from the top down
        os.write(fd, b"\x1b")
        read(0.1)
        os.write(fd, b"qq")
        read(0.3)
    except OSError:
        pass
    os.close(fd)
    os.waitpid(pid, 0)
    shutil.rmtree(home, ignore_errors=True)
    lines = pd.screen(seen)
    return [w for w in WANT if not any(w in line for line in lines)]


if __name__ == "__main__":
    with cf.ThreadPoolExecutor(2) as ex:
        missing = list(ex.map(once, range(RUNS)))
    bad = sum(bool(m) for m in missing)
    for i, m in enumerate(missing):
        print(f"run {i + 1}: " + (f"missing {', '.join(m)}" if m else "whole"))
    print(f"{RUNS - bad} of {RUNS} whole")
    sys.exit(1 if bad else 0)
