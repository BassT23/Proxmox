#!/usr/bin/env bash
# Contract test for the adapted X1/X1pheR Issue #375 / PR #376 verifier.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
ENTRYPOINT="$ROOT_DIR/scripts/verify.sh"

[[ -f "$ENTRYPOINT" ]]
bash -n "$ENTRYPOINT"
grep -Fq 'set -euo pipefail' "$ENTRYPOINT"
grep -Fq 'PYTHONDONTWRITEBYTECODE=1' "$ENTRYPOINT"
grep -Fq 'runner_args=(--group verify-python --group verify-shell)' "$ENTRYPOINT"
grep -Fq 'runner_args+=(--json-report "$UU_VERIFY_JSON_REPORT")' "$ENTRYPOINT"
grep -Fq 'python3 scripts/test-runner.py "${runner_args[@]}"' "$ENTRYPOINT"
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

# Exercise report-path propagation and runner exit-code preservation through
# the real verify.sh entrypoint while replacing only its Python process.
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin"
cat > "$WORK_DIR/bin/python3" <<'PYTHON_SHIM'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == - ]]; then
  cat >/dev/null
  exit 0
fi
printf '%s\n' "$@" > "$VERIFY_INVOCATION_LOG"
exit "${FAKE_RUNNER_RC:-0}"
PYTHON_SHIM
chmod 755 "$WORK_DIR/bin/python3"

export VERIFY_INVOCATION_LOG="$WORK_DIR/invocation.log"
PATH="$WORK_DIR/bin:$PATH" UU_VERIFY_JSON_REPORT="$WORK_DIR/results.json" \
  bash "$ENTRYPOINT"
grep -Fxq 'scripts/test-runner.py' "$VERIFY_INVOCATION_LOG"
grep -Fxq -- '--group' "$VERIFY_INVOCATION_LOG"
grep -Fxq 'verify-python' "$VERIFY_INVOCATION_LOG"
grep -Fxq 'verify-shell' "$VERIFY_INVOCATION_LOG"
grep -Fxq -- '--json-report' "$VERIFY_INVOCATION_LOG"
grep -Fxq "$WORK_DIR/results.json" "$VERIFY_INVOCATION_LOG"

: > "$VERIFY_INVOCATION_LOG"
set +e
PATH="$WORK_DIR/bin:$PATH" UU_VERIFY_JSON_REPORT="$WORK_DIR/results.json" \
  FAKE_RUNNER_RC=23 bash "$ENTRYPOINT"
verify_rc=$?
set -e
[[ "$verify_rc" -eq 23 ]]

echo 'product-owned source verifier and JSON-report option: PASS'
