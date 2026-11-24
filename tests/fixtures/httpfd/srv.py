import os, json
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, code, body, ctype="application/json"):
        b = body.encode()
        self.send_response(code); self.send_header("Content-Type", ctype); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        if self.path == "/health": return self.reply(200, "ok", "text/plain")
        if self.path.startswith("/square"):
            n = int(self.path.split("n=")[1]); return self.reply(200, json.dumps({"n": n, "square": n * n}))
        self.reply(404, "missing", "text/plain")
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); body = self.rfile.read(n).decode()
        self.reply(201, json.dumps({"echo": body}))
HTTPServer(("127.0.0.1", int(os.environ["PORT"])), H).serve_forever()
