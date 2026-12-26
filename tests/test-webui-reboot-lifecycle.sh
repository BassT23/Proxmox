#!/usr/bin/env bash
set -euo pipefail
trap 'rc=$?; printf "test failure at line %s (exit %s): %s\\n" "$LINENO" "$rc" "$BASH_COMMAND" >&2' ERR

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin" "$WORK_DIR/etc"
printf '{"schema_version":1,"targets":[]}\n' > "$WORK_DIR/status.json"
printf '[]\n' > "$WORK_DIR/tasks.json"

cat > "$WORK_DIR/bin/hostname" <<'EOF'
#!/usr/bin/env bash
printf 'node1\n'
EOF
cat > "$WORK_DIR/bin/pct" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  config) printf 'hostname: fixture\n' ;;
  status) printf 'status: running\n' ;;
  exec)
    n=0; [[ ! -f "$FIXTURE_DIR/lxc-probes" ]] || n=$(<"$FIXTURE_DIR/lxc-probes")
    n=$((n + 1)); printf '%s\n' "$n" > "$FIXTURE_DIR/lxc-probes"
    case "${FIXTURE_PROBE_MODE:-changed}:$n" in
      unsafe:1) printf 'UU_GUEST_UNSAFE|systemd|shutdown.target-active\n'; exit 41 ;;
      unavailable-after:*) (( n == 1 )) && marker=lxc-a || { echo 'probe unavailable' >&2; exit 44; } ;;
      unchanged:*) marker=lxc-a ;;
      *) (( n == 1 )) && marker=lxc-a || marker=lxc-b ;;
    esac
    printf 'UU_GUEST_READY|linux-non-systemd|%s\n' "$marker"
    ;;
  reboot)
    printf 'pct reboot %s\n' "${2:-}" >> "$FIXTURE_COMMANDS"
    if [[ "${FIXTURE_NO_UPID:-false}" == true ]]; then echo 'accepted without UPID';
    else
      printf '<root@pam> starting task UPID:node1:00000001:00000002:00000003:vzreboot:%s:root@pam:\n' "${2:-}"
      if [[ "${FIXTURE_BLOCK_TASK:-false}" == true ]]; then
        printf '%s\n' "$$" > "$FIXTURE_DIR/blocked-pct.pid"
        : > "$FIXTURE_DIR/task-accepted"
        while [[ ! -e "$FIXTURE_DIR/release-task" ]]; do sleep 0.01; done
      fi
    fi
    ;;
  *) echo "unexpected pct command: $*" >&2; exit 90 ;;
esac
EOF
cat > "$WORK_DIR/bin/qm" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  status) echo 'status: running' ;;
  config) printf 'ostype: l26\nagent: enabled=1\n' ;;
  agent) exit 0 ;;
  guest)
    n=0; [[ ! -f "$FIXTURE_DIR/vm-probes" ]] || n=$(<"$FIXTURE_DIR/vm-probes")
    n=$((n + 1)); printf '%s\n' "$n" > "$FIXTURE_DIR/vm-probes"
    marker=vm-a; (( n == 1 )) || marker=vm-b
    [[ "${FIXTURE_PROBE_MODE:-changed}" != unchanged ]] || marker=vm-a
    encoded=$(printf 'UU_GUEST_READY|linux-non-systemd|%s\n' "$marker" | base64 -w0)
    printf '{"exited":true,"exitcode":0,"out-data":"%s"}\n' "$encoded"
    ;;
  reboot)
    printf 'qm reboot %s\n' "${2:-}" >> "$FIXTURE_COMMANDS"
    printf '<root@pam> starting task UPID:node1:00000001:00000002:00000003:qmreboot:%s:root@pam:\n' "${2:-}"
    ;;
  *) echo "unexpected qm command: $*" >&2; exit 90 ;;
