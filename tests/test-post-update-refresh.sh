#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

for helper in STATUS_MODEL_APPLY_PRE_UPDATE_COUNTS STATUS_MODEL_PRESERVE_UPDATE_RESULTS; do
  if ! bash -c 'source "$1" && declare -F "$2" >/dev/null' _ "$ROOT_DIR/status-model.sh" "$helper"; then
    printf 'required production status-model helper is unavailable: %s\n' "$helper" >&2
    exit 1
  fi
done

# shellcheck disable=SC2016 # literal shell fragments are assertion targets.
grep -Fq 'refresh_remote_target_status "$unit" "$owner_node" "$remote_target" "$remote_status" "$remote_started"' "$ROOT_DIR/job-runner.sh"
# shellcheck disable=SC2016 # literal shell fragments are assertion targets.
grep -Fq '"$CHECK_CLI" check-node "$owner_node"' "$ROOT_DIR/job-runner.sh"
grep -Fq 'status_refresh=pending' "$ROOT_DIR/job-runner.sh"
grep -Fq 'function isStatusRefreshJob(job)' "$ROOT_DIR/web-ui/server.py"
grep -Fq 'if(statusRefreshJobFinished)await loadStatus(generation)' "$ROOT_DIR/web-ui/server.py"
grep -Fq 'self.jobs()' "$ROOT_DIR/web-ui/server.py"
grep -Fq 'refresh_remote_jobs' "$ROOT_DIR/ultimate-updater"
mkdir -p "$WORK_DIR/jobs"

# Reading central status must give the remote-job reconciler an opportunity to
# import a completed remote capture before the old status is returned.
cat > "$WORK_DIR/job-runner.sh" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == list ]]
printf 'refresh-called\n' >> "$REFRESH_CALLS"
EOF
chmod +x "$WORK_DIR/job-runner.sh"
printf '{"targets":[]}\n' > "$WORK_DIR/status.json"
REFRESH_CALLS="$WORK_DIR/refresh-calls" UU_LOCAL_FILES="$WORK_DIR" \
  "$ROOT_DIR/ultimate-updater" status --json > "$WORK_DIR/status-output"
grep -Fxq 'refresh-called' "$WORK_DIR/refresh-calls"
grep -Fq '"targets"' "$WORK_DIR/status-output"

cat > "$WORK_DIR/update.sh" <<'EOF'
#!/usr/bin/env bash
printf 'UPDATE_TARGET=%s\n' "$1" >> "$POST_REFRESH_LOG"
if [[ $# -eq 0 && -n "${UU_UPDATE_RUN_ID:-}" ]]; then
  python3 - "$UU_STATUS_MODEL_FILE" "$UU_UPDATE_RUN_ID" <<'PY'
import json, sys
from datetime import datetime, timezone
path, run_id = sys.argv[1:]
stamp = datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")
payload = {"schema_version": 1, "targets": [{
    "id": "host:node1", "type": "host", "node": "node1", "transport": "local",
    "reachable": True, "check_status": "ok", "updates": {"available": 1},
    "package_checked_at": stamp, "package_data_invalidated": False,
    "package_mutation_in_progress": False,
    "last_update": {"status": "success", "timestamp": stamp, "exit_code": 0,
                    "run_id": run_id},
}]}
with open(path, "w", encoding="utf-8") as output:
    json.dump(payload, output)
PY
fi
exit 0
EOF
cat > "$WORK_DIR/check.sh" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == "check" && "${UU_CHECK_JOB_EXECUTION:-false}" != true ]]; then
  printf 'GLOBAL_CHECK_REENTERED_JOB_RUNNER\n' >> "$POST_REFRESH_LOG"
  exit 3
fi
printf 'CHECK_SCOPE=%s CHECK_ARGS=%s\n' "${UU_CHECK_SCOPE:-}" "$*" >> "$POST_REFRESH_LOG"
if [[ "$*" == host ]]; then
  # A generic host invocation is intentionally not a valid explicit node
  # refresh when CHECK_WITH_HOST is disabled in the remote config.
  exit 17
