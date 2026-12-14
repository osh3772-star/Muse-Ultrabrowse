#!/usr/bin/env node
// vault-login.mjs — the ONE sanctioned password path in this build
// (2026-11-28, design adopted from pickle-ultra-browser's vault-login and
// re-implemented for this build's daemon/vault layout; 2026-11-29 round 2:
// one-time codes, two-step sign-in, settle polling, auth hold — same source,
// adapted to this build's contracts).
//
// The daemon's script surface refuses to type into password fields
// (password_field_refused, fail-closed). This driver is the explicit
// exception, invoked deliberately for a login the user asked for:
//   - it reads the credential from agent-vault INSIDE the daemon process
//     (vault.py use --via stdin into an echo child), so the value exists
//     only as keystrokes on the page — never in argv, output, or files;
//   - credentials are typed ONLY into the vault entry's own site over
//     https (plain http for loopback only): the origin gate runs before
//     the vault is opened, after landing, after every submit, after every
//     CAPTCHA/verify answer, and before a chp= re-entry — a redirect
//     cannot carry the form to another host and keep the values;
//   - on a CAPTCHA or a 2FA/verify screen it does NOT solve anything:
//     the task space (and its session) is kept alive, a screenshot is
//     saved for the user, and either --wait-answer-file bridges a
//     human-supplied answer file, or a later --captcha-answer invocation
//     reattaches to the kept space. A human always supplies the answer.
//     A one-time code may instead be SEEDED with --otp / --otp-file (the
//     file is permission-checked, read once and deleted): the code is
//     typed by this driver, never printed, and if the screen does not
//     move afterwards the run reports verification_rejected at once
//     instead of burning the whole wait window;
//   - two-step sign-in (identifier screen first, password screen after a
//     submit — Google/Microsoft style) is staged explicitly; a page with
//     no form at all is reported already_signed_in only when it carries
//     no challenge either (a challenge screen is not a session);
//   - success is judged by SETTLE POLLING, not one fixed instant: poll
//     until a positive signal (still on the entry's site, no password
//     field — or a visible logout link overriding a leftover one — no
//     challenge, no login error), an on-screen error, or a stable state.
//     A blank or browser-error page is a failed login, never a success;
//   - while a challenge waits for an answer, an AUTH HOLD (the .chain-state
//     keep file the idle watchdog already honours) stops the 600s idle
//     stop from killing the daemon mid-verification. The hold is released
//     when the wait ends; on a plain handoff (no answer channel) it stays
//     until `run.sh resume`, like `run.sh keep`.
//
// Usage:
//   vault-login.mjs <url> <vault-entry> --site <host> [--username <id>]
//                   [--shot <path>] [--space <name>]
//                   [--id-sel <css>] [--pw-sel <css>] [--submit-sel <css>]
//                   [--captcha-sel <css>] [--wait-answer-file <path>]
//                   [--otp <code> | --otp-file <path>]
//                   [--auth-hold <ms>] [--settle-timeout <sec>]
//                   [--state-file <path>] [--wait-timeout <sec>]
//   vault-login.mjs --captcha-answer <text> --space <name>
//                   [--shot <path>] [--captcha-sel <css>] [--submit-sel <css>]
// Result: one JSON line on stdout (status machine-readable; URLs in it
// have query/fragment stripped). Exit 2 = refused before anything ran
// (usage / origin_mismatch / unsafe_path / otp_file_*).
import { connect } from 'node:net';
import { spawn } from 'node:child_process';
import { mkdirSync, openSync, writeFileSync, readFileSync, lstatSync, chmodSync, statSync, rmSync, utimesSync } from 'node:fs';
import { join, dirname, resolve } from 'node:path';
import { homedir } from 'node:os';

const HERE = dirname(new URL(import.meta.url).pathname);
const VAULT_PY = process.env.MUSE_ULTRA_VAULT_PY || join(homedir(), 'workspace', 'agent-vault', 'vault.py');
const DAEMON = join(HERE, 'cdp-daemon.mjs');
const STATE_DIR = process.env.MUSE_ULTRA_STATE_DIR || join(homedir(), '.local', 'share', 'muse-ultra-browser');
const SOCK = join(STATE_DIR, 'cdp-daemon.sock');
const CHAIN_STATE = join(HERE, '.chain-state');

// ---------------------------------------------------------------- origin gate
// Credentials are only ever typed into the host named by --site (the host
// the vault entry belongs to), over https. Plain http is accepted for
// 127.0.0.1 / localhost only, so local fixtures work without weakening the
// rule. The same check runs inside the page script before the first fill,
// after every submit and before a chp= re-entry, because a redirect can
// move the page elsewhere.
const LOCAL_HOSTS = new Set(['127.0.0.1', 'localhost', '::1', '[::1]']);

function normSite(s) {
  return String(s || '').toLowerCase().trim().replace(/^\.+/, '').replace(/\.+$/, '');
}

// Returns null when this URL may receive the entry's credentials, else a
// short machine-readable reason.
function checkOrigin(raw, site) {
  let u;
  try { u = new URL(String(raw)); } catch { return 'bad_url'; }
  if (u.username || u.password) return 'credentials_in_url';
  const h = String(u.hostname || '').toLowerCase();
  const local = LOCAL_HOSTS.has(h);
  if (u.protocol !== 'https:' && !(u.protocol === 'http:' && local)) return 'insecure_scheme';
  const s = normSite(site);
  if (!s) return 'missing_site';
  if (h !== s && !h.endsWith('.' + s)) return 'host_mismatch';
  return null;
}

