#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2034,SC2317
# A cluster controller registers the remote node's result (record-remote) and
# must import it itself, after the node reservation is completed: the import is
# otherwise started only by the web UI, so a CLI cluster run left the node's
# record invalidated on the controller.  The import is skipped for the local
# node and when the hand-off could not be registered.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

awk '/^MARK_PACKAGE_DATA_INVALIDATED\(\) \{/{copy=1} /^CLEAR_PACKAGE_MUTATION_RESERVATIONS\(\) \{/{if(copy) exit} copy' \
  "$ROOT_DIR/update.sh" > "$WORK_DIR/functions.sh"
awk '/^UPDATE_HOST \(\) \{/{copy=1} copy{print} copy && /^}/ {exit}' \
  "$ROOT_DIR/update.sh" >> "$WORK_DIR/functions.sh"

cat > "$WORK_DIR/harness.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$1
WORK_DIR=$2
TARGET=$3          # local | remote
export LOCAL_FILES="$WORK_DIR/local"
export STATUS_MODEL_FILE="$WORK_DIR/status.json"
mkdir -p "$LOCAL_FILES/VMs"
: > "$LOCAL_FILES/product-metadata.sh"
JOB_LOG="$WORK_DIR/job-runner.log"
: > "$JOB_LOG"

# Mock job runner: logs each call; a reconcile call also records the node
# reservation state it finds, to prove the import runs after the completion.
cat > "$LOCAL_FILES/job-runner.sh" <<'RUNNER'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$WORK_DIR/job-runner.log"
if [[ "$1" == reconcile-remote ]]; then
  python3 - "$STATUS_MODEL_FILE" >> "$WORK_DIR/reconcile-state" <<'PY'
import json, sys
record = next(i for i in json.load(open(sys.argv[1]))["targets"] if i["id"] == "host:other")
print(record["package_mutation_in_progress"])
PY
fi
[[ "$1" == record-remote ]] && exit "${MOCK_RECORD_RC:-0}"
exit 0
RUNNER
chmod 750 "$LOCAL_FILES/job-runner.sh"
export WORK_DIR STATUS_MODEL_FILE

CONTROLLER_IP=10.9.9.1
REMOTE_IP=10.9.9.2
cat > "$STATUS_MODEL_FILE" <<'JSON'
{"schema_version":1,"targets":[
 {"id":"host:ctl","type":"host","node":"ctl","reachable":true,"check_status":"ok","updates":{"available":0},"last_check":"2026-01-01T00:00:00Z","package_checked_at":"2026-01-01T00:00:00Z","package_data_invalidated":false,"package_mutation_in_progress":false},
 {"id":"host:other","type":"host","node":"other","reachable":true,"check_status":"ok","updates":{"available":0},"last_check":"2026-01-01T00:00:00Z","package_checked_at":"2026-01-01T00:00:00Z","package_data_invalidated":false,"package_mutation_in_progress":false}
]}
JSON

declare -A PACKAGE_MUTATION_KEYS=()
declare -A PACKAGE_MUTATION_OPERATIONS=()
declare -a PACKAGE_MUTATION_TARGETS=()
UPDATE_FAILURE=false
SSH_PORT=22
WELCOME_SCREEN=false
UPDATE_WARNING_RC=10
SCRIPT_DIR="$WORK_DIR"
REMOTE_UPDATE_STATUS=""
USE_INTERNAL_TARGET_SELECTION=false

hostname() {
  if [[ "${1:-}" == -i ]]; then printf '%s\n' "$CONTROLLER_IP"; else printf 'ctl\n'; fi
}
# The finalize step (copies the node status into the workspace) is the only
# ssh call that mentions post-update-status.rc.
ssh() {
  [[ "$*" == *"post-update-status.rc"* ]] && return "${MOCK_FINALIZE_RC:-0}"
  return 0
}
scp() { return 0; }
EFFECTIVE_HEADLESS() { return 0; }

source "$ROOT_DIR/status-model.sh"
source "$WORK_DIR/functions.sh"
REQUIRE_PACKAGE_DATA_INVALIDATION() { return 0; }

if [[ "$TARGET" == local ]]; then
  HOST_NODE=ctl
  HOST=$CONTROLLER_IP
else
  HOST_NODE=other
  HOST=$REMOTE_IP
fi
if UPDATE_HOST "$HOST"; then rc=0; else rc=$?; fi
printf 'rc=%s failure=%s\n' "$rc" "$UPDATE_FAILURE" > "$WORK_DIR/result"
HARNESS
chmod 750 "$WORK_DIR/harness.sh"

run_case() {
  local name=$1 target=$2 record_rc=${3:-0} finalize_rc=${4:-0}
  rm -rf -- "$WORK_DIR/case-$name"
  mkdir -p -- "$WORK_DIR/case-$name"
  cp "$WORK_DIR/functions.sh" "$WORK_DIR/harness.sh" "$WORK_DIR/case-$name/"
  MOCK_RECORD_RC=$record_rc MOCK_FINALIZE_RC=$finalize_rc \
    bash "$WORK_DIR/case-$name/harness.sh" "$ROOT_DIR" "$WORK_DIR/case-$name" "$target" \
    > "$WORK_DIR/case-$name/output" 2>&1 || {
      cat "$WORK_DIR/case-$name/output" >&2
      return 1
    }
}

# Remote node, hand-off registered: the unit is registered, then imported once,
# and the node reservation was already completed when the import started.
run_case remote remote
case_dir="$WORK_DIR/case-remote"
unit=$(awk '$1 == "record-remote" {print $2}' "$case_dir/job-runner.log")
test -n "$unit"
test "$(grep -c '^reconcile-remote ' "$case_dir/job-runner.log")" -eq 1
grep -Fxq "reconcile-remote $unit" "$case_dir/job-runner.log"
test "$(awk '{print $1}' "$case_dir/job-runner.log" | sed -n '1p;2p' | tr '\n' ' ')" = 'record-remote reconcile-remote '
grep -Fxq False "$case_dir/reconcile-state"
grep -Fq 'rc=0 failure=false' "$case_dir/result"

# Local node: nothing is registered or imported.
run_case local local
test ! -s "$WORK_DIR/case-local/job-runner.log"

# Hand-off not registered (record-remote fails): no import, the run is a failure.
run_case record-failed remote 1
test "$(grep -c '^reconcile-remote ' "$WORK_DIR/case-record-failed/job-runner.log")" -eq 0
grep -Fq 'failure=true' "$WORK_DIR/case-record-failed/result"

# Finalize on the node fails: no registration, no import.
run_case finalize-failed remote 0 1
test ! -s "$WORK_DIR/case-finalize-failed/job-runner.log"
grep -Fq 'failure=true' "$WORK_DIR/case-finalize-failed/result"

printf '%s\n' 'cluster node hand-back reconcile: PASS'
