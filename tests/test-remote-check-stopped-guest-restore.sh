#!/usr/bin/env bash
# Run the production remote-target dispatcher and streamed check worker
# against local Proxmox/SSH fixtures. No remote host or real PVE command is
# contacted. A completed historical transfer guard says the guest used to be
# running while the worker observes it stopped.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/local/VMs" "$WORK_DIR/remote" "$WORK_DIR/controller" "$WORK_DIR/bin" "$WORK_DIR/guards"

awk '/^remote_target_check_collect_diagnostics\(\)/,/^remote_target_update\(\)/ { if ($0 !~ /^remote_target_update\(\)/) print }' \
  "$ROOT_DIR/ultimate-updater" > "$WORK_DIR/remote-dispatch.sh"
awk '/^mark_remote_status_refresh_retired\(\)/,/^}/ { print }' \
  "$ROOT_DIR/job-runner.sh" > "$WORK_DIR/remote-retirement.sh"

for file in update.conf tag-filter.sh target-selection.sh cluster-target.sh target-runtime.sh \
  apt-count.py apt-count.sh rpm-count.py package-count.sh qga-guest-exec.sh \
  windows-update.sh status-model.sh internal-ssh.sh; do
  cp -- "$ROOT_DIR/$file" "$WORK_DIR/local/$file"
done
cat > "$WORK_DIR/local/update.conf" <<'CONF'
CHECK_WITH_HOST="false"
CHECK_WITH_LXC="true"
CHECK_WITH_VM="false"
CHECK_RUNNING_CONTAINER="true"
CHECK_STOPPED_CONTAINER="true"
CHECK_RUNNING_VM="false"
CHECK_STOPPED_VM="false"
CHECK_PAUSED_VM="false"
EXCLUDE_UPDATE_CHECK=""
ONLY_UPDATE_CHECK=""
USE_INTERNAL_TARGET_SELECTION="false"
LXC_START_DELAY="0"
VM_START_DELAY="0"
URL_FOR_INTERNET_CHECK="192.0.2.1"
EXE_FOR_INTERNET_CHECK="ping"
DEBUG="false"
CONF
cat > "$WORK_DIR/local/internal-ssh.conf" <<'CONF'
schema_version=1
CONF
chmod 600 "$WORK_DIR/local/internal-ssh.conf"
printf 'commit="%s"\n' "$(git -C "$ROOT_DIR" rev-parse HEAD)" > "$WORK_DIR/local/build-metadata"

cat > "$WORK_DIR/bin/timeout" <<'SH'
#!/usr/bin/env bash
shift
exec "$@"
SH
cat > "$WORK_DIR/bin/pct" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
state_file=${UU_TEST_PCT_STATE:?}
events_file=${UU_TEST_EVENTS:?}
command=${1:-}; shift || true
case "$command" in
  config)
    printf 'ostype: debian\nhostname: uu-i-remote-ct\n'
    ;;
  status)
    printf 'status: %s\n' "$(<"$state_file")"
    ;;
  start|shutdown)
    target=${1:?}
    printf 'pct %s %s\n' "$command" "$target" >> "$events_file"
    if [[ "$command" == start ]]; then
      printf 'running\n' > "$state_file"
      printf '<root@pam> starting task UPID:node2:00000001:00000001:00000001:vzstart:%s:root@pam:\n' "$target"
    else
      printf 'stopped\n' > "$state_file"
      printf '<root@pam> starting task UPID:node2:00000001:00000001:00000002:vzshutdown:%s:root@pam:\n' "$target"
    fi
    ;;
  exec)
    shift
    command_text="$*"
    if [[ "$command_text" == *'UU_GUEST_READY|'* ]]; then
      printf 'UU_GUEST_READY|linux-non-systemd|fixture-boot-epoch-1\n'
    elif [[ "$command_text" == *'cat /etc/os-release'* ]]; then
      printf 'ID=debian\nVERSION_ID="12"\nPRETTY_NAME="Debian GNU/Linux 12"\n'
    elif [[ "$command_text" == *'hostname'* ]]; then
      printf 'uu-i-remote-ct\n'
    elif [[ "$command_text" == *'apt-get'* || "$command_text" == *'apt-count'* ]]; then
      printf 'UU_APT_COUNTS|0|0|0|true|\n'
    else
      :
    fi
    ;;
  *) printf 'unexpected pct command: %s\n' "$command" >&2; exit 97 ;;
