#!/usr/bin/env bash
# resend-policy.sh — should a failed cdp-client run be sent again?
# (2026-11-29, adopted from pickle-ultra-browser's resend-policy.)
#
# The question that matters after a failure is not "did it fail" but "did
# the request reach the daemon, and did it perhaps already run". The
# client names the two ends of that scale with exit codes:
#   69  not delivered — the request never reached the daemon (connect
#       refused / socket missing). Re-sending cannot double anything.
#   75  response lost — the request was written but the reply never came
#       (daemon died mid-run, socket closed). The script may ALREADY have
#       executed: re-sending a mutating script could click twice, submit
#       twice, type twice.
# ub_resend_decision <readonly|mutating> <rc> <stderr-file> prints one of:
#   done                     rc was 0
#   retry:not_delivered      safe for any class
#   retry:readonly_lost      response lost, but the work was read-only
#   no-retry:outcome_unknown response lost after a mutating script
#   no-retry:timeout         the caller's timeout fired (rc 124)
#   no-retry:error           anything else
ub_resend_decision() {
  local class="$1" rc="$2" errf="$3"
  if [ "$rc" -eq 0 ]; then echo "done"; return; fi
  if [ "$rc" -eq 124 ]; then echo "no-retry:timeout"; return; fi
  # A local setup failure (no browser binary, browser died at start) is
  # not a delivery problem: resending only repeats the same failure.
  if grep -q 'UB_SETUP' "$errf" 2>/dev/null; then echo "no-retry:setup"; return; fi
  if grep -qiE 'outcome_unknown|response-lost' "$errf" 2>/dev/null; then
    if [ "$class" = "readonly" ]; then echo "retry:readonly_lost"; else echo "no-retry:outcome_unknown"; fi
    return
  fi
  if [ "$rc" -eq 69 ] || grep -qiE 'daemon\.sock|ECONNREFUSED|ENOENT|socket hang up' "$errf" 2>/dev/null; then
    echo "retry:not_delivered"; return
  fi
  echo "no-retry:error"
}
