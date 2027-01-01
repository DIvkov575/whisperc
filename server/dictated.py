#!/usr/bin/env python3
"""chud_dictated: mutual-HMAC authenticated voice-to-C++ formatting gateway for Ollama.

Protocol (v1, stdlib only):
  1. POST /v1/handshake
       req: {"device_id", "client_nonce" (b64/hex >=16B), "protocol_version": 1, "capabilities": [...]}
       res: {"challenge_id", "server_nonce", "server_time", "expires_in",
             "protocol_version": 1, "capabilities": [...], "server_proof"}
     where server_proof = hex(HMAC-SHA256(device_secret,
       "server|v1|{device_id}|{client_nonce}|{server_nonce}|{server_time}|{challenge_id}"))

  2. POST /v1/auth
       req: {"challenge_id", "device_id", "client_proof"}
       where client_proof = hex(HMAC-SHA256(device_secret,
         "client|v1|{device_id}|{client_nonce}|{server_nonce}|{server_time}|{challenge_id}"))
       res: {"session_id", "session_token", "expires_at", "model", "negotiated": {...}}
     where session_key = HMAC-SHA256(device_secret,
       "session|v1|{session_id}|{device_id}|{client_nonce}|{server_nonce}")
     and session_token = "{session_id}.{exp}.{b64url(HMAC-SHA256(token_secret, session_id|device_id|exp))}"

  3. Signed application endpoints (POST /v1/format, POST /v1/feedback):
       Headers:
         Authorization: Bearer <session_token>
         X-Dictate-Timestamp: <unix seconds>
         X-Dictate-Nonce: <unique >=16 char string>
         X-Dictate-Signature: hex(HMAC-SHA256(session_key,
           "{METHOD}|{PATH}|{TS}|{NONCE}|{sha256_hex(body)}"))

  4. GET /healthz (public, zero secrets)

Security invariants:
  - Constant-time HMAC comparisons everywhere (hmac.compare_digest).
  - Single-use challenges with short TTL (30s) and bounded memory table.
  - Per-session random/derived signing key, 1h TTL, single-use request nonces within ±60s clock skew.
  - Bounded body size (64 KiB), per-IP / per-device token-bucket rate limiting.
  - Optional trusted peer IP allowlist (e.g., gurt LAN IP + loopback) so LAN neighbors cannot hit it directly.
  - Zero secret values ever logged.
"""
from __future__ import annotations

import argparse
import base64
import collections
import hashlib
import hmac
import json
import os
import secrets
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any

PROTOCOL_VERSION = 1
SUPPORTED_CAPS = ("cpp-format", "raw", "feedback")
MAX_BODY_BYTES = 64 * 1024
CHALLENGE_TTL_SEC = 30
SESSION_TTL_SEC = 3600
CLOCK_SKEW_SEC = 60
MAX_CHALLENGES = 1024
MAX_SESSIONS = 256
MAX_NONCES_PER_SESSION = 2048


def _log(level: str, event: str, **fields: Any) -> None:
    rec = {"ts": int(time.time()), "level": level, "event": event, **fields}
    print(json.dumps(rec, separators=(",", ":")), flush=True)


def _hmac_hex(key: bytes, msg: str) -> str:
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).hexdigest()


