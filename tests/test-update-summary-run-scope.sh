#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

python3 - "$WORK_DIR/baseline.json" "$WORK_DIR/status.json" "$WORK_DIR/started-at" <<'PY'
import json
import sys
from datetime import datetime, timedelta, timezone

baseline_path, status_path, started_path = sys.argv[1:]
now = datetime.now(timezone.utc).replace(microsecond=0)
started = now - timedelta(seconds=1)
checked = started - timedelta(seconds=1)
stale = now - timedelta(days=2)

def observation(target_id, target_type, node, count, checked_at=checked, **extra):
    row = {
        "id": target_id, "type": target_type, "node": node,
        "reachable": True, "check_status": "updates_available" if count else "ok",
        "updates": {"available": count},
        "last_check": checked_at.isoformat().replace("+00:00", "Z"),
        "package_checked_at": checked_at.isoformat().replace("+00:00", "Z"),
        "package_data_invalidated": False,
        "package_mutation_in_progress": False,
    }
    row.update(extra)
    return row

def current(target_id, target_type, node, pending="absent", stamp=now,
            run_id="ultimate-updater-update-fixture-1"):
    result = {"status": "success", "timestamp": stamp.isoformat().replace("+00:00", "Z"), "exit_code": 0}
    if run_id is not None:
        result["run_id"] = run_id
    if pending != "absent":
        result["pending_before"] = pending
    return {
        "id": target_id, "type": target_type, "node": node,
        "check_status": "ok", "reachable": True, "updates": {"available": 0},
        "last_update": result,
    }

baseline = [
    observation("guest:201", "lxc", "node2", 5),
    observation("external:e2e-ext", "external", None, 1),
    observation("guest:202", "lxc", "node1", 0),
    observation("guest:203", "lxc", "node1", 9, stale),
    observation("guest:204", "lxc", "node1", 8, package_data_invalidated=True),
    observation("guest:205", "lxc", "node3", 7),
    observation("guest:206", "vm", "node1", 6),
    observation("guest:207", "lxc", "node1", 4),
    observation("guest:209", "lxc", "node1", 3),
]
current_rows = [
    current("guest:201", "lxc", "node2"),
    current("external:e2e-ext", "external", None),
    current("guest:202", "lxc", "node1"),
    current("guest:203", "lxc", "node1"),
    current("guest:204", "lxc", "node1"),
    current("guest:205", "lxc", "node2"),
    current("guest:206", "lxc", "node1"),
    current("guest:207", "lxc", "node1", 99),
    current("guest:208", "lxc", "node1", run_id="ultimate-updater-update-other-job-2"),
    current("guest:209", "lxc", "node1", stamp=now + timedelta(hours=1)),
    {"id": "host:old", "type": "host", "node": "old", "name": "old",
     "check_status": "ok", "reachable": True, "updates": {"available": 0},
     "last_update": {"status": "success", "timestamp": "2026-09-23T11:00:00Z",
                     "exit_code": 0, "pending_before": 5}},
]
for path, payload in ((baseline_path, {"schema_version": 1, "targets": baseline}),
                      (status_path, {"schema_version": 1, "targets": current_rows})):
    with open(path, "w", encoding="utf-8") as output:
        json.dump(payload, output)
with open(started_path, "w", encoding="ascii") as output:
    output.write(started.isoformat().replace("+00:00", "Z"))
PY

RUN_STARTED_AT=$(<"$WORK_DIR/started-at")
RUN_ID=ultimate-updater-update-fixture-1

LOCAL_FILES="$WORK_DIR" STATUS_MODEL_FILE="$WORK_DIR/status.json" \
  bash -c 'source "$1"; STATUS_MODEL_APPLY_PRE_UPDATE_COUNTS "$2" "$3" "$4"' \
  _ "$ROOT_DIR/status-model.sh" "$WORK_DIR/baseline.json" "$RUN_STARTED_AT" "$RUN_ID"

python3 - "$WORK_DIR/status.json" <<'PY'
import json
import sys

targets = {item["id"]: item for item in json.load(open(sys.argv[1], encoding="utf-8"))["targets"]}
assert targets["guest:201"]["last_update"]["pending_before"] == 5, targets["guest:201"]
assert targets["external:e2e-ext"]["last_update"]["pending_before"] == 1, targets["external:e2e-ext"]
assert targets["guest:202"]["last_update"]["pending_before"] == 0, targets["guest:202"]
assert targets["host:old"]["last_update"]["pending_before"] == 5
for target_id in ("guest:203", "guest:204", "guest:205", "guest:206"):
    assert "pending_before" not in targets[target_id]["last_update"], target_id
# A pre-existing explicit baseline is immutable; run-scoped recovery only fills
# a missing field and must not rewrite the event timestamp.
assert targets["guest:207"]["last_update"]["pending_before"] == 99
assert targets["guest:207"]["last_update"]["timestamp"]
assert "pending_before" not in targets["guest:208"]["last_update"], targets["guest:208"]
assert "pending_before" not in targets["guest:209"]["last_update"], targets["guest:209"]
PY

cp -- "$WORK_DIR/status.json" "$WORK_DIR/writer-status.json"
LOCAL_FILES="$WORK_DIR" STATUS_MODEL_FILE="$WORK_DIR/writer-status.json" UU_UPDATE_RUN_ID="$RUN_ID" \
  bash -c 'source "$1"; STATUS_MODEL_UPDATE_RESULT "guest:201" completed 0 "" "" "" 5' \
  _ "$ROOT_DIR/status-model.sh"
python3 - "$WORK_DIR/writer-status.json" "$RUN_ID" <<'PY'
import json
import sys

targets = {item["id"]: item for item in json.load(open(sys.argv[1], encoding="utf-8"))["targets"]}
assert targets["guest:201"]["last_update"]["run_id"] == sys.argv[2]
PY

LOCAL_FILES="$WORK_DIR" bash -c \
  'source "$1"; STATUS_MODEL_RENDER_NOTIFICATION "$2" update "" "" "$3"' \
  _ "$ROOT_DIR/status-model.sh" "$WORK_DIR/status.json" "$RUN_STARTED_AT" >"$WORK_DIR/current.txt"

grep -Fq 'updated' "$WORK_DIR/current.txt"
grep -Fq 'e2e-ext' "$WORK_DIR/current.txt"
grep -Fq 'Successfully updated' "$WORK_DIR/current.txt"
grep -Fq 'Up to date' "$WORK_DIR/current.txt"
grep -Fq 'old' "$WORK_DIR/current.txt"
grep -Fq 'Result unavailable' "$WORK_DIR/current.txt"
if grep -A1 -F 'old' "$WORK_DIR/current.txt" | grep -Fq 'Successfully updated'; then
  echo 'historical result was rendered as current work' >&2
  exit 1
fi

cat >"$WORK_DIR/legacy.json" <<'JSON'
{"targets":[{"id":"guest:legacy","type":"lxc","name":"legacy","check_status":"ok","reachable":true,"updates":{"available":0},"last_update":{"status":"success","timestamp":"2026-09-25T16:00:04Z","exit_code":0}}]}
JSON
LOCAL_FILES="$WORK_DIR" bash -c \
  'source "$1"; STATUS_MODEL_RENDER_NOTIFICATION "$2" update "" "" "$3"' \
  _ "$ROOT_DIR/status-model.sh" "$WORK_DIR/legacy.json" "$RUN_STARTED_AT" | grep -Fq 'Result unavailable'

echo 'update summary run-scope regression: PASS'
