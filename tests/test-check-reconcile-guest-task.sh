#!/usr/bin/env bash
# Exercise actual individual LXC/VM check entry points against pending task
# guards, including recovery of the original guest state.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/local/VMs" "$WORK_DIR/guards"

extract_function() {
  local name="$1" source_file="$2" destination="$3"
  awk -v name="$name" '$0 ~ ("^" name "[[:space:]]*\\(\\) \\{") {copy=1} copy{print} copy && /^}/{exit}' \
    "$source_file" >> "$destination"
}

FUNCTIONS="$WORK_DIR/functions.sh"
: > "$FUNCTIONS"
for function_name in CHECK_PROXMOX_GUEST_PREFLIGHT CHECK_GUEST_LIFECYCLE_VERIFY_TASK_GUARD CHECK_GUEST_LIFECYCLE_READINESS_ONLY CHECK_RECONCILE_EXISTING_TASK CHECK_RESTORE_STOPPED_GUEST \
  CHECK_SINGLE_CONTAINER CHECK_VM_LIFECYCLE; do
  extract_function "$function_name" "$ROOT_DIR/check-updates.sh" "$FUNCTIONS"
done
for function_name in PROXMOX_GUEST_WAIT_READY PROXMOX_GUEST_TEMPLATE_PARSE_CONFIG PROXMOX_GUEST_TEMPLATE_CLASSIFY; do
  extract_function "$function_name" "$ROOT_DIR/target-runtime.sh" "$FUNCTIONS"
done

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail
WORK_DIR=$1
SCENARIO=$2
EVENTS=$3
FUNCTION_FILE=$4
LOCAL_FILES="$WORK_DIR/local"
UU_PROXMOX_TASK_GUARD_DIR="$WORK_DIR/guards"
UU_PROXMOX_TASK_OWNER_NODE=Test-Node
STATUS_MODEL_NODE=Test-Node HOSTNAME=controller
STATUS_MODEL_GUEST_NAME=fixture CHECK_FAILURE=0
INITIAL_INVENTORY=false STOPPED=true STOPPED_VM=true RUNNING=true RUNNING_VM=true
PAUSED_VM=false VM_START_DELAY=0 SSH_START_DELAY_TIME=0
CHECK_RECOVERED_TASK_ORIGINAL_STATE=unknown CHECK_RECOVERED_TASK_BOOT_MARKER=
CHECK_PROBE_ATTEMPTS=0 CHECK_AFTER_CHECK=false
GUARD_CALLS=0
CHECK_REMOTE_TARGET_PHASE() { :; }
printf '%s\n' "$SCENARIO" > "$EVENTS"
PCT_STATE=stopped QM_STATE=running
if [[ "$SCENARIO" == lxc-stopped-after-backup* ||
  "$SCENARIO" == lxc-stopped-after-completed-push* || "$SCENARIO" == lxc-unsafe-restore ]]; then
  PCT_STATE=stopped
  guard_target=984 guard_kind=lxc original=running
else
  [[ "$SCENARIO" != vm-stopped-after-completed-push* &&
    "$SCENARIO" != vm-transient-restore && "$SCENARIO" != vm-unsafe-restore &&
    "$SCENARIO" != vm-guard-reconcile-failure ]] || QM_STATE=stopped
  guard_target=983 guard_kind=vm original=stopped
fi
case "$SCENARIO" in
  lxc-running-historical-stopped*) PCT_STATE=running; guard_target=984; guard_kind=lxc; original=stopped ;;
  vm-running-historical-stopped*) QM_STATE=running; guard_target=983; guard_kind=vm; original=stopped ;;
esac
guard_verb=start
[[ "$SCENARIO" != lxc-stopped-after-backup* && "$SCENARIO" != lxc-unsafe-restore ]] || guard_verb=vzdump
[[ "$SCENARIO" != lxc-stopped-after-completed-push* &&
  "$SCENARIO" != vm-stopped-after-completed-push* ]] || guard_verb=push
