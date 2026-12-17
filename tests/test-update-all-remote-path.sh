#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2034 # Production function is sourced dynamically for this transport fixture.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "$0")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/local" "$WORK_DIR/jobs/remote" "$WORK_DIR/bin"
cp "$ROOT_DIR/job-runner.sh" "$WORK_DIR/local/job-runner.sh"
cp "$ROOT_DIR/status-model.sh" "$WORK_DIR/local/status-model.sh"
cp "$ROOT_DIR/ultimate-updater" "$WORK_DIR/local/ultimate-updater"
chmod 755 "$WORK_DIR/local/job-runner.sh" "$WORK_DIR/local/ultimate-updater"
for helper in check-updates.sh apt-count.py rpm-count.py package-count.sh cluster-target.sh; do
  cp "$ROOT_DIR/$helper" "$WORK_DIR/local/$helper"
done
touch "$WORK_DIR/local/update-extras.sh" "$WORK_DIR/local/update.conf"

cat > "$WORK_DIR/local/status.json" <<'JSON'
{"schema_version":1,"targets":[
  {"id":"host:node1","type":"host","node":"node1","name":"node1","check_status":"ok","reachable":true,"updates":{"available":0}},
  {"id":"host:node2","type":"host","node":"node2","name":"node2","check_status":"ok","reachable":true,"updates":{"available":0}},
  {"id":"101","type":"vm","node":"node1","name":"vm-101","check_status":"ok","reachable":true,"updates":{"available":0}},
  {"id":"external-linux","type":"external","name":"external-linux","check_status":"ok","reachable":true,"updates":{"available":0}}
]}
JSON
cat > "$WORK_DIR/corosync.conf" <<'CONF'
totem {
  version: 2
}
nodelist {
  node {
    name: node2
    ring0_addr: 10.0.0.2
  }
}
CONF
cp "$WORK_DIR/local/status.json" "$WORK_DIR/update-snapshot.json"
python3 - "$WORK_DIR/update-snapshot.json" <<'PY'
import json
import sys
path = sys.argv[1]
payload = json.load(open(path, encoding="utf-8"))
for item in payload["targets"]:
    item["last_update"] = {
        "status": "success",
        "timestamp": "2026-09-22T10:00:01Z",
        "exit_code": 0,
        "pending_before": 0,
    }
json.dump(payload, open(path, "w", encoding="utf-8"))
PY

cat > "$WORK_DIR/remote-status.json" <<'JSON'
{"schema_version":1,"targets":[
  {"id":"host:node2","type":"host","node":"node2","name":"node2","os":"Proxmox","check_status":"ok","reachable":true,"updates":{"available":0},"reboot_required":false,"package_checked_at":"2026-09-22T10:00:05Z","package_data_invalidated":false,"package_mutation_generation":0,"package_mutation_in_progress":false,"last_update":{"status":"success","timestamp":"2026-09-22T10:00:05Z","exit_code":0,"pending_before":1,"run_id":"ultimate-updater-update-all-systems-fixture"}},
  {"id":"200","type":"vm","node":"node2","name":"vm-200","check_status":"ok","reachable":true,"updates":{"available":0},"package_checked_at":"2026-09-22T10:00:06Z","package_data_invalidated":false,"package_mutation_generation":0,"package_mutation_in_progress":false,"last_update":{"status":"success","timestamp":"2026-09-22T10:00:06Z","exit_code":0,"pending_before":1,"run_id":"ultimate-updater-update-all-systems-fixture"}},
  {"id":"201","type":"lxc","node":"node2","name":"ct-201","check_status":"error","reachable":true,"updates":{"available":null},"last_update":{"status":"failed","timestamp":"2026-09-22T10:00:07Z","exit_code":42,"run_id":"ultimate-updater-update-all-systems-fixture"}},
  {"id":"250","type":"vm","node":"node2","name":"stale-vm-250","check_status":"ok","reachable":true,"updates":{"available":0},"last_update":{"status":"success","timestamp":"2026-09-21T10:00:08Z","exit_code":0}},
  {"id":"251","type":"vm","node":"node2","name":"noninventory-vm-251","check_status":"ok","reachable":true,"updates":{"available":0},"last_update":{"status":"success","timestamp":"2026-09-22T10:00:08Z","exit_code":0}},
  {"id":"999","type":"vm","node":"node3","name":"foreign","check_status":"ok","reachable":true,"updates":{"available":0},"last_update":{"status":"success","timestamp":"2026-09-22T10:00:08Z","exit_code":0}}
]}
JSON

