#!/usr/bin/env bash
set -euo pipefail
trap 'rc=$?; printf "test failure at line %s (exit %s): %s\\n" "$LINENO" "$rc" "$BASH_COMMAND" >&2' ERR

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin" "$WORK_DIR/runtime"
CALLS="$WORK_DIR/calls"
export CALLS
: > "$CALLS"

cat > "$WORK_DIR/bin/qm" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  config)
    case "${FIXTURE_QM_CONFIG_MODE:-normal}" in
      template) printf 'cores: 2\ntemplate: 1\n' ;;
      template-tagged) printf 'cores: 2\ntags: gold;template\ntemplate: 1\n' ;;
      normal) printf 'cores: 2\ntemplate: 0\n' ;;
      missing) printf 'cores: 2\n' ;;
      description) printf 'cores: 2\ndescription: template: 1\n' ;;
      continuation) printf 'cores: 2\ndescription: first line\n template: 1\n' ;;
      name) printf 'cores: 2\nname: template\n' ;;
      tags) printf 'cores: 2\ntags: template;gold\n' ;;
      other-field) printf 'cores: 2\nagent: enabled=1,template: 1\n' ;;
      snapshot) printf 'cores: 2\n[snapshot-before]\ntemplate: 1\n' ;;
      duplicate) printf 'cores: 2\ntemplate: 0\ntemplate: 1\n' ;;
      invalid) printf 'cores: 2\ntemplate: yes\n' ;;
      empty) : ;;
      failed) printf 'configuration unavailable\n' >&2; exit 7 ;;
    esac
    ;;
  list) printf 'VMID NAME STATUS\n123       template-name stopped\n' ;;
  status) printf 'status: %s\n' "${FIXTURE_GUEST_STATE:-running}" >> "$CALLS"; printf 'status: %s\n' "${FIXTURE_GUEST_STATE:-running}" ;;
  *) printf 'qm %s\n' "$*" >> "$CALLS"; exit 0 ;;
esac
EOF
cat > "$WORK_DIR/bin/pct" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  config)
    case "${FIXTURE_PCT_CONFIG_MODE:-normal}" in
      template) printf 'cores: 2\ntemplate: 1\n' ;;
      template-tagged) printf 'cores: 2\ntags: gold;template\ntemplate: 1\n' ;;
      normal) printf 'cores: 2\ntemplate: 0\n' ;;
      missing) printf 'cores: 2\n' ;;
      description) printf 'cores: 2\ndescription: template: 1\n' ;;
      continuation) printf 'cores: 2\ndescription: first line\n template: 1\n' ;;
      name) printf 'cores: 2\nhostname: template\n' ;;
      tags) printf 'cores: 2\ntags: template;gold\n' ;;
      other-field) printf 'cores: 2\nfeatures: nesting=1,template: 1\n' ;;
      snapshot) printf 'cores: 2\n[snapshot-before]\ntemplate: 1\n' ;;
      duplicate) printf 'cores: 2\ntemplate: 0\ntemplate: 1\n' ;;
      invalid) printf 'cores: 2\ntemplate: yes\n' ;;
      empty) : ;;
      failed) printf 'configuration unavailable\n' >&2; exit 7 ;;
    esac
    ;;
  list) printf 'VMID Status\n123 running\n' ;;
  status) printf 'status: %s\n' "${FIXTURE_GUEST_STATE:-running}" >> "$CALLS"; printf 'status: %s\n' "${FIXTURE_GUEST_STATE:-running}" ;;
  *) printf 'pct %s\n' "$*" >> "$CALLS"; exit 0 ;;
esac
EOF
chmod +x "$WORK_DIR/bin/qm" "$WORK_DIR/bin/pct"
PATH="$WORK_DIR/bin:$PATH"
export PATH

source "$ROOT_DIR/target-runtime.sh"

extract_function() {
  local function_name="$1" source_file="$2" destination="$3"
  awk -v name="$function_name" \
    '$0 ~ ("^" name "[[:space:]]*\\(\\)[[:space:]]*\\{") { copying=1 }
     copying { print }
     copying && /^}/ { exit }' "$source_file" >> "$destination"
}

