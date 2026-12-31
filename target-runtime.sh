#!/bin/bash

# Small shared runtime helpers for the Target -> Transport -> Updater split.
# Proxmox task wrappers preserve streaming output while verifying asynchronous
# worker-task completion through the read-only task-status API.

declare -gA PROXMOX_TASK_UNVERIFIED_TARGETS=()
declare -ga PROXMOX_TASK_TEMP_FILES=()
PROXMOX_TASK_LAST_STATE=""
PROXMOX_TASK_LAST_EXITSTATUS=""
PROXMOX_TASK_LAST_UPID=""
PROXMOX_TASK_LAST_DIAGNOSTIC=""
PROXMOX_TASK_LAST_ORIGINAL_STATE="unknown"
PROXMOX_TASK_LAST_VERB="unknown"
PROXMOX_TASK_GUARD_DIR="${UU_PROXMOX_TASK_GUARD_DIR:-${UU_JOB_STATE_DIR:-${UU_REMOTE_JOB_STATE_DIR:-/var/lib/ultimate-updater/jobs}}/proxmox-task-guards}"
PROXMOX_TASK_GUARD_FILE=""
PROXMOX_TASK_GUARD_OPERATION_ID=""
PROXMOX_TASK_GUARD_OWNER_NODE=""
PROXMOX_TASK_GUARD_ORIGINAL_STATE="unknown"
PROXMOX_TASK_GUARD_ORIGINAL_BOOT_MARKER=""
PROXMOX_TASK_GUARD_TARGET_KIND=""
PROXMOX_TASK_LIST_FILE=""
# Quote an arbitrary command string for one POSIX shell word. Keep the printf
# format fixed: probe contents may contain percent sequences and newlines.
UU_SHELL_QUOTE_POSIX() {
  local value="$1" sq="'\\''"
  printf "'%s'" "${value//\'/$sq}"
}

# Read a commit only from build metadata that the current execution context
# can actually access. Missing or malformed historical metadata is unknown;
# never substitute the controller's commit for a worker's report.
UU_BUILD_METADATA_COMMIT() {
  local metadata_file="${1:-}" commit=""
  if [[ -n "$metadata_file" && -r "$metadata_file" ]]; then
    commit=$(awk -F'"' '/^commit="[0-9a-f]+"$/ { print $2; exit }' "$metadata_file" 2>/dev/null) || commit=""
  fi
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || commit=unknown
  printf '%s\n' "$commit"
}

# Emit a bounded diagnostic from inside the executing worker. The worker reads
# its own staged build and the remote host's installed build; only the
# separately labelled controller value is supplied by the dispatcher.
UU_WORKER_PROVENANCE_DIAGNOSTIC() {
  local target="$1" kind="$2" owner_node="$3"
  local controller_commit="${UU_CONTROLLER_COMMIT:-unknown}"
  local installed_file="${UU_INSTALLED_BUILD_METADATA:-/etc/ultimate-updater/build-metadata}"
  local worker_file="${UU_WORKER_BUILD_METADATA:-${LOCAL_FILES:-${UU_LOCAL_FILES:-/etc/ultimate-updater}}/build-metadata}"
  local installed_commit worker_commit line
  [[ "$target" =~ ^([0-9]{1,9}|host:[A-Za-z0-9][A-Za-z0-9_.-]{0,62})$ &&
    "$kind" =~ ^(host|lxc|vm)$ &&
    "$owner_node" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]] || return 2
  [[ "$controller_commit" =~ ^[0-9a-f]{40}$ ]] || controller_commit=unknown
  installed_commit=$(UU_BUILD_METADATA_COMMIT "$installed_file") || installed_commit=unknown
  worker_commit=$(UU_BUILD_METADATA_COMMIT "$worker_file") || worker_commit=unknown
  line="REMOTE_WORKER_PROVENANCE target=$target kind=$kind owner_node=$owner_node controller_commit=$controller_commit remote_installed_commit=$installed_commit worker_commit=$worker_commit"
  if declare -F STATUS_MODEL_DIAGNOSTIC >/dev/null 2>&1; then
    STATUS_MODEL_DIAGNOSTIC "$line"
  elif [[ -n "${STATUS_MODEL_DIAGNOSTICS_FILE:-}" ]]; then
    printf '%s\n' "$line" >> "$STATUS_MODEL_DIAGNOSTICS_FILE"
  else
    printf '%s\n' "$line" >&2
  fi
}

# Keep the caller-provided task context separate from the value this module
# updates after each task. Otherwise a later target can inherit an earlier
# task's operation ID from the same shell.
PROXMOX_TASK_INITIAL_OPERATION_ID="${UU_PROXMOX_TASK_OPERATION_ID:-}"
PROXMOX_TASK_LAST_ASSIGNED_OPERATION_ID=""

# Shared by the check and update paths so Windows guests use the same
# Proxmox OS-type detection regardless of which entrypoint probes them.
VM_IS_WINDOWS() {
  local vmid="$1" ostype
  ostype=$(qm config "$vmid" 2>/dev/null | awk -F': ' '$1 == "ostype" {print tolower($2); exit}')
  [[ "$ostype" =~ ^win ]]
}

# Parse only the active Proxmox guest configuration. Snapshot sections begin
# with a bracketed section header; properties in those historical sections do
# not describe the current guest. A missing template property is the normal
# Proxmox default, while duplicate or malformed active values are ambiguous.
PROXMOX_GUEST_TEMPLATE_PARSE_CONFIG() {
  local kind="$1" target="$2" config="$3" line value
  local in_snapshot=false saw_active_setting=false template_count=0 template_value=""
  PROXMOX_GUEST_TEMPLATE_STATE=unknown
  PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=""
  [[ "$target" =~ ^[0-9]{1,9}$ && ( "$kind" == lxc || "$kind" == vm ) ]] || {
    PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=invalid_guest_identity
    return 46
  }
  [[ -n "$config" ]] || {
    PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=empty_guest_config
    return 46
  }
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
    if [[ "$line" =~ ^\[[^][]+\][[:space:]]*$ ]]; then
      in_snapshot=true
      continue
    elif [[ "$line" =~ ^\[ ]]; then
      PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=malformed_config_section
      return 46
    fi
    [[ "$in_snapshot" == true ]] && continue
    if [[ "$line" =~ ^[[:space:]]*[A-Za-z][A-Za-z0-9_-]*[[:space:]]*: ]]; then
      saw_active_setting=true
    fi
    # Proxmox configuration keys start in column zero. Indented text can be a
    # continuation of a description and must never be treated as a property.
    if [[ "$line" =~ ^template:[[:space:]]*(.*)$ ]]; then
      template_count=$((template_count + 1))
      value="${BASH_REMATCH[1]}"
      value="${value#"${value%%[![:space:]]*}"}"
      value="${value%"${value##*[![:space:]]}"}"
      template_value="$value"
    fi
  done <<< "$config"
  [[ "$saw_active_setting" == true ]] || {
    PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=active_config_missing
    return 46
  }
  (( template_count <= 1 )) || {
    PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=ambiguous_template_property
    return 46
  }
  if (( template_count == 0 )); then
    PROXMOX_GUEST_TEMPLATE_STATE=normal
    return 0
  fi
  case "$template_value" in
    0) PROXMOX_GUEST_TEMPLATE_STATE=normal; return 0 ;;
    1) PROXMOX_GUEST_TEMPLATE_STATE=template; return 10 ;;
    *) PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=invalid_template_property; return 46 ;;
  esac
}

# Return 0 for a normal guest, 10 for a confirmed template and 46 when the
# native configuration cannot be read or safely interpreted. Do not pipe the
# config command: its own exit status is part of the safety decision.
PROXMOX_GUEST_TEMPLATE_CLASSIFY() {
  local kind="$1" target="$2" command_name config
  # shellcheck disable=SC2034 # This is the function's documented caller-visible classification result.
  PROXMOX_GUEST_TEMPLATE_STATE=unknown
  PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=""
  [[ "$target" =~ ^[0-9]{1,9}$ && ( "$kind" == lxc || "$kind" == vm ) ]] || {
    PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=invalid_guest_identity
    return 46
  }
  command_name=pct
  [[ "$kind" != vm ]] || command_name=qm
  if ! config=$(timeout 10 "$command_name" config "$target" 2>/dev/null); then
    PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=config_read_failed
    return 46
  fi
  PROXMOX_GUEST_TEMPLATE_PARSE_CONFIG "$kind" "$target" "$config"
}

PROXMOX_GUEST_TEMPLATE_REQUIRE_NORMAL() {
  PROXMOX_GUEST_TEMPLATE_CLASSIFY "$1" "$2"
  [[ "$?" -eq 0 ]]
}

# A narrow backstop for Proxmox operations invoked through the shared task
# wrappers. The normal outer selection path records templates as intentional
# skips; this catches a config change immediately before the operation.
PROXMOX_GUEST_TEMPLATE_GUARD_COMMAND() {
  local kind="" target="" verb="${2:-}" rc
  [[ "${1:-}" == pct || "${1:-}" == qm ]] || return 0
  case "$verb" in
    start|resume|shutdown|stop|reboot|snapshot|delsnapshot|push|fstrim)
      target="${3:-}"
      [[ "$target" =~ ^[0-9]{1,9}$ ]] || return 0
      [[ "$1" != qm ]] || kind=vm
      [[ "$1" != pct ]] || kind=lxc
      ;;
    *) return 0 ;;
  esac
  PROXMOX_GUEST_TEMPLATE_CLASSIFY "$kind" "$target"
  rc=$?
  if [[ "$rc" -eq 0 ]]; then return 0; fi
  if [[ "$rc" -eq 10 ]]; then
    PROXMOX_TASK_LAST_DIAGNOSTIC="template_target:$kind:$target"
    printf 'Proxmox operation refused: %s %s is a template.\n' "${kind^^}" "$target" >&2
  else
    PROXMOX_TASK_LAST_DIAGNOSTIC="guest_config_unverified:$kind:$target:${PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC:-unknown}"
    printf 'Proxmox operation refused: could not verify the current configuration of %s %s (%s).\n' \
      "${kind^^}" "$target" "${PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC:-unknown}" >&2
  fi
  return 46
}

PROXMOX_TASK_REMOTE_CHECK_PHASE() {
  [[ "${UU_REMOTE_TARGET_CHECK_DIAGNOSTICS:-false}" == true ]] || return 0
  declare -F STATUS_MODEL_DIAGNOSTIC >/dev/null 2>&1 || return 0
  local target="${2:-unknown}" phase="${1:-unknown}" detail="${3:-}"
  [[ "$target" =~ ^[0-9]{1,9}$ ]] || target=unknown
  [[ "$phase" =~ ^[a-z0-9_]+$ ]] || phase=invalid
  [[ -z "$detail" || ( ${#detail} -le 192 && "$detail" =~ ^[A-Za-z0-9_.=:-]+([[:space:]]+[A-Za-z0-9_.=:-]+)*$ ) ]] || detail=invalid
  STATUS_MODEL_DIAGNOSTIC "REMOTE_TARGET_CHECK_PHASE target=$target phase=task_$phase${detail:+ }$detail"
}

PROXMOX_TASK_GUARD_PREPARE() {
  local kind="$1" target="$2" verb="$3" owner operation original_state="unknown" original_boot_marker="" status=""
  local mutation_key mutation_operation="" lxc_operation="" vm_operation="" caller_task_operation=""
  owner="${PROXMOX_TASK_OWNER_NODE:-${UU_PROXMOX_TASK_OWNER_NODE:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}}}"
  [[ -n "$owner" ]] || owner=$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)
  [[ "$owner" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ && "$target" =~ ^[0-9]{1,9}$ ]] || return 1
  # A package mutation reservation is the authoritative operation for a PVE
  # task on that exact target. Look it up before using environment fallbacks,
  # since UU_PROXMOX_TASK_OPERATION_ID is updated after every task in-process.
  if declare -p PACKAGE_MUTATION_OPERATIONS >/dev/null 2>&1; then
    case "$kind" in
      lxc|vm)
        mutation_key="$target|$kind|$owner"
        mutation_operation="${PACKAGE_MUTATION_OPERATIONS["$mutation_key"]-}"
        ;;
      guest)
        mutation_key="$target|lxc|$owner"
        lxc_operation="${PACKAGE_MUTATION_OPERATIONS["$mutation_key"]-}"
        mutation_key="$target|vm|$owner"
        vm_operation="${PACKAGE_MUTATION_OPERATIONS["$mutation_key"]-}"
        if [[ -n "$lxc_operation" && -n "$vm_operation" && "$lxc_operation" != "$vm_operation" ]]; then
          return 1
        fi
        mutation_operation="${lxc_operation:-$vm_operation}"
        ;;
    esac
  fi
  if [[ -n "${UU_PROXMOX_TASK_OPERATION_ID:-}" &&
    "${UU_PROXMOX_TASK_OPERATION_ID:-}" != "$PROXMOX_TASK_LAST_ASSIGNED_OPERATION_ID" ]]; then
    caller_task_operation="$UU_PROXMOX_TASK_OPERATION_ID"
  fi
  operation="${mutation_operation:-${UU_PACKAGE_MUTATION_OPERATION_ID:-${UU_JOB_OPERATION_ID:-${caller_task_operation:-${PROXMOX_TASK_INITIAL_OPERATION_ID:-}}}}}"
  [[ "$operation" =~ ^uu-op-[A-Za-z0-9T_.:-]{8,160}$ ]] ||
    operation="uu-op-$(date -u '+%Y%m%dT%H%M%S%N')-${BASHPID:-$$}-${RANDOM:-0}"
  UU_PROXMOX_TASK_OPERATION_ID="$operation"
  PROXMOX_TASK_LAST_ASSIGNED_OPERATION_ID="$operation"
  export UU_PROXMOX_TASK_OPERATION_ID
  if [[ "${GUEST_LIFECYCLE_KIND:-}" == "$kind" && "${GUEST_LIFECYCLE_TARGET:-}" == "$target" &&
    -n "${GUEST_LIFECYCLE_ORIGINAL_STATE:-}" ]]; then
    original_state="$GUEST_LIFECYCLE_ORIGINAL_STATE"
    original_boot_marker="${UU_PROXMOX_TASK_ORIGINAL_BOOT_MARKER:-${GUEST_LIFECYCLE_BOOT_MARKER:-}}"
  else
    case "$kind" in
      lxc) status=$(timeout 5 pct status "$target" 2>/dev/null) || status= ;;
      vm) status=$(timeout 5 qm status "$target" 2>/dev/null) || status= ;;
      guest)
        status=$(timeout 5 pct status "$target" 2>/dev/null) && kind=lxc || status=
        if [[ -z "$status" ]]; then status=$(timeout 5 qm status "$target" 2>/dev/null) && kind=vm || status=; fi
        ;;
    esac
    case "$status" in 'status: running') original_state=running ;; 'status: stopped') original_state=stopped ;; esac
  fi
  [[ "$original_state" == running || "$original_state" == stopped || "$original_state" == unknown ]] || original_state=unknown
  PROXMOX_TASK_GUARD_DIR="${UU_PROXMOX_TASK_GUARD_DIR:-${UU_JOB_STATE_DIR:-${UU_REMOTE_JOB_STATE_DIR:-/var/lib/ultimate-updater/jobs}}/proxmox-task-guards}"
  PROXMOX_TASK_GUARD_FILE="$PROXMOX_TASK_GUARD_DIR/target-$target.json"
  PROXMOX_TASK_GUARD_OPERATION_ID="$operation"
  PROXMOX_TASK_GUARD_OWNER_NODE="$owner"
  PROXMOX_TASK_GUARD_ORIGINAL_STATE="$original_state"
  PROXMOX_TASK_GUARD_ORIGINAL_BOOT_MARKER="$original_boot_marker"
  PROXMOX_TASK_GUARD_TARGET_KIND="$kind"
  export UU_PROXMOX_TASK_GUARD_FILE="$PROXMOX_TASK_GUARD_FILE"
  export UU_PROXMOX_TASK_GUARD_OPERATION_ID="$operation"
  export UU_PROXMOX_TASK_GUARD_OWNER_NODE="$owner"
  export UU_PROXMOX_TASK_GUARD_ORIGINAL_STATE="$original_state"
  PROXMOX_TASK_GUARD_WRITE "$kind" "$target" "$verb" submitting "" ""
}

PROXMOX_TASK_GUARD_WRITE() {
  local kind="$1" target="$2" verb="$3" state="$4" upid="${5:-}" exitstatus="${6:-}"
  python3 - "$PROXMOX_TASK_GUARD_DIR" "$PROXMOX_TASK_GUARD_FILE" \
    "$kind" "$target" "$verb" "$state" "$upid" "$exitstatus" \
    "$PROXMOX_TASK_GUARD_OWNER_NODE" "$PROXMOX_TASK_GUARD_OPERATION_ID" \
    "$PROXMOX_TASK_GUARD_ORIGINAL_STATE" "$PROXMOX_TASK_GUARD_ORIGINAL_BOOT_MARKER" <<'PY'
import fcntl
import json
import os
import re
import sys
import tempfile
import time
import hashlib
from datetime import datetime, timezone

directory, path, kind, target, verb, state, upid, exitstatus, node, operation, original, original_boot_marker = sys.argv[1:]
if (not re.fullmatch(r"(?:lxc|vm|guest)", kind) or
    not re.fullmatch(r"[0-9]{1,9}", target) or
    not re.fullmatch(r"[A-Za-z0-9_.-]{1,32}", verb) or
    not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,62}", node) or
    not re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", operation) or
    state not in {"submitting", "task-running", "task-completed", "task-failed", "submission-unknown"} or
    original not in {"running", "stopped", "unknown"} or
    (original_boot_marker and not re.fullmatch(r"[A-Za-z0-9._:-]{1,256}", original_boot_marker))):
    raise SystemExit(2)
