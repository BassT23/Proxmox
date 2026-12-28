#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

export LOCAL_FILES="$ROOT_DIR"
export UU_JOB_STATE_DIR="$WORK_DIR/jobs"
export UU_PROXMOX_TASK_GUARD_DIR="$WORK_DIR/jobs/proxmox-task-guards"
export UU_CLUSTER_LOCAL_NODE=nodeA
export STATUS_MODEL_FILE="$WORK_DIR/controller/status.json"
export STATUS_MODEL_RECORD_FILE="$WORK_DIR/controller/status.records"
export STATUS_MODEL_GENERATION_FILE="$WORK_DIR/controller/status.generations"
mkdir -p "$WORK_DIR/controller" "$UU_JOB_STATE_DIR/remote" "$UU_PROXMOX_TASK_GUARD_DIR"

pvesh() {
  [[ "${1:-}" == get ]] || return 2
  case "${2:-}" in
    */config) printf '{}\n' ;;
    */tasks) printf '[]\n' ;;
    *) return 2 ;;
  esac
}
export -f pvesh

source "$ROOT_DIR/cluster-target.sh"
source "$ROOT_DIR/status-model.sh"

set_inventory() {
  local target_id="$1" kind="$2" owner="$3" resource_type
  [[ "$kind" == vm ]] && resource_type=qemu || resource_type=lxc
  UU_CLUSTER_RESOURCES_JSON=$(printf '[{"type":"%s","vmid":%s,"node":"%s","name":"fixture-%s"}]' \
    "$resource_type" "$target_id" "$owner" "$target_id")
  export UU_CLUSTER_RESOURCES_JSON
}

seed_controller() {
  local target_id="$1" kind="$2" owner="$3" old_operation="$4"
  python3 - "$STATUS_MODEL_FILE" "$target_id" "$kind" "$owner" "$old_operation" <<'PY'
import json
import sys

path, target_id, kind, owner, operation_id = sys.argv[1:]
record = {
    "id": target_id, "type": kind, "node": owner, "name": f"fixture-{target_id}",
    "transport": "qga", "reachable": True, "check_status": "ok",
    "updates": {"available": 8}, "normal_updates": 7, "security_updates": 1,
    "packages": [{"name": "old-fix", "old_version": "1", "new_version": "2"}],
    "package_checked_at": "2026-12-01T10:00:00Z", "package_mutation_generation": 7,
    "package_mutation_in_progress": False, "package_data_invalidated": False,
    "last_update": {"status": "success", "timestamp": "2026-12-01T10:01:00Z", "exit_code": 0},
    "update_history": [{"status": "success", "timestamp": "2026-11-30T10:00:00Z"}],
    "target_selection": True, "ssh_user": "fixture-user",
}
if operation_id:
    record["package_mutation_operation_id"] = operation_id
with open(path, "w", encoding="utf-8") as output:
    json.dump({"schema_version": 1, "targets": [record]}, output)
    output.write("\n")
PY
}

reconcile_owner_and_capture() {
  local target_id="$1" kind="$2" owner="$3"
  set_inventory "$target_id" "$kind" "$owner"
  STATUS_MODEL_INIT
  python3 - "$STATUS_MODEL_FILE" "$target_id" "$owner" <<'PY'
import json
import sys
record = next(item for item in json.load(open(sys.argv[1], encoding="utf-8"))["targets"]
              if item["id"] == sys.argv[2])
assert record["node"] == sys.argv[3], record
assert record["package_data_invalidated"] is True, record
assert record["package_data_invalidation_reason"] == "guest_owner_changed", record
assert record["package_mutation_in_progress"] is False, record
assert record["owner_generation"] > 0, record
PY
}

