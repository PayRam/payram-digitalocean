#!/usr/bin/env bash
# Pins how the droplet handles secrets (security release 3.14.0 plan F1, F10, W7):
#   - the install key is a root-only file, never in `docker run` argv, the journal or a banner
#   - the container environment is /etc/payram/payram.env (0600), outside the bind mount
#   - droplets that still carry the old env file keep working and are migrated once
#   - port 5432 and 8080 are never published or opened
#
# Runs the real scripts against temporary directories (PAYRAM_DATA_DIR,
# PAYRAM_CONFIG_DIR) with stubbed docker/systemctl/Postgres tools. Needs no
# root, no Docker and no network. Usage: tests/droplet-secrets.test.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$REPO/files/usr/local/bin"
UNIT="$REPO/files/etc/systemd/system/payram.service"
PROVISION="$BIN/payram-provision-secrets"

SECRET_KEY="aaaabbbbccccddddeeeeffff0000111122223333444455556666777788889999"
SECRET_DB_PASSWORD='S3cret|pa&ss\word'

PASS=0
FAIL=0
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

ok()   { PASS=$((PASS + 1)); echo "ok   - $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; }
check() { # check DESCRIPTION COMMAND...
  local description="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$description"; else fail "$description"; fi
}
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
has_line() { grep -qxF -- "$2" "$1"; }
lacks_text() { ! grep -qF -- "$2" "$1"; }
mode_is() { [ "$(mode_of "$1")" = "$2" ]; }

# A fresh droplet-shaped sandbox: $DATA_DIR (the bind mount) and $CONFIG_DIR (/etc/payram).
new_sandbox() {
  SANDBOX="$(mktemp -d "$WORK/sandbox.XXXXXX")"
  export PAYRAM_DATA_DIR="$SANDBOX/root-payram" PAYRAM_CONFIG_DIR="$SANDBOX/etc-payram"
  mkdir -p "$PAYRAM_DATA_DIR/db/postgres" "$PAYRAM_DATA_DIR/log/supervisord"
}
run_provision() { "$PROVISION" "$@" >"$SANDBOX/out" 2>&1; }
with_image() { # with_image LABEL COMMAND...: run with the local image reporting LABEL
  local label="$1"; shift
  STUB_IMAGE_LABEL="$label" "$@"
}

# Stubs on PATH; each records what it was called with.
STUBS="$WORK/stubs"
mkdir -p "$STUBS"
cat > "$STUBS/docker" <<'EOF'
#!/usr/bin/env bash
# `docker image inspect` (how the helper reads the image version label) answers
# with $STUB_IMAGE_LABEL; every other call is recorded.
if [ "${1:-}" = image ] && [ "${2:-}" = inspect ]; then
  [ "${STUB_IMAGE_INSPECT_FAILS:-0}" = 1 ] && exit 1
  if [ -e "$STUB_LOG_DIR/pulled-label" ]; then cat "$STUB_LOG_DIR/pulled-label"; else printf '%s\n' "${STUB_IMAGE_LABEL-}"; fi
  exit 0
fi
# `docker pull` replaces the local image with one labelled $STUB_PULL_LABEL (when set).
if [ "${1:-}" = pull ]; then
  [ "${STUB_PULL_FAILS:-0}" = 1 ] && exit 1
  [ -n "${STUB_PULL_LABEL:-}" ] && printf '%s\n' "$STUB_PULL_LABEL" > "$STUB_LOG_DIR/pulled-label"
fi
printf '%s\n' "$@" >> "$STUB_LOG_DIR/docker.argv"
EOF
cat > "$STUBS/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG_DIR/systemctl.argv"
case "$1" in is-active) echo active ;; esac
EOF
cat > "$STUBS/pg_isready" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$STUB_LOG_DIR/pg_isready.argv"
EOF
cat > "$STUBS/curl" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$STUBS"/*
export PATH="$STUBS:$BIN:$PATH"
export PAYRAM_BIN_DIR="$BIN"   # where the scripts find payram-provision-secrets
export STUB_LOG_DIR="$WORK/stub-logs"
export STUB_IMAGE_LABEL=3.14.0   # the image the droplet runs; tests change it
mkdir -p "$STUB_LOG_DIR"

echo "# Static: the unit, image scripts and ufw rules"

check "unit does not pass AES_KEY"                    lacks_text "$UNIT" "AES_KEY"
# shellcheck disable=SC2016  # the literal text ${ is what we search for
check "unit has no \${VAR} expansion (nothing secret lands in ps argv)" lacks_text "$UNIT" '${'
check "unit has no EnvironmentFile (that file is read by systemd into argv)" lacks_text "$UNIT" "EnvironmentFile"
check "unit reads the container env from /etc/payram/payram.env"       grep -q -- "--env-file /etc/payram/payram.env" "$UNIT"
check "unit does not reference the old env file in the bind mount"      lacks_text "$UNIT" "/root/payram/payram.env"
check "unit publishes port 80 only"                   test "$(grep -c -- '--publish' "$UNIT")" = 1
check "unit sets no POSTGRES_* constants (core defaults the bundled database login)" lacks_text "$UNIT" "POSTGRES_"
check "unit does not publish 5432"                    lacks_text "$UNIT" "5432"
check "unit does not publish 8080"                    lacks_text "$UNIT" "8080"
provision_line="$(grep -n 'payram-provision-secrets' "$UNIT" | head -1 | cut -d: -f1)"
wait_line="$(grep -n 'payram-wait-for-db' "$UNIT" | head -1 | cut -d: -f1)"
check "unit provisions secrets before it waits for the DB and before docker run" \
  test -n "$provision_line" -a "$provision_line" -lt "${wait_line:-0}"
