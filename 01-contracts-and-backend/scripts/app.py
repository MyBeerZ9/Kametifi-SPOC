"""KametiFi hosted backend: ML Risk Engine + B2B2C Gateway in one HTTP service.

Routes
  GET  /                              service index
  GET  /health        POST /score     ML Risk Engine   (local: :8099)
  GET  /api/v1/health                 B2B2C Gateway    (local: :8100)
  POST /api/v1/merchant/eligibility
  POST /api/v1/merchant/disburse

Reads PORT and binds 0.0.0.0 (Embarko / any PaaS). Locally:  PORT=8080 python3 app.py
"""
import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from ml_api_server import MLHandler
from embedded_gateway import EmbeddedHandler


def _pick(path):
    return EmbeddedHandler if path.startswith("/api/") else MLHandler


class Router(BaseHTTPRequestHandler):
    def _delegate(self, method):
        handler_cls = _pick(self.path)
        fn = getattr(handler_cls, method, None)
        if fn is None:
            self.send_error(405)
            return
        fn(self)

    def __getattr__(self, name):
        # Lets MLHandler/EmbeddedHandler helper methods (_send_json etc.) resolve on this instance.
        cls = _pick(self.__dict__.get("path", "/"))
        attr = getattr(cls, name)
        return attr.__get__(self, type(self)) if callable(attr) else attr

    def do_GET(self):
        if self.path in ("/", ""):
            body = json.dumps({
                "service": "kametifi-backend",
                "ml_engine": ["GET /health", "POST /score"],
                "gateway": ["GET /api/v1/health", "POST /api/v1/merchant/eligibility", "POST /api/v1/merchant/disburse"],
            }).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self._delegate("do_GET")

    def do_POST(self):
        self._delegate("do_POST")

    def do_OPTIONS(self):
        self._delegate("do_OPTIONS")


if __name__ == "__main__":
    port = int(os.environ.get("PORT", "8080"))
    srv = ThreadingHTTPServer(("0.0.0.0", port), Router)
    print(f"KametiFi backend listening on 0.0.0.0:{port}")
    srv.serve_forever()
