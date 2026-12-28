#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "$0")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

LOCAL_FILES="$ROOT_DIR"
STATUS_MODEL_FILE="$WORK_DIR/status.json"
STATUS_MODEL_RECORD_FILE="$WORK_DIR/status.records"
STATUS_MODEL_GENERATION_FILE="$WORK_DIR/status.generations"
UU_JOB_STATE_DIR="$WORK_DIR/jobs"
UU_PROXMOX_TASK_GUARD_DIR="$WORK_DIR/jobs/proxmox-task-guards"
mkdir -p "$UU_JOB_STATE_DIR/remote" "$UU_PROXMOX_TASK_GUARD_DIR"
export LOCAL_FILES STATUS_MODEL_FILE STATUS_MODEL_RECORD_FILE STATUS_MODEL_GENERATION_FILE
export UU_JOB_STATE_DIR UU_PROXMOX_TASK_GUARD_DIR UU_CLUSTER_LOCAL_NODE=nodeA

cluster_resources() {
  printf '[{"type":"qemu","vmid":110,"node":"%s","name":"fixture-vm"}]\n' "$OWNER_NODE"
}
UU_CLUSTER_RESOURCES_JSON='[{"type":"qemu","vmid":110,"node":"nodeB","name":"fixture-vm"}]'

PVE_TASKS='[]'
PVE_CONFIG='{}'
PVE_QUERY_LOG="$WORK_DIR/pvesh-queries"
pvesh() {
  [[ "$1" == get ]] || return 2
  printf '%s\n' "$2" >> "$PVE_QUERY_LOG"
  case "$2" in
    */config) printf '%s\n' "$PVE_CONFIG" ;;
    */tasks) printf '%s\n' "$PVE_TASKS" ;;
    *) return 2 ;;
  esac
}
export -f pvesh

# The function reads this variable in the current shell; export is used for
# subprocesses created by the production helper as well.
OWNER_NODE=nodeB
export OWNER_NODE
source "$ROOT_DIR/cluster-target.sh"
source "$ROOT_DIR/status-model.sh"

seed_status() {
  local owner="$1" active="${2:-false}" type="${3:-vm}"
  python3 - "$STATUS_MODEL_FILE" "$owner" "$active" "$type" <<'PY'
import json, sys
path, owner, active, target_type = sys.argv[1:]
payload = {"schema_version": 1, "targets": [{
    "id": "110", "type": target_type, "node": owner, "name": "fixture-vm",
    "transport": "ssh", "ssh_user": "guest", "target_selection": True,
    "reachable": True, "check_status": "ok", "updates": {"available": 9},
    "normal_updates": 8, "security_updates": 1,
    "packages": [{"name": "old", "old_version": "1", "new_version": "2"}],
    "package_checked_at": "2026-12-01T10:00:00Z",
    "package_mutation_generation": 7,
    "package_mutation_in_progress": active == "true",
    "package_data_invalidated": False,
    "last_update": {"status": "success", "timestamp": "2026-12-01T10:01:00Z", "exit_code": 0},
    "update_history": [{"status": "success", "timestamp": "2026-11-30T10:00:00Z"}],
}]}
with open(path, "w", encoding="utf-8") as output:
    json.dump(payload, output)
    output.write("\n")
PY
}

assert_record() {
  python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    target = json.load(source)["targets"][0]
assert target["node"] == "nodeB", target
assert target["owner_generation"] == 1, target
assert target["package_mutation_generation"] == 8, target
assert target["package_data_invalidated"] is True, target
assert target["updates"] == {"available": None}, target
assert target["normal_updates"] is None and target["security_updates"] is None, target
assert target["packages"] is None and "package_checked_at" not in target, target
assert target["last_update"]["status"] == "success", target
assert target["update_history"][0]["status"] == "success", target
assert target["ssh_user"] == "guest" and target["target_selection"] is True, target
PY
}

# Original #431 failure: an authoritative unique owner change is reconciled
# before the check generation snapshot, while history and guest settings stay.
seed_status nodeA
: > "$PVE_QUERY_LOG"
STATUS_MODEL_INIT
assert_record
if grep -Fq '/nodes/nodeA/' "$PVE_QUERY_LOG"; then
  printf 'owner reconciliation unexpectedly queried the unavailable former owner\n' >&2
  exit 1
fi

