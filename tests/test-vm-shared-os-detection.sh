#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

# Execute the real check lifecycle probe with the shared runtime helper;
# every Proxmox/QGA operation is mocked.
# shellcheck source=/dev/null
source "$ROOT_DIR/target-runtime.sh"
extract_function() {
  local source_file="$1" function_name="$2"
  awk -v name="$function_name" \
    'index($0, name "() {") == 1 { found=1 } found { print } found && $0 == "}" { exit }' \
    "$source_file"
}
extract_function "$ROOT_DIR/check-updates.sh" CHECK_GUEST_LIFECYCLE_PROBE > "$WORK_DIR/check-probe.sh"
for function_name in reboot_probe_vm_ssh reboot_guest_template_guard reboot_windows_probe_encoded reboot_guest_probe wait_for_explicit_guest_reboot; do
  extract_function "$ROOT_DIR/job-runner.sh" "$function_name" >> "$WORK_DIR/check-probe.sh"
done
# shellcheck source=/dev/null
source "$WORK_DIR/check-probe.sh"

LOCAL_FILES="$WORK_DIR/etc"
mkdir -p "$LOCAL_FILES/VMs"
PROXMOX_GUEST_LIFECYCLE_PROBE_SCRIPT() { printf 'fixture-probe\n'; }
INTERNAL_SSH_TARGET_STATE() { return 1; }
CHECK_GUEST_LIFECYCLE_VERIFY_TASK_GUARD() { return 0; }
timeout() { shift; "$@"; }
FIXTURE_PROBE_OUTPUT='UU_GUEST_READY|windows|fixture-boot-marker'
FIXTURE_PROBE_EXITCODE=0
FIXTURE_SSH_EXITCODE=0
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
  QEMU_EXEC_EXITCODE="$FIXTURE_PROBE_EXITCODE"
  QEMU_EXEC_STDOUT="$FIXTURE_PROBE_OUTPUT"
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

# The production parser must accept LF, CRLF, mixed line endings and output
# without a final newline through both QGA and SSH, while preserving the exact
# boot marker for subsequent lifecycle comparisons.
RUN_SSH_COMMAND() {
  printf '%s' "$FIXTURE_PROBE_OUTPUT"
  return "$FIXTURE_SSH_EXITCODE"
}
cat > "$LOCAL_FILES/VMs/950" <<'PROFILE'
IP="192.0.2.95"
USER="root"
SSH_VM_PORT="22"
PROFILE
INTERNAL_SSH_TARGET_STATE() { return 3; }

assert_probe_ready() {
  local transport="$1" expected_marker="$2" result rc
  if result=$(CHECK_SKIP_TASK_GUARD_RECONCILE=true CHECK_GUEST_LIFECYCLE_PROBE vm 950 "$transport"); then
    rc=0
  else
    rc=$?
  fi
  [[ "$rc" -eq 0 ]] || { printf '%s probe marker=%s rc=%s, expected ready\n' "$transport" "$expected_marker" "$rc" >&2; return 1; }
  grep -Fxq "UU_GUEST_READY|windows|$expected_marker" <<< "$result"
}

FIXTURE_PROBE_OUTPUT=$'UU_GUEST_READY|windows|qga-crlf-marker\r\n'
assert_probe_ready qga qga-crlf-marker
FIXTURE_PROBE_OUTPUT=$'UU_GUEST_READY|windows|ssh-crlf-marker\r\n'
assert_probe_ready ssh ssh-crlf-marker
FIXTURE_PROBE_OUTPUT='UU_GUEST_READY|windows|lf-marker'
assert_probe_ready qga lf-marker
FIXTURE_PROBE_OUTPUT=$'diagnostic|windows|mixed\nUU_GUEST_READY|windows|mixed-marker\r\n'
assert_probe_ready qga mixed-marker
FIXTURE_PROBE_OUTPUT='UU_GUEST_READY|windows|no-final-newline'
assert_probe_ready ssh no-final-newline
FIXTURE_PROBE_OUTPUT=$'UU_GUEST_READY|windows|ssh-command-failed\r\n'
FIXTURE_SSH_EXITCODE=44
if CHECK_SKIP_TASK_GUARD_RECONCILE=true CHECK_GUEST_LIFECYCLE_PROBE vm 950 ssh >/dev/null; then
  echo 'lifecycle parser accepted output from a failed SSH guest command' >&2
  exit 1
