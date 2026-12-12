import json
from http.server import BaseHTTPRequestHandler, HTTPServer

ITEMS = [
    {"id": 1, "name": "alpha", "active": True},
    {"id": 2, "name": "beta", "active": False},
    {"id": 3, "name": "gamma", "active": True},
]


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/health":
            self._send_json(200, {"status": "ok"})
            return
        if self.path.startswith("/items"):
            # BUG: ignores ?active=true filter
            self._send_json(200, {"items": ITEMS})
            return
        self._send_json(404, {"error": "not found"})

    def _send_json(self, code, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    HTTPServer(("0.0.0.0", 8000), Handler).serve_forever()
