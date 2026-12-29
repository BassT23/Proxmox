#!/usr/bin/env bash
# Contract test for the adapted X1/X1pheR Issue #375 / PR #376 verifier.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
ENTRYPOINT="$ROOT_DIR/scripts/verify.sh"

[[ -f "$ENTRYPOINT" ]]
bash -n "$ENTRYPOINT"
grep -Fq 'set -euo pipefail' "$ENTRYPOINT"
grep -Fq 'PYTHONDONTWRITEBYTECODE=1' "$ENTRYPOINT"
grep -Fq 'python3 scripts/test-runner.py --group verify-python --group verify-shell' "$ENTRYPOINT"
grep -Fq 'Issue #375 / PR #376' "$ENTRYPOINT"
grep -Fq 'X1/X1pheR' "$ENTRYPOINT"

if grep -Eq 'shell_tests=\(|tests/test-\*\.py|tests/test-[^[:space:]]+\.sh' "$ENTRYPOINT"; then
  echo 'verify.sh contains a second test selection source outside the manifest runner' >&2
  exit 1
fi
grep -Fq 'validate_manifest_data' "$ROOT_DIR/scripts/test-runner.py"
grep -Fq 'execution_group' "$ROOT_DIR/tests/manifest.json"

# The verifier itself must not dispatch host, guest, package, or network tools.
# Child fixtures may define local command mocks; that is why the check targets
# the repository-owned entrypoint rather than scanning all test source text.
if grep -Eq '^[[:space:]]*[^#]*(systemctl|systemd-run|pvesh|qm|pct|apt-get|apt-cache|dnf|yum|pacman|apk|pkg|ssh|scp|curl|wget|nc|socat|reboot|shutdown)([[:space:]]|$)' "$ENTRYPOINT"; then
  echo 'source-only verifier contains a forbidden host, guest, package, or network command' >&2
  exit 1
fi

echo 'product-owned source verifier entrypoint contract: PASS'
