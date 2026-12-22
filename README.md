# payram-digitalocean

DigitalOcean Marketplace 1-Click App for [PayRam](https://payram.com), the
self-hosted crypto payment gateway.

A Packer template that builds the snapshot. A droplet made from it installs
PayRam on first boot with
[`setup_payram.sh`](https://github.com/PayRam/payram-scripts), the installer
every PayRam server uses, which also installs `payram-updater`. From then on a
droplet is a normal PayRam server: same paths, same commands, same updates.
This repo holds only what DigitalOcean needs: the firewall, the first-boot
hook, a Managed Database created with the droplet, and the login banner.

| On a droplet | |
|---|---|
| Update PayRam | the **Update** button in the dashboard |
| Domain and HTTPS, other options | `bash <(curl -fsSL https://payram.com/setup_payram.sh)` |
| Data and keys | `/root/.payram-core` (back up `keys/` together with the database) |
| Settings | `/root/.payraminfo/config.env` |
| Logs | `docker logs payram`; the first boot: `/var/log/payram-first-boot.log` |

## Droplets from snapshots before v1.1.0

They ran PayRam in their own way, without the updater. As root, once:

```bash
bash <(curl -fsSL https://payram.com/setup_payram.sh) --update
```

This makes the droplet a normal install and then updates PayRam. Take a droplet
snapshot first, and restore it only if no payouts were sent since: the database
would forget them, and a payout could be sent twice. If PayRam does not answer after the change, the droplet is put
back as it was. The old `payram-*` commands and `payram.service` are kept in
`/root/.payram-backups/droplet-setup` but no longer used; `/root/payram` still
leads to the data. A droplet with extra settings in `payram.service` or
`payram.env`, or with its data on a separate volume, is not changed; the command
says why.

## Building the snapshot

`packer build marketplace-image.json`, with `DIGITALOCEAN_TOKEN` set. The build stops if
the released installer cannot install without questions, so release
payram-scripts first.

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
