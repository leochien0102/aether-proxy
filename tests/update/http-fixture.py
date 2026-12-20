#!/usr/bin/env python3
"""Bind once, publish only after listen, hold the socket until process exit."""
import functools
import http.server
import os
from pathlib import Path
import sys

ready, directory, target = sys.argv[1:]


class Redirect(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(302)
        self.send_header('Location', f'http://127.0.0.1:{target}{self.path}')
        self.send_header('Content-Length', '0')
        self.end_headers()


handler = Redirect if target else functools.partial(http.server.SimpleHTTPRequestHandler, directory=directory)
with http.server.HTTPServer(('127.0.0.1', 0), handler) as server:
    pending = Path(ready + '.new')
    pending.write_text(str(server.server_port) + '\n')
    os.replace(pending, ready)
    server.serve_forever()
