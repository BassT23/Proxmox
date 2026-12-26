#!/usr/bin/env bash
set -euo pipefail
trap 'rc=$?; printf "test failure at line %s (exit %s): %s\\n" "$LINENO" "$rc" "$BASH_COMMAND" >&2' ERR

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin"

cat > "$WORK_DIR/bin/pct" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == config ]]; then printf 'hostname: fixture\n'; exit 0; fi
if [[ "${1:-}" == status ]]; then printf 'status: %s\n' "${FIXTURE_PVE_GUEST_STATE:-running}"; exit 0; fi
printf '%s\n' "$*" >> "$FIXTURE_COMMANDS"
if [[ "${1:-}" == fstrim ]]; then
  printf 'fixture fstrim completed\n'
  exit "${FIXTURE_COMMAND_RC:-0}"
fi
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
if [[ "${1:-}" == config ]]; then printf 'name: fixture\n'; exit 0; fi
if [[ "${1:-}" == status ]]; then printf 'status: %s\n' "${FIXTURE_PVE_GUEST_STATE:-running}"; exit 0; fi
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
if [[ "${FIXTURE_NO_UPID:-false}" == true ]]; then
  printf '%s\n' "${FIXTURE_OUTPUT:-backup complete}"
  exit "${FIXTURE_COMMAND_RC:-0}"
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
if [[ "$remote_command" =~ ^pct[[:space:]]+fstrim[[:space:]]+[0-9]+ ]]; then
  printf 'fixture remote fstrim completed\n'
  exit "${FIXTURE_COMMAND_RC:-0}"
fi
printf '<root@pam> starting task UPID:%s:00000001:00000002:00000003:%s:%s:root@pam:\n' \
  "${FIXTURE_NODE:-node2}" "$verb" "$target"
EOF

cat > "$WORK_DIR/bin/pvesh" <<'EOF'
#!/usr/bin/env bash
path="${2:-}"
printf '%s\n' "$*" >> "$FIXTURE_QUERIES"
if [[ "$path" == */config ]]; then
  printf '{}\n'
  exit 0
fi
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
    active-termproxy)
      printf '['
      task_json 'UPID:node1:00000011:00000012:00000013:termproxy:101:root@pam:' node1 101 termproxy "$(date +%s)" RUNNING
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
    recovery-push|recovery-push-ambiguous|recovery-vzdump|recovery-start|recovery-start-ambiguous)
      if [[ "$source_name" != all ]]; then
        printf '[]\n'
      else
        task_type=push_file
        [[ "$FIXTURE_LIST_MODE" != recovery-vzdump ]] || task_type=vzdump
        [[ "$FIXTURE_LIST_MODE" != recovery-start && "$FIXTURE_LIST_MODE" != recovery-start-ambiguous ]] || task_type=vzstart
        printf '['
        task_json "$FIXTURE_RECOVERY_UPID" node1 "$FIXTURE_RECOVERY_TARGET" "$task_type" "$(date +%s)" OK
        if [[ "$FIXTURE_LIST_MODE" == recovery-push-ambiguous || "$FIXTURE_LIST_MODE" == recovery-start-ambiguous ]]; then
          printf ','
          task_type=push_file
          [[ "$FIXTURE_LIST_MODE" != recovery-start-ambiguous ]] || task_type=vzstart
          task_json "UPID:node1:000000b1:000000b2:000000b3:$task_type:$FIXTURE_RECOVERY_TARGET:root@pam:" \
            node1 "$FIXTURE_RECOVERY_TARGET" "$task_type" "$(date +%s)" OK
        fi
        printf ']\n'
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
export UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" UU_CLUSTER_LOCAL_NODE=node1
export UU_CLUSTER_RESOURCES_JSON='[{"type":"lxc","vmid":101,"node":"node1"},{"type":"qemu","vmid":202,"node":"node1"},{"type":"qemu","vmid":203,"node":"node2"},{"type":"qemu","vmid":303,"node":"node1"},{"type":"lxc","vmid":404,"node":"node1"},{"type":"lxc","vmid":405,"node":"node1"},{"type":"lxc","vmid":406,"node":"node1"},{"type":"lxc","vmid":407,"node":"node1"},{"type":"lxc","vmid":408,"node":"node1"},{"type":"lxc","vmid":409,"node":"node1"},{"type":"lxc","vmid":410,"node":"node1"},{"type":"lxc","vmid":501,"node":"node1"},{"type":"qemu","vmid":502,"node":"node1"},{"type":"lxc","vmid":606,"node":"node1"},{"type":"lxc","vmid":616,"node":"node1"},{"type":"lxc","vmid":707,"node":"node1"},{"type":"lxc","vmid":708,"node":"node1"},{"type":"lxc","vmid":709,"node":"node1"},{"type":"lxc","vmid":715,"node":"node1"},{"type":"lxc","vmid":716,"node":"node1"},{"type":"qemu","vmid":717,"node":"node1"},{"type":"lxc","vmid":718,"node":"node1"},{"type":"lxc","vmid":719,"node":"node1"},{"type":"lxc","vmid":720,"node":"node1"},{"type":"lxc","vmid":900,"node":"node1"},{"type":"lxc","vmid":901,"node":"node1"},{"type":"lxc","vmid":922,"node":"node1"},{"type":"qemu","vmid":923,"node":"node1"},{"type":"lxc","vmid":924,"node":"node1"}]'
export FIXTURE_DIR="$WORK_DIR"
export FIXTURE_COMMANDS="$WORK_DIR/commands"
export FIXTURE_QUERIES="$WORK_DIR/queries"
export FIXTURE_QUERY_COUNT="$WORK_DIR/query-count"
export UU_STATUS_MODEL_FILE="$WORK_DIR/status.json"
export UU_JOB_WORK_DIR="$WORK_DIR"
export UU_JOB_STATE_DIR="$WORK_DIR/job-state"
export UU_PROXMOX_TASK_GUARD_DIR="$WORK_DIR/job-state/proxmox-task-guards"
export UU_PROXMOX_TASK_OWNER_NODE=node1
export UU_PROXMOX_TASK_OPERATION_ID=uu-op-20261211T120000000000000-123-45
export UU_PROXMOX_TASK_WAIT_TIMEOUT=2
export UU_PROXMOX_TASK_POLL_INTERVAL=0
export UU_PROXMOX_TASK_QUERY_TIMEOUT=1
unset UU_REMOTE_WORK_DIR || true
: > "$FIXTURE_COMMANDS"
: > "$FIXTURE_QUERIES"
printf '{"schema_version":1,"targets":[]}\n' > "$UU_STATUS_MODEL_FILE"