python3 - "$UU_PROXMOX_TASK_GUARD_DIR/target-$guard_target.json" "$guard_target" "$guard_kind" "$original" "$guard_verb" <<'PY'
import json, sys
path, target, kind, original, verb = sys.argv[1:]
with open(path, "w", encoding="utf-8") as output:
    json.dump({
        "target_id": target, "target_type": kind, "owner_node": "Test-Node",
        "operation_id": "uu-op-20261212T200000000000000-1-2",
        "state": "task-completed", "verb": verb,
        "original_guest_state": original, "verification_state": "pending",
        "upid": "UPID:Test-Node:00000001:00000002:00000003:vzdump:983:root@pam:",
        "exitstatus": "OK", "started_at": "2026-12-12T20:00:00Z", "started_epoch": 1,
    }, output)
PY

timeout() { shift; "$@"; }
sleep() { :; }
SANITIZE_NUMBER() { printf '%s\n' "${1:-0}"; }
cluster_target_guest_name() { printf 'fixture-%s\n' "$1"; }
STATUS_MODEL_CAPTURE_TARGET_GENERATION() { :; }
STATUS_MODEL_RECORD() { printf 'record %s\n' "$*" >> "$EVENTS"; }
CHECK_CONTAINER_FAILURE() { printf 'check-container-failed\n' >> "$EVENTS"; return 1; }
CHECK_RECORD_LIFECYCLE_FAILURE() { printf 'lifecycle-failed %s\n' "$*" >> "$EVENTS"; CHECK_FAILURE=1; }
pct() {
  case "$1" in
    config) printf 'hostname: fixture\n' ;;
    status) printf 'status: %s\n' "$PCT_STATE" ;;
    start) printf 'pct start %s\n' "$2" >> "$EVENTS"; PCT_STATE=running ;;
    shutdown) printf 'pct shutdown %s\n' "$2" >> "$EVENTS"; PCT_STATE=stopped ;;
    *) return 2 ;;
  esac
}
qm() {
  case "$1" in
    status) printf 'status: %s\n' "$QM_STATE" ;;
    config) printf 'name: fixture\n' ;;
    start) printf 'qm start %s\n' "$2" >> "$EVENTS"; QM_STATE=running ;;
    shutdown) printf 'qm shutdown %s\n' "$2" >> "$EVENTS"; QM_STATE=stopped ;;
    *) return 2 ;;
  esac
}
RUN_PROXMOX_COMMAND() { "$@"; }
RUN_PROXMOX_CAPTURE() { "$@"; }
PROXMOX_TASK_GUARD_RECONCILE() {
  local kind=$1 target=$2 marker=${5:-} state original
  GUARD_CALLS=$((GUARD_CALLS + 1))
  if [[ "$SCENARIO" == vm-guard-reconcile-failure && "$GUARD_CALLS" -eq 2 ]]; then
    PROXMOX_TASK_LAST_DIAGNOSTIC=active_mutation_operation_mismatch
    printf 'guard rejected %s %s\n' "$kind" "$target" >> "$EVENTS"
    return 1
  fi
  if [[ "$kind" == lxc ]]; then state=$PCT_STATE; else state=$QM_STATE; fi
  if [[ "$marker" == stopped && "$state" != stopped ]]; then
    PROXMOX_TASK_LAST_DIAGNOSTIC=guest_stopped_state_unverified; return 1
  elif [[ "$marker" != stopped && "$state" != running ]]; then
    PROXMOX_TASK_LAST_DIAGNOSTIC=guest_running_state_unverified; return 1
  fi
  original=$(python3 - "$UU_PROXMOX_TASK_GUARD_DIR/target-$target.json" <<'PY'
import json,sys
with open(sys.argv[1], encoding="utf-8") as source: print(json.load(source)["original_guest_state"])
PY
) || return 1
  PROXMOX_TASK_LAST_ORIGINAL_STATE=$original
  PROXMOX_TASK_LAST_VERB=$(python3 - "$UU_PROXMOX_TASK_GUARD_DIR/target-$target.json" <<'PY'
import json,sys
with open(sys.argv[1], encoding="utf-8") as source: print(json.load(source)["verb"])
PY
) || return 1
  printf 'reconcile %s %s %s\n' "$kind" "$target" "$marker" >> "$EVENTS"
  return 0
}
CHECK_GUEST_LIFECYCLE_PROBE() {
  local kind=$1 target=$2 state probe_attempts
  probe_attempts=$(grep -c '^probe ' "$EVENTS" 2>/dev/null || true)
  probe_attempts=$((probe_attempts + 1))
  if [[ "$CHECK_AFTER_CHECK" == true ]]; then
    case "$SCENARIO" in
      lxc-stopped-after-backup-transient|vm-transient-restore)
        if [[ "$probe_attempts" -eq 2 ]]; then
          printf 'probe %s retryable\n' "$probe_attempts" >> "$EVENTS"
          return 44
        fi
        ;;
      lxc-unsafe-restore|vm-unsafe-restore)
        printf 'probe %s unsafe\n' "$probe_attempts" >> "$EVENTS"
        printf 'UU_GUEST_UNSAFE|systemd|shutdown.target-active\n'
        return 41
        ;;
    esac
  fi
  printf 'probe %s ready\n' "$probe_attempts" >> "$EVENTS"
  if [[ "$kind" == lxc ]]; then state=$PCT_STATE; else state=$QM_STATE; fi
  [[ "$state" == running ]] || return 41
  if [[ "${CHECK_SKIP_TASK_GUARD_RECONCILE:-false}" != true ]]; then
    PROXMOX_TASK_GUARD_RECONCILE "$kind" "$target" "" "$UU_PROXMOX_TASK_OWNER_NODE" fixture-boot-marker || return 44
  fi
  printf 'UU_GUEST_READY|systemd|fixture-boot-marker\n'
}
CHECK_CONTAINER() {
  printf 'check-lxc %s\n' "$1" >> "$EVENTS"
  CHECK_AFTER_CHECK=true
  [[ "$SCENARIO" != *-check-fails ]] || return 7
  return 0
}
CHECK_VM() {
  printf 'check-vm %s\n' "$1" >> "$EVENTS"
  CHECK_AFTER_CHECK=true
  [[ "$SCENARIO" != *-check-fails ]] || return 7
  return 0
}
WAIT_FOR_QGA() { return 0; }
VM_IS_WINDOWS() { return 1; }
PROXMOX_TASK_LAST_DIAGNOSTIC=none

