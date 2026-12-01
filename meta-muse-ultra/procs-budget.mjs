#!/usr/bin/env node
// procs-budget.mjs — can this host still launch a browser?
// (2026-12-01, adopted from pickle-ultra-browser P-56; rules
// re-implemented for this tree.)
//
// The failure this answers: when the uid's process slots (RLIMIT_NPROC)
// run out, a Chrome launch dies with "pthread_create: Resource
// temporarily unavailable" or "Cannot fork", and the command that was
// running reports F-NET / F-JS — a wrong name for a host condition.
// One Chrome tree holds ~140-153 threads on this class of host, and
// RLIMIT_NPROC counts THREADS per real uid on Linux, so the budget is
// arithmetic, not opinion:
//
//   free < NEED            starve — a launch now likely fails (EAGAIN)
//   NEED <= free < NEED+SPARE  tight — one tree fits, a second does not
//   free >= NEED+SPARE     ok
//
// The limit is the soft "Max processes" value from /proc/self/limits;
// 'unlimited' is reported as such, never as 0. This check never fails
// doctor: a busy host is a condition to report, not a broken install.
// It only reads /proc — it kills nothing and changes nothing.
//
// CLI: `node procs-budget.mjs --doctor` prints "LEVEL<TAB>text" where
// LEVEL is PASS (ok/unlimited), WARN (tight/starve) or SKIP (unknown).
import { readdirSync, readFileSync } from 'node:fs';

export const NEED = 150;  // one Chrome tree (measured 140-153 threads)
export const SPARE = 40;  // the daemon plus a test suite

export function parseProcLimit(limitsText) {
  const line = String(limitsText || '').split('\n').find((l) => l.startsWith('Max processes'));
  if (!line) return { kind: 'unknown' };
  const m = line.match(/\s(\d+)\s+(\d+)\s+\S+\s*$/);
  if (!m) return { kind: 'unlimited' }; // "unlimited unlimited processes"
  return { kind: 'limited', soft: Number(m[1]), hard: Number(m[2]) };
}

export function countUidThreads(uid, procRoot = '/proc') {
  let used = 0;
  let names;
  try { names = readdirSync(procRoot); } catch { return -1; }
  for (const name of names) {
    if (!/^\d+$/.test(name)) continue;
    let status;
    try { status = readFileSync(procRoot + '/' + name + '/status', 'utf8'); } catch { continue; }
    const u = status.match(/^Uid:\s+(\d+)/m);
    if (!u || Number(u[1]) !== uid) continue;
    const t = status.match(/^Threads:\s+(\d+)/m);
    if (t) used += Number(t[1]);
  }
  return used;
}

export function judgeProcs(used, limit) {
  if (!limit || limit.kind === 'unknown' || used < 0) {
    return { level: 'SKIP', verdict: 'unknown', text: 'process budget not measurable on this host' };
  }
  if (limit.kind === 'unlimited') {
    return { level: 'PASS', verdict: 'unlimited', text: 'verdict=unlimited used=' + used + ' (no Max processes limit)' };
  }
  const free = limit.soft - used;
  const base = 'used=' + used + ' free=' + free + ' limit=' + limit.soft;
  if (free < NEED) {
    return { level: 'WARN', verdict: 'starve', text: 'verdict=starve ' + base + ' — a browser launch now likely fails with EAGAIN; stop the other browser (run.sh stop)' };
  }
  if (free < NEED + SPARE) {
    return { level: 'WARN', verdict: 'tight', text: 'verdict=tight ' + base + ' — one Chrome tree fits, a second browser does not' };
  }
  return { level: 'PASS', verdict: 'ok', text: 'verdict=ok ' + base };
}

export function probeProcs() {
  let limitsText = '';
  try { limitsText = readFileSync('/proc/self/limits', 'utf8'); } catch { /* unknown */ }
  const limit = parseProcLimit(limitsText);
  const used = countUidThreads(process.getuid ? process.getuid() : -1);
  return judgeProcs(used, limit);
}

if (process.argv[1] && process.argv[1].endsWith('procs-budget.mjs')) {
  const r = probeProcs();
  console.log(r.level + '\t' + r.text);
}
