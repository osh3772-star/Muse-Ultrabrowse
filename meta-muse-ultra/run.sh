#!/usr/bin/env bash
# meta-muse-ultra: Muse Ultra Browser (muse-ultra-browser) wrapper — redesigned 2026-11-24.
# Usage:
#   run.sh open <url>    — navigate + snapshot (structure, trimmed)
#   run.sh read <url>    — navigate + body text (full_page; viewport fallback x1)
#   run.sh open|read --lean <url> — lean mode: block Image/Font/Media requests
#                         via CDP Fetch (opt-in, default OFF; UB_LEAN=1 also works).
#                         Read-only text/structure tasks only — never for login,
#                         captcha or interactive work (pages can break).
#   run.sh '<JS>'        — arbitrary JS
#   run.sh -f script.js  — JS file
#   run.sh keep          — disable idle auto-stop (daemon stays up)
#   run.sh resume        — re-enable idle auto-stop
#   run.sh stop          — stop daemon now (shared relay stays up;
#                          stop-relay.sh stops it, explicitly only)
#   run.sh status        — daemon status
#   run.sh warm          — pre-start the daemon (skip cold start on next call)
#   keep-warm.sh         — resident keeper loop (systemd service
#                          muse-ultra-keeper): daemon+Chrome always up
#   run.sh batch <file>  — run several steps from a file in this one process
#                          (see batch.sh; one exec, daemon started once)
#   run.sh doctor [--smoke] — environment checks (see doctor.sh; --smoke boots
#                          a throwaway daemon on temp dirs for an eval round-trip)
#   run.sh pdf <url> <out.pdf> [--paper a4|letter|a3] [--landscape]
#                          [--no-background] [--margin mm] [--scale n]
#                          — print the page to PDF (see pdf.sh; first-party
#                          Fetch policy, %PDF- magic is the success test)
#   run.sh check <url> <ref|css> [--off] [--wait-ms N]
#                          — set a checkbox/radio/switch to the wanted
#                          state (see check.sh; reads first, clicks at
#                          most once, verifies — never a blind toggle)
# open/read/js print a final structured line:
#   %%CHAIN%% lane=L1 mode=<m> status=ok|fail code=<F-*|-> elapsed_s=<n> chars=<n> via=<full|viewport|->
# open/read lines also carry http=<status> when the daemon captured the
# document's response status; a status >= 400 fails as F-HTTP.
# Usage errors (unknown option, extra/missing argument) print one line
# to stderr and exit 2 before any daemon/socket contact.
# The launcher auto-starts its daemon on the first real call; do NOT pre-wait
# for the socket (the old ensure_daemon loop burned ~10s waiting for a socket
# that `muse-ultra-browser status` never creates — measured: direct cold 6.4s vs 19.9s).
# HARNESS (2026-11-26): the client is now cdp-client.mjs + cdp-daemon.mjs, a
# raw-CDP daemon in this directory — the ego-generation harness delivered the
# first Fetch.requestPaused event ~15s after navigation (measured on both the
# stock launcher and the ego-linux fork); raw CDP delivers it in ~80ms.
# See ~/workspace/ultra-harness-2026-11-26.md. Rollback: backup-harness-2026-11-26/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -f "$HERE/config.env" ] && set -a && . "$HERE/config.env" && set +a
export PATH="$HOME/.local/bin:$PATH"
# Environment resolution (Chromium, proxy, CA/NSS, dirs) lives in
# ub-config.sh — no machine-specific paths are hardcoded here.
. "$HERE/ub-config.sh"
# CHROME_PATH is what the daemon spawns as "Chrome". Default: this tree's
# chrome-wrapper.sh, which resolves the real binary/proxy/NSS from config.
# An explicit CHROME_PATH in config.env wins (wrapper or raw binary).
export CHROME_PATH="${CHROME_PATH:-$HERE/chrome-wrapper.sh}"
if [ ! -x "$CHROME_PATH" ]; then
  echo "run.sh: CHROME_PATH is not executable: $CHROME_PATH" >&2
  echo "run.sh: set CHROME_PATH in config.env (default: this tree's chrome-wrapper.sh)" >&2
  exit 1
fi
export MUSE_ULTRA_HEADLESS="${MUSE_ULTRA_HEADLESS:-1}"
# Chromium version for the UA / client-hints override in generated scripts,
# derived from the resolved binary so the fingerprint matches the install
# (falls back to the last verified version when resolution is impossible).
UB_CHROME_BIN=$(ub_resolve_chrome 2>/dev/null || true)
UB_CHROME_FULL=$(ub_chrome_full_version "$UB_CHROME_BIN" 2>/dev/null || true)
UB_CHROME_MAJOR="${UB_CHROME_FULL%%.*}"
[ -n "$UB_CHROME_MAJOR" ] || UB_CHROME_MAJOR=159
[ -n "$UB_CHROME_FULL" ] || UB_CHROME_FULL=159.0.8154.6
# Client timeout per call. Env-overridable (2026-12-03): multi-action
# scripts (several navigations + polling in one run) legitimately exceed
# 60s; callers that know their script is long can raise it instead of
# having the client killed mid-flight (the daemon now terminates such
# orphaned runs — see cdp-daemon.mjs runCtx note).
MUSE_ULTRA_TIMEOUT="${MUSE_ULTRA_TIMEOUT:-60}"
STATE="$HERE/.chain-state"
mkdir -p "$STATE"

arm_idle() {
  date +%s > "$STATE/last-used"
  if [ -f "$STATE/watchdog.pid" ]; then
    kill "$(cat "$STATE/watchdog.pid" 2>/dev/null)" 2>/dev/null || true
  fi
  IDLE_STOP_SEC="${IDLE_STOP_SEC:-600}" nohup "$HERE/idle-stop.sh" >/dev/null 2>&1 &
  echo $! > "$STATE/watchdog.pid"
  disown 2>/dev/null || true
}

# Argument guard (2026-12-03, adopted from pickle-ultra-browser P-69):
# an argument a command does not take is REFUSED (one line, exit 2)
# before any daemon/socket contact — never silently dropped. The costly
# shape was `read <url> --fp`: the trailing flag was ignored and the
# page loaded UNFILTERED while the caller believed it was strict.
usage_refuse() { # message
  echo "run.sh: $1" >&2
  exit 2
}

