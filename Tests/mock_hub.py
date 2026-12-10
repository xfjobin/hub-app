"""A stand-in Hub server for the simulator tests: a copy of the real Hub page
(fixtures/hub/index.html, from calendar-mcp's hub_static/) with a 45-second test episode. Serves byte ranges like the real server, and prints the
page's "App debug" notes (audio state over time) so the CI log shows whether playback advances.

Usage: python3 mock_hub.py <port>   ->   http://127.0.0.1:<port>/hub/<TOKEN>/

With MOCK_SCENARIO=<name> (the screenshot harness, calendar-mcp tests/shoot.py), GET /api/hub/<x>
answers fixtures/api/<name>/<x>.json, else the shared fixtures/api/<x>.json, and the page's
manifest and icons are served. Without it, nothing changes (the simulator test).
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
SCENARIO = os.environ.get("MOCK_SCENARIO", "").strip()
API = os.path.join(HERE, "fixtures", "api")
ICONS = os.path.join(HERE, "fixtures", "icons")


def fixture(name):
    """fixtures/api/<scenario>/<name>.json, else fixtures/api/<name>.json, else None."""
    if not re.fullmatch(r"[a-z0-9-]+", name):
        return None
    for d in (os.path.join(API, SCENARIO), API):
        f = os.path.join(d, name + ".json")
        if os.path.isfile(f):
            with open(f, encoding="utf-8") as fh:
                data = json.load(fh)
            for ep in (data.get("episodes") or []) if isinstance(data, dict) else []:
                if ep.get("bytes") is None:   # every episode plays the test mp3
                    ep["bytes"] = EP["bytes"]
            return data
    return None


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
        if SCENARIO and p == base + "manifest.webmanifest":
            man = {"name": "Hub", "short_name": "Hub", "start_url": base, "scope": base, "display": "standalone",
                   "background_color": "#0b0d17", "theme_color": "#0b0d17",
                   "icons": [{"src": "icon-512.png", "sizes": "512x512", "type": "image/png"},
                             {"src": "icon-180.png", "sizes": "180x180", "type": "image/png"}]}
            return self.out(200, json.dumps(man).encode(), "application/manifest+json", head=head)
        if SCENARIO and p in (base + "icon-180.png", base + "icon-512.png"):
            return self.out(200, open(os.path.join(ICONS, p[len(base):]), "rb").read(), "image/png", head=head)
        if p.startswith(base):
            return self.out(404, b"not found", "text/plain", head=head)
        if SCENARIO and p.startswith("/api/hub/"):
            d = fixture(p[len("/api/hub/"):].strip("/"))
            if d is not None:
                return self.json(d)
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
