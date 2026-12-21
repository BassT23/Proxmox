#!/usr/bin/env bash
# Exercise lifecycle abort -> result writer -> ERROR() -> persisted status,
# notification renderer, and public API projection using production functions.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/local"

FUNCTIONS="$WORK_DIR/production-functions.sh"
: > "$FUNCTIONS"
extract_function() {
  local function_name="$1" source_file="$2"
  awk -v name="$function_name" '
    $0 ~ ("^" name "[[:space:]]*\\(\\)[[:space:]]*\\{") { copy=1 }
    copy { print }
    copy && /^}/ { exit }
  ' "$source_file" >> "$FUNCTIONS"
}
extract_function GUEST_LIFECYCLE_SET_FAILURE_CLASS "$ROOT_DIR/update.sh"
extract_function GUEST_LIFECYCLE_PROBE_CLASSIFICATION "$ROOT_DIR/update.sh"
extract_function GUEST_LIFECYCLE_PROBE_OBSERVATION "$ROOT_DIR/update.sh"
extract_function GUEST_LIFECYCLE_PROBE_TRANSPORT "$ROOT_DIR/update.sh"
extract_function GUEST_LIFECYCLE_PROBE_MARKER "$ROOT_DIR/update.sh"
extract_function GUEST_LIFECYCLE_ASSERT_OPERATIONAL "$ROOT_DIR/update.sh"
extract_function GUEST_LIFECYCLE_MUTATION_GUARD "$ROOT_DIR/update.sh"
extract_function RECORD_UPDATE_RESULT "$ROOT_DIR/update.sh"
extract_function GUEST_LIFECYCLE_ABORT_UPDATE "$ROOT_DIR/update.sh"
extract_function ERROR "$ROOT_DIR/update.sh"

cat > "$WORK_DIR/run-case.sh" <<'HARNESS'
#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR=$1 WORK_DIR=$2 CLASS=$3 EXPECTED=$4
LOCAL_FILES="$WORK_DIR/local"
STATUS_MODEL_FILE="$WORK_DIR/status.json"
STATUS_MODEL_SCRIPT="$ROOT_DIR/status-model.sh"
STATUS_MODEL_NODE=node1
STATUS_MODEL_RECORD_FILE="$WORK_DIR/records"
STATUS_MODEL_GENERATION_FILE="$WORK_DIR/generations.json"
STATUS_MODEL_DIAGNOSTICS_FILE="$WORK_DIR/diagnostics"
ERROR_LOG_FILE="$WORK_DIR/errors.log"
UPDATE_RUN_STARTED_AT=2026-12-17T10:00:00Z
UU_UPDATE_RUN_ID="ultimate-updater-update-lifecycle-${CLASS}"
UU_API_EXPECTED_TARGET_ID=guest:110
UU_API_EXPECTED_TARGET_KIND=lxc
UU_API_EXPECTED_TARGET_NODE=node1
CCONTAINER=true CONTAINER=110 CVM=false
UPDATE_FAILURE=false SAFETY_FAILURE=false
UPDATE_WARNING=false UPDATE_WARNING_REAL=false
UPDATE_RESULT_RECORDED=false UPDATE_RESULT_TARGET=""
GUEST_LIFECYCLE_KIND=lxc GUEST_LIFECYCLE_TARGET=110
GUEST_LIFECYCLE_BOOT_MARKER=fixture-boot GUEST_LIFECYCLE_ORIGINAL_STATE=running
GUEST_LIFECYCLE_ERROR="" GUEST_LIFECYCLE_FAILURE_CODE=""
GUEST_LIFECYCLE_ABORTED_TARGET="" GUEST_LIFECYCLE_EXPECT_BACKUP_RESTART=false
declare -A UPDATE_PENDING_BEFORE=()
declare -A UPDATE_TARGET_OPTIONAL_WARNINGS=()
declare -A PROXMOX_TASK_UNVERIFIED_TARGETS=()
CAPTURE_UPDATE_PENDING_BEFORE() { :; }
PROXMOX_GUEST_TEMPLATE_REQUIRE_NORMAL() {
  PROXMOX_GUEST_TEMPLATE_STATE=normal PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=''
  return 0
}
PROXMOX_TASK_TARGET_UNVERIFIED() {
  [[ -n "${PROXMOX_TASK_UNVERIFIED_TARGETS[$1:$2]:-}" ]]
}
GUEST_LIFECYCLE_PROBE() {
  case "$CLASS" in
    unsafe)
      printf 'UU_GUEST_PROBE_CLASS|unsafe\nUU_GUEST_TRANSPORT|pct\nUU_GUEST_UNSAFE|systemd|shutdown.target-active\n'
      return 41
      ;;
    unverified)
      printf 'UU_GUEST_PROBE_CLASS|unverified\nUU_GUEST_TRANSPORT|pct\nUU_GUEST_UNKNOWN|systemd|probe_unavailable\n'
      return 44
      ;;
    transport)
      printf 'UU_GUEST_PROBE_CLASS|transport\nUU_GUEST_TRANSPORT|pct\nUU_GUEST_UNKNOWN|transport|probe_unavailable\n'
      return 44
      ;;
    unknown)
      printf 'UU_GUEST_UNKNOWN|systemd|unclassified_observation\n'
      return 44
      ;;
    task_guard)
      return 0
      ;;
  esac
}
if [[ "$CLASS" == task_guard ]]; then
  PROXMOX_TASK_UNVERIFIED_TARGETS[lxc:110]=active_mutation_fixture