case "${1:-}" in
  keep)  [ $# -gt 1 ] && usage_refuse "keep takes no arguments"
         touch "$STATE/keep"; echo "idle auto-stop OFF (daemon will stay up)"; exit 0 ;;
  resume) [ $# -gt 1 ] && usage_refuse "resume takes no arguments"
         rm -f "$STATE/keep"; arm_idle; echo "idle auto-stop ON (${IDLE_STOP_SEC:-600}s)"; exit 0 ;;
  stop)  # Daemon only. The socat relay (:$UB_RELAY_PORT) is shared with other
         # instances/tools — stopping it here took their egress down too
         # (found 2026-11-26, doctor clean-install test). The relay stops
         # only via an explicit stop-relay.sh run.
         [ $# -gt 1 ] && usage_refuse "stop takes no arguments"
         # The client now escalates to signals when the daemon ignores the
         # stop request, and exits non-zero only if the daemon survived —
         # pass that on instead of always reporting success.
         STOPRC=0; node "$HERE/cdp-client.mjs" --stop || STOPRC=$?
         if [ -f "$STATE/watchdog.pid" ]; then
           kill "$(cat "$STATE/watchdog.pid" 2>/dev/null)" 2>/dev/null || true
         fi
         rm -f "$STATE/watchdog.pid"; exit $STOPRC ;;
  status) [ $# -gt 1 ] && usage_refuse "status takes no arguments"
         exec node "$HERE/cdp-client.mjs" --status ;;
  warm)
    [ $# -gt 1 ] && usage_refuse "warm takes no arguments"
    # Pre-start the daemon so the next real call skips the cold start.
    # Self-contained retry: the first client call can hit ECONNREFUSED on the
    # daemon socket while the daemon is still coming up (error text is on
    # stderr, not stdout — measured 2026-11-26).
    arm_idle
    WARMJS=$(mktemp /tmp/meta-muse-ultra-warm-XXXXXX.js)
    WARMERR=$(mktemp /tmp/meta-muse-ultra-warmerr-XXXXXX.txt)
    printf 'const t = await taskSpace("ub-warm");\nconst p = await t.newPage();\nawait t.finish({keep: []});\nconsole.log("ub-warm");\n' > "$WARMJS"
    WRC=0
    timeout 30 node "$HERE/cdp-client.mjs" < "$WARMJS" 2> "$WARMERR" || WRC=$?
    if [ $WRC -ne 0 ] && grep -qiE 'daemon\.sock|ECONNREFUSED' "$WARMERR" 2>/dev/null; then
      sleep 1; WRC=0
      timeout 30 node "$HERE/cdp-client.mjs" < "$WARMJS" 2> "$WARMERR" || WRC=$?
    fi
    [ -s "$WARMERR" ] && cat "$WARMERR" >&2
    rm -f "$WARMJS" "$WARMERR"
    if [ $WRC -eq 0 ]; then echo "daemon warm"; else echo "warm failed rc=$WRC" >&2; exit 1; fi
    exit 0 ;;
  doctor) shift; exec "$HERE/doctor.sh" "$@" ;;
  batch) shift; exec "$HERE/batch.sh" "$@" ;;
  pdf) shift; exec "$HERE/pdf.sh" "$@" ;;
  check) shift; exec "$HERE/check.sh" "$@" ;;
  api) shift; exec node "$HERE/api-server.mjs" "$@" ;;
esac

