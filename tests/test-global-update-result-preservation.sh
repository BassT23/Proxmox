#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/local" "$WORK_DIR/jobs/remote" "$WORK_DIR/remote-work" "$WORK_DIR/bin"
cat > "$WORK_DIR/corosync.conf" <<'CONF'
nodelist {
  node {
    name: node2
    ring0_addr: remote-node
  }
}
CONF
cp "$ROOT_DIR/status-model.sh" "$WORK_DIR/local/status-model.sh"
cp "$ROOT_DIR/ultimate-updater" "$WORK_DIR/local/ultimate-updater"
cp "$ROOT_DIR/cluster-target.sh" "$WORK_DIR/local/cluster-target.sh"
chmod 755 "$WORK_DIR/local/ultimate-updater"

cat > "$WORK_DIR/local/status.json" <<'JSON'
{"schema_version":1,"targets":[
  {"id":"host:node1","type":"host","node":"node1","name":"node1","check_status":"ok","reachable":true,"updates":{"available":1}},
  {"id":"host:node2","type":"host","node":"node2","name":"node2","check_status":"ok","reachable":true,"updates":{"available":4},"package_checked_at":"2026-09-22T09:00:00Z","package_data_invalidated":true,"package_data_invalidated_at":"2026-09-22T09:59:59Z","package_mutation_in_progress":true,"package_mutation_generation":1,"package_mutation_operation_id":"uu-op-20260922T100000000000000-1-1"},
  {"id":"101","type":"vm","node":"node1","name":"vm-101","check_status":"ok","reachable":true,"updates":{"available":2}},
  {"id":"external-linux","type":"external","name":"external-linux","check_status":"ok","reachable":true,"updates":{"available":0}}
]}
JSON
cat > "$WORK_DIR/update-snapshot.json" <<'JSON'
{"schema_version":1,"targets":[
  {"id":"host:node1","last_update":{"status":"success","timestamp":"2026-09-22T10:00:01Z","exit_code":0,"pending_before":1}},
  {"id":"101","last_update":{"status":"success","timestamp":"2026-09-22T10:00:02Z","exit_code":0,"pending_before":2}},
  {"id":"external-linux","last_update":{"status":"success","timestamp":"2026-09-22T10:00:03Z","exit_code":0,"pending_before":0}},
  {"id":"stale-target","last_update":{"status":"success","timestamp":"2026-09-22T10:00:04Z","exit_code":0,"pending_before":1}}
]}
JSON
cat > "$WORK_DIR/remote-work/status.json" <<'JSON'
{"schema_version":1,"targets":[
  {"id":"host:node2","type":"host","node":"node2","name":"node2","os":"Proxmox","check_status":"ok","reachable":true,"updates":{"available":0},"reboot_required":false,"package_checked_at":"2026-09-22T10:00:05Z","package_data_invalidated":false,"package_data_invalidated_at":"2026-09-22T09:59:59Z","package_mutation_generation":1,"package_mutation_operation_id":"uu-op-20260922T100000000000000-1-1","package_mutation_in_progress":false,"last_update":{"status":"success","timestamp":"2026-09-22T10:00:05Z","exit_code":0,"pending_before":1}},
  {"id":"200","type":"vm","node":"node2","name":"vm-200","check_status":"ok","reachable":true,"updates":{"available":0},"package_checked_at":"2026-09-22T10:00:06Z","package_data_invalidated":false,"package_mutation_generation":0,"package_mutation_in_progress":false,"last_update":{"status":"success","timestamp":"2026-09-22T10:00:06Z","exit_code":0,"pending_before":1}},
  {"id":"201","type":"lxc","node":"node2","name":"ct-201","check_status":"error","reachable":true,"updates":{"available":null},"last_update":{"status":"failed","timestamp":"2026-09-22T10:00:07Z","exit_code":42}},
  {"id":"999","type":"vm","node":"node3","name":"foreign","check_status":"ok","reachable":true,"updates":{"available":0},"package_checked_at":"2026-09-22T10:00:08Z","package_data_invalidated":false,"package_mutation_generation":0,"package_mutation_in_progress":false,"last_update":{"status":"success","timestamp":"2026-09-22T10:00:08Z","exit_code":0,"pending_before":1}}
]}
JSON
printf '0\n' > "$WORK_DIR/remote-work/post-update-status.rc"
cat > "$WORK_DIR/remote-state" <<'STATE'
unit=ultimate-updater-update-node-node2-test
target=node-node2
state=completed
started_at=2026-09-22T10:00:00Z
finished_at=2026-09-22T10:00:09Z
exit_code=0
type=update
source=remote
interactive=false
operation_id=uu-op-20260922T100000000000000-1-1
owner_node=node2
worker_invocation_id=0123456789abcdef0123456789abcdef
controller_commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
remote_installed_commit=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
worker_commit=cccccccccccccccccccccccccccccccccccccccc
STATE

