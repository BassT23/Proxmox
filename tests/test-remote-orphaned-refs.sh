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
bash -c "$command_text"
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
chmod 755 "$WORK_DIR/bin/ssh" "$WORK_DIR/bin/systemctl" "$WORK_DIR/bin/logger"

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
export UU_INTERNAL_SSH_CONFIG_FILE="$WORK_DIR/internal-ssh.conf"
export REMOTE_COMMAND_LOG="$WORK_DIR/remote-commands.log"
export CHECK_LOG="$WORK_DIR/check.log"
export LOGGER_LOG="$WORK_DIR/logger.log"
: > "$REMOTE_COMMAND_LOG"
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
  printf 'schema_version=1\nunit=%s\ntarget=113\nstate=%s\nstarted_at=2026-12-17T10:00:00Z\nfinished_at=2026-12-17T10:01:00Z\nexit_code=0\ntype=update\nsource=remote\ninteractive=false\n' \
    "$unit" "$worker_state" > "$REMOTE_JOBS/$unit.state"
  printf '%s\t113\t%s\t2026-12-17T10:00:00Z\t2026-12-17T10:01:00Z\t0\tupdate\t\tremote\tfalse\n' \
    "$unit" "$worker_state" > "$REFS/$unit.cache"
  REF_UNIT="$unit"
  REF_WORKSPACE="$workspace"
}

runner() {
  UU_JOB_STATE_DIR="$JOBS" UU_REMOTE_JOB_STATE_DIR="$REMOTE_JOBS" \
    UU_LOCAL_FILES="$WORK_DIR" UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh" \
    UU_COROSYNC_CONFIG_FILE="$WORK_DIR/corosync.conf" UU_CHECK_CLI="$WORK_DIR/check-cli" \
    UU_STATUS_MODEL_FILE="$STATUS_FILE" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
    "$ROOT_DIR/job-runner.sh" "$@"
}

ref_value() { awk -F= -v key="$2" '$1 == key {sub(/^[^=]*=/, ""); print; exit}' "$REFS/$1.ref"; }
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
write_controller_status uu-op-20261214T160522000000000-100-1 true true 2026-12-14T16:05:22Z 233
make_ref beta5 pending missing uu-op-20261214T160522000000000-100-1
orphan_unit=$REF_UNIT
cp "$STATUS_FILE" "$CASE_DIR/status.before"
runner list > "$CASE_DIR/list.out" 2> "$CASE_DIR/runner.err"
[[ "$(ref_value "$orphan_unit" status_refresh)" == retired ]]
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
        "package_data_invalidated": True, "package_mutation_in_progress": True,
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
# workspace is positively absent the ref is retired as unavailable, without
# clearing the orphan marker; with a reachable workspace it remains retryable.
setup_case legacy-id-missing
write_controller_status uu-op-20261217T110000000000000-200-2 true true 2026-12-17T11:00:01Z 233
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

echo 'remote orphaned reference safety: PASS'
