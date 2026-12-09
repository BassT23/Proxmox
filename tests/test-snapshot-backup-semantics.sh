#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034,SC2016,SC2251 # Extracted functions consume fixture globals; grep assertions intentionally match literal fragments and assert absence.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
FUNCTIONS="$WORK_DIR/functions.sh"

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
CAPTURE_UPDATE_PENDING_BEFORE() { UPDATE_PENDING_BEFORE["$1"]="$FIXTURE_PENDING"; }
STATUS_MODEL_UPDATE_RESULT() { RECORDED_STATUS="$2"; }
pct() {
  case "${1:-}" in
    config) [[ "$MP_LINES" == true ]] && printf 'mp0: /data\n'; return "$CONFIG_RC" ;;
    listsnapshot) printf '%s\n' "${SNAPSHOT_LISTING:-}"; return "${LIST_RC:-0}" ;;
    delsnapshot) printf 'pct %s\n' "$*" >> "$CALL_LOG"; return "${DELETE_RC:-0}" ;;
  esac
}
qm() {
  case "${1:-}" in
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
reset_case() {
  : > "$CALL_LOG"; : > "$OUTPUT"
  : > "$LOG_FILE"
  SNAPSHOT=true; SNAPSHOT_RC=255; SNAPSHOT_MESSAGE='snapshot feature is not available'
  BACKUP=false; BACKUP_LXC_MP=false; EXIT_ON_ERROR=true; MP_LINES=false; CONFIG_RC=0
  BACKUP_RC=0; BACKUP_STORAGE_RC=0; BACKUP_STORAGE=pbs; BACKUP_MODE=stop
  DELETE_RC=0; LIST_RC=0; SNAPSHOT_LISTING=''
  CONTAINER=230; VM=930; KEEP_SNAPSHOT=3
  UPDATE_TARGET_OPTIONAL_WARNINGS=(); OPTIONAL_PROTECTION_DIAGNOSTICS=()
  UPDATE_WARNING=false; UPDATE_WARNING_REAL=false
  UPDATE_PENDING_BEFORE=(); FIXTURE_PENDING=0; RECORDED_STATUS=''
  UPDATE_FAILURE=false; SAFETY_FAILURE=false; PROXMOX_CAPTURE_OUTPUT=''
}
run() {
  local function_name="$1" expected="$2" rc=0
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
reset_case; BACKUP_LXC_MP=false; run CONTAINER_BACKUP 0; no_backup
[[ "$UPDATE_WARNING" == false && "$UPDATE_WARNING_REAL" == false ]]
grep -Fq 'Snapshots are not supported for LXC 230' "$OUTPUT"
grep -Fq 'Continuing without snapshot' "$OUTPUT"
assert_before 'Snapshots are not supported for LXC 230' 'Continuing without snapshot'
! grep -Eq 'SNAPSHOT_UNSUPPORTED|OPTIONAL_PROTECTION_FAILED' "$OUTPUT"
FINALIZE_JOB_RUNTIME
grep -Fq 'SNAPSHOT_UNSUPPORTED target=lxc:230' "$LOG_FILE"
reset_case; EXIT_ON_ERROR=false; run VM_BACKUP 0; no_backup; [[ "$UPDATE_WARNING" == false ]]
grep -Fq 'Snapshots are not supported for VM 930' "$OUTPUT"
grep -Fq 'Continuing without snapshot' "$OUTPUT"
assert_before 'Snapshots are not supported for VM 930' 'Continuing without snapshot'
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
reset_case; SNAPSHOT_RC=0; SNAPSHOT_MESSAGE='snapshot created'; SNAPSHOT_LISTING=$'Update_a\nUpdate_b\nUpdate_c\nUpdate_d'; DELETE_RC=8
run CONTAINER_BACKUP 0
grep -Fq 'Could not delete old snapshot Update_a for LXC 230 (exit code 8)' "$OUTPUT"
! grep -Fq '✅' "$OUTPUT"
grep -Fq 'SNAPSHOT_DELETE_FAILED target=lxc:230 snapshot=Update_a exit_code=8' <<<"${OPTIONAL_PROTECTION_DIAGNOSTICS[*]}"
reset_case; SNAPSHOT_RC=0; SNAPSHOT_MESSAGE='snapshot created'; LIST_RC=9; SNAPSHOT_LISTING='storage listing failed'
run CONTAINER_BACKUP 0
grep -Fq 'Could not list old snapshots for LXC 230 (exit code 9): storage listing failed' "$OUTPUT"
! grep -Fq 'Done' "$OUTPUT"
grep -Fq 'SNAPSHOT_LIST_FAILED target=lxc:230 exit_code=9' <<<"${OPTIONAL_PROTECTION_DIAGNOSTICS[*]}"

# The explicit LXC mount-point fallback and regular configured backups remain.
reset_case; BACKUP_LXC_MP=true; MP_LINES=true; run CONTAINER_BACKUP 0; backup_count 1
grep -Fq -- '--notes-template {{guestname}} - Ultimate-Updater' "$CALL_LOG"
[[ "$UPDATE_WARNING" == false ]]
grep -Fq 'Snapshots are not supported for LXC 230' "$OUTPUT"
grep -Fq 'Falling back to backup' "$OUTPUT"
assert_before 'Snapshots are not supported for LXC 230' 'Falling back to backup'
! grep -Fq 'Continuing without snapshot' "$OUTPUT"
reset_case; BACKUP=true; run CONTAINER_BACKUP 0; backup_count 1
grep -Fq 'Falling back to backup' "$OUTPUT"
reset_case; BACKUP=true; run VM_BACKUP 0; backup_count 1
grep -Fq 'Falling back to backup' "$OUTPUT"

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
if VM_BACKUP > "$OUTPUT" 2>&1; then
  printf 'simulated-package-update\n' > "$WORK_DIR/package-update-abort-vm"
fi
grep -Fq 'Backup failed for VM 930 (exit code 7)' "$OUTPUT"
! grep -Eq 'BACKUP_FAILED|OPTIONAL_PROTECTION_FAILED' "$OUTPUT"
FINALIZE_JOB_RUNTIME
grep -Fq 'BACKUP_FAILED target=vm:930 exit_code=7' "$LOG_FILE"
[[ ! -s "$WORK_DIR/package-update-abort-vm" ]]

# No protection runs when both options are disabled. The explicit mount-point
# option is only a fallback when a requested snapshot cannot be created.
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

# Failure to inspect the configured LXC fallback is not mistaken for no mount.
reset_case; BACKUP_LXC_MP=true; CONFIG_RC=5; EXIT_ON_ERROR=false
run CONTAINER_BACKUP 0
grep -Fq 'Could not inspect LXC mount points' "$OUTPUT"
! grep -Fq 'LXC_MOUNTPOINT_FALLBACK_CHECK_FAILED' "$OUTPUT"
FINALIZE_JOB_RUNTIME
grep -Fq 'LXC_MOUNTPOINT_FALLBACK_CHECK_FAILED target=230 exit_code=5' "$LOG_FILE"
[[ "${UPDATE_TARGET_OPTIONAL_WARNINGS[230]}" == true ]]
reset_case; BACKUP_LXC_MP=true; CONFIG_RC=5; run CONTAINER_BACKUP 1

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

printf 'snapshot/backup semantics tests: PASS (LXC/VM policy matrix)\n'