cat > "$WORK_DIR/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -euo pipefail
command="${@: -1}"
printf '%s\n' "$command" >> "$WORK_DIR/ssh-commands"
case "$command" in
  *python3\ -c\ *"$REMOTE_WORKSPACE"*) printf 'present\n' ;;
  *".state"*)
    cat "$WORK_DIR/remote-state"
    printf '\n__UU_SYSTEMD_STATUS__\nquery=not-needed\n'
    ;;
  *"$REMOTE_WORKSPACE/status.json"*) cat "$REMOTE_ARTIFACT_DIR/status.json" ;;
  *"$REMOTE_WORKSPACE/post-update-status.rc"*) cat "$REMOTE_ARTIFACT_DIR/post-update-status.rc" ;;
  *"rm -rf"*) : ;;
  *) echo "unexpected fake ssh command: $command" >&2; exit 1 ;;
esac
SSH
chmod 755 "$WORK_DIR/bin/ssh"
cat > "$WORK_DIR/bin/pvesh" <<'PVESH'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  *'/config'*) printf '{}\n' ;;
  *'/tasks'*) printf '[]\n' ;;
  *) printf 'unexpected fake pvesh request: %s\n' "$*" >&2; exit 1 ;;
esac
PVESH
chmod 755 "$WORK_DIR/bin/pvesh"

export PATH="$WORK_DIR/bin:$PATH" WORK_DIR
export REMOTE_WORKSPACE="/tmp/ultimate-updater-update-node-123-1-1"
export REMOTE_ARTIFACT_DIR="$WORK_DIR/remote-work"
export UU_LOCAL_FILES="$WORK_DIR/local" UU_JOB_STATE_DIR="$WORK_DIR/jobs"
export LOCAL_FILES="$WORK_DIR/local"
export UU_REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote"
export REMOTE_JOB_STATE_DIR="$WORK_DIR/jobs/remote"
export UU_STATUS_MODEL_FILE="$WORK_DIR/local/status.json"
export UU_STATUS_MODEL_SCRIPT="$WORK_DIR/local/status-model.sh"
export UU_CHECK_CLI="$WORK_DIR/local/ultimate-updater"
export UU_COROSYNC_CONFIG_FILE="$WORK_DIR/corosync.conf"
export UU_CLUSTER_LOCAL_NODE=node1
export UU_CLUSTER_RESOURCES_JSON='[{"type":"qemu","vmid":200,"node":"node2","name":"vm-200"},{"type":"lxc","vmid":"201","node":"node2","name":"ct-201"}]'

"$ROOT_DIR/job-runner.sh" record-remote \
  ultimate-updater-update-node-node2-test node-node2 node2 remote-node 22 "$REMOTE_WORKSPACE" \
  uu-op-20260922T100000000000000-1-1 host
"$ROOT_DIR/job-runner.sh" list >/dev/null

remote_ref="$WORK_DIR/jobs/remote/ultimate-updater-update-node-node2-test.ref"
grep -Fxq 'status_refresh=done' "$remote_ref"
grep -Fxq 'controller_commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' "$remote_ref"
grep -Fxq 'remote_installed_commit=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' "$remote_ref"
grep -Fxq 'worker_commit=cccccccccccccccccccccccccccccccccccccccc' "$remote_ref"
grep -Fq 'python3 -c ' "$WORK_DIR/ssh-commands"

# shellcheck disable=SC1091
source "$ROOT_DIR/status-model.sh"
STATUS_MODEL_FILE="$WORK_DIR/local/status.json" \
  STATUS_MODEL_PRESERVE_UPDATE_RESULTS "$WORK_DIR/update-snapshot.json" "2026-09-22T10:00:00Z"

python3 - "$WORK_DIR/local/status.json" <<'PY'
import json
import sys

