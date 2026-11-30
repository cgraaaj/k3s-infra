#!/usr/bin/env bash
# Idempotent bootstrap of the Loki bucket, policy and scoped service user.
#
# Required environment (never commit values):
#   MINIO_ENDPOINT        e.g. https://s3.cgraaaj.in (or in-cluster URL via port-forward)
#   MINIO_ROOT_USER       admin credentials, only for this bootstrap run
#   MINIO_ROOT_PASSWORD   admin credentials, only for this bootstrap run
#   LOKI_SECRET_KEY       generated secret for the loki-svc user, from Vault
#
# Usage:
#   LOKI_SECRET_KEY=$(vault kv get -field=secret_key secret/loki/minio) \
#   ./bootstrap-loki.sh
set -euo pipefail

: "${MINIO_ENDPOINT:?set MINIO_ENDPOINT}"
: "${MINIO_ROOT_USER:?set MINIO_ROOT_USER}"
: "${MINIO_ROOT_PASSWORD:?set MINIO_ROOT_PASSWORD}"
: "${LOKI_SECRET_KEY:?set LOKI_SECRET_KEY (from Vault)}"

BUCKET="loki-bucket"
POLICY="loki-rw"
LOKI_USER="loki-svc"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

command -v mc >/dev/null || { echo "mc (MinIO client) is required" >&2; exit 1; }

# Use an isolated mc config so admin credentials are not left in ~/.mc.
export MC_CONFIG_DIR="$(mktemp -d)"
trap 'rm -rf "$MC_CONFIG_DIR"' EXIT

mc alias set admin "$MINIO_ENDPOINT" "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null

mc mb --ignore-existing "admin/${BUCKET}"
mc anonymous set none "admin/${BUCKET}"   # no anonymous access

# Create the policy, or replace its document if it already exists.
mc admin policy create admin "$POLICY" "${SCRIPT_DIR}/policies/loki-policy.json" 2>/dev/null \
  || mc admin policy update admin "$POLICY" "${SCRIPT_DIR}/policies/loki-policy.json" >/dev/null

# Create or reset the user, then attach the scoped policy.
mc admin user add admin "$LOKI_USER" "$LOKI_SECRET_KEY" 2>/dev/null \
  || mc admin user enable admin "$LOKI_USER" >/dev/null
mc admin policy attach admin "$POLICY" --user "$LOKI_USER" 2>/dev/null || true

echo "Bucket ${BUCKET}, policy ${POLICY} and user ${LOKI_USER} are configured."
echo "Verify: as ${LOKI_USER}, 'mc ls' on the bucket must work and 'mc ls admin/' must be denied."
