#!/usr/bin/env bash
# Reproduce the mutation-window rejection and exercise the real guest update
# lifecycle ordering with local Proxmox/package/check fixtures only.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/local" "$WORK_DIR/temp"

extract_function() {
  local function_name=$1 source_file=$2 destination=$3
  awk -v name="$function_name" '
    $0 ~ ("^" name "[[:space:]]*\\(\\) \\{") { copy=1 }
    copy { print }
    copy && /^}/ { exit }
  ' "$source_file" >> "$destination"
}

extract_range() {
  local start=$1 end=$2 source_file=$3 destination=$4
  awk -v first="$start" -v last="$end" '
    index($0, first) == 1 { copy=1 }
    copy && index($0, last) == 1 { exit }
    copy { print }
  ' "$source_file" >> "$destination"
}

FUNCTIONS="$WORK_DIR/production-functions.sh"
: > "$FUNCTIONS"
extract_function MARK_PACKAGE_DATA_INVALIDATED "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function REQUIRE_PACKAGE_DATA_INVALIDATION "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function MARK_PACKAGE_DATA_MUTATION_COMPLETE "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function CLEAR_PACKAGE_MUTATION_RESERVATIONS "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function RECORD_UPDATE_RESULT "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function GUEST_LIFECYCLE_TARGET_OPERATION_ID "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function UPDATE_GUEST_TEMPLATE_PREFLIGHT "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function GUEST_LIFECYCLE_BEGIN "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function GUEST_LIFECYCLE_PROBE_OBSERVATION "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function GUEST_LIFECYCLE_PROBE_CLASSIFICATION "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function GUEST_LIFECYCLE_PROBE_TRANSPORT "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function GUEST_LIFECYCLE_PROBE_MARKER "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function GUEST_LIFECYCLE_SET_FAILURE_CLASS "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function GUEST_LIFECYCLE_ASSERT_OPERATIONAL "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function GUEST_LIFECYCLE_ABORT_UPDATE "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function GUEST_LIFECYCLE_MUTATION_GUARD "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function GUEST_LIFECYCLE_MAY_RESTORE_STOPPED "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function RUN_APT_MUTATION "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function GUEST_APT_MUTATION_COMPLETION_UNVERIFIED "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function APT_CLEANING_FAILED "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function RUN_APT_CLEANING_STEP "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_range 'CAPTURE_POST_UPDATE_STATUS() {' 'CONTAINER_BACKUP () {' "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function UPDATE_CHECK "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_function PROXMOX_GUEST_WAIT_READY "$ROOT_DIR/target-runtime.sh" "$FUNCTIONS"
extract_range 'CONTAINER_UPDATE_START () {' '# Container Update' "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_range 'UPDATE_CONTAINER () {' '############################' "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_range 'VM_UPDATE_START () {' 'UPDATE_VM () {' "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_range 'UPDATE_VM () {' '# Reuse the same Windows PowerShell/WUA lifecycle' "$ROOT_DIR/update.sh" "$FUNCTIONS"
extract_range 'UPDATE_VM_QEMU () {' 'UPDATE_VM_QEMU_WINDOWS () {' "$ROOT_DIR/update.sh" "$FUNCTIONS"

cat > "$WORK_DIR/check-updates.sh" <<'CHECK'
#!/usr/bin/env bash
set -euo pipefail
kind=${1##*-}
target=${2:-${1##*-}}
case "$1" in
  -u) kind=$2; target=$3 ;;
esac
case "$kind" in ccontainer) target_type=lxc ;; cvm) target_type=vm ;; *) exit 64 ;; esac
active=$(python3 - "$STATUS_MODEL_FILE" "$target" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as source:
    records = json.load(source)["targets"]
matches = [row for row in records if str(row.get("id")) == sys.argv[2]]
print(str(matches[0].get("package_mutation_in_progress", False)).lower() if len(matches) == 1 else "missing")
PY
)
printf 'check target=%s kind=%s mutation_active=%s\n' "$target" "$kind" "$active" >> "$CHECK_LOG"
if [[ "${CHECK_RC:-0}" -ne 0 ]]; then exit "$CHECK_RC"; fi
. "$STATUS_MODEL_SCRIPT"
STATUS_MODEL_INIT
STATUS_MODEL_CAPTURE_TARGET_GENERATION "$target"
STATUS_MODEL_RECORD "$target" "$target_type" local true Debian apt 1 false updates_available \
  "" "" "$STATUS_MODEL_NODE" fixture 0 1 "" now false \
  "$STATUS_MODEL_CHECK_GENERATION" "$STATUS_MODEL_CHECK_STARTED_DURING_MUTATION" \
  "$STATUS_MODEL_CHECK_OPERATION_ID"
