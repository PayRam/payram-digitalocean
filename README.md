# payram-digitalocean

DigitalOcean Marketplace 1-Click App for [Payram](https://payram.com) — the
self-hosted crypto payment gateway.

Packer template + provisioning scripts that build a DO Droplet snapshot which,
on first boot, runs `payramapp/payram:latest`.

## Where the secrets live and what to back up

| Path (on the droplet) | What it is | Mode |
|---|---|---|
| `/root/payram/keys/` | The install key (`install.key`) and, from the same release on, the wallet key and the database and Redis passwords. The container creates and owns the files in it. | folder `0750` root |
| `/root/payram/keys/install.key` | Opens every secret stored in the database. First boot writes it once. | `0400` root |
| `/etc/payram/payram.env` | The container's settings. Root-only and outside `/root/payram`, so the container cannot read or change it. | `0600` root |
| `/root/payram/db/postgres/` | The embedded database. | |

The install key is never put on a `docker run` command line, so it does not
show in `ps`, `docker inspect` or the journal, and no login banner prints a
secret. The embedded database's password is made and kept by the container
itself (`keys/db.password`); the droplet does not generate one.

**Back up the keys folder together with the database, and keep both off the
droplet.** The database is unreadable without the install key, and the key
alone is useless without the database:

```bash
docker exec -u postgres payram-mainnet pg_dump payram > payram-backup.sql
(umask 077; tar -czf payram-keys.tgz -C /root/payram keys)
```

Optional settings go in `/etc/payram/payram.env` (a commented list is in the
file), then `systemctl restart payram`. These are passed to the container only
when set: `PAYRAM_API_LISTEN`, `PAYRAM_ALLOW_PRIVATE_WEBHOOK_TARGETS`,
`PAYRAM_GEO_LOOKUP_URL`.

Only ports 22 and 80 are open. The database (5432) is never published, and the
API (8080) listens on loopback inside the container.

## Upgrading an existing droplet to v3.14

Droplets do not pull new images by themselves. Before you start, take a droplet snapshot (see "Going back" below) and copy
`/root/payram/payram.env` (it holds your install key until step 1 moves it) and
a database dump somewhere off the droplet. Then, as root:

1. **Pull and restart.**

   ```bash
   docker pull payramapp/payram:latest && systemctl restart payram
   ```

   On this first start the container moves the install key into
   `/root/payram/keys/install.key`, gives the embedded database its own random
   password, and binds the API to loopback. Check with `ls -l /root/payram/keys`
   (you should see `install.key`). The key was still passed in the old way for
   this one start.

2. **Stop passing the key from the service file.** This takes the key out of
   `ps`, `docker inspect` and the old env file inside `/root/payram`. It
   installs the new service file and helpers; on the next start the droplet
   moves `payram.env` to `/etc/payram/` (mode 0600), keeps only the settings
   that apply, and drops `AES_KEY` once the container has saved the key and the
   image is 3.14.0 or later (an older or unknown image keeps it).

   These files run as root, so download them from a fixed commit, never from
   a branch, and check them against the `SHA256SUMS` block in the v3.14
   release notes before installing. Set `ref` to the commit named there. While
   `ref` is the placeholder below, the download fails and nothing is
   installed. (The release owner makes the block with
   `scripts/release-checksums.sh COMMIT`.)

   ```bash
   ref=PINNED_COMMIT_SHA   # from the v3.14 release notes; never main
   base=https://raw.githubusercontent.com/PayRam/payram-digitalocean/$ref/files
   dir=$(mktemp -d) && cd "$dir"
   for f in usr/local/bin/payram-provision-secrets usr/local/bin/payram-wait-for-db \
            usr/local/bin/payram-use-external-db etc/systemd/system/payram.service; do
     curl -fsSL "$base/$f" -o "$(basename "$f")" || { echo "download failed: $f"; break; }
   done
   ```

   Save the `SHA256SUMS` block from the release notes in that folder (a file
   with four lines, `<hash>  <name>`), then check and install in one go. If
   any hash differs, or a file is missing, `sha256sum -c` fails and nothing
   is installed:

   ```bash
   sha256sum -c SHA256SUMS && \
   install -m 0755 payram-provision-secrets payram-wait-for-db payram-use-external-db /usr/local/bin/ && \
   install -m 0644 payram.service /etc/systemd/system/payram.service && \
   systemctl daemon-reload && systemctl restart payram
   ```

3. **Verify the database login.** Give it a minute, then ask PayRam's health
   endpoint (reachable on port 80):

   ```bash
   curl -s http://localhost/api/v1/health
   ```

   The answer is JSON; look for `"status":"ok"` and `"db":"ok"`. `"db":"error"`
   or `"status":"degraded"` means PayRam cannot use its database. Note that the
   endpoint answers 200 even when degraded, so read the text, not the status
   code. If it is not `ok`, PayRam is not serving payments: stop here, do not
   delete anything, and do not restore a snapshot if payouts were sent since
   (see "Going back" below) until the cause is found.

   The container logs are only a hint, because the background workers' output
   does not reach them, so the logs alone prove nothing:

   ```bash
   docker logs --tail 500 payram-mainnet 2>&1 | grep -E 'pool configured|Database connection failed|password authentication failed'
   ```

   The embedded database login is chosen by PayRam itself (the service file
   passes no `POSTGRES_*` settings for it), so the health check is the proof the
   upgraded droplet can reach its database.

4. **Back up the keys folder** as in the section above.

### Going back

There is no in-place way back below v3.14 on a droplet: the droplet image has
no updater, and v3.14 changes how secrets are stored.

- Before upgrading, take a droplet snapshot in the DigitalOcean control panel
  and make sure no payout is pending.
- If the upgrade fails within minutes of the snapshot and nothing was paid out
  since, restoring the snapshot is the way back.
- If payouts were sent after the snapshot, do NOT restore it: the database
  would forget them and a payout could be sent twice. Fix forward, or ask for
  help.

## Close the database port on droplets created before this fix

Droplets built from earlier snapshots publish the embedded Postgres on
port 5432 to the internet, where it accepts the default `payram` login.
Docker-published ports bypass UFW, so the firewall rule alone does not
protect it. On each existing droplet, as root:

```bash
sed -i '/--publish 5432:5432/d' /etc/systemd/system/payram.service
ufw delete allow 5432/tcp
systemctl daemon-reload && systemctl restart payram
```

Payram itself, `payram-status` and backups through `docker exec` keep
working; only outside access to the database stops. Payram images released
after this fix also make the embedded Postgres listen only inside the
container; on those, `docker pull payramapp/payram:latest && systemctl
restart payram` closes it too. Droplets do not pull new images by
themselves.

### After the port was open

Anyone who reached port 5432 could read and change the payments database,
and Postgres keeps no record of who logged in. On a droplet that had it
open, check in the dashboard:

- **Members:** nobody you don't know, and no role was raised.
- **API keys:** revoke every key and create new ones for your integrations.
- **Payout recipients, cold wallet and fund-collector addresses:** each is
  an address you chose. Swept funds and payouts go to them.
- **Webhooks:** every URL is yours.
- **RPC nodes:** only providers you set. A node you don't control can
  report deposits that never happened.
- **Payout limits and auto-approve:** as you set them.

Then have every member change their password. Customer data (emails,
payment history) may have been read.
