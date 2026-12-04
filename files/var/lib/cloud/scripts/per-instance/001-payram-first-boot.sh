#!/usr/bin/env bash
set -euo pipefail
umask 077

LOG=/var/log/payram-first-boot.log
exec > >(tee -a "$LOG") 2>&1

echo "=== Payram first-boot $(date -u +%FT%TZ) ==="

CONFIG_DIR="${PAYRAM_CONFIG_DIR:-/etc/payram}"
ENV_FILE="$CONFIG_DIR/payram.env"
WORKDIR="${PAYRAM_DATA_DIR:-/root/payram}"
DBAAS_CREDS=/root/.digitalocean_dbaas_credentials

mkdir -p "$WORKDIR" "$WORKDIR/log/supervisord" "$WORKDIR/db/postgres"
install -d -m 0700 "$CONFIG_DIR"

# ---------------------------------------------------------------------------
# Detect whether DO provisioned a Managed Postgres alongside this Droplet.
# If yes, /root/.digitalocean_dbaas_credentials exists with db_* keys.
# Otherwise, fall back to embedded Postgres.
# ---------------------------------------------------------------------------
USE_MANAGED_DB=0
if [ -f "$DBAAS_CREDS" ]; then
  echo "Detected DO Managed Database credentials at $DBAAS_CREDS"
  # shellcheck disable=SC1090
  source "$DBAAS_CREDS"
  if [ -n "${db_host:-}" ] && [ -n "${db_password:-}" ]; then
    USE_MANAGED_DB=1
  else
    echo "WARNING: $DBAAS_CREDS exists but is incomplete — falling back to embedded Postgres."
  fi
fi

# The env file holds the settings the container is started with (root-only, in
# /etc/payram, outside the folder the container can see). The embedded database
# needs none: the container keeps its own random password in keys/db.password.
# payram-provision-secrets writes the file for it and the install key
# (keys/install.key); neither value is ever printed or passed on a command line.
# shellcheck disable=SC2154  # db_* come from the sourced DO credentials file
if [ "$USE_MANAGED_DB" -eq 1 ] && [ ! -f "$ENV_FILE" ] && [ ! -f "$WORKDIR/payram.env" ]; then
  echo "Configuring Payram to use DO Managed Postgres at ${db_host}:${db_port}"
  cat > "$ENV_FILE" <<EOF
# Payram container environment — generated on first boot.
# Postgres values came from DigitalOcean Managed Database (auto-provisioned).
# Constants (network=mainnet, server=PRODUCTION, payments URL) are hardcoded
# in /etc/systemd/system/payram.service.
POSTGRES_HOST=${db_host}
POSTGRES_PORT=${db_port}
POSTGRES_DATABASE=${db_database}
POSTGRES_USERNAME=${db_username}
POSTGRES_PASSWORD=${db_password}
POSTGRES_SSLMODE=require
EOF
fi

# --create makes a new install key; only first boot may do that.
/usr/local/bin/payram-provision-secrets --create

echo "Pulling latest Payram image..."
docker pull payramapp/payram:latest

echo "Starting payram.service..."
systemctl restart payram.service

echo "=== First-boot complete ==="
