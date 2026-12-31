#!/bin/bash

# Session-independent execution boundary for the existing updater.
# Only the fixed "run" action is executed by systemd; target validation and
# update policy remain in the regular CLI/updater scripts.

set -o pipefail

JOB_STATE_DIR="${UU_JOB_STATE_DIR:-/var/lib/ultimate-updater/jobs}"
REMOTE_REF_DIR="$JOB_STATE_DIR/remote"
JOB_PREFIX="ultimate-updater-update-"
CHECK_PREFIX="ultimate-updater-check-"
REBOOT_PREFIX="ultimate-updater-reboot-"
CHECK_WARNING_RC="${UU_CHECK_WARNING_RC:-10}"
UPDATE_WARNING_RC="${UU_UPDATE_WARNING_RC:-10}"
UPDATE_UNSUPPORTED_RC="${UU_UPDATE_UNSUPPORTED_RC:-21}"
MAX_COMPLETED_JOBS="${UU_MAX_COMPLETED_JOBS:-50}"
CHECK_SCRIPT="${UU_CHECK_SCRIPT:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/check-updates.sh}"
CHECK_CLI="${UU_CHECK_CLI:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/ultimate-updater}"
STATUS_MODEL_SCRIPT="${UU_STATUS_MODEL_SCRIPT:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/status-model.sh}"
STATUS_MODEL_FILE="${UU_STATUS_MODEL_FILE:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/status.json}"
UPDATE_CONFIG_FILE="${UU_UPDATE_CONFIG_FILE:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/update.conf}"
LOCAL_FILES="${LOCAL_FILES:-${UU_LOCAL_FILES:-/etc/ultimate-updater}}"
CLUSTER_TARGET_FILE="${UU_CLUSTER_TARGET_FILE:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/cluster-target.sh}"
INTERACTIVE_RUNTIME_DIR="${UU_INTERACTIVE_RUNTIME_DIR:-/run/ultimate-updater/jobs}"
PTY_BRIDGE="${UU_PTY_BRIDGE:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/job-pty-bridge.py}"
REMOTE_JOB_STATE_DIR="${UU_REMOTE_JOB_STATE_DIR:-/var/lib/ultimate-updater/jobs}"
RUNNER_PATH=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/$(basename -- "$0")
SYSTEMD_LOG_FILTER_ARGS=()
REMOTE_REF_LOCK_ACTIVE_UNIT=""
REMOTE_REF_LOCK_ACTIVE_REF=""
PROXMOX_OUTPUT_RUNTIME="${UU_TARGET_RUNTIME_FILE:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/target-runtime.sh}"
if [[ -r "$PROXMOX_OUTPUT_RUNTIME" ]]; then
  # shellcheck disable=SC1090,SC1091 # Runtime file is installed or staged beside the worker.
  . "$PROXMOX_OUTPUT_RUNTIME"
fi