os.makedirs(directory, mode=0o700, exist_ok=True)
directory_stat = os.lstat(directory)
if not os.path.isdir(directory) or os.path.islink(directory) or directory_stat.st_uid != os.geteuid():
    raise SystemExit(8)
os.chmod(directory, 0o700)
lock_path = path + ".lock"
lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0), 0o600)
with os.fdopen(lock_fd, "a", encoding="utf-8") as lock:
    os.fchmod(lock.fileno(), 0o600)
    fcntl.flock(lock, fcntl.LOCK_EX)
    current = None
    try:
        guard_fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(guard_fd, encoding="utf-8") as source:
            current = json.load(source)
        if not isinstance(current, dict):
            raise ValueError("task guard is not an object")
    except FileNotFoundError:
        pass
    except (OSError, ValueError):
        raise SystemExit(3)
    if current:
        identity = (current.get("target_id"), current.get("owner_node"))
        if identity != (target, node):
            raise SystemExit(4)
        if current.get("operation_id") != operation:
            verified_for_new_start = (
                current.get("verification_state") == "guest-stopped" and
                state == "submitting" and verb == "start"
            )
            if current.get("verification_state") != "guest-ready" and not verified_for_new_start:
                raise SystemExit(5)
        elif current.get("state") in {"submitting", "submission-unknown", "task-running"}:
            # The only legal transition from a just-persisted submission is
            # recording its UPID/unknown outcome. A second submission for the
            # same target and operation is rejected.
            allowed = (
                current.get("state") == "submitting" and state in {"task-running", "submission-unknown"}
            ) or (
                current.get("state") == "task-running" and state in {
                    "task-running", "task-completed", "task-failed", "submission-unknown"
                }
            ) or (
                current.get("state") == "submission-unknown" and bool(upid) and
                state in {"task-running", "task-completed", "task-failed"}
            )
            if (not allowed or (current.get("upid") and upid and current.get("upid") != upid)):
                raise SystemExit(6)
        elif current.get("state") in {"task-completed", "task-failed"}:
            lifecycle_verbs = {"start", "shutdown", "stop", "reboot", "suspend", "resume", "vzdump"}
            if current.get("verb") in lifecycle_verbs and current.get("verification_state") != "guest-ready":
                verified_for_new_start = (
                    current.get("verification_state") == "guest-stopped" and
                    state == "submitting" and verb == "start"
                )
                if not verified_for_new_start:
                    raise SystemExit(7)
    if current and state == "submitting" and current.get("state") in {"task-completed", "task-failed"}:
        history_dir = os.path.join(directory, "history")
        os.makedirs(history_dir, mode=0o700, exist_ok=True)
        history_stat = os.lstat(history_dir)
        if os.path.islink(history_dir) or not os.path.isdir(history_dir) or history_stat.st_uid != os.geteuid():
            raise SystemExit(9)
        os.chmod(history_dir, 0o700)
        digest = hashlib.sha256(str(current.get("upid") or current.get("started_at", "")).encode()).hexdigest()[:16]
        history_path = os.path.join(history_dir, f"target-{target}-{current.get('started_epoch', 0)}-{digest}.json")
        if not os.path.exists(history_path):
            history_fd, history_tmp = tempfile.mkstemp(prefix=".task-history-", dir=history_dir)
            try:
                os.fchmod(history_fd, 0o600)
                with os.fdopen(history_fd, "w", encoding="utf-8") as history_file:
                    json.dump(current, history_file, separators=(",", ":"), sort_keys=True)
                    history_file.write("\n")
                    history_file.flush()
                    os.fsync(history_file.fileno())
                os.replace(history_tmp, history_path)
            finally:
                try: os.unlink(history_tmp)
                except FileNotFoundError: pass
    stamp = datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")
    if current and current.get("operation_id") == operation:
        if original == "unknown":
            original = str(current.get("original_guest_state") or "unknown")
        if not original_boot_marker:
            original_boot_marker = str(current.get("original_boot_marker") or "")
    record = {
        "schema_version": 1,
        "target_id": target,
        "target_identity": f"{kind}:{target}@{node}",
        "target_type": kind,
        "owner_node": node,
        "operation_id": operation,
        "upid": upid or None,
        "task_type": verb,
        "verb": verb,
        "original_guest_state": original,
        "original_boot_marker": original_boot_marker[:256] or None,
        "started_at": (current.get("started_at") if current and current.get("operation_id") == operation
                       and current.get("state") in {"submitting", "submission-unknown", "task-running"} else stamp),
        "started_epoch": (current.get("started_epoch") if current and current.get("operation_id") == operation
                          and current.get("state") in {"submitting", "submission-unknown", "task-running"} else int(time.time())),
        "updated_at": stamp,
        "verification_state": "pending",
        "state": state,
        "exitstatus": exitstatus or None,
    }
    fd, temporary = tempfile.mkstemp(prefix=".task-guard-", dir=directory)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            json.dump(record, output, separators=(",", ":"), sort_keys=True)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
        dirfd = os.open(directory, os.O_DIRECTORY)
        try:
            os.fsync(dirfd)
        finally:
            os.close(dirfd)
    finally:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass
PY
}

PROXMOX_TASK_GUARD_RECONCILE() {
  local kind="$1" target="$2" operation=""
  local owner="${4:-${UU_PROXMOX_TASK_OWNER_NODE:-${CLUSTER_TARGET_NODE:-${STATUS_MODEL_NODE:-}}}}" marker="${5:-}"
  local path="${UU_PROXMOX_TASK_GUARD_DIR:-${UU_JOB_STATE_DIR:-${UU_REMOTE_JOB_STATE_DIR:-/var/lib/ultimate-updater/jobs}}/proxmox-task-guards}/target-$target.json"
  local record state upid verb start_epoch exitstatus persisted_exitstatus guard_kind guard_target guard_owner guard_operation
  local guard_verification="" guard_boot_marker=""
  local node operation_mismatch=false requested_operation=""
  local status_file="${UU_STATUS_MODEL_FILE:-${STATUS_MODEL_FILE:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/status.json}}"
  local status_context_file="" status_validation_file="$status_file" validation_error=""
  PROXMOX_TASK_LAST_DIAGNOSTIC=""
  PROXMOX_TASK_LAST_ORIGINAL_STATE="unknown"
  PROXMOX_TASK_LAST_VERB="unknown"
  if (( $# >= 3 )); then
    # An explicitly empty operation means this reconciliation is not part of
    # a current package mutation. Do not substitute a stale task ID.
    operation="${3-}"
  else
    operation="${UU_PACKAGE_MUTATION_OPERATION_ID:-${UU_PROXMOX_TASK_OPERATION_ID:-}}"
  fi
  requested_operation="$operation"
  if [[ ! -e "$path" && ! -L "$path" ]]; then
    PROXMOX_TASK_LAST_DIAGNOSTIC=no_persisted_task_guard
    return 0
  fi
  PROXMOX_TASK_REMOTE_CHECK_PHASE guard_load "$target"
record=$(python3 - "$path" <<'PY'
import json, os, sys
try:
    fd = os.open(sys.argv[1], os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    with os.fdopen(fd, encoding="utf-8") as source:
        record = json.load(source)
    fields = ("target_type", "target_id", "owner_node", "operation_id", "state", "upid", "verb", "started_epoch", "exitstatus", "original_guest_state")
    if not isinstance(record, dict) or any(key not in record for key in fields):
        raise ValueError("incomplete guard")
    values = [record[key] for key in fields]
    values.extend((record.get("verification_state", ""), record.get("guest_boot_marker", "")))
    for value in values:
        if value is None: value = ""
        if not isinstance(value, (str, int)) or any(char in str(value) for char in ("\t", "\n", "\x1f")):
            raise ValueError("invalid field")
    print("\x1f".join("" if value is None else str(value) for value in values))
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
PY
) || {
    PROXMOX_TASK_LAST_DIAGNOSTIC=invalid_persisted_task_guard
    return 1
  }
  IFS=$'\x1f' read -r guard_kind guard_target guard_owner guard_operation state upid verb start_epoch exitstatus guard_original_state \
    guard_verification guard_boot_marker <<< "$record"
  persisted_exitstatus="$exitstatus"
  [[ "$guard_kind" == "$kind" && "$guard_target" == "$target" &&
    "$guard_owner" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ &&
    "$guard_operation" =~ ^uu-op-[A-Za-z0-9T_.:-]{8,160}$ &&
    "$state" =~ ^(submitting|submission-unknown|task-running|task-completed|task-failed)$ ]] || {
    PROXMOX_TASK_LAST_DIAGNOSTIC=task_guard_identity_or_state_invalid
    return 1
  }
  [[ "$guard_original_state" == running || "$guard_original_state" == stopped ||
    "$guard_original_state" == unknown ]] || {
    PROXMOX_TASK_LAST_DIAGNOSTIC=task_guard_original_state_invalid
    return 1
  }
  [[ "$verb" =~ ^[A-Za-z0-9_.-]{1,32}$ ]] || {
    PROXMOX_TASK_LAST_DIAGNOSTIC=task_guard_verb_invalid
    return 1
  }
  [[ -z "$owner" || "$owner" == "$guard_owner" ]] || {
    PROXMOX_TASK_LAST_DIAGNOSTIC=task_guard_owner_mismatch
    return 1
  }
  [[ -z "$operation" || "$operation" == "$guard_operation" ]] || operation_mismatch=true
  owner="$guard_owner"
  [[ "$marker" =~ ^[A-Za-z0-9._:-]{1,256}$ ]] || {
    PROXMOX_TASK_LAST_DIAGNOSTIC=guest_boot_marker_invalid
    return 1
  }
  if [[ "$operation_mismatch" == true && -n "${UU_REMOTE_WORK_DIR:-}" ]]; then
    [[ -d "$UU_REMOTE_WORK_DIR" && ! -L "$UU_REMOTE_WORK_DIR" ]] || {
      PROXMOX_TASK_LAST_DIAGNOSTIC=remote_workspace_invalid
      return 1
    }
    status_context_file="${UU_REMOTE_WORK_DIR%/}/controller-status-context.json"
    [[ -f "$status_context_file" && ! -L "$status_context_file" ]] || {
      PROXMOX_TASK_LAST_DIAGNOSTIC=controller_snapshot_missing
      return 1
    }
    status_validation_file="$status_context_file"
  fi
  if [[ -e "$status_validation_file" ]]; then
    validation_error=$(python3 - "$status_validation_file" "$target" "$kind" "$owner" \
      "$guard_operation" "$requested_operation" "$operation_mismatch" \
      "$state" "$persisted_exitstatus" "$guard_verification" "$guard_boot_marker" 2>&1 <<'PY'
import json, os, re, stat, sys
from datetime import datetime
path, target, kind, owner, guard_operation, requested_operation, operation_mismatch, \
    guard_state, guard_exitstatus, guard_verification, guard_boot_marker = sys.argv[1:]

def valid_timestamp(value):
    if not isinstance(value, str) or not value:
        return False
    try:
        stamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return False
    return stamp.tzinfo is not None

try:
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    metadata = os.fstat(fd)
    if not stat.S_ISREG(metadata.st_mode) or metadata.st_size > 1048576:
        raise ValueError("controller_snapshot_invalid")
    with os.fdopen(fd, encoding="utf-8") as source:
        payload=json.load(source)
    if (isinstance(payload, dict) and payload.get("schema_version") == 1 and
            payload.get("scope") == "remote-node-update"):
        verified_guest_ready = guard_verification == "guest-ready"
        verified_guest_stopped = (
            guard_verification == "guest-stopped" and
            guard_boot_marker == "stopped"
        )
        if (guard_state != "task-completed" or guard_exitstatus != "OK" or
                not (verified_guest_ready or verified_guest_stopped)):
            raise ValueError("task_guard_not_fully_verified")
        if (payload.get("node") != owner or
                payload.get("operation_id") != requested_operation):
            raise ValueError("controller_node_operation_mismatch")
        host = payload.get("host_reservation")
        if (not isinstance(host, dict) or host.get("id") != f"host:{owner}" or
                host.get("type") != "host" or host.get("node") != owner or
                host.get("active") is not True or host.get("invalidated") is not True or
                host.get("operation_id") != requested_operation or
                type(host.get("generation")) is not int or host.get("generation") < 1 or
                not valid_timestamp(host.get("invalidated_at"))):
            raise ValueError("controller_node_reservation_invalid")
        targets = payload.get("targets")
        if not isinstance(targets, list):
            raise ValueError("controller_snapshot_targets_invalid")
        matches = [item for item in targets
                   if isinstance(item, dict) and str(item.get("id")) == target]
        if len(matches) != 1:
            raise ValueError("controller_snapshot_target_missing_or_ambiguous")
        record = matches[0]
        if record.get("type") != kind or record.get("node") != owner:
            raise ValueError("controller_snapshot_identity_mismatch")
        owner_generation = record.get("owner_generation", 0)
        if type(owner_generation) is not int or owner_generation < 0:
            raise ValueError("controller_snapshot_owner_generation_invalid")
        if (record.get("generation_present") is not True or
                type(record.get("generation")) is not int or record.get("generation") < 0):
            raise ValueError("controller_snapshot_generation_invalid")
        historical_operation = record.get("operation_id")
        if (record.get("active_present") is not True or record.get("active") is not False or
                record.get("invalidated_present") is not True or
                record.get("invalidated") is not False or
                (historical_operation not in (None, "") and
                 (not isinstance(historical_operation, str) or
                  not re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", historical_operation) or
                  historical_operation == requested_operation))):
            raise ValueError("controller_snapshot_target_not_quiescent")
        if not valid_timestamp(record.get("package_checked_at")):
            raise ValueError("controller_snapshot_package_state_missing")
        raise SystemExit(0)
    targets=payload.get("targets") if isinstance(payload,dict) else None
    if not isinstance(targets,list): raise ValueError("controller_snapshot_targets_invalid")
    matches=[item for item in targets if isinstance(item,dict) and str(item.get("id")) == target]
    if len(matches) > 1: raise ValueError("controller_snapshot_target_ambiguous")
    if operation_mismatch == "true" and len(matches) != 1: raise ValueError("controller_snapshot_target_missing")
    if matches:
        record=matches[0]
        if operation_mismatch == "true":
            if record.get("type") != kind or record.get("node") != owner: raise ValueError("controller_snapshot_identity_mismatch")
        elif record.get("type") not in (kind, "guest") or record.get("node") != owner:
            raise ValueError("controller_snapshot_identity_mismatch")
        owner_generation=record.get("owner_generation",0)
        if type(owner_generation) is not int or owner_generation < 0:
            raise ValueError("controller_snapshot_owner_generation_invalid")
        active=record.get("package_mutation_in_progress", False)
        if type(active) is not bool: raise ValueError("controller_snapshot_mutation_state_invalid")
        if operation_mismatch == "true":
            invalidated=record.get("package_data_invalidated")
            current_operation=record.get("package_mutation_operation_id")
            generation=record.get("package_mutation_generation")
            invalidated_at=record.get("package_data_invalidated_at")
            if (active is not True or invalidated is not True or
                current_operation != requested_operation or
                type(generation) is not int or generation < 1 or
                not isinstance(invalidated_at, str) or not invalidated_at):
                raise ValueError("controller_snapshot_operation_or_generation_mismatch")
            try:
                stamp=datetime.fromisoformat(invalidated_at.replace("Z", "+00:00"))
            except ValueError as exc:
                raise ValueError("controller_snapshot_invalidation_timestamp_invalid") from exc
            if stamp.tzinfo is None: raise ValueError("controller_snapshot_invalidation_timestamp_invalid")
        elif active and record.get("package_mutation_operation_id") not in {guard_operation, requested_operation}:
            raise ValueError("active_mutation_operation_mismatch")
except (OSError, ValueError, TypeError) as exc:
    print(str(exc) or "controller_snapshot_validation_failed", file=sys.stderr)
    raise SystemExit(1)
PY
    ) || {
      PROXMOX_TASK_LAST_DIAGNOSTIC="${validation_error:-controller_snapshot_validation_failed}"
      return 1
    }
  elif [[ "$operation_mismatch" == true ]]; then
    # A different caller operation may reconcile the old task only when it
    # can also verify the matching, active controller reservation context.
    PROXMOX_TASK_LAST_DIAGNOSTIC=controller_snapshot_missing
    return 1
  fi
  operation="$guard_operation"
  # Consumed by check-updates.sh immediately after this verified reconciliation.
  # shellcheck disable=SC2034
  PROXMOX_TASK_LAST_ORIGINAL_STATE="$guard_original_state"
  # Consumed by check-updates.sh to distinguish backup completion from a
  # lifecycle task when restoring the guest state after a recovery check.
  # shellcheck disable=SC2034
  PROXMOX_TASK_LAST_VERB="$verb"

  # A worker may have died after PVE accepted a command but before the
  # UPID reached its output stream. Recover only one uniquely matching task
  # for this exact owner, guest, task class, and persisted start time.
  if [[ -z "$upid" || "$state" == submitting || "$state" == submission-unknown || "$state" == task-running ]]; then
    if [[ -z "$upid" ]]; then
      PROXMOX_TASK_REMOTE_CHECK_PHASE recovery_candidate_start "$target"
      PROXMOX_TASK_FIND_RECOVERY_CANDIDATE "$kind" "$target" "$verb" "$owner" "$start_epoch" || {
        PROXMOX_TASK_REMOTE_CHECK_PHASE recovery_candidate_end "$target" rc=1
        PROXMOX_TASK_LAST_DIAGNOSTIC=task_recovery_candidate_unverified
        return 1
      }
      upid="$PROXMOX_TASK_RECOVERY_UPID"
      PROXMOX_TASK_REMOTE_CHECK_PHASE recovery_candidate_end "$target" rc=0
      PROXMOX_TASK_GUARD_DIR="$(dirname -- "$path")"
      PROXMOX_TASK_GUARD_FILE="$path"
      PROXMOX_TASK_GUARD_OPERATION_ID="$operation"
      PROXMOX_TASK_GUARD_OWNER_NODE="$owner"
      PROXMOX_TASK_GUARD_ORIGINAL_STATE="unknown"
      PROXMOX_TASK_GUARD_ORIGINAL_BOOT_MARKER=""
      PROXMOX_TASK_GUARD_WRITE "$kind" "$target" "$verb" task-running "$upid" "" || {
        PROXMOX_TASK_LAST_DIAGNOSTIC=task_guard_recovery_persist_failed
        return 1
      }
    fi
  fi
  PROXMOX_TASK_EXTRACT_UPID "$upid" || {
    PROXMOX_TASK_LAST_DIAGNOSTIC=task_upid_invalid
    return 1
  }
  node="$PROXMOX_TASK_EXTRACTED_NODE"
  [[ "${node,,}" == "${owner,,}" ]] || {
    PROXMOX_TASK_LAST_DIAGNOSTIC=task_upid_owner_mismatch
    return 1
  }
  # A list row is discovery metadata only. The UPID status endpoint is the
  # authority for running/stopped and exitstatus, including archive recovery.
  PROXMOX_TASK_REMOTE_CHECK_PHASE task_status_start "$target"
  if PROXMOX_TASK_STATUS_READ "$node" "$upid"; then
    PROXMOX_TASK_REMOTE_CHECK_PHASE task_status_end "$target" "rc=0 state=$PROXMOX_TASK_STATUS_STATE exit=$([[ -n "$PROXMOX_TASK_STATUS_EXIT" ]] && printf present || printf missing)"
  else
    PROXMOX_TASK_REMOTE_CHECK_PHASE task_status_end "$target" rc=1
    PROXMOX_TASK_LAST_DIAGNOSTIC=task_status_query_failed
    return 1
  fi
  [[ "$PROXMOX_TASK_STATUS_STATE" == stopped && -n "$PROXMOX_TASK_STATUS_EXIT" ]] || {
    PROXMOX_TASK_LAST_DIAGNOSTIC=task_not_terminal_or_exitstatus_missing
    return 1
  }
  if [[ "$state" == task-completed || "$state" == task-failed ]]; then
    [[ "$persisted_exitstatus" == "$PROXMOX_TASK_STATUS_EXIT" ]] || {
      PROXMOX_TASK_LAST_DIAGNOSTIC=task_exitstatus_changed
      return 1
    }
  fi
  exitstatus="$PROXMOX_TASK_STATUS_EXIT"
  if [[ "$state" == submitting || "$state" == submission-unknown || "$state" == task-running ]]; then
    PROXMOX_TASK_GUARD_DIR="$(dirname -- "$path")"
    PROXMOX_TASK_GUARD_FILE="$path"
    PROXMOX_TASK_GUARD_OPERATION_ID="$operation"
    PROXMOX_TASK_GUARD_OWNER_NODE="$owner"
    PROXMOX_TASK_GUARD_ORIGINAL_STATE="unknown"
    [[ "$exitstatus" == OK ]] && state=task-completed || state=task-failed
    PROXMOX_TASK_GUARD_WRITE "$kind" "$target" "$verb" "$state" "$upid" "$exitstatus" || {
      PROXMOX_TASK_LAST_DIAGNOSTIC=task_guard_completion_persist_failed
      return 1
    }
  fi
  PROXMOX_TASK_REMOTE_CHECK_PHASE competing_tasks_start "$target"
  if PROXMOX_TASK_TARGET_NO_COMPETING_TASKS "$owner" "$target" "$upid"; then
    PROXMOX_TASK_REMOTE_CHECK_PHASE competing_tasks_end "$target" rc=0
  else
    PROXMOX_TASK_REMOTE_CHECK_PHASE competing_tasks_end "$target" "rc=1 reason=${PROXMOX_TASK_LAST_DIAGNOSTIC:-unverified}"
    PROXMOX_TASK_LAST_DIAGNOSTIC=competing_task_or_task_list_unverified
    return 1
  fi
  local pve_status=""
  PROXMOX_TASK_REMOTE_CHECK_PHASE target_state_start "$target"
  case "$kind" in
    lxc) pve_status=$(timeout 10 pct status "$target" 2>/dev/null) || pve_status= ;;
    vm) pve_status=$(timeout 10 qm status "$target" 2>/dev/null) || pve_status= ;;
    *) PROXMOX_TASK_LAST_DIAGNOSTIC=task_target_type_invalid; return 1 ;;
  esac
  PROXMOX_TASK_REMOTE_CHECK_PHASE target_state_end "$target" "state=$([[ "$pve_status" == 'status: running' ]] && printf running || [[ "$pve_status" == 'status: stopped' ]] && printf stopped || printf unknown)"
  if [[ "$marker" == stopped ]]; then
    [[ "$pve_status" == 'status: stopped' ]] || {
      PROXMOX_TASK_LAST_DIAGNOSTIC=guest_stopped_state_unverified
      return 1
    }
  else
    [[ "$pve_status" == 'status: running' ]] || {
      PROXMOX_TASK_LAST_DIAGNOSTIC=guest_running_state_unverified
      return 1
    }
  fi
  PROXMOX_TASK_REMOTE_CHECK_PHASE guard_persist_start "$target"
  if python3 - "$path" "$kind" "$target" "$owner" "$operation" "$marker" <<'PY'
import fcntl
import json
import os
import sys
import tempfile
from datetime import datetime, timezone

path, kind, target, owner, operation, marker = sys.argv[1:]
try:
    lock = open(path + ".lock", "a", encoding="utf-8")
except OSError:
    raise SystemExit(1)
with lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(fd, encoding="utf-8") as source:
            record = json.load(source)
    except (OSError, ValueError):
        raise SystemExit(1)
    if (not isinstance(record, dict) or record.get("target_id") != target or
        record.get("target_type") != kind or record.get("owner_node") != owner or
        record.get("operation_id") != operation or
        record.get("state") not in {"task-completed", "task-failed"}):
        raise SystemExit(1)
    if (record.get("state") == "task-completed" and
        record.get("verb") in {"reboot", "vzreboot", "qmreboot"} and record.get("original_boot_marker")):
        if marker == "stopped" or marker == record["original_boot_marker"]:
            raise SystemExit(1)
    if marker == "stopped":
        record["verification_state"] = "guest-stopped"
        record["guest_boot_marker"] = "stopped"
    else:
        record["verification_state"] = "guest-ready"
        record["guest_boot_marker"] = marker[:256]
    record["verified_at"] = datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z")
    fd, temporary = tempfile.mkstemp(prefix=".task-guard-", dir=os.path.dirname(path))
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as output:
            json.dump(record, output, separators=(",", ":"), sort_keys=True)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
        dirfd = os.open(os.path.dirname(path), os.O_DIRECTORY)
        try:
            os.fsync(dirfd)
        finally:
            os.close(dirfd)
    finally:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass
PY
  then
    PROXMOX_TASK_REMOTE_CHECK_PHASE guard_persist_end "$target" rc=0
    PROXMOX_TASK_LAST_DIAGNOSTIC=guest_ready
    return 0
  else
    PROXMOX_TASK_REMOTE_CHECK_PHASE guard_persist_end "$target" rc=1
    PROXMOX_TASK_LAST_DIAGNOSTIC=guest_ready_guard_persist_failed
    return 1
  fi
}