esac
EOF
cat > "$WORK_DIR/bin/pvesh" <<'EOF'
#!/usr/bin/env bash
case "${2:-}" in
  */status)
    [[ "${FIXTURE_NODE_UNREACHABLE:-false}" != true ]] || { echo 'node unavailable' >&2; exit 1; }
    if [[ -n "${FIXTURE_COMPETING_UPID:-}" && "${2:-}" == *"$FIXTURE_COMPETING_UPID"* ]]; then
      echo '{"status":"running"}'
      exit 0
    fi
    if [[ "${FIXTURE_BLOCK_TASK:-false}" == true && ! -e "$FIXTURE_DIR/release-task" ]]; then
      echo '{"status":"running"}'
      exit 0
    fi
    case "${FIXTURE_TASK_MODE:-ok}" in
      running) echo '{"status":"running"}' ;;
      failed) echo '{"status":"stopped","exitstatus":"TASK ERROR: reboot failed"}' ;;
      *) echo '{"status":"stopped","exitstatus":"OK"}' ;;
    esac
    ;;
  */tasks) cat "$FIXTURE_TASKS_FILE" ;;
  */config) printf '{}\n' ;;
  *) echo 'unexpected task API path' >&2; exit 91 ;;
esac
EOF
cat > "$WORK_DIR/bin/ssh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FIXTURE_DIR/ssh-commands"
n=0; [[ ! -f "$FIXTURE_DIR/ssh-probes" ]] || n=$(<"$FIXTURE_DIR/ssh-probes")
n=$((n + 1)); printf '%s\n' "$n" > "$FIXTURE_DIR/ssh-probes"
marker=ssh-a; (( n == 1 )) || marker=ssh-b
printf 'UU_GUEST_READY|linux-non-systemd|%s\n' "$marker"
EOF
chmod 750 "$WORK_DIR/bin/"*
export PATH="$WORK_DIR/bin:$PATH" FIXTURE_DIR="$WORK_DIR"
export FIXTURE_COMMANDS="$WORK_DIR/commands" FIXTURE_TASKS_FILE="$WORK_DIR/tasks.json"
: > "$FIXTURE_COMMANDS"

