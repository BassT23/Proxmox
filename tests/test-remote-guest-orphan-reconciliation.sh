#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

write_controller_status() {
  python3 - "$1" <<'PY'
import json
import sys

path = sys.argv[1]
packages = [
    {"name": f"old-package-{index}", "old_version": "1", "new_version": "2"}
    for index in range(50)
]
payload = {"schema_version": 1, "targets": [{
    "id": "983", "type": "vm", "node": "Proxmox-Test-2",
    "name": "ultimate-updater-vm-debian12", "transport": "qga",
    "reachable": True, "check_status": "error",
    "updates": {"available": 50}, "normal_updates": 0, "security_updates": 50,
    "packages": packages, "package_checked_at": "2026-12-12T19:27:46.792029Z",
    "package_data_invalidated": True,
    "package_data_invalidated_at": "2026-12-12T20:33:08.342053Z",
    "package_mutation_generation": 1, "package_mutation_in_progress": True,
    "package_mutation_operation_id": "uu-op-20261212T203308305774247-1826485-9720",
    "last_update": {"status": "success", "timestamp": "2026-09-23T11:58:28Z",
                    "exit_code": 0, "pending_before": 50},
}]}
with open(path, "w", encoding="utf-8") as target:
    json.dump(payload, target)
    target.write("\n")
PY
}

run_remote_worker() {
  local case_dir="$1" quiescent="$2"
  local finish_rc=0
  # Production package checks take long enough for the serialized check
  # timestamp to be strictly newer than the controller's microsecond snapshot.
  sleep 1.1
  mkdir -p "$case_dir/remote/guards"
  STATUS_MODEL_FILE="$case_dir/remote/status.json" \
  STATUS_MODEL_RECORD_FILE="$case_dir/remote/status.records" \
  STATUS_MODEL_GENERATION_FILE="$case_dir/remote/status.generations" \
  STATUS_MODEL_NODE=Proxmox-Test-2 \
  UU_PROXMOX_TASK_GUARD_DIR="$case_dir/remote/guards" \
  bash -c '
    set -euo pipefail
    source "$1/status-model.sh"
    STATUS_MODEL_INIT
    STATUS_MODEL_CAPTURE_TARGET_GENERATION 983
    STATUS_MODEL_RECORD 983 vm qga true "Debian GNU/Linux 12" apt 1 false \
      updates_available "" "" Proxmox-Test-2 vm983 0 1 "" now false "" "" "" \
      "[{\"name\":\"libde265-0\",\"old_version\":\"1.0\",\"new_version\":\"1.1\"}]"
  ' _ "$ROOT_DIR"
  STATUS_MODEL_FILE="$case_dir/remote/status.json" \
  STATUS_MODEL_RECORD_FILE="$case_dir/remote/status.records" \
  STATUS_MODEL_GENERATION_FILE="$case_dir/remote/status.generations" \
  STATUS_MODEL_DIAGNOSTICS_FILE="$case_dir/remote/diagnostics.log" \
  STATUS_MODEL_NODE=Proxmox-Test-2 \
  STATUS_MODEL_PARTIAL=true \
  UU_PROXMOX_TASK_GUARD_DIR="$case_dir/remote/guards" \
  UU_REMOTE_TARGET_CHECK_QUIESCENCE=true \
  UU_REMOTE_TARGET_CHECK_TARGET_ID=983 \
  UU_REMOTE_TARGET_CHECK_TARGET_KIND=vm \
  UU_REMOTE_TARGET_CHECK_TARGET_NODE=Proxmox-Test-2 \
  MOCK_REMOTE_QUIESCENT="$quiescent" \
  bash -c '
    set -euo pipefail
    source "$1/status-model.sh"
    STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT() { [[ "$MOCK_REMOTE_QUIESCENT" == true ]]; }
    STATUS_MODEL_FINISH
  ' _ "$ROOT_DIR" 2>"$case_dir/remote/finish.log" || finish_rc=$?
  return "$finish_rc"
}

