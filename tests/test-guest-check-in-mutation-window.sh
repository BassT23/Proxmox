#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

# The welcome-screen check that UPDATE_CONTAINER runs before the mutation
# reservation is completed is rejected by the status model with exit 3.  That
# is expected and must not turn a finished guest update into a failed result.
# A different check failure in the same window must still fail the update.
awk '/^# A guest check made inside the update|^# Check Updates for Welcome-Screen/{copy=1} /^UPDATE_REBOOT_STATUS_FRESH\(\) \{/{if(copy) exit} copy' \
  "$ROOT_DIR/update.sh" > "$WORK_DIR/update-check.sh"
grep -q '^UPDATE_CHECK () {' "$WORK_DIR/update-check.sh"

cat > "$WORK_DIR/check-updates.sh" <<'CHECK'
#!/usr/bin/env bash
# Stand-in for check-updates.sh -u ccontainer <id>: the real status model, one
# record, and the same exit mapping (a rejected merge is exit 1).
set -uo pipefail
source "$ROOT_DIR/status-model.sh"
STATUS_MODEL_INIT
STATUS_MODEL_CAPTURE_TARGET_GENERATION 100
if [[ "${CHECK_MODE:?}" == ok ]]; then
  STATUS_MODEL_RECORD 100 lxc pct true Debian apt 0 false ok "" "" \
    node1 guest-100 0 0 "" now false "$STATUS_MODEL_CHECK_GENERATION" \
    "$STATUS_MODEL_CHECK_STARTED_DURING_MUTATION" "$STATUS_MODEL_CHECK_OPERATION_ID"
else
  STATUS_MODEL_RECORD 100 lxc pct true Debian apt null null error CHECK_COMMAND_FAILED \
    "Could not read configuration for LXC 100" node1 guest-100
fi
STATUS_MODEL_FINISH || exit 1
[[ "$CHECK_MODE" == ok ]] || exit 1
CHECK
chmod 750 "$WORK_DIR/check-updates.sh"

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/usr/bin/env bash
set -uo pipefail
ROOT_DIR=$1
WORK_DIR=$2
CHECK_MODE=$3
export ROOT_DIR CHECK_MODE
LOCAL_FILES="$WORK_DIR/local"
mkdir -p "$LOCAL_FILES"
cp "$WORK_DIR/check-updates.sh" "$LOCAL_FILES/check-updates.sh"
export LOCAL_FILES
export STATUS_MODEL_NODE=node1
export STATUS_MODEL_FILE="$WORK_DIR/status.json"
export STATUS_MODEL_RECORD_FILE="$WORK_DIR/status.records"
export STATUS_MODEL_PARTIAL=true
source "$ROOT_DIR/status-model.sh"

python3 - "$STATUS_MODEL_FILE" <<'PY'
import json
import sys
record = {
    "id": "100", "type": "lxc", "node": "node1", "name": "guest-100", "transport": "pct",
    "reachable": True, "check_status": "ok", "updater": "apt",
    "updates": {"available": 3}, "normal_updates": 3, "security_updates": 0,
    "package_checked_at": "2026-12-06T03:04:10.418565Z",
    "package_data_invalidated": False, "package_mutation_generation": 0,
    "package_mutation_in_progress": False,
    "last_update": {"status": "unknown", "timestamp": None},
}
json.dump({"schema_version": 1, "targets": [record]}, open(sys.argv[1], "w", encoding="utf-8"))
PY

OPERATION_ID=uu-op-20261207T100000000000000-1234-5678
STATUS_MODEL_INVALIDATE_PACKAGE_DATA 100 lxc node1 "$OPERATION_ID"
declare -gA PACKAGE_MUTATION_OPERATIONS=()
PACKAGE_MUTATION_OPERATIONS["100|lxc|node1"]="$OPERATION_ID"

TEE_OUT="$WORK_DIR/check-output"
RECORDED=""
CAPTURE_UPDATE_PENDING_BEFORE() { :; }
RECORD_UPDATE_RESULT() { RECORDED="$2 $3"; return 0; }
HOST_UPDATE_TARGET_ID() { printf 'host:node1\n'; }
UPDATE_FAILURE=false
WELCOME_SCREEN=true
WILL_STOP=false
CHOST=""
CVM=""
CCONTAINER=true
CONTAINER=100
OR="" GN="" CL=""
LOCAL_FILES_CHECK="$LOCAL_FILES/check-updates.sh"

# shellcheck disable=SC1091
source "$WORK_DIR/update-check.sh"
# The production function tees into $LOCAL_FILES/check-output.
touch "$LOCAL_FILES/check-output"

UPDATE_CHECK > "$WORK_DIR/local/update-check.out" 2>&1
check_rc=$?
printf 'rc=%s recorded=%s failure=%s\n' "$check_rc" "$RECORDED" "$UPDATE_FAILURE"
HARNESS
chmod 750 "$WORK_DIR/harness.sh"

# Case 1: the in-window check is rejected (exit 3 inside the status model).
out=$("$WORK_DIR/harness.sh" "$ROOT_DIR" "$WORK_DIR" ok 2>"$WORK_DIR/case1.err") || {
  cat "$WORK_DIR/case1.err" >&2
  exit 1
}
if ! grep -Fq 'PACKAGE_STATUS_REJECTED' "$WORK_DIR/local/update-check.out"; then
  echo 'fixture did not reproduce the rejected in-window check' >&2
  cat "$WORK_DIR/local/update-check.out" "$WORK_DIR/case1.err" >&2
  exit 1
fi
if [[ "$out" != 'rc=0 recorded=success 0 failure=false' ]]; then
  echo "in-window rejection must not fail the update, got: $out" >&2
  exit 1
fi

# Case 2 (control): another check failure while the reservation is held still fails.
rm -rf -- "$WORK_DIR/local" "$WORK_DIR/status.json" "$WORK_DIR/status.json.lock"
out=$("$WORK_DIR/harness.sh" "$ROOT_DIR" "$WORK_DIR" broken 2>"$WORK_DIR/case2.err") || {
  cat "$WORK_DIR/case2.err" >&2
  exit 1
}
if [[ "$out" != 'rc=1 recorded=failed 1 failure=true' ]]; then
  echo "a real check failure must still fail the update, got: $out" >&2
  exit 1
fi

echo 'guest check inside the mutation window tests: PASS'
