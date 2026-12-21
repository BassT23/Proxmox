#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034,SC2016,SC2251 # Extracted functions consume fixture globals; grep assertions intentionally match literal fragments and assert absence.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
FUNCTIONS="$WORK_DIR/functions.sh"
mkdir -p "$WORK_DIR/bin"
cat > "$WORK_DIR/bin/pct" <<'MOCK'
#!/bin/sh
[ "${1:-}" = status ] && { printf 'status: running\n'; exit 0; }
[ "${1:-}" = config ] && { printf 'hostname: fixture\n'; exit 0; }
exit 1
MOCK
cat > "$WORK_DIR/bin/qm" <<'MOCK'
#!/bin/sh
[ "${1:-}" = status ] && { printf 'status: running\n'; exit 0; }
[ "${1:-}" = config ] && { printf 'name: fixture\n'; exit 0; }
exit 1
MOCK
chmod 750 "$WORK_DIR/bin/pct" "$WORK_DIR/bin/qm"
PATH="$WORK_DIR/bin:$PATH"
export PATH

# The production snapshot helpers use the same narrow task-line filter as the
# normal Proxmox command runner. Command execution itself remains mocked.
# shellcheck source=/dev/null
source "$ROOT_DIR/target-runtime.sh"

{
  awk '/^RECORD_UPDATE_RESULT\(\)/ {copy=1} /^MARK_OPTIONAL_PROTECTION_WARNING\(\)/ {copy=0} copy' \
    "$ROOT_DIR/update.sh"
  awk '/^MARK_OPTIONAL_PROTECTION_WARNING\(\)/ {copy=1} /^# Record a deliberate, current skip/ {copy=0} copy' \
    "$ROOT_DIR/update.sh"
  awk '/^PROXMOX_USER_DIAGNOSTIC\(\)/ {copy=1} /^RUN_CONFIGURED_GUEST_BACKUP\(\)/ {copy=0} copy' \
    "$ROOT_DIR/update.sh"
  awk '/^CLEAN_OLD_SNAPSHOTS\(\)/ {copy=1} /^RUN_CONFIGURED_GUEST_BACKUP\(\)/ {copy=0} copy' \
    "$ROOT_DIR/update.sh"
  awk '/^GUEST_PROTECTION_TARGET_GUARD\(\)/ {copy=1} /^RUN_AUTHORIZED_VZDUMP\(\)/ {copy=0} copy' \
    "$ROOT_DIR/update.sh"
  awk '/^RUN_AUTHORIZED_VZDUMP\(\)/ {copy=1} /^# Record a deliberate, current skip/ {copy=0} copy' \
    "$ROOT_DIR/update.sh"
  awk '/^GUEST_LIFECYCLE_ABORT_UPDATE\(\)/ {copy=1} copy && /^}/ {print; exit} copy' \
    "$ROOT_DIR/update.sh"
  awk '/^GUEST_LIFECYCLE_MAY_RESTORE_STOPPED\(\)/ {copy=1} copy && /^}/ {print; exit} copy' \
    "$ROOT_DIR/update.sh"
  awk '/^GUEST_LIFECYCLE_PROBE_OBSERVATION\(\)/ {copy=1} copy && /^}/ {print; exit} copy' \
    "$ROOT_DIR/update.sh"
  awk '/^GUEST_LIFECYCLE_PROBE_CLASSIFICATION\(\)/ {copy=1} copy && /^}/ {print; exit} copy' \
    "$ROOT_DIR/update.sh"
  awk '/^GUEST_LIFECYCLE_PROBE_TRANSPORT\(\)/ {copy=1} copy && /^}/ {print; exit} copy' \
    "$ROOT_DIR/update.sh"
  awk '/^GUEST_LIFECYCLE_PROBE_MARKER\(\)/ {copy=1} copy && /^}/ {print; exit} copy' \
    "$ROOT_DIR/update.sh"
  awk '/^GUEST_LIFECYCLE_SET_FAILURE_CLASS\(\)/ {copy=1} copy && /^}/ {print; exit} copy' \
    "$ROOT_DIR/update.sh"
  awk '/^GUEST_LIFECYCLE_TARGET_OPERATION_ID\(\)/ {copy=1} copy && /^}/ {print; exit} copy' \
    "$ROOT_DIR/update.sh"
  awk '/^GUEST_LIFECYCLE_ASSERT_OPERATIONAL\(\)/ {copy=1} copy && /^}/ {print; exit} copy' \
    "$ROOT_DIR/update.sh"
  awk '/^PROXMOX_GUEST_WAIT_READY\(\)/ {copy=1} copy && /^}/ {print; exit} copy' \
    "$ROOT_DIR/target-runtime.sh"
  awk '/^CONTAINER_BACKUP \(\)/ {copy=1} /^# User scripts/ {copy=0} copy' \
    "$ROOT_DIR/update.sh"
} > "$FUNCTIONS"
awk '/^FINALIZE_JOB_RUNTIME\(\)/ {copy=1} copy{print} copy && /^}/{exit}' \
  "$ROOT_DIR/update.sh" >> "$FUNCTIONS"
source "$FUNCTIONS"

