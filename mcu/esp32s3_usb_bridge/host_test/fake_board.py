#!/usr/bin/env python3
"""Fake ESP32-S3 bridge on a pty, used by host_test/test_espkeys.sh.

Prints the pty slave device path on stdout (flush), then behaves like the
firmware: log spam on the link plus "\nACK: <canonical body>\n" per command.
The canonicalisation mirrors main/cmd_parser.c:cmd_ack_text().
"""
import os
import pty
import select
import sys
import time

NAMES = ["b", "y", "select", "start", "up", "down", "left", "right",
         "a", "x", "l", "r"]
ALIAS = {"enter": "start"}


def canonical(cmd: str):
    t = cmd.split()
    if not t:
        return None
    c = t[0].lower()
    if c == "ping":
        return "PONG"
    if c == "clear":
        return "CLEAR"
    if c == "status":
        return ("STATUS tx=0x020 src=0x020 synth=0x020 hid=on frames=42 "
                "hist=A520007A/A500005A/A500005A/A500005A")
    if c == "btn":
        if len(t) != 2:
            return "ERR BTN needs a 12-bit hex value, e.g. BTN 020"
        try:
            v = int(t[1], 16)
        except ValueError:
            return "ERR BTN: bad hex value"
        if v > 0xFFF:
            return "ERR BTN: bad hex value"
        return "BTN 0x%03X" % v
    if c == "hid":
        if len(t) != 2 or t[1].lower() not in ("on", "off"):
            return "ERR HID: expected ON or OFF"
        return "HID " + t[1].upper()
    if c == "press":
        if len(t) < 2:
            return "ERR PRESS needs a button"
        step = parse_step(t[1])
        if not step:
            return "ERR unknown button '%s'" % t[1]
        name, ms = step
        if len(t) > 2:
            ms = int(t[2])
        return "PRESS %s %u" % (name, ms)
    if c == "seq":
        steps = []
        for tok in t[1:]:
            st = parse_step(tok)
            if not st:
                return "ERR unknown button '%s'" % tok
            steps.append("%s:%u" % st)
        return "SEQ " + " ".join(steps)
    return "ERR unknown command '%s'" % t[0]


def parse_step(tok):
    ms = 150
    name = tok
    if ":" in tok:
        name, _, m = tok.partition(":")
        ms = int(m) if m.isdigit() else 0
    name = ALIAS.get(name.lower(), name.lower())
    if name not in NAMES:
        return None
    return (name, ms)


def main() -> int:
    master, slave = pty.openpty()
    name = os.ttyname(slave)
    print(name, flush=True)

    buf = b""
    last_spam = 0.0
    deadline = time.time() + 120

    while time.time() < deadline:
        r, _, _ = select.select([master], [], [], 0.05)
        if not r:
            continue
        try:
            data = os.read(master, 4096)
        except OSError:
            return 0
        if not data:
            return 0
        buf += data
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            cmd = line.replace(b"\r", b"").decode("ascii", "replace").strip()
            if not cmd:
                continue
            if cmd.upper() == "QUIT":
                return 0
            if cmd.upper() == "SILENT":
                continue          # emulate a firmware that never answers
            body = canonical(cmd)
            # Log spam before the reply, like the real firmware.
            os.write(master, b"I (8301) bridge: link --, buttons=0x020, synth=0x020, hid=on, usb_devices=0\n")
            os.write(master, ("\nACK: %s\n" % body).encode())

        if time.time() - last_spam > 0.2:
            os.write(master, b"I (9000) bridge: heartbeat\n")
            last_spam = time.time()

    return 0


if __name__ == "__main__":
    sys.exit(main())
