#!/usr/bin/env bash
# shellcheck disable=SC2016 # Assertions intentionally match literal remote shell source.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/controller" "$WORK_DIR/remote" "$WORK_DIR/bin" "$WORK_DIR/proc"
printf '0::/\n' > "$WORK_DIR/cgroup"

# The fixture has no active updater units. The real quiescence implementation
# still scans /proc; only systemd's read-only unit listing is isolated.
cat > "$WORK_DIR/bin/systemctl" <<'SH'
#!/bin/sh
case "${1:-}" in
  list-units)
    [ "${UU_TEST_SYSTEMCTL_FAIL:-false}" != true ] || exit 19
    exit 0
    ;;
  *) exit 1 ;;
esac
SH
chmod +x "$WORK_DIR/bin/systemctl"
export PATH="$WORK_DIR/bin:$PATH"

python3 - "$WORK_DIR/controller/status.json" <<'PY'
import json
import sys
from datetime import datetime, timedelta, timezone

path = sys.argv[1]
now = datetime.now(timezone.utc)
old_checked = (now - timedelta(days=1)).isoformat(timespec="microseconds").replace("+00:00", "Z")
invalidated_at = (now - timedelta(minutes=5)).isoformat(timespec="microseconds").replace("+00:00", "Z")
operation_id = "uu-op-20261206T102639169500811-1094409-2196"
packages = [
    {"name": f"historical-{index}", "old_version": "1", "new_version": "2"}
    for index in range(233)
]
payload = {
    "schema_version": 1,
    "generated_at": old_checked,
    "targets": [{
        "id": "host:node3", "type": "host", "node": "node3", "name": "node3",
        "transport": "ssh", "reachable": True, "updater": "apt",
        "updates": {"available": 233}, "normal_updates": 174,
        "security_updates": 59, "packages": packages,
        "check_status": "updates_available", "last_check": old_checked,
        "package_checked_at": old_checked, "package_data_invalidated": True,
        "package_data_invalidated_at": invalidated_at,
        "package_mutation_generation": 12, "package_mutation_in_progress": True,
        "package_mutation_operation_id": operation_id,
        "last_update": {"status": "completed", "timestamp": invalidated_at, "exit_code": 0},
    }],
}
with open(path, "w", encoding="utf-8") as output:
    json.dump(payload, output)
PY

export LOCAL_FILES="$WORK_DIR/controller"
export STATUS_MODEL_FILE="$WORK_DIR/controller/status.json"
export STATUS_MODEL_RECORD_FILE="$WORK_DIR/controller/status.records"
export STATUS_MODEL_GENERATION_FILE="$WORK_DIR/controller/status.records.generations"
export STATUS_MODEL_SCRIPT="$ROOT_DIR/status-model.sh"
source "$ROOT_DIR/status-model.sh"
STATUS_MODEL_INIT
eval "$(declare -f STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT | \
  sed '1s/STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT/STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT_REAL/')"
STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT() {
  STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT_REAL "$WORK_DIR/proc" "${2:-}" "$WORK_DIR/cgroup"
}

# This is the same process boundary and finalization order as the production
# SSH wrapper: the streamed check runs with deferred finish in a child Bash;
# only after it exits does the wrapper source status-model.sh and finalize the
# persisted records in its parent shell. No prebuilt remote handback JSON is
# used: the child calls the production STATUS_MODEL_CAPTURE/RECORD functions.
cat > "$WORK_DIR/remote/check-worker.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
source "$STATUS_MODEL_SCRIPT"
STATUS_MODEL_INIT
STATUS_MODEL_CAPTURE_TARGET_GENERATION "host:node3"
[[ "$STATUS_MODEL_CHECK_STARTED_DURING_MUTATION" == false ]]
[[ -z "$STATUS_MODEL_CHECK_OPERATION_ID" ]]
STATUS_MODEL_RECORD "host:node3" host ssh true Debian apt 1 false updates_available \
  "" "" node3 node3 0 1 "" now "" "" "" "" \
  '[{"name":"libde265-0","old_version":"1.0.15-1+deb13u2","new_version":"1.1.3-0+deb13u1"}]'
