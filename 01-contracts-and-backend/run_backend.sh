#!/usr/bin/env bash
cd "$(dirname "$0")"
pids=()
(cd scripts && python3 ml_api_server.py)    & pids+=($!)
(cd scripts && python3 embedded_gateway.py) & pids+=($!)
echo "ML Engine : http://127.0.0.1:8099/health"
echo "Gateway   : http://127.0.0.1:8100/api/v1/health"
trap 'kill "${pids[@]}" 2>/dev/null' INT TERM EXIT
wait
