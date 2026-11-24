"""A CLI with side effects: `signup NAME` mails a welcome message and posts a
webhook. The SMTP server and webhook URL come from the environment."""
import json
import os
import smtplib
import sys
import urllib.request
from email.message import EmailMessage

MAILS = 1  # the buggy copy in the e2e test sets 2


def signup(user):
    msg = EmailMessage()
    msg["From"] = "noreply@example.com"
    msg["To"] = user + "@example.com"
    msg["Subject"] = "Welcome, " + user
    msg.set_content("Hello " + user + "!\nYour account is ready.\n")
    with smtplib.SMTP(os.environ["SMTP_HOST"], int(os.environ["SMTP_PORT"]), timeout=10) as s:
        for _ in range(MAILS):
            s.send_message(msg)
    body = json.dumps({"event": "signup", "user": user}).encode()
    req = urllib.request.Request(os.environ["WEBHOOK_URL"] + "/events", data=body, headers={"Content-Type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, timeout=10) as r:
        r.read()
    print("signed up " + user)


def main(argv):
    if len(argv) >= 2 and argv[0] == "signup":
        signup(argv[1])
        return 0
    if argv and argv[0] == "count":
        print(len(argv) - 1)
        return 0
    print("usage: signup NAME | count ARGS...", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