STATUS_MODEL_FINISH
printf 'Available Updates: 1\n'
CHECK
chmod 750 "$WORK_DIR/check-updates.sh"

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$1
WORK_DIR=$2
TARGET_KIND=$3
LIFECYCLE=$4
CHECK_RC=${5:-0}
VM_TRANSPORT=${6:-qga}
API_ACTION=${7:-update}
SINGLE_MODE=${8:-true}
BACKUP_FAILURE_LIFECYCLE=${9:-false}
LIFECYCLE_FAILURE_POINT=${10:-none}
LOCAL_FILES="$WORK_DIR/local"
TEMP_STATE_DIR="$WORK_DIR/temp"
CHECK_OUTPUT_FILE="$LOCAL_FILES/check-output"
MAIL_OUTPUT_FILE="$LOCAL_FILES/mail-output"
CHECK_SCRIPT="$LOCAL_FILES/check-updates.sh"
STATUS_MODEL_SCRIPT="$ROOT_DIR/status-model.sh"
STATUS_MODEL_FILE="$LOCAL_FILES/status.json"
STATUS_MODEL_RECORD_FILE="$WORK_DIR/check.records"
STATUS_MODEL_GENERATION_FILE="$WORK_DIR/generations.json"
STATUS_MODEL_DIAGNOSTICS_FILE="$WORK_DIR/diagnostics"
STATUS_MODEL_NODE=node1
CHECK_LOG="$WORK_DIR/check.log"
EVENTS="$WORK_DIR/events"
UU_CLUSTER_RESOURCES_JSON='{}'
UU_API_ACTION=$API_ACTION
UU_API_EXPECTED_TARGET_ID=guest:110
UU_API_EXPECTED_TARGET_KIND="$TARGET_KIND"
UU_API_EXPECTED_TARGET_NODE=node1
UU_API_EXPECTED_TARGET_LOCAL=true
UPDATE_FAILURE=false UPDATE_WARNING=false UPDATE_WARNING_REAL=false
UPDATE_RESULT_RECORDED=false UPDATE_RESULT_TARGET=""
UPDATE_POST_CHECK_PENDING_TARGET="" POST_UPDATE_STATUS_CAPTURE_RC=0
SAFETY_FAILURE=false ERROR_CODE="" ERROR_MSG=""
GUEST_LIFECYCLE_TARGET="" GUEST_LIFECYCLE_KIND="" GUEST_LIFECYCLE_ORIGINAL_STATE=""
GUEST_LIFECYCLE_STARTED_BY_JOB=false GUEST_LIFECYCLE_BOOT_MARKER=""
GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART=false GUEST_LIFECYCLE_ERROR=""
GUEST_LIFECYCLE_ABORTED_TARGET=""
PROXMOX_GUEST_TEMPLATE_CLASSIFY() {
  PROXMOX_GUEST_TEMPLATE_STATE=normal PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=''
  return 0
}
PROXMOX_GUEST_TEMPLATE_REQUIRE_NORMAL() {
  PROXMOX_GUEST_TEMPLATE_STATE=normal PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=''
  return 0
}
RECORD_INTENTIONAL_SKIP() { return 0; }
SINGLE_UPDATE=$SINGLE_MODE ONLY=110 EXCLUDED=""
[[ "$SINGLE_UPDATE" == true ]] || ONLY=""
STOPPED_CONTAINER=true RUNNING_CONTAINER=true STOPPED_VM=true RUNNING_VM=true
USE_INTERNAL_TARGET_SELECTION=false
WELCOME_SCREEN=${WELCOME_SCREEN:-true}
WILL_STOP=false START_WAITING=false CHECK_DIST=false
SNAPSHOT=false BACKUP=false BACKUP_LXC_MP=false
INCLUDE_PHASED_UPDATES=false DPKG_OPTIONS_STRING="" UNIFI=""
APT_DPKG_LOCK_TIMEOUT=60 APT_INDEX_REFRESH_TIMEOUT=120
FREEBSD_UPDATES=false WINDOWS_UPDATE_ENABLED=false
EXTRA_GLOBAL=false EXTRA_IN_HEADLESS=false
PIHOLE=false IOBROKER=false PTERODACTYL=false OCTOPRINT=false DOCKER_COMPOSE=false
INCLUDE_HELPER_SCRIPTS=false PACMAN_ENVIRONMENT=""
IP=fixture.invalid USER=root SSH_VM_PORT=22 UPDATE_USER=""
VM_DIST_UPGRADE=false
declare -A UPDATE_TARGET_APT_CLEANING_FAILURE_STEP=()
declare -A UPDATE_TARGET_APT_CLEANING_FAILURE_RC=()
declare -A UPDATE_TARGET_APT_CLEANING_FAILURE_MESSAGE=()
declare -A UPDATE_TARGET_APT_MUTATION_UNVERIFIED=()
UPDATE_ACTIVE_APT_MUTATION_KEY=""
export LOCAL_FILES TEMP_STATE_DIR STATUS_MODEL_SCRIPT STATUS_MODEL_FILE
export STATUS_MODEL_RECORD_FILE STATUS_MODEL_GENERATION_FILE STATUS_MODEL_DIAGNOSTICS_FILE
export STATUS_MODEL_NODE CHECK_LOG EVENTS CHECK_SCRIPT CHECK_RC

