#!/usr/bin/env bash
# Exercise the real global cluster dispatch and controller-context transfer.
# Proxmox and SSH are local fixtures; no remote host is contacted.
# Existing selected-guest and single-guest fixtures cover their distinct
# reservation-scoped handoffs.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

awk '/^MARK_PACKAGE_DATA_INVALIDATED\(\) \{/{copy=1} copy{print} copy && /^}/ {exit}' \
  "$ROOT_DIR/update.sh" > "$WORK_DIR/functions.sh"
awk '/^HOST_UPDATE_START \(\) \{/{copy=1} copy{print} copy && /^}/ {exit}' \
  "$ROOT_DIR/update.sh" >> "$WORK_DIR/functions.sh"
awk '/^UPDATE_HOST \(\) \{/{copy=1} copy{print} copy && /^}/ {exit}' \
  "$ROOT_DIR/update.sh" >> "$WORK_DIR/functions.sh"
awk '/^RESTORE_STOPPED_LXC\(\) \{/{copy=1} copy{print} copy && /^}/ {exit}' \
  "$ROOT_DIR/update.sh" >> "$WORK_DIR/functions.sh"
awk '/^RESTORE_STOPPED_VM\(\) \{/{copy=1} copy{print} copy && /^}/ {exit}' \
  "$ROOT_DIR/update.sh" >> "$WORK_DIR/functions.sh"
awk '/^GUEST_LIFECYCLE_TARGET_OPERATION_ID\(\) \{/{copy=1} copy{print} copy && /^}/ {exit}' \
  "$ROOT_DIR/update.sh" >> "$WORK_DIR/functions.sh"
for function_name in GUEST_LIFECYCLE_PROBE_OBSERVATION GUEST_LIFECYCLE_PROBE_CLASSIFICATION \
  GUEST_LIFECYCLE_PROBE_TRANSPORT GUEST_LIFECYCLE_PROBE_MARKER GUEST_LIFECYCLE_SET_FAILURE_CLASS; do
  awk -v name="$function_name" '$0 ~ ("^" name "\\(\\)[[:space:]]*\\{") {copy=1} copy{print} copy && /^}/ {exit}' \
    "$ROOT_DIR/update.sh" >> "$WORK_DIR/functions.sh"
done
awk '/^GUEST_LIFECYCLE_BEGIN\(\) \{/{copy=1} copy{print} copy && /^}/ {exit}' \
  "$ROOT_DIR/update.sh" >> "$WORK_DIR/functions.sh"

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$1
WORK_DIR=$2
KIND=$3
TARGET=$4
SCENARIO=$5
MODE=$6
LOCAL_FILES="$WORK_DIR/local"
STATUS_MODEL_FILE="$WORK_DIR/controller-status.json"
REMOTE_CONTEXT_DIR="$WORK_DIR/remote-work"
GUARD_DIR="$REMOTE_CONTEXT_DIR/guards"
mkdir -p "$LOCAL_FILES/VMs" "$LOCAL_FILES/exit" "$REMOTE_CONTEXT_DIR"
for file in update-extras.sh update.conf product-metadata.sh; do : > "$LOCAL_FILES/$file"; done
cp "$ROOT_DIR/status-model.sh" "$LOCAL_FILES/status-model.sh"
cp "$ROOT_DIR/target-runtime.sh" "$LOCAL_FILES/target-runtime.sh"
cat > "$LOCAL_FILES/job-runner.sh" <<'RUNNER'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$RUNNER_LOG"
exit 0
RUNNER
chmod 750 "$LOCAL_FILES/job-runner.sh"
RUNNER_LOG="$WORK_DIR/runner.log"
SSH_LOG="$WORK_DIR/ssh.log"
SCP_LOG="$WORK_DIR/scp.log"
REMOTE_CONTEXT="$REMOTE_CONTEXT_DIR/controller-status-context.json"
export LOCAL_FILES STATUS_MODEL_FILE RUNNER_LOG SSH_LOG SCP_LOG REMOTE_CONTEXT
export UU_PROXMOX_TASK_GUARD_DIR="$GUARD_DIR"
export UU_JOB_STATE_DIR="$REMOTE_CONTEXT_DIR/jobs"
export UU_STATUS_MODEL_FILE="$STATUS_MODEL_FILE"
export UU_CLUSTER_RESOURCES_JSON='[{"vmid":"191","type":"lxc","node":"node2"},{"vmid":"210","type":"qemu","node":"node2"}]'
export UU_REMOTE_WORK_DIR=""

