#!/usr/bin/env bash
# Regression tests for the defects fixed in the 2026-11-27 audit pass,
# plus the 2026-11-28 pickle-adopt surface (F-DETECT, fail-closed password
# guard, daemon start lock, vault-match + chain vault routing, vault-login
# mock flows incl. the CAPTCHA answer-file bridge — all local fixtures,
# fake credentials only).
# Scope is deliberately narrow: one test per FIXED defect (MUSE-001, 002,
# 005, 006, 007-partial, 008, 015 + L0/L1 phrase unification). The audit's
# full A-E matrix and 30-run benchmarks were judged disproportionate for a
# single-agent local tool and are NOT implemented (see audit report).
#
# Everything runs against a local HTTP server (tests/server.py) in a temp
# copy of this tree with the egress proxy blanked — no external network, no
# contact with the real profile or route cache.
# Usage: tests/run_tests.sh   (UB_TEST_SKIP_L1=1 skips the daemon tests)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(dirname "$HERE")"
T=$(mktemp -d /tmp/ub-tests-XXXXXX)
# Isolate the suite's daemon (own socket + state) so a resident
# keep-warm daemon on the real state dir is never stopped, revived or
# talked to by the tests — and the suite never kills the live daemon.
export MUSE_ULTRA_STATE_DIR="$T/state"
# doctor's proxy round-trip probe would reach the internet; the suite
# turns it on only against its own local fake proxy.
export UB_DOCTOR_PROBE=0
PORT=8937
PASS=0; FAIL=0
cleanup() {
  [ -f "$T/kw.pid" ] && kill "$(cat "$T/kw.pid")" 2>/dev/null
  "$T/run.sh" stop >/dev/null 2>&1 || true
  fuser -k "$PORT/tcp" 2>/dev/null || true
  fuser -k "18981/tcp" 2>/dev/null || true
  fuser -k "18983/tcp" "18984/tcp" 2>/dev/null || true
  pkill -f "^bash $T/idle-stop.sh" 2>/dev/null || true
  pkill -f "^bash $T/stubtree/idle-stop.sh" 2>/dev/null || true
  pkill -f "^bash $T/kwtree/idle-stop.sh" 2>/dev/null || true
  "$T/fast.sh" stop >/dev/null 2>&1 || true
  for d in fast-socks fast-http fast-px; do MUSE_ULTRA_STATE_DIR="$T/$d" "$T/fast.sh" stop >/dev/null 2>&1 || true; done
  rm -rf "$T"
}
trap cleanup EXIT

# Pre-drain (2026-12-03, adopted from pickle-ultra-browser's drain.sh):
# cleanup() only runs on a clean EXIT. A run that died without it
# (killed exec, backgrounded timeout — the 2026-12-01 incident) leaves
# its fixture server holding $PORT: the next run's server then fails
# to bind while the STALE one keeps serving old routes, which read as
# dozens of phantom FAILs. Drain the port, and stop any stale suite
# daemon still holding a socket in an old suite state dir, BEFORE
# starting anything. Only /tmp/ub-tests-* dirs are touched — the
# resident daemon's state dir is never under /tmp.
fuser -k "$PORT/tcp" 2>/dev/null || true
for d in /tmp/ub-tests-*/state; do
  [ -S "$d/cdp-daemon.sock" ] || continue
  MUSE_ULTRA_STATE_DIR="$d" timeout 10 node "$SRC/cdp-client.mjs" --stop >/dev/null 2>&1 || true
done