[[ "$STATUS_MODEL_HAS_HOST_RECORD" == true ]]
# check-updates.sh defers this epilogue when the remote wrapper owns finish.
if [[ "${UU_REMOTE_DEFER_STATUS_FINISH:-false}" != true ]]; then
  STATUS_MODEL_FINISH
fi
SH
chmod +x "$WORK_DIR/remote/check-worker.sh"

cat > "$WORK_DIR/remote/parent-wrapper.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
child_rc=0
UU_REMOTE_DEFER_STATUS_FINISH=true timeout 30 bash -s -- host < "$REMOTE_CHECK_SCRIPT" || child_rc=$?
printf 'REMOTE_CHECK_RETURN rc=%s\n' "$child_rc" >> "$REMOTE_DIAGNOSTICS"
[[ -s "$STATUS_MODEL_RECORD_FILE" ]]
cp -- "$STATUS_MODEL_RECORD_FILE" "${REMOTE_DIAGNOSTICS}.records"
# The child Bash variable STATUS_MODEL_HAS_HOST_RECORD does not exist here.
[[ "${STATUS_MODEL_HAS_HOST_RECORD:-false}" == false ]]
source "$STATUS_MODEL_SCRIPT"
printf 'FINISH_CONTEXT %s\n' "$(STATUS_MODEL_FINISH_CONTEXT "$STATUS_MODEL_RECORD_FILE")" >> "$REMOTE_DIAGNOSTICS"
eval "$(declare -f STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT | \
  sed '1s/STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT/STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT_REAL/')"
STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT() {
  STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT_REAL "$QUIESCENCE_PROC_ROOT" "${2:-}" "$QUIESCENCE_CGROUP_FILE"
}
finish_rc=0
STATUS_MODEL_FINISH >/dev/null 2>"$REMOTE_FINISH_ERRORS" || finish_rc=$?
printf 'STATUS_MODEL_FINISH_END rc=%s\n' "$finish_rc" >> "$REMOTE_DIAGNOSTICS"
exit "$finish_rc"
SH
chmod +x "$WORK_DIR/remote/parent-wrapper.sh"

REMOTE_CHECK_SCRIPT="$WORK_DIR/remote/check-worker.sh" \
REMOTE_DIAGNOSTICS="$WORK_DIR/remote/status-diagnostics" \
REMOTE_FINISH_ERRORS="$WORK_DIR/remote/status-finish.error" \
LOCAL_FILES="$WORK_DIR/remote" \
STATUS_MODEL_FILE="$WORK_DIR/remote/status.json" \
STATUS_MODEL_RECORD_FILE="$WORK_DIR/remote/status.records" \
STATUS_MODEL_GENERATION_FILE="$WORK_DIR/remote/status.records.generations" \
STATUS_MODEL_NODE=node3 STATUS_MODEL_SCRIPT="$ROOT_DIR/status-model.sh" \
QUIESCENCE_PROC_ROOT="$WORK_DIR/proc" QUIESCENCE_CGROUP_FILE="$WORK_DIR/cgroup" \
  bash "$WORK_DIR/remote/parent-wrapper.sh" || remote_rc=$?
remote_rc=${remote_rc:-0}

if [[ "$remote_rc" -ne 0 ]]; then
  echo "remote parent finalization failed (rc=$remote_rc); diagnostics:" >&2
  cat "$WORK_DIR/remote/status-finish.error" >&2 || true
  exit 1
fi
python3 - "$WORK_DIR/remote/status.json" <<'PY'
import json
import sys
item = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert item["updates"] == {"available": 1}, item
assert item["normal_updates"] == 0, item
assert item["security_updates"] == 1, item
assert item["package_mutation_quiescent"] is True, item
assert item["package_data_invalidated"] is False, item
assert "package_mutation_operation_id" not in item, item
PY
if ! grep -Fq 'STATUS_MODEL_QUIESCENCE executed=true host_record=true host_record_shell_hint=false result=proven fresh_package_count=1' \
  "$WORK_DIR/remote/status-finish.error"; then
  cat "$WORK_DIR/remote/status-diagnostics" >&2
  cat "$WORK_DIR/remote/status-diagnostics.records" >&2
  cat "$WORK_DIR/remote/status-finish.error" >&2
  exit 1
fi

