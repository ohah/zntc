#!/usr/bin/env bash
set -euo pipefail

# The Codeberg Git endpoint can reject Zig's capability negotiation. Prefer
# the manifest (and warm cache), then retry those revisions over archive HTTP.
if zig build --fetch=all; then
  exit 0
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fetch_archive() {
  local repo=$1 revision=$2 expected=$3 actual
  mkdir "$work/$repo"
  curl --fail --show-error --silent --location --retry 3 --retry-all-errors \
    --connect-timeout 15 --max-time 90 --output "$work/$repo.tar.gz" \
    "https://codeberg.org/ziglang/$repo/archive/$revision.tar.gz"
  # Zig 0.17.1 can retain the outer archive directory in the shared cache.
  # Give it a source directory and require the exact Zig package identity.
  tar -xzf "$work/$repo.tar.gz" --strip-components=1 -C "$work/$repo"
  actual=$(zig fetch "$work/$repo")
  if [[ ${actual%$'\r'} != "$expected" ]]; then
    echo "Unexpected Zig package hash for $repo" >&2
    return 1
  fi
}

fetch_archive translate-c cfac21f3199b2b02ce3fd7db652aa456421fe4ab \
  translate_c-2.0.2-Q_BUWvBNBwDnyehSiuAJmdFcMYHYGA-Jc3KiYdrV2Dqx
fetch_archive arocc 630d99ed60fe61ccabe721f1af60881f8b2adde3 \
  aro-0.0.0-JSD1QvCRNwC2O1Jkop9TO6sXb1U1vhrH8FnYK1VdEMKn
zig build --fetch=all
