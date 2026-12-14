#!/usr/bin/env node
// cdp-daemon.mjs — Muse Ultra Browser raw-CDP daemon (harness replacement, 2026-11-26).
//
// Why: the previous harness (ego-browser v2.2.1 generation, both the stock
// launcher and the ego-linux fork) delivered the first Fetch.requestPaused
// event to scripts ~15s after navigation (measured 2026-11-26: 15,029ms on
// the fork, ~15,000ms on the stock launcher vs 79-88ms over raw CDP).
// This daemon speaks CDP directly over the browser WebSocket and pushes
// events to scripts immediately. Zero npm dependencies (Node >= 22 globals).
//
// It exposes the same script surface run.sh generates code against:
//   taskSpace(name) / claimTaskSpace(id) -> { id, name, newPage(), pages(), finish({keep}) }
//   page: cdp(), events(), evaluate(), goto(), snapshot(), screenshot(), close()
//   page (input, 2026-11-26): elements(), click(), focus(), type(), typeText(), press()
//   page (challenge, 2026-11-27): challenge()
//   page (snapshot diff, 2026-11-27): snapshot({diff:true}) — Aside
//     transplant step 1 of 5; see skill-dev-2026-11-27/aside-analysis/NOTE.md
//   page (event signals + downloads, 2026-11-27): drainEvents(),
//     waitForEvent(), downloads(), waitForDownload() — Aside transplant
//     step 2 of 5; same NOTE.md
//   page (snapshot scoping, 2026-11-27): snapshot({ref|selector,
//     interactiveOnly}) — Aside transplant step 3 of 5; same NOTE.md
//   page (a11y states + session fetch + pdf/annotated screenshot,
//     2026-11-27): snapshot state tokens; fetchInPage(), apiFallback(),
//     pdf(), annotatedScreenshot() — Aside transplant step 5 of 5
// Scripts run IN THIS PROCESS (AsyncFunction), so they see this daemon's
// environment — identical semantics to the old harness (agent-vault relies
// on the daemon-start environment, e.g. AGENT_VAULT_VALUE).
//
// --- Trust model (explicit, 2026-11-29 — gap step S1) -------------------
// 1. assertNotPasswordField() is a safety guard on the type()/typeText()
//    input primitives ONLY; it is NOT an execution boundary. Scripts run
//    in this process with evaluate() and raw cdp() access, so a script
//    can set a password field's value via evaluate or dispatch raw CDP
//    Input events without ever calling type()/typeText() — confirmed in
//    the 2026-11-29 architecture re-verification. The guard exists to
//    stop accidental/mistaken password typing through the sanctioned
//    primitives, not to make arbitrary script execution safe.
// 2. The ONLY sanctioned path for entering a password is
//    vault-login.mjs (origin/HTTPS-gated, agent-vault backed). Any other
//    script-side password entry is out-of-policy by procedure, even
//    though the daemon cannot technically prevent it (see 1).
// 3. When the daemon is launched wrapped by agent-vault
//    (`vault.py use <entry> --via env -- ...`), AGENT_VAULT_VALUE is
//    present in THIS daemon process's environment and is therefore
//    visible to every script run in it. That exposure is structural:
//    never log, print, or persist the value; scripts may only test its
//    presence as a boolean.
// 4. vault-login.mjs's origin gate accepts the --site host itself OR a
//    subdomain of it (h === site || h.endsWith('.' + site)). That
//    subdomain allowance is a deliberate design choice, scoped to the
//    credential-owning site's own domain only — it never extends to a
//    different registrable domain.
//
// Protocol (Unix socket, newline-delimited JSON):
//   -> {type:"run", script:"..."}  <- {type:"out"|"err", text} ... {type:"done", code}
//   -> {type:"status"}             <- {type:"status-result", ...} {type:"done", code:0}
//   -> {type:"stop"}               <- {type:"done", code:0} then daemon exits
import { spawn } from 'node:child_process';
import { createServer } from 'node:net';
import { AsyncLocalStorage } from 'node:async_hooks';
import { mkdirSync, writeFileSync, rmSync, openSync, existsSync, readdirSync, readFileSync, statSync, chmodSync, lstatSync, readlinkSync, writeSync } from 'node:fs';
import { join } from 'node:path';
import { homedir, hostname } from 'node:os';
import util from 'node:util';

const STATE_DIR = process.env.MUSE_ULTRA_STATE_DIR || join(homedir(), '.local', 'share', 'muse-ultra-browser');
const SOCK = join(STATE_DIR, 'cdp-daemon.sock');
const PIDFILE = join(STATE_DIR, 'cdp-daemon.pid');
const HERE = new URL('.', import.meta.url).pathname;
// What to spawn as "Chrome": CHROME_PATH from the environment (config.env
// via run.sh/ub-config.sh) wins; default is this tree's chrome-wrapper.sh.
const WRAPPER = process.env.CHROME_PATH || join(HERE, 'chrome-wrapper.sh');
const PROFILE = process.env.MUSE_ULTRA_PROFILE || join(HERE, 'profile');
const HEADLESS = process.env.MUSE_ULTRA_HEADLESS !== '0';
const EPHEMERAL = process.env.MUSE_ULTRA_EPHEMERAL === '1';
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;

mkdirSync(STATE_DIR, { recursive: true });
writeFileSync(PIDFILE, String(process.pid));

// ---------------------------------------------------------------- Chrome/CDP
let chromeProc = null;
let chromePort = 0;
let ws = null;
let readyPromise = null;
let nextId = 1;
const pending = new Map();          // id -> {res, rej}
const sessions = new Map();         // sessionId -> {targetId, events: [], loadWaiters: [], signals: []}

// --- Async event signals + downloads (2026-11-27, Aside transplant ②) ---
// Aside's harness pushes popup/download/tab-close signals to the agent
// instead of letting it discover them by polling. Browser-level Target
// events carry no sessionId; downloads arrive as Browser.* (browser
// level, because Browser.setDownloadBehavior runs with
// eventsEnabled:true) and/or Page.* (session level) — both feed the
// same registry, deduplicated by guid + state transition.
const DL_DIR = join(STATE_DIR, 'downloads'); // completed downloads land here
const browserSignals = [];          // {t, kind:'popup'|'tab_closed', targetId, url}
const popupTargets = new Set();     // targetIds a page opened (openerId set)
const downloads = new Map();        // guid -> download record
const downloadLog = [];             // ordered lifecycle entries for drainEvents()
let dlBehaviorSet = false;
function pushCapped(arr, item, cap) {
  arr.push(item);
  if (arr.length > cap) arr.splice(0, arr.length - cap);
}
function noteDownload(kind, rec) {
  pushCapped(downloadLog, { t: Date.now(), kind, ...rec }, 500);
}
function noteDownloadEvent(method, p, sessionId) {
  const guid = p.guid || '';
  if (!guid) return;
  if (method.endsWith('downloadWillBegin')) {
    if (downloads.has(guid)) return; // Browser.* and Page.* can both report it
    const rec = { guid, url: p.url || '', filename: p.suggestedFilename || '', state: 'inProgress', received: 0, total: -1, sessionId: sessionId || null, startedAt: Date.now() };
    downloads.set(guid, rec);
    noteDownload('download_started', { ...rec });
  } else if (method.endsWith('downloadProgress')) {
    const rec = downloads.get(guid) || { guid, url: '', filename: '', state: '', received: 0, total: -1, sessionId: sessionId || null, startedAt: Date.now() };
    const prevState = rec.state;
    rec.state = p.state || rec.state;
    if (p.receivedBytes !== undefined) rec.received = p.receivedBytes;
    if (p.totalBytes !== undefined) rec.total = p.totalBytes;
    downloads.set(guid, rec);
    if (rec.state === 'completed' && prevState !== 'completed') noteDownload('download_completed', { ...rec });
    else if (rec.state === 'canceled' && prevState !== 'canceled') noteDownload('download_canceled', { ...rec });
  }
}
function resolveDownloadPath(filename) {
  if (!filename) return null;
  const direct = join(DL_DIR, filename);
  if (existsSync(direct)) return direct;
  // Chrome uniquifies collisions as "name (1).ext" — take the newest match.
  try {
    const m = /^(.*?)(\.[^.]+)?$/.exec(filename);
    const base = m[1], ext = m[2] || '';
    const cands = readdirSync(DL_DIR)
      .filter(f => f.startsWith(base + ' (') && f.endsWith(')' + ext))
      .map(f => ({ f, mt: statSync(join(DL_DIR, f)).mtimeMs }))
      .sort((a, b) => b.mt - a.mt);
    return cands.length ? join(DL_DIR, cands[0].f) : null;
  } catch { return null; }
}

const DEBUG = process.env.UB_CDP_DEBUG === '1';
const dbg = (...a) => { if (DEBUG) try { writeFileSync(join(STATE_DIR, 'cdp-debug.log'), a.join(' ') + '\n', { flag: 'a' }); } catch {} };
function cdpSend(method, params = {}, sessionId) {
  return new Promise((res, rej) => {
    const id = nextId++;
    pending.set(id, { res, rej });
    dbg(Date.now(), 'SEND', id, method, sessionId || '-');
    ws.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
  });
}