OPERATION_ID='uu-op-20261216T120000000000000-node2-01'
OLD_OPERATION_ID='uu-op-20261215T120000000000000-guest-01'
cat > "$STATUS_MODEL_FILE" <<JSON
{"schema_version":1,"targets":[
 {"id":"host:node2","type":"host","node":"node2","reachable":true,"check_status":"ok","updates":{"available":0},"package_checked_at":"2026-12-15T12:00:00Z","package_mutation_generation":4,"package_mutation_in_progress":false,"package_data_invalidated":false},
 {"id":"191","type":"lxc","node":"node2","reachable":true,"check_status":"ok","updates":{"available":1},"package_checked_at":"2026-12-15T12:01:00Z","package_mutation_generation":7,"package_mutation_in_progress":false,"package_data_invalidated":false},
 {"id":"210","type":"vm","node":"node2","reachable":true,"check_status":"ok","updates":{"available":1},"package_checked_at":"2026-12-15T12:02:00Z","package_mutation_generation":3,"package_mutation_in_progress":false,"package_data_invalidated":false}
]}
JSON

if [[ "$SCENARIO" == active-target ]]; then
  python3 - "$STATUS_MODEL_FILE" "$TARGET" "$OLD_OPERATION_ID" <<'PY'
import json, sys
path, target, operation = sys.argv[1:]
payload=json.load(open(path, encoding="utf-8"))
record=next(item for item in payload["targets"] if item["id"] == target)
record.update(package_mutation_in_progress=True, package_data_invalidated=True,
              package_mutation_operation_id=operation,
              package_data_invalidated_at="2026-12-15T12:03:00Z")
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
fi

mkdir -p "$GUARD_DIR"
UPID="UPID:node2:000000c1:000000c2:000000c3:vzstart:$TARGET:root@pam:"
python3 - "$GUARD_DIR/target-$TARGET.json" "$KIND" "$TARGET" "$OLD_OPERATION_ID" "$UPID" "$SCENARIO" <<'PY'
import json, sys
path, kind, target, operation, upid, scenario = sys.argv[1:]
state = "task-running" if scenario == "unresolved-guard" else "task-completed"
if scenario == "failed-guard":
    state = "task-failed"
stopped = scenario == "guest-stopped"
if stopped:
    operation = "uu-op-20261215T120000000000000-stopped-01"
    upid = upid.replace("vzstart", "vzshutdown").replace("qmstart", "qmshutdown")
record = {
    "schema_version": 1, "target_id": target, "target_type": kind,
    "target_identity": f"{kind}:{target}@node2", "owner_node": "node2",
    "operation_id": operation, "upid": upid,
    "task_type": "shutdown" if stopped else "start",
    "verb": "shutdown" if stopped else "start",
    "original_guest_state": "stopped" if stopped else "running",
    "original_boot_marker": "stopped" if stopped else "boot-before",
    "guest_boot_marker": "stopped" if stopped else "boot-after",
    "started_at": "2026-12-15T11:00:00Z", "started_epoch": 1765796400,
    "updated_at": "2026-12-15T11:00:02Z",
    "verification_state": "guest-stopped" if stopped else "guest-ready", "state": state,
    "exitstatus": "OK" if state == "task-completed" else "TASK ERROR" if state == "task-failed" else None,
}
if state in {"task-completed", "task-failed"}:
    record["verified_at"] = "2026-12-15T11:00:03Z"
with open(path, "w", encoding="utf-8") as output:
    json.dump(record, output)
    output.write("\n")
PY

source "$ROOT_DIR/status-model.sh"
source "$ROOT_DIR/target-runtime.sh"
source "$WORK_DIR/functions.sh"