make_job() {
  local target="$1" operation="$2" unit="ultimate-updater-reboot-$1-fixture"
  local dir="$WORK_DIR/$unit/jobs"
  mkdir -p "$dir"
  printf 'schema_version=1\nunit=%s\ntarget=%s\nstate=running\nstarted_at=2026-12-11T12:00:00Z\ntype=reboot\noperation_id=%s\nowner_node=node1\n' \
    "$unit" "$target" "$operation" > "$dir/$unit.state"
}
read_state() { awk -F= -v key="$2" '$1 == key {sub(/^[^=]*=/, ""); print; exit}' "$1"; }
read_guard() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$1" "$2"; }
run_lxc() {
  local target="$1" probe="$2" task="$3" operation="$4" no_upid="${5:-false}" timeout="${6:-2}"
  local unit="ultimate-updater-reboot-$target-fixture" dir="$WORK_DIR/ultimate-updater-reboot-$target-fixture/jobs" rc=0
  rm -f "$WORK_DIR/lxc-probes"
  make_job "$target" "$operation"
  if FIXTURE_PROBE_MODE="$probe" FIXTURE_TASK_MODE="$task" FIXTURE_NO_UPID="$no_upid" \
    UU_JOB_STATE_DIR="$dir" UU_LOCAL_FILES="$WORK_DIR/etc" UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" \
    UU_CLUSTER_LOCAL_NODE=node1 UU_CLUSTER_RESOURCES_JSON="[{\"type\":\"lxc\",\"vmid\":$target,\"node\":\"node1\"}]" \
    UU_TARGET_RUNTIME_FILE="$ROOT_DIR/target-runtime.sh" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" \
    UU_PROXMOX_TASK_GUARD_DIR="$dir/proxmox-task-guards" UU_JOB_OPERATION_ID="$operation" \
    UU_PROXMOX_TASK_OWNER_NODE=node1 UU_PROXMOX_TASK_WAIT_TIMEOUT="$timeout" UU_PROXMOX_TASK_POLL_INTERVAL=0 \
    UU_GUEST_REBOOT_WAIT_TIMEOUT=1 UU_GUEST_REBOOT_POLL_INTERVAL=0.1 DEBUG=false \
    bash "$ROOT_DIR/job-runner.sh" run-reboot "$unit" "$target" lxc "" root 22 "" true node1 > "$WORK_DIR/$target.out" 2>&1; then
    rc=0
  else rc=$?; fi
  printf '%s\n' "$rc" > "$WORK_DIR/$target.rc"
}

# Successful LXC job waits for the task, container-specific boot marker change,
# and guest readiness before becoming completed.
operation=uu-op-20261211T120000000000000-111-11
run_lxc 111 changed ok "$operation"
[[ "$(<"$WORK_DIR/111.rc")" == 0 ]]
unit=ultimate-updater-reboot-111-fixture
dir="$WORK_DIR/$unit/jobs"
state="$dir/$unit.state"; guard="$dir/proxmox-task-guards/target-111.json"
[[ "$(read_state "$state" state)" == completed && "$(read_state "$state" exit_code)" == 0 ]]
[[ "$(read_guard "$guard" verification_state)" == guest-ready ]]
[[ "$(read_guard "$guard" original_guest_state)" == running ]]
[[ "$(read_guard "$guard" original_boot_marker)" == lxc-a ]]
[[ "$(read_guard "$guard" guest_boot_marker)" == lxc-b ]]
grep -Fq 'pct reboot 111' "$FIXTURE_COMMANDS"

# Unchanged boot identity, unsafe initial state, and unavailable post-reboot
# readiness cannot be reported as successful.
operation=uu-op-20261211T120001000000000-112-12; run_lxc 112 unchanged ok "$operation"
[[ "$(<"$WORK_DIR/112.rc")" == 124 ]]
guard="$WORK_DIR/ultimate-updater-reboot-112-fixture/jobs/proxmox-task-guards/target-112.json"
[[ "$(read_guard "$guard" state)" == task-completed && "$(read_guard "$guard" verification_state)" == pending ]]
# A later normal status reconciliation can recover the same terminal task once
# a fresh lifecycle probe observes a new guest boot marker.
UU_JOB_STATE_DIR="$WORK_DIR/ultimate-updater-reboot-112-fixture/jobs" \
  UU_PROXMOX_TASK_GUARD_DIR="$WORK_DIR/ultimate-updater-reboot-112-fixture/jobs/proxmox-task-guards" \
  UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" \
  bash -c '. "$1/target-runtime.sh"; PROXMOX_TASK_GUARD_RECONCILE lxc 112 "" node1 lxc-b' \
  _ "$ROOT_DIR"
[[ "$(read_guard "$guard" verification_state)" == guest-ready ]]
[[ "$(read_guard "$guard" guest_boot_marker)" == lxc-b ]]
operation=uu-op-20261211T120002000000000-113-13; run_lxc 113 unsafe ok "$operation"
[[ "$(<"$WORK_DIR/113.rc")" == 44 ]]
if grep -Fq 'pct reboot 113' "$FIXTURE_COMMANDS"; then exit 1; fi
operation=uu-op-20261211T120003000000000-114-14; run_lxc 114 unavailable-after ok "$operation"
[[ "$(<"$WORK_DIR/114.rc")" == 124 ]]
guard="$WORK_DIR/ultimate-updater-reboot-114-fixture/jobs/proxmox-task-guards/target-114.json"
[[ "$(read_guard "$guard" verification_state)" == pending ]]

# A different operation cannot overwrite this unresolved target guard.
if UU_JOB_STATE_DIR="$(dirname -- "$guard")/.." UU_PROXMOX_TASK_GUARD_DIR="$(dirname -- "$guard")" \
  UU_PROXMOX_TASK_OWNER_NODE=node1 UU_PROXMOX_TASK_OPERATION_ID=uu-op-20261211T120004100000000-999-99 \
  bash -c '. "$1/target-runtime.sh"; PROXMOX_TASK_GUARD_PREPARE lxc 114 reboot' _ "$ROOT_DIR"; then exit 1; fi

# Timed-out PVE tasks retain their durable UPID and unresolved verification.
operation=uu-op-20261211T120004000000000-115-15; run_lxc 115 changed running "$operation" false 0
[[ "$(<"$WORK_DIR/115.rc")" == 124 ]]
guard="$WORK_DIR/ultimate-updater-reboot-115-fixture/jobs/proxmox-task-guards/target-115.json"
[[ "$(read_guard "$guard" state)" == task-running ]]
[[ "$(read_guard "$guard" upid)" == UPID:node1:* ]]

# QGA VM reboot follows the same task and readiness contract.
unit=ultimate-updater-reboot-117-fixture; operation=uu-op-20261211T120006000000000-117-17
dir="$WORK_DIR/$unit/jobs"; mkdir -p "$dir"
printf 'schema_version=1\nunit=%s\ntarget=117\nstate=running\nstarted_at=2026-12-11T12:00:00Z\ntype=reboot\noperation_id=%s\nowner_node=node1\n' "$unit" "$operation" > "$dir/$unit.state"
FIXTURE_PROBE_MODE=changed FIXTURE_TASK_MODE=ok UU_JOB_STATE_DIR="$dir" UU_LOCAL_FILES="$WORK_DIR/etc" \
  UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" UU_CLUSTER_LOCAL_NODE=node1 \
  UU_CLUSTER_RESOURCES_JSON='[{"type":"qemu","vmid":117,"node":"node1"}]' \
  UU_TARGET_RUNTIME_FILE="$ROOT_DIR/target-runtime.sh" \
  UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" UU_PROXMOX_TASK_GUARD_DIR="$dir/proxmox-task-guards" \
  UU_JOB_OPERATION_ID="$operation" UU_PROXMOX_TASK_OWNER_NODE=node1 UU_PROXMOX_TASK_WAIT_TIMEOUT=2 \
  UU_PROXMOX_TASK_POLL_INTERVAL=0 DEBUG=false bash "$ROOT_DIR/job-runner.sh" run-reboot \
  "$unit" 117 vm "" root 22 "" true node1 > "$WORK_DIR/117.out" 2>&1
[[ "$(read_state "$dir/$unit.state" state)" == completed ]]
[[ "$(read_guard "$dir/proxmox-task-guards/target-117.json" verification_state)" == guest-ready ]]

# An enabled VM SSH profile is used for the readiness probes (not silently
# bypassed via QGA); the resolved transport remains distinct from node identity.
mkdir -p "$WORK_DIR/etc/VMs"
printf '[vm:118]\nhost=guest.example\nuser=root\nport=22\n' > "$WORK_DIR/etc/internal-ssh.conf"
printf 'IP="fallback.example"\nUSER="root"\nSSH_VM_PORT="22"\n' > "$WORK_DIR/etc/VMs/118"
unit=ultimate-updater-reboot-118-ssh-fixture; operation=uu-op-20261211T120006500000000-118-18
dir="$WORK_DIR/$unit/jobs"; mkdir -p "$dir"
printf 'schema_version=1\nunit=%s\ntarget=118\nstate=running\nstarted_at=2026-12-11T12:00:00Z\ntype=reboot\noperation_id=%s\nowner_node=node1\n' "$unit" "$operation" > "$dir/$unit.state"
FIXTURE_PROBE_MODE=changed FIXTURE_TASK_MODE=ok UU_JOB_STATE_DIR="$dir" UU_LOCAL_FILES="$WORK_DIR/etc" \
  UU_INTERNAL_SSH_FILE="$ROOT_DIR/internal-ssh.sh" UU_INTERNAL_SSH_CONFIG_FILE="$WORK_DIR/etc/internal-ssh.conf" \
  UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" UU_CLUSTER_LOCAL_NODE=node1 \
  UU_CLUSTER_RESOURCES_JSON='[{"type":"qemu","vmid":118,"node":"node1"}]' \
  UU_TARGET_RUNTIME_FILE="$ROOT_DIR/target-runtime.sh" \
  UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" UU_PROXMOX_TASK_GUARD_DIR="$dir/proxmox-task-guards" \
  UU_JOB_OPERATION_ID="$operation" UU_PROXMOX_TASK_OWNER_NODE=node1 UU_PROXMOX_TASK_WAIT_TIMEOUT=2 \
  UU_PROXMOX_TASK_POLL_INTERVAL=0 DEBUG=false bash "$ROOT_DIR/job-runner.sh" run-reboot \
  "$unit" 118 vm "" root 22 "" true node1 > "$WORK_DIR/118-ssh.out" 2>&1
[[ "$(read_state "$dir/$unit.state" state)" == completed ]]
[[ "$(read_guard "$dir/proxmox-task-guards/target-118.json" verification_state)" == guest-ready ]]
grep -Fq 'root@guest.example' "$FIXTURE_DIR/ssh-commands"

# Simulate worker death after Proxmox accepted a task but before an UPID was
# captured. A later process recovers one exact terminal task, not a time-based guess.
operation=uu-op-20261211T120007000000000-118-18; run_lxc 118 changed ok "$operation" true 2
[[ "$(<"$WORK_DIR/118.rc")" != 0 ]]
guard="$WORK_DIR/ultimate-updater-reboot-118-fixture/jobs/proxmox-task-guards/target-118.json"
[[ "$(read_guard "$guard" state)" == submission-unknown ]]
start_epoch=$(read_guard "$guard" started_epoch)
printf '[{"id":"118","type":"vzreboot","upid":"UPID:node1:00000001:00000002:00000003:vzreboot:118:root@pam:","starttime":%s,"status":"OK"}]\n' \
  "$start_epoch" > "$WORK_DIR/tasks-118.json"
if ! FIXTURE_TASKS_FILE="$WORK_DIR/tasks-118.json" UU_JOB_STATE_DIR="$WORK_DIR/ultimate-updater-reboot-118-fixture/jobs" \
  UU_PROXMOX_TASK_GUARD_DIR="$(dirname -- "$guard")" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" \
  bash -c '. "$1/target-runtime.sh"; PROXMOX_TASK_GUARD_RECONCILE lxc 118 "$2" node1 lxc-b' \
  _ "$ROOT_DIR" "$operation" > "$WORK_DIR/reconcile-118.out" 2>&1; then
  cat "$WORK_DIR/reconcile-118.out" >&2
  exit 1
fi
[[ "$(read_guard "$guard" state)" == task-completed && "$(read_guard "$guard" verification_state)" == guest-ready ]]

# A second running PVE task for the same guest blocks reconciliation even
# after the recorded UPID itself has become terminal.
operation=uu-op-20261211T120007250000000-123-23
guard_dir="$WORK_DIR/competing/proxmox-task-guards"; mkdir -p "$guard_dir"
UU_JOB_STATE_DIR="$WORK_DIR/competing" UU_PROXMOX_TASK_GUARD_DIR="$guard_dir" \
  UU_PROXMOX_TASK_OWNER_NODE=node1 UU_PROXMOX_TASK_OPERATION_ID="$operation" \
  UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" UU_CLUSTER_LOCAL_NODE=node1 \
  UU_CLUSTER_RESOURCES_JSON='[{"type":"lxc","vmid":123,"node":"node1"}]' \
  GUEST_LIFECYCLE_KIND=lxc GUEST_LIFECYCLE_TARGET=123 GUEST_LIFECYCLE_ORIGINAL_STATE=running \
  GUEST_LIFECYCLE_BOOT_MARKER=lxc-a UU_PROXMOX_TASK_ORIGINAL_BOOT_MARKER=lxc-a \
  bash -c '. "$1/cluster-target.sh"; . "$1/target-runtime.sh"; GUEST_LIFECYCLE_KIND=lxc; GUEST_LIFECYCLE_TARGET=123; \
    GUEST_LIFECYCLE_ORIGINAL_STATE=running; GUEST_LIFECYCLE_BOOT_MARKER=lxc-a; \
    RUN_PROXMOX_COMMAND pct reboot 123' _ "$ROOT_DIR" > "$WORK_DIR/123.out" 2>&1
guard="$guard_dir/target-123.json"
printf '[{"id":"123","type":"qmstart","upid":"UPID:node1:00000009:00000009:00000009:qmstart:123:root@pam:","status":"RUNNING"}]\n' \
  > "$WORK_DIR/competing-tasks.json"
if FIXTURE_TASKS_FILE="$WORK_DIR/competing-tasks.json" \
  FIXTURE_COMPETING_UPID='UPID:node1:00000009:00000009:00000009:qmstart:123:root@pam:' \
  UU_JOB_STATE_DIR="$WORK_DIR/competing" \
  UU_PROXMOX_TASK_GUARD_DIR="$guard_dir" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" \
  bash -c '. "$1/target-runtime.sh"; PROXMOX_TASK_GUARD_RECONCILE lxc 123 "$2" node1 lxc-b' \
  _ "$ROOT_DIR" "$operation"; then exit 1; fi
[[ "$(read_guard "$guard" verification_state)" == pending ]]

# SIGTERM after task acceptance leaves the UPID on disk. A fresh worker later
# verifies the terminal task, absence of competitors, and safe changed boot ID.
operation=uu-op-20261211T120007500000000-122-22
guard_dir="$WORK_DIR/sigterm/proxmox-task-guards"
mkdir -p "$guard_dir"
FIXTURE_BLOCK_TASK=true UU_JOB_STATE_DIR="$WORK_DIR/sigterm" UU_PROXMOX_TASK_GUARD_DIR="$guard_dir" \
  UU_PROXMOX_TASK_OWNER_NODE=node1 UU_PROXMOX_TASK_OPERATION_ID="$operation" \
  UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" UU_CLUSTER_LOCAL_NODE=node1 \
  UU_CLUSTER_RESOURCES_JSON='[{"type":"lxc","vmid":122,"node":"node1"}]' \
  UU_PROXMOX_TASK_WAIT_TIMEOUT=10 UU_PROXMOX_TASK_POLL_INTERVAL=0 \
  bash -c 'source "$1/cluster-target.sh"; source "$1/target-runtime.sh"; GUEST_LIFECYCLE_KIND=lxc; GUEST_LIFECYCLE_TARGET=122; \
    GUEST_LIFECYCLE_ORIGINAL_STATE=running; GUEST_LIFECYCLE_BOOT_MARKER=lxc-a; \
    UU_PROXMOX_TASK_ORIGINAL_BOOT_MARKER=lxc-a; RUN_PROXMOX_COMMAND pct reboot 122' \
  _ "$ROOT_DIR" > "$WORK_DIR/sigterm.out" 2>&1 &
worker_pid=$!
for _ in {1..300}; do
  [[ -e "$WORK_DIR/task-accepted" ]] && break
  sleep 0.01
done
[[ -e "$WORK_DIR/task-accepted" ]]
guard="$guard_dir/target-122.json"
for _ in {1..300}; do
  [[ -f "$guard" ]] && [[ "$(read_guard "$guard" state)" == task-running ]] && break
  sleep 0.01
done
actual_guard_state=$(read_guard "$guard" state)
if [[ "$actual_guard_state" != task-running ]]; then
  printf 'observed guard state: <%s>\n' "$actual_guard_state" >&2
  cat "$WORK_DIR/sigterm.out" >&2
  python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])),indent=2))' "$guard" >&2
  exit 1