function onWsMessage(ev) {
  let m;
  try { m = JSON.parse(ev.data); } catch { return; }
  if (m.id && pending.has(m.id)) {
    const { res, rej } = pending.get(m.id);
    pending.delete(m.id);
    dbg(Date.now(), 'RECV', m.id, m.error ? 'ERR ' + (m.error.message || '') : 'ok');
    if (m.error) rej(new Error(m.error.message || JSON.stringify(m.error)));
    else res(m.result);
    return;
  }
  dbg(Date.now(), 'EVT', m.method || '?', m.sessionId || '-');
  if (m.method && !m.sessionId) {
    // Browser-level events (no sessionId): popup targets, tab closes,
    // browser-level download lifecycle.
    if (m.method === 'Target.targetCreated') {
      const ti = (m.params && m.params.targetInfo) || {};
      // Only targets a PAGE opened (openerId set) count as popups —
      // targets we create ourselves via Target.createTarget are our
      // own pages, and Chrome's initial about:blank has no opener.
      if (ti.type === 'page' && ti.openerId) {
        popupTargets.add(ti.targetId);
        pushCapped(browserSignals, { t: Date.now(), kind: 'popup', targetId: ti.targetId, url: ti.url || '' }, 500);
      }
    } else if (m.method === 'Target.targetDestroyed') {
      const tid = m.params && m.params.targetId;
      const wasPopup = tid && popupTargets.delete(tid);
      const wasOurs = tid && [...sessions.values()].some(s => s.targetId === tid);
      if (tid && (wasPopup || wasOurs)) {
        pushCapped(browserSignals, { t: Date.now(), kind: 'tab_closed', targetId: tid, url: '' }, 500);
      }
    } else if (m.method === 'Browser.downloadWillBegin' || m.method === 'Browser.downloadProgress') {
      noteDownloadEvent(m.method, m.params || {}, null);
    }
  }
  if (m.method && m.sessionId && sessions.has(m.sessionId)) {
    const s = sessions.get(m.sessionId);
    // Armed Fetch policy: answer requestPaused IMMEDIATELY here in the event
    // handler. If scripts answer via events()+cdp() instead, the pump's next
    // Runtime.evaluate deadlocks against the paused document (evaluate is
    // queued until the navigation commits; the commit waits for the Fetch
    // answer) — measured 2026-11-26. The old harness masked this by
    // delivering events ~15s late, after evaluates had already returned.
    if (m.method === 'Fetch.requestPaused' && s.fetchPolicy) {
      const p = m.params || {};
      let decision;
      try {
        decision = s.fetchPolicy.policy({
          url: (p.request && p.request.url) || '',
          method: (p.request && p.request.method) || '',
          resourceType: p.resourceType || '',
          requestId: p.requestId,
        });
      } catch { decision = s.fetchPolicy.fallback; }
      if (decision === 'continue') {
        cdpSend('Fetch.continueRequest', { requestId: p.requestId }, m.sessionId).catch(() => {});
      } else {
        cdpSend('Fetch.failRequest', { requestId: p.requestId, errorReason: 'BlockedByClient' }, m.sessionId).catch(() => {});
      }
    }
    // Curated session signals for drainEvents(): JS dialogs (a dialog
    // blocks the page until handled, so scripts need to know) and the
    // session-level download lifecycle. Popup/tab-close signals come
    // from the browser-level Target branch above — Page.windowOpen is
    // deliberately NOT mirrored here, it would double-report every
    // popup (each window.open also creates a target).
    if (m.method === 'Page.javascriptDialogOpening' && s.signals) {
      // Dismiss every JS dialog the moment it opens (2026-11-30, adopted
      // from pickle-ultra-browser 13차 A1): an unanswered dialog blocks
      // the renderer, so the click that opened it "succeeded" while the
      // rest of the script stalled into a 60s F-TIMEOUT. Always dismiss
      // (accept:false) — accepting a confirm can execute a deletion and
      // accepting beforeunload discards typed input. The signal records
      // that WE dismissed it, so callers can tell an auto-dismissed
      // dialog from one a script handled itself.
      s.signals.push({ t: Date.now(), kind: 'dialog', dialogType: (m.params && m.params.type) || '', message: (m.params && m.params.message) || '', dismissed: 1, dialogFrom: 'auto' });
      cdpSend('Page.handleJavaScriptDialog', { accept: false }, m.sessionId).catch(() => {});
    }
    if (m.method === 'Page.downloadWillBegin' || m.method === 'Page.downloadProgress') {
      noteDownloadEvent(m.method, m.params || {}, m.sessionId);
    }
    // Document response status, keyed by frameId (P-61): the LAST
    // Document response a frame received is its current document —
    // redirect hops share the frame and arrive in order, so last-write
    // is the final status. UBPage.httpStatus() resolves the main
    // frame's entry against the live frame tree. Bounded: frames are
    // few per page, and the map dies with the session.
    if (m.method === 'Network.responseReceived' && s.docStatus) {
      const p = m.params || {};
      const resp = p.response || {};
      if (p.type === 'Document' && p.frameId && resp.status) {
        if (s.docStatus.size > 50) s.docStatus.clear();
        s.docStatus.set(p.frameId, { status: resp.status, url: resp.url || '', loaderId: p.loaderId || '' });
      }
    }
    s.events.push({ method: m.method, params: m.params });
    if (s.events.length > 10000) s.events.splice(0, s.events.length - 10000);
    if (m.method === 'Page.loadEventFired' || m.method === 'Page.frameStoppedLoading') {
      const w = s.loadWaiters.splice(0);
      for (const fn of w) fn(m.method);
    }
  }
}

// A crashed Chrome leaves SingletonLock -> "<hostname>-<pid>" behind and
// the next launch can refuse the profile. Clear it only when provably
// stale: the target names another host, or its pid is dead on this host.
// A live owner's lock is never touched. (2026-11-29, adopted from
// pickle-ultra-browser's cold-start cuts.)
function clearStaleSingletonLock() {
  const lock = join(PROFILE, 'SingletonLock');
  let target;
  try { target = readlinkSync(lock); } catch { return; }
  const m = String(target).match(/^(.*)-(\d+)$/);
  let stale = false;
  if (!m) stale = true;
  else if (m[1] !== hostname()) stale = true;
  else {
    try { process.kill(Number(m[2]), 0); } catch (e) { stale = !e || e.code === 'ESRCH'; }
  }
  if (!stale) return;
  for (const f of ['SingletonLock', 'SingletonCookie', 'SingletonSocket']) {
    try { rmSync(join(PROFILE, f), { force: true }); } catch {}
  }
  try { writeSync(2, 'cdp-daemon: cleared stale SingletonLock (' + target + ')\n'); } catch {}
}

// Orphaned Chrome (2026-12 round 2): a daemon killed with SIGKILL leaves
// its Chrome running on this profile. That Chrome holds SingletonLock
// with a LIVE pid, so clearStaleSingletonLock rightly keeps the lock and
// every later launch failed (F-SETUP chrome_start) until someone killed
// Chrome by hand. Only one daemon runs per state dir and only the daemon
// launches Chrome on PROFILE, so a Chrome found at launch on exactly this
// --user-data-dir (an exact argument match: another instance's profile
// never matches) is an orphan of an earlier daemon here. Stop it.
function profileChromePids() {
  const want = `--user-data-dir=${PROFILE}`;
  const out = [];
  for (const d of readdirSync('/proc')) {
    if (!/^\d+$/.test(d) || Number(d) === process.pid) continue;
    let args;
    try { args = readFileSync(`/proc/${d}/cmdline`, 'utf8').split('\0'); } catch { continue; }
    if (args.includes(want)) out.push(Number(d));
  }
  return out;
}
// A Chrome whose parent is another LIVE daemon is that daemon's, not an
// orphan (a SIGKILLed daemon's Chrome is re-parented to init or a
// subreaper): never touch it.
function ownedByOtherDaemon(pids) {
  for (const pid of pids) {
    let ppid = 0;
    try { ppid = Number((readFileSync(`/proc/${pid}/status`, 'utf8').match(/^PPid:\s+(\d+)/m) || [])[1] || 0); } catch { continue; }
    if (ppid <= 1 || ppid === process.pid || pids.includes(ppid)) continue;
    let pargs = '';
    try { pargs = readFileSync(`/proc/${ppid}/cmdline`, 'utf8'); } catch { continue; }
    if (pargs.includes('cdp-daemon.mjs')) return ppid;
  }
  return 0;
}
async function reapOrphanChrome() {
  let pids = profileChromePids();
  if (!pids.length) return 0;
  const owner = ownedByOtherDaemon(pids);
  if (owner) {
    try { writeSync(2, `cdp-daemon: chrome on this profile belongs to live daemon pid ${owner}; not touching it\n`); } catch {}
    return 0;
  }
  const n = pids.length;
  for (const p of pids) { try { process.kill(p, 'SIGTERM'); } catch {} }
  for (let i = 0; i < 30 && (pids = profileChromePids()).length; i++) await new Promise(r => setTimeout(r, 100));
  for (const p of pids) { try { process.kill(p, 'SIGKILL'); } catch {} }
  for (let i = 0; i < 20 && profileChromePids().length; i++) await new Promise(r => setTimeout(r, 100));
  try { writeSync(2, `cdp-daemon: stopped ${n} orphaned chrome process(es) on this profile\n`); } catch {}
  return n;
}

async function launchChrome() {
  await reapOrphanChrome();
  // Fixed-ish port (never 0: Chrome reports navigator.webdriver=true on an
  // OS-assigned debugging port — same reasoning as ego-linux's launcher).
  // MUSE_ULTRA_CDP_PORT pins the first candidate when set.
  const pinned = Number(process.env.MUSE_ULTRA_CDP_PORT || 0);
  const candidates = [...new Set([pinned, 19222, 19223, 19224, 19225, 19226].filter(Boolean))];
  for (const p of candidates) {
    try {
      const r = await fetch(`http://127.0.0.1:${p}/json/version`);
      if (r.ok) throw new Error('busy');
    } catch (e) { if (e.message !== 'busy') { chromePort = p; break; } }
  }
  if (!chromePort) chromePort = candidates[0];
  const args = [
    `--remote-debugging-port=${chromePort}`, '--remote-debugging-address=127.0.0.1',
    `--user-data-dir=${PROFILE}`,
    '--no-first-run', '--no-default-browser-check', '--disable-dev-shm-usage',
    '--no-sandbox', '--disable-setuid-sandbox', '--mute-audio',
    '--disable-blink-features=AutomationControlled',
    // Background-throttling off (2026-12-03): the daemon drives many
    // targets in ONE headless window, so every page but one is "hidden"
    // and Chrome clamps its timers to >=1000ms (measured: a 15x300ms
    // sleep chain on a hidden page took 14.7s vs 4.5s foregrounded).
    // Sleep-polling evaluates inflated ~3x, steps crossed the client's
    // 60s timeout, and the orphaned scripts piled onto the same page.
    // These are the standard automation flags (puppeteer/playwright
    // ship the same set); they change no page-visible fingerprint
    // beyond making background pages run at full speed.
    '--disable-background-timer-throttling', '--disable-backgrounding-occluded-windows',
    '--disable-renderer-backgrounding',
    ...(HEADLESS ? ['--headless=new', '--hide-scrollbars', '--window-size=1280,800'] : []),
    'about:blank',
  ];
  clearStaleSingletonLock();
  const logFd = openSync(join(STATE_DIR, 'cdp-chrome.log'), 'a');
  chromeProc = spawn(WRAPPER, args, { stdio: ['ignore', logFd, 'pipe'], env: process.env });
  // The DevTools endpoint is announced on stderr ("DevTools listening on
  // ws://...") ahead of anything /json/version polling can see — parse it
  // from a rolling tail (tee'd through to cdp-chrome.log) and keep the
  // poll as fallback. (2026-11-29, adopted from pickle-ultra-browser.)
  let stderrWsUrl = null;
  let stderrTail = '';
  chromeProc.stderr.on('data', (d) => {
    try { writeSync(logFd, d); } catch {}
    stderrTail = (stderrTail + d.toString()).slice(-8192);
    const m = stderrTail.match(/DevTools listening on (ws:\/\/\S+)/);
    if (m) stderrWsUrl = m[1];
  });
  // Early-exit tracking (fail fast): when the wrapper exits before the
  // DevTools endpoint shows up (no Chromium binary, bad flags, crash),
  // stop polling at once and say why, instead of waiting out the full
  // 20s poll and reporting a bare "never came up".
  let earlyExit = null;
  chromeProc.on('error', (e) => { earlyExit = earlyExit || { err: String(e && e.message || e) }; });
  chromeProc.on('exit', (code, signal) => { earlyExit = earlyExit || { code, signal }; });
  chromeProc.on('exit', () => {
    chromeProc = null; ws = null; readyPromise = null; sessions.clear(); spaces.clear();
    dlBehaviorSet = false; downloads.clear(); downloadLog.length = 0;
    browserSignals.length = 0; popupTargets.clear();
  });
  // Wait for the DevTools endpoint, then connect the browser-level socket.
  let ver = null;
  for (let i = 0; i < 200 && !ver; i++) {
    if (stderrWsUrl) { ver = { webSocketDebuggerUrl: stderrWsUrl }; break; }
    // A launcher that exits 0 may have handed off to a browser that keeps
    // running, so only a failed exit (or spawn error) ends the wait early.
    if (earlyExit && (earlyExit.err || earlyExit.signal || earlyExit.code !== 0)) break;
    try { const r = await fetch(`http://127.0.0.1:${chromePort}/json/version`); if (r.ok) ver = await r.json(); } catch {}
    if (!ver) await new Promise(r => setTimeout(r, 100));
  }
  if (!ver) {
    // UB_SETUP marks a local setup failure (no browser, browser died at
    // start): run.sh reports it as F-SETUP, never as a site's F-NET, and
    // resend-policy.sh does not resend it.
    const tail = stderrTail.split('\n').map(l => l.trim()).filter(Boolean).slice(0, 3).join(' | ').slice(0, 400);
    let why;
    if (earlyExit && (earlyExit.err || earlyExit.signal || earlyExit.code !== 0)) {
      why = earlyExit.err ? `chrome could not be started (${earlyExit.err})`
        : `chrome exited before devtools came up (code=${earlyExit.code} signal=${earlyExit.signal})`;
    } else {
      why = 'chrome devtools endpoint never came up';
      try { if (chromeProc) chromeProc.kill('SIGKILL'); } catch {}
    }
    throw new Error(`UB_SETUP ${why}${tail ? ': ' + tail : ''} (see cdp-chrome.log)`);
  }
  ws = new WebSocket(ver.webSocketDebuggerUrl);
  await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
  ws.onmessage = onWsMessage;
  // Discover targets so popup tabs (window.open / target=_blank) surface
  // as Target.targetCreated signals (see drainEvents()).
  try { await cdpSend('Target.setDiscoverTargets', { discover: true }); } catch {}
}