PROXMOX_TASK_GUARD_CLEAR_NOT_STARTED() {
  local target="$1" operation="$2"
  local path="${UU_PROXMOX_TASK_GUARD_DIR:-${UU_JOB_STATE_DIR:-${UU_REMOTE_JOB_STATE_DIR:-/var/lib/ultimate-updater/jobs}}/proxmox-task-guards}/target-$target.json"
  python3 - "$path" "$target" "$operation" <<'PY'
import fcntl
import json
import os
import sys

path, target, operation = sys.argv[1:]
try:
    lock = open(path + ".lock", "a", encoding="utf-8")
except OSError:
    raise SystemExit(1)
with lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    try:
        with open(path, encoding="utf-8") as source:
            record = json.load(source)
    except FileNotFoundError:
        raise SystemExit(0)
    except (OSError, ValueError):
        raise SystemExit(1)
    if (not isinstance(record, dict) or record.get("target_id") != target or
        record.get("operation_id") != operation or record.get("state") != "submitting" or record.get("upid")):
        raise SystemExit(1)
    os.unlink(path)
PY
}

PROXMOX_TASK_LIST_ABORT() {
  PROXMOX_TASK_LAST_DIAGNOSTIC="${1:-task_list_unavailable}"
  [[ -z "$PROXMOX_TASK_LIST_FILE" ]] || PROXMOX_TASK_REMOVE_TEMP_FILE "$PROXMOX_TASK_LIST_FILE" || true
  PROXMOX_TASK_LIST_FILE=""
  return 1
}

PROXMOX_TASK_LIST_COLLECT() {
  local node="$1" target="$2" source="$3" since="${4:-}" page_size="${UU_PROXMOX_TASK_PAGE_SIZE:-100}"
  local max_pages="${UU_PROXMOX_TASK_MAX_PAGES:-1000}" offset=0 page_number=0 raw parsed metadata count total rows expected_total=""
  local -a command
  PROXMOX_TASK_LIST_FILE=""
  [[ "$node" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ && "$target" =~ ^[0-9]{1,9}$ ]] || return 2
  [[ "$source" == active || "$source" == archive || "$source" == all ]] || return 2
  [[ "$page_size" =~ ^[0-9]+$ && "$page_size" -ge 1 && "$page_size" -le 1000 ]] || page_size=100
  [[ "$max_pages" =~ ^[0-9]+$ && "$max_pages" -ge 1 && "$max_pages" -le 10000 ]] || max_pages=1000
  PROXMOX_TASK_NEW_TEMP_FILE || return 1
  PROXMOX_TASK_LIST_FILE="$PROXMOX_TASK_TEMP_FILE_PATH"
  : > "$PROXMOX_TASK_LIST_FILE" || { PROXMOX_TASK_LIST_ABORT task_list_file_unavailable; return 1; }
  while (( page_number < max_pages )); do
    command=(pvesh get "/nodes/$node/tasks" --vmid "$target" --source "$source"
      --start "$offset" --limit "$page_size")
    [[ -z "$since" ]] || command+=(--since "$since")
    command+=(--output-format json)
    raw=$(timeout "${UU_PROXMOX_TASK_QUERY_TIMEOUT:-15}" "${command[@]}" 2>&1) || {
      PROXMOX_TASK_LIST_ABORT "task_list_query_failed:source=$source;start=$offset"
      return 1
    }
    parsed=$(python3 -c '
import json, re, sys
expected_node, expected_target, source, page_size = sys.argv[1:]
page_size = int(page_size)
raw = sys.stdin.read()
try:
    payload = json.loads(raw)
    total = None
    # pvesh normally emits the endpoint array directly. Accept the API
    # envelope used by some wrappers, while rejecting unknown object shapes.
    for _ in range(3):
        if isinstance(payload, list):
            break
        if not isinstance(payload, dict):
            raise ValueError("task list is not an array")
        if "total" in payload:
            candidate = payload["total"]
            if type(candidate) is not int or candidate < 0:
                raise ValueError("task list total is invalid")
            if total is not None and total != candidate:
                raise ValueError("task list total changed within response")
            total = candidate
        if "data" in payload:
            payload = payload["data"]
        elif "result" in payload:
            payload = payload["result"]
        else:
            raise ValueError("task list wrapper has no data/result array")
    if not isinstance(payload, list):
        raise ValueError("task list payload is not an array")
    if len(payload) > page_size:
        raise ValueError("task list page exceeds requested limit")
    rows=[]
    for task in payload:
        if not isinstance(task, dict):
            raise ValueError("task list contains a non-object item")
        upid = task.get("upid")
        if not isinstance(upid, str) or not re.fullmatch(
            r"UPID:[A-Za-z0-9][A-Za-z0-9.-]*:[0-9A-Fa-f]+:[0-9A-Fa-f]+:[0-9A-Fa-f]+:[A-Za-z0-9_-]+:[^:\s]*:[A-Za-z0-9_.@+-]+:", upid
        ):
            raise ValueError("task list item has an invalid UPID")
        if not isinstance(task.get("type"), str):
            raise ValueError("task list item has no task type")
        if type(task.get("starttime")) is not int or task["starttime"] < 0:
            raise ValueError("task list item has invalid starttime")
        task_id = task.get("id", "")
        if not isinstance(task_id, (str, int)) or isinstance(task_id, bool):
            raise ValueError("task list item has invalid id")
        parts = upid.split(":")
        if (len(parts) != 9 or parts[0] != "UPID" or parts[1] != expected_node or
            task["type"] != parts[5] or str(task_id) != parts[6] or
            not str(task_id).isdigit() or int(task_id) != int(expected_target)):
            raise ValueError("task list item identity disagrees with requested node/target and UPID")
        # This is task-list text (e.g. RUNNING, OK, or TASK ERROR), not the
        # status/exitstatus contract returned by /{upid}/status.
        status = task.get("status", "")
        if not isinstance(status, str):
            raise ValueError("task list item has invalid list status")
        row = {"upid": upid, "type": task["type"], "id": str(task_id),
               "starttime": task["starttime"], "status": status,
               "node": task.get("node", "")}
        if row["node"] and not isinstance(row["node"], str):
            raise ValueError("task list item has invalid node")
        if row["node"] and row["node"] != parts[1]:
            raise ValueError("task list node disagrees with UPID")
        rows.append(row)
    print("META\t{}\t{}".format(len(rows), "-" if total is None else total))
    for row in rows:
        print(json.dumps(row, separators=(",", ":"), sort_keys=True))
except Exception as exc:
    print(str(exc), file=sys.stderr)
    raise SystemExit(1)
' "$node" "$target" "$source" "$page_size" <<< "$raw" 2>&1) || {
      PROXMOX_TASK_LIST_ABORT "task_list_response_invalid:source=$source;start=$offset"
      return 1
    }
    metadata="${parsed%%$'\n'*}"
    [[ "$metadata" == META$'\t'* ]] || {
      PROXMOX_TASK_LIST_ABORT "task_list_response_missing_metadata:source=$source;start=$offset"
      return 1
    }
    IFS=$'\t' read -r _ count total <<< "$metadata"
    [[ "$count" =~ ^[0-9]+$ && ( "$total" == - || "$total" =~ ^[0-9]+$ ) ]] || {
      PROXMOX_TASK_LIST_ABORT "task_list_pagination_metadata_invalid:source=$source;start=$offset"
      return 1
    }
    if [[ "$total" != - ]]; then
      if [[ -n "$expected_total" && "$expected_total" != "$total" ]]; then
        PROXMOX_TASK_LIST_ABORT "task_list_total_changed_during_pagination:source=$source"
        return 1
      fi
      expected_total="$total"
    fi
    rows="${parsed#*$'\n'}"
    if (( count > 0 )); then
      printf '%s\n' "$rows" >> "$PROXMOX_TASK_LIST_FILE" || {
        PROXMOX_TASK_LIST_ABORT task_list_page_write_failed
        return 1
      }
    fi
    offset=$((offset + count))
    page_number=$((page_number + 1))
    if [[ "$total" != - ]]; then
      (( offset <= total )) || {
        PROXMOX_TASK_LIST_ABORT "task_list_total_exceeded:source=$source"
        return 1
      }
      if (( offset == total )); then break; fi
      if (( count < page_size )); then
        PROXMOX_TASK_LIST_ABORT "task_list_incomplete_before_total:source=$source;start=$offset"
        return 1
      fi
    elif (( count < page_size )); then
      break
    fi
  done
  if (( page_number >= max_pages )) && [[ "$count" -eq "$page_size" ]] &&
    { [[ -z "$expected_total" ]] || (( offset < expected_total )); }; then
    PROXMOX_TASK_LIST_ABORT "task_list_page_limit_reached:source=$source"
    return 1
  fi
  python3 - "$PROXMOX_TASK_LIST_FILE" <<'PY' || {
import json, sys
seen=set()
try:
    with open(sys.argv[1], encoding="utf-8") as source_file:
        for line in source_file:
            row=json.loads(line)
            upid=row["upid"]
            if upid in seen:
                raise ValueError("duplicate UPID across task-list pages")
            seen.add(upid)
except Exception:
    raise SystemExit(1)
PY
    PROXMOX_TASK_LIST_ABORT "task_list_pages_incomplete_or_unstable:source=$source"
    return 1
  }
  PROXMOX_TASK_LAST_DIAGNOSTIC=""
  return 0
}