cat > "$WORK_DIR/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -euo pipefail
command="${!#}"
ref=$(find "$UU_JOB_STATE_DIR/remote" -name '*.ref' -print -quit)
unit=$(awk -F= '$1 == "unit" {print $2; exit}' "$ref")
case "$command" in
  *".state"*)
    printf 'schema_version=1\nunit=%s\ntarget=node-node2\nstate=completed\nstarted_at=2026-09-22T10:00:00Z\nfinished_at=2026-09-22T10:00:09Z\nexit_code=0\ntype=update\nsource=remote\ninteractive=false\n\n__UU_SYSTEMD_STATUS__\nquery=not-needed\n' "$unit"
    ;;
  *"status.json"*) cat "$REMOTE_STATUS" ;;
  *"post-update-status.rc"*) printf '0\n' ;;
  *"rm -rf"*) : ;;
  *) echo "unexpected fake ssh command: $command" >&2; exit 1 ;;
esac
SSH
chmod 755 "$WORK_DIR/bin/ssh"

: > "$WORK_DIR/scp.log"
: > "$WORK_DIR/ssh.log"
scp() {
  local source
  source=$(printf '%s\n' "$@" | tail -n 2 | head -n 1)
  printf '%s\n' "$(basename -- "$source")" >> "$WORK_DIR/scp.log"
}
ssh() {
  printf '%s\n' "$@" >> "$WORK_DIR/ssh.log"
  [[ "${!#}" == *"bash -s"* ]] && cat >/dev/null
  return 0
}

export PATH="$WORK_DIR/bin:$PATH"
export UU_JOB_STATE_DIR="$WORK_DIR/jobs"
export UU_STATUS_MODEL_FILE="$WORK_DIR/local/status.json"
export UU_STATUS_MODEL_SCRIPT="$WORK_DIR/local/status-model.sh"
export UU_CHECK_CLI="$WORK_DIR/local/ultimate-updater"
export REMOTE_STATUS="$WORK_DIR/remote-status.json"

awk '/^UPDATE_HOST \(\) \{/{capture=1} capture{print} capture && /^# shellcheck disable=SC2015/{exit}' \
  "$ROOT_DIR/update.sh" | sed '$d' > "$WORK_DIR/update-host-function.sh"
sed -n '/^MARK_PACKAGE_DATA_INVALIDATED() {/,/^INTERNAL_SSH_FILE=/p' "$ROOT_DIR/update.sh" | sed '$d' > "$WORK_DIR/mark-package-function.sh"
LOCAL_FILES="$WORK_DIR/local"
SCRIPT_DIR="$ROOT_DIR"
SSH_PORT=22
WELCOME_SCREEN=false
HOST_NODE=node2
UPDATE_FAILURE=false
USE_INTERNAL_TARGET_SELECTION=false
UU_UPDATE_RUN_ID=ultimate-updater-update-all-systems-fixture
EFFECTIVE_HEADLESS() { return 0; }
source "$WORK_DIR/update-host-function.sh"
source "$WORK_DIR/mark-package-function.sh"
source "$ROOT_DIR/status-model.sh"
declare -a PACKAGE_MUTATION_TARGETS=()
declare -A PACKAGE_MUTATION_KEYS=()
declare -A UPDATE_PENDING_BEFORE_OPERATION_ID=()
UPDATE_HOST 10.0.0.2

grep -Fq 'umask 077; mkdir -- /tmp/ultimate-updater-update-node-' "$WORK_DIR/ssh.log"
grep -Fq 'chmod 0700 -- /tmp/ultimate-updater-update-node-' "$WORK_DIR/ssh.log"
grep -Fq 'rm -rf -- /tmp/ultimate-updater-update-node-' "$WORK_DIR/ssh.log"
grep -Fq 'UU_UPDATE_RUN_ID=ultimate-updater-update-all-systems-fixture' "$WORK_DIR/ssh.log"