fi
source "$STATUS_MODEL_SCRIPT"
source "$WORK_DIR/production-functions.sh"
if GUEST_LIFECYCLE_MUTATION_GUARD; then
  printf 'lifecycle mutation guard unexpectedly succeeded for %s\n' "$CLASS" >&2
  exit 1
else
  rc=$?
fi
[[ "$rc" -eq 1 && "$GUEST_LIFECYCLE_FAILURE_CODE" == "$EXPECTED" ]]
[[ "$UPDATE_FAILURE" == true && "$SAFETY_FAILURE" == true ]]
HARNESS
chmod 750 "$WORK_DIR/run-case.sh"

declare -A EXPECTED_CODES=(
  [unsafe]=LIFECYCLE_UNSAFE_STATE
  [unverified]=LIFECYCLE_STATE_UNVERIFIED
  [transport]=LIFECYCLE_TRANSPORT_UNAVAILABLE
  [task_guard]=LIFECYCLE_TASK_GUARD_BLOCKED
  [unknown]=LIFECYCLE_STATE_UNVERIFIED
)
declare -A EXPECTED_DETAILS=(
  [unsafe]='unsafe:systemd:shutdown.target-active'
  [unverified]='unknown:systemd:probe_unavailable'
  [transport]='unknown:transport:probe_unavailable'
  [task_guard]='active_mutation_fixture'
  [unknown]='unknown:systemd:unclassified_observation'
)

for classification in unsafe unverified transport task_guard unknown; do
  expected="${EXPECTED_CODES[$classification]}"
  python3 - "$WORK_DIR/status.json" <<'PY'
import json
import sys

record = {
    "id": "110", "type": "lxc", "node": "node1", "transport": "pct",
    "reachable": True, "check_status": "updates_available",
    "updates": {"available": 2}, "normal_updates": 2, "security_updates": 0,
    "package_checked_at": "2026-12-17T09:00:00Z",
    "package_data_invalidated": False, "package_mutation_in_progress": False,
    "package_mutation_generation": 1,
    "last_update": {"status": "unknown", "timestamp": None},
}
with open(sys.argv[1], "w", encoding="utf-8") as output:
    json.dump({"schema_version": 1, "targets": [record]}, output)
    output.write("\n")
PY

  bash "$WORK_DIR/run-case.sh" "$ROOT_DIR" "$WORK_DIR" "$classification" "$expected" \
    > "$WORK_DIR/$classification.out" 2>&1
  python3 - "$WORK_DIR/status.json" "$expected" "${EXPECTED_DETAILS[$classification]}" <<'PY'
import json
import sys

path, expected, expected_detail = sys.argv[1:]
with open(path, encoding="utf-8") as source:
    target = json.load(source)["targets"][0]
assert target["last_update"]["status"] == "failed"
assert target["last_update"]["exit_code"] == 1
assert target["last_update"]["error"]["code"] == expected
assert target["last_update"]["lifecycle_error"]["code"] == expected
assert target["error"]["code"] == expected
assert target["last_update"]["lifecycle_error"]["message"].startswith(
    "Critical guest lifecycle failure: "
)
assert expected_detail in target["last_update"]["lifecycle_error"]["message"]
PY

  notification=$(LOCAL_FILES="$WORK_DIR/local" STATUS_MODEL_FILE="$WORK_DIR/status.json" \
    bash -c 'source "$1"; STATUS_MODEL_RENDER_NOTIFICATION "$2" update' \
      _ "$ROOT_DIR/status-model.sh" "$WORK_DIR/status.json")
  grep -Fxq 'STATE=issues' <<< "${notification%%$'\n'*}"
  grep -Fq "${EXPECTED_DETAILS[$classification]}" <<< "$notification"

  python3 - "$ROOT_DIR/web-ui/server.py" "$WORK_DIR/status.json" "$expected" <<'PY'
import importlib.util
import json
import sys

spec = importlib.util.spec_from_file_location("uu_lifecycle_error_api", sys.argv[1])
web = importlib.util.module_from_spec(spec)
spec.loader.exec_module(web)
with open(sys.argv[2], encoding="utf-8") as source:
    record = json.load(source)["targets"][0]
projected = web.StatusHandler._api_v1_target(record)
assert projected["error"]["code"] == sys.argv[3]
assert projected["error"]["message"]
assert "fixture_" not in projected["error"]["message"]
PY
done

printf '%s\n' 'lifecycle error classification through update, status, notification, and API: PASS'