PROXMOX_TASK_TARGET_NO_COMPETING_TASKS() {
  local node="$1" target="$2" allowed_upid="${3:-}" row upid task_node task_status
  local task_type task_id task_diagnostic_node
  PROXMOX_TASK_LIST_COLLECT "$node" "$target" active || return 1
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    IFS=$'\t' read -r upid task_node task_type task_id < <(
      python3 -c 'import json,sys; item=json.loads(sys.stdin.read()); print("\t".join((item.get("upid", ""), item.get("node") or "-", item.get("type", ""), str(item.get("id", "")))))' <<< "$row"
    )
    [[ "$task_node" != "-" ]] || task_node=""
    PROXMOX_TASK_EXTRACT_UPID "$upid" || { PROXMOX_TASK_LIST_ABORT invalid_active_task_upid; return 1; }
    task_diagnostic_node="${task_node:-$PROXMOX_TASK_EXTRACTED_NODE}"
    [[ -z "$task_node" || "${task_node,,}" == "${node,,}" ]] || { PROXMOX_TASK_LIST_ABORT active_task_node_mismatch; return 1; }
    [[ "${PROXMOX_TASK_EXTRACTED_NODE,,}" == "${node,,}" ]] || { PROXMOX_TASK_LIST_ABORT active_task_upid_node_mismatch; return 1; }
    [[ "$upid" != "$allowed_upid" ]] || continue
    PROXMOX_TASK_STATUS_READ "$node" "$upid" || { PROXMOX_TASK_LIST_ABORT competing_task_status_unavailable; return 1; }
    task_status="$PROXMOX_TASK_STATUS_STATE"
    if [[ "$task_status" == running ]]; then
      if [[ "$task_type" =~ ^[A-Za-z0-9_-]{1,32}$ && "$task_id" =~ ^[0-9]{1,9}$ &&
        "$task_diagnostic_node" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]]; then
        printf 'PROXMOX_TASK_BLOCKED type=%s target=%s node=%s reason=competing_active_task_present\n' \
          "$task_type" "$task_id" "$task_diagnostic_node" >&2
      else
        PROXMOX_TASK_LIST_ABORT competing_task_identity_unverified
        return 1
      fi
      PROXMOX_TASK_LIST_ABORT competing_active_task_present
      return 1
    fi
    [[ "$task_status" == stopped && -n "$PROXMOX_TASK_STATUS_EXIT" ]] || {
      PROXMOX_TASK_LIST_ABORT competing_task_status_unverified
      return 1
    }
  done < "$PROXMOX_TASK_LIST_FILE"
  PROXMOX_TASK_REMOVE_TEMP_FILE "$PROXMOX_TASK_LIST_FILE" || return 1
  PROXMOX_TASK_LIST_FILE=""
  return 0
}

PROXMOX_TASK_FIND_RECOVERY_CANDIDATE() {
  local kind="$1" target="$2" verb="$3" owner="$4" start_epoch="$5" result
  PROXMOX_TASK_RECOVERY_UPID=""
  # Search all retained and active tasks so a worker killed just after PVE
  # accepted a submission can still recover its UPID. The individual status
  # endpoint below remains authoritative and keeps an active task unresolved.
  PROXMOX_TASK_LIST_COLLECT "$owner" "$target" all "$start_epoch" || return 1
  if ! result=$(python3 - "$PROXMOX_TASK_LIST_FILE" "$kind" "$target" "$verb" "$owner" "$start_epoch" <<'PY'
import json, re, sys
path, kind, target, verb, owner, start_epoch = sys.argv[1:]
start_epoch = int(start_epoch)
allowed = {
    "lxc": {"snapshot": {"vzsnapshot"}, "delsnapshot": {"vzdelsnapshot"},
            "vzdump": {"vzdump"},
            "start": {"vzstart"}, "shutdown": {"vzshutdown"}, "stop": {"vzstop"},
            "reboot": {"vzreboot"}, "push": {"push_file"}, "fstrim": {"fstrim", "vzfstrim"}},
    "vm": {"snapshot": {"qmsnapshot"}, "delsnapshot": {"qmdelsnapshot"},
           "vzdump": {"vzdump"},
           "start": {"qmstart"}, "shutdown": {"qmshutdown"}, "stop": {"qmstop"},
           "reboot": {"qmreboot"}, "suspend": {"qmsuspend"}, "resume": {"qmresume"},
           "fstrim": {"fstrim", "qmfstrim"}},
    "guest": {"vzdump": {"vzdump"}},
}
types = allowed.get(kind, {}).get(verb)
if not types:
    raise SystemExit(1)
matches=[]
try:
    with open(path, encoding="utf-8") as source:
        for line in source:
            item=json.loads(line)
            upid=item["upid"]
            parts=upid.split(":")
            if len(parts) != 9 or parts[0] != "UPID":
                raise ValueError("malformed UPID in task list")
            upid_node, upid_type, upid_id = parts[1], parts[5], parts[6]
            if item.get("node") and item["node"] != upid_node:
                raise ValueError("task list node disagrees with UPID")
            if item.get("type") != upid_type or str(item.get("id", "")) != upid_id:
                raise ValueError("task list identity disagrees with UPID")
            if (upid_node.lower() == owner.lower() and upid_id == target and
                upid_type in types and item["starttime"] >= start_epoch):
                matches.append(upid)
except Exception:
    raise SystemExit(1)
if len(matches) != 1:
    raise SystemExit(1)
print(matches[0])
PY
) ; then
    PROXMOX_TASK_LIST_ABORT task_recovery_candidate_missing_or_ambiguous
    return 1
  fi
  PROXMOX_TASK_REMOVE_TEMP_FILE "$PROXMOX_TASK_LIST_FILE" || return 1
  PROXMOX_TASK_LIST_FILE=""
  PROXMOX_TASK_EXTRACT_UPID "$result" || return 1
  [[ "${PROXMOX_TASK_EXTRACTED_NODE,,}" == "${owner,,}" ]] || return 1
  PROXMOX_TASK_RECOVERY_UPID="$result"
}

PROXMOX_TASK_CONTEXT() {
  local arg target
  PROXMOX_TASK_REQUIRED=false
  PROXMOX_TASK_KIND=""
  PROXMOX_TASK_TARGET=""
  PROXMOX_TASK_VERB=""

  # Direct Proxmox CLI invocations.
  if [[ "${1:-}" == pct || "${1:-}" == qm ]]; then
    case "${2:-}" in
      snapshot|delsnapshot|start|shutdown|stop|reboot|suspend|resume|push)
        target="${3:-}"
        [[ "$target" =~ ^[0-9]{1,9}$ ]] || return 1
        PROXMOX_TASK_REQUIRED=true
        [[ "$1" != qm ]] || PROXMOX_TASK_KIND=vm
        [[ "$1" != pct ]] || PROXMOX_TASK_KIND=lxc
        PROXMOX_TASK_TARGET="$target"
        PROXMOX_TASK_VERB="$2"
        return 0
        ;;
    esac
    # pct fstrim runs synchronously and returns a null result; its CLI exit
    # means the operation returned. It does not create a Proxmox worker task.
    # qm has no top-level fstrim command.
    [[ "${1:-}" == pct && "${2:-}" == fstrim ]] && return 1
  elif [[ "${1:-}" == vzdump && "${2:-}" =~ ^[0-9]{1,9}$ ]]; then
    PROXMOX_TASK_REQUIRED=true
    PROXMOX_TASK_KIND=guest
    PROXMOX_TASK_TARGET="$2"
    PROXMOX_TASK_VERB=vzdump
    return 0
  fi

  # Remote reboot dispatches use the same task waiter. Only recognize an
  # entire shell command argument with a fixed executable/verb/VMID prefix;
  # arbitrary SSH text is never evaluated by this parser.
  for arg in "$@"; do
    if [[ "$arg" =~ ^(pct|qm)[[:space:]]+(snapshot|delsnapshot|start|shutdown|stop|reboot|suspend|resume|push)[[:space:]]+([0-9]{1,9})([[:space:]]|$) ]]; then
      PROXMOX_TASK_REQUIRED=true
      [[ "${BASH_REMATCH[1]}" != qm ]] || PROXMOX_TASK_KIND=vm
      [[ "${BASH_REMATCH[1]}" != pct ]] || PROXMOX_TASK_KIND=lxc
      PROXMOX_TASK_VERB="${BASH_REMATCH[2]}"
      PROXMOX_TASK_TARGET="${BASH_REMATCH[3]}"
      return 0
    fi
    # Remote pct fstrim is synchronous too; qm fstrim is not a CLI command.
    [[ "$arg" =~ ^pct[[:space:]]+fstrim[[:space:]]+[0-9]{1,9}([[:space:]]|$) ]] && return 1
    if [[ "$arg" =~ ^vzdump[[:space:]]+([0-9]{1,9})([[:space:]]|$) ]]; then
      PROXMOX_TASK_REQUIRED=true
      PROXMOX_TASK_KIND=guest
      PROXMOX_TASK_TARGET="${BASH_REMATCH[1]}"
      PROXMOX_TASK_VERB=vzdump
      return 0
    fi
  done
  return 1
}

PROXMOX_TASK_EXTRACT_UPID() {
  local line="${1:-}"
  local upid_re='(UPID:([A-Za-z0-9][A-Za-z0-9.-]*):[[:xdigit:]]+:[[:xdigit:]]+:[[:xdigit:]]+:[[:alnum:]_-]+:[^:[:space:]]*:[A-Za-z0-9_.@+-]+:)'
  PROXMOX_TASK_EXTRACTED_UPID=""
  PROXMOX_TASK_EXTRACTED_NODE=""
  if [[ "$line" =~ $upid_re ]]; then
    PROXMOX_TASK_EXTRACTED_UPID="${BASH_REMATCH[1]}"
    PROXMOX_TASK_EXTRACTED_NODE="${BASH_REMATCH[2]}"
    return 0
  fi
  return 1
}

PROXMOX_TASK_SAFE_TEXT() {
  printf '%s' "${1:-}" | LC_ALL=C tr -cd '[:print:]' | cut -c1-512
}

PROXMOX_TASK_NEW_TEMP_FILE() {
  local directory="${UU_JOB_WORK_DIR:-${TMPDIR:-/tmp}}" path
  [[ -d "$directory" && -w "$directory" ]] || directory="${TMPDIR:-/tmp}"
  [[ -d "$directory" && -w "$directory" ]] || directory=/tmp
  path=$(mktemp "$directory/.uu-proxmox-task.XXXXXXXX") || return 1
  PROXMOX_TASK_TEMP_FILES+=("$path")
  PROXMOX_TASK_TEMP_FILE_PATH="$path"
}

PROXMOX_TASK_REMOVE_TEMP_FILE() {
  local path="${1:-}" index
  [[ -n "$path" ]] || return 0
  rm -f -- "$path" || return 1
  for index in "${!PROXMOX_TASK_TEMP_FILES[@]}"; do
    if [[ "${PROXMOX_TASK_TEMP_FILES[$index]}" == "$path" ]]; then
      unset 'PROXMOX_TASK_TEMP_FILES[index]'
    fi
  done
}

PROXMOX_TASK_CLEANUP_TEMP_FILES() {
  local path
  for path in "${PROXMOX_TASK_TEMP_FILES[@]}"; do
    [[ -n "$path" ]] && rm -f -- "$path" || true
  done
  PROXMOX_TASK_TEMP_FILES=()
}

PROXMOX_TASK_TARGET_UNVERIFIED() {
  local kind="${1:-}" target="${2:-}"
  [[ -n "${PROXMOX_TASK_UNVERIFIED_TARGETS[$kind:$target]-}" ]]
}

PROXMOX_TASK_MARK_UNVERIFIED() {
  local kind="${1:-}" target="${2:-}" reason="${3:-task_status_unverified}"
  [[ -n "$kind" && -n "$target" ]] || return 2
  PROXMOX_TASK_UNVERIFIED_TARGETS["$kind:$target"]="$reason"
  if [[ "$kind" == guest ]]; then
    # vzdump is shared by LXC and VM. Proxmox VMIDs are unique across both
    # guest types, so retain the unresolved state for either lifecycle path.
    PROXMOX_TASK_UNVERIFIED_TARGETS["lxc:$target"]="$reason"
    PROXMOX_TASK_UNVERIFIED_TARGETS["vm:$target"]="$reason"
  fi
}

PROXMOX_TASK_STREAM_FILTER() {
  local upid_file="$1" debug="${2:-false}" line="" char delimiter
  while IFS= read -r -N 1 char; do
    delimiter=""
    if [[ "$char" == $'\n' || "$char" == $'\r' ]]; then
      delimiter="$char"
    else
      line+="$char"
      continue
    fi
    if PROXMOX_TASK_EXTRACT_UPID "$line"; then
      printf '%s\n' "$PROXMOX_TASK_EXTRACTED_UPID" >> "$upid_file" || return 1
      if [[ "${PROXMOX_TASK_EXTRACTED_NODE,,}" != "${PROXMOX_TASK_GUARD_OWNER_NODE,,}" ]]; then
        PROXMOX_TASK_GUARD_WRITE "$PROXMOX_TASK_GUARD_TARGET_KIND" "$PROXMOX_TASK_TARGET" \
          "$PROXMOX_TASK_VERB" submission-unknown "$PROXMOX_TASK_EXTRACTED_UPID" "owner_node_mismatch" || true
        return 1
      fi
      PROXMOX_TASK_GUARD_WRITE "$PROXMOX_TASK_GUARD_TARGET_KIND" "$PROXMOX_TASK_TARGET" \
        "$PROXMOX_TASK_VERB" task-running "$PROXMOX_TASK_EXTRACTED_UPID" "" || return 1
      if [[ "$debug" == true ]]; then printf '%s\n' "$line" || return 1; fi
    elif [[ "$debug" == true ]]; then
      printf '%s%s' "$line" "$delimiter" || return 1
    elif ! PROXMOX_TASK_OUTPUT_IS_NOISE "$line"; then
      printf '%s%s' "$line" "$delimiter" || return 1
    fi
    line=""
  done
  [[ -z "$line" ]] || {
    if PROXMOX_TASK_EXTRACT_UPID "$line"; then
      printf '%s\n' "$PROXMOX_TASK_EXTRACTED_UPID" >> "$upid_file" || return 1
      if [[ "${PROXMOX_TASK_EXTRACTED_NODE,,}" != "${PROXMOX_TASK_GUARD_OWNER_NODE,,}" ]]; then
        PROXMOX_TASK_GUARD_WRITE "$PROXMOX_TASK_GUARD_TARGET_KIND" "$PROXMOX_TASK_TARGET" \
          "$PROXMOX_TASK_VERB" submission-unknown "$PROXMOX_TASK_EXTRACTED_UPID" "owner_node_mismatch" || true
        return 1
      fi
      PROXMOX_TASK_GUARD_WRITE "$PROXMOX_TASK_GUARD_TARGET_KIND" "$PROXMOX_TASK_TARGET" \
        "$PROXMOX_TASK_VERB" task-running "$PROXMOX_TASK_EXTRACTED_UPID" "" || return 1
      [[ "$debug" != true ]] || printf '%s\n' "$line" || return 1
    elif [[ "$debug" == true ]] || ! PROXMOX_TASK_OUTPUT_IS_NOISE "$line"; then
      printf '%s' "$line" || return 1
    fi
  }
}

PROXMOX_TASK_STATUS_READ() {
  local node="$1" upid="$2" raw parsed
  raw=$(timeout "${UU_PROXMOX_TASK_QUERY_TIMEOUT:-15}" \
    pvesh get "/nodes/$node/tasks/$upid/status" --output-format json 2>&1) || {
      PROXMOX_TASK_STATUS_STATE=unknown
      PROXMOX_TASK_STATUS_EXIT=""
      PROXMOX_TASK_STATUS_ERROR="$raw"
      return 1
    }
  parsed=$(python3 -c '
import json, sys
try:
    value = json.loads(sys.stdin.read())
    if isinstance(value, dict) and isinstance(value.get("data"), dict):
        value = value["data"]
    if not isinstance(value, dict):
        raise ValueError("task status response is not an object")
    state, exitstatus = value.get("status"), value.get("exitstatus")
    if state not in ("running", "stopped"):
        raise ValueError("task status is missing or invalid")
    if exitstatus is not None and not isinstance(exitstatus, str):
        raise ValueError("task exitstatus is invalid")
    print(state + "\t" + (exitstatus or ""))
except Exception as exc:
    print(str(exc), file=sys.stderr)
    raise SystemExit(1)
' <<< "$raw" 2>&1) || {
      PROXMOX_TASK_STATUS_STATE=unknown
      PROXMOX_TASK_STATUS_EXIT=""
      PROXMOX_TASK_STATUS_ERROR="$parsed"
      return 1
    }
  IFS=$'\t' read -r PROXMOX_TASK_STATUS_STATE PROXMOX_TASK_STATUS_EXIT <<< "$parsed"
  [[ "$PROXMOX_TASK_STATUS_STATE" == running || "$PROXMOX_TASK_STATUS_STATE" == stopped ]] || {
    PROXMOX_TASK_STATUS_STATE=unknown
    PROXMOX_TASK_STATUS_ERROR="invalid task status fields"
    return 1
  }
  PROXMOX_TASK_STATUS_ERROR=""
  return 0
}

