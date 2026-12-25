"""PC Remote's encryption between Xavier's iPhone (Hub app, RemoteCore.swift) and this PC. Version 2,
post-quantum: every key comes from X25519 and ML-KEM-768 together, so an attacker has to break both.
No Windows code here: remote.py uses it, and the tests run it anywhere.

What is standard, from maintained libraries (cryptography here, CryptoKit on the iPhone): X25519,
ML-KEM-768 (FIPS 203), HKDF-SHA256, HMAC-SHA256, ChaCha20-Poly1305. This file only puts them together:

Pairing, once. The link texted to Xavier carries a one-time 32-byte code and the fingerprint of this
PC's two public keys. It never goes to a server: it sits in the link's #fragment.
  phone  GET  /remote/v2/keys    this PC's public keys; the phone checks the fingerprint
  phone  POST /remote/v2/pair    {id, x, m, ct, box}   fresh X25519 and ML-KEM keys, a secret sealed to
                                 this PC's ML-KEM key, and a box only someone with the code can make
  PC     ->   {x, ct, box}       fresh X25519 key, a secret sealed to the phone's ML-KEM key, and a box
                                 only the PC that owns the fingerprinted keys can make
  Both now hold a 32-byte root key made from the code and all four secrets. The code is used up.

Session, every time the app connects (and again every hour).
  phone  POST /remote/v2/hello   {d, x, m, mac}        fresh keys, proof of the root key
  PC     ->   {s, x, ct, mac}    session id, fresh keys, proof of the root key and of the new secret
  Session keys come from the root key and the fresh secrets, one key per direction. The fresh private
  keys are dropped right away, so a root key stolen later opens nothing recorded earlier.

Requests: POST /remote/v2/api, header X-Session, body = 8-byte number + sealed JSON {op, args, n}.
  The number is checked against a sliding window (each is good once), and n against the last requests of
  that phone, so nothing recorded can be played again, in the same session or a new one.
  Replies are sealed to the same session and number.

There is one version and one set of algorithms. Nothing is negotiated, so there is nothing to talk down.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import os
import secrets
import struct
import threading
import time
from collections import OrderedDict

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric.mlkem import MLKEM768PrivateKey, MLKEM768PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

VERSION = 2
LABEL = b"pc-remote-v2"
PAIR_MINUTES = 10
PAIR_TRIES = 5
SESSION_HOURS = 2          # the phone makes a new one every hour, so it never meets this limit
SESSIONS_PER_PHONE = 8
WINDOW = 1024              # how far behind the newest number a late request may be
X_LEN, EK_LEN, CT_LEN, SECRET_LEN = 32, 1184, 1088, 32


class Refused(Exception):
    """The message isn't genuine, or isn't new. str() says which, for the log only."""


# ---------------------------------------------------------------- building blocks


def b64e(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).decode().rstrip("=")


def b64d(s: str, size: int | None = None) -> bytes:
    if not isinstance(s, str):
        raise Refused("not text")
    try:
        out = base64.b64decode(s + "=" * (-len(s) % 4), altchars=b"-_", validate=True)
    except ValueError as e:
        raise Refused("bad base64") from e
    if size is not None and len(out) != size:
        raise Refused("wrong size")
    return out


def lp(*parts: bytes) -> bytes:
    """Parts one after the other, each with its length first, so no two lists of parts look the same."""
    return b"".join(struct.pack(">I", len(p)) + p for p in parts)


def transcript(step: bytes, *parts: bytes) -> bytes:
    return hashlib.sha256(lp(LABEL, step, *parts)).digest()


def derive(secret: bytes, salt: bytes, purpose: bytes) -> bytes:
    return HKDF(algorithm=hashes.SHA256(), length=32, salt=salt, info=LABEL + b" " + purpose).derive(secret)


def mac(key: bytes, data: bytes) -> bytes:
    return hmac.new(key, data, hashlib.sha256).digest()


def seal(key: bytes, plain: bytes, aad: bytes) -> bytes:
    nonce = os.urandom(12)
    return nonce + ChaCha20Poly1305(key).encrypt(nonce, plain, aad)


def unseal(key: bytes, box: bytes, aad: bytes) -> bytes:
    if len(box) < 28:
        raise Refused("too short")
    try:
        return ChaCha20Poly1305(key).decrypt(box[:12], box[12:], aad)
    except Exception as e:
        raise Refused("bad seal") from e


def pack(header: dict, blob: bytes = b"") -> bytes:
    h = json.dumps(header, separators=(",", ":"), ensure_ascii=False).encode()
    return struct.pack(">I", len(h)) + h + blob


def fingerprint(x_pub: bytes, ek: bytes) -> bytes:
    return transcript(b"pc keys", x_pub, ek)


def dh(priv: X25519PrivateKey, peer: bytes) -> bytes:
    try:
        return priv.exchange(X25519PublicKey.from_public_bytes(peer))    # refuses an all-zero result
    except ValueError as e:
        raise Refused("bad X25519 key") from e


def encapsulate(ek: bytes) -> tuple[bytes, bytes]:
    try:
        return MLKEM768PublicKey.from_public_bytes(ek).encapsulate()     # (secret, ciphertext)
    except ValueError as e:
        raise Refused("bad ML-KEM key") from e


def request_aad(sid: bytes, number: bytes) -> bytes:
    return LABEL + b"|req|" + sid + number


def reply_aad(sid: bytes, number: bytes) -> bytes:
    return LABEL + b"|res|" + sid + number


def _json(body: bytes) -> dict:
    try:
        d = json.loads(body)
    except (ValueError, RecursionError) as e:
        raise Refused("not JSON") from e
    if not isinstance(d, dict):
        raise Refused("not an object")
    return d


# ---------------------------------------------------------------- a session


class Session:
    def __init__(self, sid: bytes, device: str, c2s: bytes, s2c: bytes):
        self.sid, self.device, self.c2s, self.s2c = sid, device, c2s, s2c
        self.made = self.used = time.monotonic()
        self.top = 0          # newest number seen
        self.bits = 0         # bit i: number top-i was seen
        self.lock = threading.Lock()

    def open(self, body: bytes) -> tuple[bytes, dict]:
        """The request in body and its number. Raises Refused when forged, changed or not new."""
        number, box = body[:8], body[8:]
        if len(number) != 8:
            raise Refused("too short")
        plain = unseal(self.c2s, box, request_aad(self.sid, number))     # genuine first, then new
        n = int.from_bytes(number, "big")
        with self.lock:
            if n == 0 or n <= self.top - WINDOW:
                raise Refused("replay")
            if n > self.top:
                self.bits = ((self.bits << min(n - self.top, WINDOW)) | 1) & ((1 << WINDOW) - 1)
                self.top = n
            else:
                bit = 1 << (self.top - n)
                if self.bits & bit:
                    raise Refused("replay")
                self.bits |= bit
            self.used = time.monotonic()
        return number, _json(plain)

    def reply(self, number: bytes, header: dict, blob: bytes = b"") -> bytes:
        return seal(self.s2c, pack(header, blob), reply_aad(self.sid, number))


# ---------------------------------------------------------------- the PC's side


class Link:
    """This PC's keys, its paired phones and their live sessions.
    store is a dict that save() keeps on disk: {x, m, phones: {id: {root, name, added, last}}}."""

    def __init__(self, store: dict, save):
        self.store, self.save = store, save
        self.lock = threading.RLock()
        if not store.get("x") or not store.get("m"):
            store["x"] = b64e(X25519PrivateKey.generate().private_bytes_raw())
            store["m"] = b64e(MLKEM768PrivateKey.generate().private_bytes_raw())     # the 64-byte seed
            store["phones"] = {}
            save()
        store.setdefault("phones", {})
        self._x = X25519PrivateKey.from_private_bytes(b64d(store["x"], 32))
        self._m = MLKEM768PrivateKey.from_seed_bytes(b64d(store["m"], 64))
        self.x_pub = self._x.public_key().public_bytes_raw()
        self.ek = self._m.public_key().public_bytes_raw()
        self.code: tuple[bytes, float] | None = None      # the open pairing link, and when it ends
        self.tries = 0
        self.sessions: OrderedDict[bytes, Session] = OrderedDict()
        self.hellos: OrderedDict[bytes, None] = OrderedDict()               # hellos already answered
        self.done: dict[str, OrderedDict[str, None]] = {}                   # phone -> its last request ids

    @property
    def phones(self) -> dict:
        return self.store["phones"]

    def forget(self, device: str) -> bool:
        with self.lock:
            for s in [s for s in self.sessions.values() if s.device == device]:
                del self.sessions[s.sid]
            self.done.pop(device, None)
            if self.phones.pop(device, None) is None:
                return False
            self.save()
            return True

    # ---- pairing

    def start_pairing(self) -> str:
        """The part of the pairing link after the #. Only for the text to Xavier."""
        with self.lock:
            code = secrets.token_bytes(SECRET_LEN)
            self.code, self.tries = (code, time.monotonic() + PAIR_MINUTES * 60), 0
            return f"v={VERSION}&s={b64e(code)}&f={b64e(fingerprint(self.x_pub, self.ek))}"

    def public_keys(self) -> dict:
        return {"v": VERSION, "x": b64e(self.x_pub), "m": b64e(self.ek)}

    def pair(self, body: bytes, pc_name: str) -> tuple[int, dict, dict]:
        """(HTTP status, answer, what happened: {event, ...} for the log and the alarm)."""
        try:
            d = _json(body)
            code_id, px, pm = b64d(d.get("id"), 16), b64d(d.get("x"), X_LEN), b64d(d.get("m"), EK_LEN)
            ct, box = b64d(d.get("ct"), CT_LEN), b64d(d.get("box"))
        except Refused as e:
            return 400, {"error": "bad request"}, {"event": "malformed", "why": str(e)}
        with self.lock:
            if not self.code or time.monotonic() > self.code[1]:
                self.code = None
                return 410, {"error": "This pairing link expired. Ask Claude for a new one."}, {"event": "expired"}
            code = self.code[0]
            try:
                if not hmac.compare_digest(code_id, pair_id(code)):
                    raise Refused("wrong code")
                t1 = transcript(b"pair 1", fingerprint(self.x_pub, self.ek), code_id, px, pm, ct)
                s_static = lp(code, self._m.decapsulate(ct), dh(self._x, px))
                name = _json(unseal(derive(s_static, t1, b"pair phone"), box, t1)).get("name")
                fresh = X25519PrivateKey.generate()
                fresh_pub = fresh.public_key().public_bytes_raw()
                secret, ct2 = encapsulate(pm)
                s_all = s_static + lp(secret, dh(fresh, px))
            except Refused as e:
                self.tries += 1
                if self.tries >= PAIR_TRIES:
                    self.code = None
                return 403, {"error": "That pairing code is wrong."}, {"event": "wrong-code", "why": str(e), "tries": self.tries}
            self.code = None                                              # used up
            t2 = transcript(b"pair 2", t1, box, fresh_pub, ct2)
            device = secrets.token_hex(12)
            name = (name if isinstance(name, str) else "")[:60] or "iPhone"
            self.phones[device] = {"root": b64e(derive(s_all, t2, b"root")), "name": name,
                                   "added": time.strftime("%Y-%m-%d %H:%M"), "last": ""}
            self.save()
        answer = seal(derive(s_all, t2, b"pair pc"),
                      json.dumps({"ok": True, "v": VERSION, "pc": pc_name, "device": device}).encode(), t2)
        return 200, {"x": b64e(fresh_pub), "ct": b64e(ct2), "box": b64e(answer)}, \
            {"event": "paired", "device": device, "name": name}

    # ---- sessions

    def hello(self, body: bytes) -> tuple[int, dict, dict]:
        try:
            d = _json(body)
            device, px, pm = d.get("d"), b64d(d.get("x"), X_LEN), b64d(d.get("m"), EK_LEN)
            proof = b64d(d.get("mac"), 32)
            if not isinstance(device, str) or not device.isascii() or len(device) > 64:
                raise Refused("bad phone id")
        except Refused as e:
            return 400, {}, {"event": "malformed", "why": str(e)}
        with self.lock:
            phone = self.phones.get(device)
            root = b64d(phone["root"], SECRET_LEN) if phone else None
        if root is None:
            return 403, {}, {"event": "unknown-phone"}
        t1 = transcript(b"hello 1", device.encode(), px, pm)
        if not hmac.compare_digest(proof, mac(derive(root, b"", b"hello phone"), t1)):
            return 403, {}, {"event": "forged", "device": device}
        try:
            fresh = X25519PrivateKey.generate()
            fresh_pub = fresh.public_key().public_bytes_raw()
            secret, ct = encapsulate(pm)
            s_all = lp(root, secret, dh(fresh, px))
        except Refused as e:
            return 400, {}, {"event": "malformed", "why": str(e)}
        sid = secrets.token_bytes(16)
        t2 = transcript(b"hello 2", t1, proof, sid, fresh_pub, ct)
        s = Session(sid, device, derive(s_all, t2, b"phone to pc"), derive(s_all, t2, b"pc to phone"))
        with self.lock:
            if device not in self.phones:                                 # forgotten a moment ago
                return 403, {}, {"event": "unknown-phone"}
            if t1 in self.hellos:
                return 409, {}, {"event": "replayed-hello", "device": device}
            self.hellos[t1] = None
            while len(self.hellos) > 2048:
                self.hellos.popitem(last=False)
            now = time.monotonic()
            for old in [o for o in self.sessions.values() if now - o.made > SESSION_HOURS * 3600]:
                del self.sessions[old.sid]
            mine = sorted((o for o in self.sessions.values() if o.device == device), key=lambda o: o.used)
            for old in mine[:max(0, len(mine) - SESSIONS_PER_PHONE + 1)]:
                del self.sessions[old.sid]
            self.sessions[sid] = s
        return 200, {"s": sid.hex(), "x": b64e(fresh_pub), "ct": b64e(ct),
                     "mac": b64e(mac(derive(s_all, t2, b"hello pc"), t2))}, {"event": "session", "device": device}

    # ---- requests

    def session(self, sid_hex: str) -> Session | None:
        try:
            sid = bytes.fromhex(sid_hex)
        except ValueError:
            return None
        with self.lock:
            s = self.sessions.get(sid)
            if s is not None and time.monotonic() - s.made > SESSION_HOURS * 3600:
                del self.sessions[sid]
                return None
            return s

    def first_time(self, device: str, n: str) -> bool:
        """False when this phone already sent request n, even in another session (a resend after the
        connection dropped must not click or type twice)."""
        with self.lock:
            seen = self.done.setdefault(device, OrderedDict())
            if n in seen:
                return False
            seen[n] = None
            while len(seen) > 4096:
                seen.popitem(last=False)
            return True


