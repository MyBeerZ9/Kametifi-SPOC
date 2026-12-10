import json
import threading
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from ml_risk_engine import (
    generate_balanced_dataset,
    fit_logistic_and_platt,
    LiveStreamingEngine,
    deterministic_fallback_tick,
    _sanitize_float,
)

# KametiFi Embedded B2B2C Gateway API (Port 8100)
# Wraps ML Risk Engine + TransitionGateway INR<->USDC + e-NACH/UPI Autopay routing
# behind simple REST endpoints so POS, billing apps, and WhatsApp bots can embed
# KametiFi with zero Web3/wallet/gas complexity for the end merchant.

FX_INR_PER_USDC = 84.50
RAMP_FEE_BPS = 50  # 0.50%

X, y = generate_balanced_dataset(2400, seed=7)
MODEL = fit_logistic_and_platt(X[:1800], y[:1800])
ENGINE = LiveStreamingEngine(MODEL)
LOCK = threading.Lock()
TICK = 0


def compute_merchant_offer(payload: dict) -> dict:
    global TICK
    monthly_inr = _sanitize_float(payload.get("monthly_inflow_inr", 180000.0), 180000.0, lo=10000.0, hi=5e7)
    inflow_cv = _sanitize_float(payload.get("inflow_cv_30d", 0.18), 0.18, lo=0.02, hi=1.5)
    bounces = _sanitize_float(payload.get("enach_bounces_90d", 0.0), 0.0, lo=0.0, hi=20.0)
    requested_inr = _sanitize_float(payload.get("requested_inr", 50000.0), 50000.0, lo=5000.0, hi=2e6)
    tenure_days = int(_sanitize_float(payload.get("tenure_days", 90), 90, lo=30, hi=365))

    monthly_usdc = monthly_inr / FX_INR_PER_USDC
    row = [monthly_usdc, inflow_cv, bounces, 0.20, 1.0]

    with LOCK:
        TICK += 1
        tid = TICK
        try:
            ml_out = ENGINE.process_tick(tid, row, FX_INR_PER_USDC, 0.45)
        except Exception:
            ml_out = deterministic_fallback_tick(tid, row, 0.45, ENGINE.prev_vcs)

    # Translate internal ML risk (p_default_cal, vcs_mult) into plain INR credit terms
    p_def = ml_out["p_default_cal"]
    vcs = ml_out["vcs_mult"]
    max_limit_inr = round((monthly_inr * 0.65) * vcs, -2)
    approved_inr = round(min(requested_inr, max(5000.0, max_limit_inr)), -2)

    # Risk-adjusted APR (14% base + risk spread)
    apr_pct = round(min(26.0, 14.0 + p_def * 18.0), 2)
    total_repay_inr = round(approved_inr * (1.0 + (apr_pct / 100.0) * (tenure_days / 365.0)), 2)
    num_emis = max(1, tenure_days // 30)
    monthly_emi_inr = round(total_repay_inr / num_emis, 2)
    mandate_rail = "UPI Autopay" if monthly_emi_inr <= 15000.0 else "NPCI e-NACH"

    return {
        "eligible": p_def < 0.75 and not ml_out["stress_mode"],
        "approved_inr": approved_inr,
        "max_limit_inr": max_limit_inr,
        "apr_pct": apr_pct,
        "tenure_days": tenure_days,
        "monthly_emi_inr": monthly_emi_inr,
        "total_repay_inr": total_repay_inr,
        "mandate_rail": mandate_rail,
        "gas_sponsored_erc4337": True,
        "internal_telemetry": {
            "p_default_cal": p_def,
            "vcs_mult": vcs,
            "eta_fx": ml_out["eta_fx"],
            "fallback_used": ml_out["fallback_used"],
            "top_reason": ml_out["top_reason"],
        },
    }


def execute_embedded_disbursal(payload: dict) -> dict:
    amount_inr = _sanitize_float(payload.get("approved_inr", 50000.0), 50000.0, lo=5000.0, hi=2e6)
    emi_inr = _sanitize_float(payload.get("monthly_emi_inr", 17500.0), 17500.0, lo=500.0, hi=1e6)
    upi_or_bank = str(payload.get("payout_destination", "merchant@upi"))[:64]
    mandate_rail = "UPI Autopay" if emi_inr <= 15000.0 else "NPCI e-NACH"
    net_inr = round(amount_inr * (1.0 - RAMP_FEE_BPS / 10000.0), 2)
    return {
        "status": "DISBURSED",
        "loan_reference": f"KMT-{uuid.uuid4().hex[:10].upper()}",
        "gross_inr": amount_inr,
        "ramp_fee_inr": round(amount_inr - net_inr, 2),
        "net_inr_credited": net_inr,
        "payout_destination": upi_or_bank,
        "repayment_mandate": mandate_rail,
        "ramp_provider": "OnMeta (Failover: Transak/Xflow)",
    }


class EmbeddedHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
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
        if self.path == "/api/v1/health":
            self._send_json(200, {"status": "ok", "service": "kametifi-embedded-gateway", "port": 8100})
        else:
            self._send_json(404, {"error": "not_found"})

    def do_POST(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
            data = json.loads((self.rfile.read(max(0, length)).decode("utf-8")) or "{}")
            if not isinstance(data, dict):
                return self._send_json(400, {"error": "json_object_required"})
        except Exception:
            return self._send_json(400, {"error": "invalid_json"})

        if self.path == "/api/v1/merchant/eligibility":
            return self._send_json(200, compute_merchant_offer(data))
        if self.path == "/api/v1/merchant/disburse":
            return self._send_json(200, execute_embedded_disbursal(data))
        return self._send_json(404, {"error": "not_found"})


def create_embedded_server(host="127.0.0.1", port=8100):
    return ThreadingHTTPServer((host, port), EmbeddedHandler)


if __name__ == "__main__":
    srv = create_embedded_server("127.0.0.1", 8100)
    print("KametiFi Embedded Merchant Gateway listening on http://127.0.0.1:8100")
    srv.serve_forever()
