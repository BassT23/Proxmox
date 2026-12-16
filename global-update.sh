#!/bin/bash

# Cluster-wide update dispatcher.  The existing update.sh owns Proxmox
# Nodes/LXC/VMs; this wrapper adds managed External SSH targets at the same
# global job boundary without changing the legacy updater's target logic.

set -o pipefail

LOCAL_FILES="${UU_LOCAL_FILES:-/etc/ultimate-updater}"
UPDATE_SCRIPT="${UU_UPDATE_SCRIPT:-$LOCAL_FILES/update.sh}"
EXTERNAL_SCRIPT="${UU_EXTERNAL_SCRIPT:-$LOCAL_FILES/external-apt.sh}"
INVENTORY_SCRIPT="${UU_INVENTORY_SCRIPT:-$LOCAL_FILES/target-inventory.sh}"
CONFIG_FILE="${UU_CONFIG_FILE:-$LOCAL_FILES/update.conf}"
SELECTION_SCRIPT="${UU_SELECTION_SCRIPT:-$LOCAL_FILES/external-selection.sh}"
[[ -f "$SELECTION_SCRIPT" ]] || SELECTION_SCRIPT="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/external-selection.sh"
export EXTERNAL_SELECTION_CONFIG_FILE="$CONFIG_FILE"
# shellcheck disable=SC1090
source "$SELECTION_SCRIPT"

UPDATE_WARNING_RC="${UU_UPDATE_WARNING_RC:-10}"
EXTERNAL_DISPATCH_HAS_SUCCESS=false

# Exit 10 is only neutral when the external target wrote a matching terminal
# result for this job.  A process code by itself is not update evidence.
external_current_result_kind() {
  local target="$1" run_id="${UU_UPDATE_RUN_ID:-}" started="${UU_UPDATE_RUN_STARTED_AT:-}"
  python3 - "${UU_STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}" "$target" "$run_id" "$started" <<'PY'
import json
import re
import sys
from datetime import datetime

status_file, target_id, run_id, started_value = sys.argv[1:]

def stamp(value):
    if not isinstance(value, str) or not value:
        return None
    try:
        result = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return None
    return result if result.tzinfo is not None else None

try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    print("incomplete")
    raise SystemExit(0)
started = stamp(started_value)
targets = payload.get("targets") if isinstance(payload, dict) else None
if (started is None or not isinstance(targets, list) or
        not re.fullmatch(r"ultimate-updater-update-[A-Za-z0-9_.@:-]{1,180}", run_id)):
    print("incomplete")
    raise SystemExit(0)
record = next((item for item in targets if isinstance(item, dict) and item.get("id") == target_id), None)
result = record.get("last_update") if isinstance(record, dict) else None
when = stamp(result.get("timestamp")) if isinstance(result, dict) else None
if (not isinstance(record, dict) or record.get("type") != "external" or
        record.get("transport") != "ssh" or record.get("node") not in (None, "") or
        not isinstance(result, dict) or result.get("run_id") != run_id or when is None or when < started):
    print("incomplete")
    raise SystemExit(0)
status = str(result.get("status") or "").lower()
exit_code = result.get("exit_code")
pending = result.get("pending_before")
skip = result.get("skip_reason")
skip_code = skip.get("code") if isinstance(skip, dict) else None
if status == "unsupported" and exit_code == 10 and skip_code == "UNSUPPORTED_GUEST_OS":
    print("neutral")
elif status == "skipped" and exit_code == 10 and skip_code == "EXTERNAL_TARGET_FILTERED" and "pending_before" not in result:
    print("neutral")
elif status == "skipped" and exit_code == 10 and skip_code == "NO_UPDATES_AVAILABLE" and type(pending) is int and pending == 0:
    available = record.get("updates")
    checked = stamp(record.get("package_checked_at"))
    available = available.get("available") if isinstance(available, dict) else None
    if (record.get("reachable") is True and record.get("check_status") in {"ok", "updates_available"} and
            checked is not None and checked >= started and type(available) is int and available == 0 and
            record.get("package_data_invalidated") is False and
            record.get("package_mutation_in_progress") is False):
        print("neutral")
    else:
        print("incomplete")
elif (status in {"success", "completed"} and exit_code == 0 and type(pending) is int and pending > 0 and
      record.get("package_mutation_in_progress") is False):
    print("updated")
elif (status == "completed_with_warnings" and exit_code == 0 and type(pending) is int and pending >= 0 and
      record.get("package_mutation_in_progress") is False):
    print("warning")
else:
    print("incomplete")
PY
}

