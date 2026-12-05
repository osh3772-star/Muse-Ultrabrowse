#!/usr/bin/env bash
# watch-units.sh — Ultra systemd units watchdog (hook poll script).
#
# Entered through ~/hooks/scripts/ultra-units-watch.sh, which sources
# the hook runtime (silent/wake/log) and then sources this file, so
# those functions are available here. Poll cadence: 5 minutes.
#
# Healthy (all unit files present, all services active) -> silent.
# Anything missing/inactive -> run heal-units.sh directly (no agent
# involved in the repair). A successful heal is only logged, never
# reported (user 2026-12-02: failures only). The worker wakes solely
# for a FAILED heal, to report the failure. A dry run never heals;
# it only reports the decision it would take.
UNITS="muse-ultra-keeper.service muse-ultra-tunnel.service muse-ultra-api.service muse-ultra-api-w1.service muse-ultra-api-w2.service"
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
    HEALED*) log "healed" "{\"output\":\"$OUT\"}"
             silent "ultra units healed (success reports off — user 2026-12-02)" '{}' ;;
    OK)      silent "ultra units recovered before heal ran" '{}' ;;
    *)       wake "ultra units heal failed" "{\"output\":\"$OUT\",\"missing\":\"${missing# }\"}" ;;
  esac
fi
