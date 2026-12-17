#!/usr/bin/env python3
"""socks5.py — minimal SOCKS5 proxy for the test suite (2026-12).

Usage: socks5.py <port> <logfile>
No authentication, CONNECT only, listens on 127.0.0.1. Each request is
logged as "domain <name> <port>" or "ipv4 <addr> <port>", so a test can see
whether the client sent the NAME (socks5h behaviour) or resolved it
locally first (socks5 behaviour). Names ending in .invalid resolve only
here, to 127.0.0.1 — the stand-in for a proxy that can reach names the
client's own resolver cannot. Names ending in .blocked.invalid are refused
with reply 2 ("connection not allowed by ruleset"): the stand-in for a
proxy whose rules block a domain (F-PROXY, 2026-12-17).
"""
import socket
import socketserver
import struct
import sys
import threading

PORT = int(sys.argv[1])
LOG = sys.argv[2]
LOCK = threading.Lock()


def log(line):
    with LOCK:
        with open(LOG, "a") as f:
            f.write(line + "\n")


def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("short read")
        buf += chunk
    return buf


def pipe(a, b):
    try:
        while True:
            data = a.recv(65536)
            if not data:
                break
            b.sendall(data)
    except OSError:
        pass
    finally:
        for s in (a, b):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


class H(socketserver.BaseRequestHandler):
    def handle(self):
        c = self.request
        try:
            ver, n = recv_exact(c, 2)
            if ver != 5:
                return
            recv_exact(c, n)
            c.sendall(b"\x05\x00")
            ver, cmd, _, atyp = recv_exact(c, 4)
            if atyp == 1:
                host = socket.inet_ntoa(recv_exact(c, 4))
                kind = "ipv4"
            elif atyp == 3:
                (ln,) = recv_exact(c, 1)
                host = recv_exact(c, ln).decode("ascii", "replace")
                kind = "domain"
            else:
                c.sendall(b"\x05\x08\x00\x01" + b"\x00" * 6)
                return
            (port,) = struct.unpack("!H", recv_exact(c, 2))
            log("%s %s %d" % (kind, host, port))
            if cmd != 1:
                c.sendall(b"\x05\x07\x00\x01" + b"\x00" * 6)
                return
            if host.endswith(".blocked.invalid"):
                c.sendall(b"\x05\x02\x00\x01" + b"\x00" * 6)
                return
            target = "127.0.0.1" if host.endswith(".invalid") else host
            try:
                up = socket.create_connection((target, port), timeout=5)
            except OSError:
                c.sendall(b"\x05\x05\x00\x01" + b"\x00" * 6)
                return
            c.sendall(b"\x05\x00\x00\x01" + b"\x00" * 6)
            t = threading.Thread(target=pipe, args=(up, c), daemon=True)
            t.start()
            pipe(c, up)
            t.join(5)
        except (OSError, ConnectionError, ValueError):
            pass


class S(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


S(("127.0.0.1", PORT), H).serve_forever()
