#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "$0")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

new_case() {
  local unit="$2" dir="$WORK_DIR/$1" started
  started=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  mkdir -p "$dir/local" "$dir/jobs" "$dir/bin"
  cp "$ROOT_DIR/job-runner.sh" "$dir/local/job-runner.sh"
  cp "$ROOT_DIR/status-model.sh" "$dir/local/status-model.sh"
  chmod 755 "$dir/local/job-runner.sh"
  cat > "$dir/local/status.json" <<'JSON'
{"schema_version":1,"targets":[
  {"id":"host:node1","type":"host","node":"node1","transport":"local","name":"node1","check_status":"ok","reachable":true,"updates":{"available":4},"package_checked_at":"2026-12-01T00:00:00Z","package_data_invalidated":false,"package_mutation_generation":1,"package_mutation_in_progress":false,"last_update":{"status":"unknown","timestamp":null}},
  {"id":"901","type":"lxc","node":"node1","transport":"pct","name":"guest-901","check_status":"ok","reachable":true,"updates":{"available":2},"package_checked_at":"2026-12-01T00:00:00Z","package_data_invalidated":false,"package_mutation_generation":1,"package_mutation_in_progress":false,"last_update":{"status":"unknown","timestamp":null}},
  {"id":"902","type":"vm","node":"node1","transport":"qga","name":"guest-902","check_status":"ok","reachable":true,"updates":{"available":2},"package_checked_at":"2026-12-01T00:00:00Z","package_data_invalidated":false,"package_mutation_generation":1,"package_mutation_in_progress":false,"last_update":{"status":"unknown","timestamp":null}},
  {"id":"903","type":"vm","node":"node1","transport":"qga","name":"excluded-903","check_status":"ok","reachable":true,"updates":{"available":2},"package_checked_at":"2026-12-01T00:00:00Z","package_data_invalidated":false,"package_mutation_generation":1,"package_mutation_in_progress":false,"last_update":{"status":"unknown","timestamp":null}}
]}
JSON
  cat > "$dir/jobs/$unit.state" <<STATE
schema_version=1
unit=$unit
target=all-systems
state=running
started_at=$started
finished_at=
exit_code=
type=update
source=
interactive=false
STATE
  cat > "$dir/bin/systemctl" <<'SYSTEMCTL'
#!/usr/bin/env bash
exit 1
SYSTEMCTL
  cat > "$dir/bin/mail" <<'MAIL'
#!/usr/bin/env bash
cat >/dev/null
exit 0
MAIL
  chmod 755 "$dir/bin/mail"
  chmod 755 "$dir/bin/systemctl"
  cat > "$dir/update.sh" <<'UPDATE'
#!/usr/bin/env bash
set -euo pipefail
python3 - "$UU_STATUS_MODEL_FILE" "$SCENARIO" "$UU_UPDATE_RUN_ID" <<'PY'
import json
import sys
from datetime import datetime, timedelta, timezone

path, scenario, run_id = sys.argv[1:]
now = datetime.now(timezone.utc)
stamp = now.isoformat(timespec="seconds").replace("+00:00", "Z")
invalidated_at = (now - timedelta(seconds=2)).isoformat(timespec="seconds").replace("+00:00", "Z")
operation = "uu-op-20261216T120000000000000-9000-1111"
with open(path, encoding="utf-8") as source:
    payload = json.load(source)
targets = {item["id"]: item for item in payload["targets"]}

def record(target_id, status, invalidated=False, active=False, result_run=run_id, pending=2):
    target = targets[target_id]
    target["last_update"] = {
        "status": status, "timestamp": stamp,
        "exit_code": 10 if status in {"skipped", "unsupported"} else (1 if status == "failed" else 0),
        "pending_before": pending, "run_id": result_run,
    }
    if status in {"skipped", "unsupported"}:
        target["last_update"]["skip_reason"] = {
            "code": "NO_UPDATES_AVAILABLE" if status == "skipped" and pending == 0 else "UPDATE_SKIPPED",
            "message": "Fixture neutral result",
        }
    target["package_data_invalidated"] = invalidated
    target["package_data_invalidated_at"] = invalidated_at if invalidated else None
    target["package_mutation_generation"] = 2 if invalidated else 1
    target["package_mutation_in_progress"] = active
    target["package_mutation_operation_id"] = operation if invalidated else None
    if status == "skipped" and pending == 0:
        target["check_status"] = "ok"
        target["reachable"] = True
        target["updates"] = {"available": 0}
        target["package_checked_at"] = stamp
        target["last_check"] = stamp
        target["package_data_invalidated"] = False
        target["package_data_invalidated_at"] = None
        target["package_mutation_in_progress"] = False
        target["package_mutation_operation_id"] = None

if scenario == "host-then-guest-fails":
    record("host:node1", "success", invalidated=True)
    record("901", "failed")
elif scenario == "guest-then-later-fails":
    record("901", "success", invalidated=True)
    record("902", "failed", invalidated=True, active=True)
    record("903", "success", invalidated=True, result_run="ultimate-updater-update-independent-fixture")
elif scenario == "positive-warning":
    record("901", "success", invalidated=True)
elif scenario == "exit-zero":
    record("901", "success")
elif scenario == "noop-warning":
    record("901", "skipped", pending=0)
else:
    raise SystemExit("unexpected scenario")

with open(path, "w", encoding="utf-8") as output:
    json.dump(payload, output)
    output.write("\n")
PY
exit "$UPDATE_EXIT"
UPDATE
  chmod 755 "$dir/update.sh"
  cat > "$dir/check-cli" <<'CHECK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$CHECK_LOG"
python3 - "$UU_STATUS_MODEL_FILE" "$@" <<'PY'
import json
import sys
from datetime import datetime, timezone

path, *args = sys.argv[1:]
target = args[1] if args[:1] == ["check"] and len(args) > 1 else None
if args[:1] == ["check-node"] and len(args) > 1:
    target = f"host:{args[1]}"
with open(path, encoding="utf-8") as source:
    payload = json.load(source)
stamp = datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")
if target:
    record = next((item for item in payload["targets"] if item.get("id") == target), None)
    if record is None:
        raise SystemExit(3)
    record["package_data_invalidated"] = False
    record["package_mutation_in_progress"] = False
    record["package_checked_at"] = stamp
    record["last_check"] = stamp
    record["updates"] = {"available": 0}
elif args not in ( ["check"], ) and not (args[:1] == ["check-node"] and len(args) == 2):
    raise SystemExit(2)
with open(path, "w", encoding="utf-8") as output:
    json.dump(payload, output)
    output.write("\n")
PY
CHECK
  chmod 755 "$dir/check-cli"
  printf '%s\n' "$dir"
}