append_apprise_runtime_env() {
  local -n options="$1"
  local key value
  for key in UU_APPRISE_URLS_FILE UU_APPRISE_STATE_FILE UU_APPRISE_HELPER UU_APPRISE_PYTHON \
    UU_HEARTBEAT_URL_FILE UU_HEARTBEAT_TOKEN_FILE UU_HEARTBEAT_STATE_FILE; do
    value="${!key-}"
    [[ -n "$value" ]] || continue
    [[ "$value" == /* ]] || {
      printf 'Apprise runtime paths must be absolute.\n' >&2
      return 78
    }
    options+=("--setenv=$key=$value")
  done
}

# Remote job handback must use the same node-specific SSH policy as the
# forward update path.  Keep the helper optional for legacy installations
# that do not ship internal-ssh.sh.
REMOTE_INTERNAL_SSH_FILE="${UU_INTERNAL_SSH_FILE:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/internal-ssh.sh}"
if [[ -f "$REMOTE_INTERNAL_SSH_FILE" ]]; then
  # shellcheck disable=SC2034
  INTERNAL_SSH_CONFIG_FILE="${UU_INTERNAL_SSH_CONFIG_FILE:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/internal-ssh.conf}"
  # shellcheck disable=SC1090
  source "$REMOTE_INTERNAL_SSH_FILE"
fi
if [[ -f "$CLUSTER_TARGET_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$CLUSTER_TARGET_FILE"
fi

remote_node_ssh() {
  local owner_node="$1" owner_host="$2" port="$3" remote_command="$4"
  if declare -f INTERNAL_SSH_RESOLVE_NODE >/dev/null 2>&1; then
    INTERNAL_SSH_RESOLVE_NODE "$owner_node" "$owner_host" "$port" || return 1
    [[ "${INTERNAL_SSH_ENABLED:-true}" == true ]] || return 1
    INTERNAL_SSH_USE_IDENTITY || return 1
    ssh -q "${INTERNAL_SSH_ARGS[@]}" -p "$INTERNAL_SSH_PORT" \
      "${INTERNAL_SSH_USER}@${INTERNAL_SSH_HOST}" "$remote_command"
  else
    ssh -q -o BatchMode=yes -o ConnectTimeout=5 -p "$port" \
      "$owner_host" "$remote_command"
  fi
}

# A remote reference stores the canonical node identity separately from the
# SSH transport address.  Destructive workspace cleanup must verify both
# values against the cluster inventory before it can connect anywhere.
remote_owner_identity_valid() {
  local owner_node="$1" owner_host="$2" port="$3" canonical_host
  valid_remote_value "$owner_node" || return 1
  valid_remote_value "$owner_host" || return 1
  [[ "$port" =~ ^[0-9]+$ && "$port" -ge 1 && "$port" -le 65535 ]] || return 1
  declare -f cluster_target_node_host_verified >/dev/null 2>&1 || return 1
  canonical_host=$(cluster_target_node_host_verified "$owner_node") || return 1
  if declare -f INTERNAL_SSH_RESOLVE_NODE >/dev/null 2>&1; then
    INTERNAL_SSH_RESOLVE_NODE "$owner_node" "$canonical_host" "$port" || return 1
    [[ "${INTERNAL_SSH_ENABLED:-true}" == true ]] || return 1
    [[ "$owner_host" == "$canonical_host" || "$owner_host" == "${INTERNAL_SSH_HOST:-}" ]] || return 1
    return 0
  fi
  [[ "$owner_host" == "$canonical_host" ]]
}

usage() {
  printf 'Usage: %s start UPDATE_SCRIPT TARGET | start-global UPDATE_SCRIPT | start-check TARGET CLI MODE | start-selfupdate UPDATE_SCRIPT BRANCH | start-reboot TARGET KIND HOST USER PORT IDENTITY LOCAL OWNER_NODE | run UNIT TARGET UPDATE_SCRIPT | recover UNIT | recover-local UNIT TARGET UPDATE_SCRIPT | run-global UNIT UPDATE_SCRIPT | run-check UNIT TARGET CLI MODE | run-selfupdate UNIT BRANCH UPDATE_SCRIPT | run-reboot UNIT TARGET KIND HOST USER PORT IDENTITY LOCAL OWNER_NODE | attach UNIT | cancel UNIT | list [--cached|--target TARGET] | maintain-local-jobs | show UNIT | reconcile-remote UNIT | reconcile-remote-all | recover-remote-lock UNIT I_HAVE_VERIFIED_NO_LEGACY_PROCESS\n' "$0"
}

valid_target() {
  case "$1" in
    host|local-host|[A-Za-z0-9][A-Za-z0-9_.-]*) return 0 ;;
    *) return 1 ;;
  esac
}

valid_global_target() {
  [[ "$1" == all-systems ]]
}

safe_unit_target() {
  case "$1" in
    host) printf 'host' ;;
    local-host) printf 'local-host' ;;
    *) printf '%s' "$1" | tr -cd '[:alnum:]_' ;;
  esac
}

now() {
  date -u '+%Y-%m-%dT%H:%M:%SZ'
}

configured_debug_enabled() {
  local value="${DEBUG:-}"
  if [[ -z "$value" && -f "$UPDATE_CONFIG_FILE" ]]; then
    value=$(awk -F= '$1 == "DEBUG" { sub(/^[[:space:]]+/, "", $2); sub(/[[:space:]]+$/, "", $2); gsub(/^"|"$/, "", $2); gsub(/^\x27|\x27$/, "", $2); print $2; exit }' \
      "$UPDATE_CONFIG_FILE" 2>/dev/null || true)
  fi
  [[ "${value,,}" == true || "${value,,}" == 1 || "${value,,}" == yes ]]
}

configured_headless_enabled() {
  local value="${IN_HEADLESS_MODE:-}"
  if [[ -z "$value" && -f "$UPDATE_CONFIG_FILE" ]]; then
    value=$(awk -F= '$1 == "IN_HEADLESS_MODE" { sub(/^[[:space:]]+/, "", $2); sub(/[[:space:]]+$/, "", $2); gsub(/^"|"$/, "", $2); gsub(/^\x27|\x27$/, "", $2); print $2; exit }' \
      "$UPDATE_CONFIG_FILE" 2>/dev/null || true)
  fi
  [[ "${value,,}" == true || "${value,,}" == 1 || "${value,,}" == yes ]]
}

systemd_supports_log_filter_patterns() {
  local version
  version=$(systemd --version 2>/dev/null | awk 'NR == 1 { print $2; exit }')
  [[ "$version" =~ ^[0-9]+$ ]] && (( version >= 253 ))
}

prepare_systemd_log_filters() {
  SYSTEMD_LOG_FILTER_ARGS=()
  configured_debug_enabled && return 0
  # LogFilterPatterns= was added in systemd 253.  Debian 12 ships systemd
  # 252, and passing this property to systemd-run makes the whole job fail
  # before the runner can execute the updater.
  systemd_supports_log_filter_patterns || return 0

  # Keep a narrow unit-local fallback for systemd-associated Proxmox task
  # metadata. The shared command wrapper also filters client output on older
  # systemd versions; DEBUG=true leaves the full journal untouched.
  SYSTEMD_LOG_FILTER_ARGS+=(
    '--property=LogFilterPatterns=~^<root@pam> starting task UPID:.*'
    '--property=LogFilterPatterns=~^<root@pam> end task UPID:.*: OK$'
    '--property=LogFilterPatterns=~^<root@pam> (snapshot|delete snapshot) (container|VM) [0-9]+: Update_[A-Za-z0-9_.-]+$'
    '--property=LogFilterPatterns=~^(starting|shutdown) (CT|VM) [^:]+: UPID:.*'
    '--property=LogFilterPatterns=~^(start|stop|resume|suspend) VM [^:]+: UPID:.*'
    '--property=LogFilterPatterns=~^VM [0-9]+ started with PID [0-9]+ using .*'
    '--property=LogFilterPatterns=~^push_file([[:space:]]+[^[:space:]:]+)?$'
  )
}

state_file() {
  printf '%s/%s.state' "$JOB_STATE_DIR" "$1"
}

interactive_job_dir() {
  local key
  key=$(printf '%s' "$1" | sha256sum | cut -c1-16)
  printf '%s/%s' "$INTERACTIVE_RUNTIME_DIR" "$key"
}

interactive_socket() {
  printf '%s/control.sock' "$(interactive_job_dir "$1")"
}

cancel_marker() {
  printf '%s/%s.cancel' "$JOB_STATE_DIR" "$1"
}

prepare_interactive_runtime() {
  local unit="$1" directory
  [[ "$unit" =~ ^ultimate-updater-(update|check|reboot)-[A-Za-z0-9_.-]+$ ]] || return 2
  mkdir -p "$INTERACTIVE_RUNTIME_DIR" || return 1
  chmod 0700 "$INTERACTIVE_RUNTIME_DIR" || return 1
  directory=$(interactive_job_dir "$unit")
  mkdir -p "$directory" || return 1
  chmod 0700 "$directory" || return 1
  printf '%s\n' "$unit" > "$directory/unit" || return 1
  chmod 0600 "$directory/unit" || return 1
}

cleanup_interactive_runtime() {
  local unit="$1" directory
  [[ "$unit" =~ ^ultimate-updater-(update|check|reboot)-[A-Za-z0-9_.-]+$ ]] || return 2
  directory=$(interactive_job_dir "$unit")
  [[ -d "$directory" ]] || return 0
  rm -f -- "$directory/control.sock" 2>/dev/null || true
  rm -f -- "$directory/unit" 2>/dev/null || true
  rmdir -- "$directory" 2>/dev/null || true
}

remote_ref_file() {
  printf '%s/%s.ref' "$REMOTE_REF_DIR" "$1"
}

remote_cache_file() {
  printf '%s/%s.cache' "$REMOTE_REF_DIR" "$1"
}

state_value() {
  local file="$1" key="$2" fd value
  # Retention may unlink a file after a caller has enumerated it.  Open the
  # file once and let awk read the descriptor, so the contents remain
  # available even if the directory entry disappears meanwhile.
  [[ -f "$file" && -r "$file" ]] || return 1
  exec {fd}<"$file" 2>/dev/null || return 1
  if ! value=$(awk -F= -v wanted="$key" \
    '$1 == wanted {sub(/^[^=]*=/, ""); print; exit}' <&"$fd"); then
    exec {fd}<&-
    return 1
  fi
  exec {fd}<&-
  printf '%s\n' "$value"
}

write_state() {
  local unit="$1" target="$2" state="$3" started="$4" finished="$5"
  local exit_code="$6" message="${7:-}" type="${8:-${UU_JOB_TYPE:-update}}"
  local source="${9:-${UU_JOB_SOURCE:-}}" skip_retention="${10:-false}" file temp remote_provenance='[]'
  local controller_commit remote_installed_commit worker_commit
  file=$(state_file "$unit")
  remote_provenance=$(state_value "$file" remote_worker_provenance 2>/dev/null || printf '[]')
  [[ "$remote_provenance" =~ ^\[.*\]$ ]] || remote_provenance='[]'
  temp="$file.tmp.$$"
  {
    printf 'schema_version=1\n'
    printf 'unit=%s\n' "$unit"
    printf 'target=%s\n' "$target"
    printf 'state=%s\n' "$state"
    printf 'started_at=%s\n' "$started"
    printf 'finished_at=%s\n' "$finished"
    printf 'exit_code=%s\n' "$exit_code"
    printf 'type=%s\n' "$type"
    printf 'message=%s\n' "$message"
    printf 'source=%s\n' "$source"
    printf 'guest_job_id=%s\n' "${UU_GUEST_JOB_ID:-}"
    printf 'operation_id=%s\n' "${UU_JOB_OPERATION_ID:-}"
    printf 'owner_node=%s\n' "${UU_PROXMOX_TASK_OWNER_NODE:-}"
    # systemd assigns one invocation ID to this exact unit execution. Persist
    # it in the worker state so journal-only recovery can distinguish a
    # terminal run from a later reuse of the same unit name.
    printf 'worker_invocation_id=%s\n' "${INVOCATION_ID:-}"
    printf 'interactive=%s\n' "${UU_JOB_INTERACTIVE:-false}"
    printf 'remote_worker_provenance=%s\n' "$remote_provenance"
    if [[ "${UU_TEMPORARY_WORKER:-false}" == true && "${UU_WORKER_EXECUTION_STARTED:-false}" == true ]]; then
      controller_commit="${UU_CONTROLLER_COMMIT:-unknown}"
      [[ "$controller_commit" =~ ^[0-9a-f]{40}$ ]] || controller_commit=unknown
      if declare -F UU_BUILD_METADATA_COMMIT >/dev/null 2>&1; then
        remote_installed_commit=$(UU_BUILD_METADATA_COMMIT "${UU_INSTALLED_BUILD_METADATA:-/etc/ultimate-updater/build-metadata}") || remote_installed_commit=unknown
        worker_commit=$(UU_BUILD_METADATA_COMMIT "${UU_WORKER_BUILD_METADATA:-$LOCAL_FILES/build-metadata}") || worker_commit=unknown
      else
        remote_installed_commit=unknown
        worker_commit=unknown
      fi
      printf 'controller_commit=%s\n' "$controller_commit"
      printf 'remote_installed_commit=%s\n' "$remote_installed_commit"
      printf 'worker_commit=%s\n' "$worker_commit"
    fi
    if [[ "${UU_JOB_INTERACTIVE:-false}" == true ]]; then
      printf 'socket_path=%s\n' "$(interactive_socket "$unit")"
    fi
  } > "$temp" || return 1
  chmod 0644 "$temp" || return 1
  mv -f -- "$temp" "$file"
  case "$state" in
    completed|completed_with_warnings|skipped|failed|interrupted|cancelled)
      if [[ "$state" == cancelled ]]; then
        rm -f -- "$(cancel_marker "$unit")" 2>/dev/null || true
      fi
      if [[ "$skip_retention" != true ]]; then
        cleanup_completed_jobs || true
      fi
      ;;
  esac
}

record_worker_provenance() {
  local unit="$1" target="$2" kind="$3" owner_node="$4" operation_id="${5:-}"
  local controller_commit="${6:-unknown}" remote_installed_commit="${7:-unknown}" worker_commit="${8:-unknown}"
  local file
  valid_unit "$unit" || return 2
  [[ "$target" =~ ^([0-9]{1,9}|host:[A-Za-z0-9][A-Za-z0-9_.-]{0,62})$ &&
    "$kind" =~ ^(host|lxc|vm)$ &&
    "$owner_node" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ &&
    ( -z "$operation_id" || "$operation_id" == none || "$operation_id" =~ ^uu-op-[A-Za-z0-9T_.:-]{8,160}$ ) ]] || return 2
  for file in "$controller_commit" "$remote_installed_commit" "$worker_commit"; do
    [[ "$file" == unknown || "$file" =~ ^[0-9a-f]{40}$ ]] || return 2
  done
  file=$(state_file "$unit")
  [[ -f "$file" && ! -L "$file" ]] || return 4
  python3 - "$file" "$unit" "$target" "$kind" "$owner_node" "${operation_id:-none}" \
    "$controller_commit" "$remote_installed_commit" "$worker_commit" <<'PY'
import fcntl
import json
import os
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

path = Path(sys.argv[1])
unit, target, kind, owner, operation_id, controller, installed, worker = sys.argv[2:]
lock_path = Path(str(path) + ".lock")
with lock_path.open("a", encoding="ascii") as lock:
    fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
    try:
        original_stat = path.stat()
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        raise SystemExit(4)
    values = {}
    for line in lines:
        key, sep, value = line.partition("=")
        if sep:
            values[key] = value
    if values.get("unit") != unit or values.get("state") not in {
            "running", "completed", "completed_with_warnings", "skipped",
            "failed", "interrupted", "cancelled", "unresolved"}:
        raise SystemExit(4)
    try:
        records = json.loads(values.get("remote_worker_provenance", "[]"))
    except (TypeError, ValueError):
        raise SystemExit(1)
    if not isinstance(records, list):
        raise SystemExit(1)
    record = {
        "job_unit": unit,
        "target": target,
        "kind": kind,
        "owner_node": owner,
        "operation_id": operation_id,
        "controller_commit": controller,
        "remote_installed_commit": installed,
        "worker_commit": worker,
        "observed_at": datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z"),
    }
    identity = tuple(record[key] for key in (
        "target", "kind", "owner_node", "operation_id", "controller_commit",
        "remote_installed_commit", "worker_commit"))
    if not any(tuple(item.get(key) for key in (
            "target", "kind", "owner_node", "operation_id", "controller_commit",
            "remote_installed_commit", "worker_commit")) == identity
            for item in records if isinstance(item, dict)):
        records.append(record)
    encoded = json.dumps(records, separators=(",", ":"), ensure_ascii=True)
    output = []
    replaced = False
    for line in lines:
        if line.startswith("remote_worker_provenance="):
            if not replaced:
                output.append("remote_worker_provenance=" + encoded)
                replaced = True
        else:
            output.append(line)
    if not replaced:
        output.append("remote_worker_provenance=" + encoded)
    fd, temporary = tempfile.mkstemp(prefix=path.name + ".tmp.", dir=path.parent)
    try:
        os.fchmod(fd, original_stat.st_mode & 0o777)
        with os.fdopen(fd, "w", encoding="utf-8") as destination:
            destination.write("\n".join(output) + "\n")
            destination.flush()
            os.fsync(destination.fileno())
        os.replace(temporary, path)
    finally:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass
PY
}

cancel_requested() {
  [[ -f "$(cancel_marker "$1")" ]]
}

request_cancel() {
  local unit="$1" file state marker
  valid_unit "$unit" || { printf 'Invalid job ID: %s\n' "$unit" >&2; return 2; }
  file=$(state_file "$unit")
  [[ -f "$file" ]] || { printf 'Job not found: %s\n' "$unit" >&2; return 4; }
  state=$(state_value "$file" state)
  [[ "$state" == running ]] || { printf 'Job is no longer running: %s (%s)\n' "$unit" "$state" >&2; return 3; }
  marker=$(cancel_marker "$unit")
  if [[ -e "$marker" ]]; then
    printf 'Cancellation already requested: %s\n' "$unit" >&2
    return 6
  fi
  : > "$marker" || { printf 'Could not record cancellation request: %s\n' "$unit" >&2; return 1; }
  if ! systemctl stop "$unit"; then
    rm -f -- "$marker" 2>/dev/null || true
    printf 'Could not stop job unit: %s\n' "$unit" >&2
    return 1
  fi
  # A systemd stop may terminate the runner before its post-command cancel
  # handling gets a chance to publish the state.  Once the exact unit has
  # stopped, make the cancellation result authoritative for every job type.
  if [[ "$(state_value "$file" state 2>/dev/null || printf '')" == running ]]; then
    UU_JOB_INTERACTIVE="$(state_value "$file" interactive 2>/dev/null || printf 'false')" \
      write_state "$unit" "$(state_value "$file" target)" cancelled \
      "$(state_value "$file" started_at)" "$(now)" 130 "Job cancelled by user." || return 1
  fi
  printf 'Cancellation requested: %s\n' "$unit"
  return 0
}

ensure_state_dir() {
  mkdir -p "$JOB_STATE_DIR" || return 1
  chmod 0755 "$JOB_STATE_DIR" || return 1
  cleanup_completed_jobs || true
}

valid_unit() {
  [[ "$1" =~ ^ultimate-updater-(update|check|reboot)-[A-Za-z0-9_.-]+$ ]]
}

job_runtime_dir() {
  valid_unit "$1" || return 2
  printf '%s/runtime/%s\n' "$JOB_STATE_DIR" "$1"
}

JOB_RUNTIME_ACTIVE_DIR=""

job_runtime_cleanup() {
  local unit="$1" directory marker
  valid_unit "$unit" || return 2
  directory=$(job_runtime_dir "$unit") || return 2
  [[ "$directory" == "$JOB_STATE_DIR/runtime/$unit" && -d "$directory" && ! -L "$directory" ]] || return 0
  marker=$(cat -- "$directory/.unit" 2>/dev/null || true)
  [[ "$marker" == "$unit" ]] || return 0
  rm -rf -- "$directory"
}

job_runtime_exit_cleanup() {
  local rc=$? unit marker
  declare -F PROXMOX_TASK_CLEANUP_TEMP_FILES >/dev/null 2>&1 && PROXMOX_TASK_CLEANUP_TEMP_FILES
  if [[ -n "$JOB_RUNTIME_ACTIVE_DIR" ]]; then
    unit=${JOB_RUNTIME_ACTIVE_DIR##*/}
    marker=$(cat -- "$JOB_RUNTIME_ACTIVE_DIR/.unit" 2>/dev/null || true)
    if [[ "$marker" == "$unit" && -d "$JOB_RUNTIME_ACTIVE_DIR" && ! -L "$JOB_RUNTIME_ACTIVE_DIR" ]]; then
      publish_job_runtime_outputs "$JOB_RUNTIME_ACTIVE_DIR" || true
    fi
    job_runtime_cleanup "$unit" || true
    JOB_RUNTIME_ACTIVE_DIR=""
  fi
  exit "$rc"
}

job_runtime_publish_file() {
  local source="$1" destination="$2" destination_dir destination_name temp_file
  local uid gid mode current
  [[ -f "$source" && -n "$destination" && "$destination" == /* ]] || return 0
  if [[ -L "$destination" ]]; then
    destination=$(readlink -e -- "$destination") || return 1
  fi
  destination_dir=$(dirname -- "$destination")
  destination_name=$(basename -- "$destination")
  [[ -d "$destination_dir" ]] || return 1
  temp_file=$(mktemp -- "$destination_dir/.${destination_name}.uu.XXXXXX") || return 1
  if ! cp -- "$source" "$temp_file"; then
    rm -f -- "$temp_file"
    return 1
  fi
  if [[ -e "$destination" ]]; then
    current=$(stat -c '%u %g %a' -- "$destination") || {
      rm -f -- "$temp_file"
      return 1
    }
    read -r uid gid mode <<< "$current"
    if ! chown "$uid:$gid" "$temp_file" || ! chmod "$mode" "$temp_file"; then
      rm -f -- "$temp_file"
      return 1
    fi
  else
    chmod 0644 "$temp_file" || { rm -f -- "$temp_file"; return 1; }
  fi
  if ! mv -f -- "$temp_file" "$destination"; then
    rm -f -- "$temp_file"
    return 1
  fi
}

publish_job_runtime_outputs() {
  local directory="$1" local_files config log_file error_log_file
  local_files="${UU_LOCAL_FILES:-/etc/ultimate-updater}"
  config="${UU_UPDATE_CONFIG_FILE:-$local_files/update.conf}"
  [[ -f "$config" ]] || config="${UPDATE_CONFIG_FILE:-$config}"
  log_file=$(awk -F'"' '/^LOG_FILE=/ {print $2; exit}' "$config" 2>/dev/null || true)
  error_log_file=$(awk -F'"' '/^ERROR_LOG_FILE=/ {print $2; exit}' "$config" 2>/dev/null || true)
  if [[ -f "$directory/check-output" ]]; then
    job_runtime_publish_file "$directory/check-output" "$local_files/check-output" ||
      printf 'Could not atomically publish the completed job check output.\n' >&2
  fi
  if [[ -n "$log_file" && -f "$directory/update.log" ]]; then
    job_runtime_publish_file "$directory/update.log" "$log_file" ||
      printf 'Could not atomically publish the completed job log.\n' >&2
  fi
  if [[ -n "$error_log_file" && -f "$directory/error.log" ]]; then
    job_runtime_publish_file "$directory/error.log" "$error_log_file" ||
      printf 'Could not atomically publish the completed job error log.\n' >&2
  fi
}

run_with_job_runtime() {
  local unit="$1" handler="$2" directory rc
  shift 2
  valid_unit "$unit" || return 2
  directory=$(job_runtime_dir "$unit") || return 2
  mkdir -p -- "$JOB_STATE_DIR/runtime" || return 1
  [[ ! -L "$JOB_STATE_DIR/runtime" ]] || return 1
  (umask 077; mkdir -- "$directory") || {
    printf 'Job runtime directory is already present or unavailable: %s\n' "$unit" >&2
    return 1
  }
  printf '%s\n' "$unit" > "$directory/.unit" || {
    rmdir -- "$directory" 2>/dev/null || true
    return 1
  }
  mkdir -- "$directory/temp" || {
    job_runtime_cleanup "$unit" || true
    return 1
  }
  chmod 0700 "$directory" "$directory/temp" || {
    job_runtime_cleanup "$unit" || true
    return 1
  }
  JOB_RUNTIME_ACTIVE_DIR="$directory"
  trap 'job_runtime_exit_cleanup' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  export UU_JOB_WORK_DIR="$directory"
  export UU_TEMP_STATE_DIR="$directory/temp"
  export UU_CHECK_OUTPUT_FILE="$directory/check-output"
  export UU_MAIL_OUTPUT_FILE="$directory/mail-output"
  export UU_JOB_LOG_FILE="$directory/update.log"
  export UU_JOB_ERROR_LOG_FILE="$directory/error.log"
  export UU_JOB_RUNTIME_ACTIVE=true UU_JOB_RUNTIME_MANAGED=true
  "$handler" "$unit" "$@"
  rc=$?
  publish_job_runtime_outputs "$directory" || true
  job_runtime_cleanup "$unit" || true
  JOB_RUNTIME_ACTIVE_DIR=""
  trap - EXIT HUP INT TERM
  return "$rc"
}

valid_remote_value() {
  [[ -n "$1" && "$1" != *[!A-Za-z0-9_.:-]* ]]
}

valid_operation_id() {
  [[ "$1" =~ ^uu-op-[A-Za-z0-9T_.:-]{8,160}$ ]]
}

valid_worker_invocation_id() {
  [[ "$1" =~ ^[a-fA-F0-9]{32}$ ]]
}

REMOTE_CONTEXT_WORKSPACE=""
REMOTE_CONTEXT_OWNER_NODE=""
REMOTE_CONTEXT_OWNER_HOST=""
REMOTE_CONTEXT_PORT=""
REMOTE_CONTEXT_OPERATION_ID=""
REMOTE_CONTEXT_STATUS_SCOPE=""
REMOTE_CONTEXT_SELECTED_TARGETS=""

remote_reconciliation_context_valid() {
  local ref_file="$1" unit workspace owner_node owner_host port operation_id status_scope selected_targets target invocation_id
  REMOTE_CONTEXT_WORKSPACE=""
  REMOTE_CONTEXT_OWNER_NODE=""
  REMOTE_CONTEXT_OWNER_HOST=""
  REMOTE_CONTEXT_PORT=""
  REMOTE_CONTEXT_OPERATION_ID=""
  REMOTE_CONTEXT_STATUS_SCOPE=""
  REMOTE_CONTEXT_SELECTED_TARGETS=""
  [[ -f "$ref_file" && -r "$ref_file" ]] || return 1
  unit=$(state_value "$ref_file" unit 2>/dev/null || printf '')
  valid_unit "$unit" || return 1
  workspace=$(state_value "$ref_file" workspace 2>/dev/null || printf '')
  [[ -z "$workspace" ||
    "$workspace" =~ ^/tmp/ultimate-updater-update-node-[0-9]+-[0-9]+-[0-9]+$ ]] || return 1
  owner_node=$(state_value "$ref_file" owner_node 2>/dev/null || printf '')
  owner_host=$(state_value "$ref_file" owner_host 2>/dev/null || printf '')
  port=$(state_value "$ref_file" port 2>/dev/null || printf '')
  operation_id=$(state_value "$ref_file" operation_id 2>/dev/null || printf '')
  status_scope=$(state_value "$ref_file" status_scope 2>/dev/null || printf '')
  selected_targets=$(state_value "$ref_file" selected_targets 2>/dev/null || printf '')
  invocation_id=$(state_value "$ref_file" worker_invocation_id 2>/dev/null || printf '')
  target=$(state_value "$ref_file" target 2>/dev/null || printf '')
  valid_target "$target" || return 1
  remote_owner_identity_valid "$owner_node" "$owner_host" "$port" || return 1
  [[ -z "$operation_id" ]] || valid_operation_id "$operation_id" || return 1
  [[ -z "$invocation_id" ]] || valid_worker_invocation_id "$invocation_id" || return 1
  if [[ -z "$status_scope" ]]; then
    # Older refs did not persist a scope. Preserve the historical meaning by
    # inferring only from the already validated target shape.
    if [[ "$target" == node-* ]]; then
      status_scope=host
    elif [[ "$target" =~ ^[0-9]+$ ]]; then
      status_scope=single
    else
      return 1
    fi
  fi
  case "$status_scope" in
    host)
      [[ "$target" == node-* && -z "$selected_targets" ]] || return 1
      ;;
    selected-guests)
      [[ "$target" == node-* && -n "$operation_id" && -n "$selected_targets" ]] || return 1
      [[ "$selected_targets" =~ ^[0-9]+(,[0-9]+)*$ ]] || return 1
      ;;
    single)
      [[ "$target" =~ ^[0-9]+$ && -z "$selected_targets" ]] || return 1
      ;;
    *) return 1 ;;
  esac
  REMOTE_CONTEXT_WORKSPACE="$workspace"
  REMOTE_CONTEXT_OWNER_NODE="$owner_node"
  REMOTE_CONTEXT_OWNER_HOST="$owner_host"
  REMOTE_CONTEXT_PORT="$port"
  REMOTE_CONTEXT_OPERATION_ID="$operation_id"
  REMOTE_CONTEXT_STATUS_SCOPE="$status_scope"
  REMOTE_CONTEXT_SELECTED_TARGETS="$selected_targets"
}

write_remote_ref() {
  local unit="$1" target="$2" owner_node="$3" owner_host="$4" port="$5"
  local workspace="${6:-}" operation_id="${7:-}" status_scope="${8:-}" selected_targets="${9:-}" file temp owner_generation=""
  valid_unit "$unit" || return 2
  valid_target "$target" || return 2
  valid_remote_value "$owner_node" || return 2
  valid_remote_value "$owner_host" || return 2
  [[ "$port" =~ ^[0-9]+$ && "$port" -ge 1 && "$port" -le 65535 ]] || return 2
  [[ -z "$workspace" || "$workspace" =~ ^/tmp/ultimate-updater-update-node-[0-9]+-[0-9]+-[0-9]+$ ]] || return 2
  [[ -z "$operation_id" ]] || valid_operation_id "$operation_id" || return 2
  if [[ -n "$status_scope" ]]; then
    case "$status_scope" in
      host) [[ "$target" == node-* && -z "$selected_targets" ]] || return 2 ;;
      selected-guests)
        [[ "$target" == node-* && -n "$operation_id" &&
          "$selected_targets" =~ ^[0-9]+(,[0-9]+)*$ ]] || return 2
        ;;
      single) [[ "$target" =~ ^[0-9]+$ && -z "$selected_targets" ]] || return 2 ;;
      *) return 2 ;;
    esac
  elif [[ "$target" == node-* ]]; then
    status_scope=host
  elif [[ "$target" =~ ^[0-9]+$ ]]; then
    status_scope=single
  fi
  if [[ "$target" =~ ^[0-9]+$ ]]; then
    # Legacy references without an owner epoch remain readable, but cannot
    # project last_update after a possible A -> B -> A owner transition.
    owner_generation=$(python3 - "$STATUS_MODEL_FILE" "$target" "$owner_node" "$operation_id" <<'PY'
import json
import sys

path, target_id, owner_node, operation_id = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as source:
        records = json.load(source).get("targets")
except (OSError, ValueError, TypeError, AttributeError):
    raise SystemExit(1)
if not isinstance(records, list):
    raise SystemExit(1)
matches = [item for item in records if isinstance(item, dict) and str(item.get("id")) == target_id]
if len(matches) != 1:
    raise SystemExit(1)
record = matches[0]
generation = record.get("owner_generation", 0)
if (record.get("type") not in {"lxc", "vm"} or record.get("node") != owner_node or
        type(generation) is not int or generation < 0 or
        record.get("package_mutation_in_progress") is not True or
        not operation_id or record.get("package_mutation_operation_id") != operation_id):
    raise SystemExit(1)
print(generation)
PY
) || owner_generation=""
  fi
  mkdir -p "$REMOTE_REF_DIR" || return 1
  chmod 0755 "$REMOTE_REF_DIR" || return 1
  file=$(remote_ref_file "$unit")
  temp="$file.tmp.$$"
  {
    printf 'schema_version=1\n'
    printf 'unit=%s\n' "$unit"
    printf 'target=%s\n' "$target"
    printf 'owner_node=%s\n' "$owner_node"
    printf 'owner_host=%s\n' "$owner_host"
    printf 'port=%s\n' "$port"
    printf 'registered_at=%s\n' "$(now)"
    printf 'status_refresh=pending\n'
    printf 'workspace=%s\n' "$workspace"
    # Provenance is populated only from a worker state that was fetched and
    # accepted for this exact remote reference. Legacy references stay unknown.
    printf 'controller_commit=unknown\n'
    printf 'remote_installed_commit=unknown\n'
    printf 'worker_commit=unknown\n'
    [[ -z "$operation_id" ]] || printf 'operation_id=%s\n' "$operation_id"
    [[ -z "$status_scope" ]] || printf 'status_scope=%s\n' "$status_scope"
    [[ -z "$selected_targets" ]] || printf 'selected_targets=%s\n' "$selected_targets"
    [[ -z "$owner_generation" ]] || printf 'owner_generation=%s\n' "$owner_generation"
  } > "$temp" || return 1
  chmod 0644 "$temp" || return 1
  mv -f -- "$temp" "$file"
}

mark_remote_status_refresh() {
  local unit="$1" result="$2" file temp
  file=$(remote_ref_file "$unit")
  [[ -f "$file" ]] || return 1
  temp="$file.tmp.$$"
  awk -F= -v result="$result" '$1 != "status_refresh" { print } END { print "status_refresh=" result }' \
    "$file" > "$temp" || return 1
  chmod 0644 "$temp" || return 1
  mv -f -- "$temp" "$file"
}

mark_remote_status_refresh_retired() {
  local unit="$1" reason="$2" file temp retired_at
  case "$reason" in
    workspace_missing|terminal_artifact_unavailable|superseded_operation) ;;
    *) return 2 ;;
  esac
  file=$(remote_ref_file "$unit")
  [[ -f "$file" ]] || return 1
  temp="$file.tmp.$$"
  retired_at=$(now)
  awk -F= -v reason="$reason" -v retired_at="$retired_at" \
    '$1 !~ /^(status_refresh|status_refresh_reason|status_refresh_at)$/ { print }
     END {
       print "status_refresh=retired"
       print "status_refresh_reason=" reason
       print "status_refresh_at=" retired_at
     }' "$file" > "$temp" || return 1
  chmod 0644 "$temp" || return 1
  mv -f -- "$temp" "$file"
}

mark_remote_ref_worker_invocation() {
  local unit="$1" invocation_id="$2" file temp existing
  valid_unit "$unit" && valid_worker_invocation_id "$invocation_id" || return 2
  file=$(remote_ref_file "$unit")
  [[ -f "$file" && ! -L "$file" ]] || return 1
  existing=$(state_value "$file" worker_invocation_id 2>/dev/null || printf '')
  [[ -z "$existing" || "$existing" == "$invocation_id" ]] || return 1
  [[ "$existing" == "$invocation_id" ]] && return 0
  temp="$file.tmp.$$"
  awk -F= '$1 != "worker_invocation_id" { print } END { print "worker_invocation_id=" value }' \
    value="$invocation_id" "$file" > "$temp" || return 1
  chmod 0644 "$temp" || { rm -f -- "$temp"; return 1; }
  mv -f -- "$temp" "$file"
}

# Probe only after the reference's canonical owner identity has been validated.
# Return 0 for an existing directory, 1 only for a positively absent path, and
# 2 for transport, permission, interpreter, or malformed-response failures.
remote_workspace_probe() {
  local owner_node="$1" owner_host="$2" port="$3" workspace="$4"
  local remote_command output
  [[ "$workspace" =~ ^/tmp/ultimate-updater-update-node-[0-9]+-[0-9]+-[0-9]+$ ]] || return 2
  remote_command="python3 -c 'import os,stat,sys
try:
 st=os.lstat(sys.argv[1])
except FileNotFoundError:
 print(\"missing\")
except OSError:
 print(\"unknown\")
else:
 print(\"present\" if stat.S_ISDIR(st.st_mode) else \"invalid\")' $workspace"
  output=$(remote_node_ssh "$owner_node" "$owner_host" "$port" "$remote_command" 2>/dev/null) || return 2
  case "$output" in
    present) return 0 ;;
    missing) return 1 ;;
    *) return 2 ;;
  esac
}

# A pending reference is obsolete only when the controller has a well-formed
# operation identity for the same canonical target and that operation's
# generated timestamp is strictly newer than the reference's. Unknown or legacy
# IDs are not ordered by guesswork and remain fail-closed.
remote_ref_superseded_by_newer_operation() {
  local ref_file="$1" target="$2" owner_node="$3" operation_id result
  local status_scope selected_targets
  operation_id=$(state_value "$ref_file" operation_id 2>/dev/null || printf '')
  [[ "$operation_id" =~ ^uu-op-[A-Za-z0-9T_.:-]{8,160}$ ]] || return 1
  status_scope=$(state_value "$ref_file" status_scope 2>/dev/null || true)
  selected_targets=$(state_value "$ref_file" selected_targets 2>/dev/null || true)
  result=$(python3 - "$STATUS_MODEL_FILE" "$target" "$owner_node" "$operation_id" \
    "$status_scope" "$selected_targets" <<'PY'
import json
import re
import sys

status_path, target, owner_node, ref_operation, scope, raw_selected = sys.argv[1:]
if scope == "selected-guests":
    if not target.startswith("node-") or target[5:] != owner_node:
        raise SystemExit(1)
    selected = raw_selected.split(",")
    if (not selected or len(set(selected)) != len(selected) or
            any(not re.fullmatch(r"[0-9]+", item) for item in selected)):
        raise SystemExit(1)
    target_ids = [(item, {"lxc", "vm"}) for item in selected]
elif target.startswith("node-"):
    node = target[5:]
    target_id, expected_type = f"host:{node}", "host"
    if node != owner_node:
        raise SystemExit(1)
    target_ids = [(target_id, {expected_type})]
else:
    target_ids = [(target, {"lxc", "vm"})]
try:
    with open(status_path, encoding="utf-8") as source:
        targets = json.load(source).get("targets")
except (OSError, UnicodeError, ValueError, TypeError, AttributeError):
    raise SystemExit(1)
if not isinstance(targets, list):
    raise SystemExit(1)
pattern = re.compile(r"uu-op-([0-9]{8}T[0-9]{15})-[A-Za-z0-9_.:-]+")
old_match = pattern.fullmatch(ref_operation)
if not old_match:
    raise SystemExit(1)
for target_id, allowed_types in target_ids:
    matches = [item for item in targets
               if isinstance(item, dict) and str(item.get("id")) == target_id]
    if len(matches) != 1:
        raise SystemExit(1)
    record = matches[0]
    if (record.get("type") not in allowed_types or record.get("node") != owner_node or
            type(record.get("package_mutation_generation")) is not int or
            record["package_mutation_generation"] < 0 or
            type(record.get("package_mutation_in_progress")) is not bool or
            type(record.get("package_data_invalidated")) is not bool):
        raise SystemExit(1)
    current_operation = record.get("package_mutation_operation_id")
    new_match = pattern.fullmatch(current_operation) if isinstance(current_operation, str) else None
    # A selected-guests reference is superseded only when every selected guest
    # independently proves a strictly newer operation. A host operation, a
    # missing guest record, an old/matching operation, or incomplete provenance
    # cannot retire any still-relevant guest handback.
    if (not new_match or current_operation == ref_operation or
            new_match.group(1) <= old_match.group(1)):
        raise SystemExit(1)
print("superseded_operation")
PY
) || return 1
  [[ "$result" == superseded_operation ]]
}

remote_selected_targets_match_owner() {
  local owner_node="$1" selected_targets="$2" resources inventory_file rc=0
  declare -F cluster_target_resources_json >/dev/null 2>&1 || return 1
  resources=$(cluster_target_resources_json) || return 1
  inventory_file=$(mktemp) || return 1
  if ! printf '%s\n' "$resources" > "$inventory_file"; then
    rm -f -- "$inventory_file"
    return 1
  fi
  python3 - "$inventory_file" "$STATUS_MODEL_FILE" "$owner_node" "$selected_targets" <<'PY' || rc=$?
import json
import re
import sys

inventory_path, status_path, owner_node, raw_selected = sys.argv[1:]
selected = raw_selected.split(",")
if (not selected or len(set(selected)) != len(selected) or
        any(not re.fullmatch(r"[0-9]+", item) for item in selected)):
    raise SystemExit(1)
try:
    with open(inventory_path, encoding="utf-8") as source:
        inventory = json.load(source)
    with open(status_path, encoding="utf-8") as source:
        status = json.load(source)
except (OSError, UnicodeError, ValueError, TypeError):
    raise SystemExit(1)
if not isinstance(inventory, list) or not isinstance(status, dict):
    raise SystemExit(1)
status_targets = status.get("targets")
if not isinstance(status_targets, list):
    raise SystemExit(1)

wanted = set(selected)
owners = {item: [] for item in selected}
records = {item: [] for item in selected}
for item in inventory:
    if not isinstance(item, dict) or item.get("type") not in {"lxc", "qemu"}:
        continue
    raw_id = item.get("vmid", item.get("id"))
    if isinstance(raw_id, str) and "/" in raw_id:
        raw_id = raw_id.rsplit("/", 1)[-1]
    guest_id = str(raw_id or "")
    if guest_id in wanted:
        owners[guest_id].append((item.get("node"), item.get("type")))
for item in status_targets:
    if isinstance(item, dict) and str(item.get("id")) in wanted:
        records[str(item.get("id"))].append(item)
for guest_id in selected:
    claims = owners[guest_id]
    status_claims = records[guest_id]
    if (len(claims) != 1 or claims[0][0] != owner_node or
            len(status_claims) != 1 or status_claims[0].get("node") != owner_node or
            status_claims[0].get("type") not in {"lxc", "vm"} or
            ("lxc" if claims[0][1] == "lxc" else "vm") != status_claims[0].get("type")):
        raise SystemExit(1)
PY
  rm -f -- "$inventory_file"
  return "$rc"
}

remote_missing_workspace_fresh_check() {
  local target="$1" owner_node="$2" status_scope="$3" selected_targets="$4"
  local guest_id rc result=0
  [[ -x "$CHECK_CLI" ]] || return 127
  if [[ "$status_scope" == selected-guests ]]; then
    # Validate the entire selection before launching any checks. This ensures
    # a missing, moved, or ambiguous guest cannot cause a partial or broadened
    # recovery run. Each accepted check names only a selected ID.
    remote_selected_targets_match_owner "$owner_node" "$selected_targets" || return 46
    local -a guest_ids=()
    IFS=',' read -r -a guest_ids <<< "$selected_targets"
    for guest_id in "${guest_ids[@]}"; do
      if UU_CHECK_JOB_EXECUTION=true UU_DEFER_NOTIFICATION=true \
        "$CHECK_CLI" check "$guest_id" </dev/null; then
        rc=0
      else
        rc=$?
      fi
      (( rc == 0 )) || result="$rc"
    done
    return "$result"
  fi
  if [[ "$target" == node-* ]]; then
    UU_CHECK_JOB_EXECUTION=true UU_DEFER_NOTIFICATION=true \
      "$CHECK_CLI" check-node "$owner_node" </dev/null
  else
    UU_CHECK_JOB_EXECUTION=true UU_DEFER_NOTIFICATION=true \
      "$CHECK_CLI" check "$target" </dev/null
  fi
}

remote_target_package_refresh_needed() {
  local target="$1" target_id target_node="" target_type=""
  if [[ "$target" == node-* ]]; then
    target_node="${target#node-}"
    [[ -n "$target_node" && "$target_node" != "$target" ]] || return 1
    target_id="host:$target_node"
    target_type=host
  elif [[ "$target" =~ ^[0-9]+$ ]]; then
    target_id="$target"
  else
    return 1
  fi
  python3 - "$STATUS_MODEL_FILE" "$target_id" "$target_type" "$target_node" <<'PY'
import json
import sys

path, target_id, expected_type, expected_node = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as source:
        targets = json.load(source).get("targets")
except (OSError, ValueError, TypeError, AttributeError):
    raise SystemExit(2)
if not isinstance(targets, list):
    raise SystemExit(2)
records = [item for item in targets if isinstance(item, dict) and str(item.get("id")) == target_id]
if not records:
    # A previously completed reference may outlive its status record; that is
    # not evidence that package freshness must be reconciled again.
    raise SystemExit(1)
if len(records) != 1:
    raise SystemExit(2)
record = records[0]
if expected_type and (record.get("type") != expected_type or record.get("node") != expected_node):
    raise SystemExit(2)
invalidated = record.get("package_data_invalidated")
in_progress = record.get("package_mutation_in_progress")
if type(invalidated) is not bool or type(in_progress) is not bool:
    raise SystemExit(2)
if invalidated or in_progress:
    raise SystemExit(0)
raise SystemExit(1)
PY
}

remote_selected_guests_package_refresh_needed() {
  local target="$1" selected_targets="$2" node
  [[ "$target" == node-* && -n "$selected_targets" ]] || return 2
  node="${target#node-}"
  python3 - "$STATUS_MODEL_FILE" "$node" "$selected_targets" <<'PY'
import json
import sys

path, node, raw_ids = sys.argv[1:]
ids = raw_ids.split(",")
try:
    with open(path, encoding="utf-8") as source:
        targets = json.load(source).get("targets")
except (OSError, ValueError, TypeError, AttributeError):
    raise SystemExit(2)
if not isinstance(targets, list):
    raise SystemExit(2)
for wanted in ids:
    records = [item for item in targets if isinstance(item, dict) and str(item.get("id")) == wanted]
    if len(records) != 1:
        raise SystemExit(2)
    record = records[0]
    if record.get("type") not in {"lxc", "vm"} or record.get("node") != node:
        raise SystemExit(2)
    invalidated = record.get("package_data_invalidated")
    in_progress = record.get("package_mutation_in_progress")
    if type(invalidated) is not bool or type(in_progress) is not bool:
        raise SystemExit(2)
    if invalidated or in_progress:
        raise SystemExit(0)
raise SystemExit(1)
PY
}

remote_ref_package_refresh_needed() {
  local unit="$1" target="$2" ref_file status_scope selected_targets
  ref_file=$(remote_ref_file "$unit")
  status_scope=$(state_value "$ref_file" status_scope 2>/dev/null || true)
  selected_targets=$(state_value "$ref_file" selected_targets 2>/dev/null || true)
  if [[ "$status_scope" == selected-guests ]]; then
    remote_selected_guests_package_refresh_needed "$target" "$selected_targets"
  else
    remote_target_package_refresh_needed "$target"
  fi
}

remote_ref_sync_last_update_allowed() {
  local unit="$1" scope
  scope=$(state_value "$(remote_ref_file "$unit")" status_scope 2>/dev/null || true)
  [[ "$scope" != selected-guests ]]
}

filter_selected_guest_artifact() {
  local source_file="$1" destination_file="$2" node="$3" selected_targets="$4"
  local resources inventory_file rc=0
  declare -F cluster_target_resources_json >/dev/null 2>&1 || return 1
  resources=$(cluster_target_resources_json) || return 1
  inventory_file=$(mktemp) || return 1
  if ! printf '%s\n' "$resources" > "$inventory_file"; then
    rm -f -- "$inventory_file"
    return 1
  fi
  python3 - "$source_file" "$destination_file" "$node" "$selected_targets" "$inventory_file" <<'PY' || rc=$?
import json
import re
import sys

source_path, destination_path, node, raw_ids, inventory_path = sys.argv[1:]
expected = raw_ids.split(",")
if (not expected or len(set(expected)) != len(expected) or
        any(not re.fullmatch(r"[0-9]+", item) for item in expected)):
    raise SystemExit(1)
try:
    with open(source_path, encoding="utf-8") as source:
        payload = json.load(source)
    with open(inventory_path, encoding="utf-8") as source:
        inventory = json.load(source)
except (OSError, UnicodeError, ValueError, TypeError):
    raise SystemExit(1)
if not isinstance(payload, dict) or not isinstance(payload.get("targets"), list):
    raise SystemExit(1)
if not isinstance(inventory, list):
    raise SystemExit(1)

owners = {}
for item in inventory:
    if not isinstance(item, dict) or item.get("type") not in {"lxc", "qemu"}:
        continue
    raw_id = item.get("vmid", item.get("id"))
    if isinstance(raw_id, str) and "/" in raw_id:
        raw_id = raw_id.rsplit("/", 1)[-1]
    guest_id = str(raw_id or "")
    owner = item.get("node")
    kind = "lxc" if item.get("type") == "lxc" else "vm"
    if not re.fullmatch(r"[0-9]+", guest_id) or not isinstance(owner, str) or not owner:
        raise SystemExit(1)
    if guest_id in owners:
        raise SystemExit(1)
    owners[guest_id] = (owner, kind)

records = {}
for item in payload["targets"]:
    if not isinstance(item, dict):
        raise SystemExit(1)
    target_id = str(item.get("id") or "")
    if target_id not in expected or target_id in records:
        raise SystemExit(1)
    owner = owners.get(target_id)
    if owner is None or owner != (node, item.get("type")) or item.get("node") != node:
        raise SystemExit(1)
    records[target_id] = item
if set(records) != set(expected):
    raise SystemExit(1)
with open(destination_path, "w", encoding="utf-8") as destination:
    json.dump({"schema_version": payload.get("schema_version", 1),
               "targets": [records[target_id] for target_id in expected]}, destination)
PY
  rm -f -- "$inventory_file"
  return "$rc"
}

selected_guest_artifact_matches_controller() {
  local artifact_file="$1" node="$2" selected_targets="$3"
  python3 - "$artifact_file" "$STATUS_MODEL_FILE" "$node" "$selected_targets" <<'PY'
import json
import sys

artifact_path, status_path, node, raw_ids = sys.argv[1:]
ids = raw_ids.split(",")
try:
    with open(artifact_path, encoding="utf-8") as source:
        artifact = json.load(source)
    with open(status_path, encoding="utf-8") as source:
        status = json.load(source)
except (OSError, UnicodeError, ValueError, TypeError):
    raise SystemExit(1)

def index_targets(payload):
    targets = payload.get("targets") if isinstance(payload, dict) else None
    if not isinstance(targets, list):
        raise ValueError("target list missing")
    indexed = {}
    for item in targets:
        if not isinstance(item, dict):
            continue
        key = str(item.get("id") or "")
        if key in indexed:
            raise ValueError("duplicate target")
        indexed[key] = item
    return indexed

try:
    expected = index_targets(artifact)
    actual = index_targets(status)
except ValueError:
    raise SystemExit(1)

if set(expected) != set(ids):
    raise SystemExit(1)
for target_id in ids:
    source = expected[target_id]
    current = actual.get(target_id)
    if not isinstance(current, dict):
        raise SystemExit(1)
    if (source.get("node") != node or current.get("node") != node or
            source.get("type") not in {"lxc", "vm"} or
            current.get("type") != source.get("type") or
            source.get("reachable") is not True or
            source.get("check_status") not in {"ok", "updates_available"}):
        raise SystemExit(1)
    source_updates = source.get("updates")
    current_updates = current.get("updates")
    source_count = source_updates.get("available") if isinstance(source_updates, dict) else None
    current_count = current_updates.get("available") if isinstance(current_updates, dict) else None
    if type(source_count) is not int or source_count < 0 or current_count != source_count:
        raise SystemExit(1)
    for field in ("normal_updates", "security_updates"):
        value = source.get(field)
        if current.get(field) != value:
            raise SystemExit(1)
    checked_at = source.get("package_checked_at")
    if not isinstance(checked_at, str) or not checked_at or current.get("package_checked_at") != checked_at:
        raise SystemExit(1)
    for field in ("package_data_invalidated", "package_mutation_in_progress"):
        if source.get(field) is not False or current.get(field) is not False:
            raise SystemExit(1)
    if "reboot_required" in source and current.get("reboot_required") != source.get("reboot_required"):
        raise SystemExit(1)
raise SystemExit(0)
PY
}

controller_host_reservation_operation() {
  local target="$1" node
  [[ "$target" == node-* ]] || return 1
  node="${target#node-}"
  [[ -n "$node" && "$node" != "$target" ]] || return 1
  python3 - "$STATUS_MODEL_FILE" "$node" <<'PY'
import json
import re
import sys

path, node = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as source:
        targets = json.load(source).get("targets")
except (OSError, ValueError, TypeError, AttributeError):
    raise SystemExit(1)
if not isinstance(targets, list):
    raise SystemExit(1)
matches = [item for item in targets if isinstance(item, dict) and item.get("id") == f"host:{node}"]
if len(matches) != 1:
    raise SystemExit(1)
record = matches[0]
operation_id = record.get("package_mutation_operation_id")
if (record.get("type") != "host" or record.get("node") != node or
        record.get("package_data_invalidated") is not True or
        record.get("package_mutation_in_progress") is not True or
        type(record.get("package_mutation_generation")) is not int or
        record["package_mutation_generation"] < 0 or
        not isinstance(operation_id, str) or
        not re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", operation_id)):
    raise SystemExit(1)
print(operation_id)
PY
}

# A terminal remote host reference is the authority for the controller's
# operation ID. Older worker artifacts may omit that ID even though their
# status record is otherwise a fresh, complete post-update observation. Add
# the ID only to that exact, validated host result; never promote an active,
# invalidated, stale, or malformed worker record into completion provenance.
authorize_remote_host_handoff() {
  local status_file="$1" target="$2" operation_id="$3" started_at="$4"
  [[ "$target" == node-* && -n "$operation_id" ]] || return 1
  valid_operation_id "$operation_id" || return 1
  python3 - "$status_file" "host:${target#node-}" "${target#node-}" "$operation_id" "$started_at" <<'PY'
import json
import os
import re
import sys
import tempfile
from datetime import datetime, timezone

path, target_id, node, operation_id, started_value = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    raise SystemExit(1)
matches = [item for item in targets if isinstance(item, dict) and str(item.get("id")) == target_id]
if len(matches) != 1:
    raise SystemExit(1)
record = matches[0]
if record.get("type") != "host" or record.get("node") != node:
    raise SystemExit(1)
updates = record.get("updates")
available = updates.get("available") if isinstance(updates, dict) else None
checked_at = record.get("package_checked_at")
if (record.get("reachable") is not True or
        record.get("check_status") not in {"ok", "updates_available"} or
        type(available) is not int or available < 0 or
        record.get("package_data_invalidated") is not False or
        record.get("package_mutation_in_progress") is not False or
        type(record.get("package_mutation_generation")) is not int or
        record["package_mutation_generation"] < 0 or
        not isinstance(checked_at, str) or
        not re.fullmatch(r"uu-op-[A-Za-z0-9T_.:-]{8,160}", operation_id)):
    raise SystemExit(1)
try:
    checked = datetime.fromisoformat(checked_at.replace("Z", "+00:00"))
    started = datetime.fromisoformat(started_value.replace("Z", "+00:00"))
except (TypeError, ValueError):
    raise SystemExit(1)
if (checked.tzinfo is None or started.tzinfo is None or
        checked.astimezone(timezone.utc) <= started.astimezone(timezone.utc)):
    raise SystemExit(1)
if "package_mutation_operation_id" in record:
    raise SystemExit(0 if record.get("package_mutation_operation_id") == operation_id else 1)
record["package_mutation_operation_id"] = operation_id
directory = os.path.dirname(os.path.abspath(path)) or "."
fd, temporary = tempfile.mkstemp(prefix=".remote-status.", dir=directory, text=True)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        json.dump(payload, output)
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())
    os.replace(temporary, path)
except Exception:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
    raise
PY
}

# Emit a one-line, secret-free summary of the exact host status artifact read
# from the remote workspace. Package names and versions are deliberately not
# copied to the controller journal; counts and freshness provenance are enough
# to distinguish an old payload from a rejected import.
remote_status_artifact_summary() {
  local status_file="$1" target_id="$2"
  python3 - "$status_file" "$target_id" <<'PY'
import json
import re
import sys

path, target_id = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    print(f"target={target_id} artifact=unreadable")
    raise SystemExit(0)
targets = payload.get("targets") if isinstance(payload, dict) else None
matches = [item for item in targets or [] if isinstance(item, dict) and str(item.get("id")) == target_id]
if len(matches) != 1:
    print(f"target={target_id} artifact=identity_mismatch")
    raise SystemExit(0)
record = matches[0]
updates = record.get("updates")
available = updates.get("available") if isinstance(updates, dict) else None
available = str(available) if type(available) is int and available >= 0 else "unknown"
normal = record.get("normal_updates")
security = record.get("security_updates")
normal = str(normal) if type(normal) is int and normal >= 0 else "unknown"
security = str(security) if type(security) is int and security >= 0 else "unknown"
checked = record.get("package_checked_at")
checked = checked if isinstance(checked, str) and re.fullmatch(r"[0-9TZ:+.-]+", checked) else "unknown"
invalidated = record.get("package_data_invalidated")
active = record.get("package_mutation_in_progress")
quiescent = record.get("package_mutation_quiescent")
for name, value in (("invalidated", invalidated), ("mutation", active), ("quiescent", quiescent)):
    if type(value) is not bool:
        if name == "invalidated":
            invalidated = "unknown"
        elif name == "mutation":
            active = "unknown"
        else:
            quiescent = "unknown"
    elif name == "invalidated":
        invalidated = str(value).lower()
    elif name == "mutation":
        active = str(value).lower()
    else:
        quiescent = str(value).lower()
details = record.get("packages")
details_count = str(len(details)) if isinstance(details, list) else "unknown"
print(f"target={target_id} available={available} normal={normal} security={security} "
      f"package_checked_at={checked} invalidated={invalidated} mutation={active} "
      f"quiescent={quiescent} details={details_count}")
PY
}

remote_status_log() {
  local message="$1"
  if command -v logger >/dev/null 2>&1 && logger -t ultimate-updater -- "$message" 2>/dev/null; then
    return 0
  fi
  printf '%s\n' "$message" >&2
}

remote_ref_lock_file() {
  valid_unit "$1" || return 2
  printf '%s/.locks/%s.lock\n' "$REMOTE_REF_DIR" "$1"
}

remote_ref_process_start_ticks() {
  local pid="$1"
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  python3 - "$pid" <<'PY'
import sys
from pathlib import Path
try:
    raw = Path(f"/proc/{sys.argv[1]}/stat").read_text(encoding="ascii")
    tail = raw[raw.rfind(")") + 2:].split()
    ticks = tail[19]
    if not ticks.isdigit():
        raise ValueError
    print(ticks)
except (OSError, ValueError, IndexError):
    raise SystemExit(1)
PY
}

# Return 0 only when a marker has a valid owner that is provably gone, 1 when
# its owner is still alive, and 2 when ownership cannot be established.
remote_ref_lock_marker_status() {
  local marker="$1" expected_unit="$2" expected_role="$3"
  python3 - "$marker" "$expected_unit" "$expected_role" <<'PY'
import os
import sys
from pathlib import Path

path = Path(sys.argv[1])
expected_unit, expected_role = sys.argv[2:]
try:
    values = {}
    for line in path.read_text(encoding="ascii").splitlines():
        key, sep, value = line.partition("=")
        if not sep or key in values:
            raise ValueError("malformed marker")
        values[key] = value
    if (values.get("schema_version") != "1" or values.get("unit") != expected_unit or
            values.get("role") != expected_role or not values.get("pid", "").isdigit() or
            not values.get("start_ticks", "").isdigit() or
            not values.get("boot_id", "")):
        raise ValueError("marker identity mismatch")
    pid = int(values["pid"])
    if pid < 2:
        raise ValueError("invalid pid")
    current_boot = Path("/proc/sys/kernel/random/boot_id").read_text(encoding="ascii").strip()
    if values["boot_id"] != current_boot:
        raise SystemExit(0)
    try:
        raw = Path(f"/proc/{pid}/stat").read_text(encoding="ascii")
    except FileNotFoundError:
        raise SystemExit(0)
    tail = raw[raw.rfind(")") + 2:].split()
    process_state = tail[0]
    current_ticks = tail[19]
    if process_state in {"Z", "X"}:
        raise SystemExit(0)
    if current_ticks != values["start_ticks"]:
        raise SystemExit(0)
    raise SystemExit(1)
except (OSError, UnicodeError, ValueError, IndexError):
    raise SystemExit(2)
PY
}

remote_ref_remove_ownerless_legacy_sentinel() {
  local directory="$1" entry
  [[ -e "$directory" || -L "$directory" ]] || return 0
  [[ -d "$directory" && ! -L "$directory" && ! -e "$directory/.uu-owner" &&
    ! -L "$directory/.uu-owner" ]] || return 1
  while IFS= read -r entry; do
    return 1
  done < <(find "$directory" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null)
  rmdir -- "$directory"
}

remote_ref_prepare_legacy_sentinel() {
  local directory="$1" unit="$2" role="$3" marker="$1/.uu-owner" entry
  [[ -e "$directory" || -L "$directory" ]] || return 0
  [[ -d "$directory" && ! -L "$directory" && -f "$marker" && ! -L "$marker" ]] || return 1
  remote_ref_lock_marker_status "$marker" "$unit" "$role"
  case $? in
    0) : ;; # The exact process identity proves the marker is stale.
    *) return 1 ;;
  esac
  while IFS= read -r entry; do
    [[ "$entry" == .uu-owner ]] || return 1
  done < <(find "$directory" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null)
  rm -f -- "$marker" && rmdir -- "$directory"
}

remote_ref_acquire_legacy_sentinel() {
  local directory="$1" unit="$2" role="$3" start_ticks
  mkdir -- "$directory" 2>/dev/null || return 1
  start_ticks=$(remote_ref_process_start_ticks "$$") || { rmdir -- "$directory" 2>/dev/null || true; return 1; }
  {
    printf 'schema_version=1\nunit=%s\nrole=%s\npid=%s\nboot_id=%s\nstart_ticks=%s\n' \
      "$unit" "$role" "$$" "$(</proc/sys/kernel/random/boot_id)" "$start_ticks"
  } > "$directory/.uu-owner" || { rmdir -- "$directory" 2>/dev/null || true; return 1; }
  chmod 0600 "$directory/.uu-owner" || return 1
  return 0
}

remote_ref_release_legacy_sentinel() {
  local directory="$1" unit="$2" role="$3" marker="$1/.uu-owner" start_ticks
  [[ -d "$directory" && -f "$marker" && ! -L "$marker" ]] || return 0
  start_ticks=$(remote_ref_process_start_ticks "$$") || return 0
  python3 - "$marker" "$unit" "$role" "$$" "$(</proc/sys/kernel/random/boot_id)" "$start_ticks" <<'PY' || return 0
import sys
from pathlib import Path
path = Path(sys.argv[1])
expected = dict(zip(("unit", "role", "pid", "boot_id", "start_ticks"), sys.argv[2:]))
values = {}
try:
    for line in path.read_text(encoding="ascii").splitlines():
        key, sep, value = line.partition("=")
        if not sep or key in values:
            raise ValueError
        values[key] = value
except (OSError, UnicodeError, ValueError):
    raise SystemExit(1)
raise SystemExit(0 if values.get("schema_version") == "1" and
                 all(values.get(key) == value for key, value in expected.items()) else 1)
PY
  rm -f -- "$marker" 2>/dev/null || return 0
  rmdir -- "$directory" 2>/dev/null || true
}

# Controlled recovery for pre-flock, ownerless legacy directories. This action
# never retires a reference or edits status, reservations, or task guards. It
# may persist a journal-verified worker invocation ID as provenance. The
# operator must attest that no legacy controller process is still running;
# remote terminal evidence and the current owner are independently checked.
remote_ref_legacy_recovery_locked() {
  local unit="$1" confirmation="$2" ref_file target owner_node owner_host port
  local state_line remote_status remote_invocation_id remote_source expected_invocation
  local status_scope selected_targets
  [[ "$confirmation" == I_HAVE_VERIFIED_NO_LEGACY_PROCESS ]] || {
    printf 'Legacy lock recovery requires explicit operator confirmation.\n' >&2
    return 2
  }
  ref_file=$(remote_ref_file "$unit")
  remote_reconciliation_context_valid "$ref_file" || return 1
  target=$(state_value "$ref_file" target 2>/dev/null || printf '')
  owner_node="$REMOTE_CONTEXT_OWNER_NODE"
  owner_host="$REMOTE_CONTEXT_OWNER_HOST"
  port="$REMOTE_CONTEXT_PORT"
  status_scope="$REMOTE_CONTEXT_STATUS_SCOPE"
  selected_targets="$REMOTE_CONTEXT_SELECTED_TARGETS"
  state_line=$(remote_state_line "$unit" "$target" "$owner_node" "$owner_host" "$port") || return 1
  IFS=$'\t' read -r _ _ remote_status _ _ _ _ _ remote_source _ _ remote_invocation_id _ _ _ <<< "$state_line"
  case "$remote_status" in
    completed|completed_with_warnings|skipped|failed|interrupted) ;;
    unresolved)
      [[ "$remote_source" == journal-terminal ]] || return 1
      ;;
    *)
      printf 'Legacy lock recovery blocked: remote worker terminality is not verified for %s.\n' "$target" >&2
      return 1
      ;;
  esac
  expected_invocation=$(state_value "$ref_file" worker_invocation_id 2>/dev/null || printf '')
  remote_ref_terminal_worker_verified "$unit" "$owner_node" "$owner_host" "$port" \
    "${expected_invocation:-$remote_invocation_id}" || {
      printf 'Legacy lock recovery blocked: exact terminal worker evidence is unavailable for %s.\n' "$target" >&2
      return 1
    }
  [[ -z "$remote_invocation_id" || "$remote_invocation_id" == "$REMOTE_VERIFIED_WORKER_INVOCATION_ID" ]] || return 1
  remote_ref_retirement_preflight "$target" "$owner_node" "$status_scope" "$selected_targets" || return 1
  if ! remote_ref_persist_worker_provenance_locked "$unit" "$target" "$owner_node" \
      "$(state_value "$ref_file" operation_id 2>/dev/null || printf '')"; then
    remote_status_log "REMOTE_WORKER_PROVENANCE_PERSIST_REJECTED target=$target unit=$unit reason=reference_identity_mismatch"
  fi

  remote_ref_remove_ownerless_legacy_sentinel "$ref_file.refresh.lock" || return 1
  remote_ref_remove_ownerless_legacy_sentinel "$ref_file.prune.lock" || return 1
  remote_status_log "REMOTE_REF_LEGACY_LOCK_RECOVERED target=$target unit=$unit owner=$owner_node evidence=$remote_status operator_confirmed=true"
}

remote_ref_locked_dispatch() {
  local unit="$1" role="$2" action="$3" ref_file directory
  valid_unit "$unit" || return 2
  ref_file=$(remote_ref_file "$unit")
  [[ -f "$ref_file" && ! -L "$ref_file" ]] || return 0
  # A direct invocation of this private action must not bypass flock. With
  # --close, the actual handler is a child of flock and cannot inherit its fd.
  [[ "$(ps -o comm= -p "$PPID" 2>/dev/null | tr -d '[:space:]')" == flock ]] || return 2
  if [[ "$action" == recover-legacy ]]; then
    shift 3
    remote_ref_legacy_recovery_locked "$unit" "${1:-}"
    return $?
  fi
  directory="$ref_file.prune.lock"
  if ! remote_ref_prepare_legacy_sentinel "$directory" "$unit" prune; then
    printf 'REMOTE_REF_LOCK_BLOCKED unit=%s role=prune reason=legacy_or_active_lock\n' "$unit" >&2
    return 75
  fi
  directory="$ref_file.refresh.lock"
  if ! remote_ref_prepare_legacy_sentinel "$directory" "$unit" refresh; then
    printf 'REMOTE_REF_LOCK_BLOCKED unit=%s role=refresh reason=legacy_or_active_lock\n' "$unit" >&2
    return 75
  fi
  REMOTE_REF_LOCK_ACTIVE_UNIT="$unit"
  REMOTE_REF_LOCK_ACTIVE_REF="$ref_file"
  trap 'remote_ref_release_legacy_sentinel "$REMOTE_REF_LOCK_ACTIVE_REF.prune.lock" "$REMOTE_REF_LOCK_ACTIVE_UNIT" prune; remote_ref_release_legacy_sentinel "$REMOTE_REF_LOCK_ACTIVE_REF.refresh.lock" "$REMOTE_REF_LOCK_ACTIVE_UNIT" refresh' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  remote_ref_acquire_legacy_sentinel "$ref_file.prune.lock" "$unit" prune || return 75
  if [[ "$role" == refresh ]]; then
    remote_ref_acquire_legacy_sentinel "$ref_file.refresh.lock" "$unit" refresh || return 75
  fi
  case "$action" in
    refresh)
      shift 3
      refresh_remote_target_status_locked "$unit" "$@"
      ;;
    cleanup)
      cleanup_remote_ref_locked "$ref_file"
      ;;
    *) return 2 ;;
  esac
}

remote_ref_operation() {
  local unit="$1" role="$2" action="$3" lock_file rc
  shift 3
  valid_unit "$unit" || return 2
  command -v flock >/dev/null 2>&1 || return 127
  [[ -d "$REMOTE_REF_DIR" && ! -L "$REMOTE_REF_DIR" ]] || return 1
  mkdir -p "$REMOTE_REF_DIR/.locks" || return 1
  [[ -d "$REMOTE_REF_DIR/.locks" && ! -L "$REMOTE_REF_DIR/.locks" ]] || return 1
  lock_file=$(remote_ref_lock_file "$unit") || return 2
  [[ ! -L "$lock_file" ]] || return 1
  [[ ! -e "$lock_file" || -f "$lock_file" ]] || return 1
  # -o keeps the stable lock in the flock supervisor but closes the held fd
  # before starting the handler, so SSH and other long-lived children cannot
  # accidentally extend the lock lifetime.
  if flock -n -x -E 75 -o "$lock_file" "$RUNNER_PATH" \
      __remote-ref-locked "$unit" "$role" "$action" "$@"; then
    return 0
  else
    rc=$?
  fi
  [[ "$rc" -eq 75 ]] && return 0
  return "$rc"
}

refresh_remote_target_status() {
  local unit="$1" owner_node="$2" target="$3" remote_state="${4:-}" remote_started="${5:-}" remote_invocation_id="${6:-}" remote_source="${7:-}"
  remote_ref_operation "$unit" refresh refresh "$owner_node" "$target" \
    "$remote_state" "$remote_started" "$remote_invocation_id" "$remote_source"
}

remote_status_artifact_is_missing() {
  local owner_node="$1" owner_host="$2" port="$3" artifact="$4" response
  printf -v response 'if [[ -e %q ]]; then printf present; else printf missing; fi' "$artifact"
  response=$(remote_node_ssh "$owner_node" "$owner_host" "$port" "$response" 2>/dev/null) || return 1
  [[ "$response" == missing ]]
}

REMOTE_REF_RETIREMENT_BLOCK_REASON=""
remote_ref_retirement_preflight() {
  local target="$1" owner_node="$2" status_scope="$3" selected_targets="$4"
  local guest_id kind record_ids expected_type expected_node
  REMOTE_REF_RETIREMENT_BLOCK_REASON=controller_identity_unverified
  case "$status_scope" in
    host)
      [[ "$target" == "node-$owner_node" ]] || return 1
      expected_type=host
      expected_node="$owner_node"
      record_ids="host:$owner_node"
      ;;
    single)
      [[ "$target" =~ ^[0-9]+$ ]] || return 1
      cluster_target_resolve "$target" || return 1
      [[ "$CLUSTER_TARGET_NODE" == "$owner_node" ]] || return 1
      kind="$CLUSTER_TARGET_KIND"
      [[ "$kind" != container ]] || kind=lxc
      [[ "$kind" == vm || "$kind" == lxc ]] || return 1
      cluster_target_owner_ready "$target" "$kind" "$owner_node" || return 1
      expected_type="$kind"
      expected_node="$owner_node"
      record_ids="$target"
      ;;
    selected-guests)
      [[ "$target" == "node-$owner_node" && "$selected_targets" =~ ^[0-9]+(,[0-9]+)*$ ]] || return 1
      remote_selected_targets_match_owner "$owner_node" "$selected_targets" || return 1
      IFS=',' read -r -a guest_ids <<< "$selected_targets"
      for guest_id in "${guest_ids[@]}"; do
        cluster_target_resolve "$guest_id" || return 1
        [[ "$CLUSTER_TARGET_NODE" == "$owner_node" ]] || return 1
        kind="$CLUSTER_TARGET_KIND"
        [[ "$kind" != container ]] || kind=lxc
        [[ "$kind" == vm || "$kind" == lxc ]] || return 1
        cluster_target_owner_ready "$guest_id" "$kind" "$owner_node" || return 1
      done
      expected_type=guest-set
      expected_node="$owner_node"
      record_ids="$selected_targets"
      ;;
    *) return 1 ;;
  esac
  python3 - "$STATUS_MODEL_FILE" "$expected_type" "$expected_node" "$record_ids" <<'PY'
import json
import sys

path, expected_type, expected_node, raw_ids = sys.argv[1:]
ids = raw_ids.split(",")
try:
    with open(path, encoding="utf-8") as source:
        targets = json.load(source).get("targets")
except (OSError, ValueError, TypeError, AttributeError):
    raise SystemExit(2)
if not isinstance(targets, list):
    raise SystemExit(2)
for wanted in ids:
    rows = [item for item in targets if isinstance(item, dict) and str(item.get("id")) == wanted]
    if len(rows) != 1:
        raise SystemExit(2)
    row = rows[0]
    kind_ok = (row.get("type") == expected_type if expected_type != "guest-set"
               else row.get("type") in {"lxc", "vm"})
    if not kind_ok or row.get("node") != expected_node:
        raise SystemExit(2)
    mutation = row.get("package_mutation_in_progress")
    if type(mutation) is not bool:
        raise SystemExit(2)
    if mutation:
        raise SystemExit(1)
raise SystemExit(0)
PY
  case $? in
    0) REMOTE_REF_RETIREMENT_BLOCK_REASON=""; return 0 ;;
    1) REMOTE_REF_RETIREMENT_BLOCK_REASON=package_mutation_active; return 1 ;;
    *) REMOTE_REF_RETIREMENT_BLOCK_REASON=controller_identity_unverified; return 1 ;;
  esac
}

# Journal evidence is accepted only when PID 1 records one unambiguous
# invocation for this exact unit, with a start event and a terminal unit-state
# event. A successful start job is not a terminal service event. This proves
# terminality only; it never supplies a successful updater result.
remote_terminal_journal_evidence() {
  local unit="$1" owner_node="$2" owner_host="$3" port="$4" registered_at="$5" expected_invocation="$6"
  local parser remote_command output
  REMOTE_JOURNAL_INVOCATION_ID=""
  REMOTE_JOURNAL_RESULT=""
  REMOTE_JOURNAL_STARTED_AT=""
  REMOTE_JOURNAL_FINISHED_AT=""
  parser=$(cat <<'PY'
import datetime
import json
import re
import sys

unit, registered, expected = sys.argv[1:]
start_id = "7d4958e842da4a758f6c1cdc7b36dcc5"
unit_succeeded_id = "7ad2d189f7e94e70a38c781354912448"
unit_failed_id = "d9b373ed55a64feb8242e02dbe79a49c"
groups = {}
for raw in sys.stdin:
    try:
        row = json.loads(raw)
    except (ValueError, TypeError):
        raise SystemExit(2)
    # These manager fields are not journal-validated. Require journal-trusted
    # metadata from PID 1 so a worker process cannot forge terminal evidence.
    if row.get("UNIT") != unit or row.get("_PID") != "1" or row.get("_COMM") != "systemd":
        continue
    invocation = row.get("INVOCATION_ID")
    if not isinstance(invocation, str) or not re.fullmatch(r"[a-fA-F0-9]{32}", invocation):
        raise SystemExit(2)
    group = groups.setdefault(invocation, {"start": [], "terminal": []})
    message_id = row.get("MESSAGE_ID")
    if message_id == start_id and row.get("JOB_TYPE") == "start":
        group["start"].append(row)
    elif message_id in {unit_succeeded_id, unit_failed_id}:
        group["terminal"].append(row)
if len(groups) != 1:
    raise SystemExit(2)
invocation, group = next(iter(groups.items()))
if expected and invocation != expected:
    raise SystemExit(2)
if len(group["start"]) != 1 or len(group["terminal"]) != 1:
    raise SystemExit(2)
started = group["start"][0]
finished = group["terminal"][0]
start_us = started.get("_SOURCE_REALTIME_TIMESTAMP") or started.get("__REALTIME_TIMESTAMP")
finish_us = finished.get("_SOURCE_REALTIME_TIMESTAMP") or finished.get("__REALTIME_TIMESTAMP")
if not (isinstance(start_us, str) and start_us.isdigit() and
        isinstance(finish_us, str) and finish_us.isdigit() and int(finish_us) >= int(start_us)):
    raise SystemExit(2)
try:
    registered_dt = datetime.datetime.fromisoformat(registered.replace("Z", "+00:00"))
    registered_us = int(registered_dt.timestamp() * 1_000_000)
except (ValueError, OverflowError):
    raise SystemExit(2)
# The controller registers the reference immediately after systemd-run. Allow
# bounded clock skew, but reject invocations that clearly predate the reference
# or started later after a unit-name reuse.
if not registered_us - 30_000_000 <= int(start_us) <= registered_us + 30_000_000:
    raise SystemExit(2)
terminal = group["terminal"][0]
result = "done" if terminal.get("MESSAGE_ID") == unit_succeeded_id else "failed"
def iso(value):
    return datetime.datetime.fromtimestamp(int(value) / 1_000_000, datetime.timezone.utc).isoformat().replace("+00:00", "Z")
print("\t".join((invocation, result, iso(start_us), iso(finish_us))))
PY
)
  printf -v remote_command 'journalctl -u %q --no-pager --quiet -o json 2>/dev/null | python3 -c %q %q %q %q' \
    "$unit.service" "$parser" "$unit.service" "$registered_at" "$expected_invocation"
  output=$(remote_node_ssh "$owner_node" "$owner_host" "$port" "$remote_command" 2>/dev/null) || return 1
  [[ "$output" != *$'\n'* ]] || return 1
  IFS=$'\t' read -r REMOTE_JOURNAL_INVOCATION_ID REMOTE_JOURNAL_RESULT \
    REMOTE_JOURNAL_STARTED_AT REMOTE_JOURNAL_FINISHED_AT <<< "$output"
  valid_worker_invocation_id "$REMOTE_JOURNAL_INVOCATION_ID" || return 1
  [[ "$REMOTE_JOURNAL_RESULT" == "done" || "$REMOTE_JOURNAL_RESULT" == "failed" ]] || return 1
  [[ -n "$REMOTE_JOURNAL_STARTED_AT" && -n "$REMOTE_JOURNAL_FINISHED_AT" ]]
}

REMOTE_VERIFIED_WORKER_INVOCATION_ID=""
remote_legacy_worker_terminal_consistent() {
  local worker_state="$1" worker_exit_code="$2" journal_result="$3"
  [[ "$worker_exit_code" =~ ^[0-9]{1,3}$ ]] || return 1
  (( 10#$worker_exit_code <= 255 )) || return 1
  case "$worker_state:$journal_result" in
    completed:done|completed_with_warnings:done) [[ "$worker_exit_code" -eq 0 ]] ;;
    skipped:done) [[ "$worker_exit_code" -eq 10 ]] ;;
    failed:failed|interrupted:failed|cancelled:failed)
      [[ "$worker_exit_code" -ne 0 && "$worker_exit_code" -ne 10 ]]
      ;;
    *) return 1 ;;
  esac
}

remote_ref_terminal_worker_verified() {
  local unit="$1" owner_node="$2" owner_host="$3" port="$4" expected_invocation="${5:-}"
  local ref_file registered_at ref_invocation_id
  REMOTE_VERIFIED_WORKER_INVOCATION_ID=""
  ref_file=$(remote_ref_file "$unit")
  [[ -f "$ref_file" && ! -L "$ref_file" ]] || return 1
  registered_at=$(state_value "$ref_file" registered_at 2>/dev/null || printf '')
  ref_invocation_id=$(state_value "$ref_file" worker_invocation_id 2>/dev/null || printf '')
  [[ -z "$expected_invocation" ]] || valid_worker_invocation_id "$expected_invocation" || return 1
  [[ -z "$ref_invocation_id" ]] || valid_worker_invocation_id "$ref_invocation_id" || return 1
  if [[ -n "$expected_invocation" && -n "$ref_invocation_id" &&
        "$expected_invocation" != "$ref_invocation_id" ]]; then
    return 1
  fi
  expected_invocation="${expected_invocation:-$ref_invocation_id}"
  remote_terminal_journal_evidence "$unit" "$owner_node" "$owner_host" "$port" \
    "$registered_at" "$expected_invocation" || return 1
  if [[ -n "$expected_invocation" && "$REMOTE_JOURNAL_INVOCATION_ID" != "$expected_invocation" ]]; then
    return 1
  fi
  if [[ -z "$ref_invocation_id" ]]; then
    mark_remote_ref_worker_invocation "$unit" "$REMOTE_JOURNAL_INVOCATION_ID" || return 1
  fi
  REMOTE_VERIFIED_WORKER_INVOCATION_ID="$REMOTE_JOURNAL_INVOCATION_ID"
}

refresh_remote_target_status_locked() {
  local unit="$1" owner_node="$2" target="$3" remote_state="${4:-}" remote_started="${5:-}" remote_invocation_id="${6:-}" remote_source="${7:-}"
  local refresh_state refresh_rc=0 refresh_failure_reason="" workspace_probe_rc=0 fresh_check_rc=127
  local ref_file workspace local_status_file remote_status_file filtered_status_file owner_host port ref_invocation_id
  local expected_terminal_invocation registered_at
  local expected_status_target="$target" expected_node="" operation_id="" status_summary=""
  local status_scope=host selected_targets="" selected_guest_handoff=false
  local -a import_context=()
  ref_file=$(remote_ref_file "$unit")
  refresh_state=$(state_value "$ref_file" status_refresh)
  case "$remote_state" in
    completed|completed_with_warnings|skipped|failed|interrupted|unresolved) : ;;
    *) return 0 ;;
  esac
  # A completed or deliberately retired reference is immutable. In
  # particular, a later mutation of the same target must not reopen an old
  # workspace and let its artifact participate in the new operation.
  case "$refresh_state" in
    done|retired) return 0 ;;
  esac
  if ! remote_reconciliation_context_valid "$ref_file"; then
    printf 'Remote reconciliation context is invalid for %s; keeping the reference pending.\n' \
      "$target" >&2
    mark_remote_status_refresh "$unit" pending || true
    return 0
  fi
  workspace="$REMOTE_CONTEXT_WORKSPACE"
  owner_node="$REMOTE_CONTEXT_OWNER_NODE"
  owner_host="$REMOTE_CONTEXT_OWNER_HOST"
  port="$REMOTE_CONTEXT_PORT"
  operation_id="$REMOTE_CONTEXT_OPERATION_ID"
  status_scope="$REMOTE_CONTEXT_STATUS_SCOPE"
  selected_targets="$REMOTE_CONTEXT_SELECTED_TARGETS"
  if ! remote_ref_persist_worker_provenance_locked "$unit" "$target" "$owner_node" "$operation_id"; then
    remote_status_log "REMOTE_WORKER_PROVENANCE_PERSIST_REJECTED target=$target unit=$unit reason=reference_identity_mismatch"
  fi
  [[ "$status_scope" == selected-guests ]] && selected_guest_handoff=true
  if [[ "$remote_state" == unresolved ]]; then
    local verified_terminal_line verified_terminal_status verified_terminal_source verified_terminal_id
    verified_terminal_line=$(remote_state_line "$unit" "$target" "$owner_node" "$owner_host" "$port") || return 0
    IFS=$'\t' read -r _ _ verified_terminal_status _ _ _ _ _ verified_terminal_source _ _ verified_terminal_id \
      <<< "$verified_terminal_line"
    if [[ "$verified_terminal_status" != unresolved ||
          ( "$verified_terminal_source" != journal-terminal &&
            "$verified_terminal_source" != journal-terminal-legacy-state ) ||
          ! "$verified_terminal_id" =~ ^[a-fA-F0-9]{32}$ ]]; then
      mark_remote_status_refresh "$unit" pending || true
      remote_status_log "REMOTE_STATUS_REF_RECOVERY_BLOCKED target=$target unit=$unit reason=terminal_journal_provenance_missing"
      return 0
    fi
    remote_source="$verified_terminal_source"
    remote_invocation_id="$verified_terminal_id"
  fi
  ref_invocation_id=$(state_value "$ref_file" worker_invocation_id 2>/dev/null || printf '')
  if [[ -n "$ref_invocation_id" ]] && ! valid_worker_invocation_id "$ref_invocation_id"; then
    refresh_failure_reason=worker_invocation_identity_invalid
    mark_remote_status_refresh "$unit" pending || true
    remote_status_log "REMOTE_PACKAGE_STATUS_HANDOFF_REJECTED target=$target reason=$refresh_failure_reason"
    return 0
  fi
  if [[ -n "$remote_invocation_id" ]]; then
    if ! valid_worker_invocation_id "$remote_invocation_id" ||
       { [[ -n "$ref_invocation_id" ]] && [[ "$ref_invocation_id" != "$remote_invocation_id" ]]; }; then
      refresh_failure_reason=worker_invocation_identity_mismatch
      mark_remote_status_refresh "$unit" pending || true
      remote_status_log "REMOTE_PACKAGE_STATUS_HANDOFF_REJECTED target=$target reason=$refresh_failure_reason"
      return 0
    fi
    if [[ -z "$ref_invocation_id" ]] && ! mark_remote_ref_worker_invocation "$unit" "$remote_invocation_id"; then
      refresh_failure_reason=worker_invocation_persist_failed
      mark_remote_status_refresh "$unit" pending || true
      remote_status_log "REMOTE_PACKAGE_STATUS_HANDOFF_REJECTED target=$target reason=$refresh_failure_reason"
      return 0
    fi
  fi
  if remote_ref_superseded_by_newer_operation "$ref_file" "$target" "$owner_node"; then
    if mark_remote_status_refresh_retired "$unit" superseded_operation; then
      remote_status_log "REMOTE_STATUS_REF_RETIRED target=$target unit=$unit reason=superseded_operation"
      return 0
    fi
    refresh_rc=1
    refresh_failure_reason=retirement_record_failed
  fi
  if [[ "$target" == node-* && "$status_scope" == host && -z "$operation_id" ]]; then
    # Older refs predate operation_id persistence. Recover it only from the
    # controller's exact active canonical host reservation; never infer it
    # from a worker-local label or an unrelated target record.
    operation_id=$(controller_host_reservation_operation "$target") || operation_id=""
  fi
  if [[ "$refresh_rc" -eq 0 && -n "$workspace" ]]; then
    if remote_workspace_probe "$owner_node" "$owner_host" "$port" "$workspace"; then
      workspace_probe_rc=0
    else
      workspace_probe_rc=$?
    fi
    case "$workspace_probe_rc" in
      1)
        # A missing workspace is not, by itself, proof that the worker ended.
        # Require one exact terminal systemd invocation before retiring the
        # reference; its unknown updater result is never imported as success.
        expected_terminal_invocation="${remote_invocation_id:-$ref_invocation_id}"
        if ! remote_ref_terminal_worker_verified "$unit" "$owner_node" "$owner_host" "$port" \
          "$expected_terminal_invocation"; then
          mark_remote_status_refresh "$unit" pending || true
          remote_status_log "REMOTE_STATUS_REF_RECOVERY_BLOCKED target=$target unit=$unit reason=terminal_worker_evidence_unavailable"
          return 0
        fi
        if [[ -n "$expected_terminal_invocation" &&
              "$REMOTE_VERIFIED_WORKER_INVOCATION_ID" != "$expected_terminal_invocation" ]]; then
          mark_remote_status_refresh "$unit" pending || true
          remote_status_log "REMOTE_STATUS_REF_RECOVERY_BLOCKED target=$target unit=$unit reason=worker_invocation_mismatch"
          return 0
        fi
        if ! remote_ref_retirement_preflight "$target" "$owner_node" "$status_scope" "$selected_targets"; then
          mark_remote_status_refresh "$unit" pending || true
          remote_status_log "REMOTE_STATUS_REF_RECOVERY_BLOCKED target=$target unit=$unit reason=$REMOTE_REF_RETIREMENT_BLOCK_REASON"
          return 0
        fi
        # Terminality is proven, but the result artifact is irrecoverable. Do
        # not change package reservations, last_update, or worker outcome.
        local retirement_reason=workspace_missing
        if [[ "$remote_state" == unresolved && "$remote_source" == journal-terminal ]]; then
          retirement_reason=terminal_artifact_unavailable
        fi
        if mark_remote_status_refresh_retired "$unit" "$retirement_reason"; then
          if remote_missing_workspace_fresh_check "$target" "$owner_node" \
            "$status_scope" "$selected_targets"; then
            fresh_check_rc=0
          else
            fresh_check_rc=$?
          fi
          if [[ "$status_scope" == selected-guests ]]; then
            remote_status_log "REMOTE_STATUS_REF_RETIRED target=$target unit=$unit reason=$retirement_reason scope=$status_scope selected_targets=$selected_targets fresh_check_rc=$fresh_check_rc"
          else
            remote_status_log "REMOTE_STATUS_REF_RETIRED target=$target unit=$unit reason=$retirement_reason fresh_check_rc=$fresh_check_rc"
          fi
          return 0
        fi
        refresh_rc=1
        refresh_failure_reason=workspace_retirement_record_failed
        ;;
      2)
        # SSH failures, permission errors, missing probe tooling, and malformed
        # responses are not proof of absence. Leave the reference retryable.
        refresh_rc=1
        refresh_failure_reason=workspace_probe_unverified
        ;;
      0) : ;;
    esac
  fi
  if [[ "$remote_state" == unresolved && "$remote_source" == journal-terminal-legacy-state ]]; then
    if [[ -z "$workspace" ]]; then
      mark_remote_status_refresh "$unit" pending || true
      remote_status_log "REMOTE_STATUS_REF_RECOVERY_BLOCKED target=$target unit=$unit reason=legacy_worker_workspace_identity_missing"
      return 0
    fi
    remote_status_file="$workspace/status.json"
    if ! remote_status_artifact_is_missing "$owner_node" "$owner_host" "$port" "$remote_status_file"; then
      # The worker state lacks invocation provenance. A journal proves only
      # that the exact unit invocation ended; it does not authorize importing
      # an artifact whose provenance cannot be tied to that invocation.
      mark_remote_status_refresh "$unit" pending || true
      remote_status_log "REMOTE_STATUS_REF_RECOVERY_BLOCKED target=$target unit=$unit reason=legacy_worker_state_invocation_missing"
      return 0
    fi
  fi
  if [[ "$refresh_rc" -eq 0 && ( "$target" =~ ^[0-9]+$ || "$target" == node-* ) &&
        -n "$workspace" && -x "$CHECK_CLI" ]]; then
    local_status_file=$(mktemp)
    remote_status_file="$workspace/status.json"
    expected_status_target="$target"
    if [[ "$target" =~ ^[0-9]+$ || "$target" == node-* ]]; then
      # A guest handback is scoped to exactly one target. Do not import a
      # worker artifact containing an unrelated target: a stale or contaminated
      # record could otherwise reach STATUS_MODEL_FINISH and collide with a
      # different controller identity (for example 922 during an update of
      # 928). Node handbacks remain multi-target because they intentionally
      # represent the owning node's inventory.
      filtered_status_file="${local_status_file}.filtered"
    fi
    if [[ "$target" == node-* ]]; then
      expected_node="${target#node-}"
      expected_status_target="host:$expected_node"
    fi
    if remote_node_ssh "$owner_node" \
      "$owner_host" "$port" \
      "cat $(printf '%q' "$remote_status_file")" > "$local_status_file" 2>/dev/null &&
      [[ -s "$local_status_file" ]]; then
      if [[ "$target" =~ ^[0-9]+$ ]]; then
        if python3 - "$local_status_file" "$filtered_status_file" "$target" <<'PY'
import json
import sys

source, destination, wanted = sys.argv[1:]
with open(source, encoding="utf-8") as handle:
    payload = json.load(handle)
targets = payload.get("targets")
if not isinstance(targets, list) or len(targets) != 1:
    raise SystemExit(1)
target = targets[0]
if not isinstance(target, dict) or str(target.get("id")) != wanted:
    raise SystemExit(1)
with open(destination, "w", encoding="utf-8") as handle:
    json.dump({"schema_version": payload.get("schema_version", 1), "targets": [target]}, handle)
PY
        then
          mv -- "$filtered_status_file" "$local_status_file"
        else
          refresh_rc=1
        fi
      elif [[ "$target" == node-* && "$selected_guest_handoff" == true ]]; then
        if filter_selected_guest_artifact "$local_status_file" "$filtered_status_file" \
          "$expected_node" "$selected_targets"; then
          mv -- "$filtered_status_file" "$local_status_file"
          selected_guest_count=$(tr ',' '\n' <<< "$selected_targets" | wc -l)
          status_summary="node=$expected_node scope=selected-guests count=$selected_guest_count"
        else
          refresh_rc=1
          refresh_failure_reason=selected_guest_artifact_identity_or_inventory_mismatch
        fi
      elif [[ "$target" == node-* ]]; then
        if python3 - "$local_status_file" "$filtered_status_file" "$expected_node" <<'PY'
import json
import sys

source, destination, node = sys.argv[1:]
with open(source, encoding="utf-8") as handle:
    payload = json.load(handle)
targets = [item for item in payload.get("targets", [])
           if isinstance(item, dict) and
           (str(item.get("id")) == f"host:{node}" or item.get("node") == node)]
if not any(str(item.get("id")) == f"host:{node}" for item in targets):
    raise SystemExit(1)
with open(destination, "w", encoding="utf-8") as handle:
    json.dump({"schema_version": payload.get("schema_version", 1), "targets": targets}, handle)
PY
        then
          mv -- "$filtered_status_file" "$local_status_file"
        else
          refresh_rc=1
        fi
      fi
      if [[ "$refresh_rc" -eq 0 && "$target" == node-* && "$selected_guest_handoff" != true ]]; then
        if [[ -z "$operation_id" ]] ||
          ! authorize_remote_host_handoff "$local_status_file" "$target" "$operation_id" "$remote_started"; then
          refresh_rc=1
          refresh_failure_reason=identity_operation_or_freshness_provenance
        fi
      fi
      if [[ "$refresh_rc" -eq 0 ]]; then
        status_summary=$(remote_status_artifact_summary "$local_status_file" "$expected_status_target") || \
          status_summary="target=$expected_status_target artifact=summary_failed"
      fi
      import_context=()
      [[ "$selected_guest_handoff" != true ]] || import_context=(cluster-check)
      if [[ "$refresh_rc" -eq 0 ]] &&
        { [[ "$selected_guest_handoff" == true ]] || validate_status_target "$local_status_file" "$expected_status_target"; } &&
        "$CHECK_CLI" status-import "$local_status_file" "${import_context[@]}" </dev/null &&
        { [[ "$selected_guest_handoff" == true ]] || validate_status_target "$STATUS_MODEL_FILE" "$expected_status_target"; }; then
        # A successful status-import command is not enough: STATUS_MODEL_FINISH
        # may have deliberately retained an active controller reservation
        # because the worker result lacked matching mutation provenance. Keep
        # the reference/workspace retryable until package freshness is actually
        # accepted by the controller.
        if remote_ref_package_refresh_needed "$unit" "$target"; then
          refresh_rc=1
          refresh_failure_reason=controller_reconciliation_not_accepted
        else
          refresh_rc=$?
          if [[ "$refresh_rc" -eq 1 && "$selected_guest_handoff" == true ]] &&
            ! selected_guest_artifact_matches_controller "$local_status_file" "$expected_node" "$selected_targets"; then
            refresh_rc=1
            refresh_failure_reason=selected_guest_package_status_not_applied
          elif [[ "$refresh_rc" -eq 1 ]]; then
            # A remote update may legitimately have a non-zero process result
            # while its status artifact was imported correctly. last_update is
            # synchronized separately, after this package handback succeeds.
            refresh_rc=0
            remote_node_ssh "$owner_node" \
              "$owner_host" "$port" \
              "cat $(printf '%q' "$workspace/post-update-status.rc")" >/dev/null 2>&1 || true
            remote_node_ssh "$owner_node" \
              "$owner_host" "$port" \
              "rm -rf -- $(printf '%q' "$workspace")" >/dev/null 2>&1 || true
          else
            refresh_rc=1
            refresh_failure_reason=controller_reconciliation_state_unknown
          fi
        fi
      else
        refresh_rc=1
        refresh_failure_reason="${refresh_failure_reason:-status_import_or_identity_validation}"
      fi
    else
      if remote_status_artifact_is_missing "$owner_node" "$owner_host" "$port" "$remote_status_file" &&
        remote_ref_terminal_worker_verified "$unit" "$owner_node" "$owner_host" "$port" \
          "${remote_invocation_id:-$ref_invocation_id}"; then
        if ! remote_ref_retirement_preflight "$target" "$owner_node" "$status_scope" "$selected_targets"; then
          mark_remote_status_refresh "$unit" pending || true
          remote_status_log "REMOTE_STATUS_REF_RECOVERY_BLOCKED target=$target unit=$unit reason=$REMOTE_REF_RETIREMENT_BLOCK_REASON"
          return 0
        fi
        if mark_remote_status_refresh_retired "$unit" terminal_artifact_unavailable; then
          if [[ "$target" == node-* ]]; then
            UU_CHECK_JOB_EXECUTION=true UU_DEFER_NOTIFICATION=true \
              "$CHECK_CLI" check-node "$owner_node" </dev/null || fresh_check_rc=$?
          else
            UU_CHECK_JOB_EXECUTION=true UU_DEFER_NOTIFICATION=true \
              "$CHECK_CLI" check "$target" </dev/null || fresh_check_rc=$?
          fi
          remote_status_log "REMOTE_STATUS_REF_RETIRED target=$target unit=$unit reason=terminal_artifact_unavailable worker_invocation=$REMOTE_VERIFIED_WORKER_INVOCATION_ID fresh_check_rc=$fresh_check_rc"
          return 0
        fi
      fi
      refresh_rc=1
      refresh_failure_reason=remote_status_artifact_unavailable
    fi
    rm -f -- "$local_status_file"
    [[ -z "$filtered_status_file" ]] || rm -f -- "$filtered_status_file"
  elif [[ "$refresh_rc" -ne 0 ]]; then
    : # Keep an unverified workspace probe fail-closed and retryable.
  elif [[ -x "$CHECK_CLI" ]]; then
    if [[ "$target" == node-* ]]; then
      UU_CHECK_JOB_EXECUTION=true UU_DEFER_NOTIFICATION=true "$CHECK_CLI" check-node "$owner_node" </dev/null || refresh_rc=$?
    else
      UU_CHECK_JOB_EXECUTION=true UU_DEFER_NOTIFICATION=true "$CHECK_CLI" check "$target" </dev/null || refresh_rc=$?
    fi
  else
    refresh_rc=127
  fi
  if [[ "$refresh_rc" -eq 0 ]]; then
    mark_remote_status_refresh "$unit" "done" || true
    if [[ -n "$status_summary" ]]; then
      remote_status_log "REMOTE_PACKAGE_STATUS_IMPORTED $status_summary"
    fi
  else
    # Keep the reference eligible for a later status refresh.  The remote job
    # itself is not retried and no new worker is started here.
    mark_remote_status_refresh "$unit" "pending" || true
    printf 'Remote post-update status refresh failed for %s (exit code %s).\n' \
      "$target" "$refresh_rc" >&2
    remote_status_log "REMOTE_PACKAGE_STATUS_HANDOFF_REJECTED target=${expected_status_target:-$target} reason=${refresh_failure_reason:-remote_status_refresh_failed} ${status_summary:-artifact=unavailable}"
  fi
  return 0
}

remote_ref_line() {
  local unit="$1" file ref_unit owner_node owner_host port
  valid_unit "$unit" || return 2
  file=$(remote_ref_file "$unit")
  [[ -f "$file" ]] || return 1
  ref_unit=$(state_value "$file" unit)
  owner_node=$(state_value "$file" owner_node)
  owner_host=$(state_value "$file" owner_host)
  port=$(state_value "$file" port)
  [[ "$ref_unit" == "$unit" ]] || return 1
  valid_remote_value "$owner_node" && valid_remote_value "$owner_host" || return 1
  [[ "$port" =~ ^[0-9]+$ && "$port" -ge 1 && "$port" -le 65535 ]] || return 1
  remote_reconciliation_context_valid "$file" || return 1
  owner_node="$REMOTE_CONTEXT_OWNER_NODE"
  owner_host="$REMOTE_CONTEXT_OWNER_HOST"
  port="$REMOTE_CONTEXT_PORT"
  printf '%s\t%s\t%s\t%s\t%s\n' \
    "$ref_unit" "$(state_value "$file" target)" "$owner_node" "$owner_host" "$port"
}

show_job() {
  local unit="$1" file ref_line target owner_node owner_host port remote_state socket_available
  valid_unit "$unit" || { printf 'Invalid job ID: %s\n' "$unit" >&2; return 2; }
  file=$(state_file "$unit")
  if [[ -f "$file" && "$(state_value "$file" unit)" == "$unit" ]]; then
    socket_available=false
    if [[ "$(state_value "$file" state)" == running && "$(state_value "$file" interactive)" == true ]]; then
      socket_available=true
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t\t%s\t%s\t%s\n' \
      "$unit" "$(state_value "$file" target)" "$(state_value "$file" state)" \
      "$(state_value "$file" started_at)" "$(state_value "$file" finished_at)" \
      "$(state_value "$file" exit_code)" "$(state_value "$file" type)" \
      "$(state_value "$file" source)" "$(state_value "$file" interactive)" \
      "$socket_available"
    return 0
  fi
  ref_line=$(remote_ref_line "$unit") || return 1
  IFS=$'\t' read -r unit target owner_node owner_host port <<< "$ref_line"
  remote_state=$(remote_state_line "$unit" "$target" "$owner_node" "$owner_host" "$port") || return 1
  printf '%s\n' "$remote_state"
}

remote_state_line() {
  local unit="$1" target="$2" owner_node="$3" owner_host="$4" port="$5" output remote_line
  local remote_state_file="$REMOTE_JOB_STATE_DIR/$unit.state"
  local ref_file registered_at state_payload systemd_payload systemd_query systemd_details line expected_invocation
  local expected_target expected_operation_id
  local remote_target remote_status remote_started remote_finished remote_exit_code remote_type remote_source remote_interactive worker_invocation_id
  local worker_provenance="" controller_commit="" remote_installed_commit="" worker_commit=""
  local remote_invocation_id
  local active_state load_state main_pid result exec_main_code exec_main_status started_epoch age_seconds
  local systemd_active systemd_terminal terminal_exit_code cached_file cached_line cached_status
  local remote_query_rc
  ref_file=$(remote_ref_file "$unit")
  registered_at=$(state_value "$ref_file" registered_at)
  expected_invocation=$(state_value "$ref_file" worker_invocation_id 2>/dev/null || printf '')
  if ! remote_reconciliation_context_valid "$ref_file"; then
    printf '%s\t%s\tremote_unavailable\t%s\t\t\t%s\n' \
      "$unit" "$target" "${registered_at:-$(now)}" "$(state_value "$ref_file" owner_node 2>/dev/null || printf '')"
    return 0
  fi
  owner_node="$REMOTE_CONTEXT_OWNER_NODE"
  owner_host="$REMOTE_CONTEXT_OWNER_HOST"
  port="$REMOTE_CONTEXT_PORT"
  expected_target=$(state_value "$ref_file" target 2>/dev/null || printf '')
  expected_operation_id=$(state_value "$ref_file" operation_id 2>/dev/null || printf '')
  valid_target "$expected_target" || {
    printf '%s\t%s\tremote_unavailable\t%s\t\t\t%s\n' \
      "$unit" "$target" "${registered_at:-$(now)}" "$owner_node"
    return 0
  }
  if [[ "$expected_target" == node-* && "${expected_target#node-}" != "$owner_node" ]]; then
    printf '%s\t%s\tremote_unavailable\t%s\t\t\t%s\n' \
      "$unit" "$expected_target" "${registered_at:-$(now)}" "$owner_node"
    return 0
  fi
  # Read the worker's persisted state and, only while it still says running,
  # ask systemd for the unit result in the same SSH round-trip. This recovers
  # workers stopped outside the updater without adding SSH work to cached
  # WebUI polls. A missing/failed systemd query leaves the worker state intact.
  printf -v remote_command 'if [[ -f %q ]]; then
  cat %q || exit $?
  printf "\\n__UU_SYSTEMD_STATUS__\\n"
  if grep -Fqx "state=running" %q; then
    if systemd_details=$(systemctl show %q -p ActiveState -p LoadState -p SubState -p MainPID -p Result -p ExecMainCode -p ExecMainStatus 2>/dev/null); then
      printf "query=ok\\n%%s\\n" "$systemd_details"
    else
      printf "query=failed\\n"
    fi
  else
    printf "query=not-needed\\n"
  fi
else
  # Reserve a distinct remote-command status for a positively absent worker
  # state file. Transport, permission, and execution failures must not trigger
  # a second journal query that could mistake an unavailable owner for a
  # missing artifact.
  exit 44
fi' \
    "$remote_state_file" "$remote_state_file" "$remote_state_file" "$unit"
  if output=$(remote_node_ssh "$owner_node" "$owner_host" "$port" \
      "$remote_command" 2>/dev/null); then
    local delimiter=$'\n__UU_SYSTEMD_STATUS__\n'
    if [[ "$output" == *"$delimiter"* ]]; then
      state_payload=${output%%"$delimiter"*}
      systemd_payload=${output#*"$delimiter"}
    else
      state_payload=""
      systemd_payload=""
    fi
    remote_line=$(awk -F= -v owner="$owner_node" -v expected_unit="$unit" \
      -v expected_operation="$expected_operation_id" -v expected_invocation="$expected_invocation" '
      { values[$1]=$0; sub(/^[^=]*=/, "", values[$1]) }
      END {
        if (values["unit"] != expected_unit || values["target"] == "" || values["state"] == "") exit 1
        if (expected_operation != "" && values["operation_id"] != expected_operation) exit 1
        if (expected_invocation != "" && values["worker_invocation_id"] != "" &&
            values["worker_invocation_id"] != expected_invocation) exit 1
        if (values["owner_node"] != "" && values["owner_node"] != owner) exit 1
        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", values["unit"], values["target"],
          values["state"], values["started_at"], values["finished_at"], values["exit_code"],
          values["type"], owner, values["source"], values["interactive"],
          (values["state"] == "running" && values["interactive"] == "true" ? "true" : "false"),
          values["worker_invocation_id"]
      }' <<< "$state_payload") || remote_line=""
    worker_provenance=$(awk -F= '
      { key=$1; value=$0; sub(/^[^=]*=/, "", value); values[key]=value }
      END {
        if (values["controller_commit"] != "" && values["remote_installed_commit"] != "" && values["worker_commit"] != "")
          printf "%s\t%s\t%s", values["controller_commit"], values["remote_installed_commit"], values["worker_commit"]
      }' <<< "$state_payload")
    if [[ -n "$worker_provenance" ]]; then
      IFS=$'\t' read -r controller_commit remote_installed_commit worker_commit <<< "$worker_provenance"
      for worker_commit_value in "$controller_commit" "$remote_installed_commit" "$worker_commit"; do
        [[ "$worker_commit_value" == unknown || "$worker_commit_value" =~ ^[0-9a-f]{40}$ ]] || {
          worker_provenance=""
          break
        }
      done
    fi
    if [[ -n "$remote_line" ]]; then
      IFS=$'\t' read -r _ remote_target remote_status remote_started remote_finished remote_exit_code \
        remote_type _ remote_source remote_interactive _ worker_invocation_id _ _ _ <<< "$remote_line"
      remote_invocation_id="$worker_invocation_id"
      if [[ -n "$expected_invocation" && -n "$worker_invocation_id" &&
            "$expected_invocation" != "$worker_invocation_id" ]]; then
        remote_line=""
      fi
      if [[ "$expected_target" == node-* ]]; then
        # A temporary cluster-host worker stores its local job target as
        # "host", while the controller reference carries the logical member
        # identity (node-nodeX). Never let that worker-local label redirect
        # status import to the controller's own host record.
        if [[ "$remote_target" != host && "$remote_target" != "$expected_target" ]]; then
          remote_line=""
        else
          remote_line=$(awk -F '\t' -v wanted="$expected_target" 'BEGIN { OFS="\t" } {$2=wanted; print}' <<< "$remote_line")
        fi
      elif [[ "$remote_target" != "$expected_target" ]]; then
        remote_line=""
      fi
    fi
    if [[ -n "$remote_line" && -n "$expected_invocation" && -z "$worker_invocation_id" ]]; then
      # A legacy worker state may predate persisted invocation IDs. Do not
      # consume its application result: the exact controller-side invocation
      # must independently match one terminal PID-1 journal invocation, and
      # the old terminal state must agree with that unit-level outcome.
      if [[ -n "$remote_finished" ]] &&
        remote_terminal_journal_evidence "$unit" "$owner_node" "$owner_host" "$port" \
          "$registered_at" "$expected_invocation" &&
        [[ "$REMOTE_JOURNAL_INVOCATION_ID" == "$expected_invocation" ]] &&
        remote_legacy_worker_terminal_consistent "$remote_status" "$remote_exit_code" "$REMOTE_JOURNAL_RESULT"; then
        remote_line=$(printf '%s\t%s\tunresolved\t%s\t%s\tunknown\t%s\t%s\tjournal-terminal-legacy-state\tfalse\tfalse\t%s' \
          "$unit" "$expected_target" "$REMOTE_JOURNAL_STARTED_AT" "$REMOTE_JOURNAL_FINISHED_AT" \
          "${remote_type:-update}" "$owner_node" "$REMOTE_JOURNAL_INVOCATION_ID")
        cache_remote_state_line "$unit" "$remote_line" || true
        printf '%s\n' "$remote_line"
        return 0
      fi
      remote_line=""
    fi
    if [[ -z "$remote_line" ]]; then
      printf '%s\t%s\tremote_unavailable\t%s\t\t\t%s\n' \
        "$unit" "$expected_target" "${registered_at:-$(now)}" "$owner_node"
      return 0
    fi
    if [[ -n "$remote_line" ]]; then
      IFS=$'\t' read -r _ remote_target remote_status remote_started _ _ _ \
        remote_type _ remote_source remote_interactive _ _ _ _ <<< "$remote_line"
      systemd_query=${systemd_payload%%$'\n'*}
      systemd_details=${systemd_payload#*$'\n'}
      if [[ "$remote_status" == running && "$systemd_query" == query=ok ]]; then
        active_state=""
        load_state=""
        main_pid=""
        result=""
        exec_main_code=""
        exec_main_status=""
        while IFS= read -r line; do
          case "$line" in
            ActiveState=*) active_state=${line#ActiveState=} ;;
            LoadState=*) load_state=${line#LoadState=} ;;
            MainPID=*) main_pid=${line#MainPID=} ;;
            Result=*) result=${line#Result=} ;;
            ExecMainCode=*) exec_main_code=${line#ExecMainCode=} ;;
            ExecMainStatus=*) exec_main_status=${line#ExecMainStatus=} ;;
          esac
        done <<< "$systemd_details"
        systemd_active=false
        case "$active_state" in
          active|activating|deactivating) systemd_active=true ;;
        esac
        systemd_terminal=false
        case "$active_state" in
          failed|inactive|dead) systemd_terminal=true ;;
          *)
            [[ -n "$load_state" && "$load_state" != loaded ]] && systemd_terminal=true
            ;;
        esac
        if [[ "$systemd_terminal" == true && "$main_pid" == 0 ]]; then
          started_epoch=$(date -u -d "$remote_started" +%s 2>/dev/null || true)
          age_seconds=0
          [[ "$started_epoch" =~ ^[0-9]+$ ]] && age_seconds=$(( $(date -u +%s) - started_epoch ))
          if (( age_seconds < 30 )); then
            systemd_terminal=false
          fi
        else
          systemd_terminal=false
        fi
        if [[ "$systemd_terminal" == true ]]; then
          terminal_exit_code=1
          if [[ "$result" == signal && "$exec_main_code" =~ ^(killed|dumped)$ &&
            "$exec_main_status" =~ ^[0-9]{1,3}$ ]] &&
            (( 10#$exec_main_status >= 1 && 10#$exec_main_status <= 127 )); then
            terminal_exit_code=$((128 + 10#$exec_main_status))
          elif [[ "$result" == exit-code && "$exec_main_code" == exited &&
            "$exec_main_status" =~ ^[0-9]{1,3}$ ]] &&
            (( 10#$exec_main_status <= 255 )); then
            terminal_exit_code=$((10#$exec_main_status))
            (( terminal_exit_code != 0 )) || terminal_exit_code=1
          fi
          remote_line=$(printf '%s\t%s\tinterrupted\t%s\t%s\t%s\t%s\t%s\t%s\t%s\tfalse\t%s' \
            "$unit" "$remote_target" "$remote_started" "$(now)" "$terminal_exit_code" \
            "${remote_type:-update}" "$owner_node" "$remote_source" "$remote_interactive" "$remote_invocation_id")
        fi
      fi
      # Once systemd has confirmed a terminal state, a later incomplete query
      # must not resurrect the stale worker-side running marker in the cache.
      # A positively active unit remains authoritative and can still be shown
      # as running.
      if [[ "$remote_status" == running && "${systemd_active:-false}" != true ]]; then
        cached_file=$(remote_cache_file "$unit")
        if cached_line=$(remote_cached_state_line "$unit" "$cached_file"); then
          IFS=$'\t' read -r _ _ cached_status _ <<< "$cached_line"
          case "$cached_status" in
            completed|completed_with_warnings|skipped|failed|interrupted|cancelled|unresolved)
              remote_line=$cached_line
              ;;
          esac
        fi
      fi
      cache_remote_state_line "$unit" "$remote_line" "$controller_commit" \
        "$remote_installed_commit" "$worker_commit" "$owner_node" "$expected_operation_id" || true
      printf '%s\n' "$remote_line"
      return 0
    fi
  else
    remote_query_rc=$?
    if [[ "$remote_query_rc" -eq 44 ]]; then
      # Older workers can lose their state file while leaving a complete
      # systemd journal. Accept only one exact invocation with paired start
      # and terminal events; classify its application result as unresolved,
      # never as a successful update.
      if remote_terminal_journal_evidence "$unit" "$owner_node" "$owner_host" "$port" \
        "$registered_at" "$expected_invocation"; then
        remote_line=$(printf '%s\t%s\tunresolved\t%s\t%s\tunknown\tupdate\t%s\tjournal-terminal\tfalse\tfalse\t%s' \
          "$unit" "$expected_target" "$REMOTE_JOURNAL_STARTED_AT" "$REMOTE_JOURNAL_FINISHED_AT" \
          "$owner_node" "$REMOTE_JOURNAL_INVOCATION_ID")
        cache_remote_state_line "$unit" "$remote_line" || true
        printf '%s\n' "$remote_line"
        return 0
      fi
    fi
  fi
  printf '%s\t%s\tremote_unavailable\t%s\t\t\t%s\n' \
    "$unit" "$target" "${registered_at:-$(now)}" "$owner_node"
}

cache_remote_state_line() {
  local unit="$1" remote_line="$2" file temp controller_commit="${3:-}" remote_installed_commit="${4:-}" worker_commit="${5:-}"
  local owner_node="${6:-}" operation_id="${7:-}" remote_target="" provenance_line="" cached_provenance="" commit_value
  valid_unit "$unit" || return 2
  [[ -n "$remote_line" && "$remote_line" != *$'\n'* ]] || return 1
  mkdir -p "$REMOTE_REF_DIR" || return 1
  file=$(remote_cache_file "$unit")
  temp="$file.tmp.$$"
  IFS=$'\t' read -r _ remote_target _ <<< "$remote_line"
  if [[ -n "$controller_commit" && -n "$remote_installed_commit" && -n "$worker_commit" &&
        -n "$owner_node" ]]; then
    for commit_value in "$controller_commit" "$remote_installed_commit" "$worker_commit"; do
      [[ "$commit_value" == unknown || "$commit_value" =~ ^[0-9a-f]{40}$ ]] || return 0
    done
    provenance_line=$(printf 'REMOTE_WORKER_PROVENANCE\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
      "$unit" "$remote_target" "$owner_node" "${operation_id:-none}" \
      "$controller_commit" "$remote_installed_commit" "$worker_commit")
  elif [[ -r "$file" ]]; then
    cached_provenance=$(sed -n '2p' "$file")
    if [[ "$cached_provenance" =~ ^REMOTE_WORKER_PROVENANCE$'\t'"$unit"$'\t'"$remote_target"$'\t'"$owner_node"$'\t'"${operation_id:-none}"$'\t'(unknown|[0-9a-f]{40})$'\t'(unknown|[0-9a-f]{40})$'\t'(unknown|[0-9a-f]{40})$ ]]; then
      provenance_line="$cached_provenance"
    fi
  fi
  printf '%s\n' "$remote_line" > "$temp" || return 1
  [[ -z "$provenance_line" ]] || printf '%s\n' "$provenance_line" >> "$temp" || { rm -f -- "$temp"; return 1; }
  chmod 0644 "$temp" || return 1
  mv -f -- "$temp" "$file"
}

remote_cached_state_line() {
  local unit="$1" file="$2" line
  [[ -f "$file" && -r "$file" ]] || return 1
  line=$(head -n 1 -- "$file") || return 1
  [[ "$line" == "$unit"$'\t'* ]] || return 1
  printf '%s\n' "$line"
}

# Called only from the per-reference locked reconciliation path. The cache's
# provenance line was created from a worker state that matched this exact
# reference; revalidate its identity and operation before atomically copying
# it into the durable reference.
remote_ref_persist_worker_provenance_locked() {
  local unit="$1" target="$2" owner_node="$3" operation_id="${4:-}"
  local ref_file cache_file
  ref_file=$(remote_ref_file "$unit") || return 2
  cache_file=$(remote_cache_file "$unit") || return 2
  [[ -f "$ref_file" && ! -L "$ref_file" && -f "$cache_file" && ! -L "$cache_file" ]] || return 0
  python3 - "$ref_file" "$cache_file" "$unit" "$target" "$owner_node" "${operation_id:-none}" <<'PY'
import os
import re
import sys
import tempfile
from pathlib import Path

reference, cache, unit, target, owner, operation_id = sys.argv[1:]
try:
    cache_lines = Path(cache).read_text(encoding="utf-8").splitlines()
    if len(cache_lines) < 2:
        raise SystemExit(0)
    state_fields = cache_lines[0].split("\t")
    provenance = cache_lines[1].split("\t")
    if (len(state_fields) < 2 or state_fields[0] != unit or state_fields[1] != target or
            len(provenance) != 8 or provenance[0] != "REMOTE_WORKER_PROVENANCE" or
            provenance[1:5] != [unit, target, owner, operation_id]):
        raise SystemExit(1)
    commits = provenance[5:]
    if any(value != "unknown" and not re.fullmatch(r"[0-9a-f]{40}", value) for value in commits):
        raise SystemExit(1)
    path = Path(reference)
    original = path.stat()
    lines = path.read_text(encoding="utf-8").splitlines()
except (OSError, UnicodeError, ValueError):
    raise SystemExit(1)
values = {}
for line in lines:
    key, separator, value = line.partition("=")
    if separator:
        if key in values:
            raise SystemExit(1)
        values[key] = value
if (values.get("unit") != unit or values.get("target") != target or
        values.get("owner_node") != owner or values.get("status_refresh") != "pending" or
        values.get("operation_id", "none") != operation_id):
    raise SystemExit(1)
keys = ("controller_commit", "remote_installed_commit", "worker_commit")
for key, incoming in zip(keys, commits):
    current = values.get(key, "unknown")
    if current not in {"", "unknown", incoming}:
        raise SystemExit(1)
updated = dict(zip(keys, commits))
output = []
seen = set()
for line in lines:
    key, separator, _ = line.partition("=")
    if separator and key in updated:
        if key not in seen:
            output.append(f"{key}={updated[key]}")
            seen.add(key)
    else:
        output.append(line)
for key in keys:
    if key not in seen:
        output.append(f"{key}={updated[key]}")
directory = path.parent
fd, temporary = tempfile.mkstemp(prefix=path.name + ".tmp.", dir=directory)
try:
    os.fchmod(fd, original.st_mode & 0o777)
    with os.fdopen(fd, "w", encoding="utf-8") as destination:
        destination.write("\n".join(output) + "\n")
        destination.flush()
        os.fsync(destination.fileno())
    os.replace(temporary, path)
finally:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
PY
}

cached_local_state_line() {
  local file="$1"
  [[ -f "$file" && -r "$file" ]] || return 1
  awk -F= '
    { values[$1]=$0; sub(/^[^=]*=/, "", values[$1]) }
    END {
      if (values["unit"] == "" || values["target"] == "" || values["state"] == "") exit 1
      printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t\t%s\t%s\tfalse\n",
        values["unit"], values["target"], values["state"], values["started_at"],
        values["finished_at"], values["exit_code"], values["type"], values["source"],
        values["interactive"]
    }' "$file"
}

sync_remote_last_update() {
  local target="$1" state="$2" finished="$3" exit_code="$4"
  local status_target="$target" expected_node="" expected_owner_generation="" ref_file=""
  local status_file="${UU_STATUS_MODEL_FILE:-/etc/ultimate-updater/status.json}"
  local status_lock_file="${status_file}.lock" status_lock_fd
  [[ "$state" == completed || "$state" == completed_with_warnings || "$state" == skipped || "$state" == failed || "$state" == interrupted ]] || return 0
  if [[ "$target" =~ ^node-([A-Za-z0-9][A-Za-z0-9_.-]*)$ ]]; then
    expected_node="${BASH_REMATCH[1]}"
    status_target="host:$expected_node"
  elif [[ "$target" =~ ^[0-9]+$ ]]; then
    ref_file="${5:-}"
    if [[ -n "$ref_file" && -f "$ref_file" && ! -L "$ref_file" ]]; then
      expected_node=$(awk -F= '$1 == "owner_node" {sub(/^[^=]*=/, ""); print; exit}' "$ref_file")
      expected_owner_generation=$(awk -F= '$1 == "owner_generation" {sub(/^[^=]*=/, ""); print; exit}' "$ref_file")
    fi
    if [[ -z "$ref_file" || ! "$expected_node" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ||
          ! "$expected_owner_generation" =~ ^[0-9]+$ ]]; then
      printf 'REMOTE_LAST_UPDATE_REJECTED target=%s reason=owner_generation_missing\n' "$target" >&2
      return 0
    fi
  else
    return 0
  fi
  [[ "$exit_code" =~ ^[0-9]+$ ]] || exit_code=1
  exec {status_lock_fd}>"$status_lock_file" || return 1
  if ! flock -x "$status_lock_fd"; then
    exec {status_lock_fd}>&-
    return 1
  fi
  python3 - "$status_file" \
    "$status_target" "$expected_node" "$expected_owner_generation" \
    "$state" "$finished" "$exit_code" <<'PY'
import json
import os
import sys
import tempfile

status_file, target_id, expected_node, expected_owner_generation, job_state, finished, exit_code = sys.argv[1:]
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (FileNotFoundError, OSError, ValueError):
    return_code = 0
    raise SystemExit(return_code)

targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    raise SystemExit(0)
record = next((item for item in targets
               if isinstance(item, dict) and str(item.get("id")) == target_id), None)
if record is None:
    raise SystemExit(0)
if target_id.startswith("host:"):
    if record.get("type") != "host" or record.get("node") != expected_node:
        raise SystemExit(0)
else:
    owner_generation = record.get("owner_generation", 0)
    if (record.get("type") not in {"lxc", "vm"} or record.get("node") != expected_node or
            type(owner_generation) is not int or owner_generation < 0 or
            str(owner_generation) != expected_owner_generation):
        print(f"REMOTE_LAST_UPDATE_REJECTED target={target_id} reason=owner_generation_changed", file=sys.stderr)
        raise SystemExit(0)

last_update = record.get("last_update")
if not isinstance(last_update, dict):
    last_update = {}
else:
    last_update = dict(last_update)
effective_exit_code = int(exit_code)
message = None
pending_before = last_update.get("pending_before")
valid_pending = type(pending_before) is int and pending_before >= 0
current_status = str(last_update.get("status") or "").lower()
positive_result = valid_pending and pending_before > 0 and current_status in {
    "success", "completed", "completed_with_warnings"
}
existing_exit_code = last_update.get("exit_code")
if type(existing_exit_code) is not int or isinstance(existing_exit_code, bool):
    existing_exit_code = 1

def fail_closed_baseline():
    global status, effective_exit_code, message
    status = "failed"
    effective_exit_code = 97 if "pending_before" in last_update else 96
    code = "PENDING_BEFORE_INVALID" if "pending_before" in last_update else "PENDING_BEFORE_UNAVAILABLE"
    message = f"{code}: pending_before baseline is not valid; update success cannot be proven"

if job_state == "completed" and exit_code == "0":
    if not valid_pending:
        fail_closed_baseline()
    elif pending_before == 0:
        status = "skipped"
        effective_exit_code = 10
    else:
        status = "success"
elif job_state in {"completed_with_warnings", "skipped"}:
    # A positive worker result must remain visible when the process-level
    # state only records a warning or an old neutral exit.  Do not let the
    # controller turn a real mutation into a no-op during handback.
    if positive_result:
        status = "completed_with_warnings"
        effective_exit_code = 0
    elif current_status == "unsupported":
        # Unsupported is a target result, not a technical update failure.
        # Preserve its reason/status while the enclosing job remains neutral.
        status = "unsupported"
        effective_exit_code = existing_exit_code
    elif valid_pending and pending_before == 0:
        status = "skipped"
        effective_exit_code = 10
    elif current_status in {"failed", "interrupted"}:
        status = current_status
        effective_exit_code = existing_exit_code
    else:
        fail_closed_baseline()
else:
    status = "failed"
candidate_timestamp = finished or None
current_timestamp = last_update.get("timestamp")
if candidate_timestamp and current_timestamp:
    from datetime import datetime
    try:
        candidate_time = datetime.fromisoformat(candidate_timestamp.replace("Z", "+00:00"))
        current_time = datetime.fromisoformat(str(current_timestamp).replace("Z", "+00:00"))
    except (TypeError, ValueError):
        candidate_time = current_time = None
    # A late status refresh must never project an older remote snapshot over
    # a result already recorded by a newer job. Equal timestamps are also
    # left untouched so two terminal references cannot overwrite each other
    # merely because directory enumeration order differs.
    if candidate_time is not None and current_time is not None and candidate_time <= current_time:
        raise SystemExit(0)
last_update.update({
    "status": status,
    "timestamp": candidate_timestamp,
    "exit_code": effective_exit_code,
})
if message is not None:
    last_update["message"] = message
record["last_update"] = last_update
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
if message is not None:
    raise SystemExit(effective_exit_code)
PY
  local result=$?
  exec {status_lock_fd}>&-
  return "$result"
}

target_running() {
  local file target state
  shopt -s nullglob
  for file in "$JOB_STATE_DIR"/*.state; do
    target=$(state_value "$file" target)
    state=$(state_value "$file" state)
    if [[ "$target" == "$1" && "$state" == running ]]; then
      return 0
    fi
  done
  return 1
}

running_job_conflict() {
  local requested="$1" file target state
  # A persisted running marker is only a conflict while its systemd unit is
  # active or its state cannot be verified. Reuse the normal reconciliation
  # path so an externally stopped unit can become terminal before dispatch.
  refresh_running_jobs || true
  shopt -s nullglob
  for file in "$JOB_STATE_DIR"/*.state; do
    target=$(state_value "$file" target)
    state=$(state_value "$file" state)
    [[ "$state" == running || "$state" == unresolved ]] || continue
    if [[ "$requested" == all-systems || "$target" == all-systems || "$target" == "$requested" ]]; then
      printf '%s\t%s\n' "$target" "$(state_value "$file" unit)"
      return 0
    fi
  done
  return 1
}

windows_unresolved_file() {
  printf '%s/windows-update-unresolved' "${UU_TEMP_STATE_DIR:-${UU_REMOTE_WORK_DIR:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/temp}}"
}

acquire_start_lock() {
  local lock_file="$JOB_STATE_DIR/.start.lock"
  exec 8>"$lock_file" || return 1
  flock -x 8 || { exec 8>&-; return 1; }
}

job_unit_active() {
  command -v systemctl >/dev/null 2>&1 || return 1
  systemctl is-active --quiet "$1" 2>/dev/null
}

# Failed transient units are retained by systemd by default. Do not use
# CollectMode=inactive-or-failed for updater jobs: if a worker is killed
# before it persists a terminal state, refresh_running_jobs() needs the
# manager's ExecMain* fields to distinguish an actual interruption from an
# unknown result. Instead, clear only a failed updater unit after its matching
# persistent result and journal are both verifiable.
job_unit_cleanup_evidence() {
  local action="$1" file="$2" unit="$3" target="$4" state="$5" type="$6"
  local started="$7" finished="$8" exit_code="$9" message="${10}"
  python3 - "$action" "$file" "$unit" "$target" "$state" "$type" \
    "$started" "$finished" "$exit_code" "$message" <<'PY'
import os
import stat
import sys
import tempfile
from pathlib import Path

(action, filename, unit, target, state, job_type, started, finished,
 exit_code, message) = sys.argv[1:]
path = Path(filename)
required = {
    "schema_version": "1",
    "unit": unit,
    "target": target,
    "state": state,
    "type": job_type,
    "started_at": started,
    "finished_at": finished,
    "exit_code": exit_code,
    "message": message,
}
marker = "unit_cleanup_verified"
try:
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode):
        raise ValueError("state is not a regular file")
    original = path.read_bytes()
    text = original.decode("utf-8")
    values = {}
    marker_values = []
    for line in text.splitlines():
        key, separator, value = line.partition("=")
        if not separator:
            continue
        if key in required:
            if key in values:
                raise ValueError("duplicate state field")
            values[key] = value
        elif key == marker:
            marker_values.append(value)
    if values != required or len(marker_values) > 1:
        raise ValueError("state changed during unit cleanup")
    if marker_values:
        if marker_values[0] != "true":
            raise ValueError("invalid unit cleanup marker")
        raise SystemExit(0)
    if action == "verify":
        raise SystemExit(1)
    if action != "record":
        raise ValueError("invalid evidence operation")
    updated = original
    if updated and not updated.endswith(b"\n"):
        updated += b"\n"
    updated += b"unit_cleanup_verified=true\n"
    fd, temporary = tempfile.mkstemp(prefix=f".{path.name}.cleanup.", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as output:
            output.write(updated)
            output.flush()
            os.fsync(output.fileno())
        os.chmod(temporary, stat.S_IMODE(info.st_mode))
        os.replace(temporary, path)
        directory_fd = os.open(path.parent, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)
    except Exception:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass
        raise
except (OSError, UnicodeError, ValueError):
    raise SystemExit(1)
PY
}

cleanup_failed_job_unit() {
  local file="$1" unit target state type started finished exit_code message line expected_description
  local details load_state="" active_state="" sub_state="" main_pid=""
  local result="" exec_main_code="" exec_main_status="" description="" pending_jobs
  local verify_output verify_rc=0 journal_tail

  [[ -f "$file" && ! -L "$file" ]] || return 1
  unit=$(state_value "$file" unit 2>/dev/null || true)
  valid_unit "$unit" && [[ "$file" == "$(state_file "$unit")" ]] || return 1
  target=$(state_value "$file" target 2>/dev/null || true)
  valid_target "$target" || return 1
  state=$(state_value "$file" state 2>/dev/null || true)
  case "$state" in failed|interrupted|cancelled) ;; *) return 0 ;; esac
  type=$(state_value "$file" type 2>/dev/null || true)
  case "$type" in update|check|selfupdate|reboot) ;; *) return 1 ;; esac
  case "$type:$unit" in
    update:*)
      [[ "$unit" == "${JOB_PREFIX}$(safe_unit_target "$target")-"* ]] || return 1
      expected_description="Ultimate Updater update for $target"
      [[ "$target" == all-systems ]] && expected_description='Ultimate Updater update for all systems'
      ;;
    selfupdate:*)
      [[ "$target" == selfupdate && "$unit" == "${JOB_PREFIX}selfupdate-"* ]] || return 1
      expected_description='Ultimate Updater self-update ('
      ;;
    check:*)
      [[ "$unit" == "${CHECK_PREFIX}$(safe_unit_target "$target")-"* ]] || return 1
      expected_description="Ultimate Updater check for $target"
      ;;
    reboot:*)
      [[ "$unit" == "${REBOOT_PREFIX}$(safe_unit_target "$target")-"* ]] || return 1
      expected_description="Ultimate Updater reboot for $target"
      ;;
  esac
  started=$(state_value "$file" started_at 2>/dev/null || true)
  finished=$(state_value "$file" finished_at 2>/dev/null || true)
  exit_code=$(state_value "$file" exit_code 2>/dev/null || true)
  message=$(state_value "$file" message 2>/dev/null || true)
  [[ -n "$started" && -n "$finished" && "$exit_code" =~ ^[0-9]{1,3}$ ]] || return 1
  command -v systemctl >/dev/null 2>&1 || return 1
  details=$(systemctl show "$unit.service" -p LoadState -p ActiveState -p SubState -p MainPID \
    -p Result -p ExecMainCode -p ExecMainStatus -p Description 2>/dev/null) || return 1
  while IFS= read -r line; do
    case "$line" in
      LoadState=*) load_state=${line#LoadState=} ;;
      ActiveState=*) active_state=${line#ActiveState=} ;;
      SubState=*) sub_state=${line#SubState=} ;;
      MainPID=*) main_pid=${line#MainPID=} ;;
      Result=*) result=${line#Result=} ;;
      ExecMainCode=*) exec_main_code=${line#ExecMainCode=} ;;
      ExecMainStatus=*) exec_main_status=${line#ExecMainStatus=} ;;
      Description=*) description=${line#Description=} ;;
    esac
  done <<< "$details"

  # A unit already unloaded (or left loaded but inactive by systemd's
  # reset-failed implementation) is eligible only when this exact job record
  # carries evidence written after a verified cleanup. Missing evidence is
  # not inferred from absence in systemd.
  if [[ "$load_state" == not-found ||
    ( "$load_state" == loaded && "$active_state" == inactive && "$main_pid" == 0 ) ]]; then
    job_unit_cleanup_evidence verify "$file" "$unit" "$target" "$state" "$type" \
      "$started" "$finished" "$exit_code" "$message" || return 2
    return 0
  fi
  [[ "$load_state" == loaded && "$active_state" == failed && "$sub_state" == failed &&
    "$main_pid" == 0 && -n "$result" && "$exec_main_status" =~ ^[0-9]{1,3}$ &&
    ( "$exec_main_code" == exited || "$exec_main_code" == killed || "$exec_main_code" == dumped ) ]] || return 1
  if [[ "$type" == selfupdate ]]; then
    [[ "$description" == "$expected_description"* ]] || return 1
  else
    [[ "$description" == "$expected_description" ]] || return 1
  fi
  pending_jobs=$(systemctl list-jobs --no-legend --no-pager "$unit.service" 2>/dev/null) || return 1
  [[ -z "$pending_jobs" ]] || return 1

  # Match the persisted app result to the manager's actual terminal result.
  # A disagreement or an unrecognized systemd Result is not safe to clean.
  python3 - "$file" "$unit" "$target" "$state" "$type" "$started" "$finished" \
    "$exit_code" "$message" "$result" "$exec_main_code" "$exec_main_status" <<'PY' || return 1
import sys
from datetime import datetime
from pathlib import Path

(path, expected_unit, expected_target, expected_state, expected_type,
 started, finished, exit_code, message, result, exec_code, exec_status) = sys.argv[1:]
required = {
    "schema_version": "1",
    "unit": expected_unit,
    "target": expected_target,
    "state": expected_state,
    "type": expected_type,
    "started_at": started,
    "finished_at": finished,
    "exit_code": exit_code,
    "message": message,
}
try:
    values = {}
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        key, separator, value = line.partition("=")
        if separator and key in required:
            if key in values:
                raise ValueError("duplicate state field")
            values[key] = value
    if values != required:
        raise ValueError("state changed during cleanup validation")
    for value in (started, finished):
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            raise ValueError("timestamp lacks timezone")
    app_exit = int(exit_code)
    status = int(exec_status)
    if app_exit > 255 or status > 255:
        raise ValueError("exit status outside supported range")
except (OSError, UnicodeError, ValueError, TypeError):
    raise SystemExit(1)

if expected_state == "failed":
    valid = (result == "exit-code" and exec_code == "exited" and
             app_exit == status and app_exit != 0)
elif expected_state == "interrupted":
    if result == "signal":
        valid = (exec_code in {"killed", "dumped"} and 1 <= status <= 127 and
                 app_exit == 128 + status)
    elif result == "exit-code":
        valid = exec_code == "exited" and status != 0 and app_exit == status
    else:
        # refresh_running_jobs records an unclassified terminal systemd error
        # as exit 1. Keep this list narrow and do not infer success from it.
        valid = (result in {"timeout", "watchdog", "oom-kill", "resources", "protocol"} and
                 app_exit == 1 and
                 ((exec_code in {"killed", "dumped"} and 1 <= status <= 127) or
                  (exec_code == "exited" and status != 0)))
elif expected_state == "cancelled":
    valid = (message == "Job cancelled by user." and app_exit == 130 and
             ((result == "signal" and exec_code in {"killed", "dumped"} and 1 <= status <= 127) or
              (result == "exit-code" and exec_code == "exited" and status != 0)))
else:
    valid = False
raise SystemExit(0 if valid else 1)
PY

  # Unit results live in the manager, but the job log lives in journald and
  # remains addressable by _SYSTEMD_UNIT after the transient unit is unloaded.
  command -v journalctl >/dev/null 2>&1 || return 1
  journal_tail=$(journalctl --unit="$unit.service" --no-pager --quiet -n 1 -o cat 2>/dev/null) || return 1
  [[ -n "$journal_tail" ]] || return 1
  if ! systemctl reset-failed "$unit.service" >/dev/null 2>&1; then
    return 1
  fi
  verify_output=$(systemctl show "$unit.service" -p LoadState -p ActiveState -p MainPID 2>/dev/null) || verify_rc=$?
  (( verify_rc == 0 )) || return 1
  load_state=""; active_state=""; main_pid=""
  while IFS= read -r line; do
    case "$line" in
      LoadState=*) load_state=${line#LoadState=} ;;
      ActiveState=*) active_state=${line#ActiveState=} ;;
      MainPID=*) main_pid=${line#MainPID=} ;;
    esac
  done <<< "$verify_output"
  [[ "$main_pid" == 0 && ( "$load_state" == not-found ||
    ( "$load_state" == loaded && "$active_state" == inactive ) ) ]] || return 1
  job_unit_cleanup_evidence record "$file" "$unit" "$target" "$state" "$type" \
    "$started" "$finished" "$exit_code" "$message"
}

send_update_notification() {
  local status_file="${1:-$STATUS_MODEL_FILE}"
  local run_started_at="${2:-}"
  [[ -f "$STATUS_MODEL_SCRIPT" && -f "$status_file" ]] || return 0
  LOCAL_FILES=$(dirname -- "$status_file") \
    STATUS_MODEL_FILE="$status_file" \
    bash -c 'source "$1" && STATUS_MODEL_SEND_UPDATE_NOTIFICATION "$2" "$3" "$4"' \
      _ "$STATUS_MODEL_SCRIPT" "$status_file" "$UPDATE_CONFIG_FILE" "$run_started_at" || true
}

apply_pre_update_counts() {
  local status_file="${1:-$STATUS_MODEL_FILE}" baseline_file="$2" started_at="$3" run_id="${4:-}"
  [[ -f "$STATUS_MODEL_SCRIPT" && -f "$status_file" && -f "$baseline_file" ]] || return 0
  LOCAL_FILES=$(dirname -- "$status_file") \
    STATUS_MODEL_FILE="$status_file" \
    bash -c 'source "$1" && STATUS_MODEL_APPLY_PRE_UPDATE_COUNTS "$2" "$3" "$4"' \
      _ "$STATUS_MODEL_SCRIPT" "$baseline_file" "$started_at" "$run_id"
}

preserve_update_results() {
  local status_file="${1:-$STATUS_MODEL_FILE}" snapshot_file="$2" started_at="$3" run_id="${4:-}"
  [[ -f "$STATUS_MODEL_SCRIPT" && -f "$status_file" && -f "$snapshot_file" ]] || return 1
  LOCAL_FILES=$(dirname -- "$status_file") \
    STATUS_MODEL_FILE="$status_file" \
    bash -c 'source "$1" && STATUS_MODEL_PRESERVE_UPDATE_RESULTS "$2" "$3" "$4"' \
      _ "$STATUS_MODEL_SCRIPT" "$snapshot_file" "$started_at" "$run_id"
}

global_post_update_refresh_targets() {
  local status_file="$1" started_at="$2" run_id="$3"
  python3 - "$status_file" "$started_at" "$run_id" <<'PY'
import json
import re
import sys
from datetime import datetime

status_file, started_value, run_id = sys.argv[1:]
try:
    started = datetime.fromisoformat(started_value.replace("Z", "+00:00"))
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
if started.tzinfo is None or not isinstance(payload, dict) or not isinstance(payload.get("targets"), list):
    raise SystemExit(1)

operation_pattern = re.compile(r"uu-op-[A-Za-z0-9T_.:-]{8,160}")
node_pattern = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,62}")
guest_pattern = re.compile(r"[1-9][0-9]{2,8}")
external_pattern = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}")

for record in payload["targets"]:
    if not isinstance(record, dict):
        continue
    target_id = record.get("id")
    target_type = record.get("type")
    result = record.get("last_update")
    if not isinstance(target_id, str) or not isinstance(result, dict):
        continue
    if result.get("run_id") != run_id or result.get("status") not in {
        "success", "completed", "completed_with_warnings"
    }:
        continue
    pending = result.get("pending_before")
    if type(pending) is not int or pending <= 0:
        continue
    if (record.get("package_data_invalidated") is not True or
            record.get("package_mutation_in_progress") is not False):
        continue
    operation_id = record.get("package_mutation_operation_id")
    generation = record.get("package_mutation_generation")
    if (not isinstance(operation_id, str) or not operation_pattern.fullmatch(operation_id) or
            type(generation) is not int or generation < 1):
        continue
    try:
        result_time = datetime.fromisoformat(str(result.get("timestamp", "")).replace("Z", "+00:00"))
        invalidated_time = datetime.fromisoformat(
            str(record.get("package_data_invalidated_at", "")).replace("Z", "+00:00")
        )
    except (TypeError, ValueError):
        continue
    if (result_time.tzinfo is None or invalidated_time.tzinfo is None or
            result_time < started or result_time < invalidated_time):
        continue

    node = record.get("node")
    if target_type == "host":
        if (not isinstance(node, str) or not node_pattern.fullmatch(node) or
                target_id != f"host:{node}"):
            continue
    elif target_type in {"lxc", "vm"}:
        if not guest_pattern.fullmatch(target_id) or not isinstance(node, str) or not node_pattern.fullmatch(node):
            continue
    elif target_type == "external":
        if not external_pattern.fullmatch(target_id):
            continue
        node = ""
    else:
        continue
    print("\t".join((target_type, target_id, node, operation_id, str(generation))))
PY
}

refresh_completed_global_mutations() {
  local status_file="$1" started_at="$2" run_id="$3"
  local target_type target_id node operation_id generation refresh_rc failed=0 targets
  local -a check_command=()
  targets=$(global_post_update_refresh_targets "$status_file" "$started_at" "$run_id") || {
    printf 'Could not validate run-scoped targets for targeted post-update status refresh.\n' >&2
    return 1
  }
  [[ -n "$targets" ]] || return 0
  [[ -x "$CHECK_CLI" ]] || {
    printf 'Targeted post-update status refresh unavailable: check CLI is not executable.\n' >&2
    return 127
  }
  while IFS=$'\t' read -r target_type target_id node operation_id generation; do
    [[ -n "$target_id" ]] || continue
    case "$target_type" in
      host) check_command=("$CHECK_CLI" check-node "$node") ;;
      lxc|vm|external) check_command=("$CHECK_CLI" check "$target_id") ;;
      *) continue ;;
    esac
    printf 'Refreshing package status for completed mutation %s (operation %s, generation %s).\n' \
      "$target_id" "$operation_id" "$generation"
    if UU_CHECK_JOB_EXECUTION=true UU_DEFER_NOTIFICATION=true "${check_command[@]}" </dev/null; then
      refresh_rc=0
    else
      refresh_rc=$?
    fi
    if [[ "$refresh_rc" -ne 0 ]]; then
      printf 'Targeted post-update status refresh failed for %s (exit code %s); package data remains subject to existing freshness gates.\n' \
        "$target_id" "$refresh_rc" >&2
      failed=1
    fi
  done <<< "$targets"
  return "$failed"
}

trace_external_event() {
  [[ "${UU_EXTERNAL_LIFECYCLE_TRACE:-false}" == true ]] || return 0
  local checkpoint="$1" helper_rc="${2:-}" target_id="${3:-}"
  [[ -f "$STATUS_MODEL_SCRIPT" ]] || return 0
  LOCAL_FILES=$(dirname -- "$STATUS_MODEL_FILE") \
    STATUS_MODEL_FILE="$STATUS_MODEL_FILE" \
    UU_EXTERNAL_LIFECYCLE_TRACE=true \
    UU_EXTERNAL_LIFECYCLE_TRACE_FILE="${UU_EXTERNAL_LIFECYCLE_TRACE_FILE:-}" \
    bash -c 'source "$1" && STATUS_MODEL_TRACE_EVENT "$2" "$3" "$4"' \
      _ "$STATUS_MODEL_SCRIPT" "$checkpoint" "$target_id" "$helper_rc" || true
}

send_check_notification() {
  local status_file="${1:-$STATUS_MODEL_FILE}"
  [[ -f "$STATUS_MODEL_SCRIPT" && -f "$status_file" ]] || return 0
  LOCAL_FILES=$(dirname -- "$status_file") \
    STATUS_MODEL_FILE="$status_file" \
    bash -c 'source "$1" && STATUS_MODEL_SEND_NOTIFICATION "$2" "$3"' \
      _ "$STATUS_MODEL_SCRIPT" "$status_file" "$UPDATE_CONFIG_FILE" || true
}

notification_scope_kind() {
  if [[ "${UU_UPDATE_SCOPE:-}" == host || "$1" == host || "$1" == node-* ]]; then
    printf 'node'
  else
    printf 'target'
  fi
}

validate_status_target() {
  local status_file="$1" target="$2"
  [[ -f "$STATUS_MODEL_SCRIPT" ]] || return 87
  STATUS_MODEL_FILE="$status_file" STATUS_MODEL_RECORD_FILE="${status_file}.records.$$" \
    bash -c 'source "$1" && STATUS_MODEL_VALIDATE_TARGET_FILE "$2" "$3"' \
      _ "$STATUS_MODEL_SCRIPT" "$status_file" "$target"
}

# Keep only terminal job history.  This function is deliberately best-effort:
# retention must never change the result of the job that just completed.
job_remote_handoff_pending() {
  local unit="$1" reference lock lock_file lock_rc result=0
  reference=$(remote_ref_file "$unit")
  [[ -e "$reference" || -L "$reference" ]] || return 1
  for lock in "$reference.refresh.lock" "$reference.prune.lock"; do
    [[ ! -e "$lock" && ! -L "$lock" ]] || return 0
  done
  lock_file=$(remote_ref_lock_file "$unit") || return 0
  if [[ -e "$lock_file" ]]; then
    if flock -n -x -E 75 "$lock_file" true; then
      :
    else
      lock_rc=$?
      [[ "$lock_rc" -eq 75 ]] && return 0
      return 0
    fi
  fi
  if python3 - "$reference" "$unit" <<'PY'
import stat
import sys
from pathlib import Path

path = Path(sys.argv[1])
expected_unit = sys.argv[2]
try:
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode):
        raise ValueError("reference is not a regular file")
    values = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        key, separator, value = line.partition("=")
        if separator and key in {"unit", "status_refresh"}:
            if key in values:
                raise ValueError("duplicate reference field")
            values[key] = value
    if values.get("unit") != expected_unit:
        raise ValueError("reference identity is invalid")
    # Only an unambiguous terminal handoff is eligible for ordinary job
    # retention. Unknown/malformed status remains protected for reconciliation.
    if values.get("status_refresh") not in {"done", "retired"}:
        raise ValueError("handoff is not terminal")
except (OSError, UnicodeError, ValueError):
    raise SystemExit(0)
raise SystemExit(1)
PY
  then
    result=0
  else
    result=$?
  fi
  # Python exit 1 is the one affirmative response that this reference is
  # terminal. Interpreter/runtime errors must not make an unknown handoff
  # eligible for deletion.
  [[ "$result" -ne 1 ]]
}

cleanup_completed_jobs() {
  local retention="${MAX_COMPLETED_JOBS:-50}" file unit state started epoch index_file total remove_count
  [[ "$retention" =~ ^[0-9]+$ ]] || retention=50
  local retention_lock_fd
  exec {retention_lock_fd}>"$JOB_STATE_DIR/retention.lock" || return 0
  if ! flock -n "$retention_lock_fd"; then
    exec {retention_lock_fd}>&-
    return 0
  fi
  index_file=$(mktemp "$JOB_STATE_DIR/.retention.XXXXXX" 2>/dev/null) || {
    exec {retention_lock_fd}>&-
    return 0
  }
  shopt -s nullglob
  for file in "$JOB_STATE_DIR"/*.state; do
    state=$(state_value "$file" state)
    case "$state" in
      completed|completed_with_warnings|failed|interrupted|cancelled) ;;
      *) continue ;;
    esac
    unit=$(state_value "$file" unit)
    job_unit_active "$unit" && continue
    # A failed systemd unit is eligible for retention only after the terminal
    # application state, matching exit result, and journal query have been
    # verified and that exact unit has been reset. If proof is unavailable,
    # retain its state file for later reconciliation and diagnostics.
    cleanup_failed_job_unit "$file" || continue
    cleanup_interactive_runtime "$unit" || true
    # Preserve the job and its reference until a remote status handoff is
    # conclusively terminal. MAX_COMPLETED_JOBS applies only to reclaimable
    # history; pending or malformed handoffs remain available for recovery.
    job_remote_handoff_pending "$unit" && continue
    started=$(state_value "$file" started_at)
    epoch=$(date -u -d "$started" +%s 2>/dev/null || true)
    [[ "$epoch" =~ ^[0-9]+$ ]] || epoch=$(stat -c '%Y' "$file" 2>/dev/null || printf '0')
    printf '%020s\t%s\n' "$epoch" "$file" >> "$index_file" || true
  done
  total=$(wc -l < "$index_file" 2>/dev/null || printf '0')
  remove_count=$((total - retention))
  if (( remove_count > 0 )); then
    sort -n -k1,1 "$index_file" | head -n "$remove_count" |
      while IFS=$'\t' read -r _ file; do
        [[ -n "$file" && -f "$file" ]] || continue
        unit=${file##*/}; unit=${unit%.state}
        # Remote references have their own age-based retention and may still
        # contain independently useful handoff metadata. Do not delete one as
        # a side effect of pruning the local job record.
        rm -f -- "$file" 2>/dev/null || true
      done
  fi
  rm -f -- "$index_file" 2>/dev/null || true
  exec {retention_lock_fd}>&-
  [[ "${UU_SKIP_REMOTE_REF_CLEANUP:-false}" == true ]] || cleanup_remote_refs || true
  return 0
}

# A node run registered by a cluster update (record-remote) has a reference and
# cached state line here but no local job state, so local job retention does not
# reach it. Only references whose status handoff is already terminally imported
# or explicitly retired are eligible for normal age-based retention. Pending
# references remain available for recovery regardless of age or owner reachability.
cleanup_remote_ref() {
  local file="$1"
  local unit
  [[ -f "$file" && ! -L "$file" ]] || return 0
  unit=$(state_value "$file" unit 2>/dev/null || printf '')
  valid_unit "$unit" || return 0
  remote_ref_operation "$unit" prune cleanup
}

cleanup_remote_ref_locked() {
  local file="$1"
  local done_days="${UU_REMOTE_REF_DONE_DAYS:-7}"
  local unit refresh registered epoch now_epoch owner_node owner_host port workspace retired_at
  local remote_state_line_value remote_target remote_status remote_started remote_finished remote_exit
  local workspace_probe_rc
  [[ "$done_days" =~ ^[0-9]+$ ]] || done_days=7
  [[ -f "$file" && ! -L "$file" ]] || return 0
  unit=$(state_value "$file" unit 2>/dev/null || printf '')
  valid_unit "$unit" || return 0
  [[ -f "$JOB_STATE_DIR/$unit.state" ]] && return 0
  now_epoch=$(date -u +%s)
  refresh=$(state_value "$file" status_refresh 2>/dev/null || printf '')
  case "$refresh" in
    done)
      registered=$(state_value "$file" registered_at 2>/dev/null || printf '')
      epoch=$(date -u -d "$registered" +%s 2>/dev/null || true)
      [[ "$epoch" =~ ^[0-9]+$ ]] || return 0
      (( now_epoch - epoch > done_days * 86400 )) || return 0
      ;;
    retired)
      # Retired references have no remaining status work. Start their normal
      # terminal retention period when retirement was recorded, not when the
      # old operation was registered.
      retired_at=$(state_value "$file" status_refresh_at 2>/dev/null || printf '')
      epoch=$(date -u -d "$retired_at" +%s 2>/dev/null || true)
      [[ "$epoch" =~ ^[0-9]+$ ]] || return 0
      (( now_epoch - epoch > done_days * 86400 )) || return 0
      if [[ "$(state_value "$file" status_refresh_reason 2>/dev/null || printf '')" == superseded_operation ]]; then
        remote_reconciliation_context_valid "$file" || return 0
        workspace="$REMOTE_CONTEXT_WORKSPACE"
        [[ -n "$workspace" ]] || return 0
        owner_node="$REMOTE_CONTEXT_OWNER_NODE"
        owner_host="$REMOTE_CONTEXT_OWNER_HOST"
        port="$REMOTE_CONTEXT_PORT"
        remote_state_line_value=$(remote_state_line "$unit" \
          "$(state_value "$file" target 2>/dev/null || printf '')" \
          "$owner_node" "$owner_host" "$port") || return 0
        IFS=$'\t' read -r _ remote_target remote_status remote_started remote_finished remote_exit _ _ _ _ _ _ _ _ _ \
          <<< "$remote_state_line_value"
        case "$remote_status" in
          completed|completed_with_warnings|skipped|failed|interrupted|cancelled) ;;
          *) return 0 ;;
        esac
        if remote_workspace_probe "$owner_node" "$owner_host" "$port" "$workspace"; then
          remote_node_ssh "$owner_node" "$owner_host" "$port" \
            "rm -rf -- $(printf '%q' "$workspace")" >/dev/null 2>&1 || return 0
        else
          workspace_probe_rc=$?
          [[ "$workspace_probe_rc" -eq 1 ]] || return 0
        fi
      fi
      rm -f -- "$file" "$(remote_cache_file "$unit")" 2>/dev/null || true
      return 0
      ;;
    pending)
      # A pending reference is never pruned by age. Normal reconciliation
      # must either import its artifact or explicitly retire it after exact
      # terminal-worker evidence and positive artifact-loss proof.
      return 0
      ;;
    *) return 0 ;;
  esac
  rm -f -- "$file" "$(remote_cache_file "$unit")" 2>/dev/null || true
}