def pair_id(code: bytes) -> bytes:
    """Names the pairing link without giving its code away."""
    return derive(code, b"", b"pair id")[:16]


# ---------------------------------------------------------------- the phone's side, for the tests


class TestPhone:
    """What RemoteCore.swift does, in Python. Only the tests use it. post(path, body, headers) -> (status, bytes)."""

    __test__ = False

    def __init__(self, post, get_keys):
        self.post, self.get_keys = post, get_keys
        self.device, self.root, self.sid, self.number = "", b"", b"", 0

    def pair(self, fragment: str, name: str = "Test iPhone") -> dict:
        q = dict(p.split("=", 1) for p in fragment.split("&"))
        assert q["v"] == str(VERSION)
        code, fp = b64d(q["s"], 32), b64d(q["f"], 32)
        keys = self.get_keys()
        pcx, pcm = b64d(keys["x"], X_LEN), b64d(keys["m"], EK_LEN)
        if fingerprint(pcx, pcm) != fp:
            raise Refused("not that PC")
        x, m = X25519PrivateKey.generate(), MLKEM768PrivateKey.generate()
        px, pm = x.public_key().public_bytes_raw(), m.public_key().public_bytes_raw()
        secret, ct = encapsulate(pcm)
        t1 = transcript(b"pair 1", fp, pair_id(code), px, pm, ct)
        s_static = lp(code, secret, dh(x, pcx))
        box = seal(derive(s_static, t1, b"pair phone"), json.dumps({"name": name}).encode(), t1)
        status, out = self.post("/remote/v2/pair", json.dumps(
            {"id": b64e(pair_id(code)), "x": b64e(px), "m": b64e(pm), "ct": b64e(ct), "box": b64e(box)}).encode(), {})
        if status != 200:
            raise Refused(f"status {status}")
        d = json.loads(out)
        fx, ct2 = b64d(d["x"], X_LEN), b64d(d["ct"], CT_LEN)
        t2 = transcript(b"pair 2", t1, box, fx, ct2)
        s_all = s_static + lp(m.decapsulate(ct2), dh(x, fx))
        info = _json(unseal(derive(s_all, t2, b"pair pc"), b64d(d["box"]), t2))
        self.device, self.root = info["device"], derive(s_all, t2, b"root")
        return info

    def hello_body(self) -> tuple[bytes, tuple]:
        x, m = X25519PrivateKey.generate(), MLKEM768PrivateKey.generate()
        px, pm = x.public_key().public_bytes_raw(), m.public_key().public_bytes_raw()
        t1 = transcript(b"hello 1", self.device.encode(), px, pm)
        proof = mac(derive(self.root, b"", b"hello phone"), t1)
        return json.dumps({"d": self.device, "x": b64e(px), "m": b64e(pm), "mac": b64e(proof)}).encode(), (x, m, t1, proof)

    def finish_hello(self, out: bytes, mine: tuple) -> None:
        x, m, t1, proof = mine
        d = json.loads(out)
        sid, fx, ct = bytes.fromhex(d["s"]), b64d(d["x"], X_LEN), b64d(d["ct"], CT_LEN)
        t2 = transcript(b"hello 2", t1, proof, sid, fx, ct)
        s_all = lp(self.root, m.decapsulate(ct), dh(x, fx))
        if not hmac.compare_digest(b64d(d["mac"], 32), mac(derive(s_all, t2, b"hello pc"), t2)):
            raise Refused("not that PC")
        self.sid, self.number = sid, 0
        self.c2s, self.s2c = derive(s_all, t2, b"phone to pc"), derive(s_all, t2, b"pc to phone")

    def connect(self) -> None:
        body, mine = self.hello_body()
        status, out = self.post("/remote/v2/hello", body, {})
        if status != 200:
            raise Refused(f"status {status}")
        self.finish_hello(out, mine)

    def request(self, op: str, args: dict | None = None, n: str | None = None) -> tuple[bytes, bytes]:
        self.number += 1
        number = self.number.to_bytes(8, "big")
        plain = json.dumps({"op": op, "args": args or {}, "n": n or secrets.token_hex(16)}).encode()
        return number, number + seal(self.c2s, plain, request_aad(self.sid, number))

    def read(self, number: bytes, out: bytes) -> tuple[dict, bytes]:
        d = unseal(self.s2c, out, reply_aad(self.sid, number))
        (size,) = struct.unpack(">I", d[:4])
        return json.loads(d[4:4 + size]), d[4 + size:]

    def call(self, op: str, args: dict | None = None, n: str | None = None) -> tuple[dict, bytes]:
        number, body = self.request(op, args, n)
        status, out = self.post("/remote/v2/api", body, {"X-Session": self.sid.hex()})
        if status != 200:
            raise Refused(f"status {status}")
        return self.read(number, out)
