#!/usr/bin/env bash
# Exercise terminal remote references whose workspace is gone, including
# transport failures and newer controller mutation provenance.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
WORKSPACES=()
cleanup() {
  rm -rf -- "$WORK_DIR"
  [[ ${#WORKSPACES[@]} -eq 0 ]] || rm -rf -- "${WORKSPACES[@]}"
}
trap cleanup EXIT
mkdir -p "$WORK_DIR/bin"

cat > "$WORK_DIR/corosync.conf" <<'EOF'
nodelist {
  node {
    name: test-node2
    nodeid: 2
    ring0_addr: 127.0.0.1
  }
}
EOF

cat > "$WORK_DIR/bin/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
command_text="${!#}"
printf '%s\n' "$command_text" >> "$REMOTE_COMMAND_LOG"
[[ "${SSH_DOWN:-false}" != true ]] || exit 255
if [[ "$command_text" == *'os.lstat'* ]]; then
  case "${PROBE_MODE:-normal}" in
    error) exit 255 ;;
    unknown) printf '%s\n' unknown; exit 0 ;;
  esac
fi
output=$(bash -c "$command_text") || rc=$?
rc=${rc:-0}
printf 'rc=%s output=%q\n' "$rc" "$output" >> "$REMOTE_RESPONSE_LOG"
printf '%s\n' "$output"
exit "$rc"
EOF
cat > "$WORK_DIR/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == show ]] || exit 2
printf '%s\n' 'ActiveState=active' 'LoadState=loaded' 'SubState=running' \
  'MainPID=1234' 'Result=success' 'ExecMainCode=unknown' 'ExecMainStatus=0'
EOF
cat > "$WORK_DIR/bin/logger" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$LOGGER_LOG"
EOF
cat > "$WORK_DIR/bin/journalctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ -f "${JOURNAL_FIXTURE_FILE:-}" ]] || exit 1
cat -- "$JOURNAL_FIXTURE_FILE"
EOF
cat > "$WORK_DIR/bin/pvesh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${2:-}" in
  /nodes/test-node2/lxc/*/config|/nodes/test-node2/qemu/*/config) printf '{}\n' ;;
  /nodes/test-node2/tasks) printf '[]\n' ;;
  *) exit 2 ;;
esac
EOF
chmod 755 "$WORK_DIR/bin/ssh" "$WORK_DIR/bin/systemctl" "$WORK_DIR/bin/logger" \
  "$WORK_DIR/bin/journalctl" "$WORK_DIR/bin/pvesh"

cat > "$WORK_DIR/status-model.sh" <<'EOF'
#!/usr/bin/env bash
STATUS_MODEL_VALIDATE_TARGET_FILE() {
  python3 - "$1" "$2" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as source:
    payload = json.load(source)
targets = payload.get("targets", [])
raise SystemExit(0 if sum(str(item.get("id")) == sys.argv[2] for item in targets) == 1 else 1)
PY
}
EOF
chmod 755 "$WORK_DIR/status-model.sh"

cat > "$WORK_DIR/check-cli" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  status-import)
    printf 'import %s\n' "$2" >> "$CHECK_LOG"
    python3 - "$UU_STATUS_MODEL_FILE" "$2" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as source:
    current = json.load(source)["targets"][0]
with open(sys.argv[2], encoding="utf-8") as source:
    incoming = json.load(source)["targets"][0]
if (current.get("package_data_invalidated") is True or
        current.get("package_mutation_in_progress") is True or
        current.get("package_mutation_operation_id") != incoming.get("package_mutation_operation_id")):
    raise SystemExit(46)
PY
    cp -- "$2" "$UU_STATUS_MODEL_FILE"
    ;;
  check|check-node)
    printf 'fresh-check %s\n' "$*" >> "$CHECK_LOG"
    exit "${FRESH_CHECK_RC:-0}"
    ;;
  *) exit 2 ;;
esac
EOF
chmod 755 "$WORK_DIR/check-cli"

export PATH="$WORK_DIR/bin:$PATH"
export UU_LOCAL_FILES="$WORK_DIR"
export UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh"
export UU_COROSYNC_CONFIG_FILE="$WORK_DIR/corosync.conf"
export UU_CLUSTER_RESOURCES_JSON='[{"type":"lxc","vmid":113,"node":"test-node2"},{"type":"qemu","vmid":114,"node":"test-node2"},{"type":"lxc","vmid":115,"node":"test-node2"},{"type":"qemu","vmid":116,"node":"test-node2"}]'
export UU_INTERNAL_SSH_CONFIG_FILE="$WORK_DIR/internal-ssh.conf"
export REMOTE_COMMAND_LOG="$WORK_DIR/remote-commands.log"
export REMOTE_RESPONSE_LOG="$WORK_DIR/remote-responses.log"
export JOURNAL_FIXTURE_FILE="$WORK_DIR/journal.jsonl"
export CHECK_LOG="$WORK_DIR/check.log"
export LOGGER_LOG="$WORK_DIR/logger.log"
: > "$REMOTE_COMMAND_LOG"
: > "$REMOTE_RESPONSE_LOG"
: > "$JOURNAL_FIXTURE_FILE"
: > "$CHECK_LOG"
: > "$LOGGER_LOG"

CASE_COUNT=0
setup_case() {
  local name="$1"
  CASE_COUNT=$((CASE_COUNT + 1))
  CASE_DIR="$WORK_DIR/$CASE_COUNT-$name"
  JOBS="$CASE_DIR/jobs"
  REFS="$JOBS/remote"
  REMOTE_JOBS="$CASE_DIR/remote-jobs"
  STATUS_FILE="$CASE_DIR/status.json"
  mkdir -p "$REFS" "$REMOTE_JOBS"
  : > "$REMOTE_COMMAND_LOG"
: > "$REMOTE_RESPONSE_LOG"
: > "$JOURNAL_FIXTURE_FILE"
  : > "$CHECK_LOG"
: > "$LOGGER_LOG"
}

