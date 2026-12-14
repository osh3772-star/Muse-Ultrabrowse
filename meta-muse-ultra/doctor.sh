#!/usr/bin/env bash
# doctor.sh — Muse Ultra Browser environment doctor (2026-11-26).
# Verifies that this tree can actually run on the current machine, using the
# same resolution rules as production (config.env + ub-config.sh): required
# tools, Chromium discovery, config sanity, state/profile directories,
# proxy reachability and NSS DB readiness.
#
#   doctor.sh           checks only — nothing is started or restarted; the
#                       only writes are creating missing directories (the
#                       fresh-install ENOENT class) and a probe file inside
#                       the state dir. A live profile dir is never written to.
#   doctor.sh --smoke   additionally boots a throwaway daemon on TEMP state /
#                       profile / chrome-home dirs, does one eval round-trip
#                       and stops it. The real daemon and profile are never
#                       touched.
#
# Output: one PASS/FAIL/SKIP line per check with a one-line reason, then a
# summary. Exit code is non-zero when a critical check fails.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -f "$HERE/config.env" ] && set -a && . "$HERE/config.env" && set +a
export PATH="$HOME/.local/bin:$PATH"
. "$HERE/ub-config.sh"

SMOKE=0
case "${1:-}" in
  --smoke) SMOKE=1 ;;
  "") ;;
  *) echo "usage: doctor.sh [--smoke]" >&2; exit 2 ;;
esac

NPASS=0; NFAIL=0; NSKIP=0; NCRIT=0; NWARN=0
ok()   { NPASS=$((NPASS+1)); printf 'PASS  %-12s %s\n' "$1" "$2"; }
warn() { NWARN=$((NWARN+1)); printf 'WARN  %-12s %s\n' "$1" "$2"; }
bad()  { NFAIL=$((NFAIL+1)); [ "${3:-0}" = 1 ] && NCRIT=$((NCRIT+1)); printf 'FAIL  %-12s %s\n' "$1" "$2"; }
skip() { NSKIP=$((NSKIP+1)); printf 'SKIP  %-12s %s\n' "$1" "$2"; }

echo "doctor: Muse Ultra Browser — $HERE"

# --- OS / architecture ------------------------------------------------------
OS="$(uname -s)"; ARCH="$(uname -m)"
case "$OS" in
  Linux|Darwin) ok "os" "$OS $ARCH" ;;
  *) bad "os" "unsupported OS: $OS $ARCH (Linux/macOS expected)" 1 ;;
esac

# --- runtime tools ----------------------------------------------------------
if command -v node >/dev/null 2>&1; then
  NODE_V="$(node --version)"; NODE_MAJ="${NODE_V#v}"; NODE_MAJ="${NODE_MAJ%%.*}"
  if [ "$NODE_MAJ" -ge 22 ] 2>/dev/null; then ok "node" "$NODE_V (>= 22)"
  else bad "node" "$NODE_V — Node >= 22 required (daemon uses Node 22 built-ins)" 1; fi
else bad "node" "node not found in PATH" 1; fi

if command -v python3 >/dev/null 2>&1; then ok "python3" "$(python3 --version 2>&1)"
else bad "python3" "python3 not found (snaptrim.py / html2text.py / routecache.py need it)" 1; fi

if command -v curl >/dev/null 2>&1; then ok "curl" "present (L0 fetch.sh)"
else bad "curl" "curl not found — L0 fetch.sh cannot run (L1 read unaffected)"; fi

# socat is only needed when the local relay in front of the proxy is intended:
# a non-local proxy configured and the relay not disabled.
RELAY_INTENT=0
if [ -n "$UB_PROXY" ] && [ "$MUSE_ULTRA_RELAY" != "0" ]; then
  case "$UB_PROXY_HOST" in ""|127.0.0.1|localhost|::1) ;; *) RELAY_INTENT=1 ;; esac
fi
if command -v socat >/dev/null 2>&1; then
  if [ "$RELAY_INTENT" = 1 ]; then ok "socat" "present (relay :$UB_RELAY_PORT -> $UB_PROXY_HOST:$UB_PROXY_PORT)"
  else ok "socat" "present (relay not needed in this configuration)"; fi
elif [ "$RELAY_INTENT" = 1 ]; then
  bad "socat" "socat missing — relay unavailable; Chrome will connect to the proxy directly"
else skip "socat" "not needed (no non-local proxy / relay disabled)"; fi

