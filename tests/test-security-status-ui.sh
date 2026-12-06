#!/usr/bin/env bash
# shellcheck disable=SC1091,SC2016,SC2034
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

LOCAL_FILES="$WORK_DIR" STATUS_MODEL_FILE="$WORK_DIR/status.json" \
STATUS_MODEL_RECORD_FILE="$WORK_DIR/status.records" bash -c '
  . "$1/status-model.sh"
  STATUS_MODEL_INIT
  STATUS_MODEL_RECORD 191 lxc pct true ubuntu apt 18 false updates_available "" "" node3 Testing-2 14 4
  STATUS_MODEL_FINISH
' _ "$ROOT_DIR"

python3 - "$WORK_DIR/status.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    target = json.load(source)["targets"][0]
assert target["updates"]["available"] == 18
assert target["normal_updates"] == 14
assert target["security_updates"] == 4
assert target["normal_updates"] + target["security_updates"] == target["updates"]["available"]
PY

cat > "$WORK_DIR/import.json" <<'EOF'
{"schema_version":1,"targets":[{"id":"230","type":"lxc","transport":"pct","reachable":true,"os":"ubuntu","updater":"apt","updates":{"available":5},"normal_updates":3,"security_updates":2,"reboot_required":false,"check_status":"updates_available","error":null,"node":"node2","name":"tasmota"}]}
EOF
LOCAL_FILES="$WORK_DIR" STATUS_MODEL_FILE="$WORK_DIR/imported.json" \
STATUS_MODEL_RECORD_FILE="$WORK_DIR/import.records" bash -c '
  . "$1/status-model.sh"
  STATUS_MODEL_INIT
  STATUS_MODEL_IMPORT_FILE "$2"
  STATUS_MODEL_FINISH
' _ "$ROOT_DIR" "$WORK_DIR/import.json"
python3 - "$WORK_DIR/imported.json" <<'PY'
import json
import sys

target = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
assert (target["normal_updates"], target["security_updates"]) == (3, 2)
PY

grep -Fq 'CONTAINER_NORMAL_UPDATES=$NORMAL_APT_UPDATES' "$ROOT_DIR/check-updates.sh"
grep -Fq 'CONTAINER_SECURITY_UPDATES=$SECURITY_APT_UPDATES' "$ROOT_DIR/check-updates.sh"
grep -Fq 'PRINT_UPDATE_SPLIT "$NORMAL_APT_UPDATES" "$SECURITY_APT_UPDATES"' "$ROOT_DIR/check-updates.sh"
grep -Fq 'STATUS_MODEL_RECORD "host:$STATUS_HOST_NAME" host local true' "$ROOT_DIR/check-updates.sh"
grep -Fq '"$STATUS_HOST_NAME" "$STATUS_HOST_NAME" "$NORMAL_APT_UPDATES" "$SECURITY_APT_UPDATES"' "$ROOT_DIR/check-updates.sh"
if grep -Eq "grep -ci ['\"]\^inst|grep -ci ['\"]\^Inst" "$ROOT_DIR/check-updates.sh" "$ROOT_DIR/target-runtime.sh" "$ROOT_DIR/external-apt.sh"; then
  echo 'APT count path still parses simulation output' >&2
  exit 1
fi

cat > "$WORK_DIR/apt-count.py" <<'EOF'
#!/usr/bin/env python3
print('APT_COUNTS|3|1|2|true')
EOF
chmod +x "$WORK_DIR/apt-count.py"

LOCAL_FILES="$WORK_DIR"
APT_COUNT_SCRIPT="$WORK_DIR/apt-count.py"
source "$ROOT_DIR/target-runtime.sh"
# This parser-focused fixture must not invoke a real package manager.
REFRESH_APT_PACKAGE_LISTS() { :; }
READ_APT_UPDATE_COUNTS
[[ "$APT_COUNTS_TOTAL" == 3 ]]
[[ "$NORMAL_APT_UPDATES" == 1 ]]
[[ "$SECURITY_APT_UPDATES" == 2 ]]

cat > "$WORK_DIR/apt-count-invalid.py" <<'EOF'
#!/usr/bin/env python3
print('APT_COUNTS|unknown|unknown|unknown|false')
EOF
chmod +x "$WORK_DIR/apt-count-invalid.py"
APT_COUNT_SCRIPT="$WORK_DIR/apt-count-invalid.py"
source "$ROOT_DIR/target-runtime.sh"
REFRESH_APT_PACKAGE_LISTS() { :; }
if READ_APT_UPDATE_COUNTS; then
  echo 'invalid APT metadata was accepted' >&2
  exit 1
fi
[[ "$NORMAL_APT_UPDATES" == null ]]
[[ "$SECURITY_APT_UPDATES" == null ]]

python3 - "$ROOT_DIR/web-ui/server.py" <<'PY'
import sys

source = open(sys.argv[1], encoding="utf-8").read()
assert '"DEBUG"' in source
assert "DEBUG:'Debug logging'" in source
assert "Debug logging shows additional technical output" in source
assert "normal_updates" in source and "security_updates" in source
assert "Normal updates" in source and "Security updates" in source
assert "security-warn" in source
assert "Security updates available" in source
assert "label='Security updates'" in source
assert 'title="${accessibleLabel}" aria-label="${accessibleLabel}"' in source
assert 'id="normal-updates"' in source and 'id="security-updates"' in source
assert 'id="other-updates"' in source
assert "renderWithSplitSummary" in source
assert "set('updates'," not in source
assert "Status render failed" in source
assert "The status view could not be rendered." in source
assert ".target-row .target-status .pill" in source
assert "@media (max-width:760px)" in source
assert "grid-template-columns:repeat(3,minmax(0,1fr))" in source
assert "grid-template-columns:repeat(2,minmax(0,1fr))" in source
assert "overflow-wrap:anywhere" in source
assert "rebootDetail=['host','lxc','vm'].includes(t.type)" in source
assert "rebootTargetSupported(t)" in source
assert "row.classList.add('lxc-row')" in source
assert ".target-row.lxc-row" in source
assert "reboot_required" in source
assert "reboot-required-badge" in source
assert "knownTotalOnlyUpdates" in source
assert "securitySplitSupported" in source
assert "knownTotalOnlyUpdates" in source and "other-updates" in source
assert "normal===0&&security===null" in source
assert "const aggregateCategory=" in source
assert "updateSummaryDetails((host?[host]:guests).filter(Boolean))" in source

legacy = {"schema_version": 1, "targets": [{"id": "191", "type": "lxc", "updates": {"available": 18}}]}
modern = {"schema_version": 1, "targets": [{"id": "191", "type": "lxc", "updates": {"available": 18}, "normal_updates": 14, "security_updates": 4}]}
assert legacy["targets"][0]["updates"]["available"] == 18
assert "normal_updates" not in legacy["targets"][0]
assert modern["targets"][0]["normal_updates"] == 14
assert modern["targets"][0]["security_updates"] == 4

installer = open("install.sh", encoding="utf-8").read()
assert 'mv "$TEMP_FILES"/web-ui/server.py' in installer
assert 'SETUP_WEB_SERVICE restart' in installer
PY

echo "security status and UI regression tests: PASS"