# Import the generated remote artifact using the production controller path.
# This verifies that its quiescence proof resolves the old 233-update
# controller reservation without falsifying last_update.
STATUS_MODEL_RECORD_FILE="$WORK_DIR/controller/status.records" \
STATUS_MODEL_GENERATION_FILE="$WORK_DIR/controller/status.records.generations" \
  STATUS_MODEL_IMPORT_FILE "$WORK_DIR/remote/status.json" cluster-check
controller_rc=0
STATUS_MODEL_FINISH >/dev/null 2>"$WORK_DIR/controller/finish.error" || controller_rc=$?
if [[ "$controller_rc" -ne 0 ]]; then
  echo "controller rejected fresh remote status (rc=$controller_rc):" >&2
  cat "$WORK_DIR/controller/finish.error" >&2
  exit 1
fi
python3 - "$WORK_DIR/controller/status.json" <<'PY'
import json
import sys
item = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert item["updates"] == {"available": 1}, item
assert item["normal_updates"] == 0, item
assert item["security_updates"] == 1, item
assert item["package_data_invalidated"] is False, item
assert item["package_mutation_in_progress"] is False, item
assert item["package_checked_at"] != "2026-12-05T00:00:00Z", item
assert item["last_update"]["status"] == "completed", item
assert item["last_update"]["exit_code"] == 0, item
assert len(item["packages"]) == 1, item
assert item["packages"][0]["name"] == "libde265-0", item
PY

# The other finish-time shell value that must cross this boundary is the
# completed operation ID used to recognize the current update unit during its
# post-check. Capture it in the child's persisted record, then assert the
# parent finalizer passes that exact value to the quiescence probe.
operation_id=uu-op-20261206T102639169500811-1094409-2196
mkdir -p "$WORK_DIR/operation"
python3 - "$WORK_DIR/operation/status.json" "$operation_id" <<'PY'
import json
import sys
path, operation_id = sys.argv[1:]
json.dump({"schema_version": 1, "targets": [{
    "id": "host:node3", "type": "host", "node": "node3",
    "package_mutation_generation": 4, "package_mutation_in_progress": False,
    "package_mutation_operation_id": operation_id,
    "package_data_invalidated": False,
}]}, open(path, "w", encoding="utf-8"))
PY
STATUS_MODEL_FILE="$WORK_DIR/operation/status.json" \
STATUS_MODEL_RECORD_FILE="$WORK_DIR/operation/status.records" \
STATUS_MODEL_GENERATION_FILE="$WORK_DIR/operation/status.generations" \
STATUS_MODEL_SCRIPT="$ROOT_DIR/status-model.sh" LOCAL_FILES="$WORK_DIR/operation" \
UU_PACKAGE_MUTATION_OPERATION_ID="$operation_id" bash -c '
  set -euo pipefail
  source "$STATUS_MODEL_SCRIPT"
  STATUS_MODEL_INIT
  STATUS_MODEL_CAPTURE_TARGET_GENERATION "host:node3"
  [[ "$STATUS_MODEL_CHECK_COMPLETED_OPERATION_ID" == "$UU_PACKAGE_MUTATION_OPERATION_ID" ]]
  STATUS_MODEL_RECORD "host:node3" host ssh true Debian apt 1 false updates_available \
    "" "" node3 node3 0 1 "" now "" "" "" "" \
    "[{\"name\":\"libde265-0\",\"old_version\":\"1\",\"new_version\":\"2\"}]"
' _
operation_probe="$WORK_DIR/operation/probe"
STATUS_MODEL_FILE="$WORK_DIR/operation/status.json" \
STATUS_MODEL_RECORD_FILE="$WORK_DIR/operation/status.records" \
STATUS_MODEL_GENERATION_FILE="$WORK_DIR/operation/status.generations" \
STATUS_MODEL_SCRIPT="$ROOT_DIR/status-model.sh" LOCAL_FILES="$WORK_DIR/operation" \
UU_PACKAGE_MUTATION_OPERATION_ID="$operation_id" PROBE_FILE="$operation_probe" bash -c '
  set -euo pipefail
  source "$STATUS_MODEL_SCRIPT"
  STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT() {
    printf "%s\n" "${2:-}" > "$PROBE_FILE"
    return 0
  }
  STATUS_MODEL_FINISH >/dev/null 2>/dev/null
