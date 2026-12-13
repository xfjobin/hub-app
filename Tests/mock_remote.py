"""A stand-in for Xavier's PC (remote.py in the PC connector) for the simulator test of PC Remote.

Speaks the same protocol: X25519 pairing, ChaCha20-Poly1305 sealed requests and replies,
replay and clock checks. Shows two screens, a few windows and one open request from Claude, and
answers every action. The app's test mode calls op "testlog", which appends to Tests/remote-debug.txt.

Run: python3 Tests/mock_remote.py 8766   (prints the pairing link on its first line)
Needs the cryptography package.
"""
import base64
import json
import os
import struct
import sys
import time
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

HERE = os.path.dirname(os.path.abspath(__file__))
PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8766
CODE = "testcode0000"
PC = X25519PrivateKey.generate()
DEVICES: dict[str, bytes] = {}   # device id -> key
SEEN: set[str] = set()


def b64e(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).decode().rstrip("=")


def b64d(s: str) -> bytes:
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def raw(pub) -> bytes:
    return pub.public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)


def derive(peer: bytes, device: str) -> bytes:
    shared = PC.exchange(X25519PublicKey.from_public_bytes(peer))
    return HKDF(hashes.SHA256(), 32, b"pc-remote-v1", b"pc-remote key " + device.encode()).derive(shared)


def seal(key: bytes, data: bytes, aad: bytes) -> bytes:
    nonce = os.urandom(12)
    return nonce + ChaCha20Poly1305(key).encrypt(nonce, data, aad)


def unseal(key: bytes, box: bytes, aad: bytes) -> bytes:
    return ChaCha20Poly1305(key).decrypt(box[:12], box[12:], aad)


def pack(header: dict, blob: bytes = b"") -> bytes:
    h = json.dumps(header).encode()
    return struct.pack(">I", len(h)) + h + blob


def png(w: int, h: int) -> bytes:
    """A desktop-looking picture: dark background, a lighter window, a taskbar."""
    rows = []
    for y in range(h):
        row = bytearray()
        for x in range(w):
            if y > h - 48:
                px = (32, 32, 40)
            elif w * 0.2 < x < w * 0.7 and h * 0.15 < y < h * 0.7:
                px = (230, 232, 236) if y > h * 0.15 + 34 else (200, 204, 212)
            else:
                px = (20 + x * 40 // w, 40 + y * 60 // h, 90)
            row += bytes(px)
        rows.append(b"\x00" + bytes(row))
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(b"".join(rows), 6)) + chunk(b"IEND", b"")


FRAME = png(480, 270)


def solid(w: int, h: int, px=(255, 0, 0)) -> bytes:
    rows = b"".join(b"\x00" + bytes(px) * w for _ in range(h))
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(rows, 6)) + chunk(b"IEND", b"")


ATLAS = solid(128, 64)
SEQ = [0]
UPLOADS: dict[str, int] = {}
FILES = {"f1": b"hello from the pc\n" * 100}
MONITORS = [{"n": 1, "rect": [0, 0, 1920, 1080], "primary": True},
            {"n": 2, "rect": [1920, -148, 4480, 1292], "primary": False}]
WINDOWS = [
    {"hwnd": 101, "title": "Windows PowerShell", "proc": "WindowsTerminal.exe", "app": "Terminal",
     "rect": [300, 160, 1400, 800], "min": False, "front": True},
    {"hwnd": 102, "title": "Fly.io Dashboard - Google Chrome", "proc": "chrome.exe", "app": "Chrome",
     "rect": [2000, 0, 4400, 1250], "min": False, "front": False},
    {"hwnd": 103, "title": "pc-control-mcp - Visual Studio Code", "proc": "Code.exe", "app": "VS Code",
     "rect": [0, 0, 1920, 1040], "min": True, "front": False},
]
REQUESTS = [{"id": "ab12cd34", "title": "Paste your Fly token into the terminal",
             "steps": ["Tap the lock so the token stays hidden", "Paste the token and send it",
                       "Tap Done when it says logged in"],
             "kind": "type_secret", "hwnd": 101, "window": "Windows PowerShell", "app": "WindowsTerminal.exe",
             "created": time.time(), "state": "open"}]


def log(line: str) -> None:
    with open(os.path.join(HERE, "remote-debug.txt"), "a") as f:   # app-debug.txt is the Hub page's
        f.write(line + "\n")
    print(line, flush=True)


def state() -> dict:
    return {"requests": REQUESTS, "windows": WINDOWS, "monitors": MONITORS, "foreground": 101,
            "claude_locked": False, "claude_control": False, "hidden": [], "time": time.time()}