# Owner epoch is independent and monotonic; returning to the former owner does
# not make the first owner's old snapshot current again (A -> B -> A).
OWNER_NODE=nodeA
UU_CLUSTER_RESOURCES_JSON='[{"type":"qemu","vmid":110,"node":"nodeA","name":"fixture-vm"}]'
STATUS_MODEL_RECONCILE_GUEST_OWNER 110 vm nodeA
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
item = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert item["node"] == "nodeA" and item["owner_generation"] == 2, item
assert item["package_mutation_generation"] == 9, item
PY

# A normal current-owner target is a no-op; owner generation does not change.
STATUS_MODEL_RECONCILE_GUEST_OWNER 110 vm nodeA
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
item = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert item["owner_generation"] == 2, item
PY

# The same-owner path must still reject an in-flight Proxmox operation. This
# protects package mutations which do not themselves submit a PVE task.
PVE_TASKS='[{"upid":"UPID:nodeA:1:2:3:qmstart:110:root@pam:","vmid":110}]'
if STATUS_MODEL_RECONCILE_GUEST_OWNER 110 vm nodeA; then
  echo 'same-owner reconciliation accepted an active Proxmox task' >&2
  exit 1
fi
[[ "$STATUS_MODEL_LAST_OWNER_RECONCILIATION" == active_owner_task ]]
PVE_TASKS='[]'
PVE_CONFIG='{"lock":"migrate"}'
if STATUS_MODEL_RECONCILE_GUEST_OWNER 110 vm nodeA; then
  echo 'same-owner reconciliation accepted a lifecycle config lock' >&2
  exit 1
fi
[[ "$STATUS_MODEL_LAST_OWNER_RECONCILIATION" == owner_lifecycle_lock_present ]]
PVE_CONFIG='{}'
STATUS_MODEL_RECONCILE_GUEST_OWNER 110 vm nodeA

# A normal check on the reconciled owner can replace the deliberately
# invalidated package observation; the owner switch itself is not a last_update.
OWNER_NODE=nodeB
UU_CLUSTER_RESOURCES_JSON='[{"type":"qemu","vmid":110,"node":"nodeB","name":"fixture-vm"}]'
STATUS_MODEL_INIT
STATUS_MODEL_CAPTURE_TARGET_GENERATION 110
STATUS_MODEL_RECORD 110 vm qga true Debian apt 1 false updates_available "" "" nodeB fixture-vm \
  0 1 "" now false "$STATUS_MODEL_CHECK_GENERATION" false "" \
  '[{"name":"new","old_version":"1","new_version":"2"}]'
STATUS_MODEL_FINISH
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
item = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert item["owner_generation"] == 3, item
assert item["package_data_invalidated"] is False, item
assert item["updates"] == {"available": 1}, item
assert item["package_checked_at"], item
assert item["last_update"]["status"] == "success", item
PY

# A status artifact captured on owner B is rejected after B -> A -> B. The
# node name matches again, but the monotonic owner epoch does not.
STATUS_MODEL_INIT
cat > "$WORK_DIR/stale-remote.json" <<'JSON'
{"schema_version":1,"targets":[{"id":"110","type":"vm","node":"nodeB","name":"stale-owner-result","transport":"ssh","reachable":true,"os":"Debian","updater":"apt","updates":{"available":99},"normal_updates":99,"security_updates":0,"reboot_required":false,"check_status":"updates_available","package_checked_at":"now","package_mutation_generation":8,"package_mutation_in_progress":false,"package_mutation_operation_id":null,"package_data_invalidated":false,"packages":[{"name":"stale","old_version":"1","new_version":"99"}]}]}
JSON
STATUS_MODEL_IMPORT_FILE "$WORK_DIR/stale-remote.json" remote-target-check 110 vm nodeB
OWNER_NODE=nodeA
UU_CLUSTER_RESOURCES_JSON='[{"type":"qemu","vmid":110,"node":"nodeA","name":"fixture-vm"}]'
STATUS_MODEL_RECONCILE_GUEST_OWNER 110 vm nodeA
OWNER_NODE=nodeB
UU_CLUSTER_RESOURCES_JSON='[{"type":"qemu","vmid":110,"node":"nodeB","name":"fixture-vm"}]'
STATUS_MODEL_RECONCILE_GUEST_OWNER 110 vm nodeB
STATUS_MODEL_PARTIAL=true STATUS_MODEL_FINISH
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
item = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert item["node"] == "nodeB" and item["owner_generation"] == 5, item
assert item["updates"] == {"available": None}, item
assert item["packages"] is None, item
PY

