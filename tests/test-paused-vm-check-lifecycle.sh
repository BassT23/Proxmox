#!/usr/bin/env bash
# Exercise the production paused-VM check lifecycle with mocked Proxmox state.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/local/VMs"
awk '/^CHECK_VM_LIFECYCLE \(\) \{/{copy=1} copy{print} copy && /^}/{exit}' \
  "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/production-function.sh"

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail
LOCAL_FILES=$1
SCENARIO=$2
VM_START_DELAY=0 SSH_START_DELAY_TIME=0
INITIAL_INVENTORY=false STOPPED_VM=true PAUSED_VM=true RUNNING_VM=true
HOSTNAME=controller STATUS_MODEL_NODE=controller
STATUS_MODEL_GUEST_NAME=fixture CHECK_FAILURE=0
STATUS_CALLS=0 PROBE_CALLS=0
SANITIZE_NUMBER() { printf '%s\n' "$1"; }
timeout() { shift; "$@"; }
STATUS_MODEL_RECORD() { printf 'record %s\n' "$*" >> "$EVENTS"; }
cluster_target_guest_name() { printf 'paused-fixture\n'; }
STATUS_MODEL_CAPTURE_TARGET_GENERATION() { :; }
qm() {
  case "$1" in
    status)
      STATUS_CALLS=$(($(grep -c '^status-call ' "$EVENTS" || true) + 1))
      printf 'status-call %s scenario=%s\n' "$STATUS_CALLS" "$SCENARIO" >> "$EVENTS"
      case "$SCENARIO:$STATUS_CALLS" in
        success:1|changed:1|probe-fail:1) printf 'status: paused\n' ;;
        success:2|success:3) [[ "$STATUS_CALLS" -eq 2 ]] && printf 'status: running\n' || printf 'status: paused\n' ;;
        changed:2|probe-fail:2) printf 'status: running\n' ;;
        *) printf 'status: running\n' ;;
      esac
      ;;
    resume|suspend) printf '%s %s\n' "$1" "$2" >> "$EVENTS" ;;
    config) printf 'name: fixture\n' ;;
    *) return 2 ;;
  esac
}
RUN_PROXMOX_COMMAND() { shift; qm "$@"; }
CHECK_GUEST_LIFECYCLE_PROBE() {
  PROBE_CALLS=$(($(grep -c '^probe-call ' "$EVENTS" || true) + 1))
  printf 'probe-call %s scenario=%s\n' "$PROBE_CALLS" "$SCENARIO" >> "$EVENTS"
  case "$SCENARIO:$PROBE_CALLS" in
    success:*) printf 'UU_GUEST_READY|systemd|boot-a\n' ;;
    changed:1) printf 'UU_GUEST_READY|systemd|boot-a\n' ;;
    changed:2) printf 'UU_GUEST_READY|systemd|boot-b\n' ;;
    probe-fail:1) printf 'UU_GUEST_READY|systemd|boot-a\n' ;;
    probe-fail:2) printf 'UU_GUEST_UNSAFE|systemd|stopping\n'; return 41 ;;
    *) return 44 ;;
  esac
}
PROXMOX_GUEST_WAIT_READY() { "$1" "$2" "$3"; }
CHECK_RECONCILE_EXISTING_TASK() {
  CHECK_RECOVERED_TASK_ORIGINAL_STATE=unknown
  CHECK_RECOVERED_TASK_BOOT_MARKER=""
  return 0
}
CHECK_REMOTE_TARGET_PHASE() { :; }
CHECK_VM() { printf 'check %s\n' "$1" >> "$EVENTS"; return 0; }
sleep() { :; }
source "$FUNCTION_FILE"
CHECK_VM_LIFECYCLE 930
HARNESS
chmod 750 "$WORK_DIR/harness.sh"

run_case() {
  local scenario=$1 expected_rc=$2 rc=0 output
  local events="$WORK_DIR/$scenario.events"
  : > "$events"
  output=$(EVENTS="$events" FUNCTION_FILE="$WORK_DIR/production-function.sh" \
    bash "$WORK_DIR/harness.sh" "$WORK_DIR/local" "$scenario" 2>&1) || rc=$?
  [[ "$rc" -eq "$expected_rc" ]] || {
    printf '%s: rc=%s expected=%s output=%s\n' "$scenario" "$rc" "$expected_rc" "$output" >&2
    sed 's/^/  /' "$events" >&2
    return 1
  }
  case "$scenario" in
    success)
      grep -Fxq 'resume 930' "$events"
      grep -Fxq 'check 930' "$events"
      grep -Fxq 'suspend 930' "$events"
      ;;
    changed|probe-fail)
      grep -Fxq 'resume 930' "$events"
      grep -Fxq 'check 930' "$events"
      ! grep -Fxq 'suspend 930' "$events"
      grep -Fq 'LIFECYCLE_RESTORE_FAILED' "$events"
      ;;
  esac
}

run_case success 0
run_case changed 1
run_case probe-fail 1
printf 'paused VM check lifecycle ownership tests: PASS\n'