# shellcheck source=/dev/null
source "$FUNCTION_FILE"
case "$SCENARIO" in
  lxc-stopped-after-backup|lxc-stopped-after-backup-transient) CHECK_SINGLE_CONTAINER 984 ;;
  lxc-stopped-after-completed-push|lxc-stopped-after-completed-push-check-fails)
    CHECK_SINGLE_CONTAINER 984
    ;;
  lxc-unsafe-restore) CHECK_SINGLE_CONTAINER 984 || : ;;
  lxc-running-historical-stopped|lxc-running-historical-stopped-check-fails)
    CHECK_SINGLE_CONTAINER 984
    ;;
  vm-original-stopped|vm-transient-restore|vm-guard-reconcile-failure) CHECK_VM_LIFECYCLE 983 ;;
  vm-running-historical-stopped|vm-running-historical-stopped-check-fails)
    CHECK_VM_LIFECYCLE 983
    ;;
  vm-stopped-after-completed-push|vm-stopped-after-completed-push-check-fails)
    CHECK_VM_LIFECYCLE 983
    ;;
  vm-unsafe-restore) CHECK_VM_LIFECYCLE 983 || : ;;
esac
HARNESS
chmod 750 "$WORK_DIR/harness.sh"

assert_event_absent() {
  local needle="$1" file="$2" rc=0
  if grep -Fq -- "$needle" "$file"; then
    printf 'unexpected lifecycle action %q in %s\n' "$needle" "$file" >&2
    cat "$file" >&2
    return 1
  else
    rc=$?
  fi
  [[ "$rc" -eq 1 ]]
}

EVENTS_FILE="$WORK_DIR/lxc.events"
EVENTS="$EVENTS_FILE" bash "$WORK_DIR/harness.sh" "$WORK_DIR" lxc-stopped-after-backup "$EVENTS_FILE" "$FUNCTIONS"
grep -Fqx 'reconcile lxc 984 stopped' "$EVENTS_FILE"
grep -Fqx 'pct start 984' "$EVENTS_FILE"
grep -Fqx 'check-lxc 984' "$EVENTS_FILE"
grep -Fqx 'pct shutdown 984' "$EVENTS_FILE"
start_line=$(grep -n -F 'pct start 984' "$EVENTS_FILE" | cut -d: -f1)
check_line=$(grep -n -F 'check-lxc 984' "$EVENTS_FILE" | cut -d: -f1)
shutdown_line=$(grep -n -F 'pct shutdown 984' "$EVENTS_FILE" | cut -d: -f1)
(( start_line < check_line && check_line < shutdown_line ))

