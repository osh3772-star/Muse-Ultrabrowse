#!/usr/bin/env bash
# meta-muse-ultra L0 — lightweight fetch lane (no browser).
# Usage: fetch.sh <url>
# Fetches via the VM egress proxy and extracts plain text with stdlib python.
# Last stdout line is always the structured chain result:
#   %%CHAIN%% lane=L0 mode=read status=ok|fail code=<F-*> elapsed_s=<n> chars=<n> http=<code>
# F-HTTP = the server answered 4xx/5xx (other than 401/403/408/425/429);
# F-TYPE = the body is not text (ctype=<mime> names it; PDFs: pdf.sh).
# On failure the extracted text is NOT printed (diagnostics go to stderr).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Argument contract (2026-12-03, adopted from pickle-ultra-browser
# P-71): exactly one URL, never dash-leading (a bare '-' included).
# Extras were silently dropped before this guard; a dash-arg would be
# handed to curl as the URL operand and misread as a network failure.
if [ $# -ne 1 ] || [ -z "${1:-}" ]; then
  echo "usage: fetch.sh <url>" >&2; exit 2
fi
URL="$1"
case "$URL" in
  -*) echo "fetch.sh: url must not start with '-': $URL" >&2; exit 2 ;;
esac
# Proxy comes from configuration (ub-config.sh): UB_PROXY > MUSE_ULTRA_PROXY
# (config.env) > HTTPS_PROXY env > empty = direct connection. No proxy
# address is baked into this script.
. "$HERE/ub-config.sh"
# curl gets UB_PROXY_FOR_CURL: socks5:// is sent as socks5h:// so the
# proxy, not this host's resolver, looks the name up (see ub-config.sh).
PROXY="${UB_PROXY_FOR_CURL:-$UB_PROXY}"
UA='Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36'
MAXTIME="${L0_TIMEOUT:-20}"
MINCHARS="${L0_MINCHARS:-100}"
START=$(date +%s.%N)

elapsed() { awk -v s="$START" -v e="$(date +%s.%N)" 'BEGIN{printf "%.1f", e-s}'; }
EXTRA=""
result() { # status code chars http
  # Landed-host fields (2026-11-30, adopted from pickle-ultra-browser
  # 13차 A2): when the fetch landed on a DIFFERENT host than requested,
  # say so on the verdict line — a cross-host redirect otherwise reads
  # as an ordinary success. Same host (path-only moves) stays silent.
  local landed=""
  if [ -n "${EFFURL:-}" ]; then
    landed=$(python3 -c 'import sys; from urllib.parse import urlparse; a=(urlparse(sys.argv[1]).hostname or "").lower(); b=(urlparse(sys.argv[2]).hostname or "").lower(); print(f" landed_elsewhere=1 from_host={a} to_host={b}" if a and b and a != b else "")' "$URL" "$EFFURL" 2>/dev/null)
  fi
  echo "%%CHAIN%% lane=L0 mode=read status=$1 code=$2 elapsed_s=$(elapsed) chars=$3 http=$4$EXTRA$landed"
}

HTML=$(mktemp /tmp/meta-muse-ultra-l0-XXXXXX.html)
TXT=$(mktemp /tmp/meta-muse-ultra-l0-XXXXXX.txt)
HDRS=$(mktemp /tmp/meta-muse-ultra-l0-XXXXXX.hdr)
# Per-request curl stderr (2026-11-27 audit fix, MUSE-011): the old fixed
# /tmp path let concurrent requests overwrite each other's diagnostics.
CERR=$(mktemp /tmp/meta-muse-ultra-l0-curl-XXXXXX.err)
trap 'rm -f "$HTML" "$TXT" "$CERR" "$HDRS"' EXIT

# Supported schemes are http/https only (MUSE-015): anything else gets a
# distinct F-SCHEME instead of being mistaken for a network failure.
case "$URL" in
  http://*|https://*) ;;
  *) result fail F-SCHEME 0 000; exit 1 ;;
esac

CURL_PROXY=()
[ -n "$PROXY" ] && CURL_PROXY=(-x "$PROXY")

