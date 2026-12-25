#!/usr/bin/env python3
"""Serve the simulator's web build locally: python3 serve.py [dir] [port].

A plain static server; it only adds no-cache headers so a rebuild shows
up on reload. Binds to 127.0.0.1.
"""
import functools
import http.server
import sys


class Handler(http.server.SimpleHTTPRequestHandler):
    extensions_map = {**http.server.SimpleHTTPRequestHandler.extensions_map,
                      ".wasm": "application/wasm", ".js": "text/javascript"}

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        super().end_headers()


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else "dist"
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 8080
    handler = functools.partial(Handler, directory=root)
    with http.server.ThreadingHTTPServer(("127.0.0.1", port), handler) as httpd:
        print(f"ezOS simulator: http://127.0.0.1:{port}/")
        httpd.serve_forever()


if __name__ == "__main__":
    main()