START=$(date +%s.%N)
elapsed() { awk -v s="$START" -v e="$(date +%s.%N)" 'BEGIN{printf "%.1f", e-s}'; }
result_line() { # mode status code chars via
  echo "%%CHAIN%% lane=L1 mode=$1 status=$2 code=$3 elapsed_s=$(elapsed) chars=$4 via=$5$RESEND_EXTRA$LANDED_EXTRA$HTTP_EXTRA${SETUP_EXTRA:-}${NAV_EXTRA:-}"
}
# Document type marker from the generated read/open script (UBCTYPE).
# Returns 0 when the document is not a page the read lane can extract
# (PDF, image, archive ...); the same text types L0 reads stay pages.
ub_ctype() { grep -m1 '^UBCTYPE ' "$1" 2>/dev/null | sed 's/^UBCTYPE //' | tr -cd 'a-z0-9.+/-' || true; }
ub_not_page() {
  local ct; ct=$(ub_ctype "$1")
  [ -n "$ct" ] || return 1
  case "$ct" in
    text/*|application/xhtml+xml|application/json|application/xml|application/javascript|application/x-javascript|application/ecmascript|application/*+json|application/*+xml) return 1 ;;
  esac
  return 0
}
detect_code() { # file chars -> prints F-IP|F-BOT|F-DETECT|- based on block markers
  # Corroboration (2026-11-27 audit fix, MUSE-001): a keyword alone does not
  # convict a long document — technical articles about blocking legitimately
  # contain these phrases (L0 measured false positive: 4,199-char HTTP-200
  # error guide -> F-IP). Real interstitials are short (measured Musinsa
  # challenge: 1,709 chars), so keyword verdicts require chars < 2500.
  # Same rule and phrase list as fetch.sh.
  # F-DETECT (2026-11-28, adopted from pickle-ultra-browser PUB-203): "-"
  # means "the detector looked and found nothing". A missing/unreadable
  # file or a grep error means the detector did not run — that is
  # F-DETECT, never a clean page.
  if [ ! -f "$1" ]; then echo F-DETECT; return; fi
  if [ "${2:-0}" -ge 2500 ]; then echo -; return; fi
  local rc1=0 rc2=0
  grep -qiE 'attention required|sorry, you have been blocked|access denied|접속이 일시적으로 제한|접속이 제한되었습니다|비정상적인 접근이 감지' "$1" || rc1=$?
  if [ $rc1 -eq 0 ]; then echo F-IP; return; fi
  if [ $rc1 -ge 2 ]; then echo F-DETECT; return; fi
  # F-RATE (2026-11-29): throttle wording on a short page, checked after
  # the block phrases (a rate phrase inside a block page is a block) and
  # before the bot phrases (a throttle page is not a challenge).
  local rc3=0
  grep -qiE 'too many requests|rate limit|rate limited|please slow down|slow down your requests|요청이 너무 많|잠시 후 다시 시도|アクセスが集中|リクエストが多すぎ|しばらくしてから' "$1" || rc3=$?
  if [ $rc3 -eq 0 ]; then echo F-RATE; return; fi
  if [ $rc3 -ge 2 ]; then echo F-DETECT; return; fi
  grep -qiE 'verify you are human|are you a robot|unusual traffic from your computer|just a moment|performing security verification|checking if the site connection is secure|verifying you are human|사람인지 확인하는 중|보안 확인 수행 중' "$1" || rc2=$?
  if [ $rc2 -eq 0 ]; then echo F-BOT; return; fi
  if [ $rc2 -ge 2 ]; then echo F-DETECT; return; fi
  echo -
}

. "$HERE/resend-policy.sh"
RESEND_EXTRA=""
LANDED_EXTRA=""
HTTP_EXTRA=""
run_client() { # script-file [class] -> runs the muse-ultra-browser client,
  # retrying exactly once when resend-policy.sh says the retry cannot
  # double the work. The historical case is the daemon socket race
  # (ECONNREFUSED while the daemon is still starting — the request never
  # arrived). The 2026-11-29 split adds the other end: a response lost
  # after a MUTATING script is never resent (the script may already have
  # run — outcome unknown, named in the verdict line), while a lost
  # read-only run is resent once. Client stderr is captured to a temp
  # file (the policy reads it) and replayed to our stderr.
  local infile="$1" class="${2:-mutating}" errf rc=0 decision
  errf=$(mktemp /tmp/meta-muse-ultra-err-XXXXXX.txt)
  timeout $MUSE_ULTRA_TIMEOUT node "$HERE/cdp-client.mjs" < "$infile" 2> "$errf" || rc=$?
  decision=$(ub_resend_decision "$class" "$rc" "$errf")
  case "$decision" in
    retry:*)
      sleep 1
      rc=0
      timeout $MUSE_ULTRA_TIMEOUT node "$HERE/cdp-client.mjs" < "$infile" 2> "$errf" || rc=$?
      RESEND_EXTRA=" resent=1"
      ;;
    no-retry:outcome_unknown)
      RESEND_EXTRA=" outcome_unknown=1"
      ;;
  esac
  if [ "$decision" = "no-retry:setup" ]; then
    SETUP_FAIL=1
    if grep -q 'no Chromium binary' "$errf" 2>/dev/null; then SETUP_EXTRA=" reason=no_chromium";
    else SETUP_EXTRA=" reason=chrome_start"; fi
  fi
  [ -s "$errf" ] && cat "$errf" >&2
  rm -f "$errf"
  return $rc
}

if [ "${1:-}" = "open" ] || [ "${1:-}" = "read" ]; then
  MODE=$1; shift
  LEAN=0; FP=0
  # Argument guard (P-69, 2026-12-03): --lean/--fp are the only options
  # and they belong BEFORE the URL. An unknown dash-arg is refused here
  # (it used to become the URL), and anything after the URL is refused
  # too (a trailing --fp used to be silently dropped, so the page loaded
  # unfiltered under a strict-mode assumption). `--` ends the options:
  # the next argument is the URL even if it starts with a dash.
  while [ $# -gt 0 ]; do
    case "$1" in
      --lean) LEAN=1; shift ;;
      --fp) FP=1; LEAN=1; shift ;;
      --) shift; break ;;
      -*) usage_refuse "$MODE: unknown option $1 (options: --lean --fp, before the URL)" ;;
      *) break ;;
    esac
  done
  [ "${UB_LEAN:-}" = "1" ] && LEAN=1
  [ "${UB_FP:-}" = "1" ] && { FP=1; LEAN=1; }
  URL="${1:-}"
  [ -n "$URL" ] || usage_refuse "usage: run.sh open|read [--lean] [--fp] <url>"
  shift
  if [ $# -gt 0 ]; then
    case "$1" in
      -*) usage_refuse "$MODE: unknown option $1 (options go before the URL)" ;;
      *) usage_refuse "$MODE: unexpected extra argument: $1" ;;
    esac
  fi
  [ "$LEAN" = "1" ] && echo "run.sh: lean mode (Image/Font/Media requests blocked via CDP Fetch)" >&2
  arm_idle
  URLJSON=$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$URL")
  BASEJSON=$(python3 -c 'import json,sys; from urllib.parse import urlparse; h=(urlparse(sys.argv[1]).hostname or "").lower(); p=h.split("."); sl={"co","or","go","ac","ne","pe","re","hs","ms","es","sc","kg"}; n=3 if len(p)>=3 and p[-1]=="kr" and p[-2] in sl else 2; print(json.dumps(".".join(p[-n:]) if len(p)>=n else h))' "$URL")
  HOSTSJSON=$(python3 -c 'import json,sys; from urllib.parse import urlparse; h=(urlparse(sys.argv[1]).hostname or "").lower(); bare=h[4:] if h.startswith("www.") else h; print(json.dumps(sorted({h, bare, "www."+bare})))' "$URL")
  [ "$FP" = "1" ] && echo "run.sh: first-party strict mode (only exact hosts $HOSTSJSON continue; subdomains and all third-party hosts blocked via CDP Fetch)" >&2
  # Navigation block injected into the generated script. Normal mode: the
  # existing p.goto line, unchanged. Lean/FP mode: Fetch.enable (bare
  # pattern) + a daemon-side armed Fetch policy + fire-and-forget
  # Page.navigate + a readyState settle poll. History: the pre-harness-swap
  # pump answered paused requests from the script via p.events(), which
  # only worked because the old harness delivered events ~15s late; over
  # raw CDP that pattern deadlocks (see cdp-daemon.mjs armFetch note).
  if [ "$LEAN" = "1" ]; then
    NAVBLOCK=$(cat <<'LEANEOF'
  // Bare Fetch pattern (no resourceType): Chrome 159's Fetch domain rejects
  // several resourceType values in the filter list (TextTrack first) with
  // "Unknown resource type in fetch filter" — a typed list either throws
  // (17 types) or silently narrows coverage. The bare pattern pauses every
  // request the Fetch domain can pause, incl. CORS preflights (which surface
  // as XHR/OPTIONS). WebSocket handshakes are NOT paused by the Fetch domain
  // at all (measured 2026-11-26) — a Chrome-level limit, same for any driver.
  try { await p.cdp('Fetch.enable', { patterns: [{ urlPattern: '*', requestStage: 'Request' }] }); } catch (e) {}
  // Paused requests are answered daemon-side by the armed policy the instant
  // they arrive. Answering from this script via events()+cdp() deadlocks:
  // the pump's Runtime.evaluate is queued until the navigation commits, and
  // the commit waits for the Fetch answer (measured 2026-11-26).
  let leanLastPausedAt = Date.now();
  let leanPausedTotal = 0;
  p.armFetch(({ resourceType }) => {
    leanPausedTotal++; leanLastPausedAt = Date.now();
    return (resourceType === 'Image' || resourceType === 'Font' || resourceType === 'Media') ? 'fail' : 'continue';
  }, 'continue');
  // Fire-and-forget navigate; the settle poll below watches readyState/href.
  // errorText (DNS, refused, proxy tunnel ...) is kept for the verdict.
  p.cdp('Page.navigate', { url: __URLJSON__ }).then(r => { if (r && r.errorText) __navErr = r.errorText; }).catch(() => {});
  {
    const pumpStart = Date.now();
    const pumpDeadline = pumpStart + 45000;
    let sawNav = false;
    while (Date.now() < pumpDeadline) {
      let st = null;
      try { st = await p.evaluate(() => ({ rs: document.readyState, href: location.href })); } catch (e) {}
      if (__navErr) break;
      if (st && st.href && st.href !== 'about:blank') sawNav = true;
      if (sawNav && st && st.rs === 'complete' && Date.now() - leanLastPausedAt > 400 && Date.now() - pumpStart > 1000) break;
      if (!sawNav && leanPausedTotal === 0 && Date.now() - pumpStart > 8000) break; // navigation never started
      await new Promise(r => setTimeout(r, 100));
    }
  }
  p.disarmFetch();
  try { await p.cdp('Fetch.disable'); } catch (e) {}
LEANEOF
)
    NAVBLOCK=${NAVBLOCK/__URLJSON__/"$URLJSON"}
    if [ "$FP" = "1" ]; then
      # First-party variant: intercept every resource type the harness
      # accepts. Continue only requests whose host EXACTLY matches the
      # target host (or its www/bare variant, see HOSTSJSON) — subdomains
      # are blocked too, they carded in the 2026-11-24 leak. Fail all other
      # hosts before they leave the browser, so no connection to them is
      # ever attempted. Image/Font/Media still fail even when first-party
      # (lean behaviour).
      NAVBLOCK=$(cat <<'FPEOF'
  const FP_HOSTS = __HOSTSJSON__;
  const fpAllow = (u) => { try { const h = new URL(u).hostname.toLowerCase(); return FP_HOSTS.includes(h); } catch (e) { return true; } };
  // Bare pattern (see the lean block for why typed lists are wrong on
  // Chrome 159). Host policy unchanged: only the exact target host (or its
  // www/bare variant) continues — subdomains fail too, they carded in the
  // 2026-11-24 leak. Image/Font/Media fail even when first-party.
  try { await p.cdp('Fetch.enable', { patterns: [{ urlPattern: '*', requestStage: 'Request' }] }); } catch (e) {}
  // Daemon-side armed policy answers each paused request the instant it
  // arrives (script-side answering via events() deadlocks against the
  // pump's Runtime.evaluate — measured 2026-11-26). The closure updates
  // the settle-poll counters directly.
  let fpLastPausedAt = Date.now();
  let fpPausedTotal = 0;
  // A Document the policy fails is where a redirect tried to take the
  // page (2026-12 round 2): the navigation then ends in
  // ERR_BLOCKED_BY_CLIENT, which is our own policy, not the network.
  let fpBlockedDoc = '';
  p.armFetch(({ resourceType, url }) => {
    fpPausedTotal++; fpLastPausedAt = Date.now();
    if (resourceType === 'Document' && !fpAllow(url) && !fpBlockedDoc) fpBlockedDoc = url;
    return (resourceType === 'Image' || resourceType === 'Font' || resourceType === 'Media' || !fpAllow(url)) ? 'fail' : 'continue';
  }, 'fail');
  p.cdp('Page.navigate', { url: __URLJSON__ }).then(r => { if (r && r.errorText) __navErr = r.errorText; }).catch(() => {});
  {
    const pumpStart = Date.now();
    const pumpDeadline = pumpStart + 45000;
    let sawNav = false;
    while (Date.now() < pumpDeadline) {
      let st = null;
      try { st = await p.evaluate(() => ({ rs: document.readyState, href: location.href })); } catch (e) {}
      if (__navErr) break;
      if (st && st.href && st.href !== 'about:blank') sawNav = true;
      if (sawNav && st && st.rs === 'complete' && Date.now() - fpLastPausedAt > 400 && Date.now() - pumpStart > 1000) break;
      if (!sawNav && fpPausedTotal === 0 && Date.now() - pumpStart > 8000) break; // navigation never started
      await new Promise(r => setTimeout(r, 100));
    }
  }
  if (__navErr === 'net::ERR_BLOCKED_BY_CLIENT' && fpBlockedDoc) console.log('UBFPBLOCKED ' + fpBlockedDoc);
  // NOTE: Fetch interception + the armed policy intentionally STAY ACTIVE
  // after the settle poll. Extraction runs next, then the page is closed by
  // taskSpace finish. Any late request the page fires in between is failed
  // by the policy and never leaves the browser — disabling Fetch here
  // leaked delayed third-party beacons out (measured 2026-11-24: taboola/
  // dable/criteo hosts carded seconds after the read finished).
FPEOF
)
      NAVBLOCK=${NAVBLOCK/__URLJSON__/"$URLJSON"}
      NAVBLOCK=${NAVBLOCK/__HOSTSJSON__/"$HOSTSJSON"}
    fi
    # Lean extraction replaces the bridge snapshot: p.snapshot hangs after a
    # Fetch-paused navigation (the bridge's navigation bookkeeping never
    # settles — measured across goto load/domcontentloaded/commit and raw
    # Page.navigate variants). Raw evaluate/CDP extraction works fine.
    if [ "$MODE" = "read" ]; then
      LOGCALL="console.log('UBLANDEDURL ' + await p.evaluate('location.href')); console.log(await p.evaluate(() => { const b = document.body; if (!b) return ''; return b.innerText || b.textContent || ''; }));"
    else
      LOGCALL=$(cat <<'OUTEOF'
console.log(await p.evaluate(() => {
  const out = [];
  out.push('title: ' + document.title);
  out.push('url: ' + location.href);
  const els = document.querySelectorAll('h1,h2,h3,h4,a[href],button,input,select,textarea,[role="button"]');
  let n = 0;
  for (const el of els) {
    if (n >= 400) { out.push('... (outline truncated at 400 entries)'); break; }
    const tag = el.tagName.toLowerCase();
    const label = (el.innerText || el.value || el.getAttribute('aria-label') || el.getAttribute('placeholder') || '').trim().replace(/\s+/g, ' ').slice(0, 80);
    if (tag === 'a') { out.push('link "' + label + '" -> ' + el.getAttribute('href')); n++; }
    else if (tag === 'input' || tag === 'select' || tag === 'textarea') { out.push(tag + ' [name=' + (el.getAttribute('name') || '') + '] "' + label + '"'); n++; }
    else if (tag === 'button' || el.getAttribute('role') === 'button') { out.push('button "' + label + '"'); n++; }
    else { out.push(tag + ' "' + label + '"'); n++; }
  }
  return out.join('\n');
}));
OUTEOF
)
    fi
  else
    # goto throws "net_error: <errorText>" when the navigation itself
    # failed; any other throw (load timeout) means it committed, so the
    # page is still read.
    NAVBLOCK="  try { await p.goto($URLJSON); } catch (e) { const __m = /^net_error: (\\S+)/.exec(String((e && e.message) || '')); if (__m) __navErr = __m[1]; }"
    if [ "$MODE" = "read" ] && [ "${UB_READ_EARLY:-1}" != "0" ]; then
      # Read on text, not on load (2026-12 round 3): goto waits for the
      # load event, i.e. for every image, font and late script. A read
      # needs the document's text, which is there once the HTML is parsed
      # (readyState leaves 'loading'). Measured on a GitHub repo page: load
      # 3.7-4.4s, text complete and stable at 1.3-1.6s. The body settle
      # poll below still waits out late renders. No read while the HTML is
      # still arriving, however long the body already is: a server that
      # pauses mid-document would be cut (tests/server.py /stream). Same
      # 15s cap as goto. UB_READ_EARLY=0 restores goto.
      NAVBLOCK=$(cat <<'EARLYEOF'
  {
    const __nav = p.cdp('Page.navigate', { url: __URLJSON__ }).then(r => { if (r && r.errorText) __navErr = r.errorText; }).catch(() => {});
    const navStart = Date.now();
    let sawNav = false;
    while (Date.now() - navStart < 15000) {
      if (__navErr) break;
      let st = null;
      try { st = await p.evaluate(() => ({ rs: document.readyState, href: location.href, n: document.body ? (document.body.innerText || '').length : 0 })); } catch (e) {}
      if (__navErr) break;
      if (st && st.href && st.href !== 'about:blank') sawNav = true;
      if (sawNav && st && st.rs !== 'loading') break;
      // 10ms for the first second: a fast page parses in tens of ms,
      // and a 50ms step there cost more than goto's own wait.
      await new Promise(r => setTimeout(r, Date.now() - navStart < 1000 ? 10 : 50));
    }
    await Promise.race([__nav, new Promise(r => setTimeout(r, 1000))]);
  }
EARLYEOF
)
      NAVBLOCK=${NAVBLOCK/__URLJSON__/"$URLJSON"}
    fi
  fi
  # Body settle poll (2026-11-27): the readyState settle above (or goto's
  # load event in normal mode) can return before an SPA hydrates —
  # measured on a Musinsa campaign page: innerText 1 char at load,
  # ~2,900 chars 2s later, which surfaced as F-EMPTY. Before extraction,
  # poll the body text length: stop when it reaches 1500 chars or stops
  # growing (round 3: quiet for UB_SETTLE_QUIET_MS after load, or 750ms
  # while still loading, so a not-yet-started hydration is not mistaken
  # for stable), capped at UB_SETTLE_MS (default 4000). UB_SETTLE=0 disables. Pages that are
  # already complete exit on the stable polls, so fast pages do not pay
  # the cap.
  # Short bodies are not trusted as stable (2026-12 fix): a page that
  # fills in after ~0.8s held an empty body for the whole 750ms dwell and
  # was read as F-EMPTY (open snapshotted it as ok). Stability now counts
  # only once the body has UB_SETTLE_MIN_CHARS (default 100, the read
  # lane's F-EMPTY line); a shorter body keeps polling up to the cap. Only
  # pages that would have failed as empty pay the extra wait.
  SETTLE_MS=4000
  [ "${UB_SETTLE:-}" = "0" ] && SETTLE_MS=0
  [ -n "${UB_SETTLE_MS:-}" ] && SETTLE_MS=$UB_SETTLE_MS
  SETTLEBLOCK=$(cat <<'SETLEOF'
  if (!__navErr && __isPage) {
    const settleMaxMs = __SETTLE_MS__;
    if (settleMaxMs > 0) {
      // Change detection (2026-12 round 3) instead of a fixed dwell: poll
      // every 100ms and stop once the body has not changed for
      // UB_SETTLE_QUIET_MS (250) after the page finished loading, or for
      // 750ms while it is still loading (the old minimum dwell, now
      // measured as quiet time). A 500-char page read went 1.05s -> 0.61s.
      const settleStart = Date.now();
      let settleLastLen = -1, settleChangedAt = Date.now();
      while (Date.now() - settleStart < settleMaxMs) {
        let st = null;
        try { st = await p.evaluate(() => ({ n: document.body ? (document.body.innerText || '').length : 0, rs: document.readyState })); } catch (e) {}
        const now = Date.now();
        if (st) {
          if (st.n >= 1500) break;
          if (st.n !== settleLastLen) { settleLastLen = st.n; settleChangedAt = now; }
          const quiet = now - settleChangedAt;
          if (st.n >= __SETTLE_MIN__ && ((st.rs === 'complete' && quiet >= __SETTLE_QUIET__) || quiet >= 750)) break;
        }
        await new Promise(r => setTimeout(r, 100));
      }
    }
  }
SETLEOF
)
  SETTLE_MIN=100
  [ -n "${UB_SETTLE_MIN_CHARS:-}" ] && SETTLE_MIN=$UB_SETTLE_MIN_CHARS
  case "$SETTLE_MS" in ''|*[!0-9]*) SETTLE_MS=4000 ;; esac
  case "$SETTLE_MIN" in ''|*[!0-9]*) SETTLE_MIN=100 ;; esac
  SETTLEBLOCK=${SETTLEBLOCK/__SETTLE_MS__/$SETTLE_MS}
  SETTLE_QUIET=${UB_SETTLE_QUIET_MS:-250}
  case "$SETTLE_QUIET" in ''|*[!0-9]*) SETTLE_QUIET=250 ;; esac
  SETTLEBLOCK=${SETTLEBLOCK/__SETTLE_QUIET__/$SETTLE_QUIET}
  # __SETTLE_MIN__ is filled per attempt in run_attempt (see the retry note).
  TMPJS=$(mktemp /tmp/meta-muse-ultra-XXXXXX.js)
  RAW=$(mktemp /tmp/meta-muse-ultra-raw-XXXXXX.txt)
  OUT=$(mktemp /tmp/meta-muse-ultra-out-XXXXXX.txt)
  trap 'rm -f "$TMPJS" "$RAW" "$OUT"' EXIT

  run_attempt() { # snapcall trimmode [settle_min] -> fills $OUT, returns museUltra rc
    local snapcall="$1" trim="$2" smin="${3:-$SETTLE_MIN}"
    local logline="console.log($snapcall);"
    local settleblock=${SETTLEBLOCK/__SETTLE_MIN__/"$smin"}
    [ "$LEAN" = "1" ] && logline="$LOGCALL"
    cat > "$TMPJS" <<EOF
let t;
try {
  t = await taskSpace("ub" + Date.now());
  const p = await t.newPage();
  try { await p.cdp('Emulation.setUserAgentOverride', {
    userAgent: 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/${UB_CHROME_MAJOR}.0.0.0 Safari/537.36',
    acceptLanguage: 'ko-KR,ko,en-US,en',
    platform: 'Linux',
    userAgentMetadata: {
      brands: [{brand: 'Google Chrome', version: '${UB_CHROME_MAJOR}'}, {brand: 'Chromium', version: '${UB_CHROME_MAJOR}'}, {brand: 'Not A(Brand', version: '8'}],
      fullVersionList: [{brand: 'Google Chrome', version: '${UB_CHROME_FULL}'}, {brand: 'Chromium', version: '${UB_CHROME_FULL}'}, {brand: 'Not A(Brand', version: '8.0.0.0'}],
      fullVersion: '${UB_CHROME_FULL}',
      platform: 'Linux', platformVersion: '', architecture: 'x86', model: '', mobile: false, bitness: '64', wow64: false
    }
  }); } catch (e) { /* wrapper flags + profile prefs still guarantee defaults */ }
  let __navErr = '';
