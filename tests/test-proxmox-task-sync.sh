#!/usr/bin/env bash
set -euo pipefail
trap 'rc=$?; printf "test failure at line %s (exit %s): %s\\n" "$LINENO" "$rc" "$BASH_COMMAND" >&2' ERR

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin"

cat > "$WORK_DIR/bin/pct" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == status ]]; then printf 'status: running\n'; exit 0; fi
printf '%s\n' "$*" >> "$FIXTURE_COMMANDS"
if [[ "${FIXTURE_NO_UPID:-false}" == true ]]; then
  printf '%s\n' "${FIXTURE_OUTPUT:-no task output}"
  exit "${FIXTURE_COMMAND_RC:-0}"
fi
target="${2:-0}"
printf '<root@pam> starting task UPID:%s:00000001:00000002:00000003:vz%s:%s:root@pam:\n' \
  "${FIXTURE_NODE:-node1}" "${1:-task}" "$target"
printf 'fixture progress for %s\n' "$target"
exit "${FIXTURE_COMMAND_RC:-0}"
EOF

cat > "$WORK_DIR/bin/qm" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == status ]]; then printf 'status: running\n'; exit 0; fi
printf '%s\n' "$*" >> "$FIXTURE_COMMANDS"
target="${2:-0}"
printf '<root@pam> starting task UPID:%s:00000001:00000002:00000003:qm%s:%s:root@pam:\n' \
  "${FIXTURE_NODE:-node1}" "${1:-task}" "$target"
EOF

cat > "$WORK_DIR/bin/vzdump" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FIXTURE_COMMANDS"
if [[ "${FIXTURE_MODE:-ok}" == progress-barrier ]]; then
  printf 'fixture backup progress 50%%\r'
  : > "$FIXTURE_DIR/progress-ready"
  while [[ ! -e "$FIXTURE_DIR/command.release" ]]; do sleep 0.01; done
fi
printf '<root@pam> starting task UPID:%s:00000001:00000002:00000003:vzdump:%s:root@pam:\n' \
  "${FIXTURE_NODE:-node1}" "${1:-0}"
printf 'backup progress 25%%\n'
EOF

cat > "$WORK_DIR/bin/ssh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FIXTURE_COMMANDS"
remote_command="${!#}"
target=$(sed -nE 's/^(pct|qm) (snapshot|delsnapshot|start|shutdown|stop|reboot|suspend|resume|push|fstrim) ([0-9]+)( .*)?$/\3/p' <<< "$remote_command")
verb=$(sed -nE 's/^(pct|qm) (snapshot|delsnapshot|start|shutdown|stop|reboot|suspend|resume|push|fstrim) ([0-9]+)( .*)?$/\2/p' <<< "$remote_command")
printf '<root@pam> starting task UPID:%s:00000001:00000002:00000003:%s:%s:root@pam:\n' \
  "${FIXTURE_NODE:-node2}" "$verb" "$target"
EOF

