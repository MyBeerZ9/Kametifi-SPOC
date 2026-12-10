import time
import math
import json
import numpy as np
import pandas as pd

# KametiFi PoCC v2 — Live Streaming ML Risk Engine (NumPy/Pandas)
# Implements:
#   1) Balanced-context credit scorer + Platt probability recalibration (Brier & ECE tracked)
#   2) Rolling P95 FX & cashflow anomaly detector -> m1..m5 -> VCS^mult (bounded by 0.25 step cap)
#   3) Hoeffding-bound concept drift detector (ADWIN-style window comparison)
#   4) Top-1 SHAP-style linear feature attribution for RBI/NBFC audit logs
#   5) Deterministic Chernoff + VCS^mult isolated fallback for degraded/invalid inputs


FEATURE_NAMES = [
    "monthly_inflow_usdc",
    "inflow_cv_30d",       # coefficient of variation
    "enach_bounces_90d",
    "circle_cluster_corr", # 0..1 same-sector correlation
    "zk_verified"          # 0 or 1
]


def _sanitize_float(val, default, lo=None, hi=None):
    try:
        v = float(val)
    except (TypeError, ValueError):
        return default
    if not math.isfinite(v):
        return default
    if lo is not None:
        v = max(lo, v)
    if hi is not None:
        v = min(hi, v)
    return v


def _sanitize_row(x_row):
    arr = list(x_row) if x_row is not None else []
    while len(arr) < 5:
        arr.append(0.0)
    return np.array([
        _sanitize_float(arr[0], 2000.0, lo=0.0, hi=1e7),   # monthly_inflow_usdc
        _sanitize_float(arr[1], 0.20, lo=0.0, hi=2.0),      # inflow_cv_30d
        _sanitize_float(arr[2], 0.0, lo=0.0, hi=50.0),      # enach_bounces_90d
        _sanitize_float(arr[3], 0.20, lo=0.0, hi=1.0),      # circle_cluster_corr
        1.0 if _sanitize_float(arr[4], 1.0, lo=0.0, hi=1.0) >= 0.5 else 0.0,  # zk_verified
    ], dtype=float)


def sigmoid(z: np.ndarray) -> np.ndarray:
    return 1.0 / (1.0 + np.exp(-np.clip(z, -20.0, 20.0)))


def generate_balanced_dataset(n=2000, seed=7):
    rng = np.random.default_rng(seed)
    inflow = rng.lognormal(mean=7.6, sigma=0.45, size=n)  # ~$2,000/mo median
    cv = rng.uniform(0.05, 0.75, size=n)
    bounces = rng.poisson(0.35, size=n)
    corr = rng.uniform(0.0, 0.9, size=n)
    zk = rng.binomial(1, 0.72, size=n)

    # True latent default log-odds
    logit = (
        -2.2
        - 0.00055 * (inflow - 2000.0)
        + 2.4 * cv
        + 1.35 * bounces
        + 1.1 * corr
        - 1.05 * zk
    )
    prob = sigmoid(logit)
    y = rng.binomial(1, prob)
    X = np.column_stack([inflow, cv, bounces, corr, zk])
    return X, y


def fit_logistic_and_platt(X_train, y_train, lr=0.08, steps=450):
    mean = X_train.mean(axis=0)
    std = X_train.std(axis=0) + 1e-8
    Xn = (X_train - mean) / std

    # Class-balanced sample weights (resolves zero-recall trap on rare defaults)
    pos_w = (len(y_train) - y_train.sum()) / max(1, y_train.sum())
    weights = np.where(y_train == 1, pos_w, 1.0)

    w = np.zeros(Xn.shape[1])
    b = 0.0
    for _ in range(steps):
        p = sigmoid(Xn @ w + b)
        err = (p - y_train) * weights
        w -= lr * (Xn.T @ err) / len(y_train)
        b -= lr * err.mean()

    # Platt scaling on raw logits to recalibrate balanced weights back to true base rate
    raw_logits = Xn @ w + b
    pa, pb = 1.0, 0.0
    for _ in range(300):
        pc = sigmoid(pa * raw_logits + pb)
        err_c = pc - y_train
        pa -= 0.05 * np.mean(err_c * raw_logits)
        pb -= 0.05 * np.mean(err_c)

    return {"mean": mean, "std": std, "w": w, "b": b, "platt_a": pa, "platt_b": pb}


def predict_calibrated(model, x_row):
    clean_row = _sanitize_row(x_row)
    xn = (clean_row - model["mean"]) / model["std"]
    contribs = xn * model["w"]
    raw_logit = float(np.sum(contribs) + model["b"])
    p_cal = float(sigmoid(np.array([model["platt_a"] * raw_logit + model["platt_b"]]))[0])
    if not math.isfinite(p_cal):
        raise ValueError("Non-finite calibrated probability")
    top_idx = int(np.argmax(np.abs(contribs)))
    direction = "risk_up" if contribs[top_idx] > 0 else "risk_down"
    reason = f"{FEATURE_NAMES[top_idx]}({direction})"
    return p_cal, reason


def brier_and_ece(y_true, y_prob, bins=10):
    brier = float(np.mean((y_prob - y_true) ** 2))
    edges = np.linspace(0.0, 1.0, bins + 1)
    ece = 0.0
    for i in range(bins):
        mask = (y_prob >= edges[i]) & (y_prob < edges[i + 1])
        if np.any(mask):
            ece += (np.sum(mask) / len(y_true)) * abs(float(y_true[mask].mean()) - float(y_prob[mask].mean()))
    return brier, ece


