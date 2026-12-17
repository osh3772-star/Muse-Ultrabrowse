// mock-client.mjs — test stand-in for cdp-client.mjs (2026-12).
// Runs the script run.sh generates against a fake page instead of
// Chromium, so the navigation-error and settle logic of run.sh can be
// tested on machines without a browser. Nothing here touches the network.
//   MOCK_NAV=ok|neterr|chromeerr   neterr: goto throws net_error and
//                                  Page.navigate answers errorText;
//                                  chromeerr: no error, but the page lands
//                                  on chrome-error://chromewebdata/
//   MOCK_RENDER_MS=<ms>            body is empty until this long after
//                                  navigation, then MOCK_TEXT appears
//   MOCK_STATUS=<n>                document HTTP status (default 200)
//   MOCK_NAV=fpblocked             the armed Fetch policy is asked about a
//                                  cross-host Document (a redirect target);
//                                  if it fails it, navigate answers
//                                  ERR_BLOCKED_BY_CLIENT (round 2)
//   MOCK_CTYPE=<mime>              document.contentType (default text/html)
//   MOCK_NAV=tunnel                Page.navigate answers
//                                  net::ERR_TUNNEL_CONNECTION_FAILED, what
//                                  Chrome reports when the proxy refuses
//                                  the CONNECT (2026-12-17, F-PROXY)
// Called with arguments (--stop, --ping ...) it does nothing and exits 0.
import { readFileSync } from 'node:fs';

if (process.argv.length > 2) process.exit(0);

const NAV = process.env.MOCK_NAV || 'ok';
const RENDER_MS = Number(process.env.MOCK_RENDER_MS || 0);
const STATUS = Number(process.env.MOCK_STATUS || 200);
const TEXT = process.env.MOCK_TEXT || ('Late rendered article text. '.repeat(20)).trim();
const ERRTEXT = NAV === 'tunnel' ? 'net::ERR_TUNNEL_CONNECTION_FAILED' : 'net::ERR_CONNECTION_REFUSED';
const CTYPE = process.env.MOCK_CTYPE || 'text/html';
let fetchPolicy = null;
const ERRPAGE = 'This site can’t be reached 127.0.0.1 refused to connect. Try: Checking the connection Checking the proxy and the firewall ERR_CONNECTION_REFUSED Reload Details';

let navAt = 0;
let href = 'about:blank';
const bodyText = () => {
  if (href.startsWith('chrome-error:')) return ERRPAGE;
  if (!navAt) return '';
  return Date.now() - navAt >= RENDER_MS ? TEXT : '';
};
globalThis.location = { get href() { return href; } };
globalThis.document = {
  get readyState() { return 'complete'; },
  get title() { return 'mock'; },
  get contentType() { return CTYPE; },
  get body() { return { get innerText() { return bodyText(); }, get textContent() { return bodyText(); } }; },
  querySelector() { return null; },
  querySelectorAll() { return []; },
};

function navigate(url) {
  navAt = Date.now();
  if (NAV === 'fpblocked' && fetchPolicy && fetchPolicy({ url: 'http://elsewhere.invalid/landing', method: 'GET', resourceType: 'Document', requestId: 'r1' }) === 'fail') {
    href = 'chrome-error://chromewebdata/';
    return { errorText: 'net::ERR_BLOCKED_BY_CLIENT' };
  }
  if (NAV === 'neterr' || NAV === 'tunnel' || NAV === 'chromeerr') { href = 'chrome-error://chromewebdata/'; return NAV === 'chromeerr' ? { frameId: 'f' } : { errorText: ERRTEXT }; }
  href = url;
  return { frameId: 'f' };
}

const page = {
  async cdp(method, params) {
    if (method === 'Page.navigate') return navigate(params.url);
    return {};
  },
  armFetch(policy) { fetchPolicy = policy; }, disarmFetch() { fetchPolicy = null; },
  async goto(url) {
    const r = navigate(url);
    if (r.errorText) throw new Error('net_error: ' + r.errorText + ' for ' + url);
  },
  async evaluate(fnOrExpr, arg) {
    if (typeof fnOrExpr === 'function') return fnOrExpr(arg);
    return (0, eval)(String(fnOrExpr));
  },
  async snapshot() {
    const t = bodyText();
    return 'RootWebArea "mock"\n' + (t ? '  StaticText "' + t.replace(/"/g, "'") + '"\n' : '');
  },
  async httpStatus() { return href.startsWith('chrome-error:') ? 0 : STATUS; },
};
const taskSpace = async () => ({ async newPage() { return page; }, async finish() {} });

const AsyncFunction = (async () => {}).constructor;
try {
  await new AsyncFunction('taskSpace', readFileSync(0, 'utf8'))(taskSpace);
  process.exit(0);
} catch (e) {
  process.stderr.write(String((e && e.message) || e) + '\n');
  process.exit(1);
}
