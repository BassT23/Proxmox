#!/usr/bin/env bash
# shellcheck disable=SC2016 # Assertions intentionally match literal shell fragments.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

cat > "$WORK_DIR/proxmox-fixture" <<'EOF'
#!/usr/bin/env bash
printf '<root@pam> starting task UPID:fixture\n'
printf '<root@pam> snapshot container 110: Update_fixture\n'
printf '<root@pam> snapshot container 110: storage is full\n'
printf 'push_file /tmp/helper.sh\n'
printf 'push_file failed: permission denied\n'
printf 'starting CT 110: UPID:fixture-start\n'
printf 'VM 910 started with PID 1234 using /usr/bin/kvm\n'
if [[ "${FIXTURE_FAIL_TASK_END:-false}" == true ]]; then
  printf '<root@pam> end task UPID:fixture-failed: FAILED\n'
fi
printf 'INFO: Backup progress: 25%%\n'
if [[ "${FIXTURE_SLOW:-false}" == true ]]; then sleep 0.5; fi
if [[ "${FIXTURE_RC:-0}" -ne 0 ]]; then
  printf 'ERROR: simulated storage permission denied\n' >&2
fi
printf '<root@pam> end task UPID:fixture: OK\n'
exit "${FIXTURE_RC:-0}"
EOF
chmod 750 "$WORK_DIR/proxmox-fixture"

# shellcheck source=/dev/null # the test sources the runtime path dynamically.
source "$ROOT_DIR/target-runtime.sh"

awk '/^RUN_CONFIGURED_GUEST_BACKUP\(\)/ {copy=1} /^# Record a deliberate, current skip/ {copy=0} copy' \
  "$ROOT_DIR/update.sh" > "$WORK_DIR/backup-helper.sh"
# shellcheck source=/dev/null
source "$WORK_DIR/backup-helper.sh"
GET_BACKUP_STORAGE() { printf 'pbs\n'; }
LOG_OPTIONAL_PROTECTION_DIAGNOSTIC() { :; }
OPTIONAL_PROTECTION_FAILURE() { return 1; }
vzdump() { "$WORK_DIR/proxmox-fixture"; }
# shellcheck disable=SC2034 # BACKUP_MODE is consumed by the sourced production function.
BACKUP_MODE=stop
DEBUG=false
RUN_CONFIGURED_GUEST_BACKUP lxc 110 >"$WORK_DIR/backup-lxc" 2>&1
RUN_CONFIGURED_GUEST_BACKUP vm 910 >"$WORK_DIR/backup-vm" 2>&1
for backup_log in "$WORK_DIR/backup-lxc" "$WORK_DIR/backup-vm"; do
  grep -Fq 'INFO: Backup progress: 25%' "$backup_log"
  grep -Fq 'Backup created' "$backup_log"
  if grep -Fq 'UPID:' "$backup_log"; then
    echo 'backup output exposed internal Proxmox task metadata' >&2
    exit 1
  fi
done
export FIXTURE_RC=23
if RUN_CONFIGURED_GUEST_BACKUP lxc 110 >"$WORK_DIR/backup-failed" 2>&1; then
  echo 'failed backup unexpectedly succeeded' >&2
  exit 1
else
  rc=$?
fi
[[ "$rc" -eq 1 ]]
grep -Fq 'ERROR: simulated storage permission denied' "$WORK_DIR/backup-failed"
grep -Fq 'Backup failed for LXC 110 (exit code 23)' "$WORK_DIR/backup-failed"
if grep -Fq 'UPID:' "$WORK_DIR/backup-failed"; then exit 1; fi
unset FIXTURE_RC

# shellcheck disable=SC2034 # DEBUG is consumed by the sourced runtime function.
DEBUG=false
if RUN_PROXMOX_COMMAND "$WORK_DIR/proxmox-fixture" >"$WORK_DIR/normal" 2>&1; then
  rc=0
else
  rc=$?
fi
[[ "$rc" -eq 0 ]]
for internal in 'UPID:' 'snapshot container 110: Update_fixture' 'push_file /tmp/helper.sh' 'starting CT 110:' 'VM 910 started with PID'; do
  if grep -Fq "$internal" "$WORK_DIR/normal"; then
    printf 'normal Proxmox output unexpectedly contains internal task text: %s\n' "$internal" >&2
    exit 1
  fi
done
grep -Fq 'INFO: Backup progress: 25%' "$WORK_DIR/normal"
grep -Fq 'snapshot container 110: storage is full' "$WORK_DIR/normal"
grep -Fq 'push_file failed: permission denied' "$WORK_DIR/normal"
FIXTURE_FAIL_TASK_END=true RUN_PROXMOX_COMMAND "$WORK_DIR/proxmox-fixture" >"$WORK_DIR/task-failure" 2>&1
grep -Fq 'end task UPID:fixture-failed: FAILED' "$WORK_DIR/task-failure"