EVENTS_FILE="$WORK_DIR/lxc-transient.events"
EVENTS="$EVENTS_FILE" bash "$WORK_DIR/harness.sh" "$WORK_DIR" lxc-stopped-after-backup-transient "$EVENTS_FILE" "$FUNCTIONS"
grep -Fqx 'probe 2 retryable' "$EVENTS_FILE" || { cat "$EVENTS_FILE" >&2; exit 1; }
grep -Fqx 'probe 3 ready' "$EVENTS_FILE"
grep -Fqx 'pct shutdown 984' "$EVENTS_FILE"
start_line=$(grep -n -F 'pct start 984' "$EVENTS_FILE" | cut -d: -f1)
retry_line=$(grep -n -F 'probe 2 retryable' "$EVENTS_FILE" | cut -d: -f1)
ready_line=$(grep -n -F 'probe 3 ready' "$EVENTS_FILE" | cut -d: -f1)
shutdown_line=$(grep -n -F 'pct shutdown 984' "$EVENTS_FILE" | cut -d: -f1)
(( start_line < retry_line && retry_line < ready_line && ready_line < shutdown_line ))

EVENTS_FILE="$WORK_DIR/lxc-unsafe.events"
EVENTS="$EVENTS_FILE" bash "$WORK_DIR/harness.sh" "$WORK_DIR" lxc-unsafe-restore "$EVENTS_FILE" "$FUNCTIONS"
grep -Fqx 'probe 2 unsafe' "$EVENTS_FILE" || { cat "$EVENTS_FILE" >&2; exit 1; }
assert_event_absent 'pct shutdown 984' "$EVENTS_FILE"
grep -Fq 'restore_readiness_probe_failed:rc=41' "$EVENTS_FILE"

EVENTS_FILE="$WORK_DIR/vm-transient.events"
EVENTS="$EVENTS_FILE" bash "$WORK_DIR/harness.sh" "$WORK_DIR" vm-transient-restore "$EVENTS_FILE" "$FUNCTIONS"
grep -Fqx 'probe 2 retryable' "$EVENTS_FILE"
grep -Fqx 'probe 3 ready' "$EVENTS_FILE"
grep -Fqx 'qm shutdown 983' "$EVENTS_FILE"
retry_line=$(grep -n -F 'probe 2 retryable' "$EVENTS_FILE" | cut -d: -f1)
ready_line=$(grep -n -F 'probe 3 ready' "$EVENTS_FILE" | cut -d: -f1)
shutdown_line=$(grep -n -F 'qm shutdown 983' "$EVENTS_FILE" | cut -d: -f1)
(( retry_line < ready_line && ready_line < shutdown_line ))

EVENTS_FILE="$WORK_DIR/vm-unsafe.events"
EVENTS="$EVENTS_FILE" bash "$WORK_DIR/harness.sh" "$WORK_DIR" vm-unsafe-restore "$EVENTS_FILE" "$FUNCTIONS"
grep -Fqx 'probe 2 unsafe' "$EVENTS_FILE"
assert_event_absent 'qm shutdown 983' "$EVENTS_FILE"
grep -Fq 'LIFECYCLE_RESTORE_FAILED' "$EVENTS_FILE"

EVENTS_FILE="$WORK_DIR/vm-guard-rejected.events"
if EVENTS="$EVENTS_FILE" bash "$WORK_DIR/harness.sh" "$WORK_DIR" vm-guard-reconcile-failure "$EVENTS_FILE" "$FUNCTIONS" 2>>"$EVENTS_FILE"; then
  printf 'expected the restore task-guard rejection to fail the check\n' >&2
  exit 1
fi
grep -Fqx 'guard rejected vm 983' "$EVENTS_FILE"
grep -Fq 'PROXMOX_TASK_RECONCILIATION_REJECTED target=vm:983 reason=active_mutation_operation_mismatch rc=1' "$EVENTS_FILE"
assert_event_absent 'qm shutdown 983' "$EVENTS_FILE"
[[ $(grep -c '^probe ' "$EVENTS_FILE") -eq 1 ]]

