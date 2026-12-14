#!/usr/bin/env node
// api-server.mjs — Muse Ultra Browser local HTTP API (2026-12-01).
//
// A thin local API over the existing CLI surface, for other agents and
// programs on this machine that should drive Ultra without a shell:
//   GET  /v1/status        daemon status + queue depth
//   POST /v1/read   {url}  body text (always --fp; there is no off switch)
//   POST /v1/open   {url}  navigate + snapshot text
//   POST /v1/check  {url, target, off?, waitMs?}
//   POST /v1/run    {script}  raw daemon script (the -f escape hatch)
//   GET  /v1/jobs/<id>     async job state/result (POST with {async:true})
//
// Design rules (see ~/workspace/ultra-api-design-2026-12-01.md):
// - The daemon and its socket protocol are untouched. read/open/check
//   spawn run.sh (one implementation, same %%CHAIN%% verdicts); /run
//   pipes the script to cdp-client.mjs exactly like run.sh -f does.
// - Binds 127.0.0.1 only. Auth is an access key (X-API-Key header or
//   Authorization: Bearer) stored at <state dir>/api-key, mode 0600,
//   generated with --gen-key. The key value is never printed by the
//   server and never logged.
// - Credentials never transit this API: no vault endpoints, by design.
// - F-* verdict codes from the chain trailer pass through unchanged so
//   callers can apply chain fallback rules themselves.
import { createServer } from 'node:http';
import { spawn } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { randomBytes, timingSafeEqual } from 'node:crypto';
import { join } from 'node:path';
import { homedir } from 'node:os';

const HERE = new URL('.', import.meta.url).pathname;
const STATE_DIR = process.env.MUSE_ULTRA_STATE_DIR || join(homedir(), '.local', 'share', 'muse-ultra-browser');
const KEY_FILE = join(STATE_DIR, 'api-key');
const PORT = Number(process.env.UB_API_PORT || 18765);
const MAX_BODY = 512 * 1024;
const MAX_CONCURRENT = 2;
const DEFAULT_TIMEOUT_MS = 120000;

if (process.argv.includes('--gen-key')) {
  mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 });
  if (existsSync(KEY_FILE)) {
    console.log(`api-key exists: ${KEY_FILE}`);
  } else {
    writeFileSync(KEY_FILE, randomBytes(32).toString('hex') + '\n', { mode: 0o600 });
    console.log(`api-key created: ${KEY_FILE}`);
  }
  process.exit(0);
}

function loadKey() {
  try { return readFileSync(KEY_FILE, 'utf8').trim(); } catch { return ''; }
}
const API_KEY = loadKey();
if (!API_KEY) {
  console.error(`api-server: no access key at ${KEY_FILE} — run: node api-server.mjs --gen-key`);
  process.exit(1);
}
const KEY_BUF = Buffer.from(API_KEY);

function keyOk(req) {
  const given = req.headers['x-api-key'] || (req.headers.authorization || '').replace(/^Bearer\s+/i, '');
  if (!given) return false;
  const b = Buffer.from(String(given));
  return b.length === KEY_BUF.length && timingSafeEqual(b, KEY_BUF);
}

// --- tiny FIFO semaphore -------------------------------------------------
let inflight = 0;
const waiters = [];
function acquire() {
  if (inflight < MAX_CONCURRENT) { inflight++; return Promise.resolve(); }
  return new Promise(res => waiters.push(res));
}
function release() {
  const next = waiters.shift();
  if (next) next(); else inflight--;
}

// --- child process runner --------------------------------------------------
function runChild(argv, { input = null, timeoutMs = DEFAULT_TIMEOUT_MS } = {}) {
  return new Promise(resolve => {
    const t0 = Date.now();
    let out = '', err = '', timedOut = false;
    const child = spawn(argv[0], argv.slice(1), { cwd: HERE, env: process.env });
    const timer = setTimeout(() => { timedOut = true; try { child.kill('SIGKILL'); } catch {} }, timeoutMs);
    // whole characters only: `out += d` split multi-byte text at chunk edges
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    child.stdout.on('data', d => { out += d; });
    child.stderr.on('data', d => { err += d; });
    child.on('error', e => { clearTimeout(timer); resolve({ code: -1, out, err: String(e), ms: Date.now() - t0, timedOut }); });
    child.on('close', code => { clearTimeout(timer); resolve({ code, out, err, ms: Date.now() - t0, timedOut }); });
    if (input != null) child.stdin.end(input); else child.stdin.end();
  });
}

