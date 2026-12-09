"""Smoke test of pb-zig in a real terminal, against the Rust server or the Zig one.

    zig build && cargo build -p pilobolus --bin pb
    python3 zig/tools/pty_smoke.py zig-out/bin/pb-zig target/debug/pb
    python3 zig/tools/pty_smoke.py zig-out/bin/pb-zig zig-out/bin/pb-zig

Starts pb-zig in a PTY on a scratch file (it starts its own `pb --server` on a private
socket), types an edit, saves, resizes the terminal and quits. Passes when pb-zig exits
cleanly, the file holds the edit, the server confirmed the save, and the resize brought a
full redraw at the new size. The transcript tests cover what the client draws; this covers
what they cannot: the socket, raw mode, starting the server, and the poll loop.
"""

import fcntl
import os
import pty
import select
import struct
import subprocess
import sys
import tempfile
import termios
import time

ESC = b"\x1b"


def main() -> int:
    pbzig, pb = (os.path.abspath(p) for p in sys.argv[1:3])
    with tempfile.TemporaryDirectory() as tmp:
        sock = os.path.join(tmp, "s.sock")
        path = os.path.join(tmp, "notes.txt")
        with open(path, "w") as f:
            f.write("hello\nworld 日本\n")

        pid, fd = pty.fork()
        if pid == 0:
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 8, 40, 0, 0))
            os.execv(pbzig, [pbzig, "--socket", sock, "--server-exe", pb, path])

        out = bytearray()

        def pump(secs: float) -> None:
            end = time.time() + secs
            while time.time() < end:
                ready, _, _ = select.select([fd], [], [], 0.05)
                if not ready:
                    continue
                try:
                    data = os.read(fd, 65536)
                except OSError:
                    return
                if not data:
                    return
                out.extend(data)

        try:
            pump(1.5)
            # Insert, leave insert mode (a lone ESC in its own read), move down, save.
            for keys in [b"i", b"Zig ", ESC, b"j", b"\x13"]:
                os.write(fd, keys)
                pump(0.4)
            resize_at = len(out)
            fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 6, 30, 0, 0))
            pump(0.5)
            os.write(fd, b"\x11")  # Ctrl+Q
            pump(1.0)
            _, status = os.waitpid(pid, 0)
        finally:
            subprocess.run(["pkill", "-f", sock], check=False)

        with open(path) as f:
            text = f.read()
        after_resize = bytes(out[resize_at:])
        checks = {
            "pb-zig exited with 0": os.waitstatus_to_exitcode(status) == 0,
            "the file holds the edit": text == "Zig hello\nworld 日本\n",
            "the server confirmed the save": b"written notes.txt" in out,
            "the resize redrew everything": ESC + b"[2J" in after_resize,
            "the new statusline is on row 6": ESC + b"[6;1H" in after_resize,
            "the terminal was restored": out.endswith(ESC + b"[?1049l"),
        }
    for name, ok in checks.items():
        print(("ok   " if ok else "FAIL ") + name)
    return 0 if all(checks.values()) else 1


if __name__ == "__main__":
    sys.exit(main())
