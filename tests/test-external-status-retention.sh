#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

make_status() {
  local local_dir="$1"
  mkdir -p "$local_dir"
  cp "$ROOT_DIR/status-model.sh" "$ROOT_DIR/target-inventory.sh" "$local_dir/"
  cat >"$local_dir/targets.conf" <<'TARGETS'
[external-a]
host=external-a.invalid
transport=ssh
user=root
TARGETS
  python3 - "$local_dir/status.json" <<'PY'
import json, sys
path = sys.argv[1]
old = {
    "schema_version": 1,
    "generated_at": "2026-01-01T00:00:00Z",
    "targets": [
        {"id": "external-a", "type": "external", "node": None, "transport": "ssh",
         "reachable": True, "check_status": "error", "updates": {"available": 17},
         "package_checked_at": "2026-01-01T00:00:00Z", "package_data_invalidated": True,
         "package_data_invalidated_at": "2026-01-02T00:00:00Z", "package_mutation_in_progress": True,
         "package_mutation_operation_id": "uu-op-20260101T000000000000000-1-2",
         "package_mutation_generation": 4,
         "last_update": {"status": "failed", "timestamp": "2025-12-31T23:00:00Z", "exit_code": 3}},
        {"id": "external-removed", "type": "external", "node": None, "transport": "ssh",
         "reachable": True, "check_status": "ok", "updates": {"available": 2},
         "package_checked_at": "2026-01-01T00:00:00Z", "package_data_invalidated": False,
         "last_update": {"status": "unknown", "timestamp": None}},
        {"id": "authoritative", "type": "external", "node": None, "transport": "ssh",
         "reachable": True, "check_status": "ok", "updates": {"available": 1},
         "package_checked_at": "2026-01-01T00:00:00Z", "package_data_invalidated": False,
         "last_update": {"status": "unknown", "timestamp": None}},
    ],
}
with open(path, "w", encoding="utf-8") as output:
    json.dump(old, output, indent=2)
with open(path + ".external-a.before", "w", encoding="utf-8") as output:
    json.dump(old["targets"][0], output, sort_keys=True)
PY
  cat >"$local_dir/check-updates.sh" <<'CHECK'
#!/usr/bin/env bash
set -euo pipefail
LOCAL_FILES="$UU_TEST_LOCAL"
STATUS_MODEL_FILE="$LOCAL_FILES/status.json"
STATUS_MODEL_RECORD_FILE="$LOCAL_FILES/status.records"
STATUS_MODEL_GENERATION_FILE="$LOCAL_FILES/status.generations"
STATUS_MODEL_NODE=node1
TARGET_INVENTORY_FILE="$LOCAL_FILES/targets.conf"
TARGET_INVENTORY_SCRIPT="$LOCAL_FILES/target-inventory.sh"
source "$LOCAL_FILES/target-inventory.sh"
source "$LOCAL_FILES/status-model.sh"
STATUS_MODEL_PARTIAL="${UU_TEST_PARTIAL:-false}"
STATUS_MODEL_INIT
STATUS_MODEL_RECORD 101 lxc pct true Debian apt 1 false updates_available "" "" node1 fixture 1 0 "" now false 0 false ""
STATUS_MODEL_FINISH
CHECK
  chmod 755 "$local_dir/check-updates.sh"
}

make_update_harness() {
  local harness="$1"
  {
    printf '#!/usr/bin/env bash\nset -euo pipefail\n'
    awk '/^ARGUMENTS \(\) \{/{copy=1} copy{print} copy && /^}/{exit}' "$ROOT_DIR/update.sh"
    printf 'LOCAL_FILES="$UU_TEST_LOCAL"\nCHECK_ONLY_RUN=false\n'
    printf 'ARGUMENTS -check\n'
  } >"$harness"
  chmod 755 "$harness"
}

run_check() {
  local name="$1" partial="$2" inventory_mode="$3" run_from_cron="${4:-false}"
  local local_dir="$WORK_DIR/$name" harness="$WORK_DIR/$name-update.sh"
  make_status "$local_dir"
  case "$inventory_mode" in
    absent) rm -f "$local_dir/targets.conf" ;;
    invalid) printf '[external-a]\nhost=bad host\ntransport=ssh\nuser=root\n' >"$local_dir/targets.conf" ;;
    empty) : >"$local_dir/targets.conf" ;;
  esac
  make_update_harness "$harness"
  UU_TEST_LOCAL="$local_dir" UU_TEST_PARTIAL="$partial" RUN_FROM_CRON="$run_from_cron" \
    bash "$harness" >"$WORK_DIR/$name.output" 2>&1
  python3 - "$local_dir/status.json" "$local_dir/status.json.external-a.before" "$inventory_mode" <<'PY'
import json, sys
path, before_path, mode = sys.argv[1:]
with open(path, encoding="utf-8") as source:
    payload = json.load(source)
by_id = {item["id"]: item for item in payload["targets"]}
assert "101" in by_id and by_id["101"]["type"] == "lxc"
if mode == "empty":
    assert "external-a" not in by_id, "authoritative empty inventory retained an unregistered target"
else:
    with open(before_path, encoding="utf-8") as source:
        expected_external = json.load(source)
    assert by_id.get("external-a") == expected_external, "External history/provenance changed"
if mode in {"absent", "invalid"}:
    assert "external-removed" in by_id, "non-authoritative inventory pruned External state"
    assert "authoritative" in by_id, "non-authoritative inventory pruned a target named authoritative"
else:
    assert "external-removed" not in by_id, "authoritative inventory did not prune removed target"
    assert "authoritative" not in by_id, "authoritative empty inventory retained an unregistered target"
if mode != "empty":
    assert by_id["external-a"]["package_checked_at"] == "2026-01-01T00:00:00Z"
    assert by_id["external-a"]["package_data_invalidated"] is True
    assert by_id["external-a"]["package_mutation_in_progress"] is True
PY
  grep -Fq 'STATUS_MODEL_EXTERNAL_RETENTION' "$WORK_DIR/$name.output"
  if [[ "$inventory_mode" == empty ]]; then
    grep -Fq 'STATUS_MODEL_EXTERNAL_RETENTION mode=authoritative registered_count=0' \
      "$WORK_DIR/$name.output"
  fi
}

# The classic update -check branch invokes the checker directly. Full,
# partial, scheduled, and core-only-abort finalization all retain registered
# External records without presenting their historical counts as current.
run_check classic-full false valid
run_check classic-partial true valid
run_check scheduled-full false valid true
run_check core-phase-before-external false valid

# Only a present, valid inventory can authorize removal. Missing or malformed
# inventory state preserves prior External history and mutation provenance.
run_check no-inventory false absent
run_check invalid-inventory false invalid
run_check empty-inventory false empty

printf '%s\n' 'External status retention and check finalization: PASS'
