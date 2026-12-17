#!/usr/bin/env bash
# Muse Ultra Browser chain entry — agent-first contract (2026-11-24 redesign).
#   chain.sh read <url>   classification R (public, read-only): L0 fetch -> L1
#   chain.sh open <url>   classification V (render/JS needed): L1 only
# Output contract (token-lean, machine-readable):
#   success: winning lane's body + ONE final line, exit 0
#   failure: ONE final line only (no bodies from failed lanes), exit 3 (= descend to L2)
#   final line: %%CHAIN%% final lane=<..> status=<..> code=<..> path=<L0:F-IP>L1:ok> elapsed_s=<n>
# Login-required work does NOT enter this chain (H255 agent-browser rule).
# Per-domain route cache hints skip lanes that recently failed for that domain.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Argument contract (2026-12-03, adopted from pickle-ultra-browser
# P-71): exactly <mode> <url>, mode read|open, URL never dash-leading.
# Anything else is refused with one line + exit 2 BEFORE the first
# lane — an unknown mode used to fall through to the read path, a
# third argument was silently dropped, and a dash-arg became the URL.
# Callers that need options (--lean/--fp) call run.sh directly.
if [ $# -ne 2 ] || [ -z "${1:-}" ] || [ -z "${2:-}" ]; then
  echo "usage: chain.sh read|open <url>" >&2; exit 2
fi
MODE="$1"; URL="$2"
case "$MODE" in
  read|open) ;;
  *) echo "chain.sh: unknown mode: $MODE (read|open only; options belong to run.sh)" >&2; exit 2 ;;
esac
case "$URL" in
  -*) echo "chain.sh: url must not start with '-': $URL" >&2; exit 2 ;;
