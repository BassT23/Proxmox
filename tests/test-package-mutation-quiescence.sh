#!/usr/bin/env bash
# Regression coverage for stale package-mutation markers and fail-closed
# controller/cluster reconciliation.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin" "$WORK_DIR/proc"

cat > "$WORK_DIR/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${SYSTEMCTL_MODE:-quiet}" in
  quiet)
    [[ "${1:-}" != show ]] || printf '%s\n' 'LoadState=loaded' 'ActiveState=inactive' 'SubState=dead' 'Result=success' 'MainPID=0'
    exit 0
    ;;
  active)
    if [[ "${1:-}" == show ]]; then
      printf '%s\n' 'LoadState=loaded' 'ActiveState=active' 'SubState=running' 'Result=success' 'MainPID=241'
    else
      printf '%s\n' 'ultimate-updater-update-host-node2.service loaded active running update'
    fi
    ;;
  failed)
    if [[ "${1:-}" == show ]]; then
      printf '%s\n' 'LoadState=loaded' 'ActiveState=failed' 'SubState=failed' 'Result=signal' 'MainPID=0'
    else
      printf '%s\n' 'ultimate-updater-update-host-node2.service loaded failed failed update'
    fi
    ;;
  malformed)
    if [[ "${1:-}" == show ]]; then
      printf '%s\n' 'LoadState=loaded' 'ActiveState=failed' 'SubState=failed' 'Result=signal' 'MainPID=241'
    else
      printf '%s\n' 'ultimate-updater-update-host-node2.service loaded failed failed update'
    fi
    ;;
  query-error) exit 1 ;;
  *) exit 2 ;;
esac
EOF
chmod 755 "$WORK_DIR/bin/systemctl"

run_quiescence_probe() {
  local mode="$1" proc_root="$2" completed_operation_id="${3:-}" cgroup_file="${4:-/proc/self/cgroup}"
  local runtime_operation_id="${5:-$completed_operation_id}"
  PATH="$WORK_DIR/bin:$PATH" SYSTEMCTL_MODE="$mode" \
    UU_PACKAGE_MUTATION_OPERATION_ID="$runtime_operation_id" \
    bash -c 'source "$1/status-model.sh"; STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT "$2" "$3" "$4"' \
    _ "$ROOT_DIR" "$proc_root" "$completed_operation_id" "$cgroup_file"
}

run_quiescence_probe quiet "$WORK_DIR/proc"
run_quiescence_probe failed "$WORK_DIR/proc"
if run_quiescence_probe active "$WORK_DIR/proc"; then
  echo 'active update unit was incorrectly treated as quiescent' >&2
  exit 1
fi
if run_quiescence_probe query-error "$WORK_DIR/proc"; then
  echo 'failed systemd query was incorrectly treated as quiescent' >&2
  exit 1
fi
if run_quiescence_probe malformed "$WORK_DIR/proc"; then
  echo 'incomplete systemd unit state was incorrectly treated as quiescent' >&2
  exit 1
fi

# The currently executing update unit remains active during its read-only
# post-check. Ignore only that exact unit when the persisted inactive
# reservation, inherited operation ID, and package-process scan all agree.
printf '0::/system.slice/ultimate-updater-update-host-node2.service\n' > "$WORK_DIR/current.cgroup"
run_quiescence_probe active "$WORK_DIR/proc" \
  uu-op-node2-20261206T102639169500811-1094409-2196 "$WORK_DIR/current.cgroup"
if run_quiescence_probe active "$WORK_DIR/proc" \
  uu-op-other-20261206T102639169500811-1094409-2196 "$WORK_DIR/current.cgroup" \
  uu-op-node2-20261206T102639169500811-1094409-2196; then
  echo 'active update unit with mismatched completed operation was ignored' >&2
  exit 1
fi
printf '0::/system.slice/ultimate-updater-update-host-node3.service\n' > "$WORK_DIR/current.cgroup"
if run_quiescence_probe active "$WORK_DIR/proc" \
  uu-op-node2-20261206T102639169500811-1094409-2196 "$WORK_DIR/current.cgroup"; then
  echo 'different active update unit was incorrectly ignored' >&2
  exit 1