FUNCTIONS="$WORK_DIR/functions.sh"
: > "$FUNCTIONS"
for function_name in UPDATE_GUEST_TEMPLATE_PREFLIGHT RECORD_INTENTIONAL_SKIP \
  CONTAINER_UPDATE_START VM_UPDATE_START GUEST_LIFECYCLE_BEGIN GUEST_LIFECYCLE_MUTATION_GUARD \
  RUN_AUTHORIZED_VZDUMP; do
  extract_function "$function_name" "$ROOT_DIR/update.sh" "$FUNCTIONS"
done
for function_name in CHECK_PROXMOX_GUEST_PREFLIGHT CONTAINER_CHECK_START CHECK_CONTAINER \
  CHECK_SINGLE_CONTAINER VM_CHECK_START CHECK_VM_LIFECYCLE CHECK_VM; do
  extract_function "$function_name" "$ROOT_DIR/check-updates.sh" "$FUNCTIONS"
done
for function_name in reboot_guest_template_guard reboot_guest_probe run_reboot_job; do
  extract_function "$function_name" "$ROOT_DIR/job-runner.sh" "$FUNCTIONS"
done
# shellcheck disable=SC1090
source "$FUNCTIONS"

assert_eq() {
  [[ "$1" == "$2" ]] || { printf 'expected <%s>, got <%s>\n' "$2" "$1" >&2; return 1; }
}
assert_no_guest_action() {
  ! grep -Eq '^(pct|qm) (start|resume|shutdown|stop|reboot|snapshot|delsnapshot|push|fstrim|exec|guest|status)|^vzdump ' "$CALLS"
}
reset_calls() { : > "$CALLS"; }
call_capture_rc() {
  if "$@"; then :; else :; fi
  return 0
}

# Parse the real PVE config shape for both guest types. Only the active exact
# template property counts; display fields and snapshot sections do not.
for kind in lxc vm; do
  for mode in template template-tagged normal missing description continuation name tags other-field snapshot; do
    if [[ "$kind" == vm ]]; then FIXTURE_QM_CONFIG_MODE="$mode"; else FIXTURE_PCT_CONFIG_MODE="$mode"; fi
    export FIXTURE_QM_CONFIG_MODE FIXTURE_PCT_CONFIG_MODE
    if PROXMOX_GUEST_TEMPLATE_CLASSIFY "$kind" 123; then rc=0; else rc=$?; fi
    if [[ "$mode" == template || "$mode" == template-tagged ]]; then
      assert_eq "$rc:$PROXMOX_GUEST_TEMPLATE_STATE" '10:template'
    else
      assert_eq "$rc:$PROXMOX_GUEST_TEMPLATE_STATE" '0:normal'
    fi
  done
  for mode in duplicate invalid empty failed; do
    if [[ "$kind" == vm ]]; then FIXTURE_QM_CONFIG_MODE="$mode"; else FIXTURE_PCT_CONFIG_MODE="$mode"; fi
    if PROXMOX_GUEST_TEMPLATE_CLASSIFY "$kind" 123; then rc=0; else rc=$?; fi
    assert_eq "$rc:$PROXMOX_GUEST_TEMPLATE_STATE" '46:unknown'
  done
done

# The CLI's own config-command failure must not be hidden by a successful or
# empty downstream parser stage.
FIXTURE_QM_CONFIG_MODE=failed
if PROXMOX_GUEST_TEMPLATE_CLASSIFY vm 123; then rc=0; else rc=$?; fi
assert_eq "$rc:$PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC" '46:config_read_failed'