PROXMOX_TASK_REMOTE_CHECK_PHASE() { :; }
PROXMOX_TASK_STATUS_READ() {
  PROXMOX_TASK_STATUS_STATE="${MOCK_TASK_STATE:-stopped}"
  PROXMOX_TASK_STATUS_EXIT="${MOCK_TASK_EXIT:-OK}"
  return "${MOCK_TASK_QUERY_RC:-0}"
}
PROXMOX_TASK_TARGET_NO_COMPETING_TASKS() { [[ "${MOCK_COMPETING:-false}" != true ]]; }
timeout() {
  shift
  case "$1 $2" in
    'pct config') printf 'hostname: fixture\n' ;;
    'qm config') printf 'name: fixture\n' ;;
    'pct status') printf '%s\n' "${MOCK_PVE_STATE:-status: running}" ;;
    'qm status') printf '%s\n' "${MOCK_PVE_STATE:-status: running}" ;;
    *) command "$@" ;;
  esac
}
GUEST_LIFECYCLE_PROBE() {
  printf 'UU_GUEST_READY|linux-non-systemd|%s\n' "${MOCK_BOOT_MARKER:-boot-after-start}"
}
PROXMOX_GUEST_WAIT_READY() {
  local probe="$1"
  shift
  "$probe" "$@"
}
RUN_PROXMOX_COMMAND() {
  local command_kind="$1" target="$3" verb=shutdown upid
  case "$command_kind" in
    pct) upid="UPID:node2:000000c1:000000c2:000000c4:vzshutdown:$target:root@pam:" ;;
    qm) upid="UPID:node2:000000c1:000000c2:000000c4:qmshutdown:$target:root@pam:" ;;
    *) return 2 ;;
  esac
  PROXMOX_TASK_GUARD_PREPARE "$KIND" "$target" "$verb" || return
  PROXMOX_TASK_GUARD_WRITE "$KIND" "$target" "$verb" task-running "$upid" || return
  PROXMOX_TASK_GUARD_WRITE "$KIND" "$target" "$verb" task-completed "$upid" OK || return
  MOCK_PVE_STATE='status: stopped'
}

HOSTS=192.0.2.12
HOST_NODE=""
HOST=""
SSH_PORT=22
WITH_HOST=true
WITH_LXC=true
WITH_VM=true
RICM=false
WELCOME_SCREEN=false
UPDATE_FAILURE=false
UPDATE_WARNING=false
SAFETY_FAILURE=false
UPDATE_RESULT_RECORDED=false
UPDATE_WARNING_RC=10
REMOTE_UPDATE_STATUS=""
LOCAL_ADDRESS=192.0.2.11
SCRIPT_DIR="$ROOT_DIR"
CHECK_OUTPUT_FILE="$WORK_DIR/check-output"
STATUS_MODEL_NODE=node1
USE_INTERNAL_TARGET_SELECTION=false
[[ "$MODE" != internal ]] || USE_INTERNAL_TARGET_SELECTION=true
export USE_INTERNAL_TARGET_SELECTION
declare -A PACKAGE_MUTATION_KEYS=()
declare -A PACKAGE_MUTATION_OPERATIONS=()
declare -A UPDATE_PENDING_BEFORE_OPERATION_ID=()
declare -a PACKAGE_MUTATION_TARGETS=()
cluster_target_node_for_host() { printf 'node2\n'; }
cluster_target_local_node() { printf 'node1\n'; }
cluster_target_resources_json() {
  printf '[{"vmid":"191","type":"lxc","node":"node2"},{"vmid":"210","type":"qemu","node":"node2"}]\n'
}
cluster_target_resolve() {
  case "$1" in
    191) CLUSTER_TARGET_NODE=node2; CLUSTER_TARGET_KIND=container; CLUSTER_TARGET_LOCAL=false ;;
    210) CLUSTER_TARGET_NODE=node2; CLUSTER_TARGET_KIND=vm; CLUSTER_TARGET_LOCAL=false ;;
    *) return 1 ;;
  esac
}
cluster_target_owner_ready() { CLUSTER_TARGET_OWNER_DIAGNOSTIC=verified; return 0; }
TARGET_SELECTION_ENABLED() { return 0; }
TARGET_SELECTION_ALLOWS() { [[ "$2" != host:* ]]; }
TARGET_SELECTION_SELECTED_GUESTS_FOR_NODE() {
  [[ "$KIND" != lxc ]] || printf '191:lxc\n'
  [[ "$KIND" != vm ]] || printf '210:vm\n'
}
TARGET_SELECTION_GUEST_ONLY_REQUIRES_HOST() { return 1; }
INTERNAL_SSH_RESOLVE_NODE() {
  INTERNAL_SSH_ENABLED=true
  INTERNAL_SSH_HOST="$2"
  INTERNAL_SSH_PORT="$3"
}
INTERNAL_SSH_USE_IDENTITY() { :; }
REQUIRE_PACKAGE_DATA_INVALIDATION() { return 0; }
API_UPDATE_REJECT_UNSAFE_SCRIPT_PATH() { return 0; }
ssh() {
  printf '%s\n' "$*" >> "$SSH_LOG"
  [[ "$*" != *"bash -s"* ]] || cat >/dev/null
  return 0
}
scp() {
  local source destination
  if [[ "$1" == -q ]]; then shift; fi
  source="$1"
  destination="$2"
  printf '%s\n' "$destination" >> "$SCP_LOG"
  if [[ "$destination" == *controller-status-context.json ]]; then
    cp -- "$source" "$REMOTE_CONTEXT"
  fi
  return 0
}
EFFECTIVE_HEADLESS() { return 0; }

