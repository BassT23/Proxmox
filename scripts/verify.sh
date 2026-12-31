#!/usr/bin/env bash
# Source-only verification adapted from X1/X1pheR's Issue #375 / PR #376.
# This entrypoint is intentionally specific to Ultimate Updater's test layout.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT_DIR"

export PYTHONDONTWRITEBYTECODE=1
export UU_SOURCE_VERIFY=1

python3 - web-ui/server.py <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
compile(path.read_bytes(), str(path), "exec")
PY

for source in install.sh update.sh status-model.sh job-runner.sh check-updates.sh; do
  [[ -f "$source" ]] || { printf 'Required shell entrypoint missing: %s\n' "$source" >&2; exit 1; }
  bash -n "$source"
done

runner_args=(--group verify-python --group verify-shell)
if [[ -n "${UU_VERIFY_JSON_REPORT:-}" ]]; then
  runner_args+=(--json-report "$UU_VERIFY_JSON_REPORT")
fi
python3 scripts/test-runner.py "${runner_args[@]}"
