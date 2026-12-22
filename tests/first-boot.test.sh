#!/usr/bin/env bash
# Runs the real first-boot script and login banner with stand-ins for curl, docker,
# pg_isready and the installer. Needs no root, Docker or network.
#   tests/first-boot.test.sh
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIRST_BOOT="$REPO/files/var/lib/cloud/scripts/per-instance/001-payram-first-boot.sh"
failed=0
check() { local what="$1"; shift; if "$@"; then echo "ok   - $what"; else echo "FAIL - $what"; failed=1; fi; }
says() { grep -q -- "$1" "$box/out"; }
says_not() { ! grep -q -- "$1" "$box/out"; }

# installer NAME: a stand-in that prints its name, options and database. It leaves
# PayRam and the updater running, except in the first $FAILS runs, which leave $LEAVES.
installer() {
  printf '%s\n' '#!/bin/bash' 'main() {' \
    "echo \"$1 installer: \$* host=\${POSTGRES_HOST:-none} tls=\${POSTGRES_SSLMODE:-none}\"" \
    'n=$(cat "$BOX/tries" 2>/dev/null || echo 0); echo $((n + 1)) > "$BOX/tries"' \
    'if [ "$n" -lt "${FAILS:-0}" ]; then for f in ${LEAVES:-}; do touch "$BOX/$f"; done; return "${FAIL_CODE:-1}"; fi' \
    'touch "$BOX/config.env" "$BOX/container" "$BOX/updater"' '}' '' 'main "$@"' '' ''
}
new_box() {
  box="$(mktemp -d)"; mkdir "$box/bin"
  installer saved > "$box/saved.sh"; installer newest > "$box/newest.sh"
  printf '#!/bin/bash\n[ -z "${NO_NETWORK:-}" ] || exit 6\nfor a; do :; done\ncp "$BOX/newest.sh" "$a"\n' > "$box/bin/curl"
  printf '#!/bin/bash\n[ -e "$BOX/container" ] && echo true\n' > "$box/bin/docker"
  printf '#!/bin/bash\n[ -e "$BOX/updater" ]\n' > "$box/bin/systemctl"
  printf '#!/bin/bash\n[ -z "${DATABASE_DOWN:-}" ]\n' > "$box/bin/pg_isready"
  chmod +x "$box"/bin/*
}
first_boot() {
  BOX="$box" PATH="$box/bin:$PATH" PAYRAM_FIRST_BOOT_LOG="$box/log" PAYRAM_SAVED_SETUP="$box/saved.sh" \
    PAYRAM_CONFIG="$box/config.env" PAYRAM_DBAAS_CREDS="$box/creds" RETRY_SECONDS=0 DATABASE_WAIT_SECONDS=1 bash "$FIRST_BOOT" > "$box/out" 2>&1
  code=$?; sleep 0.3
}

new_box; first_boot
check "the newest installer is used, blank lines at its end or not" says "newest installer: --mainnet --unattended host=none"
check "it ends well" test "$code" = 0
check "the log is private" test "$(stat -c %a "$box/log" 2>/dev/null || stat -f %Lp "$box/log")" = 600
check "the log says it is complete" says "first boot complete"

new_box; head -n 3 "$box/newest.sh" > "$box/cut"; mv "$box/cut" "$box/newest.sh"; first_boot
check "a download that was cut off is not used" says "saved installer: --mainnet"
new_box; NO_NETWORK=1 first_boot
check "without a download the saved installer is used" says "saved installer: --mainnet"

new_box; FAILS=2 first_boot
check "a failed install is tried again" test "$(cat "$box/tries")" = 3
check "and ends well" test "$code" = 0
new_box; FAILS=9 first_boot
check "it gives up after five" test "$(cat "$box/tries")" = 5
check "and says it failed" says "first boot failed"
check "with an exit code" test "$code" != 0
new_box; first_boot; rm "$box/tries" "$box/container"   # its snapshot, booting: PayRam is not up yet
first_boot
check "a droplet made from a snapshot is left as it is" test ! -e "$box/tries"
check "and that is a success" test "$code" = 0

new_box; FAILS=1 LEAVES="config.env" first_boot
check "settings saved but PayRam not started: --update goes on" says "newest installer: --update --unattended"
check "and ends well" test "$code" = 0
new_box; FAILS=1 LEAVES="config.env container" FAIL_CODE=0 first_boot
check "an installer that says fine without the updater is not believed" test "$(cat "$box/tries")" = 2
new_box; FAILS=9 FAIL_CODE=0 first_boot
check "nor one that says fine without PayRam" says "first boot failed"

new_box; printf 'db_host=db.example.com\ndb_port=25060\ndb_database=defaultdb\ndb_username=doadmin\ndb_password=TestOnly1\n' > "$box/creds"; first_boot
check "a Managed Database is used, always encrypted" says "host=db.example.com tls=require"
check "its password is never printed" says_not TestOnly1
new_box; printf 'db_host=db.example.com\n' > "$box/creds"; first_boot
check "an incomplete login means the built-in database" says "host=none"

exit "$failed"