function parseTrailer(out) {
  const lines = out.split('\n');
  let idx = -1;
  for (let i = lines.length - 1; i >= 0; i--) if (lines[i].startsWith('%%CHAIN%%')) { idx = i; break; }
  if (idx < 0) return { fields: {}, body: out };
  const fields = {};
  for (const kv of lines[idx].slice('%%CHAIN%%'.length).trim().split(/\s+/)) {
    const eq = kv.indexOf('=');
    if (eq > 0) fields[kv.slice(0, eq)] = kv.slice(eq + 1);
  }
  const body = lines.slice(0, idx).join('\n').replace(/\n+$/, '');
  return { fields, body };
}

async function opChain(mode, args, timeoutMs) {
  const r = await runChild([join(HERE, 'run.sh'), mode, ...args], { timeoutMs });
  const { fields, body } = parseTrailer(r.out);
  if (r.timedOut) return { ok: false, code: 'F-TIMEOUT', detail: `exceeded ${timeoutMs}ms`, ms: r.ms };
  if (!fields.status) return { ok: false, code: 'F-API-OP', detail: (r.err || r.out || '').slice(0, 300), ms: r.ms };
  return {
    ok: fields.status === 'ok',
    code: fields.code && fields.code !== '-' ? fields.code : null,
    mode: fields.mode || mode,
    elapsed_s: fields.elapsed_s ? Number(fields.elapsed_s) : null,
    chars: fields.chars ? Number(fields.chars) : null,
    text: body,
    ms: r.ms,
  };
}

async function opRun(script, timeoutMs) {
  const r = await runChild(['node', join(HERE, 'cdp-client.mjs')], { input: script, timeoutMs });
  if (r.timedOut) return { ok: false, code: 'F-TIMEOUT', detail: `exceeded ${timeoutMs}ms`, ms: r.ms };
  return { ok: r.code === 0, code: r.code === 0 ? null : 'F-RUN', out: r.out, err: r.err.slice(0, 500), ms: r.ms };
}

async function opStatus() {
  const r = await runChild(['node', join(HERE, 'cdp-client.mjs'), '--status'], { timeoutMs: 10000 });
  let daemon = null;
  try { daemon = JSON.parse(r.out); } catch { daemon = { raw: r.out.slice(0, 300) }; }
  return { ok: true, daemon, queue: waiters.length, inflight };
}

// --- jobs ------------------------------------------------------------------
const jobs = new Map();
setInterval(() => {
  const cutoff = Date.now() - 3600000;
  for (const [id, j] of jobs) if (j.startedAt < cutoff) jobs.delete(id);
}, 600000).unref();

async function execute(kind, payload) {
  const timeoutMs = Math.min(Math.max(Number(payload.timeoutMs || DEFAULT_TIMEOUT_MS), 5000), 600000);
  await acquire();
  try {
    if (kind === 'read' || kind === 'open') return await opChain(kind, ['--fp', payload.url], timeoutMs);
    if (kind === 'check') {
      const args = [payload.url, payload.target];
      if (payload.off) args.push('--off');
      if (payload.waitMs != null) args.push('--wait-ms', String(payload.waitMs));
      return await opChain('check', args, timeoutMs);
    }
    if (kind === 'run') return await opRun(payload.script, timeoutMs);
    return { ok: false, code: 'F-API-KIND', detail: `unknown kind ${kind}` };
  } finally { release(); }
}

