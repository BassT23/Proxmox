#!/usr/bin/env bash
# Exercise the real `ultimate-updater check-node NODE` entry point while
# replacing only the remote transport and remote status artifact.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin" "$WORK_DIR/local"

cat > "$WORK_DIR/bin/timeout" <<'SH'
#!/usr/bin/env bash
shift
exec "$@"
SH

cat > "$WORK_DIR/bin/scp" <<'SH'
#!/usr/bin/env bash
exit 0
SH

cat > "$WORK_DIR/bin/systemctl" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-units) exit 0 ;;
  show) exit 1 ;;
  *) exit 0 ;;
esac
SH

cat > "$WORK_DIR/bin/ssh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
command_text="${!#}"
case "$command_text" in
  'mkdir -p -- '*|'chmod '*|'rm -rf -- '*) exit 0 ;;
esac
if [[ "$command_text" != *'bash -s -- node-host'* ]]; then
  printf 'unexpected mocked ssh command\n' >&2
  exit 97
fi
printf '%s\n' "$command_text" >> "$UU_TEST_REMOTE_COMMAND_LOG"
if [[ "${UU_TEST_MODE:-}" == changed-snapshot ]]; then
  python3 - "$UU_TEST_STATUS_FILE" <<'PY'
import json
import sys

path = sys.argv[1]
with open(path, encoding="utf-8") as source:
    payload = json.load(source)
for target in payload["targets"]:
    if target["id"] == "host:node2":
        target["package_mutation_operation_id"] = (
            "uu-op-node2-20261206T102639169500812-1094409-2197"
        )
with open(path, "w", encoding="utf-8") as output:
    json.dump(payload, output)
PY
fi
python3 - "$UU_TEST_MODE" <<'PY'
import json
import sys
from datetime import datetime, timezone

mode = sys.argv[1]
now = datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")
node = "node3" if mode == "wrong-identity" else "node2"
active = mode == "active-mutation"
record = {
    "id": f"host:{node}",
    "type": "host",
    "transport": "ssh",
    "reachable": True,
    "os": "debian",
    "updater": "apt",
    "updates": {"available": 1},
    "normal_updates": 0,
    "security_updates": 1,
    "security_split_supported": True,
    "reboot_required": False,
    "check_status": "updates_available",
    "error": None,
    "node": node,
    "name": node,
    "last_check": now,
    "package_checked_at": now,
    "package_data_invalidated": False,
    "package_mutation_generation": 1,
    "package_mutation_in_progress": active,
    "package_mutation_started_during_check": active,
    "package_mutation_quiescent": not active,
    "package_mutation_quiescent_at": now,
    "packages": [{"name": "libde265-0", "old_version": "1", "new_version": "2"}],
}
if active:
    record["package_mutation_in_progress"] = True
    record["package_mutation_quiescent"] = False
    record["package_mutation_quiescent_at"] = None
print(json.dumps({"schema_version": 1, "generated_at": now, "targets": [record]}))
PY
exit "${UU_TEST_REMOTE_RC:-0}"
SH
chmod 755 "$WORK_DIR/bin/timeout" "$WORK_DIR/bin/scp" "$WORK_DIR/bin/systemctl" "$WORK_DIR/bin/ssh"

cat > "$WORK_DIR/corosync.conf" <<'EOF'
nodelist {
  node {
    name: node1
    ring0_addr: 192.0.2.1
  }
  node {
    name: node2
    ring0_addr: 192.0.2.2
  }
}
EOF
cat > "$WORK_DIR/local/update.conf" <<'EOF'
SSH_PORT="22"
EOF
cat > "$WORK_DIR/local/internal-ssh.conf" <<'EOF'
schema_version=1
EOF
chmod 600 "$WORK_DIR/local/internal-ssh.conf"

export PATH="$WORK_DIR/bin:$PATH"
export UU_LOCAL_FILES="$WORK_DIR/local"
export UU_CHECK_JOB_EXECUTION=true
export UU_CLUSTER_LOCAL_NODE=node1
export UU_COROSYNC_CONFIG_FILE="$WORK_DIR/corosync.conf"
export UU_CLUSTER_RESOURCES_JSON='[]'
export INTERNAL_SSH_CONFIG_FILE="$WORK_DIR/local/internal-ssh.conf"
export UU_TEST_STATUS_FILE="$WORK_DIR/local/status.json"
export UU_TEST_REMOTE_COMMAND_LOG="$WORK_DIR/remote-command.log"