else
  [[ "$?" -eq 44 ]]
fi
FIXTURE_SSH_EXITCODE=0

# A bare CR inside a marker is malformed, not a line-ending delimiter. It
# must remain visible to the strict marker parser and fail closed.
FIXTURE_PROBE_OUTPUT=$'UU_GUEST_READY|windows|embedded\r-carriage-return\n'
if CHECK_SKIP_TASK_GUARD_RECONCILE=true CHECK_GUEST_LIFECYCLE_PROBE vm 950 qga >/dev/null; then
  echo 'lifecycle parser accepted an embedded carriage return in a boot marker' >&2
  exit 1
else
  [[ "$?" -eq 44 ]]
fi
FIXTURE_PROBE_OUTPUT=$'UU_GUEST_UNSAFE|windows|shutdown-requested\r\n'
if CHECK_SKIP_TASK_GUARD_RECONCILE=true CHECK_GUEST_LIFECYCLE_PROBE vm 950 qga >/dev/null; then
  echo 'lifecycle parser accepted an unsafe Windows marker' >&2
  exit 1
else
  [[ "$?" -eq 41 ]]
fi
FIXTURE_PROBE_OUTPUT=$'UU_GUEST_READY|windows|command-failed\r\n'
FIXTURE_PROBE_EXITCODE=44
if CHECK_SKIP_TASK_GUARD_RECONCILE=true CHECK_GUEST_LIFECYCLE_PROBE vm 950 qga >/dev/null; then
  echo 'lifecycle parser accepted a readiness marker from a failed guest command' >&2
  exit 1
else
  [[ "$?" -eq 44 ]]
fi
FIXTURE_PROBE_EXITCODE=0

# Exercise the real reboot verifier and its boot-marker comparison. The PVE
# command boundary is mocked, but guest-exec JSON/base64 decoding and marker
# parsing remain production code.
reboot_run_pve_command() {
  case "$6" in
    'qm config 950') REBOOT_PVE_OUTPUT=$'ostype: win11\nagent: enabled=1' ;;
    'qm status 950') REBOOT_PVE_OUTPUT='status: running' ;;
    'qm agent 950 ping') REBOOT_PVE_OUTPUT='' ;;
    *'qm guest exec 950 '*)
      local encoded_output
      encoded_output=$(printf '%s' "$FIXTURE_PROBE_OUTPUT" | base64 | tr -d '\n')
      # shellcheck disable=SC2034 # consumed by the extracted production reboot_guest_probe function
      REBOOT_PVE_OUTPUT=$(printf '{"exited":true,"exitcode":%s,"out-data":"%s"}' \
        "$FIXTURE_PROBE_EXITCODE" "$encoded_output")
      ;;
    *) printf 'unexpected reboot probe command: %s\n' "$6" >&2; return 2 ;;
  esac
  return 0
}
FIXTURE_PROBE_OUTPUT=$'UU_GUEST_READY|windows|reboot-qga-crlf\r\n'
reboot_guest_probe 950 vm true '' '' '' ''
[[ "${REBOOT_GUEST_PROBE_OUTPUT##*|}" == reboot-qga-crlf ]]
FIXTURE_PROBE_OUTPUT=$'extra|line\nUU_GUEST_READY|windows|reboot-mixed\r\n'
reboot_guest_probe 950 vm true '' '' '' ''
[[ "${REBOOT_GUEST_PROBE_OUTPUT##*|}" == reboot-mixed ]]
FIXTURE_PROBE_OUTPUT=$'UU_GUEST_READY|windows|reboot-embedded\r-marker\n'
if reboot_guest_probe 950 vm true '' '' '' ''; then
  echo 'reboot verifier accepted an embedded carriage return in a boot marker' >&2
  exit 1
else
  [[ "$?" -eq 44 ]]
fi
FIXTURE_PROBE_OUTPUT=$'UU_GUEST_READY|windows|reboot-command-failed\r\n'
FIXTURE_PROBE_EXITCODE=44
if reboot_guest_probe 950 vm true '' '' '' ''; then
  echo 'reboot verifier accepted output from a failed QGA guest command' >&2
  exit 1
