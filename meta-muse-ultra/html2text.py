#!/usr/bin/env python3
# meta-muse-ultra L0: HTML -> plain text (stdlib only, no external packages)
import sys, re
from html.parser import HTMLParser

class TextExtract(HTMLParser):
    SKIP = {"script", "style", "noscript", "svg", "head"}
    BLOCK = {"p", "div", "br", "li", "h1", "h2", "h3", "h4", "h5", "h6", "tr", "section", "article"}
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.parts = []
        self.skip_depth = 0
    def handle_starttag(self, tag, attrs):
        if tag in self.SKIP:
            self.skip_depth += 1
        if tag in self.BLOCK:
            self.parts.append("\n")
    def handle_endtag(self, tag):
        if tag in self.SKIP and self.skip_depth > 0:
            self.skip_depth -= 1
    def handle_data(self, data):
        if self.skip_depth == 0:
            self.parts.append(data)

# Decoding (2026-12 fix): the input is read as BYTES and decoded the way a
# browser would: BOM first, then the charset fetch.sh passes from the
# Content-Type header (--charset), then a <meta charset> in the first 4 KB,
# then UTF-8. Before this the bytes went through sys.stdin.read() with the
# locale codec: EUC-KR/Latin-1 pages came out as mojibake (or raised and
# became F-DETECT under a strict UTF-8 locale) and UTF-16 pages as garbage.
# --raw: the body is not HTML (text/plain, JSON, CSV, XML): decode only.
import codecs

# WHATWG label mapping for the labels that matter in practice: browsers
# decode these labels with the superset codec.
ALIASES = {
    "euc-kr": "cp949", "ks_c_5601-1987": "cp949", "ksc5601": "cp949", "korean": "cp949",
    "iso-8859-1": "cp1252", "latin1": "cp1252", "latin-1": "cp1252", "us-ascii": "cp1252",
    "ascii": "cp1252", "gb2312": "gb18030", "gbk": "gb18030", "shift_jis": "cp932",
    "sjis": "cp932", "x-sjis": "cp932", "windows-31j": "cp932",
}
BOMS = [
    (codecs.BOM_UTF8, "utf-8"),
    (codecs.BOM_UTF32_LE, "utf-32-le"), (codecs.BOM_UTF32_BE, "utf-32-be"),
    (codecs.BOM_UTF16_LE, "utf-16-le"), (codecs.BOM_UTF16_BE, "utf-16-be"),
]
META_RE = re.compile(rb"""<meta[^>]+charset\s*=\s*["']?\s*([A-Za-z0-9_.:-]+)""", re.I)


def norm_codec(label):
    if not label:
        return None
    label = label.strip().strip("\"'").lower()
    label = ALIASES.get(label, label)
    try:
        return codecs.lookup(label).name
    except LookupError:
        return None


def decode(data, header_charset):
    for bom, enc in BOMS:
        if data.startswith(bom):
            return data[len(bom):].decode(enc, errors="replace")
    enc = norm_codec(header_charset)
    if not enc:
        m = META_RE.search(data[:4096])
        enc = norm_codec(m.group(1).decode("ascii", "replace")) if m else None
        # a page that says utf-16 in a meta tag but has no BOM is ASCII-compatible
        if enc and enc.startswith("utf-16"):
            enc = "utf-8"
    if enc:
        return data.decode(enc, errors="replace")
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        return data.decode("utf-8", errors="replace")


def convert(data, charset, raw):
    html = decode(data, charset)
    if raw:
        return html.replace("\r\n", "\n").strip()
    p = TextExtract()
    try:
        p.feed(html)
    except Exception:
        pass
    text = "".join(p.parts)
    text = re.sub(r"[ \t]+", " ", text)
    text = re.sub(r"\n\s*\n+", "\n\n", text)
    lines = [ln.strip() for ln in text.splitlines()]
    return "\n".join(ln for ln in lines if ln)


def serve():
    # --serve (2026-12 round 3): one long-lived worker for fast.mjs, so a
    # read does not pay a python start (~20ms) for the same conversion.
    # Frame in: 4-byte big-endian header length, JSON header {"n", "charset",
    # "raw"}, then n body bytes. Frame out: 1 status byte (0 ok, 1 failed:
    # the same case where the one-shot run exits non-zero), 4-byte length,
    # UTF-8 text.
    import json, struct
    rd, wr = sys.stdin.buffer, sys.stdout.buffer
    def readn(n):
        buf = b""
        while len(buf) < n:
            chunk = rd.read(n - len(buf))
            if not chunk:
                raise EOFError
            buf += chunk
        return buf
    while True:
        try:
            hl = struct.unpack(">I", readn(4))[0]
            hdr = json.loads(readn(hl).decode("utf-8"))
            body = readn(int(hdr.get("n", 0)))
        except EOFError:
            return
        try:
            out, st = convert(body, hdr.get("charset"), bool(hdr.get("raw"))).encode("utf-8"), 0
        except Exception:
            out, st = b"", 1
        wr.write(bytes([st]) + struct.pack(">I", len(out)) + out)
        wr.flush()


def main():
    args = sys.argv[1:]
    if args == ["--serve"]:
        serve()
        return
    charset, raw = None, False
    while args:
        a = args.pop(0)
        if a == "--charset" and args:
            charset = args.pop(0)
        elif a == "--raw":
            raw = True
    text = convert(sys.stdin.buffer.read(), charset, raw)
    sys.stdout.buffer.write(text.encode("utf-8"))

if __name__ == "__main__":
    main()
