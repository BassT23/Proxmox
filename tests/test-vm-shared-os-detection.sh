#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

# Execute the real check lifecycle probe with the shared runtime helper;
# every Proxmox/QGA operation is mocked.
# shellcheck source=/dev/null
source "$ROOT_DIR/target-runtime.sh"
awk '/^CHECK_GUEST_LIFECYCLE_PROBE\(\)/ {copy=1} /^CHECK_GUEST_LIFECYCLE_VERIFY_TASK_GUARD\(\)/ {if(copy) exit} copy' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/check-probe.sh"
# shellcheck source=/dev/null
source "$WORK_DIR/check-probe.sh"

LOCAL_FILES="$WORK_DIR/etc"
mkdir -p "$LOCAL_FILES/VMs"
PROXMOX_GUEST_LIFECYCLE_PROBE_SCRIPT() { printf 'fixture-probe\n'; }
INTERNAL_SSH_TARGET_STATE() { return 1; }
CHECK_GUEST_LIFECYCLE_VERIFY_TASK_GUARD() { return 0; }
timeout() { shift; "$@"; }
qm() {
  case "${1:-}" in
    status) printf 'status: running\n' ;;
    config) printf 'ostype: win11\nagent: enabled=1\n' ;;
    agent) [[ "${2:-}" == 950 && "${3:-}" == ping ]] ;;
    *) return 2 ;;
  esac
}
QEMU_GUEST_EXEC_READONLY() {
  printf '%s\n' "$*" >> "$WORK_DIR/qga-args"
  # This is the QGA helper's global result contract; the caller under test
  # consumes these values after the mocked function returns. ShellCheck cannot
  # see across the extracted production function and this mock boundary.
  # shellcheck disable=SC2034
  QEMU_EXEC_TRANSPORT_RC=0
  # shellcheck disable=SC2034
  QEMU_EXEC_EXITCODE=0
  QEMU_EXEC_STDOUT='UU_GUEST_READY|windows|fixture-boot-marker'
  # shellcheck disable=SC2034
  QEMU_EXEC_STDERR=''
  # shellcheck disable=SC2034
  QEMU_EXEC_OUTPUT="$QEMU_EXEC_STDOUT"
}

CHECK_SKIP_TASK_GUARD_RECONCILE=true CHECK_GUEST_LIFECYCLE_PROBE vm 950 > "$WORK_DIR/probe-output"
grep -Fq 'UU_GUEST_READY|windows|fixture-boot-marker' "$WORK_DIR/probe-output"
grep -Fq 'powershell.exe' "$WORK_DIR/qga-args"
grep -Fq 'EncodedCommand' "$WORK_DIR/qga-args"
if grep -Fq 'sh -c' "$WORK_DIR/qga-args"; then
  echo 'Windows check lifecycle probe used the Linux shell path' >&2
  exit 1
fi

# PowerShell output uses CRLF line endings. The probe must still be accepted,
# and the carriage return must not become part of the boot marker.
QEMU_GUEST_EXEC_READONLY() {
  # shellcheck disable=SC2034
  QEMU_EXEC_TRANSPORT_RC=0
  # shellcheck disable=SC2034
  QEMU_EXEC_EXITCODE=0
  QEMU_EXEC_STDOUT=$'UU_GUEST_READY|windows|fixture-boot-marker\r\n'
  # shellcheck disable=SC2034
  QEMU_EXEC_STDERR=''
  # shellcheck disable=SC2034
  QEMU_EXEC_OUTPUT="$QEMU_EXEC_STDOUT"
}
CHECK_SKIP_TASK_GUARD_RECONCILE=true CHECK_GUEST_LIFECYCLE_PROBE vm 950 > "$WORK_DIR/probe-output-crlf"
grep -Fxq 'UU_GUEST_READY|windows|fixture-boot-marker' "$WORK_DIR/probe-output-crlf"
if grep -q $'\r' "$WORK_DIR/probe-output-crlf"; then
  echo 'Windows lifecycle probe kept the carriage return in its output' >&2
  exit 1
fi

[[ $(grep -c '^VM_IS_WINDOWS()' "$ROOT_DIR/target-runtime.sh") -eq 1 ]]
if grep -q '^VM_IS_WINDOWS()' "$ROOT_DIR/update.sh"; then
  echo 'VM_IS_WINDOWS remains duplicated in update.sh' >&2
  exit 1
fi

echo 'shared VM OS detection check/update regression: PASS'