PROXMOX_TASK_KNOWN_NOT_STARTED() {
  local verb="${1:-}" output="${2:-}"
  [[ "$verb" == snapshot ]] &&
    grep -Eqi 'snapshot feature is not available|snapshot[^[:alnum:]]*(feature )?(is )?(not available|unsupported|not supported)|not supported[^[:alnum:]]*snapshot' \
      <<< "$output"
}

PROXMOX_TASK_WAIT() {
  local kind="$1" target="$2" upid_file="$3" command_rc="$4"
  local command_output="${5:-}"
  local -a upids=()
  local upid node wait_limit poll_interval started now elapsed query_error="" exitstatus="" safe_exitstatus safe_reason
  local recovery_error="" recovery_start="" recovered_upid=""
  PROXMOX_TASK_LAST_STATE="unverified"
  PROXMOX_TASK_LAST_EXITSTATUS=""
  PROXMOX_TASK_LAST_UPID=""
  PROXMOX_TASK_LAST_DIAGNOSTIC=""
  if [[ -s "$upid_file" ]]; then
    mapfile -t upids < <(LC_ALL=C sort -u -- "$upid_file")
  fi
  if (( ${#upids[@]} == 0 )) && (( command_rc != 0 )) &&
    PROXMOX_TASK_KNOWN_NOT_STARTED "${PROXMOX_TASK_VERB:-}" "$command_output"; then
    PROXMOX_TASK_LAST_STATE=command_failed_before_task
    PROXMOX_TASK_LAST_DIAGNOSTIC="command_exit=$command_rc; no task UPID was emitted"
    PROXMOX_TASK_GUARD_CLEAR_NOT_STARTED "$target" "$PROXMOX_TASK_GUARD_OPERATION_ID" || return 1
    return "$command_rc"
  fi
  # Some PVE CLI paths do not expose the worker UPID to the caller (pct push,
  # vzdump, and lifecycle commands whose worker output is detached from the
  # command's captured stream). Recover only one unique task from the complete,
  # paginated listing, matching the persisted owner, target, verb and start
  # time. The individual UPID status API below remains authoritative.
  if (( ${#upids[@]} == 0 )); then
    recovery_start=$(python3 - "${PROXMOX_TASK_GUARD_FILE:-}" \
      "${PROXMOX_TASK_GUARD_TARGET_KIND:-$kind}" "$target" \
      "${PROXMOX_TASK_GUARD_OWNER_NODE:-}" "${PROXMOX_TASK_GUARD_OPERATION_ID:-}" \
      "${PROXMOX_TASK_VERB:-}" <<'PY'
import json, os, sys
path, kind, target, owner, operation, verb = sys.argv[1:]
try:
    if not path or not owner or not operation:
        raise ValueError()
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    with os.fdopen(fd, encoding="utf-8") as source:
        record = json.load(source)
    if (not isinstance(record, dict) or record.get("target_type") != kind or
        str(record.get("target_id")) != target or record.get("owner_node") != owner or
        record.get("operation_id") != operation or record.get("verb") != verb or
        record.get("state") not in {"submitting", "submission-unknown"} or record.get("upid")):
        raise ValueError()
    epoch = record.get("started_epoch")
    if type(epoch) is not int or epoch < 0:
        raise ValueError()
    print(epoch)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
PY
    ) || recovery_start=""
    if [[ "$recovery_start" =~ ^[0-9]+$ ]] &&
      PROXMOX_TASK_FIND_RECOVERY_CANDIDATE "$kind" "$target" \
        "${PROXMOX_TASK_VERB:-}" "${PROXMOX_TASK_GUARD_OWNER_NODE:-}" "$recovery_start"; then
      recovered_upid="$PROXMOX_TASK_RECOVERY_UPID"
      if [[ -n "$recovered_upid" ]] && PROXMOX_TASK_GUARD_WRITE \
        "${PROXMOX_TASK_GUARD_TARGET_KIND:-$kind}" "$target" "${PROXMOX_TASK_VERB:-}" \
        task-running "$recovered_upid" "" && printf '%s\n' "$recovered_upid" >> "$upid_file"; then
        upids=("$recovered_upid")
        [[ "$debug" != true ]] || printf \
          'PROXMOX_TASK_SYNC target=%s:%s result=recovered source=unique_task_listing\n' \
          "$kind" "$target" >&2
      else
        recovery_error=task_recovery_guard_write_failed
      fi
    else
      recovery_error="${PROXMOX_TASK_LAST_DIAGNOSTIC:-task_recovery_context_unavailable}"
    fi
  fi
  if (( ${#upids[@]} != 1 )); then
    PROXMOX_TASK_LAST_STATE=unverified
    PROXMOX_TASK_LAST_DIAGNOSTIC="missing_or_ambiguous_upid"
    [[ -z "$recovery_error" ]] || PROXMOX_TASK_LAST_DIAGNOSTIC+=";task_recovery=$recovery_error"
    PROXMOX_TASK_GUARD_WRITE "${PROXMOX_TASK_GUARD_TARGET_KIND:-$kind}" "$target" "${PROXMOX_TASK_VERB:-unknown}" \
      submission-unknown "" "$PROXMOX_TASK_LAST_DIAGNOSTIC" || true
    PROXMOX_TASK_MARK_UNVERIFIED "$kind" "$target" "$PROXMOX_TASK_LAST_DIAGNOSTIC"
    printf 'PROXMOX_TASK_SYNC target=%s:%s result=unverified reason=%s\n' \
      "$kind" "$target" "$PROXMOX_TASK_LAST_DIAGNOSTIC" >&2
    (( command_rc == 0 )) || return "$command_rc"
    return 1
  fi
  upid="${upids[0]}"
  PROXMOX_TASK_EXTRACT_UPID "$upid" || {
    PROXMOX_TASK_LAST_DIAGNOSTIC=invalid_upid
    PROXMOX_TASK_MARK_UNVERIFIED "$kind" "$target" "$PROXMOX_TASK_LAST_DIAGNOSTIC"
    return 1
  }
  node="$PROXMOX_TASK_EXTRACTED_NODE"
  # shellcheck disable=SC2034 # Read by task-runner diagnostics and test harnesses.
  PROXMOX_TASK_LAST_UPID="$upid"
  wait_limit="${UU_PROXMOX_TASK_WAIT_TIMEOUT:-1800}"
  [[ "$PROXMOX_TASK_VERB" != vzdump ]] || wait_limit="${UU_PROXMOX_BACKUP_TASK_WAIT_TIMEOUT:-86400}"
  poll_interval="${UU_PROXMOX_TASK_POLL_INTERVAL:-2}"
  [[ "$wait_limit" =~ ^[0-9]+$ ]] || wait_limit=1800
  [[ "$poll_interval" =~ ^[0-9]+([.][0-9]+)?$ ]] || poll_interval=2
  started=$(date +%s) || started=$SECONDS
  while :; do
    if PROXMOX_TASK_STATUS_READ "$node" "$upid"; then
      query_error=""
      if [[ "$PROXMOX_TASK_STATUS_STATE" == stopped && -n "$PROXMOX_TASK_STATUS_EXIT" ]]; then
        exitstatus="$PROXMOX_TASK_STATUS_EXIT"
        PROXMOX_TASK_LAST_EXITSTATUS="$exitstatus"
        if [[ "$exitstatus" == OK ]]; then
          PROXMOX_TASK_LAST_STATE=completed
          PROXMOX_TASK_LAST_DIAGNOSTIC="exitstatus=OK"
          PROXMOX_TASK_GUARD_WRITE "${PROXMOX_TASK_GUARD_TARGET_KIND:-$kind}" "$target" "${PROXMOX_TASK_VERB:-unknown}" \
            task-completed "$upid" "$exitstatus" || return 1
          [[ "${DEBUG:-false}" != true ]] || printf 'PROXMOX_TASK_SYNC target=%s:%s node=%s result=completed exitstatus=OK upid=%s\n' \
            "$kind" "$target" "$node" "$upid" >&2
          return "$command_rc"
        fi
        PROXMOX_TASK_LAST_STATE=failed
        safe_exitstatus=$(PROXMOX_TASK_SAFE_TEXT "$exitstatus")
        # shellcheck disable=SC2034 # Exported as task-runner diagnostic state.
        PROXMOX_TASK_LAST_EXITSTATUS="$safe_exitstatus"
        PROXMOX_TASK_LAST_DIAGNOSTIC="exitstatus=$safe_exitstatus"
        PROXMOX_TASK_GUARD_WRITE "${PROXMOX_TASK_GUARD_TARGET_KIND:-$kind}" "$target" "${PROXMOX_TASK_VERB:-unknown}" \
          task-failed "$upid" "$safe_exitstatus" || return 1
        printf 'PROXMOX_TASK_SYNC target=%s:%s node=%s result=failed exitstatus=%s%s\n' \
          "$kind" "$target" "$node" "$safe_exitstatus" \
          "$([[ "${DEBUG:-false}" == true ]] && printf ' upid=%s' "$upid")" >&2
        [[ "$command_rc" -ne 0 ]] && return "$command_rc"
        return 1
      fi
      if [[ "$PROXMOX_TASK_STATUS_STATE" == stopped ]]; then
        query_error="task_stopped_without_exitstatus"
      fi
    else
      query_error="${PROXMOX_TASK_STATUS_ERROR:-task_status_query_failed}"
    fi
    now=$(date +%s) || now=$SECONDS
    elapsed=$((now - started))
    if (( elapsed >= wait_limit )); then
      PROXMOX_TASK_LAST_STATE=unverified
      safe_reason=$(PROXMOX_TASK_SAFE_TEXT "${query_error:-still_running}")
      PROXMOX_TASK_LAST_DIAGNOSTIC="wait_timeout_or_status_unavailable;elapsed=${elapsed};${safe_reason:-still_running}"
      PROXMOX_TASK_GUARD_WRITE "${PROXMOX_TASK_GUARD_TARGET_KIND:-$kind}" "$target" "${PROXMOX_TASK_VERB:-unknown}" \
        task-running "$upid" "$PROXMOX_TASK_LAST_DIAGNOSTIC" || true
      PROXMOX_TASK_MARK_UNVERIFIED "$kind" "$target" "$PROXMOX_TASK_LAST_DIAGNOSTIC"
      printf 'PROXMOX_TASK_SYNC target=%s:%s node=%s result=unverified reason=%q%s\n' \
        "$kind" "$target" "$node" "$PROXMOX_TASK_LAST_DIAGNOSTIC" \
        "$([[ "${DEBUG:-false}" == true ]] && printf ' upid=%s' "$upid")" >&2
      return 124
    fi
    sleep "$poll_interval"
  done
}

# Build a portable guest-side connectivity probe. The marker output lets the
# caller distinguish a missing configured executable from a probe that ran and
# failed, without forwarding arbitrary command output into status or logs.
UU_CONNECTIVITY_PROBE_COMMAND() {
  local executable="${1:-ping}" url="${2:-}" trap_hup="${3:-false}"
  local executable_q url_q prefix=""
  [[ -n "$executable" && -n "$url" ]] || return 2
  declare -F UU_SHELL_QUOTE_POSIX >/dev/null 2>&1 || return 78
  executable_q=$(UU_SHELL_QUOTE_POSIX "$executable") || return 78
  url_q=$(UU_SHELL_QUOTE_POSIX "$url") || return 78
  [[ "$trap_hup" == true ]] && prefix='trap "" HUP; '
  printf -v UU_CONNECTIVITY_COMMAND \
    '%sif ! command -v %s >/dev/null 2>&1; then printf "%%s\\n" "UU_CONNECTIVITY_PROBE|missing_program"; exit 127; fi; printf "%%s\\n" "UU_CONNECTIVITY_PROBE|started"; %s -q -c1 %s >/dev/null 2>&1; uu_probe_rc=$?; printf "UU_CONNECTIVITY_PROBE|finished|%%s\\n" "$uu_probe_rc"; exit "$uu_probe_rc"' \
    "$prefix" "$executable_q" "$executable_q" "$url_q"
  printf '%s\n' "$UU_CONNECTIVITY_COMMAND"
}

# Classify only facts established by the adapter result. A failed ping by
# itself cannot distinguish DNS, ICMP filtering, routing, or another probe
# failure, so those cases deliberately remain CONNECTIVITY_FAILED.
UU_CONNECTIVITY_CLASSIFY_FAILURE() {
  local transport="${1:-unknown}" command_rc="${2:-1}" output="${3:-}" qga_class="${4:-}"
  local probe_finished=false probe_missing=false probe_started=false
  UU_CONNECTIVITY_ERROR_CODE=CONNECTIVITY_CHECK_UNCLASSIFIED
  UU_CONNECTIVITY_ERROR_MESSAGE='The connectivity probe failed for an undetermined reason.'
  UU_CONNECTIVITY_REACHABLE=null
  # shellcheck disable=SC2034 # consumed by check/update diagnostic callers
  UU_CONNECTIVITY_ERROR_RC="$command_rc"
  printf '%s\n' "$output" | grep -Eq '^UU_CONNECTIVITY_PROBE\|finished\|[0-9]+$' && probe_finished=true
  printf '%s\n' "$output" | grep -Fqx 'UU_CONNECTIVITY_PROBE|missing_program' && probe_missing=true
  printf '%s\n' "$output" | grep -Fqx 'UU_CONNECTIVITY_PROBE|started' && probe_started=true
  if [[ "$probe_finished" == true ]]; then
    # The marker proves the remote process ran, even if its chosen probe
    # itself returned SSH's reserved-looking status 255.
    UU_CONNECTIVITY_ERROR_CODE=CONNECTIVITY_FAILED
    UU_CONNECTIVITY_ERROR_MESSAGE='The configured connectivity probe returned failure; this alone does not establish that DNS or general Internet access is unavailable.'
    # shellcheck disable=SC2034 # consumed by check-updates.sh to persist target reachability
    UU_CONNECTIVITY_REACHABLE=true
  elif [[ "$probe_missing" == true ]]; then
    UU_CONNECTIVITY_ERROR_CODE=CONNECTIVITY_PROBE_UNAVAILABLE
    UU_CONNECTIVITY_ERROR_MESSAGE='The configured connectivity probe program is not available in the target.'
    # shellcheck disable=SC2034 # consumed by check-updates.sh to persist target reachability
    UU_CONNECTIVITY_REACHABLE=true
  elif [[ "$transport" == ssh && "$command_rc" == 255 ]]; then
    UU_CONNECTIVITY_ERROR_CODE=SSH_TRANSPORT
    UU_CONNECTIVITY_ERROR_MESSAGE='SSH transport failed while running the connectivity probe.'
    UU_CONNECTIVITY_REACHABLE=false
  elif [[ "$transport" == ssh && "$command_rc" == 124 ]]; then
    UU_CONNECTIVITY_ERROR_CODE=CONNECTIVITY_CHECK_TIMEOUT
    UU_CONNECTIVITY_ERROR_MESSAGE='The SSH connectivity probe timed out; its result is unknown.'
    [[ "$probe_started" == true ]] && UU_CONNECTIVITY_REACHABLE=true
  elif [[ "$transport" == pct && "$command_rc" == 124 ]]; then
    UU_CONNECTIVITY_ERROR_CODE=CONNECTIVITY_CHECK_TIMEOUT
    UU_CONNECTIVITY_ERROR_MESSAGE='The LXC connectivity probe timed out; its result is unknown.'
    [[ "$probe_started" == true ]] && UU_CONNECTIVITY_REACHABLE=true
  elif [[ "$transport" == qga && "$qga_class" == QGA_START_TIMEOUT ]]; then
    UU_CONNECTIVITY_ERROR_CODE=CONNECTIVITY_CHECK_TIMEOUT
    UU_CONNECTIVITY_ERROR_MESSAGE='The QEMU Guest Agent connectivity probe request timed out; its result is unknown.'
  elif [[ "$transport" == qga && "$qga_class" == QGA_TIMEOUT ]]; then
    UU_CONNECTIVITY_ERROR_CODE=CONNECTIVITY_CHECK_TIMEOUT
    UU_CONNECTIVITY_ERROR_MESSAGE='The QEMU Guest Agent connectivity probe timed out; its result is unknown.'
    # shellcheck disable=SC2034 # consumed by check-updates.sh to persist target reachability
    UU_CONNECTIVITY_REACHABLE=true
  elif [[ "$transport" == qga && ( "$qga_class" == QGA_GUEST_EXEC_STATUS || "$qga_class" == QGA_TRANSIENT ) ]]; then
    UU_CONNECTIVITY_ERROR_CODE=QGA_TRANSPORT
    UU_CONNECTIVITY_ERROR_MESSAGE='QEMU Guest Agent transport failed while retrieving the connectivity probe result.'
  elif [[ "$transport" == qga && ( "$qga_class" == QGA_GUEST_EXEC || "$qga_class" == QGA_INVALID_PID ) ]]; then
    UU_CONNECTIVITY_ERROR_CODE=QGA_GUEST_EXEC_FAILED
    UU_CONNECTIVITY_ERROR_MESSAGE='QEMU Guest Agent could not execute the connectivity probe; the available evidence does not establish whether guest-exec is unsupported or another command error occurred.'
    # shellcheck disable=SC2034 # consumed by check-updates.sh to persist target reachability
    UU_CONNECTIVITY_REACHABLE=true
  elif [[ "$transport" == qga && -n "$qga_class" ]]; then
    UU_CONNECTIVITY_ERROR_CODE=QGA_TRANSPORT
    UU_CONNECTIVITY_ERROR_MESSAGE='QEMU Guest Agent transport failed while running the connectivity probe.'
  elif [[ "$command_rc" == 124 ]]; then
    # shellcheck disable=SC2034 # consumed by the check/update transport callers
    UU_CONNECTIVITY_ERROR_CODE=CONNECTIVITY_CHECK_TIMEOUT
    # shellcheck disable=SC2034 # consumed by the check/update transport callers
    UU_CONNECTIVITY_ERROR_MESSAGE='The connectivity probe timed out; its result is unknown.'
  fi
}

# Retry one bounded, read-only guest probe once after a transient failure.
# Callers retain responsibility for validating local probe configuration before
# invoking this helper.  Keeping the retry here makes check and update paths
# use the same attempt count and delay without retrying lifecycle or mutation
# commands.
UU_RETRY_READONLY_PROBE() {
  local probe="${1:-}"
  shift || true
  [[ -n "$probe" ]] || return 1
  declare -F "$probe" >/dev/null 2>&1 || return 1
  if "$probe" "$@"; then
    return 0
  fi
  sleep 1
  "$probe" "$@"
}

# Return success when the Proxmox VM configuration enables the QEMU Guest
# Agent.  Proxmox supports both the legacy shorthand (`agent: 1`) and the
# property form (`agent: enabled=1`), with optional comma-separated settings.
# This intentionally checks configuration only; runtime readiness is still
# established by the existing qm agent/guest-exec probes.
QGA_CONFIG_ENABLED() {
  local vmid="${1:-}" agent_value primary
  [[ "$vmid" =~ ^[0-9]+$ ]] || return 1
  agent_value=$(qm config "$vmid" 2>/dev/null |
    awk -F: '$1 ~ /^[[:space:]]*agent[[:space:]]*$/ {
      value=$2
      sub(/^[[:space:]]*/, "", value)
      print value
      exit
    }') || return 1
  primary=${agent_value%%,*}
  case "$primary" in
    1|enabled=1) return 0 ;;
    *) return 1 ;;
  esac
}

# Resolve an actually configured VM lifecycle transport.  SSH follows the
# same precedence as update dispatch: an enabled Internal SSH entry overrides
# the legacy VM profile; an explicit disablement is authoritative.  This
# function only prepares transport data and never attempts a connection.
PROXMOX_GUEST_LIFECYCLE_VM_SSH_CONFIG() {
  local target="${1:-}" profile="${LOCAL_FILES:-/etc/ultimate-updater}/VMs/${1:-}" state=3
  PROXMOX_LIFECYCLE_SSH_HOST=""
  PROXMOX_LIFECYCLE_SSH_USER=root
  PROXMOX_LIFECYCLE_SSH_PORT=22
  if [[ -f "$profile" ]]; then
    PROXMOX_LIFECYCLE_SSH_HOST=$(awk -F'"' '/^IP=/ {print $2; exit}' "$profile")
    PROXMOX_LIFECYCLE_SSH_USER=$(awk -F'"' '/^USER=/ {print $2; exit}' "$profile")
    PROXMOX_LIFECYCLE_SSH_PORT=$(awk -F'"' '/^SSH_VM_PORT=/ {print $2; exit}' "$profile")
    PROXMOX_LIFECYCLE_SSH_USER="${PROXMOX_LIFECYCLE_SSH_USER:-root}"
    PROXMOX_LIFECYCLE_SSH_PORT="${PROXMOX_LIFECYCLE_SSH_PORT:-22}"
  fi
  if declare -F INTERNAL_SSH_TARGET_STATE >/dev/null 2>&1; then
    if INTERNAL_SSH_TARGET_STATE vm "$target"; then state=0; else state=$?; fi
    case "$state" in
      0)
        INTERNAL_SSH_RESOLVE_VM "$target" "$PROXMOX_LIFECYCLE_SSH_HOST" \
          "$PROXMOX_LIFECYCLE_SSH_USER" "$PROXMOX_LIFECYCLE_SSH_PORT" || return 2
        [[ "${INTERNAL_SSH_ENABLED:-true}" == true ]] || return 3
        PROXMOX_LIFECYCLE_SSH_HOST="${INTERNAL_SSH_HOST:-$PROXMOX_LIFECYCLE_SSH_HOST}"
        PROXMOX_LIFECYCLE_SSH_USER="${INTERNAL_SSH_USER:-$PROXMOX_LIFECYCLE_SSH_USER}"
        PROXMOX_LIFECYCLE_SSH_PORT="${INTERNAL_SSH_PORT:-$PROXMOX_LIFECYCLE_SSH_PORT}"
        INTERNAL_SSH_USE_IDENTITY
        ;;
      1) return 3 ;;
      2) return 2 ;;
      3) ;;
      *) return 2 ;;
    esac
  fi
  if [[ "$state" == 3 && -n "$PROXMOX_LIFECYCLE_SSH_HOST" ]]; then
    if declare -F INTERNAL_SSH_RESOLVE_VM >/dev/null 2>&1; then
      INTERNAL_SSH_RESOLVE_VM "$target" "$PROXMOX_LIFECYCLE_SSH_HOST" \
        "$PROXMOX_LIFECYCLE_SSH_USER" "$PROXMOX_LIFECYCLE_SSH_PORT" || return 2
      [[ "${INTERNAL_SSH_ENABLED:-true}" == true ]] || return 3
      PROXMOX_LIFECYCLE_SSH_HOST="${INTERNAL_SSH_HOST:-$PROXMOX_LIFECYCLE_SSH_HOST}"
      PROXMOX_LIFECYCLE_SSH_USER="${INTERNAL_SSH_USER:-$PROXMOX_LIFECYCLE_SSH_USER}"
      PROXMOX_LIFECYCLE_SSH_PORT="${INTERNAL_SSH_PORT:-$PROXMOX_LIFECYCLE_SSH_PORT}"
      INTERNAL_SSH_USE_IDENTITY
    fi
  fi
  [[ -n "$PROXMOX_LIFECYCLE_SSH_HOST" ]] || return 3
  return 0
}

PROXMOX_GUEST_LIFECYCLE_PROBE_RESULT() {
  local classification="$1" transport="$2" output="${3:-}"
  printf 'UU_GUEST_PROBE_CLASS|%s\nUU_GUEST_TRANSPORT|%s\n' "$classification" "$transport"
  if [[ "$classification" == ready ]]; then
    printf '%s\n' "$output" | awk '
      /^UU_GUEST_READY\|(systemd|linux-non-systemd|freebsd|windows)\|/ { ready=$0; next }
      { print }
      END { if (ready != "") print ready }
    '
  elif [[ -n "$output" ]]; then
    printf '%s\n' "$output"
  fi
}

PROXMOX_GUEST_LIFECYCLE_PROBE_ONE() {
  local kind="$1" target="$2" transport="$3" script="$4" windows_command="$5"
  local output="" rc=0 quoted encoded
  PROXMOX_LIFECYCLE_PROBE_CLASS=unverified
  PROXMOX_LIFECYCLE_PROBE_OUTPUT=""
  PROXMOX_LIFECYCLE_PROBE_RC=44
  if [[ "$transport" == pct ]]; then
    output=$(timeout 15 pct exec "$target" -- env UU_GUEST_LIFECYCLE_CONTAINER=true sh -c "$script" 2>&1) || rc=$?
  elif [[ "$transport" == ssh ]]; then
    if [[ "$windows_command" == true ]]; then
      encoded="$script"
      output=$(RUN_SSH_COMMAND "$PROXMOX_LIFECYCLE_SSH_HOST" "$PROXMOX_LIFECYCLE_SSH_PORT" \
        "$PROXMOX_LIFECYCLE_SSH_USER" \
        "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded" 2>&1; \
        command_rc=$?; printf '\034'; exit "$command_rc") || rc=$?
    else
      declare -F UU_SHELL_QUOTE_POSIX >/dev/null 2>&1 || { PROXMOX_LIFECYCLE_PROBE_CLASS=unverified; return 44; }
      quoted=$(UU_SHELL_QUOTE_POSIX "$script") || { PROXMOX_LIFECYCLE_PROBE_CLASS=unverified; return 44; }
      output=$(RUN_SSH_COMMAND "$PROXMOX_LIFECYCLE_SSH_HOST" "$PROXMOX_LIFECYCLE_SSH_PORT" \
        "$PROXMOX_LIFECYCLE_SSH_USER" "sh -c $quoted" 2>&1; \
        command_rc=$?; printf '\034'; exit "$command_rc") || rc=$?
    fi
    output="${output%$'\034'}"
  elif [[ "$transport" == qga ]]; then
    if ! timeout 5 qm agent "$target" ping >/dev/null 2>&1; then
      PROXMOX_LIFECYCLE_PROBE_CLASS=transport
      PROXMOX_LIFECYCLE_PROBE_RC=44
      return 44
    fi
    if [[ "$windows_command" == true ]]; then
      QEMU_GUEST_EXEC_READONLY "$target" --timeout 15 -- powershell.exe -NoLogo -NoProfile \
        -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "$script"
    else
      QEMU_GUEST_EXEC_READONLY "$target" --timeout 15 -- sh -c "$script"
    fi
    if [[ "${QEMU_EXEC_TRANSPORT_RC:-1}" != 0 ]]; then
      PROXMOX_LIFECYCLE_PROBE_CLASS=transport
      PROXMOX_LIFECYCLE_PROBE_OUTPUT="${QEMU_EXEC_OUTPUT:-QGA guest-exec transport failed}"
      PROXMOX_LIFECYCLE_PROBE_RC=44
      return 44
    fi
    output="${QEMU_EXEC_STDOUT:-}${QEMU_EXEC_STDERR:+$'\n'$QEMU_EXEC_STDERR}"
    rc="${QEMU_EXEC_EXITCODE:-1}"
  else
    return 44
  fi
  # PowerShell ends its lines with CRLF. Normalize only that line-ending pair;
  # a standalone CR inside a marker remains invalid and fails closed.
  output="${output//$'\r\n'/$'\n'}"
  PROXMOX_LIFECYCLE_PROBE_OUTPUT="$output"
  PROXMOX_LIFECYCLE_PROBE_RC=44
  if grep -q '^UU_GUEST_UNSAFE|' <<< "$output"; then
    PROXMOX_LIFECYCLE_PROBE_CLASS=unsafe
    PROXMOX_LIFECYCLE_PROBE_RC=41
    return 41
  fi
  if grep -q '^UU_GUEST_UNKNOWN|' <<< "$output"; then
    PROXMOX_LIFECYCLE_PROBE_CLASS=unverified
    return 44
  fi
  if [[ "$rc" == 0 ]] && grep -Eq '^UU_GUEST_READY\|(systemd|linux-non-systemd|freebsd|windows)\|[^[:space:]]+$' <<< "$output"; then
    PROXMOX_LIFECYCLE_PROBE_CLASS=ready
    PROXMOX_LIFECYCLE_PROBE_RC=0
    return 0
  fi
  if [[ "$transport" == ssh && ( "$rc" == 124 || "$rc" == 255 ) ]]; then
    PROXMOX_LIFECYCLE_PROBE_CLASS=transport
  elif [[ "$transport" == pct && ( "$rc" == 124 || "$rc" == 255 ) ]]; then
    PROXMOX_LIFECYCLE_PROBE_CLASS=transport
  else
    PROXMOX_LIFECYCLE_PROBE_CLASS=unverified
  fi
  return 44
}

# Shared by check and update lifecycle paths.  Alternatives are tried only
# after a positively identified transport failure; an unsafe or unknown guest
# observation and all task-guard decisions are terminal for this probe.
PROXMOX_GUEST_LIFECYCLE_PROBE() {
  local kind="${1:-}" target="${2:-}" required_transport="${3:-auto}"
  local script status is_windows=false powershell_probe encoded ssh_state=3 qga_enabled=false preference=ssh
  local -a transports=()
  local transport rc=44 classification=unverified output="" last_transport=pve
  if [[ "$required_transport" == auto:qga ]]; then
    required_transport=auto
    preference=qga
  elif [[ "$required_transport" == auto:ssh ]]; then
    required_transport=auto
  fi
  case "$kind" in lxc|vm) ;; *) PROXMOX_GUEST_LIFECYCLE_PROBE_RESULT unverified pve "UU_GUEST_UNKNOWN|target|invalid-kind"; return 44 ;; esac
  if [[ "$kind" == vm ]]; then
    status=$(qm status "$target" 2>/dev/null) || {
      PROXMOX_GUEST_LIFECYCLE_PROBE_RESULT unverified pve 'UU_GUEST_UNKNOWN|proxmox|status-unavailable'; return 44;
    }
  else
    status=$(pct status "$target" 2>/dev/null) || {
      PROXMOX_GUEST_LIFECYCLE_PROBE_RESULT unverified pve 'UU_GUEST_UNKNOWN|proxmox|status-unavailable'; return 44;
    }
  fi
  if [[ "$status" != 'status: running' ]]; then
    case "$status" in
      'status: stopped'|'status: paused'|'status: stopping'|'status: suspended')
        PROXMOX_GUEST_LIFECYCLE_PROBE_RESULT unsafe pve "UU_GUEST_UNSAFE|proxmox|$status"
        return 41
        ;;
      *)
        PROXMOX_GUEST_LIFECYCLE_PROBE_RESULT unverified pve "UU_GUEST_UNKNOWN|proxmox|${status:-status-unavailable}"
        return 44
        ;;
    esac
  fi
  script=$(PROXMOX_GUEST_LIFECYCLE_PROBE_SCRIPT) || {
    PROXMOX_GUEST_LIFECYCLE_PROBE_RESULT unverified pve 'UU_GUEST_UNKNOWN|probe|script-unavailable'; return 44;
  }
  if [[ "$kind" == lxc ]]; then
    [[ "$required_transport" == auto || "$required_transport" == pct ]] || {
      PROXMOX_GUEST_LIFECYCLE_PROBE_RESULT transport_unavailable "$required_transport" 'UU_GUEST_UNKNOWN|transport|not-applicable'; return 44;
    }
    transports=(pct)
  else
    if declare -F VM_IS_WINDOWS >/dev/null 2>&1 && VM_IS_WINDOWS "$target"; then
      is_windows=true
      powershell_probe='$ErrorActionPreference="Stop"; $os=Get-CimInstance Win32_OperatingSystem; if (-not $os) { exit 44 }; $boot=$os.LastBootUpTime.ToUniversalTime().Ticks; try { $event=Get-WinEvent -FilterHashtable @{LogName="System"; Id=1074; StartTime=$os.LastBootUpTime} -MaxEvents 1 -ErrorAction Stop } catch { if ($_.FullyQualifiedErrorId -match "NoMatchingEventsFound") { $event=$null } else { exit 44 } }; if ($event) { Write-Output "UU_GUEST_UNSAFE|windows|shutdown-requested"; exit 41 }; Write-Output "UU_GUEST_READY|windows|$boot"'
      encoded=$(printf '%s' "$powershell_probe" | python3 -c 'import base64,sys; print(base64.b64encode(sys.stdin.read().encode("utf-16le")).decode())') || {
        PROXMOX_GUEST_LIFECYCLE_PROBE_RESULT unverified pve 'UU_GUEST_UNKNOWN|windows|probe-encoding-failed'; return 44;
      }
    fi
    PROXMOX_GUEST_LIFECYCLE_VM_SSH_CONFIG "$target"
    ssh_state=$?
    case "$ssh_state" in
      0) ;;
      3) ;;
      *) PROXMOX_GUEST_LIFECYCLE_PROBE_RESULT unverified config 'UU_GUEST_UNKNOWN|ssh-config|invalid'; return 44 ;;
    esac
    if [[ "$required_transport" == auto || "$required_transport" == qga ]]; then
      if QGA_CONFIG_ENABLED "$target"; then qga_enabled=true; fi
    fi
    if [[ "$preference" == qga ]]; then
      [[ "$qga_enabled" == true ]] && transports+=(qga)
      [[ ( "$required_transport" == auto || "$required_transport" == ssh ) && "$ssh_state" == 0 ]] && transports+=(ssh)
    else
      [[ ( "$required_transport" == auto || "$required_transport" == ssh ) && "$ssh_state" == 0 ]] && transports+=(ssh)
      [[ "$qga_enabled" == true ]] && transports+=(qga)
    fi
    if [[ "$required_transport" != auto && ${#transports[@]} -eq 0 ]]; then
      PROXMOX_GUEST_LIFECYCLE_PROBE_RESULT transport_unavailable "$required_transport" 'UU_GUEST_UNKNOWN|transport|not-configured'; return 44
    fi
  fi
  if [[ ${#transports[@]} -eq 0 ]]; then
    PROXMOX_GUEST_LIFECYCLE_PROBE_RESULT transport_unavailable none 'UU_GUEST_UNKNOWN|transport|no-configured-lifecycle-transport'
    return 44
  fi
  for transport in "${transports[@]}"; do
    last_transport="$transport"
    if [[ "$transport" == ssh && "$is_windows" == true ]]; then
      PROXMOX_GUEST_LIFECYCLE_PROBE_ONE "$kind" "$target" "$transport" "$encoded" true || rc=$?
    elif [[ "$transport" == qga && "$is_windows" == true ]]; then
      PROXMOX_GUEST_LIFECYCLE_PROBE_ONE "$kind" "$target" "$transport" "$encoded" true || rc=$?
    else
      PROXMOX_GUEST_LIFECYCLE_PROBE_ONE "$kind" "$target" "$transport" "$script" false || rc=$?
    fi
    classification="$PROXMOX_LIFECYCLE_PROBE_CLASS"
    output="$PROXMOX_LIFECYCLE_PROBE_OUTPUT"
    if [[ "$classification" == ready ]]; then
      PROXMOX_GUEST_LIFECYCLE_PROBE_RESULT ready "$transport" "$output"
      return 0
    fi
    if [[ "$classification" != transport ]]; then
      PROXMOX_GUEST_LIFECYCLE_PROBE_RESULT "$classification" "$transport" "$output"
      return "$PROXMOX_LIFECYCLE_PROBE_RC"
    fi
  done
  PROXMOX_GUEST_LIFECYCLE_PROBE_RESULT transport_unavailable "$last_transport" "$output"
  return 44
}

RUN_LOCAL_COMMAND() {
  "$@"
}

RUN_PCT_COMMAND() {
  local target_id="$1"
  shift
  timeout "${UU_CHECK_PCT_COMMAND_TIMEOUT:-120}" pct exec "$target_id" -- "$@"
}

RUN_SSH_COMMAND() {
  local host="$1" port="$2" user="$3"
  shift 3
  local identity_file="${RUN_SSH_IDENTITY_FILE:-}"
  local -a ssh_options=(-q -o BatchMode=yes -o ConnectTimeout=5)
  if [[ -n "$identity_file" ]]; then
    ssh_options+=(-o IdentitiesOnly=yes -i "$identity_file")
  fi
  timeout "${UU_SSH_COMMAND_TIMEOUT:-120}" ssh "${ssh_options[@]}" -p "$port" "$user@$host" "$@"
}

# Read-only guest-side lifecycle probe used before package mutation. Its
# operation-local boot identity also prevents a later restore from overriding
# a guest reboot or other lifecycle transition.
PROXMOX_GUEST_LIFECYCLE_PROBE_SCRIPT() {
  cat <<'UU_GUEST_LIFECYCLE_PROBE'
set -u
guest_boot_marker() {
  if [ "${UU_GUEST_LIFECYCLE_CONTAINER:-false}" = true ]; then
    # LXC containers share the host kernel boot_id. PID 1's starttime is
    # scoped to the container's init process and changes when that container
    # is restarted, even when the Proxmox host never reboots.
    marker=$(awk '{ sub(/^.*\) /, ""); print $20 }' /proc/1/stat 2>/dev/null) || return 1
    case "$marker" in ''|*[!0-9]*) return 1 ;; esac
  else
    marker=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null) || return 1
    [ -n "$marker" ] || return 1
  fi
  printf '%s' "$marker"
}
if [ -d /run/systemd/system ]; then
  command -v systemctl >/dev/null 2>&1 || exit 44
  state=$(systemctl is-system-running 2>&1) || :
  case "$state" in
    running|degraded) ;;
    starting|initializing) printf 'UU_GUEST_UNKNOWN|systemd|%s\n' "$state"; exit 44 ;;
    *) printf 'UU_GUEST_UNSAFE|systemd|%s\n' "$state"; exit 41 ;;
  esac
  for unit in halt.target shutdown.target poweroff.target reboot.target; do
    active=$(systemctl is-active "$unit" 2>/dev/null) || active=inactive
    if [ "$active" = active ]; then printf 'UU_GUEST_UNSAFE|systemd|%s-active\n' "$unit"; exit 41; fi
  done
  jobs=$(systemctl list-jobs --no-legend --no-pager 2>&1) || {
    printf 'UU_GUEST_UNKNOWN|systemd|list-jobs-failed\n'; exit 44;
  }
  if printf '%s\n' "$jobs" | grep -Eq '(^|[[:space:]])(halt|shutdown|poweroff|reboot)\.target([[:space:]]|$)'; then
    printf 'UU_GUEST_UNSAFE|systemd|lifecycle-job-pending\n'; exit 41
  fi
  boot=$(guest_boot_marker) || exit 44
  printf 'UU_GUEST_READY|systemd|%s\n' "$boot"
  exit 0
fi
os=$(uname -s 2>/dev/null) || exit 44
case "$os" in
  Linux)
    kill -0 1 2>/dev/null || exit 41
    [ ! -e /run/nologin ] && [ ! -e /etc/nologin ] || {
      printf 'UU_GUEST_UNSAFE|linux-non-systemd|nologin-present\n'; exit 41;
    }
    processes=$(ps -o comm= 2>/dev/null) || {
      printf 'UU_GUEST_UNKNOWN|linux-non-systemd|process-state-unavailable\n'; exit 44;
    }
    if printf '%s\n' "$processes" | grep -Eq '^(shutdown|poweroff|reboot|halt)$'; then
      printf 'UU_GUEST_UNSAFE|linux-non-systemd|shutdown-process\n'; exit 41
    fi
    boot=$(guest_boot_marker) || exit 44
    printf 'UU_GUEST_READY|linux-non-systemd|%s\n' "$boot"
    ;;
  FreeBSD)
    kill -0 1 2>/dev/null || exit 41
    command -v sysctl >/dev/null 2>&1 || exit 44
    boot=$(sysctl -n kern.boottime 2>/dev/null | tr -d '[:space:]') || exit 44
    [ -n "$boot" ] || exit 44
    [ ! -e /var/run/nologin ] || { printf 'UU_GUEST_UNSAFE|freebsd|nologin-present\n'; exit 41; }
    processes=$(ps -axo comm 2>/dev/null) || {
      printf 'UU_GUEST_UNKNOWN|freebsd|process-state-unavailable\n'; exit 44;
    }
    if printf '%s\n' "$processes" | grep -Eq '(^|/)(shutdown|poweroff|reboot|halt)$'; then
      printf 'UU_GUEST_UNSAFE|freebsd|shutdown-process\n'; exit 41
    fi
    printf 'UU_GUEST_READY|freebsd|%s\n' "$boot"
    ;;
  *) printf 'UU_GUEST_UNKNOWN|unsupported-os|%s\n' "$os"; exit 44 ;;