# A concurrent first write of owner_generation=0 in a legacy 5.2 record is
# normalization, not an owner change. It must not invalidate an in-flight
# controller snapshot captured before the field was materialized.
seed_status nodeA
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
path = sys.argv[1]
payload = json.load(open(path, encoding="utf-8"))
payload["targets"][0]["package_mutation_operation_id"] = "uu-op-20261201T100000000000000-110-7"
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
OWNER_NODE=nodeA
UU_CLUSTER_RESOURCES_JSON='[{"type":"qemu","vmid":110,"node":"nodeA","name":"fixture-vm"}]'
STATUS_MODEL_INIT
STATUS_MODEL_CAPTURE_TARGET_GENERATION 110
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
path = sys.argv[1]
payload = json.load(open(path, encoding="utf-8"))
payload["targets"][0]["owner_generation"] = 0
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
CHECKED_AT=$(date -u '+%Y-%m-%dT%H:%M:%S.%NZ')
cat > "$WORK_DIR/legacy-owner-epoch-remote.json" <<JSON
{"schema_version":1,"targets":[{"id":"110","type":"vm","node":"nodeA",
  "transport":"qga","reachable":true,"os":"Debian","updater":"apt",
  "updates":{"available":1},"normal_updates":0,"security_updates":1,
  "reboot_required":false,"check_status":"updates_available",
  "last_check":"$CHECKED_AT","package_checked_at":"$CHECKED_AT",
  "package_mutation_generation":7,"package_mutation_in_progress":false,
  "package_data_invalidated":false,"packages":[{"name":"new-security-fix","old_version":"1","new_version":"2"}]}]}
JSON
STATUS_MODEL_IMPORT_FILE "$WORK_DIR/legacy-owner-epoch-remote.json" cluster-check
STATUS_MODEL_PARTIAL=true STATUS_MODEL_FINISH 2> "$WORK_DIR/legacy-owner-epoch-finish.log"
grep -Fq 'controller_snapshot_unchanged=not_required snapshot_reason=not_required' \
  "$WORK_DIR/legacy-owner-epoch-finish.log" || {
  cat "$WORK_DIR/legacy-owner-epoch-finish.log" >&2
  exit 1
}
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
item = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert item["owner_generation"] == 0, item
assert item["updates"] == {"available": 1}, item
assert item["package_data_invalidated"] is False, item
PY

# An active package reservation blocks owner transfer and keeps its provenance.
seed_status nodeA true
OWNER_NODE=nodeB
UU_CLUSTER_RESOURCES_JSON='[{"type":"qemu","vmid":110,"node":"nodeB","name":"fixture-vm"}]'
STATUS_MODEL_INIT
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
item = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert item["node"] == "nodeA" and item["package_mutation_in_progress"] is True, item
assert item["package_mutation_generation"] == 7, item
PY

# A PVE active task or a lock in the owner config is not mistaken for a
# completed migration. Both leave the persisted owner unchanged.
seed_status nodeA
PVE_TASKS='[{"upid":"UPID:nodeB:1:2:3:qmstart:110:root@pam:","vmid":110}]'
STATUS_MODEL_INIT
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
item = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert item["node"] == "nodeA", item
PY
PVE_TASKS='[]'
PVE_CONFIG='{"lock":"migrate"}'
STATUS_MODEL_INIT
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
item = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert item["node"] == "nodeA", item
PY
PVE_CONFIG='{}'

# A pending handoff or any persisted task guard blocks transfer. No marker is
# removed or rewritten by owner reconciliation.
rm -f -- "$UU_JOB_STATE_DIR/remote/"*.ref
seed_status nodeA
printf 'unit=ultimate-updater-update-node-test\ntarget=110\nstatus_refresh=pending\n' \
  > "$UU_JOB_STATE_DIR/remote/pending.ref"
STATUS_MODEL_INIT
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
assert json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]["node"] == "nodeA"
PY
rm -f -- "$UU_JOB_STATE_DIR/remote/pending.ref"