write_controller_status() {
  python3 - "$UU_TEST_STATUS_FILE" <<'PY'
import json
import sys
from datetime import datetime, timedelta, timezone

path = sys.argv[1]
old = (datetime.now(timezone.utc) - timedelta(minutes=5)).isoformat(
    timespec="microseconds"
).replace("+00:00", "Z")
targets = []
for node, count, normal, security in (("node2", 233, 174, 59), ("node3", 4, 3, 1)):
    targets.append({
        "id": f"host:{node}",
        "type": "host",
        "transport": "ssh",
        "reachable": True,
        "os": "debian",
        "updater": "apt",
        "updates": {"available": count},
        "normal_updates": normal,
        "security_updates": security,
        "security_split_supported": True,
        "reboot_required": True,
        "check_status": "updates_available",
        "error": None,
        "node": node,
        "name": node,
        "last_check": old,
        "package_checked_at": old,
        "package_mutation_generation": 8,
        "package_mutation_in_progress": node == "node2",
        "package_mutation_operation_id": (
            "uu-op-node2-20261206T102639169500811-1094409-2196"
            if node == "node2" else None
        ),
        "package_data_invalidated": node == "node2",
        **({"package_data_invalidated_at": old} if node == "node2" else {}),
        "last_update": {"status": "completed", "timestamp": old},
    })
with open(path, "w", encoding="utf-8") as output:
    json.dump({"schema_version": 1, "generated_at": old, "targets": targets}, output)
PY
}

run_node_check() {
  local mode="$1" remote_rc="${2:-0}" result=0
  export UU_TEST_MODE="$mode" UU_TEST_REMOTE_RC="$remote_rc"
  : > "$UU_TEST_REMOTE_COMMAND_LOG"
  if "$ROOT_DIR/ultimate-updater" check-node node2 >"$WORK_DIR/$mode.out" 2>"$WORK_DIR/$mode.err"; then
    result=0
  else
    result=$?
  fi
  printf '%s\n' "$result"
}

# Valid orphan recovery: the exact individual CLI path must carry the
# controller snapshot and import only the requested canonical host identity.
write_controller_status
rc=$(run_node_check valid)
if [[ "$rc" != 0 ]]; then cat "$WORK_DIR/valid.err" >&2; cat "$WORK_DIR/valid.out" >&2; fi
[[ "$rc" == 0 ]]
python3 - "$UU_TEST_STATUS_FILE" <<'PY'
import json
import sys
from datetime import datetime, timedelta, timezone
with open(sys.argv[1], encoding="utf-8") as source:
    payload = json.load(source)
node2 = next(item for item in payload["targets"] if item["id"] == "host:node2")
node3 = next(item for item in payload["targets"] if item["id"] == "host:node3")
checked = datetime.fromisoformat(node2["package_checked_at"].replace("Z", "+00:00"))
previous = datetime.fromisoformat(node2["last_check"].replace("Z", "+00:00"))
assert checked >= previous, node2
assert datetime.now(timezone.utc) - checked < timedelta(minutes=2), node2
assert node2["updates"]["available"] == 1, node2
assert node2["normal_updates"] == 0 and node2["security_updates"] == 1, node2
assert node2["package_data_invalidated"] is False, node2
assert node2["package_mutation_in_progress"] is False, node2
assert "package_mutation_operation_id" not in node2, node2
assert node2["last_update"]["status"] == "completed", node2
assert node3["updates"]["available"] == 4, node3
PY
grep -Fq 'PACKAGE_STATUS_RECONCILIATION target=host:node2 controller_snapshot_unchanged=true snapshot_reason=none remote_quiescence=proven fresh_package_count=1 invalidation=cleared path=quiescent_snapshot reason=none' \
  "$WORK_DIR/valid.err"
grep -Fq 'if [[ "$finish_rc" -ne 0 ]]; then exit "$finish_rc"; fi; exit "$remote_rc"' \
  "$UU_TEST_REMOTE_COMMAND_LOG"
grep -Fq 'REMOTE_NODE_CHECK_RESULT child_rc=%s finish_rc=%s artifact=present' \
  "$UU_TEST_REMOTE_COMMAND_LOG"