write_controller_status() {
  local operation_id="$1" invalidated="$2" active="$3" checked_at="$4" count="$5"
  python3 - "$STATUS_FILE" "$operation_id" "$invalidated" "$active" "$checked_at" "$count" <<'PY'
import json
import sys
path, operation_id, invalidated, active, checked_at, count = sys.argv[1:]
record = {
    "id": "113", "type": "lxc", "node": "test-node2", "name": "fixture",
    "reachable": True, "check_status": "ok", "updates": {"available": int(count)},
    "package_checked_at": checked_at,
    "package_data_invalidated": invalidated == "true",
    "package_mutation_in_progress": active == "true",
    "package_mutation_generation": 9,
    "package_mutation_operation_id": operation_id,
    "last_update": {"status": "completed", "timestamp": checked_at, "exit_code": 0},
}
with open(path, "w", encoding="utf-8") as output:
    json.dump({"schema_version": 1, "targets": [record]}, output, sort_keys=True)
    output.write("\n")
PY
}

write_selected_controller_status() {
  local host_operation="$1" guest113_operation="$2" guest113_invalidated="$3" guest113_active="$4"
  local guest114_operation="$5" guest114_invalidated="$6" guest114_active="$7"
  local guest116_operation="$8" guest116_invalidated="$9" guest116_active="${10}"
  python3 - "$STATUS_FILE" "$host_operation" "$guest113_operation" \
    "$guest113_invalidated" "$guest113_active" "$guest114_operation" \
    "$guest114_invalidated" "$guest114_active" "$guest116_operation" \
    "$guest116_invalidated" "$guest116_active" <<'PY'
import json
import sys

path, host_operation, op113, invalid113, active113, op114, invalid114, active114, op116, invalid116, active116 = sys.argv[1:]
def as_bool(value):
    return value == "true"

def record(target_id, kind, operation, invalidated, active, available):
    return {
        "id": target_id, "type": kind, "node": "test-node2", "name": f"fixture-{target_id}",
        "reachable": True, "check_status": "ok", "updates": {"available": available},
        "package_checked_at": "2026-12-17T11:00:00Z",
        "package_data_invalidated": as_bool(invalidated),
        "package_mutation_in_progress": as_bool(active),
        "package_mutation_generation": 10,
        "package_mutation_operation_id": operation,
        "last_update": {"status": "completed", "timestamp": "2026-12-17T11:00:00Z", "exit_code": 0},
    }

targets = [
    record("host:test-node2", "host", host_operation, "false", "false", 7),
    record("113", "lxc", op113, invalid113, active113, 1),
    record("114", "vm", op114, invalid114, active114, 0),
    record("115", "lxc", "uu-op-20261217T130000000000000-500-1", "false", "false", 99),
    record("116", "vm", op116, invalid116, active116, 3),
]
with open(path, "w", encoding="utf-8") as output:
    json.dump({"schema_version": 1, "targets": targets}, output, sort_keys=True)
    output.write("\n")
PY
}

make_ref() {
  local name="$1" refresh="$2" workspace_mode="$3" ref_operation="${4:-}" worker_state="${5:-completed}"
  local unit workspace=""
  unit="ultimate-updater-update-113-$name-$CASE_COUNT"
  workspace="/tmp/ultimate-updater-update-node-$$-$CASE_COUNT-$RANDOM"
  if [[ "$workspace_mode" != missing ]]; then
    mkdir -p "$workspace"
    WORKSPACES+=("$workspace")
    if [[ "$workspace_mode" == valid ]]; then
      printf '%s\n' '{"schema_version":1,"targets":[{"id":"113","type":"lxc","node":"test-node2","name":"fixture","reachable":true,"check_status":"ok","updates":{"available":0},"package_checked_at":"2026-12-17T10:00:00Z","package_data_invalidated":false,"package_mutation_in_progress":false,"package_mutation_generation":9,"package_mutation_operation_id":"uu-op-20261217T100000000000000-100-1","last_update":{"status":"completed","timestamp":"2026-12-17T10:00:00Z","exit_code":0}}]}' \
        > "$workspace/status.json"
    elif [[ "$workspace_mode" == malformed ]]; then
      printf '{not-json\n' > "$workspace/status.json"
    fi
  fi
  {
    printf 'schema_version=1\nunit=%s\ntarget=113\nowner_node=test-node2\nowner_host=127.0.0.1\nport=22\n' "$unit"
    printf 'registered_at=%s\nstatus_refresh=%s\nworkspace=%s\nstatus_scope=single\n' \
      "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$refresh" "$workspace"
    [[ -z "$ref_operation" ]] || printf 'operation_id=%s\n' "$ref_operation"
  } > "$REFS/$unit.ref"
  {
    printf 'schema_version=1\nunit=%s\ntarget=113\nstate=%s\nstarted_at=2026-12-17T10:00:00Z\nfinished_at=2026-12-17T10:01:00Z\nexit_code=0\ntype=update\nsource=remote\nowner_node=test-node2\ninteractive=false\n' \
      "$unit" "$worker_state"
    [[ -z "$ref_operation" ]] || printf 'operation_id=%s\n' "$ref_operation"
  } > "$REMOTE_JOBS/$unit.state"
  if [[ "$workspace_mode" == missing ]]; then
    python3 - "$JOURNAL_FIXTURE_FILE" "$unit" "$(printf '%032x' "$CASE_COUNT")" <<'PY'
import datetime
import json
import sys
path, unit, invocation = sys.argv[1:]
now = datetime.datetime.now(datetime.timezone.utc)
start = int((now - datetime.timedelta(seconds=3)).timestamp() * 1_000_000)
finish = int((now - datetime.timedelta(seconds=2)).timestamp() * 1_000_000)
rows = [
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "7d4958e842da4a758f6c1cdc7b36dcc5", "JOB_TYPE": "start",
     "_PID": "1", "_COMM": "systemd",
     "_SOURCE_REALTIME_TIMESTAMP": str(start)},
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "7ad2d189f7e94e70a38c781354912448", "UNIT_RESULT": "success",
     "_PID": "1", "_COMM": "systemd",
     "_SOURCE_REALTIME_TIMESTAMP": str(finish)},
]
with open(path, "w", encoding="utf-8") as output:
    for row in rows:
        output.write(json.dumps(row) + "\n")