CALL_LOG="$WORK_DIR/calls"
OUTPUT="$WORK_DIR/output"
LOG_FILE="$WORK_DIR/run.log"
RUNTIME_CANON_LOG_FILE="$LOG_FILE"
RUNTIME_CANON_ERROR_LOG_FILE="$WORK_DIR/error.log"
JOB_RUNTIME_OWNED=false
UU_JOB_RUNTIME_MANAGED=true
STOP_LOGGING() { :; }
OPTIONAL_PROTECTION_DIAGNOSTICS=()
UPDATE_TARGET_OPTIONAL_WARNINGS=()
UPDATE_PENDING_BEFORE=()
FIXTURE_PENDING=0
RECORDED_STATUS=''
PACKAGE_MUTATION_TARGETS=()
declare -A PACKAGE_MUTATION_OPERATIONS=()
CAPTURE_UPDATE_PENDING_BEFORE() { UPDATE_PENDING_BEFORE["$1"]="$FIXTURE_PENDING"; }
STATUS_MODEL_UPDATE_RESULT() { RECORDED_STATUS="$2"; }
ERROR() { UPDATE_FAILURE=true; return 0; }
pct() {
  case "${1:-}" in
    config)
      printf 'config-read %s\n' "$*" >> "$CALL_LOG"
      printf 'hostname: fixture\n'
      [[ "$MP_LINES" == true ]] && printf '%s\n' "${MP_CONFIG_LINES:-mp0: /data,mp=/data}"
      return "$CONFIG_RC"
      ;;
    status) printf 'status: running\n'; return 0 ;;
    listsnapshot) printf '%s\n' "${SNAPSHOT_LISTING:-}"; return "${LIST_RC:-0}" ;;
    delsnapshot) printf 'pct %s\n' "$*" >> "$CALL_LOG"; return "${DELETE_RC:-0}" ;;
  esac
}
qm() {
  case "${1:-}" in
    config) printf 'name: fixture\n'; return 0 ;;
    status) printf 'status: running\n'; return 0 ;;
    listsnapshot) printf '%s\n' "${SNAPSHOT_LISTING:-}"; return "${LIST_RC:-0}" ;;
    delsnapshot) printf 'qm %s\n' "$*" >> "$CALL_LOG"; return "${DELETE_RC:-0}" ;;
  esac
  return 1
}
RUN_PROXMOX_CAPTURE() {
  printf 'snapshot %s %s\n' "$1" "$3" >> "$CALL_LOG"
  PROXMOX_CAPTURE_OUTPUT="$SNAPSHOT_MESSAGE"
  return "$SNAPSHOT_RC"
}
RUN_PROXMOX_COMMAND() {
  case "${1:-} ${2:-}" in
    'pct delsnapshot'|'qm delsnapshot')
      printf 'delete %s\n' "$*" >> "$CALL_LOG"
      return "$DELETE_RC"
      ;;
    'vzdump '*)
      printf 'backup %s\n' "$*" >> "$CALL_LOG"
      return "$BACKUP_RC"
      ;;
    *)
      printf 'backup %s\n' "$*" >> "$CALL_LOG"
      return "$BACKUP_RC"
      ;;
  esac
}
GET_BACKUP_STORAGE() {
  [[ "$BACKUP_STORAGE_RC" == 0 ]] || return "$BACKUP_STORAGE_RC"
  printf '%s\n' "$BACKUP_STORAGE"
}
cluster_target_resolve() {
  case "$1" in 930) CLUSTER_TARGET_KIND=vm ;; *) CLUSTER_TARGET_KIND=container ;; esac
  [[ "${FIXTURE_RESOLVE_RC:-0}" == 0 ]] || return "$FIXTURE_RESOLVE_RC"
  CLUSTER_TARGET_NODE="${FIXTURE_OWNER_NODE:-node1}"
}
cluster_target_local_node() { printf 'node1\n'; }
GUEST_LIFECYCLE_MUTATION_GUARD() {
  [[ "$LIFECYCLE_GUARD_RC" == 0 && -n "${GUEST_LIFECYCLE_TARGET:-}" && -n "${GUEST_LIFECYCLE_KIND:-}" ]]
}
TASK_RECONCILE_CALLS=0
TASK_RECONCILE_RC=0
TASK_RECONCILE_ARGS=()
TASK_RECONCILE_STRICT=false
TASK_RECONCILE_EXPECTED_KIND=''
TASK_RECONCILE_EXPECTED_TARGET=''
TASK_RECONCILE_EXPECTED_OPERATION=''
TASK_RECONCILE_EXPECTED_MARKER=''
PROXMOX_TASK_GUARD_RECONCILE() {
  TASK_RECONCILE_CALLS=$((TASK_RECONCILE_CALLS + 1))
  TASK_RECONCILE_ARGS=("$@")
  if [[ "$TASK_RECONCILE_STRICT" == true ]] && {
    [[ "${1:-}" != "$TASK_RECONCILE_EXPECTED_KIND" ||
      "${2:-}" != "$TASK_RECONCILE_EXPECTED_TARGET" ||
      "${3:-}" != "$TASK_RECONCILE_EXPECTED_OPERATION" ||
      "${4:-}" != node1 || "${5:-}" != "$TASK_RECONCILE_EXPECTED_MARKER" ]]
  }; then
    return 47
  fi
  return "$TASK_RECONCILE_RC"
}
GUEST_LIFECYCLE_PROBE() {
  if [[ "${POST_BACKUP_PROBE_RC:-0}" != 0 ]]; then
    [[ "$POST_BACKUP_PROBE_RC" != 41 ]] || printf 'UU_GUEST_UNSAFE|systemd|shutdown.target-active\n'
    return "${POST_BACKUP_PROBE_RC:-44}"
  fi
  printf 'UU_GUEST_READY|systemd|%s\n' "$POST_BACKUP_BOOT_MARKER"
}
reset_case() {
  : > "$CALL_LOG"; : > "$OUTPUT"
  : > "$LOG_FILE"
  SNAPSHOT=true; SNAPSHOT_RC=255; SNAPSHOT_MESSAGE='snapshot feature is not available'
  BACKUP=false; BACKUP_LXC_MP=false; EXIT_ON_ERROR=true; MP_LINES=false; CONFIG_RC=0
  MP_CONFIG_LINES=''
  BACKUP_RC=0; BACKUP_STORAGE_RC=0; BACKUP_STORAGE=pbs; BACKUP_MODE=stop
  DELETE_RC=0; LIST_RC=0; SNAPSHOT_LISTING=''
  CONTAINER=230; VM=930; KEEP_SNAPSHOT=3
  UPDATE_TARGET_OPTIONAL_WARNINGS=(); OPTIONAL_PROTECTION_DIAGNOSTICS=()
  UPDATE_WARNING=false; UPDATE_WARNING_REAL=false
  UPDATE_PENDING_BEFORE=(); FIXTURE_PENDING=0; RECORDED_STATUS=''
  UPDATE_FAILURE=false; SAFETY_FAILURE=false; PROXMOX_CAPTURE_OUTPUT=''
  GUEST_LIFECYCLE_TARGET=230; GUEST_LIFECYCLE_KIND=lxc
  GUEST_LIFECYCLE_ORIGINAL_STATE=running; GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART=false
  GUEST_LIFECYCLE_STARTED_BY_JOB=false; GUEST_LIFECYCLE_OPERATION_ID=''
  GUEST_LIFECYCLE_BOOT_MARKER=before-backup
  POST_BACKUP_BOOT_MARKER=before-backup; POST_BACKUP_PROBE_RC=0
  LIFECYCLE_GUARD_RC=0
  FIXTURE_OWNER_NODE=node1; FIXTURE_RESOLVE_RC=0
  CLUSTER_TARGET_NODE=node1; STATUS_MODEL_NODE=node1
  PACKAGE_MUTATION_TARGETS=(); PACKAGE_MUTATION_OPERATIONS=()
  TASK_RECONCILE_CALLS=0; TASK_RECONCILE_RC=0; TASK_RECONCILE_ARGS=()
  TASK_RECONCILE_STRICT=false; TASK_RECONCILE_EXPECTED_KIND=''
  TASK_RECONCILE_EXPECTED_TARGET=''; TASK_RECONCILE_EXPECTED_OPERATION=''
  TASK_RECONCILE_EXPECTED_MARKER=''
}
run() {
  local function_name="$1" expected="$2" rc=0
  if [[ "$function_name" == VM_BACKUP ]]; then
    GUEST_LIFECYCLE_TARGET=$VM; GUEST_LIFECYCLE_KIND=vm
  else
    GUEST_LIFECYCLE_TARGET=$CONTAINER; GUEST_LIFECYCLE_KIND=lxc
  fi
  "$function_name" > "$OUTPUT" 2>&1 || rc=$?
  [[ "$rc" == "$expected" ]] || { cat "$OUTPUT" >&2; printf '%s rc=%s expected=%s\n' "$function_name" "$rc" "$expected" >&2; exit 1; }
}
no_backup() { ! grep -q '^backup ' "$CALL_LOG"; }
backup_count() { [[ "$(grep -c '^backup ' "$CALL_LOG" || true)" == "$1" ]]; }
assert_before() {
  local first_line second_line
  first_line=$(grep -nF "$1" "$OUTPUT" | head -n 1 | cut -d: -f1)
  second_line=$(grep -nF "$2" "$OUTPUT" | head -n 1 | cut -d: -f1)
  [[ -n "$first_line" && -n "$second_line" && "$first_line" -lt "$second_line" ]]
}

