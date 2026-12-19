"""Holds a pseudo-terminal for module_logic.sh's tty cases.

A child process (sleep) runs with the pty as its controlling terminal, so
`ps -o tty= -p <child>` names it, as for a Rex pane. Modes:
  read     copies everything written to the pty into CAPTURE;
  stopped  stops the pty's output as Ctrl-S does, and fills its output queue.
Writes the child's pid to INFO (via a rename, so it is never read half written),
then waits until it gets SIGTERM or 60 s pass, and kills the child.

usage: module_pty.py read|stopped INFO CAPTURE
"""
import fcntl
import os
import pty
import select
import signal
import subprocess
import sys
import termios
import time

mode, info, capture = sys.argv[1], sys.argv[2], sys.argv[3]
master, slave = pty.openpty()


def own_tty():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)


child = subprocess.Popen(["sleep", "60"], stdin=slave, stdout=slave, stderr=slave,
                         preexec_fn=own_tty, close_fds=True)


def stop(*_):
    child.kill()
    sys.exit(0)


signal.signal(signal.SIGTERM, stop)

if mode == "stopped":
    attrs = termios.tcgetattr(slave)
    attrs[0] |= termios.IXON
    termios.tcsetattr(slave, termios.TCSANOW, attrs)
    os.write(master, b"\x13")  # Ctrl-S typed in the pane
    fl = fcntl.fcntl(slave, fcntl.F_GETFL)
    fcntl.fcntl(slave, fcntl.F_SETFL, fl | os.O_NONBLOCK)
    try:
        while True:
            os.write(slave, b"q" * 64)  # the program's own output, now held
    except BlockingIOError:
        pass

with open(info + ".tmp", "w") as f:
    f.write("%d\n" % child.pid)
os.rename(info + ".tmp", info)

deadline = time.time() + 60
with open(capture, "ab", buffering=0) as out:
    while time.time() < deadline:
        if mode == "read":
            ready, _, _ = select.select([master], [], [], 0.2)
            if ready:
                try:
                    out.write(os.read(master, 65536))
                except OSError:
                    break
        else:
            time.sleep(0.2)
stop()
