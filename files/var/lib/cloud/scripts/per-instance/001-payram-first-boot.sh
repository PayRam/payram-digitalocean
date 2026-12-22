#!/usr/bin/env bash
# Installs PayRam on a new droplet with setup_payram.sh, the installer every
# PayRam server uses, and with it the updater behind the dashboard's Update
# button. Nothing on a droplet is started or updated in a way of its own.
# Safe to run again when it could not finish.
set -euo pipefail
export HOME=/root TERM="${TERM:-dumb}"

LOG="${PAYRAM_FIRST_BOOT_LOG:-/var/log/payram-first-boot.log}"
SETUP_URL="${PAYRAM_SETUP_URL:-https://payram.com/setup_payram.sh}"
# Saved when the snapshot was built; used when the newest cannot be downloaded.
SAVED_SETUP="${PAYRAM_SAVED_SETUP:-/opt/payram/setup_payram.sh}"
DBAAS_CREDS="${PAYRAM_DBAAS_CREDS:-/root/.digitalocean_dbaas_credentials}"
DATABASE_WAIT_SECONDS="${DATABASE_WAIT_SECONDS:-1800}"
RETRY_SECONDS="${RETRY_SECONDS:-60}"

# A droplet made from a snapshot of a merchant's own: PayRam and its data are here
# already, and Docker starts it. Updating it is the merchant's decision.
if tail -n 1 "$LOG" 2>/dev/null | grep -q 'first boot complete'; then exit 0; fi

install -m 0600 /dev/null "$LOG"
exec > >(tee -a "$LOG") 2>&1
echo "=== PayRam first boot $(date -u +%FT%TZ) ==="

setup="$(mktemp)"
finish() {
  local result=$?
  rm -f "$setup"
  if [ "$result" -eq 0 ]; then echo "=== PayRam first boot complete ==="; else echo "=== PayRam first boot failed ==="; fi
}
trap finish EXIT
# Its last line of code proves the download is complete.
if ! curl -fsSL --retry 5 --retry-all-errors --connect-timeout 10 --max-time 120 "$SETUP_URL" -o "$setup" \
   || [ "$(grep -v '^[[:space:]]*$' "$setup" | tail -n 1)" != 'main "$@"' ]; then
  echo "WARNING: could not download the newest installer; using the one saved in this image."
  cp "$SAVED_SETUP" "$setup"
fi

# A DigitalOcean Managed Database created with the droplet leaves its login here.
if [ -f "$DBAAS_CREDS" ]; then
  # shellcheck disable=SC1090
  source "$DBAAS_CREDS"
fi
# shellcheck disable=SC2154  # db_* come from the credentials file
if [ -n "${db_host:-}" ] && [ -n "${db_password:-}" ]; then
  echo "Using the DigitalOcean Managed Database at $db_host:$db_port"
  export POSTGRES_HOST="$db_host" POSTGRES_PORT="$db_port" POSTGRES_DATABASE="$db_database" \
    POSTGRES_USERNAME="$db_username" POSTGRES_PASSWORD="$db_password" POSTGRES_SSLMODE=require
  # The cluster is often still starting when the droplet is up.
  end=$(( SECONDS + DATABASE_WAIT_SECONDS ))
  until pg_isready -q -h "$db_host" -p "$db_port" -t 5; do
    if [ "$SECONDS" -ge "$end" ]; then
      echo "WARNING: the database does not answer yet; trying to install anyway."
      break
    fi
    sleep 3
  done
else
  echo "Using PayRam's built-in database."
fi

# What counts is what runs: PayRam, and the updater behind the Update button.
installed() {
  [ "$(docker inspect --type container --format '{{.State.Running}}' payram 2>/dev/null)" = true ] \
    && systemctl is-active --quiet payram-updater
}

# Docker Hub or the network can fail for a moment, and nobody is here to retry.
# After a first try that got as far as saving the settings, --update does the rest.
CONFIG="${PAYRAM_CONFIG:-/root/.payraminfo/config.env}"
for attempt in 1 2 3 4 5; do
  if [ -f "$CONFIG" ]; then action=--update; else action=--mainnet; fi
  bash "$setup" "$action" --unattended </dev/null || true
  if installed; then exit 0; fi
  echo "WARNING: installing PayRam did not finish (attempt $attempt of 5)."
  [ "$attempt" -eq 5 ] || sleep "$RETRY_SECONDS"
done
exit 1