fi

python3 - "$WORK_DIR/proc" <<'PY'
from pathlib import Path
import sys
proc = Path(sys.argv[1]) / "241"
proc.mkdir()
(proc / "comm").write_text("apt-get\n", encoding="utf-8")
(proc / "cmdline").write_bytes(b"apt-get\0upgrade\0")
(proc / "environ").write_bytes(b"")
PY
if run_quiescence_probe quiet "$WORK_DIR/proc"; then
  echo 'package-manager process was incorrectly treated as quiescent' >&2
  exit 1
fi
rm -rf -- "$WORK_DIR/proc/241"

# The streamed post-update check runs inside the same shell worker. Its
# operation marker is safe to ignore only when the status snapshot explicitly
# recorded that exact operation as inactive; arbitrary/mismatched workers must
# continue to block quiescence.
python3 - "$WORK_DIR/proc" <<'PY'
from pathlib import Path
import sys
proc = Path(sys.argv[1]) / "242"
proc.mkdir()
(proc / "comm").write_text("bash\n", encoding="utf-8")
(proc / "cmdline").write_bytes(b"bash\0-s\0")
(proc / "environ").write_bytes(b"UU_PACKAGE_MUTATION_OPERATION_ID=uu-op-node2-20261206T102639169500811-1094409-2196\0")
PY
if run_quiescence_probe quiet "$WORK_DIR/proc"; then
  echo 'streamed update worker without completed-operation proof was incorrectly ignored' >&2
  exit 1
fi
run_quiescence_probe quiet "$WORK_DIR/proc" \
  uu-op-node2-20261206T102639169500811-1094409-2196
if run_quiescence_probe quiet "$WORK_DIR/proc" uu-op-node2-20261206T102639169500811-1094409-other; then
  echo 'mismatched streamed operation was incorrectly treated as quiescent' >&2
  exit 1
fi
rm -rf -- "$WORK_DIR/proc/242"

write_stale_controller_status() {
  python3 - "$1" <<'PY'
import json
import sys
record = {
    "id": "host:node2", "type": "host", "node": "node2", "name": "node2",
    "transport": "local", "reachable": True, "check_status": "ok", "updater": "apt",
    "updates": {"available": 229}, "normal_updates": 171, "security_updates": 58,
    "security_split_supported": True, "last_check": "2026-12-06T13:37:34Z",
    "package_checked_at": "2026-12-06T03:04:10.418565Z",
    "package_data_invalidated": True,
    "package_data_invalidated_at": "2026-12-06T03:00:00Z",
    "package_mutation_generation": 4, "package_mutation_in_progress": True,
    "package_mutation_operation_id": "uu-op-node2-20261206T030000",
    "last_update": {"status": "unknown", "timestamp": None},
}
json.dump({"schema_version": 1, "targets": [record]}, open(sys.argv[1], "w", encoding="utf-8"))
PY
}

run_local_check() {
  local status_file="$1" record_file="$2" quiescent="$3"
  LOCAL_FILES="$WORK_DIR" STATUS_MODEL_FILE="$status_file" \
    STATUS_MODEL_RECORD_FILE="$record_file" STATUS_MODEL_PARTIAL=true \
    MOCK_QUIESCENT="$quiescent" bash -c '
      source "$1/status-model.sh"
      STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT() { [[ "$MOCK_QUIESCENT" == true ]]; }
      STATUS_MODEL_INIT
      STATUS_MODEL_CAPTURE_TARGET_GENERATION host:node2
      STATUS_MODEL_RECORD host:node2 host local true Debian apt 0 false ok "" "" \
        node2 node2 0 0 "" now false "$STATUS_MODEL_CHECK_GENERATION" \
        "$STATUS_MODEL_CHECK_STARTED_DURING_MUTATION" "$STATUS_MODEL_CHECK_OPERATION_ID"
      STATUS_MODEL_FINISH
    ' _ "$ROOT_DIR"
}