write_remote_check_result() {
  local case_dir="$1" target_id="$2" kind="$3" owner="$4"
  local remote_status="$case_dir/remote/status.json"
  mkdir -p "$case_dir/remote/guards"
  STATUS_MODEL_FILE="$remote_status" \
  STATUS_MODEL_RECORD_FILE="$case_dir/remote/status.records" \
  STATUS_MODEL_GENERATION_FILE="$case_dir/remote/status.generations" \
  STATUS_MODEL_NODE="$owner" \
  STATUS_MODEL_PARTIAL=true \
  UU_PROXMOX_TASK_GUARD_DIR="$case_dir/remote/guards" \
  UU_REMOTE_TARGET_CHECK_QUIESCENCE=true \
  UU_REMOTE_TARGET_CHECK_TARGET_ID="$target_id" \
  UU_REMOTE_TARGET_CHECK_TARGET_KIND="$kind" \
  UU_REMOTE_TARGET_CHECK_TARGET_NODE="$owner" \
  bash -c '
    set -euo pipefail
    source "$1/cluster-target.sh"
    source "$1/status-model.sh"
    STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT() { return 0; }
    STATUS_MODEL_INIT
    STATUS_MODEL_CAPTURE_TARGET_GENERATION "$2"
    STATUS_MODEL_RECORD "$2" "$3" qga true Debian apt 3 false updates_available "" "" \
      "$4" "fixture-$2" 0 3 "" now false "$STATUS_MODEL_CHECK_GENERATION" false "" \
      "[{\"name\":\"security-a\",\"old_version\":\"1\",\"new_version\":\"2\"},\
        {\"name\":\"security-b\",\"old_version\":\"1\",\"new_version\":\"2\"},\
        {\"name\":\"security-c\",\"old_version\":\"1\",\"new_version\":\"2\"}]"
    STATUS_MODEL_FINISH
  ' _ "$ROOT_DIR" "$target_id" "$kind" "$owner" 2>"$case_dir/remote/finish.log"
}

import_remote_check_result() {
  local case_dir="$1" target_id="$2" kind="$3" owner="$4"
  STATUS_MODEL_IMPORT_FILE "$case_dir/remote/status.json" remote-target-check \
    "$target_id" "$kind" "$owner"
  STATUS_MODEL_PARTIAL=true STATUS_MODEL_FINISH 2>"$case_dir/controller/finish.log"
}

run_local_check_after_owner_change() {
  local case_dir="$1" target_id="$2" kind="$3" owner="$4"
  STATUS_MODEL_CAPTURE_TARGET_GENERATION "$target_id"
  STATUS_MODEL_RECORD "$target_id" "$kind" qga true Debian apt 3 false updates_available "" "" \
    "$owner" "fixture-$target_id" 0 3 "" now false "$STATUS_MODEL_CHECK_GENERATION" false "" \
    '[{"name":"security-a","old_version":"1","new_version":"2"},'\
'{"name":"security-b","old_version":"1","new_version":"2"},'\
'{"name":"security-c","old_version":"1","new_version":"2"}]'
  STATUS_MODEL_PARTIAL=true STATUS_MODEL_FINISH 2>"$case_dir/controller/finish.log"
}

assert_fresh_result() {
  local target_id="$1" owner="$2" generation="$3" invalidated_at="$4"
  python3 - "$STATUS_MODEL_FILE" "$target_id" "$owner" "$generation" "$invalidated_at" <<'PY'
import json
import sys
record = next(item for item in json.load(open(sys.argv[1], encoding="utf-8"))["targets"]
              if item["id"] == sys.argv[2])
assert record["node"] == sys.argv[3], record
assert record["owner_generation"] == int(sys.argv[4]), record
assert record["package_mutation_generation"] == 8, record
assert record["updates"] == {"available": 3}, record
assert record["normal_updates"] == 0 and record["security_updates"] == 3, record
assert record["packages"] and len(record["packages"]) == 3, record
assert record["package_checked_at"] > sys.argv[5], record
assert record["package_data_invalidated"] is False, record
assert record["package_mutation_in_progress"] is False, record
assert "package_mutation_operation_id" not in record, record
assert "package_data_invalidation_reason" not in record, record
assert record["last_update"]["status"] == "success", record
assert record["update_history"][0]["status"] == "success", record
assert record["target_selection"] is True and record["ssh_user"] == "fixture-user", record
PY
}

run_positive_case() {
  local target_id="$1" kind="$2" old_owner="$3" new_owner="$4" operation_id="$5"
  local case_dir="$WORK_DIR/positive-$target_id"
  mkdir -p "$case_dir/controller"
  STATUS_MODEL_FILE="$case_dir/controller/status.json"
  STATUS_MODEL_RECORD_FILE="$case_dir/controller/status.records"
  STATUS_MODEL_GENERATION_FILE="$case_dir/controller/status.generations"
  export STATUS_MODEL_FILE STATUS_MODEL_RECORD_FILE STATUS_MODEL_GENERATION_FILE
  seed_controller "$target_id" "$kind" "$old_owner" "$operation_id"
  reconcile_owner_and_capture "$target_id" "$kind" "$new_owner"
  invalidated_at=$(python3 - "$STATUS_MODEL_FILE" "$target_id" <<'PY'
import json, sys
record = next(item for item in json.load(open(sys.argv[1], encoding="utf-8"))["targets"]
              if item["id"] == sys.argv[2])
print(record["package_data_invalidated_at"])
PY
  )
  write_remote_check_result "$case_dir" "$target_id" "$kind" "$new_owner"
  import_remote_check_result "$case_dir" "$target_id" "$kind" "$new_owner"
  grep -Fq 'controller_snapshot_unchanged=true snapshot_reason=none remote_quiescence=proven fresh_package_count=3 invalidation=cleared' \
    "$case_dir/controller/finish.log" || { cat "$case_dir/controller/finish.log" >&2; return 1; }
  assert_fresh_result "$target_id" "$new_owner" 1 "$invalidated_at"
}