def dispatch(op: str, a: dict):
    if op == "hello":
        return {"pc": "XAVIER-PC (test)", "v": 1, **state()}, b""
    if op == "state":
        return state(), b""
    if op == "frame":
        target = [0, 0, 1920, 1080]
        if a.get("hwnd"):
            w = next((w for w in WINDOWS if w["hwnd"] == int(a["hwnd"])), None)
            target = w["rect"] if w else target
        elif int(a.get("monitor") or 1) == 2:
            target = MONITORS[1]["rect"]
        box = a.get("region") or target
        head = {"box": box, "target": target, "size": [480, 270], "cursor": [900, 500], "fg": 101,
                "fg_title": "Windows PowerShell"}
        if not a.get("diff"):
            return head, FRAME
        SEQ[0] += 1
        have = [int(h) for h in a.get("have") or []]
        if not have or a.get("region"):
            return {**head, "seq": SEQ[0]}, FRAME
        if SEQ[0] % 2:   # alternate: nothing changed, then two red tiles
            return {**head, "seq": SEQ[0], "base": have[-1], "same": True}, b""
        return {**head, "seq": SEQ[0], "base": have[-1], "tiles": [[0, 0, 64, 64], [64, 64, 64, 50]], "cols": 2,
                "tile": 64}, ATLAS
    if op == "file.put":
        uid, off, total = str(a["id"]), int(a.get("offset", 0)), int(a.get("total", 0))
        got = UPLOADS.get(uid, 0) + len(b64d(a.get("data", ""))) if off == UPLOADS.get(uid, 0) else UPLOADS.get(uid, 0)
        UPLOADS[uid] = got
        if got >= total:
            log(f"mock upload {a.get('name')} {got}")
            return {"got": got, "done": True, "name": a.get("name"), "path": "T:/Downloads/From iPhone/x", "id": "up1"}, b""
        return {"got": got}, b""
    if op == "file.list":
        return {"where": a.get("where"), "files": [{"id": "f1", "name": "notes.txt", "size": len(FILES["f1"]),
                                                    "mtime": time.time(), "folder": False}]}, b""
    if op == "file.get":
        data, off = FILES[str(a["id"])], int(a.get("offset", 0))
        blob = data[off:off + 700]
        return {"name": "notes.txt", "size": len(data), "offset": off, "done": off + len(blob) >= len(data)}, blob
    if op == "audio":
        return {"pos": 4000, "from": 0, "rate": 16000, "codec": "ulaw", "on": True, "error": ""}, b"\xff" * 4000
    if op == "clip.get":
        return {"kind": "text", "text": "from-pc"}, b""
    if op == "testlog":
        log(str(a.get("line", "")))
        return True, b""
    if op in ("type", "secret"):
        print(f"{op} {len(str(a.get('text', '')))} chars enter={a.get('enter')}", flush=True)
        return True, b""
    if op == "done":
        return {**REQUESTS[0], "state": "done"}, b""
    if op in ("move", "click", "button", "scroll", "keys", "focus", "window", "clip.set", "lock", "unpair", "unshield",
              "file.copy", "file.show"):
        print(op, json.dumps(a)[:120], flush=True)
        return ({"ok": True, "rect": [0, 0, 1, 1]} if op == "focus" else True), b""
    raise ValueError(f"unknown op {op}")


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code: int, body: bytes, ctype="application/octet-stream"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.path == "/remote/pair":
            d = json.loads(body or b"{}")
            if d.get("code") != CODE:
                return self.send(403, b'{"error":"bad code"}', "application/json")
            device = os.urandom(12).hex()
            key = derive(b64d(d["pub"]), device)
            DEVICES[device] = key
            proof = seal(key, json.dumps({"ok": True, "pc": "XAVIER-PC (test)", "v": 1}).encode(), b"pair|" + device.encode())
            log("mock paired")
            return self.send(200, json.dumps({"device": device, "proof": b64e(proof)}).encode(), "application/json")
        if self.path == "/remote/api":
            device = self.headers.get("X-Device", "")
            key = DEVICES.get(device)
            if not key:
                return self.send(403, b"")
            try:
                req = json.loads(unseal(key, body, b"req|" + device.encode()))
            except Exception:
                return self.send(403, b"")
            n = str(req.get("n", ""))
            if abs(float(req.get("ts", 0)) - time.time()) > 120 or n in SEEN:
                return self.send(409, seal(key, pack({"n": n, "ok": False, "error": "stale", "time": time.time()}),
                                           b"res|" + device.encode()))
            SEEN.add(n)
            try:
                data, blob = dispatch(str(req.get("op")), req.get("args") or {})
                out = pack({"n": n, "ok": True, "data": data}, blob)
            except Exception as e:
                out = pack({"n": n, "ok": False, "error": str(e)})
            return self.send(200, seal(key, out, b"res|" + device.encode()))
        self.send(404, b"")


if __name__ == "__main__":
    link = f"xavierhub://pair?c={CODE}&k={b64e(raw(PC.public_key()))}&u=http://127.0.0.1:{PORT}"
    print(link, flush=True)
    with open(os.path.join(HERE, "out", "remote-link.txt"), "w") as f:
        f.write(link)
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
