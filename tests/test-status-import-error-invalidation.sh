#!/usr/bin/env bash
# An invalidation caused by a failed APT count (the record loses its
# package_checked_at and holds no operation ID) is not a mutation reservation.
# A later valid remote result with full provenance must be able to replace the
# missing observation, otherwise a remotely observed target stays invalidated
# until a check runs on its own node. Reservations keep their strict rules.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

# import_case <name> <existing target json> <remote target json>
import_case() {
  local dir="$WORK_DIR/$1"
  local remote_quiescent="${4:-true}"
  local expected_rc="${5:-0}" actual_rc=0
  mkdir -p "$dir"
  printf '{"schema_version":1,"targets":[%s]}\n' "$2" > "$dir/status.json"
  printf '{"schema_version":1,"targets":[%s]}\n' "$3" > "$dir/remote.json"
  python3 - "$dir/status.json" <<'PY'
import json
import sys
from datetime import datetime, timedelta, timezone

path = sys.argv[1]
with open(path, encoding="utf-8") as source:
    payload = json.load(source)
stamp = (datetime.now(timezone.utc) - timedelta(minutes=5)).isoformat(timespec="microseconds").replace("+00:00", "Z")
for target in payload.get("targets", []):
    if isinstance(target, dict) and target.get("package_data_invalidated") is True:
        target["package_data_invalidated_at"] = stamp
with open(path, "w", encoding="utf-8") as output:
    json.dump(payload, output)
PY
  if (
    export LOCAL_FILES="$dir" STATUS_MODEL_FILE="$dir/status.json" STATUS_MODEL_RECORD_FILE="$dir/records" \
      STATUS_MODEL_NODE=ctl REMOTE_QUIESCENT="$remote_quiescent"
    # shellcheck disable=SC1091
    source "$ROOT_DIR/status-model.sh"
    STATUS_MODEL_INIT
    python3 - "$dir/remote.json" "$REMOTE_QUIESCENT" <<'PY'
import json
import sys
from datetime import datetime, timezone

path, quiescent = sys.argv[1:]
with open(path, encoding="utf-8") as source:
    payload = json.load(source)
stamp = datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")
for target in payload.get("targets", []):
    if isinstance(target, dict):
        target["package_checked_at"] = stamp
        target["package_mutation_quiescent"] = quiescent == "true"
        target["package_mutation_quiescent_at"] = stamp
with open(path, "w", encoding="utf-8") as output:
    json.dump(payload, output)
PY
    STATUS_MODEL_IMPORT_FILE "$dir/remote.json" cluster-check
    STATUS_MODEL_PARTIAL=true STATUS_MODEL_FINISH
  ) > "$dir/output" 2>&1; then
    actual_rc=0
  else
    actual_rc=$?
  fi
  if [[ "$actual_rc" -ne "$expected_rc" ]]; then
    cat "$dir/output" >&2
    printf 'unexpected status finalization result for %s: expected=%s actual=%s\n' \
      "$1" "$expected_rc" "$actual_rc" >&2
    return 1
  fi
}

# field <name> <key> prints the stored value of the target's key.
field() {
  python3 - "$WORK_DIR/$1/status.json" "$2" <<'PY'
import json
import sys

record = json.load(open(sys.argv[1], encoding="utf-8"))["targets"][0]
print(json.dumps(record.get(sys.argv[2])))
PY
}

NODE='"id":"host:other","type":"host","node":"other","transport":"ssh","updater":"apt","reachable":true'
# What the 06:00 collision left behind: flagged, no observation, no reservation.
ERROR_FLAGGED="{$NODE,\"check_status\":\"updates_available\",\"updates\":{\"available\":null},\"normal_updates\":null,\"security_updates\":null,\"package_data_invalidated\":true,\"package_data_invalidated_at\":\"2026-11-27T05:03:54.132745Z\",\"package_mutation_generation\":0,\"package_mutation_in_progress\":false}"
remote() { # remote <extra json fields>
  printf '{%s,"check_status":"ok","updates":{"available":0},"normal_updates":0,"security_updates":0,"reboot_required":false,"package_checked_at":"2026-11-30T21:31:54.790385Z","package_mutation_generation":10,"package_mutation_in_progress":false,"packages":[]%s}' "$NODE" "$1"
}

# 1. The bug: a valid inactive remote result clears the error flag, keeps the
#    controller's own generation and stores the observation.
import_case clears "$ERROR_FLAGGED" "$(remote ',"package_data_invalidated":false')"
test "$(field clears package_data_invalidated)" = false
test "$(field clears package_checked_at)" != null
test "$(field clears package_checked_at)" != '"2026-11-30T21:31:54.790385Z"'
test "$(field clears package_mutation_generation)" = 0
test "$(field clears normal_updates)" = 0
test "$(field clears package_data_invalidated_at)" = null

# 2. An active reservation leaves package_checked_at in place, and a result
#    from another generation must not clear it.
RESERVED=${ERROR_FLAGGED/\"normal_updates\":null/\"normal_updates\":3}
RESERVED=${RESERVED/\"package_mutation_in_progress\":false/\"package_mutation_in_progress\":true}
RESERVED=${RESERVED/\"package_data_invalidated\":true/\"package_checked_at\":\"2026-11-30T10:00:00.000000Z\",\"package_data_invalidated\":true}
import_case reserved "$RESERVED" "$(remote ',"package_data_invalidated":false')" false 3
test "$(field reserved package_data_invalidated)" = true
test "$(field reserved normal_updates)" = 3

# 3. A retained operation ID does not make an explicitly inactive marker
#    active again. A fresh validated observation may repair this orphan.
OPERATION=${ERROR_FLAGGED/\"package_mutation_in_progress\":false/\"package_mutation_in_progress\":false,\"package_mutation_operation_id\":\"uu-op-20261130T000000000000000-1-1\"}
import_case operation "$OPERATION" "$(remote ',"package_data_invalidated":false')"
test "$(field operation package_data_invalidated)" = false
test "$(field operation package_mutation_in_progress)" = false
test "$(field operation package_mutation_operation_id)" = null

# 4. An active mutation on the flagged record keeps it.
ACTIVE=${ERROR_FLAGGED/\"package_mutation_in_progress\":false/\"package_mutation_in_progress\":true}
import_case active "$ACTIVE" "$(remote ',"package_data_invalidated":false')" false 3
test "$(field active package_data_invalidated)" = true

# 5. A remote result taken during a mutation, flagged invalid itself, or
#    without the provenance fields is not enough.
import_case during "$ERROR_FLAGGED" "$(remote ',"package_data_invalidated":false' | sed 's/"package_mutation_in_progress":false/"package_mutation_in_progress":true/')" true 3
test "$(field during package_data_invalidated)" = true
import_case remote-invalid "$ERROR_FLAGGED" "$(remote ',"package_data_invalidated":true')" true 3
test "$(field remote-invalid package_data_invalidated)" = true
import_case no-provenance "$ERROR_FLAGGED" "$(remote '')" true 3
test "$(field no-provenance package_data_invalidated)" = true

# 6. A remote result that is not a valid package result does not clear it.
import_case failed "$ERROR_FLAGGED" "$(remote ',"package_data_invalidated":false' | sed 's/"check_status":"ok"/"check_status":"error"/')"
test "$(field failed package_data_invalidated)" = true

printf '%s\n' 'error invalidation clearable by a valid remote result: PASS'
