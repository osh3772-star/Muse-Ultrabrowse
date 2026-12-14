#!/usr/bin/env node
// cdp-client.mjs — Muse Ultra Browser raw-CDP client (companion to cdp-daemon.mjs).
// Drop-in replacement for the old `muse-ultra-browser` client invocation:
//   node cdp-client.mjs < script.js     run a script in the daemon
//   node cdp-client.mjs --status        daemon status (JSON)
//   node cdp-client.mjs --stop          stop daemon (+ its Chrome)
// Auto-starts the daemon on first use. Connection failures are reported with
// the strings run.sh's retry greps for ("daemon.sock" / "ECONNREFUSED").
import { connect } from 'node:net';
import { spawn } from 'node:child_process';
import { existsSync, mkdirSync, openSync, statSync, rmSync, utimesSync, readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { homedir } from 'node:os';

const STATE_DIR = process.env.MUSE_ULTRA_STATE_DIR || join(homedir(), '.local', 'share', 'muse-ultra-browser');
const SOCK = join(STATE_DIR, 'cdp-daemon.sock');
const HERE = new URL('.', import.meta.url).pathname;
const DAEMON = join(HERE, 'cdp-daemon.mjs');
const sleep = ms => new Promise(r => setTimeout(r, ms));
const PIDFILE = join(STATE_DIR, 'cdp-daemon.pid');
const PROFILE = process.env.MUSE_ULTRA_PROFILE || join(HERE, 'profile');

// --stop helpers. A daemon whose event loop is stuck (a client script in
// an endless synchronous loop) never reads the stop message and ignores
// SIGTERM (its SIGTERM handler runs on the same loop), so --stop used to
// exit 0 after 3s with the daemon still running. Now: polite stop first,
// then signals to the pid in the pid file, but only after /proc confirms
// that pid is still a cdp-daemon.mjs process (a recycled pid is left alone).
function cmdlineOf(pid) {
  try { return readFileSync(`/proc/${pid}/cmdline`, 'utf8').split('\0'); } catch { return null; }
}
function daemonPid() {
  let pid;
  try { pid = Number(readFileSync(PIDFILE, 'utf8').trim()); } catch { return 0; }
  if (!Number.isInteger(pid) || pid <= 1) return 0;
  const cmd = cmdlineOf(pid);
  if (!cmd || !cmd.some(a => a.endsWith('cdp-daemon.mjs'))) return 0;
  return pid;
}
function alive(pid) {
  try { process.kill(pid, 0); } catch (e) { return e.code === 'EPERM'; }
  const cmd = cmdlineOf(pid);
  return !!(cmd && cmd.some(a => a.endsWith('cdp-daemon.mjs')));
}
async function waitGone(pid, ms) {
  for (let t = 0; t < ms; t += 100) { if (!alive(pid)) return true; await sleep(100); }
  return !alive(pid);
}
function killProfileChrome({ orphansOnly = false } = {}) {
  // Chrome launched for THIS profile only (matched by its exact
  // --user-data-dir argument); a SIGKILLed daemon cannot do this itself.
  // orphansOnly: leave it alone if its parent is a live daemon (round 2).
  const want = `--user-data-dir=${PROFILE}`;
  const pids = [];
  for (const d of readdirSync('/proc')) {
    if (!/^\d+$/.test(d)) continue;
    const cmd = cmdlineOf(d);
    if (cmd && cmd.includes(want)) pids.push(Number(d));
  }
  if (orphansOnly) {
    for (const pid of pids) {
      let ppid = 0;
      try { ppid = Number((readFileSync(`/proc/${pid}/status`, 'utf8').match(/^PPid:\s+(\d+)/m) || [])[1] || 0); } catch { continue; }
      if (ppid <= 1 || pids.includes(ppid)) continue;
      const pc = cmdlineOf(ppid);
      if (pc && pc.some(a => a.endsWith('cdp-daemon.mjs'))) return 0;
    }
  }
  let n = 0;
  for (const pid of pids) { try { process.kill(pid, 'SIGKILL'); n++; } catch {} }
  return n;
}
async function politeStop() {
  if (!existsSync(SOCK)) return false;
  const s = await tryConnect().catch(() => null);
  if (!s) return false;
  return new Promise(res => {
    const t = setTimeout(() => { s.destroy(); res(false); }, 3000);
    s.on('data', () => {});
    s.on('error', () => {});
    s.on('close', () => { clearTimeout(t); res(true); });
    s.write(JSON.stringify({ type: 'stop' }) + '\n');
  });
}
async function stopDaemon() {
  const pid = daemonPid();
  const replied = await politeStop();
  if (!pid) {
    // No live daemon on record: nothing left but a possibly stale socket
    // and, after a daemon was SIGKILLed, its orphaned Chrome on this
    // profile (2026-12 round 2: stop used to leave it holding the lock).
    if (!replied) { try { rmSync(SOCK, { force: true }); } catch {} }
    const chromes = killProfileChrome({ orphansOnly: true });
    if (chromes) console.error(`cdp-client: no daemon running; killed ${chromes} orphaned chrome process(es) on this profile`);
    return 0;
  }
  if (await waitGone(pid, replied ? 2500 : 500)) return 0;
  try { process.kill(pid, 'SIGTERM'); } catch {}
  if (!(await waitGone(pid, 1000))) {
    try { process.kill(pid, 'SIGKILL'); } catch {}
    await waitGone(pid, 2000);
  }
  if (alive(pid)) {
    console.error(`cdp-client: --stop failed, daemon pid ${pid} is still running`);
    return 1;
  }
  const chromes = killProfileChrome();
  try { rmSync(SOCK, { force: true }); rmSync(PIDFILE, { force: true }); } catch {}
  console.error(`cdp-client: daemon pid ${pid} did not stop on request; killed it` + (chromes ? ` and ${chromes} chrome process(es)` : ''));
  return 0;
}

function tryConnect() {
  return new Promise((res, rej) => {
    const s = connect(SOCK);
    s.once('connect', () => res(s));
    s.once('error', rej);
  });
}

// Daemon start lock (2026-11-28, adopted from pickle-ultra-browser PUB-205):
// one starter per state directory. Two clients that both found no socket
// used to spawn two daemons on the same socket path and profile; one lost
// the bind and callers attached to whichever won, sometimes a daemon on its
// way out. mkdirSync is atomic, so the directory is the lock: the winner
// starts the daemon, everyone else waits for the socket, a lock older than
// 15s is stale, and the lock is always removed in finally. run.sh's
// run_client ECONNREFUSED retry stays as the outer safety net.
const START_LOCK = join(STATE_DIR, 'daemon.start.lock');
async function ensureDaemon() {
  try { const s = await tryConnect(); s.destroy(); return; } catch {}
  // Spawn the daemon detached with THIS process's environment (the old
  // harness had the same semantics: scripts see the daemon-start env).
  // STATE_DIR must exist before opening the log file — on a fresh install
  // it does not, and openSync throws ENOENT before the daemon (which would
  // create the dir itself) ever starts. Bug found 2026-11-26.
  mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 });
  const deadline = Date.now() + 20000;
  let haveLock = false;
  while (Date.now() < deadline) {
    try { mkdirSync(START_LOCK, { mode: 0o700 }); haveLock = true; break; } catch (e) {
      if (e && e.code !== 'EEXIST') throw e;
      try {
        const st = statSync(START_LOCK);
        if (Date.now() - st.mtimeMs > 15000) { rmSync(START_LOCK, { recursive: true, force: true }); continue; }
      } catch {}
      await sleep(250);
      try { const s = await tryConnect(); s.destroy(); return; } catch {}
    }
  }
  if (!haveLock) throw new Error('cdp-client: daemon start lock still held after 20s — another client is starting it');
  try {
    try { const s = await tryConnect(); s.destroy(); return; } catch {}
    const logFd = openSync(join(STATE_DIR, 'cdp-daemon.log'), 'a');
    const child = spawn(process.execPath, [DAEMON], {
      detached: true, stdio: ['ignore', logFd, logFd], env: process.env,
    });
    child.unref();
    for (let i = 0; i < 60; i++) {
      await sleep(250);
      // Lock heartbeat (2026-11-30, adopted from pickle-ultra-browser
      // 13차 A4): we HOLD the start lock during this wait, and the stale
      // rule is 15s — without a refresh, a second client could read our
      // live lock as stale and steal it mid-start. Refresh every ~2s.
      if (i % 8 === 7) { try { utimesSync(START_LOCK, new Date(), new Date()); } catch {} }
      try { const s = await tryConnect(); s.destroy(); return; } catch {}
    }
    throw new Error('cdp-client: cannot connect to daemon.sock (ECONNREFUSED) — daemon did not start; see cdp-daemon.log');
  } finally {
    try { rmSync(START_LOCK, { recursive: true, force: true }); } catch {}
  }
}