# Unsupported snapshots are informational and never fail solely because of
# Continue after errors. No implicit backup is started when none is configured.
reset_case; BACKUP_LXC_MP=false; SNAPSHOT_MESSAGE=$'<root@pam> starting task UPID:node1:00000001:00000002:00000003:vzsnapshot:230:root@pam:\nsnapshot feature is not available'; run CONTAINER_BACKUP 0; no_backup
[[ "$UPDATE_WARNING" == false && "$UPDATE_WARNING_REAL" == false ]]
grep -Fq 'Snapshots are not supported for LXC 230' "$OUTPUT"
grep -Fq 'Backups are disabled; continuing without snapshot' "$OUTPUT"
assert_before 'Snapshots are not supported for LXC 230' 'Backups are disabled; continuing without snapshot'
! grep -Eq 'SNAPSHOT_UNSUPPORTED|OPTIONAL_PROTECTION_FAILED' "$OUTPUT"
! grep -Fq 'UPID:' "$OUTPUT"
FINALIZE_JOB_RUNTIME
grep -Fq 'SNAPSHOT_UNSUPPORTED target=lxc:230' "$LOG_FILE"
reset_case; EXIT_ON_ERROR=false; run VM_BACKUP 0; no_backup; [[ "$UPDATE_WARNING" == false ]]
grep -Fq 'Snapshots are not supported for VM 930' "$OUTPUT"
grep -Fq 'Backups are disabled; continuing without snapshot' "$OUTPUT"
assert_before 'Snapshots are not supported for VM 930' 'Backups are disabled; continuing without snapshot'
! grep -Eq 'SNAPSHOT_UNSUPPORTED|OPTIONAL_PROTECTION_FAILED' "$OUTPUT"
FINALIZE_JOB_RUNTIME
grep -Fq 'SNAPSHOT_UNSUPPORTED target=vm:930' "$LOG_FILE"