PY
  fi
  printf '%s\t113\t%s\t2026-12-17T10:00:00Z\t2026-12-17T10:01:00Z\t0\tupdate\t\tremote\tfalse\n' \
    "$unit" "$worker_state" > "$REFS/$unit.cache"
  REF_UNIT="$unit"
  REF_WORKSPACE="$workspace"
}

make_selected_ref() {
  local name="$1" workspace_mode="$2" ref_operation="$3" selected_targets="$4"
  make_ref "$name" pending "$workspace_mode" "$ref_operation"
  sed -i \
    -e 's/^target=113$/target=node-test-node2/' \
    -e 's/^status_scope=single$/status_scope=selected-guests/' \
    -e "/^status_scope=/a selected_targets=$selected_targets" \
    "$REFS/$REF_UNIT.ref"
  sed -i 's/^target=113$/target=node-test-node2/' "$REMOTE_JOBS/$REF_UNIT.state"
  sed -i 's/^113\t/node-test-node2\t/' "$REFS/$REF_UNIT.cache"
}

runner() {
  UU_JOB_STATE_DIR="$JOBS" UU_REMOTE_JOB_STATE_DIR="$REMOTE_JOBS" \
    UU_LOCAL_FILES="$WORK_DIR" UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" \
    UU_COROSYNC_CONFIG_FILE="$WORK_DIR/corosync.conf" UU_CHECK_CLI="$WORK_DIR/check-cli" \
    UU_STATUS_MODEL_FILE="$STATUS_FILE" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
    STATUS_MODEL_RECORD_FILE="$WORK_DIR/controller.records" \
    STATUS_MODEL_GENERATION_FILE="$WORK_DIR/controller.generations" \
    bash "$ROOT_DIR/job-runner.sh" "$@"
}

ref_value() { awk -F= -v key="$2" '$1 == key {sub(/^[^=]*=/, ""); print; exit}' "$REFS/$1.ref"; }
set_expected_invocation() {
  local unit="$1" invocation="$2"
  printf 'worker_invocation_id=%s\n' "$invocation" >> "$REFS/$unit.ref"
}
set_journal_terminal_result() {
  local unit="$1" invocation="$2" result="$3"
  python3 - "$JOURNAL_FIXTURE_FILE" "$unit" "$invocation" "$result" <<'PY'
import json
import sys

path, unit, invocation, result = sys.argv[1:]
success_id = "7ad2d189f7e94e70a38c781354912448"
failed_id = "d9b373ed55a64feb8242e02dbe79a49c"
terminal_id = success_id if result == "done" else failed_id
rows = []
with open(path, encoding="utf-8") as source:
    rows = [json.loads(line) for line in source if line.strip()]
for row in rows:
    if row.get("UNIT") == unit + ".service" and row.get("INVOCATION_ID") == invocation and row.get("MESSAGE_ID") in {success_id, failed_id}:
        row["MESSAGE_ID"] = terminal_id
        row["UNIT_RESULT"] = "success" if result == "done" else "exit-code"
with open(path, "w", encoding="utf-8") as output:
    for row in rows:
        output.write(json.dumps(row) + "\n")
PY
}
assert_status_unchanged() {
  cmp -s "$STATUS_FILE" "$CASE_DIR/status.before" || {
    printf 'controller status changed unexpectedly in %s\n' "$CASE_DIR" >&2
    diff -u "$CASE_DIR/status.before" "$STATUS_FILE" >&2 || true
    return 1
  }
}

# Beta-5-style reference: worker is terminal but its known workspace has been
# removed. Retire only the ref, preserve mutation provenance, and attempt one
# ordinary check; never label the missing artifact as a successful handback.
setup_case beta5-orphan
write_controller_status uu-op-20261214T160522000000000-100-1 true false 2026-12-14T16:05:22Z 233
make_ref beta5 pending missing uu-op-20261214T160522000000000-100-1
orphan_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list > "$CASE_DIR/list.out" 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$orphan_unit" status_refresh)" == retired ]] || {
  printf 'orphan reference was not retired\n' >&2
  cat "$CASE_DIR/list.out" "$CASE_DIR/runner.err" "$REMOTE_COMMAND_LOG" >&2
  cat "$REMOTE_RESPONSE_LOG" >&2
  tail -n 120 "$CASE_DIR/list.out" >&2
  exit 1
}
[[ "$(ref_value "$orphan_unit" status_refresh_reason)" == workspace_missing ]]
grep -Fq 'fresh-check check 113' "$CHECK_LOG"
grep -Fq 'REMOTE_STATUS_REF_RETIRED target=113' "$LOGGER_LOG"
grep -Fq 'reason=workspace_missing fresh_check_rc=0' "$LOGGER_LOG"
! grep -Fq 'import ' "$CHECK_LOG"
assert_status_unchanged
test ! -e "$REF_WORKSPACE"
calls_before=$(wc -l < "$REMOTE_COMMAND_LOG")
checks_before=$(wc -l < "$CHECK_LOG")
runner list >/dev/null 2> "$CASE_DIR/repeated-list.err"
runner reconcile-remote-all >/dev/null 2> "$CASE_DIR/repeated-reconcile.err"
[[ $(wc -l < "$REMOTE_COMMAND_LOG") -eq "$calls_before" ]]
[[ $(wc -l < "$CHECK_LOG") -eq "$checks_before" ]]
assert_status_unchanged

# Older workers may have no state file after systemd has collected the unit.
# One invocation with paired start/terminal journal records proves terminality,
# but not the missing updater result; retire only the ref and preserve status.
setup_case journal-only-terminal
write_controller_status uu-op-20261217T110000000000000-200-2 true false 2026-12-17T11:00:01Z 233
make_ref journal-only pending missing
journal_only_unit=$REF_UNIT
unlink "$REMOTE_JOBS/$journal_only_unit.state"
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$journal_only_unit" status_refresh)" == retired ]] || {
  cat "$CASE_DIR/runner.err" "$REMOTE_COMMAND_LOG" "$REMOTE_RESPONSE_LOG" "$JOURNAL_FIXTURE_FILE" >&2
  exit 1
}
[[ "$(ref_value "$journal_only_unit" status_refresh_reason)" == terminal_artifact_unavailable ]]
[[ "$(ref_value "$journal_only_unit" worker_invocation_id)" =~ ^[a-fA-F0-9]{32}$ ]]
grep -Fq 'reason=terminal_artifact_unavailable' "$LOGGER_LOG"
grep -Fq 'fresh_check_rc=0' "$LOGGER_LOG"
assert_status_unchanged

