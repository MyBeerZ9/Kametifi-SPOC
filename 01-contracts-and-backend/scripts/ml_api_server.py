import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import numpy as np
from ml_risk_engine import (
    generate_balanced_dataset,
    fit_logistic_and_platt,
    predict_calibrated,
    brier_and_ece,
    LiveStreamingEngine,
    deterministic_fallback_tick,
    _sanitize_float,
)

X, y = generate_balanced_dataset(2400, seed=7)
MODEL = fit_logistic_and_platt(X[:1800], y[:1800])
VAL_PROBS = np.array([predict_calibrated(MODEL, r)[0] for r in X[1800:]])
BRIER, ECE = brier_and_ece(y[1800:], VAL_PROBS)
ENGINE = LiveStreamingEngine(MODEL)
STATE_LOCK = threading.Lock()
TICK_COUNTER = 0


class MLHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        # Suppress noisy default stderr request logs during tests/polling
        return

    def _send_json(self, code, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")
        self.end_headers()
        self.wfile.write(body)

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")
        self.end_headers()

    def do_GET(self):
        if self.path == "/health":
            self._send_json(200, {
                "status": "ok",
                "brier_score": round(BRIER, 4),
                "ece": round(ECE, 4),
                "fallback_ready": True,
            })
        else:
            self._send_json(404, {"error": "not_found"})

    def do_POST(self):
        global TICK_COUNTER
        if self.path != "/score":
            return self._send_json(404, {"error": "not_found"})

        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            return self._send_json(400, {"error": "invalid_content_length"})

        raw_body = self.rfile.read(max(0, length))
        try:
            data = json.loads(raw_body.decode("utf-8") or "{}")
            if not isinstance(data, dict):
                return self._send_json(400, {"error": "json_object_required"})
        except Exception:
            return self._send_json(400, {"error": "invalid_json"})

        with STATE_LOCK:
            TICK_COUNTER += 1
            tid = TICK_COUNTER
            row = [
                _sanitize_float(data.get("monthly_inflow_usdc", 2000.0), 2000.0, lo=0.0, hi=1e7),
                _sanitize_float(data.get("inflow_cv_30d", 0.20), 0.20, lo=0.0, hi=2.0),
                _sanitize_float(data.get("enach_bounces_90d", 0.0), 0.0, lo=0.0, hi=50.0),
                _sanitize_float(data.get("circle_cluster_corr", 0.20), 0.20, lo=0.0, hi=1.0),
                _sanitize_float(data.get("zk_verified", 1.0), 1.0, lo=0.0, hi=1.0),
            ]
            fx_spot = _sanitize_float(data.get("fx_spot", 84.50), 84.50, lo=1.0, hi=500.0)
            util_ratio = _sanitize_float(data.get("util_ratio", 0.45), 0.45, lo=0.0, hi=1.0)
            try:
                out = ENGINE.process_tick(tid, row, fx_spot, util_ratio)
            except Exception:
                out = deterministic_fallback_tick(tid, row, util_ratio, ENGINE.prev_vcs)

        self._send_json(200, out)


def create_server(host="127.0.0.1", port=8099):
    return ThreadingHTTPServer((host, port), MLHandler)


if __name__ == "__main__":
    server = create_server("127.0.0.1", 8099)
    print(f"KametiFi Live ML Risk API listening on http://127.0.0.1:8099 (Brier={BRIER:.4f}, ECE={ECE:.4f})")
    server.serve_forever()
