# ub-config.sh — shared environment resolution for meta-muse-ultra.
# Sourced by run.sh, chrome-wrapper.sh, ensure-nssdb.sh, fetch.sh and
# stop-relay.sh. Every machine-specific value (Chromium binary, egress
# proxy, proxy CA / NSS DB, state/profile directories) is resolved here
# from configuration with portable defaults, so the same tree runs on
# another Muse instance without code edits. Per-instance overrides live
# in config.env next to this file (see config.env.example).
# shellcheck shell=bash

# Directory containing this file (the meta-muse-ultra tree).
UB_HOME="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Per-instance config (optional). run.sh sources it before us already;
# sourcing twice is harmless (plain assignments).
if [ -f "$UB_HOME/config.env" ]; then
  set -a; . "$UB_HOME/config.env"; set +a
fi

# --- directories -----------------------------------------------------------
# State dir (daemon socket/pid/logs). Override: MUSE_ULTRA_STATE_DIR.
MUSE_ULTRA_STATE_DIR="${MUSE_ULTRA_STATE_DIR:-$HOME/.local/share/muse-ultra-browser}"
# Browser profile (logins live here). Default: <tree>/profile.
MUSE_ULTRA_PROFILE="${MUSE_ULTRA_PROFILE:-$UB_HOME/profile}"
# HOME given to the Chrome process (holds the NSS DB under .pki/nssdb).
MUSE_ULTRA_CHROME_HOME="${MUSE_ULTRA_CHROME_HOME:-$UB_HOME/chrome-home}"
export MUSE_ULTRA_STATE_DIR MUSE_ULTRA_PROFILE MUSE_ULTRA_CHROME_HOME

# --- egress proxy ----------------------------------------------------------
# UB_PROXY (explicit, historic name) > MUSE_ULTRA_PROXY (config.env) >
# HTTPS_PROXY / https_proxy (standard environment) > empty = direct.
UB_PROXY="${UB_PROXY:-${MUSE_ULTRA_PROXY:-${HTTPS_PROXY:-${https_proxy:-}}}}"
export UB_PROXY
# Host/port parsed out of the proxy URL (userinfo stripped) for the relay.
UB_PROXY_HOST=""; UB_PROXY_PORT=""
if [ -n "$UB_PROXY" ]; then
  _ub_hp="${UB_PROXY#*://}"; _ub_hp="${_ub_hp##*@}"; _ub_hp="${_ub_hp%%/*}"
  UB_PROXY_HOST="${_ub_hp%:*}"; UB_PROXY_PORT="${_ub_hp##*:}"
  if [ "$UB_PROXY_PORT" = "$UB_PROXY_HOST" ]; then
    case "$UB_PROXY" in https://*) UB_PROXY_PORT=443 ;; *) UB_PROXY_PORT=80 ;; esac
  fi
  unset _ub_hp
fi
export UB_PROXY_HOST UB_PROXY_PORT
# Proxy URL safe to hand to Chrome's --proxy-server: embedded credentials
# are stripped (headless Chrome cannot answer proxy auth prompts).
UB_PROXY_FOR_CHROME=""
if [ -n "$UB_PROXY" ]; then
  case "$UB_PROXY" in
    *://*@*) UB_PROXY_FOR_CHROME="${UB_PROXY%%://*}://${UB_PROXY_HOST}:${UB_PROXY_PORT}" ;;
    *) UB_PROXY_FOR_CHROME="$UB_PROXY" ;;
  esac
  # Chrome knows socks5:// (names go to the proxy) but not curl's
  # socks5h:// / socks4a:// spellings, which it would reject.
  case "$UB_PROXY_FOR_CHROME" in
    socks5h://*) UB_PROXY_FOR_CHROME="socks5://${UB_PROXY_FOR_CHROME#*://}" ;;
    socks4a://*) UB_PROXY_FOR_CHROME="socks4://${UB_PROXY_FOR_CHROME#*://}" ;;
  esac
fi
export UB_PROXY_FOR_CHROME
# Proxy URL for curl (2026-12 fix). With socks5:// curl resolves the
# target's name LOCALLY and sends only the IP; on hosts whose resolver
# answers fake addresses (198.18.0.0/15 behind a tunnel) every L0 fetch
# then timed out, while Chrome (which sends names over SOCKS5) worked.
# socks5h:// / socks4a:// make curl send the name to the proxy, which is
# what a SOCKS proxy in front of the network expects.
UB_PROXY_FOR_CURL="$UB_PROXY"
case "$UB_PROXY" in
  socks5://*|SOCKS5://*) UB_PROXY_FOR_CURL="socks5h://${UB_PROXY#*://}" ;;
  socks4://*|SOCKS4://*) UB_PROXY_FOR_CURL="socks4a://${UB_PROXY#*://}" ;;
