#!/usr/bin/env bash
cat <<'TEXT'

Welcome to PayRam on DigitalOcean!

This is a normal PayRam install, so everything at https://docs.payram.com
applies to it.

  docker ps                      is PayRam running?
  docker logs -f --tail 200 payram
  docker restart payram

Update PayRam from its dashboard: the Update button backs up the database
first and goes back if the new version does not start.

Add a domain with HTTPS, or see all options:
  bash <(curl -fsSL https://payram.com/setup_payram.sh)

Back up the keys folder together with the database, and keep both off this
droplet. The database cannot be read without the keys:
  (umask 077; tar -czf payram-keys.tgz -C /root/.payram-core keys)
  docker exec -u postgres payram pg_dump -d payram > payram-backup.sql
(A Managed Database is backed up by DigitalOcean.)

Support: https://payram.com/support

TEXT

# Shown once: take this script out of .bashrc.
sed -i '/\/opt\/payram\/welcome.sh/d' /root/.bashrc 2>/dev/null || true