# A terminal systemd service failure is also proof that this invocation ended.
# It retires only the reference and starts the ordinary fresh-check path; it
# never imports or invents the missing updater result.
setup_case journal-unit-failed
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref journal-failed pending missing
journal_failed_unit=$REF_UNIT
unlink "$REMOTE_JOBS/$journal_failed_unit.state"
python3 - "$JOURNAL_FIXTURE_FILE" "$journal_failed_unit" <<'PY'
import datetime
import json
import sys
path, unit = sys.argv[1:]
invocation = "c" * 32
now = datetime.datetime.now(datetime.timezone.utc)
start = int((now - datetime.timedelta(seconds=3)).timestamp() * 1_000_000)
finish = int((now - datetime.timedelta(seconds=2)).timestamp() * 1_000_000)
rows = [
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "7d4958e842da4a758f6c1cdc7b36dcc5", "JOB_TYPE": "start",
     "_PID": "1", "_COMM": "systemd", "_SOURCE_REALTIME_TIMESTAMP": str(start)},
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "d9b373ed55a64feb8242e02dbe79a49c", "UNIT_RESULT": "exit-code",
     "_PID": "1", "_COMM": "systemd", "_SOURCE_REALTIME_TIMESTAMP": str(finish)},
]
with open(path, "w", encoding="utf-8") as output:
    for row in rows:
        output.write(json.dumps(row) + "\n")
PY
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$journal_failed_unit" status_refresh)" == retired ]]
[[ "$(ref_value "$journal_failed_unit" status_refresh_reason)" == terminal_artifact_unavailable ]]
grep -Fq 'fresh_check_rc=0' "$LOGGER_LOG"
assert_status_unchanged

# A pre-invocation-ID worker state is not itself an identity proof. When the
# controller has independently recorded the exact invocation and PID 1 has a
# unique, matching terminal journal, the old terminal state may establish only
# that the worker ended. Its result is never imported when the workspace is
# gone; the ref is retired and a normal fresh check is used instead.
setup_case legacy-state-failed-no-invocation
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref legacy-failed pending missing '' failed
legacy_failed_unit=$REF_UNIT
legacy_failed_invocation=$(printf '%032x' "$CASE_COUNT")
sed -i 's/^exit_code=0$/exit_code=1/' "$REMOTE_JOBS/$legacy_failed_unit.state"
set_expected_invocation "$legacy_failed_unit" "$legacy_failed_invocation"
set_journal_terminal_result "$legacy_failed_unit" "$legacy_failed_invocation" failed
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$legacy_failed_unit" status_refresh)" == retired ]] || {
  printf 'legacy failed worker state with exact terminal journal was not retired\n' >&2
  cat "$CASE_DIR/runner.err" "$REMOTE_COMMAND_LOG" "$REMOTE_RESPONSE_LOG" "$JOURNAL_FIXTURE_FILE" >&2
  exit 1
}
[[ "$(ref_value "$legacy_failed_unit" status_refresh_reason)" == workspace_missing ]]
[[ "$(ref_value "$legacy_failed_unit" worker_invocation_id)" == "$legacy_failed_invocation" ]]
! grep -Fq 'import ' "$CHECK_LOG"
grep -Fq 'fresh-check check 113' "$CHECK_LOG"
grep -Fq 'reason=workspace_missing fresh_check_rc=0' "$LOGGER_LOG"
assert_status_unchanged

setup_case legacy-state-warning-no-invocation
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref legacy-warning pending missing '' completed_with_warnings
legacy_warning_unit=$REF_UNIT
legacy_warning_invocation=$(printf '%032x' "$CASE_COUNT")
set_expected_invocation "$legacy_warning_unit" "$legacy_warning_invocation"
set_journal_terminal_result "$legacy_warning_unit" "$legacy_warning_invocation" "done"
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$legacy_warning_unit" status_refresh)" == retired ]] || {
  printf 'legacy completed-with-warnings state with exact terminal journal was not retired\n' >&2
  cat "$CASE_DIR/runner.err" "$REMOTE_COMMAND_LOG" "$REMOTE_RESPONSE_LOG" "$JOURNAL_FIXTURE_FILE" >&2
  exit 1
}
[[ "$(ref_value "$legacy_warning_unit" status_refresh_reason)" == workspace_missing ]]
! grep -Fq 'import ' "$CHECK_LOG"
grep -Fq 'reason=workspace_missing fresh_check_rc=0' "$LOGGER_LOG"
assert_status_unchanged

setup_case legacy-state-completed-no-invocation
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref legacy-completed pending missing '' completed
legacy_completed_unit=$REF_UNIT
legacy_completed_invocation=$(printf '%032x' "$CASE_COUNT")
set_expected_invocation "$legacy_completed_unit" "$legacy_completed_invocation"
set_journal_terminal_result "$legacy_completed_unit" "$legacy_completed_invocation" "done"
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$legacy_completed_unit" status_refresh)" == retired ]] || {
  printf 'legacy completed worker state with exact terminal journal was not retired\n' >&2
  cat "$CASE_DIR/runner.err" "$REMOTE_COMMAND_LOG" "$REMOTE_RESPONSE_LOG" "$JOURNAL_FIXTURE_FILE" >&2
  exit 1
}
[[ "$(ref_value "$legacy_completed_unit" status_refresh_reason)" == workspace_missing ]]
[[ "$(ref_value "$legacy_completed_unit" worker_invocation_id)" == "$legacy_completed_invocation" ]]
! grep -Fq 'import ' "$CHECK_LOG"
grep -Fq 'fresh-check check 113' "$CHECK_LOG"
assert_status_unchanged