function validate(kind, p) {
  if (kind === 'read' || kind === 'open' || kind === 'check') {
    if (typeof p.url !== 'string' || !/^https?:\/\//.test(p.url)) return 'url must be an http(s) URL';
  }
  if (kind === 'check') {
    if (typeof p.target !== 'string' || !p.target) return 'target (ref|css) is required';
    if (p.waitMs != null && !/^\d+$/.test(String(p.waitMs))) return 'waitMs must be a non-negative integer';
  }
  if (kind === 'run') {
    if (typeof p.script !== 'string' || !p.script) return 'script is required';
    if (p.script.length > 256 * 1024) return 'script too large';
  }
  return null;
}

// --- HTTP ------------------------------------------------------------------
function send(res, status, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(status, { 'content-type': 'application/json', 'content-length': Buffer.byteLength(body) });
  res.end(body);
}

const server = createServer((req, res) => {
  const t0 = Date.now();
  const path = (req.url || '').split('?')[0];
  const done = (status, obj, codeForLog) => {
    console.error(`${new Date().toISOString()} ${req.method} ${path} -> ${status} ${codeForLog || ''} ${Date.now() - t0}ms`);
    send(res, status, obj);
  };
  if (!keyOk(req)) return done(401, { ok: false, code: 'F-API-AUTH', detail: 'missing or wrong access key' }, 'F-API-AUTH');

  if (req.method === 'GET' && path === '/v1/status') {
    opStatus().then(r => done(200, r, 'ok'), e => done(500, { ok: false, code: 'F-API', detail: String(e) }));
    return;
  }
  const jobMatch = path.match(/^\/v1\/jobs\/([a-z0-9]+)$/);
  if (req.method === 'GET' && jobMatch) {
    const j = jobs.get(jobMatch[1]);
    if (!j) return done(404, { ok: false, code: 'F-API-NOJOB' }, 'F-API-NOJOB');
    return done(200, { ok: true, state: j.state, result: j.result || null }, j.state);
  }
  const postMatch = path.match(/^\/v1\/(read|open|check|run)$/);
  if (req.method === 'POST' && postMatch) {
    const kind = postMatch[1];
    // Body as raw bytes (2026-12 fix). `body += d` decoded every chunk on
    // its own, so a multi-byte character split across two chunks became
    // U+FFFD (measured: a 180 KB Korean script came back corrupted), and the
    // size check counted characters, not bytes. An oversized body now gets
    // a 413 instead of a bare connection reset.
    const chunks = [];
    let size = 0;
    let tooBig = Number(req.headers['content-length'] || 0) > MAX_BODY;
    const refuse = () => done(413, { ok: false, code: 'F-API-SIZE', detail: `body over ${MAX_BODY} bytes` }, 'F-API-SIZE');
    req.on('data', d => {
      size += d.length;
      if (size > MAX_BODY) tooBig = true;
      if (!tooBig) { chunks.push(d); return; }
      chunks.length = 0;
      // Drain a moderately oversized body so the client reads the 413;
      // past 8x the limit stop reading and close after answering.
      if (size > 8 * MAX_BODY && !res.headersSent) {
        res.setHeader('connection', 'close');
        refuse();
        req.pause();
        res.on('finish', () => req.destroy());
      }
    });
    req.on('end', async () => {
      if (tooBig) { if (!res.headersSent) refuse(); return; }
      const body = Buffer.concat(chunks).toString('utf8');
      let payload;
      try { payload = JSON.parse(body || '{}'); } catch { return done(400, { ok: false, code: 'F-API-JSON', detail: 'body must be JSON' }, 'F-API-JSON'); }
      const bad = validate(kind, payload);
      if (bad) return done(400, { ok: false, code: 'F-API-ARG', detail: bad }, 'F-API-ARG');
      if (payload.async) {
        const id = randomBytes(6).toString('hex');
        const job = { state: 'running', result: null, startedAt: Date.now() };
        jobs.set(id, job);
        execute(kind, payload).then(r => { job.state = 'done'; job.result = r; }, e => { job.state = 'done'; job.result = { ok: false, code: 'F-API', detail: String(e) }; });
        return done(202, { ok: true, job: id }, 'queued');
      }
      try {
        const r = await execute(kind, payload);
        return done(200, r, r.code || 'ok');
      } catch (e) {
        return done(500, { ok: false, code: 'F-API', detail: String(e) }, 'F-API');
      }
    });
    return;
  }
  return done(404, { ok: false, code: 'F-API-404', detail: `no route ${req.method} ${path}` }, 'F-API-404');
});

server.listen(PORT, '127.0.0.1', () => {
  console.error(`api-server: listening on 127.0.0.1:${PORT} (state ${STATE_DIR})`);
});
for (const sig of ['SIGTERM', 'SIGINT']) process.on(sig, () => { server.close(() => process.exit(0)); setTimeout(() => process.exit(0), 3000).unref(); });