function ensureChrome() {
  if (!readyPromise) {
    readyPromise = launchChrome().catch(e => { readyPromise = null; throw e; });
  }
  return readyPromise;
}

// ---------------------------------------------------------------- Input primitives
// Transplanted 2026-11-26 from muse-desktop src/chromeControl.js (MIT,
// mobiusbagel/muse-desktop): SNAPSHOT_SCRIPT, buildRectScript,
// buildFocusScript, SPECIAL_KEYS + keyDefinition — verbatim except that the
// snapshot's body-text field is dropped (read/snapshot already cover text)
// and invalidParams() becomes a plain Error.
const ELEMENT_ID_ATTR = 'data-muse-id';
const MAX_SNAPSHOT_ELEMENTS = 300;
// AX roles treated as interactive for snapshot({interactiveOnly:true})
// (2026-11-27, Aside transplant step 3 — the role list from cskwork's
// aside-browser-skill snapshot options) and for the [clickable] state
// annotation (step 5: Aside's a11y tree annotates focus/clickable/iframe
// states; the state tokens ride INSIDE the existing single [..] bracket
// so snaptrim's line grammar — role "name" [one bracket group] — keeps
// parsing).
const AX_INTERACTIVE_ROLES = new Set([
  'button', 'link', 'checkbox', 'radio', 'tab', 'menuitem', 'menuitemcheckbox',
  'menuitemradio', 'option', 'switch', 'textbox', 'searchbox', 'combobox',
  'listbox', 'slider', 'spinbutton', 'treeitem', 'gridcell',
]);
const AX_CLICKABLE_ROLES = new Set([
  'button', 'link', 'checkbox', 'radio', 'tab', 'menuitem', 'menuitemcheckbox',
  'menuitemradio', 'option', 'switch', 'treeitem', 'gridcell',
]);
const SNAPSHOT_SCRIPT = `(() => {
  const ATTR = '${ELEMENT_ID_ATTR}';
  document.querySelectorAll('[' + ATTR + ']').forEach((el) => el.removeAttribute(ATTR));
  const SELECTOR = [
    'a[href]', 'button', 'input', 'select', 'textarea', 'summary',
    '[role="button"]', '[role="link"]', '[role="textbox"]',
    '[role="checkbox"]', '[role="radio"]', '[role="tab"]',
    '[contenteditable=""]', '[contenteditable="true"]',
  ].join(',');
  const out = [];
  let n = 0;
  let truncated = false;
  let notShown = 0;
  for (const el of document.querySelectorAll(SELECTOR)) {
    const rect = el.getBoundingClientRect();
    const style = window.getComputedStyle(el);
    if (style.display === 'none' || style.visibility === 'hidden') continue;
    if (rect.width === 0 && rect.height === 0) continue;
    n += 1;
    if (n > ${MAX_SNAPSHOT_ELEMENTS}) { truncated = true; notShown += 1; continue; }
    const id = 'e' + n;
    el.setAttribute(ATTR, id);
    const item = {
      id,
      kind: el.tagName.toLowerCase(),
      x: Math.round(rect.x + rect.width / 2),
      y: Math.round(rect.y + rect.height / 2),
    };
    const type = el.getAttribute('type');
    if (type) item.type = type;
    const text = (el.innerText || el.textContent || '').trim().replace(/\\s+/g, ' ').slice(0, 120);
    if (text) item.text = text;
    const label = el.getAttribute('aria-label');
    if (label) item.label = label.slice(0, 120);
    const placeholder = el.getAttribute('placeholder');
    if (placeholder) item.placeholder = placeholder.slice(0, 120);
    if (el.tagName === 'A' && el.href) {
      item.href = el.href.slice(0, 300);
      // href_len (2026-12-01, adopted from pickle-ultra-browser P-52):
      // when the 300-char payload cap cuts a link, keep its true length
      // so a caller can tell "short link" from "cut link".
      if (el.href.length > 300) item.href_len = el.href.length;
    }
    if ((el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') && type !== 'password') {
      if (el.value) item.value = String(el.value).slice(0, 200);
    }
    if (el.tagName === 'SELECT' && el.value) item.value = String(el.value).slice(0, 200);
    if ('checked' in el && (type === 'checkbox' || type === 'radio')) item.checked = Boolean(el.checked);
    if (el.disabled) item.disabled = true;
    out.push(item);
  }
  return { url: location.href, title: document.title, elements: out, truncated, not_shown: notShown };
})()`;

function buildRectScript(ref) {
  const lookup = ref.id
    ? `document.querySelector('[${ELEMENT_ID_ATTR}="' + ${JSON.stringify(ref.id)} + '"]')`
    : `document.querySelector(${JSON.stringify(ref.selector)})`;
  return `(() => {
    const el = ${lookup};
    if (!el) return null;
    el.scrollIntoViewIfNeeded ? el.scrollIntoViewIfNeeded() : el.scrollIntoView({ block: 'center' });
    const rect = el.getBoundingClientRect();
    return { x: Math.round(rect.x + rect.width / 2), y: Math.round(rect.y + rect.height / 2) };
  })()`;
}

function buildFocusScript(ref) {
  const lookup = ref.id
    ? `document.querySelector('[${ELEMENT_ID_ATTR}="' + ${JSON.stringify(ref.id)} + '"]')`
    : `document.querySelector(${JSON.stringify(ref.selector)})`;
  return `(() => { const el = ${lookup}; if (!el) return false; el.focus(); return true; })()`;
}
function buildCheckFactsScript(ref) {
  const lookup = ref.id
    ? `document.querySelector('[${ELEMENT_ID_ATTR}="' + ${JSON.stringify(ref.id)} + '"]')`
    : `document.querySelector(${JSON.stringify(ref.selector)})`;
  return `(() => {
    let el = ${lookup};
    if (!el) return { found: false };
    let viaLabel = false;
    if (el.tagName === 'LABEL') {
      const c = el.control || el.querySelector('input,select,textarea,button');
      if (c) { el = c; viaLabel = true; }
    }
    const tag = el.tagName.toLowerCase();
    const type = (el.getAttribute('type') || '').toLowerCase();
    const role = (el.getAttribute('role') || '').toLowerCase();
    const nativeKind = (tag === 'input' && type === 'checkbox') ? 'checkbox' : (tag === 'input' && type === 'radio') ? 'radio' : '';
    const ariaChecked = el.getAttribute('aria-checked');
    const ARIA_KINDS = { checkbox: 'checkbox', radio: 'radio', switch: 'switch', menuitemcheckbox: 'checkbox', menuitemradio: 'radio', option: 'option', treeitem: 'treeitem' };
    const ariaKind = (!nativeKind && ariaChecked !== null && ARIA_KINDS[role]) ? ARIA_KINDS[role] : '';
    const kind = nativeKind || ariaKind || '';
    const st = window.getComputedStyle(el);
    const rect = el.getBoundingClientRect();
    const hidden = st.display === 'none' || st.visibility === 'hidden' || (rect.width === 0 && rect.height === 0);
    let checked = false, mixed = false;
    if (nativeKind) { checked = !!el.checked; mixed = !!el.indeterminate; }
    else if (ariaKind) { checked = ariaChecked === 'true'; mixed = ariaChecked === 'mixed'; }
    return { found: true, tag, type, role, kind, native: nativeKind ? 1 : 0, aria: ariaKind ? 1 : 0,
      checkable: kind ? 1 : 0, checked, mixed, disabled: !!el.disabled, hidden, viaLabel };
  })()`;
}
function buildLabelControlClickScript(ref) {
  const lookup = ref.id
    ? `document.querySelector('[${ELEMENT_ID_ATTR}="' + ${JSON.stringify(ref.id)} + '"]')`
    : `document.querySelector(${JSON.stringify(ref.selector)})`;
  return `(() => { let el = ${lookup}; if (!el) return false; if (el.tagName === 'LABEL') { const c = el.control || el.querySelector('input,select,textarea,button'); if (c) el = c; } el.click(); return true; })()`;
}