if [[ "$SCENARIO" == single-update-global || "$SCENARIO" == selected-update-global ||
  "$SCENARIO" == scheduled-check-global || "$SCENARIO" == guest-stopped ||
  "$SCENARIO" == bad-historical-operation || "$SCENARIO" == current-historical-operation ]]; then
  # Recreate the genuine completed-mutation state using the production status
  # model: invalidate, finish the operation, then import its remote post-check.
  STATUS_MODEL_INVALIDATE_PACKAGE_DATA "$TARGET" "$KIND" node2 "$OLD_OPERATION_ID"
  # A real package mutation/check cycle outlasts the bounded start grace; age
  # only this disposable fixture's invalidation timestamp instead of sleeping.
  python3 - "$STATUS_MODEL_FILE" "$TARGET" <<'PY'
import json, sys
from datetime import datetime, timedelta, timezone
path, target = sys.argv[1:]
payload=json.load(open(path, encoding="utf-8"))
record=next(item for item in payload["targets"] if item["id"] == target)
record["package_data_invalidated_at"] = (
    datetime.now(timezone.utc) - timedelta(minutes=5)
).isoformat(timespec="microseconds").replace("+00:00", "Z")
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
  STATUS_MODEL_COMPLETE_PACKAGE_MUTATION "$TARGET" "$KIND" node2 "$OLD_OPERATION_ID"
  STATUS_MODEL_RECORD_FILE="$WORK_DIR/import.records"
  STATUS_MODEL_GENERATION_FILE="$WORK_DIR/import.generations"
  STATUS_MODEL_INIT
  python3 - "$WORK_DIR/historical-remote-status.json" "$TARGET" "$KIND" \
    "$OLD_OPERATION_ID" <<'PY'
import json, sys
from datetime import datetime, timezone
path, target, kind, operation = sys.argv[1:]
checked = datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")
record = {
    "id": target, "type": kind, "node": "node2", "reachable": True,
    "os": "Debian", "updater": "apt", "updates": {"available": 0},
    "normal_updates": 0, "security_updates": 0, "check_status": "ok",
    "package_checked_at": checked, "package_data_invalidated": False,
    "package_mutation_generation": 3, "package_mutation_in_progress": False,
    "package_mutation_operation_id": operation,
}
with open(path, "w", encoding="utf-8") as output:
    json.dump({"schema_version": 1, "targets": [record]}, output)
    output.write("\n")
PY
  STATUS_MODEL_IMPORT_FILE "$WORK_DIR/historical-remote-status.json" \
    remote-target-check "$TARGET" "$KIND" node2
  STATUS_MODEL_PARTIAL=true STATUS_MODEL_FINISH
  python3 - "$STATUS_MODEL_FILE" "$TARGET" "$OLD_OPERATION_ID" <<'PY'
import json, sys
path, target, operation = sys.argv[1:]
record=next(item for item in json.load(open(path, encoding="utf-8"))["targets"]
            if item["id"] == target)