esac
UU_GUEST_LIFECYCLE_PROBE
}

# Use the same bounded startup wait for update and check lifecycle probes.
# Unsafe lifecycle states are terminal immediately; only an unverified probe
# (including transient QGA/guest-agent timeouts) is retried.
PROXMOX_GUEST_WAIT_READY() {
  local probe_function="$1" kind="$2" target="$3" required_transport="${4:-auto}"
  local max_attempts=90 attempt=1 rc=0 output=""
  while (( attempt <= max_attempts )); do
    if output=$("$probe_function" "$kind" "$target" "$required_transport"); then
      printf '%s\n' "$output"
      return 0
    else
      rc=$?
    fi
    [[ "$rc" == 41 ]] && { [[ -z "$output" ]] || printf '%s\n' "$output"; return 41; }
    if [[ "$rc" != 44 || "$attempt" -eq "$max_attempts" ]]; then
      [[ -z "$output" ]] || printf '%s\n' "$output"
      return "$rc"
    fi
    sleep 2
    attempt=$((attempt + 1))
  done
  return 44
}

REFRESH_APT_PACKAGE_LISTS() {
  local refresh_output refresh_rc
  refresh_output=$(RUN_LOCAL_COMMAND timeout "${UU_CHECK_APT_UPDATE_TIMEOUT:-120}" \
    env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 update -y 2>&1)
  refresh_rc=$?
  if [[ "$refresh_rc" -ne 0 ]]; then
    SECURITY_APT_UPDATES=null
    NORMAL_APT_UPDATES=null
    APT_COUNTS_TOTAL=null
    printf 'UU_PACKAGE_CHECK_FAILURE phase=apt-index-refresh exit_code=%s\n' "$refresh_rc" >&2
    [[ -z "$refresh_output" ]] || printf '%s\n' "$refresh_output" >&2
    return "$refresh_rc"
  fi
  [[ "${DEBUG:-false}" == true && -n "$refresh_output" ]] &&
    printf '%s\n' "$refresh_output"
  return 0
}

