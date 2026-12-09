#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Pick a SurrealDB runner: the local CLI if available, otherwise docker compose.
SURREAL_PID=""
USE_DOCKER=0

cleanup() {
  if [[ -n "${SURREAL_PID}" ]]; then
    kill "${SURREAL_PID}" 2>/dev/null || true
    wait "${SURREAL_PID}" 2>/dev/null || true
  fi
  if [[ "${USE_DOCKER}" -eq 1 ]]; then
    docker compose -f "${ROOT_DIR}/docker-compose.integration.yml" down -v >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

if command -v surreal >/dev/null 2>&1; then
  echo "Using local SurrealDB CLI ($(surreal db version 2>&1 | head -n1))"
  surreal db start \
    --bind 127.0.0.1:8000 \
    --user root \
    --pass root \
    --log warn \
    memory &
  SURREAL_PID=$!
else
  echo "Local SurrealDB CLI not found; falling back to docker compose"
  USE_DOCKER=1
  docker compose -f "${ROOT_DIR}/docker-compose.integration.yml" up -d
fi

# Wait for /health to respond before driving the tests.
for _ in $(seq 1 30); do
  if curl -sf -o /dev/null http://127.0.0.1:8000/health; then
    break
  fi
  sleep 1
done

mojo -I "${ROOT_DIR}/src" "${ROOT_DIR}/tests/integration/test_http_ws.mojo"