fi
if [[ "$*" == check && "${POST_CHECK_REPLACE_RESULT:-false}" == true && "${POST_CHECK_RC:-0}" == 0 ]]; then
  python3 - "${UU_STATUS_MODEL_FILE:?}" <<'PY'
import json
import sys
path = sys.argv[1]
with open(path, encoding="utf-8") as source:
    payload = json.load(source)
record = next(item for item in payload["targets"] if item["id"] == "host:node1")
record["last_update"] = {"status": "unknown", "timestamp": None, "exit_code": None}
with open(path, "w", encoding="utf-8") as output:
    json.dump(payload, output)
PY
fi
exit "${POST_CHECK_RC:-0}"
EOF
cat > "$WORK_DIR/status-model.sh" <<'EOF'
#!/usr/bin/env bash
source "${UU_TEST_REAL_STATUS_MODEL:?}"

eval "$(declare -f STATUS_MODEL_APPLY_PRE_UPDATE_COUNTS | sed '1s/STATUS_MODEL_APPLY_PRE_UPDATE_COUNTS/UU_TEST_REAL_APPLY_PRE_UPDATE_COUNTS/')"
eval "$(declare -f STATUS_MODEL_PRESERVE_UPDATE_RESULTS | sed '1s/STATUS_MODEL_PRESERVE_UPDATE_RESULTS/UU_TEST_REAL_PRESERVE_UPDATE_RESULTS/')"

STATUS_MODEL_APPLY_PRE_UPDATE_COUNTS() {
  local rc
  if UU_TEST_REAL_APPLY_PRE_UPDATE_COUNTS "$@"; then rc=0; else rc=$?; fi
  printf 'apply|argc=%s|baseline=%s|started=%s|run=%s|rc=%s\n' \
    "$#" "${1:-}" "${2:-}" "${3:-}" "$rc" >> "$UU_TEST_HELPER_TRACE"
  return "$rc"
}

STATUS_MODEL_PRESERVE_UPDATE_RESULTS() {
  local rc
  if [[ "${UU_TEST_PRESERVE_RC:-0}" != 0 ]]; then
    rc=$UU_TEST_PRESERVE_RC
  elif UU_TEST_REAL_PRESERVE_UPDATE_RESULTS "$@"; then
    rc=0
  else
    rc=$?
  fi
  printf 'preserve|argc=%s|snapshot=%s|started=%s|run=%s|rc=%s\n' \
    "$#" "${1:-}" "${2:-}" "${3:-}" "$rc" >> "$UU_TEST_HELPER_TRACE"
  return "$rc"
}

STATUS_MODEL_SEND_UPDATE_NOTIFICATION() {
  printf 'NOTIFICATION_AFTER_REFRESH\n' >> "$POST_REFRESH_LOG"
}
EOF
printf '{}\n' > "$WORK_DIR/status.json"
printf 'EMAIL_USER="root"\n' > "$WORK_DIR/update.conf"
chmod +x "$WORK_DIR/update.sh" "$WORK_DIR/check.sh" "$WORK_DIR/status-model.sh"

unit=ultimate-updater-update-host-test
cat > "$WORK_DIR/jobs/$unit.state" <<EOF
schema_version=1
unit=$unit
target=host
state=running
started_at=2026-08-18T00:00:00Z
finished_at=
exit_code=
type=update
message=
source=
EOF

POST_REFRESH_LOG="$WORK_DIR/log" UU_JOB_STATE_DIR="$WORK_DIR/jobs" \
  UU_CHECK_SCRIPT="$WORK_DIR/check.sh" UU_UPDATE_SCOPE=host \
  UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" \
  UU_TEST_REAL_STATUS_MODEL="$ROOT_DIR/status-model.sh" UU_TEST_HELPER_TRACE="$WORK_DIR/helper-calls" \
  UU_UPDATE_CONFIG_FILE="$WORK_DIR/update.conf" \
  "$ROOT_DIR/job-runner.sh" run "$unit" host "$WORK_DIR/update.sh" >/dev/null