cat > "$WORK_DIR/bin/pvesh" <<'EOF'
#!/usr/bin/env bash
path="${2:-}"
printf '%s\n' "$*" >> "$FIXTURE_QUERIES"
if [[ "$path" == */tasks ]]; then
  source_name=archive start=0
  while (($#)); do
    case "$1" in
      --source) source_name="${2:-archive}"; shift 2 ;;
      --start) start="${2:-0}"; shift 2 ;;
      *) shift ;;
    esac
  done
  task_json() {
    printf '{"upid":"%s","node":"%s","id":"%s","type":"%s","starttime":%s,"status":"%s"}' \
      "$1" "$2" "$3" "$4" "$5" "$6"
  }
  case "${FIXTURE_LIST_MODE:-empty}" in
    empty) printf '[]\n' ;;
    wrapped-empty) printf '{"data":[],"total":0}\n' ;;
    wrapped-active)
      task_json "$FIXTURE_ALLOWED_UPID" node1 101 vzsnapshot "$(date +%s)" RUNNING | sed 's/^/\{"data":\[/; s/$/\],"total":1\}/'
      ;;
    wrapped-result)
      task_json "$FIXTURE_ALLOWED_UPID" node1 101 vzsnapshot "$(date +%s)" RUNNING | sed 's/^/\{"result":\[/; s/$/\],"total":1\}/'
      ;;
    native-active)
      task_json "$FIXTURE_ALLOWED_UPID" node1 101 vzsnapshot "$(date +%s)" RUNNING | sed 's/^/[/; s/$/]/'
      ;;
    identity-mismatch)
      task_json 'UPID:node1:00000015:00000016:00000017:vzsnapshot:101:root@pam:' node1 999 vzsnapshot "$(date +%s)" RUNNING | sed 's/^/[/; s/$/]/'
      ;;
    active-competing)
      printf '['
      task_json 'UPID:node1:00000011:00000012:00000013:vzsnapshot:101:root@pam:' node1 101 vzsnapshot "$(date +%s)" RUNNING
      printf ']\n'
      ;;
    paged-active)
      if [[ "$start" == 0 ]]; then
        printf '{"data":['
        task_json "$FIXTURE_ALLOWED_UPID" node1 606 vzsnapshot "$(date +%s)" RUNNING
        printf '],"total":2}\n'
      else
        printf '{"data":['
        task_json 'UPID:node1:00000021:00000022:00000023:vzsnapshot:606:root@pam:' node1 606 vzsnapshot "$(date +%s)" RUNNING
        printf '],"total":2}\n'
      fi
      ;;
    native-paged-active)
      if [[ "$start" == 0 ]]; then
        task_json "$FIXTURE_ALLOWED_UPID" node1 616 vzsnapshot "$(date +%s)" RUNNING | sed 's/^/[/; s/$/]/'
      else
        printf '[]\n'
      fi
      ;;
    archived-success|archived-failed|archived-status-mismatch|archived-vzdump)
      if [[ "$source_name" == all ]]; then
        if [[ "$FIXTURE_LIST_MODE" == archived-failed ]]; then list_status='TASK ERROR: fixture failure'; else list_status=OK; fi
        task_type=vzsnapshot
        [[ "$FIXTURE_LIST_MODE" != archived-vzdump ]] || task_type=vzdump
        task_json "$FIXTURE_RECOVERY_UPID" node1 "$FIXTURE_RECOVERY_TARGET" "$task_type" "$(date +%s)" "$list_status" | sed 's/^/[/; s/$/]/'
      else
        printf '[]\n'
      fi
      ;;
    archived-paged)
      if [[ "$source_name" != all ]]; then
        printf '[]\n'
      elif [[ "$start" == 0 ]]; then
        printf '{"data":['
        task_json "UPID:node1:00000031:00000032:00000033:vzdelsnapshot:$FIXTURE_RECOVERY_TARGET:root@pam:" node1 "$FIXTURE_RECOVERY_TARGET" vzdelsnapshot "$(date +%s)" OK
        printf '],"total":2}\n'
      else
        printf '{"data":['
        task_json "$FIXTURE_RECOVERY_UPID" node1 "$FIXTURE_RECOVERY_TARGET" vzsnapshot "$(date +%s)" OK
        printf '],"total":2}\n'
      fi
      ;;
    active-recovery)
      if [[ "$source_name" == all ]]; then
        task_json "$FIXTURE_RECOVERY_UPID" node1 "$FIXTURE_RECOVERY_TARGET" vzsnapshot "$(date +%s)" RUNNING | sed 's/^/[/; s/$/]/'
      else
        printf '[]\n'
      fi
      ;;
    incomplete-total) printf '{"data":[],"total":2}\n' ;;
    malformed-json) printf 'not json\n' ;;
    malformed-shape) printf '{"unexpected":[]}\n' ;;
    query-failed) printf 'fixture task-list API unavailable\n' >&2; exit 1 ;;
    *) printf '[]\n' ;;
  esac
  exit 0
