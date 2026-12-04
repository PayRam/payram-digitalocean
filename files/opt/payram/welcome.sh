#!/usr/bin/env bash
# Plain text through the one owner of the env file; never sourced or printed.
POSTGRES_HOST="$(payram-provision-secrets --get POSTGRES_HOST || true)"

cat <<'EOF'

Welcome to Payram on DigitalOcean!

Quick commands:
  payram-status              - check service health
  payram-logs                - tail Payram container logs
  payram-use-external-db     - switch to an external Postgres (DO Managed DB, etc.)
  systemctl restart payram   - restart Payram

EOF

# The embedded Postgres is only reachable inside the container; a Managed
# Database is backed up by DigitalOcean.
if [ -z "${POSTGRES_HOST}" ] || [ "${POSTGRES_HOST}" = "localhost" ] || [ "${POSTGRES_HOST}" = "127.0.0.1" ]; then
  cat <<'EOF'
The embedded Postgres is reachable only from inside the Payram container.
Back up BOTH the database and the keys folder (the install key opens every
stored secret; the database is unreadable without it). Keep the two backups
off this droplet:
  docker exec -u postgres payram-mainnet pg_dump payram > payram-backup.sql
  (umask 077; tar -czf payram-keys.tgz -C /root/payram keys)

EOF
else
  cat <<EOF
Payram uses your external Postgres at ${POSTGRES_HOST}. Back it up with your
database provider's backups (DigitalOcean: Databases → your cluster → Backups).
Also back up the keys folder; without the install key the database is unreadable:
  (umask 077; tar -czf payram-keys.tgz -C /root/payram keys)

EOF
fi

cat <<'EOF'
Config file, root-only (edit then `systemctl restart payram`):
  /etc/payram/payram.env

Docs: https://docs.payram.com
Support: https://payram.com/support

EOF

# Self-remove from .bashrc so this only runs once.
sed -i '/\/opt\/payram\/welcome.sh/d' /root/.bashrc 2>/dev/null || true
