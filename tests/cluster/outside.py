#!/usr/bin/env python3
"""Plays what the cluster reaches outside it: Discord, the machine that waits for a
sign of life, and GitHub's list of pull requests.

Usage: outside.py <address> <port> <file for what it gets>

It writes one line per request: its path, and the text of a message as JSON. Lines from
Alertmanager, which can send at any time, start with "alert".
"""

import json
import sys
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

address, port, log = sys.argv[1:]


def pull_request(title, branch, days):
    opened = datetime.now(timezone.utc) - timedelta(days=days)
    return {
        "title": title,
        "html_url": "https://example.com/pull",
        "head": {"ref": branch},
        "user": {"login": "renovate[bot]"},
        "created_at": opened.strftime("%Y-%m-%dT%H:%M:%SZ"),
    }


PULL_REQUESTS = [
    pull_request("Update Talos", "renovate/siderolabs-talos-1.x", 22),
    pull_request("Update Kubernetes", "renovate/kubernetes-kubernetes-1.x", 20),
]


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        path = urlparse(self.path).path
        self.write_down(path)
        self.answer(json.dumps(PULL_REQUESTS if path == "/pulls" else {}).encode())

    def do_POST(self):
        message = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if embeds := message.get("embeds"):
            self.write_down("alert", self.path, json.dumps(f"{embeds[0]['title']}: {embeds[0]['description']}"))
        else:
            self.write_down(self.path, json.dumps(message["content"]))
        self.answer(b"")

    def write_down(self, *parts):
        with open(log, "a") as file:
            print(*parts, file=file)

    def answer(self, body):
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


ThreadingHTTPServer((address, int(port)), Handler).serve_forever()