# shellcheck source=/dev/null
source "$ROOT_DIR/cluster-target.sh"
source "$ROOT_DIR/target-runtime.sh"
declare -gA PACKAGE_MUTATION_OPERATIONS=()

# Asynchronous worker submissions must route through the same status waiter.
# pct fstrim is intentionally excluded: PVE executes it synchronously and
# returns a null API result rather than creating an UPID-backed worker.
for command in \
  'pct snapshot 101 snap' 'pct delsnapshot 101 snap' 'pct start 101' \
  'pct shutdown 101' 'pct reboot 101' 'pct push 101 -- /tmp/a /root/a' \
  'qm snapshot 202 snap' 'qm start 202' 'qm shutdown 202' \
  'qm reboot 202' 'qm resume 202' 'qm suspend 202' 'vzdump 101 --mode snapshot'; do
  read -r -a argv <<< "$command"
  PROXMOX_TASK_CONTEXT "${argv[@]}"
  [[ "$PROXMOX_TASK_REQUIRED" == true ]]
done
PROXMOX_TASK_CONTEXT pct fstrim 101 || true
[[ "$PROXMOX_TASK_REQUIRED" == false ]]
PROXMOX_TASK_CONTEXT qm fstrim 202 || true
[[ "$PROXMOX_TASK_REQUIRED" == false ]]
PROXMOX_TASK_CONTEXT ssh -q root@node2 'pct fstrim 101' || true
[[ "$PROXMOX_TASK_REQUIRED" == false ]]

# Synchronous trim completion is established by pct's own exit code; no task
# guard or task-status query is expected.
query_count_before=$(wc -l < "$FIXTURE_QUERIES")
RUN_PROXMOX_COMMAND pct fstrim 718 >"$WORK_DIR/fstrim"
grep -Fq 'fixture fstrim completed' "$WORK_DIR/fstrim"
[[ "$(wc -l < "$FIXTURE_QUERIES")" -eq "$query_count_before" ]]
[[ ! -e "$UU_PROXMOX_TASK_GUARD_DIR/target-718.json" ]]
if FIXTURE_COMMAND_RC=37 RUN_PROXMOX_COMMAND pct fstrim 718 >"$WORK_DIR/fstrim-failed"; then
  echo 'synchronous pct fstrim failure was hidden' >&2; exit 1
else
  rc=$?
fi
[[ "$rc" -eq 37 ]]
if FIXTURE_COMMAND_RC=38 RUN_PROXMOX_COMMAND ssh -q root@node2 'pct fstrim 718' >"$WORK_DIR/remote-fstrim"; then
  echo 'remote synchronous pct fstrim failure was hidden' >&2; exit 1
else
  rc=$?
fi
[[ "$rc" -eq 38 ]]
[[ "$(wc -l < "$FIXTURE_QUERIES")" -eq "$query_count_before" ]]
[[ ! -e "$UU_PROXMOX_TASK_GUARD_DIR/target-718.json" ]]
unset FIXTURE_COMMAND_RC
: > "$FIXTURE_COMMANDS"

