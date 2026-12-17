#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

write_record() {
  local path="$1" error_code="$2"
  python3 - "$path" "$error_code" <<'PY'
import json, sys
path, code = sys.argv[1:]
record = {
    "id": "110", "type": "lxc", "node": "node1", "transport": "pct",
    "reachable": True, "check_status": "error",
    "error": {"code": code, "message": "previous diagnostic"},
    "updates": {"available": 4}, "normal_updates": 3, "security_updates": 1,
    "package_checked_at": "2026-12-10T12:00:00Z",
    "package_data_invalidated": False, "package_mutation_in_progress": False,
    "package_mutation_generation": 7,
    "last_update": {"status": "failed", "timestamp": "2026-12-10T11:00:00Z", "exit_code": 41,
                     "error": {"code": "LIFECYCLE_UNSAFE_STATE", "message": "old lifecycle failure"}},
}
with open(path, "w", encoding="utf-8") as output:
    json.dump({"schema_version": 1, "targets": [record]}, output, indent=2)
PY
}

apply_success() {
  local path="$1"
  LOCAL_FILES="$WORK_DIR" STATUS_MODEL_FILE="$path" UU_UPDATE_RUN_ID=ultimate-updater-update-recovery-fixture \
    bash -c 'source "$1/status-model.sh"; STATUS_MODEL_UPDATE_RESULT 110 success 0 "" "" "" 4' _ "$ROOT_DIR"
}

apply_lifecycle_failure() {
  local path="$1" code="$2"
  LOCAL_FILES="$WORK_DIR" STATUS_MODEL_FILE="$path" UU_UPDATE_RUN_ID=ultimate-updater-update-lifecycle-fixture \
    bash -c 'source "$1/status-model.sh"; STATUS_MODEL_UPDATE_RESULT 110 failed 1 "" "" "" "" "$2" "fixture diagnostic"' \
      _ "$ROOT_DIR" "$code"
}

for lifecycle_code in LIFECYCLE_UNSAFE_STATE LIFECYCLE_STATE_UNVERIFIED \
  LIFECYCLE_TRANSPORT_UNAVAILABLE LIFECYCLE_TASK_GUARD_BLOCKED; do
  lifecycle_file="$WORK_DIR/$lifecycle_code.json"
  write_record "$lifecycle_file" "$lifecycle_code"
  apply_lifecycle_failure "$lifecycle_file" "$lifecycle_code"
  python3 - "$lifecycle_file" "$lifecycle_code" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    target = json.load(source)["targets"][0]
assert target["last_update"]["error"]["code"] == sys.argv[2]
assert target["last_update"]["lifecycle_error"]["code"] == sys.argv[2]
assert target["error"]["code"] == sys.argv[2]
assert target["check_status"] == "error"
PY
  apply_success "$lifecycle_file"
  python3 - "$lifecycle_file" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    target = json.load(source)["targets"][0]
assert target["error"] is None
assert target["check_status"] == "not_checked"
assert target["last_update"]["status"] == "success"
PY
done

write_record "$WORK_DIR/lifecycle.json" LIFECYCLE_UNSAFE_STATE
apply_success "$WORK_DIR/lifecycle.json"
python3 - "$WORK_DIR/lifecycle.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    target = json.load(source)["targets"][0]
assert target["last_update"]["status"] == "success"
assert target["last_update"]["pending_before"] == 4
assert target["error"] is None
assert target["check_status"] == "not_checked"
assert target["package_checked_at"] == "2026-12-10T12:00:00Z"
assert target["package_mutation_generation"] == 7
assert target["package_mutation_in_progress"] is False
assert target["package_data_invalidated"] is False
PY

# A successful update supersedes only the stale lifecycle observation. It
# must not erase unrelated current errors or turn an update failure into a
# recovery signal.
write_record "$WORK_DIR/other-error.json" APT_CHECK_FAILED
apply_success "$WORK_DIR/other-error.json"
python3 - "$WORK_DIR/other-error.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    target = json.load(source)["targets"][0]
assert target["error"]["code"] == "APT_CHECK_FAILED"
assert target["check_status"] == "error"
PY

printf '%s\n' 'status-model lifecycle error recovery: PASS'
