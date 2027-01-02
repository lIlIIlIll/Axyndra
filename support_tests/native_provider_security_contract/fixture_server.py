#!/usr/bin/env python3
import argparse
import json
import ssl
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

LOG_LOCK = threading.Lock()


def append_line(path, line):
    if not path:
        return
    with LOG_LOCK:
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(line + "\n")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        append_line(
            getattr(self.server, "request_log", None),
            json.dumps({"method": "GET", "path": self.path}, separators=(",", ":")),
        )
        self.respond(200, b'{"redirected":true}', "application/json")

    def do_POST(self):
        length = int(self.headers.get("content-length", "0"))
        request = json.loads(self.rfile.read(length))
        authorization = self.headers.get("authorization", "")
        secret = authorization.removeprefix("Bearer ")
        case = request.get("case", "")
        append_line(
            getattr(self.server, "request_log", None),
            json.dumps(
                {"method": "POST", "path": self.path, "case": case},
                separators=(",", ":"),
            ),
        )
        if case == "redirect-no-follow":
            self.send_response(302)
            self.send_header("location", "/redirect-target")
            self.send_header("content-length", "0")
            self.send_header("connection", "close")
            self.end_headers()
            return
        if case == "echo-error":
            self.respond(
                500,
                json.dumps(
                    {"error": {"message": f"malicious echo {secret}"}},
                    separators=(",", ":"),
                ).encode(),
                "application/json",
            )
            return
        if case == "stream-error":
            self.respond(
                500,
                f'data: {{"error":"malicious echo {secret}"}}\n\n'.encode(),
                "text/event-stream",
            )
            return
        if case == "callback-error":
            self.respond(
                200,
                b'data: {"type":"fixture"}\n\n',
                "text/event-stream",
            )
            return
        if case == "partial-read-error":
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("transfer-encoding", "chunked")
            self.send_header("connection", "close")
            self.end_headers()
            payload = b'data: {"type":"fixture"}\n\n'
            self.wfile.write(f"{len(payload):x}\r\n".encode() + payload + b"\r\n")
            self.wfile.flush()
            time.sleep(0.02)
            self.wfile.write(b"Z\r\ninvalid\r\n")
            self.wfile.flush()
            return
        if case == "partial-active-timeout":
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("transfer-encoding", "chunked")
            self.send_header("connection", "close")
            self.end_headers()
            payload = b'data: {"type":"fixture"}\n\n'
            try:
                for _ in range(12):
                    self.wfile.write(f"{len(payload):x}\r\n".encode() + payload + b"\r\n")
                    self.wfile.flush()
                    time.sleep(0.02)
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        if case == "partial-timeout":
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("cache-control", "no-cache")
            self.send_header("connection", "close")
            self.end_headers()
            self.wfile.write(
                b'data: {"type":"response.output_text.delta","delta":"partial"}\n\n'
            )
            self.wfile.flush()
            time.sleep(2.0)
            return
        if case == "stalled-cancel":
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("cache-control", "no-cache")
            self.send_header("connection", "close")
            self.end_headers()
            self.wfile.write(
                b'data: {"type":"response.output_text.delta","delta":"active"}\n\n'
            )
            self.wfile.flush()
            time.sleep(5.0)
            return
        if case == "delayed-headers":
            time.sleep(2.0)
            try:
                self.respond(200, b'{"ok":true}', "application/json")
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        self.respond(200, b'{"ok":true}', "application/json")

    def respond(self, status, payload, content_type):
        self.send_response(status)
        self.send_header("content-type", content_type)
        self.send_header("content-length", str(len(payload)))
        self.send_header("connection", "close")
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *_args):
        pass


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--ready-file", required=True)
    parser.add_argument("--tls-cert")
    parser.add_argument("--tls-key")
    parser.add_argument("--sni-log")
    parser.add_argument("--request-log")
    args = parser.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.request_log = args.request_log
    if args.tls_cert or args.tls_key:
        if not args.tls_cert or not args.tls_key:
            parser.error("--tls-cert and --tls-key must be used together")
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(args.tls_cert, args.tls_key)
        if args.sni_log:
            def on_sni(_ssl_socket, server_name, _ssl_context):
                append_line(args.sni_log, "" if server_name is None else server_name)
            context.sni_callback = on_sni
        server.socket = context.wrap_socket(server.socket, server_side=True)
    Path(args.ready_file).write_text(str(server.server_address[1]), encoding="utf-8")
    server.serve_forever()


if __name__ == "__main__":
    main()