assert record["package_mutation_in_progress"] is False, record
assert record["package_data_invalidated"] is False, record
assert record["package_mutation_operation_id"] == operation, record
assert record["package_mutation_generation"] == (8 if target == "191" else 4), record
assert isinstance(record["package_checked_at"], str), record
PY
fi

if [[ "$SCENARIO" == bad-historical-operation ]]; then
  python3 - "$STATUS_MODEL_FILE" "$TARGET" <<'PY'
import json, sys
path, target = sys.argv[1:]
payload=json.load(open(path, encoding="utf-8"))
record=next(item for item in payload["targets"] if item["id"] == target)
record["package_mutation_operation_id"] = "not-a-valid-operation"
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
fi

if [[ "$SCENARIO" == scheduled-check || "$SCENARIO" == scheduled-check-global ]]; then
  UU_REMOTE_WORK_DIR=""
  STATUS_MODEL_FILE="$WORK_DIR/no-check-status.json" \
    PROXMOX_TASK_GUARD_RECONCILE "$KIND" "$TARGET" "" node2 boot-after
fi

HOST_UPDATE_START
[[ -s "$REMOTE_CONTEXT" ]] || {
  echo 'global remote dispatch did not transfer controller task context' >&2
  exit 1
}
context_operation=$(python3 - "$REMOTE_CONTEXT" <<'PY'
import json, sys
payload=json.load(open(sys.argv[1], encoding="utf-8"))
if "operation_id" in payload:
    print(payload["operation_id"])
else:
    print(payload["targets"][0]["package_mutation_operation_id"])
PY
)

if [[ "$SCENARIO" == mismatched-context ]]; then
  python3 - "$REMOTE_CONTEXT" <<'PY'
import json, sys
path=sys.argv[1]
payload=json.load(open(path, encoding="utf-8"))
if "operation_id" in payload:
    payload["operation_id"]="uu-op-20261216T120001000000000-other-01"
else:
    payload["targets"][0]["package_mutation_operation_id"]="uu-op-20261216T120001000000000-other-01"
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
fi
if [[ "$SCENARIO" == current-historical-operation ]]; then
  python3 - "$REMOTE_CONTEXT" "$TARGET" <<'PY'
import json, sys
path, target = sys.argv[1:]
payload=json.load(open(path, encoding="utf-8"))
guest=next(item for item in payload["targets"] if item["id"] == target)
guest["operation_id"] = payload["operation_id"]
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
fi
if [[ "$SCENARIO" == wrong-identity ]]; then
  python3 - "$REMOTE_CONTEXT" "$TARGET" <<'PY'
import json, sys
path, target=sys.argv[1:]
payload=json.load(open(path, encoding="utf-8"))
next(item for item in payload["targets"] if item["id"] == target)["type"]="vm"
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
fi
if [[ "$SCENARIO" == bad-generation || "$SCENARIO" == wrong-node ||
  "$SCENARIO" == bad-host-reservation ]]; then
  python3 - "$REMOTE_CONTEXT" "$SCENARIO" "$TARGET" <<'PY'
import json, sys
path, scenario, target=sys.argv[1:]
payload=json.load(open(path, encoding="utf-8"))
guest=next(item for item in payload["targets"] if item["id"] == target)
if scenario == "bad-generation":
    guest["generation"]=-1
elif scenario == "wrong-node":
    guest["node"]="node3"
else:
    payload["host_reservation"]["generation"]=0
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
fi

python3 - "$REMOTE_CONTEXT" "$SCENARIO" "$KIND" "$TARGET" "$context_operation" <<'PY'
import json, sys
path, scenario, kind, target, operation = sys.argv[1:]
payload=json.load(open(path, encoding="utf-8"))
if payload.get("scope") == "remote-node-update":
    assert payload["node"] == "node2"
    assert payload["host_reservation"]["id"] == "host:node2"
    assert payload["host_reservation"]["operation_id"] == operation
    guest=next(item for item in payload["targets"] if item["id"] == target)
    if scenario == "wrong-identity":
        assert guest["type"] != kind
    elif scenario == "wrong-node":
        assert guest["node"] == "node3"
    else:
        assert (guest["type"], guest["node"]) == (kind, "node2")
    assert guest["generation_present"] is True and type(guest["generation"]) is int
    if scenario == "bad-generation":
        assert guest["generation"] < 0
    if scenario == "bad-host-reservation":
        assert payload["host_reservation"]["generation"] == 0
    if scenario != "active-target":
        assert guest["active_present"] is True and guest["active"] is False
        assert guest["invalidated_present"] is True and guest["invalidated"] is False
        if scenario in {"single-update-global", "selected-update-global", "scheduled-check-global",
                        "guest-stopped", "bad-historical-operation", "current-historical-operation"}:
            expected = "not-a-valid-operation" if scenario == "bad-historical-operation" else guest["operation_id"]
            assert guest["operation_id"] == expected and expected not in (None, ""), guest
        else:
            assert guest["operation_id"] in (None, ""), guest
        assert isinstance(guest["package_checked_at"], str)
    else:
        assert guest["active"] is True and guest["invalidated"] is True
        assert guest["operation_id"] != operation
