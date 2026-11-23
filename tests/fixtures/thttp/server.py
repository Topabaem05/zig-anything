"""thttp: a small HTTP server used as an "original" in zig-anything tests.

Routes:
  GET  /hello          200 text/plain  "hello\\n"
  GET  /upper?s=abc    200 text/plain  ASCII upper case of s
  GET  /div/A/B        200 application/json {"q": A // B}; 400 on B == 0 or bad numbers
  POST /echo           200 application/json {"len": <bytes>, "body": <text>}
  GET  /now            200 application/json {"time": <utc iso>, "pid": <pid>}
  anything else        404 text/plain  "not found\\n"
"""
import datetime
import json
import os
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlsplit


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, status, ctype, body):
        data = body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        url = urlsplit(self.path)
        parts = url.path.split("/")
        if url.path == "/hello":
            return self.send(200, "text/plain", "hello\n")
        if url.path == "/upper":
            s = parse_qs(url.query).get("s", [""])[0]
            return self.send(200, "text/plain", "".join(chr(ord(c) - 32) if "a" <= c <= "z" else c for c in s))
        if len(parts) == 4 and parts[1] == "div":
            try:
                a, b = int(parts[2]), int(parts[3])
            except ValueError:
                return self.send(400, "application/json", json.dumps({"error": "invalid integer"}))
            if b == 0:
                return self.send(400, "application/json", json.dumps({"error": "division by zero"}))
            return self.send(200, "application/json", json.dumps({"q": a // b}))
        if url.path == "/now":
            now = datetime.datetime.now(datetime.timezone.utc).isoformat()
            return self.send(200, "application/json", json.dumps({"time": now, "pid": os.getpid()}))
        return self.send(404, "text/plain", "not found\n")

    def do_POST(self):
        if self.path == "/echo":
            n = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(n).decode("utf-8", "replace")
            return self.send(200, "application/json", json.dumps({"len": n, "body": body}))
        return self.send(404, "text/plain", "not found\n")


HTTPServer(("127.0.0.1", int(os.environ.get("PORT", "8080"))), Handler).serve_forever()