# Streaming command path: a delayed task must be polled until stopped/OK;
# the mutating command itself must never be repeated and progress stays live.
if ! FIXTURE_MODE=delayed DEBUG=false RUN_PROXMOX_COMMAND pct snapshot 101 snap >"$WORK_DIR/stream" 2>&1; then
  cat "$WORK_DIR/stream" >&2
  exit 1
fi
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

if task_diagnostic=$(FIXTURE_LIST_MODE=active-termproxy FIXTURE_RECOVERY_STATUS=running \
  PROXMOX_TASK_TARGET_NO_COMPETING_TASKS node1 101 "$FIXTURE_ALLOWED_UPID" 2>&1); then
  echo 'active termproxy task was not rejected' >&2
  exit 1
fi
grep -Fq 'PROXMOX_TASK_BLOCKED type=termproxy target=101 node=node1 reason=competing_active_task_present' \
  <<<"$task_diagnostic"
! grep -Fq 'root@pam' <<<"$task_diagnostic"
! grep -Fq 'UPID:' <<<"$task_diagnostic"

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
  local target="$1" operation="$2" kind="${3:-lxc}" verb="${4:-snapshot}" original="${5:-running}"
  export FIXTURE_RECOVERY_TARGET FIXTURE_RECOVERY_UPID
  UU_PROXMOX_TASK_OPERATION_ID="$operation"
  FIXTURE_PVE_GUEST_STATE="$original" \
    PROXMOX_TASK_GUARD_PREPARE "$kind" "$target" "$verb"
}

read_guard_field() {
  python3 - "$1" "$2" <<'PY'
import json, sys
with open(sys.argv[1], encoding='utf-8') as source:
    print(json.load(source).get(sys.argv[2], ''))
PY
}

write_fixture_status_record() {
  local status_path="${3:-$UU_STATUS_MODEL_FILE}"
  python3 - "$status_path" "$1" "$2" <<'PY'
import json, sys
path, target, operation = sys.argv[1:]
with open(path, "w", encoding="utf-8") as output:
    json.dump({"schema_version": 1, "targets": [{
        "id": target, "type": "lxc", "node": "node1",
        "package_mutation_in_progress": True,
        "package_mutation_operation_id": operation,
        "package_data_invalidated": True,
        "package_data_invalidated_at": "2026-12-12T12:00:00Z",
        "package_mutation_generation": 1,
    }]}, output)
    output.write("\n")
PY
}

# The task guard for a stopped guest's initial start must inherit that exact
# guest reservation, not the last task operation left in the worker shell.
FIXTURE_MUTATION_TARGET=900
mutation_operation=uu-op-20261212T120010000000000-900-51
PACKAGE_MUTATION_OPERATIONS["$FIXTURE_MUTATION_TARGET|lxc|node1"]="$mutation_operation"
[[ "${PACKAGE_MUTATION_OPERATIONS["$FIXTURE_MUTATION_TARGET|lxc|node1"]}" == "$mutation_operation" ]]
write_fixture_status_record "$FIXTURE_MUTATION_TARGET" "$mutation_operation"
export UU_PROXMOX_TASK_OPERATION_ID=uu-op-20261212T120009000000000-899-50
FIXTURE_MODE=ok RUN_PROXMOX_COMMAND pct start "$FIXTURE_MUTATION_TARGET" >"$WORK_DIR/mutation-start" 2>&1
mutation_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-$FIXTURE_MUTATION_TARGET.json"
[[ "$(read_guard_field "$mutation_guard" operation_id)" == "$mutation_operation" ]]
[[ "$(read_guard_field "$mutation_guard" state)" == task-completed ]]
PROXMOX_TASK_GUARD_RECONCILE lxc "$FIXTURE_MUTATION_TARGET" \
  "$mutation_operation" node1 fixture-marker
[[ "$(read_guard_field "$mutation_guard" verification_state)" == guest-ready ]]
unset 'PACKAGE_MUTATION_OPERATIONS[900|lxc|node1]'

# An explicit empty operation means no active package operation. A stale task
# operation from a prior target must not turn it into a mismatched reservation.
FIXTURE_RECOVERY_TARGET=901
FIXTURE_RECOVERY_UPID='UPID:node1:000000c8:000000c9:000000ca:vzstart:901:root@pam:'
recovery_operation=uu-op-20261212T120011000000000-901-52
prepare_recovery_guard "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" lxc start
PROXMOX_TASK_GUARD_WRITE lxc "$FIXTURE_RECOVERY_TARGET" start task-running \
  "$FIXTURE_RECOVERY_UPID" ""
PROXMOX_TASK_GUARD_WRITE lxc "$FIXTURE_RECOVERY_TARGET" start task-completed \
  "$FIXTURE_RECOVERY_UPID" OK