# A terminal journal cannot rehabilitate a stale/contradictory worker state.
# A `running` marker or a failed state with exit 0 remains pending.
setup_case legacy-state-running-conflict
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref legacy-running-conflict pending missing '' running
legacy_running_unit=$REF_UNIT
legacy_running_invocation=$(printf '%032x' "$CASE_COUNT")
set_expected_invocation "$legacy_running_unit" "$legacy_running_invocation"
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$legacy_running_unit" status_refresh)" == pending ]]
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

setup_case legacy-state-exit-conflict
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref legacy-failed-zero-exit pending missing '' failed
legacy_failed_zero_unit=$REF_UNIT
legacy_failed_zero_invocation=$(printf '%032x' "$CASE_COUNT")
set_expected_invocation "$legacy_failed_zero_unit" "$legacy_failed_zero_invocation"
set_journal_terminal_result "$legacy_failed_zero_unit" "$legacy_failed_zero_invocation" failed
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$legacy_failed_zero_unit" status_refresh)" == pending ]]
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

setup_case legacy-state-journal-result-conflict
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref legacy-completed-but-unit-failed pending missing '' completed
legacy_journal_conflict_unit=$REF_UNIT
legacy_journal_conflict_invocation=$(printf '%032x' "$CASE_COUNT")
set_expected_invocation "$legacy_journal_conflict_unit" "$legacy_journal_conflict_invocation"
set_journal_terminal_result "$legacy_journal_conflict_unit" "$legacy_journal_conflict_invocation" failed
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$legacy_journal_conflict_unit" status_refresh)" == pending ]]
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

setup_case legacy-state-missing-journal
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref legacy-no-journal pending missing '' failed
legacy_no_journal_unit=$REF_UNIT
legacy_no_journal_invocation=$(printf '%032x' "$CASE_COUNT")
sed -i 's/^exit_code=0$/exit_code=1/' "$REMOTE_JOBS/$legacy_no_journal_unit.state"
set_expected_invocation "$legacy_no_journal_unit" "$legacy_no_journal_invocation"
: > "$JOURNAL_FIXTURE_FILE"
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$legacy_no_journal_unit" status_refresh)" == pending ]]
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

setup_case legacy-state-reused-worker-unit
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref legacy-reused pending missing '' failed
legacy_reused_unit=$REF_UNIT
legacy_reused_invocation=$(printf '%032x' "$CASE_COUNT")
sed -i 's/^exit_code=0$/exit_code=1/' "$REMOTE_JOBS/$legacy_reused_unit.state"
set_expected_invocation "$legacy_reused_unit" "$legacy_reused_invocation"
set_journal_terminal_result "$legacy_reused_unit" "$legacy_reused_invocation" failed
python3 - "$JOURNAL_FIXTURE_FILE" "$legacy_reused_unit" <<'PY'
import datetime
import json
import sys

path, unit = sys.argv[1:]
invocation = "e" * 32
now = datetime.datetime.now(datetime.timezone.utc)
start = int((now - datetime.timedelta(seconds=3)).timestamp() * 1_000_000)
finish = int((now - datetime.timedelta(seconds=2)).timestamp() * 1_000_000)
rows = [
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "7d4958e842da4a758f6c1cdc7b36dcc5", "JOB_TYPE": "start",
     "_PID": "1", "_COMM": "systemd", "_SOURCE_REALTIME_TIMESTAMP": str(start)},
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "7ad2d189f7e94e70a38c781354912448", "UNIT_RESULT": "success",
     "_PID": "1", "_COMM": "systemd", "_SOURCE_REALTIME_TIMESTAMP": str(finish)},
]
with open(path, "a", encoding="utf-8") as output:
    for row in rows:
        output.write(json.dumps(row) + "\n")
PY
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$legacy_reused_unit" status_refresh)" == pending ]]
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

setup_case legacy-state-worker-invocation-mismatch
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref legacy-mismatch pending missing '' failed
legacy_mismatch_unit=$REF_UNIT
legacy_mismatch_invocation=$(printf '%032x' "$CASE_COUNT")
legacy_other_invocation=ffffffffffffffffffffffffffffffff
sed -i 's/^exit_code=0$/exit_code=1/' "$REMOTE_JOBS/$legacy_mismatch_unit.state"
printf 'worker_invocation_id=%s\n' "$legacy_other_invocation" >> "$REMOTE_JOBS/$legacy_mismatch_unit.state"
set_expected_invocation "$legacy_mismatch_unit" "$legacy_mismatch_invocation"
set_journal_terminal_result "$legacy_mismatch_unit" "$legacy_mismatch_invocation" failed
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$legacy_mismatch_unit" status_refresh)" == pending ]]
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

# A legacy state with a missing invocation ID is not sufficient to import an
# otherwise present artifact, even when the exact terminal invocation is
# journal-verified. Keep it pending for explicit artifact provenance recovery.
setup_case legacy-state-present-unattributed-artifact
write_controller_status uu-op-20261214T160522000000000-100-1 false false 2026-12-17T11:00:01Z 2
make_ref legacy-artifact pending valid uu-op-20261214T160522000000000-100-1 failed
legacy_artifact_unit=$REF_UNIT
legacy_artifact_invocation=$(printf '%032x' "$CASE_COUNT")
sed -i 's/^exit_code=0$/exit_code=1/' "$REMOTE_JOBS/$legacy_artifact_unit.state"
set_expected_invocation "$legacy_artifact_unit" "$legacy_artifact_invocation"
python3 - "$JOURNAL_FIXTURE_FILE" "$legacy_artifact_unit" "$legacy_artifact_invocation" <<'PY'
import datetime
import json
import sys

path, unit, invocation = sys.argv[1:]
now = datetime.datetime.now(datetime.timezone.utc)
start = int((now - datetime.timedelta(seconds=3)).timestamp() * 1_000_000)
finish = int((now - datetime.timedelta(seconds=2)).timestamp() * 1_000_000)
rows = [
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "7d4958e842da4a758f6c1cdc7b36dcc5", "JOB_TYPE": "start",
     "_PID": "1", "_COMM": "systemd", "_SOURCE_REALTIME_TIMESTAMP": str(start)},
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "d9b373ed55a64feb8242e02dbe79a49c", "UNIT_RESULT": "exit-code",
     "_PID": "1", "_COMM": "systemd", "_SOURCE_REALTIME_TIMESTAMP": str(finish)},
]
with open(path, "w", encoding="utf-8") as output:
    for row in rows:
        output.write(json.dumps(row) + "\n")
