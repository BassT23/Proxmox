#!/usr/bin/env bash
# End-to-end fixture for remote cluster-host status handback.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
REMOTE_NODE2="/tmp/ultimate-updater-update-node-${BASHPID}-410-2"
REMOTE_NODE3="/tmp/ultimate-updater-update-node-${BASHPID}-410-3"
REMOTE_GUEST="/tmp/ultimate-updater-update-node-${BASHPID}-410-4"
trap 'rm -rf -- "$WORK_DIR" "$REMOTE_NODE2" "$REMOTE_NODE3" "$REMOTE_GUEST"' EXIT
mkdir -p "$WORK_DIR/jobs/remote" "$WORK_DIR/workers" "$WORK_DIR/bin"

cat > "$WORK_DIR/corosync.conf" <<'EOF'
node {
  name: node1
  ring0_addr: 127.0.0.1
}
node {
  name: node2
  ring0_addr: 127.0.0.2
}
node {
  name: node3
  ring0_addr: 127.0.0.3
}
EOF

python3 - "$WORK_DIR/status.json" <<'PY'
import json
import sys
def host(node, normal, security):
    return {
        "id": f"host:{node}", "type": "host", "node": node, "reachable": True,
        "check_status": "ok", "updater": "apt",
        "updates": {"available": normal + security}, "normal_updates": normal,
        "security_updates": security, "security_split_supported": True,
        "package_checked_at": "2026-12-06T08:00:00Z",
        "package_data_invalidated": True,
        "package_data_invalidated_at": "2026-12-06T09:00:00Z",
        "package_mutation_generation": 4, "package_mutation_in_progress": True,
        "package_mutation_operation_id": f"uu-op-cluster-{node}-20261206T100000",
        "last_update": {"status": "running", "pending_before": 5},
    }
json.dump({"schema_version": 1, "targets": [
    {"id": "host:node1", "type": "host", "node": "node1", "updates": {"available": 0}},
    host("node2", 171, 58), host("node3", 174, 59),
]}, open(sys.argv[1], "w", encoding="utf-8"))
PY

