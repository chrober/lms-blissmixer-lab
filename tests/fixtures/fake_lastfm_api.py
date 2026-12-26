"""Local-only Last.fm fixture for real provider integration tests."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit
import json


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/ready":
            self.send_response(200)
            self.end_headers()
            return
        query = parse_qs(urlsplit(self.path).query)
        if query.get("api_key") != ["fixture-key"]:
            self.send_response(403)
            self.end_headers()
            return
        method = query.get("method", [""])[0].lower()
        if method == "artist.getsimilar":
            body = {"similarartists": {"artist": [{"name": "Artist", "match": 0.8}]}}
        elif method == "track.getsimilar":
            body = {"similartracks": {"track": [{"name": "Matched", "artist": {"name": "Artist"}, "match": 0.5}]}}
        else:
            self.send_response(400)
            self.end_headers()
            return
        data = json.dumps(body).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "max-age=3600")
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_args):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", 19358), Handler).serve_forever()