# --- F-RATE (2026-11-29, adopted from pickle-ultra-browser): throttling is
# its own verdict, not F-IP. A 429/408/425 status or a throttle page means
# "slow down", and the remedy differs from a block: honour Retry-After
# (one retry when the wait is short) and remember a per-host window
# (ratewin.py) so the next fetch cools down instead of hammering.
HOST=$(python3 -c 'import sys; from urllib.parse import urlparse; print((urlparse(sys.argv[1]).hostname or "").lower())' "$URL")
RATE_WINDOW_MS="${UB_RATE_WINDOW_MS:-15000}"
RATE_RETRY_MAX_MS="${UB_RATE_RETRY_MAX_MS:-5000}"
RATE_WAIT_MS="${UB_RATE_WINDOW_WAIT_MS:-5000}"
if [ -n "$HOST" ]; then
  REMAIN=$(python3 "$HERE/ratewin.py" check "$HOST" 2>/dev/null || echo 0)
  if [ "${REMAIN:-0}" -gt 0 ] 2>/dev/null; then
    if [ "$REMAIN" -le "$RATE_WAIT_MS" ]; then
      sleep "$(awk -v m="$REMAIN" 'BEGIN{printf "%.3f", m/1000}')"
      EXTRA=" rate_cooldown=1 wait_ms=$REMAIN"
    elif [ "${UB_RATE_IGNORE_WINDOW:-0}" = "1" ]; then
      # Explicit opt-out: send anyway and say so on the verdict line.
      EXTRA=" rate_window_ms=$REMAIN rate_window_ignored=1"
    else
      # The host asked us to wait longer than we are willing to sleep.
      # Sending anyway hammered a throttled host, and the success then
      # cleared the window (measured: Retry-After 120 -> next fetch went
      # out at once and wiped the window). Refuse without a request; the
      # window stays, and the caller sees how long is left.
      EXTRA=" rate_window_ms=$REMAIN not_sent=1"
      result fail F-RATE 0 000; exit 1
    fi
  fi
fi

fetch_once() {
  HTTPOUT=$(curl -sS "${CURL_PROXY[@]}" -A "$UA" -L --max-time "$MAXTIME" \
    -D "$HDRS" -o "$HTML" -w '%{http_code} %{http_connect} %{url_effective}' "$URL" 2>"$CERR")
  RC=$?
  HTTP="${HTTPOUT%% *}"
  HTTPOUT="${HTTPOUT#* }"
  PCONN="${HTTPOUT%% *}"   # the proxy's answer to CONNECT (000: none)
  EFFURL="${HTTPOUT#* }"
  # Last Retry-After header wins (redirect chains repeat header blocks);
  # value is delta-seconds or an HTTP date.
  RA_MS=$(python3 - "$HDRS" <<'PYEOF'
import sys, re
from email.utils import parsedate_to_datetime
from datetime import datetime, timezone
val = None
try:
    for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
        m = re.match(r"(?i)retry-after:\s*(.+?)\s*$", line)
        if m: val = m.group(1)
except OSError:
    pass
if val is None:
    print(0)
elif val.isdigit():
    print(int(val) * 1000)
else:
    try:
        dt = parsedate_to_datetime(val)
        if dt.tzinfo is None: dt = dt.replace(tzinfo=timezone.utc)
        print(max(0, int((dt - datetime.now(timezone.utc)).total_seconds() * 1000)))
    except Exception:
        print(0)
PYEOF
)
}
note_rate_window() { # ms
  [ -n "$HOST" ] && python3 "$HERE/ratewin.py" note "$HOST" "$1" >/dev/null 2>&1
  EXTRA="$EXTRA rate_window=1 window_ms=$1"
  [ "${RA_MS:-0}" -gt 0 ] 2>/dev/null && EXTRA="$EXTRA retry_after_ms=$RA_MS ra_src=header"
}