// URL as it may appear in output or a state file: query and fragment
// dropped. They can carry tokens (?token=…, #access_token=…); decisions
// always use the raw URL.
function sanitizeUrl(raw) {
  try {
    const u = new URL(String(raw));
    u.search = '';
    u.hash = '';
    return u.toString();
  } catch { return ''; }
}

const args = process.argv.slice(2);
let url = null, entry = null, site = null, usernameArg = null;
let idSel = null, pwSel = null, submitSel = null, captchaSel = null;
let shotPath = null, spaceName = null, captchaAnswer = null;
let waitAnswerFile = null, stateFile = null, waitTimeout = 240;
let otpValue = null, otpFile = null;
let authHoldMs = Number(process.env.MUSE_ULTRA_AUTH_HOLD_MS || 900000);
let settleTimeout = 12;

const pos = [];
for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (a === '--site') site = args[++i];
  else if (a === '--username') usernameArg = args[++i];
  else if (a === '--id-sel') idSel = args[++i];
  else if (a === '--pw-sel') pwSel = args[++i];
  else if (a === '--submit-sel') submitSel = args[++i];
  else if (a === '--captcha-sel') captchaSel = args[++i];
  else if (a === '--shot') shotPath = args[++i];
  else if (a === '--space') spaceName = args[++i];
  else if (a === '--captcha-answer') captchaAnswer = args[++i];
  else if (a === '--wait-answer-file') waitAnswerFile = args[++i];
  else if (a === '--state-file') stateFile = args[++i];
  else if (a === '--wait-timeout') waitTimeout = Math.max(10, Number(args[++i]) || 240);
  else if (a === '--otp') otpValue = String(args[++i] || '');
  else if (a === '--otp-file') otpFile = String(args[++i] || '');
  else if (a === '--auth-hold') authHoldMs = Math.max(0, Number(args[++i]) || 0);
  else if (a === '--settle-timeout') settleTimeout = Math.max(2, Number(args[++i]) || 12);
  else pos.push(a);
}

if (!captchaAnswer) {
  url = pos[0];
  entry = pos[1];
  if (!url || !entry) {
    console.error('usage: vault-login.mjs <url> <vault-entry> --site <host> [--username <id>] [--shot <path>] [--space <name>] [--id-sel <css>] [--pw-sel <css>] [--submit-sel <css>] [--wait-answer-file <path>] [--otp <code> | --otp-file <path>] [--auth-hold <ms>] [--settle-timeout <sec>] [--state-file <path>]');
    console.error('   or: vault-login.mjs --captcha-answer <text> --space <name> [--shot <path>] [--captcha-sel <css>] [--submit-sel <css>]');
    process.exit(2);
  }
  // Our vault entries are named <site-slug>-<id>, not by domain: the site
  // comes from --site, or from the entry name itself when it IS a domain.
  if (!site) site = String(entry).includes('.') ? entry : null;
  const originIssue = checkOrigin(url, site);
  if (originIssue) {
    console.log(JSON.stringify({ ok: false, status: 'origin_mismatch', reason: originIssue,
      site: normSite(site), url: sanitizeUrl(url) }));
    process.exit(2);
  }
  if (!spaceName) spaceName = 'vault-login-' + String(entry).replace(/[^a-z0-9._-]/gi, '-');
  if (!shotPath) shotPath = join(STATE_DIR, 'vault-login', `captcha-${String(entry).replace(/[^a-z0-9._-]/gi, '-')}.png`);
} else {
  if (!spaceName) {
    console.error('error: --space <name> is required with --captcha-answer');
    process.exit(2);
  }
  if (!shotPath) shotPath = join(STATE_DIR, 'vault-login', `captcha-${spaceName}.png`);
}

const absShot = resolve(shotPath);
const absWaitAnswer = waitAnswerFile ? resolve(waitAnswerFile) : null;
const absStateFile = stateFile ? resolve(stateFile) : null;

// A symlink planted at one of these paths would make this process read
// (answer file) or overwrite (state file, screenshot) a file outside the
// intended directory. Refuse before anything is written.
function unsafePath(p) {
  try {
    const st = lstatSync(p);
    if (st.isSymbolicLink()) return 'symlink';
    if (!st.isFile()) return 'not_a_file';
  } catch (e) {
    if (e && e.code !== 'ENOENT') return 'unreadable';
  }
  return null;
}
for (const [option, p] of [['--wait-answer-file', absWaitAnswer], ['--state-file', absStateFile], ['--shot', absShot]]) {
  if (!p) continue;
  const bad = unsafePath(p);
  if (bad) {
    console.log(JSON.stringify({ ok: false, status: 'unsafe_path', option, reason: bad, path: p }));
    process.exit(2);
  }
}
mkdirSync(dirname(absShot), { recursive: true, mode: 0o700 });
if (absStateFile) mkdirSync(dirname(absStateFile), { recursive: true, mode: 0o700 });
if (absWaitAnswer) mkdirSync(dirname(absWaitAnswer), { recursive: true, mode: 0o700 });

// --otp-file: read the one-time code once and delete the file, under the
// same guards the answer file gets plus an owner-only mode requirement —
// a code sitting in a group/world-readable file is already exposed. The
// value is never printed; failures are named, not echoed.
if (otpFile) {
  const absOtp = resolve(otpFile);
  try {
    const st = lstatSync(absOtp);
    if (st.isSymbolicLink()) throw new Error('otp_file_is_symlink');
    if ((st.mode & 0o077) !== 0) throw new Error('otp_file_mode_open');
    otpValue = String(readFileSync(absOtp, 'utf8')).trim();
    try { rmSync(absOtp, { force: true }); } catch {}
  } catch (e) {
    console.log(JSON.stringify({ ok: false, status: 'otp_file_unreadable', reason: String((e && e.message) || e) }));
    process.exit(2);
  }
  if (!otpValue) {
    console.log(JSON.stringify({ ok: false, status: 'otp_file_empty' }));
    process.exit(2);
  }
}

