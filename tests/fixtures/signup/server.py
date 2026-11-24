"""An HTTP server with side effects: POST /signup?user=NAME mails a welcome
message; GET /health has none. PORT, SMTP_HOST and SMTP_PORT come from the
environment."""
import os
import smtplib
from email.message import EmailMessage
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

MAILS = 1


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, text):
        body = text.encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.reply(200, "ok\n")

    def do_POST(self):
        u = urlparse(self.path)
        user = parse_qs(u.query).get("user", ["?"])[0]
        msg = EmailMessage()
        msg["From"] = "noreply@example.com"
        msg["To"] = user + "@example.com"
        msg["Subject"] = "Welcome, " + user
        msg.set_content("Hello " + user + "!\n")
        with smtplib.SMTP(os.environ["SMTP_HOST"], int(os.environ["SMTP_PORT"]), timeout=10) as s:
            for _ in range(MAILS):
                s.send_message(msg)
        self.reply(201, "created " + user + "\n")


HTTPServer(("127.0.0.1", int(os.environ["PORT"])), Handler).serve_forever()