payload = json.load(open(sys.argv[1], encoding="utf-8"))
targets = {item["id"]: item for item in payload["targets"]}
assert set(targets) == {"host:node1", "host:node2", "101", "200", "201", "external-linux"}, set(targets)
assert targets["host:node1"]["last_update"]["status"] == "success", targets["host:node1"].get("last_update")
assert targets["host:node2"]["package_mutation_in_progress"] is False
assert targets["host:node2"]["package_data_invalidated"] is False
assert targets["host:node2"]["package_checked_at"] == "2026-09-22T10:00:05Z"
assert targets["101"]["last_update"]["status"] == "success"
assert targets["200"]["last_update"]["status"] == "success"
assert targets["201"]["last_update"]["status"] == "failed"
assert targets["201"]["last_update"]["exit_code"] == 42
assert targets["external-linux"]["last_update"]["status"] == "success"
assert "999" not in targets
assert "stale-target" not in targets
PY

notification=$(STATUS_MODEL_FILE="$WORK_DIR/local/status.json" \
  bash -c 'source "$1"; STATUS_MODEL_RENDER_NOTIFICATION "$2" update' _ \
  "$ROOT_DIR/status-model.sh" "$WORK_DIR/local/status.json")
grep -Fq 'node2' <<< "$notification"
grep -Fq 'vm-200' <<< "$notification"
grep -Fq 'ct-201' <<< "$notification"
grep -Fq 'external-linux' <<< "$notification"
if grep -Fq 'Result unavailable' <<< "$notification"; then
  echo 'remote result rendered as unavailable' >&2
  exit 1
fi

# A pre-refresh snapshot from the same run may fill a missing result, but it
# must never replace a newer terminal result already written to the status model.
cat > "$WORK_DIR/monotonic-status.json" <<'JSON'
{"schema_version":1,"targets":[
  {"id":"901","type":"lxc","node":"node1","last_update":{"status":"failed","timestamp":"2026-09-22T10:00:02Z","exit_code":42,"run_id":"ultimate-updater-update-all-systems-monotonic"}},
  {"id":"902","type":"vm","node":"node1","last_update":{"status":"success","timestamp":"2026-09-22T10:00:03Z","exit_code":0,"run_id":"ultimate-updater-update-independent"}}
]}
JSON
cat > "$WORK_DIR/monotonic-snapshot.json" <<'JSON'
{"schema_version":1,"targets":[
  {"id":"901","last_update":{"status":"success","timestamp":"2026-09-22T10:00:01Z","exit_code":0,"pending_before":3,"run_id":"ultimate-updater-update-all-systems-monotonic"}},
  {"id":"902","last_update":{"status":"failed","timestamp":"2026-09-22T10:00:01Z","exit_code":1,"run_id":"ultimate-updater-update-all-systems-monotonic"}}
]}
JSON
STATUS_MODEL_FILE="$WORK_DIR/monotonic-status.json" \
  STATUS_MODEL_PRESERVE_UPDATE_RESULTS "$WORK_DIR/monotonic-snapshot.json" \
  "2026-09-22T10:00:00Z" "ultimate-updater-update-all-systems-monotonic"
python3 - "$WORK_DIR/monotonic-status.json" <<'PY'
import json
import sys
targets = {item["id"]: item for item in json.load(open(sys.argv[1], encoding="utf-8"))["targets"]}
assert targets["901"]["last_update"]["status"] == "failed"
assert targets["901"]["last_update"]["timestamp"] == "2026-09-22T10:00:02Z"
assert targets["902"]["last_update"]["status"] == "success"
assert targets["902"]["last_update"]["timestamp"] == "2026-09-22T10:00:03Z"
PY

# Remote update workspaces must contain every structured count helper used by
# their post-update checks, including the APT helper reported missing in #350.
grep -Fq "local apt_count_file=\"\$LOCAL_FILES/apt-count.py\"" "$ROOT_DIR/ultimate-updater"
grep -Fq "local rpm_count_file=\"\$LOCAL_FILES/rpm-count.py\"" "$ROOT_DIR/ultimate-updater"
grep -Fq "local package_count_file=\"\$LOCAL_FILES/package-count.sh\"" "$ROOT_DIR/ultimate-updater"
grep -Fq "\"\$LOCAL_FILES/target-runtime.sh\" \"\$apt_count_file\" \"\$apt_count_shell_file\" \"\$rpm_count_file\" \"\$package_count_file\"" "$ROOT_DIR/ultimate-updater"

echo 'global update result preservation regression: PASS'
