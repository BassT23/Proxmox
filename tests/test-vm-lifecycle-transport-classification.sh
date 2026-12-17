#!/usr/bin/env bash
# Exercise the shared production lifecycle transport selector and update error
# classification with mocked Proxmox, SSH, and QGA commands only.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/files/VMs"
LOCAL_FILES="$WORK_DIR/files"
printf 'IP="fixture.invalid"\nUSER="root"\nSSH_VM_PORT="22"\n' > "$LOCAL_FILES/VMs/950"
export LOCAL_FILES

source "$ROOT_DIR/target-runtime.sh"

extract_function() {
  local name="$1"
  awk -v name="$name" '$0 ~ ("^" name "[[:space:]]*\\(\\)[[:space:]]*\\{") {copy=1} copy{print} copy && /^}/{exit}' \
    "$ROOT_DIR/update.sh" >> "$WORK_DIR/update-functions.sh"
}
: > "$WORK_DIR/update-functions.sh"
for function_name in GUEST_LIFECYCLE_PROBE_OBSERVATION GUEST_LIFECYCLE_PROBE_CLASSIFICATION \
  GUEST_LIFECYCLE_PROBE_TRANSPORT GUEST_LIFECYCLE_PROBE_MARKER \
  GUEST_LIFECYCLE_SET_FAILURE_CLASS GUEST_LIFECYCLE_ASSERT_OPERATIONAL \
  GUEST_LIFECYCLE_MUTATION_GUARD; do
  extract_function "$function_name"
done
source "$WORK_DIR/update-functions.sh"
GUEST_LIFECYCLE_PROBE() { PROXMOX_GUEST_LIFECYCLE_PROBE "$@"; }

QGA_CONFIG=true
QGA_PING=true
QGA_MODE=ready
QGA_CALLS=0
SSH_MODE=ready
SSH_CALLS=0
WINDOWS_VM=false
timeout() { shift; "$@"; }
VM_IS_WINDOWS() { [[ "$WINDOWS_VM" == true ]]; }
qm() {
  case "$1" in
    status) printf 'status: running\n' ;;
    config) printf 'ostype: l26\n'; [[ "$QGA_CONFIG" != true ]] || printf 'agent: enabled=1\n' ;;
    agent) [[ "$QGA_PING" == true ]] ;;
    *) return 1 ;;
  esac
}
INTERNAL_SSH_TARGET_STATE() {
  case "${SSH_CONFIG_STATE:-enabled}" in
    enabled) return 0 ;;
    disabled) return 1 ;;
    invalid) return 2 ;;
    absent) return 3 ;;
  esac
}
# These resolved values are consumed by the shared probe from the sourced
# production runtime helper.
# shellcheck disable=SC2034
INTERNAL_SSH_RESOLVE_VM() {
  INTERNAL_SSH_ENABLED=true INTERNAL_SSH_HOST="${2:-fixture.invalid}" \
    INTERNAL_SSH_USER="${3:-root}" INTERNAL_SSH_PORT="${4:-22}"
  return 0
}
INTERNAL_SSH_USE_IDENTITY() { :; }
RUN_SSH_COMMAND() {
  SSH_CALLS=$((SSH_CALLS + 1))
  printf 'ssh\n' >> "$WORK_DIR/ssh.calls"
  case "$SSH_MODE" in
    ready) printf 'UU_GUEST_READY|systemd|boot-ssh\n'; return 0 ;;
    ready-b) printf 'UU_GUEST_READY|systemd|boot-b\n'; return 0 ;;
    unsafe) printf 'UU_GUEST_UNSAFE|systemd|shutdown.target-active\n'; return 41 ;;
    unknown) printf 'UU_GUEST_UNKNOWN|systemd|starting\n'; return 44 ;;
    transport) return 255 ;;
  esac
}
# These globals implement the production QGA guest-exec result contract across
# the dynamically sourced helper boundary.
# shellcheck disable=SC2034
QEMU_GUEST_EXEC_READONLY() {
  QGA_CALLS=$((QGA_CALLS + 1))
  printf 'qga\n' >> "$WORK_DIR/qga.calls"
  QEMU_EXEC_STDOUT="" QEMU_EXEC_STDERR="" QEMU_EXEC_OUTPUT="" QEMU_EXEC_EXITCODE=0 QEMU_EXEC_TRANSPORT_RC=0
  case "$QGA_MODE" in
    ready) QEMU_EXEC_STDOUT='UU_GUEST_READY|systemd|boot-qga' ;;
    ready-b) QEMU_EXEC_STDOUT='UU_GUEST_READY|systemd|boot-b' ;;
    guest-unknown) QEMU_EXEC_STDOUT='UU_GUEST_UNKNOWN|systemd|starting'; QEMU_EXEC_EXITCODE=44 ;;
    guest-exec-unavailable) QEMU_EXEC_OUTPUT='guest-exec unavailable'; QEMU_EXEC_TRANSPORT_RC=1 ;;
    transport) QEMU_EXEC_OUTPUT='QGA transport timeout'; QEMU_EXEC_TRANSPORT_RC=124 ;;
  esac
}