PY
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$legacy_artifact_unit" status_refresh)" == pending ]]
! grep -Fq 'import ' "$CHECK_LOG"
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

# A worker state claiming success cannot be paired with a terminal failed
# systemd invocation, even if the invocation ID itself matches.
setup_case legacy-state-systemd-failed
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref legacy-success-systemd-failed pending missing '' completed
legacy_systemd_failed_unit=$REF_UNIT
legacy_systemd_failed_invocation=$(printf '%032x' "$CASE_COUNT")
set_expected_invocation "$legacy_systemd_failed_unit" "$legacy_systemd_failed_invocation"
set_journal_terminal_result "$legacy_systemd_failed_unit" "$legacy_systemd_failed_invocation" failed
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$legacy_systemd_failed_unit" status_refresh)" == pending ]]
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

# Even with exact terminal journal evidence, a newer active package mutation
# remains a hard block and cannot be displaced by legacy-state compatibility.
setup_case legacy-state-active-reservation
write_controller_status uu-op-20261217T110000000000000-200-2 false true 2026-12-17T11:00:01Z 2
make_ref legacy-active pending missing uu-op-20261217T110000000000000-200-2 failed
legacy_active_unit=$REF_UNIT
legacy_active_invocation=$(printf '%032x' "$CASE_COUNT")
sed -i 's/^exit_code=0$/exit_code=1/' "$REMOTE_JOBS/$legacy_active_unit.state"
set_expected_invocation "$legacy_active_unit" "$legacy_active_invocation"
set_journal_terminal_result "$legacy_active_unit" "$legacy_active_invocation" failed
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$legacy_active_unit" status_refresh)" == pending ]]
grep -Fq 'reason=package_mutation_active' "$LOGGER_LOG"
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

# A successful systemd start job proves only that the unit entered its start
# path, not that the service worker terminated. It must remain pending when
# the unit's own terminal state record is missing.
setup_case journal-start-job-only
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref journal-start-only pending missing
journal_start_only_unit=$REF_UNIT
unlink "$REMOTE_JOBS/$journal_start_only_unit.state"
python3 - "$JOURNAL_FIXTURE_FILE" "$journal_start_only_unit" <<'PY'
import datetime
import json
import sys
path, unit = sys.argv[1:]
invocation = "e" * 32
now = datetime.datetime.now(datetime.timezone.utc)
start = int((now - datetime.timedelta(seconds=3)).timestamp() * 1_000_000)
finish = int((now - datetime.timedelta(seconds=2)).timestamp() * 1_000_000)
rows = [
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "7d4958e842da4a758f6c1cdc7b36dcc5", "JOB_TYPE": "start",
     "_PID": "1", "_COMM": "systemd", "_SOURCE_REALTIME_TIMESTAMP": str(start)},
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "39f53479d3a045ac8e11786248231fbf", "JOB_RESULT": "done",
     "_PID": "1", "_COMM": "systemd", "_SOURCE_REALTIME_TIMESTAMP": str(finish)},
]
with open(path, "w", encoding="utf-8") as output:
    for row in rows:
        output.write(json.dumps(row) + "\n")
PY
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$journal_start_only_unit" status_refresh)" == pending ]]
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

# Terminal worker evidence cannot retire a reference while the controller
# still records an active package mutation. Preserve the reservation and do
# not launch a check until normal quiescence/reconciliation is established.
setup_case journal-active-mutation
write_controller_status uu-op-20261217T110000000000000-200-2 true true 2026-12-17T11:00:01Z 233
make_ref journal-active pending missing
journal_active_unit=$REF_UNIT
unlink "$REMOTE_JOBS/$journal_active_unit.state"
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$journal_active_unit" status_refresh)" == pending ]]
grep -Fq 'reason=package_mutation_active' "$LOGGER_LOG"
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

# No journal evidence, reused unit names with multiple invocations, a ref-to-
# invocation mismatch, forged terminal metadata, or contradictory terminal
# events must all stay pending.
setup_case journal-missing
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref journal-missing pending missing
journal_missing_unit=$REF_UNIT
unlink "$REMOTE_JOBS/$journal_missing_unit.state"
: > "$JOURNAL_FIXTURE_FILE"
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$journal_missing_unit" status_refresh)" == pending ]]
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

setup_case journal-forged-terminal
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref journal-forged pending missing
journal_forged_unit=$REF_UNIT
unlink "$REMOTE_JOBS/$journal_forged_unit.state"
python3 - "$JOURNAL_FIXTURE_FILE" "$journal_forged_unit" <<'PY'
import datetime
import json
import sys
path, unit = sys.argv[1:]
invocation = "d" * 32
now = datetime.datetime.now(datetime.timezone.utc)
start = int((now - datetime.timedelta(seconds=3)).timestamp() * 1_000_000)
finish = int((now - datetime.timedelta(seconds=2)).timestamp() * 1_000_000)
rows = [
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "7d4958e842da4a758f6c1cdc7b36dcc5", "JOB_TYPE": "start",
     "_PID": "1", "_COMM": "systemd", "_SOURCE_REALTIME_TIMESTAMP": str(start)},
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "7ad2d189f7e94e70a38c781354912448", "UNIT_RESULT": "success",
     "_PID": "1000", "_COMM": "worker", "_SOURCE_REALTIME_TIMESTAMP": str(finish)},
]
with open(path, "w", encoding="utf-8") as output:
    for row in rows:
        output.write(json.dumps(row) + "\n")
PY
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$journal_forged_unit" status_refresh)" == pending ]]
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

