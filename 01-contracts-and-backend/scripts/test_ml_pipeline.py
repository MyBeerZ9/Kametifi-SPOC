import json
import math
import threading
import urllib.request
import urllib.error
import numpy as np
from ml_risk_engine import (
    generate_balanced_dataset,
    fit_logistic_and_platt,
    predict_calibrated,
    brier_and_ece,
    LiveStreamingEngine,
    deterministic_fallback_tick,
)
from ml_api_server import create_server


def run_step_by_step_tests():
    # Step 1: Data Generation & Split
    X, y = generate_balanced_dataset(2400, seed=7)
    assert X.shape == (2400, 5), f"Unexpected shape {X.shape}"
    assert 0.05 < y.mean() < 0.80, f"Degenerate default rate {y.mean()}"
    print("[PASS] Step 1: Dataset shape (2400, 5) & base default rate =", round(float(y.mean()), 4))

    # Step 2: Training & Platt Calibration Audit
    X_tr, y_tr, X_val, y_val = X[:1800], y[:1800], X[1800:], y[1800:]
    mdl = fit_logistic_and_platt(X_tr, y_tr)
    val_probs = np.array([predict_calibrated(mdl, row)[0] for row in X_val])
    brier, ece = brier_and_ece(y_val, val_probs)
    assert brier < 0.20, f"Brier too high: {brier}"
    assert ece < 0.08, f"ECE too high: {ece}"
    print(f"[PASS] Step 2: Platt Calibration verified (Brier={brier:.4f}, ECE={ece:.4f})")

    # Step 3: Monotonic Risk Ordering & Latency SLA (< 5 ms)
    engine = LiveStreamingEngine(mdl)
    r_healthy = engine.process_tick(1, np.array([2500.0, 0.12, 0.0, 0.10, 1.0]), 84.50, 0.40)
    r_medium  = engine.process_tick(2, np.array([1500.0, 0.35, 0.0, 0.40, 1.0]), 84.70, 0.65)
    r_high    = engine.process_tick(3, np.array([700.0,  0.70, 2.0, 0.85, 0.0]), 86.10, 0.85)
    assert r_healthy["p_default_cal"] < r_medium["p_default_cal"] < r_high["p_default_cal"], "Non-monotonic risk!"
    assert max(r_healthy["latency_ms"], r_medium["latency_ms"], r_high["latency_ms"]) < 5.0, "Latency > 5ms!"
    print(f"[PASS] Step 3: Monotonic risk ordering ({r_healthy['p_default_cal']} < {r_medium['p_default_cal']} < {r_high['p_default_cal']}) & <5ms latency")

    # Step 4: VCS Step Guard (<= 0.25) & eta_FX Bounds [0.02, 0.05]
    eng2 = LiveStreamingEngine(mdl)
    t1 = eng2.process_tick(1, np.array([600.0, 0.75, 3.0, 0.90, 0.0]), 88.00, 0.90)
    assert 1.0 - t1["vcs_mult"] <= 0.250001, f"VCS step guard violated: {t1['vcs_mult']}"
    assert 0.02 <= t1["eta_fx"] <= 0.05, f"eta_FX out of bounds: {t1['eta_fx']}"
    print(f"[PASS] Step 4: VCS step-guard <= 0.25 (VCS={t1['vcs_mult']}) & eta_FX in [0.02, 0.05] ({t1['eta_fx']})")

    # Step 5: Hoeffding Concept-Drift Trigger
    eng3 = LiveStreamingEngine(mdl)
    last_out = None
    for i in range(20):
        last_out = eng3.process_tick(i + 1, np.array([750.0, 0.68, 2.0, 0.80, 0.0]), 85.50, 0.82)
    assert last_out["drift_alert"] is True, "Concept drift alert failed to fire!"
    print("[PASS] Step 5: Hoeffding concept-drift detector fired on sustained regime shift")

    # Step 6: Adversarial & NaN/Zero-FX Input Sanitization
    eng4 = LiveStreamingEngine(mdl)
    adv = eng4.process_tick(1, [float("nan"), float("inf"), -3.0, 9.0, "bad"], 0.0, 4.2)
    assert all(math.isfinite(adv[k]) for k in ("p_default_cal", "r_i_implied", "eta_fx", "vcs_mult")), "Non-finite output!"
    assert 0.02 <= adv["eta_fx"] <= 0.05 and 0.50 <= adv["vcs_mult"] <= 1.0, "Out-of-bounds sanitized output!"
    print("[PASS] Step 6: Adversarial / NaN / zero-FX inputs sanitized safely")

    # Step 7: Isolated Deterministic Chernoff Fallback on Model Failure
    broken_engine = LiveStreamingEngine(model={})  # Missing keys triggers fallback
    fb_out = broken_engine.process_tick(1, [1800.0, 0.30, 1.0, 0.25, 1.0], 84.50, 0.60)
    assert fb_out["fallback_used"] is True, "Fallback did not engage on broken model!"
    assert 0.50 <= fb_out["vcs_mult"] <= 1.0 and 0.02 <= fb_out["eta_fx"] <= 0.05
    fb_direct = deterministic_fallback_tick(2, [900.0, 0.65, 2.0, 0.80, 0.0], 0.90, prev_vcs=1.0)
    assert fb_direct["fallback_used"] is True and 1.0 - fb_direct["vcs_mult"] <= 0.250001
    print(f"[PASS] Step 7: Isolated Chernoff fallback verified (VCS={fb_out['vcs_mult']}, fallback_used=True)")

    # Step 8: Live HTTP API Integration (Health, CORS OPTIONS, Score, Bad JSON 400, 404)
    server = create_server("127.0.0.1", 0)
    port = server.server_address[1]
    t = threading.Thread(target=server.serve_forever, daemon=True)
    t.start()
    try:
        base = f"http://127.0.0.1:{port}"
        with urllib.request.urlopen(f"{base}/health", timeout=3) as resp:
            assert resp.status == 200
            health = json.loads(resp.read().decode("utf-8"))
            assert health["status"] == "ok" and health["fallback_ready"] is True
            assert resp.headers.get("Access-Control-Allow-Origin") == "*"

        opt_req = urllib.request.Request(f"{base}/score", method="OPTIONS")
        with urllib.request.urlopen(opt_req, timeout=3) as resp:
            assert resp.status == 204
            assert resp.headers.get("Access-Control-Allow-Origin") == "*"

        payload = json.dumps({
            "monthly_inflow_usdc": 2200.0,
            "inflow_cv_30d": 0.18,
            "enach_bounces_90d": 0,
            "circle_cluster_corr": 0.15,
            "zk_verified": 1,
            "fx_spot": 84.55,
            "util_ratio": 0.45,
        }).encode("utf-8")
        post_req = urllib.request.Request(
            f"{base}/score", data=payload, method="POST",
            headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(post_req, timeout=3) as resp:
            assert resp.status == 200
            scored = json.loads(resp.read().decode("utf-8"))
            assert scored["fallback_used"] is False and 0.0 <= scored["p_default_cal"] <= 1.0

        bad_req = urllib.request.Request(
            f"{base}/score", data=b"{not-json", method="POST",
            headers={"Content-Type": "application/json"},
        )
        try:
            urllib.request.urlopen(bad_req, timeout=3)
            raise AssertionError("Expected HTTP 400 for invalid JSON")
        except urllib.error.HTTPError as e:
            assert e.code == 400

        print(f"[PASS] Step 8: Live HTTP API (/health, CORS OPTIONS, /score, 400 error handling) verified on port {port}")
    finally:
        server.shutdown()
        server.server_close()


if __name__ == "__main__":
    run_step_by_step_tests()