else
  [[ "$?" -eq 44 ]]
fi
FIXTURE_PROBE_EXITCODE=0

PROXMOX_TASK_GUARD_RECONCILE() {
  REBOOT_RECONCILE_COUNT=$(( ${REBOOT_RECONCILE_COUNT:-0} + 1 ))
  REBOOT_RECONCILE_MARKER="$5"
}
FIXTURE_PROBE_OUTPUT=$'UU_GUEST_READY|windows|reboot-after-crlf\r\n'
# shellcheck disable=SC2034 # consumed by the extracted production wait_for_explicit_guest_reboot function
UU_GUEST_REBOOT_WAIT_TIMEOUT=1
# shellcheck disable=SC2034 # consumed by the extracted production wait_for_explicit_guest_reboot function
UU_GUEST_REBOOT_POLL_INTERVAL=0.01
REBOOT_RECONCILE_COUNT=0
wait_for_explicit_guest_reboot 950 vm true '' '' '' '' reboot-before-crlf
[[ "$REBOOT_RECONCILE_COUNT" -eq 1 && "$REBOOT_RECONCILE_MARKER" == reboot-after-crlf ]]
FIXTURE_PROBE_OUTPUT='UU_GUEST_READY|windows|unchanged-marker'
REBOOT_RECONCILE_COUNT=0
if wait_for_explicit_guest_reboot 950 vm true '' '' '' '' unchanged-marker 2>"$WORK_DIR/unchanged-marker.err"; then
  echo 'reboot verifier accepted an unchanged boot marker' >&2
  exit 1
else
  [[ "$?" -eq 124 ]]
fi
grep -Fq 'did not return with a changed boot marker' "$WORK_DIR/unchanged-marker.err"
[[ "$REBOOT_RECONCILE_COUNT" -eq 0 ]]

# The Windows SSH reboot transport uses the same production verifier after
# its SSH capture helper. Keep an actual child executable at the transport
# boundary so timeout/argv behavior is exercised without a real connection.
mkdir -p "$WORK_DIR/bin"
cat > "$WORK_DIR/bin/ssh" <<'SSH'
#!/usr/bin/env bash
printf '%s' "$FIXTURE_PROBE_OUTPUT"
exit "${FIXTURE_SSH_EXITCODE:-0}"
SSH
chmod 755 "$WORK_DIR/bin/ssh"
PATH="$WORK_DIR/bin:$PATH"
export PATH FIXTURE_PROBE_OUTPUT FIXTURE_SSH_EXITCODE
INTERNAL_SSH_TARGET_STATE() { return 0; }
INTERNAL_SSH_RESOLVE_VM() {
  # shellcheck disable=SC2034 # consumed by the extracted production reboot_probe_vm_ssh function
  INTERNAL_SSH_ENABLED=true
  # shellcheck disable=SC2034 # consumed by the extracted production reboot_probe_vm_ssh function
  INTERNAL_SSH_HOST="${2:-192.0.2.95}"
  # shellcheck disable=SC2034 # consumed by the extracted production reboot_probe_vm_ssh function
  INTERNAL_SSH_USER="${3:-root}"
  # shellcheck disable=SC2034 # consumed by the extracted production reboot_probe_vm_ssh function
  INTERNAL_SSH_PORT="${4:-22}"
}
INTERNAL_SSH_USE_IDENTITY() { return 0; }
FIXTURE_PROBE_OUTPUT=$'UU_GUEST_READY|windows|reboot-ssh-crlf\r\n'
reboot_guest_probe 950 vm true '' '' '' ''
[[ "${REBOOT_GUEST_PROBE_OUTPUT##*|}" == reboot-ssh-crlf ]]

[[ $(grep -c '^VM_IS_WINDOWS()' "$ROOT_DIR/target-runtime.sh") -eq 1 ]]
if grep -q '^VM_IS_WINDOWS()' "$ROOT_DIR/update.sh"; then
  echo 'VM_IS_WINDOWS remains duplicated in update.sh' >&2
  exit 1
fi

echo 'shared VM OS detection and Windows lifecycle CRLF regressions: PASS'
