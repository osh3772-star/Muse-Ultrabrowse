#!/usr/bin/env python3
"""ratewin.py — per-host rate-limit window store (2026-11-29, adopted from
pickle-ultra-browser's ratewin.py, simplified: fixed windows only, no
EWMA learning — pacing state, not a verdict source).

When a lane classifies a response F-RATE it notes a window for the host:
until <now + window>. Later L0 fetches check the window first — a short
remaining wait is slept off (rate_cooldown), a long one makes fetch.sh
refuse with F-RATE without sending (rate_window_ms=<left> not_sent=1;
UB_RATE_IGNORE_WINDOW=1 sends anyway). A successful fetch clears the
window.

Store: .chain-state/rate-window.json next to the other chain state,
0600, flock-guarded; a corrupt file is moved aside, never trusted.

Usage:
  ratewin.py note <host> <ms>   set/refresh the host's window
  ratewin.py check <host>       print remaining ms (0 = no window)
  ratewin.py ok <host>          clear the host's window
"""
import fcntl
import json
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
STORE = os.path.join(HERE, ".chain-state", "rate-window.json")
MAX_WINDOW_MS = 3600_000  # never honour a window longer than an hour


def _load(f):
    f.seek(0)
    raw = f.read()
    if not raw.strip():
        return {}  # freshly created store — empty is not corrupt
    try:
        data = json.loads(raw)
        return data if isinstance(data, dict) else {}
    except ValueError:
        try:
            os.replace(STORE, STORE + ".corrupt")
        except OSError:
            pass
        return {}


def _save(f, data):
    f.seek(0)
    f.truncate()
    json.dump(data, f)
    f.flush()
    os.fsync(f.fileno())


def main(argv):
    if len(argv) < 3:
        print("usage: ratewin.py note|check|ok <host> [ms]", file=sys.stderr)
        return 2
    cmd, host = argv[1], argv[2].lower().strip(".")
    if not host:
        return 2
    os.makedirs(os.path.dirname(STORE), mode=0o700, exist_ok=True)
    fd = os.open(STORE, os.O_RDWR | os.O_CREAT, 0o600)
    with os.fdopen(fd, "r+") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        data = _load(f)
        now = int(time.time() * 1000)
        if cmd == "note":
            try:
                ms = int(argv[3])
            except (IndexError, ValueError):
                return 2
            ms = max(0, min(ms, MAX_WINDOW_MS))
            data[host] = now + ms
            _save(f, data)
            return 0
        if cmd == "check":
            until = data.get(host)
            if isinstance(until, (int, float)) and until > now:
                print(int(until - now))
            else:
                print(0)
            return 0
        if cmd == "ok":
            if host in data:
                del data[host]
                _save(f, data)
            return 0
    print("usage: ratewin.py note|check|ok <host> [ms]", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
