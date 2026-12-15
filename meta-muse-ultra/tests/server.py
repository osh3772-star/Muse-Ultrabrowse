#!/usr/bin/env python3
import http.server, socketserver, time

LONG = ("Cloudflare errors explained: an Access Denied page appears when a rule blocks a request. "
        "A visitor may see 'Attention Required' or a challenge that asks 'verify you are human'. "
        "The phrase 'Just a moment' is the title of the interstitial. Site owners should check "
        "firewall events, bot fight mode and rate limiting rules before changing DNS settings. ") * 12
PUB = ("Welcome to our public documentation portal. Read guides, release notes and API references. "
       "All articles are public and no account is required to read them. ") * 20

LOGIN_FORM = ('<form id="lf"><input type="text" id="uid"><input type="password" id="upw">'
              '<button type="submit">로그인</button></form>')
# Late-rendering pages (2026-12): the body stays empty until a timer fills
# it, like an SPA that hydrates after its load event.
LATE = ("<html><head><title>Late</title></head><body><div id='app'></div><script>"
        "setTimeout(function(){document.getElementById('app').textContent=%r;}, %d);"
        "</script></body></html>")
PAGES = {
 "/late900": (200, LATE % (PUB, 900)),
 "/late1500": (200, LATE % (PUB, 1500)),
 "/late3000": (200, LATE % (PUB, 3000)),
 "/vaultok": (200, "<html><head><title>OK</title></head><body><h1>Welcome tester</h1><p>You are logged in.</p></body></html>"),
 "/vaultlogin": (200, "<html><head><title>Sign in</title></head><body><h1>Sign in</h1>" + LOGIN_FORM +
   "<script>document.getElementById('lf').addEventListener('submit',function(e){e.preventDefault();"
   "var u=document.getElementById('uid').value,p=document.getElementById('upw').value;"
   "if(u==='tester'&&p==='pw-1234'){location.href='/vaultok';}"
   "else{document.body.insertAdjacentHTML('beforeend','<p>login failed</p>');}});</script></body></html>"),
 "/vaultcaptcha": (200, "<html><head><title>Sign in</title></head><body><h1>Sign in</h1>" + LOGIN_FORM +
   '<div id="cap" style="display:none"><p>보안문자 입력</p><input type="text" id="captcha"><button id="capgo" type="button">확인</button></div>'
   "<script>var lf=document.getElementById('lf');lf.addEventListener('submit',function(e){e.preventDefault();"
   "var u=document.getElementById('uid').value,p=document.getElementById('upw').value;"
   "if(u==='tester'&&p==='pw-1234'){lf.style.display='none';document.getElementById('cap').style.display='block';}"
   "else{document.body.insertAdjacentHTML('beforeend','<p>login failed</p>');}});"
   "document.getElementById('capgo').addEventListener('click',function(){"
   "if(document.getElementById('captcha').value==='AB12'){location.href='/vaultok';}"
   "else{document.body.insertAdjacentHTML('beforeend','<p>wrong captcha</p>');}});</script></body></html>"),
 "/vault2step": (200, "<html><head><title>Sign in</title></head><body><h1>Sign in</h1>"
   '<form id="idf"><input type="text" id="uid"><button type="submit">다음</button></form>'
   '<div id="pwstep" style="display:none"><form id="pwf"><input type="password" id="upw"><button type="submit">로그인</button></form></div>'
   "<script>document.getElementById('idf').addEventListener('submit',function(e){e.preventDefault();"
   "if(document.getElementById('uid').value==='tester'){document.getElementById('idf').style.display='none';document.getElementById('pwstep').style.display='block';}"
   "else{document.body.insertAdjacentHTML('beforeend','<p>unknown id</p>');}});"
   "document.getElementById('pwf').addEventListener('submit',function(e){e.preventDefault();"
   "if(document.getElementById('upw').value==='pw-1234'){location.href='/vaultok';}"
   "else{document.body.insertAdjacentHTML('beforeend','<p>login failed</p>');}});</script></body></html>"),
 "/vaultotp": (200, "<html><head><title>Sign in</title></head><body><h1>Sign in</h1>" + LOGIN_FORM +
   '<div id="vfy" style="display:none"><p>인증번호를 입력하세요</p><input type="text" id="code"><button id="vfygo" type="button">확인</button></div>'
   "<script>var lf=document.getElementById('lf');lf.addEventListener('submit',function(e){e.preventDefault();"
   "var u=document.getElementById('uid').value,p=document.getElementById('upw').value;"
   "if(u==='tester'&&p==='pw-1234'){lf.style.display='none';document.getElementById('vfy').style.display='block';}"
   "else{document.body.insertAdjacentHTML('beforeend','<p>login failed</p>');}});"
   "document.getElementById('vfygo').addEventListener('click',function(){"
   "if(document.getElementById('code').value==='424242'){location.href='/vaultok';}"
   "else{document.body.insertAdjacentHTML('beforeend','<p>wrong code</p>');}});</script></body></html>"),
 "/vaulthome": (200, '<html><head><title>Dashboard</title></head><body><h1>Dashboard</h1><p>Your account overview.</p><a href="/logout">로그아웃</a></body></html>'),
 "/cookielogin": (200, "<html><head><title>Sign in</title></head><body><h1>Sign in</h1>" + LOGIN_FORM +
   "<script>if(document.cookie.indexOf('session=tester')>=0){document.body.innerHTML='<h1>Welcome tester</h1><p>You are logged in.</p><a href=\"/logout\">로그아웃</a>';}"
   "else{document.getElementById('lf').addEventListener('submit',function(e){e.preventDefault();"
   "var u=document.getElementById('uid').value,p=document.getElementById('upw').value;"
   "if(u==='tester'&&p==='pw-1234'){document.cookie='session=tester; path=/';location.href='/cookielogin';}"
   "else{document.body.insertAdjacentHTML('beforeend','<p>login failed</p>');}});}</script></body></html>"),
 "/guardpage": (200, '<html><head><title>Guard</title></head><body><input type="text" id="q"><input type="password" id="gpw"></body></html>'),
 "/longdoc": (200, f"<html><head><title>Understanding Cloudflare errors</title></head><body><h1>Error guide</h1><p>{LONG}</p></body></html>"),
 "/challenge": (200, "<html><head><title>Just a moment...</title></head><body><h1>Just a moment...</h1><p>Verifying you are human. This may take a few seconds. Please enable JavaScript and cookies to continue. Your browser will redirect you automatically once the verification is complete. Ray ID: abc123</p></body></html>"),
 "/login": (200, '<html><head><title>Sign in</title></head><body><h1>Sign in</h1><form action="/login" method="post"><input type="text" name="id"><input type = "password" name="pw"><button>Log in</button></form><p>Please sign in to continue to your account dashboard. Members can view orders, invoices, saved addresses, payment methods and subscription settings after authentication. New here? Create an account instead.</p></body></html>'),
 "/public": (200, f'<html><head><title>Docs</title></head><body><nav><a href="/login">Login</a></nav><p>{PUB}</p></body></html>'),
 "/401": (401, "<html><body><h1>Authentication required</h1></body></html>"),
 "/tiny": (200, "<html><head><title>Tiny</title></head><body><p>Hi.</p></body></html>"),
 "/gone404": (404, "<html><head><title>Not found</title></head><body><h1>The document is gone</h1><p>" +
   ("The page you requested has been moved or removed from this catalogue. "
    "Browse the release notes, guides and API references from the main index instead. " * 8) + "</p></body></html>"),
 "/403": (403, "<html><body><h1>Forbidden</h1></body></html>"),
 "/throttle": (200, "<html><head><title>Too many requests</title></head><body><p>Too many requests. Please slow down and try again shortly.</p></body></html>"),
 "/dialog": (200, "<html><head><title>Dialog</title></head><body><button id=\"ask\" onclick=\"var r = confirm('Proceed?'); document.getElementById('marker').textContent = 'answer-' + r;\">Ask me</button><div id=\"marker\">pending</div></body></html>"),
 "/typepage": (200, "<html><head><title>Type</title></head><body><input id=\"short\" type=\"text\" maxlength=\"5\" placeholder=\"shortcode\"><input id=\"plain\" type=\"text\" placeholder=\"plainfield\"></body></html>"),
 "/editpage": (200, "<html><head><title>Edit</title></head><body>"
   "<input type=\"text\" id=\"dis\" disabled><input type=\"text\" id=\"ro\" readonly>"
   "<input type=\"checkbox\" id=\"cbx\"><select id=\"sel\"><option>a</option></select>"
   "<div id=\"ce\" contenteditable=\"true\" style=\"min-height:20px\"></div>"
   "<a id=\"longlink\" href=\"http://127.0.0.1/p?" + "x" * 400 + "\">long</a>"
   "</body></html>"),
 "/checkpage": (200, "<html><head><title>Check</title></head><body>"
   "<input type=\"checkbox\" id=\"cb1\"><input type=\"checkbox\" id=\"cb2\" checked>"
   "<input type=\"radio\" name=\"r\" id=\"r1\"><input type=\"radio\" name=\"r\" id=\"r2\" checked>"
   "<input type=\"checkbox\" id=\"cbd\" disabled>"
   "<div role=\"switch\" id=\"sw\" aria-checked=\"false\" tabindex=\"0\" onclick=\"this.setAttribute('aria-checked', this.getAttribute('aria-checked')==='true'?'false':'true')\">sw</div>"
   "<label id=\"lab\"><input type=\"checkbox\" id=\"cbl\">wrapped</label>"
   "</body></html>"),
}
# Raw-bytes routes (2026-12 fixes): charset decoding, non-text bodies and
# error statuses. Each is (status, content-type or None, body bytes).
import codecs, json
KO = "한국어 문서 본문입니다. " * 20
RAW = {
 "/euckr": (200, "text/html; charset=EUC-KR", ("<html><body><p>" + KO + "</p></body></html>").encode("euc-kr")),
 "/eucmeta": (200, "text/html", ('<html><head><meta charset="euc-kr"><title>m</title></head><body><p>메타 선언 문서입니다. ' + KO + "</p></body></html>").encode("euc-kr")),
 "/utf16": (200, "text/html", codecs.BOM_UTF16_LE + ("<html><body><p>UTF-16 문서입니다. " + KO + "</p></body></html>").encode("utf-16-le")),
 "/doc.pdf": (200, "application/pdf", b"%PDF-1.4\n" + b"\x00\x01\xffbinary-stream " * 40),
 "/notype": (200, None, b"%PDF-1.4\n" + b"\x00\x01\xffbinary-stream " * 40),
 "/data.json": (200, "application/json; charset=utf-8", json.dumps({"tag": "<b>x</b>", "note": "JSON 본문 " * 30}, ensure_ascii=False).encode("utf-8")),
 "/e500": (500, "text/html; charset=utf-8", b"<html><body><h1>Internal error</h1></body></html>"),
}
HITS = {}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/redir":
            host = self.headers.get("Host", "127.0.0.1:8937")
            port = host.rsplit(":", 1)[-1] if ":" in host else "8937"
            self.send_response(302); self.send_header("Location", f"http://127.0.0.1:{port}/public")
            self.send_header("Content-Length", "0"); self.end_headers(); return
        # Speed round 3 (2026-12): /hangimg has full text but an image that
        # never finishes, so the load event waits ~10s; an early read must not.
        # /stream sends ~2000 chars, pauses 1.5s mid-body, then the tail; a
        # read must still include the tail (the quiet guard).
        if self.path == "/hangimg":
            b = ('<html><head><title>Hang</title></head><body><p>' + PUB +
                 '</p><img src="/slowpixel"></body></html>').encode()
            self.send_response(200); self.send_header("Content-Type","text/html; charset=utf-8")
            self.send_header("Content-Length",str(len(b))); self.end_headers(); self.wfile.write(b); return
        if self.path == "/slowpixel":
            time.sleep(10)
            try:
                self.send_response(404); self.send_header("Content-Length","0"); self.end_headers()
            except Exception: pass
            return
        if self.path == "/stream":
            head = ('<html><head><title>Stream</title></head><body><p>' + PUB + '</p>').encode()
            tail = b'<p>STREAM-TAIL-MARKER the rest of the document arrived later.</p></body></html>'
            self.send_response(200); self.send_header("Content-Type","text/html; charset=utf-8")
            self.send_header("Content-Length",str(len(head)+len(tail))); self.end_headers()
            self.wfile.write(head); self.wfile.flush(); time.sleep(1.5)
            try: self.wfile.write(tail)
            except Exception: pass
            return
        if self.path == "/ratelimit":
            HITS["ratelimit"] = HITS.get("ratelimit", 0) + 1
            if HITS["ratelimit"] == 1:
                b = b"<html><body><p>Too many requests</p></body></html>"
                self.send_response(429); self.send_header("Content-Type","text/html; charset=utf-8")
                self.send_header("Retry-After","1"); self.send_header("Content-Length",str(len(b))); self.end_headers()
                self.wfile.write(b); return
            code, body = 200, f'<html><head><title>Docs</title></head><body><p>{PUB}</p></body></html>'
            b = body.encode()
            self.send_response(code); self.send_header("Content-Type","text/html; charset=utf-8"); self.send_header("Content-Length",str(len(b))); self.end_headers()
            self.wfile.write(b); return
        if self.path in RAW:
            code, ctype, b = RAW[self.path]
            self.send_response(code)
            if ctype: self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(b))); self.end_headers()
            self.wfile.write(b); return
        code, body = PAGES.get(self.path, (404, "<html><body>not found</body></html>"))
        b = body.encode()
        self.send_response(code); self.send_header("Content-Type","text/html; charset=utf-8"); self.send_header("Content-Length",str(len(b))); self.end_headers()
        self.wfile.write(b)
    def log_message(self, *a): pass
socketserver.ThreadingTCPServer.daemon_threads = True
socketserver.ThreadingTCPServer.allow_reuse_address = True
# Threaded on purpose: a single-threaded server serializes connections,
# and a browser's pooled/preconnect sockets can park it — redirect
# reads then hang for reasons that look exactly like a browser defect
# (the 2026-11-30 "cross-site wedge" was this, not the daemon).
socketserver.ThreadingTCPServer(("127.0.0.1", 8937), H).serve_forever()
