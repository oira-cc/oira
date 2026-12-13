#!/usr/bin/env bash
set -euo pipefail

# Build & package a clean, reproducible Linux aarch64 release tarball from a
# Reachy Mini CM4 (or local build directory).
#
# Usage:
#   ./scripts/package_cm4_release.sh <ssh-host> [version] [remote-dir]

HOST="${1:-reachy-mini.local}"
VERSION="${2:-0.2.0}"
REMOTE_DIR="${3:-/home/pollen/oira-open-core-build}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${SCRIPT_DIR}/../dist"
OUT_FILE="${OUT_DIR}/oira-${VERSION}-linux-aarch64.tar.gz"
SHA_FILE="${OUT_FILE}.sha256"

mkdir -p "$OUT_DIR"

echo "[package-cm4] Verifying release binary on ${HOST}:${REMOTE_DIR}..."
ssh "$HOST" "test -x ${REMOTE_DIR}/_build/prod/rel/oira/bin/oira"

echo "[package-cm4] Streaming clean aarch64 Oira Open Core tarball..."
ssh "$HOST" "tar -C ${REMOTE_DIR} \
  --exclude='*/priv/access/*' \
  --exclude='*/priv/captures/*' \
  --exclude='*/priv/cert/*' \
  --exclude='*/priv/logs/*' \
  --exclude='*/priv/memory/*' \
  --exclude='*/priv/snapshots/*' \
  --exclude='*/erl_crash.dump' \
  -czf - _build/prod/rel/oira" > "${OUT_FILE}.tmp"

mv "${OUT_FILE}.tmp" "${OUT_FILE}"

echo "[package-cm4] Verifying archive integrity..."
gzip -t "${OUT_FILE}"

(
  cd "$OUT_DIR"
  shasum -a 256 "$(basename "$OUT_FILE")" > "$(basename "$SHA_FILE")"
)

SIZE_MB=$(du -m "$OUT_FILE" | awk '{print $1}')
SHA_VAL=$(awk '{print $1}' "$SHA_FILE")
echo "[package-cm4] Created: ${OUT_FILE} (${SIZE_MB} MB)"
echo "[package-cm4] SHA-256: ${SHA_VAL}"
echo "[package-cm4] Checksum file: ${SHA_FILE}"
