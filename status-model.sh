#!/bin/bash

# Machine-readable status model for check-updates.sh.
# Records are deliberately kept separate from terminal/mail output so the
# existing user-facing behaviour remains unchanged.

STATUS_MODEL_FILE="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
STATUS_MODEL_RECORD_FILE="${STATUS_MODEL_RECORD_FILE:-$LOCAL_FILES/.status-records.$$}"
STATUS_MODEL_GENERATION_FILE="${STATUS_MODEL_GENERATION_FILE:-${STATUS_MODEL_RECORD_FILE}.generations}"
STATUS_MODEL_NODE="${STATUS_MODEL_NODE:-${HOSTNAME:-}}"

# Diagnostics are also written by the separately launched remote status
# finalizer. Keep this helper in the status-model module so both the streamed
# worker and its finalizer use the same implementation.
STATUS_MODEL_DIAGNOSTIC() {
  local message="$*"
  if [[ -n "${STATUS_MODEL_DIAGNOSTICS_FILE:-}" ]]; then
    printf '%s\n' "$message" >> "$STATUS_MODEL_DIAGNOSTICS_FILE" 2>/dev/null || true
  fi
  if [[ "${DEBUG:-false}" == true ]]; then
    printf '%s\n' "$message" >&2
  fi
}

# Update baselines must come from a recent, successful package observation.
# Keep this window aligned with the API package-freshness default while
# allowing the already supported bounded API override to be used by local
# callers that explicitly provide it.
STATUS_MODEL_PACKAGE_FRESHNESS_DEFAULT_MAX_AGE_SECONDS=86400

STATUS_MODEL_CAPTURE_PACKAGE_BASELINE() {
  local status_file="$1" target_id="$2" target_type="${3:-}" target_node="${4:-}"
  python3 - "$status_file" "$target_id" "$target_type" "$target_node" \
    "${UU_API_PACKAGE_FRESHNESS_MAX_AGE_SECONDS:-$STATUS_MODEL_PACKAGE_FRESHNESS_DEFAULT_MAX_AGE_SECONDS}" <<'PY'
import json
import sys
from datetime import datetime, timezone

status_file, target_id, target_type, target_node, configured_max_age = sys.argv[1:]
try:
    max_age = int(configured_max_age)
except (TypeError, ValueError):
    max_age = 86400
if not 60 <= max_age <= 604800:
    max_age = 86400

try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)

targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    raise SystemExit(1)

matches = []
for item in targets:
    if not isinstance(item, dict) or str(item.get("id")) != target_id:
        continue
    if target_type and item.get("type") != target_type:
        continue
    if target_type and target_type != "external" and item.get("node") != target_node:
        continue
    matches.append(item)
if len(matches) != 1:
    raise SystemExit(1)

record = matches[0]
updates = record.get("updates")
available = updates.get("available") if isinstance(updates, dict) else None
if type(available) is not int or available < 0:
    raise SystemExit(1)
if record.get("check_status") not in {"ok", "updates_available"}:
    raise SystemExit(1)
if record.get("reachable") is not True:
    raise SystemExit(1)
if record.get("package_data_invalidated") is True:
    raise SystemExit(1)
if record.get("package_mutation_in_progress") is True:
    raise SystemExit(1)

now = datetime.now(timezone.utc)
timestamps = {}
for field in ("last_check", "package_checked_at"):
    value = record.get(field)
    if not isinstance(value, str) or not value:
        raise SystemExit(1)
    try:
        stamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except (TypeError, ValueError):
        raise SystemExit(1)
    if stamp.tzinfo is None:
        raise SystemExit(1)
    age = (now - stamp.astimezone(timezone.utc)).total_seconds()
    if age < -300 or age > max_age:
        raise SystemExit(1)
    timestamps[field] = stamp.astimezone(timezone.utc)

# Legacy records have no explicit invalidation marker.  In that case a
# non-neutral update result newer than the package observation makes the old
# count unsafe to use as an update baseline.
if "package_data_invalidated" not in record:
    last_update = record.get("last_update")
    if isinstance(last_update, dict):
        update_status = str(last_update.get("status") or "").lower()
        if update_status not in {"", "unknown", "pending"}:
            update_value = last_update.get("timestamp")
            try:
                update_stamp = datetime.fromisoformat(str(update_value).replace("Z", "+00:00"))
            except (TypeError, ValueError):
                raise SystemExit(1)
            if update_stamp.tzinfo is None or update_stamp.astimezone(timezone.utc) >= timestamps["package_checked_at"]:
                raise SystemExit(1)

print(available)
PY
}

STATUS_MODEL_B64() {
  printf '%s' "${1:-}" | base64 | tr -d '\n'
}

STATUS_MODEL_NEW_OPERATION_ID() {
  printf 'uu-op-%s-%s-%s\n' "$(date -u '+%Y%m%dT%H%M%S%N')" "${BASHPID:-$$}" "${RANDOM:-0}"
}

STATUS_MODEL_RECONCILE_GUEST_OWNER() {
  local target_id="$1" expected_type="$2" expected_owner="$3"
  local guard_dir ref_dir lock_file lock_fd
  STATUS_MODEL_LAST_OWNER_RECONCILIATION=unverified
  [[ "$target_id" =~ ^[0-9]{1,9}$ && "$expected_owner" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]] || return 2
  [[ "$expected_type" == vm || "$expected_type" == lxc ]] || return 2
  local current_owner_state resolved_type
  declare -F cluster_target_resolve >/dev/null 2>&1 || return 5
  cluster_target_resolve "$target_id" || return $?
  resolved_type="$CLUSTER_TARGET_KIND"
  [[ "$resolved_type" != container ]] || resolved_type=lxc
  [[ "$resolved_type" == "$expected_type" && "$CLUSTER_TARGET_NODE" == "$expected_owner" ]] || {
    STATUS_MODEL_LAST_OWNER_RECONCILIATION=authoritative_owner_mismatch
    return 46
  }
  declare -F cluster_target_owner_ready >/dev/null 2>&1 || return 5
  if ! cluster_target_owner_ready "$target_id" "$expected_type" "$expected_owner"; then
    STATUS_MODEL_LAST_OWNER_RECONCILIATION="${CLUSTER_TARGET_OWNER_DIAGNOSTIC:-owner_unverified}"
    return 1
  fi
  current_owner_state=$(python3 - "$STATUS_MODEL_FILE" "$target_id" "$expected_type" "$expected_owner" <<'PY'
import json, sys
path, target_id, expected_type, owner = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as source:
        payload = json.load(source)
except FileNotFoundError:
    print("record_missing")
    raise SystemExit(0)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    raise SystemExit(1)
matches = [item for item in targets if isinstance(item, dict) and str(item.get("id")) == target_id]
if not matches:
    print("record_missing")
elif len(matches) != 1 or matches[0].get("type") != expected_type:
    print("identity_conflict")
else:
    print("unchanged" if matches[0].get("node") == owner else "owner_changed")
PY
) || return 1
  if [[ "$current_owner_state" == record_missing ]]; then
    STATUS_MODEL_LAST_OWNER_RECONCILIATION=record_missing
    return 0
  fi
  [[ "$current_owner_state" != identity_conflict ]] || {
    STATUS_MODEL_LAST_OWNER_RECONCILIATION=identity_conflict
    return 46
  }
  if [[ "$current_owner_state" == unchanged ]]; then
    STATUS_MODEL_LAST_OWNER_RECONCILIATION=unchanged
    return 0
  fi
  guard_dir="${UU_PROXMOX_TASK_GUARD_DIR:-${UU_JOB_STATE_DIR:-${UU_REMOTE_JOB_STATE_DIR:-/var/lib/ultimate-updater/jobs}}/proxmox-task-guards}"
  ref_dir="${UU_JOB_STATE_DIR:-${UU_REMOTE_JOB_STATE_DIR:-/var/lib/ultimate-updater/jobs}}/remote"
  lock_file="${STATUS_MODEL_FILE}.lock"
  exec {lock_fd}>"$lock_file" || return 1
  if ! flock -x "$lock_fd"; then
    exec {lock_fd}>&-
    return 1
  fi
  local owner_result=1
  if ! cluster_target_resolve "$target_id"; then
    STATUS_MODEL_LAST_OWNER_RECONCILIATION=current_owner_changed_before_commit
    flock -u "$lock_fd" || true
    exec {lock_fd}>&-
    return 1
  fi
  resolved_type="$CLUSTER_TARGET_KIND"
  [[ "$resolved_type" != container ]] || resolved_type=lxc
  if [[ "$resolved_type" != "$expected_type" || "$CLUSTER_TARGET_NODE" != "$expected_owner" ]]; then
    STATUS_MODEL_LAST_OWNER_RECONCILIATION=current_owner_changed_before_commit
    flock -u "$lock_fd" || true
    exec {lock_fd}>&-
    return 1
  fi
  if ! cluster_target_owner_ready "$target_id" "$expected_type" "$expected_owner"; then
    STATUS_MODEL_LAST_OWNER_RECONCILIATION="${CLUSTER_TARGET_OWNER_DIAGNOSTIC:-owner_unverified_before_commit}"
    flock -u "$lock_fd" || true
    exec {lock_fd}>&-
    return 1
  fi
  owner_result=$(python3 - "$STATUS_MODEL_FILE" "$target_id" "$expected_type" "$expected_owner" \
    "$guard_dir" "$ref_dir" <<'PY'
import json
import os
import re
import tempfile
from datetime import datetime, timezone
import sys

status_file, target_id, expected_type, new_owner, guard_dir, ref_dir = sys.argv[1:]
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except FileNotFoundError:
    print("record_missing")
    raise SystemExit(1)
except (OSError, ValueError, TypeError):
    print("status_unreadable")
    raise SystemExit(1)
targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    print("target_list_invalid")
    raise SystemExit(1)
matches = [item for item in targets if isinstance(item, dict) and str(item.get("id")) == target_id]
if len(matches) == 0:
    print("record_missing")
    raise SystemExit(0)
if len(matches) != 1:
    print("record_missing_or_ambiguous")
    raise SystemExit(1)
record = matches[0]
if record.get("type") != expected_type:
    print("guest_type_mismatch")
    raise SystemExit(1)
old_owner = record.get("node")
if not isinstance(old_owner, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,62}", old_owner):
    print("stored_owner_unverified")
    raise SystemExit(1)
owner_epoch = record.get("owner_generation", 0)
if type(owner_epoch) is not int or owner_epoch < 0:
    print("owner_generation_invalid")
    raise SystemExit(1)
if old_owner == new_owner:
    print("unchanged")
    raise SystemExit(0)
active = record.get("package_mutation_in_progress", False)
if type(active) is not bool:
    print("mutation_state_invalid")
    raise SystemExit(1)
if active:
    print("package_mutation_active")
    raise SystemExit(1)
invalidated = record.get("package_data_invalidated", False)
if type(invalidated) is not bool:
    print("invalidation_state_invalid")
    raise SystemExit(1)
package_generation = record.get("package_mutation_generation", 0)
if type(package_generation) is not int or package_generation < 0:
    print("package_generation_invalid")
    raise SystemExit(1)
operation_id = record.get("package_mutation_operation_id")
if operation_id is not None and (not isinstance(operation_id, str) or
        not re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", operation_id)):
    print("operation_id_invalid")
    raise SystemExit(1)
last_update = record.get("last_update")
if isinstance(last_update, dict) and str(last_update.get("status") or "").lower() in {
        "pending", "running", "started", "updating"}:
    print("update_result_unresolved")
    raise SystemExit(1)
guard_path = os.path.join(guard_dir, f"target-{target_id}.json")
if os.path.isdir(ref_dir):
    try:
        for name in os.listdir(ref_dir):
            if not name.endswith(".ref"):
                continue
            with open(os.path.join(ref_dir, name), encoding="utf-8") as source:
                values = {}
                for line in source.read().splitlines():
                    if "=" in line:
                        key, value = line.split("=", 1)
                        values[key] = value
            if (values.get("target") == target_id and
                    values.get("status_refresh") not in {"done", "retired"}):
                print("remote_operation_unresolved")
                raise SystemExit(1)
    except (OSError, UnicodeError):
        print("remote_reference_inventory_unreadable")
        raise SystemExit(1)
if os.path.lexists(guard_path):
    import fcntl
    lock_path = guard_path + ".lock"
    try:
        lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0), 0o600)
        with os.fdopen(lock_fd, "a", encoding="utf-8") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            fd = os.open(guard_path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
            with os.fdopen(fd, encoding="utf-8") as source:
                guard = json.load(source)
            def valid_timestamp(value):
                if not isinstance(value, str) or not value:
                    return False
                try:
                    stamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
                except ValueError:
                    return False
                return stamp.tzinfo is not None
            old_guard_owner = guard.get("owner_node") if isinstance(guard, dict) else None
            operation = guard.get("operation_id") if isinstance(guard, dict) else None
            upid = guard.get("upid") if isinstance(guard, dict) else None
            state = guard.get("state") if isinstance(guard, dict) else None
            exitstatus = guard.get("exitstatus") if isinstance(guard, dict) else None
            verification = guard.get("verification_state") if isinstance(guard, dict) else None
            boot_marker = guard.get("guest_boot_marker") if isinstance(guard, dict) else None
            terminal_verified = (
                isinstance(guard, dict) and guard.get("schema_version") == 1 and
                guard.get("target_id") == target_id and guard.get("target_type") == expected_type and
                guard.get("target_identity") == f"{expected_type}:{target_id}@{old_guard_owner}" and
                isinstance(old_guard_owner, str) and
                re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,62}", old_guard_owner) and
                isinstance(operation, str) and re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", operation) and
                isinstance(upid, str) and re.match(rf"^UPID:{re.escape(old_guard_owner)}:", upid) and
                state in {"task-completed", "task-failed"} and isinstance(exitstatus, str) and
                bool(exitstatus) and
                ((state == "task-completed" and exitstatus == "OK") or
                 (state == "task-failed" and exitstatus != "OK")) and
                guard.get("task_type") == guard.get("verb") and
                isinstance(guard.get("verb"), str) and
                guard.get("original_guest_state") in {"running", "stopped", "unknown"} and
                type(guard.get("started_epoch")) is int and guard["started_epoch"] >= 0 and
                valid_timestamp(guard.get("started_at")) and
                valid_timestamp(guard.get("verified_at")) and
                ((verification == "guest-ready" and isinstance(boot_marker, str) and
                  re.fullmatch(r"[A-Za-z0-9._:-]{1,256}", boot_marker)) or
                 (verification == "guest-stopped" and boot_marker == "stopped"))
            )
            if (terminal_verified and state == "task-completed" and
                    guard.get("verb") in {"reboot", "vzreboot", "qmreboot"} and
                    guard.get("original_boot_marker") and boot_marker == guard.get("original_boot_marker")):
                terminal_verified = False
            if not terminal_verified:
                print("persisted_task_guard_unresolved_or_unverified")
                raise SystemExit(1)

            history_dir = os.path.join(guard_dir, "history")
            os.makedirs(history_dir, mode=0o700, exist_ok=True)
            history_stat = os.lstat(history_dir)
            if (not os.path.isdir(history_dir) or os.path.islink(history_dir) or
                    history_stat.st_uid != os.geteuid()):
                print("task_guard_history_unavailable")
                raise SystemExit(1)
            os.chmod(history_dir, 0o700)
            digest = __import__("hashlib").sha256(
                f"{upid}:{guard.get('started_epoch')}".encode()
            ).hexdigest()[:16]
            history_path = os.path.join(
                history_dir, f"target-{target_id}-{guard.get('started_epoch')}-{digest}.json"
            )
            if os.path.lexists(history_path):
                history_fd = os.open(history_path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
                with os.fdopen(history_fd, encoding="utf-8") as source:
                    prior = json.load(source)
                if (not isinstance(prior, dict) or prior.get("target_id") != target_id or
                        prior.get("operation_id") != operation or prior.get("upid") != upid):
                    print("task_guard_history_conflict")
                    raise SystemExit(1)
            else:
                archived = dict(guard)
                archived["owner_reconciled_to"] = new_owner
                archived["owner_reconciled_at"] = datetime.now(timezone.utc).isoformat(
                    timespec="microseconds").replace("+00:00", "Z")
                history_fd, history_tmp = tempfile.mkstemp(prefix=".task-owner-history-", dir=history_dir)
                try:
                    os.fchmod(history_fd, 0o600)
                    with os.fdopen(history_fd, "w", encoding="utf-8") as output:
                        json.dump(archived, output, separators=(",", ":"), sort_keys=True)
                        output.write("\n")
                        output.flush()
                        os.fsync(output.fileno())
                    os.replace(history_tmp, history_path)
                finally:
                    try:
                        os.unlink(history_tmp)
                    except FileNotFoundError:
                        pass
            os.unlink(guard_path)
            dir_fd = os.open(guard_dir, os.O_DIRECTORY)
            try:
                os.fsync(dir_fd)
            finally:
                os.close(dir_fd)
    except (OSError, ValueError, TypeError):
        print("persisted_task_guard_archive_failed")
        raise SystemExit(1)
    print("verified_task_guard_archived")
if os.path.isdir(ref_dir):
    try:
        names = os.listdir(ref_dir)
    except OSError:
        print("remote_reference_inventory_unreadable")
        raise SystemExit(1)
    for name in names:
        if not name.endswith(".ref"):
            continue
        path = os.path.join(ref_dir, name)
        try:
            with open(path, encoding="utf-8") as source:
                lines = source.read().splitlines()
        except (OSError, UnicodeError):
            print("remote_reference_unreadable")
            raise SystemExit(1)
        values = {}
        for line in lines:
            if "=" in line:
                key, value = line.split("=", 1)
                values[key] = value
        if values.get("target") != target_id:
            continue
        state = values.get("status_refresh")
        if state not in {"done", "retired"}:
            print("remote_operation_unresolved")
            raise SystemExit(1)

# Re-check the compare-and-swap fields under the status lock, then publish an
# atomic record update. Guest history and configuration are intentionally
# untouched; package observations and owner-bound runtime facts are stale.
record["node"] = new_owner
record["owner_generation"] = owner_epoch + 1
record["package_mutation_generation"] = package_generation + 1
record["package_mutation_in_progress"] = False
record["package_data_invalidated"] = True
record["package_data_invalidated_at"] = datetime.now(timezone.utc).isoformat(
    timespec="microseconds").replace("+00:00", "Z")
record["package_data_invalidation_reason"] = "guest_owner_changed"
record["updates"] = {"available": None}
record["normal_updates"] = None
record["security_updates"] = None
record["packages"] = None
record.pop("package_checked_at", None)
record["check_status"] = "not_checked"
record["reachable"] = None
record["transport"] = None
record["last_check"] = None
record["reboot_required"] = None
record["error"] = None
record["skip_reason"] = None
record.pop("package_mutation_quiescent", None)
record.pop("package_mutation_quiescent_at", None)
payload["generated_at"] = datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
directory = os.path.dirname(os.path.abspath(status_file))
fd, temporary = tempfile.mkstemp(prefix=".status-owner-", dir=directory)
try:
    mode = os.stat(status_file).st_mode & 0o777
    os.fchmod(fd, mode)
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        json.dump(payload, output, separators=(",", ":"))
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
    os.replace(temporary, status_file)
    dir_fd = os.open(directory, os.O_DIRECTORY)
    try:
        os.fsync(dir_fd)
    finally:
        os.close(dir_fd)
except Exception:
    try:
        os.unlink(temporary)
    except OSError:
        pass
    raise
print("reconciled")
PY
) || {
    STATUS_MODEL_LAST_OWNER_RECONCILIATION="$owner_result"
    flock -u "$lock_fd" || true
    exec {lock_fd}>&-
    return 1
  }
  STATUS_MODEL_LAST_OWNER_RECONCILIATION="$owner_result"
  flock -u "$lock_fd" || true
  exec {lock_fd}>&-
  return 0
}

STATUS_MODEL_RECONCILE_CLUSTER_OWNERS() {
  local candidates_file inventory_file resources id type owner current_owner state
  STATUS_MODEL_OWNER_RECONCILIATION_BLOCKED=false
  declare -F cluster_target_resources_json >/dev/null 2>&1 || return 0
  [[ -s "$STATUS_MODEL_FILE" ]] || return 0
  resources=$(cluster_target_resources_json) || {
    STATUS_MODEL_OWNER_RECONCILIATION_BLOCKED=true
    printf 'STATUS_MODEL_OWNER_RECONCILIATION result=rejected reason=cluster_inventory_unavailable\n' >&2
    return 0
  }
  inventory_file=$(mktemp) || return 1
  candidates_file=$(mktemp) || return 1
  if ! printf '%s\n' "$resources" > "$inventory_file"; then
    rm -f -- "$inventory_file" "$candidates_file"
    return 1
  fi
  if ! python3 - "$STATUS_MODEL_FILE" "$inventory_file" > "$candidates_file" <<'PY'
import json
import re
import sys
try:
    with open(sys.argv[1], encoding="utf-8") as source:
        payload = json.load(source)
    with open(sys.argv[2], encoding="utf-8") as source:
        resources = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list) or not isinstance(resources, list):
    raise SystemExit(1)
inventory = {}
for item in resources:
    if not isinstance(item, dict) or item.get("type") not in {"qemu", "lxc"}:
        continue
    raw_id = item.get("vmid", item.get("id"))
    if isinstance(raw_id, str) and "/" in raw_id:
        raw_id = raw_id.rsplit("/", 1)[-1]
    target_id = str(raw_id or "")
    if re.fullmatch(r"[0-9]{1,9}", target_id):
        guest_type = "vm" if item["type"] == "qemu" else "lxc"
        inventory.setdefault(target_id, []).append((guest_type, str(item.get("node") or "")))
for item in targets:
    if not isinstance(item, dict) or item.get("type") not in {"vm", "lxc"}:
        continue
    target_id, owner = str(item.get("id") or ""), item.get("node")
    if not re.fullmatch(r"[0-9]{1,9}", target_id):
        continue
    matches = inventory.get(target_id, [])
    # A missing guest is left for the normal authoritative status rebuild to
    # retire. It is not treated as an ownership move.
    if not matches:
        continue
    if len(matches) != 1:
        print("\t".join((target_id, item["type"], owner if isinstance(owner, str) else "-", "-", "ambiguous")))
        continue
    current_type, current_owner = matches[0]
    if current_type != item["type"]:
        print("\t".join((target_id, item["type"], owner if isinstance(owner, str) else "-", current_owner or "-", "type_changed")))
    elif (not isinstance(owner, str) or
          not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,62}", owner) or
          not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,62}", current_owner)):
        print("\t".join((target_id, item["type"], owner if isinstance(owner, str) else "-", current_owner or "-", "owner_unverified")))
    elif owner != current_owner:
        print("\t".join((target_id, item["type"], owner, current_owner, "migration")))
PY
  then
    rm -f -- "$inventory_file" "$candidates_file"
    # shellcheck disable=SC2034 # Read by check-updates.sh after STATUS_MODEL_INIT.
    STATUS_MODEL_OWNER_RECONCILIATION_BLOCKED=true
    printf 'STATUS_MODEL_OWNER_RECONCILIATION result=rejected reason=cluster_inventory_invalid\n' >&2
    return 0
  fi
  while IFS=$'\t' read -r id type owner current_owner state; do
    [[ -n "$id" && -n "$type" && -n "$state" ]] || continue
    if [[ "$state" != migration ]]; then
      # shellcheck disable=SC2034 # Read by check-updates.sh after STATUS_MODEL_INIT.
      STATUS_MODEL_OWNER_RECONCILIATION_BLOCKED=true
      printf 'STATUS_MODEL_OWNER_RECONCILIATION target=%s type=%s old_owner=%s new_owner=%s result=rejected reason=%s\n' \
        "$id" "$type" "$owner" "$current_owner" "$state" >&2
      continue
    fi
    if STATUS_MODEL_RECONCILE_GUEST_OWNER "$id" "$type" "$current_owner"; then
      printf 'STATUS_MODEL_OWNER_RECONCILIATION target=%s type=%s old_owner=%s new_owner=%s result=%s\n' \
        "$id" "$type" "$owner" "$current_owner" "$STATUS_MODEL_LAST_OWNER_RECONCILIATION" >&2
    else
      printf 'STATUS_MODEL_OWNER_RECONCILIATION target=%s type=%s old_owner=%s new_owner=%s result=rejected reason=%s\n' \
        "$id" "$type" "$owner" "$current_owner" "${STATUS_MODEL_LAST_OWNER_RECONCILIATION:-owner_unverified}" >&2
      # shellcheck disable=SC2034 # Read by check-updates.sh after STATUS_MODEL_INIT.
      STATUS_MODEL_OWNER_RECONCILIATION_BLOCKED=true
    fi
  done < "$candidates_file"
  rm -f -- "$inventory_file" "$candidates_file"
  # The check entrypoint aborts before guest lifecycle work if any stale owner
  # remains unresolved. Updates apply the same guard per target immediately
  # before creating its mutation reservation.
  return 0
}

STATUS_MODEL_INIT() {
  STATUS_MODEL_HAS_HOST_RECORD=false
  STATUS_MODEL_RECONCILE_CLUSTER_OWNERS || return 1
  : > "$STATUS_MODEL_RECORD_FILE" || return 1
  # Capture the target mutation epoch before any check command runs. A check
  # that started before an update must not clear that update's invalidation.
  python3 - "$STATUS_MODEL_FILE" "$STATUS_MODEL_GENERATION_FILE" <<'PY'
import json
import sys
from datetime import datetime, timezone

status_file, generation_file = sys.argv[1:]
generations = {}
captured_at = datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
    targets = payload.get("targets") if isinstance(payload, dict) else None
    if isinstance(targets, list):
        for target in targets:
            if not isinstance(target, dict) or not target.get("id"):
                continue
            generation_present = "package_mutation_generation" in target
            active_present = "package_mutation_in_progress" in target
            generation = target.get("package_mutation_generation", 0)
            active = target.get("package_mutation_in_progress", False)
            if generation_present and (type(generation) is not int or generation < 0):
                generation = None
            if active_present and type(active) is not bool:
                active = None
            generations[str(target["id"])] = {
                "generation": generation,
                "owner_generation": target.get("owner_generation", 0),
                "owner_generation_present": "owner_generation" in target,
                "active": active,
                "operation_id": target.get("package_mutation_operation_id"),
                "target_id": str(target["id"]),
                "target_type": target.get("type"),
                "node": target.get("node"),
                "generation_present": generation_present,
                "active_present": active_present,
                "operation_present": "package_mutation_operation_id" in target,
                "invalidated": target.get("package_data_invalidated"),
                "invalidated_present": "package_data_invalidated" in target,
                "invalidated_at": target.get("package_data_invalidated_at"),
                "invalidated_at_present": "package_data_invalidated_at" in target,
                "invalidation_reason": target.get("package_data_invalidation_reason"),
                "invalidation_reason_present": "package_data_invalidation_reason" in target,
                "captured_at": captured_at,
            }
except (OSError, ValueError, TypeError):
    generations = {}

with open(generation_file, "w", encoding="utf-8") as output:
    json.dump(generations, output, separators=(",", ":"))
PY
}

