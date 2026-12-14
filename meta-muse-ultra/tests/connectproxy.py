# connectproxy.py — test stand-in for an allowlisting HTTP proxy (2026-12
# round 2). Answers every request, CONNECT included, with one fixed status
# and closes: 403 is a proxy refusing a host it does not allow, 407 one
# that wants credentials. Usage: python3 connectproxy.py <port> <status>
import socketserver, sys
PORT, STATUS = int(sys.argv[1]), int(sys.argv[2])
REASON = {403: "Forbidden", 407: "Proxy Authentication Required"}.get(STATUS, "Error")
class H(socketserver.StreamRequestHandler):
    def handle(self):
        while True:
            line = self.rfile.readline()
            if not line or line in (b"\r\n", b"\n"): break
        extra = b"Proxy-Authenticate: Basic realm=\"test\"\r\n" if STATUS == 407 else b""
        self.wfile.write(b"HTTP/1.1 %d %s\r\n%sContent-Length: 0\r\nConnection: close\r\n\r\n" % (STATUS, REASON.encode(), extra))
socketserver.ThreadingTCPServer.allow_reuse_address = True
socketserver.ThreadingTCPServer.daemon_threads = True
socketserver.ThreadingTCPServer(("127.0.0.1", PORT), H).serve_forever()