# update.sh can prove that no Proxmox target was selected before External
# targets are dispatched.  Once an External target is actually selected, that
# provisional marker must not make the entire global job look empty.
disqualify_provisional_cluster_noop() {
  local state_dir="${UU_JOB_STATE_DIR:-}" run_id="${UU_UPDATE_RUN_ID:-}"
  local work_dir="${UU_JOB_WORK_DIR:-}" expected marker
  [[ -n "$state_dir" && -n "$run_id" && -n "$work_dir" ]] || return 1
  [[ "$run_id" =~ ^ultimate-updater-update-[A-Za-z0-9_.@:-]{1,180}$ ]] || return 1
  expected="$state_dir/runtime/$run_id"
  [[ "$work_dir" == "$expected" && -d "$expected" && ! -L "$expected" && ! -L "$state_dir/runtime" ]] || return 1
  marker="$expected/cluster-selection-noop"
  [[ -e "$marker" || -L "$marker" ]] || return 0
  [[ -f "$marker" && ! -L "$marker" ]] || return 1
  grep -Fqx 'schema_version=1' "$marker" && grep -Fqx 'reason=no-selected-targets' "$marker" || return 1
  rm -f -- "$marker"
}

run_external_updates() {
  local target rc result=0 has_external=false saw_neutral=false saw_success=false result_kind
  [[ -f "$INVENTORY_SCRIPT" ]] || return 0
  # shellcheck disable=SC1090
  source "$INVENTORY_SCRIPT"
  TARGET_INVENTORY_VALIDATE "$LOCAL_FILES/targets.conf" || {
    printf 'UPDATE external-linux: inventory invalid; External updates blocked\n' >&2
    return 1
  }
  for target in "${TARGET_NAMES[@]}"; do
    [[ "${TARGET_TRANSPORT[$target]:-}" == ssh ]] && { has_external=true; break; }
  done
  if [[ "$has_external" == true && ! -f "$EXTERNAL_SCRIPT" ]]; then
    printf 'UPDATE external-linux: external update helper is unavailable\n' >&2
    return 1
  fi
  for target in "${TARGET_NAMES[@]}"; do
    [[ "${TARGET_TRANSPORT[$target]:-}" == ssh ]] || continue
    if ! external_selection_allows update "$target"; then
      printf 'UPDATE external-linux: %s skipped by central update filter\n' "$target"
      continue
    fi
    if [[ -e "${UU_JOB_WORK_DIR:-}/cluster-selection-noop" || -L "${UU_JOB_WORK_DIR:-}/cluster-selection-noop" ]]; then
      disqualify_provisional_cluster_noop || {
        printf 'UPDATE external-linux: could not safely reconcile the provisional empty-selection marker\n' >&2
        [[ "$result" -ne 0 ]] || result=1
        [[ "${EXIT_ON_ERROR:-false}" == true ]] && break
        continue
      }
    fi
    printf 'UPDATE external-linux: %s selected\n' "$target"
    "$EXTERNAL_SCRIPT" "$target"
    rc=$?
    result_kind=$(external_current_result_kind "$target") || result_kind=incomplete
    if [[ "$rc" -eq 0 && ( "$result_kind" == updated || "$result_kind" == warning ) ]]; then
      saw_success=true
      continue
    elif [[ "$rc" -eq "$UPDATE_WARNING_RC" && "$result_kind" == neutral ]]; then
      saw_neutral=true
      printf 'UPDATE external-linux: %s completed with a verified neutral result\n' "$target"
      continue
    else
      if [[ "$rc" -eq 0 || "$rc" -eq "$UPDATE_WARNING_RC" ]]; then
        printf 'UPDATE external-linux: %s returned exit code %s without a matching verified result\n' \
          "$target" "$rc" >&2
        rc=1
      fi
      if [[ "$rc" -eq 42 ]]; then
        printf 'UPDATE external-linux: %s blocked by backup safety\n' "$target" >&2
      else
        printf 'UPDATE external-linux: %s failed (exit code %s)\n' "$target" "$rc" >&2
      fi
      [[ "$result" -ne 0 ]] || result="$rc"
      [[ "${EXIT_ON_ERROR:-false}" == true ]] && break
    fi
  done
  [[ "$result" -eq 0 ]] || return "$result"
  EXTERNAL_DISPATCH_HAS_SUCCESS="$saw_success"
  [[ "$saw_success" == true ]] && return 0
  [[ "$saw_neutral" == true ]] && return "$UPDATE_WARNING_RC"
  return 0
}