python3 - "$WORK_DIR/local-clear.json" <<'PY'
import json, sys
record = {
    "id": "host:node2", "type": "host", "node": "node2", "reachable": True,
    "check_status": "ok", "updater": "apt", "updates": {"available": 229},
    "normal_updates": 171, "security_updates": 58, "security_split_supported": True,
    "package_checked_at": "2026-12-06T03:04:10.418565Z",
    "package_data_invalidated": True,
    "package_data_invalidated_at": "2026-12-06T03:00:00Z",
    "package_mutation_generation": 4, "package_mutation_in_progress": True,
    "package_mutation_operation_id": "uu-op-node2-20261206T030000",
    "last_update": {"status": "unknown", "timestamp": None},
}
json.dump({"schema_version": 1, "targets": [record]}, open(sys.argv[1], "w", encoding="utf-8"))
PY
run_local_check "$WORK_DIR/local-clear.json" "$WORK_DIR/local-clear.records" true
python3 - "$WORK_DIR/local-clear.json" <<'PY'
import json, sys
record = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert record["updates"] == {"available": 0}, record
assert record["normal_updates"] == record["security_updates"] == 0, record
assert record["package_data_invalidated"] is False, record
assert record["package_mutation_in_progress"] is False, record
assert record["package_checked_at"] != "2026-12-06T03:04:10.418565Z", record
assert record.get("package_mutation_operation_id") in (None, ""), record
assert record["last_update"]["status"] == "unknown", record
assert record["package_mutation_quiescent"] is True, record
PY

# P1 reproducer: the controller has 233 historical updates and a valid stale
# mutation reservation; the completed worker's fresh check reports only the
# single security update independently confirmed from APT. The same worker is
# still alive for this read-only check, so quiescence may ignore only its
# matching, explicitly completed operation ID.
write_stale_controller_status "$WORK_DIR/p1-controller.json"
python3 - "$WORK_DIR/p1-controller.json" <<'PY'
import json, sys
path = sys.argv[1]
payload = json.load(open(path, encoding="utf-8"))
record = payload["targets"][0]
record.update({
    "updates": {"available": 233}, "normal_updates": 174, "security_updates": 59,
    "package_checked_at": "2026-12-05T15:40:30.247372Z",
    "package_data_invalidated": True,
    "package_data_invalidated_at": "2026-12-06T10:26:39.221799Z",
    "package_mutation_generation": 17,
    "package_mutation_in_progress": False,
    "package_mutation_operation_id": "uu-op-20261206T102639169500811-1094409-2196",
    "last_update": {"status": "success", "timestamp": "2026-12-06T10:30:58Z", "exit_code": 0},
})
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
LOCAL_FILES="$WORK_DIR" STATUS_MODEL_FILE="$WORK_DIR/p1-controller.json" \
  STATUS_MODEL_RECORD_FILE="$WORK_DIR/p1.records" STATUS_MODEL_PARTIAL=true \
  PACKAGE_DETAILS_JSON='[{"name":"libde265-0","old_version":"1.0.15-1+deb13u2","new_version":"1.1.3-0+deb13u1"}]' \
  bash -c '
    source "$1/status-model.sh"
    STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT() {
      [[ "${2:-}" == "uu-op-20261206T102639169500811-1094409-2196" ]]
    }
    STATUS_MODEL_INIT
    STATUS_MODEL_CAPTURE_TARGET_GENERATION host:node2
    [[ "$STATUS_MODEL_CHECK_STARTED_DURING_MUTATION" == false ]]
    [[ "$STATUS_MODEL_CHECK_COMPLETED_OPERATION_ID" == "uu-op-20261206T102639169500811-1094409-2196" ]]
    STATUS_MODEL_RECORD host:node2 host local true Debian apt 1 true updates_available "" "" \
      node2 node2 0 1 "" now false "$STATUS_MODEL_CHECK_GENERATION" \
      "$STATUS_MODEL_CHECK_STARTED_DURING_MUTATION" "$STATUS_MODEL_CHECK_OPERATION_ID" "$PACKAGE_DETAILS_JSON"
    STATUS_MODEL_FINISH
  ' _ "$ROOT_DIR"
