#!/usr/bin/env bash
# Prints the SHA256SUMS block for the four files an existing droplet downloads
# to upgrade (README, "Upgrading an existing droplet"), as they are at one commit.
# Paste the output into the release notes next to the commit sha; the README
# tells operators to save it as SHA256SUMS and run `sha256sum -c SHA256SUMS`.
#
#   scripts/release-checksums.sh [COMMIT]     (default: HEAD)
#
# Reads the committed files with `git show`, so a modified working tree cannot
# change the result. Prints nothing and exits non-zero on any failure.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# published name (what the README downloads it as) and path in the repo
FILES=(
  "payram-provision-secrets files/usr/local/bin/payram-provision-secrets"
  "payram-wait-for-db files/usr/local/bin/payram-wait-for-db"
  "payram-use-external-db files/usr/local/bin/payram-use-external-db"
  "payram.service files/etc/systemd/system/payram.service"
)

if command -v sha256sum >/dev/null 2>&1; then
  hash_stdin() { sha256sum | cut -d' ' -f1; }
else
  hash_stdin() { shasum -a 256 | cut -d' ' -f1; }
fi

commit="$(git rev-parse --verify --quiet "${1:-HEAD}^{commit}")" || { echo "release-checksums: unknown commit '${1:-HEAD}'" >&2; exit 1; }

lines=()
for entry in "${FILES[@]}"; do
  name="${entry%% *}"
  path="${entry#* }"
  content_hash="$(git show "$commit:$path" | hash_stdin)"
  [[ "$content_hash" =~ ^[0-9a-f]{64}$ ]] || { echo "release-checksums: could not hash $path at $commit" >&2; exit 1; }
  lines+=("$content_hash  $name")
done
printf '%s\n' "${lines[@]}"