mkdir -p "$LOCAL_FILES" "$TEMP_STATE_DIR/temp"
cp "$ROOT_DIR/status-model.sh" "$LOCAL_FILES/status-model.sh"
cp "$WORK_DIR/check-updates.sh" "$LOCAL_FILES/check-updates.sh"
cat > "$STATUS_MODEL_FILE" <<'JSON'
{"schema_version":1,"generated_at":"2026-12-08T00:00:00Z","targets":[
 {"id":"110","type":"lxc","node":"node1","name":"git-repo","os":"Debian","transport":"pct","reachable":true,"check_status":"updates_available","updates":{"available":76},"normal_updates":70,"security_updates":6,"reboot_required":false,"last_check":"2026-12-07T10:00:00Z","package_checked_at":"2026-12-07T10:00:00Z","package_mutation_generation":0,"package_mutation_in_progress":false,"package_data_invalidated":false,"last_update":{"status":"unknown","timestamp":null}}
]}
JSON
if [[ "$TARGET_KIND" == vm ]]; then
  sed -i 's/"type":"lxc"/"type":"vm"/' "$STATUS_MODEL_FILE"
fi
: > "$CHECK_LOG"
: > "$EVENTS"
: > "$LOCAL_FILES/check-output"
declare -A UPDATE_PENDING_BEFORE=([110]=76)
declare -a PACKAGE_MUTATION_TARGETS=()
declare -A PACKAGE_MUTATION_KEYS=()
declare -A PACKAGE_MUTATION_OPERATIONS=()

source "$STATUS_MODEL_SCRIPT"
source "$ROOT_DIR/cluster-target.sh"
source "$WORK_DIR/production-functions.sh"