# A successful snapshot remains successful and does not trigger a fallback
# unless the independent regular-backup option is enabled.
reset_case; SNAPSHOT_RC=0; SNAPSHOT_MESSAGE='snapshot created'; BACKUP_LXC_MP=true
run CONTAINER_BACKUP 0; no_backup; grep -q '^snapshot pct 230$' "$CALL_LOG"
grep -Fq 'Snapshot created' "$OUTPUT"
grep -Fq 'Delete old snapshots' "$OUTPUT"
grep -Fq 'Done' "$OUTPUT"
! grep -Eq 'Falling back to backup|Continuing without snapshot|without snapshot protection|No configured backup fallback' "$OUTPUT"
reset_case; SNAPSHOT_RC=0; SNAPSHOT_MESSAGE='snapshot created'
run VM_BACKUP 0; no_backup; grep -q '^snapshot qm 930$' "$CALL_LOG"
grep -Fq 'Snapshot created' "$OUTPUT"
grep -Fq 'Delete old snapshot(s)' "$OUTPUT"
grep -Fq 'Done' "$OUTPUT"
! grep -Eq 'Falling back to backup|Continuing without snapshot|without snapshot protection|No configured backup fallback' "$OUTPUT"

# Successful retention deletes only snapshots older than the configured keep
# count, while failures remain visible without changing the update result.
reset_case; SNAPSHOT_RC=0; SNAPSHOT_MESSAGE='snapshot created'; SNAPSHOT_LISTING=$'Update_a\nUpdate_b\nUpdate_c\nUpdate_d'
run CONTAINER_BACKUP 0
grep -Fq 'delete pct delsnapshot 230 Update_a' "$CALL_LOG"
grep -Fq 'Done' "$OUTPUT"
reset_case; SNAPSHOT_RC=0; SNAPSHOT_MESSAGE='snapshot created'; SNAPSHOT_LISTING=$'Update_a\nUpdate_b\nUpdate_c\nUpdate_d'; DELETE_RC=8; EXIT_ON_ERROR=false
run CONTAINER_BACKUP 0
grep -Fq 'Could not delete old snapshot Update_a for LXC 230 (exit code 8)' "$OUTPUT"
! grep -Fq '✅' "$OUTPUT"
grep -Fq 'SNAPSHOT_DELETE_FAILED target=lxc:230 snapshot=Update_a exit_code=8' <<<"${OPTIONAL_PROTECTION_DIAGNOSTICS[*]}"
reset_case; SNAPSHOT_RC=0; SNAPSHOT_MESSAGE='snapshot created'; LIST_RC=9; SNAPSHOT_LISTING='storage listing failed'
run CONTAINER_BACKUP 0
grep -Fq 'Could not list old snapshots for LXC 230 (exit code 9): storage listing failed' "$OUTPUT"
! grep -Fq 'Done' "$OUTPUT"
grep -Fq 'SNAPSHOT_LIST_FAILED target=lxc:230 exit_code=9' <<<"${OPTIONAL_PROTECTION_DIAGNOSTICS[*]}"

# BACKUP=false is an absolute prohibition, including legacy opt-in values,
# additional mount points, stop mode, and unsupported/failed snapshots.
reset_case; BACKUP_LXC_MP=true; MP_LINES=true; run CONTAINER_BACKUP 0; no_backup
! grep -q '^config-read ' "$CALL_LOG"
grep -Fq 'Backups are disabled; continuing without snapshot' "$OUTPUT"
reset_case; unset BACKUP_LXC_MP; MP_LINES=true; run CONTAINER_BACKUP 0; no_backup
! grep -q '^config-read ' "$CALL_LOG"
reset_case; SNAPSHOT=false; BACKUP_LXC_MP=true; MP_LINES=true; BACKUP_MODE=stop
run CONTAINER_BACKUP 0; no_backup
reset_case; SNAPSHOT_RC=17; SNAPSHOT_MESSAGE='snapshot task failed'; BACKUP_LXC_MP=true
EXIT_ON_ERROR=false; run CONTAINER_BACKUP 0; no_backup
grep -Fq 'Snapshot creation failed for LXC 230' "$OUTPUT"
reset_case; BACKUP_LXC_MP=true
if RUN_AUTHORIZED_VZDUMP lxc 230 pbs stop >"$OUTPUT" 2>&1; then exit 1; else [[ $? == 64 ]]; fi
no_backup
grep -Fq 'reason=backup_not_authorized' <<<"${OPTIONAL_PROTECTION_DIAGNOSTICS[*]}"
reset_case; BACKUP_LXC_MP=true
if RUN_AUTHORIZED_VZDUMP vm 930 pbs stop >"$OUTPUT" 2>&1; then exit 1; else [[ $? == 64 ]]; fi
no_backup