grep -Fq 'UPDATE_TARGET=host' "$WORK_DIR/log"
grep -Fq 'CHECK_SCOPE=host CHECK_ARGS=node-host' "$WORK_DIR/log"
test "$(sed -n '1p' "$WORK_DIR/log")" = 'UPDATE_TARGET=host'
test "$(sed -n '2p' "$WORK_DIR/log")" = 'CHECK_SCOPE=host CHECK_ARGS=node-host'
test "$(sed -n '3p' "$WORK_DIR/log")" = 'NOTIFICATION_AFTER_REFRESH'
grep -Eq '^state=completed$' "$WORK_DIR/jobs/$unit.state"
grep -Eq '^exit_code=0$' "$WORK_DIR/jobs/$unit.state"
grep -Fq 'post-update host status refresh rc=0' "$WORK_DIR/jobs/$unit.state"

rm -f "$WORK_DIR/log"
unit=ultimate-updater-update-host-failed-refresh
cat > "$WORK_DIR/jobs/$unit.state" <<EOF
schema_version=1
unit=$unit
target=host
state=running
started_at=2026-08-18T00:00:00Z
finished_at=
exit_code=
type=update
message=
source=
EOF
POST_REFRESH_LOG="$WORK_DIR/log" POST_CHECK_RC=17 UU_JOB_STATE_DIR="$WORK_DIR/jobs" \
  UU_CHECK_SCRIPT="$WORK_DIR/check.sh" UU_UPDATE_SCOPE=host \
  UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" \
  UU_TEST_REAL_STATUS_MODEL="$ROOT_DIR/status-model.sh" UU_TEST_HELPER_TRACE="$WORK_DIR/helper-calls" \
  "$ROOT_DIR/job-runner.sh" run "$unit" host "$WORK_DIR/update.sh" >/dev/null
grep -Eq '^state=completed_with_warnings$' "$WORK_DIR/jobs/$unit.state"
grep -Eq '^exit_code=0$' "$WORK_DIR/jobs/$unit.state"
grep -Fq 'post-update host status refresh rc=17' "$WORK_DIR/jobs/$unit.state"

unit=ultimate-updater-update-all-systems-test
global_started=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
python3 - "$WORK_DIR/status.json" "$global_started" <<'PY'
import json
import sys
path, stamp = sys.argv[1:]
payload = {"schema_version": 1, "targets": [{
    "id": "host:node1", "type": "host", "node": "node1", "transport": "local",
    "reachable": True, "check_status": "updates_available", "updates": {"available": 5},
    "normal_updates": 4, "security_updates": 1,
    "last_check": stamp, "package_checked_at": stamp,
    "package_data_invalidated": False, "package_mutation_in_progress": False,
    "last_update": {"status": "unknown", "timestamp": None},
}]}
with open(path, "w", encoding="utf-8") as output:
    json.dump(payload, output)
PY
cat > "$WORK_DIR/jobs/$unit.state" <<EOF
schema_version=1
unit=$unit
target=all-systems
state=running
started_at=$global_started
finished_at=
exit_code=
type=update
message=
source=
EOF
POST_REFRESH_LOG="$WORK_DIR/log" POST_CHECK_REPLACE_RESULT=true \
  UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" \
  UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  UU_TEST_REAL_STATUS_MODEL="$ROOT_DIR/status-model.sh" UU_TEST_HELPER_TRACE="$WORK_DIR/helper-calls" \
  UU_LOCAL_FILES="$WORK_DIR" UU_CHECK_CLI="$WORK_DIR/check.sh" \
  "$ROOT_DIR/job-runner.sh" run-global "$unit" "$WORK_DIR/update.sh" \
  >"$WORK_DIR/global-success-output" 2>&1