// --- Challenge detect + wait (2026-11-27) ---
// Modeled on ego lite's task.handleChallenge(): DETECT a visible human-
// verification challenge and WAIT briefly for it to resolve by itself
// (Turnstile and Cloudflare managed challenges often auto-pass in a
// healthy session). This NEVER interacts with a challenge — no checkbox
// clicks, no image solving, no third-party solver service. If the wait
// expires unresolved, the caller stops and reports / switches exit (see
// the ultra-captcha-handling skill).
//
// --fp interaction: under run.sh's strict Fetch policy only the target
// host is continued, so challenge hosts (challenges.cloudflare.com,
// hcaptcha.com, www.google.com/recaptcha) are blocked and the widget
// never renders — challenge() finds nothing and the widget's spot on
// the page just looks empty/broken. Detect+wait is a normal/lean-mode
// tool; an empty challenge area under --fp means the widget was
// intercepted, not that no challenge exists.
const CHALLENGE_PROBE_SCRIPT = `(() => {
  const vis = (el) => {
    if (!el) return false;
    const s = window.getComputedStyle(el);
    if (s.display === 'none' || s.visibility === 'hidden') return false;
    const r = el.getBoundingClientRect();
    return r.width > 0 || r.height > 0;
  };
  const frames = Array.from(document.querySelectorAll('iframe'));
  const src = (f) => f.getAttribute('src') || '';
  const tokenOf = (sel) => {
    const el = document.querySelector(sel);
    return !!(el && el.value);
  };
  const out = [];
  // Cloudflare managed challenge / "Just a moment" interstitial. Checked
  // first: it also loads a challenges.cloudflare.com frame, which must
  // not be misread as a plain Turnstile widget.
  const cfInterstitial = !!(window._cf_chl_opt
    || document.querySelector('#challenge-form, #cf-challenge, .cf-browser-verification')
    || /just a moment/i.test(document.title || ''));
  if (cfInterstitial) out.push({ type: 'cloudflare-challenge', token: false });
  // Cloudflare Turnstile widget.
  const tsFrame = frames.find((f) => src(f).indexOf('challenges.cloudflare.com') !== -1);
  const tsBox = document.querySelector('.cf-turnstile');
  if (!cfInterstitial && (tsFrame || tsBox)) {
    out.push({ type: 'turnstile', token: tokenOf('input[name="cf-turnstile-response"], textarea[name="cf-turnstile-response"]') });
  }
  // hCaptcha.
  const hcFrame = frames.find((f) => src(f).indexOf('hcaptcha.com') !== -1);
  const hcBox = document.querySelector('.h-captcha');
  if (hcFrame || hcBox) {
    out.push({ type: 'hcaptcha', token: tokenOf('[name="h-captcha-response"]') });
  }
  // reCAPTCHA v2 (checkbox / challenge iframe).
  const rcFrame = frames.find((f) => src(f).indexOf('google.com/recaptcha') !== -1 || src(f).indexOf('recaptcha.net/recaptcha') !== -1);
  const rcBox = document.querySelector('.g-recaptcha');
  if (rcFrame || rcBox) {
    out.push({ type: 'recaptcha-v2', token: tokenOf('#g-recaptcha-response, [name="g-recaptcha-response"]') });
  } else if (document.querySelector('.grecaptcha-badge')
    || Array.from(document.scripts).some((s) => (s.src || '').indexOf('recaptcha/api.js') !== -1 && (s.src || '').indexOf('render=') !== -1)) {
    // reCAPTCHA v3: score-based, no user-visible challenge and no token
    // field until execute() runs — presence only, pass state unknowable.
    out.push({ type: 'recaptcha-v3', token: false, passive: true });
  }
  // Generic fallback: a visible element that names itself a captcha.
  if (!out.length) {
    const g = Array.from(document.querySelectorAll('[class*="captcha" i], [id*="captcha" i]')).find(vis);
    if (g) out.push({ type: 'generic', token: false });
  }
  return { url: location.href, title: document.title, challenges: out };
})()`;

const SPECIAL_KEYS = {
  Enter: { key: 'Enter', code: 'Enter', vk: 13, text: '\r' },
  Tab: { key: 'Tab', code: 'Tab', vk: 9 },
  Escape: { key: 'Escape', code: 'Escape', vk: 27 },
  Backspace: { key: 'Backspace', code: 'Backspace', vk: 8 },
  Delete: { key: 'Delete', code: 'Delete', vk: 46 },
  ArrowLeft: { key: 'ArrowLeft', code: 'ArrowLeft', vk: 37 },
  ArrowUp: { key: 'ArrowUp', code: 'ArrowUp', vk: 38 },
  ArrowRight: { key: 'ArrowRight', code: 'ArrowRight', vk: 39 },
  ArrowDown: { key: 'ArrowDown', code: 'ArrowDown', vk: 40 },
  Home: { key: 'Home', code: 'Home', vk: 36 },
  End: { key: 'End', code: 'End', vk: 35 },
  PageUp: { key: 'PageUp', code: 'PageUp', vk: 33 },
  PageDown: { key: 'PageDown', code: 'PageDown', vk: 34 },
  ' ': { key: ' ', code: 'Space', vk: 32, text: ' ' },
  Space: { key: ' ', code: 'Space', vk: 32, text: ' ' },
};

function keyDefinition(name) {
  if (SPECIAL_KEYS[name]) return SPECIAL_KEYS[name];
  const fMatch = /^F([1-9]|1[0-2])$/.test(name);
  if (fMatch) {
    const n = Number(name.slice(1));
    return { key: name, code: name, vk: 111 + n };
  }
  if (name.length === 1) {
    const upper = name.toUpperCase();
    const isLetter = upper >= 'A' && upper <= 'Z';
    const isDigit = name >= '0' && name <= '9';
    return {
      key: name,
      code: isLetter ? `Key${upper}` : isDigit ? `Digit${name}` : '',
      vk: upper.charCodeAt(0),
      text: name,
    };
  }
  throw new Error(
    `press: unsupported key "${name}". Use a special key (Enter, Tab, Escape, ` +
      'Backspace, Delete, arrows, Home, End, PageUp, PageDown, Space, F1-F12) or a single character.',
  );
}

// A ref is 'e3' (an id from elements()), a CSS selector string, or
// {id} / {selector}.
function parseRef(ref) {
  if (ref && typeof ref === 'object') {
    if (ref.id) return { id: String(ref.id) };
    if (ref.selector) return { selector: String(ref.selector) };
  }
  if (typeof ref === 'string' && ref) {
    return /^e\d+$/.test(ref) ? { id: ref } : { selector: ref };
  }
  throw new Error('ref must be an element id (e3), a CSS selector, or {id}/{selector}');
}
function refLabel(ref) {
  const r = parseRef(ref);
  return r.id ? 'element ' + r.id : 'selector ' + JSON.stringify(r.selector);
}