run_controller_import() {
  local case_dir="$1" expected_node="${2:-Proxmox-Test-2}"
  local import_rc=0
  STATUS_MODEL_FILE="$case_dir/controller/status.json" \
  STATUS_MODEL_RECORD_FILE="$case_dir/controller/status.records" \
  STATUS_MODEL_GENERATION_FILE="$case_dir/controller/status.generations" \
  STATUS_MODEL_NODE=Proxmox-Test-1 \
  STATUS_MODEL_PARTIAL=true \
  UU_PROXMOX_TASK_GUARD_DIR="$case_dir/controller/guards" \
  bash -c '
    set -euo pipefail
    source "$1/status-model.sh"
    STATUS_MODEL_IMPORT_FILE "$2/remote/status.json" remote-target-check 983 vm "$3"
    STATUS_MODEL_FINISH
  ' _ "$ROOT_DIR" "$case_dir" "$expected_node" 2>"$case_dir/controller/finish.log" || import_rc=$?
  if [[ "$import_rc" -ne 0 ]]; then
    cat "$case_dir/controller/finish.log" >&2
    return "$import_rc"
  fi
}

assert_preserved() {
  python3 - "$1/controller/status.json" <<'PY'
import json
import sys
record = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert record["updates"]["available"] == 50, record
assert record["package_mutation_in_progress"] is True, record
assert record["package_data_invalidated"] is True, record
PY
}

# Reproduce an isolated remote status writer and a separate deferred finalizer
# crossing the process boundary, then import through the production status
# model with the controller snapshot captured before dispatch.
POSITIVE="$WORK_DIR/positive"
mkdir -p "$POSITIVE/controller/guards"
write_controller_status "$POSITIVE/controller/status.json"
STATUS_MODEL_FILE="$POSITIVE/controller/status.json" \
STATUS_MODEL_RECORD_FILE="$POSITIVE/controller/status.records" \
STATUS_MODEL_GENERATION_FILE="$POSITIVE/controller/status.generations" \
STATUS_MODEL_NODE=Proxmox-Test-1 \
bash -c 'source "$1/status-model.sh"; STATUS_MODEL_INIT' _ "$ROOT_DIR"
run_remote_worker "$POSITIVE" true
grep -Fq 'STATUS_MODEL_REMOTE_TARGET_QUIESCENCE executed=true target_record=true target=983 type=vm node=Proxmox-Test-2 result=proven fresh_package_count=1 reason=none' \
  "$POSITIVE/remote/diagnostics.log"
run_controller_import "$POSITIVE"
python3 - "$POSITIVE/controller/status.json" <<'PY'
import json
import sys
record = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert record["updates"]["available"] == 1, record
assert record["normal_updates"] == 0 and record["security_updates"] == 1, record
assert record["package_data_invalidated"] is False, record
assert record["package_mutation_in_progress"] is False, record
assert "package_mutation_operation_id" not in record, record
assert record["package_checked_at"] > "2026-12-12T20:33:08.342053Z", record
assert record["last_update"] == {
    "status": "success", "timestamp": "2026-09-23T11:58:28Z",
    "exit_code": 0, "pending_before": 50,
}, record
assert record["packages"] == [{
    "name": "libde265-0", "old_version": "1.0", "new_version": "1.1"
}], record
PY
grep -Fq 'controller_snapshot_unchanged=true snapshot_reason=none remote_quiescence=proven fresh_package_count=1 invalidation=cleared' \
  "$POSITIVE/controller/finish.log"

# Owner-node activity cannot produce a quiescence proof or clear the controller
# reservation, even when the package observation itself looks valid.
ACTIVE="$WORK_DIR/active"
mkdir -p "$ACTIVE/controller/guards"
write_controller_status "$ACTIVE/controller/status.json"
STATUS_MODEL_FILE="$ACTIVE/controller/status.json" \
STATUS_MODEL_RECORD_FILE="$ACTIVE/controller/status.records" \
STATUS_MODEL_GENERATION_FILE="$ACTIVE/controller/status.generations" \
STATUS_MODEL_NODE=Proxmox-Test-1 \
bash -c 'source "$1/status-model.sh"; STATUS_MODEL_INIT' _ "$ROOT_DIR"
run_remote_worker "$ACTIVE" false
if run_controller_import "$ACTIVE"; then
  echo 'active owner mutation was incorrectly reconciled' >&2
  exit 1
fi
assert_preserved "$ACTIVE"
grep -Fq 'result=unproven fresh_package_count=1 reason=owner_node_mutation_unproven' \
  "$ACTIVE/remote/diagnostics.log"