const sleep = ms => new Promise(r => setTimeout(r, ms));
function tryConnect() {
  return new Promise((res, rej) => {
    const s = connect(SOCK);
    s.once('connect', () => res(s));
    s.once('error', rej);
  });
}

// Daemon start lock: same protocol as cdp-client.mjs (one starter per
// state directory; mkdir is the lock, 15s stale, finally cleanup).
const START_LOCK = join(STATE_DIR, 'daemon.start.lock');
async function ensureDaemon() {
  try { const s = await tryConnect(); s.destroy(); return; } catch {}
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
  if (!haveLock) throw new Error('vault-login: daemon start lock busy (another client is starting it)');
  try {
    try { const s = await tryConnect(); s.destroy(); return; } catch {}
    const logFd = openSync(join(STATE_DIR, 'cdp-daemon.log'), 'a');
    const child = spawn(process.execPath, [DAEMON], {
      detached: true, stdio: ['ignore', logFd, logFd], env: process.env,
    });
    child.unref();
    for (let i = 0; i < 120; i++) {
      await sleep(500);
      // Lock heartbeat (2026-11-30, adopted from pickle-ultra-browser
      // 13차 A4): this wait can run 60s while we HOLD the start lock,
      // whose stale rule is 15s — refresh the mtime every ~2s so a
      // second client does not steal a live lock and double-start.
      if (i % 4 === 3) { try { utimesSync(START_LOCK, new Date(), new Date()); } catch {} }
      try { const s = await tryConnect(); s.destroy(); return; } catch {}
    }
    throw new Error('vault-login: cannot connect to cdp-daemon.sock');
  } finally {
    try { rmSync(START_LOCK, { recursive: true, force: true }); } catch {}
  }
}

await ensureDaemon();

const DETECT_FN = `
const detectState = () => {
  // Visibility that survives real pages: an element hidden by ANY ancestor
  // (hidden attribute, display:none, visibility, opacity 0), a sub-pixel
  // box, or a panel parked horizontally off-canvas (left:-9999px quick
  // login) is NOT visible — counting it made parked panels look like live
  // password fields and flipped verdicts to login_failed. A form below
  // the fold is still visible: vertical position is not checked.
  const vis = (el) => {
    if (!el) return false;
    let n = el;
    while (n && n !== document.documentElement) {
      if (n.hidden) return false;
      const st = getComputedStyle(n);
      if (st.display === 'none' || st.visibility === 'hidden' || st.visibility === 'collapse' || st.opacity === '0') return false;
      n = n.parentElement;
    }
    const r = el.getBoundingClientRect();
    if (r.width <= 1 || r.height <= 1) return false;
    if (r.right <= 0 || r.left >= window.innerWidth) return false;
    return true;
  };
  const hasPasswordField = [...document.querySelectorAll('input[type="password"]')].some(vis);
  const authedSignal = [...document.querySelectorAll('a[href*="logout" i], a[href*="log-out" i], a[href*="signout" i], a[href*="sign-out" i], button[data-action*="logout" i]')].some(vis);
  const captchaInput = [...document.querySelectorAll('input#captcha, input[name*="captcha" i], input[id*="captcha" i]')].find(vis);
  const textHead = (document.body?.innerText || '').replace(/\\s+/g, ' ').trim().slice(0, 400);
  const hasCaptchaText = /additional security verification|captcha|보안문자|자동입력방지|영수증.*(금액|위치|개수|물음)|receipt was created digitally/i.test(textHead);
  const isCaptcha = !!captchaInput || (!hasPasswordField && hasCaptchaText);
  const isVerify = !hasPasswordField && !isCaptcha && /해외 로그인 차단|본인확인이 필요|인증번호를? 입력|verification code|overseas login|2단계 인증|기기 확인|기기확인|본인임을 인증|two-step verification|2-step verification|two-factor|2fa|device check|tap yes|알림에서 예를 탭/i.test(textHead);
  return { url: location.href, title: document.title, hasPasswordField, authedSignal, isCaptcha, isVerify, textHead };
};
`;

// Injected helpers for the daemon-side script (it cannot see this module's
// scope). Keep in sync with checkOrigin/sanitizeUrl above.
const SAFE_FN = `
const sanitizeUrl = (raw) => {
  try {
    const u = new URL(String(raw));
    u.search = ''; u.hash = '';
    return u.toString();
  } catch { return ''; }
};
const LOCAL_HOSTS = new Set(['127.0.0.1', 'localhost', '::1', '[::1]']);
const originProblem = (raw, site) => {
  let u;
  try { u = new URL(String(raw)); } catch { return 'bad_url'; }
  if (u.username || u.password) return 'credentials_in_url';
  const h = String(u.hostname || '').toLowerCase();
  const local = LOCAL_HOSTS.has(h);
  if (u.protocol !== 'https:' && !(u.protocol === 'http:' && local)) return 'insecure_scheme';
  const s = String(site || '').toLowerCase().replace(/^\\.+/, '').replace(/\\.+$/, '');
  if (!s) return 'missing_site';
  if (h !== s && !h.endsWith('.' + s)) return 'host_mismatch';
  return null;
};
const afterProblem = (raw, site) => {
  const r = String(raw || '');
  if (/^chrome-error:\\/\\//.test(r)) return 'chrome_error';
  if (/^about:/.test(r)) return 'blank_page';
  return originProblem(r, site);
};
const pubAfter = (a) => (a && typeof a === 'object') ? Object.assign({}, a, { url: sanitizeUrl(a.url) }) : a;
`;