'
[[ "$(<"$operation_probe")" == "$operation_id" ]]

# A host record with a failed systemd query must retain the concrete reason in
# the finish diagnostics; a non-host-only run records that quiescence was
# intentionally skipped.
mkdir -p "$WORK_DIR/diagnostics"
STATUS_MODEL_FILE="$WORK_DIR/diagnostics/status.json" \
STATUS_MODEL_RECORD_FILE="$WORK_DIR/diagnostics/status.records" \
STATUS_MODEL_GENERATION_FILE="$WORK_DIR/diagnostics/status.generations" \
STATUS_MODEL_SCRIPT="$ROOT_DIR/status-model.sh" LOCAL_FILES="$WORK_DIR/diagnostics" \
QUIESCENCE_PROC_ROOT="$WORK_DIR/proc" QUIESCENCE_CGROUP_FILE="$WORK_DIR/cgroup" \
UU_TEST_SYSTEMCTL_FAIL=true FINISH_LOG="$WORK_DIR/diagnostics/finish.error" bash -c '
  set -euo pipefail
  source "$STATUS_MODEL_SCRIPT"
  eval "$(declare -f STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT | sed '\''1s/STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT/STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT_REAL/'\'')"
  STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT() {
    STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT_REAL "$QUIESCENCE_PROC_ROOT" "${2:-}" "$QUIESCENCE_CGROUP_FILE"
  }
  STATUS_MODEL_INIT
  STATUS_MODEL_CAPTURE_TARGET_GENERATION "host:node3"
  STATUS_MODEL_RECORD "host:node3" host ssh true Debian apt 1 false updates_available \
    "" "" node3 node3 0 1 "" now "" "" "" "" \
    "[{\"name\":\"libde265-0\",\"old_version\":\"1\",\"new_version\":\"2\"}]"
  STATUS_MODEL_FINISH >/dev/null 2>"$FINISH_LOG"
'
grep -Fq 'STATUS_MODEL_QUIESCENCE executed=true host_record=true host_record_shell_hint=true result=unproven fresh_package_count=1' \
  "$WORK_DIR/diagnostics/finish.error"
grep -Fq 'PACKAGE_MUTATION_QUIESCENCE_REJECTED reason=systemd_list_units_failed' \
  "$WORK_DIR/diagnostics/finish.error"

STATUS_MODEL_FILE="$WORK_DIR/diagnostics/guest-status.json" \
STATUS_MODEL_RECORD_FILE="$WORK_DIR/diagnostics/guest.records" \
STATUS_MODEL_GENERATION_FILE="$WORK_DIR/diagnostics/guest.generations" \
STATUS_MODEL_SCRIPT="$ROOT_DIR/status-model.sh" LOCAL_FILES="$WORK_DIR/diagnostics" \
FINISH_LOG="$WORK_DIR/diagnostics/guest-finish.error" \
  bash -c '
    set -euo pipefail
    source "$STATUS_MODEL_SCRIPT"
    STATUS_MODEL_INIT
    STATUS_MODEL_CAPTURE_TARGET_GENERATION 211
    STATUS_MODEL_RECORD 211 lxc pct true Debian apt 0 false ok "" "" node3 test-guest 0 0
    STATUS_MODEL_FINISH >/dev/null 2>"$FINISH_LOG"
  '
grep -Fq 'STATUS_MODEL_QUIESCENCE executed=false host_record=false host_record_shell_hint=false result=skipped fresh_package_count=none' \
  "$WORK_DIR/diagnostics/guest-finish.error"

# Keep the regression bound to the production command order in check-updates:
# the streamed worker defers finish, returns, and the parent invokes finish.
grep -Fq 'UU_REMOTE_DEFER_STATUS_FINISH=true' "$ROOT_DIR/check-updates.sh"
grep -Fq 'timeout '\''$remote_job_timeout'\'' bash -s -- host; remote_rc=\$?' "$ROOT_DIR/check-updates.sh"
grep -Fq '. '\''$remote_check_dir/status-model.sh'\''; STATUS_MODEL_FINISH' "$ROOT_DIR/check-updates.sh"

echo 'remote status finish process-boundary regression: PASS'