cluster_target_resolve() {
  CLUSTER_TARGET_KIND=container
  [[ "$TARGET_KIND" == vm ]] && CLUSTER_TARGET_KIND=vm
  CLUSTER_TARGET_NODE=node1
  CLUSTER_TARGET_LOCAL=true
  return 0
}
cluster_target_owner_ready() { CLUSTER_TARGET_OWNER_DIAGNOSTIC=verified; return 0; }
CAPTURE_UPDATE_PENDING_BEFORE() { :; }
CAPTURE_STARTED_GUEST_UPDATE_PENDING_BEFORE() { UU_UPDATE_PENDING_BEFORE_TARGET=110; UU_UPDATE_PENDING_BEFORE=76; return 0; }
UPDATE_TARGET_CAPABILITY_GUARD() { return 0; }
API_UPDATE_TARGET_IDENTITY_GUARD() { printf 'api-identity-guard %s %s\n' "$*" >> "$EVENTS"; return 0; }
API_UPDATE_REJECT_UNSAFE_SCRIPT_PATH() { printf 'api-script-guard %s\n' "$*" >> "$EVENTS"; return 0; }
guest_id_matches() { [[ " $1 " == *" $2 "* ]]; }
ERROR() {
  UPDATE_FAILURE=true
  printf 'error code=%s message=%s\n' "$ERROR_CODE" "$ERROR_MSG" >> "$EVENTS"
  if [[ -n "${ID:-}" && "${GUEST_LIFECYCLE_ABORTED_TARGET:-}" == "${ID:-}" ]]; then
    RECORD_UPDATE_RESULT "$ID" failed "${ERROR_CODE:-1}" "" "" "" \
      "${GUEST_LIFECYCLE_FAILURE_CODE:-LIFECYCLE_STATE_UNVERIFIED}" \
      "${GUEST_LIFECYCLE_ERROR:-lifecycle_unverified}" || true
  elif [[ -n "${ID:-}" ]]; then
    RECORD_UPDATE_RESULT "$ID" failed "${ERROR_CODE:-1}" || true
  fi
  return 0
}
GUEST_LIFECYCLE_PROBE() {
  local kind=$1 target=$2 state=${FIXTURE_LIFECYCLE_STATE:-ready}
  if [[ "$state" == unsafe ]]; then
    printf 'UU_GUEST_PROBE_CLASS|unsafe\nUU_GUEST_TRANSPORT|%s\nUU_GUEST_UNSAFE|systemd|shutdown.target-active\n' \
      "$([[ "$kind" == vm ]] && printf qga || printf pct)"
    return 41
  elif [[ "$state" == probe-failed ]]; then
    printf 'UU_GUEST_PROBE_CLASS|unverified\nUU_GUEST_TRANSPORT|%s\nUU_GUEST_UNKNOWN|systemd|probe_unavailable\n' \
      "$([[ "$kind" == vm ]] && printf qga || printf pct)"
    return 44
  elif [[ "$state" == marker-missing ]]; then
    printf 'UU_GUEST_PROBE_CLASS|ready\nUU_GUEST_TRANSPORT|%s\nUU_GUEST_READY|systemd|\n' \
      "$([[ "$kind" == vm ]] && printf qga || printf pct)"
    return 0
  fi
  printf 'UU_GUEST_PROBE_CLASS|ready\nUU_GUEST_TRANSPORT|%s\nUU_GUEST_READY|systemd|%s\n' \
    "$([[ "$kind" == vm ]] && printf '%s' "${VM_TRANSPORT:-qga}" || printf pct)" \
    "${FIXTURE_BOOT_MARKER:-fixture-boot}"
}
PROXMOX_TASK_GUARD_RECONCILE() {
  printf 'task-guard-reconcile kind=%s target=%s operation=%s owner=%s marker=%s\n' \
    "$1" "$2" "${3:-}" "${4:-}" "${5:-}" >> "$EVENTS"
  if [[ "${LIFECYCLE_FAILURE_POINT:-none}" == task-reconcile ]]; then
    PROXMOX_TASK_LAST_DIAGNOSTIC=active_mutation_operation_mismatch
    return 1
  fi
  PROXMOX_TASK_LAST_DIAGNOSTIC=guest_ready
  return 0
}
UPDATE_GUEST_INTERNET_RETRY() { return 0; }
CONTAINER_BACKUP() {
  printf 'lxc-backup-gate\n' >> "$EVENTS"
  if [[ "$BACKUP_FAILURE_LIFECYCLE" == true ]]; then
    printf 'backup-failed\n' >> "$EVENTS"
    FIXTURE_LIFECYCLE_STATE=unsafe
    return "${BACKUP_FAILURE_RETURN:-0}"
  fi
  return 0
}
VM_BACKUP() { printf 'vm-backup-gate\n' >> "$EVENTS"; return 0; }
SCRIPT_ONLY_ENABLED() { return 1; }
EFFECTIVE_HEADLESS() { return 0; }
APT_FRONTEND_PREFIX() { :; }
DPKG_REPAIR_PREPARE() { printf 'dpkg-preflight %s\n' "$*" >> "$EVENTS"; return 0; }
EXTRAS() { printf 'extras\n' >> "$EVENTS"; return 0; }
RUN_GUEST_EXTRA_UPDATES() { EXTRAS; }
TRIM_FILESYSTEM() { printf 'trim\n' >> "$EVENTS"; return 0; }
UPDATE_STEP_OUTPUT=""
RUN_UPDATE_COMMAND() {
  printf 'package-command %s\n' "$*" >> "$EVENTS"
  if [[ "${FAIL_PACKAGE_COMMAND:-false}" == true && "$*" == *dist-upgrade* ]]; then
    UPDATE_STEP_OUTPUT='fixture package failure'
    return 28
  fi
  return 0
}
RUN_QEMU_COMMAND() { printf 'qga-command %s\n' "$*" >> "$EVENTS"; QEMU_EXEC_OUTPUT=""; return 0; }
RUN_QEMU_DURABLE() { printf 'qga-durable %s\n' "$*" >> "$EVENTS"; QEMU_EXEC_OUTPUT=""; return 0; }
VM_REFRESH_PENDING_BEFORE() { UU_UPDATE_PENDING_BEFORE_TARGET=110; UU_UPDATE_PENDING_BEFORE=76; UPDATE_PENDING_BEFORE[110]=76; return 0; }
VM_APT_UPGRADE_VERB() { printf upgrade; }
WAIT_FOR_QGA() { return 0; }
CHECK_QGA_EXEC() { return 0; }
QGA_CONFIG_ENABLED() { [[ "$VM_TRANSPORT" == qga ]]; }
VM_IS_WINDOWS() { return 1; }
INTERNAL_SSH_TARGET_STATE() { [[ "$VM_TRANSPORT" == ssh ]]; }
INTERNAL_SSH_RESOLVE_VM() {
  INTERNAL_SSH_ENABLED=true
  INTERNAL_SSH_HOST=fixture.invalid
  INTERNAL_SSH_USER=root
  INTERNAL_SSH_PORT=22
  return 0
}
INTERNAL_SSH_USE_IDENTITY() { :; }
RUN_SSH_COMMAND() { return 0; }
AUTO_REBOOT_GUEST() { printf 'auto-reboot %s\n' "$*" >> "$EVENTS"; return 0; }
WAIT_FOR_BOOTUP_LXC() { return 0; }
sleep() { :; }
RESTORE_STOPPED_LXC() { LXC_STATE='status: stopped'; printf 'lxc-restored-stopped\n' >> "$EVENTS"; return 0; }
RESTORE_STOPPED_VM() { VM_STATE='status: stopped'; printf 'vm-restored-stopped\n' >> "$EVENTS"; return 0; }
RUN_PROXMOX_COMMAND() {
  printf 'proxmox %s\n' "$*" >> "$EVENTS"
  if [[ "$1 $2" == 'pct start' ]]; then LXC_STATE='status: running'; fi
  if [[ "$1 $2" == 'qm start' ]]; then VM_STATE='status: running'; fi
  return 0
}
RUNNING_CONTAINER=true
RUNNING_VM=true
STOPPED_CONTAINER=true
STOPPED_VM=true
LXC_STATE='status: running'
VM_STATE='status: running'
pct() {
  case "$1" in
    list) printf 'VMID Status\n110 %s\n' "${LXC_STATE#status: }" ;;
    status) printf '%s\n' "$LXC_STATE" ;;
    config) printf 'ostype: debian\n' ;;
    exec)
      target=$2; shift 2
      case "$*" in
        *'grep -rnw /etc/apt -e unifi'*) return 1 ;;
        *hostname*) printf 'git-repo\n' ;;
      esac
      return 0
      ;;
  esac
}
qm() {
  case "$1" in
    list) printf 'VMID NAME STATUS\n110 fixture %s\n' "${VM_STATE#status: }" ;;
    status) printf '%s\n' "$VM_STATE" ;;
    config) printf 'ostype: l26\nname: fixture\n' ;;
    guest)
      printf 'kernel-version: Linux\nname: Debian GNU/Linux\n'
      ;;
  esac
}
ssh() {
  case "$*" in
    *'uname -s'*) printf 'Linux\n' ;;
    *'uname -v'*) printf 'fixture-kernel\n' ;;
    *hostnamectl*) printf ' System: Debian GNU/Linux\n' ;;
    *) return 0 ;;
  esac
}

