#!/usr/bin/env python3
"""Independent fixture test for axyndra-http-worker.

Usage:
    python3 tools/http_worker/test_http_worker.py /path/to/axyndra-http-worker
"""

from __future__ import annotations

import http.client
import http.server
import os
import socketserver
import subprocess
import sys
import threading
import unittest


class ThreadedHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class FixtureState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.requests: list[dict] = []
        self.proxy_hits: int = 0

    def record(self, entry: dict) -> None:
        with self.lock:
            self.requests.append(entry)

    def clear(self) -> None:
        with self.lock:
            self.requests.clear()
            self.proxy_hits = 0


def make_origin_handler(state: FixtureState):
    class OriginHandler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args) -> None:  # noqa: A002
            pass

        def _read_body(self) -> bytes:
            length = int(self.headers.get("Content-Length", "0"))
            return self.rfile.read(length) if length > 0 else b""

        def _handle(self) -> None:
            body = self._read_body()
            state.record({
                "method": self.command,
                "path": self.path,
                "headers": {k.lower(): v for k, v in self.headers.items()},
                "body": body,
            })
            if self.path == "/small":
                payload = b'{"ok":true}'
                self.send_response(200, "OK")
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
            elif self.path == "/not-found":
                payload = b"missing"
                self.send_response(404, "Not Found")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
            elif self.path == "/redirect":
                self.send_response(302, "Found")
                self.send_header("Location", "/attacker")
                self.send_header("Content-Length", "0")
                self.end_headers()
            elif self.path == "/echo":
                self.send_response(200, "OK")
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            elif self.path == "/stream-chunked":
                self.send_response(200, "OK")
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Encoding", "identity")
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                for chunk in (b"data: one\n\n", b"data: two\n\n"):
                    self.wfile.write(f"{len(chunk):x}\r\n".encode("ascii") + chunk + b"\r\n")
                    self.wfile.flush()
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
            elif self.path == "/big":
                payload = b"x" * 2048
                self.send_response(200, "OK")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
            else:
                self.send_response(500, "Unexpected")
                self.send_header("Content-Length", "0")
                self.end_headers()

        def do_GET(self) -> None:  # noqa: N802
            self._handle()

        def do_POST(self) -> None:  # noqa: N802
            self._handle()

    return OriginHandler


def make_proxy_handler(state: FixtureState, origin_port: int):
    class ProxyHandler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args) -> None:  # noqa: A002
            pass

        def _forward(self) -> None:
            with state.lock:
                state.proxy_hits += 1
            # Expect absolute-form URI targeting the local origin.
            target = self.path
            prefix = f"http://127.0.0.1:{origin_port}"
            if not target.startswith(prefix):
                self.send_response(403, "Forbidden")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            rel = target[len(prefix):] or "/"
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length) if length > 0 else None
            conn = http.client.HTTPConnection("127.0.0.1", origin_port, timeout=5)
            try:
                fwd_headers = {k: v for k, v in self.headers.items() if k.lower() != "proxy-connection"}
                conn.request(self.command, rel, body=body, headers=fwd_headers)
                resp = conn.getresponse()
                data = resp.read()
                if rel == "/legacy":
                    self.wfile.write(b"HTTP/1.0 200 OK\r\nContent-Length: 3\r\n\r\nold")
                    self.close_connection = True
                    return
                self.send_response(resp.status, resp.reason)
                for k, v in resp.getheaders():
                    if k.lower() == "content-length":
                        continue
                    self.send_header(k, v)
                if resp.getheader("Transfer-Encoding", "").lower() != "chunked":
                    self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                if resp.chunked:
                    # http.client removes framing. Reframe before forwarding the chunked response.
                    if data:
                        self.wfile.write(f"{len(data):x}\r\n".encode("ascii") + data + b"\r\n")
                    self.wfile.write(b"0\r\n\r\n")
                else:
                    self.wfile.write(data)
            finally:
                conn.close()

        def do_GET(self) -> None:  # noqa: N802
            self._forward()

        def do_POST(self) -> None:  # noqa: N802
            self._forward()

    return ProxyHandler


WORKER_BIN = ""


class HttpWorkerFixtureTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.state = FixtureState()
        cls.origin = ThreadedHTTPServer(("127.0.0.1", 0), make_origin_handler(cls.state))
        cls.origin_port = cls.origin.server_address[1]
        cls.proxy = ThreadedHTTPServer(("127.0.0.1", 0), make_proxy_handler(cls.state, cls.origin_port))
        cls.proxy_port = cls.proxy.server_address[1]
        cls.origin_thread = threading.Thread(target=cls.origin.serve_forever, daemon=True)
        cls.proxy_thread = threading.Thread(target=cls.proxy.serve_forever, daemon=True)
        cls.origin_thread.start()
        cls.proxy_thread.start()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.proxy.shutdown()
        cls.origin.shutdown()
        cls.proxy.server_close()
        cls.origin.server_close()

    def setUp(self) -> None:
        self.state.clear()

    def _run(self, args: list[str], *, proxy: str | None = "default", stdin: bytes | None = None) -> subprocess.CompletedProcess:
        env = {"PATH": "/usr/bin:/bin", "HOME": "/tmp"}
        if proxy == "default":
            env["HTTP_PROXY"] = f"http://127.0.0.1:{self.proxy_port}"
        elif proxy is not None:
            env["HTTP_PROXY"] = proxy
        return subprocess.run(
            [WORKER_BIN, *args],
            input=stdin,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            timeout=10,
            check=False,
        )

    def _url(self, path: str) -> str:
        return f"http://127.0.0.1:{self.origin_port}{path}"

    def test_legacy_response_is_not_reported_as_http11(self) -> None:
        proc = self._run(["--method", "GET", "--url", self._url("/legacy"), "--max-bytes", "3", "--stream"])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        head, _, body = proc.stdout.partition(b"\r\n\r\n")
        self.assertTrue(head.startswith(b"HTTP/1.0 200 OK\r\n"))
        self.assertEqual(body, b"old")

    def test_small_get_via_proxy(self) -> None:
        proc = self._run(["--method", "GET", "--url", self._url("/small"), "--max-bytes", "1024"])
        self.assertEqual(proc.returncode, 0, proc.stderr.decode("utf-8", "replace"))
        self.assertEqual(proc.stdout, b'{"ok":true}\n200')
        self.assertGreaterEqual(self.state.proxy_hits, 1)

    def test_small_post_default_content_type_and_empty_header(self) -> None:
        proc = self._run([
            "--method", "POST",
            "--url", self._url("/echo"),
            "--max-bytes", "1024",
            "--header", "X-Empty:",
            "--body", '{"a":1}',
        ])
        self.assertEqual(proc.returncode, 0, proc.stderr.decode("utf-8", "replace"))
        self.assertEqual(proc.stdout, b'{"a":1}\n200')
        req = self.state.requests[-1]
        self.assertIn("x-empty", req["headers"])
        self.assertEqual(req["headers"]["x-empty"], "")
        self.assertEqual(req["headers"].get("content-type"), "application/x-www-form-urlencoded")

    def test_small_404_and_redirect_not_followed(self) -> None:
        nf = self._run(["--method", "GET", "--url", self._url("/not-found"), "--max-bytes", "1024"])
        self.assertEqual(nf.returncode, 0)
        self.assertEqual(nf.stdout, b"missing\n404")

        rd = self._run(["--method", "GET", "--url", self._url("/redirect"), "--max-bytes", "1024"])
        self.assertEqual(rd.returncode, 0)
        self.assertEqual(rd.stdout, b"\n302")
        self.assertEqual([r["path"] for r in self.state.requests], ["/not-found", "/redirect"])

    def test_stream_chunked_response_and_post_stdin(self) -> None:
        proc = self._run(["--method", "GET", "--url", self._url("/stream-chunked"), "--max-bytes", "4096", "--stream"])
        self.assertEqual(proc.returncode, 0, proc.stderr.decode("utf-8", "replace"))
        head, sep, body = proc.stdout.partition(b"\r\n\r\n")
        self.assertEqual(sep, b"\r\n\r\n")
        head_text = head.decode("latin-1")
        self.assertTrue(head_text.startswith("HTTP/1.1 200 "))
        self.assertIn("content-encoding: identity", head_text.lower())
        self.assertNotIn("transfer-encoding:", head_text.lower())
        self.assertEqual(body, b"data: one\n\ndata: two\n\n")

        raw = b"\x00\x01binary-body\xfe\xff"
        post = self._run(
            ["--method", "POST", "--url", self._url("/echo"), "--max-bytes", "4096", "--stream"],
            stdin=raw,
        )
        self.assertEqual(post.returncode, 0, post.stderr.decode("utf-8", "replace"))
        _, _, echoed = post.stdout.partition(b"\r\n\r\n")
        self.assertEqual(echoed, raw)
        self.assertNotIn("expect", self.state.requests[-1]["headers"])

    def test_response_budget_is_independent_of_stream_upload(self) -> None:
        data = b"x" * 4096
        for path, limit, success in [("/small", 11, True), ("/small", 10, False), ("/big", 1024, False)]:
            with self.subTest(path=path, limit=limit):
                self.state.clear()
                result = self._run(["--method", "POST", "--url", self._url(path), "--stream",
                                    "--max-bytes", str(limit)], stdin=data)
                self.assertEqual([r["body"] for r in self.state.requests], [data])
                self.assertEqual(result.returncode == 0, success, result.stderr)
                response = result.stdout.partition(b"\r\n\r\n")[2]
                self.assertLessEqual(len(response), limit)
                if success:
                    self.assertEqual(response, b'{"ok":true}')

    def test_max_bytes_exceeded_fails(self) -> None:
        proc = self._run(["--method", "GET", "--url", self._url("/big"), "--max-bytes", "1024"])
        self.assertNotEqual(proc.returncode, 0)

    def test_missing_or_non_loopback_proxy_fails_without_direct_connect(self) -> None:
        missing = self._run(["--method", "GET", "--url", self._url("/small"), "--max-bytes", "1024"], proxy=None)
        self.assertNotEqual(missing.returncode, 0)
        bad = self._run(["--method", "GET", "--url", self._url("/small"), "--max-bytes", "1024"], proxy="http://example.com:8080")
        self.assertNotEqual(bad.returncode, 0)
        self.assertEqual(len(self.state.requests), 0)

    def test_rejects_curl_flag_and_hides_secret_on_error(self) -> None:
        secret = "super-secret-token-xyz"
        bad_flag = self._run(["-q", "--method", "GET", "--url", self._url("/small"), "--max-bytes", "1024"])
        self.assertNotEqual(bad_flag.returncode, 0)

        err = self._run(
            ["--method", "GET", "--url", self._url("/big"), "--max-bytes", "64",
             "--header", f"Authorization: Bearer {secret}"],
        )
        self.assertNotEqual(err.returncode, 0)
        self.assertNotIn(secret.encode("utf-8"), err.stderr)


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("usage: test_http_worker.py /path/to/axyndra-http-worker", file=sys.stderr)
        sys.exit(2)
    WORKER_BIN = sys.argv.pop(1)
    unittest.main(verbosity=2)