// ---------------------------------------------------------------- Page shim
class UBPage {
  constructor(space, targetId, sessionId, label) {
    this.space = space; this.targetId = targetId; this.sessionId = sessionId; this.label = label;
    this._snapBaselines = new Map();  // scopeKey -> Map(key -> rendered line); '' is the unscoped baseline
    this._sigCursor = 0;    // drainEvents() cursor into browserSignals
    this._dlCursor = 0;     // drainEvents() cursor into downloadLog
  }
  async cdp(method, params = {}) {
    // Register this session with the calling run (see runScript's
    // orphan termination): if the run's client goes away mid-flight,
    // the daemon terminates the run's page executions instead of
    // leaving them driving the page as zombies. Once orphaned, every
    // further call from that run throws, so daemon-side polling loops
    // (repeated evaluate() calls) stop at their next call instead of
    // piling onto the page behind the caller's back.
    const ctx = runCtx.getStore();
    if (ctx) {
      if (ctx.orphaned) throw new Error('client disconnected — run orphaned, page call refused');
      ctx.sessions.add(this.sessionId);
    }
    return cdpSend(method, params, this.sessionId);
  }
  // armFetch(policy, fallback): policy({url, method, resourceType, requestId})
  // runs daemon-side per Fetch.requestPaused and must return 'continue' or
  // 'fail'. Because scripts execute in this process, the policy may be a
  // closure over script variables (counters, timestamps).
  armFetch(policy, fallback = 'fail') {
    const s = sessions.get(this.sessionId);
    if (s) s.fetchPolicy = { policy, fallback };
  }
  disarmFetch() {
    const s = sessions.get(this.sessionId);
    if (s) s.fetchPolicy = null;
  }
  async events() {
    const s = sessions.get(this.sessionId);
    if (!s) return [];
    const out = s.events; s.events = [];
    return out;
  }
  async evaluate(fnOrExpr, arg) {
    let expression;
    if (typeof fnOrExpr === 'function') {
      expression = `(${fnOrExpr.toString()})(${arg === undefined ? '' : JSON.stringify(arg)})`;
    } else { expression = String(fnOrExpr); }
    const r = await this.cdp('Runtime.evaluate', {
      expression, awaitPromise: true, returnByValue: true,
    });
    if (r.exceptionDetails) {
      const msg = (r.exceptionDetails.exception && (r.exceptionDetails.exception.description || r.exceptionDetails.exception.value)) || r.exceptionDetails.text || 'page evaluation failed';
      const text = String(msg).slice(0, 500);
      // Invalid-selector naming (2026-12-01, adopted from pickle-ultra-
      // browser 17차 sel-name): a malformed CSS selector is the caller's
      // bug, not a network or page failure — name it so callers can
      // answer F-SELECTOR instead of F-NET.
      if (/not a valid selector/i.test(text)) throw new Error('invalid_selector: ' + text);
      throw new Error(text);
    }
    return r.result ? r.result.value : undefined;
  }
  async goto(url) {
    const s = sessions.get(this.sessionId);
    let t, waiter;
    const loaded = new Promise(res => {
      t = setTimeout(() => res('timeout'), 15000);
      waiter = () => { clearTimeout(t); res('loaded'); };
      s.loadWaiters.push(waiter);
    });
    const r = await this.cdp('Page.navigate', { url });
    // Page.navigate answers errorText when the navigation itself failed
    // (DNS, refused, proxy tunnel, unsafe port, aborted download ...).
    // Chrome then shows its own error page, whose text used to come back
    // as the page body with status=ok (2026-12 fix). Throw a named error
    // instead, like Playwright's page.goto, so callers can tell.
    if (r && r.errorText) {
      clearTimeout(t);
      const i = s.loadWaiters.indexOf(waiter);
      if (i >= 0) s.loadWaiters.splice(i, 1);
      throw new Error('net_error: ' + r.errorText + ' for ' + url);
    }
    const how = await loaded;
    if (how === 'timeout') throw new Error('goto: load timeout (15s) for ' + url);
  }
  // --- Snapshot core (2026-11-27: structured entries, for diff) ---
  // _axEntries() flattens the AX tree into entries {depth, role, name,
  // backendId, key, states[]}. The walk mirrors the historical text walk
  // exactly (ignored nodes emit no line and add no depth; InlineTextBox
  // dropped — per-character fragments of a parent StaticText that bloat
  // the snapshot ~10x and leak into snaptrim's text mode). key is the
  // backendDOMNodeId when present, else the child-index path — stable
  // enough across two snapshots of the same page for diffing. states[]
  // carries the a11y state annotations (2026-11-27, Aside transplant
  // step 5): iframe / focused / disabled / checked / selected /
  // expanded / collapsed / clickable (clickable role or AX focusable).
  async _axEntries() {
    const { nodes } = await this.cdp('Accessibility.getFullAXTree', {});
    const byId = new Map(nodes.map(n => [n.nodeId, n]));
    const entries = [];
    const prop = (node, name) => {
      for (const p of node.properties || []) if (p.name === name) return p.value ? p.value.value : undefined;
      return undefined;
    };
    const walk = (node, depth, path) => {
      if (!node) return;
      const role = (node.role && node.role.value) || 'generic';
      if (role === 'InlineTextBox') return;
      const name = node.name ? node.name.value : '';
      let d = depth;
      if (!node.ignored || depth === 0) {
        const states = [];
        if (role === 'Iframe') states.push('iframe');
        if (prop(node, 'focused') === true) states.push('focused');
        if (prop(node, 'disabled') === true) states.push('disabled');
        const checked = prop(node, 'checked');
        // AX 'checked' is a tristate value: boolean true or the
        // strings 'true'/'false'/'mixed' depending on the node.
        if (checked === true || checked === 'true') states.push('checked');
        else if (checked === 'mixed') states.push('checked=mixed');
        if (prop(node, 'selected') === true) states.push('selected');
        const expanded = prop(node, 'expanded');
        if (expanded === true) states.push('expanded');
        else if (expanded === false) states.push('collapsed');
        if (AX_CLICKABLE_ROLES.has(role) || prop(node, 'focusable') === true) states.push('clickable');
        entries.push({
          depth, role, name,
          backendId: node.backendDOMNodeId || null,
          key: node.backendDOMNodeId ? 'b' + node.backendDOMNodeId : 'p' + path,
          states,
        });
        d = depth + 1;
      }
      (node.childIds || []).forEach((cid, i) => walk(byId.get(cid), d, path + '/' + i));
    };
    nodes.filter(n => !n.parentId).forEach((n, i) => walk(n, 0, String(i)));
    return entries;
  }
  _renderSnapLine(e) {
    const esc = s => String(s).replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/\n/g, '\\n');
    let line = '  '.repeat(e.depth) + e.role;
    if (e.name) line += ' "' + esc(e.name) + '"';
    // State tokens ride INSIDE the single bracket group (with ref=) so
    // snaptrim's line grammar keeps matching — see the AX_* comment.
    const bracket = [];
    if (e.backendId) bracket.push('ref=' + e.backendId);
    bracket.push(...e.states);
    if (bracket.length) line += ' [' + bracket.join(' ') + ']';
    return line;
  }
  // _subtreeEntries(entries, backendId): the entry for backendId plus
  // its descendants (following entries of greater depth), with depths
  // rebased so the scope root renders at depth 0. Entry keys are NOT
  // rebased — they stay comparable with the full tree's keys.
  _subtreeEntries(entries, backendId) {
    const i = entries.findIndex(e => e.backendId === backendId);
    if (i < 0) return [];
    const base = entries[i].depth;
    const out = [entries[i]];
    for (let j = i + 1; j < entries.length; j++) {
      if (entries[j].depth <= base) break;
      out.push(entries[j]);
    }
    return out.map(e => ({ ...e, depth: e.depth - base }));
  }
  // _scopeBackendId(opts): resolve a scope target to a backendDOMNodeId.
  // ref may be a backendDOMNodeId (number — the [ref=N] printed in
  // snapshot lines), an 'e3' id from elements(), or a CSS selector
  // string; opts.selector is always CSS. The element is tagged with a
  // throwaway attribute and resolved through the DOM domain (the AX
  // tree itself cannot be searched by selector), then untagged.
  async _scopeBackendId(opts) {
    if (typeof opts.ref === 'number') return opts.ref;
    let selector = opts.selector || null;
    if (!selector && typeof opts.ref === 'string' && opts.ref) {
      selector = /^e\d+$/.test(opts.ref)
        ? '[' + ELEMENT_ID_ATTR + '="' + opts.ref + '"]'
        : opts.ref;
    }
    if (!selector) return null;
    const tagged = await this.evaluate((sel) => {
      const el = document.querySelector(sel);
      if (!el) return false;
      el.setAttribute('data-muse-scope', '1');
      return true;
    }, selector);
    if (!tagged) return null;
    try {
      const doc = await this.cdp('DOM.getDocument', { depth: 1 });
      const q = await this.cdp('DOM.querySelector', { nodeId: doc.root.nodeId, selector: '[data-muse-scope="1"]' });
      if (!q.nodeId) return null;
      const desc = await this.cdp('DOM.describeNode', { nodeId: q.nodeId });
      return desc.node.backendNodeId;
    } finally {
      await this.evaluate(() => {
        const el = document.querySelector('[data-muse-scope="1"]');
        if (el) el.removeAttribute('data-muse-scope');
      }).catch(() => {});
    }
  }
  // snapshot(opts) -> text tree. No opts = the historical full tree;
  // existing callers (run.sh passes {scope:'full_page'}) are unaffected —
  // unknown opts are ignored. Options (2026-11-27, Aside transplant):
  //   diff: true — return only what changed vs this page's previous
  //   snapshot (cskwork's {tree, diff} pattern): a header line
  //   'snapshot-diff: +A -R ~C' then '+ '/'- '/'~ '-prefixed lines.
  //   First diff call (no baseline) returns the full tree with a
  //   no-baseline note. (①)
  //   ref / selector — scope to that element's subtree only; the
  //   scope root renders at depth 0. (③)
  //   interactiveOnly: true — keep only interactive-role lines
  //   (indentation preserved). (③)
  // Lines carry a11y state tokens (iframe/focused/disabled/checked/
  // selected/expanded/collapsed/clickable) inside the [..] bracket,
  // after ref= when present. (⑤)
  // Baseline rule (③ design decision): baselines are kept PER SCOPE —
  // the unscoped baseline (key '') plus one per resolved scope target
  // (+interactiveOnly). Scoped/filtered calls only ever read and
  // refresh their own scope's baseline, so scoping can never pollute
  // the full-page diff baseline (and vice versa). Every snapshot call
  // refreshes the baseline of the scope it ran in.
  async snapshot(opts = {}) {
    if (!opts || typeof opts !== 'object') opts = {};
    let entries = await this._axEntries();
    let scopeKey = '';
    const notes = [];
    if (opts.ref !== undefined || opts.selector) {
      const backendId = await this._scopeBackendId(opts);
      if (backendId == null) {
        throw new Error('snapshot: scope target not found (' + (opts.selector ? 'selector ' + JSON.stringify(opts.selector) : 'ref ' + JSON.stringify(opts.ref)) + ')');
      }
      entries = this._subtreeEntries(entries, backendId);
      scopeKey = 'b' + backendId;
      notes.push('scope: subtree of [ref=' + backendId + '] (' + entries.length + ' entries, depths rebased)');
    }
    if (opts.interactiveOnly) {
      entries = entries.filter(e => AX_INTERACTIVE_ROLES.has(e.role));
      scopeKey += '|io';
      notes.push('scope: interactive-only (' + entries.length + ' entries)');
    }
    const header = [];
    try {
      const href = await this.evaluate(() => location.href);
      const title = await this.evaluate(() => document.title);
      header.push('title: ' + title, 'url: ' + href);
    } catch {}
    header.push(...notes);
    const rendered = entries.map(e => this._renderSnapLine(e));
    if (opts.diff) return this._diffSnapshot(entries, rendered, header, scopeKey);
    this._snapBaselines.set(scopeKey, new Map(entries.map((e, i) => [e.key, rendered[i]])));
    return header.concat(rendered).join('\n');
  }
  _diffSnapshot(entries, rendered, header, scopeKey = '') {
    const cur = new Map(entries.map((e, i) => [e.key, rendered[i]]));
    const prev = this._snapBaselines.get(scopeKey) || null;
    this._snapBaselines.set(scopeKey, cur);
    if (!prev) {
      return header.concat(['snapshot-diff: no baseline yet — full tree below'], rendered).join('\n');
    }
    const out = [];
    let added = 0, removed = 0, changed = 0;
    entries.forEach((e, i) => {
      const line = rendered[i];
      if (!prev.has(e.key)) { out.push('+ ' + line); added++; }
      else if (prev.get(e.key) !== line) { out.push('~ ' + line); changed++; }
    });
    for (const [k, line] of prev) {
      if (!cur.has(k)) { out.push('- ' + line); removed++; }
    }
    const MAXD = 200;
    const shown = out.slice(0, MAXD);
    if (out.length > MAXD) shown.push('... diff truncated (' + (out.length - MAXD) + ' more lines)');
    return header.concat(
      ['snapshot-diff: +' + added + ' -' + removed + ' ~' + changed],
      shown.length ? shown : ['(no changes)'],
    ).join('\n');
  }
  // --- Input primitives (transplanted from muse-desktop chromeControl) ---
  // elements(): interactive-element snapshot with e-ids + center coords.
  // Password inputs report type only, never a value.
  async elements() {
    const v = await this.evaluate(SNAPSHOT_SCRIPT);
    if (!v || !Array.isArray(v.elements)) throw new Error('elements: page did not return a snapshot');
    return v;
  }
  async rectOf(ref) {
    const r = parseRef(ref);
    const rect = await this.evaluate(buildRectScript(r));
    if (!rect || typeof rect.x !== 'number' || typeof rect.y !== 'number') {
      throw new Error('element_not_found: ' + refLabel(ref) + ' is not on the page anymore - take a fresh elements()');
    }
    return rect;
  }
  async click(ref) {
    const rect = await this.rectOf(ref);
    await this.cdp('Input.dispatchMouseEvent', { type: 'mousePressed', x: rect.x, y: rect.y, button: 'left', clickCount: 1 });
    await this.cdp('Input.dispatchMouseEvent', { type: 'mouseReleased', x: rect.x, y: rect.y, button: 'left', clickCount: 1 });
    return { clicked: refLabel(ref), x: rect.x, y: rect.y };
  }
  async focus(ref) {
    const r = parseRef(ref);
    const ok = await this.evaluate(buildFocusScript(r));
    if (!ok) throw new Error('element_not_found: ' + refLabel(ref) + ' is not on the page anymore - take a fresh elements()');
    return { focused: refLabel(ref) };
  }
  async dispatchKey(def, modifiers, type) {
    const ev = {
      type, key: def.key, code: def.code,
      windowsVirtualKeyCode: def.vk, nativeVirtualKeyCode: def.vk,
      modifiers: modifiers || 0,
    };
    if (type === 'keyDown' && def.text && !((modifiers || 0) & 2) && !((modifiers || 0) & 4)) ev.text = def.text;
    await this.cdp('Input.dispatchKeyEvent', ev);
  }
  async press(key, modifiers = 0) {
    const def = keyDefinition(key);
    await this.dispatchKey(def, modifiers, 'keyDown');
    await this.dispatchKey(def, modifiers, 'keyUp');
    return { pressed: key };
  }
  // Password-field guard (2026-11-28, adopted from pickle-ultra-browser
  // PUB-202): the general script surface never types into a password field.
  // The one sanctioned password path is vault-login.mjs, which reads
  // agent-vault itself and types via raw Input.insertText under an origin
  // gate. FAIL-CLOSED: only an explicit `false` from the check ("the
  // focused element is definitely not a password field") allows typing —
  // if the check itself fails (navigation in flight, detached frame,
  // unexpected result), typing is refused instead of allowed. The check
  // reads the element's `type` *property* and autocomplete, so no
  // attribute spelling can hide the field. The text is never echoed in
  // the error.
  async assertNotPasswordField() {
    let pw = true;
    try {
      const res = await this.evaluate(() => {
        const el = document.activeElement;
        if (!el) return false;
        const t = String(el.type || '').toLowerCase();
        const ac = String((el.getAttribute && el.getAttribute('autocomplete')) || '').toLowerCase();
        return t === 'password' || ac === 'current-password' || ac === 'new-password';
      });
      pw = res !== false;
    } catch { pw = true; }
    if (pw) {
      throw new Error('password_field_refused: scripts never fill a password field — ' +
        'use vault-login.mjs (agent-vault backed, origin-gated) for logins, ' +
        'or hand off per chain rules (code F-AUTH)');
    }
  }
  // Editable guard (2026-12-01, adopted from pickle-ultra-browser
  // P-51): type()/typeText() used to report success against fields that
  // cannot take text at all — a disabled or read-only input, a checkbox,
  // a <select>, a plain container. insertText into such a target goes
  // nowhere and the caller read "typed" as fact. The check reads the
  // FOCUSED element's live properties (same posture as the password
  // guard: properties, not attribute spellings) and refuses BEFORE any
  // text is inserted, with the reason named. FAIL-CLOSED like the
  // password guard: when the check itself cannot run, typing is refused
  // — a mid-navigation page has no meaningful typing target anyway.
  async assertEditableField() {
    let f = null;
    try {
      f = await this.evaluate(() => {
        const el = document.activeElement;
        if (!el || el === document.body || el === document.documentElement) return { tag: 'none' };
        return {
          tag: el.tagName.toLowerCase(),
          type: String(el.type || '').toLowerCase(),
          disabled: !!el.disabled,
          readOnly: !!el.readOnly,
          contentEditable: !!el.isContentEditable,
        };
      });
    } catch { f = null; }
    const refuse = (why) => {
      throw new Error('not_editable: ' + why + ' — the focused element cannot take text; ' +
        'focus an editable field first (code F-SELECTOR)');
    };
    if (!f) refuse('check_failed');
    if (f.tag === 'none') refuse('no_editable_focus');
    if (f.disabled) refuse('disabled ' + f.tag);
    if (f.readOnly) refuse('readonly ' + f.tag);
    if (f.contentEditable) return;
    if (f.tag === 'textarea') return;
    if (f.tag === 'input') {
      const TEXT_TYPES = ['', 'text', 'search', 'url', 'tel', 'email', 'number',
        'date', 'datetime-local', 'month', 'week', 'time'];
      if (TEXT_TYPES.includes(f.type)) return;
      refuse('input type=' + (f.type || 'unknown'));
    }
    refuse(f.tag);
  }
  // type(ref, text, {clear:true}) focuses ref, optionally clears it
  // (Ctrl+A + Backspace, as in chromeControl), then inserts text as real
  // input via Input.insertText.
  async type(ref, text, opts = {}) {
    await this.focus(ref);
    await this.assertNotPasswordField();
    await this.assertEditableField();
    if (opts && opts.clear) {
      await this.dispatchKey({ key: 'a', code: 'KeyA', vk: 65 }, 2, 'keyDown');
      await this.dispatchKey({ key: 'a', code: 'KeyA', vk: 65 }, 2, 'keyUp');
      await this.dispatchKey(SPECIAL_KEYS.Backspace, 0, 'keyDown');
      await this.dispatchKey(SPECIAL_KEYS.Backspace, 0, 'keyUp');
    }
    await this.cdp('Input.insertText', { text: String(text) });
    const out = { typed: refLabel(ref), chars: String(text).length };
    // Value-length readback (2026-11-30, adopted from pickle-ultra-
    // browser P-48): lengths only, never the value — enough to tell
    // "the page holds everything we sent" from "the page cut it"
    // (maxlength, masks, normalization). The field is the focused one;
    // a failed readback omits the fields instead of guessing.
    try {
      const vl = await this.evaluate(() => {
        const el = document.activeElement;
        if (!el || !('value' in el)) return -1;
        return String(el.value).length;
      });
      if (typeof vl === 'number' && vl >= 0) {
        out.value_len = vl;
        if (vl < out.chars) out.value_short = 1;
      }
    } catch {}
    return out;
  }
  async typeText(text) {
    await this.assertNotPasswordField();
    await this.assertEditableField();
    await this.cdp('Input.insertText', { text: String(text) });
    return { chars: String(text).length };
  }
  // --- check(): set a checkbox/radio/switch to a wanted state --------
  // (2026-11-30, adopted from pickle-ultra-browser P-40; the rules are
  // Playwright check/uncheck semantics, re-implemented.) click() alone
  // is a blind toggle: a caller who cannot swear to the current state
  // (retry, re-render, a form someone else touched) flips the wrong
  // box. check() reads first, clicks at most once, then re-reads until
  // the state settles or the wait window closes — re-running it
  // converges instead of toggling. Refusals happen BEFORE any click:
  // element_not_found / not_checkable / check_disabled / check_hidden /
  // radio_cannot_uncheck (a radio is unset by choosing its sibling;
  // clicking it is not free, so we refuse instead of clicking and
  // reporting "not changed"). A mixed (indeterminate) state goes to on
  // with one click; wanting off from mixed clicks nothing and reports
  // not_changed with was=mixed.
  async docState() {
    const r = await this.cdp('Page.getFrameTree');
    const f = (r && r.frameTree && r.frameTree.frame) || {};
    return { url: f.url || '', loaderId: f.loaderId || '', unreachableUrl: f.unreachableUrl || '' };
  }
  // HTTP status of the page's CURRENT main-frame document (P-61), or
  // 0 when unknown (no Document response recorded for the main frame:
  // about:blank, a failed navigation, a data: URL). The frameId is
  // resolved against the live frame tree at call time, so a subframe's
  // document never stands in for the main frame's.
  async httpStatus() {
    const s = sessions.get(this.sessionId);
    if (!s || !s.docStatus || s.docStatus.size === 0) return 0;
    let mainId = '';
    try {
      const r = await this.cdp('Page.getFrameTree');
      mainId = (r && r.frameTree && r.frameTree.frame && r.frameTree.frame.id) || '';
    } catch { return 0; }
    const rec = mainId ? s.docStatus.get(mainId) : null;
    return rec ? rec.status : 0;
  }
  async checkFacts(ref) {
    const r = parseRef(ref);
    return this.evaluate(buildCheckFactsScript(r));
  }
  async check(ref, opts = {}) {
    const want = (opts && opts.want === 'off') ? 'off' : 'on';
    const waitMs = Math.max(0, Number((opts && opts.waitMs) || 400));
    const before = await this.docState().catch(() => null);
    const base = { want, clicks: 0, changed: 0 };
    let f0;
    try {
      f0 = await this.checkFacts(ref);
    } catch (e) {
      // A malformed selector is a caller bug with its own name
      // (2026-12-01, sel-name): refuse it as invalid_selector so
      // check.sh answers F-SELECTOR, not a generic failure.
      if (e && String(e.message || e).startsWith('invalid_selector:')) {
        return { ...base, ok: false, refuse: 'invalid_selector', check: 'gone', was: 'gone', kind: '', native: 0, aria: 0, mixed: 0 };
      }
      throw e;
    }
    if (!f0 || !f0.found) return { ...base, ok: false, refuse: 'element_not_found', check: 'gone', was: 'gone', kind: '', native: 0, aria: 0, mixed: 0 };
    const facts = { kind: f0.kind || '', native: f0.native, aria: f0.aria };
    const was = f0.mixed ? 'mixed' : (f0.checked ? 'on' : 'off');
    if (!f0.checkable) return { ...base, ...facts, ok: false, refuse: 'not_checkable', check: was, was, mixed: f0.mixed ? 1 : 0 };
    if (f0.disabled) return { ...base, ...facts, ok: false, refuse: 'check_disabled', check: was, was, mixed: f0.mixed ? 1 : 0 };
    if (f0.hidden) return { ...base, ...facts, ok: false, refuse: 'check_hidden', check: was, was, mixed: f0.mixed ? 1 : 0 };
    if (want === 'off' && f0.kind === 'radio') return { ...base, ...facts, ok: false, refuse: 'radio_cannot_uncheck', check: was, was, mixed: f0.mixed ? 1 : 0 };
    if (was === want) return { ...base, ...facts, ok: true, check: was, was, mixed: f0.mixed ? 1 : 0 };
    if (was === 'mixed' && want === 'off') return { ...base, ...facts, ok: false, refuse: 'not_changed', check: was, was, mixed: 1 };
    if (f0.viaLabel) {
      await this.evaluate(buildLabelControlClickScript(parseRef(ref)));
    } else {
      await this.click(ref);
    }
    base.clicks = 1;
    let verdict = null;
    const deadline = Date.now() + waitMs;
    for (;;) {
      const last = await this.checkFacts(ref).catch(() => null);
      if (!last || !last.found) { verdict = { ...base, ...facts, ok: false, refuse: 'verify_gone', check: 'gone', was, mixed: f0.mixed ? 1 : 0 }; break; }
      const now = last.mixed ? 'mixed' : (last.checked ? 'on' : 'off');
      if (now === want) { verdict = { ...base, ...facts, ok: true, check: now, was, changed: 1, mixed: last.mixed ? 1 : 0 }; break; }
      if (Date.now() >= deadline) { verdict = { ...base, ...facts, ok: false, refuse: 'not_changed', check: now, was, mixed: last.mixed ? 1 : 0 }; break; }
      await new Promise(r2 => setTimeout(r2, 50));
    }
    // nav=1 only when the document itself was replaced (loaderId
    // changed) — a same-document pushState is not a navigation.
    const after = await this.docState().catch(() => null);
    if (before && after && before.loaderId && after.loaderId && before.loaderId !== after.loaderId) verdict.nav = 1;
    return verdict;
  }
  // challenge(opts): detect a human-verification challenge on the page
  // and, when one is present, wait for it to resolve on its own.
  //   opts: { timeoutMs = 30000, pollMs = 500, appearMs = 3000, wait = true }
  //   -> { detected, type, passed, waitedMs, url }
  // type: 'turnstile' | 'hcaptcha' | 'recaptcha-v2' | 'recaptcha-v3'
  //       | 'cloudflare-challenge' | 'generic' | null
  // passed: true  — a response token appeared, the widget disappeared,
  //                 or (interstitial) the page navigated past the check
  //         false — still unresolved when the wait ended / none found
  //         null  — recaptcha-v3 (score-based; pass state not observable)
  // waitedMs covers the appearance grace + resolve wait; the whole call
  // is bounded by ~timeoutMs. Detection + waiting ONLY: this method
  // never clicks, types into, or solves a challenge (see the probe
  // script's comment block for the --fp caveat).
  async challenge(opts = {}) {
    const timeoutMs = Math.max(0, Number(opts.timeoutMs ?? 30000));
    const pollMs = Math.min(2000, Math.max(100, Number(opts.pollMs ?? 500)));
    const appearMs = Math.max(0, Number(opts.appearMs ?? 3000));
    const wait = opts.wait !== false;
    const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
    const probe = async () => {
      try { return await this.evaluate(CHALLENGE_PROBE_SCRIPT); }
      catch { return null; } // navigation in flight — "unknown", keep polling
    };
    const started = Date.now();
    // Appearance grace: widgets inject a beat after load, so when the
    // first probes find nothing, keep looking for up to appearMs before
    // reporting "no challenge".
    let first = await probe();
    while (wait && (!first || !first.challenges || !first.challenges.length) && Date.now() - started < appearMs) {
      await sleep(pollMs);
      first = await probe();
    }
    if (!first || !first.challenges || !first.challenges.length) {
      return { detected: false, type: null, passed: false, waitedMs: Date.now() - started, url: first ? first.url : null };
    }
    const type = first.challenges[0].type;
    const startUrl = first.url;
    if (first.challenges[0].passive) {
      return { detected: true, type, passed: null, waitedMs: Date.now() - started, url: startUrl };
    }
    const resolved = (p) => {
      if (!p) return false;
      if (type === 'cloudflare-challenge' && p.url !== startUrl) return true;
      if (!p.challenges || !p.challenges.length) return true;
      const still = p.challenges.find((c) => c.type === type);
      if (!still) return true;
      return !!still.token;
    };
    if (resolved(first) || !wait) {
      return { detected: true, type, passed: resolved(first), waitedMs: Date.now() - started, url: startUrl };
    }
    for (;;) {
      const elapsed = Date.now() - started;
      if (elapsed >= timeoutMs) {
        const last = await probe();
        return { detected: true, type, passed: resolved(last), waitedMs: elapsed, url: last ? last.url : startUrl };
      }
      await sleep(pollMs);
      const p = await probe();
      if (p && resolved(p)) {
        return { detected: true, type, passed: true, waitedMs: Date.now() - started, url: p.url };
      }
    }
  }
  // --- Async event signals (2026-11-27, Aside transplant ②) ---
  // drainEvents(): curated async signals since THIS page's last drain,
  // merged in time order:
  //   {kind:'popup', targetId, url, via:'target'}        — a page opened
  //     a popup tab (browser-level Target.targetCreated, openerId set)
  //   {kind:'tab_closed', targetId, via:'target'}        — a popup tab
  //     or one of our own pages was destroyed
  //   {kind:'dialog', dialogType, message}               — a JS dialog
  //     opened on this page (it blocks until handled via Page.* CDP)
  //   {kind:'download_started'|'download_completed'|'download_canceled',
  //     guid, url, filename, state, received, total}     — download
  //     lifecycle; browser-level entries (no session) are reported to
  //     every page, session entries only to their owning page
  // The raw CDP stream stays available via events(); this is the
  // semantic layer on top (Aside's harness reports popup/download/
  // tab-close to the agent instead of making it poll for them).
  async drainEvents() {
    const out = [];
    const s = sessions.get(this.sessionId);
    if (s && s.signals) out.push(...s.signals.splice(0));
    for (let i = this._sigCursor; i < browserSignals.length; i++) {
      const sig = browserSignals[i];
      out.push({ t: sig.t, kind: sig.kind, targetId: sig.targetId, url: sig.url, via: 'target' });
    }
    this._sigCursor = browserSignals.length;
    for (let i = this._dlCursor; i < downloadLog.length; i++) {
      const d = downloadLog[i];
      if (!d.sessionId || d.sessionId === this.sessionId) {
        out.push({ t: d.t, kind: d.kind, guid: d.guid, url: d.url, filename: d.filename, state: d.state, received: d.received, total: d.total });
      }
    }
    this._dlCursor = downloadLog.length;
    out.sort((a, b) => (a.t || 0) - (b.t || 0));
    return out;
  }
  // waitForEvent(kind, {timeoutMs=15000}) -> the first drained signal
  // of that kind, or null on timeout. NOTE: it drains — signals of
  // other kinds seen while waiting are consumed. Use drainEvents()
  // when you need the whole stream.
  async waitForEvent(kind, opts = {}) {
    const timeoutMs = Math.max(0, Number(opts.timeoutMs ?? 15000));
    const started = Date.now();
    for (;;) {
      const evs = await this.drainEvents();
      const hit = evs.find(e => e.kind === kind);
      if (hit) return hit;
      if (Date.now() - started >= timeoutMs) return null;
      await new Promise(r => setTimeout(r, 200));
    }
  }
  // --- Downloads (2026-11-27, Aside transplant ②) ---
  // Download behavior is armed once per daemon (allow + the state
  // downloads dir) from newPage, so a click that starts a download is
  // recorded even if waitForDownload() is only called afterwards.
  async _ensureDownloadBehavior() {
    if (dlBehaviorSet) return;
    dlBehaviorSet = true; // optimistic: blocks re-entry while the CDP call is in flight
    try {
      mkdirSync(DL_DIR, { recursive: true });
      await cdpSend('Browser.setDownloadBehavior', { behavior: 'allow', downloadPath: DL_DIR, eventsEnabled: true });
    } catch (e) { dlBehaviorSet = false; throw e; }
  }
  // downloads(): every download this daemon has seen, oldest first.
  downloads() {
    return [...downloads.values()].map(d => ({
      guid: d.guid, url: d.url, filename: d.filename, state: d.state,
      received: d.received, total: d.total, startedAt: d.startedAt,
    }));
  }
  // waitForDownload({timeoutMs=30000, filename?, url?}):
  //   completed -> {completed:true, path, bytes, filename, url, guid, state}
  //     (path = file under the state downloads dir; bytes = on-disk size)
  //   canceled  -> {completed:false, state:'canceled', filename, url, guid}
  //   timeout   -> {completed:false, state:'timeout', pending:[...]}
  // A report object instead of an exception, so the caller decides
  // what to do next. Downloads that began up to 5s before the call
  // count (the usual click-then-wait pattern).
  async waitForDownload(opts = {}) {
    await this._ensureDownloadBehavior();
    const timeoutMs = Math.max(0, Number(opts.timeoutMs ?? 30000));
    const started = Date.now();
    const match = (d) => (!opts.filename || d.filename === opts.filename)
      && (!opts.url || d.url === opts.url)
      && d.startedAt >= started - 5000;
    for (;;) {
      for (const d of downloads.values()) {
        if (!match(d)) continue;
        if (d.state === 'completed') {
          const path = resolveDownloadPath(d.filename);
          let bytes = d.received || 0;
          if (path) { try { bytes = statSync(path).size; } catch {} }
          return { completed: true, guid: d.guid, url: d.url, filename: d.filename, path, bytes, state: d.state };
        }
        if (d.state === 'canceled') {
          return { completed: false, guid: d.guid, url: d.url, filename: d.filename, state: 'canceled' };
        }
      }
      if (Date.now() - started >= timeoutMs) {
        const pending = [...downloads.values()].filter(match)
          .map(d => ({ guid: d.guid, filename: d.filename, state: d.state, received: d.received, total: d.total }));
        return { completed: false, state: 'timeout', pending };
      }
      await new Promise(r => setTimeout(r, 250));
    }
  }
  // --- Session fetch + bounded API fallback (2026-11-27, Aside ⑤) ---
  // fetchInPage(pathOrUrl, opts): fetch from INSIDE the page, so the
  // request carries the page's session (cookies) — the route for
  // recovering files/data that L0 fetch.sh (no browser cookies) cannot
  // reach (cskwork's cookie-carrying fetch). SAME-ORIGIN ONLY: the URL
  // resolves against the page URL and cross-origin targets are refused
  // before any request is made.
  // opts: { method='GET', headers, save, name, json }
  // Text/JSON returns inline (100k cap, truncated flag); binary or
  // save:true is written under the state downloads dir -> {savedTo,bytes}.
  async fetchInPage(pathOrUrl, opts = {}) {
    const method = String(opts.method || 'GET').toUpperCase();
    const r = await this.evaluate(async (a) => {
      const u = new URL(a.url, location.href);
      if (u.origin !== location.origin) {
        throw new Error('fetchInPage: cross-origin refused (' + u.origin + ' !== ' + location.origin + ') — same-origin only');
      }
      const resp = await fetch(u.href, { method: a.method, credentials: 'same-origin', headers: a.headers || {} });
      const ct = resp.headers.get('content-type') || '';
      const textual = /text|json|xml|html|javascript/.test(ct);
      if (!a.save && textual) {
        return { status: resp.status, url: resp.url, contentType: ct, text: await resp.text() };
      }
      const buf = await resp.arrayBuffer();
      const bytes = new Uint8Array(buf);
      let bin = '';
      const CH = 0x8000;
      for (let i = 0; i < bytes.length; i += CH) bin += String.fromCharCode.apply(null, bytes.subarray(i, i + CH));
      return { status: resp.status, url: resp.url, contentType: ct, base64: btoa(bin) };
    }, { url: String(pathOrUrl), method, headers: opts.headers || {}, save: !!opts.save });
    if (!r) throw new Error('fetchInPage: page did not return a result');
    const out = { status: r.status, url: r.url, contentType: r.contentType };
    if (r.base64 !== undefined) {
      const buf = Buffer.from(r.base64, 'base64');
      mkdirSync(DL_DIR, { recursive: true });
      let name = opts.name || '';
      if (!name) { try { name = decodeURIComponent(new URL(r.url).pathname.split('/').filter(Boolean).pop() || ''); } catch {} }
      if (!name) name = 'fetch-' + Date.now();
      name = name.replace(/[\\/:*?"<>|]/g, '_');
      const path = join(DL_DIR, name);
      writeFileSync(path, buf);
      out.savedTo = path;
      out.bytes = buf.length;
      return out;
    }
    const text = r.text || '';
    if (opts.json) {
      try { out.json = JSON.parse(text); return out; } catch {}
    }
    if (text.length > 100000) { out.text = text.slice(0, 100000); out.truncated = true; }
    else out.text = text;
    return out;
  }
  // apiFallback(pathOrUrl, opts): the BOUNDED form of Aside's
  // "reverse-engineer the site's internal API" move — read data from a
  // same-origin endpoint the page's own session can already reach
  // (typically one the page itself calls) when DOM extraction fails.
  // HARD BOUNDARY: this is a data-read fallback, NEVER an access-denial
  // workaround. On 401/403 it throws api_fallback_access_denied and the
  // caller must stop and follow the chain rules (report, switch exit) —
  // no retrying around the denial, no escalation. Same-origin + session
  // rules are inherited from fetchInPage.
  async apiFallback(pathOrUrl, opts = {}) {
    const r = await this.fetchInPage(pathOrUrl, { ...opts, json: opts.json !== false });
    if (r.status === 401 || r.status === 403) {
      throw new Error('api_fallback_access_denied: HTTP ' + r.status + ' for ' + r.url + ' — stop and report / switch exit per chain rules; do not work around an access denial');
    }
    return r;
  }
  // --- PDF + annotated screenshot (2026-11-27, Aside transplant ⑤) ---
  // pdf(opts): Page.printToPDF -> state downloads dir. Returns {path, bytes}.
  async pdf(opts = {}) {
    const params = {
      printBackground: opts.printBackground !== false,
      landscape: !!opts.landscape,
      paperWidth: Number(opts.paperWidth || 8.27),
      paperHeight: Number(opts.paperHeight || 11.69),
    };
    if (opts.scale) params.scale = Number(opts.scale);
    for (const k of ['marginTop', 'marginBottom', 'marginLeft', 'marginRight']) {
      if (opts[k] !== undefined && opts[k] !== null && opts[k] !== '') params[k] = Number(opts[k]);
    }
    const r = await this.cdp('Page.printToPDF', params);
    const buf = Buffer.from(r.data, 'base64');
    mkdirSync(DL_DIR, { recursive: true });
    const name = (opts.name || ('page-' + Date.now() + '.pdf')).replace(/[\\/:*?"<>|]/g, '_');
    const path = join(DL_DIR, name);
    writeFileSync(path, buf);
    return { path, bytes: buf.length };
  }
  // annotatedScreenshot(opts): screenshot with the elements() e-ids
  // drawn over the page as outline boxes + labels (Aside's
  // annotatedScreenshot). The overlay is injected, captured, removed.
  // Returns {path, count, elements, bytes} (PNG in the downloads dir).
  async annotatedScreenshot(opts = {}) {
    const els = await this.elements();
    const drawn = await this.evaluate(() => {
      document.querySelectorAll('.__muse_anno').forEach(e => e.remove());
      let n = 0;
      document.querySelectorAll('[data-muse-id]').forEach((el) => {
        const r = el.getBoundingClientRect();
        if (r.width === 0 && r.height === 0) return;
        const box = document.createElement('div');
        box.className = '__muse_anno';
        box.style.cssText = 'position:absolute;z-index:2147483647;pointer-events:none;border:2px solid #ff3355;box-sizing:border-box;left:' + (r.left + window.scrollX) + 'px;top:' + (r.top + window.scrollY) + 'px;width:' + r.width + 'px;height:' + r.height + 'px;';
        const tag = document.createElement('div');
        tag.textContent = el.getAttribute('data-muse-id');
        tag.style.cssText = 'position:absolute;left:-2px;top:-16px;background:#ff3355;color:#fff;font:11px/14px monospace;padding:0 3px;white-space:nowrap;';
        box.appendChild(tag);
        document.body.appendChild(box);
        n++;
      });
      return n;
    });
    try {
      const data = await this.screenshot();
      const buf = Buffer.from(data, 'base64');
      mkdirSync(DL_DIR, { recursive: true });
      const name = (opts.name || ('annotated-' + Date.now() + '.png')).replace(/[\\/:*?"<>|]/g, '_');
      const path = join(DL_DIR, name);
      writeFileSync(path, buf);
      return { path, count: drawn, elements: els.elements.length, bytes: buf.length };
    } finally {
      await this.evaluate(() => {
        document.querySelectorAll('.__muse_anno').forEach(e => e.remove());
      }).catch(() => {});
    }
  }
  async screenshot() {
    const r = await this.cdp('Page.captureScreenshot', { format: 'png' });
    return r.data;
  }
  async close() {
    try { await cdpSend('Target.closeTarget', { targetId: this.targetId }); } catch {}
    sessions.delete(this.sessionId);
    this.space.pages.delete(this.label);
  }
}

// ---------------------------------------------------------------- Task spaces
let spaceSeq = 0;
let cachedBrowserUA = null; // Browser.getVersion userAgent, fetched once
const spaces = new Map(); // name -> space
class UBSpace {
  constructor(name) {
    this.id = ++spaceSeq; this.name = name; this.pages = new Map();
    this.contextId = null; this.finished = false; this.pageSeq = 0;
  }
  async newPage(label) {
    await ensureChrome();
    if (EPHEMERAL && !this.contextId) {
      const r = await cdpSend('Target.createBrowserContext', {});
      this.contextId = r.browserContextId;
    }
    const { targetId } = await cdpSend('Target.createTarget', {
      url: 'about:blank', ...(this.contextId ? { browserContextId: this.contextId } : {}),
    });
    const { sessionId } = await cdpSend('Target.attachToTarget', { targetId, flatten: true });
    sessions.set(sessionId, { targetId, events: [], loadWaiters: [], signals: [], docStatus: new Map() });
    const page = new UBPage(this, targetId, sessionId, label || ('p' + (++this.pageSeq)));
    this.pages.set(page.label, page);
    try { await page.cdp('Page.enable', {}); } catch {}
    // Network.enable feeds the document-status record (see the
    // Network.responseReceived branch in onWsMessage): without it the
    // daemon never learns the HTTP status of what a page loaded, and
    // an error document (404/500 with a plausible body) read as a
    // success (2026-12-03, adopted from pickle-ultra-browser P-61).
    try { await page.cdp('Network.enable', {}); } catch {}
    // Pin Accept-Language on EVERY page (2026-11-27): run.sh's open/read
    // scripts apply Emulation.setUserAgentOverride with acceptLanguage
    // 'ko-KR,...' themselves, but -f scripts create pages directly and
    // got the browser default — the same Cloudflare block page rendered
    // in English there ("Just a moment") and Korean here ("보안 확인
    // 수행 중"), splitting the detect_code phrase coverage by path.
    // Apply the override at creation with the browser's own UA string,
    // so only the language is pinned; run.sh's fuller override (with UA
    // metadata) still replaces it afterwards on the open/read path.
    try {
      if (!cachedBrowserUA) {
        const v = await cdpSend('Browser.getVersion', {});
        cachedBrowserUA = v.userAgent || null;
      }
      if (cachedBrowserUA) {
        await page.cdp('Emulation.setUserAgentOverride', {
          userAgent: cachedBrowserUA,
          acceptLanguage: 'ko-KR,ko,en-US,en',
        });
      }
    } catch {}
    // Arm download capture daemon-wide from the first page, so a click
    // that starts a download is recorded even before waitForDownload().
    try { await page._ensureDownloadBehavior(); } catch {}
    return page;
  }
  async page(label) {
    if (label && this.pages.has(label)) return this.pages.get(label);
    return this.newPage(label);
  }
  async pages() { return [...this.pages.values()]; }
  async finish({ keep = [] } = {}) {
    const keepSet = new Set(keep.map(k => (k && k.label) || k));
    for (const p of [...this.pages.values()]) {
      if (!keepSet.has(p.label) && !keepSet.has(p)) await p.close();
    }
    if (this.pages.size === 0) {
      this.finished = true;
      spaces.delete(this.name);
      if (this.contextId) { try { await cdpSend('Target.disposeBrowserContext', { browserContextId: this.contextId }); } catch {} this.contextId = null; }
    }
  }
}
async function taskSpace(name) {
  const key = String(name);
  if (spaces.has(key) && !spaces.get(key).finished) return spaces.get(key);
  const s = new UBSpace(key);
  spaces.set(key, s);
  return s;
}
async function claimTaskSpace(idOrName) {
  const key = String(idOrName);
  for (const s of spaces.values()) if (String(s.id) === key || s.name === key) return s;
  return taskSpace(key);
}

// ---------------------------------------------------------------- Script runner
// Orphan termination (2026-12-03): run.sh kills its client at the 60s
// timeout, but until now nothing stopped the daemon-side script — it
// kept driving its pages to completion (measured: an in-page counter
// kept incrementing long after the client died). Sequential callers
// (batch steps) then stacked their own scripts on top of the zombies,
// all contending for the same renderer — the 2026-12-03 Gemini cleanup
// lost 54 of 74 steps to F-TIMEOUT this way while the work itself
// mostly completed daemon-side. Each run now carries a context (via
// AsyncLocalStorage) collecting the sessions it touches through
// UBPage.cdp(); when the client socket closes before the run finished,
// the daemon (1) sends Runtime.terminateExecution to exactly those
// sessions — kills a synchronously-running evaluation on the spot
// (measured) — and (2) marks the run orphaned so UBPage.cdp() refuses
// its further calls, stopping daemon-side polling loops at their next
// call. Known limit (measured 2026-12-03): an in-page async function
// parked on a timer is not interrupted by terminateExecution; it runs
// to its own end — bounded by its iteration count, and far shorter
// now that background timer throttling is disabled at launch.
// Scoped to the dead run's own sessions: other spaces and other
// clients' pages are never terminated.
const runCtx = new AsyncLocalStorage();
function formatArg(a) {
  if (typeof a === 'string') return a;
  if (a instanceof Error) return a.stack || a.message;
  try { return util.inspect(a, { depth: 4, maxArrayLength: 50 }); } catch { return String(a); }
}

async function runScript(code, emit, ctx) {
  const con = {
    log: (...a) => emit('out', a.map(formatArg).join(' ') + '\n'),
    info: (...a) => emit('out', a.map(formatArg).join(' ') + '\n'),
    warn: (...a) => emit('err', a.map(formatArg).join(' ') + '\n'),
    error: (...a) => emit('err', a.map(formatArg).join(' ') + '\n'),
  };
  const fn = new AsyncFunction('taskSpace', 'claimTaskSpace', 'console', code);
  await runCtx.run(ctx, () => fn(taskSpace, claimTaskSpace, con));
}

// ---------------------------------------------------------------- Socket server
try { rmSync(SOCK, { force: true }); } catch {}
const server = createServer(sock => {
  // utf8 decoder (2026-12 fix): `buf += chunk` decoded every chunk on its
  // own, so a multi-byte character split across chunks became U+FFFD
  // (measured: a 180 KB Korean script arrived corrupted).
  sock.setEncoding('utf8');
  let buf = '';
  let handled = false;
  sock.on('data', async chunk => {
    buf += chunk;
    const nl = buf.indexOf('\n');
    if (nl < 0 || handled) return;
    handled = true;
    let msg;
    try { msg = JSON.parse(buf.slice(0, nl)); } catch { sock.end(); return; }
    // A run message carries the script in a follow-up frame if it is large:
    // the client sends {type:"run", scriptLen} then raw bytes. Simpler path:
    // script is inline in the JSON (JSON-escaped) — handled here directly.
    const emit = (type, text) => { try { sock.write(JSON.stringify({ type, text }) + '\n'); } catch {} };
    const done = code => { try { sock.write(JSON.stringify({ type: 'done', code }) + '\n'); sock.end(); } catch {} };
    // Orphan termination: if the client socket closes before this run
    // completed (the normal case is done() -> sock.end() -> close with
    // completed set), terminate the run's page executions so they do
    // not keep driving their pages as zombies (see runCtx note).
    const runState = { sessions: new Set(), completed: false, orphaned: false };
    sock.on('close', () => {
      if (runState.completed || msg.type !== 'run') return;
      runState.orphaned = true; // UBPage.cdp() refuses this run's further calls
      for (const sid of runState.sessions) {
        cdpSend('Runtime.terminateExecution', {}, sid).catch(() => {});
      }
    });
    try {
      if (msg.type === 'run') {
        await runScript(msg.script || '', emit, runState);
        runState.completed = true;
        done(0);
      } else if (msg.type === 'status') {
        emit('out', JSON.stringify({
          daemon: 'up', pid: process.pid, chrome: chromeProc ? 'up' : 'down',
          port: chromePort, profile: PROFILE,
          spaces: [...spaces.values()].map(s => ({ id: s.id, name: s.name, pages: s.pages.size })),
        }) + '\n');
        done(0);
      } else if (msg.type === 'stop') {
        done(0);
        shutdown();
      } else { done(1); }
    } catch (e) {
      runState.completed = true; // the run unwound with the error — nothing left to terminate
      emit('err', 'cdp-daemon: ' + String(e && e.stack || e).slice(0, 2000) + '\n');
      done(1);
    }
  });
  sock.on('error', () => {});
});

function shutdown() {
  try { if (chromeProc) chromeProc.kill('SIGKILL'); } catch {}
  try { rmSync(SOCK, { force: true }); rmSync(PIDFILE, { force: true }); } catch {}
  server.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 1500).unref();
}
process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);

server.listen(SOCK, () => {
  // Trust boundary (2026-11-27 audit fix, MUSE-004): this socket is the
  // agent's own control channel — scripts arriving here execute in the
  // daemon process by design (same semantics as the old harness; page
  // CONTENT is never executed, only client-supplied scripts). Restrict the
  // socket to the owner so no other local user can drive the daemon.
  try { chmodSync(SOCK, 0o600); } catch {}
  // Chrome launches lazily on the first page request; warm-up calls trigger
  // it through taskSpace/newPage. Nothing to do here.
});