# certutil/openssl matter only when a proxy CA is configured.
CA_FILE_OK=0
if [ -n "$UB_PROXY_CA" ]; then
  if [ ! -f "$UB_PROXY_CA" ]; then
    bad "proxy-ca" "configured CA file not found: $UB_PROXY_CA" 1
  elif ! command -v certutil >/dev/null 2>&1; then
    bad "proxy-ca" "certutil missing — cannot prepare the NSS DB for $UB_PROXY_CA" 1
  elif ! command -v openssl >/dev/null 2>&1; then
    CA_FILE_OK=1
    bad "proxy-ca" "openssl missing — CA fingerprint compare unavailable (NSS DB would rebuild on every launch)"
  else CA_FILE_OK=1; ok "proxy-ca" "$UB_PROXY_CA (certutil + openssl present)"; fi
else skip "proxy-ca" "no proxy CA configured — NSS preparation is skipped by design"; fi

# --- Process slots (2026-12-01, adopted from pickle-ultra-browser ---
# P-56): "can a browser still launch on this host?" When the uid's
# RLIMIT_NPROC thread budget is spent, a launch dies with pthread_create
# EAGAIN / Cannot fork and the running command reports F-NET/F-JS — a
# wrong name for a host condition. The arithmetic lives in
# procs-budget.mjs; this section only renders its verdict. Never a
# failure: a busy host is a condition to report, not a broken install.
if command -v node >/dev/null 2>&1 && [ -f "$HERE/procs-budget.mjs" ]; then
  PROC_LINE="$(node "$HERE/procs-budget.mjs" --doctor 2>/dev/null || true)"
  PROC_LEVEL="$(printf '%s' "$PROC_LINE" | cut -f1)"
  PROC_TEXT="$(printf '%s' "$PROC_LINE" | cut -f2-)"
  case "$PROC_LEVEL" in
    PASS) ok "procs" "${PROC_TEXT:-process slots available}" ;;
    WARN) warn "procs" "${PROC_TEXT:-this host is tight on process slots}" ;;
    *)    skip "procs" "${PROC_TEXT:-process budget not measurable on this host}" ;;
  esac
else
  skip "procs" "node or procs-budget.mjs not found — budget not computed"
fi

# --- Chromium discovery (same resolver the wrapper uses) ---------------------
CHROME_BIN=""
if CHROME_BIN="$(ub_resolve_chrome 2>/dev/null)" && [ -n "$CHROME_BIN" ]; then
  ok "chromium" "$CHROME_BIN (version $(ub_chrome_full_version "$CHROME_BIN"))"
else
  FIRST="$(ub_resolve_chrome 2>&1 >/dev/null | head -1)"
  bad "chromium" "not found — ${FIRST#ub-config: }" 1
fi

# --- CHROME_PATH (what the daemon spawns) ------------------------------------
EFF_CHROME_PATH="${CHROME_PATH:-$HERE/chrome-wrapper.sh}"
if [ -x "$EFF_CHROME_PATH" ]; then ok "chrome-path" "$EFF_CHROME_PATH"
else bad "chrome-path" "not executable: $EFF_CHROME_PATH" 1; fi

# --- config.env sanity --------------------------------------------------------
if [ -f "$HERE/config.env" ]; then
  PROBLEMS=""
  if [ -n "${CHROME_PATH:-}" ] && [ ! -x "$CHROME_PATH" ]; then PROBLEMS="$PROBLEMS CHROME_PATH not executable ($CHROME_PATH);"; fi
  if [ -n "${MUSE_ULTRA_CHROME:-}" ] && [ ! -x "$MUSE_ULTRA_CHROME" ]; then PROBLEMS="$PROBLEMS MUSE_ULTRA_CHROME not executable ($MUSE_ULTRA_CHROME);"; fi
  if [ -n "${MUSE_ULTRA_PROXY:-}" ] && [ -z "$UB_PROXY_HOST" ]; then PROBLEMS="$PROBLEMS MUSE_ULTRA_PROXY does not parse to host:port;"; fi
  if [ -z "$PROBLEMS" ]; then ok "config" "config.env present — set values resolve (paths exist, proxy parses)"
  else bad "config" "config.env problems:$PROBLEMS"; fi
else skip "config" "config.env absent — ub-config.sh resolves from environment/defaults"; fi