setup_case journal-reused-unit
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref journal-reused pending missing
journal_reused_unit=$REF_UNIT
unlink "$REMOTE_JOBS/$journal_reused_unit.state"
python3 - "$JOURNAL_FIXTURE_FILE" "$journal_reused_unit" <<'PY'
import datetime
import json
import sys
path, unit = sys.argv[1:]
invocation = "f" * 32
later = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(minutes=5)
start = int(later.timestamp() * 1_000_000)
finish = start + 1_000_000
rows = [
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "7d4958e842da4a758f6c1cdc7b36dcc5", "JOB_TYPE": "start",
     "_PID": "1", "_COMM": "systemd",
     "_SOURCE_REALTIME_TIMESTAMP": str(start)},
    {"UNIT": unit + ".service", "INVOCATION_ID": invocation,
     "MESSAGE_ID": "7ad2d189f7e94e70a38c781354912448", "UNIT_RESULT": "success",
     "_PID": "1", "_COMM": "systemd",
     "_SOURCE_REALTIME_TIMESTAMP": str(finish)},
]
with open(path, "a", encoding="utf-8") as output:
    for row in rows:
        output.write(json.dumps(row) + "\n")
PY
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$journal_reused_unit" status_refresh)" == pending ]]
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

setup_case journal-invocation-mismatch
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref journal-mismatch pending missing
journal_mismatch_unit=$REF_UNIT
unlink "$REMOTE_JOBS/$journal_mismatch_unit.state"
printf 'worker_invocation_id=%032d\n' 0 >> "$REFS/$journal_mismatch_unit.ref"
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$journal_mismatch_unit" status_refresh)" == pending ]]
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

setup_case journal-conflicting-terminal
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:00:01Z 2
make_ref journal-conflict pending missing
journal_conflict_unit=$REF_UNIT
unlink "$REMOTE_JOBS/$journal_conflict_unit.state"
python3 - "$JOURNAL_FIXTURE_FILE" "$journal_conflict_unit" <<'PY'
import json
import sys
path, unit = sys.argv[1:]
rows = []
with open(path, encoding="utf-8") as source:
    rows = [json.loads(line) for line in source if line.strip()]
terminal = next(row for row in rows if row.get("UNIT_RESULT"))
terminal["MESSAGE_ID"] = "d9b373ed55a64feb8242e02dbe79a49c"
terminal["UNIT_RESULT"] = "exit-code"
with open(path, "a", encoding="utf-8") as output:
    output.write(json.dumps(terminal) + "\n")
PY
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$journal_conflict_unit" status_refresh)" == pending ]]
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

# A cluster-host reference uses the canonical node identity and the node-check
# entry point; the missing workspace still does not authorize mutation cleanup.
setup_case beta5-orphan-host
python3 - "$STATUS_FILE" <<'PY'
import json
import sys
with open(sys.argv[1], "w", encoding="utf-8") as output:
    json.dump({"schema_version": 1, "targets": [{
        "id": "host:test-node2", "type": "host", "node": "test-node2",
        "name": "test-node2", "reachable": True, "check_status": "ok",
        "updates": {"available": 233}, "package_checked_at": "2026-12-14T16:05:22Z",
        "package_data_invalidated": True, "package_mutation_in_progress": False,
        "package_mutation_generation": 9,
        "package_mutation_operation_id": "uu-op-20261214T160522000000000-100-1",
        "last_update": {"status": "completed", "timestamp": "2026-12-14T16:05:22Z", "exit_code": 0},
    }]}, output)
    output.write("\n")
PY
make_ref beta5-host pending missing uu-op-20261214T160522000000000-100-1
host_unit=$REF_UNIT
sed -i \
  -e 's/^target=113$/target=node-test-node2/' \
  -e 's/^status_scope=single$/status_scope=host/' \
  "$REFS/$host_unit.ref"
sed -i 's/^target=113$/target=node-test-node2/' "$REMOTE_JOBS/$host_unit.state"
sed -i 's/^113\t/node-test-node2\t/' "$REFS/$host_unit.cache"
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$host_unit" status_refresh)" == retired ]]
grep -Fq 'fresh-check check-node test-node2' "$CHECK_LOG"
assert_status_unchanged

# An old operation with a still-present artifact is retired only when the
# controller carries a strictly newer generated operation ID for this exact
# target. Its result and any active newer reservation remain untouched.
setup_case newer-completed
write_controller_status uu-op-20261217T110000000000000-200-2 false false 2026-12-17T11:01:00Z 1
make_ref old-operation pending valid uu-op-20261214T160522000000000-100-1
old_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$old_unit" status_refresh)" == retired ]]
[[ "$(ref_value "$old_unit" status_refresh_reason)" == superseded_operation ]]
! grep -Fq 'import ' "$CHECK_LOG"
assert_status_unchanged

setup_case newer-active
write_controller_status uu-op-20261217T110000000000000-200-2 true true 2026-12-17T11:00:01Z 233
make_ref old-operation pending valid uu-op-20261214T160522000000000-100-1
old_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$old_unit" status_refresh)" == retired ]]
[[ "$(ref_value "$old_unit" status_refresh_reason)" == superseded_operation ]]
assert_status_unchanged

# Missing legacy operation IDs are never guessed. When the terminal worker's
# workspace is positively absent and there is no active reservation, the ref
# is retired as unavailable, without clearing any package mutation marker.
setup_case legacy-id-missing
write_controller_status uu-op-20261217T110000000000000-200-2 true false 2026-12-17T11:00:01Z 233
make_ref legacy pending missing
legacy_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$legacy_unit" status_refresh)" == retired ]]
[[ "$(ref_value "$legacy_unit" status_refresh_reason)" == workspace_missing ]]
assert_status_unchanged

setup_case legacy-id-reachable
write_controller_status uu-op-20261217T110000000000000-200-2 true true 2026-12-17T11:00:01Z 233
make_ref legacy pending valid
legacy_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
if [[ "$(ref_value "$legacy_unit" status_refresh)" != pending ]]; then
  printf 'legacy reference with reachable workspace was unexpectedly retired\n' >&2
  cat "$REFS/$legacy_unit.ref" "$REMOTE_COMMAND_LOG" "$CHECK_LOG" >&2
  exit 1
fi
assert_status_unchanged

# Offline, permission/probe failures, and malformed artifacts remain pending;
# only a successful canonical probe returning the exact missing marker retires.
setup_case offline
write_controller_status uu-op-20261217T110000000000000-200-2 true true 2026-12-17T11:00:01Z 233
make_ref offline pending missing uu-op-20261217T110000000000000-200-2
offline_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
SSH_DOWN=true runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$offline_unit" status_refresh)" == pending ]]
assert_status_unchanged