probe_class() { awk -F'|' '/^UU_GUEST_PROBE_CLASS\|/ {print $2; exit}' "$1"; }
probe_transport() { awk -F'|' '/^UU_GUEST_TRANSPORT\|/ {print $2; exit}' "$1"; }
reset_state() {
  SSH_CONFIG_STATE=enabled SSH_MODE=ready QGA_CONFIG=true QGA_PING=true QGA_MODE=ready
  QGA_CALLS=0 SSH_CALLS=0
  : > "$WORK_DIR/ssh.calls"; : > "$WORK_DIR/qga.calls"
}
call_count() { wc -l < "$WORK_DIR/$1.calls"; }
run_probe() {
  local preferred="$1" output rc=0
  if output=$(PROXMOX_GUEST_LIFECYCLE_PROBE vm 950 "$preferred"); then rc=0; else rc=$?; fi
  printf '%s\n' "$output" > "$WORK_DIR/probe.out"
  printf '%s' "$rc"
}

# SSH is the configured-preference path; after a transport failure the common
# selector verifies QGA guest-exec (not only ping) and may select it.
reset_state
SSH_MODE=transport
[[ "$(run_probe auto)" == 0 ]]
[[ "$(probe_transport "$WORK_DIR/probe.out")" == qga ]]
[[ "$(call_count qga)" -eq 1 ]]

# QGA ping can succeed while guest-exec transport is unavailable. The
# explicitly QGA-first probe then falls back only to a configured SSH path.
reset_state
QGA_MODE=guest-exec-unavailable
[[ "$(run_probe auto:qga)" == 0 ]]
[[ "$(probe_transport "$WORK_DIR/probe.out")" == ssh ]]
[[ "$(call_count ssh)" -eq 1 && "$(call_count qga)" -eq 1 ]]

# An unknown guest observation is not a transport failure and must not trigger
# fallback. An explicitly unsafe observation is likewise terminal.
reset_state
QGA_MODE=guest-unknown
[[ "$(run_probe auto:qga)" == 44 ]]
[[ "$(probe_class "$WORK_DIR/probe.out")" == unverified ]]
[[ "$(call_count ssh)" -eq 0 ]]
reset_state
QGA_MODE=ready SSH_MODE=unsafe
[[ "$(run_probe auto)" == 41 ]]
[[ "$(probe_class "$WORK_DIR/probe.out")" == unsafe ]]
[[ "$(call_count qga)" -eq 0 ]]

reset_state
SSH_MODE=transport QGA_PING=false
[[ "$(run_probe auto)" == 44 ]]
[[ "$(probe_class "$WORK_DIR/probe.out")" == transport_unavailable ]]
reset_state
SSH_CONFIG_STATE=disabled QGA_CONFIG=false
[[ "$(run_probe auto)" == 44 ]]
[[ "$(probe_class "$WORK_DIR/probe.out")" == transport_unavailable ]]

# A successful probe on a different transport cannot silently adopt a changed
# guest boot identity, and task guards remain a distinct fail-closed class.
reset_state
output=$(PROXMOX_GUEST_LIFECYCLE_PROBE vm 950 auto)
GUEST_LIFECYCLE_KIND=vm GUEST_LIFECYCLE_TARGET=950 GUEST_LIFECYCLE_BOOT_MARKER=boot-ssh
GUEST_LIFECYCLE_ORIGINAL_STATE=running
QGA_MODE=ready-b
if GUEST_LIFECYCLE_ASSERT_OPERATIONAL vm 950 transport_fallback qga; then
  echo 'a changed boot identity was accepted during transport switch' >&2
  exit 1
fi
[[ "$GUEST_LIFECYCLE_FAILURE_CODE" == LIFECYCLE_UNSAFE_STATE ]]

# A successful SSH readiness probe must not authorize the QGA mutation path.
# The mutation guard is required to probe precisely the transport used by the
# mutating dispatcher, even when SSH is also configured and reachable.
reset_state
# These globals are read by the extracted production guard function; ShellCheck
# cannot follow that source boundary in this fixture.
# shellcheck disable=SC2034
CVM=true VM=950 GUEST_LIFECYCLE_KIND=vm GUEST_LIFECYCLE_TARGET=950 \
  GUEST_LIFECYCLE_BOOT_MARKER=boot-ssh GUEST_LIFECYCLE_ORIGINAL_STATE=running
GUEST_LIFECYCLE_FAILURE_CODE=""
GUEST_LIFECYCLE_ABORT_UPDATE() { :; }
QGA_CONFIG=false
if GUEST_LIFECYCLE_MUTATION_GUARD qga; then
  echo 'SSH readiness incorrectly authorized an unavailable QGA mutation path' >&2
  exit 1
fi
[[ "$GUEST_LIFECYCLE_FAILURE_CODE" == LIFECYCLE_TRANSPORT_UNAVAILABLE ]]
[[ "$(call_count ssh)" -eq 0 && "$(call_count qga)" -eq 0 ]]

PROXMOX_TASK_TARGET_UNVERIFIED() {
  [[ -n "${PROXMOX_TASK_UNVERIFIED_TARGETS[$1:$2]:-}" ]]
}
declare -A PROXMOX_TASK_UNVERIFIED_TARGETS=([vm:950]=fixture_guard)
if GUEST_LIFECYCLE_ASSERT_OPERATIONAL vm 950 before_mutation qga; then
  echo 'an unresolved task guard did not block the probe' >&2
  exit 1
fi
[[ "$GUEST_LIFECYCLE_FAILURE_CODE" == LIFECYCLE_TASK_GUARD_BLOCKED ]]

printf '%s\n' 'shared VM lifecycle transport and classification tests: PASS'