else:
    assert len(payload["targets"]) == 1
    guest=payload["targets"][0]
    assert (guest["id"], guest["type"], guest["node"]) == (target, kind, "node2")
    assert guest["package_mutation_in_progress"] is True
    assert guest["package_mutation_operation_id"] == operation
PY
if [[ "$SCENARIO" == missing-context ]]; then
  rm -f -- "$REMOTE_CONTEXT"
fi

export UU_REMOTE_WORK_DIR="$REMOTE_CONTEXT_DIR"
export UU_PACKAGE_MUTATION_OPERATION_ID="$context_operation"
STATUS_MODEL_NODE=node2
[[ "$SCENARIO" != unresolved-guard ]] || MOCK_TASK_STATE=running
[[ "$SCENARIO" != competing-task ]] || MOCK_COMPETING=true
[[ "$SCENARIO" != guest-not-ready && "$SCENARIO" != guest-stopped ]] || MOCK_PVE_STATE='status: stopped'
reconcile_marker=boot-after
[[ "$SCENARIO" != guest-stopped ]] || reconcile_marker=stopped
if PROXMOX_TASK_GUARD_RECONCILE "$KIND" "$TARGET" "$context_operation" node2 "$reconcile_marker"; then
  reconcile_rc=0
else
  reconcile_rc=$?
fi

case "$SCENARIO" in
  positive|scheduled-check|single-update-global|selected-update-global|scheduled-check-global)
    [[ "$reconcile_rc" -eq 0 ]] || {
      printf 'verified old task guard did not reconcile: %s\n' "${PROXMOX_TASK_LAST_DIAGNOSTIC:-missing}" >&2
      exit 1
    }
    PROXMOX_TASK_GUARD_PREPARE "$KIND" "$TARGET" update
    python3 - "$GUARD_DIR/target-$TARGET.json" "$context_operation" <<'PY'
import json, sys
record=json.load(open(sys.argv[1], encoding="utf-8"))
assert record["operation_id"] == sys.argv[2], record
assert record["state"] == "submitting", record
PY
    ;;
  guest-stopped)
    [[ "$reconcile_rc" -eq 0 ]] || {
      printf 'verified stopped guest guard did not reconcile: %s\n' "${PROXMOX_TASK_LAST_DIAGNOSTIC:-missing}" >&2
      exit 1
    }
    export UU_PACKAGE_MUTATION_OPERATION_ID="$context_operation"
    export UU_REMOTE_NODE_HANDOFF=true UU_PROXMOX_TASK_OWNER_NODE=node2
    run_stopped_guest_cycle() {
      local operation="$1" start_upid
      PROXMOX_TASK_GUARD_PREPARE "$KIND" "$TARGET" start
      start_upid="UPID:node2:000000c1:000000c2:000000c5:vzstart:$TARGET:root@pam:"
      [[ "$KIND" != vm ]] || start_upid="UPID:node2:000000c1:000000c2:000000c5:qmstart:$TARGET:root@pam:"
      PROXMOX_TASK_GUARD_WRITE "$KIND" "$TARGET" start task-running "$start_upid" || return
      PROXMOX_TASK_GUARD_WRITE "$KIND" "$TARGET" start task-completed "$start_upid" OK || return
      MOCK_PVE_STATE='status: running'
      MOCK_BOOT_MARKER="boot-after-$operation" \
        GUEST_LIFECYCLE_BEGIN "$KIND" "$TARGET" stopped true || return
      [[ "$GUEST_LIFECYCLE_BOOT_MARKER" == "boot-after-$operation" ]] || return 1
      if [[ "$KIND" == lxc ]]; then
        RESTORE_STOPPED_LXC "$TARGET"
      else
        RESTORE_STOPPED_VM "$TARGET"
      fi
      python3 - "$GUARD_DIR/target-$TARGET.json" <<'PY'
import json, sys
record=json.load(open(sys.argv[1], encoding="utf-8"))
assert record["state"] == "task-completed", record
assert record["verification_state"] == "guest-stopped", record
assert record["guest_boot_marker"] == "stopped", record
PY
    }
    run_stopped_guest_cycle "$context_operation"
    STATUS_MODEL_COMPLETE_PACKAGE_MUTATION "host:node2" host node2 "$context_operation"
    PACKAGE_MUTATION_KEYS=()
    PACKAGE_MUTATION_OPERATIONS=()
    PACKAGE_MUTATION_TARGETS=()
    export UU_PACKAGE_MUTATION_OPERATION_ID=""
    rm -f -- "$REMOTE_CONTEXT"
    HOST_UPDATE_START
    second_operation=$(python3 - "$REMOTE_CONTEXT" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["operation_id"])