# The regular backup option authorizes exactly the selected mode. Missing mode
# defaults to snapshot; invalid mode, identity or lifecycle state fails closed.
reset_case; BACKUP=true; SNAPSHOT_RC=0; SNAPSHOT_MESSAGE='snapshot created'
run CONTAINER_BACKUP 0; backup_count 1
grep -q '^snapshot pct 230$' "$CALL_LOG"
grep -Fq -- '--mode stop' "$CALL_LOG"
reset_case; BACKUP=true; SNAPSHOT_RC=17; SNAPSHOT_MESSAGE='snapshot feature is not available'
run CONTAINER_BACKUP 0; backup_count 1
grep -Fq 'Snapshots are not supported for LXC 230' "$OUTPUT"
grep -Fq 'Falling back to backup' "$OUTPUT"
! grep -Eq 'SNAPSHOT_CREATE_FAILED|OPTIONAL_PROTECTION_FAILED' "$OUTPUT"
reset_case; BACKUP=true; SNAPSHOT_RC=17; SNAPSHOT_MESSAGE='snapshot feature is not available'
GUEST_LIFECYCLE_TARGET=930; GUEST_LIFECYCLE_KIND=vm
run VM_BACKUP 0; backup_count 1
grep -Fq 'Snapshots are not supported for VM 930' "$OUTPUT"
grep -Fq 'Falling back to backup' "$OUTPUT"
reset_case; BACKUP=true; run CONTAINER_BACKUP 0; backup_count 1
grep -Fq 'Falling back to backup' "$OUTPUT"
grep -Fq -- '--mode stop' "$CALL_LOG"
reset_case; SNAPSHOT=false; BACKUP=true; MP_LINES=true
MP_CONFIG_LINES='mp0: local-lvm:vm-230-disk-1,mp=/data'
run CONTAINER_BACKUP 0; backup_count 1
grep -Fq 'Proxmox will exclude one or more LXC mount points' "$OUTPUT"
reset_case; SNAPSHOT=false; BACKUP=true; MP_LINES=true
MP_CONFIG_LINES='mp0: local-lvm:vm-230-disk-1,mp=/data,backup=1'
run CONTAINER_BACKUP 0; backup_count 1
if grep -Fq 'Proxmox will exclude one or more LXC mount points' "$OUTPUT"; then
  printf 'included volume mount point was incorrectly reported as excluded\n' >&2
  exit 1
fi
reset_case; SNAPSHOT=false; BACKUP=true; MP_LINES=true
MP_CONFIG_LINES='mp0: /srv/bind,mp=/data,backup=1'
run CONTAINER_BACKUP 0; backup_count 1
grep -Fq 'Proxmox will exclude one or more LXC mount points' "$OUTPUT"
reset_case; BACKUP=true; run VM_BACKUP 0; backup_count 1
grep -Fq 'Falling back to backup' "$OUTPUT"
reset_case; SNAPSHOT=false; BACKUP=true; unset BACKUP_MODE
run CONTAINER_BACKUP 0; backup_count 1; grep -Fq -- '--mode snapshot' "$CALL_LOG"
reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_MODE=stop; GUEST_LIFECYCLE_TARGET=930
GUEST_LIFECYCLE_KIND=vm; run VM_BACKUP 0; grep -Fq -- '--mode stop' "$CALL_LOG"
for backup_kind in lxc vm; do
  for backup_mode in snapshot suspend stop; do
    reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_MODE="$backup_mode"
    if [[ "$backup_kind" == lxc ]]; then
      run CONTAINER_BACKUP 0
    else
      run VM_BACKUP 0
    fi
    backup_count 1
    [[ $(grep -Fc 'Creating backup for' "$OUTPUT") -eq 1 ]]
    grep -Fq -- "--mode $backup_mode" "$CALL_LOG"
  done
done
reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_MODE=unexpected
run CONTAINER_BACKUP 64; no_backup
reset_case; SNAPSHOT=false; BACKUP=true; LIFECYCLE_GUARD_RC=1
run CONTAINER_BACKUP 1; no_backup
reset_case; SNAPSHOT=false; BACKUP=true; FIXTURE_OWNER_NODE=node2
run CONTAINER_BACKUP 46; no_backup

# Actual snapshot errors are diagnosed, use configured fallbacks, and are
# warnings when protection cannot be confirmed but continuation is enabled.
reset_case; SNAPSHOT_RC=17; BACKUP=true
SNAPSHOT_MESSAGE=$'<root@pam> starting task UPID:fixture\n<root@pam> snapshot container 230: Update_fixture\nstorage task failed\n<root@pam> end task UPID:fixture: FAILED'
run CONTAINER_BACKUP 0; backup_count 1
grep -Fq 'Snapshot creation failed for LXC 230 (exit code 17)' "$OUTPUT"
grep -Fq 'storage task failed' "$OUTPUT"
! grep -Fq 'UPID:' "$OUTPUT"
grep -Fq 'Falling back to backup' "$OUTPUT"
! grep -Eq 'SNAPSHOT_CREATE_FAILED|OPTIONAL_PROTECTION_FAILED' "$OUTPUT"
FINALIZE_JOB_RUNTIME
grep -Fq 'SNAPSHOT_CREATE_FAILED target=lxc:230 exit_code=17' "$LOG_FILE"
[[ "${UPDATE_TARGET_OPTIONAL_WARNINGS[230]}" == true ]]
reset_case; SNAPSHOT_RC=17; BACKUP=true
SNAPSHOT_MESSAGE=$'<root@pam> starting task UPID:fixture\n<root@pam> snapshot VM 930: Update_fixture\nstorage task failed\n<root@pam> end task UPID:fixture: FAILED'
run VM_BACKUP 0; backup_count 1
grep -Fq 'Snapshot creation failed for VM 930 (exit code 17)' "$OUTPUT"
grep -Fq 'storage task failed' "$OUTPUT"
! grep -Fq 'UPID:' "$OUTPUT"
grep -Fq 'Falling back to backup' "$OUTPUT"
! grep -Eq 'SNAPSHOT_CREATE_FAILED|OPTIONAL_PROTECTION_FAILED' "$OUTPUT"
FINALIZE_JOB_RUNTIME
grep -Fq 'SNAPSHOT_CREATE_FAILED target=vm:930 exit_code=17' "$LOG_FILE"
[[ "${UPDATE_TARGET_OPTIONAL_WARNINGS[930]}" == true ]]