# --- config.env syntax (2026-12-03, adopted from pickle-ultra-browser
# P-85, reduced to one check): run.sh SOURCES config.env, so a line
# with a syntax error silently un-applies itself and every line after
# it — the config looks present while half of it never took effect.
# bash -n names the first broken line; that is the whole check.
if [ -f "$HERE/config.env" ]; then
  SYNERR="$(bash -n "$HERE/config.env" 2>&1 | head -1)"
  if [ -z "$SYNERR" ]; then
    ok "config-syntax" "config.env parses clean (bash -n) — every line is applied when sourced"
  else
    SYNLINE="$(printf '%s' "$SYNERR" | sed -n 's/.*: line \([0-9][0-9]*\):.*/\1/p')"
    warn "config-syntax" "config.env line ${SYNLINE:-?} does not parse — that line and everything after it are silently NOT applied: $SYNERR"
  fi
else skip "config-syntax" "config.env absent — nothing to parse"; fi

# --- directories ---------------------------------------------------------------
# label dir critical probe(1=write a probe file; 0=writability flag only —
# a pre-existing browser profile is never written into)
check_dir() {
  local label="$1" dir="$2" crit="$3" probe="$4" created=""
  if [ ! -d "$dir" ]; then
    if mkdir -p "$dir" 2>/dev/null; then created=" (created)"
    else bad "$label" "cannot create: $dir" "$crit"; return; fi
  fi
  if [ ! -w "$dir" ]; then bad "$label" "not writable: $dir" "$crit"; return; fi
  if [ "$probe" = 1 ]; then
    local pf="$dir/.doctor-probe-$$"
    if touch "$pf" 2>/dev/null; then rm -f "$pf"; else bad "$label" "write probe failed: $dir" "$crit"; return; fi
  fi
  ok "$label" "$dir$created"
}
check_dir "state-dir" "$MUSE_ULTRA_STATE_DIR" 1 1
check_dir "profile-dir" "$MUSE_ULTRA_PROFILE" 1 0
check_dir "chrome-home" "$MUSE_ULTRA_CHROME_HOME" 0 1

# --- proxy reachability ---------------------------------------------------------
# Only host:port is ever printed — the configured URL may embed credentials.
if [ -z "$UB_PROXY" ]; then
  skip "proxy" "not configured — direct connection is the default"
elif timeout 5 bash -c "exec 3<>/dev/tcp/$UB_PROXY_HOST/$UB_PROXY_PORT" 2>/dev/null; then
  # An open port is not a working proxy (2026-12 fix): a socks5:// proxy
  # passed this check while every L0 fetch through it timed out. Send one
  # real request the way fetch.sh does (same curl proxy URL), unless
  # UB_DOCTOR_PROBE=0. UB_DOCTOR_PROBE_URL picks the target.
  PROBE_URL="${UB_DOCTOR_PROBE_URL:-https://www.gstatic.com/generate_204}"
  PROBE_HOST="$(printf '%s' "$PROBE_URL" | sed -E 's#^[a-zA-Z]+://([^/@]*@)?([^/:?#]*).*#\2#')"
  if [ "${UB_DOCTOR_PROBE:-1}" = "0" ]; then
    ok "proxy" "reachable: $UB_PROXY_HOST:$UB_PROXY_PORT (TCP only; round-trip probe off)"
  elif ! command -v curl >/dev/null 2>&1; then
    warn "proxy" "reachable: $UB_PROXY_HOST:$UB_PROXY_PORT (TCP only; curl missing, no round-trip probe)"
  else
    PROBE_OUT="$(curl -s -o /dev/null -w '%{http_code} %{http_connect}' -x "${UB_PROXY_FOR_CURL:-$UB_PROXY}" \
      --max-time "${UB_DOCTOR_PROBE_TIMEOUT:-10}" "$PROBE_URL" 2>/dev/null)"; PROBE_RC=$?
    PROBE_HTTP="${PROBE_OUT%% *}"; PROBE_CONNECT="${PROBE_OUT##* }"
    if [ "$PROBE_RC" = 0 ] && [ "$PROBE_HTTP" != "000" ] && [ "$PROBE_HTTP" != "407" ]; then
      ok "proxy" "working: $UB_PROXY_HOST:$UB_PROXY_PORT — request to $PROBE_HOST answered http=$PROBE_HTTP"
    else
      case "$PROBE_RC" in
        28) HINT="timed out" ;;
        5|6) HINT="name lookup failed" ;;
        7) HINT="connection refused" ;;
        35|60) HINT="TLS through the proxy failed (CA not trusted by curl?)" ;;
        52|56) HINT="the proxy dropped the request (wrong proxy scheme for this port?)" ;;
        97) HINT="SOCKS handshake failed (wrong proxy scheme for this port?)" ;;
        *) HINT="curl exit $PROBE_RC" ;;
      esac
      case "$PROBE_CONNECT" in 4??|5??) HINT="the proxy refused the tunnel (CONNECT http=$PROBE_CONNECT)" ;; esac
      [ "$PROBE_HTTP" = "407" ] && HINT="the proxy asks for credentials (http=407)"
      # A proxy that ANSWERED the tunnel request with a status of its own
      # is up and speaking HTTP; refusing this one target is its policy
      # (an allowlist), not a broken proxy (2026-12 round 2: an
      # allowlisting proxy failed doctor on the default probe host while
      # every allowed site worked). 407 (credentials) stays a failure.
      case "$PROBE_CONNECT" in
        407) bad "proxy" "port open but a request through it failed: $UB_PROXY_HOST:$UB_PROXY_PORT -> $PROBE_HOST (the proxy asks for credentials, CONNECT http=407) — L0 fetches will fail" ;;
        4??|5??) warn "proxy" "working: $UB_PROXY_HOST:$UB_PROXY_PORT answers, but refused the probe target $PROBE_HOST (CONNECT http=$PROBE_CONNECT) — likely an allowlist; set UB_DOCTOR_PROBE_URL to a site it allows to check the round trip" ;;
        *) bad "proxy" "port open but a request through it failed: $UB_PROXY_HOST:$UB_PROXY_PORT -> $PROBE_HOST ($HINT) — L0 fetches will fail" ;;
      esac
    fi
  fi
