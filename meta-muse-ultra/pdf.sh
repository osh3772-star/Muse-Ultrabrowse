#!/usr/bin/env bash
# pdf.sh — print a page to PDF through the Ultra daemon (2026-11-29,
# adopted from pickle-ultra-browser's pdf CLI, 3cf1ba07).
# Usage: run.sh pdf <url> <out.pdf> [--paper a4|letter|a3] [--landscape]
#        [--no-background] [--margin mm] [--scale n]
# The page is loaded under a first-party Fetch policy (exact host +
# www/bare variant continue, every other host fails) — the same
# no-approval-card rule as --fp reads; unlike lean reads, first-party
# images/fonts/media are allowed so the print keeps its fidelity.
# Success is judged by the %PDF- magic bytes, never by file size: a
# Chrome error page used to "print" as a valid-looking PDF of itself.
# Verdict line: %%CHAIN%% lane=L1 mode=pdf status=ok|fail code=<F-*|->
#   elapsed_s=<n> chars=<bytes> via=- pdf=<out> [pages=<n>]
# Usage errors exit 2 before anything runs.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/ub-config.sh"
. "$HERE/resend-policy.sh"
MUSE_ULTRA_TIMEOUT="${MUSE_ULTRA_TIMEOUT:-60}"

URL="${1:-}"; OUT="${2:-}"
[ -n "$URL" ] && [ -n "$OUT" ] || { echo "usage: run.sh pdf <url> <out.pdf> [--paper a4|letter|a3] [--landscape] [--no-background] [--margin mm] [--scale n]" >&2; exit 2; }
shift 2
PAPER=a4; LANDSCAPE=0; BG=1; MARGIN=""; SCALE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --paper) PAPER="${2:?--paper needs a value}"; shift 2 ;;
    --landscape) LANDSCAPE=1; shift ;;
    --no-background) BG=0; shift ;;
    --margin) MARGIN="${2:?--margin needs a value}"; shift 2 ;;
    --scale) SCALE="${2:?--scale needs a value}"; shift 2 ;;
    *) echo "pdf: unknown option: $1" >&2; exit 2 ;;
  esac
done
case "$PAPER" in
  a4) PW=8.27; PH=11.69 ;;
  letter) PW=8.5; PH=11 ;;
  a3) PW=11.69; PH=16.54 ;;
  *) echo "pdf: unknown paper: $PAPER (a4|letter|a3)" >&2; exit 2 ;;
esac
if [ -n "$MARGIN" ] && ! printf '%s' "$MARGIN" | grep -qE '^[0-9]+(\.[0-9]+)?$'; then
  echo "pdf: --margin must be a number of millimetres" >&2; exit 2
fi
if [ -n "$SCALE" ] && ! printf '%s' "$SCALE" | grep -qE '^[0-9]+(\.[0-9]+)?$'; then
  echo "pdf: --scale must be a number" >&2; exit 2
fi
case "$URL" in http://*|https://*) ;; *) echo "pdf: url must be http(s)" >&2; exit 2 ;; esac

START=$(date +%s.%N)
elapsed() { awk -v s="$START" -v e="$(date +%s.%N)" 'BEGIN{printf "%.1f", e-s}'; }
EXTRA=""
result() { # status code bytes
  echo "%%CHAIN%% lane=L1 mode=pdf status=$1 code=$2 elapsed_s=$(elapsed) chars=$3 via=-$EXTRA"
}

URLJSON=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$URL")
HOSTSJSON=$(python3 -c 'import json,sys; from urllib.parse import urlparse; h=(urlparse(sys.argv[1]).hostname or "").lower(); bare=h[4:] if h.startswith("www.") else h; print(json.dumps(sorted({h, bare, "www."+bare})))' "$URL")
MARGIN_IN="null"
[ -n "$MARGIN" ] && MARGIN_IN=$(awk -v m="$MARGIN" 'BEGIN{printf "%.4f", m/25.4}')
SCALE_JSON="null"; [ -n "$SCALE" ] && SCALE_JSON="$SCALE"