reset_case; SNAPSHOT_MESSAGE='snapshot task failed'; SNAPSHOT_RC=17
BACKUP_LXC_MP=false; EXIT_ON_ERROR=false; run CONTAINER_BACKUP 0
[[ "${UPDATE_TARGET_OPTIONAL_WARNINGS[230]}" == true ]]; no_backup
reset_case; SNAPSHOT_MESSAGE='snapshot task failed'; SNAPSHOT_RC=17
EXIT_ON_ERROR=false; run VM_BACKUP 0
[[ "${UPDATE_TARGET_OPTIONAL_WARNINGS[930]}" == true ]]; no_backup
reset_case; SNAPSHOT_MESSAGE='snapshot task failed'; SNAPSHOT_RC=17
BACKUP_LXC_MP=false; run CONTAINER_BACKUP 1
reset_case; SNAPSHOT_MESSAGE='snapshot task failed'; SNAPSHOT_RC=17; run VM_BACKUP 1

# Configured backup failures obey Continue after errors for both guest types.
reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_RC=7; EXIT_ON_ERROR=false
run CONTAINER_BACKUP 0
printf 'simulated-package-update\n' > "$WORK_DIR/package-update-lxc"
grep -Fq 'Backup failed for LXC 230 (exit code 7)' "$OUTPUT"
! grep -Eq 'BACKUP_FAILED|OPTIONAL_PROTECTION_FAILED' "$OUTPUT"
FINALIZE_JOB_RUNTIME
grep -Fq 'BACKUP_FAILED target=lxc:230 exit_code=7' "$LOG_FILE"
[[ "${UPDATE_TARGET_OPTIONAL_WARNINGS[230]}" == true && "$UPDATE_WARNING_REAL" == true ]]
[[ "$UPDATE_FAILURE" == false && "$SAFETY_FAILURE" == false ]]
[[ -s "$WORK_DIR/package-update-lxc" ]]
reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_RC=7
: > "$WORK_DIR/package-update-abort-lxc"
if CONTAINER_BACKUP > "$OUTPUT" 2>&1; then
  printf 'simulated-package-update\n' > "$WORK_DIR/package-update-abort-lxc"
fi
grep -Fq 'Backup failed for LXC 230 (exit code 7)' "$OUTPUT"
! grep -Eq 'BACKUP_FAILED|OPTIONAL_PROTECTION_FAILED' "$OUTPUT"
FINALIZE_JOB_RUNTIME
grep -Fq 'BACKUP_FAILED target=lxc:230 exit_code=7' "$LOG_FILE"
[[ ! -s "$WORK_DIR/package-update-abort-lxc" ]]
reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_RC=7; EXIT_ON_ERROR=false
run VM_BACKUP 0
printf 'simulated-package-update\n' > "$WORK_DIR/package-update-vm"
grep -Fq 'Backup failed for VM 930 (exit code 7)' "$OUTPUT"
! grep -Eq 'BACKUP_FAILED|OPTIONAL_PROTECTION_FAILED' "$OUTPUT"
FINALIZE_JOB_RUNTIME
grep -Fq 'BACKUP_FAILED target=vm:930 exit_code=7' "$LOG_FILE"
[[ "${UPDATE_TARGET_OPTIONAL_WARNINGS[930]}" == true ]]
[[ "$UPDATE_FAILURE" == false && "$SAFETY_FAILURE" == false ]]
[[ -s "$WORK_DIR/package-update-vm" ]]
reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_RC=7
: > "$WORK_DIR/package-update-abort-vm"
run VM_BACKUP 1
grep -Fq 'Backup failed for VM 930 (exit code 7)' "$OUTPUT"
! grep -Eq 'BACKUP_FAILED|OPTIONAL_PROTECTION_FAILED' "$OUTPUT"
FINALIZE_JOB_RUNTIME
grep -Fq 'BACKUP_FAILED target=vm:930 exit_code=7' "$LOG_FILE"
[[ ! -s "$WORK_DIR/package-update-abort-vm" ]]