check "ufw opens only 22 and 80" \
  test "$(grep -E '^ufw allow ' "$REPO/scripts/payram-prep.sh" | tr -d '\n')" = "ufw allow 22/tcpufw allow 80/tcp"
check "snapshot cleanup wipes the keys folder and /etc/payram" \
  grep -q 'rm -rf /root/payram/payram.env /root/payram/keys /etc/payram' "$REPO/scripts/cleanup.sh"
check "payram-prep makes the secrets helper executable"  grep -q 'chmod +x /usr/local/bin/payram-provision-secrets' "$REPO/scripts/payram-prep.sh"

# No script may execute the env file (a container can write the old one).
sources_env=0
for f in "$REPO"/files/usr/local/bin/* "$REPO"/files/opt/payram/welcome.sh "$REPO"/files/etc/update-motd.d/* \
         "$REPO"/files/var/lib/cloud/scripts/per-instance/* "$REPO"/scripts/*.sh; do
  if grep -Eq '^[[:space:]]*(source|\.)[[:space:]]+"?\$\{?ENV_FILE' "$f"; then sources_env=1; echo "     sources the env file: $f"; fi
done
check "no script sources the env file" test "$sources_env" = 0

for f in "$REPO"/files/usr/local/bin/* "$REPO"/files/opt/payram/welcome.sh "$REPO"/files/etc/update-motd.d/* \
         "$REPO"/files/var/lib/cloud/scripts/per-instance/* "$REPO"/scripts/*.sh "$0"; do
  check "syntax: ${f#"$REPO"/}" bash -n "$f"
done
if command -v shellcheck >/dev/null 2>&1; then
  check "shellcheck is clean" shellcheck -x "$PROVISION" "$BIN/payram-wait-for-db" "$BIN/payram-use-external-db" \
    "$REPO/files/opt/payram/welcome.sh" "$REPO/files/etc/update-motd.d/99-image-readme" \
    "$REPO/files/var/lib/cloud/scripts/per-instance/001-payram-first-boot.sh" "$REPO"/scripts/*.sh
else
  echo "skip - shellcheck is not installed"
fi

echo "# New droplet: first boot creates the key once"

new_sandbox
check "--create succeeds on a new droplet"            run_provision --create
KEY_FILE="$PAYRAM_DATA_DIR/keys/install.key"
ENV_FILE="$PAYRAM_CONFIG_DIR/payram.env"
check "install.key exists with 64 hex characters"     bash -c "[ \"\$(wc -c < '$KEY_FILE')\" -eq 64 ] && grep -Eq '^[0-9a-f]{64}\$' '$KEY_FILE'"
check "install.key is mode 0400"                      mode_is "$KEY_FILE" 400
check "keys folder is mode 0750"                      mode_is "$PAYRAM_DATA_DIR/keys" 750
check "/etc/payram is mode 0700"                      mode_is "$PAYRAM_CONFIG_DIR" 700
check "payram.env is mode 0600"                       mode_is "$ENV_FILE" 600
check "no env file inside the bind mount"             test ! -e "$PAYRAM_DATA_DIR/payram.env"
check "env file carries no AES_KEY"                   lacks_text "$ENV_FILE" "AES_KEY"
check "env file carries no POSTGRES_PASSWORD (embedded DB, none needed)" lacks_text "$ENV_FILE" "POSTGRES_PASSWORD"
check "output never shows the key"                    bash -c "! grep -qF \"\$(cat '$KEY_FILE')\" '$SANDBOX/out'"
check "no stray temp files left in the keys folder"   test "$(find "$PAYRAM_DATA_DIR/keys" -name '.install.key.*' | wc -l | tr -d ' ')" = 0
FIRST_KEY="$(cat "$KEY_FILE")"
check "a later start (no --create) succeeds"          run_provision
check "a later start keeps the same key"              test "$(cat "$KEY_FILE")" = "$FIRST_KEY"
check "env file stays free of AES_KEY after the later start" lacks_text "$ENV_FILE" "AES_KEY"

echo "# Never invent a key"

new_sandbox
check "a start without a key and without --create fails" bash -c "! '$PROVISION' >/dev/null 2>&1"
check "…and made no key"                              test ! -e "$PAYRAM_DATA_DIR/keys/install.key"
touch "$PAYRAM_DATA_DIR/db/postgres/PG_VERSION"
check "--create refuses when a database already exists" bash -c "! '$PROVISION' --create >/dev/null 2>&1"
check "…and made no key"                              test ! -e "$PAYRAM_DATA_DIR/keys/install.key"

echo "# Existing droplet: the old env file is read once, then gone"

write_legacy_env() { # write_legacy_env HOST
  cat > "$PAYRAM_DATA_DIR/payram.env" <<EOF
# Payram environment — generated on first boot.
AES_KEY=$SECRET_KEY
POSTGRES_HOST=$1
POSTGRES_PORT=5432
POSTGRES_DATABASE=payram
POSTGRES_USERNAME=payram
POSTGRES_PASSWORD=$SECRET_DB_PASSWORD
POSTGRES_SSLMODE=prefer
PAYRAM_API_LISTEN=0.0.0.0
PAYRAM_ALLOW_PRIVATE_WEBHOOK_TARGETS=true
PAYRAM_GEO_LOOKUP_URL=https://geo.example.test/lookup
\$(touch $SANDBOX/pwned)
EVIL_SETTING=1
EOF
}

new_sandbox
write_legacy_env localhost
touch "$PAYRAM_DATA_DIR/db/postgres/PG_VERSION"
KEY_FILE="$PAYRAM_DATA_DIR/keys/install.key"; ENV_FILE="$PAYRAM_CONFIG_DIR/payram.env"
check "migration (local image 3.12) succeeds"         with_image 3.12.0 run_provision
check "install.key holds the old key"                 test "$(cat "$KEY_FILE")" = "$SECRET_KEY"
check "install.key is mode 0400"                      mode_is "$KEY_FILE" 400
check "old env file in the bind mount is gone"        test ! -e "$PAYRAM_DATA_DIR/payram.env"
check "new env file is mode 0600"                     mode_is "$ENV_FILE" 600
check "AES_KEY stays in the env file until the container saves the key (older image)" has_line "$ENV_FILE" "AES_KEY=$SECRET_KEY"
check "PAYRAM_API_LISTEN passes through"              has_line "$ENV_FILE" "PAYRAM_API_LISTEN=0.0.0.0"
check "PAYRAM_ALLOW_PRIVATE_WEBHOOK_TARGETS passes through" has_line "$ENV_FILE" "PAYRAM_ALLOW_PRIVATE_WEBHOOK_TARGETS=true"
check "PAYRAM_GEO_LOOKUP_URL passes through"          has_line "$ENV_FILE" "PAYRAM_GEO_LOOKUP_URL=https://geo.example.test/lookup"
check "the never-applied embedded POSTGRES_PASSWORD is dropped" lacks_text "$ENV_FILE" "POSTGRES_PASSWORD"
check "embedded POSTGRES_* settings are dropped"      lacks_text "$ENV_FILE" "POSTGRES_HOST"
check "unknown lines are not copied"                  lacks_text "$ENV_FILE" "EVIL_SETTING"
check "the old file's contents were never executed"   test ! -e "$SANDBOX/pwned"
check "output never shows the key or password"        bash -c "! grep -qE '$SECRET_KEY|S3cret' '$SANDBOX/out'"
touch "$PAYRAM_DATA_DIR/keys/.install-key-in-file"
check "next start (container saved the key) succeeds" run_provision
check "…and AES_KEY leaves the env file"              lacks_text "$ENV_FILE" "AES_KEY"
check "…and install.key is unchanged"                 test "$(cat "$KEY_FILE")" = "$SECRET_KEY"
check "…and the settings are still there"             has_line "$ENV_FILE" "PAYRAM_API_LISTEN=0.0.0.0"

echo "# The image decides whether AES_KEY stays in the environment, not the marker"

prepare_saved_key() { # a droplet whose container has saved the key (marker present) and still has AES_KEY
  new_sandbox
  mkdir -p "$PAYRAM_DATA_DIR/keys" "$PAYRAM_CONFIG_DIR"
  printf '%s' "$SECRET_KEY" > "$PAYRAM_DATA_DIR/keys/install.key"; chmod 0400 "$PAYRAM_DATA_DIR/keys/install.key"
  touch "$PAYRAM_DATA_DIR/keys/.install-key-in-file"
  printf 'PAYRAM_API_LISTEN=0.0.0.0\nAES_KEY=%s\n' "$SECRET_KEY" > "$PAYRAM_CONFIG_DIR/payram.env"
  ENV_FILE="$PAYRAM_CONFIG_DIR/payram.env"
}

prepare_saved_key
check "marker present, image 3.12: start succeeds"         with_image 3.12.0 run_provision
check "marker present, image 3.12: AES_KEY stays"          has_line "$ENV_FILE" "AES_KEY=$SECRET_KEY"
prepare_saved_key
check "marker present, image label with arm64 suffix 3.12.0-arm64: AES_KEY stays" with_image 3.12.0-arm64 run_provision
check "…still there"                                       has_line "$ENV_FILE" "AES_KEY=$SECRET_KEY"
prepare_saved_key
check "marker present, image version unknown (no label): AES_KEY stays" with_image "" run_provision
check "…still there"                                       has_line "$ENV_FILE" "AES_KEY=$SECRET_KEY"
prepare_saved_key
check "marker present, docker cannot inspect the image: AES_KEY stays" env STUB_IMAGE_INSPECT_FAILS=1 "$PROVISION"
check "…still there"                                       has_line "$ENV_FILE" "AES_KEY=$SECRET_KEY"
prepare_saved_key
check "marker present, image 3.14.0: start succeeds"       with_image 3.14.0 run_provision
check "marker present, image 3.14.0: AES_KEY is dropped"   lacks_text "$ENV_FILE" "AES_KEY"
check "…install.key is untouched"                          test "$(cat "$PAYRAM_DATA_DIR/keys/install.key")" = "$SECRET_KEY"
prepare_saved_key
check "marker present, image 3.14.1-arm64: AES_KEY is dropped" with_image 3.14.1-arm64 run_provision
check "…dropped"                                           lacks_text "$ENV_FILE" "AES_KEY"
prepare_saved_key
check "marker present, image v4.0.0: AES_KEY is dropped"   with_image v4.0.0 run_provision
check "…dropped"                                           lacks_text "$ENV_FILE" "AES_KEY"
prepare_saved_key
rm -f "$PAYRAM_DATA_DIR/keys/.install-key-in-file"
check "no marker yet, image 3.14.0: start succeeds"        with_image 3.14.0 run_provision
check "no marker yet: AES_KEY stays until the container saved the key" has_line "$ENV_FILE" "AES_KEY=$SECRET_KEY"

# The Smart Bridge hotfix is 3.13.x: it has NONE of the security release (no
# keys/install.key), so it must always keep AES_KEY, marker or not.
for old_line in 3.13.0 3.13.2 v3.13.0 3.13.0-arm64 3.9.0 2.99.0; do
  prepare_saved_key
  check "marker present, image $old_line (before the security release): start succeeds" with_image "$old_line" run_provision
  check "marker present, image $old_line: AES_KEY stays" has_line "$ENV_FILE" "AES_KEY=$SECRET_KEY"
done
prepare_saved_key
printf 'PAYRAM_API_LISTEN=0.0.0.0\n' > "$ENV_FILE"
check "image 3.13.0, key file but no AES_KEY in the env: AES_KEY is put back" with_image 3.13.0 run_provision
check "…put back from install.key"                       has_line "$ENV_FILE" "AES_KEY=$SECRET_KEY"
prepare_saved_key
check "marker present, image 3.14.0 exactly: AES_KEY is dropped (the first security image)" with_image 3.14.0 run_provision
check "…dropped"                                          lacks_text "$ENV_FILE" "AES_KEY"
prepare_saved_key
check "marker present, image 3.14.0-rc1: treated as 3.14.0, dropped" with_image 3.14.0-rc1 run_provision
check "…dropped"                                          lacks_text "$ENV_FILE" "AES_KEY"
new_sandbox
check "new droplet, local image 3.13.0: --create succeeds" with_image 3.13.0 run_provision --create
check "new droplet, local image 3.13.0: AES_KEY is in the env (the hotfix image reads nothing else)" bash -c "grep -qx \"AES_KEY=\$(cat '$PAYRAM_DATA_DIR/keys/install.key')\" '$PAYRAM_CONFIG_DIR/payram.env'"
check "the helper names one security release constant"    grep -q '^SECURITY_RELEASE_VERSION="3.14.0"' "$PROVISION"
check "the helper has no hard-coded 3.13 minor gate left" bash -c "! grep -qE -- '-ge 13|-eq 3 \\]' '$PROVISION'"

# The documented way back below 3.14: the key is put back for an older image.
prepare_saved_key
with_image 3.14.0 run_provision
check "3.14 start dropped AES_KEY"                         lacks_text "$ENV_FILE" "AES_KEY"
check "rollback to image 3.12: start succeeds"             with_image 3.12.0 run_provision
check "rollback to image 3.12: AES_KEY is back in the environment file" has_line "$ENV_FILE" "AES_KEY=$SECRET_KEY"
check "rollback to image 3.12: output never shows the key" bash -c "! grep -qF '$SECRET_KEY' '$SANDBOX/out'"
check "rollback to image 3.12: env file is still mode 0600" mode_is "$ENV_FILE" 600
check "going forward to 3.14 again drops it"               with_image 3.14.0 run_provision
check "…dropped again"                                     lacks_text "$ENV_FILE" "AES_KEY"

# A new droplet whose local image is older than 3.14 (snapshot built early)
# needs the key in its environment; one on 3.14 never carries it.
new_sandbox
check "new droplet, local image 3.12: --create succeeds"   with_image 3.12.0 run_provision --create
check "new droplet, local image 3.12: AES_KEY is in the env (the image reads nothing else)" bash -c "grep -qx \"AES_KEY=\$(cat '$PAYRAM_DATA_DIR/keys/install.key')\" '$PAYRAM_CONFIG_DIR/payram.env'"
new_sandbox
check "new droplet, image 3.14: --create succeeds"         with_image 3.14.0 run_provision --create
check "new droplet, image 3.14: no AES_KEY"                lacks_text "$PAYRAM_CONFIG_DIR/payram.env" "AES_KEY"
check "the unit and the helper name the same image"        bash -c "grep -oE 'payramapp/payram:[a-z0-9.]+' '$UNIT' | tail -1 | grep -qxF \"\$(grep -oE 'payramapp/payram:[a-z0-9.]+' '$PROVISION' | head -1)\""

new_sandbox
write_legacy_env "db.example.test"
KEY_FILE="$PAYRAM_DATA_DIR/keys/install.key"; ENV_FILE="$PAYRAM_CONFIG_DIR/payram.env"
check "external-DB migration succeeds"                run_provision
check "external DB host is kept"                      has_line "$ENV_FILE" "POSTGRES_HOST=db.example.test"
check "external DB password is kept exactly"          has_line "$ENV_FILE" "POSTGRES_PASSWORD=$SECRET_DB_PASSWORD"

new_sandbox
write_legacy_env localhost
mkdir -p "$PAYRAM_DATA_DIR/keys"; printf '%s' "$SECRET_KEY" > "$PAYRAM_DATA_DIR/keys/install.key"
touch "$PAYRAM_DATA_DIR/keys/.install-key-in-file"
check "migration when the container already saved the key" run_provision
check "…AES_KEY is not added to the env file"         lacks_text "$PAYRAM_CONFIG_DIR/payram.env" "AES_KEY"

new_sandbox
printf 'AES_KEY=not valid!\n' > "$PAYRAM_DATA_DIR/payram.env"
check "a malformed old key stops the start"           bash -c "! '$PROVISION' >/dev/null 2>&1"
check "…and the old env file is left for you to fix"  test -f "$PAYRAM_DATA_DIR/payram.env"

echo "# --get reads one value and nothing else"

new_sandbox
mkdir -p "$PAYRAM_CONFIG_DIR"
printf 'POSTGRES_HOST=db.example.test\nPOSTGRES_PASSWORD="quoted pw"\n' > "$PAYRAM_CONFIG_DIR/payram.env"
check "--get returns the value"                       test "$("$PROVISION" --get POSTGRES_HOST)" = "db.example.test"
check "--get strips one pair of quotes"               test "$("$PROVISION" --get POSTGRES_PASSWORD)" = "quoted pw"
check "--get of an unset name is empty and succeeds"  test "$("$PROVISION" --get PAYRAM_API_LISTEN)" = ""
check "--get rejects a name that is not a variable"   bash -c "! '$PROVISION' --get 'A;B' >/dev/null 2>&1"
check "--get without an env file is empty and succeeds" bash -c "PAYRAM_CONFIG_DIR='$SANDBOX/missing' '$PROVISION' --get X"

echo "# Simulated docker run: no secret in ps-visible argv"

# Runs the unit's real ExecStart line with docker stubbed, after the helper
# provisioned the droplet; returns the argv docker received.
simulate_docker_run() {
  rm -f "$STUB_LOG_DIR/docker.argv"
  local exec_line
  exec_line="$(awk '/^ExecStart=/{sub(/^ExecStart=/,""); line=$0; while (line ~ /\\$/) {sub(/\\$/,"",line); getline nxt; line=line nxt} print line}' "$UNIT")"
  exec_line="${exec_line//\/usr\/bin\/docker/docker}"
  exec_line="${exec_line//\/etc\/payram/$PAYRAM_CONFIG_DIR}"
  bash -c "$exec_line" >/dev/null 2>&1
}

new_sandbox
run_provision --create
KEY_VALUE="$(cat "$PAYRAM_DATA_DIR/keys/install.key")"
check "docker run is invoked"                         simulate_docker_run
check "new droplet: argv has no key"                  lacks_text "$STUB_LOG_DIR/docker.argv" "$KEY_VALUE"
check "new droplet: argv has no AES_KEY"              lacks_text "$STUB_LOG_DIR/docker.argv" "AES_KEY"
check "new droplet: argv names the root-only env file" has_line "$STUB_LOG_DIR/docker.argv" "$PAYRAM_CONFIG_DIR/payram.env"
check "new droplet: argv publishes only port 80"      bash -c "grep -c -E '^[0-9]+:[0-9]+$' '$STUB_LOG_DIR/docker.argv' | grep -qx 1 && grep -qx '80:80' '$STUB_LOG_DIR/docker.argv'"

new_sandbox
write_legacy_env "db.example.test"
run_provision
check "migrated external-DB droplet: docker run is invoked" simulate_docker_run
check "…argv has no key"                              lacks_text "$STUB_LOG_DIR/docker.argv" "$SECRET_KEY"
check "…argv has no DB password"                      lacks_text "$STUB_LOG_DIR/docker.argv" "S3cret"
check "…argv has no POSTGRES_PASSWORD"                lacks_text "$STUB_LOG_DIR/docker.argv" "POSTGRES_PASSWORD"

echo "# The helper is the only writer of the env file: --set (value on stdin) and --unset"

new_sandbox
run_provision --create
ENV_FILE="$PAYRAM_CONFIG_DIR/payram.env"
check "--set adds a setting from stdin"               bash -c "printf '%s\n' 'first value' | '$PROVISION' --set PAYRAM_GEO_LOOKUP_URL"
check "…it is in the file"                            has_line "$ENV_FILE" "PAYRAM_GEO_LOOKUP_URL=first value"
check "--set replaces, never duplicates"              bash -c "printf '%s\n' '$SECRET_DB_PASSWORD' | '$PROVISION' --set PAYRAM_GEO_LOOKUP_URL"
check "…a value with | & \\ is stored exactly"        has_line "$ENV_FILE" "PAYRAM_GEO_LOOKUP_URL=$SECRET_DB_PASSWORD"
check "…exactly one line for the name"                test "$(grep -c '^PAYRAM_GEO_LOOKUP_URL=' "$ENV_FILE")" = 1
check "…file is still mode 0600"                      mode_is "$ENV_FILE" 600
check "--set leaves the other settings alone"         bash -c "grep -q 'optional settings' '$ENV_FILE' || grep -q '^#' '$ENV_FILE'"
check "--set rejects a name that is not a variable"   bash -c "! printf 'x\n' | '$PROVISION' --set 'A;B' >/dev/null 2>&1"
check "--set rejects an empty value"                  bash -c "! printf '\n' | '$PROVISION' --set PAYRAM_API_LISTEN >/dev/null 2>&1"
check "--set rejects a value with a control character" bash -c "! printf 'a\001b\n' | '$PROVISION' --set PAYRAM_API_LISTEN >/dev/null 2>&1"
check "…and wrote nothing for it"                      bash -c "! grep -q '^PAYRAM_API_LISTEN=' '$ENV_FILE'"
check "--set without an env file fails"               bash -c "! printf 'x\n' | PAYRAM_CONFIG_DIR='$SANDBOX/missing' '$PROVISION' --set PAYRAM_API_LISTEN >/dev/null 2>&1"
check "--set never prints the value"                  bash -c "printf '%s\n' '$SECRET_DB_PASSWORD' | '$PROVISION' --set POSTGRES_PASSWORD 2>&1 | grep -q 'S3cret'; [ \$? -ne 0 ]"
check "--unset removes every line of that name"       bash -c "'$PROVISION' --unset POSTGRES_PASSWORD && ! grep -q '^POSTGRES_PASSWORD=' '$ENV_FILE'"
check "--unset of a name that is not there succeeds"  "$PROVISION" --unset POSTGRES_PORT
check "payram-use-external-db does not write the env file itself (no temp file, no >> to it)" \
  bash -c "! grep -qE 'mktemp|>> *\"?\\\$(ENV_FILE|tmp)|grep -v' '$BIN/payram-use-external-db'"
check "payram-use-external-db hands every setting to the helper" bash -c "grep -q 'payram-provision-secrets' '$BIN/payram-use-external-db'"

echo "# payram-use-external-db keeps the password out of argv and the file root-only"

new_sandbox
run_provision --create
rm -f "$STUB_LOG_DIR/systemctl.argv"
check "switch to an external DB with --password-stdin" \
  bash -c "printf '%s\n' '$SECRET_DB_PASSWORD' | '$BIN/payram-use-external-db' --host db.example.test --port 25060 --database payram --username doadmin --password-stdin --skip-check"
ENV_FILE="$PAYRAM_CONFIG_DIR/payram.env"
check "password with | & \\ is stored exactly as typed" has_line "$ENV_FILE" "POSTGRES_PASSWORD=$SECRET_DB_PASSWORD"
check "env file is still mode 0600"                   mode_is "$ENV_FILE" 600
check "service was restarted"                         grep -q 'restart payram.service' "$STUB_LOG_DIR/systemctl.argv"
check "wait-for-db sees the external host and does not put the password in argv" bash -c "
  rm -f '$STUB_LOG_DIR/pg_isready.argv'; '$BIN/payram-wait-for-db' 5 >/dev/null 2>&1
  grep -qx 'db.example.test' '$STUB_LOG_DIR/pg_isready.argv' && ! grep -qF 'S3cret' '$STUB_LOG_DIR/pg_isready.argv'"
check "--revert succeeds"                             "$BIN/payram-use-external-db" --revert
check "--revert removes every POSTGRES_* line (embedded needs none)" bash -c "! grep -q '^POSTGRES_' '$ENV_FILE'"
check "wait-for-db treats the embedded DB as nothing to wait for" "$BIN/payram-wait-for-db" 5

echo "# Banners never print secrets"

new_sandbox
write_legacy_env "db.example.test"
run_provision
touch "$PAYRAM_DATA_DIR/keys/.install-key-in-file"
run_provision
"$REPO/files/etc/update-motd.d/99-image-readme" > "$SANDBOX/motd" 2>&1
HOME="$SANDBOX" "$REPO/files/opt/payram/welcome.sh" > "$SANDBOX/welcome" 2>&1
check "MOTD shows no key and no password"             bash -c "! grep -qE '$SECRET_KEY|S3cret' '$SANDBOX/motd'"
check "welcome shows no key and no password"          bash -c "! grep -qE '$SECRET_KEY|S3cret' '$SANDBOX/welcome'"
check "MOTD points at the root-only env file"         grep -qF "$PAYRAM_CONFIG_DIR/payram.env" "$SANDBOX/motd"
check "MOTD never points at the old env file in the bind mount" bash -c "! grep -q '/root/payram/payram.env' '$SANDBOX/motd'"
check "MOTD tells you to back up the keys folder"     grep -q '/root/payram/keys' "$SANDBOX/motd"
check "welcome tells you to back up the keys folder"  grep -q 'keys' "$SANDBOX/welcome"
check "welcome points at /etc/payram/payram.env"      grep -q '/etc/payram/payram.env' "$SANDBOX/welcome"

echo "# Order: payram.service may start before first boot; a Managed DB must still win"

FIRST_BOOT="$REPO/files/var/lib/cloud/scripts/per-instance/001-payram-first-boot.sh"
write_managed_db_credentials() {
  cat > "$1" <<EOF
db_host=managed.example.test
db_port=25060
db_database=defaultdb
db_username=doadmin
db_password=managed-pw-1
EOF
}
first_boot() { # first_boot CREDENTIALS_FILE
  PAYRAM_FIRST_BOOT_LOG="$SANDBOX/first-boot.log" PAYRAM_DBAAS_CREDS="$1" PAYRAM_BIN_DIR="$BIN" bash "$FIRST_BOOT" >"$SANDBOX/first-boot.out" 2>&1
}

new_sandbox
ENV_FILE="$PAYRAM_CONFIG_DIR/payram.env"
write_managed_db_credentials "$SANDBOX/dbaas"
check "the unit's helper, run by systemd before first boot, fails (no key yet)" bash -c "! '$PROVISION' >/dev/null 2>&1"
check "…and leaves no env file that first boot would mistake for finished config" test ! -e "$ENV_FILE"
check "…and made no key"                              test ! -e "$PAYRAM_DATA_DIR/keys/install.key"
check "first boot succeeds after that failed early start" first_boot "$SANDBOX/dbaas"
check "Managed DB host is in the env file (never the embedded database)" has_line "$ENV_FILE" "POSTGRES_HOST=managed.example.test"
check "Managed DB password is in the env file"        has_line "$ENV_FILE" "POSTGRES_PASSWORD=managed-pw-1"
check "first boot made the install key"               test -s "$PAYRAM_DATA_DIR/keys/install.key"
check "the unit's helper now succeeds and keeps the Managed DB" bash -c "'$PROVISION' >/dev/null 2>&1 && grep -qx 'POSTGRES_HOST=managed.example.test' '$ENV_FILE'"
check "first boot did not print the DB password"      bash -c "! grep -q 'managed-pw-1' '$SANDBOX/first-boot.out' '$SANDBOX/first-boot.log'"

# An env file without POSTGRES_HOST (what an early start used to leave behind)
# must not make first boot skip the Managed DB.
new_sandbox
ENV_FILE="$PAYRAM_CONFIG_DIR/payram.env"
mkdir -p "$PAYRAM_CONFIG_DIR"; printf '# header only\nPAYRAM_API_LISTEN=0.0.0.0\n' > "$ENV_FILE"
write_managed_db_credentials "$SANDBOX/dbaas"
check "first boot with a header-only env file succeeds" first_boot "$SANDBOX/dbaas"
check "…still configures the Managed DB"              has_line "$ENV_FILE" "POSTGRES_HOST=managed.example.test"
check "…keeps the setting already in the file"        has_line "$ENV_FILE" "PAYRAM_API_LISTEN=0.0.0.0"
check "…and the file is still mode 0600"              mode_is "$ENV_FILE" 600

# The image is pulled before the key is created, so the version that will run
# decides whether AES_KEY is needed (a snapshot baked before 3.14 must not
# force the key into the environment of a droplet that then runs 3.14).
new_sandbox
rm -f "$STUB_LOG_DIR/pulled-label"
check "first boot, baked image 3.12 and pull gives 3.14, succeeds" env STUB_IMAGE_LABEL=3.12.0 STUB_PULL_LABEL=3.14.0 \
  PAYRAM_FIRST_BOOT_LOG="$SANDBOX/first-boot.log" PAYRAM_DBAAS_CREDS="$SANDBOX/none" PAYRAM_BIN_DIR="$BIN" bash "$FIRST_BOOT"
check "…the install key exists"                       test -s "$PAYRAM_DATA_DIR/keys/install.key"
check "…and AES_KEY is not in the environment file (the image that runs reads the key file)" lacks_text "$PAYRAM_CONFIG_DIR/payram.env" "AES_KEY"
rm -f "$STUB_LOG_DIR/pulled-label"

new_sandbox
check "first boot, pull gives 3.12, passes the key for it" env STUB_IMAGE_LABEL=3.12.0 STUB_PULL_LABEL=3.12.0 \
  PAYRAM_FIRST_BOOT_LOG="$SANDBOX/first-boot.log" PAYRAM_DBAAS_CREDS="$SANDBOX/none" PAYRAM_BIN_DIR="$BIN" bash "$FIRST_BOOT"
check "…AES_KEY is in the environment file"           grep -q '^AES_KEY=' "$PAYRAM_CONFIG_DIR/payram.env"
rm -f "$STUB_LOG_DIR/pulled-label"

new_sandbox
check "first boot still makes the key and restarts when the pull fails (baked image)" env STUB_PULL_FAILS=1 \
  PAYRAM_FIRST_BOOT_LOG="$SANDBOX/first-boot.log" PAYRAM_DBAAS_CREDS="$SANDBOX/none" PAYRAM_BIN_DIR="$BIN" bash "$FIRST_BOOT"
check "…install key exists"                           test -s "$PAYRAM_DATA_DIR/keys/install.key"

# No Managed DB: embedded, no POSTGRES_* at all.
new_sandbox
ENV_FILE="$PAYRAM_CONFIG_DIR/payram.env"
check "first boot without a Managed DB succeeds"      first_boot "$SANDBOX/no-such-credentials"
check "…writes no POSTGRES_* (embedded)"              bash -c "! grep -q '^POSTGRES_' '$ENV_FILE'"

echo "# A failed key generation never leaves an empty or short install.key"

fake_openssl() { # fake_openssl BODY
  local dir
  dir="$(mktemp -d "$WORK/openssl.XXXXXX")"
  printf '#!/bin/sh\n%s\n' "$1" > "$dir/openssl"; chmod +x "$dir/openssl"
  echo "$dir"
}
for body in 'exit 1' 'exit 0' 'echo abc123' 'echo zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz' \
            'echo aaaabbbbccccddddeeeeffff0000111122223333444455556666777788889999ab'; do
  new_sandbox
  bad_dir="$(fake_openssl "$body")"
  check "--create refuses when openssl does '$body'" bash -c "! PATH='$bad_dir':\$PATH '$PROVISION' --create >/dev/null 2>&1"
  check "…no install.key"                             test ! -e "$PAYRAM_DATA_DIR/keys/install.key"
  check "…no empty file or temp file in the keys folder" test "$(find "$PAYRAM_DATA_DIR/keys" -type f 2>/dev/null | wc -l | tr -d ' ')" = 0
done

echo "# README: the upgrade downloads are pinned and checked with sha256sum -c"

CHECKSUMS="$REPO/scripts/release-checksums.sh"
UPGRADE_FILES="payram-provision-secrets payram-wait-for-db payram-use-external-db payram.service"
check "README does not download root scripts from the moving main branch" bash -c "! grep -E 'raw.githubusercontent.com/PayRam/payram-digitalocean/main' '$REPO/README.md'"
# shellcheck disable=SC2016  # the literal text $ref is what we search for
check "README downloads from a pinned \$ref"          grep -q 'raw.githubusercontent.com/PayRam/payram-digitalocean/\$ref/' "$REPO/README.md"
check "README verifies with sha256sum -c SHA256SUMS"   grep -q 'sha256sum -c SHA256SUMS' "$REPO/README.md"
check "README does not leave the hashes to a comparison by eye" bash -c "! grep -qi 'compare the four hashes' '$REPO/README.md'"
check "README installs only after the check passes"   bash -c "grep -q 'sha256sum -c SHA256SUMS.*&&' '$REPO/README.md' || grep -A3 'sha256sum -c SHA256SUMS' '$REPO/README.md' | grep -q '&&'"
check "release-checksums.sh exists and is executable"  test -x "$CHECKSUMS"
for f in $UPGRADE_FILES; do
  check "README step 2 names $f"                       grep -q "$f" "$REPO/README.md"
done
if [ -x "$CHECKSUMS" ] && git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1; then
  head_sha="$(git -C "$REPO" rev-parse HEAD)"
  sums_dir="$(mktemp -d "$WORK/sums.XXXXXX")"
  "$CHECKSUMS" "$head_sha" > "$sums_dir/SHA256SUMS" 2>"$sums_dir/err"
  check "release-checksums.sh prints exactly four lines for a commit" test "$(wc -l < "$sums_dir/SHA256SUMS" | tr -d ' ')" = 4
  check "…each is 'sha256  name' for the four files" bash -c "
    for f in $UPGRADE_FILES; do grep -Eq \"^[0-9a-f]{64}  \$f\\\$\" '$sums_dir/SHA256SUMS' || exit 1; done"
  # The hashes are those of the committed files, so they match a download of that commit.
  for f in $UPGRADE_FILES; do
    case "$f" in payram.service) path=etc/systemd/system/payram.service ;; *) path="usr/local/bin/$f" ;; esac
    git -C "$REPO" show "$head_sha:files/$path" > "$sums_dir/$f"
  done
  sum_check() { (cd "$sums_dir" && { sha256sum -c SHA256SUMS 2>/dev/null || shasum -a 256 -c SHA256SUMS; } >/dev/null 2>&1); }
  check "sha256sum -c accepts files downloaded from that commit" sum_check
  printf '\n# tampered\n' >> "$sums_dir/payram.service"
  sum_check_fails() { ! sum_check; }
  check "sha256sum -c rejects a changed file"           sum_check_fails
  check "release-checksums.sh refuses an unknown commit and prints nothing" \
    bash -c "out=\$('$CHECKSUMS' no-such-commit-0000 2>/dev/null); rc=\$?; [ \$rc -ne 0 ] && [ -z \"\$out\" ]"
  check "release-checksums.sh reads the commit (git show), not the working tree" grep -q 'git .*show' "$CHECKSUMS"
else
  echo "skip - release-checksums.sh checks need a git checkout"
fi

echo "# README: verify the database login after the upgrade"

check "README has a verify-after-upgrade step"         grep -q 'Verify the database login' "$REPO/README.md"
check "…it asks the health endpoint (the proof)"       grep -q 'curl -s http://localhost/api/v1/health' "$REPO/README.md"
check "…it says to look for \"db\":\"ok\""             grep -qF '"db":"ok"' "$REPO/README.md"
check "…it reads the container logs only as a hint"     grep -q 'docker logs .*payram-mainnet' "$REPO/README.md"
check "…it says the logs alone prove nothing"           grep -qi 'logs alone' "$REPO/README.md"
verify_line="$(grep -n 'Verify the database login' "$REPO/README.md" | head -1 | cut -d: -f1)"
backup_line="$(grep -n 'Back up the keys folder\*\* as in the section' "$REPO/README.md" | head -1 | cut -d: -f1)"
install_line="$(grep -n 'systemctl daemon-reload && systemctl restart payram' "$REPO/README.md" | head -1 | cut -d: -f1)"
check "…it comes after the new service file is installed" test -n "$verify_line" -a "$verify_line" -gt "${install_line:-999999}"
check "…and before the backup step"                    test -n "$verify_line" -a "$verify_line" -lt "${backup_line:-0}"

echo "# README: no in-place rollback on droplets (owner decision 2026-12-05)"

check "README does not tell droplets to run prepare-rollback" bash -c "! grep -q 'prepare-rollback' '$REPO/README.md'"
check "README does not tell you to retag an older image"      bash -c "! grep -q 'OLDER_VERSION' '$REPO/README.md'"
check "README says to take a droplet snapshot before upgrading" grep -qi 'droplet snapshot' "$REPO/README.md"
check "README says there is no in-place way back below 3.14"  grep -q 'no in-place way back' "$REPO/README.md"
check "README says not to restore the snapshot after payouts were sent" grep -q 'do NOT restore' "$REPO/README.md"

echo "# First boot"

check "first-boot never prints or echoes the key"     bash -c "! grep -nE 'echo.*(AES_KEY|install\\.key.*\\\$)' '$REPO/files/var/lib/cloud/scripts/per-instance/001-payram-first-boot.sh'"
check "first-boot no longer generates a POSTGRES_PASSWORD" bash -c "! grep -q 'openssl rand' '$REPO/files/var/lib/cloud/scripts/per-instance/001-payram-first-boot.sh'"
check "first-boot asks the helper to create the key (--create) exactly once" \
  test "$(grep -c -- 'payram-provision-secrets" --create' "$REPO/files/var/lib/cloud/scripts/per-instance/001-payram-first-boot.sh")" = 1

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