cat > "$WORK_DIR/bin/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
command=${!#}
printf '%s\n' "$command" >> "$SSH_LOG"
bash -c "$command"
EOF
chmod 755 "$WORK_DIR/bin/ssh"
cat > "$WORK_DIR/bin/logger" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${!#}" >> "$LOGGER_LOG"
EOF
chmod 755 "$WORK_DIR/bin/logger"

cat > "$WORK_DIR/check-cli" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == status-import && ( $# -eq 2 || $# -eq 3 ) ]] || exit 2
context="${3:-}"
STATUS_MODEL_FILE="$UU_STATUS_MODEL_FILE" \
STATUS_MODEL_RECORD_FILE="$UU_LOCAL_FILES/.status-import.$$" \
STATUS_MODEL_GENERATION_FILE="$UU_LOCAL_FILES/.status-import.$$.generations" \
STATUS_MODEL_PARTIAL=true LOCAL_FILES="$UU_LOCAL_FILES" \
  bash -c 'source "$1/status-model.sh"; STATUS_MODEL_INIT; STATUS_MODEL_IMPORT_FILE "$2" "$3"; STATUS_MODEL_FINISH' \
  _ "$UU_ROOT" "$2" "$context"
EOF
chmod 755 "$WORK_DIR/check-cli"

write_remote_fixture() {
  local node="$1" mode="$2" index workspace unit operation_id
  if [[ "$node" == node2 ]]; then index=2; workspace=$REMOTE_NODE2; else index=3; workspace=$REMOTE_NODE3; fi
  operation_id="uu-op-cluster-${node}-20261206T100000"
  [[ "$mode" != p1-single-security ]] || operation_id="uu-op-20261206T102639169500811-1094409-2196"
  unit="ultimate-updater-update-host-${node}-fixture"
  mkdir -p "$workspace"
  cat > "$WORK_DIR/jobs/remote/$unit.ref" <<EOF
schema_version=1
unit=$unit
target=node-$node
owner_node=$node
owner_host=127.0.0.$index
port=22
registered_at=2026-12-06T10:00:00Z
status_refresh=pending
workspace=$workspace
operation_id=$operation_id
EOF
  if [[ "$mode" == legacy-ref ]]; then
    sed -i '/^operation_id=/d' "$WORK_DIR/jobs/remote/$unit.ref"
  fi
  cat > "$WORK_DIR/workers/$unit.state" <<EOF
schema_version=1
unit=$unit
target=host
state=completed
started_at=2026-12-06T10:00:00Z
finished_at=2026-12-06T10:05:00Z
exit_code=0
type=update
operation_id=$operation_id
message=
source=webui
guest_job_id=
interactive=false
EOF
  printf '0\n' > "$workspace/post-update-status.rc"
  python3 - "$workspace/status.json" "$node" "$mode" <<'PY'
import json
import sys
path, node, mode = sys.argv[1:]
record = {
    "id": f"host:{node}", "type": "host", "node": node, "reachable": True,
    "os": "Debian", "updater": "apt", "check_status": "ok", "updates": {"available": 0},
    "normal_updates": 0, "security_updates": 0, "security_split_supported": True,
    "reboot_required": True, "package_checked_at": "2026-12-06T10:04:00Z",
    "package_mutation_generation": 9, "package_mutation_in_progress": mode == "active",
    "package_data_invalidated": False,
    "last_update": {"status": "success", "timestamp": "2026-12-06T10:04:00Z",
                    "exit_code": 0, "pending_before": 5},
}
if mode == "p1-single-security":
    record.update({
        "updates": {"available": 1}, "normal_updates": 0, "security_updates": 1,
        "package_checked_at": "2026-12-06T10:27:00Z",
        "package_mutation_operation_id": "uu-op-20261206T102639169500811-1094409-2196",
        "package_mutation_quiescent": False,
        "package_mutation_quiescent_at": "2026-12-06T10:27:00Z",
        "packages": [{"name": "libde265-0", "old_version": "1.0.15-1+deb13u2",
                      "new_version": "1.1.3-0+deb13u1"}],
    })
if mode == "wrong-operation":
    record["package_mutation_operation_id"] = "uu-op-other-node3-20261206T100000"
elif mode == "stale-operation":
    record["package_mutation_operation_id"] = "uu-op-cluster-node3-20261206T100000"
    record["package_checked_at"] = "2026-12-06T09:59:00Z"
json.dump({"schema_version": 1, "targets": [record]}, open(path, "w", encoding="utf-8"))
PY
  printf '%s\n' "$unit"
}

export PATH="$WORK_DIR/bin:$PATH"
export SSH_LOG="$WORK_DIR/ssh.log"
export LOGGER_LOG="$WORK_DIR/logger.log"
export UU_ROOT="$ROOT_DIR"
export UU_JOB_STATE_DIR="$WORK_DIR/jobs"
export UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/workers"
export UU_LOCAL_FILES="$WORK_DIR"
export UU_CHECK_CLI="$WORK_DIR/check-cli"
export UU_STATUS_MODEL_FILE="$WORK_DIR/status.json"
export UU_STATUS_MODEL_SCRIPT="$ROOT_DIR/status-model.sh"
export UU_CLUSTER_TARGET_FILE="$ROOT_DIR/cluster-target.sh"
export UU_COROSYNC_CONFIG_FILE="$WORK_DIR/corosync.conf"
export UU_CLUSTER_LOCAL_NODE=node1
export UU_CLUSTER_RESOURCES_JSON='[{"type":"lxc","vmid":191,"node":"node2"}]'

assert_imported() {
  local node="$1"
  python3 - "$WORK_DIR/status.json" "$node" <<'PY'
import json
import sys
path, node = sys.argv[1:]
payload = json.load(open(path, encoding="utf-8"))
matches = [item for item in payload["targets"] if item.get("id") == f"host:{node}"]
assert len(matches) == 1, matches
item = matches[0]
assert item["type"] == "host" and item["node"] == node, item
assert item["updates"] == {"available": 0}, item
assert item["normal_updates"] == 0 and item["security_updates"] == 0, item
assert item["reboot_required"] is True, item
assert item["package_data_invalidated"] is False, item
assert item["package_mutation_in_progress"] is False, item
assert item["package_mutation_generation"] == 4, item
assert item["last_update"]["status"] == "success", item
assert item["last_update"]["timestamp"] == "2026-12-06T10:05:00Z", item
PY
}

# Both cluster members map the worker's local target=host to the canonical
# reference node target before import and finish their matching reservation.
for node in node2 node3; do
  fixture_mode=success
  [[ "$node" != node3 ]] || fixture_mode=legacy-ref
  unit=$(write_remote_fixture "$node" "$fixture_mode")
  "$ROOT_DIR/job-runner.sh" reconcile-remote "$unit" > "$WORK_DIR/$node.result"
  grep -Fq "$unit"$'\tnode-'"${node}"$'\tcompleted' "$WORK_DIR/$node.result"
  grep -Fxq 'status_refresh=done' "$WORK_DIR/jobs/remote/$unit.ref"
  assert_imported "$node"
done

# P1 reproducer: the controller retained 233 old updates despite a current
# remote artifact with exactly one security update, a matching operation ID,
# and an explicit inactive mutation state. The artifact includes a false
# quiescence bit because the worker may still be alive for its read-only
# post-check; the exact operation handback remains sufficient and scoped.
python3 - "$WORK_DIR/status.json" <<'PY'
import json, sys
path=sys.argv[1]
payload=json.load(open(path, encoding="utf-8"))
record=next(item for item in payload["targets"] if item.get("id") == "host:node2")
record.update({
    "updates": {"available": 229}, "normal_updates": 171, "security_updates": 58,
    "package_checked_at": "2026-12-06T03:04:10.418565Z",
    "package_data_invalidated": True,
    "package_data_invalidated_at": "2026-12-06T10:26:39.221799Z",
    "package_mutation_generation": 17, "package_mutation_in_progress": True,
    "package_mutation_operation_id": "uu-op-20261206T102639169500811-1094409-2196",
    "last_update": {"status": "unknown", "timestamp": None},
})
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
p1_unit=$(write_remote_fixture node2 p1-single-security)
"$ROOT_DIR/job-runner.sh" reconcile-remote "$p1_unit" > "$WORK_DIR/p1.result" 2> "$WORK_DIR/p1.log"
grep -Fxq 'status_refresh=done' "$WORK_DIR/jobs/remote/$p1_unit.ref"
grep -Fq 'REMOTE_PACKAGE_STATUS_IMPORTED target=host:node2 available=1 normal=0 security=1 package_checked_at=2026-12-06T10:27:00Z invalidated=false mutation=false quiescent=false details=1' \
  "$LOGGER_LOG"
python3 - "$WORK_DIR/status.json" <<'PY'
import json, sys
record=next(item for item in json.load(open(sys.argv[1], encoding="utf-8"))["targets"]
            if item.get("id") == "host:node2")
assert record["updates"] == {"available": 1}, record
assert record["normal_updates"] == 0 and record["security_updates"] == 1, record
assert record["packages"] == [{"name": "libde265-0",
    "old_version": "1.0.15-1+deb13u2", "new_version": "1.1.3-0+deb13u1"}], record
assert record["package_checked_at"] == "2026-12-06T10:27:00Z", record
assert record["package_data_invalidated"] is False, record
assert record["package_mutation_in_progress"] is False, record
assert record["last_update"]["status"] == "success", record
PY

# An active worker mutation cannot clear the controller marker or destroy the
# workspace. A later fresh inactive post-update artifact completes the handback.
python3 - "$WORK_DIR/status.json" <<'PY'
import json
import sys
path = sys.argv[1]
payload = json.load(open(path, encoding="utf-8"))
item = next(x for x in payload["targets"] if x.get("id") == "host:node3")
item.update({
    "updates": {"available": 233}, "normal_updates": 174, "security_updates": 59,
    "package_checked_at": "2026-12-06T08:00:00Z",
    "package_data_invalidated": True,
    "package_data_invalidated_at": "2026-12-06T09:00:00Z",
    "package_mutation_in_progress": True,
    "package_mutation_operation_id": "uu-op-cluster-node3-20261206T100000",
    "last_update": {"status": "running", "pending_before": 5},
})
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
active_unit=$(write_remote_fixture node3 active)
"$ROOT_DIR/job-runner.sh" reconcile-remote "$active_unit" > "$WORK_DIR/active.log" 2>&1
grep -Fq 'Remote post-update status refresh failed for node-node3' "$WORK_DIR/active.log"
grep -Fxq 'status_refresh=pending' "$WORK_DIR/jobs/remote/$active_unit.ref"
test -d "$REMOTE_NODE3"
python3 - "$WORK_DIR/status.json" <<'PY'
import json
import sys
item = next(x for x in json.load(open(sys.argv[1], encoding="utf-8"))["targets"] if x.get("id") == "host:node3")
assert item["updates"] == {"available": 233}, item
assert item["package_data_invalidated"] is True and item["package_mutation_in_progress"] is True, item
assert item["last_update"]["status"] == "running", item
PY

# A superficially valid worker result carrying a different operation ID is
# rejected before import; the stale controller package fields remain intact.
write_remote_fixture node3 wrong-operation >/dev/null
"$ROOT_DIR/job-runner.sh" reconcile-remote "$active_unit" > "$WORK_DIR/wrong-operation.log" 2>&1
grep -Fq 'Remote post-update status refresh failed for node-node3' "$WORK_DIR/wrong-operation.log"
if ! grep -Fq 'REMOTE_PACKAGE_STATUS_HANDOFF_REJECTED target=host:node3 reason=identity_operation_or_freshness_provenance' \
  "$LOGGER_LOG"; then
  cat "$LOGGER_LOG" >&2
  exit 1
fi
grep -Fxq 'status_refresh=pending' "$WORK_DIR/jobs/remote/$active_unit.ref"
python3 - "$WORK_DIR/status.json" <<'PY'
import json
import sys
item = next(x for x in json.load(open(sys.argv[1], encoding="utf-8"))["targets"] if x.get("id") == "host:node3")
assert item["updates"] == {"available": 233}, item
assert item["package_data_invalidated"] is True and item["package_mutation_in_progress"] is True, item
PY

# Even the matching operation ID is insufficient if the package observation
# predates the remote worker run.
write_remote_fixture node3 stale-operation >/dev/null
"$ROOT_DIR/job-runner.sh" reconcile-remote "$active_unit" > "$WORK_DIR/stale-operation.log" 2>&1
grep -Fq 'Remote post-update status refresh failed for node-node3' "$WORK_DIR/stale-operation.log"
grep -Fxq 'status_refresh=pending' "$WORK_DIR/jobs/remote/$active_unit.ref"
python3 - "$WORK_DIR/status.json" <<'PY'
import json
import sys
item = next(x for x in json.load(open(sys.argv[1], encoding="utf-8"))["targets"] if x.get("id") == "host:node3")
assert item["updates"] == {"available": 233}, item
assert item["package_data_invalidated"] is True and item["package_mutation_in_progress"] is True, item
PY

# A fresh worker result cannot complete a different controller reservation.
python3 - "$WORK_DIR/status.json" <<'PY'
import json
import sys
path = sys.argv[1]
payload = json.load(open(path, encoding="utf-8"))
item = next(x for x in payload["targets"] if x.get("id") == "host:node3")
item["package_mutation_operation_id"] = "uu-op-controller-node3-20261206T100001"
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
write_remote_fixture node3 success >/dev/null
"$ROOT_DIR/job-runner.sh" reconcile-remote "$active_unit" > "$WORK_DIR/controller-operation-mismatch.log" 2>&1
grep -Fq 'Remote post-update status refresh failed for node-node3' "$WORK_DIR/controller-operation-mismatch.log"
grep -Fxq 'status_refresh=pending' "$WORK_DIR/jobs/remote/$active_unit.ref"
test -d "$REMOTE_NODE3"
python3 - "$WORK_DIR/status.json" <<'PY'
import json
import sys
item = next(x for x in json.load(open(sys.argv[1], encoding="utf-8"))["targets"] if x.get("id") == "host:node3")
assert item["updates"] == {"available": 233}, item
assert item["package_mutation_in_progress"] is True, item
assert item["package_mutation_operation_id"] == "uu-op-controller-node3-20261206T100001", item
PY

python3 - "$WORK_DIR/status.json" <<'PY'
import json
import sys
path = sys.argv[1]
payload = json.load(open(path, encoding="utf-8"))
item = next(x for x in payload["targets"] if x.get("id") == "host:node3")
item["package_mutation_operation_id"] = "uu-op-cluster-node3-20261206T100000"
json.dump(payload, open(path, "w", encoding="utf-8"))
PY
write_remote_fixture node3 success >/dev/null
"$ROOT_DIR/job-runner.sh" reconcile-remote "$active_unit" >/dev/null
grep -Fxq 'status_refresh=done' "$WORK_DIR/jobs/remote/$active_unit.ref"
test ! -e "$REMOTE_NODE3"
assert_imported node3

# Prove the node-target completion is carried into host:<node>, not dropped by
# the former numeric-only last_update synchronizer.
python3 - "$WORK_DIR/status.json" <<'PY'
import json
import sys
payload = json.load(open(sys.argv[1], encoding="utf-8"))
node1 = next(item for item in payload["targets"] if item.get("id") == "host:node1")
assert node1["updates"]["available"] == 0
assert node1.get("last_update") is None
for node in ("node2", "node3"):
    record = next(item for item in payload["targets"] if item.get("id") == f"host:{node}")
    assert record["last_update"]["status"] == "success"
    assert record["last_update"]["exit_code"] == 0
PY
grep -Fq 'rm -rf --' "$SSH_LOG"

echo 'cluster host status handback tests: PASS'