cleanup_remote_refs() {
  local file
  [[ -d "$REMOTE_REF_DIR" ]] || return 0
  shopt -s nullglob
  for file in "$REMOTE_REF_DIR"/*.ref; do
    cleanup_remote_ref "$file"
  done
  return 0
}

start_job() {
  local update_script="$1" target="$2" unit timestamp
  local conflict conflict_target conflict_unit interactive=false socket_path
  local identity_key identity_var identity_value
  local -a systemd_env=("--setenv=UU_JOB_STATE_DIR=$JOB_STATE_DIR")
  append_apprise_runtime_env systemd_env || return 78
  [[ -x "$update_script" ]] || { printf 'Update script is not executable: %s\n' "$update_script" >&2; return 1; }
  valid_target "$target" || { printf 'Unsupported target: %s\n' "$target" >&2; return 2; }
  command -v systemd-run >/dev/null 2>&1 || { printf 'systemd-run is required to start update jobs.\n' >&2; return 5; }
  [[ "$EUID" -eq 0 ]] || { printf 'Starting update jobs requires root.\n' >&2; return 2; }
  ensure_state_dir || { printf 'Cannot prepare job state directory: %s\n' "$JOB_STATE_DIR" >&2; return 1; }
  acquire_start_lock || { printf 'Could not acquire the job start lock.\n' >&2; return 1; }
  if conflict=$(running_job_conflict "$target"); then
    IFS=$'\t' read -r conflict_target conflict_unit <<< "$conflict"
    printf 'A job is already running for target %s (job: %s).\n' "$conflict_target" "$conflict_unit" >&2
    return 3
  fi
  systemd_env+=("--setenv=UU_DEFER_UPDATE_MAIL=true")
  [[ "${UU_TEMPORARY_WORKER:-false}" == true ]] &&
    systemd_env+=("--setenv=UU_TEMPORARY_WORKER=true")
  for identity_key in CONTROLLER_COMMIT WORKER_BUILD_METADATA INSTALLED_BUILD_METADATA; do
    identity_var="UU_${identity_key}"
    identity_value="${!identity_var-}"
    [[ -n "$identity_value" ]] || continue
    systemd_env+=("--setenv=$identity_var=$identity_value")
  done
  [[ "${UU_NONINTERACTIVE:-false}" == true ]] && systemd_env+=("--setenv=UU_NONINTERACTIVE=true")
  [[ "${UU_API_ACTION:-}" == update ]] && systemd_env+=(
    "--setenv=UU_API_ACTION=update"
    "--setenv=UU_API_REBOOT_ALLOWED=false"
  )
  if [[ -n "${UU_API_EXPECTED_TARGET_ID:-}" ]]; then
    for identity_key in ID KIND NODE LOCAL; do
      identity_var="UU_API_EXPECTED_TARGET_${identity_key}"
      identity_value="${!identity_var-}"
      [[ -n "$identity_value" ]] || continue
      systemd_env+=("--setenv=UU_API_EXPECTED_TARGET_${identity_key}=$identity_value")
    done
    for identity_key in HOST PORT USER IDENTITY_FILE; do
      identity_var="UU_API_EXPECTED_EXTERNAL_${identity_key}"
      identity_value="${!identity_var-}"
      [[ -n "$identity_value" ]] || continue
      systemd_env+=("--setenv=UU_API_EXPECTED_EXTERNAL_${identity_key}=$identity_value")
    done
  fi
  systemd_env+=("--setenv=UU_SINGLE_TARGET=true" \
    "--setenv=UU_SINGLE_TARGET_ID=$target" \
    "--setenv=UU_SINGLE_TARGET_KIND=$(notification_scope_kind "$target")")
  if [[ "${UU_DEFER_NOTIFICATION:-false}" == true ]]; then
    systemd_env+=("--setenv=UU_DEFER_NOTIFICATION=true")
  fi
  if [[ "${UU_EXTERNAL_BACKUP_OVERRIDE:-false}" == true ]]; then
    systemd_env+=("--setenv=UU_EXTERNAL_BACKUP_OVERRIDE=true")
  fi
  if [[ "${UU_UPDATE_SCOPE:-}" == host ]]; then
    systemd_env+=("--setenv=UU_UPDATE_SCOPE=host")
  fi
  # update.sh derives its own paths from UU_LOCAL_FILES, but its child
  # helpers still consume the legacy LOCAL_FILES variable.  Propagate both
  # values so an isolated update unit cannot fall back to /etc/ultimate-updater.
  [[ -n "${UU_LOCAL_FILES:-}" ]] && systemd_env+=(
    "--setenv=UU_LOCAL_FILES=$UU_LOCAL_FILES"
    "--setenv=LOCAL_FILES=$UU_LOCAL_FILES"
  )
  [[ -n "${UU_REMOTE_WORK_DIR:-}" ]] && systemd_env+=("--setenv=UU_REMOTE_WORK_DIR=$UU_REMOTE_WORK_DIR")
  [[ -n "${UU_PACKAGE_MUTATION_OPERATION_ID:-}" ]] && systemd_env+=("--setenv=UU_PACKAGE_MUTATION_OPERATION_ID=$UU_PACKAGE_MUTATION_OPERATION_ID")
  [[ -n "${UU_JOB_OPERATION_ID:-}" ]] && systemd_env+=("--setenv=UU_JOB_OPERATION_ID=$UU_JOB_OPERATION_ID")
  if [[ "${UU_UPDATE_PENDING_BEFORE_TARGET+x}" == x ]]; then
    systemd_env+=("--setenv=UU_UPDATE_PENDING_BEFORE_TARGET=$UU_UPDATE_PENDING_BEFORE_TARGET")
  fi
  if [[ "${UU_UPDATE_PENDING_BEFORE+x}" == x ]]; then
    systemd_env+=("--setenv=UU_UPDATE_PENDING_BEFORE=${UU_UPDATE_PENDING_BEFORE-}")
  fi
  [[ -n "${UU_TARGET_SELECTION_FILE:-}" ]] && systemd_env+=("--setenv=UU_TARGET_SELECTION_FILE=$UU_TARGET_SELECTION_FILE")
  [[ "$target" =~ ^[0-9]+$ ]] && systemd_env+=("--setenv=UU_POST_UPDATE_STATUS_CAPTURE=true")
  prepare_systemd_log_filters

  timestamp=$(date -u '+%Y%m%d-%H%M%S-%N')
  unit="${JOB_PREFIX}$(safe_unit_target "$target")-$timestamp-$BASHPID"
  if [[ "${UU_NONINTERACTIVE:-false}" != true && "${UU_JOB_INTERACTIVE:-false}" == true ]] && ! configured_headless_enabled; then
    [[ -x "$PTY_BRIDGE" ]] || { printf 'Interactive job bridge is not available: %s\n' "$PTY_BRIDGE" >&2; return 1; }
    interactive=true
    socket_path=$(interactive_socket "$unit")
    prepare_interactive_runtime "$unit" || return 1
  fi
  UU_JOB_INTERACTIVE="$interactive" write_state "$unit" "$target" running "$(now)" '' '' || return 1
  [[ "$interactive" == true ]] && systemd_env+=("--setenv=UU_JOB_INTERACTIVE=true")
  local -a job_command=("$RUNNER_PATH" run "$unit" "$target" "$update_script")
  if [[ "$interactive" == true ]]; then
    job_command=("$PTY_BRIDGE" --socket "$socket_path" -- "${job_command[@]}")
  fi
  if ! systemd-run --no-block --unit="$unit" --description="Ultimate Updater update for $target" \
    "${systemd_env[@]}" \
    "${SYSTEMD_LOG_FILTER_ARGS[@]}" \
    --property=Type=oneshot --property=SuccessExitStatus=10 --property=StandardOutput=journal \
    --property=StandardError=journal "${job_command[@]}"; then
    write_state "$unit" "$target" failed "$(state_value "$(state_file "$unit")" started_at)" "$(now)" 1 "systemd-run failed" || true
    cleanup_interactive_runtime "$unit" || true
    return 1
  fi
  printf 'Update job started\nTarget: %s\nJob: %s\nStatus: ultimate-updater status\nLogs: journalctl -u %s\n' \
    "$target" "$unit" "$unit"
}

# Classify the result written by the current update process instead of
# treating exit 10 as proof of a no-op.  Exit 10 is only safe to project as
# skipped when the same run left an explicit current target result.  A positive
# baseline with a terminal package state is a real mutation result; an
# incomplete package state is deliberately kept separate so a failed handoff
# cannot become either success or no-op.
classify_current_update_result() {
  local target="$1" started="$2"
  python3 - "$STATUS_MODEL_FILE" "$target" "$started" <<'PY'
import json
import sys
from datetime import datetime

status_file, target_id, started_value = sys.argv[1:]

def stamp(value):
    if not isinstance(value, str) or not value:
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
        return parsed if parsed.tzinfo is not None else None
    except (TypeError, ValueError):
        return None

try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    print("incomplete")
    raise SystemExit(0)

started_at = stamp(started_value)
targets = payload.get("targets") if isinstance(payload, dict) else None
record = next((item for item in targets or []
               if isinstance(item, dict) and str(item.get("id")) == target_id), None)
result = record.get("last_update") if isinstance(record, dict) else None
result_stamp = stamp(result.get("timestamp")) if isinstance(result, dict) else None
if started_at is None or result_stamp is None or result_stamp < started_at:
    print("incomplete")
    raise SystemExit(0)

status = str(result.get("status") or "").lower()
pending = result.get("pending_before")
valid_pending = isinstance(pending, int) and not isinstance(pending, bool)
if status == "unsupported":
    print("unsupported")
elif status == "skipped" and valid_pending and pending == 0 and \
        (not isinstance(result.get("skip_reason"), dict) or
         result["skip_reason"].get("code") in (None, "", "NO_UPDATES_AVAILABLE")):
    print("up_to_date")
elif status == "skipped" and isinstance(result.get("skip_reason"), dict) and \
        isinstance(result["skip_reason"].get("code"), str) and \
        result["skip_reason"].get("code"):
    # An explicit current policy/transport skip is neutral even when it has
    # no package baseline.  Without this provenance check, a deliberate
    # single-target skip would fall through to the incomplete/failure path.
    print("noop")
elif status == "skipped" and valid_pending and pending == 0:
    print("noop")
elif status in {"success", "completed", "completed_with_warnings"} and valid_pending and pending > 0:
    if status == "completed_with_warnings":
        print("positive_unconfirmed")
    elif record.get("package_data_invalidated") is False and \
         record.get("package_mutation_in_progress") is False:
        print("positive_confirmed")
    else:
        print("positive_unconfirmed")
else:
    print("incomplete")
PY
}

# The global runner has no single target id.  Only current result records are
# considered, and any current technical failure keeps the aggregate
# fail-closed.  A positive mutation must therefore outrank a neutral no-op,
# while an incomplete aggregate can never be rendered as skipped.
classify_current_global_update_result() {
  local started="$1" run_id="$2"
  python3 - "$STATUS_MODEL_FILE" "$started" "$run_id" <<'PY'
import json
import re
import sys
from datetime import datetime

status_file, started_value, expected_run_id = sys.argv[1:]

def stamp(value):
    if not isinstance(value, str) or not value:
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
        return parsed if parsed.tzinfo is not None else None
    except (TypeError, ValueError):
        return None

try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    print("incomplete")
    raise SystemExit(0)

started_at = stamp(started_value)
if started_at is None or not isinstance(payload, dict) or not isinstance(payload.get("targets"), list):
    print("incomplete")
    raise SystemExit(0)

results = []
intentional_skips = {
    "EXTERNAL_TARGET_FILTERED", "TEMPLATE_TARGET", "STOPPED_UPDATE_DISABLED",
    "RUNNING_UPDATE_DISABLED", "WINDOWS_UPDATES_DISABLED", "NO_SUPPORTED_TRANSPORT",
    "UPDATE_SKIPPED",
}
for record in payload["targets"]:
    if not isinstance(record, dict):
        continue
    result = record.get("last_update")
    result_stamp = stamp(result.get("timestamp")) if isinstance(result, dict) else None
    if (result_stamp is None or result_stamp < started_at or
            result.get("run_id") != expected_run_id):
        continue
    target_id = record.get("id")
    target_type = record.get("type")
    target_node = record.get("node")
    transport = record.get("transport")
    exit_code = result.get("exit_code")
    identity_valid = False
    if isinstance(target_id, str) and target_type == "host":
        identity_valid = bool(re.fullmatch(r"host:[A-Za-z0-9_.-]+", target_id) and
                              target_node == target_id.removeprefix("host:") and
                              transport in {"local", "ssh"})
    elif isinstance(target_id, str) and target_type in {"lxc", "vm"}:
        identity_valid = bool(re.fullmatch(r"[0-9]+", target_id) and
                              isinstance(target_node, str) and target_node and
                              transport in {"pct", "qga", "ssh"})
    elif isinstance(target_id, str) and target_type == "external":
        identity_valid = bool(re.fullmatch(r"[A-Za-z0-9_.-]+", target_id) and
                              target_node in (None, "") and transport == "ssh")
    if (not identity_valid or isinstance(exit_code, bool) or not isinstance(exit_code, int)):
        results.append("incomplete")
        continue
    status = str(result.get("status") or "").lower()
    pending = result.get("pending_before")
    valid_pending = isinstance(pending, int) and not isinstance(pending, bool)
    skip = result.get("skip_reason")
    skip_code = skip.get("code") if isinstance(skip, dict) else None
    if status == "unsupported" and exit_code == 10 and skip_code == "UNSUPPORTED_GUEST_OS":
        results.append("unsupported")
    elif status == "skipped" and exit_code == 10 and skip_code == "NO_UPDATES_AVAILABLE" and valid_pending and pending == 0:
        updates = record.get("updates")
        available = updates.get("available") if isinstance(updates, dict) else None
        checked = stamp(record.get("package_checked_at"))
        if (record.get("reachable") is True and record.get("check_status") in {"ok", "updates_available"} and
                checked is not None and checked >= started_at and type(available) is int and available == 0 and
                record.get("package_data_invalidated") is False and
                record.get("package_mutation_in_progress") is False):
            results.append("up_to_date")
        else:
            results.append("incomplete")
    elif status == "skipped" and exit_code == 10 and isinstance(skip_code, str) and skip_code in intentional_skips:
        results.append("noop")
    elif status == "completed_with_warnings" and exit_code == 0 and valid_pending and pending >= 0:
        results.append("warning")
    elif status in {"success", "completed"} and exit_code == 0 and valid_pending and pending > 0:
        if record.get("package_mutation_in_progress") is True:
            results.append("incomplete")
        elif (record.get("package_mutation_in_progress") is False and
              record.get("package_data_invalidated") is False):
            results.append("positive_confirmed")
        else:
            results.append("positive_unconfirmed")
    else:
        results.append("incomplete")

if not results or "incomplete" in results:
    print("incomplete")
elif "warning" in results:
    print("warning")
elif "positive_confirmed" in results:
    print("positive_confirmed")
elif "positive_unconfirmed" in results:
    print("positive_unconfirmed")
elif all(result == "up_to_date" for result in results):
    print("up_to_date")
else:
    print("noop")
PY
}

start_global_job() {
  local update_script="$1" unit timestamp target=all-systems
  local socket_path interactive=false
  local -a systemd_env=("--setenv=UU_JOB_STATE_DIR=$JOB_STATE_DIR")
  append_apprise_runtime_env systemd_env || return 78
  [[ -x "$update_script" ]] || { printf 'Update script is not executable: %s\n' "$update_script" >&2; return 1; }
  valid_global_target "$target" || return 2
  command -v systemd-run >/dev/null 2>&1 || { printf 'systemd-run is required to start update jobs.\n' >&2; return 5; }
  [[ "$EUID" -eq 0 ]] || { printf 'Starting update jobs requires root.\n' >&2; return 2; }
  ensure_state_dir || { printf 'Cannot prepare job state directory: %s\n' "$JOB_STATE_DIR" >&2; return 1; }
  acquire_start_lock || { printf 'Could not acquire the job start lock.\n' >&2; return 1; }
  if running_job_conflict "$target" >/dev/null; then
    printf 'A job is already running; the full update was not started.\n' >&2
    return 3
  fi
  systemd_env+=("--setenv=UU_DEFER_UPDATE_MAIL=true")
  [[ "${UU_NONINTERACTIVE:-false}" == true ]] && systemd_env+=("--setenv=UU_NONINTERACTIVE=true")
  [[ "${UU_API_ACTION:-}" == update ]] && systemd_env+=(
    "--setenv=UU_API_ACTION=update"
    "--setenv=UU_API_REBOOT_ALLOWED=false"
  )
  [[ -n "${UU_TARGET_SELECTION_FILE:-}" ]] && systemd_env+=("--setenv=UU_TARGET_SELECTION_FILE=$UU_TARGET_SELECTION_FILE")
  if [[ "${UU_DEFER_NOTIFICATION:-false}" == true ]]; then
    systemd_env+=("--setenv=UU_DEFER_NOTIFICATION=true")
  fi
  timestamp=$(date -u '+%Y%m%d-%H%M%S-%N')
  unit="${JOB_PREFIX}all-systems-$timestamp-$BASHPID"
  if [[ "${UU_EXTERNAL_LIFECYCLE_TRACE:-false}" == true ]]; then
    systemd_env+=("--setenv=UU_EXTERNAL_LIFECYCLE_TRACE=true" \
      "--setenv=UU_EXTERNAL_LIFECYCLE_TRACE_FILE=$JOB_STATE_DIR/$unit.external-lifecycle-trace.jsonl")
  fi
  prepare_systemd_log_filters
  if [[ "${UU_NONINTERACTIVE:-false}" != true && "${UU_JOB_INTERACTIVE:-false}" == true ]] && ! configured_headless_enabled; then
    [[ -x "$PTY_BRIDGE" ]] || { printf 'Interactive job bridge is not available: %s\n' "$PTY_BRIDGE" >&2; return 1; }
    interactive=true
    socket_path=$(interactive_socket "$unit")
    prepare_interactive_runtime "$unit" || return 1
  fi
  UU_JOB_INTERACTIVE="$interactive" write_state "$unit" "$target" running "$(now)" '' '' || return 1
  [[ "$interactive" == true ]] && systemd_env+=("--setenv=UU_JOB_INTERACTIVE=true")
  local -a job_command=("$RUNNER_PATH" run-global "$unit" "$update_script")
  if [[ "$interactive" == true ]]; then
    job_command=("$PTY_BRIDGE" --socket "$socket_path" -- "${job_command[@]}")
  fi
  if ! systemd-run --no-block --unit="$unit" --description="Ultimate Updater update for all systems" \
    "${systemd_env[@]}" \
    "${SYSTEMD_LOG_FILTER_ARGS[@]}" \
    --property=Type=oneshot --property=SuccessExitStatus=10 --property=StandardOutput=journal \
    --property=StandardError=journal "${job_command[@]}"; then
    write_state "$unit" "$target" failed "$(state_value "$(state_file "$unit")" started_at)" "$(now)" 1 "systemd-run failed" || true
    cleanup_interactive_runtime "$unit" || true
    return 1
  fi
  printf 'Update job started\nTarget: %s\nJob: %s\nStatus: ultimate-updater status\nLogs: journalctl -u %s\n' \
    "$target" "$unit" "$unit"
}

explicitly_unsupported_target_result() {
  local target="$1" started_at="$2"
  python3 - "${STATUS_MODEL_FILE:-}" "$target" "$started_at" <<'PY'
import json
import sys
from datetime import datetime

status_file, target, started_at = sys.argv[1:]
if not status_file:
    raise SystemExit(1)
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)

try:
    started = datetime.fromisoformat(started_at.replace("Z", "+00:00")) if started_at else None
except (TypeError, ValueError):
    started = None
identities = {str(target), f"guest:{target}", f"lxc:{target}", f"vm:{target}"}
for item in payload.get("targets", []) if isinstance(payload, dict) else []:
    if not isinstance(item, dict) or str(item.get("id")) not in identities:
        continue
    result = item.get("last_update")
    if not isinstance(result, dict) or result.get("status") != "unsupported":
        continue
    if started is not None:
        try:
            timestamp = datetime.fromisoformat(str(result.get("timestamp")).replace("Z", "+00:00"))
        except (TypeError, ValueError):
            continue
        if timestamp < started:
            continue
    raise SystemExit(0)
raise SystemExit(1)
PY
}

explicitly_unsupported_global_result() {
  local started_at="$1" run_id="$2"
  python3 - "${STATUS_MODEL_FILE:-}" "$started_at" "$run_id" <<'PY'
import json
import re
import sys
from datetime import datetime

status_file, started_value, expected_run_id = sys.argv[1:]
if (not status_file or
        not re.fullmatch(r"ultimate-updater-update-[A-Za-z0-9_.@:-]{1,180}", expected_run_id)):
    raise SystemExit(1)
try:
    with open(status_file, encoding="utf-8") as source:
        payload = json.load(source)
    started = datetime.fromisoformat(started_value.replace("Z", "+00:00"))
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
if started.tzinfo is None or not isinstance(payload, dict) or not isinstance(payload.get("targets"), list):
    raise SystemExit(1)

results = []
for item in payload["targets"]:
    if not isinstance(item, dict):
        continue
    result = item.get("last_update")
    if not isinstance(result, dict) or not result.get("timestamp"):
        continue
    try:
        timestamp = datetime.fromisoformat(str(result["timestamp"]).replace("Z", "+00:00"))
    except (TypeError, ValueError):
        continue
    if timestamp.tzinfo is None or timestamp < started or result.get("run_id") != expected_run_id:
        continue
    target_id = item.get("id")
    target_type = item.get("type")
    target_node = item.get("node")
    transport = item.get("transport")
    identity_valid = False
    if isinstance(target_id, str) and target_type == "host":
        identity_valid = bool(re.fullmatch(r"host:[A-Za-z0-9_.-]+", target_id) and
                              target_node == target_id.removeprefix("host:") and
                              transport in {"local", "ssh"})
    elif isinstance(target_id, str) and target_type in {"lxc", "vm"}:
        identity_valid = bool(re.fullmatch(r"[0-9]+", target_id) and
                              isinstance(target_node, str) and target_node and
                              transport in {"pct", "qga", "ssh"})
    elif isinstance(target_id, str) and target_type == "external":
        identity_valid = bool(re.fullmatch(r"[A-Za-z0-9_.-]+", target_id) and
                              target_node in (None, "") and transport == "ssh")
    skip = result.get("skip_reason")
    if (identity_valid and result.get("status") == "unsupported" and
            result.get("exit_code") == 10 and isinstance(skip, dict) and
            skip.get("code") == "UNSUPPORTED_GUEST_OS"):
        results.append("unsupported")
    else:
        results.append("incomplete")
raise SystemExit(0 if results and all(status == "unsupported" for status in results) else 1)
PY
}

run_job() {
  local unit="$1" target="$2" update_script="$3" file started exit_code lock_file
  local post_check_rc=0 post_check_message="" captured_status_file captured_status_rc unresolved_file unresolved_job terminal_state job_exit_code local_result_class
  valid_target "$target" || return 2
  UU_WORKER_EXECUTION_STARTED=true
  file=$(state_file "$unit")
  started=$(state_value "$file" started_at)
  if [[ "${UU_TEMPORARY_WORKER:-false}" == true ]]; then
    write_state "$unit" "$target" running "$started" '' '' \
      "$(state_value "$file" message 2>/dev/null || printf '')" update "${UU_JOB_SOURCE:-}" true || return 1
  fi
  command -v flock >/dev/null 2>&1 || {
    write_state "$unit" "$target" failed "$started" "$(now)" 5 "flock is unavailable"
    return 5
  }
  lock_file="$JOB_STATE_DIR/$target.lock"
  exec 9>"$lock_file" || {
    write_state "$unit" "$target" failed "$started" "$(now)" 1 "could not open target lock"
    return 1
  }
  if ! flock -n 9; then
    write_state "$unit" "$target" failed "$started" "$(now)" 75 "target update already locked"
    return 75
  fi
  if [[ "${UU_JOB_INTERACTIVE:-false}" == true ]]; then
    UU_JOB_UNIT="$unit" UU_DEFER_UPDATE_MAIL=true "$update_script" "$target"
  else
    UU_JOB_UNIT="$unit" UU_DEFER_UPDATE_MAIL=true "$update_script" "$target" </dev/null
  fi
  exit_code=$?
  job_exit_code="$exit_code"
  unresolved_file=$(windows_unresolved_file)
  if [[ -f "$unresolved_file" && "$exit_code" -ne 0 ]]; then
    unresolved_job=$(state_value "$unresolved_file" job_id 2>/dev/null || printf '')
    if [[ "$unresolved_job" =~ ^[A-Za-z0-9._-]+$ ]]; then
      rm -f -- "$unresolved_file"
      UU_GUEST_JOB_ID="$unresolved_job" write_state "$unit" "$target" unresolved "$started" '' '' \
        "Windows guest job $unresolved_job remains active or unknown; recovery required" || return 1
      printf 'Windows guest job unresolved: %s\n' "$unresolved_job" >&2
      return 0
    fi
  fi
  if cancel_requested "$unit"; then
    write_state "$unit" "$target" cancelled "$started" "$(now)" 130 "Job cancelled by user." || return 1
    cleanup_interactive_runtime "$unit" || true
    return 130
  fi
  terminal_state="failed"
  if [[ "$exit_code" -eq 0 ]]; then
    captured_status_file="${UU_REMOTE_WORK_DIR:-${UU_TEMP_STATE_DIR:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/temp}}/post-update-status.rc"
    if [[ "$target" =~ ^[0-9]+$ && -f "$captured_status_file" ]]; then
      captured_status_rc=$(cat "$captured_status_file" 2>/dev/null || printf '1')
      [[ "$captured_status_rc" =~ ^[0-9]+$ ]] || captured_status_rc=1
      post_check_rc="$captured_status_rc"
      post_check_message="post-update target status captured before lifecycle restore rc=$post_check_rc"
      if [[ "$post_check_rc" -eq 0 ]]; then
        printf 'Post-update status captured before lifecycle restore for %s.\n' "$target"
      else
        if [[ "$post_check_rc" -eq 89 ]]; then
          post_check_message="post-update status capture failed for $target: POST_UPDATE_CAPTURE_NOT_CHECKED (exit code $post_check_rc)"
          printf 'Post-update status capture failed for %s: POST_UPDATE_CAPTURE_NOT_CHECKED (exit code %s).\n' \
            "$target" "$post_check_rc" >&2
        else
          post_check_message="post-update status capture failed for $target (exit code $post_check_rc)"
          printf 'Post-update status capture failed for %s (exit code %s).\n' \
            "$target" "$post_check_rc" >&2
        fi
      fi
    elif [[ "$target" =~ ^[0-9]+$ ]]; then
      # Guest updates capture status while a temporarily started guest is
      # still reachable. Never fall back to a normal check here: that check
      # would apply CHECK_STOPPED_* after restore and start the guest again.
      post_check_rc=127
      post_check_message="post-update target status capture missing; no second guest lifecycle started"
      printf 'Post-update status capture missing for %s; no second guest lifecycle started.\n' "$target" >&2
    elif [[ "${UU_UPDATE_SCOPE:-}" == host || "$target" == host ]]; then
      if [[ -x "$CHECK_SCRIPT" ]]; then
        # Use the explicit node entry point.  The generic `host` command is
        # gated by CHECK_WITH_HOST and may therefore finish without a host
        # record on a remote owner node, even though a node refresh is
        # explicitly requested here.
        UU_DEFER_NOTIFICATION=true UU_CHECK_SCOPE=host STATUS_MODEL_PARTIAL=true \
          "$CHECK_SCRIPT" node-host </dev/null || post_check_rc=$?
      else
        post_check_rc=127
      fi
      post_check_message="post-update host status refresh rc=$post_check_rc"
    elif [[ -x "$CHECK_CLI" ]]; then
      UU_CHECK_JOB_EXECUTION=true UU_DEFER_NOTIFICATION=true "$CHECK_CLI" check "$target" </dev/null || post_check_rc=$?
      post_check_message="post-update target status refresh rc=$post_check_rc"
    else
      post_check_rc=127
      post_check_message="post-update target status refresh rc=127 (CLI unavailable)"
    fi
    if [[ "$post_check_rc" -ne 0 ]]; then
      terminal_state="completed_with_warnings"
      printf 'Post-update status refresh failed (exit code %s); update job completed with warnings.\n' "$post_check_rc" >&2
    else
      terminal_state="completed"
      printf 'Post-update status refresh completed successfully.\n'
    fi
    send_update_notification "$STATUS_MODEL_FILE" "$started"
  elif [[ "$exit_code" -eq "$UPDATE_WARNING_RC" ]]; then
    captured_status_file="${UU_REMOTE_WORK_DIR:-${UU_TEMP_STATE_DIR:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/temp}}/post-update-status.rc"
    captured_status_rc=""
    if [[ -f "$captured_status_file" ]]; then
      captured_status_rc=$(cat "$captured_status_file" 2>/dev/null || printf '')
      [[ "$captured_status_rc" =~ ^[0-9]+$ ]] || captured_status_rc=""
    fi
    local_result_class=$(classify_current_update_result "$target" "$started" 2>/dev/null || printf 'incomplete')
    case "$local_result_class" in
      positive_confirmed)
        job_exit_code=0
        if [[ "$captured_status_rc" == 0 ]]; then
          terminal_state="completed"
          post_check_message="post-update target status captured before lifecycle restore rc=0"
          printf 'Post-update status captured before lifecycle restore for %s.\n' "$target"
        else
          terminal_state="completed_with_warnings"
          post_check_message="positive package mutation recorded but post-update status capture was not confirmed"
          printf 'Update completed with warnings; positive package mutation was recorded but post-update status capture was not confirmed.\n' >&2
        fi
        send_update_notification "$STATUS_MODEL_FILE" "$started"
        ;;
      positive_unconfirmed)
        job_exit_code=0
        terminal_state="completed_with_warnings"
        post_check_message="positive package mutation recorded but terminal package handback is incomplete"
        printf 'Update completed with warnings; terminal package handback is incomplete.\n' >&2
        send_update_notification "$STATUS_MODEL_FILE" "$started"
        ;;
      noop)
        terminal_state="skipped"
        post_check_message="update skipped; no package mutation was required"
        printf 'Update job skipped; no package mutation was required.\n' >&2
        send_update_notification "$STATUS_MODEL_FILE" "$started"
        ;;
      up_to_date)
        terminal_state="completed"
        post_check_message="up to date; no package mutation was required"
        printf '✅ Up to date; no package mutation was required.\n'
        send_update_notification "$STATUS_MODEL_FILE" "$started"
        ;;
      unsupported)
        terminal_state="skipped"
        post_check_message="update skipped; target is unsupported"
        printf 'Update job skipped; target is unsupported.\n' >&2
        send_update_notification "$STATUS_MODEL_FILE" "$started"
        ;;
      *)
        # An exit-10 process without an explicit current result is not a
        # neutral outcome.  Do not turn a missing worker handback into either
        # success or no-op.
        job_exit_code=1
        terminal_state="failed"
        post_check_message="update result unavailable; refusing to classify the run as skipped"
        printf 'Update job failed; terminal package result was unavailable.\n' >&2
        send_update_notification "$STATUS_MODEL_FILE" "$started"
        ;;
    esac
  elif [[ "$exit_code" -eq "$UPDATE_UNSUPPORTED_RC" ]] &&
    explicitly_unsupported_target_result "$target" "$started"; then
    # A target-level unsupported result is a neutral policy outcome.  Only
    # classify it here when the status model proves that exact result for this
    # current job; transport, auth, baseline, and package failures stay failed.
    terminal_state="skipped"
    job_exit_code="$UPDATE_WARNING_RC"
    post_check_message="update skipped; target is unsupported"
    printf 'Update job skipped; target is unsupported.\n' >&2
    send_update_notification "$STATUS_MODEL_FILE" "$started"
  else
    send_update_notification "$STATUS_MODEL_FILE" "$started"
  fi
  if [[ "$job_exit_code" -eq 0 || "$job_exit_code" -eq "$UPDATE_WARNING_RC" ]]; then
    write_state "$unit" "$target" "$terminal_state" "$started" "$(now)" "$job_exit_code" "$post_check_message" || return 1
  else
    write_state "$unit" "$target" failed "$started" "$(now)" "$job_exit_code" "$post_check_message" || return 1
  fi
  if [[ -n "${UU_REMOTE_WORK_DIR:-}" && ( ! "$target" =~ ^[0-9]+$ || ! -f "$UU_REMOTE_WORK_DIR/post-update-status.rc" ) ]]; then
    rm -rf -- "$UU_REMOTE_WORK_DIR"
  fi
  cleanup_interactive_runtime "$unit" || true
  return "$job_exit_code"
}

global_selection_noop_marker_valid() {
  local unit="$1" directory marker status_file
  directory=$(job_runtime_dir "$unit") || return 1
  [[ "${UU_JOB_WORK_DIR:-}" == "$directory" && -d "$directory" && ! -L "$directory" ]] || return 1
  marker="$directory/cluster-selection-noop"
  [[ -f "$marker" && ! -L "$marker" ]] || return 1
  grep -Fqx 'schema_version=1' "$marker" && grep -Fqx 'reason=no-selected-targets' "$marker" || return 1
  # update.sh creates this provisionally for the Proxmox selection. External
  # targets are dispatched afterwards, so any current External result proves
  # that the global selection was not empty.
  python3 - "$STATUS_MODEL_FILE" "$unit" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(1)
targets = payload.get("targets") if isinstance(payload, dict) else None
if not isinstance(targets, list):
    raise SystemExit(1)
for target in targets:
    if not isinstance(target, dict) or target.get("type") != "external":
        continue
    result = target.get("last_update")
    if isinstance(result, dict) and result.get("run_id") == sys.argv[2]:
        raise SystemExit(1)
raise SystemExit(0)
PY
}

append_global_target_failures_to_error_log() {
  local unit="$1" runtime_dir error_log summary
  valid_unit "$unit" || return 2
  runtime_dir=$(job_runtime_dir "$unit") || return 2
  error_log="$runtime_dir/error.log"
  [[ "$runtime_dir" == "$JOB_STATE_DIR/runtime/$unit" && -d "$runtime_dir" &&
    ! -L "$runtime_dir" && ! -L "$JOB_STATE_DIR/runtime" &&
    ( ! -e "$error_log" || ( -f "$error_log" && ! -L "$error_log" ) ) ]] || return 1
  summary=$(python3 - "$STATUS_MODEL_FILE" "$unit" <<'PY'
import json
import re
import sys

path, run_id = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as source:
        payload = json.load(source)
except (OSError, ValueError, TypeError):
    raise SystemExit(0)
if not isinstance(payload, dict) or not isinstance(payload.get("targets"), list):
    raise SystemExit(0)
lines = []
for target in payload["targets"]:
    if not isinstance(target, dict):
        continue
    result = target.get("last_update")
    if not isinstance(result, dict) or result.get("run_id") != run_id or result.get("status") != "failed":
        continue
    ident, kind, node = target.get("id"), target.get("type"), target.get("node")
    if kind == "host":
        valid = isinstance(ident, str) and re.fullmatch(r"host:[A-Za-z0-9_.-]+", ident) and node == ident[5:]
    elif kind in {"lxc", "vm"}:
        valid = isinstance(ident, str) and re.fullmatch(r"[0-9]{1,9}", ident) and isinstance(node, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,62}", node)
    elif kind == "external":
        valid = isinstance(ident, str) and re.fullmatch(r"[A-Za-z0-9_.-]{1,128}", ident) and node in (None, "")
    else:
        valid = False
    code = "UPDATE_FAILED"
    detail = result.get("error") or result.get("lifecycle_error")
    if valid and isinstance(detail, dict) and isinstance(detail.get("code"), str) and re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", detail["code"]):
        code = detail["code"]
    exit_code = result.get("exit_code")
    if not valid or isinstance(exit_code, bool) or not isinstance(exit_code, int):
        continue
    safe_node = node if isinstance(node, str) and re.fullmatch(r"[A-Za-z0-9_.-]{1,63}", node) else "unknown"
    lines.append(f"Target update failed: id={ident} type={kind} node={safe_node} code={code} exit_code={exit_code}")
    if len(lines) >= 100:
        break
if lines:
    print(f"Global update target failures (run={run_id}):")
    print("\n".join(lines))
PY
) || return 1
  [[ -n "$summary" ]] || return 0
  {
    [[ ! -s "$error_log" ]] || printf '\n'
    printf '%s\n' "$summary"
  } >> "$error_log" || return 1
}

run_global_job() {
  local unit="$1" update_script="$2" target=all-systems file started exit_code lock_file
  local post_check_rc=0 preserve_rc=0 targeted_refresh_rc=0 post_check_message="" update_result_snapshot="" pre_update_snapshot="" terminal_state job_exit_code local_result_class global_result_class
  valid_unit "$unit" || return 2
  UU_WORKER_EXECUTION_STARTED=true
  valid_global_target "$target" || return 2
  file=$(state_file "$unit")
  started=$(state_value "$file" started_at)
  if [[ "${UU_TEMPORARY_WORKER:-false}" == true ]]; then
    write_state "$unit" "$target" running "$started" '' '' \
      "$(state_value "$file" message 2>/dev/null || printf '')" update "${UU_JOB_SOURCE:-}" true || return 1
  fi
  command -v flock >/dev/null 2>&1 || {
    write_state "$unit" "$target" failed "$started" "$(now)" 5 "flock is unavailable"
    return 5
  }
  lock_file="$JOB_STATE_DIR/$target.lock"
  exec 9>"$lock_file" || {
    write_state "$unit" "$target" failed "$started" "$(now)" 1 "could not open global target lock"
    return 1
  }
  if ! flock -n 9; then
    write_state "$unit" "$target" failed "$started" "$(now)" 75 "another global update is running"
    return 75
  fi
  if [[ -f "$STATUS_MODEL_FILE" ]]; then
    pre_update_snapshot=$(mktemp "${STATUS_MODEL_FILE}.pre-update.XXXXXX") || pre_update_snapshot=""
    if [[ -n "$pre_update_snapshot" ]]; then
      cp -- "$STATUS_MODEL_FILE" "$pre_update_snapshot" || {
        rm -f -- "$pre_update_snapshot"
        pre_update_snapshot=""
      }
    fi
  fi
  UU_JOB_UNIT="$unit" UU_DEFER_UPDATE_MAIL=true UU_UPDATE_RUN_ID="$unit" UU_UPDATE_RUN_STARTED_AT="$started" "$update_script"
  exit_code=$?
  job_exit_code="$exit_code"
  trace_external_event after_global_dispatch "$exit_code"
  if cancel_requested "$unit"; then
    [[ -z "$pre_update_snapshot" ]] || rm -f -- "$pre_update_snapshot"
    write_state "$unit" "$target" cancelled "$started" "$(now)" 130 "Job cancelled by user." || return 1
    cleanup_interactive_runtime "$unit" || true
    return 130
  fi
  if [[ "$exit_code" -eq "$UPDATE_WARNING_RC" ]] && global_selection_noop_marker_valid "$unit"; then
    # The updater proved that internal selection resolved to no target before
    # dispatch. Keep the aggregate as a true skipped job and avoid reconciling
    # unrelated remote references or running an all-system check.
    terminal_state=skipped
    post_check_message="cluster update skipped; no targets selected"
    printf 'Cluster update skipped; no selected targets were dispatched.\n'
    [[ -z "$pre_update_snapshot" ]] || rm -f -- "$pre_update_snapshot"
    send_update_notification "$STATUS_MODEL_FILE" "$started"
    write_state "$unit" "$target" "$terminal_state" "$started" "$(now)" \
      "$UPDATE_WARNING_RC" "$post_check_message" || return 1
    cleanup_interactive_runtime "$unit" || true
    return "$UPDATE_WARNING_RC"
  fi
  # Collect every completed remote result before deciding whether the global
  # update follows the success refresh path or the failure notification path.
  # This must not alter the authoritative global exit code.
  list_jobs >/dev/null 2>&1 || true
  trace_external_event after_remote_sync
  [[ -z "$pre_update_snapshot" ]] || apply_pre_update_counts "$STATUS_MODEL_FILE" "$pre_update_snapshot" "$started" "$unit" || true
  global_result_class=$(classify_current_global_update_result "$started" "$unit" 2>/dev/null || printf 'incomplete')
  if [[ "$exit_code" -eq "$UPDATE_WARNING_RC" ]]; then
    if [[ "$global_result_class" == positive_confirmed ]]; then
      # Exit 10 can be the aggregate of neutral targets plus a real, fully
      # reconciled mutation. Run the normal successful refresh/preservation
      # path instead of reporting an error or a warning for a clean success.
      exit_code=0
      job_exit_code=0
    fi
  elif [[ "$exit_code" -eq 0 && "$global_result_class" == incomplete ]]; then
    # A zero process status is not enough if this run has no complete,
    # identity-bound terminal result for its selected work.
    printf 'Global update returned success without a complete current result; refusing to finalize it as successful.\n' >&2
    exit_code=1
    job_exit_code=1
  fi
  if [[ "$exit_code" -ne 0 ]]; then
    trace_external_event before_targeted_post_check
    refresh_completed_global_mutations "$STATUS_MODEL_FILE" "$started" "$unit" || targeted_refresh_rc=$?
    trace_external_event after_targeted_post_check "$targeted_refresh_rc"
  fi
  terminal_state="failed"
  if [[ "$exit_code" -eq 0 ]]; then
    # The following full check is the inventory authority and must be allowed
    # to prune stale targets without a later import resurrecting them.
    if [[ -f "$STATUS_MODEL_FILE" ]]; then
      trace_external_event before_result_snapshot
      update_result_snapshot=$(mktemp "${STATUS_MODEL_FILE}.update-results.XXXXXX")
      cp -- "$STATUS_MODEL_FILE" "$update_result_snapshot"
      trace_external_event after_result_snapshot
    fi
    printf 'Post-update status refresh started for all systems.\n'
    trace_external_event before_post_check
    if [[ -x "$CHECK_CLI" ]]; then
      UU_CHECK_JOB_EXECUTION=true UU_DEFER_NOTIFICATION=true "$CHECK_CLI" check </dev/null || post_check_rc=$?
      post_check_message="post-update full status refresh rc=$post_check_rc"
    else
      post_check_rc=127
      post_check_message="post-update full status refresh rc=127 (CLI unavailable)"
    fi
    if [[ "$post_check_rc" -ne 0 ]]; then
      terminal_state="completed_with_warnings"
      printf 'Post-update status refresh failed (exit code %s); update job completed with warnings.\n' "$post_check_rc" >&2
    else
      terminal_state="completed"
      printf 'Post-update status refresh completed successfully.\n'
    fi
    if [[ "$global_result_class" == warning ]]; then
      terminal_state="completed_with_warnings"
      post_check_message="one or more selected targets completed with warnings; $post_check_message"
      printf 'One or more selected targets completed with warnings.\n' >&2
    fi
    trace_external_event after_post_check "$post_check_rc"
    preserve_rc=0
    trace_external_event before_preserve
    if [[ -n "$update_result_snapshot" ]]; then
      preserve_update_results "$STATUS_MODEL_FILE" "$update_result_snapshot" "$started" "$unit" || preserve_rc=$?
    else
      preserve_rc=1
    fi
    if [[ "$preserve_rc" -ne 0 ]]; then
      terminal_state="completed_with_warnings"
      printf 'Post-update result preservation failed (exit code %s).\n' "$preserve_rc" >&2
    fi
    [[ -z "$pre_update_snapshot" ]] || apply_pre_update_counts "$STATUS_MODEL_FILE" "$pre_update_snapshot" "$started" "$unit" || true
    trace_external_event after_preserve "$preserve_rc"
    [[ -z "$update_result_snapshot" ]] || rm -f -- "$update_result_snapshot"
    trace_external_event before_update_notification
    send_update_notification "$STATUS_MODEL_FILE" "$started"
  elif [[ "$exit_code" -eq "$UPDATE_WARNING_RC" ]]; then
    local_result_class="$global_result_class"
    case "$local_result_class" in
      positive_confirmed|positive_unconfirmed)
        # The aggregate returned the neutral code even though at least one
        # current target proves a positive mutation.  Keep the aggregate out
        # of skipped; a full post-update refresh will be performed by the
        # normal successful path only when the updater itself returns zero.
        job_exit_code=0
        terminal_state="completed_with_warnings"
        post_check_message="positive package mutation recorded; aggregate result requires post-update verification"
        printf 'Update completed with warnings; positive package mutation was recorded.\n' >&2
        trace_external_event before_update_notification
        send_update_notification "$STATUS_MODEL_FILE" "$started"
        ;;
      warning)
        job_exit_code=0
        terminal_state="completed_with_warnings"
        post_check_message="one or more selected targets completed with warnings"
        printf 'Update completed with warnings; inspect target results for details.\n' >&2
        trace_external_event before_update_notification
        send_update_notification "$STATUS_MODEL_FILE" "$started"
        ;;
      noop|unsupported)
        terminal_state="skipped"
        post_check_message="update skipped; no package mutation was required"
        printf 'Update job skipped; no package mutation was required.\n' >&2
        trace_external_event before_update_notification
        send_update_notification "$STATUS_MODEL_FILE" "$started"
        ;;
      up_to_date)
        terminal_state="completed"
        post_check_message="up to date; no package mutation was required"
        printf '✅ Up to date; no package mutation was required.\n'
        trace_external_event before_update_notification
        send_update_notification "$STATUS_MODEL_FILE" "$started"
        ;;
      *)
        job_exit_code=1
        terminal_state="failed"
        post_check_message="update result unavailable; refusing to classify the aggregate as skipped"
        printf 'Update job failed; terminal package result was unavailable.\n' >&2
        trace_external_event before_update_notification
        send_update_notification "$STATUS_MODEL_FILE" "$started"
        ;;
    esac
  elif [[ "$exit_code" -eq "$UPDATE_UNSUPPORTED_RC" ]] &&
    explicitly_unsupported_global_result "$started" "$unit"; then
    terminal_state="skipped"
    job_exit_code="$UPDATE_WARNING_RC"
    post_check_message="update skipped; all current target results are unsupported"
    printf 'Update job skipped; all current target results are unsupported.\n' >&2
    trace_external_event before_update_notification
    send_update_notification "$STATUS_MODEL_FILE" "$started"
  else
    trace_external_event before_update_notification
    send_update_notification "$STATUS_MODEL_FILE" "$started"
  fi
  if [[ "$targeted_refresh_rc" -ne 0 ]]; then
    if [[ -n "$post_check_message" ]]; then
      post_check_message+="; targeted post-update status refresh failed (exit code $targeted_refresh_rc)"
    else
      post_check_message="targeted post-update status refresh failed (exit code $targeted_refresh_rc)"
    fi
  fi
  append_global_target_failures_to_error_log "$unit" ||
    printf 'Could not append the current run target-failure summary to its isolated error log.\n' >&2
  [[ -z "$pre_update_snapshot" ]] || rm -f -- "$pre_update_snapshot"
  cleanup_interactive_runtime "$unit" || true
  if [[ "$job_exit_code" -eq 0 || "$job_exit_code" -eq "$UPDATE_WARNING_RC" ]]; then
    write_state "$unit" "$target" "$terminal_state" "$started" "$(now)" "$job_exit_code" "$post_check_message" || return 1
  else
    write_state "$unit" "$target" failed "$started" "$(now)" "$job_exit_code" "$post_check_message" || return 1
  fi
  return "$job_exit_code"
}

start_check_job() {
  local target="$1" cli="$2" mode="$3" unit timestamp
  local identity_key identity_var identity_value
  local -a systemd_env=("--setenv=UU_JOB_STATE_DIR=$JOB_STATE_DIR" "--setenv=UU_JOB_TYPE=check")
  append_apprise_runtime_env systemd_env || return 78
  [[ -x "$cli" ]] || { printf 'CLI is not executable: %s\n' "$cli" >&2; return 1; }
  valid_target "$target" || { printf 'Unsupported check target: %s\n' "$target" >&2; return 2; }
  [[ "$mode" == target || "$mode" == node || "$mode" == all ]] || return 2
  command -v systemd-run >/dev/null 2>&1 || { printf 'systemd-run is required to start check jobs.\n' >&2; return 5; }
  [[ "$EUID" -eq 0 ]] || { printf 'Starting check jobs requires root.\n' >&2; return 2; }
  ensure_state_dir || return 1
  acquire_start_lock || { printf 'Could not acquire the job start lock.\n' >&2; return 1; }
  if running_job_conflict "$target" >/dev/null; then
    printf 'A job is already running for target %s.\n' "$target" >&2
    return 3
  fi
  timestamp=$(date -u '+%Y%m%d-%H%M%S-%N')
  unit="${CHECK_PREFIX}$(safe_unit_target "$target")-$timestamp-$BASHPID"
  # Check helpers use LOCAL_FILES as their legacy-compatible runtime root,
  # while the controller and update jobs use UU_LOCAL_FILES.  Propagate both
  # names so an isolated/remote check cannot silently fall back to the
  # controller's installed configuration and transport overrides.
  [[ -n "${UU_LOCAL_FILES:-}" ]] && systemd_env+=("--setenv=UU_LOCAL_FILES=$UU_LOCAL_FILES" "--setenv=LOCAL_FILES=$UU_LOCAL_FILES")
  [[ -n "${UU_REMOTE_WORK_DIR:-}" ]] && systemd_env+=("--setenv=UU_REMOTE_WORK_DIR=$UU_REMOTE_WORK_DIR")
  [[ -n "${UU_JOB_SOURCE:-}" ]] && systemd_env+=("--setenv=UU_JOB_SOURCE=$UU_JOB_SOURCE")
  [[ "${UU_SCHEDULED_CHECK:-false}" == true ]] && systemd_env+=("--setenv=UU_SCHEDULED_CHECK=true")
  [[ "${UU_NONINTERACTIVE:-false}" == true ]] && systemd_env+=("--setenv=UU_NONINTERACTIVE=true")
  case "${UU_API_ACTION:-}" in
    check|check-all)
      systemd_env+=("--setenv=UU_API_ACTION=${UU_API_ACTION}")
      ;;
  esac
  if [[ -n "${UU_API_EXPECTED_TARGET_ID:-}" ]]; then
    for identity_key in ID KIND NODE LOCAL; do
      identity_var="UU_API_EXPECTED_TARGET_${identity_key}"
      identity_value="${!identity_var-}"
      [[ -n "$identity_value" ]] || continue
      systemd_env+=("--setenv=UU_API_EXPECTED_TARGET_${identity_key}=$identity_value")
    done
    for identity_key in HOST PORT USER IDENTITY_FILE; do
      identity_var="UU_API_EXPECTED_EXTERNAL_${identity_key}"
      identity_value="${!identity_var-}"
      [[ -n "$identity_value" ]] || continue
      systemd_env+=("--setenv=UU_API_EXPECTED_EXTERNAL_${identity_key}=$identity_value")
    done
  fi
  [[ "${UU_WINDOWS_HISTORY_ONLY:-false}" == true ]] && systemd_env+=("--setenv=UU_WINDOWS_HISTORY_ONLY=true")
  [[ -n "${UU_TARGET_SELECTION_FILE:-}" ]] && systemd_env+=("--setenv=UU_TARGET_SELECTION_FILE=$UU_TARGET_SELECTION_FILE")
  [[ "${UU_REMOTE_TRACE:-false}" == true ]] && systemd_env+=("--setenv=UU_REMOTE_TRACE=true")
  if [[ "$mode" == target || "$mode" == node ]]; then
    systemd_env+=("--setenv=UU_SINGLE_TARGET=true" \
      "--setenv=UU_SINGLE_TARGET_ID=$target" \
      "--setenv=UU_SINGLE_TARGET_KIND=$mode")
  fi
  prepare_systemd_log_filters
  local interactive=false socket_path
  if [[ "${UU_NONINTERACTIVE:-false}" != true && "${UU_JOB_INTERACTIVE:-false}" == true ]] && ! configured_headless_enabled; then
    [[ -x "$PTY_BRIDGE" ]] || { printf 'Interactive job bridge is not available: %s\n' "$PTY_BRIDGE" >&2; return 1; }
    interactive=true
    socket_path=$(interactive_socket "$unit")
    prepare_interactive_runtime "$unit" || return 1
  fi
  UU_JOB_TYPE=check UU_JOB_INTERACTIVE="$interactive" write_state "$unit" "$target" running "$(now)" '' '' || return 1
  [[ "$interactive" == true ]] && systemd_env+=("--setenv=UU_JOB_INTERACTIVE=true")
  local -a job_command=("$RUNNER_PATH" run-check "$unit" "$target" "$cli" "$mode")
  if [[ "$interactive" == true ]]; then
    job_command=("$PTY_BRIDGE" --socket "$socket_path" -- "${job_command[@]}")
  fi
  if ! systemd-run --no-block --unit="$unit" --description="Ultimate Updater check for $target" \
    "${systemd_env[@]}" "${SYSTEMD_LOG_FILTER_ARGS[@]}" --property=Type=oneshot --property=StandardOutput=journal \
    --property=StandardError=journal "${job_command[@]}"; then
    UU_JOB_TYPE=check write_state "$unit" "$target" failed "$(state_value "$(state_file "$unit")" started_at)" "$(now)" 1 "systemd-run failed" || true
    cleanup_interactive_runtime "$unit" || true
    return 1
  fi
  printf 'Check job started\nTarget: %s\nJob: %s\nStatus: ultimate-updater status\nLogs: journalctl -u %s\n' \
    "$target" "$unit" "$unit"
}

start_selfupdate_job() {
  local update_script="$1" branch="$2" unit timestamp target=selfupdate
  local -a systemd_env=("--setenv=UU_JOB_STATE_DIR=$JOB_STATE_DIR" "--setenv=UU_JOB_TYPE=selfupdate" "--setenv=UU_JOB_SOURCE=web-selfupdate")
  [[ -x "$update_script" ]] || { printf 'Update script is not executable: %s\n' "$update_script" >&2; return 1; }
  [[ "$branch" == master || "$branch" == beta || "$branch" == develop ]] || { printf 'Unsupported update branch: %s\n' "$branch" >&2; return 2; }
  command -v systemd-run >/dev/null 2>&1 || { printf 'systemd-run is required to start self-update jobs.\n' >&2; return 5; }
  [[ "$EUID" -eq 0 ]] || { printf 'Starting self-update jobs requires root.\n' >&2; return 2; }
  ensure_state_dir || return 1
  acquire_start_lock || { printf 'Could not acquire the job start lock.\n' >&2; return 1; }
  if running_job_conflict "$target" >/dev/null; then
    printf 'A self-update job is already running.\n' >&2
    return 3
  fi
  timestamp=$(date -u '+%Y%m%d-%H%M%S-%N')
  unit="${JOB_PREFIX}selfupdate-$timestamp-$BASHPID"
  prepare_systemd_log_filters
  UU_JOB_TYPE=selfupdate UU_JOB_SOURCE=web-selfupdate write_state "$unit" "$target" running "$(now)" '' '' || return 1
  if ! systemd-run --no-block --unit="$unit" --description="Ultimate Updater self-update ($branch)" \
    "${systemd_env[@]}" "${SYSTEMD_LOG_FILTER_ARGS[@]}" --property=Type=oneshot --property=StandardOutput=journal \
    --property=StandardError=journal "$RUNNER_PATH" run-selfupdate "$unit" "$branch" "$update_script"; then
    UU_JOB_TYPE=selfupdate UU_JOB_SOURCE=web-selfupdate write_state "$unit" "$target" failed "$(state_value "$(state_file "$unit")" started_at)" "$(now)" 1 "systemd-run failed" || true
    return 1
  fi
  printf 'Self-update job started\nBranch: %s\nJob: %s\nLogs: journalctl -u %s\n' "$branch" "$unit" "$unit"
}

run_selfupdate_job() {
  local unit="$1" branch="$2" update_script="$3" target=selfupdate file started exit_code lock_file
  valid_unit "$unit" || return 2
  [[ "$branch" == master || "$branch" == beta || "$branch" == develop ]] || return 2
  [[ -x "$update_script" ]] || return 1
  file=$(state_file "$unit")
  started=$(state_value "$file" started_at)
  lock_file="$JOB_STATE_DIR/selfupdate.lock"
  exec 9>"$lock_file" || { UU_JOB_TYPE=selfupdate write_state "$unit" "$target" failed "$started" "$(now)" 1 "could not open self-update lock"; return 1; }
  if ! flock -n 9; then
    UU_JOB_TYPE=selfupdate write_state "$unit" "$target" failed "$started" "$(now)" 75 "another self-update is running"
    return 75
  fi
  "$update_script" "$branch" -up </dev/null
  exit_code=$?
  if [[ "$exit_code" -eq 0 ]]; then
    UU_JOB_TYPE=selfupdate UU_JOB_SOURCE=web-selfupdate write_state "$unit" "$target" completed "$started" "$(now)" "$exit_code" || return 1
  else
    UU_JOB_TYPE=selfupdate UU_JOB_SOURCE=web-selfupdate write_state "$unit" "$target" failed "$started" "$(now)" "$exit_code" || return 1
  fi
  return "$exit_code"
}

REBOOT_PVE_OUTPUT=""
REBOOT_GUEST_PROBE_OUTPUT=""

reboot_shell_quote() {
  declare -F UU_SHELL_QUOTE_POSIX >/dev/null 2>&1 || return 78
  UU_SHELL_QUOTE_POSIX "$1"
}

reboot_run_pve_command() {
  local local_target="$1" host="$2" user="$3" port="$4" identity="$5" command_text="$6"
  local -a ssh_command
  if [[ "$local_target" == true ]]; then
    REBOOT_PVE_OUTPUT=$(timeout "${UU_REBOOT_PROBE_TIMEOUT:-30}" bash -c "$command_text" 2>&1)
    return $?
  fi
  ssh_command=(timeout "${UU_REBOOT_PROBE_TIMEOUT:-30}" ssh -q -o BatchMode=yes -o ConnectTimeout=5)
  [[ -z "$identity" ]] || ssh_command+=(-o IdentitiesOnly=yes -i "$identity")
  ssh_command+=(-p "$port" "$user@$host" "$command_text")
  REBOOT_PVE_OUTPUT=$("${ssh_command[@]}" 2>&1)
  return $?
}

reboot_windows_probe_encoded() {
  # shellcheck disable=SC2016 # PowerShell variables expand inside the guest, not in this Bash process.
  local script='$ErrorActionPreference="Stop"; $os=Get-CimInstance Win32_OperatingSystem; if (-not $os) { exit 44 }; $boot=$os.LastBootUpTime.ToUniversalTime().Ticks; try { $event=Get-WinEvent -FilterHashtable @{LogName="System"; Id=1074; StartTime=$os.LastBootUpTime} -MaxEvents 1 -ErrorAction Stop } catch { if ($_.FullyQualifiedErrorId -match "NoMatchingEventsFound") { $event=$null } else { exit 44 } }; if ($event) { Write-Output "UU_GUEST_UNSAFE|windows|shutdown-requested"; exit 41 }; Write-Output "UU_GUEST_READY|windows|$boot"'
  printf '%s' "$script" | python3 -c 'import base64,sys; print(base64.b64encode(sys.stdin.read().encode("utf-16le")).decode())'
}

reboot_probe_vm_ssh() {
  local target="$1" script="$2" windows="${3:-false}" profile
  local guest_host guest_user guest_port command_text output rc=0 quoted
  profile="$LOCAL_FILES/VMs/$target"
  [[ -f "$profile" && ! -L "$profile" ]] || return 3
  guest_host=$(awk -F'"' '/^IP=/ {print $2; exit}' "$profile")
  guest_user=$(awk -F'"' '/^USER=/ {print $2; exit}' "$profile")
  guest_port=$(awk -F'"' '/^SSH_VM_PORT=/ {print $2; exit}' "$profile")
  guest_user="${guest_user:-root}"
  guest_port="${guest_port:-22}"
  [[ "$guest_host" =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]*$ && "$guest_user" =~ ^[A-Za-z0-9._-]+$ &&
    "$guest_port" =~ ^[0-9]+$ && "$guest_port" -ge 1 && "$guest_port" -le 65535 ]] || return 3
  if declare -F INTERNAL_SSH_TARGET_STATE >/dev/null 2>&1; then
    INTERNAL_SSH_TARGET_STATE vm "$target" || return $?
    INTERNAL_SSH_RESOLVE_VM "$target" "$guest_host" "$guest_user" "$guest_port" || return 3
    [[ "${INTERNAL_SSH_ENABLED:-true}" == true ]] || return 3
    guest_host="${INTERNAL_SSH_HOST:-$guest_host}"
    guest_user="${INTERNAL_SSH_USER:-$guest_user}"
    guest_port="${INTERNAL_SSH_PORT:-$guest_port}"
    INTERNAL_SSH_USE_IDENTITY || return 3
  fi
  if [[ "$windows" == true ]]; then
    command_text="powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $script"
  else
    quoted=$(reboot_shell_quote "$script") || return $?
    command_text="sh -c $quoted"
  fi
  local -a ssh_command=(timeout "${UU_REBOOT_PROBE_TIMEOUT:-30}" ssh -q -o BatchMode=yes -o ConnectTimeout=5)
  [[ -z "${INTERNAL_SSH_IDENTITY_FILE:-}" ]] || ssh_command+=(-o IdentitiesOnly=yes -i "$INTERNAL_SSH_IDENTITY_FILE")
  ssh_command+=(-p "$guest_port" "$guest_user@$guest_host" "$command_text")
  output=$("${ssh_command[@]}" 2>&1; command_rc=$?; printf '\034'; exit "$command_rc") || rc=$?
  output="${output%$'\034'}"
  [[ "$rc" -eq 0 ]] || return "$rc"
  REBOOT_GUEST_PROBE_OUTPUT="$output"
}

reboot_guest_template_guard() {
  local kind="$1" target="$2" config="$3" rc
  if ! declare -F PROXMOX_GUEST_TEMPLATE_PARSE_CONFIG >/dev/null 2>&1; then
    PROXMOX_GUEST_TEMPLATE_STATE=unknown
    PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=runtime_unavailable
    return 44
  fi
  PROXMOX_GUEST_TEMPLATE_PARSE_CONFIG "$kind" "$target" "$config"
  rc=$?
  case "$rc" in
    0) return 0 ;;
    10) return 10 ;;
    *) return 46 ;;
  esac
}

reboot_guest_probe() {
  local target="$1" kind="$2" local_target="$3" host="$4" user="$5" port="$6" identity="$7"
  local script command_text quoted output rc=0 is_windows=false encoded qga_json guest_config
  script=$(PROXMOX_GUEST_LIFECYCLE_PROBE_SCRIPT) || return 44
  if [[ "$kind" == lxc ]]; then
    if ! reboot_run_pve_command "$local_target" "$host" "$user" "$port" "$identity" "pct config $target"; then
      PROXMOX_GUEST_TEMPLATE_STATE=unknown
      PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=config_read_failed
      return 46
    fi
    guest_config="$REBOOT_PVE_OUTPUT"
    reboot_guest_template_guard lxc "$target" "$guest_config" || return $?
    reboot_run_pve_command "$local_target" "$host" "$user" "$port" "$identity" "pct status $target" || return 44
    [[ "$REBOOT_PVE_OUTPUT" == 'status: running' ]] || return 41
    quoted=$(reboot_shell_quote "$script") || return $?
    command_text="pct exec $target -- env UU_GUEST_LIFECYCLE_CONTAINER=true sh -c $quoted"
    reboot_run_pve_command "$local_target" "$host" "$user" "$port" "$identity" "$command_text" || return 44
    output="$REBOOT_PVE_OUTPUT"
  else
    if ! reboot_run_pve_command "$local_target" "$host" "$user" "$port" "$identity" "qm config $target"; then
      PROXMOX_GUEST_TEMPLATE_STATE=unknown
      PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC=config_read_failed
      return 46
    fi
    guest_config="$REBOOT_PVE_OUTPUT"
    reboot_guest_template_guard vm "$target" "$guest_config" || return $?
    [[ "$guest_config" =~ ostype:[[:space:]]*win ]] && is_windows=true
    reboot_run_pve_command "$local_target" "$host" "$user" "$port" "$identity" "qm status $target" || return 44
    [[ "$REBOOT_PVE_OUTPUT" == 'status: running' ]] || return 41
    if [[ -f "$LOCAL_FILES/VMs/$target" ]] && declare -F INTERNAL_SSH_TARGET_STATE >/dev/null 2>&1 &&
      INTERNAL_SSH_TARGET_STATE vm "$target"; then
      if [[ "$is_windows" == true ]]; then encoded=$(reboot_windows_probe_encoded) || return 44; script="$encoded"; fi
      reboot_probe_vm_ssh "$target" "$script" "$is_windows" || return 44
      output="$REBOOT_GUEST_PROBE_OUTPUT"
    else
      reboot_run_pve_command "$local_target" "$host" "$user" "$port" "$identity" "qm agent $target ping" || return 44
      if [[ "$is_windows" == true ]]; then
        encoded=$(reboot_windows_probe_encoded) || return 44
        command_text="qm guest exec $target --synchronous 1 -- powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded"
      else
        quoted=$(reboot_shell_quote "$script") || return $?
        command_text="qm guest exec $target --synchronous 1 -- sh -c $quoted"
      fi
      reboot_run_pve_command "$local_target" "$host" "$user" "$port" "$identity" "$command_text" || return 44
      qga_json="$REBOOT_PVE_OUTPUT"
      output=$(python3 -c '
import base64,json,sys
raw=sys.stdin.read()
try:
    value=json.loads(raw)
    if isinstance(value,dict) and isinstance(value.get("data"),dict): value=value["data"]
    if value.get("exited") is not True or value.get("exitcode") != 0: raise ValueError()
    data=value.get("out-data", "")
    if not isinstance(data,str): raise ValueError()
    try: data=base64.b64decode(data,validate=True).decode()
    except Exception: pass
    sys.stdout.write(data)
    sys.stdout.write(chr(30))
except Exception:
    raise SystemExit(1)
' <<< "$qga_json") || return 44
      output="${output%$'\036'}"
    fi
  fi
  # PowerShell ends its lines with CRLF. Normalize only that line-ending pair;
  # a standalone CR inside a marker remains invalid and fails closed.
  output="${output//$'\r\n'/$'\n'}"
  while [[ "$output" == *$'\n' ]]; do output="${output%$'\n'}"; done
  grep -Eq '^UU_GUEST_READY\|(systemd|linux-non-systemd|freebsd|windows)\|[^[:space:]]+$' <<< "$output" || return 44
  REBOOT_GUEST_PROBE_OUTPUT="$output"
  return 0
}

wait_for_explicit_guest_reboot() {
  local target="$1" kind="$2" local_target="$3" host="$4" user="$5" port="$6" identity="$7" before="$8"
  local wait_limit="${UU_GUEST_REBOOT_WAIT_TIMEOUT:-600}" interval="${UU_GUEST_REBOOT_POLL_INTERVAL:-2}"
  local started="$SECONDS" marker rc
  [[ "$wait_limit" =~ ^[0-9]+$ ]] || wait_limit=600
  [[ "$interval" =~ ^[0-9]+([.][0-9]+)?$ ]] || interval=2
  while (( SECONDS - started < wait_limit )); do
    if reboot_guest_probe "$target" "$kind" "$local_target" "$host" "$user" "$port" "$identity"; then
      marker="${REBOOT_GUEST_PROBE_OUTPUT##*|}"
      if [[ -n "$marker" && "$marker" != "$before" ]]; then
        PROXMOX_TASK_GUARD_RECONCILE "$kind" "$target" "${UU_JOB_OPERATION_ID:-}" \
          "${UU_PROXMOX_TASK_OWNER_NODE:-}" "$marker" || return 44
        return 0
      fi
    else
      rc=$?
      [[ "$rc" == 41 || "$rc" == 44 ]] || return "$rc"
    fi
    sleep "$interval"
  done
  printf 'Explicit reboot did not return with a changed boot marker and verified guest readiness.\n' >&2
  return 124
}

start_reboot_job() {
  local target="$1" kind="$2" host="$3" user="$4" port="$5" identity="$6" local_target="$7" owner_node="${8:-}"
  local unit timestamp conflict identity_key identity_var identity_value operation_id
  local -a systemd_env=("--setenv=UU_JOB_STATE_DIR=$JOB_STATE_DIR" "--setenv=UU_JOB_TYPE=reboot"
    "--setenv=UU_LOCAL_FILES=$LOCAL_FILES" "--setenv=LOCAL_FILES=$LOCAL_FILES")
  valid_target "$target" || { printf 'Unsupported reboot target: %s\n' "$target" >&2; return 2; }
  [[ "$kind" == host || "$kind" == lxc || "$kind" == vm ]] || { printf 'Unsupported reboot target type.\n' >&2; return 2; }
  if [[ "$kind" != host && ! "$target" =~ ^[0-9]+$ ]]; then
    printf 'Guest reboot targets must be numeric.\n' >&2
    return 2
  fi
  [[ "$local_target" == true || "$local_target" == false ]] || return 2
  if [[ "$kind" != host ]]; then
    [[ "$owner_node" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]] || { printf 'Canonical guest owner node is required.\n' >&2; return 2; }
    if [[ "$local_target" == false ]] && ! remote_owner_identity_valid "$owner_node" "$host" "$port"; then
      printf 'Guest reboot transport does not match the canonical owner node.\n' >&2
      return 46
    fi
    if [[ "$local_target" == true ]]; then
      local local_node
      local_node=$(cluster_target_local_node 2>/dev/null || hostname -s 2>/dev/null || hostname 2>/dev/null)
      [[ "${owner_node,,}" == "${local_node,,}" ]] || {
        printf 'Guest reboot target is not owned by this canonical Proxmox node.\n' >&2
        return 46
      }
    fi
  fi
  [[ "$local_target" == true || ( -n "$host" && "$host" != *[!A-Za-z0-9_.:-]* && "$user" =~ ^[A-Za-z0-9._-]+$ && "$port" =~ ^[0-9]+$ && "$port" -ge 1 && "$port" -le 65535 ) ]] || return 2
  [[ -z "$identity" || ( "$identity" == /* && "$identity" != *[$'\r\n']* ) ]] || return 2
  command -v systemd-run >/dev/null 2>&1 || { printf 'systemd-run is required to start reboot jobs.\n' >&2; return 5; }
  [[ "$EUID" -eq 0 ]] || { printf 'Starting reboot jobs requires root.\n' >&2; return 2; }
  ensure_state_dir || return 1
  acquire_start_lock || { printf 'Could not acquire the job start lock.\n' >&2; return 1; }
  if conflict=$(running_job_conflict "$target"); then
    printf 'A job is already running for target %s.\n' "$target" >&2
    return 3
  fi
  [[ "${UU_API_ACTION:-}" == reboot ]] && systemd_env+=("--setenv=UU_API_ACTION=reboot")
  if [[ -n "${UU_API_EXPECTED_TARGET_ID:-}" ]]; then
    for identity_key in ID KIND NODE LOCAL; do
      identity_var="UU_API_EXPECTED_TARGET_${identity_key}"
      identity_value="${!identity_var-}"
      [[ -n "$identity_value" ]] || continue
      systemd_env+=("--setenv=UU_API_EXPECTED_TARGET_${identity_key}=$identity_value")
    done
  fi
  timestamp=$(date -u '+%Y%m%d-%H%M%S-%N')
  unit="${REBOOT_PREFIX}$(safe_unit_target "$target")-$timestamp-$BASHPID"
  operation_id="uu-op-$(date -u '+%Y%m%dT%H%M%S%N')-${BASHPID:-$$}-${RANDOM:-0}"
  UU_JOB_OPERATION_ID="$operation_id"
  UU_PROXMOX_TASK_OWNER_NODE="$owner_node"
  systemd_env+=("--setenv=UU_JOB_OPERATION_ID=$operation_id")
  [[ -z "$owner_node" ]] || systemd_env+=("--setenv=UU_PROXMOX_TASK_OWNER_NODE=$owner_node")
  UU_JOB_TYPE=reboot write_state "$unit" "$target" running "$(now)" '' '' || return 1
  if ! systemd-run --no-block --unit="$unit" --description="Ultimate Updater reboot for $target" \
      "${systemd_env[@]}" --property=Type=oneshot --property=StandardOutput=journal \
      --property=StandardError=journal "$RUNNER_PATH" run-reboot "$unit" "$target" "$kind" "$host" "$user" "$port" "$identity" "$local_target" "$owner_node"; then
    UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$(state_value "$(state_file "$unit")" started_at)" "$(now)" 1 "systemd-run failed" || true
    return 1
  fi
  printf 'Reboot job started\nTarget: %s\nJob: %s\nStatus: ultimate-updater status\nLogs: journalctl -u %s\n' \
    "$target" "$unit" "$unit"
}

run_reboot_job() {
  local unit="$1" target="$2" kind="$3" host="$4" user="$5" port="$6" identity="$7" local_target="$8" owner_node="${9:-}"
  local file started exit_code remote_command before_marker="" after_marker persisted_operation persisted_owner
  local -a command
  valid_unit "$unit" || return 2
  valid_target "$target" || return 2
  [[ "$kind" == host || "$kind" == lxc || "$kind" == vm ]] || return 2
  [[ "$local_target" == true || "$local_target" == false ]] || return 2
  [[ "$kind" == host || "$target" =~ ^[0-9]+$ ]] || return 2
  file=$(state_file "$unit")
  [[ -f "$file" && "$(state_value "$file" unit)" == "$unit" &&
    "$(state_value "$file" target)" == "$target" && "$(state_value "$file" type)" == reboot ]] || {
    printf 'Reboot job state does not match the requested target identity.\n' >&2
    return 46
  }
  started=$(state_value "$file" started_at)
  persisted_operation=$(state_value "$file" operation_id 2>/dev/null || true)
  persisted_owner=$(state_value "$file" owner_node 2>/dev/null || true)
  [[ "$persisted_operation" =~ ^uu-op-[A-Za-z0-9T_.:-]{8,160}$ &&
    ( -z "${UU_JOB_OPERATION_ID:-}" || "${UU_JOB_OPERATION_ID}" == "$persisted_operation" ) &&
    ( -z "$persisted_owner" || "$persisted_owner" == "$owner_node" ) ]] || {
    UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" 46 \
      "Reboot operation identity does not match its persisted job state" || true
    return 46
  }
  if [[ "$kind" != host ]]; then
    [[ "$owner_node" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]] || {
      UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" 46 "canonical guest owner node is missing" || true
      return 46
    }
    UU_PROXMOX_TASK_OWNER_NODE="$owner_node"
    export UU_PROXMOX_TASK_OWNER_NODE
    if [[ "$local_target" == true ]]; then
      local local_node
      local_node=$(cluster_target_local_node 2>/dev/null || hostname -s 2>/dev/null || hostname 2>/dev/null)
      [[ "${owner_node,,}" == "${local_node,,}" ]] || {
        UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" 46 "canonical local owner node mismatch" || true
        return 46
      }
    elif [[ ! "$host" =~ ^[A-Za-z0-9][A-Za-z0-9_.:-]*$ || ! "$user" =~ ^[A-Za-z0-9._-]+$ ||
      ! "$port" =~ ^[0-9]+$ || "$port" -lt 1 || "$port" -gt 65535 ||
      ( -n "$identity" && ( "$identity" != /* || "$identity" == *[$'\r\n']* ) ) ]] ||
      ! remote_owner_identity_valid "$owner_node" "$host" "$port"; then
      UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" 46 "canonical remote owner identity mismatch" || true
      return 46
    fi
  fi
  UU_JOB_OPERATION_ID="$persisted_operation"
  export UU_JOB_OPERATION_ID
  exec 9>"$JOB_STATE_DIR/$target.lock" || { UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" 1 "could not open target lock"; return 1; }
  if ! flock -n 9; then
    UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" 75 "target already locked"
    return 75
  fi
  if [[ "${UU_API_ACTION:-}" == reboot ]]; then
    if [[ "$kind" == host && "${UU_API_EXPECTED_TARGET_KIND:-}" != host ]]; then
      UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" 46 "API target identity mismatch" || true
      return 46
    fi
    if [[ "$kind" == host ]]; then
      [[ "${UU_API_EXPECTED_TARGET_ID:-}" == "host:${UU_API_EXPECTED_TARGET_NODE:-}" ]] || {
        UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" 46 "API target identity mismatch" || true
        return 46
      }
      if [[ "$local_target" == true ]]; then
        [[ "${UU_API_EXPECTED_TARGET_NODE:-}" == "$(hostname -s 2>/dev/null || hostname)" ]] || {
          UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" 46 "API target identity mismatch" || true
          return 46
        }
      else
        [[ "${UU_API_EXPECTED_TARGET_NODE:-}" == "$target" ]] || {
          UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" 46 "API target identity mismatch" || true
          return 46
        }
      fi
    fi
    if [[ "$kind" != host ]]; then
      if ! declare -f cluster_target_api_identity_matches >/dev/null 2>&1 ||
        ! cluster_target_api_identity_matches "$target" "${UU_API_EXPECTED_TARGET_KIND:-}" \
          "${UU_API_EXPECTED_TARGET_NODE:-}" "${UU_API_EXPECTED_TARGET_LOCAL:-remote}"; then
        UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" 46 "API target identity mismatch" || true
        return 46
      fi
    fi
  fi
  if [[ "$kind" == host ]]; then
    remote_command='systemctl reboot'
  elif [[ "$kind" == lxc ]]; then
    remote_command="pct reboot $target"
  else
    remote_command="qm reboot $target"
  fi
  if [[ "$kind" != host ]]; then
    if reboot_guest_probe "$target" "$kind" "$local_target" "$host" "$user" "$port" "$identity"; then
      :
    else
      exit_code=$?
      if [[ "$exit_code" == 10 && "${PROXMOX_GUEST_TEMPLATE_STATE:-}" == template ]]; then
        UU_JOB_TYPE=reboot write_state "$unit" "$target" skipped "$started" "$(now)" 10 \
          "TEMPLATE_TARGET: $kind $target is a Proxmox template; no reboot was issued" || true
        printf '⏩ Reboot skipped: %s %s is a Proxmox template.\n' "${kind^^}" "$target"
        return 0
      fi
      if [[ "$exit_code" == 46 && "${PROXMOX_GUEST_TEMPLATE_STATE:-}" == unknown ]]; then
        UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" 46 \
          "PROXMOX_GUEST_CONFIG_UNVERIFIED: no reboot was issued (${PROXMOX_GUEST_TEMPLATE_DIAGNOSTIC:-unknown configuration error})" || true
        printf 'Guest reboot was not started because the Proxmox configuration of %s %s could not be verified.\n' \
          "${kind^^}" "$target" >&2
        return 46
      fi
      UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" "${exit_code:-44}" \
        "Guest reboot cannot be verified before start; no reboot was issued" || true
      printf 'Guest reboot was not started because a reliable pre-reboot boot marker and readiness probe are unavailable.\n' >&2
      return "${exit_code:-44}"
    fi
    before_marker="${REBOOT_GUEST_PROBE_OUTPUT##*|}"
    if ! PROXMOX_TASK_GUARD_RECONCILE "$kind" "$target" "" "$owner_node" "$before_marker"; then
      UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" 44 \
        "A previous Proxmox task is not reconciled; reboot was not issued" || true
      printf 'Guest reboot was not started because a previous Proxmox task remains unresolved.\n' >&2
      return 44
    fi
    # shellcheck disable=SC2034 # target-runtime.sh reads this lifecycle context before persisting each PVE task.
    GUEST_LIFECYCLE_KIND="$kind"
    # shellcheck disable=SC2034
    GUEST_LIFECYCLE_TARGET="$target"
    # shellcheck disable=SC2034
    GUEST_LIFECYCLE_ORIGINAL_STATE=running
    # shellcheck disable=SC2034
    GUEST_LIFECYCLE_BOOT_MARKER="$before_marker"
    UU_PROXMOX_TASK_ORIGINAL_BOOT_MARKER="$before_marker"
    export UU_PROXMOX_TASK_ORIGINAL_BOOT_MARKER
  fi
  if [[ "$local_target" == true ]]; then
    command=(bash -c "$remote_command")
  else
    command=(ssh -q -o BatchMode=yes -o ConnectTimeout=5)
    [[ -n "$identity" ]] && command+=( -o IdentitiesOnly=yes -i "$identity" )
    command+=( -p "$port" "$user@$host" "$remote_command" )
  fi
  # A node disappears as soon as the accepted reboot starts.  Persist the
  # accepted state before issuing that one-way command; guest reboots use the
  # normal success-after-return path below.
  if [[ "$kind" == host ]]; then
    UU_JOB_TYPE=reboot write_state "$unit" "$target" completed "$started" "$(now)" 0 "Reboot initiated" || return 1
  fi
  if declare -F RUN_PROXMOX_COMMAND >/dev/null 2>&1; then
    if configured_debug_enabled; then
      DEBUG=true RUN_PROXMOX_COMMAND "${command[@]}"
    else
      DEBUG=false RUN_PROXMOX_COMMAND "${command[@]}"
    fi
  else
    if [[ "$kind" != host ]]; then
      printf 'Proxmox task synchronization helper is unavailable; refusing an unverified guest reboot.\n' >&2
      UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" 78 \
        "Proxmox task synchronization helper is unavailable" || true
      return 78
    fi
    "${command[@]}"
  fi
  exit_code=$?
  if [[ "$exit_code" -eq 0 ]]; then
    if [[ "$kind" == host ]]; then
      :
    else
      if wait_for_explicit_guest_reboot "$target" "$kind" "$local_target" "$host" "$user" "$port" "$identity" "$before_marker"; then
        after_marker="${REBOOT_GUEST_PROBE_OUTPUT##*|}"
        UU_JOB_TYPE=reboot write_state "$unit" "$target" completed "$started" "$(now)" 0 \
          "Reboot task completed; guest returned ready with a changed boot marker ($after_marker)"
      else
        exit_code=$?
        UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" "$exit_code" \
          "Reboot task completed, but guest reboot/readiness verification failed" || true
        return "$exit_code"
      fi
    fi
  else
    UU_JOB_TYPE=reboot write_state "$unit" "$target" failed "$started" "$(now)" "$exit_code" "Reboot command failed"
  fi
  return "$exit_code"
}

run_check_job() {
  local unit="$1" target="$2" cli="$3" mode="$4" file started exit_code lock_file interactive
  valid_unit "$unit" || return 2
  valid_target "$target" || return 2
  [[ -x "$cli" ]] || return 1
  file=$(state_file "$unit")
  started=$(state_value "$file" started_at)
  interactive=$(state_value "$file" interactive 2>/dev/null || printf 'false')
  lock_file="$JOB_STATE_DIR/$target.lock"
  exec 9>"$lock_file" || { UU_JOB_TYPE=check write_state "$unit" "$target" failed "$started" "$(now)" 1 "could not open target lock"; return 1; }
  if ! flock -n 9; then
    UU_JOB_TYPE=check write_state "$unit" "$target" failed "$started" "$(now)" 75 "target already locked"
    return 75
  fi
  case "$mode" in
    target)
      if [[ "$interactive" == true ]]; then UU_JOB_UNIT="$unit" UU_CHECK_JOB_EXECUTION=true "$cli" check "$target"; else UU_JOB_UNIT="$unit" UU_CHECK_JOB_EXECUTION=true "$cli" check "$target" </dev/null; fi ;;
    node)
      if [[ "$interactive" == true ]]; then UU_JOB_UNIT="$unit" UU_CHECK_JOB_EXECUTION=true "$cli" check-node "$target"; else UU_JOB_UNIT="$unit" UU_CHECK_JOB_EXECUTION=true "$cli" check-node "$target" </dev/null; fi ;;
    all)
      if [[ "$interactive" == true ]]; then UU_JOB_UNIT="$unit" UU_CHECK_JOB_EXECUTION=true "$cli" check; else UU_JOB_UNIT="$unit" UU_CHECK_JOB_EXECUTION=true "$cli" check </dev/null; fi ;;
  esac
  exit_code=$?
  if cancel_requested "$unit"; then
    write_state "$unit" "$target" cancelled "$started" "$(now)" 130 "Job cancelled by user." || return 1
    cleanup_interactive_runtime "$unit" || true
    return 130
  fi
  if [[ "$mode" == target || "$mode" == node ]]; then
    send_check_notification "$STATUS_MODEL_FILE"
  fi
  if [[ "$mode" != target && "$exit_code" -eq "$CHECK_WARNING_RC" ]]; then
    # Keep the normalized non-zero check result visible to API/UI consumers
    # while returning success to systemd for a completed job with warnings.
    UU_JOB_TYPE=check write_state "$unit" "$target" completed_with_warnings "$started" "$(now)" "$exit_code" "Check completed with warnings" || return 1
    return 0
  elif [[ "$exit_code" -eq 0 ]]; then
    UU_JOB_TYPE=check write_state "$unit" "$target" completed "$started" "$(now)" "$exit_code" || return 1
  else
    UU_JOB_TYPE=check write_state "$unit" "$target" failed "$started" "$(now)" "$exit_code" || return 1
  fi
  return "$exit_code"
}

recover_local_job() {
  local unit="$1" target="$2" update_script="$3" file state started exit_code guest_job_id
  valid_unit "$unit" || return 2
  valid_target "$target" || return 2
  [[ -x "$update_script" ]] || { printf 'Update script is not executable: %s\n' "$update_script" >&2; return 1; }
  file=$(state_file "$unit")
  [[ -f "$file" ]] || { printf 'Job not found: %s\n' "$unit" >&2; return 1; }
  state=$(state_value "$file" state)
  [[ "$state" == unresolved ]] || {
    printf 'Job is not unresolved: %s (%s)\n' "$unit" "$state" >&2
    return 3
  }
  started=$(state_value "$file" started_at)
  guest_job_id=$(state_value "$file" guest_job_id 2>/dev/null || printf '')
  [[ "$guest_job_id" =~ ^[A-Za-z0-9._-]+$ ]] || {
    printf 'Unresolved job has no valid guest job ID: %s\n' "$unit" >&2
    return 1
  }
  UU_WINDOWS_STATUS_ONLY_JOB_ID="$guest_job_id" \
    UU_WINDOWS_STATUS_ONLY_VM="$target" \
    "$update_script" >/dev/null
  exit_code=$?
  if [[ "$exit_code" -eq 0 ]]; then
    UU_GUEST_JOB_ID="$guest_job_id" write_state "$unit" "$target" completed "$started" "$(now)" 0 \
      "Windows guest job recovered from controller timeout" || return 1
  elif [[ "$exit_code" -eq 75 ]]; then
    UU_GUEST_JOB_ID="$guest_job_id" write_state "$unit" "$target" unresolved "$started" '' '' \
      "Windows guest job remains unresolved after recovery attempt" || return 1
  else
    UU_GUEST_JOB_ID="$guest_job_id" write_state "$unit" "$target" failed "$started" "$(now)" "$exit_code" \
      "Windows guest job recovery failed" || return 1
  fi
  return "$exit_code"
}

recover_remote_job() {
  local unit="$1" ref_line target owner_node owner_host port workspace runner remote_command
  ref_line=$(remote_ref_line "$unit") || { printf 'Remote job reference not found: %s\n' "$unit" >&2; return 1; }
  IFS=$'\t' read -r unit target owner_node owner_host port <<< "$ref_line"
  workspace=$(state_value "$(remote_ref_file "$unit")" workspace 2>/dev/null || true)
  if [[ -n "$workspace" ]]; then
    [[ "$workspace" =~ ^/tmp/ultimate-updater-update-node-[0-9]+-[0-9]+-[0-9]+$ ]] || return 1
    runner="$workspace/job-runner.sh"
    remote_command="exec env UU_LOCAL_FILES=$(printf '%q' "$workspace") UU_REMOTE_WORK_DIR=$(printf '%q' "$workspace") $(printf '%q' "$runner") recover-local $(printf '%q' "$unit") $(printf '%q' "$target") $(printf '%q' "$workspace/update.sh")"
  else
    runner="/etc/ultimate-updater/job-runner.sh"
    remote_command="exec $(printf '%q' "$runner") recover-local $(printf '%q' "$unit") $(printf '%q' "$target") /etc/ultimate-updater/update.sh"
  fi
  remote_node_ssh "$owner_node" "$owner_host" "$port" "$remote_command"
}

recover_job() {
  local unit="$1" file
  valid_unit "$unit" || { printf 'Invalid job ID: %s\n' "$unit" >&2; return 2; }
  file=$(state_file "$unit")
  if [[ -f "$file" ]]; then
    recover_local_job "$unit" "$(state_value "$file" target)" "${UU_RECOVERY_UPDATE_SCRIPT:-${UU_LOCAL_FILES:-/etc/ultimate-updater}/update.sh}"
  else
    recover_remote_job "$unit"
  fi
}

refresh_running_jobs() {
  local file unit target state active_state load_state sub_state result main_pid exec_main_code exec_main_status
  local started age_seconds type source show_rc systemd_details terminal_exit_code terminal_message
  local systemd_complete
  command -v systemctl >/dev/null 2>&1 || return 0
  shopt -s nullglob
  for file in "$JOB_STATE_DIR"/*.state; do
    unit=$(state_value "$file" unit)
    target=$(state_value "$file" target)
    state=$(state_value "$file" state)
    if [[ "$state" == running ]]; then
      source=$(state_value "$file" source 2>/dev/null || true)
      # A transient unit can be briefly invisible between the state file
      # write and systemd registering the unit.  Do not turn that startup
      # window into a false interrupted state.
      active_state=""
      load_state=""
      sub_state=""
      result=""
      main_pid=""
      exec_main_code=""
      exec_main_status=""
      show_rc=0
      systemd_details=$(systemctl show "$unit" -p ActiveState -p LoadState -p SubState -p MainPID \
        -p Result -p ExecMainCode -p ExecMainStatus 2>/dev/null) || show_rc=$?
      while IFS= read -r line; do
        case "$line" in
          ActiveState=*) active_state=${line#ActiveState=} ;;
          LoadState=*) load_state=${line#LoadState=} ;;
          SubState=*) sub_state=${line#SubState=} ;;
          MainPID=*) main_pid=${line#MainPID=} ;;
          Result=*) result=${line#Result=} ;;
          ExecMainCode=*) exec_main_code=${line#ExecMainCode=} ;;
          ExecMainStatus=*) exec_main_status=${line#ExecMainStatus=} ;;
        esac
      done <<< "$systemd_details"
      systemd_complete=false
      if (( show_rc == 0 )) && [[ -n "$active_state" && -n "$load_state" && -n "$sub_state" &&
        "$main_pid" =~ ^[0-9]+$ && -n "$result" && -n "$exec_main_code" &&
        "$exec_main_status" =~ ^[0-9]+$ ]]; then
        systemd_complete=true
      fi
      [[ "$systemd_complete" == true ]] || continue
      case "$active_state" in
        active|activating|deactivating) ;;
        failed|inactive|dead)
          if [[ "$main_pid" == 0 ]]; then
            started=$(state_value "$file" started_at)
            age_seconds=$(( $(date -u +%s) - $(date -u -d "$started" +%s 2>/dev/null || date -u +%s) ))
            if (( age_seconds >= 30 )); then
              type=$(state_value "$file" type)
              if cancel_requested "$unit"; then
                write_state "$unit" "$target" cancelled "$started" "$(now)" 130 "Job cancelled by user." "${type:-update}" "$source" true || true
              else
                terminal_exit_code=1
                case "$result:$exec_main_code" in
                  signal:killed|signal:dumped)
                    if [[ "$exec_main_status" =~ ^[0-9]{1,3}$ ]] && (( 10#$exec_main_status >= 1 && 10#$exec_main_status <= 127 )); then
                      terminal_exit_code=$((128 + 10#$exec_main_status))
                    fi
                    ;;
                  exit-code:exited)
                    if [[ "$exec_main_status" =~ ^[0-9]{1,3}$ ]] && (( 10#$exec_main_status <= 255 )); then
                      terminal_exit_code=$((10#$exec_main_status))
                      (( terminal_exit_code != 0 )) || terminal_exit_code=1
                    fi
                    ;;
                esac
                terminal_message="systemd unit terminated: ActiveState=${active_state}, SubState=${sub_state:-unknown}, MainPID=${main_pid:-unknown}, Result=${result:-unknown}, ExecMainCode=${exec_main_code:-unknown}, ExecMainStatus=${exec_main_status:-unknown}"
                if [[ "$result" == signal && "$exec_main_status" =~ ^[0-9]{1,3}$ ]] && (( 10#$exec_main_status >= 1 && 10#$exec_main_status <= 127 )); then
                  terminal_message+=" (signal exit ${terminal_exit_code})"
                fi
                write_state "$unit" "$target" interrupted "$started" "$(now)" "$terminal_exit_code" "$terminal_message" "${type:-update}" "$source" true || true
              fi
              cleanup_interactive_runtime "$unit" || true
            fi
          fi
          ;;
        *)
          if [[ -n "$load_state" && "$load_state" != loaded && "$main_pid" == 0 ]]; then
            started=$(state_value "$file" started_at)
            age_seconds=$(( $(date -u +%s) - $(date -u -d "$started" +%s 2>/dev/null || date -u +%s) ))
            if (( age_seconds >= 30 )); then
              type=$(state_value "$file" type)
              if cancel_requested "$unit"; then
                write_state "$unit" "$target" cancelled "$started" "$(now)" 130 "Job cancelled by user." "${type:-update}" "$source" true || true
              else
                terminal_exit_code=1
                if [[ "$result" == signal && "$exec_main_status" =~ ^[0-9]{1,3}$ ]] && (( 10#$exec_main_status >= 1 && 10#$exec_main_status <= 127 )); then
                  terminal_exit_code=$((128 + 10#$exec_main_status))
                elif [[ "$result" == exit-code && "$exec_main_status" =~ ^[0-9]{1,3}$ ]] && (( 10#$exec_main_status <= 255 )); then
                  terminal_exit_code=$((10#$exec_main_status))
                  (( terminal_exit_code != 0 )) || terminal_exit_code=1
                fi
                terminal_message="systemd unit is no longer active: ActiveState=${active_state:-unknown}, SubState=${sub_state:-unknown}, MainPID=${main_pid:-unknown}, Result=${result:-unknown}, ExecMainCode=${exec_main_code:-unknown}, ExecMainStatus=${exec_main_status:-unknown}"
                write_state "$unit" "$target" interrupted "$started" "$(now)" "$terminal_exit_code" "$terminal_message" "${type:-update}" "$source" true || true
              fi
              cleanup_interactive_runtime "$unit" || true
            fi
          fi
          ;;
      esac
    fi
  done
}

list_jobs() {
  local target_filter="${1:-}" newest_pending_file="" newest_pending_registered=""
  [[ -d "$JOB_STATE_DIR" ]] || return 0
  if [[ -z "$target_filter" ]]; then
    refresh_running_jobs
    cleanup_completed_jobs || true
  fi
  local file unit target state started finished exit_code owner_node owner_host port interactive socket_available socket_path refresh_ref refresh_state cached_file remote_state registered_at
  local remote_target remote_status remote_started remote_finished remote_exit cached_target remote_invocation_id remote_source cached_source
  shopt -s nullglob
  for file in "$JOB_STATE_DIR"/*.state; do
    unit=$(state_value "$file" unit)
    target=$(state_value "$file" target)
    [[ -z "$target_filter" || "$target" == "$target_filter" ]] || continue
    state=$(state_value "$file" state)
    started=$(state_value "$file" started_at)
    finished=$(state_value "$file" finished_at)
    exit_code=$(state_value "$file" exit_code)
    interactive=$(state_value "$file" interactive 2>/dev/null || printf 'false')
    socket_available=false
    if [[ "$interactive" == true ]]; then
      socket_path=$(state_value "$file" socket_path 2>/dev/null || interactive_socket "$unit")
      [[ -S "$socket_path" ]] && socket_available=true
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t\t%s\t%s\t%s\n' \
      "$unit" "$target" "$state" "$started" "$finished" "$exit_code" \
      "$(state_value "$file" type)" "$(state_value "$file" source)" "$interactive" "$socket_available"
  done
  if [[ -n "$target_filter" ]]; then
    for file in "$REMOTE_REF_DIR"/*.ref; do
      target=$(state_value "$file" target 2>/dev/null || printf '')
      [[ "$target" == "$target_filter" ]] || continue
      refresh_state=$(state_value "$file" status_refresh 2>/dev/null || printf '')
      [[ "$refresh_state" == pending ]] || continue
      registered_at=$(state_value "$file" registered_at 2>/dev/null || printf '')
      if [[ -z "$newest_pending_registered" || "$registered_at" > "$newest_pending_registered" ]]; then
        newest_pending_file="$file"
        newest_pending_registered="$registered_at"
      fi
    done
  fi
  shopt -s nullglob
  for file in "$REMOTE_REF_DIR"/*.ref; do
    unit=$(state_value "$file" unit)
    target=$(state_value "$file" target)
    [[ -z "$target_filter" || "$target" == "$target_filter" ]] || continue
    owner_node=$(state_value "$file" owner_node)
    owner_host=$(state_value "$file" owner_host)
    port=$(state_value "$file" port)
    [[ -n "$unit" && -n "$target" && -n "$owner_node" && -n "$owner_host" && -n "$port" ]] || continue
    remote_reconciliation_context_valid "$file" || continue
    owner_node="$REMOTE_CONTEXT_OWNER_NODE"
    owner_host="$REMOTE_CONTEXT_OWNER_HOST"
    port="$REMOTE_CONTEXT_PORT"
    refresh_state=$(state_value "$file" status_refresh 2>/dev/null || printf '')
    if [[ -n "$target_filter" && "$refresh_state" == pending && "$file" != "$newest_pending_file" ]]; then
      # A scoped status read may see stale pending references for the same
      # target. Only the newest reference can represent the current
      # single-flight operation; leave older references untouched.
      continue
    fi
    if [[ "$refresh_state" == "done" || "$refresh_state" == "retired" ]]; then
      # Use the controller reference's logical target, not the worker-local
      # label. A temporary host worker records target=host while the
      # controller reference is node-nodeX.
      cached_file=$(remote_cache_file "$unit")
      if remote_state=$(remote_cached_state_line "$unit" "$cached_file"); then
        IFS=$'\t' read -r _ cached_target remote_status remote_started remote_finished remote_exit _ _ cached_source _ _ remote_invocation_id _ _ _ <<< "$remote_state"
        remote_source="$cached_source"
        if [[ "$target" == node-* && "$cached_target" != host && "$cached_target" != "$target" ||
              "$target" != node-* && "$cached_target" != "$target" ]]; then
          remote_state=$(printf '%s\t%s\tremote_unavailable\t%s\t\t\t%s' \
            "$unit" "$target" "$(state_value "$file" registered_at)" "$owner_node")
          remote_status=remote_unavailable
        else
          remote_state=$(awk -F '\t' -v wanted="$target" 'BEGIN { OFS="\t" } {$2=wanted; print}' <<< "$remote_state")
        fi
      else
        remote_state=$(printf '%s\t%s\tremote_unavailable\t%s\t\t\t%s' \
          "$unit" "$target" "$(state_value "$file" registered_at)" "$owner_node")
        remote_status=remote_unavailable
      fi
      if [[ "$remote_status" == completed || "$remote_status" == completed_with_warnings ||
            "$remote_status" == skipped || "$remote_status" == failed || "$remote_status" == interrupted ||
            "$remote_status" == unresolved ]]; then
        refresh_remote_target_status "$unit" "$owner_node" "$target" "$remote_status" \
          "$remote_started" "$remote_invocation_id" "$remote_source"
        refresh_ref=$(remote_ref_file "$unit")
        if [[ "$(state_value "$refresh_ref" status_refresh)" == "done" ]] &&
          remote_ref_sync_last_update_allowed "$unit"; then
          sync_remote_last_update "$target" "$remote_status" "$remote_finished" "$remote_exit" "$refresh_ref" || true
        fi
      fi
      printf '%s\n' "$remote_state"
      continue
    fi
    remote_state=$(remote_state_line "$unit" "$target" "$owner_node" "$owner_host" "$port")
    printf '%s\n' "$remote_state"
    IFS=$'\t' read -r _ remote_target remote_status remote_started remote_finished remote_exit _ \
      _ remote_source _ _ remote_invocation_id _ _ _ <<< "$remote_state"
    if [[ "$remote_status" == completed || "$remote_status" == completed_with_warnings ||
          "$remote_status" == skipped || "$remote_status" == failed ||
          "$remote_status" == interrupted || "$remote_status" == unresolved ]]; then
      refresh_remote_target_status "$unit" "$owner_node" "$remote_target" "$remote_status" "$remote_started" \
        "$remote_invocation_id" "$remote_source"
    fi
    # Never project the controller's old last_update merely because the
    # remote job reached a terminal process state.  The current worker status
    # artifact must have been imported successfully first; otherwise the
    # controller remains fail-closed and the reference stays retryable.
    refresh_ref=$(remote_ref_file "$unit")
    if [[ "$(state_value "$refresh_ref" status_refresh)" == "done" ]] &&
      remote_ref_sync_last_update_allowed "$unit"; then
      sync_remote_last_update "$remote_target" "$remote_status" "$remote_finished" "$remote_exit" "$refresh_ref" || true
    fi
  done
}

maintain_local_jobs() {
  local maintenance_lock_fd
  mkdir -p "$JOB_STATE_DIR" || return 1
  exec {maintenance_lock_fd}>"$JOB_STATE_DIR/local-maintenance.lock" || return 1
  flock -n "$maintenance_lock_fd" || return 0
  # HTTP-triggered maintenance may reconcile local systemd-backed records and
  # retention only. Remote references are intentionally left to the existing
  # bounded remote reconciler and must never cause SSH from this action.
  UU_SKIP_REMOTE_REF_CLEANUP=true
  refresh_running_jobs
  cleanup_completed_jobs || true
}

list_jobs_cached() {
  [[ -d "$JOB_STATE_DIR" ]] || return 0
  # This command is the synchronous WebUI/API read path. It reads all local
  # state and remote cache files in one interpreter pass; systemd, journald,
  # retention and SSH work are deliberately performed elsewhere.
  python3 - "$JOB_STATE_DIR" "$REMOTE_REF_DIR" "$INTERACTIVE_RUNTIME_DIR" <<'PY'
import hashlib
import re
import sys
from datetime import datetime, timezone
from pathlib import Path

state_dir, remote_dir, interactive_dir = map(Path, sys.argv[1:])
unit_pattern = re.compile(r"^ultimate-updater-(?:update|check|reboot)-[A-Za-z0-9_.-]+$")
unsafe = re.compile(r"[\t\r\n]")
cached_unsafe = re.compile(r"[\r\n\x00-\x08\x0b-\x1f\x7f]")

def fields(path, first=False):
    values = {}
    try:
        with path.open("r", encoding="utf-8") as source:
            for line in source:
                key, separator, value = line.rstrip("\n").partition("=")
                if not separator:
                    continue
                if first:
                    values.setdefault(key, value)
                else:
                    if key in values:
                        return None
                    values[key] = value
    except (OSError, UnicodeError):
        return None
    return values

def safe(value):
    return not unsafe.search(value or "")

def unresolved(unit, path):
    try:
        started = datetime.fromtimestamp(path.stat().st_mtime, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    except OSError:
        started = ""
    print("\t".join((unit, "unknown", "unresolved", started, "", "", "update", "", "false", "false")))

try:
    local_files = sorted(state_dir.glob("*.state"))
except OSError:
    raise SystemExit(1)
for path in local_files:
    unit_from_name = path.name[:-6]
    if not unit_pattern.fullmatch(unit_from_name):
        continue
    values = fields(path)
    if (values is None or values.get("unit") != unit_from_name or
            not values.get("target") or not values.get("state") or
            any(not safe(values.get(key, "")) for key in (
                "unit", "target", "state", "started_at", "finished_at", "exit_code",
                "type", "source", "interactive", "socket_path"))):
        unresolved(unit_from_name, path)
        continue
    unit = values["unit"]
    target = values["target"]
    state = values["state"]
    started = values.get("started_at", "")
    finished = values.get("finished_at", "")
    exit_code = values.get("exit_code", "")
    job_type = values.get("type", "")
    source = values.get("source", "")
    interactive = values.get("interactive", "false").lower() == "true"
    socket_available = False
    if interactive:
        socket_path = values.get("socket_path")
        if not socket_path:
            digest = hashlib.sha256(unit.encode()).hexdigest()[:16]
            socket_path = str(interactive_dir / digest / "control.sock")
        try:
            socket_available = Path(socket_path).is_socket()
        except OSError:
            pass
    print("\t".join((unit, target, state, started, finished, exit_code, job_type, "",
                    source, str(interactive).lower(), str(socket_available).lower())))

try:
    remote_files = sorted(remote_dir.glob("*.ref"))
except OSError:
    raise SystemExit(1)
for path in remote_files:
    unit_from_name = path.name[:-4]
    if not unit_pattern.fullmatch(unit_from_name):
        continue
    values = fields(path, first=True)
    if values is None:
        continue
    unit = values.get("unit", "")
    target = values.get("target", "")
    owner_node = values.get("owner_node", "")
    owner_host = values.get("owner_host", "")
    port = values.get("port", "")
    registered = values.get("registered_at", "")
    if (unit != unit_from_name or not target or not owner_node or not owner_host or
            not port or any(not safe(value) for value in
                            (unit, target, owner_node, owner_host, port, registered))):
        continue
    cache = remote_dir / f"{unit}.cache"
    try:
        with cache.open("r", encoding="utf-8") as source:
            cached = source.readline().rstrip("\r\n")
    except (OSError, UnicodeError):
        cached = ""
    if cached.startswith(unit + "\t") and not cached_unsafe.search(cached):
        print(cached)
    else:
        print("\t".join((unit, target, "remote_unavailable", registered, "", "", owner_node)))
PY
}

reconcile_remote_all() {
  local file unit
  mkdir -p "$JOB_STATE_DIR" || return 1
  shopt -s nullglob
  for file in "$REMOTE_REF_DIR"/*.ref; do
    [[ "$(state_value "$file" status_refresh 2>/dev/null || printf '')" == pending ]] || continue
    unit=$(state_value "$file" unit)
    [[ -n "$unit" ]] || continue
    reconcile_remote_job "$unit" >/dev/null 2>&1 || true
  done
}

reconcile_remote_job() {
  local unit="$1" ref_line target owner_node owner_host port remote_state refresh_ref refresh_state
  local remote_target remote_status remote_started remote_finished remote_exit remote_invocation_id remote_source
  ref_line=$(remote_ref_line "$unit") || return 1
  IFS=$'\t' read -r unit target owner_node owner_host port <<< "$ref_line"
  refresh_state=$(state_value "$(remote_ref_file "$unit")" status_refresh 2>/dev/null || printf '')
  [[ "$refresh_state" == "done" || "$refresh_state" == "retired" ]] && return 0
  remote_state=$(remote_state_line "$unit" "$target" "$owner_node" "$owner_host" "$port") || return 1
  printf '%s\n' "$remote_state"
  IFS=$'\t' read -r _ remote_target remote_status remote_started remote_finished remote_exit _ _ remote_source _ _ remote_invocation_id _ _ _ <<< "$remote_state"
  if [[ "$remote_status" == completed || "$remote_status" == completed_with_warnings || "$remote_status" == skipped ||
    "$remote_status" == failed || "$remote_status" == interrupted || "$remote_status" == unresolved ]]; then
    refresh_remote_target_status "$unit" "$owner_node" "$remote_target" "$remote_status" "$remote_started" \
      "$remote_invocation_id" "$remote_source"
    refresh_ref=$(remote_ref_file "$unit")
    if [[ "$remote_status" != unresolved && "$(state_value "$refresh_ref" status_refresh)" == "done" ]] &&
      remote_ref_sync_last_update_allowed "$unit"; then
      sync_remote_last_update "$remote_target" "$remote_status" "$remote_finished" "$remote_exit" "$refresh_ref" || true
    fi
  fi
}

remote_log() {
  local unit="$1" ref_line target owner_node owner_host port remote_command
  ref_line=$(remote_ref_line "$unit") || { printf 'Remote job reference not found: %s\n' "$unit" >&2; return 1; }
  IFS=$'\t' read -r unit target owner_node owner_host port <<< "$ref_line"
  printf -v remote_command 'journalctl -u %q -n 200 --no-pager -o cat' "$unit"
  remote_node_ssh "$owner_node" "$owner_host" "$port" "$remote_command"
}

remote_log_full() {
  local unit="$1" ref_line target owner_node owner_host port remote_command
  ref_line=$(remote_ref_line "$unit") || { printf 'Remote job reference not found: %s\n' "$unit" >&2; return 1; }
  IFS=$'\t' read -r unit target owner_node owner_host port <<< "$ref_line"
  printf -v remote_command 'journalctl -u %q --no-pager -o cat' "$unit"
  remote_node_ssh "$owner_node" "$owner_host" "$port" "$remote_command"
}

remote_log_follow() {
  local unit="$1" cursor="${2:-}" ref_line target owner_node owner_host port remote_command
  ref_line=$(remote_ref_line "$unit") || { printf 'Remote job reference not found: %s\n' "$unit" >&2; return 1; }
  IFS=$'\t' read -r unit target owner_node owner_host port <<< "$ref_line"
  printf -v remote_command 'journalctl -u %q --output=json --no-pager --follow --lines 200' "$unit"
  if [[ -n "$cursor" ]]; then
    printf -v remote_command '%s --after-cursor %q' "$remote_command" "$cursor"
  fi
  remote_node_ssh "$owner_node" "$owner_host" "$port" "$remote_command"
}

remote_attach() {
  local unit="$1" ref_line target owner_node owner_host port workspace runner remote_command
  ref_line=$(remote_ref_line "$unit") || { printf 'Remote job reference not found: %s\n' "$unit" >&2; return 1; }
  IFS=$'\t' read -r unit target owner_node owner_host port <<< "$ref_line"
  workspace=$(state_value "$(remote_ref_file "$unit")" workspace 2>/dev/null || true)
  if [[ -n "$workspace" ]]; then
    [[ "$workspace" =~ ^/tmp/ultimate-updater-update-node-[0-9]+-[0-9]+-[0-9]+$ ]] || {
      printf 'Remote job workspace is invalid: %s\n' "$unit" >&2
      return 1
    }
    runner="$workspace/job-runner.sh"
  else
    runner="/etc/ultimate-updater/job-runner.sh"
  fi
  if [[ -n "$workspace" ]]; then
    printf -v remote_command 'exec /usr/bin/env UU_LOCAL_FILES=%q UU_REMOTE_WORK_DIR=%q UU_PTY_BRIDGE=%q %q attach %q' \
      "$workspace" "$workspace" "$workspace/job-pty-bridge.py" "$runner" "$unit"
  else
    printf -v remote_command 'exec %q attach %q' "$runner" "$unit"
  fi
  remote_node_ssh "$owner_node" "$owner_host" "$port" "$remote_command"
}

attach_job() {
  local unit="$1" file state interactive socket_path
  valid_unit "$unit" || { printf 'Invalid job ID: %s\n' "$unit" >&2; return 2; }
  file=$(state_file "$unit")
  [[ -f "$file" ]] || { printf 'Job not found: %s\n' "$unit" >&2; return 1; }
  state=$(state_value "$file" state)
  [[ "$state" == running ]] || { printf 'Job is not running: %s (%s)\n' "$unit" "$state" >&2; return 1; }
  interactive=$(state_value "$file" interactive 2>/dev/null || printf 'false')
  [[ "$interactive" == true ]] || { printf 'Job is not interactive: %s\n' "$unit" >&2; return 1; }
  socket_path=$(state_value "$file" socket_path 2>/dev/null || interactive_socket "$unit")
  [[ -S "$socket_path" ]] || { printf 'Interactive job socket not found: %s\n' "$socket_path" >&2; return 1; }
  [[ -x "$PTY_BRIDGE" ]] || { printf 'Interactive attach helper is not available: %s\n' "$PTY_BRIDGE" >&2; return 1; }
  exec python3 "$PTY_BRIDGE" --socket "$socket_path" attach "$socket_path"
}

case "${1:-}" in
  __remote-ref-locked)
    [[ $# -ge 4 ]] || { usage >&2; exit 2; }
    remote_ref_locked_dispatch "$2" "$3" "$4" "${@:5}"
    ;;
  start)
    [[ $# -eq 3 ]] || { usage >&2; exit 2; }
    start_job "$2" "$3"
    ;;
  start-global)
    [[ $# -eq 2 ]] || { usage >&2; exit 2; }
    start_global_job "$2"
    ;;
  start-check)
    [[ $# -eq 4 ]] || { usage >&2; exit 2; }
    start_check_job "$2" "$3" "$4"
    ;;
  start-selfupdate)
    [[ $# -eq 3 ]] || { usage >&2; exit 2; }
    start_selfupdate_job "$2" "$3"
    ;;
  run)
    [[ $# -eq 4 ]] || { usage >&2; exit 2; }
    run_with_job_runtime "$2" run_job "$3" "$4"
    ;;
  recover)
    [[ $# -eq 2 ]] || { usage >&2; exit 2; }
    recover_job "$2"
    ;;
  recover-local)
    [[ $# -eq 4 ]] || { usage >&2; exit 2; }
    run_with_job_runtime "$2" recover_local_job "$3" "$4"
    ;;
  run-global)
    [[ $# -eq 3 ]] || { usage >&2; exit 2; }
    run_with_job_runtime "$2" run_global_job "$3"
    ;;
  run-check)
    [[ $# -eq 5 ]] || { usage >&2; exit 2; }
    run_with_job_runtime "$2" run_check_job "$3" "$4" "$5"
    ;;
  run-selfupdate)
    [[ $# -eq 4 ]] || { usage >&2; exit 2; }
    run_with_job_runtime "$2" run_selfupdate_job "$3" "$4"
    ;;
  start-reboot)
    [[ $# -eq 9 ]] || { usage >&2; exit 2; }
    start_reboot_job "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9"
    ;;
  run-reboot)
    [[ $# -eq 10 ]] || { usage >&2; exit 2; }
    run_reboot_job "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "${10}"
    ;;
  attach)
    [[ $# -eq 2 ]] || { usage >&2; exit 2; }
    attach_job "$2"
    ;;
  cancel)
    [[ $# -eq 2 ]] || { usage >&2; exit 2; }
    request_cancel "$2"
    ;;
  list)
    if [[ $# -eq 1 ]]; then
      list_jobs
    elif [[ $# -eq 2 && "$2" == --cached ]]; then
      list_jobs_cached
    elif [[ $# -eq 3 && "$2" == --target && "$3" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
      list_jobs "$3"
    else
      usage >&2
      exit 2
    fi
    ;;
  maintain-local-jobs)
    [[ $# -eq 1 ]] || { usage >&2; exit 2; }
    maintain_local_jobs
    ;;
  show)
    [[ $# -eq 2 ]] || { usage >&2; exit 2; }
    show_job "$2"
    ;;
  reconcile-remote)
    [[ $# -eq 2 ]] || { usage >&2; exit 2; }
    reconcile_remote_job "$2"
    ;;
  reconcile-remote-all)
    [[ $# -eq 1 ]] || { usage >&2; exit 2; }
    reconcile_remote_all
    ;;
  recover-remote-lock)
    [[ $# -eq 3 ]] || { usage >&2; exit 2; }
    remote_ref_operation "$2" recover recover-legacy "$3"
    ;;
  record-remote)
    [[ $# -ge 6 && $# -le 10 ]] || { usage >&2; exit 2; }
    write_remote_ref "$2" "$3" "$4" "$5" "$6" "${7:-}" "${8:-}" "${9:-}" "${10:-}"
    record_rc=$?
    [[ "$record_rc" -ne 0 ]] || cleanup_remote_refs || true
    exit "$record_rc"
    ;;
  record-worker-provenance)
    [[ $# -eq 9 ]] || { usage >&2; exit 2; }
    record_worker_provenance "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9"
    exit $?
    ;;
  remote-log)
    [[ $# -eq 2 ]] || { usage >&2; exit 2; }
    remote_log "$2"
    ;;
  remote-log-full)
    [[ $# -eq 2 ]] || { usage >&2; exit 2; }
    remote_log_full "$2"
    ;;
  remote-log-follow)
    [[ $# -eq 2 || $# -eq 3 ]] || { usage >&2; exit 2; }
    remote_log_follow "$2" "${3:-}"
    ;;
  remote-attach)
    [[ $# -eq 2 ]] || { usage >&2; exit 2; }
    remote_attach "$2"
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