$NAVBLOCK
  // Navigation failure (2026-12 fix): Chrome renders its own error page
  // (chrome-error://chromewebdata/) whose text used to be read back as the
  // body with status=ok. The errorText from Page.navigate names the
  // cause; the chrome-error: URL is the fallback signal.
  if (!__navErr) { try { const __h = await p.evaluate('location.href'); if (/^chrome-error:/.test(String(__h))) __navErr = 'chrome-error'; } catch (e) {} }
  if (__navErr) console.log('UBNAVERR ' + __navErr);
  // Document type (2026-12 round 2): a PDF (or image, archive ...) opened
  // in the browser has no page text; it used to wait out the settle cap
  // and come back F-EMPTY. Named here, judged F-TYPE by run.sh like L0.
  let __ctype = '';
  if (!__navErr) { try { __ctype = String(await p.evaluate('document.contentType') || '').toLowerCase(); } catch (e) {} }
  if (__ctype) console.log('UBCTYPE ' + __ctype);
  const __isPage = !__ctype || /^(text\/|application\/(xhtml\+xml|json|xml|javascript|x-javascript|ecmascript)$|application\/[a-z0-9.+-]*\+(json|xml)$)/.test(__ctype);
$settleblock
  try { const __hs = await p.httpStatus(); if (__hs) console.log('UBHTTPSTATUS ' + __hs); } catch (e) {}
  try { const __auth = await p.evaluate(() => { const pw = !!document.querySelector('input[type="password"]'); if (!pw) return ''; const lp = /(log[-_]?in|sign[-_]?in)/i.test(location.pathname); const bl = document.body ? (document.body.innerText || '').length : 0; return (lp || bl < 2000) ? 'UBAUTHSENTINEL' : ''; }); if (__auth) console.log(__auth); } catch (e) {}
  $logline
} finally {
  if (t) { try { await t.finish({keep: []}); } catch (e) {} }
}
EOF
    local rc=0
    run_client "$TMPJS" readonly > "$RAW" || rc=$?
    if [ $rc -eq 0 ]; then
      if [ "$LEAN" = "1" ]; then cp "$RAW" "$OUT";
      else python3 "$HERE/snaptrim.py" "$trim" < "$RAW" > "$OUT" || cp "$RAW" "$OUT"; fi
    fi
    return $rc
  }

  VIA=-
  if [ "$MODE" = "read" ]; then
    RC=0; run_attempt 'await p.snapshot({scope: "full_page"})' text || RC=$?
    VIA=full
    [ "$LEAN" = "1" ] && VIA=lean
    CHARS=0; [ $RC -eq 0 ] && CHARS=$(wc -m < "$OUT")
    if [ "$LEAN" != "1" ] && [ "${SETUP_FAIL:-0}" != "1" ] && ! grep -q '^UBNAVERR ' "$RAW" 2>/dev/null && ! ub_not_page "$RAW" && { [ $RC -ne 0 ] || [ "$CHARS" -lt 100 ]; }; then
      # same-lane different attempt: viewport snapshot (giant pages time out on full_page)
      # A short body on attempt 1 already waited out the late-render
      # settle (up to UB_SETTLE_MS for a body under UB_SETTLE_MIN_CHARS);
      # the retry re-navigates the same page, so it must not pay that wait
      # again (2026-12 round 2: short pages and PDFs went 2.2s -> 8.8s).
      # After a failed attempt 1 (rc != 0, e.g. a giant page) nothing was
      # waited out yet, so the retry keeps the full settle.
      RSMIN=$SETTLE_MIN; [ $RC -eq 0 ] && RSMIN=0
      RC2=0; run_attempt 'await p.snapshot()' text "$RSMIN" || RC2=$?
      CHARS2=0; [ $RC2 -eq 0 ] && CHARS2=$(wc -m < "$OUT")
      if [ $RC2 -eq 0 ] && [ "$CHARS2" -ge "$CHARS" ]; then RC=$RC2; CHARS=$CHARS2; VIA=viewport; fi
    fi
  else
    RC=0; run_attempt 'await p.snapshot()' trim || RC=$?
    [ "$LEAN" = "1" ] && VIA=lean
    CHARS=0; [ $RC -eq 0 ] && CHARS=$(wc -m < "$OUT")
  fi

  # HTTP status of the landed document (2026-12-03, adopted from
  # pickle-ultra-browser P-61): the daemon records the main frame's
  # Document response per page; the generated script reports it as a
  # UBHTTPSTATUS marker. Lookups are fail-safe (|| true) — see the
  # landed-host note below for the silent death a bare grep caused here.
  HTTPSTATUS=$(grep -m1 '^UBHTTPSTATUS ' "$RAW" 2>/dev/null | sed 's/^UBHTTPSTATUS //' || true)
  case "$HTTPSTATUS" in ''|*[!0-9]*) HTTPSTATUS="" ;; esac
  [ -n "$HTTPSTATUS" ] && HTTP_EXTRA=" http=$HTTPSTATUS"
  if grep -q '^UBHTTPSTATUS ' "$OUT" 2>/dev/null; then
    sed -i '/^UBHTTPSTATUS /d' "$OUT"
    CHARS=$(wc -m < "$OUT")
  fi
  # Navigation error marker (see the generated script). Only the error
  # code's characters are kept for the verdict line.
  NAVERR=$(grep -m1 '^UBNAVERR ' "$RAW" 2>/dev/null | sed 's/^UBNAVERR //' | tr -cd 'A-Za-z0-9_:.-' || true)
  NAV_EXTRA=""
  [ -n "$NAVERR" ] && NAV_EXTRA=" nav_error=$NAVERR"
  if grep -q '^UBNAVERR ' "$OUT" 2>/dev/null; then
    sed -i '/^UBNAVERR /d' "$OUT"
    CHARS=$(wc -m < "$OUT")
  fi

  # Agent-first output contract: success -> body + result line, exit 0.
  # Failure -> result line ONLY (no body: block pages/empty shells are wasted
  # tokens), exit 1. UB_DEBUG=1 sends the failed body to stderr for diagnosis.
  # Proxy refusal (2026-12-17): Chrome's tunnel/proxy-auth errors are the
  # egress proxy's answer, not the network. ub_nav_proxy_verdict asks the
  # proxy once more for its status; F-PROXY when it refused, F-NET (with
  # proxy_status=) when it failed upstream.
  PROXYV=""
  if [ -n "$NAVERR" ]; then
    PROXYV=$(ub_nav_proxy_verdict "$NAVERR" "$URL" || true)
    [ -n "$PROXYV" ] && [ "${PROXYV#* }" != "-" ] && NAV_EXTRA="$NAV_EXTRA proxy_status=${PROXYV#* }"
  fi
  if [ $RC -ne 0 ]; then
    if [ $RC -eq 124 ]; then CODE=F-TIMEOUT;
    elif grep -q 'invalid_selector:' "$RAW" 2>/dev/null; then CODE=F-SELECTOR;
    elif [ "${SETUP_FAIL:-0}" = "1" ]; then CODE=F-SETUP;
    elif [ -n "$PROXYV" ]; then CODE="${PROXYV%% *}";
    else CODE=F-NET; fi
    head -30 "$RAW" >&2
    result_line "$MODE" fail "$CODE" 0 "$VIA"
    exit 1
  fi
  # Landed-host fields (2026-11-30, adopted from pickle-ultra-browser
  # 13차 A2): when the final URL's host differs from the requested host,
  # the verdict line says so. Sources, in order: the UBLANDEDURL marker
  # the lean/fp read script prints (its extraction is body-only, so no
  # url: line exists), then the snapshot's url: line. EVERY lookup here
  # is fail-safe (|| true): run.sh runs under set -euo pipefail, and a
  # bare grep miss in this command substitution killed the whole read
  # silently — no body, no verdict, exit 1 — for every lean/fp read
  # (found 2026-11-30; the suite had no lean/fp read coverage).
  LANDED_EXTRA=""
  FINALURL=$(grep -m1 '^UBLANDEDURL ' "$RAW" 2>/dev/null | sed 's/^UBLANDEDURL //' || true)
  if [ -z "$FINALURL" ]; then
    FINALURL=$(grep -m1 '^url: ' "$RAW" 2>/dev/null | sed 's/^url: //' || true)
  fi
  if grep -q '^UBLANDEDURL ' "$OUT" 2>/dev/null; then
    sed -i '/^UBLANDEDURL /d' "$OUT"
    CHARS=$(wc -m < "$OUT")
  fi
  if [ -n "$FINALURL" ]; then
    LANDED_EXTRA=$(python3 -c 'import sys; from urllib.parse import urlparse; a=(urlparse(sys.argv[1]).hostname or "").lower(); b=(urlparse(sys.argv[2]).hostname or "").lower(); print(f" landed_elsewhere=1 from_host={a} to_host={b}" if a and b and a != b else "")' "$URL" "$FINALURL" 2>/dev/null || true)
  fi
  # Navigation failed (2026-12 fix): the body is Chrome's own error page,
  # never the site. F-NET, exit 1, no body. An error status from the server
  # itself (an empty 4xx/5xx shows Chrome's page too) stays F-HTTP below.
  FPBLOCKED=$(grep -m1 '^UBFPBLOCKED ' "$RAW" 2>/dev/null | sed 's/^UBFPBLOCKED //' || true)
  sed -i '/^UBFPBLOCKED /d;/^UBCTYPE /d' "$OUT" 2>/dev/null || true
  CHARS=$(wc -m < "$OUT")
  if [ -n "$NAVERR" ] && ! { [ -n "$HTTPSTATUS" ] && [ "$HTTPSTATUS" -ge 400 ]; }; then
    [ "${UB_DEBUG:-}" = "1" ] && cat "$OUT" >&2
    LANDED_EXTRA=""  # chrome-error:// is not a place the site sent us
    # First-party strict mode failed the redirect target itself (2026-12
    # round 2): that is our own policy, not the network. Say where the
    # site tried to send us, as the landed fields always did for --fp.
    if [ "$NAVERR" = "net::ERR_BLOCKED_BY_CLIENT" ] && [ -n "$FPBLOCKED" ]; then
      LANDED_EXTRA=$(python3 -c 'import sys; from urllib.parse import urlparse; a=(urlparse(sys.argv[1]).hostname or "").lower(); b=(urlparse(sys.argv[2]).hostname or "").lower(); print(f" landed_elsewhere=1 from_host={a} to_host={b}" if a and b and a != b else "")' "$URL" "$FPBLOCKED" 2>/dev/null || true)
      LANDED_EXTRA="$LANDED_EXTRA fp_blocked=1"
      result_line "$MODE" fail F-EMPTY 0 "$VIA"; exit 1
    fi
    NAVCODE=F-NET; [ -n "$PROXYV" ] && NAVCODE="${PROXYV%% *}"
    result_line "$MODE" fail "$NAVCODE" 0 "$VIA"; exit 1
  fi
  # Not a page (2026-12 round 2): a PDF or other file the browser opened
  # has no text to read. F-TYPE with the type named, like L0; a PDF goes
  # to pdf.sh (chain.sh says so in next_action).
  if ub_not_page "$RAW"; then
    LANDED_EXTRA="$LANDED_EXTRA ctype=$(ub_ctype "$RAW")"
    result_line "$MODE" fail F-TYPE 0 "$VIA"; exit 1
  fi
  # Login wall (2026-11-27 audit fix, MUSE-002): the generated script probes
  # the live DOM for a password field (dynamic forms included) and prints a
  # sentinel when the page is a login wall — password field AND (login-ish
  # path OR short body). A public page embedding a login form in a long
  # article does not trip it. The sentinel line is stripped from the body.
  # (the sentinel is checked in $RAW too: snaptrim drops unrecognized lines
  # from the non-lean snapshot stream, measured 2026-11-27)
  if grep -qx 'UBAUTHSENTINEL' "$OUT" 2>/dev/null || grep -qx 'UBAUTHSENTINEL' "$RAW" 2>/dev/null; then
    sed -i '/^UBAUTHSENTINEL$/d' "$OUT"
    CHARS=$(wc -m < "$OUT")
    [ "${UB_DEBUG:-}" = "1" ] && cat "$OUT" >&2
    result_line "$MODE" fail F-AUTH "$CHARS" "$VIA"; exit 1
  fi
  # F-HTTP (2026-12-03, P-61): the server answered the document itself
  # with an error status — the body is an error page however plausible
  # it reads, so this outranks the content detectors below. It runs
  # after F-AUTH on purpose: a password-wall DOM signal is more
  # specific than a status (a login page can ride a 401), and chain's
  # vault routing keys on F-AUTH.
  if [ -n "$HTTPSTATUS" ] && [ "$HTTPSTATUS" -ge 400 ]; then
    [ "${UB_DEBUG:-}" = "1" ] && cat "$OUT" >&2
    result_line "$MODE" fail F-HTTP "$CHARS" "$VIA"; exit 1
  fi
  CODE=$(detect_code "$OUT" "$CHARS")
  if [ "$CODE" != "-" ]; then
    [ "${UB_DEBUG:-}" = "1" ] && cat "$OUT" >&2
    if [ "$CODE" = "F-RATE" ]; then
      # Note the window so a following L0 fetch cools down (ratewin.py).
      RHOST=$(python3 -c 'import sys; from urllib.parse import urlparse; print((urlparse(sys.argv[1]).hostname or "").lower())' "$URL" 2>/dev/null)
      [ -n "$RHOST" ] && python3 "$HERE/ratewin.py" note "$RHOST" "${UB_RATE_WINDOW_MS:-15000}" >/dev/null 2>&1
    fi
    result_line "$MODE" fail "$CODE" "$CHARS" "$VIA"; exit 1
  fi
  if [ "$MODE" = "read" ] && [ "$CHARS" -lt 100 ]; then
    [ "${UB_DEBUG:-}" = "1" ] && cat "$OUT" >&2
    result_line "$MODE" fail F-EMPTY "$CHARS" "$VIA"; exit 1
  fi
  cat "$OUT"
  printf '\n'  # keep the result line at a line start for parsers
  result_line "$MODE" ok - "$CHARS" "$VIA"
  exit 0