READ_APT_UPDATE_COUNTS() {
  local script="${APT_COUNT_SHELL_SCRIPT:-${LOCAL_FILES:-/etc/ultimate-updater}/apt-count.sh}"
  local python_script="${APT_COUNT_SCRIPT:-${LOCAL_FILES:-/etc/ultimate-updater}/apt-count.py}"
  local result command_rc
  APT_CHECK_FAILURE_REASON=""
  APT_CHECK_FAILURE_RC=0
  if REFRESH_APT_PACKAGE_LISTS; then
    :
  else
    command_rc=$?
    APT_CHECK_FAILURE_REASON=APT_REFRESH_FAILED
    APT_CHECK_FAILURE_RC=$command_rc
    return "$command_rc"
  fi
  if [[ ! -f "$script" ]]; then
    if result=$(UU_PACKAGE_DETAILS=1 UU_INCLUDE_PHASED_UPDATES="${INCLUDE_PHASED_UPDATES:-false}" python3 "$python_script"); then
      :
    else
      command_rc=$?
      SECURITY_APT_UPDATES=null
      NORMAL_APT_UPDATES=null
      APT_COUNTS_TOTAL=null
      APT_CHECK_FAILURE_REASON=APT_COUNT_HELPER_FAILED
      APT_CHECK_FAILURE_RC=$command_rc
      return "$command_rc"
    fi
  else
    if result=$(UU_PACKAGE_DETAILS=1 UU_INCLUDE_PHASED_UPDATES="${INCLUDE_PHASED_UPDATES:-false}" APT_COUNT_PYTHON_SCRIPT="$python_script" sh "$script"); then
      :
    else
      command_rc=$?
      SECURITY_APT_UPDATES=null
      NORMAL_APT_UPDATES=null
      APT_COUNTS_TOTAL=null
      APT_CHECK_FAILURE_REASON=APT_COUNT_HELPER_FAILED
      APT_CHECK_FAILURE_RC=$command_rc
      return "$command_rc"
    fi
  fi
  if [[ -z "$result" ]]; then
    SECURITY_APT_UPDATES=null
    NORMAL_APT_UPDATES=null
    APT_COUNTS_TOTAL=null
    # shellcheck disable=SC2034 # Consumed by CHECK_HOST_ITSELF in check-updates.sh.
    APT_CHECK_FAILURE_REASON=APT_COUNT_OUTPUT_INVALID
    # shellcheck disable=SC2034 # Consumed by CHECK_HOST_ITSELF in check-updates.sh.
    APT_CHECK_FAILURE_RC=65
    return 65
  fi
  if PARSE_APT_UPDATE_COUNTS "$result"; then
    return 0
  else
    command_rc=$?
    # shellcheck disable=SC2034 # Consumed by CHECK_HOST_ITSELF in check-updates.sh.
    APT_CHECK_FAILURE_REASON=APT_COUNT_OUTPUT_INVALID
    # shellcheck disable=SC2034 # Consumed by CHECK_HOST_ITSELF in check-updates.sh.
    APT_CHECK_FAILURE_RC=$command_rc
    return "$command_rc"
  fi
}

PARSE_APT_UPDATE_COUNTS() {
  local result="$1" total normal security known details
  IFS='|' read -r _ total normal security known details _ <<<"$result"
  if [[ ! "$total" =~ ^[0-9]+$ || ! "$normal" =~ ^[0-9]+$ ||
    ! "$security" =~ ^[0-9]+$ || "$known" != true ]]; then
    SECURITY_APT_UPDATES=null
    NORMAL_APT_UPDATES=null
    APT_COUNTS_TOTAL=null
    return 1
  fi
  # shellcheck disable=SC2034
  APT_COUNTS_TOTAL="$total"
  # shellcheck disable=SC2034
  NORMAL_APT_UPDATES="$normal"
  # shellcheck disable=SC2034
  SECURITY_APT_UPDATES="$security"
  PARSE_PACKAGE_DETAILS "$details" "$total"
  [[ $((normal + security)) -eq $total ]]
}

PARSE_PACKAGE_DETAILS() {
  local encoded="${1:-}" total="${2:-}" normalized
  PACKAGE_DETAILS_JSON=""
  if [[ "$total" == 0 ]]; then
    PACKAGE_DETAILS_JSON='[]'
  fi
  [[ -n "$encoded" ]] || return 0
  normalized=$(printf '%s' "$encoded" | python3 -c '
import base64
import json
import sys

try:
    total = int(sys.argv[1])
    raw = base64.b64decode(sys.stdin.buffer.read().strip(), validate=True)
    items = json.loads(raw.decode("utf-8"))
    if not isinstance(items, list) or len(items) != total or len(items) > 10000:
        raise ValueError("package detail count mismatch")
    normalized = []
    for item in items:
        if not isinstance(item, dict) or set(item) != {"name", "old_version", "new_version"}:
            raise ValueError("invalid package detail object")
        values = {key: item[key] for key in ("name", "old_version", "new_version")}
        if any(not isinstance(value, str) or not value or len(value) > 512 or
               any(ord(char) < 32 for char in value) for value in values.values()):
            raise ValueError("invalid package detail value")
        normalized.append(values)
    print(json.dumps(normalized, ensure_ascii=False, separators=(",", ":")))
except (ValueError, TypeError, UnicodeError, json.JSONDecodeError, base64.binascii.Error):
    raise SystemExit(1)
' "$total" 2>/dev/null) || return 0
  # shellcheck disable=SC2034  # consumed by the caller after parsing
  PACKAGE_DETAILS_JSON="$normalized"
}

APT_COUNT_REMOTE_COMMAND() {
  local shell_script="${APT_COUNT_SHELL_SCRIPT:-${LOCAL_FILES:-/etc/ultimate-updater}/apt-count.sh}"
  local python_script="${APT_COUNT_SCRIPT:-${LOCAL_FILES:-/etc/ultimate-updater}/apt-count.py}"
  local shell_encoded python_encoded refresh_command count_command phased_flag=false
  [[ "${INCLUDE_PHASED_UPDATES:-}" == true ]] && phased_flag=true
  if [[ "${UU_APT_COUNT_SKIP_REFRESH:-false}" == true ]]; then
    refresh_command=':'
  else
    # APT metadata refresh needs write access to /var/lib/apt/lists.  Keep
    # non-root SSH users fail-closed unless their existing non-interactive
    # sudo policy explicitly permits apt-get update.
    # shellcheck disable=SC2016  # intentionally defer expansion to the remote shell
    refresh_command='if [ "$(id -u)" -eq 0 ]; then if refresh_output=$(timeout 120 env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 update -y 2>&1); then refresh_rc=0; else refresh_rc=$?; fi; elif command -v sudo >/dev/null 2>&1; then if refresh_output=$(timeout 120 sudo -n env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 update -y 2>&1); then refresh_rc=0; else refresh_rc=$?; fi; else refresh_rc=126; refresh_output="non-root check requires non-interactive sudo for apt-get update"; fi; if [ "$refresh_rc" -ne 0 ]; then printf "UU_PACKAGE_CHECK_FAILURE phase=apt-index-refresh rc=%s\\n%s\\n" "$refresh_rc" "$refresh_output" >&2; exit "$refresh_rc"; fi'
  fi
  if [[ ! -f "$shell_script" ]]; then
    python_encoded=$(base64 -w0 "$python_script") || return 1
    count_command=$(printf 'UU_PACKAGE_DETAILS=1 UU_INCLUDE_PHASED_UPDATES=%q python3 -c %q' \
      "$phased_flag" "import base64;exec(base64.b64decode('$python_encoded'))") || return 1
    printf '%s && { if bash -c %q; then :; else count_rc=$?; printf "UU_PACKAGE_CHECK_FAILURE phase=package-count rc=%%s\\n" "$count_rc" >&2; exit "$count_rc"; fi; }' \
      "$refresh_command" "$count_command"
    return 0
  fi
  shell_encoded=$(base64 -w0 "$shell_script") || return 1
  python_encoded=$(base64 -w0 "$python_script") || return 1
  count_command=$(printf 'printf %%s %q | base64 -d | UU_PACKAGE_DETAILS=1 UU_INCLUDE_PHASED_UPDATES=%q APT_COUNT_PYTHON_B64=%q sh -s' \
    "$shell_encoded" "$phased_flag" "$python_encoded") || return 1
  printf '%s && { if bash -c %q; then :; else count_rc=$?; printf "UU_PACKAGE_CHECK_FAILURE phase=package-count rc=%%s\\n" "$count_rc" >&2; exit "$count_rc"; fi; }' \
    "$refresh_command" "$count_command"
}

READ_RPM_UPDATE_COUNTS() {
  local script="${RPM_COUNT_SCRIPT:-${LOCAL_FILES:-/etc/ultimate-updater}/rpm-count.py}"
  local result
  result=$(UU_PACKAGE_DETAILS=1 python3 "$script") || {
    RPM_COUNTS_TOTAL=null
    RPM_SECURITY_UPDATES=null
    RPM_NORMAL_UPDATES=null
    return 1
  }
  PARSE_RPM_UPDATE_COUNTS "$result"
}

PARSE_RPM_UPDATE_COUNTS() {
  local result="$1" marker status total normal security known details
  IFS='|' read -r marker status total normal security known details _ <<<"$result"
  if [[ "$marker" != UU_RPM_COUNTS || "$status" != ok ||
    ! "$total" =~ ^[0-9]+$ || "$normal" != null || "$security" != null ||
    "$known" != false ]]; then
    RPM_COUNTS_TOTAL=null
    RPM_SECURITY_UPDATES=null
    RPM_NORMAL_UPDATES=null
    return 1
  fi
  # shellcheck disable=SC2034
  RPM_COUNTS_TOTAL="$total"
  # shellcheck disable=SC2034
  RPM_SECURITY_UPDATES=null
  # shellcheck disable=SC2034
  RPM_NORMAL_UPDATES=null
  PARSE_PACKAGE_DETAILS "$details" "$total"
}

RPM_COUNT_REMOTE_COMMAND() {
  local script="${RPM_COUNT_SCRIPT:-${LOCAL_FILES:-/etc/ultimate-updater}/rpm-count.py}"
  local encoded
  encoded=$(base64 -w0 "$script") || return 1
  printf 'python3 -c %q' "import base64;exec(base64.b64decode('$encoded'))"
}

PARSE_PACKAGE_UPDATE_COUNTS() {
  local result="$1" marker status manager total normal security known details
  IFS='|' read -r marker status manager total normal security known details _ <<<"$result"
  if [[ "$marker" != UU_PACKAGE_COUNTS || "$status" != ok ||
    ! "$total" =~ ^[0-9]+$ || "$normal" != null || "$security" != null ||
    "$known" != false ]]; then
    PACKAGE_COUNTS_TOTAL=null
    PACKAGE_NORMAL_UPDATES=null
    PACKAGE_SECURITY_UPDATES=null
    return 1
  fi
  # shellcheck disable=SC2034
  PACKAGE_COUNTS_TOTAL="$total"
  # shellcheck disable=SC2034
  PACKAGE_NORMAL_UPDATES=null
  # shellcheck disable=SC2034
  PACKAGE_SECURITY_UPDATES=null
  PARSE_PACKAGE_DETAILS "$details" "$total"
}

PACKAGE_COUNT_REMOTE_COMMAND() {
  local manager="$1" script="${PACKAGE_COUNT_SCRIPT:-${LOCAL_FILES:-/etc/ultimate-updater}/package-count.sh}"
  local encoded
  encoded=$(base64 -w0 "$script") || return 1
  printf 'printf %%s %q | base64 -d | sh -s -- %q' "$encoded" "$manager"
}

CLASSIFY_SSH_EXIT() {
  case "$1" in
    0) printf 'SSH_OK' ;;
    124) printf 'SSH_TIMEOUT' ;;
    255) printf 'SSH_CONNECTION_FAILED' ;;
    *) printf 'REMOTE_COMMAND_FAILED' ;;
  esac
}