setup_case probe-error
write_controller_status uu-op-20261217T110000000000000-200-2 true true 2026-12-17T11:00:01Z 233
make_ref probe pending valid uu-op-20261217T110000000000000-200-2
probe_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
PROBE_MODE=error runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$probe_unit" status_refresh)" == pending ]]
assert_status_unchanged

setup_case permission-error
write_controller_status uu-op-20261217T110000000000000-200-2 true true 2026-12-17T11:00:01Z 233
make_ref probe pending valid uu-op-20261217T110000000000000-200-2
probe_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
PROBE_MODE=unknown runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$probe_unit" status_refresh)" == pending ]]
assert_status_unchanged

setup_case malformed-artifact
write_controller_status uu-op-20261217T110000000000000-200-2 true true 2026-12-17T11:00:01Z 233
make_ref malformed pending malformed uu-op-20261217T110000000000000-200-2
malformed_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$malformed_unit" status_refresh)" == pending ]]
grep -Fq 'reason=status_import_or_identity_validation' "$LOGGER_LOG"
assert_status_unchanged

# A positively active worker is not terminal and is never probed or retired.
setup_case active-worker
write_controller_status uu-op-20261217T110000000000000-200-2 true true 2026-12-17T11:00:01Z 233
make_ref active pending valid uu-op-20261217T110000000000000-200-2 running
active_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$active_unit" status_refresh)" == pending ]]
! grep -Fq 'os.lstat' "$REMOTE_COMMAND_LOG"
assert_status_unchanged

# `done` means the artifact was already accepted and is immutable, even when
# a later operation has an active mutation reservation on the same target.
setup_case completed-old-ref
write_controller_status uu-op-20261217T110000000000000-200-2 true true 2026-12-17T11:00:01Z 233
make_ref 'done' 'done' valid uu-op-20261214T160522000000000-100-1
done_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$done_unit" status_refresh)" == 'done' ]]
[[ ! -s "$REMOTE_COMMAND_LOG" ]]
assert_status_unchanged

# A selected-guests ref is compared against every selected guest, never the
# host record. Here the host has a newer operation, one selected guest still
# carries the reference operation, another has a newer completed result, and a
# third selected guest has unresolved invalidated data. The reservations are
# inactive, so missing-workspace recovery checks exactly selected IDs and
# preserves every controller result/marker; guest 115 is deliberately excluded.
setup_case selected-guest-provenance
selected_ref_operation=uu-op-20261214T160522000000000-100-1
selected_newer_operation=uu-op-20261217T110000000000000-200-2
write_selected_controller_status \
  uu-op-20261217T120000000000000-300-1 \
  "$selected_ref_operation" true false \
  "$selected_newer_operation" false false \
  "$selected_ref_operation" true false
make_selected_ref selected-mixed missing "$selected_ref_operation" 113,114,116
selected_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
FRESH_CHECK_RC=46 runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$selected_unit" status_refresh)" == retired ]]
[[ "$(ref_value "$selected_unit" status_refresh_reason)" == workspace_missing ]]
[[ "$(grep -c '^fresh-check ' "$CHECK_LOG")" -eq 3 ]]
grep -Fq 'fresh-check check 113' "$CHECK_LOG"
grep -Fq 'fresh-check check 114' "$CHECK_LOG"
grep -Fq 'fresh-check check 116' "$CHECK_LOG"
! grep -Fq 'check-node' "$CHECK_LOG"
! grep -Fq 'check 115' "$CHECK_LOG"
grep -Fq 'selected_targets=113,114,116 fresh_check_rc=46' "$LOGGER_LOG"
assert_status_unchanged

# A selected guest with an unresolved package mutation blocks the entire
# selected-guests recovery. No selected check may race that mutation.
setup_case selected-active-mutation
write_selected_controller_status \
  uu-op-20261217T120000000000000-300-1 \
  "$selected_ref_operation" true true \
  "$selected_ref_operation" true false \
  "$selected_ref_operation" true false
make_selected_ref selected-active missing "$selected_ref_operation" 113,114
selected_active_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$selected_active_unit" status_refresh)" == pending ]]
grep -Fq 'reason=package_mutation_active' "$LOGGER_LOG"
[[ ! -s "$CHECK_LOG" ]]
assert_status_unchanged

# If every selected guest independently has a strictly newer, canonical
# operation, the old handback is superseded even if the host record is also
# newer. No check or import may replace those newer results.
setup_case selected-all-guests-newer
write_selected_controller_status \
  uu-op-20261217T120000000000000-300-1 \
  "$selected_newer_operation" false false \
  uu-op-20261217T110100000000000-201-1 false false \
  uu-op-20261217T110200000000000-202-1 false false
make_selected_ref selected-newer missing "$selected_ref_operation" 113,114
selected_newer_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$selected_newer_unit" status_refresh)" == retired ]]
[[ "$(ref_value "$selected_newer_unit" status_refresh_reason)" == superseded_operation ]]
! grep -Fq 'fresh-check ' "$CHECK_LOG"
assert_status_unchanged

# An inventory ambiguity must fail closed before any selected check is
# launched; it must not fall back to a node-wide check.
setup_case selected-inventory-ambiguous
write_selected_controller_status \
  uu-op-20261217T120000000000000-300-1 \
  "$selected_ref_operation" true true \
  "$selected_ref_operation" true false \
  "$selected_ref_operation" true false
make_selected_ref selected-ambiguous missing "$selected_ref_operation" 113,114
ambiguous_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
UU_CLUSTER_RESOURCES_JSON='[{"type":"lxc","vmid":113,"node":"test-node2"},{"type":"lxc","vmid":114,"node":"test-node2"},{"type":"qemu","vmid":114,"node":"test-node2"}]' \
  runner list >/dev/null 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$ambiguous_unit" status_refresh)" == pending ]]
[[ ! -s "$CHECK_LOG" ]]
grep -Fq 'reason=controller_identity_unverified' "$LOGGER_LOG"
assert_status_unchanged

echo 'remote orphaned reference safety: PASS'