fi
kill -TERM "$worker_pid"
: > "$WORK_DIR/release-task"
wait "$worker_pid" 2>/dev/null || true
for _ in {1..100}; do
  pct_pid=$(<"$WORK_DIR/blocked-pct.pid")
  kill -0 "$pct_pid" 2>/dev/null || break
  sleep 0.01
done
FIXTURE_TASKS_FILE="$WORK_DIR/tasks.json" UU_JOB_STATE_DIR="$WORK_DIR/sigterm" \
  UU_PROXMOX_TASK_GUARD_DIR="$guard_dir" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" \
  bash -c '. "$1/target-runtime.sh"; PROXMOX_TASK_GUARD_RECONCILE lxc 122 "$2" node1 lxc-b' \
  _ "$ROOT_DIR" "$operation"
[[ "$(read_guard "$guard" verification_state)" == guest-ready ]]
[[ "$(read_guard "$guard" guest_boot_marker)" == lxc-b ]]

# A proven failed task can reconcile when the guest is safe. Operation mismatch,
# an active task, and a node/API failure remain blocked; another VMID is independent.
operation=uu-op-20261211T120008000000000-119-19; run_lxc 119 changed failed "$operation"
guard="$WORK_DIR/ultimate-updater-reboot-119-fixture/jobs/proxmox-task-guards/target-119.json"
[[ "$(read_guard "$guard" state)" == task-failed ]]
if ! FIXTURE_TASK_MODE=failed FIXTURE_TASKS_FILE="$WORK_DIR/tasks.json" \
  UU_JOB_STATE_DIR="$WORK_DIR/ultimate-updater-reboot-119-fixture/jobs" \
  UU_PROXMOX_TASK_GUARD_DIR="$(dirname -- "$guard")" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" \
  bash -c '. "$1/target-runtime.sh"; PROXMOX_TASK_GUARD_RECONCILE lxc 119 "$2" node1 lxc-a' \
  _ "$ROOT_DIR" "$operation" > "$WORK_DIR/reconcile-119.out" 2>&1; then
  cat "$WORK_DIR/reconcile-119.out" >&2
  exit 1