STATUS_RECORD=""
STATUS_MODEL_RECORD() { STATUS_RECORD="$*"; }
STATUS_MODEL_UPDATE_RESULT() { STATUS_RECORD="update-result:$*"; }
RECORD_INTENTIONAL_SKIP() { STATUS_RECORD="skip:$*"; return 0; }
cluster_target_guest_name() { [[ "$1" != 123 ]] || printf 'fixture-template-name'; }
QGA_CONFIG_ENABLED() { return 0; }
SANITIZE_NUMBER() { printf '%s' "$1"; }
TARGET_SELECTION_ALLOWS() { return 0; }
guest_id_matches() { [[ " ${1:-} " == *" ${2:-} "* ]]; }
# shellcheck disable=SC2034 # These globals emulate the production helper's caller-visible outputs.
CHECK_RECONCILE_EXISTING_TASK() {
  CHECK_RECOVERED_TASK_ORIGINAL_STATE=unknown
  CHECK_RECOVERED_TASK_BOOT_MARKER=""
  return 0
}
CHECK_CONTAINER() { CHECK_REACHED=$((CHECK_REACHED + 1)); }
CHECK_VM_LIFECYCLE() { CHECK_REACHED=$((CHECK_REACHED + 1)); }
UPDATE_VM() { UPDATE_REACHED=$((UPDATE_REACHED + 1)); return 0; }
UPDATE_CONTAINER() { UPDATE_REACHED=$((UPDATE_REACHED + 1)); return 0; }
GUEST_APT_MUTATION_COMPLETION_UNVERIFIED() { return 0; }
GUEST_LIFECYCLE_ASSERT_OPERATIONAL() { return 0; }
MARK_PACKAGE_DATA_MUTATION_COMPLETE() { return 0; }
FINALIZE_GUEST_POST_UPDATE_STATUS() { return 0; }
AUTO_REBOOT_GUEST() { return 0; }
UPDATE_TARGET_CAPABILITY_GUARD() { return 0; }

# Actual all-target entry functions skip template guests before status,
# transport, lifecycle, package, or Proxmox task actions. Normal guests still
# reach the pre-existing update/check target handlers.
FIXTURE_QM_CONFIG_MODE=template FIXTURE_PCT_CONFIG_MODE=template
FIXTURE_GUEST_STATE=stopped
# shellcheck disable=SC2034 # Dynamically extracted production entrypoints consume these globals.
WITH_LXC=true WITH_VM=true SINGLE_UPDATE=true ONLY=123 USE_INTERNAL_TARGET_SELECTION=false
# shellcheck disable=SC2034 # Dynamically extracted production entrypoints consume these globals.
RUNNING_CONTAINER=true RUNNING_VM=true RUNNING=true EXCLUDED="" UPDATE_FAILURE=false
# shellcheck disable=SC2034 # Dynamically extracted production entrypoints consume these globals.
RDU=false
# shellcheck disable=SC2034 # Dynamically extracted production entrypoints consume these globals.
UPDATE_ABORT_AFTER_CURRENT_TARGET=false
# shellcheck disable=SC2034 # Dynamically extracted production entrypoints consume this target state.
declare -A UPDATE_TARGET_APT_MUTATION_UNVERIFIED=()
# shellcheck disable=SC2034 # Dynamically extracted production entrypoints consume these globals.
SINGLE_TARGET_EXECUTED=false UPDATE_REACHED=0 CHECK_REACHED=0 CHECK_FAILURE=0
TEMP_STATE_DIR="$WORK_DIR/runtime" CHECK_TEMP_DIR="$WORK_DIR/check"
mkdir -p "$TEMP_STATE_DIR" "$CHECK_TEMP_DIR"
call_capture_rc CONTAINER_UPDATE_START
call_capture_rc VM_UPDATE_START
call_capture_rc CONTAINER_CHECK_START
call_capture_rc VM_CHECK_START
assert_eq "$UPDATE_REACHED:$CHECK_REACHED" '0:0'
assert_eq "$(grep -o TEMPLATE_TARGET <<< "$STATUS_RECORD" | head -n1)" TEMPLATE_TARGET
assert_no_guest_action

