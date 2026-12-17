#!/usr/bin/env node
// fast.mjs — resident read service (2026-12 round 3).
//
// Why: a `chain.sh read` call starts bash, ~10 python3 processes and curl
// before any byte of the page moves, and every curl opens a new TCP + TLS
// connection. Measured on a warm machine: 0.3s for a local page whose
// transfer takes 2ms, 0.85-1.0s for a GitHub page whose server answers in
// 40ms on a reused connection. This service stays up, keeps connections
// alive between reads, and keeps one html2text worker running.
//
// What it does per read (same contract as `chain.sh read <url>`):
//   - L0 in-process: a faithful port of fetch.sh (same UA and headers as
//     curl, redirects, Retry-After, rate windows, the same verdict codes
//     and thresholds), with html2text.py running as a long-lived worker so
//     the extracted text is byte-for-byte the same as fetch.sh's.
//   - L0 ok: answer here — body text then the `%%CHAIN%% final` line, exit 0.
//   - Anything else (L0 failed, the route cache says skip L0, a socks or
//     https proxy that this port does not speak): hand the read to
//     chain.sh, giving it this L0 result (UB_L0_PRESET) so the page is not
//     fetched twice. chain.sh then does exactly what it always does (L1,
//     vault login, route cache, verdicts).
//
// Interface: HTTP over the unix socket <state dir>/fast.sock (0600, owner
// only; no TCP port). fast.sh is the client:
//   GET  /read?url=<url>   body = chain output, header X-UB-Exit = exit code
//   GET  /l0?url=<url>     the L0 lane alone, fetch.sh's output format
//   GET  /status           JSON
//   POST /stop
// The service exits after UB_FAST_IDLE_SEC (1800) without a request;
// fast.sh starts it again on the next call.
import { createServer, request as httpRequest, Agent as HttpAgent } from 'node:http';
import { request as httpsRequest, Agent as HttpsAgent } from 'node:https';
import { connect as tlsConnect } from 'node:tls';
import { spawn, execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync, chmodSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { randomBytes } from 'node:crypto';

const HERE = new URL('.', import.meta.url).pathname;

// --- configuration: ub-config.sh is the one source of truth -------------
function loadConfig() {
  const keys = ['MUSE_ULTRA_STATE_DIR', 'UB_PROXY_FOR_CURL', 'L0_TIMEOUT', 'L0_MINCHARS',
    'UB_RATE_WINDOW_MS', 'UB_RATE_RETRY_MAX_MS', 'UB_RATE_WINDOW_WAIT_MS', 'UB_RATE_IGNORE_WINDOW',
    'UB_ROUTECACHE', 'LC_ALL', 'LC_CTYPE', 'LANG'];
  const script = `. "${HERE}ub-config.sh" >/dev/null 2>&1; for k in ${keys.join(' ')}; do printf '%s\\0%s\\0' "$k" "\${!k:-}"; done`;
  const out = execFileSync('bash', ['-c', script], { encoding: 'utf8' }).split('\0');
  const c = {};
  for (let i = 0; i + 1 < out.length; i += 2) c[out[i]] = out[i + 1];
  return c;
}
const CFG = loadConfig();
const STATE_DIR = CFG.MUSE_ULTRA_STATE_DIR;
const SOCK = join(STATE_DIR, 'fast.sock');
const PIDFILE = join(STATE_DIR, 'fast.pid');
const num = (v, d) => (/^\d+$/.test(String(v || '')) ? Number(v) : d);
const MAXTIME_MS = num(CFG.L0_TIMEOUT, 20) * 1000;
const MINCHARS = num(CFG.L0_MINCHARS, 100);
const RATE_WINDOW_MS = num(CFG.UB_RATE_WINDOW_MS, 15000);
const RATE_RETRY_MAX_MS = num(CFG.UB_RATE_RETRY_MAX_MS, 5000);
const RATE_WAIT_MS = num(CFG.UB_RATE_WINDOW_WAIT_MS, 5000);
const IDLE_MS = num(process.env.UB_FAST_IDLE_SEC, 1800) * 1000;
const UA = 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36';
// fetch.sh counts characters with `wc -m`, which counts bytes unless the
// locale is UTF-8. The thresholds (100 / 2000 / 2500) follow the same rule.
const LOC = CFG.LC_ALL || CFG.LC_CTYPE || CFG.LANG || '';
const UTF8_LOCALE = /utf-?8/i.test(LOC);
const charCount = (s) => (UTF8_LOCALE ? [...s].length : Buffer.byteLength(s, 'utf8'));

// --- proxy (curl -x semantics for an http:// proxy) ---------------------
const PROXY = CFG.UB_PROXY_FOR_CURL || '';
let proxy = null;           // {host, port, auth}
let proxyUnsupported = '';  // non-empty: hand L0 to fetch.sh
if (PROXY) {
  try {
    const u = new URL(PROXY.includes('://') ? PROXY : 'http://' + PROXY);
    if (u.protocol === 'http:') {
      proxy = { host: u.hostname, port: Number(u.port || 80), auth: '' };
      if (u.username) proxy.auth = 'Basic ' + Buffer.from(decodeURIComponent(u.username) + ':' + decodeURIComponent(u.password)).toString('base64');
    } else proxyUnsupported = u.protocol.replace(':', '');
  } catch { proxyUnsupported = 'unparsed'; }
}
// curl honours NO_PROXY/no_proxy even with -x.
const NO_PROXY = (process.env.no_proxy || process.env.NO_PROXY || '').split(',').map(s => s.trim().toLowerCase()).filter(Boolean);
function ipv4ToInt(ip) { const m = /^(\d+)\.(\d+)\.(\d+)\.(\d+)$/.exec(ip); return m ? ((+m[1] << 24) | (+m[2] << 16) | (+m[3] << 8) | +m[4]) >>> 0 : null; }
function bypassProxy(host) {
  host = host.toLowerCase().replace(/^\[|\]$/g, '');
  for (let e of NO_PROXY) {
    if (e === '*') return true;
    if (e.includes('/')) {
      const [net, bits] = e.split('/'); const a = ipv4ToInt(host), b = ipv4ToInt(net);
      if (a !== null && b !== null) { const m = bits === '0' ? 0 : (~0 << (32 - Number(bits))) >>> 0; if (((a & m) >>> 0) === ((b & m) >>> 0)) return true; }
      continue;
    }
    e = e.replace(/^\./, '');
    if (host === e || host.endsWith('.' + e)) return true;
  }
  return false;
}
// Keep-alive agents. For https through the proxy, the agent opens a CONNECT
// tunnel and keeps the TLS connection inside it alive, like a browser.
const directHttp = new HttpAgent({ keepAlive: true, maxSockets: 64 });
const directHttps = new HttpsAgent({ keepAlive: true, maxSockets: 64 });
class TunnelAgent extends HttpsAgent {
  createConnection(opts, cb) {
    const req = httpRequest({ host: proxy.host, port: proxy.port, method: 'CONNECT', path: `${opts.host}:${opts.port}`,
      headers: { host: `${opts.host}:${opts.port}`, ...(proxy.auth ? { 'proxy-authorization': proxy.auth } : {}) }, agent: false });
    req.once('connect', (res, socket) => {
      if (res.statusCode !== 200) { socket.destroy(); const e = new Error(`proxy CONNECT ${res.statusCode}`); e.code = 'EPROXY'; e.proxyStatus = res.statusCode; return cb(e); }
      const sni = /^[\d.]+$|:/.test(opts.host) ? undefined : (opts.servername || opts.host);
      const tls = tlsConnect({ socket, host: opts.host, servername: sni, ALPNProtocols: ['http/1.1'] });
      tls.once('secureConnect', () => cb(null, tls));
      tls.once('error', cb);
    });
    req.once('error', cb);
    req.end();
  }
}
const tunnelHttps = new TunnelAgent({ keepAlive: true, maxSockets: 64 });
const proxyHttp = new HttpAgent({ keepAlive: true, maxSockets: 64 });

// One HTTP exchange, no redirect handling. Resolves {status, headers, rawHeaders, body}.
function exchange(url, signal) {
  return new Promise((resolve, reject) => {
    const u = new URL(url);
    const useProxy = proxy && !bypassProxy(u.hostname);
    const headers = { 'user-agent': UA, accept: '*/*' };
    let req;
    if (u.protocol === 'https:') {
      const sni = /^[\d.]+$|:/.test(u.hostname) ? undefined : u.hostname.replace(/^\[|\]$/g, '');
      req = httpsRequest({ host: u.hostname.replace(/^\[|\]$/g, ''), port: u.port || 443, path: u.pathname + u.search, method: 'GET', headers, servername: sni,
        agent: useProxy ? tunnelHttps : directHttps, signal });
    } else if (useProxy) {
      // http:// target through an http proxy: absolute URI to the proxy, as curl -x does.
      req = httpRequest({ host: proxy.host, port: proxy.port, path: u.href.replace(/#.*$/, ''), method: 'GET',
        headers: { ...headers, host: u.host, ...(proxy.auth ? { 'proxy-authorization': proxy.auth } : {}) }, agent: proxyHttp, signal });
    } else {
      req = httpRequest({ host: u.hostname, port: u.port || 80, path: u.pathname + u.search, method: 'GET', headers, agent: directHttp, signal });
    }
    req.once('response', (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.once('end', () => resolve({ status: res.statusCode, headers: res.headers, rawHeaders: res.rawHeaders, body: Buffer.concat(chunks) }));
      res.once('error', reject);
    });
    req.once('error', reject);
    req.end();
  });
}

// curl -sS -L --max-time T: follow 3xx with Location (curl's default cap
// is 50 hops; error 47 beyond), one overall deadline. Every hop's headers
// are kept (fetch.sh reads its -D file, which holds all of them).
async function curlLike(url) {
  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(), MAXTIME_MS);
  const hops = [];
  let cur = url;
  try {
    for (let i = 0; i <= 50; i++) {
      const r = await exchange(cur, ac.signal);
      hops.push(r);
      const loc = r.headers.location;
      if (r.status >= 300 && r.status < 400 && loc) {
        if (i === 50) return { rc: 47 };
        cur = new URL(loc, cur).href;
        continue;
      }
      return { rc: 0, status: r.status, effUrl: cur, body: r.body, hops };
    }
    return { rc: 47 };
  } catch (e) {
    if (ac.signal.aborted) return { rc: 28, err: 'timeout' };
    // curl's exit 56 + %{http_connect}: the proxy answered CONNECT with an error.
    if (e && e.code === 'EPROXY') return { rc: 56, proxyStatus: e.proxyStatus, err: String(e.message) };
    return { rc: 7, err: String(e && e.message || e) };
  } finally { clearTimeout(timer); }
}
function lastHeader(hops, name) {
  let v = null;
  for (const h of hops) for (let i = 0; i + 1 < h.rawHeaders.length; i += 2) if (h.rawHeaders[i].toLowerCase() === name) v = h.rawHeaders[i + 1];
  return v;
}
function retryAfterMs(hops) {
  const v = lastHeader(hops, 'retry-after');
  if (v === null) return 0;
  const s = v.trim();
  if (/^\d+$/.test(s)) return Number(s) * 1000;
  const t = Date.parse(s);
  return Number.isNaN(t) ? 0 : Math.max(0, Math.floor(t - Date.now()));
}

// --- html2text worker pool (byte-identical text to fetch.sh) -----------
class H2T {
  constructor() { this.start(); }
  start() {
    this.p = spawn('python3', [join(HERE, 'html2text.py'), '--serve'], { stdio: ['pipe', 'pipe', 'ignore'] });
    this.buf = Buffer.alloc(0); this.q = []; this.busy = null;
    this.p.stdout.on('data', (d) => { this.buf = Buffer.concat([this.buf, d]); this.drain(); });
    this.p.once('exit', () => { const b = this.busy; this.busy = null; if (b) b.reject(new Error('worker exited')); for (const j of this.q) j.reject(new Error('worker exited')); this.q = []; this.dead = true; });
    this.p.stdin.on('error', () => {});
  }
  drain() {
    if (!this.busy || this.buf.length < 5) return;
    const n = this.buf.readUInt32BE(1);
    if (this.buf.length < 5 + n) return;
    const st = this.buf[0], text = this.buf.subarray(5, 5 + n).toString('utf8');
    this.buf = this.buf.subarray(5 + n);
    const b = this.busy; this.busy = null;
    st === 0 ? b.resolve(text) : b.reject(new Error('convert failed'));
    this.next();
  }
  next() {
    if (this.busy || !this.q.length) return;
    this.busy = this.q.shift();
    const hdr = Buffer.from(JSON.stringify({ n: this.busy.body.length, charset: this.busy.charset, raw: this.busy.raw }));
    const len = Buffer.alloc(4); len.writeUInt32BE(hdr.length);
    this.p.stdin.write(Buffer.concat([len, hdr, this.busy.body]));
  }
  convert(body, charset, raw) {
    if (this.dead) this.start();
    return new Promise((resolve, reject) => { this.q.push({ body, charset, raw, resolve, reject }); this.next(); });
  }
  get load() { return this.q.length + (this.busy ? 1 : 0); }
}
const POOL = Array.from({ length: Math.max(1, Math.min(4, Number(process.env.UB_FAST_WORKERS) || 2)) }, () => new H2T());
const h2t = (body, charset, raw) => POOL.reduce((a, b) => (b.load < a.load ? b : a)).convert(body, charset, raw);

// --- route cache / rate window: read here, written by their own tools ---
function routeGet(domain) {
  if (CFG.UB_ROUTECACHE === '0') return { l0: '-', l1: '-' };
  const TTL = { ok: 7 * 86400, 'F-IP': 7 * 86400, 'F-BOT': 7 * 86400, 'F-AUTH': 86400, 'F-NET': 60, 'F-PROXY': 60, 'F-TIMEOUT': 120 };
  try {
    const ent = JSON.parse(readFileSync(join(HERE, 'route-cache.json'), 'utf8'))[domain] || {};
    const now = Date.now() / 1000;
    const lane = (k) => {
      let it = ent[k];
      if (it !== undefined && (typeof it !== 'object' || it === null)) it = { v: it, ts: ent.ts || 0 }; // old flat format
      if (!it || typeof it !== 'object') return '-';
      return now - (it.ts || 0) > (TTL[it.v] ?? 300) ? '-' : (it.v ?? '-');
    };
    return { l0: lane('l0'), l1: lane('l1') };
  } catch { return { l0: '-', l1: '-' }; }
}
const routeTouched = new Map();
function routeSetOk(domain) {
  // chain.sh refreshes "l0 ok" on every L0 success; once a minute per
  // domain is enough to keep the 7-day entry fresh, and it runs after the
  // answer has gone out.
  const now = Date.now();
  if (now - (routeTouched.get(domain) || 0) < 60000) return;
  routeTouched.set(domain, now);
  spawn('python3', [join(HERE, 'routecache.py'), 'set', domain, 'l0', 'ok'], { stdio: 'ignore' }).on('error', () => {});
}
function rateRemain(host) {
  try {
    const until = JSON.parse(readFileSync(join(HERE, '.chain-state', 'rate-window.json'), 'utf8'))[host];
    return typeof until === 'number' && until > Date.now() ? Math.floor(until - Date.now()) : 0;
  } catch { return 0; }
}
function rateHas(host) {
  try { return Object.prototype.hasOwnProperty.call(JSON.parse(readFileSync(join(HERE, '.chain-state', 'rate-window.json'), 'utf8')), host); } catch { return false; }
}
// ratewin.py stays the only writer of the window store (it holds the lock).
const ratewin = (...args) => new Promise((resolve) => {
  const p = spawn('python3', [join(HERE, 'ratewin.py'), ...args.map(String)], { stdio: 'ignore' });
  p.once('close', resolve); p.once('error', resolve);
});

// --- L0: fetch.sh, in process ------------------------------------------
const BLOCK_RE = /attention required|sorry, you have been blocked|access denied|접속이 일시적으로 제한|접속이 제한되었습니다|비정상적인 접근이 감지/i;
const BOT_RE = /verify you are human|are you a robot|unusual traffic from your computer|just a moment|performing security verification|checking if the site connection is secure|verifying you are human|사람인지 확인하는 중|보안 확인 수행 중/i;
const RATE_RE = /too many requests|rate limit|rate limited|please slow down|slow down your requests|요청이 너무 많|잠시 후 다시 시도|アクセスが集中|リクエストが多すぎ|しばらくしてから/i;
const PW_RE = /type[ \t\n\r\f\v]*=[ \t\n\r\f\v]*["']?password/i;
const hostOf = (u) => { try { return new URL(u).hostname.toLowerCase().replace(/^\[|\]$/g, ''); } catch { return ''; } };

async function l0(url, t0) {
  let extra = '';
  let effUrl = '';
  const out = (status, code, chars, http, body = '') => {
    let landed = '';
    if (effUrl) { const a = hostOf(url), b = hostOf(effUrl); if (a && b && a !== b) landed = ` landed_elsewhere=1 from_host=${a} to_host=${b}`; }
    const el = ((performance.now() - t0) / 1000).toFixed(1);
    return { status, code, http, text: body, line: `%%CHAIN%% lane=L0 mode=read status=${status} code=${code} elapsed_s=${el} chars=${chars} http=${http}${extra}${landed}` };
  };
  if (!/^https?:\/\//.test(url)) return out('fail', 'F-SCHEME', 0, '000');
  const host = hostOf(url);
  if (host) {
    const remain = rateRemain(host);
    if (remain > 0) {
      if (remain <= RATE_WAIT_MS) { await new Promise(r => setTimeout(r, remain)); extra = ` rate_cooldown=1 wait_ms=${remain}`; }
      else if (CFG.UB_RATE_IGNORE_WINDOW === '1') extra = ` rate_window_ms=${remain} rate_window_ignored=1`;
      else { extra = ` rate_window_ms=${remain} not_sent=1`; return out('fail', 'F-RATE', 0, '000'); }
    }
  }
  let r = await curlLike(url);
  const noteRate = async (ms, raMs) => { if (host) await ratewin('note', host, ms); extra += ` rate_window=1 window_ms=${ms}`; if (raMs > 0) extra += ` retry_after_ms=${raMs} ra_src=header`; };
  // Same mapping as fetch.sh's fail_transport (ub_proxy_verdict): a 4xx
  // CONNECT answer is the proxy refusing (F-PROXY), 5xx is the proxy
  // failing upstream (F-NET); proxy_status= names it either way.
  const transport = (r) => {
    const ps = r.proxyStatus;
    if (ps >= 400 && ps < 500) { extra += ` proxy_status=${ps}`; return out('fail', 'F-PROXY', 0, '000'); }
    if (ps >= 500 && ps < 600) { extra += ` proxy_status=${ps}`; return out('fail', 'F-NET', 0, '000'); }
    return out('fail', r.rc === 28 ? 'F-TIMEOUT' : 'F-NET', 0, '000');
  };
  if (r.rc !== 0) return transport(r);
  effUrl = r.effUrl;
  let http = String(r.status);
  let raMs = retryAfterMs(r.hops);
  if (http === '407') { extra += ' proxy_status=407'; return out('fail', 'F-PROXY', 0, http); }
  if (http === '401') return out('fail', 'F-AUTH', 0, http);
  if (http === '403') return out('fail', 'F-IP', 0, http);
  if (['429', '408', '425'].includes(http)) {
    const win = raMs > 0 ? raMs : RATE_WINDOW_MS;
    await noteRate(win, raMs);
    if (raMs > 0 && raMs <= RATE_RETRY_MAX_MS) {
      const waitMs = raMs;
      await new Promise(res => setTimeout(res, raMs));
      r = await curlLike(url);
      extra += ` rate_retry=1 tries=2 wait_ms=${waitMs}`;
      if (r.rc !== 0) return transport(r);
      effUrl = r.effUrl; http = String(r.status); raMs = retryAfterMs(r.hops);
      if (['429', '408', '425'].includes(http)) return out('fail', 'F-RATE', 0, http);
      if (http === '401') return out('fail', 'F-AUTH', 0, http);
      if (http === '403') return out('fail', 'F-IP', 0, http);
    } else return out('fail', 'F-RATE', 0, http);
  }
  if (!/^[23]/.test(http)) return /^[45]\d\d$/.test(http) ? out('fail', 'F-HTTP', 0, http) : out('fail', 'F-NET', 0, http);
  const ctypeRaw = lastHeader(r.hops, 'content-type') || '';
  let mime = ctypeRaw.split(';')[0].trim().toLowerCase().replace(/[^a-z0-9.+/-]/g, '').slice(0, 80);
  const cm = /charset\s*=\s*["']?([A-Za-z0-9_.:-]+)/i.exec(ctypeRaw);
  const charset = cm ? cm[1] : null;
  if (!mime && r.body.subarray(0, 5).toString('latin1') === '%PDF-') mime = 'application/pdf';
  let raw = false;
  if (!mime || mime === 'text/html' || mime === 'application/xhtml+xml') raw = false;
  else if (/^text\//.test(mime) || /^application\/(json|[^/]*\+json|xml|[^/]*\+xml|javascript|x-javascript|ecmascript)$/.test(mime)) raw = true;
  else { extra += ` ctype=${mime}`; return out('fail', 'F-TYPE', 0, http); }
  let text;
  try { text = await h2t(r.body, charset, raw); } catch { return out('fail', 'F-DETECT', 0, http); }
  const chars = charCount(text);
  if (PW_RE.test(r.body.toString('latin1'))) {
    let effPath = ''; try { effPath = new URL(effUrl).pathname.toLowerCase(); } catch {}
    if (/login|signin|sign-in|sign_in/.test(effPath)) return out('fail', 'F-AUTH', chars, http);
    if (chars < 2000) return out('fail', 'F-AUTH', chars, http);
  }
  if (chars < 2500) {
    if (BLOCK_RE.test(text)) return out('fail', 'F-IP', chars, http);
    if (BOT_RE.test(text)) return out('fail', 'F-BOT', chars, http);
    if (RATE_RE.test(text)) { await noteRate(raMs > 0 ? raMs : RATE_WINDOW_MS, raMs); return out('fail', 'F-RATE', chars, http); }
  }
  if (chars < MINCHARS) return out('fail', 'F-EMPTY', chars, http);
  // fetch.sh clears the host's window on success; only a host that has an
  // entry needs the write (and the python start).
  if (host && rateHas(host)) await ratewin('ok', host);
  return out('ok', '-', chars, http, text + '\n');
}

// --- chain.sh hand-off ----------------------------------------------------
function runChain(url, startEpoch, presetText) {
  return new Promise((resolve) => {
    const env = { ...process.env, UB_CHAIN_START: startEpoch };
    let preset = '';
    if (presetText !== null) {
      preset = join(tmpdir(), `meta-muse-ultra-fast-l0-${process.pid}-${randomBytes(6).toString('hex')}.txt`);
      writeFileSync(preset, presetText, { mode: 0o600 });
      env.UB_L0_PRESET = preset;
    }
    const ch = spawn(join(HERE, 'chain.sh'), ['read', url], { cwd: HERE, env, stdio: ['ignore', 'pipe', 'ignore'] });
    const chunks = [];
    ch.stdout.on('data', (d) => chunks.push(d));
    ch.once('close', (code) => { if (preset) rmSync(preset, { force: true }); resolve({ code: code ?? 1, out: Buffer.concat(chunks) }); });
    ch.once('error', () => { if (preset) rmSync(preset, { force: true }); resolve({ code: 3, out: Buffer.from('%%CHAIN%% final lane=L0 status=fail code=F-SETUP path=fast:chain-spawn elapsed_s=0.0 next_action=L2 handoff_completed=false\n') }); });
  });
}

function runFetch(url) {
  return new Promise((resolve) => {
    const ch = spawn(join(HERE, 'fetch.sh'), [url], { cwd: HERE, env: process.env, stdio: ['ignore', 'pipe', 'ignore'] });
    const chunks = [];
    ch.stdout.on('data', (d) => chunks.push(d));
    ch.once('close', (code) => resolve({ code: code ?? 1, out: Buffer.concat(chunks) }));
    ch.once('error', () => resolve({ code: 1, out: Buffer.from('%%CHAIN%% lane=L0 status=fail code=F-SETUP elapsed_s=0.0 chars=0 http=000\n') }));
  });
}

async function read(url) {
  const t0 = performance.now();
  const startEpoch = (Date.now() / 1000).toFixed(6);
  const domain = hostOf(url) || url.toLowerCase();
  const rc = routeGet(domain);
  // chain.sh's own decisions that this service does not repeat: L0 skipped
  // by the route cache, or a proxy kind this port does not speak.
  // A URL with user:password@ makes curl send Basic auth; left to fetch.sh.
  let withUser = false; try { withUser = !!new URL(url).username; } catch {}
  if ((rc.l0 !== '-' && rc.l0 !== 'ok') || proxyUnsupported || withUser) return runChain(url, startEpoch, null);
  const r = await l0(url, t0);
  if (r.status === 'ok') {
    routeSetOk(domain);
    const el = ((performance.now() - t0) / 1000).toFixed(1);
    return { code: 0, out: Buffer.from(r.text + `%%CHAIN%% final lane=L0 status=ok code=- path=L0:ok elapsed_s=${el}\n`) };
  }
  return runChain(url, startEpoch, r.text + r.line + '\n');
}

// --- server ---------------------------------------------------------------
mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 });
// One service per state dir: a live socket means another one is serving.
await new Promise((resolve) => {
  if (!existsSync(SOCK)) return resolve();
  const probe = httpRequest({ socketPath: SOCK, path: '/status', timeout: 1000 }, (res) => { res.resume(); console.error('fast: already running'); process.exit(0); });
  probe.once('error', () => { rmSync(SOCK, { force: true }); resolve(); });
  probe.once('timeout', () => { probe.destroy(); rmSync(SOCK, { force: true }); resolve(); });
  probe.end();
});
let lastUse = Date.now(), served = 0, inflight = 0;
const started = Date.now();
const server = createServer(async (req, res) => {
  lastUse = Date.now();
  const u = new URL(req.url, 'http://ub');
  if (u.pathname === '/status') {
    res.setHeader('content-type', 'application/json');
    return res.end(JSON.stringify({ fast: 'up', pid: process.pid, served, inflight, uptime_s: Math.round((Date.now() - started) / 1000), proxy: proxy ? 'http' : (proxyUnsupported || 'none'), workers: POOL.length }) + '\n');
  }
  if (u.pathname === '/stop' && req.method === 'POST') { res.end('stopping\n'); return shutdown(); }
  if (u.pathname === '/l0') {
    // The L0 lane alone, in fetch.sh's own output format (text + lane
    // line). For tests and comparison; reads go through /read.
    const url = u.searchParams.get('url') || '';
    if (!url || url.startsWith('-')) { res.statusCode = 400; res.setHeader('x-ub-exit', '2'); return res.end('fast: url required (and must not start with -)\n'); }
    inflight++;
    try {
      let withUser = false; try { withUser = !!new URL(url).username; } catch {}
      if (proxyUnsupported || withUser) {
        // Same hand-off as /read: fetch.sh itself, for what this port skips.
        const r = await runFetch(url);
        res.setHeader('x-ub-exit', String(r.code));
        res.end(r.out);
      } else {
        const r = await l0(url, performance.now());
        res.setHeader('x-ub-exit', r.status === 'ok' ? '0' : '1');
        res.end(r.text + r.line + '\n');
      }
    } finally { inflight--; lastUse = Date.now(); }
    return;
  }
  if (u.pathname === '/read') {
    const url = u.searchParams.get('url') || '';
    if (!url || url.startsWith('-')) { res.statusCode = 400; res.setHeader('x-ub-exit', '2'); return res.end('fast: url required (and must not start with -)\n'); }
    inflight++;
    try {
      const r = await read(url);
      served++;
      res.setHeader('x-ub-exit', String(r.code));
      res.setHeader('content-type', 'text/plain; charset=utf-8');
      res.end(r.out);
    } catch (e) {
      res.setHeader('x-ub-exit', '3');
      res.end(`%%CHAIN%% final lane=L0 status=fail code=F-SETUP path=fast:error elapsed_s=0.0 next_action=L2 handoff_completed=false\n`);
    } finally { inflight--; lastUse = Date.now(); }
    return;
  }
  res.statusCode = 404; res.end('not found\n');
});
function shutdown() {
  server.close();
  rmSync(SOCK, { force: true });
  try { if (readFileSync(PIDFILE, 'utf8').trim() === String(process.pid)) rmSync(PIDFILE, { force: true }); } catch {}
  for (const w of POOL) { try { w.p.kill(); } catch {} }
  setTimeout(() => process.exit(0), 50);
}
process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);
const oldMask = process.umask(0o177);
server.listen(SOCK, () => {
  process.umask(oldMask);
  try { chmodSync(SOCK, 0o600); } catch {}
  writeFileSync(PIDFILE, String(process.pid) + '\n');
  console.error(`fast: serving on ${SOCK} (proxy: ${proxy ? 'http' : proxyUnsupported || 'none'})`);
});
setInterval(() => { if (inflight === 0 && Date.now() - lastUse > IDLE_MS) shutdown(); }, Math.min(30000, IDLE_MS)).unref();
