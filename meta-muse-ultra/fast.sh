#!/usr/bin/env bash
# fast.sh — client for the resident read service fast.mjs (2026-12 round 3).
#
#   fast.sh read <url>   same output and exit code as `chain.sh read <url>`
#   fast.sh start        start the service (reads start it on demand too)
#   fast.sh l0 <url>     the L0 lane alone, same output as fetch.sh <url>
#   fast.sh status       service status (JSON)
#   fast.sh stop         stop the service
#
# The service keeps connections alive and one html2text worker running,
# so a plain page is read without starting bash/python/curl per call.
# Anything L0 cannot serve goes to chain.sh unchanged (see fast.mjs).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE="${MUSE_ULTRA_STATE_DIR:-}"
if [ -z "$STATE" ]; then
  [ -f "$HERE/config.env" ] && STATE=$(set -a; . "$HERE/config.env" >/dev/null 2>&1; printf '%s' "${MUSE_ULTRA_STATE_DIR:-}")
  STATE="${STATE:-$HOME/.local/share/muse-ultra-browser}"
fi
SOCK="$STATE/fast.sock"

start_service() {
  mkdir -p "$STATE"
  # setsid -f: always fork into a new session, so the service holds none of
  # the caller's descriptors (a caller reading our stdout to EOF must not
  # wait for the service).
  ( cd "$HERE" && MUSE_ULTRA_STATE_DIR="$STATE" exec setsid -f node --use-openssl-ca "$HERE/fast.mjs" >> "$STATE/fast.log" 2>&1 < /dev/null )
  for _ in $(seq 50); do
    curl -s --max-time 1 --unix-socket "$SOCK" -o /dev/null http://ub/status 2>/dev/null && return 0
    sleep 0.1
  done
  echo "fast.sh: service did not start (see $STATE/fast.log)" >&2
  return 1
}

case "${1:-}" in
  read|l0)
    EP=$1
    if [ $# -ne 2 ] || [ -z "${2:-}" ]; then echo "usage: fast.sh $EP <url>" >&2; exit 2; fi
    URL="$2"
    case "$URL" in -*) echo "fast.sh: url must not start with '-': $URL" >&2; exit 2 ;; esac
    OUTF=$(mktemp /tmp/meta-muse-ultra-fast-XXXXXX.txt)
    trap 'rm -f "$OUTF"' EXIT
    call() { curl -sS --unix-socket "$SOCK" -G --data-urlencode "url=$URL" -o "$OUTF" -w '%header{x-ub-exit}' "http://ub/$EP" 2>/dev/null; }
    CODE=$(call) || CODE=""
    if [ -z "$CODE" ]; then
      # Not running (or a stale socket): start it and send the read once more.
      start_service || exit 3
      CODE=$(call) || CODE=""
    fi
    if [ -z "$CODE" ]; then
      echo "%%CHAIN%% final lane=L0 status=fail code=F-SETUP path=fast:unreachable elapsed_s=0.0 next_action=L2 handoff_completed=false"
      exit 3
    fi
    cat "$OUTF"
    case "$CODE" in ''|*[!0-9]*) exit 3 ;; esac
    exit "$CODE" ;;
  start)
    curl -s --max-time 1 --unix-socket "$SOCK" -o /dev/null http://ub/status 2>/dev/null && { echo "fast: already running"; exit 0; }
    start_service && echo "fast: started" ;;
  status)
    curl -s --max-time 2 --unix-socket "$SOCK" http://ub/status 2>/dev/null || { echo '{"fast":"down"}'; exit 1; } ;;
  stop)
    curl -s --max-time 2 --unix-socket "$SOCK" -X POST http://ub/stop >/dev/null 2>&1 || true
    for _ in $(seq 20); do [ -S "$SOCK" ] || break; sleep 0.1; done
    echo "fast: stopped" ;;
  *) echo "usage: fast.sh read <url> | l0 <url> | start | status | stop" >&2; exit 2 ;;
esac
