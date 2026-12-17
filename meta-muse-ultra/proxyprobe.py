#!/usr/bin/env python3
# proxyprobe.py — ask the egress proxy whether it lets a host through
# (2026-12-17, for F-PROXY on the browser lanes).
# Usage: proxyprobe.py <proxy url> <target url> [timeout_s]
# Prints the proxy's answer to a tunnel request and nothing else:
#   http(s) proxy: the CONNECT status (200, 403, 407, 502 ...)
#   socks5/socks5h: socks5:<reply>  (0 = allowed, 2 = not allowed by ruleset)
# Prints nothing (exit 1) when the proxy cannot be asked: unreachable,
# no answer in time, an https:// proxy, socks4, a target this host bypasses.
# Only the tunnel is requested; it is closed as soon as the answer arrives,
# so no byte reaches the target site.
import base64, os, socket, struct, sys
from urllib.parse import unquote, urlparse


def bypassed(host):
    # Same NO_PROXY reading as curl: exact host or a dot-suffix; "*" = all.
    for e in (os.environ.get("no_proxy") or os.environ.get("NO_PROXY") or "").split(","):
        e = e.strip().lower().lstrip(".")
        if not e:
            continue
        if e == "*" or host == e or host.endswith("." + e):
            return True
    return False


def main():
    if len(sys.argv) < 3:
        return 1
    proxy, target = sys.argv[1], sys.argv[2]
    timeout = float(sys.argv[3]) if len(sys.argv) > 3 else 3.0
    p = urlparse(proxy if "://" in proxy else "http://" + proxy)
    t = urlparse(target)
    host = (t.hostname or "").lower()
    if not host or bypassed(host):
        return 1
    port = t.port or (443 if t.scheme == "https" else 80)
    scheme = (p.scheme or "http").lower()
    if not p.hostname:
        return 1
    pport = p.port or {"http": 80, "socks5": 1080, "socks5h": 1080}.get(scheme, 0)
    if scheme not in ("http", "socks5", "socks5h") or not pport:
        return 1
    try:
        s = socket.create_connection((p.hostname, pport), timeout=timeout)
    except OSError:
        return 1
    s.settimeout(timeout)
    try:
        if scheme == "http":
            hp = "[%s]:%d" % (host, port) if ":" in host else "%s:%d" % (host, port)
            req = "CONNECT %s HTTP/1.1\r\nHost: %s\r\n" % (hp, hp)
            if p.username:
                cred = "%s:%s" % (unquote(p.username), unquote(p.password or ""))
                req += "Proxy-Authorization: Basic %s\r\n" % base64.b64encode(cred.encode()).decode()
            s.sendall((req + "\r\n").encode())
            line = b""
            while not line.endswith(b"\n") and len(line) < 512:
                ch = s.recv(1)
                if not ch:
                    break
                line += ch
            parts = line.split()
            if len(parts) >= 2 and parts[0].startswith(b"HTTP/") and parts[1].isdigit():
                print(parts[1].decode())
                return 0
            return 1
        # socks5: no-auth or user/pass, CONNECT by name (the proxy resolves).
        methods = b"\x00\x02" if p.username else b"\x00"
        s.sendall(b"\x05" + bytes([len(methods)]) + methods)
        ver, m = s.recv(2)
        if ver != 5 or m == 0xFF:
            return 1
        if m == 2:
            u, pw = unquote(p.username or "").encode(), unquote(p.password or "").encode()
            s.sendall(b"\x01" + bytes([len(u)]) + u + bytes([len(pw)]) + pw)
            if s.recv(2)[1:2] != b"\x00":
                return 1
        hb = host.encode("idna")
        s.sendall(b"\x05\x01\x00\x03" + bytes([len(hb)]) + hb + struct.pack("!H", port))
        rep = s.recv(2)
        if len(rep) < 2:
            return 1
        print("socks5:%d" % rep[1])
        return 0
    except (OSError, ValueError, UnicodeError):
        return 1
    finally:
        try:
            s.close()
        except OSError:
            pass


sys.exit(main())