const code = captchaAnswer
  ? `
const fs = await import('node:fs');
const CFG = ${JSON.stringify({ spaceName, captchaAnswer, captchaSel, submitSel, absShot, shotPath, settleMs: settleTimeout * 1000 })};
${DETECT_FN}
${SAFE_FN}
const saveShot = (b64) => {
  fs.writeFileSync(CFG.absShot, Buffer.from(b64, 'base64'), { mode: 0o600 });
  try { fs.chmodSync(CFG.absShot, 0o600); } catch {}
};
const space = await claimTaskSpace(CFG.spaceName);
const pages = [...space.pages.values()];
const p = pages[0];
if (!p) {
  console.log(JSON.stringify({ ok: false, status: 'session_expired', space: CFG.spaceName }));
  return;
}
const filled = await p.evaluate((sel) => {
  const vis = (el) => {
    if (!el) return false;
    const st = getComputedStyle(el);
    if (st.display === 'none' || st.visibility === 'hidden') return false;
    const r = el.getBoundingClientRect();
    return r.width > 0 && r.height > 0;
  };
  const el = sel
    ? document.querySelector(sel)
    : ([...document.querySelectorAll('input#captcha, input[name*="captcha" i], input[id*="captcha" i], input[type="text"]')].find(vis) || null);
  if (!el) return false;
  el.value = '';
  el.focus();
  return true;
}, CFG.captchaSel);
if (!filled) {
  const b64 = await p.screenshot();
  saveShot(b64);
  console.log(JSON.stringify({ ok: false, status: 'captcha_input_not_found', space: CFG.spaceName, screenshot: CFG.shotPath }));
  return;
}
await p.cdp('Input.insertText', { text: CFG.captchaAnswer });
await new Promise(r => setTimeout(r, 300));
const clicked = await p.evaluate((sel) => {
  const vis = (el) => {
    if (!el) return false;
    const st = getComputedStyle(el);
    if (st.display === 'none' || st.visibility === 'hidden') return false;
    const r = el.getBoundingClientRect();
    return r.width > 0 && r.height > 0;
  };
  const btn = sel
    ? document.querySelector(sel)
    : (document.getElementById('log.login') || [...document.querySelectorAll('button[type="submit"], input[type="submit"], button.btn_login, button')].find(b => vis(b) && /confirm|확인|로그인|submit|sign in/i.test((b.innerText || b.value || ''))));
  if (btn) { btn.click(); return true; }
  return false;
}, CFG.submitSel);
if (!clicked) await p.press('Enter').catch(() => {});
// Settle-poll the verdict: a slow POST -> redirect must not be judged at
// one fixed instant.
let after = await p.evaluate(detectState);
{
  const deadline = Date.now() + Math.max(2000, CFG.settleMs || 12000);
  while ((after.isCaptcha || after.isVerify || after.hasPasswordField) && Date.now() < deadline) {
    await new Promise(r => setTimeout(r, 500));
    const next = await p.evaluate(detectState);
    if (next.url === after.url && next.isCaptcha === after.isCaptcha && next.isVerify === after.isVerify && next.hasPasswordField === after.hasPasswordField) {
      after = next;
      break; // stable and still on a form/challenge
    }
    after = next;
  }
}
if (after.isCaptcha || after.isVerify || after.hasPasswordField) {
  const b64 = await p.screenshot();
  saveShot(b64);
  console.log(JSON.stringify({ ok: false, status: after.isCaptcha ? 'captcha' : (after.isVerify ? 'verify' : 'login_failed'), space: CFG.spaceName, screenshot: CFG.shotPath, after: pubAfter(after) }));
  return;
}
await space.finish({ keep: [] }).catch(() => {});
console.log(JSON.stringify({ ok: true, status: 'logged_in', after: pubAfter(after) }));
`
  : `
const { execFileSync } = await import('node:child_process');
const fs = await import('node:fs');
const CFG = ${JSON.stringify({ url, entry, site, usernameArg, vaultPy: VAULT_PY, idSel, pwSel, submitSel, captchaSel, absShot, shotPath, spaceName, absWaitAnswer, absStateFile, waitTimeout, otpValue, authHoldMs, settleMs: settleTimeout * 1000, keepFile: join(CHAIN_STATE, 'keep'), lastUsedFile: join(CHAIN_STATE, 'last-used') })};
${DETECT_FN}
${SAFE_FN}
const saveShot = (b64) => {
  fs.writeFileSync(CFG.absShot, Buffer.from(b64, 'base64'), { mode: 0o600 });
  try { fs.chmodSync(CFG.absShot, 0o600); } catch {}
};
const handleInsecureForm = async (p) => {
  for (let i = 0; i < 2; i++) {
    const clicked = await p.evaluate(() => {
      if (document.title !== 'Form is not secure' && !/The information you.re about to submit is not secure/i.test(document.body?.innerText || '')) return false;
      const btn = document.querySelector('#proceed-button') ||
        [...document.querySelectorAll('button, a')].find(el => /send anyway/i.test(el.innerText || el.textContent || ''));
      if (btn) { btn.click(); return true; }
      return false;
    }).catch(() => false);
    if (!clicked) break;
    await new Promise(r => setTimeout(r, 3500));
  }
};
// State file: 0600, atomic replace, and no query/fragment in URLs.
const writeState = (obj) => {
  if (!CFG.absStateFile) return;
  const safe = Object.assign({}, obj, { updatedAt: Date.now() });
  if (safe.beforeUrl) safe.beforeUrl = sanitizeUrl(safe.beforeUrl);
  if (safe.after) safe.after = pubAfter(safe.after);
  const tmp = CFG.absStateFile + '.tmp-' + process.pid;
  fs.writeFileSync(tmp, JSON.stringify(safe), { mode: 0o600 });
  try { fs.chmodSync(tmp, 0o600); } catch {}
  fs.renameSync(tmp, CFG.absStateFile);
  try { fs.chmodSync(CFG.absStateFile, 0o600); } catch {}
};
const submitCaptchaOnPage = async (p, ans) => {
  const filled = await p.evaluate((sel) => {
    const vis = (el) => {
      if (!el) return false;
      const st = getComputedStyle(el);
      if (st.display === 'none' || st.visibility === 'hidden') return false;
      const r = el.getBoundingClientRect();
      return r.width > 0 && r.height > 0;
    };
    const el = sel
      ? document.querySelector(sel)
      : ([...document.querySelectorAll('input#captcha, input[name*="captcha" i], input[id*="captcha" i], input[type="tel"], input[type="email"], input[type="number"], input[type="text"]')].find(vis) || null);
    if (!el) return false;
    el.value = '';
    el.focus();
    return true;
  }, CFG.captchaSel);
  if (!filled) return false;
  await p.cdp('Input.insertText', { text: ans });
  await new Promise(r => setTimeout(r, 300));
  const clicked = await p.evaluate((sel) => {
    const vis = (el) => {
      if (!el) return false;
      const st = getComputedStyle(el);
      if (st.display === 'none' || st.visibility === 'hidden') return false;
      const r = el.getBoundingClientRect();
      return r.width > 0 && r.height > 0;
    };
    const btn = sel
      ? document.querySelector(sel)
      : (document.getElementById('log.login') || [...document.querySelectorAll('button[type="submit"], input[type="submit"], button.btn_login, button, a[role="button"], a[class*="btn"]')].find(b => vis(b) && /confirm|확인|로그인|submit|sign in|인증/i.test((b.innerText || b.value || ''))));
    if (btn) { btn.click(); return true; }
    return false;
  }, CFG.submitSel);
  if (!clicked) await p.press('Enter').catch(() => {});
  await new Promise(r => setTimeout(r, 4500));
  return true;
};
const space = await taskSpace(CFG.spaceName);
const p = await space.newPage('main');
let keepForCaptcha = false;
// --- settle judgement -------------------------------------------------------
// After a submit the page may take seconds to navigate (POST -> 303 ->
// dashboard). Judging at one fixed instant misread a still-loading
// dashboard as the login form (login_failed). Poll instead: success needs
// a positive signal, an error ends the wait early, and a state that stops
// changing is judged as it stands.
const loginError = (st) => /[?&](?:error|errorcode|err)=(?:[1-9]\\d*|true|yes)\\b/i.test(st.url || '')
  || /아이디 또는 비밀번호|비밀번호가 (?:맞지|틀렸)|invalid (?:credentials|login)|incorrect (?:password|username)|로그인에 실패/i.test(String(st.textHead || '').slice(0, 400));
const judgedLoggedIn = (st) => !!st && !afterProblem(st.url, CFG.site) && !st.isCaptcha && !st.isVerify
  && !loginError(st) && (!st.hasPasswordField || st.authedSignal === true);
const settleAfterSubmit = async (maxMs) => {
  const deadline = Date.now() + Math.max(1000, maxMs || 12000);
  let st = await p.evaluate(detectState);
  let stable = 0;
  while (Date.now() < deadline) {
    if (judgedLoggedIn(st)) return st;
    if (loginError(st) && st.hasPasswordField) return st;
    await new Promise(r => setTimeout(r, 500));
    const next = await p.evaluate(detectState);
    stable = (next.url === st.url && next.hasPasswordField === st.hasPasswordField) ? stable + 1 : 0;
    st = next;
    if (stable >= 4) return st;
  }
  return st;
};
// --- auth hold --------------------------------------------------------------
// While a challenge waits for an answer, the idle watchdog (600s) must not
// stop the daemon and its browser — that kills the sign-in mid-verification.
// run.sh/idle-stop.sh already honour a 'keep' file in .chain-state, so the
// hold is that file, taken for at most authHoldMs of waiting.
const hold = { on: false, until: 0 };
const holdOn = (forMs) => {
  const ms = Math.max(0, Number(forMs) || Number(CFG.authHoldMs) || 0);
  if (!ms) return 0;
  hold.until = Date.now() + ms;
  if (!hold.on) {
    hold.on = true;
    try { fs.mkdirSync(CFG.keepFile.slice(0, CFG.keepFile.lastIndexOf('/')), { recursive: true }); } catch {}
    try { fs.writeFileSync(CFG.keepFile, 'vault-login hold ' + new Date().toISOString() + '\\n'); } catch {}
  }
  return ms;
};
const holdOff = () => {
  if (!hold.on) return;
  hold.on = false;
  try { fs.unlinkSync(CFG.keepFile); } catch {}
  try { fs.writeFileSync(CFG.lastUsedFile, String(Math.floor(Date.now() / 1000))); } catch {}
};
// The answer a challenge screen gets: a code seeded up front (--otp /
// --otp-file) first, then the answer file a person writes. Neither is ever
// printed.
let seededAnswer = CFG.otpValue ? 1 : 0;
const takeAnswer = () => {
  if (seededAnswer) { seededAnswer = 0; return String(CFG.otpValue || ''); }
  if (!CFG.absWaitAnswer) return null;
  try {
    if (!fs.existsSync(CFG.absWaitAnswer)) return null;
    const txt = fs.readFileSync(CFG.absWaitAnswer, 'utf8').trim();
    try { fs.unlinkSync(CFG.absWaitAnswer); } catch {}
    return txt || null;
  } catch { return null; }
};
try {
  try {
    await p.cdp('Emulation.setLocaleOverride', { locale: 'ko-KR' }).catch(() => {});
  } catch {}
  await p.goto(CFG.url).catch(() => {});
  await new Promise(r => setTimeout(r, 2000));

  // The URL may have redirected away from the site before the form rendered:
  // check where the page actually is before the vault is opened at all.
  const landed = await p.evaluate(() => location.href).catch(() => '');
  const landIssue = afterProblem(landed, CFG.site);
  if (landIssue) {
    console.log(JSON.stringify({ ok: false,
      status: landIssue === 'chrome_error' ? 'login_failed' : 'origin_mismatch',
      reason: landIssue, site: CFG.site, url: sanitizeUrl(landed) }));
    return;
  }

  // Pull the value into this (daemon) process only: vault.py hands it to an
  // echo child over stdin; it is parsed here and never printed or stored.
  // Our vault stores ONE value per entry: a JSON {"username","password"}
  // object, a tab/newline pair, or the bare password (then --username
  // supplies the id, and a form without an id field needs none).
  const raw = execFileSync('python3', [
    CFG.vaultPy, 'use', CFG.entry, '--via', 'stdin', '--',
    process.execPath, '-e', 'process.stdin.pipe(process.stdout)'
  ], { encoding: 'utf8' });
  let username = '', password = '';
  const trimmed = raw.replace(/\\r?\\n$/, '');
  if (trimmed.startsWith('{')) {
    let cred = JSON.parse(trimmed);
    username = String(cred.username || '');
    password = String(cred.password || '');
    cred = null;
  } else if (trimmed.includes('\\t')) {
    const tabIdx = trimmed.indexOf('\\t');
    username = trimmed.slice(0, tabIdx);
    password = trimmed.slice(tabIdx + 1);
  } else if (trimmed.includes('\\n')) {
    const nlIdx = trimmed.indexOf('\\n');
    username = trimmed.slice(0, nlIdx);
    password = trimmed.slice(nlIdx + 1);
  } else {
    password = trimmed;
    username = CFG.usernameArg || '';
  }
  if (!password) {
    console.log(JSON.stringify({ ok: false, status: 'missing_credentials', entry: CFG.entry }));
    return;
  }

  const fillAndSubmit = async () => {
    const focusId = await p.evaluate((c) => {
      const vis = (el) => {
        if (!el) return false;
        const st = getComputedStyle(el);
        if (st.display === 'none' || st.visibility === 'hidden') return false;
        const r = el.getBoundingClientRect();
        return r.width > 0 && r.height > 0;
      };
      const pick = (list) => list.find(vis) || null;
      const pwEl = c.pwSel ? document.querySelector(c.pwSel) : pick([...document.querySelectorAll('input[type="password"]')]);
      const idEl = c.idSel ? document.querySelector(c.idSel) : pick([
        ...document.querySelectorAll('input[type="text"], input[type="email"], input:not([type])')
      ].filter(el => el !== pwEl && !/search|query/i.test((el.name || '') + ' ' + (el.id || ''))));
      if (!pwEl) {
        // Two-step sign-in (Google, Microsoft): the identifier is asked on
        // its own screen and the password screen appears only after a
        // submit. Report the half that is on screen instead of failing.
        if (!idEl) return { ok: false, beforeUrl: location.href };
        idEl.value = ''; idEl.focus();
        return { ok: true, hasId: true, needsIdStep: true, beforeUrl: location.href };
      }
      if (idEl) { idEl.value = ''; idEl.focus(); }
      return { ok: true, hasId: !!idEl, beforeUrl: location.href };
    }, CFG);
    if (!focusId || !focusId.ok) return { ok: false, focusId };
    if (focusId.hasId && username) {
      await p.cdp('Input.insertText', { text: username });
      await new Promise(r => setTimeout(r, 150));
    }
    if (focusId.needsIdStep) {
      const advanced = await p.evaluate((c) => {
        const visible = (el) => {
          if (!el) return false;
          const st = getComputedStyle(el);
          if (st.display === 'none' || st.visibility === 'hidden') return false;
          const r = el.getBoundingClientRect();
          return r.width > 0 && r.height > 0;
        };
        const idEl = c.idSel ? document.querySelector(c.idSel)
          : [...document.querySelectorAll('input[type="email"], input[type="text"], input:not([type])')].find(visible);
        // Constraint validation can refuse the submit with no request at
        // all (an email input holding a non-address username). Name that
        // page fact instead of waiting 20s for a screen never requested.
        try {
          if (idEl && idEl.form && typeof idEl.form.checkValidity === 'function' && !idEl.form.checkValidity()) {
            return { ok: false, reason: 'form_validation' };
          }
        } catch {}
        const sub = c.submitSel ? document.querySelector(c.submitSel) : null;
        const btn = sub || document.getElementById('identifierNext')
          || [...document.querySelectorAll('button[type="submit"], input[type="submit"], button')].find(b => visible(b) && /next|다음|계속|continue|로그인|sign in/i.test(String(b.innerText || b.value || '')))
          || [...document.querySelectorAll('button[type="submit"], input[type="submit"]')].find(visible);
        if (!btn) return { ok: false, reason: 'no_submit_control' };
        btn.click();
        return { ok: true };
      }, CFG).catch(() => ({ ok: false, reason: 'evaluate_failed' }));
      if (!advanced || !advanced.ok) {
        const st0 = await p.evaluate(detectState).catch(() => null);
        return { ok: false, stage: 'identifier_submit_blocked',
          reason: (advanced && advanced.reason) || 'identifier_step_failed',
          beforeUrl: st0 ? st0.url : '', after: st0 ? pubAfter(st0) : null };
      }
      const pwDeadline = Date.now() + 20000;
      let pwReady = false;
      while (Date.now() < pwDeadline) {
        await new Promise(r => setTimeout(r, 500));
        pwReady = await p.evaluate(() => [...document.querySelectorAll('input[type="password"]')]
          .some((el) => {
            const st = getComputedStyle(el);
            if (st.display === 'none' || st.visibility === 'hidden') return false;
            const r = el.getBoundingClientRect();
            return r.width > 0 && r.height > 0;
          })).catch(() => false);
        if (pwReady) break;
      }
      if (!pwReady) {
        const st = await p.evaluate(detectState).catch(() => null);
        return { ok: false, status: 'password_step_not_found', beforeUrl: st ? st.url : '', after: st ? pubAfter(st) : null };
      }
    }
    await p.evaluate((c) => {
      const vis = (el) => {
        if (!el) return false;
        const st = getComputedStyle(el);
        if (st.display === 'none' || st.visibility === 'hidden') return false;
        const r = el.getBoundingClientRect();
        return r.width > 0 && r.height > 0;
      };
      const pwEl = c.pwSel ? document.querySelector(c.pwSel) : [...document.querySelectorAll('input[type="password"]')].find(vis);
      if (pwEl) { pwEl.value = ''; pwEl.focus(); }
    }, CFG);
    await p.cdp('Input.insertText', { text: password });
    await new Promise(r => setTimeout(r, 250));
    const res = await p.evaluate((c) => {
      const vis = (el) => {
        if (!el) return false;
        const st = getComputedStyle(el);
        if (st.display === 'none' || st.visibility === 'hidden') return false;
        const r = el.getBoundingClientRect();
        return r.width > 0 && r.height > 0;
      };
      const pick = (list) => list.find(vis) || null;
      const pwEl = c.pwSel ? document.querySelector(c.pwSel) : pick([...document.querySelectorAll('input[type="password"]')]);
      const subEl = c.submitSel ? document.querySelector(c.submitSel) : (
        document.getElementById('log.login') ||
        pick([...document.querySelectorAll('button[type="submit"], input[type="submit"], #loginBtn_row, button.btn_login, button[class*="login"], a[class*="login"]')])
      );
      if (subEl) subEl.click();
      else if (pwEl && pwEl.form) {
        if (typeof pwEl.form.requestSubmit === 'function') pwEl.form.requestSubmit();
        else pwEl.form.submit();
      }
      return { ok: true, beforeUrl: location.href, clickedSubmit: !!subEl };
    }, CFG);
    if (!res.clickedSubmit) await p.press('Enter').catch(() => {});
    await new Promise(r => setTimeout(r, 4500));
    await handleInsecureForm(p);
    return res;
  };

  const fillResult = await fillAndSubmit();
  if (!fillResult || !fillResult.ok) {
    password = '';
    // An identifier step the page itself refused is not "no fields here":
    // name it, so the caller looks at the account instead of the form.
    if (fillResult && fillResult.stage === 'identifier_submit_blocked') {
      writeState({ ok: false, status: 'identifier_step_failed', reason: fillResult.reason, stage: fillResult.stage, after: fillResult.after || null });
      console.log(JSON.stringify({ ok: false, status: 'identifier_step_failed', reason: fillResult.reason, stage: fillResult.stage,
        site: CFG.site, beforeUrl: sanitizeUrl(fillResult.beforeUrl || ''), after: fillResult.after || null }));
      return;
    }
    // No form to fill: the saved profile may already be signed in, which
    // is the state the chain should use before any sign-in. But a challenge
    // screen is not a session — the no-form branch must exclude captcha
    // and verify states explicitly, or a 2FA wall reads as signed in.
    const st = await p.evaluate(detectState).catch(() => null);
    const stillOnForm = !st || st.hasPasswordField || st.isCaptcha || st.isVerify
      || (st.authedSignal === false && /signin|ServiceLogin|identifier|passwd|로그인/i.test(String(st.url || '')));
    if (st && !stillOnForm && !afterProblem(st.url, CFG.site)) {
      writeState({ ok: true, status: 'already_signed_in', after: st });
      console.log(JSON.stringify({ ok: true, status: 'already_signed_in', site: CFG.site, after: pubAfter(st) }));
      return;
    }
    console.log(JSON.stringify({ ok: false, status: 'login_fields_not_found', fillResult, after: st ? pubAfter(st) : null }));
    return;
  }

  let after = await settleAfterSubmit(CFG.settleMs);
  // A submit can land on another host (SSO hop, hostile redirect). Nothing
  // more is typed until the page is back on the entry's site.
  const postIssue = afterProblem(after.url, CFG.site);
  if (postIssue && postIssue !== 'chrome_error' && postIssue !== 'blank_page') {
    password = '';
    writeState({ ok: false, status: 'origin_mismatch', reason: postIssue, after });
    console.log(JSON.stringify({ ok: false, status: 'origin_mismatch', reason: postIssue,
      site: CFG.site, beforeUrl: sanitizeUrl(fillResult.beforeUrl), after: pubAfter(after) }));
    return;
  }
  if ((after.isCaptcha || after.isVerify) && (CFG.absWaitAnswer || seededAnswer)) {
    let attempt = 1;
    const holdMs = holdOn(CFG.authHoldMs);
    const deadline = Date.now() + Math.min(CFG.waitTimeout * 1000, holdMs || CFG.waitTimeout * 1000);
    const answerLoop = async (kind) => {
      // kind: 'captcha' | 'verify' — loops while that state persists.
      while ((kind === 'captcha' ? after.isCaptcha : after.isVerify) && Date.now() < deadline) {
        const b64 = await p.screenshot();
        saveShot(b64);
        writeState({ ok: false, status: kind, attempt, screenshot: CFG.shotPath, after, next_action: 'human-answer', handoff_completed: false });
        let ans = takeAnswer();
        if (!ans && !CFG.absWaitAnswer) {
          // The one seeded code is spent and the challenge is still here:
          // waiting out the window would only delay the same verdict.
          holdOff();
          writeState({ ok: false, status: 'verification_rejected', screenshot: CFG.shotPath, after, next_action: 'human-answer', handoff_completed: false });
          console.log(JSON.stringify({ ok: false, status: 'verification_rejected', screenshot: CFG.shotPath, after: pubAfter(after), next_action: 'human-answer', handoff_completed: false }));
          return 'rejected';
        }
        while (!ans && Date.now() < deadline) {
          await new Promise(r => setTimeout(r, 500));
          ans = takeAnswer();
        }
        if (!ans) {
          holdOff();
          const tst = kind === 'captcha' ? 'captcha_timeout' : 'verify_timeout';
          writeState({ ok: false, status: tst, screenshot: CFG.shotPath, after, next_action: 'human-answer', handoff_completed: false });
          console.log(JSON.stringify({ ok: false, status: tst, screenshot: CFG.shotPath, after: pubAfter(after), next_action: 'human-answer', handoff_completed: false }));
          return 'timeout';
        }
        await submitCaptchaOnPage(p, ans);
        await handleInsecureForm(p);
        after = await settleAfterSubmit(CFG.settleMs);
        if ((after.isCaptcha || after.isVerify) && !seededAnswer && !CFG.absWaitAnswer) {
          holdOff();
          writeState({ ok: false, status: 'verification_rejected', screenshot: CFG.shotPath, after, next_action: 'human-answer', handoff_completed: false });
          console.log(JSON.stringify({ ok: false, status: 'verification_rejected', screenshot: CFG.shotPath, after: pubAfter(after), next_action: 'human-answer', handoff_completed: false }));
          return 'rejected';
        }
        const esc = afterProblem(after.url, CFG.site);
        if (esc && esc !== 'chrome_error' && esc !== 'blank_page') {
          holdOff();
          writeState({ ok: false, status: 'origin_mismatch', reason: esc, after });
          console.log(JSON.stringify({ ok: false, status: 'origin_mismatch', reason: esc, site: CFG.site, after: pubAfter(after) }));
          return 'escaped';
        }
        attempt += 1;
      }
      return 'done';
    };
    let loopRc = await answerLoop('captcha');
    if (loopRc !== 'done') { password = ''; return; }
    // A fresh password field with chp= is a re-auth request (Naver):
    // re-fill once, only on the entry's own host.
    if (after.hasPasswordField && /[?&]chp=/.test(after.url) && !originProblem(after.url, CFG.site)) {
      await fillAndSubmit();
      after = await settleAfterSubmit(CFG.settleMs);
    }
    loopRc = await answerLoop('verify');
    if (loopRc !== 'done') { password = ''; return; }
    holdOff();
    password = '';
    const ok = judgedLoggedIn(after);
    writeState({ ok, status: ok ? 'logged_in' : 'login_failed', after });
    console.log(JSON.stringify({ ok, status: ok ? 'logged_in' : 'login_failed', beforeUrl: sanitizeUrl(fillResult.beforeUrl), after: pubAfter(after) }));
    return;
  }
  password = '';
  if (after.isCaptcha || after.isVerify) {
    keepForCaptcha = true;
    // No answer channel in this run: hold the daemon open for the human
    // handoff (released by run.sh resume), or the idle stop kills the
    // kept session before --captcha-answer can reattach.
    holdOn(CFG.authHoldMs);
    const b64 = await p.screenshot();
    saveShot(b64);
    writeState({ ok: false, status: after.isCaptcha ? 'captcha' : 'verify', space: CFG.spaceName, screenshot: CFG.shotPath, after, next_action: 'captcha-answer', handoff_completed: false, auth_hold: true });
    console.log(JSON.stringify({ ok: false, status: after.isCaptcha ? 'captcha' : 'verify', space: CFG.spaceName, screenshot: CFG.shotPath, beforeUrl: sanitizeUrl(fillResult.beforeUrl), after: pubAfter(after), next_action: 'captcha-answer', handoff_completed: false, auth_hold: true }));
    return;
  }
  const ok = judgedLoggedIn(after);
  writeState({ ok, status: ok ? 'logged_in' : 'login_failed', after });
  console.log(JSON.stringify({ ok, status: ok ? 'logged_in' : 'login_failed', beforeUrl: sanitizeUrl(fillResult.beforeUrl), after: pubAfter(after) }));
} finally {
  if (!keepForCaptcha) await space.finish({ keep: [] }).catch(() => {});
}
`;

const sock = await tryConnect();
const exitCode = await new Promise((resolvePromise, reject) => {
  let buf = '';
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
      else if (m.type === 'done') { sock.end(); resolvePromise(m.code); }
    }
  });
  sock.on('error', reject);
  sock.write(JSON.stringify({ type: 'run', script: code }) + '\n');
});
process.exit(exitCode || 0);