fi
if [[ "$path" == */tasks/*/status && -n "${FIXTURE_RECOVERY_STATUS:-}" ]]; then
  case "$FIXTURE_RECOVERY_STATUS" in
    success) printf '{"data":{"status":"stopped","exitstatus":"OK"}}\n' ;;
    failed) printf '{"status":"stopped","exitstatus":"TASK ERROR: fixture failure"}\n' ;;
    running) printf '{"status":"running"}\n' ;;
    *) printf '{"status":"stopped"}\n' ;;
  esac
  exit 0
fi
if [[ "${FIXTURE_MODE:-ok}" == barrier ]]; then
  target=$(sed -nE 's#.*UPID:[^:]+:[^:]+:[^:]+:[^:]+:[^:]+:([0-9]+):.*#\1#p' <<< "$path")
  : > "$FIXTURE_DIR/pvesh.started.$target"
  while [[ ! -e "$FIXTURE_DIR/release" ]]; do sleep 0.01; done
  printf '{"status":"stopped","exitstatus":"OK"}\n'
  exit 0
fi
case "${FIXTURE_MODE:-ok}" in
  delayed)
    count=0
    [[ ! -f "$FIXTURE_QUERY_COUNT" ]] || count=$(<"$FIXTURE_QUERY_COUNT")
    count=$((count + 1)); printf '%s\n' "$count" > "$FIXTURE_QUERY_COUNT"
    if (( count == 1 )); then printf '{"status":"running"}\n'; else printf '{"status":"stopped","exitstatus":"OK"}\n'; fi
    ;;
  failed) printf '{"status":"stopped","exitstatus":"TASK ERROR: storage operation failed"}\n' ;;
  running) printf '{"status":"running"}\n' ;;
  bad-json) printf 'not json\n' ;;
  query-failed) printf 'fixture API unavailable\n' >&2; exit 1 ;;
  *) printf '{"status":"stopped","exitstatus":"OK"}\n' ;;
esac
EOF
chmod 750 "$WORK_DIR/bin/"*

export PATH="$WORK_DIR/bin:$PATH"
export FIXTURE_DIR="$WORK_DIR"
export FIXTURE_COMMANDS="$WORK_DIR/commands"
export FIXTURE_QUERIES="$WORK_DIR/queries"
export FIXTURE_QUERY_COUNT="$WORK_DIR/query-count"
export UU_JOB_WORK_DIR="$WORK_DIR"
export UU_JOB_STATE_DIR="$WORK_DIR/job-state"
export UU_PROXMOX_TASK_GUARD_DIR="$WORK_DIR/job-state/proxmox-task-guards"
export UU_PROXMOX_TASK_OWNER_NODE=node1
export UU_PROXMOX_TASK_OPERATION_ID=uu-op-20261211T120000000000000-123-45
export UU_PROXMOX_TASK_WAIT_TIMEOUT=2
export UU_PROXMOX_TASK_POLL_INTERVAL=0
export UU_PROXMOX_TASK_QUERY_TIMEOUT=1
: > "$FIXTURE_COMMANDS"
: > "$FIXTURE_QUERIES"

# shellcheck source=/dev/null
source "$ROOT_DIR/target-runtime.sh"

# These production commands all emit asynchronous task UPIDs and therefore
# must route through the same status waiter.
for command in \
  'pct snapshot 101 snap' 'pct delsnapshot 101 snap' 'pct start 101' \
  'pct shutdown 101' 'pct reboot 101' 'pct push 101 -- /tmp/a /root/a' \
  'pct fstrim 101' 'qm snapshot 202 snap' 'qm start 202' 'qm shutdown 202' \
  'qm reboot 202' 'qm resume 202' 'qm suspend 202' 'vzdump 101 --mode snapshot'; do
  read -r -a argv <<< "$command"
  PROXMOX_TASK_CONTEXT "${argv[@]}"
  [[ "$PROXMOX_TASK_REQUIRED" == true ]]
done

# Streaming command path: a delayed task must be polled until stopped/OK;
# the mutating command itself must never be repeated and progress stays live.
FIXTURE_MODE=delayed DEBUG=false RUN_PROXMOX_COMMAND pct snapshot 101 snap >"$WORK_DIR/stream" 2>&1
[[ "$PROXMOX_TASK_LAST_STATE" == completed ]]
[[ "$(cat "$FIXTURE_QUERY_COUNT")" -eq 2 ]]
[[ "$(wc -l < "$FIXTURE_COMMANDS")" -eq 1 ]]
grep -Fq 'fixture progress for 101' "$WORK_DIR/stream"
if grep -Fq 'UPID:' "$WORK_DIR/stream"; then
  cat "$WORK_DIR/stream" >&2
  cat "$FIXTURE_QUERIES" >&2
  exit 1
fi
if find "$WORK_DIR" -maxdepth 1 -name '.uu-proxmox-task.*' -print -quit | grep -q .; then exit 1; fi

# Capture path (used for snapshots) also waits and preserves output for the
# caller to classify, while keeping task identifiers out of normal output.
: > "$FIXTURE_QUERY_COUNT"
FIXTURE_MODE=ok DEBUG=false RUN_PROXMOX_CAPTURE qm snapshot 202 snap >"$WORK_DIR/capture-normal"
[[ "$PROXMOX_TASK_LAST_STATE" == completed ]]
[[ "$PROXMOX_CAPTURE_OUTPUT" == *'UPID:'* ]]
[[ ! -s "$WORK_DIR/capture-normal" ]]

# Backup progress uses carriage-return updates. It must reach the terminal
# while vzdump is still running, not only after the task process exits.
FIXTURE_MODE=progress-barrier DEBUG=false RUN_PROXMOX_COMMAND vzdump 101 --mode stop >"$WORK_DIR/progress" 2>&1 &
progress_pid=$!
for _ in {1..100}; do
  [[ -e "$WORK_DIR/progress-ready" ]] && break
  sleep 0.01
done
[[ -e "$WORK_DIR/progress-ready" ]]
for _ in {1..100}; do
  grep -Fq 'fixture backup progress 50%' "$WORK_DIR/progress" && break
  sleep 0.01
done
grep -Fq 'fixture backup progress 50%' "$WORK_DIR/progress"
kill -0 "$progress_pid"
: > "$WORK_DIR/command.release"
wait "$progress_pid"
grep -Fq '/tasks/UPID:node1:00000001:00000002:00000003:vzdump:101:root@pam:/status' "$FIXTURE_QUERIES"
# Production update flow verifies guest readiness after backup before another
# lifecycle task for this VMID is allowed.
PROXMOX_TASK_GUARD_RECONCILE lxc 101 "$UU_PROXMOX_TASK_OPERATION_ID" node1 fixture-boot-marker

# Task-list APIs return native arrays (including []); wrappers are accepted
# for callers that add an envelope. The source, not a list-row status field,
# determines whether the rows are active. A same-target active task is allowed
# only when it is the guarded UPID.
FIXTURE_ALLOWED_UPID='UPID:node1:00000041:00000042:00000043:vzsnapshot:101:root@pam:'
export FIXTURE_ALLOWED_UPID
for list_mode in empty wrapped-empty wrapped-active wrapped-result native-active; do
  if ! FIXTURE_LIST_MODE="$list_mode" PROXMOX_TASK_TARGET_NO_COMPETING_TASKS node1 101 "$FIXTURE_ALLOWED_UPID"; then
    printf 'unexpected task-list rejection for fixture %s: %s\n' \
      "$list_mode" "${PROXMOX_TASK_LAST_DIAGNOSTIC:-no diagnostic}" >&2
    exit 1
  fi
done
grep -Fq '/nodes/node1/tasks --vmid 101 --source active --start 0 --limit 100 --output-format json' "$FIXTURE_QUERIES"

if FIXTURE_LIST_MODE=active-competing FIXTURE_RECOVERY_STATUS=running \
  PROXMOX_TASK_TARGET_NO_COMPETING_TASKS node1 101 "$FIXTURE_ALLOWED_UPID"; then
  echo 'a competing active task was not rejected' >&2
  exit 1
fi
[[ "$PROXMOX_TASK_LAST_DIAGNOSTIC" == competing_active_task_present ]]

# Competing-task checks paginate every full page. The second page contains a
# distinct active UPID and must prevent reconciliation.
FIXTURE_ALLOWED_UPID='UPID:node1:00000011:00000012:00000013:vzsnapshot:606:root@pam:'
if FIXTURE_LIST_MODE=paged-active FIXTURE_RECOVERY_STATUS=running UU_PROXMOX_TASK_PAGE_SIZE=1 \
  PROXMOX_TASK_TARGET_NO_COMPETING_TASKS node1 606 "$FIXTURE_ALLOWED_UPID"; then
  echo 'a competing task on a later page was not rejected' >&2
  exit 1
fi
grep -Fq -- '--source active --start 0 --limit 1' "$FIXTURE_QUERIES"
grep -Fq -- '--source active --start 1 --limit 1' "$FIXTURE_QUERIES"

# Native arrays have no pagination total in pvesh output; a full first page
# therefore requires one more page before the result is declared complete.
FIXTURE_ALLOWED_UPID='UPID:node1:00000025:00000026:00000027:vzsnapshot:616:root@pam:'
if ! FIXTURE_LIST_MODE=native-paged-active UU_PROXMOX_TASK_PAGE_SIZE=1 \
  PROXMOX_TASK_TARGET_NO_COMPETING_TASKS node1 616 "$FIXTURE_ALLOWED_UPID"; then
  echo "native-array pagination failed: ${PROXMOX_TASK_LAST_DIAGNOSTIC:-no diagnostic}" >&2
  exit 1
fi
grep -Fq -- '--source active --start 0 --limit 1' "$FIXTURE_QUERIES"
grep -Fq -- '--source active --start 1 --limit 1' "$FIXTURE_QUERIES"
FIXTURE_ALLOWED_UPID='UPID:node1:00000041:00000042:00000043:vzsnapshot:101:root@pam:'

for fixture_mode in malformed-json malformed-shape identity-mismatch incomplete-total query-failed; do
  if FIXTURE_LIST_MODE="$fixture_mode" \
    PROXMOX_TASK_TARGET_NO_COMPETING_TASKS node1 101 "$FIXTURE_ALLOWED_UPID"; then
    echo "malformed/incomplete active task response was accepted: $fixture_mode" >&2
    exit 1
  fi
done

# A missing UPID is recovered only from a complete all-task listing, and
# terminal state/exitstatus comes from the individual status endpoint, not
# the task-list row's human-readable status text.
prepare_recovery_guard() {
  local target="$1" operation="$2" kind="${3:-lxc}" verb="${4:-snapshot}"
  export FIXTURE_RECOVERY_TARGET FIXTURE_RECOVERY_UPID
  PROXMOX_TASK_GUARD_FILE="$UU_PROXMOX_TASK_GUARD_DIR/target-$target.json"
  PROXMOX_TASK_GUARD_OPERATION_ID="$operation"
  PROXMOX_TASK_GUARD_OWNER_NODE=node1
  PROXMOX_TASK_GUARD_ORIGINAL_STATE=running
  PROXMOX_TASK_GUARD_ORIGINAL_BOOT_MARKER=''
  PROXMOX_TASK_GUARD_WRITE "$kind" "$target" "$verb" submitting '' ''
}

read_guard_field() {
  python3 - "$1" "$2" <<'PY'
import json, sys
with open(sys.argv[1], encoding='utf-8') as source:
    print(json.load(source).get(sys.argv[2], ''))
PY
}

FIXTURE_RECOVERY_TARGET=707
FIXTURE_RECOVERY_UPID='UPID:node1:00000051:00000052:00000053:vzsnapshot:707:root@pam:'
recovery_operation=uu-op-20261211T120001000000000-707-45
prepare_recovery_guard "$FIXTURE_RECOVERY_TARGET" "$recovery_operation"
FIXTURE_LIST_MODE=archived-success FIXTURE_RECOVERY_STATUS=success \
  PROXMOX_TASK_GUARD_RECONCILE lxc "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" node1 fixture-marker
recovery_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-$FIXTURE_RECOVERY_TARGET.json"
[[ "$(read_guard_field "$recovery_guard" upid)" == "$FIXTURE_RECOVERY_UPID" ]]
[[ "$(read_guard_field "$recovery_guard" state)" == task-completed ]]
[[ "$(read_guard_field "$recovery_guard" exitstatus)" == OK ]]
[[ "$(read_guard_field "$recovery_guard" verification_state)" == guest-ready ]]
grep -Fq '/nodes/node1/tasks --vmid 707 --source all --start 0 --limit 100 --since ' "$FIXTURE_QUERIES"
grep -Fq "/tasks/$FIXTURE_RECOVERY_UPID/status" "$FIXTURE_QUERIES"

FIXTURE_RECOVERY_TARGET=708
FIXTURE_RECOVERY_UPID='UPID:node1:00000061:00000062:00000063:vzsnapshot:708:root@pam:'
recovery_operation=uu-op-20261211T120002000000000-708-45
prepare_recovery_guard "$FIXTURE_RECOVERY_TARGET" "$recovery_operation"
FIXTURE_LIST_MODE=archived-failed FIXTURE_RECOVERY_STATUS=failed \
  PROXMOX_TASK_GUARD_RECONCILE lxc "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" node1 fixture-marker
recovery_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-$FIXTURE_RECOVERY_TARGET.json"
[[ "$(read_guard_field "$recovery_guard" state)" == task-failed ]]
[[ "$(read_guard_field "$recovery_guard" exitstatus)" == 'TASK ERROR: fixture failure' ]]

# Backup submissions share the Proxmox vzdump UPID task type for LXC and VM.
# A worker that loses the UPID may recover it only for the matching canonical
# guest kind, then still must verify terminal status and guest readiness.
for recovery_kind in lxc vm; do
  if [[ "$recovery_kind" == lxc ]]; then FIXTURE_RECOVERY_TARGET=716; else FIXTURE_RECOVERY_TARGET=717; fi
  FIXTURE_RECOVERY_UPID="UPID:node1:000000a1:000000a2:000000a3:vzdump:$FIXTURE_RECOVERY_TARGET:root@pam:"
  recovery_operation="uu-op-20261211T120002100000000-$FIXTURE_RECOVERY_TARGET-45"
  prepare_recovery_guard "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" "$recovery_kind" vzdump
  FIXTURE_LIST_MODE=archived-vzdump FIXTURE_RECOVERY_STATUS=success \
    PROXMOX_TASK_GUARD_RECONCILE "$recovery_kind" "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" node1 fixture-marker
  recovery_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-$FIXTURE_RECOVERY_TARGET.json"
  [[ "$(read_guard_field "$recovery_guard" target_type)" == "$recovery_kind" ]]
  [[ "$(read_guard_field "$recovery_guard" verb)" == vzdump ]]
  [[ "$(read_guard_field "$recovery_guard" upid)" == "$FIXTURE_RECOVERY_UPID" ]]
  [[ "$(read_guard_field "$recovery_guard" state)" == task-completed ]]
  [[ "$(read_guard_field "$recovery_guard" exitstatus)" == OK ]]
  [[ "$(read_guard_field "$recovery_guard" verification_state)" == guest-ready ]]
  grep -Fq "/tasks/$FIXTURE_RECOVERY_UPID/status" "$FIXTURE_QUERIES"
done

# An accepted submission whose UPID was lost but is still active must have its
# identity durably recovered while remaining unresolved until the status API
# reports stopped with an exitstatus.
FIXTURE_RECOVERY_TARGET=715
FIXTURE_RECOVERY_UPID='UPID:node1:00000091:00000092:00000093:vzsnapshot:715:root@pam:'
recovery_operation=uu-op-20261211T120002500000000-715-45
prepare_recovery_guard "$FIXTURE_RECOVERY_TARGET" "$recovery_operation"
if FIXTURE_LIST_MODE=active-recovery FIXTURE_RECOVERY_STATUS=running \
  PROXMOX_TASK_GUARD_RECONCILE lxc "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" node1 fixture-marker; then
  echo 'active task without a persisted UPID was reconciled as terminal' >&2
  exit 1
fi
recovery_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-$FIXTURE_RECOVERY_TARGET.json"
[[ "$(read_guard_field "$recovery_guard" upid)" == "$FIXTURE_RECOVERY_UPID" ]]
[[ "$(read_guard_field "$recovery_guard" state)" == task-running ]]

# Recovery searches beyond the first archive page and remains fail-closed if
# the individual UPID endpoint disagrees with the archive row or is not terminal.
FIXTURE_RECOVERY_TARGET=709
FIXTURE_RECOVERY_UPID='UPID:node1:00000071:00000072:00000073:vzsnapshot:709:root@pam:'
recovery_operation=uu-op-20261211T120003000000000-709-45
prepare_recovery_guard "$FIXTURE_RECOVERY_TARGET" "$recovery_operation"
FIXTURE_LIST_MODE=archived-paged FIXTURE_RECOVERY_STATUS=success UU_PROXMOX_TASK_PAGE_SIZE=1 \
  PROXMOX_TASK_GUARD_RECONCILE lxc "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" node1 fixture-marker
grep -Fq -- '--source all --start 1 --limit 1' "$FIXTURE_QUERIES"
grep -Fq '/tasks/UPID:node1:00000071:00000072:00000073:vzsnapshot:709:root@pam:/status' "$FIXTURE_QUERIES"

fixture_target=710
for fixture_mode in incomplete-total malformed-json malformed-shape; do
  FIXTURE_RECOVERY_TARGET="$fixture_target"
  recovery_operation="uu-op-20261211T120004000000000-$fixture_target-45"
  prepare_recovery_guard "$FIXTURE_RECOVERY_TARGET" "$recovery_operation"
  if FIXTURE_LIST_MODE="$fixture_mode" FIXTURE_RECOVERY_STATUS=success \
    PROXMOX_TASK_GUARD_RECONCILE lxc "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" node1 fixture-marker; then
    echo "incomplete/malformed recovery task list was accepted: $fixture_mode" >&2
    exit 1
  fi
  [[ "$(read_guard_field "$UU_PROXMOX_TASK_GUARD_DIR/target-$FIXTURE_RECOVERY_TARGET.json" state)" == submitting ]]
  fixture_target=$((fixture_target + 1))
done

fixture_target=713
for recovery_status in running missing; do
  FIXTURE_RECOVERY_TARGET="$fixture_target"
  FIXTURE_RECOVERY_UPID="UPID:node1:00000081:00000082:00000083:vzsnapshot:$fixture_target:root@pam:"
  recovery_operation="uu-op-20261211T120005000000000-$fixture_target-45"
  prepare_recovery_guard "$FIXTURE_RECOVERY_TARGET" "$recovery_operation"
  if FIXTURE_LIST_MODE=archived-success FIXTURE_RECOVERY_STATUS="$recovery_status" \
    PROXMOX_TASK_GUARD_RECONCILE lxc "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" node1 fixture-marker; then
    echo "unverified individual UPID state was accepted: $recovery_status" >&2
    exit 1
  fi
  fixture_target=$((fixture_target + 1))
done
unset FIXTURE_RECOVERY_STATUS FIXTURE_RECOVERY_TARGET FIXTURE_RECOVERY_UPID FIXTURE_LIST_MODE

# Remote SSH reboot commands are parsed without evaluating their shell text;
# the UPID's owner node, not the transport alias, is used for task status.
FIXTURE_MODE=ok FIXTURE_NODE=node2 UU_PROXMOX_TASK_OWNER_NODE=node2 DEBUG=false \
  RUN_PROXMOX_COMMAND ssh -q root@node2 'qm reboot 203' >"$WORK_DIR/remote" 2>&1
[[ "$PROXMOX_TASK_LAST_STATE" == completed ]]
grep -Fq '/nodes/node2/tasks/UPID:node2:' "$FIXTURE_QUERIES"

# A terminal task error is a failure even when the initial CLI returned zero;
# preserve the PVE exitstatus and do not retry the operation.
: > "$FIXTURE_COMMANDS"
if FIXTURE_MODE=failed DEBUG=false RUN_PROXMOX_COMMAND pct shutdown 101 >"$WORK_DIR/failed" 2>&1; then
  echo 'failed Proxmox task was treated as successful' >&2
  exit 1
else
  rc=$?
fi
[[ "$rc" -eq 1 && "$PROXMOX_TASK_LAST_STATE" == failed ]]
grep -Fq 'TASK ERROR: storage operation failed' "$WORK_DIR/failed"
[[ "$(wc -l < "$FIXTURE_COMMANDS")" -eq 1 ]]

# Still-running, malformed, and unavailable task status fail closed and mark
# only the affected guest. A later PVE action for it is refused; another ID
# remains independent and is not globally serialized.
for mode in running bad-json query-failed; do
  FIXTURE_MODE="$mode" UU_PROXMOX_TASK_WAIT_TIMEOUT=0 DEBUG=false \
    RUN_PROXMOX_COMMAND qm start 303 >"$WORK_DIR/unverified-$mode" 2>&1 && {
      echo "unverified task status unexpectedly succeeded: $mode" >&2; exit 1;
    }
  [[ "${PROXMOX_TASK_UNVERIFIED_TARGETS[vm:303]}" != "" ]]
  before=$(wc -l < "$FIXTURE_COMMANDS")
  if RUN_PROXMOX_COMMAND qm shutdown 303 >"$WORK_DIR/blocked-$mode" 2>&1; then
    echo "follow-up command was not blocked for unresolved task: $mode" >&2; exit 1
  fi
  [[ "$(wc -l < "$FIXTURE_COMMANDS")" -eq "$before" ]]
done

# A zero-exit async CLI with no UPID is not completion proof.
FIXTURE_NO_UPID=true FIXTURE_COMMAND_RC=0 FIXTURE_OUTPUT='accepted without task id' \
  RUN_PROXMOX_COMMAND pct start 404 >"$WORK_DIR/missing-upid" 2>&1 && {
    echo 'missing UPID was treated as a completed task' >&2; exit 1;
  }
[[ "${PROXMOX_TASK_UNVERIFIED_TARGETS[lxc:404]}" != "" ]]

# A known unsupported snapshot is a command-level result with no task. It
# remains classifiable and does not poison subsequent lifecycle handling.
export FIXTURE_NO_UPID=true FIXTURE_COMMAND_RC=1 FIXTURE_OUTPUT='snapshot feature is not available'
if RUN_PROXMOX_CAPTURE pct snapshot 405 snap >"$WORK_DIR/unsupported" 2>&1; then
  echo 'unsupported snapshot unexpectedly succeeded' >&2; exit 1
else
  rc=$?
fi
unset FIXTURE_NO_UPID FIXTURE_COMMAND_RC FIXTURE_OUTPUT
[[ "$rc" -eq 1 && "$PROXMOX_TASK_LAST_STATE" == command_failed_before_task ]]
if PROXMOX_TASK_TARGET_UNVERIFIED lxc 405; then exit 1; fi

# Two independent guest tasks can wait concurrently; no global task lock is
# introduced. Both queries must arrive before the test releases either one.
export FIXTURE_MODE=barrier FIXTURE_NO_UPID=false
(
  # shellcheck disable=SC1091 # Fixture path is created from this repository root.
  source "$ROOT_DIR/target-runtime.sh"
  DEBUG=false RUN_PROXMOX_COMMAND pct snapshot 501 snap
) >"$WORK_DIR/parallel-501" 2>&1 & first_pid=$!
(
  # shellcheck disable=SC1091 # Fixture path is created from this repository root.
  source "$ROOT_DIR/target-runtime.sh"
  DEBUG=false RUN_PROXMOX_COMMAND qm snapshot 502 snap
) >"$WORK_DIR/parallel-502" 2>&1 & second_pid=$!
ready=false
for _ in {1..200}; do
  if [[ -e "$WORK_DIR/pvesh.started.501" && -e "$WORK_DIR/pvesh.started.502" ]]; then ready=true; break; fi
  sleep 0.01
done
[[ "$ready" == true ]] || {
  : > "$WORK_DIR/release"
  wait "$first_pid" || true
  wait "$second_pid" || true
  echo 'independent task waiters did not reach the status API concurrently' >&2
  cat "$WORK_DIR/parallel-501" "$WORK_DIR/parallel-502" >&2
  cat "$FIXTURE_COMMANDS" "$FIXTURE_QUERIES" >&2
  exit 1
}
: > "$WORK_DIR/release"
wait "$first_pid"
wait "$second_pid"

PROXMOX_TASK_CLEANUP_TEMP_FILES
if find "$WORK_DIR" -maxdepth 1 -name '.uu-proxmox-task.*' -print -quit | grep -q .; then exit 1; fi
printf 'Proxmox task synchronization: PASS\n'