# A fully terminal task guard with a persisted guest-readiness proof is
# archived as history before owner reconciliation. Unresolved/malformed guards
# remain blocking, but this completed operation does not strand a migration.
seed_status nodeA
cat > "$UU_PROXMOX_TASK_GUARD_DIR/target-110.json" <<'JSON'
{"schema_version":1,"target_id":"110","target_identity":"vm:110@nodeA","target_type":"vm","owner_node":"nodeA","operation_id":"uu-op-20261220T120000000000000-100-200","upid":"UPID:nodeA:00000010:00000020:00000030:qmstart:110:root@pam:","task_type":"start","verb":"start","original_guest_state":"stopped","original_boot_marker":"stopped","started_at":"2026-12-20T12:00:00Z","started_epoch":1766232000,"updated_at":"2026-12-20T12:00:01Z","verification_state":"guest-ready","state":"task-completed","exitstatus":"OK","verified_at":"2026-12-20T12:00:02Z","guest_boot_marker":"fixture-boot-2"}
JSON
OWNER_NODE=nodeB
UU_CLUSTER_RESOURCES_JSON='[{"type":"qemu","vmid":110,"node":"nodeB","name":"fixture-vm"}]'
STATUS_MODEL_INIT
python3 - "$STATUS_MODEL_FILE" "$UU_PROXMOX_TASK_GUARD_DIR" <<'PY'
import glob, json, os, sys
item = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert item["node"] == "nodeB" and item["owner_generation"] == 1, item
assert not os.path.exists(os.path.join(sys.argv[2], "target-110.json"))
history = glob.glob(os.path.join(sys.argv[2], "history", "target-110-*.json"))
assert len(history) == 1, history
archived = json.load(open(history[0], encoding="utf-8"))
assert archived["operation_id"] == "uu-op-20261220T120000000000000-100-200", archived
assert archived["owner_reconciled_to"] == "nodeB", archived
PY

# Reset to the stale owner before the unresolved guard case.
seed_status nodeA
OWNER_NODE=nodeB
UU_CLUSTER_RESOURCES_JSON='[{"type":"qemu","vmid":110,"node":"nodeB","name":"fixture-vm"}]'
printf '{}\n' > "$UU_PROXMOX_TASK_GUARD_DIR/target-110.json"
STATUS_MODEL_INIT
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
assert json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]["node"] == "nodeA"
PY
rm -f -- "$UU_PROXMOX_TASK_GUARD_DIR/target-110.json"

# Duplicate VMID claims are not reconciled.
seed_status nodeA
UU_CLUSTER_RESOURCES_JSON='[{"type":"qemu","vmid":110,"node":"nodeB"},{"type":"qemu","vmid":110,"node":"nodeC"}]'
STATUS_MODEL_INIT
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
assert json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]["node"] == "nodeA"
PY

# LXC uses the Proxmox inventory spelling "lxc" but the target resolver's
# canonical kind is "container". Owner reconciliation normalizes only that
# known alias and still refuses a VM/LXC type change.
seed_status nodeA false lxc
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
path = sys.argv[1]
payload = json.load(open(path, encoding="utf-8"))
payload["targets"][0]["id"] = "220"
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
OWNER_NODE=nodeB
UU_CLUSTER_RESOURCES_JSON='[{"type":"lxc","vmid":220,"node":"nodeB","name":"fixture-container"}]'
STATUS_MODEL_INIT
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
item = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert item["id"] == "220" and item["type"] == "lxc", item
assert item["node"] == "nodeB" and item["owner_generation"] == 1, item
assert item["package_data_invalidated"] is True and item["updates"]["available"] is None, item
PY

# A matching VMID with a changed guest type is not the same logical guest.
seed_status nodeA false vm
UU_CLUSTER_RESOURCES_JSON='[{"type":"lxc","vmid":110,"node":"nodeB","name":"fixture-container"}]'
STATUS_MODEL_INIT
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
item = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert item["type"] == "vm" and item["node"] == "nodeA", item
PY