# Real status-model path: owner reconciliation -> post-migration snapshot ->
# remote worker record/finalization -> canonical remote import -> controller
# finalization. A recent migration invalidation is accepted inside the normal
# reservation grace window, with and without a historical operation ID.
run_positive_case 910 lxc nodeA nodeB uu-op-20261201T100000000000000-910-7
case_dir="$WORK_DIR/positive-911"
mkdir -p "$case_dir/controller"
STATUS_MODEL_FILE="$case_dir/controller/status.json"
STATUS_MODEL_RECORD_FILE="$case_dir/controller/status.records"
STATUS_MODEL_GENERATION_FILE="$case_dir/controller/status.generations"
export STATUS_MODEL_FILE STATUS_MODEL_RECORD_FILE STATUS_MODEL_GENERATION_FILE
seed_controller 911 vm nodeB ""
reconcile_owner_and_capture 911 vm nodeA
invalidated_at=$(python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]["package_data_invalidated_at"])
PY
)
run_local_check_after_owner_change "$case_dir" 911 vm nodeA
grep -Fq 'controller_snapshot_unchanged=true snapshot_reason=none' "$case_dir/controller/finish.log"
assert_fresh_result 911 nodeA 1 "$invalidated_at"
run_positive_case 912 lxc nodeB nodeC uu-op-20261201T100000000000000-912-7

# A -> B -> A remains monotonic; the returned owner also gets an immediate
# fresh remote check without losing the package-mutation generation.
case_dir="$WORK_DIR/roundtrip"
mkdir -p "$case_dir/controller"
STATUS_MODEL_FILE="$case_dir/controller/status.json"
STATUS_MODEL_RECORD_FILE="$case_dir/controller/status.records"
STATUS_MODEL_GENERATION_FILE="$case_dir/controller/status.generations"
export STATUS_MODEL_FILE STATUS_MODEL_RECORD_FILE STATUS_MODEL_GENERATION_FILE
seed_controller 913 vm nodeA uu-op-20261201T100000000000000-913-7
reconcile_owner_and_capture 913 vm nodeB
invalidated_at=$(python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]["package_data_invalidated_at"])
PY
)
write_remote_check_result "$case_dir" 913 vm nodeB
import_remote_check_result "$case_dir" 913 vm nodeB
assert_fresh_result 913 nodeB 1 "$invalidated_at"
reconcile_owner_and_capture 913 vm nodeA
invalidated_at=$(python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]["package_data_invalidated_at"])
PY
)
run_local_check_after_owner_change "$case_dir" 913 vm nodeA
grep -Fq 'snapshot_reason=none' "$case_dir/controller/finish.log"
python3 - "$STATUS_MODEL_FILE" "$invalidated_at" <<'PY'
import json
import sys
record = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert record["node"] == "nodeA" and record["owner_generation"] == 2, record
assert record["package_checked_at"] > sys.argv[2], record
assert record["package_mutation_generation"] == 9, record
assert record["package_data_invalidated"] is False and record["updates"]["available"] == 3, record
assert record["last_update"]["status"] == "success", record
PY

# A reservation created after owner reconciliation changes the controller
# snapshot and remains blocking, even though a valid remote check exists.
case_dir="$WORK_DIR/competing-mutation"
mkdir -p "$case_dir/controller"
STATUS_MODEL_FILE="$case_dir/controller/status.json"
STATUS_MODEL_RECORD_FILE="$case_dir/controller/status.records"
STATUS_MODEL_GENERATION_FILE="$case_dir/controller/status.generations"
export STATUS_MODEL_FILE STATUS_MODEL_RECORD_FILE STATUS_MODEL_GENERATION_FILE
seed_controller 914 lxc nodeA uu-op-20261201T100000000000000-914-7
reconcile_owner_and_capture 914 lxc nodeB
write_remote_check_result "$case_dir" 914 lxc nodeB
STATUS_MODEL_INVALIDATE_PACKAGE_DATA 914 lxc nodeB uu-op-20261226T120000000000000-914-8
if import_remote_check_result "$case_dir" 914 lxc nodeB; then
  echo 'remote check cleared a competing package mutation' >&2
  exit 1
