#!/usr/bin/env python3
import argparse
import functools
import http.server
import json
import mimetypes
import urllib.parse
from pathlib import Path


ROOT = Path(__file__).resolve().parent


class Handler(http.server.SimpleHTTPRequestHandler):
    pack_dir: Path | None = None
    workspace_dir: Path | None = None

    def end_headers(self):
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.send_header("Cache-Control", "no-cache")
        super().end_headers()

    def do_GET(self):
        return self.handle_request()

    def do_HEAD(self):
        return self.handle_request()

    def handle_request(self):
        pack_rel = self.pack_route()
        if pack_rel is not None:
            if pack_rel == "manifest.json":
                return self.send_manifest()
            return self.send_external_file(self.pack_dir, pack_rel)
        ws_rel = self.workspace_route()
        if ws_rel is not None:
            return self.send_external_file(self.workspace_dir, ws_rel)
        if self.command == "HEAD":
            return super().do_HEAD()
        return super().do_GET()

    def workspace_route(self):
        path = urllib.parse.urlsplit(self.path).path
        if path.startswith("/workspace/"):
            return path.removeprefix("/workspace/")
        return None

    def pack_route(self):
        path = urllib.parse.urlsplit(self.path).path
        if path == "/pack/manifest.json":
            return "manifest.json"
        if path.startswith("/pack/"):
            return path.removeprefix("/pack/")
        return None

    def send_manifest(self):
        root = self.pack_dir
        if root is None:
            self.send_error(404, "directory not configured")
            return
        files = []
        for path in sorted(root.rglob("*")):
            if path.is_file() and path.name != "manifest.json":
                files.append(path.relative_to(root).as_posix())
        body = json.dumps({"files": files}, separators=(",", ":")).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def send_external_file(self, root: Path | None, rel: str):
        if root is None:
            self.send_error(404, "directory not configured")
            return
        rel = urllib.parse.unquote(rel.split("?", 1)[0])
        rel_path = Path(*[part for part in rel.split("/") if part and part != "."])
        full_path = (root / rel_path).resolve()
        try:
            full_path.relative_to(root)
        except ValueError:
            self.send_error(403, "invalid path")
            return
        if not full_path.is_file():
            self.send_error(404, "file not found")
            return
        ctype = mimetypes.guess_type(full_path.name)[0] or "application/octet-stream"
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(full_path.stat().st_size))
        self.end_headers()
        if self.command == "HEAD":
            return
        with full_path.open("rb") as file:
            while True:
                chunk = file.read(1024 * 1024)
                if not chunk:
                    break
                self.wfile.write(chunk)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8000)
    parser.add_argument("--pack", type=Path)
    parser.add_argument("--workspace", type=Path)
    args = parser.parse_args()

    handler = functools.partial(Handler, directory=str(ROOT))
    Handler.pack_dir = args.pack.resolve() if args.pack else None
    Handler.workspace_dir = args.workspace.resolve() if args.workspace else None
    if Handler.pack_dir and not Handler.pack_dir.is_dir():
        raise SystemExit(f"pack directory not found: {Handler.pack_dir}")
    if Handler.workspace_dir and not Handler.workspace_dir.is_dir():
        raise SystemExit(f"workspace directory not found: {Handler.workspace_dir}")

    httpd = http.server.ThreadingHTTPServer((args.host, args.port), handler)
    print(f"http://{args.host}:{args.port}/")
    if Handler.pack_dir:
        print(f"serving /pack from {Handler.pack_dir}")
    httpd.serve_forever()


if __name__ == "__main__":
    main()
