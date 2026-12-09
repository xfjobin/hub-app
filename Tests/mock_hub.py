"""A stand-in Hub server for the simulator tests: a copy of the real Hub page
(fixtures/hub/index.html, from calendar-mcp's hub_static/) with a 45-second test episode. Serves byte ranges like the real server, and prints the
page's "App debug" notes (audio state over time) so the CI log shows whether playback advances.

Usage: python3 mock_hub.py <port>   ->   http://127.0.0.1:<port>/hub/<TOKEN>/
"""
import http.server
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
STATIC = os.environ.get("MOCK_STATIC") or os.path.join(HERE, "fixtures", "hub")
TOKEN = "test" + "0" * 36
MP3 = os.path.join(HERE, "fixtures", "test.mp3")
VTT = os.path.join(HERE, "fixtures", "test.vtt")
EP = {"id": "2026-12-09", "title": "Brief test", "published": "2026-12-09T05:00:00-05:00",
      "seconds": 45, "bytes": os.path.getsize(MP3), "vtt": True}
NOTES = {}


class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *a):
        sys.stderr.write("[mock] " + (fmt % a) + "\n")

    def out(self, code, body, ct, extra=None, head=False):
        self.send_response(code)
        self.send_header("Content-Type", ct)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if not head:
            self.wfile.write(body)

    def file(self, path, ct, head=False):
        data = open(path, "rb").read()
        rng = self.headers.get("Range")
        m = re.match(r"bytes=(\d*)-(\d*)", rng or "")
        if m:
            a = int(m.group(1)) if m.group(1) else len(data) - int(m.group(2))
            b = int(m.group(2)) if m.group(1) and m.group(2) else len(data) - 1
            b = min(b, len(data) - 1)
            return self.out(206, data[a:b + 1], ct, {"Accept-Ranges": "bytes",
                            "Content-Range": f"bytes {a}-{b}/{len(data)}"}, head)
        return self.out(200, data, ct, {"Accept-Ranges": "bytes"}, head)

    def route(self, head=False):
        p = self.path.split("?")[0]
        base = f"/hub/{TOKEN}/"
        if p == base:
            return self.out(200, open(os.path.join(STATIC, "index.html"), "rb").read(), "text/html", head=head)
        if p == base + "sw.js":
            return self.out(200, open(os.path.join(STATIC, "sw.js"), "rb").read(), "text/javascript", head=head)
        if p.startswith(base + "ep/") and p.endswith(".mp3"):
            return self.file(MP3, "audio/mpeg", head)
        if p.startswith(base + "ep/") and p.endswith(".vtt"):
            return self.file(VTT, "text/vtt", head)
        if p.startswith(base):
            return self.out(404, b"not found", "text/plain", head=head)
        if p == "/api/hub/state":
            return self.json({"episodes": [EP], "notes": [], "files": [], "projects": [], "target": 40,
                              "now": "2026-12-09T06:00:00-05:00"})
        if p.startswith("/api/hub/episodes"):
            return self.json(dict(EP, text="Test episode.") if p.count("/") > 3 else [EP])
        if p.startswith("/api/hub/"):
            return self.json({})
        return self.out(404, b"not found", "text/plain", head=head)

    def json(self, d):
        self.out(200, json.dumps(d).encode(), "application/json", {"Cache-Control": "no-store"})

    def do_GET(self):
        self.route()

    def do_HEAD(self):
        self.route(head=True)

    def do_POST(self):
        self.note()

    def do_PUT(self):
        self.note()

    def note(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(n) or b"{}")
        nid = self.path.rstrip("/").split("/")[-1] if self.command == "PUT" else "n1"
        NOTES[nid] = body
        with open(os.path.join(HERE, "app-debug.txt"), "w") as f:
            f.write(body.get("body", ""))
        self.json({"id": nid, **body})


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8765
    print(f"http://127.0.0.1:{port}/hub/{TOKEN}/", flush=True)
    http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