export UU_PROXMOX_TASK_OPERATION_ID=uu-op-20261212T120012000000000-902-53
FIXTURE_RECOVERY_STATUS=success PROXMOX_TASK_GUARD_RECONCILE \
  lxc "$FIXTURE_RECOVERY_TARGET" "" node1 fixture-marker
recovery_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-$FIXTURE_RECOVERY_TARGET.json"
[[ "$(read_guard_field "$recovery_guard" operation_id)" == "$recovery_operation" ]]
[[ "$(read_guard_field "$recovery_guard" verification_state)" == guest-ready ]]
[[ "$PROXMOX_TASK_LAST_VERB" == start ]]
unset FIXTURE_RECOVERY_STATUS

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

# A lifecycle probe may fail after the Proxmox task is already terminal,
# leaving a durable task-completed guard with verification_state=pending. The
# next ordinary status reconciliation must prove the same terminal UPID,
# absence of competing tasks, and current guest state before marking it ready.
FIXTURE_RECOVERY_TARGET=706
FIXTURE_RECOVERY_UPID='UPID:node1:00000049:0000004a:0000004b:vzsnapshot:706:root@pam:'
recovery_operation=uu-op-20261211T120000900000000-706-45
prepare_recovery_guard "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" lxc snapshot running
PROXMOX_TASK_GUARD_WRITE lxc "$FIXTURE_RECOVERY_TARGET" snapshot task-running \
  "$FIXTURE_RECOVERY_UPID" ""
PROXMOX_TASK_GUARD_WRITE lxc "$FIXTURE_RECOVERY_TARGET" snapshot task-completed \
  "$FIXTURE_RECOVERY_UPID" OK
recovery_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-$FIXTURE_RECOVERY_TARGET.json"
[[ "$(read_guard_field "$recovery_guard" state)" == task-completed ]]
[[ "$(read_guard_field "$recovery_guard" verification_state)" == pending ]]
FIXTURE_LIST_MODE=empty FIXTURE_RECOVERY_STATUS=success FIXTURE_PVE_GUEST_STATE=running \
  PROXMOX_TASK_GUARD_RECONCILE lxc "$FIXTURE_RECOVERY_TARGET" "" node1 fixture-ready-marker
[[ "$(read_guard_field "$recovery_guard" verification_state)" == guest-ready ]]
[[ "$(read_guard_field "$recovery_guard" guest_boot_marker)" == fixture-ready-marker ]]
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
  [[ "$PROXMOX_TASK_LAST_VERB" == vzdump ]]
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

# pct push starts a push_file worker but does not print its UPID. Recover only
# a unique matching task created after this operation's persisted start time,
# then require the individual UPID endpoint to prove terminal success.
FIXTURE_RECOVERY_TARGET=718
FIXTURE_RECOVERY_UPID='UPID:node1:000000a1:000000a2:000000a3:push_file:718:root@pam:'
export FIXTURE_RECOVERY_TARGET FIXTURE_RECOVERY_UPID
recovery_operation=uu-op-20261211T120006000000000-718-45
export UU_PROXMOX_TASK_OPERATION_ID="$recovery_operation"
before_commands=$(wc -l < "$FIXTURE_COMMANDS")
FIXTURE_LIST_MODE=recovery-push FIXTURE_RECOVERY_STATUS=success \
  FIXTURE_NO_UPID=true FIXTURE_COMMAND_RC=0 FIXTURE_OUTPUT='push accepted' \
  RUN_PROXMOX_COMMAND pct push 718 -- /tmp/update-extras.sh /root/update-extras.sh >"$WORK_DIR/push"
[[ "$PROXMOX_TASK_LAST_STATE" == completed ]]
[[ "$PROXMOX_TASK_LAST_UPID" == "$FIXTURE_RECOVERY_UPID" ]]
[[ "$(wc -l < "$FIXTURE_COMMANDS")" -eq $((before_commands + 1)) ]]
recovery_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-718.json"
[[ "$(read_guard_field "$recovery_guard" state)" == task-completed ]]
[[ "$(read_guard_field "$recovery_guard" upid)" == "$FIXTURE_RECOVERY_UPID" ]]
grep -Fq '/nodes/node1/tasks --vmid 718 --source all ' "$FIXTURE_QUERIES"
grep -Fq "/tasks/$FIXTURE_RECOVERY_UPID/status" "$FIXTURE_QUERIES"

