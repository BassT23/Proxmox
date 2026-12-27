#!/bin/bash
set -euo pipefail

if ! command -v grep >/dev/null 2>&1; then
  echo "required safety-search tool 'grep' is unavailable" >&2
  exit 127
fi

ROOT_DIR=$(dirname -- "${BASH_SOURCE[0]}")/..
ROOT_DIR=$(cd -- "$ROOT_DIR" && pwd)

bash -n "$ROOT_DIR/install.sh" "$ROOT_DIR/update.sh" "$ROOT_DIR/tag-filter.sh"

for file in install.sh update.sh tag-filter.sh; do
  grep -Fq -- '--retry 0' "$ROOT_DIR/$file"
  grep -Fq -- '429' "$ROOT_DIR/$file" || [[ "$file" == install.sh || "$file" == update.sh ]]
done

unsafe_download_pattern='bash <\(curl|source <\(curl|curl.*[|][[:space:]]*(bash|sh)|wget.*[|][[:space:]]*(bash|sh)'
if grep -En -- "$unsafe_download_pattern" \
  "$ROOT_DIR/install.sh" "$ROOT_DIR/update.sh" "$ROOT_DIR/tag-filter.sh"; then
  echo 'unsafe executable download pipeline found' >&2
  exit 1
else
  search_rc=$?
  if [[ "$search_rc" -ne 1 ]]; then
    printf 'safety scan failed: grep exited with status %s\n' "$search_rc" >&2
    exit "$search_rc"
  fi
fi

grep -Fq 'Retry-After' "$ROOT_DIR/install.sh"
grep -Fq 'Retry-After' "$ROOT_DIR/update.sh"
grep -Fq 'Retry-After' "$ROOT_DIR/tag-filter.sh"
grep -Fq 'bash -n' "$ROOT_DIR/install.sh"
grep -Fq 'bash -n' "$ROOT_DIR/update.sh"
grep -Fq 'tar -tzf' "$ROOT_DIR/install.sh"

echo 'HTTP download safety tests: PASS'