# Even with an otherwise clean owner node, an active persisted Proxmox task
# guard prevents the remote worker from attesting quiescence.
GUARDED="$WORK_DIR/guarded"
mkdir -p "$GUARDED/controller/guards" "$GUARDED/remote/guards"
write_controller_status "$GUARDED/controller/status.json"
STATUS_MODEL_FILE="$GUARDED/controller/status.json" \
STATUS_MODEL_RECORD_FILE="$GUARDED/controller/status.records" \
STATUS_MODEL_GENERATION_FILE="$GUARDED/controller/status.generations" \
STATUS_MODEL_NODE=Proxmox-Test-1 \
bash -c 'source "$1/status-model.sh"; STATUS_MODEL_INIT' _ "$ROOT_DIR"
python3 - "$GUARDED/remote/guards/target-983.json" <<'PY'
import json
import sys
guard = {
    "schema_version": 1,
    "target_id": "983",
    "target_type": "vm",
    "target_identity": "vm:983@Proxmox-Test-2",
    "owner_node": "Proxmox-Test-2",
    "operation_id": "uu-op-fixture-active-983",
    "task_type": "start",
    "verb": "start",
    "original_guest_state": "stopped",
    "started_at": "2026-12-13T10:00:00Z",
    "started_epoch": 1797156000,
    "state": "task-running",
    "upid": "UPID:Proxmox-Test-2:00000ABC:00000000:00000001:qmstart:983:root@pam:",
}
with open(sys.argv[1], "w", encoding="utf-8") as target:
    json.dump(guard, target)
PY
if run_remote_worker "$GUARDED" true; then
  echo 'active Proxmox task guard was incorrectly reconciled' >&2
  exit 1
fi
grep -Fq 'proxmox_task_unresolved:task-running' "$GUARDED/remote/finish.log"
python3 - "$GUARDED/remote/status.json" <<'PY'
import json
import sys
record = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert record.get("package_mutation_quiescent") is not True, record
assert record["check_status"] == "error", record
PY
run_controller_import "$GUARDED"
assert_preserved "$GUARDED"

# A reservation changed after the controller snapshot invalidates the handback.
CHANGED="$WORK_DIR/changed"
mkdir -p "$CHANGED/controller/guards"
write_controller_status "$CHANGED/controller/status.json"
STATUS_MODEL_FILE="$CHANGED/controller/status.json" \
STATUS_MODEL_RECORD_FILE="$CHANGED/controller/status.records" \
STATUS_MODEL_GENERATION_FILE="$CHANGED/controller/status.generations" \
STATUS_MODEL_NODE=Proxmox-Test-1 \
bash -c 'source "$1/status-model.sh"; STATUS_MODEL_INIT' _ "$ROOT_DIR"
run_remote_worker "$CHANGED" true
python3 - "$CHANGED/controller/status.json" <<'PY'
import json
import sys
path = sys.argv[1]
payload = json.load(open(path, encoding="utf-8"))
payload["targets"][0]["package_mutation_generation"] = 2
with open(path, "w", encoding="utf-8") as target:
    json.dump(payload, target)
    target.write("\n")
PY
if run_controller_import "$CHANGED"; then
  echo 'changed controller snapshot was incorrectly reconciled' >&2
  exit 1
fi
assert_preserved "$CHANGED"
grep -Fq 'snapshot_reason=snapshot_state_changed' "$CHANGED/controller/finish.log"

# The importer requires an exact single-target identity, not merely a record
# with the requested numeric ID.
if STATUS_MODEL_FILE="$POSITIVE/controller/status.json" \
  STATUS_MODEL_RECORD_FILE="$WORK_DIR/wrong.records" \
  STATUS_MODEL_GENERATION_FILE="$WORK_DIR/wrong.generations" \
  bash -c 'source "$1/status-model.sh"; STATUS_MODEL_INIT; STATUS_MODEL_IMPORT_FILE "$2/remote/status.json" remote-target-check 983 vm Proxmox-Test-1' \
  _ "$ROOT_DIR" "$POSITIVE" 2>/dev/null; then
  echo 'wrong target-node identity was accepted by remote status import' >&2
  exit 1
fi

echo 'remote guest orphan-reservation reconciliation: PASS'