# vzdump consumes its task identifier inside the CLI callback. Its successful
# process exit is not substituted for task provenance; the wrapper recovers
# the unique vzdump row and checks its status endpoint as well.
FIXTURE_RECOVERY_TARGET=719
FIXTURE_RECOVERY_UPID='UPID:node1:000000a4:000000a5:000000a6:vzdump:719:root@pam:'
export FIXTURE_RECOVERY_TARGET FIXTURE_RECOVERY_UPID
recovery_operation=uu-op-20261211T120006100000000-719-45
export UU_PROXMOX_TASK_OPERATION_ID="$recovery_operation"
FIXTURE_LIST_MODE=recovery-vzdump FIXTURE_RECOVERY_STATUS=success \
  FIXTURE_NO_UPID=true FIXTURE_COMMAND_RC=0 FIXTURE_OUTPUT='backup complete' \
  RUN_PROXMOX_COMMAND vzdump 719 --mode snapshot >"$WORK_DIR/vzdump-recovered"
[[ "$PROXMOX_TASK_LAST_STATE" == completed ]]
[[ "$PROXMOX_TASK_LAST_UPID" == "$FIXTURE_RECOVERY_UPID" ]]
recovery_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-719.json"
[[ "$(read_guard_field "$recovery_guard" target_type)" == lxc ]]
[[ "$(read_guard_field "$recovery_guard" state)" == task-completed ]]

# A lost push UPID with no unique task remains durably unresolved. A later
# normal reconciliation can safely recover and finalize that same guard.
FIXTURE_RECOVERY_TARGET=720
FIXTURE_RECOVERY_UPID='UPID:node1:000000a7:000000a8:000000a9:push_file:720:root@pam:'
export FIXTURE_RECOVERY_TARGET FIXTURE_RECOVERY_UPID
recovery_operation=uu-op-20261211T120006200000000-720-45
export UU_PROXMOX_TASK_OPERATION_ID="$recovery_operation"
if FIXTURE_LIST_MODE=empty FIXTURE_RECOVERY_STATUS=success \
  FIXTURE_NO_UPID=true FIXTURE_COMMAND_RC=0 FIXTURE_OUTPUT='push accepted' \
  RUN_PROXMOX_COMMAND pct push 720 -- /tmp/update-extras.sh /root/update-extras.sh >"$WORK_DIR/push-unknown" 2>&1; then
  echo 'pct push without an identifiable UPID was accepted' >&2; exit 1
fi
recovery_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-720.json"
[[ "$(read_guard_field "$recovery_guard" state)" == submission-unknown ]]
if FIXTURE_LIST_MODE=recovery-push-ambiguous FIXTURE_RECOVERY_STATUS=success \
  PROXMOX_TASK_GUARD_RECONCILE lxc 720 "$recovery_operation" node1 fixture-marker; then
  echo 'ambiguous push task candidates were reconciled' >&2; exit 1
fi
[[ "$(read_guard_field "$recovery_guard" state)" == submission-unknown ]]
FIXTURE_LIST_MODE=recovery-push FIXTURE_RECOVERY_STATUS=success \
  PROXMOX_TASK_GUARD_RECONCILE lxc 720 "$recovery_operation" node1 fixture-marker
[[ "$(read_guard_field "$recovery_guard" state)" == task-completed ]]
[[ "$(read_guard_field "$recovery_guard" upid)" == "$FIXTURE_RECOVERY_UPID" ]]
[[ "$(read_guard_field "$recovery_guard" verification_state)" == guest-ready ]]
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
if [[ "$rc" -ne 1 || "$PROXMOX_TASK_LAST_STATE" != failed ]]; then
  cat "$WORK_DIR/failed" >&2
  printf 'unexpected failed-task result rc=%s state=%s\n' "$rc" "$PROXMOX_TASK_LAST_STATE" >&2
  exit 1
fi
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

# PVE may write lifecycle task output outside the worker's captured stream.
# Recover a missing pct-start UPID only from one matching task row and still
# validate terminal status through the individual UPID endpoint.
FIXTURE_RECOVERY_TARGET=406
FIXTURE_RECOVERY_UPID='UPID:node1:000000b4:000000b5:000000b6:vzstart:406:root@pam:'
recovery_operation=uu-op-20261211T120005500000000-406-45
export FIXTURE_RECOVERY_TARGET FIXTURE_RECOVERY_UPID UU_PROXMOX_TASK_OPERATION_ID="$recovery_operation"
GUEST_LIFECYCLE_KIND=lxc GUEST_LIFECYCLE_TARGET=406 GUEST_LIFECYCLE_ORIGINAL_STATE=stopped
export GUEST_LIFECYCLE_KIND GUEST_LIFECYCLE_TARGET GUEST_LIFECYCLE_ORIGINAL_STATE
FIXTURE_LIST_MODE=recovery-start FIXTURE_RECOVERY_STATUS=success FIXTURE_NO_UPID=true \
  FIXTURE_COMMAND_RC=0 FIXTURE_OUTPUT='starting CT 406' \
  RUN_PROXMOX_COMMAND pct start 406 >"$WORK_DIR/start-recovered" 2>&1