esac
export UB_PROXY_FOR_CURL

# Local socat relay in front of the proxy. Some sandboxes refuse Chrome's
# own CONNECT while letting other processes through; the relay hides the
# process identity (the traffic still goes through the same proxy).
# MUSE_ULTRA_RELAY: auto (default — relay only when a non-local proxy is
# configured and socat exists) | 1 (force) | 0 (never, use proxy directly).
MUSE_ULTRA_RELAY="${MUSE_ULTRA_RELAY:-auto}"
UB_RELAY_PORT="${UB_RELAY_PORT:-18080}"
export MUSE_ULTRA_RELAY UB_RELAY_PORT

ub_relay_wanted() {
  [ -n "$UB_PROXY" ] || return 1
  case "$MUSE_ULTRA_RELAY" in
    0|off|no) return 1 ;;
    1|on|yes) command -v socat >/dev/null 2>&1 ;;
    *) case "$UB_PROXY_HOST" in
         ""|127.0.0.1|localhost|::1) return 1 ;;
         *) command -v socat >/dev/null 2>&1 ;;
       esac ;;
  esac
}

# --- proxy CA / NSS --------------------------------------------------------
# UB_PROXY_CA (config) > HATCH_EGRESS_CA (historic env) > the Hatch sandbox
# CA path when it exists on this machine. Empty result = no proxy CA
# configured: the NSS preparation step is skipped entirely.
# UB_PROXY_CA=none forces "no CA" (also disables the auto-detection).
UB_PROXY_CA="${UB_PROXY_CA:-${HATCH_EGRESS_CA:-}}"
if [ "$UB_PROXY_CA" = "none" ]; then
  UB_PROXY_CA=""
elif [ -z "$UB_PROXY_CA" ] && [ -f /usr/local/share/ca-certificates/hatch-egress-ca.crt ]; then
  UB_PROXY_CA=/usr/local/share/ca-certificates/hatch-egress-ca.crt
fi
export UB_PROXY_CA
UB_NSSDB_DIR="$MUSE_ULTRA_CHROME_HOME/.pki/nssdb"
UB_NSSDB_NICK="${UB_NSSDB_NICK:-hatch-egress}"
export UB_NSSDB_DIR UB_NSSDB_NICK

# --- Chromium binary -------------------------------------------------------
# MUSE_ULTRA_CHROME / CHROME_BIN (explicit) > Playwright browser cache
# (newest chromium-* revision; PLAYWRIGHT_BROWSERS_PATH honored) >
# PATH (google-chrome-stable, google-chrome, chromium, chromium-browser).
# Prints the resolved path on stdout. On failure prints what was tried to
# stderr and returns 1 — callers fail with that message, not a crash.
ub_resolve_chrome() {
  local c d root
  for c in "${MUSE_ULTRA_CHROME:-}" "${CHROME_BIN:-}"; do
    if [ -n "$c" ] && [ -x "$c" ]; then printf '%s\n' "$c"; return 0; fi
  done
  local roots=()
  [ -n "${PLAYWRIGHT_BROWSERS_PATH:-}" ] && roots+=("$PLAYWRIGHT_BROWSERS_PATH")
  roots+=("$HOME/.cache/ms-playwright")
  for root in "${roots[@]}"; do
    [ -d "$root" ] || continue
    c=$(ls -d "$root"/chromium-*/chrome-linux*/chrome "$root"/chromium-*/chrome-mac*/Chromium.app/Contents/MacOS/Chromium 2>/dev/null | sort -V | tail -1)
    if [ -n "$c" ] && [ -x "$c" ]; then printf '%s\n' "$c"; return 0; fi
    c=$(ls -d "$root"/chromium_headless_shell-*/chrome-linux*/headless_shell 2>/dev/null | sort -V | tail -1)
    if [ -n "$c" ] && [ -x "$c" ]; then printf '%s\n' "$c"; return 0; fi
  done
  for c in google-chrome-stable google-chrome chromium chromium-browser chrome; do
    if command -v "$c" >/dev/null 2>&1; then command -v "$c"; return 0; fi
  done
  {
    echo "ub-config: no Chromium binary found. Tried:"
    echo "  - \$MUSE_ULTRA_CHROME / \$CHROME_BIN (unset or not executable)"
    echo "  - Playwright cache: ${roots[*]} (no chromium-*/chrome-linux*/chrome)"
    echo "  - PATH: google-chrome-stable google-chrome chromium chromium-browser chrome"
    echo "Fix: install Chromium (e.g. 'npx playwright install chromium') or set"
    echo "MUSE_ULTRA_CHROME=/path/to/chrome in config.env."
  } >&2
  return 1
}