else
  bad "proxy" "not reachable: $UB_PROXY_HOST:$UB_PROXY_PORT (TCP connect failed)"
fi

# --- NSS DB readiness -------------------------------------------------------------
if [ -z "$UB_PROXY_CA" ]; then
  skip "nss-db" "no proxy CA — nothing to prepare"
elif [ "$CA_FILE_OK" != 1 ]; then
  skip "nss-db" "cannot inspect — see the proxy-ca check above"
else
  DB="$UB_NSSDB_DIR"
  if [ -d "$DB" ]; then
    SRC_FP="$(openssl x509 -in "$UB_PROXY_CA" -noout -sha256 -fingerprint 2>/dev/null | cut -d= -f2)"
    DB_FP="$(certutil -L -d "sql:$DB" -n "$UB_NSSDB_NICK" -a 2>/dev/null | openssl x509 -noout -sha256 -fingerprint 2>/dev/null | cut -d= -f2)"
    if [ -n "$SRC_FP" ] && [ "$SRC_FP" = "$DB_FP" ]; then ok "nss-db" "ready: $DB (CA fingerprint matches)"
    else ok "nss-db" "present but CA not imported yet — chrome-wrapper rebuilds it on first launch"; fi
  else
    ok "nss-db" "not built yet — chrome-wrapper builds it on first launch (ensure-nssdb.sh)"
  fi
fi

# --- vault-login readiness --------------------------------------------------------
# Existence is not readiness: a vault.py that dies on import (e.g. the
# cryptography module missing — seen on a real install 2026-11-29) leaves
# vault logins unusable while looking "present". Probe runnability with
# `list`; its stdout (names/purposes only) is discarded, never printed.
if [ -f "$HERE/vault-login.mjs" ] && node --check "$HERE/vault-login.mjs" 2>/dev/null; then
  VAULT_PY="${MUSE_ULTRA_VAULT_PY:-$HOME/workspace/agent-vault/vault.py}"
  if [ ! -f "$VAULT_PY" ]; then
    skip "vault-login" "vault-login.mjs OK; agent-vault not installed — vault logins unavailable"
  else
    VERR="$(timeout 15 python3 "$VAULT_PY" list 2>&1 >/dev/null | tail -1)"; VRC=$?
    VNOSITE=0
    if [ "$VRC" != 0 ] && printf '%s' "$VERR" | grep -q 'ModuleNotFoundError\|ImportError'; then
      # The cryptography package commonly lives in user site-packages;
      # an agent environment with PYTHONNOUSERSITE set hides it and the
      # import dies exactly like a missing install (measured 2026-11-29).
      # Retry the way a clean shell would run it before judging.
      VERR2="$(timeout 15 env -u PYTHONNOUSERSITE python3 "$VAULT_PY" list 2>&1 >/dev/null | tail -1)"; VRC2=$?
      if [ "$VRC2" = 0 ]; then VRC=0; VNOSITE=1; else VERR="$VERR2"; fi
    fi
    if [ "$VRC" = 0 ]; then
      if [ "$VNOSITE" = 1 ]; then
        ok "vault-login" "vault-login.mjs syntax OK; agent-vault runnable (clear PYTHONNOUSERSITE — cryptography is a user-site install)"
      else
        ok "vault-login" "vault-login.mjs syntax OK; agent-vault present and runnable (contents never inspected)"
      fi
    elif printf '%s' "$VERR" | grep -q 'ModuleNotFoundError\|ImportError'; then
      bad "vault-login" "agent-vault present but not runnable: $VERR — the Python cryptography module must be importable" 0
    elif printf '%s' "$VERR" | grep -qi 'not initialized\|no vault\|init'; then
      skip "vault-login" "agent-vault present; vault not initialized yet — run vault.py init"
    else
      bad "vault-login" "agent-vault present but 'vault.py list' failed: ${VERR:-no error output}" 0
    fi
  fi
