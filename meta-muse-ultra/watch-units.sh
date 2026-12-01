#!/usr/bin/env bash
# watch-units.sh — Ultra systemd units watchdog (hook poll script).
#
# Entered through ~/hooks/scripts/ultra-units-watch.sh, which sources
# the hook runtime (silent/wake/log) and then sources this file, so
# those functions are available here. Poll cadence: 5 minutes.
#
# Healthy (all unit files present, all services active) -> silent.
# Anything missing/inactive -> run heal-units.sh directly (no agent
# involved in the repair) and wake the worker only to REPORT the
# outcome: HEALED -> wake with what was restored; FAILED -> wake
# with the failure. A dry run never heals; it only reports the
# decision it would take.
UNITS="muse-ultra-keeper.service muse-ultra-api.service muse-ultra-api-w1.service muse-ultra-api-w2.service"
HEAL=/home/hatch/workspace/muse-ultra-browser-build/meta-muse-ultra/heal-units.sh

missing=""
for u in $UNITS; do
  if [ ! -f "/etc/systemd/system/$u" ]; then
    missing="$missing $u(file)"
  elif ! systemctl is-active --quiet "$u" 2>/dev/null; then
    missing="$missing $u(inactive)"
  fi
done

if [ -z "$missing" ]; then
  silent "ultra units healthy" '{}'
elif [ "${HATCH_HOOK_DRY_RUN:-0}" = "1" ]; then
  wake "ultra units unhealthy (dry run — heal skipped)" "{\"missing\":\"${missing# }\"}"
else
  OUT=$(bash "$HEAL" 2>&1 || true)
  case "$OUT" in
    HEALED*) wake "ultra units healed" "{\"output\":\"$OUT\"}" ;;
    OK)      silent "ultra units recovered before heal ran" '{}' ;;
    *)       wake "ultra units heal failed" "{\"output\":\"$OUT\",\"missing\":\"${missing# }\"}" ;;
  esac
fi
