#!/usr/bin/env python3
"""Serves one Git repo over HTTP, read-only and without a login.

Usage: serve-repo.py <address> <port> <repo>

Only what Flux needs of https://git-scm.com/docs/http-protocol
"""

import subprocess
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

address, port, repo = sys.argv[1:]


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.endswith("/info/refs?service=git-upload-pack"):
            refs = self.upload_pack("--http-backend-info-refs")
            self.answer("advertisement", b"001e# service=git-upload-pack\n0000" + refs)
        else:
            self.send_error(404)

    def do_POST(self):
        if self.path.endswith("/git-upload-pack"):
            request = self.rfile.read(int(self.headers["Content-Length"]))
            self.answer("result", self.upload_pack("--stateless-rpc", request))
        else:
            self.send_error(404)

    def upload_pack(self, option, request=b""):
        command = ["git", "upload-pack", option, repo]
        return subprocess.run(command, input=request, stdout=subprocess.PIPE).stdout

    def answer(self, kind, body):
        self.send_response(200)
        self.send_header("Content-Type", f"application/x-git-upload-pack-{kind}")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


ThreadingHTTPServer((address, int(port)), Handler).serve_forever()