STATUS_MODEL_CAPTURE_TARGET_GENERATION() {
  local target_id="$1"
  STATUS_MODEL_CHECK_GENERATION=""
  STATUS_MODEL_CHECK_STARTED_DURING_MUTATION=""
  STATUS_MODEL_CHECK_OPERATION_ID=""
  STATUS_MODEL_CHECK_MUTATION_ACTIVE_PRESENT=false
  STATUS_MODEL_CHECK_OPERATION_PRESENT=false
  STATUS_MODEL_CHECK_COMPLETED_OPERATION_ID=""
  if [[ -f "$STATUS_MODEL_GENERATION_FILE" || -f "$STATUS_MODEL_FILE" ]]; then
    local generation_output=""
    generation_output=$(python3 - "$STATUS_MODEL_GENERATION_FILE" "$STATUS_MODEL_FILE" "$target_id" <<'PY'
import json
import re
import sys

generation_path, status_path, target_id = sys.argv[1:]
try:
    import os
    path = generation_path if generation_path and os.path.isfile(generation_path) else status_path
    with open(path, encoding="utf-8") as source:
        payload = json.load(source)
    if path == status_path:
        generations = {
            str(item.get("id")): {
                "generation": item.get("package_mutation_generation"),
                "active": item.get("package_mutation_in_progress"),
                "operation_id": item.get("package_mutation_operation_id"),
                "invalidated": item.get("package_data_invalidated"),
                "invalidated_at": item.get("package_data_invalidated_at"),
                "invalidation_reason": item.get("package_data_invalidation_reason"),
                "generation_present": "package_mutation_generation" in item,
                "active_present": "package_mutation_in_progress" in item,
                "operation_present": "package_mutation_operation_id" in item,
                "invalidated_present": "package_data_invalidated" in item,
                "invalidated_at_present": "package_data_invalidated_at" in item,
                "invalidation_reason_present": "package_data_invalidation_reason" in item,
            }
            for item in payload.get("targets", [])
            if isinstance(item, dict) and item.get("id")
        }
    else:
        generations = payload
    entry = generations.get(target_id) if isinstance(generations, dict) else None
    if isinstance(entry, dict):
        generation = entry.get("generation", 0)
        active = entry.get("active", False)
        operation_id = entry.get("operation_id", "")
        if entry.get("generation_present") is False:
            generation = 0
        if entry.get("active_present") is False:
            active = False
        if type(generation) is int and generation >= 0 and type(active) is bool:
            if operation_id and not re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", str(operation_id)):
                operation_id = "invalid-operation-id"
            print(generation, str(active).lower(), operation_id or "-",
                  str(entry.get("active_present", False)).lower(),
                  str(entry.get("operation_present", False)).lower())
    elif path != status_path:
        # STATUS_MODEL_INIT creates a sidecar for every run.  A valid legacy
        # status file may not contain this target yet; its first check starts
        # in the initial, non-mutating epoch.  A malformed status file does
        # not get this fallback and therefore remains fail-closed.
        try:
            with open(status_path, encoding="utf-8") as source:
                status_payload = json.load(source)
            status_targets = status_payload.get("targets") if isinstance(status_payload, dict) else None
            if isinstance(status_targets, list):
                print(0, "false", "-", "false", "false")
        except (FileNotFoundError, OSError, ValueError, TypeError):
            if not os.path.exists(status_path):
                print(0, "false", "-", "false", "false")
except (OSError, ValueError, TypeError):
    pass
PY
    ) || generation_output=""
    if [[ -n "$generation_output" ]]; then
      read -r STATUS_MODEL_CHECK_GENERATION STATUS_MODEL_CHECK_STARTED_DURING_MUTATION \
        STATUS_MODEL_CHECK_OPERATION_ID STATUS_MODEL_CHECK_MUTATION_ACTIVE_PRESENT \
        STATUS_MODEL_CHECK_OPERATION_PRESENT <<< "$generation_output" || true
      [[ "$STATUS_MODEL_CHECK_OPERATION_ID" != - ]] || STATUS_MODEL_CHECK_OPERATION_ID=""
    fi
  fi
  # A post-update status check may execute inside the same streamed worker
  # that performed the mutation. Its persisted inactive reservation and
  # matching operation ID are the only authority to ignore that worker's
  # inherited operation marker during the final quiescence probe.
  if [[ "$STATUS_MODEL_CHECK_STARTED_DURING_MUTATION" == false &&
    "$STATUS_MODEL_CHECK_MUTATION_ACTIVE_PRESENT" == true &&
    "$STATUS_MODEL_CHECK_OPERATION_PRESENT" == true &&
    "$STATUS_MODEL_CHECK_OPERATION_ID" =~ ^uu-op-[A-Za-z0-9T_.:-]{8,160}$ ]]; then
    STATUS_MODEL_CHECK_COMPLETED_OPERATION_ID="$STATUS_MODEL_CHECK_OPERATION_ID"
  fi
  export STATUS_MODEL_CHECK_GENERATION STATUS_MODEL_CHECK_STARTED_DURING_MUTATION \
    STATUS_MODEL_CHECK_OPERATION_ID STATUS_MODEL_CHECK_MUTATION_ACTIVE_PRESENT \
    STATUS_MODEL_CHECK_OPERATION_PRESENT STATUS_MODEL_CHECK_COMPLETED_OPERATION_ID
  # A persisted active bit can outlive an interrupted updater. For host checks,
  # only downgrade that captured bit when the node itself positively confirms
  # no active updater unit, updater process, or package-manager process. The
  # final merge repeats the probe and checks the captured generation so a new
  # mutation that starts during the check remains fail-closed.
  if [[ "$target_id" == host:* && "$STATUS_MODEL_CHECK_STARTED_DURING_MUTATION" == true ]] &&
    STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT; then
    STATUS_MODEL_CHECK_STARTED_DURING_MUTATION=false
    export STATUS_MODEL_CHECK_STARTED_DURING_MUTATION
  fi
}

# Prove that the local host is not currently mutating package state. Any
# unavailable or malformed systemd/proc observation fails closed. The
# optional proc-root argument is used only by isolated regression fixtures;
# production callers always use the real /proc tree.
STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT() {
  local proc_root="${1:-/proc}"
  local completed_operation_id="${2:-}"
  local cgroup_file="${3:-/proc/self/cgroup}"
  python3 - "$proc_root" "$completed_operation_id" "$cgroup_file" <<'PY'
import os
import re
import shutil
import subprocess
import sys

proc_root, completed_operation_id, cgroup_file = sys.argv[1:]

def reject(reason):
    print(f"PACKAGE_MUTATION_QUIESCENCE_REJECTED reason={reason}", file=sys.stderr)
    raise SystemExit(1)

if completed_operation_id and not re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", completed_operation_id):
    reject("invalid_completed_operation_id")
systemctl = shutil.which("systemctl")
if not systemctl:
    reject("systemctl_unavailable")
try:
    result = subprocess.run(
        [systemctl, "list-units", "--all", "--type=service", "--no-legend",
         "--no-pager", "--plain", "ultimate-updater-update-*.service"],
        check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        text=True, timeout=5,
    )
except (OSError, subprocess.SubprocessError):
    reject("systemd_list_units_failed")

def current_update_unit():
    try:
        with open(cgroup_file, encoding="utf-8") as source:
            lines = source.readlines()
    except OSError:
        return None
    units = set()
    for line in lines:
        _, separator, path = line.rstrip("\n").partition(":")
        if not separator:
            return None
        _, separator, path = path.partition(":")
        if not separator:
            return None
        for component in path.split("/"):
            if component.startswith("ultimate-updater-update-") and component.endswith(".service"):
                units.add(component)
    if len(units) > 1:
        return None
    return next(iter(units)) if units else None

current_unit = current_update_unit()
same_completed_operation = (
    bool(completed_operation_id) and
    os.environ.get("UU_PACKAGE_MUTATION_OPERATION_ID") == completed_operation_id
)

for line in result.stdout.splitlines():
    fields = line.split()
    if not fields:
        continue
    if fields[0].startswith("ultimate-updater-update-") and fields[0].endswith(".service"):
        if len(fields) < 3:
            reject("systemd_unit_list_malformed")
        active_state = fields[2]
        if active_state == "inactive":
            continue
        if (active_state == "active" and fields[0] == current_unit and
                same_completed_operation):
            # The package mutation has already been completed and this exact
            # worker is performing its read-only post-check. Package-manager
            # processes are still checked below; every other active updater
            # unit remains a hard blocker.
            continue
        if active_state != "failed":
            reject("updater_unit_active_or_unresolved")
        unit = fields[0]
        try:
            state = subprocess.run(
                [systemctl, "show", "--no-pager", "--property=LoadState",
                 "--property=ActiveState", "--property=SubState", "--property=Result",
                 "--property=MainPID", unit],
                check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                text=True, timeout=5,
            )
        except (OSError, subprocess.SubprocessError):
            reject("systemd_show_failed")
        properties = {}
        for property_line in state.stdout.splitlines():
            key, separator, value = property_line.partition("=")
            if not separator or key in properties:
                reject("systemd_show_malformed")
            properties[key] = value
        if set(properties) != {"LoadState", "ActiveState", "SubState", "Result", "MainPID"}:
            reject("systemd_show_incomplete")
        if properties["LoadState"] != "loaded" or not properties["SubState"] or not properties["Result"]:
            reject("systemd_unit_state_unverified")
        if properties["ActiveState"] != "failed" or properties["MainPID"] != "0":
            reject("systemd_unit_not_confirmed_stopped")

package_commands = {
    "apt", "apt-get", "aptitude", "dpkg", "dpkg-deb", "dpkg-divert",
    "dpkg-query", "unattended-upgrade", "unattended-upgrades", "dnf",
    "yum", "rpm", "pacman", "zypper", "apk",
}
try:
    entries = list(os.scandir(proc_root))
except OSError:
    reject("proc_scan_failed")

for entry in entries:
    if not entry.name.isdigit():
        continue
    process_dir = os.path.join(proc_root, entry.name)
    try:
        with open(os.path.join(process_dir, "comm"), encoding="utf-8") as source:
            comm = source.read(256).strip()
        with open(os.path.join(process_dir, "cmdline"), "rb") as source:
            raw_cmdline = source.read(65536)
    except FileNotFoundError:
        # A process can exit between readdir and reading its proc entry.
        continue
    except OSError:
        reject("proc_entry_unreadable")
    argv = [part.decode("utf-8", "replace") for part in raw_cmdline.split(b"\0") if part]
    basenames = {os.path.basename(token) for token in argv if token}
    if comm in package_commands or basenames & package_commands:
        reject("package_manager_process_active")
    update_script = "update.sh" in basenames
    # The CLI wrapper can remain in a shell process while it dispatches the
    # update script; only update-like invocations count as a mutation.
    cli_update = "ultimate-updater" in basenames and any(
        token in {"-up", "--update", "update", "upgrade"} for token in argv[1:]
    )
    shell_worker = comm in {"bash", "sh", "job-runner.sh"}
    if update_script or cli_update or shell_worker:
        try:
            with open(os.path.join(process_dir, "environ"), "rb") as source:
                environment = source.read(131072)
        except FileNotFoundError:
            continue
        except OSError:
            reject("proc_environment_unreadable")
        operation_ids = []
        for value in environment.split(b"\0"):
            if value.startswith(b"UU_PACKAGE_MUTATION_OPERATION_ID="):
                try:
                    operation_ids.append(value.split(b"=", 1)[1].decode("ascii"))
                except UnicodeDecodeError:
                    reject("mutation_operation_id_unreadable")
        if update_script or cli_update:
            if (not completed_operation_id or len(operation_ids) != 1 or
                    operation_ids[0] != completed_operation_id):
                reject("update_worker_operation_unverified")
        elif operation_ids and (
            len(operation_ids) != 1 or not completed_operation_id or
            operation_ids[0] != completed_operation_id
        ):
            reject("shell_worker_operation_mismatch")

raise SystemExit(0)
PY
}

STATUS_MODEL_HAS_FAILURES() {
  [[ -f "$STATUS_MODEL_RECORD_FILE" ]] || return 1
  python3 - "$STATUS_MODEL_RECORD_FILE" <<'PY'
import base64
import sys

record_file = sys.argv[1]
with open(record_file, encoding="utf-8") as records:
    for line in records:
        fields = line.rstrip("\n").split("\t")
        if len(fields) < 9:
            continue
        try:
            status = base64.b64decode(fields[8]).decode()
        except (ValueError, UnicodeError):
            continue
        if status in ("offline", "error"):
            raise SystemExit(0)
raise SystemExit(1)
PY
}

# Validate the semantic result for an explicitly requested target.  A helper
# returning zero is not sufficient for post-update capture: the target record
# must actually describe a reachable, checked target.
STATUS_MODEL_VALIDATE_TARGET_FILE() {
  local status_file="$1" target_id="$2"
  python3 - "$status_file" "$target_id" <<'PY'
import json
import sys

status_file, target_id = sys.argv[1:]
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except FileNotFoundError:
    print(f"POST_UPDATE_CAPTURE_STATUS_MISSING: {status_file}", file=sys.stderr)
    raise SystemExit(86)
except (OSError, ValueError) as exc:
    print(f"POST_UPDATE_CAPTURE_STATUS_INVALID: {status_file}: {exc}", file=sys.stderr)
    raise SystemExit(87)

targets = payload.get("targets") if isinstance(payload, dict) else None
record = next((item for item in targets or []
               if isinstance(item, dict) and str(item.get("id")) == target_id), None)
if record is None:
    print(f"POST_UPDATE_CAPTURE_TARGET_MISSING: target {target_id}", file=sys.stderr)
    raise SystemExit(88)

check_status = record.get("check_status")
if check_status in (None, "", "not_checked", "skipped", "stopped", "error"):
    print(
        f"POST_UPDATE_CAPTURE_NOT_CHECKED: target {target_id} has check_status={check_status or 'missing'}",
        file=sys.stderr,
    )
    raise SystemExit(89)
if record.get("reachable") is not True:
    print(
        f"POST_UPDATE_CAPTURE_NOT_REACHABLE: target {target_id} has reachable={record.get('reachable')}",
        file=sys.stderr,
    )
    raise SystemExit(90)
if not str(record.get("os") or "").strip():
    print(f"POST_UPDATE_CAPTURE_OS_MISSING: target {target_id}", file=sys.stderr)
    raise SystemExit(91)
updates = record.get("updates")
if not isinstance(updates, dict) or type(updates.get("available")) is not int or updates.get("available") < 0:
    print(f"POST_UPDATE_CAPTURE_UPDATES_MISSING: target {target_id}", file=sys.stderr)
    raise SystemExit(92)
if "reboot_required" not in record:
    print(f"POST_UPDATE_CAPTURE_REBOOT_STATUS_MISSING: target {target_id}", file=sys.stderr)
    raise SystemExit(93)
if record.get("package_data_invalidated") is not False:
    print(f"POST_UPDATE_CAPTURE_PACKAGE_DATA_NOT_VALIDATED: target {target_id}", file=sys.stderr)
    raise SystemExit(94)
if not isinstance(record.get("package_checked_at"), str) or not record.get("package_checked_at"):
    print(f"POST_UPDATE_CAPTURE_PACKAGE_TIMESTAMP_MISSING: target {target_id}", file=sys.stderr)
    raise SystemExit(95)
raise SystemExit(0)
PY
}

STATUS_MODEL_RECORD() {
  local id="$1" type="$2" transport="$3" reachable="$4" os="$5"
  local updater="$6" updates="$7" reboot_required="$8" check_status="$9"
  local error_code="${10:-}" error_message="${11:-}"
  local node="${12:-$STATUS_MODEL_NODE}"
  local name="${13:-${STATUS_MODEL_GUEST_NAME:-}}"
  local normal_updates="${14:-null}" security_updates="${15:-null}"
  local windows_update="${16:-}"
  local package_checked_at="${17:-}"
  local package_data_invalidated="${18:-}"
  local package_check_generation="${19:-${STATUS_MODEL_CHECK_GENERATION:-}}"
  local package_check_started_during_mutation="${20:-${STATUS_MODEL_CHECK_STARTED_DURING_MUTATION:-}}"
  local package_mutation_operation_id="${21:-${UU_PACKAGE_MUTATION_OPERATION_ID:-${STATUS_MODEL_CHECK_OPERATION_ID:-}}}"
  local package_details_json="${22:-}"
  local package_check_completed_operation_id="${STATUS_MODEL_CHECK_COMPLETED_OPERATION_ID:-}"
  local status_metadata=""
  [[ "$type" != host ]] || STATUS_MODEL_HAS_HOST_RECORD=true
  # A successful check must carry explicit package provenance into remote
  # status artifacts.  Remote completion is deliberately fail-closed when
  # this Boolean is absent, so make the successful check contract explicit at
  # the common record boundary instead of relying on every caller to remember
  # the positional field.
  if [[ -z "$package_data_invalidated" && "$package_checked_at" == now &&
    "$reachable" == true ]]; then
    case "$check_status" in
      ok|updates_available) package_data_invalidated=false ;;
    esac
  fi
  if [[ -n "$package_checked_at" || -n "$package_data_invalidated" ||
    -n "$package_check_generation" || -n "$package_check_started_during_mutation" ||
    -n "$package_mutation_operation_id" || -n "$package_details_json" ||
    -n "$package_check_completed_operation_id" ]]; then
    status_metadata=$(python3 - "$package_checked_at" "$package_data_invalidated" \
      "$package_check_generation" "$package_check_started_during_mutation" \
      "$package_mutation_operation_id" "$package_details_json" \
      "$package_check_completed_operation_id" <<'PY'
import json
import re
import sys

package_checked_at, package_data_invalidated, package_check_generation, started_during_mutation, operation_id, package_details_json, completed_operation_id = sys.argv[1:]
metadata = {}
if package_checked_at:
    metadata["package_checked_at"] = package_checked_at
if package_data_invalidated in ("true", "false"):
    metadata["package_data_invalidated"] = package_data_invalidated == "true"
if package_check_generation.isdigit():
    metadata["package_check_generation"] = int(package_check_generation)
if started_during_mutation in ("true", "false"):
    metadata["package_check_started_during_mutation"] = started_during_mutation == "true"
if operation_id:
    metadata["package_mutation_operation_id"] = operation_id
if package_details_json:
    try:
        metadata["packages"] = json.loads(package_details_json)
    except (TypeError, ValueError):
        metadata["packages"] = package_details_json
if re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", completed_operation_id):
    # This transient record is shared with the parent remote wrapper. A Bash
    # child cannot export this value back to that process, but finalization
    # needs it to recognize its own completed update unit during post-check.
    metadata["package_check_completed_operation_id"] = completed_operation_id
print(json.dumps(metadata, separators=(",", ":")))
PY
    ) || return 1
  fi

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
    "$(STATUS_MODEL_B64 "$id")" \
    "$(STATUS_MODEL_B64 "$type")" \
    "$(STATUS_MODEL_B64 "$transport")" \
    "$(STATUS_MODEL_B64 "$reachable")" \
    "$(STATUS_MODEL_B64 "$os")" \
    "$(STATUS_MODEL_B64 "$updater")" \
    "$(STATUS_MODEL_B64 "$updates")" \
    "$(STATUS_MODEL_B64 "$reboot_required")" \
    "$(STATUS_MODEL_B64 "$check_status")" \
    "$(STATUS_MODEL_B64 "$error_code")" \
    "$(STATUS_MODEL_B64 "$error_message")" \
    "$(STATUS_MODEL_B64 "$node")" \
    "$(STATUS_MODEL_B64 "$name")" \
    "$(STATUS_MODEL_B64 "$normal_updates")" \
    "$(STATUS_MODEL_B64 "$security_updates")" \
    "$(STATUS_MODEL_B64 "$windows_update")" >> "$STATUS_MODEL_RECORD_FILE"
  if [[ -n "$status_metadata" ]]; then
    printf '\t%s' "$(STATUS_MODEL_B64 "$status_metadata")" >> "$STATUS_MODEL_RECORD_FILE"
  fi
  printf '\n' >> "$STATUS_MODEL_RECORD_FILE"
}

STATUS_MODEL_IMPORT_FILE() {
  local import_file="$1" import_context="${2:-}"
  local expected_target_id="${3:-}" expected_target_type="${4:-}" expected_target_node="${5:-}"
  local import_has_host=false
  import_has_host=$(python3 - "$import_file" "$STATUS_MODEL_RECORD_FILE" "$STATUS_MODEL_GENERATION_FILE" \
    "$import_context" "$expected_target_id" "$expected_target_type" "$expected_target_node" <<'PY'
import base64
import json
import re
import sys

import_file, record_file, generation_file, import_context, expected_target_id, expected_target_type, expected_target_node = sys.argv[1:]
with open(import_file, encoding="utf-8") as source:
    payload = json.load(source)

controller_snapshots = {}
remote_target_check_context = None
if import_context == "remote-target-check":
    if (not re.fullmatch(r"[0-9]{1,9}", expected_target_id) or
            expected_target_type not in {"lxc", "vm"} or
            not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,62}", expected_target_node)):
        raise ValueError("remote target-check identity context is invalid")
    remote_target_check_context = {
        "id": expected_target_id,
        "type": expected_target_type,
        "node": expected_target_node,
    }
if import_context in {"cluster-check", "remote-target-check"}:
    try:
        with open(generation_file, encoding="utf-8") as source:
            snapshot_payload = json.load(source)
        if isinstance(snapshot_payload, dict):
            controller_snapshots = snapshot_payload
    except (OSError, ValueError, TypeError):
        controller_snapshots = {}

targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    raise ValueError("status file has no target list")
if remote_target_check_context is not None:
    if (len(targets) != 1 or not isinstance(targets[0], dict) or
            targets[0].get("id") != expected_target_id or
            targets[0].get("type") != expected_target_type or
            targets[0].get("node") != expected_target_node):
        raise ValueError("remote target-check artifact identity mismatch")
has_host = False

def normalize_skip_reason(value):
    if not isinstance(value, dict):
        return None
    # Keep this optional metadata deliberately small and limited to the public
    # code/message shape.  It must not become a transport for arbitrary
    # remote status data.
    if set(value) - {"code", "message"}:
        return None
    code = value.get("code")
    message = value.get("message")
    if not isinstance(code, str) or not code or len(code) > 128:
        return None
    if message is not None and (not isinstance(message, str) or len(message) > 2048):
        return None
    return {"code": code, "message": message}

def encode(value, null_value=""):
    if value is None:
        value = null_value
    elif isinstance(value, bool):
        value = "true" if value else "false"
    else:
        value = str(value)
    return base64.b64encode(value.encode()).decode()

with open(record_file, "a", encoding="utf-8") as records:
    for target in targets:
        if not isinstance(target, dict) or not target.get("id"):
            continue
        has_host = has_host or target.get("type") == "host"
        updates = target.get("updates")
        if isinstance(updates, dict):
            updates = updates.get("available")
        error = target.get("error")
        if not isinstance(error, dict):
            error = {}
        skip_reason = normalize_skip_reason(target.get("skip_reason"))
        fields = [
            encode(target.get("id")),
            encode(target.get("type")),
            encode(target.get("transport")),
            encode(target.get("reachable"), "null"),
            encode(target.get("os")),
            encode(target.get("updater")),
            encode(updates, "null"),
            encode(target.get("reboot_required"), "null"),
            encode(target.get("check_status")),
            encode(error.get("code")),
            encode(error.get("message")),
            encode(target.get("node")),
            encode(target.get("name")),
            encode(target.get("normal_updates"), "null"),
            encode(target.get("security_updates"), "null"),
        ]
        capability = target.get("security_split_supported")
        if not isinstance(capability, bool):
            capability = target.get("updater") == "apt"
        fields.append(encode(capability))
        last_update = target.get("last_update")
        if isinstance(last_update, dict):
            fields.append(encode(json.dumps(last_update, separators=(",", ":"))))
        windows_update = target.get("windows_update")
        if isinstance(windows_update, dict):
            fields.append(encode(json.dumps(windows_update, separators=(",", ":"))))
        if skip_reason is not None:
            fields.append(encode(json.dumps(skip_reason, separators=(",", ":"))))
        metadata = {"source": "status_import"}
        if isinstance(target.get("last_check"), str):
            metadata["last_check"] = target["last_check"]
        if isinstance(target.get("package_checked_at"), str):
            metadata["package_checked_at"] = target["package_checked_at"]
        if "package_data_invalidated" in target:
            # Preserve presence and the raw value.  A remote value with the
            # wrong JSON type is provenance failure, not an implicit false.
            metadata["package_data_invalidated_present"] = True
            metadata["package_data_invalidated"] = target["package_data_invalidated"]
        if isinstance(target.get("package_data_invalidated_at"), str):
            metadata["package_data_invalidated_at"] = target["package_data_invalidated_at"]
        if "package_mutation_generation" in target:
            metadata["package_check_generation_present"] = True
        if type(target.get("package_mutation_generation")) is int and target["package_mutation_generation"] >= 0:
            metadata["package_check_generation"] = target["package_mutation_generation"]
        if "package_mutation_in_progress" in target:
            metadata["package_check_started_during_mutation_present"] = True
        if type(target.get("package_mutation_in_progress")) is bool:
            metadata["package_check_started_during_mutation"] = target["package_mutation_in_progress"]
        if "package_mutation_operation_id" in target:
            metadata["package_mutation_operation_id_present"] = True
            metadata["package_mutation_operation_id"] = target["package_mutation_operation_id"]
        if "packages" in target:
            metadata["packages_present"] = True
            metadata["packages"] = target.get("packages")
        if "package_mutation_quiescent" in target:
            metadata["package_mutation_quiescent_present"] = True
            metadata["package_mutation_quiescent"] = target.get("package_mutation_quiescent")
        if isinstance(target.get("package_mutation_quiescent_at"), str):
            metadata["package_mutation_quiescent_at"] = target["package_mutation_quiescent_at"]
        if import_context == "cluster-check":
            snapshot = controller_snapshots.get(str(target.get("id")))
            if isinstance(snapshot, dict):
                # This snapshot is controller-local and was captured before
                # the remote check. The merge can therefore reject a result
                # if a new reservation replaced the old one in flight.
                metadata["controller_check_snapshot"] = snapshot
        elif import_context == "remote-target-check":
            snapshot = controller_snapshots.get(expected_target_id)
            if isinstance(snapshot, dict):
                metadata["controller_check_snapshot"] = snapshot
            # This context is created by the controller only after validating
            # the single returned target against the requested canonical
            # identity. It is not accepted from remote JSON.
            metadata["remote_target_check_context"] = remote_target_check_context
        fields.append(encode(json.dumps(metadata, separators=(",", ":"))))
        records.write("\t".join(fields) + "\n")
print("true" if has_host else "false")
PY
  ) || return 1
  [[ "$import_has_host" != true ]] || STATUS_MODEL_HAS_HOST_RECORD=true
  return 0
}