[[ "$PROXMOX_TASK_LAST_STATE" == completed ]]
[[ "$PROXMOX_TASK_LAST_UPID" == "$FIXTURE_RECOVERY_UPID" ]]
[[ "$(read_guard_field "$UU_PROXMOX_TASK_GUARD_DIR/target-406.json" original_guest_state)" == stopped ]]
grep -Fq "/tasks/$FIXTURE_RECOVERY_UPID/status" "$FIXTURE_QUERIES"
unset GUEST_LIFECYCLE_KIND GUEST_LIFECYCLE_TARGET GUEST_LIFECYCLE_ORIGINAL_STATE
unset FIXTURE_NO_UPID FIXTURE_COMMAND_RC FIXTURE_OUTPUT

# A worker-abandoned start guard stays blocked until later unique task
# recovery proves terminal completion; it is never cleared as stale by age.
FIXTURE_RECOVERY_TARGET=407
FIXTURE_RECOVERY_UPID='UPID:node1:000000b7:000000b8:000000b9:vzstart:407:root@pam:'
recovery_operation=uu-op-20261211T120005600000000-407-45
export FIXTURE_RECOVERY_TARGET FIXTURE_RECOVERY_UPID UU_PROXMOX_TASK_OPERATION_ID="$recovery_operation"
if FIXTURE_LIST_MODE=empty FIXTURE_RECOVERY_STATUS=success FIXTURE_NO_UPID=true \
  FIXTURE_COMMAND_RC=0 FIXTURE_OUTPUT='start submitted' \
  RUN_PROXMOX_COMMAND pct start 407 >"$WORK_DIR/start-unknown" 2>&1; then
  echo 'pct start with no captured UPID or task-list candidate was accepted' >&2; exit 1
fi
recovery_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-407.json"
[[ "$(read_guard_field "$recovery_guard" state)" == submission-unknown ]]
if FIXTURE_LIST_MODE=recovery-start-ambiguous FIXTURE_RECOVERY_STATUS=success \
  PROXMOX_TASK_GUARD_RECONCILE lxc 407 "$recovery_operation" node1 fixture-marker; then
  echo 'ambiguous lifecycle task candidates were reconciled' >&2; exit 1
fi
[[ "$(read_guard_field "$recovery_guard" state)" == submission-unknown ]]
FIXTURE_LIST_MODE=recovery-start FIXTURE_RECOVERY_STATUS=success \
  PROXMOX_TASK_GUARD_RECONCILE lxc 407 "$recovery_operation" node1 fixture-marker
[[ "$(read_guard_field "$recovery_guard" state)" == task-completed ]]
[[ "$(read_guard_field "$recovery_guard" verification_state)" == guest-ready ]]
unset FIXTURE_RECOVERY_STATUS FIXTURE_RECOVERY_TARGET FIXTURE_RECOVERY_UPID FIXTURE_LIST_MODE

# A new, explicitly reserved package operation may safely reconcile an older
# task guard only when the persisted target record proves that the active
# reservation belongs to that caller. Reconciliation must preserve both IDs.
FIXTURE_RECOVERY_TARGET=408
FIXTURE_RECOVERY_UPID='UPID:node1:000000c1:000000c2:000000c3:vzstart:408:root@pam:'
recovery_operation=uu-op-20261212T120001000000000-408-45
new_package_operation=uu-op-20261212T120002000000000-408-46
prepare_recovery_guard "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" lxc start
write_fixture_status_record "$FIXTURE_RECOVERY_TARGET" "$new_package_operation"
FIXTURE_LIST_MODE=recovery-start FIXTURE_RECOVERY_STATUS=success \
  PROXMOX_TASK_GUARD_RECONCILE lxc "$FIXTURE_RECOVERY_TARGET" "$new_package_operation" node1 fixture-marker
recovery_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-$FIXTURE_RECOVERY_TARGET.json"
[[ "$(read_guard_field "$recovery_guard" operation_id)" == "$recovery_operation" ]]
[[ "$(read_guard_field "$recovery_guard" state)" == task-completed ]]
[[ "$(read_guard_field "$recovery_guard" verification_state)" == guest-ready ]]
python3 - "$UU_STATUS_MODEL_FILE" "$new_package_operation" <<'PY'
import json, sys
record=json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert record["package_mutation_in_progress"] is True
assert record["package_mutation_operation_id"] == sys.argv[2]
PY

# A remote worker has no shared controller status.json. The dispatch context
# transferred by remote_update_job is sufficient only for the exact active
# reservation, while the stale task's own operation remains independently
# bound to its persisted guard and verified Proxmox task.
FIXTURE_RECOVERY_TARGET=410
FIXTURE_RECOVERY_UPID='UPID:node1:000000c7:000000c8:000000c9:vzstart:410:root@pam:'
recovery_operation=uu-op-20261212T120005000000000-410-45
new_package_operation=uu-op-20261212T120006000000000-410-46
prepare_recovery_guard "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" lxc start
printf '{"schema_version":1,"targets":[]}\n' > "$UU_STATUS_MODEL_FILE"
remote_context_dir="$WORK_DIR/remote-work"
mkdir -p "$remote_context_dir"
write_fixture_status_record "$FIXTURE_RECOVERY_TARGET" "$new_package_operation" \
  "$remote_context_dir/controller-status-context.json"