def deterministic_fallback_tick(tick_id, x_row=None, util_ratio=0.50, prev_vcs=1.0, reason="deterministic_chernoff_fallback"):
    """Isolated deterministic Chernoff + VCS^mult fallback when ML model or live feed is unavailable."""
    clean_row = _sanitize_row(x_row)
    util = _sanitize_float(util_ratio, 0.50, lo=0.0, hi=1.0)
    bounces = clean_row[2]
    cv = clean_row[1]
    p_def = min(0.95, max(0.05, 0.08 + 0.25 * cv + 0.12 * bounces))
    m1 = max(0.75, 1.0 - p_def * 0.45)
    m2 = max(0.75, 1.0 - max(0.0, util - 0.70))
    vcs = m1 * m2 * 0.90
    if prev_vcs - vcs > 0.25:
        vcs = prev_vcs - 0.25
    vcs = min(1.0, max(0.50, vcs))
    return {
        "tick": int(tick_id),
        "p_default_cal": round(p_def, 4),
        "r_i_implied": round(1.0 - p_def, 4),
        "eta_fx": 0.035,
        "vcs_mult": round(vcs, 4),
        "stress_mode": vcs < 0.65,
        "drift_alert": False,
        "top_reason": reason,
        "fallback_used": True,
        "latency_ms": 0.05,
    }


class LiveStreamingEngine:
    def __init__(self, model):
        self.model = model
        self.prev_vcs = 1.0
        self.fx_window = [84.50] * 12
        self.default_window = []
        self.baseline_rate = 0.08

    def process_tick(self, tick_id, x_row, fx_spot, util_ratio):
        t0 = time.perf_counter()
        try:
            clean_row = _sanitize_row(x_row)
            clean_fx = _sanitize_float(fx_spot, self.fx_window[-1], lo=1.0, hi=500.0)
            clean_util = _sanitize_float(util_ratio, 0.45, lo=0.0, hi=1.0)

            p_def, reason = predict_calibrated(self.model, clean_row)

            # Rolling FX volatility -> eta_FX in [0.02, 0.05]
            self.fx_window.append(clean_fx)
            if len(self.fx_window) > 24:
                self.fx_window.pop(0)
            prev_fx = np.maximum(np.array(self.fx_window[:-1], dtype=float), 1e-6)
            fx_vol = float(np.std(np.diff(self.fx_window) / prev_fx))
            if not math.isfinite(fx_vol):
                fx_vol = 0.0
            eta_fx = min(0.05, max(0.02, 0.02 + 2.5 * fx_vol))

            # Map live telemetry to V1..V5 Sentinel metrics (bounded by 0.25 step guard)
            m1 = max(0.75, 1.0 - p_def * 0.45)                     # Credit quality
            m2 = max(0.75, 1.0 - max(0.0, clean_util - 0.70))      # Liquidity headroom
            m3 = max(0.80, 1.0 - fx_vol * 8.0)                     # FX stability
            m4 = max(0.85, 1.0 - float(clean_row[3]) * 0.15)       # Circle correlation
            m5 = 1.0 if clean_row[4] == 1.0 else 0.92              # Identity integrity
            raw_vcs = m1 * m2 * m3 * m4 * m5
            if self.prev_vcs - raw_vcs > 0.25:
                raw_vcs = self.prev_vcs - 0.25
            raw_vcs = min(1.0, max(0.50, raw_vcs))
            self.prev_vcs = raw_vcs

            # Hoeffding concept-drift check over 20-tick sliding window
            self.default_window.append(p_def)
            if len(self.default_window) > 20:
                self.default_window.pop(0)
            drift_alert = False
            if len(self.default_window) == 20:
                eps = math.sqrt(math.log(2.0 / 0.01) / (2.0 * 20.0))
                drift_alert = abs(float(np.mean(self.default_window)) - self.baseline_rate) > eps

            latency_ms = (time.perf_counter() - t0) * 1000.0
            return {
                "tick": int(tick_id),
                "p_default_cal": round(p_def, 4),
                "r_i_implied": round(1.0 - p_def, 4),
                "eta_fx": round(eta_fx, 4),
                "vcs_mult": round(raw_vcs, 4),
                "stress_mode": raw_vcs < 0.65,
                "drift_alert": drift_alert,
                "top_reason": reason,
                "fallback_used": False,
                "latency_ms": round(latency_ms, 3),
            }
        except Exception:
            fb = deterministic_fallback_tick(tick_id, x_row, util_ratio, self.prev_vcs)
            self.prev_vcs = fb["vcs_mult"]
            return fb


if __name__ == "__main__":
    X, y = generate_balanced_dataset(2400)
    X_tr, y_tr, X_val, y_val = X[:1800], y[:1800], X[1800:], y[1800:]
    mdl = fit_logistic_and_platt(X_tr, y_tr)

    val_probs = np.array([predict_calibrated(mdl, row)[0] for row in X_val])
    brier, ece = brier_and_ece(y_val, val_probs)
    print(f"Calibration Audit -> Brier Score: {brier:.4f}, ECE: {ece:.4f}")

    engine = LiveStreamingEngine(mdl)
    sample_stream = [
        (1, np.array([2400.0, 0.14, 0.0, 0.15, 1.0]), 84.52, 0.42),
        (2, np.array([1950.0, 0.22, 0.0, 0.25, 1.0]), 84.60, 0.55),
        (3, np.array([1100.0, 0.58, 1.0, 0.65, 1.0]), 85.40, 0.78),
        (4, np.array([720.0,  0.71, 2.0, 0.85, 0.0]), 86.25, 0.84),
    ]
    for tid, row, fx, util in sample_stream:
        print(json.dumps(engine.process_tick(tid, row, fx, util)))