case "$TARGET_KIND" in
  lxc)
    if [[ "$LIFECYCLE" == stopped ]]; then
      LXC_STATE='status: stopped'; RUNNING_CONTAINER=false
    fi
    if [[ "$LIFECYCLE" == running ]]; then LXC_STATE='status: running'; fi
    if [[ "$LIFECYCLE" == stopped ]]; then
      # Start/stop are mocked; a guest update itself still exercises the real
      # production UPDATE_CONTAINER body and outer reservation/finalization.
      :
    fi
    if [[ "$BACKUP_FAILURE_LIFECYCLE" == true ]]; then
      set +e
      CONTAINER_UPDATE_START
      set -e
    elif [[ "$LIFECYCLE_FAILURE_POINT" != none ]]; then
      case "$LIFECYCLE_FAILURE_POINT" in
        probe-failed) FIXTURE_LIFECYCLE_STATE=probe-failed ;;
        marker-missing) FIXTURE_LIFECYCLE_STATE=marker-missing ;;
      esac
      set +e
      CONTAINER_UPDATE_START
      set -e
    else
      CONTAINER_UPDATE_START
    fi
    ;;
  vm)
    if [[ "$LIFECYCLE" == stopped ]]; then
      VM_STATE='status: stopped'; RUNNING_VM=false
    fi
    if [[ "$LIFECYCLE" == stopped ]]; then :; fi
    VM_UPDATE_START
    ;;
esac
if [[ "$TARGET_KIND" == lxc && "$CHECK_RC" -eq 0 ]]; then
  reconcile_line=$(grep -n 'task-guard-reconcile kind=lxc target=110' "$EVENTS" | head -n1 | cut -d: -f1)
  backup_line=$(grep -n '^lxc-backup-gate$' "$EVENTS" | head -n1 | cut -d: -f1)
  [[ -n "$reconcile_line" && -n "$backup_line" && "$reconcile_line" -lt "$backup_line" ]]
  expected_operation="${UPDATE_PENDING_BEFORE_OPERATION_ID[110]-}"
  [[ -n "$expected_operation" ]]
  grep -Fqx "task-guard-reconcile kind=lxc target=110 operation=$expected_operation owner=node1 marker=fixture-boot" "$EVENTS"
  if [[ "$LIFECYCLE" == stopped ]]; then
    start_line=$(grep -n '^proxmox pct start 110$' "$EVENTS" | head -n1 | cut -d: -f1)
    [[ -n "$start_line" && "$start_line" -lt "$reconcile_line" ]]
  fi
fi
printf 'update-failure=%s\n' "$UPDATE_FAILURE" >> "$EVENTS"

if [[ "$CHECK_RC" -eq 0 ]]; then
  if [[ "$LIFECYCLE_FAILURE_POINT" != none ]]; then
    [[ "$TARGET_KIND" == lxc && "$LIFECYCLE" == stopped ]]
    [[ "$UPDATE_FAILURE" == true ]]
    ! grep -Eq '^(package-command|qga-command|qga-durable|extras|trim)' "$EVENTS"
    ! grep -Fq 'check target=110 ' "$CHECK_LOG"
    python3 - "$STATUS_MODEL_FILE" "$LIFECYCLE_FAILURE_POINT" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    record = next(row for row in json.load(source)["targets"] if row["id"] == "110")
