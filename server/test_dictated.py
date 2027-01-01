#!/usr/bin/env python3
"""Unit & security tests for chud_dictated (mutual HMAC handshake + replay protection)."""

import hashlib
import hmac
import json
import os
import secrets
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import dictated


def _hmac_hex(key: bytes, msg: str) -> str:
    return hmac.new(key, msg.encode(), hashlib.sha256).hexdigest()


def _hmac_bytes(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode(), hashlib.sha256).digest()


class _FakeOllama(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        raw = b'{"version":"test"}'
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_POST(self):
        cl = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(cl))
        assert body.get("keep_alive"), "expected keep_alive"
        txt = body["messages"][0]["content"]
        out = json.dumps({"message": {"content": f"/*fmt*/ {txt}"}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)


def _req(url: str, method: str = "GET", body: dict | None = None, headers: dict | None = None):
    raw = json.dumps(body).encode() if body is not None else None
    hdrs = {"Content-Type": "application/json"}
    if headers:
        hdrs.update(headers)
    r = urllib.request.Request(url, data=raw, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(r, timeout=5) as resp:
            return resp.status, json.loads(resp.read().decode())
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read().decode())


def _sign(session_key: bytes, method: str, path: str, body: dict, ts: int | None = None, nonce: str | None = None):
    raw = json.dumps(body).encode()
    ts = int(time.time()) if ts is None else ts
    nonce = secrets.token_hex(16) if nonce is None else nonce
    body_hash = hashlib.sha256(raw).hexdigest()
    sig = _hmac_hex(session_key, f"{method}|{path}|{ts}|{nonce}|{body_hash}")
    return raw, {"X-Dictate-Timestamp": str(ts), "X-Dictate-Nonce": nonce, "X-Dictate-Signature": sig}


def run_tests() -> None:
    secret_bytes = secrets.token_bytes(32)
    token_secret = secrets.token_hex(32)
    ollama = ThreadingHTTPServer(("127.0.0.1", 0), _FakeOllama)
    threading.Thread(target=ollama.serve_forever, daemon=True).start()
    ollama_url = f"http://127.0.0.1:{ollama.server_address[1]}"

    with tempfile.TemporaryDirectory() as td:
        dev_file = os.path.join(td, "devices.json")
        fb_file = os.path.join(td, "examples.jsonl")
        with open(dev_file, "w") as f:
            json.dump({"devices": [{"device_id": "mac-test", "secret_hex": secret_bytes.hex()}]}, f)
        os.environ["DICTATE_TOKEN_SECRET"] = token_secret
        os.environ["DICTATE_TRUSTED_PEERS"] = "127.0.0.1"

        import argparse
        args = argparse.Namespace(
            host="127.0.0.1", port=0, ollama_url=ollama_url, model="cpp-dictate",
            devices_file=dev_file, feedback_file=fb_file,
        )
        cfg = dictated.Config(args)
        srv = ThreadingHTTPServer(("127.0.0.1", 0), dictated.make_handler(cfg))
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        base = f"http://127.0.0.1:{srv.server_address[1]}"

        # 1. Healthz
        st, d = _req(f"{base}/healthz")
        assert st == 200 and d["ok"] is True, (st, d)

        # 2. Unknown device rejected
        st, _ = _req(f"{base}/v1/handshake", "POST", {"device_id": "evil", "client_nonce": secrets.token_hex(16)})
        assert st == 401, st

        # 3. Full mutual handshake
        c_nonce = secrets.token_hex(24)
        st, hs = _req(f"{base}/v1/handshake", "POST", {
            "device_id": "mac-test", "client_nonce": c_nonce, "protocol_version": 1, "capabilities": ["cpp-format", "feedback"]
        })
        assert st == 200, (st, hs)
        exp_srv_proof = _hmac_hex(
            secret_bytes,
            f"server|v1|mac-test|{c_nonce}|{hs['server_nonce']}|{hs['server_time']}|{hs['challenge_id']}"
        )
        assert hmac.compare_digest(exp_srv_proof, hs["server_proof"]), "server proof mismatch"

        c_proof = _hmac_hex(
            secret_bytes,
            f"client|v1|mac-test|{c_nonce}|{hs['server_nonce']}|{hs['server_time']}|{hs['challenge_id']}"
        )
        # Wrong proof burns challenge
        bad_proof = "0" * 64
        st, _ = _req(f"{base}/v1/auth", "POST", {"challenge_id": hs["challenge_id"], "device_id": "mac-test", "client_proof": bad_proof})
        assert st == 401, st
        # Replaying burned challenge fails
        st, _ = _req(f"{base}/v1/auth", "POST", {"challenge_id": hs["challenge_id"], "device_id": "mac-test", "client_proof": c_proof})
        assert st == 401, st

        # Fresh handshake -> valid auth
        c_nonce = secrets.token_hex(24)
        st, hs = _req(f"{base}/v1/handshake", "POST", {"device_id": "mac-test", "client_nonce": c_nonce, "protocol_version": 1})
        assert st == 200
        c_proof = _hmac_hex(
            secret_bytes,
            f"client|v1|mac-test|{c_nonce}|{hs['server_nonce']}|{hs['server_time']}|{hs['challenge_id']}"
        )
        st, auth = _req(f"{base}/v1/auth", "POST", {"challenge_id": hs["challenge_id"], "device_id": "mac-test", "client_proof": c_proof})
        assert st == 200, (st, auth)
        token = auth["session_token"]
        sess_key = _hmac_bytes(
            secret_bytes,
            f"session|v1|{auth['session_id']}|mac-test|{c_nonce}|{hs['server_nonce']}"
        )

        # 4. Valid signed format request
        body = {"text": "int x = 1;"}
        raw, sh = _sign(sess_key, "POST", "/v1/format", body)
        r = urllib.request.Request(
            f"{base}/v1/format", data=raw,
            headers={"Content-Type": "application/json", "Authorization": f"Bearer {token}", **sh},
            method="POST",
        )
        with urllib.request.urlopen(r, timeout=5) as resp:
            assert resp.status == 200
            out = json.loads(resp.read().decode())
            assert out["output"] == "/*fmt*/ int x = 1;", out

        # 5. Replay exact nonce -> 401
        r = urllib.request.Request(
            f"{base}/v1/format", data=raw,
            headers={"Content-Type": "application/json", "Authorization": f"Bearer {token}", **sh},
            method="POST",
        )
        try:
            urllib.request.urlopen(r, timeout=5)
            raise AssertionError("expected replay rejection")
        except urllib.error.HTTPError as e:
            assert e.code == 401, e.code

        # 6. Tampered body -> 401
        _, sh2 = _sign(sess_key, "POST", "/v1/format", {"text": "int x = 1;"})
        r = urllib.request.Request(
            f"{base}/v1/format", data=b'{"text":"int x = 999;"}',
            headers={"Content-Type": "application/json", "Authorization": f"Bearer {token}", **sh2},
            method="POST",
        )
        try:
            urllib.request.urlopen(r, timeout=5)
            raise AssertionError("expected tamper rejection")
        except urllib.error.HTTPError as e:
            assert e.code == 401, e.code

        # 7. Stale timestamp -> 401
        raw3, sh3 = _sign(sess_key, "POST", "/v1/format", body, ts=int(time.time()) - 120)
        r = urllib.request.Request(
            f"{base}/v1/format", data=raw3,
            headers={"Content-Type": "application/json", "Authorization": f"Bearer {token}", **sh3},
            method="POST",
        )
        try:
            urllib.request.urlopen(r, timeout=5)
            raise AssertionError("expected stale timestamp rejection")
        except urllib.error.HTTPError as e:
            assert e.code == 401, e.code

        # 8. Feedback logging
        fb_body = {"spoken": "int x equals 1", "cpp": "int x = 1;"}
        raw4, sh4 = _sign(sess_key, "POST", "/v1/feedback", fb_body)
        r = urllib.request.Request(
            f"{base}/v1/feedback", data=raw4,
            headers={"Content-Type": "application/json", "Authorization": f"Bearer {token}", **sh4},
            method="POST",
        )
        with urllib.request.urlopen(r, timeout=5) as resp:
            assert resp.status == 200
        with open(fb_file) as f:
            line = json.loads(f.readline())
            assert line["spoken"] == "int x equals 1" and line["device_id"] == "mac-test"

        srv.shutdown()
    ollama.shutdown()
    print("ALL 8 SECURITY & PROTOCOL TESTS PASSED")


if __name__ == "__main__":
    run_tests()