# Return success only for the known, non-actionable task metadata emitted by
# Proxmox clients.  Keep error-like task lines visible even when they share a
# task-description prefix, so a failed operation still has a useful cause.
PROXMOX_TASK_OUTPUT_IS_NOISE() {
  local line="${1:-}" lowered
  lowered=${line,,}
  case "$lowered" in
    *error*|*failed*|*failure*|*warning*|*warn*|*cannot*|*"could not"*|*unable*|*denied*|*invalid*|*timeout*|*permission*|*"no such"*|*"not found"*|*refused*|*enoent*|*eacces*|*eio*|*"broken pipe"*|*"not supported"*|*"not available"*)
      return 1
      ;;
  esac
  case "$line" in
    '<root@pam> starting task UPID:'*)
      return 0
      ;;
  esac
  [[ "$line" =~ ^\<root@pam\>[[:space:]]end[[:space:]]task[[:space:]]UPID:.*:[[:space:]]OK$ ]] && return 0
  [[ "$line" =~ ^\<root@pam\>[[:space:]](snapshot|delete[[:space:]]snapshot)[[:space:]](container|VM)[[:space:]][0-9]+:[[:space:]]Update_[A-Za-z0-9_.-]+$ ]] && return 0
  [[ "$line" =~ ^push_file[[:space:]]+[^[:space:]:]+$ ]] && return 0
  [[ "$line" =~ ^(starting|shutdown)[[:space:]](CT|VM)[[:space:]][^:]+:[[:space:]]UPID: ]] && return 0
  [[ "$line" =~ ^(start|stop|resume|suspend)[[:space:]]VM[[:space:]][^:]+:[[:space:]]UPID: ]] && return 0
  [[ "$line" =~ ^VM[[:space:]][0-9]+[[:space:]]started[[:space:]]with[[:space:]]PID[[:space:]][0-9]+[[:space:]]using[[:space:]] ]] && return 0
  return 1
}

# Filter complete lines as they arrive.  This keeps vzdump's useful progress
# visible without buffering the command or hiding real errors.  The caller
# still receives the Proxmox command's original exit status, not the filter's.
PROXMOX_FILTER_TASK_OUTPUT() {
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    PROXMOX_TASK_OUTPUT_IS_NOISE "$line" && continue
    printf '%s\n' "$line" || return 1
  done
}

# Re-resolve the canonical owner immediately before a task-producing Proxmox
# command. This is a per-target preflight: an external migration between an
# earlier selection and this operation must not send a lifecycle/snapshot/
# backup task to the former owner.
PROXMOX_TASK_VERIFY_CURRENT_OWNER() {
  local kind="$1" target="$2" expected_owner current_kind current_owner
  expected_owner="${UU_PROXMOX_TASK_OWNER_NODE:-${CLUSTER_TARGET_NODE:-}}"
  PROXMOX_TASK_LAST_DIAGNOSTIC="cluster_owner_unverified"
  declare -F cluster_target_resolve >/dev/null 2>&1 || return 46
  cluster_target_resolve "$target" || return 46
  current_kind="$CLUSTER_TARGET_KIND"
  [[ "$current_kind" != container ]] || current_kind=lxc
  current_owner="$CLUSTER_TARGET_NODE"
  [[ "$kind" == guest ]] && kind="$current_kind"
  [[ "$kind" == "$current_kind" ]] || {
    PROXMOX_TASK_LAST_DIAGNOSTIC="guest_type_changed"
    return 46
  }
  if [[ -n "$expected_owner" && "$expected_owner" != "$current_owner" ]]; then
    PROXMOX_TASK_LAST_DIAGNOSTIC="current_owner_changed"
    return 46
  fi
  if declare -F cluster_target_owner_ready >/dev/null 2>&1 &&
    ! cluster_target_owner_ready "$target" "$current_kind" "$current_owner"; then
    PROXMOX_TASK_LAST_DIAGNOSTIC="${CLUSTER_TARGET_OWNER_DIAGNOSTIC:-owner_not_ready}"
    return 46
  fi
  PROXMOX_TASK_KIND="$current_kind"
  PROXMOX_TASK_OWNER_NODE="$current_owner"
  return 0
}

RUN_PROXMOX_COMMAND() {
  local command_rc filter_rc task_rc upid_file="" task_required=false
  local task_kind="" task_target="" debug="${DEBUG:-false}"
  local -a pipeline_rc=()
  if ! PROXMOX_GUEST_TEMPLATE_GUARD_COMMAND "$@"; then
    PROXMOX_TASK_LAST_STATE=guest_template_guard_blocked
    return 46
  fi
  PROXMOX_TASK_CONTEXT "$@" || true
  task_required="${PROXMOX_TASK_REQUIRED:-false}"
  task_kind="${PROXMOX_TASK_KIND:-}"
  task_target="${PROXMOX_TASK_TARGET:-}"
  PROXMOX_TASK_OWNER_NODE=""
  if [[ "$task_required" == true ]] &&
    { [[ -n "${UU_CLUSTER_RESOURCES_JSON:-}" ]] || command -v pvesh >/dev/null 2>&1 ||
      [[ -r /etc/pve/corosync.conf ]]; }; then
    if ! PROXMOX_TASK_VERIFY_CURRENT_OWNER "$task_kind" "$task_target"; then
      PROXMOX_TASK_LAST_STATE=owner_reconciliation_unverified
      printf 'PROXMOX_TASK_SYNC target=%s:%s result=blocked reason=%s\n' \
        "$task_kind" "$task_target" "${PROXMOX_TASK_LAST_DIAGNOSTIC:-owner_unverified}" >&2
      return 46
    fi
    task_kind="$PROXMOX_TASK_KIND"
  fi
  if [[ "$task_required" == true ]]; then
    if ! PROXMOX_TASK_GUARD_PREPARE "$task_kind" "$task_target" "${PROXMOX_TASK_VERB:-unknown}"; then
      PROXMOX_TASK_LAST_STATE=blocked_by_persistent_task_guard
      PROXMOX_TASK_LAST_DIAGNOSTIC="persistent Proxmox task guard could not be acquired"
      printf 'PROXMOX_TASK_SYNC target=%s:%s result=blocked reason=persistent_task_guard\n' \
        "$task_kind" "$task_target" >&2
      return 125
    fi
    if PROXMOX_TASK_TARGET_UNVERIFIED "$task_kind" "$task_target"; then
      PROXMOX_TASK_LAST_STATE=blocked_after_unverified_task
      PROXMOX_TASK_LAST_DIAGNOSTIC="${PROXMOX_TASK_UNVERIFIED_TARGETS[$task_kind:$task_target]}"
      printf 'PROXMOX_TASK_SYNC target=%s:%s result=blocked reason=previous_task_unverified\n' \
        "$task_kind" "$task_target" >&2
      return 125
    fi
    if ! PROXMOX_TASK_NEW_TEMP_FILE; then
      PROXMOX_TASK_MARK_UNVERIFIED "$task_kind" "$task_target" task_capture_unavailable
      printf 'PROXMOX_TASK_SYNC target=%s:%s result=unverified reason=task_capture_unavailable\n' \
        "$task_kind" "$task_target" >&2
      return 1
    fi
    upid_file="$PROXMOX_TASK_TEMP_FILE_PATH"
    "$@" 2>&1 | PROXMOX_TASK_STREAM_FILTER "$upid_file" "$debug"
    pipeline_rc=("${PIPESTATUS[@]}")
    command_rc="${pipeline_rc[0]:-1}"
    filter_rc="${pipeline_rc[1]:-1}"
    if [[ "$filter_rc" -ne 0 ]]; then
      PROXMOX_TASK_MARK_UNVERIFIED "$task_kind" "$task_target" task_output_capture_failed
          # shellcheck disable=SC2034 # Callers use this state to fail closed.
      PROXMOX_TASK_LAST_STATE=unverified
      PROXMOX_TASK_LAST_DIAGNOSTIC=task_output_capture_failed
      printf 'PROXMOX_TASK_SYNC target=%s:%s result=unverified reason=task_output_capture_failed\n' \
        "$task_kind" "$task_target" >&2
      task_rc=1
    else
      PROXMOX_TASK_WAIT "$task_kind" "$task_target" "$upid_file" "$command_rc"
      task_rc=$?
    fi
    PROXMOX_TASK_REMOVE_TEMP_FILE "$upid_file" || true
    return "$task_rc"
  fi
  if [[ "$debug" == true ]]; then
    "$@"
    return $?
  fi
  "$@" 2>&1 | PROXMOX_FILTER_TASK_OUTPUT
  pipeline_rc=("${PIPESTATUS[@]}")
  return "${pipeline_rc[0]:-1}"
}

RUN_PROXMOX_CAPTURE() {
  local rc task_rc upid_file="" line task_required=false task_kind="" task_target=""
  if ! PROXMOX_GUEST_TEMPLATE_GUARD_COMMAND "$@"; then
    PROXMOX_TASK_LAST_STATE=guest_template_guard_blocked
    PROXMOX_CAPTURE_OUTPUT="${PROXMOX_TASK_LAST_DIAGNOSTIC:-guest_template_guard_blocked}"
    return 46
  fi
  PROXMOX_TASK_CONTEXT "$@" || true
  task_required="${PROXMOX_TASK_REQUIRED:-false}"
  task_kind="${PROXMOX_TASK_KIND:-}"
  task_target="${PROXMOX_TASK_TARGET:-}"
  if [[ "$task_required" == true ]]; then
    if ! PROXMOX_TASK_GUARD_PREPARE "$task_kind" "$task_target" "${PROXMOX_TASK_VERB:-unknown}"; then
      PROXMOX_CAPTURE_OUTPUT='Persistent Proxmox task guard could not be acquired'
      PROXMOX_TASK_LAST_STATE=blocked_by_persistent_task_guard
      PROXMOX_TASK_LAST_DIAGNOSTIC="$PROXMOX_CAPTURE_OUTPUT"
      printf 'PROXMOX_TASK_SYNC target=%s:%s result=blocked reason=persistent_task_guard\n' \
        "$task_kind" "$task_target" >&2
      return 125
    fi
  fi
  PROXMOX_CAPTURE_OUTPUT=$("$@" 2>&1)
  rc=$?
  if [[ "$task_required" == true ]]; then
    if PROXMOX_TASK_TARGET_UNVERIFIED "$task_kind" "$task_target"; then
      PROXMOX_TASK_LAST_STATE=blocked_after_unverified_task
      PROXMOX_TASK_LAST_DIAGNOSTIC="${PROXMOX_TASK_UNVERIFIED_TARGETS[$task_kind:$task_target]}"
      PROXMOX_CAPTURE_OUTPUT+=$'\nPROXMOX_TASK_SYNC result=blocked reason=previous_task_unverified'
      return 125
    fi
    if ! PROXMOX_TASK_NEW_TEMP_FILE; then
      PROXMOX_TASK_MARK_UNVERIFIED "$task_kind" "$task_target" task_capture_unavailable
      PROXMOX_TASK_LAST_STATE=unverified
      PROXMOX_TASK_LAST_DIAGNOSTIC=task_capture_unavailable
      return 1
    fi
    upid_file="$PROXMOX_TASK_TEMP_FILE_PATH"
    while IFS= read -r line || [[ -n "$line" ]]; do
      if PROXMOX_TASK_EXTRACT_UPID "$line"; then
        printf '%s\n' "$PROXMOX_TASK_EXTRACTED_UPID" >> "$upid_file" || {
          PROXMOX_TASK_MARK_UNVERIFIED "$task_kind" "$task_target" task_output_capture_failed
          # shellcheck disable=SC2034 # Callers use this state to fail closed.
          PROXMOX_TASK_LAST_STATE=unverified
          PROXMOX_TASK_LAST_DIAGNOSTIC=task_output_capture_failed
          PROXMOX_TASK_REMOVE_TEMP_FILE "$upid_file" || true
          return 1
        }
        if [[ "${PROXMOX_TASK_EXTRACTED_NODE,,}" != "${PROXMOX_TASK_GUARD_OWNER_NODE,,}" ]]; then
          PROXMOX_TASK_GUARD_WRITE "${PROXMOX_TASK_GUARD_TARGET_KIND:-$task_kind}" "$task_target" "${PROXMOX_TASK_VERB:-unknown}" \
            submission-unknown "$PROXMOX_TASK_EXTRACTED_UPID" owner_node_mismatch || true
          PROXMOX_TASK_MARK_UNVERIFIED "$task_kind" "$task_target" task_owner_node_mismatch
          # shellcheck disable=SC2034 # Read by task-runner diagnostics after a rejected remote UPID.
          PROXMOX_TASK_LAST_STATE=unverified
          PROXMOX_TASK_LAST_DIAGNOSTIC=task_owner_node_mismatch
          PROXMOX_TASK_REMOVE_TEMP_FILE "$upid_file" || true
          return 1
        fi
        PROXMOX_TASK_GUARD_WRITE "${PROXMOX_TASK_GUARD_TARGET_KIND:-$task_kind}" "$task_target" "${PROXMOX_TASK_VERB:-unknown}" \
          task-running "$PROXMOX_TASK_EXTRACTED_UPID" "" || return 1
      fi
    done <<< "$PROXMOX_CAPTURE_OUTPUT"
    PROXMOX_TASK_WAIT "$task_kind" "$task_target" "$upid_file" "$rc" "$PROXMOX_CAPTURE_OUTPUT"
    task_rc=$?
    PROXMOX_TASK_REMOVE_TEMP_FILE "$upid_file" || true
    rc="$task_rc"
  fi
  if [[ "${DEBUG:-false}" == true && -n "$PROXMOX_CAPTURE_OUTPUT" ]]; then
    printf '%s\n' "$PROXMOX_CAPTURE_OUTPUT"
  fi
  return "$rc"
}