for f in "$SRC"/*.sh "$SRC"/*.py "$SRC"/*.mjs; do cp "$f" "$T/"; done
printf 'MUSE_ULTRA_HEADLESS=1\nMUSE_ULTRA_PROXY=\n' > "$T/config.env"
sed -i "s/8931/$PORT/" "$HERE/server.py" > /dev/null 2>&1 || true
cp "$HERE/server.py" "$T/server.py"
sed -i "s/8931/$PORT/" "$T/server.py"
(cd "$T" && nohup python3 server.py > server.log 2>&1 &)
sleep 1

check() { # name expected-substr actual
  # Literal substring via bash glob, NOT `printf | grep -q`: under
  # `set -o pipefail`, grep -q can exit on the match while printf is
  # still writing, printf dies of SIGPIPE, and pipefail reports the
  # pipeline as failed — a load-dependent phantom FAIL (seen
  # 2026-12-01: 'cbx=not_editable' failed while present in the output,
  # with three resident Chromes competing for 1.5 cores). Every
  # expected string in this suite is a literal (no glob chars, no
  # anchors; dots only inside IPs/URLs/filenames), so glob matching
  # preserves the semantics exactly.
  if [[ "$3" == *"$2"* ]]; then PASS=$((PASS+1)); echo "PASS $1";
  else FAIL=$((FAIL+1)); echo "FAIL $1 -- expected [$2], got: $3"; fi
}
l0() { (cd "$T" && env -u HTTPS_PROXY -u https_proxy ./fetch.sh "http://127.0.0.1:$PORT/$1" 2>/dev/null | grep '^%%CHAIN%%'); }
l1() { (cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 90 ./run.sh read "http://127.0.0.1:$PORT/$1" 2>/dev/null | grep '^%%CHAIN%%'); }
l1x() { (cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 90 ./run.sh read "$1" 2>/dev/null | grep '^%%CHAIN%%'); }

# --- L0 (fetch.sh) ---
check "001 long technical doc is not a block page" 'status=ok'        "$(l0 longdoc)"
check "001+unify challenge page is F-BOT in L0"     'code=F-BOT'      "$(l0 challenge)"
check "002 login wall is F-AUTH in L0"              'code=F-AUTH'     "$(l0 login)"
check "002 HTTP 401 is F-AUTH"                      'code=F-AUTH'     "$(l0 401)"
check "002 public page with login link stays ok"    'status=ok'       "$(l0 public)"
check "B03 HTTP 403 stays F-IP"                     'code=F-IP'       "$(l0 403)"
check "015 file:// is F-SCHEME, not F-NET"          'code=F-SCHEME'   "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy ./fetch.sh 'file:///etc/hostname' 2>/dev/null | grep '^%%CHAIN%%')"

# --- routecache.py ---
cd "$T"; rm -f route-cache.json route-cache.json.lock
python3 routecache.py set example.com l0 F-NET
python3 routecache.py set example.com l1 ok
G=$(python3 routecache.py get example.com)
check "006 lanes keep independent values" 'l0=F-NET l1=ok' "$G"
python3 - <<'EOF'
import json, time
d = json.load(open('route-cache.json')); d['example.com']['l0']['ts'] = time.time() - 61
json.dump(d, open('route-cache.json', 'w'))
EOF
G=$(python3 routecache.py get example.com)
check "005 F-NET expires after 60s, l1 untouched" 'l0=- l1=ok' "$G"
python3 routecache.py set example.com l0 F-EMPTY
G=$(python3 routecache.py get example.com)
check "007 F-EMPTY is never stored (page-specific)" 'l0=- l1=ok' "$G"
rm -f route-cache.json
for i in $(seq 1 20); do python3 routecache.py set "dom$i.example" l0 ok & done; wait
N=$(python3 -c "import json; print(len(json.load(open('route-cache.json'))))")
check "008 20 concurrent sets all survive" '20' "$N"
printf '{broken' > route-cache.json
G=$(python3 routecache.py get example.com)
check "008 corrupt cache degrades to no-hint" 'l0=- l1=-' "$G"
G=$(UB_ROUTECACHE=0 python3 routecache.py get example.com)
check "005 cache can be disabled" 'l0=- l1=-' "$G"
cd - >/dev/null

# --- L0 F-DETECT (2026-11-28): a broken detector is not a page verdict ---
cp "$T/html2text.py" "$T/html2text.py.bak"
printf 'import sys; sys.exit(1)\n' > "$T/html2text.py"
check "F-DETECT broken extractor is F-DETECT in L0" 'code=F-DETECT' "$(l0 public)"
mv "$T/html2text.py.bak" "$T/html2text.py"

# --- F-RATE (2026-11-29): throttle is its own verdict + Retry-After + window ---
check "F-RATE throttle page is F-RATE in L0" 'code=F-RATE' "$(l0 throttle)"
# The throttle page leaves a 15s window on 127.0.0.1; since 2026-12 a
# window longer than the wait cap refuses further fetches, so clear it
# before the next checks (the refusal has its own checks below).
python3 "$T/ratewin.py" ok 127.0.0.1
RLOUT=$(l0 ratelimit)
check "F-RATE 429 with short Retry-After retries to ok" 'status=ok' "$RLOUT"
check "F-RATE retry is reported" 'rate_retry=1' "$RLOUT"
check "F-RATE retry reports the wait" 'wait_ms=1000' "$RLOUT"
check "L0 cross-host redirect is reported" 'landed_elsewhere=1 from_host=localhost to_host=127.0.0.1' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy ./fetch.sh "http://localhost:$PORT/redir" 2>/dev/null | grep '^%%CHAIN%%')"
check "L0 same-host fetch has no landed fields" 'plain' "$(L0P=$(l0 public); case "$L0P" in *landed_elsewhere*) echo marked ;; *) echo plain ;; esac)"
python3 "$T/ratewin.py" note ratetest.example 60000
RW=$(python3 "$T/ratewin.py" check ratetest.example)
case "$RW" in ''|*[!0-9]*) RW=0 ;; esac
check "ratewin note leaves a live window" 'live' "$([ "$RW" -gt 0 ] && echo live || echo dead)"
python3 "$T/ratewin.py" ok ratetest.example
check "ratewin ok clears the window" '0' "$(python3 "$T/ratewin.py" check ratetest.example)"

# --- 2026-12 fixes: charset, non-text bodies, error statuses, rate window ---
check "L0 EUC-KR (header charset) decodes" '한국어 문서 본문입니다' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy ./fetch.sh "http://127.0.0.1:$PORT/euckr" 2>/dev/null)"
check "L0 EUC-KR (meta charset only) decodes" '메타 선언 문서입니다' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy ./fetch.sh "http://127.0.0.1:$PORT/eucmeta" 2>/dev/null)"
check "L0 UTF-16 with BOM decodes" 'UTF-16 문서입니다' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy ./fetch.sh "http://127.0.0.1:$PORT/utf16" 2>/dev/null)"
check "L0 decoding works under a C locale" '한국어 문서 본문입니다' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy LC_ALL=C PYTHONUTF8=0 PYTHONCOERCECLOCALE=0 ./fetch.sh "http://127.0.0.1:$PORT/euckr" 2>/dev/null)"
check "L0 PDF is F-TYPE, not ok" 'code=F-TYPE' "$(l0 doc.pdf)"
check "L0 F-TYPE names the type" 'ctype=application/pdf' "$(l0 doc.pdf)"
check "L0 untyped PDF bytes are F-TYPE" 'ctype=application/pdf' "$(l0 notype)"
check "L0 JSON stays raw text" '"tag": "<b>x</b>"' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy ./fetch.sh "http://127.0.0.1:$PORT/data.json" 2>/dev/null)"
check "L0 HTTP 404 is F-HTTP, not F-NET" 'code=F-HTTP' "$(l0 gone404)"
check "L0 HTTP 500 is F-HTTP" 'http=500' "$(l0 e500)"
(cd "$T" && rm -f route-cache.json)
COUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 60 ./chain.sh read "http://127.0.0.1:$PORT/gone404" 2>/dev/null); CRC=$?
check "chain 404 stops at L0 (no L1, no L2 handoff)" 'path=L0:F-HTTP' "$COUT"
check "chain 404 says next_action=none" 'next_action=none http=404' "$COUT"
check "chain 404 exits 1" 'rc=1' "rc=$CRC"
check "chain 404 is not cached for the domain" 'l0=- l1=-' "$(cd "$T" && python3 routecache.py get 127.0.0.1)"
COUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 60 ./chain.sh read "http://127.0.0.1:$PORT/doc.pdf" 2>/dev/null)
check "chain PDF points to pdf.sh" 'next_action=pdf.sh ctype=application/pdf' "$COUT"
python3 "$T/ratewin.py" note 127.0.0.1 60000
RWOUT=$(l0 public)
check "L0 long rate window refuses without sending" 'not_sent=1' "$RWOUT"
check "L0 long rate window is F-RATE" 'code=F-RATE' "$RWOUT"
RW=$(python3 "$T/ratewin.py" check 127.0.0.1); case "$RW" in ''|*[!0-9]*) RW=0 ;; esac
check "L0 refusal keeps the window" 'live' "$([ "$RW" -gt 0 ] && echo live || echo dead)"
COUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 60 ./chain.sh read "http://127.0.0.1:$PORT/public" 2>/dev/null)
check "chain does not push a refused read into L1" 'path=L0:F-RATE(not_sent) ' "$COUT"
check "chain says when to retry" 'next_action=retry_later rate_window_ms=' "$COUT"
check "L0 UB_RATE_IGNORE_WINDOW=1 sends anyway" 'rate_window_ignored=1' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy UB_RATE_IGNORE_WINDOW=1 ./fetch.sh "http://127.0.0.1:$PORT/public" 2>/dev/null | grep '^%%CHAIN%%')"
python3 "$T/ratewin.py" ok 127.0.0.1
check "routecache never stores F-HTTP" 'l0=- l1=-' "$(cd "$T" && python3 routecache.py set f-http.example l0 F-HTTP && python3 routecache.py get f-http.example)"
printf 'cdp-daemon: Error: UB_SETUP chrome exited before devtools came up\n' > "$T/setup.err"
check "resend policy does not resend a setup failure" 'no-retry:setup' "$(. "$T/resend-policy.sh"; ub_resend_decision readonly 1 "$T/setup.err")"

# --- argument guards (2026-12-03, P-69/P-71/P-72): unknown options,
# extra arguments and missing values are refused with exit 2 BEFORE
# any daemon/socket contact, so these cases need no browser. The
# costly shape was `read <url> --fp`: silently unfiltered. ---
(cd "$T" && ./run.sh read "http://127.0.0.1:$PORT/public" --fp >/dev/null 2>&1); RC=$?
check "guard run.sh refuses a flag after the URL" 'rc=2' "rc=$RC"
(cd "$T" && ./run.sh read --bogus "http://127.0.0.1:$PORT/public" >/dev/null 2>&1); RC=$?
check "guard run.sh refuses an unknown option" 'rc=2' "rc=$RC"
(cd "$T" && ./run.sh read >/dev/null 2>&1); RC=$?
check "guard run.sh read without a URL exits 2" 'rc=2' "rc=$RC"
(cd "$T" && ./run.sh read "http://127.0.0.1:$PORT/public" extra >/dev/null 2>&1); RC=$?
check "guard run.sh refuses an extra argument" 'rc=2' "rc=$RC"
(cd "$T" && ./run.sh -f >/dev/null 2>&1); RC=$?
check "guard run.sh -f without a file exits 2" 'rc=2' "rc=$RC"
(cd "$T" && ./run.sh keep extra >/dev/null 2>&1); RC=$?
check "guard run.sh keep refuses an extra argument" 'rc=2' "rc=$RC"
(cd "$T" && ./chain.sh read >/dev/null 2>&1); RC=$?
check "guard chain.sh without a URL exits 2" 'rc=2' "rc=$RC"
(cd "$T" && ./chain.sh bogus "http://127.0.0.1:$PORT/public" >/dev/null 2>&1); RC=$?
check "guard chain.sh refuses an unknown mode" 'rc=2' "rc=$RC"
(cd "$T" && ./chain.sh read "http://127.0.0.1:$PORT/public" extra >/dev/null 2>&1); RC=$?
check "guard chain.sh refuses a third argument" 'rc=2' "rc=$RC"
(cd "$T" && ./chain.sh read -x >/dev/null 2>&1); RC=$?
check "guard chain.sh refuses a dash-leading URL" 'rc=2' "rc=$RC"
(cd "$T" && ./fetch.sh >/dev/null 2>&1); RC=$?
check "guard fetch.sh without a URL exits 2" 'rc=2' "rc=$RC"
(cd "$T" && ./fetch.sh "http://127.0.0.1:$PORT/public" extra >/dev/null 2>&1); RC=$?
check "guard fetch.sh refuses an extra argument" 'rc=2' "rc=$RC"
(cd "$T" && ./fetch.sh - >/dev/null 2>&1); RC=$?
check "guard fetch.sh refuses a bare-dash URL" 'rc=2' "rc=$RC"
(cd "$T" && ./batch.sh >/dev/null 2>&1); RC=$?
check "guard batch.sh without a steps file exits 2" 'rc=2' "rc=$RC"
(cd "$T" && ./batch.sh a b >/dev/null 2>&1); RC=$?
check "guard batch.sh refuses extra arguments" 'rc=2' "rc=$RC"
# batch step grammar: every broken step fails the STEP; the batch
# itself runs to completion and reports the count.
cat > "$T/steps-bad.txt" <<EOF
read
read http://127.0.0.1:$PORT/public --fp
js
warm extra
bogusstep
EOF
BOUT=$(cd "$T" && ./batch.sh "$T/steps-bad.txt" 2>/dev/null); BRC=$?
check "guard batch counts every broken step as failed" 'steps=5 ok=0 fail=5' "$BOUT"
check "guard batch with failed steps exits 1" 'rc=1' "rc=$BRC"

# --- U2 (P-61): L0 already carried http=. 2026-12: a 4xx/5xx is now
# F-HTTP in L0 too (it read as F-NET, a network failure) ---
check "U2 L0 404 is F-HTTP with http=404" 'code=F-HTTP' "$(l0 gone404)"
check "U2 L0 404 line carries the status" 'http=404' "$(l0 gone404)"

# --- resend policy (2026-11-29): not-delivered vs response-lost ---
. "$T/resend-policy.sh"
printf 'cdp-client: connect daemon.sock failed (ECONNREFUSED)\n' > "$T/e-refused.txt"
printf 'cdp-client: response-lost outcome_unknown=1 (daemon.sock closed before done)\n' > "$T/e-lost.txt"
printf 'cdp-client: some other failure\n' > "$T/e-other.txt"
check "resend rc 0 is done" 'done' "$(ub_resend_decision mutating 0 "$T/e-other.txt")"
check "resend timeout is never resent" 'no-retry:timeout' "$(ub_resend_decision readonly 124 "$T/e-other.txt")"
check "resend not-delivered retries any class" 'retry:not_delivered' "$(ub_resend_decision mutating 69 "$T/e-refused.txt")"
check "resend lost response blocks a mutating resend" 'no-retry:outcome_unknown' "$(ub_resend_decision mutating 75 "$T/e-lost.txt")"
check "resend lost response retries a readonly run" 'retry:readonly_lost' "$(ub_resend_decision readonly 75 "$T/e-lost.txt")"
check "resend plain error is not resent" 'no-retry:error' "$(ub_resend_decision readonly 1 "$T/e-other.txt")"
cp "$HERE/fake-daemon.mjs" "$T/fake-daemon.mjs"
FS="$T/fakestate"; mkdir -p "$FS"
(MUSE_ULTRA_STATE_DIR="$FS" node "$T/fake-daemon.mjs" >/dev/null 2>&1 &)
sleep 1
FOUT=$(printf 'console.log("x");\n' | MUSE_ULTRA_STATE_DIR="$FS" timeout 30 node "$T/cdp-client.mjs" 2>&1); FRC=$?
check "client response-lost exits 75" 'rc=75' "rc=$FRC"
check "client response-lost names outcome_unknown" 'outcome_unknown=1' "$FOUT"
pkill -f "fake-daemon.mjs" 2>/dev/null || true

# --- vault-match.py (metadata only) ---
VMETA="$T/vault-meta.json"
cat > "$VMETA" <<'EOF'
{"neonet-80598881": {"purpose": "부동산뱅크 로그인용", "stored": "2026-11-25"},
 "zigbang-osh3629": {"purpose": "직방 로그인용", "stored": "2026-11-25"},
 "localtest-x": {"purpose": "로컬 테스트", "site": "127.0.0.1", "stored": "2026-11-28"}}
EOF
check "vault-match subdomain matches entry" 'neonet-80598881' "$(AGENT_VAULT_META="$VMETA" python3 "$T/vault-match.py" agency.neonet.co.kr)"
check "vault-match registrable domain matches" 'zigbang-osh3629' "$(AGENT_VAULT_META="$VMETA" python3 "$T/vault-match.py" ceo.zigbang.com)"
AGENT_VAULT_META="$VMETA" python3 "$T/vault-match.py" example.com >/dev/null 2>&1; VRC=$?
check "vault-match unknown host exits 1" 'rc=1' "rc=$VRC"
AGENT_VAULT_META="$T/no-such-meta.json" python3 "$T/vault-match.py" agency.neonet.co.kr >/dev/null 2>&1; VRC=$?
check "vault-match missing meta exits 1 (safe direction)" 'rc=1' "rc=$VRC"

# --- intake: a failed row's password is blanked too (2026-11-28) ---
mkdir -p "$T/vault2" "$T/intake-test"
cp "$SRC/../agent-vault/vault.py" "$T/vault2/vault.py"
python3 "$T/vault2/vault.py" init >/dev/null 2>&1
python3 - "$T" <<'EOF'
import sys
t = sys.argv[1]
rows = [
    ["site", "username", "password", "entry", "purpose"],
    ["https://good.example/login", "gooduser", "good-pw-1", "goodentry", "테스트"],
    ["https://bad.example/login", "baduser", "bad-pw-1", "BAD ENTRY!", "테스트"],
]
with open(t + "/intake-test/form.tsv", "w", encoding="utf-8") as f:
    for r in rows:
        f.write("\t".join(r) + "\n")
EOF
IOUT=$(python3 "$SRC/intake/apply-intake.py" "$T/intake-test/form.tsv" --vault-py "$T/vault2/vault.py" 2>/dev/null)
check "intake stores the good row" 'ok site=https://good.example/login cleared=yes' "$IOUT"
check "intake blanks a failed row's password" 'fail site=https://bad.example/login cleared=yes reason=bad-entry' "$IOUT"
FORMAFTER=$(cat "$T/intake-test/form.tsv" 2>/dev/null)
case "$FORMAFTER" in *bad-pw-1*|*good-pw-1*) PWLEAK=leaked ;; *) PWLEAK=clean ;; esac
check "intake kept form holds no password values" 'clean' "$PWLEAK"
case "$FORMAFTER" in *baduser*) USERKEPT=kept ;; *) USERKEPT=lost ;; esac
check "intake kept form preserves the username" 'kept' "$USERKEPT"

# --- sheet intake: --delete-sheet removes the file only when fully applied ---
cat > "$T/fake-gws" <<'EOF'
#!/usr/bin/env bash
# Fake connector CLI for sheet-intake tests: sheets + drive, no network.
MODE=$(cat "$FAKE_GWS_MODE_FILE" 2>/dev/null || echo filled)
if [ "$1" = "sheets" ] && [ "$2" = "status" ]; then
  printf '{"status":"connected"}\n'; exit 0
fi
if [ "$1" = "sheets" ] && [ "$2" = "+read" ]; then
  if [ "$MODE" = "pending" ]; then
    printf '{"values":[["site","username","password","entry","purpose"],["https://sheet.example/login","sheetuser","","sheetentry","t"]]}\n'
  else
    printf '{"values":[["site","username","password","entry","purpose"],["https://sheet.example/login","sheetuser","sheet-pw-1","sheetentry","t"]]}\n'
  fi
  exit 0
fi
if [ "$1" = "sheets" ]; then printf '{}\n'; exit 0; fi
if [ "$1" = "drive" ] && [ "$2" = "files" ] && [ "$3" = "delete" ]; then
  touch "$FAKE_GWS_DELETED_FILE"; exit 0
fi
exit 1
EOF
chmod +x "$T/fake-gws"
export FAKE_GWS_MODE_FILE="$T/fake-gws-mode" FAKE_GWS_DELETED_FILE="$T/fake-gws-deleted"
mkdir -p "$T/sheet-state"
printf '{"path":"A","sheet_id":"fake-sheet-1","tab":"in"}\n' > "$T/sheet-state/intake.json"
printf 'filled' > "$FAKE_GWS_MODE_FILE"; rm -f "$FAKE_GWS_DELETED_FILE"
SOUT=$(UB_GWS_CLI="$T/fake-gws" MUSE_ULTRA_STATE_DIR="$T/sheet-state" python3 "$SRC/intake/sheet-intake.py" apply --vault-py "$T/vault2/vault.py" --delete-sheet 2>/dev/null)
check "sheet intake stores the filled row" 'ok site=https://sheet.example/login cleared=yes' "$SOUT"
check "sheet intake deletes the file when fully applied" 'sheet deleted=yes' "$SOUT"
if [ -f "$FAKE_GWS_DELETED_FILE" ]; then DRES=deleted; else DRES=kept; fi
check "sheet file delete reached Drive" 'deleted' "$DRES"
case "$(cat "$T/sheet-state/intake.json")" in *fake-sheet-1*) CFGRES=kept ;; *) CFGRES=cleared ;; esac
check "sheet config forgets the deleted sheet" 'cleared' "$CFGRES"
printf '{"path":"A","sheet_id":"fake-sheet-2","tab":"in"}\n' > "$T/sheet-state/intake.json"
printf 'pending' > "$FAKE_GWS_MODE_FILE"; rm -f "$FAKE_GWS_DELETED_FILE"
SOUT=$(UB_GWS_CLI="$T/fake-gws" MUSE_ULTRA_STATE_DIR="$T/sheet-state" python3 "$SRC/intake/sheet-intake.py" apply --vault-py "$T/vault2/vault.py" --delete-sheet 2>/dev/null)
check "sheet intake keeps the file while rows remain" 'sheet deleted=no reason=rows-remaining' "$SOUT"
if [ -f "$FAKE_GWS_DELETED_FILE" ]; then DRES=deleted; else DRES=kept; fi
check "sheet file survives with pending rows" 'kept' "$DRES"
unset FAKE_GWS_MODE_FILE FAKE_GWS_DELETED_FILE

# --- doctor: vault runnability probe + intake state line ---
cp -r "$SRC/intake" "$T/intake"
mkdir -p "$T/doctor-state"
cat > "$T/broken-vault.py" <<'EOF'
import sys
print("ModuleNotFoundError: No module named 'cryptography'", file=sys.stderr)
sys.exit(1)
EOF
printf '{"path":"B"}\n' > "$T/doctor-state/intake.json"
DOUT=$(cd "$T" && env -u PYTHONNOUSERSITE MUSE_ULTRA_STATE_DIR="$T/doctor-state" MUSE_ULTRA_VAULT_PY="$T/vault2/vault.py" bash doctor.sh 2>/dev/null)
check "doctor passes a runnable vault" 'PASS  vault-login' "$DOUT"
check "doctor reports recorded intake path B" 'path B (file round-trip) recorded' "$DOUT"
check "doctor passes owner-only vault files" 'PASS  vault-perms' "$DOUT"
mkdir -p "$T/vault3/keys" "$T/vault3/entries"
cp "$T/vault2/vault.py" "$T/vault3/vault.py"
printf 'fake-key\n' > "$T/vault3/keys/vault.key"; chmod 644 "$T/vault3/keys/vault.key"
printf '{}\n' > "$T/vault3/meta.json"; chmod 600 "$T/vault3/meta.json"
printf 'fake\n' > "$T/vault3/entries/x.enc"; chmod 640 "$T/vault3/entries/x.enc"
DOUT=$(cd "$T" && env -u PYTHONNOUSERSITE MUSE_ULTRA_STATE_DIR="$T/doctor-state" MUSE_ULTRA_VAULT_PY="$T/vault3/vault.py" bash doctor.sh 2>/dev/null)
check "doctor fails a world-readable vault.key" 'FAIL  vault-perms' "$DOUT"
check "doctor names the readable key as the critical problem" 'vault.key must be owner-only' "$DOUT"
chmod 600 "$T/vault3/keys/vault.key" "$T/vault3/entries/x.enc"; chmod 755 "$T/vault3/entries"
DOUT=$(cd "$T" && env -u PYTHONNOUSERSITE MUSE_ULTRA_STATE_DIR="$T/doctor-state" MUSE_ULTRA_VAULT_PY="$T/vault3/vault.py" bash doctor.sh 2>/dev/null)
check "doctor fails an open entries directory" 'FAIL  vault-perms' "$DOUT"
check "doctor names the directory rule" 'dirs 0700' "$DOUT"
chmod 700 "$T/vault3/entries"
rm -f "$T/doctor-state/intake.json"
DOUT=$(cd "$T" && MUSE_ULTRA_STATE_DIR="$T/doctor-state" MUSE_ULTRA_VAULT_PY="$T/broken-vault.py" bash doctor.sh 2>/dev/null)
check "doctor fails a vault that dies on import" 'FAIL  vault-login' "$DOUT"
check "doctor names the import failure" 'not runnable' "$DOUT"
check "doctor skips intake before setup" 'SKIP  intake' "$DOUT"
DOUT=$(cd "$T" && MUSE_ULTRA_STATE_DIR="$T/doctor-state" MUSE_ULTRA_VAULT_PY="$T/no-vault.py" bash doctor.sh 2>/dev/null)
check "doctor skips a missing vault" 'SKIP  vault-login' "$DOUT"
# --- doctor config-syntax (2026-12-03, U6/P-85 reduced): a config.env
# line that does not parse is silently un-applied when run.sh sources
# the file; the doctor names the broken line as a warning. ---
DOUT=$(cd "$T" && MUSE_ULTRA_STATE_DIR="$T/doctor-state" MUSE_ULTRA_VAULT_PY="$T/vault2/vault.py" bash doctor.sh 2>/dev/null)
check "doctor passes a parseable config.env" 'PASS  config-syntax' "$DOUT"
printf 'BROKEN="unterminated\n' >> "$T/config.env"
DOUT=$(cd "$T" && MUSE_ULTRA_STATE_DIR="$T/doctor-state" MUSE_ULTRA_VAULT_PY="$T/vault2/vault.py" bash doctor.sh 2>/dev/null)
check "doctor warns on an unparseable config.env" 'WARN  config-syntax' "$DOUT"
check "doctor names the broken config line" 'line 3' "$DOUT"
printf 'MUSE_ULTRA_HEADLESS=1\nMUSE_ULTRA_PROXY=\n' > "$T/config.env"

# --- 2026-12 fixes that need the daemon but no browser ---
# idle-stop: a TERM (what arm_idle sends on every call) must end its sleep.
(cd "$T" && { IDLE_STOP_SEC=7391 nohup ./idle-stop.sh >/dev/null 2>&1 & echo $! > "$T/idle.pid"; })
for i in $(seq 1 30); do pgrep -f '^sleep 7391$' >/dev/null && break; sleep 0.1; done
kill "$(cat "$T/idle.pid")" 2>/dev/null
for i in $(seq 1 30); do pgrep -f '^sleep 7391$' >/dev/null || break; sleep 0.1; done
check "idle-stop TERM leaves no orphaned sleep" 'none' "$(pgrep -f '^sleep 7391$' >/dev/null && echo orphan || echo none)"
pkill -f '^sleep 7391$' 2>/dev/null || true
# --fp/--lean: a URL with & must reach the generated script intact.
SB="$T/stubtree"; mkdir -p "$SB"; cp "$T"/*.sh "$T"/*.py "$T"/*.mjs "$T/config.env" "$SB/"
printf '%s\n' "import { readFileSync, writeFileSync } from 'node:fs';" \
  "if (process.argv.length > 2) process.exit(0);" \
  "writeFileSync(new URL('./captured.js', import.meta.url), readFileSync(0, 'utf8'));" \
  "process.exit(1);" > "$SB/cdp-client.mjs"
for FL in --fp --lean; do
  rm -f "$SB/captured.js"
  (cd "$SB" && env -u HTTPS_PROXY -u https_proxy MUSE_ULTRA_STATE_DIR="$T/stub-state" timeout 30 ./run.sh read $FL "http://127.0.0.1:$PORT/s?a=1&b=2" >/dev/null 2>&1)
  check "run.sh read $FL keeps & in the URL" 's?a=1&b=2"' "$(cat "$SB/captured.js" 2>/dev/null)"
done
# keep-warm turns idle auto-stop back on when it ends, unless the keep
# flag was set before it (bug 8, round 2). Own tree with a stub client that
# reports every daemon up, and its own HOME: keep-warm names the instance
# state dirs under $HOME itself, and the suite must never start or touch
# a daemon there.
KW="$T/kwtree"; mkdir -p "$KW" "$T/kwhome"; cp "$T"/*.sh "$T"/*.py "$T"/*.mjs "$T/config.env" "$KW/"
printf '%s\n' "if (process.argv.includes('--status')) console.log('{\"daemon\":\"up\",\"chrome\":\"up\"}');" "process.exit(0);" > "$KW/cdp-client.mjs"
kw_start() { (cd "$KW" && exec env HOME="$T/kwhome" MUSE_ULTRA_STATE_DIR="$T/kw-state" UB_KEEP_WARM_INTERVAL=1 ./keep-warm.sh >/dev/null 2>&1) & echo $! > "$T/kw.pid"; }
kw_stop() { kill -TERM "$(cat "$T/kw.pid")" 2>/dev/null; for i in $(seq 1 40); do kill -0 "$(cat "$T/kw.pid")" 2>/dev/null || break; sleep 0.25; done; }
rm -f "$KW/.chain-state/keep"
kw_start; sleep 2
check "keep-warm sets the keep flag while it runs" 'set' "$([ -f "$KW/.chain-state/keep" ] && echo set || echo unset)"
kw_stop
check "keep-warm process ends on TERM" 'gone' "$(kill -0 "$(cat "$T/kw.pid")" 2>/dev/null && echo alive || echo gone)"
check "keep-warm clears the keep flag when it ends" 'unset' "$([ -f "$KW/.chain-state/keep" ] && echo set || echo unset)"
(cd "$KW" && MUSE_ULTRA_STATE_DIR="$T/kw-state" ./run.sh keep >/dev/null 2>&1)
kw_start; sleep 2; kw_stop
check "keep-warm leaves a keep flag set before it" 'set' "$([ -f "$KW/.chain-state/keep" ] && echo set || echo unset)"
check "keep-warm in the suite touched no real state dir" 'none' "$([ -e "$T/kwhome/.local/share/muse-ultra-browser/cdp-daemon.sock" ] && echo touched || echo none)"
pkill -f "^bash $KW/idle-stop.sh" 2>/dev/null || true
# Missing browser: F-SETUP at once, not F-NET after ~40s.
printf '#!/usr/bin/env bash\necho "no Chromium binary found. Tried: (test)" >&2\nexit 1\n' > "$T/nochrome.sh"; chmod +x "$T/nochrome.sh"
S0=$(date +%s)
SOUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy MUSE_ULTRA_STATE_DIR="$T/setup-state" CHROME_PATH="$T/nochrome.sh" timeout 90 ./run.sh read "http://127.0.0.1:$PORT/public" 2>/dev/null | grep '^%%CHAIN%%')
S1=$(date +%s)
check "missing browser is F-SETUP" 'code=F-SETUP' "$SOUT"
check "missing browser names the reason" 'reason=no_chromium' "$SOUT"
check "missing browser fails fast" 'fast' "$([ $((S1 - S0)) -lt 15 ] && echo fast || echo "slow $((S1 - S0))s")"
check "missing browser is not resent" 'clean' "$(case "$SOUT" in *resent=1*) echo resent ;; *) echo clean ;; esac)"
(cd "$T" && MUSE_ULTRA_STATE_DIR="$T/setup-state" ./run.sh stop >/dev/null 2>&1)
# A daemon stuck in a synchronous loop: stop must still end it.
FZ="$T/freeze-state"
(cd "$T" && echo 'while (true) {}' | MUSE_ULTRA_STATE_DIR="$FZ" timeout 5 node cdp-client.mjs >/dev/null 2>&1)
FPID=$(cat "$FZ/cdp-daemon.pid" 2>/dev/null); case "$FPID" in ''|*[!0-9]*) FPID=0 ;; esac
(cd "$T" && MUSE_ULTRA_STATE_DIR="$FZ" ./run.sh stop >/dev/null 2>&1); FRC=$?
check "frozen daemon test started a daemon" 'started' "$([ "$FPID" -gt 1 ] && echo started || echo none)"
# (cmdline, not kill -0: a killed daemon can linger as a zombie until init reaps it)
check "stop ends a frozen daemon" 'gone' "$([ "$FPID" -gt 1 ] && tr '\0' ' ' < "/proc/$FPID/cmdline" 2>/dev/null | grep -q cdp-daemon && echo alive || echo gone)"
check "stop of a frozen daemon exits 0" 'rc=0' "rc=$FRC"
check "stop removes the frozen daemon's socket" 'nosock' "$([ -S "$FZ/cdp-daemon.sock" ] && echo sock || echo nosock)"
[ "$FPID" -gt 1 ] && kill -9 "$FPID" 2>/dev/null
# API body: bytes, not characters; oversized is 413.
APIPORT2=18778; AS="$T/api-state"; mkdir -p "$AS"
fuser -k "$APIPORT2/tcp" 2>/dev/null || true
(cd "$T" && MUSE_ULTRA_STATE_DIR="$AS" ./run.sh api --gen-key >/dev/null 2>&1)
AKEY=$(cat "$AS/api-key" 2>/dev/null)
(cd "$T" && env -u HTTPS_PROXY -u https_proxy MUSE_ULTRA_STATE_DIR="$AS" UB_API_PORT=$APIPORT2 node api-server.mjs >/dev/null 2>&1 & echo $! > "$T/api2.pid")
for i in $(seq 1 20); do curl -s -o /dev/null "http://127.0.0.1:$APIPORT2/v1/status" && break || sleep 0.5; done
python3 -c 'import json,sys; s="가"*60000; code="const s=\""+s+"\"; console.log(\"len=\"+s.length+\" bad=\"+s.includes(\"\\uFFFD\"));"; sys.stdout.write(json.dumps({"script": code}, ensure_ascii=False))' > "$T/ko.json"
check "api keeps multi-byte text intact across chunks" 'len=60000 bad=false' "$(curl -s -X POST -H "X-API-Key: $AKEY" -H 'content-type: application/json' --data-binary @"$T/ko.json" "http://127.0.0.1:$APIPORT2/v1/run")"
head -c 600000 /dev/zero | tr '\0' 'a' > "$T/big.txt"
check "api oversized body is 413" '413 F-API-SIZE' "$(curl -s -o "$T/big.out" -w '%{http_code} ' -X POST -H "X-API-Key: $AKEY" -H 'content-type: application/json' --data-binary @"$T/big.txt" "http://127.0.0.1:$APIPORT2/v1/read"; grep -o 'F-API-SIZE' "$T/big.out")"
kill "$(cat "$T/api2.pid")" 2>/dev/null || true
fuser -k "$APIPORT2/tcp" 2>/dev/null || true
(cd "$T" && MUSE_ULTRA_STATE_DIR="$AS" ./run.sh stop >/dev/null 2>&1)

# --- proxy scheme for curl (2026-12): socks5:// resolved names locally ---
pxmap() { (cd "$T" && env -u HTTPS_PROXY -u https_proxy UB_PROXY="$1" bash -c '. ./ub-config.sh; echo "curl=$UB_PROXY_FOR_CURL chrome=$UB_PROXY_FOR_CHROME"'); }
check "socks5 proxy goes to curl as socks5h" 'curl=socks5h://127.0.0.1:1080 ' "$(pxmap socks5://127.0.0.1:1080)"
check "socks5 proxy stays socks5 for Chrome" 'chrome=socks5://127.0.0.1:1080' "$(pxmap socks5://127.0.0.1:1080)"
check "socks5h proxy is socks5 for Chrome" 'curl=socks5h://127.0.0.1:1080 chrome=socks5://127.0.0.1:1080' "$(pxmap socks5h://127.0.0.1:1080)"
check "socks4 proxy goes to curl as socks4a" 'curl=socks4a://10.0.0.2:1080 ' "$(pxmap socks4://10.0.0.2:1080)"
check "http proxy is unchanged for curl" 'curl=http://10.0.0.3:3128 chrome=http://10.0.0.3:3128' "$(pxmap http://10.0.0.3:3128)"
SOCKSPORT=18981
fuser -k "$SOCKSPORT/tcp" 2>/dev/null || true
: > "$T/socks.log"
(cd "$T" && nohup python3 -I "$HERE/socks5.py" "$SOCKSPORT" "$T/socks.log" > "$T/socks.out" 2>&1 & echo $! > "$T/socks.pid")
for i in $(seq 1 20); do (exec 3<>"/dev/tcp/127.0.0.1/$SOCKSPORT") 2>/dev/null && break; sleep 0.25; done
# A .invalid name resolves only inside the fake proxy: the same shape as a
# host whose own resolver answers fake addresses.
SOUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy -u NO_PROXY -u no_proxy UB_PROXY="socks5://127.0.0.1:$SOCKSPORT" L0_TIMEOUT=8 ./fetch.sh "http://ub-socks-test.invalid:$PORT/public" 2>/dev/null | grep '^%%CHAIN%%')
check "L0 through a socks5:// proxy reads the page" 'status=ok' "$SOUT"
check "L0 sends the host name to the socks5 proxy" "domain ub-socks-test.invalid $PORT" "$(cat "$T/socks.log")"
doctor_proxy() { (cd "$T" && env -u HTTPS_PROXY -u https_proxy -u NO_PROXY -u no_proxy MUSE_ULTRA_STATE_DIR="$T/doctor-state" UB_PROXY="$1" UB_DOCTOR_PROBE=1 UB_DOCTOR_PROBE_URL="http://ub-socks-test.invalid:$PORT/public" UB_DOCTOR_PROBE_TIMEOUT=3 bash doctor.sh 2>/dev/null | awk '$2 == "proxy"'); }
check "doctor passes a working socks5 proxy" 'PASS  proxy        working:' "$(doctor_proxy "socks5://127.0.0.1:$SOCKSPORT")"
check "doctor fails an open port that is no proxy" 'FAIL  proxy        port open but a request through it failed' "$(doctor_proxy "socks5://127.0.0.1:$PORT")"
check "doctor fails a proxy spoken in the wrong scheme" 'FAIL  proxy' "$(doctor_proxy "http://127.0.0.1:$SOCKSPORT")"
kill "$(cat "$T/socks.pid")" 2>/dev/null || true
fuser -k "$SOCKSPORT/tcp" 2>/dev/null || true
# An allowlisting proxy that refuses only the probe host is up: WARN, not
# FAIL (round 2). A proxy asking for credentials still FAILs.
CPPORT=18982
for CPS in 403 407; do
  fuser -k "$CPPORT/tcp" 2>/dev/null || true
  (cd "$T" && nohup python3 -I "$HERE/connectproxy.py" "$CPPORT" "$CPS" > "$T/cp.out" 2>&1 & echo $! > "$T/cp.pid")
  for i in $(seq 1 20); do (exec 3<>"/dev/tcp/127.0.0.1/$CPPORT") 2>/dev/null && break; sleep 0.25; done
  CPOUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy -u NO_PROXY -u no_proxy MUSE_ULTRA_STATE_DIR="$T/doctor-state" UB_PROXY="http://127.0.0.1:$CPPORT" UB_DOCTOR_PROBE=1 UB_DOCTOR_PROBE_URL="https://ub-allow-test.invalid/" UB_DOCTOR_PROBE_TIMEOUT=3 bash doctor.sh 2>/dev/null | awk '$2 == "proxy"')
  if [ "$CPS" = 403 ]; then
    check "doctor warns, not fails, when the proxy refuses only the probe host" 'WARN  proxy        working:' "$CPOUT"
    check "doctor names the refusal" 'CONNECT http=403' "$CPOUT"
  else
    check "doctor still fails a proxy that wants credentials" 'FAIL  proxy' "$CPOUT"
  fi
  kill "$(cat "$T/cp.pid")" 2>/dev/null || true
done
fuser -k "$CPPORT/tcp" 2>/dev/null || true

# --- Speed round 3 (2026-12): fast.mjs resident read service ---
# fast.mjs ports fetch.sh's L0 into a resident process (kept-alive sockets,
# html2text workers). Its /l0 output must equal fetch.sh's byte for byte
# except elapsed_s, and its /read must equal chain.sh read's.
fx() { (cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 60 ./fast.sh "$@" 2>/dev/null); }
noel() { sed -E 's/ elapsed_s=[0-9.]+//; s/ wait_ms=[0-9]+//'; }
l0full() { (cd "$T" && env -u HTTPS_PROXY -u https_proxy ./fetch.sh "http://127.0.0.1:$PORT/$1" 2>/dev/null); }
fx start >/dev/null
check "fast service answers status" '"fast":"up"' "$(fx status)"
check "fast socket is owner-only" '600' "$(stat -c %a "$MUSE_ULTRA_STATE_DIR/fast.sock" 2>/dev/null)"
for r in longdoc challenge login public 401 403 tiny gone404 e500 euckr eucmeta utf16 doc.pdf notype data.json redir; do
  python3 "$T/ratewin.py" ok 127.0.0.1
  A=$(l0full "$r" | noel; echo "rc=${PIPESTATUS[0]}")
  python3 "$T/ratewin.py" ok 127.0.0.1
  B=$(fx l0 "http://127.0.0.1:$PORT/$r" | noel; echo "rc=${PIPESTATUS[0]}")
  check "fast L0 equals fetch.sh: /$r" 'same' "$([ "$A" = "$B" ] && echo same || printf 'differ\n--fetch.sh--\n%s\n--fast--\n%s' "$(printf '%s' "$A" | tail -3)" "$(printf '%s' "$B" | tail -3)")"
done
python3 "$T/ratewin.py" ok 127.0.0.1
A=$(l0full throttle | noel)
python3 "$T/ratewin.py" ok 127.0.0.1
B=$(fx l0 "http://127.0.0.1:$PORT/throttle" | noel)
check "fast L0 equals fetch.sh: /throttle" 'same' "$([ "$A" = "$B" ] && echo same || echo "differ: $(printf '%s' "$A" | tail -1) | $(printf '%s' "$B" | tail -1)")"
python3 "$T/ratewin.py" note 127.0.0.1 60000
FRW=$(fx l0 "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')
check "fast L0 honours a long rate window" 'not_sent=1' "$FRW"
check "fast L0 rate window verdict is F-RATE" 'code=F-RATE' "$FRW"
python3 "$T/ratewin.py" ok 127.0.0.1
for r in public gone404 doc.pdf; do
  python3 "$T/ratewin.py" ok 127.0.0.1
  A=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy UB_ROUTECACHE=0 timeout 90 ./chain.sh read "http://127.0.0.1:$PORT/$r" 2>/dev/null | noel; echo "rc=${PIPESTATUS[0]}")
  python3 "$T/ratewin.py" ok 127.0.0.1
  B=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy UB_ROUTECACHE=0 timeout 90 ./fast.sh read "http://127.0.0.1:$PORT/$r" 2>/dev/null | noel; echo "rc=${PIPESTATUS[0]}")
  check "fast read equals chain read: /$r" 'same' "$([ "$A" = "$B" ] && echo same || echo "differ: $(printf '%s' "$A" | tail -2 | tr '\n' ' ') | $(printf '%s' "$B" | tail -2 | tr '\n' ' ')")"
done
check "fast read of a 404 names the L0 path" 'path=L0:F-HTTP' "$(fx read "http://127.0.0.1:$PORT/gone404")"
check "fast read of a PDF hands to pdf.sh" 'next_action=pdf.sh' "$(fx read "http://127.0.0.1:$PORT/doc.pdf")"
fx stop >/dev/null
check "fast stop removes the socket" 'gone' "$([ -S "$MUSE_ULTRA_STATE_DIR/fast.sock" ] && echo still || echo gone)"
# A socks proxy is not spoken by fast.mjs: reads go to fetch.sh unchanged.
FS="$T/fast-socks"
fxs() { (cd "$T" && env -u HTTPS_PROXY -u https_proxy -u NO_PROXY -u no_proxy MUSE_ULTRA_STATE_DIR="$FS" UB_PROXY="socks5://127.0.0.1:1" L0_TIMEOUT=3 timeout 60 "$@" 2>/dev/null); }
fxs ./fast.sh start >/dev/null
check "fast reports an unsupported socks proxy" '"proxy":"socks5' "$(fxs ./fast.sh status)"
A=$(fxs ./fetch.sh "http://127.0.0.1:$PORT/public" | noel); B=$(fxs ./fast.sh l0 "http://127.0.0.1:$PORT/public" | noel)
check "fast L0 under socks equals fetch.sh" 'same' "$([ "$A" = "$B" ] && echo same || echo "differ: $A | $B")"
fxs ./fast.sh stop >/dev/null
# An http proxy is spoken by fast.mjs itself (absolute URI and CONNECT).
CPPORT=18982; fuser -k "$CPPORT/tcp" 2>/dev/null || true
(cd "$T" && nohup python3 -I "$HERE/connectproxy.py" "$CPPORT" 403 > "$T/cp.out" 2>&1 & echo $! > "$T/cp.pid")
for i in $(seq 1 20); do (exec 3<>"/dev/tcp/127.0.0.1/$CPPORT") 2>/dev/null && break; sleep 0.25; done
FH="$T/fast-http"
fxh() { (cd "$T" && env -u HTTPS_PROXY -u https_proxy -u NO_PROXY -u no_proxy MUSE_ULTRA_STATE_DIR="$FH" UB_PROXY="http://127.0.0.1:$CPPORT" L0_TIMEOUT=5 timeout 60 "$@" 2>/dev/null); }
fxh ./fast.sh start >/dev/null
check "fast speaks an http proxy itself" '"proxy":"http"' "$(fxh ./fast.sh status)"
for u in http://ub-proxy-test.invalid/ https://ub-proxy-test.invalid/; do
  A=$(fxh ./fetch.sh "$u" | noel); B=$(fxh ./fast.sh l0 "$u" | noel)
  check "fast L0 via a refusing http proxy equals fetch.sh: $u" 'same' "$([ "$A" = "$B" ] && echo same || echo "differ: $A | $B")"
done
fxh ./fast.sh stop >/dev/null
kill "$(cat "$T/cp.pid")" 2>/dev/null || true
fuser -k "$CPPORT/tcp" 2>/dev/null || true

# --- generated read/open script against a mock page (2026-12) ---
# tests/mock-client.mjs stands in for the daemon: no browser needed, so the
# navigation-error and settle logic is covered on every machine.
MK="$T/mocktree"; mkdir -p "$MK"; cp "$T"/*.sh "$T"/*.py "$T"/*.mjs "$T/config.env" "$MK/"
cp "$HERE/mock-client.mjs" "$MK/cdp-client.mjs"
mk() { (cd "$MK" && env -u HTTPS_PROXY -u https_proxy MUSE_ULTRA_STATE_DIR="$T/mock-state" timeout 60 "$@" 2>/dev/null); }
MOUT=$(MOCK_NAV=neterr mk ./run.sh read "http://127.0.0.1:$PORT/public"); MRC=$?
check "failed navigation is F-NET, not ok" 'status=fail code=F-NET' "$(printf '%s' "$MOUT" | grep '^%%CHAIN%%')"
check "failed navigation names the error" 'nav_error=net::ERR_CONNECTION_REFUSED' "$MOUT"
check "failed navigation exits 1" 'rc=1' "rc=$MRC"
check "failed navigation prints no error-page body" 'nobody' "$(printf '%s' "$MOUT" | grep -q 'refused to connect' && echo body || echo nobody)"
check "failed navigation is not a landed_elsewhere" 'clean' "$(printf '%s' "$MOUT" | grep -q 'landed_elsewhere' && echo landed || echo clean)"
check "failed navigation in open is F-NET" 'code=F-NET' "$(MOCK_NAV=neterr mk ./run.sh open "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')"
check "failed navigation in lean read is F-NET" 'code=F-NET' "$(MOCK_NAV=neterr mk ./run.sh read --lean "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')"
check "failed navigation in fp read is F-NET" 'code=F-NET' "$(MOCK_NAV=neterr mk ./run.sh read --fp "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')"
check "landing on chrome-error is F-NET" 'code=F-NET elapsed_s' "$(MOCK_NAV=chromeerr mk ./run.sh read "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')"
check "mock page that loads stays ok" 'status=ok' "$(mk ./run.sh read "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')"
for MS in 900 1500 3000; do
  check "read waits for a body rendered at ${MS}ms" 'status=ok' "$(MOCK_RENDER_MS=$MS mk ./run.sh read "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')"
done
check "open snapshots a body rendered at 900ms" 'Late rendered' "$(MOCK_RENDER_MS=900 mk ./run.sh open "http://127.0.0.1:$PORT/public")"
check "lean read waits for a body rendered at 1500ms" 'status=ok' "$(MOCK_RENDER_MS=1500 mk ./run.sh read --lean "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')"
S0=$(date +%s)
check "a body that never renders is still F-EMPTY" 'code=F-EMPTY' "$(MOCK_RENDER_MS=999999 UB_SETTLE_MS=1500 mk ./run.sh read "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')"
check "the settle wait keeps its ceiling" 'capped' "$([ $(( $(date +%s) - S0 )) -le 10 ] && echo capped || echo slow)"
check "a non-numeric UB_SETTLE_MS falls back safely" 'status=ok' "$(UB_SETTLE_MS='1);process.exit(7);(' mk ./run.sh read "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')"
CMOUT=$(MOCK_NAV=neterr mk ./chain.sh read "http://127.0.0.1:$((PORT + 50))/nothing-listens"); CMRC=$?
check "chain does not report a failed navigation as ok" 'final lane=L1 status=fail code=F-NET' "$CMOUT"
check "chain final line carries nav_error" 'nav_error=net::ERR_CONNECTION_REFUSED' "$CMOUT"
check "chain failed navigation exit code is not 0" 'rc=3' "rc=$CMRC"
# --- round 2 (2026-12): fp policy blocks, file types, retry wait ---
FPB=$(MOCK_NAV=fpblocked mk ./run.sh read --fp "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')
check "fp policy block is not F-NET" 'status=fail code=F-EMPTY' "$FPB"
check "fp policy block reports where it landed" 'landed_elsewhere=1 from_host=127.0.0.1 to_host=elsewhere.invalid fp_blocked=1' "$FPB"
check "fp policy block keeps the browser's error code" 'nav_error=net::ERR_BLOCKED_BY_CLIENT' "$FPB"
check "fp read of a plain network error stays F-NET" 'code=F-NET' "$(MOCK_NAV=neterr mk ./run.sh read --fp "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')"
S0=$(date +%s)
MPDF=$(MOCK_CTYPE=application/pdf MOCK_TEXT='' mk ./run.sh read "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')
check "L1 read of a PDF is F-TYPE, not F-EMPTY" 'code=F-TYPE' "$MPDF"
check "L1 F-TYPE names the type" 'ctype=application/pdf' "$MPDF"
check "L1 F-TYPE does not wait out the settle cap" 'fast' "$([ $(( $(date +%s) - S0 )) -le 2 ] && echo fast || echo slow)"
check "L1 open of an image is F-TYPE" 'ctype=image/png' "$(MOCK_CTYPE=image/png mk ./run.sh open "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')"
check "L1 plain text stays a page" 'status=ok' "$(MOCK_CTYPE=text/plain mk ./run.sh read "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')"
check "L1 JSON stays a page" 'status=ok' "$(MOCK_CTYPE=application/json mk ./run.sh read "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')"
CTOUT=$(MOCK_CTYPE=application/pdf mk ./chain.sh open "http://127.0.0.1:$PORT/public"); CTRC=$?
check "chain L1 F-TYPE points a PDF to pdf.sh" 'code=F-TYPE path=L1:F-TYPE' "$CTOUT"
check "chain L1 F-TYPE next action" 'next_action=pdf.sh ctype=application/pdf' "$CTOUT"
check "chain L1 F-TYPE exit code is 1" 'rc=1' "rc=$CTRC"
# A short page waits the settle cap once; the viewport retry must not wait
# it again (it went 2.2s -> 8.8s on a real browser). Cap 3000ms here:
# one wait + retry is ~4s, two waits are 6s+.
S0=$(date +%s.%N)
SHORT=$(MOCK_TEXT='Hi.' UB_SETTLE_MS=3000 mk ./run.sh read "http://127.0.0.1:$PORT/public" | grep '^%%CHAIN%%')
SHORT_S=$(awk -v s="$S0" -v e="$(date +%s.%N)" 'BEGIN{printf "%.1f", e-s}')
check "short page is still F-EMPTY" 'code=F-EMPTY' "$SHORT"
check "short page took the viewport retry" 'via=viewport' "$SHORT"
check "viewport retry does not repeat the settle wait" 'once' "$(awk -v t="$SHORT_S" 'BEGIN{print (t+0 < 5.5) ? "once" : "twice:" t}')"

# --- L1 (run.sh + daemon) ---
# --- F-PROXY (2026-12-17): the egress proxy refusing a domain ---------------
# A proxy that turns a domain away (CONNECT 403, credentials wanted 407,
# socks5 "not allowed by ruleset") used to read as F-NET, the same as a dead
# network. It is F-PROXY now, with proxy_status= naming the answer; a proxy
# that tried and failed upstream (CONNECT 5xx) stays F-NET. chain.sh does
# not start L1 after an L0 F-PROXY: Chrome goes out through the same proxy.
PXPORT=18983; PXSOCKS=18984
pxstart() {
  fuser -k "$PXPORT/tcp" 2>/dev/null || true
  (cd "$T" && nohup python3 -I "$HERE/connectproxy.py" "$PXPORT" "$1" > "$T/px.out" 2>&1 & echo $! > "$T/px.pid")
  for i in $(seq 1 20); do (exec 3<>"/dev/tcp/127.0.0.1/$PXPORT") 2>/dev/null && break; sleep 0.25; done
}
pxstop() { kill "$(cat "$T/px.pid")" 2>/dev/null || true; fuser -k "$PXPORT/tcp" 2>/dev/null || true; }
# px <proxy> <cmd...>: run in the suite tree through that proxy, no cache.
px() { local p="$1"; shift; (cd "$T" && env -u HTTPS_PROXY -u https_proxy -u NO_PROXY -u no_proxy UB_ROUTECACHE=0 UB_PROXY="$p" L0_TIMEOUT=5 timeout 60 "$@" 2>/dev/null); }
pxm() { local p="$1"; shift; (cd "$MK" && env -u HTTPS_PROXY -u https_proxy -u NO_PROXY -u no_proxy UB_ROUTECACHE=0 UB_PROXY="$p" MUSE_ULTRA_RELAY=0 MUSE_ULTRA_STATE_DIR="$T/mock-state" timeout 60 "$@" 2>/dev/null); }
HP="http://127.0.0.1:$PXPORT"
PXU="https://ub-proxy-test.invalid/page"

pxstart 403
P=$(px "$HP" ./fetch.sh "$PXU" | grep '^%%CHAIN%%')
check "proxy CONNECT 403 is F-PROXY, not F-NET" 'status=fail code=F-PROXY' "$P"
check "F-PROXY names the proxy's answer" 'proxy_status=403' "$P"
check "proxy probe reads a CONNECT refusal" '403' "$(px "$HP" python3 -I "$T/proxyprobe.py" "$HP" "$PXU")"
CP=$(px "$HP" ./chain.sh read "$PXU"); CPRC=$?
check "chain stops after an L0 proxy refusal" 'final lane=L0 status=fail code=F-PROXY path=L0:F-PROXY>L1:skip(F-PROXY)' "$CP"
check "chain proxy refusal hands to L2 with the status" 'next_action=L2 proxy_status=403' "$CP"
check "chain proxy refusal exits 3" 'rc=3' "rc=$CPRC"
check "chain with UB_L1_AFTER_PROXY=1 still tries L1" 'path=L0:F-PROXY>L1:ok' "$(UB_L1_AFTER_PROXY=1 pxm "$HP" ./chain.sh read "$PXU" | grep '^%%CHAIN%%')"
# route cache: F-PROXY is kept 60s, and a cached refusal skips both lanes
(cd "$T" && rm -f route-cache.json && env -u HTTPS_PROXY -u https_proxy -u NO_PROXY -u no_proxy UB_PROXY="$HP" L0_TIMEOUT=5 timeout 60 ./chain.sh read "$PXU" >/dev/null 2>&1)
check "route cache keeps an L0 F-PROXY" 'l0=F-PROXY' "$(cd "$T" && python3 routecache.py get ub-proxy-test.invalid)"
check "cached proxy refusal skips both lanes" 'path=L0:skip(F-PROXY)>L1:skip(F-PROXY)' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy -u NO_PROXY -u no_proxy UB_PROXY="$HP" timeout 60 ./chain.sh read "$PXU" 2>/dev/null)"
(cd "$T" && python3 - <<'PYEOF'
import json, time
d = json.load(open('route-cache.json')); d['ub-proxy-test.invalid']['l0']['ts'] = time.time() - 61
json.dump(d, open('route-cache.json', 'w'))
PYEOF
)
check "F-PROXY expires from the route cache after 60s" 'l0=-' "$(cd "$T" && python3 routecache.py get ub-proxy-test.invalid)"
rm -f "$T/route-cache.json"
# L1 (mock browser): Chrome's tunnel error is asked back of the proxy
MP=$(MOCK_NAV=tunnel pxm "$HP" ./run.sh read "$PXU" | grep '^%%CHAIN%%')
check "L1 tunnel refusal is F-PROXY" 'status=fail code=F-PROXY' "$MP"
check "L1 F-PROXY carries the proxy's answer" 'proxy_status=403' "$MP"
check "L1 F-PROXY keeps the browser's error code" 'nav_error=net::ERR_TUNNEL_CONNECTION_FAILED' "$MP"
check "L1 open tunnel refusal is F-PROXY" 'code=F-PROXY' "$(MOCK_NAV=tunnel pxm "$HP" ./run.sh open "$PXU" | grep '^%%CHAIN%%')"
check "L1 lean read tunnel refusal is F-PROXY" 'code=F-PROXY' "$(MOCK_NAV=tunnel pxm "$HP" ./run.sh read --lean "$PXU" | grep '^%%CHAIN%%')"
check "L1 fp read tunnel refusal is F-PROXY" 'code=F-PROXY' "$(MOCK_NAV=tunnel pxm "$HP" ./run.sh read --fp "$PXU" | grep '^%%CHAIN%%')"
check "pdf tunnel refusal is F-PROXY" 'code=F-PROXY' "$(MOCK_NAV=tunnel pxm "$HP" ./pdf.sh "$PXU" "$T/px.pdf" | grep '^%%CHAIN%%')"
CO=$(MOCK_NAV=tunnel pxm "$HP" ./chain.sh open "$PXU")
check "chain open carries F-PROXY and the status" 'code=F-PROXY path=L1:F-PROXY' "$CO"
check "chain open final line names the proxy answer" 'proxy_status=403' "$CO"
check "L1 refused connection behind a proxy stays F-NET" 'code=F-NET' "$(MOCK_NAV=neterr pxm "$HP" ./run.sh read "$PXU" | grep '^%%CHAIN%%')"
pxstop
check "L1 tunnel error with no proxy to ask is still F-PROXY" 'code=F-PROXY' "$(MOCK_NAV=tunnel mk ./run.sh read "$PXU" | grep '^%%CHAIN%%')"
check "proxy probe prints nothing when the proxy is down" 'empty' "$(R=$(px "$HP" python3 -I "$T/proxyprobe.py" "$HP" "$PXU"); [ -z "$R" ] && echo empty || echo "got:$R")"

pxstart 407
P=$(px "$HP" ./fetch.sh "$PXU" | grep '^%%CHAIN%%')
check "proxy asking for credentials is F-PROXY" 'code=F-PROXY' "$P"
check "proxy credentials answer is named" 'proxy_status=407' "$P"
P=$(px "$HP" ./fetch.sh "http://ub-proxy-test.invalid/page" | grep '^%%CHAIN%%')
check "plain http 407 from the proxy is F-PROXY" 'code=F-PROXY' "$P"
check "plain http 407 keeps http=407" 'http=407 proxy_status=407' "$P"
pxstop

pxstart 502
P=$(px "$HP" ./fetch.sh "$PXU" | grep '^%%CHAIN%%')
check "proxy failing upstream (CONNECT 502) stays F-NET" 'code=F-NET' "$P"
check "F-NET names the proxy's 502" 'proxy_status=502' "$P"
check "L1 tunnel error with a 502 proxy is F-NET" 'code=F-NET' "$(MOCK_NAV=tunnel pxm "$HP" ./run.sh read "$PXU" | grep '^%%CHAIN%%')"
check "chain does not skip L1 after a proxy 502" 'path=L0:F-NET>L1:' "$(pxm "$HP" ./chain.sh read "$PXU" | grep '^%%CHAIN%%')"
pxstop

# fast.mjs speaks http proxies itself: same verdicts as fetch.sh
FP="$T/fast-px"
for S in 403 407 502; do
  pxstart "$S"
  fpx() { (cd "$T" && env -u HTTPS_PROXY -u https_proxy -u NO_PROXY -u no_proxy MUSE_ULTRA_STATE_DIR="$FP" UB_ROUTECACHE=0 UB_PROXY="$HP" L0_TIMEOUT=5 timeout 60 "$@" 2>/dev/null); }
  for u in "$PXU" http://ub-proxy-test.invalid/page; do
    A=$(fpx ./fetch.sh "$u" | noel); B=$(fpx ./fast.sh l0 "$u" | noel)
    check "fast L0 equals fetch.sh, proxy $S: $u" 'same' "$([ "$A" = "$B" ] && echo same || echo "differ: $A | $B")"
  done
  fpx ./fast.sh stop >/dev/null
  pxstop
done
pxstart 403
check "fast read stops after a proxy refusal" 'path=L0:F-PROXY>L1:skip(F-PROXY)' "$(fpx ./fast.sh read "$PXU")"
fpx ./fast.sh stop >/dev/null
pxstop

# socks5: reply 2 (not allowed by ruleset) is a refusal; reply 5 is the network
fuser -k "$PXSOCKS/tcp" 2>/dev/null || true
(cd "$T" && nohup python3 -I "$HERE/socks5.py" "$PXSOCKS" "$T/pxsocks.log" > "$T/pxsocks.out" 2>&1 & echo $! > "$T/pxsocks.pid")
for i in $(seq 1 20); do (exec 3<>"/dev/tcp/127.0.0.1/$PXSOCKS") 2>/dev/null && break; sleep 0.25; done
SP="socks5://127.0.0.1:$PXSOCKS"
P=$(px "$SP" ./fetch.sh "http://x.blocked.invalid:$PORT/public" | grep '^%%CHAIN%%')
check "socks5 ruleset refusal is F-PROXY" 'code=F-PROXY' "$P"
check "socks5 refusal names the reply" 'proxy_status=socks5:2' "$P"
check "socks5 refused connection stays F-NET" 'code=F-NET' "$(px "$SP" ./fetch.sh "http://ub-socks-test.invalid:$((PORT + 50))/x" | grep '^%%CHAIN%%')"
check "socks5 allowed host still reads" 'status=ok' "$(px "$SP" ./fetch.sh "http://ub-socks-test.invalid:$PORT/public" | grep '^%%CHAIN%%')"
check "proxy probe reads a socks5 refusal" 'socks5:2' "$(px "$SP" python3 -I "$T/proxyprobe.py" "$SP" "http://x.blocked.invalid:$PORT/")"
check "proxy probe reads a socks5 allow" 'socks5:0' "$(px "$SP" python3 -I "$T/proxyprobe.py" "$SP" "http://ub-socks-test.invalid:$PORT/")"
kill "$(cat "$T/pxsocks.pid")" 2>/dev/null || true
fuser -k "$PXSOCKS/tcp" 2>/dev/null || true
# no proxy at all: a refused port is the network
P=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy UB_ROUTECACHE=0 ./fetch.sh "http://127.0.0.1:$((PORT + 50))/x" 2>/dev/null | grep '^%%CHAIN%%')
check "direct refused connection stays F-NET" 'code=F-NET' "$P"
check "direct refused connection has no proxy_status" 'none' "$(printf '%s' "$P" | grep -q proxy_status && echo has || echo none)"

if [ "${UB_TEST_SKIP_L1:-}" != "1" ]; then
  check "001 L1 long doc stays ok"        'status=ok'   "$(l1 longdoc)"
  check "001 L1 challenge is F-BOT"       'code=F-BOT'  "$(l1 challenge)"
  check "F-RATE throttle page is F-RATE in L1" 'code=F-RATE' "$(l1 throttle)"
  check "002 L1 login wall is F-AUTH"     'code=F-AUTH' "$(l1 login)"
  check "002 L1 public page stays ok"     'status=ok'   "$(l1 public)"
  # --- U2 (2026-12-03, P-61): the daemon records the document's HTTP
  # status; the verdict carries http= and >= 400 fails as F-HTTP ---
  check "U2 L1 ok verdict carries http=200" 'http=200' "$(l1 public)"
  L1NF=$(l1 gone404)
  check "U2 L1 404 document is F-HTTP, not ok" 'code=F-HTTP' "$L1NF"
  check "U2 L1 F-HTTP verdict carries http=404" 'http=404' "$L1NF"
  L1NFO=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 90 ./run.sh open "http://127.0.0.1:$PORT/gone404" 2>/dev/null | grep '^%%CHAIN%%')
  check "U2 L1 open of a 404 document is F-HTTP" 'code=F-HTTP' "$L1NFO"
  L1LF=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 90 ./run.sh read --fp "http://127.0.0.1:$PORT/gone404" 2>/dev/null | grep '^%%CHAIN%%')
  check "U2 L1 fp read of a 404 document is F-HTTP" 'code=F-HTTP' "$L1LF"
  # --- navigation errors and late rendering in a real browser (2026-12) ---
  NOPORT=$((PORT + 50))
  L1NE=$(l1x "http://127.0.0.1:$NOPORT/nothing-listens")
  check "L1 refused connection is F-NET, not ok" 'status=fail code=F-NET' "$L1NE"
  check "L1 refused connection names the error" 'nav_error=net::ERR_CONNECTION_REFUSED' "$L1NE"
  check "L1 open of a refused connection is F-NET" 'code=F-NET' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 90 ./run.sh open "http://127.0.0.1:$NOPORT/x" 2>/dev/null | grep '^%%CHAIN%%')"
  check "L1 fp read of a refused connection is F-NET" 'code=F-NET' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 90 ./run.sh read --fp "http://127.0.0.1:$NOPORT/x" 2>/dev/null | grep '^%%CHAIN%%')"
  check "L1 unsafe port is F-NET" 'code=F-NET' "$(l1x "http://127.0.0.1:9/x")"
  for MS in 900 1500 3000; do
    check "L1 read waits for a body rendered at ${MS}ms" 'status=ok' "$(l1 late$MS)"
  done
  check "L1 open snapshots a body rendered at 900ms" 'public documentation' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 90 ./run.sh open "http://127.0.0.1:$PORT/late900" 2>/dev/null)"
  SP=$(stat -c '%a' "$MUSE_ULTRA_STATE_DIR/cdp-daemon.sock" 2>/dev/null || echo '?')
  check "004 daemon socket is owner-only" '600' "$SP"
  # --- round 2 (2026-12) in a real browser ---
  S0=$(date +%s.%N); L1PDF=$(l1 doc.pdf); L1PDF_S=$(awk -v s="$S0" -v e="$(date +%s.%N)" 'BEGIN{printf "%.1f", e-s}')
  check "L1 read of a PDF is F-TYPE" 'code=F-TYPE' "$L1PDF"
  check "L1 PDF F-TYPE names the type" 'ctype=application/pdf' "$L1PDF"
  check "L1 PDF answer comes without the settle wait" 'fast' "$(awk -v t="$L1PDF_S" 'BEGIN{print (t+0 < 3) ? "fast" : "slow:" t}')"
  check "chain open of a PDF points to pdf.sh" 'next_action=pdf.sh' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 120 ./chain.sh open "http://127.0.0.1:$PORT/doc.pdf" 2>/dev/null)"
  check "L1 JSON document is still read" 'status=ok' "$(l1 data.json)"
  S0=$(date +%s.%N); L1TINY=$(l1 tiny); L1TINY_S=$(awk -v s="$S0" -v e="$(date +%s.%N)" 'BEGIN{printf "%.1f", e-s}')
  check "L1 short page is F-EMPTY" 'code=F-EMPTY' "$L1TINY"
  check "L1 short page pays the settle wait once" 'once' "$(awk -v t="$L1TINY_S" 'BEGIN{print (t+0 < 7.5) ? "once" : "twice:" t}')"
  # Chrome starts with the Google background requests switched off
  # (time query, AI mode eligibility, search preconnect; net-log measured).
  # The browser process only: renderers carry --user-data-dir too, and a
  # lower renderer pid was picked first once (2026-12-15).
  CHCMD=$(for d in /proc/[0-9]*; do a=$(tr '\0' ' ' < "$d/cmdline" 2>/dev/null) || continue; case "$a" in *"--type="*) continue ;; *"--user-data-dir=$T/profile "*) echo "$a"; break ;; esac; done)
  check "Chrome starts with Google background requests off" 'NetworkTimeServiceQuerying,AimEnabled,AimServerRequestOnStartupEnabled,AimServerEligibilityEnabled,PreconnectToSearch' "$CHCMD"
  # A daemon killed hard leaves its Chrome holding the profile lock: the
  # next daemon must clear it, and stop must too (bug 4, round 2).
  for ROUND in 1 2; do
    (cd "$T" && env -u HTTPS_PROXY -u https_proxy ./run.sh warm >/dev/null 2>&1)
    DPID=$(cat "$MUSE_ULTRA_STATE_DIR/cdp-daemon.pid" 2>/dev/null || echo 0)
    [ "$DPID" -gt 1 ] && kill -9 "$DPID" 2>/dev/null; sleep 1
    check "after a hard daemon kill the next read works (round $ROUND)" 'status=ok' "$(l1 public)"
  done
  DPID=$(cat "$MUSE_ULTRA_STATE_DIR/cdp-daemon.pid" 2>/dev/null || echo 0)
  [ "$DPID" -gt 1 ] && kill -9 "$DPID" 2>/dev/null; sleep 1
  (cd "$T" && ./run.sh stop >/dev/null 2>&1); sleep 1
  check "stop clears an orphaned Chrome on this profile" 'none' "$(pgrep -f -- "--user-data-dir=$T/profile" >/dev/null 2>&1 && echo alive || echo none)"

  # --- chain.sh vault-aware routing (2026-11-28) ---
  COUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy AGENT_VAULT_META="$VMETA" timeout 120 ./chain.sh open "http://127.0.0.1:$PORT/login" 2>/dev/null); CRC=$?
  check "chain F-AUTH with vault entry routes to vault-login" 'next_action=vault-login vault=localtest-x' "$COUT"
  check "chain vault route exit code is 5" 'rc=5' "rc=$CRC"
  COUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy AGENT_VAULT_META="$T/no-meta.json" timeout 120 ./chain.sh open "http://127.0.0.1:$PORT/login" 2>/dev/null); CRC=$?
  check "chain F-AUTH without vault entry keeps L2 handoff" 'next_action=L2' "$COUT"
  check "chain L2 handoff exit code is 3" 'rc=3' "rc=$CRC"

  # --- fail-closed password guard (2026-11-28) ---
  cat > "$T/guard.js" <<EOF
const t = await taskSpace('guard-test');
const p = await t.newPage();
await p.goto('http://127.0.0.1:$PORT/guardpage');
let refused = 'no';
try { await p.type('#gpw', 'should-not-type'); } catch (e) { refused = String((e && e.message) || e).includes('password_field_refused') ? 'yes' : 'other'; }
let typed = '';
try { await p.type('#q', 'hello'); typed = await p.evaluate(() => document.querySelector('#q').value); } catch (e) { typed = 'ERR'; }
await t.finish({ keep: [] });
console.log('guard-refused=' + refused + ' typed=' + typed);
EOF
  GOUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 90 ./run.sh -f guard.js 2>/dev/null)
  check "guard refuses typing into a password field" 'guard-refused=yes' "$GOUT"
  check "guard still types into a text field" 'typed=hello' "$GOUT"

  # --- daemon start lock: a stale lock is reclaimed (2026-11-28) ---
  (cd "$T" && ./run.sh stop >/dev/null 2>&1)
  LOCKDIR="$HOME/.local/share/muse-ultra-browser/daemon.start.lock"
  mkdir -p "$LOCKDIR"; touch -d '1 hour ago' "$LOCKDIR"
  printf 'console.log("lock-ok");\n' > "$T/lock.js"
  LOUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 90 ./run.sh -f lock.js 2>/dev/null)
  check "stale daemon start lock is reclaimed" 'lock-ok' "$LOUT"

  # --- vault-login mock flows (fake vault, local pages only) ---
  mkdir -p "$T/vault"
  cp "$SRC/../agent-vault/vault.py" "$T/vault/vault.py"
  python3 "$T/vault/vault.py" init >/dev/null 2>&1
  printf '%s' '{"username":"tester","password":"pw-1234"}' | python3 "$T/vault/vault.py" store localtest --purpose '로컬 테스트용 가짜 항목' >/dev/null 2>&1
  VOUT=$(node "$T/vault-login.mjs" "http://127.0.0.1:$PORT/vaultlogin" localtest --site example.com 2>/dev/null); VRC=$?
  check "vault-login origin gate refuses a foreign site" '"status":"origin_mismatch"' "$VOUT"
  check "vault-login origin refusal exit code is 2" 'rc=2' "rc=$VRC"
  VOUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy MUSE_ULTRA_VAULT_PY="$T/vault/vault.py" timeout 120 node vault-login.mjs "http://127.0.0.1:$PORT/vaultlogin" localtest --site 127.0.0.1 2>/dev/null)
  check "vault-login local flow logs in" '"status":"logged_in"' "$VOUT"
  ANS="$T/captcha-answer.txt"; STATE="$T/captcha-state.json"
  ( sleep 6; printf 'AB12' > "$ANS" ) &
  VOUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy MUSE_ULTRA_VAULT_PY="$T/vault/vault.py" timeout 180 node vault-login.mjs "http://127.0.0.1:$PORT/vaultcaptcha" localtest --site 127.0.0.1 --wait-answer-file "$ANS" --state-file "$STATE" --wait-timeout 90 2>/dev/null)
  check "vault-login CAPTCHA answer-file bridge logs in" '"status":"logged_in"' "$VOUT"
  VOUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy MUSE_ULTRA_VAULT_PY="$T/vault/vault.py" timeout 120 node vault-login.mjs "http://127.0.0.1:$PORT/vaultcaptcha" localtest --site 127.0.0.1 2>/dev/null)
  check "vault-login CAPTCHA handoff names next action" '"next_action":"captcha-answer"' "$VOUT"
  check "vault-login CAPTCHA handoff is not completed" '"handoff_completed":false' "$VOUT"
  check "chain F-DETECT carries handoff_completed=false" 'next_action=${NEXT_ACTION:-none}${FINAL_EXTRA:-} handoff_completed=false' "$(cat "$T/chain.sh")"
  if [ -f "$ANS" ]; then AEX=present; else AEX=gone; fi
  check "vault-login consumes the answer file" 'gone' "$AEX"
  SM=$(stat -c '%a' "$STATE" 2>/dev/null || echo '?')
  check "vault-login state file is 0600" '600' "$SM"
  # --- vault-login round 2 (2026-11-29): two-step, OTP, already-signed-in ---
  VOUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy MUSE_ULTRA_VAULT_PY="$T/vault/vault.py" timeout 120 node vault-login.mjs "http://127.0.0.1:$PORT/vault2step" localtest --site 127.0.0.1 2>/dev/null)
  check "vault-login two-step sign-in logs in" '"status":"logged_in"' "$VOUT"
  VOUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy MUSE_ULTRA_VAULT_PY="$T/vault/vault.py" timeout 120 node vault-login.mjs "http://127.0.0.1:$PORT/vaulthome" localtest --site 127.0.0.1 2>/dev/null)
  check "vault-login no-form page with a session is already_signed_in" '"status":"already_signed_in"' "$VOUT"
  OTPF="$T/otp.txt"; printf '424242' > "$OTPF"; chmod 600 "$OTPF"
  VOUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy MUSE_ULTRA_VAULT_PY="$T/vault/vault.py" timeout 120 node vault-login.mjs "http://127.0.0.1:$PORT/vaultotp" localtest --site 127.0.0.1 --otp-file "$OTPF" 2>/dev/null)
  check "vault-login seeded OTP from file logs in" '"status":"logged_in"' "$VOUT"
  if [ -f "$OTPF" ]; then OEX=present; else OEX=gone; fi
  check "vault-login deletes the OTP file after reading" 'gone' "$OEX"
  VOUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy MUSE_ULTRA_VAULT_PY="$T/vault/vault.py" timeout 120 node vault-login.mjs "http://127.0.0.1:$PORT/vaultotp" localtest --site 127.0.0.1 --otp 000000 2>/dev/null)
  check "vault-login wrong OTP is verification_rejected" '"status":"verification_rejected"' "$VOUT"
  OTPB="$T/otp-open.txt"; printf '424242' > "$OTPB"; chmod 644 "$OTPB"
  VOUT=$(node "$T/vault-login.mjs" "http://127.0.0.1:$PORT/vaultotp" localtest --site 127.0.0.1 --otp-file "$OTPB" 2>/dev/null); VRC=$?
  check "vault-login refuses a world-readable OTP file" 'otp_file_mode_open' "$VOUT"
  check "vault-login OTP file refusal exit code is 2" 'rc=2' "rc=$VRC"
  OTPS="$T/otp-link.txt"; ln -sf "$OTPB" "$OTPS"
  VOUT=$(node "$T/vault-login.mjs" "http://127.0.0.1:$PORT/vaultotp" localtest --site 127.0.0.1 --otp-file "$OTPS" 2>/dev/null)
  check "vault-login refuses a symlinked OTP file" 'otp_file_is_symlink' "$VOUT"
  # --- chain UB_AUTO_LOGIN: F-AUTH -> vault-login -> retry lane ---
  printf '{"localtest":{"purpose":"chain auto-login test","site":"127.0.0.1"}}\n' > "$T/chain-meta.json"
  COUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy AGENT_VAULT_META="$T/chain-meta.json" MUSE_ULTRA_VAULT_PY="$T/vault/vault.py" UB_AUTO_LOGIN=1 timeout 240 ./chain.sh open "http://127.0.0.1:$PORT/cookielogin" 2>/dev/null); CRC=$?
  check "chain auto-login retries the lane to ok" 'status=ok' "$COUT"
  check "chain auto-login path names vault-login" 'L1:vault-login' "$COUT"
  check "chain auto-login exit code is 0" 'rc=0' "rc=$CRC"
  # --- pdf CLI (2026-11-29) ---
  POUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 120 ./run.sh pdf "http://127.0.0.1:$PORT/public" "$T/out.pdf" --margin 10 --scale 0.9 2>/dev/null)
  check "pdf prints a page to PDF" 'mode=pdf status=ok' "$POUT"
  MAGIC=$(head -c 5 "$T/out.pdf" 2>/dev/null || echo none)
  check "pdf output carries the %PDF- magic" '%PDF-' "$MAGIC"
  POUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 120 ./run.sh pdf "http://127.0.0.1:9/nope" "$T/nope.pdf" 2>/dev/null)
  check "pdf navigation failure is F-NET, not a PDF of the error page" 'code=F-NET' "$POUT"
  check "pdf navigation failure names the error" 'nav_error=net::ERR_UNSAFE_PORT' "$POUT"
  # round 2: an error status is not a page to print
  rm -f "$T/nf.pdf"
  POUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 120 ./run.sh pdf "http://127.0.0.1:$PORT/gone404" "$T/nf.pdf" 2>/dev/null)
  check "pdf of a 404 page is F-HTTP" 'code=F-HTTP' "$POUT"
  check "pdf of a 404 page carries http=404" 'http=404' "$POUT"
  check "pdf of a 404 page writes no file" 'nofile' "$([ -f "$T/nf.pdf" ] && echo file || echo nofile)"
  check "pdf of a 500 page is F-HTTP" 'http=500' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 120 ./run.sh pdf "http://127.0.0.1:$PORT/e500" "$T/e5.pdf" 2>/dev/null)"
  POUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 120 ./run.sh pdf "http://localhost:$PORT/redir" "$T/x2.pdf" 2>/dev/null)
  check "pdf cross-host redirect is a policy block, not F-NET" 'code=F-EMPTY' "$POUT"
  check "pdf cross-host redirect names the target" 'landed_elsewhere=1 from_host=localhost to_host=127.0.0.1 fp_blocked=1' "$POUT"
  (cd "$T" && ./run.sh pdf "http://127.0.0.1:$PORT/public" "$T/x.pdf" --bogus >/dev/null 2>&1); PRC=$?
  check "pdf unknown option exits 2" 'rc=2' "rc=$PRC"
  # --- round 3 (2026-11-30): dialog auto-dismiss + landed host ---
  cat > "$T/dialog.js" <<EOF
const t = await taskSpace("dlg" + Date.now());
const p = await t.newPage();
await p.goto("http://127.0.0.1:$PORT/dialog");
const els = await p.elements();
const b = els.elements.find(e => (e.text || "").includes("Ask"));
await p.click(b.id);
let marker = "";
for (let i = 0; i < 20; i++) {
  marker = await p.evaluate(() => document.getElementById("marker").textContent);
  if (marker !== "pending") break;
  await new Promise(r => setTimeout(r, 250));
}
console.log("DIALOGMARKER=" + marker);
await t.finish({ keep: [] });
EOF
  DOUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 60 ./run.sh -f "$T/dialog.js" 2>/dev/null)
  check "dialog is auto-dismissed and the script completes" 'DIALOGMARKER=answer-false' "$DOUT"
  # L1 landed host, live (the round-3 NOTE here blamed a daemon
  # cross-site session wedge — that was wrong twice over: the fixture
  # server was single-threaded and parked the browser's connections,
  # and run.sh's landed grep then killed lean/fp reads silently under
  # set -euo pipefail. Both fixed 2026-11-30; these tests pin them.)
  L1X=$(l1x "http://localhost:$PORT/redir")
  check "L1 full cross-host redirect lands" 'status=ok' "$L1X"
  check "L1 full cross-host landed fields" 'landed_elsewhere=1 from_host=localhost to_host=127.0.0.1' "$L1X"
  L1LEAN=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 90 ./run.sh read --lean "http://localhost:$PORT/redir" 2>/dev/null | grep '^%%CHAIN%%')
  check "L1 lean cross-host lands and reports" 'landed_elsewhere=1 from_host=localhost to_host=127.0.0.1' "$L1LEAN"
  L1FP=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 90 ./run.sh read --fp "http://127.0.0.1:$PORT/public" 2>/dev/null | grep '^%%CHAIN%%')
  check "L1 fp read returns a verdict (no silent death)" 'status=ok' "$L1FP"
  L1FPX=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 90 ./run.sh read --fp "http://localhost:$PORT/redir" 2>/dev/null | grep '^%%CHAIN%%')
  check "L1 fp cross-host is blocked by policy, verdict intact" 'status=fail' "$L1FPX"
  check "L1 fp cross-host reports the miss" 'landed_elsewhere=1' "$L1FPX"
  # round 2: the policy block is our own, not a network failure
  check "L1 fp cross-host is not F-NET" 'code=F-EMPTY' "$L1FPX"
  check "L1 fp cross-host names the blocked target" 'from_host=localhost to_host=127.0.0.1 fp_blocked=1' "$L1FPX"
  VREGEX=$(cd "$T" && node -e '
const src = require("fs").readFileSync("vault-login.mjs", "utf8");
const m = src.match(/const isVerify = .*?\/([^/]+)\/i\.test/);
if (!m) { console.log("NOREGEX"); process.exit(0); }
const re = new RegExp(m[1], "i");
const hits = ["기기확인", "2fa 인증", "2FA required"].map(s => re.test(s) ? "hit" : "miss").join(",");
const dash = re.test("대시보드 환영합니다") ? "bad-hit" : "clean";
console.log(hits + " " + dash);
')
  check "isVerify knows the no-space and 2fa forms, not dashboards" 'hit,hit,hit clean' "$VREGEX"
  cat > "$T/typefacts.js" <<EOF
const t = await taskSpace("tf" + Date.now());
const p = await t.newPage();
await p.goto("http://127.0.0.1:$PORT/typepage");
const els = await p.elements();
const short = els.elements.find(e => e.placeholder === "shortcode");
const plain = els.elements.find(e => e.placeholder === "plainfield");
const r1 = await p.type(short.id, "0123456789", { clear: true });
const r2 = await p.type(plain.id, "abc", { clear: true });
console.log("TYPEFACTS=" + JSON.stringify({ a: r1, b: r2 }));
await t.finish({ keep: [] });
EOF
  TOUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 60 ./run.sh -f "$T/typefacts.js" 2>/dev/null)
  check "type readback sees the maxlength cut" '"value_len":5' "$TOUT"
  check "type readback flags the short value" '"value_short":1' "$TOUT"
  check "type readback counts a full value" '"value_len":3' "$TOUT"
  # --- editable guard + href_len + not_shown + invalid selector (2026-12-01) ---
  cat > "$T/editguard.js" <<EOF
const t = await taskSpace("eg" + Date.now());
const p = await t.newPage();
await p.goto("http://127.0.0.1:$PORT/editpage");
const attempt = async (ref) => {
  try { await p.type(ref, "x"); return "typed"; }
  catch (e) { return String((e && e.message) || e).includes("not_editable") ? "not_editable" : "other"; }
};
const dis = await attempt("#dis");
const ro = await attempt("#ro");
const cbx = await attempt("#cbx");
const sel = await attempt("#sel");
let ce = "other";
try { await p.type("#ce", "hello"); ce = await p.evaluate(() => document.querySelector("#ce").textContent.includes("hello") ? "typed" : "empty"); }
catch (e) { ce = "ERR"; }
const els = await p.elements();
const link = els.elements.find(e => e.href && e.href.includes("/p?"));
await p.evaluate(() => { for (let i = 0; i < 305; i++) { const a = document.createElement("a"); a.href = "#x" + i; a.textContent = "L" + i; a.style.display = "block"; document.body.appendChild(a); } });
const els2 = await p.elements();
let selErr = "other";
try { await p.click("div[["); } catch (e) { selErr = String((e && e.message) || e).includes("invalid_selector") ? "invalid_selector" : "other"; }
console.log("EDITGUARD dis=" + dis + " ro=" + ro + " cbx=" + cbx + " sel=" + sel + " ce=" + ce
  + " href_len=" + (link ? link.href_len : "none")
  + " not_shown=" + (els2.not_shown >= 5 ? "many" : String(els2.not_shown))
  + " selerr=" + selErr);
await t.finish({ keep: [] });
EOF
  EOUT=$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 60 ./run.sh -f "$T/editguard.js" 2>/dev/null)
  check "type refuses a disabled field" 'dis=not_editable' "$EOUT"
  check "type refuses a readonly field" 'ro=not_editable' "$EOUT"
  check "type refuses a checkbox" 'cbx=not_editable' "$EOUT"
  check "type refuses a select" 'sel=not_editable' "$EOUT"
  check "type still types into contenteditable" 'ce=typed' "$EOUT"
  check "elements reports the true length of a cut href" 'href_len=4' "$EOUT"
  check "elements counts what the cap did not show" 'not_shown=many' "$EOUT"
  check "a malformed selector is named invalid_selector" 'selerr=invalid_selector' "$EOUT"
  # --- check command (2026-11-30) ---
  chk() { (cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 120 ./run.sh check "http://127.0.0.1:$PORT/checkpage" "$@" 2>/dev/null | grep '^%%CHAIN%%'); }
  CK=$(chk '#cb1')
  check "check turns an unchecked box on with one click" 'status=ok' "$CK"
  check "check reports the change" 'changed=1 clicks=1' "$CK"
  check "check reports kind and origin state" 'kind=checkbox was=off' "$CK"
  CK=$(chk '#cb2')
  check "check on an already-on box clicks nothing" 'clicks=0' "$CK"
  check "check already-on reports was=on" 'was=on native=1' "$CK"
  CK=$(chk '#cb2' --off)
  check "check --off unchecks" 'want=off changed=1' "$CK"
  CK=$(chk '#r1')
  check "check selects a radio" 'kind=radio was=off' "$CK"
  CK=$(chk '#r2' --off)
  check "radio --off is refused before clicking" 'code=F-CHECK' "$CK"
  check "radio refusal names itself" 'refuse=radio_cannot_uncheck' "$CK"
  check "radio refusal clicked nothing" 'clicks=0' "$CK"
  CK=$(chk '#cbd')
  check "disabled box is refused as F-CHECK" 'refuse=check_disabled' "$CK"
  CK=$(chk '#sw')
  check "aria switch is driven and named" 'kind=switch' "$CK"
  check "aria switch reports its facts" 'native=0 aria=1' "$CK"
  check "aria switch changed" 'changed=1' "$CK"
  CK=$(chk '#lab')
  check "label target follows to its control" 'kind=checkbox was=off' "$CK"
  CK=$(chk '#missing')
  check "missing target is F-SELECTOR" 'code=F-SELECTOR' "$CK"
  check "missing target names itself" 'refuse=element_not_found' "$CK"
  CK=$(chk 'div[[')
  check "malformed selector is F-SELECTOR" 'code=F-SELECTOR' "$CK"
  check "malformed selector names itself" 'refuse=invalid_selector' "$CK"
  (cd "$T" && ./run.sh check "http://127.0.0.1:$PORT/checkpage" '#cb1' --bogus >/dev/null 2>&1); CRC2=$?
  check "check unknown option exits 2" 'rc=2' "rc=$CRC2"

  # --- API server (2026-12-01): access-key auth + run.sh reuse ---
  APIPORT=18777
  APIBASE="http://127.0.0.1:$APIPORT"
  fuser -k "$APIPORT/tcp" 2>/dev/null || true
  sleep 0.5
  (cd "$T" && ./run.sh api --gen-key >/dev/null 2>&1)
  check "api gen-key creates the key file" 'yes' "$([ -f "$MUSE_ULTRA_STATE_DIR/api-key" ] && echo yes || echo no)"
  APIKEY=$(cat "$MUSE_ULTRA_STATE_DIR/api-key")
  (cd "$T" && env -u HTTPS_PROXY -u https_proxy UB_API_PORT=$APIPORT node api-server.mjs >/dev/null 2>&1 & echo $! > "$T/api.pid")
  for i in $(seq 1 20); do curl -s -o /dev/null "$APIBASE/v1/status" && break || sleep 0.5; done
  check "api without a key is 401" 'F-API-AUTH' "$(curl -s "$APIBASE/v1/status")"
  check "api with a wrong key is 401" 'F-API-AUTH' "$(curl -s -H 'X-API-Key: wrong' "$APIBASE/v1/status")"
  check "api status with the key" '"ok":true' "$(curl -s -H "X-API-Key: $APIKEY" "$APIBASE/v1/status")"
  check "api read returns the fixture body" '"ok":true' "$(curl -s -X POST -H "X-API-Key: $APIKEY" -H 'content-type: application/json' -d "{\"url\":\"http://127.0.0.1:$PORT/longdoc\"}" "$APIBASE/v1/read")"
  check "api run executes a daemon script" 'api-run-ok' "$(curl -s -X POST -H "X-API-Key: $APIKEY" -H 'content-type: application/json' -d '{"script":"console.log(\"api-run-ok\");"}' "$APIBASE/v1/run")"
  check "api read rejects a non-URL" 'F-API-ARG' "$(curl -s -X POST -H "X-API-Key: $APIKEY" -H 'content-type: application/json' -d '{"url":"not-a-url"}' "$APIBASE/v1/read")"
  kill $(cat "$T/api.pid") 2>/dev/null || true
  fuser -k "$APIPORT/tcp" 2>/dev/null || true

  # --- Speed round 3 (2026-12): early read + change-detection settle ---
  S0=$(date +%s.%N); HOUT=$(l1 hangimg)
  HS=$(awk -v s="$S0" -v e="$(date +%s.%N)" 'BEGIN{printf "%.1f", e-s}')
  check "L1 reads a page whose image never loads" 'status=ok' "$HOUT"
  check "L1 does not wait for the load event once text is there" 'early' "$(awk -v t="$HS" 'BEGIN{print (t+0 < 4) ? "early" : "waited:" t}')"
  check "L1 read of a page streamed in two parts keeps the tail" 'STREAM-TAIL-MARKER' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy timeout 90 ./run.sh read "http://127.0.0.1:$PORT/stream" 2>/dev/null)"
  check "L1 with UB_READ_EARLY=0 still reads" 'status=ok' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy UB_READ_EARLY=0 timeout 90 ./run.sh read "http://127.0.0.1:$PORT/public" 2>/dev/null | grep '^%%CHAIN%%')"
  python3 "$T/ratewin.py" ok 127.0.0.1
  check "fast read of a late page goes L0 then L1" 'path=L0:F-EMPTY>L1:ok' "$(cd "$T" && env -u HTTPS_PROXY -u https_proxy UB_ROUTECACHE=0 timeout 90 ./fast.sh read "http://127.0.0.1:$PORT/late900" 2>/dev/null | grep '^%%CHAIN%%')"
  "$T/fast.sh" stop >/dev/null 2>&1 || true

  # --- Parallel instances (2026-12-01): env bundles + isolation ---
  check "instances env w1 pins its api port" 'UB_API_PORT=18766' "$(bash "$T/instances.sh" env w1)"
  check "instances env w1 pins its cdp port" 'MUSE_ULTRA_CDP_PORT=19223' "$(bash "$T/instances.sh" env w1)"
  check "instances env w2 pins its cdp port" 'MUSE_ULTRA_CDP_PORT=19224' "$(bash "$T/instances.sh" env w2)"
  check "instances env rejects a bad name" 'unknown instance' "$(bash "$T/instances.sh" env nope 2>&1)"
  IH="$T/inst-home"; mkdir -p "$IH"
  HOME="$IH" bash "$T/instances.sh" run w1 warm >/dev/null 2>&1
  check "instance w1 daemon reports its own profile" 'profile-w1' "$(HOME="$IH" bash "$T/instances.sh" run w1 status 2>/dev/null)"
  check "instance w1 state dir is separate" 'yes' "$([ -S "$IH/.local/share/muse-ultra-browser-w1/cdp-daemon.sock" ] && echo yes || echo no)"
  HOME="$IH" bash "$T/instances.sh" run w1 stop >/dev/null 2>&1
fi

echo "----"
echo "tests: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
