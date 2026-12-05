#!/usr/bin/env bash
set -euo pipefail
umask 077

LOG="${PAYRAM_FIRST_BOOT_LOG:-/var/log/payram-first-boot.log}"
exec > >(tee -a "$LOG") 2>&1

echo "=== Payram first-boot $(date -u +%FT%TZ) ==="

CONFIG_DIR="${PAYRAM_CONFIG_DIR:-/etc/payram}"
ENV_FILE="$CONFIG_DIR/payram.env"
WORKDIR="${PAYRAM_DATA_DIR:-/root/payram}"
DBAAS_CREDS="${PAYRAM_DBAAS_CREDS:-/root/.digitalocean_dbaas_credentials}"
BIN_DIR="${PAYRAM_BIN_DIR:-/usr/local/bin}"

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
# A file that exists is not proof of configuration: an early start of
# payram.service used to leave a header-only file here, and first boot then
# skipped the Managed Database and ran the embedded one. Test for the setting.
# shellcheck disable=SC2154  # db_* come from the sourced DO credentials file
if [ "$USE_MANAGED_DB" -eq 1 ] && [ ! -f "$WORKDIR/payram.env" ] \
   && [ -z "$("$BIN_DIR/payram-provision-secrets" --get POSTGRES_HOST)" ]; then
  echo "Configuring Payram to use DO Managed Postgres at ${db_host}:${db_port}"
  cat >> "$ENV_FILE" <<EOF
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

# Pull first: the version of the image that will run decides whether the install
# key must also be passed in the environment (an image older than 3.13 reads
# nothing else). A failed pull is not fatal; the image baked into the snapshot
# is used.
echo "Pulling latest Payram image..."
docker pull payramapp/payram:latest || echo "WARNING: could not pull payramapp/payram:latest; using the image already on this droplet."

# Last step, on purpose: payram.service cannot start the container until the
# install key exists (payram-provision-secrets refuses to start without one),
# so the env file above is always complete by the time it can run.
# --create makes a new install key; only first boot may do that.
"$BIN_DIR/payram-provision-secrets" --create

echo "Starting payram.service..."
systemctl restart payram.service

echo "=== First-boot complete ==="