if grep -Eiq 'command not found|result preservation failed \(exit code 127\)' "$WORK_DIR/global-success-output"; then
  echo 'unexpected command-not-found or exit 127 in successful post-update path' >&2
  exit 1
fi
grep -Fq 'CHECK_SCOPE= CHECK_ARGS=check' "$WORK_DIR/log"
grep -Eq '^state=completed$' "$WORK_DIR/jobs/$unit.state"
grep -Eq '^exit_code=0$' "$WORK_DIR/jobs/$unit.state"
grep -Fq 'post-update full status refresh rc=0' "$WORK_DIR/jobs/$unit.state"
grep -Fq "apply|argc=3|baseline=$WORK_DIR/status.json.pre-update." "$WORK_DIR/helper-calls"
grep -Fq "preserve|argc=3|snapshot=$WORK_DIR/status.json.update-results." "$WORK_DIR/helper-calls"
grep -Fq "|run=$unit|rc=0" "$WORK_DIR/helper-calls"
python3 - "$WORK_DIR/status.json" "$unit" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as source:
    record = json.load(source)["targets"][0]
assert record["last_update"]["status"] == "success", record
assert record["last_update"]["run_id"] == sys.argv[2], record
assert record["last_update"]["pending_before"] == 5, record
PY
if grep -Eiq 'command not found|exit code 127' "$WORK_DIR/log" "$WORK_DIR/jobs/$unit.state"; then
  echo 'unexpected command-not-found or exit 127 in successful post-update path' >&2
  exit 1
fi

# A genuine result-preservation error must be visible and cannot be reported
# as an unqualified successful post-update refresh.
unit=ultimate-updater-update-all-systems-preserve-failed
global_started=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
python3 - "$WORK_DIR/status.json" "$global_started" <<'PY'
import json
import sys
path, stamp = sys.argv[1:]
payload = {"schema_version": 1, "targets": [{
    "id": "host:node1", "type": "host", "node": "node1", "transport": "local",
    "reachable": True, "check_status": "updates_available", "updates": {"available": 5},
    "normal_updates": 4, "security_updates": 1, "last_check": stamp,
    "package_checked_at": stamp, "package_data_invalidated": False,
    "package_mutation_in_progress": False,
    "last_update": {"status": "unknown", "timestamp": None},
}]}
with open(path, "w", encoding="utf-8") as output:
    json.dump(payload, output)
PY
cat > "$WORK_DIR/jobs/$unit.state" <<EOF
schema_version=1
unit=$unit
target=all-systems
state=running
started_at=$global_started
finished_at=
exit_code=
type=update
message=
source=
EOF
POST_REFRESH_LOG="$WORK_DIR/log" POST_CHECK_REPLACE_RESULT=true \
  UU_TEST_PRESERVE_RC=42 UU_JOB_STATE_DIR="$WORK_DIR/jobs" \
  UU_STATUS_MODEL_FILE="$WORK_DIR/status.json" UU_STATUS_MODEL_SCRIPT="$WORK_DIR/status-model.sh" \
  UU_TEST_REAL_STATUS_MODEL="$ROOT_DIR/status-model.sh" UU_TEST_HELPER_TRACE="$WORK_DIR/helper-calls" \
  UU_LOCAL_FILES="$WORK_DIR" UU_CHECK_CLI="$WORK_DIR/check.sh" \
  "$ROOT_DIR/job-runner.sh" run-global "$unit" "$WORK_DIR/update.sh" \
  >"$WORK_DIR/preserve-failed-output" 2>&1
grep -Eq '^state=completed_with_warnings$' "$WORK_DIR/jobs/$unit.state"
grep -Fq 'Post-update result preservation failed (exit code 42).' "$WORK_DIR/preserve-failed-output"
grep -Fq "preserve|argc=3|snapshot=$WORK_DIR/status.json.update-results." "$WORK_DIR/helper-calls"
grep -Fq "|run=$unit|rc=42" "$WORK_DIR/helper-calls"
if grep -Eiq 'command not found|exit code 127' "$WORK_DIR/preserve-failed-output"; then
  echo 'unexpected command-not-found or exit 127 in expected rc=42 failure fixture' >&2
  exit 1