classify_core_neutral_result() {
  local run_id="${UU_UPDATE_RUN_ID:-}" started="${UU_UPDATE_RUN_STARTED_AT:-}"
  local state_dir="${UU_JOB_STATE_DIR:-}" work_dir="${UU_JOB_WORK_DIR:-}" marker expected marker_size=999
  if [[ "$run_id" =~ ^ultimate-updater-update-[A-Za-z0-9_.@:-]{1,180}$ && -n "$state_dir" && -n "$work_dir" ]]; then
    expected="$state_dir/runtime/$run_id"
    marker="$expected/cluster-selection-noop"
    [[ ! -f "$marker" ]] || marker_size=$(wc -c < "$marker" 2>/dev/null || printf 999)
    if [[ "$work_dir" == "$expected" && -d "$expected" && ! -L "$expected" &&
      ! -L "$state_dir/runtime" && -f "$marker" && ! -L "$marker" && "$marker_size" -le 256 ]] &&
      grep -Fqx 'schema_version=1' "$marker" && grep -Fqx 'reason=no-selected-targets' "$marker"; then
      printf 'verified_no_targets\n'
      return 0
    fi
  fi
  python3 - "${UU_STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}" "$run_id" "$started" <<'PY'
import json, re, sys
from datetime import datetime
path, run_id, started_value = sys.argv[1:]
def stamp(value):
    try:
        value = datetime.fromisoformat(value.replace("Z", "+00:00"))
        return value if value.tzinfo else None
    except (AttributeError, TypeError, ValueError):
        return None
started = stamp(started_value)
try:
    with open(path, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    print("incomplete"); raise SystemExit(0)
if (started is None or not re.fullmatch(r"ultimate-updater-update-[A-Za-z0-9_.@:-]{1,180}", run_id) or
    not isinstance(payload, dict) or not isinstance(payload.get("targets"), list)):
    print("incomplete"); raise SystemExit(0)
results = []
intentional = {"EXTERNAL_TARGET_FILTERED", "TEMPLATE_TARGET", "STOPPED_UPDATE_DISABLED",
    "RUNNING_UPDATE_DISABLED", "WINDOWS_UPDATES_DISABLED", "NO_SUPPORTED_TRANSPORT",
    "UPDATE_SKIPPED", "TARGET_FILTERED", "CLUSTER_TARGET_FILTERED"}
for target in payload["targets"]:
    if not isinstance(target, dict) or target.get("type") not in {"host", "lxc", "vm"}:
        continue
    result = target.get("last_update")
    if not isinstance(result, dict) or result.get("run_id") != run_id:
        continue
    when = stamp(result.get("timestamp"))
    if when is None or when < started:
        continue
    ident, kind, node, transport = target.get("id"), target.get("type"), target.get("node"), target.get("transport")
    if kind == "host":
        valid = isinstance(ident, str) and re.fullmatch(r"host:[A-Za-z0-9_.-]+", ident) and node == ident[5:] and transport in {"local", "ssh"}
    else:
        valid = isinstance(ident, str) and re.fullmatch(r"[0-9]{1,9}", ident) and isinstance(node, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,62}", node) and transport in {"pct", "qga", "ssh"}
    status, rc, pending = result.get("status"), result.get("exit_code"), result.get("pending_before")
    skip = result.get("skip_reason")
    skip_code = skip.get("code") if isinstance(skip, dict) else None
    if not valid or isinstance(rc, bool) or not isinstance(rc, int):
        results.append("incomplete")
    elif status == "unsupported" and rc == 10 and skip_code == "UNSUPPORTED_GUEST_OS":
        results.append("neutral")
    elif status == "skipped" and rc == 10 and skip_code in intentional:
        results.append("neutral")
    elif status == "skipped" and rc == 10 and skip_code == "NO_UPDATES_AVAILABLE" and type(pending) is int and pending == 0:
        updates = target.get("updates")
        count = updates.get("available") if isinstance(updates, dict) else None
        checked = stamp(target.get("package_checked_at"))
        results.append("neutral" if target.get("reachable") is True and target.get("check_status") in {"ok", "updates_available"} and checked is not None and checked >= started and type(count) is int and count == 0 and target.get("package_data_invalidated") is False and target.get("package_mutation_in_progress") is False else "incomplete")
    elif status == "completed_with_warnings" and rc == 0 and type(pending) is int and pending >= 0:
        results.append("warning")
    elif status in {"success", "completed"} and rc == 0 and type(pending) is int and pending > 0 and target.get("package_mutation_in_progress") is False and target.get("package_data_invalidated") is False:
        results.append("verified")
    else:
        results.append("incomplete")
if not results or "incomplete" in results:
    print("incomplete")
elif "warning" in results:
    print("warning")
elif "verified" in results:
    print("verified")
else:
    print("neutral")
PY
}

main() {
  local core_result external_result exit_on_error core_neutral_class=not_applicable
  [[ -x "$UPDATE_SCRIPT" ]] || { printf 'Global update script is unavailable: %s\n' "$UPDATE_SCRIPT" >&2; return 1; }
  exit_on_error=$(external_selection_config_value EXIT_ON_ERROR)
  export EXIT_ON_ERROR="$exit_on_error"
  "$UPDATE_SCRIPT"
  core_result=$?
  if [[ "$core_result" -eq "$UPDATE_WARNING_RC" ]]; then
    core_neutral_class=$(classify_core_neutral_result) || core_neutral_class=incomplete
    if [[ "$core_neutral_class" == incomplete ]]; then
      printf 'Core update returned exit code %s without a verifiable current Proxmox result; External results cannot validate the missing Core result.\n' \
        "$core_result" >&2
      if [[ "$exit_on_error" == true ]]; then
        return 1
      fi
    fi
  fi
  if [[ "$core_result" -ne 0 && "$core_result" -ne "$UPDATE_WARNING_RC" && "$exit_on_error" == true ]]; then
    return "$core_result"
  fi
  run_external_updates
  external_result=$?
  if [[ "$core_result" -eq "$UPDATE_WARNING_RC" ]]; then
    # A verified core no-op/warning is neutral only with respect to the core
    # result. A real External failure must remain the aggregate failure.
    if [[ "$external_result" -ne 0 && "$external_result" -ne "$UPDATE_WARNING_RC" ]]; then
      return "$external_result"
    fi
    [[ "$core_neutral_class" != incomplete ]] || return 1
    [[ "$core_neutral_class" != warning ]] || return "$UPDATE_WARNING_RC"
    if [[ "$external_result" -eq 0 && "$EXTERNAL_DISPATCH_HAS_SUCCESS" == true ]]; then
      # A selected External target with a current successful update result
      # makes the aggregate non-neutral even when Proxmox had no selected work.
      return 0
    fi
    return "$UPDATE_WARNING_RC"
  fi
  [[ "$core_result" -eq 0 ]] || return "$core_result"
  return "$external_result"
}

main "$@"
