// fake-daemon.mjs — test double for cdp-client resend classification.
// Listens on the state dir's cdp-daemon.sock like the real daemon, but a
// "run" request is answered by destroying the socket after a short delay
// (long enough for the client's write to land): the classic response-lost
// shape. Probe connections (connect + close, no data) are ignored.
import { createServer } from 'node:net';
import { join } from 'node:path';
import { homedir } from 'node:os';
import { mkdirSync, rmSync } from 'node:fs';

const STATE_DIR = process.env.MUSE_ULTRA_STATE_DIR || join(homedir(), '.local', 'share', 'muse-ultra-browser');
mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 });
const SOCK = join(STATE_DIR, 'cdp-daemon.sock');
try { rmSync(SOCK); } catch {}
createServer((s) => {
  s.on('data', (chunk) => {
    if (String(chunk).includes('"type":"run"')) {
      setTimeout(() => s.destroy(), 80);
    }
  });
  s.on('error', () => {});
}).listen(SOCK);
