"""PC Remote's encryption between Xavier's iPhone (Hub app, RemoteCore.swift) and this PC. Version 2,
post-quantum: every key comes from X25519 and ML-KEM-768 together, so an attacker has to break both.
No Windows code here: remote.py uses it, and the tests run it anywhere.

What is standard, from maintained libraries (cryptography here, CryptoKit on the iPhone): X25519,
ML-KEM-768 (FIPS 203), HKDF-SHA256, HMAC-SHA256, ChaCha20-Poly1305. This file only puts them together:

Pairing, once. This PC shows a QR code on its own screen (pair_window.py), with a one-time 32-byte
secret and the fingerprint of its two public keys, and the Hub app scans it. It is never texted, never a
web link and never sent anywhere, so nobody between the phone and the PC sees it or can swap it.
  phone  GET  /remote/v2/keys    this PC's public keys; the phone checks the fingerprint
  phone  POST /remote/v2/pair    {id, x, m, ct, box}   fresh X25519 and ML-KEM keys, a secret sealed to
                                 this PC's ML-KEM key, and a box only someone who saw the code can make
  PC     ->   {x, ct, box}       fresh X25519 key, a secret sealed to the phone's ML-KEM key, and a box
                                 only the PC that owns the fingerprinted keys can make
  Both now hold a 32-byte root key made from the code and all four secrets. The code is used up.

Session, every time the app connects (and again every hour).
  phone  POST /remote/v2/hello   {d, x, m, mac}        fresh keys, proof of the root key
  PC     ->   {s, x, ct, mac}    session id, fresh keys, proof of the root key and of the new secret
  Session keys come from the root key and the fresh secrets, one key per direction. The fresh private
  keys are dropped right away, so a root key stolen later opens nothing recorded earlier.

Requests: POST /remote/v2/api, header X-Session, body = 8-byte number + sealed JSON {op, args, n, t}.
  The number is checked against a sliding window (each is good once), and n against the last requests of
  that phone, so nothing recorded can be played again, in the same session or a new one. t is how long after
  the hello he tapped (milliseconds, below 0 if he tapped before it): one held back on the way for over 30 seconds is refused.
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
PAIR_MINUTES = 10          # guesses aren't counted: the code is 256 random bits
SESSION_HOURS = 2          # the phone makes a new one every hour, so it never meets this limit
SESSIONS_PER_PHONE = 8
WINDOW = 1024              # how far behind the newest number a late request may be
LATE = 30                  # seconds from the tap to here, so t is negative when a new session had to be made first
LATE_FOR = {"file.put": 90}    # a piece of a file on a slow connection; doing one late harms nothing
X_LEN, EK_LEN, CT_LEN, SECRET_LEN = 32, 1184, 1088, 32
QR_START = f"PCR{VERSION}|"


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
    h = json.dumps(header, separators=(",", ":"), ensure_ascii=False).encode("utf-8", "replace")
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
        req = _json(plain)
        t = req.get("t")
        if isinstance(t, bool) or not isinstance(t, (int, float)):
            raise Refused("no time")
        if not time.monotonic() - self.made - t / 1000 <= LATE_FOR.get(str(req.get("op")), LATE):
            raise Refused("late")
        return number, req

    def reply(self, number: bytes, header: dict, blob: bytes = b"") -> bytes:
        return seal(self.s2c, pack(header, blob), reply_aad(self.sid, number))


# ---------------------------------------------------------------- the PC's side


class Link:
    """This PC's keys, its paired phones and their live sessions.
    store is a dict that save() keeps on disk: {x, m, phones: {id: {root, name, added, last}}}."""

    def __init__(self, store: dict, save, lock=None):
        self.store, self.save = store, save
        self.lock = lock or threading.RLock()       # save() must hold the same one while it reads store
        if not store.get("x") or not store.get("m"):
            store["x"] = b64e(X25519PrivateKey.generate().private_bytes_raw())
            store["m"] = b64e(MLKEM768PrivateKey.generate().private_bytes_raw())     # the 64-byte seed
            store["phones"] = {}
            save()
        if not isinstance(store.get("phones"), dict):
            store["phones"] = {}
        self._x = X25519PrivateKey.from_private_bytes(b64d(store["x"], 32))
        self._m = MLKEM768PrivateKey.from_seed_bytes(b64d(store["m"], 64))
        self.x_pub = self._x.public_key().public_bytes_raw()
        self.ek = self._m.public_key().public_bytes_raw()
        self.code: tuple[bytes, float] | None = None      # the open pairing code, and when it ends
        self.guessed = False                              # someone tried this one with a wrong code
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

    def start_pairing(self, base: str) -> str:
        """What the QR code says. Only for this PC's own screen. base is where the phone reaches this PC."""
        with self.lock:
            code = secrets.token_bytes(SECRET_LEN)
            self.code, self.guessed = (code, time.monotonic() + PAIR_MINUTES * 60), False
            return f"{QR_START}{b64e(code + fingerprint(self.x_pub, self.ek))}|{base}"

    def stop_pairing(self) -> None:
        with self.lock:
            self.code = None

    @property
    def pairing(self) -> bool:
        with self.lock:
            return self.code is not None and time.monotonic() <= self.code[1]

    def sweep(self) -> None:
        """Drops the keys of ended sessions and a pairing code whose time is up. Called now and then."""
        with self.lock:
            now = time.monotonic()
            for s in [s for s in self.sessions.values() if now - s.made > SESSION_HOURS * 3600]:
                del self.sessions[s.sid]
            if not self.pairing:
                self.code = None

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
                return 410, {"error": "This pairing code expired. Ask Claude for a new one."}, {"event": "expired"}
            code = self.code[0]
            if not hmac.compare_digest(code_id, pair_id(code)):           # a stranger guessing: can't matter
                return 403, {"error": "That pairing code is wrong."}, {"event": "wrong-id"}
            try:
                t1 = transcript(b"pair 1", fingerprint(self.x_pub, self.ek), code_id, px, pm, ct)
                s_static = lp(code, self._m.decapsulate(ct), dh(self._x, px))
                name = _json(unseal(derive(s_static, t1, b"pair phone"), box, t1)).get("name")
                fresh = X25519PrivateKey.generate()
                fresh_pub = fresh.public_key().public_bytes_raw()
                secret, ct2 = encapsulate(pm)
                s_all = s_static + lp(secret, dh(fresh, px))
            except Refused as e:
                first, self.guessed = not self.guessed, True
                return 403, {"error": "That pairing code is wrong."}, {"event": "wrong-code", "why": str(e), "first": first}
            t2 = transcript(b"pair 2", t1, box, fresh_pub, ct2)
            device = secrets.token_hex(12)
            name = "".join(c for c in name if c.isprintable())[:40].strip() if isinstance(name, str) else ""
            name = name or "iPhone"
            never = {i: p for i, p in self.phones.items() if not p.get("last")}      # paired, never connected
            for i in never:
                del self.phones[i]
            self.phones[device] = {"root": b64e(derive(s_all, t2, b"root")), "name": name,
                                   "added": time.strftime("%Y-%m-%d %H:%M"), "last": ""}
            try:
                self.save()
            except OSError as e:                                          # as if it never happened: scan again
                del self.phones[device]
                self.phones.update(never)
                return 500, {"error": "Your PC couldn't save the pairing. Try again."}, {"event": "not-saved", "why": str(e)}
            self.code = None                                              # used up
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
            self.sweep()
            mine = sorted((o for o in self.sessions.values() if o.device == device), key=lambda o: o.used)
            for old in mine[:max(0, len(mine) - SESSIONS_PER_PHONE + 1)]:
                del self.sessions[old.sid]
            self.sessions[sid] = s
            if not self.phones[device].get("last"):                       # its first time here: the pairing worked
                self.phones[device]["last"] = time.strftime("%Y-%m-%d %H:%M")
                try:
                    self.save()
                except OSError:
                    pass                                                  # the next save writes it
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
    """Names the pairing code without giving it away."""
    return derive(code, b"", b"pair id")[:16]
