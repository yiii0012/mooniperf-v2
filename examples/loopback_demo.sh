#!/usr/bin/env bash
# Minimal reproducible loopback example for mooniperf.
# Builds the native CLI, starts a local server, runs TCP / UDP / JSON tests,
# and cleans up the server process on exit.
set -euo pipefail

PORT="${1:-15209}"

echo "[1/5] Building mooniperf..."
moon build

EXE=$(find _build -type f \( -path '*build/cmd/main/main' -o -path '*build/cmd/main/main.exe' \) | head -1)
if [ -z "$EXE" ]; then
  echo "Error: built binary not found under _build/" >&2
  exit 1
fi
echo "Using binary: $EXE"

srv_pid=""
cleanup() {
  if [ -n "${srv_pid:-}" ]; then
    kill "$srv_pid" 2>/dev/null || true
    wait "$srv_pid" 2>/dev/null || true
  fi
}
trap cleanup EXIT

echo "[2/5] Starting mooniperf server on port $PORT..."
"$EXE" -s -p "$PORT" >/dev/null 2>&1 &
srv_pid=$!
sleep 1

echo "[3/5] Running TCP 2s throughput test..."
"$EXE" -c 127.0.0.1 -p "$PORT" -t 2

echo "[4/5] Running UDP 2 Mbit/s 2s test..."
"$EXE" -c 127.0.0.1 -p "$PORT" -u -b 2M -t 2

echo "[5/5] Running TCP 1s JSON (-J) test..."
"$EXE" -c 127.0.0.1 -p "$PORT" -t 1 -J

echo "Done! All example checks passed."