else
  bad "vault-login" "vault-login.mjs missing or has a syntax error" 0
fi

# --- vault file permissions -------------------------------------------------------
# The vault's protection is its file modes: key, encrypted entries and
# meta.json must be owner-only (0600). A group/world-readable vault.key
# makes the encryption decorative, so that case is CRITICAL (adopted from
# pickle-ultra-browser's doctor audit, 11ebd44f); open entries/meta are a
# plain FAIL. Modes are probed with stat, never defaulted — their audit
# found a fallback default passing vaults whose modes could not be read.
VAULT_DIR="$(dirname "${VAULT_PY:-$HOME/workspace/agent-vault/vault.py}")"
if [ ! -d "$VAULT_DIR" ]; then
  skip "vault-perms" "agent-vault not installed"
elif [ ! -f "$VAULT_DIR/keys/vault.key" ]; then
  skip "vault-perms" "vault not initialized yet (no keys/vault.key)"
else
  KEYOPEN=""; OPEN=""
  KM=$(stat -c '%a' "$VAULT_DIR/keys/vault.key" 2>/dev/null || echo '?')
  case "$KM" in 600|400) ;; *) KEYOPEN="keys/vault.key(${KM})" ;; esac
  for f in "$VAULT_DIR/meta.json" "$VAULT_DIR"/entries/*.enc; do
    [ -e "$f" ] || continue
    M=$(stat -c '%a' "$f" 2>/dev/null || echo '?')
    case "$M" in 600|400) ;; *) OPEN="$OPEN ${f##*/}($M)" ;; esac
  done
  # Directories too (2026-11-30, adopted from pickle-ultra-browser
  # P-43): keys/ and entries/ at anything but 700 either expose the
  # vault's shape to other users (group/other bits) or break storing
  # (no owner write — a read-only directory is not "safer", it is
  # broken). vault.py itself creates them 700.
  DIROPEN=""; DIRBAD=""
  for d in "$VAULT_DIR/keys" "$VAULT_DIR/entries"; do
    [ -d "$d" ] || continue
    DM=$(stat -c '%a' "$d" 2>/dev/null || echo '?')
    case "$DM" in
      700) ;;
      ''|'?') DIRBAD="$DIRBAD ${d##*/}(?)" ;;
      *)
        if [ $(( (8#$DM) & 8#077 )) -ne 0 ]; then DIROPEN="$DIROPEN ${d##*/}($DM)"
        else DIRBAD="$DIRBAD ${d##*/}($DM)"; fi ;;
    esac
  done
  if [ -n "$KEYOPEN" ]; then
    bad "vault-perms" "vault.key must be owner-only (0600): $KEYOPEN — anyone who can read the key can decrypt every entry" 1
  elif [ -n "$OPEN" ] || [ -n "$DIROPEN" ]; then
    bad "vault-perms" "vault files and directories must be owner-only (files 0600, dirs 0700); open:$OPEN$DIROPEN" 0
  elif [ -n "$DIRBAD" ]; then
    bad "vault-perms" "vault directories must be 0700 (owner needs write to store entries); odd:$DIRBAD" 0
  else
    ok "vault-perms" "vault.key, entries, meta.json and their directories are owner-only"
  fi
fi

# --- credential intake state -------------------------------------------------------
# Reports the recorded intake path only (A sheet / B file); with path A it
# also asks sheet-intake.py for the connector status line. No values are
# read or printed — intake.json holds no secrets by design.
if [ -f "$HERE/intake/intake.sh" ]; then
  INTAKE_PATH="$(python3 - "$MUSE_ULTRA_STATE_DIR/intake.json" <<'PYEOF' 2>/dev/null
import json, sys
try:
    print(json.load(open(sys.argv[1])).get("path", ""))
except Exception:
    print("")
PYEOF
)"
  case "$INTAKE_PATH" in
    A)
      SHEET_STATUS="$(timeout 20 python3 "$HERE/intake/sheet-intake.py" status 2>/dev/null | head -1)"
      ok "intake" "path A (sheet) recorded; ${SHEET_STATUS:-sheet status unavailable}" ;;
    B) ok "intake" "path B (file round-trip) recorded" ;;
    *) skip "intake" "not set up yet — run intake/intake.sh setup" ;;
  esac