# Internal target selection does not turn a template into an executable
# target; a tagged template and an untagged template are both skipped.
FIXTURE_QM_CONFIG_MODE=template-tagged FIXTURE_PCT_CONFIG_MODE=template-tagged
USE_INTERNAL_TARGET_SELECTION=true
SINGLE_UPDATE=false ONLY=""
export UU_REMOTE_NODE_HANDOFF=true
UPDATE_FAILURE=false UPDATE_REACHED=0 CHECK_REACHED=0 CHECK_FAILURE=0
call_capture_rc CONTAINER_UPDATE_START
call_capture_rc VM_UPDATE_START
call_capture_rc CONTAINER_CHECK_START
call_capture_rc VM_CHECK_START
assert_eq "$UPDATE_REACHED:$CHECK_REACHED" '0:0'
assert_no_guest_action
# shellcheck disable=SC2034 # The extracted entrypoints read this global selection setting.
USE_INTERNAL_TARGET_SELECTION=false
unset UU_REMOTE_NODE_HANDOFF
# shellcheck disable=SC2034 # The extracted entrypoints read these restored single-target settings.
SINGLE_UPDATE=true ONLY=123

FIXTURE_QM_CONFIG_MODE=normal FIXTURE_PCT_CONFIG_MODE=normal
# shellcheck disable=SC2034 # The extracted entrypoints read these fixture globals.
FIXTURE_GUEST_STATE=stopped
UPDATE_FAILURE=false UPDATE_REACHED=0 CHECK_REACHED=0 CHECK_FAILURE=0
call_capture_rc CONTAINER_UPDATE_START
call_capture_rc VM_UPDATE_START
call_capture_rc CONTAINER_CHECK_START
call_capture_rc VM_CHECK_START
assert_eq "$UPDATE_REACHED:$CHECK_REACHED" '2:2'

# Unreadable native config fails closed for both check and update without a
# status query, start, or package handoff.
reset_calls
FIXTURE_QM_CONFIG_MODE=failed FIXTURE_PCT_CONFIG_MODE=failed
UPDATE_FAILURE=false CHECK_FAILURE=0 UPDATE_REACHED=0 CHECK_REACHED=0
call_capture_rc VM_UPDATE_START
assert_eq "$UPDATE_FAILURE:$UPDATE_REACHED" 'true:0'
CHECK_FAILURE=0
call_capture_rc VM_CHECK_START
assert_eq "$CHECK_FAILURE:$CHECK_REACHED" '1:0'
assert_no_guest_action

# Direct single-target and package-check entry points repeat the guard so an
# identity changing after inventory selection cannot reach a guest command.
reset_calls
FIXTURE_QM_CONFIG_MODE=template FIXTURE_PCT_CONFIG_MODE=template
call_capture_rc CHECK_CONTAINER 123
call_capture_rc CHECK_SINGLE_CONTAINER 123
call_capture_rc CHECK_VM_LIFECYCLE 123
call_capture_rc CHECK_VM 123
assert_no_guest_action

# A normal target selected earlier is blocked if it becomes a template before
# lifecycle startup. A second sequence changes the config after startup and
# proves the final mutation guard prevents package work.
LIFECYCLE_ASSERT_REACHED=0
GUEST_LIFECYCLE_PROBE() {
  printf 'lifecycle_probe\n' >> "$CALLS"
  printf 'UU_GUEST_READY|linux-non-systemd|fixture-marker\n'
  return 0
}
GUEST_LIFECYCLE_PROBE_MARKER() { printf 'fixture-marker'; }
GUEST_LIFECYCLE_PROBE_TRANSPORT() { printf 'fixture'; }
GUEST_LIFECYCLE_TARGET_OPERATION_ID() {
  # shellcheck disable=SC2034 # GUEST_LIFECYCLE_BEGIN consumes this returned operation ID.
  GUEST_LIFECYCLE_OPERATION_ID=""
}
PROXMOX_TASK_GUARD_RECONCILE() { return 0; }
GUEST_LIFECYCLE_ABORT_UPDATE() { :; }
FIXTURE_QM_CONFIG_MODE=normal
PROXMOX_GUEST_TEMPLATE_CLASSIFY vm 123 || exit 1
FIXTURE_QM_CONFIG_MODE=template
GUEST_LIFECYCLE_BEGIN vm 123 running false && exit 1
assert_eq "$(grep -c '^lifecycle_probe$' "$CALLS" || true)" '0'
FIXTURE_QM_CONFIG_MODE=normal
GUEST_LIFECYCLE_BEGIN vm 123 running false || exit 1
FIXTURE_QM_CONFIG_MODE=template
# shellcheck disable=SC2034 # The extracted mutation guard reads these production context globals.
GUEST_LIFECYCLE_KIND=vm GUEST_LIFECYCLE_TARGET=123 GUEST_LIFECYCLE_BOOT_MARKER=marker CVM=true VM=123
GUEST_LIFECYCLE_ASSERT_OPERATIONAL() { LIFECYCLE_ASSERT_REACHED=$((LIFECYCLE_ASSERT_REACHED + 1)); return 0; }
GUEST_LIFECYCLE_MUTATION_GUARD && exit 1
assert_eq "$(grep -c '^lifecycle_probe$' "$CALLS" || true):$LIFECYCLE_ASSERT_REACHED" '1:0'