python3 - "$WORK_DIR/p1-controller.json" <<'PY'
import json, sys
record = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert record["updates"] == {"available": 1}, record
assert record["normal_updates"] == 0 and record["security_updates"] == 1, record
assert record["packages"] == [{
    "name": "libde265-0", "old_version": "1.0.15-1+deb13u2",
    "new_version": "1.1.3-0+deb13u1",
}], record
assert record["package_data_invalidated"] is False, record
assert record["package_mutation_in_progress"] is False, record
assert record["package_checked_at"] != "2026-12-05T15:40:30.247372Z", record
assert record["package_mutation_quiescent"] is True, record
assert record["last_update"] == {
    "status": "success", "timestamp": "2026-12-06T10:30:58Z", "exit_code": 0,
}, record
PY

write_stale_controller_status "$WORK_DIR/local-deny.json"
if run_local_check "$WORK_DIR/local-deny.json" "$WORK_DIR/local-deny.records" false \
  2> "$WORK_DIR/local-deny.err"; then
  echo 'unverified local package result unexpectedly succeeded' >&2
  exit 1
else
  [[ "$?" -eq 3 ]]
fi
python3 - "$WORK_DIR/local-deny.json" <<'PY'
import json, sys
record = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert record["updates"] == {"available": 229}, record
assert record["package_data_invalidated"] is True, record
assert record["package_mutation_in_progress"] is True, record
assert record["check_status"] == "error", record
assert record["error"]["code"] == "PACKAGE_STATUS_REJECTED", record
assert record["last_update"]["status"] == "unknown", record
PY
grep -Fq 'PACKAGE_STATUS_REJECTED target=host:node2' "$WORK_DIR/local-deny.err"

write_stale_controller_status "$WORK_DIR/local-grace.json"
python3 - "$WORK_DIR/local-grace.json" <<'PY'
from datetime import datetime, timezone
import json, sys
path=sys.argv[1]
payload=json.load(open(path, encoding="utf-8"))
payload["targets"][0]["package_data_invalidated_at"] = datetime.now(timezone.utc).isoformat(
    timespec="microseconds"
).replace("+00:00", "Z")
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
if run_local_check "$WORK_DIR/local-grace.json" "$WORK_DIR/local-grace.records" true; then
  echo 'fresh result inside the mutation grace window unexpectedly succeeded' >&2
  exit 1
else
  [[ "$?" -eq 3 ]]
fi
python3 - "$WORK_DIR/local-grace.json" <<'PY'
import json, sys
record=json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert record["updates"] == {"available": 229}, record
assert record["package_data_invalidated"] is True, record
assert record["package_mutation_in_progress"] is True, record
PY

write_remote_artifact() {
  python3 - "$1" "$2" <<'PY'
from datetime import datetime, timedelta, timezone
import json, sys
path, quiescent = sys.argv[1:]
checked = (datetime.now(timezone.utc) + timedelta(seconds=2)).isoformat(timespec="microseconds").replace("+00:00", "Z")
record = {
    "id": "host:node2", "type": "host", "node": "node2", "name": "node2",
    "transport": "local", "reachable": True, "os": "Debian", "updater": "apt",
    "updates": {"available": 0}, "normal_updates": 0, "security_updates": 0,
    "security_split_supported": True, "reboot_required": False,
    "check_status": "ok", "last_check": checked, "package_checked_at": checked,
    "package_data_invalidated": False, "package_mutation_generation": 0,
    "package_mutation_in_progress": False,
    "package_mutation_quiescent": quiescent == "true",
    "package_mutation_quiescent_at": checked,
    "packages": [], "last_update": {"status": "unknown", "timestamp": None},
}
json.dump({"schema_version": 1, "targets": [record]}, open(path, "w", encoding="utf-8"))
PY
}