# Transport failure (no HTTP answer from the site). F-PROXY when the
# egress proxy itself refused the tunnel (see ub_proxy_verdict in
# ub-config.sh); F-TIMEOUT on curl's deadline; F-NET for the rest.
fail_transport() {
  local v
  if v=$(ub_proxy_verdict "$RC" "$PCONN" "$CERR"); then
    EXTRA="$EXTRA proxy_status=${v#* }"
    result fail "${v%% *}" 0 000
  elif [ $RC -eq 28 ]; then result fail F-TIMEOUT 0 000
  else result fail F-NET 0 000; fi
}
fetch_once
if [ $RC -ne 0 ]; then
  fail_transport
  cat "$CERR" >&2
  exit 1
fi
# 407 is only ever sent by a proxy (plain http:// through it): F-PROXY.
if [ "$HTTP" = "407" ]; then
  EXTRA="$EXTRA proxy_status=407"
  result fail F-PROXY 0 "$HTTP"; exit 1
fi
if [ "$HTTP" = "401" ]; then
  result fail F-AUTH 0 "$HTTP"; exit 1
fi
if [ "$HTTP" = "403" ]; then
  result fail F-IP 0 "$HTTP"; exit 1
fi
case "$HTTP" in
  429|408|425)
    WIN="${RA_MS:-0}"; [ "$WIN" -gt 0 ] 2>/dev/null || WIN="$RATE_WINDOW_MS"
    note_rate_window "$WIN"
    if [ "${RA_MS:-0}" -gt 0 ] && [ "$RA_MS" -le "$RATE_RETRY_MAX_MS" ]; then
      # The server named a short wait: honour it and retry exactly once.
      # Capture the wait BEFORE the retry — fetch_once re-parses the new
      # response's headers and would zero RA_MS (measured 2026-11-30:
      # wait_ms came out 0 on the success line).
      WAIT_MS="$RA_MS"
      sleep "$(awk -v m="$RA_MS" 'BEGIN{printf "%.3f", m/1000}')"
      fetch_once
      EXTRA="$EXTRA rate_retry=1 tries=2 wait_ms=$WAIT_MS"
      if [ $RC -ne 0 ]; then
        fail_transport
        exit 1
      fi
      case "$HTTP" in
        429|408|425) result fail F-RATE 0 "$HTTP"; exit 1 ;;
        401) result fail F-AUTH 0 "$HTTP"; exit 1 ;;
        403) result fail F-IP 0 "$HTTP"; exit 1 ;;
      esac
    else
      result fail F-RATE 0 "$HTTP"; exit 1
    fi
    ;;
esac
case "$HTTP" in
  2*|3*) ;;
  # F-HTTP: the server answered with an error status. That is an answer
  # about this URL, not a network failure, so it no longer reads as F-NET
  # (which sent a plain 404 through L1 and on to an L2 handoff).
  [45][0-9][0-9]) result fail F-HTTP 0 "$HTTP"; exit 1 ;;
  *) result fail F-NET 0 "$HTTP"; exit 1 ;;
esac