fi

arm_idle
if [ "${1:-}" = "-f" ]; then
  # Argument guard (P-69/P-82): -f takes exactly one script file. A
  # missing value used to die as a bare "unbound variable" shell error;
  # extra arguments were silently dropped.
  { [ -n "${2:-}" ] && [ $# -eq 2 ]; } || usage_refuse "usage: run.sh -f <script.js>"
  RC=0; run_client "$2" || RC=$?
  result_line js "$([ $RC -eq 0 ] && echo ok || echo fail)" "$([ $RC -eq 124 ] && echo F-TIMEOUT || echo -)" 0 -
  [ $RC -eq 0 ] && exit 0 || exit 1
fi
if [ -n "${1:-}" ]; then
  # Argument guard (P-69): the bare-JS form takes exactly one argument;
  # extras used to be silently dropped (a mistyped subcommand plus its
  # arguments read as "the JS ran").
  [ $# -eq 1 ] || usage_refuse "unexpected extra argument: $2 (run.sh takes one JS string, or -f <file>)"
  # file redirect input (piped stdin makes the muse-ultra-browser client hang)
  TMPJS=$(mktemp /tmp/meta-muse-ultra-XXXXXX.js)
  printf '%s\n' "$1" > "$TMPJS"
  RC=0; run_client "$TMPJS" || RC=$?
  rm -f "$TMPJS"
  result_line js "$([ $RC -eq 0 ] && echo ok || echo fail)" "$([ $RC -eq 124 ] && echo F-TIMEOUT || echo -)" 0 -
  [ $RC -eq 0 ] && exit 0 || exit 1
fi
exec timeout $MUSE_ULTRA_TIMEOUT node "$HERE/cdp-client.mjs"