write_stale_controller_status "$WORK_DIR/remote-clear.json"
write_remote_artifact "$WORK_DIR/remote-clear.artifact.json" true
LOCAL_FILES="$WORK_DIR" STATUS_MODEL_FILE="$WORK_DIR/remote-clear.json" \
  STATUS_MODEL_RECORD_FILE="$WORK_DIR/remote-clear.records" STATUS_MODEL_PARTIAL=true \
  bash -c 'source "$1/status-model.sh"; STATUS_MODEL_INIT; STATUS_MODEL_IMPORT_FILE "$2" cluster-check; STATUS_MODEL_FINISH' \
  _ "$ROOT_DIR" "$WORK_DIR/remote-clear.artifact.json"
python3 - "$WORK_DIR/remote-clear.json" "$WORK_DIR/remote-clear.artifact.json" <<'PY'
import json, sys
result = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
source = json.load(open(sys.argv[2], encoding="utf-8"))["targets"][0]
assert result["updates"] == {"available": 0}, result
assert result["normal_updates"] == result["security_updates"] == 0, result
assert result["package_checked_at"] == source["package_checked_at"], result
assert result["package_data_invalidated"] is False, result
assert result["package_mutation_in_progress"] is False, result
assert "package_mutation_operation_id" not in result, result
assert result["last_update"]["status"] == "unknown", result
PY

write_stale_controller_status "$WORK_DIR/remote-active.json"
write_remote_artifact "$WORK_DIR/remote-active.artifact.json" false
LOCAL_FILES="$WORK_DIR" STATUS_MODEL_FILE="$WORK_DIR/remote-active.json" \
  STATUS_MODEL_RECORD_FILE="$WORK_DIR/remote-active.records" STATUS_MODEL_PARTIAL=true \
  bash -c 'source "$1/status-model.sh"; STATUS_MODEL_INIT; STATUS_MODEL_IMPORT_FILE "$2" cluster-check; STATUS_MODEL_FINISH' \
  _ "$ROOT_DIR" "$WORK_DIR/remote-active.artifact.json" || [[ "$?" -eq 3 ]]
python3 - "$WORK_DIR/remote-active.json" <<'PY'
import json, sys
record = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert record["updates"] == {"available": 229}, record
assert record["package_data_invalidated"] is True, record
assert record["package_mutation_in_progress"] is True, record
PY

write_stale_controller_status "$WORK_DIR/remote-race.json"
write_remote_artifact "$WORK_DIR/remote-race.artifact.json" true
LOCAL_FILES="$WORK_DIR" STATUS_MODEL_FILE="$WORK_DIR/remote-race.json" \
  STATUS_MODEL_RECORD_FILE="$WORK_DIR/remote-race.records" STATUS_MODEL_PARTIAL=true \
  bash -c '
    source "$1/status-model.sh"
    STATUS_MODEL_INIT
    python3 - "$STATUS_MODEL_FILE" <<"PY"
import json, sys
path=sys.argv[1]; payload=json.load(open(path, encoding="utf-8")); item=payload["targets"][0]
item["package_mutation_generation"] += 1
item["package_mutation_operation_id"] = "uu-op-node2-20261206T040000"
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
    STATUS_MODEL_IMPORT_FILE "$2" cluster-check
    STATUS_MODEL_FINISH
  ' _ "$ROOT_DIR" "$WORK_DIR/remote-race.artifact.json" || [[ "$?" -eq 3 ]]
python3 - "$WORK_DIR/remote-race.json" <<'PY'
import json, sys
record=json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert record["updates"] == {"available": 229}, record
assert record["package_data_invalidated"] is True, record
assert record["package_mutation_in_progress"] is True, record
assert record["package_mutation_generation"] == 5, record
assert record["package_mutation_operation_id"] == "uu-op-node2-20261206T040000", record
PY

echo 'package mutation quiescence and cluster handback tests: PASS'