# A cluster node check is expected to return exactly one host record for the
# canonical node requested by the controller.  Validate that identity before
# the imported record can participate in reconciliation or status merging.
STATUS_MODEL_VALIDATE_HOST_STATUS_FILE() {
  local status_file="$1" expected_node="$2" reason="" safe_node
  safe_node="$expected_node"
  if [[ ! "$expected_node" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    safe_node=invalid
    reason=invalid_expected_node
  fi
  if [[ -z "${reason:-}" ]]; then
    reason=$(python3 - "$status_file" "$expected_node" <<'PY'
import json
import sys

path, expected_node = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as source:
        payload = json.load(source)
except FileNotFoundError:
    print("status_missing")
    raise SystemExit(0)
except (OSError, UnicodeError, ValueError, TypeError):
    print("status_invalid")
    raise SystemExit(0)

targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    print("targets_missing")
    raise SystemExit(0)
if len(targets) != 1 or not isinstance(targets[0], dict):
    print("unexpected_target_count")
    raise SystemExit(0)
record = targets[0]
if record.get("id") != f"host:{expected_node}":
    print("target_id_mismatch")
elif record.get("type") != "host":
    print("target_type_mismatch")
elif record.get("node") != expected_node:
    print("target_node_mismatch")
else:
    print("none")
PY
    ) || reason=validation_failed
  fi
  if [[ "$reason" != none ]]; then
    printf 'REMOTE_STATUS_IDENTITY_REJECTED target=host:%s reason=%s\n' \
      "$safe_node" "${reason:-validation_failed}" >&2
    return 1
  fi
}

# Read finish-time facts from the persisted record file. Remote checks run in
# a child Bash and the streamed wrapper calls STATUS_MODEL_FINISH only after
# that child exits, so shell variables set by STATUS_MODEL_RECORD or
# STATUS_MODEL_CAPTURE_TARGET_GENERATION cannot be treated as shared state.
# Output is restricted to fixed status tokens, a numeric package count, and a
# validated operation ID; no record content is logged.
STATUS_MODEL_FINISH_CONTEXT() {
  python3 - "${1:-$STATUS_MODEL_RECORD_FILE}" <<'PY'
import base64
import binascii
import json
import re
import sys
from datetime import datetime

record_file = sys.argv[1]
host_found = False
fresh_counts = []
fresh_count_unknown = False
completed_operation_ids = set()

def decode(value):
    return base64.b64decode(value.encode("ascii"), validate=True).decode("utf-8")

def valid_timestamp(value):
    if value == "now":
        return True
    if not isinstance(value, str) or not value:
        return False
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return False
    return parsed.tzinfo is not None

try:
    with open(record_file, encoding="utf-8") as source:
        for line in source:
            fields = line.rstrip("\n").split("\t")
            if len(fields) not in (12, 13, 14, 15, 16, 17, 18, 19, 20):
                raise ValueError("record-field-count")
            values = [decode(value) for value in fields]
            target_id, target_type = values[0], values[1]
            if target_type != "host":
                continue
            host_found = True
            if (values[3] == "true" and values[8] in {"ok", "updates_available"}
                    and re.fullmatch(r"[0-9]+", values[6] or "")):
                metadata = {}
                for optional in values[16:]:
                    try:
                        candidate = json.loads(optional)
                    except (TypeError, ValueError):
                        continue
                    if isinstance(candidate, dict) and (
                        "package_checked_at" in candidate or
                        "package_check_completed_operation_id" in candidate
                    ):
                        metadata = candidate
                if valid_timestamp(metadata.get("package_checked_at")):
                    fresh_counts.append(int(values[6]))
                else:
                    fresh_count_unknown = True
            for optional in values[16:]:
                try:
                    candidate = json.loads(optional)
                except (TypeError, ValueError):
                    continue
                if not isinstance(candidate, dict):
                    continue
                operation_id = candidate.get("package_check_completed_operation_id")
                if operation_id:
                    if not re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", operation_id):
                        raise ValueError("invalid-completed-operation-id")
                    completed_operation_ids.add(operation_id)
except FileNotFoundError:
    print("unknown\tunknown\tnone\tmissing-record-file")
    raise SystemExit(0)
except (OSError, UnicodeError, ValueError, binascii.Error) as exc:
    reason = str(exc) if str(exc) in {"record-field-count", "invalid-completed-operation-id"} else "record-unreadable"
    print(f"unknown\tunknown\tnone\t{reason}")
    raise SystemExit(0)

if fresh_count_unknown:
    fresh_count = "unknown"
elif fresh_counts:
    fresh_count = str(sum(fresh_counts))
else:
    fresh_count = "none"
if len(completed_operation_ids) == 1:
    completed_operation_id = next(iter(completed_operation_ids))
    operation_state = "valid"
elif len(completed_operation_ids) > 1:
    completed_operation_id = "none"
    operation_state = "conflict"
else:
    completed_operation_id = "none"
    operation_state = "none"
print(f"{'true' if host_found else 'false'}\t{fresh_count}\t{completed_operation_id}\t{operation_state}")
PY
}

# Validate the one fresh guest record emitted by an isolated remote-target
# check before the owner node's mutation-quiescence probe may authorize it.
STATUS_MODEL_REMOTE_TARGET_CHECK_CONTEXT() {
  python3 - "${1:-$STATUS_MODEL_RECORD_FILE}" "$2" "$3" "$4" <<'PY'
import base64
import json
import re
import sys

record_file, target_id, target_type, target_node = sys.argv[1:]
reason = "record_unreadable"
count = "unknown"
try:
    with open(record_file, encoding="utf-8") as source:
        lines = [line.rstrip("\n") for line in source if line.strip()]
    if len(lines) != 1:
        reason = "record_count_mismatch"
    else:
        fields = lines[0].split("\t")
        if len(fields) not in (16, 17, 18, 19, 20):
            reason = "record_field_count"
        else:
            values = [base64.b64decode(value.encode("ascii"), validate=True).decode("utf-8")
                      for value in fields]
            record_id, record_type, _transport, reachable, _os, _updater, updates, _reboot, \
                check_status, error_code, error_message, node = values[:12]
            metadata = {}
            for value in values[16:]:
                try:
                    candidate = json.loads(value)
                except (TypeError, ValueError):
                    continue
                if isinstance(candidate, dict) and "package_checked_at" in candidate:
                    metadata = candidate
            if record_id != target_id or record_type != target_type or node != target_node:
                reason = "record_identity_mismatch"
            elif (not re.fullmatch(r"[0-9]{1,9}", target_id) or target_type not in {"lxc", "vm"} or
                  not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,62}", target_node)):
                reason = "requested_identity_invalid"
            elif reachable != "true" or check_status not in {"ok", "updates_available"}:
                reason = "package_result_not_successful"
            elif error_code or error_message or not re.fullmatch(r"[0-9]+", updates or ""):
                reason = "package_result_invalid"
            elif (metadata.get("package_checked_at") != "now" or
                  metadata.get("package_data_invalidated") is not False or
                  type(metadata.get("package_check_generation")) is not int or
                  metadata.get("package_check_generation") < 0 or
                  metadata.get("package_check_started_during_mutation") is not False):
                reason = "package_provenance_incomplete"
            else:
                reason = "none"
                count = updates
except (OSError, UnicodeError, ValueError, TypeError, base64.binascii.Error):
    reason = "record_unreadable"
print(f"{'true' if reason == 'none' else 'false'}\t{count}\t{reason}")
PY
}

STATUS_MODEL_EXTERNAL_INVENTORY_CONTEXT() {
  local inventory_file="${TARGET_INVENTORY_FILE:-${UU_TARGET_INVENTORY_FILE:-${LOCAL_FILES:-/etc/ultimate-updater}/targets.conf}}"
  local inventory_script="${TARGET_INVENTORY_SCRIPT:-${UU_INVENTORY_SCRIPT:-${LOCAL_FILES:-/etc/ultimate-updater}/target-inventory.sh}}"
  local external_ids=""
  # Absence is a compatibility default, not authoritative evidence that every
  # previously registered External target was removed.
  [[ -f "$inventory_file" && -r "$inventory_file" && -f "$inventory_script" && -r "$inventory_script" ]] || {
    printf 'unavailable\n'
    return 0
  }
  external_ids=$(bash -c '
    source "$1" || exit 1
    TARGET_INVENTORY_VALIDATE "$2" || exit 1
    for target in "${TARGET_NAMES[@]}"; do
      [[ "${TARGET_TRANSPORT[$target]:-}" == ssh ]] && printf "%s\n" "$target"
    done
  ' _ "$inventory_script" "$inventory_file" 2>/dev/null) || {
    printf 'unavailable\n'
    return 0
  }
  if (( ${#external_ids} > 65536 )); then
    printf 'unavailable\n'
    return 0
  fi
  printf 'authoritative\n%s' "$external_ids"
}

STATUS_MODEL_VALIDATE_RECORD_OWNERS() {
  local record_file="$1" resources inventory_file rc=0
  declare -F cluster_target_resources_json >/dev/null 2>&1 || return 0
  resources=$(cluster_target_resources_json) || {
    printf 'STATUS_MODEL_OWNER_VALIDATION rejected reason=cluster_inventory_unavailable\n' >&2
    return 1
  }
  inventory_file=$(mktemp) || return 1
  if ! printf '%s\n' "$resources" > "$inventory_file"; then
    rm -f -- "$inventory_file"
    return 1
  fi
  python3 - "$record_file" "$inventory_file" <<'PY' || rc=$?
import base64
import json
import re
import sys

record_file, inventory_file = sys.argv[1:]
try:
    with open(inventory_file, encoding="utf-8") as source:
        resources = json.load(source)
    if not isinstance(resources, list):
        raise ValueError("inventory_not_array")
    inventory = {}
    for item in resources:
        if not isinstance(item, dict) or item.get("type") not in {"qemu", "lxc"}:
            continue
        raw_id = item.get("vmid", item.get("id"))
        if isinstance(raw_id, str) and "/" in raw_id:
            raw_id = raw_id.rsplit("/", 1)[-1]
        target_id = str(raw_id or "")
        if not re.fullmatch(r"[0-9]{1,9}", target_id):
            continue
        inventory.setdefault(target_id, []).append((
            "vm" if item["type"] == "qemu" else "lxc",
            str(item.get("node") or ""),
        ))
    def decode(value):
        return base64.b64decode(value.encode("ascii"), validate=True).decode("utf-8")
    with open(record_file, encoding="utf-8") as source:
        for line in source:
            fields = line.rstrip("\n").split("\t")
            if len(fields) < 12:
                raise ValueError("record_fields_invalid")
            target_id, target_type, target_node = decode(fields[0]), decode(fields[1]), decode(fields[11])
            check_status = decode(fields[8])
            if target_type not in {"vm", "lxc"} or not re.fullmatch(r"[0-9]{1,9}", target_id):
                continue
            if check_status == "history_only":
                continue
            matches = inventory.get(target_id, [])
            expected = (target_type, target_node)
            if len(matches) != 1 or matches[0] != expected:
                raise ValueError(f"owner_changed_or_ambiguous:{target_id}")
except (OSError, UnicodeError, ValueError, TypeError) as exc:
    print(f"STATUS_MODEL_OWNER_VALIDATION rejected reason={exc}", file=sys.stderr)
    raise SystemExit(1)
PY
  rm -f -- "$inventory_file"
  return "$rc"
}

STATUS_MODEL_FINISH() {
  local status_file="$STATUS_MODEL_FILE" record_file="$STATUS_MODEL_RECORD_FILE"
  local generation_file="$STATUS_MODEL_GENERATION_FILE"
  local status_lock_file="${status_file}.lock" status_lock_fd
  local local_package_mutation_quiescent=false
  local finish_context="" host_record_state=unknown fresh_package_count=unknown
  local remote_target_context=false remote_target_fresh_package_count=unknown
  local remote_target_context_reason=not_requested remote_target_quiescence=false
  local remote_target_id="${UU_REMOTE_TARGET_CHECK_TARGET_ID:-}"
  local remote_target_type="${UU_REMOTE_TARGET_CHECK_TARGET_KIND:-}"
  local remote_target_node="${UU_REMOTE_TARGET_CHECK_TARGET_NODE:-}"
  local persisted_completed_operation_id=none operation_id_state=unknown
  local completed_operation_id="${STATUS_MODEL_CHECK_COMPLETED_OPERATION_ID:-}"
  local quiescence_executed=false quiescence_result=skipped
  local quiescence_reason=not_applicable_no_host_record
  local external_inventory_context external_inventory_mode external_inventory_ids
  external_inventory_context=$(STATUS_MODEL_EXTERNAL_INVENTORY_CONTEXT) || external_inventory_context=$'unavailable\n'
  external_inventory_mode="${external_inventory_context%%$'\n'*}"
  if [[ "$external_inventory_context" == *$'\n'* ]]; then
    external_inventory_ids="${external_inventory_context#*$'\n'}"
  else
    external_inventory_ids=""
  fi
  [[ "$external_inventory_mode" == authoritative ]] || external_inventory_ids=""
  exec {status_lock_fd}>"$status_lock_file" || return 1
  if ! flock -x "$status_lock_fd"; then
    exec {status_lock_fd}>&-
    return 1
  fi
  if ! STATUS_MODEL_VALIDATE_RECORD_OWNERS "$record_file"; then
    flock -u "$status_lock_fd" || true
    exec {status_lock_fd}>&-
    return 46
  fi
  if finish_context=$(STATUS_MODEL_FINISH_CONTEXT "$record_file"); then
    IFS=$'\t' read -r host_record_state fresh_package_count persisted_completed_operation_id \
      operation_id_state <<< "$finish_context"
  else
    host_record_state=unknown
    fresh_package_count=unknown
    persisted_completed_operation_id=none
    operation_id_state=unreadable
  fi
  if [[ "$persisted_completed_operation_id" != none ]]; then
    if [[ -z "$completed_operation_id" || "$completed_operation_id" == "$persisted_completed_operation_id" ]]; then
      completed_operation_id="$persisted_completed_operation_id"
    else
      completed_operation_id=""
      operation_id_state=conflict
    fi
  fi
  if [[ "${UU_REMOTE_TARGET_CHECK_QUIESCENCE:-false}" == true ]]; then
    local remote_target_context_output=""
    remote_target_context_output=$(STATUS_MODEL_REMOTE_TARGET_CHECK_CONTEXT \
      "$record_file" "$remote_target_id" "$remote_target_type" "$remote_target_node") || \
      remote_target_context_output=$'false\tunknown\tcontext_validation_failed'
    IFS=$'\t' read -r remote_target_context remote_target_fresh_package_count \
      remote_target_context_reason <<< "$remote_target_context_output" || true
    if [[ "$remote_target_context" == true ]]; then
      if STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT /proc "$completed_operation_id"; then
        remote_target_quiescence=true
      else
        remote_target_context_reason=owner_node_mutation_unproven
      fi
    fi
  fi
  if [[ "$host_record_state" != false ]]; then
    quiescence_executed=true
    quiescence_reason=systemd_or_process_state_unproven
    if STATUS_MODEL_PACKAGE_MUTATION_QUIESCENT /proc "$completed_operation_id"; then
      local_package_mutation_quiescent=true
      quiescence_result=proven
      quiescence_reason=none
    else
      quiescence_result=unproven
    fi
  elif [[ "$host_record_state" == unknown ]]; then
    quiescence_reason=record_context_unreadable
  else
    # A target-only check has no host package record by design. Do not report
    # the absent host operation as a missing reservation or operation ID.
    operation_id_state=not_applicable
  fi
  printf 'STATUS_MODEL_QUIESCENCE executed=%s host_record=%s host_record_shell_hint=%s result=%s fresh_package_count=%s operation_id=%s reason=%s\n' \
    "$quiescence_executed" "$host_record_state" \
    "${STATUS_MODEL_HAS_HOST_RECORD:-false}" "$quiescence_result" "$fresh_package_count" \
    "$operation_id_state" "$quiescence_reason" >&2
  local external_inventory_count=0
  if [[ -n "$external_inventory_ids" ]]; then
    external_inventory_count=$(printf '%s\n' "$external_inventory_ids" | awk 'NF {count++} END {print count+0}')
  fi
  printf 'STATUS_MODEL_EXTERNAL_RETENTION mode=%s registered_count=%s\n' \
    "$external_inventory_mode" "$external_inventory_count" >&2
  if [[ "${UU_REMOTE_TARGET_CHECK_QUIESCENCE:-false}" == true ]]; then
    local remote_target_diag_target remote_target_diag_type remote_target_diag_node
    remote_target_diag_target="$remote_target_id"
    remote_target_diag_type="$remote_target_type"
    remote_target_diag_node="$remote_target_node"
    [[ "$remote_target_diag_target" =~ ^[0-9]{1,9}$ ]] || remote_target_diag_target=unknown
    [[ "$remote_target_diag_type" =~ ^(lxc|vm)$ ]] || remote_target_diag_type=unknown
    [[ "$remote_target_diag_node" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]] || remote_target_diag_node=unknown
    printf 'STATUS_MODEL_REMOTE_TARGET_QUIESCENCE executed=%s target_record=%s target=%s type=%s node=%s result=%s fresh_package_count=%s reason=%s\n' \
      "$([[ "$remote_target_context" == true ]] && printf true || printf false)" \
      "$([[ "$remote_target_context" == true ]] && printf true || printf false)" \
      "$remote_target_diag_target" "$remote_target_diag_type" "$remote_target_diag_node" \
      "$([[ "$remote_target_quiescence" == true ]] && printf proven || printf unproven)" \
      "$remote_target_fresh_package_count" "$remote_target_context_reason" >&2
    if [[ -n "${STATUS_MODEL_DIAGNOSTICS_FILE:-}" ]]; then
      printf 'STATUS_MODEL_REMOTE_TARGET_QUIESCENCE executed=%s target_record=%s target=%s type=%s node=%s result=%s fresh_package_count=%s reason=%s\n' \
        "$([[ "$remote_target_context" == true ]] && printf true || printf false)" \
        "$([[ "$remote_target_context" == true ]] && printf true || printf false)" \
        "$remote_target_diag_target" "$remote_target_diag_type" "$remote_target_diag_node" \
        "$([[ "$remote_target_quiescence" == true ]] && printf proven || printf unproven)" \
        "$remote_target_fresh_package_count" "$remote_target_context_reason" \
        >> "$STATUS_MODEL_DIAGNOSTICS_FILE" 2>/dev/null || true
      printf 'REMOTE_TARGET_CHECK_PHASE target=%s phase=package_quiescence_end executed=%s target_record=%s type=%s node=%s result=%s fresh_package_count=%s reason=%s\n' \
        "$remote_target_diag_target" \
        "$([[ "$remote_target_context" == true ]] && printf true || printf false)" \
        "$([[ "$remote_target_context" == true ]] && printf true || printf false)" \
        "$remote_target_diag_type" "$remote_target_diag_node" \
        "$([[ "$remote_target_quiescence" == true ]] && printf proven || printf unproven)" \
        "$remote_target_fresh_package_count" "$remote_target_context_reason" \
        >> "$STATUS_MODEL_DIAGNOSTICS_FILE" 2>/dev/null || true
    fi
  fi
  python3 - "$record_file" "$status_file" "${STATUS_MODEL_PARTIAL:-false}" \
    "$local_package_mutation_quiescent" "$generation_file" \
    "${UU_PROXMOX_TASK_GUARD_DIR:-${UU_JOB_STATE_DIR:-${UU_REMOTE_JOB_STATE_DIR:-/var/lib/ultimate-updater/jobs}}/proxmox-task-guards}" \
    "$remote_target_quiescence" "$remote_target_id" "$remote_target_type" "$remote_target_node" \
    "$external_inventory_mode" "$external_inventory_ids" <<'PY'
import base64
import copy
import json
import os
import re
import sys
import tempfile
from datetime import datetime, timezone

record_file, status_file, partial, local_package_mutation_quiescent, generation_file, task_guard_dir, \
    remote_target_quiescence, remote_target_id, remote_target_type, remote_target_node, \
    external_inventory_mode, external_inventory_ids = sys.argv[1:]
local_package_mutation_quiescent = local_package_mutation_quiescent == "true"
remote_target_quiescence = remote_target_quiescence == "true"
registered_external_ids = set(external_inventory_ids.splitlines())
generated_at = datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
targets = {}
existing_targets = {}
controller_check_snapshots = {}
rejected_package_results = []
try:
    with open(generation_file, encoding="utf-8") as source:
        candidate_snapshots = json.load(source)
    if isinstance(candidate_snapshots, dict):
        controller_check_snapshots = candidate_snapshots
except (OSError, ValueError, TypeError):
    controller_check_snapshots = {}

try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
    existing = payload.get("targets") if isinstance(payload, dict) else None
    if not isinstance(existing, list):
        raise ValueError("status file has no target list")
    existing_targets = {
        item.get("id"): item for item in existing
        if isinstance(item, dict) and item.get("id")
    }
    if partial == "true":
        # Target records contain nested dictionaries.  A shallow copy would
        # let the history-only merge mutate the preserved status in place.
        targets = copy.deepcopy(existing_targets)
except FileNotFoundError:
    pass
except (OSError, ValueError) as exc:
    # A partial capture must never turn an invalid global state into a
    # one-target snapshot. Leave the existing file untouched.
    if partial == "true":
        print(f"STATUS_MODEL_PARTIAL_REJECTED_EXISTING_STATE: {status_file}: {exc}", file=sys.stderr)
        raise SystemExit(94)

# Full check finalization normally rebuilds the target list. External targets
# are owned by their validated inventory, not by the Proxmox checker. Retain
# their entire prior records (including history and mutation provenance) until
# an authoritative inventory confirms removal. Do not refresh their package
# timestamps or counts here.
for target_id, item in existing_targets.items():
    if not isinstance(item, dict) or item.get("type") != "external":
        continue
    if external_inventory_mode == "authoritative" and target_id not in registered_external_ids:
        if partial == "true":
            targets.pop(target_id, None)
        continue
    if partial != "true":
        targets[target_id] = copy.deepcopy(item)

def decode(value):
    return base64.b64decode(value.encode()).decode()

def valid_timestamp(value):
    if not isinstance(value, str) or not value:
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return None
    return value if parsed.tzinfo is not None else None

def is_newer_or_equal(candidate, current):
    if not isinstance(current, dict) or current.get("status") in (None, "unknown"):
        return True
    candidate_time = candidate.get("timestamp")
    current_time = current.get("timestamp")
    if not candidate_time or not current_time:
        return True
    try:
        candidate_dt = datetime.fromisoformat(candidate_time.replace("Z", "+00:00"))
        current_dt = datetime.fromisoformat(current_time.replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return True
    return candidate_dt >= current_dt

def valid_generation(value):
    return type(value) is int and value >= 0

def valid_operation_id(value):
    return isinstance(value, str) and bool(re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", value))

def unresolved_proxmox_task_guard(target_id, target_type, target_node):
    if not isinstance(target_id, str) or not re.fullmatch(r"[0-9]{1,9}", target_id):
        return False, "none"
    path = os.path.join(task_guard_dir, f"target-{target_id}.json")
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(fd, encoding="utf-8") as source:
            guard = json.load(source)
    except FileNotFoundError:
        return False, "none"
    except (OSError, ValueError, TypeError):
        return True, "guard_unreadable"
    if not isinstance(guard, dict):
        return True, "guard_malformed"
    if (str(guard.get("target_id", "")) != target_id or
            guard.get("target_type") not in {"lxc", "vm", "guest"} or
            guard.get("target_type") not in {target_type, "guest"} or
            not isinstance(target_node, str) or not target_node or
            guard.get("owner_node") != target_node or
            not valid_operation_id(guard.get("operation_id")) or
            guard.get("schema_version") != 1 or
            guard.get("target_identity") != f"{guard.get('target_type')}:{target_id}@{target_node}" or
            not isinstance(guard.get("task_type"), str) or
            not re.fullmatch(r"[A-Za-z0-9_.-]{1,32}", guard.get("task_type", "")) or
            guard.get("verb") != guard.get("task_type") or
            guard.get("original_guest_state") not in {"running", "stopped", "unknown"} or
            not valid_timestamp(guard.get("started_at")) or
            type(guard.get("started_epoch")) is not int or guard.get("started_epoch") < 0 or
            guard.get("state") not in {"submitting", "submission-unknown", "task-running",
                                        "task-completed", "task-failed"}):
        return True, "guard_identity_or_state_invalid"
    task_terminal = guard.get("state") in {"task-completed", "task-failed"}
    upid = guard.get("upid")
    if upid is not None and (not isinstance(upid, str) or not re.fullmatch(
        r"UPID:[A-Za-z0-9][A-Za-z0-9.-]*:[0-9A-Fa-f]+:[0-9A-Fa-f]+:[0-9A-Fa-f]+:[A-Za-z0-9_-]+:[^:\s]*:[A-Za-z0-9_.@+-]+:", upid
    )):
        return True, "guard_upid_invalid"
    if task_terminal and (not isinstance(upid, str) or not isinstance(guard.get("exitstatus"), str) or
                          not guard.get("exitstatus") or
                          (guard.get("state") == "task-completed" and guard.get("exitstatus") != "OK") or
                          (guard.get("state") == "task-failed" and guard.get("exitstatus") == "OK")):
        return True, "guard_terminal_task_unproven"
    original_marker = guard.get("original_boot_marker")
    if original_marker is not None and (not isinstance(original_marker, str) or not re.fullmatch(
        r"[A-Za-z0-9._:-]{1,256}", original_marker
    )):
        return True, "guard_boot_marker_invalid"
    if (guard.get("state") in {"task-completed", "task-failed"} and
            guard.get("verification_state") == "guest-ready" and
            valid_timestamp(guard.get("verified_at")) and
            isinstance(guard.get("guest_boot_marker"), str) and
            re.fullmatch(r"[A-Za-z0-9._:-]{1,256}", guard.get("guest_boot_marker", ""))):
        if (guard.get("state") == "task-completed" and guard.get("verb") in {"reboot", "vzreboot", "qmreboot"} and
                guard.get("original_boot_marker") and
                guard.get("guest_boot_marker") == guard.get("original_boot_marker")):
            return True, "reboot_marker_unchanged"
        return False, "guest_ready"
    if (guard.get("state") in {"task-completed", "task-failed"} and
            guard.get("verification_state") == "guest-stopped" and
            valid_timestamp(guard.get("verified_at")) and
            guard.get("guest_boot_marker") == "stopped"):
        return False, "guest_stopped"
    return True, str(guard.get("state"))

def valid_package_result(status, reachable_value, updates_value, error_value, timestamp_value):
    if status not in {"ok", "updates_available"}:
        return False
    if reachable_value != "true" or error_value:
        return False
    if not re.fullmatch(r"[0-9]+", updates_value or ""):
        return False
    if timestamp_value != "now" and valid_timestamp(timestamp_value) is None:
        return False
    return True

def normalize_packages(value, expected_count=None):
    if not isinstance(value, list) or len(value) > 10000:
        return None
    if expected_count is not None and len(value) != expected_count:
        return None
    result = []
    for item in value:
        if not isinstance(item, dict) or set(item) != {"name", "old_version", "new_version"}:
            return None
        normalized = {}
        for key in ("name", "old_version", "new_version"):
            field = item.get(key)
            if (not isinstance(field, str) or not field or len(field) > 512 or
                    any(ord(char) < 32 for char in field)):
                return None
            normalized[key] = field
        result.append(normalized)
    return result

def controller_snapshot_validation_reason(snapshot, existing_record, checked_at):
    required = {
        "captured_at", "generation", "generation_present", "active", "active_present",
        "operation_id", "operation_present", "invalidated", "invalidated_present",
        "invalidated_at", "invalidated_at_present", "invalidation_reason",
        "invalidation_reason_present", "target_id", "target_type", "node",
        "owner_generation", "owner_generation_present",
    }
    if not isinstance(snapshot, dict):
        return "missing"
    if not required.issubset(snapshot):
        return "incomplete"
    if not isinstance(existing_record, dict):
        return "target_missing"
    target_id = existing_record.get("id")
    target_type = existing_record.get("type")
    node = existing_record.get("node")
    valid_target_identity = (
        target_type == "host" and target_id == f"host:{node}"
        if isinstance(node, str) and node else False
    )
    if target_type in {"lxc", "vm"}:
        valid_target_identity = (
            isinstance(target_id, str) and re.fullmatch(r"[0-9]{1,9}", target_id) is not None and
            isinstance(node, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,62}", node) is not None
        )
    if (snapshot.get("target_id") != target_id or snapshot.get("target_type") != target_type
            or not valid_target_identity or snapshot.get("node") != node):
        return "identity_mismatch"
    captured_at = valid_timestamp(snapshot.get("captured_at"))
    checked_stamp = valid_timestamp(checked_at)
    if captured_at is None:
        return "capture_timestamp_invalid"
    if checked_stamp is None:
        return "check_timestamp_invalid"
    try:
        captured_dt = datetime.fromisoformat(captured_at.replace("Z", "+00:00"))
        checked_dt = datetime.fromisoformat(checked_stamp.replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return "timestamp_invalid"
    if checked_dt.astimezone(timezone.utc) <= captured_dt.astimezone(timezone.utc):
        return "check_not_after_snapshot"

    # A reservation is written before the worker/unit is dispatched. Give
    # that start path a bounded grace period, even when systemd has not yet
    # published the unit or process. The mutation timestamp is controller
    # state, so compare it with the controller snapshot time (not a remote
    # host's potentially skewed wall clock).
    invalidation_reason_present = snapshot.get("invalidation_reason_present")
    if type(invalidation_reason_present) is not bool:
        return "snapshot_presence_invalid"
    owner_reconciliation_invalidation = (
        target_type in {"lxc", "vm"} and
        invalidation_reason_present is True and
        snapshot.get("invalidation_reason") == "guest_owner_changed" and
        snapshot.get("invalidated_present") is True and
        snapshot.get("invalidated") is True and
        snapshot.get("active_present") is True and
        snapshot.get("active") is False and
        snapshot.get("owner_generation_present") is True and
        type(snapshot.get("owner_generation")) is int and
        snapshot.get("owner_generation", 0) > 0
    )
    reservation_value = snapshot.get("invalidated_at")
    if snapshot.get("invalidated_at_present") is True:
        reservation_stamp = valid_timestamp(reservation_value)
        if reservation_stamp is None:
            return "invalidation_timestamp_invalid"
    else:
        operation = snapshot.get("operation_id")
        match = re.fullmatch(r"uu-op-(\d{8}T\d{15})-[0-9]+-[0-9]+", operation or "")
        if not match:
            return "reservation_identity_invalid"
        try:
            second = datetime.strptime(match.group(1)[:15], "%Y%m%dT%H%M%S").replace(tzinfo=timezone.utc)
            reservation_stamp = (
                second.replace(microsecond=int(match.group(1)[15:21]))
                .isoformat(timespec="microseconds").replace("+00:00", "Z")
            )
        except (TypeError, ValueError):
            return "reservation_identity_invalid"
    try:
        reservation_dt = datetime.fromisoformat(reservation_stamp.replace("Z", "+00:00"))
    except (AttributeError, TypeError, ValueError):
        return "reservation_timestamp_invalid"
    if (reservation_dt.tzinfo is None or
            (not owner_reconciliation_invalidation and
             (captured_dt.astimezone(timezone.utc) - reservation_dt.astimezone(timezone.utc)).total_seconds() < 60)):
        return "reservation_grace_active"

    comparisons = (
        ("generation", "generation_present", "package_mutation_generation", 0),
        ("owner_generation", "owner_generation_present", "owner_generation", 0),
        ("active", "active_present", "package_mutation_in_progress", False),
        ("operation_id", "operation_present", "package_mutation_operation_id", None),
        ("invalidated", "invalidated_present", "package_data_invalidated", None),
        ("invalidated_at", "invalidated_at_present", "package_data_invalidated_at", None),
        ("invalidation_reason", "invalidation_reason_present", "package_data_invalidation_reason", None),
    )
    for snapshot_value, snapshot_presence, record_key, default in comparisons:
        present = snapshot.get(snapshot_presence)
        if type(present) is not bool:
            return "snapshot_presence_invalid"
        # A missing owner_generation in a legacy status file is the same
        # logical epoch as an explicitly initialized zero.  Its materialized
        # presence must not invalidate an otherwise unchanged check snapshot.
        if record_key == "owner_generation":
            present = True
        record_present = record_key in existing_record or record_key == "owner_generation"
        if present != record_present:
            return "snapshot_state_changed"
        value = existing_record.get(record_key, default)
        if present and value != snapshot.get(snapshot_value):
            return "snapshot_state_changed"
    if snapshot["generation_present"] and not valid_generation(snapshot["generation"]):
        return "snapshot_generation_invalid"
    if (type(snapshot["owner_generation"]) is not int or snapshot["owner_generation"] < 0):
        return "snapshot_owner_generation_invalid"
    if snapshot["active_present"] and type(snapshot["active"]) is not bool:
        return "snapshot_mutation_state_invalid"
    if snapshot["invalidated_present"] and type(snapshot["invalidated"]) is not bool:
        return "snapshot_invalidation_state_invalid"
    if snapshot["operation_present"] and not valid_operation_id(snapshot["operation_id"]):
        return "snapshot_operation_id_invalid"
    return "none"

with open(record_file, encoding="utf-8") as records:
    for line in records:
        fields = line.rstrip("\n").split("\t")
        if len(fields) not in (12, 13, 14, 15, 16, 17, 18, 19, 20):
            raise ValueError("invalid status record")
        (target_id, target_type, transport, reachable, os_name, updater,
         updates, reboot_required, check_status, error_code, error_message,
         node, *optional_fields) = map(decode, fields)
        imported_last_update = None
        normal_updates = security_updates = None
        security_split_supported = None
        windows_update = None
        imported_skip_reason = None
        imported_last_check = None
        imported_package_checked_at = None
        imported_package_data_invalidated = None
        imported_package_data_invalidated_present = False
        imported_package_data_invalidated_at = None
        imported_package_check_generation = None
        imported_package_check_generation_present = False
        imported_package_check_started_during_mutation = None
        imported_package_check_started_during_mutation_present = False
        imported_package_mutation_operation_id = None
        imported_package_mutation_operation_id_present = False
        imported_packages = None
        imported_packages_present = False
        imported_package_mutation_quiescent = None
        imported_package_mutation_quiescent_present = False
        imported_package_mutation_quiescent_at = None
        controller_check_snapshot = None
        imported_remote_target_check_context = None
        imported_status_metadata = False

        def parse_json_field(value):
            if not value:
                return None, None, None, None
            try:
                parsed = json.loads(value)
            except (TypeError, ValueError):
                # Optional remote metadata must not make the complete target
                # record unimportable.  Core status fields remain usable.
                return None, None, None, None
            if (isinstance(parsed, dict) and parsed and
                    not set(parsed) - {"source", "last_check", "package_checked_at",
                                       "package_data_invalidated", "package_data_invalidated_at",
                                       "package_data_invalidated_present",
                                       "package_check_generation", "package_check_generation_present",
                                       "package_check_started_during_mutation",
                                       "package_check_started_during_mutation_present",
                                       "package_check_completed_operation_id",
                                       "package_mutation_operation_id",
                                       "package_mutation_operation_id_present",
                                       "package_mutation_quiescent",
                                       "package_mutation_quiescent_present",
                                       "package_mutation_quiescent_at",
                                       "remote_target_check_context",
                                       "controller_check_snapshot",
                                       "packages", "packages_present"}):
                return None, None, None, parsed
            if isinstance(parsed, dict) and isinstance(parsed.get("history"), list):
                return None, parsed, None, None
            if (isinstance(parsed, dict) and
                    not set(parsed) - {"code", "message"} and
                    isinstance(parsed.get("code"), str) and parsed.get("code")):
                code = parsed["code"]
                message = parsed.get("message")
                if len(code) <= 128 and (message is None or
                                         isinstance(message, str) and len(message) <= 2048):
                    return None, None, {"code": code, "message": message}, None
            return parsed, None, None, None

        def nullable_int(value):
            if value in ("", "null"):
                return None
            if not re.fullmatch(r"-?\d+", value):
                raise ValueError("invalid numeric optional status field")
            return int(value)

        def is_json_field(value):
            return value.lstrip().startswith(("{", "["))

        # Optional fields have had several compatible layouts over time:
        # name,last_update and name,normal_updates,security_updates,
        # security_split_supported,last_update,windows_update,skip_reason,
        # plus source timestamp metadata. Parse by shape, not by blindly
        # converting every field to an integer, so old records remain
        # importable when both JSON objects are present.
        name = optional_fields[0] if optional_fields else ""
        cursor = 1
        split_fields = False
        if cursor < len(optional_fields) and is_json_field(optional_fields[cursor]):
            imported_last_update, windows_update, imported_skip_reason, metadata = parse_json_field(optional_fields[cursor])
            if metadata:
                imported_last_check = metadata.get("last_check")
                imported_package_checked_at = metadata.get("package_checked_at")
                imported_package_data_invalidated = metadata.get("package_data_invalidated")
                imported_package_data_invalidated_present = metadata.get("package_data_invalidated_present") is True
                imported_package_data_invalidated_at = metadata.get("package_data_invalidated_at")
                imported_package_check_generation = metadata.get("package_check_generation")
                imported_package_check_generation_present = metadata.get("package_check_generation_present") is True
                imported_package_check_started_during_mutation = metadata.get("package_check_started_during_mutation")
                imported_package_check_started_during_mutation_present = metadata.get(
                    "package_check_started_during_mutation_present"
                ) is True
                imported_package_mutation_operation_id = metadata.get("package_mutation_operation_id")
                imported_package_mutation_operation_id_present = metadata.get(
                    "package_mutation_operation_id_present"
                ) is True
                imported_packages = metadata.get("packages")
                imported_packages_present = metadata.get("packages_present") is True or "packages" in metadata
                imported_package_mutation_quiescent = metadata.get("package_mutation_quiescent")
                imported_package_mutation_quiescent_present = metadata.get(
                    "package_mutation_quiescent_present"
                ) is True
                imported_package_mutation_quiescent_at = metadata.get("package_mutation_quiescent_at")
                controller_check_snapshot = metadata.get("controller_check_snapshot")
                imported_remote_target_check_context = metadata.get("remote_target_check_context")
                imported_status_metadata = metadata.get("source") == "status_import"
            cursor += 1
        else:
            if cursor < len(optional_fields):
                normal_updates = nullable_int(optional_fields[cursor])
                split_fields = True
                cursor += 1
            if cursor < len(optional_fields) and is_json_field(optional_fields[cursor]):
                imported_last_update, windows_update, imported_skip_reason, metadata = parse_json_field(optional_fields[cursor])
                if metadata:
                    imported_last_check = metadata.get("last_check")
                    imported_package_checked_at = metadata.get("package_checked_at")
                    imported_package_data_invalidated = metadata.get("package_data_invalidated")
                    imported_package_data_invalidated_present = metadata.get("package_data_invalidated_present") is True
                    imported_package_data_invalidated_at = metadata.get("package_data_invalidated_at")
                    imported_package_check_generation = metadata.get("package_check_generation")
                    imported_package_check_generation_present = metadata.get("package_check_generation_present") is True
                    imported_package_check_started_during_mutation = metadata.get("package_check_started_during_mutation")
                    imported_package_check_started_during_mutation_present = metadata.get(
                        "package_check_started_during_mutation_present"
                    ) is True
                    imported_package_mutation_operation_id = metadata.get("package_mutation_operation_id")
                    imported_package_mutation_operation_id_present = metadata.get(
                        "package_mutation_operation_id_present"
                    ) is True
                    imported_packages = metadata.get("packages")
                    imported_packages_present = metadata.get("packages_present") is True or "packages" in metadata
                    imported_package_mutation_quiescent = metadata.get("package_mutation_quiescent")
                    imported_package_mutation_quiescent_present = metadata.get(
                        "package_mutation_quiescent_present"
                    ) is True
                    imported_package_mutation_quiescent_at = metadata.get("package_mutation_quiescent_at")
                    controller_check_snapshot = metadata.get("controller_check_snapshot")
                    imported_remote_target_check_context = metadata.get("remote_target_check_context")
                    imported_status_metadata = metadata.get("source") == "status_import"
                cursor += 1
            elif cursor < len(optional_fields):
                security_updates = nullable_int(optional_fields[cursor])
                cursor += 1
            if cursor < len(optional_fields) and optional_fields[cursor] in ("true", "false"):
                security_split_supported = optional_fields[cursor] == "true"
                cursor += 1
            while cursor < len(optional_fields):
                candidate_last, candidate_windows, candidate_skip, metadata = parse_json_field(optional_fields[cursor])
                if candidate_windows is not None:
                    windows_update = candidate_windows
                elif candidate_skip is not None:
                    imported_skip_reason = candidate_skip
                elif metadata is not None:
                    imported_last_check = metadata.get("last_check")
                    imported_package_checked_at = metadata.get("package_checked_at")
                    imported_package_data_invalidated = metadata.get("package_data_invalidated")
                    imported_package_data_invalidated_present = metadata.get("package_data_invalidated_present") is True
                    imported_package_data_invalidated_at = metadata.get("package_data_invalidated_at")
                    imported_package_check_generation = metadata.get("package_check_generation")
                    imported_package_check_generation_present = metadata.get("package_check_generation_present") is True
                    imported_package_check_started_during_mutation = metadata.get("package_check_started_during_mutation")
                    imported_package_check_started_during_mutation_present = metadata.get(
                        "package_check_started_during_mutation_present"
                    ) is True
                    imported_package_mutation_operation_id = metadata.get("package_mutation_operation_id")
                    imported_package_mutation_operation_id_present = metadata.get(
                        "package_mutation_operation_id_present"
                    ) is True
                    imported_packages = metadata.get("packages")
                    imported_packages_present = metadata.get("packages_present") is True or "packages" in metadata
                    imported_package_mutation_quiescent = metadata.get("package_mutation_quiescent")
                    imported_package_mutation_quiescent_present = metadata.get(
                        "package_mutation_quiescent_present"
                    ) is True
                    imported_package_mutation_quiescent_at = metadata.get("package_mutation_quiescent_at")
                    controller_check_snapshot = metadata.get("controller_check_snapshot")
                    imported_remote_target_check_context = metadata.get("remote_target_check_context")
                    imported_status_metadata = metadata.get("source") == "status_import"
                elif imported_last_update is None:
                    imported_last_update = candidate_last
                cursor += 1
        available = None if updates in ("", "null") else int(updates)
        reboot = None if reboot_required in ("", "null") else reboot_required == "true"
        error = None
        skip_reason = None
        neutral_skip_codes = {
            "STOPPED_READ_ONLY", "PAUSED_READ_ONLY", "RUNNING_DISABLED",
            "CHECK_DISABLED", "CHECK_WITH_HOST_DISABLED", "NETWORK_UNAVAILABLE",
            "UNSUPPORTED_GUEST_OS", "NO_SUPPORTED_TRANSPORT", "TEMPLATE_TARGET",
        }
        # A stopped/paused target in a read-only inventory was intentionally
        # not checked.  Its explanatory record is neutral metadata, not a
        # current failure.  Keep actual errors as errors even for a neutral
        # check_status.
        neutral_check = check_status in ("not_checked", "skipped", "stopped")
        if neutral_check and error_code in neutral_skip_codes:
            skip_reason = {"code": error_code, "message": error_message or None}
        elif (error_code or error_message):
            error = {"code": error_code or None, "message": error_message or None}
        if neutral_check and imported_skip_reason is not None:
            skip_reason = imported_skip_reason
            error = None
        record = targets.setdefault(target_id, {})
        existing_record = existing_targets.get(target_id, {})
        if isinstance(existing_record, dict):
            existing_type = existing_record.get("type")
            existing_node = existing_record.get("node")
            if existing_type and target_type and existing_type != target_type:
                raise ValueError(f"target identity mismatch for {target_id}: type")
            if existing_type == "external" and target_type == "external" and existing_node not in (None, ""):
                raise ValueError(f"target identity mismatch for {target_id}: external node")
            if existing_node and check_status != "history_only" and (not node or existing_node != node):
                raise ValueError(f"target identity mismatch for {target_id}: node")
        if imported_status_metadata and target_type in {"lxc", "vm"}:
            owner_snapshot = controller_check_snapshot or controller_check_snapshots.get(target_id)
            if isinstance(owner_snapshot, dict):
                expected_epoch = owner_snapshot.get("owner_generation", 0)
                expected_present = owner_snapshot.get("owner_generation_present", False)
                existing_epoch = existing_record.get("owner_generation", 0) if isinstance(existing_record, dict) else 0
                if (type(expected_epoch) is not int or expected_epoch < 0 or
                        type(expected_present) is not bool or
                        type(existing_epoch) is not int or existing_epoch < 0 or
                        expected_epoch != existing_epoch):
                    print(
                        f"STATUS_MODEL_IMPORT_REJECTED target={target_id} reason=owner_generation_changed",
                        file=sys.stderr,
                    )
                    continue
        if target_type in {"lxc", "vm"}:
            owner_generation = existing_record.get("owner_generation", 0) if isinstance(existing_record, dict) else 0
            if type(owner_generation) is not int or owner_generation < 0:
                raise ValueError(f"target owner generation is invalid for {target_id}")
            record["owner_generation"] = owner_generation
        task_guard_blocked, task_guard_state = unresolved_proxmox_task_guard(
            target_id, target_type, node
        )
        record.update({
            "id": target_id,
            "type": target_type or None,
            "transport": transport or None,
            "reachable": None if reachable in ("", "null") else reachable == "true",
            "os": os_name or None,
            "os_version": None,
            "updater": updater or None,
            "updates": {"available": available},
            **({"normal_updates": normal_updates} if split_fields else {}),
            **({"security_updates": security_updates} if split_fields else {}),
            "reboot_required": reboot,
            "last_check": (
                valid_timestamp(imported_last_check)
                if valid_timestamp(imported_last_check)
                else existing_record.get("last_check") if imported_status_metadata and isinstance(existing_record, dict)
                else None if imported_status_metadata else generated_at
            ),
            "check_status": check_status or "not_checked",
            "error": error,
            "skip_reason": skip_reason,
            "node": node or None,
            "security_split_supported": security_split_supported
            if security_split_supported is not None else (
                updater == "apt" or security_updates is not None
            ),
        })
        if isinstance(existing_record, dict) and "owner_generation" in existing_record:
            record["owner_generation"] = existing_record.get("owner_generation")
        if target_type == "host":
            # A quiescence proof is scoped to one successful host package
            # observation. Never let a previous proof survive a later check.
            record["package_mutation_quiescent"] = False
            record.pop("package_mutation_quiescent_at", None)
        existing_package_checked_at = existing_record.get("package_checked_at") if isinstance(existing_record, dict) else None
        if isinstance(existing_package_checked_at, str) and existing_package_checked_at:
            record["package_checked_at"] = existing_package_checked_at
        existing_invalidated = (
            existing_record.get("package_data_invalidated") is True
            if isinstance(existing_record, dict) else False
        )
        existing_invalidated_at = (
            valid_timestamp(existing_record.get("package_data_invalidated_at"))
            if isinstance(existing_record, dict) else None
        )
        existing_invalidated_at_present = (
            isinstance(existing_record, dict) and
            "package_data_invalidated_at" in existing_record
        )
        existing_generation_present = (
            isinstance(existing_record, dict) and
            "package_mutation_generation" in existing_record
        )
        existing_generation = (
            existing_record.get("package_mutation_generation")
            if existing_generation_present else 0
        )
        existing_generation_valid = (
            not existing_generation_present or valid_generation(existing_generation)
        )
        if not existing_generation_valid:
            existing_generation = 0
        existing_mutation_active_present = (
            isinstance(existing_record, dict) and
            "package_mutation_in_progress" in existing_record
        )
        existing_mutation_active_valid = (
            not existing_mutation_active_present or
            type(existing_record.get("package_mutation_in_progress")) is bool
        )
        existing_mutation_active = (
            existing_record.get("package_mutation_in_progress") is True
            if isinstance(existing_record, dict) else False
        )
        existing_operation_present = (
            isinstance(existing_record, dict) and
            "package_mutation_operation_id" in existing_record
        )
        existing_operation_id = (
            existing_record.get("package_mutation_operation_id")
            if existing_operation_present else None
        )
        existing_operation_valid = (
            not existing_operation_present or valid_operation_id(existing_operation_id)
        )
        if isinstance(existing_record, dict) and "package_data_invalidated" in existing_record:
            record["package_data_invalidated"] = existing_record.get("package_data_invalidated")
        if isinstance(existing_record, dict) and valid_generation(existing_record.get("package_mutation_generation")):
            record["package_mutation_generation"] = existing_record["package_mutation_generation"]
        if isinstance(existing_record, dict) and type(existing_record.get("package_mutation_in_progress")) is bool:
            record["package_mutation_in_progress"] = existing_record["package_mutation_in_progress"]
        if isinstance(existing_record, dict) and "package_mutation_operation_id" in existing_record:
            record["package_mutation_operation_id"] = existing_record["package_mutation_operation_id"]
        if existing_invalidated_at and record.get("package_data_invalidated") is True:
            record["package_data_invalidated_at"] = existing_invalidated_at
        if (existing_invalidated and isinstance(existing_record, dict) and
                "package_data_invalidation_reason" in existing_record):
            record["package_data_invalidation_reason"] = existing_record["package_data_invalidation_reason"]
        incoming_generation = imported_package_check_generation
        incoming_started_during_mutation = imported_package_check_started_during_mutation
        generation_matches = valid_generation(incoming_generation) and incoming_generation == existing_generation
        incoming_operation_id = imported_package_mutation_operation_id
        incoming_operation_valid = (
            not imported_package_mutation_operation_id_present or
            valid_operation_id(incoming_operation_id)
        )
        operation_matches = (
            existing_operation_valid and incoming_operation_valid and
            existing_operation_present and imported_package_mutation_operation_id_present and
            existing_operation_id == incoming_operation_id
        )
        package_timestamp = None
        if isinstance(imported_package_checked_at, str) and imported_package_checked_at:
            package_timestamp = (
                datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")
                if imported_package_checked_at == "now" else valid_timestamp(imported_package_checked_at)
            )
        package_result_ok = valid_package_result(
            check_status, reachable, updates, error_code or error_message, imported_package_checked_at
        )
        controller_snapshot = (
            controller_check_snapshot if imported_status_metadata else
            controller_check_snapshots.get(target_id)
        )
        controller_snapshot_required = existing_invalidated
        if controller_snapshot_required:
            controller_snapshot_reason = controller_snapshot_validation_reason(
                controller_snapshot, existing_record, package_timestamp
            )
            controller_snapshot_unchanged = controller_snapshot_reason == "none"
            controller_snapshot_state = str(controller_snapshot_unchanged).lower()
        else:
            # Normal checks with no outstanding invalidation do not need a
            # mutation-reservation snapshot. Avoid presenting an irrelevant
            # missing operation ID as an identity or reservation failure.
            controller_snapshot_reason = "not_required"
            controller_snapshot_unchanged = True
            controller_snapshot_state = "not_required"
        remote_target_check_context_valid = (
            imported_status_metadata and
            isinstance(imported_remote_target_check_context, dict) and
            imported_remote_target_check_context == {
                "id": target_id, "type": target_type, "node": node,
            }
        )
        if imported_status_metadata:
            package_quiescence_proven = (
                imported_package_mutation_quiescent_present and
                imported_package_mutation_quiescent is True and
                imported_package_mutation_quiescent_at == package_timestamp
            )
            if target_type in {"lxc", "vm"}:
                package_quiescence_proven = package_quiescence_proven and remote_target_check_context_valid
        else:
            package_quiescence_proven = target_type == "host" and local_package_mutation_quiescent
        imported_provenance_valid = (
            not imported_status_metadata or (
                imported_package_data_invalidated_present and
                type(imported_package_data_invalidated) is bool and
                imported_package_check_generation_present and
                valid_generation(incoming_generation) and
                imported_package_check_started_during_mutation_present and
                type(incoming_started_during_mutation) is bool and
                incoming_operation_valid
            )
        )
        # A remote worker has its own mutation generation.  It is not
        # comparable to the controller generation.  A remote post-check can
        # therefore complete a controller reservation only through the
        # persisted operation ID, exact target identity (checked above), and
        # an explicit inactive/validated source result.
        remote_operation_completion = (
            imported_status_metadata and package_result_ok and
            existing_operation_present and operation_matches and
            imported_package_check_generation_present and valid_generation(incoming_generation) and
            imported_package_check_started_during_mutation_present and
            incoming_started_during_mutation is False and
            imported_package_data_invalidated_present and
            imported_package_data_invalidated is False
        )
        fresh_after_invalidation = True
        if existing_invalidated_at:
            try:
                checked_stamp = datetime.fromisoformat(str(package_timestamp).replace("Z", "+00:00"))
                invalidated_stamp = datetime.fromisoformat(existing_invalidated_at.replace("Z", "+00:00"))
                fresh_after_invalidation = (
                    checked_stamp.tzinfo is not None and invalidated_stamp.tzinfo is not None and
                    checked_stamp.astimezone(timezone.utc) > invalidated_stamp.astimezone(timezone.utc)
                )
            except (TypeError, ValueError):
                fresh_after_invalidation = False
        elif existing_invalidated_at_present:
            # A present but malformed invalidation timestamp cannot be used
            # to establish that this observation came after the invalidation.
            fresh_after_invalidation = False
        else:
            # Older status records may predate package_data_invalidated_at.
            # In that case the prior package observation is the only safe
            # freshness floor; without one, an orphan marker stays fail-closed.
            try:
                checked_stamp = datetime.fromisoformat(str(package_timestamp).replace("Z", "+00:00"))
                prior_checked_stamp = datetime.fromisoformat(
                    str(existing_package_checked_at).replace("Z", "+00:00")
                )
                fresh_after_invalidation = (
                    isinstance(existing_package_checked_at, str) and
                    checked_stamp.tzinfo is not None and prior_checked_stamp.tzinfo is not None and
                    checked_stamp.astimezone(timezone.utc) > prior_checked_stamp.astimezone(timezone.utc)
                )
            except (TypeError, ValueError):
                fresh_after_invalidation = False
        local_quiescent_invalidation_clear = (
            not imported_status_metadata and target_type == "host" and
            existing_invalidated and package_result_ok and package_quiescence_proven and
            controller_snapshot_unchanged and incoming_started_during_mutation is False and
            imported_package_data_invalidated is False and fresh_after_invalidation
        )
        remote_quiescent_invalidation_clear = (
            imported_status_metadata and target_type == "host" and
            existing_invalidated and package_result_ok and package_quiescence_proven and
            controller_snapshot_unchanged and incoming_started_during_mutation is False and
            imported_package_data_invalidated_present and imported_package_data_invalidated is False and
            imported_provenance_valid and fresh_after_invalidation
        )
        remote_guest_quiescent_invalidation_clear = (
            imported_status_metadata and target_type in {"lxc", "vm"} and
            remote_target_check_context_valid and existing_invalidated and package_result_ok and
            package_quiescence_proven and controller_snapshot_unchanged and
            incoming_started_during_mutation is False and
            imported_package_data_invalidated_present and imported_package_data_invalidated is False and
            imported_provenance_valid and fresh_after_invalidation
        )
        quiescent_invalidation_clear = (
            local_quiescent_invalidation_clear or remote_quiescent_invalidation_clear or
            remote_guest_quiescent_invalidation_clear
        )
        # Controller and remote workers maintain independent generations. A
        # matching number is therefore only meaningful for a local check.
        # Remote operation completion is authorized by the exact operation ID
        # and target identity above. An inactive orphan marker can instead be
        # repaired by a fresh, fully-provenanced observation after the known
        # invalidation time (or prior check time for legacy records).
        # A fresh, fully-provenanced observation may repair an orphaned
        # invalidation once the controller already knows that no mutation is
        # active.  Old timestamps and a retained operation ID are historical
        # metadata; neither means that a mutation is still running.  An active
        # active or malformed reservation remains fail-closed unless the
        # exact remote-operation handback above completes it.
        inactive_invalidation_clear = (
            existing_invalidated and imported_status_metadata and
            existing_mutation_active_present and existing_mutation_active_valid and
            not existing_mutation_active and
            incoming_started_during_mutation is False and
            imported_package_data_invalidated_present and
            imported_package_data_invalidated is False and
            imported_provenance_valid and package_result_ok and fresh_after_invalidation and
            controller_snapshot_unchanged and package_quiescence_proven
        )
        if existing_invalidated:
            invalidation_clear_allowed = (
                remote_operation_completion if imported_status_metadata else generation_matches
            ) or inactive_invalidation_clear or quiescent_invalidation_clear
        else:
            invalidation_clear_allowed = True
        package_result_safe = (
            check_status != "history_only" and package_result_ok and
            incoming_started_during_mutation is not True and
            (not existing_mutation_active or remote_operation_completion or quiescent_invalidation_clear) and
            existing_generation_valid and
            existing_mutation_active_valid and
            existing_operation_valid and
            valid_generation(incoming_generation) and
            imported_provenance_valid and
            invalidation_clear_allowed and
            not task_guard_blocked
        )
        remote_target_quiescence_valid = (
            remote_target_quiescence and
            target_id == remote_target_id and target_type == remote_target_type and
            node == remote_target_node and package_result_safe and package_result_ok and
            incoming_started_during_mutation is False and package_timestamp is not None and
            not task_guard_blocked
        )
        if remote_target_quiescence_valid:
            # This proof is emitted only after the remote check finalizer has
            # verified the owner-node process/systemd state and this merge has
            # verified that the guest's persisted Proxmox task guard is
            # terminal and the target identity matches the request.
            record["package_mutation_quiescent"] = True
            record["package_mutation_quiescent_at"] = package_timestamp
        if target_type in {"host", "lxc", "vm"} and (
            existing_invalidated or imported_status_metadata and package_result_ok
        ):
            if not existing_invalidated:
                reconciliation = "not_required"
                reconciliation_reason = "none"
                reconciliation_path = "none"
            elif package_result_safe:
                reconciliation = "cleared"
                reconciliation_reason = "none"
                if remote_operation_completion:
                    reconciliation_path = "operation_id_completion"
                elif inactive_invalidation_clear:
                    reconciliation_path = "inactive_marker_quiescence"
                elif quiescent_invalidation_clear:
                    reconciliation_path = "quiescent_snapshot"
                elif generation_matches:
                    reconciliation_path = "local_generation"
                else:
                    reconciliation_path = "validated_result"
            else:
                reconciliation = "preserved"
                reconciliation_path = "blocked"
                if not imported_status_metadata:
                    reconciliation_reason = "import_context_missing"
                elif not package_result_ok:
                    reconciliation_reason = "package_result_invalid"
                elif not package_quiescence_proven:
                    reconciliation_reason = "remote_quiescence_unproven"
                elif incoming_started_during_mutation is not False:
                    reconciliation_reason = "check_mutation_state_unproven"
                elif not imported_provenance_valid:
                    reconciliation_reason = "remote_provenance_invalid"
                elif not fresh_after_invalidation:
                    reconciliation_reason = "observation_not_newer_than_invalidation"
                elif not controller_snapshot_unchanged:
                    reconciliation_reason = controller_snapshot_reason
                elif not invalidation_clear_allowed:
                    reconciliation_reason = "invalidation_not_reconciled"
                elif existing_mutation_active:
                    reconciliation_reason = "mutation_still_reserved"
                elif task_guard_blocked:
                    reconciliation_reason = f"proxmox_task_unresolved:{task_guard_state}"
                else:
                    reconciliation_reason = "safety_gate_rejected"
            package_count_for_log = updates if re.fullmatch(r"[0-9]+", updates or "") else "unknown"
            safe_target_id = target_id if re.fullmatch(r"[A-Za-z0-9_.:-]{1,256}", target_id or "") else "invalid"
            print(
                "PACKAGE_STATUS_RECONCILIATION "
                f"target={safe_target_id} "
                f"controller_snapshot_unchanged={controller_snapshot_state} "
                f"snapshot_reason={controller_snapshot_reason} "
                f"remote_quiescence={'proven' if package_quiescence_proven else 'unproven'} "
                f"fresh_package_count={package_count_for_log} "
                f"invalidation={reconciliation} path={reconciliation_path} reason={reconciliation_reason}",
                file=sys.stderr,
            )
        if package_result_ok and not package_result_safe and isinstance(existing_record, dict):
            # A result from before/during a mutation is an observation, not a
            # new package state. Preserve the previous package provenance.
            for key in ("updates", "normal_updates", "security_updates", "packages", "package_checked_at",
                        "package_mutation_generation", "package_mutation_in_progress",
                        "package_mutation_operation_id", "package_data_invalidated", "package_data_invalidated_at",
                        "package_data_invalidation_reason"):
                if key in existing_record:
                    record[key] = copy.deepcopy(existing_record[key])
        elif package_result_safe and package_timestamp is not None:
            incoming_available = int(updates) if re.fullmatch(r"[0-9]+", updates or "") else None
            record["package_checked_at"] = package_timestamp
            record["package_mutation_generation"] = (
                existing_generation if remote_operation_completion or inactive_invalidation_clear or
                quiescent_invalidation_clear else (
                    incoming_generation if valid_generation(incoming_generation) else existing_generation
                )
            )
            record["package_mutation_in_progress"] = False
            record["package_data_invalidated"] = False
            record.pop("package_data_invalidated_at", None)
            record.pop("package_data_invalidation_reason", None)
            if inactive_invalidation_clear or quiescent_invalidation_clear:
                # This operation marker belongs to an orphaned reservation:
                # an unchanged controller snapshot and a fresh, successful
                # host check independently prove that no mutation is active.
                # Do not retain a stale operation ID that could make the
                # repaired target look reserved again.
                record.pop("package_mutation_operation_id", None)
            if target_type in {"host", "lxc", "vm"} and package_quiescence_proven:
                record["package_mutation_quiescent"] = True
                record["package_mutation_quiescent_at"] = package_timestamp
            normalized_packages = normalize_packages(
                imported_packages, incoming_available
            ) if imported_packages_present else None
            # A successful check without a complete package-detail result is
            # still a valid count check, but it must not inherit an old list.
            record["packages"] = normalized_packages
        elif check_status != "history_only" and isinstance(existing_record, dict):
            # A neutral skip or a failed observation is not a package result.
            # Preserve the last known package data instead of replacing it with
            # null counts and a newer observation timestamp.
            for key in ("updates", "normal_updates", "security_updates", "packages", "package_checked_at",
                        "package_mutation_generation", "package_mutation_in_progress",
                        "package_mutation_operation_id", "package_data_invalidated", "package_data_invalidated_at",
                        "package_data_invalidation_reason"):
                if key in existing_record:
                    record[key] = copy.deepcopy(existing_record[key])

        if package_result_ok and not package_result_safe:
            # A valid-looking count without a complete operation provenance
            # is not safe to publish as fresh package data.  Keep historical
            # fields, but make the current observation fail closed.
            record["package_data_invalidated"] = True
            reasons = []
            if incoming_started_during_mutation is True:
                reasons.append("check_started_during_mutation")
            if existing_mutation_active:
                reasons.append("mutation_still_reserved")
            if existing_invalidated and imported_status_metadata and not package_quiescence_proven:
                reasons.append("remote_quiescence_unproven")
            if existing_operation_present and incoming_operation_valid and not operation_matches:
                reasons.append("operation_id_mismatch")
            if imported_status_metadata and not imported_provenance_valid:
                reasons.append("remote_provenance_incomplete")
            if existing_invalidated and not fresh_after_invalidation:
                reasons.append("observation_not_newer_than_invalidation")
            if existing_invalidated and not invalidation_clear_allowed:
                reasons.append("invalidation_not_reconciled")
            if not existing_generation_valid or not valid_generation(incoming_generation):
                reasons.append("generation_invalid")
            if existing_operation_present and not existing_operation_valid:
                reasons.append("operation_id_invalid")
            if task_guard_blocked:
                reasons.append(f"proxmox_task_unresolved:{task_guard_state}")
            if not reasons:
                reasons.append("safety_gate_rejected")
            record["check_status"] = "error"
            record["error"] = {
                "code": "PACKAGE_STATUS_REJECTED",
                "message": "Fresh package data was rejected by the mutation safety gates",
            }
            rejected_package_results.append((target_id, ",".join(reasons)))

        # APT refresh/privilege failures must not leave a previous numeric
        # count looking like the result of this check.  Preserve mutation
        # reservations and identity metadata, but clear only the package
        # observation that could not be refreshed.
        clear_package_data_on_error = error_code in {
            "APT_CHECK_FAILED", "APT_REFRESH_PRIVILEGE_REQUIRED", "APT_COUNT_UNAVAILABLE",
        }
        if clear_package_data_on_error and check_status != "history_only":
            record["updates"] = {"available": None}
            if "normal_updates" in record or split_fields:
                record["normal_updates"] = None
            if "security_updates" in record or split_fields:
                record["security_updates"] = None
            record["packages"] = None
            record.pop("package_checked_at", None)
            record["package_data_invalidated"] = True
            record["package_data_invalidated_at"] = datetime.now(timezone.utc).isoformat(
                timespec="microseconds"
            ).replace("+00:00", "Z")
            record["package_data_invalidation_reason"] = "package_check_failed"

        if error_code == "TEMPLATE_TARGET" and check_status != "history_only":
            # A template is not an executable package target. Do not display
            # counts left by an earlier guest configuration, but retain all
            # mutation and generation fields for independent safety checks.
            record["updates"] = {"available": None}
            record["normal_updates"] = None
            record["security_updates"] = None
            record["packages"] = None
            record.pop("package_checked_at", None)

        if check_status != "history_only" and imported_status_metadata:
            incoming_invalidated_at = valid_timestamp(imported_package_data_invalidated_at)
            if imported_package_data_invalidated is True:
                record["package_data_invalidated"] = True
                record["package_data_invalidation_reason"] = (
                    "package_mutation" if existing_mutation_active else "remote_status_invalidated"
                )
                if incoming_invalidated_at:
                    record["package_data_invalidated_at"] = incoming_invalidated_at
            elif imported_package_data_invalidated is False and not package_result_safe and existing_invalidated:
                # A remote error, incomplete result, old result, or result
                # captured during a mutation cannot clear local invalidation.
                record["package_data_invalidated"] = True
                if existing_invalidated_at:
                    record["package_data_invalidated_at"] = existing_invalidated_at
        if check_status == "history_only" and isinstance(existing_record, dict):
            # A history refresh is read-only and must not replace the latest
            # check observation, update count, reboot flag, or error state.
            for key in ("name", "type", "transport", "reachable", "os", "os_version",
                        "updater", "updates", "normal_updates", "security_updates", "packages",
                        "reboot_required", "last_check", "check_status", "error", "skip_reason", "node",
                        "security_split_supported", "package_checked_at", "package_mutation_generation",
                        "package_mutation_in_progress", "package_mutation_operation_id"):
                if key in existing_record:
                    record[key] = existing_record[key]
            if "package_data_invalidated" in existing_record:
                record["package_data_invalidated"] = existing_record["package_data_invalidated"]
            if "package_data_invalidated_at" in existing_record:
                record["package_data_invalidated_at"] = existing_record["package_data_invalidated_at"]
            if "package_data_invalidation_reason" in existing_record:
                record["package_data_invalidation_reason"] = existing_record["package_data_invalidation_reason"]
        if target_type == "host":
            # Host identity comes from the cluster resolver, never from a
            # stale guest name carried by an older status record.
            record["name"] = node or target_id.removeprefix("host:")
        elif name and not (check_status == "history_only" and "name" in existing_record):
            record["name"] = name
        if isinstance(imported_last_update, dict):
            imported_status = imported_last_update.get("status")
            existing_last_update = existing_targets.get(target_id, {}).get("last_update", {})
            existing_status = existing_last_update.get("status") if isinstance(existing_last_update, dict) else None
            # A remote partial check may legitimately have no local job
            # history.  Do not let that observation erase a terminal result
            # already known on the caller.
            if (imported_status != "unknown" or existing_status in (None, "unknown")) and \
               is_newer_or_equal(imported_last_update, existing_last_update):
                record["last_update"] = imported_last_update
        if isinstance(windows_update, dict) and isinstance(windows_update.get("history"), list):
            record["windows_update"] = windows_update
        elif target_id in existing_targets and isinstance(existing_targets[target_id].get("windows_update"), dict):
            record["windows_update"] = existing_targets[target_id]["windows_update"]
        # A check refreshes observation fields, but must not erase the last
        # update result.  This applies to full checks as well as partial ones.
        if "last_update" not in record:
            record["last_update"] = existing_targets.get(target_id, {}).get(
                "last_update", {"status": "unknown", "timestamp": None}
            )

payload = {"schema_version": 1, "generated_at": generated_at, "targets": list(targets.values())}
directory = os.path.dirname(os.path.abspath(status_file)) or "."
os.makedirs(directory, exist_ok=True)
fd, temporary = tempfile.mkstemp(prefix=".status.", dir=directory, text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        json.dump(payload, output, indent=2, sort_keys=False)
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
    os.chmod(temporary, 0o644)
    os.replace(temporary, status_file)
except Exception:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
    raise
for target_id, reason in rejected_package_results:
    print(f"PACKAGE_STATUS_REJECTED target={target_id} reason={reason}", file=sys.stderr)
if rejected_package_results:
    raise SystemExit(3)
PY
  local result=$?
  exec {status_lock_fd}>&-
  if [[ $result -eq 0 ]]; then
    rm -f -- "$record_file"
  fi
  return "$result"
}

STATUS_MODEL_CLEANUP() {
  if [[ -n "${STATUS_MODEL_RECORD_FILE:-}" ]]; then
    rm -f -- "$STATUS_MODEL_RECORD_FILE"
  fi
  if [[ -n "${STATUS_MODEL_GENERATION_FILE:-}" ]]; then
    rm -f -- "$STATUS_MODEL_GENERATION_FILE"
  fi
}

STATUS_MODEL_UPSERT() {
  local status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
  local target_id="$1" target_type="$2" transport="$3" reachable="$4"
  local os_name="$5" os_version="$6" updater="$7" updates="$8"
  local reboot_required="$9" check_status="${10}" error_code="${11:-}"
  local error_message="${12:-}"
  local normal_updates="${13:-null}" security_updates="${14:-null}"
  local security_split_supported="${15:-false}"
  local package_checked_at="${16:-}"
  local package_check_generation="${17:-${STATUS_MODEL_CHECK_GENERATION:-}}"
  local package_check_started_during_mutation="${18:-${STATUS_MODEL_CHECK_STARTED_DURING_MUTATION:-}}"
  local package_details_json="${19:-}"

  local status_lock_file="${status_file}.lock" status_lock_fd
  exec {status_lock_fd}>"$status_lock_file" || return 1
  if ! flock -x "$status_lock_fd"; then
    exec {status_lock_fd}>&-
    return 1
  fi

  python3 - "$status_file" "$target_id" "$target_type" "$transport" \
    "$reachable" "$os_name" "$os_version" "$updater" "$updates" \
    "$reboot_required" "$check_status" "$error_code" "$error_message" \
    "$normal_updates" "$security_updates" "$security_split_supported" "$package_checked_at" \
    "$package_check_generation" "$package_check_started_during_mutation" "$package_details_json" <<'PY'
import json
import os
import re
import sys
import tempfile
from datetime import datetime, timezone

(status_file, target_id, target_type, transport, reachable, os_name,
 os_version, updater, updates, reboot_required, check_status, error_code,
 error_message, normal_updates, security_updates, security_split_supported,
 package_checked_at, package_check_generation, package_check_started_during_mutation,
 package_details_json) = sys.argv[1:]

try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except FileNotFoundError:
    payload = {"schema_version": 1, "generated_at": None, "targets": []}
except (OSError, ValueError) as exc:
    print(f"STATUS_MODEL_UPSERT_REJECTED_EXISTING_STATE: {status_file}: {exc}", file=sys.stderr)
    raise SystemExit(94)
if not isinstance(payload, dict) or not isinstance(payload.get("targets"), list):
    print(f"STATUS_MODEL_UPSERT_REJECTED_EXISTING_STATE: {status_file}: missing target list", file=sys.stderr)
    raise SystemExit(94)

generated_at = datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
payload["schema_version"] = payload.get("schema_version", 1)
payload["generated_at"] = generated_at
targets = payload["targets"]
record = next((item for item in targets if isinstance(item, dict) and item.get("id") == target_id), None)
if record is None:
    record = {"id": target_id}
    targets.append(record)
elif record.get("type") and record.get("type") != target_type:
    print(f"STATUS_MODEL_UPSERT_REJECTED_IDENTITY: {target_id}: type mismatch", file=sys.stderr)
    raise SystemExit(46)
elif target_type == "external" and record.get("node") not in (None, ""):
    print(f"STATUS_MODEL_UPSERT_REJECTED_IDENTITY: {target_id}: external node mismatch", file=sys.stderr)
    raise SystemExit(46)

existing_package_state = {
    key: record[key] for key in (
        "updates", "normal_updates", "security_updates", "packages", "package_checked_at",
        "package_mutation_generation", "package_mutation_in_progress",
        "package_mutation_operation_id", "package_data_invalidated", "package_data_invalidated_at",
        "package_data_invalidation_reason"
    ) if key in record
}

def nullable_bool(value):
    return None if value in ("", "null") else value == "true"

def nullable_int(value):
    return None if value in ("", "null") else int(value)

neutral_skip_codes = {
    "STOPPED_READ_ONLY", "PAUSED_READ_ONLY", "RUNNING_DISABLED",
    "CHECK_DISABLED", "CHECK_WITH_HOST_DISABLED", "NETWORK_UNAVAILABLE",
    "UNSUPPORTED_GUEST_OS", "NO_SUPPORTED_TRANSPORT", "TEMPLATE_TARGET",
}
neutral_check = check_status in ("not_checked", "skipped", "stopped")
skip_reason = None
error = None
if neutral_check and error_code in neutral_skip_codes:
    skip_reason = {"code": error_code, "message": error_message or None}
elif error_code or error_message:
    error = {"code": error_code or None, "message": error_message or None}

record.update({
    "type": target_type or None,
    "transport": transport or None,
    "reachable": nullable_bool(reachable),
    "os": os_name or None,
    "os_version": os_version or None,
    "updater": updater or None,
    "updates": {"available": nullable_int(updates)},
    "normal_updates": nullable_int(normal_updates),
    "security_updates": nullable_int(security_updates),
    "reboot_required": nullable_bool(reboot_required),
    "last_check": generated_at,
    "check_status": check_status or "not_checked",
    "error": error,
    "skip_reason": skip_reason,
    "security_split_supported": nullable_bool(security_split_supported),
})
record.setdefault("last_update", {"status": "unknown", "timestamp": None})

def valid_generation(value):
    return value.isdigit() and int(value) >= 0

def valid_timestamp(value):
    if not isinstance(value, str) or not value:
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return None
    return value if parsed.tzinfo is not None else None

def valid_package_result():
    return (
        check_status in {"ok", "updates_available"} and
        reachable == "true" and
        updates.isdigit() and int(updates) >= 0 and
        not error_code and not error_message and
        (package_checked_at == "now" or valid_timestamp(package_checked_at) is not None)
    )

def normalize_packages(value, expected_count=None):
    if not isinstance(value, list) or len(value) > 10000:
        return None
    if expected_count is not None and len(value) != expected_count:
        return None
    result = []
    for item in value:
        if not isinstance(item, dict) or set(item) != {"name", "old_version", "new_version"}:
            return None
        normalized = {}
        for key in ("name", "old_version", "new_version"):
            field = item.get(key)
            if (not isinstance(field, str) or not field or len(field) > 512 or
                    any(ord(char) < 32 for char in field)):
                return None
            normalized[key] = field
        result.append(normalized)
    return result

current_generation_present = "package_mutation_generation" in record
current_generation = record.get("package_mutation_generation", 0)
current_generation_valid = (
    not current_generation_present or (type(current_generation) is int and current_generation >= 0)
)
if not current_generation_valid:
    current_generation = 0
incoming_generation = int(package_check_generation) if valid_generation(package_check_generation) else None
generation_matches = incoming_generation is not None and incoming_generation == current_generation
mutation_active_present = "package_mutation_in_progress" in record
mutation_active_valid = (
    not mutation_active_present or type(record.get("package_mutation_in_progress")) is bool
)
mutation_active = record.get("package_mutation_in_progress") is True
invalidated = record.get("package_data_invalidated") is True
package_result_ok = valid_package_result()
package_result_safe = (
    package_result_ok and package_check_started_during_mutation != "true" and
    not mutation_active and current_generation_valid and mutation_active_valid and
    valid_generation(package_check_generation) and
    (not invalidated or generation_matches)
)
if package_result_safe:
    if package_checked_at == "now":
        record["package_checked_at"] = datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")
    else:
        record["package_checked_at"] = package_checked_at
    record["package_mutation_generation"] = incoming_generation if incoming_generation is not None else current_generation
    record["package_mutation_in_progress"] = False
    record["package_data_invalidated"] = False
    record.pop("package_data_invalidated_at", None)
    record.pop("package_data_invalidation_reason", None)
    try:
        package_details = json.loads(package_details_json) if package_details_json else None
    except (TypeError, ValueError):
        package_details = None
    record["packages"] = normalize_packages(package_details, int(updates)) if package_details is not None else None
elif existing_package_state:
    record.update(existing_package_state)

if error_code == "TEMPLATE_TARGET":
    # Do not let package data from a former normal-guest configuration appear
    # current after the target is authoritatively identified as a template.
    record["updates"] = {"available": None}
    record["normal_updates"] = None
    record["security_updates"] = None
    record["packages"] = None
    record.pop("package_checked_at", None)

# APT refresh/privilege failures must not leave a previous numeric count
# looking like the result of this check. Preserve mutation reservations and
# identity metadata, but clear only the package observation that failed to
# refresh.
if error_code in {"APT_CHECK_FAILED", "APT_REFRESH_PRIVILEGE_REQUIRED", "APT_COUNT_UNAVAILABLE"}:
    record["updates"] = {"available": None}
    record["normal_updates"] = None
    record["security_updates"] = None
    record["packages"] = None
    record.pop("package_checked_at", None)
    record["package_data_invalidated"] = True
    record["package_data_invalidated_at"] = datetime.now(timezone.utc).isoformat(
        timespec="microseconds"
    ).replace("+00:00", "Z")
    record["package_data_invalidation_reason"] = "package_check_failed"
if package_result_ok and not package_result_safe:
    # A successful-looking result without a captured generation has no safe
    # relationship to the target's mutation epoch.
    record["package_data_invalidated"] = True

directory = os.path.dirname(os.path.abspath(status_file)) or "."
os.makedirs(directory, exist_ok=True)
fd, temporary = tempfile.mkstemp(prefix=".status.", dir=directory, text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        json.dump(payload, output, indent=2)
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
    os.chmod(temporary, 0o644)
    os.replace(temporary, status_file)
except Exception:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
    raise
PY
  local result=$?
  exec {status_lock_fd}>&-
  return "$result"
}

STATUS_MODEL_PRESERVE_UPDATE_RESULTS() {
  local source_file="$1" started_at="$2"
  local expected_run_id="${3:-}"
  local status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
  local status_lock_file="${status_file}.lock" status_lock_fd
  exec {status_lock_fd}>"$status_lock_file" || return 1
  if ! flock -x "$status_lock_fd"; then
    exec {status_lock_fd}>&-
    return 1
  fi
  python3 - "$source_file" "$status_file" "$started_at" "$expected_run_id" <<'PY'
import json
import os
import re
import sys
import tempfile
from datetime import datetime

source_file, status_file, started_at, expected_run_id = sys.argv[1:]
try:
    with open(source_file, encoding="utf-8") as source:
        before = json.load(source)
    with open(status_file, encoding="utf-8") as source:
        current = json.load(source)
    started = datetime.fromisoformat(started_at.replace("Z", "+00:00"))
except (OSError, ValueError, TypeError):
    raise SystemExit(1)

before_targets = before.get("targets") if isinstance(before, dict) else None
current_targets = current.get("targets") if isinstance(current, dict) else None
if not isinstance(before_targets, list) or not isinstance(current_targets, list):
    raise SystemExit(1)
if expected_run_id and not re.fullmatch(r"ultimate-updater-update-[A-Za-z0-9_.@:-]{1,180}", expected_run_id):
    raise SystemExit(1)

def parse_stamp(value):
    if not isinstance(value, str) or not value:
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return None
    return parsed if parsed.tzinfo is not None else None

current_by_id = {
    str(item.get("id")): item for item in current_targets
    if isinstance(item, dict) and item.get("id")
}
for item in before_targets:
    if not isinstance(item, dict):
        continue
    last_update = item.get("last_update")
    target_id = str(item.get("id") or "")
    timestamp = last_update.get("timestamp") if isinstance(last_update, dict) else None
    if not target_id or not isinstance(last_update, dict) or not timestamp:
        continue
    update_time = parse_stamp(timestamp)
    if update_time is None or update_time < started or target_id not in current_by_id:
        continue
    if expected_run_id and last_update.get("run_id") != expected_run_id:
        continue
    current_result = current_by_id[target_id].get("last_update")
    current_time = parse_stamp(current_result.get("timestamp")) if isinstance(current_result, dict) else None
    if isinstance(current_result, dict) and current_time is None:
        # A check may replace a same-run result with its explicit unknown
        # placeholder. Restore that result, but do not overwrite a terminal or
        # otherwise timestamped result whose ordering cannot be established.
        if (current_result.get("status") not in (None, "", "unknown") or
                current_result.get("timestamp") not in (None, "")):
            continue
    if current_time is not None and current_time > update_time:
        continue
    if current_time == update_time:
        if not isinstance(current_result, dict) or current_result.get("run_id") != last_update.get("run_id"):
            continue
        # Preserve only fields that the same-timestamp current result lacks.
        # Never replace values already supplied by the later status path.
        merged = dict(last_update)
        merged.update(current_result)
        if merged != current_result:
            current_by_id[target_id]["last_update"] = merged
    else:
        current_by_id[target_id]["last_update"] = last_update

directory = os.path.dirname(os.path.abspath(status_file)) or "."
fd, temporary = tempfile.mkstemp(prefix=".status.", dir=directory, text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        json.dump(current, output, indent=2)
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
    os.chmod(temporary, 0o644)
    os.replace(temporary, status_file)
except Exception:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
    raise
PY
  local result=$?
  exec {status_lock_fd}>&-
  return "$result"
}

# Apply the update counts observed before a global update to terminal results
# produced by that run. Update commands commonly perform a post-update check
# before recording their result, so reading the live model at result time can
# incorrectly turn a real update into "Up to date". The baseline is only
# metadata for current-run results; it never creates or resurrects targets.
STATUS_MODEL_APPLY_PRE_UPDATE_COUNTS() {
  local baseline_file="$1" started_at="$2" expected_run_id="${3:-}"
  local status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
  local status_lock_file="${status_file}.lock" status_lock_fd
  exec {status_lock_fd}>"$status_lock_file" || return 1
  if ! flock -x "$status_lock_fd"; then
    exec {status_lock_fd}>&-
    return 1
  fi
  python3 - "$baseline_file" "$status_file" "$started_at" "$expected_run_id" <<'PY'
import json
import os
import re
import sys
import tempfile
from datetime import datetime, timedelta, timezone

baseline_file, status_file, started_at, expected_run_id = sys.argv[1:]
try:
    with open(baseline_file, encoding="utf-8") as source:
        baseline = json.load(source)
    with open(status_file, encoding="utf-8") as source:
        current = json.load(source)
    started = datetime.fromisoformat(started_at.replace("Z", "+00:00"))
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
if started.tzinfo is None:
    raise SystemExit(1)

try:
    max_age = int(os.environ.get("UU_API_PACKAGE_FRESHNESS_MAX_AGE_SECONDS", "86400"))
except (TypeError, ValueError):
    max_age = 86400
if not 60 <= max_age <= 604800:
    max_age = 86400
started = started.astimezone(timezone.utc)
if not re.fullmatch(r"ultimate-updater-update-[A-Za-z0-9_.@:-]{1,180}", expected_run_id):
    # Timestamps alone cannot prove that a result belongs to this global job.
    # Another update may have completed for the same target concurrently.
    raise SystemExit(0)

baseline_targets = baseline.get("targets") if isinstance(baseline, dict) else None
current_targets = current.get("targets") if isinstance(current, dict) else None
if not isinstance(baseline_targets, list) or not isinstance(current_targets, list):
    raise SystemExit(1)

def candidates(target_id):
    value = str(target_id or "")
    return {value, value.removeprefix("host:"), value.removeprefix("guest:"),
            value.removeprefix("external:")}

def timestamp(value):
    if not isinstance(value, str) or not value:
        return None
    try:
        result = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return None
    if result.tzinfo is None:
        return None
    return result.astimezone(timezone.utc)

def valid_package_observation(record, result_record):
    if not isinstance(record, dict) or not isinstance(result_record, dict):
        return None
    if record.get("type") not in {"host", "lxc", "vm", "external"} or \
       record.get("type") != result_record.get("type"):
        return None
    if record.get("type") == "external":
        if record.get("node") not in (None, "") or result_record.get("node") not in (None, ""):
            return None
    elif not record.get("node") or record.get("node") != result_record.get("node"):
        return None
    if record.get("reachable") is not True or \
       record.get("check_status") not in {"ok", "updates_available"} or \
       ("package_data_invalidated" in record and
        record.get("package_data_invalidated") is not False) or \
       ("package_mutation_in_progress" in record and
        record.get("package_mutation_in_progress") is not False):
        return None
    updates = record.get("updates")
    available = updates.get("available") if isinstance(updates, dict) else None
    if isinstance(available, bool) or not isinstance(available, int) or available < 0:
        return None
    checked = timestamp(record.get("package_checked_at"))
    last_check = timestamp(record.get("last_check"))
    if checked is None or last_check is None:
        return None
    for stamp in (checked, last_check):
        age = (started - stamp).total_seconds()
        if age < -300 or age > max_age:
            return None
    # Legacy records lack an invalidation flag. Do not treat their package
    # count as a pre-update observation if a non-neutral update happened after
    # the package check.
    if "package_data_invalidated" not in record:
        last_update = record.get("last_update")
        if isinstance(last_update, dict):
            update_status = str(last_update.get("status") or "").lower()
            if update_status not in {"", "unknown", "pending"}:
                update_stamp = timestamp(last_update.get("timestamp"))
                if update_stamp is None or update_stamp >= checked:
                    return None
    return available

changed = False
for item in current_targets:
    if not isinstance(item, dict) or not item.get("id"):
        continue
    result = item.get("last_update")
    if not isinstance(result, dict) or str(result.get("status")) not in {
        "success", "completed", "failed", "interrupted"
    }:
        continue
    result_timestamp = result.get("timestamp")
    if not result_timestamp:
        continue
    try:
        update_time = datetime.fromisoformat(str(result_timestamp).replace("Z", "+00:00"))
    except (TypeError, ValueError):
        continue
    if update_time.tzinfo is None:
        continue
    update_time = update_time.astimezone(timezone.utc)
    if (update_time < started or update_time > datetime.now(timezone.utc) + timedelta(minutes=5) or
            result.get("run_id") != expected_run_id):
        continue
    identity = candidates(item["id"])
    matches = [before for before in baseline_targets
               if isinstance(before, dict) and before.get("id") and
               identity.intersection(candidates(before["id"]))]
    if len(matches) != 1:
        continue
    before = matches[0]
    pending = valid_package_observation(before, item)
    if pending is None:
        continue
    normal = before.get("normal_updates")
    security = before.get("security_updates")
    if isinstance(normal, int) and not isinstance(normal, bool) and \
       isinstance(security, int) and not isinstance(security, bool):
        pending = normal + security
    if not isinstance(pending, int) or isinstance(pending, bool) or pending < 0:
        continue
    # This is a run-scoped completion for legacy/incomplete result writers,
    # not a source of truth that may replace an explicit operation baseline.
    if "pending_before" not in result:
        result["pending_before"] = pending
        changed = True

if not changed:
    raise SystemExit(0)

directory = os.path.dirname(os.path.abspath(status_file)) or "."
fd, temporary = tempfile.mkstemp(prefix=".status.", dir=directory, text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        json.dump(current, output, indent=2)
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
    os.chmod(temporary, 0o644)
    os.replace(temporary, status_file)
except Exception:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
    raise
PY
  local result=$?
  exec {status_lock_fd}>&-
  return "$result"
}

STATUS_MODEL_INVALIDATE_PACKAGE_DATA() {
  local target_id="$1" target_type="$2" target_node="${3:-}" operation_id="${4:-}"
  local status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
  local status_lock_file="${status_file}.lock" status_lock_fd
  [[ -n "$target_id" && -n "$target_type" ]] || {
    printf 'STATUS_MODEL_INVALIDATE_REJECTED reason=target_identity_missing\n' >&2
    return 2
  }
  exec {status_lock_fd}>"$status_lock_file" || return 1
  if ! flock -x "$status_lock_fd"; then
    exec {status_lock_fd}>&-
    return 1
  fi
  python3 - "$status_file" "$target_id" "$target_type" "$target_node" "$operation_id" <<'PY'
import json
import os
import re
import sys
import tempfile
from datetime import datetime, timezone

status_file, target_id, target_type, target_node, operation_id = sys.argv[1:]
status_exists = True
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except FileNotFoundError:
    status_exists = False
    payload = {"schema_version": 1, "generated_at": None, "targets": []}
except (OSError, ValueError):
    print("STATUS_MODEL_INVALIDATE_REJECTED reason=status_unreadable_or_invalid", file=sys.stderr)
    raise SystemExit(1)

targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    print("STATUS_MODEL_INVALIDATE_REJECTED reason=status_target_list_invalid", file=sys.stderr)
    raise SystemExit(1)

requested = str(target_id)
id_matches = [item for item in targets
              if isinstance(item, dict) and str(item.get("id")) == requested]
if target_type != "external" and not target_node:
    print("STATUS_MODEL_INVALIDATE_REJECTED reason=target_owner_missing", file=sys.stderr)
    raise SystemExit(46)
if operation_id and not re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", operation_id):
    print("STATUS_MODEL_INVALIDATE_REJECTED reason=operation_id_invalid", file=sys.stderr)
    raise SystemExit(46)
matches = [item for item in id_matches
           if item.get("type") == target_type and
           ((target_type == "external" and item.get("node") in (None, "")) or
            (target_type != "external" and item.get("node") == target_node))]

def new_record():
    return {
        "id": requested,
        "type": target_type,
        "node": target_node or None,
        "reachable": None,
        "updates": {"available": None},
        "check_status": "not_checked",
        "error": None,
        "skip_reason": None,
        "last_update": {"status": "unknown", "timestamp": None},
    }

def is_legacy_external_alias(item):
    # 5.1 persisted numeric guest records as External targets without a
    # check_status.  Only this unambiguous legacy shape may be re-identified;
    # a modern External record remains protected by the identity gate.
    return (
        isinstance(item, dict) and
        item.get("type") == "external" and
        item.get("node") in (None, "") and
        "check_status" not in item and
        "package_mutation_generation" not in item and
        "package_mutation_in_progress" not in item and
        "package_data_invalidated" not in item and
        "package_mutation_operation_id" not in item
    )

if not status_exists:
    if targets:
        raise SystemExit(46)
    record = new_record()
    targets.append(record)
elif not id_matches:
    # The current update caller has already resolved non-External identities
    # against the live inventory.  Establishing a fresh reservation record is
    # therefore safe even when an older status file does not contain it.
    # External targets have no equivalent authoritative local identity and
    # remain fail-closed when absent.
    if target_type == "external":
        print("STATUS_MODEL_INVALIDATE_REJECTED reason=external_status_record_missing", file=sys.stderr)
        raise SystemExit(1)
    record = new_record()
    targets.append(record)
elif len(id_matches) == 1 and not matches and is_legacy_external_alias(id_matches[0]):
    # Upgrade the precise 5.1 guest alias in place so its history survives,
    # while the reservation below still invalidates the old package data.
    record = id_matches[0]
    # Canonicalize the numeric 5.1 ID to the current string representation so
    # later exact-ID upserts cannot append a duplicate record.
    record["id"] = requested
    record["type"] = target_type
    record["node"] = target_node
    record.setdefault("reachable", None)
    record.setdefault("updates", {"available": None})
    record.setdefault("check_status", "not_checked")
    record.setdefault("error", None)
    record.setdefault("skip_reason", None)
    record.setdefault("last_update", {"status": "unknown", "timestamp": None})
elif len(id_matches) != len(matches) or len(matches) != 1:
    # Do not let an ID-only alias select an External, VM, LXC, or other node.
    print("STATUS_MODEL_INVALIDATE_REJECTED reason=target_identity_mismatch_or_ambiguous", file=sys.stderr)
    raise SystemExit(1)
else:
    record = matches[0]

generation = record.get("package_mutation_generation", 0)
if type(generation) is not int or generation < 0:
    generation = 0
record["package_mutation_generation"] = generation + 1
record["package_mutation_in_progress"] = True
if operation_id:
    record["package_mutation_operation_id"] = operation_id
else:
    record.pop("package_mutation_operation_id", None)

record["package_data_invalidated"] = True
record["package_data_invalidated_at"] = (
    datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")
)
record["package_data_invalidation_reason"] = "package_mutation"

directory = os.path.dirname(os.path.abspath(status_file)) or "."
fd, temporary = tempfile.mkstemp(prefix=".status.", dir=directory, text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        json.dump(payload, output, indent=2)
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
    os.chmod(temporary, 0o644)
    os.replace(temporary, status_file)
except Exception:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
    raise
PY
  local result=$?
  exec {status_lock_fd}>&-
  return "$result"
}

STATUS_MODEL_COMPLETE_PACKAGE_MUTATION() {
  local target_id="$1" target_type="$2" target_node="${3:-}" operation_id="${4:-}"
  local status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
  local status_lock_file="${status_file}.lock" status_lock_fd
  [[ -n "$target_id" && -n "$target_type" ]] || return 2
  exec {status_lock_fd}>"$status_lock_file" || return 1
  if ! flock -x "$status_lock_fd"; then
    exec {status_lock_fd}>&-
    return 1
  fi
  python3 - "$status_file" "$target_id" "$target_type" "$target_node" "$operation_id" <<'PY'
import json
import os
import sys
import tempfile

status_file, target_id, target_type, target_node, operation_id = sys.argv[1:]
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (FileNotFoundError, OSError, ValueError):
    raise SystemExit(1)
targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    raise SystemExit(1)
matches = [item for item in targets
           if isinstance(item, dict) and str(item.get("id")) == target_id and
           item.get("type") == target_type and
           ((target_type == "external" and item.get("node") in (None, "")) or
            (target_type != "external" and item.get("node") == target_node))]
if len(matches) != 1:
    raise SystemExit(46)
current_operation_present = "package_mutation_operation_id" in matches[0]
current_operation = matches[0].get("package_mutation_operation_id")
if current_operation_present and current_operation != operation_id:
    raise SystemExit(46)
matches[0]["package_mutation_in_progress"] = False
directory = os.path.dirname(os.path.abspath(status_file)) or "."
fd, temporary = tempfile.mkstemp(prefix=".status.", dir=directory, text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        json.dump(payload, output, indent=2)
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
    os.chmod(temporary, 0o644)
    os.replace(temporary, status_file)
except Exception:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
    raise
PY
  local result=$?
  exec {status_lock_fd}>&-
  return "$result"
}

# Keep an operation's reservation active when its worker loses the transport
# before proving that the package process ended. This never creates a new
# reservation: the exact identity, operation, generation, and invalidation
# already persisted by STATUS_MODEL_INVALIDATE_PACKAGE_DATA must still match.
STATUS_MODEL_RETAIN_UNRESOLVED_PACKAGE_MUTATION() {
  local target_id="$1" target_type="$2" target_node="${3:-}" operation_id="$4"
  local status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
  local status_lock_file="${status_file}.lock" status_lock_fd
  [[ -n "$target_id" && -n "$target_type" && -n "$operation_id" ]] || return 2
  exec {status_lock_fd}>"$status_lock_file" || return 1
  if ! flock -x "$status_lock_fd"; then
    exec {status_lock_fd}>&-
    return 1
  fi
  python3 - "$status_file" "$target_id" "$target_type" "$target_node" "$operation_id" <<'PY'
import json
import os
import re
import sys
import tempfile

status_file, target_id, target_type, target_node, operation_id = sys.argv[1:]
if not re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", operation_id):
    raise SystemExit(46)
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    raise SystemExit(1)
matches = [item for item in targets if isinstance(item, dict) and
           item.get("id") == target_id and item.get("type") == target_type and
           item.get("node") == (target_node or None)]
if len(matches) != 1:
    raise SystemExit(46)
record = matches[0]
generation = record.get("package_mutation_generation")
if (type(generation) is not int or generation < 1 or
        record.get("package_mutation_operation_id") != operation_id or
        record.get("package_data_invalidated") is not True):
    raise SystemExit(46)
record["package_mutation_in_progress"] = True
directory = os.path.dirname(os.path.abspath(status_file)) or "."
fd, temporary = tempfile.mkstemp(prefix=".status.", dir=directory, text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        json.dump(payload, output, indent=2)
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
    os.chmod(temporary, 0o644)
    os.replace(temporary, status_file)
except Exception:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
    raise
PY
  local result=$?
  exec {status_lock_fd}>&-
  return "$result"
}

STATUS_MODEL_VALIDATE_PACKAGE_MUTATION_RESERVATION() {
  local target_id="$1" target_type="$2" target_node="${3:-}" operation_id="$4"
  local status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
  local status_lock_file="${status_file}.lock" status_lock_fd
  [[ -n "$target_id" && -n "$target_type" && -n "$operation_id" ]] || return 2
  exec {status_lock_fd}>"$status_lock_file" || return 1
  if ! flock -s "$status_lock_fd"; then
    exec {status_lock_fd}>&-
    return 1
  fi
  python3 - "$status_file" "$target_id" "$target_type" "$target_node" "$operation_id" <<'PY'
import json
import re
import sys

status_file, target_id, target_type, target_node, operation_id = sys.argv[1:]
if not re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", operation_id):
    raise SystemExit(46)
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (FileNotFoundError, OSError, ValueError):
    raise SystemExit(1)
targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    raise SystemExit(1)
matches = [item for item in targets
           if isinstance(item, dict) and str(item.get("id")) == target_id
           and item.get("type") == target_type
           and ((target_type == "external" and item.get("node") in (None, "")) or
                (target_type != "external" and item.get("node") == target_node))]
if len(matches) != 1:
    raise SystemExit(46)
record = matches[0]
generation = record.get("package_mutation_generation")
if (type(generation) is not int or generation < 0 or
        record.get("package_data_invalidated") is not True or
        record.get("package_mutation_in_progress") is not True or
        record.get("package_mutation_operation_id") != operation_id):
    raise SystemExit(46)
raise SystemExit(0)
PY
  local result=$?
  exec {status_lock_fd}>&-
  return "$result"
}

STATUS_MODEL_EXPORT_PACKAGE_MUTATION_CONTEXT() {
  local target_id="$1" target_type="$2" target_node="${3:-}" operation_id="$4"
  local status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
  local status_lock_file="${status_file}.lock" status_lock_fd
  [[ -n "$target_id" && -n "$target_type" && -n "$target_node" && -n "$operation_id" ]] || return 2
  exec {status_lock_fd}>"$status_lock_file" || return 1
  if ! flock -s "$status_lock_fd"; then
    exec {status_lock_fd}>&-
    return 1
  fi
  python3 - "$status_file" "$target_id" "$target_type" "$target_node" "$operation_id" <<'PY'
import json
import re
import sys
from datetime import datetime

status_file, target_id, target_type, target_node, operation_id = sys.argv[1:]
if not re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", operation_id):
    raise SystemExit(46)
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (FileNotFoundError, OSError, ValueError):
    raise SystemExit(1)
targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    raise SystemExit(1)
matches = [record for record in targets
           if isinstance(record, dict) and record.get("id") == target_id
           and record.get("type") == target_type and record.get("node") == target_node]
if len(matches) != 1:
    raise SystemExit(46)
record = matches[0]
generation = record.get("package_mutation_generation")
owner_generation = record.get("owner_generation", 0)
invalidated_at = record.get("package_data_invalidated_at")
if (record.get("package_mutation_in_progress") is not True or
        record.get("package_data_invalidated") is not True or
        record.get("package_mutation_operation_id") != operation_id or
        type(generation) is not int or generation < 1 or
        type(owner_generation) is not int or owner_generation < 0 or
        not isinstance(invalidated_at, str)):
    raise SystemExit(46)
try:
    timestamp = datetime.fromisoformat(invalidated_at.replace("Z", "+00:00"))
except ValueError:
    raise SystemExit(46)
if timestamp.tzinfo is None:
    raise SystemExit(46)
context = {
    "schema_version": 1,
    "targets": [{
        "id": target_id,
        "type": target_type,
        "node": target_node,
        "package_mutation_generation": generation,
        "package_mutation_in_progress": True,
        "package_mutation_operation_id": operation_id,
        "package_data_invalidated": True,
        "package_data_invalidated_at": invalidated_at,
    }],
}
if target_type in {"lxc", "vm"}:
    context["targets"][0]["owner_generation"] = owner_generation
json.dump(context, sys.stdout, separators=(",", ":"), sort_keys=True)
sys.stdout.write("\n")
PY
  local result=$?
  exec {status_lock_fd}>&-
  return "$result"
}

# Export the controller's active reservations for a selected remote cluster
# worker.  The shared status lock makes the exported set one consistent
# snapshot; every item must still carry the exact operation, canonical owner,
# generation, and invalidation provenance that the worker will reconcile.
STATUS_MODEL_EXPORT_PACKAGE_MUTATION_CONTEXTS() {
  local target_node="$1" operation_id="$2"
  shift 2
  local status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
  local status_lock_file="${status_file}.lock" status_lock_fd
  [[ "$target_node" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ &&
    "$operation_id" =~ ^uu-op-[A-Za-z0-9T_.:-]{8,160}$ && "$#" -gt 0 ]] || return 2
  exec {status_lock_fd}>"$status_lock_file" || return 1
  if ! flock -s "$status_lock_fd"; then
    exec {status_lock_fd}>&-
    return 1
  fi
  python3 - "$status_file" "$target_node" "$operation_id" "$@" <<'PY'
import json
import re
import sys
from datetime import datetime

status_file, target_node, operation_id, *specifications = sys.argv[1:]
if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,62}", target_node):
    raise SystemExit(46)
if not re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", operation_id):
    raise SystemExit(46)
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (FileNotFoundError, OSError, ValueError, TypeError):
    raise SystemExit(1)
targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list) or not specifications:
    raise SystemExit(1)

context_targets = []
seen = set()
for specification in specifications:
    target_id, separator, target_type = specification.partition(":")
    if (not separator or not re.fullmatch(r"[0-9]{1,9}", target_id) or
            target_type not in {"lxc", "vm"} or target_id in seen):
        raise SystemExit(46)
    seen.add(target_id)
    matches = [record for record in targets
               if isinstance(record, dict) and record.get("id") == target_id]
    if len(matches) != 1:
        raise SystemExit(46)
    record = matches[0]
    generation = record.get("package_mutation_generation")
    owner_generation = record.get("owner_generation", 0)
    invalidated_at = record.get("package_data_invalidated_at")
    if (record.get("type") != target_type or record.get("node") != target_node or
            record.get("package_mutation_in_progress") is not True or
            record.get("package_data_invalidated") is not True or
            record.get("package_mutation_operation_id") != operation_id or
            type(generation) is not int or generation < 1 or
            type(owner_generation) is not int or owner_generation < 0 or
            not isinstance(invalidated_at, str) or not invalidated_at):
        raise SystemExit(46)
    try:
        stamp = datetime.fromisoformat(invalidated_at.replace("Z", "+00:00"))
    except ValueError:
        raise SystemExit(46)
    if stamp.tzinfo is None:
        raise SystemExit(46)
    context_targets.append({
        "id": target_id,
        "type": target_type,
        "node": target_node,
        "owner_generation": owner_generation,
        "package_mutation_generation": generation,
        "package_mutation_in_progress": True,
        "package_mutation_operation_id": operation_id,
        "package_data_invalidated": True,
        "package_data_invalidated_at": invalidated_at,
    })

json.dump({"schema_version": 1, "targets": context_targets}, sys.stdout,
          separators=(",", ":"), sort_keys=True)
sys.stdout.write("\n")
PY
  local result=$?
  exec {status_lock_fd}>&-
  return "$result"
}

# Export a controller-owned node-update authorization and minimal guest state
# under one consistent status snapshot for remote task-guard reconciliation.
STATUS_MODEL_EXPORT_REMOTE_NODE_TASK_CONTEXT() {
  local target_node="$1" operation_id="$2"
  local status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
  local status_lock_file="${status_file}.lock" status_lock_fd
  [[ "$target_node" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ &&
    "$operation_id" =~ ^uu-op-[A-Za-z0-9T_.:-]{8,160}$ ]] || return 2
  exec {status_lock_fd}>"$status_lock_file" || return 1
  if ! flock -s "$status_lock_fd"; then
    exec {status_lock_fd}>&-
    return 1
  fi
  python3 - "$status_file" "$target_node" "$operation_id" <<'PY'
import json
import re
import sys
from datetime import datetime

status_file, node, operation_id = sys.argv[1:]
if (not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,62}", node) or
        not re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", operation_id)):
    raise SystemExit(46)
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (FileNotFoundError, OSError, ValueError, TypeError):
    raise SystemExit(1)
targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    raise SystemExit(1)

host_matches = [item for item in targets
                if isinstance(item, dict) and item.get("id") == f"host:{node}"]
if len(host_matches) != 1:
    raise SystemExit(46)
host = host_matches[0]
generation = host.get("package_mutation_generation")
invalidated_at = host.get("package_data_invalidated_at")
if (host.get("type") != "host" or host.get("node") != node or
        host.get("package_mutation_in_progress") is not True or
        host.get("package_data_invalidated") is not True or
        host.get("package_mutation_operation_id") != operation_id or
        type(generation) is not int or generation < 1 or
        not isinstance(invalidated_at, str) or not invalidated_at):
    raise SystemExit(46)
try:
    stamp = datetime.fromisoformat(invalidated_at.replace("Z", "+00:00"))
except ValueError:
    raise SystemExit(46)
if stamp.tzinfo is None:
    raise SystemExit(46)

context_targets = []
for item in targets:
    if (not isinstance(item, dict) or item.get("node") != node or
            not isinstance(item.get("id"), str) or
            not re.fullmatch(r"[0-9]{1,9}", item["id"])):
        continue
    context_targets.append({
        "id": item["id"],
        "type": item.get("type"),
        "node": item.get("node"),
        "owner_generation": item.get("owner_generation", 0),
        "generation_present": "package_mutation_generation" in item,
        "generation": item.get("package_mutation_generation"),
        "active_present": "package_mutation_in_progress" in item,
        "active": item.get("package_mutation_in_progress"),
        "invalidated_present": "package_data_invalidated" in item,
        "invalidated": item.get("package_data_invalidated"),
        "operation_id": item.get("package_mutation_operation_id"),
        "package_checked_at": item.get("package_checked_at"),
    })

context = {
    "schema_version": 1,
    "scope": "remote-node-update",
    "node": node,
    "operation_id": operation_id,
    "host_reservation": {
        "id": f"host:{node}", "type": "host", "node": node,
        "generation": generation, "active": True,
        "operation_id": operation_id, "invalidated": True,
        "invalidated_at": invalidated_at,
    },
    "targets": context_targets,
}
encoded = json.dumps(context, separators=(",", ":"), sort_keys=True)
if len(encoded.encode("utf-8")) > 1024 * 1024:
    raise SystemExit(46)
sys.stdout.write(encoded + "\n")
PY
  local result=$?
  exec {status_lock_fd}>&-
  return "$result"
}

STATUS_MODEL_UPDATE_RESULT() {
  local status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
  local target_id="$1" update_status="$2" exit_code="$3"
  local result_code="${4:-}" reboot_required="${5:-}" processed="${6:-}"
  local pending_before_override="${7:-}" skip_reason_code="${8:-}" skip_reason_message="${9:-}"
  local update_run_id="${UU_UPDATE_RUN_ID:-}"
  local status_lock_file="${status_file}.lock" status_lock_fd
  if [[ -z "$pending_before_override" && -z "$skip_reason_code" ]] &&
    declare -p UPDATE_PENDING_BEFORE >/dev/null 2>&1; then
    pending_before_override="${UPDATE_PENDING_BEFORE[$target_id]-}"
  fi
  exec {status_lock_fd}>"$status_lock_file" || return 1
  if ! flock -x "$status_lock_fd"; then
    exec {status_lock_fd}>&-
    return 1
  fi
  python3 - "$status_file" "$target_id" "$update_status" "$exit_code" \
    "$result_code" "$reboot_required" "$processed" "$pending_before_override" \
    "$skip_reason_code" "$skip_reason_message" "$update_run_id" <<'PY'
import json
import os
import re
import sys
import tempfile
from datetime import datetime, timezone

(
    status_file, target_id, update_status, exit_code, result_code,
    reboot_required, processed, pending_override, skip_reason_code,
    skip_reason_message, update_run_id,
) = sys.argv[1:]
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except FileNotFoundError:
    payload = {"schema_version": 1, "generated_at": None, "targets": []}
except (OSError, ValueError) as exc:
    print(f"STATUS_MODEL_UPDATE_REJECTED_EXISTING_STATE: {status_file}: {exc}", file=sys.stderr)
    raise SystemExit(94)
if not isinstance(payload, dict) or not isinstance(payload.get("targets"), list):
    print(f"STATUS_MODEL_UPDATE_REJECTED_EXISTING_STATE: {status_file}: missing target list", file=sys.stderr)
    raise SystemExit(94)
targets = payload.setdefault("targets", [])
expected_id = os.environ.get("UU_API_EXPECTED_TARGET_ID", "")
expected_type = os.environ.get("UU_API_EXPECTED_TARGET_KIND", "")
expected_node = os.environ.get("UU_API_EXPECTED_TARGET_NODE", "")
if expected_type == "container":
    expected_type = "lxc"
if expected_type:
    if expected_type not in {"host", "lxc", "vm", "external"}:
        print("STATUS_MODEL_UPDATE_REJECTED_TARGET_IDENTITY: invalid expected target type", file=sys.stderr)
        raise SystemExit(46)
    if not expected_id:
        print("STATUS_MODEL_UPDATE_REJECTED_TARGET_IDENTITY: expected target ID is missing", file=sys.stderr)
        raise SystemExit(46)
    expected_ids = {
        expected_id,
        expected_id.removeprefix("guest:"),
        expected_id.removeprefix("host:"),
    }
    if target_id not in expected_ids:
        print("STATUS_MODEL_UPDATE_REJECTED_TARGET_IDENTITY: target ID mismatch", file=sys.stderr)
        raise SystemExit(46)
    if expected_type != "external" and not expected_node:
        print("STATUS_MODEL_UPDATE_REJECTED_TARGET_IDENTITY: target node is missing", file=sys.stderr)
        raise SystemExit(46)
    if expected_type == "external" and expected_node:
        print("STATUS_MODEL_UPDATE_REJECTED_TARGET_IDENTITY: external target has a node", file=sys.stderr)
        raise SystemExit(46)
record = next((item for item in targets if isinstance(item, dict) and item.get("id") == target_id), None)
if record is not None and expected_type:
    if record.get("type") not in (None, expected_type):
        print("STATUS_MODEL_UPDATE_REJECTED_TARGET_IDENTITY: target type mismatch", file=sys.stderr)
        raise SystemExit(46)
    if expected_type == "external":
        if record.get("node") not in (None, ""):
            print("STATUS_MODEL_UPDATE_REJECTED_TARGET_IDENTITY: external target node mismatch", file=sys.stderr)
            raise SystemExit(46)
    elif record.get("node") not in (None, "", expected_node):
        print("STATUS_MODEL_UPDATE_REJECTED_TARGET_IDENTITY: target node mismatch", file=sys.stderr)
        raise SystemExit(46)
if record is None:
    if expected_type:
        record = {
            "id": target_id,
            "type": expected_type,
            "node": expected_node or None,
            "transport": "ssh",
        }
    elif target_id.isdigit():
        # A numeric guest ID without an authoritative type is ambiguous.  Do
        # not manufacture an External record that a later VM/LXC capture can
        # no longer correlate with.  Explicit external callers must provide
        # the external identity through the normal target context.
        print("STATUS_MODEL_UPDATE_REJECTED_TARGET_IDENTITY: numeric target type is missing", file=sys.stderr)
        raise SystemExit(46)
    else:
        record = {"id": target_id, "type": "external", "transport": "ssh"}
    targets.append(record)
timestamp = datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
pending_before = None
baseline_error = None
effective_exit_code = int(exit_code)
requires_baseline = update_status in {"success", "completed", "completed_with_warnings"}
if requires_baseline:
    # A result-time read of updates.available is not a baseline: a post-check
    # may already have replaced it. Successful update states therefore need
    # an explicit, validated pending_before supplied by the update path.
    if not pending_override:
        baseline_error = (
            "PENDING_BEFORE_UNAVAILABLE",
            96,
            "pending_before baseline is missing; update success cannot be proven",
        )
    elif not pending_override.isdigit():
        baseline_error = (
            "PENDING_BEFORE_INVALID",
            97,
            "pending_before baseline is invalid; update success cannot be proven",
        )
    else:
        pending_before = int(pending_override)
elif pending_override:
    if not pending_override.isdigit():
        print("STATUS_MODEL_UPDATE_REJECTED_PENDING_COUNT", file=sys.stderr)
        raise SystemExit(95)
    pending_before = int(pending_override)
effective_status = "failed" if baseline_error else update_status
if baseline_error:
    error_code, effective_exit_code, error_message = baseline_error
    # Never expose the result-time count as if it were the missing baseline.
    pending_before = None
else:
    error_code = ""
    error_message = ""
# A successful updater command with no pending packages is a valid no-op,
# not an update success.  Keep the result explicit so job/API consumers do
# not mistake a completed wrapper for a completed package mutation.
if not baseline_error and pending_override and effective_status in ("success", "completed") and pending_before == 0:
    effective_status = "skipped"
if not baseline_error and effective_status in ("skipped", "unsupported"):
    # Intentional skips are terminal update results, not technical failures.
    # Normalize their persisted code so CLI, API and systemd consumers see
    # the same neutral result even when a legacy caller passed 0 or 21.
    effective_exit_code = 10
    if not skip_reason_code:
        if effective_status == "unsupported":
            skip_reason_code = "UNSUPPORTED_GUEST_OS"
            skip_reason_message = "Target is unsupported for updates."
        elif pending_before == 0:
            skip_reason_code = "NO_UPDATES_AVAILABLE"
            skip_reason_message = "No package updates were available."
        else:
            skip_reason_code = "UPDATE_SKIPPED"
            skip_reason_message = "Update was intentionally skipped."
    if not re.fullmatch(r"[A-Z0-9_]{1,64}", skip_reason_code):
        print("STATUS_MODEL_UPDATE_REJECTED_SKIP_REASON", file=sys.stderr)
        raise SystemExit(95)
    if len(skip_reason_message) > 512 or "\n" in skip_reason_message or "\r" in skip_reason_message:
        print("STATUS_MODEL_UPDATE_REJECTED_SKIP_MESSAGE", file=sys.stderr)
        raise SystemExit(95)
previous_last_update = record.get("last_update") if isinstance(record.get("last_update"), dict) else {}
last_update = {"status": effective_status, "timestamp": timestamp, "exit_code": effective_exit_code}
if update_run_id:
    if not re.fullmatch(r"ultimate-updater-update-[A-Za-z0-9_.@:-]{1,180}", update_run_id):
        print("STATUS_MODEL_UPDATE_REJECTED_RUN_ID", file=sys.stderr)
        raise SystemExit(95)
    last_update["run_id"] = update_run_id
if pending_before is not None:
    last_update["pending_before"] = pending_before
if not baseline_error and effective_status in ("skipped", "unsupported"):
    last_update["skip_reason"] = {
        "code": skip_reason_code,
        "message": skip_reason_message or None,
    }
if baseline_error:
    last_update["message"] = f"{error_code}: {error_message}"
elif result_code not in ("", "null"):
    last_update["result_code"] = int(result_code)
LIFECYCLE_ERROR_CODES = {
    "LIFECYCLE_UNSAFE_STATE",
    "LIFECYCLE_STATE_UNVERIFIED",
    "LIFECYCLE_TRANSPORT_UNAVAILABLE",
    "LIFECYCLE_TASK_GUARD_BLOCKED",
}
if effective_status == "failed" and skip_reason_code in LIFECYCLE_ERROR_CODES:
    lifecycle_message = skip_reason_message[:512].replace("\n", " ").replace("\r", " ")
    lifecycle_error = {"code": skip_reason_code, "message": lifecycle_message}
    last_update["error"] = lifecycle_error
    last_update["lifecycle_error"] = lifecycle_error
    previous_package_status = previous_last_update.get("package_status")
    if (previous_last_update.get("run_id") == update_run_id and
            previous_last_update.get("status") in {
                "success", "completed", "completed_with_warnings", "failed"
            }):
        previous_package_status = previous_package_status or previous_last_update.get("status")
    if previous_package_status in {"success", "completed", "completed_with_warnings", "failed"}:
        last_update["package_status"] = previous_package_status
    record["error"] = lifecycle_error
    record["check_status"] = "error"
if not baseline_error and reboot_required in ("true", "false"):
    last_update["reboot_required"] = reboot_required == "true"
if not baseline_error and processed not in ("", "null"):
    last_update["processed"] = int(processed)
record["last_update"] = last_update
if not baseline_error and effective_status == "skipped" and skip_reason_code == "TEMPLATE_TARGET":
    record["check_status"] = "not_checked"
    record["error"] = None
    record["skip_reason"] = {
        "code": skip_reason_code,
        "message": skip_reason_message or None,
    }
    record["updates"] = {"available": None}
    record["normal_updates"] = None
    record["security_updates"] = None
    record["packages"] = None
    record.pop("package_checked_at", None)
if (not baseline_error and effective_status in {"success", "completed", "completed_with_warnings"} and
        isinstance(record.get("error"), dict) and
        record["error"].get("code") in LIFECYCLE_ERROR_CODES):
    # This field describes the current lifecycle observation, not an archive
    # of historical failures. A later successful, baseline-validated update
    # proves that the target completed a usable lifecycle and supersedes only
    # this specific current error. Do not claim that a package check ran.
    record["error"] = None
    if record.get("check_status") == "error":
        record["check_status"] = "not_checked"
payload["generated_at"] = timestamp
directory = os.path.dirname(os.path.abspath(status_file)) or "."
os.makedirs(directory, exist_ok=True)
fd, temporary = tempfile.mkstemp(prefix=".status.", dir=directory, text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        json.dump(payload, output, indent=2)
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
    os.chmod(temporary, 0o644)
    os.replace(temporary, status_file)
except Exception:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
    raise
if baseline_error:
    print(f"{error_code}: {error_message}", file=sys.stderr)
    raise SystemExit(effective_exit_code)
PY
  local result=$?
  exec {status_lock_fd}>&-
  if [[ "$result" == 96 || "$result" == 97 ]]; then
    # Direct VM/QGA and legacy callers may intentionally ignore the function's
    # return value. Keep the enclosing update fail-closed as well.
    # shellcheck disable=SC2034 # consumed by the sourced update runner.
    UPDATE_FAILURE=true
  fi
  if [[ "$result" -eq 0 ]] && declare -p UPDATE_RESULT_RECORDED >/dev/null 2>&1; then
    local update_pending=""
    if declare -p UPDATE_PENDING_BEFORE >/dev/null 2>&1; then
      update_pending="${UPDATE_PENDING_BEFORE[$target_id]-}"
    fi
    UPDATE_RESULT_RECORDED=true
    # These flags are consumed by the sourced update runner.
    # shellcheck disable=SC2034
    UPDATE_RESULT_TARGET="$target_id"
    if [[ "$update_status" == skipped || "$update_status" == unsupported ||
      "$update_pending" == 0 ]]; then
      # shellcheck disable=SC2034
      UPDATE_WARNING=true
    fi
  fi
  return "$result"
}

STATUS_MODEL_REBOOT_FAILURE() {
  local status_file="${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}"
  local target_id="$1" exit_code="${2:-1}" message="${3:-Automatic reboot failed}"
  local status_lock_file="${status_file}.lock" status_lock_fd
  exec {status_lock_fd}>"$status_lock_file" || return 1
  if ! flock -x "$status_lock_fd"; then
    exec {status_lock_fd}>&-
    return 1
  fi
  python3 - "$status_file" "$target_id" "$exit_code" "$message" <<'PY'
import json
import os
import sys
import tempfile
from datetime import datetime, timezone

status_file, target_id, exit_code, message = sys.argv[1:]
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (FileNotFoundError, OSError, ValueError) as exc:
    print(f"STATUS_MODEL_REBOOT_FAILURE_REJECTED: {exc}", file=sys.stderr)
    raise SystemExit(94)
if not isinstance(payload, dict) or not isinstance(payload.get("targets"), list):
    raise SystemExit(94)
record = next((item for item in payload["targets"]
               if isinstance(item, dict) and str(item.get("id")) == target_id), None)
if record is None:
    raise SystemExit(94)
last_update = record.get("last_update")
if not isinstance(last_update, dict):
    last_update = {}
last_update["status"] = "failed"
last_update["exit_code"] = int(exit_code)
last_update["reboot_error"] = message[:512]
last_update["reboot_required"] = True
last_update["reboot_attempted_at"] = datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
record["last_update"] = last_update
payload["generated_at"] = datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
directory = os.path.dirname(os.path.abspath(status_file)) or "."
os.makedirs(directory, exist_ok=True)
fd, temporary = tempfile.mkstemp(prefix=".status.", dir=directory, text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        json.dump(payload, output, indent=2)
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
    os.chmod(temporary, 0o644)
    os.replace(temporary, status_file)
except Exception:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
    raise
PY
  local result=$?
  exec {status_lock_fd}>&-
  return "$result"
}

# Optional, run-scoped diagnostics for the External update-all lifecycle.
# Disabled by default and deliberately limited to status metadata; this never
# changes the authoritative status model.
STATUS_MODEL_TRACE_EVENT() {
  [[ "${UU_EXTERNAL_LIFECYCLE_TRACE:-false}" == true ]] || return 0
  local trace_file="${UU_EXTERNAL_LIFECYCLE_TRACE_FILE:-}"
  local checkpoint="${1:-}" target_id="${2:-}" helper_rc="${3:-}"
  [[ -n "$trace_file" && -n "$checkpoint" ]] || return 0
  local trace_lock="${trace_file}.lock" trace_lock_fd
  mkdir -p -- "$(dirname -- "$trace_file")" 2>/dev/null || return 1
  exec {trace_lock_fd}>"$trace_lock" || return 1
  if ! flock -x "$trace_lock_fd"; then
    exec {trace_lock_fd}>&-
    return 1
  fi
  python3 - "$trace_file" "$checkpoint" "$target_id" "$helper_rc" \
    "${STATUS_MODEL_FILE:-${LOCAL_FILES:-/etc/ultimate-updater}/status.json}" <<'PY'
import json
import os
import sys
from datetime import datetime, timezone

trace_file, checkpoint, requested_target, helper_rc, status_file = sys.argv[1:]
try:
    real_status = os.path.realpath(status_file)
except OSError:
    real_status = status_file
event_time = datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
base = {
    "timestamp": event_time,
    "checkpoint": checkpoint,
    "status_file": status_file,
    "realpath": real_status,
    "helper_rc": int(helper_rc) if helper_rc.lstrip("-").isdigit() else (helper_rc or None),
}
try:
    stat = os.stat(status_file)
    base.update({"device": stat.st_dev, "inode": stat.st_ino, "size": stat.st_size,
                 "mtime": datetime.fromtimestamp(stat.st_mtime, timezone.utc).isoformat()})
except OSError:
    base.update({"device": None, "inode": None, "size": None, "mtime": None})
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError):
    payload = {}
targets = payload.get("targets") if isinstance(payload, dict) else []
if not isinstance(targets, list):
    targets = []
selected = [item for item in targets if isinstance(item, dict) and
            ((not requested_target and item.get("type") == "external") or
             (requested_target and item.get("id") == requested_target))]
if not selected:
    selected = [{}]
for item in selected:
    result = item.get("last_update") if isinstance(item.get("last_update"), dict) else {}
    updates = item.get("updates") if isinstance(item.get("updates"), dict) else {}
    event = dict(base)
    event.update({
        "target_id": item.get("id") or requested_target or None,
        "generated_at": payload.get("generated_at") if isinstance(payload, dict) else None,
        "last_update_status": result.get("status"),
        "last_update_timestamp": result.get("timestamp"),
        "exit_code": result.get("exit_code"),
        "pending_before": result.get("pending_before"),
        "updates_available": updates.get("available"),
        "check_status": item.get("check_status"),
    })
    with open(trace_file, "a", encoding="utf-8") as output:
        json.dump(event, output, sort_keys=True)
        output.write("\n")
        output.flush()
PY
  local result=$?
  exec {trace_lock_fd}>&-
  return "$result"
}

# Return success only when the structured status model contains a positive
# security-update count in the notification scope.  Unknown, failed, and
# unreachable targets are not converted to zero by this gate.
STATUS_MODEL_HAS_SECURITY_UPDATES() {
  local status_file="${1:-${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}}"
  local scope_target="${2:-}" scope_kind="${3:-}"
  python3 - "$status_file" "$scope_target" "$scope_kind" <<'PY'
import json
import sys

status_file, scope_target, scope_kind = sys.argv[1:]
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError):
    raise SystemExit(2)

targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    raise SystemExit(2)

def target_matches_scope(target):
    if not scope_target:
        return True
    wanted = str(scope_target)
    target_id = str(target.get("id") or "")
    if scope_kind == "node":
        if target.get("type") != "host":
            return False
        candidates = {wanted, wanted.removeprefix("host:"), wanted.removeprefix("node-")}
        values = {
            target_id,
            target_id.removeprefix("host:"),
            str(target.get("node") or ""),
            str(target.get("name") or ""),
        }
        return bool(candidates & values) or wanted == "host"
    candidates = {wanted, wanted.removeprefix("guest:"), wanted.removeprefix("host:")}
    values = {target_id, target_id.removeprefix("guest:"), target_id.removeprefix("host:")}
    return bool(candidates & values)

selected = [
    target for target in targets
    if isinstance(target, dict) and target_matches_scope(target)
]
if scope_target and not selected:
    raise SystemExit(2)

for target in selected:
    status = target.get("check_status")
    if status not in ("ok", "updates_available") or target.get("reachable") is not True:
        continue
    value = target.get("security_updates")
    if isinstance(value, int) and not isinstance(value, bool) and value > 0:
        raise SystemExit(0)
raise SystemExit(1)
PY
}

# Render the compact login summary from the structured status model.  The raw
# check log remains a diagnostic artifact and is intentionally not an input to
# this renderer.
STATUS_MODEL_RENDER_WELCOME() {
  local status_file="${1:-${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}}"
  python3 - "$status_file" <<'PY'
import json
import os
import re
import sys

status_file = sys.argv[1]
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError):
    print("Update status unavailable.")
    raise SystemExit(0)

targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    print("Update status unavailable.")
    raise SystemExit(0)

color_mode = os.environ.get("UU_WELCOME_COLOR", "auto").lower()
use_color = color_mode == "always" or (color_mode == "auto" and sys.stdout.isatty())
COLORS = {
    "cyan": "\033[36m",
    "green": "\033[1;92m",
    "orange": "\033[1;33m",
    "red": "\033[1;91m",
    "reset": "\033[0m",
}

def paint(value, color):
    return f"{COLORS[color]}{value}{COLORS['reset']}" if use_color else value

def clean_id(target):
    value = str(target.get("id") or "unknown")
    return re.sub(r"^(guest:|host:|external:)", "", value)

def label(target):
    kind = str(target.get("type") or "external").lower()
    identifier = clean_id(target)
    name = str(target.get("name") or "").strip()
    if kind == "host":
        hostname = target.get('node') or name or identifier
        return f"{paint('Host', 'cyan')} : {paint(hostname, 'green')}"
    prefix = {"lxc": "LXC", "vm": "VM", "external": "External"}.get(kind, kind.title())
    target_label = f"{prefix} {identifier}"
    if name and name != identifier:
        target_label += f" : {name}"
    return paint(target_label, "green")

def integer(target, field):
    value = target.get(field)
    return str(value) if isinstance(value, int) and not isinstance(value, bool) else "Unknown"

def positive_updates(target):
    split = "normal_updates" in target or "security_updates" in target
    if split:
        return any(isinstance(target.get(field), int) and
                   not isinstance(target.get(field), bool) and target.get(field) > 0
                   for field in ("normal_updates", "security_updates"))
    values = target.get("updates")
    available = values.get("available") if isinstance(values, dict) else None
    return isinstance(available, int) and not isinstance(available, bool) and available > 0

def needs_listing(target):
    return positive_updates(target) or target.get("reboot_required") is True

def natural_key(value):
    return [int(part) if part.isdigit() else part.casefold()
            for part in re.split(r"(\d+)", str(value))]

def target_node(target):
    return str(target.get("node") or "").strip()

def target_sort_key(target):
    identifier = clean_id(target)
    numeric = int(identifier) if identifier.isdigit() else None
    return (numeric is None, numeric if numeric is not None else natural_key(identifier),
            str(target.get("name") or "").casefold(), identifier.casefold())

checked_targets = [
    target for target in targets
    if isinstance(target, dict) and
    target.get("check_status") in ("ok", "updates_available") and
    target.get("reachable") is True
]

node_targets = {}
external_targets = []
for target in checked_targets:
    kind = str(target.get("type") or "external").lower()
    if kind == "external":
        if needs_listing(target):
            external_targets.append(target)
    elif needs_listing(target):
        node_targets.setdefault(target_node(target) or "Unassigned", []).append(target)

# A checked host with no own updates and no pending reboot still heads a node
# block when one of its guests is listed. It contributes no fabricated count
# of its own.
for target in checked_targets:
    if str(target.get("type") or "").lower() == "host":
        node = target_node(target) or "Unassigned"
        if node in node_targets and not needs_listing(target):
            node_targets[node].append(target)

def metric(target, field, prefix):
    return f"{prefix}:{integer(target, field)}"

def compact_name(target, width):
    name = str(target.get("name") or clean_id(target))
    if len(name) <= width:
        return name
    if width < 4:
        return name[:width]
    return name[:width - 3] + "..."

def guest_line(target, name_width, id_width):
    identifier = clean_id(target)
    name = compact_name(target, name_width)
    prefix = f"  {identifier:<{id_width}} {name:<{name_width}}"
    if "normal_updates" in target or "security_updates" in target:
        security = paint(metric(target, "security_updates", "S"), "orange")
        normal = metric(target, "normal_updates", "N")
        line = f"{prefix} {security} {normal}"
    else:
        values = target.get("updates")
        available = values.get("available") if isinstance(values, dict) else None
        value = str(available) if isinstance(available, int) and not isinstance(available, bool) else "Unknown"
        line = f"{prefix} Updates:{value}"
    if target.get("reboot_required") is True:
        line += f"  {paint('Reboot', 'orange')}"
    return paint(line[:len(prefix)], "green") + line[len(prefix):]

def host_header(node, host):
    reboot = host is not None and host.get("reboot_required") is True
    if reboot:
        header = f"{paint('Host', 'cyan')} : {paint(node, 'green')}"
    else:
        header = paint(node, "cyan")
    if host is not None and positive_updates(host):
        if "normal_updates" in host or "security_updates" in host:
            header += f"  {paint(metric(host, 'security_updates', 'S'), 'orange')} {metric(host, 'normal_updates', 'N')}"
        else:
            values = host.get("updates")
            available = values.get("available") if isinstance(values, dict) else None
            if isinstance(available, int) and not isinstance(available, bool):
                header += f"  Updates:{available}"
    if reboot:
        header += "\n" + paint(" Reboot required", "orange")
    return header

rendered_nodes = []
for node in sorted(node_targets, key=natural_key):
    targets_for_node = sorted(node_targets[node],
                              key=lambda target: (target.get("type") != "host",
                                                  target_sort_key(target)))
    host = next((target for target in targets_for_node
                 if str(target.get("type") or "").lower() == "host"), None)
    guests = [target for target in targets_for_node if target is not host]
    rendered_nodes.append((node, host, guests))

name_width = min(24, max(
    [len(str(target.get("name") or clean_id(target)))
     for _, _, guests in rendered_nodes for target in guests] or [0]
))
id_width = max([len(clean_id(target)) for _, _, guests in rendered_nodes for target in guests] or [1])

for block_index, (node, host, guests) in enumerate(rendered_nodes):
    if block_index:
        print()
    print(host_header(node, host))
    for target in guests:
        print(guest_line(target, name_width, id_width))

if external_targets:
    if rendered_nodes:
        print()
    print(paint("External", "cyan"))
    external_width = min(24, max(len(str(target.get("name") or clean_id(target)))
                             for target in external_targets))
    external_id_width = max(len(clean_id(target)) for target in external_targets)
    for target in sorted(external_targets,
                         key=lambda item: (str(item.get("name") or "").casefold(),
                                            clean_id(item).casefold())):
        print(guest_line(target, external_width, external_id_width))
PY
}

# Remove terminal control sequences at the notification boundary. Terminal
# output and persisted logs intentionally retain their ANSI formatting; only
# text that is about to leave through a notification provider is normalized.
STATUS_MODEL_STRIP_ANSI() {
  python3 -c '
import re
import sys

ansi = re.compile(
    r"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07]*(?:\x07|\x1b\\))"
    r"|\[(?:[0-9]{1,3}(?:;[0-9]{1,3})*)?m"
)
sys.stdout.write(ansi.sub("", sys.stdin.read()))
'
}

# Configure the legacy CLI colour variables once for both update/check entry
# points.  Automatic colours require an interactive stdout and stderr; direct
# cron pipes therefore stay readable without changing interactive output.
# UU_COLOR=always / UU_FORCE_COLOR=true are explicit opt-ins for callers that
# intentionally need colour in a non-interactive stream.  UU_COLOR=never and
# NO_COLOR remain explicit suppression mechanisms.
# shellcheck disable=SC2034 # These variables are consumed by sourced callers.
STATUS_MODEL_CONFIGURE_CLI_COLORS() {
  local mode="${UU_COLOR:-auto}" use_color=false
  if [[ "$mode" == never || -n "${NO_COLOR+x}" ]]; then
    use_color=false
  elif [[ "${UU_FORCE_COLOR:-false}" == true || "$mode" == always ]]; then
    use_color=true
  elif [[ "$mode" == auto &&
    -t 1 && -t 2 && "${TERM:-}" != dumb ]]; then
    use_color=true
  fi
  if [[ "$use_color" == true ]]; then
    BL="\e[36m"
    OR="\e[1;33m"
    RD="\e[1;91m"
    GN="\e[1;92m"
    CL="\e[0m"
  else
    BL=""
    OR=""
    RD=""
    GN=""
    CL=""
  fi
}

# Deliver sanitized UTF-8 plaintext while retaining the existing mail headers
# and rejecting configuration-derived header injection.
STATUS_MODEL_SEND_TEXT_MAIL() {
  local subject="${1:-}" sender="${2:-}" recipient="${3:-}"

  if [[ "$subject" == *$'\r'* || "$subject" == *$'\n'* ||
    "$sender" == *$'\r'* || "$sender" == *$'\n'* ||
    "$recipient" == *$'\r'* || "$recipient" == *$'\n'* ]]; then
    return 2
  fi

  STATUS_MODEL_STRIP_ANSI |
    mail \
      -a 'Content-Type: text/plain; charset=UTF-8' \
      -a 'Content-Transfer-Encoding: 8bit' \
      -r "$sender" \
      -s "$subject" \
      "$recipient"
}

# Convert the existing plain-text notification body into a small, safe HTML
# document immediately before delivery.  The text renderer remains the source
# of truth for notification content and selection; this helper only changes
# the wire representation for mail clients that collapse plain-text newlines.
# The conversion is based on the HTML mail formatting contributed by Negalein
# in the Ultimate Updater ioBroker forum thread.
STATUS_MODEL_SEND_HTML_MAIL() {
  local subject="${1:-}" sender="${2:-}" recipient="${3:-}"

  # mail(1) receives these values as headers.  Reject line breaks rather than
  # allowing configuration data to become additional mail headers.
  if [[ "$subject" == *$'\r'* || "$subject" == *$'\n'* ||
    "$sender" == *$'\r'* || "$sender" == *$'\n'* ||
    "$recipient" == *$'\r'* || "$recipient" == *$'\n'* ]]; then
    return 2
  fi

  STATUS_MODEL_STRIP_ANSI | python3 -c '
import html
import sys

body = sys.stdin.read()
lines = body.splitlines()
if not lines:
    lines = [""]

print("<!doctype html><html><body style=\"font-family:Arial,sans-serif;font-size:11pt;white-space:pre-wrap;overflow-wrap:anywhere\">")
for line in lines:
    content = html.escape(line) if line else "&nbsp;"
    print(f"<div style=\"margin:0;line-height:1.35;white-space:pre-wrap;overflow-wrap:anywhere\">{content}</div>")
print("</body></html>")
' | mail \
    -a 'Content-Type: text/html; charset=UTF-8' \
    -a 'Content-Transfer-Encoding: 8bit' \
    -r "$sender" \
    -s "$subject" \
    "$recipient"
}

# Deliver a UTF-8 multipart/alternative message through the local sendmail
# interface. Python's standard email package builds the MIME message so both
# plain-text and HTML clients receive an appropriate representation. The
# sendmail interface is preferred for predictable MIME handling; if it is
# missing or cannot deliver, retain compatibility with the existing mail(1)
# HTML path and its plaintext fallback.
STATUS_MODEL_SEND_MULTIPART_MAIL() {
  local subject="${1:-}" sender="${2:-}" recipient="${3:-}"
  local temp_dir raw_body clean_body sendmail_path

  # Reject header injection from configuration-derived values.
  if [[ "$subject" == *$'\r'* || "$subject" == *$'\n'* ||
    "$sender" == *$'\r'* || "$sender" == *$'\n'* ||
    "$recipient" == *$'\r'* || "$recipient" == *$'\n'* ]]; then
    return 2
  fi

  temp_dir=$(mktemp -d "${TMPDIR:-/tmp}/uu-mail.XXXXXX") || return 1
  chmod 700 "$temp_dir" 2>/dev/null || {
    rm -rf "$temp_dir"
    return 1
  }
  raw_body="$temp_dir/body.raw"
  clean_body="$temp_dir/body.clean"

  # Save stdin once so the same notification can be retried through mail(1)
  # after a missing or unsuccessful sendmail transport.
  cat > "$raw_body" || {
    rm -rf "$temp_dir"
    return 1
  }

  # Reuse the central sanitizer so every notification transport applies the
  # same ANSI policy. The Python MIME builder receives already-clean text.
  if ! STATUS_MODEL_STRIP_ANSI < "$raw_body" > "$clean_body"; then
    rm -rf "$temp_dir"
    return 1
  fi

  sendmail_path=$(command -v sendmail 2>/dev/null || true)
  if [[ -n "$sendmail_path" ]] &&
    python3 -c '
import email.policy
import html
import subprocess
import sys
from email.message import EmailMessage

subject, sender, recipient, sendmail = sys.argv[1:5]
body = sys.stdin.read()

lines = body.splitlines()
if not lines:
    lines = [""]

html_body = [
    "<!doctype html><html><body style=\"font-family:Arial,sans-serif;"
    "font-size:11pt;white-space:pre-wrap;overflow-wrap:anywhere\">"
]
for line in lines:
    content = html.escape(line) if line else "&nbsp;"
    html_body.append(
        f"<div style=\"margin:0;line-height:1.35;"
        f"white-space:pre-wrap;overflow-wrap:anywhere\">{content}</div>"
    )
html_body.append("</body></html>")

message = EmailMessage(policy=email.policy.SMTP)
message["From"] = sender
message["To"] = recipient
message["Subject"] = subject

message.set_content(body, subtype="plain", charset="utf-8", cte="8bit")
message.add_alternative(
    "\n".join(html_body),
    subtype="html",
    charset="utf-8",
    cte="8bit",
)

try:
    result = subprocess.run(
        [sendmail, "-t", "-i", "-f", sender],
        input=message.as_bytes(),
        check=False,
    )
except OSError as exc:
    print(f"Unable to execute sendmail: {exc}", file=sys.stderr)
    sys.exit(1)

sys.exit(result.returncode)
' "$subject" "$sender" "$recipient" "$sendmail_path" < "$clean_body"; then
    rm -rf "$temp_dir"
    return 0
  fi

  # Preserve the pre-multipart mail(1) transport for systems without a
  # working sendmail executable. Prefer the existing HTML rendering and fall
  # back to plain text if the installed mail implementation rejects HTML.
  if STATUS_MODEL_SEND_HTML_MAIL "$subject" "$sender" "$recipient" < "$clean_body"; then
    rm -rf "$temp_dir"
    return 0
  fi

  if STATUS_MODEL_SEND_TEXT_MAIL "$subject" "$sender" "$recipient" < "$clean_body"; then
    rm -rf "$temp_dir"
    return 0
  fi

  rm -rf "$temp_dir"
  return 1
}

# Deliver the already-rendered notification through the optional provider-
# neutral Apprise helper.  A configured remote handoff is authoritative on the
# controller; suppress worker delivery so one event cannot be sent twice.
# Provider configuration is discovered by the helper and is never placed in
# argv, logs, status.json, or API responses.
STATUS_MODEL_SEND_APPRISE() {
  local status_file="${1:-${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}}"
  local kind="${2:-check}" state="${3:-empty}" body="${4:-}" run_started_at="${5:-}"
  local urls_file="${UU_APPRISE_URLS_FILE:-/etc/ultimate-updater/apprise-urls}"
  local helper="${UU_APPRISE_HELPER:-${LOCAL_FILES:-/etc/ultimate-updater}/notification-apprise.py}"
  local python_bin="${UU_APPRISE_PYTHON:-python3}"

  [[ "${UU_REMOTE_NODE_HANDOFF:-false}" != true ]] || return 0
  [[ -e "$urls_file" || -L "$urls_file" ]] || return 0
  [[ "$helper" == /* && -f "$helper" ]] || {
    printf 'Apprise notification helper unavailable.\n' >&2
    return 69
  }
  if [[ "$python_bin" == /* ]]; then
    [[ -x "$python_bin" ]] || {
      printf 'Apprise notification interpreter unavailable.\n' >&2
      return 69
    }
  else
    command -v "$python_bin" >/dev/null 2>&1 || {
      printf 'Apprise notification interpreter unavailable.\n' >&2
      return 69
    }
  fi
  printf '%s\n' "$body" |
    STATUS_MODEL_STRIP_ANSI |
    "$python_bin" "$helper" "$kind" "$status_file" "$state" "$run_started_at"
}

# A scheduled success heartbeat is deliberately separate from Apprise.  It is
# an opt-in, file-configured signal for the completed read-only inventory run;
# it never becomes part of the functional check result.
STATUS_MODEL_SCHEDULED_HEARTBEAT_CONTEXT() {
  [[ "${UU_CHECK_JOB_EXECUTION:-false}" == true ]] || return 1
  [[ "${UU_SCHEDULED_CHECK:-false}" == true ]] || return 1
  [[ "${UU_JOB_SOURCE:-}" == initial-inventory ]] || return 1
  [[ "${UU_GLOBAL_CHECK:-false}" == true ]] || return 1
  [[ "${UU_SINGLE_TARGET:-false}" != true ]] || return 1
  [[ "${UU_SINGLE_TARGET_CHECK:-false}" != true ]] || return 1
  [[ "${UU_REMOTE_NODE_HANDOFF:-false}" != true ]] || return 1
}

# Validate the complete current inventory before a success signal is eligible.
# This intentionally fails closed: a missing timestamp, target, count, or
# successful status is not sufficient evidence for a heartbeat.
STATUS_MODEL_SCHEDULED_HEARTBEAT_ELIGIBLE() {
  local check_result="${1:-1}" external_result="${2:-1}"
  local status_file="${3:-${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}}"
  local notification_result="${4:-1}" run_started_at="${5:-}"
  local zero_target_file="${6:-${UU_TEMP_STATE_DIR:+$UU_TEMP_STATE_DIR/check.zero-target}}"
  zero_target_file="${zero_target_file:-${status_file}.zero-target}"

  STATUS_MODEL_SCHEDULED_HEARTBEAT_CONTEXT || return 1
  [[ "$check_result" == 0 && "$external_result" == 0 && "$notification_result" == 0 ]] || return 1
  [[ ! -e "$zero_target_file" ]] || return 1
  [[ -n "$run_started_at" && -f "$status_file" && ! -L "$status_file" ]] || return 1

  python3 - "$status_file" "$run_started_at" <<'PY'
import json
import sys
from datetime import datetime, timezone

status_file, started_at = sys.argv[1:]

def timestamp(value):
    if not isinstance(value, str) or not value:
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return None
    if parsed.tzinfo is None:
        return None
    return parsed.astimezone(timezone.utc)

started = timestamp(started_at)
if started is None:
    raise SystemExit(1)

try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)

if not isinstance(payload, dict) or payload.get("schema_version") != 1:
    raise SystemExit(1)
generated = timestamp(payload.get("generated_at"))
targets = payload.get("targets")
if generated is None or generated < started or not isinstance(targets, list) or not targets:
    raise SystemExit(1)

seen = set()
allowed_types = {"host", "lxc", "vm", "external"}
for target in targets:
    if not isinstance(target, dict):
        raise SystemExit(1)
    target_id = target.get("id")
    target_type = target.get("type")
    if not isinstance(target_id, str) or not target_id or target_id in seen:
        raise SystemExit(1)
    if target_type not in allowed_types:
        raise SystemExit(1)
    seen.add(target_id)
    if target_type != "external" and not isinstance(target.get("node"), str):
        raise SystemExit(1)
    if target_type == "external" and target.get("node") not in (None, ""):
        raise SystemExit(1)
    if target.get("reachable") is not True:
        raise SystemExit(1)
    if target.get("check_status") not in {"ok", "updates_available"}:
        raise SystemExit(1)
    if target.get("error") not in (None, {}):
        raise SystemExit(1)
    if target.get("skip_reason") not in (None, {}):
        raise SystemExit(1)
    if target.get("reboot_required") is True:
        raise SystemExit(1)
    if target.get("package_data_invalidated") is True:
        raise SystemExit(1)
    if target.get("package_mutation_in_progress") is True:
        raise SystemExit(1)
    if target.get("package_check_started_during_mutation") is True:
        raise SystemExit(1)
    last_check = timestamp(target.get("last_check"))
    if last_check is None or last_check < started:
        raise SystemExit(1)
    updates = target.get("updates")
    available = updates.get("available") if isinstance(updates, dict) else None
    if type(available) is not int or available < 0:
        raise SystemExit(1)
raise SystemExit(0)
PY
}

STATUS_MODEL_HEARTBEAT_PROTECTED_FILE() {
  local path="${1:-}" mode owner file_type parent parent_mode parent_owner
  [[ "$path" == /* && -f "$path" && ! -L "$path" ]] || return 1
  IFS=: read -r mode owner file_type < <(stat -c '%a:%u:%F' -- "$path" 2>/dev/null) || return 1
  [[ "$mode" == 600 || "$mode" == 0600 ]] || return 1
  [[ "$owner" == "$EUID" && "$file_type" == regular* ]] || return 1
  parent=${path%/*}
  [[ -n "$parent" && -d "$parent" && ! -L "$parent" ]] || return 1
  IFS=: read -r parent_mode parent_owner < <(stat -c '%a:%u' -- "$parent" 2>/dev/null) || return 1
  [[ "$parent_owner" == "$EUID" || "$parent_owner" == 0 ]] || return 1
  (( 8#$parent_mode & 022 )) && return 1
  return 0
}

STATUS_MODEL_HEARTBEAT_READ_PROTECTED() {
  local path="${1:-}"
  python3 - "$path" "$EUID" <<'PY'
import os
import stat
import sys

path, expected_uid = sys.argv[1:]
try:
    expected_uid = int(expected_uid)
    parent = os.path.dirname(path) or "/"
    parent_stat = os.lstat(parent)
    if (not stat.S_ISDIR(parent_stat.st_mode) or stat.S_ISLNK(parent_stat.st_mode) or
            parent_stat.st_mode & 0o022 or parent_stat.st_uid not in {0, expected_uid}):
        raise ValueError
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        metadata = os.fstat(descriptor)
        if (not stat.S_ISREG(metadata.st_mode) or stat.S_IMODE(metadata.st_mode) != 0o600 or
                metadata.st_uid != expected_uid or metadata.st_size > 8192):
            raise ValueError
        with os.fdopen(descriptor, encoding="utf-8", closefd=False) as source:
            value = source.read(8193)
    finally:
        os.close(descriptor)
    if len(value) > 8192:
        raise ValueError
    sys.stdout.write(value)
except (OSError, UnicodeError, TypeError, ValueError, IndexError):
    raise SystemExit(1)
PY
}

STATUS_MODEL_SEND_SUCCESS_HEARTBEAT() {
  local run_id="${1:-}"
  local url_file="${UU_HEARTBEAT_URL_FILE:-/etc/ultimate-updater/scheduled-heartbeat-url}"
  local token_file="${UU_HEARTBEAT_TOKEN_FILE:-/etc/ultimate-updater/scheduled-heartbeat-token}"
  local state_file="${UU_HEARTBEAT_STATE_FILE:-/var/lib/ultimate-updater/scheduled-heartbeat.state}"
  local url token state_parent lock_file state_tmp

  STATUS_MODEL_SCHEDULED_HEARTBEAT_CONTEXT || return 0
  [[ "$run_id" =~ ^[A-Za-z0-9._:-]{1,256}$ ]] || return 69
  [[ "$url_file" == /* && "$token_file" == /* && "$state_file" == /* ]] || return 69
  # No URL file means the feature is disabled and must not create state or
  # perform any network action.
  [[ -e "$url_file" || -L "$url_file" ]] || return 0
  url=$(STATUS_MODEL_HEARTBEAT_READ_PROTECTED "$url_file") || {
    printf 'Scheduled success heartbeat configuration is invalid.\n' >&2
    return 69
  }
  token=$(STATUS_MODEL_HEARTBEAT_READ_PROTECTED "$token_file") || {
    printf 'Scheduled success heartbeat token configuration is invalid.\n' >&2
    return 69
  }
  [[ "$url" == http://* || "$url" == https://* ]] || {
    printf 'Scheduled success heartbeat endpoint is invalid.\n' >&2
    return 69
  }
  [[ -n "$token" && "$token" != *$'\r'* && "$token" != *$'\n'* &&
    "$url" != *' '* && "$url" != *$'\t'* &&
    "$url" != *$'\r'* && "$url" != *$'\n'* && "$url" != *'@'* &&
    "$url" != *'#'* ]] || {
    printf 'Scheduled success heartbeat endpoint or token is invalid.\n' >&2
    return 69
  }
  if ! python3 - "$url" <<'PY'
from urllib.parse import urlsplit
import sys

try:
    value = sys.argv[1]
    parsed = urlsplit(value)
    if parsed.scheme not in {"http", "https"} or not parsed.hostname:
        raise ValueError
    if parsed.username or parsed.password or parsed.fragment or parsed.query:
        raise ValueError
    if any(ord(char) < 32 or ord(char) == 127 for char in value):
        raise ValueError
    parsed.port
except (IndexError, TypeError, ValueError):
    raise SystemExit(1)
PY
  then
    printf 'Scheduled success heartbeat endpoint is invalid.\n' >&2
    return 69
  fi

  state_parent=${state_file%/*}
  if [[ ! -e "$state_parent" ]]; then
    ( umask 077; mkdir -p -- "$state_parent" ) || return 69
  fi
  [[ -d "$state_parent" && ! -L "$state_parent" ]] || return 69
  lock_file="$state_file.lock"
  [[ ! -L "$lock_file" ]] || return 69
  exec {STATUS_MODEL_HEARTBEAT_LOCK_FD}>"$lock_file" || return 69
  chmod 600 -- "$lock_file" 2>/dev/null || {
    eval "exec ${STATUS_MODEL_HEARTBEAT_LOCK_FD}>&-"
    return 69
  }
  STATUS_MODEL_HEARTBEAT_PROTECTED_FILE "$lock_file" || {
    eval "exec ${STATUS_MODEL_HEARTBEAT_LOCK_FD}>&-"
    return 69
  }
  flock -x "$STATUS_MODEL_HEARTBEAT_LOCK_FD" || {
    eval "exec ${STATUS_MODEL_HEARTBEAT_LOCK_FD}>&-"
    return 69
  }
  if [[ -L "$state_file" ]]; then
    eval "exec ${STATUS_MODEL_HEARTBEAT_LOCK_FD}>&-"
    return 69
  fi
  if [[ -e "$state_file" ]] && ! STATUS_MODEL_HEARTBEAT_PROTECTED_FILE "$state_file"; then
    eval "exec ${STATUS_MODEL_HEARTBEAT_LOCK_FD}>&-"
    return 69
  fi
  if [[ -f "$state_file" ]] && grep -Fqx -- "$run_id" "$state_file" 2>/dev/null; then
    eval "exec ${STATUS_MODEL_HEARTBEAT_LOCK_FD}>&-"
    return 0
  fi
  state_tmp="${state_file}.tmp.$$"
  ( umask 077; printf '%s\n' "$run_id" >"$state_tmp" && chmod 600 -- "$state_tmp" && mv -f -- "$state_tmp" "$state_file" ) || {
    rm -f -- "$state_tmp"
    eval "exec ${STATUS_MODEL_HEARTBEAT_LOCK_FD}>&-"
    return 69
  }
  if ! printf 'Authorization: Bearer %s\n' "$token" |
    curl --fail --silent --proto '=http,https' --max-redirs 0 \
      --connect-timeout 5 --max-time 20 --request POST --header @- "$url" \
      >/dev/null 2>/dev/null; then
    printf 'Scheduled success heartbeat delivery failed; check result is unchanged.\n' >&2
    eval "exec ${STATUS_MODEL_HEARTBEAT_LOCK_FD}>&-"
    return 69
  fi
  eval "exec ${STATUS_MODEL_HEARTBEAT_LOCK_FD}>&-"
  return 0
}

# Render and optionally send one notification from the unified status model.
# The first output line is an internal decision marker; callers remove it
# before writing the human-readable mail body.
STATUS_MODEL_SEND_NOTIFICATION() {
  local status_file="${1:-${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}}"
  local config_file="${2:-${LOCAL_FILES:-/etc/ultimate-updater}/update.conf}"
  local email_user email_sender email_no_updates email_only_security email_daily_check email_single_runs
  local email_allowed=true
  local email_rc=0 apprise_rc=0 email_required=false apprise_required=false

  email_user=$(awk -F'"' '/^EMAIL_USER=/ {print $2}' "$config_file" 2>/dev/null)
  email_sender=$(awk -F'"' '/^EMAIL_SENDER=/ {print $2}' "$config_file" 2>/dev/null)
  email_no_updates=$(awk -F'"' '/^EMAIL_NO_UPDATES=/ {print $2}' "$config_file" 2>/dev/null)
  email_daily_check=$(awk -F'"' '/^EMAIL_DAILY_CHECK=/ {print $2}' "$config_file" 2>/dev/null)
  email_only_security=$(awk -F'"' '/^EMAIL_ONLY_SECURITY=/ {print $2}' "$config_file" 2>/dev/null)
  email_single_runs=$(awk -F'"' '/^EMAIL_SINGLE_RUNS=/ {print $2}' "$config_file" 2>/dev/null)
  email_user="${email_user:-root}"
  email_sender="${email_sender:-$USER}"
  email_sender=$(STATUS_MODEL_EXPAND_SENDER "$email_sender")
  email_no_updates="${email_no_updates:-false}"
  email_daily_check="${email_daily_check:-true}"
  email_only_security="${email_only_security:-false}"
  email_single_runs="${email_single_runs:-false}"

  # Scheduler units mark their invocation explicitly.  This gate applies only
  # to scheduled checks; manual global checks and updates remain independent.
  # Keep it before the single-target policy so a scheduled selected-target
  # check is governed by EMAIL_DAILY_CHECK rather than the manual-run switch.
  if [[ ( "${UU_JOB_SOURCE:-}" == scheduler || "${UU_SCHEDULED_CHECK:-false}" == true ) && "$email_daily_check" != true ]]; then
    email_allowed=false
  fi

  local render_target="" render_kind=""
  if [[ "${UU_SINGLE_TARGET:-false}" == true ]]; then
    if [[ "${UU_JOB_SOURCE:-}" != scheduler && "${UU_SCHEDULED_CHECK:-false}" != true ]]; then
      [[ "$email_single_runs" == true ]] || email_allowed=false
    fi
    render_target="${UU_SINGLE_TARGET_ID:-}"
    render_kind="${UU_SINGLE_TARGET_KIND:-target}"
  fi

  local notification state body
  notification=$(STATUS_MODEL_RENDER_NOTIFICATION "$status_file" check "$render_target" "$render_kind") || return 1
  state=${notification%%$'\n'*}
  state=${state#STATE=}
  body=${notification#*$'\n'}

  local email_security_allowed=true
  if [[ "$email_only_security" == true ]] &&
    ! STATUS_MODEL_HAS_SECURITY_UPDATES "$status_file" "$render_target" "$render_kind"; then
    email_security_allowed=false
  fi
  [[ "$email_allowed" == true ]] || email_security_allowed=false

  case "$state" in
    updates|issues)
      if [[ "$email_security_allowed" == true ]]; then
        email_required=true
        printf '%s\n' "$body" |
          STATUS_MODEL_SEND_MULTIPART_MAIL "Ultimate Updater summary - $HOSTNAME" "$email_sender" "$email_user" || email_rc=$?
      fi
      ;;
    current)
      if [[ "$email_no_updates" == true ]]; then
        email_required=true
        printf '%s\n' "No updates found during search" |
          STATUS_MODEL_SEND_MULTIPART_MAIL "Ultimate Updater" "$email_sender" "$email_user" || email_rc=$?
      fi
      ;;
    empty)
      return 1
      ;;
    *)
      return 1
      ;;
  esac
  if [[ "${UU_REMOTE_NODE_HANDOFF:-false}" != true &&
    ( -e "${UU_APPRISE_URLS_FILE:-/etc/ultimate-updater/apprise-urls}" ||
      -L "${UU_APPRISE_URLS_FILE:-/etc/ultimate-updater/apprise-urls}" ) ]]; then
    apprise_required=true
  fi
  STATUS_MODEL_SEND_APPRISE "$status_file" check "$state" "$body" || apprise_rc=$?
  if STATUS_MODEL_SCHEDULED_HEARTBEAT_CONTEXT &&
    { [[ "$email_required" == true && "$email_rc" -ne 0 ]] ||
      [[ "$apprise_required" == true && "$apprise_rc" -ne 0 ]]; }; then
    printf 'Scheduled notification delivery failed; success heartbeat withheld.\n' >&2
    return 69
  fi
  return 0
}

# Send an update summary only after the caller has completed its post-update
# status refresh.  Update jobs use this instead of update.sh's EXIT-trap mail,
# so the summary is rendered from the fresh status model.
STATUS_MODEL_SEND_UPDATE_NOTIFICATION() {
  local status_file="${1:-${STATUS_MODEL_FILE:-${LOCAL_FILES:-/etc/ultimate-updater}/status.json}}"
  local config_file="${2:-${LOCAL_FILES:-/etc/ultimate-updater}/update.conf}"
  local run_started_at="${3:-}"
  local email_user email_sender email_only_error email_single_runs notification state body
  local email_allowed=true

  email_user=$(awk -F'"' '/^EMAIL_USER=/ {print $2}' "$config_file" 2>/dev/null)
  email_sender=$(awk -F'"' '/^EMAIL_SENDER=/ {print $2}' "$config_file" 2>/dev/null)
  email_only_error=$(awk -F'"' '/^EMAIL_ONLY_ERROR=/ {print $2}' "$config_file" 2>/dev/null)
  email_single_runs=$(awk -F'"' '/^EMAIL_SINGLE_RUNS=/ {print $2}' "$config_file" 2>/dev/null)
  email_user="${email_user:-root}"
  email_sender="${email_sender:-${USER:-root}}"
  email_sender=$(STATUS_MODEL_EXPAND_SENDER "$email_sender")
  email_only_error="${email_only_error:-false}"
  email_single_runs="${email_single_runs:-false}"

  local render_target="" render_kind=""
  if [[ "${UU_SINGLE_TARGET:-false}" == true ]]; then
    [[ "$email_single_runs" == true ]] || email_allowed=false
    render_target="${UU_SINGLE_TARGET_ID:-}"
    render_kind="${UU_SINGLE_TARGET_KIND:-target}"
  fi

  notification=$(STATUS_MODEL_RENDER_NOTIFICATION "$status_file" update "$render_target" "$render_kind" "$run_started_at") || return 1
  state=${notification%%$'\n'*}
  state=${state#STATE=}
  body=${notification#*$'\n'}

  if [[ "$email_allowed" == true && ( "$email_only_error" != true || "$state" == issues ) ]]; then
    printf '%s\n' "$body" |
      STATUS_MODEL_SEND_MULTIPART_MAIL "Ultimate Updater summary - $HOSTNAME" "$email_sender" "$email_user" || true
  fi
  STATUS_MODEL_SEND_APPRISE "$status_file" update "$state" "$body" "$run_started_at" || true
}

# Direct update.sh runs do not pass through job-runner's deferred mail path.
# Keep their Apprise delivery on the same renderer and run-scope rules without
# changing the existing email decision.
STATUS_MODEL_SEND_APPRISE_UPDATE_NOTIFICATION() {
  local status_file="${1:-${STATUS_MODEL_FILE:-${LOCAL_FILES:-/etc/ultimate-updater}/status.json}}"
  local run_started_at="${2:-}"
  local render_target="" render_kind="" notification state body

  if [[ "${UU_SINGLE_TARGET:-false}" == true ]]; then
    render_target="${UU_SINGLE_TARGET_ID:-}"
    render_kind="${UU_SINGLE_TARGET_KIND:-target}"
  fi
  notification=$(STATUS_MODEL_RENDER_NOTIFICATION "$status_file" update \
    "$render_target" "$render_kind" "$run_started_at") || return 1
  state=${notification%%$'\n'*}
  state=${state#STATE=}
  body=${notification#*$'\n'}
  STATUS_MODEL_SEND_APPRISE "$status_file" update "$state" "$body" "$run_started_at"
}

# Expand only the documented sender placeholder. Config is never evaluated as
# shell code; the resulting value remains a normal argument to mail(1).
STATUS_MODEL_EXPAND_SENDER() {
  local sender="${1:-}" runtime_user="${USER:-}"
  runtime_user="${runtime_user:-$(id -un 2>/dev/null || printf root)}"
  case "$sender" in
    \$USER) printf '%s' "$runtime_user" ;;
    *) printf '%s' "$sender" ;;
  esac
}

STATUS_MODEL_RENDER_NOTIFICATION() {
  local status_file="${1:-${STATUS_MODEL_FILE:-$LOCAL_FILES/status.json}}"
  local run_type="${2:-check}"
  local scope_target="${3:-}"
  local scope_kind="${4:-}"
  local run_started_at="${5:-}"
  case "$run_type" in
    check|update) ;;
    *) return 2 ;;
  esac
  python3 - "$status_file" "$run_type" "$scope_target" "$scope_kind" "$run_started_at" <<'PY'
import json
import sys
from datetime import datetime

status_file, run_type, scope_target, scope_kind, run_started_at = sys.argv[1:]
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError):
    raise SystemExit(1)

targets = payload.get("targets")
if not isinstance(targets, list):
    raise SystemExit(1)

def parse_timestamp(value):
    if not isinstance(value, str) or not value:
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return None
    # A run boundary without timezone information cannot safely distinguish
    # current results from historical records.
    return parsed if parsed.tzinfo is not None else None

run_scope_requested = bool(run_started_at)
started = parse_timestamp(run_started_at)

def current_update_result(target):
    if run_type != "update" or not run_scope_requested:
        return True
    if started is None:
        return False
    result = target.get("last_update")
    timestamp = result.get("timestamp") if isinstance(result, dict) else None
    if not timestamp:
        return False
    result_time = parse_timestamp(timestamp)
    if result_time is None:
        return False
    try:
        return result_time >= started
    except TypeError:
        return False

def target_matches_scope(target):
    if not scope_target:
        return True
    target_id = str(target.get("id") or "")
    wanted = str(scope_target)
    if scope_kind == "node":
        if target.get("type") != "host":
            return False
        candidates = {
            wanted,
            wanted.removeprefix("host:"),
            wanted.removeprefix("node-"),
        }
        values = {
            target_id,
            target_id.removeprefix("host:"),
            str(target.get("node") or ""),
            str(target.get("name") or ""),
        }
        # A local node action uses the sentinel "host".  The status model
        # contains one host record for that scoped check/update.
        return bool(candidates & values) or wanted == "host"
    candidates = {
        wanted,
        wanted.removeprefix("guest:"),
        wanted.removeprefix("host:"),
    }
    values = {
        target_id,
        target_id.removeprefix("guest:"),
        target_id.removeprefix("host:"),
    }
    return bool(candidates & values)

targets = [target for target in targets if isinstance(target, dict) and target_matches_scope(target)]
if scope_target and not targets:
    raise SystemExit(1)

updates = []
current = []
offline = []
unsupported = []
errors = []
not_checked = []
skipped = []
reboots = []
total = 0
has_known_count = False

def target_name(target):
    target_id = str(target.get("id") or "unknown")
    value = str(target.get("name") or "").strip()
    if target_id.startswith("host:"):
        return str(target.get("node") or target_id[5:])
    if target.get("type") == "host":
        return str(target.get("node") or target_id.removeprefix("host:"))
    if target_id.startswith("guest:"):
        target_id = target_id[6:]
    elif target_id.startswith("external:"):
        target_id = target_id[9:]
    return f"{target_id} · {value}" if value and value != target_id else target_id

def target_icon(target):
    target_type = target.get("type")
    if target_type == "host":
        return "🖥️"
    if target_type == "external":
        return "🌐"
    if target_type == "lxc":
        return "🐧"
    if target_type != "vm":
        return "🌐"

    # Do not infer Linux merely because a VM has no successful OS probe.  A
    # Windows updater or Windows Update Agent record is authoritative enough
    # to retain the Windows icon even when the latest OS text is unavailable.
    os_values = (
        target.get("os"),
        target.get("os_version"),
        target.get("os_display"),
        target.get("os_detail_display"),
    )
    os_text = " ".join(str(value) for value in os_values if value).lower()
    windows_update = target.get("windows_update")
    windows_source = (
        str(windows_update.get("source") or "").lower()
        if isinstance(windows_update, dict) else ""
    )
    updater = str(target.get("updater") or "").lower()
    if "windows" in os_text or updater == "windows-update" or "windows update agent" in windows_source:
        return "🪟"

    # Existing non-Windows VM icon rules remain unchanged when a Unix-like OS
    # or package updater is known.  An otherwise unclassified VM is neutral.
    known_linux_updaters = {"apt", "dnf", "pkg", "pacman", "apk", "yum", "ha"}
    known_os_markers = (
        "linux", "debian", "ubuntu", "freebsd", "pfsense", "fedora",
        "centos", "rhel", "rocky", "alma", "opensuse", "suse", "arch",
        "alpine", "gentoo", "home assistant", "haos",
    )
    known_os = any(marker in os_text for marker in known_os_markers)
    if known_os or updater in known_linux_updaters:
        return "🐧"
    return "❔"

def short_error(target):
    error = target.get("error")
    if isinstance(error, dict):
        message = error.get("message") or error.get("code")
        if message:
            return str(message).replace("\n", " ").strip()
    return "check failed"

def check_skip_message(target):
    """Return neutral wording for checks intentionally not executed."""
    status = str(target.get("check_status") or "not_checked")
    skip_reason = target.get("skip_reason")
    code = str(skip_reason.get("code") or "") if isinstance(skip_reason, dict) else ""
    if not code:
        # Legacy status files may have carried a neutral code in error.  Keep
        # their notification wording compatible without treating real errors
        # as skips.
        error = target.get("error")
        code = str(error.get("code") or "") if isinstance(error, dict) else ""
    if status not in ("not_checked", "skipped", "stopped"):
        return None
    if code in {"RUNNING_DISABLED", "CHECK_WITH_HOST_DISABLED", "CHECK_DISABLED"}:
        return "Check disabled"
    if code == "TEMPLATE_TARGET":
        return "Proxmox template; not an executable target"
    if code in {"STOPPED_READ_ONLY", "PAUSED_READ_ONLY", "UNSUPPORTED_GUEST_OS", "NO_SUPPORTED_TRANSPORT"}:
        return "Skipped by configuration"
    return None

def update_split(target):
    if target.get("security_split_supported") is False or \
       ("security_split_supported" not in target and target.get("updater") != "apt" and
        "normal_updates" not in target and "security_updates" not in target):
        values = target.get("updates")
        available = values.get("available") if isinstance(values, dict) else None
        return [f"Updates: {available if isinstance(available, int) else 'Unknown'}"]
    def value(name):
        candidate = target.get(name)
        if isinstance(candidate, int) and not isinstance(candidate, bool):
            return str(candidate)
        return "Unknown"
    return [
        f"Security Updates: {value('security_updates')}",
        f"Normal Updates: {value('normal_updates')}",
    ]

def update_result(target):
    result = target.get("last_update")
    return result if isinstance(result, dict) else {}

def update_result_has_evidence(target, result):
    pending_before = result.get("pending_before")
    if isinstance(pending_before, bool) or not isinstance(pending_before, int):
        # A result without the update's explicit baseline is not evidence of
        # a package mutation, even when a backend reports processed packages.
        return False
    updated_packages = result.get("updated_packages")
    if isinstance(updated_packages, bool) or not isinstance(updated_packages, int):
        updated_packages = None
    processed = result.get("processed")
    if isinstance(processed, bool) or not isinstance(processed, int):
        processed = None

    if pending_before < 0:
        return False
    if pending_before == 0:
        values = target.get("updates")
        available = values.get("available") if isinstance(values, dict) else None
        return target.get("check_status") in ("ok", "updates_available") and \
               isinstance(available, int) and not isinstance(available, bool) and available == 0
    if updated_packages is not None:
        return updated_packages > 0
    if processed is not None:
        return processed > 0
    # A positive pre-update count is sufficient evidence for the legacy
    # backends that do not report a post-update package count.
    return True

def update_status(target):
    if not current_update_result(target):
        return "unknown"
    result = update_result(target)
    status = str(result.get("status") or "").lower()
    if status in ("failed", "interrupted"):
        return "failed"
    if status in ("skipped", "no-op", "no_op"):
        return "skipped"
    if status == "unsupported":
        return "unsupported"
    if status == "completed_with_warnings":
        return "warning" if update_result_has_evidence(target, result) else "unknown"
    if status in ("success", "completed"):
        return "success" if update_result_has_evidence(target, result) else "unknown"
    return "unknown"

def update_line(target):
    result = update_result(target)
    if target.get("check_status") == "offline" or target.get("reachable") is False:
        return "⚠️", "Not reachable"
    status = update_status(target)
    if status == "warning":
        return "⚠️", "Update completed with warnings"
    if status == "failed":
        return "❌", "Update failed"
    if status == "unsupported":
        return "💤", "Update unsupported"
    if status == "success" and not update_result_has_evidence(target, result):
        return "⚠️", "Result unavailable"
    skipped = check_skip_message(target)
    if skipped is not None:
        return "💤", skipped
    if status == "skipped":
        skip_reason = result.get("skip_reason")
        skip_code = str(skip_reason.get("code") or "") if isinstance(skip_reason, dict) else ""
        if result.get("pending_before") == 0 and skip_code in ("", "NO_UPDATES_AVAILABLE") and \
                update_result_has_evidence(target, result):
            return "✅", "Up to date"
        return "💤", "Update skipped"
    if status != "success":
        return "⚠️", "Result unavailable"
    if target.get("reboot_required") is True:
        return "⚠️", "Updated – reboot required"
    pending_before = result.get("pending_before")
    if isinstance(pending_before, int) and not isinstance(pending_before, bool):
        if pending_before == 0:
            return "✅", "Up to date"
        updated = result.get("updated_packages")
        if isinstance(updated, int) and not isinstance(updated, bool) and updated >= 0:
            return "✅", f"{updated} packages updated"
        return "✅", "Successfully updated"
    updated = result.get("updated_packages")
    if isinstance(updated, int) and not isinstance(updated, bool) and updated >= 0:
        return "✅", f"{updated} packages updated"
    return "✅", "Successfully updated"

if run_type == "update":
    hosts = []
    guest_success = []
    guest_failed = []
    guest_offline = []
    guest_reboot = []
    guest_skipped = []
    guest_warning = []
    guest_unavailable = []
    for target in targets:
        if not isinstance(target, dict):
            continue
        is_host = target.get("type") == "host" or str(target.get("id") or "").startswith("host:")
        status = target.get("check_status") or "not_checked"
        reachable = target.get("reachable")
        if is_host:
            hosts.append(target)
            continue
        skip_message = check_skip_message(target)
        if skip_message is not None:
            guest_skipped.append(target)
            continue
        if status == "offline" or reachable is False:
            guest_offline.append(target)
            continue
        result_status = update_status(target)
        if result_status == "warning":
            guest_warning.append(target)
        elif result_status == "unknown":
            guest_unavailable.append(target)
        elif result_status == "skipped":
            icon, message = update_line(target)
            (guest_success if icon == "✅" and message == "Up to date" else guest_skipped).append(target)
        elif result_status == "unsupported":
            guest_skipped.append(target)
        elif result_status == "failed":
            guest_failed.append(target)
        elif result_status == "success":
            values = target.get("updates")
            available = values.get("available") if isinstance(values, dict) else None
            if target.get("reboot_required") is True:
                guest_reboot.append(target)
            elif isinstance(available, int) and not isinstance(available, bool) and available == 0:
                guest_success.append(target)
            else:
                guest_success.append(target)

    lines = ["Ultimate Updater update summary", "", "Nodes:"]
    for target in hosts:
        icon, message = update_line(target)
        lines.extend([f"{icon} {target_name(target)}", f"   {message}"])
    if guest_success:
        lines.extend(["", "Guests:"])
        for target in guest_success:
            icon, message = update_line(target)
            lines.extend([f"{icon} {target_icon(target)} {target_name(target)}", f"   {message}"])
    if guest_reboot:
        lines.extend(["", "Guests requiring reboot:"])
        for target in guest_reboot:
            lines.extend([f"⚠️ {target_icon(target)} {target_name(target)}", "   Updated – reboot required"])
    if guest_failed:
        lines.extend(["", "Failed guests:"])
        for target in guest_failed:
            _, message = update_line(target)
            lines.extend([f"❌ {target_icon(target)} {target_name(target)}", f"   {message}"])
        lifecycle_error = update_result(target).get("lifecycle_error")
        if isinstance(lifecycle_error, dict) and lifecycle_error.get("code") in {
                "LIFECYCLE_UNSAFE_STATE", "LIFECYCLE_STATE_UNVERIFIED",
                "LIFECYCLE_TRANSPORT_UNAVAILABLE", "LIFECYCLE_TASK_GUARD_BLOCKED"}:
            detail = str(lifecycle_error.get("message") or "").replace("\n", " ").replace("\r", " ").strip()
            if detail:
                lines.append(f"   {detail}")
    if guest_offline:
        lines.extend(["", "Unreachable guests:"])
        for target in guest_offline:
            lines.extend([f"⚠️ {target_icon(target)} {target_name(target)}", "   Not reachable"])
    if guest_skipped:
        lines.extend(["", "Skipped checks:"])
        for target in guest_skipped:
            _, skipped_message = update_line(target)
            lines.extend([f"💤 {target_icon(target)} {target_name(target)}", f"   {skipped_message}"])
    if guest_warning:
        lines.extend(["", "Update warnings:"])
        for target in guest_warning:
            _, warning_message = update_line(target)
            lines.extend([f"⚠️ {target_icon(target)} {target_name(target)}", f"   {warning_message}"])
    if guest_unavailable:
        lines.extend(["", "Results unavailable:"])
        for target in guest_unavailable:
            _, unavailable_message = update_line(target)
            lines.extend([f"⚠️ {target_icon(target)} {target_name(target)}", f"   {unavailable_message}"])
    print("STATE=issues" if any(update_status(target) == "failed" for target in hosts + guest_failed) or
          guest_offline or guest_warning or guest_unavailable else "STATE=updates")
    print("\n".join(lines))
    raise SystemExit(0)

for target in targets:
    if not isinstance(target, dict):
        continue
    status = target.get("check_status") or "not_checked"
    reachable = target.get("reachable")
    values = target.get("updates")
    available = values.get("available") if isinstance(values, dict) else None
    count_known = isinstance(available, int) and not isinstance(available, bool)
    countable = status in ("ok", "updates_available")

    if countable and count_known:
        available = max(0, available)
        total += available
        has_known_count = True
        if available > 0:
            updates.append((target, available))
        elif status == "ok":
            current.append(target)
    if target.get("reboot_required") is True:
        reboots.append(target)

    skip_message = check_skip_message(target)
    if skip_message is not None:
        skipped.append(target)
    elif status == "offline" or reachable is False:
        offline.append(target)
    elif status == "unsupported":
        unsupported.append(target)
    elif status == "error":
        errors.append((target, short_error(target)))
    elif status in ("not_checked", "skipped", "stopped"):
        not_checked.append(target)

has_issues = bool(offline or unsupported or errors or not_checked)
if updates or reboots:
    state = "updates"
elif has_issues:
    state = "issues"
elif current and has_known_count:
    state = "current"
else:
    state = "empty"

lines = ["Ultimate Updater status", "=======================", ""]
if updates:
    lines.append("Available updates:")
    separator = "----------------------------"
    nodes_with_updates = {str(target.get("node") or "Unassigned") for target, _ in updates}
    rendered_ids = {str(target.get("id") or "") for target, _ in updates}
    for target in targets:
        is_host = target.get("type") == "host" or str(target.get("id") or "").startswith("host:")
        node = str(target.get("node") or "Unassigned")
        if is_host and node in nodes_with_updates and str(target.get("id") or "") not in rendered_ids and \
            target.get("reachable") is True and target.get("check_status") in ("ok", "updates_available"):
            updates.append((target, 0))
            rendered_ids.add(str(target.get("id") or ""))
    node_order = []
    grouped = {}
    for target, count in updates:
        node = str(target.get("node") or "Unassigned")
        if node not in grouped:
            grouped[node] = []
            node_order.append(node)
        grouped[node].append((target, count))
    for node_index, node in enumerate(node_order):
        node_targets = grouped[node]
        node_target = next((target for target, _ in node_targets if target.get("type") == "host"), None)
        # Keep the existing section spacing before the first node and add one
        # blank line only when moving to the next node group. Targets within
        # one node remain a compact block separated by their existing rules.
        lines.append("")
        if node_target is not None:
            lines.append(f"🖥️ {node}")
            lines.extend(update_split(node_target))
            lines.append(separator)
        else:
            lines.extend([f"🖥️ {node}", f"⬆️ {sum(count for _, count in node_targets)} Updates", separator])
        guest_targets = [(target, count) for target, count in node_targets if target.get("type") != "host"]
        for target, _ in guest_targets:
            # The node heading already represents a host target. Do not
            # render the same host a second time as a guest-like row.
            lines.append(f"{target_icon(target)} {target_name(target)}")
            lines.extend(update_split(target))
            if target.get("reboot_required") is True:
                lines.append("🔄 Reboot required")
            lines.append(separator)
else:
    lines.append("Available updates: none")
if has_known_count:
    lines.extend(["", f"Total available updates: {total}"])
if current:
    lines.extend(["", "Current:"])
    for target in current:
        lines.extend([f"✅ {target_icon(target)} {target_name(target)}", "   No updates available"])
if reboots:
    lines.extend(["", "Reboot required:"])
    lines.extend(f"🔄 {target_name(target)}" for target in reboots)
if offline:
    lines.extend(["", "Not reachable:"])
    lines.extend(f"⚠️ {target_icon(target)} {target_name(target)}" for target in offline)
if errors:
    lines.extend(["", "Errors:"])
    lines.extend(f"⚠️ {target_icon(target)} {target_name(target)}: {message}" for target, message in errors)
if unsupported:
    lines.extend(["", "Unsupported:"])
    lines.extend(f"⚠️ {target_name(target)}" for target in unsupported)
if not_checked:
    lines.extend(["", "Not checked:"])
    lines.extend(f"⚠️ {target_name(target)}" for target in not_checked)
if skipped:
    lines.extend(["", "Skipped:"])
    for target in skipped:
        lines.extend([f"💤 {target_name(target)}", f"   {check_skip_message(target)}"])

print(f"STATE={state}")
print("\n".join(lines))
PY
}
