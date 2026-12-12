#!/usr/bin/env python3
"""Loopback-only fixture server for test/verify-upstream-release.sh.

Maps any request path onto FIXTURE_ROOT/<path> (no scheme/host logic — the
curl wrapper in scripts/verify-upstream-release.sh already flattened
"https://<host>/<rest>" onto "<base>/<rest>"). Binds 127.0.0.1 on an
ephemeral port and writes the chosen port to $FIXTURE_ROOT/port. Serves
nothing that is not under FIXTURE_ROOT; exits when FIXTURE_SHUTDOWN=1 is
set by the test's trap.
"""
import os
import signal
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.environ["FIXTURE_ROOT"]


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        rel = self.path.split("?", 1)[0].lstrip("/")
        target = os.path.realpath(os.path.join(ROOT, rel))
        root = os.path.realpath(ROOT)
        if not target.startswith(root + os.sep):
            self.send_error(403)
            return
        if not os.path.isfile(target):
            self.send_error(404)
            return
        with open(target, "rb") as fh:
            body = fh.read()
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):  # noqa: A002 - stdlib signature
        # keep CI logs readable
        sys.stderr.write("fixture: " + (format % args) + "\n")


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    with open(os.path.join(ROOT, "port"), "w") as fh:
        fh.write(str(port))
    sys.stderr.write(f"fixture server on 127.0.0.1:{port}\n")

    def shutdown(signum, frame):
        sys.exit(0)

    signal.signal(signal.SIGTERM, shutdown)
    signal.signal(signal.SIGINT, shutdown)
    server.serve_forever()


if __name__ == "__main__":
    main()