esac
DOMAIN=$(python3 -c 'import sys; from urllib.parse import urlparse; print((urlparse(sys.argv[1]).hostname or "").lower())' "$URL")
# Vault-aware routing (2026-11-28, adopted from pickle-ultra-browser): if
# agent-vault holds a credential for this host, a login wall (F-AUTH) is
# routed to this harness's own vault-login.mjs (exit 5) instead of L2.
# Metadata only — vault-match.py never touches a value.
VAULT_ENTRY=$(python3 "$HERE/vault-match.py" "$DOMAIN" 2>/dev/null || true)
CACHE=$(python3 "$HERE/routecache.py" get "$DOMAIN" 2>/dev/null || echo "l0=- l1=-")
L0C=$(echo "$CACHE" | sed -n 's/.*l0=\([^ ]*\).*/\1/p')
L1C=$(echo "$CACHE" | sed -n 's/.*l1=\([^ ]*\).*/\1/p')
# fast.mjs hands a read over with its own start time, so elapsed_s still
# counts from the caller's request (2026-12 round 3).
START=${UB_CHAIN_START:-$(date +%s.%N)}
elapsed() { awk -v s="$START" -v e="$(date +%s.%N)" 'BEGIN{printf "%.1f", e-s}'; }
T0=$(mktemp /tmp/meta-muse-ultra-chain-l0-XXXXXX.txt)
T1=$(mktemp /tmp/meta-muse-ultra-chain-l1-XXXXXX.txt)
trap 'rm -f "$T0" "$T1"' EXIT
field() { grep '^%%CHAIN%%' "$1" 2>/dev/null | tail -1 | sed -n "s/.* $2=\([^ ]*\).*/\1/p"; }
body() { grep -v '^%%CHAIN%%' "$1"; }
setcache() { python3 "$HERE/routecache.py" set "$DOMAIN" "$1" "$2" >/dev/null 2>&1; }
# Auto vault-login (2026-11-29, adopted from pickle-ultra-browser): with
# UB_AUTO_LOGIN=1 (alias MUSE_ULTRA_AUTO_LOGIN), an F-AUTH wall with a
# vault entry is not just reported — chain runs vault-login itself and
# retries the lane once. Success is vault-login's own positive judgement
# (logged_in / already_signed_in); anything else falls through to the
# exit-5 handoff unchanged. Opt-in: the default stays report-only.
AUTO_LOGIN="${UB_AUTO_LOGIN:-${MUSE_ULTRA_AUTO_LOGIN:-0}}"
try_auto_login() {
  [ "$AUTO_LOGIN" = "1" ] && [ -n "$VAULT_ENTRY" ] || return 1
  local out st
  out=$(timeout "${UB_AUTO_LOGIN_TIMEOUT:-150}" node "$HERE/vault-login.mjs" "$URL" "$VAULT_ENTRY" --site "$DOMAIN" 2>/dev/null) || return 1
  st=$(printf '%s' "$out" | sed -n 's/.*"status":"\([^"]*\)".*/\1/p' | head -1)
  [ "$st" = "logged_in" ] || [ "$st" = "already_signed_in" ]
}
fin() { # lane status code path exitcode
  # Handoff contract (2026-11-27 audit fix, MUSE-010): exit 3 means "L2
  # handoff REQUIRED", never "L2 succeeded" — say so in the line itself.
  # Exit 5 (2026-11-28): F-AUTH and the vault holds a credential for this
  # host — the handoff target is this harness's vault-login, not L2.
  # Exit 1 with F-DETECT: our own detector failed; that is a hard local
  # failure (next_action=none), never a handoff and never cached.
  if [ "$5" = "3" ]; then
    echo "%%CHAIN%% final lane=$1 status=$2 code=$3 path=$4 elapsed_s=$(elapsed) next_action=L2${FINAL_EXTRA:-} handoff_completed=false"
  elif [ "$5" = "5" ]; then
    echo "%%CHAIN%% final lane=$1 status=$2 code=$3 path=$4 elapsed_s=$(elapsed) next_action=vault-login vault=$VAULT_ENTRY handoff_completed=false"
  elif [ "$3" = "F-DETECT" ] || [ "$5" = "1" ]; then
    echo "%%CHAIN%% final lane=$1 status=$2 code=$3 path=$4 elapsed_s=$(elapsed) next_action=${NEXT_ACTION:-none}${FINAL_EXTRA:-} handoff_completed=false"
  else
    echo "%%CHAIN%% final lane=$1 status=$2 code=$3 path=$4 elapsed_s=$(elapsed)"
  fi
  exit "$5"
}
# Terminal answers (2026-12 fix). F-HTTP 404/410 means the URL does not
# exist: no other lane or an L2 handoff can change that, so the chain stops
# with exit 1 / next_action=none. F-TYPE means the body is not a page (the
# ctype= field names it; a PDF goes to pdf.sh). F-SETUP means L1 could not
# start its browser here: a local problem, reported as such. None of the
# three is cached — they are facts about one URL or about this machine,
# not about the domain's route.
terminal_http() { # file -> 0 when the lane's http= is 404 or 410
  case "$(field "$1" http)" in 404|410) return 0 ;; esac
  return 1
}
# Overall budget (MUSE-009, proportional form): per-lane timeouts already
# bound a normal run (L0 20s + L1 60s + one in-lane retry) well under the
# documented 5 minutes; this guard only stops pathological stacks (slow
# daemon starts, retries) from drifting past it. CHAIN_BUDGET_S overrides.
BUDGET="${CHAIN_BUDGET_S:-300}"
over_budget() { awk -v e="$(elapsed)" -v b="$BUDGET" 'BEGIN{exit !(e+0 > b+0)}'; }