fi

# A guest update must consume the status captured before lifecycle restore.
# It must not start a second normal check after the guest is stopped.
rm -f "$WORK_DIR/log"
cat > "$WORK_DIR/update-guest.sh" <<'EOF'
#!/usr/bin/env bash
printf 'UPDATE_TARGET=%s\n' "$1" >> "$POST_REFRESH_LOG"
printf '0\n' > "$UU_REMOTE_WORK_DIR/post-update-status.rc"
exit 0
EOF
chmod +x "$WORK_DIR/update-guest.sh"
unit=ultimate-updater-update-191-captured
cat > "$WORK_DIR/jobs/$unit.state" <<EOF
schema_version=1
unit=$unit
target=191
state=running
started_at=2026-08-18T00:00:00Z
finished_at=
exit_code=
type=update
message=
source=
EOF
POST_REFRESH_LOG="$WORK_DIR/log" UU_REMOTE_WORK_DIR="$WORK_DIR" UU_JOB_STATE_DIR="$WORK_DIR/jobs" \
  UU_CHECK_CLI="$WORK_DIR/check.sh" UU_UPDATE_CONFIG_FILE="$WORK_DIR/update.conf" \
  "$ROOT_DIR/job-runner.sh" run "$unit" 191 "$WORK_DIR/update-guest.sh" >/dev/null
grep -Fq 'post-update target status captured before lifecycle restore rc=0' "$WORK_DIR/jobs/$unit.state"
if grep -Fq 'CHECK_SCOPE=' "$WORK_DIR/log"; then
  exit 1
fi
if grep -Fq 'Post-update status refresh started' "$WORK_DIR/log"; then
  exit 1
fi

# A semantic capture failure must be visible as a capture failure, without
# changing the successful package-update result or starting a second check.
cat > "$WORK_DIR/update-guest-not-checked.sh" <<'EOF'
#!/usr/bin/env bash
printf '89\n' > "$UU_REMOTE_WORK_DIR/post-update-status.rc"
exit 0
EOF
chmod +x "$WORK_DIR/update-guest-not-checked.sh"
unit=ultimate-updater-update-191-not-checked
cat > "$WORK_DIR/jobs/$unit.state" <<EOF
schema_version=1
unit=$unit
target=191
state=running
started_at=2026-08-18T00:00:00Z
finished_at=
exit_code=
type=update
message=
source=
EOF
POST_REFRESH_LOG="$WORK_DIR/log" UU_REMOTE_WORK_DIR="$WORK_DIR" UU_JOB_STATE_DIR="$WORK_DIR/jobs" \
  UU_CHECK_CLI="$WORK_DIR/check.sh" UU_UPDATE_CONFIG_FILE="$WORK_DIR/update.conf" \
  "$ROOT_DIR/job-runner.sh" run "$unit" 191 "$WORK_DIR/update-guest-not-checked.sh" >"$WORK_DIR/not-checked-output" 2>&1
grep -Fq 'Post-update status capture failed for 191: POST_UPDATE_CAPTURE_NOT_CHECKED' "$WORK_DIR/not-checked-output"
if grep -Fq 'Post-update status captured before lifecycle restore for 191.' "$WORK_DIR/not-checked-output"; then
  exit 1
fi
grep -Eq '^state=completed_with_warnings$' "$WORK_DIR/jobs/$unit.state"
grep -Fq 'POST_UPDATE_CAPTURE_NOT_CHECKED' "$WORK_DIR/jobs/$unit.state"

grep -Fq 'Continue after errors: enabled' "$ROOT_DIR/update.sh"
grep -Fq 'Continue after errors: disabled' "$ROOT_DIR/update.sh"
if grep -Fq 'work only on main host' "$ROOT_DIR/update.sh"; then
  exit 1
fi

echo 'post-update status refresh tests: PASS'