export UU_REMOTE_WORK_DIR="$remote_context_dir"
FIXTURE_LIST_MODE=recovery-start FIXTURE_RECOVERY_STATUS=success \
  PROXMOX_TASK_GUARD_RECONCILE lxc "$FIXTURE_RECOVERY_TARGET" \
  "$new_package_operation" node1 fixture-marker
recovery_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-$FIXTURE_RECOVERY_TARGET.json"
[[ "$(read_guard_field "$recovery_guard" state)" == task-completed ]]
[[ "$(read_guard_field "$recovery_guard" verification_state)" == guest-ready ]]

# A remote context cannot authorize an old task when identity, operation,
# invalidation provenance or generation is absent/mismatched.
for context_case in wrong-node wrong-operation not-invalidated bad-generation; do
  FIXTURE_RECOVERY_TARGET=$((FIXTURE_RECOVERY_TARGET + 1))
  FIXTURE_RECOVERY_UPID="UPID:node1:000000d${FIXTURE_RECOVERY_TARGET}:000000d2:000000d3:vzstart:${FIXTURE_RECOVERY_TARGET}:root@pam:"
  recovery_operation="uu-op-20261212T120007000000000-${FIXTURE_RECOVERY_TARGET}-45"
  new_package_operation="uu-op-20261212T120008000000000-${FIXTURE_RECOVERY_TARGET}-46"
  prepare_recovery_guard "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" lxc start
  context_node=node1 context_operation="$new_package_operation"
  context_invalidated=true context_generation=1
  case "$context_case" in
    wrong-node) context_node=other-node ;;
    wrong-operation) context_operation=uu-op-20261212T120009000000000-410-99 ;;
    not-invalidated) context_invalidated=false ;;
    bad-generation) context_generation=0 ;;
  esac
  python3 - "$remote_context_dir/controller-status-context.json" \
    "$FIXTURE_RECOVERY_TARGET" "$context_node" "$context_operation" \
    "$context_invalidated" "$context_generation" <<'PY'
import json, sys
path, target, node, operation, invalidated, generation = sys.argv[1:]
with open(path, "w", encoding="utf-8") as output:
    json.dump({"schema_version": 1, "targets": [{
        "id": target, "type": "lxc", "node": node,
        "package_mutation_in_progress": True,
        "package_mutation_operation_id": operation,
        "package_data_invalidated": invalidated == "true",
        "package_data_invalidated_at": "2026-12-12T12:00:00Z",
        "package_mutation_generation": int(generation),
    }]}, output)
    output.write("\n")
PY
  if FIXTURE_LIST_MODE=recovery-start FIXTURE_RECOVERY_STATUS=success \
    PROXMOX_TASK_GUARD_RECONCILE lxc "$FIXTURE_RECOVERY_TARGET" \
    "$new_package_operation" node1 fixture-marker; then
    echo "invalid remote reservation context was accepted: $context_case" >&2; exit 1
  fi
  recovery_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-$FIXTURE_RECOVERY_TARGET.json"
  [[ "$(read_guard_field "$recovery_guard" state)" == submitting ]]
done
unset UU_REMOTE_WORK_DIR FIXTURE_RECOVERY_STATUS FIXTURE_RECOVERY_TARGET FIXTURE_RECOVERY_UPID FIXTURE_LIST_MODE