# stop-mode backup owns a resulting reboot even if vzdump reports failure.
# Continue-after-errors is usable only if the independent post-action probe
# proves the guest operational; unsafe or unknown states remain blocked.
for backup_kind in lxc vm; do
  reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_MODE=stop; BACKUP_RC=7
  EXIT_ON_ERROR=false; GUEST_LIFECYCLE_ORIGINAL_STATE=running
  if [[ "$backup_kind" == lxc ]]; then
    run CONTAINER_BACKUP 0; backup_target=230
  else
    GUEST_LIFECYCLE_TARGET=930; GUEST_LIFECYCLE_KIND=vm
    run VM_BACKUP 0; backup_target=930
  fi
  [[ "$GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART" == true ]]
  POST_BACKUP_BOOT_MARKER=after-authorized-stop-backup
  GUEST_LIFECYCLE_ASSERT_OPERATIONAL "$backup_kind" "$backup_target" post_backup
  [[ "$GUEST_LIFECYCLE_BOOT_MARKER" == after-authorized-stop-backup ]]
  [[ "$GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART" == false ]]

  reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_MODE=stop; BACKUP_RC=7
  EXIT_ON_ERROR=false; GUEST_LIFECYCLE_ORIGINAL_STATE=running
  POST_BACKUP_PROBE_RC=41
  if [[ "$backup_kind" == lxc ]]; then
    run CONTAINER_BACKUP 0; backup_target=230
  else
    GUEST_LIFECYCLE_TARGET=930; GUEST_LIFECYCLE_KIND=vm
    run VM_BACKUP 0; backup_target=930
  fi
  if GUEST_LIFECYCLE_ASSERT_OPERATIONAL "$backup_kind" "$backup_target" post_backup; then
    printf 'unsafe post-backup lifecycle was accepted for %s\n' "$backup_kind" >&2
    exit 1
  fi
  [[ "$GUEST_LIFECYCLE_ERROR" == *'original=running;observed=unsafe:systemd:shutdown.target-active'* ]]
done

# A stop-mode backup can also restart a guest that the update job started
# from an initially stopped state. Its changed boot marker is adopted only
# after readiness and exact operation-bound PVE task reconciliation, leaving
# the updater able to restore the original stopped state. Exercise both guest
# types, both original states, and a terminal backup failure that Continue
# after errors is allowed to continue from when the guest is safe.
for backup_kind in lxc vm; do
  for lifecycle_case in running stopped stopped_backup_failed; do
    reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_MODE=stop
    case "$lifecycle_case" in
      running)
        GUEST_LIFECYCLE_ORIGINAL_STATE=running
        GUEST_LIFECYCLE_STARTED_BY_JOB=false
        ;;
      stopped)
        GUEST_LIFECYCLE_ORIGINAL_STATE=stopped
        GUEST_LIFECYCLE_STARTED_BY_JOB=true
        ;;
      stopped_backup_failed)
        GUEST_LIFECYCLE_ORIGINAL_STATE=stopped
        GUEST_LIFECYCLE_STARTED_BY_JOB=true
        BACKUP_RC=7
        EXIT_ON_ERROR=false
        ;;
    esac
    if [[ "$backup_kind" == lxc ]]; then
      backup_target=230; run CONTAINER_BACKUP 0
    else
      backup_target=930; GUEST_LIFECYCLE_TARGET=$backup_target
      GUEST_LIFECYCLE_KIND=vm; run VM_BACKUP 0
    fi
    [[ "$GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART" == true ]]
    PACKAGE_MUTATION_TARGETS=("$backup_target|$backup_kind|node1")
    PACKAGE_MUTATION_OPERATIONS["$backup_target|$backup_kind|node1"]='uu-op-fixture-stop-backup-01'
    TASK_RECONCILE_STRICT=true
    TASK_RECONCILE_EXPECTED_KIND="$backup_kind"
    TASK_RECONCILE_EXPECTED_TARGET="$backup_target"
    TASK_RECONCILE_EXPECTED_OPERATION='uu-op-fixture-stop-backup-01'
    POST_BACKUP_BOOT_MARKER="after-$backup_kind-$lifecycle_case"
    TASK_RECONCILE_EXPECTED_MARKER="$POST_BACKUP_BOOT_MARKER"
    GUEST_LIFECYCLE_ASSERT_OPERATIONAL "$backup_kind" "$backup_target" post_backup
    [[ "$GUEST_LIFECYCLE_BOOT_MARKER" == "$POST_BACKUP_BOOT_MARKER" ]]
    [[ "$GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART" == false ]]
    [[ "$TASK_RECONCILE_CALLS" -eq 1 ]]
    if [[ "$lifecycle_case" != running ]]; then
      GUEST_LIFECYCLE_MAY_RESTORE_STOPPED "$backup_kind" "$backup_target"
    fi
  done
done

# A restart not owned by an authorized stop-mode backup remains a lifecycle
# failure. In particular BACKUP=false and a stopped target without an
# updater-owned start cannot authorize a changed guest boot marker.
for backup_kind in lxc vm; do
  reset_case; SNAPSHOT=false; BACKUP=false; BACKUP_MODE=stop
  GUEST_LIFECYCLE_ORIGINAL_STATE=stopped
  GUEST_LIFECYCLE_STARTED_BY_JOB=true
  if [[ "$backup_kind" == lxc ]]; then
    backup_target=230; run CONTAINER_BACKUP 0
  else
    backup_target=930; GUEST_LIFECYCLE_TARGET=$backup_target
    GUEST_LIFECYCLE_KIND=vm; run VM_BACKUP 0
  fi
  [[ "$GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART" == false ]]
  POST_BACKUP_BOOT_MARKER=unowned-restart
  if GUEST_LIFECYCLE_ASSERT_OPERATIONAL "$backup_kind" "$backup_target" post_backup; then
    printf 'unauthorized boot identity change accepted for %s\n' "$backup_kind" >&2
    exit 1
  fi
  [[ "$GUEST_LIFECYCLE_ERROR" == *post_backup_boot_identity_changed* ]]
  [[ "$TASK_RECONCILE_CALLS" -eq 0 ]]

  reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_MODE=stop
  GUEST_LIFECYCLE_ORIGINAL_STATE=stopped
  GUEST_LIFECYCLE_STARTED_BY_JOB=false
  if [[ "$backup_kind" == lxc ]]; then
    backup_target=230; run CONTAINER_BACKUP 0
  else
    backup_target=930; GUEST_LIFECYCLE_TARGET=$backup_target
    GUEST_LIFECYCLE_KIND=vm; run VM_BACKUP 0
  fi
  [[ "$GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART" == false ]]
  POST_BACKUP_BOOT_MARKER=unowned-stopped-restart
  if GUEST_LIFECYCLE_ASSERT_OPERATIONAL "$backup_kind" "$backup_target" post_backup; then
    printf 'unowned stopped-guest restart accepted for %s\n' "$backup_kind" >&2
    exit 1
  fi
  [[ "$GUEST_LIFECYCLE_ERROR" == *post_backup_boot_identity_changed* ]]
  [[ "$TASK_RECONCILE_CALLS" -eq 0 ]]