# Full version of a Chromium binary ("159.0.8154.6"); empty on failure.
ub_chrome_full_version() {
  # Cached (2026-11-29, adopted from pickle-ultra-browser's cold-start
  # cuts): the wrapper runs this on EVERY Chrome launch and a --version
  # spawn costs ~70ms. The cache key is the binary's path|mtime:size, so
  # a rebuilt/replaced binary misses and is re-asked; a failed answer is
  # never cached.
  local bin="$1" cdir cfile key cur v
  cdir="${MUSE_ULTRA_STATE_DIR:-$HOME/.local/share/muse-ultra-browser}"
  cfile="$cdir/chrome-version"
  key="$bin|$(stat -c '%Y:%s' "$bin" 2>/dev/null || echo '?')"
  if [ -f "$cfile" ]; then
    cur=$(sed -n '2p' "$cfile" 2>/dev/null)
    if [ "$cur" = "$key" ]; then sed -n '1p' "$cfile"; return 0; fi
  fi
  v=$("$bin" --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+){3}' | head -1)
  [ -n "$v" ] || return 1
  mkdir -p "$cdir" 2>/dev/null
  printf '%s\n%s\n' "$v" "$key" > "$cfile.tmp-$$" 2>/dev/null && mv "$cfile.tmp-$$" "$cfile" 2>/dev/null
  printf '%s\n' "$v"
}

# --- proxy refusal: F-PROXY (2026-12-17) -----------------------------------
# The egress proxy itself refused the connection: an allowlist or policy
# turned the domain away (CONNECT answered 403), or the proxy wants
# credentials (407). That used to read as F-NET, the same as a dead
# network, so the cause took a manual look. A proxy that answers CONNECT
# with 5xx did try and failed upstream (DNS, refused, timeout): that stays
# F-NET, with proxy_status= naming the answer.
# ub_proxy_verdict <curl rc> <%{http_connect}> <curl stderr file>
#   prints "<code> <proxy_status>" and returns 0 when the proxy answered;
#   returns 1 (prints nothing) when curl's failure says nothing about it.
ub_proxy_verdict() {
  local rc="$1" pc="${2:-000}" err="${3:-}"
  case "$pc" in
    4[0-9][0-9]) echo "F-PROXY $pc"; return 0 ;;
    5[0-9][0-9]) echo "F-NET $pc"; return 0 ;;
  esac
  # curl 97 = proxy handshake failed. SOCKS5 reply 2 is "connection not
  # allowed by ruleset", the socks form of an allowlist refusal; every
  # other reply (host unreachable, refused ...) is the network.
  if [ "$rc" = 97 ] && [ -n "$err" ] && grep -qE "SOCKS5 connection to .*\(2\)" "$err" 2>/dev/null; then
    echo "F-PROXY socks5:2"; return 0
  fi
  return 1
}
# ub_proxy_probe <url> — the browser lanes only see Chrome's
# net::ERR_TUNNEL_CONNECTION_FAILED, which covers every non-200 CONNECT
# answer. Ask the proxy once more (CONNECT only, nothing reaches the site)
# and print what it answered: 403, 407, 502 ..., socks5:<reply>, 200, or
# nothing when there is no proxy for this URL or it cannot be asked.
ub_proxy_probe() {
  local p="${UB_PROXY_FOR_CURL:-$UB_PROXY}"
  [ -n "$p" ] || return 1
  python3 "$HERE/proxyprobe.py" "$p" "$1" "${UB_PROXY_PROBE_TIMEOUT:-3}" 2>/dev/null
}
# ub_nav_proxy_verdict <nav_error> <url> — maps a browser navigation error
# to "<code> <proxy_status>" (same output as ub_proxy_verdict), or returns 1
# when the error is not about the proxy.
ub_nav_proxy_verdict() {
  local ne="$1" st=""
  case "$ne" in
    net::ERR_TUNNEL_CONNECTION_FAILED|net::ERR_PROXY_AUTH_REQUESTED|net::ERR_PROXY_AUTH_UNSUPPORTED|net::ERR_PROXY_AUTH_REQUESTED_WITH_NO_CONNECTION|net::ERR_SOCKS_CONNECTION_FAILED) ;;
    *) return 1 ;;
  esac
  st=$(ub_proxy_probe "$2" || true)
  case "$st" in
    4[0-9][0-9]|socks5:2) echo "F-PROXY $st"; return 0 ;;
    5[0-9][0-9]|socks5:*) echo "F-NET $st"; return 0 ;;
  esac
  # The probe could not say (no proxy configured here, the refusal did not
  # repeat, the proxy is https:// ...). Chrome's own word decides: a tunnel
  # or auth error is the proxy's answer; a generic socks failure is not.
  case "$ne" in
    net::ERR_SOCKS_CONNECTION_FAILED) return 1 ;;
    *) echo "F-PROXY -"; return 0 ;;
  esac
}