# An inventory-confirmed deletion is not misclassified as a migration and
# does not globally poison the next status initialization.
seed_status nodeA
UU_CLUSTER_RESOURCES_JSON='[]'
export UU_CLUSTER_RESOURCES_JSON
STATUS_MODEL_INIT
[[ "$STATUS_MODEL_OWNER_RECONCILIATION_BLOCKED" == false ]]
[[ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["targets"][0]["node"])' "$STATUS_MODEL_FILE")" == nodeA ]]

# An unavailable authoritative inventory cannot authorize any owner change.
unset UU_CLUSTER_RESOURCES_JSON
seed_status nodeA
STATUS_MODEL_INIT
[[ "$STATUS_MODEL_OWNER_RECONCILIATION_BLOCKED" == true ]]
[[ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["targets"][0]["node"])' "$STATUS_MODEL_FILE")" == nodeA ]]

# The check preflight blocks the unresolved guest itself without aborting an
# unrelated guest in the same full-check run.  Exercise the production
# CHECK_PROXMOX_GUEST_PREFLIGHT body against mocked authoritative PVE APIs.
seed_status nodeA true vm
python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
path = sys.argv[1]
payload = json.load(open(path, encoding="utf-8"))
payload["targets"].append({
    "id": "220", "type": "lxc", "node": "nodeA", "check_status": "ok",
    "reachable": True, "updates": {"available": 0},
    "package_mutation_in_progress": False, "package_data_invalidated": False,
})
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
UU_CLUSTER_RESOURCES_JSON='[{"type":"qemu","vmid":110,"node":"nodeB"},{"type":"lxc","vmid":220,"node":"nodeA"}]'
preflight_file="$WORK_DIR/check-preflight.sh"
awk '/^CHECK_PROXMOX_GUEST_PREFLIGHT\(\) \{/{capture=1} capture && /^## Container ##/{exit} capture{print}' \
  "$ROOT_DIR/check-updates.sh" > "$preflight_file"
# shellcheck disable=SC1090 # This file contains the extracted production preflight function.
source "$preflight_file"
CHECK_FAILURE=0
mark_check_hard_failure() { :; }
PROXMOX_GUEST_TEMPLATE_CLASSIFY() {
  return 0
}
if CHECK_PROXMOX_GUEST_PREFLIGHT vm 110; then :; else
  echo 'unresolved guest owner should be handled as a per-target check failure' >&2
  exit 1
fi
[[ "$CHECK_FAILURE" == 1 ]]
if CHECK_PROXMOX_GUEST_PREFLIGHT lxc 220; then
  echo 'unrelated guest was blocked by another target owner failure' >&2
  exit 1
fi

# The task wrapper's production owner preflight rejects a job whose dispatch
# node became stale, and blocks an active owner task before allowing an
# otherwise matching lifecycle/snapshot/backup operation.
task_preflight_file="$WORK_DIR/task-owner-preflight.sh"
awk '/^PROXMOX_TASK_VERIFY_CURRENT_OWNER\(\) \{/{capture=1} capture && /^RUN_PROXMOX_COMMAND\(\)/{exit} capture{print}' \
  "$ROOT_DIR/target-runtime.sh" > "$task_preflight_file"
# shellcheck disable=SC1090 # This file contains the extracted production task preflight function.
source "$task_preflight_file"
UU_CLUSTER_RESOURCES_JSON='[{"type":"qemu","vmid":110,"node":"nodeB"}]'
# shellcheck disable=SC2034 # Read by the extracted production preflight function.
UU_PROXMOX_TASK_OWNER_NODE=nodeA
if PROXMOX_TASK_VERIFY_CURRENT_OWNER vm 110; then
  echo 'task dispatched to the former owner was accepted' >&2
  exit 1
fi
[[ "$PROXMOX_TASK_LAST_DIAGNOSTIC" == current_owner_changed ]]
# shellcheck disable=SC2034 # Read by the extracted production preflight function.
UU_PROXMOX_TASK_OWNER_NODE=nodeB
PVE_TASKS='[{"upid":"UPID:nodeB:task"}]'
if PROXMOX_TASK_VERIFY_CURRENT_OWNER vm 110; then
  echo 'task started while an owner task was active' >&2
  exit 1
fi
[[ "$PROXMOX_TASK_LAST_DIAGNOSTIC" == active_owner_task ]]
PVE_TASKS='[]'
PROXMOX_TASK_VERIFY_CURRENT_OWNER vm 110
[[ "$PROXMOX_TASK_KIND" == vm && "$PROXMOX_TASK_OWNER_NODE" == nodeB ]]

printf 'PASS: migration-safe guest owner reconciliation\n'