TMPJS=$(mktemp /tmp/meta-muse-ultra-pdf-XXXXXX.js)
RAW=$(mktemp /tmp/meta-muse-ultra-pdf-XXXXXX.out)
ERRF=$(mktemp /tmp/meta-muse-ultra-pdf-XXXXXX.err)
trap 'rm -f "$TMPJS" "$RAW" "$ERRF"' EXIT
cat > "$TMPJS" <<EOF
const FP_HOSTS = $HOSTSJSON;
const fpAllow = (u) => { try { const h = new URL(u).hostname.toLowerCase(); return FP_HOSTS.includes(h); } catch (e) { return true; } };
const t = await taskSpace("ubpdf" + Date.now());
const p = await t.newPage();
try {
  try { await p.cdp('Fetch.enable', { patterns: [{ urlPattern: '*', requestStage: 'Request' }] }); } catch (e) {}
  // A Document the policy fails is a cross-host redirect target; the
  // navigation then ends in ERR_BLOCKED_BY_CLIENT (our policy, not the
  // network). errorText names any other navigation failure.
  let navErr = '', blockedDoc = '';
  p.armFetch(({ url, resourceType }) => {
    if (fpAllow(url)) return 'continue';
    if (resourceType === 'Document' && !blockedDoc) blockedDoc = url;
    return 'fail';
  }, 'fail');
  p.cdp('Page.navigate', { url: $URLJSON }).then(r => { if (r && r.errorText) navErr = r.errorText; }).catch(() => {});
  const start = Date.now();
  let lastLen = -1, stable = 0;
  while (Date.now() - start < 15000) {
    let st = null;
    try { st = await p.evaluate(() => ({ rs: document.readyState, len: (document.body ? (document.body.innerText || '').length : 0), href: location.href })); } catch (e) {}
    if (navErr || (st && /^chrome-error:/.test(st.href))) break;
    if (st && (st.rs === 'complete' || st.rs === 'interactive')) {
      if (st.len === lastLen) { stable++; if (stable >= 3) break; } else { stable = 0; lastLen = st.len; }
    }
    await new Promise(r => setTimeout(r, 250));
  }
  const href = await p.evaluate(() => location.href).catch(() => '');
  // HTTP status of the landed document (2026-12 round 2): a 404 or 500
  // error page used to print into a valid PDF and come back ok.
  let hs = 0;
  try { hs = await p.httpStatus(); } catch (e) {}
  if (hs) console.log('UBPDFHTTP ' + hs);
  if (navErr) console.log('UBPDFNAVERR ' + navErr);
  if (navErr === 'net::ERR_BLOCKED_BY_CLIENT' && blockedDoc) console.log('UBPDFBLOCKED ' + blockedDoc);
  if (navErr || /^chrome-error:/.test(href) || href === 'about:blank') {
    console.log('UBPDFNAVFAIL ' + href);
  } else if (hs >= 400) {
    console.log('UBPDFHTTPFAIL ' + hs);
  } else {
    const opts = { paperWidth: $PW, paperHeight: $PH, landscape: $([ "$LANDSCAPE" = 1 ] && echo true || echo false), printBackground: $([ "$BG" = 1 ] && echo true || echo false) };
    if ($MARGIN_IN !== null) { opts.marginTop = $MARGIN_IN; opts.marginBottom = $MARGIN_IN; opts.marginLeft = $MARGIN_IN; opts.marginRight = $MARGIN_IN; }
    if ($SCALE_JSON !== null) opts.scale = $SCALE_JSON;
    const r = await p.pdf(opts);
    console.log('UBPDFOK ' + JSON.stringify(r));
  }
} finally {
  try { await t.finish({ keep: [] }); } catch (e) {}
}
EOF

rc=0
timeout "$MUSE_ULTRA_TIMEOUT" node "$HERE/cdp-client.mjs" < "$TMPJS" > "$RAW" 2> "$ERRF" || rc=$?
decision=$(ub_resend_decision readonly "$rc" "$ERRF")
case "$decision" in
  retry:*)
    sleep 1
    rc=0
    timeout "$MUSE_ULTRA_TIMEOUT" node "$HERE/cdp-client.mjs" < "$TMPJS" > "$RAW" 2> "$ERRF" || rc=$?
    EXTRA=" resent=1"
    ;;
  no-retry:outcome_unknown) EXTRA=" outcome_unknown=1" ;;
esac
[ -s "$ERRF" ] && cat "$ERRF" >&2
if [ $rc -ne 0 ]; then
  result fail F-NET 0; exit 1
fi
HS=$(sed -n 's/^UBPDFHTTP \([0-9]*\)$/\1/p' "$RAW" | head -1)
[ -n "$HS" ] && EXTRA="$EXTRA http=$HS"
if grep -q '^UBPDFNAVFAIL' "$RAW"; then
  NE=$(sed -n 's/^UBPDFNAVERR //p' "$RAW" | head -1 | tr -cd 'A-Za-z0-9_:.-')
  BLK=$(sed -n 's/^UBPDFBLOCKED //p' "$RAW" | head -1)
  if [ "$NE" = "net::ERR_BLOCKED_BY_CLIENT" ] && [ -n "$BLK" ]; then
    # first-party policy failed a cross-host redirect: say where it went
    EXTRA="$EXTRA$(python3 -c 'import sys; from urllib.parse import urlparse; a=(urlparse(sys.argv[1]).hostname or "").lower(); b=(urlparse(sys.argv[2]).hostname or "").lower(); print(f" landed_elsewhere=1 from_host={a} to_host={b}" if a and b and a != b else "")' "$URL" "$BLK" 2>/dev/null || true) fp_blocked=1 nav_error=$NE"
    result fail F-EMPTY 0; exit 1
  fi
  [ -n "$NE" ] && EXTRA="$EXTRA nav_error=$NE"
  # Proxy refusal (2026-12-17): same verdict as run.sh's read lane.
  PROXYV=""; [ -n "$NE" ] && PROXYV=$(ub_nav_proxy_verdict "$NE" "$URL" || true)
  if [ -n "$PROXYV" ]; then
    [ "${PROXYV#* }" != "-" ] && EXTRA="$EXTRA proxy_status=${PROXYV#* }"
    result fail "${PROXYV%% *}" 0; exit 1
  fi
  result fail F-NET 0; exit 1
fi
if grep -q '^UBPDFHTTPFAIL' "$RAW"; then
  result fail F-HTTP 0; exit 1
fi
SRCPATH=$(sed -n 's/^UBPDFOK .*{"path":"\([^"]*\)".*/\1/p' "$RAW" | head -1)
if [ -z "$SRCPATH" ] || [ ! -f "$SRCPATH" ]; then
  result fail F-EMPTY 0; exit 1
fi
if [ "$(head -c 5 "$SRCPATH")" != "%PDF-" ]; then
  result fail F-EMPTY 0; exit 1
fi
BYTES=$(stat -c '%s' "$SRCPATH")
mkdir -p "$(dirname "$OUT")"
cp "$SRCPATH" "$OUT"
chmod 644 "$OUT"
PAGES=""
if command -v pdfinfo >/dev/null 2>&1; then
  PAGES=$(pdfinfo "$OUT" 2>/dev/null | sed -n 's/^Pages:[[:space:]]*//p')
fi
[ -n "$PAGES" ] && EXTRA="$EXTRA pages=$PAGES"
EXTRA="$EXTRA pdf=$OUT"
result ok - "$BYTES"
exit 0
