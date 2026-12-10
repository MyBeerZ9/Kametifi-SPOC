#!/usr/bin/env bash
# Starts the 4 isolated KametiFi processes (each in its own process). Ctrl+C stops all.
cd "$(dirname "$0")"
pids=()
(cd scripts && python3 ml_api_server.py)      & pids+=($!)   # :8099 ML Risk Engine
(cd scripts && python3 embedded_gateway.py)   & pids+=($!)   # :8100 Merchant Gateway
python3 -m http.server 3001 --bind 127.0.0.1  & pids+=($!)   # :3001 Store Owner app
python3 -m http.server 3002 --bind 127.0.0.1  & pids+=($!)   # :3002 Risk Analyst Terminal
echo "ML        http://127.0.0.1:8099/health"
echo "Gateway   http://127.0.0.1:8100/api/v1/health"
echo "Store     http://127.0.0.1:3001/KametiFi-Sahayata-Final.html"
echo "Analyst   http://127.0.0.1:3002/KametiFi-Risk-Analyst-Terminal.html"
trap 'kill "${pids[@]}" 2>/dev/null' INT TERM EXIT
wait