else
  skip "intake" "intake tools not present in this tree"
fi

# --- daemon smoke (opt-in) ---------------------------------------------------------
if [ "$SMOKE" = 1 ]; then
  SMOKE_TMP="$(mktemp -d /tmp/ub-doctor-smoke-XXXXXX)"
  SMOKE_JS="$SMOKE_TMP/smoke.js"
  SMOKE_ERR="$SMOKE_TMP/smoke.err"
  printf 'const t = await taskSpace("doctor-smoke");\nconst p = await t.newPage();\nconst v = await p.evaluate(() => 21 * 2);\nawait t.finish({ keep: [] });\nconsole.log("doctor-smoke-eval=" + v);\n' > "$SMOKE_JS"
  OUT="$(MUSE_ULTRA_STATE_DIR="$SMOKE_TMP/state" MUSE_ULTRA_PROFILE="$SMOKE_TMP/profile" \
         MUSE_ULTRA_CHROME_HOME="$SMOKE_TMP/chrome-home" MUSE_ULTRA_CDP_PORT=19331 \
         timeout 90 node "$HERE/cdp-client.mjs" < "$SMOKE_JS" 2> "$SMOKE_ERR")"; RC=$?
  # Stop the throwaway daemon with the same temp environment, then verify
  # it is really gone before removing the directory.
  MUSE_ULTRA_STATE_DIR="$SMOKE_TMP/state" timeout 15 node "$HERE/cdp-client.mjs" --stop >/dev/null 2>&1 || true
  for i in 1 2 3 4 5 6 7 8; do [ ! -S "$SMOKE_TMP/state/cdp-daemon.sock" ] && break; sleep 1; done
  if [ -S "$SMOKE_TMP/state/cdp-daemon.sock" ] && [ -f "$SMOKE_TMP/state/cdp-daemon.pid" ]; then
    kill "$(cat "$SMOKE_TMP/state/cdp-daemon.pid" 2>/dev/null)" 2>/dev/null || true; sleep 1
  fi
  if [ "$RC" = 0 ] && printf '%s' "$OUT" | grep -q 'doctor-smoke-eval=42'; then
    ok "smoke" "temp daemon eval round-trip OK (eval=42), stopped and cleaned up"
  else
    ERR1="$(tail -1 "$SMOKE_ERR" 2>/dev/null)"
    bad "smoke" "temp daemon round-trip failed (rc=$RC)${ERR1:+ — $ERR1}" 1
  fi
  rm -rf "$SMOKE_TMP"
else
  skip "smoke" "not run (pass --smoke for a temp-daemon eval round-trip)"
fi

# --- api server (2026-12-01): file parses; key presence is informational ---
if node --check "$HERE/api-server.mjs" 2>/dev/null; then
  if [ -f "$MUSE_ULTRA_STATE_DIR/api-key" ]; then
    ok "api" "api-server.mjs parses; access key present (API ready)"
  else
    ok "api" "api-server.mjs parses; no access key yet (run: run.sh api --gen-key)"
  fi
else
  bad "api" "api-server.mjs fails node --check" 0
fi

# --- parallel instances (2026-12-01): registry parses, bundles pin ports ---
if bash "$HERE/instances.sh" env w1 2>/dev/null | grep -q '^UB_API_PORT=18766$' \
   && bash "$HERE/instances.sh" env w2 2>/dev/null | grep -q '^MUSE_ULTRA_CDP_PORT=19224$'; then
  ok "instances" "registry valid (main + w1 + w2; keeper warms main + w1, w2 on-demand)"
else
  bad "instances" "instances.sh registry broken" 0
fi

echo "----"
echo "doctor: PASS=$NPASS FAIL=$NFAIL SKIP=$NSKIP WARN=$NWARN critical-failures=$NCRIT"
[ "$NCRIT" = 0 ]