fi
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json
import sys
record = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert record["package_data_invalidated"] is True, record
assert record["package_mutation_in_progress"] is True, record
assert record["package_data_invalidation_reason"] == "package_mutation", record
assert record["package_mutation_operation_id"].startswith("uu-op-20261226T120000"), record
PY
grep -Fq 'snapshot_reason=snapshot_state_changed' "$case_dir/controller/finish.log"

# The grace period remains in force for a recent non-migration invalidation
# and for legacy invalidations without an explicit semantic reason.
for reason in package_mutation legacy; do
  case_dir="$WORK_DIR/grace-$reason"
  mkdir -p "$case_dir/controller"
  STATUS_MODEL_FILE="$case_dir/controller/status.json"
  STATUS_MODEL_RECORD_FILE="$case_dir/controller/status.records"
  STATUS_MODEL_GENERATION_FILE="$case_dir/controller/status.generations"
  export STATUS_MODEL_FILE STATUS_MODEL_RECORD_FILE STATUS_MODEL_GENERATION_FILE
  seed_controller 915 vm nodeB uu-op-20261201T100000000000000-915-7
  python3 - "$STATUS_MODEL_FILE" "$reason" <<'PY'
import json
import sys
from datetime import datetime, timezone
path, reason = sys.argv[1:]
payload = json.load(open(path, encoding="utf-8"))
record = payload["targets"][0]
record["package_data_invalidated"] = True
record["package_data_invalidated_at"] = datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")
if reason == "package_mutation":
    record["package_data_invalidation_reason"] = reason
with open(path, "w", encoding="utf-8") as output:
    json.dump(payload, output)
PY
  set_inventory 915 vm nodeB
  STATUS_MODEL_INIT
  write_remote_check_result "$case_dir" 915 vm nodeB
  if import_remote_check_result "$case_dir" 915 vm nodeB; then
    echo "recent $reason invalidation bypassed reservation grace" >&2
    exit 1
  fi
  grep -Fq 'snapshot_reason=reservation_grace_active' "$case_dir/controller/finish.log"
  python3 - "$STATUS_MODEL_FILE" <<'PY'
import json
import sys
record = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert record["package_data_invalidated"] is True, record
assert record["updates"]["available"] == 8, record
PY
done

# A normal remote check with no pending invalidation must not be diagnosed as
# an invalid reservation. The worker has no host record in this target-only
# scope, so host-level operation-ID/quiescence reporting is not applicable.
case_dir="$WORK_DIR/no-pending-invalidation"
mkdir -p "$case_dir/controller"
STATUS_MODEL_FILE="$case_dir/controller/status.json"
STATUS_MODEL_RECORD_FILE="$case_dir/controller/status.records"
STATUS_MODEL_GENERATION_FILE="$case_dir/controller/status.generations"
export STATUS_MODEL_FILE STATUS_MODEL_RECORD_FILE STATUS_MODEL_GENERATION_FILE
seed_controller 916 vm nodeB ""
set_inventory 916 vm nodeB
write_remote_check_result "$case_dir" 916 vm nodeB
grep -Fq 'operation_id=not_applicable reason=not_applicable_no_host_record' \
  "$case_dir/remote/finish.log" || { cat "$case_dir/remote/finish.log" >&2; exit 1; }
if grep -Fq 'operation_id=none reason=no_host_record' "$case_dir/remote/finish.log"; then
  echo 'target-only remote check reported an irrelevant missing host reservation' >&2
  exit 1
fi
import_remote_check_result "$case_dir" 916 vm nodeB
grep -Fq 'controller_snapshot_unchanged=not_required snapshot_reason=not_required' \
  "$case_dir/controller/finish.log" || { cat "$case_dir/controller/finish.log" >&2; exit 1; }
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json
import sys
record = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert record["check_status"] == "updates_available", record
assert record["updates"] == {"available": 3}, record
assert record["package_data_invalidated"] is False, record
assert record["package_mutation_in_progress"] is False, record
assert record["last_update"]["status"] == "success", record
PY

echo 'post-migration package status reconciliation: PASS'