assert record["last_update"]["status"] == "failed"
message = record["last_update"]["lifecycle_error"]["message"]
expected = {
    "task-reconcile": "initial_proxmox_task_reconciliation_unverified:active_mutation_operation_mismatch",
    "probe-failed": "initial_probe_failed:44;original=stopped;observed=unknown:systemd:probe_unavailable",
    "marker-missing": "boot_marker_missing",
}[sys.argv[2]]
assert message == expected, (message, expected)
PY
    exit 0
  fi
  if [[ "$BACKUP_FAILURE_LIFECYCLE" == true ]]; then
    [[ "$UPDATE_FAILURE" == true ]]
    python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    record = next(row for row in json.load(source)["targets"] if row["id"] == "110")
assert record["package_mutation_in_progress"] is False
assert record["package_data_invalidated"] is True
PY
    grep -Fq 'Critical guest lifecycle failure' "$WORK_DIR/harness-output"
    grep -Fq 'Manual intervention is required to verify or restore the guest' "$WORK_DIR/harness-output"
    ! grep -Eq '^(package-command|qga-command|qga-durable|extras|trim)' "$EVENTS"
    python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    record = next(row for row in json.load(source)["targets"] if row["id"] == "110")
assert record["last_update"]["status"] == "failed"
assert record["last_update"]["lifecycle_error"]["code"] == "LIFECYCLE_UNSAFE_STATE"
message = record["last_update"]["lifecycle_error"]["message"]
assert "original=running" in message, message
assert "observed=unsafe:systemd:shutdown.target-active" in message, message
assert record["error"] == record["last_update"]["lifecycle_error"]
PY
    notification=$(STATUS_MODEL_RENDER_NOTIFICATION "$STATUS_MODEL_FILE" update)
    grep -Fq 'original=running;observed=unsafe:systemd:shutdown.target-active' <<< "$notification" || {
      printf 'lifecycle failure was missing from update notification: %s\n' "$notification" >&2
      exit 1
    }
    exit 0
  fi
  [[ "$(grep -c '^check target=110 ' "$CHECK_LOG")" -eq 1 ]]
  grep -Fxq 'check target=110 kind=ccontainer mutation_active=false' "$CHECK_LOG" 2>/dev/null ||
    grep -Fxq 'check target=110 kind=cvm mutation_active=false' "$CHECK_LOG"
  python3 - "$STATUS_MODEL_FILE" "$TARGET_KIND" <<'PY'
import json
import sys
kind = sys.argv[2]
target_type = "lxc" if kind == "lxc" else "vm"
with open(sys.argv[1], encoding="utf-8") as source:
    rows = json.load(source)["targets"]
record = next(row for row in rows if row.get("id") == "110")
assert record["type"] == target_type
assert record["package_mutation_in_progress"] is False
assert record["package_data_invalidated"] is False
assert record["updates"]["available"] == 1
assert record["normal_updates"] == 0
assert record["security_updates"] == 1
assert record["last_update"]["status"] == "success"
assert record["last_update"]["exit_code"] == 0
assert record["package_checked_at"]
PY
  [[ "$UPDATE_FAILURE" == false ]]
  [[ "$UPDATE_RESULT_RECORDED" == true ]]
  if [[ -n "$API_ACTION" ]]; then
    grep -Fq 'api-identity-guard 110' "$EVENTS"
  else
    ! grep -Fq 'api-identity-guard 110' "$EVENTS"
  fi
  grep -Fq 'package-command' "$EVENTS" || grep -Fq 'qga-command' "$EVENTS"
  grep -Fq 'mutation_active=false' "$CHECK_LOG"
  if [[ "$WELCOME_SCREEN" == true ]]; then
    grep -Fxq 'Available Updates: 1' "$LOCAL_FILES/check-output"
  else
    ! grep -Fq 'Available Updates: 1' "$LOCAL_FILES/check-output"
  fi
else
  [[ "$(grep -c '^check target=110 ' "$CHECK_LOG")" -eq 1 ]]
  [[ "$UPDATE_FAILURE" != true ]]
  grep -Fq 'POST_UPDATE_STATUS_REFRESH_FAILED target=110 exit_code=17' "$WORK_DIR/harness-output" || true
fi
HARNESS
chmod 750 "$WORK_DIR/harness.sh"

