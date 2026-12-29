#!/bin/bash
set -euo pipefail

ROOT_DIR=$(dirname -- "${BASH_SOURCE[0]}")/..
ROOT_DIR=$(cd -- "$ROOT_DIR" && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

mkdir -p "$WORK_DIR/local/temp"
cat > "$WORK_DIR/pct" <<'EOF'
#!/bin/bash
case "${1:-}" in
  list) printf 'VMID Status\n912 stopped\n' ;;
  config) printf 'ostype: debian\nhostname: fixture-912\n' ;;
  status) cat "$PCT_STATE" ;;
  start) printf 'status: running\n' > "$PCT_STATE" ;;
  shutdown) exit 1 ;;
  exec) printf 'UU_GUEST_READY|linux-non-systemd|fixture-boot-marker\n' ;;
  *) exit 0 ;;
esac
EOF
chmod 750 "$WORK_DIR/pct"
printf 'status: stopped\n' > "$WORK_DIR/pct-state"
export PCT_STATE="$WORK_DIR/pct-state"

awk '/^## Container ##$/{copy=1} /^# Container Check$/{exit} copy' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/container-check.sh"

# Load the actual lifecycle/preflight helpers from check-updates.sh. PVE and
# guest execution remain isolated by the pct and task-boundary mocks below.
extract_check_function() {
  local function_name="$1"
  awk -v wanted="$function_name" '
    $0 == wanted "() {" { copying = 1 }
    copying { print }
    copying && $0 == "}" { exit }
  ' "$ROOT_DIR/check-updates.sh"
}
for function_name in \
  CHECK_REMOTE_TARGET_PHASE \
  CHECK_PROXMOX_GUEST_PREFLIGHT \
  CHECK_GUEST_LIFECYCLE_PROBE \
  CHECK_GUEST_LIFECYCLE_VERIFY_TASK_GUARD \
  CHECK_GUEST_LIFECYCLE_READINESS_ONLY \
  CHECK_RECONCILE_EXISTING_TASK \
  CHECK_RESTORE_STOPPED_GUEST \
  CHECK_RECORD_LIFECYCLE_FAILURE; do
  extract_check_function "$function_name" >> "$WORK_DIR/check-lifecycle-functions.sh"
done

PATH="$WORK_DIR:$PATH" bash -c '
  set -euo pipefail
  LOCAL_FILES="$1/local"
  CHECK_TEMP_DIR="$1/local/temp"
  mkdir -p -- "$CHECK_TEMP_DIR"
  source "$2/target-runtime.sh"
  source "$1/check-lifecycle-functions.sh"
  source "$1/container-check.sh"
  CONTAINERS=""
  STOPPED=true
  ONLY=""
  EXCLUDED=""
  RD=""
  CL=""
  CHECK_FAILURE=0
  CHECK_RECOVERED_TASK_ORIGINAL_STATE=unknown
  CHECK_RECOVERED_TASK_BOOT_MARKER=""
  guest_id_matches() { return 1; }
  PROXMOX_TASK_GUARD_RECONCILE() {
    [[ "$1" == lxc && "$2" == 912 && "$4" == Proxmox-Test-1 ]] || return 91
    PROXMOX_TASK_LAST_DIAGNOSTIC=none
    return 0
  }
  RUN_PROXMOX_COMMAND() { "$@"; }
  CHECK_CONTAINER() { printf "checked:%s\n" "$1" >> "$LOCAL_FILES/check-calls"; }
  mark_check_hard_failure() { printf "hard-failure\n" >> "$LOCAL_FILES/check-calls"; }
  cluster_target_guest_name() { printf "fixture-912\n"; }
  STATUS_MODEL_NODE="Proxmox-Test-1"
  STATUS_MODEL_GUEST_NAME=""
  STATUS_MODEL_RECORD() { printf "%s\n" "$*" > "$LOCAL_FILES/lifecycle-record"; }
  check_rc=0
  CONTAINER_CHECK_START || check_rc=$?
  [[ "$check_rc" -eq 0 ]]
  [[ "$CHECK_FAILURE" -eq 1 ]]
  grep -Fq "LIFECYCLE_RESTORE_FAILED" "$LOCAL_FILES/lifecycle-record"
' _ "$WORK_DIR" "$ROOT_DIR"

# shellcheck disable=SC2016 # assert the literal forbidden shell fragment.
if grep -Fq 'RUN_SSH_COMMAND "$IP" "$SSH_VM_PORT" "$USER" "reboot"' "$ROOT_DIR/check-updates.sh"; then
  echo 'check path still reboots guests' >&2
  exit 1
fi
echo 'lxc lifecycle failure fixture: PASS'
