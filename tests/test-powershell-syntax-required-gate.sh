#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

set +e
UU_REQUIRE_PWSH=true UU_PWSH_BIN=uu-h7-pwsh-intentionally-missing \
  bash "$ROOT_DIR/tests/test-powershell-syntax-safety.sh" \
  >"$WORK_DIR/missing-pwsh.out" 2>&1
rc=$?
set -e

[[ "$rc" -ne 0 ]] || {
  echo 'required PowerShell mode accepted a missing interpreter' >&2
  exit 1
}
grep -Fq 'PowerShell is required for this test but was not found: uu-h7-pwsh-intentionally-missing' \
  "$WORK_DIR/missing-pwsh.out"

echo 'PowerShell CI-required mode rejects a missing interpreter: PASS'
