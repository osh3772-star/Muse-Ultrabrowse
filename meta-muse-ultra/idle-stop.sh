#!/usr/bin/env bash
# meta-muse-ultra idle-stop watchdog: armed by run.sh on every L1 call.
# Sleeps IDLE_STOP_SEC, then stops the daemon only if no newer call
# refreshed .chain-state/last-used and keep mode is off.
# The shared socat relay is intentionally left running: it serves other
# instances/tools too, and stops only via an explicit stop-relay.sh run
# (changed 2026-11-26 — idle-stop used to take the relay down with it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE="$HERE/.chain-state"
IDLE="${IDLE_STOP_SEC:-600}"
export PATH="$HOME/.local/bin:$PATH"
# Sleep in the background and wait on it, so the TERM that run.sh's
# arm_idle sends on every call also ends the sleep (a foreground sleep
# was left behind as an orphan with PPID 1, one per call).
SP=""
trap '[ -n "$SP" ] && kill "$SP" 2>/dev/null; exit 0' TERM INT
sleep "$IDLE" &
SP=$!
wait "$SP"
[ -f "$STATE/keep" ] && exit 0
LAST=0
[ -f "$STATE/last-used" ] && LAST=$(cat "$STATE/last-used" 2>/dev/null || echo 0)
NOW=$(date +%s)
AGE=$(( NOW - ${LAST:-0} ))
if [ "$AGE" -ge "$(( IDLE - 2 ))" ]; then
  node "$HERE/cdp-client.mjs" --stop >/dev/null 2>&1 || true
fi
exit 0