run_case() {
  local dir="$1" unit="$2" scenario="$3" exit_code="$4" expected_runner_rc="$5" rc=0
  : > "$dir/checks.log"
  set +e
  PATH="$dir/bin:$PATH" CHECK_LOG="$dir/checks.log" SCENARIO="$scenario" UPDATE_EXIT="$exit_code" \
    UU_JOB_STATE_DIR="$dir/jobs" UU_LOCAL_FILES="$dir/local" \
    UU_STATUS_MODEL_FILE="$dir/local/status.json" \
    UU_STATUS_MODEL_SCRIPT="$dir/local/status-model.sh" \
    UU_DEFER_NOTIFICATION=true \
    UU_CHECK_CLI="$dir/check-cli" \
    bash "$dir/local/job-runner.sh" run-global "$unit" "$dir/update.sh" >"$dir/output" 2>&1
  rc=$?
  set -e
  [[ "$rc" -eq "$expected_runner_rc" ]] || {
    cat "$dir/output" >&2
    cat "$dir/local/status.json" >&2
    return 1
  }
}

unit=ultimate-updater-update-all-systems-host-success-guest-failure
dir=$(new_case host-success-guest-failure "$unit")
run_case "$dir" "$unit" host-then-guest-fails 1 1
grep -Fxq 'state=failed' "$dir/jobs/$unit.state"
[[ "$(cat "$dir/checks.log")" == 'check-node node1' ]]
python3 - "$dir/local/status.json" "$unit" <<'PY'
import json
import sys
targets = {item["id"]: item for item in json.load(open(sys.argv[1], encoding="utf-8"))["targets"]}
assert targets["host:node1"]["last_update"]["run_id"] == sys.argv[2]
assert targets["host:node1"]["last_update"]["status"] == "success"
assert targets["host:node1"]["package_data_invalidated"] is False
assert targets["901"]["last_update"]["status"] == "failed"
PY

unit=ultimate-updater-update-all-systems-partial-failure
dir=$(new_case partial-failure "$unit")
run_case "$dir" "$unit" guest-then-later-fails 1 1
grep -Fxq 'state=failed' "$dir/jobs/$unit.state"
[[ "$(cat "$dir/checks.log")" == 'check 901' ]]
python3 - "$dir/local/status.json" "$unit" <<'PY'
import json
import sys
targets = {item["id"]: item for item in json.load(open(sys.argv[1], encoding="utf-8"))["targets"]}
assert targets["901"]["last_update"]["run_id"] == sys.argv[2]
assert targets["901"]["package_data_invalidated"] is False
assert targets["901"]["updates"]["available"] == 0
assert targets["902"]["package_mutation_in_progress"] is True
assert targets["903"]["package_data_invalidated"] is True
PY

unit=ultimate-updater-update-all-systems-positive-warning
dir=$(new_case positive-warning "$unit")
run_case "$dir" "$unit" positive-warning 10 0
grep -Fxq 'state=completed_with_warnings' "$dir/jobs/$unit.state"
[[ "$(cat "$dir/checks.log")" == 'check 901' ]]

unit=ultimate-updater-update-all-systems-neutral-warning
dir=$(new_case neutral-warning "$unit")
run_case "$dir" "$unit" noop-warning 10 10
grep -Fxq 'state=completed' "$dir/jobs/$unit.state"
[[ ! -s "$dir/checks.log" ]]

unit=ultimate-updater-update-all-systems-success
dir=$(new_case success "$unit")
run_case "$dir" "$unit" exit-zero 0 0
grep -Fxq 'state=completed' "$dir/jobs/$unit.state"
[[ "$(cat "$dir/checks.log")" == 'check' ]]

echo 'global update partial-result preservation tests: PASS'