cat > "$WORK_DIR/legacy-repro.sh" <<'LEGACY'
#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR=$1 WORK_DIR=$2
LOCAL_FILES="$WORK_DIR/local" TEMP_STATE_DIR="$WORK_DIR/temp"
STATUS_MODEL_SCRIPT="$ROOT_DIR/status-model.sh" STATUS_MODEL_FILE="$WORK_DIR/status.json"
STATUS_MODEL_RECORD_FILE="$WORK_DIR/legacy.records" STATUS_MODEL_GENERATION_FILE="$WORK_DIR/legacy-generation.json"
STATUS_MODEL_DIAGNOSTICS_FILE="$WORK_DIR/legacy-diagnostics" STATUS_MODEL_NODE=node1
CHECK_LOG="$WORK_DIR/legacy-check.log" CHECK_SCRIPT="$LOCAL_FILES/check-updates.sh"
CHECK_OUTPUT_FILE="$LOCAL_FILES/check-output"
WELCOME_SCREEN=true CHOST=false CCONTAINER=true CVM=false CONTAINER=110 VM=""
UU_CLUSTER_RESOURCES_JSON='{}'
UPDATE_FAILURE=false UPDATE_WARNING=false UPDATE_RESULT_RECORDED=false
declare -A UPDATE_PENDING_BEFORE=([110]=76) PACKAGE_MUTATION_OPERATIONS=()
declare -a PACKAGE_MUTATION_TARGETS=()
declare -A PACKAGE_MUTATION_KEYS=()
export LOCAL_FILES TEMP_STATE_DIR STATUS_MODEL_SCRIPT STATUS_MODEL_FILE STATUS_MODEL_RECORD_FILE
export STATUS_MODEL_GENERATION_FILE STATUS_MODEL_DIAGNOSTICS_FILE STATUS_MODEL_NODE CHECK_LOG
cat > "$STATUS_MODEL_FILE" <<'JSON'
{"schema_version":1,"generated_at":"2026-12-08T00:00:00Z","targets":[
 {"id":"110","type":"lxc","node":"node1","name":"git-repo","os":"Debian","transport":"pct","reachable":true,"check_status":"updates_available","updates":{"available":76},"normal_updates":70,"security_updates":6,"reboot_required":false,"last_check":"2026-12-07T10:00:00Z","package_checked_at":"2026-12-07T10:00:00Z","package_mutation_generation":0,"package_mutation_in_progress":false,"package_data_invalidated":false,"last_update":{"status":"unknown","timestamp":null}}
]}
JSON
touch "$CHECK_OUTPUT_FILE"
source "$STATUS_MODEL_SCRIPT"
source "$ROOT_DIR/cluster-target.sh"
source "$WORK_DIR/production-functions.sh"
cluster_target_resolve() { CLUSTER_TARGET_KIND=container; CLUSTER_TARGET_NODE=node1; CLUSTER_TARGET_LOCAL=true; }
cluster_target_owner_ready() { CLUSTER_TARGET_OWNER_DIAGNOSTIC=verified; return 0; }
CAPTURE_UPDATE_PENDING_BEFORE() { :; }
MARK_PACKAGE_DATA_INVALIDATED 110 lxc
set +e
UPDATE_CHECK >"$WORK_DIR/legacy-output" 2>&1
check_rc=$?
set -e
[[ "$check_rc" -eq 3 ]] || {
  cat "$WORK_DIR/legacy-output" >&2
  printf 'legacy mutation-window check returned %s instead of 3\n' "$check_rc" >&2
  exit 1
}
[[ "$UPDATE_FAILURE" == true ]]
grep -Fq 'PACKAGE_STATUS_REJECTED target=110 reason=' "$WORK_DIR/legacy-output"
grep -Fxq 'check target=110 kind=ccontainer mutation_active=true' "$CHECK_LOG" || {
  cat "$WORK_DIR/legacy-output" >&2
  cat "$CHECK_LOG" >&2
  exit 1
}
LEGACY
chmod 750 "$WORK_DIR/legacy-repro.sh"
cp "$WORK_DIR/check-updates.sh" "$WORK_DIR/local/check-updates.sh"

# The old production UPDATE_CHECK is reproduced against the real status model:
# while the actual mutation reservation is active, its package observation is
# rejected and propagates into UPDATE_FAILURE.
if [[ "${DEBUG_TEST:-false}" == true ]]; then
  bash -x "$WORK_DIR/legacy-repro.sh" "$ROOT_DIR" "$WORK_DIR"
else
  "$WORK_DIR/legacy-repro.sh" "$ROOT_DIR" "$WORK_DIR"
fi

