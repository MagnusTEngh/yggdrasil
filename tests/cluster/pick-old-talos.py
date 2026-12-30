#!/usr/bin/env python3
"""Pick the old Talos version in the virtual machine's start menu, like a person
at the keyboard. Only for upgrade.sh.

    pick-old-talos.py <the machine's log> <QEMU's monitor socket>
"""

import socket
import sys
import time
from pathlib import Path

# Saving the state and downloading the new version come before the restart
WAIT_SECONDS = 600

# The menu lists the new version, how to reset it, and then the old version
KEYS = ("down", "down", "ret")


def starts(log: Path) -> int:
    """Return how often the machine's firmware has started a disk."""
    return log.read_bytes().count(b"BdsDxe: starting")


def main() -> int:
    """Wait for the next start and press the keys."""
    log, monitor = Path(sys.argv[1]), sys.argv[2]
    before = starts(log)
    deadline = time.monotonic() + WAIT_SECONDS
    while starts(log) == before:
        if time.monotonic() > deadline:
            print("error: the machine did not start again", file=sys.stderr)
            return 1
        time.sleep(0.1)
    # The menu shows for five seconds, and the first key stops the countdown
    time.sleep(1.5)
    with socket.socket(socket.AF_UNIX) as connection:
        connection.connect(monitor)
        for key in KEYS:
            connection.sendall(f"sendkey {key}\n".encode())
            time.sleep(0.4)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