# A check captured during a real mutation cannot clear the reservation.
write_controller_status
rc=$(run_node_check active-mutation)
[[ "$rc" != 0 ]]
grep -Fq 'PACKAGE_STATUS_RECONCILIATION target=host:node2' "$WORK_DIR/active-mutation.err"
grep -Fq 'invalidation=preserved' "$WORK_DIR/active-mutation.err"
grep -Fq 'reason=remote_quiescence_unproven' "$WORK_DIR/active-mutation.err"
python3 - "$UU_TEST_STATUS_FILE" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as source:
    payload = json.load(source)
node2 = next(item for item in payload["targets"] if item["id"] == "host:node2")
assert node2["updates"]["available"] == 233, node2
assert node2["package_data_invalidated"] is True, node2
assert node2["package_mutation_in_progress"] is True, node2
PY

# A controller reservation changed after the check snapshot was captured.
write_controller_status
rc=$(run_node_check changed-snapshot)
[[ "$rc" != 0 ]]
grep -Fq 'controller_snapshot_unchanged=false snapshot_reason=snapshot_state_changed' \
  "$WORK_DIR/changed-snapshot.err"
grep -Fq 'invalidation=preserved path=blocked reason=snapshot_state_changed' "$WORK_DIR/changed-snapshot.err"
python3 - "$UU_TEST_STATUS_FILE" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as source:
    payload = json.load(source)
node2 = next(item for item in payload["targets"] if item["id"] == "host:node2")
assert node2["updates"]["available"] == 233, node2
assert node2["package_data_invalidated"] is True, node2
assert node2["package_mutation_in_progress"] is True, node2
assert node2["package_mutation_operation_id"].endswith("1094409-2197"), node2
PY

# A valid artifact for a different node is rejected before it reaches the
# status importer; it cannot clear the requested node's stale reservation.
write_controller_status
rc=$(run_node_check wrong-identity)
[[ "$rc" != 0 ]]
grep -Fq 'REMOTE_STATUS_IDENTITY_REJECTED target=host:node2 reason=target_id_mismatch' \
  "$WORK_DIR/wrong-identity.err"
python3 - "$UU_TEST_STATUS_FILE" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as source:
    payload = json.load(source)
node2 = next(item for item in payload["targets"] if item["id"] == "host:node2")
node3 = next(item for item in payload["targets"] if item["id"] == "host:node3")
assert node2["updates"]["available"] == 233 and node2["package_data_invalidated"] is True, node2
assert node3["updates"]["available"] == 4, node3
PY

# A transport/remote failure remains a failure even if the remote side left a
# parseable status artifact behind.
write_controller_status
rc=$(run_node_check remote-error 7)
[[ "$rc" == 7 ]]
grep -Fq 'Remote node check for node2 returned exit 7 after its status artifact was imported.' \
  "$WORK_DIR/remote-error.err"

# The general administrative status-import command intentionally has no
# cluster-check context. It remains fail-closed for a reserved host and now
# explains that the controller snapshot was absent.
write_controller_status
python3 - "$WORK_DIR/no-context.json" <<'PY'
import json
import sys
from datetime import datetime, timezone
now = datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")
record = {
    "id": "host:node2", "type": "host", "transport": "ssh", "reachable": True,
    "os": "debian", "updater": "apt", "updates": {"available": 1},
    "normal_updates": 0, "security_updates": 1, "security_split_supported": True,
    "reboot_required": False, "check_status": "updates_available", "error": None,
    "node": "node2", "name": "node2", "last_check": now, "package_checked_at": now,
    "package_data_invalidated": False, "package_mutation_generation": 1,
    "package_mutation_in_progress": False, "package_mutation_quiescent": True,
    "package_mutation_quiescent_at": now,
    "packages": [{"name": "libde265-0", "old_version": "1", "new_version": "2"}],
}
with open(sys.argv[1], "w", encoding="utf-8") as output:
    json.dump({"schema_version": 1, "targets": [record]}, output)
PY
if "$ROOT_DIR/ultimate-updater" status-import "$WORK_DIR/no-context.json" \
  >"$WORK_DIR/no-context.out" 2>"$WORK_DIR/no-context.err"; then
  echo 'generic status import unexpectedly reconciled a reserved host without a snapshot' >&2
  exit 1
fi
grep -Fq 'controller_snapshot_unchanged=false snapshot_reason=missing' "$WORK_DIR/no-context.err"
grep -Fq 'invalidation=preserved path=blocked reason=missing' "$WORK_DIR/no-context.err"

echo 'individual remote node-check reconciliation tests: PASS'