# The stream filter must not buffer useful progress until a long-running
# backup returns; its exit status remains the status of the backup command.
FIXTURE_SLOW=true RUN_PROXMOX_COMMAND "$WORK_DIR/proxmox-fixture" >"$WORK_DIR/streamed" 2>&1 &
stream_pid=$!
for _ in {1..30}; do
  [[ -s "$WORK_DIR/streamed" ]] && break
  sleep 0.01
done
grep -Fq 'INFO: Backup progress: 25%' "$WORK_DIR/streamed"
kill -0 "$stream_pid"
wait "$stream_pid"

DEBUG=true
RUN_PROXMOX_COMMAND "$WORK_DIR/proxmox-fixture" >"$WORK_DIR/debug" 2>&1
grep -Fq 'UPID:fixture' "$WORK_DIR/debug"
grep -Fq 'push_file /tmp/helper.sh' "$WORK_DIR/debug"
grep -Fq 'INFO: Backup progress: 25%' "$WORK_DIR/debug"

DEBUG=false
RUN_PROXMOX_CAPTURE "$WORK_DIR/proxmox-fixture" >"$WORK_DIR/capture-normal" 2>&1
[[ ! -s "$WORK_DIR/capture-normal" ]]
[[ "$PROXMOX_CAPTURE_OUTPUT" == *'UPID:fixture'* ]]
DEBUG=true
RUN_PROXMOX_CAPTURE "$WORK_DIR/proxmox-fixture" >"$WORK_DIR/capture-debug" 2>&1
grep -Fq 'UPID:fixture' "$WORK_DIR/capture-debug"

# Remote target diagnostics are debug-only; the structured status model keeps
# the actual child error available for the final summary and notifications.
awk '/^REMOTE_STATUS_FAILURE_SUMMARY \(\) \{/{copy=1} copy{print} copy && /^}/{exit}' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/remote-failure-summary.sh"
# shellcheck source=/dev/null
source "$WORK_DIR/remote-failure-summary.sh"
cat > "$WORK_DIR/remote-status.json" <<'JSON'
{"targets":[{"id":"guest:211","name":"iobroker","type":"lxc","error":{"code":"CHECK_COMMAND_FAILED","message":"apt-get update failed for LXC 211"}}]}
JSON
if DEBUG=false output=$(REMOTE_STATUS_FAILURE_SUMMARY "$WORK_DIR/remote-status.json" node2); then
  [[ -z "$output" ]]
else
  exit 1
fi
DEBUG=true output=$(REMOTE_STATUS_FAILURE_SUMMARY "$WORK_DIR/remote-status.json" node2)
grep -Fq 'Remote check target guest:211 (iobroker) failed:' <<<"$output"

# QGA readiness progress is also debug-only.  The readiness result itself is
# still returned to the caller, which records a final QGA_NOT_READY error.
awk '/^WAIT_FOR_QGA \(\) \{/{copy=1} copy{print} copy && /^}/{exit}' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/wait-for-qga.sh"
# shellcheck source=/dev/null
source "$WORK_DIR/wait-for-qga.sh"
timeout() { shift; "$@"; }
qm() { return 0; }
# shellcheck disable=SC1007,SC2034 # sourced functions consume these test values.
OR= GR= RD= CL=
# shellcheck disable=SC2034 # consumed by the sourced readiness function.
VM=971
DEBUG=false
WAIT_FOR_QGA >"$WORK_DIR/qga-normal"
[[ ! -s "$WORK_DIR/qga-normal" ]]
DEBUG=true
WAIT_FOR_QGA >"$WORK_DIR/qga-debug"
grep -Fq 'Waiting for QEMU Guest Agent on VM 971' "$WORK_DIR/qga-debug"
grep -Fq 'QEMU Guest Agent ready after' "$WORK_DIR/qga-debug"

# shellcheck disable=SC2034 # reset the mode for the final failure assertion.
DEBUG=false
export FIXTURE_RC=23
if RUN_PROXMOX_COMMAND "$WORK_DIR/proxmox-fixture" >"$WORK_DIR/failure" 2>&1; then
  rc=0
else
  rc=$?
fi
[[ "$rc" -eq 23 ]]
grep -Fq 'ERROR: simulated storage permission denied' "$WORK_DIR/failure"
if grep -Fq 'UPID:' "$WORK_DIR/failure"; then exit 1; fi

# Keep every guest file transfer on the same streaming filter path. The
# check avoids a regression where a new direct pct push leaks task metadata.
[[ "$(grep -c 'RUN_PROXMOX_COMMAND pct push' "$ROOT_DIR/update.sh")" -eq 4 ]]
if grep -Eq '^[[:space:]]*(if[[:space:]]+)?pct[[:space:]]+push([[:space:]]|$)' "$ROOT_DIR/update.sh"; then
  echo 'update.sh has an unfiltered direct pct push call' >&2
  exit 1
fi
grep -Fq 'DEBUG=true RUN_PROXMOX_COMMAND "${command[@]}"' "$ROOT_DIR/job-runner.sh"
grep -Fq 'DEBUG=false RUN_PROXMOX_COMMAND "${command[@]}"' "$ROOT_DIR/job-runner.sh"

printf 'Proxmox output debug gating: PASS\n'