# Content type and charset of the final response (the last header block
# wins: -L repeats blocks across redirects). Non-text bodies (PDF, images,
# archives, office files) used to be fed to the HTML extractor and came
# back as "ok" binary garbage; they now get F-TYPE with the type named.
CTYPE_LINE=$(python3 - "$HDRS" "$HTML" <<'PYEOF'
import sys, re
ctype = ""
try:
    for line in open(sys.argv[1], encoding="latin-1"):
        m = re.match(r"(?i)content-type:\s*(.*?)\s*$", line)
        if m: ctype = m.group(1)
except OSError:
    pass
mime = re.sub(r"[^a-z0-9.+/-]", "", ctype.split(";")[0].strip().lower())[:80]
m = re.search(r"(?i)charset\s*=\s*[\"']?([A-Za-z0-9_.:-]+)", ctype)
charset = m.group(1) if m else ""
if not mime:
    try:
        head = open(sys.argv[2], "rb").read(8)
    except OSError:
        head = b""
    if head.startswith(b"%PDF-"):
        mime = "application/pdf"
print(mime or "-", charset or "-")
PYEOF
)
CTYPE="${CTYPE_LINE%% *}"
CHARSET="${CTYPE_LINE#* }"
H2T_ARGS=()
[ "$CHARSET" != "-" ] && H2T_ARGS+=(--charset "$CHARSET")
case "$CTYPE" in
  -|text/html|application/xhtml+xml) ;;
  text/*|application/json|application/*+json|application/xml|application/*+xml|application/javascript|application/x-javascript|application/ecmascript)
    H2T_ARGS+=(--raw) ;;
  *)
    EXTRA="$EXTRA ctype=$CTYPE"
    result fail F-TYPE 0 "$HTTP"; exit 1 ;;
esac

# Detector failure is F-DETECT, never a verdict about the page
# (2026-11-28, adopted from pickle-ultra-browser PUB-203): if the text
# extractor itself fails, the old code read the empty output as F-EMPTY —
# "our tool broke" masquerading as "the page is empty".
if ! python3 "$HERE/html2text.py" "${H2T_ARGS[@]}" < "$HTML" > "$TXT" 2>/dev/null; then
  result fail F-DETECT 0 "$HTTP"; exit 1
fi
CHARS=$(wc -m < "$TXT")
# Login wall (MUSE-002): a password field in the served HTML plus either a
# login-ish final URL (redirect target counts) or a short body — a public
# page that merely embeds a login form in a long article is NOT a wall.
if grep -qiE 'type[[:space:]]*=[[:space:]]*["'\'']?password' "$HTML"; then
  EFFPATH=$(python3 -c 'import sys; from urllib.parse import urlparse; print(urlparse(sys.argv[1]).path.lower())' "$EFFURL")
  case "$EFFPATH" in
    *login*|*signin*|*sign-in*|*sign_in*) result fail F-AUTH "$CHARS" "$HTTP"; exit 1 ;;
  esac
  if [ "$CHARS" -lt 2000 ]; then
    result fail F-AUTH "$CHARS" "$HTTP"; exit 1
  fi
fi
# Block-page markers served with HTTP 200. Phrase list unified with run.sh
# detect_code() (2026-11-27: L0 was missing the Cloudflare phrases added to
# L1, so a challenge page passed L0 as ok). Corroboration (MUSE-001): a
# keyword alone does not convict a long document — technical articles about
# blocking legitimately contain these phrases (measured false positive:
# 4,199-char HTTP-200 error guide -> F-IP). Real interstitials are short
# (measured Musinsa challenge: ~1.7k chars), so keyword verdicts require
# CHARS < 2500.
if [ "$CHARS" -lt 2500 ]; then
  if grep -qiE 'attention required|sorry, you have been blocked|access denied|접속이 일시적으로 제한|접속이 제한되었습니다|비정상적인 접근이 감지' "$TXT"; then
    result fail F-IP "$CHARS" "$HTTP"; exit 1
  fi
  if grep -qiE 'verify you are human|are you a robot|unusual traffic from your computer|just a moment|performing security verification|checking if the site connection is secure|verifying you are human|사람인지 확인하는 중|보안 확인 수행 중' "$TXT"; then
    result fail F-BOT "$CHARS" "$HTTP"; exit 1
  fi
  # Throttle page with HTTP 200 (the HN case: an 80-char "too many
  # requests" body used to surface as F-EMPTY). Block/bot verdicts above
  # take precedence — a rate phrase inside a block page is still a block.
  if grep -qiE 'too many requests|rate limit|rate limited|please slow down|slow down your requests|요청이 너무 많|잠시 후 다시 시도|アクセスが集中|リクエストが多すぎ|しばらくしてから' "$TXT"; then
    WIN="${RA_MS:-0}"; [ "$WIN" -gt 0 ] 2>/dev/null || WIN="$RATE_WINDOW_MS"
    note_rate_window "$WIN"
    result fail F-RATE "$CHARS" "$HTTP"; exit 1
  fi
fi
if [ "$CHARS" -lt "$MINCHARS" ]; then
  result fail F-EMPTY "$CHARS" "$HTTP"; exit 1
fi
cat "$TXT"
printf '\n'  # extracted text may lack a trailing newline — keep result line parseable
[ -n "$HOST" ] && python3 "$HERE/ratewin.py" ok "$HOST" >/dev/null 2>&1
result ok - "$CHARS" "$HTTP"
exit 0