run_case() {
  local kind=$1 lifecycle=$2 welcome=$3 check_rc=${4:-0} fail_package=${5:-false}
  local transport=${6:-qga} api_action=${7:-update} single_mode=${8:-true}
  local backup_failure=${9:-false} lifecycle_failure_point=${10:-none}
  local case_dir="$WORK_DIR/${kind}-${lifecycle}-${welcome}-${check_rc}-${fail_package}-${transport}-${api_action:-cli}-${single_mode}-${backup_failure}-${lifecycle_failure_point}"
  mkdir -p "$case_dir/local" "$case_dir/temp"
  cp "$WORK_DIR/check-updates.sh" "$case_dir/check-updates.sh"
  cp "$FUNCTIONS" "$case_dir/production-functions.sh"
  # The runner sources production functions by path; keep all fixture outputs
  # scoped to this case while sharing only immutable source extracts.
  sed "s|WORK_DIR=\$2|WORK_DIR=$case_dir|" "$WORK_DIR/harness.sh" > "$case_dir/harness.sh"
  chmod 750 "$case_dir/harness.sh"
  set +e
    WELCOME_SCREEN="$welcome" FAIL_PACKAGE_COMMAND="$fail_package" \
    BACKUP_FAILURE_RETURN="${BACKUP_FAILURE_RETURN:-0}" \
    LIFECYCLE_FAILURE_POINT="$lifecycle_failure_point" \
    bash "$case_dir/harness.sh" "$ROOT_DIR" "$case_dir" "$kind" "$lifecycle" "$check_rc" \
      "$transport" "$api_action" "$single_mode" "$backup_failure" "$lifecycle_failure_point" \
    >"$case_dir/harness-output" 2>&1
  rc=$?
  set -e
  if [[ "$lifecycle_failure_point" != none ]]; then
    [[ "$rc" -ne 0 ]] || { cat "$case_dir/harness-output" >&2; return 1; }
  elif [[ "$backup_failure" == true ]]; then
    [[ "$rc" -ne 0 ]] || { cat "$case_dir/harness-output" >&2; return 1; }
  elif [[ "$check_rc" -eq 0 && "$fail_package" == false ]]; then
    [[ "$rc" -eq 0 ]] || {
      cat "$case_dir/harness-output" >&2
      cat "$case_dir/events" >&2
      return 1
    }
  fi
  if [[ "$check_rc" -ne 0 ]]; then
    grep -Fq "POST_UPDATE_STATUS_REFRESH_FAILED target=110 exit_code=$check_rc" "$case_dir/harness-output"
    python3 - "$case_dir/local/status.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    record = next(row for row in json.load(source)["targets"] if row["id"] == "110")
assert record["last_update"]["status"] == "completed_with_warnings"
assert record["last_update"]["exit_code"] == 0
PY
  fi
  if [[ "$fail_package" == true ]]; then
    python3 - "$case_dir/local/status.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    record = next(row for row in json.load(source)["targets"] if row["id"] == "110")
assert record["last_update"]["status"] == "failed"
assert record["package_data_invalidated"] is False
PY
    grep -Fxq 'update-failure=true' "$case_dir/events"
    [[ "$(grep -c '^check target=110 ' "$case_dir/check.log")" -eq 1 ]]
    grep -Fxq 'check target=110 kind=ccontainer mutation_active=false' "$case_dir/check.log"
  fi
  if [[ "$welcome" == false ]]; then
    if grep -Fq 'Check Status for Welcome-Screen' "$case_dir/harness-output"; then
      printf 'Welcome-Screen check ran while disabled\n' >&2
      return 1
    fi
  fi
}

run_case lxc running true
run_case lxc running false
run_case lxc stopped true
run_case vm running true
run_case vm stopped false
run_case vm running true 0 false ssh
run_case lxc running false 0 false qga "" true
run_case lxc running false 0 false qga update false
run_case lxc stopped true 0 false qga update false false task-reconcile
run_case lxc stopped true 0 false qga update false false probe-failed
run_case lxc stopped true 0 false qga update false false marker-missing
run_case lxc running true 17 false
run_case lxc running true 0 true
BACKUP_FAILURE_RETURN=0 run_case lxc running true 0 false qga update true true
BACKUP_FAILURE_RETURN=1 run_case lxc running true 0 false qga update true true

# A reservation-completion failure must not trigger the post-check. This is a
# local safety fixture around the production finalizer; it never touches a
# guest, package manager, or status file outside this temporary directory.
cat > "$WORK_DIR/finalizer-guard.sh" <<'GUARD'
set -euo pipefail
declare -A UPDATE_TARGET_APT_MUTATION_UNVERIFIED=()
declare -A UPDATE_TARGET_APT_CLEANING_FAILURE_STEP=()
declare -A UPDATE_TARGET_APT_CLEANING_FAILURE_RC=()
declare -A UPDATE_TARGET_APT_CLEANING_FAILURE_MESSAGE=()
UPDATE_ACTIVE_APT_MUTATION_KEY=""
source "$1"
UPDATE_POST_CHECK_PENDING_TARGET=110
UPDATE_FAILURE=false
CAPTURE_POST_UPDATE_STATUS() { printf called > "$2"; }
POST_UPDATE_STATUS_CAPTURE_RC=0
if FINALIZE_GUEST_POST_UPDATE_STATUS 110 ccontainer false 2>"$3"; then exit 1; fi
[[ "$UPDATE_FAILURE" == true ]]
[[ ! -e "$2" ]]
grep -Fq 'reservation could not be completed' "$3"
GUARD
bash "$WORK_DIR/finalizer-guard.sh" "$FUNCTIONS" "$WORK_DIR/should-not-check" "$WORK_DIR/guard-error"

echo 'guest post-update check ordering and mutation-window regression: PASS'