EVENTS_FILE="$WORK_DIR/vm.events"
EVENTS="$EVENTS_FILE" bash "$WORK_DIR/harness.sh" "$WORK_DIR" vm-original-stopped "$EVENTS_FILE" "$FUNCTIONS"
grep -Fqx 'check-vm 983' "$EVENTS_FILE"
assert_event_absent 'qm shutdown 983' "$EVENTS_FILE"
grep -Fqx 'reconcile vm 983 fixture-boot-marker' "$EVENTS_FILE"

# A historical start guard may say that an earlier operation began while the
# guest was stopped. The new check must instead use its own freshly observed
# running state and must never issue a restore shutdown for this already-running
# guest, whether the package check succeeds or fails.
for scenario in lxc-running-historical-stopped vm-running-historical-stopped; do
  for result in success check-fails; do
    current_scenario="$scenario"
    [[ "$result" != check-fails ]] || current_scenario="$scenario-check-fails"
    EVENTS_FILE="$WORK_DIR/$current_scenario.events"
    if EVENTS="$EVENTS_FILE" bash "$WORK_DIR/harness.sh" "$WORK_DIR" "$current_scenario" "$EVENTS_FILE" "$FUNCTIONS"; then
      [[ "$result" == success ]] || { printf 'expected check failure for %s\n' "$current_scenario" >&2; exit 1; }
    else
      rc=$?
      [[ "$result" == check-fails && "$rc" -eq 7 ]] || exit "$rc"
    fi
    if [[ "$scenario" == lxc-* ]]; then
      grep -Fqx 'check-lxc 984' "$EVENTS_FILE"
      assert_event_absent 'pct shutdown 984' "$EVENTS_FILE"
      assert_event_absent 'pct start 984' "$EVENTS_FILE"
    else
      grep -Fqx 'check-vm 983' "$EVENTS_FILE"
      assert_event_absent 'qm shutdown 983' "$EVENTS_FILE"
      assert_event_absent 'qm start 983' "$EVENTS_FILE"
    fi
    grep -Fq "reconcile $([[ "$scenario" == lxc-* ]] && printf lxc || printf vm)" "$EVENTS_FILE"
  done
done

# A terminal task guard may describe a previous operation that observed the
# guest running. Its historical original_guest_state must not override the
# current, verified stopped state for this new check. This reproduces the
# remote-check regression: the worker reconciles an old push task, temporarily
# starts the stopped guest, checks it, and must restore it even if the package
# check itself fails.
for scenario in lxc-stopped-after-completed-push vm-stopped-after-completed-push; do
  EVENTS_FILE="$WORK_DIR/$scenario.events"
  EVENTS="$EVENTS_FILE" bash "$WORK_DIR/harness.sh" "$WORK_DIR" "$scenario" "$EVENTS_FILE" "$FUNCTIONS"
  grep -Fqx "$( [[ "$scenario" == lxc-* ]] && printf 'check-lxc 984' || printf 'check-vm 983' )" "$EVENTS_FILE"
  if [[ "$scenario" == lxc-* ]]; then
    grep -Fqx 'pct start 984' "$EVENTS_FILE"
    grep -Fqx 'pct shutdown 984' "$EVENTS_FILE" || { cat "$EVENTS_FILE" >&2; exit 1; }
  else
    grep -Fqx 'qm start 983' "$EVENTS_FILE"
    grep -Fqx 'qm shutdown 983' "$EVENTS_FILE" || { cat "$EVENTS_FILE" >&2; exit 1; }
  fi
done

for scenario in lxc-stopped-after-completed-push-check-fails vm-stopped-after-completed-push-check-fails; do
  EVENTS_FILE="$WORK_DIR/$scenario.events"
  if EVENTS="$EVENTS_FILE" bash "$WORK_DIR/harness.sh" "$WORK_DIR" "$scenario" "$EVENTS_FILE" "$FUNCTIONS"; then
    printf 'expected package-check failure for %s\n' "$scenario" >&2
    exit 1
  else
    rc=$?
  fi
  [[ "$rc" -eq 7 ]]
  grep -Fq 'start ' "$EVENTS_FILE"
  grep -Fq 'shutdown ' "$EVENTS_FILE"
done

printf 'individual check task recovery and original lifecycle: PASS\n'