if [ "$MODE" = "open" ]; then
  "$HERE/run.sh" open "$URL" > "$T1" 2>/dev/null
  ST=$(field "$T1" status); CODE=$(field "$T1" code)
  if [ "$ST" = "ok" ]; then
    setcache l1 ok
    body "$T1"
    fin L1 ok - "L1:ok" 0
  fi
  if [ "$CODE" = "F-DETECT" ]; then
    fin L1 fail F-DETECT "L1:F-DETECT" 1
  fi
  if [ "$CODE" = "F-HTTP" ] && terminal_http "$T1"; then
    FINAL_EXTRA=" http=$(field "$T1" http)"
    fin L1 fail F-HTTP "L1:F-HTTP" 1
  fi
  if [ "$CODE" = "F-SETUP" ]; then
    FINAL_EXTRA=" setup=$(field "$T1" reason)"
    fin L1 fail F-SETUP "L1:F-SETUP" 3
  fi
  if [ "$CODE" = "F-TYPE" ]; then
    CT=$(field "$T1" ctype); FINAL_EXTRA=" ctype=$CT"
    [ "$CT" = "application/pdf" ] && NEXT_ACTION=pdf.sh
    fin L1 fail F-TYPE "L1:F-TYPE" 1
  fi
  if [ "$CODE" = "F-AUTH" ] && [ -n "$VAULT_ENTRY" ]; then
    if try_auto_login; then
      "$HERE/run.sh" open "$URL" > "$T1" 2>/dev/null
      ST=$(field "$T1" status); CODE=$(field "$T1" code)
      if [ "$ST" = "ok" ]; then
        setcache l1 ok
        body "$T1"
        fin L1 ok - "L1:F-AUTH>L1:vault-login>ok" 0
      fi
    fi
    setcache l1 F-AUTH
    fin L1 fail F-AUTH "L1:F-AUTH" 5
  fi
  # F-RATE is transient (a window, not a property of the domain): the
  # ratewin store carries it, routecache must not.
  case "${CODE:-}" in F-RATE|F-HTTP) ;; *) setcache l1 "${CODE:-F-NET}" ;; esac
  NE=$(field "$T1" nav_error); [ -n "$NE" ] && FINAL_EXTRA=" nav_error=$NE"
  PS=$(field "$T1" proxy_status); [ -n "$PS" ] && FINAL_EXTRA="${FINAL_EXTRA:-} proxy_status=$PS"
  fin L1 fail "${CODE:-F-NET}" "L1:${CODE:-F-NET}" 3
fi

# --- classification R: read ---
PATHREC=""
if [ "$L0C" != "-" ] && [ "$L0C" != "ok" ]; then
  PATHREC="L0:skip($L0C)"
else
  # UB_L0_PRESET (2026-12 round 3): fast.mjs already ran the L0 fetch (the
  # same checks as fetch.sh, in process) and passes its output, so the page
  # is not fetched a second time.
  if [ -n "${UB_L0_PRESET:-}" ] && [ -f "$UB_L0_PRESET" ]; then
    cp "$UB_L0_PRESET" "$T0"
  else
    "$HERE/fetch.sh" "$URL" > "$T0" 2>/dev/null
  fi
  ST=$(field "$T0" status); CODE=$(field "$T0" code)
  if [ "$ST" = "ok" ]; then
    setcache l0 ok
    body "$T0"
    fin L0 ok - "L0:ok" 0
  fi
  # F-DETECT is our own detector failing, not a property of the domain:
  # never cache it (it would poison the route for a healthy detector).
  # F-RATE is likewise transient — ratewin.py carries the window instead.
  if [ "${CODE:-}" = "F-HTTP" ] && terminal_http "$T0"; then
    FINAL_EXTRA=" http=$(field "$T0" http)"
    fin L0 fail F-HTTP "L0:F-HTTP" 1
  fi
  # L0 refused because the host's rate window is still open (nothing was
  # sent): going on to L1 would send the request anyway, from a heavier
  # lane. Stop and say when to come back.
  if [ "${CODE:-}" = "F-RATE" ] && [ "$(field "$T0" not_sent)" = "1" ]; then
    FINAL_EXTRA=" rate_window_ms=$(field "$T0" rate_window_ms)"
    NEXT_ACTION=retry_later
    fin L0 fail F-RATE "L0:F-RATE(not_sent)" 1
  fi
  if [ "${CODE:-}" = "F-TYPE" ]; then
    CT=$(field "$T0" ctype)
    FINAL_EXTRA=" ctype=$CT"
    [ "$CT" = "application/pdf" ] && NEXT_ACTION=pdf.sh
    fin L0 fail F-TYPE "L0:F-TYPE" 1
  fi
  # F-HTTP (other statuses) is an answer about one URL, not the domain:
  # L1 still gets its try, but the route cache must not learn it.
  case "${CODE:-}" in F-DETECT|F-RATE|F-HTTP) ;; *) setcache l0 "${CODE:-F-NET}" ;; esac
  PATHREC="L0:${CODE:-F-NET}"
  # F-PROXY (2026-12-17): the egress proxy refused the domain. L1's
  # Chrome goes out through the same proxy (ub-config.sh gives both lanes
  # UB_PROXY), so starting a browser only repeats the refusal: hand to L2,
  # which runs elsewhere. UB_L1_AFTER_PROXY=1 tries L1 anyway, for setups
  # where Chrome has its own way out.
  if [ "${CODE:-}" = "F-PROXY" ] && [ "${UB_L1_AFTER_PROXY:-0}" != "1" ]; then
    PS=$(field "$T0" proxy_status); [ -n "$PS" ] && FINAL_EXTRA=" proxy_status=$PS"
    fin L0 fail F-PROXY "L0:F-PROXY>L1:skip(F-PROXY)" 3
  fi