done

# No protection runs when both options are disabled. The retired mount-point
# option is never consulted or treated as authorization.
reset_case; SNAPSHOT=false; BACKUP=false; BACKUP_LXC_MP=true; MP_LINES=true
run CONTAINER_BACKUP 0; no_backup; ! grep -q '^snapshot ' "$CALL_LOG"
reset_case; SNAPSHOT=false; BACKUP=false; run VM_BACKUP 0
no_backup; ! grep -q '^snapshot ' "$CALL_LOG"

# A real configured-backup failure that is continued marks the successful
# package update as completed_with_warnings; unsupported-only snapshots do not.
reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_RC=7; EXIT_ON_ERROR=false
run CONTAINER_BACKUP 0
FIXTURE_PENDING=4; UPDATE_PENDING_BEFORE=(); RECORDED_STATUS=''
RECORD_UPDATE_RESULT 230 success 0
[[ "$RECORDED_STATUS" == completed_with_warnings ]]
reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_RC=7; EXIT_ON_ERROR=false
run VM_BACKUP 0
FIXTURE_PENDING=4; UPDATE_PENDING_BEFORE=(); RECORDED_STATUS=''
RECORD_UPDATE_RESULT 930 success 0
[[ "$RECORDED_STATUS" == completed_with_warnings ]]
reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_RC=7; EXIT_ON_ERROR=false
run VM_BACKUP 0
FIXTURE_PENDING=0; UPDATE_PENDING_BEFORE=(); RECORDED_STATUS=''
RECORD_UPDATE_RESULT 930 success 0
[[ "$RECORDED_STATUS" == completed_with_warnings ]]

# A legacy mount-point setting cannot trigger inspection or backup, even when
# its former configuration probe would have failed.
reset_case; BACKUP_LXC_MP=true; MP_LINES=true; CONFIG_RC=5; run CONTAINER_BACKUP 0; no_backup
! grep -q '^config-read ' "$CALL_LOG"

# Even a requested snapshot must not run when the canonical guest owner is
# remote or cannot be resolved from this worker. This is a critical identity
# guard, not an optional-protection error eligible for continue-after-errors.
reset_case; FIXTURE_OWNER_NODE=node2
if CONTAINER_BACKUP >"$OUTPUT" 2>&1; then
  printf 'snapshot ran for a guest owned by another node\n' >&2; exit 1
else
  [[ "$?" -eq 41 ]]
fi
! grep -q '^snapshot ' "$CALL_LOG"
[[ "$SAFETY_FAILURE" == true ]]
reset_case; FIXTURE_RESOLVE_RC=46
if CONTAINER_BACKUP >"$OUTPUT" 2>&1; then
  printf 'snapshot ran without canonical guest identity\n' >&2; exit 1
else
  [[ "$?" -eq 41 ]]
fi
! grep -q '^snapshot ' "$CALL_LOG"
[[ "$SAFETY_FAILURE" == true ]]

# Storage selection failure is also a configured-backup failure and uses the
# same continue/abort policy without pretending that a backup ran.
reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_STORAGE_RC=6; EXIT_ON_ERROR=false
run CONTAINER_BACKUP 0; no_backup
grep -Fq 'Continue after errors is enabled' "$OUTPUT"
! grep -Fq 'OPTIONAL_PROTECTION_FAILED' "$OUTPUT"
FINALIZE_JOB_RUNTIME
grep -Fq 'OPTIONAL_PROTECTION_FAILED target=lxc:230 reason=backup_storage_unavailable' "$LOG_FILE"
[[ "${UPDATE_TARGET_OPTIONAL_WARNINGS[230]-unset}" == true ]]
reset_case; SNAPSHOT=false; BACKUP=true; BACKUP_STORAGE_RC=6; run VM_BACKUP 1
no_backup

# Preserve the prior source guards for per-run runtime isolation.
grep -Fq 'TEMP_STATE_DIR="${UU_TEMP_STATE_DIR:-$LOCAL_FILES/temp}"' "$ROOT_DIR/update.sh"
grep -Fq '"$TEMP_STATE_DIR/var"' "$ROOT_DIR/update.sh"
grep -Fq '"$LOCAL_FILES/exit/error.sh"' "$ROOT_DIR/ultimate-updater"
grep -Fq '$remote_update_dir/exit/$(basename -- "$source")' "$ROOT_DIR/ultimate-updater"
! grep -Eq '^[[:space:]]*BACKUP=true([[:space:]]|$)' "$ROOT_DIR/update.sh"

printf 'snapshot/backup semantics tests: PASS (LXC/VM policy matrix)\n'