# Both Proxmox wrappers re-read the config immediately before an operation;
# template or unreadable config never reaches the actual PVE command.
reset_calls
if RUN_PROXMOX_COMMAND qm start 123; then exit 1; else rc=$?; fi
assert_eq "$rc" 46
if RUN_PROXMOX_CAPTURE pct start 123; then exit 1; else rc=$?; fi
assert_eq "$rc" 46
assert_no_guest_action
FIXTURE_QM_CONFIG_MODE=failed
if RUN_PROXMOX_COMMAND qm reboot 123; then exit 1; else rc=$?; fi
assert_eq "$rc" 46
assert_no_guest_action

# The final backup authorization path also refuses templates immediately
# before vzdump and does not permit a backup task to begin.
FIXTURE_QM_CONFIG_MODE=template
# shellcheck disable=SC2034 # The extracted backup path reads this authorization setting.
BACKUP=true
LOG_OPTIONAL_PROTECTION_DIAGNOSTIC() { :; }
RUN_AUTHORIZED_VZDUMP vm 123 pbs snapshot && exit 1
assert_no_guest_action

# The actual WebUI reboot worker probes canonical config before status or a
# reboot. A confirmed template is persisted as a neutral skipped job.
FIXTURE_QM_CONFIG_MODE=template
PROXMOX_GUEST_LIFECYCLE_PROBE_SCRIPT() { printf 'probe script\n'; }
reboot_run_pve_command() {
  local command_text="${6:-}"
  case "$command_text" in
    'qm config 123')
      case "$FIXTURE_QM_CONFIG_MODE" in
        template) REBOOT_PVE_OUTPUT=$'cores: 2\ntemplate: 1'; return 0 ;;
        failed) REBOOT_PVE_OUTPUT=''; return 7 ;;
        *) REBOOT_PVE_OUTPUT=$'cores: 2\ntemplate: 0'; return 0 ;;
      esac
      ;;
    *) printf 'unexpected probe command after template classification: %s\n' "$command_text" >> "$CALLS"; return 0 ;;
  esac
}
# shellcheck disable=SC2034 # The extracted reboot worker reads this mock command output.
REBOOT_PVE_OUTPUT=""
if reboot_guest_probe 123 vm true '' '' '' ''; then rc=0; else rc=$?; fi
assert_eq "$rc:${PROXMOX_GUEST_TEMPLATE_STATE:-}" '10:template'
assert_no_guest_action

JOB_STATE_DIR="$WORK_DIR/jobs"
mkdir -p "$JOB_STATE_DIR"
JOB_STATE_FILE="$JOB_STATE_DIR/job.state"
printf 'unit=ultimate-updater-reboot-123-fixture\ntarget=123\ntype=reboot\nstarted_at=2026-12-21T00:00:00Z\noperation_id=uu-op-20261221T000000000000000-1-1\nowner_node=node1\n' > "$JOB_STATE_FILE"
valid_unit() { return 0; }
valid_target() { return 0; }
state_file() { printf '%s\n' "$JOB_STATE_FILE"; }
state_value() { awk -F= -v key="$2" '$1 == key {sub(/^[^=]*=/, ""); print; exit}' "$1"; }
write_state() { REBOOT_JOB_STATUS="$3"; REBOOT_JOB_MESSAGE="$7"; return 0; }
now() { printf '2026-12-21T00:00:01Z'; }
cluster_target_local_node() { printf 'node1'; }
export UU_JOB_OPERATION_ID=uu-op-20261221T000000000000000-1-1
export UU_PROXMOX_TASK_OWNER_NODE=node1
run_reboot_job ultimate-updater-reboot-123-fixture 123 vm '' '' '' '' true node1
assert_eq "$REBOOT_JOB_STATUS" skipped
assert_eq "$REBOOT_JOB_MESSAGE" 'TEMPLATE_TARGET: vm 123 is a Proxmox template; no reboot was issued'
assert_no_guest_action