PY
    )
    [[ -n "$second_operation" && "$second_operation" != "$context_operation" ]]
    export UU_REMOTE_WORK_DIR="$REMOTE_CONTEXT_DIR" UU_PACKAGE_MUTATION_OPERATION_ID="$second_operation"
    PROXMOX_TASK_GUARD_RECONCILE "$KIND" "$TARGET" "$second_operation" node2 stopped
    run_stopped_guest_cycle "$second_operation"
    ;;
  *)
    [[ "$reconcile_rc" -ne 0 ]] || {
      echo "unsafe guard context was accepted: $SCENARIO" >&2
      exit 1
    }
    ;;
esac
HARNESS

chmod 750 "$WORK_DIR/harness.sh"
run_case() {
  local kind="$1" target="$2" scenario="$3" mode="$4"
  local case_dir="$WORK_DIR/$scenario-$kind"
  mkdir -p "$case_dir"
  cp "$WORK_DIR/functions.sh" "$case_dir/functions.sh"
  bash "$WORK_DIR/harness.sh" "$ROOT_DIR" "$case_dir" "$kind" "$target" "$scenario" "$mode" \
    >"$case_dir/output" 2>&1 || {
      printf 'fixture case failed: %s %s %s\n' "$kind" "$target" "$scenario" >&2
      cat "$case_dir/output" >&2
      return 1
    }
}

# Global legacy and internally selected dispatch both transfer a node-bound
# host reservation plus current guest generations. LXC and VM guards from a
# prior completed operation can then be safely superseded.
# The legacy global path reserves the remote host. The internally selected
# guest-only path transfers exact guest reservations instead.
run_case lxc 191 positive legacy
run_case vm 210 positive legacy
run_case lxc 191 positive internal
run_case vm 210 positive internal

# A scheduled check may reconcile the old task first; the subsequent global
# update still supplies fresh controller context for the next operation.
run_case lxc 191 scheduled-check legacy
run_case lxc 191 single-update-global legacy
run_case vm 210 selected-update-global legacy
run_case lxc 191 scheduled-check-global legacy
run_case lxc 191 guest-stopped legacy
run_case vm 210 guest-stopped legacy

# Missing or mismatched context, active target mutation, and an unresolved
# prior task all remain fail-closed.
run_case lxc 191 missing-context legacy
run_case vm 210 mismatched-context legacy
run_case lxc 191 wrong-identity legacy
run_case vm 210 bad-generation legacy
run_case lxc 191 wrong-node legacy
run_case vm 210 bad-host-reservation legacy
run_case lxc 191 active-target legacy
run_case vm 210 unresolved-guard legacy
run_case lxc 191 failed-guard legacy
run_case vm 210 competing-task legacy
run_case lxc 191 guest-not-ready legacy
run_case lxc 191 bad-historical-operation legacy
run_case vm 210 current-historical-operation legacy

printf 'remote global task-guard context dispatch tests: PASS\n'
