#!/usr/bin/env bash
# check.sh — set a checkbox/radio/switch to a wanted state through the
# Ultra daemon (2026-11-30, adopted from pickle-ultra-browser P-40).
# Usage: run.sh check <url> <ref|css> [--off] [--wait-ms N]
# click() alone is a blind toggle; check reads the current state first,
# clicks at most once, and re-reads until the state settles — re-running
# it converges instead of flipping. Refusals (nothing clicked):
# element_not_found, not_checkable, check_disabled, check_hidden,
# radio_cannot_uncheck, not_changed, verify_gone.
# The page loads under the same first-party Fetch policy as pdf.sh.
# Verdict line: %%CHAIN%% lane=L1 mode=check status=ok|fail
#   code=<-|F-CHECK|F-SELECTOR|F-NET> elapsed_s=<n> chars=0 via=-
#   check=<on|off|mixed|gone> want=<on|off> changed=<0|1> clicks=<n>
#   kind=<kind> was=<on|off|mixed|gone> native=<0|1> aria=<0|1>
#   mixed=<0|1> [nav=1] [refuse=<reason>]
# element_not_found / verify_gone are F-SELECTOR; every other refusal
# or unmet state is F-CHECK. Usage errors exit 2 before anything runs.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/ub-config.sh"
. "$HERE/resend-policy.sh"
MUSE_ULTRA_TIMEOUT="${MUSE_ULTRA_TIMEOUT:-60}"

URL="${1:-}"; TARGET="${2:-}"
[ -n "$URL" ] && [ -n "$TARGET" ] || { echo "usage: run.sh check <url> <ref|css> [--off] [--wait-ms N]" >&2; exit 2; }
shift 2
WANT=on; WAIT_MS=400
while [ $# -gt 0 ]; do
  case "$1" in
    --off) WANT=off; shift ;;
    --on) WANT=on; shift ;;
    --wait-ms) WAIT_MS="${2:?--wait-ms needs a value}"; shift 2 ;;
    *) echo "check: unknown option: $1" >&2; exit 2 ;;
  esac
done
printf '%s' "$WAIT_MS" | grep -qE '^[0-9]+$' || { echo "check: --wait-ms must be a non-negative integer" >&2; exit 2; }
case "$URL" in http://*|https://*) ;; *) echo "check: url must be http(s)" >&2; exit 2 ;; esac

START=$(date +%s.%N)
elapsed() { awk -v s="$START" -v e="$(date +%s.%N)" 'BEGIN{printf "%.1f", e-s}'; }

URLJSON=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$URL")
HOSTSJSON=$(python3 -c 'import json,sys; from urllib.parse import urlparse; h=(urlparse(sys.argv[1]).hostname or "").lower(); bare=h[4:] if h.startswith("www.") else h; print(json.dumps(sorted({h, bare, "www."+bare})))' "$URL")
TARGETJSON=$(python3 -c 'import json,re,sys; a=sys.argv[1]; print(json.dumps(a if re.fullmatch(r"e[0-9]+", a) else {"selector": a}))' "$TARGET")

TMPJS=$(mktemp /tmp/meta-muse-ultra-check-XXXXXX.js)
RAW=$(mktemp /tmp/meta-muse-ultra-check-XXXXXX.out)
ERRF=$(mktemp /tmp/meta-muse-ultra-check-XXXXXX.err)
trap 'rm -f "$TMPJS" "$RAW" "$ERRF"' EXIT
cat > "$TMPJS" <<EOF
const FP_HOSTS = $HOSTSJSON;
const fpAllow = (u) => { try { const h = new URL(u).hostname.toLowerCase(); return FP_HOSTS.includes(h); } catch (e) { return true; } };
const t = await taskSpace("ubcheck" + Date.now());
const p = await t.newPage();
try {
  try { await p.cdp('Fetch.enable', { patterns: [{ urlPattern: '*', requestStage: 'Request' }] }); } catch (e) {}
  p.armFetch(({ url }) => fpAllow(url) ? 'continue' : 'fail', 'fail');
  p.cdp('Page.navigate', { url: $URLJSON }).catch(() => {});
  const start = Date.now();
  let lastLen = -1, stable = 0;
  while (Date.now() - start < 15000) {
    let st = null;
    try { st = await p.evaluate(() => ({ rs: document.readyState, len: (document.body ? (document.body.innerText || '').length : 0), href: location.href })); } catch (e) {}
    if (st && /^chrome-error:/.test(st.href)) break;
    if (st && (st.rs === 'complete' || st.rs === 'interactive')) {
      if (st.len === lastLen) { stable++; if (stable >= 3) break; } else { stable = 0; lastLen = st.len; }
    }
    await new Promise(r => setTimeout(r, 250));
  }
  const href = await p.evaluate(() => location.href).catch(() => '');
  if (/^chrome-error:/.test(href) || href === 'about:blank') {
    console.log('UBCHECKNAVFAIL ' + href);
  } else {
    await p.elements();
    const r = await p.check($TARGETJSON, { want: "$WANT", waitMs: $WAIT_MS });
    console.log('UBCHECK ' + JSON.stringify(r));
  }
} finally {
  try { await t.finish({ keep: [] }); } catch (e) {}
}
EOF

EXTRA=""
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
fail_net() { echo "%%CHAIN%% lane=L1 mode=check status=fail code=F-NET elapsed_s=$(elapsed) chars=0 via=-$EXTRA"; exit 1; }
[ $rc -ne 0 ] && fail_net
grep -q '^UBCHECKNAVFAIL' "$RAW" && fail_net
LINE=$(grep -m1 '^UBCHECK ' "$RAW" | sed 's/^UBCHECK //')
[ -n "$LINE" ] || fail_net
FIELDS=$(printf '%s' "$LINE" | python3 -c '
import json, sys
r = json.load(sys.stdin)
def b(k):
    v = r.get(k)
    return "1" if v is True else ("0" if v is False else v)
status = "ok" if r.get("ok") else "fail"
if status == "ok":
    code = "-"
elif r.get("refuse") in ("element_not_found", "verify_gone", "invalid_selector"):
    code = "F-SELECTOR"
else:
    code = "F-CHECK"
parts = ["status=" + status, "code=" + code,
         "check=" + str(r.get("check", "gone")), "want=" + str(r.get("want", "on")),
         "changed=" + str(b("changed")), "clicks=" + str(r.get("clicks", 0)),
         "kind=" + str(r.get("kind") or "-"), "was=" + str(r.get("was", "gone")),
         "native=" + str(b("native")), "aria=" + str(b("aria")), "mixed=" + str(b("mixed"))]
if r.get("nav"): parts.append("nav=1")
if r.get("refuse"): parts.append("refuse=" + str(r["refuse"]))
print(" ".join(parts))
') || fail_net
STATUS=$(printf '%s' "$FIELDS" | sed -n 's/.*status=\(ok\|fail\).*/\1/p')
echo "%%CHAIN%% lane=L1 mode=check $FIELDS elapsed_s=$(elapsed) chars=0 via=-$EXTRA"
[ "$STATUS" = "ok" ] && exit 0 || exit 1