# The remote completion guard requires the exact controller operation ID in
# every successful imported package result.  Read the ID reserved by the
# exercised UPDATE_HOST path instead of weakening that guard with a fixture
# constant.
python3 - "$WORK_DIR/remote-status.json" "$WORK_DIR/ssh.log" <<'PY'
import json
import re
import sys

remote_path, ssh_log = sys.argv[1:]
commands = open(ssh_log, encoding="utf-8").read()
matches = re.findall(r"UU_PACKAGE_MUTATION_OPERATION_ID=(uu-op-[A-Za-z0-9T_.:-]{8,160})", commands)
operation_id = matches[0] if matches else None
assert operation_id, commands
with open(remote_path, encoding="utf-8") as handle:
    remote = json.load(handle)
for target in remote.get("targets", []):
    if target.get("id") in {"host:node2", "200"}:
        target["package_mutation_operation_id"] = operation_id
with open(remote_path, "w", encoding="utf-8") as handle:
    json.dump(remote, handle)
PY

grep -Fxq apt-count.py "$WORK_DIR/scp.log"
grep -Fxq rpm-count.py "$WORK_DIR/scp.log"
grep -Fxq package-count.sh "$WORK_DIR/scp.log"
grep -Fxq check-updates.sh "$WORK_DIR/scp.log"
grep -Fxq status-model.sh "$WORK_DIR/scp.log"
ref=$(find "$WORK_DIR/jobs/remote" -name '*.ref' -print -quit)
[[ -n "$ref" ]]

UU_JOB_STATE_DIR="$WORK_DIR/jobs" UU_LOCAL_FILES="$WORK_DIR/local" UU_STATUS_MODEL_FILE="$WORK_DIR/local/status.json" \
  UU_STATUS_MODEL_SCRIPT="$WORK_DIR/local/status-model.sh" \
  UU_COROSYNC_CONFIG_FILE="$WORK_DIR/corosync.conf" \
  UU_CHECK_CLI="$WORK_DIR/local/ultimate-updater" \
  "$WORK_DIR/local/job-runner.sh" list

python3 - "$WORK_DIR/local/status.json" <<'PY'
import json
import sys
path = sys.argv[1]
payload = json.load(open(path, encoding="utf-8"))
fresh_ids = {"host:node1", "101", "host:node2", "200", "201", "external-linux"}
payload["targets"] = [item for item in payload["targets"] if item["id"] in fresh_ids]
for item in payload["targets"]:
    if item["id"] in {"host:node1", "101", "external-linux"}:
        item.pop("last_update", None)
json.dump(payload, open(path, "w", encoding="utf-8"))
PY

source "$WORK_DIR/local/status-model.sh"
STATUS_MODEL_FILE="$WORK_DIR/local/status.json" \
  STATUS_MODEL_PRESERVE_UPDATE_RESULTS "$WORK_DIR/update-snapshot.json" "2026-09-22T10:00:00Z"

python3 - "$WORK_DIR/local/status.json" <<'PY'
import json
import sys
payload = json.load(open(sys.argv[1], encoding="utf-8"))
targets = {item["id"]: item for item in payload["targets"]}
assert set(targets) == {"host:node1", "101", "host:node2", "200", "201", "external-linux"}
assert "250" not in targets
assert "251" not in targets
assert "999" not in targets
assert targets["host:node2"]["last_update"]["status"] == "success", targets["host:node2"].get("last_update")
assert targets["200"]["last_update"]["status"] == "success"
assert targets["201"]["last_update"] == {"status": "failed", "timestamp": "2026-09-22T10:00:07Z", "exit_code": 42, "run_id": "ultimate-updater-update-all-systems-fixture"}
assert targets["external-linux"]["last_update"]["status"] == "success"
PY

notification=$(STATUS_MODEL_FILE="$WORK_DIR/local/status.json" \
  STATUS_MODEL_RENDER_NOTIFICATION "$WORK_DIR/local/status.json" update)
grep -Fq 'node2' <<<"$notification"
grep -Fq 'vm-200' <<<"$notification"
grep -Fq 'ct-201' <<<"$notification"
grep -Fq 'external-linux' <<<"$notification"
if grep -Fq 'Result unavailable' <<<"$notification"; then
  exit 1
fi

echo 'UPDATE_HOST remote handoff integration: PASS'