esac
SH
cat > "$WORK_DIR/bin/pvesh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
path=${2:-}
case "$path" in
  /nodes/node2/tasks/*/status) printf '{"status":"stopped","exitstatus":"OK"}\n' ;;
  /nodes/node2/tasks) printf '[]\n' ;;
  /nodes/node2/lxc/910/config) printf '{}\n' ;;
  *) printf 'unexpected pvesh path: %s\n' "$path" >&2; exit 97 ;;
esac
SH
chmod 750 "$WORK_DIR/bin/timeout" "$WORK_DIR/bin/pct" "$WORK_DIR/bin/pvesh"

printf 'stopped\n' > "$WORK_DIR/pct-state"
printf 'UPID:node2:00000001:00000001:00000000:push_file:910:root@pam:\n' > "$WORK_DIR/old-upid"
python3 - "$WORK_DIR/guards/target-910.json" "$(<"$WORK_DIR/old-upid")" <<'PY'
import json
import sys

path, upid = sys.argv[1:]
record = {
    "schema_version": 1,
    "target_id": "910",
    "target_identity": "lxc:910@node2",
    "target_type": "lxc",
    "owner_node": "node2",
    "operation_id": "uu-op-historical-remote-push-910",
    "upid": upid,
    "task_type": "push",
    "verb": "push",
    "original_guest_state": "running",
    "original_boot_marker": "old-boot-marker",
    "guest_boot_marker": "old-boot-marker",
    "started_at": "2026-12-01T10:00:00Z",
    "started_epoch": 1796128800,
    "verification_state": "guest-ready",
    "state": "task-completed",
    "exitstatus": "OK",
}
with open(path, "w", encoding="utf-8") as output:
    json.dump(record, output)
    output.write("\n")
PY

export PATH="$WORK_DIR/bin:$PATH"
export UU_TEST_PCT_STATE="$WORK_DIR/pct-state" UU_TEST_EVENTS="$WORK_DIR/events.log"
export UU_PROXMOX_TASK_GUARD_DIR="$WORK_DIR/guards"
export UU_CLUSTER_RESOURCES_JSON='[{"vmid":"910","type":"lxc","node":"node2"}]'
export LOCAL_FILES="$WORK_DIR/local" UU_LOCAL_FILES="$WORK_DIR/local"
SCRIPT_DIR="$ROOT_DIR"
CHECK_SCRIPT="$ROOT_DIR/check-updates.sh"
CLUSTER_TARGET_SCRIPT="$ROOT_DIR/cluster-target.sh"
STATUS_MODEL_SCRIPT="$ROOT_DIR/status-model.sh"
[[ "$SCRIPT_DIR" == "$ROOT_DIR" && "$CHECK_SCRIPT" == "$ROOT_DIR/check-updates.sh" &&
  "$CLUSTER_TARGET_SCRIPT" == "$ROOT_DIR/cluster-target.sh" &&
  "$STATUS_MODEL_SCRIPT" == "$ROOT_DIR/status-model.sh" ]]
export STATUS_MODEL_FILE="$WORK_DIR/controller/status.json"
export STATUS_MODEL_RECORD_FILE="$WORK_DIR/controller/status.records"
export STATUS_MODEL_GENERATION_FILE="$WORK_DIR/controller/status.generations"
export STATUS_MODEL_DIAGNOSTICS_FILE="$WORK_DIR/controller/diagnostics.log"
export STATUS_MODEL_NODE=controller

source "$ROOT_DIR/cluster-target.sh"
source "$ROOT_DIR/status-model.sh"
source "$ROOT_DIR/target-runtime.sh"
source "$WORK_DIR/remote-dispatch.sh"
source "$WORK_DIR/remote-retirement.sh"

remote_ref_file() { printf '%s/%s.ref\n' "$WORK_DIR/refs" "$1"; }
now() { printf '2026-12-27T23:00:00Z\n'; }
mkdir -p "$WORK_DIR/refs"

STATUS_MODEL_INIT
STATUS_MODEL_RECORD 910 lxc pct false "" "" null null not_checked STOPPED_READ_ONLY \
  "LXC 910 was stopped before the remote check" node2 uu-i-remote-ct
STATUS_MODEL_PARTIAL=true STATUS_MODEL_FINISH

resolve_remote_node_transport() {
  REMOTE_NODE_HOST=remote-test-node
  REMOTE_NODE_PORT=22
  REMOTE_NODE_USER=root
  REMOTE_NODE_ARGS=()
  [[ "$REMOTE_NODE_HOST" == remote-test-node && "$REMOTE_NODE_PORT" == 22 &&
    "$REMOTE_NODE_USER" == root && ${#REMOTE_NODE_ARGS[@]} -eq 0 ]]
}

map_remote_path() {
  local path="$1" workspace_name
  [[ "$path" == /tmp/ultimate-updater-check-target-*/* || "$path" == /tmp/ultimate-updater-check-target-* ]] || return 1
  workspace_name=${path#/tmp/}
  workspace_name=${workspace_name%%/*}
  printf '%s/%s\n' "$WORK_DIR/remote" "$workspace_name"
}

timeout() { shift; "$@"; }
scp() {
  local -a args=() source destination local_path source_local destination_local
  while (($#)); do
    case "$1" in
      -q) shift ;;
      -P|-o) shift 2 ;;
      *) args+=("$1"); shift ;;
    esac
  done
  source=${args[-2]}; destination=${args[-1]}
  if [[ "$destination" == *@*:/tmp/ultimate-updater-check-target-* ]]; then
    local_path=${destination#*:}
    destination_local=$(map_remote_path "$local_path") || return 1
    mkdir -p -- "$(dirname -- "$destination_local")"
    cp -- "$source" "$destination_local"
  elif [[ "$source" == *@*:/tmp/ultimate-updater-check-target-* ]]; then
    local_path=${source#*:}
    source_local=$(map_remote_path "$local_path") || return 1
    cp -- "$source_local" "$destination"
  else
    printf 'unexpected scp fixture arguments\n' >&2
    return 97
  fi
}
ssh() {
  local command_text remote_dir local_dir mapped
  command_text=${!#}
  if [[ "$command_text" =~ (/tmp/ultimate-updater-check-target-[0-9]+-[0-9]+-[0-9]+) ]]; then
    remote_dir=${BASH_REMATCH[1]}
    local_dir=$(map_remote_path "$remote_dir") || return 1
    mapped=${command_text//"$remote_dir"/"$local_dir"}
    mkdir -p -- "$local_dir"
    UU_PROXMOX_TASK_GUARD_DIR="$WORK_DIR/guards" bash -c "$mapped"
    return $?
  fi
  printf 'unexpected ssh fixture command\n' >&2
  return 97
}

single_check_result() { return "$1"; }
finish_partial_status() {
  local result=${1:-0}
  STATUS_MODEL_PARTIAL=true STATUS_MODEL_FINISH || result=$?
  return "$result"
}
record_remote_target_error() { printf 'unexpected remote target error: %s\n' "$*" >&2; return "${6:-1}"; }

remote_target_check 910 container node2 remote-test-node 2> "$WORK_DIR/remote-check.log"

[[ "$(<"$WORK_DIR/pct-state")" == stopped ]]
grep -Fqx 'pct start 910' "$WORK_DIR/events.log"
grep -Fqx 'pct shutdown 910' "$WORK_DIR/events.log"
grep -Fq 'REMOTE_TARGET_CHECK_PHASE target=910 phase=worker_start node=node2' "$WORK_DIR/remote-check.log"
grep -Fq 'REMOTE_TARGET_CHECK_PHASE target=910 phase=status_finish_end rc=0 error=0' "$WORK_DIR/remote-check.log"
grep -Fq 'REMOTE_TARGET_CHECK_PHASE target=910 phase=status_finish_controller_commit' "$WORK_DIR/remote-check.log"
if grep -Fq 'STATUS_MODEL_DIAGNOSTIC: command not found' "$WORK_DIR/remote-check.log"; then
  echo 'remote status finalizer did not load the diagnostic helper' >&2
  exit 1
fi
python3 - "$STATUS_MODEL_FILE" "$WORK_DIR/guards/target-910.json" <<'PY'
import json
import sys

status_path, guard_path = sys.argv[1:]
with open(status_path, encoding="utf-8") as source:
    payload = json.load(source)
record = next(item for item in payload["targets"] if item["id"] == "910")
assert record["check_status"] == "ok", record
assert record["package_checked_at"], record
assert record["package_mutation_in_progress"] is False, record
with open(guard_path, encoding="utf-8") as source:
    guard = json.load(source)
assert guard["verb"] == "shutdown", guard
assert guard["state"] == "task-completed", guard
assert guard["verification_state"] == "guest-stopped", guard
PY

# Reproduce UU-N.6's sequencing: a terminal missing-workspace reference is
# retired, then a targeted fresh check enters the real remote dispatcher. The
# prior start guard belongs to an earlier operation and must not shut down a
# guest that is running at this check's start.
recovery_unit=ultimate-updater-update-remote-node-2-910-legacy
printf 'target=910\nstatus_refresh=pending\n' > "$(remote_ref_file "$recovery_unit")"
mark_remote_status_refresh_retired "$recovery_unit" workspace_missing
grep -Fqx 'status_refresh=retired' "$(remote_ref_file "$recovery_unit")"
grep -Fqx 'status_refresh_reason=workspace_missing' "$(remote_ref_file "$recovery_unit")"

printf 'running\n' > "$WORK_DIR/pct-state"
: > "$WORK_DIR/events.log"
python3 - "$WORK_DIR/guards/target-910.json" <<'PY'
import json
import sys

path = sys.argv[1]
with open(path, encoding="utf-8") as source:
    guard = json.load(source)
guard.update({
    "operation_id": "uu-op-historical-stopped-start-910",
    "upid": "UPID:node2:00000002:00000002:00000002:vzstart:910:root@pam:",
    "task_type": "start",
    "verb": "start",
    "original_guest_state": "stopped",
    "verification_state": "guest-ready",
    "state": "task-completed",
    "exitstatus": "OK",
})
with open(path, "w", encoding="utf-8") as output:
    json.dump(guard, output)
    output.write("\n")
PY

remote_target_check 910 container node2 remote-test-node 2> "$WORK_DIR/recovered-remote-check.log"
[[ "$(<"$WORK_DIR/pct-state")" == running ]]
assert_no_shutdown() {
  local rc=0
  if grep -Fq 'pct shutdown 910' "$WORK_DIR/events.log"; then
    printf 'remote fresh check shut down an initially running LXC\n' >&2
    cat "$WORK_DIR/events.log" >&2
    return 1
  else
    rc=$?
  fi
  [[ "$rc" -eq 1 ]]
}
assert_no_shutdown
grep -Fq 'REMOTE_TARGET_CHECK_PHASE target=910 phase=worker_start node=node2' "$WORK_DIR/recovered-remote-check.log"
grep -Fq 'REMOTE_TARGET_CHECK_PHASE target=910 phase=status_finish_end rc=0 error=0' "$WORK_DIR/recovered-remote-check.log"
grep -Fq 'REMOTE_TARGET_CHECK_PHASE target=910 phase=status_finish_controller_commit' "$WORK_DIR/recovered-remote-check.log"
if grep -Fq 'STATUS_MODEL_DIAGNOSTIC: command not found' "$WORK_DIR/recovered-remote-check.log"; then
  echo 'remote recovered-check finalizer did not load the diagnostic helper' >&2
  exit 1
fi
python3 - "$STATUS_MODEL_FILE" "$WORK_DIR/guards/target-910.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    payload = json.load(source)
record = next(item for item in payload["targets"] if item["id"] == "910")
assert record["check_status"] == "ok", record
assert record["package_checked_at"], record
assert record["package_mutation_in_progress"] is False, record
with open(sys.argv[2], encoding="utf-8") as source:
    guard = json.load(source)
assert guard["original_guest_state"] == "stopped", guard
assert guard["verb"] == "start", guard
PY

printf 'remote recovery retirement and targeted fresh check preserve an initially running guest: PASS\n'
