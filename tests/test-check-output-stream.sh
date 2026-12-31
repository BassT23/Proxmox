#!/usr/bin/env bash
# shellcheck disable=SC2016 # Assertions intentionally match literal shell fragments.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CHECK_SCRIPT="$ROOT_DIR/check-updates.sh"

# APT checks refresh package lists before consuming structured metadata and do
# not parse localized package-manager simulation output.
grep -Fq 'REFRESH_APT_PACKAGE_LISTS' "$CHECK_SCRIPT"
grep -Fq 'env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 update -y' \
  "$ROOT_DIR/target-runtime.sh"
if grep -Fq 'apt-get -s' "$CHECK_SCRIPT"; then
  exit 1
fi
grep -Fq 'READ_APT_UPDATE_COUNTS' "$CHECK_SCRIPT"
grep -Fq 'UU_APK_INDEX_ALREADY_REFRESHED:-false' "$CHECK_SCRIPT"
grep -Fq 'RUN_PCT_COMMAND "$CONTAINER" ash -c "apk update"' "$CHECK_SCRIPT"

echo 'check output streaming tests: PASS'
