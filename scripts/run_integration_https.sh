#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PIXI_ENV="$ROOT_DIR/.pixi/envs/default"

CERT_DIR="$(mktemp -d)"
CERT="$CERT_DIR/cert.pem"
KEY="$CERT_DIR/key.pem"
BIN="$CERT_DIR/test_https"

SURREAL_PID=""

cleanup() {
  if [[ -n "${SURREAL_PID}" ]]; then
    kill "${SURREAL_PID}" 2>/dev/null || true
    wait "${SURREAL_PID}" 2>/dev/null || true
  fi
  rm -rf "${CERT_DIR}"
}
trap cleanup EXIT

if ! command -v surreal >/dev/null 2>&1; then
  echo "surreal CLI not found on PATH; skipping HTTPS integration"
  exit 0
fi

# Generate a self-signed certificate covering localhost.
openssl req -x509 -newkey rsa:2048 -keyout "${KEY}" -out "${CERT}" \
  -days 30 -nodes -subj "/CN=localhost" \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" \
  >/dev/null 2>&1

# Start SurrealDB with TLS on port 8443.
surreal db start \
  --bind 127.0.0.1:8443 \
  --user root --pass root \
  --web-crt "${CERT}" --web-key "${KEY}" \
  --log warn \
  memory &
SURREAL_PID=$!

for _ in $(seq 1 30); do
  if curl -sk -f -o /dev/null https://127.0.0.1:8443/health; then
    break
  fi
  sleep 1
done

# Build the HTTPS test binary with OpenSSL linked.
mojo build \
  -I "${ROOT_DIR}/src" \
  -o "${BIN}" \
  -D HTTPS=1 \
  -Xlinker "-L${PIXI_ENV}/lib" \
  -Xlinker -lssl \
  -Xlinker -lcrypto \
  "${ROOT_DIR}/tests/integration/test_https.mojo"

DYLD_LIBRARY_PATH="${PIXI_ENV}/lib" LD_LIBRARY_PATH="${PIXI_ENV}/lib" "${BIN}"
