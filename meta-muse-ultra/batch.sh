#!/usr/bin/env bash
# meta-muse-ultra batch driver — run several Ultra steps inside ONE exec.
# Why: every separate exec that (re)starts the daemon or touches a new host
# can raise approval cards, and each exec pays shell/client startup again.
# A batch keeps the daemon warm across steps and pays the cold start once.
#
# Usage: batch.sh <steps-file>
#   Steps file, one step per line (blank lines and # comments are skipped):
#     warm
#     keep | resume | stop
#     read  [--lean|--fp] <url>
#     open  [--lean|--fp] <url>
#     js    <script-file>
#   Each step's stdout is passed through, preceded by a header line:
#     %%BATCH-STEP%% <n> <step text>
#   Final line:
#     %%BATCH%% steps=<n> ok=<n> fail=<n> elapsed_s=<s>
#   Exit code: 0 when every step succeeded, 1 otherwise (all steps still run).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Argument guard (2026-12-03, adopted from pickle-ultra-browser P-69):
# exactly one steps file; extras are refused, not silently dropped.
if [ $# -ne 1 ]; then echo "usage: batch.sh <steps-file>" >&2; exit 2; fi
STEPS="$1"
[ -f "$STEPS" ] || { echo "batch.sh: steps file not found: $STEPS" >&2; exit 1; }

START=$(date +%s.%N)
N=0; OK=0; FAIL=0
while IFS= read -r line || [ -n "$line" ]; do
  # trim leading/trailing whitespace
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  [ -z "$line" ] && continue
  case "$line" in \#*) continue ;; esac
  N=$((N+1))
  echo "%%BATCH-STEP%% $N $line"
  # word-split the step line intentionally (URLs/paths must not contain spaces)
  set -- $line
  cmd="${1:-}"; shift || true
  RC=0
  # Step grammar (2026-12-03, adopted from pickle-ultra-browser P-72):
  # a step that does not match its command's grammar is a FAILED STEP
  # (counted, the batch continues) — never a silent partial run. The
  # old js step's ${1:?} expansion error killed the whole batch shell
  # mid-file; a flag after the URL in a read step was silently dropped
  # by run.sh, so the step "ran" under different rules than written.
  case "$cmd" in
    read|open)
      ok=1; nurl=0
      for a in "$@"; do
        case "$a" in
          --lean|--fp) [ $nurl -eq 1 ] && ok=0 ;;
          -*) ok=0 ;;
          *) nurl=$((nurl+1)) ;;
        esac
      done
      [ $nurl -ne 1 ] && ok=0
      if [ $ok -eq 1 ]; then "$HERE/run.sh" "$cmd" "$@" || RC=$?
      else echo "batch.sh: bad $cmd step (want: $cmd [--lean|--fp] <url>): $line" >&2; RC=1; fi
      ;;
    js)
      if [ $# -eq 1 ]; then "$HERE/run.sh" -f "$1" || RC=$?
      else echo "batch.sh: bad js step (want: js <script-file>): $line" >&2; RC=1; fi
      ;;
    warm|keep|resume|stop)
      if [ $# -eq 0 ]; then "$HERE/run.sh" "$cmd" || RC=$?
      else echo "batch.sh: bad $cmd step (takes no arguments): $line" >&2; RC=1; fi
      ;;
    *) echo "batch.sh: unknown step: $cmd" >&2; RC=1 ;;
  esac
  if [ $RC -eq 0 ]; then OK=$((OK+1)); else FAIL=$((FAIL+1)); fi
done < "$STEPS"
ELAPSED=$(awk -v s="$START" -v e="$(date +%s.%N)" 'BEGIN{printf "%.1f", e-s}')
echo "%%BATCH%% steps=$N ok=$OK fail=$FAIL elapsed_s=$ELAPSED"
[ $FAIL -eq 0 ]