# An unreadable config is not reclassified as a template or a normal guest and
# the WebUI reboot worker persists a concrete fail-closed classification.
FIXTURE_QM_CONFIG_MODE=failed
if run_reboot_job ultimate-updater-reboot-123-fixture 123 vm '' '' '' '' true node1; then
  echo 'reboot with unreadable config was not blocked' >&2; exit 1
else
  rc=$?
fi
assert_eq "$rc:$REBOOT_JOB_STATUS" '46:failed'
[[ "$REBOOT_JOB_MESSAGE" == PROXMOX_GUEST_CONFIG_UNVERIFIED:* ]] || {
  printf 'missing specific reboot config diagnostic: %s\n' "$REBOOT_JOB_MESSAGE" >&2
  exit 1
}
assert_no_guest_action

# Persisted package counts from a formerly normal guest are no longer shown
# after the target is classified as a template. Mutation provenance is kept.
(
  STATUS_DIR="$WORK_DIR/status-model"
  mkdir -p "$STATUS_DIR"
  export LOCAL_FILES="$STATUS_DIR"
  export STATUS_MODEL_FILE="$STATUS_DIR/status.json"
  export STATUS_MODEL_NODE=node1
  export STATUS_MODEL_RECORD_FILE="$STATUS_DIR/records"
  export STATUS_MODEL_GENERATION_FILE="$STATUS_DIR/generations.json"
  cat > "$STATUS_MODEL_FILE" <<'JSON'
{"schema_version":1,"targets":[{"id":"123","type":"vm","node":"node1","check_status":"updates_available","updates":{"available":4},"normal_updates":3,"security_updates":1,"packages":[{"name":"fixture","old_version":"1","new_version":"2"}],"package_checked_at":"2026-12-20T12:00:00Z","package_mutation_generation":7,"package_mutation_in_progress":true,"package_mutation_operation_id":"uu-op-20261220T120000000000000-123-1","package_data_invalidated":true,"package_data_invalidated_at":"2026-12-20T12:00:00Z","last_update":{"status":"unknown","timestamp":null}}]}
JSON
  source "$ROOT_DIR/status-model.sh"
  STATUS_MODEL_INIT
  STATUS_MODEL_RECORD 123 vm none false '' '' null null not_checked TEMPLATE_TARGET \
    'VM 123 is a template' node1 template
  STATUS_MODEL_FINISH
  python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    target = json.load(source)["targets"][0]
assert target["check_status"] == "not_checked"
assert target["error"] is None
assert target["skip_reason"]["code"] == "TEMPLATE_TARGET"
assert target["updates"]["available"] is None
assert target["normal_updates"] is None and target["security_updates"] is None
assert target["packages"] is None and "package_checked_at" not in target
assert target["package_mutation_in_progress"] is True
assert target["package_mutation_operation_id"] == "uu-op-20261220T120000000000000-123-1"
PY
  STATUS_MODEL_UPDATE_RESULT 123 skipped 10 '' '' '' '' TEMPLATE_TARGET 'VM 123 is a template'
  python3 - "$STATUS_MODEL_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    target = json.load(source)["targets"][0]
assert target["last_update"]["status"] == "skipped"
assert target["last_update"]["skip_reason"]["code"] == "TEMPLATE_TARGET"
assert target["error"] is None and target["updates"]["available"] is None
assert target["package_mutation_in_progress"] is True
PY
)

printf 'Proxmox template safety regression PASS.\n'