fi
[[ "$(read_guard "$guard" verification_state)" == guest-ready ]]

operation=uu-op-20261211T120009000000000-120-20; run_lxc 120 changed running "$operation" false 0
guard="$WORK_DIR/ultimate-updater-reboot-120-fixture/jobs/proxmox-task-guards/target-120.json"
for mode in mismatch unavailable; do
  if [[ "$mode" == mismatch ]]; then
    if UU_PROXMOX_TASK_GUARD_DIR="$(dirname -- "$guard")" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" \
      bash -c '. "$1/target-runtime.sh"; PROXMOX_TASK_GUARD_RECONCILE lxc 120 wrong-operation node1 lxc-b' _ "$ROOT_DIR"; then exit 1; fi
  else
    if FIXTURE_NODE_UNREACHABLE=true UU_PROXMOX_TASK_GUARD_DIR="$(dirname -- "$guard")" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" \
      bash -c '. "$1/target-runtime.sh"; PROXMOX_TASK_GUARD_RECONCILE lxc 120 "$2" node1 lxc-b' _ "$ROOT_DIR" "$operation"; then exit 1; fi
  fi
done
UU_JOB_STATE_DIR="$WORK_DIR/ultimate-updater-reboot-115-fixture/jobs" \
  UU_PROXMOX_TASK_GUARD_DIR="$WORK_DIR/ultimate-updater-reboot-115-fixture/jobs/proxmox-task-guards" \
  UU_PROXMOX_TASK_OWNER_NODE=node1 UU_PROXMOX_TASK_OPERATION_ID=uu-op-20261211T120010000000000-121-21 \
  bash -c '. "$1/target-runtime.sh"; PROXMOX_TASK_GUARD_PREPARE lxc 121 reboot' _ "$ROOT_DIR"
[[ -f "$WORK_DIR/ultimate-updater-reboot-115-fixture/jobs/proxmox-task-guards/target-121.json" ]]

printf 'WebUI guest reboot lifecycle and durable task reconciliation: PASS\n'