fi

if [ "$L1C" = "F-IP" ] || [ "$L1C" = "F-BOT" ]; then
  fin none fail "$L1C" "$PATHREC>L1:skip($L1C)" 3
fi
# A proxy refusal remembered for either lane (60s) skips L1 the same way,
# but only while L0 was skipped too: an L0 that just went out through the
# proxy is fresher evidence than the cache.
case "$PATHREC" in L0:skip*) L0RAN=0 ;; *) L0RAN=1 ;; esac
if [ "${UB_L1_AFTER_PROXY:-0}" != "1" ] && [ "$L0RAN" = 0 ] && { [ "$L0C" = "F-PROXY" ] || [ "$L1C" = "F-PROXY" ]; }; then
  fin none fail F-PROXY "$PATHREC>L1:skip(F-PROXY)" 3
fi

if over_budget; then
  fin L1 fail F-TIMEOUT "$PATHREC>L1:skip(budget)" 3
fi

"$HERE/run.sh" read "$URL" > "$T1" 2>/dev/null
ST=$(field "$T1" status); CODE=$(field "$T1" code)
if [ "$ST" = "ok" ]; then
  setcache l1 ok
  body "$T1"
  fin L1 ok - "$PATHREC>L1:ok" 0
fi
if [ "$CODE" = "F-DETECT" ]; then
  fin L1 fail F-DETECT "$PATHREC>L1:F-DETECT" 1
fi
if [ "$CODE" = "F-HTTP" ] && terminal_http "$T1"; then
  FINAL_EXTRA=" http=$(field "$T1" http)"
  fin L1 fail F-HTTP "$PATHREC>L1:F-HTTP" 1
fi
if [ "$CODE" = "F-SETUP" ]; then
  FINAL_EXTRA=" setup=$(field "$T1" reason)"
  fin L1 fail F-SETUP "$PATHREC>L1:F-SETUP" 3
fi
# L1 opened a file, not a page (2026-12 round 2): same answer as L0's.
if [ "$CODE" = "F-TYPE" ]; then
  CT=$(field "$T1" ctype); FINAL_EXTRA=" ctype=$CT"
  [ "$CT" = "application/pdf" ] && NEXT_ACTION=pdf.sh
  fin L1 fail F-TYPE "$PATHREC>L1:F-TYPE" 1
fi
if [ "$CODE" = "F-AUTH" ] && [ -n "$VAULT_ENTRY" ]; then
  if try_auto_login; then
    "$HERE/run.sh" read "$URL" > "$T1" 2>/dev/null
    ST=$(field "$T1" status); CODE=$(field "$T1" code)
    if [ "$ST" = "ok" ]; then
      setcache l1 ok
      body "$T1"
      fin L1 ok - "$PATHREC>L1:F-AUTH>L1:vault-login>ok" 0
    fi
  fi
  setcache l1 F-AUTH
  fin L1 fail F-AUTH "$PATHREC>L1:F-AUTH" 5
fi
case "${CODE:-}" in F-RATE|F-HTTP) ;; *) setcache l1 "${CODE:-F-NET}" ;; esac
# A failed navigation names its cause (DNS, refused, proxy tunnel ...).
NE=$(field "$T1" nav_error); [ -n "$NE" ] && FINAL_EXTRA=" nav_error=$NE"
PS=$(field "$T1" proxy_status); [ -n "$PS" ] && FINAL_EXTRA="${FINAL_EXTRA:-} proxy_status=$PS"
fin L1 fail "${CODE:-F-NET}" "$PATHREC>L1:${CODE:-F-NET}" 3