async function sendAndStream(msg) {
  const sock = await tryConnect().catch(() => null);
  if (!sock) {
    const e = new Error('cdp-client: connect daemon.sock failed (ECONNREFUSED)');
    e.resendClass = 'not_delivered';
    throw e;
  }
  return new Promise((resolve, reject) => {
    let buf = '';
    let sent = false;
    let settled = false;
    // Resend classification (2026-11-29, adopted from pickle-ultra-browser):
    // a failure BEFORE the request was written is not_delivered — nothing
    // ran, re-sending is safe. A failure AFTER the write but before the
    // daemon's done message is response_lost — the script may already
    // have executed, so the outcome is unknown. Before this, a daemon
    // that closed the socket without replying left the promise pending
    // forever and the caller learned nothing but its own timeout.
    const fail = (err) => {
      if (settled) return;
      settled = true;
      if (!sent) {
        err.resendClass = 'not_delivered';
      } else {
        err.resendClass = 'response_lost';
        err.message = 'response-lost outcome_unknown=1 (' + String((err && err.message) || err) + ')';
      }
      reject(err);
    };
    sock.setEncoding('utf8'); // whole characters only (see cdp-daemon.mjs socket server)
    sock.on('data', chunk => {
      buf += chunk;
      let nl;
      while ((nl = buf.indexOf('\n')) >= 0) {
        const line = buf.slice(0, nl); buf = buf.slice(nl + 1);
        if (!line) continue;
        let m; try { m = JSON.parse(line); } catch { continue; }
        if (m.type === 'out') process.stdout.write(m.text);
        else if (m.type === 'err') process.stderr.write(m.text);
        else if (m.type === 'done') { settled = true; sock.end(); resolve(m.code); }
      }
    });
    sock.on('error', fail);
    sock.on('close', () => fail(new Error('daemon.sock closed before done')));
    sock.write(JSON.stringify(msg) + '\n', () => { sent = true; });
  });
}

const mode = process.argv[2] || '';
try {
  if (mode === '--stop') {
    process.exit(await stopDaemon());
  } else if (mode === '--status') {
    if (!existsSync(SOCK)) { console.log(JSON.stringify({ daemon: 'down' })); process.exit(0); }
    await ensureDaemon().catch(() => {});
    const code = await sendAndStream({ type: 'status' }).catch(() => { console.log(JSON.stringify({ daemon: 'down' })); return 0; });
    process.exit(code);
  } else {
    const chunks = [];
    for await (const c of process.stdin) chunks.push(c);
    const script = Buffer.concat(chunks).toString('utf8');
    await ensureDaemon();
    const code = await sendAndStream({ type: 'run', script });
    process.exit(code);
  }
} catch (e) {
  console.error('cdp-client: ' + String(e && e.message || e));
  // 69 = not delivered (safe to re-send), 75 = response lost (the script
  // may already have run — outcome unknown). See resend-policy.sh.
  if (e && e.resendClass === 'not_delivered') process.exit(69);
  if (e && e.resendClass === 'response_lost') process.exit(75);
  process.exit(1);
}