# A check can finish recovery for a previously started guest and then honor
# the lifecycle state captured by the original task. A stopped verification
# requires the real PVE status to be stopped, and only a subsequent start may
# consume that reconciled terminal guard.
for recovery_kind in lxc vm; do
  if [[ "$recovery_kind" == lxc ]]; then FIXTURE_RECOVERY_TARGET=922; else FIXTURE_RECOVERY_TARGET=923; fi
  FIXTURE_RECOVERY_UPID="UPID:node1:000000d1:000000d2:000000d3:vzstart:$FIXTURE_RECOVERY_TARGET:root@pam:"
  recovery_operation="uu-op-20261212T120006000000000-$FIXTURE_RECOVERY_TARGET-45"
  prepare_recovery_guard "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" "$recovery_kind" start stopped
  PROXMOX_TASK_GUARD_WRITE "$recovery_kind" "$FIXTURE_RECOVERY_TARGET" start task-running \
    "$FIXTURE_RECOVERY_UPID" ""
  PROXMOX_TASK_GUARD_WRITE "$recovery_kind" "$FIXTURE_RECOVERY_TARGET" start task-completed \
    "$FIXTURE_RECOVERY_UPID" OK
  FIXTURE_RECOVERY_STATUS=success FIXTURE_PVE_GUEST_STATE=running \
    PROXMOX_TASK_GUARD_RECONCILE "$recovery_kind" "$FIXTURE_RECOVERY_TARGET" "" node1 fixture-ready-marker
  recovery_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-$FIXTURE_RECOVERY_TARGET.json"
  [[ "$PROXMOX_TASK_LAST_ORIGINAL_STATE" == stopped ]]
  [[ "$(read_guard_field "$recovery_guard" verification_state)" == guest-ready ]]
  FIXTURE_PVE_GUEST_STATE=stopped PROXMOX_TASK_GUARD_RECONCILE \
    "$recovery_kind" "$FIXTURE_RECOVERY_TARGET" "" node1 stopped
  [[ "$(read_guard_field "$recovery_guard" verification_state)" == guest-stopped ]]
  [[ "$(read_guard_field "$recovery_guard" guest_boot_marker)" == stopped ]]
  [[ "$PROXMOX_TASK_LAST_ORIGINAL_STATE" == stopped ]]
  unset UU_PROXMOX_TASK_OPERATION_ID
  if ! PROXMOX_TASK_GUARD_PREPARE "$recovery_kind" "$FIXTURE_RECOVERY_TARGET" start; then
    echo "a new start was blocked after verified stopped recovery for $recovery_kind" >&2
    exit 1
  fi
  [[ "$(read_guard_field "$recovery_guard" state)" == submitting ]]
  [[ "$(read_guard_field "$recovery_guard" verb)" == start ]]
done

# A stopped marker cannot reconcile a task while PVE still reports running.
FIXTURE_RECOVERY_TARGET=924
FIXTURE_RECOVERY_UPID="UPID:node1:000000e1:000000e2:000000e3:vzdump:$FIXTURE_RECOVERY_TARGET:root@pam:"
recovery_operation=uu-op-20261212T120007000000000-924-45
prepare_recovery_guard "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" lxc vzdump stopped
PROXMOX_TASK_GUARD_WRITE lxc "$FIXTURE_RECOVERY_TARGET" vzdump task-running "$FIXTURE_RECOVERY_UPID" ""
PROXMOX_TASK_GUARD_WRITE lxc "$FIXTURE_RECOVERY_TARGET" vzdump task-completed "$FIXTURE_RECOVERY_UPID" OK
if FIXTURE_RECOVERY_STATUS=success FIXTURE_PVE_GUEST_STATE=running \
  PROXMOX_TASK_GUARD_RECONCILE lxc "$FIXTURE_RECOVERY_TARGET" "" node1 stopped; then
  echo 'stopped verification accepted a running guest' >&2; exit 1
fi
[[ "$PROXMOX_TASK_LAST_DIAGNOSTIC" == guest_stopped_state_unverified ]]
[[ "$(read_guard_field "$UU_PROXMOX_TASK_GUARD_DIR/target-$FIXTURE_RECOVERY_TARGET.json" verification_state)" == pending ]]
unset FIXTURE_PVE_GUEST_STATE FIXTURE_RECOVERY_STATUS FIXTURE_RECOVERY_TARGET FIXTURE_RECOVERY_UPID FIXTURE_LIST_MODE

# An unrelated active reservation is not sufficient provenance to reconcile
# a prior task, even when the candidate UPID itself is otherwise unique.
FIXTURE_RECOVERY_TARGET=409
FIXTURE_RECOVERY_UPID='UPID:node1:000000c4:000000c5:000000c6:vzstart:409:root@pam:'
recovery_operation=uu-op-20261212T120003000000000-409-45
new_package_operation=uu-op-20261212T120004000000000-409-46
prepare_recovery_guard "$FIXTURE_RECOVERY_TARGET" "$recovery_operation" lxc start
write_fixture_status_record "$FIXTURE_RECOVERY_TARGET" uu-op-20261212T120005000000000-409-47
if FIXTURE_LIST_MODE=recovery-start FIXTURE_RECOVERY_STATUS=success \
  PROXMOX_TASK_GUARD_RECONCILE lxc "$FIXTURE_RECOVERY_TARGET" "$new_package_operation" node1 fixture-marker; then
  echo 'task guard reconciliation accepted an unrelated active reservation' >&2; exit 1
fi
recovery_guard="$UU_PROXMOX_TASK_GUARD_DIR/target-$FIXTURE_RECOVERY_TARGET.json"
[[ "$(read_guard_field "$recovery_guard" state)" == submitting ]]
unset FIXTURE_RECOVERY_STATUS FIXTURE_RECOVERY_TARGET FIXTURE_RECOVERY_UPID FIXTURE_LIST_MODE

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