def _hmac_bytes(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()


def _b64u(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def _sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class RateLimiter:
    def __init__(self, max_per_window: int, window_sec: float = 60.0) -> None:
        self.max_per_window = max_per_window
        self.window_sec = window_sec
        self._lock = threading.Lock()
        self._hits: dict[str, collections.deque[float]] = {}

    def allow(self, key: str) -> bool:
        now = time.monotonic()
        cutoff = now - self.window_sec
        with self._lock:
            dq = self._hits.get(key)
            if dq is None:
                dq = collections.deque()
                self._hits[key] = dq
            while dq and dq[0] < cutoff:
                dq.popleft()
            if len(dq) >= self.max_per_window:
                return False
            dq.append(now)
            # Periodic cleanup if map grows
            if len(self._hits) > 4096:
                stale = [k for k, v in self._hits.items() if not v or v[-1] < cutoff]
                for k in stale:
                    del self._hits[k]
            return True


class AuthStore:
    def __init__(self, devices_file: str, token_secret: bytes) -> None:
        self.devices_file = devices_file
        self.token_secret = token_secret
        self._lock = threading.Lock()
        self._devices: dict[str, bytes] = {}
        self._devices_mtime: float = -1.0
        self._challenges: dict[str, dict[str, Any]] = {}
        self._sessions: dict[str, dict[str, Any]] = {}
        self.load_devices(force=True)

    def load_devices(self, force: bool = False) -> None:
        try:
            st = os.stat(self.devices_file)
        except FileNotFoundError:
            if force:
                raise SystemExit(f"devices file not found: {self.devices_file}")
            return
        if not force and st.st_mtime == self._devices_mtime:
            return
        with open(self.devices_file, "r", encoding="utf-8") as f:
            raw = json.load(f)
        devs: dict[str, bytes] = {}
        for item in raw.get("devices", []):
            did = str(item.get("device_id", "")).strip()
            sec_hex = str(item.get("secret_hex", "")).strip()
            if not did or len(sec_hex) < 64:
                continue
            if item.get("disabled", False):
                continue
            devs[did] = bytes.fromhex(sec_hex)
        with self._lock:
            self._devices = devs
            self._devices_mtime = st.st_mtime
        _log("info", "devices_loaded", count=len(devs))

    def get_device_secret(self, device_id: str) -> bytes | None:
        self.load_devices()
        with self._lock:
            return self._devices.get(device_id)

    def _prune_locked(self, now: float) -> None:
        exp_c = [k for k, v in self._challenges.items() if v["expires_at"] <= now]
        for k in exp_c:
            del self._challenges[k]
        while len(self._challenges) >= MAX_CHALLENGES:
            oldest = next(iter(self._challenges))
            del self._challenges[oldest]
        exp_s = [k for k, v in self._sessions.items() if v["expires_at"] <= now]
        for k in exp_s:
            del self._sessions[k]
        while len(self._sessions) >= MAX_SESSIONS:
            oldest = next(iter(self._sessions))
            del self._sessions[oldest]

    def create_challenge(
        self, device_id: str, client_nonce: str, client_caps: list[str]
    ) -> tuple[dict[str, Any] | None, str | None]:
        secret = self.get_device_secret(device_id)
        if secret is None:
            return None, "unknown_device"
        now = int(time.time())
        challenge_id = secrets.token_urlsafe(18)
        server_nonce = secrets.token_hex(24)
        negotiated_caps = [c for c in client_caps if c in SUPPORTED_CAPS]
        if "cpp-format" not in negotiated_caps:
            negotiated_caps.append("cpp-format")
        server_proof = _hmac_hex(
            secret,
            f"server|v{PROTOCOL_VERSION}|{device_id}|{client_nonce}|{server_nonce}|{now}|{challenge_id}",
        )
        rec = {
            "device_id": device_id,
            "client_nonce": client_nonce,
            "server_nonce": server_nonce,
            "server_time": now,
            "expires_at": now + CHALLENGE_TTL_SEC,
            "capabilities": negotiated_caps,
        }
        with self._lock:
            self._prune_locked(now)
            self._challenges[challenge_id] = rec
        return {
            "challenge_id": challenge_id,
            "server_nonce": server_nonce,
            "server_time": now,
            "expires_in": CHALLENGE_TTL_SEC,
            "protocol_version": PROTOCOL_VERSION,
            "capabilities": negotiated_caps,
            "server_proof": server_proof,
        }, None

    def complete_auth(
        self, challenge_id: str, device_id: str, client_proof: str
    ) -> tuple[dict[str, Any] | None, str | None]:
        now = int(time.time())
        with self._lock:
            ch = self._challenges.pop(challenge_id, None)  # single-use even on failure
        if ch is None or ch["expires_at"] <= now:
            return None, "invalid_or_expired_challenge"
        if not hmac.compare_digest(ch["device_id"], device_id):
            return None, "device_mismatch"
        secret = self.get_device_secret(device_id)
        if secret is None:
            return None, "unknown_device"
        expected = _hmac_hex(
            secret,
            f"client|v{PROTOCOL_VERSION}|{device_id}|{ch['client_nonce']}|{ch['server_nonce']}|{ch['server_time']}|{challenge_id}",
        )
        if not hmac.compare_digest(expected, client_proof):
            return None, "bad_client_proof"

        session_id = secrets.token_urlsafe(18)
        exp = now + SESSION_TTL_SEC
        session_key = _hmac_bytes(
            secret,
            f"session|v{PROTOCOL_VERSION}|{session_id}|{device_id}|{ch['client_nonce']}|{ch['server_nonce']}",
        )
        token_mac = _b64u(_hmac_bytes(self.token_secret, f"{session_id}|{device_id}|{exp}"))
        session_token = f"{session_id}.{exp}.{token_mac}"
        with self._lock:
            self._prune_locked(now)
            self._sessions[session_id] = {
                "device_id": device_id,
                "session_key": session_key,
                "expires_at": exp,
                "capabilities": ch["capabilities"],
                "nonces": {},  # nonce -> ts
            }
        return {
            "session_id": session_id,
            "session_token": session_token,
            "expires_at": exp,
            "negotiated": {
                "protocol_version": PROTOCOL_VERSION,
                "capabilities": ch["capabilities"],
                "signing": "hmac-sha256-v1",
                "clock_skew_sec": CLOCK_SKEW_SEC,
            },
        }, None

    def verify_request(
        self,
        auth_header: str,
        method: str,
        path: str,
        ts_header: str,
        nonce: str,
        sig_hex: str,
        body: bytes,
    ) -> tuple[str | None, str | None]:
        if not auth_header.startswith("Bearer "):
            return None, "missing_bearer"
        token = auth_header[7:].strip()
        parts = token.split(".")
        if len(parts) != 3:
            return None, "malformed_token"
        session_id, exp_s, mac = parts
        try:
            exp = int(exp_s)
            ts = int(ts_header)
        except ValueError:
            return None, "bad_timestamp"
        now = int(time.time())
        if exp <= now:
            return None, "session_expired"
        if abs(now - ts) > CLOCK_SKEW_SEC:
            return None, "timestamp_skew"
        if len(nonce) < 16 or len(nonce) > 128:
            return None, "bad_nonce"
        if not sig_hex or len(sig_hex) != 64:
            return None, "bad_signature_format"

        with self._lock:
            sess = self._sessions.get(session_id)
            if sess is None or sess["expires_at"] <= now:
                return None, "unknown_session"
            device_id = sess["device_id"]
            expected_mac = _b64u(_hmac_bytes(self.token_secret, f"{session_id}|{device_id}|{exp}"))
            if not hmac.compare_digest(expected_mac, mac):
                return None, "bad_token_mac"
            canonical = f"{method.upper()}|{path}|{ts}|{nonce}|{_sha256_hex(body)}"
            expected_sig = _hmac_hex(sess["session_key"], canonical)
            if not hmac.compare_digest(expected_sig, sig_hex.lower()):
                return None, "bad_signature"
            nonces: dict[str, int] = sess["nonces"]
            if nonce in nonces:
                return None, "nonce_replay"
            cutoff = now - CLOCK_SKEW_SEC - 5
            if len(nonces) >= MAX_NONCES_PER_SESSION:
                stale = [k for k, v in nonces.items() if v < cutoff]
                for k in stale:
                    del nonces[k]
                if len(nonces) >= MAX_NONCES_PER_SESSION:
                    return None, "nonce_table_full"
            nonces[nonce] = ts
            return device_id, None


class Config:
    def __init__(self, args: argparse.Namespace) -> None:
        self.host = args.host
        self.port = args.port
        self.ollama_url = args.ollama_url.rstrip("/")
        self.model = args.model
        self.feedback_file = args.feedback_file
        self.trusted_peers = {
            p.strip() for p in os.environ.get("DICTATE_TRUSTED_PEERS", "127.0.0.1").split(",") if p.strip()
        }
        token_sec = os.environ.get("DICTATE_TOKEN_SECRET", "")
        if len(token_sec) < 32:
            raise SystemExit("DICTATE_TOKEN_SECRET must be set (32+ chars)")
        self.auth = AuthStore(args.devices_file, token_sec.encode("utf-8"))
        self.auth_rl = RateLimiter(max_per_window=30, window_sec=60.0)
        self.fmt_rl = RateLimiter(max_per_window=120, window_sec=60.0)
        self.feedback_lock = threading.Lock()


def make_handler(cfg: Config):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args: Any) -> None:
            return  # structured JSON logs only

        def _client_ip(self) -> str:
            # Only trust X-Forwarded-For / CF-Connecting-IP when peer is trusted gateway
            return self.client_address[0]

        def _real_ip(self) -> str:
            cf = self.headers.get("CF-Connecting-IP")
            if cf:
                return cf.strip()
            xff = self.headers.get("X-Forwarded-For")
            if xff:
                return xff.split(",")[0].strip()
            return self.client_address[0]

        def _send_json(self, status: int, obj: dict[str, Any]) -> None:
            raw = json.dumps(obj, separators=(",", ":")).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers()
            self.wfile.write(raw)

        def _read_json(self) -> tuple[dict[str, Any] | None, bytes, str | None]:
            try:
                cl = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                return None, b"", "invalid_content_length"
            if cl < 0 or cl > MAX_BODY_BYTES:
                return None, b"", "body_too_large"
            raw = self.rfile.read(cl) if cl > 0 else b""
            if not raw:
                return {}, b"", None
            try:
                obj = json.loads(raw.decode("utf-8"))
            except Exception:
                return None, raw, "invalid_json"
            if not isinstance(obj, dict):
                return None, raw, "json_not_object"
            return obj, raw, None

        def _check_peer(self) -> bool:
            if cfg.trusted_peers and "*" not in cfg.trusted_peers:
                if self._client_ip() not in cfg.trusted_peers:
                    _log("warn", "untrusted_peer", peer=self._client_ip())
                    self._send_json(403, {"error": "forbidden_peer"})
                    return False
            return True

        def do_GET(self) -> None:
            if not self._check_peer():
                return
            path = self.path.split("?", 1)[0]
            if path == "/healthz":
                ollama_ok = False
                try:
                    with urllib.request.urlopen(f"{cfg.ollama_url}/api/version", timeout=3) as r:
                        ollama_ok = r.status == 200
                except Exception:
                    ollama_ok = False
                self._send_json(200 if ollama_ok else 503, {"ok": ollama_ok, "ollama": ollama_ok, "model": cfg.model})
                return
            self._send_json(404, {"error": "not_found"})

        def do_POST(self) -> None:
            if not self._check_peer():
                return
            path = self.path.split("?", 1)[0]
            ip = self._real_ip()

            if path == "/v1/handshake":
                if not cfg.auth_rl.allow(f"hs:{ip}"):
                    self._send_json(429, {"error": "rate_limited"})
                    return
                body, _, err = self._read_json()
                if err:
                    self._send_json(400, {"error": err})
                    return
                device_id = str(body.get("device_id", "")).strip()
                client_nonce = str(body.get("client_nonce", "")).strip()
                proto = body.get("protocol_version", PROTOCOL_VERSION)
                caps = body.get("capabilities", list(SUPPORTED_CAPS))
                if proto != PROTOCOL_VERSION:
                    self._send_json(400, {"error": "unsupported_protocol_version", "supported": PROTOCOL_VERSION})
                    return
                if not device_id or len(client_nonce) < 16 or len(client_nonce) > 128:
                    self._send_json(400, {"error": "invalid_handshake_params"})
                    return
                if not isinstance(caps, list):
                    caps = list(SUPPORTED_CAPS)
                res, herr = cfg.auth.create_challenge(device_id, client_nonce, [str(c) for c in caps])
                if herr:
                    _log("warn", "handshake_failed", device_id=device_id, ip=ip, reason=herr)
                    self._send_json(401, {"error": "unauthorized"})
                    return
                _log("info", "handshake_issued", device_id=device_id, ip=ip)
                self._send_json(200, res)
                return

            if path == "/v1/auth":
                if not cfg.auth_rl.allow(f"auth:{ip}"):
                    self._send_json(429, {"error": "rate_limited"})
                    return
                body, _, err = self._read_json()
                if err:
                    self._send_json(400, {"error": err})
                    return
                ch_id = str(body.get("challenge_id", "")).strip()
                device_id = str(body.get("device_id", "")).strip()
                proof = str(body.get("client_proof", "")).strip().lower()
                if not ch_id or not device_id or len(proof) != 64:
                    self._send_json(400, {"error": "invalid_auth_params"})
                    return
                res, aerr = cfg.auth.complete_auth(ch_id, device_id, proof)
                if aerr:
                    _log("warn", "auth_failed", device_id=device_id, ip=ip, reason=aerr)
                    self._send_json(401, {"error": "unauthorized"})
                    return
                res["model"] = cfg.model
                _log("info", "auth_ok", device_id=device_id, ip=ip, session_id=res["session_id"])
                self._send_json(200, res)
                return

            if path in ("/v1/format", "/v1/feedback"):
                body, raw, err = self._read_json()
                if err:
                    self._send_json(400, {"error": err})
                    return
                device_id, verr = cfg.auth.verify_request(
                    self.headers.get("Authorization", ""),
                    "POST",
                    path,
                    self.headers.get("X-Dictate-Timestamp", ""),
                    self.headers.get("X-Dictate-Nonce", ""),
                    self.headers.get("X-Dictate-Signature", ""),
                    raw,
                )
                if verr or device_id is None:
                    _log("warn", "request_rejected", path=path, ip=ip, reason=verr)
                    self._send_json(401, {"error": verr or "unauthorized"})
                    return
                if not cfg.fmt_rl.allow(f"dev:{device_id}"):
                    self._send_json(429, {"error": "rate_limited"})
                    return

                if path == "/v1/feedback":
                    spoken = str(body.get("spoken", "")).strip()
                    cpp = str(body.get("cpp", "")).strip()
                    if not spoken or not cpp:
                        self._send_json(400, {"error": "missing_spoken_or_cpp"})
                        return
                    rec = {"ts": int(time.time()), "device_id": device_id, "spoken": spoken, "cpp": cpp}
                    with cfg.feedback_lock:
                        with open(cfg.feedback_file, "a", encoding="utf-8") as f:
                            f.write(json.dumps(rec, ensure_ascii=False) + "\n")
                    _log("info", "feedback_saved", device_id=device_id, spoken_len=len(spoken))
                    self._send_json(200, {"ok": True})
                    return

                # /v1/format
                text = str(body.get("text", "")).strip()
                if not text:
                    self._send_json(400, {"error": "empty_text"})
                    return
                mode = str(body.get("mode", "cpp")).strip()
                if mode == "raw":
                    self._send_json(200, {"output": text, "model": "raw", "latency_ms": 0})
                    return
                payload = json.dumps({
                    "model": cfg.model,
                    "messages": [{"role": "user", "content": text}],
                    "stream": False,
                    "keep_alive": os.environ.get("DICTATE_KEEP_ALIVE", "60m"),
                }).encode("utf-8")
                t0 = time.perf_counter()
                try:
                    req = urllib.request.Request(
                        f"{cfg.ollama_url}/api/chat",
                        data=payload,
                        headers={"Content-Type": "application/json"},
                        method="POST",
                    )
                    with urllib.request.urlopen(req, timeout=60) as resp:
                        out_json = json.loads(resp.read().decode("utf-8"))
                    output = out_json["message"]["content"]
                except Exception as exc:
                    _log("error", "ollama_error", device_id=device_id, err=type(exc).__name__)
                    self._send_json(502, {"error": "upstream_unavailable"})
                    return
                latency_ms = round((time.perf_counter() - t0) * 1000.0, 1)
                _log("info", "format_ok", device_id=device_id, in_len=len(text), out_len=len(output), latency_ms=latency_ms)
                self._send_json(200, {"output": output, "model": cfg.model, "latency_ms": latency_ms})
                return

            self._send_json(404, {"error": "not_found"})

    return Handler


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="10.0.0.11")
    ap.add_argument("--port", type=int, default=8005)
    ap.add_argument("--ollama-url", default="http://127.0.0.1:11434")
    ap.add_argument("--model", default="cpp-dictate")
    ap.add_argument("--devices-file", default="/config/devices.json")
    ap.add_argument("--feedback-file", default="/data/examples.jsonl")
    args = ap.parse_args()

    cfg = Config(args)
    srv = ThreadingHTTPServer((cfg.host, cfg.port), make_handler(cfg))
    _log(
        "info",
        "server_started",
        host=cfg.host,
        port=cfg.port,
        model=cfg.model,
        peers=sorted(cfg.trusted_peers),
    )
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
