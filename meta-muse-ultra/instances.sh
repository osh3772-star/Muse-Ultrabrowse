#!/usr/bin/env bash
# instances.sh — parallel Ultra instances (2026-12-01).
#
# One Ultra instance = one daemon + one Chrome + one persistent profile.
# Everything that separates instances is already an environment variable
# in the harness; an instance is just a named bundle of them:
#
#   MUSE_ULTRA_STATE_DIR  socket/pid/api-key/downloads (per instance)
#   MUSE_ULTRA_PROFILE    Chrome user-data-dir (logins live here)
#   MUSE_ULTRA_CDP_PORT   Chrome remote-debugging port (pinned first)
#   UB_API_PORT            api-server port (per instance)
#
# Registry:
#   main  state ~/.local/share/muse-ultra-browser      profile <tree>/profile      cdp 19222  api 18765
#   w1    state ~/.local/share/muse-ultra-browser-w1   profile <tree>/profile-w1   cdp 19223  api 18766
#   w2    state ~/.local/share/muse-ultra-browser-w2   profile <tree>/profile-w2   cdp 19224  api 18767
#
# Sessions are per profile: an extra instance is a FRESH browser until
# you log in there (vault-login works per instance the same way).
# Parallel work suits public pages; keep logged-in sites sequential on
# the instance that owns the session — parallel bursts from one egress
# IP still look like one source to the site.
#
# Usage:
#   instances.sh list              names, ports, per-instance status
#   instances.sh env  <name>       print the bundle as KEY=VALUE lines
#   instances.sh run  <name> <run.sh args...>   run.sh under the bundle
#   instances.sh api  <name>       api-server under the bundle (units use this)
# Sourced: defines UB_INSTANCES and ub_inst_vars <name>.
UB_INSTANCES="w1 w2"
# Instances the keeper keeps resident beyond main. w2 stays on-demand:
# three resident Chromes measured ~3.6GB RSS on this ~8GB VM, so the
# third instance cold-starts on first use (~8s) instead of idling warm.
UB_WARM_INSTANCES="w1"
UB_HOME="${HOME:-/home/hatch}"
UB_TREE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ub_inst_vars() { # <name> -> KEY=VALUE lines
  case "$1" in
    main) cat <<EOF
MUSE_ULTRA_STATE_DIR=$UB_HOME/.local/share/muse-ultra-browser
MUSE_ULTRA_PROFILE=$UB_TREE/profile
MUSE_ULTRA_CDP_PORT=19222
UB_API_PORT=18765
EOF
      ;;
    w1) cat <<EOF
MUSE_ULTRA_STATE_DIR=$UB_HOME/.local/share/muse-ultra-browser-w1
MUSE_ULTRA_PROFILE=$UB_TREE/profile-w1
MUSE_ULTRA_CDP_PORT=19223
UB_API_PORT=18766
EOF
      ;;
    w2) cat <<EOF
MUSE_ULTRA_STATE_DIR=$UB_HOME/.local/share/muse-ultra-browser-w2
MUSE_ULTRA_PROFILE=$UB_TREE/profile-w2
MUSE_ULTRA_CDP_PORT=19224
UB_API_PORT=18767
EOF
      ;;
    *) echo "unknown instance: $1 (main|$UB_INSTANCES)" >&2; return 1 ;;
  esac
}

ub_inst_apply() { # <name> — export the bundle into the current shell
  local kv
  while IFS= read -r kv; do
    [ -n "$kv" ] && export "$kv"
  done < <(ub_inst_vars "$1")
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  cmd="${1:-list}"; shift || true
  case "$cmd" in
    list)
      for n in main $UB_INSTANCES; do
        echo "== $n"
        ub_inst_vars "$n" | sed 's/^/  /'
        ( ub_inst_apply "$n"; timeout 8 node "$UB_TREE/cdp-client.mjs" --status 2>/dev/null | sed 's/^/  /' ) || true
      done
      ;;
    env) ub_inst_vars "${1:?instance name required}" ;;
    run)
      n="${1:?instance name required}"; shift
      ub_inst_apply "$n"
      exec "$UB_TREE/run.sh" "$@"
      ;;
    api)
      n="${1:?instance name required}"
      ub_inst_apply "$n"
      exec node "$UB_TREE/api-server.mjs"
      ;;
    *) echo "usage: instances.sh list|env <name>|run <name> <args>|api <name>" >&2; exit 2 ;;
  esac
fi
