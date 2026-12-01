#!/usr/bin/env bash
# keep-warm.sh — keep the Ultra daemon (and its Chrome) resident so no
# call pays the cold start (~6s: daemon spawn + Chrome launch).
#
# Run by the muse-ultra-keeper systemd service; can also be run by
# hand (it loops — stop the service or Ctrl-C to end it). While it
# runs it re-asserts the keep flag every cycle, so idle auto-stop
# stays off and a stopped/crashed daemon is re-warmed within one
# interval. To go back to idle behaviour: stop the keeper first,
# then `run.sh resume`.
#
# Env: UB_KEEP_WARM_INTERVAL — seconds between health checks (60).
#
# Install (systemd, this machine's layout — adjust the two paths):
#   [Service]
#   ExecStart=<ultra dir>/keep-warm.sh
#   WorkingDirectory=<ultra dir>
#   Environment=HOME=<home>
#   Restart=always
#   WantedBy=multi-user.target
# Note: the service runs as the same user as every other Ultra call;
# on this VM that is root with HOME=/home/hatch (a User= naming the
# login user fails here — systemd cannot resolve it, 217/USER).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INTERVAL="${UB_KEEP_WARM_INTERVAL:-60}"
# shellcheck source=instances.sh
source "$HERE/instances.sh"
mkdir -p "$HERE/.chain-state"
touch "$HERE/.chain-state/keep"
echo "keep-warm: resident mode on (interval ${INTERVAL}s, instances: main $UB_WARM_INSTANCES)"
while true; do
  touch "$HERE/.chain-state/keep"
  for inst in main $UB_WARM_INSTANCES; do
    (
      ub_inst_apply "$inst"
      ST=$(timeout 10 node "$HERE/cdp-client.mjs" --status 2>/dev/null || echo '{"daemon":"down"}')
      case "$ST" in
        *'"daemon":"down"'*|*'"chrome":"down"'*)
          # chrome:"down" with the daemon up still means the next call pays
          # the Chrome launch — warm forces a page open, which launches it.
          echo "keep-warm[$inst]: daemon/chrome not fully up — warming"
          "$HERE/run.sh" warm || echo "keep-warm[$inst]: warm failed, retry next cycle" >&2
          ;;
      esac
    )
  done
  sleep "$INTERVAL"
done
